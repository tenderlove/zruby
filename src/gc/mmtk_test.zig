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
const RArray = @import("../array.zig").RArray;
const object = @import("../object.zig");
const data = @import("../data.zig");
const Value = @import("../value.zig").Value;
const mmtk = @import("mmtk_ffi.zig");
const Process = @import("../process.zig").Process;

const testing = std.testing;

test "MMTk collects at allocation, reclaiming garbage without a forced GC" {
    const proc = try Process.init(testing.allocator);
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();

    // One object we keep reachable for the whole run, held on the handle stack — a
    // real VM root the collector walks — so collections that fire *during* the loop
    // below keep it alive.
    const scope = proc.newScope();
    defer scope.release();
    const keep = scope.holdRef(try RString.init(rt, "survivor", Value.absent));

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
        _ = try RString.init(rt, filler, Value.absent);
    }

    // The live set stayed bounded — garbage was reclaimed, not accumulated...
    try std.testing.expect(mmtk.usedBytes() < mmtk.heap_size);
    // ...and the survivor crossed every collection intact. Read through the handle,
    // not a raw local: SemiSpace copies survivors, so what the collector updated is
    // the slot it was handed. A private copy would name an abandoned from-space cell.
    try std.testing.expectEqualStrings("survivor", keep.get().cast(RString).slice());
}

test "an old object's reference to a young object survives a nursery collection" {
    const proc = try Process.init(testing.allocator);
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();

    const scope = proc.newScope();
    defer scope.release();

    // Capacity 1: the single element slot written below is the entire point, and spare
    // capacity would just be buffer padding nothing traces. Held on the handle stack,
    // which the VM's root walk scans.
    const arr = scope.holdRef(try RArray.init(rt, 1, Value.absent));

    // Promote the array and its buffer out of the nursery, so the store below is
    // genuinely old->young rather than a nursery-internal edge a nursery collection
    // would have traced anyway. Twice: the first collection copies them into the mature
    // space, the second runs with them already there.
    proc.runtime().collectNow();
    proc.runtime().collectNow();

    // The store this whole phase exists for. `young` is allocated *after* the promoting
    // collections, so it is in the nursery; `push` stores it into the promoted buffer
    // through `Heap.writeRef`. A nursery collection traces the nursery and the
    // remembered set and nothing else, so this edge is reachable *only* via the barrier
    // that `push` just ran.
    const young = try RString.init(rt, "young", Value.absent);
    const young_addr = young.raw();
    try arr.get().cast(RArray).push(rt, young);

    // Churn several heaps' worth of garbage to drive nursery collections. `young` is now
    // the one thing in the nursery that has to survive them, and the only reason it can
    // is the remembered set.
    const filler = "unreachable filler object";
    const count = (mmtk.heap_size / RString.cellSize(filler.len)) * 4;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        _ = try RString.init(rt, filler, Value.absent);
    }

    // Read the element back through the container rather than through a raw local — the
    // same discipline as the tests above, for the same reason. What the collector
    // repointed when it promoted the string is the buffer slot `push` wrote, which is
    // precisely the slot the barrier made visible.
    const elem = arr.get().cast(RArray).slice()[0];
    try std.testing.expectEqualStrings("young", elem.cast(RString).slice());
    // And it did move, so the assertion above read a repointed slot rather than passing
    // on memory that merely happened to sit undisturbed.
    try std.testing.expect(elem.raw() != young_addr);
}

