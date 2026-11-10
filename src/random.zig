const std = @import("std");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RNumeric = @import("numeric.zig").RNumeric;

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
    rt.io.randomSecure(buf) catch return rt.raiseWith(rt.eRuntimeError, "failed to get urandom");
    return rt.newStringIn(buf, .ascii_8bit);
}

/// `Primitive.rb_random_int(max)` -> an Integer in `0...max`.
pub fn builtinRandomInt(rt: *Runtime, max_arg: Value) Error!Value {
    if (!max_arg.isFixnum()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(max_arg)});
    }
    const max = max_arg.toInt();
    if (max <= 0) return rt.raisef(rt.eArgumentError, "invalid argument - {d}", .{max});
    return Value.fromInt(@intCast(rt.prng.random().uintLessThan(u64, @intCast(max))));
}

/// `Primitive.rb_random_float()` -> a Float in `0.0...1.0`.
pub fn builtinRandomFloat(rt: *Runtime) Error!Value {
    return RNumeric.newFloat(rt, rt.prng.random().float(f64));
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

test "rand returns an Integer below its bound or a Float below 1.0" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\ints = 200.times.map { rand(7) }
        \\floats = 50.times.map { rand }
        \\[ints.all? { |i| Integer === i && i >= 0 && i < 7 }, ints.any? { |i| i != ints[0] },
        \\ floats.all? { |f| Float === f && f >= 0.0 && f < 1.0 }, Random.rand(1)].inspect
    );
    try testing.expectEqualStrings("[true, true, true, 0]", out.cast(RString).slice());

    const neg = try vm.expectRaises(mem, vm.eArgumentError(), "rand(-3)");
    try testing.expectEqualStrings("invalid argument - -3", neg.getMessage().?.slice());
}
