//! The mutator side of the MMTk tracing contract: the three C functions the
//! `mmtk-prizm` Rust staticlib calls back into during a collection
//! (`prizm_scan_roots`, `prizm_scan_object`, `prizm_object_size`), plus the
//! registry the VM uses to expose its register file, value stack and handle
//! stack as the root set.
//!
//! Compiled and linked only under `-Dgc=mmtk` (nothing imports it otherwise, so
//! its `export`s don't enter the default binary). These are the exact same VM
//! hooks the in-Zig collector consumes — `forEachReference`, `sizeOf`, and
//! `VM.forEachRoot` — routed across the C ABI instead of called directly.
//!
//! Every address that leaves this file holds a reference, because nothing on the
//! MMTk side checks. `SimpleSlot::load` is `ObjectReference::from_raw_address`,
//! which rejects only null and `debug_assert`s alignment; there is no VO bit and
//! no heap-bounds test. So a fixnum handed over here is an `ObjectReference` at
//! address 15. The filtering is `Value.isHeapObject`, on this side, always.

const std = @import("std");
const object = @import("../object.zig");
const Heap = @import("../heap.zig").Heap;
const Value = @import("../value.zig").Value;

/// A C-ABI callback (provided by the Rust side) that records one slot, given the
/// address of the word holding a verbatim object reference. Matches Rust's
/// `PrizmVisitSlot = extern "C" fn(*mut c_void, usize)`.
pub const CVisit = *const fn (visit_ctx: *anyopaque, slot_addr: usize) callconv(.c) void;

/// Enumerates the mutator's precise roots, invoking `visit` for each. A plain
/// (non-C) Zig fn pointer: it's called in-process by `prizm_scan_roots`, and the
/// VM registers one that walks its register file and the live prefix of its
/// value stack.
pub const RootWalker = *const fn (visit_ctx: *anyopaque, visit: CVisit) void;

var root_walker: ?RootWalker = null;

/// Register (or clear, with `null`) the current root source. `VM.init` sets this and
/// `VM.deinit` clears it, so every collection over the VM's life scans it — the
/// mutator roots *and* the permanent ones (the class graph, the constants), which
/// have to survive a collection with nothing executing.
pub fn setRootWalker(w: ?RootWalker) void {
    root_walker = w;
}

var heap_root_source: ?*Heap = null;

/// Register (or clear, with `null`) a bare `Heap` whose handle stack should be
/// scanned — freshly-allocated intermediates held across a nested allocation (see
/// `Heap.scope`), which a GC triggered inside that allocation must treat as live or
/// it reclaims a half-constructed object.
///
/// Only a heap with no VM needs this: `VM.forEachRoot` walks its own heap's
/// handles, so a real run publishes them through `setRootWalker` above.
pub fn setHeapRootSource(h: ?*Heap) void {
    heap_root_source = h;
}

/// Clear the registration, but only if `h` is the heap that holds it — so a heap
/// going away cannot silently unroot a different one that registered after it.
pub fn clearHeapRootSource(h: *Heap) void {
    if (heap_root_source == h) heap_root_source = null;
}

// ---- C ABI exported to the Rust binding (resolved at final link) ----

/// Enumerate the mutator's root slots. Called by MMTk's
/// `scan_roots_in_mutator_thread` on the GC worker thread while the mutator is
/// parked. If no root source is registered (e.g. a GC forced with nothing
/// executing), there are simply no roots and everything is reclaimable.
export fn prizm_scan_roots(visit_ctx: *anyopaque, visit: CVisit) callconv(.c) void {
    if (root_walker) |w| w(visit_ctx, visit);
    // The handle stack is a second, equally-precise root source: the address of
    // each live slot, handed to MMTk exactly like a frame slot.
    if (heap_root_source) |h| {
        for (h.handles[0..h.handle_len]) |*slot| {
            // Filtered like every other root source: a caller hands whatever it has
            // to `holdRef` without testing it, so a handle naming an immediate is
            // ordinary and must not reach MMTk as an `ObjectReference`.
            if (slot.isHeapObject()) visit(visit_ctx, @intFromPtr(slot));
        }
    }
}

/// Enumerate the reference slots held by `object_addr`, in the same order the
/// in-Zig collector traces them. Immediates are filtered out on the Zig side
/// (`forEachReference` only visits heap slots), so every address handed to MMTk
/// holds a real reference.
export fn prizm_scan_object(object_addr: usize, visit_ctx: *anyopaque, visit: CVisit) callconv(.c) void {
    const Bridge = struct {
        visit: CVisit,
        visit_ctx: *anyopaque,
        fn f(self: *@This(), slot: *Value) void {
            self.visit(self.visit_ctx, @intFromPtr(slot));
        }
    };
    var bridge = Bridge{ .visit = visit, .visit_ctx = visit_ctx };
    object.forEachReference(Value.fromRaw(object_addr), &bridge, Bridge.f);
}

/// The size in bytes of the object cell at `object_addr` — MMTk's
/// `ObjectModel::get_current_size`, delegating to prizm's `sizeOf`.
export fn prizm_object_size(object_addr: usize) callconv(.c) usize {
    return object.sizeOf(Value.fromRaw(object_addr));
}

/// MMTk's `ObjectModel::get_size_when_copied`. Exceeds `prizm_object_size` by a word
/// exactly when relocating this object has to materialize a deferred identity hash —
/// see `object.identityHash`.
export fn prizm_object_size_when_copied(object_addr: usize) callconv(.c) usize {
    return object.sizeWhenCopied(Value.fromRaw(object_addr));
}

/// Pin the identity hash into the copy at `dst_addr` of the object that lived at
/// `from_addr`. Called from `VMObjectModel::copy` after the memcpy, and only when
/// `prizm_object_size_when_copied` asked for the extra word.
export fn prizm_install_identity_hash(dst_addr: usize, from_addr: usize) callconv(.c) void {
    object.installIdentityHash(Value.fromRaw(dst_addr), from_addr);
}

/// Run `v`'s finalizer — `object.finalize`, i.e. a data object's `DataType.free`.
///
/// Called from `Collection::resume_mutators` on the GC worker, after MMTk's
/// finalizer processing decided the object is unreachable and while the mutator
/// is still parked. That parking is what makes it safe to run VM code here at
/// all: nothing else is touching the heap.
///
/// The object has been resurrected for this cycle, so its cell is intact and its
/// fields are readable; it dies for real at the next collection. `finalize` is
/// idempotent, and MMTk hands each object back exactly once.
export fn prizm_finalize_object(object_addr: usize) callconv(.c) void {
    object.finalize(Value.fromRaw(object_addr));
}
