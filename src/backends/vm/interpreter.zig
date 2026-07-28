const std = @import("std");
const lir = @import("lir.zig");
const Value = @import("../../value.zig").Value;
const function_mod = @import("../../function.zig");
const Function = function_mod.Function;
const Globals = @import("../../globals.zig").Globals;

pub const VM = struct {};

/// One `u64` per instruction, and the pools its operands index into.
///
/// The LIR is a tagged union holding slices and pointers — fine for a compiler to
/// walk, useless as an execution format: the interpreter would chase a pointer to
/// find out what to do, and nothing about it could be cached or handed to a JIT.
/// Here every operand is a small integer, either a register or an index into one of
/// the tables below, so a word means the same thing wherever it is read from.
///
/// `strings` holds **borrowed** slices. Every name reaches the LIR through
/// `Globals.getString`, which interns into VM-owned storage, so the bytes outlive any
/// ISeq that points at them. `deinit` frees the tables and the child ISeqs and never
/// the bytes.
pub const ISeq = struct {
    name: []const u8,
    children: []const *ISeq,
    insns: []u64,
    /// `load_const` operands. One pooled opcode rather than a specialized one per
    /// Value shape: any width fits, and today's constants are all Fixnums or
    /// `nil`/`true`/`false`, so specializing is a measurement to make once something
    /// executes these.
    consts: []Value,
    /// `call`, `new_string` and `define_method` names.
    strings: []const []const u8,

    pub fn deinit(self: *ISeq, mem: std.mem.Allocator) void {
        for (self.children) |child| child.deinit(mem);
        mem.free(self.children);
        mem.free(self.insns);
        mem.free(self.consts);
        mem.free(self.strings);
        mem.destroy(self);
    }
};

/// Declared first in every layout below, so it lands in the **low 8 bits** of the
/// word. That is the whole trick: a decoder reads the opcode before it knows the
/// shape, and then knows the shape.
pub const Op = enum(u8) {
    mov,
    load,
    store,
    load_const,
    new_string,
    tst,
    define_method,
    call,
    push2,
    pop2,
    frame_setup,
    frame_teardown,
    jump,
    brif,
    leave,
};

/// Opcodes are dense from 0, so this is also the first *invalid* op byte — which is
/// what the rejection test needs and what makes `std.enums.fromInt` the right check.
const op_count = @typeInfo(Op).@"enum".field_names.len;

comptime {
    // One opcode per LIR instruction, same names in the same order. `encode`'s
    // switch already fails to compile on a new `LirInsn` member, but that failure
    // says "unhandled prong" where this one says "add an opcode".
    const ops = @typeInfo(Op).@"enum".field_names;
    const insns = @typeInfo(lir.LirInsn).@"union".field_names;
    std.debug.assert(ops.len == insns.len);
    for (ops, insns) |o, i| std.debug.assert(std.mem.eql(u8, o, i));
}

pub const Mov = packed struct(u64) { op: Op, dst: u8, src: u8, _pad: u40 = 0 };
/// Same bits as `Mov`, deliberately a different type: a push names two stack
/// operands rather than a destination and a source, and a use site that reads
/// `x.dst` off one of these has a bug the names should be able to catch.
pub const Pair = packed struct(u64) { op: Op, a: u8, b: u8, _pad: u40 = 0 };
pub const Leave = packed struct(u64) { op: Op, src: u8, _pad: u48 = 0 };
pub const Load = packed struct(u64) { op: Op, dst: u8, slot: u16, _pad: u32 = 0 };
pub const Store = packed struct(u64) { op: Op, src: u8, slot: u16, _pad: u32 = 0 };
pub const Const = packed struct(u64) { op: Op, dst: u8, k: u16, _pad: u32 = 0 };
pub const Str = packed struct(u64) { op: Op, dst: u8, str: u16, _pad: u32 = 0 };
pub const Def = packed struct(u64) { op: Op, _pad0: u8 = 0, str: u16, child: u16, _pad: u16 = 0 };
/// `cache` is reserved and encoded 0 — where a monomorphic inline cache index goes
/// once dispatch exists. Free to leave room for now, a format change to add later.
pub const Call = packed struct(u64) { op: Op, argc: u8, str: u16, cache: u16 = 0, _pad: u16 = 0 };
pub const FrameOp = packed struct(u64) { op: Op, _pad0: u8 = 0, slots: u16, _pad: u32 = 0 };
pub const Jump = packed struct(u64) { op: Op, _pad0: u8 = 0, target: u16, _pad: u32 = 0 };
pub const Brif = packed struct(u64) { op: Op, cond: u8, truthy: u16, falsy: u16, _pad: u16 = 0 };

