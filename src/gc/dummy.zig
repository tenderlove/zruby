const std = @import("std");
const Value = @import("../value.zig").Value;
const object = @import("../object.zig");
const Heap = @import("../heap.zig").Heap;

/// A tracing mark-sweep collector — the in-Zig stand-in for an MMTk `MarkSweep`
/// plan. It is deliberately written against the *same three VM hooks* the MMTk
/// binding will use, so proving it correct here proves the hook surface is
/// sufficient before any Rust is involved:
///
///   * roots        — `anytype.forEachRoot(ctx, visit)` (`vm.interpreter.VM`)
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
    /// `gc_stress`); `afterCollect` clears it.
    ///
    /// Arming and collecting are separate because they cannot happen at the same
    /// place: the request is raised inside `alloc`, where the new cell is already
    /// on `cells` but is not yet reachable from any root, so a collection there
    /// would reclaim it. Nothing acts on the flag today — this collector is one
    /// you call, not one the mutator drives (see `collect`).
    gc_requested: bool = false,
    /// Ruby's `GC.stress`: arm after *every* allocation rather than at a
    /// threshold. Off in production; tests flip it on to ask for the collector at
    /// maximum frequency.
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
    /// thread and pulls roots across the C ABI). This collector is called
    /// synchronously with both its root sources in hand — `roots` and `heap` are
    /// `collect`'s two parameters — so all four of these are no-ops, present only
    /// to match the backend-agnostic `Gc` interface.
    ///
    /// `register`/`unregister` are the VM's, for the VM's whole life — mutator and
    /// permanent roots alike, since `VM.forEachRoot` walks both.
    /// `registerHeap`/`unregisterHeap` publish a `Heap`'s temp-root scope on its own,
    /// which only a test with no VM needs.
    ///
    /// `roots` is `anytype` to match `collect`, which duck-types its root source on
    /// `forEachRoot`: `vm.interpreter.VM` in a real run, a fixed slot array in the
    /// tests below.
    pub fn register(_: *Gc, _: anytype) void {}
    pub fn unregister(_: *Gc) void {}
    pub fn registerHeap(_: *Gc, _: *Heap) void {}
    pub fn unregisterHeap(_: *Gc, _: *Heap) void {}

    /// Allocate one object cell of `size` bytes, 8-byte aligned (allocating as
    /// `u64` guarantees the alignment `Value` requires) and record it for the
    /// sweeper. The returned slice is the raw cell; the caller writes the header.
    pub fn alloc(self: *Gc, size: usize) ![]u64 {
        const nwords = (size + 7) / 8;
        const words = try self.backing.alloc(u64, nwords);
        errdefer self.backing.free(words);
        try self.cells.append(self.backing, words);
        // The allocation slow path only *arms* a collection; something else runs
        // it later, from somewhere the root set is complete. Collecting here —
        // where the new object isn't yet stored anywhere a root can reach — would
        // reclaim it immediately.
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

    /// Whether `v`'s cell is still live — tracked by the collector rather than swept.
    /// The per-object counterpart to `cellCount`: it lets a test assert the fate of a
    /// *specific* object after a `collect` ("this survived", "that was reclaimed")
    /// instead of counting totals, which couples tests to unrelated allocation. Linear
    /// in the live set, which is fine for tests. Zig-collector only — MMTk owns liveness
    /// and exposes none.
    pub fn isLive(self: *const Gc, v: Value) bool {
        if (!v.isHeapObject()) return false;
        const addr = @intFromPtr(v.asHeapPtr());
        for (self.cells.items) |words| {
            if (@intFromPtr(words.ptr) == addr) return true;
        }
        return false;
    }

    /// Ask for a collection regardless of heap size — the hook behind an explicit
    /// `GC.start`. Records the request only; `afterCollect` retires it.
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
        // nested allocation (e.g. `newArray`'s buffer) that are in no root slot
        // yet. This collector only ever runs between whole instructions, where
        // the scope is empty, so it is a no-op in practice today; it keeps the
        // two collectors' root sets identical and stays correct if this one ever
        // becomes alloc-triggered.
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
/// same `forEachRoot` contract `vm.interpreter.VM` does. Keeps the GC tests free
/// of the compiler and the VM.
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

    // Classless cells throughout these tests (`Value.absent`, CRuby's `klass == 0`):
    // the class table is the VM's, and sizing, tracing and sweeping never read it.
    // `newClass` is the exception, since a class graph is what it is under test.
    const keep = try object.RString.init(&heap,"rooted", Value.absent);
    _ = try object.RString.init(&heap,"garbage 1", Value.absent); // reachable from nothing
    _ = try object.RString.init(&heap,"garbage 2", Value.absent);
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

    const arr_v = try object.RArray.init(&heap,2, Value.absent);
    const arr = object.cast(object.RArray, arr_v);
    const inner = try object.RString.init(&heap,"held only by the array", Value.absent);
    arr.push(&heap, inner);
    _ = try object.RString.init(&heap,"unreachable", Value.absent); // dropped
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
    const a = try object.RArray.init(&heap,1, Value.absent);
    const b = try object.RArray.init(&heap,1, Value.absent);
    object.cast(object.RArray, a).push(&heap, b);
    object.cast(object.RArray, b).push(&heap, a); // cycle
    _ = try object.RArray.init(&heap,1, Value.absent); // unrooted garbage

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

    _ = try object.RString.init(&heap,"x", Value.absent);
    _ = try object.RArray.init(&heap,3, Value.absent); // handle + buffer

    var slots = [_]Value{ Value.qnil, Value.fromInt(42) }; // no heap objects
    var roots = Roots{ .slots = &slots };
    const stats = gc.collect(&heap, &roots);

    try testing.expectEqual(3, stats.freed); // string + array handle + array buffer
    try testing.expectEqual(0, gc.cellCount());
}

