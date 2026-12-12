const std = @import("std");
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;
const Heap = @import("heap.zig").Heap;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const RNumeric = @import("numeric.zig").RNumeric;

pub const RRange = struct {
    header: ObjectHeader,
    fields: Value = Value.qundef,
    begin: Value,
    end: Value,
    exclude_end: bool,

    const Self = @This();

    pub fn init(rt: *Runtime, class: Value, begin: Value, end: Value, exclude_end: bool) !Value {
        const scope = rt.newScope();
        defer scope.release();
        const cls = scope.holdRef(class);
        const b = scope.holdRef(begin);
        const e = scope.holdRef(end);

        const words = try rt.heap.allocCell(@sizeOf(RRange));
        const r: *RRange = @ptrCast(words.ptr);
        r.header = .{
            .bits = .embedded(.range, cls.get()),
            .class = cls.get(),
        };
        r.fields = Value.qundef;
        r.exclude_end = exclude_end;
        const rv = Value.fromHeapPtr(r);
        rt.heap.writeRef(rv, &r.begin, b.get());
        rt.heap.writeRef(rv, &r.end, e.get());
        rv.freeze();
        return rv;
    }

    /// `Range#begin`
    fn rangeBegin(_: *Runtime, recv: Value) Error!Value {
        return recv.cast(Self).begin;
    }

    /// `Range#end` / `#last`
    fn rangeEnd(_: *Runtime, recv: Value) Error!Value {
        return recv.cast(Self).end;
    }

    /// `Range#exclude_end?`
    fn rangeExcludeEnd(_: *Runtime, recv: Value) Error!Value {
        return if (recv.cast(Self).exclude_end) Value.qtrue else Value.qfalse;
    }

    pub const BegLen = struct { beg: i64, len: i64 };

    pub fn begLen(rt: *Runtime, range: Value, len: i64) Error!?BegLen {
        const scope = rt.newScope();
        defer scope.release();
        // `to_int` on the begin can move the range before the end is read.
        const held = scope.holdRef(range);
        const b = held.get().cast(RRange).begin;
        var beg: i64 = if (b.isNil()) 0 else try RNumeric.toLong(rt, b);
        const e = held.get().cast(RRange).end;
        var end: i64 = if (e.isNil()) -1 else try RNumeric.toLong(rt, e);
        const open_end = e.isNil();
        const exclude_end = held.get().cast(RRange).exclude_end;
        if (beg < 0) {
            beg += len;
            if (beg < 0) return null;
        }
        if (end < 0) end += len;
        if (open_end or !exclude_end) end +|= 1;
        if (beg > len) return null;
        return .{ .beg = beg, .len = @max(@min(end, len) - beg, 0) };
    }

    /// `Range.allocate`
    fn rangeAlloc(rt: *Runtime, class: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const cls = scope.holdRef(class);

        const words = try rt.heap.allocCell(@sizeOf(RRange));
        const r: *RRange = @ptrCast(words.ptr);
        r.* = .{
            .header = .{
                .bits = .embedded(.range, cls.get()),
                .class = cls.get(),
            },
            .fields = Value.qundef,
            .begin = Value.qnil,
            .end = Value.qnil,
            .exclude_end = false,
        };
        return Value.fromHeapPtr(r);
    }

    /// `Primitive.rb_range_init(range, begin, end, exclude_end)`
    pub fn primRangeInit(rt: *Runtime, recv: Value, begin: Value, end: Value, exclude_end: Value) Error!Value {
        const r = recv.cast(Self);
        rt.heap.writeRef(recv, &r.begin, begin);
        rt.heap.writeRef(recv, &r.end, end);
        r.exclude_end = exclude_end.isTruthy();
        if (recv.classOf() == rt.cRange) recv.freeze();
        return recv;
    }

    pub fn initialize(rt: *Runtime) !void {
        try rt.defineAllocFunc(rt.cRange, rangeAlloc);
        try rt.defineFrozenMethod(rt.cRange, "begin", rangeBegin);
        try rt.defineFrozenMethod(rt.cRange, "end", rangeEnd);
        try rt.defineFrozenMethod(rt.cRange, "last", rangeEnd);
        try rt.defineFrozenMethod(rt.cRange, "exclude_end?", rangeExcludeEnd);
    }
};