pub const Encoded = union(Op) {
    mov: Mov,
    load: Load,
    store: Store,
    load_const: Const,
    new_string: Str,
    tst: Mov,
    define_method: Def,
    call: Call,
    push2: Pair,
    pop2: Pair,
    frame_setup: FrameOp,
    frame_teardown: FrameOp,
    jump: Jump,
    brif: Brif,
    leave: Leave,
};

/// The checked read, for the disassembler and for tests.
///
/// The op byte is validated *before* the `@bitCast`, because bitcasting an
/// out-of-range tag into a struct with an enum field is undefined behaviour rather
/// than an error you can catch. An eventual hot loop can switch on the raw byte and
/// `@bitCast` directly — it wrote these words itself and has nothing to validate.
pub fn decode(word: u64) error{InvalidOpcode}!Encoded {
    const byte: u8 = @truncate(word);
    const op = std.enums.fromInt(Op, byte) orelse return error.InvalidOpcode;
    return switch (op) {
        .mov => .{ .mov = @bitCast(word) },
        .load => .{ .load = @bitCast(word) },
        .store => .{ .store = @bitCast(word) },
        .load_const => .{ .load_const = @bitCast(word) },
        .new_string => .{ .new_string = @bitCast(word) },
        .tst => .{ .tst = @bitCast(word) },
        .define_method => .{ .define_method = @bitCast(word) },
        .call => .{ .call = @bitCast(word) },
        .push2 => .{ .push2 = @bitCast(word) },
        .pop2 => .{ .pop2 = @bitCast(word) },
        .frame_setup => .{ .frame_setup = @bitCast(word) },
        .frame_teardown => .{ .frame_teardown = @bitCast(word) },
        .jump => .{ .jump = @bitCast(word) },
        .brif => .{ .brif = @bitCast(word) },
        .leave => .{ .leave = @bitCast(word) },
    };
}

/// The pools an instruction's operands index into, plus the narrowing checks.
///
/// Every method here can fail, and each failure is a case where truncating instead
/// would produce a program that runs and is wrong: a target silently landing on
/// position 65535, a register aliasing another register. Loud beats plausible.
const Pools = struct {
    mem: std.mem.Allocator,
    consts: std.ArrayList(Value) = .empty,
    strings: std.ArrayList([]const u8) = .empty,
    /// For `define_method`, whose LIR operand is a `*Function` that has to become an
    /// index into the ISeq's children.
    children: []const *Function,

    fn deinit(self: *Pools) void {
        self.consts.deinit(self.mem);
        self.strings.deinit(self.mem);
    }

    /// Append-if-absent, linear. Dedup matters — the swap fixture loads `0` three
    /// times — and the tables are small enough that a hash map is more code and more
    /// allocation than the scan it replaces.
    fn constIndex(self: *Pools, val: Value) !u16 {
        for (self.consts.items, 0..) |k, i| {
            if (k == val) return @intCast(i);
        }
        if (self.consts.items.len == std.math.maxInt(u16)) return error.TooManyConstants;
        try self.consts.append(self.mem, val);
        return @intCast(self.consts.items.len - 1);
    }

    /// Compared by bytes rather than by pointer. Names arrive interned through
    /// `Globals.getString`, so pointer equality would nearly always do — "nearly" is
    /// the problem, and a duplicate table entry is a silent size regression that no
    /// test would catch.
    fn stringIndex(self: *Pools, str: []const u8) !u16 {
        for (self.strings.items, 0..) |s, i| {
            if (std.mem.eql(u8, s, str)) return @intCast(i);
        }
        if (self.strings.items.len == std.math.maxInt(u16)) return error.TooManyStrings;
        try self.strings.append(self.mem, str);
        return @intCast(self.strings.items.len - 1);
    }

    fn childIndex(self: *Pools, func: *Function) !u16 {
        for (self.children, 0..) |child, i| {
            if (child == func) {
                if (i >= std.math.maxInt(u16)) return error.TooManyChildren;
                return @intCast(i);
            }
        }
        return error.ChildNotFound;
    }

    /// `lir.Reg` is a `u16`, but only `0..total_regs-1` exist — the eight allocatable
    /// registers and the four scratch ones above them.
    fn reg(_: *Pools, r: lir.Reg) !u8 {
        if (r >= lir.total_regs) return error.RegisterOutOfRange;
        return @intCast(r);
    }

    /// A LIR target is already a word index, because the lowering emits one
    /// instruction per LIR instruction — that is what Part A bought by splitting the
    /// push runs in the LIR rather than here. No position map, no branch fixup pass.
    fn target(_: *Pools, t: lir.Target) !u16 {
        if (t == lir.unresolved) return error.InvalidTarget;
        if (t > std.math.maxInt(u16)) return error.TargetOutOfRange;
        return @intCast(t);
    }
};

