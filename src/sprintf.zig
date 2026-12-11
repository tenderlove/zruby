//! `Kernel#sprintf` / `Kernel#format`

const std = @import("std");
const Value = @import("value.zig").Value;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const RString = @import("string.zig").RString;
const RMethod = @import("method.zig").RMethod;
const bignum = @import("bignum.zig");
const RBignum = bignum.RBignum;

const Flags = struct {
    minus: bool = false, // `-` left-justify
    zero: bool = false, // `0` pad with zeros
    plus: bool = false, // `+` always show a sign
    space: bool = false, // ` ` leading space on non-negative
    hash: bool = false, // `#` alternate form (0x / 0 / 0b prefix)
};

const Out = std.ArrayList(u8);

pub fn initialize(rt: *Runtime) !void {
    const scope = rt.newScope();
    defer scope.release();
    try rt.definePrivateFrozenMethod(rt.mKernel, "sprintf", kernelSprintf);
    const id_sprintf = try rt.intern("sprintf");
    const id_format = try rt.intern("format");
    try rt.aliasMethod(rt.mKernel, id_format, id_sprintf);
    const sclass = scope.holdRef(try rt.singletonClassOf(rt.mKernel));
    const entry = rt.findInstanceMethod(rt.mKernel, id_sprintf).?;
    try rt.defineEntry(sclass.get(), id_sprintf, .{ .existing = .{ .def = entry.cast(RMethod).def, .lock = .frozen } }, .public);
    try rt.aliasMethod(sclass.get(), id_format, id_sprintf);
}

fn kernelSprintf(rt: *Runtime, _: Value, args: []const Value) Error!Value {
    if (args.len == 0) return rt.raiseWith(rt.eArgumentError, "no format string given");
    if (!args[0].isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(args[0])});
    }
    return format(rt, args[0].cast(RString).slice(), args[1..]);
}

/// Format `fmt` against `args`, returning a new `String`.
pub fn format(rt: *Runtime, fmt: []const u8, args: []const Value) Error!Value {
    var out: Out = .empty;
    defer out.deinit(rt.mem);

    var argi: usize = 0;
    var i: usize = 0;
    while (i < fmt.len) {
        if (fmt[i] != '%') {
            try out.append(rt.mem, fmt[i]);
            i += 1;
            continue;
        }
        i += 1; // consume '%'

        const flags = parseFlags(fmt, &i);
        const width = parseNumber(fmt, &i);
        const prec: ?usize = if (i < fmt.len and fmt[i] == '.') blk: {
            i += 1;
            break :blk parseNumber(fmt, &i) orelse 0;
        } else null;

        if (i >= fmt.len) return rt.raiseWith(rt.eArgumentError, "incomplete format specifier");
        const conv = fmt[i];
        i += 1;

        switch (conv) {
            '%' => try out.append(rt.mem, '%'),
            'd', 'i', 'u' => try appendInt(rt, &out, try nextInteger(rt, args, &argi), 10, .lower, flags, width, prec),
            'x' => try appendInt(rt, &out, try nextInteger(rt, args, &argi), 16, .lower, flags, width, prec),
            'X' => try appendInt(rt, &out, try nextInteger(rt, args, &argi), 16, .upper, flags, width, prec),
            'o' => try appendInt(rt, &out, try nextInteger(rt, args, &argi), 8, .lower, flags, width, prec),
            'b', 'B' => try appendInt(rt, &out, try nextInteger(rt, args, &argi), 2, .lower, flags, width, prec),
            's' => try appendStr(rt, &out, try nextArg(rt, args, &argi), flags, width, prec),
            'p' => {
                const arg = try nextArg(rt, args, &argi);
                const inspected = try rt.callRuby(arg, "inspect", &.{});
                try appendStr(rt, &out, inspected, flags, width, prec);
            },
            'c' => try appendChar(rt, &out, try nextArg(rt, args, &argi)),
            'f', 'e', 'E', 'g', 'G' => try appendFloat(rt, &out, try nextArg(rt, args, &argi), conv, flags, width, prec),
            else => return rt.raisef(rt.eArgumentError, "malformed format string - %%{c}", .{conv}),
        }
    }
    return rt.newString(out.items);
}

