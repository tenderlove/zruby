const std = @import("std");
const builtin = @import("builtin");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RClass = @import("class.zig").RClass;

const E = std.c.E;

extern "c" fn strerror(errnum: c_int) [*:0]const u8;

/// Spellings that share another name's number, so the enum has no field for them.
const aliases = [_]struct { []const u8, []const u8 }{
    .{ "EWOULDBLOCK", "EAGAIN" },
    .{ "EDEADLOCK", "EDEADLK" },
    .{ "ENOTSUP", "EOPNOTSUPP" },
};

/// `Errno`, with a `SystemCallError` subclass per errno the platform names, each
/// holding its number in `Errno`.
pub fn initialize(rt: *Runtime) !void {
    rt.mErrno = try rt.defineModule("Errno");
    const errno_id = try rt.intern("Errno");
    const info = @typeInfo(E).@"enum";
    inline for (info.field_names, info.field_values) |field, value| {
        // Darwin's <sys/errno.h> has ENOTSUP = 45 and EOPNOTSUPP = 102; std.c.E maps 45 to OPNOTSUPP.
        if (comptime builtin.os.tag.isDarwin() and value == 45) {
            const cls = try rt.defineClassUnder(rt.mErrno, "ENOTSUP", rt.eSystemCallError);
            try rt.constSet(cls, errno_id, Value.fromInt(45));
            const op_cls = try rt.defineClassUnder(rt.mErrno, "EOPNOTSUPP", rt.eSystemCallError);
            try rt.constSet(op_cls, errno_id, Value.fromInt(102));
            continue;
        }
        const name = if (value == 0) "NOERROR" else "E" ++ field;
        const cls = try rt.defineClassUnder(rt.mErrno, name, rt.eSystemCallError);
        try rt.constSet(cls, errno_id, Value.fromInt(value));
    }
    const mod = rt.mErrno.cast(RClass);
    for (aliases) |pair| {
        const alias = try rt.intern(pair[0]);
        if (mod.constGet(alias) != null) continue;
        const target = mod.constGet(try rt.intern(pair[1])) orelse continue;
        try rt.constSet(rt.mErrno, alias, target);
    }
}

/// The `Errno` class for `errnum`, or null for a number the platform doesn't name.
pub fn classFor(rt: *Runtime, errnum: i64) !?Value {
    if (comptime builtin.os.tag.isDarwin()) {
        if (errnum == 45) {
            const id = try rt.intern("ENOTSUP");
            return rt.mErrno.cast(RClass).constGet(id);
        }
        if (errnum == 102) {
            const id = try rt.intern("EOPNOTSUPP");
            return rt.mErrno.cast(RClass).constGet(id);
        }
    }
    const e = std.enums.fromInt(E, errnum) orelse return null;
    const tag = std.enums.tagName(E, e) orelse return null;
    var buf: [64]u8 = undefined;
    const name = if (e == .SUCCESS) "NOERROR" else std.fmt.bufPrint(&buf, "E{s}", .{tag}) catch return null;
    const id = try rt.intern(name);
    return rt.mErrno.cast(RClass).constGet(id);
}

pub fn builtinErrnoClass(rt: *Runtime, errnum: Value) Error!Value {
    if (!errnum.isFixnum()) return Value.qnil;
    return (try classFor(rt, errnum.toInt())) orelse Value.qnil;
}

pub fn builtinStrerror(rt: *Runtime, errnum: Value) Error!Value {
    if (!errnum.isFixnum()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(errnum)});
    const n = std.math.cast(c_int, errnum.toInt()) orelse return rt.newString("Unknown error");
    return rt.newString(std.mem.span(strerror(n)));
}

/// Raises the `Errno` exception for `e`, as `Errno::E*.new(detail, func)` would build it.
/// `detail` may point into a String; it is copied before anything can move it.
pub fn raise(rt: *Runtime, e: E, func: ?[]const u8, heap_detail: ?[]const u8) Error {
    const detail = if (heap_detail) |d| try rt.mem.dupe(u8, d) else null;
    defer if (detail) |d| rt.mem.free(d);
    const scope = rt.newScope();
    defer scope.release();
    const cls = scope.holdRef((try classFor(rt, @intFromEnum(e))) orelse rt.eSystemCallError);
    const msg = scope.holdRef(if (detail) |d| try rt.newString(d) else Value.qnil);
    const fname = scope.holdRef(if (func) |f| try rt.newString(f) else Value.qnil);
    const new = try rt.intern("new");
    const exc = if (cls.get() == rt.eSystemCallError)
        try rt.funcall(cls.get(), new, &.{ msg.get(), Value.fromInt(@intFromEnum(e)), fname.get() })
    else
        try rt.funcall(cls.get(), new, &.{ msg.get(), fname.get() });
    return rt.raiseException(exc);
}

/// `raise` with a formatted detail.
pub fn raisef(rt: *Runtime, e: E, func: ?[]const u8, comptime fmt: []const u8, args: anytype) Error {
    const detail = try std.fmt.allocPrint(rt.mem, fmt, args);
    defer rt.mem.free(detail);
    return raise(rt, e, func, detail);
}

/// The calling thread's `errno`, for the calls that report failure without it.
pub fn last() E {
    return @fromBackingInt(@intCast(std.c._errno().*));
}

const testing = std.testing;
const Process = @import("process.zig").Process;
const RString = @import("string.zig").RString;

test "each Errno class is a SystemCallError that holds its number" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\[Errno::ENOENT.superclass, Errno::ENOENT::Errno, Errno::NOERROR::Errno,
        \\ Errno::EWOULDBLOCK.equal?(Errno::EAGAIN), Errno::EAGAIN.name].inspect
    );
    try testing.expectEqualStrings("[SystemCallError, 2, 0, true, \"Errno::EAGAIN\"]", v.cast(RString).slice());
}

test "an Errno message is strerror's text, then the detail and the function that failed" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\e = Errno::ENOENT.new
        \\[e.message, e.errno, Errno::ENOENT.new("path").message, Errno::ENOENT.new("path", "open").message,
        \\ (begin; Errno::ENOENT.new(:sym); rescue TypeError => t; t.message; end)].inspect
    );
    try testing.expectEqualStrings(
        \\["No such file or directory", 2, "No such file or directory - path", "No such file or directory @ open - path", "no implicit conversion of Symbol into String"]
    , v.cast(RString).slice());
}

test "SystemCallError.new builds the Errno class its number names, and nothing for one it doesn't" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\a = SystemCallError.new("x", 2)
        \\b = SystemCallError.new("x")
        \\c = SystemCallError.new(nil, 99999)
        \\[a.class, a.message, a.errno, b.class, b.message, b.errno, c.class, c.errno].inspect
    );
    try testing.expectEqualStrings(
        \\[Errno::ENOENT, "No such file or directory - x", 2, SystemCallError, "unknown error - x", nil, SystemCallError, 99999]
    , v.cast(RString).slice());
}

test "SystemCallError.=== matches by errno, and rescue goes through it" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\caught = begin
        \\  raise Errno::EWOULDBLOCK, "w"
        \\rescue Errno::EAGAIN => e
        \\  e.message
        \\end
        \\[SystemCallError === Errno::ENOENT.new, Errno::ENOENT === Errno::EAGAIN.new, Errno::ENOENT === 1, caught].inspect
    );
    try testing.expectEqualStrings("[true, false, false, \"Resource temporarily unavailable - w\"]", v.cast(RString).slice());
}
