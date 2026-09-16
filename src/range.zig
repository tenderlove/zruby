const std = @import("std");
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;
const Heap = @import("heap.zig").Heap;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;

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
