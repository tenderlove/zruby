const std = @import("std");
const Value = @import("value.zig").Value;
const symbol = @import("symbol.zig");
const ShapeTree = @import("shape.zig").ShapeTree;
const HandlePool = @import("capi/handle_pool.zig").HandlePool;
const signal = @import("signal.zig");
const Profiler = @import("profiler.zig").Profiler;
const Gc = @import("gc.zig").Gc;
const Barrier = @import("barrier.zig").Barrier;
const Runtime = @import("runtime.zig").Runtime;
const VM = @import("backends/vm/interpreter.zig").VM;

pub const Shared = struct {
    gc: *Gc,
    barrier: Barrier = .{},
    /// Every live Ractor's `Runtime`, the main one first. Changed under `barrier.mutex`.
    ractors: std.ArrayList(*Runtime) = .empty,

    symbols: symbol.SymbolTable = .{ .preset = &symbol.builtin_preset },
    shapes: ShapeTree,

    profiler: ?*Profiler = null,

    /// A copy of the environment captured at boot and exposed through `ENV`.
    environ_map: std.process.Environ.Map = undefined,
    environ_initialized: bool = false,

    /// Encoders the transcoders rebuilt on first use.
    transcoders: @import("transcode.zig").Context = .{},

    default_external_encoding: Value = Value.absent,
    default_internal_encoding: Value = Value.qnil,

    end_procs: Value = Value.qnil,
    trap_handlers: Value = Value.qnil,
    signals: signal.State = .{},

    global_variables: Value = Value.absent,

    next_object_id: std.atomic.Value(u64) = .init(1),

    c_handles: HandlePool,

    /// Takes ownership of `gc`.
    pub fn init(mem: std.mem.Allocator, gc: *Gc) !*Shared {
        const self = try mem.create(Shared);
        errdefer mem.destroy(self);
        self.* = .{
            .gc = gc,
            .shapes = try ShapeTree.init(),
            .c_handles = HandlePool.init(mem),
        };
        return self;
    }

    /// Visits every `Value` field as a slot.
    pub fn forEachValueField(self: *Shared, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        const info = @typeInfo(Shared).@"struct";
        inline for (info.field_names, info.field_types) |name, FieldType| {
            if (FieldType == Value) {
                const slot = &@field(self, name);
                if (slot.isHeapObject()) visit(ctx, slot);
            }
        }
    }

    /// The GC's root source: every Ractor's threads and fields, then this struct's.
    pub fn forEachRoot(self: *Shared, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        const is_compact_forward = comptime blk: {
            const T = @TypeOf(ctx);
            break :blk @typeInfo(T) == .pointer and @hasField(std.meta.Child(T), "forwards");
        };

        if (!is_compact_forward) {
            self.c_handles.clearMarks();
            for (self.ractors.items) |rt| {
                var it = rt.scheduler.iterator();
                while (it.next()) |t| VM.scanThreadCStack(rt, t);
            }
        }

        for (self.ractors.items) |rt| {
            var it = rt.scheduler.iterator();
            while (it.next()) |t| t.scanRoots(ctx, visit);
            rt.forEachRoot(ctx, visit);
        }
        self.forEachValueField(ctx, visit);
        self.symbols.forEachRoot(ctx, visit);
        self.c_handles.forEachRoot(ctx, visit);
    }

    pub fn afterCollect(self: *Shared) void {
        self.c_handles.sweep();
    }

    pub fn addRactor(self: *Shared, rt: *Runtime) !void {
        self.barrier.mutex.lockUncancelable(rt.io);
        defer self.barrier.mutex.unlock(rt.io);
        while (self.barrier.stopped) self.barrier.cond.waitUncancelable(rt.io, &self.barrier.mutex);
        try self.ractors.append(rt.mem, rt);
        rt.parked = .running;
        self.barrier.running += 1;
    }

    pub fn removeRactor(self: *Shared, rt: *Runtime) void {
        self.barrier.mutex.lockUncancelable(rt.io);
        defer self.barrier.mutex.unlock(rt.io);
        for (self.ractors.items, 0..) |r, i| {
            if (r == rt) {
                _ = self.ractors.orderedRemove(i);
                break;
            }
        }
        if (rt.parked == .running) self.barrier.running -= 1;
        self.barrier.cond.broadcast(rt.io);
    }

    /// Tears down every Ractor along with the heap.
    pub fn deinit(self: *Shared, mem: std.mem.Allocator) void {
        if (self.profiler) |p| {
            p.stop();
            p.deinit();
        }
        for (self.ractors.items) |rt| signal.release(rt);
        self.c_handles.deinit();
        self.gc.unregister();
        // Finalizers hand fiber stacks back to their Ractor's pool, so the Ractors
        // outlive this.
        self.gc.reclaimAll(if (self.ractors.items.len > 0) self.ractors.items[0].heap else null);
        for (self.ractors.items) |rt| rt.deinit();
        // The Zig collector runs its remaining finalizers here, and a fiber's reaches
        // its Ractor's pool, so the `Runtime`s are freed after.
        self.gc.deinit(mem);
        for (self.ractors.items) |rt| rt.destroy();
        self.ractors.deinit(mem);
        if (self.environ_initialized) self.environ_map.deinit();
        self.transcoders.deinit(mem);
        self.symbols.deinit(mem);
        self.shapes.deinit(mem);
        mem.destroy(self);
    }
};

const testing = std.testing;
const RString = @import("string.zig").RString;

test "a second Ractor's runtime shares classes and globals but not threads" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);

    _ = try proc.evalString(mem,
        \\class Greeter
        \\  def hi = "hi"
        \\end
        \\$main_thread = Thread.current
    );
    const main = proc.runtime();
    const rt2 = try Runtime.initRactor(main);
    // Both run on this OS thread, so each parks while the other runs.
    main.shared.barrier.park(main, .{ .fiber = @frameAddress() });
    main.shared.barrier.unpark(rt2);
    const out = try rt2.vm.evalString(mem,
        \\GC.start
        \\[Greeter.new.hi, $main_thread.equal?(Thread.current), Thread.current.equal?(Thread.main)].inspect
    );
    const got = try mem.dupe(u8, out.cast(RString).slice());
    defer mem.free(got);
    main.shared.barrier.park(rt2, .scheduler);
    main.shared.barrier.unpark(main);
    try testing.expectEqualStrings("[\"hi\", false, true]", got);

    const back = try proc.evalString(mem, "GC.start; [Greeter.new.hi, $main_thread.equal?(Thread.current)].inspect");
    try testing.expectEqualStrings("[\"hi\", true]", back.cast(RString).slice());
}