test "an omitted range bound is nil" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `(1..)` and `(..5)` have no node on the open side, and nil is what CRuby
    // reports there. The `...` form keeps its exclusive flag either way.
    for ([_]struct { src: []const u8, want: Value }{
        .{ .src = "(1..).begin", .want = Value.fromInt(1) },
        .{ .src = "(1..).end", .want = Value.qnil },
        .{ .src = "(1..).exclude_end?", .want = Value.qfalse },
        .{ .src = "(..5).begin", .want = Value.qnil },
        .{ .src = "(..5).end", .want = Value.fromInt(5) },
        .{ .src = "(1...).exclude_end?", .want = Value.qtrue },
        .{ .src = "(1...5).end", .want = Value.fromInt(5) },
    }) |c| {
        try testing.expectEqual(c.want, try vm.evalString(mem, c.src));
    }
}

const testing = std.testing;
const Process = @import("process.zig").Process;
const RString = @import("string.zig").RString;

test "a Float Range#step yields begin + i * step, never a sum that drifts past the end" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Every expectation here was taken from CRuby.
    const out = try vm.evalString(mem,
        \\[(0.0..1.0).step(0.1).to_a, (0.0...1.0).step(0.1).to_a, (1.0..2.0).step(0.1).to_a.last, (0.0..0.3).step(0.1).to_a,
        \\ (1.0..0.0).step(-0.25).to_a, (0..1).step(0.25).to_a, (1.0...1.5).step(1.0).to_a, (1..2.5).step(0.5).to_a,
        \\ (1.0..).step(0.5).first(3), (0.1..0.5).step(0.1).map { _1 }].inspect
    );
    try testing.expectEqualStrings(
        \\[[0.0, 0.1, 0.2, 0.30000000000000004, 0.4, 0.5, 0.6000000000000001, 0.7000000000000001, 0.8, 0.9, 1.0], [0.0, 0.1, 0.2, 0.30000000000000004, 0.4, 0.5, 0.6000000000000001, 0.7000000000000001, 0.8, 0.9], 2.0, [0.0, 0.1, 0.2, 0.3], [1.0, 0.75, 0.5, 0.25, 0.0], [0.0, 0.25, 0.5, 0.75, 1.0], [1.0], [1.0, 1.5, 2.0, 2.5], [1.0, 1.5, 2.0], [0.1, 0.2, 0.30000000000000004, 0.4, 0.5]]
    , out.cast(RString).slice());
}

test "Range#include? is cover? when an end is numeric, and === is cover? always" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\def t
        \\  yield
        \\rescue => e
        \\  [e.class, e.message]
        \\end
        \\o = Object.new
        \\def o.to_int = 3
        \\[(1..3).include?(3), (1...3).include?(3), (1..3).include?(2.5), (1..3).include?(0), (1..).include?(10**30), (..5).include?(-1), (1.0..2.0).include?(1.5),
        \\ (1..3) === 2, (1...3) === 3, (1..3).cover?(4), (1..3).cover?("a"), (1..3).member?(1), (nil..nil).include?(3), t { (nil.."a").include?("b") },
        \\ (1..10**20).include?(10**19), ("a".."c").cover?("b"), ("a".."c") === "bb"].inspect
    );
    try testing.expectEqualStrings(
        \\[true, false, true, false, true, true, true, true, false, false, false, true, true, [TypeError, "cannot determine inclusion in beginless/endless ranges"], true, true, true]
    , v.cast(RString).slice());
}

