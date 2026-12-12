const std = @import("std");
const builtin = @import("builtin");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RString = @import("string.zig").RString;
const RArray = @import("array.zig").RArray;
const errno = @import("errno.zig");
const TypeSet = @import("object.zig").TypeSet;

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
/// Returns nil when there is no such entry.
fn lookup(rt: *Runtime, comptime T: type, comptime f: anytype, comptime fname: []const u8, key: anytype, comptime toArray: fn (*Runtime, *const T) Error!Value) Error!Value {
    var stack_buf: [4096]u8 = undefined;
    var heap_buf: ?[]u8 = null;
    defer if (heap_buf) |b| rt.mem.free(b);
    var buf: []u8 = &stack_buf;
    while (true) {
        var ent: T = undefined;
        var result: ?*T = null;
        const rc = f(key, &ent, buf.ptr, buf.len, &result);
        if (result) |found| return toArray(rt, found);
        const e: c.E = @fromBackingInt(@intCast(rc));
        switch (e) {
            .RANGE => {
                const grown = try rt.mem.alloc(u8, buf.len * 2);
                if (heap_buf) |b| rt.mem.free(b);
                heap_buf = grown;
                buf = grown;
            },
            .INTR => {},
            // POSIX lets these mean "no such entry", like 0 does.
            .SUCCESS, .NOENT, .SRCH, .BADF, .PERM => return .qnil,
            else => return errno.raise(rt, e, null, fname),
        }
    }
}

/// Copies the strings a `get*ent` entry points at, which live in a libc buffer
/// that the next call on any thread overwrites.
const StrCopier = struct {
    buf: []u8,
    pos: usize = 0,

    fn size(s: ?[*:0]const u8) usize {
        return cString(s).len + 1;
    }

    fn copy(self: *StrCopier, s: ?[*:0]const u8) [*:0]const u8 {
        const src = cString(s);
        const dst = self.buf[self.pos..][0 .. src.len + 1];
        @memcpy(dst[0..src.len], src);
        dst[src.len] = 0;
        self.pos += dst.len;
        return dst[0..src.len :0].ptr;
    }
};

/// Guards the process-wide `get*ent` iterators, which Ractors on other threads share.
var ent_lock: std.atomic.Mutex = .unlocked;

fn lockEnt() void {
    while (!ent_lock.tryLock()) std.Thread.yield() catch {};
}

const passwd_strs = if (is_darwin)
    .{ "name", "passwd", "class", "gecos", "dir", "shell" }
else
    .{ "name", "passwd", "gecos", "dir", "shell" };

fn getpwent(rt: *Runtime) Error!Value {
    var buf: []u8 = &.{};
    defer rt.mem.free(buf);
    var copy: c.passwd = undefined;
    {
        lockEnt();
        defer ent_lock.unlock();
        const pw = c.getpwent() orelse return .qnil;
        copy = pw.*;
        var total: usize = 0;
        inline for (passwd_strs) |f| total += StrCopier.size(@field(pw, f));
        buf = try rt.mem.alloc(u8, total);
        var sc: StrCopier = .{ .buf = buf };
        inline for (passwd_strs) |f| @field(copy, f) = sc.copy(@field(pw, f));
    }
    return passwdToArray(rt, &copy);
}

fn getgrent(rt: *Runtime) Error!Value {
    var buf: []u8 = &.{};
    defer rt.mem.free(buf);
    var members: ?[:null]?[*:0]const u8 = null;
    defer if (members) |m| rt.mem.free(m);
    var copy: c.group = undefined;
    {
        lockEnt();
        defer ent_lock.unlock();
        const gr = c.getgrent() orelse return .qnil;
        copy = gr.*;
        var count: usize = 0;
        var total = StrCopier.size(gr.name) + StrCopier.size(gr.passwd);
        while (gr.mem[count]) |m| : (count += 1) total += StrCopier.size(m);
        buf = try rt.mem.alloc(u8, total);
        const copied = try rt.mem.allocSentinel(?[*:0]const u8, count, null);
        members = copied;
        var sc: StrCopier = .{ .buf = buf };
        copy.name = sc.copy(gr.name);
        copy.passwd = sc.copy(gr.passwd);
        for (copied, 0..) |*m, i| m.* = sc.copy(gr.mem[i]);
        copy.mem = copied.ptr;
    }
    return groupToArray(rt, &copy);
}

fn lockedEnt(comptime f: fn () callconv(.c) void) void {
    lockEnt();
    defer ent_lock.unlock();
    f();
}

fn nameArg(rt: *Runtime, key: Value) Error![:0]u8 {
    const name = key.cast(RString).slice();
    if (std.mem.indexOfScalar(u8, name, 0) != null) return rt.raiseWith(rt.eArgumentError, "string contains null byte");
    return rt.mem.dupeSentinel(u8, name, 0);
}