test "a handle keeps an otherwise-unreachable object alive across alloc-time GCs" {
    // The survivor and the garbage that churns over its cell have to be the same
    // length, or a reclaimed cell is not an exact fit for a filler and the clobber
    // this test detects can be missed. Tied together here rather than left to two
    // literals that happen to match.
    const kept = "pinned via a handle!";
    const filler = "xxxxxxxxxxxxxxxxxxxx";
    comptime std.debug.assert(kept.len == filler.len);

    const proc = try Process.init(testing.allocator);
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();

    // An object reachable from NO frame root — only from the handle stack. This is
    // exactly `RArray.init`'s situation: a freshly-allocated cell held while a
    // second allocation (which may collect) runs. The VM walks the handle stack in
    // `forEachRoot`, so the hold is the only thing keeping it alive.
    const scope = proc.newScope();
    defer scope.release();
    const held = scope.holdRef(try RString.init(rt, kept, Value.absent));
    const start_addr = held.get().raw();

    // Allocate several heaps' worth of garbage: this forces MMTk to collect
    // repeatedly *and* the churn reuses reclaimed space. If the handle stack were
    // not scanned, the object would not be copied out of from-space, and the next
    // cycle would hand that region straight to this garbage — clobbering the bytes
    // checked below.
    const cell = RString.cellSize(filler.len);
    const count = (mmtk.heap_size / cell) * 4;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        _ = try RString.init(rt, filler, Value.absent);
    }

    // Survived only because the handle stack is scanned. Read through `held`, not a raw
    // copy: `zruby_scan_roots` hands MMTk the *address* of the handle's slot, so a
    // copying plan both keeps the object alive and repoints the handle at where it moved
    // to. `start_addr` is the control — the pre-collection address, dangling now.
    try std.testing.expectEqualStrings(kept, held.get().cast(RString).slice());
    try std.testing.expect(held.get().raw() != start_addr);
}

/// Several heaps' worth of garbage, which drives nursery collections.
fn churn(rt: *@import("../runtime.zig").Runtime) void {
    const filler = "unreachable filler object";
    const count = (mmtk.heap_size / RString.cellSize(filler.len)) * 4;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        _ = RString.init(rt, filler, Value.absent) catch unreachable;
    }
}

test "an identity hash observed before a GenCopy promotion survives it" {
    const proc = try Process.init(testing.allocator);
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();

    const scope = proc.newScope();
    defer scope.release();
    const v = scope.holdRef(try RString.init(rt, "hashed", Value.absent));

    // Observed in the nursery, where the value is still derived from an address the
    // next collection will abandon. `VMObjectModel::copy` has to reserve the extra
    // word and pin it, driven by `get_size_when_copied` — the same contract the Zig
    // collector meets in `compactingSweep`.
    const observed = object.identityHash(v.get());
    const before_size = object.sizeOf(v.get());
    const from_addr = v.get().raw();

    // Nursery collections, which copy; a forced one is full-heap and marks in place.
    churn(rt);

    try std.testing.expect(v.get().raw() != from_addr);
    try std.testing.expectEqual(observed, object.identityHash(v.get()));
    try std.testing.expectEqual(before_size + 8, object.sizeOf(v.get()));

    // A second collection, now with the word already inside the cell: carried by the
    // memcpy, so no further growth and the same value.
    proc.runtime().collectNow();
    try std.testing.expectEqual(observed, object.identityHash(v.get()));
    try std.testing.expectEqual(before_size + 8, object.sizeOf(v.get()));
}

