const std = @import("std");
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;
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
pub fn mulAddSingle(gpa: std.mem.Allocator, x: *std.ArrayList(Digit), m: Digit, add: Digit) !void {
    var carry: DoubleDigit = add;
    for (x.items) |*d| {
        const t = @as(DoubleDigit, d.*) * m + carry;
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

fn trim(x: []const Digit) []const Digit {
    var n = x.len;
    while (n > 0 and x[n - 1] == 0) n -= 1;
    return x[0..n];
}

fn cmpMag(x_in: []const Digit, y_in: []const Digit) std.math.Order {
    const x = trim(x_in);
    const y = trim(y_in);
    if (x.len != y.len) return std.math.order(x.len, y.len);
    var i = x.len;
    while (i > 0) {
        i -= 1;
        if (x[i] != y[i]) return std.math.order(x[i], y[i]);
    }
    return .eq;
}

fn at(x: []const Digit, i: usize) Digit {
    return if (i < x.len) x[i] else 0;
}

/// `z = x + y`, with `z` long enough for the carry out.
fn addMag(z: []Digit, x: []const Digit, y: []const Digit) void {
    var carry: u1 = 0;
    for (z, 0..) |*d, i| {
        const s1 = @addWithOverflow(at(x, i), at(y, i));
        const s2 = @addWithOverflow(s1[0], carry);
        d.* = s2[0];
        carry = s1[1] | s2[1];
    }
}

/// `z = x - y`, for `x >= y`.
fn subMag(z: []Digit, x: []const Digit, y: []const Digit) void {
    var borrow: u1 = 0;
    for (z, 0..) |*d, i| {
        const s1 = @subWithOverflow(at(x, i), at(y, i));
        const s2 = @subWithOverflow(s1[0], borrow);
        d.* = s2[0];
        borrow = s1[1] | s2[1];
    }
}

/// `z = x * y`, schoolbook, with `z.len >= x.len + y.len`
fn mulMag(z: []Digit, x: []const Digit, y: []const Digit) void {
    @memset(z, 0);
    for (x, 0..) |xd, i| {
        var carry: DoubleDigit = 0;
        for (y, 0..) |yd, j| {
            const t = @as(DoubleDigit, xd) * yd + z[i + j] + carry;
            z[i + j] = @truncate(t);
            carry = t >> digit_bits;
        }
        z[i + y.len] = @truncate(carry);
    }
}

/// Knuth's algorithm D
fn divmodMag(gpa: std.mem.Allocator, q: []Digit, r: []Digit, x: []const Digit, y: []const Digit) !void {
    const n = y.len;
    const m = x.len;
    const s: u6 = @intCast(@clz(y[n - 1]));
    const b: DoubleDigit = 1 << digit_bits;

    const vn = try gpa.alloc(Digit, n);
    defer gpa.free(vn);
    const un = try gpa.alloc(Digit, m + 1);
    defer gpa.free(un);
    shlInto(vn, y, s);
    shlInto(un[0..m], x, s);
    un[m] = if (s == 0) 0 else x[m - 1] >> @intCast(digit_bits - @as(usize, s));

    @memset(q, 0);
    var j = m - n + 1;
    while (j > 0) {
        j -= 1;
        const num = (@as(DoubleDigit, un[j + n]) << digit_bits) | un[j + n - 1];
        var qhat = num / vn[n - 1];
        var rhat = num - qhat * vn[n - 1];
        // `qhat >= b` first: below `b`, `qhat * vn[n - 2]` cannot overflow.
        while (qhat >= b or qhat * vn[n - 2] > ((rhat << digit_bits) | un[j + n - 2])) {
            qhat -= 1;
            rhat += vn[n - 1];
            if (rhat >= b) break;
        }

        var k: i128 = 0;
        for (0..n) |i| {
            const p = qhat * vn[i];
            const t: i128 = @as(i128, un[i + j]) - k - @as(Digit, @truncate(p));
            un[i + j] = @truncate(@as(u128, @bitCast(t)));
            k = @as(i128, @intCast(p >> digit_bits)) - (t >> digit_bits);
        }
        const t: i128 = @as(i128, un[j + n]) - k;
        un[j + n] = @truncate(@as(u128, @bitCast(t)));

        q[j] = @intCast(qhat);
        if (t < 0) {
            // Two too many, once in a long while: add one divisor back.
            q[j] -= 1;
            var carry: DoubleDigit = 0;
            for (0..n) |i| {
                const sum = @as(DoubleDigit, un[i + j]) + vn[i] + carry;
                un[i + j] = @truncate(sum);
                carry = sum >> digit_bits;
            }
            un[j + n] +%= @truncate(carry);
        }
    }

    for (0..n) |i| {
        r[i] = if (s == 0) un[i] else (un[i] >> s) | (un[i + 1] << @intCast(digit_bits - @as(usize, s)));
    }
}

fn shlInto(z: []Digit, x: []const Digit, s: u6) void {
    var i = z.len;
    while (i > 0) {
        i -= 1;
        const lo = if (s == 0 or i == 0) 0 else at(x, i - 1) >> @intCast(digit_bits - @as(usize, s));
        z[i] = (at(x, i) << s) | lo;
    }
}

/// Two's complement of a sign and magnitude, sign-extended across `z`.
fn toTwos(z: []Digit, neg: bool, mag: []const Digit) void {
    for (z, 0..) |*d, i| d.* = at(mag, i);
    if (neg) negateTwos(z);
}

fn negateTwos(z: []Digit) void {
    var carry: u1 = 1;
    for (z) |*d| {
        const s = @addWithOverflow(~d.*, carry);
        d.* = s[0];
        carry = s[1];
    }
}

const Mag = struct { neg: bool, ds: []const Digit };

fn magOf(v: Value, buf: *[1]Digit) Mag {
    if (v.isFixnum()) {
        const i = v.toInt();
        buf[0] = @abs(i);
        return .{ .neg = i < 0, .ds = if (i == 0) buf[0..0] else buf[0..1] };
    }
    const big = v.cast(RBignum);
    return .{ .neg = big.isNegative(), .ds = big.digits() };
}

fn setNegative(v: Value, neg: bool) void {
    v.header().bits.payload.bignum.negative = @intFromBool(neg);
}

pub fn plus(rt: *Runtime, x: Value, y: Value) !Value {
    return addSub(rt, x, y, false);
}

pub fn minus(rt: *Runtime, x: Value, y: Value) !Value {
    return addSub(rt, x, y, true);
}

fn addSub(rt: *Runtime, x_in: Value, y_in: Value, sub: bool) !Value {
    const scope = rt.newScope();
    defer scope.release();
    const x = scope.holdRef(x_in);
    const y = scope.holdRef(y_in);
    var xb: [1]Digit = undefined;
    var yb: [1]Digit = undefined;
    const len = @max(magOf(x.get(), &xb).ds.len, magOf(y.get(), &yb).ds.len) + 1;

    const z = try RBignum.alloc(rt, len, false);
    // Read again: the allocation can move both.
    const xm = magOf(x.get(), &xb);
    const ym = magOf(y.get(), &yb);
    const yneg = ym.neg != sub;
    const zd = z.cast(RBignum).digits();
    if (xm.neg == yneg) {
        addMag(zd, xm.ds, ym.ds);
        setNegative(z, xm.neg);
    } else if (cmpMag(xm.ds, ym.ds) != .lt) {
        subMag(zd, xm.ds, ym.ds);
        setNegative(z, xm.neg);
    } else {
        subMag(zd, ym.ds, xm.ds);
        setNegative(z, yneg);
    }
    return RBignum.norm(z);
}

pub fn mul(rt: *Runtime, x_in: Value, y_in: Value) !Value {
    const scope = rt.newScope();
    defer scope.release();
    const x = scope.holdRef(x_in);
    const y = scope.holdRef(y_in);
    var xb: [1]Digit = undefined;
    var yb: [1]Digit = undefined;
    const len = magOf(x.get(), &xb).ds.len + magOf(y.get(), &yb).ds.len;

    const z = try RBignum.alloc(rt, len, false);
    const xm = magOf(x.get(), &xb);
    const ym = magOf(y.get(), &yb);
    mulMag(z.cast(RBignum).digits(), xm.ds, ym.ds);
    setNegative(z, xm.neg != ym.neg);
    return RBignum.norm(z);
}

pub const DivMod = struct { q: Value, r: Value };

pub fn divmod(rt: *Runtime, x_in: Value, y_in: Value) !DivMod {
    const scope = rt.newScope();
    defer scope.release();
    const x = scope.holdRef(x_in);
    const y = scope.holdRef(y_in);

    var xb: [1]Digit = undefined;
    var yb: [1]Digit = undefined;
    const xm = magOf(x.get(), &xb);
    const ym = magOf(y.get(), &yb);
    std.debug.assert(ym.ds.len > 0);
    const xneg = xm.neg;
    const yneg = ym.neg;

    var qd: []Digit = &.{};
    var rd: []Digit = &.{};
    defer rt.mem.free(qd);
    defer rt.mem.free(rd);
    if (cmpMag(xm.ds, ym.ds) == .lt) {
        rd = try rt.mem.dupe(Digit, xm.ds);
    } else if (ym.ds.len == 1) {
        qd = try rt.mem.dupe(Digit, xm.ds);
        rd = try rt.mem.alloc(Digit, 1);
        rd[0] = divremSingle(qd, ym.ds[0]);
    } else {
        qd = try rt.mem.alloc(Digit, xm.ds.len - ym.ds.len + 1);
        rd = try rt.mem.alloc(Digit, ym.ds.len);
        try divmodMag(rt.mem, qd, rd, xm.ds, ym.ds);
    }

    var q = scope.holdRef(try RBignum.fromDigits(rt, qd, xneg != yneg));
    var r = scope.holdRef(try RBignum.fromDigits(rt, rd, xneg));
    if (xneg != yneg and r.get() != Value.fromInt(0)) {
        q = scope.holdRef(try minus(rt, q.get(), Value.fromInt(1)));
        r = scope.holdRef(try plus(rt, r.get(), y.get()));
    }
    return .{ .q = q.get(), .r = r.get() };
}

pub fn cmp(x: Value, y: Value) std.math.Order {
    var xb: [1]Digit = undefined;
    var yb: [1]Digit = undefined;
    const xm = magOf(x, &xb);
    const ym = magOf(y, &yb);
    const xz = xm.ds.len == 0;
    const yz = ym.ds.len == 0;
    if (xm.neg != ym.neg and !(xz and yz)) return if (xm.neg) .lt else .gt;
    const o = cmpMag(xm.ds, ym.ds);
    return if (xm.neg) o.invert() else o;
}

pub const BitOp = enum { @"and", @"or", xor };

pub fn bitOp(rt: *Runtime, x: Value, y: Value, op: BitOp) !Value {
    var xb: [1]Digit = undefined;
    var yb: [1]Digit = undefined;
    const xm = magOf(x, &xb);
    const ym = magOf(y, &yb);
    const n = @max(xm.ds.len, ym.ds.len) + 1;
    const a = try rt.mem.alloc(Digit, n);
    defer rt.mem.free(a);
    const b = try rt.mem.alloc(Digit, n);
    defer rt.mem.free(b);
    toTwos(a, xm.neg, xm.ds);
    toTwos(b, ym.neg, ym.ds);
    for (a, b) |*l, r| l.* = switch (op) {
        .@"and" => l.* & r,
        .@"or" => l.* | r,
        .xor => l.* ^ r,
    };
    const neg = a[n - 1] >> (digit_bits - 1) == 1;
    if (neg) negateTwos(a);
    return RBignum.fromDigits(rt, a, neg);
}

pub fn lshift(rt: *Runtime, x_in: Value, width: usize) !Value {
    const scope = rt.newScope();
    defer scope.release();
    const x = scope.holdRef(x_in);
    var xb: [1]Digit = undefined;
    const words = width / digit_bits;
    const z = try RBignum.alloc(rt, magOf(x.get(), &xb).ds.len + words + 1, false);
    const xm = magOf(x.get(), &xb);
    const zd = z.cast(RBignum).digits();
    shlInto(zd[words .. words + xm.ds.len + 1], xm.ds, @intCast(width % digit_bits));
    setNegative(z, xm.neg);
    return RBignum.norm(z);
}

pub fn rshift(rt: *Runtime, x_in: Value, width: usize) !Value {
    const scope = rt.newScope();
    defer scope.release();
    const x = scope.holdRef(x_in);
    var xb: [1]Digit = undefined;
    const before = magOf(x.get(), &xb);
    const words = width / digit_bits;
    if (words >= before.ds.len) return Value.fromInt(if (before.neg) -1 else 0);

    const z = try RBignum.alloc(rt, before.ds.len - words + 1, false);
    const xm = magOf(x.get(), &xb);
    const s: u6 = @intCast(width % digit_bits);
    const zd = z.cast(RBignum).digits();
    var lost = false;
    for (xm.ds[0..words]) |d| lost = lost or d != 0;
    if (s != 0) lost = lost or (xm.ds[words] << @intCast(digit_bits - @as(usize, s))) != 0;
    for (zd, 0..) |*d, i| {
        const lo = at(xm.ds, words + i);
        const hi = at(xm.ds, words + i + 1);
        d.* = if (s == 0) lo else (lo >> s) | (hi << @intCast(digit_bits - @as(usize, s)));
    }
    if (xm.neg and lost) addMag(zd, zd, &.{1});
    setNegative(z, xm.neg);
    return RBignum.norm(z);
}

pub fn negate(rt: *Runtime, x: Value) !Value {
    return minus(rt, Value.fromInt(0), x);
}

fn bitLen(ds: []const Digit) usize {
    const t = trim(ds);
    if (t.len == 0) return 0;
    return (t.len - 1) * digit_bits + (digit_bits - @clz(t[t.len - 1]));
}

pub fn bitLength(rt: *Runtime, x: Value) !usize {
    var xb: [1]Digit = undefined;
    const xm = magOf(x, &xb);
    if (!xm.neg) return bitLen(xm.ds);
    const not = try minus(rt, Value.fromInt(-1), x);
    return bitLen(magOf(not, &xb).ds);
}

pub fn byteSize(x: Value) usize {
    var xb: [1]Digit = undefined;
    return (bitLen(magOf(x, &xb).ds) + 7) / 8;
}

pub fn pow(rt: *Runtime, x_in: Value, y: u64) !Value {
    var xb: [1]Digit = undefined;
    const bits = bitLen(magOf(x_in, &xb).ds);
    const limit: u64 = 1 << 34;
    if (bits > limit or (bits > 1 and y > limit / (bits - 1))) {
        return rt.raiseWith(rt.eArgumentError, "exponent is too large");
    }

    const scope = rt.newScope();
    defer scope.release();
    const x = scope.holdRef(x_in);
    var z = scope.holdRef(Value.fromInt(1));
    var bit: u6 = 63;
    while (true) : (bit -= 1) {
        z = scope.holdRef(try mul(rt, z.get(), z.get()));
        if (y >> bit & 1 == 1) z = scope.holdRef(try mul(rt, z.get(), x.get()));
        if (bit == 0) break;
    }
    return z.get();
}

pub fn toF64(x: Value) f64 {
    var xb: [1]Digit = undefined;
    const xm = magOf(x, &xb);
    const bits = bitLen(xm.ds);
    if (bits == 0) return 0;
    const shift = if (bits > 128) bits - 128 else 0;
    var top: u128 = 0;
    for (0..128 / digit_bits) |k| {
        const bit = shift + k * digit_bits;
        const w = bit / digit_bits;
        const s: u6 = @intCast(bit % digit_bits);
        var d: u128 = at(xm.ds, w) >> s;
        if (s != 0) d |= @as(u128, at(xm.ds, w + 1)) << @intCast(digit_bits - @as(usize, s));
        top |= @truncate(d << @intCast(k * digit_bits));
    }
    if (shift > 0) {
        var sticky = false;
        for (xm.ds[0 .. shift / digit_bits]) |d| sticky = sticky or d != 0;
        const s: u6 = @intCast(shift % digit_bits);
        if (s != 0) sticky = sticky or (xm.ds[shift / digit_bits] << @intCast(digit_bits - @as(usize, s))) != 0;
        if (sticky) top |= 1;
    }
    const f = std.math.ldexp(@as(f64, @floatFromInt(top)), @intCast(@min(shift, 2048)));
    return if (xm.neg) -f else f;
}

pub fn fromF64(rt: *Runtime, d_in: f64) !Value {
    const d = @trunc(d_in);
    if (@abs(d) < 0x1p62) return Value.fromInt(@intFromFloat(d));
    const bits: u64 = @bitCast(d);
    const exp: usize = @intCast(((bits >> 52) & 0x7ff) - 1075);
    const mant: i64 = @intCast((bits & ((1 << 52) - 1)) | (1 << 52));
    return RBignum.fromShifted(rt, if (d < 0) -mant else mant, exp);
}

pub fn cmpFloat(rt: *Runtime, x_in: Value, d: f64) !?std.math.Order {
    if (std.math.isNan(d)) return null;
    if (std.math.isInf(d)) return if (d > 0) .lt else .gt;
    const scope = rt.newScope();
    defer scope.release();
    const x = scope.holdRef(x_in);
    const whole = try fromF64(rt, d);
    const o = cmp(x.get(), whole);
    if (o != .eq) return o;
    const frac = d - @trunc(d);
    return if (frac > 0) .lt else if (frac < 0) .gt else .eq;
}

pub fn hash(x: Value) u64 {
    const big = x.cast(RBignum);
    return object.memHash(std.mem.sliceAsBytes(big.digits())) ^ @intFromBool(big.isNegative());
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

test "arithmetic mixes Fixnums and bignums, and comes back down to a Fixnum" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Mixed with Fixnums, and back down to a Fixnum when the result fits.
    const v = try vm.evalString(mem,
        \\b = 2**64
        \\max = 4611686018427387903
        \\[b + 1, b - b, b * b, b * -3, 0 - b, -b, -(-b), (b * b) / b, b - (b - max),
        \\ (b - (b - max)).equal?(max), (b + 5).equal?(b + 5)].inspect
    );
    try testing.expectEqualStrings(
        \\[18446744073709551617, 0, 340282366920938463463374607431768211456, -55340232221128654848, -18446744073709551616, -18446744073709551616, 18446744073709551616, 18446744073709551616, 4611686018427387903, true, false]
    , v.cast(RString).slice());
}

test "division floors, whatever the signs" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Floored: the remainder takes the divisor's sign. The last few divisors have
    // top digits that make Knuth's quotient estimate overshoot.
    const v = try vm.evalString(mem,
        \\x = 2**130 + 12345
        \\y = 2**65 + 7
        \\[x / y, x % y, (0 - x).divmod(y), x.divmod(0 - y), (0 - x).divmod(0 - y), x.div(y), x.modulo(-7), x / 3, (0 - x) / 3,
        \\ (2**192 - 1) / (2**128 - 1), (2**256) % (2**128 + 1), (2**256 - 1).divmod(2**128 - 2**64 + 1),
        \\ (2**320 + 2**191).divmod(2**191 + 2**127 - 1)].inspect
    );
    try testing.expectEqualStrings(
        \\[36893488147419103225, 12394, [-36893488147419103226, 36893488147419090845], [-36893488147419103226, -36893488147419090845], [36893488147419103225, -12394], 36893488147419103225, -1, 453709822561251284617832809909024286056, -453709822561251284617832809909024286057, 18446744073709551616, 1, [340282366920938463481821351505477763071, 340282366920938463426481119284349108224], [680564733841876926889855726716117319683, 170141183460469231694793815568465002499]]
    , v.cast(RString).slice());
}

test "comparisons hold exactly, against Integers and Floats" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\b = 2**64
        \\[b <=> b + 1, b <=> b, b > 4611686018427387903, (0 - b) < -4611686018427387904, b == 2**64, b == b.to_f, (b + 1) == b.to_f,
        \\ (b + 1) > b.to_f, b < 1.0e30, b <=> "x", b.eql?(2**64), b.eql?(b.to_f), 3 >= 3, 1 <= 1.0, 1 >= 1.0, 2 > 1.5].inspect
    );
    try testing.expectEqualStrings(
        \\[-1, 0, true, true, true, true, false, true, true, nil, true, false, true, true, true, true]
    , v.cast(RString).slice());
}

