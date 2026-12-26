const std = @import("std");
const verify = @import("verify.zig");
const ir = @import("ir.zig");
const Insn = ir.InstructionListNode;
const prism = @import("prism.zig");
const Compiler = @import("compiler.zig").Compiler;
const Scope = @import("scope.zig").Scope;
const BasicBlock = @import("basic_block.zig").BasicBlock;
const RPO = @import("basic_block.zig").RPO;
const Numbered = @import("basic_block.zig").Numbered;
const memory_ssa = @import("memory_ssa.zig");
const source = @import("../source.zig");
const heap_ssa = @import("heap_ssa.zig");
const type_lattice = @import("type_lattice.zig");
const TypeSet = type_lattice.TypeSet;
const MethodSite = @import("../coverage.zig").MethodSite;
const dominators = @import("dominators.zig");
const primitive = @import("../primitive.zig");
const Value = @import("../value.zig").Value;
const PassLog = @import("../printers/iongraph.zig").PassLog;
const BitMap = std.DynamicBitSetUnmanaged;

pub const Interval = struct {
    instruction_id: ir.InstructionId,
    ranges: std.ArrayList(Range),
    uses: std.ArrayList(UsePos) = .empty,
    current: usize = 0, // range cursor
    state: State = .unhandled,
    assigned: ?usize = null, // preg
    spill_slot: ?u64 = null,
    hint: ?usize = null,
    must_spill: bool = false,
    /// A call site threaded through the scan as a zero-width marker rather than a
    /// value: it holds no register and never enters `active`, it only exists so the
    /// linear scan can snapshot the live set at its position (the call's save set).
    /// See `linearScan`. `instruction_id` doubles as its position.
    is_call: bool = false,

    pub const Range = struct {
        from: u64,
        to: u64,
    };

    pub const State = enum {
        unhandled,
        active,
        inactive,
        handled,
    };

    /// Paper §2.3: "The use positions of an interval refer to those instructions
    /// where the virtual register of this interval is read or written." Figure 5
    /// needs them to decide which interval to split and spill.
    pub const UsePos = struct {
        pos: ir.InstructionId,
        /// §2.3: each use position flags whether it "requires a register" or may
        /// read straight from memory. Uniformly true until ZRuby's instructions
        /// distinguish the two.
        requires_reg: bool = true,
    };

    pub fn start(self: *const Interval) u64 {
        // A call marker carries no ranges; its position is its id.
        if (self.is_call) return self.instruction_id;
        std.debug.assert(self.ranges.items.len > 0);
        return self.ranges.items[0].from;
    }

    pub fn setSpillSlot(self: *Interval, slot: u64) void {
        std.debug.assert(self.spill_slot == null);
        self.assigned = null;
        self.spill_slot = slot;
        self.state = .handled;
    }

    pub fn endsBefore(self: *const Interval, position: u64) bool {
        return self.ranges.items[self.ranges.items.len - 1].to <= position;
    }

    pub fn covers(self: *const Interval, position: u64) bool {
        for (self.ranges.items) |r| {
            if (position < r.from) return false;
            if (position < r.to) return true;
        }
        return false;
    }

    // First position where both intervals are live, or null if they never overlap
    pub fn nextIntersection(self: *const Interval, other: *const Interval) ?u64 {
        var i: usize = 0;
        var j: usize = 0;

        while (i < self.ranges.items.len and j < other.ranges.items.len) {
            const a = self.ranges.items[i];
            const b = other.ranges.items[j];
            const lo = @max(a.from, b.from);
            if (lo < @min(a.to, b.to)) return lo;
            if (a.to < b.to) i += 1 else j += 1;
        }
        return null;
    }

    /// Paper Figure 5: "next use of it after start of current". `maxInt` when
    /// there is none — an interval that is never used again is the best possible
    /// spill victim, and `maxInt` makes it win the "highest nextUsePos" pick.
    ///
    /// `>=`, not `>`: a use sitting exactly on `position` is needed at the very
    /// instruction being allocated, so it must read as "used immediately" rather
    /// than being skipped in favour of some later use.
    pub fn nextUseAfter(self: *const Interval, position: u64) u64 {
        for (self.uses.items) |u| {
            if (u.pos >= position) return u.pos;
        }
        return std.math.maxInt(u64);
    }

    /// Paper Figure 5: "first usage of current". Null when the interval is never
    /// read or written, which only happens for a value the allocator was handed
    /// but nothing consumes.
    pub fn firstUse(self: *const Interval) ?u64 {
        if (self.uses.items.len == 0) return null;
        return self.uses.items[0].pos;
    }

    pub fn addUse(self: *Interval, mem: std.mem.Allocator, pos: UsePos) !void {
        try self.uses.append(mem, pos);
    }

    pub fn addRange(self: *Interval, mem: std.mem.Allocator, from: ir.InstructionId, to: ir.InstructionId) !void {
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
        self.uses.deinit(mem);
    }

    pub fn empty(instruction_id: ir.InstructionId) Interval {
        return .{ .instruction_id = instruction_id, .ranges = .empty };
    }
};

/// The shape of a function's parameters, built once at compile time from the parse
/// tree and carried on the `Function`. Rest, post, keyword and block counts join it
/// as the calling convention grows. The backend reads it to place and bind
/// arguments — never re-deriving it from the IR.
pub const Lock = @import("rbs.zig").Lock;

pub const LeafKind = enum(u4) {
    none,
    /// Immediate `Value` (nil, true, false, fixnum, flonum), stored in `leaf_val`.
    imm,
    /// `consts[0]` of the `RISeq` (frozen string, heap float).
    const0,
    /// `Value.fromSymbolId(symbols[0])` of the `RISeq`.
    sym0,
    /// `self` (`regs[0]`).
    self_,
    /// Required leading positional parameter `regs[param]` (`1..7`).
    param,
};

pub const Leaf = bitpack struct(u8) {
    kind: LeafKind = .none,
    param: u4 = 0,
};

pub const Arity = extern struct {
    kw_req_mask: u64 = 0,
    required: u16 = 0,
    post: u16 = 0,
    optional: u16 = 0,
    kw_required: u16 = 0,
    kw_optional: u16 = 0,
    has_rest: bool = false,
    implicit_rest: bool = false,
    forwards: bool = false,
    lambda: bool = false,
    kw_rest: bool = false,
    no_keywords: bool = false,
    has_block: bool = false,
    packs: bool = false,
    no_block: bool = false,

    /// Every declared keyword, required and optional.
    pub fn keywords(self: Arity) u16 {
        return self.kw_required + self.kw_optional;
    }

    /// Whether the `j`'th name in this method's sorted `kw_names` is one the callee
    /// demands. With no optional keyword every declared name is required and the mask
    /// is not consulted at all, which is what keeps its width from capping a
    /// required-only method's keyword count.
    pub fn kwRequiredAt(self: Arity, j: usize) bool {
        if (self.kw_optional == 0) return true;
        return j < 64 and self.kw_req_mask & (@as(u64, 1) << @intCast(j)) != 0;
    }

    /// Widest incoming argument count with the receiver — every parameter slot the
    /// prologue can read, which is what bounds the argument-register window.
    pub fn argc(self: Arity) u16 {
        return self.required + self.optional + self.post + self.keywords() + @intFromBool(self.kw_rest) + 1;
    }

    /// Fewest positional arguments the callee accepts, receiver excluded. Keywords
    /// are counted by name instead: once one may be absent, a total that folded them
    /// in could no longer say which side was short.
    pub fn minPositional(self: Arity) u16 {
        return self.required + self.post;
    }

    pub fn takesPairApart(self: Arity) bool {
        return self.minPositional() > 1 or self.implicit_rest;
    }

    /// Most positional arguments the callee accepts, or null for a `*rest` method,
    /// which has no upper bound.
    pub fn maxPositional(self: Arity) ?u16 {
        return if (self.has_rest) null else self.minPositional() + self.optional;
    }

    /// Whether a call passing `given` positional arguments can bind. Every dispatch
    /// path funnels its check through here so they cannot drift apart.
    pub fn acceptsPositional(self: Arity, given: usize) bool {
        if (given < self.minPositional()) return false;
        return if (self.maxPositional()) |max| given <= max else true;
    }

    /// The dispatch arity in CRuby's signed convention, stored in `RMethodDef.arity`:
    /// the count the callee demands, negated as `-(n + 1)` when the real count is a
    /// range. Every keyword folds into one, the way a keyword hash counts once —
    /// `def f(a:, b:)` is 1 — and keywords that are all optional make the count a
    /// range, while one required keyword pins it.
    pub fn dispatchArity(self: Arity) i8 {
        const demanded: i8 = @intCast(self.minPositional() + @as(u16, if (self.kw_required > 0) 1 else 0));
        const ranged = self.has_rest or self.optional > 0 or
            ((self.keywords() > 0 or self.kw_rest) and self.kw_required == 0);
        return if (ranged) -(demanded + 1) else demanded;
    }
};

pub const no_backref = std.math.maxInt(u16);