test "Range is Enumerable over each, counting Integers and walking anything else with succ" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\def t
        \\  yield
        \\rescue => e
        \\  [e.class, e.message]
        \\end
        \\class V
        \\  attr_reader :n
        \\  def initialize n
        \\    @n = n
        \\  end
        \\  def succ = V.new(@n + 1)
        \\  def <=> o
        \\    @n <=> o.n
        \\  end
        \\  def inspect = "v#{@n}"
        \\end
        \\out = []
        \\rr = (1..4)
        \\r = rr.each { |i| out << i }
        \\[out, r.equal?(rr), (1...4).to_a, (1..2.5).to_a, (3..1).to_a, Array(1..3), (1..10).select { |x| x.even? },
        \\ (1..4).map { |x| x * 2 }, (1..4).inject(:+), (1..4).min, (1..4).count,
        \\ (V.new(1)..V.new(3)).to_a, (V.new(1)...V.new(3)).to_a, (V.new(3)..V.new(1)).to_a,
        \\ (1..).first(3), (1..4).first, (1...1).first(2), t { (..4).first },
        \\ t { (1.0..2).to_a }, t { (1..).to_a }, t { (..3).each { } }].inspect
    );
    try testing.expectEqualStrings(
        \\[[1, 2, 3, 4], true, [1, 2, 3], [1, 2], [], [1, 2, 3], [2, 4, 6, 8, 10], [2, 4, 6, 8], 10, 1, 4, [v1, v2, v3], [v1, v2], [], [1, 2, 3], 1, [], [RangeError, "cannot get the first element of beginless range"], [TypeError, "can't iterate from Float"], [RangeError, "cannot convert endless range to an array"], [TypeError, "can't iterate from NilClass"]]
    , v.cast(RString).slice());
}

test "a range literal checks that its ends compare, unless both are Fixnums" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\def mk a, b; a..b; end
        \\bad = begin; mk(1, "a"); rescue ArgumentError => e; e.message; end
        \\nometh = begin; mk(BasicObject.new, 1); rescue NoMethodError => e; e.message; end
        \\[bad, nometh, mk(1, 3), mk("a", "c").to_a, mk(nil, "a")].inspect
    );
    try testing.expectEqualStrings(
        \\["bad value for range", "undefined method '<=>' for an instance of BasicObject", 1..3, ["a", "b", "c"], .."a"]
    , out.cast(RString).slice());
}

test "Range#inspect drops a nil bound unless both are, and to_s uses each bound's to_s" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const cases = [_][2][]const u8{
        .{ "(1..2).inspect", "1..2" },
        .{ "(\"a\"...\"c\").inspect", "\"a\"...\"c\"" },
        .{ "(1..).inspect", "1.." },
        .{ "(..1).inspect", "..1" },
        .{ "(nil...nil).inspect", "nil...nil" },
        .{ "(\"a\"..\"b\").to_s", "a..b" },
        .{ "(1..).to_s", "1.." },
        // The guard is the one Array#inspect holds, so the cycle stops at the Range.
        .{ "a = []; r = (a..a); a << r; r.inspect", "[(... .. ...)]..[(... .. ...)]" },
    };
    for (cases) |case| {
        const out = try vm.evalString(mem, case[0]);
        try testing.expectEqualStrings(case[1], out.cast(RString).slice());
    }
}

test "Range#step counts its elements, as CRuby's arith_seq_size does" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Every expectation here was taken from CRuby, Float steps included, where
    // the count allows for rounding error in (end - begin) / step.
    const out = try vm.evalString(mem,
        \\[(1..10).step(3), (1...10).step(3), (1...10).step(9), (1..10).step(9), (10..1).step(2), (10..1).step(-3), (10...1).step(-3),
        \\ (10...1).step(-9), (1..1).step(5), (1...1).step(5), (1..).step(2), (1.0..2.0).step(0.5), (1.0...2.0).step(0.5), (0.0..1.0).step(0.1),
        \\ (0.0...1.0).step(0.1), (1r..2r).step(1/3r), (1..2.5).step(0.5), (0..1).step(0.1)].map(&:size).inspect
    );
    try testing.expectEqualStrings("[4, 3, 1, 2, 0, 4, 3, 1, 1, 0, Infinity, 3, 2, 11, 10, 4, 4, 11]", out.cast(RString).slice());
}
