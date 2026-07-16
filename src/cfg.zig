const std = @import("std");
const ir = @import("ir.zig");
const Insn = ir.InstructionListNode;
const prism = @import("prism.zig");
const Compiler = @import("compiler.zig").Compiler;
const Scope = @import("scope.zig").Scope;
const Globals = @import("globals.zig").Globals;
const BasicBlock = @import("basic_block.zig").BasicBlock;
const BitMap = std.DynamicBitSetUnmanaged;

pub const Interval = struct {
    pub const Range = struct {
        from: u64,
        to: u64,
    };

    instruction_id: ir.InstructionId,
    ranges: std.ArrayList(Range),

    pub fn addRange(self: *Interval, mem: std.mem.Allocator, from: u64, to: u64) !void {
        std.debug.assert(from < to);

        if (self.ranges.items.len > 0) {
            const last = &self.ranges.items[self.ranges.items.len - 1];
            if (last.from <= to) {
                last.from = @min(last.from, from);
                last.to = @max(last.to, to);
                return;
            }
        }
        try self.ranges.append(mem, .{ .from = from, .to = to });
    }

    pub fn setFrom(self: *Interval, mem: std.mem.Allocator, from: u64) !void {
        if (self.ranges.items.len > 0) {
            self.ranges.items[self.ranges.items.len - 1].from = from;
        } else {
            try self.ranges.append(mem, .{ .from = from, .to = from + 1 });
        }
    }

    pub fn deinit(self: *Interval, mem: std.mem.Allocator) void {
        self.ranges.deinit(mem);
    }

    pub fn empty(instruction_id: ir.InstructionId) Interval {
        return .{ .instruction_id = instruction_id, .ranges = .empty };
    }
};

