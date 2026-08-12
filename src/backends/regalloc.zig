const std = @import("std");
const ir = @import("../frontend/ir.zig");
const Interval = @import("../frontend/function.zig").Interval;

const FreeReg = union(enum) {
    failed, // couldn't allocate
    assigned, // success
};

/// Increasing start position, ties broken by instruction id.
fn startOrder(_: void, a: *Interval, b: *Interval) std.math.Order {
    if (a.start() != b.start()) return std.math.order(a.start(), b.start());
    return std.math.order(a.instruction_id, b.instruction_id);
}

/// `unhandled` from Wimmer Figure 5: intervals still needing a location, popped
/// in increasing start order.
pub const UnhandledQueue = std.PriorityQueue(*Interval, void, startOrder);

/// Build `unhandled` from the id-indexed interval array that `buildIntervals`
/// returns. Intervals that are never live (no output operand, or dead) have no
/// ranges and are skipped.
pub fn buildUnhandled(mem: std.mem.Allocator, intervals: []Interval) !UnhandledQueue {
    var unhandled: UnhandledQueue = .empty;
    errdefer unhandled.deinit(mem);
    try unhandled.ensureTotalCapacity(mem, intervals.len);
    for (intervals) |*iv| {
        if (iv.ranges.items.len == 0) continue;
        try unhandled.push(mem, iv);
    }
    return unhandled;
}