fn encodeInsn(p: *Pools, insn: lir.LirInsn) !u64 {
    return switch (insn) {
        .mov => |x| @bitCast(Mov{ .op = .mov, .dst = try p.reg(x.dst), .src = try p.reg(x.src) }),
        .tst => |x| @bitCast(Mov{ .op = .tst, .dst = try p.reg(x.dst), .src = try p.reg(x.src) }),
        .load => |x| @bitCast(Load{ .op = .load, .dst = try p.reg(x.dst), .slot = x.slot }),
        .store => |x| @bitCast(Store{ .op = .store, .src = try p.reg(x.src), .slot = x.slot }),
        .load_const => |x| @bitCast(Const{
            .op = .load_const,
            .dst = try p.reg(x.dst),
            .k = try p.constIndex(x.val),
        }),
        .new_string => |x| @bitCast(Str{
            .op = .new_string,
            .dst = try p.reg(x.dst),
            .str = try p.stringIndex(x.val),
        }),
        .define_method => |x| @bitCast(Def{
            .op = .define_method,
            .str = try p.stringIndex(x.name),
            .child = try p.childIndex(x.func),
        }),
        .call => |x| @bitCast(Call{
            .op = .call,
            .argc = x.argc,
            .str = try p.stringIndex(x.name),
        }),
        .push2 => |x| @bitCast(Pair{ .op = .push2, .a = try p.reg(x.a), .b = try p.reg(x.b) }),
        .pop2 => |x| @bitCast(Pair{ .op = .pop2, .a = try p.reg(x.a), .b = try p.reg(x.b) }),
        // `preserved` is empty under option 4 of docs/register-model.md §2 — nothing
        // is callee-saved, so there is nothing for a prologue to preserve. Rather
        // than carry a permanently-zero register mask in the word, error if it ever
        // stops being empty. A vestigial field nobody sets is how a format grows a
        // hole; an error is how the next person finds out the convention changed.
        .frame_setup => |x| if (x.preserved.len > 0)
            error.PreservedRegistersUnsupported
        else
            @bitCast(FrameOp{ .op = .frame_setup, .slots = x.slots }),
        .frame_teardown => |x| if (x.preserved.len > 0)
            error.PreservedRegistersUnsupported
        else
            @bitCast(FrameOp{ .op = .frame_teardown, .slots = x.slots }),
        .jump => |x| @bitCast(Jump{ .op = .jump, .target = try p.target(x.target) }),
        .brif => |x| @bitCast(Brif{
            .op = .brif,
            .cond = try p.reg(x.cond),
            .truthy = try p.target(x.truthy),
            .falsy = try p.target(x.falsy),
        }),
        .leave => |x| @bitCast(Leave{ .op = .leave, .src = try p.reg(x.src) }),
    };
}

