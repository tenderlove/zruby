//! The `Gc` the VM threads through under `-Dgc=mmtk`. MMTk owns tracing and
//! reclamation and collects *at allocation* — inside `mmtk.alloc`'s slow path when
//! the fixed heap fills (see `Heap.allocCell`) — so there is nothing here for a
//! mutator to drive. This type exists only to give `VM.eval` a `Gc` with the same
//! shape as the in-tree collector (`gc/dummy.zig`), so the VM stays backend-agnostic with
//! no `switch (gc_backend)`.

const std = @import("std");
const Heap = @import("../heap.zig").Heap;
const Value = @import("../value.zig").Value;
const mmtk = @import("mmtk_ffi.zig");

// The staticlib resolves its callbacks against this binary, so they have to be
// emitted wherever `Gc` is, not only where something reaches `register`: the
// builtins generator links the runtime without ever creating a collector.
comptime {
    _ = @import("gc_roots.zig");
}

pub const Gc = struct {
    /// Always false: MMTk collects *at allocation* (inside `mmtk.alloc`), so a
    /// request has nowhere to wait and nothing ever arms this. Present so a caller
    /// that reads the flag compiles on either backend, and reads it as "no".
    gc_requested: bool = false,
    /// MMTk has no stress mode to switch, so this only remembers the flag.
    gc_stress: bool = false,
    /// This VM's entry in `gc_roots`' root sources, while it is registered.
    root_slot: ?usize = null,

    /// Same shape as `gc.Gc.Stats`, so a caller of `collect` consumes either.
    pub const Stats = struct {
        /// Objects reclaimed this collection.
        freed: usize,
        /// Objects still live after this collection.
        live: usize,
    };

    pub fn ensureInit() void {
        mmtk.ensureInit();
    }

    /// Takes the backing allocator for interface parity with the Zig collector;
    /// MMTk owns its own heap, so it's ignored.
    pub fn init(mem: std.mem.Allocator) !*Gc {
        const gc = try mem.create(Gc);
        gc.* = .{};
        return gc;
    }

    pub fn deinit(self: *Gc, mem: std.mem.Allocator) void {
        mem.destroy(self);
    }

    pub fn beforeFork(_: *Gc) void {
        mmtk.beforeFork();
    }

    pub fn afterFork(_: *Gc) void {
        mmtk.afterFork();
    }

    /// Allocate one object cell from MMTk's mutator and hand back a `[]u64` view.
    /// MMTk tracks the heap itself (no sweep list) and collects here when the
    /// fixed heap fills — parking this mutator and tracing from the registered
    /// roots. `mmtk.alloc` guarantees the 8-byte alignment `u64` requires.
    /// `heap` is unused here: MMTk's collector runs on a worker thread and pulls
    /// the handle stack across the C ABI (`gc_roots.zruby_scan_roots`), so it
    /// never needs one handed in. The parameter is the Zig collector's, which
    /// collects synchronously on this path and does. See `Heap.allocCell`.
    pub inline fn tryFastAlloc(_: *Gc, heap: *Heap, size: usize) ?[]u64 {
        const nwords = (size + 7) / 8;
        const aligned = nwords * 8;
        if (heap.bump_pointer) |bp| {
            const cursor = bp.cursor;
            const limit = bp.limit;
            std.debug.assert(cursor <= limit);
            if (aligned > 0 and aligned <= mmtk.max_non_los_bytes and limit - cursor >= aligned) {
                std.debug.assert(cursor & (mmtk.alignment - 1) == 0);
                bp.cursor = cursor + aligned;
                const base: [*]u64 = @ptrFromInt(cursor);
                return base[0..nwords];
            }
        }
        return null;
    }

    pub fn alloc(self: *Gc, heap: *Heap, size: usize) ![]u64 {
        if (self.tryFastAlloc(heap, size)) |words| return words;
        const nwords = (size + 7) / 8;
        const base: [*]u64 = @ptrCast(@alignCast(allocSlow(heap, nwords * 8)));
        return base[0..nwords];
    }

    noinline fn allocSlow(heap: *Heap, aligned: usize) [*]u8 {
        return mmtk.alloc(mutatorOf(heap), aligned);
    }

    /// `heap`'s Ractor gets its own MMTk mutator. Not during a pause.
    pub fn bindMutator(_: *Gc, heap: *Heap) void {
        const m = mmtk.bindMutator(@intFromPtr(heap));
        heap.mutator = m;
        heap.bump_pointer = mmtk.bumpPointer(m);
    }

    pub fn destroyMutator(_: *Gc, heap: *Heap) void {
        mmtk.destroyMutator(mutatorOf(heap));
        heap.mutator = null;
        heap.bump_pointer = null;
    }

    fn mutatorOf(heap: *Heap) *mmtk.Mutator {
        return @ptrCast(heap.mutator.?);
    }

    pub fn writeRef(_: *Gc, heap: *Heap, obj: Value, slot: *Value, value: Value) void {
        slot.* = value;
        barrier(heap, obj, slot, value);
    }

    pub fn publishRef(_: *Gc, heap: *Heap, obj: Value, slot: *Value, value: Value) void {
        @atomicStore(Value, slot, value, .release);
        barrier(heap, obj, slot, value);
    }

    fn barrier(heap: *Heap, obj: Value, slot: *Value, value: Value) void {
        // `src` has to be a real cell: MMTk reads the log bit out of `obj`'s side
        // metadata, and an immediate would index that table with a tagged word. Every
        // call site passes a `Value.fromHeapPtr` or a heap-valued local, and this is
        // where that stays true.
        std.debug.assert(obj.isHeapObject());
        mmtk.writeBarrier(
            mutatorOf(heap),
            obj.raw(),
            @intFromPtr(slot),
            // 0 means "not a reference". A `Value` can hold an integer, `nil` or
            // `true` just as well as a pointer, and MMTk wants `None` for those.
            if (value.isHeapObject()) value.raw() else 0,
        );
    }

    /// MMTk owns liveness bookkeeping, so it exposes no cell count; the callers
    /// of `Heap.cellCount` are all Zig-backend-only tests.
    pub fn cellCount(_: *const Gc) usize {
        return 0;
    }

    /// Nanoseconds spent collecting, ever — the counter behind `GC.total_time`,
    /// kept by the Rust binding. See `mmtk_ffi.totalGcTimeNs`.
    pub fn totalTimeNs(_: *const Gc) u64 {
        return mmtk.totalGcTimeNs();
    }

    pub fn enable(_: *Gc) bool {
        return mmtk.enableGc();
    }

    pub fn disable(_: *Gc) bool {
        return mmtk.disableGc();
    }

    pub fn count(_: *const Gc) u64 {
        return mmtk.gcCount();
    }

    /// The `GC.start` hook. Nothing defers a collection under MMTk, so this runs one
    /// synchronously rather than arming `gc_requested` for someone else to service.
    pub fn requestGc(_: *Gc, heap: *Heap) void {
        mmtk.forceGc(mutatorOf(heap));
    }

    /// A no-op, not a collection: MMTk decides when to trace, and the Zig collector's
    /// `collect` is a call the *caller* makes with roots in hand — which under this
    /// backend would be asking MMTk to do what it already does at allocation. Kept so
    /// the Zig-backend tests that call it compile here too (they skip).
    pub fn collect(_: *Gc, _: *Heap, _: anytype) Stats {
        return .{ .freed = 0, .live = 0 };
    }

    pub fn afterCollect(_: *Gc, _: usize) void {}

    /// Register `roots` as MMTk's root source. MMTk may collect on any allocation, so
    /// the roots have to be discoverable continuously rather than at a chosen point —
    /// which for the VM means from `init` to `deinit`, since the class graph and the
    /// constants have to survive a collection with nothing executing. See `mmtk_roots`.
    ///
    /// `roots` is `anytype` to match `collect`, which duck-types its root source on
    /// `forEachRoot`: `vm.interpreter.VM` in a real run, a fixed slot array in tests.
    pub fn register(self: *Gc, roots: anytype) void {
        std.debug.assert(self.root_slot == null);
        self.root_slot = mmtk_roots.register(roots);
    }

    pub fn unregister(self: *Gc) void {
        mmtk_roots.unregister(self.root_slot orelse return);
        self.root_slot = null;
    }

    /// MMTk is one heap per OS process and can't be torn down, so a finished
    /// `Process` has to empty it instead: with its roots withdrawn, everything it
    /// allocated is garbage, and any other live VM's roots are still registered.
    pub fn reclaimAll(_: *Gc, heap: ?*Heap) void {
        mmtk.forceGc(mutatorOf(heap orelse return));
    }

    /// No-op: the handle stack lives on each thread's `ExecutionContext` now, which
    /// `VM.forEachRoot` (the registered root walker) scans. Kept so `Heap.deinit`'s
    /// `unregisterHeap` pairing has something to call on either backend.
    pub fn registerHeap(_: *Gc, _: *Heap) void {}

    pub fn unregisterHeap(_: *Gc, _: *Heap) void {}

    /// A root slot to treat as weak this collection: `process_weak_refs` clears it if
    /// its object dies and repoints it if it moves. Only from inside the root walk.
    pub fn recordWeakRoot(_: *Gc, slot: *Value) void {
        mmtk_zruby_record_weak_slot(@intFromPtr(slot));
    }

    /// Join MMTk's finalizer table. Unlike the Zig collector, MMTk exposes no sweep
    /// the VM can hook, so an object that owns native state has to say so up front.
    /// See `mmtk_ffi.registerFinalizer` for what that costs.
    pub fn registerFinalizer(_: *Gc, obj: Value) void {
        std.debug.assert(obj.isHeapObject());
        mmtk.registerFinalizer(obj.raw());
    }

    /// Where `v` is now, during a collection that may have moved it already.
    pub fn forwarded(v: Value) Value {
        return Value.fromRaw(mmtk.forwarded(v.raw()));
    }
};

