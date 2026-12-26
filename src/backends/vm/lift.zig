// Rebuilding an SSA HIR `Function` from a compiled sequence.

const std = @import("std");
const lir = @import("lir.zig");
const regalloc = @import("../regalloc.zig");
const interpreter = @import("interpreter.zig");
const ir = @import("../../frontend/ir.zig");
const Insn = ir.InstructionListNode;
const Scope = @import("../../frontend/scope.zig").Scope;
const Var = @import("../../frontend/scope.zig").Var;
const Local = @import("../../frontend/scope.zig").Local;
const BasicBlock = @import("../../frontend/basic_block.zig").BasicBlock;
const function_mod = @import("../../frontend/function.zig");
const Function = function_mod.Function;
const iseq_mod = @import("../../iseq.zig");
const RISeq = iseq_mod.RISeq;
const object = @import("../../object.zig");
const Runtime = @import("../../runtime.zig").Runtime;
const Value = @import("../../value.zig").Value;
const source = @import("../../source.zig");
const primitive = @import("../../primitive.zig");

const LirInsn = lir.LirInsn;
const BlockMap = lir.BlockMap;

const Frame = struct { block: BlockMap.Id, next: u8 };

pub const Error = error{
    ReadClobbered,
    UnbalancedStack,
    UnsupportedInstruction,
    BuiltinIndexOutOfRange,
    ChildIndexOutOfRange,
    CatchRowNotBlockStart,
    RegionHasNoEntry,
    MissingFrame,
} || error{OutOfMemory};

/// Rebuild `iseq` as an HIR `Function`.
pub fn lift(mem: std.mem.Allocator, rt: *Runtime, iseq: *RISeq) anyerror!*Function {
    // One table for the whole tree, owned by the root, the way a compile does it: the
    // children borrow it, and `Function.deinit` frees them before it.
    const origins = try mem.create(source.OriginTable);
    origins.* = .{};
    errdefer {
        origins.deinit(mem);
        mem.destroy(origins);
    }

    const func = try liftInto(mem, rt, iseq, origins);
    func.owns_origins = true;
    return func;
}

/// `anyerror` because a nested sequence is lifted by calling back into here, and an
/// inferred error set cannot close over its own recursion.
fn liftInto(
    mem: std.mem.Allocator,
    rt: *Runtime,
    iseq: *RISeq,
    origins: *source.OriginTable,
) anyerror!*Function {
    var arena = std.heap.ArenaAllocator.init(mem);
    defer arena.deinit();

    const insns = try decode(arena.allocator(), rt, iseq);
    std.debug.assert(insns.len > 0);

    var l = try Lifter.init(mem, arena.allocator(), rt, iseq, insns, origins);
    errdefer l.scope.deinit();

    try l.run();
    return try l.scope.cfg(mem);
}

fn decode(arena: std.mem.Allocator, rt: *Runtime, iseq: *RISeq) ![]LirInsn {
    const out = try arena.alloc(LirInsn, iseq.insn_len);
    for (iseq.insns(), out) |word, *slot| slot.* = try interpreter.toLir(arena, rt, iseq, word);
    return out;
}

/// The frame's slot count, which only `pushframe` records. A function with none
/// emits no `pushframe`.
fn frameSlots(insns: []const LirInsn) !lir.Slot {
    for (insns) |insn| {
        switch (insn) {
            .pushframe => |f| return f.slots,
            else => {},
        }
    }
    return 0;
}

