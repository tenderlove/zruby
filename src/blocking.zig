const std = @import("std");
const ThreadState = @import("thread.zig").ThreadState;
const Reactor = @import("reactor.zig").Reactor;

pub const Job = struct {
    run: *const fn (*Job) void,
    waiter: *ThreadState = undefined,
    pool: ?*Blocking = null,
    next: ?*Job = null,
    /// Set by `Blocking.interrupt` before the worker is signalled. `run` sees its
    /// syscall fail with `EINTR`; it retries unless this is set, then gives up with
    /// `EINTR` for the waiter to take its interrupt on.
    interrupted: std.atomic.Value(bool) = .init(false),
    destroy: ?*const fn (*Job) void = null,

    pub fn isInterrupted(self: *const Job) bool {
        return self.interrupted.load(.acquire);
    }
};

/// Delivered to a worker to get its syscall back with `EINTR`. Reserved from `trap`.
const unblock_signal: std.c.SIG = .VTALRM;
var handler_installed = std.atomic.Value(bool).init(false);

fn onUnblock(_: std.c.SIG) callconv(.c) void {}

/// The handler does nothing; without `SA_RESTART`, its delivery is what matters.
fn installHandler() void {
    if (handler_installed.swap(true, .acq_rel)) return;
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = onUnblock },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(unblock_signal, &act, null);
}

