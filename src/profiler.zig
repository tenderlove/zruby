const std = @import("std");
const Runtime = @import("runtime.zig").Runtime;
const Value = @import("value.zig").Value;
const RtError = @import("runtime.zig").Error;
const sampler = @import("sampler.zig");
const ThreadState = @import("thread.zig").ThreadState;
const ExecutionContext = @import("backends/vm/interpreter.zig").ExecutionContext;
const SymbolId = @import("symbol.zig").SymbolId;
const version = @import("version.zig");

pub const Options = struct {
    interval_ns: u64 = std.time.ns_per_ms,
    max_frames: usize = 4096,
    max_threads: usize = 256,
};

const Func = struct { name: SymbolId, path: ?SymbolId };
const Frame = struct { func: u32, line: ?i32 };
const Stack = struct { prefix: ?u32, frame: u32 };

fn Interned(comptime T: type) type {
    return struct {
        index: std.AutoHashMapUnmanaged(T, u32) = .empty,
        items: std.ArrayList(T) = .empty,

        fn intern(self: *@This(), mem: std.mem.Allocator, item: T) !u32 {
            const slot = try self.index.getOrPut(mem, item);
            if (!slot.found_existing) {
                slot.value_ptr.* = @intCast(self.items.items.len);
                try self.items.append(mem, item);
            }
            return slot.value_ptr.*;
        }

        fn deinit(self: *@This(), mem: std.mem.Allocator) void {
            self.index.deinit(mem);
            self.items.deinit(mem);
        }
    };
}

const ThreadSamples = struct {
    /// Null for a thread with no frames yet (spawned, not run).
    stack: std.ArrayList(?u32) = .empty,
    time_ns: std.ArrayList(u64) = .empty,
    status: std.ArrayList(ThreadState.Status) = .empty,

    fn deinit(self: *ThreadSamples, mem: std.mem.Allocator) void {
        self.stack.deinit(mem);
        self.time_ns.deinit(mem);
        self.status.deinit(mem);
    }
};

/// A green thread's scheduling transition, in the terms of CRuby's
/// `RUBY_INTERNAL_THREAD_EVENT_*` hooks, recorded as it happens. `status` is where a
/// `suspended` thread went. A preempted thread goes straight to `ready`.
pub const ThreadEvent = struct {
    time_ns: u64,
    serial: u32,
    kind: Kind,
    status: ThreadState.Status = .running,

    pub const Kind = enum(u8) { started, ready, resumed, suspended, exited };
};

/// An Onigmo call that held the OS thread for at least one sample interval, so no
/// other green thread could run.
pub const RegexpMatch = struct {
    start_ns: u64,
    end_ns: u64,
    serial: u32,
    /// The pattern's source, owned by the profiler.
    source: []const u8,
    subject_len: usize,
};

