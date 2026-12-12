const std = @import("std");
const builtin = @import("builtin");
const Value = @import("value.zig").Value;
const bignum = @import("bignum.zig");
const RBignum = bignum.RBignum;
const RArray = @import("array.zig").RArray;
const object = @import("object.zig");
const compar = @import("compar.zig");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Process = @import("process.zig").Process;
const RString = @import("string.zig").RString;
const encoding = @import("encoding.zig");
const testing = std.testing;

/// The C library's `pow`, which is what CRuby uses: `std.math.pow` can be an ulp or
/// two off (`10.0 ** 300` came out `1.0000000000000006e+300`).
extern "c" fn pow(x: f64, y: f64) f64;

/// `cos(pi * x)` and `sin(pi * x)`: Darwin's libm has exact ones (`cospi(1.0/3)` is
/// 0.5), and elsewhere it's the plain product, as in CRuby. Not in Zig's std.
fn cospi(x: f64) f64 {
    if (comptime builtin.os.tag.isDarwin()) return struct {
        extern "c" fn __cospi(f64) f64;
    }.__cospi(x);
    return @cos(std.math.pi * x);
}

fn sinpi(x: f64) f64 {
    if (comptime builtin.os.tag.isDarwin()) return struct {
        extern "c" fn __sinpi(f64) f64;
    }.__sinpi(x);
    return @sin(std.math.pi * x);
}

