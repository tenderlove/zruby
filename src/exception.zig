const std = @import("std");
const Value = @import("value.zig").Value;
const Heap = @import("heap.zig").Heap;
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const RClass = @import("class.zig").RClass;
const RString = @import("string.zig").RString;
const RArray = @import("array.zig").RArray;
const ArrayBuffer = @import("array.zig").ArrayBuffer;
const RISeq = @import("iseq.zig").RISeq;
const RMethod = @import("method.zig").RMethod;
const SymbolTable = @import("symbol.zig").SymbolTable;

pub const RException = struct {
    header: ObjectHeader,
    fields: Value = Value.qundef,
    /// A `String`, or `nil` when raised without one.
    message: Value,
    path: Value = Value.qnil,
    /// `nil` until raised; then an `ArrayBuffer` of interleaved `[iseq, pc, node_id, owner]`
    /// 4-tuples, which `Exception#backtrace` turns into an Array of Strings and
    /// caches here in their place.
    backtrace: Value = Value.qnil,
    backtrace_locations: Value = Value.qnil,
    cause: Value = Value.qundef,

    pub const frame_stride: usize = 4;

    pub fn init(rt: *Runtime, class: Value, message: Value) !Value {
        const scope = rt.newScope();
        defer scope.release();
        // Track cls and msg pointers
        const cls = scope.holdRef(class);
        const msg = scope.holdRef(message);

        const words = try rt.heap.allocCell(@sizeOf(RException));
        const exc: *RException = @ptrCast(words.ptr);
        exc.* = .{
            .header = .{ .bits = .embedded(.exception, cls.get()), .class = cls.get() },
            .message = msg.get(),
        };
        return Value.fromHeapPtr(exc);
    }

    /// A `LoadError` carrying both its message and the path that failed to load.
    pub fn initWithPath(rt: *Runtime, class: Value, message: Value, path: Value) !Value {
        const scope = rt.newScope();
        defer scope.release();
        const cls = scope.holdRef(class);
        const msg = scope.holdRef(message);
        const pth = scope.holdRef(path);

        const words = try rt.heap.allocCell(@sizeOf(RException));
        const exc: *RException = @ptrCast(words.ptr);
        exc.* = .{
            .header = .{ .bits = .embedded(.exception, cls.get()), .class = cls.get() },
            .message = msg.get(),
            .path = pth.get(),
        };
        return Value.fromHeapPtr(exc);
    }

    /// `LoadError#path`.
    pub fn loadErrorPath(_: *Runtime, recv: Value) Error!Value {
        return recv.cast(RException).path;
    }

    pub fn newLoadErrorPrimitive(rt: *Runtime, message: Value, path: Value) Error!Value {
        return initWithPath(rt, rt.eLoadError, message, path);
    }

    pub fn initialize(rt: *Runtime) !void {
        try rt.defineAllocFunc(rt.cException, exceptionAlloc);
        try rt.defineFrozenMethod(rt.cException, "initialize", excInitialize);
        try rt.defineFrozenMethod(rt.cException, "message", excMessage);
        try rt.defineFrozenMethod(rt.cException, "to_s", excToS);
        try rt.defineFrozenMethod(rt.cException, "backtrace", excBacktrace);
        try rt.defineFrozenMethod(rt.cException, "cause", excCause);
        try rt.defineFrozenMethod(rt.eLoadError, "path", loadErrorPath);
    }

    fn exceptionAlloc(rt: *Runtime, class: Value) Error!Value {
        return RException.init(rt, class, .qnil);
    }

    pub fn primExitBang(_: *Runtime, status: Value) Error!Value {
        std.c._exit(@as(u8, @truncate(@as(u64, @bitCast(status.toInt())))));
    }

    pub fn systemExitStatus(rt: *Runtime, exc: Value) ?u8 {
        if (!rt.isExceptionInstance(exc) or !rt.isKindOf(exc, rt.eSystemExit)) return null;
        const id = rt.intern("@status") catch return 1;
        const status = exc.readIvarInternal(rt, id);
        if (!status.isFixnum()) return 1;
        return @truncate(@as(u64, @bitCast(status.toInt())));
    }

    /// The signal an uncaught `SignalException` ends the process with.
    pub fn signalNumber(rt: *Runtime, exc: Value) ?u8 {
        if (!rt.isExceptionInstance(exc) or !rt.isKindOf(exc, rt.eSignalException)) return null;
        const id = rt.intern("@signo") catch return null;
        const signo = exc.readIvarInternal(rt, id);
        if (!signo.isFixnum()) return null;
        return std.math.cast(u8, signo.toInt());
    }

    fn excInitialize(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        if (args.len > 1) {
            return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 0..1)", .{args.len});
        }
        if (recv.isFrozen()) return rt.raiseFrozen(recv);
        rt.heap.writeRef(recv, &recv.cast(RException).message, if (args.len == 1) args[0] else Value.qnil);
        return Value.qnil;
    }

    pub fn excBacktrace(rt: *Runtime, recv: Value) Error!Value {
        const bt = recv.cast(RException).backtrace;
        if (!bt.isHeapObject() or bt.isArray()) return bt;

        const scope = rt.newScope();
        defer scope.release();
        const exc = scope.holdRef(recv);
        const count = bt.cast(ArrayBuffer).slice().len / frame_stride;
        const out = scope.hold(RArray, try RArray.init(rt, count, rt.cArray));

        var line: std.Io.Writer.Allocating = .init(rt.mem);
        defer line.deinit();
        for (0..count) |i| {
            // Re-read each pass: the String below can move the frames.
            const frames = exc.get().cast(RException).backtrace.cast(ArrayBuffer).slice();
            line.clearRetainingCapacity();
            const base = i * frame_stride;
            writeFrame(&line.writer, &rt.shared.symbols, frames[base], frames[base + 1], frames[base + 3]) catch return error.OutOfMemory;
            const str = try rt.newString(line.written());
            out.ptr().pushPresized(rt.heap, str);
        }
        rt.heap.writeRef(exc.get(), &exc.get().cast(RException).backtrace, out.get());
        return out.get();
    }

    fn excCause(_: *Runtime, recv: Value) Error!Value {
        const c = recv.cast(RException).cause;
        return if (c == Value.qundef) Value.qnil else c;
    }

    pub fn primBacktraceLocationsRaw(rt: *Runtime, recv: Value) Error!Value {
        const locs = recv.cast(RException).backtrace_locations;
        if (!locs.isHeapObject() or locs.isArray()) return locs;

        const scope = rt.newScope();
        defer scope.release();
        const exc = scope.holdRef(recv);
        const count = locs.cast(ArrayBuffer).slice().len / frame_stride;
        if (count == 0) {
            const empty = try RArray.init(rt, 0, rt.cArray);
            rt.heap.writeRef(exc.get(), &exc.get().cast(RException).backtrace_locations, empty);
            return empty;
        }
        const out = scope.hold(RArray, try RArray.init(rt, count * 4, rt.cArray));
        var label_buf: std.Io.Writer.Allocating = .init(rt.mem);
        defer label_buf.deinit();

        for (0..count) |i| {
            const frames = exc.get().cast(RException).backtrace_locations.cast(ArrayBuffer).slice();
            const base = i * frame_stride;
            const iseq = frames[base].cast(RISeq);
            const pc: usize = @intCast(frames[base + 1].toInt());
            const owner_v = frames[base + 3];
            const pos = iseq.positionAt(pc);
            const path_slice = if (pos) |p| rt.shared.symbols.nameOf(p.path) else "?";
            const lineno: i64 = if (pos) |p| @intCast(p.line) else 0;
            const base_label_slice = if (owner_v.isLayout(.method))
                rt.shared.symbols.nameOf(owner_v.cast(RMethod).name)
            else
                iseqBaseLabel(&rt.shared.symbols, iseq);
            label_buf.clearRetainingCapacity();
            if (owner_v.isLayout(.method)) {
                const m = owner_v.cast(RMethod);
                writeQualifiedName(&label_buf.writer, rt.shared.symbols.nameOf(m.name), m.backtraceOwner()) catch return error.OutOfMemory;
            } else {
                writeIseqLabel(&label_buf.writer, &rt.shared.symbols, iseq, owner_v) catch return error.OutOfMemory;
            }

            const path_str = try rt.newString(path_slice);
            out.ptr().pushPresized(rt.heap, path_str);
            out.ptr().pushPresized(rt.heap, Value.fromInt(lineno));
            const label_str = try rt.newString(label_buf.written());
            out.ptr().pushPresized(rt.heap, label_str);
            const base_str = try rt.newString(base_label_slice);
            out.ptr().pushPresized(rt.heap, base_str);
        }
        return out.get();
    }

    /// `Primitive.rb_exc_stored_message(exc)`: the message `exc` was given, or nil.
    pub fn primStoredMessage(_: *Runtime, recv: Value) Error!Value {
        return recv.cast(RException).message;
    }

    pub fn primSetBacktrace(rt: *Runtime, recv: Value, bt: Value, locs: Value) Error!Value {
        if (!bt.isFalse()) rt.heap.writeRef(recv, &recv.cast(RException).backtrace, bt);
        if (!locs.isFalse()) rt.heap.writeRef(recv, &recv.cast(RException).backtrace_locations, locs);
        return Value.qnil;
    }

    pub fn isInternalException(rt: *const Runtime, v: Value) bool {
        if (!v.isHeapObject()) return false;
        const cls = v.classOf();
        return cls == rt.cThrowData or cls == rt.cFatal or cls == rt.cThreadKill or cls == rt.cClassBreak or cls == rt.cClassNext or cls == rt.cClassReturn;
    }

    pub fn visibleErrinfo(rt: *Runtime) Value {
        const err = rt.ec().errinfo;
        if (!err.isHeapObject() or isInternalException(rt, err)) return Value.qnil;
        return err;
    }

    /// Whether `exc` is `start` or anywhere in its chain of causes.
    fn isCausedBy(rt: *Runtime, start: Value, exc: Value) bool {
        var c = start;
        while (c.isHeapObject() and rt.isExceptionInstance(c) and !isInternalException(rt, c)) {
            if (c == exc) return true;
            c = c.cast(RException).cause;
        }
        return false;
    }

    /// `Primitive.rb_exc_set_cause(exc, has_cause, cause)`: the cause of an exception
    /// raised in another Thread or Fiber: `cause`, or without one, `$!` here. Unlike
    /// `raise`, it replaces a cause that `exc` already has.
    pub fn primSetCause(rt: *Runtime, exc: Value, has_cause: Value, cause_in: Value) Error!Value {
        var cause = cause_in;
        if (!has_cause.isTruthy()) {
            cause = visibleErrinfo(rt);
            // CRuby makes the two cause each other, and then loops over them forever.
            if (isCausedBy(rt, cause, exc)) cause = .qnil;
        } else if (!cause.isNil()) {
            if (!rt.isExceptionInstance(cause) or isInternalException(rt, cause)) {
                return rt.raiseWith(rt.eTypeError, "exception object expected");
            }
            if (cause == exc) {
                cause = .qnil;
            } else if (isCausedBy(rt, cause, exc)) {
                return rt.raiseWith(rt.eArgumentError, "circular causes");
            }
        }
        rt.heap.writeRef(exc, &exc.cast(RException).cause, cause);
        return .qnil;
    }

    pub fn setupCause(rt: *Runtime, exc: Value, explicit_cause: Value, is_bare_reraise: bool) Error!void {
        if (!rt.isExceptionInstance(exc) or isInternalException(rt, exc)) return;
        var cause = explicit_cause;

        if (cause == Value.qundef) {
            if (is_bare_reraise) {
                return;
            } else if (exc.cast(RException).cause == Value.qundef) {
                cause = visibleErrinfo(rt);
            } else {
                return;
            }
        } else if (!cause.isNil()) {
            if (!rt.isExceptionInstance(cause) or isInternalException(rt, cause)) {
                return rt.raiseWith(rt.eTypeError, "exception object expected");
            }
        }

        if (cause != exc and isCausedBy(rt, cause, exc)) return rt.raiseWith(rt.eArgumentError, "circular causes");

        if (!cause.isNil() and cause != Value.qundef and cause != exc) {
            rt.heap.writeRef(exc, &exc.cast(RException).cause, cause);
            if (cause.cast(RException).cause == Value.qundef) {
                rt.heap.writeRef(cause, &cause.cast(RException).cause, Value.qnil);
            }
        }
    }

    pub fn primRaiseExc(rt: *Runtime, exc: Value, has_cause: Value, cause: Value, is_bare_reraise: Value, skip_frame: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const held_exc = scope.holdRef(exc);
        const explicit_cause = if (has_cause.isTruthy()) cause else Value.qundef;
        try setupCause(rt, held_exc.get(), explicit_cause, is_bare_reraise.isTruthy());
        rt.ec().errinfo = held_exc.get();
        rt.ec().skip_backtrace_frame = skip_frame.isTruthy();
        if (rt.trace_events != 0) rt.ec().trace.raised = true;
        return error.RubyException;
    }

    /// One frame as CRuby prints it: `path:line:in 'name'`.
    pub fn writeQualifiedName(w: *std.Io.Writer, name: []const u8, owner_v: Value) std.Io.Writer.Error!void {
        if (RClass.backtraceQualifier(owner_v)) |q| {
            try w.print("{s}{c}{s}", .{ q.name, q.sep, name });
        } else {
            try w.writeAll(name);
        }
    }

    pub fn iseqBaseLabel(syms: *const SymbolTable, iseq: *const RISeq) []const u8 {
        const raw = syms.nameOf(iseq.name);
        if (iseq.block_level == 0) return raw;
        if (std.mem.indexOf(u8, raw, " in ")) |sep| return raw[sep + 4 ..];
        return raw;
    }

    pub fn writeIseqLabel(w: *std.Io.Writer, syms: *const SymbolTable, iseq: *const RISeq, owner_v: Value) std.Io.Writer.Error!void {
        const raw = syms.nameOf(iseq.name);
        if (!iseq.qualify_owner) return w.writeAll(raw);
        if (iseq.block_level == 0) return writeQualifiedName(w, raw, owner_v);
        const sep = std.mem.indexOf(u8, raw, " in ") orelse return w.writeAll(raw);
        try w.writeAll(raw[0 .. sep + 4]);
        try writeQualifiedName(w, raw[sep + 4 ..], owner_v);
    }

    pub fn writeFrame(w: *std.Io.Writer, syms: *const SymbolTable, iseq_v: Value, pc_v: Value, owner_v: Value) std.Io.Writer.Error!void {
        const iseq = iseq_v.cast(RISeq);
        if (iseq.positionAt(@intCast(pc_v.toInt()))) |pos| {
            try w.print("{s}:{d}:in '", .{ syms.nameOf(pos.path), pos.line });
        } else {
            try w.writeAll("?:in '");
        }
        if (owner_v.isLayout(.method)) {
            const m = owner_v.cast(RMethod);
            try writeQualifiedName(w, syms.nameOf(m.name), m.backtraceOwner());
        } else {
            try writeIseqLabel(w, syms, iseq, owner_v);
        }
        try w.writeByte('\'');
    }

    /// `Exception#message`: whatever `to_s` returns.
    fn excMessage(rt: *Runtime, recv: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const exc = scope.holdRef(recv);
        const to_s = try rt.intern("to_s");
        return rt.dispatch(to_s, exc.get(), &.{});
    }

    /// `Exception#to_s`: the message as a String, or with none, the class's name.
    fn excToS(rt: *Runtime, recv: Value) Error!Value {
        const message = recv.cast(RException).message;
        if (message.isString()) return message;
        if (!message.isNil() and message != Value.absent) {
            const scope = rt.newScope();
            defer scope.release();
            const held = scope.holdRef(message);
            const string = try rt.intern("String");
            return rt.dispatch(string, rt.mKernel, &.{held.get()});
        }
        const class = rt.realClassOf(recv).cast(RClass);
        if (class.classpath.isHeapObject()) return RString.initFrom(rt, class.classpath, rt.cString);
        var buf: [128]u8 = undefined;
        return rt.newString(class.class2name(&buf));
    }

    pub fn getMessage(self: *RException) ?*RString {
        if (self.message == Value.qnil) {
            return null;
        } else {
            return self.message.cast(RString);
        }
    }

    pub fn getMessageSlice(self: *RException) ?[]const u8 {
        if (self.getMessage()) |m| {
            return m.slice();
        } else {
            return null;
        }
    }

    fn instantiate(rt: *Runtime, class: Value, args: []const Value) Error!Value {
        if (!class.isClass() or !rt.inheritsFrom(class, rt.cException))
            return rt.raiseWith(rt.eTypeError, "exception class/object expected");
        const scope = rt.newScope();
        defer scope.release();
        const cls = scope.holdRef(class);
        const exc = try rt.callRuby(cls.get(), "new", args);
        if (!rt.isExceptionInstance(exc)) return rt.raiseWith(rt.eTypeError, "exception object expected");
        return exc;
    }

    /// `Kernel#raise`. Sets `errinfo` and reports `error.RubyException`; the
    pub fn kernelRaise(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        _ = recv;
        const exc = switch (args.len) {
            // A bare `raise` re-raises whatever is in flight. Only a handler has
            // anything in flight, so elsewhere this is a fresh `RuntimeError` with an
            // empty message.
            0 => if (rt.ec().errinfo.isHeapObject())
                rt.ec().errinfo
            else blk: {
                // The message first: making it can move the class, so the class is
                // read only once nothing else allocates before `init` holds it.
                const msg = try rt.newString("");
                break :blk try RException.init(rt, rt.eRuntimeError, msg);
            },
            1 => blk: {
                const arg = args[0];
                if (arg.isClass()) break :blk try instantiate(rt, arg, &.{});
                // A string, or an already-built exception being re-raised. The
                // latter is what a `rescue`'s fall-through uses, so it has to
                // pass the object through rather than wrap it.
                if (rt.isExceptionInstance(arg)) break :blk arg;
                if (!arg.isString()) return rt.raiseWith(rt.eTypeError, "exception class/object expected");
                break :blk try RException.init(rt, rt.eRuntimeError, arg);
            },
            2 => try instantiate(rt, args[0], args[1..2]),
            else => return rt.raisef(
                rt.eArgumentError,
                "wrong number of arguments (given {d}, expected 0..2)",
                .{args.len},
            ),
        };
        return rt.raiseException(exc);
    }
};

