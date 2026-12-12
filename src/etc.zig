const std = @import("std");
const builtin = @import("builtin");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RString = @import("string.zig").RString;
const RArray = @import("array.zig").RArray;
const errno = @import("errno.zig");

const c = std.c;
const is_darwin = builtin.os.tag.isDarwin();

// Not declared in std.c.
extern "c" fn confstr(name: c_int, buf: ?[*]u8, len: usize) usize;
extern "c" fn getlogin() ?[*:0]const u8;

/// `Etc` constants, in the order `lib/etc.rb` assigns them.
const constants = if (is_darwin) [_]c_long{
    1, 2, 3, 4, 5, 26, 27, 8, 29, 16, 15, 56, 71, 70, 73, 101, 57, 58, 200, 72, 120, 1,
} else [_]c_long{
    0, 1, 2, 3, 4, 5, 6, 29, 30, 44, 43, 60, 70, 69, 71, 72, 83, 84, 85, 180, 173, 0,
};

/// `Primitive.rb_etc_constants` -> Array of Integer.
pub fn builtinConstants(rt: *Runtime) Error!Value {
    const ary = try rt.newArray(constants.len);
    const a = ary.cast(RArray);
    for (constants) |v| a.pushPresized(rt.heap, Value.fromInt(v));
    return ary;
}

fn cString(s: ?[*:0]const u8) []const u8 {
    return if (s) |p| std.mem.span(p) else "";
}

/// Builds an Array of the struct's fields, in `Etc::Passwd.members` order.
fn passwdToArray(rt: *Runtime, pw: *const c.passwd) Error!Value {
    const n: usize = if (is_darwin) 10 else 7;
    const scope = rt.newScope();
    defer scope.release();
    const h = scope.holdRef(try rt.newArray(n));
    const strs = .{ pw.name, pw.passwd };
    inline for (strs) |s| {
        const v = try rt.newString(cString(s));
        h.get().cast(RArray).pushPresized(rt.heap, v);
    }
    h.get().cast(RArray).pushPresized(rt.heap, Value.fromInt(pw.uid));
    h.get().cast(RArray).pushPresized(rt.heap, Value.fromInt(pw.gid));
    inline for (.{ pw.gecos, pw.dir, pw.shell }) |s| {
        const v = try rt.newString(cString(s));
        h.get().cast(RArray).pushPresized(rt.heap, v);
    }
    if (is_darwin) {
        h.get().cast(RArray).pushPresized(rt.heap, Value.fromInt(pw.change));
        const v = try rt.newString(cString(pw.class));
        h.get().cast(RArray).pushPresized(rt.heap, v);
        h.get().cast(RArray).pushPresized(rt.heap, Value.fromInt(pw.expire));
    }
    return h.get();
}

fn groupToArray(rt: *Runtime, gr: *const c.group) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const h = scope.holdRef(try rt.newArray(4));
    inline for (.{ gr.name, gr.passwd }) |s| {
        const v = try rt.newString(cString(s));
        h.get().cast(RArray).pushPresized(rt.heap, v);
    }
    h.get().cast(RArray).pushPresized(rt.heap, Value.fromInt(gr.gid));
    var count: usize = 0;
    while (gr.mem[count]) |_| count += 1;
    const mem = scope.holdRef(try rt.newArray(count));
    for (0..count) |i| {
        const v = try rt.newString(std.mem.span(gr.mem[i].?));
        mem.get().cast(RArray).pushPresized(rt.heap, v);
    }
    h.get().cast(RArray).pushPresized(rt.heap, mem.get());
    return h.get();
}

/// Runs a `get*_r` lookup, growing the scratch buffer while it reports ERANGE.
/// Returns null when there is no such entry.
fn lookup(rt: *Runtime, comptime T: type, comptime f: anytype, key: anytype, comptime toArray: fn (*Runtime, *const T) Error!Value) Error!Value {
    var stack_buf: [4096]u8 = undefined;
    var heap_buf: ?[]u8 = null;
    defer if (heap_buf) |b| rt.mem.free(b);
    var buf: []u8 = &stack_buf;
    while (true) {
        var ent: T = undefined;
        var result: ?*T = null;
        const rc = f(key, &ent, buf.ptr, buf.len, &result);
        if (rc == @intFromEnum(c.E.RANGE)) {
            const grown = try rt.mem.alloc(u8, buf.len * 2);
            if (heap_buf) |b| rt.mem.free(b);
            heap_buf = grown;
            buf = grown;
            continue;
        }
        if (rc == @intFromEnum(c.E.INTR)) continue;
        const found = result orelse return .qnil;
        return toArray(rt, found);
    }
}

fn nameArg(rt: *Runtime, key: Value) Error![:0]u8 {
    return rt.mem.dupeSentinel(u8, key.cast(RString).slice(), 0);
}

