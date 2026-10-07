const std = @import("std");
const ThreadState = @import("thread.zig").ThreadState;

pub const Wants = enum {
    read,
    write,

    fn filter(self: Wants) i16 {
        return switch (self) {
            .read => std.c.EVFILT.READ,
            .write => std.c.EVFILT.WRITE,
        };
    }
};

pub const Reactor = struct {
    kq: i32 = -1,
    /// How many threads are parked on an fd. The scheduler reads this to tell "nothing
    /// to run *yet*" (poll and wait) from "nothing to run, ever" (deadlock).
    parked: usize = 0,

    wake_r: i32 = -1,
    wake_w: std.atomic.Value(i32) = .init(-1),

    const empty_changelist: [*]const std.c.Kevent = (&[_]std.c.Kevent{}).ptr;

    fn ensureOpen(self: *Reactor) !void {
        if (self.kq >= 0) return;
        const kq = std.c.kqueue();
        if (kq < 0) return error.ReactorOpenFailed;
        self.kq = kq;
    }

    /// Arm a one-shot readiness watch on `fd` for `ts`, which is about to park.
    ///
    /// `EV_ONESHOT` means the registration deletes itself on delivery, so a thread that
    /// parks, wakes and parks again re-arms each time and nothing has to be unregistered
    /// on the wake path — including when the thread dies before the fd is ever ready.
    /// The exception is a thread woken *without* its event, for a trap: `cancel`.
    pub fn register(self: *Reactor, fd: i32, wants: Wants, ts: *ThreadState) !void {
        try self.ensureOpen();

        var ev = std.c.Kevent{
            .ident = @intCast(fd),
            .filter = wants.filter(),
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

        ts.waiting_fd = fd;
        ts.waiting_filter = wants.filter();
        ts.interruptible = true;
        self.parked += 1;
    }

    /// Take back the registration `ts` parked on, so it can be woken early. Its event
    /// may still be armed, and would otherwise wake it again later and count it twice.
    pub fn cancel(self: *Reactor, ts: *ThreadState) void {
        std.debug.assert(ts.interruptible);
        var ev = std.c.Kevent{
            .ident = @intCast(ts.waiting_fd),
            .filter = ts.waiting_filter,
            .flags = std.c.EV.DELETE,
            .fflags = 0,
            .data = 0,
            .udata = 0,
        };
        const zero = std.c.timespec{ .sec = 0, .nsec = 0 };
        var none: [0]std.c.Kevent = undefined;
        // `ENOENT` if the fd was closed under it, which dropped the registration too.
        _ = std.c.kevent(self.kq, (&ev)[0..1].ptr, 1, &none, 0, &zero);
        ts.waiting_fd = -1;
        ts.interruptible = false;
        self.parked -= 1;
    }

    /// Open the wakeup pipe and register its read end. Idempotent.
    pub fn enableWakeup(self: *Reactor) !void {
        if (self.wake_r >= 0) return;
        try self.ensureOpen();
        var fds: [2]std.c.fd_t = undefined;
        if (std.c.pipe(&fds) != 0) return error.ReactorOpenFailed;
        errdefer for (fds) |fd| {
            _ = std.c.close(fd);
        };
        for (fds) |fd| {
            try @import("io.zig").setNonblock(fd);
            if (std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC)) < 0) return error.ReactorOpenFailed;
        }

        var ev = std.c.Kevent{
            .ident = @intCast(fds[0]),
            .filter = std.c.EVFILT.READ,
            .flags = std.c.EV.ADD,
            .fflags = 0,
            .data = 0,
            .udata = wakeup_udata,
        };
        const zero = std.c.timespec{ .sec = 0, .nsec = 0 };
        var none: [0]std.c.Kevent = undefined;
        if (std.c.kevent(self.kq, (&ev)[0..1].ptr, 1, &none, 0, &zero) < 0) return error.ReactorRegisterFailed;

        self.wake_r = fds[0];
        self.wake_w.store(fds[1], .release);
    }

    /// Wake a `poll` that is asleep, or make the next one return at once. Safe from a
    /// signal handler: one `write`, with `errno` put back the way it was found.
    pub fn poke(self: *Reactor) void {
        const fd = self.wake_w.load(.acquire);
        if (fd < 0) return;
        const saved = std.c._errno().*;
        defer std.c._errno().* = saved;
        const byte: u8 = 0;
        // A full pipe already has a wakeup in it.
        _ = std.c.write(fd, @ptrCast(&byte), 1);
    }

    fn drainWakeup(self: *Reactor) void {
        var buf: [64]u8 = undefined;
        while (std.c.read(self.wake_r, &buf, buf.len) > 0) {}
    }

    const wakeup_udata: usize = 0;

    /// Arm a one-shot watch for child `pid` exiting, for `ts`, which is about to park.
    /// Returns false when there is nothing to wait for
    pub fn registerExit(self: *Reactor, pid: std.c.pid_t, ts: *ThreadState) !bool {
        try self.ensureOpen();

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

        self.parked += 1;
        return true;
    }

    /// Collect ready fds and mark their threads runnable, returning how many woke.
    ///
    /// `block = true` sleeps until at least one is ready or the reactor is poked — what
    /// the scheduler does when it has nothing else to run. A poke wakes nobody, so this
    /// can return 0 either way.
    pub fn poll(self: *Reactor, block: bool) !usize {
        if (self.kq < 0) return 0;

        var events: [64]std.c.Kevent = undefined;
        const zero = std.c.timespec{ .sec = 0, .nsec = 0 };

        const n = while (true) {
            const rc = std.c.kevent(
                self.kq,
                empty_changelist,
                0,
                &events,
                events.len,
                if (block) null else &zero,
            );
            if (rc >= 0) break @as(usize, @intCast(rc));
            // A signal can cut the sleep short with nothing ready; that is not an error.
            if (std.c.errno(rc) == .INTR) continue;
            return error.ReactorPollFailed;
        };

        var woke: usize = 0;
        for (events[0..n]) |ev| {
            if (ev.udata == wakeup_udata) {
                self.drainWakeup();
                continue;
            }
            woke += 1;
            const ts: *ThreadState = @ptrFromInt(ev.udata);
            // `EV_ERROR` and `EV_EOF` both wake the thread rather than being handled
            // here: it retries the syscall, which reports the real error (or the clean
            // 0-byte EOF) far better than this layer could guess at it.
            ts.status = .runnable;
            ts.waiting_fd = -1;
            ts.interruptible = false;
            self.parked -= 1;
        }
        return woke;
    }

    pub fn deinit(self: *Reactor) void {
        if (self.wake_r >= 0) {
            _ = std.c.close(self.wake_r);
            _ = std.c.close(self.wake_w.swap(-1, .acq_rel));
            self.wake_r = -1;
        }
        if (self.kq >= 0) {
            _ = std.c.close(self.kq);
            self.kq = -1;
        }
    }
};