pub const CFG = struct {
    mem: std.mem.Allocator,
    arena: std.heap.ArenaAllocator, // Owns insns
    name: []const u8,
    head: *BasicBlock,
    blocks: []const *BasicBlock, // in RPO order
    children: []const *CFG,
    insn_count: u64,

    pub fn build(mem: std.mem.Allocator, scope: *Scope) !*CFG {
        return try scope.cfg(mem);
    }

    pub fn init(
        mem: std.mem.Allocator,
        name: []const u8,
        arena: std.heap.ArenaAllocator,
        head: *BasicBlock,
        children: []const *CFG,
    ) !*CFG {
        const cfg = try mem.create(CFG);

        const rpo = try reversePostOrder(mem, head);

        cfg.* = CFG{
            .mem = mem,
            .name = name,
            .arena = arena,
            .head = head,
            .blocks = rpo,
            .insn_count = try numberInsns(rpo),
            .children = children,
        };

        return cfg;
    }

    pub fn sweepUnreachableBlocks(alloc: std.mem.Allocator, head: *BasicBlock, blocks: std.ArrayList(*BasicBlock)) ![]const *BasicBlock {
        var live = blocks;

        var reachable = try BitMap.initEmpty(alloc, live.items.len);
        defer reachable.deinit(alloc);

        var iter = try head.depthFirstIterator(alloc);
        defer iter.deinit(alloc);
        while (try iter.next(alloc)) |bb| {
            reachable.set(bb.name);
        }

        // Detach each dead block from any *live* successor before freeing it: a
        // dead block can still hold a jump/cond into a reachable block (e.g. an
        // inner merge that both arms return past, whose fallthrough targets an
        // outer merge). Drop the dead predecessor from the successor and remove
        // the phi operand that rode that edge (phi params are predecessor-
        // ordered), so the successor is never left with a dangling pred or a
        // stale operand. The now-shorter phi may become trivial; the caller
        // runs simplifyPhis afterwards to fold it.
        for (live.items) |block| {
            if (reachable.isSet(block.name)) continue;
            for (block.successors()) |maybe| {
                const succ = maybe orelse continue;
                if (!reachable.isSet(succ.name)) continue; // dead→dead: succ is freed anyway
                const idx = succ.predIndexOf(block);
                var phis = succ.phiIter();
                while (phis.next()) |phi| {
                    _ = phi.data.phi.params.orderedRemove(idx);
                }
                _ = succ.predecessors.orderedRemove(idx);
            }
        }

        // Compact reachable blocks to the front (preserving order), renumber
        // them, and free the rest. We read each block's original name before
        // overwriting it, so querying `reachable` by name stays correct.
        var w: usize = 0;
        for (live.items) |block| {
            if (reachable.isSet(block.name)) {
                block.name = w;
                live.items[w] = block;
                w += 1;
            } else {
                block.deinit(alloc);
            }
        }
        live.shrinkRetainingCapacity(w);
        return try live.toOwnedSlice(alloc);
    }

    fn numberInsns(blocks: []const *BasicBlock) !u64 {
        var insn_id: u64 = 16;
        for (blocks) |block| {
            var iter = block.instructionIter(.{});
            block.from = insn_id;
            insn_id += 2;
            while (iter.next()) |insn| {
                insn.id = insn_id;
                insn_id += 2;
            }
            block.to = insn_id;
        }
        return insn_id;
    }

    // Caller owns the returned slice: free it with `self.mem`.
    pub fn postOrder(mem: std.mem.Allocator, head: *BasicBlock) ![]const *BasicBlock {
        const Action = enum { visitEdges, visitSelf };
        const Frame = struct { block: *BasicBlock, action: Action };

        var list: std.ArrayList(*BasicBlock) = .empty;
        errdefer list.deinit(mem);
        var seen: std.AutoHashMapUnmanaged(*BasicBlock, void) = .empty;
        defer seen.deinit(mem);
        var stack: std.ArrayList(Frame) = .empty;
        defer stack.deinit(mem);

        try stack.append(mem, .{ .block = head, .action = .visitEdges });

        while (stack.pop()) |frame| {
            if (frame.action == .visitSelf) {
                try list.append(mem, frame.block);
                continue;
            }
            const gop = try seen.getOrPut(mem, frame.block);
            if (gop.found_existing) continue;

            // Emit marker goes on first (deepest), so it pops after every
            // successor subtree has been emitted.
            try stack.append(mem, .{ .block = frame.block, .action = .visitSelf });
            // Push successors in reverse so they're *visited* in array order
            // (a stack pops last-pushed first). This matches a recursive
            // `successors.each` DFS, so the two-way branch tiebreak lines up
            // with the Ruby reference: the first successor finishes earliest in
            // postorder and thus lands latest in RPO (e.g. loop body before
            // exit).
            var succs = frame.block.successors();
            std.mem.reverse(?*BasicBlock, &succs);
            for (succs) |maybe| {
                const succ = maybe orelse continue;
                try stack.append(mem, .{ .block = succ, .action = .visitEdges });
            }
        }

        return list.toOwnedSlice(mem);
    }

    pub fn reversePostOrder(mem: std.mem.Allocator, head: *BasicBlock) ![]const *BasicBlock {
        const po = try postOrder(mem, head);
        std.mem.reverse(*BasicBlock, @constCast(po));
        return po;
    }

    pub fn getName(self: *CFG) []const u8 {
        return self.name;
    }

    pub fn depthFirstIterator(self: *CFG, alloc: std.mem.Allocator) !BasicBlock.DepthFirstIterator {
        return try self.head.depthFirstIterator(alloc);
    }

    /// Build live intervals with Wimmer's backward pass (paper Figure 4)
    pub fn buildIntervals(self: *CFG, mem: std.mem.Allocator) ![]Interval {
        const intervals = try mem.alloc(Interval, self.insn_count);
        for (intervals, 0..) |*iv, i| iv.* = Interval.empty(i);

        // Scratch liveness, filled and consumed within this pass only.
        var info = try CFGInfo.initEmpty(self.mem, self.blocks.len, self.insn_count);
        defer info.deinit();

        var live = try BitMap.initEmpty(self.mem, self.insn_count);
        defer live.deinit(self.mem);

        const rpo = self.blocks;

        // for each block b in reverse RPO order
        var bi = rpo.len;
        while (bi > 0) {
            bi -= 1;
            const b = rpo[bi];
            live.unsetAll();
            // Union all successors
            for (b.successors()) |maybe| {
                const succ = maybe orelse continue;

                // live = union of successor.liveIn for each successor of b
                live.setUnion(info.liveIn(succ));

                // for each phi function phi of successors of b
                var phis = succ.phiIter();
                const idx = succ.predIndexOf(b);
                while (phis.next()) |phi| {
                    std.debug.assert(phi.alias == null);

                    // live.add(phi.inputOf(b))
                    live.set(phi.data.phi.params.items[idx].id);
                }
            }

            // for each opnd in live do
            //   intervals[opnd].addRange(b.from, b.to)
            {
                var iter = live.iterator(.{});
                while (iter.next()) |set| {
                    try intervals[set].addRange(mem, b.from, b.to);
                }
            }

            {
                // for each operation op of b in reverse order do
                var iter = b.instructionIter(.{ .direction = .reverse });
                while (iter.next()) |op| {
                    if (op.data.isPhi()) break;

                    // for each output operand opnd of op do
                    if (op.outId()) |id| {
                        // Once we hit the definition, we need to shorten the
                        // live range as it could have been set to the
                        // beginning of the block pessimistically.
                        //
                        //   invervals[opnd].setFrom(op.id)
                        try intervals[id].setFrom(mem, id);
                        //   live.remove(opnd)
                        live.unset(id);
                    }

                    // for each input operand opd of op do
                    //   invervals[opd].addRange(b.from, op.id)
                    var it = op.data.inputIter();
                    while (it.next()) |opd| {
                        // Pessimistically add the range starting from
                        // the beginning of the block to the current location
                        try intervals[opd.id].addRange(mem, b.from, op.id);
                        live.set(opd.id);
                    }
                }
            }

            // for each phi function phi of b
            {
                var iter = b.phiIter();
                while (iter.next()) |phi| {
                    live.unset(phi.id);
                }
            }

            // if b is loop header then
            if (b.isLoopHeader()) {
                // loopEnd = last block of the loop starting at b
                const loop_end = b.loopEnd();

                // for each opnd in live do
                var it = live.iterator(.{});
                while (it.next()) |opnd| {
                    // intervals[opnd].addRange(b.from, loopEnd.to)
                    try intervals[opnd].addRange(mem, b.from, loop_end.to);
                }
            }

            // b.liveIn = live
            info.block_infos[b.name].live_in.setUnion(live);
        }

        // Ranges were discovered in descending order (reverse block walk); flip
        // each interval so consumers see ascending, disjoint ranges.
        for (intervals) |*iv| std.mem.reverse(Interval.Range, iv.ranges.items);

        return intervals;
    }

    pub const BlockInfo = struct {
        kill_set: BitMap,
        gen_set: BitMap,
        live_in: BitMap,

        fn initEmpty(mem: std.mem.Allocator, n: usize) !BlockInfo {
            return .{
                .kill_set = try BitMap.initEmpty(mem, n),
                .gen_set = try BitMap.initEmpty(mem, n),
                .live_in = try BitMap.initEmpty(mem, n),
            };
        }

        fn deinit(self: *BlockInfo, mem: std.mem.Allocator) void {
            self.kill_set.deinit(mem);
            self.gen_set.deinit(mem);
            self.live_in.deinit(mem);
        }
    };

    pub const CFGInfo = struct {
        mem: std.mem.Allocator,
        block_infos: []BlockInfo,

        /// An all-empty CFGInfo, one BlockInfo per block. `buildIntervals` fills
        /// the `live_in` sets on its single backward pass; `analyze` fills all
        /// three via the global fixpoint.
        pub fn initEmpty(mem: std.mem.Allocator, num_blocks: usize, insn_count: u64) !CFGInfo {
            const block_infos = try mem.alloc(BlockInfo, num_blocks);
            errdefer mem.free(block_infos);
            for (block_infos, 0..) |*bi, i| {
                errdefer for (block_infos[0..i]) |*p| p.deinit(mem);
                bi.* = try BlockInfo.initEmpty(mem, insn_count);
            }
            return .{ .mem = mem, .block_infos = block_infos };
        }

        /// The block's info, keyed by its name.
        pub fn get(self: *const CFGInfo, block: *BasicBlock) *const BlockInfo {
            return &self.block_infos[block.name];
        }

        /// Convenience: the block's live-in set.
        pub fn liveIn(self: *const CFGInfo, block: *BasicBlock) BitMap {
            return self.get(block).live_in;
        }

        pub fn deinit(self: *CFGInfo) void {
            for (self.block_infos) |*bi| bi.deinit(self.mem);
            self.mem.free(self.block_infos);
        }
    };

    pub fn analyze(self: *CFG, mem: std.mem.Allocator) !CFGInfo {
        const block_infos = try self.analyzeLiveness(mem, self.insn_count);
        return .{ .mem = mem, .block_infos = block_infos };
    }

    fn analyzeLiveness(self: *CFG, mem: std.mem.Allocator, insn_count: u64) ![]BlockInfo {
        const block_infos = try mem.alloc(BlockInfo, self.blocks.len);
        errdefer mem.free(block_infos);
        for (block_infos, 0..) |*bi, i| {
            errdefer for (block_infos[0..i]) |*p| p.deinit(mem);
            bi.* = try BlockInfo.initEmpty(mem, insn_count);
        }

        const rpo = self.blocks;

        // gen/kill: a def kills; a use gens. Phi params are uses on the
        // predecessor edge, not here, so they're excluded from gen.
        for (rpo) |block| {
            const bi = &block_infos[block.name];
            var iter = block.instructionIter(.{});
            while (iter.next()) |insn| {
                if (insn.outId()) |id| {
                    bi.kill_set.set(id);
                }
                if (!insn.data.isPhi()) { // Don't add phi params to the gen set
                    var opiter = insn.data.inputIter();
                    while (opiter.next()) |op| {
                        bi.gen_set.set(op.id);
                    }
                }
            }
        }

        var changed: bool = true;

        var block_live = try BitMap.initEmpty(self.mem, insn_count);
        defer block_live.deinit(self.mem);

        while (changed) {
            changed = false;
            for (rpo) |block| {
                const bi = &block_infos[block.name];
                block_live.unsetAll();

                for (block.successors()) |maybe| {
                    const succ = maybe orelse continue;
                    block_live.setUnion(block_infos[succ.name].live_in);

                    const idx = succ.predIndexOf(block);
                    var it = succ.phiIter();
                    while (it.next()) |insn| {
                        std.debug.assert(insn.alias == null);
                        block_live.set(insn.data.phi.params.items[idx].id);
                    }
                }
                block_live.setUnion(bi.gen_set);

                var not_kill = try bi.kill_set.clone(self.mem);
                defer not_kill.deinit(self.mem);
                not_kill.toggleAll();

                block_live.setIntersection(not_kill);
                if (!bi.live_in.eql(block_live)) {
                    changed = true;
                    // Replace block live_in with block_live
                    bi.live_in.unsetAll();
                    bi.live_in.setUnion(block_live);
                }
            }
        }

        return block_infos;
    }

    pub fn linearize(self: *CFG, mem: std.mem.Allocator) ![]const *Insn {
        var list: std.ArrayList(*Insn) = .empty;
        errdefer list.deinit(mem);

        for (self.blocks) |block| {
            var iter = block.instructionIter(.{});
            while (iter.next()) |insn| {
                if (insn.alias != null) continue; // dead phi
                try list.append(mem, insn);
            }
        }
        return list.toOwnedSlice(mem);
    }

    pub fn blockList(self: *CFG) []const *BasicBlock {
        return self.blocks;
    }

    pub fn blockCount(self: *CFG) usize {
        return self.blocks.len;
    }

    pub fn deinit(self: *CFG) void {
        for (self.children) |child| child.deinit();
        self.mem.free(self.children);
        for (self.blocks) |blk| {
            blk.deinit(self.mem);
        }
        self.mem.free(self.blocks);
        self.arena.deinit();
        self.mem.destroy(self);
    }
};

