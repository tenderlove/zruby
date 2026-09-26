// Rebuilding an SSA HIR `Function` from a compiled sequence.

const std = @import("std");
const lir = @import("lir.zig");
const interpreter = @import("interpreter.zig");
const ir = @import("../../frontend/ir.zig");
const Insn = ir.InstructionListNode;
const Scope = @import("../../frontend/scope.zig").Scope;
const BasicBlock = @import("../../frontend/basic_block.zig").BasicBlock;
const function_mod = @import("../../frontend/function.zig");
const Function = function_mod.Function;
const iseq_mod = @import("../../iseq.zig");
const RISeq = iseq_mod.RISeq;
const Runtime = @import("../../runtime.zig").Runtime;
const Value = @import("../../value.zig").Value;

const LirInsn = lir.LirInsn;
const BlockMap = lir.BlockMap;

pub const Error = error{
    ReadClobbered,
    UnbalancedStack,
    UnsupportedInstruction,
    MissingFrame,
} || error{OutOfMemory};

/// Rebuild `iseq` as an HIR `Function`.
pub fn lift(mem: std.mem.Allocator, rt: *Runtime, iseq: *RISeq) !*Function {
    var arena = std.heap.ArenaAllocator.init(mem);
    defer arena.deinit();

    const insns = try decode(arena.allocator(), rt, iseq);
    std.debug.assert(insns.len > 0);

    var l = try Lifter.init(mem, arena.allocator(), rt, iseq, insns);
    errdefer l.scope.deinit();

    try l.run();
    return try l.scope.cfg(mem);
}

fn decode(arena: std.mem.Allocator, rt: *Runtime, iseq: *RISeq) ![]LirInsn {
    const out = try arena.alloc(LirInsn, iseq.insn_len);
    for (iseq.insns(), out) |word, *slot| slot.* = try interpreter.toLir(arena, rt, iseq, word);
    return out;
}

