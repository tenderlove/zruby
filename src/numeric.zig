const std = @import("std");
const Value = @import("value.zig").Value;
const RBignum = @import("bignum.zig").RBignum;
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
        try rt.defineMethod(rt.cInteger, "==", intEq);
        try rt.defineMethod(rt.cInteger, "<", intLt);
        try rt.defineMethod(rt.cInteger, ">", intGt);
        try rt.defineMethod(rt.cInteger, "<<", intLShift);
        try rt.defineMethod(rt.cInteger, "&", intAnd);
        try rt.defineMethod(rt.cInteger, "|", intOr);
        try rt.defineMethod(rt.cInteger, "**", intPow);
        try rt.defineMethod(rt.cInteger, "to_f", intToF);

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
    // The receiver is always a Fixnum (dispatch guarantees it). A Fixnum argument
    // stays on the integer path; a Float argument promotes the whole operation to
    // Float, the way `Integer#coerce` does in Ruby.

    fn intPlus(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (recv.isBignum()) return error.NotImplemented; // bignum arithmetic is not here yet
        if (a.isFixnum()) return boxInt(rt, @as(i128, recv.toInt()) + a.toInt());
        if (a.isFlonum()) return newFloat(intToF64(recv) + a.flonumToDouble());
        return coerceError(rt, a, "Integer");
    }

    fn intMinus(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (recv.isBignum()) return error.NotImplemented; // bignum arithmetic is not here yet
        if (a.isFixnum()) return boxInt(rt, @as(i128, recv.toInt()) - a.toInt());
        if (a.isFlonum()) return newFloat(intToF64(recv) - a.flonumToDouble());
        return coerceError(rt, a, "Integer");
    }

    fn intMul(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (recv.isBignum()) return error.NotImplemented; // bignum arithmetic is not here yet
        if (a.isFixnum()) return boxInt(rt, @as(i128, recv.toInt()) * a.toInt());
        if (a.isFlonum()) return newFloat(intToF64(recv) * a.flonumToDouble());
        return coerceError(rt, a, "Integer");
    }

    fn intDiv(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (recv.isBignum()) return error.NotImplemented; // bignum arithmetic is not here yet
        if (a.isFlonum()) return newFloat(intToF64(recv) / a.flonumToDouble());
        if (a.isFixnum()) {
            const b = a.toInt();
            if (b == 0) return error.NotImplemented; // ZeroDivisionError once it exists
            // Ruby integer division floors toward negative infinity.
            return boxInt(rt, @divFloor(@as(i128, recv.toInt()), b));
        }
        return coerceError(rt, a, "Integer");
    }

    fn intEq(_: *Runtime, recv: Value, a: Value) Error!Value {
        if (recv.isBignum()) return error.NotImplemented; // bignum arithmetic is not here yet
        if (a.isFixnum()) return Value.fromBool(recv.toInt() == a.toInt());
        if (a.isFlonum()) return Value.fromBool(intToF64(recv) == a.flonumToDouble());
        return Value.qfalse;
    }

    fn intLt(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (recv.isBignum()) return error.NotImplemented; // bignum arithmetic is not here yet
        if (a.isFixnum()) return Value.fromBool(recv.toInt() < a.toInt());
        if (a.isFlonum()) return Value.fromBool(intToF64(recv) < a.flonumToDouble());
        return coerceError(rt, a, "Integer");
    }

    fn intGt(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (recv.isBignum()) return error.NotImplemented; // bignum arithmetic is not here yet
        if (a.isFixnum()) return Value.fromBool(recv.toInt() > a.toInt());
        if (a.isFlonum()) return Value.fromBool(intToF64(recv) > a.flonumToDouble());
        return coerceError(rt, a, "Integer");
    }

    fn intAnd(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (recv.isBignum()) return error.NotImplemented; // bignum arithmetic is not here yet
        if (!a.isFixnum()) return coerceError(rt, a, "Integer");
        return Value.fromInt(recv.toInt() & a.toInt());
    }

    fn intOr(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (recv.isBignum()) return error.NotImplemented; // bignum arithmetic is not here yet
        if (!a.isFixnum()) return coerceError(rt, a, "Integer");
        return Value.fromInt(recv.toInt() | a.toInt());
    }

    fn intLShift(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (recv.isBignum()) return error.NotImplemented; // bignum arithmetic is not here yet
        const width = try shiftWidth(rt, a);
        const val = recv.toInt();

        // Zero shifts to zero at any width, including ones no result could hold.
        if (val == 0) return Value.fromInt(0);

        if (width < 0) {
            // A Fixnum is 63 bits, so a wider right shift is all sign bit by then.
            // Written as a comparison rather than a negation: `-width` overflows.
            if (width <= -63) return Value.fromInt(if (val < 0) -1 else 0);
            return Value.fromInt(val >> @intCast(-width));
        }

        // `val` is under 2^62, so a width under 63 still fits the i128; past that
        // the bignum is built shifted.
        if (width >= 63) return RBignum.fromShifted(rt, val, @intCast(width));
        return boxInt(rt, @as(i128, val) << @intCast(width));
    }

    fn intPow(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (recv.isBignum()) return error.NotImplemented; // bignum arithmetic is not here yet
        if (a.isFlonum()) return newFloat(std.math.pow(f64, intToF64(recv), a.flonumToDouble()));
        if (!a.isFixnum()) return coerceError(rt, a, "Integer");

        const exp = a.toInt();
        // CRuby answers a Rational here (`2 ** -1` is `(1/2)`). ZRuby has no Rational,
        // so this is a seam like `boxInt`'s rather than an answer.
        if (exp < 0) return error.NotImplemented;

        // A magnitude of 1 or 0 never grows, so the loop below would spin through a
        // huge exponent without ever overflowing out of it. Every other base outgrows
        // a Fixnum within 63 multiplications.
        const base = recv.toInt();
        if (base == 0) return Value.fromInt(if (exp == 0) 1 else 0);
        if (base == 1) return Value.fromInt(1);
        if (base == -1) return Value.fromInt(if (@rem(exp, 2) == 0) 1 else -1);

        var acc: i128 = 1;
        var n = exp;
        while (n > 0) : (n -= 1) {
            // Past an i128 this needs bignum multiplication, which is not here yet.
            const prod, const overflow = @mulWithOverflow(acc, base);
            if (overflow != 0) return error.NotImplemented;
            acc = prod;
        }
        return boxInt(rt, acc);
    }

    fn intToF(_: *Runtime, recv: Value) Error!Value {
        if (recv.isBignum()) return error.NotImplemented; // bignum arithmetic is not here yet
        return newFloat(intToF64(recv));
    }

    /// A shift width. CRuby converts with `rb_to_int`, so a Float truncates toward
    /// zero; `to_int` on any other object is not honored here yet.
    fn shiftWidth(rt: *Runtime, a: Value) Error!i64 {
        if (a.isFixnum()) return a.toInt();
        if (a.isFlonum()) {
            // A flonum is always finite, and every width past 63 gets the same
            // answer whatever its exact value, so clamping keeps the cast in range.
            const d = @trunc(a.flonumToDouble());
            if (d >= 63) return 63;
            if (d <= -63) return -63;
            return @intFromFloat(d);
        }
        return conversionError(rt, a);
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

    fn floatEq(_: *Runtime, recv: Value, a: Value) Error!Value {
        if (a.isFlonum()) return Value.fromBool(recv.flonumToDouble() == a.flonumToDouble());
        if (a.isFixnum()) return Value.fromBool(recv.flonumToDouble() == intToF64(a));
        return Value.qfalse;
    }

    fn floatLt(rt: *Runtime, recv: Value, a: Value) Error!Value {
        return Value.fromBool(recv.flonumToDouble() < (try argToF64(rt, a)));
    }

    fn floatGt(rt: *Runtime, recv: Value, a: Value) Error!Value {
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

    fn floatToI(_: *Runtime, recv: Value) Error!Value {
        const d = @trunc(recv.flonumToDouble());
        // 2^62 is exact as a double while `FIXNUM_MAX` (2^62 - 1) is not, so the
        // bound is written half-open around `FIXNUM_MIN`, which is exact.
        const limit = -@as(f64, @floatFromInt(Value.FIXNUM_MIN));
        if (d < -limit or d >= limit) return error.NotImplemented;
        return Value.fromInt(@intFromFloat(d));
    }

    // ---- shared numeric helpers ----

    fn intToF64(v: Value) f64 {
        return @floatFromInt(v.toInt());
    }

    /// A numeric argument as a double, or a coercion `TypeError`.
    fn argToF64(rt: *Runtime, arg: Value) Error!f64 {
        if (arg.isFixnum()) return intToF64(arg);
        if (arg.isFlonum()) return arg.flonumToDouble();
        return coerceError(rt, arg, "Float");
    }

    fn coerceError(rt: *Runtime, arg: Value, comptime into: []const u8) Error {
        return rt.raisef(rt.eTypeError, "{s} can't be coerced into " ++ into, .{rt.nameOfClassOf(arg)});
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