test "MMTk honours a pin: the object keeps its address while its neighbours move" {
    const proc = try Process.init(testing.allocator);
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const heap = rt.heap;

    const scope = proc.newScope();
    defer scope.release();
    const pinned = scope.holdRef(try RString.init(rt, "pinned for native code", Value.absent));
    const ordinary = scope.holdRef(try RString.init(rt, "ordinary", Value.absent));
    try std.testing.expect(heap.pin(pinned.get()));
    try std.testing.expect(heap.isPinned(pinned.get()));

    const pinned_addr = pinned.get().raw();

    // Enough garbage to drive real collections, including at least one full-heap
    // one, so the pinned object is offered to the defrag path rather than merely
    // left alone by an opportunistic nursery copy.
    const filler = "churn";
    const count = (mmtk.heap_size / RString.cellSize(filler.len)) * 2;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        _ = try RString.init(rt, filler, Value.absent);
    }
    proc.runtime().collectNow();
    proc.runtime().collectNow();

    // The address survived, and so did the object. Unlike the Zig collector's
    // relocate-everything mode, Immix may legitimately leave the *unpinned* string
    // where it is too — so the control here is the read-back, not a "did move"
    // assertion the plan does not owe us.
    try std.testing.expectEqual(pinned_addr, pinned.get().raw());
    try std.testing.expect(heap.isPinned(pinned.get()));
    try std.testing.expectEqualStrings("pinned for native code", pinned.get().cast(RString).slice());
    try std.testing.expectEqualStrings("ordinary", ordinary.get().cast(RString).slice());

    // Releasing reports that this call is what released it, and leaves the object
    // ordinary again.
    try std.testing.expect(heap.unpin(pinned.get()));
    try std.testing.expect(!heap.unpin(pinned.get()));
    try std.testing.expect(!heap.isPinned(pinned.get()));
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
    const proc = try Process.init(testing.allocator);
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();

    const scope = proc.newScope();
    defer scope.release();

    // Rooted for the whole test, so its finalizer must never run...
    var live_payload: u64 = 1;
    const live = scope.holdRef(try data.RData.init(rt, Value.absent, &counting_type, &live_payload));

    const before = data_frees;

    // ...and one that is unreachable the instant it is returned.
    var dead_payload: u64 = 2;
    _ = try data.RData.init(rt, Value.absent, &counting_type, &dead_payload);

    // The first collection finds it dead and runs `free`; the others would expose a
    // double run.
    proc.runtime().collectNow();
    proc.runtime().collectNow();
    proc.runtime().collectNow();

    try std.testing.expectEqual(before + 1, data_frees);

    // The survivor is intact, still holds its payload, and did not finalize — a
    // finalizer table that forgot to trace, or forgot to forward across a move,
    // fails right here.
    try std.testing.expect(live.get().isData());
    try std.testing.expectEqual(
        @as(?*anyopaque, &live_payload),
        data.RData.unwrap(live.get(), &counting_type),
    );
}

test "a promoted weak list drops a young entry that dies in a nursery collection" {
    const WeakList = @import("../weak_list.zig").WeakList;
    const proc = try Process.init(testing.allocator);
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();

    const scope = proc.newScope();
    defer scope.release();
    const list = scope.holdRef(try WeakList.initDefault(rt));
    proc.runtime().collectNow();
    proc.runtime().collectNow();

    // Young, and stored into the promoted list through the barrier, which is the only
    // reason a nursery collection scans the list and sees these slots.
    const held = scope.holdRef(try RString.init(rt, "held", Value.absent));
    const held_addr = held.get().raw();
    list.set(try WeakList.append(rt, list.get(), held.get()));
    list.set(try WeakList.append(rt, list.get(), try RString.init(rt, "dropped", Value.absent)));

    const filler = "unreachable filler object";
    const count = (mmtk.heap_size / RString.cellSize(filler.len)) * 4;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        _ = try RString.init(rt, filler, Value.absent);
    }

    const entries = list.get().cast(WeakList).slots();
    try testing.expectEqual(held.get(), entries[0]);
    try testing.expectEqualStrings("held", entries[0].cast(RString).slice());
    try testing.expect(held.get().raw() != held_addr);
    try testing.expectEqual(Value.qnil, entries[1]);
}

test "a finished Process leaves nothing in the MMTk heap, and runs its finalizers first" {
    const baseline = mmtk.usedBytes();
    const before = data_frees;
    {
        const proc = try Process.init(testing.allocator);
        defer proc.deinit(testing.allocator);
        const rt = proc.runtime();
        // Reachable right up to `deinit`: a constant, which nothing but the end of the
        // Process can drop.
        var payload: u8 = 0;
        const obj = try data.RData.init(rt, Value.absent, &counting_type, &payload);
        try rt.constSet(rt.cObject, try rt.intern("Held"), obj);
        _ = try proc.evalString(testing.allocator, "Big = Array.new(20000) { |i| i.to_s }; nil");
    }
    try testing.expectEqual(before + 1, data_frees);
    // Page-granular, and boot leaves MMTk some blocks of its own; what matters is
    // that the Process's own allocation didn't stay behind.
    try testing.expect(mmtk.usedBytes() <= baseline + mmtk.heap_size / 16);
}
