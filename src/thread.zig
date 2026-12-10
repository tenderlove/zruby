const std = @import("std");
const errno = @import("errno.zig");
const builtin = @import("builtin");
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const interp = @import("backends/vm/interpreter.zig");
const VM = interp.VM;
const ExecutionContext = interp.ExecutionContext;
const coroutine = @import("coroutine.zig");
const Value = @import("value.zig").Value;
const Heap = @import("heap.zig").Heap;
const RString = @import("string.zig").RString;
const RNumeric = @import("numeric.zig").RNumeric;
const handle = @import("handle.zig");
const Wants = @import("reactor.zig").Wants;
const Job = @import("blocking.zig").Job;
const Scheduler = @import("scheduler.zig").Scheduler;
const FiberState = @import("fiber.zig").FiberState;

pub const RThread = struct {
    header: ObjectHeader,
    fields: Value,
    state: ?*ThreadState = null,
    done: bool = false,
    result: Value = Value.qnil,
    exception: Value = Value.qnil,
    escaped: ?Error = null,
    root_fiber: Value = Value.qnil,

    pub fn threadCurrent(rt: *Runtime, _: Value) Error!Value {
        return rt.current_thread;
    }

    pub fn threadMain(rt: *Runtime, _: Value) Error!Value {
        return rt.main_thread;
    }

    const Self = @This();

    pub fn init(rt: *Runtime, class: Value) !Value {
        if (class == Value.absent) {
            // We're booting the main thread, we don't have classes yet
            const words = try rt.heap.allocCell(@sizeOf(Self));
            const thread: *Self = @ptrCast(words.ptr);
            thread.* = .{
                .header = .{
                    .bits = .embedded(.thread, class),
                    .class = class,
                },
                .fields = Value.qundef,
            };
            return Value.fromHeapPtr(thread);
        } else {
            const scope = rt.newScope();
            defer scope.release();
            const cls = scope.holdRef(class);

            const words = try rt.heap.allocCell(@sizeOf(Self));
            const thread: *Self = @ptrCast(words.ptr);
            thread.* = .{
                .header = .{
                    .bits = .embedded(.thread, cls.get()),
                    .class = cls.get(),
                },
                .fields = Value.qundef,
            };
            return Value.fromHeapPtr(thread);
        }
    }

    fn threadAlloc(rt: *Runtime, class: Value) Error!Value {
        return Self.init(rt, class);
    }

    pub fn initialize(rt: *Runtime) !void {
        try rt.defineSingletonFrozenMethod(rt.cThread, "current", threadCurrent);
        try rt.defineSingletonFrozenMethod(rt.cThread, "main", threadMain);
        try rt.defineAllocFunc(rt.cThread, threadAlloc);
    }

    pub fn newScope(self: *RThread) handle.Scope {
        return self.state.?.ec().scope();
    }

    fn castThread(rt: *Runtime, v: Value) Error!*Self {
        if (v.header().bits.layout != .thread) {
            return rt.raisef(rt.eTypeError, "not a Thread: {s}", .{rt.nameOfClassOf(v)});
        }
        return v.cast(Self);
    }

    /// `Thread.new`'s Primitive (`args = { thread, body }`): create the native thread
    /// state for the freshly allocated `Thread` running `body` (the block, as a `Proc`).
    /// Enqueues it runnable; it runs when the current thread next yields (`join`/`pass`).
    pub fn spawnPrimitive(rt: *Runtime, recv: Value, body: Value) Error!Value {
        const th = try castThread(rt, recv);
        const ts = rt.scheduler.spawn(rt.mem, rt, rt.vm, recv, body) catch return error.OutOfMemory;
        th.state = ts;
        // A new thread starts with its parent's `handle_interrupt` masks. The stack is
        // a fresh array (each thread pushes and pops its own); the masks are shared.
        const parent = rt.scheduler.current.interrupt_masks;
        if (parent.isHeapObject() and parent.cast(RArray).len() > 0) {
            const n = parent.cast(RArray).len();
            const copy = try RArray.init(rt, n, rt.cArray);
            // `init` may have moved the parent's stack; re-read it.
            const src = rt.scheduler.current.interrupt_masks.cast(RArray);
            for (0..n) |i| copy.cast(RArray).pushPresized(rt.heap, try src.get(@intCast(i)));
            ts.interrupt_masks = copy;
        }
        return Value.qnil;
    }

    /// `Primitive.rb_thread_mask_push(flat)`: enter a `Thread.handle_interrupt` block.
    /// `flat` is `[Class, :action, ...]`, validated by the Ruby side. A mask that makes
    /// a deferred exception `:immediate` delivers it here.
    pub fn maskPushPrimitive(rt: *Runtime, flat: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const flat_h = scope.holdRef(flat);
        const me = rt.scheduler.current;
        if (!me.interrupt_masks.isHeapObject()) me.interrupt_masks = try RArray.init(rt, 4, rt.cArray);
        try me.interrupt_masks.cast(RArray).push(rt, flat_h.get());
        // Raising here is before the Ruby side's `begin`, so its `ensure` won't pop.
        errdefer _ = me.interrupt_masks.cast(RArray).pop();
        try rt.checkThreadInterrupt(false);
        return Value.qnil;
    }

    /// `Primitive.rb_thread_mask_pop`: leave the block, and take whatever the mask held back.
    pub fn maskPopPrimitive(rt: *Runtime) Error!Value {
        const me = rt.scheduler.current;
        if (me.interrupt_masks.isHeapObject() and me.interrupt_masks.cast(RArray).len() > 0) {
            _ = me.interrupt_masks.cast(RArray).pop();
        }
        try rt.checkThreadInterrupt(false);
        return Value.qnil;
    }

    /// `Primitive.rb_thread_pending_interrupt(thread, err)`: is a kill, or an exception
    /// (of `err` when given) waiting for `thread` to take it?
    pub fn pendingInterruptPrimitive(rt: *Runtime, recv: Value, err: Value) Error!Value {
        const th = try castThread(rt, recv);
        const ts = th.state orelse return Value.qfalse;
        if (!ts.pending_interrupts.isHeapObject()) return Value.qfalse;
        const queue = ts.pending_interrupts.cast(RArray).slice();
        if (err.isNil()) return Value.fromBool(queue.len > 0);
        for (queue) |x| if (rt.isKindOf(x, err)) return Value.qtrue;
        return Value.qfalse;
    }

    /// `Thread#join`'s Primitive (`args = { thread, ns }`): block until the thread
    /// finishes, then return its value (or re-raise the exception it died of). With
    /// `ns`, give up after that many nanoseconds and return nil instead.
    pub fn joinPrimitive(rt: *Runtime, recv: Value, ns: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const th = scope.hold(Self, Value.fromHeapPtr(try castThread(rt, recv)));
        if (th.ptr().state == null and !th.ptr().done) return rt.raiseWith(rt.eRuntimeError, "uninitialized thread");
        // Past what a Fixnum holds is centuries; that's waiting for good.
        const deadline: ?u64 = if (ns.isFixnum()) Scheduler.monotonicNs() +| @as(u64, @intCast(ns.toInt())) else null;
        // Waiting lets other threads allocate, so `th` is re-read every pass.
        // A trap wakes the main thread early; it runs the handler and waits again.
        while (th.ptr().state) |ts| {
            if (deadline) |d| if (Scheduler.monotonicNs() >= d) return Value.qnil;
            // Before as well as after: an interrupt that came while this thread was
            // running has nobody to unpark it once it waits. Only the thread's own
            // interrupts, which never yield: `ts` must still be live, and nothing may
            // run between a caller's condition check and its park.
            try rt.checkThreadInterrupt(true);
            rt.scheduler.waitFor(ts, deadline);
            try rt.checkInterruptsBlocking();
        }

        const t = th.ptr();
        if (t.escaped) |e| {
            if (e == error.RubyException) rt.ec().errinfo = t.exception;
            return e;
        }
        return t.result;
    }

    /// `Primitive.rb_thread_status(thread)`: `:run` or `:sleep` while it lives, then
    /// false once it ended, or nil when an exception ended it.
    pub fn statusPrimitive(rt: *Runtime, recv: Value) Error!Value {
        const th = try castThread(rt, recv);
        if (th.done) return if (th.escaped == null) Value.qfalse else Value.qnil;
        const ts = th.state orelse return Value.qfalse;
        return Value.fromSymbolId(try rt.intern(switch (ts.status) {
            .runnable, .running => "run",
            .blocked, .io_wait, .sleeping => "sleep",
            .finished => unreachable,
        }));
    }

    /// `Primitive.rb_thread_list`: every thread still alive, main first.
    pub fn listPrimitive(rt: *Runtime) Error!Value {
        // Counted, then filled without allocating, so the walk sees no collection.
        var n: usize = 0;
        var it = rt.scheduler.iterator();
        while (it.next()) |ts| {
            if (!ts.rthread.cast(RThread).done) n += 1;
        }
        const out = try RArray.init(rt, n, rt.cArray);
        it = rt.scheduler.iterator();
        while (it.next()) |ts| {
            if (!ts.rthread.cast(RThread).done) out.cast(RArray).pushPresized(rt.heap, ts.rthread);
        }
        return out;
    }

    /// `Primitive.rb_thread_kill(thread)`: end `thread`, running its `ensure`s. The
    /// current thread unwinds at once; another one when it next runs. A thread that
    /// already ended is left alone.
    pub fn killPrimitive(rt: *Runtime, recv: Value) Error!Value {
        const th = try castThread(rt, recv);
        if (th.done) return recv;
        const ts = th.state orelse return recv;
        if (ts == rt.scheduler.current) return rt.raiseKill();
        const scope = rt.newScope();
        defer scope.release();
        const recv_h = scope.holdRef(recv);
        try rt.queueInterrupt(ts, Runtime.kill_token);
        rt.scheduler.interruptThread(ts);
        return recv_h.get();
    }

    /// `Primitive.rb_thread_raise(thread, exc)`: raise `exc` in `thread`, at once for
    /// the current thread and otherwise when it next runs. nil for a thread that ended.
    pub fn raisePrimitive(rt: *Runtime, recv: Value, exc: Value) Error!Value {
        const th = try castThread(rt, recv);
        if (th.done) return Value.qnil;
        const ts = th.state orelse return Value.qnil;
        // The current thread takes it at once too, unless a `handle_interrupt` holds
        // it back.
        try rt.queueInterrupt(ts, exc);
        if (ts == rt.scheduler.current) {
            try rt.checkThreadInterrupt(false);
            return Value.qnil;
        }
        rt.scheduler.interruptThread(ts);
        return Value.qnil;
    }

    /// `Thread#wakeup`'s Primitive: false once the thread has ended, which the Ruby
    /// side turns into ThreadError.
    pub fn wakeupPrimitive(rt: *Runtime, recv: Value) Error!Value {
        const th = try castThread(rt, recv);
        if (th.done) return Value.qfalse;
        const ts = th.state orelse return Value.qtrue;
        ts.woken = true;
        rt.scheduler.wakeup(ts);
        return Value.qtrue;
    }

    pub fn alivePrimitive(rt: *Runtime, recv: Value) Error!Value {
        return Value.fromBool(!(try castThread(rt, recv)).done);
    }

    pub fn backtracePrimitive(rt: *Runtime, recv: Value) Error!Value {
        const th = try castThread(rt, recv);
        const ts = th.state orelse return Value.qnil;
        if (ts.status == .finished) return Value.qnil;
        return backtraceOf(rt, ts.ec());
    }

    /// The frames running on `ec`, innermost first, as `path:line:in 'name'` Strings.
    pub fn backtraceOf(rt: *Runtime, ec: *ExecutionContext) Error!Value {
        var arena = std.heap.ArenaAllocator.init(rt.mem);
        defer arena.deinit();
        const alloc = arena.allocator();
        const infos = try interp.resolveBacktrace(alloc, ec, &rt.shared.symbols);

        const scope = rt.newScope();
        defer scope.release();
        const ary = scope.hold(RArray, try RArray.init(rt, infos.len, rt.cArray));

        for (infos, 0..) |info, i| {
            var at = info;
            var j = i;
            while (at.path == null and j + 1 < infos.len) : (j += 1) at = infos[j + 1];
            const line = try std.fmt.allocPrint(alloc, "{s}:{d}:in '{s}'", .{
                if (at.path) |p| rt.id2name(p) else "?",
                at.line orelse 0,
                info.label,
            });
            const str = try rt.newString(line);
            ary.ptr().pushPresized(rt.heap, str);
        }
        return ary.get();
    }

    pub fn callerLocationsPrimitive(rt: *Runtime, skip: Value) Error!Value {
        var arena = std.heap.ArenaAllocator.init(rt.mem);
        defer arena.deinit();
        const infos = try interp.resolveBacktrace(arena.allocator(), rt.scheduler.current.ec(), &rt.shared.symbols);
        const first: usize = @intCast(skip.toInt());
        if (first > infos.len) return Value.qnil;

        const scope = rt.newScope();
        defer scope.release();
        const ary = scope.hold(RArray, try RArray.init(rt, 4 * (infos.len - first), rt.cArray));
        for (infos[first..], first..) |info, i| {
            var at = info;
            var j = i;
            while (!isUserFrame(rt, at) and j + 1 < infos.len) {
                j += 1;
                at = infos[j];
            }
            const path = try rt.newString(if (at.path) |p| rt.id2name(p) else "?");
            ary.ptr().pushPresized(rt.heap, path);
            ary.ptr().pushPresized(rt.heap, Value.fromInt(at.line orelse 0));
            const label = try rt.newString(info.label);
            ary.ptr().pushPresized(rt.heap, label);
            const base_label = try rt.newString(info.base_label);
            ary.ptr().pushPresized(rt.heap, base_label);
        }
        return ary.get();
    }

    fn isUserFrame(rt: *Runtime, info: interp.BacktraceFrame) bool {
        const path = info.path orelse return false;
        return !std.mem.startsWith(u8, rt.id2name(path), "<internal:");
    }

    /// `Primitive.rb_thread_wait_key`: a fresh key for `rb_thread_park`/`rb_thread_wake`.
    pub fn waitKeyPrimitive(rt: *Runtime) Error!Value {
        return Value.fromInt(@intCast(rt.scheduler.newWaitKey()));
    }

    /// `Primitive.rb_thread_park(key, deadline)`: block until a `rb_thread_wake(key, ...)`
    /// picks this thread or monotonic `deadline` (Fixnum ns) passes. `deadline = false`
    /// defers kills, `Thread#raise` and traps while re-locking a Mutex in `ensure` (a
    /// fatal still gets through); `key = nil` ends that deferral (and checks interrupts
    /// when `deadline` is nil).
    pub fn parkPrimitive(rt: *Runtime, key: Value, deadline: Value) Error!Value {
        const me = rt.scheduler.current;
        if (key.isNil()) {
            me.uninterruptible = false;
            if (deadline.isNil()) try rt.checkInterruptsBlocking();
            return Value.qtrue;
        }
        const k: u64 = @intCast(key.toInt());
        if (deadline == Value.qfalse) {
            me.uninterruptible = true;
            rt.scheduler.parkOnKey(k, null);
            return Value.qtrue;
        }
        const d: ?u64 = if (deadline.isFixnum()) @intCast(deadline.toInt()) else null;
        if (d) |limit| if (Scheduler.monotonicNs() >= limit) return Value.qfalse;
        try rt.checkThreadInterrupt(true);
        rt.scheduler.parkOnKey(k, d);
        errdefer _ = rt.scheduler.wakeKey(k, 1);
        try rt.checkInterruptsBlocking();
        return Value.fromBool(if (d) |limit| Scheduler.monotonicNs() < limit else true);
    }

    /// `Primitive.rb_thread_wake(key, count)`: wake up to `count` longest-waiting threads
    /// on `key` (every waiter when `count` is nil), or return the number currently waiting
    /// when `count` is 0. Does not switch to them.
    pub fn wakePrimitive(rt: *Runtime, key: Value, count: Value) Error!Value {
        const k: u64 = @intCast(key.toInt());
        if (count.isFixnum() and count.toInt() == 0) {
            return Value.fromInt(@intCast(rt.scheduler.countWaiting(k)));
        }
        const max: usize = if (count.isNil())
            std.math.maxInt(usize)
        else if (count.isFixnum() and count.toInt() > 0)
            @intCast(count.toInt())
        else
            return Value.fromInt(0);
        return Value.fromInt(@intCast(rt.scheduler.wakeKey(k, max)));
    }

    /// `Primitive.rb_thread_sleep(ns, deadly)`: park for `ns` nanoseconds, or for good
    /// when nil. `deadly` (`Mutex#sleep`) counts an untimed sleep toward deadlock; a
    /// plain `Kernel#sleep` never deadlocks. Returns whether `wakeup` ended the sleep.
    pub fn sleepPrimitive(rt: *Runtime, ns: Value, deadly: Value) Error!Value {
        // Past what a Fixnum holds is centuries; that's sleeping for good.
        const deadline: ?u64 = if (ns.isFixnum()) Scheduler.monotonicNs() +| @as(u64, @intCast(ns.toInt())) else null;
        const me = rt.scheduler.current;
        me.woken = false;
        while (true) {
            try rt.checkThreadInterrupt(true);
            rt.scheduler.sleepUntil(deadline, deadly.isTruthy());
            try rt.checkInterruptsBlocking();
            if (me.woken) {
                me.woken = false;
                return Value.qtrue;
            }
            const d = deadline orelse continue;
            if (Scheduler.monotonicNs() >= d) return Value.qfalse;
        }
    }

    /// `Thread.pass`'s Primitive: yield to another runnable thread.
    pub fn passPrimitive(rt: *Runtime) Error!Value {
        rt.scheduler.pass();
        try rt.checkInterrupts();
        return Value.qnil;
    }
};

