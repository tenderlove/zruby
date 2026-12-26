# C Extension Support and Stable Handle Design

> **Status: Experimental, landed on `main`.** Supports real C extensions compiled via `mkmf` / `extconf.rb` against ZRuby's headers (`zig-out/include/zruby-4.1.0`).

## Problem

C extensions expect:
1. **Stable `VALUE` handles**: Extensions store `VALUE` on the C stack, in C structs (`malloc`), and in global variables, and compare `VALUE`s with `==`.
2. **Macro accessors**: Macros like `RSTRING_PTR(v)`, `RSTRING_LEN(v)`, `RARRAY_LEN(v)`, and `RB_TYPE_P(v, t)` are used pervasively in C extension code.
3. **C stack root discovery**: Extensions leave temporary `VALUE` locals on the native CPU stack without explicit root registration.

ZRuby uses a **moving/compacting collector** (MMTk and the in-Zig semi-space collector), where heap object addresses change on collection. Because users compile C extensions against ZRuby's headers (`src/capi/include/ruby.h`), we do not need binary layout compatibility with CRuby's internal structs (`struct RBasic` / `struct RString`).

## The Design: Curated `ruby.h` + Slabs of Index-Based Handles

Rather than pinning heap cells in place or duplicating object fields inside a fake `RString` struct, ZRuby provides a curated `ruby.h` whose macros call into `bridge.zig` functions, and hands C extensions **index-based handles** backed by 24-byte `HandleSlot`s in 48KB slabs.

```
        C extension land                        ZRuby VM (HandlePool)
  +---------------------------+        +-----------------------------------+
  | VALUE = HANDLE_TAG        |        | Slab (2048 slots = 48KB)          |
  |       | (slot_idx << 3)   | -----> | HandleSlot (24 bytes)             |
  |                           |  O(1)  |   value: Value -----> (Heap Cell) |
  | RSTRING_PTR(v)            | index  |   cstr_buf: usize                 |
  |   -> rb_rstring_ptr(v)    |        |   cstr_len: u32                   |
  | RSTRING_LEN(v)            |        |   slot_flags: IN_USE | MARKED     |
  |   -> rb_rstring_len(v)    |        +-----------------------------------+
  +---------------------------+
```

### 1. Value & Handle Encoding
- **Immediates**: Fixnums, Flonums, `true` (`0x14`), `nil` (`0x24`), `undef` (`0x1c1c...`), and static symbols pass through **verbatim** between ZRuby `Value` and C `VALUE` without allocating a handle.
- **`false` is 0 in C**: ZRuby's `false` is `0x04`, but `toCValue` hands C `Qfalse = 0` and `toValue` maps 0 back. Extensions test a returned `VALUE` with a bare `if`, as in `if (!rb_obj_is_kind_of(obj, klass))`, which only works when `false` is zero. Inside the VM the bit layout is unchanged.
- **Heap Objects**: Encoded as `HANDLE_TAG | (slot_index << 3)`, where `HANDLE_TAG = 0x8000_0000_0000_0000`:
  - The low 3 bits are `0b000` (`Value.TAG_MASK`), keeping handles completely disjoint from immediates.
  - Bit 63 (`HANDLE_TAG`) is set, which is never set on user-space native pointers or small stack integers on 64-bit platforms, avoiding false positives during conservative C stack scanning.
  - Looking up or validating a handle is **O(1)** (`idx = (c_val & ~HANDLE_TAG) >> 3`, `slab = slabs[idx >> 11]`, `slot = &slab[idx & 2047]`) with no linear scan over slab address ranges.
- **Deduplication (`by_value` map)**: `HandlePool` maps live heap `Value`s to their `slot_index` (re-keyed on GC move in `forEachRoot`), so handing the same Ruby object to C twice returns the exact same `VALUE` handle and `v1 == v2` works in C.
- **String compatibility**: `RSTRING_PTR(v)` and `RSTRING_LEN(v)` read directly from the live `RString` via `rb_rstring_ptr` / `rb_rstring_len`—so mutating a string never leaves stale length/pointer fields in a handle. When C requests a NUL-terminated pointer (`StringValueCStr`), the slot caches an owned NUL-terminated buffer (`FLAG_OWN_BUF`), automatically freed when the slot is swept or deinitialized.