pub const Profiler = struct {
    mem: std.mem.Allocator,
    rt: *Runtime,
    target: sampler.Target,
    options: Options,
    owner: Owner,
    buf: sampler.StackBuffer,
    thread: ?std.Thread = null,
    stop_requested: std.atomic.Value(bool) = .init(false),
    /// Set if the sampler thread gave up early (out of memory, or the OS refused to
    /// signal the interpreter).
    failed: ?anyerror = null,

    start_wall_ns: i128 = 0,
    start_ns: u64 = 0,
    stop_ns: u64 = 0,

    funcs: Interned(Func) = .{},
    frames: Interned(Frame) = .{},
    stacks: Interned(Stack) = .{},
    threads: std.array_hash_map.Auto(u32, ThreadSamples) = .empty,
    /// When a sample found a collection running and walked nothing.
    gc_time_ns: std.ArrayList(u64) = .empty,
    gc_log: sampler.GcLog,
    /// Samples dropped because the interpreter did not answer the signal in time.
    dropped_samples: u64 = 0,
    thread_events: std.ArrayList(ThreadEvent) = .empty,
    regexp_matches: std.ArrayList(RegexpMatch) = .empty,
    dropped_events: u64 = 0,

    pub const Owner = enum { cli, ruby };

    /// Profile `rt`, whose Ruby runs on `target`. `mem` is used from the sampler
    /// thread, so it must be thread-safe.
    pub fn init(mem: std.mem.Allocator, rt: *Runtime, target: sampler.Target, owner: Owner, options: Options) !*Profiler {
        const self = try mem.create(Profiler);
        errdefer mem.destroy(self);
        self.* = .{
            .mem = mem,
            .rt = rt,
            .target = target,
            .options = options,
            .owner = owner,
            .buf = try sampler.StackBuffer.init(mem, options.max_threads, options.max_frames),
            .gc_log = .{ .mem = mem },
        };
        return self;
    }

    pub fn deinit(self: *Profiler) void {
        std.debug.assert(self.thread == null);
        const mem = self.mem;
        self.buf.deinit(mem);
        self.funcs.deinit(mem);
        self.frames.deinit(mem);
        self.stacks.deinit(mem);
        for (self.threads.values()) |*t| t.deinit(mem);
        self.threads.deinit(mem);
        self.gc_time_ns.deinit(mem);
        self.gc_log.deinit();
        self.thread_events.deinit(mem);
        for (self.regexp_matches.items) |m| mem.free(m.source);
        self.regexp_matches.deinit(mem);
        mem.destroy(self);
    }

    /// Start sampling and make this `rt`'s running profiler.
    pub fn start(self: *Profiler) !void {
        std.debug.assert(self.thread == null and self.rt.profiler == null);
        if (self.rt.shared.profiler.cmpxchgStrong(null, self, .acq_rel, .acquire) != null) {
            return error.ProfilerAlreadyRunning;
        }
        errdefer _ = self.rt.shared.profiler.cmpxchgStrong(self, null, .acq_rel, .monotonic);
        self.start_wall_ns = wallNs();
        self.start_ns = monotonicNs();
        // Whatever pc a thread published last is stale until its loop starts again.
        // Clear it and open each thread's first interval before the sampler thread
        // can send its first signal.
        var threads = self.rt.scheduler.iterator();
        while (threads.next()) |t| {
            t.ec().pc = ExecutionContext.no_pc;
            switch (t.status) {
                .running => self.record(t.serial, .resumed, .running),
                .runnable => self.record(t.serial, .ready, .runnable),
                .blocked, .sleeping, .io_wait => self.record(t.serial, .suspended, t.status),
                .finished => {},
            }
        }
        sampler.logGc(&self.gc_log);
        errdefer sampler.logGc(null);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        self.rt.profiler = self;
    }

    /// A new thread, runnable but not yet run.
    pub fn threadStarted(self: *Profiler, serial: u32) void {
        // Clock needs to be the same
        const now = monotonicNs();
        self.recordAt(now, serial, .started, .runnable);
        self.recordAt(now, serial, .ready, .runnable);
    }

    /// `ThreadState.setStatus` reports here. A thread that goes straight from running to
    /// runnable was preempted or passed; its `ready` ends the running interval.
    pub fn threadStatusChange(self: *Profiler, serial: u32, _: ThreadState.Status, to: ThreadState.Status) void {
        switch (to) {
            .runnable => self.record(serial, .ready, .runnable),
            .running => self.record(serial, .resumed, .running),
            .blocked, .sleeping, .io_wait => self.record(serial, .suspended, to),
            .finished => self.record(serial, .exited, .finished),
        }
    }

    fn record(self: *Profiler, serial: u32, kind: ThreadEvent.Kind, status: ThreadState.Status) void {
        self.recordAt(monotonicNs(), serial, kind, status);
    }

    fn recordAt(self: *Profiler, time_ns: u64, serial: u32, kind: ThreadEvent.Kind, status: ThreadState.Status) void {
        self.thread_events.append(self.mem, .{
            .time_ns = time_ns,
            .serial = serial,
            .kind = kind,
            .status = status,
        }) catch {
            self.dropped_events += 1;
        };
    }

    /// An Onigmo call on thread `serial` that began at `start_ns` just returned.
    pub fn regexpMatch(self: *Profiler, serial: u32, start_ns: u64, source: []const u8, subject_len: usize) void {
        const end_ns = monotonicNs();
        if (end_ns -| start_ns < self.options.interval_ns) return;
        const copy = self.mem.dupe(u8, source) catch {
            self.dropped_events += 1;
            return;
        };
        self.regexp_matches.append(self.mem, .{
            .start_ns = start_ns,
            .end_ns = end_ns,
            .serial = serial,
            .source = copy,
            .subject_len = subject_len,
        }) catch {
            self.mem.free(copy);
            self.dropped_events += 1;
        };
    }

    /// Stop sampling and wait for the sampler thread. The tables are then the caller's.
    pub fn stop(self: *Profiler) void {
        const thread = self.thread orelse return;
        if (self.rt.profiler == self) self.rt.profiler = null;
        self.stop_requested.store(true, .release);
        const park = self.rt.parked == .running;
        if (park) self.rt.shared.barrier.park(self.rt, .{ .fiber = @frameAddress() });
        thread.join();
        if (park) self.rt.shared.barrier.unpark(self.rt);
        self.thread = null;
        self.stop_ns = monotonicNs();
        sampler.logGc(null);
        _ = self.rt.shared.profiler.cmpxchgStrong(self, null, .acq_rel, .monotonic);
    }

    fn run(self: *Profiler) void {
        var next = monotonicNs();
        while (!self.stop_requested.load(.acquire)) {
            self.sample() catch |err| {
                self.failed = err;
                return;
            };
            next += self.options.interval_ns;
            const now = monotonicNs();
            // Fell behind (a long pause, a slow sample): skip ahead rather than burst.
            if (next <= now) {
                next = now;
                continue;
            }
            const wait = next - now;
            _ = std.c.nanosleep(&.{
                .sec = @intCast(wait / std.time.ns_per_s),
                .nsec = @intCast(wait % std.time.ns_per_s),
            }, null);
        }
    }

    fn sample(self: *Profiler) !void {
        const snap = sampler.capture(&self.rt.scheduler, self.target, &self.buf) catch |err| switch (err) {
            error.NoAnswer => {
                self.dropped_samples += 1;
                return;
            },
            else => return err,
        };
        const at = monotonicNs() - self.start_ns;
        switch (snap.state) {
            .gc => return self.gc_time_ns.append(self.mem, at),
            .ok => {},
        }
        for (snap.threads) |t| {
            const frames = snap.frames[t.start..][0..t.len];
            // Built root first, so a stack's prefix is the stack of its caller.
            var stack: ?u32 = null;
            var i = frames.len;
            while (i > 0) {
                i -= 1;
                const f = frames[i];
                const func = try self.funcs.intern(self.mem, .{ .name = f.name, .path = f.path });
                const frame = try self.frames.intern(self.mem, .{ .func = func, .line = f.line });
                stack = try self.stacks.intern(self.mem, .{ .prefix = stack, .frame = frame });
            }
            const slot = try self.threads.getOrPut(self.mem, t.serial);
            if (!slot.found_existing) slot.value_ptr.* = .{};
            try slot.value_ptr.stack.append(self.mem, stack);
            try slot.value_ptr.time_ns.append(self.mem, at);
            try slot.value_ptr.status.append(self.mem, t.status);
        }
    }

    pub fn writeTop(self: *Profiler, w: *std.Io.Writer, limit: usize) !void {
        std.debug.assert(self.thread == null);
        const mem = self.mem;
        const nfuncs = self.funcs.items.items.len;

        const self_counts = try mem.alloc(u64, nfuncs);
        defer mem.free(self_counts);
        @memset(self_counts, 0);
        const total_counts = try mem.alloc(u64, nfuncs);
        defer mem.free(total_counts);
        @memset(total_counts, 0);
        // The sample a func was last counted in, so recursion counts once toward total.
        const seen = try mem.alloc(u64, nfuncs);
        defer mem.free(seen);
        @memset(seen, std.math.maxInt(u64));

        var sample_id: u64 = 0;
        for (self.threads.values()) |t| {
            for (t.stack.items, t.status.items) |leaf, status| {
                if (status != .running) continue;
                const top = leaf orelse continue;
                self_counts[self.frames.items.items[self.stacks.items.items[top].frame].func] += 1;
                var at: ?u32 = top;
                while (at) |s| : (at = self.stacks.items.items[s].prefix) {
                    const func = self.frames.items.items[self.stacks.items.items[s].frame].func;
                    if (seen[func] == sample_id) continue;
                    seen[func] = sample_id;
                    total_counts[func] += 1;
                }
                sample_id += 1;
            }
        }
        const gc = self.gc_time_ns.items.len;
        const total = sample_id + gc;

        const Row = struct { func: ?u32, self: u64, total: u64 };
        var rows: std.ArrayList(Row) = .empty;
        defer rows.deinit(mem);
        for (self_counts, total_counts, 0..) |s, t, i| {
            if (t != 0) try rows.append(mem, .{ .func = @intCast(i), .self = s, .total = t });
        }
        if (gc != 0) try rows.append(mem, .{ .func = null, .self = gc, .total = gc });
        std.mem.sort(Row, rows.items, {}, struct {
            fn hotter(_: void, a: Row, b: Row) bool {
                return if (a.self != b.self) a.self > b.self else a.total > b.total;
            }
        }.hotter);
        const shown = rows.items[0..@min(limit, rows.items.len)];

        var paused_ns: u64 = 0;
        var majors: usize = 0;
        for (self.gc_log.pauses.items) |pause| {
            paused_ns += pause.end_ns - pause.start_ns;
            if (pause.major orelse false) majors += 1;
        }
        try w.print("{d} samples ({d} in GC) over {d:.1} ms, every {d} us; {d} collections ({d} major) paused {d:.1} ms\n", .{
            total,
            gc,
            nsToMs(self.stop_ns - self.start_ns),
            self.options.interval_ns / std.time.ns_per_us,
            self.gc_log.pauses.items.len,
            majors,
            nsToMs(paused_ns),
        });
        if (total == 0) return;

        var name_width: usize = "Method".len;
        for (shown) |r| name_width = @max(name_width, self.methodLabelLen(r.func));
        const bar_width = 20;

        try tableRule(w, name_width, bar_width);
        try w.print("| {s:>7} | {s:>6} | {s:>7} | ", .{ "Samples", "Self %", "Total %" });
        try w.splatByteAll(' ', bar_width);
        try w.writeAll(" | Method");
        try w.splatByteAll(' ', name_width - "Method".len);
        try w.writeAll(" |\n");
        try tableRule(w, name_width, bar_width);
        for (shown) |r| {
            const self_pct = 100.0 * @as(f64, @floatFromInt(r.self)) / @as(f64, @floatFromInt(total));
            const total_pct = 100.0 * @as(f64, @floatFromInt(r.total)) / @as(f64, @floatFromInt(total));
            const bar: usize = @intFromFloat(@round(self_pct * bar_width / 100.0));
            try w.print("| {d:>7} | {d:>6.1} | {d:>7.1} | ", .{ r.self, self_pct, total_pct });
            try w.splatByteAll('#', bar);
            try w.splatByteAll(' ', bar_width - bar);
            try w.writeAll(" | ");
            const len = try self.writeMethodLabel(w, r.func);
            try w.splatByteAll(' ', name_width - len);
            try w.writeAll(" |\n");
        }
        try tableRule(w, name_width, bar_width);
    }

    /// `name (file)`, with only the file's last component; natives are `name (native)`.
    fn writeMethodLabel(self: *Profiler, w: *std.Io.Writer, func: ?u32) !usize {
        const f = func orelse {
            try w.writeAll("(garbage collection)");
            return "(garbage collection)".len;
        };
        const fn_info = self.funcs.items.items[f];
        const name = self.rt.id2name(fn_info.name);
        const where = if (fn_info.path) |p| std.fs.path.basename(self.rt.id2name(p)) else "native";
        try w.print("{s} ({s})", .{ name, where });
        return name.len + where.len + 3;
    }

    fn methodLabelLen(self: *Profiler, func: ?u32) usize {
        const f = func orelse return "(garbage collection)".len;
        const fn_info = self.funcs.items.items[f];
        const where = if (fn_info.path) |p| std.fs.path.basename(self.rt.id2name(p)) else "native";
        return self.rt.id2name(fn_info.name).len + where.len + 3;
    }

    /// Write the profile in the Firefox Profiler's processed format, for
    /// https://profiler.firefox.com/. Resolves symbols, so call it on the interpreter
    /// thread (or once it has stopped running Ruby), after `stop`.
    pub fn writeJson(self: *Profiler, w: *std.Io.Writer) !void {
        std.debug.assert(self.thread == null);
        var t: Firefox = .{ .mem = self.mem };
        defer t.deinit();
        try t.build(self);
        try t.write(self, w);
    }
};