pub const Function = struct {
    mem: std.mem.Allocator,
    arena: std.heap.ArenaAllocator, // Owns insns
    name: []const u8,
    head: *BasicBlock,
    blocks: []const *BasicBlock, // in RPO order
    /// One past the largest block `name`, which sizes `reversePostOrder`'s bitset.
    /// `simplify` renumbers to `blocks.len`; `splice` names new blocks from here.
    block_names: u64 = 0,
    children: []const *Function,
    spliced: []const *Function = &.{},
    insn_count: u64,
    /// This function's locals in declaration order, borrowed from the scope arena
    /// this function owns. Declaration order is env-slot order.
    locals: []const []const u8 = &.{},
    /// Whether those locals live in the frame's env. See `Scope.locals_in_env`.
    locals_in_env: bool = false,
    locals_escape: bool = false,
    /// Where `$~` lives: a slot `backref_depth` envs out, or `no_backref`.
    backref_slot: u16 = no_backref,
    backref_depth: u8 = 0,
    is_method: bool = false,
    qualify_owner: bool = false,
    block_level: u8 = 0,
    /// See `Scope.outer_vars`.
    outer_vars: []const []const u8 = &.{},
    /// See `Scope.outer_writes`.
    outer_writes: []const []const u8 = &.{},
    /// Locals that may be reassigned. See `Scope.VarInfo.writes`.
    reassigned: []const []const u8 = &.{},
    arity: Arity = .{},
    trusted: bool = false,
    sealed: bool = false,
    lock: Lock = .none,
    /// What the entry guard on `self` says, kept for the ISeq: guards are dropped
    /// before lowering.
    self_types: TypeSet = .bottom,
    /// See `RISeq.method_site`.
    method_site: ?*const MethodSite = null,
    /// What `self` is known to be: the type of a call's absent receiver.
    self_guard: TypeSet = .top,
    /// This method's declared keyword-parameter names, sorted by name. Borrowed from
    /// the scope arena this function owns, so they outlive compilation into an ISeq,
    /// where `encode` interns them into the `RISeq`'s keyword-name pool.
    kw_names: []const []const u8 = &.{},

    origins: ?*source.OriginTable = null,
    owns_origins: bool = false,

    pooled_names: []const []const u8 = &.{},
    /// Literal symbol names seen in `&:sym` or `:sym.to_proc` across this compile unit,
    /// attached to the root `Function` so load time can prebuild their fast blocks.
    sym_procs: []const []const u8 = &.{},

    /// The graph after each pass, when the compile asked for it.
    pass_log: ?*PassLog = null,

    pub fn build(mem: std.mem.Allocator, scope: *Scope) !*Function {
        return try scope.cfg(mem);
    }

    pub const LeafBody = struct { leaf: Leaf = .{}, val: Value = Value.absent };

    /// Detects a simplified single-block side-effect-free body that only returns
    /// a constant, `self`, or a leading required positional parameter.
    pub fn leafBody(self: *const Function) LeafBody {
        const none: LeafBody = .{};
        if (self.blocks.len != 1) return none;
        const a = self.arity;
        if (a.keywords() != 0 or a.kw_rest or a.forwards) return none;
        if (a.minPositional() >= std.math.maxInt(u8)) return none;
        if (a.maxPositional()) |m| if (m >= std.math.maxInt(u8)) return none;
        const bb = self.blocks[0];
        if (bb.handler != null) return none;
        var it = bb.instructionIter(.{ .direction = .forward });
        var first: ?*Insn = null;
        var ret: ?*Insn = null;
        while (it.next()) |insn| {
            switch (insn.data) {
                .guardtype => continue,
                .leave => |l| {
                    if (ret != null) return none;
                    ret = l.in;
                },
                else => {
                    if (first != null or ret != null) return none;
                    first = insn;
                },
            }
        }
        const val_insn = first orelse return none;
        var ret_val = ret orelse return none;
        while (ret_val.data == .guardtype) ret_val = ret_val.data.guardtype.in;
        if (ret_val != val_insn) return none;
        return switch (val_insn.data) {
            .loadnil => .{ .leaf = .{ .kind = .imm }, .val = .qnil },
            .loadtrue => .{ .leaf = .{ .kind = .imm }, .val = .qtrue },
            .loadfalse => .{ .leaf = .{ .kind = .imm }, .val = .qfalse },
            .loadi => |x| if (Value.fromIntChecked(@bitCast(x.val))) |v|
                .{ .leaf = .{ .kind = .imm }, .val = v }
            else
                none,
            .loadfloat => |x| if (Value.flonumFromDouble(x.val)) |v|
                .{ .leaf = .{ .kind = .imm }, .val = v }
            else
                .{ .leaf = .{ .kind = .const0 }, .val = .absent },
            .loadstr => .{ .leaf = .{ .kind = .const0 }, .val = .absent },
            .loadsym => .{ .leaf = .{ .kind = .sym0 }, .val = .absent },
            .loadself => .{ .leaf = .{ .kind = .self_ }, .val = .absent },
            .getparam => |x| if (x.index >= 1 and x.index <= a.required and x.index < 8)
                .{ .leaf = .{ .kind = .param, .param = @intCast(x.index) }, .val = .absent }
            else
                none,
            else => none,
        };
    }

    // Sweep unreachable blocks and remove any phi parameters.
    //
    // It's possible we can remove a block from the CFG and another block
    // has input phi values from the removed block.  The specific case is
    // a "rescue" handler where we completely remove the blocks in the begin
    // case.  For example:
    //
    // ```
    // begin
    //   1
    // rescue
    //   y = 123
    // end
    // y
    // ```
    //
    // We'll eliminate the block with "1" in it, but the final block has a phi
    // parameter from the "rescue" block.  But since we eliminated all blocks
    // in the "begin", nothing can possibly raise, so we should just remove
    // the "rescue" block too and unlink its output vars from any inputs.
    fn sweepUnreachable(mem: std.mem.Allocator, rpo_blocks: []const *BasicBlock, removed: BitMap) !bool {
        var reachable = try BitMap.initEmpty(mem, rpo_blocks.len);
        defer reachable.deinit(mem);

        // Follows handler edges, so a pad counts as reachable while any block it
        // protects survives.
        var iter = try rpo_blocks[0].depthFirstIterator(mem, rpo_blocks.len);
        defer iter.deinit(mem);
        while (try iter.next(mem)) |bb| reachable.set(bb.name);

        // A `removed` block was unlinked by the rewrite that removed it, and is
        // empty if that was a merge, so leave its edges alone.
        for (rpo_blocks) |b| {
            if (reachable.isSet(b.name) or removed.isSet(b.name)) continue;
            for (b.successors()) |maybe| {
                const succ = maybe orelse continue;
                if (!reachable.isSet(succ.name)) continue;
                const idx = succ.predIndexOf(b);
                var phis = succ.phiIter();
                while (phis.next()) |phi| {
                    _ = phi.data.phi.params.orderedRemove(idx);
                }
                _ = succ.predecessors.orderedRemove(idx);
            }
        }

        var survivors: std.ArrayList(*BasicBlock) = .empty;
        defer survivors.deinit(mem);

        var freed = false;
        for (rpo_blocks) |b| {
            std.debug.assert(!removed.isSet(b.name) or !reachable.isSet(b.name));
            if (reachable.isSet(b.name)) {
                try survivors.append(mem, b);
            } else {
                b.deinit(mem);
                freed = true;
            }
        }

        // Losing an operand can leave a phi with one input, which the rewrites
        // above are not written for: rewrite 3 would move it into a predecessor
        // whose own predecessors it no longer matches.
        if (freed) {
            try Scope.simplifyPhis(survivors.items);
            Scope.resolveAllOperands(survivors.items);
        }
        return freed;
    }

    /// Whether an empty block (a bare jump) can be threaded out by pointing its
    /// predecessors straight at its target. Two cases where it cannot:
    ///
    /// - No predecessors. Nothing points at it, so there is nothing to rethread,
    ///   and the splice would drop the target's predecessor entry while leaving
    ///   the phi operand that rode that edge. `sweepUnreachable` removes both.
    ///
    /// - A predecessor already reaches the target directly, and the target has a
    ///   phi. Threading would make that block arrive on two edges, so the phi
    ///   would need two different values from one predecessor — a select, which
    ///   this IR does not have. Worse, the cond would then have identical targets
    ///   and rewrite 1 would drop one of the two values on the floor. Left alone,
    ///   the graph stays an honest diamond.
    fn canThreadEmptyBlock(b: *BasicBlock, target: *BasicBlock) bool {
        if (b.predecessors.items.len == 0) return false;

        var phis = target.phiIter();
        if (phis.next() == null) return true;

        for (b.predecessors.items) |pred| {
            for (target.predecessors.items) |existing| {
                if (pred == existing) return false;
            }
        }
        return true;
    }

    /// `returns` turns on duplicating a return into the blocks that jump to it, which
    /// only lowering asks for: it takes the merge out of the graph every other pass
    /// and test reads.
    fn cleanPass(mem: std.mem.Allocator, rpo_blocks: []const *BasicBlock, insn_count: u64, returns: bool) !bool {
        var changed: bool = false;

        // Renumber block names to their RPO index so `name` is a dense, valid
        // index into rpo_blocks. This lets us track removed blocks by name —
        // including a merged target, whose slice index we don't otherwise have,
        // via `target.name`.
        for (rpo_blocks, 0..) |b, i| b.name = i;

        var marked = try BitMap.initEmpty(mem, insn_count);
        defer marked.deinit(mem);

        var worklist: std.ArrayList(*Insn) = .empty;
        defer worklist.deinit(mem);

        // Mark critical insns
        for (rpo_blocks) |bb| {
            var it = bb.instructionIter(.{});
            while (it.next()) |insn| {
                if (insn.isCritical()) {
                    marked.set(insn.id);
                    try worklist.append(mem, insn);
                }
            }
        }

        // Traverse the worklist marking operands
        while (worklist.pop()) |insn| {
            // Phi aliases shouldn't be referred to anymore
            std.debug.assert(!insn.isPhi() or insn.alias == null);

            var opiter = insn.data.inputIter();
            while (opiter.next()) |op| {
                const resolved = op.resolve();
                if (!marked.isSet(resolved.id)) {
                    marked.set(resolved.id);
                    try worklist.append(mem, resolved);
                }
            }
        }

        // Sweep insns
        for (rpo_blocks) |block| {
            var it = block.instructionIter(.{});
            while (it.next()) |insn| {
                if (!marked.isSet(insn.id)) {
                    block.removeInstruction(mem, insn);
                    changed = true;
                }
            }
        }

        // Eliminate useless control flow
        //
        // for each block b in post order
        var bi = rpo_blocks.len;
        var removed = try BitMap.initEmpty(mem, bi);
        defer removed.deinit(mem);

        while (bi > 0) {
            bi -= 1;

            const b = rpo_blocks[bi];

            // If we merge or unlink a block, make sure we don't
            // try to process the block again
            if (removed.isSet(b.name)) continue;

            var last = b.finishInsn().?;

            // 1. Fold redundant branches
            if (last.isCond()) {
                const c = last.data.cond;
                // If both jump targets are the same, reduce this to
                // an unconditional jump instruction
                if (c.truthy == c.falsy) {
                    const succ = c.truthy;

                    // rewrite to a direct jump, dropping one of the two edges
                    last.data = .{ .jump = .{ .target = succ } };
                    succ.removePredecessor(b);
                    changed = true;
                }
            }

            // reassign last because it could have been a cond that got folded
            last = b.finishInsn().?;

            if (last.isJump()) {
                const target = last.data.jump.target;

                // 2. Remove empty blocks
                // If the block is empty (a single jump insn), splice it out:
                // point each of its predecessors at the jump target. Don't touch
                // the entry block — it's held by Function.head and can't be freed.
                // A block that jumps to itself is an empty infinite loop
                // (`while true; end`) — it can't be spliced into its own
                // predecessors, so leave it intact rather than thread it.
                if (b.isEmpty() and !b.entry and b != target and canThreadEmptyBlock(b, target)) {
                    const preds = b.predecessors.items;
                    const idx = target.predIndexOf(b);

                    // Point every predecessor's terminator at target instead of b.
                    for (preds) |pred| pred.retargetTerminator(b, target);

                    // reroute all of this block's predecessors in to
                    // the target block's phi operands
                    var phis = target.phiIter();
                    while (phis.next()) |phi| {
                        const v = phi.data.phi.params.items[idx];
                        var k: usize = 1;
                        while (k < preds.len) : (k += 1) {
                            try phi.data.phi.params.insert(mem, idx, v);
                        }
                    }
                    _ = target.predecessors.orderedRemove(idx);
                    try target.predecessors.insertSlice(mem, idx, preds);

                    removed.set(b.name);
                    changed = true;
                    continue;
                }

                // 3. Combine blocks
                // If the target only has one predecessor, consume the target.
                // Only when both are protected by the same handler: the merged
                // block gets one catch-table row, so combining across a region
                // boundary would move code into or out of a `begin`.
                if (b != target and target.predecessors.items.len == 1 and b.handler == target.handler) {
                    b.merge(mem, target);
                    removed.set(target.name);
                    changed = true;
                    continue;
                }

                // 4. Duplicate a return
                // A target that only returns (phis and guards, then `leave`) can be
                // returned from here directly, with this edge's input: one jump fewer
                // on the way out. It goes once nothing jumps to it any more.
                if (!returns) {} else if (returnedValue(target)) |value| ret: {
                    // A phi a merge brought in with its one input is a copy of it.
                    const result = if (!isPhiOf(target, value))
                        value
                    else if (value.data.phi.params.items.len == 1)
                        value.data.phi.params.items[0].resolve()
                    else if (value.data.phi.params.items.len == target.predecessors.items.len)
                        value.data.phi.params.items[target.predIndexOf(b)].resolve()
                    else
                        break :ret;
                    last.data = .{ .leave = .{ .in = result } };
                    target.removePredecessor(b);
                    changed = true;
                    continue;
                }

                // Hoist branches (Cooper/Harvey/Kennedy's fourth rewrite)
                // does not apply here: it targets an *empty* block that ends in
                // a conditional branch, but a `cond` always consumes a `tst`
                // emitted into the same block (see compiler.zig compilePredicate),
                // so a block ending in `cond` always holds at least [tst, cond].
                // A bare-branch block is therefore never produced, and there is
                // nothing to hoist.
            }
        }

        // Runs after every rewrite so the graph handed to the next
        // `reversePostOrder` has no block pointing at a freed one.
        if (try sweepUnreachable(mem, rpo_blocks, removed)) changed = true;

        return changed;
    }

    /// What `b` returns, seen through its guards, when returning is all it does.
    fn returnedValue(b: *BasicBlock) ?*Insn {
        var ret: ?*Insn = null;
        var it = b.instructionIter(.{});
        while (it.next()) |insn| switch (insn.data) {
            .phi, .guardtype, .demote => {},
            .leave => |x| ret = x.in,
            else => return null,
        };
        var value = (ret orelse return null).resolve();
        while (value.data == .guardtype or value.data == .demote) value = switch (value.data) {
            .guardtype => |x| x.in.resolve(),
            .demote => |x| x.in.resolve(),
            else => unreachable,
        };
        return value;
    }

    fn isPhiOf(b: *BasicBlock, value: *Insn) bool {
        var phis = b.phiIter();
        while (phis.next()) |phi| if (phi == value) return true;
        return false;
    }

    fn assertNoEmptyPhis(blocks: []const *BasicBlock) void {
        for (blocks) |block| {
            var phis = block.phiIter();
            while (phis.next()) |phi| std.debug.assert(phi.data.phi.params.items.len > 0);
        }
    }

    /// Renumbers when it adds instructions, updating `insn_count`.
    fn foldTypeTests(mem: std.mem.Allocator, arena: std.mem.Allocator, rpo: []const *BasicBlock, insn_count: *u64, bind: type_lattice.Binding, dom: *const dominators.DominatorTree, err_out: ?*?type_lattice.TypeError, log: Log) !usize {
        const types = try type_lattice.analyze(mem, rpo, insn_count.*, type_lattice.builtin_return_types, bind);
        defer mem.free(types);
        const frozen = try type_lattice.analyzeFrozen(mem, rpo, insn_count.*, types, bind);
        defer mem.free(frozen);
        const strs = try type_lattice.analyzeStrings(mem, rpo, insn_count.*, types, frozen, bind);
        defer mem.free(strs);
        const folded = try type_lattice.fold(arena, rpo, types, strs, frozen, bind);
        if (folded > 0) Scope.resolveAllOperands(rpo);
        if (folded > 0) try log.record("fold types", rpo);
        // After the fold, which reads `types` by id and would miss a new guard's.
        const narrowed = try type_lattice.narrowBranches(arena, rpo, types, dom);
        if (narrowed > 0) try log.record("narrow branches", rpo);
        if (folded + narrowed > 0) {
            insn_count.* = try numberInsns(rpo);
        } else if (bind.trusted or bind.sealed) {
            if (try type_lattice.checkTypes(mem, rpo, types, type_lattice.builtin_return_types, bind)) |terr| {
                if (err_out) |out| {
                    out.* = terr;
                } else {
                    mem.free(terr.message);
                }
                return error.TypeError;
            }
        }
        return folded + narrowed;
    }

    /// `arena` is the function's instruction arena, for the instructions a pass adds.
    /// Takes ownership of `start`, and answers the order of the graph it leaves.
    /// `insn_count` bounds the ids `start`'s instructions are numbered with.
    /// Records the graph after a pass in `simplify`'s round `round`, when there's a log.
    const Log = struct {
        log: ?*PassLog = null,
        round: usize = 0,

        fn record(l: Log, pass: []const u8, rpo: []const *BasicBlock) !void {
            const log = l.log orelse return;
            try log.record("{d}: {s}", .{ l.round, pass }, rpo);
        }
    };

    fn simplify(mem: std.mem.Allocator, arena: std.mem.Allocator, start: RPO, start_insn_count: u64, bind: type_lattice.Binding, err_out: ?*?type_lattice.TypeError, pass_log: ?*PassLog) !RPO {
        const head = start.numbered.blocks[0];
        var insn_count = start_insn_count;
        var current = start;
        errdefer current.deinit(mem);
        var log: Log = .{ .log = pass_log };
        while (true) : (log.round += 1) {
            const order = current.numbered;
            const rpo = order.blocks;

            // Built here rather than inside the pass because it describes the graph
            // as it stands at the top of the round: the rewrites below mutate edges.
            var dom = try dominators.build(mem, order);
            defer dom.deinit(mem);

            const forwarded: usize = if (memory_ssa.hasLoad(rpo)) blk: {
                var mssa = try memory_ssa.build(mem, order, insn_count);
                defer mssa.deinit();
                break :blk try memory_ssa.eliminateRedundantLoads(mem, rpo, &mssa.table, &dom);
            } else 0;
            if (forwarded > 0) Scope.resolveAllOperands(rpo);
            if (forwarded > 0) try log.record("forward loads", rpo);

            // After forwarding, which is what puts two reads' guards on one load.
            const deduped = try type_lattice.dedupeGuards(mem, rpo, &dom);
            if (deduped > 0) Scope.resolveAllOperands(rpo);
            if (deduped > 0) try log.record("dedupe guards", rpo);

            const stores_removed = try heap_ssa.eliminateDeadStores(mem, rpo, insn_count);
            if (stores_removed > 0) try log.record("dead heap stores", rpo);

            const mem_stores_removed = try memory_ssa.DSE.run(mem, rpo);
            if (mem_stores_removed > 0) try log.record("dead memory stores", rpo);

            const folded = try foldTypeTests(mem, arena, rpo, &insn_count, bind, &dom, err_out, log);

            const changed = try cleanPass(mem, rpo, insn_count, false);
            if (!changed and forwarded == 0 and deduped == 0 and stores_removed == 0 and folded == 0 and mem_stores_removed == 0) {
                if (std.debug.runtime_safety) assertNoEmptyPhis(rpo);
                return current;
            }
            // Rounds only drop blocks, and names are below the old length.
            current.deinit(mem);
            current = try reversePostOrder(mem, head, rpo.len);
            // The clean can free blocks, so it's recorded from the new order.
            if (changed) try log.record("clean", current.numbered.blocks);
        }
    }

    pub fn init(
        mem: std.mem.Allocator,
        name: []const u8,
        arena_in: std.heap.ArenaAllocator,
        start: RPO,
        insn_count: u64,
        children: []const *Function,
        locals: []const []const u8,
        locals_in_env: bool,
        arity: Arity,
        trusted: bool,
        sealed: bool,
        self_guard: TypeSet,
        err_out: ?*?type_lattice.TypeError,
        pass_log: ?*PassLog,
    ) !*Function {
        // Owns `start`, `arena_in`, `children`, and `pass_log` from here on.
        errdefer if (pass_log) |log| log.destroy(mem);
        var arena = arena_in;
        errdefer arena.deinit();
        errdefer {
            for (children) |c| c.deinit();
            mem.free(children);
        }
        const cfg = mem.create(Function) catch |err| {
            start.deinit(mem);
            return err;
        };
        errdefer mem.destroy(cfg);

        // Copied out after `simplify`, which may allocate from it.
        const head = start.numbered.blocks[0];
        const rpo = (try simplify(mem, arena.allocator(), start, insn_count, .{ .trusted = trusted, .sealed = sealed, .self = self_guard }, err_out, pass_log)).numbered.blocks;
        errdefer mem.free(rpo);
        if (std.debug.runtime_safety) try verifyHir(mem, name, rpo, locals);

        cfg.* = Function{
            .mem = mem,
            .name = name,
            .arena = arena,
            .head = head,
            .blocks = rpo,
            .block_names = rpo.len,
            .insn_count = try numberInsns(rpo),
            .children = children,
            .locals = locals,
            .locals_in_env = locals_in_env,
            .arity = arity,
            .trusted = trusted,
            .sealed = sealed,
            .self_guard = self_guard,
            .pass_log = pass_log,
        };

        return cfg;
    }

    /// Free every block in `blocks` that `order` does not reach, and take ownership
    /// of the list.
    pub fn sweepUnreachableBlocks(alloc: std.mem.Allocator, order: Numbered, blocks: *std.ArrayList(*BasicBlock)) void {
        defer blocks.deinit(alloc);

        // Detach each dead block from any *live* successor before freeing it: a
        // dead block can still hold a jump/cond into a reachable block (e.g. an
        // inner merge that both arms return past, whose fallthrough targets an
        // outer merge). Drop the dead predecessor from the successor and remove
        // the phi operand that rode that edge (phi params are predecessor-
        // ordered), so the successor is never left with a dangling pred or a
        // stale operand. The now-shorter phi may become trivial; the caller
        // runs simplifyPhis afterwards to fold it.
        for (blocks.items) |block| {
            if (order.indexOf(block) != null) continue;
            // A dead block whose expression ended at a statement boundary never got a terminator.
            if (block.dead and !block.filled) continue;
            for (block.successors()) |maybe| {
                const succ = maybe orelse continue;
                if (order.indexOf(succ) == null) continue; // dead→dead: succ is freed anyway
                const idx = succ.predIndexOf(block);
                var phis = succ.phiIter();
                while (phis.next()) |phi| {
                    _ = phi.data.phi.params.orderedRemove(idx);
                }
                _ = succ.predecessors.orderedRemove(idx);
            }
        }

        for (blocks.items) |block| {
            if (order.indexOf(block) == null) block.deinit(alloc);
        }
    }

    /// The checks in `verify.zig`. A failure is a compiler or pass bug, so it is
    /// reported here and fails the compile.
    fn verifyHir(mem: std.mem.Allocator, name: []const u8, rpo: []const *BasicBlock, locals: []const []const u8) error{ OutOfMemory, UninitializedEnvSlot }!void {
        var diag: verify.Diagnostic = .{};
        verify.envDefinitelyAssigned(mem, rpo, &diag) catch |err| {
            if (err == error.UninitializedEnvSlot) {
                const local = if (diag.slot < locals.len) locals[diag.slot] else "?";
                std.debug.print("HIR verify: {s}: block{d} v{d} {s} env slot {d} ({s}), which is not stored on every path to it\n", .{
                    name, diag.block, diag.insn, if (diag.by_closure) "runs a closure that reads" else "reads", diag.slot, local,
                });
            }
            return err;
        };
    }

    /// Every pass that adds instructions calls this before it returns, so the ids
    /// stay unique and below `insn_count` for the passes after it.
    pub fn numberInsns(blocks: []const *BasicBlock) !u64 {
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
    /// Every reachable block's `name` must be unique and below `bound`.
    fn postOrder(mem: std.mem.Allocator, head: *BasicBlock, bound: usize) ![]const *BasicBlock {
        const Action = enum { visitEdges, visitSelf };
        const Frame = struct { block: *BasicBlock, action: Action };

        var list: std.ArrayList(*BasicBlock) = .empty;
        errdefer list.deinit(mem);
        var seen = try BitMap.initEmpty(mem, bound);
        defer seen.deinit(mem);
        var stack: std.ArrayList(Frame) = .empty;
        defer stack.deinit(mem);

        try stack.append(mem, .{ .block = head, .action = .visitEdges });

        while (stack.pop()) |frame| {
            if (frame.action == .visitSelf) {
                try list.append(mem, frame.block);
                continue;
            }
            if (seen.isSet(frame.block.name)) continue;
            seen.set(frame.block.name);

            // Emit marker goes on first (deepest), so it pops after every
            // successor subtree has been emitted.
            try stack.append(mem, .{ .block = frame.block, .action = .visitSelf });
            // Push successors in reverse so they're *visited* in array order
            // (a stack pops last-pushed first). This matches a recursive
            // `successors.each` DFS, so the two-way branch tiebreak lines up
            // with the Ruby reference: the first successor finishes earliest in
            // postorder and thus lands latest in RPO (e.g. loop body before
            // exit).
            var succs = frame.block.allSuccessors();
            std.mem.reverse(BasicBlock.Edge, &succs);
            for (succs) |edge| {
                const succ = edge.block orelse continue;
                try stack.append(mem, .{ .block = succ, .action = .visitEdges });
            }
        }

        return list.toOwnedSlice(mem);
    }

    pub fn reversePostOrder(mem: std.mem.Allocator, head: *BasicBlock, bound: usize) !RPO {
        const po = try postOrder(mem, head, bound);
        std.mem.reverse(*BasicBlock, @constCast(po));
        return .{ .numbered = .number(po) };
    }

    const max_inline_rounds = 8;

    // An explicit error set: an inferred one cannot close over its own recursion.
    /// `nesting` is the `ClassTable` key this method was gathered under; its blocks share it.
    pub fn tryInline(self: *Function, map: *const ClassTable, nesting: []const u8) error{ OutOfMemory, UninitializedEnvSlot, TypeError }!void {
        std.debug.assert(self.trusted);

        for (self.children) |child| try child.tryInline(map, nesting);

        var rounds: usize = 0;
        while (rounds < max_inline_rounds) : (rounds += 1) {
            if (!try self.inlineOne(map, nesting)) break;
            try self.resimplify();
            if (try self.promoteEnv()) try self.resimplify();
            if (std.debug.runtime_safety) try verifyHir(self.mem, self.name, self.blocks, self.locals);
        }
        try self.pruneChildren();
    }

    /// Move the children no live instruction makes any more out of `children`, so they
    /// don't get compiled.
    fn pruneChildren(self: *Function) !void {
        var used: std.AutoHashMapUnmanaged(*const Function, void) = .empty;
        defer used.deinit(self.mem);
        for (self.blocks) |bb| {
            var it = bb.instructionIter(.{});
            while (it.next()) |insn| {
                if (insn.alias != null) continue;
                switch (insn.data) {
                    inline else => |x| {
                        const info = @typeInfo(@TypeOf(x)).@"struct";
                        inline for (info.field_names, info.field_types) |field, F| {
                            if (F == *Function) try used.put(self.mem, @field(x, field), {});
                        }
                    },
                }
            }
        }
        for (self.children) |child| {
            if (!used.contains(child)) break;
        } else return;

        var kept: std.ArrayList(*Function) = .empty;
        defer kept.deinit(self.mem);
        var gone: std.ArrayList(*Function) = .empty;
        defer gone.deinit(self.mem);
        try gone.appendSlice(self.mem, self.spliced);
        for (self.children) |child| try (if (used.contains(child)) &kept else &gone).append(self.mem, child);

        self.mem.free(self.children);
        self.children = try kept.toOwnedSlice(self.mem);
        self.mem.free(self.spliced);
        self.spliced = try gone.toOwnedSlice(self.mem);
    }

    fn inlineOne(self: *Function, map: *const ClassTable, nesting: []const u8) !bool {
        var types: ?[]const TypeSet = null;
        defer if (types) |t| self.mem.free(t);

        for (self.blocks) |bb| {
            if (bb.handler != null) continue; // TODO: site inside begin / rescue
            var it = bb.instructionIter(.{});
            while (it.next()) |insn| {
                switch (insn.data) {
                    .call => |c| {
                        const callee = (try self.findCallee(map, nesting, insn, &types)) orelse continue;
                        try self.splice(bb, insn, callee, .{ .self = .{ .value = c.recv }, .args = c.params, .block = c.block });
                        try self.adoptOrder();
                    },
                    .callself => |c| {
                        const callee = (try self.findCallee(map, nesting, insn, &types)) orelse continue;
                        try self.splice(bb, insn, callee, .{ .self = .ours, .args = c.params, .block = c.block });
                        try self.adoptOrder();
                    },
                    .invokeblock => |ib| {
                        const made = findBlock(insn) orelse continue;
                        const m = made.data.makeblock;
                        try self.splice(bb, insn, m.func, .{
                            .self = .{ .value = m.self },
                            .args = ib.params,
                            .made = made,
                            .packed_argc = if (m.func.arity.packs) ib.params.len else null,
                        });
                        try self.adoptOrder();
                    },
                    else => continue,
                }
                return true;
            }
        }
        return false;
    }

    /// What a spliced body's frame reads become.
    const SpliceFrame = struct {
        /// Whose `self` the body runs on.
        self: union(enum) { ours, value: *Insn },
        args: []const *Insn,
        /// A method's block: the call's literal one, or null for none.
        block: ?*Insn = null,
        /// A block's `makeblock`, whose cref and env stand in for the block frame's. Its
        /// `loadblock` and `block_given` stay: a block sees its creator's, and we're splicing into the creator.
        made: ?*Insn = null,
        packed_argc: ?usize = null,

        /// What `block_given` is in the body, if the splice settles it.
        fn hasBlock(f: SpliceFrame) ?bool {
            return if (f.made != null) null else f.block != null;
        }
    };

    const ValueMap = std.AutoHashMapUnmanaged(*Insn, *Insn);

    /// Splice `callee`, which `canInline` cleared, in place of `site`: a call, or an
    /// `invokeblock` of one of our literal blocks. Only its live blocks are copied.
    fn splice(self: *Function, bb: *BasicBlock, site: *Insn, callee: *Function, frame: SpliceFrame) !void {
        const mem = self.mem;
        const arena = self.arena.allocator();
        const has_block = frame.hasBlock();
        const live = liveBlocks(callee, has_block);

        // Names past ours stay unique until `simplify` renumbers.
        var name: u64 = self.block_names;
        var copies: [max_inline_blocks]?*BasicBlock = @splat(null);
        for (callee.blocks) |cb| {
            if (!live.isSet(cb.name)) continue;
            copies[cb.name] = try newBlock(mem, name);
            name += 1;
        }
        const cont = try newBlock(mem, name);
        self.block_names = name + 1;

        // Callee value -> caller value.
        var values: ValueMap = .empty;
        defer values.deinit(mem);
        // Each `return`'s block and value, in `cont`'s predecessor order.
        var returns: std.ArrayList(struct { from: *BasicBlock, value: *Insn }) = .empty;
        defer returns.deinit(mem);

        // The callee's `self` is ours only when the call was on `self`.
        // The body's `self` where it isn't ours: its frame reads take a receiver.
        const callee_self: ?*Insn = switch (frame.self) {
            .ours => null,
            .value => |s| if (s.object().data == .loadself) null else s,
        };
        // What the body's `callself`s are made on: `callee_self` as the body knew it.
        var call_self = callee_self;
        if (callee_self) |s| {
            try values.put(mem, s.resolve(), s);
            if (!callee.self_guard.eql(.top)) {
                const guard = try arena.create(Insn);
                guard.* = .{ .node = .{}, .id = 0, .data = .{ .guardtype = .{ .in = s, .types = callee.self_guard } }, .origin = site.origin };
                bb.insns.insertBefore(&site.node, &guard.node);
                try values.put(mem, guard, guard);
                call_self = guard;
            }
        }

        for (callee.blocks) |cb| {
            const nb = copies[cb.name] orelse continue;
            var it = cb.instructionIter(.{});
            while (it.next()) |insn| {
                if (insn.alias != null) continue;
                const same: ?*Insn = switch (insn.data) {
                    .getparam => |p| if (p.index == 0)
                        callee_self
                    else if (frame.packed_argc) |n|
                        (if (p.index == 1 and n == 1) frame.args[0] else null)
                    else
                        frame.args[p.index - 1],
                    .loadself => callee_self,
                    .loadblock => if (frame.made == null) frame.block else null,
                    .loadcref => if (frame.made) |m| m.data.makeblock.cref else null,
                    .get_ep => |e| if (frame.made) |m| (if (e.depth == 1) m.data.makeblock.ep else null) else null,
                    else => null,
                };
                if (same) |v| {
                    try values.put(mem, insn, v);
                    continue;
                }
                const data: ir.Instruction = switch (insn.data) {
                    .getparam => |p| if (p.index == 0) .{ .loadself = .{} } else if (p.index == 2) .{ .loadi = .{ .val = frame.packed_argc.? } } else .{ .loadnil = .{} },
                    // A `yield` passes a block nothing.
                    .loadblock => |lb| if (frame.made == null or !lb.maybe_bmethod) .{ .loadnil = .{} } else insn.data,
                    .block_given => if (has_block) |t| (if (t) .{ .loadtrue = .{} } else .{ .loadfalse = .{} }) else insn.data,
                    // Our env is one nearer the block's outer ones than the block's own was.
                    // An unused depth 0 copies as-is and dies.
                    .get_ep => |e| if (frame.made != null and e.depth > 1) .{ .get_ep = .{ .depth = e.depth - 1 } } else insn.data,
                    .jump => |j| .{ .jump = .{ .target = copies[j.target.name].? } },
                    .cond => |x| if (knownTruth(x.condition, has_block)) |t|
                        .{ .jump = .{ .target = copies[(if (t) x.truthy else x.falsy).name].? } }
                    else
                        .{ .cond = .{ .condition = x.condition, .truthy = copies[x.truthy.name].?, .falsy = copies[x.falsy.name].? } },
                    .leave => |l| blk: {
                        try returns.append(mem, .{ .from = nb, .value = l.in });
                        break :blk .{ .jump = .{ .target = cont } };
                    },
                    // A non-local `return` from a block leaves one frame fewer from ours.
                    .throw => |t| switch (t.kind) {
                        .@"return" => |depth| if (depth == 1)
                            .{ .leave = .{ .in = t.in } }
                        else
                            .{ .throw = .{ .in = t.in, .kind = .{ .@"return" = depth - 1 } } },
                        .@"break" => unreachable, // `canInline` refused it
                    },
                    .getselfiv => |x| if (callee_self) |s| .{ .getiv = .{ .recv = s, .name = x.name } } else insn.data,
                    .getselfboundtype => |x| if (callee_self) |s| .{ .getboundtype = .{ .recv = s, .index = x.index } } else insn.data,
                    .setselfiv => |x| if (callee_self) |s| .{ .setiv = .{ .recv = s, .name = x.name, .value = x.value } } else insn.data,
                    .callself => |x| if (call_self) |s| .{ .call = .{
                        .recv = s,
                        .name = x.name,
                        .params = try arena.dupe(*Insn, x.params),
                        .block = x.block,
                        .flags = x.flags,
                    } } else try copyOperandLists(mem, arena, insn.data),
                    else => try copyOperandLists(mem, arena, insn.data),
                };
                // A block comes from our own source, so its origins are ours to keep.
                const origin = if (frame.made != null) insn.origin else site.origin;
                try values.put(mem, insn, try appendInsn(arena, nb, data, origin));
            }
        }

        // A settled `cond` leaves one edge where there were two, so a predecessor
        // entry survives only while its copy still has an edge for it.
        var kept: std.ArrayList(usize) = .empty;
        defer kept.deinit(mem);
        for (callee.blocks) |cb| {
            const nb = copies[cb.name] orelse continue;
            if (cb == callee.head) try nb.addPredecessor(mem, bb);
            kept.clearRetainingCapacity();
            for (cb.predecessors.items, 0..) |p, i| {
                const np = copies[p.name] orelse continue;
                const earlier = std.mem.count(*BasicBlock, cb.predecessors.items[0..i], &.{p});
                if (earlier >= edgesTo(np, nb)) continue;
                try kept.append(mem, i);
                try nb.addPredecessor(mem, np);
            }
            var phis = nb.phiIter();
            while (phis.next()) |phi| {
                const params = &phi.data.phi.params;
                for (kept.items, 0..) |k, j| params.items[j] = params.items[k];
                params.shrinkRetainingCapacity(kept.items.len);
            }
        }

        for (copies) |maybe| {
            const nb = maybe orelse continue;
            var it = nb.instructionIter(.{});
            while (it.next()) |insn| insn.data.mapOperands(&values, remap);
        }

        // Everything after the site moves to `cont`, which takes over `bb`'s out-edges.
        while (site.node.next) |n| {
            bb.insns.remove(n);
            cont.insns.append(n);
        }
        for (cont.successors()) |maybe| {
            const succ = maybe orelse continue;
            for (succ.predecessors.items) |*p| if (p.* == bb) {
                p.* = cont;
            };
        }
        bb.insns.remove(&site.node);
        _ = try appendInsn(arena, bb, .{ .jump = .{ .target = copies[0].? } }, site.origin);

        for (returns.items) |r| try cont.addPredecessor(mem, r.from);
        site.alias = if (returns.items.len == 1) remap(&values, returns.items[0].value) else blk: {
            var params: std.ArrayList(*Insn) = try .initCapacity(mem, returns.items.len);
            for (returns.items) |r| params.appendAssumeCapacity(remap(&values, r.value));
            const phi = try arena.create(Insn);
            phi.* = .{ .node = .{}, .id = 0, .data = .{ .phi = .{ .params = params } }, .origin = site.origin };
            cont.insns.prepend(&phi.node);
            break :blk phi;
        };

        const rpo = try reversePostOrder(mem, self.head, self.block_names);
        defer rpo.deinit(mem);
        try Scope.simplifyPhis(rpo.numbered.blocks);
        Scope.resolveAllOperands(rpo.numbered.blocks);
    }

    /// Turn the frame's own env slots into SSA values once nothing else can see the env:
    /// every `get_ep depth=0` feeds only `getlocal` and `setlocal`. A handler reads the
    /// env as it was at the raise, so a function with one keeps its env, and so does
    /// one with a `$~`, which matches store into from outside.
    fn promoteEnv(self: *Function) !bool {
        if (!self.locals_in_env or self.head.predecessors.items.len != 0) return false;
        if (self.backref_slot != no_backref and self.backref_depth == 0) return false;
        for (self.blocks) |bb| {
            if (bb.handler != null or (bb != self.head and bb.predecessors.items.len == 0)) return false;
            var it = bb.instructionIter(.{});
            while (it.next()) |insn| {
                if (insn.alias != null) continue;
                var inputs = insn.data.inputIter();
                while (inputs.next()) |in| {
                    if (!isOwnEnv(in)) continue;
                    const ok = switch (insn.data) {
                        .getlocal => true,
                        .setlocal => |x| !isOwnEnv(x.value),
                        else => false,
                    };
                    if (!ok) return false;
                }
            }
        }

        var p: EnvPromotion = .{ .mem = self.mem, .arena = self.arena.allocator(), .head = self.head };
        defer p.entry.deinit(self.mem);
        var stores: std.ArrayList(struct { bb: *BasicBlock, insn: *Insn }) = .empty;
        defer stores.deinit(self.mem);
        for (self.blocks) |bb| {
            var it = bb.instructionIter(.{});
            while (it.next()) |insn| {
                if (insn.alias != null) continue;
                switch (insn.data) {
                    .getlocal => |x| if (isOwnEnv(x.ep)) {
                        insn.alias = try p.before(bb, insn, x.offset);
                    },
                    .setlocal => |x| if (isOwnEnv(x.ep)) try stores.append(self.mem, .{ .bb = bb, .insn = insn }),
                    else => {},
                }
            }
        }
        for (stores.items) |st| st.bb.insns.remove(&st.insn.node);
        self.locals_in_env = false;

        try Scope.simplifyPhis(self.blocks);
        Scope.resolveAllOperands(self.blocks);
        self.insn_count = try numberInsns(self.blocks);
        return true;
    }

    fn isOwnEnv(insn: *Insn) bool {
        const r = insn.resolve();
        return r.data == .get_ep and r.data.get_ep.depth == 0;
    }

    /// The value in each own-env slot at each point, found on demand from the stores.
    const EnvPromotion = struct {
        mem: std.mem.Allocator,
        arena: std.mem.Allocator,
        head: *BasicBlock,
        /// A slot's value on entry to a block: a phi where several edges meet.
        entry: std.AutoHashMapUnmanaged(struct { *BasicBlock, u16 }, *Insn) = .empty,
        /// What an unwritten slot reads as.
        nil: ?*Insn = null,

        /// The slot's value just before `at` in `bb`, or at `bb`'s end when `at` is null.
        fn before(p: *EnvPromotion, bb: *BasicBlock, at: ?*Insn, slot: u16) error{OutOfMemory}!*Insn {
            var node = if (at) |a| a.node.prev else bb.insns.last;
            while (node) |n| : (node = n.prev) {
                const insn: *Insn = @fieldParentPtr("node", n);
                if (insn.alias != null) continue;
                if (insn.data == .setlocal) {
                    const x = insn.data.setlocal;
                    if (x.offset == slot and isOwnEnv(x.ep)) return x.value;
                }
            }
            return p.onEntry(bb, slot, (at orelse bb.finishInsn().?).origin);
        }

        fn onEntry(p: *EnvPromotion, bb: *BasicBlock, slot: u16, origin: source.OriginId) error{OutOfMemory}!*Insn {
            if (bb == p.head) return p.nil orelse {
                const nil = try p.arena.create(Insn);
                nil.* = .{ .node = .{}, .id = 0, .data = .{ .loadnil = .{} }, .origin = origin };
                bb.insns.prepend(&nil.node);
                p.nil = nil;
                return nil;
            };
            const preds = bb.predecessors.items;
            if (preds.len == 1) return p.before(preds[0], null, slot);
            if (p.entry.get(.{ bb, slot })) |phi| return phi;

            // Recorded before its operands, which a loop's back edge brings back to.
            const phi = try p.arena.create(Insn);
            phi.* = .{ .node = .{}, .id = 0, .data = .{ .phi = .{ .params = try .initCapacity(p.mem, preds.len) } }, .origin = origin };
            bb.insns.prepend(&phi.node);
            try p.entry.put(p.mem, .{ bb, slot }, phi);
            for (preds) |pred| {
                const v = try p.before(pred, null, slot);
                phi.data.phi.params.appendAssumeCapacity(v);
            }
            return phi;
        }
    };

    fn newBlock(mem: std.mem.Allocator, name: u64) !*BasicBlock {
        const block = try BasicBlock.initBlock(mem, name, false);
        block.sealed = true;
        block.filled = true;
        return block;
    }

    fn appendInsn(arena: std.mem.Allocator, bb: *BasicBlock, data: ir.Instruction, origin: source.OriginId) !*Insn {
        const insn = try arena.create(Insn);
        insn.* = .{ .node = .{}, .id = 0, .data = data, .origin = origin };
        bb.insns.append(&insn.node);
        return insn;
    }

    fn remap(values: *const ValueMap, op: *Insn) *Insn {
        return values.get(op.resolve()).?;
    }

    /// How many of `from`'s out-edges go to `to`.
    fn edgesTo(from: *BasicBlock, to: *BasicBlock) usize {
        var n: usize = 0;
        for (from.successors()) |s| if (s == to) {
            n += 1;
        };
        return n;
    }

    /// `data` with operand lists of its own, so remapping them leaves the original alone.
    fn copyOperandLists(mem: std.mem.Allocator, arena: std.mem.Allocator, data: ir.Instruction) !ir.Instruction {
        var copy = data;
        switch (copy) {
            inline else => |*payload| {
                const info = @typeInfo(@TypeOf(payload.*)).@"struct";
                inline for (info.field_names, info.field_types) |field, F| {
                    if (F == []*Insn) {
                        @field(payload, field) = try arena.dupe(*Insn, @field(payload, field));
                    } else if (F == std.ArrayList(*Insn)) {
                        @field(payload, field) = try @field(payload, field).clone(mem);
                    }
                }
            },
        }
        return copy;
    }

    /// Duplicate each return into the blocks that jump to it (`cleanPass`'s fourth
    /// rewrite), for lowering: one dispatch fewer on the way out of a branch.
    pub fn duplicateReturns(self: *Function) !void {
        var changed = false;
        while (try cleanPass(self.mem, self.blocks, self.insn_count, true)) {
            const rpo = (try reversePostOrder(self.mem, self.head, self.block_names)).numbered.blocks;
            self.mem.free(self.blocks);
            self.blocks = rpo;
            self.block_names = rpo.len;
            changed = true;
        }
        // A block left with one way in has phis that are copies of their input.
        for (self.blocks) |bb| {
            if (bb.predecessors.items.len != 1) continue;
            var phis = bb.phiIter();
            while (phis.next()) |phi| {
                phi.alias = phi.data.phi.params.items[0].resolve();
                bb.removeInstruction(self.mem, phi);
                changed = true;
            }
        }
        if (changed) {
            // Register allocation has to see the values folded-away phis stood for.
            Scope.resolveAllOperands(self.blocks);
            self.insn_count = try numberInsns(self.blocks);
        }
    }

    /// A guard is a fact for the lattice and checks nothing at run time. Once the
    /// lattice is done with them, each guard's input stands in for it, so none
    /// reaches lowering.
    pub fn dropGuards(self: *Function) !void {
        var dropped = false;
        for (self.blocks) |bb| {
            var it = bb.instructionIter(.{});
            while (it.next()) |insn| {
                if (insn.alias != null) continue;
                if (insn.data == .guardtype) {
                    insn.alias = insn.data.guardtype.in.resolve();
                    dropped = true;
                } else if (insn.data == .demote) {
                    insn.alias = insn.data.demote.in.resolve();
                    dropped = true;
                }
            }
        }
        if (!dropped) return;
        Scope.resolveAllOperands(self.blocks);
        for (self.blocks) |bb| {
            var it = bb.instructionIter(.{});
            while (it.next()) |insn| {
                if (insn.alias != null and (insn.data == .guardtype or insn.data == .demote)) bb.removeInstruction(self.mem, insn);
            }
        }
        self.insn_count = try numberInsns(self.blocks);
    }

    fn binding(self: *const Function) type_lattice.Binding {
        return .{ .trusted = self.trusted, .sealed = self.sealed, .self = self.self_guard };
    }

    /// Re-run the pipeline after a splice and adopt the new block order.
    fn resimplify(self: *Function) !void {
        const rpo = (try simplify(self.mem, self.arena.allocator(), try reversePostOrder(self.mem, self.head, self.block_names), self.insn_count, self.binding(), null, null)).numbered.blocks;
        self.mem.free(self.blocks);
        self.blocks = rpo;
        self.block_names = rpo.len;
        self.insn_count = try numberInsns(rpo);
    }

    /// After a splice adds blocks: take up the graph's order and number it.
    fn adoptOrder(self: *Function) !void {
        const rpo = (try reversePostOrder(self.mem, self.head, self.block_names)).numbered.blocks;
        self.mem.free(self.blocks);
        self.blocks = rpo;
        self.block_names = rpo.len;
        self.insn_count = try numberInsns(rpo);
    }

    /// Largest method, in HIR instructions, worth copying into a caller.
    const max_inline_insns = 32;
    /// A block's body is only ever invoked where it's made, so splicing it in moves it
    /// rather than copying it; this only bounds the scratch arrays.
    const max_inline_blocks = 64;

    /// The method `insn` statically reaches, if it's one we can splice in.
    fn findCallee(self: *Function, map: *const ClassTable, nesting: []const u8, insn: *Insn, types_slot: *?[]const TypeSet) !?*Function {
        return switch (insn.data) {
            inline .call, .callself => |call| self.calleeOf(map, nesting, call, types_slot),
            else => unreachable,
        };
    }

    fn calleeOf(self: *Function, map: *const ClassTable, nesting: []const u8, call: anytype, types_slot: *?[]const TypeSet) !?*Function {
        if (map.count() == 0) return null;
        const f = call.flags;
        // A `dispatch` site wants whatever the receiver's class defines, which no
        // body known here can stand in for.
        if (f.super or f.dispatch or f.has_splat or f.has_forward or f.has_kwsplat or f.kw_names.len != 0) return null;
        // No block or a literal one; `&blk` may need converting first. A `break` in it
        // leaves the callee's frame, so the callee has to keep one.
        if (call.block) |blk| {
            const made = blk.resolve();
            if (made.data != .makeblock or breaks(made.data.makeblock.func)) return null;
        }

        const types = types_slot.* orelse blk: {
            const t = try type_lattice.analyze(self.mem, self.blocks, self.insn_count, type_lattice.builtin_return_types, self.binding());
            types_slot.* = t;
            break :blk t;
        };
        const class_name = type_lattice.recvType(call, types, self.self_guard).className() orelse return null;
        const methods = map.get(class_name) orelse return null;
        const callee = methods.get(call.name) orelse return null;
        if (callee == self or !takesArgs(callee.arity, call.params.len)) return null;
        // Same nesting means the same constant lookup, so the callee's `loadcref` can read ours.
        const same_cref = std.mem.eql(u8, class_name, nesting);
        if (!canInline(callee, call.block != null, same_cref, false, max_inline_insns)) return null;
        return callee;
    }

    /// The `makeblock` of the literal block `insn`, an `invokeblock`, runs, if we can splice it in.
    fn findBlock(insn: *Insn) ?*Insn {
        const ib = insn.data.invokeblock;
        var made = ib.block.resolve();
        while (true) switch (made.data) {
            .checkblock => |x| made = x.block.resolve(),
            .guardtype => |x| made = x.in.resolve(),
            .demote => |x| made = x.in.resolve(),
            else => break,
        };
        if (made.data != .makeblock) return null;
        const block = made.data.makeblock.func;
        const a = block.arity;
        if (ib.splat or ib.kwsplat) return null;
        if (a.packs) {
            // Packing several values allocates; one or none binds as itself.
            if (ib.params.len > 1 or ib.pair) return null;
        } else {
            if (!takesArgs(a, ib.params.len)) return null;
            // A pair stays packed for a block that takes one parameter, and one Array
            // auto-splats for more than one; `takesArgs` ruled out the second.
            if (ib.pair and a.required < 2) return null;
        }
        if (!canInline(block, null, true, true, max_inline_blocks * 4)) return null;
        return made;
    }

    /// TODO: once both halves are spliced, a `break` is just `jump cont` plus a phi input
    /// at the call's continuation. That needs every `invokeblock` of the block spliced
    /// too (an unspliced one would break out of a frame that no longer exists), so the
    /// block would have to go in with the method rather than in a later round. Worth it
    /// when user code gets inlined.
    fn breaks(f: *const Function) bool {
        for (f.blocks) |bb| {
            const last = bb.finishInsn() orelse continue;
            if (last.data == .throw and last.data.throw.kind == .@"break") return true;
        }
        return false;
    }

    /// Whether `argc` positional arguments bind straight to `a`'s parameters, one each.
    fn takesArgs(a: Arity, argc: usize) bool {
        return a.required == argc and a.post == 0 and a.optional == 0 and !a.has_rest and !a.implicit_rest and !a.forwards and a.keywords() == 0;
    }

    /// Whether `callee`'s body can run in its caller's frame. Only the blocks the splice
    /// leaves reachable count: `has_block`, when the splice knows it, settles every `block_given`.
    /// `cref_ok` says a live `loadcref` can be replaced; `is_block`, that it's a block's body.
    fn canInline(callee: *const Function, has_block: ?bool, cref_ok: bool, is_block: bool, max_insns: usize) bool {
        if (callee.blocks.len > max_inline_blocks) return false;
        if (callee.locals_escape) return false;
        // The splice enters at the head, so it can't also be a loop target.
        if (callee.head.predecessors.items.len != 0) return false;

        const live = liveBlocks(callee, has_block);
        var size: usize = 0;
        var returns: usize = 0;
        for (callee.blocks) |bb| {
            if (!live.isSet(bb.name)) continue;
            if (bb.handler != null) return false; // TODO: callee with begin / rescue
            var it = bb.instructionIter(.{});
            while (it.next()) |insn| {
                if (insn.alias != null) continue;
                size += 1;
                if (size > max_insns) return false;
                // Every scope loads its cref and env on entry; only a live use matters.
                // The env is the frame's own, which the splice leaves nowhere to live.
                var inputs = insn.data.inputIter();
                while (inputs.next()) |in| switch (in.resolve().data) {
                    .loadcref => if (!cref_ok) return false,
                    .get_ep => |e| if (e.depth == 0) return false,
                    else => {},
                };
                switch (insn.data) {
                    // Read the frame they run in: its parameters or specials.
                    .escape_env,
                    .escape_block,
                    .param_layout,
                    .param_given,
                    .gather_rest,
                    .get_cbase,
                    .getexception,
                    .setexception,
                    .defined,
                    .alias,
                    => return false,
                    // Define things, or need a child function.
                    .define_method,
                    .definesmethod,
                    .define_module,
                    .define_class,
                    .define_sclass,
                    .makeblock,
                    => return false,
                    .leave => returns += 1,
                    .throw => |t| switch (t.kind) {
                        .@"return" => if (!is_block) return false,
                        // Leaves a frame the splice is about to take away.
                        .@"break" => return false,
                    },
                    inline .call, .callself => |c| if (c.flags.super or c.flags.has_forward) return false,
                    // Frame reads the splice replaces, and ordinary instructions.
                    .alen, .aset, .aget, .hset, .hget, .cset, .cget, .eql, .checkblock, .blockself, .invokeblock, .invokebuiltin, .allocate, .add, .sub, .mul, .div, .saturating_add, .fixsign, .getparam, .get_ep, .getlocal, .setlocal, .get_global, .set_global, .getiv, .setiv, .getselfiv, .setselfiv, .setclassiv, .get_constant, .set_constant, .loadi, .loadfloat, .loadstr, .loadbig, .loadencoding, .loadregexp, .loadarray, .loadrange, .toregexp, .dup, .anytostring, .concatstring, .loadsym, .loadnil, .loadtrue, .loadfalse, .loadfrozencore, .loadrootcbase, .loadcref, .loadself, .loadblock, .block_given, .new_hash, .new_array, .newrange, .phi, .tst, .istype, .isbuiltin, .bindtype, .guardtype, .demote, .checktype, .checkcmp, .checkenc, .checkdecl, .getboundtype, .getselfboundtype, .gte, .gt, .lte, .lt, .not, .intern, .jump, .cond, .getclassiv => {},
                }
            }
        }
        // One that never returns leaves nothing to continue from.
        return returns != 0;
    }

    const LiveBlocks = std.StaticBitSet(max_inline_blocks);

    /// The callee's blocks a splice keeps, by `name`, which is the RPO position. One pass
    /// suffices: only a back edge reaches a block after its source, and its target was reached first.
    fn liveBlocks(callee: *const Function, has_block: ?bool) LiveBlocks {
        var live: LiveBlocks = .empty;
        live.set(0);
        for (callee.blocks) |bb| {
            if (!live.isSet(bb.name)) continue;
            const term = bb.finishInsn().?;
            if (term.data == .cond) if (knownTruth(term.data.cond.condition, has_block)) |t| {
                live.set((if (t) term.data.cond.truthy else term.data.cond.falsy).name);
                continue;
            };
            for (bb.successors()) |s| if (s) |succ| live.set(succ.name);
        }
        return live;
    }

    /// The truth of `insn` as a condition once the splice fixes `block_given`, if that settles it.
    fn knownTruth(insn: *Insn, has_block: ?bool) ?bool {
        return switch (insn.resolve().data) {
            .block_given => has_block,
            .loadtrue => true,
            .loadfalse, .loadnil => false,
            .tst => |x| knownTruth(x.in, has_block),
            // The identity, whatever it proves.
            .guardtype => |x| knownTruth(x.in, has_block),
            .demote => |x| knownTruth(x.in, has_block),
            .not => |x| if (knownTruth(x.in, has_block)) |t| !t else null,
            else => null,
        };
    }

    pub fn envSize(self: *const Function) u16 {
        return if (self.locals_in_env) @intCast(self.locals.len) else 0;
    }

    pub fn getName(self: *Function) []const u8 {
        return self.name;
    }

    pub fn depthFirstIterator(self: *Function, alloc: std.mem.Allocator) !BasicBlock.DepthFirstIterator {
        return try self.head.depthFirstIterator(alloc, self.block_names);
    }

    /// `mem` owns both levels of `map`; the keys borrow from the HIR.
    pub fn gatherMethods(self: *Function, mem: std.mem.Allocator, map: *ClassTable) !void {
        try self.gatherClass(mem, null, map);
    }

    pub const FunctionTable = std.StringHashMapUnmanaged(*Function);
    pub const ClassTable = std.StringHashMapUnmanaged(*FunctionTable);

    // An explicit error set: an inferred one cannot close over its own recursion.
    fn gatherClass(self: *Function, mem: std.mem.Allocator, parent: ?[]const u8, map: *ClassTable) error{OutOfMemory}!void {
        for (self.blocks) |bb| {
            var insni = bb.instructionIter(.{});
            while (insni.next()) |insn| {
                switch (insn.data) {
                    .define_module => |node| {
                        const alloc = self.arena.allocator();
                        const nn = if (parent) |n|
                            try std.fmt.allocPrint(alloc, "{s}::{s}", .{ n, node.name })
                        else
                            try alloc.dupe(u8, node.name);

                        try node.func.gatherClass(mem, nn, map);
                    },
                    .define_class => |node| {
                        const alloc = self.arena.allocator();
                        const nn = if (parent) |n|
                            try std.fmt.allocPrint(alloc, "{s}::{s}", .{ n, node.name })
                        else
                            try alloc.dupe(u8, node.name);

                        try node.func.gatherClass(mem, nn, map);
                    },
                    .define_method => |node| {
                        if (parent) |n| { // don't bother with top level functions
                            const entry = try map.getOrPut(mem, n);
                            if (!entry.found_existing) {
                                errdefer map.removeByPtr(entry.key_ptr);
                                entry.value_ptr.* = try mem.create(FunctionTable);
                                entry.value_ptr.*.* = .empty;
                            }
                            try entry.value_ptr.*.put(mem, node.name, node.func);
                        }
                    },
                    else => {},
                }
            }
        }
    }

    pub const CallSite = struct { id: ir.InstructionId, clobbers: ir.Instruction.Clobbers };

    pub const Intervals = struct {
        intervals: []Interval, // Live intervals
        call_sites: []const CallSite, // Instruction sites that clobber regs

        pub fn deinit(self: *Intervals, mem: std.mem.Allocator) void {
            for (self.intervals) |*iv| iv.deinit(mem);
            mem.free(self.intervals);
            mem.free(self.call_sites);
        }
    };

    /// Build live intervals with Wimmer's backward pass (paper Figure 4), using a
    /// precomputed global liveness fixpoint (`analyze`). The same walk collects
    /// the call sites the backend needs (see `Intervals`).
    pub fn buildIntervals(self: *Function, mem: std.mem.Allocator, info: *const FunctionInfo) !Intervals {
        const intervals = try mem.alloc(Interval, self.insn_count);
        errdefer mem.free(intervals);
        for (intervals, 0..) |*iv, i| iv.* = Interval.empty(i);

        var call_sites: std.ArrayList(CallSite) = .empty;
        errdefer call_sites.deinit(mem);

        var live = try BitMap.initEmpty(mem, self.insn_count);
        defer live.deinit(mem);

        const rpo = self.blocks;

        // for each block b in reverse RPO order
        var bi = rpo.len;
        while (bi > 0) {
            bi -= 1;
            const b = rpo[bi];
            live.unsetAll();
            // Union all successors
            for (b.allSuccessors()) |edge| {
                const succ = edge.block orelse continue;

                // live = union of successor.liveIn for each successor of b
                live.setUnion(info.liveIn(succ));

                // No value travels the exception edge, so a pad has no phi inputs
                // from here — and `b` is not in its predecessor list to index by.
                if (edge.kind == .exception_handler) continue;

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

                    const clobbers = op.data.clobbers();
                    if (clobbers != .none) {
                        std.debug.assert(op.alias == null);
                        try call_sites.append(mem, .{ .id = op.id, .clobbers = clobbers });
                    }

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

                        // a write is a use position too.
                        try intervals[id].addUse(mem, .{ .pos = id });
                    }

                    // for each input operand opd of op do
                    //   invervals[opd].addRange(b.from, op.id)
                    var it = op.data.inputIter();
                    while (it.next()) |opd| {
                        // Pessimistically add the range starting from
                        // the beginning of the block to the current location
                        try intervals[opd.id].addRange(mem, b.from, op.id);
                        live.set(opd.id);

                        // a read is a use position.
                        try intervals[opd.id].addUse(mem, .{ .pos = op.id });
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

            // No loop-header extension because we don't guarantee all loops
            // are in contiguous blocks at the moment (no "special RPO")
        }

        // Ranges were discovered in descending order (reverse block walk); flip
        // each interval so consumers see ascending. Use positions come off the
        // same walk, so they need the same flip.
        for (intervals) |*iv| {
            std.mem.reverse(Interval.Range, iv.ranges.items);
            std.mem.reverse(Interval.UsePos, iv.uses.items);
        }

        return .{
            .intervals = intervals,
            .call_sites = try call_sites.toOwnedSlice(mem),
        };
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

    pub const FunctionInfo = struct {
        mem: std.mem.Allocator,
        block_infos: []BlockInfo,

        /// An all-empty FunctionInfo, one BlockInfo per block. `buildIntervals` fills
        /// the `live_in` sets on its single backward pass; `analyze` fills all
        /// three via the global fixpoint.
        pub fn initEmpty(mem: std.mem.Allocator, num_blocks: usize, insn_count: u64) !FunctionInfo {
            const block_infos = try mem.alloc(BlockInfo, num_blocks);
            errdefer mem.free(block_infos);
            for (block_infos, 0..) |*bi, i| {
                errdefer for (block_infos[0..i]) |*p| p.deinit(mem);
                bi.* = try BlockInfo.initEmpty(mem, insn_count);
            }
            return .{ .mem = mem, .block_infos = block_infos };
        }

        /// The block's info, keyed by its name.
        pub fn get(self: *const FunctionInfo, block: *BasicBlock) *const BlockInfo {
            return &self.block_infos[block.name];
        }

        /// Convenience: the block's live-in set.
        pub fn liveIn(self: *const FunctionInfo, block: *BasicBlock) BitMap {
            return self.get(block).live_in;
        }

        pub fn deinit(self: *FunctionInfo) void {
            for (self.block_infos) |*bi| bi.deinit(self.mem);
            self.mem.free(self.block_infos);
        }
    };

    pub fn analyze(self: *Function, mem: std.mem.Allocator) !FunctionInfo {
        const block_infos = try self.analyzeLiveness(mem, self.insn_count);
        return .{ .mem = mem, .block_infos = block_infos };
    }

    fn analyzeLiveness(self: *Function, mem: std.mem.Allocator, insn_count: u64) ![]BlockInfo {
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

        for (block_infos) |*bi| bi.kill_set.toggleAll();
        defer for (block_infos) |*bi| bi.kill_set.toggleAll();

        var changed: bool = true;

        var block_live = try BitMap.initEmpty(mem, insn_count);
        defer block_live.deinit(mem);

        while (changed) {
            changed = false;
            var rpo_idx = rpo.len;
            while (rpo_idx > 0) {
                rpo_idx -= 1;
                const block = rpo[rpo_idx];
                const bi = &block_infos[block.name];
                block_live.unsetAll();

                for (block.allSuccessors()) |edge| {
                    const succ = edge.block orelse continue;
                    block_live.setUnion(block_infos[succ.name].live_in);

                    // See the matching skip in `buildIntervals`.
                    if (edge.kind == .exception_handler) continue;

                    const idx = succ.predIndexOf(block);
                    var it = succ.phiIter();
                    while (it.next()) |insn| {
                        std.debug.assert(insn.alias == null);
                        block_live.set(insn.data.phi.params.items[idx].id);
                    }
                }
                block_live.setUnion(bi.gen_set);
                block_live.setIntersection(bi.kill_set);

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

    pub fn linearize(self: *Function, mem: std.mem.Allocator) ![]const *Insn {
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

    pub fn blockList(self: *Function) []const *BasicBlock {
        return self.blocks;
    }

    pub fn blockCount(self: *Function) usize {
        return self.blocks.len;
    }

    pub fn deinit(self: *Function) void {
        for (self.children) |child| child.deinit();
        self.mem.free(self.children);
        for (self.spliced) |child| child.deinit();
        self.mem.free(self.spliced);

        // After the children, which borrow it.
        if (self.owns_origins) {
            if (self.origins) |table| {
                table.deinit(self.mem);
                self.mem.destroy(table);
            }
        }

        for (self.pooled_names) |name| self.mem.free(name);
        self.mem.free(self.pooled_names);

        for (self.sym_procs) |name| self.mem.free(name);
        self.mem.free(self.sym_procs);

        for (self.blocks) |blk| {
            blk.deinit(self.mem);
        }
        self.mem.free(self.blocks);
        if (self.pass_log) |log| log.destroy(self.mem);
        self.arena.deinit();
        self.mem.destroy(self);
    }
};

pub const CompileError = error{
    EmptyInstructionSequence,
};

fn buildCFG(mem: std.mem.Allocator, scope: *Scope) !*Function {
    return try scope.cfg(mem);
}

test "dispatchArity follows CRuby's signed convention" {
    // Shapes the compiler cannot place yet are here too: `Arity` is the single source
    // of truth for the number, so the convention is worth pinning on its own.
    const cases = [_]struct { ar: Arity, want: i8 }{
        .{ .ar = .{}, .want = 0 },
        .{ .ar = .{ .required = 2 }, .want = 2 },
        .{ .ar = .{ .required = 1, .optional = 1 }, .want = -2 },
        .{ .ar = .{ .has_rest = true }, .want = -1 },
        // Every keyword counts as the one hash CRuby counts it as.
        .{ .ar = .{ .kw_required = 2 }, .want = 1 },
        .{ .ar = .{ .kw_required = 1, .kw_optional = 1 }, .want = 1 },
        // No keyword is demanded, so the hash itself is optional and the count a range.
        .{ .ar = .{ .kw_optional = 1 }, .want = -1 },
        .{ .ar = .{ .required = 1, .kw_optional = 1 }, .want = -2 },
        // `def z(x, y = 1, a:)`: the range's lower bound counts the keyword hash too.
        .{ .ar = .{ .required = 1, .optional = 1, .kw_required = 1 }, .want = -3 },
    };
    for (cases) |k| try std.testing.expectEqual(k.want, k.ar.dispatchArity());
}

test "basic block one instruction" {
    const scope = try Scope.init(std.testing.allocator, 0, "empty", null, &.{});
    // No `defer scope.deinit()` — cfg.deinit below cascades into scope.

    const val = try scope.pushLoadi(123);
    _ = try scope.pushLeave(val); // auto-fills the block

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

    const cfg = try compileScope(allocator, "test", "5 + 7");
    defer cfg.deinit();

    const bb = cfg.head;
    // `5 + 7` never reads self, so DCE drops the `getparam 0` that used to lead
    // the entry block; the first surviving instruction is `loadi 5`.
    const start_type: ir.InstructionName = bb.startInsn().?.data;
    try std.testing.expectEqual(ir.InstructionName.loadi, start_type);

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
    var info = try f.cfg.analyze(mem);
    defer info.deinit();
    var built = try f.cfg.buildIntervals(mem, &info);
    defer built.deinit(mem);
    const intervals = built.intervals;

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

    // r10: def → live through the loop → last use in exit (a + acc). With
    // fixpoint seeding, `a` is live-in to every loop block, so the per-block
    // ranges abut and merge into one contiguous range (no seam).
    try expectRanges(intervals, f.a, &.{.{ .from = 18, .to = 52 }});
    // r11: def → dies on the entry→header edge (acc phi seed).
    try expectRanges(intervals, f.b, &.{.{ .from = 20, .to = 26 }});
    // r12: header phi, last body use at 42, dead through the body tail, revived at
    // the exit use (52) — the one value with a real lifetime hole [42, 50).
    try expectRanges(intervals, f.acc, &.{ .{ .from = 26, .to = 42 }, .{ .from = 50, .to = 52 } });
    // r13: header phi → last body use (n - 1); no post-loop use, so no hole.
    try expectRanges(intervals, f.n, &.{.{ .from = 26, .to = 46 }});
    // r14: body def → back edge (body.to).
    try expectRanges(intervals, f.acc_next, &.{.{ .from = 42, .to = 50 }});
    // r15: body def → back edge (body.to).
    try expectRanges(intervals, f.n_next, &.{.{ .from = 46, .to = 50 }});
}

test "build intervals records use positions" {
    const mem = std.testing.allocator;
    const f = try buildFunc(mem);
    defer f.cfg.deinit();
    var info = try f.cfg.analyze(mem);
    defer info.deinit();
    var built = try f.cfg.buildIntervals(mem, &info);
    defer built.deinit(mem);
    const intervals = built.intervals;

    const expectUses = struct {
        fn u(ivs: []const Interval, insn: *Insn, expected: []const u64) !void {
            const got = ivs[insn.resolve().id].uses.items;
            try std.testing.expectEqual(expected.len, got.len);
            for (expected, got) |e, g| try std.testing.expectEqual(e, g.pos);
        }
    }.u;

    // r10: written by getparam at 18, read by `a + acc` at 52.
    try expectUses(intervals, f.a, &.{ 18, 52 });
    // r11: written at 20, and thereafter only feeds the `n` phi. Phi inputs get
    // no use position, so 20 is the whole list even though the interval runs to 26.
    try expectUses(intervals, f.b, &.{20});
    // r12: header phi, so no write position — read in the body (`acc * n`) and
    // again in the exit (`a + acc`). The gap between them is the lifetime hole.
    try expectUses(intervals, f.acc, &.{ 42, 52 });
    // r13: header phi, read by the loop condition and twice in the body.
    try expectUses(intervals, f.n, &.{ 34, 42, 46 });
    // r14/r15: written in the body, then only feed back-edge phis.
    try expectUses(intervals, f.acc_next, &.{42});
    try expectUses(intervals, f.n_next, &.{46});

    // Ascending after the flip, and Figure 5's two accessors agree with the list.
    for (intervals) |*iv| {
        var prev: u64 = 0;
        for (iv.uses.items) |use| {
            try std.testing.expect(use.pos >= prev);
            prev = use.pos;
        }
        if (iv.uses.items.len == 0) continue;
        try std.testing.expectEqual(iv.uses.items[0].pos, iv.firstUse().?);
        // Nothing is used after the last position, so the spill heuristic sees
        // "never used again".
        try std.testing.expectEqual(
            @as(u64, std.math.maxInt(u64)),
            iv.nextUseAfter(prev + 1),
        );
    }

    // r13's uses straddle r12's hole, so this walks past the first entry.
    try std.testing.expectEqual(42, intervals[f.n.resolve().id].nextUseAfter(35));
    // A use sitting exactly on the query position counts as "next".
    try std.testing.expectEqual(42, intervals[f.n.resolve().id].nextUseAfter(42));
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

    const cfg = try compileScope(allocator, "test",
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
    // After simplify the `next`-if empty block is threaded away and straight-line
    // blocks combine: entry, header, exit, body, puts.
    try std.testing.expectEqual(5, blocks.len);

    // Only the header (block 1) is a loop header; the body and the `puts` block
    // both close back edges onto it, and everything else is acyclic.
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

    const cfg = try compileScope(allocator, "test",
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
    const cfg = try compileScope(allocator, "test", code);
    defer cfg.deinit();

    const insn = (try findInsn(cfg, ir.InstructionName.define_method)).?;
    _ = insn.data.define_method.func;
}

test "jumps targets get predecessors" {
    const allocator = std.testing.allocator;

    const code =
        \\ def foo y
        \\   if y < 3
        \\     y + 1
        \\   else
        \\     y + 4
        \\   end
        \\ end
    ;
    const cfg = try compileScope(allocator, "test", code);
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

    // A global read for the condition: this test is about the shape an
    // if-without-else builds, and a literal condition would let the type lattice
    // fold the diamond away before it could be looked at.
    const cfg = try compileScope(allocator, "test",
        \\ x = if $c then 1 end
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

    const outer_cfg = try compileScope(allocator, "test",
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
    // blockList is RPO. The `then` arm returns (leave); the `else` value (99)
    // flowed into the former if_exit's leave, so if_exit — a single-predecessor
    // block — was merged into the else arm. Both arms are now single-leave blocks
    // hanging directly off the entry's cond.
    const blocks = method_cfg.blockList();
    try std.testing.expectEqual(3, blocks.len);

    const entry_block = blocks[0];

    // Entry still splits into both branches — cond edges are eager, they
    // don't retroactively vanish just because one arm ended up terminating.
    try std.testing.expectEqual(
        ir.InstructionName.cond,
        @as(ir.InstructionName, entry_block.finishInsn().?.data),
    );
    try std.testing.expectEqual(0, entry_block.predecessors.items.len);

    // Each arm ends in a single `.leave` — no spurious jump appended after the
    // return, no second terminator — with the entry as its sole predecessor.
    for (blocks[1..]) |arm| {
        try std.testing.expectEqual(
            ir.InstructionName.leave,
            @as(ir.InstructionName, arm.finishInsn().?.data),
        );
        try std.testing.expectEqual(1, arm.predecessors.items.len);
        try std.testing.expectEqual(entry_block, arm.predecessors.items[0]);
    }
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

    const outer_cfg = try compileScope(allocator, "test",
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

    const outer_cfg = try compileScope(allocator, "test",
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

    const outer_cfg = try compileScope(allocator, "test",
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
    // The dead inner_if_exit is swept: both inner arms `return`, so nothing
    // reaches it. That leaves the outer merge with a single predecessor (the
    // outer else side), so `combine` folds the outer merge into the else block.
    // Five blocks survive (RPO order):
    //   0 entry           (outer `if x` cond)
    //   1 else+merge      (`3`, then the folded-away single-input phi → leave)
    //   2 outer_then      (inner `if y` cond)
    //   3 inner arm       (return, leave)
    //   4 inner arm       (return, leave)
    try std.testing.expectEqual(5, blocks.len);

    const entry_block = blocks[0];
    try std.testing.expectEqual(
        ir.InstructionName.cond,
        @as(ir.InstructionName, entry_block.finishInsn().?.data),
    );

    // The whole diamond collapsed to a tree: every merge was either swept
    // (dead inner exit) or folded into its sole predecessor (outer exit), so
    // no surviving block has more than one predecessor...
    for (blocks) |b| {
        try std.testing.expect(b.predecessors.items.len <= 1);
        // ...and no live phi remains anywhere.
        var phis = b.phiIter();
        try std.testing.expectEqual(@as(?*Insn, null), phis.next());
    }

    // Three blocks end in `.leave`: the two inner returns and the outer
    // else-value block (the folded merge).
    var leaves: usize = 0;
    for (blocks) |b| {
        if (b.finishInsn().?.data == .leave) leaves += 1;
    }
    try std.testing.expectEqual(3, leaves);
}

// Regular `while`: `next` jumps to the loop header (the block that
// evaluates the condition), so on the next iteration the predicate runs
// again. After simplify, the `next`'s own block — a bare `jump header` — is
// threaded away, so the body's `i == 5` cond branches straight to the header
// on the taken-`next` path. Likewise the empty `next-if else` block is
// threaded into the `puts` block. RPO block ordering:
//   0 entry            (i = 10, jump header)
//   1 header           ← 3 preds: entry, `puts` tail, body's `next` edge
//   2 exit             (leave)
//   3 body             (i -= 1, then `i == 5` cond)
//   4 puts             (puts i, jump header)
test "next jumps to the loop header" {
    const allocator = std.testing.allocator;

    const cfg = try compileScope(allocator, "test",
        \\ i = 10
        \\ while i > 0
        \\   i -= 1
        \\   next if i == 5
        \\   puts i
        \\ end
    );
    defer cfg.deinit();

    const blocks = cfg.blockList();
    try std.testing.expectEqual(5, blocks.len);

    const header = blocks[1];
    const body = blocks[3];
    const puts_block = blocks[4];

    // Header receives 3 edges: pre-loop, the `puts` tail, and the `next` edge
    // (now a direct back-edge from the body's cond).
    try std.testing.expectEqual(3, header.predecessors.items.len);

    // The body ends in the `i == 5` cond; one of its targets is the header —
    // that's the threaded-away `next` jumping straight back to re-test the
    // loop predicate.
    try std.testing.expectEqual(
        ir.InstructionName.cond,
        @as(ir.InstructionName, body.finishInsn().?.data),
    );
    const body_cond = body.finishInsn().?.data.cond;
    try std.testing.expect(body_cond.truthy == header or body_cond.falsy == header);

    // `puts i` lives in the puts block (reached only when `next` wasn't
    // taken), NOT in the body block.
    var found_puts_in_body = false;
    var body_iter = body.instructionIter(.{});
    while (body_iter.next()) |insn| {
        if (std.mem.eql(u8, insn.data.callName() orelse "", "puts")) {
            found_puts_in_body = true;
        }
    }
    try std.testing.expect(!found_puts_in_body);

    var found_puts = false;
    var puts_iter = puts_block.instructionIter(.{});
    while (puts_iter.next()) |insn| {
        if (std.mem.eql(u8, insn.data.callName() orelse "", "puts")) {
            found_puts = true;
        }
    }
    try std.testing.expect(found_puts);

    // The puts block loops back to the header.
    try std.testing.expectEqual(
        ir.InstructionName.jump,
        @as(ir.InstructionName, puts_block.finishInsn().?.data),
    );
    try std.testing.expectEqual(header, puts_block.finishInsn().?.data.jump.target);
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
// The point of lowering `saturating_succ` to an instruction rather
// than a table entry is that no dispatch survives compilation — that is what user
// code cannot reach in to redefine. Asserted as the absence of `call` and
// `invokebuiltin` rather than against a golden listing, because the absence *is*
// the property.
// `String#length` is annotated `() -> Integer` in `string.rb` and implemented in
// Zig, so the annotation is the only thing that can type this call — unlike
// `Array#length`, there is no `alen` instruction to fold it into and read a type
// off. Asserted through the fold it enables rather than by reading the lattice,
// so it covers the whole path: the comment, `tool/gentypes/main.zig`, the
// generated module, and `ReturnTable`.
// An `@rbs self:` annotation naming an immediate. This is what the old
// `Layout`-keyed guard could not express at all: `rb_class_layout` held only
// Array/String/Hash, because a fixnum has no object header to carry a layout.
/// What `findCallee` returns for the first call named `name` in `caller`.
fn testFindCallee(mem: std.mem.Allocator, map: *const Function.ClassTable, nesting: []const u8, caller: *Function, name: []const u8) !?*Function {
    var types: ?[]const TypeSet = try type_lattice.analyze(mem, caller.blocks, caller.insn_count, type_lattice.builtin_return_types, caller.binding());
    defer if (types) |t| mem.free(t);
    for (caller.blocks) |bb| {
        var it = bb.instructionIter(.{});
        while (it.next()) |insn| {
            if (std.mem.eql(u8, insn.data.callName() orelse "", name)) return caller.findCallee(map, nesting, insn, &types);
        }
    }
    return error.TestUnexpectedResult;
}

test "findCallee: a call on a known receiver reaches a small builtin, with a literal block or none" {
    const allocator = std.testing.allocator;

    const cfg = try compileBuiltinScope(allocator, "<inline:test>",
        \\ class Array
        \\   def each
        \\     i = 0
        \\     until i >= length
        \\       yield self[i]
        \\       i = i.succ
        \\     end
        \\     self
        \\   end
        \\
        \\   def opt(a = 1)
        \\     a
        \\   end
        \\ end
        \\
        \\ class Hash
        \\   def with_block
        \\     [1].each { |x| x }
        \\   end
        \\
        \\   def without_block
        \\     [1].each
        \\   end
        \\
        \\   def optional
        \\     [1].opt
        \\   end
        \\
        \\   def unknown(x)
        \\     x.each
        \\   end
        \\ end
    );
    defer cfg.deinit();

    var map: Function.ClassTable = .empty;
    defer {
        var it = map.valueIterator();
        while (it.next()) |methods| {
            methods.*.deinit(allocator);
            allocator.destroy(methods.*);
        }
        map.deinit(allocator);
    }
    try cfg.gatherMethods(allocator, &map);

    const each = map.get("Array").?.get("each").?;
    const hash = map.get("Hash").?;

    try std.testing.expectEqual(each, try testFindCallee(allocator, &map, "Hash", hash.get("with_block").?, "each"));
    try std.testing.expectEqual(each, try testFindCallee(allocator, &map, "Hash", hash.get("without_block").?, "each"));
    // An optional parameter needs `param_given`, which reads the frame.
    try std.testing.expectEqual(null, try testFindCallee(allocator, &map, "Hash", hash.get("optional").?, "opt"));
    // Nothing proves what `x` is.
    try std.testing.expectEqual(null, try testFindCallee(allocator, &map, "Hash", hash.get("unknown").?, "each"));
}

test "findCallee: a block shares its def's self type; a callee's live cref must match the caller's" {
    const allocator = std.testing.allocator;

    // `coerce_to_hash` is the real builtin's name: the return table comes from
    // the builtins' annotations, not this source.
    const cfg = try compileBuiltinScope(allocator, "<inline:test>",
        \\ class Hash
        \\   def each
        \\     raise LocalJumpError unless block_given?
        \\     yield 1
        \\     self
        \\   end
        \\
        \\   def coerce_to_hash(x)
        \\     x
        \\   end
        \\
        \\   def merge_like
        \\     [1].each { |x| coerce_to_hash(x).each { |y| y } }
        \\   end
        \\
        \\   def const_user
        \\     LocalJumpError
        \\   end
        \\
        \\   def uses_const
        \\     {}.const_user
        \\   end
        \\ end
        \\
        \\ class Array
        \\   def with_block
        \\     {}.each { |y| y }
        \\   end
        \\
        \\   def without_block
        \\     {}.each
        \\   end
        \\
        \\   def uses_const
        \\     {}.const_user
        \\   end
        \\ end
    );
    defer cfg.deinit();

    var map: Function.ClassTable = .empty;
    defer {
        var it = map.valueIterator();
        while (it.next()) |methods| {
            methods.*.deinit(allocator);
            allocator.destroy(methods.*);
        }
        map.deinit(allocator);
    }
    try cfg.gatherMethods(allocator, &map);

    const hash = map.get("Hash").?;
    const block = hash.get("merge_like").?.children[0];
    try std.testing.expectEqual(hash.get("each").?, try testFindCallee(allocator, &map, "Hash", block, "each"));

    // With a block the `raise LocalJumpError` path is dead, so its cref never matters.
    const array = map.get("Array").?;
    try std.testing.expectEqual(hash.get("each").?, try testFindCallee(allocator, &map, "Array", array.get("with_block").?, "each"));
    // Without one it runs, and the constant would resolve through `Array`, not `Hash`.
    try std.testing.expectEqual(null, try testFindCallee(allocator, &map, "Array", array.get("without_block").?, "each"));

    // A constant on every path: fine from the same nesting only.
    const const_user = hash.get("const_user").?;
    try std.testing.expectEqual(const_user, try testFindCallee(allocator, &map, "Hash", hash.get("uses_const").?, "const_user"));
    try std.testing.expectEqual(null, try testFindCallee(allocator, &map, "Array", array.get("uses_const").?, "const_user"));
}

fn countCallsTo(cfg: *Function, name: []const u8) usize {
    var total: usize = 0;
    for (cfg.blockList()) |block| {
        var it = block.instructionIter(.{});
        while (it.next()) |insn| {
            if (insn.alias == null and std.mem.eql(u8, insn.data.callName() orelse "", name)) total += 1;
        }
    }
    return total;
}

test "tryInline splices builtins and their literal blocks into one function, and a two-return callee through a phi" {
    const allocator = std.testing.allocator;

    const cfg = try compileBuiltinScope(allocator, "<inline:test>",
        \\ class Array
        \\   def each
        \\     i = 0
        \\     until i >= length
        \\       yield self[i]
        \\       i = i.succ
        \\     end
        \\     self
        \\   end
        \\ end
        \\
        \\ class Hash
        \\   def each
        \\     raise LocalJumpError unless block_given?
        \\     yield 1
        \\     self
        \\   end
        \\
        \\   def pick(x)
        \\     return 1 if x
        \\     2
        \\   end
        \\
        \\   def merge_like
        \\     [1].each { |x| {}.each { |y| y } }
        \\   end
        \\
        \\   def picks(x)
        \\     pick(x)
        \\   end
        \\ end
    );
    defer cfg.deinit();

    var map: Function.ClassTable = .empty;
    defer {
        var it = map.valueIterator();
        while (it.next()) |methods| {
            methods.*.deinit(allocator);
            allocator.destroy(methods.*);
        }
        map.deinit(allocator);
    }
    try cfg.gatherMethods(allocator, &map);

    var classes = map.iterator();
    while (classes.next()) |class| {
        var methods = class.value_ptr.*.valueIterator();
        while (methods.next()) |method| try method.*.tryInline(&map, class.key_ptr.*);
    }

    const hash = map.get("Hash").?;
    const merge_like = hash.get("merge_like").?;
    try std.testing.expectEqual(0, countCallsTo(merge_like, "each"));
    // Both blocks ran where they were made, so nothing makes or invokes one, and
    // the outer block's env, which only the inner one read, is gone too.
    try std.testing.expectEqual(0, countInsnsOf(merge_like, .invokeblock));
    try std.testing.expectEqual(0, countInsnsOf(merge_like, .makeblock));
    try std.testing.expectEqual(0, merge_like.children.len);
    try std.testing.expect(!merge_like.locals_in_env);

    const picks = hash.get("picks").?;
    try std.testing.expectEqual(0, countCallsTo(picks, "pick"));
    try std.testing.expectEqual(1, countInsnsOf(picks, .phi));
}

test "a spliced block's writes to its creator's locals become SSA values, and its `return` leaves the creator" {
    const allocator = std.testing.allocator;

    const cfg = try compileBuiltinScope(allocator, "<inline-block:test>",
        \\ class Array
        \\   def each
        \\     i = 0
        \\     until i >= length
        \\       yield self[i]
        \\       i = i.succ
        \\     end
        \\     self
        \\   end
        \\
        \\   def total
        \\     sum = 0
        \\     each { |x| sum = sum + x }
        \\     sum
        \\   end
        \\
        \\   def first_truthy
        \\     each { |x| return x if x }
        \\     nil
        \\   end
        \\ end
    );
    defer cfg.deinit();

    var map: Function.ClassTable = .empty;
    defer {
        var it = map.valueIterator();
        while (it.next()) |methods| {
            methods.*.deinit(allocator);
            allocator.destroy(methods.*);
        }
        map.deinit(allocator);
    }
    try cfg.gatherMethods(allocator, &map);
    var methods = map.get("Array").?.valueIterator();
    while (methods.next()) |method| try method.*.tryInline(&map, "Array");

    const array = map.get("Array").?;
    for ([_][]const u8{ "total", "first_truthy" }) |name| {
        const f = array.get(name).?;
        try std.testing.expectEqual(0, countCallsTo(f, "each"));
        try std.testing.expectEqual(0, countInsnsOf(f, .invokeblock));
        try std.testing.expectEqual(0, f.children.len);
        try std.testing.expectEqual(0, countInsnsOf(f, .getlocal));
        try std.testing.expectEqual(0, countInsnsOf(f, .setlocal));
        try std.testing.expect(!f.locals_in_env);
    }
    // `sum` threads through the loop as a phi.
    try std.testing.expect(countInsnsOf(array.get("total").?, .phi) > 0);
    // The block's `return` became a plain one, beside the method's own end.
    const first = array.get("first_truthy").?;
    try std.testing.expectEqual(0, countInsnsOf(first, .throw));
    try std.testing.expectEqual(2, countInsnsOf(first, .leave));
}

test "a primitive's return type, narrowed by a truthy branch, folds a call only that branch reaches" {
    const allocator = std.testing.allocator;

    // `rb_hash_entry_next` returns a fixnum or nil, so only inside the `if` is `at` a fixnum.
    const cfg = try compileBuiltinScope(allocator, "<narrow:test>",
        \\ class Hash
        \\   def walk
        \\     at = Primitive.rb_hash_entry_next(self, 0, 0, 0)
        \\     return at.succ if at
        \\     at.succ
        \\   end
        \\ end
    );
    defer cfg.deinit();

    var map: Function.ClassTable = .empty;
    defer {
        var it = map.valueIterator();
        while (it.next()) |methods| {
            methods.*.deinit(allocator);
            allocator.destroy(methods.*);
        }
        map.deinit(allocator);
    }
    try cfg.gatherMethods(allocator, &map);

    const walk = map.get("Hash").?.get("walk").?;
    try std.testing.expectEqual(1, countInsnsOf(walk, .add));
    // The one after the `if` still sees nil, so it keeps its dispatch.
    try std.testing.expectEqual(1, countCallsTo(walk, "succ"));
}

test "`[]` on a proven Hash folds to hget, and on a proven Array with a Fixnum to aget" {
    const allocator = std.testing.allocator;

    const cfg = try compileBuiltinScope(allocator, "<index:test>",
        \\ class Hash
        \\   def at(k)
        \\     self[k]
        \\   end
        \\ end
        \\
        \\ class Array
        \\   def at(k)
        \\     self[0]
        \\   end
        \\
        \\   def at_any(k)
        \\     self[k]
        \\   end
        \\ end
    );
    defer cfg.deinit();

    var map: Function.ClassTable = .empty;
    defer {
        var it = map.valueIterator();
        while (it.next()) |methods| {
            methods.*.deinit(allocator);
            allocator.destroy(methods.*);
        }
        map.deinit(allocator);
    }
    try cfg.gatherMethods(allocator, &map);

    const hash_at = map.get("Hash").?.get("at").?;
    try std.testing.expectEqual(1, countInsnsOf(hash_at, .hget));
    try std.testing.expectEqual(0, countCallsTo(hash_at, "[]"));

    const array_at = map.get("Array").?.get("at").?;
    try std.testing.expectEqual(1, countInsnsOf(array_at, .aget));
    try std.testing.expectEqual(0, countInsnsOf(array_at, .hget));
    // An index of unknown type could be a Range, so it keeps its dispatch.
    try std.testing.expectEqual(1, countCallsTo(map.get("Array").?.get("at_any").?, "[]"));
}

test "an index with an explicit receiver is a cget, which trusted code folds once the types are proven" {
    const allocator = std.testing.allocator;

    const src =
        \\ class Object
        \\   def picks(x, k)
        \\     a = [1, 2]
        \\     h = {}
        \\     a[0] = k
        \\     [a[0], h[k], x[k]]
        \\   end
        \\ end
    ;

    var map: Function.ClassTable = .empty;
    defer {
        var it = map.valueIterator();
        while (it.next()) |methods| {
            methods.*.deinit(allocator);
            allocator.destroy(methods.*);
        }
        map.deinit(allocator);
    }

    const trusted = try compileBuiltinScope(allocator, "<cget:test>", src);
    defer trusted.deinit();
    try trusted.gatherMethods(allocator, &map);
    const picks = map.get("Object").?.get("picks").?;
    try std.testing.expectEqual(1, countInsnsOf(picks, .aget));
    try std.testing.expectEqual(1, countInsnsOf(picks, .hget));
    // `x` could be anything. A store keeps the frozen check `Array#[]=` makes.
    try std.testing.expectEqual(1, countInsnsOf(picks, .cget));
    try std.testing.expectEqual(1, countInsnsOf(picks, .cset));
    try std.testing.expectEqual(0, countCallsTo(picks, "[]"));
    try std.testing.expectEqual(0, countCallsTo(picks, "[]="));

    // Untrusted code may have redefined `Array#[]`, so nothing folds.
    const untrusted = try compileScope(allocator, "<cget:test>", src);
    defer untrusted.deinit();
    var plain: Function.ClassTable = .empty;
    defer {
        var it = plain.valueIterator();
        while (it.next()) |methods| {
            methods.*.deinit(allocator);
            allocator.destroy(methods.*);
        }
        plain.deinit(allocator);
    }
    try untrusted.gatherMethods(allocator, &plain);
    const user = plain.get("Object").?.get("picks").?;
    try std.testing.expectEqual(3, countInsnsOf(user, .cget));
    try std.testing.expectEqual(0, countInsnsOf(user, .aget));
}

fn selfTypeOf(f: *Function, name: []const u8) !TypeSet {
    if (std.mem.eql(u8, f.name, name)) return f.self_guard;
    for (f.children) |child| if (selfTypeOf(child, name)) |types| return types else |_| {};
    return error.TestUnexpectedResult;
}

fn selfClassOf(f: *Function, name: []const u8) !?[]const u8 {
    return (try selfTypeOf(f, name)).className();
}

test "a def knows its self's class by where it is written, except inside a block" {
    const allocator = std.testing.allocator;

    // A block can land its `def`s anywhere, so those get no class.
    const cfg = try compileScope(allocator, "<test>",
        \\ class Foo
        \\   def a = b
        \\   def setup(obj)
        \\     Bar.class_eval do
        \\       def x = y
        \\     end
        \\   end
        \\   P = Struct.new(:x) do
        \\     def norm = x
        \\   end
        \\   class Inner
        \\     def i = j
        \\   end
        \\ end
    );
    defer cfg.deinit();

    try std.testing.expectEqualStrings("Foo", (try selfClassOf(cfg, "a")).?);
    try std.testing.expectEqualStrings("Foo::Inner", (try selfClassOf(cfg, "i")).?);
    try std.testing.expectEqual(null, try selfClassOf(cfg, "x"));
    try std.testing.expectEqual(null, try selfClassOf(cfg, "norm"));
}

test "a builtin's self has a class's layout only under that class's own name" {
    const allocator = std.testing.allocator;

    const cfg = try compileBuiltinScope(allocator, "<test>",
        \\ class String
        \\   def loud = upcase
        \\ end
        \\ module Liquid
        \\   class String
        \\     def shout = upcase
        \\   end
        \\ end
    );
    defer cfg.deinit();

    try std.testing.expect((try selfTypeOf(cfg, "loud")).isOnly(.string));
    const shout = try selfTypeOf(cfg, "shout");
    try std.testing.expectEqualStrings("Liquid::String", shout.className().?);
    try std.testing.expect(shout.hasEveryAtom());
}

test "a self annotation on an immediate proves a fold the receiver needs" {
    const allocator = std.testing.allocator;

    // `succ` folds only when the receiver is proven `.fixnum`, and the only
    // thing that can prove it here is the annotation. This is what the old
    // `Layout`-keyed guard could not express at all: `rb_class_layout` held
    // Array/String/Hash, because a fixnum has no header to carry a layout.
    const cfg = try compileBuiltinScope(allocator, "<rbs:test>",
        \\ # @rbs self: fix
        \\ def next_one
        \\   self.succ
        \\ end
    );
    defer cfg.deinit();

    // The annotation guards the method's own `self`, so the guard and the fold
    // it enables live in the `def`'s scope, not the program's.
    const body = cfg.children[0];

    var guards: usize = 0;
    var adds: usize = 0;
    var calls: usize = 0;
    for (body.blockList()) |b| {
        var iter = b.instructionIter(.{});
        while (iter.next()) |insn| {
            switch (insn.data) {
                .guardtype => |x| {
                    guards += 1;
                    try std.testing.expect(x.types.isOnly(.fixnum));
                },
                .add => adds += 1,
                .call, .callself => calls += 1,
                else => {},
            }
        }
    }

    try std.testing.expectEqual(1, guards);
    try std.testing.expectEqual(1, adds);
    // A surviving dispatch would mean the immediate never reached the lattice.
    try std.testing.expectEqual(0, calls);
}

test "an RBS annotation types a call no instruction could" {
    const allocator = std.testing.allocator;

    const cfg = try compileBuiltinScope(allocator, "<rbs:test>",
        \\ s = "hi"
        \\ s.length.succ
    );
    defer cfg.deinit();

    var adds: usize = 0;
    var calls: usize = 0;
    for (cfg.blockList()) |b| {
        var iter = b.instructionIter(.{});
        while (iter.next()) |insn| {
            switch (insn.data) {
                .add => adds += 1,
                .call, .callself => calls += 1,
                else => {},
            }
        }
    }

    // With `length` typed fixnum, `succ` becomes an add.
    try std.testing.expectEqual(1, adds);
    // The `length` dispatch itself stays: an annotation says what a method
    // returns, not how to compute it.
    try std.testing.expectEqual(1, calls);
}

test "a value the instruction builds itself has an exact class" {
    const allocator = std.testing.allocator;

    const cfg = try compileScope(allocator, "<exact:test>",
        \\ def f(x)
        \\   [[1], {}, "s", "#{x}", 1..x, 1..2, /r/, [*x]]
        \\ end
    );
    defer cfg.deinit();

    const body = cfg.children[0];
    const types = try type_lattice.analyze(allocator, body.blocks, body.insn_count, type_lattice.builtin_return_types, body.binding());
    defer allocator.free(types);

    var exact: usize = 0;
    for (body.blocks) |bb| {
        var it = bb.instructionIter(.{});
        while (it.next()) |insn| {
            const name = types[insn.id].exactClassName();
            switch (insn.data) {
                .new_array, .loadarray, .new_hash, .loadstr, .concatstring, .newrange, .loadrange, .loadregexp, .loadfrozencore => {
                    try std.testing.expect(name != null);
                    exact += 1;
                },
                // A copy has its source's class: exact for a literal's, not for an
                // interpolated value or the splat's operand.
                .dup => |d| try std.testing.expectEqual(types[d.in.resolve().id].exactClassName() != null, name != null),
                // `to_s` can return a subclass's instance.
                .anytostring => try std.testing.expect(name == null),
                else => {},
            }
        }
    }
    try std.testing.expect(exact >= 8);
}

test "user code binds its FrozenCore helper calls and nothing else" {
    const allocator = std.testing.allocator;

    const cfg = try compileScope(allocator, "<frozencore:test>",
        \\ def f(x, a)
        \\   case x
        \\   when *a then x.length
        \\   end
        \\ end
    );
    defer cfg.deinit();

    var bound: usize = 0;
    var unbound: usize = 0;
    for (cfg.children) |child| for (child.blockList()) |b| {
        var iter = b.instructionIter(.{});
        while (iter.next()) |insn| {
            if (insn.data != .call) continue;
            const static = insn.data.call.flags.static orelse {
                unbound += 1;
                continue;
            };
            try std.testing.expectEqualStrings("RubyVM::FrozenCore", static);
            bound += 1;
        }
    };

    try std.testing.expectEqual(1, bound);
    try std.testing.expectEqual(1, unbound);
}

test "a branch on an atom test narrows the value on both sides" {
    const allocator = std.testing.allocator;

    // `bytesize` answers a `fix` only on a proven String, and only a `fix` folds
    // `succ` to an add: the add is the narrowing showing through.
    const taken = try compileBuiltinScope(allocator, "<narrow:test>",
        \\ def f(x)
        \\   if x.is_a?(String) then x.bytesize.succ else 0 end
        \\ end
    );
    defer taken.deinit();
    try std.testing.expectEqual(1, countInsnsOf(taken.children[0], .add));

    // Not an Integer, out of String or Integer, leaves a String.
    const not_taken = try compileBuiltinScope(allocator, "<narrow:test>",
        \\ def f(c)
        \\   x = c ? "s" : 1
        \\   if x.is_a?(Integer) then 0 else x.bytesize.succ end
        \\ end
    );
    defer not_taken.deinit();
    try std.testing.expectEqual(1, countInsnsOf(not_taken.children[0], .add));
}

test "a failed truthiness test narrows the value to its falsy atoms" {
    const allocator = std.testing.allocator;

    // `rb_hash_entry_next` returns a fixnum or nil, so in the `else` `at` is nil
    // and the second test of it folds away.
    const cfg = try compileBuiltinScope(allocator, "<narrow:test>",
        \\ def f(h)
        \\   at = Primitive.rb_hash_entry_next(h, 0, 0, 0)
        \\   if at then 0 else (at ? 1 : 2) end
        \\ end
    );
    defer cfg.deinit();
    try std.testing.expectEqual(1, countInsnsOf(cfg.children[0], .cond));
}

test "a test of one ivar read narrows the later reads of it" {
    const allocator = std.testing.allocator;

    const cfg = try compileSealedScope(allocator, "<test>",
        \\ class Foo
        \\   #: Integer?
        \\   attr_reader :n
        \\
        \\   def foo
        \\     if @n then @n + 123 else 0 end
        \\   end
        \\ end
    );
    defer cfg.deinit();
    try std.testing.expectEqual(1, countInsnsOf(cfg.children[0].children[0], .add));
}

test "a declared return type an ivar read already proves leaves one guard" {
    const allocator = std.testing.allocator;

    const cfg = try compileSealedScope(allocator, "<test>",
        \\ class Foo
        \\   #: Integer?
        \\   attr_reader :n
        \\
        \\   #: () -> Integer?
        \\   def foo
        \\     @n
        \\   end
        \\ end
    );
    defer cfg.deinit();
    try std.testing.expectEqual(1, countInsnsOf(cfg.children[0].children[0], .guardtype));
}

test "saturating_succ lowers to a saturating_add with no dispatch left" {
    const allocator = std.testing.allocator;

    const cfg = try compileBuiltinScope(allocator, "<primitive:test>",
        \\ i = 0
        \\ i.saturating_succ
    );
    defer cfg.deinit();

    var adds: usize = 0;
    for (cfg.blockList()) |b| {
        var iter = b.instructionIter(.{});
        while (iter.next()) |insn| {
            switch (insn.data) {
                .saturating_add => |x| {
                    adds += 1;
                    try std.testing.expectEqual(1, x.imm);
                },
                .call, .invokebuiltin => return error.UnexpectedDispatch,
                else => {},
            }
        }
    }
    try std.testing.expectEqual(1, adds);

    // Nothing to save across it: that is what `Effect.Empty` buys.
    try std.testing.expect(!(ir.Instruction{ .saturating_add = .{
        .src = undefined,
        .imm = 1,
    } }).clobbersRegisters());
}

// Same property as the `saturating_add` test above, for the two-operand case: what
// `eql` buys over a call to `equal?` is that no dispatch survives compilation, so no
// redefinition can reach it.
test "equal? in a builtin lowers to an eql with no dispatch left" {
    const allocator = std.testing.allocator;

    // `b` isn't a constant, so the eql survives constant folding.
    const cfg = try compileBuiltinScope(allocator, "<primitive:test>",
        \\ a = 1
        \\ b = $b
        \\ a.equal?(b)
    );
    defer cfg.deinit();

    var eqls: usize = 0;
    for (cfg.blockList()) |b| {
        var iter = b.instructionIter(.{});
        while (iter.next()) |insn| {
            switch (insn.data) {
                .eql => eqls += 1,
                .call, .invokebuiltin, .get_constant => return error.UnexpectedDispatch,
                else => {},
            }
        }
    }
    try std.testing.expectEqual(1, eqls);

    // Pure, so nothing has to be saved across it.
    try std.testing.expect(!(ir.Instruction{ .eql = .{
        .lhs = undefined,
        .rhs = undefined,
    } }).clobbersRegisters());
}

// The point of `coerce_to`: its `checktype` narrows the result in the lattice (like
// a `guardtype`) but raises `TypeError` rather than crashing on a miss, so the
// dispatches after it can fold even though the argument arrived untyped.
test "coerce_to narrows its result so the comparison folds" {
    const allocator = std.testing.allocator;

    const cfg = try compileBuiltinScope(allocator, "<rbs:test>",
        \\ # @rbs self: fix
        \\ def le other
        \\   other = Primitive.coerce_to(other, :int)
        \\   self < other
        \\ end
    );
    defer cfg.deinit();

    const body = cfg.children[0];

    var coerces: usize = 0;
    var lts: usize = 0;
    var calls: usize = 0;
    for (body.blockList()) |b| {
        var iter = b.instructionIter(.{});
        while (iter.next()) |insn| {
            switch (insn.data) {
                .checktype => |x| {
                    coerces += 1;
                    try std.testing.expect(x.types.isOnly(.fixnum));
                },
                .lt => lts += 1,
                .call, .callself => calls += 1,
                else => {},
            }
        }
    }

    try std.testing.expectEqual(1, coerces);
    // `self < other` folded to `.lt`: without the coerce, `other` is ⊤ and it
    // would stay a dispatch, which is what the surviving-call count guards.
    try std.testing.expectEqual(1, lts);
    try std.testing.expectEqual(0, calls);
}

test "coerce_to :str converts a miss and narrows either way" {
    const allocator = std.testing.allocator;

    // `bytesize` answers a `fix` only on a proven String, and only a `fix`
    // folds `succ` to an add, so the add is the narrowing showing through.
    const cfg = try compileBuiltinScope(allocator, "<rbs:test>",
        \\ def size_after s
        \\   s = Primitive.coerce_to(s, :str)
        \\   s.bytesize.succ
        \\ end
    );
    defer cfg.deinit();

    const body = cfg.children[0];
    try std.testing.expectEqual(1, countInsnsOf(body, .istype));
    try std.testing.expectEqual(0, countInsnsOf(body, .checktype));
    try std.testing.expectEqual(1, countInsnsOf(body, .add));
}

// The shape `Integer#<=` uses: `is_a?(Integer)` folds to an `istype` guard, and
// coercing in the taken branch narrows the argument so the fast comparison folds,
// while the other branch keeps a real dispatch for the Float/non-numeric path.
test "an is_a? guard plus a coerce folds the fixnum arm and leaves the fallback" {
    const allocator = std.testing.allocator;

    const cfg = try compileBuiltinScope(allocator, "<rbs:test>",
        \\ # @rbs self: fix
        \\ def le other
        \\   if other.is_a?(Integer)
        \\     other = Primitive.coerce_to(other, :int)
        \\     self <= other
        \\   else
        \\     self < other
        \\   end
        \\ end
    );
    defer cfg.deinit();

    const body = cfg.children[0];

    // `is_a?(Integer)` lowered to `istype`, the coerce narrowed `other`, and
    // `self <= other` folded to `.lte`.
    try std.testing.expectEqual(1, countInsnsOf(body, .istype));
    try std.testing.expectEqual(1, countInsnsOf(body, .checktype));
    try std.testing.expectEqual(1, countInsnsOf(body, .lte));
    // The else arm's `self < other` sees an untyped `other`, so it stays a
    // dispatch — exactly the polymorphic path that handles Floats.
    try std.testing.expectEqual(1, countInsnsOf(body, .callself));
}

test "rb_getiv and rb_setiv with a Symbol literal name are plain ivar reads and writes" {
    const allocator = std.testing.allocator;

    const cfg = try compileBuiltinScope(allocator, "<rbs:test>",
        \\ def swap other, name
        \\   Primitive.rb_setiv(other, :__values__, Primitive.rb_getiv(self, :__values__))
        \\   Primitive.rb_getiv(other, name)
        \\ end
    );
    defer cfg.deinit();

    const body = cfg.children[0];
    try std.testing.expectEqual(1, countInsnsOf(body, .getselfiv));
    try std.testing.expectEqual(1, countInsnsOf(body, .setiv));
    // A name that is not a literal still takes the native call.
    try std.testing.expectEqual(1, countInsnsOf(body, .invokebuiltin));
}

test "rb_obj_frozen_p folds only for a value known to be frozen" {
    const allocator = std.testing.allocator;

    const cfg = try compileBuiltinScope(allocator, "<primitive:test>",
        \\ def known = Primitive.rb_obj_frozen_p("a")
        \\ def unknown(x) = Primitive.rb_obj_frozen_p(x)
        \\ def fresh = Primitive.rb_obj_frozen_p({})
    );
    defer cfg.deinit();

    try std.testing.expectEqual(0, countInsnsOf(cfg.children[0], .invokebuiltin));
    try std.testing.expectEqual(1, countInsnsOf(cfg.children[0], .loadtrue));
    try std.testing.expectEqual(1, countInsnsOf(cfg.children[1], .invokebuiltin));
    try std.testing.expectEqual(1, countInsnsOf(cfg.children[2], .invokebuiltin));
}

test "rb_ensure_cmp and fixsign split rb_cmpint into a fast and a slow arm" {
    const allocator = std.testing.allocator;

    const cfg = try compileBuiltinScope(allocator, "<rbs:test>",
        \\ def gt other
        \\   c = Primitive.rb_ensure_cmp(self <=> other, self, other)
        \\   c = Primitive.rb_builtin_is_fixnum(c) ? Primitive.rb_builtin_fixsign(c) : Primitive.rb_cmpint(c, self, other)
        \\   c > 0
        \\ end
    );
    defer cfg.deinit();

    const body = cfg.children[0];

    var checks: usize = 0;
    for (body.blockList()) |b| {
        var iter = b.instructionIter(.{});
        while (iter.next()) |insn| switch (insn.data) {
            .checkcmp => checks += 1,
            else => {},
        };
    }
    try std.testing.expectEqual(1, checks);
    try std.testing.expectEqual(1, countInsnsOf(body, .istype));
    try std.testing.expectEqual(1, countInsnsOf(body, .fixsign));
    try std.testing.expectEqual(1, countInsnsOf(body, .invokebuiltin));
    // Both arms answer a Fixnum, so `> 0` is the plain comparison.
    try std.testing.expectEqual(1, countInsnsOf(body, .gt));
}

// With `Integer#<=>` answering `Integer?`, the negated check leaves a Fixnum: the
// `istype` folds, and the slow arm goes with it.
test "a <=> known to answer Integer? keeps only the fixsign arm" {
    const allocator = std.testing.allocator;

    const cfg = try compileBuiltinScope(allocator, "<rbs:test>",
        \\ # @rbs self: fix
        \\ def gt other
        \\   c = Primitive.rb_ensure_cmp(self <=> other, self, other)
        \\   c = Primitive.rb_builtin_is_fixnum(c) ? Primitive.rb_builtin_fixsign(c) : Primitive.rb_cmpint(c, self, other)
        \\   c > 0
        \\ end
    );
    defer cfg.deinit();

    const body = cfg.children[0];
    try std.testing.expectEqual(1, countInsnsOf(body, .checkcmp));
    try std.testing.expectEqual(0, countInsnsOf(body, .istype));
    try std.testing.expectEqual(1, countInsnsOf(body, .fixsign));
    try std.testing.expectEqual(0, countInsnsOf(body, .invokebuiltin));
    try std.testing.expectEqual(1, countInsnsOf(body, .gt));
}

test "break with value flows into the loop exit via a phi" {
    const allocator = std.testing.allocator;

    const cfg = try compileScope(allocator, "test",
        \\ i = 0
        \\ result = while i < 10
        \\   break 42 if i == 5
        \\   i += 1
        \\ end
    );
    defer cfg.deinit();

    const blocks = cfg.blockList();
    // simplify threads the empty break-if `else` block away, so the exit is
    // blocks[5] (was [6] pre-simplify).
    const exit = blocks[5];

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

// Bare `break` (no value) yields nil, exactly like the natural loop exit, so
// there's no value to thread: `compileWhileNode` skips the `break_var` phi and
// emits a single fresh nil at the exit. The header's dead nil seed and the
// break site's dead nil are swept by DCE, and the break site — now a bare jump —
// is threaded straight into the exit. The exit therefore has two predecessors
// (natural cond-false + break) but NO phi: it just loads nil and returns it.
test "bare break yields a single nil at the exit, no phi" {
    const allocator = std.testing.allocator;

    const cfg = try compileScope(allocator, "test",
        \\ i = 0
        \\ while i < 10
        \\   break if i == 5
        \\   i += 1
        \\ end
    );
    defer cfg.deinit();

    const blocks = cfg.blockList();
    const exit = blocks[4];

    // Two predecessors (natural cond-false edge + the threaded break site)...
    try std.testing.expectEqual(2, exit.predecessors.items.len);

    // ...but no phi: the value is an unconditional fresh nil.
    var phis = exit.phiIter();
    try std.testing.expectEqual(@as(?*Insn, null), phis.next());

    const first = exit.startInsn().?;
    try std.testing.expectEqual(
        ir.InstructionName.loadnil,
        @as(ir.InstructionName, first.data),
    );

    // The exit returns that very nil.
    const leave_insn = exit.finishInsn().?;
    try std.testing.expectEqual(
        ir.InstructionName.leave,
        @as(ir.InstructionName, leave_insn.data),
    );
    try std.testing.expectEqual(first, leave_insn.data.leave.in);
}

// Both arms of the `if` read the same variable `y`, which is defined once
// (`y = x`) in the entry block. Braun's construction reads back to entry
// from both arm entries, so `truthy == falsy == getparam(1)`. compileIfNode
// pushes phi(gp1, gp1) at if_exit — a textbook trivial phi, which canonicalize
// aliases to gp1. simplify then goes further: with the phi aliased to gp1 the
// two arms are empty (bare jumps), so they're threaded away; the cond's targets
// collapse to a single merge (redundant branch → jump); and the remaining
// straight line is merged into one block. The end state is the strongest form
// of "the phi was aliased away": no phi, no diamond — a single block whose
// `leave` reads gp1 (x) directly.
test "trivial phi from same-value branches is aliased away" {
    const allocator = std.testing.allocator;

    const outer_cfg = try compileScope(allocator, "test",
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
    // The entire diamond collapsed to a single straight-line block.
    try std.testing.expectEqual(1, blocks.len);
    const block = blocks[0];

    // No phi survives anywhere.
    var phis = block.phiIter();
    try std.testing.expectEqual(null, phis.next());

    // The scope-final `leave` references gp1 (Ruby's `x` parameter — self is
    // param 0, so `x` is index 1) directly, NOT a phi.
    const leave_insn = block.finishInsn().?;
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

fn countInsns(cfg: *Function) usize {
    var total: usize = 0;
    for (cfg.blockList()) |block| {
        var it = block.instructionIter(.{});
        while (it.next()) |insn| {
            if (insn.alias == null) total += 1;
        }
    }
    return total;
}

fn countInsnsOf(cfg: *Function, name: ir.InstructionName) usize {
    var total: usize = 0;
    for (cfg.blockList()) |block| {
        var it = block.instructionIter(.{});
        while (it.next()) |insn| {
            if (insn.alias == null and insn.data == name) total += 1;
        }
    }
    return total;
}

test "fib's branch takes its comparison, its arithmetic its constants, and each arm returns" {
    const allocator = std.testing.allocator;
    const cfg = try compileSealedScope(allocator, "<fib:test>",
        \\ # @final
        \\ #: (Integer) -> Integer
        \\ def fib(n) = n < 2 ? n : fib(n - 2) + fib(n - 1)
    );
    defer cfg.deinit();
    const compiled = try @import("../backends/vm/lir.zig").compile(allocator, cfg.children[0]);
    defer compiled.deinit(allocator);

    var brcmpi: usize = 0;
    var subi: usize = 0;
    var leaves: usize = 0;
    for (compiled.insns) |insn| switch (insn) {
        .brcmpi => |x| {
            brcmpi += 1;
            try std.testing.expectEqual(.lt, x.kind);
            try std.testing.expectEqual(2, x.imm);
        },
        .subi => subi += 1,
        .leave => leaves += 1,
        .lt, .tst, .brif, .ldrimm, .jump => return error.TestUnexpectedResult,
        else => {},
    };
    try std.testing.expectEqual(1, brcmpi);
    try std.testing.expectEqual(2, subi);
    try std.testing.expectEqual(2, leaves);
}

test "a loop counter's own arithmetic types the phi that feeds it, so the loop folds" {
    const allocator = std.testing.allocator;
    // `i` at the header is `0` met with `i + 1`. Typing `+` only once it is bound
    // left it ⊤, which kept `<` and `+` from ever binding.
    const cfg = try compileSealedScope(allocator, "<loop:test>",
        \\ i = 0
        \\ s = 0
        \\ while i < 1000
        \\   s = s + (i - 1) * 2
        \\   i += 1
        \\ end
        \\ s
    );
    defer cfg.deinit();

    for (cfg.blockList()) |block| {
        var it = block.instructionIter(.{});
        while (it.next()) |insn| if (insn.data == .call) return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(1, countInsnsOf(cfg, .lt));
    try std.testing.expectEqual(2, countInsnsOf(cfg, .add));
}

test "Integer arithmetic on constants folds to a constant" {
    const allocator = std.testing.allocator;
    const cfg = try compileSealedScope(allocator, "<constfold:test>", "1 + 2 * 3 - 8 / 3");
    defer cfg.deinit();

    for ([_]ir.InstructionName{ .add, .sub, .mul, .div }) |name| {
        try std.testing.expectEqual(0, countInsnsOf(cfg, name));
    }
    try std.testing.expectEqual(1, countInsnsOf(cfg, .loadi));
}

test "constant arithmetic that leaves the Fixnum range or divides by zero is left for the runtime" {
    const allocator = std.testing.allocator;
    const overflow = try compileSealedScope(allocator, "<constfold:test>", "4611686018427387903 + 1");
    defer overflow.deinit();
    try std.testing.expectEqual(1, countInsnsOf(overflow, .add));

    const zero = try compileSealedScope(allocator, "<constfold:test>", "1 / 0");
    defer zero.deinit();
    try std.testing.expectEqual(1, countInsnsOf(zero, .div));
}

test "a comparison of constants folds, and the branch it decides goes with it" {
    const allocator = std.testing.allocator;
    const cfg = try compileSealedScope(allocator, "<constfold:test>",
        \\ if 1 < 2
        \\   :a
        \\ else
        \\   :b
        \\ end
    );
    defer cfg.deinit();

    for ([_]ir.InstructionName{ .lt, .cond, .phi }) |name| {
        try std.testing.expectEqual(0, countInsnsOf(cfg, name));
    }
    try std.testing.expectEqual(1, countInsnsOf(cfg, .loadsym));
}

test "a self call only a final method answers is checked against its return, so its arithmetic folds" {
    const allocator = std.testing.allocator;
    const cfg = try compileSealedScope(allocator, "<final:test>",
        \\ # @final
        \\ #: (Integer) -> Integer
        \\ def fib(n)
        \\   if n < 2
        \\     n
        \\   else
        \\     fib(n - 2) + fib(n - 1)
        \\   end
        \\ end
    );
    defer cfg.deinit();
    const fib = cfg.children[0];

    try std.testing.expectEqual(2, countCallsTo(fib, "fib"));
    for (fib.blockList()) |block| {
        var it = block.instructionIter(.{});
        while (it.next()) |insn| if (insn.data == .call) {
            try std.testing.expectEqualStrings("Object", insn.data.call.flags.final.?);
        };
    }
    try std.testing.expectEqual(2, countInsnsOf(fib, .sub));
    try std.testing.expectEqual(1, countInsnsOf(fib, .add));
    // Only `n`'s: the calls are this method calling itself, which checks its own return,
    // and that return check is proven and folds to a guard.
    try std.testing.expectEqual(1, countInsnsOf(fib, .checkdecl));
}

test "a check on a type parameter takes the receiver's type argument and narrows nothing" {
    const allocator = std.testing.allocator;
    const cfg = try compileSealedScope(allocator, "<test>",
        \\ #: [E]
        \\ class Box
        \\   #: (E) -> Integer
        \\   def add(x) = x + 1
        \\ end
    );
    defer cfg.deinit();
    const add = cfg.children[0].children[0];
    try std.testing.expectEqual(1, countInsnsOf(add, .getselfboundtype));
    // Narrowed to its atoms, which are none, `x` would make `x + 1` a type error.
    try std.testing.expectEqual(1, countInsnsOf(add, .call) + countInsnsOf(add, .add));
}

test "declared ivar types narrow reads and fold proven writes" {
    const allocator = std.testing.allocator;
    const cfg = try compileSealedScope(allocator, "<test>",
        \\ class C
        \\   #: Integer
        \\   attr_reader :n
        \\   def inc
        \\     @n + 1
        \\   end
        \\   def set_const
        \\     @n = 1
        \\   end
        \\   def set_arg(x)
        \\     @n = x
        \\   end
        \\ end
    );
    defer cfg.deinit();
    const cls = cfg.children[0];
    const inc = cls.children[0];
    const set_const = cls.children[1];
    const set_arg = cls.children[2];

    try std.testing.expectEqual(1, countInsnsOf(inc, .add));
    try std.testing.expectEqual(0, countInsnsOf(set_const, .checkdecl));
    try std.testing.expectEqual(1, countInsnsOf(set_arg, .checkdecl));
}

test "is_a? on a known heap class folds to a type test in trusted code" {
    const allocator = std.testing.allocator;

    // An opaque parameter keeps the lattice from deciding the test, so the
    // `istype` survives to be counted rather than collapsing to a constant.
    // What matters is the redefinable `is_a?` dispatch became a non-dispatching
    // atom test.
    const cfg = try compileBuiltinScope(allocator, "<test>",
        \\ def check(x)
        \\   x.is_a?(Array)
        \\ end
    );
    defer cfg.deinit();
    const body = cfg.children[0];
    try std.testing.expectEqual(1, countInsnsOf(body, .istype));
    try std.testing.expectEqual(0, countInsnsOf(body, .call));

    // `kind_of?` is the same method and folds the same way.
    const alias = try compileBuiltinScope(allocator, "<test>",
        \\ def check(x)
        \\   x.kind_of?(Hash)
        \\ end
    );
    defer alias.deinit();
    try std.testing.expectEqual(1, countInsnsOf(alias.children[0], .istype));
    try std.testing.expectEqual(0, countInsnsOf(alias.children[0], .call));
}

test "is_a? on an immediate class folds to an atom test in trusted code" {
    const allocator = std.testing.allocator;

    // Integer has no object header to read a layout out of, but it is an atom, so
    // the same fold reaches it — `istype` tests immediates and heap classes alike.
    // An opaque parameter keeps the lattice from deciding it outright.
    const cfg = try compileBuiltinScope(allocator, "<test>",
        \\ def check(x)
        \\   x.is_a?(Integer)
        \\ end
    );
    defer cfg.deinit();
    const body = cfg.children[0];
    try std.testing.expectEqual(1, countInsnsOf(body, .istype));
    try std.testing.expectEqual(0, countInsnsOf(body, .call));
}

test "is_a? is left alone in untrusted code" {
    const allocator = std.testing.allocator;

    // Outside the builtins `is_a?` may be redefined, so the type test would be
    // unsound — the dispatch has to stay.
    const cfg = try compileScope(allocator, "<test>",
        \\ def check(x)
        \\   x.is_a?(Array)
        \\ end
    );
    defer cfg.deinit();
    const body = cfg.children[0];
    try std.testing.expectEqual(0, countInsnsOf(body, .istype));
    try std.testing.expectEqual(1, countInsnsOf(body, .call));
}

test "is_a?(::C) narrows a union in sealed code, but not a bare C or a receiver that may be a BasicObject" {
    const allocator = std.testing.allocator;

    // `Kernel#is_a?` is final when sealed, so the String-or-Integer union folds to an
    // `istype` and the else arm sees only the Integer: `abs` and `to_s` bind to it.
    const union_ = try compileSealedScope(allocator, "<test>",
        \\ #: (String|Integer) -> String
        \\ def f(x)
        \\   if x.is_a?(::String) then x else x.abs.to_s end
        \\ end
    );
    defer union_.deinit();
    const body = union_.children[0];
    try std.testing.expectEqual(1, countInsnsOf(body, .istype));
    var bound: usize = 0;
    for (body.blockList()) |b| {
        var iter = b.instructionIter(.{});
        while (iter.next()) |insn| {
            if (insn.data != .call) continue;
            try std.testing.expectEqualStrings("Integer", insn.data.call.flags.static.?);
            bound += 1;
        }
    }
    try std.testing.expectEqual(2, bound);

    // A BasicObject has no `is_a?`, so the call has to stay and raise.
    const unknown = try compileSealedScope(allocator, "<test>",
        \\ def f(x)
        \\   x.is_a?(::Array)
        \\ end
    );
    defer unknown.deinit();
    try std.testing.expectEqual(0, countInsnsOf(unknown.children[0], .istype));

    // A bare name could be the program's own `String`, nested where the call is.
    const bare = try compileSealedScope(allocator, "<test>",
        \\ #: (String|Integer) -> bool
        \\ def f(x)
        \\   x.is_a?(String)
        \\ end
    );
    defer bare.deinit();
    try std.testing.expectEqual(0, countInsnsOf(bare.children[0], .istype));
}

test "::C === x narrows x in sealed code, in a case too" {
    const allocator = std.testing.allocator;

    // `Module#===` is final when sealed, so the test is an `istype` on the argument,
    // and the arm that misses the String sees only the Integer.
    inline for (.{
        \\ #: (String|Integer) -> String
        \\ def f(x)
        \\   if ::String === x then x else x.abs.to_s end
        \\ end
        ,
        \\ #: (String|Integer) -> String
        \\ def f(x)
        \\   case x
        \\   when ::String then x
        \\   else x.abs.to_s
        \\   end
        \\ end
    }) |code| {
        const cfg = try compileSealedScope(allocator, "<test>", code);
        defer cfg.deinit();
        const body = cfg.children[0];
        try std.testing.expectEqual(1, countInsnsOf(body, .istype));
        var bound: usize = 0;
        for (body.blockList()) |b| {
            var iter = b.instructionIter(.{});
            while (iter.next()) |insn| {
                if (insn.data != .call) continue;
                try std.testing.expectEqualStrings("Integer", insn.data.call.flags.static.?);
                bound += 1;
            }
        }
        try std.testing.expectEqual(2, bound);
    }

    // A bare name could be the program's own `String`.
    const bare = try compileSealedScope(allocator, "<test>",
        \\ def f(x)
        \\   String === x
        \\ end
    );
    defer bare.deinit();
    try std.testing.expectEqual(0, countInsnsOf(bare.children[0], .istype));
}

// `y` is assigned only inside the rescue, and nothing in the body can raise, so
// cleanup empties the protected block. The read of `y` afterwards still resolves
// to the nil the scope's entry seeded it with — the frontend used to answer with
// an argumentless phi that no rewrite could ever fill.
test "a local assigned only in a rescue reads back as the entry seed" {
    const allocator = std.testing.allocator;

    const cfg = try compileScope(allocator, "test",
        \\ begin
        \\   1
        \\ rescue
        \\   y = 5
        \\ end
        \\ y
    );
    defer cfg.deinit();

    for (cfg.blockList()) |block| {
        var phis = block.phiIter();
        try std.testing.expectEqual(null, phis.next());
    }

    const leave_insn = cfg.blockList()[cfg.blockList().len - 1].finishInsn().?;
    try std.testing.expectEqual(
        ir.InstructionName.leave,
        @as(ir.InstructionName, leave_insn.data),
    );
    try std.testing.expectEqual(
        ir.InstructionName.loadnil,
        @as(ir.InstructionName, leave_insn.data.leave.in.data),
    );
}

// One arm assigns `y` and one does not, so the merge phi survives. Its operand
// for the arm that skipped the assignment is the entry seed.
test "an arm that skips an assignment feeds the entry seed into the merge phi" {
    const allocator = std.testing.allocator;

    // Opaque condition, so the lattice leaves the phi in place to be inspected.
    const cfg = try compileScope(allocator, "test",
        \\ y = 5 if $c
        \\ y
    );
    defer cfg.deinit();

    // The one surviving phi is phi(iconst 5, nil).
    var found: usize = 0;
    for (cfg.blockList()) |block| {
        var phis = block.phiIter();
        while (phis.next()) |phi| {
            found += 1;
            const params = phi.data.phi.params.items;
            try std.testing.expectEqual(2, params.len);
            try std.testing.expectEqual(
                ir.InstructionName.loadi,
                @as(ir.InstructionName, params[0].resolve().data),
            );
            try std.testing.expectEqual(
                ir.InstructionName.loadnil,
                @as(ir.InstructionName, params[1].resolve().data),
            );
        }
    }
    try std.testing.expectEqual(1, found);

    // The nil is the entry block's seed, not a fresh one, so there is exactly one.
    try std.testing.expectEqual(1, countInsnsOf(cfg, ir.InstructionName.loadnil));
}

// Every declared local is seeded with nil at scope entry. A seed nothing reads
// is a plain unused value, so instruction DCE sweeps it: a method whose locals
// are all assigned before they are read compiles to the same instructions as
// the same code written without locals at all.
test "entry seeds for locals cost nothing once DCE runs" {
    const allocator = std.testing.allocator;

    const with_locals = try compileScope(allocator, "test",
        \\ def foo
        \\   a = 1
        \\   b = 2
        \\   c = 3
        \\   a + b + c
        \\ end
    );
    defer with_locals.deinit();

    const without_locals = try compileScope(allocator, "test",
        \\ def foo
        \\   1 + 2 + 3
        \\ end
    );
    defer without_locals.deinit();

    const seeded = (try findInsn(with_locals, ir.InstructionName.define_method)).?.data.define_method.func;
    const bare = (try findInsn(without_locals, ir.InstructionName.define_method)).?.data.define_method.func;

    try std.testing.expectEqual(0, countInsnsOf(seeded, ir.InstructionName.loadnil));
    try std.testing.expectEqual(countInsns(bare), countInsns(seeded));
}

// Direct pass test (Cranelift-style): drive `cleanPass` over a hand-built CFG
// and assert it (a) reports it did work and (b) is idempotent — a second pass
// reports no change. We exercise DCE in isolation here because it removes an
// *instruction*, not a block, so no block is freed and ownership stays with the
// Scope (which frees everything on deinit). Block-removal rewrites are covered
// by the shape/count tests above, whose reduced block counts would regress the
// moment simplify stopped running.
test "simplify pass: DCE sweeps a dead insn by identity, then converges" {
    const allocator = std.testing.allocator;

    const scope = try Scope.init(allocator, 0, "t", null, &.{});
    defer scope.deinit();

    const entry = scope.currentBlock();

    // A dead value (never used, non-critical) and a live one consumed by leave.
    const dead = try scope.pushLoadi(99);
    const kept = try scope.pushLoadi(1);
    const leave = try scope.pushLeave(kept);
    try scope.sealBlock(entry);

    const rpo = try scope.reversePostOrder();
    defer rpo.deinit(allocator);
    const insn_count = try Function.numberInsns(rpo.numbered.blocks);

    // First pass sweeps `dead`.
    try std.testing.expect(try Function.cleanPass(allocator, rpo.numbered.blocks, insn_count, false));

    // `dead` is gone by identity; `kept` and the `leave` survive.
    var saw_dead = false;
    var saw_kept = false;
    var saw_leave = false;
    var it = entry.instructionIter(.{});
    while (it.next()) |insn| {
        if (insn == dead) saw_dead = true;
        if (insn == kept) saw_kept = true;
        if (insn == leave) saw_leave = true;
    }
    try std.testing.expect(!saw_dead);
    try std.testing.expect(saw_kept);
    try std.testing.expect(saw_leave);

    // No block was removed, so the same RPO slice is still valid: a second pass
    // finds nothing to do.
    try std.testing.expect(!try Function.cleanPass(allocator, rpo.numbered.blocks, insn_count, false));
}

/// Assert a finished CFG is a simplify fixpoint: none of Clean's rewrites still
/// apply, and one more `cleanPass` would report no change. This is the negative
/// half of the pass tests — if simplify silently stopped firing, a source that
/// produces redundant control flow would trip one of these.
fn expectFullySimplified(cfg: *Function) !void {
    for (cfg.blocks) |b| {
        const last = b.finishInsn().?;
        switch (last.data) {
            // No foldable branch: a cond's two targets must differ.
            .cond => |c| try std.testing.expect(c.truthy != c.falsy),
            .jump => |j| {
                // No removable empty block: a non-entry block that is just a
                // bare jump would have been threaded away, unless threading it
                // would have merged two phi inputs (see canThreadEmptyBlock).
                if (!b.entry and Function.canThreadEmptyBlock(b, j.target))
                    try std.testing.expect(!b.isEmpty());
                // No mergeable straight line: a jump whose target has a single
                // predecessor would have been combined into this block.
                try std.testing.expect(j.target.predecessors.items.len != 1);
            },
            else => {},
        }
    }

    // And the whole thing is a fixpoint. `cleanPass` renames blocks as a side
    // effect, so run these last — the caller deinits the cfg right after.
    //
    // Nothing the type lattice can still decide: a surviving `tst`, `istype`, or
    // `cond` on a determined operand means the fold missed a round.
    var dom = try dominators.build(cfg.mem, .number(cfg.blocks));
    defer dom.deinit(cfg.mem);
    try std.testing.expectEqual(0, try Function.foldTypeTests(cfg.mem, cfg.arena.allocator(), cfg.blocks, &cfg.insn_count, cfg.binding(), &dom, null, .{}));
    try std.testing.expect(!try Function.cleanPass(cfg.mem, cfg.blocks, cfg.insn_count, false));
}

test "simplify pass: finished CFGs are fixpoints with no removable control flow" {
    const allocator = std.testing.allocator;

    const sources = [_][]const u8{
        // if-without-else: the false path is an empty block that gets threaded.
        \\ x = 1
        \\ if x
        \\   x = 2
        \\ end
        \\ x
        ,
        // while + next: empty next-if arms thread away, the bare `next` block
        // folds into a direct back-edge.
        \\ i = 10
        \\ while i > 0
        \\   i -= 1
        \\   next if i == 5
        \\   puts i
        \\ end
        ,
        // nested both-branch return: dead inner merge swept, outer merge combined.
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
        ,
    };

    for (sources) |src| {
        const top = try compileScope(allocator, "test", src);
        defer top.deinit();

        try expectFullySimplified(top);
        for (top.children) |child| try expectFullySimplified(child);
    }
}

test "reversePostOrder on the if-diamond: entry first, merge last" {
    const allocator = std.testing.allocator;

    const outer_cfg = try compileScope(allocator, "test",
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

    const cfg = try compileScope(allocator, "test",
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

    // Both inner arms return, orphaning the inner merge block. The Scope's
    // finishing sweep drops it from cfg.blocks, so every surviving block is
    // reachable from head and RPO visits all of them.
    const outer_cfg = try compileScope(allocator, "test",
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
    // Both inner arms return, so the inner merge is swept and the outer merge
    // — left with a single predecessor — is combined into the outer else,
    // leaving five reachable blocks.
    try std.testing.expectEqual(5, blocks.len);

    const rpo = cfg.blocks;

    // No unreachable blocks remain, so RPO covers the whole block list.
    try std.testing.expectEqual(blocks.len, rpo.len);
}

test "linearize" {
    const allocator = std.testing.allocator;

    const outer_cfg = try compileScope(allocator, "test",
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
    // 18 flat insns: two getparams (x, y — self is unused and DCE'd), the
    // outer cond (tst+cond) and its else `loadi 3`+jump, the inner `y < 3`
    // (loadi+call+tst+cond), both inner arms (call+jump each), the inner-merge
    // phi+jump, and the outer-merge phi+leave.
    try std.testing.expectEqual(18, insns.len);
}

fn findBBWithInsn(cfg: *Function, name: ir.InstructionName) !?*BasicBlock {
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

fn findInsn(cfg: *Function, name: ir.InstructionName) !?*ir.InstructionListNode {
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

pub fn compileScope(allocator: std.mem.Allocator, file: []const u8, code: []const u8) !*Function {
    return compileScopeInner(allocator, file, code, null);
}

/// Like `compileScope`, but enables the `Primitive` escape hatch
pub fn compileBuiltinScope(allocator: std.mem.Allocator, file: []const u8, code: []const u8) !*Function {
    return compileScopeInner(allocator, file, code, &primitive.table);
}

const ScopeOptions = struct {
    builtin_table: ?[]const primitive.Builtin = null,
    is_builtin: bool = false,
    sealed: bool = false,
};

pub fn compileBuiltinScopeWithPrimitives(allocator: std.mem.Allocator, file: []const u8, code: []const u8, prims: []const primitive.Builtin) !*Function {
    return compileScopeOptions(allocator, file, code, .{ .builtin_table = prims, .is_builtin = true });
}

/// Like `compileScope`, with `Primitive` calls enabled but normal user semantics.
pub fn compileUserScopeWithPrimitives(allocator: std.mem.Allocator, file: []const u8, code: []const u8, prims: []const primitive.Builtin) !*Function {
    return compileScopeOptions(allocator, file, code, .{ .builtin_table = prims });
}

/// Like `compileScope`, as a program is compiled when the builtins can't be redefined.
pub fn compileSealedScope(allocator: std.mem.Allocator, file: []const u8, code: []const u8) !*Function {
    return compileScopeOptions(allocator, file, code, .{ .sealed = true });
}

fn compileScopeInner(allocator: std.mem.Allocator, file: []const u8, code: []const u8, builtin_table: ?[]const primitive.Builtin) !*Function {
    return compileScopeOptions(allocator, file, code, .{ .builtin_table = builtin_table, .is_builtin = builtin_table != null });
}

fn compileScopeOptions(allocator: std.mem.Allocator, file: []const u8, code: []const u8, opts: ScopeOptions) !*Function {
    const pm_opts = try prism.Options.init();
    defer pm_opts.deinit();
    pm_opts.frozenStringLiteral(true);
    const parser = try prism.Prism.init(allocator, code, pm_opts);
    defer parser.deinit();
    const root = parser.parse();

    var scope_node = try prism.pmNewScopeNode(root);
    const cc = try Compiler.init(allocator, parser, file);
    defer cc.deinit(allocator);
    cc.builtin_table = opts.builtin_table;
    cc.is_builtin = opts.is_builtin;
    cc.sealed = opts.sealed;
    return cc.compile(&scope_node, null) catch |err| {
        // The build tools compile `lib/` through here, with no runtime to raise in:
        // stderr is the only place a message can go. Tests assert on the error.
        if (!@import("builtin").is_test) {
            if (cc.errorMessage(err)) |msg| std.debug.print("{s}\n", .{msg});
        }
        return err;
    };
}

// Build a call-arg list the way compiler.zig does: the ArrayList is handed to
// the instruction, which owns it and frees it (with the same allocator) later.

/// The CFG plus handles to the SSA defs the liveness test asserts against.
/// Captured during construction (the only time the scope is live) so the test
/// can check *which* values are live-in by name rather than just counting.
const BuiltFunc = struct {
    cfg: *Function,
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
    const scope = try Scope.init(mem, 0, "f", null, &.{});

    const entry = scope.currentBlock(); // b1
    const header = try scope.newBlock(); // b2 (phis land here)
    const body = try scope.newBlock(); // b3 (back edge)
    const exit = try scope.newBlock(); // b4 (return)

    // b1: params + loop seed, jump into header (header's 1st predecessor).
    const a = try scope.pushGetParam(0); // r10
    const b = try scope.pushGetParam(1); // r11
    const va = try scope.freshVar();
    const vacc = try scope.freshVar();
    const vn = try scope.freshVar();
    try scope.writeVariable(va, entry, a);
    try scope.writeVariable(vacc, entry, try scope.pushLoadi(1));
    try scope.writeVariable(vn, entry, b);
    try scope.pushJump(header);
    try scope.sealBlock(entry); // no predecessors — safe to seal immediately

    // b2: header is UNSEALED (back edge not added yet) — these reads create the
    // incomplete phis for acc/n.
    scope.setCurrentBlock(header);
    // Read acc/n here to force their header phis and capture the handles for
    // the liveness test (acc mirrors build_func's b2(r12), n its r13). acc
    // isn't otherwise used until the body; n is used by the condition below.
    const acc_h = try scope.readVariable(vacc, header);
    const n_h = try scope.readVariable(vn, header);
    const lt = try scope.pushCall(n_h, "<", &.{try scope.pushLoadi(1)});
    const pred = try scope.pushTest(lt);
    try scope.pushCond(pred, exit, body); // n<1 → exit, else → body

    // b3: body's only predecessor is the header, so seal it before filling.
    try scope.sealBlock(body);
    scope.setCurrentBlock(body);
    const acc_b = try scope.readVariable(vacc, body);
    const n_b = try scope.readVariable(vn, body);
    const acc_next = try scope.pushCall(acc_b, "*", &.{n_b}); // r14
    try scope.writeVariable(vacc, body, acc_next);
    const n_next = try scope.pushCall(n_b, "-", &.{try scope.pushLoadi(1)}); // r15
    try scope.writeVariable(vn, body, n_next);
    try scope.pushJump(header); // back edge: header's 2nd predecessor

    // Header's predecessors are now complete [entry, body] → seal fills the phis.
    try scope.sealBlock(header);
    try scope.sealBlock(exit);

    // b4: return a + acc.
    scope.setCurrentBlock(exit);
    const acc_x = try scope.readVariable(vacc, exit);
    const a_x = try scope.readVariable(va, exit);
    _ = try scope.pushLeave(try scope.pushCall(a_x, "+", &.{acc_x}));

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
fn expectLiveIn(info: *const Function.FunctionInfo, block: *BasicBlock, expected: []const *Insn) !void {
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
