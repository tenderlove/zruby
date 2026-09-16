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
