const std = @import("std");
const StackBounds = @import("stack_bounds.zig").StackBounds;
const coroutine = @import("coroutine.zig");
const interp = @import("backends/vm/interpreter.zig");
const VM = interp.VM;
const ExecutionContext = interp.ExecutionContext;
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const RArray = @import("array.zig").RArray;
const ThreadState = @import("thread.zig").ThreadState;
const RThread = @import("thread.zig").RThread;

/// A coroutine and the Ruby execution state that runs on it: its own C stack, value
/// stack and `ExecutionContext`. Every thread has a root one; Ruby `Fiber`s add more.
/// Retired ones go back to the scheduler's `Pool`.
pub const FiberState = struct {
    rt: *Runtime,
    mem: std.mem.Allocator,
    sizes: Sizes,
    ec: ExecutionContext,
    value_stack: []align(std.heap.page_size_min) Value,
    /// Null for the main thread's root fiber, which runs on the process stack.
    cstack: ?coroutine.MappedStack,
    context: coroutine.Context = .{},
    /// Running on its thread right now. Its EC is then a root of that thread;
    /// otherwise only its `Fiber` reaches it.
    on_cpu: bool = false,
    next: ?*FiberState = null,

    pub const Sizes = struct {
        /// In `Value`s.
        value_stack: usize = VM.stack_size,
        /// Zero for no C stack of its own.
        cstack_bytes: usize = coroutine.default_stack_bytes,
    };

    fn create(rt: *Runtime, mem: std.mem.Allocator, sizes: Sizes) !*FiberState {
        const self = try mem.create(FiberState);
        errdefer mem.destroy(self);

        // Mapped rather than allocated: an allocator fills new memory in safe builds,
        // touching every page. A frame fills its own slots, and nothing reads past `sp`.
        const bytes = try std.posix.mmap(
            null,
            valueStackBytes(sizes.value_stack),
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
            -1,
            0,
        );
        errdefer std.posix.munmap(bytes);
        const value_stack: []align(std.heap.page_size_min) Value = @alignCast(std.mem.bytesAsSlice(Value, bytes)[0..sizes.value_stack]);

        const cstack: ?coroutine.MappedStack = if (sizes.cstack_bytes == 0) null else try coroutine.MappedStack.map(sizes.cstack_bytes);

        self.* = .{
            .rt = rt,
            .mem = mem,
            .sizes = sizes,
            .ec = .{ .stack = value_stack, .cstack_limit = cstackLimit(cstack) },
            .value_stack = value_stack,
            .cstack = cstack,
        };
        return self;
    }

    fn destroy(self: *FiberState) void {
        const bytes: [*]align(std.heap.page_size_min) u8 = @ptrCast(self.value_stack.ptr);
        std.posix.munmap(bytes[0..valueStackBytes(self.value_stack.len)]);
        if (self.cstack) |cs| cs.unmap();
        self.ec.deinit(self.mem);
        self.mem.destroy(self);
    }

    fn cstackLimit(cstack: ?coroutine.MappedStack) usize {
        const cs = cstack orelse return 0;
        return StackBounds.ofSlice(cs.usable).low;
    }

    fn valueStackBytes(len: usize) usize {
        return std.mem.alignForward(usize, len * @sizeOf(Value), std.heap.pageSize());
    }

    /// Ready to run `entry` from the top of its stacks, as if new. The EC's lists
    /// keep their capacity.
    fn reset(self: *FiberState, entry: coroutine.EntryFn) void {
        var recursion_guard = self.ec.recursion_guard;
        var svars = self.ec.svars;
        var catch_tags = self.ec.catch_tags;
        var block_stack = self.ec.block_stack;
        recursion_guard.clearRetainingCapacity();
        svars.clearRetainingCapacity();
        catch_tags.clearRetainingCapacity();
        block_stack.reset();
        self.ec = .{
            .stack = self.value_stack,
            .cstack_limit = cstackLimit(self.cstack),
            .recursion_guard = recursion_guard,
            .svars = svars,
            .catch_tags = catch_tags,
            .block_stack = block_stack,
        };
        @memset(std.mem.sliceAsBytes(&self.ec.regs), Value.undef_fill_byte);
        self.on_cpu = false;
        self.next = null;
        self.context = .{};
        if (self.cstack) |cs| coroutine.initialize(&self.context, entry, cs.usable);
    }
};

