const std = @import("std");
const encoding = @import("../../encoding.zig");
const regexp = @import("../../regexp.zig");
pub const Value = @import("../../value.zig").Value;
const function_mod = @import("../../frontend/function.zig");
const Function = function_mod.Function;
const Interval = function_mod.Interval;
const BasicBlock = @import("../../frontend/basic_block.zig").BasicBlock;
const ir = @import("../../frontend/ir.zig");
const Insn = ir.InstructionListNode;
const parcopy = @import("../../utils/parcopy.zig");
const UnionFind = @import("../../utils/union_find.zig").UnionFind;
const regalloc = @import("../regalloc.zig");
const primitive = @import("../../primitive.zig");
const CatchEntry = @import("../../iseq.zig").CatchEntry;
const source = @import("../../source.zig");
const object = @import("../../object.zig");
const OriginId = source.OriginId;

pub const Reg = u16;

pub const Slot = u16;

pub const num_regs: Reg = 16;
pub const reload_a: Reg = num_regs;
pub const reload_b: Reg = num_regs + 1;
pub const reload_c: Reg = num_regs + 2;
pub const parcopy_spare: Reg = num_regs + 3;
/// The argument parcopy is finished by the time this is needed, so it could
/// share `parcopy_spare` — but only for that reason, so it gets its own.
pub const ret_scratch: Reg = num_regs + 4;
/// Where a call site stages the block it passes.
pub const blk_transfer: Reg = num_regs + 5;

/// Size of the whole register file: the allocatable set plus the six scratch
/// registers above it. One named size, so a consumer that has to bound a register
/// (an encoder narrowing `Reg` to a byte, a shadow stack in `verify`) has something
/// to bound it *by* instead of repeating `num_regs + 6`.
pub const total_regs: Reg = num_regs + 6;

comptime {
    std.debug.assert(blk_transfer == total_regs - 1);
}

const reload_regs = [_]Reg{ reload_a, reload_b, reload_c };

/// Arguments arrive in the bottom of the allocatable file and the result comes
/// back in `arg(0)`, as on arm64. Being *inside* the allocatable set is what
/// makes a copy an identity whenever the allocator already put the value where
/// the convention wants it — and it is why `getparam` cannot exist: an
/// instruction that reads "argument N" has no way to say that registers
/// `0..argc-1` are spoken for before the first definition.
pub const max_args: u8 = 8; // including the receiver
pub const ret: Reg = 0;

/// The argument window and `ret`: what a call that stages `argc` arguments
/// overwrites even when it runs no Ruby.
pub fn argWindow(argc: u8) regalloc.RegSet {
    const n: u6 = @intCast(@min(argc, max_args));
    return ((@as(regalloc.RegSet, 1) << n) - 1) | (@as(regalloc.RegSet, 1) << ret);
}

pub fn arg(index: u8) Reg {
    std.debug.assert(index < max_args);
    return index;
}

comptime {
    std.debug.assert(max_args <= num_regs);
}

pub const Target = u32;

pub const unresolved: Target = std.math.maxInt(Target);

pub const Frame = struct {
    slots: Slot,
    preserved: []const Reg,
};

/// Shared by `checkblock` and `ldrblockself` so the printer and the encoder can
/// capture both prongs in one arm — the same reason `Frame` is a named type.
pub const BlockOp = struct {
    dst: Reg,
    src: Reg,
};

pub const Immediate = union(enum) {
    imm: Value,
    str: Str,
    big: Big,
    /// A Float literal no flonum can hold, boxed when the pool is built.
    float: f64,
    encoding: encoding.Index,
    regexp: Re,
    /// A `callstatic` site's pair: the builtin class it is bound to, then the method,
    /// which stays nil until `Runtime.linkStaticCalls` looks it up on that class.
    class: []const u8,
    method: []const u8,

    pub const Str = struct { bytes: []const u8, enc: encoding.Index };
    pub const Big = struct { digits: []const u64, negative: bool };
    pub const Re = struct { bytes: []const u8, enc: encoding.Index, options: regexp.Options };

    pub fn eql(self: Immediate, other: Immediate) bool {
        return switch (self) {
            .imm => |v| other == .imm and other.imm == v,
            .str => |b| other == .str and other.str.enc == b.enc and std.mem.eql(u8, other.str.bytes, b.bytes),
            .big => |b| other == .big and other.big.negative == b.negative and std.mem.eql(u64, other.big.digits, b.digits),
            // By bits: `-0.0` is not `0.0`, and a NaN is still the same literal.
            .float => |d| other == .float and @as(u64, @bitCast(other.float)) == @as(u64, @bitCast(d)),
            .encoding => |e| other == .encoding and other.encoding == e,
            .regexp => |r| other == .regexp and other.regexp.enc == r.enc and
                std.meta.eql(other.regexp.options, r.options) and
                std.mem.eql(u8, other.regexp.bytes, r.bytes),
            .class => |n| other == .class and std.mem.eql(u8, other.class, n),
            .method => |n| other == .method and std.mem.eql(u8, other.method, n),
        };
    }
};

pub const CmpKind = enum { lt, lte, gt, gte };

pub const LirInsn = union(enum) {
    alen: struct { dst: Reg, src: Reg },
    mov: struct { dst: Reg, src: Reg },
    ldrslot: struct { dst: Reg, slot: Slot },
    strslot: struct { slot: Slot, src: Reg },
    ldrcref: struct { dst: Reg },
    ldrfrozencore: struct { dst: Reg },
    ldrrootcbase: struct { dst: Reg },
    ldrblock: struct { dst: Reg, maybe_bmethod: bool = false },

    ldrimm: struct { dst: Reg, val: Immediate },
    dup: struct { dst: Reg, src: Reg, layout: object.Layout },
    toregexp: struct { dst: Reg, src: Reg, options: regexp.Options },
    getbackref: struct { dst: Reg, which: regexp.Backref },
    anytostring: struct { dst: Reg, recv: Reg, str: Reg },
    concatstring: struct { dst: Reg, lhs: Reg, rhs: Reg },
    ldrsym: struct { dst: Reg, name: []const u8 },
    ldrconst: struct { dst: Reg, owner: Reg, name: []const u8 },
    defined: struct { dst: Reg, on: Reg, caller: Reg, what: []const u8, kind: ir.DefinedKind },
    strconst: struct { owner: Reg, name: []const u8, src: Reg },
    ldrcbase: struct { dst: Reg, cref: Reg },
    tst: struct { dst: Reg, src: Reg },
    gte: struct { dst: Reg, lhs: Reg, rhs: Reg },
    gt: struct { dst: Reg, lhs: Reg, rhs: Reg },
    lte: struct { dst: Reg, lhs: Reg, rhs: Reg },
    lt: struct { dst: Reg, lhs: Reg, rhs: Reg },
    not: struct { dst: Reg, src: Reg },
    intern: struct { dst: Reg, src: Reg },
    eql: struct { dst: Reg, lhs: Reg, rhs: Reg },
    istype: struct { dst: Reg, src: Reg, types: object.TypeSet },
    checktype: struct { dst: Reg, src: Reg, types: object.TypeSet },
    checkcmp: struct { dst: Reg, src: Reg, lhs: Reg, rhs: Reg },
    checkdecl: struct { dst: Reg, src: Reg, class: ?Reg, types: object.TypeSet },
    add: struct { dst: Reg, lhs: Reg, rhs: Reg },
    sub: struct { dst: Reg, lhs: Reg, rhs: Reg },
    mul: struct { dst: Reg, lhs: Reg, rhs: Reg },
    div: struct { dst: Reg, lhs: Reg, rhs: Reg },
    satadd: struct { dst: Reg, src: Reg, imm: i16 },
    /// `add` and `sub` with a constant right-hand side, which then needs no register.
    addi: struct { dst: Reg, src: Reg, imm: i16 },
    subi: struct { dst: Reg, src: Reg, imm: i16 },
    fixsign: struct { dst: Reg, src: Reg },
    defmethod: struct { cref: Reg, name: []const u8, child: u16 },
    defsmethod: struct { recv: Reg, cref: Reg, name: []const u8, child: u16 },
    defmodule: struct { cbase: Reg, cref: Reg, name: []const u8, child: u16 },
    defclass: struct { cbase: Reg, cref: Reg, super: Reg, name: []const u8, child: u16 },
    defsclass: struct { recv: Reg, cref: Reg, child: u16 },

    makeblock: struct { dst: Reg, self: Reg, cref: Reg, ep: Reg, child: u16 },
    escape_env: struct { dst: Reg, cur: Reg },
    escape_block: struct { dst: Reg, cur: Reg },
    checkblock: BlockOp,
    ldrblockself: BlockOp,
    invokeblock: struct { argc: u8, pair: bool, splat: bool = false, saved: u16 = 0 },

    /// Receiver in `arg(0)`, arguments in `arg(1)`..`arg(argc-1)`, result in
    /// `ret` — all moved into place by `mov`s the lowering emits, so nothing
    /// here names a register. `argc` counts the receiver. When `has_block`, the
    /// block value was staged in `blk_transfer` by the same copies; the callee's
    /// frame push moves it into the frame's block slot.
    call: struct { name: []const u8, argc: u8, has_block: bool = false, self_call: bool = true, super: bool = false, has_splat: bool = false, has_forward: bool = false, has_kwsplat: bool = false, dispatch: bool = false, kw_names: []const []const u8 = &.{}, saved: u16 = 0, static: ?[]const u8 = null, final: ?[]const u8 = null, simple: bool = false },

    /// Push the registers in `mask`, lowest first. A call's `saved` pops them when it
    /// returns, moving `ret` to `ret_scratch` first; otherwise a `popregs` does.
    pushregs: RegMask,
    popregs: RegMask,

    pushframe: Frame,
    popframe: Frame,

    jump: struct { target: Target },
    brif: struct { cond: Reg, truthy: Target, falsy: Target },
    /// A comparison only its branch reads, folded into it: no boolean is made.
    brcmp: struct { kind: CmpKind, lhs: Reg, rhs: Reg, truthy: Target, falsy: Target },
    brcmpi: struct { kind: CmpKind, lhs: Reg, imm: i16, truthy: Target, falsy: Target },
    /// Emit `popframe` immediately before each of these rather than
    /// folding it in: one function can return from several places, and an
    /// explicit teardown per return is what makes a missing one visible.
    leave: struct { src: Reg },
    throw: struct { src: Reg, kind: ir.ThrowKind },

    /// Get the ep at `depth` and write it to `dst`.
    /// `depth == 0` is this frame's own env
    /// base; `depth > 0` follows the block's `RBlock.ep` chain.
    ldrep: struct { dst: Reg, depth: u16 },

    /// Load/store a local at `ep[offset]`, where `ep` came from `ldrep`. See
    /// `Function.env_size`.
    ldrlocal: struct { dst: Reg, ep: Reg, offset: u16 },
    strlocal: struct { ep: Reg, offset: u16, src: Reg },
    ldrexc: struct { dst: Reg },
    strexc: struct { src: Reg },
    newhash: struct { dst: Reg, size: Reg },
    newarray: struct { dst: Reg, size: Reg },
    newrange: struct { dst: Reg, begin: Reg, end: Reg, exclude: bool },
    aset: Store,
    aget: struct { dst: Reg, recv: Reg, key: Reg },
    hset: Store,
    /// `Hash#[]`, answering in `ret`: the key's `hash`/`eql?` may run Ruby.
    hget: Fetch,
    cset: struct { recv: Reg, key: Reg, value: Reg, saved: u16 = 0 },
    cget: Fetch,
    alias: struct { cref: Reg, new_name: Reg, old_name: Reg },
    strivar: struct { recv: Reg, name: []const u8, src: Reg },
    ldrivar: struct { dst: Reg, recv: Reg, name: []const u8 },
    strclsivar: struct { recv: Reg, name: []const u8, src: Reg },
    ldrclsivar: struct { dst: Reg, recv: Reg, name: []const u8 },
    invokebuiltin: struct { index: u16, argc: u8, saved: u16 = 0 },
    strglobal: struct { name: []const u8, src: Reg },
    ldrglobal: struct { dst: Reg, name: []const u8 },
    pusharg: struct { src: Reg },
    pushcount: struct { count: u16 },
    ldrarg: struct { dst: Reg, back: u16 },
    // `dynamic` means the args + count were pushed by the VM at a splat call, not
    // by this LIR, so the compile-time verifier/checker leave their stack model
    // untouched. Either way the runtime reads the count off the stack.
    dropargs: struct { count: u16, dynamic: bool = false },
    ldrlayout: struct { dst: Reg },
    paramgiven: struct { dst: Reg, src: Reg },
    gather_rest: struct { dst: Reg, first: u16, layout: Reg },

    pub const Store = struct { recv: Reg, key: Reg, value: Reg };
    pub const RegMask = struct { mask: u16 };
    pub const Fetch = struct { recv: Reg, key: Reg, saved: u16 = 0 };

    /// What a `pushregs` before this op saved, for the op to restore as it returns.
    pub fn savedMask(self: LirInsn) u16 {
        return switch (self) {
            inline .call, .invokeblock, .invokebuiltin, .hget, .cset, .cget => |x| x.saved,
            else => 0,
        };
    }

    // Get the regs a particular insn is working with.  If the instruction is just
    // moving regs around (mov, spill/reload/push/pop) then it returns null
    pub fn regOps(insn: LirInsn) ?RegOps {
        var op: RegOps = .{};
        switch (insn) {
            .mov, .ldrslot, .strslot, .ldrarg, .pushregs, .popregs => return null,

            // No operands and no result: control flow, frame setup, and the stack
            // bookkeeping around an argument run.
            .pushframe, .popframe, .jump, .dropargs, .pushcount => {},

            .alen => |x| {
                op.read(x.src);
                op.writes(x.dst);
            },
            .alias => |x| {
                op.read(x.cref);
                op.read(x.new_name);
                op.read(x.old_name);
            },
            .aset, .hset => |x| {
                op.read(x.recv);
                op.read(x.key);
                op.read(x.value);
            },
            .aget => |x| {
                op.read(x.recv);
                op.read(x.key);
                op.writes(x.dst);
            },
            .hget, .cget => |x| {
                op.read(x.recv);
                op.read(x.key);
                op.writes(ret);
            },
            .cset => |x| {
                op.read(x.recv);
                op.read(x.key);
                op.read(x.value);
            },
            .strconst => |x| {
                op.read(x.owner);
                op.read(x.src);
            },
            .strivar => |x| {
                op.read(x.recv);
                op.read(x.src);
            },
            .strclsivar => |x| {
                op.read(x.recv);
                op.read(x.src);
            },
            .ldrclsivar => |x| {
                op.read(x.recv);
                op.writes(x.dst);
            },
            .ldrivar => |x| {
                op.read(x.recv);
                op.writes(x.dst);
            },
            .strglobal => |x| op.read(x.src),
            .strlocal => |x| {
                op.read(x.ep);
                op.read(x.src);
            },
            .defmethod => |x| op.read(x.cref),
            .defsmethod => |x| {
                op.read(x.recv);
                op.read(x.cref);
            },
            .brif => |x| op.read(x.cond),
            .brcmp => |x| {
                op.read(x.lhs);
                op.read(x.rhs);
            },
            .brcmpi => |x| op.read(x.lhs),
            .leave => |x| op.read(x.src),
            .throw => |x| op.read(x.src),
            .strexc => |x| op.read(x.src),
            .pusharg => |x| op.read(x.src),
            .ldrconst => |x| {
                op.read(x.owner);
                op.writes(x.dst);
            },
            .defined => |x| {
                op.read(x.on);
                op.read(x.caller);
                op.writes(x.dst);
            },
            .ldrcbase => |x| {
                op.read(x.cref);
                op.writes(x.dst);
            },
            .tst => |x| {
                op.read(x.src);
                op.writes(x.dst);
            },
            .not => |x| {
                op.read(x.src);
                op.writes(x.dst);
            },
            .intern => |x| {
                op.read(x.src);
                op.writes(x.dst);
            },
            .istype => |x| {
                op.read(x.src);
                op.writes(x.dst);
            },
            .checktype => |x| {
                op.read(x.src);
                op.writes(x.dst);
            },
            .checkcmp => |x| {
                op.read(x.src);
                op.read(x.lhs);
                op.read(x.rhs);
                op.writes(x.dst);
            },
            .checkdecl => |x| {
                op.read(x.src);
                if (x.class) |k| op.read(k);
                op.writes(x.dst);
            },
            .fixsign => |x| {
                op.read(x.src);
                op.writes(x.dst);
            },
            .paramgiven => |x| {
                op.read(x.src);
                op.writes(x.dst);
            },
            inline .satadd, .addi, .subi => |x| {
                op.read(x.src);
                op.writes(x.dst);
            },
            .dup => |x| {
                op.read(x.src);
                op.writes(x.dst);
            },
            .toregexp => |x| {
                op.read(x.src);
                op.writes(x.dst);
            },
            inline .checkblock, .ldrblockself => |x| {
                op.read(x.src);
                op.writes(x.dst);
            },
            inline .eql, .gte, .gt, .lte, .lt, .add, .sub, .mul, .div => |x| {
                op.read(x.lhs);
                op.read(x.rhs);
                op.writes(x.dst);
            },
            .concatstring => |x| {
                op.read(x.lhs);
                op.read(x.rhs);
                op.writes(x.dst);
            },
            .anytostring => |x| {
                op.read(x.recv);
                op.read(x.str);
                op.writes(x.dst);
            },
            .newhash => |x| {
                op.read(x.size);
                op.writes(x.dst);
            },
            .newarray => |x| {
                op.read(x.size);
                op.writes(x.dst);
            },
            .newrange => |x| {
                op.read(x.begin);
                op.read(x.end);
                op.writes(x.dst);
            },
            .ldrlocal => |x| {
                op.read(x.ep);
                op.writes(x.dst);
            },
            .makeblock => |x| {
                op.read(x.self);
                op.read(x.cref);
                op.read(x.ep);
                op.writes(x.dst);
            },
            .escape_env => |x| {
                op.read(x.cur);
                op.writes(x.dst);
            },
            .escape_block => |x| {
                op.read(x.cur);
                op.writes(x.dst);
            },

            // These re-enter the interpreter, so their result comes back in `ret` like a
            // call's rather than in a register they name.
            .defmodule => |x| {
                op.read(x.cbase);
                op.read(x.cref);
                op.writes(ret);
            },
            .defclass => |x| {
                op.read(x.cbase);
                op.read(x.cref);
                op.read(x.super);
                op.writes(ret);
            },
            .defsclass => |x| {
                op.read(x.recv);
                op.read(x.cref);
                op.writes(ret);
            },

            // Definitions with nothing to read: the value comes from a pool, from the
            // frame, or from the VM.
            inline .ldrimm,
            .getbackref,
            .ldrsym,
            .ldrcref,
            .ldrfrozencore,
            .ldrrootcbase,
            .ldrblock,
            .ldrexc,
            .ldrglobal,
            .ldrep,
            .ldrlayout,
            => |x| op.writes(x.dst),

            // The receiver in `arg(0)` and the arguments above it, as many as the window
            // holds — the rest were pushed, and `pusharg` accounted for them one at a
            // time. The block, when there is one, was staged in `blk_transfer`.
            .call => |x| {
                op.readArgs(0, @intCast(@min(x.argc, max_args)));
                if (x.has_block) op.read(blk_transfer);
                op.writes(ret);
            },
            // `argc` counts the block's `self` slot, and the block itself always rides
            // `blk_transfer`. An overflowing `invokeblock` is rejected at lowering, so
            // the whole window is always register-resident.
            .invokeblock => |x| {
                op.readArgs(0, x.argc);
                op.read(blk_transfer);
                op.writes(ret);
            },
            // No implicit receiver: `argc` is the primitive's own parameter count.
            .invokebuiltin => |x| {
                op.readArgs(0, x.argc);
                op.writes(ret);
            },
            // Every argument register from `first` up, because that is exactly the set
            // the prologue handed it: the frontend builds its slot list as
            // `getparam(first)..getparam(max_args - 1)`, so the count is not stored.
            // Then the layout, which is where the caller's real argument count is.
            .gather_rest => |x| {
                op.readArgs(@intCast(x.first), max_args);
                op.read(x.layout);
                op.writes(x.dst);
            },
        }
        return op;
    }

    /// Must stay in step with `effect.bits.Reenter` on the HIR side, which is where
    /// the allocator reads the same fact from.
    pub fn reenters(self: LirInsn) bool {
        return switch (self) {
            .invokebuiltin => |x| primitive.table[x.index].reenters,
            .call,
            .invokeblock,
            .hget,
            .cset,
            .cget,
            .defclass,
            .defsclass,
            .defmodule,
            .defmethod,
            .defsmethod,
            .alias,
            => true,
            else => false,
        };
    }

    /// Registers the op overwrites besides its write: every one when it re-enters,
    /// the argument window for a leaf primitive.
    pub fn clobbered(self: LirInsn) regalloc.RegSet {
        if (self.reenters()) return regalloc.all_regs;
        return switch (self) {
            .invokebuiltin => |x| argWindow(x.argc),
            else => 0,
        };
    }
};

/// Allocate registers for `func` and lower it to a flat LIR.
pub fn compile(mem: std.mem.Allocator, func: *Function) !Compiled {
    return compileWithRegs(mem, func, num_regs);
}

pub fn compileWithRegs(mem: std.mem.Allocator, func: *Function, regs: usize) !Compiled {
    std.debug.assert(regs > 0 and regs <= num_regs);

    try func.dropGuards();
    try func.duplicateReturns();
    var info = try func.analyze(mem);
    defer info.deinit();

    var built = try func.buildIntervals(mem, &info);
    defer built.deinit(mem);
    const intervals = built.intervals;

    detachOverflowParams(intervals, func);
    try hintCallingConvention(intervals, func);
    markHandlerLiveIn(intervals, func, &info);
    const spills = try regalloc.linearScan(mem, intervals, regs);
    try verifyHandlerLiveIn(intervals, func, &info);

    const sites = try mem.alloc(regalloc.CallSite, built.call_sites.len);
    defer mem.free(sites);
    for (sites, built.call_sites) |*site, c| site.* = .{ .pos = c.id, .clobbers = switch (c.clobbers) {
        .none => unreachable,
        .all => regalloc.all_regs,
        .args => |n| argWindow(n),
    } };
    const save_sets = try regalloc.computeSaves(mem, intervals, sites);

    return resolveSSA(mem, func, built, spills, save_sets);
}

