//! `Kernel#sprintf` / `Kernel#format`

const std = @import("std");
const object = @import("object.zig");
const Value = @import("value.zig").Value;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const RString = @import("string.zig").RString;

const Flags = struct {
    minus: bool = false, // `-` left-justify
    zero: bool = false, // `0` pad with zeros
    plus: bool = false, // `+` always show a sign
    space: bool = false, // ` ` leading space on non-negative
    hash: bool = false, // `#` alternate form (0x / 0 / 0b prefix)
};

const Out = std.ArrayList(u8);

pub fn initialize(rt: *Runtime) !void {
    try rt.defineMethod(rt.mKernel, "sprintf", kernelSprintf, -1);
    try rt.defineMethod(rt.mKernel, "format", kernelSprintf, -1);
}

fn kernelSprintf(rt: *Runtime, _: Value, args: []const Value) Error!Value {
    if (args.len == 0) return rt.raiseWith(rt.eArgumentError, "no format string given");
    if (!object.isString(args[0])) {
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
            'd', 'i', 'u' => try appendInt(rt, &out, try nextInt(rt, args, &argi), 10, .lower, flags, width, prec),
            'x' => try appendInt(rt, &out, try nextInt(rt, args, &argi), 16, .lower, flags, width, prec),
            'X' => try appendInt(rt, &out, try nextInt(rt, args, &argi), 16, .upper, flags, width, prec),
            'o' => try appendInt(rt, &out, try nextInt(rt, args, &argi), 8, .lower, flags, width, prec),
            'b', 'B' => try appendInt(rt, &out, try nextInt(rt, args, &argi), 2, .lower, flags, width, prec),
            's' => try appendStr(rt, &out, try nextArg(rt, args, &argi), flags, width, prec),
            'c' => try appendChar(rt, &out, try nextArg(rt, args, &argi)),
            'f', 'e', 'E', 'g', 'G' => return error.NotImplemented, // float conversions: TODO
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

fn nextInt(rt: *Runtime, args: []const Value, argi: *usize) Error!i64 {
    const v = try nextArg(rt, args, argi);
    if (v.isFixnum()) return v.toInt();
    if (v.isFlonum()) {
        const d = @trunc(v.flonumToDouble());
        // Outside the i64 range this would be a Bignum; that seam is not here yet.
        if (!(d >= -9.0e18 and d <= 9.0e18)) return error.NotImplemented;
        return @intFromFloat(d);
    }
    return rt.raisef(rt.eTypeError, "can't convert {s} into Integer", .{rt.nameOfClassOf(v)});
}

// ---- conversions ----

fn appendInt(
    rt: *Runtime,
    out: *Out,
    value: i64,
    base: u8,
    case: std.fmt.Case,
    flags: Flags,
    width: ?usize,
    prec: ?usize,
) Error!void {
    const neg = value < 0;
    const mag: u64 = if (neg) @intCast(-@as(i128, value)) else @intCast(value);

    var digbuf: [66]u8 = undefined;
    const digits = digbuf[0..std.fmt.printInt(&digbuf, mag, base, case, .{})];

    const sign: []const u8 = if (neg) "-" else if (flags.plus) "+" else if (flags.space) " " else "";
    const prefix: []const u8 = if (flags.hash and mag != 0) switch (base) {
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
    if (object.isString(v)) return v.cast(RString).slice();
    if (v.isSymbol()) return rt.symbols.nameOf(v.toSymbolId());
    if (v.isFixnum()) return std.fmt.bufPrint(scratch, "{d}", .{v.toInt()}) catch unreachable;
    if (v.isFlonum()) return std.fmt.bufPrint(scratch, "{d}", .{v.flonumToDouble()}) catch unreachable;
    return switch (v) {
        .qnil => "",
        .qtrue => "true",
        .qfalse => "false",
        else => error.NotImplemented,
    };
}

fn appendChar(rt: *Runtime, out: *Out, v: Value) Error!void {
    if (object.isString(v)) {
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

fn expectFmt(rt: *Runtime, expected: []const u8, fmt: []const u8, args: []const Value) !void {
    const v = try format(rt, fmt, args);
    try testing.expectEqualStrings(expected, v.cast(RString).slice());
}

test "sprintf: integer, hex, flags, width, precision" {
    const rt = try runtime.bootedRuntime(testing.allocator);
    defer rt.deinit();

    const n255 = Value.fromInt(255);
    try expectFmt(rt, "ff", "%x", &.{n255});
    try expectFmt(rt, "FF", "%X", &.{n255});
    try expectFmt(rt, "0xff", "%#x", &.{n255});
    try expectFmt(rt, "000000ff", "%08x", &.{n255});
    try expectFmt(rt, "0b1010", "%#b", &.{Value.fromInt(10)});
    try expectFmt(rt, "100", "%o", &.{Value.fromInt(64)});

    try expectFmt(rt, "   42", "%5d", &.{Value.fromInt(42)});
    try expectFmt(rt, "42   |", "%-5d|", &.{Value.fromInt(42)});
    try expectFmt(rt, "+42", "%+d", &.{Value.fromInt(42)});
    try expectFmt(rt, " 42", "% d", &.{Value.fromInt(42)});
    // The `0` flag yields to a precision, which sets the minimum digit count.
    try expectFmt(rt, "  007", "%05.3d", &.{Value.fromInt(7)});
    try expectFmt(rt, "-7", "%d", &.{Value.fromInt(-7)});
}

test "sprintf: strings, literals, and multiple arguments" {
    const rt = try runtime.bootedRuntime(testing.allocator);
    defer rt.deinit();

    try expectFmt(rt, "hi!", "%s!", &.{try rt.newString("hi")});
    try expectFmt(rt, "50%", "%d%%", &.{Value.fromInt(50)});
    try expectFmt(rt, "hex=ff dec=255", "hex=%x dec=%d", &.{ Value.fromInt(255), Value.fromInt(255) });
    // A missing argument is an ArgumentError.
    try testing.expectError(error.RubyException, format(rt, "%d %d", &.{Value.fromInt(1)}));
}
