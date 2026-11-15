const std = @import("std");
const Io = std.Io;
const Runtime = @import("runtime.zig").Runtime;

/// Where a parked Ractor stopped, for the conservative C-stack scan.
pub const Parked = union(enum) {
    running,
    /// At a safepoint on the running fiber's stack, with the stack pointer there.
    fiber: usize,
    /// In the scheduler, or not started: every fiber's stack pointer is saved in
    /// its context.
    scheduler,
};

pub const Barrier = struct {
    mutex: Io.Mutex = .init,
    /// Signalled when a Ractor parks, and broadcast when the world restarts.
    cond: Io.Condition = .init,
    running: u32 = 0,
    stopped: bool = false,

    pub fn park(self: *Barrier, rt: *Runtime, where: Parked) void {
        std.debug.assert(where != .running);
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        std.debug.assert(rt.parked == .running);
        rt.parked = where;
        self.running -= 1;
        self.cond.broadcast(rt.io);
    }

    pub fn unpark(self: *Barrier, rt: *Runtime) void {
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        std.debug.assert(rt.parked != .running);
        while (self.stopped) self.cond.waitUncancelable(rt.io, &self.mutex);
        rt.parked = .running;
        self.running += 1;
    }

    /// Park and unpark at once: lets a pending stop through.
    pub fn safepoint(self: *Barrier, rt: *Runtime) void {
        self.park(rt, .{ .fiber = @frameAddress() });
        self.unpark(rt);
    }

    /// Returns once every other Ractor is parked. `rt` must be running.
    pub fn stop(self: *Barrier, rt: *Runtime) void {
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        std.debug.assert(!self.stopped);
        self.stopLocked(rt);
    }

    /// For MMTk's `block_for_gc`, which every Ractor that wanted the collection
    /// reaches: the first stops the world and returns true; the rest find it
    /// stopping and return false without waiting.
    pub fn stopForGc(self: *Barrier, rt: *Runtime) bool {
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        if (self.stopped) return false;
        self.stopLocked(rt);
        return true;
    }

    fn stopLocked(self: *Barrier, rt: *Runtime) void {
        std.debug.assert(rt.parked == .running);
        self.stopped = true;
        for (rt.shared.ractors.items) |r| {
            if (r != rt) r.requestSafepoint();
        }
        while (self.running > 1) self.cond.waitUncancelable(rt.io, &self.mutex);
    }

    pub fn restart(self: *Barrier, rt: *Runtime) void {
        self.mutex.lockUncancelable(rt.io);
        defer self.mutex.unlock(rt.io);
        std.debug.assert(self.stopped);
        self.stopped = false;
        for (rt.shared.ractors.items) |r| r.clearSafepoint();
        self.cond.broadcast(rt.io);
    }
};

const testing = std.testing;
const Value = @import("value.zig").Value;

const Worker = struct {
    rt: *Runtime,
    work: @import("handle.zig").Ref,
    call: @import("symbol.zig").SymbolId,
    result: anyerror!Value = Value.qnil,

    fn run(self: *Worker) void {
        const b = &self.rt.shared.barrier;
        b.unpark(self.rt);
        defer b.park(self.rt, .scheduler);
        self.rt.adoptThread();
        self.result = self.rt.dispatch(self.call, self.work.get(), &.{Value.fromInt(400)});
    }
};

test "two Ractors on two OS threads allocate and collect at the same time" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const main = proc.runtime();

    // Interning and ivars aren't safe across threads yet, so the work only allocates.
    const src =
        \\->(n) do
        \\  a = []
        \\  n.times do |i|
        \\    a << [i, i.to_s * 3]
        \\    GC.start if i % 40 == 0
        \\  end
        \\  a.all? { |i, s| s == i.to_s * 3 } && a.size == n
        \\end
    ;
    const scope = main.newScope();
    defer scope.release();
    const work = scope.holdRef(try proc.evalString(mem, src));
    const call = try main.intern("call");

    const rt2 = try Runtime.initRactor(main);
    const scope2 = rt2.newScope();
    defer scope2.release();
    var worker: Worker = .{ .rt = rt2, .work = scope2.holdRef(work.get()), .call = call };

    const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    const mine = main.dispatch(call, work.get(), &.{Value.fromInt(400)});
    // Joining blocks this thread, so it parks for it.
    main.shared.barrier.park(main, .{ .fiber = @frameAddress() });
    thread.join();
    main.shared.barrier.unpark(main);

    try testing.expectEqual(Value.qtrue, try mine);
    try testing.expectEqual(Value.qtrue, try worker.result);
}
