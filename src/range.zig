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
        r.header = .{ .bits = .{ .layout = .range }, .class = cls.get() };
        r.exclude_end = exclude_end;
        const rv = Value.fromHeapPtr(r);
        rt.heap.writeRef(rv, &r.begin, b.get());
        rt.heap.writeRef(rv, &r.end, e.get());
        rv.freeze();
        return rv;
    }

    /// `Range#begin` / `#first`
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

    pub fn begLen(rt: *Runtime, range: *const RRange, len: i64) Error!?BegLen {
        var beg: i64 = if (range.begin.isNil()) 0 else try RNumeric.toLong(rt, range.begin);
        var end: i64 = if (range.end.isNil()) -1 else try RNumeric.toLong(rt, range.end);
        if (beg < 0) {
            beg += len;
            if (beg < 0) return null;
        }
        if (end < 0) end += len;
        if (range.end.isNil() or !range.exclude_end) end +|= 1;
        if (beg > len) return null;
        return .{ .beg = beg, .len = @max(@min(end, len) - beg, 0) };
    }

    pub fn initialize(rt: *Runtime) !void {
        try rt.defineMethod(rt.cRange, "begin", rangeBegin);
        try rt.defineMethod(rt.cRange, "first", rangeBegin);
        try rt.defineMethod(rt.cRange, "end", rangeEnd);
        try rt.defineMethod(rt.cRange, "last", rangeEnd);
        try rt.defineMethod(rt.cRange, "exclude_end?", rangeExcludeEnd);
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
