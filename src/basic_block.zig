const std = @import("std");
const Scope = @import("scope.zig").Scope;
const ir = @import("ir.zig");
const Insn = ir.InstructionListNode;
const Function = @import("function.zig").Function;
const BitMap = std.DynamicBitSetUnmanaged;

pub const BasicBlock = struct {
    name: u64,
    entry: bool,
    insns: ir.InstructionList,
    predecessors: std.ArrayList(*BasicBlock),
    sealed: bool = false,
    filled: bool = false,
    from: ir.InstructionId = 0,
    to: ir.InstructionId = 0,

    pub const DepthFirstIterator = struct {
        seen: std.AutoHashMap(u64, *BasicBlock),
        work: std.ArrayList(*BasicBlock),

        pub fn next(self: *DepthFirstIterator, alloc: std.mem.Allocator) !?*BasicBlock {
            while (self.work.pop()) |bb| {
                if (!self.seen.contains(bb.name)) {
                    try self.seen.put(bb.name, bb);
                    for (bb.successors()) |maybe| {
                        const succ = maybe orelse continue;
                        try self.work.append(alloc, succ);
                    }
                    return bb;
                }
            }

            return null;
        }

        pub fn deinit(self: *DepthFirstIterator, alloc: std.mem.Allocator) void {
            self.work.deinit(alloc);
            self.seen.deinit();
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

    pub fn depthFirstIterator(self: *BasicBlock, alloc: std.mem.Allocator) !DepthFirstIterator {
        var worklist: std.ArrayList(*BasicBlock) = .empty;
        try worklist.append(alloc, self);

        return .{
            .seen = std.AutoHashMap(u64, *BasicBlock).init(alloc),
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

    pub fn successors(self: *BasicBlock) [2]?*BasicBlock {
        const terminator = self.finishInsn() orelse @panic("successors() on empty block");
        return switch (terminator.data) {
            .cond => |c| .{ c.truthy, c.falsy },
            .jump => |j| .{ j.target, null },
            .leave => .{ null, null },
            else => @panic("last instruction is not a terminator"),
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

    pub fn isTerminated(self: *BasicBlock) bool {
        return self.filled;
    }

    pub fn addPredecessor(self: *BasicBlock, alloc: std.mem.Allocator, predecessor: *BasicBlock) !void {
        try self.predecessors.append(alloc, predecessor);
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
        alloc.destroy(self);
    }
};

test "isTerminated()" {
    const alloc = std.testing.allocator;
    const scope = try Scope.init(alloc, 0, "test", null);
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
