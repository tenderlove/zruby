const std = @import("std");
const ThreadState = @import("../thread.zig").ThreadState;
const Wants = @import("../reactor.zig").Wants;

const Kqueue = @This();

kq: i32 = -1,

const empty_changelist: [*]const std.c.Kevent = (&[_]std.c.Kevent{}).ptr;

fn filter(wants: Wants) i16 {
    return switch (wants) {
        .read => std.c.EVFILT.READ,
        .write => std.c.EVFILT.WRITE,
    };
}

pub fn isOpen(self: *const Kqueue) bool {
    return self.kq >= 0;
}

pub fn open(self: *Kqueue, _: std.mem.Allocator) !void {
    if (self.kq >= 0) return;
    const kq = std.c.kqueue();
    if (kq < 0) return error.ReactorOpenFailed;
    self.kq = kq;
}

/// `EV_ONESHOT` means the registration deletes itself on delivery, so a thread that
/// parks, wakes and parks again re-arms each time and nothing has to be unregistered
/// on the wake path — including when the thread dies before the fd is ever ready.
/// The exception is a thread woken *without* its event, for a trap: `disarm`.
pub fn arm(self: *Kqueue, fd: i32, wants: Wants, ts: *ThreadState, _: std.mem.Allocator) !bool {
    var ev = std.c.Kevent{
        .ident = @intCast(fd),
        .filter = filter(wants),
        .flags = std.c.EV.ADD | std.c.EV.ONESHOT,
        .fflags = 0,
        .data = 0,
        .udata = @intFromPtr(ts),
    };
    const zero = std.c.timespec{ .sec = 0, .nsec = 0 };
    // `nevents = 0`: apply the change and return without collecting anything. The
    // eventlist is still a mutable pointer, so it needs a (zero-length) array of
    // its own rather than the shared const one.
    var none: [0]std.c.Kevent = undefined;
    const rc = std.c.kevent(self.kq, (&ev)[0..1].ptr, 1, &none, 0, &zero);
    if (rc < 0) return error.ReactorRegisterFailed;
    return true;
}

pub fn disarm(self: *Kqueue, ts: *ThreadState) void {
    self.disarmFd(ts.waiting_fd, ts.waiting_wants, ts);
}

pub fn disarmFd(self: *Kqueue, fd: i32, wants: Wants, _: *ThreadState) void {
    var ev = std.c.Kevent{
        .ident = @intCast(fd),
        .filter = filter(wants),
        .flags = std.c.EV.DELETE,
        .fflags = 0,
        .data = 0,
        .udata = 0,
    };
    const zero = std.c.timespec{ .sec = 0, .nsec = 0 };
    var none: [0]std.c.Kevent = undefined;
    // `ENOENT` if the fd was closed under it, which dropped the registration too.
    _ = std.c.kevent(self.kq, (&ev)[0..1].ptr, 1, &none, 0, &zero);
}

/// Returns false when there is nothing to wait for.
pub fn armExit(self: *Kqueue, pid: std.c.pid_t, ts: *ThreadState) !bool {
    var ev = std.c.Kevent{
        .ident = @intCast(pid),
        .filter = std.c.EVFILT.PROC,
        .flags = std.c.EV.ADD | std.c.EV.ONESHOT,
        .fflags = std.c.NOTE.EXIT,
        .data = 0,
        .udata = @intFromPtr(ts),
    };
    const zero = std.c.timespec{ .sec = 0, .nsec = 0 };
    var none: [0]std.c.Kevent = undefined;
    const rc = std.c.kevent(self.kq, (&ev)[0..1].ptr, 1, &none, 0, &zero);
    if (rc < 0) {
        if (std.c.errno(rc) == .SRCH) return false;
        return error.ReactorRegisterFailed;
    }
    return true;
}

pub fn armWakeup(self: *Kqueue, fd: i32) !void {
    var ev = std.c.Kevent{
        .ident = @intCast(fd),
        .filter = std.c.EVFILT.READ,
        .flags = std.c.EV.ADD,
        .fflags = 0,
        .data = 0,
        .udata = wakeup_udata,
    };
    const zero = std.c.timespec{ .sec = 0, .nsec = 0 };
    var none: [0]std.c.Kevent = undefined;
    if (std.c.kevent(self.kq, (&ev)[0..1].ptr, 1, &none, 0, &zero) < 0) return error.ReactorRegisterFailed;
}

const wakeup_udata: usize = 0;

pub const max_ready = 64;

/// Fill `out` with the threads whose watch fired, and set `wakeup` if the wakeup pipe
/// did. `out` needs room for `max_ready` threads. Waits up to `timeout_ns`, forever
/// when null.
pub fn wait(self: *Kqueue, timeout_ns: ?u64, out: []*ThreadState, wakeup: *bool) !usize {
    var events: [max_ready]std.c.Kevent = undefined;
    const limit: ?std.c.timespec = if (timeout_ns) |ns| .{
        .sec = @intCast(ns / std.time.ns_per_s),
        .nsec = @intCast(ns % std.time.ns_per_s),
    } else null;

    const rc = std.c.kevent(
        self.kq,
        empty_changelist,
        0,
        &events,
        events.len,
        if (limit) |*l| l else null,
    );
    // A signal can cut the wait short with nothing ready; that is not an error, and
    // the scheduler works out how long is left.
    if (rc < 0) return if (std.c.errno(rc) == .INTR) 0 else error.ReactorPollFailed;
    const n: usize = @intCast(rc);

    var woke: usize = 0;
    for (events[0..n]) |ev| {
        if (ev.udata == wakeup_udata) {
            wakeup.* = true;
            continue;
        }
        out[woke] = @ptrFromInt(ev.udata);
        woke += 1;
    }
    return woke;
}

pub fn deinit(self: *Kqueue, _: std.mem.Allocator) void {
    if (self.kq >= 0) {
        _ = std.c.close(self.kq);
        self.kq = -1;
    }
}