/// A green thread's full state
pub const ThreadState = struct {
    vm: *VM,
    rt: *Runtime,
    root_fiber: *FiberState,
    /// The fiber running on this thread: `root_fiber` or a Ruby `Fiber` it resumed.
    fiber: *FiberState,
    /// `fiber`'s `Fiber`, or absent while the root fiber runs.
    fiber_obj: Value = Value.absent,
    /// The root fiber's `Fiber`, made the first time something asks for it.
    root_fiber_obj: Value = Value.absent,
    /// What a fiber switch hands the fiber it switches to.
    transfer: Value = Value.absent,
    transfer_error: ?Error = null,
    last_status: Value = Value.qnil,
    /// A terminated fiber's state, freed by the next fiber to run once its stack is free.
    dead_fiber: ?*FiberState = null,

    rthread: Value = Value.absent,
    body: Value = Value.absent,

    status: Status = .runnable,
    serial: u32 = 0,
    prev: ?*ThreadState = null,
    next: ?*ThreadState = null,
    run_next: ?*ThreadState = null,
    in_run_queue: bool = false,
    waiting_on: ?*ThreadState = null,
    join_prev: ?*ThreadState = null,
    join_next: ?*ThreadState = null,
    join_head: ?*ThreadState = null,
    waiting_key: u64 = 0,
    wait_prev: ?*ThreadState = null,
    wait_next: ?*ThreadState = null,
    /// A `.sleeping` / timed thread's deadline on the monotonic clock, in nanoseconds.
    wake_at: u64 = 0,
    timer_idx: ?usize = null,
    waiting_fd: i32 = -1,
    waiting_pid: std.c.pid_t = 0,
    /// What `Thread#kill` (as `Runtime.kill_token`) and `Thread#raise` sent, oldest
    /// first, until `checkThreadInterrupt` takes it. An Array, absent until used.
    pending_interrupts: Value = Value.absent,
    /// `Thread.handle_interrupt` masks in force, innermost last: an Array of flat
    /// `[Class, :immediate | :on_blocking | :never, ...]` Arrays. Absent until used.
    interrupt_masks: Value = Value.absent,
    uninterruptible: bool = false,
    woken: bool = false,
    waiting_wants: Wants = .read,
    interruptible: bool = false,
    timed_out: bool = false,
    kill_sent: bool = false,
    blocking_job: ?*Job = null,
    /// `blocked` is waiting on another thread (`join`); `io_wait` is parked on an fd in
    /// the reactor. They differ in who can wake it: a `blocked` thread needs another
    /// thread to finish, so a run queue with only `blocked` threads is a deadlock, while
    /// `io_wait` threads are woken by the outside world.
    ///
    /// `sleeping` is in `Kernel#sleep` until `wake_at`.
    pub const Status = enum { runnable, running, blocked, io_wait, sleeping, finished };

    pub fn ec(self: *ThreadState) *ExecutionContext {
        return &self.fiber.ec;
    }

    pub fn setStatus(self: *ThreadState, status: Status) void {
        if (self.rt.shared.profiler) |p| p.threadStatusChange(self.serial, self.status, status);
        if (self.status == .sleeping) self.rt.scheduler.sleeping_count -= 1;
        if (status == .sleeping) self.rt.scheduler.sleeping_count += 1;
        self.status = status;
        if (status == .runnable) self.rt.scheduler.enqueueRunnable(self);
    }

    pub fn deinit(self: *ThreadState, mem: std.mem.Allocator) void {
        const pool = &self.rt.scheduler.pool;
        if (self.dead_fiber) |d| pool.release(d);
        pool.release(self.root_fiber);
        mem.destroy(self);
    }

    /// Visit every root this thread holds: the execution contexts of its root fiber and
    /// of the fiber running on it, and its Ruby values. Called by `VM.forEachRoot` for
    /// every live thread.
    pub fn scanRoots(self: *ThreadState, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        self.root_fiber.ec.scanRoots(ctx, visit);
        if (self.fiber != self.root_fiber) self.fiber.ec.scanRoots(ctx, visit);
        inline for (.{ &self.rthread, &self.body, &self.pending_interrupts, &self.interrupt_masks, &self.fiber_obj, &self.root_fiber_obj, &self.transfer, &self.last_status }) |slot| {
            if (slot.isHeapObject()) visit(ctx, slot);
        }
    }
};

