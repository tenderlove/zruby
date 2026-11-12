const std = @import("std");
const builtin = @import("builtin");
const ThreadState = @import("thread.zig").ThreadState;

pub const Wants = enum { read, write };

const Backend = switch (builtin.os.tag) {
    .linux => @import("reactor/epoll.zig"),
    else => @import("reactor/kqueue.zig"),
};

pub const Reactor = struct {
    pub const Watch = struct {
        fd: i32,
        wants: Wants,
    };

    const WaitEntry = struct {
        ts: *ThreadState,
        fd: i32,
        wants: Wants,
    };

    backend: Backend = .{},
    /// How many threads are parked on an fd. The scheduler reads this to tell "nothing
    /// to run *yet*" (poll and wait) from "nothing to run, ever" (deadlock).
    parked: usize = 0,
    /// The threads parked on an fd through `register` or `registerMany`.
    waiters: std.ArrayList(WaitEntry) = .empty,

    wake_r: i32 = -1,
    wake_w: std.atomic.Value(i32) = .init(-1),

    /// Arm a one-shot readiness watch on `fd` for `ts`, which is about to park.
    /// Returns false when `fd` is always ready, so there is nothing to park on.
    pub fn register(self: *Reactor, mem: std.mem.Allocator, fd: i32, wants: Wants, ts: *ThreadState) !bool {
        try self.backend.open(mem);
        try self.waiters.ensureUnusedCapacity(mem, 1);
        if (self.waiterOn(fd, wants, null) == null) {
            if (!try self.backend.arm(fd, wants, ts, mem)) return false;
        }

        ts.waiting_fd = fd;
        ts.waiting_wants = wants;
        ts.interruptible = true;
        self.waiters.appendAssumeCapacity(.{ .ts = ts, .fd = fd, .wants = wants });
        self.parked += 1;
        return true;
    }

    /// Arm one-shot readiness watches on all `watches` for `ts` (multi-fd `IO.select`).
    /// Returns false if any fd is always ready, rolling back watches armed in this call.
    pub fn registerMany(self: *Reactor, mem: std.mem.Allocator, watches: []const Watch, ts: *ThreadState) !bool {
        try self.backend.open(mem);
        try self.waiters.ensureUnusedCapacity(mem, watches.len);
        const start_len = self.waiters.items.len;
        errdefer self.rollbackWatches(mem, ts, start_len);

        for (watches) |w| {
            // Avoid duplicate (ts, fd, wants) entries if caller listed the same fd twice.
            var dup = false;
            for (self.waiters.items[start_len..]) |existing| {
                if (existing.fd == w.fd and existing.wants == w.wants) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;

            if (self.waiterOn(w.fd, w.wants, null) == null) {
                if (!try self.backend.arm(w.fd, w.wants, ts, mem)) {
                    self.rollbackWatches(mem, ts, start_len);
                    return false;
                }
            }
            self.waiters.appendAssumeCapacity(.{ .ts = ts, .fd = w.fd, .wants = w.wants });
        }

        ts.waiting_fd = -2;
        ts.interruptible = true;
        self.parked += 1;
        return true;
    }

    fn rollbackWatches(self: *Reactor, mem: std.mem.Allocator, ts: *ThreadState, start_len: usize) void {
        while (self.waiters.items.len > start_len) {
            const w = self.waiters.pop().?;
            if (self.waiterOn(w.fd, w.wants, ts)) |other| {
                _ = self.backend.arm(w.fd, w.wants, other, mem) catch false;
            } else {
                self.backend.disarmFd(w.fd, w.wants, ts);
            }
        }
    }

    /// Take back the registration `ts` parked on, so it can be woken early. Its event
    /// may still be armed, and would otherwise wake it again later and count it twice.
    pub fn cancel(self: *Reactor, mem: std.mem.Allocator, ts: *ThreadState) void {
        std.debug.assert(ts.interruptible);
        if (ts.waiting_fd == -2) {
            self.cancelAllFor(mem, ts);
            return;
        }
        const fd = ts.waiting_fd;
        const wants = ts.waiting_wants;
        if (self.waiterOn(fd, wants, ts)) |other| {
            const ok = self.backend.arm(fd, wants, other, mem) catch false;
            if (!ok) self.backend.disarm(ts);
            self.unparkFd(ts);
            if (!ok) self.wakeKey(fd, wants);
        } else {
            self.backend.disarm(ts);
            self.unparkFd(ts);
        }
    }

    fn cancelAllFor(self: *Reactor, mem: std.mem.Allocator, ts: *ThreadState) void {
        var i = self.waiters.items.len;
        while (i > 0) {
            i -= 1;
            const w = self.waiters.items[i];
            if (w.ts != ts) continue;
            _ = self.waiters.swapRemove(i);
            if (self.waiterOn(w.fd, w.wants, ts)) |other| {
                const ok = self.backend.arm(w.fd, w.wants, other, mem) catch false;
                if (!ok) self.backend.disarmFd(w.fd, w.wants, ts);
            } else {
                self.backend.disarmFd(w.fd, w.wants, ts);
            }
        }
        ts.waiting_fd = -1;
        ts.interruptible = false;
        self.parked -= 1;
    }

    /// A thread other than `except` parked on `(fd, wants)`, if any.
    fn waiterOn(self: *const Reactor, fd: i32, wants: Wants, except: ?*ThreadState) ?*ThreadState {
        for (self.waiters.items) |w| {
            if (w.ts != except and w.fd == fd and w.wants == wants) return w.ts;
        }
        return null;
    }

    /// `ts` is no longer parked on its fd, whichever way that came about.
    fn unparkFd(self: *Reactor, ts: *ThreadState) void {
        for (self.waiters.items, 0..) |w, i| {
            if (w.ts == ts) {
                _ = self.waiters.swapRemove(i);
                break;
            }
        }
        ts.waiting_fd = -1;
        ts.interruptible = false;
        self.parked -= 1;
    }

    /// Make every thread parked on `(fd, wants)` runnable.
    fn wakeKey(self: *Reactor, fd: i32, wants: Wants) void {
        while (self.waiterOn(fd, wants, null)) |w| {
            w.setStatus(.runnable);
            self.unparkFd(w);
        }
    }

    /// Open the wakeup pipe and register its read end. Idempotent.
    pub fn enableWakeup(self: *Reactor, mem: std.mem.Allocator) !void {
        if (self.wake_r >= 0) return;
        try self.backend.open(mem);
        var fds: [2]std.c.fd_t = undefined;
        if (std.c.pipe(&fds) != 0) return error.ReactorOpenFailed;
        errdefer for (fds) |fd| {
            _ = std.c.close(fd);
        };
        for (fds) |fd| {
            try @import("io.zig").setNonblock(fd);
            if (std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC)) < 0) return error.ReactorOpenFailed;
        }

        try self.backend.armWakeup(fds[0]);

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

    /// Arm a one-shot watch for child `pid` exiting, for `ts`, which is about to park.
    /// Returns false when there is nothing to wait for
    pub fn registerExit(self: *Reactor, mem: std.mem.Allocator, pid: std.c.pid_t, ts: *ThreadState) !bool {
        try self.backend.open(mem);
        if (!try self.backend.armExit(pid, ts)) return false;
        self.parked += 1;
        return true;
    }

    /// Collect ready fds and mark their threads runnable, returning how many woke.
    ///
    /// Waits up to `timeout_ns` for one to be ready or the reactor to be poked, forever
    /// when null; that's what the scheduler does when it has nothing else to run. A
    /// poke or a timeout wakes nobody, so this can return 0 either way.
    pub fn poll(self: *Reactor, mem: std.mem.Allocator, timeout_ns: ?u64) !usize {
        if (!self.backend.isOpen()) {
            if (timeout_ns == 0) return 0;
            // Only a sleeping thread gets here without fds: the wait is its timer.
            try self.backend.open(mem);
        }

        var ready: [Backend.max_ready]*ThreadState = undefined;
        var wakeup = false;
        const n = try self.backend.wait(timeout_ns, &ready, &wakeup);
        if (wakeup) self.drainWakeup();

        for (ready[0..n]) |ts| {
            if (ts.interruptible) {
                if (ts.waiting_fd == -2) {
                    self.cancelAllFor(mem, ts);
                    ts.setStatus(.runnable);
                } else {
                    // The one-shot watch is gone, so everyone it stood for goes: each
                    // retries its syscall, and whoever loses the race parks again.
                    self.wakeKey(ts.waiting_fd, ts.waiting_wants);
                }
            } else if (ts.status == .io_wait) {
                // A child-exit watch (`registerExit`), one thread each.
                ts.setStatus(.runnable);
                ts.waiting_fd = -1;
                self.parked -= 1;
            }
        }
        return n;
    }

    pub fn deinit(self: *Reactor, mem: std.mem.Allocator) void {
        self.waiters.deinit(mem);
        if (self.wake_r >= 0) {
            _ = std.c.close(self.wake_r);
            _ = std.c.close(self.wake_w.swap(-1, .acq_rel));
            self.wake_r = -1;
        }
        self.backend.deinit(mem);
    }

    pub fn afterForkChild(self: *Reactor, mem: std.mem.Allocator) void {
        const had_wakeup = self.wake_r >= 0;
        if (self.wake_r >= 0) {
            _ = std.c.close(self.wake_r);
            _ = std.c.close(self.wake_w.swap(-1, .acq_rel));
            self.wake_r = -1;
        }
        self.backend.deinit(mem);
        self.backend = .{};
        self.parked = 0;
        self.waiters.clearRetainingCapacity();
        if (had_wakeup) {
            self.enableWakeup(mem) catch {};
        }
    }
};
