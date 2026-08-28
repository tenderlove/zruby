const std = @import("std");
const Value = @import("value.zig").Value;
const Heap = @import("heap.zig").Heap;
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const RClass = @import("class.zig").RClass;

pub const RException = struct {
    header: ObjectHeader,
    /// A `String`, or `nil` when raised without one.
    message: Value,

    pub fn init(mem: *Heap, class: Value, message: Value) !Value {
        const scope = mem.scope();
        defer scope.release();
        // Track cls and msg pointers
        const cls = scope.holdRef(class);
        const msg = scope.holdRef(message);

        const words = try mem.allocCell(@sizeOf(RException));
        const exc: *RException = @ptrCast(words.ptr);
        exc.* = .{
            .header = .{ .bits = .{ .layout = .exception }, .class = cls.get() },
            .message = msg.get(),
        };
        return Value.fromHeapPtr(exc);
    }

    pub fn initialize(rt: *Runtime) !void {
        try rt.defineAllocFunc(rt.cException, exceptionAlloc);
        try rt.defineMethod(rt.cException, "message", excMessage);
        try rt.defineMethod(rt.mKernel, "raise", kernelRaise);
    }

    fn exceptionAlloc(rt: *Runtime, class: Value) Error!Value {
        return RException.init(&rt.heap, class, .qnil);
    }

    /// `Exception#message`.
    fn excMessage(rt: *Runtime, recv: Value) Error!Value {
        const exc = recv.cast(RException);
        if (exc.message.isHeapObject()) return exc.message;
        return rt.classOf(recv).cast(RClass).classpath;
    }

    /// `Kernel#raise`. Sets `errinfo` and reports `error.RubyException`; the
    fn kernelRaise(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        _ = recv;
        const exc = switch (args.len) {
            0 => try RException.init(&rt.heap, rt.eRuntimeError, .qnil),
            1 => blk: {
                const arg = args[0];
                if (arg.isClass()) break :blk try rt.newException(arg, .qnil);
                // A string, or an already-built exception being re-raised. The
                // latter is what a `rescue`'s fall-through uses, so it has to
                // pass the object through rather than wrap it.
                if (rt.isExceptionInstance(arg)) break :blk arg;
                break :blk try RException.init(&rt.heap, rt.eRuntimeError, arg);
            },
            2 => try rt.newException(args[0], args[1]),
            else => return rt.raisef(
                rt.eArgumentError,
                "wrong number of arguments (given {d}, expected 0..2)",
                .{args.len},
            ),
        };
        rt.errinfo = exc;
        return error.RubyException;
    }
};

const testing = std.testing;
const VM = @import("backends/vm/interpreter.zig").VM;

test "LoadError is under ScriptError, out of reach of a bare rescue" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // The whole point of the placement: a program that rescues StandardError, or
    // rescues bare, must not absorb a failed require.
    const caught = try vm.evalString(mem,
        \\begin
        \\  raise LoadError, "no such file"
        \\rescue StandardError
        \\  1
        \\rescue ScriptError
        \\  2
        \\end
    );
    try testing.expectEqual(2, caught.toInt());

    const bare = try vm.evalString(mem,
        \\begin
        \\  raise LoadError, "no such file"
        \\rescue
        \\  1
        \\rescue Exception
        \\  2
        \\end
    );
    try testing.expectEqual(2, bare.toInt());
}

test "an exception holds its class and message, and both are traced" {
    const rt = try runtime.bootedRuntime(testing.allocator);
    defer rt.deinit();

    const scope = rt.heap.scope();
    defer scope.release();

    const msg = scope.holdRef(try rt.newString("boom"));
    const exc = scope.holdRef(try RException.init(&rt.heap, rt.eRuntimeError, msg.get()));

    try testing.expectEqual(rt.eRuntimeError, rt.classOf(exc.get()));
    try testing.expectEqual(msg.get(), exc.get().cast(RException).message);

    // Both fields reachable from the reference walk, or a collection reclaims the
    // message out from under a live exception.
    var seen: usize = 0;
    object.forEachReference(exc.get(), &seen, struct {
        fn visit(n: *usize, _: *Value) void {
            n.* += 1;
        }
    }.visit);
    // The class and the message.
    try testing.expectEqual(@as(usize, 2), seen);
}
