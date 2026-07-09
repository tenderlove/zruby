const std = @import("std");
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const Heap = object.Heap;
const Interpreter = @import("interpreter.zig").Interpreter;

/// A tracing mark-sweep collector — the in-Zig stand-in for an MMTk `MarkSweep`
/// plan. It is deliberately written against the *same three VM hooks* the MMTk
/// binding will use, so proving it correct here proves the hook surface is
/// sufficient before any Rust is involved:
///
///   * roots        — `anytype.forEachRoot(ctx, visit)` (e.g. `Interpreter.Frame`)
///   * object graph — `object.forEachReference` (MMTk `Scanning::scan_object`)
///   * reclamation  — `Gc.cells` + `object.finalize` (sweep)
///
/// The mark bit lives in **side metadata** — a set of marked object addresses,
/// out of band from the object header — mirroring MMTk, which keeps mark bits
/// in a side table so the header stays pure VM state. (A real plan uses a
/// bitmap computed from the address; a hash set is the same idea without
/// controlling the heap's layout.)
///
/// Non-moving: it never relocates an object, so the `*Value` slots the hooks
/// hand out are only read, never rewritten. A copying plan would write through
/// them — the reason every hook deals in `*Value` rather than `Value`.
pub const Gc = struct {
    /// Live-cell count at which the next allocation arms a collection.
    /// Recomputed after each collection by heap-doubling, so amortized GC cost
    /// stays proportional to live size.
    pub const initial_gc_cells: usize = 128;
    pub const heap_growth: usize = 2;

    backing: std.mem.Allocator,

    /// Every live object cell, in allocation order. `alloc` appends; the sweep
    /// phase compacts this list, dropping the cells it reclaims.
    cells: std.ArrayList([]u64) = .empty,
    /// Collect once `cells` reaches this many entries. See `afterCollect`.
    next_gc_cells: usize = initial_gc_cells,
    /// Floor for `next_gc_cells`, so a near-empty heap doesn't collect on every
    /// cell.
    min_gc_cells: usize = initial_gc_cells,

    /// Allocation-driven collection trigger. `alloc` *sets* this when the
    /// live-cell count reaches `next_gc_cells` (or unconditionally under
    /// `gc_stress`); the mutator *clears* it by collecting at its next
    /// safepoint. Splitting "a GC is wanted" (raised mid-allocation, before the
    /// new object is rooted) from "a GC happens" (only at a safepoint, where the
    /// root set is complete) is the whole reason safepoints exist.
    gc_requested: bool = false,
    /// Ruby's `GC.stress`: arm a collection at the next safepoint after *every*
    /// allocation. Off in production; tests flip it on to exercise the collector
    /// — and the safepoint discipline — at maximum frequency.
    gc_stress: bool = false,

    /// Side metadata: the address of every object marked live this cycle.
    /// `contains` is "is marked?"; inserting is "mark it".
    marks: std.AutoHashMapUnmanaged(usize, void) = .empty,
    /// The gray stack: marked-but-not-yet-scanned objects. Draining it to empty
    /// is the transitive closure.
    worklist: std.ArrayList(Value) = .empty,

    pub const Stats = struct {
        /// Objects reclaimed this collection.
        freed: usize,
        /// Objects still live after this collection.
        live: usize,
    };

    pub fn init(backing: std.mem.Allocator) Gc {
        return .{ .backing = backing };
    }

    /// Root registration is an MMTk-only concern (its collector runs on a worker
    /// thread and pulls roots across the C ABI). The in-Zig collector is called
    /// synchronously with its root source in hand, so these are no-ops — present
    /// only to match the backend-agnostic `Gc` interface `run` uses.
    pub fn register(_: *Gc, _: *Interpreter.Frame, _: *Heap) void {}
    pub fn unregister(_: *Gc) void {}

    /// Allocate one object cell of `size` bytes, 8-byte aligned (allocating as
    /// `u64` guarantees the alignment `Value` requires) and record it for the
    /// sweeper. The returned slice is the raw cell; the caller writes the header.
    pub fn alloc(self: *Gc, size: usize) ![]u64 {
        const nwords = (size + 7) / 8;
        const words = try self.backing.alloc(u64, nwords);
        errdefer self.backing.free(words);
        try self.cells.append(self.backing, words);
        // The allocation slow path only *arms* a collection; the mutator runs it
        // later, at a safepoint. Collecting here — where the new object isn't yet
        // stored anywhere a root can reach — would reclaim it immediately.
        if (self.gc_stress or self.cells.items.len >= self.next_gc_cells) {
            self.gc_requested = true;
        }
        return words;
    }

    pub fn writeRef(_: *Gc, obj: Value, slot: *Value, value: Value) void {
        slot.* = value;
        _ = obj; // consumed by the barrier once a generational plan lands
    }

    /// Number of live object cells currently tracked — a cheap handle for tests
    /// to observe what a collection reclaimed.
    pub fn cellCount(self: *const Gc) usize {
        return self.cells.items.len;
    }

    /// Force a collection at the next safepoint, regardless of heap size — the
    /// hook behind an explicit `GC.start`.
    pub fn requestGc(self: *Gc) void {
        self.gc_requested = true;
    }

    /// Clear the trigger after a collection reclaimed the heap down to `live`
    /// cells, and set the next threshold by heap-doubling.
    pub fn afterCollect(self: *Gc, live: usize) void {
        self.gc_requested = false;
        self.next_gc_cells = @max(self.min_gc_cells, live * heap_growth);
    }

    pub fn deinit(self: *Gc) void {
        // The Gc owns every object cell, so shutdown finalizes and frees them all
        // here — no collection required to avoid leaks at teardown.
        for (self.cells.items) |words| {
            object.finalize(Value.fromRaw(@intFromPtr(words.ptr)), self.backing);
            self.backing.free(words);
        }
        self.cells.deinit(self.backing);
        self.marks.deinit(self.backing);
        self.worklist.deinit(self.backing);
    }

    fn mark(self: *Gc, backing: std.mem.Allocator, slot: *Value) void {
        const obj = slot.*;
        std.debug.assert(obj.isHeapObject());
        const gop = self.marks.getOrPut(backing, obj.raw()) catch @panic("GC OOM");
        if (gop.found_existing) return;
        self.worklist.append(backing, obj) catch @panic("GC OOM");
    }

    pub fn collect(self: *Gc, heap: *Heap, roots: anytype) Stats {
        const backing = self.backing;

        // A fresh cycle starts with nothing marked. Retain the capacity so
        // repeated collections don't re-grow the table.
        self.marks.clearRetainingCapacity();
        self.worklist.clearRetainingCapacity();

        // --- mark: seed from roots, then trace to fixpoint ---
        const Ctx = struct { gc: *Gc, backing: std.mem.Allocator };
        var ctx = Ctx{ .gc = self, .backing = backing };
        roots.forEachRoot(&ctx, struct {
            fn f(c: *Ctx, slot: *Value) void {
                c.gc.mark(c.backing, slot);
            }
        }.f);

        // Also seed from the temp-root handle scope: objects pinned across a
        // nested allocation (e.g. `newArray`'s buffer) that aren't in a frame
        // env yet. The Zig collector only runs at safepoints — between whole
        // instructions — where the scope is normally empty, so this is a no-op
        // in practice today; it keeps the two collectors' root sets identical
        // and stays correct if the Zig collector ever becomes alloc-triggered.
        for (heap.temp_roots[0..heap.temp_root_len]) |slot| {
            self.mark(backing, slot);
        }

        while (self.worklist.pop()) |obj| {
            object.forEachReference(obj, &ctx, struct {
                fn f(c: *Ctx, slot: *Value) void {
                    c.gc.mark(c.backing, slot);
                }
            }.f);
        }

        // --- sweep: keep marked cells, reclaim the rest, in place ---
        var write: usize = 0;
        var freed: usize = 0;
        for (self.cells.items) |words| {
            const addr = @intFromPtr(words.ptr);
            if (self.marks.contains(addr)) {
                self.cells.items[write] = words;
                write += 1;
            } else {
                self.finalizeAndFree(words);
                freed += 1;
            }
        }
        self.cells.shrinkRetainingCapacity(write);

        return .{ .freed = freed, .live = write };
    }

    inline fn finalizeAndFree(self: *Gc, words: []u64) void {
        object.finalize(Value.fromRaw(@intFromPtr(words.ptr)), self.backing);
        self.backing.free(words);
    }
};