const testing = std.testing;
const Process = @import("process.zig").Process;

test "LoadError is under ScriptError, out of reach of a bare rescue" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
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

test "everything an exception holds is traced" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Whatever the walk misses gets swept out from under a live exception. Count and
    // order below come straight from the `.exception` arm of `forEachReference`.
    const out = (try vm.evalString(mem,
        \\begin
        \\  raise "boom"
        \\rescue => e
        \\  runtime_err = e
        \\end
        \\begin
        \\  require "definitely_not_a_real_feature"
        \\rescue LoadError => e
        \\  load_err = e
        \\end
        \\[ObjectSpace.reachable_objects_from(runtime_err), runtime_err.class, runtime_err.message,
        \\ ObjectSpace.reachable_objects_from(load_err), load_err.class, load_err.message, load_err.path,
        \\ ObjectSpace.reachable_objects_from(1)]
    )).cast(RArray);

    // Class, message, backtrace. No `path`: only a LoadError sets one.
    const from_runtime = (try out.get(0)).cast(RArray);
    try testing.expectEqual(3, from_runtime.len());
    try testing.expectEqual(try out.get(1), try from_runtime.get(0));
    try testing.expectEqual(try out.get(2), try from_runtime.get(1));
    try testing.expectEqual(object.Layout.array_buffer, (try from_runtime.get(2)).header().bits.layout);

    // And with the path, in the order the arm visits them.
    const from_load = (try out.get(3)).cast(RArray);
    try testing.expectEqual(4, from_load.len());
    try testing.expectEqual(try out.get(4), try from_load.get(0));
    try testing.expectEqual(try out.get(5), try from_load.get(1));
    try testing.expectEqual(try out.get(6), try from_load.get(2));
    try testing.expectEqual(object.Layout.array_buffer, (try from_load.get(3)).header().bits.layout);

    // An immediate references nothing, and has no header to ask.
    try testing.expectEqual(Value.qnil, try out.get(7));
}

