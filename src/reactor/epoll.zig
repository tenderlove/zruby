const std = @import("std");
const linux = std.os.linux;
const ThreadState = @import("../thread.zig").ThreadState;
const Wants = @import("../reactor.zig").Wants;

const Epoll = @This();

ep: i32 = -1,
/// epoll keeps one entry per fd, where kqueue keeps one per (fd, filter), so the thread
/// parked for each direction lives here and the entry's interest is derived from it.
slots: std.ArrayList(Waiters) = .empty,

const Waiters = struct {
    read: ?*ThreadState = null,
    write: ?*ThreadState = null,

    fn slot(self: *Waiters, wants: Wants) *?*ThreadState {
        return switch (wants) {
            .read => &self.read,
            .write => &self.write,
        };
    }

    fn empty(self: Waiters) bool {
        return self.read == null and self.write == null;
    }

    fn interest(self: Waiters) u32 {
        var m: u32 = linux.EPOLL.ONESHOT;
        if (self.read != null) m |= linux.EPOLL.IN;
        if (self.write != null) m |= linux.EPOLL.OUT;
        return m;
    }
};

/// What `epoll_event.data` holds: 0 for the wakeup pipe, a `ThreadState` pointer (aligned,
/// so even) for a child-exit watch, and the fd shifted up with the low bit set for an fd.
const wakeup_tag: u64 = 0;

fn fdTag(fd: i32) u64 {
    return (@as(u64, @intCast(fd)) << 1) | 1;
}

pub fn isOpen(self: *const Epoll) bool {
    return self.ep >= 0;
}

pub fn open(self: *Epoll, _: std.mem.Allocator) !void {
    if (self.ep >= 0) return;
    const rc = linux.epoll_create1(linux.EPOLL.CLOEXEC);
    if (linux.errno(rc) != .SUCCESS) return error.ReactorOpenFailed;
    self.ep = @intCast(rc);
}

/// Re-arm `fd` for whoever is still waiting. `EPOLLONESHOT` disarms the whole entry when
/// either direction fires, so the other direction has to be put back.
fn ctl(self: *Epoll, fd: i32, w: Waiters) !void {
    var ev = linux.epoll_event{ .events = w.interest(), .data = .{ .u64 = fdTag(fd) } };
    var rc = linux.epoll_ctl(self.ep, linux.EPOLL.CTL_MOD, fd, &ev);
    if (linux.errno(rc) == .NOENT) rc = linux.epoll_ctl(self.ep, linux.EPOLL.CTL_ADD, fd, &ev);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        // Regular files and `/dev/null` can't be polled; they are always ready.
        .PERM => return error.NotPollable,
        else => return error.ReactorRegisterFailed,
    }
}

fn ensureSlot(self: *Epoll, mem: std.mem.Allocator, fd: i32) !*Waiters {
    const idx: usize = @intCast(fd);
    if (idx >= self.slots.items.len) {
        const old_len = self.slots.items.len;
        const new_len = idx + 1;
        try self.slots.ensureTotalCapacity(mem, new_len);
        self.slots.appendNTimesAssumeCapacity(.{}, new_len - old_len);
    }
    return &self.slots.items[idx];
}

fn slotPtr(self: *Epoll, fd: i32) ?*Waiters {
    if (fd < 0) return null;
    const idx: usize = @intCast(fd);
    if (idx >= self.slots.items.len) return null;
    return &self.slots.items[idx];
}

/// Returns false when `fd` is always ready, so there is nothing to park on.
pub fn arm(self: *Epoll, fd: i32, wants: Wants, ts: *ThreadState, mem: std.mem.Allocator) !bool {
    const w = try self.ensureSlot(mem, fd);
    const slot = w.slot(wants);
    const prev = slot.*;
    slot.* = ts;
    self.ctl(fd, w.*) catch |e| {
        slot.* = prev;
        if (e == error.NotPollable) return false;
        return e;
    };
    return true;
}

pub fn disarm(self: *Epoll, ts: *ThreadState) void {
    self.disarmFd(ts.waiting_fd, ts.waiting_wants, ts);
}

pub fn disarmFd(self: *Epoll, fd: i32, wants: Wants, ts: *ThreadState) void {
    const w = self.slotPtr(fd) orelse return;
    const slot = w.slot(wants);
    if (slot.* == ts) slot.* = null;
    if (w.empty()) {
        // `ENOENT`/`EBADF` if the fd was closed under it, which dropped the entry too.
        _ = linux.epoll_ctl(self.ep, linux.EPOLL.CTL_DEL, fd, null);
    } else {
        self.ctl(fd, w.*) catch {};
    }
}