test "bit operations act on two's complement" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Two's complement, sign-extended forever.
    const v = try vm.evalString(mem,
        \\b = 2**64
        \\[b & -1, (0 - b) & (b - 1), (0 - b) | 1, (0 - b) ^ (b + 1), ~b, ~(0 - b), (0 - b - 5) & 255, b | 2**100, (2**70 - 1) ^ (2**69)].inspect
    );
    try testing.expectEqualStrings(
        \\[18446744073709551616, 0, -18446744073709551615, -36893488147419103231, -18446744073709551617, 18446744073709551615, 251, 1267650600246676145570412756992, 590295810358705651711]
    , v.cast(RString).slice());
}

test "shifts go both ways, and a right shift floors" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Right shifts floor, so a negative number keeps a -1 however far it goes.
    const v = try vm.evalString(mem,
        \\b = 2**64 + 3
        \\[b << 1, b << 130, b >> 1, b >> 64, b >> 65, b >> 300, b << -2, b >> -70, (0 - b) >> 1, (0 - b) >> 64, (0 - b) >> 300,
        \\ 1 << 100, (0 - 2**64) >> 64, 1 << 100.0].inspect
    );
    try testing.expectEqualStrings(
        \\[36893488147419103238, 25108406941546723059426546095881927225969917067037356589056, 9223372036854775809, 1, 0, 0, 4611686018427387904, 21778071482940061665197749737785399443456, -9223372036854775810, -2, -1, 1267650600228229401496703205376, -1, 1267650600228229401496703205376]
    , v.cast(RString).slice());
}

