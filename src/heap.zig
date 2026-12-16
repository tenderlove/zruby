const std = @import("std");
const Value = @import("value.zig").Value;
const Gc = @import("gc.zig").Gc;
const handle = @import("handle.zig");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const RNumeric = @import("numeric.zig").RNumeric;

/// Matches MMTk's `#[repr(C)] pub struct BumpPointer`.
pub const BumpPointer = extern struct {
    cursor: usize,
    limit: usize,
};

/// One Ractor's way into the shared `Gc`.
pub const Heap = struct {
    gc: *Gc,
    rt: *Runtime,
    /// This Ractor's MMTk mutator, once bound. Unused by the Zig collector.
    mutator: ?*anyopaque = null,
    /// This Ractor's MMTk bump-pointer fast path, once bound. Unused by the Zig collector.
    bump_pointer: ?*BumpPointer = null,

    allocation_count: u64 = 0,

    pub fn init(mem: std.mem.Allocator, gc: *Gc, rt: *Runtime) !*Heap {
        const heap = try mem.create(Heap);
        heap.* = .{ .gc = gc, .rt = rt };
        return heap;
    }

    /// The `Gc` owns every object cell and frees them in its own `deinit`.
    pub fn deinit(self: *Heap, mem: std.mem.Allocator) void {
        // Paired with a `Gc.registerHeap`, if the caller made one. A VM doesn't:
        // `VM.forEachRoot` walks these handles itself. Identity-checked on the way
        // out, so a heap going away cannot unroot one that registered after it.
        self.gc.unregisterHeap(self);
        if (self.mutator != null) self.gc.destroyMutator(self);
        mem.destroy(self);
    }

    /// Only once the Ractor has joined, so the binding never happens during a pause.
    pub fn bindMutator(self: *Heap) void {
        self.gc.bindMutator(self);
    }

    /// Stop every other Ractor for a collection, until `restartWorld`.
    pub fn stopWorld(self: *Heap) void {
        self.rt.shared.barrier.stop(self.rt);
    }

    pub fn restartWorld(self: *Heap) void {
        self.rt.shared.barrier.restart(self.rt);
    }

    /// Allocate one raw object cell of `size` bytes from the collector — the
    /// seam between the object model and memory. `Gc.alloc` guarantees the
    /// 8-byte alignment `Value` requires and records the cell for reclamation;
    /// under MMTk it may collect first. The returned slice is the raw cell;
    /// callers write the header. Public because the object constructors
    /// (`RString.init`, `RArray.init`, ...) live in `object.zig` and allocate
    /// through this seam; they are the disciplined callers that always stamp a
    /// valid `Layout` before the cell is visible to the collector.
    pub inline fn tryFastAllocCell(self: *Heap, size: usize) ?[]u64 {
        const words = self.gc.tryFastAlloc(self, size) orelse return null;
        self.allocation_count += 1;
        return words;
    }

    pub fn allocCell(self: *Heap, size: usize) ![]u64 {
        self.allocation_count += 1;
        return self.gc.alloc(self, size);
    }

    /// Store `value` into `slot` (a field of heap object `obj`), running the
    /// collector's write barrier
    pub fn writeRef(self: *Heap, obj: Value, slot: *Value, value: Value) void {
        std.debug.assert(!value.isStackBlock());
        self.gc.writeRef(self, obj, slot, value);
    }

    /// `writeRef` for a slot other Ractors read without a lock: a release store,
    /// so whatever `value` points at is complete before a reader can see it.
    pub fn publishRef(self: *Heap, obj: Value, slot: *Value, value: Value) void {
        std.debug.assert(!value.isStackBlock());
        self.gc.publishRef(self, obj, slot, value);
    }

    /// Ask the collector to run `object.finalize` on `obj` once it dies.
    /// Only DataType needs this for now.
    pub fn registerFinalizer(self: *Heap, obj: Value) void {
        self.gc.registerFinalizer(obj);
    }

    /// Forbid relocation of `obj` until `unpin`. Answers true when this call is
    /// what pinned it.
    ///
    /// This should only be used for stuff that expects pinning, which should
    /// only be C extensions (which we don't have right now).
    pub fn pin(self: *Heap, obj: Value) bool {
        return self.gc.pin(obj);
    }

    pub fn unpin(self: *Heap, obj: Value) bool {
        return self.gc.unpin(obj);
    }

    pub fn isPinned(self: *Heap, obj: Value) bool {
        return self.gc.isPinned(obj);
    }

    /// Ask for a collection: MMTk collects then and there, the Zig collector records
    /// the request for its next allocation. `Runtime.collectNow` is the one that
    /// collects on either backend, which is what `GC.start` wants.
    pub fn requestGc(self: *Heap) void {
        self.gc.requestGc(self);
    }

    pub fn totalGcTimeNs(self: *const Heap) u64 {
        return self.gc.totalTimeNs();
    }
};