const Lifter = struct {
    arena: std.mem.Allocator,
    rt: *Runtime,
    iseq: *RISeq,
    insns: []const LirInsn,
    blocks: BlockMap,
    scope: *Scope,

    /// One HIR block per LIR block, by block id.
    hir_blocks: []*BasicBlock,

    preds_total: []u32,
    preds_seen: []u32,
    sealed: []bool,

    /// For a landing pad, the block whose values it inherits.
    ///
    /// A pad is entered by unwinding, so nothing branches to it and Braun has no
    /// predecessor to recurse into. What it reads as a *value* is only ever defined
    /// before the protected region — anything the region itself computes reaches it
    /// through the env, which is why `writeThrough` exists — so the region's own
    /// block is where those definitions are in scope.
    ///
    /// Where more than one catch row names the region, this is the earliest of them.
    /// See `init`.
    inherit: []?BlockMap.Id,

    /// Reverse index of `inherit`: intrusive list of pads anchored at each block.
    first_pad: []BlockMap.Id,
    next_pad: []BlockMap.Id,

    vars: []const Var,
    slots: lir.Slot,
    argc: u16,

    /// The sequence's path, or null for one compiled with no origins at all.
    file: ?source.FileId,

    /// `null` is the count slot an overflowing call pushes above its arguments: a
    /// fixnum the VM reads back rather than an SSA value, but it takes a slot, and
    /// the depth is what the arguments are found at.
    stack: std.ArrayList(?*Insn),

    killed: [lir.total_regs]bool = @splat(false),

    fn init(
        mem: std.mem.Allocator,
        arena: std.mem.Allocator,
        rt: *Runtime,
        iseq: *RISeq,
        insns: []const LirInsn,
        origins: *source.OriginTable,
    ) !Lifter {
        const blocks = try BlockMap.of(arena, insns, iseq.catchTable());
        const slots = try frameSlots(insns);
        const argc = iseq.arity.argc();

        const scope = try Scope.init(mem, 0, rt.id2name(iseq.name), null, &.{});
        scope.origins = origins;
        // The path only. An ISeq keeps `path:line:column` per pc, not the text, so
        // there is no source to register — and nothing asks this file for one.
        const file: ?source.FileId = if (iseq.origin_len == 0)
            null
        else
            try origins.sources.addPath(mem, rt.id2name(iseq.origin_path));
        scope.arity = iseq.arity;
        scope.trusted = iseq.trusted;
        scope.sealed = iseq.sealed;
        scope.lock = iseq.lock;
        scope.is_method = iseq.is_method;
        scope.method_site = iseq.method_site;
        scope.qualify_owner = iseq.qualify_owner;
        scope.block_level = iseq.block_level;
        try restoreLocals(scope, rt, iseq);

        const hir_blocks = try arena.alloc(*BasicBlock, blocks.count());
        hir_blocks[0] = scope.entry_block;
        for (hir_blocks[1..]) |*b| b.* = try scope.newBlock();

        const preds_total = try arena.alloc(u32, blocks.count());
        @memset(preds_total, 0);
        for (0..blocks.count()) |b| {
            const succs = try blocks.successorsOf(insns, @intCast(b));
            for (succs.slice()) |s| preds_total[s] += 1;
        }

        const preds_seen = try arena.alloc(u32, blocks.count());
        @memset(preds_seen, 0);
        const sealed = try arena.alloc(bool, blocks.count());
        @memset(sealed, false);

        const inherit = try arena.alloc(?BlockMap.Id, blocks.count());
        @memset(inherit, null);
        for (iseq.catchTable()) |row| {
            const pad = blocks.blockAt(row.handler_pc);
            const region = blocks.blockAt(row.start_pc);
            if (pad == BlockMap.none or region == BlockMap.none) return Error.CatchRowNotBlockStart;

            // Which kind of row a re-lowering writes comes off the pad, not the
            // region: `resolveSSA` reads `pad.is_ensure_pad`. A `return` crossing an
            // ensure has to run it, and crossing a rescue does not, so losing this
            // changes what the program does rather than how fast it runs.
            hir_blocks[pad].is_ensure_pad = row.kind == .ensure;

            if (inherit[pad]) |prev| {
                if (blocks.startOf(prev) <= blocks.startOf(region)) continue;
            }
            inherit[pad] = region;
        }

        const first_pad = try arena.alloc(BlockMap.Id, blocks.count());
        const next_pad = try arena.alloc(BlockMap.Id, blocks.count());
        @memset(first_pad, BlockMap.none);
        @memset(next_pad, BlockMap.none);
        for (inherit, 0..) |from, pad| {
            if (from) |region| {
                next_pad[pad] = first_pad[region];
                first_pad[region] = @intCast(pad);
            }
        }

        // What a re-lowering rebuilds the catch table from.
        for (hir_blocks, 0..) |hir, b| {
            const handler_pc = blocks.handlerOf(blocks.startOf(@intCast(b))) orelse continue;
            const pad = blocks.blockAt(handler_pc);
            if (pad == BlockMap.none) return Error.CatchRowNotBlockStart;
            hir.handler = hir_blocks[pad];
        }

        return .{
            .arena = arena,
            .rt = rt,
            .iseq = iseq,
            .insns = insns,
            .blocks = blocks,
            .scope = scope,
            .hir_blocks = hir_blocks,
            .preds_total = preds_total,
            .preds_seen = preds_seen,
            .sealed = sealed,
            .inherit = inherit,
            .first_pad = first_pad,
            .next_pad = next_pad,
            .vars = try locationVars(arena, scope, slots, argc),
            .slots = slots,
            .argc = argc,
            .file = file,
            .stack = .empty,
        };
    }

    fn run(self: *Lifter) !void {
        try self.seedParams();

        const order = try self.reversePostOrder();
        for (order) |b| try self.walk(b);

        // A block the walk never reached is unreachable and was never filled, which
        // `Scope.cfg` asserts against. Terminating it keeps the sweep's job simple:
        // it drops the block, and nothing here has to know which blocks survive.
        for (self.hir_blocks, 0..) |hir, b| {
            if (!hir.filled) try self.terminateUnreachable(@intCast(b));
            if (!self.sealed[b]) try self.seal(@intCast(b));
        }
    }

    /// On entry each parameter is in its argument register, or — past the register
    /// window — in an incoming slot below `fp`. Seeding those is what gives the rest
    /// of the walk something to read; the inverse of `Checker.seedParams`.
    fn seedParams(self: *Lifter) !void {
        // The whole register window, not just what this signature declares: a `*rest`
        // or `...` prologue reads `getparam(first)..getparam(max_args - 1)` so the
        // allocator keeps those argument registers live, and those indexes are past
        // `arity.argc()`. Seeding wide costs nothing — a parameter nothing reads is
        // dead, and `simplify` sweeps it before anyone sees the function.
        // The whole prologue takes the position recorded for pc 0, which is where the
        // original put it: a `getparam` lowers to no instruction of its own, so what
        // its origin reaches is the entry block's edge copies, via `firstOrigin`.
        self.scope.current_origin = try self.originAt(0);

        const window = @max(self.argc, @as(usize, lir.max_args));
        for (0..window) |i| {
            const param = try self.scope.pushGetParam(i);
            if (i < lir.max_args) {
                try self.write(0, lir.arg(@intCast(i)), param);
            } else {
                // `back = argc - index + 1`, the offset `homeOf` gives an overflow
                // parameter and the one `ldrarg` reads it back at.
                try self.writeVar(0, self.incomingVar(@intCast(self.argc - i + 1)), param);
            }
        }

        // The entry guard the original's `self` had, which lowering dropped. After
        // every `getparam`, which have to lead the prologue.
        if (self.iseq.self_types != 0) {
            const bits: object.TypeSet.Bits = @truncate(self.iseq.self_types);
            self.scope.self_types = .fromBits(bits);
            self.scope.self_guard = .fromBits(bits);
        }
    }

    fn reversePostOrder(self: *Lifter) ![]const BlockMap.Id {
        const n = self.blocks.count();
        const seen = try self.arena.alloc(bool, n);
        @memset(seen, false);

        var work: std.ArrayList(Frame) = .empty;
        defer work.deinit(self.arena);

        var roots: std.ArrayList(BlockMap.Id) = .empty;
        defer roots.deinit(self.arena);
        try roots.append(self.arena, 0);
        // Each pad is its own root: nothing branches to one, so entry's sweep never
        // reaches it. They follow entry, and among themselves keep position order,
        // which is the order the regions were opened — so a pad for a region opened
        // inside another pad's handler comes after that pad, whose blocks it reads.
        for (self.inherit, 0..) |from, b| {
            if (from != null) try roots.append(self.arena, @intCast(b));
        }

        var order: std.ArrayList(BlockMap.Id) = .empty;
        defer order.deinit(self.arena);
        var post: std.ArrayList(BlockMap.Id) = .empty;
        defer post.deinit(self.arena);

        for (roots.items) |root| {
            if (seen[root]) continue;
            post.clearRetainingCapacity();
            try work.append(self.arena, .{ .block = root, .next = 0 });
            seen[root] = true;
            try self.postOrder(&work, seen, &post);

            var i = post.items.len;
            while (i > 0) {
                i -= 1;
                try order.append(self.arena, post.items[i]);
            }
        }
        return try order.toOwnedSlice(self.arena);
    }

    /// One depth-first sweep, appending to `post` in post-order: the caller reverses
    /// it into its segment of the final order.
    fn postOrder(
        self: *Lifter,
        work: *std.ArrayList(Frame),
        seen: []bool,
        post: *std.ArrayList(BlockMap.Id),
    ) !void {
        while (work.items.len > 0) {
            const top = &work.items[work.items.len - 1];
            const succs = try self.blocks.successorsOf(self.insns, top.block);
            if (top.next < succs.slice().len) {
                // Backwards, so the reversal at the end puts them back in the order
                // the terminator names them. Phi operands are predecessor-ordered
                // and a predecessor is recorded when its jump is walked, so this is
                // what decides whether a rebuilt phi reads in the same order the
                // original did.
                const succ = succs.slice()[succs.slice().len - 1 - top.next];
                top.next += 1;
                if (!seen[succ]) {
                    seen[succ] = true;
                    try work.append(self.arena, .{ .block = succ, .next = 0 });
                }
                continue;
            }
            try post.append(self.arena, top.block);
            _ = work.pop();
        }
    }

    fn walk(self: *Lifter, b: BlockMap.Id) !void {
        // Braun: seal as soon as every predecessor is known. In reverse post-order
        // that is already true for everything but a loop header, which seals later,
        // when `walk` reaches the block holding its back edge.
        if (!self.sealed[b] and self.preds_seen[b] == self.preds_total[b]) try self.seal(b);

        if (self.inherit[b]) |region| try self.seedPad(b, region);

        self.scope.setCurrentBlock(self.hir_blocks[b]);
        self.stack.clearRetainingCapacity();
        @memset(&self.killed, false);

        const start = self.blocks.startOf(b);
        const end = self.blocks.endOf(b);
        for (start..end) |pc| try self.step(b, @intCast(pc));

        // Both kinds of run are emitted inside one instruction's lowering, so
        // anything still here escaped the block that pushed it.
        if (self.stack.items.len != 0) return Error.UnbalancedStack;

        const succs = try self.blocks.successorsOf(self.insns, b);
        for (succs.slice()) |succ| {
            self.preds_seen[succ] += 1;
            // A back edge completes a header the walk has already passed.
            if (!self.sealed[succ] and self.preds_seen[succ] == self.preds_total[succ]) {
                try self.seal(succ);
            }
        }
    }

    fn seedPad(self: *Lifter, pad: BlockMap.Id, region: BlockMap.Id) !void {
        // `openRegion` seeds from the block it was still building when it opened the
        // region, which is the one that jumps in: the region's first predecessor. A
        // `retry` back edge is appended after it and is not what a pad inherits.
        // A protected region can start at a pad of its own: an `ensure` body runs on
        // the throw path, and a raise inside it belongs to the handler outside.
        // Nothing branches to that pad either, so follow the chain out until a block
        // something does branch to. Reading there is right for the same reason
        // reading at the immediate region entry is: everything a pad inherits was
        // established before the region, so before the outermost of them too.
        var region_block = region;
        while (self.hir_blocks[region_block].predecessors.items.len == 0) {
            region_block = self.inherit[region_block] orelse return Error.RegionHasNoEntry;
        }
        const from = self.hir_blocks[region_block].predecessors.items[0];

        const needed = try self.padNeeds(pad);
        for (self.vars, 0..) |v, loc| {
            if (!needed[loc]) continue;
            try self.scope.writeVariable(v, self.hir_blocks[pad], try self.scope.readVariable(v, from));
        }
    }

    /// Which locations a pad arrives needing: what its own blocks read without having
    /// written, following through to wherever they rejoin the normal path — a join
    /// builds one phi per location it reads and asks *every* predecessor for an
    /// operand, including the pad side.
    ///
    /// This asks nothing about predecessors, which a pad has none of. It is a
    /// backward walk over the blocks the pad reaches, which form an ordinary graph
    /// among themselves. And it answers availability for free: a location the pad
    /// reads before writing has to hold a value on every path into the protected
    /// region, or the pad could read garbage — so reading it at `from` resolves.
    fn padNeeds(self: *Lifter, pad: BlockMap.Id) ![]bool {
        const n = self.blocks.count();
        const width = self.vars.len;

        // Closed under successors, so nothing needs a live-out from outside it.
        const in_set = try self.arena.alloc(bool, n);
        @memset(in_set, false);
        var subtree: std.ArrayList(BlockMap.Id) = .empty;
        defer subtree.deinit(self.arena);
        try subtree.append(self.arena, pad);
        in_set[pad] = true;
        var i: usize = 0;
        while (i < subtree.items.len) : (i += 1) {
            const b = subtree.items[i];
            const succs = try self.blocks.successorsOf(self.insns, b);
            for (succs.slice()) |succ| {
                if (in_set[succ]) continue;
                in_set[succ] = true;
                try subtree.append(self.arena, succ);
            }
            // Inner landing pads anchored at `b` read their inherited values at
            // `b`'s entry, so `pad` has to supply whatever those pads need too.
            var h = self.first_pad[b];
            while (h != BlockMap.none) : (h = self.next_pad[h]) {
                if (!in_set[h]) {
                    in_set[h] = true;
                    try subtree.append(self.arena, h);
                }
            }
        }

        const live = try self.arena.alloc(bool, n * width);
        @memset(live, false);

        // `live[b]` is what `b` needs on entry: read before written here, plus
        // whatever its successors need and it does not supply.
        var changed = true;
        while (changed) {
            changed = false;
            var k = subtree.items.len;
            while (k > 0) {
                k -= 1;
                const b = subtree.items[k];

                var want = try self.arena.alloc(bool, width);
                @memset(want, false);
                const succs = try self.blocks.successorsOf(self.insns, b);
                for (succs.slice()) |succ| {
                    for (live[succ * width ..][0..width], 0..) |v, loc| {
                        if (v) want[loc] = true;
                    }
                }

                // Backwards through the block: a write kills, a read revives.
                var pc = self.blocks.endOf(b);
                while (pc > self.blocks.startOf(b)) {
                    pc -= 1;
                    const insn = self.insns[pc];
                    var writes = locationsWritten(insn);
                    while (writes.next()) |loc| want[self.indexOf(loc)] = false;
                    var reads = locationsRead(insn);
                    while (reads.next()) |loc| want[self.indexOf(loc)] = true;
                }

                // Anything an inner pad anchored at `b` needs is live on entry to `b`.
                var h = self.first_pad[b];
                while (h != BlockMap.none) : (h = self.next_pad[h]) {
                    for (live[h * width ..][0..width], 0..) |v, loc| {
                        if (v) want[loc] = true;
                    }
                }

                for (live[b * width ..][0..width], want) |*dst, src| {
                    if (src and !dst.*) {
                        dst.* = true;
                        changed = true;
                    }
                }
            }
        }

        return live[pad * width ..][0..width];
    }

    fn indexOf(self: *const Lifter, loc: Location) usize {
        return switch (loc) {
            .reg => |r| r,
            .slot => |x| lir.total_regs + x,
            .incoming => |back| lir.total_regs + self.slots + (back - 1),
        };
    }

    fn seal(self: *Lifter, b: BlockMap.Id) !void {
        try self.scope.sealBlock(self.hir_blocks[b]);
        self.sealed[b] = true;
    }

    /// A block nothing reaches still has to be sealed and filled for `Scope.cfg`,
    /// which then sweeps it away.
    fn terminateUnreachable(self: *Lifter, b: BlockMap.Id) !void {
        self.scope.setCurrentBlock(self.hir_blocks[b]);
        _ = try self.scope.pushLeave(try self.scope.pushLoadNil());
    }

    fn step(self: *Lifter, b: BlockMap.Id, pc: u32) !void {
        const insn = self.insns[pc];
        self.scope.current_origin = try self.originAt(pc);

        // A copy computes nothing: it moves a value between two locations, and all
        // that happens here is that the destination starts naming the same value.
        const roles = insn.regOps() orelse return try self.copy(b, insn);

        var ops: [lir.RegOps.max_reads]*Insn = undefined;
        for (roles.reads(), 0..) |reg, i| ops[i] = try self.read(b, reg);
        const args = ops[0..roles.reads().len];

        // Before the write, so a result landing in a register the call clobbered
        // survives, and after the reads, which happened while it still held them.
        self.killRegisters(insn.clobbered());

        const result = try self.build(insn, args);
        if (roles.write) |reg| try self.write(b, reg, result orelse unreachable);
        if (insn.savedMask() != 0) {
            // `cset` saves around its fallback call but defines no value: the
            // interpreter leaves `[]=`'s answer in `ret`, and nothing reads it.
            if (insn.savedMask() & (1 << lir.ret) != 0) {
                if (result) |r| try self.write(b, lir.ret_scratch, r);
            }
            try self.popRegs(b, insn.savedMask());
        }
        switch (insn) {
            .defsmethod, .defsclass => try self.demoteEverywhere(b, args[0]),
            else => {},
        }
    }

    /// An object that just took a singleton method may answer differently now, so
    /// no fact about it may bind a later call statically. The compiler demotes the
    /// local it named; the registers, slots and saved stack here are those locals,
    /// so every one this block still has holding it is pointed at the demoted value.
    fn demoteEverywhere(self: *Lifter, b: BlockMap.Id, recv: *Insn) !void {
        const demoted = try self.scope.pushDemote(recv);
        const defs = self.hir_blocks[b].defs.items;
        for (self.vars) |v| {
            const i = @backingInt(v);
            if (i >= defs.len) continue;
            const def = defs[i] orelse continue;
            if (def.resolve() == recv) try self.writeVar(b, v, demoted);
        }
        // A `pushregs` around the definition saved it too, and the `popregs` after
        // would put the old value back.
        for (self.stack.items) |*saved| {
            if (saved.*) |val| if (val.resolve() == recv) {
                saved.* = demoted;
            };
        }
    }

    /// Undo a `pushregs`, whose lowest register went on first.
    fn popRegs(self: *Lifter, b: BlockMap.Id, mask: u16) !void {
        const n = @popCount(mask);
        if (self.stack.items.len < n) return Error.UnbalancedStack;
        const from = self.stack.items.len - n;
        var m = mask;
        var at = from;
        while (m != 0) : (m &= m - 1) {
            try self.write(b, @intCast(@ctz(m)), self.stack.items[at] orelse return Error.UnbalancedStack);
            at += 1;
        }
        self.stack.items.len = from;
    }

    fn copy(self: *Lifter, b: BlockMap.Id, insn: LirInsn) !void {
        switch (insn) {
            .mov => |x| try self.write(b, x.dst, try self.read(b, x.src)),
            .ldrslot => |x| try self.write(b, x.dst, try self.readVar(b, self.slotVar(x.slot))),
            .strslot => |x| try self.writeVar(b, self.slotVar(x.slot), try self.read(b, x.src)),
            .ldrarg => |x| try self.write(b, x.dst, try self.readVar(b, self.incomingVar(x.back))),
            .pushregs => |x| {
                var m = x.mask;
                while (m != 0) : (m &= m - 1) {
                    try self.stack.append(self.arena, try self.read(b, @intCast(@ctz(m))));
                }
            },
            .popregs => |x| try self.popRegs(b, x.mask),
            else => unreachable,
        }
    }

    /// Build the HIR instruction for `insn`, with its operands already read.
    fn build(self: *Lifter, insn: LirInsn, args: []const *Insn) !?*Insn {
        const scope = self.scope;
        return switch (insn) {
            // Frame setup is the calling convention's, not the function's.
            .pushframe, .popframe => null,

            .alen => try scope.pushAlen(args[0]),
            .aget => try scope.pushAget(args[0], args[1]),
            .aset => blk: {
                try scope.pushAset(args[0], args[1], args[2]);
                break :blk null;
            },
            .hget => try scope.pushHget(args[0], args[1]),
            .hset => blk: {
                try scope.pushHset(args[0], args[1], args[2]);
                break :blk null;
            },
            .cget => try scope.pushCget(args[0], args[1]),
            .cset => blk: {
                try scope.pushCset(args[0], args[1], args[2]);
                break :blk null;
            },
            .alias => |x| blk: {
                try scope.pushAliasMethod(args[0], args[1], args[2], x.lock);
                break :blk null;
            },
            .dup => |x| try scope.pushDup(args[0], x.layout),
            .tst => try scope.pushTest(args[0]),
            .not => try scope.pushNot(args[0]),
            .intern => try scope.pushIntern(args[0]),
            .allocate => try scope.pushAllocate(args[0]),
            .eql => try scope.pushEql(args[0], args[1]),
            .gte => try scope.pushGte(args[0], args[1]),
            .gt => try scope.pushGt(args[0], args[1]),
            .lte => try scope.pushLte(args[0], args[1]),
            .lt => try scope.pushLt(args[0], args[1]),
            .istype => |x| try scope.pushIsTypeSet(args[0], x.types, if (x.class != null) args[1] else null),
            .checktype => |x| try scope.pushCheckType(args[0], x.types),
            .checkcmp => try scope.pushCheckCmp(args[0], args[1], args[2]),
            .checkenc => try scope.pushCheckEnc(args[0], args[1]),
            .checkdecl => |x| try scope.pushCheckDecl(
                args[0],
                x.types,
                if (x.class != null) args[1] else null,
                if (x.bound_type != null) args[if (x.class != null) 2 else 1] else null,
            ),
            .ldrboundtype => |x| try scope.pushGetBoundType(args[0], x.index),
            .ldrselfboundtype => |x| try scope.pushGetSelfBoundType(x.index),
            .fixsign => try scope.pushFixSign(args[0]),
            inline .add, .sub, .mul, .div => |_, tag| try scope.pushArith(@field(ir.InstructionName, @tagName(tag)), args[0], args[1]),
            .satadd => |x| try scope.pushSaturatingAdd(args[0], x.imm),
            .addi => |x| try scope.pushArith(.add, args[0], try self.immediate(Value.fromInt(x.imm))),
            .subi => |x| try scope.pushArith(.sub, args[0], try self.immediate(Value.fromInt(x.imm))),

            .ldrimm => |x| switch (x.val) {
                .imm => |v| try self.immediate(v),
                .str => |str| try scope.pushLoadString(str.bytes, str.enc),
                .big => |big| try scope.pushLoadBignum(big.digits, big.negative),
                .float => |d| try scope.pushLoadFloat(d),
                .encoding => |e| try scope.pushLoadEncoding(e),
                .regexp => |re| try scope.pushLoadRegexp(re.bytes, re.enc, re.options),
                .array => |elems| try scope.pushLoadArray(elems),
                .range => |r| try scope.pushLoadRange(r),
                // A `callstatic`'s pair, which no `ldrimm` names.
                .class, .method => unreachable,
            },
            .ldrsym => |x| try scope.pushLoadSymbol(x.name),
            .ldrcref => try scope.pushLoadCref(),
            .ldrself => try scope.readSelf(),
            .ldrfrozencore => try scope.pushLoadFrozenCore(),
            .ldrrootcbase => try scope.pushLoadRootCbase(),
            .ldrblock => |x| try scope.pushLoadBlockAs(x.maybe_bmethod),
            .ldrcbase => try scope.pushGetCbase(args[0]),
            .ldrconst => |x| try scope.pushGetConstant(args[0], x.name),
            .strconst => |x| try scope.pushSetConstant(args[0], x.name, args[1]),
            .defined => |x| try scope.pushDefinedNode(args[0], args[1], x.what, x.kind),
            .ldrivar => |x| try scope.pushInstanceVariableRead(args[0], x.name),
            .isbuiltin => |x| try scope.pushIsBuiltin(args[0], x.name, x.owner),
            .bindtype => |x| try scope.pushBindType(args[0], if (x.class != null) args[1] else null, x.atoms, x.index, x.count),
            .strivar => |x| try scope.pushInstanceVariableWrite(args[0], x.name, args[1]),
            .ldrselfivar => |x| try scope.pushSelfInstanceVariableRead(x.name),
            .strselfivar => |x| try scope.pushSelfInstanceVariableWrite(x.name, args[0]),
            .ldrglobal, .ldrrglobal => |x| try scope.pushGetGlobalVariable(x.name),
            .strclsivar => |x| try scope.pushClassVariableWrite(args[0], x.name, args[1]),
            .ldrclsivar => |x| try scope.pushClassVariableRead(args[0], x.name),
            .strglobal => |x| blk: {
                try scope.pushSetGlobalVariable(x.name, args[0]);
                break :blk null;
            },
            .toregexp => |x| try scope.pushToRegexp(args[0], x.options, x.enc),
            .anytostring => try scope.pushAnyToString(args[0], args[1]),
            .concatstring => try scope.pushConcatString(args[0], args[1]),
            .newhash => try scope.pushNewHash(args[0]),
            .newarray => try scope.pushNewArray(args[0]),
            .newrange => |x| try scope.pushNewRange(args[0], args[1], x.exclude),

            .ldrep => |x| try scope.pushGetEp(x.depth),
            .ldrlocal => |x| try scope.pushGetLocal(args[0], x.offset),
            .strlocal => |x| blk: {
                try scope.pushSetLocal(args[0], x.offset, args[1]);
                break :blk null;
            },
            .ldrexc => try scope.pushGetException(),
            .strexc => blk: {
                try scope.pushSetException(args[0]);
                break :blk null;
            },

            .pusharg => blk: {
                try self.stack.append(self.arena, args[0]);
                break :blk null;
            },
            .pushcount => blk: {
                try self.stack.append(self.arena, null);
                break :blk null;
            },
            .dropargs => |x| blk: {
                if (!x.dynamic) {
                    if (self.stack.items.len < @as(usize, x.count) + 1) return Error.UnbalancedStack;
                    self.stack.items.len -= @as(usize, x.count) + 1;
                }
                break :blk null;
            },

            .escape_env => try scope.pushEscapeEnv(args[0]),
            .escape_block => try scope.pushEscapeBlock(args[0]),
            .checkblock => try scope.pushCheckBlock(args[0]),
            .ldrblockself => try scope.pushBlockSelf(args[0]),

            .call => |x| try self.buildCall(x, args),
            // `argc` counts the block's `self` slot, and the block itself rode
            // `blk_transfer` — the last register `regOps` named.
            .invokeblock => |x| try scope.pushInvokeBlock(
                args[args.len - 1],
                args[0],
                args[1..x.argc],
                x.pair,
                x.splat,
                x.kwsplat,
            ),
            // No implicit receiver: every argument register is a parameter. The name
            // is not in the sequence — the index into the table is the whole
            // reference — so it comes back from the table.
            .invokebuiltin => |x| blk: {
                if (x.index >= primitive.table.len) break :blk Error.BuiltinIndexOutOfRange;
                break :blk try scope.pushInvokeBuiltin(x.index, primitive.table[x.index].name, args);
            },

            .jump => |x| blk: {
                try scope.pushJump(self.hir_blocks[self.blockAt(x.target)]);
                break :blk null;
            },
            .brif => |x| blk: {
                try scope.pushCond(
                    args[0],
                    self.hir_blocks[self.blockAt(x.truthy)],
                    self.hir_blocks[self.blockAt(x.falsy)],
                );
                break :blk null;
            },
            inline .brcmp, .brcmpi => |x, tag| blk: {
                const rhs = if (tag == .brcmp) args[1] else try self.immediate(Value.fromInt(x.imm));
                const cmp = switch (x.kind) {
                    .lt => try scope.pushLt(args[0], rhs),
                    .lte => try scope.pushLte(args[0], rhs),
                    .gt => try scope.pushGt(args[0], rhs),
                    .gte => try scope.pushGte(args[0], rhs),
                };
                try scope.pushCond(
                    cmp,
                    self.hir_blocks[self.blockAt(x.truthy)],
                    self.hir_blocks[self.blockAt(x.falsy)],
                );
                break :blk null;
            },
            .leave => blk: {
                _ = try scope.pushLeave(args[0]);
                break :blk null;
            },
            .throw => |x| blk: {
                _ = try scope.pushThrow(args[0], x.kind);
                break :blk null;
            },

            .ldrlayout => try scope.pushParamLayout(),
            .paramgiven => try scope.pushParamGiven(args[0]),
            .gather_rest => |x| try scope.pushGatherRest(
                args[args.len - 1],
                x.first,
                args[0 .. args.len - 1],
            ),

            .defmethod => |x| try scope.pushDefineMethod(x.name, try self.child(x.child)),
            .defsmethod => |x| try scope.pushDefinesMethod(
                args[0],
                x.name,
                args[1],
                try self.child(x.child),
            ),
            .defclass => |x| try scope.pushDefineClass(
                args[0],
                x.name,
                args[1],
                args[2],
                try self.child(x.child),
            ),
            .defmodule => |x| try scope.pushDefineModule(
                args[0],
                x.name,
                args[1],
                try self.child(x.child),
            ),
            .defsclass => |x| try scope.pushDefineSingletonClass(
                args[0],
                args[1],
                try self.child(x.child),
            ),
            .makeblock => |x| try scope.pushMakeBlock(
                args[0],
                args[1],
                args[2],
                try self.child(x.child),
            ),

            .mov, .ldrslot, .strslot, .ldrarg, .pushregs, .popregs => unreachable,
        };
    }

    /// A call's arguments, which arrive by two routes: the register window, and — for
    /// a call too wide for it — the value stack.
    fn buildCall(self: *Lifter, x: @FieldType(LirInsn, "call"), args: []const *Insn) !*Insn {
        // Widths spelled out: `@min` against a comptime bound narrows its result type,
        // and `1 + in_regs` then overflows the narrowed one.
        const total: usize = @as(usize, x.argc) - 1; // the receiver is `args[0]`
        const in_regs: usize = @min(total, lir.max_args - 1);
        const overflow: usize = total - in_regs;

        var params: std.ArrayList(*Insn) = .empty;
        defer params.deinit(self.arena);
        const recv: Scope.Receiver = if (x.recv_self) .self else .{ .value = args[0] };
        const passed = if (x.recv_self) args else args[1..];
        try params.appendSlice(self.arena, passed[0..in_regs]);

        // Still on the stack: the `dropargs` that closes the run comes *after* the
        // call. They were pushed in index order with the count on top, so they read
        // back in index order from underneath it.
        if (overflow > 0) {
            const top = self.stack.items.len;
            if (top < overflow + 1) return Error.UnbalancedStack;
            if (self.stack.items[top - 1] != null) return Error.UnbalancedStack;
            for (self.stack.items[top - 1 - overflow .. top - 1]) |slot| {
                try params.append(self.arena, slot orelse return Error.UnbalancedStack);
            }
        }

        // `pushCallWithBlock` copies the parameters into the scope arena but takes the
        // flags as they are, and these names were decoded into the lift's arena.
        const kw_names = try self.scope.arena.allocator().dupe([]const u8, x.kw_names);

        return try self.scope.pushSend(
            recv,
            x.name,
            params.items,
            if (x.has_block) args[args.len - 1] else null,
            .{
                .self_call = x.self_call,
                .super = x.super,
                .has_splat = x.has_splat,
                .has_forward = x.has_forward,
                .has_kwsplat = x.has_kwsplat,
                .dispatch = x.dispatch,
                .vcall = x.vcall,
                .kw_names = kw_names,
                .static = if (x.static) |class| try self.scope.arena.allocator().dupe(u8, class) else null,
                .final = if (x.final) |class| try self.scope.arena.allocator().dupe(u8, class) else null,
                .simple = x.simple,
            },
        );
    }

    fn child(self: *Lifter, index: u16) !*Function {
        const scope = self.rt.newScope();
        defer scope.release();

        const kids = self.iseq.childSlice();
        if (index >= kids.len) return Error.ChildIndexOutOfRange;
        const held = scope.holdRef(kids[index]);

        // The scope's allocator, because `Function.deinit` frees its children with
        // the allocator they were built with and this one becomes a child.
        return try lift(self.scope.allocator, self.rt, held.get().cast(RISeq));
    }

    /// The position the sequence records for `pc`, as an already-resolved origin —
    /// which is all an ISeq keeps, and all a backtrace needs.
    fn originAt(self: *Lifter, pc: u32) !source.OriginId {
        const file = self.file orelse return .none;
        const table = self.scope.origins orelse return .none;
        const pos = self.iseq.positionAt(pc) orelse return .none;
        return try table.intern(self.scope.allocator, .{
            .file = file,
            .pos = .{ .resolved = .{ .line = pos.line, .column = pos.column } },
            .node_id = self.iseq.nodeAt(pc) orelse 0,
        });
    }

    /// A pooled immediate back as the instruction that produces it. Several HIR
    /// instructions lower to the same `ldrimm`, so the tag is all there is to go on
    /// — which is fine, because they differ only in how they spell the same value.
    fn immediate(self: *Lifter, v: Value) !*Insn {
        const scope = self.scope;
        if (v.isNil()) return try scope.pushLoadNil();
        if (v.isTrue()) return try scope.pushLoadTrue();
        if (v.isFalse()) return try scope.pushLoadFalse();
        if (v.isFixnum()) return try scope.pushLoadi(@bitCast(v.toInt()));
        if (v.isFlonum()) return try scope.pushLoadFloat(v.flonumToDouble());
        if (v.isSymbol()) return try scope.pushLoadSymbol(self.rt.id2name(v.toSymbolId()));
        return Error.UnsupportedInstruction;
    }

    // --- locations -------------------------------------------------------------

    fn slotVar(self: *const Lifter, slot: lir.Slot) Var {
        return self.vars[lir.total_regs + slot];
    }

    fn incomingVar(self: *const Lifter, back: u16) Var {
        return self.vars[lir.total_regs + self.slots + (back - 1)];
    }

    fn read(self: *Lifter, b: BlockMap.Id, reg: lir.Reg) !*Insn {
        if (self.killed[reg]) return Error.ReadClobbered;
        return try self.readVar(b, self.vars[reg]);
    }

    fn readVar(self: *Lifter, b: BlockMap.Id, v: Var) !*Insn {
        return (try self.scope.readVariable(v, self.hir_blocks[b])).resolve();
    }

    fn write(self: *Lifter, b: BlockMap.Id, reg: lir.Reg, value: *Insn) !void {
        self.killed[reg] = false;
        try self.writeVar(b, self.vars[reg], value);
    }

    fn writeVar(self: *Lifter, b: BlockMap.Id, v: Var, value: *Insn) !void {
        try self.scope.writeVariable(v, self.hir_blocks[b], value);
    }

    fn killRegisters(self: *Lifter, mask: regalloc.RegSet) void {
        for (&self.killed, 0..) |*k, i| {
            if ((mask >> @intCast(i)) & 1 != 0) k.* = true;
        }
    }

    fn blockAt(self: *const Lifter, pc: lir.Target) BlockMap.Id {
        return self.blocks.blockAt(@intCast(pc));
    }
};