test "** grows into a bignum, and a magnitude of 0 or 1 never grows" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\[2**200, (2**64)**3, (0 - 2**64)**3, 3**100, (-3)**101, 1**(2**70), (-1)**(2**70 + 1), 0**(2**70)].inspect
    );
    try testing.expectEqualStrings(
        \\[1606938044258990275541962092341162602522202993782792835301376, 6277101735386680763835789423207666416102355444464034512896, -6277101735386680763835789423207666416102355444464034512896, 515377520732011331036461129765621272702107522001, -1546132562196033993109383389296863818106322566003, 1, -1, 0]
    , v.cast(RString).slice());
}

test "to_s takes a base, and size and bit_length read the magnitude" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\b = 2**64
        \\[b.to_s(2), b.to_s(8), b.to_s(32), b.to_s(36), (0 - b).to_s(16), (2**128 + 1).to_s(32), b.bit_length, (0 - b).bit_length,
        \\ (0 - b - 1).bit_length, b.size, (b - 1).size, (2**128).size, b.even?, (b + 1).odd?, 255.to_s(16), -255.to_s(2)].inspect
    );
    try testing.expectEqualStrings(
        \\["10000000000000000000000000000000000000000000000000000000000000000", "2000000000000000000000", "g000000000000", "3w5e11264sgsg", "-10000000000000000", "80000000000000000000000001", 65, 64, 65, 9, 8, 17, true, true, "ff", "-11111111"]
    , v.cast(RString).slice());
}

