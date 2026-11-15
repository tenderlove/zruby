const std = @import("std");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RString = @import("string.zig").RString;
const RNumeric = @import("numeric.zig").RNumeric;

pub fn builtinCmpint(rt: *Runtime, cmp: Value, a: Value, b: Value) Error!Value {
    if (cmp.isNil()) return cmperr(rt, a, b);
    if (cmp.isFixnum()) return Value.fromInt(std.math.sign(cmp.toInt()));
    if ((try rt.callRuby(cmp, ">", &.{Value.fromInt(0)})).isTruthy()) return Value.fromInt(1);
    if ((try rt.callRuby(cmp, "<", &.{Value.fromInt(0)})).isTruthy()) return Value.fromInt(-1);
    return Value.fromInt(0);
}

pub fn cmperr(rt: *Runtime, a: Value, b: Value) Error {
    var buf: [128]u8 = undefined;
    return rt.raisef(rt.eArgumentError, "comparison of {s} with {s} failed: comparator returned nil", .{ rt.nameOfClassOf(a), describe(rt, &buf, b) });
}

/// How CRuby names an operand in an error: a special constant by its value, anything
/// else by its class.
pub fn describe(rt: *Runtime, buf: *[128]u8, b: Value) []const u8 {
    return if (b.isHeapObject())
        rt.nameOfClassOf(b)
    else if (b.isNil())
        "nil"
    else if (b == Value.qtrue)
        "true"
    else if (b == Value.qfalse)
        "false"
    else if (b.isFixnum())
        std.fmt.bufPrint(buf, "{d}", .{b.toInt()}) catch unreachable
    else if (b.isFloat())
        RNumeric.formatFloat(buf[0..66], b.floatValue())
    else if (b.isSymbol())
        std.fmt.bufPrint(buf, ":{s}", .{rt.shared.symbols.nameOf(b.toSymbolId())}) catch rt.shared.symbols.nameOf(b.toSymbolId())
    else
        rt.nameOfClassOf(b);
}

const testing = std.testing;
const Process = @import("process.zig").Process;
const expectInts = @import("array.zig").expectInts;

// The answers are 1/0 rather than booleans so a whole row checks in one `expectInts`.
const user_class =
    \\class V
    \\  include Comparable
    \\  attr_reader :n
    \\  def initialize(n); @n = n; end
    \\  def <=>(o); o.is_a?(V) ? n <=> o.n : nil; end
    \\end
    \\def b(x) = x ? 1 : 0
    \\
;

test "Comparable derives the relational operators from <=>" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try expectInts(&.{ 1, 1, 0, 0, 1, 0, 0, 1, 0 }, try vm.evalString(mem, user_class ++
        \\a = V.new(1)
        \\c = V.new(2)
        \\[b(a < c), b(a <= c), b(a > c), b(a >= c), b(a == V.new(1)), b(a == c),
        \\ b(a == 3), b(V.new(5).between?(a, V.new(9))), b(V.new(0).between?(a, c))]
    ));
}

test "Comparable#== answers false where <=> answers nil, but the operators raise" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const ex = try vm.expectRaises(mem, vm.eArgumentError(), user_class ++ "V.new(1) < 3");
    try testing.expectEqualStrings("comparison of V with 3 failed: comparator returned nil", ex.getMessage().?.slice());
    const ex2 = try vm.expectRaises(mem, vm.eArgumentError(), user_class ++ "V.new(1) <= Object.new");
    try testing.expectEqualStrings("comparison of V with Object failed: comparator returned nil", ex2.getMessage().?.slice());
}

test "a <=> answer that is not a Fixnum is asked for its sign" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try expectInts(&.{ 1, 0, 0 }, try vm.evalString(mem,
        \\class W
        \\  include Comparable
        \\  def <=>(o) = 2.5
        \\end
        \\def b(x) = x ? 1 : 0
        \\[b(W.new > 1), b(W.new == 1), b(W.new < 1)]
    ));
}

