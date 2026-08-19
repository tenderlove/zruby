//! MMTk-backend-only tests. Imported by `main.zig` solely under `-Dgc=mmtk`, so
//! nothing here (and nothing it pulls in from `gc_roots.zig`/`mmtk.zig`) is
//! compiled into the default Zig-backend binary.
//!
//! What is specific to this backend is *when* a collection happens: MMTk collects
//! **at allocation**, on its own, with no forced GC and nothing in the VM asking.
//! These tests are the things that follow from that — garbage is reclaimed mid-run
//! rather than accumulating; the handle stack keeps a mid-construction object alive
//! across one of those collections; the VM's root set is discoverable for the whole
//! time an ISeq is executing, which is the only reason a value living in a
//! register survives; and the VM's *permanent* roots survive collections that no
//! mutator root could explain, since the bootstrap class graph is in no register and on
//! no stack.

const std = @import("std");
const RString = @import("../string.zig").RString;
const RClass = @import("../class.zig").RClass;
const RArray = @import("../array.zig").RArray;
const object = @import("../object.zig");
const data = @import("../data.zig");
const Value = @import("../value.zig").Value;
const Heap = @import("../heap.zig").Heap;
const Gc = @import("../gc.zig").Gc;
const gc_roots = @import("gc_roots.zig");
const mmtk = @import("mmtk_ffi.zig");
const vm_interp = @import("../backends/vm/interpreter.zig");
const fixtures = @import("../backends/vm/test_fixtures.zig");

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

    // Classless cells (`Value.absent`): the class table is the VM's, and nothing MMTk
    // does with a cell — sizing it, tracing it, sweeping it — reads one.
    // One object we keep reachable for the whole run...
    const keep = try RString.init(&heap, "survivor", Value.absent);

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
    const cell = RString.cellSize(filler.len);
    const count = (mmtk.heap_size / cell) * 4; // ~4x the heap, in garbage
    var i: usize = 0;
    while (i < count) : (i += 1) {
        _ = try RString.init(&heap, filler, Value.absent);
    }

    // The live set stayed bounded — garbage was reclaimed, not accumulated...
    try std.testing.expect(mmtk.usedBytes() < mmtk.heap_size);
    // ...and the survivor crossed every collection intact. Read through `env[0]`,
    // not the `keep` local: SemiSpace copies survivors, so what the collector
    // updated is the root *slot* it was handed. `keep` is a private copy naming a
    // from-space cell that has been abandoned — dereferencing it faults.
    try std.testing.expectEqualStrings("survivor", env[0].cast(RString).slice());
}

test "an old object's reference to a young object survives a nursery collection" {
    var gc = Gc.init(std.testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit(); // withdraws the `registerHeap` below

    // Both root sources published *before* the first allocation. MMTk's heap is
    // process-global and the tests above have already filled it, so a collection can
    // fire inside `RArray.init` — which allocates twice (buffer, then array) and holds
    // the buffer across the second one. Without `registerHeap` the handle stack is
    // invisible to a bare heap.
    gc.registerHeap(&heap);
    var env = [_]Value{Value.absent}; // `rootWalk` skips immediates, so this is empty for now
    root_slots = &env;
    gc_roots.setRootWalker(rootWalk);
    defer gc_roots.setRootWalker(null);

    // Capacity 1: the single element slot written below is the entire point, and spare
    // capacity would just be buffer padding nothing traces.
    env[0] = try RArray.init(&heap, 1, Value.absent);

    // Promote the array and its buffer out of the nursery, so the store below is
    // genuinely old->young rather than a nursery-internal edge a nursery collection
    // would have traced anyway. Twice: the first collection copies them into the mature
    // space, the second runs with them already there.
    mmtk.forceGc();
    mmtk.forceGc();

    // The store this whole phase exists for. `young` is allocated *after* the promoting
    // collections, so it is in the nursery; `push` stores it into the promoted buffer
    // through `Heap.writeRef`. A nursery collection traces the nursery and the
    // remembered set and nothing else, so this edge is reachable *only* via the barrier
    // that `push` just ran.
    const young = try RString.init(&heap, "young", Value.absent);
    try env[0].cast(RArray).push(&heap, young);

    // Churn several heaps' worth of garbage to drive nursery collections. `young` is now
    // the one thing in the nursery that has to survive them, and the only reason it can
    // is the remembered set.
    const filler = "unreachable filler object";
    const count = (mmtk.heap_size / RString.cellSize(filler.len)) * 4;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        _ = try RString.init(&heap, filler, Value.absent);
    }

    // Read the element back through the container rather than through the `young`
    // local — the same discipline as the tests above, for the same reason. What the
    // collector repointed when it promoted the string is the buffer slot `push` wrote,
    // which is precisely the slot the barrier made visible.
    const elem = env[0].cast(RArray).slice()[0];
    try std.testing.expectEqualStrings("young", elem.cast(RString).slice());
    // And it did move, so the assertion above read a repointed slot rather than passing
    // on memory that merely happened to sit undisturbed.
    try std.testing.expect(elem.raw() != young.raw());
}