/// Retired `FiberState`s, kept so starting a thread or fiber needn't map stacks.
pub const Pool = struct {
    free: ?*FiberState = null,
    len: usize = 0,
    /// Past this many idle, retired states are unmapped instead.
    max: usize = 1024,
    /// Pushed by `Fiber` finalizers, which can run on a collector thread mid-collection.
    returned: std.atomic.Value(?*FiberState) = .init(null),
    closed: bool = false,

    pub fn acquire(self: *Pool, rt: *Runtime, mem: std.mem.Allocator, sizes: FiberState.Sizes, entry: coroutine.EntryFn) !*FiberState {
        self.drainReturned();
        var link = &self.free;
        while (link.*) |s| : (link = &s.next) {
            if (!std.meta.eql(s.sizes, sizes)) continue;
            link.* = s.next;
            self.len -= 1;
            s.reset(entry);
            return s;
        }
        const s = try FiberState.create(rt, mem, sizes);
        s.reset(entry);
        return s;
    }

    pub fn release(self: *Pool, s: *FiberState) void {
        if (self.closed or self.len >= self.max or s.cstack == null) return s.destroy();
        s.next = self.free;
        self.free = s;
        self.len += 1;
    }

    pub fn releaseFromGc(self: *Pool, s: *FiberState) void {
        if (self.closed) return s.destroy();
        var head = self.returned.load(.acquire);
        while (true) {
            s.next = head;
            head = self.returned.cmpxchgWeak(head, s, .release, .acquire) orelse return;
        }
    }

    fn drainReturned(self: *Pool) void {
        var it = self.returned.swap(null, .acquire);
        while (it) |s| {
            it = s.next;
            self.release(s);
        }
    }

    /// Later releases free their state on the spot: the Zig collector finalizes
    /// whatever is left after the scheduler is gone.
    pub fn deinit(self: *Pool) void {
        self.drainReturned();
        self.closed = true;
        while (self.free) |s| {
            self.free = s.next;
            s.destroy();
        }
        self.len = 0;
    }
};