/// Lower `func` and every function nested in it, and encode the result.
pub fn encode(mem: std.mem.Allocator, func: *Function) !*ISeq {
    const iseq = try mem.create(ISeq);
    errdefer mem.destroy(iseq);

    // Children first, so a failure below has a complete list to unwind. Each is a
    // full ISeq of its own; `define_method` refers to one by index.
    var children: std.ArrayList(*ISeq) = .empty;
    errdefer {
        for (children.items) |child| child.deinit(mem);
        children.deinit(mem);
    }
    for (func.children) |child| try children.append(mem, try encode(mem, child));

    const insns = try lir.compile(mem, func);
    defer mem.free(insns);

    var pools: Pools = .{ .mem = mem, .children = func.children };
    errdefer pools.deinit();

    var words: std.ArrayList(u64) = .empty;
    errdefer words.deinit(mem);
    try words.ensureTotalCapacityPrecise(mem, insns.len);
    for (insns) |insn| words.appendAssumeCapacity(try encodeInsn(&pools, insn));

    iseq.* = .{
        .name = func.getName(),
        .children = try children.toOwnedSlice(mem),
        .insns = try words.toOwnedSlice(mem),
        .consts = try pools.consts.toOwnedSlice(mem),
        .strings = try pools.strings.toOwnedSlice(mem),
    };
    return iseq;
}

/// One encoded instruction back as a `LirInsn`, pools resolved.
///
/// This exists so `dump` can hand words to `lir.printFunction` instead of carrying a
/// second copy of the formatter. `func` supplies `define_method`'s target: the ISeq
/// stores a child *index*, and the LIR wants the `*Function`, so the two trees are
/// walked in step.
fn toLir(iseq: *const ISeq, func: *Function, word: u64) !lir.LirInsn {
    return switch (try decode(word)) {
        .mov => |x| .{ .mov = .{ .dst = x.dst, .src = x.src } },
        .load => |x| .{ .load = .{ .dst = x.dst, .slot = x.slot } },
        .store => |x| .{ .store = .{ .slot = x.slot, .src = x.src } },
        .load_const => |x| .{ .load_const = .{ .dst = x.dst, .val = try constAt(iseq, x.k) } },
        .new_string => |x| .{ .new_string = .{ .dst = x.dst, .val = try stringAt(iseq, x.str) } },
        .tst => |x| .{ .tst = .{ .dst = x.dst, .src = x.src } },
        .define_method => |x| .{ .define_method = .{
            .name = try stringAt(iseq, x.str),
            .func = if (x.child < func.children.len)
                func.children[x.child]
            else
                return error.ChildIndexOutOfRange,
        } },
        .call => |x| .{ .call = .{ .name = try stringAt(iseq, x.str), .argc = x.argc } },
        .push2 => |x| .{ .push2 = .{ .a = x.a, .b = x.b } },
        .pop2 => |x| .{ .pop2 = .{ .a = x.a, .b = x.b } },
        .frame_setup => |x| .{ .frame_setup = .{ .slots = x.slots, .preserved = &.{} } },
        .frame_teardown => |x| .{ .frame_teardown = .{ .slots = x.slots, .preserved = &.{} } },
        .jump => |x| .{ .jump = .{ .target = x.target } },
        .brif => |x| .{ .brif = .{ .cond = x.cond, .truthy = x.truthy, .falsy = x.falsy } },
        .leave => |x| .{ .leave = .{ .src = x.src } },
    };
}

fn constAt(iseq: *const ISeq, k: u16) !Value {
    if (k >= iseq.consts.len) return error.ConstIndexOutOfRange;
    return iseq.consts[k];
}

fn stringAt(iseq: *const ISeq, i: u16) ![]const u8 {
    if (i >= iseq.strings.len) return error.StringIndexOutOfRange;
    return iseq.strings[i];
}

