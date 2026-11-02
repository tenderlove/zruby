# C Extension Support and Stable Handle Design

> **Status: PROTOTYPED ON WORKTREE `cext`** (2026-10-31). Tested against normal C extensions and `strlen`.

## Problem

CRuby C extensions expect:
1. **Stable object addresses**: `VALUE` is treated as a direct machine pointer to object data. Extensions store `VALUE` on the C stack, in C structs (`malloc`), and in global variables.
2. **Direct struct field access**: Macros like `RSTRING_PTR(v)` and `RSTRING_LEN(v)` directly dereference fields (`((struct RString *)v)->as.heap.ptr`).
3. **C stack root discovery**: Extensions leave temporary `VALUE` locals on the native CPU stack without explicit root registration.

ZRuby uses a **moving/compacting collector** (both in MMTk and `-Dgc-compact`). Moving objects invalidates raw C pointers, and direct struct offsets into ZRuby's internal `RString` or `ObjectHeader` cells do not match CRuby's C struct layout.

## The Design: Slabs of Stable Handles (Option A)

Rather than pinning heap cells in place or disabling compaction, ZRuby hands C extensions **stable handles** allocated from dedicated 64KB slabs.

```
       C extension land                     ZRuby VM
 +--------------------------+      +-------------------------+
 | VALUE (HandleSlot *)     | ---> | HandleSlot (64 bytes)   |
 |                          |      |   flags: T_STRING...    |
 | RSTRING_PTR(v) --------+ |      |   klass: String class   |
 | RSTRING_LEN(v) -------+| |      |   len:   11             |
 +-----------------------||-+      |   ptr:   ---------------> [ "hello world\0" ]
                         ||        |   value: Value ---------> (Moving Heap Cell)
                         ++------> |   slot_flags: IN_USE    |
                                   +-------------------------+
```

### 1. Value Mapping
- **Immediates**: Fixnums, Flonums, `true`, `false`, `nil`, and static symbols map directly between ZRuby `Value` and CRuby `VALUE` encoding without allocating a handle.
- **Heap Objects**: Allocated a 64-byte `HandleSlot` whose layout matches CRuby's `struct RBasic` / `struct RString`.
- **String compatibility**: When C requests a null-terminated pointer (`StringValueCStr`), the slot caches a null-terminated buffer (`FLAG_OWN_BUF`), automatically cleaned up when the slot is swept or deinitialized.

### 2. Stack Scanning & Frame Tracking
When the VM calls into C (via `Init_<ext>` or a C method dispatch):
1. A lightweight `CCallFrame` records the entry CPU stack pointer (`readSp()`).
2. When GC visits roots:
   - The active C stack region (between current `readSp()` and `c_call_frame.entry_sp`) is scanned word-by-word.
   - If a word falls within a handle slab range and matches an in-use slot, the handle is marked (`FLAG_MARKED`).
   - All marked handles have their underlying `slot.value` traced and updated by the collector.
   - If a moving collection relocated an object, `updateSlot` synchronizes the `HandleSlot`'s fields (`klass`, `len`, `ptr`) to point to the object's new location.

### 3. Handle Lifecycle Beyond the C Stack
Handles can escape the C stack in three ways:

1. **Returned to Ruby or passed to Ruby collections**:
   - Functions like `callCExt`, `rb_ary_push`, or `rb_hash_aset` unwrap the handle to native `Value` via `toValue(c_val)`.
   - Ruby arrays, hashes, and registers store the native `Value`, not the handle.
   - Once the C call returns, the handle address is no longer on the C stack. The slot is not marked during the next GC and is reclaimed by `sweep()`.
2. **C globals / static variables**:
   - `rb_gc_register_mark_object(val)` sets `FLAG_GLOBAL`, preventing `clearMarks()` from clearing the slot's mark bit.
   - `rb_gc_register_address(&val)` registers the address as a global root. On every GC, the address is dereferenced and the slot marked.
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
   - For typical C call depths (50 to 500 words), this is a few microseconds in L1 cache.
   - Slab range checks are simple pointer comparisons (`addr >= start and addr < end`).
2. **Handle Sweep Cost**:
   - Sweeping runs over the handle pool slabs (1024 slots per 64KB slab).
   - Unlike full heap sweeps that inspect variable-sized cells across megabytes of memory, handle sweeping is a dense linear scan of a 64KB array that fits entirely in CPU cache.
   - Bounded by the number of active handles allocated to C, completely independent of the size of the Ruby object heap.

---

## Dynamic Linking & Mach-O Exports

On macOS (Darwin), dynamically loaded `.bundle` libraries resolve symbols against the host executable at runtime using `dyld` two-level or dynamic lookup.

1. **`-export_dynamic` alone is insufficient** on Darwin: ld64 dead-strips unused symbols (`-dead_strip`) from executables unless they are considered roots or explicitly marked.
2. In `src/capi/c_bridge.c`, an array `zruby_keep_symbols` is marked `__attribute__((used))`. This sets `N_NO_DEAD_STRIP` on the symbol table entry, forcing the linker to retain all C API functions in the Mach-O export trie.
3. C extensions are compiled with `-bundle -undefined dynamic_lookup`.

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