pub const RFiber = struct {
    header: ObjectHeader,
    fields: Value,
    /// Null for a thread's root fiber, before the first resume, and once terminated.
    state: ?*FiberState = null,
    status: Status = .created,
    root: bool = false,
    /// Being ended by `Fiber#kill`: the kill unwinding it ends it quietly.
    killed: bool = false,
    /// Waiting in `Fiber.yield`, so a resume continues it and a transfer may not.
    yielding: bool = false,
    thread: Value,
    /// A `Proc` taking the first resume's arguments as one Array.
    body: Value = .qnil,
    /// The fiber that resumed this one, until it yields back.
    prev: Value = .qnil,
    /// The fiber this one resumed, until that one yields back.
    resuming: Value = .qnil,

    pub const Status = enum(u8) { created, resumed, suspended, terminated };

    const Self = @This();

    fn init(rt: *Runtime, class: Value, root: bool, thread: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const cls = scope.holdRef(class);
        const th = scope.holdRef(thread);

        const words = try rt.heap.allocCell(@sizeOf(Self));
        const f: *Self = @ptrCast(words.ptr);
        f.* = .{
            .header = .{
                .bits = .embedded(.fiber, cls.get()),
                .class = cls.get(),
            },
            .fields = Value.qundef,
            .root = root,
            .status = if (root) .resumed else .created,
            .thread = th.get(),
        };
        const v = Value.fromHeapPtr(f);
        if (!root) rt.heap.registerFinalizer(v);
        return v;
    }

    fn fiberAlloc(rt: *Runtime, class: Value) Error!Value {
        return Self.init(rt, class, false, rt.current_thread);
    }

    pub fn initialize(rt: *Runtime) !void {
        rt.cFiber = try rt.defineClass("Fiber", rt.cObject);
        rt.eFiberError = try rt.defineClass("FiberError", rt.eStandardError);
        try rt.defineAllocFunc(rt.cFiber, fiberAlloc);
    }

    pub fn forEachReference(
        v: Value,
        ctx: anytype,
        comptime visit: fn (@TypeOf(ctx), *Value) void,
        comptime barrier_only: bool,
    ) void {
        const f = v.cast(Self);
        inline for (.{ &f.fields, &f.thread, &f.body, &f.prev, &f.resuming }) |slot| {
            if (slot.isHeapObject()) visit(ctx, slot);
        }
        if (barrier_only) return;
        if (f.state) |s| if (!s.on_cpu) {
            s.ec.scanRoots(ctx, visit);
            VM.scanSuspendedFiberCStack(s, ctx, visit);
        };
    }

    pub fn finalize(v: Value) void {
        const f = v.cast(Self);
        const s = f.state orelse return;
        f.state = null;
        s.rt.scheduler.pool.releaseFromGc(s);
    }

    fn castFiber(rt: *Runtime, v: Value) Error!*Self {
        if (!v.isHeapObject() or v.header().bits.layout != .fiber) {
            return rt.raisef(rt.eTypeError, "not a Fiber: {s}", .{rt.nameOfClassOf(v)});
        }
        return v.cast(Self);
    }

    fn currentThreadState(rt: *Runtime) *ThreadState {
        return rt.scheduler.current;
    }

    /// The running fiber's `Fiber`, creating the root fiber's on first ask.
    fn current(rt: *Runtime, ts: *ThreadState) Error!Value {
        if (ts.fiber_obj != Value.absent) return ts.fiber_obj;
        return rootFiber(rt, ts);
    }

    fn rootFiber(rt: *Runtime, ts: *ThreadState) Error!Value {
        if (ts.root_fiber_obj == Value.absent) {
            const f = try Self.init(rt, rt.cFiber, true, ts.rthread);
            ts.root_fiber_obj = f;
            rt.heap.writeRef(ts.rthread, &ts.rthread.cast(RThread).root_fiber, f);
        }
        return ts.root_fiber_obj;
    }

    /// `Primitive.rb_thread_fiber(thread)`: the fiber running on `thread`, or the
    /// root fiber it ended on.
    pub fn threadFiberPrimitive(rt: *Runtime, thread: Value) Error!Value {
        if (!thread.isHeapObject() or thread.header().bits.layout != .thread) {
            return rt.raisef(rt.eTypeError, "not a Thread: {s}", .{rt.nameOfClassOf(thread)});
        }
        const th = thread.cast(RThread);
        const ts = th.state orelse return th.root_fiber;
        return current(rt, ts);
    }

    pub fn currentPrimitive(rt: *Runtime) Error!Value {
        return current(rt, currentThreadState(rt));
    }

    /// `Primitive.rb_fiber_init(fiber, body)`: `body` takes the first resume's
    /// arguments as one Array.
    pub fn initPrimitive(rt: *Runtime, recv: Value, body: Value) Error!Value {
        const f = try castFiber(rt, recv);
        if (f.root or f.status != .created or f.body != Value.qnil) {
            return rt.raiseWith(rt.eFiberError, "fiber already initialized");
        }
        rt.heap.writeRef(recv, &f.body, body);
        return Value.qnil;
    }

    pub fn alivePrimitive(rt: *Runtime, recv: Value) Error!Value {
        return Value.fromBool((try castFiber(rt, recv)).status != .terminated);
    }

    pub fn statusPrimitive(rt: *Runtime, recv: Value) Error!Value {
        const f = try castFiber(rt, recv);
        return Value.fromSymbolId(try rt.intern(@tagName(f.status)));
    }

    /// `Primitive.rb_fiber_resume(fiber, args)`, `args` an Array.
    pub fn resumePrimitive(rt: *Runtime, recv: Value, args: Value) Error!Value {
        return switchCall(rt, recv, args, .value, .by_resume);
    }

    /// `Primitive.rb_fiber_transfer(fiber, args)`, `args` an Array.
    pub fn transferPrimitive(rt: *Runtime, recv: Value, args: Value) Error!Value {
        return switchCall(rt, recv, args, .value, .by_transfer);
    }

    /// `Primitive.rb_fiber_raise(fiber, exc)`: raise `exc` where the fiber waits, or
    /// here when it is the running fiber.
    pub fn raisePrimitive(rt: *Runtime, recv: Value, exc: Value) Error!Value {
        _ = try castFiber(rt, recv);
        return deliver(rt, recv, exc, .raise);
    }

    /// `Primitive.rb_fiber_kill(fiber)`: unwind it, its `ensure`s run. Not for the
    /// running thread's root fiber, which ends the thread instead.
    pub fn killPrimitive(rt: *Runtime, recv: Value) Error!Value {
        const f = try castFiber(rt, recv);
        if (f.status == .terminated) return Value.qnil;
        if (f.status == .created) {
            f.status = .terminated;
            return Value.qnil;
        }
        const scope = rt.newScope();
        defer scope.release();
        const target = scope.holdRef(recv);
        // The kill carrier, made without leaving it in flight here.
        const saved = scope.holdRef(rt.ec().errinfo);
        _ = rt.raiseKill() catch {};
        const kill = scope.holdRef(rt.ec().errinfo);
        rt.ec().errinfo = saved.get();
        _ = try deliver(rt, target.get(), kill.get(), .kill);
        return Value.qnil;
    }

    /// `Primitive.rb_fiber_root(fiber)`: whether it is a thread's root fiber.
    pub fn rootPrimitive(rt: *Runtime, recv: Value) Error!Value {
        return Value.fromBool((try castFiber(rt, recv)).root);
    }

    /// `Primitive.rb_fiber_backtrace(fiber)`: its frames, none before it starts or
    /// once it ends.
    pub fn backtracePrimitive(rt: *Runtime, recv: Value) Error!Value {
        const f = try castFiber(rt, recv);
        const ec: *ExecutionContext = if (f.root) blk: {
            const ts = f.thread.cast(RThread).state orelse return RArray.init(rt, 0, rt.cArray);
            break :blk &ts.root_fiber.ec;
        } else blk: {
            const s = f.state orelse return RArray.init(rt, 0, rt.cArray);
            break :blk &s.ec;
        };
        return RThread.backtraceOf(rt, ec);
    }

    const Delivery = enum { value, raise, kill };
    const Mode = enum { by_resume, by_transfer };

    /// Raise `exc` where `recv` waits, as `Fiber#raise` and `#kill` do: past the
    /// fibers it is resuming to the one at the end, by transfer when that one was
    /// left by a transfer.
    fn deliver(rt: *Runtime, recv: Value, exc: Value, how: Delivery) Error!Value {
        const ts = currentThreadState(rt);
        const scope = rt.newScope();
        defer scope.release();
        const target = scope.holdRef(recv);
        const e = scope.holdRef(exc);
        const me = try current(rt, ts);

        var t = target.get();
        while (t.cast(Self).resuming != Value.qnil) t = t.cast(Self).resuming;
        const f = t.cast(Self);
        if (how == .kill) f.killed = true;
        if (t == me) {
            rt.ec().errinfo = e.get();
            return error.RubyException;
        }
        const mode: Mode = if (f.status == .suspended and !f.yielding) .by_transfer else .by_resume;
        return switchCall(rt, t, e.get(), how, mode);
    }

    /// Switch to `recv`, handing it `payload`: arguments, or an exception to raise
    /// from where it waits. A resume makes it return here when it yields or ends;
    /// a transfer leaves no way back.
    fn switchCall(rt: *Runtime, recv: Value, payload: Value, how: Delivery, mode: Mode) Error!Value {
        const ts = currentThreadState(rt);
        const scope = rt.newScope();
        defer scope.release();
        const target = scope.holdRef(recv);
        const argv = scope.holdRef(payload);
        // A transferred-to fiber that ends goes back through the root fiber.
        if (mode == .by_transfer) _ = try rootFiber(rt, ts);
        const me = scope.holdRef(try current(rt, ts));

        var f = try castFiber(rt, target.get());
        if (!f.root and f.body == Value.qnil) return rt.raiseWith(rt.eFiberError, "uninitialized fiber");
        switch (mode) {
            .by_resume => {
                if (how != .value and f.status == .created) return rt.raiseWith(rt.eFiberError, "cannot raise exception on unborn fiber");
                if (f.status == .terminated) return rt.raiseWith(rt.eFiberError, "attempt to resume a terminated fiber");
                if (target.get() == me.get()) return rt.raiseWith(rt.eFiberError, "attempt to resume the current fiber");
                if (f.prev != Value.qnil) return rt.raiseWith(rt.eFiberError, "attempt to resume a resumed fiber (double resume)");
                if (f.resuming != Value.qnil) return rt.raiseWith(rt.eFiberError, "attempt to resume a resuming fiber");
                if (f.status != .created and !f.yielding) return rt.raiseWith(rt.eFiberError, "attempt to resume a transferring fiber");
            },
            .by_transfer => {
                if (target.get() == me.get()) return pack(argv.get());
                if (f.resuming != Value.qnil) return rt.raiseWith(rt.eFiberError, "attempt to transfer to a resuming fiber");
                if (f.yielding) return rt.raiseWith(rt.eFiberError, "attempt to transfer to a yielding fiber");
            },
        }
        if (f.thread != rt.current_thread) return rt.raiseWith(rt.eFiberError, "fiber called across threads");
        if (f.status == .terminated) return rt.raiseWith(rt.eFiberError, "dead fiber called");

        if (f.status == .created) {
            const s = try newState(rt);
            f = target.get().cast(Self);
            f.state = s;
            ts.transfer = argv.get();
        } else if (how == .value) {
            ts.transfer = pack(argv.get());
        } else {
            ts.transfer = argv.get();
            ts.transfer_error = error.RubyException;
        }
        if (mode == .by_resume) {
            f.yielding = false;
            rt.heap.writeRef(target.get(), &f.prev, me.get());
            rt.heap.writeRef(me.get(), &me.get().cast(Self).resuming, target.get());
        }
        return switchTo(rt, ts, target.get());
    }

    /// Collects once when the stacks can't be mapped, since dead fibers may hold them.
    fn newState(rt: *Runtime) Error!*FiberState {
        const pool = &rt.scheduler.pool;
        return pool.acquire(rt, rt.mem, rt.scheduler.fiber_stacks, fiberEntry) catch {
            rt.gcForStacks();
            return pool.acquire(rt, rt.mem, rt.scheduler.fiber_stacks, fiberEntry) catch
                rt.raiseWith(rt.eFiberError, "can't allocate fiber stack");
        };
    }

    /// `Primitive.rb_fiber_yield(value)`.
    pub fn yieldPrimitive(rt: *Runtime, value: Value) Error!Value {
        const ts = currentThreadState(rt);
        if (ts.fiber_obj == Value.absent) return rt.raiseWith(rt.eFiberError, "attempt to yield on a not resumed fiber");
        const me = ts.fiber_obj.cast(Self);
        const prev = me.prev;
        if (prev == Value.qnil) return rt.raiseWith(rt.eFiberError, "attempt to yield on a not resumed fiber");
        me.prev = .qnil;
        me.yielding = true;
        prev.cast(Self).resuming = .qnil;
        ts.transfer = value;
        return switchTo(rt, ts, prev);
    }

    /// What `resume` hands a fiber waiting in `Fiber.yield`.
    fn pack(args: Value) Value {
        const items = args.cast(RArray).slice();
        return switch (items.len) {
            0 => .qnil,
            1 => items[0],
            else => args,
        };
    }

    /// Run `target` on this thread, with `ts.transfer` (and `ts.transfer_error`) as
    /// what it receives. Returns what is handed back once something switches here again.
    fn switchTo(rt: *Runtime, ts: *ThreadState, target: Value) Error!Value {
        const from = ts.fiber;
        const from_obj = ts.fiber_obj;
        const t = target.cast(Self);
        const to = if (t.root) ts.root_fiber else t.state.?;

        from.on_cpu = false;
        if (from_obj != Value.absent) {
            const f = from_obj.cast(Self);
            if (f.status != .terminated) {
                f.status = .suspended;
                // Its EC changed while it ran and is reached only through this cell
                // from now on, so a generational collector has to rescan the cell.
                rt.heap.writeRef(from_obj, &f.body, f.body);
            }
        } else if (ts.root_fiber_obj != Value.absent) {
            ts.root_fiber_obj.cast(Self).status = .suspended;
        }

        t.status = .resumed;
        ts.fiber = to;
        ts.fiber_obj = if (t.root) Value.absent else target;
        to.on_cpu = true;
        ts.vm.ec = &to.ec;
        coroutine.transfer(&from.context, &to.context);
        return switchedIn(rt, ts);
    }

    /// Back on `me` after a switch: take what was handed over.
    fn switchedIn(rt: *Runtime, ts: *ThreadState) Error!Value {
        if (ts.dead_fiber) |d| {
            ts.dead_fiber = null;
            rt.scheduler.pool.release(d);
        }
        const v = ts.transfer;
        ts.transfer = Value.absent;
        if (ts.transfer_error) |e| {
            ts.transfer_error = null;
            if (e == error.RubyException) rt.ec().errinfo = v;
            return e;
        }
        return v;
    }

    /// Where a fiber's coroutine starts: run its body, then hand the outcome to the
    /// fiber that resumed it, for good.
    fn fiberEntry(_: *coroutine.Context, self_ctx: *coroutine.Context) callconv(.c) noreturn {
        const s: *FiberState = @fieldParentPtr("context", self_ctx);
        const rt = s.rt;
        const ts = currentThreadState(rt);
        rt.ec().errinfo = .qnil;
        if (runBody(rt, ts)) |r| {
            ts.transfer = r;
        } else |e| if (e == error.RubyException and rt.ec().errinfo.classOf() == rt.cThreadKill and ts.fiber_obj.cast(Self).killed) {
            ts.transfer = .qnil;
        } else {
            // A break or return only targets frames on its own fiber: a block reaches
            // another fiber as a Proc, and making one moves every env it can reach to
            // the heap, which no frame here matches.
            std.debug.assert(e != error.RubyException or rt.ec().errinfo.classOf() != rt.cThrowData);
            ts.transfer_error = e;
            ts.transfer = if (e == error.RubyException) rt.ec().errinfo else .qnil;
        }

        const me = ts.fiber_obj.cast(Self);
        me.status = .terminated;
        me.state = null;
        // Freed by whoever runs next, once this stack is not in use.
        ts.dead_fiber = s;
        // Back to the fiber that resumed it, or, after a transfer, to the end of the
        // chain of resumes that starts at the root fiber.
        var back = me.prev;
        if (back == Value.qnil) {
            back = ts.root_fiber_obj;
            while (back.cast(Self).resuming != Value.qnil) back = back.cast(Self).resuming;
        } else {
            me.prev = .qnil;
            back.cast(Self).resuming = .qnil;
        }
        _ = switchTo(rt, ts, back) catch {};
        unreachable;
    }

    fn runBody(rt: *Runtime, ts: *ThreadState) Error!Value {
        const args = ts.transfer;
        ts.transfer = Value.absent;
        return rt.vm.callBlock(ts.fiber_obj.cast(Self).body, &.{args});
    }
};