/// The worker threads behind `Scheduler.runBlocking`. Started on demand and kept idle
/// once started.
pub const Blocking = struct {
    const max_workers = 16;
    /// How often a job that was interrupted but hasn't come back gets signalled again.
    pub const kick_interval_ns: u64 = 10 * std.time.ns_per_ms;

    /// Heap-allocated, so an orphaned worker can outlive the pool.
    const Worker = struct {
        thread: std.Thread = undefined,
        /// What it's running now. Under `mutex`.
        job: ?*Job = null,
        /// Whichever of the worker finishing and the pool orphaning it moves this off
        /// `.busy` first wins.
        state: std.atomic.Value(enum(u8) { idle, busy, orphaned }) = .init(.idle),
    };

    mutex: std.c.pthread_mutex_t = .{},
    cond: std.c.pthread_cond_t = .{},
    head: ?*Job = null,
    tail: ?*Job = null,
    queued: usize = 0,
    idle: usize = 0,
    stop: bool = false,
    workers: [max_workers]*Worker = undefined,
    started: usize = 0,

    /// Finished jobs, pushed by workers and taken by the scheduler.
    done: std.atomic.Value(?*Job) = .init(null),
    /// Submitted and not taken back yet. Scheduler thread only.
    pending: usize = 0,

    /// Queue `job` for a worker, which pokes `reactor` when it's done.
    pub fn submit(self: *Blocking, job: *Job, reactor: *Reactor) !void {
        _ = std.c.pthread_mutex_lock(&self.mutex);
        defer _ = std.c.pthread_mutex_unlock(&self.mutex);

        if (self.idle <= self.queued and self.started < max_workers) {
            installHandler();
            // The new thread starts with our mask; blocked until it sets its own, so a
            // signal meant for the main thread can't land on it in between.
            var old: std.c.sigset_t = undefined;
            _ = std.c.pthread_sigmask(std.c.SIG.BLOCK, &workerMask(), &old);
            defer _ = std.c.pthread_sigmask(std.c.SIG.SETMASK, &old, &old);

            spawn: {
                const w = std.heap.c_allocator.create(Worker) catch |e| {
                    if (self.started == 0) return e;
                    break :spawn;
                };
                w.* = .{};
                w.thread = std.Thread.spawn(.{}, work, .{ self, reactor, w }) catch |e| {
                    std.heap.c_allocator.destroy(w);
                    if (self.started == 0) return e;
                    break :spawn;
                };
                self.workers[self.started] = w;
                self.started += 1;
            }
        }
        self.enqueue(job);
    }

    fn enqueue(self: *Blocking, job: *Job) void {
        job.next = null;
        if (self.tail) |t| t.next = job else self.head = job;
        self.tail = job;
        self.queued += 1;
        self.pending += 1;
        _ = std.c.pthread_cond_signal(&self.cond);
    }

    /// Take `job` off the queue if a worker hasn't picked it up. Under `mutex`.
    fn unlink(self: *Blocking, job: *Job) bool {
        var prev: ?*Job = null;
        var cur = self.head;
        while (cur) |j| : ({
            prev = j;
            cur = j.next;
        }) {
            if (j != job) continue;
            if (prev) |p| p.next = j.next else self.head = j.next;
            if (self.tail == j) self.tail = prev;
            self.queued -= 1;
            return true;
        }
        return false;
    }

    /// Every signal but the unblocking one: those go to the main thread, where the trap
    /// handlers expect to run.
    fn workerMask() std.c.sigset_t {
        var set = std.posix.sigfillset();
        std.posix.sigdelset(&set, unblock_signal);
        return set;
    }

    fn work(self: *Blocking, reactor: *Reactor, me: *Worker) void {
        var old: std.c.sigset_t = undefined;
        _ = std.c.pthread_sigmask(std.c.SIG.SETMASK, &workerMask(), &old);

        _ = std.c.pthread_mutex_lock(&self.mutex);
        while (true) {
            while (self.head == null and !self.stop) {
                self.idle += 1;
                _ = std.c.pthread_cond_wait(&self.cond, &self.mutex);
                self.idle -= 1;
            }
            if (self.stop) break;
            const job = self.head.?;
            self.head = job.next;
            if (self.head == null) self.tail = null;
            self.queued -= 1;
            me.job = job;
            me.state.store(.busy, .release);
            _ = std.c.pthread_mutex_unlock(&self.mutex);

            job.run(job);

            if (me.state.cmpxchgStrong(.busy, .idle, .acq_rel, .acquire) != null) {
                // Orphaned: the pool has forgotten us and may be gone already.
                job.destroy.?(job);
                std.heap.c_allocator.destroy(me);
                return;
            }

            // Off the record before it's published: once it's on `done`, the waiter can
            // resume and drop it, and nobody should be signalling us over it.
            _ = std.c.pthread_mutex_lock(&self.mutex);
            me.job = null;
            _ = std.c.pthread_mutex_unlock(&self.mutex);
            self.pushDone(job);
            reactor.poke();

            _ = std.c.pthread_mutex_lock(&self.mutex);
        }
        _ = std.c.pthread_mutex_unlock(&self.mutex);
    }

    fn pushDone(self: *Blocking, job: *Job) void {
        var top = self.done.load(.monotonic);
        while (true) {
            job.next = top;
            top = self.done.cmpxchgWeak(top, job, .release, .monotonic) orelse break;
        }
    }

    /// Make the threads whose jobs finished runnable again.
    pub fn wakeFinished(self: *Blocking) void {
        if (self.done.load(.monotonic) == null) return;
        var job = self.done.swap(null, .acquire);
        while (job) |j| {
            job = j.next;
            j.waiter.setStatus(.runnable);
            self.pending -= 1;
        }
    }

    /// Get `job` to finish early with `EINTR`, so its waiter can take an interrupt. A job
    /// still queued finishes at once; a running one has its worker signalled. The signal
    /// can land before the syscall starts and be lost, which is what `kickInterrupted`
    /// is for. A running job with `destroy` is orphaned with its worker instead, and its
    /// waiter woken.
    pub fn interrupt(self: *Blocking, job: *Job) void {
        _ = std.c.pthread_mutex_lock(&self.mutex);
        defer _ = std.c.pthread_mutex_unlock(&self.mutex);
        job.interrupted.store(true, .release);
        if (self.unlink(job)) {
            self.pending -= 1;
            job.waiter.setStatus(.runnable);
            return;
        }
        for (self.workers[0..self.started], 0..) |w, i| {
            if (w.job != job) continue;
            if (!self.orphan(i)) return self.kick(w);
            self.pending -= 1;
            job.waiter.blocking_job = null;
            job.waiter.setStatus(.runnable);
            return;
        }
    }

    /// Let go of worker `i` and its detachable job, unless it's already finishing.
    /// Under `mutex`.
    fn orphan(self: *Blocking, i: usize) bool {
        const w = self.workers[i];
        const job = w.job orelse return false;
        if (job.destroy == null) return false;
        if (w.state.cmpxchgStrong(.busy, .orphaned, .acq_rel, .acquire) != null) return false;
        self.started -= 1;
        self.workers[i] = self.workers[self.started];
        w.thread.detach();
        return true;
    }

    /// Signal again every worker whose interrupted job hasn't come back. Returns whether
    /// there was one, so the caller knows to come back soon.
    pub fn kickInterrupted(self: *Blocking) bool {
        if (self.pending == 0) return false;
        _ = std.c.pthread_mutex_lock(&self.mutex);
        defer _ = std.c.pthread_mutex_unlock(&self.mutex);
        var any = false;
        for (self.workers[0..self.started]) |w| {
            const j = w.job orelse continue;
            if (!j.isInterrupted()) continue;
            any = true;
            self.kick(w);
        }
        return any;
    }

    fn kick(_: *Blocking, w: *Worker) void {
        _ = std.c.pthread_kill(w.thread.getHandle(), unblock_signal);
    }

    /// Gets the running jobs back and waits for the workers, so no job outlives the
    /// stack it lives on. A detachable job is left to finish on its own.
    pub fn deinit(self: *Blocking) void {
        _ = std.c.pthread_mutex_lock(&self.mutex);
        self.stop = true;
        _ = std.c.pthread_cond_broadcast(&self.cond);
        while (true) {
            var busy = false;
            var i = self.started;
            while (i > 0) {
                i -= 1;
                if (self.orphan(i)) continue;
                const w = self.workers[i];
                const j = w.job orelse continue;
                busy = true;
                j.interrupted.store(true, .release);
                self.kick(w);
            }
            if (!busy) break;
            _ = std.c.pthread_mutex_unlock(&self.mutex);
            _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 1_000_000 }, null);
            _ = std.c.pthread_mutex_lock(&self.mutex);
        }
        _ = std.c.pthread_mutex_unlock(&self.mutex);
        for (self.workers[0..self.started]) |w| {
            w.thread.join();
            std.heap.c_allocator.destroy(w);
        }
        self.started = 0;
        var q = self.head;
        self.head = null;
        self.tail = null;
        self.queued = 0;
        while (q) |j| {
            q = j.next;
            if (j.destroy) |d| d(j);
        }
        var done = self.done.swap(null, .acquire);
        while (done) |j| {
            done = j.next;
            if (j.destroy) |d| d(j);
        }
        self.pending = 0;
    }

    /// The workers didn't survive the fork, and one may have held the lock.
    pub fn afterForkChild(self: *Blocking) void {
        self.* = .{};
    }
};

