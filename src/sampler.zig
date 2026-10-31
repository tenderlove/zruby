// Sampler can get all stack traces for all threads. It's used by the profiler.
const std = @import("std");
const interp = @import("backends/vm/interpreter.zig");
const StackFrame = interp.StackFrame;
const FrameInfo = interp.FrameInfo;
const Scheduler = @import("scheduler.zig").Scheduler;
const ThreadState = @import("thread.zig").ThreadState;

var gc_active = std.atomic.Value(bool).init(false);
var sampling = std.atomic.Value(bool).init(false);

pub const GcLog = struct {
    mem: std.mem.Allocator,
    pauses: std.ArrayList(Pause) = .empty,
    current: Pause = .{},

    pub const Pause = struct {
        start_ns: u64 = 0,
        traced_ns: ?u64 = null,
        end_ns: u64 = 0,
        major: ?bool = null,
        reason: GcReason = .allocation,
    };

    pub fn deinit(self: *GcLog) void {
        self.pauses.deinit(self.mem);
    }
};

var gc_log = std.atomic.Value(?*GcLog).init(null);

pub const GcReason = enum(u8) {
    allocation,
    requested,
    fd_pressure,
    stack_pressure,

    pub fn label(r: GcReason) []const u8 {
        return switch (r) {
            .allocation => "allocation",
            .requested => "GC.start",
            .fd_pressure => "out of file descriptors",
            .stack_pressure => "out of fiber stacks",
        };
    }
};

var next_reason = std.atomic.Value(GcReason).init(.allocation);

pub fn saveGcReason(reason: GcReason) void {
    next_reason.store(reason, .seq_cst);
}

pub fn logGc(log: ?*GcLog) void {
    gc_log.store(log, .seq_cst);
}

pub fn gcBegin() void {
    const reason = next_reason.swap(.allocation, .seq_cst);
    if (gc_log.load(.acquire)) |log| log.current = .{ .start_ns = monotonicNs(), .reason = reason };
    gc_active.store(true, .seq_cst);
    while (sampling.load(.seq_cst)) std.atomic.spinLoopHint();
}

/// Tracing is done: what is live is known, and the rest of the pause is release.
pub fn gcTraced(major: bool) void {
    if (gc_log.load(.acquire)) |log| {
        log.current.traced_ns = monotonicNs();
        log.current.major = major;
    }
}

pub fn gcEnd() void {
    gc_active.store(false, .seq_cst);
    if (gc_log.load(.acquire)) |log| {
        log.current.end_ns = monotonicNs();
        // A pause the log has no room for is lost; the samples still show it.
        log.pauses.append(log.mem, log.current) catch {};
    }
}

export fn zruby_gc_traced(major: bool) callconv(.c) void {
    gcTraced(major);
}

export fn zruby_gc_begin() callconv(.c) void {
    gcBegin();
}

export fn zruby_gc_end() callconv(.c) void {
    gcEnd();
}

/// One thread's part of a snapshot: `frames[start..][0..len]`, innermost first.
pub const ThreadSample = struct {
    serial: u32,
    status: ThreadState.Status,
    start: u32,
    len: u32,
    /// The record ran out of room (`truncated`) or met a frame it could not trust
    /// (`corrupt`); either way the frames it has are the innermost ones.
    record: @FieldType(interp.StackRecord, "status"),
};

/// The memory a sample writes into, allocated before the interpreter is interrupted.
pub const StackBuffer = struct {
    threads: []ThreadSample,
    frames: []FrameInfo,
    scratch: []StackFrame,

    pub fn init(mem: std.mem.Allocator, max_threads: usize, max_frames: usize) !StackBuffer {
        const threads = try mem.alloc(ThreadSample, max_threads);
        errdefer mem.free(threads);
        const frames = try mem.alloc(FrameInfo, max_frames);
        errdefer mem.free(frames);
        return .{ .threads = threads, .frames = frames, .scratch = try mem.alloc(StackFrame, max_frames) };
    }

    pub fn deinit(self: *StackBuffer, mem: std.mem.Allocator) void {
        mem.free(self.threads);
        mem.free(self.frames);
        mem.free(self.scratch);
    }
};

