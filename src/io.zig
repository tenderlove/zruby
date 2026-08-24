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

    pub fn init(mem: *Heap, class: Value, fd: i32) !Value {
        const scope = mem.scope();
        defer scope.release();
        const cls = scope.holdRef(class);

        const words = try mem.allocCell(@sizeOf(RIO));
        const obj: *RIO = @ptrCast(words.ptr);
        obj.* = .{
            .header = .{ .bits = .{ .layout = .io }, .class = cls.get() },
            .fd = fd,
        };
        return Value.fromHeapPtr(obj);
    }
};

/// The IO write chokepoint. Blocking today; the future park point.
pub fn write(fd: i32, bytes: []const u8) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = std.c.write(fd, bytes.ptr + off, bytes.len - off);
        if (n <= 0) return error.WriteFailed;
        off += @intCast(n);
    }
}

/// `Primitive.rb_builtin_io_write(io, str)` — write `str`'s bytes to `io`'s fd,
/// answering the byte count as `IO#write` does.
pub fn builtinIoWrite(rt: *Runtime, args: []const Value) Error!Value {
    if (!args[0].isIO()) {
        return rt.raisef(rt.eTypeError, "not an IO: {s}", .{rt.nameOfClassOf(args[0])});
    }
    if (!args[1].isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(args[1])});
    }

    const bytes = args[1].cast(RString).slice();
    write(args[0].cast(RIO).fd, bytes) catch return rt.raiseWith(rt.eStandardError, "IO write failed");
    return Value.fromInt(@intCast(bytes.len));
}

/// `Primitive.rb_builtin_str_ends_with_nl(str)` — true if `str` ends in "\n",
/// which is what lets `puts` avoid a doubled newline.
pub fn builtinStrEndsWithNl(_: *Runtime, args: []const Value) Error!Value {
    const s = args[0].cast(RString).slice();
    return Value.fromBool(s.len > 0 and s[s.len - 1] == '\n');
}