// ---- directive parsing ----

fn parseFlags(fmt: []const u8, i: *usize) Flags {
    var f: Flags = .{};
    while (i.* < fmt.len) : (i.* += 1) {
        switch (fmt[i.*]) {
            '-' => f.minus = true,
            '0' => f.zero = true,
            '+' => f.plus = true,
            ' ' => f.space = true,
            '#' => f.hash = true,
            else => break,
        }
    }
    return f;
}

fn parseNumber(fmt: []const u8, i: *usize) ?usize {
    var n: usize = 0;
    var any = false;
    while (i.* < fmt.len and fmt[i.*] >= '0' and fmt[i.*] <= '9') : (i.* += 1) {
        n = n * 10 + (fmt[i.*] - '0');
        any = true;
    }
    return if (any) n else null;
}

// ---- argument access ----

fn nextArg(rt: *Runtime, args: []const Value, argi: *usize) Error!Value {
    if (argi.* >= args.len) return rt.raiseWith(rt.eArgumentError, "too few arguments");
    defer argi.* += 1;
    return args[argi.*];
}

fn nextInteger(rt: *Runtime, args: []const Value, argi: *usize) Error!Value {
    const v = try nextArg(rt, args, argi);
    if (v.isInteger()) return v;
    if (v.isFloat()) return bignum.fromF64(rt, v.floatValue());
    return rt.raisef(rt.eTypeError, "can't convert {s} into Integer", .{rt.nameOfClassOf(v)});
}

// ---- conversions ----

fn appendInt(
    rt: *Runtime,
    out: *Out,
    value: Value,
    base: u8,
    case: std.fmt.Case,
    flags: Flags,
    width: ?usize,
    prec: ?usize,
) Error!void {
    var digbuf: [66]u8 = undefined;
    var bigbuf: Out = .empty;
    defer bigbuf.deinit(rt.mem);

    // Sign and magnitude, whichever kind of Integer this is.
    const neg, const digits = if (value.isBignum()) blk: {
        try bignum.appendMagnitude(rt.mem, &bigbuf, value, base, case);
        break :blk .{ value.cast(RBignum).isNegative(), bigbuf.items };
    } else blk: {
        const n = value.toInt();
        const mag: u64 = @abs(n);
        break :blk .{ n < 0, digbuf[0..std.fmt.printInt(&digbuf, mag, base, case, .{})] };
    };
    const is_zero = digits.len == 1 and digits[0] == '0';
    if (neg and base != 10 and !flags.plus and !flags.space) {
        return appendComplement(rt, out, digits, base, case, flags, width, prec);
    }

    const sign: []const u8 = if (neg) "-" else if (flags.plus) "+" else if (flags.space) " " else "";
    const prefix: []const u8 = if (flags.hash and !is_zero) switch (base) {
        16 => if (case == .upper) "0X" else "0x",
        8 => "0",
        2 => if (case == .upper) "0B" else "0b",
        else => "",
    } else "";

    // Precision on an integer is the minimum digit count (zero-extended).
    const prec_zeros = if (prec) |p| (if (digits.len < p) p - digits.len else 0) else 0;
    const body_len = sign.len + prefix.len + prec_zeros + digits.len;
    const pad = if (width) |w| (if (w > body_len) w - body_len else 0) else 0;

    // The `0` flag is ignored when left-justifying or when a precision is given.
    const zero_pad = flags.zero and !flags.minus and prec == null;

    if (flags.minus) {
        try out.appendSlice(rt.mem, sign);
        try out.appendSlice(rt.mem, prefix);
        try out.appendNTimes(rt.mem, '0', prec_zeros);
        try out.appendSlice(rt.mem, digits);
        try out.appendNTimes(rt.mem, ' ', pad);
    } else if (zero_pad) {
        try out.appendSlice(rt.mem, sign);
        try out.appendSlice(rt.mem, prefix);
        try out.appendNTimes(rt.mem, '0', pad + prec_zeros);
        try out.appendSlice(rt.mem, digits);
    } else {
        try out.appendNTimes(rt.mem, ' ', pad);
        try out.appendSlice(rt.mem, sign);
        try out.appendSlice(rt.mem, prefix);
        try out.appendNTimes(rt.mem, '0', prec_zeros);
        try out.appendSlice(rt.mem, digits);
    }
}

