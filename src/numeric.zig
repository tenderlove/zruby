const std = @import("std");
const Value = @import("value.zig").Value;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;

/// Native methods for `Integer` (and, later, the rest of the `Numeric` tower).
pub const RNumeric = struct {
    /// Register the built-in `Integer` methods. Called from `Runtime.bootstrap` once
    /// `Integer` exists.
    pub fn initialize(rt: *Runtime) !void {
        try rt.defineMethod(rt.cInteger, "+", intPlus, 1);
        try rt.defineMethod(rt.cInteger, "-", intMinus, 1);
        try rt.defineMethod(rt.cInteger, "*", intMul, 1);
        try rt.defineMethod(rt.cInteger, "/", intDiv, 1);
        try rt.defineMethod(rt.cInteger, "<", intLt, 1);
        try rt.defineMethod(rt.cInteger, ">", intGt, 1);
    }

    fn intPlus(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return boxInt(try lhs(rt, recv) + try rhs(rt, args[0]));
    }

    fn intMinus(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return boxInt(try lhs(rt, recv) - try rhs(rt, args[0]));
    }

    fn intMul(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return boxInt(try lhs(rt, recv) * try rhs(rt, args[0]));
    }

    fn intDiv(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        const b = try rhs(rt, args[0]);
        if (b == 0) return error.NotImplemented; // ZeroDivisionError once it exists
        return boxInt(@divTrunc(try lhs(rt, recv), b));
    }

    fn intLt(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return Value.fromBool(try lhs(rt, recv) < try rhs(rt, args[0]));
    }

    fn intGt(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return Value.fromBool(try lhs(rt, recv) > try rhs(rt, args[0]));
    }

    // The receiver and argument as `i128`, wide enough that a Fixnum-by-Fixnum
    // arithmetic result cannot overflow before `boxInt`'s range check. Both must be
    // Fixnums for now (coercion and Float/Bignum operands come later).
    fn lhs(rt: *Runtime, recv: Value) Error!i128 {
        if (!recv.isFixnum()) {
            return rt.raisef(rt.eTypeError, "{s} is not an Integer", .{rt.nameOfClassOf(recv)});
        }
        return recv.toInt();
    }
    fn rhs(rt: *Runtime, arg: Value) Error!i128 {
        if (!arg.isFixnum()) {
            return rt.raisef(rt.eTypeError, "{s} can't be coerced into Integer", .{rt.nameOfClassOf(arg)});
        }
        return arg.toInt();
    }

    /// Box an integer result, falling back to `NotImplemented` when it outgrows the
    /// Fixnum range — the seam where Bignum will slot in.
    fn boxInt(x: i128) Error!Value {
        if (x < Value.FIXNUM_MIN or x > Value.FIXNUM_MAX) return error.NotImplemented;
        return Value.fromInt(@intCast(x));
    }
};
