//! MMTk-backend-only tests. Imported by `main.zig` solely under `-Dgc=mmtk`, so
//! nothing here (and nothing it pulls in from `gc_roots.zig`/`mmtk.zig`) is
//! compiled into the default Zig-backend binary.
//!
//! What is specific to this backend is *when* a collection happens: MMTk collects
//! **at allocation**, on its own, with no forced GC and nothing in the VM asking.
//! These tests are the three things that follow from that — garbage is reclaimed
//! mid-run rather than accumulating; the temp-root handle scope keeps a
//! mid-construction object alive across one of those collections; and the root set
//! `VM.eval` registers is discoverable for the whole time an ISeq is executing,
//! which is the only reason a value living in a register survives.

const std = @import("std");
const object = @import("object.zig");
const Value = @import("value.zig").Value;
const Heap = object.Heap;
const Gc = object.Gc;
const gc_roots = @import("gc_roots.zig");
const mmtk = @import("mmtk.zig");
const vm_interp = @import("backends/vm/interpreter.zig");
const fixtures = @import("backends/vm/test_fixtures.zig");

// A fixed set of root slots for the test, walked by `rootWalk`. A module global
// because `RootWalker` is a bare function pointer (no closure): the GC worker
// calls it, on its own thread, while the test thread is parked in a collection.
var root_slots: []Value = &.{};

fn rootWalk(visit_ctx: *anyopaque, visit: gc_roots.CVisit) void {
    for (root_slots) |*slot| {
        if (slot.isHeapObject()) visit(visit_ctx, @intFromPtr(slot));
    }
}

test "MMTk collects at allocation, reclaiming garbage without a forced GC" {
    var gc = Gc.init(std.testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    // One object we keep reachable for the whole run...
    const keep = try heap.newString("survivor");

    // ...published as the sole root *before* allocating, so collections that
    // fire *during* the loop below keep it alive.
    var env = [_]Value{keep};
    root_slots = &env;
    gc_roots.setRootWalker(rootWalk);
    defer gc_roots.setRootWalker(null);

    // Allocate several heaps' worth of garbage, never calling `forceGc`. Each
    // string is unreachable the instant the next loop iteration overwrites the
    // (discarded) result, so only `keep` is ever live. If MMTk did *not* collect
    // at allocation, this would overrun the fixed `heap_size` and abort; that it
    // completes at all is the proof that the native trigger ran and reclaimed the
    // garbage.
    const filler = "unreachable filler object";
    const cell = object.RString.cellSize(filler.len);
    const count = (mmtk.heap_size / cell) * 4; // ~4x the heap, in garbage
    var i: usize = 0;
    while (i < count) : (i += 1) {
        _ = try heap.newString(filler);
    }

    // The live set stayed bounded — garbage was reclaimed, not accumulated...
    try std.testing.expect(mmtk.usedBytes() < mmtk.heap_size);
    // ...and the survivor crossed every collection intact.
    try std.testing.expectEqualStrings("survivor", object.cast(object.RString, keep).slice());
}

test "a temp root keeps an otherwise-unreachable object alive across alloc-time GCs" {
    var gc = Gc.init(std.testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    // An object reachable from NO frame root — only from the temp-root scope.
    // This is exactly `newArray`'s situation: a freshly-allocated cell held in a
    // local while a second allocation (which may collect) runs.
    const pinned = try heap.newString("pinned via temp root");
    var slot = pinned;
    heap.pushTempRoot(&slot);
    defer heap.popTempRoot();

    // Expose the heap's temp roots to the collector (the interpreter's `run`
    // does this for a real run; here we do it directly), and register an *empty*
    // frame-root set so the temp root is the ONLY thing keeping `pinned` alive.
    gc_roots.setTempRootSource(&heap);
    defer gc_roots.setTempRootSource(null);
    root_slots = &.{};
    gc_roots.setRootWalker(rootWalk);
    defer gc_roots.setRootWalker(null);

    // Allocate several heaps' worth of garbage: this forces MMTk to collect
    // repeatedly *and* the churn reuses reclaimed cells. Same byte length as
    // `pinned`, so a reused cell is an exact fit. If the temp-root scope were
    // not scanned, `pinned` would be swept during these collections and its cell
    // handed straight to this garbage — clobbering the bytes checked below.
    const filler = "xxxxxxxxxxxxxxxxxxxx"; // 20 bytes, == "pinned via temp root".len
    const cell = object.RString.cellSize(filler.len);
    const count = (mmtk.heap_size / cell) * 4;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        _ = try heap.newString(filler);
    }

    // Survived only because `prizm_scan_roots` walks the temp-root scope. Remove
    // that (or the `pushTempRoot`) and `pinned` is reclaimed and overwritten.
    // Non-moving MarkSweep leaves the survivor in place, so `slot` still resolves.
    try std.testing.expectEqualStrings("pinned via temp root", object.cast(object.RString, slot).slice());
}

test "the VM's registered roots keep a live register value across alloc-time GCs" {
    const mem = std.testing.allocator;

    const filler = "unreachable filler object";
    // Enough iterations to churn several times the fixed heap, so MMTk's
    // alloc-time trigger fires repeatedly *inside* `eval` — the only moment the
    // VM's roots have to be discoverable, and the reason `eval` registers them for
    // its whole extent rather than at some point of its own choosing.
    const iters = (mmtk.heap_size / object.RString.cellSize(filler.len)) * 4;

    var fixture = fixtures.AllocLoop.init(@intCast(iters), filler);
    const iseq = fixture.iseq();

    const vm = try vm_interp.VM.init(mem);
    defer vm.deinit(mem);

    const result = try vm.eval(&iseq);

    // The survivor was reachable *only* through the VM's own root set — the register
    // file and value stack `VM.forEachRoot` walks, published by `eval`'s
    // `gc.register(self, &self.heap)`. Remove that registration and the collector
    // sees no roots at all, sweeps the string mid-loop, and hands its cell to a
    // filler, clobbering the bytes checked here.
    const survivor = fixtures.AllocLoop.survivor;
    try std.testing.expectEqualStrings(survivor, object.cast(object.RString, result).slice());
}