/// `%f`, `%e`/`%E` and `%g`/`%G`, handed to libc's `snprintf` with the directive
/// rebuilt from what the parser read.
///
/// Not `std.fmt.float`, which is Ryu: it renders from the *shortest* decimal that
/// round-trips, so it cannot expand a value past those digits (`%.20f` of `0.1` is
/// `0.10000000000000000555`, not zeros) and it breaks ties away from zero where C
/// and Ruby go to even (`%.2f` of `0.125` is `0.12`). Both need the exact binary
/// value in arbitrary-precision decimal — a dtoa, which is the one piece of the C
/// stack worth borrowing rather than rewriting. The integer and string directives
/// above stay in Zig, where nothing is lost.
/// A negative `%x`, `%o` or `%b` without a sign, given its magnitude's digits:
/// `..` and its two's complement, the shortest digits that start with the top
/// digit (`..f01` for -255), as CRuby prints it. Width and precision count the
/// dots, and padding repeats the top digit.
fn appendComplement(rt: *Runtime, out: *Out, mag: []const u8, base: u8, case: std.fmt.Case, flags: Flags, width: ?usize, prec: ?usize) Error!void {
    // k digits hold base^k - mag with the top digit leading once base^(k-1) >= mag.
    const power = mag[0] == '1' and std.mem.allEqual(u8, mag[1..], '0');
    const k = if (power) mag.len else mag.len + 1;
    const digits = try rt.mem.alloc(u8, k);
    defer rt.mem.free(digits);
    // base^k - mag is (base^k - 1 - mag) + 1: complement every digit, then add one.
    for (digits, 0..) |*d, i| {
        const m = if (i < k - mag.len) 0 else std.fmt.charToDigit(mag[i - (k - mag.len)], base) catch unreachable;
        d.* = base - 1 - m;
    }
    var i = k;
    while (i > 0) {
        i -= 1;
        if (digits[i] < base - 1) {
            digits[i] += 1;
            break;
        }
        digits[i] = 0;
    }
    for (digits) |*d| d.* = std.fmt.digitToChar(d.*, case);
    const top = std.fmt.digitToChar(base - 1, case);

    const prefix: []const u8 = if (flags.hash) switch (base) {
        16 => if (case == .upper) "0X" else "0x",
        2 => if (case == .upper) "0B" else "0b",
        else => "",
    } else "";
    const fill = if (prec) |p|
        (p -| 2) -| k
    else if (flags.zero and !flags.minus)
        ((width orelse 0) -| (prefix.len + 2)) -| k
    else
        0;
    const spaces = (width orelse 0) -| (prefix.len + 2 + fill + k);

    if (!flags.minus) try out.appendNTimes(rt.mem, ' ', spaces);
    try out.appendSlice(rt.mem, prefix);
    try out.appendSlice(rt.mem, "..");
    try out.appendNTimes(rt.mem, top, fill);
    try out.appendSlice(rt.mem, digits);
    if (flags.minus) try out.appendNTimes(rt.mem, ' ', spaces);
}

fn appendFloat(
    rt: *Runtime,
    out: *Out,
    v: Value,
    conv: u8,
    flags: Flags,
    width: ?usize,
    prec: ?usize,
) Error!void {
    const d = try floatArg(rt, v);

    var spec: [40]u8 = undefined;
    const fmt = buildSpec(&spec, conv, flags, width, prec);

    // `snprintf` answers the length it wanted, so the first call sizes and the
    // second writes. The stack buffer covers every ordinary directive; only a wide
    // `%NNNf` or a large precision reaches the allocation.
    var stackbuf: [256]u8 = undefined;
    const want = snprintf(&stackbuf, stackbuf.len, fmt, d);
    if (want < 0) return rt.raiseWith(rt.eArgumentError, "malformed format string");

    const len: usize = @intCast(want);
    if (len < stackbuf.len) return out.appendSlice(rt.mem, stackbuf[0..len]);

    const heap = try rt.mem.alloc(u8, len + 1);
    defer rt.mem.free(heap);
    _ = snprintf(heap.ptr, heap.len, fmt, d);
    try out.appendSlice(rt.mem, heap[0..len]);
}