/// Disassemble `func`'s encoded form, **byte-identical to `lir.dump`**.
///
/// Identical because it is the same formatter: the words are decoded back into
/// `LirInsn` and printed by `lir.printFunction`. That is what makes
/// `"iseq dump is byte-identical to the lir dump"` worth writing — one
/// `expectEqualStrings` covers every opcode, operand, pool index and branch target in
/// a whole function tree, and a mangled field arrives as a diff pointing at it.
///
/// The one divergence is failure. `lir.dump` prints `<error: ...>` in place of a body
/// and carries on, because a function that will not lower is a fact about the input
/// and the rest of the file is still worth seeing. An encoder error is a bug in *this*
/// file, so it propagates instead — writing it into the text is how you ship a corrupt
/// ISeq and read it back as a successful dump.
pub fn dump(mem: std.mem.Allocator, func: *Function, w: *std.Io.Writer) !void {
    const iseq = try encode(mem, func);
    defer iseq.deinit(mem);
    try dumpISeq(mem, iseq, func, w);
}

fn dumpISeq(mem: std.mem.Allocator, iseq: *const ISeq, func: *Function, w: *std.Io.Writer) !void {
    const insns = try mem.alloc(lir.LirInsn, iseq.insns.len);
    defer mem.free(insns);
    for (iseq.insns, insns) |word, *slot| slot.* = try toLir(iseq, func, word);

    try lir.printFunction(mem, iseq.name, insns, w);

    // In step: `encode` builds `children` by walking `func.children` in order, so
    // index *i* is the same function in both trees. `define_method`'s operand is that
    // same index, which is what lets `toLir` resolve it above.
    for (iseq.children, func.children) |child, child_func| {
        try dumpISeq(mem, child, child_func, w);
    }
}

const testing = std.testing;

/// Both forms of the same fixture as text, for the identity tests.
fn dumpBoth(mem: std.mem.Allocator, src: []const u8, lir_buf: []u8, iseq_buf: []u8) !struct {
    lir: []const u8,
    iseq: []const u8,
} {
    const globals = try Globals.init(mem);
    defer globals.deinit(mem);

    const cfg = try function_mod.compileScope(mem, globals, src);
    defer cfg.deinit();

    var lw = std.Io.Writer.fixed(lir_buf);
    try lir.dump(mem, cfg, &lw);

    var iw = std.Io.Writer.fixed(iseq_buf);
    try dump(mem, cfg, &iw);

    return .{ .lir = lw.buffered(), .iseq = iw.buffered() };
}

test "iseq dump is byte-identical to the lir dump" {
    const mem = testing.allocator;

    // The swap fixture: a sequentialized permutation, calls with push runs, a loop
    // whose header is a branch target, and repeated constants. One assertion over
    // every opcode, operand and target in the function — encode, decode and both
    // pools all have to be right for the strings to match, and when they do not the
    // diff names the instruction.
    var a: [8192]u8 = undefined;
    var b: [8192]u8 = undefined;
    const text = try dumpBoth(mem,
        \\ a = 1
        \\ b = 2
        \\ while a > 0
        \\   t = a
        \\   a = b
        \\   b = t
        \\ end
        \\ puts b
    , &a, &b);

    try testing.expectEqualStrings(text.lir, text.iseq);
    // Guards against both dumps being empty, which would pass the above.
    try testing.expect(std.mem.indexOf(u8, text.iseq, "push2") != null);
    try testing.expect(std.mem.indexOf(u8, text.iseq, "brif") != null);
}

test "iseq dump is byte-identical over nested functions" {
    const mem = testing.allocator;

    // `define_method`, the child ISeq tree and the string table, none of which the
    // swap fixture reaches. Two methods rather than one, because a child *index* that
    // is always 0 is indistinguishable from a hardcoded 0.
    var a: [8192]u8 = undefined;
    var b: [8192]u8 = undefined;
    const text = try dumpBoth(mem,
        \\ def foo x
        \\   x + 1
        \\ end
        \\ def bar y
        \\   y + 2
        \\ end
        \\ puts foo(bar(3))
    , &a, &b);

    try testing.expectEqualStrings(text.lir, text.iseq);
    try testing.expect(std.mem.indexOf(u8, text.iseq, "def      %foo") != null);
    try testing.expect(std.mem.indexOf(u8, text.iseq, "def      %bar") != null);
    try testing.expect(std.mem.indexOf(u8, text.iseq, "function %foo()") != null);
    try testing.expect(std.mem.indexOf(u8, text.iseq, "function %bar()") != null);
}

