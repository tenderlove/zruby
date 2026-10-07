const std = @import("std");
const Runtime = @import("runtime.zig").Runtime;
const Value = @import("value.zig").Value;
const RtError = @import("runtime.zig").Error;
const sampler = @import("sampler.zig");
const ThreadState = @import("thread.zig").ThreadState;
const SymbolId = @import("symbol.zig").SymbolId;
const version = @import("version.zig");

pub const Options = struct {
    interval_ns: u64 = std.time.ns_per_ms,
    max_frames: usize = 4096,
    max_threads: usize = 256,
};

const Func = struct { name: SymbolId, path: ?SymbolId };
const Frame = struct { func: u32, line: ?u32 };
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
    threads: std.AutoArrayHashMapUnmanaged(u32, ThreadSamples) = .empty,
    /// When a sample found a collection running and walked nothing.
    gc_time_ns: std.ArrayList(u64) = .empty,
    /// Samples dropped because the interpreter did not answer the signal in time.
    dropped_samples: u64 = 0,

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
        mem.destroy(self);
    }

    /// Start sampling and make this `rt`'s running profiler.
    pub fn start(self: *Profiler) !void {
        std.debug.assert(self.thread == null and self.rt.profiler == null);
        self.start_wall_ns = wallNs();
        self.start_ns = monotonicNs();
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        self.rt.profiler = self;
    }

    /// Stop sampling and wait for the sampler thread. The tables are then the caller's.
    pub fn stop(self: *Profiler) void {
        const thread = self.thread orelse return;
        self.stop_requested.store(true, .release);
        thread.join();
        self.thread = null;
        self.stop_ns = monotonicNs();
        if (self.rt.profiler == self) self.rt.profiler = null;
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

    /// Write the profile. Resolves symbols, so call it on the interpreter thread (or
    /// once it has stopped running Ruby), after `stop`.
    pub fn writeJson(self: *Profiler, w: *std.Io.Writer) !void {
        std.debug.assert(self.thread == null);
        const mem = self.mem;

        var strings: Interned(SymbolId) = .{};
        defer strings.deinit(mem);

        const func_names = try mem.alloc(u32, self.funcs.items.items.len);
        defer mem.free(func_names);
        const func_files = try mem.alloc(?u32, self.funcs.items.items.len);
        defer mem.free(func_files);
        for (self.funcs.items.items, func_names, func_files) |f, *name, *file| {
            name.* = try strings.intern(mem, f.name);
            file.* = if (f.path) |p| try strings.intern(mem, p) else null;
        }

        var jw: std.json.Stringify = .{ .writer = w };
        try jw.beginObject();

        try jw.objectField("meta");
        try jw.beginObject();
        try jw.objectField("product");
        try jw.write("ZRuby");
        try jw.objectField("version");
        try jw.write(version.ruby_version);
        try jw.objectField("pid");
        try jw.write(std.c.getpid());
        try jw.objectField("interval_ns");
        try jw.write(self.options.interval_ns);
        try jw.objectField("start_time_ns");
        try jw.write(self.start_wall_ns);
        try jw.objectField("duration_ns");
        try jw.write(self.stop_ns - self.start_ns);
        try jw.objectField("gc_time_ns");
        try jw.write(self.gc_time_ns.items);
        try jw.objectField("dropped_samples");
        try jw.write(self.dropped_samples);
        try jw.endObject();

        try jw.objectField("stringArray");
        try jw.beginArray();
        for (strings.items.items) |id| try jw.write(self.rt.id2name(id));
        try jw.endArray();

        try jw.objectField("funcTable");
        try jw.beginObject();
        try jw.objectField("name");
        try jw.write(func_names);
        try jw.objectField("fileName");
        try jw.write(func_files);
        try jw.endObject();

        try jw.objectField("frameTable");
        try jw.beginObject();
        try jw.objectField("func");
        try writeColumn(&jw, self.frames.items.items, "func");
        try jw.objectField("line");
        try writeColumn(&jw, self.frames.items.items, "line");
        try jw.endObject();

        try jw.objectField("stackTable");
        try jw.beginObject();
        try jw.objectField("prefix");
        try writeColumn(&jw, self.stacks.items.items, "prefix");
        try jw.objectField("frame");
        try writeColumn(&jw, self.stacks.items.items, "frame");
        try jw.endObject();

        try jw.objectField("threads");
        try jw.beginArray();
        for (self.threads.keys(), self.threads.values()) |serial, t| {
            try jw.beginObject();
            try jw.objectField("serial");
            try jw.write(serial);
            try jw.objectField("isMainThread");
            try jw.write(serial == 0);
            try jw.objectField("samples");
            try jw.beginObject();
            try jw.objectField("stack");
            try jw.write(t.stack.items);
            try jw.objectField("time_ns");
            try jw.write(t.time_ns.items);
            try jw.objectField("status");
            try jw.write(t.status.items);
            try jw.endObject();
            try jw.endObject();
        }
        try jw.endArray();

        try jw.endObject();
    }
};

