const std = @import("std");
const builtin = @import("builtin");
const coroutine = @import("coroutine.zig");
const interp = @import("backends/vm/interpreter.zig");
const VM = interp.VM;
const ExecutionContext = interp.ExecutionContext;
const ThreadState = @import("thread.zig").ThreadState;
const RThread = @import("thread.zig").RThread;
const FiberState = @import("fiber.zig").FiberState;
const Pool = @import("fiber.zig").Pool;
const reactor_mod = @import("reactor.zig");
const Reactor = reactor_mod.Reactor;
pub const Wants = reactor_mod.Wants;
const blocking_mod = @import("blocking.zig");
const Blocking = blocking_mod.Blocking;
pub const Job = blocking_mod.Job;
const RArray = @import("array.zig").RArray;
const RHash = @import("hash.zig").RHash;
const Value = @import("value.zig").Value;
const runtime = @import("runtime.zig");
const Error = runtime.Error;
const Runtime = runtime.Runtime;
const IndexedMinHeap = @import("utils/min_heap.zig").IndexedMinHeap;

/// When a running thread is made to give way to the others.
pub const Preemption = union(enum) {
    /// At the first back edge after each tick of a timer this often, in nanoseconds.
    timer: u64,
    /// Never: threads switch only when they block or pass.
    none,

    pub const default: Preemption = .{ .timer = 10 * std.time.ns_per_ms };
};

/// The timer behind `Preemption.timer`. Its OS thread only touches the interrupt word,
/// and only asks while there are threads to switch between.
const Timeslicer = struct {
    slice_ns: u64,
    thread: ?std.Thread = null,
    armed: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(bool) = .init(false),

    fn run(self: *Timeslicer, rt: *Runtime) void {
        while (!self.stop.load(.acquire)) {
            _ = std.c.nanosleep(&.{
                .sec = @intCast(self.slice_ns / std.time.ns_per_s),
                .nsec = @intCast(self.slice_ns % std.time.ns_per_s),
            }, null);
            if (self.armed.load(.acquire)) rt.requestTimeslice();
        }
    }
};

