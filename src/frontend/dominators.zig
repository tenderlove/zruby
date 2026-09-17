const std = @import("std");
const BasicBlock = @import("basic_block.zig").BasicBlock;

// Dominators: Cooper/Harvey/Kennedy, "A Simple, Fast Dominance Algorithm".
//
// https://c9x.me/compile/bib/quickdom.pdf
pub const DominatorTree = struct {
    /// RPO index of each block's immediate dominator, indexed by RPO index.
    /// `undefined_idom` while a block is unprocessed; only the entry ends up
    /// pointing at itself.
    idom: []u32,
    index: std.AutoHashMapUnmanaged(*BasicBlock, u32),

    pub const undefined_idom = std.math.maxInt(u32);

    pub fn deinit(self: *DominatorTree, mem: std.mem.Allocator) void {
        mem.free(self.idom);
        self.index.deinit(mem);
    }

    pub fn indexOf(self: *const DominatorTree, block: *BasicBlock) ?u32 {
        return self.index.get(block);
    }

    /// Whether `a` dominates `b`. Reflexive: a block dominates itself.
    ///
    /// Climbs b's idom chain, which is strictly decreasing in RPO index, until it
    /// reaches or passes a's index.
    pub fn dominates(self: *const DominatorTree, a: *BasicBlock, b: *BasicBlock) bool {
        const target = self.index.get(a) orelse return false;
        var cur = self.index.get(b) orelse return false;

        while (cur > target) {
            const next = self.idom[cur];
            if (next == undefined_idom or next == cur) return false;
            cur = next;
        }
        return cur == target;
    }
};

/// Predecessors of `rpo[i]`, built by inverting `allSuccessors`.
///
/// We need to use allSuccessors because it includes exception handlers.
fn buildPredecessors(
    mem: std.mem.Allocator,
    rpo: []const *BasicBlock,
    index: *const std.AutoHashMapUnmanaged(*BasicBlock, u32),
) ![][]u32 {
    const preds = try mem.alloc(std.ArrayList(u32), rpo.len);
    defer mem.free(preds);
    @memset(preds, .empty);

    errdefer for (preds) |*list| list.deinit(mem);

    for (rpo, 0..) |block, i| {
        for (block.allSuccessors()) |edge| {
            const succ = edge.block orelse continue;
            // A successor outside the RPO array is already unreachable.
            const j = index.get(succ) orelse continue;
            try preds[j].append(mem, @intCast(i));
        }
    }

    const out = try mem.alloc([]u32, rpo.len);
    for (preds, out) |*list, *slot| slot.* = try list.toOwnedSlice(mem);
    return out;
}

fn freePredecessors(mem: std.mem.Allocator, preds: [][]u32) void {
    for (preds) |list| mem.free(list);
    mem.free(preds);
}

/// The nearest common dominator of two blocks, by walking both idom chains toward
/// the entry. Both arguments must already have an idom.
fn intersect(idom: []const u32, a: u32, b: u32) u32 {
    var x = a;
    var y = b;
    while (x != y) {
        while (x > y) x = idom[x];
        while (y > x) y = idom[y];
    }
    return x;
}

pub fn build(mem: std.mem.Allocator, rpo: []const *BasicBlock) !DominatorTree {
    var index: std.AutoHashMapUnmanaged(*BasicBlock, u32) = .empty;
    errdefer index.deinit(mem);
    try index.ensureTotalCapacity(mem, @intCast(rpo.len));
    for (rpo, 0..) |block, i| index.putAssumeCapacity(block, @intCast(i));

    const idom = try mem.alloc(u32, rpo.len);
    errdefer mem.free(idom);
    @memset(idom, DominatorTree.undefined_idom);
    if (rpo.len == 0) return .{ .idom = idom, .index = index };

    const preds = try buildPredecessors(mem, rpo, &index);
    defer freePredecessors(mem, preds);

    idom[0] = 0; // the entry dominates itself and nothing else does

    var changed = true;
    while (changed) {
        changed = false;
        for (1..rpo.len) |raw| {
            const b: u32 = @intCast(raw);

            // Any predecessor already processed seeds the intersection; the rest
            // fold in. In RPO at least one predecessor precedes b, so after the
            // first sweep every reachable block has a candidate.
            var new_idom: u32 = DominatorTree.undefined_idom;
            for (preds[b]) |p| {
                if (idom[p] == DominatorTree.undefined_idom) continue;
                new_idom = if (new_idom == DominatorTree.undefined_idom)
                    p
                else
                    intersect(idom, p, new_idom);
            }

            if (new_idom != DominatorTree.undefined_idom and idom[b] != new_idom) {
                idom[b] = new_idom;
                changed = true;
            }
        }
    }

    return .{ .idom = idom, .index = index };
}

