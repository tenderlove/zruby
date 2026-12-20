//! `ZRuby::FFI`: calling plain C functions from shared libraries, no C extension or
//! libffi needed.
//!
//! A call goes through one C function-pointer type that takes six integer and eight
//! floating-point parameters. Both SysV x86-64 and AAPCS64 hand out integer and
//! floating-point argument registers independently and in order, so passing a
//! function's integer-class arguments in the first integer slots and its `float` and
//! `double` arguments in the first floating-point slots puts every argument where
//! the callee looks for it; the slots it doesn't declare are dead registers. That
//! limits a bound function to arguments passed in registers: at most six integer
//! or pointer ones and eight floating-point ones, and no varargs.

const std = @import("std");
const builtin = @import("builtin");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RString = @import("string.zig").RString;
const RArray = @import("array.zig").RArray;
const numeric = @import("numeric.zig");
const RNumeric = numeric.RNumeric;
const RBignum = @import("bignum.zig").RBignum;

comptime {
    switch (builtin.cpu.arch) {
        .x86_64, .aarch64 => {},
        else => @compileError("ZRuby::FFI supports only x86_64 and aarch64"),
    }
}

/// Type codes, in the order `ZRuby::FFI::TYPES` numbers them.
pub const Type = enum(u8) {
    void,
    int8,
    uint8,
    int16,
    uint16,
    int32,
    uint32,
    int64,
    uint64,
    float,
    double,
    pointer,
    string,
    bool,
    _,

    fn isFloat(t: Type) bool {
        return t == .float or t == .double;
    }
};

pub const max_int_args = 6;
pub const max_float_args = 8;

const I = u64;
const F = f64;
fn Fn(comptime R: type) type {
    return *const fn (I, I, I, I, I, I, F, F, F, F, F, F, F, F) callconv(.c) R;
}

/// `Primitive.rb_ffi_dlopen(path)`: a handle for the shared library at `path`, or for
/// the running process (and everything it links) when `path` is nil. On failure, the
/// `dlerror` message.
pub fn builtinDlopen(rt: *Runtime, path: Value) Error!Value {
    var handle: ?*anyopaque = null;
    if (path.isNil()) {
        handle = std.c.dlopen(null, .{ .NOW = true });
    } else {
        if (!path.isString()) {
            return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(path)});
        }
        const bytes = path.cast(RString).slice();
        const path_z = try rt.mem.dupeSentinel(u8, bytes, 0);
        defer rt.mem.free(path_z);
        handle = std.c.dlopen(path_z, .{ .NOW = true });
    }
    // Failing is a String rather than a raise, so `ZRuby::FFI.open` can try the next
    // spelling of a library name without rescuing.
    const h = handle orelse {
        const msg: []const u8 = if (std.c.dlerror()) |e| std.mem.span(e) else "unknown error";
        return rt.newString(msg);
    };
    return RNumeric.boxInt(rt, @intFromPtr(h));
}

/// `Primitive.rb_ffi_dlsym(handle, name)`: the address of `name` in `handle`, or nil.
pub fn builtinDlsym(rt: *Runtime, handle: Value, name: Value) Error!Value {
    const h = try toBits(rt, handle);
    if (!name.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(name)});
    }
    const name_z = try rt.mem.dupeSentinel(u8, name.cast(RString).slice(), 0);
    defer rt.mem.free(name_z);
    const sym = std.c.dlsym(@ptrFromInt(h), name_z) orelse return .qnil;
    return RNumeric.boxInt(rt, @intFromPtr(sym));
}