pub const CompileError = error{
    EmptyInstructionSequence,
};

fn buildCFG(mem: std.mem.Allocator, scope: *Scope) !*CFG {
    return try scope.cfg(mem);
}

test "basic block one instruction" {
    const scope = try Scope.init(std.testing.allocator, 0, "empty", null);
    // No `defer scope.deinit()` — cfg.deinit below cascades into scope.

    const val = try scope.pushLoadi(123);
    _ = try scope.pushLeave(val);  // auto-fills the block

    // scope.cfg asserts every block is sealed + filled. Fill happens on the
    // terminator push; seal has no automatic trigger, so do it here.
    try scope.sealBlock(scope.currentBlock());

    const cfg = try buildCFG(std.testing.allocator, scope);
    defer cfg.deinit();

    const bb = cfg.head;

    try std.testing.expectEqual(2, bb.insnCount());
}

test "CFG from compiler" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    const cfg = try compileScope(allocator, globals, "5 + 7");
    defer cfg.deinit();

    const bb = cfg.head;
    const start_type: ir.InstructionName = bb.startInsn().?.data;
    try std.testing.expectEqual(ir.InstructionName.getparam, start_type);

    const finish_type: ir.InstructionName = bb.finishInsn().?.data;
    try std.testing.expectEqual(ir.InstructionName.leave, finish_type);
}

test "blocks get range set" {
    const mem = std.testing.allocator;
    const f = try buildFunc(mem);
    defer f.cfg.deinit();
    var info = try f.cfg.analyze(mem);
    defer info.deinit();

    for (0..4) |id| {
        try std.testing.expectEqual(f.cfg.blocks[id].startInsn().?.id - 2, f.cfg.blocks[id].from);
        try std.testing.expectEqual(f.cfg.blocks[id].finishInsn().?.id + 2, f.cfg.blocks[id].to);
    }
}

test "live in" {
    const mem = std.testing.allocator;
    const f = try buildFunc(mem);
    defer f.cfg.deinit();
    var info = try f.cfg.analyze(mem);
    defer info.deinit();
    // Mirrors regalloc/test.rb test_live_in, asserting values by name:
    //   b1 [], b2 [r10], b3 [r10, r12, r13], b4 [r10, r12]
    try expectLiveIn(&info, f.cfg.blocks[0], &.{}); // entry
    try expectLiveIn(&info, f.cfg.blocks[1], &.{f.a}); // header
    try expectLiveIn(&info, f.cfg.blocks[2], &.{ f.a, f.acc, f.n }); // body
    try expectLiveIn(&info, f.cfg.blocks[3], &.{ f.a, f.acc }); // exit
}

test "build intervals" {
    const mem = std.testing.allocator;
    const f = try buildFunc(mem);
    defer f.cfg.deinit();
    const intervals = try f.cfg.buildIntervals(mem);
    defer {
        for (intervals) |*iv| iv.deinit(mem);
        mem.free(intervals);
    }

    const expectRanges = struct {
        fn r(ivs: []const Interval, insn: *Insn, expected: []const Interval.Range) !void {
            const got = ivs[insn.resolve().id].ranges.items;
            try std.testing.expectEqual(expected.len, got.len);
            for (expected, got) |e, g| {
                try std.testing.expectEqual(e.from, g.from);
                try std.testing.expectEqual(e.to, g.to);
            }
        }
    }.r;

    // r10: def → live through the loop → last use in exit (a + acc). The single
    // self-seeded pass leaves a seam at 52 (the loop extension's range abuts the
    // exit's range without merging) — two touching ranges, same covered set as
    // 18..54. The paper doesn't coalesce these; touching ranges draw as one bar.
    try expectRanges(intervals, f.a, &.{ .{ .from = 18, .to = 52 }, .{ .from = 52, .to = 54 } });
    // r11: def → dies on the entry→header edge (acc phi seed).
    try expectRanges(intervals, f.b, &.{.{ .from = 20, .to = 26 }});
    // r12: header phi, last body use at 44, dead through the body tail, revived at
    // the exit use (54) — the one value with a real lifetime hole [44, 52).
    try expectRanges(intervals, f.acc, &.{ .{ .from = 26, .to = 44 }, .{ .from = 52, .to = 54 } });
    // r13: header phi → last body use (n - 1); no post-loop use, so no hole.
    try expectRanges(intervals, f.n, &.{.{ .from = 26, .to = 48 }});
    // r14: body def → back edge (body.to).
    try expectRanges(intervals, f.acc_next, &.{.{ .from = 44, .to = 52 }});
    // r15: body def → back edge (body.to).
    try expectRanges(intervals, f.n_next, &.{.{ .from = 48, .to = 52 }});
}