extern "c" fn snprintf(noalias buf: ?[*]u8, size: usize, noalias fmt: [*:0]const u8, ...) c_int;

/// Rebuild the directive as C spells it, from the pieces the parser read. Every
/// flag, the width and the precision mean the same thing to `snprintf`, so this is
/// a transcription and not a translation.
fn buildSpec(buf: []u8, conv: u8, flags: Flags, width: ?usize, prec: ?usize) [*:0]const u8 {
    var n: usize = 0;
    buf[n] = '%';
    n += 1;
    for ([_]struct { on: bool, ch: u8 }{
        .{ .on = flags.minus, .ch = '-' },
        .{ .on = flags.plus, .ch = '+' },
        .{ .on = flags.space, .ch = ' ' },
        .{ .on = flags.zero, .ch = '0' },
        .{ .on = flags.hash, .ch = '#' },
    }) |f| {
        if (f.on) {
            buf[n] = f.ch;
            n += 1;
        }
    }
    if (width) |w| n += std.fmt.printInt(buf[n..], w, 10, .lower, .{});
    if (prec) |p| {
        buf[n] = '.';
        n += 1;
        n += std.fmt.printInt(buf[n..], p, 10, .lower, .{});
    }
    buf[n] = conv;
    buf[n + 1] = 0;
    return @ptrCast(buf.ptr);
}

/// A `%f` argument as a double. CRuby converts through `Float()`, which takes any
/// numeric; only the two immediate kinds reach here so far.
fn floatArg(rt: *Runtime, v: Value) Error!f64 {
    if (v.isFloat()) return v.floatValue();
    if (v.isFixnum()) return @floatFromInt(v.toInt());
    return rt.raisef(rt.eTypeError, "can't convert {s} into Float", .{rt.nameOfClassOf(v)});
}

fn appendStr(rt: *Runtime, out: *Out, v: Value, flags: Flags, width: ?usize, prec: ?usize) Error!void {
    var scratch: [32]u8 = undefined;
    var full = try stringBytes(rt, v, &scratch);
    if (prec) |p| {
        if (full.len > p) full = full[0..p]; // precision truncates a %s
    }
    const pad = if (width) |w| (if (w > full.len) w - full.len else 0) else 0;
    if (flags.minus) {
        try out.appendSlice(rt.mem, full);
        try out.appendNTimes(rt.mem, ' ', pad);
    } else {
        try out.appendNTimes(rt.mem, ' ', pad);
        try out.appendSlice(rt.mem, full);
    }
}

/// The `%s` text of a value. Strings and symbols are taken directly; the simple
/// immediates get their obvious form. Anything else would need a `to_s` dispatch,
/// which is not wired through here yet.
fn stringBytes(rt: *Runtime, v: Value, scratch: []u8) Error![]const u8 {
    if (v.isString()) return v.cast(RString).slice();
    if (v.isSymbol()) return rt.shared.symbols.nameOf(v.toSymbolId());
    if (v.isFixnum()) return std.fmt.bufPrint(scratch, "{d}", .{v.toInt()}) catch unreachable;
    if (v.isFloat()) return std.fmt.bufPrint(scratch, "{d}", .{v.floatValue()}) catch unreachable;
    return switch (v) {
        .qnil => "",
        .qtrue => "true",
        .qfalse => "false",
        else => error.NotImplemented,
    };
}