pub const RProcess = struct {
    pub fn setPidGlobal(rt: *Runtime) !void {
        try rt.globalSet(try rt.intern("$$"), processPid(rt, Value.qnil));
    }

    pub fn processPid(_: *Runtime, _: Value) Value {
        const pid: u32 = switch (builtin.os.tag) {
            .windows => std.os.windows.GetCurrentProcessId(),
            .linux => @bitCast(std.os.linux.getpid()),
            .wasi => if (builtin.link_libc) @bitCast(std.c.getpid()) else @compileError("wasi needs libc for getpid"),
            else => @bitCast(std.c.getpid()),
        };
        return Value.fromInt(pid);
    }

    pub fn processPpid(_: *Runtime, _: Value) Value {
        const ppid: u32 = switch (builtin.os.tag) {
            .windows => 0,
            .linux => @bitCast(std.os.linux.getppid()),
            .wasi => 0,
            else => @bitCast(std.c.getppid()),
        };
        return Value.fromInt(ppid);
    }

    pub fn primFork(rt: *Runtime) Error!Value {
        if (builtin.os.tag == .windows or builtin.os.tag == .wasi) {
            return rt.raiseWith(rt.eNotImplementedError, "fork is not available on this platform");
        }
        rt.beforeFork();
        const pid = std.c.fork();
        if (pid < 0) {
            rt.afterForkParent();
            return errno.raise(rt, std.c.errno(pid), null, "fork(2)");
        }
        if (pid == 0) {
            rt.afterForkChild();
            try setPidGlobal(rt);
            return Value.fromInt(0);
        } else {
            rt.afterForkParent();
            return Value.fromInt(pid);
        }
    }

    const WaitpidJob = struct {
        job: Job = .{ .run = run },
        pid: std.c.pid_t,
        flags: c_int,
        reaped: std.c.pid_t = -1,
        status: c_int = 0,
        err: std.c.E = .INTR,

        fn run(j: *Job) void {
            const self: *WaitpidJob = @fieldParentPtr("job", j);
            while (true) {
                const rc = std.c.waitpid(self.pid, &self.status, self.flags);
                if (rc >= 0) {
                    self.reaped = rc;
                    self.err = .SUCCESS;
                    return;
                }
                const e = std.c.errno(rc);
                if (e != .INTR or j.isInterrupted()) {
                    self.err = e;
                    return;
                }
            }
        }
    };

    pub const WaitpidResult = struct {
        reaped: std.c.pid_t,
        status: c_int,
        err: std.c.E,
    };

    pub fn waitpidBlocking(rt: *Runtime, pid: std.c.pid_t, flags: c_int) Error!WaitpidResult {
        while (true) {
            var job: WaitpidJob = .{ .pid = pid, .flags = flags };
            try rt.checkThreadInterrupt(true);
            rt.scheduler.runBlocking(&job.job);
            if (job.err == .INTR) {
                try rt.checkInterruptsBlocking();
                continue;
            }
            return .{ .reaped = job.reaped, .status = job.status, .err = job.err };
        }
    }

    pub fn primWaitpid(rt: *Runtime, pid_val: Value, flags_val: Value) Error!Value {
        if (builtin.os.tag == .windows or builtin.os.tag == .wasi) {
            return rt.raiseWith(rt.eNotImplementedError, "waitpid is not available on this platform");
        }
        if (!pid_val.isFixnum()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(pid_val)});
        if (!flags_val.isFixnum()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(flags_val)});
        const pid = pid_val.toInt();
        const flags = flags_val.toInt();

        while (true) {
            if (pid > 0 and (flags & std.c.W.NOHANG) == 0) {
                try rt.checkInterruptsBlocking();
                var status: c_int = 0;
                const probe = std.c.waitpid(@intCast(pid), &status, @intCast(flags | std.c.W.NOHANG));
                if (probe > 0) {
                    const ary = try RArray.init(rt, 2, rt.cArray);
                    ary.cast(RArray).pushPresized(rt.heap, Value.fromInt(probe));
                    ary.cast(RArray).pushPresized(rt.heap, Value.fromInt(status));
                    return ary;
                }
                if (probe < 0) {
                    const e = std.c.errno(probe);
                    if (e == .INTR) {
                        try rt.checkInterruptsBlocking();
                        continue;
                    }
                    return errno.raise(rt, e, null, null);
                }
                if (rt.scheduler.parkOnExit(@intCast(pid))) |_| {
                    try rt.checkInterruptsBlocking();
                    continue;
                } else |_| {}
            }

            var status: c_int = 0;
            var reaped: std.c.pid_t = 0;
            if ((flags & std.c.W.NOHANG) != 0) {
                reaped = std.c.waitpid(@intCast(pid), &status, @intCast(flags));
                if (reaped < 0) {
                    const e = std.c.errno(reaped);
                    if (e == .INTR) {
                        try rt.checkInterruptsBlocking();
                        continue;
                    }
                    return errno.raise(rt, e, null, null);
                }
            } else {
                const res = try waitpidBlocking(rt, @intCast(pid), @intCast(flags));
                if (res.err != .SUCCESS) return errno.raise(rt, res.err, null, null);
                reaped = res.reaped;
                status = res.status;
            }
            if (reaped == 0) {
                return Value.qnil;
            }

            const ary = try RArray.init(rt, 2, rt.cArray);
            ary.cast(RArray).pushPresized(rt.heap, Value.fromInt(reaped));
            ary.cast(RArray).pushPresized(rt.heap, Value.fromInt(status));
            return ary;
        }
    }

    const clock_names = [_][]const u8{
        "REALTIME",
        "MONOTONIC",
        "PROCESS_CPUTIME_ID",
        "THREAD_CPUTIME_ID",
        "MONOTONIC_RAW",
        "MONOTONIC_RAW_APPROX",
        "MONOTONIC_COARSE",
        "REALTIME_COARSE",
        "BOOTTIME",
        "UPTIME_RAW",
        "UPTIME_RAW_APPROX",
    };

    const Unit = enum {
        float_second,
        float_millisecond,
        float_microsecond,
        second,
        millisecond,
        microsecond,
        nanosecond,
    };

    /// `Process.clock_gettime(clock_id, unit = :float_second)`. Variadic rather than
    /// two natives because the unit is optional, which is how CRuby declares it too.
    fn clockGettime(rt: *Runtime, _: Value, args: []const Value) Error!Value {
        if (args.len < 1 or args.len > 2) {
            return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 1..2)", .{args.len});
        }
        const id = try clockId(rt, args[0]);
        const unit = if (args.len == 2) try clockUnit(rt, args[1]) else Unit.float_second;

        var ts: std.c.timespec = undefined;
        const rc = std.c.clock_gettime(id, &ts);
        if (rc != 0) {
            return errno.raisef(rt, std.c.errno(rc), null, "clock_gettime({d})", .{@intFromEnum(id)});
        }

        const sec: i128 = ts.sec;
        const ns: i128 = sec * std.time.ns_per_s + ts.nsec;
        return switch (unit) {
            .second => RNumeric.boxInt(rt, sec),
            .millisecond => RNumeric.boxInt(rt, @divFloor(ns, std.time.ns_per_ms)),
            .microsecond => RNumeric.boxInt(rt, @divFloor(ns, std.time.ns_per_us)),
            .nanosecond => RNumeric.boxInt(rt, ns),
            .float_second => RNumeric.newFloat(rt, @as(f64, @floatFromInt(sec)) +
                @as(f64, @floatFromInt(ts.nsec)) / std.time.ns_per_s),
            .float_millisecond => RNumeric.newFloat(rt, @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms),
            .float_microsecond => RNumeric.newFloat(rt, @as(f64, @floatFromInt(ns)) / std.time.ns_per_us),
        };
    }

    fn clockId(rt: *Runtime, v: Value) Error!std.c.clockid_t {
        if (!v.isFixnum()) {
            return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(v)});
        }
        const want = v.toInt();
        inline for (clock_names) |name| {
            if (comptime @hasField(std.c.clockid_t, name)) {
                const id = @field(std.c.clockid_t, name);
                if (want == @as(i64, @backingInt(id))) return id;
            }
        }
        // Checked against the table rather than left to the call, so the enum cast only
        // ever sees a value this target declares.
        return errno.raisef(rt, .INVAL, null, "clock_gettime({d})", .{want});
    }

    fn clockUnit(rt: *Runtime, v: Value) Error!Unit {
        if (v.isSymbol()) {
            const name = rt.id2name(v.toSymbolId());
            if (std.meta.stringToEnum(Unit, name)) |u| return u;
            return rt.raisef(rt.eArgumentError, "unexpected unit: {s}", .{name});
        }
        return rt.raisef(rt.eArgumentError, "unexpected unit: a {s}", .{rt.nameOfClassOf(v)});
    }

    pub fn initialize(rt: *Runtime) !void {
        const mProcess = try rt.defineModule("Process");
        const scope = rt.newScope();
        defer scope.release();

        const mod = scope.holdRef(mProcess);

        try rt.defineSingletonFrozenMethod(mod.get(), "pid", processPid);
        try rt.defineSingletonFrozenMethod(mod.get(), "ppid", processPpid);
        try rt.defineSingletonFrozenMethod(mod.get(), "clock_gettime", clockGettime);

        try rt.constSet(mod.get(), try rt.intern("WNOHANG"), Value.fromInt(1));
        try rt.constSet(mod.get(), try rt.intern("WUNTRACED"), Value.fromInt(2));

        inline for (clock_names) |name| {
            if (comptime @hasField(std.c.clockid_t, name)) {
                const id = try rt.intern("CLOCK_" ++ name);
                try rt.constSet(mod.get(), id, Value.fromInt(@backingInt(@field(std.c.clockid_t, name))));
            }
        }
    }
};