/// Wimmer Figure 2: the main linear scan loop.
///
/// num_regs = number of allocatable regs
/// returns the number of spill slots
pub fn linearScan(mem: std.mem.Allocator, intervals: []Interval, num_regs: usize) !u64 {
    var unhandled = try buildUnhandled(mem, intervals);
    defer unhandled.deinit(mem);

    var active: std.ArrayList(*Interval) = .empty;
    defer active.deinit(mem);

    var inactive: std.ArrayList(*Interval) = .empty; // lifetime hole
    defer inactive.deinit(mem);

    // The paper's `freeUntilPos`: one slot per physical register, refilled at
    // every allocation. Allocated once here so Figure 4 stays allocation-free.
    const free_until_pos = try mem.alloc(u64, num_regs);
    defer mem.free(free_until_pos);

    // The paper's `nextUsePos`, same deal for Figure 5.
    const next_use_pos = try mem.alloc(u64, num_regs);
    defer mem.free(next_use_pos);

    // Wimmer reuses stack slots whose lifetimes are disjoint; handing out a
    // fresh one per spill is correct, just wasteful, and slot coloring is its own
    // pass. With splitting off an interval spills at most once, so a counter is
    // all this needs.
    var next_spill_slot: u64 = 0;

    // while unhandled != {}
    //   current = pick and remove first interval from unhandled
    while (unhandled.pop()) |current| {
        const position = current.start();

        // Check for intervals in active that are handled or inactive
        var i = active.items.len;
        while (i > 0) {
            i -= 1;
            const it = active.items[i];
            // if it ends before position then
            if (it.endsBefore(position)) {
                // move it from active to handled
                _ = active.swapRemove(i);
                it.state = .handled;
                // else if it does not cover position then
            } else if (!it.covers(position)) {
                // move it from active to inactive
                _ = active.swapRemove(i);
                it.state = .inactive;
                try inactive.append(mem, it);
            }
        }

        // Check for intervals in inactive that are handled or active
        i = inactive.items.len;
        while (i > 0) {
            i -= 1;
            const it = inactive.items[i];
            // if it ends before position then
            if (it.endsBefore(position)) {
                // move it from inactive to handled
                _ = inactive.swapRemove(i);
                it.state = .handled;
            } else if (it.covers(position)) {
                // move it from inactive to active
                _ = inactive.swapRemove(i);
                it.state = .active;
                try active.append(mem, it);
            }
        }

        // A value a landing pad reads has to be in memory whatever the pressure
        // is, so it never competes for a register. Before Figure 4, not inside
        // it: this is not a spill decision, it is a location the pad requires.
        if (current.must_spill) {
            current.setSpillSlot(next_spill_slot);
            next_spill_slot += 1;
            continue;
        }

        // find a register for current
        // TRYALLOCATEFREEREG
        // If allocation fails, then allocateblockedreg
        switch (tryAllocateFreeReg(current, active.items, inactive.items, free_until_pos)) {
            .assigned => {}, // success
            .failed => switch (allocateBlockedReg(current, active.items, inactive.items, next_use_pos)) {
                // "assign spill slot to current": every other interval is needed
                // sooner, so current is the cheapest thing to leave in memory. It
                // never enters active — the `current.assigned` check below skips
                // it, since it has no register to hold.
                .spill_current => {
                    current.setSpillSlot(next_spill_slot);
                    next_spill_slot += 1;
                },

                // Take reg away from whoever is holding it. The paper *splits* the
                // blockers, so their part before `position` keeps the register and
                // the remainder goes back into unhandled; spilling them whole is
                // strictly more conservative, and either way reg is free from
                // `position` onward.
                .spill_blockers => |reg| {
                    var blockers: usize = 0;

                    // "split active interval for reg at position". At most one
                    // active interval holds reg — both figures assert that — so
                    // this stops at the first hit, which also keeps the
                    // swapRemove from disturbing the walk.
                    for (active.items, 0..) |it, idx| {
                        if (it.assigned.? != reg) continue;
                        it.setSpillSlot(next_spill_slot);
                        next_spill_slot += 1;
                        _ = active.swapRemove(idx);
                        blockers += 1;
                        break;
                    }

                    // "split any inactive interval for reg at the end of its
                    // lifetime hole". Several inactive intervals can share reg,
                    // and only the ones overlapping current are in the way — the
                    // rest keep it, which is the whole point of holes. Walked
                    // backwards because swapRemove moves the tail down.
                    var j = inactive.items.len;
                    while (j > 0) {
                        j -= 1;
                        const it = inactive.items[j];
                        if (it.assigned.? != reg) continue;
                        if (it.nextIntersection(current) == null) continue;
                        it.setSpillSlot(next_spill_slot);
                        next_spill_slot += 1;
                        _ = inactive.swapRemove(j);
                        blockers += 1;
                    }

                    // Figure 4 only fails once every register is held by an active
                    // interval or an intersecting inactive one, so the register
                    // Figure 5 picked must have had a blocker here. If this trips,
                    // current just took a register nobody gave up.
                    std.debug.assert(blockers > 0);

                    current.assigned = reg;
                },
            },
        }

        if (current.assigned) |_| {
            current.state = .active;
            try active.append(mem, current);
        }
    }

    return next_spill_slot;
}

/// Wimmer Figure 4: allocation without spilling.
fn tryAllocateFreeReg(current: *Interval, active: []const *Interval, inactive: []const *Interval, free_until_pos: []u64) FreeReg {
    std.debug.assert(free_until_pos.len > 0);

    // set freeUntilPos of all pregs to maxInt
    @memset(free_until_pos, std.math.maxInt(u64));

    // For each interval it in active do
    for (active) |it| {
        std.debug.assert(it.state == .active);
        std.debug.assert(free_until_pos[it.assigned.?] == std.math.maxInt(u64));
        free_until_pos[it.assigned.?] = 0;
    }

    // for each interval it in inactive intersecting with current
    for (inactive) |it| {
        std.debug.assert(it.state == .inactive);
        const pos = it.nextIntersection(current) orelse continue;
        const reg = it.assigned.?;
        // Several inactive intervals can share a reg, we want the first busy one.
        free_until_pos[reg] = @min(free_until_pos[reg], pos);
    }

    // Paper §5.2: take the hinted register before looking for the widest-open one.
    // A hint past the end of the file is ignored rather than rejected: the hint is
    // advisory, and the calling convention names argument registers without knowing
    // how many of them a given scan was told it may hand out.
    if (current.hint) |h| {
        if (h < free_until_pos.len and current.endsBefore(free_until_pos[h])) {
            current.assigned = h;
            return .assigned;
        }
    }

    // Find reg with highest freeUntilPos.
    var reg: usize = 0;
    var best = free_until_pos[0];
    for (free_until_pos[1..], 1..) |pos, r| {
        if (pos > best) {
            best = pos;
            reg = r;
        }
    }

    // if freeUntilPos[reg] = 0 then
    //   no register available without spilling
    if (best == 0) return .failed;

    // else if current ends before freeUntilPos[reg] then
    //   register available for the whole interval
    if (current.endsBefore(best)) {
        current.assigned = reg;
        return .assigned;
    }

    // else register available for the first part of the interval
    //   split current before freeUntilPos[reg]
    // return .{ .assigned_split_at = best };
    return .failed;
}