pub const Compiled = struct {
    insns: []LirInsn,
    catches: []const CatchEntry,

    origins: []OriginId,

    pub fn deinit(self: Compiled, mem: std.mem.Allocator) void {
        mem.free(self.insns);
        mem.free(self.origins);
    }
};

/// An unwind restores no registers, so every value a landing pad reads has to be
/// in memory.
fn markHandlerLiveIn(intervals: []Interval, func: *Function, info: *const Function.FunctionInfo) void {
    for (func.blocks) |b| {
        const pad = b.handler orelse continue;
        var it = info.liveIn(pad).iterator(.{});
        while (it.next()) |id| intervals[id].must_spill = true;
    }
}

fn verifyHandlerLiveIn(intervals: []const Interval, func: *Function, info: *const Function.FunctionInfo) !void {
    for (func.blocks) |b| {
        const pad = b.handler orelse continue;
        var it = info.liveIn(pad).iterator(.{});
        while (it.next()) |id| {
            if (intervals[id].spill_slot == null) return error.HandlerLiveInNotSpilled;
        }
    }
}

/// Where the allocator left a value: in a register, in a frame slot, or it's
/// incoming stack slot (below FP).
const Home = union(enum) {
    reg: Reg,
    slot: Slot,
    incoming: u16,

    pub fn order(a: Home, b: Home) std.math.Order {
        const tags = std.math.order(@backingInt(a), @backingInt(b));
        if (tags != .eq) return tags;
        return switch (a) {
            .reg => |x| std.math.order(x, b.reg),
            .slot => |x| std.math.order(x, b.slot),
            .incoming => |x| std.math.order(x, b.incoming),
        };
    }
};

/// The allocation result as the lowering reads it.
///
/// We need this in order to calculate the spill slot since they will be above
/// any env slots we needed to allocate.
const Layout = struct {
    intervals: []Interval,
    env_base: Slot,
    argc: u16,

    fn homeOf(self: Layout, insn: *Insn) Home {
        const target = insn.resolve();
        // An overflow parameter has no allocated home: it stays in its incoming slot
        // and is loaded at each use. The overflow count sits at `fp - 1` (topmost,
        // for `dropargs`), so the args are one slot deeper — the last is at `fp - 2`,
        // hence `back = argc - index + 1`. Same offset `ldrarg` reads.
        if (target.data == .getparam) {
            const idx = target.data.getparam.index;
            if (idx >= max_args) return .{ .incoming = @intCast(@as(usize, self.argc) - idx + 1) };
        }
        const iv = self.intervals[target.id];
        if (iv.assigned) |reg| return .{ .reg = @intCast(reg) };
        return .{ .slot = self.env_base + @as(Slot, @intCast(iv.spill_slot.?)) };
    }
};

// This figures out what reload reg to use
const Site = struct {
    mem: std.mem.Allocator,
    out: *LirAssembler,

    /// Which value each scratch register is holding, `reload_regs` order.
    held: [reload_regs.len]ir.InstructionId = undefined,
    len: usize = 0,

    /// Where a spilled result has to be stored once the instruction has computed
    /// it. Set by `write`, emitted by `flush`.
    pending: ?Slot = null,

    // Get the register to read `op` from.  This could end up loading the
    // value from memory in the case that it's been spilled or is an incoming
    // overflow parameter
    fn read(self: *Site, op: *Insn) !Reg {
        const target = op.resolve();
        const home = self.out.layout.homeOf(target);
        switch (home) {
            .reg => |r| return r,
            .slot, .incoming => {},
        }
        for (self.held[0..self.len], reload_regs[0..self.len]) |id, reg| {
            if (id == target.id) return reg;
        }

        // One more spilled operand than there are scratch registers. Adding a
        // scratch is the fix — see `reload_regs` — and failing here is what makes
        // the day that happens obvious rather than silent.
        if (self.len == reload_regs.len) return error.OutOfReloadRegisters;
        const reg = reload_regs[self.len];
        self.held[self.len] = target.id;
        self.len += 1;
        switch (home) {
            .slot => |slot| try self.out.appendReload(self.mem, .{ .ldrslot = .{ .dst = reg, .slot = slot } }),
            .incoming => |back| try self.out.appendReload(self.mem, .{ .ldrarg = .{ .dst = reg, .back = back } }),
            .reg => unreachable,
        }
        return reg;
    }

    /// The register `insn`'s result is written to.
    ///
    /// Any instruction that writes to a slot is considered a "spill" and we'll
    /// need to load / store it.
    fn write(self: *Site, insn: *Insn) Reg {
        return switch (self.out.layout.homeOf(insn)) {
            .reg => |r| r,
            .slot => |s| blk: {
                self.pending = s;
                break :blk reload_a;
            },
            .incoming => unreachable,
        };
    }

    /// Store a spilled result, immediately after the instruction that computed it.
    fn flush(self: *Site) !void {
        const slot = self.pending orelse return;
        try self.out.appendSpill(self.mem, .{ .strslot = .{ .slot = slot, .src = reload_a } });
    }
};

/// On in Debug and ReleaseSafe, compiled out in ReleaseFast. Everything the
/// checker needs and nothing else does hangs off this.
const check = std.debug.runtime_safety;

// Which registers an instruction reads and which one it writes
pub const RegOps = struct {
    /// A call passes at most `max_args` arguments plus a block.
    pub const max_reads = max_args + 1;

    buf: [max_reads]Reg = undefined,
    len: u8 = 0,
    write: ?Reg = null,

    pub fn reads(self: *const RegOps) []const Reg {
        return self.buf[0..self.len];
    }

    fn read(self: *RegOps, reg: Reg) void {
        std.debug.assert(self.len < max_reads);
        self.buf[self.len] = reg;
        self.len += 1;
    }

    /// The argument window `arg(from)..arg(to - 1)`, which is how every instruction
    /// that takes its operands through the calling convention names them.
    fn readArgs(self: *RegOps, from: u8, to: u8) void {
        for (from..to) |i| self.read(arg(@intCast(i)));
    }

    fn writes(self: *RegOps, reg: Reg) void {
        self.write = reg;
    }
};

/// A register operand and the SSA value it is supposed to be holding.
const Operand = struct {
    reg: Reg,
    orig: ir.InstructionId,
};

const Op = struct {
    /// One per register `regOps` can name, since that is where these come from.
    const max_reads = RegOps.max_reads;

    reads: [max_reads]Operand = undefined,
    read_len: u8 = 0,
    write: ?Operand = null,

    fn of(hir: ?*Insn, insn: LirInsn) Op {
        var op: Op = .{};
        const node = hir orelse return op;

        switch (insn) {
            // Established by the parallel copy that precedes them rather than by the
            // instruction, so their lowering builds the `Op` itself and hands it to
            // `appendOp`. Nothing reaches here with one.
            .call, .invokeblock, .invokebuiltin, .gather_rest => unreachable,
            // The `*Insn` handed to `append` is the argument itself, not an
            // instruction that has one: this is the last point the value is checked
            // before the callee reads it off the stack.
            .pusharg => |l| {
                op.addRead(l.src, node);
                return op;
            },
            else => {},
        }

        // `append` is never handed a copy together with an HIR node — a copy computes
        // no value, so there is nothing for one to be the definition of.
        const roles = insn.regOps() orelse unreachable;

        // The pairing this whole struct exists for: `regOps` says which registers,
        // `inputIter` says which values, and the two agree on order by construction.
        // Only as many operands as this instruction reads, not all the node has: one
        // HIR instruction lowers to several LIR ones and tags them all with itself,
        // so a `leave`'s `popframe` arrives here reading nothing at all.
        var inputs = node.data.inputIter();
        for (roles.reads()) |reg| op.addRead(reg, inputs.next().?);

        if (roles.write) |reg| op.setWrite(reg, node);
        return op;
    }

    fn addRead(self: *Op, reg: Reg, value: *Insn) void {
        std.debug.assert(self.read_len < max_reads);
        self.reads[self.read_len] = .{ .reg = reg, .orig = value.resolve().id };
        self.read_len += 1;
    }

    fn setWrite(self: *Op, reg: Reg, value: *Insn) void {
        self.write = .{ .reg = reg, .orig = value.resolve().id };
    }

    fn readList(self: *const Op) []const Operand {
        return self.reads[0..self.read_len];
    }
};

const SymbolicIr = union(enum) {
    spill,
    reload,
    move,
    op: Op,
};

/// A critical edge's copies, parked in a block of their own between the two ends.
/// `id` is the target the terminator branches to instead of `to`.
const Stub = struct { from: u64, to: u64, id: Target, copies: []Move };