const testing = std.testing;
const Process = @import("process.zig").Process;
const RArray = @import("array.zig").RArray;

test "defined?(Thread)" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem, "!!defined?(Thread)");
    try testing.expectEqual(Value.qtrue, result);
}

test "Thread.current" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem, "Thread.current.is_a?(Thread)");
    try testing.expectEqual(Value.qtrue, result);
}

test "Thread.current == Thread.main" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem, "Thread.current == Thread.main");
    try testing.expectEqual(Value.qtrue, result);
}

test "Thread.new runs its block on a green thread; #value returns the result" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The body runs on its own fiber stack when `#value` (via `join`) drives the scheduler.
    try testing.expectEqual(42, (try vm.evalString(mem, "Thread.new { 40 + 2 }.value")).toInt());
    // `#join` returns the thread itself.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\t = Thread.new { 1 }
        \\t.join.equal?(t)
    ));
}

test "a Mutex keeps other threads out until it is unlocked" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\m = Mutex.new
        \\log = []
        \\a = Thread.new { m.synchronize { log << :a1; Thread.pass; log << :a2 } }
        \\b = Thread.new { m.synchronize { log << :b1; Thread.pass; log << :b2 } }
        \\a.join; b.join
        \\m.lock
        \\w = Thread.new { m.synchronize { log << :w } }
        \\Thread.pass
        \\log << :held
        \\m.unlock
        \\w.join
        \\log.inspect
    );
    try testing.expectEqualStrings("[:a1, :a2, :b1, :b2, :held, :w]", out.cast(RString).slice());
}

test "Mutex errors, and a thread that dies holding a Mutex releases it" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\m = Mutex.new
        \\out = []
        \\m.lock
        \\out << (begin; m.lock; rescue ThreadError => e; e.message; end)
        \\out << Thread.new { begin; m.unlock; rescue ThreadError => e; e.message; end }.value
        \\out << Thread.new { m.try_lock }.value
        \\m.unlock
        \\out << (begin; m.unlock; rescue ThreadError => e; e.message; end)
        \\Thread.new { m.lock }.join
        \\out << m.locked?
        \\t = Thread.new { m.lock; raise "boom" }
        \\begin; t.join; rescue RuntimeError; end
        \\out << m.locked?
        \\out.inspect
    );
    try testing.expectEqualStrings(
        \\["deadlock; recursive locking", "Attempt to unlock a mutex which is locked by another thread/fiber", false, "Attempt to unlock a mutex which is not locked", false, false]
    , out.cast(RString).slice());
}

test "sleep parks in the scheduler, so sleepers overlap and wake in deadline order" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\log = []
        \\t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        \\a = Thread.new { sleep 0.2; log << :slow }
        \\b = Thread.new { sleep 0.05; log << :fast }
        \\log << :main
        \\a.join; b.join
        \\took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
        \\[log, took >= 0.2, took < 0.25 + 0.2, sleep(0)].inspect
    );
    try testing.expectEqualStrings("[[:main, :fast, :slow], true, true, 0]", out.cast(RString).slice());
}

test "a deadline that passes between the scheduler's clock reads is not a deadlock" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Sleeps shorter than a trip through `schedLoop` land their deadline anywhere in
    // it, including between `pickRunnable` and the deadlock test. Both the lone main
    // thread (which used to panic) and a joined sleeper (a spurious `fatal`) are tried.
    const out = try vm.evalString(mem,
        \\2000.times { |i| sleep(0.0000001 * (i % 20)) }
        \\500.times { |i| Thread.new { sleep(0.0000001 * (i % 20)) }.join }
        \\"ok"
    );
    try testing.expectEqualStrings("ok", out.cast(RString).slice());
}

test "a thread in Kernel#sleep is never a deadlock: a signal can still wake it" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Nothing but the child's signal can wake main, and another thread sleeps for
    // good too. CRuby waits here rather than raising `fatal`; so must we.
    const out = try vm.evalString(mem,
        \\pid = fork { sleep 0.05; Process.kill(:USR1, Process.ppid) }
        \\trap(:USR1) { raise "woken by signal" }
        \\begin
        \\  Thread.new { sleep }
        \\  sleep
        \\rescue => e
        \\  Process.wait pid
        \\  e.message
        \\end
    );
    try testing.expectEqualStrings("woken by signal", out.cast(RString).slice());
}

test "threads parked on the same fd are all woken, and killing one leaves the others parked" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // One OS watch per (fd, direction): a second `read` on the pipe must not replace
    // the first thread's registration, and cancelling one must not drop the others'.
    const out = try vm.evalString(mem,
        \\r, w = IO.pipe
        \\a = Thread.new { r.read }
        \\b = Thread.new { r.read }
        \\c = Thread.new { r.read }
        \\sleep 0.05
        \\b.kill; b.join
        \\w.write "xy"; w.close
        \\[a.value, c.value].inspect
    );
    try testing.expectEqualStrings("[\"xy\", \"\"]", out.cast(RString).slice());
}

test "Thread#join with a limit returns nil while the thread runs, the thread once it ends" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\t = Thread.new { sleep 0.05; :done }
        \\t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        \\early = t.join(0.01)
        \\waited = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
        \\zero = t.join(0)
        \\alive = t.alive?
        \\done = t.join(5)
        \\[early, waited >= 0.01, waited < 0.05, zero, alive, done.equal?(t), t.alive?,
        \\ t.join(-1).equal?(t), t.join(1.0 / 0).equal?(t), t.value].inspect
    );
    try testing.expectEqualStrings("[nil, true, true, nil, true, true, false, true, true, :done]", out.cast(RString).slice());
}

test "a join that can time out is not a deadlock" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `t` waits on the Mutex main holds, so only the deadline can wake main.
    const out = try vm.evalString(mem,
        \\m = Thread::Mutex.new
        \\m.lock
        \\t = Thread.new { m.synchronize { :got } }
        \\r = t.join(0.01)
        \\m.unlock
        \\[r, t.value].inspect
    );
    try testing.expectEqualStrings("[nil, :got]", out.cast(RString).slice());
}

test "Thread#join rejects the current thread, the main thread, and a limit that is not a number" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\errs = []
        \\begin; Thread.current.join; rescue ThreadError => e; errs << e.message; end
        \\Thread.new do
        \\  begin; Thread.main.join; rescue ThreadError => e; errs << e.message; end
        \\end.join
        \\begin; Thread.new {}.join("1"); rescue TypeError => e; errs << e.message; end
        \\errs.inspect
    );
    try testing.expectEqualStrings(
        \\["Target thread must not be current thread", "Target thread must not be main thread", "can't convert String into Float"]
    , out.cast(RString).slice());
}

test "Thread#status and #stop? follow a thread from start to finish" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\fresh = Thread.new { 1 }
        \\before = [fresh.status, fresh.stop?]
        \\fresh.join
        \\died = Thread.new { raise "x" }
        \\begin; died.join; rescue; end
        \\m = Thread::Mutex.new
        \\m.lock
        \\parked = Thread.new { m.lock }
        \\Thread.pass
        \\during = [parked.status, parked.stop?, Thread.current.status, Thread.current.stop?]
        \\m.unlock
        \\parked.join
        \\[before, during, fresh.status, fresh.stop?, died.status].inspect
    );
    try testing.expectEqualStrings(
        \\[["run", false], ["sleep", true, "run", false], false, true, nil]
    , out.cast(RString).slice());
}

test "Thread#[] keeps a value per thread, by Symbol or String" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\Thread.current[:a] = 1
        \\inner = Thread.new { Thread.current[:a] = 10; Thread.pass; Thread.current[:a] }.value
        \\Thread.current["b"] = 2
        \\seen = [Thread.current[:b], Thread.current.key?("b"), Thread.current.key?(:zz)]
        \\Thread.current[:b] = nil
        \\err = begin; Thread.current[1]; rescue TypeError => e; e.message; end
        \\[inner + Thread.current[:a], seen, Thread.current.key?(:b), Thread.current.keys, err].inspect
    );
    try testing.expectEqualStrings(
        \\[11, [2, true, false], false, [:a], "1 is not a symbol nor a string"]
    , out.cast(RString).slice());
}

