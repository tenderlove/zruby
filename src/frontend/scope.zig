const ir = @import("ir.zig");
const Insn = ir.InstructionListNode;
const DefinedKind = ir.DefinedKind;
const std = @import("std");
const spill_captured = @import("spill_captured.zig");
const encoding = @import("../encoding.zig");
const regexp = @import("../regexp.zig");
const function = @import("function.zig");
const Function = function.Function;
const BasicBlock = @import("basic_block.zig").BasicBlock;
const RPO = @import("basic_block.zig").RPO;
const source = @import("../source.zig");
const objm = @import("../object.zig");
const Layout = objm.Layout;
const TypeSet = objm.TypeSet;
const Atom = objm.Atom;
const assert = @import("std").debug.assert;
const rbs = @import("rbs.zig");

const prism_c = @import("prism_c");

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
        /// The height of `rescue_saved` when this loop opened. A `break` or `next`
        /// leaves every `rescue` region opened above it, so it has to put back the
        /// exception those regions' normal exits would have restored.
        rescue_floor: usize,
    };

    pub const RetryTarget = struct {
        body: *BasicBlock,
        saved: *Insn,
    };

    /// An `ensure` region the node being compiled sits inside. `leave`, `break` and
    /// `next` walk out of such a region without passing its normal exit, so each one
    /// re-compiles the bodies it skips at the jump site; that is what this records.
    pub const EnsureFrame = struct {
        /// The `ensure` body itself, re-compiled once per exit that skips it.
        node: *const prism_c.pm_ensure_node_t,
        /// The handler in force outside this region. A raise from the body belongs
        /// there, not to this region's own pad, which the exit has already left.
        outer_handler: ?*BasicBlock,
        /// The height of `loop_stack` when the region opened, so a `break` or `next`
        /// can tell which regions lie between it and the loop it jumps to.
        loop_floor: usize,
    };

    insn_id: usize = 0,
    block_name: usize = 0,
    loop_var_seq: u32 = 0,
    id: u32,
    name: []const u8,
    /// This scope's Ruby locals, in the order Prism lists them
    locals: []const []const u8 = &.{},
    captured: std.StringHashMapUnmanaged(void) = .empty,
    arity: function.Arity = .{},
    /// Track locals so we can forward all to a bare super
    required_names: []const []const u8 = &.{},
    optional_names: []const []const u8 = &.{},
    rest_name: ?[]const u8 = null,
    kwrest_name: ?[]const u8 = null,
    post_names: []const []const u8 = &.{},
    kw_names: []const []const u8 = &.{},
    is_block: bool = false,
    is_method: bool = false,
    /// The atoms the entry guard on `self` asserts. See `Function.self_types`.
    self_types: TypeSet = .bottom,
    /// The return type a user method declares, checked wherever it returns.
    return_check: ?rbs.Check = null,
    lock: rbs.Lock = .none,
    self_class: ?[]const u8 = null,
    trusted: bool = false,
    sealed: bool = false,
    is_lambda: bool = false,
    /// The body of a `for` loop: a block, but one Prism doesn't count as a scope, so
    /// its local depths are one short. See `Compiler.realDepth`.
    is_for: bool = false,
    /// This scope is `def foo(...)`: its `...` args stay unreified (bound to the
    /// `%fwd_arg_*`/`%fwd_ci`/`%fwd_block` synthetic locals) so a forwarding call
    /// can pass them on without building an Array. `forward_first` is the first
    /// forwarded parameter index (`required + 1`), matching `gather_rest`'s `first`.
    is_forwarding: bool = false,
    forward_first: u16 = 0,
    /// The register-window incoming args of a `def foo(...)`, kept live so a
    /// forwarding call can pass them on. `forward_ci` is the `param_layout` value
    /// (the caller's CallInfo), used only when a call site has to reify them.
    forward_slots: []const *Insn = &.{},
    forward_ci: ?*Insn = null,

    locals_in_env: bool = false,
    // `eval` or `binding` is called here, which can refer to locals
    exposes_locals: bool = false,
    /// The innermost landing pad, while a protected region is being compiled.
    handler: ?*BasicBlock = null,
    /// The `ensure` regions enclosing the node being compiled, outermost first.
    ensure_stack: std.ArrayList(EnsureFrame) = .empty,
    parent: ?*Scope,
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,

    origins: ?*source.OriginTable = null,

    current_origin: source.OriginId = .none,
    children: std.ArrayList(*Function) = .empty,
    entry_block: *BasicBlock,
    current_block: *BasicBlock,
    blocks: std.ArrayList(*BasicBlock),
    currentDef: DefMap,
    incomplete_phis: std.AutoHashMapUnmanaged(*BasicBlock, std.StringHashMapUnmanaged(*Insn)) = .empty,
    loop_stack: std.ArrayList(LoopFrame) = .empty,
    rescue_saved: std.ArrayList(*Insn) = .empty,
    retry_stack: std.ArrayList(RetryTarget) = .empty,

    pub fn getName(self: *Scope) []const u8 {
        return self.name;
    }

    // Get the blocks in RPO form
    // TODO: we should remove callers of this eventually, I think.
    // Ideally we only calculate RPO once, but it seems like we have a few
    // places that do it.
    pub fn reversePostOrder(self: *Scope) !RPO {
        return Function.reversePostOrder(self.allocator, self.entry_block);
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
        std.debug.assert(phi.data.phi.params.items.len > 0);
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
        } else if (block.predecessors.items.len == 0) {
            if (!block.dead) unreachable;
            // Nothing runs this, so any value will do.
            val = try self.makeInsn(.{ .loadnil = .{} });
            block.insns.prepend(&val.node);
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

    pub fn readSelf(self: *Scope) !*Insn {
        return try self.readVariable("self", self.currentBlock());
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
        node.* = .{
            .node = .{},
            .id = self.insn_id,
            .data = insn,
            .origin = self.current_origin,
        };
        self.insn_id += 1;
        return node;
    }

    pub fn pushAliasMethod(self: *Scope, cref: *Insn, new_name: *Insn, old_name: *Insn) !void {
        _ = try self.pushInsn(.{ .alias = .{
            .cref = cref,
            .new_name = new_name,
            .old_name = old_name,
        } });
    }

    fn pushVoidInsn(self: *Scope, insn: ir.Instruction) !void {
        const node = try self.makeInsn(insn);
        self.current_block.pushVoidInsn(node);
    }

    fn pushInsn(self: *Scope, insn: ir.Instruction) !*Insn {
        const node = try self.makeInsn(insn);
        return self.current_block.pushInsn(node);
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
                insn.data.mapOperands({}, resolveOperand);
            }
        }
    }

    fn resolveOperand(_: void, op: *Insn) *Insn {
        return op.resolve();
    }

    /// Finalize this scope into a CFG. Transfers arena / blocks / children
    /// into the new CFG, then calls the regular `deinit` on the now-empty
    /// scope. No special teardown logic here — `deinit` handles everything.
    pub fn cfg(self: *Scope, mem: std.mem.Allocator) !*Function {
        for (self.blocks.items) |block| {
            assert(block.sealed);
            assert(block.filled or block.dead);
        }

        assert(self.incomplete_phis.count() == 0);
        assert(self.loop_stack.items.len == 0);
        assert(self.rescue_saved.items.len == 0);

        try spill_captured.run(self);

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
            self.locals,
            self.locals_in_env,
            self.arity,
            self.trusted,
            self.sealed,
        );

        cfg_ptr.origins = self.origins;
        cfg_ptr.kw_names = self.kw_names;
        cfg_ptr.self_types = self.self_types;
        cfg_ptr.lock = self.lock;
        cfg_ptr.exposes_locals = self.exposes_locals;
        cfg_ptr.is_method = self.is_method;

        self.deinit();
        return cfg_ptr;
    }

    pub fn pushDefineMethod(self: *Scope, name: []const u8, cref: *Insn, func: *Function) !*Insn {
        try self.children.append(self.allocator, func);
        return try self.pushInsn(.{ .define_method = .{
            .name = name,
            .cref = cref,
            .func = func,
        } });
    }

    pub fn pushDefinedNode(self: *Scope, on: *Insn, caller: *Insn, what: []const u8, kind: DefinedKind) !*Insn {
        return try self.pushInsn(.{ .defined = .{ .on = on, .caller = caller, .what = what, .kind = kind } });
    }

    pub fn pushDefinesMethod(self: *Scope, recv: *Insn, name: []const u8, cref: *Insn, func: *Function) !*Insn {
        try self.children.append(self.allocator, func);
        return try self.pushInsn(.{ .definesmethod = .{
            .recv = recv,
            .name = name,
            .cref = cref,
            .func = func,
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

    pub fn pushDefineSingletonClass(self: *Scope, recv: *Insn, cref: *Insn, func: *Function) !*Insn {
        try self.children.append(self.allocator, func);
        return try self.pushInsn(.{ .define_sclass = .{
            .recv = recv,
            .cref = cref,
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

    pub fn pushCall(self: *Scope, recv: *Insn, name: []const u8, args: []const *Insn) !*Insn {
        return try self.pushCallWithBlock(recv, name, args, null, .{});
    }

    pub fn pushMakeBlock(self: *Scope, self_op: *Insn, cref: *Insn, ep: *Insn, func: *Function) !*Insn {
        try self.children.append(self.allocator, func);
        return try self.pushInsn(.{ .makeblock = .{
            .self = self_op,
            .cref = cref,
            .ep = ep,
            .func = func,
        } });
    }

    pub fn pushEscapeEnv(self: *Scope, cur: *Insn) !*Insn {
        return try self.pushInsn(.{ .escape_env = .{ .cur = cur } });
    }

    pub fn pushEscapeBlock(self: *Scope, block: *Insn) !*Insn {
        return try self.pushInsn(.{ .escape_block = .{ .block = block } });
    }

    pub fn pushCheckBlock(self: *Scope, block: *Insn) !*Insn {
        return try self.pushInsn(.{ .checkblock = .{ .block = block } });
    }

    pub fn pushBlockSelf(self: *Scope, block: *Insn) !*Insn {
        return try self.pushInsn(.{ .blockself = .{ .block = block } });
    }

    pub fn pushInstanceVariableRead(self: *Scope, recv: *Insn, name: []const u8) !*Insn {
        return try self.pushInsn(.{ .getiv = .{ .recv = recv, .name = name } });
    }

    pub fn pushInstanceVariableWrite(self: *Scope, recv: *Insn, name: []const u8, value: *Insn) !*Insn {
        return try self.pushInsn(.{ .setiv = .{ .recv = recv, .name = name, .value = value } });
    }

    pub fn pushIntern(self: *Scope, recv: *Insn) !*Insn {
        return try self.pushInsn(.{ .intern = .{ .recv = recv } });
    }

    pub fn pushInvokeBlock(self: *Scope, block: *Insn, self_op: *Insn, args: []const *Insn, pair: bool) !*Insn {
        return try self.pushInsn(.{ .invokeblock = .{
            .block = block,
            .self = self_op,
            .params = try self.arena.allocator().dupe(*Insn, args),
            .pair = pair,
        } });
    }

    pub fn pushInvokeBuiltin(self: *Scope, index: u16, name: []const u8, args: []const *Insn) !*Insn {
        return try self.pushInsn(.{ .invokebuiltin = .{
            .index = index,
            .name = name,
            .params = try self.arena.allocator().dupe(*Insn, args),
        } });
    }

    pub fn pushSaturatingAdd(self: *Scope, src: *Insn, imm: i16) !*Insn {
        return try self.pushInsn(.{ .saturating_add = .{ .src = src, .imm = imm } });
    }

    pub fn pushCallWithBlock(self: *Scope, recv: *Insn, name: []const u8, args: []const *Insn, block: ?*Insn, flags: ir.CallFlags) !*Insn {
        return try self.pushInsn(.{ .call = .{
            .recv = recv,
            .name = name,
            .params = try self.arena.allocator().dupe(*Insn, args),
            .block = block,
            .flags = flags,
        } });
    }

    pub fn pushPhi(self: *Scope, params: std.ArrayList(*Insn)) !*Insn {
        // Phi keeps its ArrayList: Braun appends operands during sealing, and the
        // explicit-phi builders hand over a list they own.
        return try self.pushInsn(.{ .phi = .{ .params = params } });
    }

    pub fn pushGetParam(self: *Scope, index: usize) !*Insn {
        return try self.pushInsn(.{ .getparam = .{ .index = index } });
    }

    pub fn pushParamLayout(self: *Scope) !*Insn {
        return try self.pushInsn(.{ .param_layout = .{} });
    }

    pub fn pushParamGiven(self: *Scope, raw: *Insn) !*Insn {
        return try self.pushInsn(.{ .param_given = .{ .raw = raw } });
    }

    pub fn pushGatherRest(self: *Scope, layout: *Insn, first: u16, slots: []const *Insn) !*Insn {
        return try self.pushInsn(.{ .gather_rest = .{
            .layout = layout,
            .first = first,
            .slots = try self.arena.allocator().dupe(*Insn, slots),
        } });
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
        return if (self.locals_in_env) @intCast(self.locals.len) else 0;
    }

    /// Add an instruction to a finished block, ahead of its terminator.
    pub fn insertBeforeTerminator(self: *Scope, block: *BasicBlock, insn: ir.Instruction) !*Insn {
        const val = try self.makeInsn(insn);
        block.insns.insertBefore(&block.finishInsn().?.node, &val.node);
        return val;
    }

    // For hidden flip flop locals
    pub fn seedHiddenLocalFalse(self: *Scope, name: []const u8) !void {
        const val = try self.makeInsn(.{ .loadfalse = .{} });
        const eb = self.entry_block;
        if (eb.isTerminated()) {
            eb.insns.insertBefore(&eb.finishInsn().?.node, &val.node);
        } else {
            eb.insns.append(&val.node);
        }
        try self.writeVariable(name, eb, val);
    }

    pub fn reserveHiddenLocal(self: *Scope) ![]const u8 {
        const name = try std.fmt.allocPrint(self.arena.allocator(), "%ff{d}", .{self.locals.len});
        const grown = try self.arena.allocator().alloc([]const u8, self.locals.len + 1);
        @memcpy(grown[0..self.locals.len], self.locals);
        grown[self.locals.len] = name;
        self.locals = grown;
        self.locals_in_env = true;
        return name;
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

    /// A nested scope reaching `name` at `depth` means the scope `depth` levels out
    /// owns a captured local — mark it there so its owner keeps it env-resident.
    pub fn markCapturedAtDepth(self: *Scope, name: []const u8, depth: u16) !void {
        var s: *Scope = self;
        var d: u16 = depth;
        while (d > 0) : (d -= 1) s = s.parent orelse return;
        try s.captured.put(s.allocator, name, {});
    }

    pub fn isCaptured(self: *Scope, name: []const u8) bool {
        return self.captured.contains(name);
    }

    pub fn hasDef(self: *Scope, name: []const u8) bool {
        return self.currentDef.getPtr(name) != null;
    }

    pub fn pushJump(self: *Scope, target: *BasicBlock) !void {
        // A sealed block's predecessors are final; its phis and `dead` were decided on them.
        assert(!target.sealed);
        try self.pushVoidInsn(.{ .jump = .{ .target = target } });
        try target.addPredecessor(self.allocator, self.current_block);
        self.current_block.filled = true;
    }

    pub fn pushCond(self: *Scope, cond: *Insn, truthy: *BasicBlock, falsy: *BasicBlock) !void {
        assert(!truthy.sealed and !falsy.sealed);
        try self.pushVoidInsn(.{ .cond = .{ .condition = cond, .truthy = truthy, .falsy = falsy } });
        try truthy.addPredecessor(self.allocator, self.current_block);
        try falsy.addPredecessor(self.allocator, self.current_block);
        self.current_block.filled = true;
    }

    pub fn pushNewHash(self: *Scope, size: *Insn) !*Insn {
        return try self.pushInsn(.{ .new_hash = .{ .size = size } });
    }

    pub fn pushNewRange(self: *Scope, begin: *Insn, end: *Insn, exclude: bool) !*Insn {
        return try self.pushInsn(.{ .newrange = .{ .begin = begin, .end = end, .exclude = exclude } });
    }

    pub fn pushNewArray(self: *Scope, size: *Insn) !*Insn {
        return try self.pushInsn(.{ .new_array = .{ .size = size } });
    }

    pub fn pushAset(self: *Scope, obj: *Insn, key: *Insn, value: *Insn) !void {
        _ = try self.pushInsn(.{ .aset = .{ .recv = obj, .key = key, .value = value } });
    }

    pub fn pushAget(self: *Scope, obj: *Insn, key: *Insn) !*Insn {
        return try self.pushInsn(.{ .aget = .{ .recv = obj, .key = key } });
    }

    pub fn pushHset(self: *Scope, obj: *Insn, key: *Insn, value: *Insn) !void {
        _ = try self.pushInsn(.{ .hset = .{ .recv = obj, .key = key, .value = value } });
    }

    pub fn pushHget(self: *Scope, obj: *Insn, key: *Insn) !*Insn {
        return try self.pushInsn(.{ .hget = .{ .recv = obj, .key = key } });
    }

    pub fn pushCset(self: *Scope, obj: *Insn, key: *Insn, value: *Insn) !void {
        _ = try self.pushInsn(.{ .cset = .{ .recv = obj, .key = key, .value = value } });
    }

    pub fn pushCget(self: *Scope, obj: *Insn, key: *Insn) !*Insn {
        return try self.pushInsn(.{ .cget = .{ .recv = obj, .key = key } });
    }

    pub fn pushGetConstant(self: *Scope, cref: *Insn, name: []const u8) !*Insn {
        return try self.pushInsn(.{ .get_constant = .{ .owner = cref, .name = name } });
    }

    pub fn pushSetConstant(self: *Scope, owner: *Insn, name: []const u8, value: *Insn) !*Insn {
        return try self.pushInsn(.{ .set_constant = .{ .owner = owner, .name = name, .value = value } });
    }

    pub fn pushSetGlobalVariable(self: *Scope, name: []const u8, value: *Insn) !void {
        _ = try self.pushInsn(.{ .set_global = .{ .name = name, .value = value } });
    }

    pub fn pushGetGlobalVariable(self: *Scope, name: []const u8) !*Insn {
        return try self.pushInsn(.{ .get_global = .{ .name = name } });
    }

    pub fn pushGetCbase(self: *Scope, cref: *Insn) !*Insn {
        return try self.pushInsn(.{ .get_cbase = .{ .cref = cref } });
    }

    pub fn pushTest(self: *Scope, in: *Insn) !*Insn {
        return try self.pushInsn(.{ .tst = .{ .in = in } });
    }

    pub fn pushGuardType(self: *Scope, in: *Insn, types: TypeSet) !*Insn {
        return try self.pushInsn(.{ .guardtype = .{ .in = in, .types = types } });
    }


    pub fn pushCheckDecl(self: *Scope, in: *Insn, types: TypeSet, class: ?*Insn) !*Insn {
        return try self.pushInsn(.{ .checkdecl = .{ .in = in, .types = types, .class = class } });
    }

    pub fn pushCheckType(self: *Scope, in: *Insn, types: TypeSet) !*Insn {
        return try self.pushInsn(.{ .checktype = .{ .in = in, .types = types } });
    }

    pub fn pushCheckCmp(self: *Scope, in: *Insn, lhs: *Insn, rhs: *Insn) !*Insn {
        return try self.pushInsn(.{ .checkcmp = .{ .in = in, .lhs = lhs, .rhs = rhs } });
    }

    pub fn pushFixSign(self: *Scope, in: *Insn) !*Insn {
        return try self.pushInsn(.{ .fixsign = .{ .in = in } });
    }

    /// `pushIsType` for a caller that already has the whole set — a reader
    /// rebuilding an `istype` gets one, since that is what the instruction stores.
    pub fn pushIsTypeSet(self: *Scope, in: *Insn, types: TypeSet) !*Insn {
        return try self.pushInsn(.{ .istype = .{ .in = in, .types = types } });
    }

    pub fn pushNot(self: *Scope, in: *Insn) !*Insn {
        return try self.pushInsn(.{ .not = .{ .in = in } });
    }

    pub fn pushGte(self: *Scope, lhs: *Insn, rhs: *Insn) !*Insn {
        return try self.pushInsn(.{ .gte = .{ .lhs = lhs, .rhs = rhs } });
    }

    pub fn pushGt(self: *Scope, lhs: *Insn, rhs: *Insn) !*Insn {
        return try self.pushInsn(.{ .gt = .{ .lhs = lhs, .rhs = rhs } });
    }

    pub fn pushLte(self: *Scope, lhs: *Insn, rhs: *Insn) !*Insn {
        return try self.pushInsn(.{ .lte = .{ .lhs = lhs, .rhs = rhs } });
    }

    pub fn pushLt(self: *Scope, lhs: *Insn, rhs: *Insn) !*Insn {
        return try self.pushInsn(.{ .lt = .{ .lhs = lhs, .rhs = rhs } });
    }

    /// `add`, `sub`, `mul` or `div`.
    pub fn pushArith(self: *Scope, comptime op: ir.InstructionName, lhs: *Insn, rhs: *Insn) !*Insn {
        return try self.pushInsn(@unionInit(ir.Instruction, @tagName(op), .{ .lhs = lhs, .rhs = rhs }));
    }

    pub fn pushIsType(self: *Scope, in: *Insn, atom: Atom) !*Insn {
        return try self.pushInsn(.{ .istype = .{ .in = in, .types = .initOne(atom) } });
    }

    pub fn pushLeave(self: *Scope, in: *Insn) !*Insn {
        const insn = try self.pushInsn(.{ .leave = .{ .in = in } });
        self.current_block.filled = true;
        return insn;
    }

    pub fn pushThrow(self: *Scope, in: *Insn, kind: ir.ThrowKind) !*Insn {
        const insn = try self.pushInsn(.{ .throw = .{ .in = in, .kind = kind } });
        self.current_block.filled = true;
        return insn;
    }

    pub fn pushLoadi(self: *Scope, val: u64) !*Insn {
        return try self.pushInsn(.{ .loadi = .{ .val = val } });
    }

    pub fn pushLoadFloat(self: *Scope, val: f64) !*Insn {
        return try self.pushInsn(.{ .loadfloat = .{ .val = val } });
    }

    pub fn pushAnyToString(self: *Scope, recv: *Insn, str: *Insn) !*Insn {
        return try self.pushInsn(.{ .anytostring = .{ .recv = recv, .str = str } });
    }

    pub fn pushConcatString(self: *Scope, lhs: *Insn, rhs: *Insn) !*Insn {
        return try self.pushInsn(.{ .concatstring = .{ .lhs = lhs, .rhs = rhs } });
    }

    pub fn pushEql(self: *Scope, lhs: *Insn, rhs: *Insn) !*Insn {
        return try self.pushInsn(.{ .eql = .{ .lhs = lhs, .rhs = rhs } });
    }

    pub fn pushAlen(self: *Scope, ary: *Insn) !*Insn {
        return try self.pushInsn(.{ .alen = .{ .ary = ary } });
    }

    pub fn pushLoadBignum(self: *Scope, digits: []const u64, negative: bool) !*Insn {
        return try self.pushInsn(.{ .loadbig = .{
            .digits = try self.arena.allocator().dupe(u64, digits),
            .negative = negative,
        } });
    }

    pub fn pushLoadString(self: *Scope, val: []const u8, enc: encoding.Index) !*Insn {
        return try self.pushInsn(.{ .loadstr = .{
            .val = try self.arena.allocator().dupe(u8, val),
            .enc = enc,
        } });
    }

    pub fn pushDup(self: *Scope, val: *Insn, layout: Layout) !*Insn {
        return try self.pushInsn(.{ .dup = .{ .in = val, .layout = layout } });
    }

    pub fn pushLoadEncoding(self: *Scope, enc: encoding.Index) !*Insn {
        return try self.pushInsn(.{ .loadencoding = .{ .enc = enc } });
    }

    pub fn pushLoadRegexp(self: *Scope, val: []const u8, enc: encoding.Index, options: regexp.Options) !*Insn {
        return try self.pushInsn(.{ .loadregexp = .{
            .val = try self.arena.allocator().dupe(u8, val),
            .enc = enc,
            .options = options,
        } });
    }

    pub fn pushGetBackref(self: *Scope, which: regexp.Backref) !*Insn {
        return try self.pushInsn(.{ .getbackref = .{ .which = which } });
    }

    pub fn pushToRegexp(self: *Scope, val: *Insn, options: regexp.Options) !*Insn {
        return try self.pushInsn(.{ .toregexp = .{ .val = val, .options = options } });
    }

    pub fn pushLoadSymbol(self: *Scope, name: []const u8) !*Insn {
        return try self.pushInsn(.{ .loadsym = .{
            .name = try self.arena.allocator().dupe(u8, name),
        } });
    }

    pub fn pushLoadNil(self: *Scope) !*Insn {
        return try self.pushInsn(.{ .loadnil = .{} });
    }

    pub fn pushLoadCref(self: *Scope) !*Insn {
        return try self.pushInsn(.{ .loadcref = .{} });
    }

    pub fn pushLoadFrozenCore(self: *Scope) !*Insn {
        return try self.pushInsn(.{ .loadfrozencore = .{} });
    }

    pub fn pushLoadRootCbase(self: *Scope) !*Insn {
        return try self.pushInsn(.{ .loadrootcbase = .{} });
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

    pub fn pushSetException(self: *Scope, in: *Insn) !void {
        _ = try self.pushInsn(.{ .setexception = .{ .in = in } });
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
            .rescue_floor = self.rescue_saved.items.len,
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

    /// How many `ensure` regions enclose the node being compiled.
    pub fn ensureDepth(self: *Scope) usize {
        return self.ensure_stack.items.len;
    }

    /// The height of `loop_stack` when the innermost enclosing `ensure` opened, or
    /// 0 outside any. A loop that opened at or below this is outside that region.
    pub fn ensureLoopFloor(self: *Scope) usize {
        const items = self.ensure_stack.items;
        if (items.len == 0) return 0;
        return items[items.len - 1].loop_floor;
    }

    pub fn sealBlock(self: *Scope, block: *BasicBlock) !void {
        block.dead = !block.entry and !block.landing_pad and for (block.predecessors.items) |p| {
            if (!p.dead) break false;
        } else true;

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

        // On the success path sealBlock has drained these, and `cfg()` asserts
        // as much. On an error path they may still hold entries, so drain the
        // owned inner maps rather than assuming they are empty.
        var ip_it = self.incomplete_phis.iterator();
        while (ip_it.next()) |entry| entry.value_ptr.deinit(self.allocator);
        self.incomplete_phis.deinit(self.allocator);

        self.loop_stack.deinit(self.allocator);
        self.ensure_stack.deinit(self.allocator);
        self.rescue_saved.deinit(self.allocator);
        self.retry_stack.deinit(self.allocator);
        self.captured.deinit(self.allocator);

        // Blocks and children are typically owned by a CFG at this point
        // (both moved out via toOwnedSlice in `cfg()`), leaving empty
        // ArrayLists here. If cfg() never ran (a pre-CFG unit test, or a compile
        // error) the scope still owns them: any child Functions already built
        // into `children` are standalone trees, so free them too.
        for (self.children.items) |child| child.deinit();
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
    try std.testing.expectEqual(0, a.id);
    try std.testing.expectEqual(1, b.id);
    try std.testing.expectEqual(2, c.id);
}