test "a requested collection is armed, then retired by afterCollect" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const keep = try object.RString.init(&heap,"survivor", Value.absent);
    _ = try object.RString.init(&heap,"garbage", Value.absent);
    // Two cells is nowhere near the threshold, so nothing armed it on its own.
    try testing.expect(!gc.gc_requested);

    // The hook behind `GC.start`. All it does is record the wish; whoever runs the
    // collector is the one who acts on it.
    gc.requestGc();
    try testing.expect(gc.gc_requested);

    var slots = [_]Value{keep};
    var roots = Roots{ .slots = &slots };
    const stats = gc.collect(&heap, &roots);
    try testing.expectEqual(1, stats.freed);

    // Collecting does *not* clear the request — `afterCollect` does, and it needs the
    // live count to set the next threshold, which is why it is a second call rather than
    // the tail of `collect`. Nothing pairs them for you: the two were only ever paired by
    // one caller, so a caller that cares about the threshold has to pair them itself.
    try testing.expect(gc.gc_requested);
    gc.afterCollect(stats.live);
    try testing.expect(!gc.gc_requested);
    // One cell live, so the doubling lands under the floor and the floor wins.
    try testing.expectEqual(Gc.initial_gc_cells, gc.next_gc_cells);

    // `GC.stress`: arm after *every* allocation, however small the heap.
    gc.gc_stress = true;
    _ = try object.RString.init(&heap,"armed the moment it exists", Value.absent);
    try testing.expect(gc.gc_requested);
    gc.gc_stress = false;

    // Above the floor it is the doubling that decides. Two cells live here — the survivor
    // and the string just allocated — so the next collection is due at four.
    gc.min_gc_cells = 1;
    gc.afterCollect(gc.cellCount());
    try testing.expectEqual(2, gc.cellCount());
    try testing.expectEqual(2 * Gc.heap_growth, gc.next_gc_cells);
}

test "a class with no name in the table lives and dies with its instances" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    // What `Class.new` produces: a class the runtime has no name for and does not
    // root. This is the case a class *table* could not express — an entry indexed by
    // an ever-growing id is a strong root, so a program generating classes at runtime
    // would never be able to reclaim one.
    const anon = try object.RClass.init(&heap,Value.qnil, Value.absent, Value.absent);
    const inst = try object.RString.init(&heap,"an instance", anon);

    // Rooting only the *instance*: the class survives because the instance's header
    // references it, traced by `forEachReference` like any other slot.
    var live = [_]Value{inst};
    var live_roots = Roots{ .slots = &live };
    const kept = gc.collect(&heap, &live_roots);
    try testing.expectEqual(0, kept.freed);
    try testing.expectEqual(2, kept.live);
    try testing.expectEqual(Value.qnil, object.cast(object.RClass, anon).classpath);

    // Drop the instance and the class goes with it — both cells, in one collection.
    var empty = [_]Value{};
    var empty_roots = Roots{ .slots = &empty };
    const swept = gc.collect(&heap, &empty_roots);
    try testing.expectEqual(2, swept.freed);
    try testing.expectEqual(0, swept.live);
}

test "a class traces its constant table, so a constant-only value survives" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    // A value reachable *only* as one of a class's constants: in no register, on no
    // stack, named by no other table. `constSet` interns nothing, so a bare `SymbolId`
    // stands in for the name — the table only ever compares them for equality.
    const name: @import("../symbol.zig").SymbolId = @enumFromInt(1);
    const holder = try object.RClass.init(&heap,Value.qnil, Value.absent, Value.absent);
    const secret = try object.RString.init(&heap,"only reachable via the constant", Value.absent);
    try object.cast(object.RClass, holder).constSet(&heap, name, secret);
    const garbage = try object.RString.init(&heap,"unrooted garbage", Value.absent);

    // Root only the class. The secret survives via class -> const_table -> value; the
    // garbage, which nothing references, is reclaimed.
    var slots = [_]Value{holder};
    var roots = Roots{ .slots = &slots };
    _ = gc.collect(&heap, &roots);
    try testing.expect(gc.isLive(secret));
    try testing.expect(!gc.isLive(garbage));
    try testing.expectEqual(secret, object.cast(object.RClass, holder).constGet(name));
    try testing.expectEqualStrings("only reachable via the constant", object.cast(object.RString, secret).slice());
}

test "a second collection with the same roots frees nothing more" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const keep = try object.RString.init(&heap,"survivor", Value.absent);
    _ = try object.RString.init(&heap,"garbage", Value.absent);

    var slots = [_]Value{keep};
    var roots = Roots{ .slots = &slots };

    const first = gc.collect(&heap, &roots);
    try testing.expectEqual(1, first.freed);

    const second = gc.collect(&heap, &roots); // idempotent when roots unchanged
    try testing.expectEqual(0, second.freed);
    try testing.expectEqual(1, second.live);
}
