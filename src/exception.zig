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
    path: Value = Value.qnil,
    /// `ArrayBuffer` of interleaved `[iseq, pc, node_id]` triples, or `nil`
    backtrace: Value = Value.qnil,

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

    /// A `LoadError` carrying both its message and the path that failed to load.
    pub fn initWithPath(mem: *Heap, class: Value, message: Value, path: Value) !Value {
        const scope = mem.scope();
        defer scope.release();
        const cls = scope.holdRef(class);
        const msg = scope.holdRef(message);
        const pth = scope.holdRef(path);

        const words = try mem.allocCell(@sizeOf(RException));
        const exc: *RException = @ptrCast(words.ptr);
        exc.* = .{
            .header = .{ .bits = .{ .layout = .exception }, .class = cls.get() },
            .message = msg.get(),
            .path = pth.get(),
        };
        return Value.fromHeapPtr(exc);
    }

    /// `LoadError#path`.
    pub fn loadErrorPath(_: *Runtime, recv: Value) Error!Value {
        return recv.cast(RException).path;
    }

    pub fn newLoadErrorPrimitive(rt: *Runtime, args: []const Value) Error!Value {
        return initWithPath(&rt.heap, rt.eLoadError, args[0], args[1]);
    }

    pub fn initialize(rt: *Runtime) !void {
        try rt.defineAllocFunc(rt.cException, exceptionAlloc);
        try rt.defineMethod(rt.cException, "message", excMessage);
        try rt.defineMethod(rt.eLoadError, "path", loadErrorPath);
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
    pub fn kernelRaise(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        _ = recv;
        const exc = switch (args.len) {
            // A bare `raise` re-raises whatever is in flight. Only a handler has
            // anything in flight, so elsewhere this is a fresh `RuntimeError`.
            0 => if (rt.errinfo.isHeapObject())
                rt.errinfo
            else
                try RException.init(&rt.heap, rt.eRuntimeError, .qnil),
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

test "a bare raise re-raises what is in flight" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // The class travels, so the outer `rescue ArgumentError` is what catches it. A
    // fresh `RuntimeError` would fall through to the `rescue Exception` arm.
    const caught = try vm.evalString(mem,
        \\begin
        \\  begin
        \\    raise ArgumentError, "z"
        \\  rescue
        \\    raise
        \\  end
        \\rescue ArgumentError
        \\  1
        \\rescue Exception
        \\  2
        \\end
    );
    try testing.expectEqual(1, caught.toInt());

    // Nothing in flight outside a handler, so this is the ordinary bare raise.
    const fresh = try vm.evalString(mem,
        \\begin
        \\  begin
        \\    raise ArgumentError, "z"
        \\  rescue
        \\    1
        \\  end
        \\  raise
        \\rescue ArgumentError
        \\  2
        \\rescue RuntimeError
        \\  3
        \\end
    );
    try testing.expectEqual(3, fresh.toInt());
}

test "a bare raise re-raises across a call and into a block" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // `errinfo` is VM state, not something the handler's own frame holds, so a
    // `raise` in a method the handler called re-raises just the same.
    const across = try vm.evalString(mem,
        \\def reraise
        \\  raise
        \\end
        \\begin
        \\  begin
        \\    raise ArgumentError, "z"
        \\  rescue
        \\    reraise
        \\  end
        \\rescue ArgumentError
        \\  1
        \\rescue Exception
        \\  2
        \\end
    );
    try testing.expectEqual(1, across.toInt());

    const in_block = try vm.evalString(mem,
        \\begin
        \\  begin
        \\    raise ArgumentError, "z"
        \\  rescue
        \\    [1].each { |x| raise }
        \\  end
        \\rescue ArgumentError
        \\  1
        \\rescue Exception
        \\  2
        \\end
    );
    try testing.expectEqual(1, in_block.toInt());
}

test "a handler puts back the exception that was in flight before it" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // A whole `begin`/`rescue` inside a handler must not leave its own exception in
    // flight: the bare raise after it belongs to the outer one.
    const nested = try vm.evalString(mem,
        \\begin
        \\  begin
        \\    raise ArgumentError, "A"
        \\  rescue
        \\    begin
        \\      raise TypeError, "B"
        \\    rescue
        \\      0
        \\    end
        \\    raise
        \\  end
        \\rescue ArgumentError
        \\  1
        \\rescue TypeError
        \\  2
        \\end
    );
    try testing.expectEqual(1, nested.toInt());

    // Same, when the inner handler is reached through a block: the restored value is
    // read at run time, so it is the caller's, not whatever the compiler could see.
    const through_block = try vm.evalString(mem,
        \\begin
        \\  begin
        \\    raise ArgumentError, "A"
        \\  rescue
        \\    [1].each { |x| begin; raise TypeError, "B"; rescue; 0; end }
        \\    raise
        \\  end
        \\rescue ArgumentError
        \\  1
        \\rescue TypeError
        \\  2
        \\end
    );
    try testing.expectEqual(1, through_block.toInt());
}