test "iseq dump is byte-identical over a string literal" {
    const mem = testing.allocator;

    // `new_string` is the third user of the string table and is not reachable from
    // either fixture above.
    var a: [8192]u8 = undefined;
    var b: [8192]u8 = undefined;
    const text = try dumpBoth(mem,
        \\ puts "hello"
    , &a, &b);

    try testing.expectEqualStrings(text.lir, text.iseq);
    try testing.expect(std.mem.indexOf(u8, text.iseq, "string   r1, \"hello\"") != null);
}

test "every opcode round-trips its own fields" {
    const mem = testing.allocator;

    // Against expected field values rather than against `toLir`, deliberately. A test
    // that only asserts the encoder and the decoder agree passes when both are wrong
    // the same way — dropping a field from both sides is exactly the mistake, and it
    // is invisible to a round-trip.
    //
    // What this does *not* need to check is that every opcode is handled: `encodeInsn`
    // and `decode` switch without an `else`, and the comptime check above pairs the two
    // name lists, so a new instruction on either side is a compile error. Exhaustiveness
    // covers the set of cases; only a table like this covers the body of one.
    const cases = [_]struct { insn: lir.LirInsn, want: Encoded }{
        .{
            .insn = .{ .mov = .{ .dst = 3, .src = lir.ret_scratch } },
            .want = .{ .mov = .{ .op = .mov, .dst = 3, .src = 11 } },
        },
        .{
            .insn = .{ .tst = .{ .dst = 2, .src = 7 } },
            .want = .{ .tst = .{ .op = .tst, .dst = 2, .src = 7 } },
        },
        .{
            .insn = .{ .load = .{ .dst = 1, .slot = 300 } },
            .want = .{ .load = .{ .op = .load, .dst = 1, .slot = 300 } },
        },
        .{
            .insn = .{ .store = .{ .slot = 301, .src = 4 } },
            .want = .{ .store = .{ .op = .store, .src = 4, .slot = 301 } },
        },
        .{
            .insn = .{ .load_const = .{ .dst = 5, .val = .qtrue } },
            .want = .{ .load_const = .{ .op = .load_const, .dst = 5, .k = 0 } },
        },
        .{
            .insn = .{ .new_string = .{ .dst = 6, .val = "hi" } },
            .want = .{ .new_string = .{ .op = .new_string, .dst = 6, .str = 0 } },
        },
        .{
            .insn = .{ .call = .{ .name = "puts", .argc = 2 } },
            .want = .{ .call = .{ .op = .call, .argc = 2, .str = 1, .cache = 0 } },
        },
        .{
            .insn = .{ .push2 = .{ .a = 0, .b = 1 } },
            .want = .{ .push2 = .{ .op = .push2, .a = 0, .b = 1 } },
        },
        .{
            .insn = .{ .pop2 = .{ .a = 1, .b = 0 } },
            .want = .{ .pop2 = .{ .op = .pop2, .a = 1, .b = 0 } },
        },
        .{
            .insn = .{ .frame_setup = .{ .slots = 9, .preserved = &.{} } },
            .want = .{ .frame_setup = .{ .op = .frame_setup, .slots = 9 } },
        },
        .{
            .insn = .{ .frame_teardown = .{ .slots = 9, .preserved = &.{} } },
            .want = .{ .frame_teardown = .{ .op = .frame_teardown, .slots = 9 } },
        },
        .{
            .insn = .{ .jump = .{ .target = 40000 } },
            .want = .{ .jump = .{ .op = .jump, .target = 40000 } },
        },
        .{
            // Distinct targets and a distinct condition register, so a field copied
            // from the wrong one shows up.
            .insn = .{ .brif = .{ .cond = 3, .truthy = 11, .falsy = 22 } },
            .want = .{ .brif = .{ .op = .brif, .cond = 3, .truthy = 11, .falsy = 22 } },
        },
        .{
            .insn = .{ .leave = .{ .src = 5 } },
            .want = .{ .leave = .{ .op = .leave, .src = 5 } },
        },
    };

    var pools: Pools = .{ .mem = mem, .children = &.{} };
    defer pools.deinit();

    for (cases) |c| {
        const word = try encodeInsn(&pools, c.insn);
        try testing.expectEqual(c.want, try decode(word));

        // The one claim the layouts make about *bits* rather than fields: the opcode
        // is in the low 8. Everything downstream reads it before it knows the shape,
        // so a layout that put `op` anywhere else would decode every word as
        // whatever its first operand happens to be.
        try testing.expectEqual(
            @as(u64, @intFromEnum(@as(Op, c.want))),
            word & 0xff,
        );
    }
}