/// Restore the scope's local table from the sequence's own.
///
/// Declaration order is env-slot order, so this is what makes `envSize` come out at
/// the size the frame was built with — and what lets a lifted `getlocal` name a local
/// rather than a slot number.
fn restoreLocals(scope: *Scope, rt: *Runtime, iseq: *RISeq) !void {
    const arena = scope.arena.allocator();
    const locals = try arena.alloc(Local, iseq.local_len);
    // `id2name` hands back the symbol table's copy, which outlives the function.
    for (iseq.localIds(), locals) |id, *l| l.* = .{ .name = rt.id2name(id) };
    try scope.appendLocals(locals);
    scope.locals_in_env = iseq.locals_in_env;
    scope.locals_escape = iseq.locals_escape;
    if (iseq.backref_slot != @import("../../frontend/function.zig").no_backref)
        scope.lifted_backref = .{ .slot = iseq.backref_slot, .depth = iseq.backref_depth };
    for (iseq.outerIds()) |id| try scope.outer_vars.append(arena, rt.id2name(id));
    for (iseq.outerWriteIds()) |id| try scope.outer_writes.append(arena, rt.id2name(id));
    const reassigned = try arena.alloc([]const u8, iseq.reassigned_len);
    for (iseq.reassignedIds(), reassigned) |id, *name| name.* = rt.id2name(id);
    scope.lifted_reassigned = reassigned;

    const kws = iseq.kwNameSlice();
    const kw_names = try arena.alloc([]const u8, kws.len);
    for (kws, kw_names) |sym, *name| name.* = rt.id2name(sym.toSymbolId());
    scope.kw_names = kw_names;
}