const Blocked = union(enum) {
    spill_current,
    spill_blockers: usize,
};

/// Wimmer Figure 5: allocation with spilling.
fn allocateBlockedReg(current: *Interval, active: []const *Interval, inactive: []const *Interval, next_use_pos: []u64) Blocked {
    std.debug.assert(next_use_pos.len > 0);
    const position = current.start();

    // set nextUsePos of all pregs to maxInt
    @memset(next_use_pos, std.math.maxInt(u64));

    // For each interval it in active do
    for (active) |it| {
        std.debug.assert(it.state == .active);
        std.debug.assert(next_use_pos[it.assigned.?] == std.math.maxInt(u64));
        // nextUsePos[it.reg] = next use of it after start of current
        next_use_pos[it.assigned.?] = it.nextUseAfter(position);
    }

    // for each interval it in inactive intersecting with current
    for (inactive) |it| {
        std.debug.assert(it.state == .inactive);
        // Intersection is only the *filter* here. Unlike Figure 4, the value
        // stored is the next use position, not the intersection position —
        // Figure 5 ranks registers by how soon they are needed again.
        if (it.nextIntersection(current) == null) continue;
        const reg = it.assigned.?;
        // @min because an active and an inactive interval can hold the same reg,
        // so both loops may write this slot; we want the earliest use.
        next_use_pos[reg] = @min(next_use_pos[reg], it.nextUseAfter(position));
    }

    // Find reg with highest nextUsePos
    var reg: usize = 0;
    var best = next_use_pos[0];
    for (next_use_pos[1..], 1..) |pos, r| {
        if (pos > best) {
            best = pos;
            reg = r;
        }
    }

    // if first usage of current is after nextUsePos[reg] then
    if ((current.firstUse() orelse std.math.maxInt(u64)) > best) {
        // all other intervals are used before current, so it is best to spill
        // current itself:
        return .spill_current;
    } else {
        // spill intervals that currently block reg:
        //   split active interval for reg at position
        //   split any inactive interval for reg at the end of its lifetime hole
        return .{ .spill_blockers = reg };
    }

    // Still to come, after both arms above: Figure 5 closes with
    //   if current intersects with the fixed interval for reg then
    //       split current before this intersection
    // which needs fixed (precolored) intervals, which prizm has none of yet.
}

const testing = std.testing;

/// One interval as `buildIntervals` hands it over: ascending disjoint ranges plus
/// ascending use positions.
const Spec = struct {
    id: usize,
    ranges: []const Interval.Range,
    uses: []const ir.InstructionId = &.{},
};