const testing = std.testing;
const Process = @import("process.zig").Process;

fn expectInspect(expected: []const u8, code: []const u8) !void {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    const result = try vm.evalString(mem, code);
    try testing.expectEqualStrings(expected, result.cast(@import("string.zig").RString).slice());
}

test "resume and Fiber.yield pass values both ways" {
    try expectInspect("[3, :x, nil, [[3, 4], :done]]",
        \\f = Fiber.new do |a, b|
        \\  x = Fiber.yield a + b
        \\  y = Fiber.yield x
        \\  z = Fiber.yield y
        \\  [z, :done]
        \\end
        \\[f.resume(1, 2), f.resume(:x), f.resume, f.resume(3, 4)].inspect
    );
}

test "Fiber.yield with several values returns them as an Array" {
    try expectInspect("[[1, 2], nil]", "[Fiber.new { Fiber.yield 1, 2 }.resume, Fiber.new { Fiber.yield }.resume].inspect");
}

test "an exception raised in a fiber comes out of resume and ends the fiber" {
    try expectInspect("[\"boom\", false]",
        \\f = Fiber.new { raise ArgumentError, "boom" }
        \\msg = begin; f.resume; rescue ArgumentError => e; e.message; end
        \\[msg, f.alive?].inspect
    );
}

test "resuming in the wrong state raises FiberError" {
    try expectInspect(
        \\["attempt to resume a terminated fiber", "attempt to yield on a not resumed fiber", "attempt to resume the current fiber", "attempt to resume a resumed fiber (double resume)"]
    ,
        \\def err; yield; rescue FiberError => e; e.message; end
        \\done = Fiber.new {}
        \\done.resume
        \\outer = nil
        \\[
        \\  err { done.resume },
        \\  err { Fiber.yield },
        \\  Fiber.new { err { Fiber.current.resume } }.resume,
        \\  (outer = Fiber.new { Fiber.new { err { outer.resume } }.resume }).resume,
        \\].inspect
    );
}

