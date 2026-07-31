//! The mutator side of the MMTk tracing contract: the three C functions the
//! `mmtk-prizm` Rust staticlib calls back into during a collection
//! (`prizm_scan_roots`, `prizm_scan_object`, `prizm_object_size`), plus the
//! registry the VM uses to expose its register file and value stack as the root
//! set.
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
const object = @import("object.zig");
const Value = @import("value.zig").Value;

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

/// Register (or clear, with `null`) the current root source. `VM.eval` sets this
/// on entry to the outermost frame and clears it on the way out, so a collection
/// triggered while anything is executing scans the VM.
pub fn setRootWalker(w: ?RootWalker) void {
    root_walker = w;
}

var heap_root_source: ?*object.Heap = null;

/// Register (or clear, with `null`) the heap whose own roots should be scanned,
/// alongside the VM walker. Two sources live on a `Heap`:
///
///   * the temp-root handle scope (`Heap.temp_roots`) — freshly-allocated
///     intermediates pinned across a nested allocation (see `Heap.pushTempRoot`).
///     A GC triggered inside that allocation must treat them as live, or it would
///     reclaim a half-constructed object.
///   * the permanent roots (`Heap.classes`) — the bootstrap class graph.
///
/// **Its lifetime is the heap's, not an `eval`'s**, which is why this is separate
/// from `setRootWalker`. `Heap.bootstrap` registers and `Heap.deinit` clears, so a
/// collection with nothing executing still finds the classes — and so the class
/// cells are rooted incrementally *during* bootstrap, where each allocation can
/// collect and the ones already made are reachable from nothing else.
pub fn setHeapRootSource(h: ?*object.Heap) void {
    heap_root_source = h;
}

/// Clear the registration, but only if `h` is the heap that holds it — so a heap
/// going away cannot silently unroot a different one that registered after it.
pub fn clearHeapRootSource(h: *object.Heap) void {
    if (heap_root_source == h) heap_root_source = null;
}

// ---- C ABI exported to the Rust binding (resolved at final link) ----

/// Enumerate the mutator's root slots. Called by MMTk's
/// `scan_roots_in_mutator_thread` on the GC worker thread while the mutator is
/// parked. If no root source is registered (e.g. a GC forced with nothing
/// executing), there are simply no roots and everything is reclaimable.
export fn prizm_scan_roots(visit_ctx: *anyopaque, visit: CVisit) callconv(.c) void {
    if (root_walker) |w| w(visit_ctx, visit);
    // Temp roots are a second, equally-precise root source: the address of each
    // pinned slot, handed to MMTk exactly like a frame slot.
    if (heap_root_source) |h| {
        for (h.temp_roots[0..h.temp_root_len]) |slot| {
            visit(visit_ctx, @intFromPtr(slot));
        }
        // The heap's permanent roots — the bootstrap class graph. These outlive
        // `root_walker`, which the VM installs for the extent of an `eval` and
        // clears on the way out; a class has to survive a collection that happens
        // outside that window. `&entry` because the slot MMTk may rewrite is the
        // array element itself, and `isHeapObject` because every address handed
        // across this boundary is filtered on the Zig side.
        for (h.classes[0..h.class_count]) |*entry| {
            if (entry.isHeapObject()) visit(visit_ctx, @intFromPtr(entry));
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
