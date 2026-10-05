const std = @import("std");
const Value = @import("value.zig").Value;
const bignum = @import("bignum.zig");
const RBignum = bignum.RBignum;
const RArray = @import("array.zig").RArray;
const object = @import("object.zig");
const compar = @import("compar.zig");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;

/// Native methods for the `Numeric` tower: `Integer` and `Float`.
pub const RNumeric = struct {
    /// Register the built-in `Integer` and `Float` methods. Called from
    /// `Runtime.bootstrap` once those classes exist.
    pub fn initialize(rt: *Runtime) !void {
        try rt.defineMethod(rt.cInteger, "+", intPlus);
        try rt.defineMethod(rt.cInteger, "-", intMinus);
        try rt.defineMethod(rt.cInteger, "*", intMul);
        try rt.defineMethod(rt.cInteger, "/", intDiv);
        try rt.defineMethod(rt.cInteger, "div", intDivInt);
        try rt.defineMethod(rt.cInteger, "%", intMod);
        try rt.defineMethod(rt.cInteger, "modulo", intMod);
        try rt.defineMethod(rt.cInteger, "divmod", intDivmod);
        try rt.defineMethod(rt.cInteger, "==", intEq);
        try rt.defineMethod(rt.cInteger, "eql?", intEqlP);
        try rt.defineMethod(rt.cInteger, "hash", intHash);
        try rt.defineMethod(rt.cInteger, "<", intLt);
        try rt.defineMethod(rt.cInteger, ">", intGt);
        try rt.defineMethod(rt.cInteger, "<<", intLShift);
        try rt.defineMethod(rt.cInteger, ">>", intRShift);
        try rt.defineMethod(rt.cInteger, "&", intAnd);
        try rt.defineMethod(rt.cInteger, "|", intOr);
        try rt.defineMethod(rt.cInteger, "^", intXor);
        try rt.defineMethod(rt.cInteger, "~", intNot);
        try rt.defineMethod(rt.cInteger, "-@", intUminus);
        try rt.defineMethod(rt.cInteger, "**", intPow);
        try rt.defineMethod(rt.cInteger, "to_f", intToF);
        try rt.defineMethod(rt.cInteger, "bit_length", intBitLength);

        try rt.defineMethod(rt.cFloat, "+", floatPlus);
        try rt.defineMethod(rt.cFloat, "-", floatMinus);
        try rt.defineMethod(rt.cFloat, "*", floatMul);
        try rt.defineMethod(rt.cFloat, "/", floatDiv);
        try rt.defineMethod(rt.cFloat, "==", floatEq);
        try rt.defineMethod(rt.cFloat, "<", floatLt);
        try rt.defineMethod(rt.cFloat, ">", floatGt);
        try rt.defineMethod(rt.cFloat, "**", floatPow);
        try rt.defineMethod(rt.cFloat, "to_s", floatToS);
        try rt.defineMethod(rt.cFloat, "to_i", floatToI);
    }

    // ---- Integer ----
    //
    // The receiver is a Fixnum or a bignum. Two Fixnums stay on the machine-word
    // path; any bignum goes through `bignum.zig`; a Float argument promotes the
    // whole operation to Float, the way `Integer#coerce` does in Ruby.

    fn intPlus(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (recv.isFixnum() and a.isFixnum()) return boxInt(rt, @as(i128, recv.toInt()) + a.toInt());
        if (a.isInteger()) return bignum.plus(rt, recv, a);
        if (a.isFlonum()) return newFloat(intToF64(recv) + a.flonumToDouble());
        return coerceError(rt, a, "Integer");
    }

    fn intMinus(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (recv.isFixnum() and a.isFixnum()) return boxInt(rt, @as(i128, recv.toInt()) - a.toInt());
        if (a.isInteger()) return bignum.minus(rt, recv, a);
        if (a.isFlonum()) return newFloat(intToF64(recv) - a.flonumToDouble());
        return coerceError(rt, a, "Integer");
    }

    fn intMul(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (recv.isFixnum() and a.isFixnum()) return boxInt(rt, @as(i128, recv.toInt()) * a.toInt());
        if (a.isInteger()) return bignum.mul(rt, recv, a);
        if (a.isFlonum()) return newFloat(intToF64(recv) * a.flonumToDouble());
        return coerceError(rt, a, "Integer");
    }

    fn intDiv(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (a.isFlonum()) return newFloat(intToF64(recv) / a.flonumToDouble());
        if (!a.isInteger()) return coerceError(rt, a, "Integer");
        if (a == Value.fromInt(0)) return zeroDivision(rt);
        if (recv.isFixnum() and a.isFixnum()) return boxInt(rt, @divFloor(@as(i128, recv.toInt()), a.toInt()));
        return (try bignum.divmod(rt, recv, a)).q;
    }

    /// `div`: `/`, floored to an Integer even when the divisor is a Float.
    fn intDivInt(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (a.isFlonum()) {
            const d = a.flonumToDouble();
            if (d == 0) return zeroDivision(rt);
            return bignum.fromF64(rt, @floor(intToF64(recv) / d));
        }
        return intDiv(rt, recv, a);
    }

    fn intMod(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (a.isFlonum()) {
            const d = a.flonumToDouble();
            if (d == 0) return zeroDivision(rt);
            return newFloat(floatMod(intToF64(recv), d));
        }
        if (!a.isInteger()) return coerceError(rt, a, "Integer");
        if (a == Value.fromInt(0)) return zeroDivision(rt);
        if (recv.isFixnum() and a.isFixnum()) return Value.fromInt(@mod(recv.toInt(), a.toInt()));
        return (try bignum.divmod(rt, recv, a)).r;
    }

    fn intDivmod(rt: *Runtime, recv: Value, a: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        if (a.isFlonum()) {
            const d = a.flonumToDouble();
            if (d == 0) return zeroDivision(rt);
            const qr = floatDivmod(intToF64(recv), d);
            const q = scope.holdRef(try bignum.fromF64(rt, qr.q));
            const r = scope.holdRef(try newFloat(qr.r));
            return pair(rt, q.get(), r.get());
        }
        if (!a.isInteger()) return coerceError(rt, a, "Integer");
        if (a == Value.fromInt(0)) return zeroDivision(rt);
        if (recv.isFixnum() and a.isFixnum()) {
            const x = recv.toInt();
            const y = a.toInt();
            const q = scope.holdRef(try boxInt(rt, @divFloor(@as(i128, x), y)));
            return pair(rt, q.get(), Value.fromInt(@mod(x, y)));
        }
        const qr = try bignum.divmod(rt, recv, a);
        const q = scope.holdRef(qr.q);
        const r = scope.holdRef(qr.r);
        return pair(rt, q.get(), r.get());
    }

    fn pair(rt: *Runtime, a: Value, b: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const ha = scope.holdRef(a);
        const hb = scope.holdRef(b);
        const out = scope.holdRef(try RArray.init(rt, 2, rt.cArray));
        try out.get().cast(RArray).push(rt, ha.get());
        try out.get().cast(RArray).push(rt, hb.get());
        return out.get();
    }

    /// `recv <=> a` for a numeric `a`, null when Float NaN makes them unordered.
    /// Anything else raises the way CRuby's relational operators do.
    fn intCompare(rt: *Runtime, recv: Value, a: Value) Error!?std.math.Order {
        if (recv.isFixnum() and a.isFixnum()) return std.math.order(recv.toInt(), a.toInt());
        if (a.isInteger()) return bignum.cmp(recv, a);
        if (a.isFlonum()) return bignum.cmpFloat(rt, recv, a.flonumToDouble());
        var buf: [128]u8 = undefined;
        return rt.raisef(rt.eArgumentError, "comparison of Integer with {s} failed: coercion was not possible", .{compar.describe(rt, &buf, a)});
    }

    fn intLt(rt: *Runtime, recv: Value, a: Value) Error!Value {
        return Value.fromBool((try intCompare(rt, recv, a) orelse return Value.qfalse) == .lt);
    }

    fn intGt(rt: *Runtime, recv: Value, a: Value) Error!Value {
        return Value.fromBool((try intCompare(rt, recv, a) orelse return Value.qfalse) == .gt);
    }

    fn intEq(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (recv.isFixnum() and a.isFixnum()) return Value.fromBool(recv == a);
        if (a.isInteger()) return Value.fromBool(bignum.cmp(recv, a) == .eq);
        if (a.isFlonum()) return Value.fromBool(try bignum.cmpFloat(rt, recv, a.flonumToDouble()) == .eq);
        return Value.qfalse;
    }

    /// Unlike `==`, a Float is never `eql?` to an Integer.
    fn intEqlP(_: *Runtime, recv: Value, a: Value) Error!Value {
        if (!a.isInteger()) return Value.qfalse;
        return Value.fromBool(recv == a or (recv.isBignum() and a.isBignum() and bignum.cmp(recv, a) == .eq));
    }

    /// A bignum by value, as `Hash` keys it; a Fixnum as `Object#hash` hashes any
    /// immediate.
    fn intHash(_: *Runtime, recv: Value) Error!Value {
        if (recv.isBignum()) return object.hashToFixnum(bignum.hash(recv));
        return object.hashToFixnum(object.mix64(recv.raw()));
    }

    fn intAnd(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (recv.isFixnum() and a.isFixnum()) return Value.fromInt(recv.toInt() & a.toInt());
        if (a.isInteger()) return bignum.bitOp(rt, recv, a, .@"and");
        return coerceError(rt, a, "Integer");
    }

    fn intOr(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (recv.isFixnum() and a.isFixnum()) return Value.fromInt(recv.toInt() | a.toInt());
        if (a.isInteger()) return bignum.bitOp(rt, recv, a, .@"or");
        return coerceError(rt, a, "Integer");
    }

    fn intXor(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (recv.isFixnum() and a.isFixnum()) return Value.fromInt(recv.toInt() ^ a.toInt());
        if (a.isInteger()) return bignum.bitOp(rt, recv, a, .xor);
        return coerceError(rt, a, "Integer");
    }

    fn intNot(rt: *Runtime, recv: Value) Error!Value {
        if (recv.isFixnum()) return Value.fromInt(~recv.toInt());
        return bignum.minus(rt, Value.fromInt(-1), recv);
    }

    fn intUminus(rt: *Runtime, recv: Value) Error!Value {
        if (recv.isFixnum()) return boxInt(rt, -@as(i128, recv.toInt()));
        return bignum.negate(rt, recv);
    }

    fn intLShift(rt: *Runtime, recv: Value, a: Value) Error!Value {
        return shift(rt, recv, a, true);
    }

    fn intRShift(rt: *Runtime, recv: Value, a: Value) Error!Value {
        return shift(rt, recv, a, false);
    }

    fn shift(rt: *Runtime, recv: Value, a: Value, left_in: bool) Error!Value {
        var left = left_in;
        // A width past any Fixnum: no shift right leaves anything but the sign, and
        // no shift left could be held in memory.
        if (a.isBignum()) {
            if (a.cast(RBignum).isNegative()) left = !left;
            if (recv == Value.fromInt(0)) return recv;
            if (left) return error.OutOfMemory;
            return Value.fromInt(if (isNegative(recv)) -1 else 0);
        }
        var width = try shiftWidth(rt, a);
        if (width < 0) {
            left = !left;
            width = -width;
        }
        const n: usize = @intCast(width);
        if (recv.isFixnum()) {
            const val = recv.toInt();
            if (val == 0) return recv;
            if (!left) return Value.fromInt(if (n >= 63) (if (val < 0) -1 else 0) else val >> @intCast(n));
            // `val` is under 2^62, so a width under 63 still fits the i128.
            if (n < 63) return boxInt(rt, @as(i128, val) << @intCast(n));
        }
        return if (left) bignum.lshift(rt, recv, n) else bignum.rshift(rt, recv, n);
    }

    fn intPow(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (a.isFlonum()) return newFloat(std.math.pow(f64, intToF64(recv), a.flonumToDouble()));
        if (!a.isInteger()) return coerceError(rt, a, "Integer");

        // A magnitude of 1 or 0 never grows, whatever the exponent.
        if (recv == Value.fromInt(0)) return Value.fromInt(if (a == Value.fromInt(0)) 1 else 0);
        if (recv == Value.fromInt(1)) return Value.fromInt(1);
        if (recv == Value.fromInt(-1)) return Value.fromInt(if (try isEven(rt, a)) 1 else -1);

        // CRuby answers a Rational here (`2 ** -1` is `(1/2)`); there is no Rational yet.
        if (isNegative(a)) return error.NotImplemented;
        if (a.isBignum()) return rt.raiseWith(rt.eArgumentError, "exponent is too large");
        const exp: u64 = @intCast(a.toInt());

        if (recv.isFixnum()) {
            var acc: i128 = 1;
            var n = exp;
            while (n > 0) : (n -= 1) {
                const prod, const overflow = @mulWithOverflow(acc, recv.toInt());
                if (overflow != 0) break;
                acc = prod;
            } else return boxInt(rt, acc);
        }
        return bignum.pow(rt, recv, exp);
    }

    fn isEven(rt: *Runtime, v: Value) Error!bool {
        return (try intAnd(rt, v, Value.fromInt(1))) == Value.fromInt(0);
    }

    fn isNegative(v: Value) bool {
        return if (v.isFixnum()) v.toInt() < 0 else v.cast(RBignum).isNegative();
    }

    fn intToF(_: *Runtime, recv: Value) Error!Value {
        return newFloat(intToF64(recv));
    }

    pub fn builtinInt2Str(rt: *Runtime, recv: Value, base_arg: Value) Error!Value {
        const base = try shiftWidth(rt, base_arg);
        if (base < 2 or base > 36) return rt.raisef(rt.eArgumentError, "invalid radix {d}", .{base});
        return intString(rt, recv, @intCast(base));
    }

    fn intString(rt: *Runtime, recv: Value, base: u8) Error!Value {
        if (recv.isFixnum()) {
            var buf: [66]u8 = undefined;
            const n = recv.toInt();
            var len: usize = 0;
            if (n < 0) {
                buf[0] = '-';
                len = 1;
            }
            len += std.fmt.printInt(buf[len..], @abs(n), base, .lower, .{});
            return rt.newString(buf[0..len]);
        }
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(rt.mem);
        if (recv.cast(RBignum).isNegative()) try out.append(rt.mem, '-');
        try bignum.appendMagnitude(rt.mem, &out, recv, base, .lower);
        return rt.newString(out.items);
    }

    fn intBitLength(rt: *Runtime, recv: Value) Error!Value {
        if (recv.isFixnum()) {
            const n = recv.toInt();
            const m: u64 = @bitCast(if (n < 0) ~n else n);
            return Value.fromInt(64 - @clz(m));
        }
        return Value.fromInt(@intCast(try bignum.bitLength(rt, recv)));
    }

    /// A shift width or radix. CRuby converts with `rb_to_int`, so a Float truncates
    /// toward zero; `to_int` on any other object is not honored here yet.
    fn shiftWidth(rt: *Runtime, a: Value) Error!i64 {
        if (a.isFixnum()) return a.toInt();
        if (a.isFlonum()) {
            // A flonum is always finite, and nothing that size could be held anyway.
            const d = @trunc(a.flonumToDouble());
            if (@abs(d) >= 0x1p62) return error.OutOfMemory;
            return @intFromFloat(d);
        }
        return conversionError(rt, a);
    }

    fn zeroDivision(rt: *Runtime) Error {
        return rt.raiseWith(rt.eZeroDivisionError, "divided by 0");
    }

    /// The `rb_to_int` failure, which names `nil`, `true` and `false` by value
    /// rather than by class.
    fn conversionError(rt: *Runtime, arg: Value) Error {
        const name = if (arg.isNil())
            "nil"
        else if (arg.isTrue())
            "true"
        else if (arg.isFalse())
            "false"
        else
            rt.nameOfClassOf(arg);
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{name});
    }

    // ---- Float ----
    //
    // The receiver is always a Float; any numeric argument (Fixnum or Float) is
    // taken as a double, and the result is a Float.

    fn floatPlus(rt: *Runtime, recv: Value, a: Value) Error!Value {
        return newFloat(recv.flonumToDouble() + (try argToF64(rt, a)));
    }

    fn floatMinus(rt: *Runtime, recv: Value, a: Value) Error!Value {
        return newFloat(recv.flonumToDouble() - (try argToF64(rt, a)));
    }

    fn floatMul(rt: *Runtime, recv: Value, a: Value) Error!Value {
        return newFloat(recv.flonumToDouble() * (try argToF64(rt, a)));
    }

    fn floatDiv(rt: *Runtime, recv: Value, a: Value) Error!Value {
        return newFloat(recv.flonumToDouble() / (try argToF64(rt, a)));
    }

    fn floatEq(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (a.isFlonum()) return Value.fromBool(recv.flonumToDouble() == a.flonumToDouble());
        if (a.isInteger()) return Value.fromBool(try bignum.cmpFloat(rt, a, recv.flonumToDouble()) == .eq);
        return Value.qfalse;
    }

    // Against an Integer, exactly, from the Integer's side: `d < i` is `i > d`.
    fn floatLt(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (a.isInteger()) return Value.fromBool(try bignum.cmpFloat(rt, a, recv.flonumToDouble()) == .gt);
        return Value.fromBool(recv.flonumToDouble() < (try argToF64(rt, a)));
    }

    fn floatGt(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (a.isInteger()) return Value.fromBool(try bignum.cmpFloat(rt, a, recv.flonumToDouble()) == .lt);
        return Value.fromBool(recv.flonumToDouble() > (try argToF64(rt, a)));
    }

    /// CRuby answers a Complex for a negative base raised to a fractional power
    /// (`(-8.0) ** (1.0/3)`); `pow` gives NaN there, which no flonum can hold, so it
    /// arrives at `newFloat`'s seam instead.
    fn floatPow(rt: *Runtime, recv: Value, a: Value) Error!Value {
        return newFloat(std.math.pow(f64, recv.flonumToDouble(), try argToF64(rt, a)));
    }

    fn floatToS(rt: *Runtime, recv: Value) Error!Value {
        // `newString` copies, so the stack buffer is fine to hand it.
        var buf: [66]u8 = undefined;
        return rt.newString(formatFloat(&buf, recv.flonumToDouble()));
    }

    /// Ruby's Float#to_s: the shortest round-tripping decimal, always with a decimal
    /// point (`1.0`, not `1`).
    pub fn formatFloat(buf: *[66]u8, d: f64) []const u8 {
        const s = std.fmt.bufPrint(buf[0..64], "{d}", .{d}) catch unreachable;
        if (std.mem.indexOfAny(u8, s, ".eEni") == null) {
            buf[s.len] = '.';
            buf[s.len + 1] = '0';
            return buf[0 .. s.len + 2];
        }
        return s;
    }

    fn floatToI(rt: *Runtime, recv: Value) Error!Value {
        // A flonum is always finite, so there is no Infinity or NaN to refuse.
        return bignum.fromF64(rt, recv.flonumToDouble());
    }

    // ---- shared numeric helpers ----

    fn intToF64(v: Value) f64 {
        return if (v.isFixnum()) @floatFromInt(v.toInt()) else bignum.toF64(v);
    }

    /// A numeric argument as a double, or a coercion `TypeError`.
    fn argToF64(rt: *Runtime, arg: Value) Error!f64 {
        if (arg.isInteger()) return intToF64(arg);
        if (arg.isFlonum()) return arg.flonumToDouble();
        return coerceError(rt, arg, "Float");
    }

    /// Ruby's `%` on doubles, CRuby's `flo_mod`: the result takes the divisor's sign.
    fn floatMod(x: f64, y: f64) f64 {
        const r = @rem(x, y);
        return if (r != 0 and (r < 0) != (y < 0)) r + y else r;
    }

    /// CRuby's `flodivmod`.
    fn floatDivmod(x: f64, y: f64) struct { q: f64, r: f64 } {
        var r = @rem(x, y);
        var q = if (std.math.isInf(x) and !std.math.isInf(y)) x else (x - r) / y;
        if (y * r < 0) {
            r += y;
            q -= 1;
        }
        return .{ .q = @round(q), .r = r };
    }

    fn coerceError(rt: *Runtime, arg: Value, comptime into: []const u8) Error {
        var buf: [128]u8 = undefined;
        return rt.raisef(rt.eTypeError, "{s} can't be coerced into " ++ into, .{compar.describe(rt, &buf, arg)});
    }

    /// An integer result as a Fixnum, or a bignum once it outgrows one.
    pub fn boxInt(rt: *Runtime, x: i128) Error!Value {
        return RBignum.fromI128(rt, x);
    }

    /// A Float result. Falls back to `NotImplemented` for magnitudes outside the
    /// immediate flonum band (very large/small, and Infinity/NaN) — the seam
    /// where a boxed `RFloat` will slot in.
    pub fn newFloat(d: f64) Error!Value {
        return Value.flonumFromDouble(d) orelse error.NotImplemented;
    }
};
