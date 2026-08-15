const ir = @import("ir.zig");
const Insn = ir.InstructionListNode;
const std = @import("std");
const function = @import("function.zig");
const Function = function.Function;
const BasicBlock = @import("basic_block.zig").BasicBlock;
const assert = @import("std").debug.assert;

pub const Scope = struct {
    /// Per-local defs, keyed by source name (interned upstream) then block.
    /// Outer StringHashMap handles content-based string hashing; inner
    /// AutoHashMap uses block pointer identity.
    const DefMap = std.StringHashMapUnmanaged(std.AutoHashMapUnmanaged(*BasicBlock, *Insn));

    /// Compile-time loop context. `break` jumps to `break_target` and
    /// `next` jumps to `next_target`. `break_var` is a fake-local that
    /// carries the loop's exit value through Braun's phi construction: each
    /// break site does `writeVariable(break_var, current, value)` before
    /// jumping, and the loop's natural cond-false predecessor seeds it with
    /// nil. compileWhileNode reads it back at the exit block.
    ///
    /// `value_break` records whether any `break EXPR` (a break carrying a real
    /// value) was seen. When it stays false — no break at all, or only bare
    /// `break`s (which yield nil, same as a natural exit) — the loop's value is
    /// unconditionally nil, so compileWhileNode skips the `break_var` read and
    /// just emits a fresh nil at the exit; the now-unused seed is left for DCE.
    pub const LoopFrame = struct {
        next_target: *BasicBlock,
        break_target: *BasicBlock,
        break_var: []const u8,
        value_break: bool = false,
    };

    insn_id: usize = 0,
    block_name: usize = 0,
    loop_var_seq: u32 = 0,
    id: u32,
    name: []const u8,
    /// This scope's Ruby locals, in the order Prism lists them
    locals: []const []const u8 = &.{},

    /// Blocks and "rescue" force env to exist. We have to read / write locals
    /// in memory for those cases.
    has_blocks: bool = false,
    has_rescue: bool = false,
    /// The innermost landing pad, while a protected region is being compiled.
    handler: ?*BasicBlock = null,
    /// How many `ensure` regions enclose the node being compiled, and the height
    /// of `loop_stack` when the innermost one opened.
    ensure_depth: u32 = 0,
    ensure_loop_floor: usize = 0,
    parent: ?*Scope,
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    children: std.ArrayList(*Function) = .empty,
    entry_block: *BasicBlock,
    current_block: *BasicBlock,
    blocks: std.ArrayList(*BasicBlock),
    currentDef: DefMap,
    incomplete_phis: std.AutoHashMapUnmanaged(*BasicBlock, std.StringHashMapUnmanaged(*Insn)) = .empty,
    loop_stack: std.ArrayList(LoopFrame) = .empty,

    pub fn getName(self: *Scope) []const u8 {
        return self.name;
    }

    pub fn writeVariable(self: *Scope, name: []const u8, block: *BasicBlock, value: *Insn) !void {
        const gop = try self.currentDef.getOrPut(self.allocator, name);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.put(self.allocator, block, value);
    }

    fn tryRemoveTrivialPhi(phi: *Insn) !*Insn {
        var same: ?*Insn = null;
        for (phi.data.phi.params.items) |raw_op| {
            // Resolve through prior aliases so a phi whose operand-of-record
            // is now forwarded compares equal to whatever it forwards to.
            const op = raw_op.resolve();
            if (op == same or op == phi) continue; // dup or self-ref
            if (same != null) return phi; // merges >=2 distinct values
            same = op;
        }

        // Trivial: `same` is the sole real operand. Forward the phi via
        // aliasing — no use-list walk needed. If `same` is null the phi has
        // no non-self operands (undef case); leave it alone.
        const target = same orelse return phi;
        if (target != phi) phi.alias = target;
        return target;
    }

    fn addPhiOperands(self: *Scope, name: []const u8, block: *BasicBlock, phi: *Insn) !*Insn {
        for (block.predecessors.items) |pred| {
            const operand = try self.readVariable(name, pred);
            try phi.data.phi.params.append(self.allocator, operand);
        }
        return try tryRemoveTrivialPhi(phi);
    }

    fn readVariableRecursive(self: *Scope, name: []const u8, block: *BasicBlock) error{OutOfMemory}!*Insn {
        var val: *Insn = undefined;

        if (!block.sealed) {
            // Incomplete CFG
            val = try self.newPhiAtStart(block);
            const outer = try self.incomplete_phis.getOrPut(self.allocator, block);
            if (!outer.found_existing) outer.value_ptr.* = .empty;
            try outer.value_ptr.put(self.allocator, name, val);
        } else if (block.predecessors.items.len == 1) {
            // Common case of 1 predecessor
            val = try self.readVariable(name, block.predecessors.items[0]);
        } else {
            // Break potential cycles with operandless phi
            val = try self.newPhiAtStart(block);
            try self.writeVariable(name, block, val);
            val = try self.addPhiOperands(name, block, val);
        }

        try self.writeVariable(name, block, val);
        return val;
    }

    pub fn readVariable(self: *Scope, name: []const u8, block: *BasicBlock) error{OutOfMemory}!*Insn {
        if (self.currentDef.getPtr(name)) |inner| {
            if (inner.get(block)) |v|
                return v
            else
                return try self.readVariableRecursive(name, block);
        } else {
            @panic("FIXME");
        }
    }

    pub fn insnCount(self: *Scope) usize {
        var count: usize = 0;
        for (self.blocks.items) |block| {
            count += block.insnCount();
        }
        return count;
    }

    fn makeInsn(self: *Scope, insn: ir.Instruction) !*Insn {
        const node = try self.arena.allocator().create(ir.InstructionListNode);
        node.* = .{ .node = .{}, .id = self.insn_id, .data = insn };
        self.insn_id += 1;
        return node;
    }

    fn pushVoidInsn(self: *Scope, insn: ir.Instruction) !void {
        return self.current_block.pushVoidInsn(try self.makeInsn(insn));
    }

    fn pushInsn(self: *Scope, insn: ir.Instruction) !*Insn {
        return self.current_block.pushInsn(try self.makeInsn(insn));
    }

    /// Fixed-point trivial-phi elimination. Braun's algorithm cascades via
    /// use-lists; we don't have those, so we re-scan every phi until no new
    /// alias is created. Each phi can be aliased at most once, so this
    /// terminates in O(phis * passes) with passes bounded by phi count.
    pub fn simplifyPhis(blocks: []const *BasicBlock) !void {
        var changed = true;
        while (changed) {
            changed = false;
            for (blocks) |block| {
                var it = block.instructionIter(.{});
                while (it.next()) |insn| {
                    if (insn.data != .phi) continue;
                    if (insn.alias != null) continue;
                    _ = try tryRemoveTrivialPhi(insn);
                    if (insn.alias != null) changed = true;
                }
            }
        }
    }

    /// One-shot: rewrite every operand pointer through resolve(), so the
    /// mid-end / interpreter / printer see a clean pointer graph with no
    /// forwarding to chase. Aliased phis are left in the insn list as dead
    /// code (nothing references them anymore) for a future sweep.
    pub fn resolveAllOperands(blocks: []const *BasicBlock) void {
        for (blocks) |block| {
            var it = block.instructionIter(.{});
            while (it.next()) |insn| {
                switch (insn.data) {
                    .call => |*x| {
                        x.recv = x.recv.resolve();
                        if (x.block) |b| x.block = b.resolve();
                        for (x.params.items) |*p| p.* = p.*.resolve();
                    },
                    .get_constant => |*x| x.cref = x.cref.resolve(),
                    .set_constant => |*x| {
                        x.cref = x.cref.resolve();
                        x.value = x.value.resolve();
                    },
                    .cond => |*x| x.condition = x.condition.resolve(),
                    .leave => |*x| x.in = x.in.resolve(),
                    .phi => |*x| {
                        for (x.params.items) |*p| p.* = p.*.resolve();
                    },
                    .tst => |*x| x.in = x.in.resolve(),
                    .define_method => |*x| {
                        x.recv = x.recv.resolve();
                        x.cref = x.cref.resolve();
                    },
                    .definesmethod => |*x| {
                        x.recv = x.recv.resolve();
                        x.cref = x.cref.resolve();
                    },
                    .define_class => |*x| {
                        x.cbase = x.cbase.resolve();
                        x.cref = x.cref.resolve();
                        x.superclass = x.superclass.resolve();
                    },
                    .define_module => |*x| {
                        x.cbase = x.cbase.resolve();
                        x.cref = x.cref.resolve();
                    },
                    .get_cbase => |*x| x.cref = x.cref.resolve(),
                    .makeblock => |*x| {
                        x.self = x.self.resolve();
                        x.cref = x.cref.resolve();
                        x.block = x.block.resolve();
                    },
                    .invokeblock => |*x| {
                        x.block = x.block.resolve();
                        for (x.params.items) |*p| p.* = p.*.resolve();
                    },
                    .getlocal => |*x| x.ep = x.ep.resolve(),
                    .setlocal => |*x| {
                        x.ep = x.ep.resolve();
                        x.value = x.value.resolve();
                    },
                    .new_hash => |*x| x.size = x.size.resolve(),
                    .aset => |*x| {
                        x.recv = x.recv.resolve();
                        x.key = x.key.resolve();
                        x.value = x.value.resolve();
                    },
                    // No instruction-typed operands.
                    .getparam, .get_ep, .jump, .loadi, .loadstr, .loadsym, .loadnil, .loadtrue, .loadfalse, .loadcref, .loadblock, .getexception => {},
                }
            }
        }
    }

    /// Finalize this scope into a CFG. Transfers arena / blocks / children
    /// into the new CFG, then calls the regular `deinit` on the now-empty
    /// scope. No special teardown logic here — `deinit` handles everything.
    pub fn cfg(self: *Scope, mem: std.mem.Allocator) !*Function {
        for (self.blocks.items) |block| {
            assert(block.sealed);
            assert(block.filled);
        }

        // Drop blocks unreachable from the entry and renumber the survivors
        // densely, so the CFG only ever points at live blocks (block.name ==
        // its index in `blocks`). The sweep also detaches each dead block from
        // its live successors, dropping the matching phi operands. Takes
        // ownership of `self.blocks`, so clear the field to avoid a double-free
        // in `deinit`.
        // `blocks` is scratch for simplifyPhis/resolveAllOperands below; the CFG
        // gets its own RPO-ordered slice. Capture the allocator in a local: this
        // defer runs at function exit, *after* self.deinit() has destroyed `self`,
        // so it must not touch `self.allocator`.
        const alloc = self.allocator;
        const blocks = try Function.sweepUnreachableBlocks(alloc, self.entry_block, self.blocks);
        self.blocks = .empty;
        defer alloc.free(blocks);

        // Clean phis *after* the sweep: dropping a dead predecessor's operand
        // can leave a phi with a single real input, which simplifyPhis then
        // folds away. Resolve operands last so nothing points at a folded phi.
        try simplifyPhis(blocks);
        resolveAllOperands(blocks);

        // Move the arena out. Replace with a fresh empty one so the
        // subsequent `deinit()` finds nothing to free.
        const arena_out = self.arena;
        self.arena = std.heap.ArenaAllocator.init(self.allocator);

        // toOwnedSlice on children leaves it an empty ArrayList, so deinit's
        // loop walks zero elements.
        const cfg_ptr = try Function.init(
            mem,
            self.name,
            arena_out,
            self.entry_block,
            try self.children.toOwnedSlice(self.allocator),
            self.envSize(),
        );

        self.deinit();
        return cfg_ptr;
    }

    pub fn pushDefineMethod(self: *Scope, recv: *Insn, name: []const u8, cref: *Insn, func: *Function, arity: u8) !*Insn {
        try self.children.append(self.allocator, func);
        return try self.pushInsn(.{ .define_method = .{
            .recv = recv,
            .name = name,
            .cref = cref,
            .func = func,
            .arity = arity,
        } });
    }

    pub fn pushDefinesMethod(self: *Scope, recv: *Insn, name: []const u8, cref: *Insn, func: *Function, arity: u8) !*Insn {
        try self.children.append(self.allocator, func);
        return try self.pushInsn(.{ .definesmethod = .{
            .recv = recv,
            .name = name,
            .cref = cref,
            .func = func,
            .arity = arity,
        } });
    }

    pub fn pushDefineClass(self: *Scope, cbase: *Insn, name: []const u8, cref: *Insn, superclass: *Insn, func: *Function) !*Insn {
        try self.children.append(self.allocator, func);
        return try self.pushInsn(.{ .define_class = .{
            .cbase = cbase,
            .name = name,
            .cref = cref,
            .superclass = superclass,
            .func = func,
        } });
    }

    pub fn pushDefineModule(self: *Scope, cbase: *Insn, name: []const u8, cref: *Insn, func: *Function) !*Insn {
        try self.children.append(self.allocator, func);
        return try self.pushInsn(.{ .define_module = .{
            .cbase = cbase,
            .name = name,
            .cref = cref,
            .func = func,
        } });
    }

    pub fn pushCall(self: *Scope, recv: *Insn, name: []const u8, params: std.ArrayList(*Insn)) !*Insn {
        return try self.pushInsn(.{ .call = .{
            .recv = recv,
            .name = name,
            .params = params,
        } });
    }

    pub fn pushMakeBlock(self: *Scope, self_op: *Insn, cref: *Insn, block: *Insn, func: *Function, arity: u8) !*Insn {
        self.has_blocks = true;
        try self.children.append(self.allocator, func);
        return try self.pushInsn(.{ .makeblock = .{
            .self = self_op,
            .cref = cref,
            .block = block,
            .func = func,
            .arity = arity,
        } });
    }

    pub fn pushInvokeBlock(self: *Scope, block: *Insn, params: std.ArrayList(*Insn)) !*Insn {
        return try self.pushInsn(.{ .invokeblock = .{
            .block = block,
            .params = params,
        } });
    }

    pub fn pushCallWithBlock(self: *Scope, recv: *Insn, name: []const u8, params: std.ArrayList(*Insn), block: *Insn) !*Insn {
        return try self.pushInsn(.{ .call = .{
            .recv = recv,
            .name = name,
            .params = params,
            .block = block,
        } });
    }

    pub fn pushPhi(self: *Scope, params: std.ArrayList(*Insn)) !*Insn {
        return try self.pushInsn(.{ .phi = .{
            .params = params,
        } });
    }

    pub fn pushGetParam(self: *Scope, index: usize) !*Insn {
        return try self.pushInsn(.{ .getparam = .{ .index = index } });
    }

    pub fn pushGetEp(self: *Scope, depth: u16) !*Insn {
        return try self.pushInsn(.{ .get_ep = .{ .depth = depth } });
    }

    pub fn pushGetLocal(self: *Scope, ep: *Insn, offset: u16) !*Insn {
        return try self.pushInsn(.{ .getlocal = .{ .ep = ep, .offset = offset } });
    }

    pub fn pushSetLocal(self: *Scope, ep: *Insn, offset: u16, value: *Insn) !void {
        _ = try self.pushInsn(.{ .setlocal = .{ .ep = ep, .offset = offset, .value = value } });
    }

    pub fn envSize(self: *Scope) u16 {
        return if (self.has_blocks or self.has_rescue) @intCast(self.locals.len) else 0;
    }

    /// This local's env-slot index, or null if it is not in this scope's table.
    pub fn localIndex(self: *Scope, name: []const u8) ?u16 {
        for (self.locals, 0..) |l, i| {
            if (std.mem.eql(u8, l, name)) return @intCast(i);
        }
        return null;
    }

    /// The env-slot index of `name` in the scope `depth` levels out, or null if
    /// the chain is too short or the name is absent there.
    pub fn localIndexAtDepth(self: *Scope, name: []const u8, depth: u16) ?u16 {
        var s: *Scope = self;
        var d: u16 = depth;
        while (d > 0) : (d -= 1) {
            s = s.parent orelse return null;
        }
        return s.localIndex(name);
    }

    pub fn hasDef(self: *Scope, name: []const u8) bool {
        return self.currentDef.getPtr(name) != null;
    }

    pub fn pushJump(self: *Scope, target: *BasicBlock) !void {
        try self.pushVoidInsn(.{ .jump = .{ .target = target } });
        try target.addPredecessor(self.allocator, self.current_block);
        self.current_block.filled = true;
    }

    pub fn pushCond(self: *Scope, cond: *Insn, truthy: *BasicBlock, falsy: *BasicBlock) !void {
        try self.pushVoidInsn(.{ .cond = .{ .condition = cond, .truthy = truthy, .falsy = falsy } });
        try truthy.addPredecessor(self.allocator, self.current_block);
        try falsy.addPredecessor(self.allocator, self.current_block);
        self.current_block.filled = true;
    }

    pub fn pushNewHash(self: *Scope, size: *Insn) !*Insn {
        return try self.pushInsn(.{ .new_hash = .{ .size = size } });
    }

    pub fn pushAset(self: *Scope, obj: *Insn, key: *Insn, value: *Insn) !void {
        _ = try self.pushInsn(.{ .aset = .{ .recv = obj, .key = key, .value = value } });
    }

    pub fn pushGetConstant(self: *Scope, cref: *Insn, name: []const u8) !*Insn {
        return try self.pushInsn(.{ .get_constant = .{ .cref = cref, .name = name } });
    }

    pub fn pushSetConstant(self: *Scope, cref: *Insn, name: []const u8, value: *Insn) !*Insn {
        return try self.pushInsn(.{ .set_constant = .{ .cref = cref, .name = name, .value = value } });
    }

    pub fn pushGetCbase(self: *Scope, cref: *Insn) !*Insn {
        return try self.pushInsn(.{ .get_cbase = .{ .cref = cref } });
    }

    pub fn pushTest(self: *Scope, in: *Insn) !*Insn {
        return try self.pushInsn(.{ .tst = .{ .in = in } });
    }

    pub fn pushLeave(self: *Scope, in: *Insn) !*Insn {
        const insn = try self.pushInsn(.{ .leave = .{ .in = in } });
        self.current_block.filled = true;
        return insn;
    }

    pub fn pushLoadi(self: *Scope, val: u64) !*Insn {
        return try self.pushInsn(.{ .loadi = .{ .val = val } });
    }

    pub fn pushLoadString(self: *Scope, val: []const u8) !*Insn {
        return try self.pushInsn(.{ .loadstr = .{
            .val = val,
        } });
    }

    pub fn pushLoadSymbol(self: *Scope, name: []const u8) !*Insn {
        return try self.pushInsn(.{ .loadsym = .{
            .name = name,
        } });
    }

    pub fn pushLoadNil(self: *Scope) !*Insn {
        return try self.pushInsn(.{ .loadnil = .{} });
    }

    pub fn pushLoadCref(self: *Scope) !*Insn {
        return try self.pushInsn(.{ .loadcref = .{} });
    }

    pub fn pushLoadBlock(self: *Scope) !*Insn {
        return try self.pushInsn(.{ .loadblock = .{} });
    }

    pub fn pushLoadTrue(self: *Scope) !*Insn {
        return try self.pushInsn(.{ .loadtrue = .{} });
    }

    pub fn pushLoadFalse(self: *Scope) !*Insn {
        return try self.pushInsn(.{ .loadfalse = .{} });
    }

    pub fn pushGetException(self: *Scope) !*Insn {
        return try self.pushInsn(.{ .getexception = .{} });
    }

    pub fn newBlock(self: *Scope) !*BasicBlock {
        defer self.block_name += 1;
        const bb = try BasicBlock.initBlock(self.allocator, self.block_name, false);
        bb.handler = self.handler;
        try self.blocks.append(self.allocator, bb);
        return bb;
    }

    pub fn setCurrentBlock(self: *Scope, block: *BasicBlock) void {
        self.current_block = block;
    }

    pub fn currentBlock(self: *Scope) *BasicBlock {
        return self.current_block;
    }

    /// Enter a loop context. Returns the frame's `break_var` name so the
    /// caller can seed it into the natural cond-false predecessor.
    pub fn pushLoopFrame(self: *Scope, next_target: *BasicBlock, break_target: *BasicBlock) ![]const u8 {
        const name = try std.fmt.allocPrint(
            self.arena.allocator(),
            "__break_{d}",
            .{self.loop_var_seq},
        );
        self.loop_var_seq += 1;
        try self.loop_stack.append(self.allocator, .{
            .next_target = next_target,
            .break_target = break_target,
            .break_var = name,
        });
        return name;
    }

    pub fn popLoopFrame(self: *Scope) void {
        _ = self.loop_stack.pop();
    }

    /// The innermost loop frame, or null outside any loop. Returns a pointer so
    /// callers can flip `value_break` on the live frame (returning a copy would
    /// silently drop the mutation).
    pub fn currentLoopFrame(self: *Scope) ?*LoopFrame {
        if (self.loop_stack.items.len == 0) return null;
        return &self.loop_stack.items[self.loop_stack.items.len - 1];
    }

    pub fn sealBlock(self: *Scope, block: *BasicBlock) !void {
        if (self.incomplete_phis.getPtr(block)) |inner| {
            var it = inner.iterator();
            while (it.next()) |entry| {
                _ = try self.addPhiOperands(entry.key_ptr.*, block, entry.value_ptr.*);
            }
            inner.deinit(self.allocator);
            _ = self.incomplete_phis.remove(block);
        }
        block.sealed = true;
    }

    fn newPhiAtStart(self: *Scope, block: *BasicBlock) !*Insn {
        const node = try self.makeInsn(.{ .phi = .{ .params = .empty } });
        block.insns.prepend(&node.node);
        return node;
    }

    pub fn init(alloc: std.mem.Allocator, id: u32, name: []const u8, parent: ?*Scope, locals: []const []const u8) !*Scope {
        const scope = try alloc.create(Scope);

        const entry_block = try BasicBlock.initBlock(alloc, 0, true);

        scope.* = Scope{
            .id = id,
            .name = name,
            .parent = parent,
            .currentDef = .empty,
            .blocks = .empty,
            .allocator = alloc,
            .entry_block = entry_block,
            .current_block = entry_block,
            .arena = std.heap.ArenaAllocator.init(alloc),
        };

        scope.locals = try scope.arena.allocator().dupe([]const u8, locals);

        // Invariant: `self.blocks` owns every block including the entry.
        // `Scope.deinit` frees each block from this list.
        try scope.blocks.append(alloc, entry_block);

        scope.block_name += 1;

        return scope;
    }

    pub fn deinit(self: *Scope) void {
        var cd_it = self.currentDef.iterator();
        while (cd_it.next()) |entry| entry.value_ptr.deinit(self.allocator);
        self.currentDef.deinit(self.allocator);

        // Braun's invariant: every block must be sealed by end of compilation,
        // which means sealBlock has drained every entry from incomplete_phis.
        // A non-empty map here is a bug in the surrounding compiler flow.
        std.debug.assert(self.incomplete_phis.count() == 0);
        self.incomplete_phis.deinit(self.allocator);

        // Every pushLoopFrame must have a matching popLoopFrame by the time
        // the scope tears down.
        std.debug.assert(self.loop_stack.items.len == 0);
        self.loop_stack.deinit(self.allocator);

        // Blocks and children are typically owned by a CFG at this point
        // (both moved out via toOwnedSlice in `cfg()`), leaving empty
        // ArrayLists here. If cfg() never ran (e.g., a pre-CFG unit test),
        // the scope still owns them and these loops free them.
        for (self.blocks.items) |block| {
            block.deinit(self.allocator);
        }
        self.blocks.deinit(self.allocator);
        self.children.deinit(self.allocator);
        self.arena.deinit();
        self.allocator.destroy(self);
    }
};

test "instructions are numbered at push time" {
    const alloc = std.testing.allocator;

    const scope = try Scope.init(alloc, 0, "test", null, &.{});
    defer scope.deinit();

    const a = try scope.pushLoadi(123);
    const b = try scope.pushLoadi(456);
    const c = try scope.pushLoadi(789);

    // Each push should assign the next sequential id.
    try std.testing.expectEqual(@as(usize, 0), a.id);
    try std.testing.expectEqual(@as(usize, 1), b.id);
    try std.testing.expectEqual(@as(usize, 2), c.id);
}