/// A machine location an instruction touches: a register, a frame slot, or an
/// incoming argument slot below `fp`.
const Location = union(enum) {
    reg: lir.Reg,
    slot: lir.Slot,
    incoming: u16,
};

/// The locations an instruction writes. The copies name theirs directly; the rest are
/// whatever `regOps` says, plus the registers a call pops as it returns.
fn locationsWritten(insn: LirInsn) Locations {
    var out: Locations = .{};
    switch (insn) {
        .mov => |x| out.add(.{ .reg = x.dst }),
        .ldrslot => |x| out.add(.{ .reg = x.dst }),
        .ldrarg => |x| out.add(.{ .reg = x.dst }),
        .strslot => |x| out.add(.{ .slot = x.slot }),
        .popregs => |x| out.addMask(x.mask),
        else => if (insn.regOps()) |roles| {
            if (roles.write) |reg| out.add(.{ .reg = reg });
            if (insn.savedMask() != 0) {
                if (insn.savedMask() & (1 << lir.ret) != 0) out.add(.{ .reg = lir.ret_scratch });
                out.addMask(insn.savedMask());
            }
        },
    }
    return out;
}

/// A handful of locations, in no particular order.
const Locations = struct {
    // Room for a whole register file, which a call's pops can nearly write.
    buf: [lir.RegOps.max_reads + lir.total_regs]Location = undefined,
    len: u8 = 0,
    idx: u8 = 0,

    fn add(self: *Locations, loc: Location) void {
        self.buf[self.len] = loc;
        self.len += 1;
    }

    fn addMask(self: *Locations, mask: u16) void {
        var m = mask;
        while (m != 0) : (m &= m - 1) self.add(.{ .reg = @intCast(@ctz(m)) });
    }

    fn next(self: *Locations) ?Location {
        if (self.idx >= self.len) return null;
        defer self.idx += 1;
        return self.buf[self.idx];
    }
};