test "a Float converts both ways" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\b = 2**64
        \\[1.0e30.to_i, -1.0e30.to_i, b.to_f.to_i, (2**200).to_f.to_i == 2**200, (2**53 + 1).to_f.to_i, (b + 1.5).to_i, (b * 0.5).to_i, b / 4.0 == 2.0**62].inspect
    );
    try testing.expectEqualStrings(
        \\[1000000000000000019884624838656, -1000000000000000019884624838656, 18446744073709551616, true, 9007199254740992, 18446744073709551616, 9223372036854775808, true]
    , v.cast(RString).slice());
}

test "a bignum keys a Hash by value" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // By value, so another copy of the same number finds the entry.
    const v = try vm.evalString(mem,
        \\h = {2**64 => :a, -(2**64) => :b}
        \\[h[2**64], h[0 - 2**64], h[2**64 + 1], (2**64).hash == (2**63 * 2).hash, (2**64).hash == (2**64 + 1).hash].inspect
    );
    try testing.expectEqualStrings(
        \\[:a, :b, nil, true, false]
    , v.cast(RString).slice());
}

test "the errors CRuby raises" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\def raised
        \\  yield
        \\rescue => e
        \\  "#{e.class}: #{e.message}"
        \\end
        \\[raised { 2**64 / 0 }, raised { (2**64) % 0 }, raised { (2**64).divmod(0) }, raised { 1.divmod(0.0) }, raised { 2 ** (2**64) },
        \\ raised { (2**64) < "a" }, raised { (2**64) + nil }, raised { (2**64).to_s(37) }].inspect
    );
    try testing.expectEqualStrings(
        \\["ZeroDivisionError: divided by 0", "ZeroDivisionError: divided by 0", "ZeroDivisionError: divided by 0", "ZeroDivisionError: divided by 0", "ArgumentError: exponent is too large", "ArgumentError: comparison of Integer with String failed: coercion was not possible", "TypeError: nil can't be coerced into Integer", "ArgumentError: invalid radix 37"]
    , v.cast(RString).slice());
}

