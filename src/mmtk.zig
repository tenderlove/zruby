//! FFI shim to the `mmtk-prizm` binding crate (a Rust `staticlib` wrapping
//! MMTk). Referenced only when built with `-Dgc=mmtk`; under the default `zig`
//! backend this file is never imported, so a normal `zig build test` needs no
//! cargo/Rust toolchain.
//!
//! The plan is **MarkSweep**: a real tracing collector. It collects on two
//! triggers — MMTk's own allocator slow path when the fixed heap fills (the
//! production path; the mutator is parked while a GC worker traces from the
//! roots `gc_roots.zig` exposes), and an explicit `forceGc` (the `GC.start`
//! hook, and how tests drive a deterministic collection).

const std = @import("std");

// The two C entry points exported by mmtk-prizm/src/api.rs. Signatures are
// authored Zig-friendly (plain `usize`/pointer) rather than MMTk's
// `VMThread`-typed template versions — the crate hides the TLS/mutator plumbing
// behind process-global statics, since prizm is single-threaded today.
extern fn mmtk_prizm_init(heap_size: usize) void;
extern fn mmtk_prizm_alloc(size: usize, alignment: usize) [*]u8;
extern fn mmtk_prizm_gc() void;
extern fn mmtk_prizm_used_bytes() usize;

/// Fixed heap size (MMTk `FixedHeapSize`). MarkSweep reclaims, so this is a
/// working-set ceiling, not a total-allocation ceiling — a program that keeps
/// little live can allocate far more than this over its lifetime. Kept modest
/// (16 MiB) so an allocation-heavy test overruns it and exercises MMTk's
/// native alloc-time collection trigger; still ample for the interpreter, which
/// keeps very little live. A temporary constant until the heap size is
/// configurable.
pub const heap_size: usize = 16 * 1024 * 1024;

/// Object cells are 8-byte aligned (see `object.zig`: allocation is in `u64`
/// units so a verbatim heap `Value` — tag `000` — points straight at the
/// header).
pub const alignment: usize = 8;

// MMTk is one-instance-per-process and its `SINGLETON` is set-once. The Zig
// test runner runs every test in a single process, so initialization must
// happen exactly once no matter how many tests (or `main`) reach it. prizm is
// single-threaded today, so a plain guard suffices; when a thread model
// arrives this becomes a `std.Thread.Once`-style double-checked lock.
var initialized = false;

/// Initialize MMTk exactly once per process. Idempotent and cheap after the
/// first call, so allocation sites may call it freely.
pub fn ensureInit() void {
    if (initialized) return;
    mmtk_prizm_init(heap_size);
    initialized = true;
}

/// Allocate one object cell of `size` bytes from MMTk's mutator. Returns the
/// object start (header offset 0). Under NoGC this is a bump-pointer bump; the
/// memory is never freed.
pub fn alloc(size: usize) [*]u8 {
    ensureInit();
    return mmtk_prizm_alloc(size, alignment);
}

/// Force a full stop-the-world MarkSweep collection now, blocking until it
/// finishes — the `GC.start` hook, and how tests drive a deterministic
/// collection. Production collections happen on their own inside `alloc` when
/// the heap fills; either way tracing starts from the roots `gc_roots.zig`
/// exposes (frame env + temp roots), so nothing reachable is reclaimed.
pub fn forceGc() void {
    ensureInit();
    mmtk_prizm_gc();
}

/// Bytes currently held by live objects (page-granular). For tests to observe
/// that a collection reclaimed garbage.
pub fn usedBytes() usize {
    ensureInit();
    return mmtk_prizm_used_bytes();
}