/// Native methods for the `Numeric` tower: `Integer` and `Float`.
pub const RNumeric = struct {
    /// Register the built-in `Integer` and `Float` methods. Called from
    /// `Runtime.bootstrap` once those classes exist.
    pub fn initialize(rt: *Runtime) !void {
        try rt.defineFrozenMethod(rt.cInteger, "+", intPlus);
        try rt.defineFrozenMethod(rt.cInteger, "-", intMinus);
        try rt.defineFrozenMethod(rt.cInteger, "*", intMul);
        try rt.defineFrozenMethod(rt.cInteger, "/", intDiv);
        try rt.defineFrozenMethod(rt.cInteger, "%", intMod);
        try rt.defineFrozenMethod(rt.cInteger, "==", intEq);
        try rt.defineFrozenMethod(rt.cInteger, "hash", intHash);
        try rt.defineFrozenMethod(rt.cInteger, "<", intLt);
        try rt.defineFrozenMethod(rt.cInteger, ">", intGt);
        try rt.defineFrozenMethod(rt.cInteger, "<<", intLShift);
        try rt.defineFrozenMethod(rt.cInteger, "&", intAnd);
        try rt.defineFrozenMethod(rt.cInteger, "|", intOr);
        try rt.defineFrozenMethod(rt.cInteger, "^", intXor);
        try rt.defineFrozenMethod(rt.cInteger, "**", intPow);
        try rt.defineFrozenMethod(rt.cInteger, "to_f", intToF);
        try rt.defineFrozenMethod(rt.cInteger, "bit_length", intBitLength);
        try rt.defineFrozenMethod(rt.cInteger, "bit_count", intBitCount);
        try rt.defineFrozenMethod(rt.cInteger, "chr", intChr);

        try rt.defineFrozenMethod(rt.cFloat, "+", floatPlus);
        try rt.defineFrozenMethod(rt.cFloat, "-", floatMinus);
        try rt.defineFrozenMethod(rt.cFloat, "*", floatMul);
        try rt.defineFrozenMethod(rt.cFloat, "/", floatDiv);
        try rt.defineFrozenMethod(rt.cFloat, "==", floatEq);
        try rt.defineFrozenMethod(rt.cFloat, "<", floatLt);
        try rt.defineFrozenMethod(rt.cFloat, ">", floatGt);
        try rt.defineFrozenMethod(rt.cFloat, "**", floatPow);
        try rt.defineFrozenMethod(rt.cFloat, "to_s", floatToS);
        try rt.defineFrozenMethod(rt.cFloat, "to_i", floatToI);
        try rt.defineFrozenMethod(rt.cFloat, ">=", floatGe);
        try rt.defineFrozenMethod(rt.cFloat, "<=", floatLe);
        try rt.defineFrozenMethod(rt.cFloat, "%", floatModOp);
        try rt.defineFrozenMethod(rt.cFloat, "modulo", floatModOp);
        try rt.defineFrozenMethod(rt.cFloat, "-@", floatNeg);
        try rt.defineFrozenMethod(rt.cFloat, "abs", floatAbs);
        try rt.defineFrozenMethod(rt.cFloat, "magnitude", floatAbs);
        try rt.defineFrozenMethod(rt.cFloat, "next_float", floatNext);
        try rt.defineFrozenMethod(rt.cFloat, "prev_float", floatPrev);
        try rt.defineFrozenMethod(rt.cFloat, "nan?", floatNanP);
        try rt.defineFrozenMethod(rt.cFloat, "infinite?", floatInfiniteP);
        try rt.defineFrozenMethod(rt.cFloat, "finite?", floatFiniteP);
        try rt.defineFrozenMethod(rt.cFloat, "hash", floatHashM);
        try rt.defineFrozenMethod(rt.cFloat, "eql?", floatEql);
    }

    // ---- Integer ----
    //
    // The receiver is a Fixnum or a bignum. Two Fixnums stay on the machine-word
    // path; any bignum goes through `bignum.zig`; a Float argument promotes the
    // whole operation to Float, the way `Integer#coerce` does in Ruby.

    pub fn intPlus(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (recv.isFixnum() and a.isFixnum()) return boxInt(rt, @as(i128, recv.toInt()) + a.toInt());
        if (a.isInteger()) return bignum.plus(rt, recv, a);
        if (a.isFloat()) return newFloat(rt, intToF64(recv) + a.floatValue());
        return coerceBin(rt, recv, a, "+", "Integer");
    }

    pub fn intMinus(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (recv.isFixnum() and a.isFixnum()) return boxInt(rt, @as(i128, recv.toInt()) - a.toInt());
        if (a.isInteger()) return bignum.minus(rt, recv, a);
        if (a.isFloat()) return newFloat(rt, intToF64(recv) - a.floatValue());
        return coerceBin(rt, recv, a, "-", "Integer");
    }

    pub fn intMul(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (recv.isFixnum() and a.isFixnum()) return boxInt(rt, @as(i128, recv.toInt()) * a.toInt());
        if (a.isInteger()) return bignum.mul(rt, recv, a);
        if (a.isFloat()) return newFloat(rt, intToF64(recv) * a.floatValue());
        return coerceBin(rt, recv, a, "*", "Integer");
    }

    pub fn intDiv(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (a.isFloat()) return newFloat(rt, intToF64(recv) / a.floatValue());
        if (!a.isInteger()) return coerceBin(rt, recv, a, "/", "Integer");
        if (a == Value.fromInt(0)) return zeroDivision(rt);
        if (recv.isFixnum() and a.isFixnum()) return boxInt(rt, @divFloor(@as(i128, recv.toInt()), a.toInt()));
        return (try bignum.divmod(rt, recv, a)).q;
    }

    fn intMod(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (a.isFloat()) {
            return newFloat(rt, try floatMod(rt, intToF64(recv), a.floatValue()));
        }
        if (!a.isInteger()) return coerceBin(rt, recv, a, "%", "Integer");
        if (a == Value.fromInt(0)) return zeroDivision(rt);
        if (recv.isFixnum() and a.isFixnum()) return Value.fromInt(@mod(recv.toInt(), a.toInt()));
        return (try bignum.divmod(rt, recv, a)).r;
    }

    /// `recv <=> a` for an Integer or Float `a`, null when Float NaN makes them
    /// unordered.
    fn intCompare(rt: *Runtime, recv: Value, a: Value) Error!?std.math.Order {
        if (recv.isFixnum() and a.isFixnum()) return std.math.order(recv.toInt(), a.toInt());
        if (a.isInteger()) return bignum.cmp(recv, a);
        return bignum.cmpFloat(rt, recv, a.floatValue());
    }

    /// `a <=> b` for two Integers or Floats, null when they are unordered.
    pub fn compare(rt: *Runtime, a: Value, b: Value) Error!?std.math.Order {
        if (a.isInteger()) return intCompare(rt, a, b);
        if (b.isInteger()) return if (try bignum.cmpFloat(rt, b, a.floatValue())) |o| o.invert() else null;
        const x = a.floatValue();
        const y = b.floatValue();
        if (std.math.isNan(x) or std.math.isNan(y)) return null;
        return std.math.order(x, y);
    }

    fn intLt(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (!isReal(a)) return coerceRelop(rt, recv, a, "<", "Integer");
        return Value.fromBool((try intCompare(rt, recv, a) orelse return Value.qfalse) == .lt);
    }

    fn intGt(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (!isReal(a)) return coerceRelop(rt, recv, a, ">", "Integer");
        return Value.fromBool((try intCompare(rt, recv, a) orelse return Value.qfalse) == .gt);
    }

    fn intEq(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (recv.isFixnum() and a.isFixnum()) return Value.fromBool(recv == a);
        if (a.isInteger()) return Value.fromBool(bignum.cmp(recv, a) == .eq);
        if (a.isFloat()) return Value.fromBool(try bignum.cmpFloat(rt, recv, a.floatValue()) == .eq);
        return reverseEq(rt, recv, a);
    }

    /// A bignum by value, as `Hash` keys it; a Fixnum as `Object#hash` hashes any
    /// immediate.
    fn intHash(_: *Runtime, recv: Value) Error!Value {
        if (recv.isBignum()) return object.hashToFixnum(bignum.hash(recv));
        return object.hashToFixnum(object.immediateHash(recv.raw()));
    }

    fn intAnd(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (recv.isFixnum() and a.isFixnum()) return Value.fromInt(recv.toInt() & a.toInt());
        if (a.isInteger()) return bignum.bitOp(rt, recv, a, .@"and");
        return coerceBit(rt, recv, a, "&");
    }

    fn intOr(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (recv.isFixnum() and a.isFixnum()) return Value.fromInt(recv.toInt() | a.toInt());
        if (a.isInteger()) return bignum.bitOp(rt, recv, a, .@"or");
        return coerceBit(rt, recv, a, "|");
    }

    fn intXor(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (recv.isFixnum() and a.isFixnum()) return Value.fromInt(recv.toInt() ^ a.toInt());
        if (a.isInteger()) return bignum.bitOp(rt, recv, a, .xor);
        return coerceBit(rt, recv, a, "^");
    }

    fn intLShift(rt: *Runtime, recv: Value, a: Value) Error!Value {
        return shift(rt, recv, a, true);
    }

    fn shift(rt: *Runtime, recv_in: Value, a_in: Value, left_in: bool) Error!Value {
        var left = left_in;
        const scope = rt.newScope();
        defer scope.release();
        const held = scope.holdRef(recv_in);
        const a = if (a_in.isFixnum()) a_in else try toInteger(rt, a_in);
        const recv = held.get();
        // A width past any Fixnum: no shift right leaves anything but the sign, and
        // no shift left could be held in memory.
        if (a.isBignum()) {
            if (a.cast(RBignum).isNegative()) left = !left;
            if (recv == Value.fromInt(0)) return recv;
            if (left) return shiftTooBig(rt);
            return Value.fromInt(if (isNegative(recv)) -1 else 0);
        }
        var width = a.toInt();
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
        if (!left) return bignum.rshift(rt, recv, n);
        // Half a gigabyte of digits; refused up front rather than allocated.
        if (n >= 1 << 32) return shiftTooBig(rt);
        return bignum.lshift(rt, recv, n);
    }

    fn shiftTooBig(rt: *Runtime) Error {
        return rt.raiseWith(rt.eRangeError, "shift width too big");
    }

    fn intPow(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (a.isFloat()) return powFloat(rt, intToF64(recv), a.floatValue());
        if (!a.isInteger()) return coerceBin(rt, recv, a, "**", "Integer");

        // In CRuby's `fix_pow` order: 1 and -1 stay Integers even under a negative
        // exponent, and anything else goes to `Rational#**` (`2 ** -1` is `(1/2)`),
        // which raises for `0 ** -1`.
        if (recv == Value.fromInt(1)) return Value.fromInt(1);
        if (recv == Value.fromInt(-1)) return Value.fromInt(if (try isEven(rt, a)) 1 else -1);
        if (isNegative(a)) {
            // A bignum exponent has to survive the Rational's allocation.
            const scope = rt.newScope();
            defer scope.release();
            const exp = scope.holdRef(a);
            const base = try builtinRationalRaw(rt, recv, Value.fromInt(1));
            return rt.funcall(base, try rt.intern("**"), &.{exp.get()});
        }
        if (recv == Value.fromInt(0)) return Value.fromInt(if (a == Value.fromInt(0)) 1 else 0);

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

    fn intToF(rt: *Runtime, recv: Value) Error!Value {
        return newFloat(rt, intToF64(recv));
    }

    /// `Primitive.rb_float_round(f, ndigits, mode)` for a nonzero `f` and `ndigits >= 0`,
    /// finite unless `ndigits` is 0. `mode` is 0 (half up), 1 (half even) or 2 (half
    /// down). Returns nil when the digits are past what a power of ten can scale
    /// exactly, for the caller to round through a Rational.
    pub fn builtinFloatRound(rt: *Runtime, f: Value, nd: Value, mode_v: Value) Error!Value {
        const x = f.floatValue();
        const ndigits = nd.toInt();
        const mode = mode_v.toInt();
        if (ndigits == 0) return newFloat(rt, roundHalf(mode, x, 1.0));

        // A double carries `dbl_dig + 2` significant digits at most; past them,
        // `x * 10**ndigits` is already whole.
        const dbl_dig = 15;
        const binexp = std.math.frexp(x).exponent;
        if (ndigits >= dbl_dig + 2 - (if (binexp > 0) @divTrunc(binexp, 4) else @divTrunc(binexp, 3) - 1)) return f;
        if (ndigits < -(if (binexp > 0) @divTrunc(binexp, 3) + 1 else @divTrunc(binexp, 4))) return newFloat(rt, 0.0);
        if (ndigits >= dbl_dig) return Value.qnil;
        const s = std.math.pow(f64, 10, @floatFromInt(ndigits));
        return newFloat(rt, roundHalf(mode, x, s) / s);
    }

    /// `x * s` rounded to a whole number, with the halfway check made against `x`
    /// rather than the inexact product.
    fn roundHalf(mode: i64, x: f64, s: f64) f64 {
        return switch (mode) {
            1 => roundHalfEven(x, s),
            2 => blk: {
                var r = @round(x * s);
                if (x > 0) {
                    if ((r - 0.5) / s >= x) r -= 1;
                } else {
                    if ((r + 0.5) / s <= x) r += 1;
                }
                break :blk r;
            },
            else => blk: {
                var r = @round(x * s);
                if (s == 1.0) break :blk r;
                if (x > 0) {
                    if ((r + 0.5) / s <= x) r += 1;
                } else {
                    if ((r - 0.5) / s >= x) r -= 1;
                }
                break :blk r;
            },
        };
    }

    fn roundHalfEven(x: f64, s: f64) f64 {
        const parts = std.math.modf(x);
        const us = parts.ipart * s;
        const vs = parts.fpart * s;
        var r: f64 = 0;
        if (x > 0.0) {
            const f = @floor(vs);
            const uf = us + f;
            const d = vs - f;
            r = f + if (d > 0.5) 1.0 else if (d == 0.5 or (uf + 0.5) / s <= x) @rem(uf, 2.0) else 0.0;
        } else if (x < 0.0) {
            const f = @ceil(vs);
            const uf = us + f;
            const d = f - vs;
            r = f - if (d > 0.5) 1.0 else if (d == 0.5 or (uf - 0.5) / s >= x) @rem(-uf, 2.0) else 0.0;
        }
        return us + r;
    }

    /// `Primitive.rb_float_ldexp(f, e)` -> `f * 2**e`, rounded once.
    pub fn builtinFloatLdexp(rt: *Runtime, f: Value, e: Value) Error!Value {
        const exp = std.math.clamp(e.toInt(), -4096, 4096);
        return newFloat(rt, std.math.ldexp(realToF64(f), @intCast(exp)));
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

    fn intBitCount(rt: *Runtime, recv: Value) Error!Value {
        if (isNegative(recv)) return rt.raiseWith(rt.eArgumentError, "bit_count is undefined for negative integers");
        if (recv.isFixnum()) return Value.fromInt(@popCount(@as(u64, @intCast(recv.toInt()))));
        var n: i64 = 0;
        for (recv.cast(RBignum).digits()) |d| n += @popCount(d);
        return Value.fromInt(n);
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
        if (a.isFloat()) {
            // A flonum is always finite, and nothing that size could be held anyway.
            const d = @trunc(a.floatValue());
            if (@abs(d) >= 0x1p62) return error.OutOfMemory;
            return @intFromFloat(d);
        }
        return conversionError(rt, a);
    }

    fn zeroDivision(rt: *Runtime) Error {
        return rt.raiseWith(rt.eZeroDivisionError, "divided by 0");
    }

    fn bignumToLong(rt: *Runtime, v: Value) Error!i64 {
        const big = v.cast(RBignum);
        const ds = big.digits();
        const limit: u64 = if (big.isNegative()) 1 << 63 else std.math.maxInt(i64);
        if (ds.len == 1 and ds[0] <= limit) {
            return if (big.isNegative()) @bitCast(0 -% ds[0]) else @intCast(ds[0]);
        }
        return rt.raiseWith(rt.eRangeError, "bignum too big to convert into 'long'");
    }

    pub fn toLong(rt: *Runtime, v: Value) Error!i64 {
        if (v.isFixnum()) return v.toInt();
        if (v.isBignum()) return bignumToLong(rt, v);
        if (v.isFloat()) {
            const d = @trunc(v.floatValue());
            if (d >= -0x1p63 and d < 0x1p63) return @intFromFloat(d);
            var buf: [66]u8 = undefined;
            return rt.raisef(rt.eRangeError, "float {s} out of range of integer", .{formatFloat(&buf, v.floatValue())});
        }
        const scope = rt.newScope();
        defer scope.release();
        const held = scope.holdRef(v);
        const id_to_int = try rt.intern("to_int");
        if (try @import("object.zig").RObject.checkRespondTo(rt, held.get(), Value.fromSymbolId(id_to_int))) {
            const converted = try rt.dispatch(id_to_int, held.get(), &.{});
            if (converted.isFixnum()) return converted.toInt();
            if (converted.isBignum()) return bignumToLong(rt, converted);
            return rt.raisef(rt.eTypeError, "can't convert {s} into Integer ({s}#to_int gives {s})", .{
                rt.nameOfClassOf(held.get()),
                rt.nameOfClassOf(held.get()),
                rt.nameOfClassOf(converted),
            });
        }
        return conversionError(rt, held.get());
    }

    /// `rb_to_int`: an Integer as it is, a Float truncated, anything else through
    /// `to_int`, which must return an Integer.
    pub fn toInteger(rt: *Runtime, v: Value) Error!Value {
        if (v.isInteger()) return v;
        if (v.isFloat()) return floatToI(rt, v);
        const scope = rt.newScope();
        defer scope.release();
        const held = scope.holdRef(v);
        const id_to_int = try rt.intern("to_int");
        if (!try object.RObject.respondTo(rt, held.get(), Value.fromSymbolId(id_to_int), true)) {
            return conversionError(rt, held.get());
        }
        const converted = try rt.dispatch(id_to_int, held.get(), &.{});
        if (converted.isInteger()) return converted;
        return rt.raisef(rt.eTypeError, "can't convert {s} into Integer ({s}#to_int gives {s})", .{
            rt.nameOfClassOf(held.get()),
            rt.nameOfClassOf(held.get()),
            rt.nameOfClassOf(converted),
        });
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
        if (!isReal(a)) return coerceBin(rt, recv, a, "+", "Float");
        return newFloat(rt, recv.floatValue() + realToF64(a));
    }

    fn floatMinus(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (!isReal(a)) return coerceBin(rt, recv, a, "-", "Float");
        return newFloat(rt, recv.floatValue() - realToF64(a));
    }

    fn floatMul(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (!isReal(a)) return coerceBin(rt, recv, a, "*", "Float");
        return newFloat(rt, recv.floatValue() * realToF64(a));
    }

    fn floatDiv(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (!isReal(a)) return coerceBin(rt, recv, a, "/", "Float");
        return newFloat(rt, recv.floatValue() / realToF64(a));
    }

    fn floatEq(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (a.isFloat()) return Value.fromBool(recv.floatValue() == a.floatValue());
        if (a.isInteger()) return Value.fromBool(try bignum.cmpFloat(rt, a, recv.floatValue()) == .eq);
        return reverseEq(rt, recv, a);
    }

    // Against an Integer, exactly, from the Integer's side: `d < i` is `i > d`.
    fn floatLt(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (a.isInteger()) return Value.fromBool(try bignum.cmpFloat(rt, a, recv.floatValue()) == .gt);
        if (!a.isFloat()) return coerceRelop(rt, recv, a, "<", "Float");
        return Value.fromBool(recv.floatValue() < a.floatValue());
    }

    fn floatGt(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (a.isInteger()) return Value.fromBool(try bignum.cmpFloat(rt, a, recv.floatValue()) == .lt);
        if (!a.isFloat()) return coerceRelop(rt, recv, a, ">", "Float");
        return Value.fromBool(recv.floatValue() > a.floatValue());
    }

    // NaN is unordered, so these are not the negations of `<` and `>`.
    fn floatGe(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (!isReal(a)) return coerceRelop(rt, recv, a, ">=", "Float");
        const order = try compare(rt, recv, a) orelse return Value.qfalse;
        return Value.fromBool(order != .lt);
    }

    fn floatLe(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (!isReal(a)) return coerceRelop(rt, recv, a, "<=", "Float");
        const order = try compare(rt, recv, a) orelse return Value.qfalse;
        return Value.fromBool(order != .gt);
    }

    fn floatModOp(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (!isReal(a)) return coerceBin(rt, recv, a, "%", "Float");
        return newFloat(rt, try floatMod(rt, recv.floatValue(), realToF64(a)));
    }

    // Not `0.0 - self`, which makes `-(0.0)` a positive zero.
    fn floatNeg(rt: *Runtime, recv: Value) Error!Value {
        return newFloat(rt, -recv.floatValue());
    }

    fn floatAbs(rt: *Runtime, recv: Value) Error!Value {
        return newFloat(rt, @abs(recv.floatValue()));
    }

    fn floatNext(rt: *Runtime, recv: Value) Error!Value {
        return newFloat(rt, std.math.nextAfter(f64, recv.floatValue(), std.math.inf(f64)));
    }

    fn floatPrev(rt: *Runtime, recv: Value) Error!Value {
        return newFloat(rt, std.math.nextAfter(f64, recv.floatValue(), -std.math.inf(f64)));
    }

    fn floatNanP(_: *Runtime, recv: Value) Error!Value {
        return Value.fromBool(std.math.isNan(recv.floatValue()));
    }

    /// `1` or `-1` for an infinity, by its sign, and nil otherwise.
    fn floatInfiniteP(_: *Runtime, recv: Value) Error!Value {
        const d = recv.floatValue();
        if (!std.math.isInf(d)) return Value.qnil;
        return Value.fromInt(if (d < 0) -1 else 1);
    }

    fn floatFiniteP(_: *Runtime, recv: Value) Error!Value {
        const d = recv.floatValue();
        return Value.fromBool(!std.math.isNan(d) and !std.math.isInf(d));
    }

    fn floatHashM(_: *Runtime, recv: Value) Error!Value {
        return floatHash(recv.floatValue());
    }

    /// By value, so a flonum and a boxed Float that are `eql?` hash alike. Both zeros
    /// hash as one, since `0.0.eql?(-0.0)`.
    pub fn floatHash(d: f64) Value {
        const bits: u64 = @bitCast(if (d == 0) 0.0 else d);
        return object.hashToFixnum(object.immediateHash(bits));
    }

    fn floatEql(_: *Runtime, recv: Value, a: Value) Error!Value {
        return Value.fromBool(a.isFloat() and recv.floatValue() == a.floatValue());
    }

    fn floatPow(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (!isReal(a)) return coerceBin(rt, recv, a, "**", "Float");
        return powFloat(rt, recv.floatValue(), realToF64(a));
    }

    /// `x ** y`, a Complex on the polar form when a negative base is raised to a
    /// fractional power (`(-8.0) ** (1.0/3)`), where `pow` would give NaN.
    fn powFloat(rt: *Runtime, x: f64, y: f64) Error!Value {
        if (!(x < 0 and y != @round(y))) return newFloat(rt, pow(x, y));
        const r = pow(-x, y);
        const frac = std.math.modf(y).fpart;
        const scope = rt.newScope();
        defer scope.release();
        // A quarter turn is exact: no cos rounding leaks into the real part.
        if (frac == 0.5 or frac == -0.5) {
            const whole = std.math.modf(y).ipart;
            const odd = @rem(whole, 2.0) != 0;
            const imag = if (odd != (frac < 0)) -r else r;
            const im = scope.holdRef(try newFloat(rt, imag));
            const re = try newFloat(rt, 0.0);
            return builtinComplexRaw(rt, re, im.get());
        }
        const re = scope.holdRef(try newFloat(rt, r * cospi(y)));
        const im = try newFloat(rt, r * sinpi(y));
        return builtinComplexRaw(rt, re.get(), im);
    }

    fn floatToS(rt: *Runtime, recv: Value) Error!Value {
        // `newString` copies, so the stack buffer is fine to hand it.
        var buf: [66]u8 = undefined;
        return rt.newString(formatFloat(&buf, recv.floatValue()));
    }

    /// Ruby's Float#to_s, CRuby's `flo_to_s`: the shortest round-tripping digits, in
    /// fixed notation when the point falls inside them or close by, with an exponent
    /// otherwise, always with a digit after the point.
    /// The shortest decimal digits that round-trip a finite `|d|`, CRuby's
    /// `ruby_dtoa` mode 0: no trailing zeros, at least one digit.
    pub const ShortestDigits = struct {
        buf: [20]u8,
        len: usize,
        /// Where the point goes, counted in digits from the left.
        decpt: i32,

        pub fn digits(self: *const ShortestDigits) []const u8 {
            return self.buf[0..self.len];
        }
    };

    pub fn shortestDigits(d: f64) ShortestDigits {
        // `{e}` gives the shortest digits as `D.DDDDeX`; split them from the exponent.
        var sci_buf: [40]u8 = undefined;
        const sci = std.fmt.bufPrint(&sci_buf, "{e}", .{@abs(d)}) catch unreachable;
        const e_at = std.mem.indexOfScalar(u8, sci, 'e').?;
        var r: ShortestDigits = .{ .buf = undefined, .len = 0, .decpt = undefined };
        for (sci[0..e_at]) |ch| if (ch != '.') {
            r.buf[r.len] = ch;
            r.len += 1;
        };
        while (r.len > 1 and r.buf[r.len - 1] == '0') r.len -= 1;
        r.decpt = (std.fmt.parseInt(i32, sci[e_at + 1 ..], 10) catch unreachable) + 1;
        return r;
    }

    pub fn formatFloat(buf: *[66]u8, d: f64) []const u8 {
        if (std.math.isNan(d)) return "NaN";
        if (std.math.isInf(d)) return if (d < 0) "-Infinity" else "Infinity";

        const shortest = shortestDigits(d);
        const digits = shortest.digits();
        const decpt = shortest.decpt;

        var w: std.Io.Writer = .fixed(buf);
        if (std.math.signbit(d)) w.writeByte('-') catch unreachable;
        if (decpt > 0 and decpt < digits.len) {
            const point: usize = @intCast(decpt);
            w.print("{s}.{s}", .{ digits[0..point], digits[point..] }) catch unreachable;
        } else if (decpt > 0 and decpt <= 15) {
            w.writeAll(digits) catch unreachable;
            w.splatByteAll('0', @as(usize, @intCast(decpt)) - digits.len) catch unreachable;
            w.writeAll(".0") catch unreachable;
        } else if (decpt <= 0 and decpt > -4) {
            w.writeAll("0.") catch unreachable;
            w.splatByteAll('0', @intCast(-decpt)) catch unreachable;
            w.writeAll(digits) catch unreachable;
        } else {
            w.print("{c}.{s}e{c}{d:0>2}", .{
                digits[0],
                if (digits.len > 1) digits[1..] else "0",
                @as(u8, if (decpt - 1 < 0) '-' else '+'),
                @abs(decpt - 1),
            }) catch unreachable;
        }
        return w.buffered();
    }

    fn floatToI(rt: *Runtime, recv: Value) Error!Value {
        const d = recv.floatValue();
        if (std.math.isNan(d) or std.math.isInf(d)) {
            var buf: [66]u8 = undefined;
            return rt.raiseWith(rt.eFloatDomainError, formatFloat(&buf, d));
        }
        return bignum.fromF64(rt, d);
    }

    // ---- shared numeric helpers ----

    fn intToF64(v: Value) f64 {
        return if (v.isFixnum()) @floatFromInt(v.toInt()) else bignum.toF64(v);
    }

    /// An Integer or a Float: what these natives do arithmetic on themselves.
    /// Anything else is asked to `coerce`.
    fn isReal(v: Value) bool {
        return v.isInteger() or v.isFloat();
    }

    fn realToF64(v: Value) f64 {
        return if (v.isFloat()) v.floatValue() else intToF64(v);
    }

    fn coerceBin(rt: *Runtime, recv: Value, a: Value, comptime op: []const u8, comptime into: []const u8) Error!Value {
        const pair = try coerce(rt, recv, a) orelse return coerceError(rt, a, into);
        return rt.funcall(pair[0], try rt.intern(op), &.{pair[1]});
    }

    /// `rb_num_coerce_bit`: the coerced receiver must have the operator itself, or
    /// the error names the original argument.
    fn coerceBit(rt: *Runtime, recv: Value, a: Value, comptime op: []const u8) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const held = scope.holdRef(a);
        const pair = try coerce(rt, recv, a) orelse return coerceError(rt, held.get(), "Integer");
        const id = try rt.intern(op);
        if (rt.findMethod(pair[0], id) == null) return coerceError(rt, held.get(), "Integer");
        return rt.funcall(pair[0], id, &.{pair[1]});
    }

    fn coerceRelop(rt: *Runtime, recv: Value, a: Value, comptime op: []const u8, comptime class_name: []const u8) Error!Value {
        // Named in the message after both calls, which can move it.
        const scope = rt.newScope();
        defer scope.release();
        const held = scope.holdRef(a);

        var buf: [128]u8 = undefined;
        const pair = try coerce(rt, recv, a) orelse
            return rt.raisef(rt.eArgumentError, "comparison of " ++ class_name ++ " with {s} failed: coercion was not possible", .{compar.describe(rt, &buf, held.get())});
        const res = try rt.funcall(pair[0], try rt.intern(op), &.{pair[1]});
        if (!res.isNil()) return res;
        return rt.raisef(rt.eArgumentError, "comparison of " ++ class_name ++ " with {s} failed: comparator returned nil", .{compar.describe(rt, &buf, held.get())});
    }

    fn coerce(rt: *Runtime, recv: Value, a: Value) Error!?[2]Value {
        const id = try rt.intern("coerce");
        if (rt.findMethod(a, id) == null) return null;
        const res = try rt.funcall(a, id, &.{recv});
        if (!res.isArray() or res.cast(RArray).len() != 2) return rt.raiseWith(rt.eTypeError, "coerce must return [x, y]");
        const pair = res.cast(RArray).slice();
        return .{ pair[0], pair[1] };
    }

    fn reverseEq(rt: *Runtime, recv: Value, a: Value) Error!Value {
        if (a.isNil() or a.isTrue() or a.isFalse() or a.isSymbol()) return Value.qfalse;
        return Value.fromBool((try rt.funcall(a, rt.id_eq, &.{recv})).isTruthy());
    }

    pub fn builtinRationalRaw(rt: *Runtime, num: Value, den: Value) Error!Value {
        return newPair(rt, rt.cRational, "@numerator", num, "@denominator", den);
    }

    pub fn builtinComplexRaw(rt: *Runtime, real: Value, imag: Value) Error!Value {
        return newPair(rt, rt.cComplex, "@real", real, "@imaginary", imag);
    }

    pub fn builtinMathCos(rt: *Runtime, f: Value) Error!Value {
        return newFloat(rt, @cos(realToF64(f)));
    }

    pub fn builtinMathSin(rt: *Runtime, f: Value) Error!Value {
        return newFloat(rt, @sin(realToF64(f)));
    }

    fn newPair(rt: *Runtime, class: Value, comptime a_name: []const u8, a: Value, comptime b_name: []const u8, b: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const ha = scope.holdRef(a);
        const hb = scope.holdRef(b);
        const obj = scope.holdRef(try object.RObject.init(rt, class));
        try obj.get().writeIvarInternal(rt, try rt.intern(a_name), ha.get());
        try obj.get().writeIvarInternal(rt, try rt.intern(b_name), hb.get());
        try object.freeze(rt, obj.get());
        return obj.get();
    }

    /// Ruby's `%` on doubles, CRuby's `flo_mod`: the result takes the divisor's sign.
    fn floatMod(rt: *Runtime, x: f64, y: f64) Error!f64 {
        if (std.math.isNan(y)) return y;
        if (y == 0) return rt.raiseWith(rt.eZeroDivisionError, "divided by 0");
        var mod = if (x == 0 or (std.math.isInf(y) and !std.math.isInf(x))) x else @rem(x, y);
        if (y * mod < 0) mod += y;
        return mod;
    }

    fn coerceError(rt: *Runtime, arg: Value, comptime into: []const u8) Error {
        var buf: [128]u8 = undefined;
        return rt.raisef(rt.eTypeError, "{s} can't be coerced into " ++ into, .{compar.describe(rt, &buf, arg)});
    }

    /// An integer result as a Fixnum, or a bignum once it outgrows one.
    pub fn boxInt(rt: *Runtime, x: i128) Error!Value {
        return RBignum.fromI128(rt, x);
    }

    /// A Float: a flonum when `d` fits one, else a boxed `RFloat`.
    pub fn newFloat(rt: *Runtime, d: f64) Error!Value {
        return Value.flonumFromDouble(d) orelse RFloat.init(rt, d);
    }
};

/// A Float a flonum can't hold: subnormals, -0.0, the largest and smallest
/// magnitudes, Infinity and NaN. Frozen, like every Float.
pub const RFloat = extern struct {
    header: object.ObjectHeader,
    object_id: Value = Value.absent,
    value: f64,

    pub fn init(rt: *Runtime, d: f64) Error!Value {
        const words = try rt.heap.allocCell(@sizeOf(RFloat));
        const obj: *RFloat = @ptrCast(words.ptr);
        obj.* = .{
            // Read only now: the allocation above can move the class.
            .header = .{ .bits = .{ .layout = .float }, .class = rt.cFloat },
            .value = d,
        };
        const v = Value.fromHeapPtr(obj);
        v.freeze();
        return v;
    }
};

test "rational and imaginary literals" {
    // Prism reduces `1.2r` to `6/5`, and an imaginary literal is over an Integer zero,
    // whatever its own part is.
    try expectInspect(
        \\[0r, -1r, 0x1r, 1.2r, -1.2r, 1.0000000000000000001r, 0i, 1.2i, 1ri, 1.2ri, 1e1i, -2i, 1r.class, 1i.class, 1r.frozen?, 1i.frozen?].inspect
    ,
        \\[(0/1), (-1/1), (1/1), (6/5), (-6/5), (10000000000000000001/10000000000000000000), (0+0i), (0+1.2i), (0+(1/1)*i), (0+(6/5)*i), (0+10.0i), (0-2i), Rational, Complex, true, true]
    );
}

test "Integer and Float coerce into Rational and Complex" {
    // `1 ** -1` stays an Integer, as CRuby's `fix_pow` checks for 1 and -1 first.
    try expectInspect(
        \\[1/2r, 3 - 1/2r, 0.5 + 1/2r, 2 * (1+1i), 1 == 1r, 1r == 1, 1 < 3/2r, 0.4 < 1/2r, 1 <=> 1/2r, 2 ** -2, 1 ** -1, (-1) ** -1, 1.5 + (1+1i)].inspect
    ,
        \\[(1/2), (5/2), 1.0, (2+2i), true, true, true, true, 1, (1/4), 1, -1, (2.5+1i)]
    );
}

test "numeric coercion errors are CRuby's" {
    // A user `coerce` reaches the operator it was asked for, and a comparator answering
    // nil is its own failure.
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    vm.setRelaxed();
    const out = try vm.evalString(mem,
        \\class Meters
        \\  def initialize(n) = @n = n
        \\  def coerce(other) = [Meters.new(other), self]
        \\  def +(other) = "#{@n}+#{other.n}"
        \\  def <(other) = nil
        \\  def n = @n
        \\end
        \\def raised
        \\  yield
        \\rescue => e
        \\  "#{e.class}: #{e.message}"
        \\end
        \\[1 + Meters.new(2), raised { 1 < Meters.new(2) }, raised { 1r / 0 }, raised { 0 ** -1 }, raised { 1r + "x" }, raised { 1.0 < "x" }, raised { (1+2i).to_i }, raised { Rational(nil) }].inspect
    );
    try testing.expectEqualStrings(
        \\["1+2", "ArgumentError: comparison of Integer with Meters failed: comparator returned nil", "ZeroDivisionError: divided by 0", "ZeroDivisionError: divided by 0", "TypeError: String can't be coerced into Rational", "ArgumentError: comparison of Float with String failed: coercion was not possible", "RangeError: can't convert 1+2i into Integer", "TypeError: can't convert nil into Rational"]
    , out.cast(RString).slice());
}

test "Rational rounding and conversions" {
    try expectInspect(
        \\x = 7/3r
        \\[x.floor, x.ceil, x.round, (-7/3r).floor, (5/2r).round, (-5/2r).round, (5/2r).round(half: :even), x.floor(1), x.round(-1), (1/3r).to_f, 0.75.to_r, Rational("-1.25"), Rational(2, -4), Rational(0.5), 6.gcd(4), 1.quo(3), {1/2r => :a}[Rational(1, 2)]].inspect
    ,
        \\[2, 3, 2, -3, 3, -3, 2, (23/10), 0, 0.3333333333333333, (3/4), (-5/4), (-1/2), (1/2), 2, (1/3), :a]
    );
}

test "Rational#to_f rounds to the nearest Float, subnormals and overflow included" {
    try expectInspect(
        \\[Rational(1, 2**1074), Rational(-3, 2**1075), Rational(1, 2**1076), Rational(3, 2**1076), Rational(2**1100 + 1, 2**76),
        \\ Rational(1, 3 * 2**1000), Rational(2**1024 - 2**970, 1), Rational(10**400 + 1, 10**400), Rational(1, 10**320),
        \\ 5e-324.to_r, 2.2250738585072014e-308.to_r, Rational(2**60 + 1, 2**1100)].map(&:to_f).inspect
    ,
        \\[5.0e-324, -1.0e-323, 0.0, 5.0e-324, Infinity, 3.110878728344063e-302, Infinity, 1.0, 1.0e-320, 5.0e-324, 2.2250738585072014e-308, 8.487983164e-314]
    );
}

test "Complex arithmetic" {
    // Exact parts divide with `quo` and come back canonical: `(1/1)` is `1`.
    try expectInspect(
        \\[(1+2i) * (3+4i), (1+2i) / (3+4i), (1+2i) / 2, (4+2i) / 2.0, (1.0+2i) / (3+4i), (1+1i) ** -1, Complex::I ** 4, (3+4i).abs, Complex(3, 0).abs, (1+2i).conjugate, Complex(1, 2r), Complex(1, -2.5), Complex(1r, 2r).to_s, 2.i, {(1+2i) => 1}[Complex(1, 2)]].inspect
    ,
        \\[(-5+10i), ((11/25)+(2/25)*i), ((1/2)+1i), (2.0+1.0i), (0.44+0.08i), ((1/2)-(1/2)*i), (1+0i), 5.0, 3, (1-2i), (1+(2/1)*i), (1-2.5i), "1/1+2/1i", (0+2i), 1]
    );
}

fn expectInspect(src: []const u8, want: []const u8) !void {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    const v = try vm.evalString(mem, src);
    try testing.expectEqualStrings(want, v.cast(RString).slice());
}

test "folded comparisons take bignums and Floats in any mix" {
    try expectInspect(
        \\big = 2**70
        \\[1 < big, big < 1, big > 1, big >= big, big <= big + 1, -big < 0,
        \\ 1.5 < 2, 2 < 1.5, 2.0 >= 2, 2 <= 2.0, 1.5 > 1.25,
        \\ big > 1.0e30, big < 1.0e30, 1.0e22 >= big, 2.0**70 <= big, 2.0**70 < big].inspect
    , "[true, false, true, true, true, true, true, false, true, true, true, false, true, true, true, false]");
}

test "folded arithmetic takes Fixnums and Bignums, floors, and promotes on overflow" {
    try expectInspect(
        \\big = 2**64
        \\m = 4611686018427387903
        \\z = 0
        \\d = begin; 1 / z; rescue ZeroDivisionError => e; e.message; end
        \\[3 - 5, 7 * 6, 7 / 2, -7 / 2, 7 / -2, m + 1, -m - 2, m * m, big - big, big / 3, (big * 2) / big, m.succ, d].inspect
    , "[-2, 42, 3, -4, -4, 4611686018427387904, -4611686018427387905, 21267647932558653957237540927630737409, 0, 6148914691236517205, 2, 4611686018427387904, \"divided by 0\"]");
}

test "a comparison folded into its branch takes bignums and Floats, against a register or a constant" {
    try expectInspect(
        \\def pick(x, y) = x < y ? :lt : (x > y ? :gt : :eq)
        \\def small(x) = x <= 3 ? :le : (x >= 10 ? :ge : :mid)
        \\big = 2**70
        \\[pick(1, 2), pick(2, 1), pick(2, 2), pick(big, 1), pick(1, big), pick(1.5, 2), pick(2, 1.5), pick(2.0, 2),
        \\ small(3), small(4), small(10), small(big), small(-big), small(2.5), small(9.5)].inspect
    , "[:lt, :gt, :eq, :gt, :lt, :lt, :gt, :eq, :le, :mid, :ge, :ge, :le, :le, :mid]");
}

test "a Float no flonum can hold is boxed and behaves like any other" {
    // Infinity, NaN, -0.0 and the subnormals: arithmetic, printing, comparison with
    // NaN unordered, `%` and the neighbours, and hashing by value so a boxed key finds
    // its flonum twin (and the two zeros find each other).
    try expectInspect(
        \\inf = 1.0 / 0
        \\nan = 0.0 / 0
        \\tiny = 0.0.next_float
        \\h = { 0.0 => :zero, inf => :inf }
        \\[inf, -inf, nan.nan?, -(0.0), tiny, tiny.prev_float, 1.0.prev_float,
        \\ nan < 1, nan >= 1, nan <=> 1, inf.infinite?, (-0.0).abs, 5.5 % -2,
        \\ h[-0.0], h[1.0 / 0], 1e300.to_s, (begin; inf.to_i; rescue FloatDomainError => e; e.message; end),
        \\ (begin; 1.0 % 0.0; rescue ZeroDivisionError; :zerodiv; end)].inspect
    ,
        "[Infinity, -Infinity, true, -0.0, 5.0e-324, 0.0, 0.9999999999999999, false, false, nil, 1, 0.0, -0.5, :zero, :inf, \"1.0e+300\", \"Infinity\", :zerodiv]",
    );
}

test "Float#round and Integer#round take digits and a half: mode" {
    try expectInspect(
        \\[2.5.round, (-2.5).round, 2.5.round(half: :even), 2.5.round(half: "down"),
        \\ 12345.6789.round(2), 12345.6789.round(-2), 2.675.round(2), 1.005.round(2),
        \\ 1.23e-10.round(20), 1e20.round(5), (-0.0).round(1), 0.0.round, 1e30.round,
        \\ 25.round(-1), 25.round(-1, half: :even), -25.round(-1, half: :down), 15.round(-30),
        \\ (begin; (0.0 / 0).round; rescue FloatDomainError => e; e.message; end),
        \\ (begin; 1.5.round(half: :bogus); rescue ArgumentError => e; e.message; end)].inspect
    ,
        "[3, -3, 2, 2, 12345.68, 12300, 2.68, 1.01, 1.23e-10, 1.0e+20, -0.0, 0, 1000000000000000019884624838656, 30, 20, -20, 0, \"NaN\", \"invalid rounding mode: bogus\"]",
    );
}

fn intChr(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
    if (args.len > 1) {
        return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 0..1)", .{args.len});
    }
    if (!recv.isFixnum()) {
        return rt.raisef(rt.eRangeError, "bignum out of char range", .{});
    }
    const n = recv.toInt();
    if (n < 0 or n > std.math.maxInt(u32)) {
        return rt.raisef(rt.eRangeError, "{d} out of char range", .{n});
    }
    const code: u32 = @intCast(n);
    const enc_idx: encoding.Enc = if (args.len == 0) blk: {
        if (code <= 0xff) {
            const b = [1]u8{@intCast(code)};
            return rt.newStringIn(&b, if (code <= 0x7f) .utf_8 else .ascii_8bit);
        }
        const internal = rt.shared.defaultInternal();
        if (internal.isNil()) return rt.raisef(rt.eRangeError, "{d} out of char range", .{code});
        break :blk try encoding.REncoding.coerceEnc(rt, internal);
    } else try encoding.REncoding.coerceEnc(rt, args[0]);
    return encodeCodepoint(rt, code, enc_idx);
}

