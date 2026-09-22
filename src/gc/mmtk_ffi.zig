//! FFI shim to the `mmtk-zruby` binding crate (a Rust `staticlib` wrapping
//! MMTk). Referenced only when built with `-Dgc=mmtk`; under the default `zig`
//! backend this file is never imported, so a normal `zig build test` needs no
//! cargo/Rust toolchain.
//!
//! The plan is **GenCopy**: a real tracing collector, a **moving** one, and a
//! **generational** one.
//!
//! Moving means every survivor of a collection is copied — the nursery's into the
//! mature space, the mature space's into its other half — so the `*Value` slot
//! addresses `gc_roots.zig` hands over are rewritten rather than merely read.
//!
//! Generational means most collections trace only the nursery. That makes
//! `writeBarrier` below load-bearing: a reference from an already-promoted object into
//! a young one is invisible to a nursery trace, reachable only through the remembered
//! set the barrier feeds. Under the previous full-heap SemiSpace plan a missed barrier
//! was undetectable; now it reclaims live objects.
//!
//! It collects on two triggers: MMTk's own allocator slow path when the
//! fixed heap fills (the production path; the mutator is parked while a GC
//! worker traces from the roots `gc_roots.zig` exposes), and an explicit
//! `forceGc` (the `GC.start` hook, and how tests drive a deterministic
//! collection).

// The two C entry points exported by mmtk-zruby/src/api.rs. Signatures are
// authored Zig-friendly (plain `usize`/pointer) rather than MMTk's
// `VMThread`-typed template versions — the crate hides the TLS/mutator plumbing
// behind process-global statics, since ZRuby is single-threaded today.
extern fn mmtk_zruby_init(heap_size: usize) void;
extern fn mmtk_zruby_alloc(size: usize, alignment: usize) [*]u8;
extern fn mmtk_zruby_gc() void;
extern fn mmtk_zruby_used_bytes() usize;
extern fn mmtk_zruby_total_gc_time_ns() u64;
extern fn mmtk_zruby_write_barrier(src: usize, slot: usize, target: usize) void;
extern fn mmtk_zruby_register_finalizer(object: usize) void;
extern fn mmtk_zruby_pin_object(object: usize) bool;
extern fn mmtk_zruby_unpin_object(object: usize) bool;
extern fn mmtk_zruby_is_pinned(object: usize) bool;

/// Fixed heap size (MMTk `FixedHeapSize`). The plan reclaims, so this is a
/// working-set ceiling, not a total-allocation ceiling — a program that keeps
/// little live can allocate far more than this over its lifetime. Kept modest
/// so an allocation-heavy test overruns it and exercises MMTk's native
/// alloc-time collection trigger; still ample for the VM, which keeps very
/// little live. A temporary constant until the heap size is configurable.
///
/// Raised twice as the plan got more space-hungry, for the same reason each time: the
/// four tests that size their garbage as a multiple of `heap_size` should keep driving
/// roughly the same number of collections rather than silently testing less.
/// MarkSweep used all 16 MiB; SemiSpace splits the heap in two and allocates out of
/// one half, so 32 gave back the same usable 16; GenCopy adds a nursery in front of a
/// two-copyspace mature region, so 64 keeps the mature half comparable again.
pub const heap_size: usize = 64 * 1024 * 1024;

/// Object cells are 8-byte aligned (see `object.zig`: allocation is in `u64`
/// units so a verbatim heap `Value` — tag `000` — points straight at the
/// header).
pub const alignment: usize = 8;

// MMTk is one-instance-per-process and its `SINGLETON` is set-once. The Zig
// test runner runs every test in a single process, so initialization must
// happen exactly once no matter how many tests (or `main`) reach it. ZRuby is
// single-threaded today, so a plain guard suffices; when a thread model
// arrives this becomes a `std.Thread.Once`-style double-checked lock.
var initialized = false;