fn locationsRead(insn: LirInsn) Locations {
    var out: Locations = .{};
    switch (insn) {
        .mov => |x| out.add(.{ .reg = x.src }),
        .strslot => |x| out.add(.{ .reg = x.src }),
        .ldrslot => |x| out.add(.{ .slot = x.slot }),
        .ldrarg => |x| out.add(.{ .incoming = x.back }),
        .pushregs => |x| out.addMask(x.mask),
        // A pop writes its registers and reads none. Nothing here models the stack: a
        // run never escapes its block, so both of its ends are inside whichever block
        // this walk is looking at.
        .popregs => {},
        else => if (insn.regOps()) |roles| {
            for (roles.reads()) |reg| out.add(.{ .reg = reg });
        },
    }
    return out;
}

/// One variable per location, in a single table: registers, then frame slots,
/// then incoming argument slots. They stand in for the Ruby locals a compile
/// would have had.
fn locationVars(arena: std.mem.Allocator, scope: *Scope, slots: lir.Slot, argc: u16) ![]const Var {
    const vars = try arena.alloc(Var, lir.total_regs + @as(usize, slots) + argc);
    for (vars) |*v| v.* = try scope.freshVar();
    return vars;
}

const testing = std.testing;
const Process = @import("../../process.zig").Process;
const ascii = @import("../../printers/ascii.zig");