/// Build an id-indexed interval array from `Spec` literals.
fn fixture(mem: std.mem.Allocator, specs: []const Spec) ![]Interval {
    const intervals = try mem.alloc(Interval, specs.len);
    errdefer mem.free(intervals);
    for (intervals, specs) |*iv, spec| {
        iv.* = Interval.empty(spec.id);
        // Appended directly rather than through addRange: addRange coalesces
        // against the last range assuming the caller is walking blocks backward
        // (buildIntervals reverses at the end), so feeding it ascending ranges
        // would merge v12's lifetime hole away.
        try iv.ranges.appendSlice(mem, spec.ranges);
        for (spec.uses) |pos| try iv.uses.append(mem, .{ .pos = pos });
    }
    return intervals;
}

fn freeFixture(mem: std.mem.Allocator, intervals: []Interval) void {
    for (intervals) |*iv| iv.deinit(mem);
    mem.free(intervals);
}

// Ranges and uses mirror the `buildFunc` fixture asserted by "build intervals"
// in function.zig, deliberately in scrambled order so the queue has work to do.
const wimmer_specs = [_]Spec{
    .{ .id = 15, .ranges = &.{.{ .from = 46, .to = 50 }}, .uses = &.{46} },
    .{ .id = 12, .ranges = &.{ .{ .from = 26, .to = 42 }, .{ .from = 50, .to = 52 } }, .uses = &.{ 42, 52 } },
    .{ .id = 10, .ranges = &.{.{ .from = 18, .to = 52 }}, .uses = &.{ 18, 52 } },
    .{ .id = 13, .ranges = &.{.{ .from = 26, .to = 46 }}, .uses = &.{ 34, 42, 46 } },
    .{ .id = 99, .ranges = &.{} }, // never live: must not show up in unhandled
    .{ .id = 14, .ranges = &.{.{ .from = 42, .to = 50 }}, .uses = &.{42} },
    .{ .id = 11, .ranges = &.{.{ .from = 20, .to = 26 }}, .uses = &.{20} },
};

test "nextIntersection walks both range lists" {
    const mem = testing.allocator;
    const intervals = try fixture(mem, &wimmer_specs);
    defer freeFixture(mem, intervals);

    const n_next = &intervals[0]; // v15 [46,50)
    const acc = &intervals[1]; // v12 [26,42) ∪ [50,52)
    const a = &intervals[2]; // v10 [18,52)
    const acc_next = &intervals[5]; // v14 [42,50)

    // `a` spans everything, so it intersects at the other interval's start.
    try testing.expectEqual(26, a.nextIntersection(acc));
    try testing.expectEqual(26, acc.nextIntersection(a));

    // 46 lies inside acc's hole, so this hit comes from the *second* range pair:
    // it exercises the merge walk, not just the first comparison.
    try testing.expectEqual(46, a.nextIntersection(n_next));
    try testing.expectEqual(46, n_next.nextIntersection(a));

    // acc dies at 42 exactly where acc_next is defined. `to` is exclusive, so
    // they abut without intersecting — this is what lets a def reuse an input's
    // register.
    try testing.expectEqual(null, acc.nextIntersection(acc_next));
    try testing.expectEqual(null, acc_next.nextIntersection(acc));

    // n_next [46,50) fits entirely in acc's hole [42,50).
    try testing.expectEqual(null, acc.nextIntersection(n_next));
    try testing.expectEqual(null, n_next.nextIntersection(acc));
}

test "unhandled pops in increasing start order" {
    const mem = testing.allocator;
    const intervals = try fixture(mem, &wimmer_specs);
    defer freeFixture(mem, intervals);

    var unhandled = try buildUnhandled(mem, intervals);
    defer unhandled.deinit(mem);

    // The empty interval was skipped.
    try testing.expectEqual(wimmer_specs.len - 1, unhandled.count());

    var got: std.ArrayList(usize) = .empty;
    defer got.deinit(mem);
    var prev: u64 = 0;
    while (unhandled.pop()) |iv| {
        try testing.expect(iv.start() >= prev); // never walks backwards
        prev = iv.start();
        try got.append(mem, iv.instruction_id);
    }
    // v12 before v13 is the id tiebreak: both start at 26.
    try testing.expectEqualSlices(usize, &.{ 10, 11, 12, 13, 14, 15 }, got.items);
}