test "Thread.start and Thread.fork pass their arguments to the block, and need one" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\err = begin; Thread.new; rescue ThreadError => e; e.message; end
        \\[Thread.start(1, 2) { |a, b| a + b }.value, Thread.fork { :f }.value,
        \\ Thread.new(3) { |x| x * 2 }.value, err].inspect
    );
    try testing.expectEqualStrings("[3, :f, 6, \"must be called with a block\"]", out.cast(RString).slice());
}

test "a thread starts in its creator's ThreadGroup, and ThreadGroup#add moves it" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\inherited = Thread.new { Thread.current.group.equal?(ThreadGroup::Default) }.value
        \\thg = ThreadGroup.new
        \\m = Thread::Mutex.new
        \\m.lock
        \\t = Thread.new { thg.add Thread.current; Thread.new { m.lock; m.unlock }.join }
        \\Thread.pass
        \\counts = [thg.list.size, ThreadGroup::Default.list.size, Thread.list.size]
        \\m.unlock
        \\t.join
        \\[inherited, Thread.main.group.equal?(ThreadGroup::Default), counts,
        \\ Thread.list.size, Thread.list.first.equal?(Thread.main)].inspect
    );
    try testing.expectEqualStrings("[true, true, [2, 1, 3], 1, true]", out.cast(RString).slice());
}

test "Thread#kill unwinds through ensure but past every rescue, and the thread ends normally" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\log = []
        \\t = Thread.new do
        \\  begin
        \\    sleep
        \\  rescue Exception
        \\    log << :rescued
        \\  ensure
        \\    log << [:ensure, $!]
        \\  end
        \\end
        \\Thread.pass until t.stop?
        \\back = t.kill
        \\t.join
        \\unstarted = Thread.new { log << :ran }
        \\unstarted.kill
        \\unstarted.join
        \\[back.equal?(t), log, t.status, t.alive?, t.value, unstarted.status,
        \\ Thread.new { Thread.exit; :never }.value, Thread.new { Thread.current.kill; :never }.value,
        \\ Thread.kill(t).equal?(t)].inspect
    );
    try testing.expectEqualStrings(
        \\[true, [[:ensure, nil]], false, false, nil, false, nil, nil, true]
    , out.cast(RString).slice());
}

test "Thread#kill and #raise reach a thread parked on a Mutex or a pipe" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\m = Thread::Mutex.new
        \\m.lock
        \\locker = Thread.new { m.lock }
        \\Thread.pass
        \\locker.raise "in lock"
        \\from_lock = begin; locker.join; rescue => e; e.message; end
        \\m.unlock
        \\r, w = IO.pipe
        \\reader = Thread.new { r.read }
        \\Thread.pass
        \\reader.kill
        \\reader.join
        \\[from_lock, reader.status, m.locked?].inspect
    );
    try testing.expectEqualStrings("[\"in lock\", false, false]", out.cast(RString).slice());
}

test "Thread#raise builds its exception like Kernel#raise, and ignores a finished thread" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\def caught(t)
        \\  Thread.pass until t.stop?
        \\  yield t
        \\  t.join
        \\rescue Exception => e
        \\  [e.class, e.message]
        \\end
        \\done = Thread.new {}
        \\done.join
        \\[caught(Thread.new { sleep }) { |t| t.raise },
        \\ caught(Thread.new { sleep }) { |t| t.raise "plain" },
        \\ caught(Thread.new { sleep }) { |t| t.raise ArgumentError, "boom" },
        \\ caught(Thread.new { sleep }) { |t| t.raise IOError },
        \\ done.raise("late"), done.join.equal?(done),
        \\ begin; Thread.current.raise "self"; rescue => e; e.message; end].inspect
    );
    try testing.expectEqualStrings(
        \\[[RuntimeError, ""], [RuntimeError, "plain"], [ArgumentError, "boom"], [IOError, "IOError"], nil, true, "self"]
    , out.cast(RString).slice());
}

test "killing the main thread from another one exits the program" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\t = Thread.new { Thread.main.kill }
        \\begin
        \\  t.join
        \\  :missed
        \\rescue SystemExit => e
        \\  [e.status, e.message]
        \\end.inspect
    );
    try testing.expectEqualStrings("[0, \"exit\"]", out.cast(RString).slice());
}

test "when every thread waits on another, the main thread raises fatal" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\m1, m2 = Thread::Mutex.new, Thread::Mutex.new
        \\Thread.new { m1.lock; sleep 0.01; m2.lock }
        \\m2.lock
        \\sleep 0.005
        \\begin
        \\  m1.lock
        \\  :ng
        \\rescue Exception => e
        \\  e.message
        \\end
    );
    try testing.expectEqualStrings("No live threads left. Deadlock?", out.cast(RString).slice());
}

const spin_then_other =
    \\log = []
    \\a = Thread.new do
    \\  t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    \\  nil while Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0 < 0.05
    \\  log << :spinner
    \\end
    \\b = Thread.new { log << :other }
    \\a.join; b.join
    \\log.inspect
;

test "with a timer, a thread that never blocks is preempted at a back edge" {
    const mem = testing.allocator;
    const vm = try Process.initWithOptions(mem, .{ .preemption = .{ .timer = std.time.ns_per_ms } });
    defer vm.deinit(mem);

    const out = try vm.evalString(mem, spin_then_other);
    try testing.expectEqualStrings("[:other, :spinner]", out.cast(RString).slice());
    // Nor does it starve a sleeper.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\Thread.new { while true; end }
        \\sleep 0.01
        \\true
    ));
}

test "with no preemption, a thread runs until it blocks" {
    const mem = testing.allocator;
    const vm = try Process.initWithOptions(mem, .{ .preemption = .none });
    defer vm.deinit(mem);

    const out = try vm.evalString(mem, spin_then_other);
    try testing.expectEqualStrings("[:spinner, :other]", out.cast(RString).slice());
}

test "sleep rejects what isn't a time interval" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\[(begin; sleep(-1); rescue ArgumentError => e; e.message; end),
        \\ (begin; sleep("1"); rescue TypeError => e; e.message; end)].inspect
    );
    try testing.expectEqualStrings(
        \\["time interval must not be negative", "can't convert String into time interval"]
    , out.cast(RString).slice());
}

test "several threads run and join, sharing state through a global" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Five threads each bump a global. The blocks passed to `while`/`each` run
    // synchronously on the main stack, so capturing `ts` there is fine; only the *thread*
    // bodies must avoid enclosing-local capture, and these touch only the global.
    const counter = try vm.evalString(mem,
        \\$counter = 0
        \\ts = []
        \\i = 0
        \\while i < 5
        \\  ts << Thread.new { $counter = $counter + 1 }
        \\  i = i + 1
        \\end
        \\ts.each { |t| t.join }
        \\$counter
    );
    try testing.expectEqual(5, counter.toInt());
}

test "Thread.pass cooperatively interleaves runnable threads round-robin" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Two threads each append, yield, then append again. Shared state is a global (block
    // capture of enclosing locals is not yet supported). Round-robin ordering is exact:
    // a1 runs and yields, b1 runs and yields, then a2, then b2.
    const order = try vm.evalString(mem,
        \\$log = []
        \\a = Thread.new { $log << "a1"; Thread.pass; $log << "a2" }
        \\b = Thread.new { $log << "b1"; Thread.pass; $log << "b2" }
        \\a.join
        \\b.join
        \\$log.inspect
    );
    try testing.expectEqualStrings("[\"a1\", \"b1\", \"a2\", \"b2\"]", order.cast(RString).slice());
}

test "a thread body captures enclosing locals, reading and writing the same binding" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Reading a captured local. Before the env escaped at `&block` binding, the block's
    // `ep` was an index into *main's* value stack, and the body resolved it against the
    // spawned thread's own stack — reading `qundef` out of a freshly filled slot.
    try testing.expectEqual(42, (try vm.evalString(mem,
        \\n = 41
        \\Thread.new { n + 1 }.value
    )).toInt());

    // The sharing goes both ways: a write inside the thread is visible to the creating
    // scope. `join` orders it, so this does not depend on the scheduler. A copied env
    // would answer 41 here at every interleaving, not just some.
    try testing.expectEqual(100, (try vm.evalString(mem,
        \\n = 41
        \\t = Thread.new { n = 100 }
        \\t.join
        \\n
    )).toInt());

    // The shape the suite used to have to write with a global, now with a plain local.
    try testing.expectEqual(5, (try vm.evalString(mem,
        \\count = 0
        \\ts = []
        \\i = 0
        \\while i < 5
        \\  ts << Thread.new { count = count + 1 }
        \\  i = i + 1
        \\end
        \\ts.each { |t| t.join }
        \\count
    )).toInt());
}

test "threads over one frame share a single escaped env" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Two blocks out of the same frame must land on one env, not a copy each: the
    // second `escape_block` has to reuse the buffer the first published rather than
    // lifting the frame again. If they diverged, one of the writes would be lost.
    try testing.expectEqual(3, (try vm.evalString(mem,
        \\a = 0
        \\b = 0
        \\t1 = Thread.new { a = 1 }
        \\t2 = Thread.new { b = 2 }
        \\t1.join
        \\t2.join
        \\a + b
    )).toInt());
}

test "a finished thread is freed, and its Thread keeps the outcome across collections" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem,
        \\ts = []
        \\i = 0
        \\while i < 50
        \\  ts << Thread.new { "x" + "y" }
        \\  i += 1
        \\end
        \\ts.each { |t| t.join }
        \\GC.start
        \\[ts.first.value, ts[49].join.equal?(ts[49])]
    );
    // Only the main thread is left in the scheduler.
    try testing.expectEqual(1, vm.vm.rt.scheduler.len);
    const pair = result.cast(RArray).slice();
    try testing.expectEqualStrings("xy", pair[0].cast(RString).slice());
    try testing.expectEqual(Value.qtrue, pair[1]);

    // A finished thread's exception, too, outlives its native state.
    try testing.expectError(error.RubyException, vm.evalString(mem,
        \\t = Thread.new { raise "boom" }
        \\begin; t.join; rescue; end
        \\GC.start
        \\t.join
    ));
}