const Scope = @import("scope.zig").Scope;
const function_mod = @import("function.zig");

test "dominators: a straight line is a chain" {
    const alloc = std.testing.allocator;
    const cfg = try function_mod.compileScope(alloc, "test", "a = 1\nb = 2\na + b");
    defer cfg.deinit();

    var dom = try build(alloc, cfg.blocks);
    defer dom.deinit(alloc);

    const entry = cfg.blocks[0];
    try std.testing.expect(dom.dominates(entry, entry));
    for (cfg.blocks) |b| try std.testing.expect(dom.dominates(entry, b));
}

test "dominators: neither arm of a diamond dominates the merge" {
    const alloc = std.testing.allocator;
    // A global read keeps the lattice from folding the branch away.
    const cfg = try function_mod.compileScope(alloc, "test", "x = if $c then 1 else 2 end\nx");
    defer cfg.deinit();

    var dom = try build(alloc, cfg.blocks);
    defer dom.deinit(alloc);

    // RPO from the entry: the branch, then the two arms, then the merge.
    try std.testing.expectEqual(4, cfg.blocks.len);
    const branch = cfg.blocks[0];
    const arm_a = cfg.blocks[1];
    const arm_b = cfg.blocks[2];
    const merge = cfg.blocks[3];

    try std.testing.expect(dom.dominates(branch, arm_a));
    try std.testing.expect(dom.dominates(branch, arm_b));
    try std.testing.expect(dom.dominates(branch, merge));

    // The point of the whole exercise: a value defined in one arm cannot be used
    // in the merge without a phi.
    try std.testing.expect(!dom.dominates(arm_a, merge));
    try std.testing.expect(!dom.dominates(arm_b, merge));
    try std.testing.expect(!dom.dominates(arm_a, arm_b));
    try std.testing.expect(!dom.dominates(merge, branch));
}

test "dominators: a loop header dominates its body but the latch does not dominate the header" {
    const alloc = std.testing.allocator;
    const cfg = try function_mod.compileScope(alloc, "test", "x = 0\nwhile $c\n  x = x + 1\nend\nx");
    defer cfg.deinit();

    var dom = try build(alloc, cfg.blocks);
    defer dom.deinit(alloc);

    // Find the header by its back edge rather than by index.
    var header: ?*BasicBlock = null;
    for (cfg.blocks) |b| {
        const i = dom.indexOf(b).?;
        for (b.predecessors.items) |p| {
            if (dom.indexOf(p).? > i) header = b;
        }
    }
    const h = header orelse return error.NoLoopHeader;

    for (h.predecessors.items) |latch| {
        if (dom.indexOf(latch).? <= dom.indexOf(h).?) continue;
        try std.testing.expect(dom.dominates(h, latch));
        // The back edge is not the only way in, so the latch does not dominate.
        try std.testing.expect(!dom.dominates(latch, h));
    }
}

test "dominators: an exception handler is dominated by the block it protects" {
    const alloc = std.testing.allocator;
    const cfg = try function_mod.compileScope(alloc, "test",
        \\ begin
        \\   x = 1
        \\ rescue
        \\   x = 2
        \\ end
        \\ x
    );
    defer cfg.deinit();

    var dom = try build(alloc, cfg.blocks);
    defer dom.deinit(alloc);

    // A handler has no entry in `predecessors`, so it is reachable only through the
    // exception edge. Dominance still has to place it, which is why the tree is
    // built from `allSuccessors`.
    var handlers: usize = 0;
    for (cfg.blocks) |b| {
        const handler = b.handler orelse continue;
        handlers += 1;
        try std.testing.expect(dom.dominates(b, handler));
        try std.testing.expect(!dom.dominates(handler, b));
    }
    try std.testing.expect(handlers > 0);

    for (cfg.blocks) |b| {
        if (b.predecessors.items.len != 0 or b.entry) continue;
        try std.testing.expect(dom.indexOf(b) != null);
        try std.testing.expect(dom.idom[dom.indexOf(b).?] != DominatorTree.undefined_idom);
    }
}