const LirAssembler = struct {
    insns: std.ArrayList(LirInsn) = .empty,

    /// One entry per instruction in `insns`, and empty when `check` is off.
    symbols: std.ArrayList(SymbolicIr) = .empty,

    origins: std.ArrayList(OriginId) = .empty,

    cur_origin: OriginId = .none,

    layout: Layout,
    frame: Frame,
    arena: std.mem.Allocator,
    stubs: []const Stub,

    children: []const *Function,

    save_sets: regalloc.SaveSets,

    fn childIndexOf(self: *const LirAssembler, f: *Function) !u16 {
        const i = std.mem.indexOfScalar(*Function, self.children, f) orelse
            return error.ChildNotFound;
        if (i > std.math.maxInt(u16)) return error.TooManyChildren;
        return @intCast(i);
    }

    pub fn init(layout: Layout, frame: Frame, arena: std.mem.Allocator, stubs: []const Stub, save_sets: regalloc.SaveSets, children: []const *Function) LirAssembler {
        return .{ .layout = layout, .frame = frame, .arena = arena, .stubs = stubs, .save_sets = save_sets, .children = children };
    }

    pub fn deinit(self: *LirAssembler, mem: std.mem.Allocator) void {
        self.insns.deinit(mem);
        self.symbols.deinit(mem);
        self.origins.deinit(mem);
        self.save_sets.deinit(mem);
    }

    pub fn currentPosition(self: *LirAssembler) usize {
        return self.insns.items.len;
    }

    pub fn append(self: *LirAssembler, mem: std.mem.Allocator, hir: ?*Insn, insn: LirInsn) !void {
        if (check) try self.symbols.append(mem, .{ .op = Op.of(hir, insn) });
        try self.origins.append(mem, self.cur_origin);
        return try self.insns.append(mem, insn);
    }

    /// An instruction whose operands the caller had to compute, because the LIR
    /// does not name them: everything that goes through the calling convention.
    pub fn appendOp(self: *LirAssembler, mem: std.mem.Allocator, op: Op, insn: LirInsn) !void {
        if (check) try self.symbols.append(mem, .{ .op = op });
        try self.origins.append(mem, self.cur_origin);
        return try self.insns.append(mem, insn);
    }

    pub fn appendReload(self: *LirAssembler, mem: std.mem.Allocator, insn: LirInsn) !void {
        if (check) try self.symbols.append(mem, .reload);
        try self.origins.append(mem, self.cur_origin);
        return try self.insns.append(mem, insn);
    }

    pub fn appendMov(self: *LirAssembler, mem: std.mem.Allocator, insn: LirInsn) !void {
        if (check) try self.symbols.append(mem, .move);
        try self.origins.append(mem, self.cur_origin);
        return try self.insns.append(mem, insn);
    }

    pub fn appendSpill(self: *LirAssembler, mem: std.mem.Allocator, insn: LirInsn) !void {
        if (check) try self.symbols.append(mem, .spill);
        try self.origins.append(mem, self.cur_origin);
        return try self.insns.append(mem, insn);
    }

    pub fn rewriteStubs(self: *LirAssembler, positions: *std.ArrayList(Target)) void {
        // Rewrite every target from a block/stub id to an instruction position.
        for (self.insns.items) |*insn| {
            switch (insn.*) {
                .jump => |*x| x.target = positions.items[x.target],
                inline .brif, .brcmp, .brcmpi => |*x| {
                    x.truthy = positions.items[x.truthy];
                    x.falsy = positions.items[x.falsy];
                },
                else => {},
            }
        }
    }

    /// Lower one HIR instruction. `b` and `tail` are the only context here that
    /// changes as the walk proceeds, which is why they are arguments and the rest
    /// is not.
    pub fn pushInsn(
        self: *LirAssembler,
        mem: std.mem.Allocator,
        insn: *Insn,
        b: *BasicBlock,
        tail: []const ?[]Move,
        fusion: *const Fusion,
    ) !void {
        self.cur_origin = insn.origin;
        defer self.cur_origin = .none;

        var site: Site = .{ .mem = mem, .out = self };

        switch (insn.data) {
            // Both are deconstructed into parallel copies rather than
            // instructions: phis into the edge copies placed above,
            // parameters into the entry copies.
            .phi, .getparam, .getblockparam => {},

            .alen => |x| try self.append(mem, insn, .{ .alen = .{
                .dst = site.write(insn),
                .src = try site.read(x.ary),
            } }),
            .alias => |x| {
                const cref = try site.read(x.cref);
                const new_name = try site.read(x.new_name);
                const old_name = try site.read(x.old_name);

                const saved = self.save_sets.get(insn.resolve().id);
                try self.emitPushRun(mem, saved);
                try self.append(mem, insn, .{ .alias = .{
                    .cref = cref,
                    .new_name = new_name,
                    .old_name = old_name,
                } });
                try self.emitResultTail(mem, insn, saved);
            },
            .aset => |x| try self.append(mem, insn, .{ .aset = .{
                .recv = try site.read(x.recv),
                .key = try site.read(x.key),
                .value = try site.read(x.value),
            } }),
            .aget => |x| try self.append(mem, insn, .{ .aget = .{
                .dst = site.write(insn),
                .recv = try site.read(x.recv),
                .key = try site.read(x.key),
            } }),
            .hset => |x| try self.append(mem, insn, .{ .hset = .{
                .recv = try site.read(x.recv),
                .key = try site.read(x.key),
                .value = try site.read(x.value),
            } }),
            // A call as far as registers go, until it carries a lazy save mask.
            .hget => |x| {
                const recv = try site.read(x.recv);
                const key = try site.read(x.key);

                const saved = self.save_sets.get(insn.resolve().id);
                try self.emitPushRun(mem, saved);
                try self.append(mem, insn, .{ .hget = .{ .recv = recv, .key = key, .saved = @intCast(saved) } });
                try self.emitSavedResultTail(mem, insn, saved);
            },
            .cget => |x| {
                const recv = try site.read(x.recv);
                const key = try site.read(x.key);

                const saved = self.save_sets.get(insn.resolve().id);
                try self.emitPushRun(mem, saved);
                try self.append(mem, insn, .{ .cget = .{ .recv = recv, .key = key, .saved = @intCast(saved) } });
                try self.emitSavedResultTail(mem, insn, saved);
            },
            .cset => |x| {
                const recv = try site.read(x.recv);
                const key = try site.read(x.key);
                const value = try site.read(x.value);

                const saved = self.save_sets.get(insn.resolve().id);
                try self.emitPushRun(mem, saved);
                try self.append(mem, insn, .{ .cset = .{ .recv = recv, .key = key, .value = value, .saved = @intCast(saved) } });
                try self.emitSavedResultTail(mem, insn, saved);
            },
            .loadi => |x| if (!fusion.absorbed(insn)) try self.append(mem, insn, .{ .ldrimm = .{
                .dst = site.write(insn),
                .val = .{ .imm = try fixnum(x.val) },
            } }),
            .loadfloat => |x| try self.append(mem, insn, .{ .ldrimm = .{
                .dst = site.write(insn),
                .val = floatImmediate(x.val),
            } }),
            .loadnil => try self.append(mem, insn, .{ .ldrimm = .{
                .dst = site.write(insn),
                .val = .{ .imm = .qnil },
            } }),
            .loadcref => try self.append(mem, insn, .{ .ldrcref = .{
                .dst = site.write(insn),
            } }),
            .loadfrozencore => try self.append(mem, insn, .{ .ldrfrozencore = .{
                .dst = site.write(insn),
            } }),
            .loadrootcbase => try self.append(mem, insn, .{ .ldrrootcbase = .{
                .dst = site.write(insn),
            } }),
            .loadblock => |x| try self.append(mem, insn, .{ .ldrblock = .{
                .dst = site.write(insn),
                .maybe_bmethod = x.maybe_bmethod,
            } }),
            .block_given => {
                const dst = site.write(insn);
                // A fold of `block_given?` knows nothing of the body it sits in.
                try self.append(mem, insn, .{ .ldrblock = .{ .dst = dst, .maybe_bmethod = true } });
                var op: Op = .{};
                op.addRead(dst, insn);
                op.setWrite(dst, insn);
                try self.appendOp(mem, op, .{ .tst = .{ .dst = dst, .src = dst } });
            },
            .new_hash => |x| try self.append(mem, insn, .{ .newhash = .{
                .dst = site.write(insn),
                .size = try site.read(x.size),
            } }),
            .new_array => |x| try self.append(mem, insn, .{ .newarray = .{
                .dst = site.write(insn),
                .size = try site.read(x.size),
            } }),
            .newrange => |x| try self.append(mem, insn, .{ .newrange = .{
                .dst = site.write(insn),
                .begin = try site.read(x.begin),
                .end = try site.read(x.end),
                .exclude = x.exclude,
            } }),
            .getexception => try self.append(mem, insn, .{ .ldrexc = .{
                .dst = site.write(insn),
            } }),
            .setexception => |x| try self.append(mem, insn, .{ .strexc = .{
                .src = try site.read(x.in),
            } }),
            .loadtrue => try self.append(mem, insn, .{ .ldrimm = .{
                .dst = site.write(insn),
                .val = .{ .imm = .qtrue },
            } }),
            .loadfalse => try self.append(mem, insn, .{ .ldrimm = .{
                .dst = site.write(insn),
                .val = .{ .imm = .qfalse },
            } }),
            .loadbig => |x| try self.append(mem, insn, .{ .ldrimm = .{
                .dst = site.write(insn),
                .val = .{ .big = .{ .digits = x.digits, .negative = x.negative } },
            } }),
            .loadstr => |x| try self.append(mem, insn, .{ .ldrimm = .{
                .dst = site.write(insn),
                .val = .{ .str = .{ .bytes = x.val, .enc = x.enc } },
            } }),
            .dup => |x| try self.append(mem, insn, .{ .dup = .{
                .dst = site.write(insn),
                .src = try site.read(x.in),
                .layout = x.layout,
            } }),
            .loadencoding => |x| try self.append(mem, insn, .{ .ldrimm = .{
                .dst = site.write(insn),
                .val = .{ .encoding = x.enc },
            } }),
            .loadregexp => |x| try self.append(mem, insn, .{ .ldrimm = .{
                .dst = site.write(insn),
                .val = .{ .regexp = .{ .bytes = x.val, .enc = x.enc, .options = x.options } },
            } }),
            .toregexp => |x| try self.append(mem, insn, .{ .toregexp = .{
                .dst = site.write(insn),
                .src = try site.read(x.val),
                .options = x.options,
            } }),
            .getbackref => |x| try self.append(mem, insn, .{ .getbackref = .{
                .dst = site.write(insn),
                .which = x.which,
            } }),
            .anytostring => |x| try self.append(mem, insn, .{ .anytostring = .{
                .dst = site.write(insn),
                .recv = try site.read(x.recv),
                .str = try site.read(x.str),
            } }),
            .concatstring => |x| try self.append(mem, insn, .{ .concatstring = .{
                .dst = site.write(insn),
                .lhs = try site.read(x.lhs),
                .rhs = try site.read(x.rhs),
            } }),
            // Lowered by the `cond` after it.
            .gte => |x| if (!fusion.fusesBranch(insn)) try self.append(mem, insn, .{ .gte = .{
                .dst = site.write(insn),
                .lhs = try site.read(x.lhs),
                .rhs = try site.read(x.rhs),
            } }),
            // Lowered by the `cond` after it.
            .gt => |x| if (!fusion.fusesBranch(insn)) try self.append(mem, insn, .{ .gt = .{
                .dst = site.write(insn),
                .lhs = try site.read(x.lhs),
                .rhs = try site.read(x.rhs),
            } }),
            // Lowered by the `cond` after it.
            .lte => |x| if (!fusion.fusesBranch(insn)) try self.append(mem, insn, .{ .lte = .{
                .dst = site.write(insn),
                .lhs = try site.read(x.lhs),
                .rhs = try site.read(x.rhs),
            } }),
            // Lowered by the `cond` after it.
            .lt => |x| if (!fusion.fusesBranch(insn)) try self.append(mem, insn, .{ .lt = .{
                .dst = site.write(insn),
                .lhs = try site.read(x.lhs),
                .rhs = try site.read(x.rhs),
            } }),
            .not => |x| try self.append(mem, insn, .{ .not = .{
                .dst = site.write(insn),
                .src = try site.read(x.in),
            } }),
            .intern => |x| try self.append(mem, insn, .{ .intern = .{
                .dst = site.write(insn),
                .src = try site.read(x.recv),
            } }),
            .loadsym => |x| try self.append(mem, insn, .{ .ldrsym = .{
                .dst = site.write(insn),
                .name = x.name,
            } }),
            .get_constant => |x| try self.append(mem, insn, .{ .ldrconst = .{
                .dst = site.write(insn),
                .owner = try site.read(x.owner),
                .name = x.name,
            } }),
            .defined => |x| try self.append(mem, insn, .{ .defined = .{
                .dst = site.write(insn),
                .on = try site.read(x.on),
                .caller = try site.read(x.caller),
                .what = x.what,
                .kind = x.kind,
            } }),
            .set_constant => |x| try self.append(mem, insn, .{ .strconst = .{
                .owner = try site.read(x.owner),
                .name = x.name,
                .src = try site.read(x.value),
            } }),
            .get_cbase => |x| try self.append(mem, insn, .{ .ldrcbase = .{
                .dst = site.write(insn),
                .cref = try site.read(x.cref),
            } }),
            .get_global => |x| try self.append(mem, insn, .{ .ldrglobal = .{
                .dst = site.write(insn),
                .name = x.name,
            } }),
            .set_global => |x| try self.append(mem, insn, .{ .strglobal = .{
                .src = try site.read(x.value),
                .name = x.name,
            } }),
            .setiv => |x| try self.append(mem, insn, .{ .strivar = .{
                .recv = try site.read(x.recv),
                .name = x.name,
                .src = try site.read(x.value),
            } }),
            .setclassiv => |x| try self.append(mem, insn, .{ .strclsivar = .{
                .recv = try site.read(x.recv),
                .name = x.name,
                .src = try site.read(x.value),
            } }),
            .getiv => |x| try self.append(mem, insn, .{ .ldrivar = .{
                .dst = site.write(insn),
                .recv = try site.read(x.recv),
                .name = x.name,
            } }),
            .getclassiv => |x| try self.append(mem, insn, .{ .ldrclsivar = .{
                .dst = site.write(insn),
                .recv = try site.read(x.recv),
                .name = x.name,
            } }),
            .tst => |x| try self.append(mem, insn, .{ .tst = .{
                .dst = site.write(insn),
                .src = try site.read(x.in),
            } }),
            .eql => |x| try self.append(mem, insn, .{ .eql = .{
                .dst = site.write(insn),
                .lhs = try site.read(x.lhs),
                .rhs = try site.read(x.rhs),
            } }),
            .istype => |x| try self.append(mem, insn, .{ .istype = .{
                .dst = site.write(insn),
                .src = try site.read(x.in),
                .types = x.types,
            } }),
            // `dropGuards` took every one out before register allocation.
            .guardtype, .demote => unreachable,
            .checktype => |x| try self.append(mem, insn, .{ .checktype = .{
                .dst = site.write(insn),
                .src = try site.read(x.in),
                .types = x.types,
            } }),
            .checkcmp => |x| try self.append(mem, insn, .{ .checkcmp = .{
                .dst = site.write(insn),
                .src = try site.read(x.in),
                .lhs = try site.read(x.lhs),
                .rhs = try site.read(x.rhs),
            } }),
            .checkdecl => |x| {
                const dst = site.write(insn);
                const src = try site.read(x.in);
                try self.append(mem, insn, .{ .checkdecl = .{
                    .dst = dst,
                    .src = src,
                    .class = if (x.class) |k| try site.read(k) else null,
                    .types = x.types,
                } });
            },
            .fixsign => |x| try self.append(mem, insn, .{ .fixsign = .{
                .dst = site.write(insn),
                .src = try site.read(x.in),
            } }),
            inline .add, .sub => |x, tag| if (immediate(x.rhs)) |imm| try self.append(mem, insn, @unionInit(LirInsn, @tagName(tag) ++ "i", .{
                .dst = site.write(insn),
                .src = try site.read(x.lhs),
                .imm = imm,
            })) else try self.append(mem, insn, @unionInit(LirInsn, @tagName(tag), .{
                .dst = site.write(insn),
                .lhs = try site.read(x.lhs),
                .rhs = try site.read(x.rhs),
            })),
            inline .mul, .div => |x, tag| try self.append(mem, insn, @unionInit(LirInsn, @tagName(tag), .{
                .dst = site.write(insn),
                .lhs = try site.read(x.lhs),
                .rhs = try site.read(x.rhs),
            })),
            .saturating_add => |x| try self.append(mem, insn, .{ .satadd = .{
                .dst = site.write(insn),
                .src = try site.read(x.src),
                .imm = x.imm,
            } }),
            .define_method => |x| {
                const cref = try site.read(x.cref);
                const child = try self.childIndexOf(x.func);

                const saved = self.save_sets.get(insn.resolve().id);
                try self.emitPushRun(mem, saved);
                try self.append(mem, insn, .{ .defmethod = .{
                    .cref = cref,
                    .name = x.name,
                    .child = child,
                } });
                try self.emitResultTail(mem, insn, saved);
            },
            .definesmethod => |x| {
                const recv = try site.read(x.recv);
                const cref = try site.read(x.cref);
                const child = try self.childIndexOf(x.func);

                const saved = self.save_sets.get(insn.resolve().id);
                try self.emitPushRun(mem, saved);
                try self.append(mem, insn, .{ .defsmethod = .{
                    .recv = recv,
                    .cref = cref,
                    .name = x.name,
                    .child = child,
                } });
                try self.emitResultTail(mem, insn, saved);
            },
            .define_class => |x| try self.emitDefineClass(mem, &site, insn, x),
            .define_sclass => |x| try self.emitDefineSingletonClass(mem, &site, insn, x),
            .define_module => |x| try self.emitDefineModule(mem, &site, insn, x),
            .makeblock => |x| try self.append(mem, insn, .{ .makeblock = .{
                .dst = site.write(insn),
                .self = try site.read(x.self),
                .cref = try site.read(x.cref),
                .ep = try site.read(x.ep),
                .child = try self.childIndexOf(x.func),
            } }),
            .escape_env => |x| try self.append(mem, insn, .{ .escape_env = .{
                .dst = site.write(insn),
                .cur = try site.read(x.cur),
            } }),
            .escape_block => |x| try self.append(mem, insn, .{ .escape_block = .{
                .dst = site.write(insn),
                .cur = try site.read(x.block),
            } }),
            .checkblock => |x| try self.append(mem, insn, .{ .checkblock = .{
                .dst = site.write(insn),
                .src = try site.read(x.block),
            } }),
            .blockself => |x| try self.append(mem, insn, .{ .ldrblockself = .{
                .dst = site.write(insn),
                .src = try site.read(x.block),
            } }),
            .invokeblock => |x| try self.emitInvokeBlock(mem, insn, x),
            .invokebuiltin => |x| try self.emitInvokeBuiltin(mem, insn, x),
            .call => |x| try self.emitCall(mem, insn, x),
            .param_layout => try self.append(mem, insn, .{ .ldrlayout = .{
                .dst = site.write(insn),
            } }),
            .param_given => |x| try self.append(mem, insn, .{ .paramgiven = .{
                .dst = site.write(insn),
                .src = try site.read(x.raw),
            } }),
            .gather_rest => |x| try self.emitGatherRest(mem, &site, insn, x),

            .get_ep => |x| try self.append(mem, insn, .{ .ldrep = .{
                .dst = site.write(insn),
                .depth = x.depth,
            } }),
            .getlocal => |x| try self.append(mem, insn, .{ .ldrlocal = .{
                .dst = site.write(insn),
                .ep = try site.read(x.ep),
                .offset = x.offset,
            } }),
            .setlocal => |x| try self.append(mem, insn, .{ .strlocal = .{
                .ep = try site.read(x.ep),
                .offset = x.offset,
                .src = try site.read(x.value),
            } }),

            .leave => |x| {
                // The reload, if there is one, lands before the teardown and
                // so reads the slot while the frame still owns it.
                const src = try site.read(x.in);
                if (self.frame.slots != 0) try self.append(mem, insn, .{ .popframe = self.frame });
                try self.append(mem, insn, .{ .leave = .{ .src = src } });
            },
            .throw => |x| {
                const src = try site.read(x.in);
                if (self.frame.slots != 0) try self.append(mem, insn, .{ .popframe = self.frame });
                try self.append(mem, insn, .{ .throw = .{ .src = src, .kind = x.kind } });
            },

            // Terminators: copies for a single-successor edge go here,
            // immediately before the branch. Targets are block names
            // until the fixup below, except where a stub intercepts.
            .jump => |x| {
                if (tail[b.name]) |copies| try self.emitParallel(mem, copies);
                try self.append(mem, insn, .{ .jump = .{
                    .target = self.stubOrBlock(b.name, x.target.name),
                } });
            },
            .cond => |x| if (fusion.fusesBranch(x.condition.resolve())) {
                // The comparison came right before this, and emitted nothing: a value
                // has one home for its whole life, so its operands are still there.
                const cmp = x.condition.resolve();
                const kind: CmpKind, const lhs: *Insn, const rhs: *Insn = switch (cmp.data) {
                    inline .lt, .lte, .gt, .gte => |c, tag| .{ @field(CmpKind, @tagName(tag)), c.lhs, c.rhs },
                    else => unreachable,
                };
                const truthy = self.stubOrBlock(b.name, x.truthy.name);
                const falsy = self.stubOrBlock(b.name, x.falsy.name);
                const l = try site.read(lhs);
                // Recorded as the comparison's: what it reads are that one's operands.
                try self.append(mem, cmp, if (immediate(rhs)) |imm|
                    .{ .brcmpi = .{ .kind = kind, .lhs = l, .imm = imm, .truthy = truthy, .falsy = falsy } }
                else
                    .{ .brcmp = .{ .kind = kind, .lhs = l, .rhs = try site.read(rhs), .truthy = truthy, .falsy = falsy } });
            } else try self.append(mem, insn, .{ .brif = .{
                .cond = try site.read(x.condition),
                .truthy = self.stubOrBlock(b.name, x.truthy.name),
                .falsy = self.stubOrBlock(b.name, x.falsy.name),
            } }),
        }
        try site.flush();
    }

    fn emitParallel(self: *LirAssembler, mem: std.mem.Allocator, moves: []const Move) !void {
        if (moves.len == 0) return;

        var parallel: std.ArrayList(HomeCopy) = .empty;
        defer parallel.deinit(self.arena);
        for (moves) |m| {
            try parallel.append(self.arena, .{ .source = m.src, .destination = m.dst });
        }

        const spare: Home = .{ .reg = parcopy_spare };
        for (try parcopy.sequentializeRegister(Home, self.arena, parallel.items, spare)) |c| {
            try self.emitMove(mem, c.source, c.destination);
        }
    }

    /// A stub id if this edge was split, otherwise the successor's block name.
    fn stubOrBlock(self: *LirAssembler, from: u64, to: u64) Target {
        for (self.stubs) |stub| {
            if (stub.from == from and stub.to == to) return stub.id;
        }
        return @intCast(to);
    }

    fn emitInvokeBuiltin(
        out: *LirAssembler,
        mem: std.mem.Allocator,
        insn: *Insn,
        ib: @FieldType(ir.Instruction, "invokebuiltin"),
    ) !void {
        const pos = insn.resolve().id;

        const argc = ib.params.len; // no implicit receiver
        if (argc > max_args) return error.TooManyArguments;

        const saved = out.save_sets.get(pos);
        try out.emitPushRun(mem, saved);

        var parallel: std.ArrayList(Move) = .empty;
        defer parallel.deinit(out.arena);
        var op: Op = .{};
        for (ib.params, 0..) |param, i| {
            try passArg(out.arena, &parallel, &op, out.layout, param, arg(@intCast(i)));
        }
        try out.emitParallel(mem, parallel.items);

        op.setWrite(ret, insn);
        try out.appendOp(mem, op, .{ .invokebuiltin = .{
            .index = ib.index,
            .argc = @intCast(argc),
            .saved = @intCast(saved),
        } });

        try out.emitSavedResultTail(mem, insn, saved);
    }

    /// `def foo(a, *rest)`: gather the incoming arguments at `[first, argc)` into the
    /// rest Array
    fn emitGatherRest(
        out: *LirAssembler,
        mem: std.mem.Allocator,
        site: *Site,
        insn: *Insn,
        gr: @FieldType(ir.Instruction, "gather_rest"),
    ) !void {
        var parallel: std.ArrayList(Move) = .empty;
        defer parallel.deinit(out.arena);
        var op: Op = .{};
        for (gr.slots, 0..) |slot, j| {
            try passArg(out.arena, &parallel, &op, out.layout, slot, arg(@intCast(gr.first + j)));
        }
        try out.emitParallel(mem, parallel.items);

        // After the copy: a reload here lands between it and the op, never inside it.
        const layout_reg = try site.read(gr.layout);
        op.addRead(layout_reg, gr.layout);

        const dst = site.write(insn);
        op.setWrite(dst, insn);
        try out.appendOp(mem, op, .{ .gather_rest = .{
            .dst = dst,
            .first = gr.first,
            .layout = layout_reg,
        } });
    }

    fn emitMove(out: *LirAssembler, mem: std.mem.Allocator, src: Home, dst: Home) !void {
        switch (dst) {
            .reg => |d| switch (src) {
                .reg => |s| try out.appendMov(mem, .{ .mov = .{ .dst = d, .src = s } }),
                .slot => |s| try out.appendReload(mem, .{ .ldrslot = .{ .dst = d, .slot = s } }),
                .incoming => |back| try out.appendReload(mem, .{ .ldrarg = .{ .dst = d, .back = back } }),
            },
            .slot => |d| switch (src) {
                .reg => |s| try out.appendSpill(mem, .{ .strslot = .{ .slot = d, .src = s } }),
                // Memory to memory has to touch a register on the way, and `reload_a`
                // is free here for the same reason it is free at an instruction: no
                // reload outlives the thing that asked for it, and a parallel copy is
                // never emitted between a reload and its reader.
                .slot => |s| {
                    try out.appendReload(mem, .{ .ldrslot = .{ .dst = reload_a, .slot = s } });
                    try out.appendSpill(mem, .{ .strslot = .{ .slot = d, .src = reload_a } });
                },
                .incoming => |back| {
                    try out.appendReload(mem, .{ .ldrarg = .{ .dst = reload_a, .back = back } });
                    try out.appendSpill(mem, .{ .strslot = .{ .slot = d, .src = reload_a } });
                },
            },
            // A parallel copy never targets an incoming slot: overflow parameters are
            // read-only sources, never destinations.
            .incoming => unreachable,
        }
    }

    fn emitDefineClass(
        out: *LirAssembler,
        mem: std.mem.Allocator,
        site: *Site,
        insn: *Insn,
        dc: @FieldType(ir.Instruction, "define_class"),
    ) !void {
        const pos = insn.resolve().id;

        // Reloads before the push run, not after: the run saves allocatable registers
        // only, so nothing it pushes can be a scratch, and nothing between the loads
        // and the instruction touches one. All three operands can be spilled at once,
        // which is what fixes the size of `reload_regs`.
        const cbase = try site.read(dc.cbase);
        const cref = try site.read(dc.cref);
        const super = try site.read(dc.superclass);

        const saved = out.save_sets.get(pos);
        try out.emitPushRun(mem, saved);

        try out.append(mem, insn, .{ .defclass = .{
            .cbase = cbase,
            .cref = cref,
            .super = super,
            .name = dc.name,
            .child = try out.childIndexOf(dc.func),
        } });

        // Not `site.write`: the result arrives in `ret` after the body returns rather
        // than being written by the instruction, so `emitResultTail` owns getting it
        // home and `site.flush` must find nothing pending.
        try out.emitResultTail(mem, insn, saved);
    }

    fn emitDefineSingletonClass(
        out: *LirAssembler,
        mem: std.mem.Allocator,
        site: *Site,
        insn: *Insn,
        ds: @FieldType(ir.Instruction, "define_sclass"),
    ) !void {
        const pos = insn.resolve().id;

        const recv = try site.read(ds.recv);
        const cref = try site.read(ds.cref);

        const saved = out.save_sets.get(pos);
        try out.emitPushRun(mem, saved);

        try out.append(mem, insn, .{ .defsclass = .{
            .recv = recv,
            .cref = cref,
            .child = try out.childIndexOf(ds.func),
        } });

        try out.emitResultTail(mem, insn, saved);
    }

    fn emitDefineModule(
        out: *LirAssembler,
        mem: std.mem.Allocator,
        site: *Site,
        insn: *Insn,
        dc: @FieldType(ir.Instruction, "define_module"),
    ) !void {
        const pos = insn.resolve().id;

        const cbase = try site.read(dc.cbase);
        const cref = try site.read(dc.cref);

        const saved = out.save_sets.get(pos);
        try out.emitPushRun(mem, saved);

        try out.append(mem, insn, .{ .defmodule = .{
            .cbase = cbase,
            .cref = cref,
            .name = dc.name,
            .child = try out.childIndexOf(dc.func),
        } });

        try out.emitResultTail(mem, insn, saved);
    }

    fn emitInvokeBlock(
        out: *LirAssembler,
        mem: std.mem.Allocator,
        insn: *Insn,
        ib: @FieldType(ir.Instruction, "invokeblock"),
    ) !void {
        const pos = insn.resolve().id;

        const argc = ib.params.len + 1; // +1 for the self slot
        if (argc > max_args) return error.TooManyArguments;

        const saved = out.save_sets.get(pos);
        try out.emitPushRun(mem, saved);

        var parallel: std.ArrayList(Move) = .empty;
        defer parallel.deinit(out.arena);
        var op: Op = .{};
        try passArg(out.arena, &parallel, &op, out.layout, ib.self, arg(0));
        for (ib.params, 0..) |param, i| {
            try passArg(out.arena, &parallel, &op, out.layout, param, arg(@intCast(i + 1)));
        }
        try passArg(out.arena, &parallel, &op, out.layout, ib.block, blk_transfer);
        try out.emitParallel(mem, parallel.items);

        op.setWrite(ret, insn);
        try out.appendOp(mem, op, .{ .invokeblock = .{
            .argc = @intCast(argc),
            .pair = ib.pair,
            .splat = ib.splat,
            .saved = @intCast(saved),
        } });

        try out.emitSavedResultTail(mem, insn, saved);
    }

    fn emitCall(
        out: *LirAssembler,
        mem: std.mem.Allocator,
        insn: *Insn,
        call: @FieldType(ir.Instruction, "call"),
    ) !void {
        const pos = insn.resolve().id;

        const argc = call.params.len + 1; // +1 for the receiver

        const saved = out.save_sets.get(pos);
        try out.emitPushRun(mem, saved);

        // Arguments past the register window spill to the stack, pushed after the
        // survivors so they land just below the callee's `fp` (see `ldrarg`).
        // Param `i` takes argument register `arg(i + 1)`, so it overflows once
        // `i + 1 >= max_args`. Pushed in index order, then the count is pushed on
        // top, so the last argument is at `back == 2` and the count at `back == 1`
        // (see `homeOf`). Emitted before the argument parcopy so a value still
        // sitting in an argument register is read intact.
        const reg_params = @min(call.params.len, max_args - 1);
        const overflow = call.params.len - reg_params;
        for (call.params[reg_params..]) |param| {
            switch (out.layout.homeOf(param)) {
                .reg => |r| try out.append(mem, param, .{ .pusharg = .{ .src = r } }),
                .slot => |s| {
                    try out.appendReload(mem, .{ .ldrslot = .{ .dst = reload_a, .slot = s } });
                    try out.append(mem, param, .{ .pusharg = .{ .src = reload_a } });
                },
                .incoming => |back| {
                    try out.appendReload(mem, .{ .ldrarg = .{ .dst = reload_a, .back = back } });
                    try out.append(mem, param, .{ .pusharg = .{ .src = reload_a } });
                },
            }
        }
        // The count rides on top as a fixnum, so `dropargs` recovers it at runtime
        // (which is what a dynamic splat count will need) and the GC — which scans
        // the stack conservatively — sees an integer, not a stray pointer.
        if (overflow > 0) try out.append(mem, null, .{ .pushcount = .{ .count = @intCast(overflow) } });

        // Read every operand's home *before* emitting any copy: they are all sources
        // of one parallel copy, so an argument still in an argument register reads as
        // its original home. A spilled one needs no scratch — `emitParallel` loads it
        // straight into the argument register it is wanted in, which is why a call can
        // have more spilled operands than there are reload registers.
        var parallel: std.ArrayList(Move) = .empty;
        defer parallel.deinit(out.arena);
        var op: Op = .{};
        try passArg(out.arena, &parallel, &op, out.layout, call.recv, arg(0));
        for (call.params[0..reg_params], 0..) |param, i| {
            try passArg(out.arena, &parallel, &op, out.layout, param, arg(@intCast(i + 1)));
        }
        // The block rides the same parallel copy into its staging register: its
        // allocated register may be an `arg(..)` the copies above overwrite, and
        // one copy with all the sources read up front is what makes that safe.
        if (call.block) |blk| {
            try passArg(out.arena, &parallel, &op, out.layout, blk, blk_transfer);
        }
        try out.emitParallel(mem, parallel.items);

        // The VM pops on return, which is only right when nothing sits above the
        // saved registers; overflow arguments and a splat's spill do.
        const fused = overflow == 0 and !call.flags.has_splat;

        op.setWrite(ret, insn);
        try out.appendOp(mem, op, .{ .call = .{
            .name = call.name,
            .argc = @intCast(argc),
            .has_block = call.block != null,
            .self_call = call.flags.self_call,
            .super = call.flags.super,
            .has_splat = call.flags.has_splat,
            .has_forward = call.flags.has_forward,
            .has_kwsplat = call.flags.has_kwsplat,
            .dispatch = call.flags.dispatch,
            .kw_names = call.flags.kw_names,
            .saved = if (fused) @intCast(saved) else 0,
            .static = call.flags.static,
            .final = call.flags.final,
            .simple = call.flags.simple,
        } });

        // Caller-cleanup: drop the overflow arguments (and their count slot) now
        // that the call has returned.
        if (overflow > 0) try out.append(mem, null, .{ .dropargs = .{ .count = @intCast(overflow) } });

        // A splat call's arg count is only known at run time: the VM unpacks the
        // Array into the arg registers and spills the rest (with a count) at the
        // boundary, so the caller always cleans up dynamically after the call. The
        // splat Array must itself land in a register — a large fixed prefix that
        // pushes it to the stack is not handled.
        if (call.flags.has_splat) {
            if (overflow > 0) return error.TooManyArguments;
            try out.append(mem, null, .{ .dropargs = .{ .count = 0, .dynamic = true } });
        }

        if (fused) {
            try out.emitSavedResultTail(mem, insn, saved);
        } else {
            try out.emitResultTail(mem, insn, saved);
        }
    }

    fn passArg(
        arena: std.mem.Allocator,
        list: *std.ArrayList(Move),
        op: *Op,
        layout: Layout,
        value: *Insn,
        reg: Reg,
    ) !void {
        try appendMove(arena, list, layout.homeOf(value), .{ .reg = reg });
        op.addRead(reg, value);
    }

    /// Restore the survivors and move the result out of `ret`.
    fn emitResultTail(
        out: *LirAssembler,
        mem: std.mem.Allocator,
        insn: *Insn,
        saved: regalloc.RegSet,
    ) !void {
        const pos = insn.resolve().id;

        if (!resultLive(out.layout.intervals, pos)) {
            // Nothing reads the result, so there is nothing to rescue from `ret`
            // before the pops overwrite it.
            try out.emitPopRun(mem, saved);
            return;
        }

        switch (out.layout.homeOf(insn)) {
            .reg => |dst| {
                if (saved == 0) {
                    if (dst != ret) try out.appendMov(mem, .{ .mov = .{ .dst = dst, .src = ret } });
                    return;
                }
                try out.appendMov(mem, .{ .mov = .{ .dst = ret_scratch, .src = ret } });
                try out.emitPopRun(mem, saved);
                try out.appendMov(mem, .{ .mov = .{ .dst = dst, .src = ret_scratch } });
            },
            // A spilled result needs no `ret_scratch` and no ordering care: the store
            // goes before the pops, and a pop run writes registers only, so nothing it
            // does can disturb a value already in memory.
            .slot => |slot| {
                try out.appendSpill(mem, .{ .strslot = .{ .slot = slot, .src = ret } });
                try out.emitPopRun(mem, saved);
            },
            .incoming => unreachable,
        }
    }

    /// The result tail of an op that pops its own `pushregs` on return: with
    /// anything saved, the VM has already moved the result to `ret_scratch`.
    fn emitSavedResultTail(
        out: *LirAssembler,
        mem: std.mem.Allocator,
        insn: *Insn,
        saved: regalloc.RegSet,
    ) !void {
        if (saved == 0) return out.emitResultTail(mem, insn, 0);
        if (!resultLive(out.layout.intervals, insn.resolve().id)) return;
        switch (out.layout.homeOf(insn)) {
            .reg => |dst| try out.appendMov(mem, .{ .mov = .{ .dst = dst, .src = ret_scratch } }),
            .slot => |slot| try out.appendSpill(mem, .{ .strslot = .{ .slot = slot, .src = ret_scratch } }),
            .incoming => unreachable,
        }
    }

    fn emitPushRun(out: *LirAssembler, mem: std.mem.Allocator, mask: regalloc.RegSet) !void {
        if (mask == 0) return;
        try out.appendSpill(mem, .{ .pushregs = .{ .mask = @intCast(mask) } });
    }

    fn emitPopRun(out: *LirAssembler, mem: std.mem.Allocator, mask: regalloc.RegSet) !void {
        if (mask == 0) return;
        try out.appendReload(mem, .{ .popregs = .{ .mask = @intCast(mask) } });
    }
};