test "an exception raised in a thread re-raises when it is joined" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const ex = try vm.expectRaises(mem, vm.eArgumentError(),
        \\Thread.new { raise ArgumentError, "boom" }.join
    );
    try testing.expectEqualStrings("boom", ex.getMessage().?.slice());
}

test "Thread.current inside a spawned thread is that thread, not main" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "Thread.new { Thread.current == Thread.main }.value"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "Thread.new { Thread.current.is_a?(Thread) }.value"));
}

test "a thread allocating heavily keeps its EC rooted across collections" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Builds "0,1,...,49" by repeated concat entirely on the thread's stack. The growing
    // string survives only because `forEachRoot` scans every thread's EC — and under a
    // moving collector it stays correct only if the parked main's slots are rewritten in
    // place while the thread runs. (Run under `-Dgc=mmtk` for the moving-GC proof.)
    const result = try vm.evalString(mem,
        \\Thread.new {
        \\  s = ""
        \\  i = 0
        \\  while i < 50
        \\    s = s + i.to_s
        \\    i = i + 1
        \\    s = s + "," if i < 50
        \\  end
        \\  s
        \\}.value
    );
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(mem);
    var tmp: [8]u8 = undefined;
    for (0..50) |n| {
        if (n != 0) try buf.append(mem, ',');
        try buf.appendSlice(mem, std.fmt.bufPrint(&tmp, "{d}", .{n}) catch unreachable);
    }
    try testing.expectEqualStrings(buf.items, result.cast(RString).slice());
}

/// `<internal:...>` frames are expected without their line, which moves whenever the
/// builtin source is edited.
fn expectBacktrace(expected: []const []const u8, bt: Value) !void {
    const lines = bt.cast(RArray).slice();
    try testing.expectEqual(expected.len, lines.len);
    for (expected, lines) |want, got_v| {
        const got = got_v.cast(RString).slice();
        if (std.mem.startsWith(u8, got, "<internal:")) {
            const close = std.mem.indexOfScalar(u8, got, '>').? + 1;
            const in = std.mem.indexOf(u8, got, ":in ").?;
            var buf: [256]u8 = undefined;
            const stripped = try std.fmt.bufPrint(&buf, "{s}{s}", .{ got[0..close], got[in..] });
            try testing.expectEqualStrings(want, stripped);
        } else {
            try testing.expectEqualStrings(want, got);
        }
    }
}

test "Thread#backtrace of the current thread walks through blocks and natives" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const bt = try vm.evalStringWithPath(mem, "bt.rb",
        \\def a = b
        \\def b
        \\  [1].map { |x| c }
        \\end
        \\def c = Thread.current.backtrace
        \\a.first
    );
    try expectBacktrace(&.{
        "<internal:thread>:in 'Thread#backtrace'",
        "bt.rb:5:in 'Object#c'",
        "bt.rb:3:in 'block in Object#b'",
        "<internal:array>:in 'Array#map'",
        "bt.rb:3:in 'Object#b'",
        "bt.rb:1:in 'Object#a'",
        "bt.rb:6:in '<main>'",
    }, bt);
}

test "Thread#backtrace of a parked thread ends where it parked; nil once finished" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const bt = try vm.evalStringWithPath(mem, "bt.rb",
        \\def deep(n, r) = n == 0 ? r.read : deep(n - 1, r)
        \\r, w = IO.pipe
        \\t = Thread.new { deep(2, r) }
        \\Thread.pass
        \\bt = t.backtrace
        \\w.write "x"
        \\w.close
        \\t.join
        \\[bt, t.backtrace]
    );
    const pair = bt.cast(RArray).slice();
    try expectBacktrace(&.{
        "<internal:io>:in 'IO#read'",
        "bt.rb:1:in 'Object#deep'",
        "bt.rb:1:in 'Object#deep'",
        "bt.rb:1:in 'Object#deep'",
        "bt.rb:3:in 'block in <main>'",
    }, pair[0]);
    try testing.expectEqual(Value.qnil, pair[1]);
}

test "caller_locations reports labels, base labels and lines, with internal frames at their caller's line" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalStringWithPath(mem, "cl.rb",
        \\def show = caller_locations(0).map { |l| [l.lineno, l.label, l.base_label] }
        \\def foo
        \\  [1].each { [2].map { return show } }
        \\end
        \\def checking = caller_locations(1, 1).first.base_label
        \\def have_header = checking
        \\[foo.first(5), have_header, caller(0), caller_locations(0, 1).first.to_s, caller_locations(5)].inspect
    );
    try testing.expectEqualStrings(
        \\[[[1, "Object#show", "show"], [3, "block (2 levels) in Object#foo", "foo"], [3, "Array#map", "map"], [3, "block in Object#foo", "foo"], [3, "Array#each", "each"]], "have_header", ["cl.rb:7:in '<main>'"], "cl.rb:7:in '<main>'", nil]
    , result.cast(RString).slice());
}

test "Process.clock_gettime answers a monotonic clock that does not go backwards" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ a = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        \\ b = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
        \\ [a.is_a?(Integer), a > 0, b >= a,
        \\  Process.clock_gettime(Process::CLOCK_MONOTONIC).is_a?(Float),
        \\  Process.clock_gettime(Process::CLOCK_MONOTONIC, :float_second).is_a?(Float),
        \\  Process.clock_gettime(Process::CLOCK_MONOTONIC, :second).is_a?(Integer),
        \\  # The realtime clock is the one counting from the epoch, so it is far
        \\  # past any date this code was written on.
        \\  Process.clock_gettime(Process::CLOCK_REALTIME, :second) > 1700000000]
    )).cast(RArray);

    for (0..7) |i| try testing.expectEqual(Value.qtrue, try out.get(@intCast(i)));
}

test "Process.clock_gettime units agree with each other" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Two calls a few microseconds apart, so the units only have to agree to well
    // inside the one-second slack.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ ms = Process.clock_gettime(Process::CLOCK_MONOTONIC, :millisecond)
        \\ sec = Process.clock_gettime(Process::CLOCK_MONOTONIC, :float_second)
        \\ (ms - (sec * 1000).to_i).abs < 1000
    ));
}

test "Process.clock_gettime rejects an unknown clock, unit and argument count" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ def t
        \\   yield
        \\ rescue => e
        \\   e.message
        \\ end
        \\ [t { Process.clock_gettime(999) },
        \\  t { Process.clock_gettime(Process::CLOCK_MONOTONIC, :fortnight) },
        \\  t { Process.clock_gettime(Process::CLOCK_MONOTONIC, 1) },
        \\  t { Process.clock_gettime(:CLOCK_MONOTONIC) },
        \\  t { Process.clock_gettime }]
    )).cast(RArray);

    try testing.expectEqualStrings("Invalid argument - clock_gettime(999)", (try out.get(0)).cast(RString).slice());
    try testing.expectEqualStrings("unexpected unit: fortnight", (try out.get(1)).cast(RString).slice());
    try testing.expectEqualStrings("unexpected unit: a Integer", (try out.get(2)).cast(RString).slice());
    try testing.expectEqualStrings("no implicit conversion of Symbol into Integer", (try out.get(3)).cast(RString).slice());
    try testing.expectEqualStrings("wrong number of arguments (given 0, expected 1..2)", (try out.get(4)).cast(RString).slice());
}

test "Process.fork without block returns child pid in parent and nil in child" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\r, w = IO.pipe
        \\pid = Process.fork
        \\if pid.nil?
        \\  r.close
        \\  GC.start
        \\  w.write "hello from child"
        \\  w.close
        \\  exit! 0
        \\else
        \\  w.close
        \\  GC.start
        \\  msg = r.read
        \\  r.close
        \\  reaped = Process.waitpid(pid)
        \\  [reaped == pid, $?.success?, $?.exitstatus, msg]
        \\end
    );
    const ary = out.cast(RArray);
    try testing.expectEqual(Value.qtrue, try ary.get(0));
    try testing.expectEqual(Value.qtrue, try ary.get(1));
    try testing.expectEqual(Value.fromInt(0), try ary.get(2));
    try testing.expectEqualStrings("hello from child", (try ary.get(3)).cast(RString).slice());
}

test "Process.fork with block exits 0 on completion and returns pid to parent" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\r, w = IO.pipe
        \\pid = Process.fork do
        \\  r.close
        \\  GC.start
        \\  w.write "block ran"
        \\  w.close
        \\end
        \\w.close
        \\GC.start
        \\msg = r.read
        \\r.close
        \\reaped = Process.waitpid(pid)
        \\[reaped == pid, $?.success?, $?.exitstatus, msg]
    );
    const ary = out.cast(RArray);
    try testing.expectEqual(Value.qtrue, try ary.get(0));
    try testing.expectEqual(Value.qtrue, try ary.get(1));
    try testing.expectEqual(Value.fromInt(0), try ary.get(2));
    try testing.expectEqualStrings("block ran", (try ary.get(3)).cast(RString).slice());
}

test "a thread that never blocks does not keep a waitpid from being woken by the child exit" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The spinner is always runnable, so the scheduler never runs out of threads to
    // pick and never waits in the reactor; the child-exit event has to be collected
    // on an ordinary scheduling round for the wait to finish.
    const out = try vm.evalString(mem,
        \\spinner = Thread.new { Thread.pass while true }
        \\pid = Process.fork { exit 0 }
        \\reaped = Process.waitpid(pid)
        \\spinner.kill
        \\[reaped == pid, $?.success?]
    );
    const ary = out.cast(RArray);
    try testing.expectEqual(Value.qtrue, try ary.get(0));
    try testing.expectEqual(Value.qtrue, try ary.get(1));
}

test "Process.last_status returns the thread-local $? status" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\before = Process.last_status
        \\pid = Process.fork { exit 0 }
        \\Process.wait(pid)
        \\main_st = Process.last_status
        \\child_st = Thread.new { Process.last_status }.value
        \\[before, main_st.equal?($?), main_st.pid == pid, child_st].inspect
    );
    try testing.expectEqualStrings("[nil, true, true, nil]", out.cast(RString).slice());
}