pub const Snapshot = struct {
    state: State,
    threads: []const ThreadSample = &.{},
    frames: []const FrameInfo = &.{},
    dropped_threads: u32 = 0,

    pub const State = enum {
        ok,
        gc,
    };
};

/// The OS thread `capture` interrupts. Taken with `current` on the interpreter thread.
pub const Target = struct {
    thread: std.c.pthread_t,

    pub fn current() Target {
        return .{ .thread = std.c.pthread_self() };
    }
};

pub const Error = error{ SignalFailed, NoAnswer };

/// A capture handed to the `SIGPROF` handler. Whoever takes it out of `pending` owns
/// it: the handler, to fill it in, or `capture`, giving up on a signal that never came.
const Request = struct {
    sched: *Scheduler,
    buf: *StackBuffer,
    result: Snapshot = undefined,
    done: std.atomic.Value(bool) = .init(false),
};

var pending = std.atomic.Value(?*Request).init(null);
var handler_installed = std.atomic.Value(bool).init(false);

/// How long `capture` waits for the handler before taking the request back.
const answer_timeout_ns = 100 * std.time.ns_per_ms;

fn installHandler() void {
    if (handler_installed.swap(true, .acq_rel)) return;
    const act: std.posix.Sigaction = .{
        .handler = .{ .sigaction = handleProf },
        .mask = std.posix.sigemptyset(),
        // Interrupted `read`s and `write`s resume on their own; `kevent` and `epoll_wait` never do,
        // and the reactor already treats `EINTR` as a wakeup with nothing ready.
        .flags = std.posix.SA.SIGINFO | std.posix.SA.RESTART,
    };
    std.posix.sigaction(.PROF, &act, null);
}

// Runs on the interpreter thread, at whatever instruction it was on: the thread is
// stopped for exactly as long as this takes. `copy` neither allocates nor locks, which
// is what makes it safe here.
fn handleProf(_: std.posix.SIG, _: *const std.posix.siginfo_t, _: ?*anyopaque) callconv(.c) void {
    const req = pending.swap(null, .acq_rel) orelse return;
    req.result = copy(req.sched, req.buf);
    req.done.store(true, .release);
}

/// Interrupt `target` with `SIGPROF` and have it copy every thread `sched` knows of
/// into `buf`. Call from any OS thread but `target`'s own, one capture at a time per
/// process (the handler is process-wide).
pub fn capture(sched: *Scheduler, target: Target, buf: *StackBuffer) Error!Snapshot {
    installHandler();

    sampling.store(true, .seq_cst);
    defer sampling.store(false, .seq_cst);
    if (gc_active.load(.seq_cst)) return .{ .state = .gc };

    var req: Request = .{ .sched = sched, .buf = buf };
    pending.store(&req, .release);
    if (std.c.pthread_kill(target.thread, .PROF) != 0) {
        if (pending.cmpxchgStrong(&req, null, .acq_rel, .acquire) == null) return error.SignalFailed;
    }

    const started = monotonicNs();
    var spins: u32 = 0;
    while (!req.done.load(.acquire)) : (spins +%= 1) {
        std.atomic.spinLoopHint();
        if (spins % 1024 != 0 or monotonicNs() - started < answer_timeout_ns) continue;
        // Taking it back fails only if the handler already has it, and then it is
        // about to finish, so keep waiting.
        if (pending.cmpxchgStrong(&req, null, .acq_rel, .acquire) == null) return error.NoAnswer;
    }
    return req.result;
}