### 2. Stack Scanning & Frame Tracking
When the VM calls into C (via `Init_<ext>` or a C method dispatch):
1. A lightweight `CCallFrame` records the entry CPU stack pointer (`readSp()`).
2. When GC visits roots:
   - The active C stack region (between current `readSp()` and `c_call_frame.entry_sp`) is scanned word-by-word.
   - `markHandleValue(word)` decodes the handle index in O(1) and marks the slot (`FLAG_MARKED`) if it is in use.
   - All marked handles have their underlying `slot.value` traced and updated by the collector, and `by_value` is updated with the new moved address.

### 3. Handle Lifecycle Beyond the C Stack
Handles can escape the C stack in four ways:

1. **Returned to Ruby or passed to Ruby collections**:
   - Functions like `callCExt`, `rb_ary_push`, or `rb_hash_aset` unwrap the handle to native `Value` via `toValue(c_val)`.
   - Ruby arrays, hashes, and registers store the native `Value`, not the handle.
   - Once the C call returns, the handle is no longer on the C stack. After the next major GC clears its mark, the handle is **weak**: it is not a root, but it stays valid for as long as its object is alive through any other path, and is freed once a collection finds the object dead (see below).
2. **C globals / static variables**:
   - `rb_gc_register_mark_object(val)` sets `FLAG_GLOBAL`, preventing `clearMarks()` from clearing the slot's mark bit.
   - `rb_gc_register_address(&val)` registers the address as a global root.
3. **C structs (`Data_Wrap_Struct` / `TypedData`)**:
   - During GC tracing, the wrapper `T_DATA` object calls the extension's `dmark` callback, which calls `rb_gc_mark(val)`.
   - `rb_gc_mark` marks the handle slot. Once the parent `T_DATA` object is collected, the callback is no longer called, and the slot becomes weak.
   - A `dmark` can read objects with `RB_TYPE_P`, `RARRAY_LEN` and `RARRAY_AREF` to find what to mark. These need no runtime, since MMTk marks on its own thread, and they follow objects that already moved. `RARRAY_CONST_PTR`, `RSTRING_PTR` and anything that allocates or calls Ruby aren't safe there.
4. **Memory no collector sees**: a library can keep a `VALUE` somewhere ZRuby never scans, while the object stays alive through Ruby. Nokogiri stores each node's Ruby object in libxml2's `node->_private` and keeps the object alive through a Ruby Array on the document. The handle must not be freed while that object lives, since C may read it back later.

### 4. Weak Handles
In `forEachRoot`, a marked handle is visited as a root; an unmarked one is handed to the collector with `gc.recordWeakRoot(&slot.value)`, the same path as the weak references inside `ObjectSpace::WeakMap`. After tracing, the collector repoints the slot if its object moved, or sets it to `nil` if the object died. `afterCollect` then frees every in-use slot that no longer holds a heap object, since only heap objects get handles. So a handle lives exactly as long as its object, which keeps `VALUE`s cached in C memory valid without making every handle a root (that would leak every object ever passed to C).

---

## GC Impact & Sweeping

### Normal GC Overhead (Pure Ruby Execution)
- **Zero stack scan overhead**: When `ec.c_call_frame == null`, no native stack scanning occurs.
- **Zero sweep overhead**: When `handle_pool.active_count == 0`, `clearMarks`, `forEachRoot`, and `sweep` exit immediately.

### When C Extensions Are Active
1. **Stack Scan Cost**:
   - Only the delta between `readSp()` and `c_call_frame.entry_sp` is scanned.
   - Validating a stack word is a bitmask check and O(1) slab array lookup (`getSlot`), independent of the number of slabs.