/// Remove live intervals from overflow parameters.  We want overflow
/// parameters to get re-materialized as loads, so we're going to clear their
/// live ranges.  Then linear scan won't try to assign regs.
fn detachOverflowParams(intervals: []Interval, func: *Function) void {
    var it = func.head.instructionIter(.{});
    while (it.next()) |insn| {
        if (insn.alias != null) continue;
        switch (insn.data) {
            .getparam => |x| if (x.index >= max_args) {
                intervals[insn.id].ranges.clearRetainingCapacity();
                intervals[insn.id].uses.clearRetainingCapacity();
            },
            .phi, .getblockparam => {},
            else => break,
        }
    }
}

fn hintCallingConvention(intervals: []Interval, func: *Function) !void {
    const b = func.head;
    std.debug.assert(b.entry);

    var it = b.instructionIter(.{});
    while (it.next()) |insn| {
        if (insn.alias != null) continue;
        const x = switch (insn.data) {
            .getparam => |x| x,
            .phi, .getblockparam => continue,
            else => break,
        };
        if (x.index >= max_args) continue;
        // Dead parameters are dropped by DCE and have no interval to hint; the
        // ones left are not necessarily `arg(0), arg(1), ...` in order, which is
        // the same reason `entryCopies` has to be a parallel copy.
        intervals[insn.id].hint = arg(@intCast(x.index));
    }
}

fn resolveSSA(mem: std.mem.Allocator, func: *Function, built: Function.Intervals, spill_slots: u64, save_sets: regalloc.SaveSets) !Compiled {
    const intervals = built.intervals;
    for (intervals) |*iv| {
        if (iv.assigned) |reg| std.debug.assert(reg < num_regs);
    }

    const arena = func.arena.allocator();

    const layout: Layout = .{
        .intervals = intervals,
        .env_base = func.envSize(),
        .argc = func.arity.argc(),
    };

    // Target ids 0..blocks.len-1 are HIR blocks — `simplify` renumbered
    // names to match RPO index. Ids past that are critical-edge stubs.
    var positions: std.ArrayList(Target) = .empty;
    defer positions.deinit(mem);
    try positions.appendNTimes(mem, unresolved, func.blocks.len);

    const frame: Frame = .{
        .slots = std.math.cast(Slot, @as(u64, func.envSize()) + spill_slots) orelse
            return error.FrameTooLarge,
        // Nothing is callee-saved, so a prologue has nothing to preserve: the
        // survivors of each call are pushed at the call site instead.
        .preserved = &.{},
    };

    const tail = try mem.alloc(?[]Move, func.blocks.len);
    defer mem.free(tail);
    @memset(tail, null);

    const head = try mem.alloc(?[]Move, func.blocks.len);
    defer mem.free(head);
    @memset(head, null);

    try verifyParamPrologue(func);

    var stubs: std.ArrayList(Stub) = .empty;
    defer stubs.deinit(mem);

    // Loop over all blocks, figure out where copies go on each edge.
    for (func.blocks) |s| {
        if (s.name >= func.blocks.len) return error.BlockNamesNotNormalized;

        var phis = s.phiIter();
        const has_phi = phis.next() != null;
        if (!has_phi) continue;

        for (s.predecessors.items, 0..) |p, pi| {
            const copies = try edgeCopies(arena, layout, s, pi);
            if (copies.len == 0) continue;

            if (p.successorCount() == 1) {
                tail[p.name] = copies;
            } else if (s.predecessors.items.len == 1) {
                head[s.name] = copies;
            } else {
                const id: Target = @intCast(positions.items.len);
                try positions.append(mem, unresolved);
                try stubs.append(mem, .{ .from = p.name, .to = s.name, .id = id, .copies = copies });
            }
        }
    }

    // Everything the assembler needs is now settled, which is the point it can be
    // built at all.
    var out = LirAssembler.init(layout, frame, arena, stubs.items, save_sets, func.children);
    defer out.deinit(mem);
    const fusion = try Fusion.plan(arena, func.blocks, func.insn_count);

    // Where each block ended, so a protected block's pc range is known once the
    // walk is done. Its start is `positions.items[b.name]`.
    const ends = try mem.alloc(usize, func.blocks.len);
    defer mem.free(ends);

    for (func.blocks) |b| {
        positions.items[b.name] = @intCast(out.currentPosition());

        out.cur_origin = b.firstOrigin();
        defer out.cur_origin = .none;

        if (b.entry) {
            // A frame with no slots has nothing to set up or tear down.
            if (frame.slots != 0) try out.append(mem, null, .{ .pushframe = frame });
            // Copy entry (register) parameters in to their assign regs.
            try out.emitParallel(mem, try entryCopies(arena, layout, b));
        }

        // Emit any copies for incoming edges
        if (head[b.name]) |copies| try out.emitParallel(mem, copies);

        var it = b.instructionIter(.{});
        while (it.next()) |insn| {
            if (insn.alias != null) continue;

            try out.pushInsn(mem, insn, b, tail, &fusion);
        }

        ends[b.name] = out.currentPosition();
    }

    // Stubs last, so nothing falls into them.
    for (stubs.items) |stub| {
        positions.items[stub.id] = @intCast(out.currentPosition());
        out.cur_origin = func.blocks[stub.from].terminatorOrigin();
        defer out.cur_origin = .none;

        try out.emitParallel(mem, stub.copies);
        try out.append(mem, null, .{ .jump = .{ .target = @intCast(stub.to) } });
    }

    out.rewriteStubs(&positions);

    // One row per run of consecutive blocks sharing a handler. Blocks are
    // emitted in `func.blocks` order, so a run is contiguous in pc.
    var catches: std.ArrayList(CatchEntry) = .empty;
    for (func.blocks) |b| {
        const pad = b.handler orelse continue;
        const start = positions.items[b.name];
        const end = ends[b.name];
        if (start == end) continue;

        const handler_pc = std.math.cast(u16, positions.items[pad.name]) orelse
            return error.TargetOutOfRange;
        if (catches.items.len > 0) {
            const last = &catches.items[catches.items.len - 1];
            if (last.end_pc == start and last.handler_pc == handler_pc) {
                last.end_pc = std.math.cast(u16, end) orelse return error.TargetOutOfRange;
                continue;
            }
        }
        try catches.append(arena, .{
            .start_pc = std.math.cast(u16, start) orelse return error.TargetOutOfRange,
            .end_pc = std.math.cast(u16, end) orelse return error.TargetOutOfRange,
            .handler_pc = handler_pc,
            .kind = if (pad.is_ensure_pad) .ensure else .rescue,
        });
    }

    std.debug.assert(out.origins.items.len == out.insns.items.len);

    const insns = try out.insns.toOwnedSlice(mem);
    errdefer mem.free(insns);
    const origins = try out.origins.toOwnedSlice(mem);
    errdefer mem.free(origins);
    try verify(insns);
    if (check) try checkAllocation(mem, func, out.layout, frame, insns, out.symbols.items, catches.items);
    return .{ .insns = insns, .catches = catches.items, .origins = origins };
}

/// One move of a parallel copy, with endpoints that may be registers or slots.
const Move = struct {
    src: Home,
    dst: Home,

    // Returns true if it's an identity move. Same notion of "same place" that
    // `parcopy` will use, because it is literally the ordering `parcopy` is given.
    fn isIdentity(m: Move) bool {
        return Home.order(m.src, m.dst) == .eq;
    }
};

const HomeCopy = parcopy.RegisterCopy(Home);

/// The parallel copy implied by `s`'s phis on the edge from predecessor `pi`, with
/// identity moves dropped. Empty when every move was an identity, which is what
/// keeps a no-op edge from earning a stub.
fn edgeCopies(
    arena: std.mem.Allocator,
    layout: Layout,
    s: *BasicBlock,
    pi: usize,
) ![]Move {
    var parallel: std.ArrayList(Move) = .empty;
    errdefer parallel.deinit(arena);

    var phis = s.phiIter();
    while (phis.next()) |phi| {
        if (phi.alias != null) continue;
        const move: Move = .{
            .src = layout.homeOf(phi.data.phi.params.items[pi]),
            .dst = layout.homeOf(phi),
        };
        if (!move.isIdentity()) try parallel.append(arena, move);
    }
    return parallel.toOwnedSlice(arena);
}

// Ensure getparams are in the prologue
fn verifyParamPrologue(func: *Function) !void {
    for (func.blocks) |b| {
        // Only the entry block has a prologue at all; a `getparam` anywhere else is
        // wrong no matter what precedes it.
        var in_prologue = b.entry;
        var it = b.instructionIter(.{});
        while (it.next()) |insn| {
            if (insn.alias != null) continue;
            switch (insn.data) {
                .getparam, .getblockparam => if (!in_prologue) return error.ParamsNotInEntryPrologue,
                // Phis emit no code of their own — they become edge copies placed
                // before this block — so one does not end the run.
                .phi => {},
                else => in_prologue = false,
            }
        }
    }
}

fn entryCopies(arena: std.mem.Allocator, layout: Layout, entry: *BasicBlock) ![]Move {
    var parallel: std.ArrayList(Move) = .empty;
    errdefer parallel.deinit(arena);

    var it = entry.instructionIter(.{});
    while (it.next()) |insn| {
        if (insn.alias != null) continue;
        // Parameters are only meaningful while they are still contiguous with
        // entry, so stop at the first instruction that is not one.
        const x = switch (insn.data) {
            .getparam => |x| x,
            .getblockparam => {
                const move: Move = .{ .src = .{ .reg = blk_transfer }, .dst = layout.homeOf(insn) };
                if (!move.isIdentity()) try parallel.append(arena, move);
                continue;
            },
            .phi => continue,
            else => break,
        };
        if (x.index >= max_args) continue;
        const move: Move = .{
            .src = .{ .reg = arg(@intCast(x.index)) },
            .dst = layout.homeOf(insn),
        };
        if (!move.isIdentity()) try parallel.append(arena, move);
    }
    return parallel.toOwnedSlice(arena);
}

fn appendMove(arena: std.mem.Allocator, list: *std.ArrayList(Move), src: Home, dst: Home) !void {
    const move: Move = .{ .src = src, .dst = dst };
    if (!move.isIdentity()) try list.append(arena, move);
}

/// A save mask spelled out as ascending register numbers into `buf`, the order
/// `pushregs` pushes them. `buf` must hold `@popCount(mask)` entries; `total_regs`
/// always does, so callers expand into a stack array and never allocate.
fn expandMask(mask: regalloc.RegSet, buf: []Reg) []Reg {
    var m = mask;
    var i: usize = 0;
    while (m != 0) : (i += 1) {
        buf[i] = @intCast(@ctz(m));
        m &= m - 1; // clear the lowest set bit
    }
    return buf[0..i];
}

/// Whether anything reads the value defined at `pos`. `Interval.setFrom` gives a
/// definition with no reads exactly the range `[pos, pos+1)`, so a result nobody
/// uses — `puts x` at statement level — is detectable without a new predicate,
/// and the move out of `ret` can be skipped.
fn resultLive(intervals: []Interval, pos: u64) bool {
    const iv = intervals[pos];
    if (iv.ranges.items.len == 0) return false;
    return !iv.endsBefore(pos + 1);
}

/// The constant `op` is, when it fits an instruction's immediate.
fn immediate(op: *Insn) ?i16 {
    const def = op.resolve();
    if (def.data != .loadi) return null;
    return std.math.cast(i16, @as(i64, @bitCast(def.data.loadi.val)));
}

const Fusion = struct {
    /// Saturating: only "one" and "all of them" are ever asked, and a constant
    /// used 255 times or more just stays in a register.
    uses: []u8 = &.{},
    /// How many of those uses take the instruction, a constant, as an immediate.
    imm_uses: []u8 = &.{},
    branches: std.DynamicBitSetUnmanaged = .{},

    fn plan(arena: std.mem.Allocator, blocks: []const *BasicBlock, insn_count: usize) !Fusion {
        var out: Fusion = .{
            .uses = try arena.alloc(u8, insn_count),
            .imm_uses = try arena.alloc(u8, insn_count),
            .branches = try .initEmpty(arena, insn_count),
        };
        @memset(out.uses, 0);
        @memset(out.imm_uses, 0);
        for (blocks) |b| {
            var it = b.instructionIter(.{});
            while (it.next()) |insn| {
                if (insn.alias != null) continue;
                var ops = insn.data.inputIter();
                while (ops.next()) |op| out.uses[op.resolve().id] +|= 1;
            }
        }
        // The uses are all counted, so a branch can be decided at its `cond`.
        for (blocks) |b| {
            var prev: ?*Insn = null;
            var it = b.instructionIter(.{});
            while (it.next()) |insn| {
                if (insn.alias != null) continue;
                defer prev = insn;
                switch (insn.data) {
                    .add, .sub => |x| out.immediateUse(x.rhs),
                    .cond => |x| {
                        const p = prev orelse continue;
                        if (!p.isComparison() or x.condition.resolve() != p or out.uses[p.id] != 1) continue;
                        out.branches.set(p.id);
                        switch (p.data) {
                            inline .lt, .lte, .gt, .gte => |c| out.immediateUse(c.rhs),
                            else => unreachable,
                        }
                    },
                    else => {},
                }
            }
        }
        return out;
    }

    fn immediateUse(self: *Fusion, op: *Insn) void {
        if (immediate(op) != null) self.imm_uses[op.resolve().id] +|= 1;
    }

    fn fusesBranch(self: *const Fusion, insn: *const Insn) bool {
        return insn.id < self.branches.bit_length and self.branches.isSet(insn.id);
    }

    fn absorbed(self: *const Fusion, insn: *const Insn) bool {
        if (insn.id >= self.uses.len) return false;
        const uses = self.uses[insn.id];
        return uses != 0 and uses != std.math.maxInt(u8) and self.imm_uses[insn.id] == uses;
    }
};

fn fixnum(val: u64) !Value {
    const signed: i64 = @bitCast(val);
    return Value.fromIntChecked(signed) orelse error.IntegerTooWideForFixnum;
}

fn floatImmediate(val: f64) Immediate {
    if (Value.flonumFromDouble(val)) |v| return .{ .imm = v };
    return .{ .float = val };
}

/// The two things a flat instruction list can get wrong silently:
///
/// - A branch target out of range. An unresolved label reads as `unresolved`,
///   so a lowering pass that drops a block — or splits an edge and never fixes
///   up the stub's target — fails here rather than in the VM.
/// - Frame instructions disagreeing on `slots`. This is what the redundant
///   count on the teardown is for: an imbalance is a corrupted stack pointer on
///   a real machine, not an error.
/// - A pop that does not undo its `pushregs`. Same failure as the frame, one level
///   down: pop the wrong register and a live value is silently replaced by another.
/// - An `ldrslot` or `strslot` outside the slots the frame reserved. `base + slot` is not
///   bounds-checked by the VM, so an off-by-one in the env bias reads or writes
///   another frame's memory — silently, and only sometimes.
fn verify(insns: []const LirInsn) !void {
    var slots: ?Slot = null;

    // The runs do not nest, so one pending mask is the whole shadow stack.
    var pushed: ?u16 = null;

    var arg_depth: usize = 0;

    for (insns) |insn| {
        switch (insn) {
            .jump => |x| {
                if (x.target >= insns.len) return error.BadTarget;
            },
            inline .brif, .brcmp, .brcmpi => |x| {
                if (x.truthy >= insns.len or x.falsy >= insns.len) return error.BadTarget;
            },
            // Capturing both prongs in one arm is legal only because `Frame` is
            // a single named type.
            .pushframe, .popframe => |f| {
                if (slots) |s| {
                    if (s != f.slots) return error.FrameSizeMismatch;
                } else slots = f.slots;
            },
            // The entry block's `pushframe` is the first instruction emitted, so
            // a slot reference with no frame yet is a lowering that reordered
            // blocks rather than a frame this check cannot see.
            .ldrslot => |x| {
                if (x.slot >= (slots orelse return error.SlotBeforeFrame)) return error.SlotOutOfFrame;
            },
            .strslot => |x| {
                if (x.slot >= (slots orelse return error.SlotBeforeFrame)) return error.SlotOutOfFrame;
            },
            .pushregs => |x| {
                if (arg_depth != 0) return error.ArgsSpanSurvivorRun;
                if (pushed != null) return error.NestedSurvivorRun;
                pushed = x.mask;
            },
            .popregs => |x| try popSurvivors(&pushed, x.mask, arg_depth),
            .pusharg => arg_depth += 1,
            .pushcount => arg_depth += 1,
            // A dynamic (splat) drop closes a run the VM pushed, not this LIR, so
            // there is nothing in the model to balance. A static one is `count`
            // args plus the count slot pushed on top of them.
            .dropargs => |x| if (!x.dynamic) {
                if (arg_depth < x.count + 1) return error.DropWithoutPush;
                arg_depth -= x.count + 1;
            },
            else => if (insn.savedMask() != 0) try popSurvivors(&pushed, insn.savedMask(), arg_depth),
        }
    }
    // A call site emits both runs or neither, and they never span a branch, so
    // anything left on the stack means lowering dropped a pop.
    if (pushed != null) return error.PushWithoutPop;
    if (arg_depth != 0) return error.PushWithoutPop;
}

fn popSurvivors(pushed: *?u16, mask: u16, arg_depth: usize) !void {
    if (arg_depth != 0) return error.ArgsSpanSurvivorRun;
    const want = pushed.* orelse return error.PopWithoutPush;
    if (want != mask) return error.PopDisagreesWithPush;
    pushed.* = null;
}

// The basic-block structure of a flat LIR sequence.
pub const BlockMap = struct {
    pub const Id = u32;

    /// A pc that does not start a block.
    pub const none: Id = std.math.maxInt(Id);

    /// Start pc of each block in ascending order, with `insns.len` as a sentinel so
    /// block `b` runs from `starts[b]` to `starts[b + 1]`.
    starts: []const u32,

    /// Block index by pc; `none` for a pc that doesn't start one.
    block_of: []const Id,

    catches: []const CatchEntry,

    /// Leaders are pc 0, every branch target, whatever follows a terminator, and every
    /// landing pad — a pad is reached by no branch, so nothing else marks it.
    ///
    /// Targets are assumed in range; `verify` has already bounded them.
    pub fn of(mem: std.mem.Allocator, insns: []const LirInsn, catches: []const CatchEntry) !BlockMap {
        std.debug.assert(insns.len > 0);

        const leader = try mem.alloc(bool, insns.len);
        @memset(leader, false);
        leader[0] = true;
        for (insns, 0..) |insn, pc| {
            const next = pc + 1;
            switch (insn) {
                .jump => |x| {
                    leader[x.target] = true;
                    if (next < insns.len) leader[next] = true;
                },
                inline .brif, .brcmp, .brcmpi => |x| {
                    leader[x.truthy] = true;
                    leader[x.falsy] = true;
                    if (next < insns.len) leader[next] = true;
                },
                .leave, .throw => if (next < insns.len) {
                    leader[next] = true;
                },
                else => {},
            }
        }
        for (catches) |c| leader[c.handler_pc] = true;

        var starts: std.ArrayList(u32) = .empty;
        const block_of = try mem.alloc(Id, insns.len);
        for (leader, 0..) |is_leader, pc| {
            block_of[pc] = none;
            if (!is_leader) continue;
            block_of[pc] = @intCast(starts.items.len);
            try starts.append(mem, @intCast(pc));
        }
        try starts.append(mem, @intCast(insns.len));

        return .{ .starts = starts.items, .block_of = block_of, .catches = catches };
    }

    pub fn count(self: *const BlockMap) usize {
        return self.starts.len - 1;
    }

    pub fn startOf(self: *const BlockMap, b: Id) u32 {
        return self.starts[b];
    }

    /// One past the last pc of `b`.
    pub fn endOf(self: *const BlockMap, b: Id) u32 {
        return self.starts[b + 1];
    }

    /// The block `pc` starts, or `none` when it starts none.
    pub fn blockAt(self: *const BlockMap, pc: u32) Id {
        return self.block_of[pc];
    }

    /// The handler protecting the block starting at `pc`, if any.
    pub fn handlerOf(self: *const BlockMap, pc: u32) ?u32 {
        for (self.catches) |c| {
            if (pc >= c.start_pc and pc < c.end_pc) return c.handler_pc;
        }
        return null;
    }

    // Get successors of `b`
    pub fn successorsOf(self: *const BlockMap, insns: []const LirInsn, b: Id) !Successors {
        var out: Successors = .{};
        const end = self.endOf(b);
        switch (insns[end - 1]) {
            .jump => |x| try out.add(self, x.target),
            inline .brif, .brcmp, .brcmpi => |x| {
                try out.add(self, x.truthy);
                try out.add(self, x.falsy);
            },
            .leave, .throw => {},
            else => if (end < insns.len) try out.add(self, end),
        }
        return out;
    }

    pub const Successors = struct {
        buf: [2]Id = undefined,
        len: u8 = 0,

        fn add(self: *Successors, map: *const BlockMap, pc: u32) !void {
            const b = map.blockAt(pc);
            if (b == none) return error.TargetNotBlockStart;
            self.buf[self.len] = b;
            self.len += 1;
        }

        pub fn slice(self: *const Successors) []const Id {
            return self.buf[0..self.len];
        }
    };
};