/// MMTk root registration. The collector runs on a GC worker thread and asks the
/// mutator for its roots via the `zruby_scan_roots` export in `gc_roots.zig`, which
/// walks every source registered here. Referenced only under `-Dgc=mmtk`
/// (comptime-pruned otherwise, so neither this nor `gc_roots.zig` enters the
/// default binary).
///
/// The source's type is erased to `*anyopaque` because `RootWalker` is a plain fn
/// pointer, and `register` takes `anytype`. `register` recovers the type by
/// instantiating `Walker(T)`, whose `walk` casts back before calling `forEachRoot`.
const mmtk_roots = struct {
    const gc_roots = @import("gc_roots.zig");

    fn register(roots: anytype) usize {
        const T = @TypeOf(roots);
        const after_collect: ?gc_roots.AfterCollect = if (@typeInfo(T) == .pointer and @hasDecl(std.meta.Child(T), "afterCollect"))
            Walker(T).afterCollect
        else
            null;
        return gc_roots.addRootSource(.{
            .ctx = roots,
            .walk = Walker(T).walk,
            .after_collect = after_collect,
        });
    }

    fn unregister(slot: usize) void {
        gc_roots.removeRootSource(slot);
    }

    fn Walker(comptime T: type) type {
        return struct {
            fn walk(ctx: *anyopaque, major: bool, visit_ctx: *anyopaque, visit: gc_roots.CVisit) void {
                const roots: T = @ptrCast(@alignCast(ctx));
                // Bridge the source's comptime-visit contract to the C callback:
                // hand MMTk the address of each root slot (heap objects only;
                // `forEachRoot` skips immediates).
                const Bridge = struct {
                    visit: gc_roots.CVisit,
                    visit_ctx: *anyopaque,
                    fn f(self: *@This(), slot: *Value) void {
                        self.visit(self.visit_ctx, @intFromPtr(slot));
                    }
                };
                var bridge = Bridge{ .visit = visit, .visit_ctx = visit_ctx };
                if (comptime @typeInfo(T) == .pointer and @hasDecl(std.meta.Child(T), "forEachRootWithKind")) {
                    roots.forEachRootWithKind(major, &bridge, Bridge.f);
                } else {
                    roots.forEachRoot(&bridge, Bridge.f);
                }
            }

            fn afterCollect(ctx: *anyopaque, major: bool) void {
                const roots: T = @ptrCast(@alignCast(ctx));
                roots.afterCollect(major);
            }
        };
    }
};

extern fn mmtk_zruby_record_weak_slot(slot_addr: usize) void;