const Category = enum(u8) { other, ruby, kernel, cfunc, idle, stalled, gc, ready, waiting, regexp };

// `ready` and `waiting` colour the thread-state markers; samples keep using
// `stalled` and `idle`, which stay transparent so they don't paint the activity graph.
const category_colors = [_][]const u8{ "grey", "purple", "magenta", "yellow", "transparent", "transparent", "red", "orange", "blue", "green" };
const category_names = [_][]const u8{ "Other", "Ruby", "Kernel", "cfunc", "Idle", "Stalled", "GC", "Ready", "Waiting", "Regexp" };

/// What a green thread was doing when sampled, as the category its sample shows in.
/// Null keeps the category of the stack's own leaf frame.
fn statusCategory(status: ThreadState.Status) ?Category {
    return switch (status) {
        .running, .finished => null,
        .runnable => .stalled, // ready, waiting for its turn on the one OS thread
        .blocked, .io_wait, .sleeping => .idle, // joining another thread / parked on the reactor
    };
}

fn fileCategory(path: ?[]const u8) Category {
    const p = path orelse return .cfunc;
    return if (std.mem.startsWith(u8, p, "<internal:")) .kernel else .ruby;
}

const Firefox = struct {
    mem: std.mem.Allocator,
    strings: std.ArrayList([]const u8) = .empty,
    string_index: std.StringHashMapUnmanaged(u32) = .empty,

    func_name: std.ArrayList(u32) = .empty,
    func_file: std.ArrayList(?u32) = .empty,
    func_native: std.ArrayList(bool) = .empty,
    func_category: std.ArrayList(Category) = .empty,

    frame_func: std.ArrayList(u32) = .empty,
    frame_line: std.ArrayList(?i32) = .empty,
    frame_category: std.ArrayList(Category) = .empty,

    stack_prefix: std.ArrayList(?u32) = .empty,
    stack_frame: std.ArrayList(u32) = .empty,
    stack_category: std.ArrayList(Category) = .empty,

    recolored_frames: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    recolored_stacks: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    gc_stack: u32 = 0,
    native_impl: u32 = 0,
    gc_marker_name: u32 = 0,
    gc_trace_name: u32 = 0,
    gc_release_name: u32 = 0,
    regexp_marker_name: u32 = 0,
    origin_ns: u64 = 0,

    threads: std.ArrayList(Thread) = .empty,

    const Thread = struct {
        serial: u32,
        stack: std.ArrayList(?u32) = .empty,
        time_ms: std.ArrayList(f64) = .empty,
        gc_pauses: std.ArrayList(sampler.GcLog.Pause) = .empty,
        regexp_matches: std.ArrayList(RegexpMatch) = .empty,
        /// Its scheduling states, in time order, from `attachThreadEvents`.
        states: std.ArrayList(Marker) = .empty,
    };

    fn deinit(f: *Firefox) void {
        const mem = f.mem;
        inline for (.{ &f.strings, &f.func_name, &f.func_file, &f.func_native, &f.func_category, &f.frame_func, &f.frame_line, &f.frame_category, &f.stack_prefix, &f.stack_frame, &f.stack_category }) |list| list.deinit(mem);
        f.string_index.deinit(mem);
        f.recolored_frames.deinit(mem);
        f.recolored_stacks.deinit(mem);
        for (f.threads.items) |*t| {
            t.stack.deinit(mem);
            t.time_ms.deinit(mem);
            t.gc_pauses.deinit(mem);
            t.regexp_matches.deinit(mem);
            t.states.deinit(mem);
        }
        f.threads.deinit(mem);
    }

    fn intern(f: *Firefox, s: []const u8) !u32 {
        const slot = try f.string_index.getOrPut(f.mem, s);
        if (!slot.found_existing) {
            slot.value_ptr.* = @intCast(f.strings.items.len);
            try f.strings.append(f.mem, s);
        }
        return slot.value_ptr.*;
    }

    fn build(f: *Firefox, p: *Profiler) !void {
        const mem = f.mem;
        f.origin_ns = p.start_ns;
        for (p.funcs.items.items) |func| {
            const path = if (func.path) |id| p.rt.id2name(id) else null;
            try f.func_name.append(mem, try f.intern(p.rt.id2name(func.name)));
            try f.func_file.append(mem, if (path) |s| try f.intern(s) else null);
            try f.func_native.append(mem, path == null);
            try f.func_category.append(mem, fileCategory(path));
        }
        for (p.frames.items.items) |frame| {
            try f.frame_func.append(mem, frame.func);
            try f.frame_line.append(mem, frame.line);
            try f.frame_category.append(mem, f.func_category.items[frame.func]);
        }
        for (p.stacks.items.items) |stack| {
            try f.stack_prefix.append(mem, stack.prefix);
            try f.stack_frame.append(mem, stack.frame);
            try f.stack_category.append(mem, f.frame_category.items[stack.frame]);
        }

        try f.func_name.append(mem, try f.intern("(garbage collection)"));
        try f.func_file.append(mem, null);
        try f.func_native.append(mem, false);
        try f.func_category.append(mem, .gc);
        try f.frame_func.append(mem, @intCast(f.func_name.items.len - 1));
        try f.frame_line.append(mem, null);
        try f.frame_category.append(mem, .gc);
        try f.stack_prefix.append(mem, null);
        try f.stack_frame.append(mem, @intCast(f.frame_func.items.len - 1));
        try f.stack_category.append(mem, .gc);
        f.gc_stack = @intCast(f.stack_prefix.items.len - 1);
        f.native_impl = try f.intern("native");
        f.gc_marker_name = try f.intern("GC pause");
        f.gc_trace_name = try f.intern("GC trace");
        f.gc_release_name = try f.intern("GC release");
        f.regexp_marker_name = try f.intern("Regexp match");

        for (p.threads.keys(), p.threads.values()) |serial, samples| {
            var t: Thread = .{ .serial = serial };
            for (samples.stack.items, samples.status.items, samples.time_ns.items) |stack, status, ns| {
                const shown = if (stack) |s| (if (statusCategory(status)) |c| try f.recolored(s, c) else s) else null;
                try t.stack.append(mem, shown);
                try t.time_ms.append(mem, nsToMs(ns));
            }
            try f.threads.append(mem, t);
        }
        // Before `attachGcSamples`, which interleaves GC samples into the times that
        // `runningAt` reads statuses alongside.
        for (p.gc_log.pauses.items) |pause| {
            const owner = f.runningAt(p, nsToMs(pause.start_ns -| p.start_ns)) orelse try f.threadIndex(0);
            try f.threads.items[owner].gc_pauses.append(mem, pause);
        }
        try f.attachGcSamples(p);
        try f.attachThreadEvents(p);
        for (p.regexp_matches.items) |m| {
            try f.threads.items[try f.threadIndex(m.serial)].regexp_matches.append(mem, m);
        }
    }

    /// Turn each thread's event stream into state intervals: a `ready`, `resumed` or
    /// `suspended` event opens one that the next event closes, and the profile's end
    /// closes whatever is still open. `started` and `exited` are instants.
    fn attachThreadEvents(f: *Firefox, p: *Profiler) !void {
        const mem = f.mem;
        const stop = f.ms(p.stop_ns);
        var open: std.AutoHashMapUnmanaged(u32, usize) = .empty;
        defer open.deinit(mem);
        for (p.thread_events.items) |ev| {
            const at = f.ms(ev.time_ns);
            const ti = try f.threadIndex(ev.serial);
            const states = &f.threads.items[ti].states;
            if (open.fetchRemove(ev.serial)) |kv| states.items[kv.value].end = at;
            const name = try f.intern(stateName(ev));
            switch (ev.kind) {
                .started, .exited => try states.append(mem, .{ .name = name, .start = at, .end = null, .category = .other }),
                .ready, .resumed, .suspended => {
                    try states.append(mem, .{ .name = name, .start = at, .end = stop, .category = stateCategory(ev) });
                    try open.put(mem, ev.serial, states.items.len - 1);
                },
            }
        }
    }

    fn stateName(ev: ThreadEvent) []const u8 {
        return switch (ev.kind) {
            .started => "Started",
            .exited => "Exited",
            .ready => "Ready",
            .resumed => "Running",
            .suspended => switch (ev.status) {
                .blocked => "Blocked",
                .sleeping => "Sleeping",
                .io_wait => "IO wait",
                else => "Suspended",
            },
        };
    }

    fn stateCategory(ev: ThreadEvent) Category {
        return switch (ev.kind) {
            .ready => .ready,
            .resumed => .ruby,
            else => .waiting,
        };
    }

    fn recolored(f: *Firefox, stack: u32, category: Category) !u32 {
        const key = @as(u64, stack) * 16 + @backingInt(category);
        if (f.recolored_stacks.get(key)) |s| return s;

        const frame = f.stack_frame.items[stack];
        const frame_key = @as(u64, frame) * 16 + @backingInt(category);
        const new_frame = f.recolored_frames.get(frame_key) orelse nf: {
            try f.frame_func.append(f.mem, f.frame_func.items[frame]);
            try f.frame_line.append(f.mem, f.frame_line.items[frame]);
            try f.frame_category.append(f.mem, category);
            const nf: u32 = @intCast(f.frame_func.items.len - 1);
            try f.recolored_frames.put(f.mem, frame_key, nf);
            break :nf nf;
        };

        try f.stack_prefix.append(f.mem, f.stack_prefix.items[stack]);
        try f.stack_frame.append(f.mem, new_frame);
        try f.stack_category.append(f.mem, category);
        const s: u32 = @intCast(f.stack_prefix.items.len - 1);
        try f.recolored_stacks.put(f.mem, key, s);
        return s;
    }

    fn runningAt(f: *Firefox, p: *Profiler, time: f64) ?usize {
        var owner: ?usize = null;
        var latest: f64 = 0;
        for (f.threads.items[0..p.threads.count()], p.threads.values(), 0..) |t, s, i| {
            const after = std.sort.upperBound(f64, t.time_ms.items, time, struct {
                fn order(target: f64, item: f64) std.math.Order {
                    return std.math.order(target, item);
                }
            }.order);
            if (after == 0) continue;
            const at = after - 1;
            if (s.status.items[at] != .running) continue;
            if (owner == null or t.time_ms.items[at] > latest) {
                latest = t.time_ms.items[at];
                owner = i;
            }
        }
        return owner;
    }

    /// The output thread for `serial`, added if no sample ever caught it.
    fn threadIndex(f: *Firefox, serial: u32) !usize {
        for (f.threads.items, 0..) |t, i| {
            if (t.serial == serial) return i;
        }
        try f.threads.append(f.mem, .{ .serial = serial });
        return f.threads.items.len - 1;
    }

    fn attachGcSamples(f: *Firefox, p: *Profiler) !void {
        if (p.gc_time_ns.items.len == 0) return;
        const mem = f.mem;
        const samples = p.threads.values();
        const main = try f.threadIndex(0);

        const cursors = try mem.alloc(?usize, f.threads.items.len);
        defer mem.free(cursors);
        @memset(cursors, null);
        const extra = try mem.alloc(std.ArrayList(f64), f.threads.items.len);
        defer {
            for (extra) |*e| e.deinit(mem);
            mem.free(extra);
        }
        @memset(extra, .empty);

        for (p.gc_time_ns.items) |ns| {
            const time = nsToMs(ns);
            var owner: ?usize = null;
            var latest: f64 = 0;
            for (f.threads.items[0..samples.len], samples, 0..) |t, s, i| {
                var c = cursors[i];
                while (true) {
                    const next = if (c) |x| x + 1 else 0;
                    if (next >= t.time_ms.items.len or t.time_ms.items[next] > time) break;
                    c = next;
                }
                cursors[i] = c;
                const at = c orelse continue;
                if (s.status.items[at] != .running) continue;
                if (owner == null or t.time_ms.items[at] > latest) {
                    latest = t.time_ms.items[at];
                    owner = i;
                }
            }
            try extra[owner orelse main].append(mem, time);
        }

        for (f.threads.items, extra) |*t, gc| {
            if (gc.items.len == 0) continue;
            var stacks: std.ArrayList(?u32) = .empty;
            errdefer stacks.deinit(mem);
            var times: std.ArrayList(f64) = .empty;
            errdefer times.deinit(mem);
            var a: usize = 0;
            var b: usize = 0;
            while (a < t.time_ms.items.len or b < gc.items.len) {
                if (b == gc.items.len or (a < t.time_ms.items.len and t.time_ms.items[a] <= gc.items[b])) {
                    try times.append(mem, t.time_ms.items[a]);
                    try stacks.append(mem, t.stack.items[a]);
                    a += 1;
                } else {
                    try times.append(mem, gc.items[b]);
                    try stacks.append(mem, f.gc_stack);
                    b += 1;
                }
            }
            t.stack.deinit(mem);
            t.time_ms.deinit(mem);
            t.stack = stacks;
            t.time_ms = times;
        }
    }

    fn write(f: *Firefox, p: *Profiler, w: *std.Io.Writer) !void {
        const duration = nsToMs(p.stop_ns - p.start_ns);
        const start = @as(f64, @floatFromInt(p.start_wall_ns)) / std.time.ns_per_ms;

        var jw: std.json.Stringify = .{ .writer = w };
        try jw.beginObject();

        try jw.objectField("meta");
        try jw.beginObject();
        try jw.objectField("interval");
        try jw.write(nsToMs(p.options.interval_ns));
        try jw.objectField("startTime");
        try jw.write(start);
        try jw.objectField("endTime");
        try jw.write(start + duration);
        try jw.objectField("processType");
        try jw.write(0);
        try jw.objectField("product");
        try jw.print("\"ZRuby {s}\"", .{version.ruby_version});
        try jw.objectField("stackwalk");
        try jw.write(1);
        try jw.objectField("version");
        try jw.write(28);
        try jw.objectField("preprocessedProfileVersion");
        try jw.write(48);
        try jw.objectField("symbolicated");
        try jw.write(true);
        try jw.objectField("markerSchema");
        try jw.beginArray();
        try jw.write(.{
            .name = "GC_PAUSE",
            .display = .{ "marker-chart", "marker-table", "timeline-overview" },
            .tooltipLabel = "{marker.name} ({marker.data.kind}, {marker.data.reason})",
            .data = .{
                .{ .label = "Description", .value = "Every thread is stopped while the collector runs" },
                .{ .key = "kind", .label = "Kind", .format = "string" },
                .{ .key = "reason", .label = "Reason", .format = "string" },
            },
        });
        try jw.write(.{
            .name = "GC_PHASE",
            .display = .{ "marker-chart", "marker-table" },
            .tooltipLabel = "{marker.name}",
            .data = .{.{ .label = "Description", .value = "Trace finds what is live; release reclaims the rest" }},
        });
        try jw.write(.{
            .name = "THREAD_STATE",
            .display = .{ "marker-chart", "marker-table", "timeline-overview" },
            .tooltipLabel = "{marker.name}",
            .data = .{.{ .label = "Description", .value = "Ready is runnable but waiting for the OS thread; Blocked, Sleeping and IO wait are parked until woken" }},
        });
        try jw.write(.{
            .name = "REGEXP_MATCH",
            .display = .{ "marker-chart", "marker-table", "timeline-overview" },
            .tooltipLabel = "{marker.name} /{marker.data.pattern}/",
            .data = .{
                .{ .label = "Description", .value = "No other thread in this Ractor runs during a match" },
                .{ .key = "pattern", .label = "Pattern", .format = "string" },
                .{ .key = "bytes", .label = "Subject bytes", .format = "integer" },
            },
        });
        try jw.endArray();
        try jw.objectField("sampleUnits");
        try jw.write(.{ .time = "ms", .eventDelay = "ms", .threadCPUDelta = "µs" });
        try jw.objectField("categories");
        try jw.beginArray();
        for (category_names, category_colors) |name, color| {
            try jw.write(.{ .name = name, .color = color, .subcategories = .{"Other"} });
        }
        try jw.endArray();
        try jw.objectField("sourceCodeIsNotOnSearchfox");
        try jw.write(true);
        try jw.objectField("initialVisibleThreads");
        try jw.beginArray();
        for (0..f.threads.items.len) |i| try jw.write(i);
        try jw.endArray();
        try jw.objectField("initialSelectedThreads");
        try jw.beginArray();
        for (f.threads.items, 0..) |t, i| {
            if (t.serial == 0) try jw.write(i);
        }
        try jw.endArray();
        try jw.endObject();

        try jw.objectField("libs");
        try jw.write(empty);
        try jw.objectField("counters");
        try jw.write(empty);

        try jw.objectField("threads");
        try jw.beginArray();
        for (f.threads.items) |t| try f.writeThread(&jw, t, duration);
        try jw.endArray();

        try jw.endObject();
    }

    const Marker = struct {
        name: u32,
        start: f64,
        /// Null for an instant.
        end: ?f64,
        category: Category,
        /// Set on a GC pause marker; a phase or a thread state has none.
        pause: ?sampler.GcLog.Pause = null,
        regexp: ?RegexpMatch = null,

        fn before(_: void, a: Marker, b: Marker) bool {
            return a.start < b.start;
        }
    };

    /// The thread's states, then each GC pause with its trace and release phases when
    /// the collector reported where one ends and the other begins, in time order.
    fn writeMarkers(f: *Firefox, jw: *std.json.Stringify, t: Thread) !void {
        var markers: std.ArrayList(Marker) = .empty;
        defer markers.deinit(f.mem);
        try markers.appendSlice(f.mem, t.states.items);
        for (t.gc_pauses.items) |pause| {
            const start = f.ms(pause.start_ns);
            const end = f.ms(pause.end_ns);
            try markers.append(f.mem, .{ .name = f.gc_marker_name, .start = start, .end = end, .category = .gc, .pause = pause });
            if (pause.traced_ns) |traced_ns| {
                const traced = f.ms(traced_ns);
                try markers.append(f.mem, .{ .name = f.gc_trace_name, .start = start, .end = traced, .category = .gc });
                try markers.append(f.mem, .{ .name = f.gc_release_name, .start = traced, .end = end, .category = .gc });
            }
        }
        for (t.regexp_matches.items) |m| {
            try markers.append(f.mem, .{ .name = f.regexp_marker_name, .start = f.ms(m.start_ns), .end = f.ms(m.end_ns), .category = .regexp, .regexp = m });
        }
        std.mem.sort(Marker, markers.items, {}, Marker.before);

        try jw.beginObject();
        try jw.objectField("data");
        try jw.beginArray();
        for (markers.items) |m| {
            if (m.regexp) |re| {
                const pattern = if (std.unicode.utf8ValidateSlice(re.source)) re.source else "(not UTF-8)";
                try jw.write(.{ .type = "REGEXP_MATCH", .pattern = pattern, .bytes = re.subject_len });
            } else if (m.pause) |pause| {
                const kind = if (pause.major) |major| (if (major) "major" else "minor") else "unknown";
                try jw.write(.{ .type = "GC_PAUSE", .kind = kind, .reason = pause.reason.label() });
            } else if (m.category == .gc) {
                try jw.write(.{ .type = "GC_PHASE" });
            } else {
                try jw.write(.{ .type = "THREAD_STATE" });
            }
        }
        try jw.endArray();
        try jw.objectField("name");
        try jw.beginArray();
        for (markers.items) |m| try jw.write(m.name);
        try jw.endArray();
        try jw.objectField("startTime");
        try jw.beginArray();
        for (markers.items) |m| try jw.write(m.start);
        try jw.endArray();
        try jw.objectField("endTime");
        try jw.beginArray();
        for (markers.items) |m| try jw.write(m.end);
        try jw.endArray();
        try jw.objectField("phase");
        try jw.beginArray();
        for (markers.items) |m| try jw.write(if (m.end == null) marker_instant else marker_interval);
        try jw.endArray();
        try jw.objectField("category");
        try jw.beginArray();
        for (markers.items) |m| try jw.write(@backingInt(m.category));
        try jw.endArray();
        try jw.objectField("length");
        try jw.write(markers.items.len);
        try jw.endObject();
    }

    fn ms(f: *Firefox, ns: u64) f64 {
        return nsToMs(ns -| f.origin_ns);
    }

    fn writeThread(f: *Firefox, jw: *std.json.Stringify, t: Thread, duration: f64) !void {
        const nsamples = t.stack.items.len;
        const nstacks = f.stack_frame.items.len;
        const nframes = f.frame_func.items.len;
        const nfuncs = f.func_name.items.len;

        try jw.beginObject();
        try jw.objectField("name");
        if (t.serial == 0) try jw.write("main") else try jw.print("\"Thread {d}\"", .{t.serial});
        try jw.objectField("processName");
        try jw.write("zruby");
        try jw.objectField("isMainThread");
        try jw.write(t.serial == 0);
        try jw.objectField("processStartupTime");
        try jw.write(0);
        try jw.objectField("processShutdownTime");
        try jw.write(duration);
        try jw.objectField("registerTime");
        try jw.write(0);
        try jw.objectField("unregisterTime");
        try jw.write(duration);
        try jw.objectField("pausedRanges");
        try jw.write(empty);
        try jw.objectField("pid");
        try jw.print("\"{d}\"", .{std.c.getpid()});
        try jw.objectField("tid");
        try jw.write(t.serial);

        try jw.objectField("samples");
        try jw.beginObject();
        try jw.objectField("stack");
        try jw.write(t.stack.items);
        try jw.objectField("time");
        try jw.write(t.time_ms.items);
        try jw.objectField("weight");
        try repeat(jw, nsamples, 1);
        try jw.objectField("weightType");
        try jw.write("samples");
        try jw.objectField("length");
        try jw.write(nsamples);
        try jw.endObject();

        try jw.objectField("stackTable");
        try jw.beginObject();
        try jw.objectField("frame");
        try jw.write(f.stack_frame.items);
        try jw.objectField("category");
        try writeCategories(jw, f.stack_category.items);
        try jw.objectField("subcategory");
        try repeat(jw, nstacks, 0);
        try jw.objectField("prefix");
        try jw.write(f.stack_prefix.items);
        try jw.objectField("length");
        try jw.write(nstacks);
        try jw.endObject();

        try jw.objectField("frameTable");
        try jw.beginObject();
        try jw.objectField("address");
        try repeat(jw, nframes, -1);
        try jw.objectField("inlineDepth");
        try repeat(jw, nframes, 0);
        try jw.objectField("category");
        try writeCategories(jw, f.frame_category.items);
        try jw.objectField("subcategory");
        try repeat(jw, nframes, 0);
        try jw.objectField("func");
        try jw.write(f.frame_func.items);
        try jw.objectField("nativeSymbol");
        try repeat(jw, nframes, null);
        try jw.objectField("innerWindowID");
        try repeat(jw, nframes, null);
        try jw.objectField("implementation");
        try jw.beginArray();
        for (f.frame_func.items) |func| try jw.write(if (f.func_native.items[func]) f.native_impl else null);
        try jw.endArray();
        try jw.objectField("line");
        try jw.write(f.frame_line.items);
        try jw.objectField("column");
        try repeat(jw, nframes, null);
        try jw.objectField("length");
        try jw.write(nframes);
        try jw.endObject();

        try jw.objectField("funcTable");
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(f.func_name.items);
        try jw.objectField("isJS");
        try jw.beginArray();
        for (f.func_native.items) |native| try jw.write(!native);
        try jw.endArray();
        try jw.objectField("relevantForJS");
        try jw.beginArray();
        for (f.func_native.items) |native| try jw.write(!native);
        try jw.endArray();
        try jw.objectField("resource");
        try repeat(jw, nfuncs, -1);
        try jw.objectField("fileName");
        try jw.write(f.func_file.items);
        try jw.objectField("lineNumber");
        try repeat(jw, nfuncs, null);
        try jw.objectField("columnNumber");
        try repeat(jw, nfuncs, null);
        try jw.objectField("length");
        try jw.write(nfuncs);
        try jw.endObject();

        try jw.objectField("nativeSymbols");
        try jw.beginObject();
        try jw.endObject();
        try jw.objectField("resourceTable");
        try jw.write(.{ .length = 0, .lib = empty, .name = empty, .host = empty, .type = empty });
        try jw.objectField("markers");
        try f.writeMarkers(jw, t);
        try jw.objectField("stringArray");
        try jw.write(f.strings.items);
        try jw.endObject();
    }
};

