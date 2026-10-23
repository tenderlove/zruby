const std = @import("std");
const coroutine = @import("coroutine.zig");
const interp = @import("backends/vm/interpreter.zig");
const VM = interp.VM;
const ExecutionContext = interp.ExecutionContext;
const ThreadState = @import("thread.zig").ThreadState;
const RThread = @import("thread.zig").RThread;
const reactor_mod = @import("reactor.zig");
const Reactor = reactor_mod.Reactor;
pub const Wants = reactor_mod.Wants;
const Value = @import("value.zig").Value;
const runtime = @import("runtime.zig");
const Error = runtime.Error;
const Runtime = runtime.Runtime;

/// Cooperative on a single OS thread: threads run until they finish or yield
pub const Scheduler = struct {
    initialized: bool = false,
    head: ?*ThreadState = null,
    tail: ?*ThreadState = null,
    len: usize = 0,
    main: *ThreadState = undefined,
    current: *ThreadState = undefined,
    cursor: ?*ThreadState = null,

    /// The scheduler coroutine: a Zig-only loop on its own stack that every thread yields
    /// to. Created lazily on the first yield (many programs never spawn a thread).
    sched_context: coroutine.Context = .{},
    sched_stack: ?coroutine.MappedStack = null,

    reactor: Reactor = .{},

    next_serial: u32 = 0,
    next_wait_key: u64 = 1,
    next_wait_seq: u64 = 0,

    /// Register the main thread as thread 0. Called at VM init, before bootstrap, so the
    /// main EC is a root from the first allocation. Its `Thread` object is wired later.
    pub fn setMain(self: *Scheduler, main: *ThreadState) void {
        self.main = main;
        self.current = main;
        self.cursor = main;
        main.status = .running;
        self.initialized = true;
    }

    pub fn makeThread(self: *Scheduler, mem: std.mem.Allocator, rt: *Runtime, vm: *VM, rthread: Value) !*ThreadState {
        const value_stack = try mem.alloc(Value, VM.stack_size);
        errdefer mem.free(value_stack);
        @memset(std.mem.sliceAsBytes(value_stack), Value.undef_fill_byte);

        const ec = try mem.create(ExecutionContext);
        errdefer mem.destroy(ec);
        ec.* = .{ .stack = value_stack };
        @memset(std.mem.sliceAsBytes(&ec.regs), Value.undef_fill_byte);

        const cstack = try coroutine.MappedStack.map(coroutine.default_stack_bytes);
        errdefer cstack.unmap();

        const ts = try mem.create(ThreadState);
        errdefer mem.destroy(ts);
        ts.* = .{
            .rt = rt,
            .vm = vm,
            .ec = ec,
            .value_stack = value_stack,
            .cstack = cstack,
            .rthread = rthread,
            .body = Value.absent,
        };
        coroutine.initialize(&ts.context, threadEntry, cstack.usable);
        ts.serial = self.next_serial;
        self.next_serial += 1;
        self.link(ts);
        return ts;
    }

    fn link(self: *Scheduler, ts: *ThreadState) void {
        ts.next = null;
        const at = if (self.tail) |t| &t.next else &self.head;
        @atomicStore(?*ThreadState, at, ts, .release);
        self.tail = ts;
        self.len += 1;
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
        const ts = try self.makeThread(mem, rt, vm, rthread);
        ts.body = body;
        return ts;
    }

    /// Block the current thread until `target` finishes, running other threads meanwhile,
    /// then return `target`'s result (re-raising if it died of an exception).
    /// Block the current thread until `target` finishes, running other threads meanwhile.
    /// `target` is freed by the time this returns; its outcome is on its `Thread`.
    pub fn waitFor(self: *Scheduler, target: *ThreadState) void {
        const me = self.current;
        me.status = .blocked;
        me.waiting_on = target;
        self.yieldToSched();
    }

    pub fn newWaitKey(self: *Scheduler) u64 {
        const k = self.next_wait_key;
        self.next_wait_key += 1;
        return k;
    }

    /// Block the current thread until `wakeOne(key)` picks it, running other threads
    /// meanwhile. A trap can also wake the main thread early, so callers re-check what
    /// they were waiting for.
    pub fn parkOnKey(self: *Scheduler, key: u64) void {
        const me = self.current;
        me.status = .blocked;
        me.waiting_key = key;
        me.wait_seq = self.next_wait_seq;
        self.next_wait_seq += 1;
        self.yieldToSched();
    }

    /// Make the longest-parked thread waiting on `key` runnable. false when none was.
    pub fn wakeOne(self: *Scheduler, key: u64) bool {
        var pick: ?*ThreadState = null;
        var it = self.iterator();
        while (it.next()) |t| {
            if (t.status != .blocked or t.waiting_key != key) continue;
            if (pick == null or t.wait_seq < pick.?.wait_seq) pick = t;
        }
        const t = pick orelse return false;
        t.status = .runnable;
        t.waiting_key = 0;
        return true;
    }

    /// Yield the current thread, letting another runnable thread run before we resume.
    pub fn pass(self: *Scheduler) void {
        self.current.status = .runnable;
        self.yieldToSched();
    }

    /// Park the current thread until `fd` is ready for `wants`, running other threads
    /// meanwhile. Returns once the reactor has woken it; the caller retries its syscall.
    ///
    /// Anything the caller holds across this call can move: parking hands control to
    /// threads that allocate, and a collection relocates objects. Hold Ruby values in a
    /// scope and re-derive raw pointers and slices after this returns.
    pub fn parkOnFd(self: *Scheduler, fd: i32, wants: Wants) !void {
        const me = self.current;
        if (!try self.reactor.register(me.vm.rt.mem, fd, wants, me)) return;
        me.status = .io_wait;
        self.yieldToSched();
    }

    pub fn yieldForInterrupt(self: *Scheduler) void {
        switch (self.main.status) {
            .runnable, .blocked => {},
            .io_wait => if (!self.main.interruptible) return,
            .running, .finished => return,
        }
        self.pass();
    }

    fn serviceInterrupt(self: *Scheduler) void {
        const main = self.main;
        if (!main.rt.trapPending()) return;
        switch (main.status) {
            .io_wait => if (main.interruptible) {
                self.reactor.cancel(main);
                main.status = .runnable;
            },
            .blocked => {
                main.status = .runnable;
                main.waiting_on = null;
                main.waiting_key = 0;
            },
            else => {},
        }
    }

    /// Park until child `pid` exits, so reaping it does not block every other thread
    /// in `waitpid`.
    pub fn parkOnExit(self: *Scheduler, pid: std.c.pid_t) !void {
        const me = self.current;
        if (!try self.reactor.registerExit(me.vm.rt.mem, pid, me)) return;
        me.status = .io_wait;
        self.yieldToSched();
    }

    /// The entry a spawned thread's coroutine starts at: run its block, record the
    /// outcome, wake any joiners, and hand control back to the scheduler for good.
    fn threadEntry(_: *coroutine.Context, self_ctx: *coroutine.Context) callconv(.c) noreturn {
        const ts: *ThreadState = @fieldParentPtr("context", self_ctx);
        const rt = ts.vm.rt;
        const sched = &rt.scheduler;
        // `ts.rthread` is a root, so it is current after whatever the body allocated.
        if (rt.callRuby(ts.body, "call", &.{})) |r| {
            rt.heap.writeRef(ts.rthread, &ts.rthread.cast(RThread).result, r);
        } else |e| {
            ts.rthread.cast(RThread).escaped = e;
            if (e == error.RubyException) {
                rt.heap.writeRef(ts.rthread, &ts.rthread.cast(RThread).exception, rt.errinfo);
                // A fatal error stops the whole program, not just this thread.
                if (rt.unwrapFatal(rt.errinfo) != rt.errinfo) rt.deliverFatal(rt.errinfo);
            }
        }
        // A thread that ends holding Mutexes lets them go, so their waiters can run.
        _ = rt.callRuby(ts.rthread, "release_mutexes", &.{}) catch {};
        ts.rthread.cast(RThread).done = true;
        ts.status = .finished;
        sched.wake(ts);
        // `schedLoop` frees this thread, stacks and all, once it is off them.
        coroutine.transfer(&ts.context, &sched.sched_context);
        unreachable; // never resumed: `.finished` threads are not picked
    }

    fn reap(self: *Scheduler, t: *ThreadState) void {
        var prev: ?*ThreadState = null;
        var it = self.iterator();
        while (it.next()) |n| {
            if (n == t) break;
            prev = n;
        }
        @atomicStore(?*ThreadState, if (prev) |p| &p.next else &self.head, t.next, .release);
        if (self.tail == t) self.tail = prev;
        if (self.cursor == t) self.cursor = prev;
        self.len -= 1;
        self.current = self.main;
        t.vm.ec = self.main.ec;
        t.rthread.cast(RThread).state = null;

        const mem = t.rt.mem;
        if (t.value_stack) |vs| mem.free(vs);
        if (t.cstack) |cs| cs.unmap();
        t.ec.deinit(mem);
        mem.destroy(t.ec);
        mem.destroy(t);
    }

    /// Move any thread blocked on `target` back to runnable.
    fn wake(self: *Scheduler, target: *ThreadState) void {
        var it = self.iterator();
        while (it.next()) |t| {
            if (t.status == .blocked and t.waiting_on == target) {
                t.status = .runnable;
                t.waiting_on = null;
            }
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
        coroutine.transfer(&self.current.context, &self.sched_context);
    }

    fn schedLoop(_: *coroutine.Context, self_ctx: *coroutine.Context) callconv(.c) noreturn {
        const self: *Scheduler = @fieldParentPtr("sched_context", self_ctx);
        while (true) {
            self.serviceInterrupt();
            var next = self.pickRunnable();
            while (next == null) {
                // Nothing to run right now. If threads are parked on fds, the outside
                // world can still wake them, so sleep in the reactor until one is ready.
                // If none are, nothing ever will be: every thread is waiting on another.
                if (self.reactor.parked == 0)
                    @panic("green threads: deadlock — no runnable thread");
                _ = self.reactor.poll(true) catch
                    @panic("green threads: reactor poll failed");
                self.serviceInterrupt();
                next = self.pickRunnable();
            }
            const t = next.?;
            self.current = t;
            t.status = .running;
            t.vm.ec = t.ec;
            t.rt.current_thread = t.rthread;
            // Runs `t` until it yields back here (pass/join/finish).
            coroutine.transfer(&self.sched_context, &t.context);
            if (t.status == .finished) self.reap(t);
        }
    }

    fn pickRunnable(self: *Scheduler) ?*ThreadState {
        var i: usize = 0;
        while (i < self.len) : (i += 1) {
            const t = if (self.cursor) |c| c.next orelse self.head.? else self.head.?;
            self.cursor = t;
            if (t.status == .runnable) return t;
        }
        return null;
    }

    pub fn deinit(self: *Scheduler, mem: std.mem.Allocator) void {
        var it = self.iterator();
        while (it.next()) |t| {
            if (t.value_stack) |vs| mem.free(vs);
            if (t.cstack) |cs| cs.unmap();
            t.ec.deinit(mem);
            mem.destroy(t.ec);
            mem.destroy(t);
        }
        self.head = null;
        self.tail = null;
        if (self.sched_stack) |ss| ss.unmap();
        self.reactor.deinit(mem);
    }
};