/// Compile `code`, lift the result back, and return both texts for comparison.
///
/// The original is printed from the `Function` the frontend built and the lifted one
/// from the `Function` this file rebuilt, so what the two have in common is only
/// what survived the trip through the ISeq.
///
/// `child` picks a nested sequence — a `def`'s body rather than the toplevel that
/// defines it — since a toplevel is mostly the definition instructions.
const RoundTrip = struct {
    original: []u8,
    lifted: []u8,
    /// Which LIR instructions the sequence actually contained, so a test can say it
    /// exercised what it is named after rather than hoping. A register budget that
    /// turned out not to spill, or a snippet the optimizer flattened, otherwise
    /// passes while testing nothing.
    saw: [@typeInfo(std.meta.Tag(LirInsn)).@"enum".field_names.len]bool,

    fn deinit(self: RoundTrip, mem: std.mem.Allocator) void {
        mem.free(self.original);
        mem.free(self.lifted);
    }

    fn matches(self: RoundTrip) bool {
        return std.mem.eql(u8, self.original, self.lifted);
    }

    fn sawInsn(self: RoundTrip, comptime tag: std.meta.Tag(LirInsn)) bool {
        return self.saw[@backingInt(tag)];
    }

    fn report(self: RoundTrip) void {
        std.debug.print(
            "\n=== compiled ===\n{s}\n=== lifted ===\n{s}\n",
            .{ self.original, self.lifted },
        );
    }
};

fn childOrSelf(v: Value, child: ?usize) *RISeq {
    return if (child) |i| v.cast(RISeq).childSlice()[i].cast(RISeq) else v.cast(RISeq);
}

fn liftRoundTrip(
    mem: std.mem.Allocator,
    vm: *Process,
    code: []const u8,
    child: ?usize,
    regs: usize,
) !RoundTrip {
    const top = try function_mod.compileScope(mem, "test", code);
    defer top.deinit();
    const cfg = if (child) |i| top.children[i] else top;

    const rt = vm.runtime();
    const scope = rt.newScope();
    defer scope.release();

    const held = scope.holdRef(try interpreter.encodeWithRegs(mem, rt, top, regs));
    const back = try lift(mem, rt, childOrSelf(held.get(), child));
    defer back.deinit();

    // The printed HIR says nothing about the frame, so this is the only thing
    // holding the env to its original size — and the size is what decides where
    // spill slots start, so getting it wrong corrupts a local rather than failing.
    if (back.envSize() != cfg.envSize()) {
        std.debug.print(
            "\nenv size changed: compiled {d}, lifted {d}\n",
            .{ cfg.envSize(), back.envSize() },
        );
        return error.LiftedEnvSizeDiffers;
    }
    if (back.locals.len != cfg.locals.len) return error.LiftedLocalTableDiffers;
    for (cfg.locals, back.locals) |want, got| {
        if (!std.mem.eql(u8, want, got)) {
            std.debug.print("\nlocal name changed: {s} -> {s}\n", .{ want, got });
            return error.LiftedLocalTableDiffers;
        }
    }

    var saw: [@typeInfo(std.meta.Tag(LirInsn)).@"enum".field_names.len]bool = @splat(false);
    var decoded = std.heap.ArenaAllocator.init(mem);
    defer decoded.deinit();
    const iseq = childOrSelf(held.get(), child);
    for (iseq.insns()) |word| {
        const insn = try interpreter.toLir(decoded.allocator(), rt, iseq, word);
        saw[@backingInt(std.meta.activeTag(insn))] = true;
    }

    // Positions, end to end. The printed HIR says nothing about them, and what a
    // backtrace actually reads is the line program — so the check is that re-encoding
    // the lifted function produces the same one, byte for byte, over the same path.
    const again = scope.holdRef(try interpreter.encodeWithRegs(mem, rt, back, regs));
    const round = again.get().cast(RISeq);
    // Read again: encoding allocates, and a compacting collection moves the original.
    const orig = childOrSelf(held.get(), child);
    if (!std.mem.eql(u8, orig.originProgram(), round.originProgram()) or
        orig.origin_path != round.origin_path)
    {
        std.debug.print(
            "\nline program changed: {d} rows in, {d} out\n",
            .{ orig.origin_len, round.origin_len },
        );
        return error.LiftedPositionsDiffer;
    }

    const original = try printHir(mem, cfg);
    errdefer mem.free(original);
    return .{ .original = original, .lifted = try printHir(mem, back), .saw = saw };
}