const testing = std.testing;
const Process = @import("process.zig").Process;
const RString = @import("string.zig").RString;
const Scratch = @import("io.zig").Scratch;

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

fn fifoIn(scratch: *Scratch, mem: std.mem.Allocator) ![]u8 {
    const path = try std.fmt.allocPrintSentinel(mem, "{s}/fifo", .{scratch.root}, 0);
    defer mem.free(path);
    if (mkfifo(path, 0o600) != 0) return error.MkfifoFailed;
    return scratch.lit("fifo");
}

test "File.open on a FIFO parks its thread until the other end opens" {
    const mem = testing.allocator;
    var scratch = try Scratch.init(mem);
    defer scratch.deinit();
    const fifo = try fifoIn(&scratch, mem);
    defer mem.free(fifo);

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Each open blocks until the other happens, so both have to be in flight at once.
    const src = try std.fmt.allocPrint(mem,
        \\t = Thread.new {{ File.open({0s}, "r") {{ |f| f.read }} }}
        \\File.open({0s}, "w") {{ |f| f.write "hi" }}
        \\t.value
    , .{fifo});
    defer mem.free(src);

    const out = try vm.evalString(mem, src);
    try testing.expectEqualStrings("hi", out.cast(RString).slice());
}

test "reading a FIFO before its writer writes parks instead of blocking" {
    const mem = testing.allocator;
    var scratch = try Scratch.init(mem);
    defer scratch.deinit();
    const fifo = try fifoIn(&scratch, mem);
    defer mem.free(fifo);

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Both opens finish together, and the reader gets to its `read` while the writer
    // sleeps. A blocking fd would hang the whole process there.
    const src = try std.fmt.allocPrint(mem,
        \\r = Thread.new {{ File.open({0s}, "r") {{ |f| f.read }} }}
        \\sleep 0.05
        \\w = Thread.new {{ File.open({0s}, "w") {{ |f| sleep 0.05; f.write "late" }} }}
        \\v = r.value
        \\w.join
        \\v
    , .{fifo});
    defer mem.free(src);

    const out = try vm.evalString(mem, src);
    try testing.expectEqualStrings("late", out.cast(RString).slice());
}

