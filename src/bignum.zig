const std = @import("std");
const Value = @import("value.zig").Value;
const ObjectHeader = @import("object.zig").ObjectHeader;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Process = @import("process.zig").Process;
const testing = std.testing;

pub const Digit = u64;
pub const DoubleDigit = u128;

const digit_bits = @bitSizeOf(Digit);

pub const RBignum = extern struct {
    header: ObjectHeader,
    capa: usize,
    len: usize,

    pub fn cellSize(capa: usize) usize {
        return @sizeOf(RBignum) + capa * @sizeOf(Digit);
    }

    pub fn digits(self: *RBignum) []Digit {
        const base: [*]u8 = @ptrCast(self);
        const ds: [*]Digit = @ptrCast(@alignCast(base + @sizeOf(RBignum)));
        return ds[0..self.len];
    }

    pub fn isNegative(self: *const RBignum) bool {
        return self.header.bits.payload.bignum.negative == 1;
    }

    pub fn alloc(rt: *Runtime, capa: usize, negative: bool) !Value {
        const words = try rt.heap.allocCell(cellSize(capa));
        const obj: *RBignum = @ptrCast(words.ptr);
        obj.* = .{
            .header = .{
                .bits = .{ .layout = .bignum, .payload = .{ .bignum = .{ .negative = @intFromBool(negative) } } },
                // Read only now: the allocation above can move the class.
                .class = rt.cInteger,
            },
            .capa = capa,
            .len = capa,
        };
        @memset(obj.digits(), 0);
        const v = Value.fromHeapPtr(obj);
        v.freeze();
        return v;
    }

    pub fn norm(v: Value) Value {
        const big = v.cast(RBignum);
        while (big.len > 0 and big.digits()[big.len - 1] == 0) big.len -= 1;
        if (big.len == 0) return Value.fromInt(0);
        if (big.len > 1) return v;

        const mag = big.digits()[0];
        if (big.isNegative()) {
            if (mag <= @as(u64, @intCast(-Value.FIXNUM_MIN))) return Value.fromInt(-@as(i64, @intCast(mag)));
        } else if (mag <= @as(u64, @intCast(Value.FIXNUM_MAX))) {
            return Value.fromInt(@intCast(mag));
        }
        return v;
    }

    pub fn fromI128(rt: *Runtime, x: i128) !Value {
        if (x >= Value.FIXNUM_MIN and x <= Value.FIXNUM_MAX) return Value.fromInt(@intCast(x));
        const mag: u128 = @abs(x);
        const v = try alloc(rt, 2, x < 0);
        const ds = v.cast(RBignum).digits();
        ds[0] = @truncate(mag);
        ds[1] = @truncate(mag >> digit_bits);
        return norm(v);
    }

    pub fn fromDigits(rt: *Runtime, mag: []const Digit, negative: bool) !Value {
        const v = try alloc(rt, mag.len, negative);
        @memcpy(v.cast(RBignum).digits(), mag);
        return norm(v);
    }
};

pub fn divremSingle(x: []Digit, y: Digit) Digit {
    var r: DoubleDigit = 0;
    var i = x.len;
    while (i > 0) {
        i -= 1;
        const t = (r << digit_bits) | x[i];
        x[i] = @intCast(t / y);
        r = t % y;
    }
    return @intCast(r);
}

const digit_chars = "0123456789abcdefghijklmnopqrstuvwxyz";

pub fn appendMagnitude(gpa: std.mem.Allocator, out: *std.ArrayList(u8), v: Value, base: u8, case: std.fmt.Case) !void {
    std.debug.assert(base >= 2 and base <= 36);
    const start = out.items.len;
    if (std.math.isPowerOfTwo(base)) {
        try appendPowerOfTwo(gpa, out, v.cast(RBignum).digits(), base);
    } else {
        try appendGeneric(gpa, out, v.cast(RBignum).digits(), base);
    }
    if (case == .upper) {
        for (out.items[start..]) |*ch| ch.* = std.ascii.toUpper(ch.*);
    }
}

fn appendPowerOfTwo(gpa: std.mem.Allocator, out: *std.ArrayList(u8), ds: []const Digit, base: u8) !void {
    const bits_per_char: usize = std.math.log2_int(u8, base);
    const top = ds[ds.len - 1];
    const total_bits = (ds.len - 1) * digit_bits + (digit_bits - @clz(top));
    var pos = std.math.divCeil(usize, total_bits, bits_per_char) catch unreachable;
    pos *= bits_per_char;
    while (pos > 0) {
        pos -= bits_per_char;
        var c: usize = 0;
        for (0..bits_per_char) |b| {
            const bit = pos + b;
            if (bit >= total_bits) break;
            c |= @as(usize, @intCast((ds[bit / digit_bits] >> @intCast(bit % digit_bits)) & 1)) << @intCast(b);
        }
        try out.append(gpa, digit_chars[c]);
    }
}