test "Comparable#clamp takes a pair or a Range, either end open" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try expectInts(&.{ 10, 1, 5, 10, 1, 3, 7 }, try vm.evalString(mem,
        \\[15.clamp(1, 10), -1.clamp(1, 10), 5.clamp(1..10), 15.clamp(..10), 0.clamp(1..),
        \\ 3.clamp(1, nil), 7.clamp(nil, nil)]
    ));
    try testing.expectEqualStrings("b", (try vm.evalString(mem, "\"z\".clamp(\"a\", \"b\")")).cast(RString).slice());

    const cases = [_]struct { src: []const u8, msg: []const u8 }{
        .{ .src = "3.clamp(1...5)", .msg = "cannot clamp with an exclusive range" },
        .{ .src = "3.clamp(5, 1)", .msg = "min argument must be less than or equal to max argument" },
        .{ .src = "3.clamp(1, 2, 3)", .msg = "wrong number of arguments (given 3, expected 1..2)" },
    };
    for (cases) |c| {
        const ex = try vm.expectRaises(mem, vm.eArgumentError(), c.src);
        try testing.expectEqualStrings(c.msg, ex.getMessage().?.slice());
    }
    const ex = try vm.expectRaises(mem, vm.eTypeError(), "3.clamp(nil)");
    try testing.expectEqualStrings("wrong argument type nil (expected Range)", ex.getMessage().?.slice());
}

test "Integer, Float and String compare with <=> and get the rest from Comparable" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try expectInts(&.{ -1, 1, 0, -1, 1, 0, -1 }, try vm.evalString(mem,
        \\[1 <=> 2, 2.5 <=> 2, 2 <=> 2.0, "a" <=> "b", "b" <=> "a", "a" <=> "a", "a" <=> "ab"]
    ));
    // Not comparable is nil, not an error.
    try testing.expect((try vm.evalString(mem, "1 <=> \"x\"")).isNil());
    try testing.expect((try vm.evalString(mem, "\"a\" <=> 1")).isNil());
    // Float has no `<=` of its own; Comparable supplies it. And Integer/Float keep a
    // native `==`, so mixed equality is numeric rather than identity.
    try expectInts(&.{ 1, 1, 1, 0, 1 }, try vm.evalString(mem,
        \\def b(x) = x ? 1 : 0
        \\[b(1.5 <= 2.5), b(2 == 2.0), b(2.0 == 2), b(2 == "2"), b("b".between?("a", "c"))]
    ));
}

test "the comparison error names an immediate by its inspect and an object by its class" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const class =
        \\class N
        \\  include Comparable
        \\  def <=>(o) = nil
        \\end
        \\
    ;
    const cases = [_]struct { rhs: []const u8, shown: []const u8 }{
        .{ .rhs = "1.5", .shown = "1.5" },
        .{ .rhs = ":sym", .shown = ":sym" },
        .{ .rhs = "true", .shown = "true" },
        .{ .rhs = "nil", .shown = "nil" },
        .{ .rhs = "42", .shown = "42" },
        .{ .rhs = "\"s\"", .shown = "String" },
    };
    inline for (cases) |c| {
        const ex = try vm.expectRaises(mem, vm.eArgumentError(), class ++ "N.new < " ++ c.rhs);
        try testing.expectEqualStrings("comparison of N with " ++ c.shown ++ " failed: comparator returned nil", ex.getMessage().?.slice());
    }
}

test "a <=> answer with no type atom gets past the nil check" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A Range is in no TypeSet, so only a *negated* check lets it through: it reaches
    // `rb_cmpint`, which asks it `> 0` and fails the way CRuby does.
    _ = try vm.expectRaises(mem, vm.vm.rt.eNoMethodError,
        \\class R
        \\  include Comparable
        \\  def <=>(o) = (1..2)
        \\end
        \\R.new > 1
    );
}