test "unhandled keeps order when a split child is pushed mid-scan" {
    const mem = testing.allocator;
    const intervals = try fixture(mem, &wimmer_specs);
    defer freeFixture(mem, intervals);

    var unhandled = try buildUnhandled(mem, intervals);
    defer unhandled.deinit(mem);

    // Stand-in for a split child: v10 (live 18..52) split at 44, which is past
    // the current position but before v15's start.
    var child = Interval.empty(10);
    defer child.deinit(mem);
    try child.ranges.append(mem, .{ .from = 44, .to = 52 });

    var got: std.ArrayList(u64) = .empty;
    defer got.deinit(mem);
    var pushed = false;
    while (unhandled.pop()) |iv| {
        try got.append(mem, iv.start());
        if (!pushed and iv.start() == 42) {
            try unhandled.push(mem, &child);
            pushed = true;
        }
    }
    try testing.expect(pushed);
    // 44 lands between 42 and 46 rather than at the end.
    try testing.expectEqualSlices(u64, &.{ 18, 20, 26, 26, 42, 44, 46 }, got.items);
}

/// The one property the whole allocator exists to guarantee: two intervals that
/// are ever live at the same position never hold the same register. Intervals
/// sharing a register across each other's lifetime holes are fine, and expected.
fn expectNoConflicts(intervals: []Interval) !void {
    for (intervals, 0..) |*a, i| {
        const a_reg = a.assigned orelse continue;
        for (intervals[i + 1 ..]) |*b| {
            const b_reg = b.assigned orelse continue;
            if (a_reg != b_reg) continue;
            if (a.nextIntersection(b)) |pos| {
                std.debug.print("v{d} and v{d} both hold r{d} at {d}\n", .{
                    a.instruction_id, b.instruction_id, a_reg, pos,
                });
                return error.RegisterConflict;
            }
        }
    }
}

test "linearScan assigns a register to every interval when pressure fits" {
    const mem = testing.allocator;
    const intervals = try fixture(mem, &wimmer_specs);
    defer freeFixture(mem, intervals);

    // Three is the peak pressure: {a,acc,n} at 26, {a,n,acc_next} at 42,
    // {a,acc_next,n_next} at 46, {a,acc,n_next} at 50.
    const spills = try linearScan(mem, intervals, 3);

    for (intervals) |*iv| {
        if (iv.ranges.items.len == 0) {
            // Never live, so never queued and never touched.
            try testing.expectEqual(null, iv.assigned);
            try testing.expectEqual(.unhandled, iv.state);
            continue;
        }
        try testing.expect(iv.assigned != null);
        try testing.expectEqual(null, iv.spill_slot);
    }
    try testing.expectEqual(0, spills);
    try expectNoConflicts(intervals);
}

test "linearScan packs into the peak live count, not into num_regs" {
    const mem = testing.allocator;
    const intervals = try fixture(mem, &wimmer_specs);
    defer freeFixture(mem, intervals);

    // Far more registers than the fixture can use, so nothing spills and the only
    // question left is how *many* get touched. That number matters even though the
    // register count is fixed: it is how many registers a prologue has to preserve.
    const spills = try linearScan(mem, intervals, 16);
    // Nothing spills at 16 registers, so no slots are handed out.
    try testing.expectEqual(0, spills);

    var width: usize = 0;
    for (intervals) |*iv| {
        try testing.expectEqual(null, iv.spill_slot);
        if (iv.assigned) |reg| width = @max(width, reg + 1);
    }

    // Peak pressure is 3 ({a,acc,n} at 26), and allocation comes out exactly that
    // wide rather than sprawling across the 16 on offer. This is what the strict
    // `>` in tryAllocateFreeReg's argmax buys — see the comment there.
    try testing.expectEqual(3, width);
}