test "return, break and next out of a handler put back what was in flight" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Each of these jumps past the arm's normal exit, where the restore usually sits.
    // `3` is the answer that says nothing stale was left behind.
    const ret = try vm.evalString(mem,
        \\def m
        \\  begin
        \\    raise ArgumentError, "x"
        \\  rescue
        \\    return 0
        \\  end
        \\end
        \\begin
        \\  m
        \\  raise
        \\rescue ArgumentError
        \\  2
        \\rescue RuntimeError
        \\  3
        \\end
    );
    try testing.expectEqual(3, ret.toInt());

    const brk = try vm.evalString(mem,
        \\i = 0
        \\while i < 1
        \\  begin
        \\    raise ArgumentError, "x"
        \\  rescue
        \\    break
        \\  end
        \\end
        \\begin
        \\  raise
        \\rescue ArgumentError
        \\  2
        \\rescue RuntimeError
        \\  3
        \\end
    );
    try testing.expectEqual(3, brk.toInt());

    const nxt = try vm.evalString(mem,
        \\i = 0
        \\while i < 2
        \\  i = i + 1
        \\  begin
        \\    raise ArgumentError, "x"
        \\  rescue
        \\    next
        \\  end
        \\end
        \\begin
        \\  raise
        \\rescue ArgumentError
        \\  2
        \\rescue RuntimeError
        \\  3
        \\end
    );
    try testing.expectEqual(3, nxt.toInt());
}

test "an ensure body sees the exception in flight" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // A bare raise in `ensure` re-raises, so the class survives to the outer arm.
    const reraised = try vm.evalString(mem,
        \\begin
        \\  begin
        \\    raise ArgumentError, "e"
        \\  ensure
        \\    raise
        \\  end
        \\rescue ArgumentError
        \\  1
        \\rescue Exception
        \\  2
        \\end
    );
    try testing.expectEqual(1, reraised.toInt());

    // A raise with arguments replaces it instead.
    const replaced = try vm.evalString(mem,
        \\begin
        \\  begin
        \\    raise ArgumentError, "e"
        \\  ensure
        \\    raise TypeError, "f"
        \\  end
        \\rescue ArgumentError
        \\  1
        \\rescue TypeError
        \\  2
        \\end
    );
    try testing.expectEqual(2, replaced.toInt());

    // Nothing was raised, so the `ensure` runs on the normal path with nothing in
    // flight, and the bare raise after it is a fresh RuntimeError.
    const normal = try vm.evalString(mem,
        \\begin
        \\  begin
        \\    begin
        \\      1
        \\    ensure
        \\      0
        \\    end
        \\  rescue ArgumentError
        \\    0
        \\  end
        \\  raise
        \\rescue RuntimeError
        \\  3
        \\end
    );
    try testing.expectEqual(3, normal.toInt());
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