fn writeColumn(jw: *std.json.Stringify, rows: anytype, comptime field: []const u8) !void {
    try jw.beginArray();
    for (rows) |row| try jw.write(@field(row, field));
    try jw.endArray();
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
    if (rt.profiler != null) return rt.raiseWith(rt.eRuntimeError, "the profiler is already running");
    if (!interval.isFixnum() or interval.toInt() <= 0) {
        return rt.raiseWith(rt.eArgumentError, "interval must be a positive Integer of microseconds");
    }
    // Runs on the interpreter thread, which is what the sampler interrupts.
    const profiler = try Profiler.init(rt.mem, rt, sampler.Target.current(), .ruby, .{
        .interval_ns = @as(u64, @intCast(interval.toInt())) * std.time.ns_per_us,
    });
    profiler.start() catch {
        profiler.deinit();
        return rt.raiseWith(rt.eRuntimeError, "could not start the profiler thread");
    };
    return Value.qnil;
}

/// `ZRuby::Profiler.stop`'s Primitive: stop the profiler `start` began and return
/// its profile as a JSON String.
pub fn primitiveStop(rt: *Runtime) RtError!Value {
    const profiler = rt.profiler orelse return rt.raiseWith(rt.eRuntimeError, "the profiler is not running");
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

test "ZRuby::Profiler.run returns a profile whose samples resolve to the running methods" {

    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    const json = try proc.evalString(mem,
        \\def spin
        \\  i = 0
        \\  i += 1 while i < 300_000
        \\end
        \\def outer = spin
        \\ZRuby::Profiler.run(interval: 200) { outer }
    );

    const Profile = struct {
        stringArray: []const []const u8,
        funcTable: struct { name: []const u32, fileName: []const ?u32 },
        frameTable: struct { func: []const u32, line: []const ?u32 },
        stackTable: struct { prefix: []const ?u32, frame: []const u32 },
        threads: []const struct {
            serial: u32,
            isMainThread: bool,
            samples: struct { stack: []const ?u32, time_ns: []const u64, status: []const []const u8 },
        },
    };
    const parsed = try std.json.parseFromSlice(Profile, mem, json.cast(RString).slice(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const p = parsed.value;

    try testing.expectEqual(1, p.threads.len);
    const main = p.threads[0];
    try testing.expect(main.isMainThread);
    try testing.expectEqual(main.samples.stack.len, main.samples.time_ns.len);

    // Some sample's stack, walked leaf to root, goes through `spin` called from `outer`.
    var found = false;
    for (main.samples.stack) |leaf| {
        var names: [64][]const u8 = undefined;
        var n: usize = 0;
        var at = leaf;
        while (at) |s| : (at = p.stackTable.prefix[s]) {
            const func = p.frameTable.func[p.stackTable.frame[s]];
            names[n] = p.stringArray[p.funcTable.name[func]];
            n += 1;
        }
        for (0..n -| 1) |i| {
            if (std.mem.eql(u8, names[i], "spin") and std.mem.eql(u8, names[i + 1], "outer")) found = true;
        }
    }
    try testing.expect(found);
}