/// `code` as one character in `enc_idx`, CRuby's `rb_enc_uint_chr`: written, then
/// read back, so a code the encoder accepts but no decoder would is still invalid.
fn encodeCodepoint(rt: *Runtime, code: u32, enc_idx: encoding.Enc) Error!Value {
    const onig = encoding.onig;
    if (enc_idx == .utf_8 and code >= 0xd800 and code <= 0xdfff) {
        return rt.raisef(rt.eRangeError, "invalid codepoint 0x{X} in {s}", .{ code, enc_idx.name() });
    }
    const enc = onig.encodingFor(enc_idx);
    const len = enc.code_to_mbclen.?(code, enc);
    switch (len) {
        onig.c.ONIGERR_INVALID_CODE_POINT_VALUE => return rt.raisef(rt.eRangeError, "invalid codepoint 0x{X} in {s}", .{ code, enc_idx.name() }),
        onig.c.ONIGERR_TOO_BIG_WIDE_CHAR_VALUE, 0 => return rt.raisef(rt.eRangeError, "{d} out of char range", .{code}),
        else => {},
    }
    var buf: [16]u8 = undefined;
    const written = enc.code_to_mbc.?(code, &buf, enc);
    if (written <= 0 or written != len) {
        return rt.raisef(rt.eRangeError, "invalid codepoint 0x{X} in {s}", .{ code, enc_idx.name() });
    }
    const bytes = buf[0..@intCast(written)];
    const read = onig.preciseLen(enc, bytes);
    if (read != .char or read.char != bytes.len) {
        return rt.raisef(rt.eRangeError, "invalid codepoint 0x{X} in {s}", .{ code, enc_idx.name() });
    }
    return rt.newStringIn(bytes, enc_idx);
}

test "Integer#chr returns a single-character string in the default or requested encoding" {
    try expectInspect(
        \\[65.chr, 65.chr.encoding.name, 128.chr.encoding.name,
        \\ 0x3042.chr("UTF-8"), 0x3042.chr(Encoding::UTF_8).encoding.name,
        \\ (begin; 256.chr; rescue RangeError => e; e.class; end),
        \\ (begin; (-1).chr("UTF-8"); rescue RangeError => e; e.class; end),
        \\ (begin; 0xD800.chr("UTF-8"); rescue RangeError => e; e.class; end)].inspect
    ,
        "[\"A\", \"UTF-8\", \"ASCII-8BIT\", \"あ\", \"UTF-8\", RangeError, RangeError, RangeError]",
    );
}