fn tableRule(w: *std.Io.Writer, name_width: usize, bar_width: usize) !void {
    try w.writeAll("+---------+--------+---------+");
    try w.splatByteAll('-', bar_width + 2);
    try w.writeAll("+");
    try w.splatByteAll('-', name_width + 2);
    try w.writeAll("+\n");
}

/// An empty JSON array. (An empty `[]const u8` would write `""`.)
const empty: []const u32 = &.{};

const marker_instant: u8 = 0;
const marker_interval: u8 = 1;

fn writeCategories(jw: *std.json.Stringify, cats: []const Category) !void {
    try jw.beginArray();
    for (cats) |c| try jw.write(@backingInt(c));
    try jw.endArray();
}

fn repeat(jw: *std.json.Stringify, n: usize, value: anytype) !void {
    try jw.beginArray();
    for (0..n) |_| try jw.write(value);
    try jw.endArray();
}

fn nsToMs(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

fn monotonicNs() u64 {
    var ts: std.c.timespec = undefined;
    std.debug.assert(std.c.clock_gettime(.MONOTONIC, &ts) == 0);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

fn wallNs() i128 {
    var ts: std.c.timespec = undefined;
    std.debug.assert(std.c.clock_gettime(.REALTIME, &ts) == 0);
    return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
}

/// `ZRuby::Profiler.start`'s Primitive (`args = { interval_us }`).
pub fn primitiveStart(rt: *Runtime, interval: Value) RtError!Value {
    if (rt.shared.profiler.load(.acquire) != null) return rt.raiseWith(rt.eRuntimeError, "the profiler is already running");
    if (!interval.isFixnum() or interval.toInt() <= 0) {
        return rt.raiseWith(rt.eArgumentError, "interval must be a positive Integer of microseconds");
    }
    // Runs on the interpreter thread, which is what the sampler interrupts.
    const profiler = try Profiler.init(rt.mem, rt, sampler.Target.current(), .ruby, .{
        .interval_ns = @as(u64, @intCast(interval.toInt())) * std.time.ns_per_us,
    });
    profiler.start() catch |err| {
        profiler.deinit();
        return switch (err) {
            error.ProfilerAlreadyRunning => rt.raiseWith(rt.eRuntimeError, "the profiler is already running"),
            else => rt.raiseWith(rt.eRuntimeError, "could not start the profiler thread"),
        };
    };
    return Value.qnil;
}

/// `ZRuby::Profiler.stop`'s Primitive: stop the profiler `start` began and return
/// its profile as a JSON String.
pub fn primitiveStop(rt: *Runtime) RtError!Value {
    const profiler = rt.profiler orelse {
        if (rt.shared.profiler.load(.acquire) != null) {
            return rt.raiseWith(rt.eRuntimeError, "the profiler was started by another Ractor");
        }
        return rt.raiseWith(rt.eRuntimeError, "the profiler is not running");
    };
    if (profiler.owner != .ruby) {
        return rt.raiseWith(rt.eRuntimeError, "the profiler was started by `zruby profile`, not ZRuby::Profiler");
    }
    profiler.stop();
    defer profiler.deinit();

    var out: std.Io.Writer.Allocating = .init(rt.mem);
    defer out.deinit();
    profiler.writeJson(&out.writer) catch return error.OutOfMemory;
    return rt.newString(out.written());
}

const testing = std.testing;
const Process = @import("process.zig").Process;
const RString = @import("string.zig").RString;

test "ZRuby::Profiler.run returns a Firefox profile whose samples resolve to the running methods" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    const json = try proc.evalString(mem,
        \\def spin
        \\  i = 0
        \\  i += 1 while i < 5_000_000
        \\end
        \\def outer = spin
        \\ZRuby::Profiler.run(interval: 200) { outer }
    );

    const Profile = struct {
        meta: struct { version: u32, categories: []const struct { name: []const u8 } },
        threads: []const struct {
            name: []const u8,
            isMainThread: bool,
            stringArray: []const []const u8,
            funcTable: struct { name: []const u32, length: usize },
            frameTable: struct { func: []const u32, category: []const u32, length: usize },
            stackTable: struct { prefix: []const ?u32, frame: []const u32, length: usize },
            samples: struct { stack: []const ?u32, time: []const f64, length: usize },
        },
    };
    const parsed = try std.json.parseFromSlice(Profile, mem, json.cast(RString).slice(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const p = parsed.value;

    try testing.expectEqual(28, p.meta.version);
    try testing.expectEqualStrings("Ruby", p.meta.categories[@backingInt(Category.ruby)].name);
    try testing.expectEqual(1, p.threads.len);
    const main = p.threads[0];
    try testing.expect(main.isMainThread);
    try testing.expectEqualStrings("main", main.name);
    try testing.expectEqual(main.samples.length, main.samples.stack.len);
    try testing.expectEqual(main.samples.length, main.samples.time.len);
    try testing.expectEqual(main.frameTable.length, main.frameTable.category.len);

    // Some sample's stack, walked leaf to root, goes through `spin` called from `outer`.
    var found = false;
    for (main.samples.stack) |leaf| {
        var names: [64][]const u8 = undefined;
        var n: usize = 0;
        var at = leaf;
        while (at) |s| : (at = main.stackTable.prefix[s]) {
            const func = main.frameTable.func[main.stackTable.frame[s]];
            names[n] = main.stringArray[main.funcTable.name[func]];
            n += 1;
        }
        for (0..n -| 1) |i| {
            if (std.mem.eql(u8, names[i], "spin") and std.mem.eql(u8, names[i + 1], "outer")) found = true;
        }
    }
    try testing.expect(found);
}

test "writeTop ranks methods by self samples, counting only running threads" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    _ = try proc.evalString(mem,
        \\def spin
        \\  i = 0
        \\  i += 1 while i < 5_000_000
        \\end
        \\def outer = spin
    );
    const profiler = try Profiler.init(mem, proc.vm.rt, sampler.Target.current(), .cli, .{ .interval_ns = 200 * std.time.ns_per_us });
    defer profiler.deinit();
    try profiler.start();
    // A thread parked on a pipe the whole time: sampled, but never counted as hot.
    _ = try proc.evalString(mem,
        \\r, w = IO.pipe
        \\t = Thread.new { r.read }
        \\Thread.pass
        \\outer
        \\w.close
        \\t.join
    );
    profiler.stop();

    var out: std.Io.Writer.Allocating = .init(mem);
    defer out.deinit();
    try profiler.writeTop(&out.writer, 20);
    const text = out.written();

    // The first row under the header is the hottest method, and `outer` is in the
    // table as its caller.
    var lines = std.mem.splitScalar(u8, text, '\n');
    const header = lines.next().?;
    for (0..3) |_| _ = lines.next();
    // Under `-Dgc-stress` the collector outranks everything, so its row may come first.
    var hottest = std.mem.trimStart(u8, lines.next().?["|".len..], " 0123456789|.#");
    if (std.mem.startsWith(u8, hottest, "(garbage collection)")) {
        hottest = std.mem.trimStart(u8, lines.next().?["|".len..], " 0123456789|.#");
    }
    try testing.expect(std.mem.startsWith(u8, hottest, "spin ("));
    try testing.expect(std.mem.indexOf(u8, text, "outer (") != null);

    // The parked reader was sampled every time main was, but none of those samples
    // count: the table's total is well under everything recorded. (The reader may
    // still appear, from a sample taken in the moment before it parked.) The GC's
    // samples are in the total but on no thread's stack, so they come off first;
    // under `-Dgc-stress` they are most of it.
    const total = try std.fmt.parseInt(usize, header[0..std.mem.indexOfScalar(u8, header, ' ').?], 10);
    const gc_at = std.mem.indexOf(u8, header, "(").? + 1;
    const in_gc = try std.fmt.parseInt(usize, header[gc_at .. gc_at + std.mem.indexOfScalar(u8, header[gc_at..], ' ').?], 10);
    const counted = total - in_gc;
    var recorded: usize = 0;
    for (profiler.threads.values()) |t| recorded += t.stack.items.len;
    try testing.expect(counted * 3 / 2 < recorded);
}

test "writeTop counts a running thread created after more parked threads than the buffer holds" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    _ = try proc.evalString(mem,
        \\def spin
        \\  i = 0
        \\  i += 1 while i < 5_000_000
        \\end
        \\$q = Queue.new
        \\$parked = 8.times.map { Thread.new { $q.pop } }
        \\Thread.pass
    );
    const profiler = try Profiler.init(mem, proc.vm.rt, sampler.Target.current(), .cli, .{
        .interval_ns = 200 * std.time.ns_per_us,
        .max_threads = 4,
    });
    defer profiler.deinit();
    try profiler.start();
    _ = try proc.evalString(mem,
        \\Thread.new { spin }.join
        \\8.times { $q << nil }
        \\$parked.each(&:join)
    );
    profiler.stop();

    var out: std.Io.Writer.Allocating = .init(mem);
    defer out.deinit();
    try profiler.writeTop(&out.writer, 20);
    const text = out.written();

    var lines = std.mem.splitScalar(u8, text, '\n');
    _ = lines.next();
    for (0..3) |_| _ = lines.next();
    var hottest = std.mem.trimStart(u8, lines.next().?["|".len..], " 0123456789|.#");
    if (std.mem.startsWith(u8, hottest, "(garbage collection)")) {
        hottest = std.mem.trimStart(u8, lines.next().?["|".len..], " 0123456789|.#");
    }
    try testing.expect(std.mem.startsWith(u8, hottest, "spin ("));
}

test "the Firefox profile marks every collection, with its kind, reason and phases" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    const json = try proc.evalString(mem,
        \\ZRuby::Profiler.run(interval: 500) { 3.times { GC.start } }
    );

    const Profile = struct {
        meta: struct { markerSchema: []const struct { name: []const u8 } },
        threads: []const struct {
            stringArray: []const []const u8,
            markers: struct {
                data: []const struct { type: []const u8, kind: ?[]const u8 = null, reason: ?[]const u8 = null },
                name: []const u32,
                startTime: []const f64,
                endTime: []const f64,
                phase: []const u32,
            },
        },
    };
    const parsed = try std.json.parseFromSlice(Profile, mem, json.cast(RString).slice(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const p = parsed.value;

    try testing.expectEqualStrings("GC_PAUSE", p.meta.markerSchema[0].name);
    try testing.expectEqualStrings("GC_PHASE", p.meta.markerSchema[1].name);
    var requested: usize = 0;
    for (p.threads) |t| {
        const m = t.markers;
        for (m.data, m.name, m.startTime, m.endTime, m.phase, 0..) |d, name, start, end, phase, i| {
            try testing.expectEqual(marker_interval, phase);
            try testing.expect(start <= end);
            if (!std.mem.eql(u8, d.type, "GC_PAUSE")) continue;
            try testing.expectEqualStrings("GC pause", t.stringArray[name]);
            try testing.expect(std.mem.eql(u8, d.kind.?, "major") or std.mem.eql(u8, d.kind.?, "minor"));
            if (std.mem.eql(u8, d.reason.?, "GC.start")) requested += 1;
            // Trace then release, splitting the pause between them.
            try testing.expectEqualStrings("GC trace", t.stringArray[m.name[i + 1]]);
            try testing.expectEqualStrings("GC release", t.stringArray[m.name[i + 2]]);
            try testing.expectEqual(start, m.startTime[i + 1]);
            try testing.expectEqual(m.endTime[i + 1], m.startTime[i + 2]);
            try testing.expectEqual(end, m.endTime[i + 2]);
        }
    }
    // The collector may add collections of its own, but not lose these.
    try testing.expectEqual(3, requested);
}

test "the Firefox profile marks a regexp match that held the thread for a sample interval or longer" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    const json = try proc.evalString(mem,
        \\ZRuby::Profiler.run(interval: 500) do
        \\  /fast/ =~ "fast"
        \\  /^(a*)*\1$/ =~ "a" * 12 + "b"
        \\end
    );

    const Profile = struct {
        meta: struct { markerSchema: []const struct { name: []const u8 } },
        threads: []const struct {
            stringArray: []const []const u8,
            markers: struct {
                data: []const struct { type: []const u8, pattern: ?[]const u8 = null, bytes: ?u64 = null },
                name: []const u32,
                startTime: []const f64,
                endTime: []const ?f64,
            },
        },
    };
    const parsed = try std.json.parseFromSlice(Profile, mem, json.cast(RString).slice(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const p = parsed.value;
    try testing.expectEqualStrings("REGEXP_MATCH", p.meta.markerSchema[3].name);

    var found: usize = 0;
    for (p.threads) |t| {
        const m = t.markers;
        for (m.data, m.name, m.startTime, m.endTime) |d, name, start, end| {
            if (!std.mem.eql(u8, d.type, "REGEXP_MATCH")) continue;
            found += 1;
            try testing.expectEqualStrings("Regexp match", t.stringArray[name]);
            try testing.expectEqualStrings("^(a*)*\\1$", d.pattern.?);
            try testing.expectEqual(13, d.bytes.?);
            try testing.expect(end.? - start >= 0.5);
        }
    }
    try testing.expectEqual(1, found);
}

test "the Firefox profile marks each thread's scheduling states as they happened" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    const json = try proc.evalString(mem,
        \\ZRuby::Profiler.run(interval: 500) { Thread.new { sleep 0.01 }.join }
    );

    const Profile = struct {
        meta: struct { markerSchema: []const struct { name: []const u8 } },
        threads: []const struct {
            isMainThread: bool,
            stringArray: []const []const u8,
            markers: struct {
                data: []const struct { type: []const u8 },
                name: []const u32,
                startTime: []const f64,
                endTime: []const ?f64,
                phase: []const u8,
            },
        },
    };
    const parsed = try std.json.parseFromSlice(Profile, mem, json.cast(RString).slice(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const p = parsed.value;
    try testing.expectEqualStrings("THREAD_STATE", p.meta.markerSchema[2].name);
    try testing.expectEqual(2, p.threads.len);

    // Joined before it ran, slept, woke, finished. The main thread was running when
    // the profile began, blocked on the join, and ran again once it ended.
    const expected = [_]struct { main: bool, names: []const []const u8 }{
        .{ .main = false, .names = &.{ "Started", "Ready", "Running", "Sleeping", "Ready", "Running", "Exited" } },
        .{ .main = true, .names = &.{ "Running", "Blocked", "Ready", "Running" } },
    };
    for (expected) |want| {
        for (p.threads) |t| {
            if (t.isMainThread != want.main) continue;
            const m = t.markers;
            var names: std.ArrayList([]const u8) = .empty;
            defer names.deinit(mem);
            var last_end: ?f64 = null;
            for (m.data, m.name, m.startTime, m.endTime, m.phase) |d, name, start, end, phase| {
                if (!std.mem.eql(u8, d.type, "THREAD_STATE")) continue;
                const s = t.stringArray[name];
                try names.append(mem, s);
                const instant = std.mem.eql(u8, s, "Started") or std.mem.eql(u8, s, "Exited");
                try testing.expectEqual(instant, end == null);
                try testing.expectEqual(if (instant) marker_instant else marker_interval, phase);
                // One state ends exactly where the next begins.
                if (last_end) |e| try testing.expectEqual(e, start);
                last_end = end orelse start;
            }
            try testing.expectEqual(want.names.len, names.items.len);
            for (want.names, names.items) |w, got| try testing.expectEqualStrings(w, got);
        }
    }
}

test "profiler isolates events per Ractor, rejects cross-Ractor stop, and cleans up on Ractor exit" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    // 1. Foreign Ractors creating threads, running regexps, and triggering GC while
    //    main is profiling must neither race on `thread_events` nor pollute main's
    //    profile with foreign thread serials; cross-Ractor stop/start must raise.
    const res = try proc.evalString(mem,
        \\ZRuby::Profiler.start(interval: 500)
        \\r1 = Ractor.new do
        \\  stop_err = begin; ZRuby::Profiler.stop; nil; rescue RuntimeError => e; e.message; end
        \\  start_err = begin; ZRuby::Profiler.start(interval: 500); nil; rescue RuntimeError => e; e.message; end
        \\  8.times { Thread.new { Thread.pass; /a+/.match?("aaa") }.join }
        \\  GC.start
        \\  [stop_err, start_err]
        \\end
        \\r2 = Ractor.new do
        \\  8.times { Thread.new { Thread.pass; /b+/.match?("bbb") }.join }
        \\  GC.start
        \\  :ok
        \\end
        \\e1 = r1.value
        \\e2 = r2.value
        \\json = ZRuby::Profiler.stop
        \\[e1[0], e1[1], e2, json]
    );

    const RArray = @import("array.zig").RArray;
    const items = res.cast(RArray).slice();
    try testing.expectEqualStrings("the profiler was started by another Ractor", items[0].cast(RString).slice());
    try testing.expectEqualStrings("the profiler is already running", items[1].cast(RString).slice());
    try testing.expectEqualStrings("ok", proc.runtime().shared.symbols.nameOf(items[2].toSymbolId()));

    const Profile = struct {
        threads: []const struct { isMainThread: bool },
    };
    const parsed = try std.json.parseFromSlice(Profile, mem, items[3].cast(RString).slice(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    // Main Ractor spawned no threads of its own, so foreign Ractors' threads must not appear.
    try testing.expectEqual(@as(usize, 1), parsed.value.threads.len);
    try testing.expect(parsed.value.threads[0].isMainThread);

    // 2. A child Ractor that starts the profiler and exits without stopping must stop
    //    and free it before its OS thread exits, releasing ownership for subsequent runs.
    const after_exit = try proc.evalString(mem,
        \\Ractor.new { ZRuby::Profiler.start(interval: 500); :exited_running }.value
        \\ZRuby::Profiler.run(interval: 500) { 100.times.sum }.length > 0
    );
    try testing.expectEqual(Value.qtrue, after_exit);

    // 3. Concurrent Ractors racing on ZRuby::Profiler.start: at most one wins at a time,
    //    no leaks or races.
    const race = try proc.evalString(mem,
        \\rs = 3.times.map do
        \\  Ractor.new do
        \\    begin
        \\      ZRuby::Profiler.start(interval: 500)
        \\      20.times { Thread.pass }
        \\      ZRuby::Profiler.stop
        \\      :won
        \\    rescue RuntimeError => e
        \\      e.message == "the profiler is already running" ? :busy : e.message
        \\    end
        \\  end
        \\end
        \\vals = rs.map(&:value)
        \\vals.all? { |v| v == :won || v == :busy } && vals.include?(:won)
    );
    try testing.expectEqual(Value.qtrue, race);
}