const Congruence = struct {
    classes: UnionFind(ir.InstructionId),

    fn of(mem: std.mem.Allocator, func: *Function, count: usize) !Congruence {
        var classes = try UnionFind(ir.InstructionId).init(mem, count);

        for (func.blocks) |b| {
            var phis = b.phiIter();
            while (phis.next()) |phi| {
                // A trivial phi is already forwarded to what it aliases, so uniting
                // it would drag a dead id into the class.
                if (phi.alias != null) continue;
                // The frontend nil-seeds every declared local, so a live phi
                // always merges something.
                std.debug.assert(phi.data.phi.params.items.len > 0);
                const id = phi.resolve().id;
                // The phi second, so the class is named after it rather than after an argument.
                for (phi.data.phi.params.items) |param| classes.unite(param.resolve().id, id);
            }
        }
        classes.flatten();

        return .{ .classes = classes };
    }

    /// Get the representative instruction id for `id`.
    pub fn classOf(self: *const Congruence, id: ir.InstructionId) ir.InstructionId {
        return self.classes.classOf(id);
    }
};

const Checker = struct {
    const BlockId = BlockMap.Id;

    /// A location's symbolic contents.
    ///
    /// This is a lattice where unknown is the top (we don't know the value),
    /// the middle is a vreg, and the bottom is "conflicted", which means we
    /// saw conflicting vregs as values.
    const Sym = enum(ir.InstructionId) {
        conflicted = std.math.maxInt(ir.InstructionId),
        unknown = std.math.maxInt(ir.InstructionId) - 1,
        _,

        fn of(id: ir.InstructionId) Sym {
            std.debug.assert(id < @backingInt(Sym.unknown));
            return @fromBackingInt(@intCast(id));
        }

        /// Commutative and associative, with `unknown` the identity and `conflicted`
        /// absorbing: the three properties that make the merge below reach a fixpoint
        /// no matter what order the blocks are walked in.
        fn meet(a: Sym, b: Sym) Sym {
            if (a == .unknown) return b;
            if (b == .unknown) return a;
            return if (a == b) a else .conflicted;
        }

        fn label(self: Sym, buf: []u8) []const u8 {
            return switch (self) {
                .unknown => "nothing",
                .conflicted => "two different values",
                else => std.fmt.bufPrint(buf, "v{d}", .{@backingInt(self)}) catch "v?",
            };
        }
    };

    insns: []const LirInsn,
    symbols: []const SymbolicIr,
    congruence: Congruence,

    blocks: BlockMap,

    /// `blocks * width`: the state on entry to each block. One state is the whole
    /// register file followed by one symbol per frame slot.
    states: []Sym,

    width: usize, // number of regs + stack slots used

    /// Whether a block has ever been queued, so a first visit that establishes
    /// nothing still gets walked. Doubles as reachability once `solve` is done.
    queued: []bool,

    /// Whether reads are being checked. Off while the fixpoint is still moving.
    checking: bool = false,

    /// Whether a failed check prints who to blame. Off only in the tests that hand
    /// the checker a stream built to fail, where the log line is the expected
    /// result and the test runner counts a logged error as a failure.
    blame: bool = true,

    /// Incoming argument slots below `fp`, by `back - 1`. The entry seeding is the
    /// only thing that writes them — a parallel copy never targets one — so they
    /// are not part of the per-block state.
    incoming: []Sym,

    fn init(
        mem: std.mem.Allocator,
        insns: []const LirInsn,
        symbols: []const SymbolicIr,
        catches: []const CatchEntry,
        congruence: Congruence,
        slots: Slot,
        argc: u16,
    ) !Checker {
        std.debug.assert(insns.len == symbols.len);
        std.debug.assert(insns.len > 0);

        const blocks = try BlockMap.of(mem, insns, catches);

        const width = total_regs + @as(usize, slots);
        const self: Checker = .{
            .insns = insns,
            .symbols = symbols,
            .congruence = congruence,
            .blocks = blocks,
            .states = try mem.alloc(Sym, blocks.count() * width),
            .width = width,
            .queued = try mem.alloc(bool, blocks.count()),
            .incoming = try mem.alloc(Sym, argc),
        };
        @memset(self.states, .unknown);
        @memset(self.queued, false);
        @memset(self.incoming, .unknown);
        return self;
    }

    /// On entry, argument `i` is in `arg(i)` and the overflow arguments are in the
    /// incoming slots — the homes `entryCopies` reads from. Without this every
    /// parameter reads as unestablished and nothing downstream can be checked.
    fn seedParams(self: *Checker, func: *Function, layout: Layout) void {
        var it = func.head.instructionIter(.{});
        while (it.next()) |insn| {
            if (insn.alias != null) continue;
            // Parameters are only meaningful while they are still contiguous
            // with entry, the same window `entryCopies` reads.
            const param = switch (insn.data) {
                .getparam => |x| x,
                .getblockparam => {
                    regsOf(self.stateOf(0))[blk_transfer] = self.sym(insn.resolve().id);
                    continue;
                },
                // Nothing branches to the entry block, so nothing merges into it
                // either: a live phi here is a frontend bug, not a run to skip.
                // Nothing branches to the entry block, so nothing merges into
                // it and a phi cannot be here.
                .phi => unreachable,
                else => break,
            };
            const value = self.sym(insn.resolve().id);

            // deal with calling convention here.  Params point at their
            // index, but it's up to us to split them in to regs vs
            // "passed in via stack values"
            if (param.index < max_args) {
                regsOf(self.stateOf(0))[arg(@intCast(param.index))] = value;
            } else {
                // `back = argc - index + 1` (the count slot sits at `back == 1`),
                // the offset `homeOf` gives it. `incoming[0]` holds that count.
                self.incoming[layout.argc - param.index] = value;
            }
        }
    }

    fn stateOf(self: *const Checker, b: BlockId) []Sym {
        return self.states[b * self.width ..][0..self.width];
    }

    fn regsOf(state: []Sym) []Sym {
        return state[0..total_regs];
    }

    fn slotsOf(state: []Sym) []Sym {
        return state[total_regs..];
    }

    fn sym(self: *const Checker, id: ir.InstructionId) Sym {
        return Sym.of(self.congruence.classOf(id));
    }

    fn read(self: *const Checker, pc: u32, operand: Operand, regs: []const Sym) !void {
        if (!self.checking) return;

        const want = self.sym(operand.orig);
        const got = regs[operand.reg];
        if (got == want) return;

        // An error set carries no payload, and where and what is the whole value
        // of this over the crash it is meant to precede.
        var rbuf: [32]u8 = undefined;
        var wbuf: [32]u8 = undefined;
        var gbuf: [32]u8 = undefined;
        if (self.blame) std.log.err(
            "regalloc check: pc {d} ({s}) reads {s}, which should hold {s} but holds {s}",
            .{
                pc,
                @tagName(self.insns[pc]),
                regLabel(operand.reg, &rbuf),
                want.label(&wbuf),
                got.label(&gbuf),
            },
        );
        return switch (got) {
            .unknown => error.ReadUnestablished,
            .conflicted => error.ReadConflicted,
            else => error.ReadWrongValue,
        };
    }

    /// `writeReg`'s names, for a log line rather than a dump.
    fn regLabel(reg: Reg, buf: []u8) []const u8 {
        var w = std.Io.Writer.fixed(buf);
        writeReg(reg, &w) catch return "r?";
        return w.buffered();
    }

    fn step(self: *const Checker, mem: std.mem.Allocator, pc: u32, state: []Sym, stack: *std.ArrayList(Sym)) !void {
        const insn = self.insns[pc];
        const regs = regsOf(state);
        const slots = slotsOf(state);

        switch (self.symbols[pc]) {
            .move => {
                const x = insn.mov;
                regs[x.dst] = regs[x.src];
            },
            .spill => switch (insn) {
                .strslot => |x| slots[x.slot] = regs[x.src],
                .pushregs => |x| {
                    var buf: [total_regs]Reg = undefined;
                    for (expandMask(x.mask, &buf)) |r| try stack.append(mem, regs[r]);
                },
                else => unreachable,
            },
            .reload => switch (insn) {
                .ldrslot => |x| regs[x.dst] = slots[x.slot],
                .ldrarg => |x| regs[x.dst] = self.incoming[x.back - 1],
                .popregs => |x| try popRegs(stack, regs, x.mask),
                else => unreachable,
            },
            .op => |op| {
                // Every read before any write: an instruction whose result lands
                // in one of its own operand registers still read the operand.
                for (op.readList()) |operand| try self.read(pc, operand, regs);

                switch (insn) {
                    .pusharg => |x| try stack.append(mem, regs[x.src]),
                    // No SSA value behind it — never matched by a pop, only dropped.
                    .pushcount => try stack.append(mem, .unknown),
                    .dropargs => |x| if (!x.dynamic) {
                        // Static: `count` args plus the count slot on top of them.
                        // A dynamic (splat) drop closes a VM-pushed run this model
                        // never saw, so it leaves the stack untouched.
                        if (stack.items.len < x.count + 1) return error.DropWithoutPush;
                        stack.items.len -= x.count + 1;
                    },
                    // Re-entering the interpreter destroys every reg; a leaf call, its window.
                    else => {
                        const lost = insn.clobbered();
                        for (regs, 0..) |*r, i| {
                            if ((lost >> @intCast(i)) & 1 != 0) r.* = .unknown;
                        }
                    },
                }

                if (op.write) |w| regs[w.reg] = self.sym(w.orig);
                if (insn.savedMask() != 0) {
                    regs[ret_scratch] = regs[ret];
                    try popRegs(stack, regs, insn.savedMask());
                }
            },
        }
    }

    fn popRegs(stack: *std.ArrayList(Sym), regs: []Sym, mask: u16) !void {
        var buf: [total_regs]Reg = undefined;
        const saved = expandMask(mask, &buf);
        if (stack.items.len < saved.len) return error.PopWithoutPush;
        const from = stack.items.len - saved.len;
        for (saved, stack.items[from..]) |r, v| regs[r] = v;
        stack.items.len = from;
    }

    /// Merge `state` into `b`'s entry state, and queue it if anything moved.
    fn propagate(
        self: *Checker,
        mem: std.mem.Allocator,
        b: BlockId,
        state: []const Sym,
        work: *std.ArrayList(u32),
    ) !void {
        var moved = !self.queued[b];
        for (self.stateOf(b), state) |*dst, src| {
            const merged = Sym.meet(dst.*, src);
            if (merged != dst.*) {
                dst.* = merged;
                moved = true;
            }
        }
        if (!moved) return;
        self.queued[b] = true;
        try work.append(mem, b);
    }

    /// Per-walk buffers, so walking a block allocates nothing of its own.
    const Scratch = struct {
        cur: []Sym,
        /// The running meet over a protected block: an exception can fire at any
        /// instruction in the range, so the handler gets a contribution from every
        /// instruction point rather than only from the block's exit. A location the
        /// block writes twice reaches the handler as `conflicted`, which is the
        /// truth — an unwind from between the two writes leaves the first value.
        raised: []Sym,
        stack: std.ArrayList(Sym) = .empty,
    };

    /// Walk one block from its entry state. With `work`, this is a fixpoint
    /// iteration and the exit state is merged into the successors; without it, the
    /// entry states are already final and this is the pass that assigns blame.
    fn walk(
        self: *Checker,
        mem: std.mem.Allocator,
        b: u32,
        s: *Scratch,
        work: ?*std.ArrayList(u32),
    ) !void {
        @memcpy(s.cur, self.stateOf(b));
        @memset(s.raised, .unknown);
        s.stack.clearRetainingCapacity();

        const start = self.blocks.startOf(b);
        const end = self.blocks.endOf(b);
        const handler = self.blocks.handlerOf(start);

        for (start..end) |pc| {
            if (handler != null) {
                for (s.raised, s.cur) |*dst, src| dst.* = Sym.meet(dst.*, src);
            }
            try self.step(mem, @intCast(pc), s.cur, &s.stack);
        }

        // A survivor run and its restores, and an overflow-argument run and its
        // drop, are emitted together inside one instruction's lowering, so anything
        // still on the stack means a run escaped the block it was emitted in and
        // everything above it is being read at the wrong depth.
        if (s.stack.items.len != 0) return error.StackSpansBlocks;

        const w = work orelse return;

        if (handler) |pad| {
            // An unwind restores no registers, which costs no precision here:
            // `verifyHandlerLiveIn` has already established that everything a
            // landing pad reads is in a slot.
            @memset(regsOf(s.raised), .unknown);
            const to = self.blocks.blockAt(pad);
            if (to == BlockMap.none) return error.TargetNotBlockStart;
            try self.propagate(mem, to, s.raised, w);
        }

        const succs = try self.blocks.successorsOf(self.insns, b);
        for (succs.slice()) |succ| try self.propagate(mem, succ, s.cur, w);
    }

    /// walk a block, merge its exit state into each successor, re-queue whatever moved
    fn solve(self: *Checker, mem: std.mem.Allocator, s: *Scratch) !void {
        var work: std.ArrayList(BlockId) = .empty;
        try work.append(mem, 0);
        self.queued[0] = true;

        while (work.pop()) |b| try self.walk(mem, b, s, &work);
    }

    fn run(self: *Checker, mem: std.mem.Allocator) !void {
        var s: Scratch = .{
            .cur = try mem.alloc(Sym, self.width),
            .raised = try mem.alloc(Sym, self.width),
        };
        try self.solve(mem, &s);

        // Entry states are final now, so the same bad read is reported the same way
        // whatever order the worklist happened to take through the CFG. Checking
        // during the fixpoint would blame whichever predecessor arrived first.
        self.checking = true;
        for (0..self.blocks.count()) |b| {
            // `queued` was set the first time a block was reached, so a block that
            // never got queued is unreachable and its entry state is meaningless.
            if (self.queued[b]) try self.walk(mem, @intCast(b), &s, null);
        }
    }
};

/// Check the allocator's answer against what the lowering said it was doing.
fn checkAllocation(
    mem: std.mem.Allocator,
    func: *Function,
    layout: Layout,
    frame: Frame,
    insns: []const LirInsn,
    symbols: []const SymbolicIr,
    catches: []const CatchEntry,
) !void {
    if (insns.len == 0) return;

    var scratch = std.heap.ArenaAllocator.init(mem);
    defer scratch.deinit();
    const a = scratch.allocator();

    var ck = try Checker.init(
        a,
        insns,
        symbols,
        catches,
        try Congruence.of(a, func, layout.intervals.len),
        frame.slots,
        layout.argc,
    );
    ck.seedParams(func, layout);
    return ck.run(a);
}

/// Compile `func` and every function nested in it, and write the result as text.
///
/// **This is a test oracle, not a CLI dump.** The command line has `--lir`,
/// which prints the *encoded* form — the thing that will actually be executed — and
/// there is no reason to offer two flags whose output is identical by construction.
/// What survives here is the reference the identity is measured against: this reads
/// straight off the `LirInsn` union, `interpreter.dump` reads off `[]u64`, and
/// `"iseq dump is byte-identical to the lir dump"` says the encoding lost nothing.
/// Delete this and that test has nothing to compare to.
///
/// It also stays the place to print from when the encoder itself is what is suspect,
/// since it is the one text form that does not go through it.
///
/// This lives here rather than in `src/printers/` because it prints *this backend's*
/// instruction set. Zig's privacy is per-file, so a printer anywhere else would pin
/// `LirInsn`, `Frame`, and the four scratch-register constants public for as long as
/// the dump exists.
///
/// Nested functions are included, which the HIR printers do not do — a file whose
/// whole content is `def foo ... end` would otherwise dump a `defmethod` and
/// nothing about the method.
pub fn dump(mem: std.mem.Allocator, func: *Function, w: *std.Io.Writer) !void {
    if (compile(mem, func)) |compiled| {
        defer compiled.deinit(mem);
        try printFunction(mem, func.getName(), compiled.insns, w);
    } else |err| {
        // One function that will not lower should not hide the rest of the file,
        // and *which* one failed is most of what you want to know. The cost is
        // that a genuine OOM also arrives as printed text.
        try w.print("function %{s}() {{\n    <error: {t}>\n}}\n\n", .{ func.getName(), err });
    }

    for (func.children) |child| try dump(mem, child, w);
}

/// One already-lowered function as text, wrapper included.
///
/// Public for `interpreter.zig`, which disassembles the encoded form and has to
/// produce the same bytes. Sharing the formatter is what makes that identity
/// structural rather than something two copies of these format strings happen to
/// agree on until one of them is edited.
pub fn printFunction(
    mem: std.mem.Allocator,
    name: []const u8,
    insns: []const LirInsn,
    w: *std.Io.Writer,
) !void {
    try printFunctionWith(mem, name, insns, null, w);
}

pub const Position = struct {
    path: []const u8,
    line: u32,
    column: u32,
};

pub fn printFunctionWith(
    mem: std.mem.Allocator,
    name: []const u8,
    insns: []const LirInsn,
    positions: ?[]const ?Position,
    w: *std.Io.Writer,
) !void {
    try w.print("function %{s}() {{\n", .{name});
    try printBody(mem, insns, positions, w);
    try w.print("}}\n\n", .{});
}

/// Column the position comment starts at, matching the HIR printer's.
const position_column = 40;

fn printBody(
    mem: std.mem.Allocator,
    insns: []const LirInsn,
    positions: ?[]const ?Position,
    w: *std.Io.Writer,
) !void {
    // Which instructions something branches to. In a flat list this is the only
    // thing distinguishing a loop header or a critical-edge stub from an ordinary
    // run of instructions, so it gets a margin column of its own.
    const targeted = try mem.alloc(bool, insns.len);
    defer mem.free(targeted);
    @memset(targeted, false);
    for (insns) |insn| {
        switch (insn) {
            .jump => |x| targeted[x.target] = true,
            inline .brif, .brcmp, .brcmpi => |x| {
                targeted[x.truthy] = true;
                targeted[x.falsy] = true;
            },
            else => {},
        }
    }

    const pos_width = digits(insns.len);
    for (insns, 0..) |insn, i| {
        try w.print("{s}", .{if (targeted[i]) ">" else " "});
        try w.splatByteAll(' ', pos_width - digits(i) + 2);
        try w.print("{d}   ", .{i});

        const all = positions orelse {
            try printInsn(insn, w);
            try w.print("\n", .{});
            continue;
        };

        // Rendered into a buffer first because the comment is aligned, and the width
        // is not known until the instruction has been printed.
        var buf: [512]u8 = undefined;
        var line = std.Io.Writer.fixed(&buf);
        printInsn(insn, &line) catch {
            // Too long to align. Print it plain and skip the comment rather than
            // truncate the instruction.
            try printInsn(insn, w);
            try w.print("\n", .{});
            continue;
        };
        const text = line.buffered();
        try w.writeAll(text);
        try w.splatByteAll(' ', (position_column -| text.len) + 1);
        if (all[i]) |pos| {
            try w.print("; {s}:{d}:{d}\n", .{ pos.path, pos.line, pos.column });
        } else {
            try w.print("; -\n", .{});
        }
    }
}

fn digits(n: usize) usize {
    var d: usize = 1;
    var v = n;
    while (v >= 10) : (v /= 10) d += 1;
    return d;
}

/// Wide enough for the longest tag, so the operand column lines up. Computed rather
/// than chosen: an instruction added tomorrow keeps the dump aligned.
const mnemonic_width = blk: {
    var max = 0;
    for (@typeInfo(LirInsn).@"union".field_names) |n| max = @max(max, n.len);
    break :blk max + 1;
};