/// `Primitive.rb_etc_passwd(op, key)`
/// op 0: look up `key` (Integer uid or String name) -> Array or nil
/// op 1: getpwent -> Array or nil
/// op 2: setpwent, op 3: endpwent -> nil
pub fn builtinPasswd(rt: *Runtime, op: Value, key: Value) Error!Value {
    switch (op.toInt()) {
        0 => {
            if (key.isString()) {
                const name = try nameArg(rt, key);
                defer rt.mem.free(name);
                return lookup(rt, c.passwd, c.getpwnam_r, "getpwnam_r", name.ptr, passwdToArray);
            }
            const uid = try idArg(rt, c.uid_t, key);
            return lookup(rt, c.passwd, c.getpwuid_r, "getpwuid_r", uid, passwdToArray);
        },
        1 => return getpwent(rt),
        2 => lockedEnt(c.setpwent),
        else => lockedEnt(c.endpwent),
    }
    return .qnil;
}

/// `Primitive.rb_etc_group(op, key)`: like `rb_etc_passwd`, for groups.
pub fn builtinGroup(rt: *Runtime, op: Value, key: Value) Error!Value {
    switch (op.toInt()) {
        0 => {
            if (key.isString()) {
                const name = try nameArg(rt, key);
                defer rt.mem.free(name);
                return lookup(rt, c.group, c.getgrnam_r, "getgrnam_r", name.ptr, groupToArray);
            }
            const gid = try idArg(rt, c.gid_t, key);
            return lookup(rt, c.group, c.getgrgid_r, "getgrgid_r", gid, groupToArray);
        },
        1 => return getgrent(rt),
        2 => lockedEnt(c.setgrent),
        else => lockedEnt(c.endgrent),
    }
    return .qnil;
}

/// A sysconf/confstr name, range-checked like an `int` argument.
fn confName(rt: *Runtime, name: Value) Error!c_int {
    if (name.isBignum()) return rt.raiseWith(rt.eRangeError, "bignum too big to convert into 'long'");
    if (!name.isFixnum()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{TypeSet.conversionName(rt, name)});
    const n = name.toInt();
    if (n > std.math.maxInt(c_int)) return rt.raisef(rt.eRangeError, "integer {d} too big to convert to 'int'", .{n});
    if (n < std.math.minInt(c_int)) return rt.raisef(rt.eRangeError, "integer {d} too small to convert to 'int'", .{n});
    return @intCast(n);
}

/// A uid or gid, range-checked like an `unsigned int` argument; -1 wraps to the maximum id.
fn idArg(rt: *Runtime, comptime T: type, key: Value) Error!T {
    if (key.isBignum()) return rt.raiseWith(rt.eRangeError, "bignum too big to convert into 'unsigned long'");
    if (!key.isFixnum()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{TypeSet.conversionName(rt, key)});
    const n = key.toInt();
    if (n > std.math.maxInt(T)) return rt.raisef(rt.eRangeError, "integer {d} too big to convert to 'unsigned int'", .{n});
    if (n < std.math.minInt(i32)) return rt.raisef(rt.eRangeError, "integer {d} too small to convert to 'unsigned int'", .{n});
    return @truncate(@as(u64, @bitCast(n)));
}

/// `Primitive.rb_etc_sysconf(name)` -> Integer, or nil when the limit is indeterminate.
pub fn builtinSysconf(rt: *Runtime, name: Value) Error!Value {
    const n = try confName(rt, name);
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
    const n = try confName(rt, name);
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

test "ZRuby::Etc range-checks ids and sysconf names and rejects NUL in names" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\err = ->(&b) { begin; b.(); rescue => e; [e.class, e.message]; end }
        \\[err.() { ZRuby::Etc.passwd(0, 2**70) }, err.() { ZRuby::Etc.group(0, 2**32) },
        \\ err.() { ZRuby::Etc.sysconf(2**70) }, err.() { ZRuby::Etc.confstr(-2**32) },
        \\ err.() { ZRuby::Etc.passwd(0) }, ZRuby::Etc.passwd(0, -1),
        \\ err.() { ZRuby::Etc.passwd(0, "root\0x") }, err.() { ZRuby::Etc.group(0, "wheel\0x") }].inspect
    );
    try testing.expectEqualStrings(
        "[[RangeError, \"bignum too big to convert into 'unsigned long'\"], " ++
            "[RangeError, \"integer 4294967296 too big to convert to 'unsigned int'\"], " ++
            "[RangeError, \"bignum too big to convert into 'long'\"], " ++
            "[RangeError, \"integer -4294967296 too small to convert to 'int'\"], " ++
            "[TypeError, \"no implicit conversion of nil into Integer\"], nil, " ++
            "[ArgumentError, \"string contains null byte\"], [ArgumentError, \"string contains null byte\"]]",
        v.cast(RString).slice(),
    );
}

test "ZRuby::Etc walks the passwd and group databases" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\ZRuby::Etc.passwd(2)
        \\users = []
        \\while (pw = ZRuby::Etc.passwd(1)); users << pw; end
        \\ZRuby::Etc.passwd(3)
        \\ZRuby::Etc.group(2)
        \\groups = []
        \\while (gr = ZRuby::Etc.group(1)); groups << gr; end
        \\ZRuby::Etc.group(3)
        \\[users.any? { it[2] == Process.uid }, groups.any? { it[2] == Process.gid },
        \\ groups.all? { it[3].all?(String) }].inspect
    );
    try testing.expectEqualStrings("[true, true, true]", v.cast(RString).slice());
}