test "a fiber can't be resumed from another thread" {
    try expectInspect("\"fiber called across threads\"",
        \\f = Thread.new { Fiber.new { 1 } }.value
        \\begin; f.resume; rescue FiberError => e; e.message.inspect; end
    );
}

test "fibers nest, each yielding to the fiber that resumed it" {
    try expectInspect("[:inner1, :outer1, :inner_done, :outer_done]",
        \\log = []
        \\outer = Fiber.new do
        \\  inner = Fiber.new { Fiber.yield :inner1; :inner_done }
        \\  log << inner.resume
        \\  Fiber.yield :outer1
        \\  log << inner.resume
        \\  :outer_done
        \\end
        \\log << outer.resume
        \\log << outer.resume
        \\log.inspect
    );
}

test "$! is per fiber across a yield" {
    try expectInspect("[\"keep\", \"nil\"]",
        \\begin
        \\  raise "keep"
        \\rescue
        \\  f = Fiber.new { begin; raise "other"; rescue; end; Fiber.yield; $!.inspect }
        \\  f.resume
        \\  [$!.message, f.resume].inspect
        \\end
    );
}

test "a suspended fiber's locals survive collections" {
    try expectInspect("[\"a0b\", \"a1b\", \"a2b\"]",
        \\fs = Array.new(3) { |i| Fiber.new { s = "a#{i}"; Fiber.yield; GC.start; s + "b" } }
        \\fs.each(&:resume)
        \\GC.start
        \\fs.map(&:resume).inspect
    );
}

