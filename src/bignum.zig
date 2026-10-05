const std = @import("std");
const Value = @import("value.zig").Value;
const ObjectHeader = @import("object.zig").ObjectHeader;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Process = @import("process.zig").Process;
const RString = @import("string.zig").RString;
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

    pub fn fromShifted(rt: *Runtime, val: i64, width: usize) !Value {
        const words = width / digit_bits;
        const bits: u6 = @intCast(width % digit_bits);
        const mag: Digit = @abs(val);
        const v = try alloc(rt, words + 2, val < 0);
        const ds = v.cast(RBignum).digits();
        ds[words] = mag << bits;
        if (bits != 0) ds[words + 1] = mag >> @intCast(digit_bits - @as(usize, bits));
        return norm(v);
    }

    pub fn fromDigits(rt: *Runtime, mag: []const Digit, negative: bool) !Value {
        var n = mag.len;
        while (n > 0 and mag[n - 1] == 0) n -= 1;
        if (n <= 1) {
            const m: i128 = if (n == 0) 0 else mag[0];
            return fromI128(rt, if (negative) -m else m);
        }
        const v = try alloc(rt, n, negative);
        @memcpy(v.cast(RBignum).digits(), mag[0..n]);
        return norm(v);
    }
};

/// `x = x * mul + add`, growing `x` by a digit when it carries out.
pub fn mulAddSingle(gpa: std.mem.Allocator, x: *std.ArrayList(Digit), mul: Digit, add: Digit) !void {
    var carry: DoubleDigit = add;
    for (x.items) |*d| {
        const t = @as(DoubleDigit, d.*) * mul + carry;
        d.* = @truncate(t);
        carry = t >> digit_bits;
    }
    if (carry != 0) try x.append(gpa, @intCast(carry));
}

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

test "Integer literals past a Fixnum are bignums" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\[18446744073709551616, -18446744073709551616, 4611686018427387904, -4611686018427387905,
        \\ 340282366920938463463374607431768211457, 0x1_0000_0000_0000_0000, 0b1_0000000000000000000000000000000000000000000000000000000000000000].inspect
    );
    try testing.expectEqualStrings(
        \\[18446744073709551616, -18446744073709551616, 4611686018427387904, -4611686018427387905, 340282366920938463463374607431768211457, 18446744073709551616, 18446744073709551616]
    , v.cast(RString).slice());
}

test "Fixnum arithmetic that outgrows a Fixnum answers a bignum" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\max = 4611686018427387903
        \\min = -4611686018427387904
        \\[max + 1, min - 1, max + max, min + min, max * 3, max.succ, min.pred, 1 << 64, -3 << 70, 2 ** 100, (-2) ** 63].inspect
    );
    try testing.expectEqualStrings(
        \\[4611686018427387904, -4611686018427387905, 9223372036854775806, -9223372036854775808, 13835058055282163709, 4611686018427387904, -4611686018427387905, 18446744073709551616, -3541774862152233910272, 1267650600228229401496703205376, -9223372036854775808]
    , v.cast(RString).slice());
}

test "strings parse into bignums" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\["18446744073709551616".to_i, "-340282366920938463463374607431768211457".to_i, "  1_000_000_000_000_000_000_000xyz".to_i,
        \\ "ffffffffffffffffffffffffffffffff".to_i(16), "0x1_0000_0000_0000_0000".to_i(0), "zzzzzzzzzzzzzzzzzz".to_i(36),
        \\ Integer("123456789012345678901234567890"), Integer("-0b11111111111111111111111111111111111111111111111111111111111111111")].inspect
    );
    try testing.expectEqualStrings(
        \\[18446744073709551616, -340282366920938463463374607431768211457, 1000000000000000000000, 340282366920938463463374607431768211455, 18446744073709551616, 10314424798490535546171949055, 123456789012345678901234567890, -36893488147419103231]
    , v.cast(RString).slice());
}

test "an Integer that fits a Fixnum is one, however it was made" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Fixnums are the only Integers that are the same object twice, which is how
    // Ruby can tell the two apart.
    const v = try vm.evalString(mem,
        \\max = 4611686018427387903
        \\[("-4611686018427387904".to_i).equal?(-4611686018427387904), ("0000000000000000000000000005".to_i).equal?(5),
        \\ (max + 0).equal?(max), (max + 1).equal?(max + 1), "4611686018427387904".to_i.equal?("4611686018427387904".to_i)].inspect
    );
    try testing.expectEqualStrings(
        \\[true, true, true, false, false]
    , v.cast(RString).slice());
}

test "a bignum is a frozen Integer that prints in every sprintf form" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The collection in the middle has to leave both intact, which it only does
    // if it sizes the cells right.
    const v = try vm.evalString(mem,
        \\pos = 18446744073709551616
        \\neg = -340282366920938463463374607431768211457
        \\GC.start
        \\[pos.inspect, neg.to_s, "%x" % pos, "%+o" % pos, "%#X" % pos, "%30d" % pos, "%-22d|" % pos, "%025d" % neg,
        \\ "%.24d" % pos, "%b" % pos, pos.class == Integer, neg.is_a?(Integer), pos.frozen?, neg.frozen?].inspect
    );
    try testing.expectEqualStrings(
        \\["18446744073709551616", "-340282366920938463463374607431768211457", "10000000000000000", "+2000000000000000000000", "0X10000000000000000", "          18446744073709551616", "18446744073709551616  |", "-340282366920938463463374607431768211457", "000018446744073709551616", "10000000000000000000000000000000000000000000000000000000000000000", true, true, true, true]
    , v.cast(RString).slice());
}


test "the folded Fixnum adds overflow into bignums too" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\max = 4611686018427387903
        \\min = -4611686018427387904
        \\t = RubyVM::TestSupport
        \\[t.fixnum_add(max, 1), t.fixnum_add(min, -1), t.fixnum_add(max, max), t.fixnum_add(min, min),
        \\ t.fixnum_add(max, -1), t.fixnum_succ(max), t.fixnum_succ(max - 1)].inspect
    );
    try testing.expectEqualStrings(
        \\[4611686018427387904, -4611686018427387905, 9223372036854775806, -9223372036854775808, 4611686018427387902, 4611686018427387904, 4611686018427387903]
    , v.cast(RString).slice());
}