fn printHir(mem: std.mem.Allocator, cfg: *Function) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(mem);
    errdefer out.deinit();
    try ascii.printHir(cfg, mem, .{}, &out.writer);
    return try out.toOwnedSlice();
}

/// Lift and re-encode, without holding the result to the original's text.
///
/// For the one shape that cannot match it: a handler leaving through `next` branches
/// from the pad back to the loop header, and the compiler recorded that edge as it
/// emitted the jump — before the body's own back edge, since the `begin` is the last
/// thing in the body — where the lift records it in walk order, which puts pads last.
/// Each function's phis agree with its own predecessor list, so the two are the same
/// program with one loop phi's operands swapped. What is left worth pinning is that
/// the lift resolves at all, which for these is the whole regression.
fn expectLifts(mem: std.mem.Allocator, vm: *Process, code: []const u8, child: ?usize) !void {
    const top = try function_mod.compileScope(mem, "test", code);
    defer top.deinit();

    const rt = vm.runtime();
    const scope = rt.newScope();
    defer scope.release();

    const held = scope.holdRef(try interpreter.encode(mem, rt, top));
    const iseq = if (child) |i|
        held.get().cast(RISeq).childSlice()[i].cast(RISeq)
    else
        held.get().cast(RISeq);

    const back = try lift(mem, rt, iseq);
    defer back.deinit();
    _ = scope.holdRef(try interpreter.encode(mem, rt, back));
}

fn expectRoundTrip(mem: std.mem.Allocator, vm: *Process, code: []const u8, child: ?usize) !void {
    const both = try expectRoundTripWithRegs(mem, vm, code, child, lir.num_regs);
    both.deinit(mem);
}

fn expectRoundTripWithRegs(
    mem: std.mem.Allocator,
    vm: *Process,
    code: []const u8,
    child: ?usize,
    regs: usize,
) !RoundTrip {
    const both = liftRoundTrip(mem, vm, code, child, regs) catch |err| {
        std.debug.print("\nlift of `{s}` failed: {t}\n", .{ code, err });
        return err;
    };
    errdefer both.deinit(mem);
    if (!both.matches()) {
        both.report();
        return error.LiftedHirDiffers;
    }
    return both;
}

test "what a builtin's self was guarded as survives into the ISeq and back" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    const rt = vm.runtime();

    const top = try function_mod.compileBuiltinScope(mem, "<test>",
        \\ # @rbs self: fix
        \\ def n = succ
    );
    defer top.deinit();

    const scope = rt.newScope();
    defer scope.release();
    const held = scope.holdRef(try interpreter.encode(mem, rt, top));
    const iseq = held.get().cast(RISeq).childSlice()[0].cast(RISeq);
    // Lowering dropped the guard; the ISeq keeps what it said.
    try testing.expect(object.TypeSet.fromBits(@truncate(iseq.self_types)).isOnly(.fixnum));

    const back = try lift(mem, rt, iseq);
    defer back.deinit();
    var guards: usize = 0;
    for (back.blockList()) |bb| {
        var it = bb.instructionIter(.{});
        while (it.next()) |insn| if (insn.data == .guardtype) {
            guards += 1;
            try testing.expect(insn.data.guardtype.types.isOnly(.fixnum));
        };
    }
    try testing.expectEqual(1, guards);
}

test "an object that takes a singleton method is demoted again when lifted" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    const rt = vm.runtime();

    // `a` is live across the definition, so it is saved and restored around it;
    // the restored value is the one the call reads.
    const top = try function_mod.compileScope(mem, "test", "a = []; def a.first = 42; a.first");
    defer top.deinit();

    const scope = rt.newScope();
    defer scope.release();
    const held = scope.holdRef(try interpreter.encode(mem, rt, top));

    const back = try lift(mem, rt, held.get().cast(RISeq));
    defer back.deinit();
    var demotes: usize = 0;
    var first: ?*Insn = null;
    for (back.blockList()) |bb| {
        var it = bb.instructionIter(.{});
        while (it.next()) |insn| switch (insn.data) {
            .demote => demotes += 1,
            .call => |x| if (std.mem.eql(u8, x.name, "first")) {
                first = insn;
            },
            else => {},
        };
    }
    try testing.expectEqual(1, demotes);
    // Bound to `Array#first`, it would skip the singleton method.
    try testing.expectEqual(null, first.?.data.call.flags.static);
}

test "lifting a straight-line function" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try expectRoundTrip(mem, vm, "def f(a); a; end", 0);
    try expectRoundTrip(mem, vm, "def f(a, b, c); b; end", 0);
    try expectRoundTrip(mem, vm, "def f; nil; end", 0);
    try expectRoundTrip(mem, vm, "def f; 1; end", 0);
    try expectRoundTrip(mem, vm, "def f; :sym; end", 0);
    try expectRoundTrip(mem, vm, "def f; 1.5; end", 0);
    try expectRoundTrip(mem, vm, "def f; true; end", 0);
    try expectRoundTrip(mem, vm, "def f; \"lit\"; end", 0);
}

test "lifting a branch rebuilds the merge phi" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Two values reaching one point is the whole reason a lift cannot be a
    // straight transliteration: the register they share has to become a phi.
    try expectRoundTrip(mem, vm, "def f(a); if a; 1; else; 2; end; end", 0);
    try expectRoundTrip(mem, vm, "def f(a, b); if a; if b; 1; else; 2; end; else; 3; end; end", 0);
}

test "lifting a loop closes the back edge" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The header is reached from before the loop and from the bottom of it, so it
    // cannot be sealed when the walk first arrives: the phi for `x` starts empty and
    // is filled when the back edge is walked. Getting this wrong loses the phi
    // silently, which is why it has a test of its own.
    const both = try expectRoundTripWithRegs(mem, vm,
        \\ def f(a)
        \\   x = a
        \\   while x
        \\     x = false
        \\   end
        \\   x
        \\ end
    , 0, lir.num_regs);
    defer both.deinit(mem);

    // Both sides match, so one `phi` in the lifted text means one in each.
    try testing.expect(std.mem.indexOf(u8, both.lifted, "phi") != null);
}

test "lifting follows a value through a spill and back" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Two allocatable registers, so the allocator has to put something in a frame
    // slot. A slot is just another location to the lift, but it is the one reached
    // through `ldrslot`/`strslot` rather than an instruction's own operands.
    // The result is used past the merge, which a return-only merge would let lowering
    // duplicate into each arm, leaving nothing live long enough to spill.
    const both = try expectRoundTripWithRegs(mem, vm,
        \\ def f(a, b, c)
        \\   r = if a
        \\     if b
        \\       c
        \\     else
        \\       a
        \\     end
        \\   else
        \\     b
        \\   end
        \\   r.foo(a, b, c)
        \\ end
    , 0, 2);
    defer both.deinit(mem);

    try testing.expect(both.sawInsn(.strslot));
    try testing.expect(both.sawInsn(.ldrslot));
    try testing.expect(both.sawInsn(.mov));
}