test "loop header detection and loopEnd (Wimmer CFG)" {
    const mem = std.testing.allocator;
    const f = try buildFunc(mem);
    defer f.cfg.deinit();
    var info = try f.cfg.analyze(mem);
    defer info.deinit();

    // Block 1 is the loop header (the body, block 2, has the back edge into
    // it); no other block is.
    try std.testing.expect(f.cfg.blocks[1].isLoopHeader());
    try std.testing.expect(!f.cfg.blocks[0].isLoopHeader());
    try std.testing.expect(!f.cfg.blocks[2].isLoopHeader());
    try std.testing.expect(!f.cfg.blocks[3].isLoopHeader());

    // loopEnd == the latch (body block).
    try std.testing.expectEqual(f.cfg.blocks[2], f.cfg.blocks[1].loopEnd());
}

test "loop header detection with next" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    const cfg = try compileScope(allocator, globals,
        \\ i = 10
        \\ while i > 0
        \\   i -= 1
        \\   next if i == 5
        \\   puts i
        \\ end
    );
    defer cfg.deinit();

    var info = try cfg.analyze(allocator);
    defer info.deinit();

    const blocks = cfg.blockList();
    try std.testing.expectEqual(7, blocks.len);

    // Only the header (block 1) is a loop header; the `next`-if diamond
    // (blocks 4..6) and everything else are not.
    for (blocks, 0..) |bb, idx| {
        try std.testing.expectEqual(idx == 1, bb.isLoopHeader());
    }

    // loopEnd == max `.to` over the *latches* (back-edge preds). Cross-checks
    // the max-over-all-preds implementation: the pre-loop entry pred is present
    // but must be excluded because it precedes the header in RPO.
    const header = blocks[1];
    var latch_max: usize = 0;
    var saw_entry = false;
    for (header.predecessors.items) |p| {
        if (p.from >= header.from) {
            if (p.to > latch_max) latch_max = p.to;
        } else {
            saw_entry = true;
        }
    }
    try std.testing.expect(saw_entry);
    try std.testing.expectEqual(latch_max, header.loopEnd().to);
}

test "no loop headers in an acyclic CFG" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    const cfg = try compileScope(allocator, globals,
        \\ def foo y
        \\   if y < 3
        \\     y + 1
        \\   else
        \\     y + 4
        \\   end
        \\ end
    );
    defer cfg.deinit();

    const insn = (try findInsn(cfg, ir.InstructionName.define_method)).?;
    const methodcfg = insn.data.define_method.func;

    var info = try methodcfg.analyze(allocator);
    defer info.deinit();

    for (methodcfg.blockList()) |bb| {
        try std.testing.expect(!bb.isLoopHeader());
    }
}

test "complex loop with if" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    const code =
        \\ def foo y, z
        \\   while y
        \\     if y < 3
        \\       y + 1
        \\     else
        \\       if y > 5
        \\         y + 1
        \\       else
        \\         z + 1
        \\       end
        \\     end
        \\   end
        \\   y
        \\ end
    ;
    const cfg = try compileScope(allocator, globals, code);
    defer cfg.deinit();

    const insn = (try findInsn(cfg, ir.InstructionName.define_method)).?;
    _ = insn.data.define_method.func;
}

test "jumps targets get predecessors" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    const code =
        \\ def foo y
        \\   if y < 3
        \\     y + 1
        \\   else
        \\     y + 4
        \\   end
        \\ end
    ;
    const cfg = try compileScope(allocator, globals, code);
    defer cfg.deinit();

    const insn = (try findInsn(cfg, ir.InstructionName.define_method)).?;
    const methodcfg = insn.data.define_method.func;

    // We should have 4 blocks
    const blocks = methodcfg.blockList();

    try std.testing.expectEqual(4, blocks.len);
    try std.testing.expectEqual(0, blocks[0].predecessors.items.len);
    try std.testing.expectEqual(1, blocks[1].predecessors.items.len);
    try std.testing.expectEqual(1, blocks[2].predecessors.items.len);
    try std.testing.expectEqual(2, blocks[3].predecessors.items.len);

    // Block 1 should point at block 0
    try std.testing.expectEqual(blocks[0], blocks[1].predecessors.items[0]);

    // Block 2 should point at block 0
    try std.testing.expectEqual(blocks[0], blocks[2].predecessors.items[0]);

    // Block 3 should point at block 1 and 2
    const preds = blocks[3].predecessors.items;

    try std.testing.expect(preds[0] == blocks[1] or preds[1] == blocks[1]);
    try std.testing.expect(preds[0] == blocks[2] or preds[1] == blocks[2]);
}

// `if` without an else branch. In Ruby this evaluates to nil on the false
// path, so compileIfNode must synthesize a `loadnil` in the else arm rather
// than dereferencing node.*.subsequent (which is null). Currently
// compileIfNode does `@ptrCast(node.*.subsequent)` unconditionally and will
// crash. Skip until we handle the missing-else case.
test "if without else evaluates to nil on false path" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    const cfg = try compileScope(allocator, globals,
        \\ x = if false then 1 end
    );
    defer cfg.deinit();

    // We should have 4 blocks
    const blocks = cfg.blockList();
    try std.testing.expectEqual(4, blocks.len);
    try std.testing.expectEqual(0, blocks[0].predecessors.items.len);
    try std.testing.expectEqual(1, blocks[1].predecessors.items.len);
    try std.testing.expectEqual(1, blocks[2].predecessors.items.len);
    try std.testing.expectEqual(2, blocks[3].predecessors.items.len);

    // Block 1 should point at block 0
    try std.testing.expectEqual(blocks[0], blocks[1].predecessors.items[0]);

    // Block 2 should point at block 0
    try std.testing.expectEqual(blocks[0], blocks[2].predecessors.items[0]);

    // Block 3 should point at block 1 and 2
    const preds = blocks[3].predecessors.items;

    try std.testing.expect(preds[0] == blocks[1] or preds[1] == blocks[1]);
    try std.testing.expect(preds[0] == blocks[2] or preds[1] == blocks[2]);
}