/// Cooperative on a single OS thread: threads run until they finish or yield, or
/// until `preemption` makes them.
///
///   Ruby Thread yields / parks
///     |
///     +-- Thread.pass / timeslice -----------------> Runnable FIFO (run_head/run_tail)
///     |                                                     ^
///     +-- Thread#join / Mutex / CondVar ----------> .blocked (waiting_on / waiting_key)
///     |                                                     |
///     +-- sleep(n) / timed wait ------------------> Timer Min-Heap (timers)
///     |                                                     |
///     +-- Sockets, pipes, IO.select, waitpid -----> Reactor (kqueue / epoll, 1 OS thread)
///     |                                                     |
///     +-- Non-pollable blocking C calls ----------> Blocking Pool (up to 16 OS workers)
///         (getaddrinfo, getnameinfo, open(2),               |
///          Darwin named-FIFO select(2)) ---- pokes wakeup pipe -+
pub const Scheduler = struct {
    const WaitQueue = struct {
        head: ?*ThreadState = null,
        tail: ?*ThreadState = null,
        len: usize = 0,
    };

    initialized: bool = false,
    /// The main thread has ended and the others are being killed. No more can start.
    terminating: bool = false,
    head: ?*ThreadState = null,
    tail: ?*ThreadState = null,
    len: usize = 0,
    main: *ThreadState = undefined,
    current: *ThreadState = undefined,
    run_head: ?*ThreadState = null,
    run_tail: ?*ThreadState = null,
    sleeping_count: usize = 0,
    timers: IndexedMinHeap(ThreadState, "wake_at", "timer_idx") = .{},

    /// The scheduler coroutine: a Zig-only loop on its own stack that every thread yields
    /// to. Created lazily on the first yield (many programs never spawn a thread).
    sched_context: coroutine.Context = .{},
    sched_stack: ?coroutine.MappedStack = null,

    reactor: Reactor = .{},
    blocking: Blocking = .{},
    dns_blocking: Blocking = .{},

    next_serial: u32 = 0,
    next_wait_key: u64 = 1,
    wait_queues: std.AutoHashMapUnmanaged(u64, WaitQueue) = .empty,

    preemption: Preemption = .none,
    preempted: bool = false,
    thread_stacks: FiberState.Sizes = .{},
    fiber_stacks: FiberState.Sizes = .{},
    pool: Pool = .{},
    thread_pool: ?*ThreadState = null,
    thread_pool_len: usize = 0,
    timeslicer: ?Timeslicer = null,
    /// Threads parked until another Ractor wakes them.
    remote_waits: usize = 0,
    /// Wait keys other Ractors woke, for this scheduler's thread to take. Under
    /// `remote_mutex`.
    remote_keys: std.ArrayList(u64) = .empty,
    remote_mutex: std.Io.Mutex = .init,
    remote_posted: std.atomic.Value(bool) = .init(false),

    /// Register the main thread as thread 0. Called at VM init, before bootstrap, so the
    /// main EC is a root from the first allocation. Its `Thread` object is wired later.
    pub fn setMain(self: *Scheduler, main: *ThreadState) void {
        if (self.run_head == main) {
            self.run_head = main.run_next;
            if (self.run_head == null) self.run_tail = null;
            main.run_next = null;
            main.in_run_queue = false;
        }
        self.main = main;
        self.current = main;
        main.status = .running;
        self.initialized = true;
    }

    pub fn makeThread(self: *Scheduler, mem: std.mem.Allocator, rt: *Runtime, vm: *VM, rthread: Value, sizes: FiberState.Sizes) !*ThreadState {
        const root = try self.pool.acquire(rt, mem, sizes, threadEntry);
        errdefer self.pool.release(root);
        const ts = if (self.thread_pool) |recycled| blk: {
            self.thread_pool = recycled.next;
            self.thread_pool_len -= 1;
            break :blk recycled;
        } else try mem.create(ThreadState);
        ts.* = .{
            .rt = rt,
            .vm = vm,
            .root_fiber = root,
            .fiber = root,
            .rthread = rthread,
            .body = Value.absent,
        };
        ts.serial = self.next_serial;
        self.next_serial += 1;
        self.link(ts);
        if (rt.profiler) |p| p.threadStarted(ts.serial);
        return ts;
    }

    fn link(self: *Scheduler, ts: *ThreadState) void {
        ts.prev = self.tail;
        ts.next = null;
        const at = if (self.tail) |t| &t.next else &self.head;
        @atomicStore(?*ThreadState, at, ts, .release);
        self.tail = ts;
        self.len += 1;
        if (ts.status == .runnable) self.enqueueRunnable(ts);
        self.armTimeslices();
    }

    pub fn enqueueRunnable(self: *Scheduler, t: *ThreadState) void {
        if (t.in_run_queue) return;
        t.run_next = null;
        if (self.run_tail) |tail| tail.run_next = t else self.run_head = t;
        self.run_tail = t;
        t.in_run_queue = true;
    }

    /// Timeslices only matter with another thread to switch to. The timer thread starts
    /// with the second green thread and stays, idle, once there is one again.
    fn armTimeslices(self: *Scheduler) void {
        const slice_ns = switch (self.preemption) {
            .timer => |ns| ns,
            .none => return,
        };
        const want = self.len >= 2;
        if (self.timeslicer == null) {
            if (!want) return;
            self.timeslicer = .{ .slice_ns = slice_ns };
            const ts = &self.timeslicer.?;
            ts.thread = std.Thread.spawn(.{}, Timeslicer.run, .{ ts, self.main.rt }) catch null;
        }
        self.timeslicer.?.armed.store(want, .release);
    }

    pub fn iterator(self: *const Scheduler) Iterator {
        return .{ .at = self.head };
    }

    pub const Iterator = struct {
        at: ?*ThreadState,

        pub fn next(it: *Iterator) ?*ThreadState {
            const t = it.at orelse return null;
            it.at = t.next;
            return t;
        }
    };

    /// Create a runnable thread that will run `body` (a `Proc`) when first scheduled.
    /// `rthread` is the Ruby `Thread` object it belongs to. Does not switch to it.
    pub fn spawn(self: *Scheduler, mem: std.mem.Allocator, rt: *Runtime, vm: *VM, rthread: Value, body: Value) !*ThreadState {
        const ts = try self.makeThread(mem, rt, vm, rthread, self.thread_stacks);
        ts.body = body;
        return ts;
    }

    /// Block the current thread until `target` finishes or `deadline` passes on the
    /// monotonic clock, running other threads meanwhile. When `target` finished it is
    /// freed by the time this returns; its outcome is on its `Thread`.
    pub fn waitFor(self: *Scheduler, target: *ThreadState, deadline: ?u64) void {
        const me = self.current;
        me.setStatus(.blocked);
        me.waiting_on = target;
        me.join_prev = null;
        me.join_next = target.join_head;
        if (target.join_head) |h| h.join_prev = me;
        target.join_head = me;
        if (deadline) |d| self.armDeadline(me, d);
        self.yieldToSched();
    }

    pub fn newWaitKey(self: *Scheduler) u64 {
        const k = self.next_wait_key;
        self.next_wait_key += 1;
        return k;
    }

    /// Block the current thread until `wakeKey(key, ...)` picks it or `deadline`
    /// passes on the monotonic clock, running other threads meanwhile. A trap can also
    /// wake the main thread early, so callers re-check what they were waiting for.
    pub fn parkOnKey(self: *Scheduler, key: u64, deadline: ?u64) void {
        const me = self.current;
        me.setStatus(.blocked);
        me.waiting_key = key;
        const gop = self.wait_queues.getOrPut(self.main.rt.mem, key) catch @panic("green threads: out of memory for wait queue");
        if (!gop.found_existing) gop.value_ptr.* = .{};
        const q = gop.value_ptr;
        me.wait_prev = q.tail;
        me.wait_next = null;
        if (q.tail) |tail| tail.wait_next = me else q.head = me;
        q.tail = me;
        q.len += 1;
        if (deadline) |d| self.armDeadline(me, d);
        self.yieldToSched();
    }

    pub fn countWaiting(self: *const Scheduler, key: u64) usize {
        return if (self.wait_queues.getPtr(key)) |q| q.len else 0;
    }

    /// Make up to `count` longest-parked threads waiting on `key` runnable.
    pub fn wakeKey(self: *Scheduler, key: u64, count: usize) usize {
        var woken: usize = 0;
        while (woken < count) : (woken += 1) {
            const q = self.wait_queues.getPtr(key) orelse break;
            const head = q.head orelse break;
            self.unpark(head);
        }
        return woken;
    }

    /// Get ready for `parkRemote`: another Ractor wakes this one through its reactor.
    pub fn enableRemoteWake(self: *Scheduler) !void {
        try self.reactor.enableWakeup(self.main.rt.mem);
    }

    /// `parkOnKey` until another Ractor passes `key` to `postRemoteWake`. Never counted
    /// as a deadlock: the other Ractor may still run.
    pub fn parkRemote(self: *Scheduler, key: u64, deadline: ?u64) void {
        self.remote_waits += 1;
        defer self.remote_waits -= 1;
        self.parkOnKey(key, deadline);
    }

    /// From any OS thread: wake whatever is parked on `key` here.
    pub fn postRemoteWake(self: *Scheduler, key: u64) void {
        const rt = self.main.rt;
        self.remote_mutex.lockUncancelable(rt.io);
        self.remote_keys.append(rt.mem, key) catch @panic("green threads: out of memory waking a thread");
        self.remote_posted.store(true, .release);
        self.remote_mutex.unlock(rt.io);
        self.reactor.poke();
    }

    fn wakeRemote(self: *Scheduler) void {
        if (!self.remote_posted.load(.acquire)) return;
        const rt = self.main.rt;
        self.remote_mutex.lockUncancelable(rt.io);
        defer self.remote_mutex.unlock(rt.io);
        self.remote_posted.store(false, .monotonic);
        for (self.remote_keys.items) |key| _ = self.wakeKey(key, std.math.maxInt(usize));
        self.remote_keys.clearRetainingCapacity();
    }

    pub fn monotonicNs() u64 {
        var ts: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.MONOTONIC, &ts);
        return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
    }

    /// Park the current thread until `deadline` on the monotonic clock, or for good
    /// when null. `deadly` (`Mutex#sleep`) counts an untimed sleep toward deadlock; a
    /// plain `Kernel#sleep` stays `.sleeping` so a signal can still wake it.
    pub fn sleepUntil(self: *Scheduler, deadline: ?u64, deadly: bool) void {
        const me = self.current;
        me.setStatus(if (deadly) .blocked else .sleeping);
        if (deadline) |d| self.armDeadline(me, d);
        self.yieldToSched();
    }

    fn armDeadline(self: *Scheduler, t: *ThreadState, deadline: u64) void {
        std.debug.assert(t.wake_at == 0);
        // `wake_at == 0` means "not armed"; clamp a 0 deadline to 1ns (still past on any monotonic clock).
        t.wake_at = @max(deadline, 1);
        self.timers.push(self.main.rt.mem, t) catch @panic("green threads: out of memory for timer");
    }

    /// Get `t` up from whatever it waits on, so it takes the interrupt it was sent when
    /// it resumes. A thread reaping a child is left to finish that first, and one
    /// re-locking a Mutex in `ensure` takes the interrupt once it holds the lock.
    pub fn interruptThread(self: *Scheduler, t: *ThreadState) void {
        switch (t.status) {
            .blocked, .sleeping => if (!t.uninterruptible) self.unpark(t),
            .io_wait => if (t.interruptible) {
                self.reactor.cancel(t.rt.mem, t);
                self.clearDeadline(t);
                t.setStatus(.runnable);
            } else if (t.blocking_job) |job| {
                job.pool.?.interrupt(job);
            },
            .runnable, .running, .finished => {},
        }
    }

    /// `Thread#wakeup`: get `t` out of `sleep`
    pub fn wakeup(self: *Scheduler, t: *ThreadState) void {
        if ((t.status == .sleeping or t.status == .blocked) and !t.uninterruptible) self.unpark(t);
    }

    fn clearDeadline(self: *Scheduler, t: *ThreadState) void {
        self.timers.remove(t);
        t.wake_at = 0;
    }

    fn unlinkJoiner(t: *ThreadState) void {
        const target = t.waiting_on orelse return;
        if (t.join_prev) |p| p.join_next = t.join_next else target.join_head = t.join_next;
        if (t.join_next) |n| n.join_prev = t.join_prev;
        t.join_prev = null;
        t.join_next = null;
        t.waiting_on = null;
    }

    fn unlinkWaitKey(self: *Scheduler, t: *ThreadState) void {
        const key = t.waiting_key;
        if (key == 0) return;
        t.waiting_key = 0;
        const q = self.wait_queues.getPtr(key) orelse return;
        if (t.wait_prev) |p| p.wait_next = t.wait_next else q.head = t.wait_next;
        if (t.wait_next) |n| n.wait_prev = t.wait_prev else q.tail = t.wait_prev;
        t.wait_prev = null;
        t.wait_next = null;
        q.len -= 1;
        if (q.len == 0) _ = self.wait_queues.remove(key);
    }

    /// Make a `.blocked`, `.sleeping`, or `.io_wait` thread runnable, whatever it was waiting for.
    fn unpark(self: *Scheduler, t: *ThreadState) void {
        std.debug.assert(t.status == .blocked or t.status == .sleeping or t.status == .io_wait);
        self.clearDeadline(t);
        unlinkJoiner(t);
        self.unlinkWaitKey(t);
        t.setStatus(.runnable);
    }

    /// Wake the threads whose deadline is due. Returns the nearest deadline still to come.
    fn wakeExpired(self: *Scheduler) ?u64 {
        const first = self.timers.peek() orelse return null;
        if (first.wake_at > monotonicNs()) return first.wake_at;
        const now = monotonicNs();
        while (self.timers.peek()) |t| {
            if (t.wake_at > now) return t.wake_at;
            if (t.status == .runnable) {
                self.clearDeadline(t);
                continue;
            }
            if (t.status == .io_wait and t.interruptible) {
                self.reactor.cancel(t.rt.mem, t);
                t.timed_out = true;
            }
            self.unpark(t);
        }
        return null;
    }

    /// For tests: run the other threads until every one is parked, with a worker on each
    /// blocking job the pools have room for. Never returns if one spins, or settles too.
    pub fn settle(self: *Scheduler) !void {
        while (true) {
            // Before collecting finished jobs, so one that finishes in between isn't missed.
            const settled = self.blocking.settled() and self.dns_blocking.settled();
            _ = try self.reactor.poll(self.main.rt.mem, 0);
            self.blocking.wakeFinished();
            self.dns_blocking.wakeFinished();
            self.wakeRemote();
            if (self.run_head != null) {
                self.pass();
            } else if (settled) {
                return;
            } else {
                std.Thread.yield() catch {};
            }
        }
    }

    /// Yield the current thread, letting another runnable thread run before we resume.
    pub fn pass(self: *Scheduler) void {
        self.current.setStatus(.runnable);
        self.yieldToSched();
    }

    pub fn preempt(self: *Scheduler) void {
        self.preempted = true;
        self.pass();
    }

    /// Park the current thread until `fd` is ready for `wants`, running other threads
    /// meanwhile. Returns once the reactor has woken it; the caller retries its syscall.
    ///
    /// Anything the caller holds across this call can move: parking hands control to
    /// threads that allocate, and a collection relocates objects. Hold Ruby values in a
    /// scope and re-derive raw pointers and slices after this returns.
    pub fn parkOnFd(self: *Scheduler, fd: i32, wants: Wants, fifo: bool) !void {
        if (fifo and builtin.os.tag.isDarwin() and FifoWait.applies(fd)) {
            var job: FifoWait.SelectJob = .{ .fd = fd, .wants = wants };
            return self.runBlocking(&job.job);
        }
        const me = self.current;
        if (!try self.reactor.register(me.vm.rt.mem, fd, wants, me)) return;
        me.setStatus(.io_wait);
        self.yieldToSched();
    }

    pub fn wakeFd(self: *Scheduler, fd: i32) void {
        self.reactor.wakeFd(self.current.vm.rt.mem, fd);
    }

    /// Like `parkOnFd`, but returns `false` if `deadline` on the monotonic clock expires first.
    pub fn parkOnFdTimeout(self: *Scheduler, fd: i32, wants: Wants, fifo: bool, deadline: ?u64) !bool {
        if (deadline == null or (fifo and builtin.os.tag.isDarwin() and FifoWait.applies(fd))) {
            try self.parkOnFd(fd, wants, fifo);
            return true;
        }
        const me = self.current;
        me.timed_out = false;
        if (!try self.reactor.register(me.vm.rt.mem, fd, wants, me)) return true;
        self.armDeadline(me, deadline.?);
        me.setStatus(.io_wait);
        self.yieldToSched();
        self.clearDeadline(me);
        return !me.timed_out;
    }

    /// Park until any watch in `watches` is ready or `deadline` expires. Returns `false` on timeout.
    pub fn parkOnMany(self: *Scheduler, watches: []const Reactor.Watch, deadline: ?u64) !bool {
        const me = self.current;
        me.timed_out = false;
        if (!try self.reactor.registerMany(me.vm.rt.mem, watches, me)) return true;
        if (deadline) |d| self.armDeadline(me, d);
        me.setStatus(.io_wait);
        self.yieldToSched();
        self.clearDeadline(me);
        return !me.timed_out;
    }

    /// Darwin's kqueue never reports a named FIFO's EOF to a watch armed before its
    /// last writer closed, and `poll(2)` is as blind (CRuby selects on macOS for the
    /// same reason), so one waits in `select` on a worker thread instead. Pipes from
    /// `IO.pipe` are FIFOs to `fstat` too, but kqueue serves them, and they stay in
    /// the reactor, whose wake order the scheduler's fairness rests on. `std` has no
    /// `select` or `fd_set`; these are Darwin's.
    const FifoWait = if (builtin.os.tag.isDarwin()) struct {
        const setsize = 1024;
        const fd_set = extern struct { bits: [setsize / 32]u32 = @splat(0) };
        extern "c" fn select(nfds: c_int, r: ?*fd_set, w: ?*fd_set, e: ?*fd_set, timeout: ?*std.c.timeval) c_int;

        fn applies(fd: i32) bool {
            return fd >= 0 and fd < setsize;
        }

        const SelectJob = struct {
            job: blocking_mod.Job = .{ .run = run },
            fd: i32,
            wants: Wants,

            fn run(j: *blocking_mod.Job) void {
                const self: *SelectJob = @fieldParentPtr("job", j);
                var set: fd_set = .{};
                set.bits[@intCast(@divTrunc(self.fd, 32))] |= @as(u32, 1) << @intCast(@mod(self.fd, 32));
                // `EINTR` ends the wait: the caller checks interrupts and retries its
                // syscall, which parks again if the fd still isn't ready.
                _ = select(
                    self.fd + 1,
                    if (self.wants == .read) &set else null,
                    if (self.wants == .write) &set else null,
                    null,
                    null,
                );
            }
        };
    } else struct {};

    /// Run `job` on a worker OS thread and park until it's done, so a syscall that
    /// blocks without an fd to wait on doesn't stop every other thread. With no other
    /// thread to run meanwhile, it just runs here. An interrupt sent meanwhile gets the
    /// syscall back with `EINTR`; the caller checks interrupts and retries.
    ///
    /// Like `parkOnFd`, this lets other threads run, so re-derive raw pointers after.
    pub fn runBlocking(self: *Scheduler, job: *Job) void {
        _ = self.runBlockingOn(&self.blocking, job);
    }

    /// Returns false if an interrupt detached `job` (see `Job.destroy`): it is the
    /// worker's now.
    pub fn runBlockingDns(self: *Scheduler, job: *Job) bool {
        return self.runBlockingOn(&self.dns_blocking, job);
    }

    fn runBlockingOn(self: *Scheduler, pool: *Blocking, job: *Job) bool {
        // A job that can be detached always goes to a worker, so a lone main thread can
        // still be interrupted out of it.
        if (self.len < 2 and job.destroy == null) return runInline(job);
        const me = self.current;
        self.reactor.enableWakeup(me.rt.mem) catch return runInline(job);
        job.waiter = me;
        job.pool = pool;
        pool.submit(job, &self.reactor) catch return runInline(job);
        me.blocking_job = job;
        me.setStatus(.io_wait);
        self.yieldToSched();
        // `Blocking.interrupt` clears it when it detaches the job.
        const done = me.blocking_job != null;
        me.blocking_job = null;
        return done;
    }

    fn runInline(job: *Job) bool {
        job.run(job);
        return true;
    }

    pub fn yieldForInterrupt(self: *Scheduler) void {
        switch (self.main.status) {
            .runnable, .blocked, .sleeping => {},
            .io_wait => if (!self.main.interruptible and self.main.blocking_job == null) return,
            .running, .finished => return,
        }
        self.pass();
    }

    fn serviceInterrupt(self: *Scheduler) void {
        const main = self.main;
        if (!main.rt.trapPending()) return;
        switch (main.status) {
            .io_wait => if (main.interruptible) {
                self.reactor.cancel(main.rt.mem, main);
                self.clearDeadline(main);
                main.setStatus(.runnable);
            } else if (main.blocking_job) |job| {
                job.pool.?.interrupt(job);
            },
            .blocked, .sleeping => if (!main.uninterruptible) self.unpark(main),
            else => {},
        }
    }

    /// Nothing can ever run again, so the main thread gets back up to raise `fatal`
    /// from whatever it was waiting in.
    fn wakeForDeadlock(self: *Scheduler) void {
        const main = self.main;
        switch (main.status) {
            .blocked, .sleeping => self.unpark(main),
            else => @panic("green threads: deadlock — no runnable thread"),
        }
        main.rt.deliverDeadlock();
    }

    /// Park until child `pid` exits, so reaping it does not block every other thread
    /// in `waitpid`.
    pub fn parkOnExit(self: *Scheduler, pid: std.c.pid_t) !void {
        const me = self.current;
        if (!try self.reactor.registerExit(me.vm.rt.mem, pid, me)) return;
        me.setStatus(.io_wait);
        self.yieldToSched();
    }

    /// What `report_on_exception` and `abort_on_exception` ask for when a thread ends with an error.
    fn reportEscaped(rt: *Runtime, ts: *ThreadState) void {
        const escaped = ts.rthread.cast(RThread).escaped orelse return;
        if (escaped != error.RubyException) return;
        const exc = ts.rthread.cast(RThread).exception;
        if (rt.unwrapFatal(exc) != exc) return;
        const id = rt.intern("handle_unhandled_exception") catch return;
        _ = rt.dispatch(id, ts.rthread, &.{exc}) catch {};
    }

    /// The entry a spawned thread's coroutine starts at: run its block, record the
    /// outcome, wake any joiners, and hand control back to the scheduler for good.
    fn threadEntry(_: *coroutine.Context, self_ctx: *coroutine.Context) callconv(.c) noreturn {
        const fiber: *FiberState = @fieldParentPtr("context", self_ctx);
        const rt = fiber.rt;
        const sched = &rt.scheduler;
        // `schedLoop` makes a thread current before switching to it.
        const ts = sched.current;
        // `ts.rthread` is a root, so it is current after whatever the body allocated.
        if (runBody(rt, ts)) |r| {
            rt.heap.writeRef(ts.rthread, &ts.rthread.cast(RThread).result, r);
        } else |e| if (e == error.RubyException and rt.ec().errinfo.classOf() == rt.cThreadKill) {
            // Killed: ended, like a body that returned nil.
        } else {
            ts.rthread.cast(RThread).escaped = e;
            if (e == error.RubyException) {
                rt.heap.writeRef(ts.rthread, &ts.rthread.cast(RThread).exception, rt.ec().errinfo);
                // A fatal error stops the whole program, not just this thread.
                if (rt.unwrapFatal(rt.ec().errinfo) != rt.ec().errinfo) rt.deliverFatal(rt.ec().errinfo);
            }
        }
        // A thread that ends holding Mutexes lets them go, so their waiters can run.
        const was_uninterruptible = ts.uninterruptible;
        ts.uninterruptible = true;
        ts.pending_interrupts = Value.absent;
        if (ts.rthread.cast(RThread).fields != Value.qundef) {
            if (rt.intern("@mutexes")) |mv_id| {
                const held = ts.rthread.readIvar(rt, mv_id) catch Value.qnil;
                if (!held.isNil()) {
                    if (rt.intern("release_mutexes")) |id| {
                        _ = rt.dispatch(id, ts.rthread, &.{}) catch {};
                    } else |_| {}
                }
            } else |_| {}
        }
        if (ts != sched.main) reportEscaped(rt, ts);
        if (rt.intern("__finish")) |id| {
            _ = rt.dispatch(id, ts.rthread, &.{}) catch |e| {
                // Its joining threads get to see that a scheduler couldn't be told.
                ts.rthread.cast(RThread).escaped = e;
                if (e == error.RubyException) {
                    rt.heap.writeRef(ts.rthread, &ts.rthread.cast(RThread).exception, rt.ec().errinfo);
                }
                if (ts != sched.main) reportEscaped(rt, ts);
            };
        } else |_| {}
        ts.uninterruptible = was_uninterruptible;
        // A non-main thread that called `Process.fork` became the child's main thread.
        // Its block returning ends the child process rather than reaping `sched.main`.
        if (ts == sched.main) {
            const thread = ts.rthread.cast(RThread);
            const raised = thread.escaped != null;
            if (raised) rt.ec().errinfo = thread.exception;
            @import("exit.zig").endChild(rt, if (raised) .raised else .returned);
        }
        ts.rthread.cast(RThread).done = true;
        ts.setStatus(.finished);
        sched.wake(ts);
        // `schedLoop` frees this thread, stacks and all, once it is off them.
        coroutine.transfer(&ts.fiber.context, &sched.sched_context);
        unreachable; // never resumed: `.finished` threads are not picked
    }

    /// A thread killed or sent an exception before it first ran never starts its body.
    fn runBody(rt: *Runtime, ts: *ThreadState) Error!Value {
        try rt.checkThreadInterrupt(false);
        if (rt.trace_events == 0) return runScheduled(rt, ts);

        const scope = rt.newScope();
        defer scope.release();
        try rt.vm.traceThread(.thread_begin);
        const result = runScheduled(rt, ts) catch |err| {
            try rt.vm.traceThread(.thread_end);
            return err;
        };
        const held = scope.holdRef(result);
        try rt.vm.traceThread(.thread_end);
        return held.get();
    }

    /// The body, and then the fibers its scheduler still has.
    fn runScheduled(rt: *Runtime, ts: *ThreadState) Error!Value {
        const result = callBody(rt, ts);
        if (!ts.fiber_scheduled) return result;

        // The other fibers finish first. An error here replaces the thread's own.
        const scope = rt.newScope();
        defer scope.release();
        const held = scope.holdRef(result catch Value.qnil);
        const errinfo = scope.holdRef(rt.ec().errinfo);
        _ = try rt.callRuby(rt.cFiber, "set_scheduler", &.{Value.qnil});
        rt.ec().errinfo = errinfo.get();
        _ = try result;
        return held.get();
    }

    fn callBody(rt: *Runtime, ts: *ThreadState) Error!Value {
        const call = try rt.intern("call");
        if (ts.args.isNil()) return rt.dispatch(call, ts.body, &.{});
        if (ts.kwargs.cast(RHash).size() == 0) return rt.dispatchArray(call, ts.body, ts.args, .qnil);
        const send_kw = try rt.intern("__send_kw");
        const zruby = rt.lookupConstant("ZRuby").?;
        return rt.dispatch(send_kw, zruby, &.{ ts.body, rt.id2sym(call), ts.args, ts.kwargs });
    }

    fn reap(self: *Scheduler, t: *ThreadState) void {
        std.debug.assert(!t.in_run_queue);
        self.clearDeadline(t);
        @atomicStore(?*ThreadState, if (t.prev) |p| &p.next else &self.head, t.next, .release);
        if (t.next) |n| n.prev = t.prev else self.tail = t.prev;
        self.len -= 1;
        self.armTimeslices();
        self.current = self.main;
        t.vm.ec = self.main.ec();
        t.rthread.cast(RThread).state = null;

        if (t.dead_fiber) |d| self.pool.release(d);
        self.pool.release(t.root_fiber);
        if (self.thread_pool_len < 16) {
            t.next = self.thread_pool;
            self.thread_pool = t;
            self.thread_pool_len += 1;
        } else {
            t.rt.mem.destroy(t);
        }
    }

    /// Move any thread blocked on `target` back to runnable.
    fn wake(self: *Scheduler, target: *ThreadState) void {
        while (target.join_head) |t| {
            self.unpark(t);
        }
    }

    /// Hand control to the scheduler coroutine (starting it on first use). The caller has
    /// already set its own `status`; control returns here once it is resumed again.
    fn yieldToSched(self: *Scheduler) void {
        if (self.sched_stack == null) {
            self.sched_stack = coroutine.MappedStack.map(coroutine.default_stack_bytes) catch
                @panic("green threads: could not map scheduler stack");
            coroutine.initialize(&self.sched_context, schedLoop, self.sched_stack.?.usable);
        }
        coroutine.transfer(&self.current.fiber.context, &self.sched_context);
    }

    fn schedLoop(_: *coroutine.Context, self_ctx: *coroutine.Context) callconv(.c) noreturn {
        const self: *Scheduler = @fieldParentPtr("sched_context", self_ctx);
        var poll_tick: u8 = 0;
        while (true) {
            // Drain runnable threads before hitting the reactor on every switch; still
            // poll periodically so a CPU-bound loop doesn't starve parked I/O waiters.
            poll_tick +%= 1;
            const preempted = self.preempted;
            self.preempted = false;
            if (self.reactor.parked > 0 and (self.run_head == null or preempted or (poll_tick & 63) == 0)) {
                _ = self.reactor.poll(self.main.rt.mem, 0) catch
                    @panic("green threads: reactor poll failed");
            }
            self.blocking.wakeFinished();
            self.dns_blocking.wakeFinished();
            self.wakeRemote();
            self.serviceInterrupt();
            // `nearest` and `next` always come from the same pass over the threads: a
            // second `wakeExpired` here could wake a sleeper after `pickRunnable` had
            // looked, and the deadlock test below would then fire with a thread runnable.
            var nearest = self.wakeExpired();
            var next = self.pickRunnable();
            while (next == null) {
                // Nothing to run right now. Threads parked on fds can be woken by the
                // outside world, and sleepers by the clock, so wait in the reactor until
                // one is ready or the nearest sleeper is due. With neither, nothing ever
                // will be: every thread is waiting on another. Unless one is in
                // `Kernel#sleep`: CRuby never counts a sleeper as deadlocked, since a
                // signal may still come (`trap(:TERM) { exit }; sleep`), so
                // `Thread.new { sleep }.join` waits forever there as well.
                if (self.reactor.parked == 0 and self.blocking.pending == 0 and self.dns_blocking.pending == 0 and self.remote_waits == 0 and nearest == null and !self.anySleeping()) {
                    self.wakeForDeadlock();
                    next = self.pickRunnable() orelse self.main;
                    break;
                }
                var timeout: ?u64 = if (nearest) |d| d -| monotonicNs() else null;
                // An interrupted job may have missed its signal; send it again soon.
                if (self.blocking.kickInterrupted() or self.dns_blocking.kickInterrupted()) {
                    timeout = @min(timeout orelse Blocking.kick_interval_ns, Blocking.kick_interval_ns);
                }
                const rt = self.main.rt;
                rt.shared.barrier.park(rt, .scheduler);
                _ = self.reactor.poll(rt.mem, timeout) catch
                    @panic("green threads: reactor poll failed");
                rt.shared.barrier.unpark(rt);
                self.blocking.wakeFinished();
                self.dns_blocking.wakeFinished();
                self.wakeRemote();
                self.serviceInterrupt();
                nearest = self.wakeExpired();
                next = self.pickRunnable();
            }
            const t = next.?;
            self.current = t;
            t.setStatus(.running);
            t.vm.ec = t.ec();
            t.rt.current_thread = t.rthread;
            // Runs `t` until it yields back here (pass/join/finish).
            coroutine.transfer(&self.sched_context, &t.fiber.context);
            if (t.status == .finished) self.reap(t);
        }
    }

    fn anySleeping(self: *const Scheduler) bool {
        return self.sleeping_count > 0;
    }

    fn pickRunnable(self: *Scheduler) ?*ThreadState {
        while (self.run_head) |t| {
            self.run_head = t.run_next;
            if (self.run_head == null) self.run_tail = null;
            t.run_next = null;
            t.in_run_queue = false;
            if (t.status == .runnable) return t;
        }
        return null;
    }

    pub fn deinit(self: *Scheduler, mem: std.mem.Allocator) void {
        self.blocking.deinit();
        self.dns_blocking.deinit();
        if (self.timeslicer) |*ts| {
            ts.stop.store(true, .release);
            if (ts.thread) |t| t.join();
            self.timeslicer = null;
        }
        var it = self.iterator();
        while (it.next()) |t| {
            t.deinit(mem);
        }
        self.head = null;
        self.tail = null;
        self.run_head = null;
        self.run_tail = null;
        self.timers.deinit(mem);
        self.wait_queues.deinit(mem);
        self.remote_keys.deinit(mem);
        if (self.sched_stack) |ss| ss.unmap();
        while (self.thread_pool) |t| {
            self.thread_pool = t.next;
            mem.destroy(t);
        }
        self.thread_pool_len = 0;
        self.pool.deinit();
        self.reactor.deinit(mem);
    }

    pub fn afterForkChild(self: *Scheduler) void {
        if (self.timeslicer) |_| {
            self.timeslicer = null;
        }
        self.terminating = false;
        const current = self.current;
        self.run_head = null;
        self.run_tail = null;
        self.timers.clearRetainingCapacity();
        self.wait_queues.clearRetainingCapacity();

        var it_rel = self.iterator();
        while (it_rel.next()) |t| {
            if (t == current) continue;
            _ = current.rt.callRuby(t.rthread, "release_mutexes", &.{}) catch {};
        }

        var it = self.iterator();
        while (it.next()) |t| {
            if (t == current) continue;
            t.rthread.cast(RThread).done = true;
            t.rthread.cast(RThread).state = null;
            t.deinit(t.rt.mem);
        }
        self.head = current;
        self.tail = current;
        current.prev = null;
        current.next = null;
        current.run_next = null;
        current.in_run_queue = false;
        current.timer_idx = null;
        current.wake_at = 0;
        self.main = current;
        self.run_head = null;
        self.run_tail = null;
        self.len = 1;
        self.sleeping_count = 0;
        self.preempted = false;
        self.remote_waits = 0;
        self.remote_keys.clearRetainingCapacity();
        self.remote_posted.store(false, .monotonic);
        self.remote_mutex = .init;
        self.timers.clearRetainingCapacity();
        self.wait_queues.clearRetainingCapacity();

        current.waiting_on = null;
        current.join_prev = null;
        current.join_next = null;
        current.join_head = null;
        current.waiting_key = 0;
        current.wait_prev = null;
        current.wait_next = null;
        current.waiting_fd = -1;
        current.waiting_pid = 0;
        current.blocking_job = null;
        current.interruptible = false;
        current.uninterruptible = false;

        const rt = current.rt;
        rt.main_thread = current.rthread;
        rt.current_thread = current.rthread;

        if (self.sched_stack) |stack| {
            coroutine.initialize(&self.sched_context, schedLoop, stack.usable);
        }

        self.reactor.afterForkChild(rt.mem);
        self.blocking.afterForkChild();
        self.dns_blocking.afterForkChild();
    }
};