test "a bignum is a RangeError where a C long is wanted, unless it fits one" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `2**62` is a bignum but still a long, and `-(2**63)` is the last one that is.
    const v = try vm.evalString(mem,
        \\def t
        \\  yield
        \\rescue => e
        \\  [e.class, e.message]
        \\end
        \\b = 2**64
        \\[t { [1,2][b] }, t { [1,2][0 - b] }, t { a = [1]; a[b] = 2 }, t { "abc"[b] }, t { "abc".byteslice(b) }, t { "abc".byteslice(0, b) },
        \\ t { [1][nil] }, t { "a"[nil] }, [1,2,3][1.9], [1,2][2**62], [1,2][-(2**62)], [1,2][-3], [1,2][0 - 2**63], "abc"[1.5],
        \\ t { [1,2][0 - 2**63 - 1] }, t { Array.new(b) }].inspect
    );
    try testing.expectEqualStrings(
        \\[[RangeError, "bignum too big to convert into 'long'"], [RangeError, "bignum too big to convert into 'long'"], [RangeError, "bignum too big to convert into 'long'"], [RangeError, "bignum too big to convert into 'long'"], [RangeError, "bignum too big to convert into 'long'"], [RangeError, "bignum too big to convert into 'long'"], [TypeError, "no implicit conversion of nil into Integer"], [TypeError, "no implicit conversion of nil into Integer"], 2, nil, nil, nil, nil, "b", [RangeError, "bignum too big to convert into 'long'"], [RangeError, "bignum too big to convert into 'long'"]]
    , v.cast(RString).slice());
}
