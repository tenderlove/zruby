const std = @import("std");
const Scope = @import("scope.zig").Scope;
const ir = @import("ir.zig");
const Insn = ir.InstructionListNode;
const BitMap = std.DynamicBitSetUnmanaged;
const OriginId = @import("../source.zig").OriginId;

/// Blocks numbered by position: each block's `name` is its index in `blocks`.
/// Borrows the slice, and stays valid until a block is added or removed.
pub const Numbered = struct {
    blocks: []const *BasicBlock,

    /// Renumbers in place. The only way to get a `Numbered`.
    pub fn number(blocks: []const *BasicBlock) Numbered {
        for (blocks, 0..) |b, i| b.name = i;
        return .{ .blocks = blocks };
    }

    /// Null for a block outside the slice, whose stale `name` can land on another's.
    pub fn indexOf(self: Numbered, block: *const BasicBlock) ?u32 {
        const i = block.name;
        if (i >= self.blocks.len or self.blocks[i] != block) return null;
        return @intCast(i);
    }

    pub fn len(self: Numbered) usize {
        return self.blocks.len;
    }
};

/// Blocks in reverse post-order, numbered. Owns the slice.
pub const RPO = struct {
    numbered: Numbered,

    pub fn deinit(self: RPO, mem: std.mem.Allocator) void {
        mem.free(self.numbered.blocks);
    }
};