test "lifting a call rebuilds its receiver, arguments and flags" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try expectRoundTrip(mem, vm, "def f(a); a.foo; end", 0);
    try expectRoundTrip(mem, vm, "def f(a, b); a.foo(b, 1, :two); end", 0);
    // An implicit receiver, which is the flag that decides whether a private method
    // is reachable — and is not recoverable from the register window.
    try expectRoundTrip(mem, vm, "def f(a); bar(a); end", 0);
    try expectRoundTrip(mem, vm, "def f(a); a < 1 ? a : 1; end", 0);
}

test "lifting a call reads its overflow arguments off the stack" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Nine arguments and a receiver: the register window holds seven of them and the
    // rest are pushed, with a count slot on top. The `dropargs` that closes the run
    // comes after the call, so they are still on the stack when it is rebuilt.
    const both = try expectRoundTripWithRegs(mem, vm,
        \\ def f(a)
        \\   a.wide(1, 2, 3, 4, 5, 6, 7, 8, 9)
        \\ end
    , 0, lir.num_regs);
    defer both.deinit(mem);

    try testing.expect(both.sawInsn(.pusharg));
    try testing.expect(both.sawInsn(.pushcount));
    try testing.expect(both.sawInsn(.dropargs));
}

test "lifting a call saves and restores the values live across it" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Values live across calls: `one` pops them as it returns, and `wide`, whose
    // overflow arguments sit above them, leaves it to a `popregs`. The lift has to
    // replay both as plain copies.
    const both = try expectRoundTripWithRegs(mem, vm,
        \\ def f(a, b)
        \\   x = a.one
        \\   y = b.wide(1, 2, 3, 4, 5, 6, 7, 8, 9)
        \\   z = b.two
        \\   [x, y, z]
        \\ end
    , 0, 4);
    defer both.deinit(mem);

    try testing.expect(both.sawInsn(.pushregs));
    try testing.expect(both.sawInsn(.popregs));
}

test "lifting an index assignment restores what it saved, with no result to place" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `h` and `k` are read after the `[]=`, so the `cset` saves them around its
    // fallback call. Unlike a call it defines no value for `ret` to hand back.
    const both = try expectRoundTripWithRegs(mem, vm,
        \\ def f(h, k, v)
        \\   h[k] = v
        \\   [h, k]
        \\ end
    , 0, lir.num_regs);
    defer both.deinit(mem);

    try testing.expect(both.sawInsn(.cset));
}

test "lifting a keyword call keeps the names and the splat flags" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Keyword names live on the call site's `CallInfo`, not in the register window,
    // and a site with them is the one shape that does not fit an immediate one.
    try expectRoundTrip(mem, vm, "def f(a); a.kw(b: 1, c: 2); end", 0);
    try expectRoundTrip(mem, vm, "def f(a, r); a.sp(*r); end", 0);
    try expectRoundTrip(mem, vm, "def f(a, &blk); a.yielding(&blk); end", 0);
}

test "lifting a definition lifts the sequence it names" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The toplevel this time, not a child: what is being tested is the `defmethod`
    // itself, which carries only an index into the sequence's children.
    try expectRoundTrip(mem, vm, "def f(a); a; end", null);
    try expectRoundTrip(mem, vm, "def self.g(a); a; end", null);
    try expectRoundTrip(mem, vm, "class C; def m; 1; end; end", null);
    try expectRoundTrip(mem, vm, "module M; X = 1; end", null);
    try expectRoundTrip(mem, vm, "class C; class << self; def m; 1; end; end; end", null);
}

test "lifting a block rebuilds the env it closes over" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A literal block is the case that gives the frame an env at all: the locals are
    // spilled around the call and the block reads them back through its `ep`. This is
    // also the first test where the lifted env size is not zero.
    const both = try expectRoundTripWithRegs(mem, vm,
        \\ def f(list)
        \\   sum = 0
        \\   list.each { |i| sum = sum + i }
        \\   sum
        \\ end
    , 0, lir.num_regs);
    defer both.deinit(mem);

    try testing.expect(both.sawInsn(.makeblock));
    try testing.expect(both.sawInsn(.strlocal));
    try testing.expect(both.sawInsn(.ldrlocal));
}

test "lifting a rest signature rebuilds its prologue" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const both = try expectRoundTripWithRegs(mem, vm, "def f(a, *rest); rest; end", 0, lir.num_regs);
    defer both.deinit(mem);

    try testing.expect(both.sawInsn(.gather_rest));
    try testing.expect(both.sawInsn(.ldrlayout));
}

test "lifting a rescue rebuilds its landing pad" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A pad is entered by unwinding, so nothing branches to it: it has no
    // predecessors to build a phi from, and the values it reads come from before the
    // protected region. Anything the region itself computed reaches it through the
    // env — which is the case the second snippet covers.
    const both = try expectRoundTripWithRegs(mem, vm,
        \\ def f(a)
        \\   x = a
        \\   begin
        \\     x.boom
        \\   rescue => e
        \\     x
        \\   end
        \\ end
    , 0, lir.num_regs);
    defer both.deinit(mem);
    try testing.expect(both.sawInsn(.ldrexc));
    try testing.expect(both.sawInsn(.strexc));

    // Assigned inside the protected body, read in the pad: `writeThrough` mirrors it
    // into the env and the pad reads it back with `getlocal`.
    try expectRoundTrip(mem, vm,
        \\ def f(a)
        \\   begin
        \\     y = a.boom
        \\   rescue => e
        \\     y
        \\   end
        \\ end
    , 0);

    // First assigned inside the rescue, so it is an ordinary SSA value in the pad's
    // own block with nothing to inherit.
    try expectRoundTrip(mem, vm,
        \\ def f(a)
        \\   begin
        \\     a.boom
        \\   rescue => e
        \\     y = 1
        \\     y
        \\   end
        \\ end
    , 0);

    try expectRoundTrip(mem, vm,
        \\ def f(a)
        \\   begin
        \\     a.boom
        \\   ensure
        \\     a.cleanup
        \\   end
        \\ end
    , 0);
}

test "lifting nested regions anchors each pad at the region that opened it" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A whole region inside a handler splits the outer region's protected range, so
    // the outer pad is named by several catch rows and the later ones start at blocks
    // the outer pad's own values are not in scope at — including the inner pad. What
    // the outer pad inherits is only in scope at the earliest row.
    try expectRoundTrip(mem, vm,
        \\ begin
        \\   begin
        \\     raise ArgumentError, "A"
        \\   rescue
        \\     begin
        \\       raise TypeError, "B"
        \\     rescue
        \\       0
        \\     end
        \\     raise
        \\   end
        \\ rescue ArgumentError
        \\   1
        \\ rescue TypeError
        \\   2
        \\ end
    , null);
}

test "lifting a handler that jumps back into its loop keeps the loop ahead of the pad" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `next` out of a handler branches from the pad to the loop header, so the pad
    // reaches nearly the whole function. It must not claim those blocks: the pad is
    // seeded from the block that jumps into its region, which is one of them.
    // `expectLifts` rather than the full comparison for the reason given there.
    try expectLifts(mem, vm,
        \\ def f(a)
        \\   i = 0
        \\   while i < 2
        \\     i = i + 1
        \\     begin
        \\       a.boom
        \\     rescue
        \\       next
        \\     end
        \\   end
        \\   i
        \\ end
    , 0);

    // `break` leaves forwards instead, to a block the loop does not re-enter, so this
    // one does come back identical.
    try expectRoundTrip(mem, vm,
        \\ def f(a)
        \\   i = 0
        \\   while i < 2
        \\     begin
        \\       a.boom
        \\     rescue
        \\       break
        \\     end
        \\   end
        \\   i
        \\ end
    , 0);
}

test "lifting preserves @frozen and @final locks on alias" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try expectRoundTrip(mem, vm,
        \\ class C
        \\   def orig
        \\     1
        \\   end
        \\   # @frozen
        \\   alias fro orig
        \\   # @final
        \\   alias fin orig
        \\ end
    , 0);
}