fn printInsn(insn: LirInsn, w: *std.Io.Writer) !void {
    // The tag name verbatim, not a mnemonic table. `interpreter.Op` is generated from
    // these same field names, so a dump reads with the same words as the dispatch loop
    // it predicts — and there is no second list to drift out of step.
    try mnemonic(w, @tagName(insn));

    switch (insn) {
        .alen => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
        },
        .mov => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
        },
        .ldrslot => |x| {
            try writeReg(x.dst, w);
            try w.print(", [{d}]", .{x.slot});
        },
        .strslot => |x| {
            try w.print("[{d}], ", .{x.slot});
            try writeReg(x.src, w);
        },
        .ldrcref => |x| try writeReg(x.dst, w),
        .ldrfrozencore => |x| try writeReg(x.dst, w),
        .ldrrootcbase => |x| try writeReg(x.dst, w),
        .ldrblock => |x| {
            try writeReg(x.dst, w);
            if (x.maybe_bmethod) try w.print(", maybe_bmethod", .{});
        },
        .ldrimm => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            switch (x.val) {
                .imm => |v| try writeValue(v, w),
                .str => |b| try w.print("\"{s}\"", .{b.bytes}),
                .big => |b| try w.print("{s}big{any}", .{ if (b.negative) "-" else "", b.digits }),
                .float => |d| try w.print("{d}", .{d}),
                .encoding => |e| try w.print("{s}", .{encoding.name(e)}),
                .regexp => |r| try w.print("/{s}/{s}{s}{s}", .{
                    r.bytes,
                    if (r.options.multiline) "m" else "",
                    if (r.options.ignorecase) "i" else "",
                    if (r.options.extended) "x" else "",
                }),
                .class, .method => |n| try w.print("{s}", .{n}),
            }
        },
        .dup => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
            try w.print(", {s}", .{@tagName(x.layout)});
        },
        .toregexp => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
            try w.print(", {d}", .{@as(u8, @bitCast(x.options))});
        },
        .getbackref => |x| {
            try writeReg(x.dst, w);
            try w.print(", {s}", .{@tagName(x.which.kind)});
            if (x.which.kind == .group) try w.print(" {d}", .{x.which.n});
        },
        .anytostring => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.recv, w);
            try w.print(", ", .{});
            try writeReg(x.str, w);
        },
        .concatstring => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.lhs, w);
            try w.print(", ", .{});
            try writeReg(x.rhs, w);
        },
        .ldrsym => |x| {
            try writeReg(x.dst, w);
            try w.print(", :{s}", .{x.name});
        },
        .ldrconst => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.owner, w);
            try w.print(", %{s}", .{x.name});
        },
        .defined => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.on, w);
            try w.print(", ", .{});
            try writeReg(x.caller, w);
            try w.print(", %{s} ({s})", .{ x.what, @tagName(x.kind) });
        },
        .strconst => |x| {
            try writeReg(x.owner, w);
            try w.print(", %{s}, ", .{x.name});
            try writeReg(x.src, w);
        },
        .tst => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
        },
        .eql => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.lhs, w);
            try w.print(", ", .{});
            try writeReg(x.rhs, w);
        },
        .gte => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.lhs, w);
            try w.print(", ", .{});
            try writeReg(x.rhs, w);
        },
        .gt => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.lhs, w);
            try w.print(", ", .{});
            try writeReg(x.rhs, w);
        },
        .lte => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.lhs, w);
            try w.print(", ", .{});
            try writeReg(x.rhs, w);
        },
        .lt => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.lhs, w);
            try w.print(", ", .{});
            try writeReg(x.rhs, w);
        },
        .not => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
        },
        .intern => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
        },
        .istype => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
            try w.print(", {f}", .{x.types});
        },
        .checktype => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
            try w.print(", {f}", .{x.types});
        },
        .checkcmp => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
            try w.print(", ", .{});
            try writeReg(x.lhs, w);
            try w.print(", ", .{});
            try writeReg(x.rhs, w);
        },
        .checkdecl => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
            try w.print(", {f}", .{x.types});
            if (x.class) |k| {
                try w.print(" or kind of ", .{});
                try writeReg(k, w);
            }
        },
        .fixsign => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
        },
        inline .add, .sub, .mul, .div => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.lhs, w);
            try w.print(", ", .{});
            try writeReg(x.rhs, w);
        },
        inline .satadd, .addi, .subi => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
            try w.print(", {d}", .{x.imm});
        },
        .defmethod => |x| {
            try writeReg(x.cref, w);
            try w.print(", %{s}", .{x.name});
        },
        .defsmethod => |x| {
            try writeReg(x.recv, w);
            try w.print(", ", .{});
            try writeReg(x.cref, w);
            try w.print(", %{s}", .{x.name});
        },
        .defclass => |x| {
            try writeReg(x.cbase, w);
            try w.print(", %{s}, ", .{x.name});
            try writeReg(x.cref, w);
            try w.print(", ", .{});
            try writeReg(x.super, w);
        },
        .defsclass => |x| {
            try writeReg(x.recv, w);
            try w.print(", ", .{});
            try writeReg(x.cref, w);
        },
        .defmodule => |x| {
            try writeReg(x.cbase, w);
            try w.print(", %{s}, ", .{x.name});
            try writeReg(x.cref, w);
        },
        .ldrcbase => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.cref, w);
        },
        .makeblock => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.self, w);
            try w.print(", ", .{});
            try writeReg(x.cref, w);
            try w.print(", ", .{});
            try writeReg(x.ep, w);
        },
        .escape_env => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.cur, w);
        },
        .escape_block => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.cur, w);
        },
        .checkblock, .ldrblockself => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
        },
        // Like `call`: the block is in `blk_transfer`, `self` and arguments in
        // `arg(0)..`.
        .invokeblock => |x| try w.print("argc={d}{s}{s}", .{ x.argc, if (x.pair) ", pair" else "", if (x.splat) ", splat" else "" }),
        // No registers to name: the receiver and arguments are in `arg(0)..` by
        // the time this runs, put there by the `mov`s just above it (and the
        // block, when there is one, in `blk_transfer`).
        .call => |x| {
            try w.print("\"{s}\", argc={d}", .{ x.name, x.argc });
            if (x.has_block) try w.print(", block", .{});
            if (x.super) try w.print(", super", .{});
            if (x.static) |class| try w.print(", static={s}", .{class});
            if (x.final) |class| try w.print(", final={s}", .{class});
            if (x.simple) try w.print(", simple", .{});
        },
        .invokebuiltin => |x| try w.print("#{d}, argc={d}", .{ x.index, x.argc }),
        .pushregs, .popregs => |x| {
            var buf: [total_regs]Reg = undefined;
            try writeRegList(expandMask(x.mask, &buf), w);
        },
        .pushframe, .popframe => |f| {
            try w.print("slots={d}", .{f.slots});
            if (f.preserved.len > 0) {
                try w.print(", preserved=", .{});
                try writeRegList(f.preserved, w);
            }
        },
        .jump => |x| try w.print("@{d}", .{x.target}),
        .brif => |x| {
            try writeReg(x.cond, w);
            try w.print(", @{d}, @{d}", .{ x.truthy, x.falsy });
        },
        .brcmp => |x| {
            try w.print("{s} ", .{@tagName(x.kind)});
            try writeReg(x.lhs, w);
            try w.print(", ", .{});
            try writeReg(x.rhs, w);
            try w.print(", @{d}, @{d}", .{ x.truthy, x.falsy });
        },
        .brcmpi => |x| {
            try w.print("{s} ", .{@tagName(x.kind)});
            try writeReg(x.lhs, w);
            try w.print(", {d}, @{d}, @{d}", .{ x.imm, x.truthy, x.falsy });
        },
        .leave => |x| try writeReg(x.src, w),
        .throw => |x| {
            try writeReg(x.src, w);
            switch (x.kind) {
                .@"return" => |depth| try w.print(", return depth={d}", .{depth}),
                .@"break" => try w.print(", break", .{}),
            }
        },
        .ldrep => |x| {
            try writeReg(x.dst, w);
            try w.print(", depth={d}", .{x.depth});
        },
        .ldrlocal => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.ep, w);
            try w.print(", [{d}]", .{x.offset});
        },
        .strlocal => |x| {
            try writeReg(x.ep, w);
            try w.print(", [{d}], ", .{x.offset});
            try writeReg(x.src, w);
        },
        .ldrexc => |x| try writeReg(x.dst, w),
        .strexc => |x| try writeReg(x.src, w),
        .newhash => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.size, w);
        },
        .newarray => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.size, w);
        },
        .newrange => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.begin, w);
            try w.print(", ", .{});
            try writeReg(x.end, w);
        },
        .ldrglobal => |x| {
            try writeReg(x.dst, w);
            try w.print(" (\"{s}\")", .{x.name});
        },
        .strglobal => |x| {
            try writeReg(x.src, w);
            try w.print(" (\"{s}\")", .{x.name});
        },
        .aset, .hset => |x| {
            try writeReg(x.recv, w);
            try w.print(", ", .{});
            try writeReg(x.key, w);
            try w.print(", ", .{});
            try writeReg(x.value, w);
        },
        .aget => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.recv, w);
            try w.print(", ", .{});
            try writeReg(x.key, w);
        },
        .hget, .cget => |x| {
            try writeReg(x.recv, w);
            try w.print(", ", .{});
            try writeReg(x.key, w);
        },
        .cset => |x| {
            try writeReg(x.recv, w);
            try w.print(", ", .{});
            try writeReg(x.key, w);
            try w.print(", ", .{});
            try writeReg(x.value, w);
        },
        .alias => |x| {
            try writeReg(x.cref, w);
            try w.print(", ", .{});
            try writeReg(x.new_name, w);
            try w.print(", ", .{});
            try writeReg(x.old_name, w);
        },
        .strivar => |x| {
            try writeReg(x.recv, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
            try w.print(" (\"{s}\")", .{x.name});
        },
        .strclsivar => |x| {
            try writeReg(x.recv, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
            try w.print(" (\"{s}\")", .{x.name});
        },
        .ldrivar => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.recv, w);
            try w.print(" (\"{s}\")", .{x.name});
        },
        .ldrclsivar => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.recv, w);
            try w.print(" (\"{s}\")", .{x.name});
        },
        .pusharg => |x| try writeReg(x.src, w),
        .pushcount => |x| try w.print("{d}", .{x.count}),
        .ldrarg => |x| {
            try writeReg(x.dst, w);
            try w.print(", fp-{d}", .{x.back});
        },
        .dropargs => |x| try w.print("{d}{s}", .{ x.count, if (x.dynamic) " dynamic" else "" }),
        .ldrlayout => |x| try writeReg(x.dst, w),
        .paramgiven => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
        },
        .gather_rest => |x| {
            try writeReg(x.dst, w);
            try w.print(", first={d}, layout=", .{x.first});
            try writeReg(x.layout, w);
        },
    }
    if (insn.savedMask() != 0) {
        var buf: [total_regs]Reg = undefined;
        try w.print(", pops=", .{});
        try writeRegList(expandMask(insn.savedMask(), &buf), w);
    }
}

fn mnemonic(w: *std.Io.Writer, name: []const u8) !void {
    try w.print("{s}", .{name});
    try w.splatByteAll(' ', if (name.len >= mnemonic_width) 1 else mnemonic_width - name.len);
}

/// The scratch registers by name, everything else as `rN`. This is most of what
/// makes a dump readable: a sequentialized swap says nothing as `mov 10, r1` and
/// says everything as `mov parcopy_spare, r1`.
///
/// Each name is spelled exactly like the constant it stands for, even though two of
/// them are long enough to be worth shortening. A register you cannot grep for is a
/// register you have to go and identify by arithmetic on `num_regs`, which is the
/// whole thing this function exists to spare you.
fn writeReg(reg: Reg, w: *std.Io.Writer) !void {
    return switch (reg) {
        reload_a => w.print("reload_a", .{}),
        reload_b => w.print("reload_b", .{}),
        reload_c => w.print("reload_c", .{}),
        parcopy_spare => w.print("parcopy_spare", .{}),
        ret_scratch => w.print("ret_scratch", .{}),
        blk_transfer => w.print("blk_transfer", .{}),
        else => w.print("r{d}", .{reg}),
    };
}

fn writeRegList(regs: []const Reg, w: *std.Io.Writer) !void {
    try w.print("{{", .{});
    for (regs, 0..) |reg, i| {
        if (i > 0) try w.print(", ", .{});
        try writeReg(reg, w);
    }
    try w.print("}}", .{});
}

fn writeValue(val: Value, w: *std.Io.Writer) !void {
    if (val.isFixnum()) return w.print("{d}", .{val.toInt()});
    return switch (val) {
        .qnil => w.print("nil", .{}),
        .qtrue => w.print("true", .{}),
        .qfalse => w.print("false", .{}),
        // `Value` is a non-exhaustive `enum(u64)`, so heap objects and anything
        // added later land here rather than failing to compile.
        else => w.print("0x{x}", .{val.raw()}),
    };
}

test "BlockMap splits a sequence at its leaders" {
    const mem = std.testing.allocator;
    const insns = [_]LirInsn{
        .{ .pushframe = .{ .slots = 0, .preserved = &.{} } }, // 0
        .{ .brif = .{ .cond = 0, .truthy = 2, .falsy = 3 } }, // 1
        .{ .jump = .{ .target = 3 } }, // 2  — a target
        .{ .popframe = .{ .slots = 0, .preserved = &.{} } }, // 3  — a target
        .{ .leave = .{ .src = 0 } }, // 4
    };

    var arena = std.heap.ArenaAllocator.init(mem);
    defer arena.deinit();
    const map = try BlockMap.of(arena.allocator(), &insns, &.{});

    // Three blocks: the entry through the branch, the `jump`, and the exit.
    try std.testing.expectEqual(3, map.count());
    try std.testing.expectEqual(0, map.startOf(0));
    try std.testing.expectEqual(2, map.endOf(0));
    try std.testing.expectEqual(2, map.startOf(1));
    try std.testing.expectEqual(3, map.startOf(2));
    try std.testing.expectEqual(5, map.endOf(2));

    // A pc inside a block starts none of them.
    try std.testing.expectEqual(BlockMap.none, map.blockAt(1));
    try std.testing.expectEqual(BlockMap.none, map.blockAt(4));

    const entry = try map.successorsOf(&insns, 0);
    try std.testing.expectEqualSlices(BlockMap.Id, &.{ 1, 2 }, entry.slice());

    const middle = try map.successorsOf(&insns, 1);
    try std.testing.expectEqualSlices(BlockMap.Id, &.{2}, middle.slice());

    // A `leave` leaves the function rather than another block.
    const exit = try map.successorsOf(&insns, 2);
    try std.testing.expectEqual(0, exit.slice().len);
}

test "BlockMap starts a block at a landing pad nothing branches to" {
    const mem = std.testing.allocator;
    // Straight line: nothing branches anywhere, so without the catch table the whole
    // sequence is one block and pc 2 is in the middle of it.
    const insns = [_]LirInsn{
        .{ .pushframe = .{ .slots = 0, .preserved = &.{} } }, // 0
        .{ .ldrimm = .{ .dst = 0, .val = .{ .imm = .qnil } } }, // 1
        .{ .ldrexc = .{ .dst = 0 } }, // 2 — the pad
        .{ .leave = .{ .src = 0 } }, // 3
    };
    const catches = [_]CatchEntry{.{ .start_pc = 0, .end_pc = 2, .handler_pc = 2 }};

    var arena = std.heap.ArenaAllocator.init(mem);
    defer arena.deinit();

    const plain = try BlockMap.of(arena.allocator(), &insns, &.{});
    try std.testing.expectEqual(1, plain.count());

    // An unwind is the only way in, so the catch row is the only thing that marks it.
    const map = try BlockMap.of(arena.allocator(), &insns, &catches);
    try std.testing.expectEqual(2, map.count());
    try std.testing.expectEqual(1, map.blockAt(2));
    try std.testing.expectEqual(@as(?u32, 2), map.handlerOf(map.startOf(0)));
    // The pad is outside the range it handles, so it is not its own handler.
    try std.testing.expectEqual(@as(?u32, null), map.handlerOf(map.startOf(1)));
}

test "verify accepts resolved targets and a balanced frame" {
    const insns = [_]LirInsn{
        .{ .pushframe = .{ .slots = 2, .preserved = &.{} } },
        .{ .brif = .{ .cond = 0, .truthy = 2, .falsy = 3 } },
        .{ .jump = .{ .target = 3 } },
        .{ .popframe = .{ .slots = 2, .preserved = &.{} } },
        .{ .leave = .{ .src = 0 } },
    };
    try verify(&insns);
}

test "verify rejects a target lowering never resolved" {
    const insns = [_]LirInsn{
        .{ .jump = .{ .target = unresolved } },
        .{ .leave = .{ .src = 0 } },
    };
    try std.testing.expectError(error.BadTarget, verify(&insns));
}

test "verify rejects a teardown that disagrees with its setup" {
    const insns = [_]LirInsn{
        .{ .pushframe = .{ .slots = 3, .preserved = &.{} } },
        .{ .popframe = .{ .slots = 2, .preserved = &.{} } },
        .{ .leave = .{ .src = 0 } },
    };
    try std.testing.expectError(error.FrameSizeMismatch, verify(&insns));
}

test "compile lowers to a flat LIR with resolved targets" {
    const allocator = std.testing.allocator;

    const outer_cfg = try function_mod.compileScope(allocator, "test",
        \\ def foo x
        \\   if x
        \\     1
        \\   else
        \\     2
        \\   end
        \\ end
    );
    defer outer_cfg.deinit();
    const cfg = outer_cfg.children[0];

    const compiled = try compile(allocator, cfg);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    // `resolveSSA` runs `verify` itself, so reaching here already means every
    // target is in range. What's left to pin is that the frame is bracketed and
    // that no phi survived into the output.
    try std.testing.expect(insns.len > 0);
    // Bracketed when it has slots, and not there at all when it has none.
    const framed = insns[0] == .pushframe;

    var teardowns: usize = 0;
    var leaves: usize = 0;
    for (insns) |insn| {
        switch (insn) {
            .popframe => teardowns += 1,
            .leave, .throw => leaves += 1,
            else => {},
        }
    }
    try std.testing.expectEqual(if (framed) leaves else 0, teardowns);
    try std.testing.expect(leaves > 0);
}

test "compile sequentializes a phi swap through parcopy_spare" {
    const allocator = std.testing.allocator;

    // Swapping two loop variables is the smallest thing that makes the header's
    // phi copies a genuine permutation rather than a set of identities. The
    // assignments themselves lower to nothing — they are pure SSA renaming — so
    // every instruction in the body block below comes from deconstruction.
    const cfg = try function_mod.compileScope(allocator, "test",
        \\ a = 1
        \\ b = 2
        \\ while a > 0
        \\   t = a
        \\   a = b
        \\   b = t
        \\ end
        \\ puts b
    );
    defer cfg.deinit();

    const compiled = try compile(allocator, cfg);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    var movs: usize = 0;
    var spare_uses: usize = 0;
    for (insns) |insn| {
        switch (insn) {
            .mov => |x| {
                movs += 1;
                // A two-register cycle cannot be sequentialized without a third
                // register, and it has to be one the allocator never handed out
                // or it would clobber a live value. Pinning the exact register
                // is the point: it is what makes the constant load-bearing
                // rather than something inferred per function.
                if (x.dst == parcopy_spare or x.src == parcopy_spare) spare_uses += 1;
            },
            else => {},
        }
    }
    // Two three-mov swaps, and only they touch the spare. Both edges into the
    // header are permutations, not just the back edge: the allocator gives
    // `a`/`b` one pair of registers and the header's phis the same pair crossed
    // over, so entry has to swap on the way in too. Correct-but-poor —
    // coalescing a phi with its arguments would erase all six, and nothing does
    // that yet.
    try std.testing.expectEqual(4, spare_uses);

    // The rest: two for the `a > 0` argument parcopy, and one for getting its result
    // out of `ret_scratch`, where the call left it before restoring. `puts b`
    // contributes none — its receiver and argument already sit in the argument
    // registers, so both copies are identities. Counted to catch drift, since the
    // number is only meaningful alongside that accounting.
    try std.testing.expectEqual(9, movs);
}

test "compile splits a critical edge into a stub" {
    const allocator = std.testing.allocator;

    // The swap above, plus a `next` *after* it, so the branch's taken edge runs
    // from a two-successor block to a two-predecessor header while carrying real
    // copies. There is nowhere to put them: before the `brif` they would also run
    // on the fall-through path, and the header's other predecessor needs
    // different copies. Only a stub works.
    const cfg = try function_mod.compileScope(allocator, "test",
        \\ a = 1
        \\ b = 2
        \\ while a > 0
        \\   t = a
        \\   a = b
        \\   b = t
        \\   next if a == 5
        \\   puts a
        \\ end
        \\ puts b
    );
    defer cfg.deinit();

    const compiled = try compile(allocator, cfg);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    // Find the `brif` and follow its taken edge. It must land on copies rather
    // than directly on the header, and the block it lands in must end in a jump
    // — that is what a stub is.
    var brif_target: ?Target = null;
    for (insns) |insn| {
        if (insn == .brif) brif_target = insn.brif.truthy;
    }
    const stub = brif_target orelse return error.NoBrif;
    try std.testing.expect(insns[stub] == .mov);

    var i = stub;
    while (insns[i] == .mov) i += 1;
    try std.testing.expect(insns[i] == .jump);

    // Stubs are emitted after every real block, so control can never fall into
    // one. If this ever regresses, the block preceding the stub would run its
    // copies a second time.
    try std.testing.expect(stub > 0);
    try std.testing.expectEqual(insns.len, i + 1);
}

test "verify rejects a pop that disagrees with its pushregs" {
    const insns = [_]LirInsn{
        .{ .pushregs = .{ .mask = 0b011 } },
        .{ .call = .{ .name = "puts", .argc = 2, .saved = 0b110 } },
        .{ .leave = .{ .src = 0 } },
    };
    try std.testing.expectError(error.PopDisagreesWithPush, verify(&insns));
}

test "verify rejects a pushregs nothing pops" {
    const insns = [_]LirInsn{
        .{ .pushregs = .{ .mask = 0b011 } },
        .{ .call = .{ .name = "puts", .argc = 2 } },
        .{ .leave = .{ .src = 0 } },
    };
    try std.testing.expectError(error.PushWithoutPop, verify(&insns));
}

test "verify rejects a call popping with nothing pushed" {
    const insns = [_]LirInsn{
        .{ .call = .{ .name = "puts", .argc = 2, .saved = 0b011 } },
        .{ .leave = .{ .src = 0 } },
    };
    try std.testing.expectError(error.PopWithoutPush, verify(&insns));
}

test "verify rejects an overflow arg push nothing drops" {
    const insns = [_]LirInsn{
        .{ .pusharg = .{ .src = 3 } },
        .{ .call = .{ .name = "wide", .argc = 9 } },
        .{ .leave = .{ .src = 0 } },
    };
    try std.testing.expectError(error.PushWithoutPop, verify(&insns));
}

test "verify rejects dropping more overflow args than were pushed" {
    const insns = [_]LirInsn{
        .{ .pusharg = .{ .src = 3 } },
        .{ .call = .{ .name = "wide", .argc = 9 } },
        .{ .dropargs = .{ .count = 2 } },
        .{ .leave = .{ .src = 0 } },
    };
    try std.testing.expectError(error.DropWithoutPush, verify(&insns));
}

test "verify rejects popping survivors while overflow args are still up" {
    const insns = [_]LirInsn{
        .{ .pushregs = .{ .mask = 0b011 } },
        .{ .pusharg = .{ .src = 2 } },
        .{ .call = .{ .name = "wide", .argc = 9 } },
        // Missing `dropargs` before the survivor pop.
        .{ .popregs = .{ .mask = 0b011 } },
        .{ .leave = .{ .src = 0 } },
    };
    try std.testing.expectError(error.ArgsSpanSurvivorRun, verify(&insns));
}