/// `Primitive.rb_etc_passwd(op, key)`
/// op 0: look up `key` (Integer uid or String name) -> Array or nil
/// op 1: getpwent -> Array or nil
/// op 2: setpwent, op 3: endpwent -> nil
pub fn builtinPasswd(rt: *Runtime, op: Value, key: Value) Error!Value {
    switch (op.toInt()) {
        0 => {
            if (key.isFixnum()) {
                const uid = std.math.cast(c.uid_t, key.toInt()) orelse return .qnil;
                return lookup(rt, c.passwd, c.getpwuid_r, uid, passwdToArray);
            }
            const name = try nameArg(rt, key);
            defer rt.mem.free(name);
            return lookup(rt, c.passwd, c.getpwnam_r, name.ptr, passwdToArray);
        },
        1 => return if (c.getpwent()) |pw| passwdToArray(rt, pw) else .qnil,
        2 => c.setpwent(),
        else => c.endpwent(),
    }
    return .qnil;
}

/// `Primitive.rb_etc_group(op, key)`: like `rb_etc_passwd`, for groups.
pub fn builtinGroup(rt: *Runtime, op: Value, key: Value) Error!Value {
    switch (op.toInt()) {
        0 => {
            if (key.isFixnum()) {
                const gid = std.math.cast(c.gid_t, key.toInt()) orelse return .qnil;
                return lookup(rt, c.group, c.getgrgid_r, gid, groupToArray);
            }
            const name = try nameArg(rt, key);
            defer rt.mem.free(name);
            return lookup(rt, c.group, c.getgrnam_r, name.ptr, groupToArray);
        },
        1 => return if (c.getgrent()) |gr| groupToArray(rt, gr) else .qnil,
        2 => c.setgrent(),
        else => c.endgrent(),
    }
    return .qnil;
}

/// `Primitive.rb_etc_sysconf(name)` -> Integer, or nil when the limit is indeterminate.
pub fn builtinSysconf(rt: *Runtime, name: Value) Error!Value {
    const n = std.math.cast(c_int, name.toInt()) orelse return errno.raise(rt, .INVAL, null, "sysconf");
    std.c._errno().* = 0;
    const ret = c.sysconf(n);
    if (ret == -1) {
        const e = errno.last();
        if (e == .SUCCESS) return .qnil;
        return errno.raise(rt, e, null, "sysconf");
    }
    return Value.fromInt(ret);
}

/// `Primitive.rb_etc_confstr(name)` -> String, or nil when the variable has no value.
pub fn builtinConfstr(rt: *Runtime, name: Value) Error!Value {
    const n = std.math.cast(c_int, name.toInt()) orelse return errno.raise(rt, .INVAL, null, "confstr");
    std.c._errno().* = 0;
    const len = confstr(n, null, 0);
    if (len == 0) {
        const e = errno.last();
        if (e == .SUCCESS) return .qnil;
        return errno.raise(rt, e, null, "confstr");
    }
    const buf = try rt.mem.alloc(u8, len);
    defer rt.mem.free(buf);
    _ = confstr(n, buf.ptr, len);
    return rt.newString(buf[0 .. len - 1]);
}

/// `Primitive.rb_etc_uname` -> [sysname, nodename, release, version, machine].
pub fn builtinUname(rt: *Runtime) Error!Value {
    const u = std.posix.uname();
    const scope = rt.newScope();
    defer scope.release();
    const h = scope.holdRef(try rt.newArray(5));
    inline for (.{ &u.sysname, &u.nodename, &u.release, &u.version, &u.machine }) |field| {
        const v = try rt.newString(std.mem.sliceTo(field, 0));
        h.get().cast(RArray).pushPresized(rt.heap, v);
    }
    return h.get();
}

/// `Primitive.rb_etc_getlogin` -> String or nil.
pub fn builtinGetlogin(rt: *Runtime) Error!Value {
    const name = getlogin() orelse return .qnil;
    return rt.newString(std.mem.span(name));
}

/// `Primitive.rb_etc_nprocessors` -> Integer.
pub fn builtinNprocessors(rt: *Runtime) Error!Value {
    const n = std.Thread.getCpuCount() catch return errno.raise(rt, errno.last(), null, "nprocessors");
    return Value.fromInt(@intCast(n));
}

const testing = std.testing;
const Process = @import("process.zig").Process;

test "ZRuby::Etc looks up the current user and group by id and by name" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\pw = ZRuby::Etc.passwd(0, Process.uid)
        \\gr = ZRuby::Etc.group(0, Process.gid)
        \\[pw[2] == Process.uid, ZRuby::Etc.passwd(0, pw[0]) == pw,
        \\ gr[2] == Process.gid, ZRuby::Etc.group(0, gr[0]) == gr, gr[3].class,
        \\ ZRuby::Etc.passwd(0, "no such user zruby"), ZRuby::Etc.group(0, -5)].inspect
    );
    try testing.expectEqualStrings("[true, true, true, true, Array, nil, nil]", v.cast(RString).slice());
}

test "ZRuby::Etc.sysconf returns limits and raises EINVAL for unknown names" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\pagesize = ZRuby::Etc.sysconf(ZRuby::Etc.sysconf_constants[8])
        \\e = begin; ZRuby::Etc.sysconf(-1); rescue Errno::EINVAL => e; e.message; end
        \\[pagesize > 0, e, ZRuby::Etc.uname.size, ZRuby::Etc.nprocessors >= 1].inspect
    );
    try testing.expectEqualStrings("[true, \"Invalid argument - sysconf\", 5, true]", v.cast(RString).slice());
}