/// `Primitive.rb_ffi_call(address, signature, args)`: calls the C function at
/// `address`. `signature` is a binary String of type codes, the return type first
/// and then one per parameter; `args` is an Array of the Ruby arguments.
pub fn builtinCall(rt: *Runtime, address: Value, signature: Value, args: Value) Error!Value {
    const fn_addr = try toBits(rt, address);
    if (fn_addr == 0) return rt.raiseWith(rt.eArgumentError, "NULL function pointer");
    const sig = signature.cast(RString).slice();
    const ret: Type = @fromBackingInt(@intCast(sig[0]));
    const params = sig[1..];
    const argv = args.cast(RArray).slice();
    if (argv.len != params.len) {
        return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected {d})", .{ argv.len, params.len });
    }

    var ints: [max_int_args]I = @splat(0);
    var floats: [max_float_args]F = @splat(0);
    var n_int: usize = 0;
    var n_float: usize = 0;
    // NUL-terminated copies of `:string` arguments, so the callee never sees a
    // buffer the collector could move, and never one missing its terminator.
    var strings: [max_int_args]?[:0]u8 = @splat(null);
    defer for (strings) |s| if (s) |buf| rt.mem.free(buf);

    for (params, argv) |code, arg| {
        const t: Type = @fromBackingInt(@intCast(code));
        if (t.isFloat()) {
            if (n_float == max_float_args) return tooMany(rt);
            const d = try toDouble(rt, arg);
            floats[n_float] = if (t == .float)
                @bitCast(@as(u64, @as(u32, @bitCast(@as(f32, @floatCast(d))))))
            else
                d;
            n_float += 1;
            continue;
        }
        if (n_int == max_int_args) return tooMany(rt);
        ints[n_int] = switch (t) {
            .string => if (arg.isNil()) 0 else blk: {
                if (!arg.isString()) {
                    return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(arg)});
                }
                const bytes = arg.cast(RString).slice();
                if (std.mem.indexOfScalar(u8, bytes, 0) != null) {
                    return rt.raiseWith(rt.eArgumentError, "string contains null byte");
                }
                const buf = try rt.mem.dupeSentinel(u8, bytes, 0);
                strings[n_int] = buf;
                break :blk @intFromPtr(buf.ptr);
            },
            .pointer => if (arg.isNil()) 0 else try toBits(rt, arg),
            .bool => @intFromBool(arg.isTruthy()),
            .int8 => extend(i8, try toBits(rt, arg)),
            .uint8 => extend(u8, try toBits(rt, arg)),
            .int16 => extend(i16, try toBits(rt, arg)),
            .uint16 => extend(u16, try toBits(rt, arg)),
            .int32 => extend(i32, try toBits(rt, arg)),
            .uint32 => extend(u32, try toBits(rt, arg)),
            .int64, .uint64 => try toBits(rt, arg),
            else => return badType(rt, code),
        };
        n_int += 1;
    }

    const i = ints;
    const f = floats;
    switch (ret) {
        .double => {
            const r = @as(Fn(f64), @ptrFromInt(fn_addr))(i[0], i[1], i[2], i[3], i[4], i[5], f[0], f[1], f[2], f[3], f[4], f[5], f[6], f[7]);
            return RNumeric.newFloat(rt, r);
        },
        .float => {
            const r = @as(Fn(f32), @ptrFromInt(fn_addr))(i[0], i[1], i[2], i[3], i[4], i[5], f[0], f[1], f[2], f[3], f[4], f[5], f[6], f[7]);
            return RNumeric.newFloat(rt, r);
        },
        .void, .int8, .uint8, .int16, .uint16, .int32, .uint32, .int64, .uint64, .pointer, .string, .bool => {},
        _ => return badType(rt, sig[0]),
    }
    const r = @as(Fn(u64), @ptrFromInt(fn_addr))(i[0], i[1], i[2], i[3], i[4], i[5], f[0], f[1], f[2], f[3], f[4], f[5], f[6], f[7]);
    // A C function returning a narrow type leaves the rest of the register undefined.
    return switch (ret) {
        .void => .qnil,
        .bool => Value.fromBool(@as(u8, @truncate(r)) != 0),
        .int8 => Value.fromInt(@as(i8, @truncate(@as(i64, @bitCast(r))))),
        .uint8 => Value.fromInt(@as(u8, @truncate(r))),
        .int16 => Value.fromInt(@as(i16, @truncate(@as(i64, @bitCast(r))))),
        .uint16 => Value.fromInt(@as(u16, @truncate(r))),
        .int32 => Value.fromInt(@as(i32, @truncate(@as(i64, @bitCast(r))))),
        .uint32 => Value.fromInt(@as(u32, @truncate(r))),
        .int64 => RNumeric.boxInt(rt, @as(i64, @bitCast(r))),
        .uint64, .pointer => RNumeric.boxInt(rt, r),
        .string => if (r == 0) .qnil else rt.newString(std.mem.span(@as([*:0]const u8, @ptrFromInt(r)))),
        else => unreachable,
    };
}

/// Sign- or zero-extends the low bits of `bits` as a `T`, the way both ABIs expect a
/// caller to widen a narrow integer argument.
fn extend(comptime T: type, bits: u64) u64 {
    if (@typeInfo(T).int.signedness == .unsigned) return @as(T, @truncate(bits));
    const narrow: T = @truncate(@as(i64, @bitCast(bits)));
    return @bitCast(@as(i64, narrow));
}

/// The two's-complement bits of an Integer in `-2**63 ... 2**64`.
fn toBits(rt: *Runtime, v: Value) Error!u64 {
    if (v.isFixnum()) return @bitCast(v.toInt());
    if (v.isBignum()) {
        const big = v.cast(RBignum);
        const ds = big.digits();
        if (ds.len == 1) {
            if (!big.isNegative()) return ds[0];
            if (ds[0] <= 1 << 63) return 0 -% ds[0];
        }
        return rt.raiseWith(rt.eRangeError, "integer too big to convert into a C integer");
    }
    return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(v)});
}

fn toDouble(rt: *Runtime, v: Value) Error!f64 {
    if (v.isFloat()) return v.floatValue();
    if (v.isFixnum()) return @floatFromInt(v.toInt());
    if (v.isBignum()) return @import("bignum.zig").toF64(v);
    return rt.raisef(rt.eTypeError, "can't convert {s} into Float", .{rt.nameOfClassOf(v)});
}

fn tooMany(rt: *Runtime) Error {
    return rt.raisef(rt.eArgumentError, "too many arguments for ZRuby::FFI (at most {d} integer and {d} floating-point)", .{ max_int_args, max_float_args });
}

fn badType(rt: *Runtime, code: u8) Error {
    return rt.raisef(rt.eArgumentError, "unknown FFI type code {d}", .{code});
}