test "a handle keeps an otherwise-unreachable object alive across alloc-time GCs" {
    // The survivor and the garbage that churns over its cell have to be the same
    // length, or a reclaimed cell is not an exact fit for a filler and the clobber
    // this test detects can be missed. Tied together here rather than left to two
    // literals that happen to match.
    const kept = "pinned via a handle!";
    const filler = "xxxxxxxxxxxxxxxxxxxx";
    comptime std.debug.assert(kept.len == filler.len);

    var gc = Gc.init(std.testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit(); // withdraws the `registerHeap` below

    // An object reachable from NO frame root — only from the handle stack. This is
    // exactly `RArray.init`'s situation: a freshly-allocated cell held while a
    // second allocation (which may collect) runs.
    const pinned = try RString.init(&heap, kept, Value.absent);
    const scope = heap.scope();
    defer scope.release();
    const held = scope.holdRef(pinned);

    // Expose the heap's handles to the collector. A real run has a VM, which walks
    // them itself in `forEachRoot`; a bare heap has to publish them on its own. Then an
    // *empty* mutator walker, so the handle is the ONLY thing keeping `pinned` alive.
    gc.registerHeap(&heap);
    root_slots = &.{};
    gc_roots.setRootWalker(rootWalk);
    defer gc_roots.setRootWalker(null);

    // Allocate several heaps' worth of garbage: this forces MMTk to collect
    // repeatedly *and* the churn reuses reclaimed space. If the handle stack were
    // not scanned, `pinned` would not be copied out of from-space, and the next
    // cycle would hand that region straight to this garbage — clobbering the bytes
    // checked below.
    const cell = RString.cellSize(filler.len);
    const count = (mmtk.heap_size / cell) * 4;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        _ = try RString.init(&heap, filler, Value.absent);
    }

    // Survived only because `prizm_scan_roots` walks the handle stack. Remove that
    // (or the `holdRef`) and `pinned` is never copied out of from-space.
    //
    // Read through `held`, not `pinned`. That is not incidental — under SemiSpace
    // it is the second half of what the handle contract has to deliver.
    // `prizm_scan_roots` hands MMTk the *address* of the handle's slot, so a
    // copying plan both keeps the object alive and repoints the handle at where it
    // moved to. The `pinned` local beside it is the control: same value at the
    // start, dangling now, and nothing in the system could have fixed it.
    try std.testing.expectEqualStrings(kept, held.get().cast(RString).slice());
    try std.testing.expect(held.get().raw() != pinned.raw());
}

test "the VM's registered roots keep a live register value across alloc-time GCs" {
    const mem = std.testing.allocator;

    const filler = "unreachable filler object";
    // Enough iterations to churn several times the fixed heap, so MMTk's
    // alloc-time trigger fires repeatedly *inside* `eval` — the moment the mutator's
    // roots have to be discoverable, and the reason the registration spans an extent
    // rather than happening at some point of the VM's own choosing.
    const iters = (mmtk.heap_size / RString.cellSize(filler.len)) * 4;

    var fixture = fixtures.AllocLoop.init(@intCast(iters), filler);

    const vm = try vm_interp.VM.init(mem);
    defer vm.deinit(mem);

    // The ISeq is a heap cell too, so it needs the VM before it can be built — and it
    // needs no handle here, because `eval` puts it in a control frame before its first
    // allocation and `VM.forEachRoot` walks the frame chain.
    const result = try vm.eval(try fixture.build(vm.rt));

    // The survivor was reachable *only* through the VM's own root set — the register
    // file and value stack `VM.forEachRoot` walks, published by the `gc.register(vm)` in
    // `VM.init`. Remove that registration and the collector sees no roots at all, sweeps
    // the string mid-loop, and hands its cell to a filler, clobbering the bytes checked
    // here.
    const survivor = fixtures.AllocLoop.survivor;
    try std.testing.expectEqualStrings(survivor, result.cast(RString).slice());
}

