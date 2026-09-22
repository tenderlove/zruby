const std = @import("std");
const builtin = @import("builtin");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;

/// `Primitive.rb_random_urandom(n)` -> an `n`-byte binary String from the OS.
pub fn builtinRandomUrandom(rt: *Runtime, n_arg: Value) Error!Value {
    if (!n_arg.isFixnum()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(n_arg)});
    }
    const n = n_arg.toInt();
    if (n < 0) return rt.raiseWith(rt.eArgumentError, "negative string size");
    if (n == 0) return rt.newStringIn("", .ascii_8bit);

    const buf = try rt.mem.alloc(u8, @intCast(n));
    defer rt.mem.free(buf);
    fill(buf) catch return rt.raiseWith(rt.eRuntimeError, "failed to get urandom");
    return rt.newStringIn(buf, .ascii_8bit);
}

/// Fill `buf` from the OS. `arc4random_buf` where the platform has it — which is
/// every BSD, macOS, and glibc from 2.36 — and `/dev/urandom` where it does not.
/// `std.c.arc4random_buf` is `void` on those older targets, so the choice is made
/// at comptime and only one branch is compiled.
fn fill(buf: []u8) !void {
    if (@TypeOf(std.c.arc4random_buf) != void) {
        std.c.arc4random_buf(buf.ptr, buf.len);
        return;
    }

    const fd = std.c.open("/dev/urandom", .{ .ACCMODE = .RDONLY }, @as(c_uint, 0));
    if (fd < 0) return error.NoEntropySource;
    defer _ = std.c.close(fd);

    var off: usize = 0;
    while (off < buf.len) {
        const got = std.c.read(fd, buf[off..].ptr, buf.len - off);
        if (got > 0) {
            off += @intCast(got);
        } else if (got == 0) {
            return error.NoEntropySource;
        } else switch (std.c.errno(got)) {
            .INTR => {},
            else => return error.NoEntropySource,
        }
    }
}

const testing = std.testing;
const Process = @import("process.zig").Process;
const RString = @import("string.zig").RString;

test "Random.urandom answers the asked-for number of binary bytes" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ s = Random.urandom(16)
        \\ s.is_a?(String) && s.length.equal?(16) && s.encoding.to_s == "ASCII-8BIT"
    ));
    try testing.expectEqual(Value.fromInt(0), try vm.evalString(mem, "Random.urandom(0).length"));

    // Not a proof of randomness — a pin against handing back a fixed buffer, which
    // 32 bytes agreeing twice would mean.
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem,
        \\ Random.urandom(32) == Random.urandom(32)
    ));
}

test "Random.urandom refuses a negative length and a non-Integer" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const neg = try vm.expectRaises(mem, vm.eArgumentError(), "Random.urandom(-1)");
    try testing.expectEqualStrings("negative string size", neg.getMessage().?.slice());
    const bad = try vm.expectRaises(mem, vm.eTypeError(), "Random.urandom('x')");
    try testing.expectEqualStrings("no implicit conversion of String into Integer", bad.getMessage().?.slice());
}