test "Exception.new takes a message, and raise Class, msg runs the subclass's own initialize" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\def t
        \\  yield
        \\rescue Exception => e
        \\  [e.class, e.message]
        \\end
        \\class MyError < StandardError
        \\  def initialize code, msg = "custom"
        \\    super(msg)
        \\    @code = code
        \\  end
        \\  def code = @code
        \\end
        \\a = begin; raise MyError, 7; rescue MyError => e; [e.code, e.message]; end
        \\b = begin; raise MyError.new(8, "m"); rescue MyError => e; [e.code, e.message]; end
        \\x = MyError.new(1)
        \\GC.start
        \\[a, b, x.code, StandardError.new("hi").message, StandardError.new.message,
        \\ t { raise 5 }, t { raise String, "x" }, t { StandardError.new(1, 2) }].inspect
    );
    try testing.expectEqualStrings(
        \\[[7, "custom"], [8, "m"], 1, "hi", "StandardError", [TypeError, "exception class/object expected"], [TypeError, "exception class/object expected"], [ArgumentError, "wrong number of arguments (given 2, expected 0..1)"]]
    , v.cast(RString).slice());
}

test "SystemExit carries a status, is not a StandardError, and exit raises it" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\def t
        \\  yield
        \\rescue Exception => e
        \\  [e.class, e.message]
        \\end
        \\a = [SystemExit.new.message, SystemExit.new(3).status, SystemExit.new(3).message, SystemExit.new("m").status,
        \\     SystemExit.new(false).status, SystemExit.new(2, "x").message, SystemExit.new(true).success?, SystemExit.new(1).success?]
        \\b = begin; exit 4; rescue SystemExit => e; [e.status, e.message]; end
        \\c = begin; abort; rescue SystemExit => e; [e.status, e.message]; end
        \\d = begin; exit 2; rescue => e; :standard; rescue Exception; :not_standard; end
        \\[a, b, c, d, t { exit "x" }, t { SystemExit.new(1, "a", "b") }].inspect
    );
    try testing.expectEqualStrings(
        \\[["SystemExit", 3, "SystemExit", 0, 1, "x", true, false], [4, "exit"], [1, "exit"], :not_standard, [TypeError, "no implicit conversion of String into Integer"], [ArgumentError, "wrong number of arguments (given 2, expected 0..1)"]]
    , v.cast(RString).slice());
}