test "the widest layout occupies the bits it claims to" {
    const mem = testing.allocator;

    var pools: Pools = .{ .mem = mem, .children = &.{} };
    defer pools.deinit();

    // Against a literal word, which is the only thing that pins the *layout*. Every
    // other test in this file goes through `Brif` in both directions, so reordering
    // its fields would round-trip and print identically — symmetric wrongness that
    // only raw bits can see. `brif` because it is the widest: three operands and a
    // pad, so a field at the wrong offset moves a value somewhere visible here.
    //
    //   falsy 22 ─┐    truthy 11 ─┐   cond 3 ─┐  ┌─ op .brif = 13
    const want: u64 = 0x0000_0016_000b_030d;
    const word = try encodeInsn(&pools, .{
        .brif = .{ .cond = 3, .truthy = 11, .falsy = 22 },
    });
    try testing.expectEqual(want, word);
    try testing.expectEqual(@as(u64, 13), @intFromEnum(Op.brif));
}

test "define_method encodes a child index and a pooled name" {
    const mem = testing.allocator;

    const globals = try Globals.init(mem);
    defer globals.deinit(mem);

    const cfg = try function_mod.compileScope(mem, globals,
        \\ def foo; end
        \\ def bar; end
    );
    defer cfg.deinit();

    var pools: Pools = .{ .mem = mem, .children = cfg.children };
    defer pools.deinit();

    // The second child, so a hardcoded 0 fails.
    const word = try encodeInsn(&pools, .{
        .define_method = .{ .name = "bar", .func = cfg.children[1] },
    });
    const def = (try decode(word)).define_method;
    try testing.expectEqual(@as(u16, 1), def.child);
    try testing.expectEqualStrings("bar", pools.strings.items[def.str]);

    // A function that is not a child of this one cannot be named by an index into a
    // list it is absent from, and silently encoding 0 would call the wrong method.
    try testing.expectError(error.ChildNotFound, encodeInsn(&pools, .{
        .define_method = .{ .name = "nope", .func = cfg },
    }));
}

test "the pools dedup" {
    const mem = testing.allocator;

    const globals = try Globals.init(mem);
    defer globals.deinit(mem);

    // Three `puts` calls and three `0` constants — one string entry and one const
    // entry each if the append-if-absent scan works, three if it does not.
    const cfg = try function_mod.compileScope(mem, globals,
        \\ puts 0
        \\ puts 0
        \\ puts 0
    );
    defer cfg.deinit();

    const iseq = try encode(mem, cfg);
    defer iseq.deinit(mem);

    // More instructions than pool entries, which is the property being tested — the
    // tables are not just short, they are short *because* of the dedup.
    try testing.expect(iseq.insns.len > 6);
    try testing.expectEqual(@as(usize, 1), iseq.strings.len);
    try testing.expectEqualStrings("puts", iseq.strings[0]);

    var zeros: usize = 0;
    for (iseq.insns) |word| {
        if ((try decode(word)) == .load_const) zeros += 1;
    }
    try testing.expectEqual(@as(usize, 3), zeros);
    try testing.expectEqual(@as(usize, 1), iseq.consts.len);
    try testing.expectEqual(Value.fromInt(0), iseq.consts[0]);
}