/// Initialize MMTk exactly once per process. Idempotent and cheap after the
/// first call, so allocation sites may call it freely.
pub fn ensureInit() void {
    if (initialized) return;
    mmtk_zruby_init(heap_size);
    initialized = true;
}

/// Allocate one object cell of `size` bytes from MMTk's mutator. Returns the
/// object start (header offset 0). A bump-pointer bump in the fast path — that
/// is what a copying plan buys — falling into MMTk's slow path, and from
/// there possibly a whole collection, when the nursery fills.
pub fn alloc(size: usize) [*]u8 {
    ensureInit();
    return mmtk_zruby_alloc(size, alignment);
}

/// Force a full stop-the-world collection now, blocking until it
/// finishes — the `GC.start` hook, and how tests drive a deterministic
/// collection. Production collections happen on their own inside `alloc` when
/// the heap fills; either way tracing starts from the roots `gc_roots.zig`
/// exposes (frame env + handle stack), so nothing reachable is reclaimed.
pub fn forceGc() void {
    ensureInit();
    mmtk_zruby_gc();
}

/// Record a reference store in MMTk's remembered set — the post-write barrier.
///
/// `src` is the object whose field was written, `slot` the address of that field, and
/// `target` the reference now in it, or `0` for a non-reference (ZRuby's `Value` can
/// hold an integer or `nil`; MMTk wants `None` for those). Call *after* the store.
///
/// Not guarded by `ensureInit`: reaching a reference store before the first allocation
/// is impossible — there is no object to store into.
pub fn writeBarrier(src: usize, slot: usize, target: usize) void {
    mmtk_zruby_write_barrier(src, slot, target);
}

/// Add `object` to MMTk's finalizer table, so `zruby_finalize_object` runs for it
/// once it becomes unreachable.
///
/// MMTk's finalizer processing *resurrects*: the object survives the collection
/// that discovered its death, is handed back at the end of that collection (see
/// `Collection::resume_mutators` in the binding), and is reclaimed by the next
/// one. So the payload comes back one collection before the cell does. The
/// alternative — a sweep hook — does not exist in MMTk's VM interface, and paying
/// one extra cycle only for objects that asked for a finalizer is the cheaper
/// trade than making every object sweepable.
///
/// Registration happens at construction, from the mutator, with the cell already
/// stamped. MMTk forwards its own table across a moving collection
/// (`ForwardFinalization`), so a relocated object stays registered.
pub fn registerFinalizer(object: usize) void {
    ensureInit();
    mmtk_zruby_register_finalizer(object);
}

/// Forbid relocation of `object` until `unpin`. Returns true when this call is
/// what pinned it — a pin is a bit, not a count, so nesting is the caller's
/// bookkeeping and that return value is how a caller keeps it.
///
/// Honoured because the plan is StickyImmix and `ImmixSpace` is the one MMTk
/// policy that implements pinning. Reclamation is unaffected: a pinned object that
/// nothing references is still collected. Pinning only promises an address.
pub fn pin(object: usize) bool {
    return mmtk_zruby_pin_object(object);
}

pub fn unpin(object: usize) bool {
    return mmtk_zruby_unpin_object(object);
}

pub fn isPinned(object: usize) bool {
    return mmtk_zruby_is_pinned(object);
}

/// Bytes currently held by live objects (page-granular). For tests to observe
/// that a collection reclaimed garbage.
pub fn usedBytes() usize {
    ensureInit();
    return mmtk_zruby_used_bytes();
}

/// Nanoseconds spent stopped for collection, ever — the counter behind
/// `GC.total_time`. The binding accumulates it around the mutator's park in
/// `Collection::block_for_gc`, which every collection passes through, because
/// MMTk's own timers are private and only run under its harness. Not guarded by
/// `ensureInit`: with no MMTk yet there have been no collections, and the counter
/// reads zero on its own.
pub fn totalGcTimeNs() u64 {
    return mmtk_zruby_total_gc_time_ns();
}