test "linearScan spills the blocker whose next use is furthest away" {
    const mem = testing.allocator;
    const intervals = try fixture(mem, &wimmer_specs);
    defer freeFixture(mem, intervals);

    // One register short of the peak, so Figure 5 has to run.
    const spills = try linearScan(mem, intervals, 2);

    const a = &intervals[2]; // v10 [18,52), read at 18 and 52

    // At 26 `n` needs a register and both are held: `acc` is read again at 42,
    // `a` not until 52. Figure 5 evicts the one needed last.
    try testing.expectEqual(null, a.assigned);
    try testing.expectEqual(0, a.spill_slot);
    try testing.expectEqual(.handled, a.state);

    // And only that one — freeing a single register is enough for the rest, which
    // then fit by sharing across `acc`'s hole.
    var spilled: usize = 0;
    for (intervals) |*iv| {
        if (iv.spill_slot != null) spilled += 1;
    }
    try testing.expectEqual(1, spilled);
    // The returned count matches the spilled intervals found by scanning.
    try testing.expectEqual(spilled, spills);

    try expectNoConflicts(intervals);
}

test "linearScan evicts an inactive blocker that overlaps current" {
    const mem = testing.allocator;
    // Two registers. `a` takes r0 at 10 and holds it throughout. `hole` takes r1,
    // then goes inactive over [16,40) — so at 18 r1 looks free for a while, and
    // Figure 4 fails only because `c` outlives that window. Figure 5 then ranks r1
    // above r0 (next read at 50 versus 20) and the blocker it has to evict is
    // sitting in `inactive`, not `active`.
    const intervals = try fixture(mem, &.{
        .{ .id = 1, .ranges = &.{.{ .from = 10, .to = 100 }}, .uses = &.{ 10, 20 } },
        .{ .id = 2, .ranges = &.{ .{ .from = 12, .to = 16 }, .{ .from = 40, .to = 60 } }, .uses = &.{ 12, 50 } },
        .{ .id = 3, .ranges = &.{.{ .from = 18, .to = 50 }}, .uses = &.{18} },
    });
    defer freeFixture(mem, intervals);

    const spills = try linearScan(mem, intervals, 2);

    const a = &intervals[0];
    const hole = &intervals[1];
    const c = &intervals[2];

    try testing.expectEqual(0, a.assigned);
    try testing.expectEqual(null, a.spill_slot);

    try testing.expectEqual(null, hole.assigned);
    try testing.expectEqual(0, hole.spill_slot);
    try testing.expectEqual(.handled, hole.state);

    // `c` gets the register that was taken away, not the one `a` is holding.
    try testing.expectEqual(1, c.assigned);

    // Only the evicted blocker `hole` spills.
    try testing.expectEqual(1, spills);

    try expectNoConflicts(intervals);
}

test "linearScan spills current when every blocker is needed sooner" {
    const mem = testing.allocator;
    // One register, two overlapping intervals. `x` holds it from 18 and is read
    // again at 30; `y` goes live at 26 but is not read until 58. Evicting `x`
    // would buy nothing, so Figure 5 takes its other branch and leaves `y` in
    // memory instead.
    const intervals = try fixture(mem, &.{
        .{ .id = 1, .ranges = &.{.{ .from = 18, .to = 60 }}, .uses = &.{ 18, 30 } },
        .{ .id = 2, .ranges = &.{.{ .from = 26, .to = 60 }}, .uses = &.{58} },
    });
    defer freeFixture(mem, intervals);

    const spills = try linearScan(mem, intervals, 1);

    const x = &intervals[0];
    const y = &intervals[1];

    try testing.expectEqual(0, x.assigned);
    try testing.expectEqual(null, x.spill_slot);

    try testing.expectEqual(null, y.assigned);
    try testing.expectEqual(0, y.spill_slot);
    try testing.expectEqual(.handled, y.state);

    // Only `y` spills.
    try testing.expectEqual(1, spills);
}
