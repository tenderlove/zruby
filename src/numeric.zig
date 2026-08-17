const std = @import("std");
const Value = @import("value.zig").Value;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;

/// Native methods for the `Numeric` tower: `Integer` and `Float`.
pub const RNumeric = struct {
    /// Register the built-in `Integer` and `Float` methods. Called from
    /// `Runtime.bootstrap` once those classes exist.
    pub fn initialize(rt: *Runtime) !void {
        try rt.defineMethod(rt.cInteger, "+", intPlus, 1);
        try rt.defineMethod(rt.cInteger, "-", intMinus, 1);
        try rt.defineMethod(rt.cInteger, "*", intMul, 1);
        try rt.defineMethod(rt.cInteger, "/", intDiv, 1);
        try rt.defineMethod(rt.cInteger, "<", intLt, 1);
        try rt.defineMethod(rt.cInteger, ">", intGt, 1);

        try rt.defineMethod(rt.cFloat, "+", floatPlus, 1);
        try rt.defineMethod(rt.cFloat, "-", floatMinus, 1);
        try rt.defineMethod(rt.cFloat, "*", floatMul, 1);
        try rt.defineMethod(rt.cFloat, "/", floatDiv, 1);
        try rt.defineMethod(rt.cFloat, "<", floatLt, 1);
        try rt.defineMethod(rt.cFloat, ">", floatGt, 1);
        try rt.defineMethod(rt.cFloat, "to_s", floatToS, 0);
    }

    fn intPlus(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        const a = args[0];
        if (a.isFixnum()) return boxInt(@as(i128, recv.toInt()) + a.toInt());
        if (a.isFlonum()) return newFloat(intToF64(recv) + a.flonumToDouble());
        return coerceError(rt, a, "Integer");
    }

    fn intMinus(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        const a = args[0];
        if (a.isFixnum()) return boxInt(@as(i128, recv.toInt()) - a.toInt());
        if (a.isFlonum()) return newFloat(intToF64(recv) - a.flonumToDouble());
        return coerceError(rt, a, "Integer");
    }

    fn intMul(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        const a = args[0];
        if (a.isFixnum()) return boxInt(@as(i128, recv.toInt()) * a.toInt());
        if (a.isFlonum()) return newFloat(intToF64(recv) * a.flonumToDouble());
        return coerceError(rt, a, "Integer");
    }

    fn intDiv(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        const a = args[0];
        if (a.isFlonum()) return newFloat(intToF64(recv) / a.flonumToDouble());
        if (a.isFixnum()) {
            const b = a.toInt();
            if (b == 0) return error.NotImplemented; // ZeroDivisionError once it exists
            // Ruby integer division floors toward negative infinity.
            return boxInt(@divFloor(@as(i128, recv.toInt()), b));
        }
        return coerceError(rt, a, "Integer");
    }

    fn intLt(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        const a = args[0];
        if (a.isFixnum()) return Value.fromBool(recv.toInt() < a.toInt());
        if (a.isFlonum()) return Value.fromBool(intToF64(recv) < a.flonumToDouble());
        return coerceError(rt, a, "Integer");
    }

    fn intGt(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        const a = args[0];
        if (a.isFixnum()) return Value.fromBool(recv.toInt() > a.toInt());
        if (a.isFlonum()) return Value.fromBool(intToF64(recv) > a.flonumToDouble());
        return coerceError(rt, a, "Integer");
    }

    // ---- Float ----
    //
    // The receiver is always a Float; any numeric argument (Fixnum or Float) is
    // taken as a double, and the result is a Float.

    fn floatPlus(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return newFloat(recv.flonumToDouble() + (try argToF64(rt, args[0])));
    }

    fn floatMinus(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return newFloat(recv.flonumToDouble() - (try argToF64(rt, args[0])));
    }

    fn floatMul(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return newFloat(recv.flonumToDouble() * (try argToF64(rt, args[0])));
    }

    fn floatDiv(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return newFloat(recv.flonumToDouble() / (try argToF64(rt, args[0])));
    }

    fn floatLt(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return Value.fromBool(recv.flonumToDouble() < (try argToF64(rt, args[0])));
    }

    fn floatGt(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return Value.fromBool(recv.flonumToDouble() > (try argToF64(rt, args[0])));
    }

    fn floatToS(rt: *Runtime, recv: Value, _: []const Value) Error!Value {
        // Ruby's Float#to_s is the shortest round-tripping decimal, always with a
        // decimal point (`1.0`, not `1`). `newString` copies, so the stack buffer
        // is fine to hand it.
        const d = recv.flonumToDouble();
        var buf: [64]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{d}", .{d}) catch unreachable;
        if (std.mem.indexOfAny(u8, s, ".eEni") == null) {
            var padded: [66]u8 = undefined;
            return rt.newString(std.fmt.bufPrint(&padded, "{s}.0", .{s}) catch unreachable);
        }
        return rt.newString(s);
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

    /// Box an integer result, falling back to `NotImplemented` when it outgrows
    /// the Fixnum range — the seam where Bignum will slot in.
    fn boxInt(x: i128) Error!Value {
        if (x < Value.FIXNUM_MIN or x > Value.FIXNUM_MAX) return error.NotImplemented;
        return Value.fromInt(@intCast(x));
    }

    /// A Float result. Falls back to `NotImplemented` for magnitudes outside the
    /// immediate flonum band (very large/small, and Infinity/NaN) — the seam
    /// where a boxed `RFloat` will slot in.
    fn newFloat(d: f64) Error!Value {
        return Value.flonumFromDouble(d) orelse error.NotImplemented;
    }
};