const testing = std.testing;

/// A minimal root source for tests: a fixed set of `Value` slots, exposing the
/// same `forEachRoot` contract as `Interpreter.Frame`. Keeps the GC tests free
/// of the interpreter's CFG machinery.
const Roots = struct {
    slots: []Value,
    fn forEachRoot(self: *Roots, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        for (self.slots) |*slot| {
            if (slot.isHeapObject()) visit(ctx, slot);
        }
    }
};

test "sweep reclaims objects no root points at, keeps the rooted ones" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const keep = try heap.newString("rooted");
    _ = try heap.newString("garbage 1"); // reachable from nothing
    _ = try heap.newString("garbage 2");
    try testing.expectEqual(3, gc.cellCount());

    var slots = [_]Value{keep};
    var roots = Roots{ .slots = &slots };
    const stats = gc.collect(&heap, &roots);

    try testing.expectEqual(2, stats.freed);
    try testing.expectEqual(1, stats.live);
    try testing.expectEqual(1, gc.cellCount());
    // The survivor is untouched and still usable.
    try testing.expectEqualStrings("rooted", object.cast(object.RString, keep).slice());
}

test "tracing keeps objects reachable only transitively through an array" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const arr_v = try heap.newArray(2);
    const arr = object.cast(object.RArray, arr_v);
    const inner = try heap.newString("held only by the array");
    arr.push(&heap, inner);
    _ = try heap.newString("unreachable"); // dropped
    // Array handle + its buffer + inner string + unreachable string.
    try testing.expectEqual(4, gc.cellCount());

    // Only the array is a root; the inner string must survive via tracing
    // through the array's buffer (array -> buffer -> inner).
    var slots = [_]Value{arr_v};
    var roots = Roots{ .slots = &slots };
    const stats = gc.collect(&heap, &roots);

    try testing.expectEqual(1, stats.freed); // only the unreachable string
    try testing.expectEqual(3, stats.live); // handle, buffer, inner
    try testing.expectEqualStrings("held only by the array", object.cast(object.RString, inner).slice());
}