test "a thread parked on a blocking call is not a deadlock" {
    const mem = testing.allocator;
    var scratch = try Scratch.init(mem);
    defer scratch.deinit();
    const fifo = try fifoIn(&scratch, mem);
    defer mem.free(fifo);

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // With the main thread joining and nothing parked on an fd, only the pending job
    // says a worker will still wake somebody.
    const src = try std.fmt.allocPrint(mem,
        \\pid = fork {{ File.open({0s}, "w") {{ |f| f.write "from child" }} }}
        \\t = Thread.new {{ File.open({0s}, "r") {{ |f| f.read }} }}
        \\v = t.value
        \\Process.waitpid pid
        \\v
    , .{fifo});
    defer mem.free(src);

    const out = try vm.evalString(mem, src);
    try testing.expectEqualStrings("from child", out.cast(RString).slice());
}

test "Thread#kill and #raise reach a thread blocked in File.open" {
    const mem = testing.allocator;
    var scratch = try Scratch.init(mem);
    defer scratch.deinit();
    const fifo = try fifoIn(&scratch, mem);
    defer mem.free(fifo);

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A FIFO with no writer never opens, so the thread stays in `open` until it's
    // interrupted; the sleep lets it get there first.
    const src = try std.fmt.allocPrint(mem,
        \\t = Thread.new {{ File.open({0s}, "r") {{ |f| f.read }} }}
        \\sleep 0.05
        \\t.kill
        \\t.join
        \\u = Thread.new {{ File.open({0s}, "r") {{ |f| f.read }} rescue $!.message }}
        \\sleep 0.05
        \\u.raise "boom"
        \\[t.alive?, u.value].inspect
    , .{fifo});
    defer mem.free(src);

    const out = try vm.evalString(mem, src);
    try testing.expectEqualStrings("[false, \"boom\"]", out.cast(RString).slice());
}

test "teardown gets back a worker still blocked in open" {
    const mem = testing.allocator;
    var scratch = try Scratch.init(mem);
    defer scratch.deinit();
    const fifo = try fifoIn(&scratch, mem);
    defer mem.free(fifo);

    const vm = try Process.init(mem);
    // The check is that this returns: it has to interrupt the worker's `open`, which
    // would otherwise never finish.
    defer vm.deinit(mem);

    const src = try std.fmt.allocPrint(mem,
        \\Thread.new {{ File.open({0s}, "r") {{ |f| f.read }} }}
        \\sleep 0.05
        \\"main done"
    , .{fifo});
    defer mem.free(src);

    const out = try vm.evalString(mem, src);
    try testing.expectEqualStrings("main done", out.cast(RString).slice());
}