test "an identity hash observed before a GenCopy promotion survives it" {
    var gc = Gc.init(std.testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    gc.registerHeap(&heap);
    var env = [_]Value{Value.absent};
    root_slots = &env;
    gc_roots.setRootWalker(rootWalk);
    defer gc_roots.setRootWalker(null);

    env[0] = try RString.init(&heap, "hashed", Value.absent);

    // Observed in the nursery, where the value is still derived from an address the
    // next collection will abandon. `VMObjectModel::copy` has to reserve the extra
    // word and pin it, driven by `get_size_when_copied` — the same contract the Zig
    // collector meets in `compactingSweep`.
    const observed = object.identityHash(env[0]);
    const before_size = object.sizeOf(env[0]);
    const from_addr = env[0].raw();

    mmtk.forceGc();

    try std.testing.expect(env[0].raw() != from_addr);
    try std.testing.expectEqual(observed, object.identityHash(env[0]));
    try std.testing.expectEqual(before_size + 8, object.sizeOf(env[0]));

    // A second collection, now with the word already inside the cell: carried by the
    // memcpy, so no further growth and the same value.
    mmtk.forceGc();
    try std.testing.expectEqual(observed, object.identityHash(env[0]));
    try std.testing.expectEqual(before_size + 8, object.sizeOf(env[0]));
}

test "the VM's permanent roots keep the bootstrap classes alive across alloc-time GCs" {
    const mem = std.testing.allocator;
    const vm = try vm_interp.VM.init(mem);
    defer vm.deinit(mem);

    // No `eval`, ever: the register file is the `qundef` fill, `sp` is 0, and the
    // handle stack is empty. So the class graph's only tie to the collector is the
    // `classes` walk in `VM.forEachRoot`, published for the VM's whole life by the
    // `gc.register` in `VM.init` rather than for the extent of an `eval`.

    // Churn cells that are an *exact* fit for an `RClass`, so an unrooted class cell
    // gets handed straight back out and overwritten rather than sitting undisturbed
    // and passing every assertion below by accident. The exact fit mattered most
    // under MarkSweep, whose free lists are size-segregated; SemiSpace bump-allocates
    // and would eventually land on the region either way, but keeping the fit makes
    // the clobber immediate and the test independent of the plan. Derived from the
    // two sizes rather than written as a literal so that growing `RClass` re-derives
    // the fit instead of silently losing it.
    const filler_len = @sizeOf(RClass) - @sizeOf(RString);
    comptime std.debug.assert(RString.cellSize(filler_len) == @sizeOf(RClass));
    var filler: [filler_len]u8 = undefined;
    @memset(&filler, 'x');
    const count = (mmtk.heap_size / @sizeOf(RClass)) * 4; // ~4x the heap, in garbage
    var i: usize = 0;
    while (i < count) : (i += 1) {
        _ = try vm.rt.newString(&filler);
    }

    // The cells are intact...
    try std.testing.expectEqualStrings(
        "Class",
        vm.rt.cClass.cast(RClass).class2name(),
    );
    try std.testing.expectEqualStrings(
        "String",
        vm.rt.cString.cast(RClass).class2name(),
    );
    // ...and still a coherent graph rather than merely unrecycled memory. Every edge
    // below is a reference the collector had to trace to get here — and, under a
    // moving plan, rewrite.
    //
    // `classOf(Integer)` is Integer's *metaclass*, not `Class`: the bootstrap gives
    // `Integer` a singleton class, so its header names that, and the metaclass's own
    // class is `Class`. This assertion used to read `cClass == classOf(cInteger)` and
    // had been failing since the bootstrap grew that metaclass — the collector was
    // never at fault, the assertion had simply stopped describing the graph. Going
    // through the metaclass is also the stronger check: two hops instead of one, and
    // `attached` is an edge nothing else in this test covers.
    const meta = vm.rt.classOf(vm.rt.cInteger);
    try std.testing.expectEqual(vm.rt.cInteger, meta.cast(RClass).attached);
    try std.testing.expectEqual(vm.rt.cClass, vm.rt.classOf(meta));
    try std.testing.expectEqual(
        vm.rt.cObject,
        vm.rt.cString.cast(RClass).super,
    );

    // And the constants still name them, which the `classes` walk alone would not have
    // saved: a constant's slot is a second reference to the same cell, in a second
    // table, and `forEachRoot` has to hand over both or a moving plan rewrites one and
    // leaves the other pointing at the old address.
    try std.testing.expectEqual(vm.rt.cString, vm.rt.constGet(vm.rt.symbols.lookup("String").?));
}

test "MMTk honours a pin: the object keeps its address while its neighbours move" {
    var gc = Gc.init(std.testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();
    gc.registerHeap(&heap);

    var env = [_]Value{ Value.absent, Value.absent };
    root_slots = &env;
    gc_roots.setRootWalker(rootWalk);
    defer gc_roots.setRootWalker(null);

    env[0] = try RString.init(&heap, "pinned for native code", Value.absent);
    env[1] = try RString.init(&heap, "ordinary", Value.absent);
    try std.testing.expect(heap.pin(env[0]));
    try std.testing.expect(heap.isPinned(env[0]));

    const pinned_addr = env[0].raw();

    // Enough garbage to drive real collections, including at least one full-heap
    // one, so the pinned object is offered to the defrag path rather than merely
    // left alone by an opportunistic nursery copy.
    const filler = "churn";
    const count = (mmtk.heap_size / RString.cellSize(filler.len)) * 2;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        _ = try RString.init(&heap, filler, Value.absent);
    }
    mmtk.forceGc();
    mmtk.forceGc();

    // The address survived, and so did the object. Unlike the Zig collector's
    // relocate-everything mode, Immix may legitimately leave the *unpinned* string
    // where it is too — so the control here is the read-back, not a "did move"
    // assertion the plan does not owe us.
    try std.testing.expectEqual(pinned_addr, env[0].raw());
    try std.testing.expect(heap.isPinned(env[0]));
    try std.testing.expectEqualStrings("pinned for native code", env[0].cast(RString).slice());
    try std.testing.expectEqualStrings("ordinary", env[1].cast(RString).slice());

    // Releasing reports that this call is what released it, and leaves the object
    // ordinary again.
    try std.testing.expect(heap.unpin(env[0]));
    try std.testing.expect(!heap.unpin(env[0]));
    try std.testing.expect(!heap.isPinned(env[0]));
}

/// Payload for the finalization test below. A process-global counter because the
/// `free` callback is a bare C function pointer with nowhere to put a context —
/// the same reason `rootWalk` is a global.
var data_frees: usize = 0;

fn countingFree(_: *anyopaque) callconv(.c) void {
    data_frees += 1;
}

const counting_type: data.DataType = .{ .name = "Counting", .free = countingFree };

test "MMTk runs a data object's free once it dies, and never for a live one" {
    var gc = Gc.init(std.testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();
    gc.registerHeap(&heap);

    var env = [_]Value{Value.absent};
    root_slots = &env;
    gc_roots.setRootWalker(rootWalk);
    defer gc_roots.setRootWalker(null);

    // Rooted for the whole test, so its finalizer must never run...
    var live_payload: u64 = 1;
    env[0] = try data.RData.init(&heap, Value.absent, &counting_type, &live_payload);

    const before = data_frees;

    // ...and one that is unreachable the instant it is returned.
    var dead_payload: u64 = 2;
    _ = try data.RData.init(&heap, Value.absent, &counting_type, &dead_payload);

    // Three collections, not one. MMTk's finalizer processing resurrects: the first
    // collection discovers the death and queues the object, `resume_mutators` runs
    // `free` at the end of it. The extra ones cover the reclamation that follows and
    // would expose a double-run.
    mmtk.forceGc();
    mmtk.forceGc();
    mmtk.forceGc();

    try std.testing.expectEqual(before + 1, data_frees);

    // The survivor is intact, still holds its payload, and did not finalize — a
    // finalizer table that forgot to trace, or forgot to forward across a move,
    // fails right here.
    try std.testing.expect(object.isData(env[0]));
    try std.testing.expectEqual(
        @as(?*anyopaque, &live_payload),
        data.RData.unwrap(env[0], &counting_type),
    );
}