test "verify rejects a call popping its survivors from under its overflow args" {
    const insns = [_]LirInsn{
        .{ .pushregs = .{ .mask = 0b011 } },
        .{ .pusharg = .{ .src = 2 } },
        .{ .pushcount = .{ .count = 1 } },
        .{ .call = .{ .name = "wide", .argc = 9, .saved = 0b011 } },
        .{ .dropargs = .{ .count = 1 } },
        .{ .leave = .{ .src = 0 } },
    };
    try std.testing.expectError(error.ArgsSpanSurvivorRun, verify(&insns));
}

/// Position of the first instruction with the given tag, for tests that need to
/// anchor on a call rather than on an absolute index.
fn indexOf(insns: []const LirInsn, tag: std.meta.Tag(LirInsn)) !usize {
    for (insns, 0..) |insn, i| {
        if (@as(std.meta.Tag(LirInsn), insn) == tag) return i;
    }
    return error.TagNotFound;
}

fn dstOfConst(insns: []const LirInsn, val: Value) !Reg {
    for (insns) |insn| {
        switch (insn) {
            .ldrimm => |x| if (x.val == .imm and x.val.imm == val) return x.dst,
            else => {},
        }
    }
    return error.ConstNotFound;
}

/// The registers the `pushregs` at `at` saves, lowest first.
fn pushedRegs(insns: []const LirInsn, at: usize, buf: []Reg) []Reg {
    return expandMask(insns[at].pushregs.mask, buf);
}

test "compile saves exactly the registers a call site would destroy" {
    const allocator = std.testing.allocator;

    // `x` is defined before the first call and read after it, so it spans the
    // call; the literal `2` is defined before the call and consumed *by* it, so
    // it does not. One fixture, both directions.
    const cfg = try function_mod.compileScope(allocator, "test",
        \\ x = 1
        \\ puts 2
        \\ puts x
    );
    defer cfg.deinit();

    const compiled = try compile(allocator, cfg);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    var buf: [total_regs]Reg = undefined;
    const save = pushedRegs(insns, try indexOf(insns, .pushregs), &buf);

    // Nailed to the exact set rather than to `contains`, because the failures
    // worth catching here are both over-approximations. Register 0 is `self`,
    // live to the last call; register 1 is `x`. The literal `2`'s register is
    // absent because ranges end exclusively, so it does not `cover` the call it
    // dies at — and the call's own result register is absent because of the
    // `start() < pos` conjunct, without which every call would save the register
    // it is about to write.
    try std.testing.expectEqualSlices(Reg, &.{ 0, 1 }, save);

    try std.testing.expectEqual(save[1], try dstOfConst(insns, try fixnum(1)));
    try std.testing.expect(std.mem.indexOfScalar(Reg, save, try dstOfConst(insns, try fixnum(2))) == null);

    // The second call saves nothing: `x` and `self` are both dead after it.
    var runs: usize = 0;
    for (insns) |insn| {
        if (insn == .pushregs) runs += 1;
    }
    try std.testing.expectEqual(1, runs);
}

/// The save mask of the first `invokebuiltin` in `code`, with the register `x = 1` landed in.
fn builtinSaves(code: []const u8) !struct { saved: u16, x: Reg } {
    const allocator = std.testing.allocator;
    const cfg = try function_mod.compileBuiltinScope(allocator, "test", code);
    defer cfg.deinit();
    const compiled = try compile(allocator, cfg);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;
    return .{
        .saved = insns[try indexOf(insns, .invokebuiltin)].invokebuiltin.saved,
        .x = try dstOfConst(insns, try fixnum(1)),
    };
}

test "compile saves only the argument window around a leaf primitive" {
    // `self` (register 0) and `x` both span the primitive. A leaf one overwrites
    // only `arg(0)` and `ret`, so `x` stays put; one that can run Ruby saves both.
    const leaf = try builtinSaves(
        \\ x = 1
        \\ Primitive.rb_class_superclass(x)
        \\ puts x
    );
    try std.testing.expect(leaf.x != 0);
    try std.testing.expectEqual(1 << 0, leaf.saved);

    const reenters = try builtinSaves(
        \\ x = 1
        \\ Primitive.rb_method_klass(x)
        \\ puts x
    );
    try std.testing.expectEqual((1 << 0) | (@as(u16, 1) << @intCast(reenters.x)), reenters.saved);
}

test "compile pops a call's survivors in the call unless overflow args sit above them" {
    const allocator = std.testing.allocator;

    const cfg = try function_mod.compileScope(allocator, "test",
        \\ x = 1
        \\ puts 2
        \\ wide(1, 2, 3, 4, 5, 6, 7, 8, 9)
        \\ puts x
    );
    defer cfg.deinit();

    const compiled = try compile(allocator, cfg);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    var fused: usize = 0;
    var explicit: usize = 0;
    for (insns, 0..) |insn, i| {
        if (insn != .pushregs) continue;
        const call = i + try indexOf(insns[i..], .call);
        const x = insns[call].call;
        if (x.argc > max_args) {
            // The pop waits for `dropargs`, then restores the same set.
            try std.testing.expectEqual(0, x.saved);
            const drop = call + try indexOf(insns[call..], .dropargs);
            try std.testing.expectEqual(insn.pushregs.mask, insns[drop + 1].popregs.mask);
            explicit += 1;
        } else {
            try std.testing.expectEqual(insn.pushregs.mask, x.saved);
            fused += 1;
        }
    }
    try std.testing.expectEqual(1, fused);
    try std.testing.expectEqual(1, explicit);
}

test "compile leaves a parameter in the register it arrived in" {
    const allocator = std.testing.allocator;

    // `a` and `b` are unused, so DCE removes their `getparam`s and the surviving one
    // is the entry block's first definition — which without a hint the allocator puts
    // in register 0, because that is the register with the widest free window at
    // entry. The incoming value is nowhere near register 0: indices count the
    // receiver, so `c` arrives in `arg(3)`.
    const outer_cfg = try function_mod.compileScope(allocator, "test",
        \\ def foo a, b, c
        \\   c
        \\ end
    );
    defer outer_cfg.deinit();
    const cfg = outer_cfg.children[0];

    const compiled = try compile(allocator, cfg);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    // Three instructions, not four: `hintCallingConvention` asked for `arg(3)`, it was
    // free, and the entry copy this used to need collapsed to an identity.
    // One instruction: a frame with no slots isn't bracketed either.
    try std.testing.expectEqualSlices(LirInsn, &.{
        .{ .leave = .{ .src = arg(3) } },
    }, insns);
}

test "entryCopies moves a parameter that did not get its argument register" {
    const allocator = std.testing.allocator;

    const outer_cfg = try function_mod.compileScope(allocator, "test",
        \\ def foo a, b, c
        \\   c
        \\ end
    );
    defer outer_cfg.deinit();
    const cfg = outer_cfg.children[0];

    // `compile`'s pipeline with `hintCallingConvention` left out, which is the only
    // reason the copy below does not appear in a real build.
    //
    // The two halves are not interchangeable: the hint is the optimization and
    // `entryCopies` is the correctness backstop, and a hint is advisory by
    // construction — `tryAllocateFreeReg` drops it the moment the register is taken.
    // At entry nothing is ever active, so today every parameter gets its hint and
    // every entry copy is an identity; that leaves this the only thing exercising the
    // half that has to keep working when that stops being true.
    var info = try cfg.analyze(allocator);
    defer info.deinit();
    var built = try cfg.buildIntervals(allocator, &info);
    defer built.deinit(allocator);
    const intervals = built.intervals;
    const spills = try regalloc.linearScan(allocator, intervals, num_regs);
    // This fixture fits comfortably in registers, so nothing spills.
    try std.testing.expectEqual(0, spills);

    // One copy, from `arg(3)` and not from `arg(0)`: a lowering that read the argument
    // registers in definition order rather than by index would move `self` here.
    const layout: Layout = .{ .intervals = intervals, .env_base = cfg.envSize(), .argc = cfg.arity.argc() };
    const copies = try entryCopies(cfg.arena.allocator(), layout, cfg.head);
    try std.testing.expectEqualSlices(Move, &.{
        .{ .src = .{ .reg = arg(3) }, .dst = .{ .reg = 0 } },
    }, copies);
}

test "compile sequentializes an argument cycle through parcopy_spare" {
    const allocator = std.testing.allocator;

    // Parameters keep the registers they arrive in, so `a` is in `arg(1)`, `b` in
    // `arg(2)` and `c` in `arg(3)`. Reversing the two arguments then crosses them:
    // the call wants `b` in `arg(1)` and `a` in `arg(2)`, a two-cycle in argument
    // position rather than on a block edge. (Passing them in order would only shift
    // each one down a register, which sequentializes into a chain and needs no spare.)
    const outer_cfg = try function_mod.compileScope(allocator, "test",
        \\ def foo a, b, c
        \\   c.bar b, a
        \\ end
    );
    defer outer_cfg.deinit();
    const cfg = outer_cfg.children[0];

    const compiled = try compile(allocator, cfg);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    const c = try indexOf(insns, .call);
    try std.testing.expectEqualSlices(LirInsn, &.{
        // Not part of the cycle — `arg(0)` is nobody's source, so it is free to go
        // first and the swap below is what is left.
        .{ .mov = .{ .dst = arg(0), .src = arg(3) } },
        .{ .mov = .{ .dst = parcopy_spare, .src = arg(1) } },
        .{ .mov = .{ .dst = arg(1), .src = arg(2) } },
        .{ .mov = .{ .dst = arg(2), .src = parcopy_spare } },
    }, insns[c - 4 .. c]);

    // This is the coupling `ret_scratch` exists to avoid: the argument parcopy
    // does use the spare, so a result move that shared it would be relying on
    // the copies being finished by the time the call returns.
    try std.testing.expect(parcopy_spare != ret_scratch);
}

test "compile handles two arguments reading one register" {
    const allocator = std.testing.allocator;

    // Two copies with the same source, which phi deconstruction never produces — a
    // block edge assigns each phi once. `b` is unused, so `c` stays in `arg(3)` and
    // is wanted in both `arg(1)` and `arg(2)`; `a` stays in `arg(1)` and is wanted
    // in `arg(0)`. Passing `c` twice rather than `a` twice is what keeps both reads
    // real: an argument passed in the slot it already occupies copies to itself, and
    // `sequentialize` drops that.
    const outer_cfg = try function_mod.compileScope(allocator, "test",
        \\ def foo a, b, c
        \\   a.bar c, c
        \\ end
    );
    defer outer_cfg.deinit();
    const cfg = outer_cfg.children[0];

    const compiled = try compile(allocator, cfg);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    const c = try indexOf(insns, .call);
    try std.testing.expectEqual(3, insns[c].call.argc);

    // No spare needed: `arg(2)` is not a source of anything, so writing it first
    // frees nothing but costs nothing, and `arg(0) <- arg(1)` then clears `arg(1)`
    // to receive the second copy of `c`. Both readers of `arg(3)` still get `c`.
    try std.testing.expectEqualSlices(LirInsn, &.{
        .{ .mov = .{ .dst = arg(2), .src = arg(3) } },
        .{ .mov = .{ .dst = arg(0), .src = arg(1) } },
        .{ .mov = .{ .dst = arg(1), .src = arg(3) } },
    }, insns[c - 3 .. c]);
}

test "compile gets a call result out of ret before restoring over it" {
    const allocator = std.testing.allocator;

    // A call with both survivors and a live result, which is what makes the
    // ordering matter: `x` spans the call, and `ret` is `arg(0)` is register 0,
    // so a survivor can be sitting in the very register the result comes back in.
    // Restoring first would overwrite the result with the saved value.
    const cfg = try function_mod.compileScope(allocator, "test",
        \\ x = 1
        \\ y = x.foo
        \\ puts x
        \\ puts y
    );
    defer cfg.deinit();

    const compiled = try compile(allocator, cfg);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    // The call pops its own survivors, so the VM has already moved the result to
    // `ret_scratch`; the move home reads it from there.
    const c = try indexOf(insns, .call);
    try std.testing.expect(insns[c].call.saved != 0);
    try std.testing.expect(insns[c + 1] == .mov);
    try std.testing.expectEqual(ret_scratch, insns[c + 1].mov.src);

    // And a register being restored really does collide with `ret`, so the
    // hazard is live in this fixture rather than hypothetical.
    try std.testing.expect(insns[c].call.saved & (1 << ret) != 0);
}

/// One dump line as the printer would write it, for a test that means to assert the
/// operands rather than the width of the column in front of them.
fn insnLine(buf: []u8, op: []const u8, operands: []const u8) ![]const u8 {
    var w = std.Io.Writer.fixed(buf);
    try mnemonic(&w, op);
    try w.print("{s}", .{operands});
    return w.buffered();
}

test "dump renders scratch registers, register sets, and branch targets" {
    const allocator = std.testing.allocator;

    // The swap fixture again, because it is the one that exercises all three
    // things at once: a sequentialized permutation (scratch register), a call
    // with survivors (register set), and a loop (a branch target that is not the
    // next instruction).
    const cfg = try function_mod.compileScope(allocator, "test",
        \\ a = 1
        \\ b = 2
        \\ while a > 0
        \\   t = a
        \\   a = b
        \\   b = t
        \\ end
        \\ puts b
    );
    defer cfg.deinit();

    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try dump(allocator, cfg, &w);
    const text = w.buffered();

    // Substrings rather than the whole dump: the allocator's choices have already
    // changed once, and a golden file would turn the next such change into a
    // failure here instead of where it belongs.

    // Built through `mnemonic` rather than spelled out with a literal run of spaces:
    // the operand column is computed from the longest tag, so a hardcoded pad would
    // fail here every time an instruction is added.
    var linebuf: [64]u8 = undefined;

    // The scratch registers print by name. Without this they come out as `r10`,
    // which reads as an ordinary allocatable register and hides the one fact the
    // reader needs — that the spare is outside the allocatable register file.
    try std.testing.expect(std.mem.indexOf(u8, text, try insnLine(&linebuf, "mov", "parcopy_spare, r1")) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, ", ret_scratch\n") != null);

    // Three survivors, pushed as a set and popped by the call.
    try std.testing.expect(std.mem.indexOf(u8, text, try insnLine(&linebuf, "pushregs", "{r0, r1, r2}")) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "pops={r0, r1, r2}") != null);

    // The `>` margin marker lands on the instruction a branch actually targets.
    // Derived from the LIR rather than hardcoded, so the assertion survives a
    // different block layout — the marker is what makes a loop header findable in
    // a flat list, so it is worth checking against the real target.
    const compiled = try compile(allocator, cfg);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;
    const target = insns[try indexOf(insns, .brif)].brif.truthy;

    var expected: [32]u8 = undefined;
    var ew = std.Io.Writer.fixed(&expected);
    try ew.print(">", .{});
    try ew.splatByteAll(' ', digits(insns.len) - digits(target) + 2);
    try ew.print("{d}   ", .{target});
    try std.testing.expect(std.mem.indexOf(u8, text, ew.buffered()) != null);
}

/// The slot each `strslot` writes and each `ldrslot` reads, in emission order, tagged
/// with which it was. Enough for the ordering questions the spill tests ask and
/// nothing more.
const SlotUse = struct { slot: Slot, kind: enum { ldrslot, strslot }, at: usize };

fn slotUses(mem: std.mem.Allocator, insns: []const LirInsn) ![]SlotUse {
    var uses: std.ArrayList(SlotUse) = .empty;
    errdefer uses.deinit(mem);
    for (insns, 0..) |insn, i| {
        switch (insn) {
            .ldrslot => |x| try uses.append(mem, .{ .slot = x.slot, .kind = .ldrslot, .at = i }),
            .strslot => |x| try uses.append(mem, .{ .slot = x.slot, .kind = .strslot, .at = i }),
            else => {},
        }
    }
    return uses.toOwnedSlice(mem);
}

test "a spilled value is stored where it is defined and reloaded where it is read" {
    const allocator = std.testing.allocator;

    // Straight-line and phi-free, which is what makes "one store per slot" a
    // meaningful assertion: with no interval splitting an SSA value is defined
    // once, so a second store to the same slot is either a def-store emitted twice
    // or two intervals handed the same slot.
    const cfg = try function_mod.compileScope(allocator, "test",
        \\ a = 1
        \\ b = 2
        \\ c = a + b
        \\ puts a
        \\ puts b
        \\ puts c
    );
    defer cfg.deinit();

    const compiled = try compileWithRegs(allocator, cfg, 2);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    const uses = try slotUses(allocator, insns);
    defer allocator.free(uses);

    // The fixture has to actually spill, or everything below passes vacuously.
    try std.testing.expect(uses.len > 0);

    var stores: usize = 0;
    for (uses) |u| {
        if (u.kind != .strslot) continue;
        stores += 1;
        for (uses) |other| {
            if (other.slot != u.slot or other.at == u.at) continue;
            // A second store to this slot.
            try std.testing.expect(other.kind == .ldrslot);
            // And every read of it comes after the write. The reverse is a value
            // read out of a slot nothing has filled yet, which reads back as
            // `qundef` and fails somewhere else entirely.
            try std.testing.expect(other.at > u.at);
        }
    }
    try std.testing.expect(stores > 0);

    // Every load is of a slot something stored: a load with no store is the same
    // bug seen from the other end, and the loop above cannot see it.
    for (uses) |u| {
        if (u.kind != .ldrslot) continue;
        var found = false;
        for (uses) |other| {
            if (other.kind == .strslot and other.slot == u.slot) found = true;
        }
        try std.testing.expect(found);
    }
}

test "a spilled call result is stored from ret_scratch once the call restores over ret" {
    const allocator = std.testing.allocator;

    // `d` is defined by a call, spans two later calls, and at two registers it
    // spills — so its call site has both a live survivor set and a result that has
    // to go to memory. `ret` is `arg(0)` is register 0, so the pops are restoring
    // over the very register the result came back in.
    const cfg = try function_mod.compileScope(allocator, "test",
        \\ a = 1
        \\ b = 2
        \\ c = a + b
        \\ d = c + a
        \\ e = d + b
        \\ puts a
        \\ puts b
        \\ puts c
        \\ puts d
        \\ e + c
    );
    defer cfg.deinit();

    const compiled = try compileWithRegs(allocator, cfg, 2);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    // A result store is a `strslot` immediately after a `call`. Anchored on the
    // pattern rather than an index, so a different allocation does not turn this
    // into a failure about instruction numbering.
    var with_pops: usize = 0;
    for (insns, 0..) |insn, i| {
        if (insn != .call or i + 1 == insns.len) continue;
        const next = insns[i + 1];
        if (next != .strslot) continue;
        // A call that restored its survivors has already moved the result out of
        // `ret`, which the pops may have overwritten.
        if (insn.call.saved != 0) {
            try std.testing.expectEqual(ret_scratch, next.strslot.src);
            with_pops += 1;
        } else {
            try std.testing.expectEqual(ret, next.strslot.src);
        }
    }
    try std.testing.expectEqual(1, with_pops);
}

test "spill slots start above the env area" {
    const allocator = std.testing.allocator;

    // A literal block, which is what gives the frame an env area at all: the
    // compiler stores every local into it around the call so the block body can
    // reach them. Two locals, so `env_size` is 2 and a spill landing on slot 0 or 1
    // would silently corrupt one of them rather than fail.
    const cfg = try function_mod.compileScope(allocator, "test",
        \\ def twice
        \\   yield
        \\   yield
        \\ end
        \\ sum = 0
        \\ acc = 5
        \\ twice { sum = sum + 1 }
        \\ sum + acc
    );
    defer cfg.deinit();

    try std.testing.expect(cfg.envSize() > 0);

    const compiled = try compileWithRegs(allocator, cfg, 2);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    const uses = try slotUses(allocator, insns);
    defer allocator.free(uses);
    try std.testing.expect(uses.len > 0);

    var top: Slot = 0;
    for (uses) |u| {
        // The bias `Layout.env_base` applies. Off by one and this is the local the
        // block reads through `ep`.
        try std.testing.expect(u.slot >= cfg.envSize());
        top = @max(top, u.slot + 1);
    }

    // The frame is exactly the env area plus the spills, with nothing over-reserved
    // and — more to the point — nothing under-reserved. `verify` already rejects a
    // slot past the frame, so this pins the other direction.
    try std.testing.expectEqual(top, insns[0].pushframe.slots);

    // The env area is still addressed the other way, through `ldrep` and an
    // offset, and those offsets are *not* biased: they index the env from its own
    // base. One layout, two addressings, and the bias belongs to exactly one.
    for (insns) |insn| {
        switch (insn) {
            .ldrlocal => |x| try std.testing.expect(x.offset < cfg.envSize()),
            .strlocal => |x| try std.testing.expect(x.offset < cfg.envSize()),
            else => {},
        }
    }
}

test "a spilled call argument is reloaded straight into its argument register" {
    const allocator = std.testing.allocator;

    const cfg = try function_mod.compileScope(allocator, "test",
        \\ def seven a, b, c, d, e, f, g
        \\   a + b + c + d + e + f + g
        \\ end
        \\ s = 1
        \\ t = 2
        \\ u = 3
        \\ v = 4
        \\ w = 5
        \\ x = 6
        \\ y = 7
        \\ seven s, t, u, v, w, x, y
    );
    defer cfg.deinit();

    const compiled = try compileWithRegs(allocator, cfg, 1);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    var call_at: ?usize = null;
    for (insns, 0..) |insn, i| {
        if (insn == .call and insn.call.argc == max_args) call_at = i;
    }
    const c = call_at orelse return error.NoWideCall;

    // Walk back over the run that stages the operands. Every one of them arrives in
    // the argument register it is wanted in, whether it came from a register (`mov`)
    // or from a slot (`ldrslot`) — no scratch in between. That is what keeps a call
    // site's operand count independent of `reload_regs.len`: this call has more spilled
    // operands (all but one of `max_args`) than there are reload registers.
    var staged: usize = 0;
    var loads: usize = 0;
    var i = c;
    while (i > 0) {
        i -= 1;
        const dst = switch (insns[i]) {
            .ldrslot => |x| blk: {
                loads += 1;
                break :blk x.dst;
            },
            .mov => |x| x.dst,
            else => break,
        };
        staged += 1;
        try std.testing.expect(dst < max_args);
    }
    try std.testing.expectEqual(max_args, staged);
    try std.testing.expectEqual(max_args - 1, loads);
}