/// The frame's slot count, which only `pushframe` records.
fn frameSlots(insns: []const LirInsn) !lir.Slot {
    for (insns) |insn| {
        switch (insn) {
            .pushframe => |f| return f.slots,
            else => {},
        }
    }
    return Error.MissingFrame;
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

    names: [][]const u8,
    slots: lir.Slot,
    argc: u16,

    stack: std.ArrayList(*Insn),

    killed: [lir.total_regs]bool = @splat(false),

    fn init(
        mem: std.mem.Allocator,
        arena: std.mem.Allocator,
        rt: *Runtime,
        iseq: *RISeq,
        insns: []const LirInsn,
    ) !Lifter {
        const blocks = try BlockMap.of(arena, insns, iseq.catchTable());
        const slots = try frameSlots(insns);
        const argc = iseq.arity.argc();

        const scope = try Scope.init(mem, 0, rt.id2name(iseq.name), null, &.{});
        scope.arity = iseq.arity;
        scope.trusted = iseq.trusted;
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
            .names = try locationNames(arena, slots, argc),
            .slots = slots,
            .argc = argc,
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
        for (0..self.argc) |i| {
            const param = try self.scope.pushGetParam(i);
            if (i < lir.max_args) {
                try self.write(0, lir.arg(@intCast(i)), param);
            } else {
                // `back = argc - index + 1`, the offset `homeOf` gives an overflow
                // parameter and the one `ldrarg` reads it back at.
                try self.writeName(0, self.incomingName(@intCast(self.argc - i + 1)), param);
            }
        }
    }

    fn reversePostOrder(self: *Lifter) ![]const BlockMap.Id {
        const n = self.blocks.count();
        const order = try self.arena.alloc(BlockMap.Id, n);
        const seen = try self.arena.alloc(bool, n);
        @memset(seen, false);

        // Iterative post-order, so a deeply nested sequence cannot overflow the
        // stack: each frame remembers how many successors it has already taken.
        const Frame = struct { block: BlockMap.Id, next: u8 };
        var work: std.ArrayList(Frame) = .empty;
        defer work.deinit(self.arena);

        var filled: usize = n;
        try work.append(self.arena, .{ .block = 0, .next = 0 });
        seen[0] = true;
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
            filled -= 1;
            order[filled] = top.block;
            _ = work.pop();
        }

        // Unreachable blocks never entered the walk, so the front of `order` is still
        // untouched; hand back only the part that was filled.
        return order[filled..];
    }

    fn walk(self: *Lifter, b: BlockMap.Id) !void {
        // Braun: seal as soon as every predecessor is known. In reverse post-order
        // that is already true for everything but a loop header, which seals later,
        // when `walk` reaches the block holding its back edge.
        if (!self.sealed[b] and self.preds_seen[b] == self.preds_total[b]) try self.seal(b);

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

        // A copy computes nothing: it moves a value between two locations, and all
        // that happens here is that the destination starts naming the same value.
        const roles = insn.regOps() orelse return try self.copy(b, insn);

        var ops: [lir.RegOps.max_reads]*Insn = undefined;
        for (roles.reads(), 0..) |reg, i| ops[i] = try self.read(b, reg);
        const args = ops[0..roles.reads().len];

        // Before the write, so a result landing in a register the call clobbered
        // survives, and after the reads, which happened while it still held them.
        if (insn.reenters()) self.killRegisters();

        const result = try self.build(insn, args);
        if (roles.write) |reg| try self.write(b, reg, result orelse unreachable);
    }

    fn copy(self: *Lifter, b: BlockMap.Id, insn: LirInsn) !void {
        switch (insn) {
            .mov => |x| try self.write(b, x.dst, try self.read(b, x.src)),
            .ldrslot => |x| try self.write(b, x.dst, try self.readName(b, self.slotName(x.slot))),
            .strslot => |x| try self.writeName(b, self.slotName(x.slot), try self.read(b, x.src)),
            .ldrarg => |x| try self.write(b, x.dst, try self.readName(b, self.incomingName(x.back))),
            // `a` first, so `b` ends up on top — `pop2` mirrors it.
            .push2 => |x| {
                try self.stack.append(self.arena, try self.read(b, x.a));
                try self.stack.append(self.arena, try self.read(b, x.b));
            },
            .pop2 => |x| {
                if (self.stack.items.len < 2) return Error.UnbalancedStack;
                try self.write(b, x.a, self.stack.pop().?);
                try self.write(b, x.b, self.stack.pop().?);
            },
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
            .aref => try scope.pushAref(args[0], args[1]),
            .aset => blk: {
                try scope.pushAset(args[0], args[1], args[2]);
                break :blk null;
            },
            .alias => blk: {
                try scope.pushAliasMethod(args[0], args[1], args[2]);
                break :blk null;
            },
            .dup => |x| try scope.pushDup(args[0], x.layout),
            .tst => try scope.pushTest(args[0]),
            .not => try scope.pushNot(args[0]),
            .intern => try scope.pushIntern(args[0]),
            .eql => try scope.pushEql(args[0], args[1]),
            .gte => try scope.pushGte(args[0], args[1]),
            .gt => try scope.pushGt(args[0], args[1]),
            .lte => try scope.pushLte(args[0], args[1]),
            .lt => try scope.pushLt(args[0], args[1]),
            .istype => |x| try scope.pushIsTypeSet(args[0], x.types),
            .guardtype => |x| try scope.pushGuardType(args[0], x.types),
            .coerce_to => |x| try scope.pushCoerceTo(args[0], x.types),
            .fixadd => try scope.pushFixnumAdd(args[0], args[1]),
            .fixaddi => |x| try scope.pushFixnumAddImm(args[0], x.imm),

            .ldrimm => |x| switch (x.val) {
                .imm => |v| try self.immediate(v),
                .str => |str| try scope.pushLoadString(str.bytes, str.enc),
                .encoding => |e| try scope.pushLoadEncoding(e),
                .regexp => |re| try scope.pushLoadRegexp(re.bytes, re.enc, re.options),
            },
            .ldrsym => |x| try scope.pushLoadSymbol(x.name),
            .ldrcref => try scope.pushLoadCref(),
            .ldrfrozencore => try scope.pushLoadFrozenCore(),
            .ldrrootcbase => try scope.pushLoadRootCbase(),
            .ldrblock => try scope.pushLoadBlock(),
            .ldrcbase => try scope.pushGetCbase(args[0]),
            .ldrconst => |x| try scope.pushGetConstant(args[0], x.name),
            .strconst => |x| try scope.pushSetConstant(args[0], x.name, args[1]),
            .defined => |x| try scope.pushDefinedNode(args[0], x.what, x.kind),
            .ldrivar => |x| try scope.pushInstanceVariableRead(args[0], x.name),
            .strivar => |x| try scope.pushInstanceVariableWrite(args[0], x.name, args[1]),
            .ldrglobal => |x| try scope.pushGetGlobalVariable(x.name),
            .strglobal => |x| blk: {
                try scope.pushSetGlobalVariable(x.name, args[0]);
                break :blk null;
            },
            .getbackref => |x| try scope.pushGetBackref(x.which),
            .toregexp => |x| try scope.pushToRegexp(args[0], x.options),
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
            .leave => |x| blk: {
                _ = try scope.pushLeaveFrom(args[0], x.depth);
                break :blk null;
            },

            // Not yet, and each for a reason of its own: an argument list is
            // spread across the convention rather than named here, a definition
            // names a child sequence that has to be lifted too, and a parameter
            // prologue past a plain signature needs the callee's arity to read.
            .call,
            .invokeblock,
            .invokebuiltin,
            .pusharg,
            .pushcount,
            .dropargs,
            .gather_rest,
            .paramgiven,
            .ldrlayout,
            .defmethod,
            .defsmethod,
            .defclass,
            .defsclass,
            .defmodule,
            .makeblock,
            // These four would be one line each, but they only ever appear beside
            // a `makeblock`, so there is nothing to exercise them yet.
            .escape_env,
            .escape_block,
            .checkblock,
            .ldrblockself,
            => Error.UnsupportedInstruction,

            .mov, .ldrslot, .strslot, .ldrarg, .push2, .pop2 => unreachable,
        };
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

    fn slotName(self: *const Lifter, slot: lir.Slot) []const u8 {
        return self.names[lir.total_regs + slot];
    }

    fn incomingName(self: *const Lifter, back: u16) []const u8 {
        return self.names[lir.total_regs + self.slots + (back - 1)];
    }

    fn read(self: *Lifter, b: BlockMap.Id, reg: lir.Reg) !*Insn {
        if (self.killed[reg]) return Error.ReadClobbered;
        return try self.readName(b, self.names[reg]);
    }

    fn readName(self: *Lifter, b: BlockMap.Id, name: []const u8) !*Insn {
        return (try self.scope.readVariable(name, self.hir_blocks[b])).resolve();
    }

    fn write(self: *Lifter, b: BlockMap.Id, reg: lir.Reg, value: *Insn) !void {
        self.killed[reg] = false;
        try self.writeName(b, self.names[reg], value);
    }

    fn writeName(self: *Lifter, b: BlockMap.Id, name: []const u8, value: *Insn) !void {
        try self.scope.writeVariable(name, self.hir_blocks[b], value);
    }

    fn killRegisters(self: *Lifter) void {
        @memset(&self.killed, true);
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
    const names = try arena.alloc([]const u8, iseq.local_len);
    // `id2name` hands back the symbol table's copy, which outlives the function.
    for (iseq.localIds(), names) |id, *name| name.* = rt.id2name(id);
    scope.locals = names;
    scope.locals_in_env = iseq.locals_in_env;
}

/// One name per location, in a single table: registers, then frame slots, then
/// incoming argument slots. Braun keys on names, so these stand in for the Ruby
/// locals a compile would have had.
fn locationNames(arena: std.mem.Allocator, slots: lir.Slot, argc: u16) ![][]const u8 {
    const total = lir.total_regs + @as(usize, slots) + argc;
    const names = try arena.alloc([]const u8, total);
    for (names, 0..) |*name, i| {
        name.* = if (i < lir.total_regs)
            try std.fmt.allocPrint(arena, "%r{d}", .{i})
        else if (i < lir.total_regs + slots)
            try std.fmt.allocPrint(arena, "%s{d}", .{i - lir.total_regs})
        else
            try std.fmt.allocPrint(arena, "%in{d}", .{i - lir.total_regs - slots});
    }
    return names;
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
    const iseq = if (child) |i|
        held.get().cast(RISeq).childSlice()[i].cast(RISeq)
    else
        held.get().cast(RISeq);

    const back = try lift(mem, rt, iseq);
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
    for (iseq.insns()) |word| {
        const insn = try interpreter.toLir(decoded.allocator(), rt, iseq, word);
        saw[@backingInt(std.meta.activeTag(insn))] = true;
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
    const both = try expectRoundTripWithRegs(mem, vm,
        \\ def f(a, b, c)
        \\   if a
        \\     if b
        \\       c
        \\     else
        \\       a
        \\     end
        \\   else
        \\     b
        \\   end
        \\ end
    , 0, 2);
    defer both.deinit(mem);

    try testing.expect(both.sawInsn(.strslot));
    try testing.expect(both.sawInsn(.ldrslot));
    try testing.expect(both.sawInsn(.mov));
}