/// CRuby takes `full_mark:` and `immediate_sweep:` keywords; neither collector here
/// has a partial mode to ask for, so this takes none.
pub fn primGcStart(rt: *Runtime) Error!Value {
    @import("sampler.zig").saveGcReason(.requested);
    rt.collectNow();
    rt.runDeadFinalizers();
    return Value.qnil;
}

pub fn primGcTotalTime(rt: *Runtime) Error!Value {
    return RNumeric.boxInt(rt, rt.heap.totalGcTimeNs());
}

pub fn primDefineFinalizer(rt: *Runtime, obj: Value, action: Value) Error!Value {
    return rt.defineFinalizer(obj, action);
}

pub fn primUndefineFinalizer(rt: *Runtime, obj: Value) Error!Value {
    return rt.undefineFinalizer(obj);
}

const testing = std.testing;
const Process = @import("process.zig").Process;
const build_options = @import("build_options");

test "GC.total_time is a nanosecond count that only moves forward" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // True on either backend, and whether or not a collection has happened yet.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ a = GC.total_time
        \\ b = GC.total_time
        \\ a.is_a?(Integer) && a >= 0 && b >= a
    ));
}

test "GC.total_time advances across a collection" {
    // MMTk decides for itself when to collect, so only the Zig collector can be made
    // to collect on demand. The MMTk counter is the Rust binding's, exercised by the
    // `-Dgc=mmtk` build.
    if (build_options.gc_backend != .zig) return error.SkipZigTest;

    const mem = testing.allocator;
    const gc = try Gc.init(mem);
    const vm = try Process.initWithGc(mem, gc);
    defer vm.deinit(mem);
    // Collect on every allocation, so a handful of objects is a handful of cycles.
    gc.gc_stress = true;

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ before = GC.total_time
        \\ a = []
        \\ i = 0
        \\ while i < 50
        \\   a << [i]
        \\   i = i + 1
        \\ end
        \\ GC.total_time > before
    ));
}

test "GC.start collects, and answers nil" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qnil, try vm.evalString(mem, "GC.start"));

    // It collected rather than armed a request for later: the clock moved, on
    // either backend.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ before = GC.total_time
        \\ GC.start
        \\ GC.total_time > before
    ));

    // And what is still referenced is still there afterwards.
    try testing.expectEqual(Value.fromInt(300), try vm.evalString(mem,
        \\ a = []
        \\ i = 0
        \\ while i < 300
        \\   a << [i]
        \\   i = i + 1
        \\ end
        \\ GC.start
        \\ a.length
    ));
}

test "GC.start reclaims what nothing references" {
    // MMTk owns its own accounting and exposes no cell count.
    if (build_options.gc_backend != .zig) return error.SkipZigTest;

    const mem = testing.allocator;
    const gc = try Gc.init(mem);
    const vm = try Process.initWithGc(mem, gc);
    defer vm.deinit(mem);

    // Built in one eval and dropped with the frame, so by the next one nothing
    // refers to it.
    _ = try vm.evalString(mem,
        \\ a = []
        \\ i = 0
        \\ while i < 500
        \\   a << [i, i]
        \\   i = i + 1
        \\ end
        \\ nil
    );

    const before = gc.cellCount();
    _ = try vm.evalString(mem, "GC.start");
    try testing.expect(gc.cellCount() < before);
}