test "Exception#backtrace is nil until raised, then one String per frame, built once" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\def inner = raise("boom")
        \\def outer = inner
        \\fresh = RuntimeError.new("x").backtrace
        \\e = begin
        \\  outer
        \\rescue => ex
        \\  ex
        \\end
        \\bt = e.backtrace
        \\GC.start
        \\[fresh, bt.size, bt.all? { |l| l.is_a?(String) }, e.backtrace.equal?(bt),
        \\ bt[0].end_with?(":1:in 'Object#inner'"), bt[1].end_with?(":2:in 'Object#outer'")].inspect
    );
    try testing.expectEqualStrings("[nil, 3, true, true, true, true]", v.cast(RString).slice());
}

test "every class made from Zig has a metaclass, so a singleton method on an ancestor is found on it" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\def Exception.tag = :tagged
        \\[TypeError.tag, IOError.tag, FrozenError.tag, RuntimeError.singleton_class.superclass.equal?(StandardError.singleton_class)].inspect
    );
    try testing.expectEqualStrings("[:tagged, :tagged, :tagged, true]", out.cast(RString).slice());
}

test "Exception#exception returns itself or a copy with a new message, which Thread#raise and dup keep" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\e = RuntimeError.new("a")
        \\copy = e.exception("b")
        \\begin; raise "raised"; rescue => r; end
        \\d = r.dup
        \\class Passthrough < Exception; def exception(*) = self; end
        \\x = Passthrough.new("m")
        \\Thread.new { Thread.main.raise(x, "msg") }
        \\same = begin; sleep; rescue Exception => got; got.equal?(x); end
        \\with_bt = begin; Thread.current.raise(RuntimeError, "m", ["bt:1"]); rescue => got; [got.message, got.backtrace]; end
        \\bad = begin; Thread.current.raise(1); rescue TypeError => got; got.message; end
        \\[RuntimeError.exception("x").message, e.exception.equal?(e), copy.message, copy.class, copy.equal?(e), e.exception(e).equal?(e),
        \\ d.message, d.backtrace == r.backtrace, same, with_bt, bad].inspect
    );
    try testing.expectEqualStrings(
        \\["x", true, "b", RuntimeError, false, true, "raised", true, true, ["m", ["bt:1"]], "exception class/object expected"]
    , out.cast(RString).slice());
}