// A `return` inside a branch terminates that branch's current block with
// `.leave`. compileIfNode currently pushes an unconditional `jump if_exit`
// after each branch unconditionally — so a returning branch ends up with
// TWO terminators AND if_exit gets a spurious predecessor for a control
// flow edge that can never fire. Skip until pushJump becomes a no-op
// after a terminator (or compileNode signals early termination).
test "return in a branch doesn't emit a jump after leave" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    const outer_cfg = try compileScope(allocator, globals,
        \\ def foo x
        \\   if x
        \\     return 42
        \\   else
        \\     99
        \\   end
        \\ end
    );
    defer outer_cfg.deinit();
    const insn = (try findInsn(outer_cfg, ir.InstructionName.define_method)).?;
    const method_cfg = insn.data.define_method.func;

    // blockList is RPO. `then` ends in a leave (no successor), so it sorts last;
    // the else→if_exit chain lands before it: entry, else, if_exit, then.
    const blocks = method_cfg.blockList();
    try std.testing.expectEqual(4, blocks.len);

    const entry_block = blocks[0];
    const else_block = blocks[1];
    const if_exit = blocks[2];
    const then_block = blocks[3];

    // The `then` block must end in `.leave` (from `return 42`) — the fix is
    // that pushJump no-ops on an already-terminated block, so no spurious
    // jump gets appended after the leave.
    try std.testing.expectEqual(
        ir.InstructionName.leave,
        @as(ir.InstructionName, then_block.finishInsn().?.data),
    );

    // The else side reached the merge with a normal jump.
    try std.testing.expectEqual(
        ir.InstructionName.jump,
        @as(ir.InstructionName, else_block.finishInsn().?.data),
    );

    // if_exit has ONE predecessor: only the else side actually falls through.
    // The then side terminated with leave, so it does NOT contribute an edge.
    try std.testing.expectEqual(1, if_exit.predecessors.items.len);
    try std.testing.expectEqual(else_block, if_exit.predecessors.items[0]);

    // Entry still splits into both branches — cond edges are eager, they
    // don't retroactively vanish just because one arm ended up terminating.
    try std.testing.expectEqual(
        ir.InstructionName.cond,
        @as(ir.InstructionName, entry_block.finishInsn().?.data),
    );
}

// Both branches of an `if` return. compileIfNode currently leaves
// `current_block` pointing at `else_entry` (which already ends in `.leave`
// from the else-side return) and returns `truthy` — the `.leave` instruction
// pushed by the then-side `compileReturnNode`.
//
// The caller (compileScopeNode) then does `pushLeave(last_op)` on
// `else_entry`, appending a *second* `.leave` after the existing one AND
// wrapping a terminator insn as an SSA value (`leave(leave)`).
//
// Skip until compileIfNode moves current_block to `if_exit` (and returns a
// legitimate non-terminator value there — e.g., a fresh loadnil) when both
// arms terminate.
test "if with return in both branches doesn't double-terminate else" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    const outer_cfg = try compileScope(allocator, globals,
        \\ def foo x
        \\   if x
        \\     return 1
        \\   else
        \\     return 2
        \\   end
        \\ end
    );
    defer outer_cfg.deinit();
    const insn = (try findInsn(outer_cfg, ir.InstructionName.define_method)).?;
    const method_cfg = insn.data.define_method.func;

    const blocks = method_cfg.blockList();
    // entry, then, else. The if_exit merge is unreachable (both arms return)
    // and swept away when the Scope hands off the CFG.
    try std.testing.expectEqual(3, blocks.len);

    const then_block = blocks[1];
    const else_block = blocks[2];

    // The then arm is `loadi 1; leave` — nothing after the leave.
    try std.testing.expectEqual(2, then_block.insnCount());
    try std.testing.expectEqual(
        ir.InstructionName.leave,
        @as(ir.InstructionName, then_block.finishInsn().?.data),
    );

    // Same for the else arm. Currently fails: else_entry gets a third
    // instruction, a second `.leave` from compileScopeNode's pushLeave.
    try std.testing.expectEqual(2, else_block.insnCount());
    try std.testing.expectEqual(
        ir.InstructionName.leave,
        @as(ir.InstructionName, else_block.finishInsn().?.data),
    );

    // Every `.leave.in` must be a real SSA value — never a terminator.
    // Currently fails: the scope-level pushLeave receives `truthy` (a leave
    // insn) as its operand, so we get `leave(leave(loadi 1))`.
    for (blocks) |bb| {
        var it = bb.instructionIter(.{});
        while (it.next()) |i| {
            if (i.data == .leave) {
                try std.testing.expect(i.data.leave.in.data != .leave);
                try std.testing.expect(i.data.leave.in.data != .jump);
                try std.testing.expect(i.data.leave.in.data != .cond);
            }
        }
    }
}

// Code after an `if` whose branches both `return` must not land in the
// already-terminated else block. compileIfNode parks current_block on a fresh
// `if_exit` even in the both-terminated case, so the trailing `99` emits into
// that well-formed merge rather than scribbling past the else's terminator.
// if_exit is unreachable (nothing jumps to it), so the finished CFG sweeps it
// away — the observable guarantee is that the else arm stays clean.
test "dead code after both-branch-return if is swept" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    const outer_cfg = try compileScope(allocator, globals,
        \\ def foo x
        \\   if x
        \\     return 1
        \\   else
        \\     return 2
        \\   end
        \\   99
        \\ end
    );
    defer outer_cfg.deinit();
    const insn = (try findInsn(outer_cfg, ir.InstructionName.define_method)).?;
    const method_cfg = insn.data.define_method.func;

    const blocks = method_cfg.blockList();
    // entry, then, else. The if_exit that caught the trailing `99` is
    // unreachable and gets swept, so only three blocks survive.
    try std.testing.expectEqual(3, blocks.len);

    const else_block = blocks[2];

    // Else arm is exactly `loadi 2; leave`. The `99` must NOT land here — it
    // was emitted into the (now swept) if_exit, not appended past the return.
    try std.testing.expectEqual(2, else_block.insnCount());
    try std.testing.expectEqual(
        ir.InstructionName.leave,
        @as(ir.InstructionName, else_block.finishInsn().?.data),
    );
}

