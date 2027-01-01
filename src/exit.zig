//! How a program ends: what an uncaught exception prints, and the status or signal that the
//! process leaves with.

const std = @import("std");
const RArray = @import("array.zig").RArray;
const ArrayBuffer = @import("array.zig").ArrayBuffer;
const RClass = @import("class.zig").RClass;
const RException = @import("exception.zig").RException;
const RString = @import("string.zig").RString;
const Value = @import("value.zig").Value;
const signal = @import("signal.zig");
const terminateThreads = @import("thread.zig").terminateThreads;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const write_buffer = @import("write_buffer.zig");

pub const Exit = struct {
    io: std.Io,
    label: []const u8,
    rt: ?*Runtime = null,
    raised: bool = false,
    status: u8 = 0,
    reported: bool = false,
    /// Set by an uncaught `SignalException`: the process dies by it.
    signo: ?u8 = null,

    /// Only a plain `SignalException` (not `Interrupt`) dies without a message.
    fn signalled(self: *Exit, rt: *Runtime, err: Value) bool {
        const s = RException.signalNumber(rt, err) orelse return false;
        self.signo = s;
        return rt.classOf(err) == rt.eSignalException and s != @backingInt(std.c.SIG.SEGV);
    }

    pub fn print(self: *const Exit, rt: *Runtime, err: Value) void {
        var out: std.Io.Writer.Allocating = .init(rt.mem);
        defer out.deinit();
        showUncaught(&out.writer, rt, err, self.label) catch {};
        self.write(rt, out.written());
    }

    fn printJump(self: *const Exit, rt: *Runtime) void {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const text = "unexpected break, return or throw\n";
        self.write(rt, std.fmt.bufPrint(&buf, "{s}: {s}", .{ self.label, text }) catch text);
    }

    fn write(self: *const Exit, rt: *Runtime, text: []const u8) void {
        if (writeRuby(rt, text)) return;
        var ebuf: [512]u8 = undefined;
        var efw = std.Io.File.stderr().writerStreaming(self.io, &ebuf);
        efw.interface.writeAll(text) catch {};
        efw.interface.flush() catch {};
    }

    fn writeRuby(rt: *Runtime, text: []const u8) bool {
        const scope = rt.newScope();
        defer scope.release();
        const saved = scope.holdRef(rt.ec().errinfo);
        defer rt.ec().errinfo = saved.get();
        const str = scope.holdRef(rt.newString(text) catch return false);
        const stderr_id = rt.intern("$stderr") catch return false;
        const write_id = rt.intern("write") catch return false;
        const target = rt.globalGet(stderr_id);
        if (!target.isHeapObject()) return false;
        _ = rt.dispatch(write_id, target, &.{str.get()}) catch return false;
        return true;
    }

    /// For an exception that an exit handler raised.
    pub fn report(rt: *Runtime, raised: Value, this: Value) Error!Value {
        const self: *Exit = @ptrFromInt(this.raw());
        const err = rt.unwrapFatal(raised);
        self.reported = true;
        if (RException.systemExitStatus(rt, err)) |st| {
            self.status = st;
            return Value.qnil;
        }
        if (self.signalled(rt, err)) return Value.qnil;
        self.status = 1;
        if (isJump(rt, err)) self.printJump(rt) else self.print(rt, err);
        return Value.qnil;
    }

    /// For the exception that ended the program. It's printed after the exit handlers.
    pub fn capture(rt: *Runtime, raised: Value, this: Value) Error!Value {
        const self: *Exit = @ptrFromInt(this.raw());
        // A fatal error is reported as the exception it carries.
        const err = rt.unwrapFatal(raised);
        self.rt = rt;
        if (RException.systemExitStatus(rt, err)) |st| {
            self.status = st;
            return err;
        }
        if (self.signalled(rt, err)) return err;
        self.raised = true;
        self.status = 1;
        return err;
    }
};

/// Whether `err` carries a `break`, `return` or `throw`. Its `backtrace` isn't one.
fn isJump(rt: *Runtime, err: Value) bool {
    return err.isHeapObject() and err.classOf() == rt.cThrowData;
}

/// `Primitive.rb_process_end_child(returned, exception)`: end the child after its block.
pub fn primEndChild(rt: *Runtime, returned: Value, exception: Value) Error!Value {
    if (!exception.isNil()) {
        rt.ec().errinfo = exception;
        endChild(rt, .raised);
    }
    if (returned.isTruthy()) endChild(rt, .returned);
    if (!isJump(rt, rt.ec().errinfo)) endChild(rt, .raised);
    rt.ec().errinfo = Value.qnil;
    endChild(rt, .jumped);
}

pub const Outcome = enum {
    returned,
    /// The exception is in `errinfo`.
    raised,
    /// It tried to leave the block for code that's the parent's.
    jumped,
};

/// End a forked child the way a program ends.
pub fn endChild(rt: *Runtime, outcome: Outcome) noreturn {
    const scope = rt.newScope();
    const name = if (rt.intern("$0")) |id| rt.globalGet(id) else |_| Value.qnil;
    // A copy, since the handlers can move the String.
    const label = if (name.isLayout(.string)) rt.mem.dupe(u8, name.cast(RString).slice()) catch "zruby" else "zruby";
    var e: Exit = .{ .io = rt.io, .label = label };
    const data = Value.fromRaw(@intFromPtr(&e));

    var failure = scope.holdRef(Value.qnil);
    if (outcome == .raised and !rt.ec().errinfo.isNil()) {
        failure = scope.holdRef(Exit.capture(rt, rt.ec().errinfo, data) catch unreachable);
        rt.ec().errinfo = failure.get();
    } else if (outcome != .returned) {
        // It jumped out of the block, or ran out of memory without an exception.
        e.status = 1;
    }
    const handlers_ok = rt.runEndProcs(Exit.report, data);
    terminateThreads(rt);
    if (e.raised) e.print(rt, failure.get());
    if (outcome == .jumped) e.printJump(rt);
    if (!handlers_ok and !e.reported) e.status = 1;
    write_buffer.finish(rt);
    if (e.signo) |s| signal.killSelf(s);
    std.process.exit(e.status);
}