test "a reference cycle does not wedge the mark phase" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    // a <-> b, both reachable from a root; plus one piece of garbage. Each
    // array is two cells (handle + buffer), so six cells in all.
    const a = try heap.newArray(1);
    const b = try heap.newArray(1);
    object.cast(object.RArray, a).push(&heap, b);
    object.cast(object.RArray, b).push(&heap, a); // cycle
    _ = try heap.newArray(1); // unrooted garbage

    var slots = [_]Value{a};
    var roots = Roots{ .slots = &slots };
    const stats = gc.collect(&heap, &roots); // must terminate despite the cycle

    try testing.expectEqual(2, stats.freed); // the garbage array: handle + buffer
    try testing.expectEqual(4, stats.live); // a, b, and both their buffers
}

test "collecting with no live roots reclaims everything" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    _ = try heap.newString("x");
    _ = try heap.newArray(3); // handle + buffer

    var slots = [_]Value{ Value.qnil, Value.fromInt(42) }; // no heap objects
    var roots = Roots{ .slots = &slots };
    const stats = gc.collect(&heap, &roots);

    try testing.expectEqual(3, stats.freed); // string + array handle + array buffer
    try testing.expectEqual(0, gc.cellCount());
}

test "a second collection with the same roots frees nothing more" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const keep = try heap.newString("survivor");
    _ = try heap.newString("garbage");

    var slots = [_]Value{keep};
    var roots = Roots{ .slots = &slots };

    const first = gc.collect(&heap, &roots);
    try testing.expectEqual(1, first.freed);

    const second = gc.collect(&heap, &roots); // idempotent when roots unchanged
    try testing.expectEqual(0, second.freed);
    try testing.expectEqual(1, second.live);
}
