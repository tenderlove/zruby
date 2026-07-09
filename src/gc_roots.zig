//! The mutator side of the MMTk tracing contract: the three C functions the
//! `mmtk-prizm` Rust staticlib calls back into during a collection
//! (`prizm_scan_roots`, `prizm_scan_object`, `prizm_object_size`), plus the
//! registry the interpreter uses to expose its live frame as the root set.
//!
//! Compiled and linked only under `-Dgc=mmtk` (nothing imports it otherwise, so
//! its `export`s don't enter the default binary). These are the exact same VM
//! hooks the in-Zig collector consumes — `forEachReference`, `sizeOf`, and the
//! frame's `forEachRoot` — routed across the C ABI instead of called directly.

const std = @import("std");
const object = @import("object.zig");
const Value = @import("value.zig").Value;

/// A C-ABI callback (provided by the Rust side) that records one slot, given the
/// address of the word holding a verbatim object reference. Matches Rust's
/// `PrizmVisitSlot = extern "C" fn(*mut c_void, usize)`.
pub const CVisit = *const fn (visit_ctx: *anyopaque, slot_addr: usize) callconv(.c) void;

/// Enumerates the mutator's precise roots, invoking `visit` for each. A plain
/// (non-C) Zig fn pointer: it's called in-process by `prizm_scan_roots`, and the
/// interpreter registers one that walks its live frame's env.
pub const RootWalker = *const fn (visit_ctx: *anyopaque, visit: CVisit) void;

var root_walker: ?RootWalker = null;

/// Register (or clear, with `null`) the current root source. The interpreter
/// sets this on entry to `run` and clears it on exit, so a collection triggered
/// while the interpreter is active scans the right frame.
pub fn setRootWalker(w: ?RootWalker) void {
    root_walker = w;
}

var temp_root_heap: ?*object.Heap = null;

/// Register (or clear, with `null`) the heap whose temp-root handle scope
/// (`Heap.temp_roots`) should be scanned as roots, alongside the frame walker.
/// The mutator pins freshly-allocated intermediates there across a nested
/// allocation (see `Heap.pushTempRoot`); a GC triggered inside that allocation
/// must treat them as live, or it would reclaim a half-constructed object.
pub fn setTempRootSource(h: ?*object.Heap) void {
    temp_root_heap = h;
}

// ---- C ABI exported to the Rust binding (resolved at final link) ----

/// Enumerate the mutator's root slots. Called by MMTk's
/// `scan_roots_in_mutator_thread` on the GC worker thread while the mutator is
/// parked. If no frame is registered (e.g. a GC forced with no interpreter
/// running), there are simply no roots and everything is reclaimable.
export fn prizm_scan_roots(visit_ctx: *anyopaque, visit: CVisit) callconv(.c) void {
    if (root_walker) |w| w(visit_ctx, visit);
    // Temp roots are a second, equally-precise root source: the address of each
    // pinned slot, handed to MMTk exactly like a frame slot.
    if (temp_root_heap) |h| {
        for (h.temp_roots[0..h.temp_root_len]) |slot| {
            visit(visit_ctx, @intFromPtr(slot));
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