test "abandoned suspended fibers are collected" {
    try expectInspect("2000",
        \\i = 0
        \\while i < 2000
        \\  Fiber.new { s = "x" * 10; Fiber.yield; s }.resume
        \\  i += 1
        \\end
        \\GC.start
        \\i.inspect
    );
}

test "a fiber parked on IO lets other threads run" {
    try expectInspect("[:other, \"hello\"]",
        \\log = []
        \\r, w = IO.pipe
        \\reader = Thread.new { Fiber.new { r.read }.resume }
        \\Thread.pass
        \\Thread.new { log << :other }.join
        \\w.write "hello"
        \\w.close
        \\log << reader.value
        \\log.inspect
    );
}

test "Thread#kill reaches a thread while it runs a fiber" {
    try expectInspect("[false, :after]",
        \\q = Thread::Mutex.new
        \\t = Thread.new { Fiber.new { sleep }.resume; :not_reached }
        \\Thread.pass
        \\t.kill
        \\t.join
        \\[t.alive?, :after].inspect
    );
}

test "a fiber that suspends with young objects keeps them through nursery collections" {
    // Needs a generational collector: a collection while the fiber runs clears its
    // cell's remembered bit, so only the barrier at switch-out gets it rescanned.
    if (@import("build_options").gc_backend != .mmtk) return error.SkipZigTest;
    try expectInspect(":ok",
        \\def churn n
        \\  i = 0
        \\  while i < n
        \\    x = "garbage" * 3
        \\    i += 1
        \\  end
        \\end
        \\f = Fiber.new do
        \\  round = 0
        \\  while true
        \\    churn 700_000
        \\    a = "r#{round}"
        \\    b = [a, a + "!"]
        \\    Fiber.yield
        \\    raise "corrupt: #{b.inspect}" unless b[0] == "r#{round}" && b[1] == b[0] + "!"
        \\    round += 1
        \\  end
        \\end
        \\f.resume
        \\GC.start
        \\5.times do
        \\  churn 700_000
        \\  f.resume
        \\end
        \\:ok.inspect
    );
}

test "a thread reusing a dead thread's stacks starts clean" {
    try expectInspect("[:caught, true]",
        \\o = Object.new
        \\def o.hash = (sleep; 1)
        \\t = Thread.new { catch(:tag) { [o].hash } }
        \\Thread.pass
        \\t.kill
        \\t.join
        \\a = []
        \\a << a
        \\Thread.new { [catch(:tag) { throw :tag, :caught }, a.hash == a.hash] }.value.inspect
    );
}

test "break and return can't leave a fiber for a frame outside it" {
    try expectInspect(
        \\[[LocalJumpError, "break from proc-closure"], [:fell_through, [LocalJumpError, "unexpected return"]], [:ok, 3], [LocalJumpError, "unexpected return"], [[LocalJumpError, "unexpected return"], [:ensure]]]
    ,
        \\def try
        \\  [:ok, yield]
        \\rescue Exception => e
        \\  [e.class, e.message]
        \\end
        \\def ret_home
        \\  pr = proc { return 42 }
        \\  [:fell_through, try { Fiber.new { pr.call }.resume }]
        \\end
        \\def ensure_order
        \\  log = []
        \\  pr = proc { begin; return 1; ensure; log << :ensure; end }
        \\  [try { Fiber.new { pr.call }.resume }, log]
        \\end
        \\pr = proc { break 1 }
        \\[
        \\  try { Fiber.new { pr.call }.resume },
        \\  ret_home,
        \\  try { Fiber.new { [3].each { |y| break y } }.resume },
        \\  try { Fiber.new { return 5 }.resume },
        \\  ensure_order,
        \\].inspect
    );
}

