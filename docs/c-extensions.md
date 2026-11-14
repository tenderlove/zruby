# C Extension Support and Stable Handle Design

> **Status: PROTOTYPED ON WORKTREE `cext`**. Tested against normal C extensions and `strlen`.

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
- **Immediates**: Fixnums, Flonums, `true` (`0x14`), `false` (`0x04`), `nil` (`0x24`), `undef` (`0x1c1c...`), and static symbols pass through **verbatim** between ZRuby `Value` and C `VALUE` without allocating a handle or branching on special constants.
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
Handles can escape the C stack in three ways:

1. **Returned to Ruby or passed to Ruby collections**:
   - Functions like `callCExt`, `rb_ary_push`, or `rb_hash_aset` unwrap the handle to native `Value` via `toValue(c_val)`.
   - Ruby arrays, hashes, and registers store the native `Value`, not the handle.
   - Once the C call returns, the handle is no longer on the C stack. The slot is not marked during the next GC and is reclaimed by `sweep()`.
2. **C globals / static variables**:
   - `rb_gc_register_mark_object(val)` sets `FLAG_GLOBAL`, preventing `clearMarks()` from clearing the slot's mark bit.
   - `rb_gc_register_address(&val)` registers the address as a global root.
3. **C structs (`Data_Wrap_Struct` / `TypedData`)**:
   - During GC tracing, the wrapper `T_DATA` object calls the extension's `dmark` callback, which calls `rb_gc_mark(val)`.
   - `rb_gc_mark` marks the handle slot. Once the parent `T_DATA` object is collected, the callback is no longer called, and the slot is swept.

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
   - Sweeping runs over 24-byte `HandleSlot`s (2048 slots per 48KB slab).
   - Bounded by the number of active handles allocated to C, completely independent of the size of the Ruby object heap.

---

## Dynamic Linking & Mach-O Exports

On macOS (Darwin), dynamically loaded `.bundle` libraries resolve symbols against the host executable at runtime using `dyld` dynamic lookup.

1. **`-export_dynamic` alone is insufficient** on Darwin: ld64 dead-strips unused symbols (`-dead_strip`) from executables unless they are considered roots or explicitly marked.
2. In `src/capi/c_bridge.c`, an array `zruby_keep_symbols` is marked `__attribute__((used))`. This sets `N_NO_DEAD_STRIP` on the symbol table entry, forcing the linker to retain all C API functions in the Mach-O export trie.
3. C extensions are compiled against `zig-out/include/zruby-4.1.0` with `-bundle -undefined dynamic_lookup`.

---

## Roadmap: From Prototype to "Good Enough to Use"

To run real C extensions like `stringio` (required for `minitest`), the remaining work is divided into these concrete items:

### 1. `TypedData` / Data Wrapping (`TypedData_Wrap_Struct` & `Data_Wrap_Struct`)
Almost all real gems wrap C structs in Ruby objects:
- `rb_data_type_t`: Struct holding `wrap_struct_name`, `function.dmark`, `function.dfree`, `function.dsize`, and flags.
- `TypedData_Wrap_Struct` / `TypedData_Make_Struct` / `Data_Wrap_Struct`: Allocates an `RData` Ruby object holding the C pointer and type definition.
- `rb_check_typeddata` / `rb_check_datatype` / `RTYPEDDATA_DATA`: Validates and extracts the C struct pointer.
- **GC Integration**:
  - During GC heap tracing, when visiting an `RData` object, invoke `dmark(ptr)` so it calls `rb_gc_mark` on any nested `VALUE`s inside the C struct.
  - During GC object sweeping / finalization, invoke `dfree(ptr)` to release the C struct.

### 2. C Memory Management (`ruby_xmalloc`, `ruby_xfree`, `ALLOC_N`)
Extensions allocate their internal C structs using Ruby's wrappers:
- Export `ruby_xmalloc`, `ruby_xcalloc`, `ruby_xrealloc`, `ruby_xfree`, `rb_xmalloc`, `rb_xfree`.
- Provide macros `ALLOC(type)`, `ALLOC_N(type, n)`, `xfree(p)`.

### 3. Argument Parsing (`rb_scan_args`)
Standard helper used across C extensions for optional, rest, and keyword arguments:
- Implement `rb_scan_args(argc, argv, spec, ...)` supporting format strings like `"11:"`, `"01"`, `"2*"`.

### 4. Yielding, Blocks, and Method Invocation
- `rb_yield(val)`, `rb_yield_values(n, ...)`
- `rb_block_given_p()`
- `rb_call_super(argc, argv)`
- `rb_class_new_instance(argc, argv, klass)`

### 5. String & Encoding Primitives (Crucial for `stringio`)
- **Encoding**: `rb_enc_get`, `rb_enc_associate`, `rb_enc_str_new`, `rb_utf8_encindex`, `rb_usascii_encoding`, `rb_enc_find_index`.
- **String mutation**: `rb_str_subseq`, `rb_str_modify`, `rb_str_resize`, `rb_str_dup`, `rb_str_freeze`, `rb_str_buf_new`, `rb_str_buf_cat`.

### 6. Address Registration List (`rb_gc_register_address`)
- Maintain a dynamic array of registered addresses `std.ArrayList(*usize)`.
- During `forEachRoot`, dereference `addr.*` and mark the handle slot (supporting globals assigned *after* registration).
- `rb_gc_unregister_address` removes the address from the list.

### 7. Builtins for `mkmf` / `extconf.rb`
- Implement `Kernel#printf`, `Array#last`, `Array#flatten` so `extconf.rb` can run out of the box in ZRuby and produce a standard `Makefile`.