fn appendChar(rt: *Runtime, out: *Out, v: Value) Error!void {
    if (v.isString()) {
        const s = v.cast(RString).slice();
        return out.appendSlice(rt.mem, s[0..@min(s.len, 1)]);
    }
    if (v.isFixnum()) {
        const cp: u21 = std.math.cast(u21, v.toInt()) orelse return rt.raiseWith(rt.eArgumentError, "invalid character");
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch return rt.raiseWith(rt.eArgumentError, "invalid character");
        return out.appendSlice(rt.mem, buf[0..n]);
    }
    return rt.raisef(rt.eTypeError, "can't convert {s} into Integer", .{rt.nameOfClassOf(v)});
}

// ---- tests ----

const testing = std.testing;
const Process = @import("process.zig").Process;

/// Evaluate `code` and assert it produced `expected` as a String.
fn expectFmt(vm: *Process, mem: std.mem.Allocator, expected: []const u8, code: []const u8) !void {
    const v = try vm.evalString(mem, code);
    try testing.expectEqualStrings(expected, v.cast(RString).slice());
}

test "sprintf: integer, hex, flags, width, precision" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try expectFmt(vm, mem, "ff", "sprintf('%x', 255)");
    try expectFmt(vm, mem, "FF", "sprintf('%X', 255)");
    try expectFmt(vm, mem, "0xff", "sprintf('%#x', 255)");
    try expectFmt(vm, mem, "000000ff", "sprintf('%08x', 255)");
    try expectFmt(vm, mem, "0b1010", "sprintf('%#b', 10)");
    try expectFmt(vm, mem, "100", "sprintf('%o', 64)");

    try expectFmt(vm, mem, "   42", "sprintf('%5d', 42)");
    try expectFmt(vm, mem, "42   |", "sprintf('%-5d|', 42)");
    try expectFmt(vm, mem, "+42", "sprintf('%+d', 42)");
    try expectFmt(vm, mem, " 42", "sprintf('% d', 42)");
    // The `0` flag yields to a precision, which sets the minimum digit count.
    try expectFmt(vm, mem, "  007", "sprintf('%05.3d', 7)");
    try expectFmt(vm, mem, "-7", "sprintf('%d', -7)");
}

test "sprintf: a negative %x, %o or %b is two's complement unless a sign is asked for" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Every expectation here was taken from CRuby.
    try expectFmt(vm, mem,
        \\["..f01", "-ff", "-ff", "0x..f01", "     ..f", "..ffffff", "..ffff", "..f     |", "..70", "..1011", "0b..1011", "..fc00000000000000000", "..F01", "..f", "..f00", "..7", "..1", "..10", "..70", "..f01", "     ..f", "0x..ffff01", "..f0", "..f1", "..fef", "..76000000000000000000000", "..f0000000000000000"]
    ,
        \\[[-255, "%x"], [-255, "%+x"], [-255, "% x"], [-255, "%#x"], [-1, "%8x"], [-1, "%08x"], [-1, "%.6x"], [-1, "%-8x|"], [-8, "%o"], [-5, "%b"],
        \\ [-5, "%#b"], [-2**70, "%x"], [-255, "%X"], [-1, "%x"], [-256, "%x"], [-1, "%o"], [-1, "%b"], [-2, "%b"], [-8, "%#o"], [-255, "%.3x"],
        \\ [-1, "%08.3x"], [-255, "%#010x"], [-16, "%x"], [-15, "%x"], [-17, "%x"], [-2**64, "%o"], [-2**64, "%x"]].map { |n, f| format(f, n) }.inspect
    );
}

test "sprintf: strings, literals, and multiple arguments" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try expectFmt(vm, mem, "hi!", "sprintf('%s!', 'hi')");
    try expectFmt(vm, mem, "50%", "sprintf('%d%%', 50)");
    try expectFmt(vm, mem, "hex=ff dec=255", "sprintf('hex=%x dec=%d', 255, 255)");
    // `String#%` is the same machinery, reached the other way.
    try expectFmt(vm, mem, "ff", "'%x' % 255");
    // A missing argument is an ArgumentError.
    _ = try vm.expectRaises(mem, vm.eArgumentError(), "sprintf('%d %d', 1)");
}