test "a yield inside a fiber runs the method's block, which can't break or return across" {
    try expectInspect(
        \\[11, [21, 21], [LocalJumpError, "break from proc-closure"], [LocalJumpError, "unexpected return"], 5, [UncaughtThrowError, "uncaught throw :t"]]
    ,
        \\def try
        \\  yield
        \\rescue Exception => e
        \\  [e.class, e.message]
        \\end
        \\def viaf = Fiber.new { yield }.resume
        \\def m2
        \\  y = 20
        \\  [viaf { y += 1; y }, y]
        \\end
        \\def m4
        \\  viaf { return 6 }
        \\  :fell
        \\end
        \\x = 10
        \\[
        \\  viaf { x + 1 },
        \\  m2,
        \\  try { viaf { break 3 } },
        \\  try { m4 },
        \\  viaf { next 5 },
        \\  try { catch(:t) { Fiber.new { throw :t, 7 }.resume } },
        \\].inspect
    );
}

test "deep native re-entry inside a fiber raises SystemStackError before its C stack runs out" {
    try expectInspect("[SystemStackError, \"x\"]",
        \\class W
        \\  def initialize n = 0; @n = n; end
        \\  def inspect = @n == 0 ? "x" : format("%p", W.new(@n - 1))
        \\end
        \\deep = Fiber.new do
        \\  W.new(100_000).inspect
        \\rescue SystemStackError => e
        \\  e.class
        \\end.resume
        \\[deep, Fiber.new { W.new(1).inspect }.resume].inspect
    );
}

test "Fiber#raise raises at the fiber's Fiber.yield" {
    try expectInspect(
        \\[1, 2, [ArgumentError, "boom"], [FiberError, "cannot raise exception on unborn fiber"], [RuntimeError, "uncaught", false], [RuntimeError, "self"], [IndexError, "IndexError"]]
    ,
        \\def try
        \\  yield
        \\rescue Exception => e
        \\  [e.class, e.message]
        \\end
        \\caught = nil
        \\f = Fiber.new do
        \\  begin
        \\    Fiber.yield 1
        \\  rescue => e
        \\    caught = [e.class, e.message]
        \\    Fiber.yield 2
        \\  end
        \\end
        \\g = Fiber.new { Fiber.yield }
        \\g.resume
        \\k = Fiber.new { Fiber.yield }
        \\k.resume
        \\[
        \\  f.resume,
        \\  f.raise(ArgumentError, "boom"),
        \\  caught,
        \\  try { Fiber.new {}.raise "x" },
        \\  try { g.raise(RuntimeError.new("uncaught")) } + [g.alive?],
        \\  try { Fiber.current.raise "self" },
        \\  try { k.raise(IndexError) },
        \\].inspect
    );
}

test "Fiber#kill unwinds the fiber through its ensures, past any rescue" {
    try expectInspect(
        \\[true, false, [:ensure], false, nil, false, nil]
    ,
        \\log = []
        \\f = Fiber.new do
        \\  begin
        \\    Fiber.yield
        \\  rescue Exception
        \\    log << :rescued
        \\  ensure
        \\    log << :ensure
        \\  end
        \\  log << :after
        \\end
        \\f.resume
        \\killed = f.kill.equal?(f)
        \\me = Fiber.new { Fiber.current.kill; :not_reached }
        \\[killed, f.alive?, log, Fiber.new { :x }.kill.alive?, me.resume, me.alive?,
        \\ Thread.new { Fiber.current.kill; :x }.value].inspect
    );
}

test "Fiber#backtrace lists a suspended fiber's frames" {
    try expectInspect("[[], true, true, []]",
        \\def deep = Fiber.yield
        \\f = Fiber.new { deep }
        \\before = f.backtrace
        \\f.resume
        \\bt = f.backtrace
        \\done = Fiber.new {}
        \\done.resume
        \\[before, bt.any? { |l| l.include?("deep") }, f.backtrace(1).size == bt.size - 1, done.backtrace].inspect
    );
}

test "Fiber#transfer passes control around without making the target return" {
    try expectInspect(
        \\[:ping_done, ["ping0", "pong", "ping1", "pong", "ping2", "pong"], [1, 2], [:manager_got, 10], [:worker_got, :back]]
    ,
        \\log = []
        \\ping = Fiber.new { |pong| 3.times { |i| log << "ping#{i}"; pong = pong.transfer(Fiber.current) }; :ping_done }
        \\pong = Fiber.new { |pi| loop { log << "pong"; pi = pi.transfer(Fiber.current) } }
        \\out = [ping.transfer(pong), log, Fiber.current.transfer(1, 2)]
        \\manager = nil
        \\worker = Fiber.new { |x| [:worker_got, manager.transfer(x * 2)] }
        \\manager = Fiber.new { out << [:manager_got, worker.transfer(5)]; worker.transfer(:back) }
        \\out << manager.transfer
        \\out.inspect
    );
}