fn copy(sched: *Scheduler, buf: *StackBuffer) Snapshot {
    var nthreads: usize = 0;
    var nframes: usize = 0;
    var dropped: u32 = 0;
    var it = sched.iterator();
    while (it.next()) |ts| {
        if (ts.status == .finished) continue;
        if (nthreads == buf.threads.len) {
            dropped += 1;
            continue;
        }
        const rec = ts.ec().recordStack(buf.scratch[nframes..]);
        for (buf.scratch[nframes..][0..rec.len], buf.frames[nframes..][0..rec.len]) |f, *info| {
            info.* = interp.frameInfo(f);
        }
        buf.threads[nthreads] = .{
            .serial = ts.serial,
            .status = ts.status,
            .start = @intCast(nframes),
            .len = @intCast(rec.len),
            .record = rec.status,
        };
        nthreads += 1;
        nframes += rec.len;
    }
    return .{
        .state = .ok,
        .threads = buf.threads[0..nthreads],
        .frames = buf.frames[0..nframes],
        .dropped_threads = dropped,
    };
}

fn monotonicNs() u64 {
    var ts: std.c.timespec = undefined;
    std.debug.assert(std.c.clock_gettime(.MONOTONIC, &ts) == 0);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

const testing = std.testing;
const Process = @import("process.zig").Process;
const SymbolId = @import("symbol.zig").SymbolId;

fn hasFrame(frames: []const FrameInfo, name: SymbolId) bool {
    for (frames) |f| if (f.name == name) return true;
    return false;
}

test "captureStacks interrupts a running interpreter and copies every thread's stack" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    // Interned up front: the sampler thread may not read the symbol table while Ruby runs.
    const Watch = struct {
        proc: *Process,
        buf: StackBuffer,
        spin: SymbolId,
        outer: SymbolId,
        deep: SymbolId,
        read: SymbolId,
        stop: std.atomic.Value(bool) = .init(false),
        ok: usize = 0,
        gc: usize = 0,
        saw_running: bool = false,
        saw_parked: bool = false,

        fn run(self: *@This()) void {
            while (!self.stop.load(.acquire)) {
                const snap = self.proc.captureStacks(&self.buf) catch return;
                switch (snap.state) {
                    .gc => self.gc += 1,
                    .ok => {
                        self.ok += 1;
                        for (snap.threads) |t| {
                            const frames = snap.frames[t.start..][0..t.len];
                            if (t.serial == 0 and hasFrame(frames, self.spin) and hasFrame(frames, self.outer))
                                self.saw_running = true;
                            if (t.serial == 1 and t.status == .io_wait and frames.len > 0 and
                                frames[0].name == self.read and hasFrame(frames, self.deep))
                                self.saw_parked = true;
                        }
                    },
                }
                _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 100_000 }, null);
            }
        }
    };
    var watch: Watch = .{
        .proc = proc,
        .buf = try StackBuffer.init(mem, 8, 256),
        .spin = try proc.intern("spin"),
        .outer = try proc.intern("outer"),
        .deep = try proc.intern("deep"),
        .read = try proc.intern("read"),
    };
    defer watch.buf.deinit(mem);

    const thread = try std.Thread.spawn(.{}, Watch.run, .{&watch});
    // Allocates in the loop, so samples also race collections. Under gc-stress every
    // allocation collects, so far fewer iterations take as long.
    const iterations = if (@import("build_options").gc_stress) "20_000" else "300_000";
    _ = try proc.evalString(mem,
        \\def deep(n, r) = n == 0 ? r.read : deep(n - 1, r)
        \\def spin
        \\  i = 0
        \\  s = nil
        \\  while i < 
    ++ iterations ++ "\n" ++
        \\    s = "x" + "y"
        \\    GC.start if i % 1_000 == 0
        \\    i += 1
        \\  end
        \\end
        \\def outer = spin
        \\r, w = IO.pipe
        \\t = Thread.new { deep(2, r) }
        \\Thread.pass
        \\outer
        \\w.write "x"
        \\w.close
        \\t.join
    );
    watch.stop.store(true, .release);
    thread.join();

    try testing.expect(watch.ok > 0);
    try testing.expect(watch.saw_running);
    try testing.expect(watch.saw_parked);
}
