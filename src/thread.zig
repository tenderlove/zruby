const std = @import("std");
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const interp = @import("backends/vm/interpreter.zig");
const VM = interp.VM;
const Value = @import("value.zig").Value;
const Heap = @import("heap.zig").Heap;

pub const RThread = struct {
    header: ObjectHeader,
    fields: Value,

    pub fn threadCurrent(rt: *Runtime, _: Value) Error!Value {
        return rt.current_thread;
    }

    pub fn threadMain(rt: *Runtime, _: Value) Error!Value {
        return rt.main_thread;
    }

    const Self = @This();

    pub fn init(mem: *Heap, class: Value) !Value {
        const scope = mem.scope();
        defer scope.release();
        const cls = scope.holdRef(class);

        const words = try mem.allocCell(@sizeOf(Self));
        const thread: *Self = @ptrCast(words.ptr);
        thread.* = .{
            .header = .{
                .bits = .{
                    .layout = .thread,
                    .shape = .{ .id = .root, .layout = .embedded, .capacity = 1 },
                },
                .class = cls.get(),
            },
            .fields = Value.qundef,
        };
        return Value.fromHeapPtr(thread);
    }

    pub fn initialize(rt: *Runtime) !void {
        try rt.defineSingletonMethod(rt.cThread, "current", threadCurrent);
        try rt.defineSingletonMethod(rt.cThread, "main", threadMain);

        rt.main_thread = try Self.init(&rt.heap, rt.cThread);
        rt.current_thread = rt.main_thread;
    }
};

const testing = std.testing;

test "defined?(Thread)" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem, "!!defined?(Thread)");
    try testing.expectEqual(Value.qtrue, result);
}

test "Thread.current" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem, "Thread.current.is_a?(Thread)");
    try testing.expectEqual(Value.qtrue, result);
}

test "Thread.current == Thread.main" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem, "Thread.current == Thread.main");
    try testing.expectEqual(Value.qtrue, result);
}