// When an inner `if` has `return` in both arms, the outer `if`'s then-arm
// never falls through. During construction compileIfNode still parks on a
// fresh `inner_if_exit` (with a loadnil), which the outer sees as
// non-terminated — so it pushes `jump outer_if_exit`, giving outer_if_exit a
// second predecessor and a phi whose then-operand lives in the dead
// inner_if_exit.
//
// The Scope's finishing sweep cleans this up: inner_if_exit is unreachable
// (both inner arms returned, so it has 0 preds), so it is pruned. As it goes,
// its `jump outer_if_exit` edge is detached — outer_if_exit drops back to a
// single predecessor (the outer else side) and the matching phi operand is
// removed, leaving a single-input phi that simplifyPhis folds away. So the
// finished CFG has the ideal shape: outer_if_exit with one pred and no live
// phi.
test "nested if with both-branch returns: dead inner merge and its edge are swept" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    const outer_cfg = try compileScope(allocator, globals,
        \\ def foo x, y
        \\   if x
        \\     if y
        \\       return 1
        \\     else
        \\       return 2
        \\     end
        \\   else
        \\     3
        \\   end
        \\ end
    );
    defer outer_cfg.deinit();
    const insn = (try findInsn(outer_cfg, ir.InstructionName.define_method)).?;
    const method_cfg = insn.data.define_method.func;

    const blocks = method_cfg.blockList();
    // The dead inner_if_exit (originally block 6) is swept, so six blocks
    // survive, renumbered densely in creation order:
    //   0 entry
    //   1 outer_then
    //   2 outer_else
    //   3 outer_if_exit
    //   4 inner_then
    //   5 inner_else
    try std.testing.expectEqual(6, blocks.len);

    const outer_if_exit = blocks[3];
    const inner_then = blocks[4];
    const inner_else = blocks[5];

    // Both inner arms end in `.leave` — the returns.
    try std.testing.expectEqual(
        ir.InstructionName.leave,
        @as(ir.InstructionName, inner_then.finishInsn().?.data),
    );
    try std.testing.expectEqual(
        ir.InstructionName.leave,
        @as(ir.InstructionName, inner_else.finishInsn().?.data),
    );

    // The dead inner_if_exit's `jump outer_if_exit` edge was detached: the
    // outer merge is back to a single predecessor (the outer else side)...
    try std.testing.expectEqual(1, outer_if_exit.predecessors.items.len);

    // ...and the now single-input phi was folded away, so no live phi remains.
    var phis = outer_if_exit.phiIter();
    try std.testing.expectEqual(@as(?*Insn, null), phis.next());
}

// Regular `while`: `next` jumps to the loop header (the block that
// evaluates the condition), so on the next iteration the predicate runs
// again. RPO block ordering (the `next` block ends in a back-edge jump, so
// it sorts last):
//   0 entry
//   1 header    ← 3 preds: entry, `next`'s block, natural body tail
//   2 exit
//   3 body
//   4 next-if else (empty, jumps to if_exit)
//   5 next-if if_exit (contains `puts i`)
//   6 next-if then (contains next)
test "next jumps to the loop header" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    const cfg = try compileScope(allocator, globals,
        \\ i = 10
        \\ while i > 0
        \\   i -= 1
        \\   next if i == 5
        \\   puts i
        \\ end
    );
    defer cfg.deinit();

    const blocks = cfg.blockList();
    try std.testing.expectEqual(7, blocks.len);

    const header = blocks[1];
    const then_of_next_if = blocks[6];
    const if_exit_of_next_if = blocks[5];

    // Header receives 3 edges: pre-loop, natural body-tail, `next`.
    try std.testing.expectEqual(3, header.predecessors.items.len);

    // The block containing `next` ends in exactly one terminator: a jump
    // to the header.
    try std.testing.expectEqual(
        ir.InstructionName.jump,
        @as(ir.InstructionName, then_of_next_if.finishInsn().?.data),
    );
    try std.testing.expectEqual(header, then_of_next_if.finishInsn().?.data.jump.target);

    // `puts i` lives in the if_exit block (reached only when `next` wasn't
    // taken), NOT in the `next` block.
    var found_puts_in_then = false;
    var then_iter = then_of_next_if.instructionIter(.{});
    while (then_iter.next()) |insn| {
        if (insn.data == .call and std.mem.eql(u8, insn.data.call.name, "puts")) {
            found_puts_in_then = true;
        }
    }
    try std.testing.expect(!found_puts_in_then);

    var found_puts_in_if_exit = false;
    var exit_iter = if_exit_of_next_if.instructionIter(.{});
    while (exit_iter.next()) |insn| {
        if (insn.data == .call and std.mem.eql(u8, insn.data.call.name, "puts")) {
            found_puts_in_if_exit = true;
        }
    }
    try std.testing.expect(found_puts_in_if_exit);
}

// `break VALUE` routes VALUE into the loop's exit block via a phi.
// RPO ordering (exit is reached from the break site + the header's cond-false
// edge, both of which sort before it):
//   0 entry (i = 0)
//   1 header
//   2 body
//   3 else    (empty)
//   4 if_exit
//   5 then    (`break 42`)
//   6 exit    ← 2 preds: header (nil), then_of_if (loadi 42)
test "break with value flows into the loop exit via a phi" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    const cfg = try compileScope(allocator, globals,
        \\ i = 0
        \\ result = while i < 10
        \\   break 42 if i == 5
        \\   i += 1
        \\ end
    );
    defer cfg.deinit();

    const blocks = cfg.blockList();
    const exit = blocks[6];

    // exit reached from two predecessors: cond-false (header) with nil,
    // and the break site with loadi(42).
    try std.testing.expectEqual(2, exit.predecessors.items.len);

    // exit starts with a phi merging the two contributions.
    try std.testing.expectEqual(
        ir.InstructionName.phi,
        @as(ir.InstructionName, exit.startInsn().?.data),
    );
    try std.testing.expectEqual(2, exit.startInsn().?.data.phi.params.items.len);
}

// Bare `break` (no value) — both phi operands are `loadnil` instructions,
// but they're two DIFFERENT insns (one seeded on the cond-false edge, one
// pushed at the break site). Braun's tryRemoveTrivialPhi compares by pointer
// identity, not semantic equality, so the phi survives. A future value-
// numbering / constant-folding pass would collapse it.
test "bare break emits a phi of two loadnil operands" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    const cfg = try compileScope(allocator, globals,
        \\ i = 0
        \\ while i < 10
        \\   break if i == 5
        \\   i += 1
        \\ end
    );
    defer cfg.deinit();

    const blocks = cfg.blockList();
    const exit = blocks[6]; // RPO: same shape as the break-with-value test above

    try std.testing.expectEqual(2, exit.predecessors.items.len);

    // Phi survives — two operands, both loadnil.
    const first = exit.startInsn().?;
    try std.testing.expectEqual(
        ir.InstructionName.phi,
        @as(ir.InstructionName, first.data),
    );
    try std.testing.expectEqual(2, first.data.phi.params.items.len);
    for (first.data.phi.params.items) |p| {
        try std.testing.expectEqual(
            ir.InstructionName.loadnil,
            @as(ir.InstructionName, p.data),
        );
    }
}

