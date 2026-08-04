const std = @import("std");
const Value = @import("value.zig").Value;
const Gc = @import("gc.zig").Gc;

pub const Heap = struct {
    /// Deep enough for the worst nesting the object model reaches: a constructor
    /// roots its `Value` parameters (see `pushTempRoots`) and then calls another
    /// constructor that does the same — `RClass.constSet` -> `ConstTable.grow` ->
    /// `ConstTable.init` is the current deepest chain. The cap is a hard assert, not
    /// a growth threshold, so it is sized with room rather than to fit.
    pub const temp_root_cap: usize = 16;

    gc: *Gc,

    // Use temp roots when we need multiple allocations in Zig code.
    // See pushTempRoot
    temp_roots: [temp_root_cap]*Value = undefined,
    temp_root_len: usize = 0,

    pub fn init(gc: *Gc) Heap {
        return .{ .gc = gc };
    }

    /// Pin `slot` as a root for the duration of the enclosing allocation(s) —
    /// the invariant is that no heap object may be live across an `allocCell`
    /// unless it is reachable from a root (the frame env or a temp root). Pair
    /// every push with a `popTempRoot`, typically via `defer`.
    pub fn pushTempRoot(self: *Heap, slot: *Value) void {
        std.debug.assert(self.temp_root_len < temp_root_cap);
        self.temp_roots[self.temp_root_len] = slot;
        self.temp_root_len += 1;
    }

    pub fn popTempRoot(self: *Heap) void {
        std.debug.assert(self.temp_root_len > 0);
        self.temp_root_len -= 1;
    }

    /// Pin several slots at once and hand back a scope that unpins exactly those.
    /// The idiom the object model's constructors use:
    ///
    /// ```zig
    /// var cls = class;
    /// const scope = mem.pushTempRoots(&.{&cls});
    /// defer scope.release();
    /// const words = try mem.allocCell(...);   // may collect, and may move `cls`
    /// ```
    ///
    /// A constructor cannot assume its caller rooted the `Value`s it was handed:
    /// they arrive **by value**, so even an argument that came from a live root
    /// slot (`self.cClass`, say) is a private copy that the collector has no way to
    /// find and no way to update. Under a non-moving collection that copy keeps a
    /// cell alive that nothing else references, and the object gets freed out from
    /// under it; under a moving one it survives as a stale address. Rooting them
    /// here — at the frame that actually allocates — is the only place that fixes
    /// both without every call site having to know.
    ///
    /// Slots holding immediates are fine to pass; the root walkers skip them.
    pub fn pushTempRoots(self: *Heap, slots: []const *Value) TempRootScope {
        for (slots) |slot| self.pushTempRoot(slot);
        return .{ .heap = self, .len = slots.len };
    }

    pub const TempRootScope = struct {
        heap: *Heap,
        len: usize,

        pub fn release(self: TempRootScope) void {
            std.debug.assert(self.heap.temp_root_len >= self.len);
            self.heap.temp_root_len -= self.len;
        }
    };

    /// Teardown. The `Gc` owns every object cell and frees them in its own `deinit`,
    /// and `temp_roots` is inline, so there is no memory to release here — only a
    /// registration to withdraw.
    pub fn deinit(self: *Heap) void {
        // Paired with a `Gc.registerHeap`, if the caller made one. A VM doesn't:
        // `VM.forEachRoot` walks these temp roots itself. Identity-checked on the way
        // out, so a heap going away cannot unroot one that registered after it.
        self.gc.unregisterHeap(self);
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
        // Hands the collector this heap, not just the size: a collection serviced
        // on the way into `alloc` has to see the temp-root scope below, and the
        // `Gc` has no other route to it.
        return self.gc.alloc(self, size);
    }

    /// Store `value` into `slot` (a field of heap object `obj`), running the
    /// collector's write barrier
    pub fn writeRef(self: *Heap, obj: Value, slot: *Value, value: Value) void {
        self.gc.writeRef(obj, slot, value);
    }

    /// Ask for a collection — the hook behind `GC.start`. What that means depends on
    /// the backend: MMTk collects then and there, the Zig collector records the
    /// request. See `Gc.requestGc`.
    pub fn requestGc(self: *Heap) void {
        self.gc.requestGc();
    }
};