test "a transferred fiber can't be resumed or yield, and a resumed one can't be transferred to" {
    try expectInspect(
        \\["attempt to yield on a not resumed fiber", "attempt to transfer to a yielding fiber", "attempt to transfer to a resuming fiber", "dead fiber called", :from_d, "attempt to resume a transferring fiber", :d_end]
    ,
        \\def err = yield rescue $!.message
        \\root = Fiber.current
        \\a = Fiber.new { Fiber.yield }
        \\a.resume
        \\outer = nil
        \\inner = Fiber.new { err { outer.transfer } }
        \\outer = Fiber.new { inner.resume }
        \\b = Fiber.new {}
        \\b.transfer
        \\d = Fiber.new { root.transfer(:from_d); :d_end }
        \\[
        \\  err { Fiber.new { Fiber.yield }.transfer },
        \\  err { a.transfer },
        \\  outer.resume,
        \\  err { b.transfer },
        \\  d.transfer,
        \\  err { d.resume },
        \\  d.transfer,
        \\].inspect
    );
}

test "Fiber#raise and #kill reach a fiber that transferred away" {
    try expectInspect("[[:caught, \"zap\"], false, :ensure]",
        \\root = Fiber.current
        \\e = Fiber.new { begin; root.transfer; rescue => x; [:caught, x.message]; end }
        \\e.transfer
        \\log = []
        \\f = Fiber.new { begin; root.transfer; ensure; log << :ensure; end }
        \\f.transfer
        \\[e.raise(RuntimeError, "zap"), f.kill.alive?, log[0]].inspect
    );
}

test "Thread#[] is per fiber, and thread variables are per thread" {
    try expectInspect("[[nil, 2, 2], 1, 9, false, [:a], 5, [], false]",
        \\t = Thread.current
        \\t[:a] = 1
        \\t.thread_variable_set(:tv, 9)
        \\th = Thread.new { sleep }
        \\Thread.pass
        \\th[:z] = 5
        \\th.kill
        \\th.join
        \\t.thread_variable_set(:gone, 1)
        \\t.thread_variable_set(:gone, nil)
        \\[
        \\  Fiber.new { [t[:a], (t[:a] = 2), t[:a]] }.resume,
        \\  t[:a],
        \\  Fiber.new { t.thread_variable_get(:tv) }.resume,
        \\  Fiber.new { t.key?(:a) }.resume,
        \\  t.keys,
        \\  th[:z],
        \\  Thread.new { Thread.current.thread_variables }.value,
        \\  t.thread_variable?(:gone),
        \\].inspect
    );
}

test "Fiber storage is inherited as a copy by new fibers and threads" {
    try expectInspect("[10, [10, 11], 10, nil, [nil, 1], 10, 10, {q: [1, 2]}, true, nil]",
        \\Fiber[:x] = 10
        \\h = {q: [1]}
        \\out = [
        \\  Fiber[:x],
        \\  Fiber.new { [Fiber[:x], (Fiber["x"] = 11)] }.resume,
        \\  Fiber[:x],
        \\  Fiber.new(storage: nil) { Fiber[:x] }.resume,
        \\  Fiber.new(storage: {y: 1}) { [Fiber[:x], Fiber[:y]] }.resume,
        \\  Fiber.new(storage: true) { Fiber[:x] }.resume,
        \\  Thread.new { Fiber[:x] }.value,
        \\]
        \\Fiber.current.storage = h
        \\shared = Fiber.new { Fiber[:q] << 2; Fiber[:q].equal?(h[:q]) }.resume
        \\out << h << shared
        \\Fiber[:q] = nil
        \\out << Fiber.current.storage[:q]
        \\out.inspect
    );
}

test "Fiber storage refuses bad keys, bad hashes and other fibers" {
    try expectInspect(
        \\["1 is not a symbol nor a string", "storage must be a hash", "wrong argument type String (expected Symbol)", "storage must not be frozen", "Fiber storage can only be accessed from the Fiber it belongs to"]
    ,
        \\def err = yield rescue $!.message
        \\f = Fiber.new { Fiber.yield }
        \\f.resume
        \\[
        \\  err { Fiber[1] },
        \\  err { Fiber.new(storage: 5) {} },
        \\  err { Fiber.new(storage: {"a" => 1}) {} },
        \\  err { Fiber.new(storage: {}.freeze) {} },
        \\  err { f.storage },
        \\].inspect
    );
}

test "a Mutex belongs to the fiber that locked it" {
    try expectInspect(
        \\[true, "deadlock; lock already owned by another fiber belonging to the same thread", "Attempt to unlock a mutex which is locked by another thread/fiber", false, :unlocked, true, false, true]
    ,
        \\def err = yield rescue $!.message
        \\m = Thread::Mutex.new
        \\f = Fiber.new { m.lock; Fiber.yield m.owned?; m.unlock; :unlocked }
        \\out = [f.resume, err { m.lock }, err { m.unlock }, m.owned?, f.resume]
        \\# A fiber that ends holding it leaves it locked; its thread ending lets it go.
        \\held = Thread::Mutex.new
        \\Fiber.new { held.lock }.resume
        \\out << held.locked?
        \\m2 = Thread.new { m2 = Thread::Mutex.new; Fiber.new { m2.lock }.resume; m2 }.value
        \\out << m2.locked?
        \\# Another thread waits for a fiber's lock as usual.
        \\m3 = Thread::Mutex.new
        \\holder = Fiber.new { m3.lock; Fiber.yield; m3.unlock }
        \\holder.resume
        \\th = Thread.new { m3.lock; m3.owned? }
        \\Thread.pass
        \\holder.resume
        \\out << th.value
        \\out.inspect
    );
}
