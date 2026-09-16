const std = @import("std");
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;
const Heap = @import("heap.zig").Heap;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RString = @import("string.zig").RString;

pub const RIO = struct {
    header: ObjectHeader,
    fd: i32,
    autoclose: bool,

    pub fn init(rt: *Runtime, class: Value, fd: i32, autoclose: bool) !Value {
        const scope = rt.newScope();
        defer scope.release();
        const cls = scope.holdRef(class);

        const words = try rt.heap.allocCell(@sizeOf(RIO));
        const obj: *RIO = @ptrCast(words.ptr);
        obj.* = .{
            .header = .{ .bits = .{ .layout = .io }, .class = cls.get() },
            .fd = fd,
            .autoclose = autoclose,
        };
        const v = Value.fromHeapPtr(obj);
        if (autoclose) rt.heap.registerFinalizer(v);
        return v;
    }

    pub fn closeFd(self: *RIO) void {
        if (self.fd >= 0) {
            _ = std.c.close(self.fd);
            self.fd = -1;
        }
    }
};

pub fn finalizeIO(v: Value) void {
    const rio = v.cast(RIO);
    if (rio.autoclose) rio.closeFd();
}

/// The IO write chokepoint. Blocking today; the future park point.
pub fn write(fd: i32, bytes: []const u8) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = std.c.write(fd, bytes.ptr + off, bytes.len - off);
        if (n <= 0) return error.WriteFailed;
        off += @intCast(n);
    }
}

pub fn read(fd: i32, buf: []u8) !usize {
    const n = std.c.read(fd, buf.ptr, buf.len);
    if (n < 0) return error.ReadFailed;
    return @intCast(n);
}

pub fn open(path_z: [*:0]const u8, oflag: std.c.O, mode: c_uint) i32 {
    return std.c.open(path_z, oflag, mode);
}

pub fn builtinIoWrite(rt: *Runtime, args: []const Value) Error!Value {
    const rio = try castIO(rt, args[0]);
    if (!args[1].isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(args[1])});
    }
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");

    const bytes = args[1].cast(RString).slice();
    write(rio.fd, bytes) catch return rt.raiseWith(rt.eIOError, "IO write failed");
    return Value.fromInt(@intCast(bytes.len));
}

pub fn builtinIoRead(rt: *Runtime, args: []const Value) Error!Value {
    const rio = try castIO(rt, args[0]);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");

    var cap: usize = 4096;
    var buf = try rt.mem.alloc(u8, cap);
    defer rt.mem.free(buf);
    var len: usize = 0;
    while (true) {
        if (len == cap) {
            cap *= 2;
            buf = try rt.mem.realloc(buf, cap);
        }
        const n = read(rio.fd, buf[len..cap]) catch return rt.raiseWith(rt.eIOError, "IO read failed");
        if (n == 0) break;
        len += n;
    }
    return try rt.newString(buf[0..len]);
}

pub fn builtinIoClose(rt: *Runtime, args: []const Value) Error!Value {
    (try castIO(rt, args[0])).closeFd();
    return Value.qnil;
}

pub fn builtinIoClosed(rt: *Runtime, args: []const Value) Error!Value {
    return Value.fromBool((try castIO(rt, args[0])).fd < 0);
}

pub fn builtinFileOpen(rt: *Runtime, args: []const Value) Error!Value {
    if (!args[0].isString()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(args[0])});
    if (!args[1].isString()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(args[1])});
    const mode = args[1].cast(RString).slice();
    const oflag = parseMode(mode) orelse return rt.raisef(rt.eArgumentError, "invalid access mode {s}", .{mode});

    const path = args[0].cast(RString).slice();
    var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len >= pathbuf.len) return rt.raiseWith(rt.eArgumentError, "path too long");
    @memcpy(pathbuf[0..path.len], path);
    pathbuf[path.len] = 0;
    const path_len = path.len;

    var attempt: u8 = 0;
    while (true) {
        const fd = open(@ptrCast(&pathbuf), oflag, @as(c_uint, 0o644));
        if (fd >= 0) return RIO.init(rt, rt.cFile, fd, true);

        const e = std.c.errno(fd);
        if ((e == .MFILE or e == .NFILE) and attempt < 3) {
            attempt += 1;
            rt.gcForFd();
            continue;
        }
        // No `strerror` in this std.c; the errno tag (`NOENT`, `ACCES`, …) is the best
        // portable message. CRuby would raise the matching `Errno::*` — a refinement
        // for when ZRuby grows the `Errno` namespace.
        return rt.raisef(rt.eIOError, "cannot open {s} ({s})", .{ pathbuf[0..path_len], @tagName(e) });
    }
}

fn castIO(rt: *Runtime, v: Value) Error!*RIO {
    if (!v.isIO()) return rt.raisef(rt.eTypeError, "not an IO: {s}", .{rt.nameOfClassOf(v)});
    return v.cast(RIO);
}

fn parseMode(mode: []const u8) ?std.c.O {
    const m = if (mode.len > 0 and mode[mode.len - 1] == 'b') mode[0 .. mode.len - 1] else mode;
    const eql = std.mem.eql;
    if (eql(u8, m, "r")) return .{ .ACCMODE = .RDONLY };
    if (eql(u8, m, "r+")) return .{ .ACCMODE = .RDWR };
    if (eql(u8, m, "w")) return .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true };
    if (eql(u8, m, "w+")) return .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true };
    if (eql(u8, m, "a")) return .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true };
    if (eql(u8, m, "a+")) return .{ .ACCMODE = .RDWR, .CREAT = true, .APPEND = true };
    return null;
}

pub fn builtinStrEndsWithNl(_: *Runtime, args: []const Value) Error!Value {
    const s = args[0].cast(RString).slice();
    return Value.fromBool(s.len > 0 and s[s.len - 1] == '\n');
}