// Both arms of the `if` read the same variable `y`, which is defined once
// (`y = x`) in the entry block. Braun's construction reads back to entry
// from both arm entries, so `truthy == falsy == getparam(1)`. compileIfNode
// pushes phi(gp1, gp1) at if_exit — a textbook trivial phi. After canonicalize
// runs, the phi should be marked as aliased to gp1, and any consumer of that
// phi (here, the scope-final `leave`) should reference gp1 directly with no
// phi in the operand chain.
test "trivial phi from same-value branches is aliased away" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    const outer_cfg = try compileScope(allocator, globals,
        \\ def foo x
        \\   y = x
        \\   if x
        \\     y
        \\   else
        \\     y
        \\   end
        \\ end
    );
    defer outer_cfg.deinit();
    const insn = (try findInsn(outer_cfg, ir.InstructionName.define_method)).?;
    const method_cfg = insn.data.define_method.func;

    const blocks = method_cfg.blockList();
    const if_exit = blocks[3];

    // The phi is still in the block (dead-code sweep is future work), but
    // it's been marked as aliased.
    const first = if_exit.startInsn().?;
    try std.testing.expectEqual(
        ir.InstructionName.phi,
        @as(ir.InstructionName, first.data),
    );
    try std.testing.expect(first.alias != null);

    // The scope-final `leave` references gp1 (Ruby's `x` parameter — self
    // is param 0, so `x` is index 1) directly, NOT the phi.
    const leave_insn = if_exit.finishInsn().?;
    try std.testing.expectEqual(
        ir.InstructionName.leave,
        @as(ir.InstructionName, leave_insn.data),
    );
    try std.testing.expectEqual(
        ir.InstructionName.getparam,
        @as(ir.InstructionName, leave_insn.data.leave.in.data),
    );
    try std.testing.expectEqual(1, leave_insn.data.leave.in.data.getparam.index);
}

test "reversePostOrder on the if-diamond: entry first, merge last" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    const outer_cfg = try compileScope(allocator, globals,
        \\ def foo y
        \\   if y < 3
        \\     y + 1
        \\   else
        \\     y + 4
        \\   end
        \\ end
    );
    defer outer_cfg.deinit();
    const insn = (try findInsn(outer_cfg, ir.InstructionName.define_method)).?;
    const cfg = insn.data.define_method.func;

    // Creation order: entry(0), then(1), else(2), if_exit(3).
    const blocks = cfg.blockList();
    try std.testing.expectEqual(4, blocks.len);

    const rpo = cfg.blocks;

    try std.testing.expectEqual(4, rpo.len);
    // Entry sorts first; the merge (2 predecessors) sorts last.
    try std.testing.expectEqual(cfg.head, rpo[0]);
    try std.testing.expectEqual(blocks[3], rpo[3]);

    // Core RPO invariant on this acyclic graph: every block precedes each of
    // its successors.
    var index_of: std.AutoHashMapUnmanaged(*BasicBlock, usize) = .empty;
    defer index_of.deinit(allocator);
    for (rpo, 0..) |bb, i| try index_of.put(allocator, bb, i);
    for (rpo) |bb| {
        for (bb.successors()) |maybe| {
            const succ = maybe orelse continue;
            try std.testing.expect(index_of.get(bb).? < index_of.get(succ).?);
        }
    }
}

test "reversePostOrder on a loop: single back-edge, no duplicates" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    const cfg = try compileScope(allocator, globals,
        \\ i = 0
        \\ while i < 10
        \\   i += 1
        \\ end
    );
    defer cfg.deinit();

    const rpo = cfg.blocks;

    try std.testing.expectEqual(cfg.head, rpo[0]);

    var index_of: std.AutoHashMapUnmanaged(*BasicBlock, usize) = .empty;
    defer index_of.deinit(allocator);
    for (rpo, 0..) |bb, i| {
        // No block emitted twice.
        try std.testing.expect(!index_of.contains(bb));
        try index_of.put(allocator, bb, i);
    }

    // Exactly one edge points to an equal-or-earlier index — the loop back-edge.
    var back_edges: usize = 0;
    for (rpo) |bb| {
        for (bb.successors()) |maybe| {
            const succ = maybe orelse continue;
            if (index_of.get(succ).? <= index_of.get(bb).?) back_edges += 1;
        }
    }
    try std.testing.expectEqual(1, back_edges);
}

test "finished CFG has no unreachable blocks" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    // Both inner arms return, orphaning the inner merge block. The Scope's
    // finishing sweep drops it from cfg.blocks, so every surviving block is
    // reachable from head and RPO visits all of them.
    const outer_cfg = try compileScope(allocator, globals,
        \\ def foo x, y
        \\   if x
        \\     if y
        \\       return 1
        \\     else
        \\       return 2
        \\     end
        \\   else
        \\     3
        \\   end
        \\ end
    );
    defer outer_cfg.deinit();
    const cfg = outer_cfg.children[0];

    const blocks = cfg.blockList();
    try std.testing.expectEqual(6, blocks.len);

    const rpo = cfg.blocks;

    // No unreachable blocks remain, so RPO covers the whole block list.
    try std.testing.expectEqual(blocks.len, rpo.len);
}

test "linearize" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    const outer_cfg = try compileScope(allocator, globals,
        \\ def foo x, y
        \\   if x
        \\     if y < 3
        \\       y + x
        \\     else
        \\       x - y
        \\     end
        \\   else
        \\     3
        \\   end
        \\ end
    );
    defer outer_cfg.deinit();
    const inner = outer_cfg.children[0];
    const insns = try inner.linearize(allocator);
    defer allocator.free(insns);
    try std.testing.expectEqual(19, insns.len);
}

fn findBBWithInsn(cfg: *CFG, name: ir.InstructionName) !?*BasicBlock {
    var iter = try cfg.depthFirstIterator(cfg.mem);
    defer iter.deinit(cfg.mem);

    while (try iter.next(cfg.mem)) |bb| {
        var insni = bb.instructionIter(.{});
        while (insni.next()) |insn| {
            if (name == @as(ir.InstructionName, insn.data)) {
                return bb;
            }
        }
    }

    return null;
}