test "the encoder rejects what it cannot narrow" {
    const mem = testing.allocator;

    // Hand-built, because `lir.compile` cannot produce any of these — which is
    // exactly why they are worth a test. Each one truncated instead of rejected is a
    // program that runs and is wrong.
    const cases = [_]struct { insn: lir.LirInsn, want: anyerror }{
        // An unresolved label. Truncating `maxInt(u32)` to `u16` yields 65535, a
        // plausible-looking position, which `lir.verify` would then have accepted for
        // any function that long.
        .{ .insn = .{ .jump = .{ .target = lir.unresolved } }, .want = error.InvalidTarget },
        .{ .insn = .{ .jump = .{ .target = 70000 } }, .want = error.TargetOutOfRange },
        .{ .insn = .{ .brif = .{ .cond = 0, .truthy = 1, .falsy = 70000 } }, .want = error.TargetOutOfRange },
        // One past the top scratch register. `total_regs` is the bound rather than
        // `maxInt(u8)`: a register the file does not have is already a bug, and
        // catching it here is cheaper than at 256.
        .{ .insn = .{ .mov = .{ .dst = lir.total_regs, .src = 0 } }, .want = error.RegisterOutOfRange },
        .{ .insn = .{ .leave = .{ .src = 500 } }, .want = error.RegisterOutOfRange },
        .{
            .insn = .{ .frame_setup = .{ .slots = 0, .preserved = &.{3} } },
            .want = error.PreservedRegistersUnsupported,
        },
        .{
            .insn = .{ .frame_teardown = .{ .slots = 0, .preserved = &.{3} } },
            .want = error.PreservedRegistersUnsupported,
        },
    };

    var pools: Pools = .{ .mem = mem, .children = &.{} };
    defer pools.deinit();

    for (cases) |c| try testing.expectError(c.want, encodeInsn(&pools, c.insn));
}

test "decode rejects a word that is not an instruction" {
    // Not a defensive nicety: `@bitCast`ing an out-of-range tag into `Encoded` is
    // undefined behaviour, so the check has to happen before the cast and this is
    // what pins that it does.
    try testing.expectError(error.InvalidOpcode, decode(0xffff_ffff_ffff_ffff));
    try testing.expectError(error.InvalidOpcode, decode(op_count));
    // And the last valid opcode is valid, so the boundary above is the right one.
    try testing.expectEqual(Op.leave, @as(Op, try decode(op_count - 1)));
}

test "one word per instruction, so a lir target is already a word index" {
    const mem = testing.allocator;

    const globals = try Globals.init(mem);
    defer globals.deinit(mem);

    // The property Part A bought and Part B depends on. If it ever stops holding, the
    // encoder needs a position map and a branch-fixup pass, and every `brif` target
    // silently points at the wrong instruction until then.
    const cfg = try function_mod.compileScope(mem, globals,
        \\ a = 1
        \\ while a > 0
        \\   a = a - 1
        \\ end
    );
    defer cfg.deinit();

    const insns = try lir.compile(mem, cfg);
    defer mem.free(insns);

    const iseq = try encode(mem, cfg);
    defer iseq.deinit(mem);

    try testing.expectEqual(insns.len, iseq.insns.len);

    // And each word's target agrees with the LIR instruction at the same index.
    for (insns, iseq.insns) |insn, word| {
        switch (insn) {
            .brif => |x| {
                const b = (try decode(word)).brif;
                try testing.expectEqual(x.truthy, @as(lir.Target, b.truthy));
                try testing.expectEqual(x.falsy, @as(lir.Target, b.falsy));
            },
            .jump => |x| {
                const j = (try decode(word)).jump;
                try testing.expectEqual(x.target, @as(lir.Target, j.target));
            },
            else => {},
        }
    }
}