test "Kernel.fork delegates to Process.fork" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\r, w = IO.pipe
        \\pid = fork do
        \\  r.close
        \\  w.write "kernel fork"
        \\  w.close
        \\end
        \\w.close
        \\msg = r.read
        \\r.close
        \\Process.wait(pid)
        \\msg
    );
    try testing.expectEqualStrings("kernel fork", out.cast(RString).slice());
}

test "fork prunes all other green threads in child" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\r, w = IO.pipe
        \\t = Thread.new do
        \\  loop do
        \\    sleep 0.01
        \\  end
        \\end
        \\
        \\pid = fork do
        \\  r.close
        \\  threads = Thread.list
        \\  w.write "#{threads.size}:#{Thread.current == Thread.main}"
        \\  w.close
        \\end
        \\w.close
        \\msg = r.read
        \\r.close
        \\Process.waitpid(pid)
        \\t.kill
        \\msg
    );
    try testing.expectEqualStrings("1:true", out.cast(RString).slice());
}

test "fork from a green thread makes it the main thread in child" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\r, w = IO.pipe
        \\t = Thread.new do
        \\  pid = fork do
        \\    r.close
        \\    w.write "#{Thread.current == Thread.main}:#{Thread.list.size}"
        \\    w.close
        \\  end
        \\  Process.waitpid(pid)
        \\end
        \\t.join
        \\w.close
        \\msg = r.read
        \\r.close
        \\msg
    );
    try testing.expectEqualStrings("true:1", out.cast(RString).slice());
}

test "Process.wait2 returns [pid, status]" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\pid = fork do
        \\  exit! 42
        \\end
        \\reaped_pid, status = Process.wait2(pid)
        \\[reaped_pid == pid, status.exitstatus, status.success?, $?.exitstatus]
    );
    const ary = out.cast(RArray);
    try testing.expectEqual(Value.qtrue, try ary.get(0));
    try testing.expectEqual(Value.fromInt(42), try ary.get(1));
    try testing.expectEqual(Value.qfalse, try ary.get(2));
    try testing.expectEqual(Value.fromInt(42), try ary.get(3));
}

test "Thread#wakeup ends a sleep early, and run also yields to the woken thread" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\forever = Thread.new { sleep; :woke }
        \\timed = Thread.new { sleep 5; :early }
        \\Thread.pass
        \\before = [forever.status, timed.status]
        \\t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        \\forever.wakeup
        \\same = timed.run.equal?(timed)
        \\vals = [forever.value, timed.value]
        \\took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
        \\dead = begin; forever.wakeup; rescue ThreadError => e; e.message; end
        \\[before, same, vals, took < 1, dead, Thread.current.wakeup.equal?(Thread.current)].inspect
    );
    try testing.expectEqualStrings("[[\"sleep\", \"sleep\"], true, [:woke, :early], true, \"killed thread\", true]", out.cast(RString).slice());
}

test "a trap handler can wake the main thread out of sleep" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\main = Thread.current
        \\trap(:USR1) { main.wakeup }
        \\t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        \\Thread.new { sleep 0.05; Process.kill(:USR1, $$) }
        \\sleep 5
        \\took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
        \\trap(:USR1, "DEFAULT")
        \\[took >= 0.05, took < 1].inspect
    );
    try testing.expectEqualStrings("[true, true]", out.cast(RString).slice());
}

test "$$ is the process id, and follows a fork into the child" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\r, w = IO.pipe
        \\parent = $$
        \\pid = fork do
        \\  r.close
        \\  w.write [$$ == Process.pid, $$ != parent].inspect
        \\  w.close
        \\end
        \\w.close
        \\msg = r.read
        \\Process.wait pid
        \\[parent == Process.pid, msg].inspect
    );
    try testing.expectEqualStrings("[true, \"[true, true]\"]", out.cast(RString).slice());
}

test "Thread::Queue buffers items in FIFO order, parks consumers, and wakes them on push or close" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\q = Queue.new(1..2)
        \\seed = [q.size, q.empty?, q.pop, q.deq, q.empty?]
        \\c1 = Thread.new { q.pop }
        \\c2 = Thread.new { q.shift }
        \\Thread.pass until q.num_waiting == 2
        \\waiting = q.num_waiting
        \\q.push(:a) << :b
        \\popped = [c1.value, c2.value]
        \\c3 = Thread.new { q.pop }
        \\Thread.pass until q.num_waiting == 1
        \\q.enq(:last)
        \\q.close
        \\last = c3.value
        \\closed_push = begin; q << :no; rescue ClosedQueueError => e; [e.is_a?(StopIteration), e.message]; end
        \\non_block = begin; q.pop(true); rescue ThreadError => e; e.message; end
        \\bad_arg = begin; q.pop(true, timeout: 1); rescue ArgumentError => e; e.message; end
        \\uninit = begin; Queue.allocate.pop; rescue TypeError => e; e.message.include?("not initialized"); end
        \\frozen = begin; q.freeze; rescue TypeError => e; e.message.start_with?("cannot freeze"); end
        \\duped = begin; q.dup; rescue NoMethodError; :no_dup; end
        \\[Queue.equal?(Thread::Queue), seed, waiting, popped, last, q.pop, q.closed?,
        \\ closed_push, non_block, bad_arg, q.pop(timeout: 0), q.pop(timeout: 0.005),
        \\ uninit, frozen, duped].inspect
    );
    try testing.expectEqualStrings(
        \\[true, [2, false, 1, 2, true], 2, [:a, :b], :last, nil, true, [true, "queue closed"], "queue empty", "can't set a timeout if non_block is enabled", nil, nil, true, true, :no_dup]
    , out.cast(RString).slice());
}

test "Thread::SizedQueue bounds capacity, parks producers until pop, clear, max= or close" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\sq = SizedQueue.new(2)
        \\sq << 1 << 2
        \\full_err = begin; sq.push(3, true); rescue ThreadError => e; e.message; end
        \\timed_out = sq.push(3, timeout: 0.005)
        \\zero_out = sq.push(3, timeout: 0)
        \\p1 = Thread.new { sq << 3; :p1 }
        \\p2 = Thread.new { sq.enq(4); :p2 }
        \\Thread.pass until sq.num_waiting == 2
        \\got1 = sq.pop
        \\r1 = p1.value
        \\sq.max = 3
        \\r2 = p2.value
        \\items = [got1, sq.pop, sq.pop, sq.pop]
        \\sq.max = 1
        \\sq << :x
        \\p3 = Thread.new { sq << :y }
        \\Thread.pass until sq.num_waiting == 1
        \\sq.clear
        \\p3.join
        \\after_clear = sq.pop
        \\sq << :full
        \\p4 = Thread.new { begin; sq << :closed; rescue ClosedQueueError => e; e.message; end }
        \\Thread.pass until sq.num_waiting == 1
        \\sq.close
        \\bad_max = begin; SizedQueue.new(0); rescue ArgumentError => e; e.message; end
        \\[SizedQueue.equal?(Thread::SizedQueue), full_err, timed_out, zero_out, r1, r2,
        \\ items, after_clear, p4.value, sq.pop, sq.pop, bad_max].inspect
    );
    try testing.expectEqualStrings(
        \\[true, "queue full", nil, nil, :p1, :p2, [1, 2, 3, 4], :y, "queue closed", :full, nil, "queue size must be positive"]
    , out.cast(RString).slice());
}

test "Mutex#sleep and ConditionVariable release the lock while waiting and relock on wakeup or kill" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\m = Mutex.new
        \\cv = ConditionVariable.new
        \\order = []
        \\threads = 3.times.map do |i|
        \\  Thread.new(i) do |id|
        \\    m.synchronize do
        \\      order << [:wait, id]
        \\      cv.wait(m)
        \\      order << [:woke, id]
        \\    end
        \\  end
        \\end
        \\Thread.pass until threads.all?(&:stop?)
        \\m.synchronize { cv.signal }
        \\Thread.pass until order.count { |k, _| k == :woke } == 1
        \\m.synchronize { cv.broadcast }
        \\threads.each(&:join)
        \\
        \\th = Thread.new do
        \\  m.synchronize do
        \\    begin
        \\      cv.wait(m)
        \\    ensure
        \\      order << [:ensure, m.owned?]
        \\    end
        \\  end
        \\end
        \\Thread.pass until th.stop?
        \\m.synchronize do
        \\  cv.signal
        \\  sleep 0.005
        \\  th.kill
        \\end
        \\th.join
        \\
        \\timed = m.synchronize { cv.wait(m, 0.005) }
        \\[ConditionVariable.equal?(Thread::ConditionVariable), order, m.locked?, timed].inspect
    );
    try testing.expectEqualStrings(
        \\[true, [[:wait, 0], [:wait, 1], [:wait, 2], [:woke, 0], [:woke, 1], [:woke, 2], [:ensure, true]], false, nil]
    , out.cast(RString).slice());
}

test "Monitor and MonitorMixin allow reentrant entry per fiber and coordinate through ConditionVariable" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\mon = Monitor.new
        \\fib_try = nil
        \\mon.synchronize do
        \\  mon.synchronize do
        \\    fib_try = Fiber.new { mon.try_enter }.resume
        \\  end
        \\end
        \\
        \\died = Thread.new { mon.enter; mon.enter; Thread.current.kill }.join
        \\after_kill = [mon.mon_locked?, mon.try_enter, mon.mon_owned?]
        \\mon.exit
        \\
        \\box = []
        \\box.extend(MonitorMixin)
        \\cond = box.new_cond
        \\consumer = Thread.new do
        \\  box.synchronize do
        \\    box.synchronize do
        \\      cond.wait_while { box.empty? }
        \\      box.shift
        \\    end
        \\  end
        \\end
        \\Thread.pass until consumer.stop?
        \\box.synchronize do
        \\  box << :item
        \\  cond.signal
        \\end
        \\
        \\parent_cls = Class.new do
        \\  attr_reader :x
        \\  def initialize x:
        \\    @x = x
        \\  end
        \\end
        \\child_cls = Class.new(parent_cls) do
        \\  include MonitorMixin
        \\  def initialize
        \\    @cond = new_cond
        \\    super(x: 7)
        \\  end
        \\  def check = synchronize { [@x, mon_owned?, !@cond.nil?] }
        \\end
        \\[Monitor.equal?(Thread::Monitor), fib_try, after_kill, consumer.value,
        \\ box.mon_locked?, child_cls.new.check].inspect
    );
    try testing.expectEqualStrings(
        \\[true, false, [false, true, true], :item, false, [7, true, true]]
    , out.cast(RString).slice());
}

