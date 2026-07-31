//! MMTk-backend-only tests. Imported by `main.zig` solely under `-Dgc=mmtk`, so
//! nothing here (and nothing it pulls in from `gc_roots.zig`/`mmtk.zig`) is
//! compiled into the default Zig-backend binary.
//!
//! What is specific to this backend is *when* a collection happens: MMTk collects
//! **at allocation**, on its own, with no forced GC and nothing in the VM asking.
//! These tests are the things that follow from that — garbage is reclaimed mid-run
//! rather than accumulating; the temp-root handle scope keeps a mid-construction
//! object alive across one of those collections; and the root set `VM.eval` registers
//! is discoverable for the whole time an ISeq is executing, which is the only reason a
//! value living in a register survives; and the heap's *permanent* roots outlast all of
//! that, since the bootstrap class graph is in no register and on no stack, so its
//! survival is `prizm_scan_roots`'s doing and nothing else's.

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
    try heap.bootstrap();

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
    try heap.bootstrap();

    // An object reachable from NO frame root — only from the temp-root scope.
    // This is exactly `newArray`'s situation: a freshly-allocated cell held in a
    // local while a second allocation (which may collect) runs.
    const pinned = try heap.newString("pinned via temp root");
    var slot = pinned;
    heap.pushTempRoot(&slot);
    defer heap.popTempRoot();

    // Expose the heap's temp roots to the collector (`Gc.register` does this for a
    // real run, from `VM.eval`; here we do it directly), and register an *empty*
    // walker so the temp root is the ONLY thing keeping `pinned` alive.
    gc_roots.setHeapRootSource(&heap);
    defer gc_roots.setHeapRootSource(null);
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
    // `gc.register(self)`. Remove that registration and the collector sees no roots
    // at all, sweeps the string mid-loop, and hands its cell to a filler, clobbering
    // the bytes checked here.
    const survivor = fixtures.AllocLoop.survivor;
    try std.testing.expectEqualStrings(survivor, object.cast(object.RString, result).slice());
}

test "the heap's permanent roots keep the bootstrap classes alive across alloc-time GCs" {
    var gc = Gc.init(std.testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();
    try heap.bootstrap();

    // No mutator roots whatsoever: an empty walker, and nothing in the temp-root
    // scope. The class graph's only tie to the collector is `Heap.classes`, which
    // `bootstrap` published via `Gc.registerHeap` — and unlike the walker above, that
    // registration lasts the heap's whole life rather than one `eval`.
    root_slots = &.{};
    gc_roots.setRootWalker(rootWalk);
    defer gc_roots.setRootWalker(null);

    // Churn cells that are an *exact* fit for an `RClass`, so a swept class cell gets
    // handed straight back out and overwritten. MarkSweep's free lists are
    // size-segregated: a filler of any other length leaves a reclaimed class cell
    // sitting untouched, and then every assertion below passes whether the classes
    // were rooted or not. Derived from the two sizes rather than written as a literal
    // so that growing `RClass` re-derives the fit instead of silently losing it.
    const filler_len = @sizeOf(object.RClass) - @sizeOf(object.RString);
    comptime std.debug.assert(object.RString.cellSize(filler_len) == @sizeOf(object.RClass));
    var filler: [filler_len]u8 = undefined;
    @memset(&filler, 'x');
    const count = (mmtk.heap_size / @sizeOf(object.RClass)) * 4; // ~4x the heap, in garbage
    var i: usize = 0;
    while (i < count) : (i += 1) {
        _ = try heap.newString(&filler);
    }

    // The cells are intact...
    try std.testing.expectEqualStrings(
        "Class",
        object.cast(object.RClass, heap.classValue(.class)).name,
    );
    try std.testing.expectEqualStrings(
        "String",
        object.cast(object.RClass, heap.classValue(.string)).name,
    );
    // ...and still a coherent graph rather than merely unrecycled memory: the class of
    // a class is `Class`, and `String`'s superclass is `Object`. Those are references
    // the collector had to trace to get here — and, under a moving plan, rewrite.
    try std.testing.expectEqual(heap.classValue(.class), heap.classOf(heap.classValue(.integer)));
    try std.testing.expectEqual(
        heap.classValue(.object),
        object.cast(object.RClass, heap.classValue(.string)).super,
    );
}
