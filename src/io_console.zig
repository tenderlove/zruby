const std = @import("std");
const builtin = @import("builtin");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RIO = @import("io.zig").RIO;
const RString = @import("string.zig").RString;
const RArray = @import("array.zig").RArray;
const errno = @import("errno.zig");

const termios = std.posix.termios;

// Not declared in std.c.
extern "c" fn tcflush(fd: c_int, queue_selector: c_int) c_int;
extern "c" fn ttyname(fd: c_int) ?[*:0]const u8;

const TCIFLUSH: c_int = if (builtin.os.tag == .macos) 1 else 0;
const TCOFLUSH: c_int = if (builtin.os.tag == .macos) 2 else 1;
const TCIOFLUSH: c_int = if (builtin.os.tag == .macos) 3 else 2;
// std.c.T defines IOCGWINSZ on macOS but omits IOCSWINSZ.
const TIOCSWINSZ: u32 = if (builtin.os.tag == .macos) 0x80087467 else std.posix.T.IOCSWINSZ;

fn ioFd(rt: *Runtime, io_val: Value) Error!std.posix.fd_t {
    if (!io_val.isHeapObject() or io_val.header().bits.layout != .io) {
        return rt.raiseWith(rt.eTypeError, "not an IO");
    }
    const rio = io_val.cast(RIO);
    if (rio.fd < 0) return rt.raiseWith(rt.eIOError, "closed stream");
    return rio.fd;
}

fn readTermios(rt: *Runtime, bytes_val: Value) Error!termios {
    const slice = bytes_val.cast(RString).slice();
    if (slice.len != @sizeOf(termios)) {
        return rt.raiseWith(rt.eArgumentError, "invalid console mode");
    }
    var t: termios = undefined;
    @memcpy(std.mem.asBytes(&t), slice);
    return t;
}

fn termiosToString(rt: *Runtime, t: *const termios) Error!Value {
    return rt.newStringIn(std.mem.asBytes(t), .ascii_8bit);
}

fn raiseTermiosErr(rt: *Runtime, err: std.posix.TermiosSetError, func: []const u8) Error {
    return switch (err) {
        error.NotATerminal => errno.raise(rt, .NOTTY, func, null),
        error.ProcessOrphaned => errno.raise(rt, .IO, func, null),
        else => errno.raise(rt, errno.last(), func, null),
    };
}

/// `Primitive.rb_io_console_get_termios(io)` -> ASCII-8BIT String of raw termios bytes.
pub fn builtinGetTermios(rt: *Runtime, io_val: Value) Error!Value {
    const fd = try ioFd(rt, io_val);
    const t = std.posix.tcgetattr(fd) catch |err| return raiseTermiosErr(rt, err, "tcgetattr");
    return termiosToString(rt, &t);
}

/// `Primitive.rb_io_console_set_termios(io, bytes, action)` -> nil.
/// `action`: 0 = TCSANOW, 1 = TCSADRAIN, 2 = TCSAFLUSH.
pub fn builtinSetTermios(rt: *Runtime, io_val: Value, bytes_val: Value, action_val: Value) Error!Value {
    const fd = try ioFd(rt, io_val);
    const t = try readTermios(rt, bytes_val);
    const action: std.posix.TCSA = switch (action_val.toInt()) {
        1 => .DRAIN,
        2 => .FLUSH,
        else => .NOW,
    };
    std.posix.tcsetattr(fd, action, t) catch |err| return raiseTermiosErr(rt, err, "tcsetattr");
    return .qnil;
}

/// `Primitive.rb_io_console_modify_termios(bytes, op, a, b, c)`
/// op 0: raw (a = vmin or -1, b = vtime or -1, c = intr bool) -> String
/// op 1: cooked -> String
/// op 2: set echo (a = bool) -> String
/// op 3: get echo? -> bool
/// op 4: get min -> Integer
/// op 5: set min (a = int) -> String
/// op 6: get time -> Integer
/// op 7: set time (a = int) -> String
pub fn builtinModifyTermios(rt: *Runtime, bytes_val: Value, op_val: Value, a: Value, b: Value, c: Value) Error!Value {
    var t = try readTermios(rt, bytes_val);
    switch (op_val.toInt()) {
        0 => {
            t.iflag.IGNBRK = false;
            t.iflag.BRKINT = false;
            t.iflag.IGNPAR = false;
            t.iflag.PARMRK = false;
            t.iflag.INPCK = false;
            t.iflag.ISTRIP = false;
            t.iflag.INLCR = false;
            t.iflag.IGNCR = false;
            t.iflag.ICRNL = false;
            t.iflag.IXON = false;
            t.iflag.IXOFF = false;
            t.iflag.IXANY = false;
            t.iflag.IMAXBEL = false;
            t.oflag.OPOST = false;
            t.lflag.ECHO = false;
            t.lflag.ECHOE = false;
            t.lflag.ECHOK = false;
            t.lflag.ECHONL = false;
            t.lflag.ICANON = false;
            t.lflag.ISIG = false;
            t.lflag.IEXTEN = false;
            t.cflag.CSIZE = .CS8;
            t.cflag.PARENB = false;
            t.cc[@intFromEnum(std.posix.V.MIN)] = 1;
            t.cc[@intFromEnum(std.posix.V.TIME)] = 0;

            const vmin = a.toInt();
            if (vmin >= 0) t.cc[@intFromEnum(std.posix.V.MIN)] = @intCast(@min(vmin, 255));
            const vtime = b.toInt();
            if (vtime >= 0) t.cc[@intFromEnum(std.posix.V.TIME)] = @intCast(@min(vtime, 255));
            if (c.isTruthy()) {
                t.iflag.BRKINT = true;
                t.lflag.ISIG = true;
                t.oflag.OPOST = true;
            }
            return termiosToString(rt, &t);
        },
        1 => {
            t.iflag.BRKINT = true;
            t.iflag.ISTRIP = true;
            t.iflag.ICRNL = true;
            t.iflag.IXON = true;
            t.oflag.OPOST = true;
            t.lflag.ECHO = true;
            t.lflag.ECHOE = true;
            t.lflag.ECHOK = true;
            t.lflag.ECHONL = true;
            t.lflag.ICANON = true;
            t.lflag.ISIG = true;
            t.lflag.IEXTEN = true;
            return termiosToString(rt, &t);
        },
        2 => {
            if (a.isTruthy()) {
                t.lflag.ECHO = true;
            } else {
                t.lflag.ECHO = false;
                t.lflag.ECHOE = false;
                t.lflag.ECHOK = false;
                t.lflag.ECHONL = false;
            }
            return termiosToString(rt, &t);
        },
        3 => return Value.fromBool(t.lflag.ECHO),
        4 => return Value.fromInt(t.cc[@intFromEnum(std.posix.V.MIN)]),
        5 => {
            t.cc[@intFromEnum(std.posix.V.MIN)] = @intCast(@min(@max(a.toInt(), 0), 255));
            return termiosToString(rt, &t);
        },
        6 => return Value.fromInt(t.cc[@intFromEnum(std.posix.V.TIME)]),
        7 => {
            t.cc[@intFromEnum(std.posix.V.TIME)] = @intCast(@min(@max(a.toInt(), 0), 255));
            return termiosToString(rt, &t);
        },
        else => return rt.raiseWith(rt.eArgumentError, "invalid console mode op"),
    }
}