test "sprintf: float conversions" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Every expectation here was taken from CRuby.
    try expectFmt(vm, mem, "3.141590", "sprintf('%f', 3.14159)");
    try expectFmt(vm, mem, "3.14", "sprintf('%.2f', 3.14159)");
    try expectFmt(vm, mem, "     3.142", "sprintf('%10.3f', 3.14159)");
    try expectFmt(vm, mem, "3.142     ", "sprintf('%-10.3f', 3.14159)");
    try expectFmt(vm, mem, "000003.142", "sprintf('%010.3f', 3.14159)");
    try expectFmt(vm, mem, "+3.10", "sprintf('%+.2f', 3.1)");
    try expectFmt(vm, mem, " 3.10", "sprintf('% .2f', 3.1)");
    try expectFmt(vm, mem, "-0003.10", "sprintf('%08.2f', -3.1)");
    try expectFmt(vm, mem, "100.0", "sprintf('%.1f', 99.99)");

    // An Integer argument is taken as a double.
    try expectFmt(vm, mem, "42.000000", "sprintf('%f', 42)");

    // Scientific, with the signed two-digit exponent C and Ruby print.
    try expectFmt(vm, mem, "1.234568e+03", "sprintf('%e', 1234.5678)");
    try expectFmt(vm, mem, "1.23e+03", "sprintf('%.2e', 1234.5678)");
    try expectFmt(vm, mem, "1.230000E-04", "sprintf('%E', 0.000123)");
    try expectFmt(vm, mem, "0.000000e+00", "sprintf('%e', 0.0)");

    // `%g` picks the notation and drops trailing zeros unless `#` keeps them.
    try expectFmt(vm, mem, "1234.57", "sprintf('%g', 1234.5678)");
    try expectFmt(vm, mem, "0.000123", "sprintf('%g', 0.000123)");
    try expectFmt(vm, mem, "1.23457e+08", "sprintf('%g', 123456789.0)");
    try expectFmt(vm, mem, "1.23e+03", "sprintf('%.3g', 1234.5678)");
    try expectFmt(vm, mem, "1.50000", "sprintf('%#g', 1.5)");
    try expectFmt(vm, mem, "1.23E-05", "sprintf('%G', 0.0000123)");
}

test "sprintf: float digits come from the exact binary value" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // What `std.fmt.float` cannot do, and why these ride libc: `0.1` expands past
    // its shortest form, and a tie goes to even rather than away from zero.
    try expectFmt(vm, mem, "0.10000000000000000555", "sprintf('%.20f', 0.1)");
    try expectFmt(vm, mem, "0.12", "sprintf('%.2f', 0.125)");
    try expectFmt(vm, mem, "0", "sprintf('%.0f', 0.5)");
    try expectFmt(vm, mem, "2", "sprintf('%.0f', 2.5)");
    try expectFmt(vm, mem, "4", "sprintf('%.0f', 3.5)");
    // Below the tie by a hair, so it rounds down however close it looks.
    try expectFmt(vm, mem, "1.00", "sprintf('%.2f', 1.005)");
}

test "sprintf: a float directive refuses a non-numeric argument" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const ex = try vm.expectRaises(mem, vm.eTypeError(), "sprintf('%f', 'x')");
    try testing.expectEqualStrings("can't convert String into Float", ex.getMessage().?.slice());
}

test "sprintf: String#% spreads an Array across the directives" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try expectFmt(vm, mem, "a-b", "'%s-%s' % ['a', 'b']");
    try expectFmt(vm, mem, "000000ff-0010", "'%08x-%04x' % [255, 16]");
    try expectFmt(vm, mem, "3 apples, 5.50 oranges", "'%d apples, %.2f oranges' % [3, 5.5]");

    // A lone non-Array argument is still one argument, and one that happens to be
    // a String stays a String.
    try expectFmt(vm, mem, "plain", "'%s' % 'plain'");
    try expectFmt(vm, mem, "99.50%", "'%.2f%%' % 99.5");
}
