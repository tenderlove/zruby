const std = @import("std");
const Value = @import("value.zig").Value;
const Gc = @import("gc.zig").Gc;
const handle = @import("handle.zig");

pub const Heap = struct {
    pub const handle_cap: u32 = 256;

    gc: *Gc,

    /// The handle stack: the object model's root slots for values that must
    /// survive an allocation. Walked in full by every collection — see
    /// `Runtime.forEachRoot` and `gc_roots.zruby_scan_roots`. Contiguous
    /// `Value`s, so a walk reads eight roots per cache line and hands out
    /// `&handles[i]` for a moving plan to rewrite.
    handles: [handle_cap]Value = undefined,
    handle_len: u32 = 0,
    allocation_count: u64 = 0,

    pub fn init(gc: *Gc) Heap {
        return .{ .gc = gc };
    }

    /// Open a handle scope. Everything held through the returned scope is released
    /// by its `release`, which restores the mark taken here:
    ///
    /// ```zig
    /// const scope = mem.scope();
    /// defer scope.release();
    /// const cls = scope.holdRef(class);
    /// ```
    pub fn scope(self: *Heap) handle.Scope {
        return .{ .heap = self, .mark = self.handle_len };
    }

    /// Push `v` onto the handle stack and return its index. Called by
    /// `handle.Scope.hold`; the index is what a `Local` carries.
    pub fn pushHandle(self: *Heap, v: Value) u32 {
        std.debug.assert(self.handle_len < handle_cap);
        const index = self.handle_len;
        self.handles[index] = v;
        self.handle_len = index + 1;
        return index;
    }

    /// Teardown. The `Gc` owns every object cell and frees them in its own `deinit`,
    /// and the handle stack is inline, so there is no memory to release here — only a
    /// registration to withdraw.
    pub fn deinit(self: *Heap) void {
        // Paired with a `Gc.registerHeap`, if the caller made one. A VM doesn't:
        // `VM.forEachRoot` walks these handles itself. Identity-checked on the way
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
};
