const std = @import("std");
const Value = @import("value.zig").Value;
const Gc = @import("gc.zig").Gc;
const handle = @import("handle.zig");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const RNumeric = @import("numeric.zig").RNumeric;

pub const Heap = struct {
    gc: *Gc,

    allocation_count: u64 = 0,

    pub fn init(mem: std.mem.Allocator, gc: *Gc) !*Heap {
        const heap = try mem.create(Heap);
        heap.* = .{ .gc = gc };
        return heap;
    }

    /// Teardown. The `Gc` owns every object cell and frees them in its own `deinit`,
    /// and the handle stack is inline, so there is no memory to release here — only a
    /// registration to withdraw.
    pub fn deinit(self: *Heap, mem: std.mem.Allocator) void {
        // Paired with a `Gc.registerHeap`, if the caller made one. A VM doesn't:
        // `VM.forEachRoot` walks these handles itself. Identity-checked on the way
        // out, so a heap going away cannot unroot one that registered after it.
        self.gc.unregisterHeap(self);
        self.gc.deinit(mem);
        mem.destroy(self);
    }

    /// Allocate one raw object cell of `size` bytes from the collector — the
    /// seam between the object model and memory. `Gc.alloc` guarantees the
    /// 8-byte alignment `Value` requires and records the cell for reclamation;
    /// under MMTk it may collect first. The returned slice is the raw cell;
    /// callers write the header. Public because the object constructors
    /// (`RString.init`, `RArray.init`, ...) live in `object.zig` and allocate
    /// through this seam; they are the disciplined callers that always stamp a
    /// valid `Layout` before the cell is visible to the collector.
    pub fn allocCell(self: *Heap, size: usize) ![]u64 {
        self.allocation_count += 1;
        return self.gc.alloc(self, size);
    }

    /// Store `value` into `slot` (a field of heap object `obj`), running the
    /// collector's write barrier
    pub fn writeRef(self: *Heap, obj: Value, slot: *Value, value: Value) void {
        self.gc.writeRef(obj, slot, value);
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

    /// Ask for a collection — the hook behind `GC.start`. What that means depends on
    /// the backend: MMTk collects then and there, the Zig collector records the
    /// request. See `Gc.requestGc`.
    pub fn requestGc(self: *Heap) void {
        self.gc.requestGc();
    }

    pub fn totalGcTimeNs(self: *const Heap) u64 {
        return self.gc.totalTimeNs();
    }
};

pub fn primGcTotalTime(rt: *Runtime) Error!Value {
    return RNumeric.boxInt(rt.heap.totalGcTimeNs());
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