fn findInsn(cfg: *CFG, name: ir.InstructionName) !?*ir.InstructionListNode {
    var iter = try cfg.depthFirstIterator(cfg.mem);
    defer iter.deinit(cfg.mem);

    while (try iter.next(cfg.mem)) |bb| {
        var insni = bb.instructionIter(.{});
        while (insni.next()) |insn| {
            if (name == @as(ir.InstructionName, insn.data)) {
                return insn;
            }
        }
    }

    return null;
}

fn compileScope(allocator: std.mem.Allocator, globals: *Globals, code: []const u8) !*CFG {
    const parser = try prism.Prism.newParserCtx(allocator);
    defer parser.deinit();
    parser.init(code, code.len, null);
    const root = parser.parse();
    defer parser.nodeDestroy(root);

    var scope_node = try prism.pmNewScopeNode(root);
    const cc = try Compiler.init(allocator, globals, parser);
    defer cc.deinit(allocator);
    return try cc.compile(&scope_node);
}

// Build a call-arg list the way compiler.zig does: the ArrayList is handed to
// the instruction, which owns it and frees it (with the same allocator) later.
fn argList(mem: std.mem.Allocator, items: []const *Insn) !std.ArrayList(*Insn) {
    var list: std.ArrayList(*Insn) = .empty;
    try list.appendSlice(mem, items);
    return list;
}

/// The CFG plus handles to the SSA defs the liveness test asserts against.
/// Captured during construction (the only time the scope is live) so the test
/// can check *which* values are live-in by name rather than just counting.
const BuiltFunc = struct {
    cfg: *CFG,
    a: *Insn, // r10: defined once in entry, only used at exit — live across the loop
    b: *Insn, // r11: param 1, seeds n; dies on the entry→header edge
    acc: *Insn, // r12: header phi, loop-carried
    n: *Insn, // r13: header phi, loop-carried
    acc_next: *Insn, // r14: acc * n, defined in body
    n_next: *Insn, // r15: n - 1, defined in body
};

///   def f(a, b)
///     acc = 1
///     n = b
///     while n >= 1
///       acc = acc * n
///       n = n - 1
///     end
///     a + acc
///   end
///
fn buildFunc(mem: std.mem.Allocator) !BuiltFunc {
    const scope = try Scope.init(mem, 0, "f", null);

    const entry = scope.currentBlock(); // b1
    const header = try scope.newBlock(); // b2 (phis land here)
    const body = try scope.newBlock(); // b3 (back edge)
    const exit = try scope.newBlock(); // b4 (return)

    // b1: params + loop seed, jump into header (header's 1st predecessor).
    const a = try scope.pushGetParam(0); // r10
    const b = try scope.pushGetParam(1); // r11
    try scope.writeVariable("a", entry, a);
    try scope.writeVariable("acc", entry, try scope.pushLoadi(1));
    try scope.writeVariable("n", entry, b);
    try scope.pushJump(header);
    try scope.sealBlock(entry); // no predecessors — safe to seal immediately

    // b2: header is UNSEALED (back edge not added yet) — these reads create the
    // incomplete phis for acc/n.
    scope.setCurrentBlock(header);
    // Read acc/n here to force their header phis and capture the handles for
    // the liveness test (acc mirrors build_func's b2(r12), n its r13). acc
    // isn't otherwise used until the body; n is used by the condition below.
    const acc_h = try scope.readVariable("acc", header);
    const n_h = try scope.readVariable("n", header);
    const lt = try scope.pushCall(n_h, "<", try argList(mem, &.{try scope.pushLoadi(1)}));
    const pred = try scope.pushTest(lt);
    try scope.pushCond(pred, exit, body); // n<1 → exit, else → body

    // b3: body's only predecessor is the header, so seal it before filling.
    try scope.sealBlock(body);
    scope.setCurrentBlock(body);
    const acc_b = try scope.readVariable("acc", body);
    const n_b = try scope.readVariable("n", body);
    const acc_next = try scope.pushCall(acc_b, "*", try argList(mem, &.{n_b})); // r14
    try scope.writeVariable("acc", body, acc_next);
    const n_next = try scope.pushCall(n_b, "-", try argList(mem, &.{try scope.pushLoadi(1)})); // r15
    try scope.writeVariable("n", body, n_next);
    try scope.pushJump(header); // back edge: header's 2nd predecessor

    // Header's predecessors are now complete [entry, body] → seal fills the phis.
    try scope.sealBlock(header);
    try scope.sealBlock(exit);

    // b4: return a + acc.
    scope.setCurrentBlock(exit);
    const acc_x = try scope.readVariable("acc", exit);
    const a_x = try scope.readVariable("a", exit);
    _ = try scope.pushLeave(try scope.pushCall(a_x, "+", try argList(mem, &.{acc_x})));

    return .{
        .cfg = try scope.cfg(mem),
        .a = a,
        .b = b,
        .acc = acc_h,
        .n = n_h,
        .acc_next = acc_next,
        .n_next = n_next,
    };
}

/// Assert that exactly `expected` values are live-in to `block`. Resolves phi
/// aliases so callers can pass the pre-simplification handles from BuiltFunc.
fn expectLiveIn(info: *const CFG.CFGInfo, block: *BasicBlock, expected: []const *Insn) !void {
    const live_in = info.liveIn(block);
    try std.testing.expectEqual(expected.len, live_in.count());
    for (expected) |insn| {
        try std.testing.expect(live_in.isSet(insn.resolve().id));
    }
}

test "buildFunc: loop CFG shape matches build_func" {
    const allocator = std.testing.allocator;

    const cfg = (try buildFunc(allocator)).cfg;
    defer cfg.deinit();

    // entry → header → body → exit, all reachable (RPO drops nothing).
    const rpo = cfg.blocks;
    try std.testing.expectEqual(4, rpo.len);
    try std.testing.expectEqual(cfg.head, rpo[0]);

    // The loop header is the block with two predecessors [entry, body].
    var index_of: std.AutoHashMapUnmanaged(*BasicBlock, usize) = .empty;
    defer index_of.deinit(allocator);
    for (rpo, 0..) |bb, i| try index_of.put(allocator, bb, i);

    const header = rpo[1];
    try std.testing.expectEqual(2, header.predecessors.items.len);

    // Header starts with (live) phis for the loop-carried acc/n.
    try std.testing.expectEqual(ir.InstructionName.phi, @as(ir.InstructionName, header.startInsn().?.data));

    // Exactly one back edge (a successor at an equal-or-earlier RPO index).
    var back_edges: usize = 0;
    for (rpo) |bb| {
        for (bb.successors()) |maybe| {
            const succ = maybe orelse continue;
            if (index_of.get(succ).? <= index_of.get(bb).?) back_edges += 1;
        }
    }
    try std.testing.expectEqual(1, back_edges);
}