pub const BasicBlock = struct {
    name: u64,
    entry: bool,
    insns: ir.InstructionList,
    predecessors: std.ArrayList(*BasicBlock),
    sealed: bool = false,
    filled: bool = false,
    from: ir.InstructionId = 0,
    to: ir.InstructionId = 0,
    handler: ?*BasicBlock = null,
    is_ensure_pad: bool = false,
    // Reached through the catch table rather than an edge.
    landing_pad: bool = false,
    // Nothing reaches it. Decided by `Scope.sealBlock`, once the predecessors are final.
    dead: bool = false,
    defs: std.ArrayList(?*Insn) = .empty,
    /// Local slots written in SSA after this block's last own-env `setlocal`.
    dirty_locals: BitMap = .{},

    pub const DepthFirstIterator = struct {
        seen: BitMap,
        work: std.ArrayList(*BasicBlock),

        pub fn next(self: *DepthFirstIterator, alloc: std.mem.Allocator) !?*BasicBlock {
            while (self.work.pop()) |bb| {
                if (!self.seen.isSet(bb.name)) {
                    self.seen.set(bb.name);
                    for (bb.allSuccessors()) |edge| {
                        const succ = edge.block orelse continue;
                        try self.work.append(alloc, succ);
                    }
                    return bb;
                }
            }

            return null;
        }

        pub fn deinit(self: *DepthFirstIterator, alloc: std.mem.Allocator) void {
            self.work.deinit(alloc);
            self.seen.deinit(alloc);
        }
    };

    pub fn initBlock(alloc: std.mem.Allocator, name: u64, entry: bool) !*BasicBlock {
        const block = try alloc.create(BasicBlock);

        block.* = .{
            .name = name,
            .entry = entry,
            .insns = ir.InstructionList{},
            .predecessors = .empty,
        };

        return block;
    }

    pub fn isEmpty(self: *BasicBlock) bool {
        std.debug.assert(self.filled);
        std.debug.assert(self.sealed);
        return self.startInsn().? == self.finishInsn().?;
    }

    pub fn predIndexOf(self: *BasicBlock, prev: *BasicBlock) usize {
        for (self.predecessors.items, 0..) |p, i| {
            if (p == prev) return i;
        }
        unreachable;
    }

    /// A block is a loop header iff it has a retreating-edge predecessor
    /// (pred.from >= self.from in RPO numbering). Requires numberInsns to have
    /// run so `from`/`to` are current.
    pub fn isLoopHeader(self: *BasicBlock) bool {
        for (self.predecessors.items) |p| {
            if (p.from >= self.from) return true;
        }
        return false;
    }

    /// Loop-end block of a header: the predecessor with the greatest `.to`. For
    /// a header that is always a latch (the pre-loop entry pred precedes the
    /// header in RPO, so its .to is smaller) — no back-edge filter needed.
    /// Reducible loops only.
    pub fn loopEnd(self: *BasicBlock) *BasicBlock {
        std.debug.assert(self.isLoopHeader());
        var end: *BasicBlock = self;
        for (self.predecessors.items) |p| {
            if (p.to > end.to) end = p;
        }
        return end;
    }

    /// Combine `other` into `self`: `self` must end in an unconditional jump to
    /// `other`, and `other` must have `self` as its sole predecessor. `self`
    /// absorbs `other`'s instructions and terminator; `other` is left empty (its
    /// nodes are moved out) and should be removed/freed by the caller.
    pub fn merge(self: *BasicBlock, mem: std.mem.Allocator, other: *BasicBlock) void {
        std.debug.assert(other.predecessors.items.len == 1);
        std.debug.assert(other.predecessors.items[0] == self);
        // The merged block gets one catch-table row, so both halves must already
        // agree on where a raise in them goes.
        std.debug.assert(self.handler == other.handler);

        // With one predecessor a phi is a copy of its one input. Moved across as it
        // is, it would sit among `self`'s phis with one input to `self`'s many edges.
        var phis = other.phiIter();
        while (phis.next()) |phi| {
            phi.alias = phi.data.phi.params.items[0].resolve();
            other.removeInstruction(mem, phi);
        }

        // Drop self's trailing jump to other.
        const jump = self.finishInsn().?;
        std.debug.assert(jump.data == .jump and jump.data.jump.target == other);
        self.insns.remove(&jump.node);

        // Move other's instructions into self, preserving order.
        self.insns.concatByMoving(&other.insns);

        // other's successors now flow out of self: replace other with self in
        // each successor's predecessor list. Phi operands stay index-aligned —
        // the incoming value on that edge is unchanged.
        for (self.successors()) |maybe| {
            const s = maybe orelse continue;
            s.predecessors.items[s.predIndexOf(other)] = self;
        }
    }

    /// Rewrite this block's terminator so any edge to `old` now points to `new`.
    /// Does not touch predecessor lists or phis.
    pub fn retargetTerminator(self: *BasicBlock, old: *BasicBlock, new: *BasicBlock) void {
        const finish = self.finishInsn().?;
        switch (finish.data) {
            .jump => |*j| j.target = new,
            .cond => |*c| {
                if (c.truthy == old) c.truthy = new;
                if (c.falsy == old) c.falsy = new;
            },
            else => unreachable,
        }
    }

    pub fn retarget(self: *BasicBlock, old: *BasicBlock, new: *BasicBlock) void {
        self.retargetTerminator(old, new);
        // Old should be a predecessor of new; replace old with self at the same
        // index (so new's phi operand for that edge stays valid).
        new.predecessors.items[new.predIndexOf(old)] = self;
    }

    /// Every reachable block's `name` must be unique and below `bound`.
    pub fn depthFirstIterator(self: *BasicBlock, alloc: std.mem.Allocator, bound: usize) !DepthFirstIterator {
        var worklist: std.ArrayList(*BasicBlock) = .empty;
        errdefer worklist.deinit(alloc);
        try worklist.append(alloc, self);

        return .{
            .seen = try .initEmpty(alloc, bound),
            .work = worklist,
        };
    }

    pub fn insnCount(self: *BasicBlock) usize {
        return self.insns.len();
    }

    pub fn startInsn(self: *BasicBlock) ?*ir.InstructionListNode {
        const node = self.insns.first orelse return null;
        return @fieldParentPtr("node", node);
    }

    pub fn finishInsn(self: *BasicBlock) ?*ir.InstructionListNode {
        const node = self.insns.last orelse return null;
        return @fieldParentPtr("node", node);
    }

    pub fn firstOrigin(self: *BasicBlock) OriginId {
        var it = self.instructionIter(.{});
        while (it.next()) |insn| {
            if (insn.alias == null) return insn.origin;
        }
        return .none;
    }

    pub fn terminatorOrigin(self: *BasicBlock) OriginId {
        const insn = self.finishInsn() orelse return .none;
        return insn.origin;
    }

    pub fn successorCount(self: *BasicBlock) u8 {
        const terminator = self.finishInsn() orelse @panic("successors() on empty block");
        return switch (terminator.data) {
            .cond => 2,
            .jump => 1,
            .leave, .throw => 0,
            else => @panic("last instruction is not a terminator"),
        };
    }

    pub fn successors(self: *BasicBlock) [2]?*BasicBlock {
        const terminator = self.finishInsn() orelse @panic("successors() on empty block");
        return switch (terminator.data) {
            .cond => |c| .{ c.truthy, c.falsy },
            .jump => |j| .{ j.target, null },
            .leave, .throw => .{ null, null },
            else => @panic("last instruction is not a terminator"),
        };
    }

    pub const Edge = struct {
        block: ?*BasicBlock,
        kind: Kind,

        pub const Kind = enum { normal, exception_handler };
    };

    pub fn allSuccessors(self: *BasicBlock) [3]Edge {
        const normal = self.successors();
        return .{
            .{ .block = normal[0], .kind = .normal },
            .{ .block = normal[1], .kind = .normal },
            .{ .block = self.handler, .kind = .exception_handler },
        };
    }

    pub fn replace(self: *BasicBlock, old: *ir.InstructionListNode, new: *ir.InstructionListNode) void {
        self.insns.insertAfter(&old.node, &new.node);
        self.insns.remove(&old.node);
    }

    pub const IteratorOptions = struct {
        direction: Direction = .forward,

        pub const Direction = enum {
            forward,
            reverse,
        };
    };

    pub fn Iterator(comptime options: IteratorOptions) type {
        return struct {
            const Self = @This();

            current: ?*std.DoublyLinkedList.Node,

            pub fn next(self: *Self) ?*ir.InstructionListNode {
                const node = self.current orelse return null;
                switch (options.direction) {
                    .forward => self.current = node.next,
                    .reverse => self.current = node.prev,
                }
                return @fieldParentPtr("node", node);
            }
        };
    }

    pub fn instructionIter(self: *BasicBlock, comptime options: IteratorOptions) Iterator(options) {
        return .{
            .current = switch (options.direction) {
                .forward => self.insns.first,
                .reverse => self.insns.last,
            },
        };
    }

    pub const PhiIterator = struct {
        current: ?*std.DoublyLinkedList.Node,

        pub fn next(self: *PhiIterator) ?*ir.InstructionListNode {
            while (self.current) |node| {
                const insn: *ir.InstructionListNode = @fieldParentPtr("node", node);
                if (!insn.data.isPhi()) {
                    self.current = null;
                    return null;
                }
                self.current = node.next;
                if (insn.alias != null) continue; // dead trivial phi
                return insn;
            }
            return null;
        }
    };

    pub fn phiIter(self: *BasicBlock) PhiIterator {
        return .{ .current = self.insns.first };
    }

    pub fn removeInstruction(self: *BasicBlock, mem: std.mem.Allocator, insn: *ir.InstructionListNode) void {
        self.insns.remove(&insn.node);
        // Free anything the instruction payload owns (e.g. .phi/.call params ArrayList).
        insn.data.deinit(mem);
    }

    /// Nothing falls out of it: it ended, or nothing reaches it.
    pub fn isTerminated(self: *BasicBlock) bool {
        return self.filled or self.dead;
    }

    pub fn addPredecessor(self: *BasicBlock, alloc: std.mem.Allocator, predecessor: *BasicBlock) !void {
        try self.predecessors.append(alloc, predecessor);
    }

    pub fn removePredecessor(self: *BasicBlock, pred: *BasicBlock) void {
        const idx = self.predIndexOf(pred);
        var phis = self.phiIter();
        while (phis.next()) |phi| {
            _ = phi.data.phi.params.orderedRemove(idx);
        }
        _ = self.predecessors.orderedRemove(idx);
    }

    pub fn pushVoidInsn(self: *BasicBlock, node: *Insn) void {
        std.debug.assert(!self.filled);
        switch (node.data) {
            .jump,
            .cond,
            => {},
            else => unreachable,
        }

        self.insns.append(&node.node);
    }

    pub fn pushInsn(self: *BasicBlock, node: *Insn) *Insn {
        std.debug.assert(!self.filled);
        self.insns.append(&node.node);
        return node;
    }

    pub fn deinit(self: *BasicBlock, alloc: std.mem.Allocator) void {
        var it = self.insns.first;
        while (it) |insn| {
            it = insn.next;
            @as(*ir.InstructionListNode, @fieldParentPtr("node", insn)).data.deinit(alloc);
        }
        self.predecessors.deinit(alloc);
        self.defs.deinit(alloc);
        self.dirty_locals.deinit(alloc);
        alloc.destroy(self);
    }
};

test "isTerminated()" {
    const alloc = std.testing.allocator;
    const scope = try Scope.init(alloc, 0, "test", null, &.{});
    defer scope.deinit();

    const block = scope.entry_block;

    // Empty block: no terminator.
    try std.testing.expect(!block.isTerminated());

    // Value-producing instructions don't terminate.
    const val = try scope.pushLoadi(42);
    try std.testing.expect(!block.isTerminated());

    // .leave is a terminator.
    _ = try scope.pushLeave(val);
    try std.testing.expect(block.isTerminated());
}