test "Site hands out one scratch per distinct spilled operand and runs out loudly" {
    const allocator = std.testing.allocator;

    // Hand-built, because the widest instruction ZRuby emits reads three registers
    // and getting a Ruby fixture to spill all three at once is a matter of luck
    // with the allocator. The claim under test is about `Site`, so `Site` is what
    // it tests: three distinct spilled operands get three distinct scratches, a
    // repeat of one of them reuses its load, and a fourth is an error rather than
    // a silently clobbered reload.
    var intervals: [5]Interval = undefined;
    for (&intervals, 0..) |*iv, i| iv.* = Interval.empty(i);
    defer for (&intervals) |*iv| iv.deinit(allocator);

    var insns: [5]Insn = undefined;
    for (&insns, 0..) |*insn, i| {
        insn.* = .{ .node = .{}, .id = i, .data = .{ .loadnil = .{} } };
        try intervals[i].addRange(allocator, i, i + 1);
        intervals[i].setSpillSlot(i);
    }
    // One of them is in a register, so `read` is seen returning it untouched.
    intervals[4].spill_slot = null;
    intervals[4].assigned = 5;

    var out = LirAssembler.init(
        .{ .intervals = &intervals, .env_base = 10, .argc = 0 },
        .{ .slots = 15, .preserved = &.{} },
        allocator,
        &.{},
        regalloc.SaveSets.empty,
        &.{},
    );
    defer out.deinit(allocator);

    var site: Site = .{ .mem = allocator, .out = &out };

    try std.testing.expectEqual(reload_a, try site.read(&insns[0]));
    try std.testing.expectEqual(reload_b, try site.read(&insns[1]));
    try std.testing.expectEqual(reload_c, try site.read(&insns[2]));
    // `acc * acc`: one load, two reads, and no scratch burned on the second.
    try std.testing.expectEqual(reload_b, try site.read(&insns[1]));
    // Already in a register, so nothing is emitted and nothing is consumed.
    try std.testing.expectEqual(5, try site.read(&insns[4]));
    try std.testing.expectError(error.OutOfReloadRegisters, site.read(&insns[3]));

    // Three loads, each from its interval's slot biased past the env area.
    try std.testing.expectEqualSlices(LirInsn, &.{
        .{ .ldrslot = .{ .dst = reload_a, .slot = 10 } },
        .{ .ldrslot = .{ .dst = reload_b, .slot = 11 } },
        .{ .ldrslot = .{ .dst = reload_c, .slot = 12 } },
    }, out.insns.items);
}

test "a parallel copy that swaps a register with a slot goes through the spare" {
    const allocator = std.testing.allocator;

    // Two locals trading places around a back edge. At three registers one of the
    // two phis is spilled and the other is not, so the back edge's parallel copy is
    // `slot <- reg` and `reg <- slot` over the *same* slot: a swap with one end in
    // memory.
    //
    // This is the case that makes a mixed parallel copy one permutation rather than
    // two orderable halves. Store-then-load with no spare reads back what it just
    // wrote and leaves both locals holding the same value, which is a wrong answer
    // and not a crash.
    const cfg = try function_mod.compileScope(allocator, "test",
        \\ x = 1
        \\ y = 2
        \\ n = 5
        \\ while n > 0
        \\   t = x
        \\   x = y
        \\   y = t
        \\   n = n - 1
        \\ end
        \\ x * 10 + y
    );
    defer cfg.deinit();

    const compiled = try compileWithRegs(allocator, cfg, 3);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    // The swap, wherever the allocator put it: a slot whose old value is read out
    // before its new value lands, with `parcopy_spare` holding one of the two ends.
    // Which end depends on where the sequentializer chose to cut the cycle, and both
    // cuts are correct, so the test accepts either.
    var found = false;
    for (insns, 0..) |insn, i| {
        const store = switch (insn) {
            .strslot => |x| x,
            else => continue,
        };
        for (insns[0..i]) |earlier| {
            const load = switch (earlier) {
                .ldrslot => |x| x,
                else => continue,
            };
            if (load.slot != store.slot) continue;
            if (load.dst == parcopy_spare or store.src == parcopy_spare) found = true;
        }
    }
    try std.testing.expect(found);
}

/// `a = $a; if a; b = 2; else; b = 3; end; puts a; puts b` — four blocks: entry,
/// the two arms, and a join that reads `a`. The stage-3 tests below hang a
/// handler on the arms and look at what changes.
///
/// The condition is a global read rather than a literal so the type lattice cannot
/// decide it: a literal would fold the branch away and leave one block.
fn branchingScope(mem: std.mem.Allocator) !*Function {
    return function_mod.compileScope(mem, "test",
        \\ a = $a
        \\ if a
        \\   b = 2
        \\ else
        \\   b = 3
        \\ end
        \\ puts a
        \\ puts b
    );
}

test "lowering resolves each define_method to its child index" {
    const allocator = std.testing.allocator;

    // Two methods, so the second must resolve to a nonzero index: a lowering that
    // always emitted 0 would still pass on `foo` alone. The index is the child's
    // slot in `func.children`, which `encode` walks in the same order — so what is
    // stored here is exactly what the ISeq word carries.
    const cfg = try function_mod.compileScope(allocator, "test",
        \\ def foo; end
        \\ def bar; end
    );
    defer cfg.deinit();

    const compiled = try compileWithRegs(allocator, cfg, num_regs);
    defer compiled.deinit(allocator);

    var seen = [_]bool{ false, false };
    for (compiled.insns) |insn| switch (insn) {
        .defmethod => |d| {
            try std.testing.expect(d.child < seen.len);
            seen[d.child] = true;
        },
        else => {},
    };
    try std.testing.expect(seen[0] and seen[1]);
}

test "a protected block gets a catch row, and neighbours sharing a handler share the row" {
    const allocator = std.testing.allocator;

    {
        const cfg = try branchingScope(allocator);
        defer cfg.deinit();
        // The other arm stands in for a landing pad: a block this one does not
        // reach normally, so the handler edge is the only way in. Nothing in the
        // frontend builds that yet, so the edge is hung on by hand.
        cfg.blocks[1].handler = cfg.blocks[2];

        const compiled = try compileWithRegs(allocator, cfg, num_regs);
        defer compiled.deinit(allocator);

        try std.testing.expectEqual(1, compiled.catches.len);
        const row = compiled.catches[0];
        try std.testing.expect(row.start_pc < row.end_pc);
        // The row covers the arm and stops at its terminator, exclusive end.
        try std.testing.expect(compiled.insns[row.end_pc - 1] == .jump);
        try std.testing.expect(compiled.insns[row.end_pc] != .jump);
        // And the second arm, which has no handler, is outside it.
        try std.testing.expect(row.end_pc <= row.handler_pc);
    }

    {
        const cfg = try branchingScope(allocator);
        defer cfg.deinit();
        cfg.blocks[1].handler = cfg.blocks[3];
        cfg.blocks[2].handler = cfg.blocks[3];

        const compiled = try compileWithRegs(allocator, cfg, num_regs);
        defer compiled.deinit(allocator);

        // Two blocks, one row: they are adjacent in pc and go to the same pad.
        try std.testing.expectEqual(1, compiled.catches.len);
        try std.testing.expectEqual(compiled.catches[0].end_pc, compiled.catches[0].handler_pc);
    }
}

test "a value a landing pad reads is spilled even with registers to spare" {
    const allocator = std.testing.allocator;

    {
        // Same program with no handler, to show the fixture has no reason of its
        // own to touch memory.
        const cfg = try branchingScope(allocator);
        defer cfg.deinit();

        const compiled = try compileWithRegs(allocator, cfg, num_regs);
        defer compiled.deinit(allocator);

        const uses = try slotUses(allocator, compiled.insns);
        defer allocator.free(uses);
        try std.testing.expectEqual(0, uses.len);
    }

    const cfg = try branchingScope(allocator);
    defer cfg.deinit();
    cfg.blocks[1].handler = cfg.blocks[2];

    const compiled = try compileWithRegs(allocator, cfg, num_regs);
    defer compiled.deinit(allocator);

    const uses = try slotUses(allocator, compiled.insns);
    defer allocator.free(uses);

    // `a` is live into the pad, so it is in a slot: stored where it is defined and
    // reloaded in the pad, which is the only way an unwind can find it.
    const handler_pc = compiled.catches[0].handler_pc;
    var stored_before: usize = 0;
    var loaded_in_pad: usize = 0;
    for (uses) |u| {
        if (u.kind == .strslot and u.at < handler_pc) stored_before += 1;
        if (u.kind == .ldrslot and u.at >= handler_pc) loaded_in_pad += 1;
    }
    try std.testing.expect(stored_before > 0);
    try std.testing.expect(loaded_in_pad > 0);
}

/// Compile `func` and everything it contains, which is what puts the checker over
/// a block body and an inner method rather than only over `main`.
fn compileAll(mem: std.mem.Allocator, func: *Function, regs: usize, seen: *std.ArrayList(LirInsn)) !void {
    const compiled = try compileWithRegs(mem, func, regs);
    defer compiled.deinit(mem);
    try seen.appendSlice(mem, compiled.insns);
    for (func.children) |child| try compileAll(mem, child, regs, seen);
}

test "the checker covers overflow arguments, blocks and handler edges" {
    const allocator = std.testing.allocator;

    // The two paths the rest of the suite barely reaches — a call wider than the
    // argument window, and a protected region — plus a block, so the argument
    // convention gets checked through all three of its emitters.
    const cfg = try function_mod.compileScope(allocator, "test",
        \\ def wide(a, b, c, d, e, f, g, h, i)
        \\   a + i
        \\ end
        \\
        \\ def twice
        \\   yield 1
        \\   yield 2
        \\ end
        \\
        \\ begin
        \\   x = wide(1, 2, 3, 4, 5, 6, 7, 8, 9)
        \\   twice { |v| x = x + v }
        \\   x
        \\ rescue
        \\   0
        \\ end
    );
    defer cfg.deinit();

    // Register counts that force spills and reloads on top of all of the above:
    // the checker has to follow a value through a slot to say anything about it.
    for ([_]usize{ num_regs, 3, 2 }) |regs| {
        var seen: std.ArrayList(LirInsn) = .empty;
        defer seen.deinit(allocator);
        try compileAll(allocator, cfg, regs, &seen);

        // Or all of the above passes vacuously.
        var pushed = false;
        var dropped = false;
        var blocks = false;
        var reloaded = false;
        for (seen.items) |insn| {
            switch (insn) {
                .pusharg => pushed = true,
                .dropargs => dropped = true,
                .invokeblock => blocks = true,
                .ldrslot, .ldrarg => reloaded = true,
                else => {},
            }
        }
        try std.testing.expect(pushed);
        try std.testing.expect(dropped);
        try std.testing.expect(blocks);
        try std.testing.expect(reloaded);
    }

    // And the protected region really is protected, so the handler edge ran.
    const compiled = try compileWithRegs(allocator, cfg, num_regs);
    defer compiled.deinit(allocator);
    try std.testing.expect(compiled.catches.len > 0);
}

test "every lowered instruction carries the origin it was emitted for" {
    const allocator = std.testing.allocator;
    const cfg = try function_mod.compileScope(allocator, "test",
        \\ x = 1
        \\ if x > 0
        \\   x = x + 22
        \\ end
        \\ x
    );
    defer cfg.deinit();

    const compiled = try compile(allocator, cfg);
    defer compiled.deinit(allocator);

    // Parallel arrays, so a consumer can index one with the other's index.
    try std.testing.expectEqual(compiled.insns.len, compiled.origins.len);

    // Every instruction, including the ones the lowering synthesized: a frame
    // setup, an edge copy and a teardown all inherit a position from the HIR
    // instruction or block they were emitted for. An unwinder that lands on a
    // `.none` has nothing to report.
    const table = cfg.origins.?;
    for (compiled.origins, 0..) |id, i| {
        if (table.locate(id) != null) continue;
        std.debug.print("insn {d} ({s}) has no origin\n", .{ i, @tagName(compiled.insns[i]) });
        return error.MissingOrigin;
    }
}

test "a lowered call reports the position of the call it came from" {
    const allocator = std.testing.allocator;
    const cfg = try function_mod.compileScope(allocator, "test",
        \\ x = 1
        \\ x + 22
    );
    defer cfg.deinit();

    const compiled = try compile(allocator, cfg);
    defer compiled.deinit(allocator);

    const table = cfg.origins.?;
    var found = false;
    for (compiled.insns, compiled.origins) |insn, id| {
        const call = switch (insn) {
            .call => |c| c,
            else => continue,
        };
        if (!std.mem.eql(u8, call.name, "+")) continue;
        found = true;
        const loc = table.locate(id).?;
        try std.testing.expectEqual(2, loc.pos.line);
        try std.testing.expectEqualStrings("x + 22", table.snippet(id));
    }
    try std.testing.expect(found);
}

test "a spill and its reload inherit the origin of the instruction they serve" {
    const allocator = std.testing.allocator;
    // Enough live values to run out of registers, so the allocator has to spill
    // around the calls rather than keeping everything in registers.
    const cfg = try function_mod.compileScope(allocator, "test",
        \\ a = 1
        \\ b = 2
        \\ c = 3
        \\ a + b + c
    );
    defer cfg.deinit();

    const compiled = try compileWithRegs(allocator, cfg, 2);
    defer compiled.deinit(allocator);

    // A spill is not in the program the user wrote, so the only honest position
    // is the one of the instruction it was inserted for — which is either side of
    // it, since a reload is emitted before its reader and a store after its
    // writer. Matching a neighbour is the check; a non-null origin alone would
    // pass on a spill that inherited some unrelated instruction's position.
    var spills: usize = 0;
    for (compiled.insns, compiled.origins, 0..) |insn, id, i| {
        switch (insn) {
            .strslot, .ldrslot => spills += 1,
            else => continue,
        }
        var matched = false;
        var back = i;
        while (back > 0) {
            back -= 1;
            if (isSpill(compiled.insns[back])) continue;
            matched = compiled.origins[back] == id;
            break;
        }
        var fwd = i + 1;
        while (!matched and fwd < compiled.insns.len) : (fwd += 1) {
            if (isSpill(compiled.insns[fwd])) continue;
            matched = compiled.origins[fwd] == id;
            break;
        }
        try std.testing.expect(matched);
    }
    try std.testing.expect(spills > 0);
}

fn isSpill(insn: LirInsn) bool {
    return switch (insn) {
        .strslot, .ldrslot, .mov => true,
        else => false,
    };
}

/// One `op`, built the way an emitter would.
fn symOp(read_list: []const Operand, write: ?Operand) SymbolicIr {
    var op: Op = .{ .write = write };
    for (read_list) |operand| {
        op.reads[op.read_len] = operand;
        op.read_len += 1;
    }
    return .{ .op = op };
}

/// Drive the checker over a hand-built stream, the way the `verify` tests drive
/// `verify`: no allocator to be right or wrong, just the instructions and what
/// they claim about themselves. `expected` is the error the stream was built to
/// trip, or null for one that should pass.
fn expectCheck(
    insns: []const LirInsn,
    symbols: []const SymbolicIr,
    slots: Slot,
    expected: ?anyerror,
) !void {
    const allocator = std.testing.allocator;
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const a = scratch.allocator();

    // No phis, so every value is its own class.
    const values = 32;

    var ck = try Checker.init(a, insns, symbols, &.{}, .{
        .classes = try UnionFind(ir.InstructionId).init(a, values),
    }, slots, 0);
    if (expected) |e| {
        ck.blame = false;
        return std.testing.expectError(e, ck.run(a));
    }
    return ck.run(a);
}

test "the checker follows a value through a move and through a slot" {
    const insns = [_]LirInsn{
        .{ .ldrimm = .{ .dst = 1, .val = .{ .imm = .qnil } } },
        .{ .mov = .{ .dst = 3, .src = 1 } },
        .{ .strslot = .{ .slot = 0, .src = 3 } },
        // Whatever was in the registers is gone; the slot is the only copy left.
        .{ .ldrimm = .{ .dst = 1, .val = .{ .imm = .qtrue } } },
        .{ .ldrimm = .{ .dst = 3, .val = .{ .imm = .qtrue } } },
        .{ .ldrslot = .{ .dst = 2, .slot = 0 } },
        .{ .leave = .{ .src = 2 } },
    };
    const symbols = [_]SymbolicIr{
        symOp(&.{}, .{ .reg = 1, .orig = 7 }),
        .move,
        .spill,
        symOp(&.{}, .{ .reg = 1, .orig = 9 }),
        symOp(&.{}, .{ .reg = 3, .orig = 9 }),
        .reload,
        symOp(&.{.{ .reg = 2, .orig = 7 }}, null),
    };
    try expectCheck(&insns, &symbols, 1, null);
}

test "the checker rejects a read of a register holding the wrong value" {
    const insns = [_]LirInsn{
        .{ .ldrimm = .{ .dst = 1, .val = .{ .imm = .qnil } } },
        .{ .ldrimm = .{ .dst = 2, .val = .{ .imm = .qtrue } } },
        // The move the allocator should have made, from the wrong source.
        .{ .mov = .{ .dst = 3, .src = 2 } },
        .{ .leave = .{ .src = 3 } },
    };
    const symbols = [_]SymbolicIr{
        symOp(&.{}, .{ .reg = 1, .orig = 7 }),
        symOp(&.{}, .{ .reg = 2, .orig = 9 }),
        .move,
        symOp(&.{.{ .reg = 3, .orig = 7 }}, null),
    };
    try expectCheck(&insns, &symbols, 0, error.ReadWrongValue);
}

test "the checker rejects a read of a register nothing wrote" {
    const insns = [_]LirInsn{
        .{ .ldrimm = .{ .dst = 1, .val = .{ .imm = .qnil } } },
        .{ .leave = .{ .src = 3 } },
    };
    const symbols = [_]SymbolicIr{
        symOp(&.{}, .{ .reg = 1, .orig = 7 }),
        symOp(&.{.{ .reg = 3, .orig = 7 }}, null),
    };
    try expectCheck(&insns, &symbols, 0, error.ReadUnestablished);
}

test "the checker rejects a read of a register two paths disagree about" {
    const insns = [_]LirInsn{
        .{ .ldrimm = .{ .dst = 0, .val = .{ .imm = .qtrue } } },
        .{ .brif = .{ .cond = 0, .truthy = 2, .falsy = 4 } },
        .{ .ldrimm = .{ .dst = 1, .val = .{ .imm = .qnil } } },
        .{ .jump = .{ .target = 6 } },
        .{ .ldrimm = .{ .dst = 1, .val = .{ .imm = .qtrue } } },
        .{ .jump = .{ .target = 6 } },
        .{ .leave = .{ .src = 1 } },
    };
    const symbols = [_]SymbolicIr{
        symOp(&.{}, .{ .reg = 0, .orig = 1 }),
        symOp(&.{.{ .reg = 0, .orig = 1 }}, null),
        symOp(&.{}, .{ .reg = 1, .orig = 7 }),
        symOp(&.{}, null),
        symOp(&.{}, .{ .reg = 1, .orig = 9 }),
        symOp(&.{}, null),
        symOp(&.{.{ .reg = 1, .orig = 7 }}, null),
    };
    try expectCheck(&insns, &symbols, 0, error.ReadConflicted);
}

test "the checker rejects a survivor a call site forgot to save" {
    const saved = [_]LirInsn{
        .{ .ldrimm = .{ .dst = 5, .val = .{ .imm = .qnil } } },
        .{ .pushregs = .{ .mask = 1 << 5 } },
        .{ .call = .{ .name = "f", .argc = 1, .saved = 1 << 5 } },
        .{ .leave = .{ .src = 5 } },
    };
    const saved_symbols = [_]SymbolicIr{
        symOp(&.{}, .{ .reg = 5, .orig = 7 }),
        .spill,
        symOp(&.{}, .{ .reg = ret, .orig = 9 }),
        symOp(&.{.{ .reg = 5, .orig = 7 }}, null),
    };
    try expectCheck(&saved, &saved_symbols, 0, null);

    // The same call site with the run dropped: the call destroys the whole
    // register file, so `r5` no longer holds what the `leave` reads.
    const lost = [_]LirInsn{
        .{ .ldrimm = .{ .dst = 5, .val = .{ .imm = .qnil } } },
        .{ .call = .{ .name = "f", .argc = 1 } },
        .{ .leave = .{ .src = 5 } },
    };
    const lost_symbols = [_]SymbolicIr{
        symOp(&.{}, .{ .reg = 5, .orig = 7 }),
        symOp(&.{}, .{ .reg = ret, .orig = 9 }),
        symOp(&.{.{ .reg = 5, .orig = 7 }}, null),
    };
    try expectCheck(&lost, &lost_symbols, 0, error.ReadUnestablished);
}

test "the checker sees a call move its result to ret_scratch before restoring ret" {
    const insns = [_]LirInsn{
        .{ .ldrimm = .{ .dst = ret, .val = .{ .imm = .qnil } } },
        .{ .pushregs = .{ .mask = 1 << ret } },
        .{ .call = .{ .name = "f", .argc = 1, .saved = 1 << ret } },
        .{ .mov = .{ .dst = 1, .src = ret_scratch } },
        .{ .leave = .{ .src = 1 } },
    };
    const symbols = [_]SymbolicIr{
        symOp(&.{}, .{ .reg = ret, .orig = 7 }),
        .spill,
        symOp(&.{}, .{ .reg = ret, .orig = 9 }),
        .move,
        symOp(&.{.{ .reg = 1, .orig = 9 }}, null),
    };
    try expectCheck(&insns, &symbols, 0, null);

    // Reading `ret` instead gets the restored survivor, not the result.
    var wrong = insns;
    wrong[3] = .{ .mov = .{ .dst = 1, .src = ret } };
    try expectCheck(&wrong, &symbols, 0, error.ReadWrongValue);
}

test "the checker rejects a survivor run that outlives its block" {
    const insns = [_]LirInsn{
        .{ .ldrimm = .{ .dst = 5, .val = .{ .imm = .qnil } } },
        .{ .pushregs = .{ .mask = 1 << 5 } },
        .{ .jump = .{ .target = 3 } },
        .{ .leave = .{ .src = 5 } },
    };
    const symbols = [_]SymbolicIr{
        symOp(&.{}, .{ .reg = 5, .orig = 7 }),
        .spill,
        symOp(&.{}, null),
        symOp(&.{.{ .reg = 5, .orig = 7 }}, null),
    };
    try expectCheck(&insns, &symbols, 0, error.StackSpansBlocks);
}