fn appendGeneric(gpa: std.mem.Allocator, out: *std.ArrayList(u8), ds: []const Digit, base: u8) !void {
    var chunk_chars: usize = 1;
    var chunk_base: Digit = base;
    while (chunk_base <= std.math.maxInt(Digit) / @as(Digit, base)) {
        chunk_base *= base;
        chunk_chars += 1;
    }

    const work = try gpa.dupe(Digit, ds);
    defer gpa.free(work);
    var chunks: std.ArrayList(Digit) = .empty;
    defer chunks.deinit(gpa);

    var n = work.len;
    while (n > 0) {
        try chunks.append(gpa, divremSingle(work[0..n], chunk_base));
        while (n > 0 and work[n - 1] == 0) n -= 1;
    }

    var buf: [digit_bits]u8 = undefined;
    var i = chunks.items.len;
    while (i > 0) {
        i -= 1;
        // Every chunk below the top one is zero-padded to its full width.
        const width = if (i == chunks.items.len - 1) 0 else chunk_chars;
        const len = std.fmt.printInt(&buf, chunks.items[i], base, .lower, .{ .width = width, .fill = '0' });
        try out.appendSlice(gpa, buf[0..len]);
    }
}

fn expectMagnitude(v: Value, base: u8, expected: []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try appendMagnitude(testing.allocator, &out, v, base, .lower);
    try testing.expectEqualStrings(expected, out.items);
}

test "norm hands back a Fixnum for anything a Fixnum can hold" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);
    const rt = proc.runtime();

    // The edges of the Fixnum range, reached through a bignum cell.
    try testing.expectEqual(Value.fromInt(Value.FIXNUM_MAX), try RBignum.fromDigits(rt, &.{@intCast(Value.FIXNUM_MAX)}, false));
    try testing.expectEqual(Value.fromInt(Value.FIXNUM_MIN), try RBignum.fromDigits(rt, &.{@intCast(-Value.FIXNUM_MIN)}, true));
    // Leading zero digits do not keep a small value a bignum.
    try testing.expectEqual(Value.fromInt(-5), try RBignum.fromDigits(rt, &.{ 5, 0, 0 }, true));
    try testing.expectEqual(Value.fromInt(0), try RBignum.fromDigits(rt, &.{ 0, 0 }, true));

    // One past each edge stays a bignum, trimmed to the digits it needs.
    const over = try RBignum.fromI128(rt, Value.FIXNUM_MAX + 1);
    try testing.expect(over.isBignum());
    try testing.expect(!over.cast(RBignum).isNegative());
    const under = try RBignum.fromI128(rt, Value.FIXNUM_MIN - 1);
    try testing.expect(under.isBignum() and under.cast(RBignum).isNegative());
    try testing.expectEqual(1, under.cast(RBignum).len);
    try testing.expectEqual(2, (try RBignum.fromDigits(rt, &.{ 1, 1, 0 }, false)).cast(RBignum).len);
}

test "a bignum is a frozen Integer" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);
    const rt = proc.runtime();

    const big = try RBignum.fromI128(rt, std.math.maxInt(i128));
    try testing.expect(big.isBignum() and big.isInteger());
    try testing.expect(big.isFrozen());
    try testing.expectEqual(rt.cInteger, rt.classOf(big));
    try testing.expect(Value.fromInt(1).isInteger() and !Value.fromInt(1).isBignum());
}

test "the magnitude reads out in any base" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);
    const rt = proc.runtime();

    const two_64 = try RBignum.fromDigits(rt, &.{ 0, 1 }, false);
    try expectMagnitude(two_64, 10, "18446744073709551616");
    try expectMagnitude(two_64, 16, "10000000000000000");
    try expectMagnitude(two_64, 2, "1" ++ @as([64]u8, @splat('0')));
    try expectMagnitude(two_64, 8, "2000000000000000000000");
    try expectMagnitude(two_64, 36, "3w5e11264sgsg");

    // A zero digit in the middle, and an inner decimal chunk that needs its
    // leading zeros: 2**128 + 1.
    const mid = try RBignum.fromDigits(rt, &.{ 1, 0, 1 }, true);
    try expectMagnitude(mid, 10, "340282366920938463463374607431768211457");
    try expectMagnitude(mid, 16, "100000000000000000000000000000001");
    try expectMagnitude(mid, 32, "80000000000000000000000001");
}

test "Ruby sees a bignum as an Integer, and prints it" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);
    const rt = proc.runtime();

    // Built here because nothing in Ruby makes one yet. The collection in the
    // middle has to leave both intact, which it can only do if it sizes the cells
    // right.
    try proc.globalSet(try proc.intern("$pos"), try RBignum.fromDigits(rt, &.{ 0, 1 }, false));
    try proc.globalSet(try proc.intern("$neg"), try RBignum.fromDigits(rt, &.{ 1, 0, 1 }, true));
    const v = try proc.evalString(mem,
        \\GC.start
        \\[$pos.inspect, $neg.to_s, "%x" % $pos, "%+o" % $pos, "%#X" % $pos, "%30d" % $pos,
        \\ "%-22d|" % $pos, "%025d" % $neg, "%.24d" % $pos, "%b" % $pos,
        \\ $pos.class == Integer, $neg.is_a?(Integer), $pos.frozen?].inspect
    );
    try testing.expectEqualStrings(
        \\["18446744073709551616", "-340282366920938463463374607431768211457", "10000000000000000", "+2000000000000000000000", "0X10000000000000000", "          18446744073709551616", "18446744073709551616  |", "-340282366920938463463374607431768211457", "000018446744073709551616", "10000000000000000000000000000000000000000000000000000000000000000", true, true, true]
    , v.cast(@import("string.zig").RString).slice());
}
