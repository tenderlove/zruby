//! The `Gc` the interpreter threads through under `-Dgc=mmtk`. MMTk owns tracing
//! and reclamation and collects *at allocation* — inside `mmtk.alloc`'s slow
//! path when the fixed heap fills (see `object.allocCell`) — so there is no
//! mutator-driven collector here. This type exists only to give
//! `Interpreter.run`/`safepoint` a `Gc` with the same shape as the in-tree
//! collector (`gc.zig`), so those functions stay backend-agnostic with no
//! `switch (gc_backend)`.

const std = @import("std");
const object = @import("object.zig");
const Heap = object.Heap;
const Value = @import("value.zig").Value;
const Interpreter = @import("interpreter.zig").Interpreter;
const mmtk = @import("mmtk.zig");

pub const Gc = struct {
    /// Always false: MMTk collects *at allocation* (inside `mmtk.alloc`), not at
    /// a mutator safepoint, so nothing ever arms this. Present only so `safepoint`
    /// reads the same field on either backend — its body is then dead under MMTk.
    gc_requested: bool = false,

    /// Same shape as `gc.Gc.Stats` so `safepoint` can consume either.
    pub const Stats = struct {
        /// Objects reclaimed this collection.
        freed: usize,
        /// Objects still live after this collection.
        live: usize,
    };

    /// Takes the backing allocator for interface parity with the Zig collector;
    /// MMTk owns its own heap, so it's ignored.
    pub fn init(_: std.mem.Allocator) Gc {
        return .{};
    }

    pub fn deinit(_: *Gc) void {}

    /// Allocate one object cell from MMTk's mutator and hand back a `[]u64` view.
    /// MMTk tracks the heap itself (no sweep list) and collects here when the
    /// fixed heap fills — parking this mutator and tracing from the registered
    /// roots. `mmtk.alloc` guarantees the 8-byte alignment `u64` requires.
    pub fn alloc(_: *Gc, size: usize) ![]u64 {
        const nwords = (size + 7) / 8;
        const base: [*]u64 = @ptrCast(@alignCast(mmtk.alloc(size)));
        return base[0..nwords];
    }

    /// Write-barrier seam (see `gc.Gc.writeRef`). MarkSweep needs no barrier, so
    /// today this is just the store. A generational MMTk plan would call
    /// `mmtk_prizm_object_reference_write` here, reaching the process-global
    /// mutator the same way `mmtk.alloc` does.
    pub fn writeRef(_: *Gc, obj: Value, slot: *Value, value: Value) void {
        slot.* = value;
        _ = obj;
    }

    /// MMTk owns liveness bookkeeping, so it exposes no cell count; the callers
    /// of `Heap.cellCount` are all Zig-backend-only tests.
    pub fn cellCount(_: *const Gc) usize {
        return 0;
    }

    /// The `GC.start` hook. There is no safepoint to defer to under MMTk, so this
    /// collects synchronously rather than arming `gc_requested`.
    pub fn requestGc(_: *Gc) void {
        mmtk.forceGc();
    }

    /// Never reached: `safepoint` bails on `gc_requested` (always false) before
    /// getting here. Kept for interface parity.
    pub fn collect(_: *Gc, _: *Heap, _: anytype) Stats {
        return .{ .freed = 0, .live = 0 };
    }

    pub fn afterCollect(_: *Gc, _: usize) void {}

    /// Register the run's frame and heap as MMTk's root sources for the run's
    /// lifetime — MMTk may collect on any allocation, so the roots must be
    /// discoverable the whole time, not just at a safepoint. See `mmtk_roots`.
    pub fn register(_: *Gc, frame: *Interpreter.Frame, heap: *Heap) void {
        mmtk_roots.register(frame, heap);
    }

    pub fn unregister(_: *Gc) void {
        mmtk_roots.unregister();
    }
};

/// MMTk root registration. The collector runs on a GC worker thread and asks the
/// mutator for its roots via the `prizm_scan_roots` export in `gc_roots.zig`,
/// which calls the `RootWalker` registered here. We keep the active frame in a
/// module global and walk its env — the interpreter's whole precise root set
/// today. Referenced only under `-Dgc=mmtk` (comptime-pruned otherwise, so
/// neither this nor `gc_roots.zig` enters the default binary).
const mmtk_roots = struct {
    const gc_roots = @import("gc_roots.zig");

    var frame: ?*Interpreter.Frame = null;

    fn register(f: *Interpreter.Frame, h: *Heap) void {
        frame = f;
        gc_roots.setRootWalker(walk);
        // The heap's temp-root scope is a second root source, scanned by
        // `prizm_scan_roots` alongside the frame walker.
        gc_roots.setTempRootSource(h);
    }

    fn unregister() void {
        gc_roots.setRootWalker(null);
        gc_roots.setTempRootSource(null);
        frame = null;
    }

    fn walk(visit_ctx: *anyopaque, visit: gc_roots.CVisit) void {
        const fr = frame orelse return;
        // Bridge the frame's comptime-visit contract to the C callback: hand
        // MMTk the address of each root slot (heap objects only; `forEachRoot`
        // skips immediates).
        const Bridge = struct {
            visit: gc_roots.CVisit,
            visit_ctx: *anyopaque,
            fn f(self: *@This(), slot: *Value) void {
                self.visit(self.visit_ctx, @intFromPtr(slot));
            }
        };
        var bridge = Bridge{ .visit = visit, .visit_ctx = visit_ctx };
        fr.forEachRoot(&bridge, Bridge.f);
    }
};