/// Watches `pid` through a pidfd, which stays in `ts.waiting_fd` until the exit is
/// delivered. Returns false when there is nothing to wait for.
pub fn armExit(self: *Epoll, pid: std.c.pid_t, ts: *ThreadState) !bool {
    const rc = linux.pidfd_open(pid, 0);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .SRCH => return false,
        else => return error.ReactorRegisterFailed,
    }
    const pidfd: i32 = @intCast(rc);
    var ev = linux.epoll_event{
        .events = linux.EPOLL.IN | linux.EPOLL.ONESHOT,
        .data = .{ .u64 = @intFromPtr(ts) },
    };
    if (linux.errno(linux.epoll_ctl(self.ep, linux.EPOLL.CTL_ADD, pidfd, &ev)) != .SUCCESS) {
        _ = std.c.close(pidfd);
        return error.ReactorRegisterFailed;
    }
    ts.waiting_fd = pidfd;
    return true;
}

pub fn disarmExit(self: *Epoll, _: std.c.pid_t, ts: *ThreadState) void {
    if (ts.waiting_fd >= 0) {
        _ = linux.epoll_ctl(self.ep, linux.EPOLL.CTL_DEL, ts.waiting_fd, null);
        _ = std.c.close(ts.waiting_fd);
        ts.waiting_fd = -1;
    }
}

pub fn armWakeup(self: *Epoll, fd: i32) !void {
    var ev = linux.epoll_event{ .events = linux.EPOLL.IN, .data = .{ .u64 = wakeup_tag } };
    if (linux.errno(linux.epoll_ctl(self.ep, linux.EPOLL.CTL_ADD, fd, &ev)) != .SUCCESS) return error.ReactorRegisterFailed;
}

const max_events = 512;

/// One event can wake both the reader and the writer of an fd.
pub const max_ready = max_events * 2;

/// Fill `out` with the threads whose watch fired, and set `wakeup` if the wakeup pipe
/// did. `out` needs room for `max_ready` threads. Waits up to `timeout_ns`, forever
/// when null.
pub fn wait(self: *Epoll, timeout_ns: ?u64, out: []*ThreadState, wakeup: *bool) !usize {
    var events: [max_events]linux.epoll_event = undefined;
    // Rounded up, so a wait never ends before the deadline it was asked for.
    const ms: i32 = if (timeout_ns) |ns|
        @intCast(@min(std.math.divCeil(u64, ns, std.time.ns_per_ms) catch unreachable, std.math.maxInt(i32)))
    else
        -1;

    const rc = linux.epoll_wait(self.ep, &events, events.len, ms);
    const n = switch (linux.errno(rc)) {
        .SUCCESS => rc,
        // A signal can cut the wait short with nothing ready, even under `SA_RESTART`;
        // that is not an error, and the scheduler works out how long is left.
        .INTR => 0,
        else => return error.ReactorPollFailed,
    };

    var woke: usize = 0;
    for (events[0..n]) |ev| {
        const tag = ev.data.u64;
        if (tag == wakeup_tag) {
            wakeup.* = true;
            continue;
        }
        if (tag & 1 == 0) {
            const ts: *ThreadState = @ptrFromInt(tag);
            _ = std.c.close(ts.waiting_fd);
            out[woke] = ts;
            woke += 1;
            continue;
        }

        const fd: i32 = @intCast(tag >> 1);
        const w = self.slotPtr(fd) orelse continue;
        // `ERR` and `HUP` wake both directions rather than being handled here: the
        // thread retries the syscall, which reports the real error or the clean EOF.
        const broken = ev.events & (linux.EPOLL.ERR | linux.EPOLL.HUP) != 0;
        if (w.read) |ts| if (broken or ev.events & linux.EPOLL.IN != 0) {
            out[woke] = ts;
            woke += 1;
            w.read = null;
        };
        if (w.write) |ts| if (broken or ev.events & linux.EPOLL.OUT != 0) {
            out[woke] = ts;
            woke += 1;
            w.write = null;
        };
        if (!w.empty()) {
            self.ctl(fd, w.*) catch {};
        }
    }
    return woke;
}

pub fn deinit(self: *Epoll, mem: std.mem.Allocator) void {
    if (self.ep >= 0) {
        _ = std.c.close(self.ep);
        self.ep = -1;
    }
    self.slots.deinit(mem);
}