/// `Primitive.rb_io_console_winsize(io, ary_or_nil)`
/// nil -> returns `[row, col]`; `[row, col, xpixel, ypixel]` -> sets winsize.
pub fn builtinWinsize(rt: *Runtime, io_val: Value, arg: Value) Error!Value {
    const fd = try ioFd(rt, io_val);
    if (arg.isNil()) {
        var ws: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
        const rc = std.posix.system.ioctl(fd, @bitCast(@as(u32, std.posix.T.IOCGWINSZ)), @intFromPtr(&ws));
        switch (std.posix.errno(rc)) {
            .SUCCESS => {},
            else => |e| return errno.raise(rt, e, "ioctl(TIOCGWINSZ)", null),
        }
        const scope = rt.newScope();
        defer scope.release();
        const out = scope.holdRef(try RArray.init(rt, 2, rt.cArray));
        try out.get().cast(RArray).push(rt, Value.fromInt(ws.row));
        try out.get().cast(RArray).push(rt, Value.fromInt(ws.col));
        return out.get();
    } else {
        const elems = arg.cast(RArray).slice();
        var ws: std.posix.winsize = .{
            .row = if (elems[0].isNil()) 0 else @intCast(@as(u16, @truncate(@as(u64, @bitCast(elems[0].toInt()))))),
            .col = if (elems[1].isNil()) 0 else @intCast(@as(u16, @truncate(@as(u64, @bitCast(elems[1].toInt()))))),
            .xpixel = if (elems.len >= 4 and !elems[2].isNil()) @intCast(@as(u16, @truncate(@as(u64, @bitCast(elems[2].toInt()))))) else 0,
            .ypixel = if (elems.len >= 4 and !elems[3].isNil()) @intCast(@as(u16, @truncate(@as(u64, @bitCast(elems[3].toInt()))))) else 0,
        };
        const rc = std.posix.system.ioctl(fd, @bitCast(TIOCSWINSZ), @intFromPtr(&ws));
        switch (std.posix.errno(rc)) {
            .SUCCESS => {},
            else => |e| return errno.raise(rt, e, "ioctl(TIOCSWINSZ)", null),
        }
        return arg;
    }
}

/// `Primitive.rb_io_console_flush(io, which)`: 0 = iflush, 1 = oflush, 2 = ioflush.
pub fn builtinFlush(rt: *Runtime, io_val: Value, which_val: Value) Error!Value {
    const fd = try ioFd(rt, io_val);
    const sel: c_int = switch (which_val.toInt()) {
        0 => TCIFLUSH,
        1 => TCOFLUSH,
        else => TCIOFLUSH,
    };
    if (tcflush(fd, sel) < 0) {
        return errno.raise(rt, errno.last(), "tcflush", null);
    }
    return io_val;
}

/// `Primitive.rb_io_console_ttyname(io)` -> String or nil.
pub fn builtinTtyname(rt: *Runtime, io_val: Value) Error!Value {
    const fd = try ioFd(rt, io_val);
    const name = ttyname(fd) orelse return .qnil;
    return rt.newString(std.mem.span(name));
}

const testing = std.testing;
const Process = @import("process.zig").Process;

test "ZRuby::IOConsole raises ENOTTY on pipes and IOError on closed streams" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\r, w = IO.pipe
        \\e1 = begin; ZRuby::IOConsole.winsize(r); rescue Errno::ENOTTY; :notty; end
        \\e2 = begin; ZRuby::IOConsole.get_termios(r); rescue Errno::ENOTTY; :notty; end
        \\tname = ZRuby::IOConsole.ttyname(r)
        \\r.close
        \\w.close
        \\e3 = begin; ZRuby::IOConsole.winsize(r); rescue IOError; :closed; end
        \\[e1, e2, tname, e3].inspect
    );
    try testing.expectEqualStrings("[:notty, :notty, nil, :closed]", v.cast(RString).slice());
}