test "backtrace and caller_locations qualify method and block labels with their owner" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalStringWithPath(mem, "labels.rb",
        \\def grab
        \\  e = begin; raise "x"; rescue => ex; ex; end
        \\  GC.start
        \\  [
        \\    e.backtrace.first(3).map { |s| s.sub(/\A.*:in '/, "").chomp("'") },
        \\    caller_locations(0, 3).map { |l| [l.label, l.base_label] },
        \\  ]
        \\end
        \\module M
        \\  def mod_m = grab
        \\  def self.mod_s = grab
        \\  module_function
        \\  def mf = grab
        \\end
        \\class K
        \\  include M
        \\  def inst = grab
        \\  def blk = [1].each { return grab }
        \\  def self.go = grab
        \\  def self.go_blk = [1].each { return grab }
        \\  define_method(:dyn) { grab }
        \\  alias aliased inst
        \\end
        \\class Sub < K
        \\  alias sub_alias inst
        \\end
        \\class A
        \\  def make_dyn = B.define_method(:dyn) { grab }
        \\end
        \\class B; end
        \\obj = K.new
        \\def obj.sing = grab
        \\anon = Class.new { def foo = grab; def self.bar = grab }
        \\A.new.make_dyn
        \\[
        \\  K.new.inst[0][1],
        \\  K.new.blk[0][1],
        \\  K.go[0][1],
        \\  K.go_blk[0][1],
        \\  K.new.dyn[0][1],
        \\  Sub.new.sub_alias[0][1],
        \\  B.new.dyn[0][1],
        \\  K.new.mod_m[0][1],
        \\  M.mod_s[0][1],
        \\  M.mf[0][1],
        \\  K.new.send(:mf)[0][1],
        \\  obj.sing[0][1],
        \\  anon.new.foo[0][1],
        \\  anon.bar[0][1],
        \\  K.go[1][1],
        \\  K.go_blk[1][1],
        \\].inspect
    );
    try testing.expectEqualStrings(
        \\["K#inst", "block in K#blk", "K.go", "block in K.go_blk", "block in <class:K>", "K#inst", "block in B#make_dyn", "M#mod_m", "M.mod_s", "M.mf", "M#mf", "sing", "foo", "bar", ["K.go", "go"], ["block in K.go_blk", "go_blk"]]
    , out.cast(RString).slice());
}