2. **Handle Sweep Cost**:
   - Each unmarked handle adds one entry to the collector's weak-slot list.
   - Sweeping runs over 24-byte `HandleSlot`s (2048 slots per 48KB slab).
   - Bounded by the number of active handles allocated to C, completely independent of the size of the Ruby object heap.

---

## Dynamic Linking & Mach-O Exports

On macOS (Darwin), dynamically loaded `.bundle` libraries resolve symbols against the host executable at runtime using `dyld` dynamic lookup.

1. **`-export_dynamic` alone is insufficient** on Darwin: ld64 dead-strips unused symbols (`-dead_strip`) from executables unless they are considered roots or explicitly marked.
2. In `src/capi/c_bridge.c`, an array `zruby_keep_symbols` is marked `__attribute__((used))`. This sets `N_NO_DEAD_STRIP` on the symbol table entry, forcing the linker to retain all C API functions in the Mach-O export trie.
3. C extensions are compiled against `zig-out/include/zruby-4.1.0` with `-bundle -undefined dynamic_lookup`.

---

## Implemented C-API Surface

`src/capi/bridge.zig` and `src/capi/c_bridge.c` export 330+ C-API entry points alongside `src/capi/include/ruby.h` and standard `ruby/*.h` shim headers (`encoding.h`, `intern.h`, `io.h`, `ractor.h`, `st.h`, `thread.h`, etc.):

- **`TypedData` & `Data_Wrap_Struct`**: `rb_data_type_t`, `TypedData_Wrap_Struct` / `TypedData_Make_Struct` / `Data_Wrap_Struct`, `rb_check_typeddata`, `rb_typeddata_is_kind_of`, `rb_typeddata_inherited_p`, with full GC `dmark` tracing and `dfree` finalization.
- **Memory management**: `ruby_xmalloc`, `ruby_xmalloc2`, `ruby_xcalloc`, `ruby_xrealloc`, `ruby_xrealloc2`, `ruby_xfree`, and the `ALLOC` / `ALLOC_N` / `xfree` macros.
- **Argument parsing**: `rb_scan_args` and `rb_scan_args_kw`.
- **Blocks, calls, and exceptions**: `rb_yield`, `rb_yield_values`, `rb_yield_values2`, `rb_yield_splat`, `rb_block_given_p`, `rb_block_proc`, `rb_funcall*`, `rb_call_super`, `rb_class_new_instance`, `rb_ensure`, and `rb_rescue`.
- **String & encoding primitives**: `rb_enc_get`, `rb_enc_associate`, `rb_enc_find_index`, `rb_enc_check`, `rb_enc_compatible`, `rb_str_subseq`, `rb_str_buf_cat`, `rb_str_modify`, `rb_str_resize`, `rb_str_dup`, `rb_str_freeze`, etc. (subject to ZRuby's UTF-8 / Binary string encoding model).
- **GC root registration**: `rb_gc_mark`, `rb_gc_mark_movable`, `rb_gc_location`, `rb_gc_register_mark_object`, `rb_gc_register_address` / `rb_global_variable`, and `rb_gc_unregister_address`.
- **Build tooling**: `mkmf` and `rbconfig` support so `extconf.rb` can configure and generate a `Makefile` pointing at ZRuby's installed headers.

## Current Limitations

- **Source compatibility only**: Extensions must be compiled against ZRuby's `ruby.h`; `.bundle`/`.so` binaries built for CRuby will not load, and extensions that reach directly into CRuby's internal struct layouts rather than using macros/functions are not supported.
- **Incremental C-API coverage**: The C API is curated rather than exhaustive; less common CRuby C functions are added on demand as real extensions need them.
- **FFI**: For calling plain C libraries without writing a C extension, native compiler-aware FFI (`ZRuby::FFI`) is planned separately ([#23](https://github.com/tenderlove/zruby/issues/23)).