/// Whether `msg` already starts with `path:<line>:`, as a compile error's does.
fn locatedIn(msg: []const u8, path: []const u8) bool {
    if (!std.mem.startsWith(u8, msg, path) or msg.len <= path.len or msg[path.len] != ':') return false;
    const rest = msg[path.len + 1 ..];
    const digits = std.mem.indexOfNone(u8, rest, "0123456789") orelse return false;
    return digits > 0 and rest[digits] == ':';
}

/// What `message` returns, as a String. Nil if it raises.
fn messageOf(rt: *Runtime, err: Value) Value {
    const scope = rt.newScope();
    defer scope.release();
    const saved = scope.holdRef(rt.ec().errinfo);
    defer rt.ec().errinfo = saved.get();
    // Interning can collect, so it comes before anything that isn't held.
    const err_h = scope.holdRef(err);
    const message_id = rt.intern("message") catch return Value.qnil;
    const to_s = rt.intern("to_s") catch return Value.qnil;
    const msg = rt.dispatch(message_id, err_h.get(), &.{}) catch return Value.qnil;
    if (msg.isString()) return msg;
    const text = rt.dispatch(to_s, msg, &.{}) catch return Value.qnil;
    return if (text.isString()) text else Value.qnil;
}

/// What `detailed_message` returns, as a String. Nil if it raises.
fn detailedMessageOf(rt: *Runtime, err: Value) Value {
    const scope = rt.newScope();
    defer scope.release();
    const saved = scope.holdRef(rt.ec().errinfo);
    defer rt.ec().errinfo = saved.get();
    const held = scope.holdRef(err);
    const exception = rt.lookupConstant("Exception") orelse return Value.qnil;
    const msg = rt.callRuby(exception, "uncaught_message", &.{held.get()}) catch return Value.qnil;
    return if (msg.isString()) msg else Value.qnil;
}

/// Report an exception that reached the top of the program: CRuby's
/// `path: message (Class)`, minus the line and frame a backtrace would supply.
///
/// Runs the exception's `detailed_message`, which can be the program's own.
pub fn showUncaught(w: *std.Io.Writer, rt: *Runtime, uncaught: Value, path: []const u8) !void {
    const scope = rt.newScope();
    defer scope.release();
    const held = scope.holdRef(uncaught);
    const detailed = detailedMessageOf(rt, held.get());
    const msg = if (detailed.isNil()) messageOf(rt, held.get()) else detailed;
    // Nothing allocates from here on.
    const exc = held.get();
    const syms = &rt.shared.symbols;
    var name_buf: [128]u8 = undefined;
    const name = exc.header().class.cast(RClass).class2name(&name_buf);
    // CRuby form: the top frame prefixes the message line, the rest follow as
    // `from` lines. With no captured frames, fall back to the script path.
    const bt = exc.cast(RException).backtrace;
    // Already formatted, if the program asked for `backtrace` before it got here.
    const lines: []const Value = if (bt.isArray()) bt.cast(RArray).slice() else &.{};
    const frames: []Value = if (bt.isHeapObject() and !bt.isArray()) bt.cast(ArrayBuffer).slice() else &.{};

    if (lines.len >= 1) {
        try w.print("{s}: ", .{lines[0].cast(RString).slice()});
    } else if (frames.len >= RException.frame_stride) {
        try RException.writeFrame(w, syms, frames[0], frames[1], frames[3]);
        try w.print(": ", .{});
    } else if (!(msg.isString() and locatedIn(msg.cast(RString).slice(), path))) {
        try w.print("{s}: ", .{path});
    }
    if (!detailed.isNil()) {
        const text = msg.cast(RString).slice();
        try w.writeAll(text);
        if (!std.mem.endsWith(u8, text, "\n")) try w.writeByte('\n');
    } else if (msg.isString() and msg.cast(RString).slice().len == 0) {
        // Only an empty RuntimeError gets a stock message; anything else shows its class.
        if (std.mem.eql(u8, name, "RuntimeError")) {
            try w.writeAll("unhandled exception\n");
        } else {
            try w.print("{s}\n", .{name});
        }
    } else if (msg.isString()) {
        try w.print("{s} ({s})\n", .{ msg.cast(RString).slice(), name });
    } else {
        try w.print("{s} ({s})\n", .{ name, name });
    }

    if (lines.len > 1) for (lines[1..]) |l| {
        try w.print("\tfrom {s}\n", .{l.cast(RString).slice()});
    };
    // Frames are (iseq, pc, node_id, owner) 4-tuples.
    var i: usize = RException.frame_stride;
    while (i + RException.frame_stride <= frames.len) : (i += RException.frame_stride) {
        try w.print("\tfrom ", .{});
        try RException.writeFrame(w, syms, frames[i], frames[i + 1], frames[i + 3]);
        try w.print("\n", .{});
    }
}