test "IO.pipe ends park in the reactor, so readers woken by one write run in a fixed order" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A pipe end is a FIFO to `fstat`, but must not take the named-FIFO `select`
    // fallback: worker threads finish in any order, and the readers would wake in it.
    const out = try vm.evalString(mem,
        \\bad = []
        \\20.times do |i|
        \\  r, w = IO.pipe
        \\  a = Thread.new { r.read }
        \\  b = Thread.new { r.read }
        \\  Thread.pass until a.stop? && b.stop?
        \\  w.write "xy"; w.close
        \\  got = [a.value, b.value]
        \\  bad << [i, got] unless got == ["xy", ""]
        \\  r.close
        \\end
        \\bad.inspect
    );
    try testing.expectEqualStrings("[]", out.cast(RString).slice());
}

test "Thread#name is shown by inspect, and an enclosed ThreadGroup admits no thread" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\t = Thread.new { sleep }
        \\Thread.pass until t.stop?
        \\unnamed = t.name
        \\t.name = "worker"
        \\shown = t.inspect.end_with?(" worker sleep>")
        \\bad = begin; t.name = 3; rescue TypeError => e; e.message; end
        \\g = ThreadGroup.new
        \\before = g.enclosed?
        \\g.add(t).enclose
        \\out_err = begin; ThreadGroup::Default.add(t); rescue ThreadError => e; e.message; end
        \\in_err = begin; g.add(Thread.current); rescue ThreadError => e; e.message; end
        \\t.kill
        \\[unnamed, t.name, shown, bad, before, g.enclosed?, g.list == [t], out_err, in_err].inspect
    );
    try testing.expectEqualStrings(
        \\[nil, "worker", true, "no implicit conversion of Integer into String", false, true, true, "can't move from the enclosed thread group", "can't move to the enclosed thread group"]
    , out.cast(RString).slice());
}

test "Thread.handle_interrupt defers a Thread#raise by class until the block ends, a park, or an inner mask" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\log = []
        \\never = Thread.new do
        \\  Thread.handle_interrupt(RuntimeError => :never) do
        \\    sleep 0.01
        \\    log << [:in_block, Thread.current.pending_interrupt?, Thread.current.pending_interrupt?(IOError)]
        \\  end
        \\  log << :after
        \\end
        \\Thread.pass until never.stop?
        \\never.raise "deferred"
        \\deferred = begin; never.join; :none; rescue RuntimeError => e; e.message; end
        \\
        \\on_blocking = Thread.new do
        \\  Thread.handle_interrupt(RuntimeError => :on_blocking) do
        \\    Thread.pass until Thread.current.pending_interrupt?
        \\    log << :spun
        \\    sleep
        \\  end
        \\end
        \\Thread.pass
        \\on_blocking.raise "blocking"
        \\at_park = begin; on_blocking.join; :none; rescue RuntimeError => e; e.message; end
        \\
        \\inner = Thread.new { Thread.handle_interrupt(RuntimeError => :never) { Thread.handle_interrupt(RuntimeError => :immediate) { sleep } } }
        \\Thread.pass until inner.stop?
        \\inner.raise "inner"
        \\innermost = begin; inner.join; :none; rescue RuntimeError => e; e.message; end
        \\
        \\inherited = Thread.handle_interrupt(RuntimeError => :never) { Thread.new { Thread.current.raise "self"; :survived }.value }
        \\masked_self = Thread.handle_interrupt(RuntimeError => :never) { Thread.current.raise "me"; :deferred } rescue $!.message
        \\
        \\killable = Thread.new { Thread.handle_interrupt(Object => :never) { sleep 0.02; :survived } }
        \\Thread.pass until killable.stop?
        \\killable.kill
        \\kill_held = [killable.pending_interrupt?(Integer), killable.pending_interrupt?(IOError), killable.value]
        \\
        \\no_block = begin; Thread.handle_interrupt(RuntimeError => :never); rescue ArgumentError => e; e.message; end
        \\bad_action = begin; Thread.handle_interrupt(RuntimeError => :later) {}; rescue ArgumentError => e; e.message; end
        \\[log, deferred, at_park, innermost, inherited, masked_self, kill_held, no_block, bad_action, Thread.pending_interrupt?].inspect
    );
    try testing.expectEqualStrings(
        \\[[[:in_block, true, false], :spun], "deferred", "blocking", "inner", :survived, "me", [true, false, nil], "block is needed.", "unknown mask signature", false]
    , out.cast(RString).slice());
}

// The stdlib is read from the CRuby checkout: tests get no library directory.
test "Timeout.timeout interrupts a sleeping block through the stdlib's watcher thread" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\$LOAD_PATH << "test/cruby/lib"
        \\require "timeout"
        \\fired = begin; Timeout.timeout(0.02) { sleep 1 }; :no; rescue Timeout::Error => e; e.message; end
        \\passed = Timeout.timeout(1) { :fast }
        \\custom = begin; Timeout.timeout(0.02, IOError, "slow") { Queue.new.pop }; rescue IOError => e; e.message; end
        \\[fired, passed, custom].inspect
    );
    try testing.expectEqualStrings(
        \\["execution expired", :fast, "slow"]
    , out.cast(RString).slice());
}

test "Thread.handle_interrupt queues every raise, lets one past a held kill, and pops a mask that delivered" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\two = Thread.new do
        \\  got = []
        \\  begin
        \\    Thread.handle_interrupt(RuntimeError => :never) { sleep 0.05 }
        \\  rescue => e
        \\    got << e.message
        \\  end
        \\  got << Thread.pending_interrupt?
        \\  begin
        \\    Thread.pass
        \\  rescue => e
        \\    got << e.message
        \\  end
        \\  got
        \\end
        \\Thread.pass until two.stop?
        \\two.raise "one"
        \\two.raise "two"
        \\
        \\held = Thread.new do
        \\  Thread.handle_interrupt(Integer => :never) do
        \\    begin; sleep 0.05; :slept; rescue => e; Thread.current[:got] = e.message; end
        \\  end
        \\  :not_killed
        \\end
        \\Thread.pass until held.stop?
        \\held.kill
        \\held.raise "boom"
        \\
        \\leak = Thread.new do
        \\  Thread.handle_interrupt(RuntimeError => :never) do
        \\    sleep 0.05
        \\    begin; Thread.handle_interrupt(RuntimeError => :immediate) {}; rescue => e; e.message; end
        \\  end
        \\  begin; Thread.current.raise "after"; :held; rescue => e; e.message; end
        \\end
        \\Thread.pass until leak.stop?
        \\leak.raise "first"
        \\
        \\[two.value, held.value, held[:got], leak.value].inspect
    );
    try testing.expectEqualStrings(
        \\[["one", true, "two"], nil, "boom", "after"]
    , out.cast(RString).slice());
}

test "Process.waitpid(-1) runs on blocking pool without stalling other green threads" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\# Drain any unreaped children left by earlier tests in this process
        \\# (e.g. Zig's processSpawnPosix on Linux does not reap a failed exec child).
        \\loop do
        \\  break unless (Process.waitpid(-1, Process::WNOHANG) rescue nil)
        \\end
        \\r, w = IO.pipe
        \\pid = Process.fork do
        \\  w.close
        \\  r.read
        \\  exit! 0
        \\end
        \\r.close
        \\waiter = Thread.new { Process.waitpid(-1) }
        \\Thread.pass
        \\ran = true
        \\w.close
        \\reaped = waiter.value
        \\[ran, reaped == pid].inspect
    );
    try testing.expectEqualStrings("[true, true]", out.cast(RString).slice());
}

test "Process.fork from a non-main thread exits cleanly and resets remote_waits" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\t1 = Thread.new do
        \\  pid = Process.fork
        \\  if pid.nil?
        \\    :child_done
        \\  else
        \\    _, st = Process.waitpid2(pid)
        \\    [st.exitstatus, st.termsig]
        \\  end
        \\end
        \\t2 = Thread.new do
        \\  pid = Process.fork
        \\  if pid.nil?
        \\    exit 42
        \\  else
        \\    _, st = Process.waitpid2(pid)
        \\    [st.exitstatus, st.termsig]
        \\  end
        \\end
        \\port = Ractor::Port.new
        \\waiter = Thread.new { port.receive rescue nil }
        \\Thread.pass
        \\pid = Process.fork
        \\if pid.nil?
        \\  dead = begin
        \\    Thread::Queue.new.pop
        \\    false
        \\  rescue Exception => e
        \\    e.message.include?("Deadlock")
        \\  end
        \\  exit!(dead ? 0 : 1)
        \\else
        \\  _, st = Process.waitpid2(pid)
        \\  port.close
        \\  waiter.join
        \\  [t1.value, t2.value, st.exitstatus].inspect
        \\end
    );
    try testing.expectEqualStrings("[[0, nil], [42, nil], 0]", out.cast(RString).slice());
}

test "Thread#join with a huge finite timeout does not falsely trigger deadlock" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\q = Thread::Queue.new
        \\t = Thread.new { q.pop; :done }
        \\u = Thread.new { sleep 0.02; q.push(1) }
        \\joined = (t.join(1 << 60) == t)
        \\u.join
        \\[joined, t.value].inspect
    );
    try testing.expectEqualStrings("[true, :done]", out.cast(RString).slice());
}
