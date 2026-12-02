const std = @import("std");
const sampler = @import("../sampler.zig");
const build_options = @import("build_options");
const Value = @import("../value.zig").Value;
const RString = @import("../string.zig").RString;
const RClass = @import("../class.zig").RClass;
const RArray = @import("../array.zig").RArray;
const ArrayBuffer = @import("../array.zig").ArrayBuffer;
const RISeq = @import("../iseq.zig").RISeq;
const RRange = @import("../range.zig").RRange;
const object = @import("../object.zig");
const IdentityHash = @import("../hash.zig").IdentityHash;
const Heap = @import("../heap.zig").Heap;
const Process = @import("../process.zig").Process;
const Runtime = @import("../runtime.zig").Runtime;

/// Words in the first to-space: 256 KiB.
const initial_space_words: usize = 32 * 1024;

const poison: u64 = 0xAAAA_AAAA_AAAA_AAAA;

/// One bit per word of a `Space`.
const Bits = struct {
    masks: []u64,

    fn init(mem: std.mem.Allocator, words: usize) !Bits {
        const masks = try mem.alloc(u64, (words + 63) / 64);
        @memset(masks, 0);
        return .{ .masks = masks };
    }

    fn deinit(self: Bits, mem: std.mem.Allocator) void {
        mem.free(self.masks);
    }

    fn set(self: Bits, i: usize) void {
        self.masks[i / 64] |= @as(u64, 1) << @intCast(i % 64);
    }

    fn unset(self: Bits, i: usize) void {
        self.masks[i / 64] &= ~(@as(u64, 1) << @intCast(i % 64));
    }

    fn isSet(self: Bits, i: usize) bool {
        return self.masks[i / 64] & (@as(u64, 1) << @intCast(i % 64)) != 0;
    }

    /// Clears the bits for the first `words` words.
    fn clear(self: Bits, words: usize) void {
        @memset(self.masks[0 .. (words + 63) / 64], 0);
    }

    /// The first set bit in `from..limit`, or `limit`.
    fn next(self: Bits, from: usize, limit: usize) usize {
        var i = from;
        while (i < limit) {
            const word = self.masks[i / 64] >> @intCast(i % 64);
            if (word != 0) return @min(limit, i + @ctz(word));
            i = (i / 64 + 1) * 64;
        }
        return limit;
    }
};

/// A bump-allocated region. A set bit in `starts` marks the first word of each cell,
/// so a walk finds every cell and its extent without asking the object model, and a
/// reference can be checked against it.
const Space = struct {
    words: []u64,
    /// Words handed out.
    hp: usize = 0,
    starts: Bits,
    /// During a collection: the cells whose first word now holds their new address.
    forwarded: Bits,
    /// Kept after a collection for the pinned cells in it. Nothing is allocated here,
    /// `starts` marks only those cells, and their extents are in `Gc.pinned_cells`.
    retained: bool = false,

    fn create(mem: std.mem.Allocator, words: usize) !*Space {
        const space = try mem.create(Space);
        errdefer mem.destroy(space);
        const buf = try mem.alloc(u64, words);
        errdefer mem.free(buf);
        @memset(buf, poison);
        const starts = try Bits.init(mem, words);
        errdefer starts.deinit(mem);
        space.* = .{ .words = buf, .starts = starts, .forwarded = try Bits.init(mem, words) };
        return space;
    }

    fn destroy(self: *Space, mem: std.mem.Allocator) void {
        mem.free(self.words);
        self.starts.deinit(mem);
        self.forwarded.deinit(mem);
        mem.destroy(self);
    }

    fn base(self: *const Space) usize {
        return @intFromPtr(self.words.ptr);
    }

    fn indexOf(self: *const Space, addr: usize) usize {
        return (addr - self.base()) / @sizeOf(u64);
    }

    fn cell(self: *const Space, i: usize) Value {
        return Value.fromRaw(@intFromPtr(&self.words[i]));
    }

    /// Whether a cell starts at `addr`.
    fn holdsCell(self: *const Space, addr: usize) bool {
        if (addr < self.base() or addr % @sizeOf(u64) != 0) return false;
        const i = self.indexOf(addr);
        return i < self.hp and self.starts.isSet(i);
    }

    /// Words from the cell at `i` to the next one. Not for a retained space.
    fn extent(self: *const Space, i: usize) usize {
        return self.starts.next(i + 1, self.hp) - i;
    }

    fn bump(self: *Space, n: usize) ?[]u64 {
        if (self.words.len - self.hp < n) return null;
        self.starts.set(self.hp);
        defer self.hp += n;
        return self.words[self.hp..][0..n];
    }
};

/// A monotonic nanosecond reading, for the collection timer behind `GC.total_time`.
/// This Zig's `std.time` carries only constants, so it is the same `clock_gettime`
/// call `Process.clock_gettime` makes — and the one CRuby's MMTk binding makes to
/// time a collection. `CLOCK_MONOTONIC` with a valid pointer has no failure mode.
fn monotonicNs() u64 {
    var ts: std.c.timespec = undefined;
    std.debug.assert(std.c.clock_gettime(.MONOTONIC, &ts) == 0);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// A semi-space copying collector, after
/// https://wingolog.org/archives/2022/12/10/a-simple-semi-space-collector — the in-Zig
/// stand-in for an MMTk `SemiSpace` plan, written against the same three VM hooks
/// the MMTk binding uses:
///
///   * roots        — `anytype.forEachRoot(ctx, visit)` (`vm.interpreter.VM`)
///   * object graph — `object.forEachReference` (MMTk `Scanning::scan_object`)
///   * finalization — `registerFinalizer` + `object.finalize`
///
/// Cells are bump-allocated in to-space. A collection condemns it, copies every
/// cell reachable from the roots into a fresh to-space, and Cheney-scans the copies
/// for the cells they reach, so the gray set is the words between the scan pointer
/// and the allocation pointer. A copied cell's first word holds its new address, and
/// a bit in the side table `Space.forwarded` says so; the header stays VM state.
///
/// Every survivor moves on every collection, so with `gc_stress` (collect at every
/// allocation) the whole suite becomes a rooting-bug detector: a stale `*T` or
/// interior slice held across an allocation reads a poisoned old copy instead of a
/// plausible stale one. That hostility is the point. This collector's job is to
/// falsify the VM's rooting discipline, not to model what MMTk will actually run.
///
/// Pinned cells stay put. The space holding one is kept, unallocatable, until no
/// pinned cell in it survives.
pub const Gc = struct {
    pub const heap_growth: usize = 2;

    /// Where spaces and the collector's own tables come from. Never single cells, so
    /// the testing allocator's checks stay cheap under test.
    backing: std.mem.Allocator,
    heap_lock: std.Io.Mutex = .init,

    /// Where cells are allocated.
    to: *Space,
    /// A condemned space, poisoned, waiting to be the next to-space.
    spare: ?*Space = null,
    /// Spaces condemned along with `to` at the next collection: ones that filled up
    /// before a collection could make room, and retained ones.
    old: std.ArrayList(*Space) = .empty,
    /// The least a new to-space gets: the live words times `heap_growth`, so
    /// amortized GC cost stays proportional to live size.
    space_words: usize = initial_space_words,
    /// Cells allocated and not yet found dead.
    live_cells: usize = 0,

    /// Allocation-driven collection trigger, besides a full to-space. `alloc` *sets*
    /// this under `gc_stress`; `afterCollect` clears it.
    ///
    /// Arming and collecting are one allocation apart, deliberately: the request
    /// is raised at the *end* of `alloc`, where the new cell is allocated but not
    /// yet reachable from any root, and serviced at the *start* of the next one,
    /// where the caller has had its chance to root it. `requestGc` (the `GC.start`
    /// hook) arms it directly for the same reason.
    gc_requested: bool = false,
    /// Ruby's `GC.stress`: arm after *every* allocation. Off in production;
    /// `-Dgc-stress` flips the default so the whole suite asks for the collector at
    /// maximum frequency.
    gc_stress: bool = build_options.gc_stress,

    /// Nanoseconds spent inside `collect`, which `GC.total_time` reports. CRuby
    /// measures the same way — its MMTk binding times the stop-the-world span in
    /// `gc/mmtk/mmtk.c` rather than asking the collector.
    total_time_ns: u64 = 0,

    /// Check that every traced reference edge went through `Heap.writeRef`.
    /// `-Dgc-verify-barriers` flips the default. See `sanctioned`.
    gc_verify_barriers: bool = build_options.gc_verify_barriers,
    /// Whether a barrier violation panics as well as counting. On by default: a
    /// bypassed store is a bug, and the point of the check is to stop at the
    /// collection that noticed rather than at the corruption three cycles later.
    /// The test for the failure path itself clears this, since a panic is not a
    /// thing a Zig test can catch.
    gc_verify_strict: bool = true,
    /// Survivors copied, cumulative across collections.
    relocations: usize = 0,

    /// Reference edges found unsanctioned, cumulative across collections. The
    /// observable half of the check — `gc_verify_strict = false` turns the verifier
    /// from an assertion into a measurement, which is the only way to test it.
    barrier_violations: usize = 0,

    /// Barrier verification (`gc_verify_barriers`): slot address -> the value
    /// `writeRef` last stored there. Rebuilt from the live edge set at the end of
    /// every collection, so it never holds an entry for a slot in a dead cell.
    ///
    /// Keyed on the *value*, not on a "the barrier fired for this slot since the
    /// last GC" flag. A flag would have to be cleared each cycle and would then
    /// false-positive on every stable edge. Recording what the barrier last
    /// sanctioned lets a stable edge validate for free, and still catches an
    /// overwrite: a raw `slot.* =` changes the value without updating this table.
    sanctioned: std.AutoHashMapUnmanaged(usize, u64) = .empty,

    /// Side metadata: the address of every pinned object — "do not relocate this".
    /// The counterpart to MMTk's `LOCAL_PINNING_BIT_SPEC`, which is likewise on the
    /// side. Not cleared between collections: a pin outlives the cycle that observed
    /// it, and is dropped only by `unpin` or by the cell dying.
    pins: std.AutoHashMapUnmanaged(usize, void) = .empty,
    /// The pinned cells that survived the last collection, and each one's words.
    pinned_cells: std.AutoHashMapUnmanaged(usize, usize) = .empty,
    /// The same, for the collection under way.
    pinned_next: std.AutoHashMapUnmanaged(usize, usize) = .empty,
    /// Pinned cells reached but not yet scanned. They are not in to-space, so the
    /// Cheney scan never gets to them.
    worklist: std.ArrayList(Value) = .empty,
    /// The weak slots of every cell scanned this cycle (`object.forEachWeakReference`),
    /// cleared or repointed once the trace is done.
    weak_slots: std.ArrayList(*Value) = .empty,
    /// Every cell given to `registerFinalizer` and not yet finalized.
    finalizable: std.ArrayList(Value) = .empty,
    /// Guards `finalizable` and `pins` against Ractors registering at once. Nothing
    /// under it allocates or reaches a safepoint, so a collection never waits on it.
    side_lock: std.atomic.Mutex = .unlocked,

    /// The cell whose references are being forwarded, for the dangling-reference
    /// report. `absent` while the roots are.
    scanning: Value = Value.absent,

    /// Reentrancy guard. `collect` allocates its scratch through `backing`
    /// directly and never through `alloc`.
    in_collection: bool = false,

    /// The registered mutator root source, type-erased. `register` takes
    /// `anytype`, so the concrete type exists only there; it is recovered by
    /// instantiating a monomorphized `Walker(T).walk` that casts `root_ctx` back
    /// before calling `forEachRoot`. Same shape as `mmtk.zig`'s `mmtk_roots`,
    /// minus the C ABI bridge.
    root_ctx: ?*anyopaque = null,
    root_walk: ?RootWalk = null,
    after_collect_hook: ?*const fn (*anyopaque) void = null,

    pub const VisitSlot = *const fn (visit_ctx: *anyopaque, slot: *Value) void;
    const RootWalk = *const fn (roots: *anyopaque, visit_ctx: *anyopaque, visit: VisitSlot) void;

    pub const Stats = struct {
        /// Objects reclaimed this collection.
        freed: usize,
        /// Objects still live after this collection.
        live: usize,
    };

    pub fn init(mem: std.mem.Allocator) !*Gc {
        const gc = try mem.create(Gc);
        errdefer mem.destroy(gc);
        gc.* = .{ .backing = mem, .to = try Space.create(mem, initial_space_words) };
        return gc;
    }

    pub fn beforeFork(_: *Gc) void {}
    pub fn afterFork(_: *Gc) void {}

    /// Register the mutator's root source for the VM's whole life — mutator and
    /// permanent roots alike, since `VM.forEachRoot` walks both. `alloc` collects
    /// with no `roots` argument, so the root set has to be discoverable from the `Gc`.
    pub fn register(self: *Gc, roots: anytype) void {
        self.root_ctx = roots;
        self.root_walk = Walker(@TypeOf(roots)).walk;
        if (@typeInfo(@TypeOf(roots)) == .pointer and @hasDecl(std.meta.Child(@TypeOf(roots)), "afterCollect")) {
            self.after_collect_hook = struct {
                fn f(ctx: *anyopaque) void {
                    const r: @TypeOf(roots) = @ptrCast(@alignCast(ctx));
                    r.afterCollect();
                }
            }.f;
        } else {
            self.after_collect_hook = null;
        }
    }

    /// A no-op: this collector belongs to its `Process`, and `deinit` frees every cell.
    pub fn reclaimAll(_: *Gc, _: ?*Heap) void {}

    pub fn bindMutator(_: *Gc, _: *Heap) void {}

    pub fn destroyMutator(_: *Gc, _: *Heap) void {}

    pub fn unregister(self: *Gc) void {
        self.root_ctx = null;
        self.root_walk = null;
        self.after_collect_hook = null;
    }

    /// No-ops: `allocCell` hands its `*Heap` to `alloc` on every call, so this
    /// collector reaches the handles directly. MMTk pulls roots across the C ABI
    /// from a worker thread, so the pair stays on the interface.
    pub fn registerHeap(_: *Gc, _: *Heap) void {}
    pub fn unregisterHeap(_: *Gc, _: *Heap) void {}

    /// A copying collector never visits a dead cell, so the ones that own native
    /// state are listed here and checked after each trace.
    pub fn registerFinalizer(self: *Gc, obj: Value) void {
        self.lockSide();
        defer self.side_lock.unlock();
        self.finalizable.append(self.backing, obj) catch @panic("GC OOM");
    }

    fn lockSide(self: *Gc) void {
        while (!self.side_lock.tryLock()) std.Thread.yield() catch {};
    }

    /// Forbid relocation of `obj` until `unpin`. Returns true when this call is what
    /// pinned it — see `Heap.pin` for the contract the two backends share.
    pub fn pin(self: *Gc, obj: Value) bool {
        std.debug.assert(obj.isHeapObject());
        self.lockSide();
        defer self.side_lock.unlock();
        const gop = self.pins.getOrPut(self.backing, obj.raw()) catch @panic("GC OOM");
        return !gop.found_existing;
    }

    pub fn unpin(self: *Gc, obj: Value) bool {
        std.debug.assert(obj.isHeapObject());
        self.lockSide();
        defer self.side_lock.unlock();
        return self.pins.remove(obj.raw());
    }

    pub fn isPinned(self: *Gc, obj: Value) bool {
        std.debug.assert(obj.isHeapObject());
        self.lockSide();
        defer self.side_lock.unlock();
        return self.pins.contains(obj.raw());
    }

    fn Walker(comptime T: type) type {
        return struct {
            fn walk(roots_ptr: *anyopaque, visit_ctx: *anyopaque, visit: VisitSlot) void {
                const roots: T = @ptrCast(@alignCast(roots_ptr));
                const Bridge = struct {
                    visit: VisitSlot,
                    visit_ctx: *anyopaque,
                    fn f(self: *@This(), slot: *Value) void {
                        self.visit(self.visit_ctx, slot);
                    }
                };
                var bridge = Bridge{ .visit = visit, .visit_ctx = visit_ctx };
                roots.forEachRoot(&bridge, Bridge.f);
            }
        };
    }

    /// The registered root source, wrapped so it satisfies the same duck-typed
    /// `forEachRoot` contract `collect` expects of an explicit one.
    const RegisteredRoots = struct {
        gc: *Gc,

        fn forEachRoot(self: *RegisteredRoots, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
            comptime std.debug.assert(@typeInfo(@TypeOf(ctx)) == .pointer);
            const walk = self.gc.root_walk orelse return;
            const roots = self.gc.root_ctx orelse return;
            const Bridge = struct {
                fn f(visit_ctx: *anyopaque, slot: *Value) void {
                    visit(@ptrCast(@alignCast(visit_ctx)), slot);
                }
            };
            walk(roots, ctx, Bridge.f);
        }
    };

    /// Collect against whatever `register` published — the entry point `alloc`
    /// uses, since it has no `roots` of its own.
    pub fn collectRegistered(self: *Gc, heap: *Heap) Stats {
        var roots = RegisteredRoots{ .gc = self };
        return self.collect(heap, &roots);
    }

    /// Allocate one object cell of `size` bytes, 8-byte aligned. The returned slice
    /// is the raw cell; the caller writes the header.
    ///
    /// **Collects on the way in, before the new cell exists**, when one is armed or
    /// to-space is full: that is the safepoint `Heap.scope` is documented against,
    /// where anything the caller means to keep is already held. Collecting after the
    /// cell is handed out would lose it, since nothing roots it yet.
    pub inline fn tryFastAlloc(_: *Gc, _: *Heap, _: usize) ?[]u64 {
        return null;
    }

    pub fn alloc(self: *Gc, heap: *Heap, size: usize) ![]u64 {
        self.lockHeap(heap.rt);
        defer self.unlockHeap(heap.rt);
        const n = @max(1, (size + 7) / 8);
        if (self.gc_requested) self.collectAtSafepoint(heap);
        const words = self.to.bump(n) orelse blk: {
            self.collectAtSafepoint(heap);
            break :blk self.to.bump(n) orelse try self.retireTo(n);
        };
        self.live_cells += 1;
        // Arm the *next* allocation rather than collecting now — see above.
        if (self.gc_stress) self.gc_requested = true;
        return words;
    }

    fn lockHeap(self: *Gc, rt: *Runtime) void {
        rt.shared.barrier.lock(rt, &self.heap_lock);
    }

    fn unlockHeap(self: *Gc, rt: *Runtime) void {
        self.heap_lock.unlock(rt.io);
    }

    fn collectAtSafepoint(self: *Gc, heap: *Heap) void {
        if (self.root_walk == null) return;
        heap.stopWorld();
        defer heap.restartWorld();
        const stats = self.collectRegistered(heap);
        self.afterCollect(stats.live);
    }

    /// `GC.start`: collect now, from outside an allocation.
    pub fn collectNow(self: *Gc, heap: *Heap) void {
        self.lockHeap(heap.rt);
        defer self.unlockHeap(heap.rt);
        self.collectAtSafepoint(heap);
    }

    /// Start a fresh to-space with room for `n` words, condemning the full one with
    /// the next. For a to-space still full after a collection, or with no roots to
    /// collect against.
    fn retireTo(self: *Gc, n: usize) ![]u64 {
        const fresh = try Space.create(self.backing, @max(self.space_words, n));
        errdefer fresh.destroy(self.backing);
        try self.old.append(self.backing, self.to);
        self.to = fresh;
        return fresh.bump(n).?;
    }

    pub fn writeRef(self: *Gc, heap: *Heap, obj: Value, slot: *Value, value: Value) void {
        slot.* = value;
        self.recordWrite(heap, obj, slot, value);
    }

    pub fn publishRef(self: *Gc, heap: *Heap, obj: Value, slot: *Value, value: Value) void {
        @atomicStore(Value, slot, value, .release);
        self.recordWrite(heap, obj, slot, value);
    }

    fn recordWrite(self: *Gc, _: *Heap, obj: Value, slot: *Value, value: Value) void {
        _ = obj;
        if (!self.gc_verify_barriers) return;
        // Immediates are recorded like anything else. A slot holding one is not an
        // edge and the tracer never visits it, so the entry is inert — but recording
        // it means overwriting a reference *with* an immediate leaves no stale entry.
        self.sanctioned.put(self.backing, @intFromPtr(slot), value.raw()) catch @panic("GC OOM");
    }

    /// Nanoseconds spent collecting, ever. The counter behind `GC.total_time`.
    pub fn totalTimeNs(self: *const Gc) u64 {
        return self.total_time_ns;
    }

    /// Number of live object cells currently tracked — a cheap handle for tests
    /// to observe what a collection reclaimed.
    pub fn cellCount(self: *const Gc) usize {
        return self.live_cells;
    }

    /// Whether a cell starts at `v`'s address. Every collection moves every unpinned
    /// survivor, so a `Value` held across one in a Zig local reads as not live.
    /// Zig-collector only — MMTk owns liveness and exposes none.
    pub fn isLive(self: *const Gc, v: Value) bool {
        if (!v.isHeapObject()) return false;
        if (self.to.holdsCell(v.raw())) return true;
        for (self.old.items) |space| if (space.holdsCell(v.raw())) return true;
        return false;
    }

    /// Ask for a collection regardless of heap size — the hook behind an explicit
    /// `GC.start`. Records the request only; `afterCollect` retires it.
    pub fn requestGc(self: *Gc, _: *Heap) void {
        self.gc_requested = true;
    }

    /// Clear the trigger after a collection. `collect` sizes the next to-space itself.
    pub fn afterCollect(self: *Gc, _: usize) void {
        self.gc_requested = false;
        if (self.after_collect_hook) |hook| {
            if (self.root_ctx) |ctx| hook(ctx);
        }
    }

    pub fn deinit(self: *Gc, mem: std.mem.Allocator) void {
        for (self.finalizable.items) |v| object.finalize(v);
        self.finalizable.deinit(self.backing);
        self.to.destroy(self.backing);
        if (self.spare) |space| space.destroy(self.backing);
        for (self.old.items) |space| space.destroy(self.backing);
        self.old.deinit(self.backing);
        self.pins.deinit(self.backing);
        self.pinned_cells.deinit(self.backing);
        self.pinned_next.deinit(self.backing);
        self.worklist.deinit(self.backing);
        self.weak_slots.deinit(self.backing);
        self.sanctioned.deinit(self.backing);
        mem.destroy(self);
    }

    /// The condemned space holding a cell at `addr`, if any.
    fn condemnedSpaceOf(self: *const Gc, addr: usize) ?*Space {
        for (self.old.items) |space| if (space.holdsCell(addr)) return space;
        return null;
    }

    fn extentOf(self: *const Gc, space: *const Space, i: usize) usize {
        if (space.retained) return self.pinned_cells.get(space.cell(i).raw()).?;
        return space.extent(i);
    }

    /// Wingo's `visit_field`: point `slot` at its cell's copy, copying it first if
    /// this is the first edge to reach it.
    fn forward(self: *Gc, slot: *Value) void {
        std.debug.assert(slot.isHeapObject());
        const addr = slot.raw();
        // A slot visited twice already names a copy.
        if (self.to.holdsCell(addr)) return;
        // Every address reached from a root or a reference slot must be a cell this
        // collector handed out. It is the cheapest possible statement of the rooting
        // invariant, and it is where a violation is still attributable: one
        // allocation later the address has been recycled or poisoned, and the failure
        // surfaces as a corrupt `layout` byte with no way back to the slot that named it.
        const space = self.condemnedSpaceOf(addr) orelse {
            if (self.scanning == Value.absent) {
                std.debug.print("GC: root slot @0x{x}", .{@intFromPtr(slot)});
            } else {
                std.debug.print("GC: {s}@0x{x} slot +{d}", .{
                    @tagName(self.scanning.header().bits.layout),
                    self.scanning.raw(),
                    @intFromPtr(slot) -% self.scanning.raw(),
                });
            }
            std.debug.print(
                " names 0x{x}, which is not a live cell — " ++
                    "something held a Value across an allocation without rooting it\n",
                .{addr},
            );
            @panic("traced a dangling reference");
        };
        const i = space.indexOf(addr);
        if (space.forwarded.isSet(i)) {
            slot.* = Value.fromRaw(space.words[i]);
            return;
        }
        if (self.pins.contains(addr)) return self.keepPinned(space, i);
        slot.* = self.copy(space, i);
    }

    fn copy(self: *Gc, space: *Space, i: usize) Value {
        const old = space.cell(i);
        if (self.gc_verify_barriers) self.verifyEdges(old);
        const n = self.extentOf(space, i);
        std.debug.assert(object.sizeOf(old) <= n * @sizeOf(u64));
        // One word longer if this object owes an identity hash: the value the
        // mutator saw came from the old address, so the move is the last chance to
        // fix it (`object.identityHash`).
        const owes_hash = object.needsHashField(old);
        const moved = self.to.bump(n + @intFromBool(owes_hash)) orelse @panic("GC: to-space overflow");
        @memcpy(moved[0..n], space.words[i..][0..n]);
        const new = Value.fromRaw(@intFromPtr(moved.ptr));
        if (owes_hash) object.installIdentityHash(new, old.raw());
        space.words[i] = new.raw();
        space.forwarded.set(i);
        self.relocations += 1;
        self.live_cells += 1;
        return new;
    }

    /// A pinned cell stays where it is and is scanned from the worklist instead.
    fn keepPinned(self: *Gc, space: *Space, i: usize) void {
        const obj = space.cell(i);
        const gop = self.pinned_next.getOrPut(self.backing, obj.raw()) catch @panic("GC OOM");
        if (gop.found_existing) return;
        gop.value_ptr.* = self.extentOf(space, i);
        if (self.gc_verify_barriers) self.verifyEdges(obj);
        self.live_cells += 1;
        self.worklist.append(self.backing, obj) catch @panic("GC OOM");
    }

    /// Wingo's `process`: forward every reference a copied or pinned cell holds.
    fn scan(self: *Gc, obj: Value) void {
        self.scanning = obj;
        defer self.scanning = Value.absent;
        object.forEachReference(obj, self, forward);
        object.forEachWeakReference(obj, self, struct {
            fn f(gc: *Gc, slot: *Value) void {
                gc.weak_slots.append(gc.backing, slot) catch @panic("GC OOM");
            }
        }.f);
    }

    /// Where a condemned cell lives on after the trace, or null if it died.
    fn survivorOf(self: *const Gc, v: Value) ?Value {
        if (self.to.holdsCell(v.raw())) return v;
        const space = self.condemnedSpaceOf(v.raw()) orelse return null;
        const i = space.indexOf(v.raw());
        if (space.forwarded.isSet(i)) return Value.fromRaw(space.words[i]);
        if (self.pinned_next.contains(v.raw())) return v;
        return null;
    }

    /// Called on a cell's old copy, before it is forwarded: `sanctioned` is keyed on
    /// the slot addresses the mutator wrote through.
    fn verifyEdges(self: *Gc, parent: Value) void {
        const Ctx = struct { gc: *Gc, parent: Value };
        var ctx = Ctx{ .gc = self, .parent = parent };
        object.forEachReference(parent, &ctx, struct {
            fn f(c: *Ctx, slot: *Value) void {
                c.gc.verifyEdge(c.parent, slot);
            }
        }.f);
    }

    fn verifyEdge(self: *Gc, parent: Value, slot: *Value) void {
        const last = self.sanctioned.get(@intFromPtr(slot)) orelse return;
        const actual = slot.*.raw();
        if (last == actual) return;

        self.barrier_violations += 1;
        // Strict mode only: `zig build test` reports a test step as *failed* when the
        // test binary writes anything to stderr. Counting mode asserts on
        // `barrier_violations`; strict mode is the one that needs prose, because it
        // is about to abort.
        if (!self.gc_verify_strict) return;

        // A cell start plus a byte offset identifies the field, which a bare slot
        // address does not.
        std.debug.print(
            "GC: unsanctioned reference store: {s}@0x{x} slot +{d} holds 0x{x}, " ++
                "but the barrier last sanctioned 0x{x} — a raw `slot.* =` bypassed " ++
                "`Heap.writeRef`\n",
            .{
                @tagName(parent.header().bits.layout),
                parent.raw(),
                @intFromPtr(slot) - parent.raw(),
                actual,
                last,
            },
        );
        @panic("write barrier bypassed");
    }

    fn reseedSanctioned(self: *Gc) void {
        self.sanctioned.clearRetainingCapacity();
        const adopt = struct {
            fn f(gc: *Gc, slot: *Value) void {
                gc.sanctioned.put(gc.backing, @intFromPtr(slot), slot.*.raw()) catch
                    @panic("GC OOM");
            }
        }.f;
        self.reseedSpace(self.to, adopt);
        for (self.old.items) |space| self.reseedSpace(space, adopt);
    }

    fn reseedSpace(self: *Gc, space: *const Space, comptime adopt: fn (*Gc, *Value) void) void {
        var i = space.starts.next(0, space.hp);
        while (i < space.hp) : (i = space.starts.next(i + 1, space.hp)) {
            object.forEachReference(space.cell(i), self, adopt);
        }
    }

    pub fn collect(self: *Gc, _: *Heap, roots: anytype) Stats {
        std.debug.assert(!self.in_collection);
        self.in_collection = true;
        defer self.in_collection = false;
        // Collecting on the interpreter thread means a paused interpreter is a frozen
        // heap anyway; this only labels the samples that land here.
        sampler.gcBegin();
        defer sampler.gcEnd();

        const started = monotonicNs();
        defer self.total_time_ns += monotonicNs() - started;

        const before = self.live_cells;
        self.flip();

        self.worklist.clearRetainingCapacity();
        self.weak_slots.clearRetainingCapacity();
        self.pinned_next.clearRetainingCapacity();

        roots.forEachRoot(self, forward);

        // The Cheney scan: copies land at `to.hp`, so everything between `next` and
        // it is copied but not yet scanned.
        var next: usize = 0;
        while (true) {
            if (next < self.to.hp) {
                const n = self.to.extent(next);
                self.scan(self.to.cell(next));
                next += n;
            } else if (self.worklist.pop()) |obj| {
                self.scan(obj);
            } else break;
        }
        // Not generational: every collection is the whole heap.
        sampler.gcTraced(true);

        // Before the old copies are poisoned: the dead cells are still there to
        // finalize, and a forwarded one's new address is in its first word.
        for (self.weak_slots.items) |slot| {
            if (slot.isHeapObject()) slot.* = self.survivorOf(slot.*) orelse Value.qnil;
        }
        self.runFinalizers();
        self.releaseCondemned();

        self.space_words = @max(initial_space_words, self.to.hp * heap_growth);
        if (self.gc_verify_barriers) self.reseedSanctioned();

        return .{ .freed = before - self.live_cells, .live = self.live_cells };
    }

    /// Condemn every space and start a to-space with room for all of their words,
    /// plus an identity-hash word for each cell.
    fn flip(self: *Gc) void {
        self.old.append(self.backing, self.to) catch @panic("GC OOM");
        var need = self.live_cells;
        for (self.old.items) |space| {
            need += space.hp;
            space.forwarded.clear(space.hp);
        }
        need = std.mem.alignForward(usize, @max(need, self.space_words), initial_space_words);
        self.to = blk: {
            if (self.spare) |space| {
                self.spare = null;
                if (space.words.len >= need) break :blk space;
                space.destroy(self.backing);
            }
            break :blk Space.create(self.backing, need) catch @panic("GC OOM");
        };
        self.live_cells = 0;
    }

    fn runFinalizers(self: *Gc) void {
        var keep: usize = 0;
        for (self.finalizable.items) |v| {
            if (self.survivorOf(v)) |moved| {
                self.finalizable.items[keep] = moved;
                keep += 1;
            } else object.finalize(v);
        }
        self.finalizable.shrinkRetainingCapacity(keep);
    }

    /// Poison every condemned space, so a pointer the VM failed to re-derive reads as
    /// obvious garbage rather than as a plausible stale copy. One holding a pinned
    /// survivor is kept with only those cells intact; one of the rest becomes the
    /// spare.
    fn releaseCondemned(self: *Gc) void {
        // Pins on dead cells go, or a stale entry would pin whatever new object
        // landed on a recycled address.
        self.pins.clearRetainingCapacity();
        var it = self.pinned_next.keyIterator();
        while (it.next()) |addr| self.pins.put(self.backing, addr.*, {}) catch @panic("GC OOM");

        var keep: usize = 0;
        for (self.old.items) |space| {
            if (self.holdsPinnedSurvivor(space)) {
                self.retainForPins(space);
                self.old.items[keep] = space;
                keep += 1;
                continue;
            }
            @memset(space.words[0..space.hp], poison);
            space.starts.clear(space.hp);
            space.hp = 0;
            space.retained = false;
            if (self.spare) |spare| {
                if (spare.words.len >= space.words.len) {
                    space.destroy(self.backing);
                    continue;
                }
                spare.destroy(self.backing);
            }
            self.spare = space;
        }
        self.old.shrinkRetainingCapacity(keep);
        std.mem.swap(std.AutoHashMapUnmanaged(usize, usize), &self.pinned_cells, &self.pinned_next);
    }

    fn holdsPinnedSurvivor(self: *const Gc, space: *const Space) bool {
        var it = self.pinned_next.keyIterator();
        while (it.next()) |addr| {
            if (addr.* >= space.base() and addr.* < space.base() + space.words.len * @sizeOf(u64)) return true;
        }
        return false;
    }

    /// Poison every cell in `space` but its pinned survivors, which stay its only cells.
    fn retainForPins(self: *Gc, space: *Space) void {
        var at = space.starts.next(0, space.hp);
        while (at < space.hp) {
            const following = space.starts.next(at + 1, space.hp);
            const addr = space.cell(at).raw();
            if (!self.pinned_next.contains(addr)) {
                // A retained space's gaps are poisoned already; its cells are only
                // as long as `pinned_cells` says.
                const end = if (space.retained) at + self.pinned_cells.get(addr).? else following;
                @memset(space.words[at..end], poison);
                space.starts.unset(at);
            }
            at = following;
        }
        space.retained = true;
    }
};

const testing = std.testing;

/// A `Gc` with stress and barrier checks off, whatever the build flags made the
/// default. The tests below count what one collection frees, which a collection at
/// every allocation of the setup would throw off.
fn plainGc() !*Gc {
    var gc = try Gc.init(testing.allocator);
    gc.gc_stress = false;
    gc.gc_verify_barriers = false;
    return gc;
}

/// A minimal root source for tests: a fixed set of `Value` slots, exposing the
/// same `forEachRoot` contract `vm.interpreter.VM` does. Keeps the GC tests free
/// of the compiler and the VM.
const Roots = struct {
    slots: []Value,
    fn forEachRoot(self: *Roots, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        for (self.slots) |*slot| {
            if (slot.isHeapObject()) visit(ctx, slot);
        }
    }
};

// Most tests below collect once before making their garbage, so the count the next
// collection frees is exactly theirs and not the bootstrap's.

test "a collection copies the rooted objects and frees the rest" {
    const proc = try Process.initWithGc(testing.allocator, try plainGc());
    defer proc.deinit(testing.allocator);
    const heap = proc.runtime().heap;
    const gc = heap.gc;

    const scope = proc.newScope();
    defer scope.release();
    const keep = scope.holdRef(try proc.newString("rooted"));
    _ = gc.collect(heap, proc.getVm());
    _ = try proc.newString("garbage 1"); // reachable from nothing
    _ = try proc.newString("garbage 2");

    const stats = gc.collect(heap, proc.getVm());
    try testing.expectEqual(2, stats.freed);
    try testing.expectEqual(gc.cellCount(), stats.live);
    try testing.expectEqualStrings("rooted", keep.get().cast(RString).slice());
}

test "tracing keeps objects reachable only transitively through an array" {
    const proc = try Process.initWithGc(testing.allocator, try plainGc());
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const heap = rt.heap;
    const gc = heap.gc;

    const scope = proc.newScope();
    defer scope.release();

    // Only the array is rooted (held); the inner string must survive via tracing
    // through the array's buffer (array -> buffer -> inner), and the unreachable one
    // must not.
    const arr = scope.holdRef(try RArray.init(rt, 2, Value.absent));
    try arr.get().cast(RArray).push(rt, try RString.init(rt, "held only by the array", Value.absent));
    _ = gc.collect(heap, proc.getVm());
    _ = try RString.init(rt, "unreachable", Value.absent);

    try testing.expectEqual(1, gc.collect(heap, proc.getVm()).freed);
    const inner = arr.get().cast(RArray).slice()[0];
    try testing.expect(gc.isLive(inner)); // reached two edges deep
    try testing.expectEqualStrings("held only by the array", inner.cast(RString).slice());
}

test "a reference cycle does not wedge the trace" {
    const proc = try Process.initWithGc(testing.allocator, try plainGc());
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const heap = rt.heap;
    const gc = heap.gc;

    const scope = proc.newScope();
    defer scope.release();

    // a <-> b, both reachable from a root; plus one piece of garbage.
    const a = scope.holdRef(try RArray.init(rt, 1, Value.absent));
    const b = scope.holdRef(try RArray.init(rt, 1, Value.absent));
    try a.get().cast(RArray).push(rt, b.get());
    try b.get().cast(RArray).push(rt, a.get()); // cycle
    _ = gc.collect(heap, proc.getVm());
    _ = try RArray.init(rt, 1, Value.absent); // unrooted: a handle and a buffer

    try testing.expectEqual(2, gc.collect(heap, proc.getVm()).freed);
    try testing.expect(gc.isLive(a.get()));
    try testing.expect(gc.isLive(b.get()));
    try testing.expectEqual(a.get(), b.get().cast(RArray).slice()[0]);
    try testing.expectEqual(b.get(), a.get().cast(RArray).slice()[0]);
}

test "tracing a range visits a heap bound and steps over an immediate one" {
    const proc = try Process.initWithGc(testing.allocator, try plainGc());
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const heap = rt.heap;
    const gc = heap.gc;

    const scope = proc.newScope();
    defer scope.release();

    // A String bound is an edge to follow; an Integer bound and the nil of an open
    // range (`(1..)`) are not references, and handing either to `forward` trips its
    // rooting assert.
    const lo = scope.holdRef(try proc.newString("a"));
    const hi = scope.holdRef(try proc.newString("z"));
    const strs = scope.holdRef(try RRange.init(rt, rt.cRange, lo.get(), hi.get(), false));
    const open = scope.holdRef(try RRange.init(rt, rt.cRange, Value.fromInt(1), Value.qnil, false));

    _ = gc.collect(heap, proc.getVm());

    try testing.expect(gc.isLive(strs.get().cast(RRange).begin));
    try testing.expectEqual(lo.get(), strs.get().cast(RRange).begin);
    try testing.expectEqualStrings("a", strs.get().cast(RRange).begin.cast(RString).slice());
    try testing.expectEqual(Value.fromInt(1), open.get().cast(RRange).begin);
    try testing.expectEqual(Value.qnil, open.get().cast(RRange).end);
}

test "a requested collection is armed, then retired by afterCollect" {
    const proc = try Process.initWithGc(testing.allocator, try plainGc());
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const heap = rt.heap;
    const gc = heap.gc;

    const scope = proc.newScope();
    defer scope.release();
    const keep = scope.holdRef(try RString.init(rt, "survivor", Value.absent));
    _ = gc.collect(heap, proc.getVm());
    _ = try RString.init(rt, "garbage", Value.absent);
    // Plain settings, so nothing armed a collection on its own.
    try testing.expect(!gc.gc_requested);

    // The hook behind `GC.start`. All it does is record the wish; whoever runs the
    // collector is the one who acts on it.
    gc.requestGc(heap);
    try testing.expect(gc.gc_requested);

    try testing.expectEqual(1, gc.collect(heap, proc.getVm()).freed);
    try testing.expect(gc.isLive(keep.get()));

    // Collecting does *not* clear the request — `afterCollect` does.
    try testing.expect(gc.gc_requested);
    gc.afterCollect(gc.cellCount());
    try testing.expect(!gc.gc_requested);

    // `GC.stress`: arm after *every* allocation, however small the heap.
    gc.gc_stress = true;
    _ = try RString.init(rt, "armed the moment it exists", Value.absent);
    try testing.expect(gc.gc_requested);
    gc.gc_stress = false;
}

test "an armed collection runs at the next allocation, before the new cell exists" {
    const proc = try Process.initWithGc(testing.allocator, try plainGc());
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const gc = rt.heap.gc;

    const scope = proc.newScope();
    defer scope.release();
    const keep = scope.holdRef(try RString.init(rt, "survivor", Value.absent));
    const before = keep.get();
    const copies = gc.relocations;

    gc.requestGc(rt.heap);
    const fresh = try RString.init(rt, "allocated after", Value.absent);

    try testing.expect(!gc.gc_requested);
    try testing.expect(gc.relocations > copies);
    try testing.expect(keep.get() != before);
    try testing.expect(gc.isLive(fresh));
    try testing.expectEqualStrings("allocated after", fresh.cast(RString).slice());
}

test "a class with no name in the table lives and dies with its instances" {
    const proc = try Process.initWithGc(testing.allocator, try plainGc());
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const heap = rt.heap;
    const gc = heap.gc;

    // What `Class.new` produces: a class the runtime has no name for and does not
    // root. A class *table* could not express this — an entry indexed by an
    // ever-growing id is a strong root, so a program generating classes at runtime
    // would never be able to reclaim one.
    _ = gc.collect(heap, proc.getVm());
    const base = gc.cellCount();
    {
        // Rooting only the *instance*: the class survives because the instance's header
        // references it, traced by `forEachReference` like any other slot.
        const scope = proc.newScope();
        defer scope.release();
        const anon = try RClass.init(rt, Value.qnil, Value.absent, Value.absent);
        const inst = scope.holdRef(try RString.init(rt, "an instance", anon));
        _ = gc.collect(heap, proc.getVm());
        const cls = inst.get().header().class;
        try testing.expect(gc.isLive(cls));
        try testing.expectEqual(Value.qnil, cls.cast(RClass).classpath);
    }

    // Drop the instance and the class goes with it, metaclass and all: nothing
    // points at any of them now.
    const made = gc.cellCount() - base;
    try testing.expect(made >= 2);
    try testing.expectEqual(made, gc.collect(heap, proc.getVm()).freed);
}

test "a class traces its constant table, so a constant-only value survives" {
    const proc = try Process.initWithGc(testing.allocator, try plainGc());
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const heap = rt.heap;
    const gc = heap.gc;

    const scope = proc.newScope();
    defer scope.release();

    // A value reachable *only* as one of a class's constants: in no register, on no
    // stack, named by no other table. `constSet` interns nothing, so a bare `SymbolId`
    // stands in for the name — the table only ever compares them for equality.
    const name: @import("../symbol.zig").SymbolId = @fromBackingInt(@intCast(1));
    const holder = scope.holdRef(try RClass.init(rt, Value.qnil, Value.absent, Value.absent));
    const secret = try RString.init(rt, "only reachable via the constant", Value.absent);
    try holder.get().cast(RClass).constSet(rt, name, secret);
    _ = gc.collect(heap, proc.getVm());
    _ = try RString.init(rt, "unrooted garbage", Value.absent);

    // Root only the class. The secret survives via class -> constant table -> value; the
    // garbage, which nothing references, is reclaimed.
    try testing.expectEqual(1, gc.collect(heap, proc.getVm()).freed);
    const moved = holder.get().cast(RClass).constGet(name).?;
    try testing.expect(gc.isLive(moved));
    try testing.expectEqualStrings("only reachable via the constant", moved.cast(RString).slice());
}

test "an ISeq's operand pools are traced, so a heap constant in one is not garbage" {
    const proc = try Process.initWithGc(testing.allocator, try plainGc());
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const heap = rt.heap;
    const gc = heap.gc;

    const scope = proc.newScope();
    defer scope.release();

    // Until an ISeq was a cell, `consts` was a plain `[]Value` nothing traced, latent
    // only because every `ldrimm` operand the compiler emitted was a Fixnum. Frozen
    // string literals live in that pool now, so put a heap object in it.
    const consts = try ArrayBuffer.init(rt, 2);
    const operand = try RString.init(rt, "a heap ldrimm operand", Value.absent);
    consts.cast(ArrayBuffer).push(rt.heap, operand);
    const literal = try RString.initFrozen(rt, "a frozen string literal", Value.absent);
    consts.cast(ArrayBuffer).push(rt.heap, literal);

    var words = [_]u64{0};
    const iseq = scope.holdRef(try RISeq.init(
        rt,
        @fromBackingInt(@intCast(1)),
        &words,
        consts,
        Value.absent,
        &.{@as(@import("../symbol.zig").SymbolId, @fromBackingInt(@intCast(2)))},
        &.{},
        Value.absent,
        Value.absent,
        .{},
        .{},
        Value.absent,
    ));
    _ = gc.collect(heap, proc.getVm());
    _ = try RString.init(rt, "unrooted garbage", Value.absent);

    // Root only the ISeq. Both operands survive two edges deep — iseq -> buffer ->
    // operand.
    try testing.expectEqual(1, gc.collect(heap, proc.getVm()).freed);

    const pool = iseq.get().cast(RISeq).constSlice();
    try testing.expect(gc.isLive(pool[0]));
    try testing.expect(gc.isLive(pool[1]));
    try testing.expectEqualStrings("a heap ldrimm operand", pool[0].cast(RString).slice());
    try testing.expectEqualStrings("a frozen string literal", pool[1].cast(RString).slice());

    // The symbol region is inline `u32`s and deliberately *not* traced: the names those
    // ids index live in the `SymbolTable`'s own immovable allocation, which outlives
    // every ISeq. It came across in the copy.
    try testing.expectEqual(2, @backingInt(iseq.get().cast(RISeq).symbolIds()[0]));
}

test "a child ISeq is reachable only through its parent, and dies with it" {
    const proc = try Process.initWithGc(testing.allocator, try plainGc());
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const heap = rt.heap;
    const gc = heap.gc;

    // The shape `def` produces: a nested method body the outer sequence names by index
    // and nothing else names at all.
    {
        const scope = proc.newScope();
        defer scope.release();

        var child_words = [_]u64{1};
        const child = try RISeq.init(rt, @fromBackingInt(@intCast(1)), &child_words, Value.absent, Value.absent, &.{}, &.{}, Value.absent, Value.absent, .{}, .{}, Value.absent);
        const children = try ArrayBuffer.init(rt, 1);
        children.cast(ArrayBuffer).push(rt.heap, child);

        var parent_words = [_]u64{2};
        _ = scope.holdRef(try RISeq.init(rt, @fromBackingInt(@intCast(2)), &parent_words, Value.absent, children, &.{}, &.{}, Value.absent, Value.absent, .{}, .{}, Value.absent));

        _ = gc.collect(heap, proc.getVm());
        try testing.expectEqual(0, gc.collect(heap, proc.getVm()).freed);
    }

    // Drop the parent and the whole tree goes in one collection: parent, child, and
    // the buffer between them. Had the child died earlier, this would be two.
    try testing.expectEqual(3, gc.collect(heap, proc.getVm()).freed);
}

test "a second collection with the same roots frees nothing more" {
    const proc = try Process.initWithGc(testing.allocator, try plainGc());
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const heap = rt.heap;
    const gc = heap.gc;

    const scope = proc.newScope();
    defer scope.release();
    const keep = scope.holdRef(try RString.init(rt, "survivor", Value.absent));
    _ = try RString.init(rt, "garbage", Value.absent);

    _ = gc.collect(heap, proc.getVm());
    try testing.expect(gc.isLive(keep.get()));

    try testing.expectEqual(0, gc.collect(heap, proc.getVm()).freed);
    try testing.expect(gc.isLive(keep.get()));
}

test "a collection relocates every survivor and rewrites every slot naming one" {
    const proc = try Process.initWithGc(testing.allocator, try plainGc());
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const heap = rt.heap;
    const gc = heap.gc;

    const scope = proc.newScope();
    defer scope.release();

    // Two interior edges: root -> array -> buffer -> string. The buffer is the
    // interesting one — nothing outside the object model ever names it, so it can only
    // be found and repointed by tracing.
    const arr = scope.holdRef(try RArray.init(rt, 2, Value.absent));
    const inner = try RString.init(rt, "held only by the array", Value.absent);
    try arr.get().cast(RArray).push(rt, inner);

    const old_arr = arr.get().raw();
    const old_buf = arr.get().cast(RArray).buf.raw();
    const old_inner = arr.get().cast(RArray).slice()[0].raw();

    _ = gc.collect(heap, proc.getVm());

    // Every one of the three moved: "did not move" is a forwarding bug and never a
    // legitimate outcome. The held array is re-read through its handle.
    try testing.expect(arr.get().raw() != old_arr);
    const buf = arr.get().cast(RArray).buf;
    try testing.expect(buf.raw() != old_buf);
    const moved_inner = arr.get().cast(RArray).slice()[0];
    try testing.expect(moved_inner.raw() != old_inner);

    try testing.expectEqualStrings("held only by the array", moved_inner.cast(RString).slice());
    try testing.expect(gc.isLive(arr.get()));
    try testing.expect(gc.isLive(buf));
    try testing.expect(gc.isLive(moved_inner));
}

test "a Value held across a collection goes stale, and isLive says so" {
    const proc = try Process.initWithGc(testing.allocator, try plainGc());
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const heap = rt.heap;
    const gc = heap.gc;

    const scope = proc.newScope();
    defer scope.release();
    const survivor = scope.holdRef(try RString.init(rt, "survivor", Value.absent));
    const before = survivor.get().raw();

    _ = gc.collect(heap, proc.getVm());

    // A raw address copy is a Zig local the collector had no way to find or update, so
    // it still names the old copy, which is poisoned now.
    try testing.expect(!gc.isLive(Value.fromRaw(before)));
    try testing.expectEqual(0xAAAA_AAAA_AAAA_AAAA, @as(*const u64, @ptrFromInt(before)).*);
    try testing.expect(gc.isLive(survivor.get()));
    try testing.expect(survivor.get().raw() != before);
    try testing.expectEqualStrings("survivor", survivor.get().cast(RString).slice());
}

test "a cell bigger than to-space gets a space of its own and survives collection" {
    const proc = try Process.initWithGc(testing.allocator, try plainGc());
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const heap = rt.heap;
    const gc = heap.gc;

    const scope = proc.newScope();
    defer scope.release();
    const big_len = initial_space_words * @sizeOf(u64) * 2;
    const bytes = try testing.allocator.alloc(u8, big_len);
    defer testing.allocator.free(bytes);
    @memset(bytes, 'x');
    const big = scope.holdRef(try RString.init(rt, bytes, Value.absent));

    _ = gc.collect(heap, proc.getVm());
    _ = gc.collect(heap, proc.getVm());

    try testing.expectEqual(big_len, big.get().cast(RString).slice().len);
    try testing.expectEqualStrings(bytes, big.get().cast(RString).slice());
}

test "an identity hash observed before a relocation survives it" {
    const proc = try Process.initWithGc(testing.allocator, try plainGc());
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const heap = rt.heap;
    const gc = heap.gc;

    const scope = proc.newScope();
    defer scope.release();
    const v = scope.holdRef(try RString.init(rt, "hashed", Value.absent));
    const old = v.get().raw();

    // Observed while the object is still at its original address, so the value the
    // mutator holds is derived from an address that is about to stop existing.
    const observed = object.identityHash(v.get());
    const base_size = object.sizeOf(v.get());

    _ = gc.collect(heap, proc.getVm());
    try testing.expect(v.get().raw() != old);

    // Same answer from the relocated cell. Without the grow-on-move this is
    // `mix64(new address)` instead — a different number for the same object, which
    // is a `Hash` losing a key.
    try testing.expectEqual(observed, object.identityHash(v.get()));
    // ...and it costs exactly the one word, materialized once.
    try testing.expectEqual(base_size + 8, object.sizeOf(v.get()));

    // A second move carries the word by memcpy: no further growth, same value.
    _ = gc.collect(heap, proc.getVm());
    try testing.expectEqual(observed, object.identityHash(v.get()));
    try testing.expectEqual(base_size + 8, object.sizeOf(v.get()));
}

test "an object whose hash was never observed does not grow when it moves" {
    const proc = try Process.initWithGc(testing.allocator, try plainGc());
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const heap = rt.heap;
    const gc = heap.gc;

    const scope = proc.newScope();
    defer scope.release();

    // The reason to derive the hash from the address rather than assign it from a
    // counter: the overwhelmingly common object never pays a word for it.
    const v = scope.holdRef(try RString.init(rt, "never hashed", Value.absent));
    const base_size = object.sizeOf(v.get());
    const old = v.get().raw();

    _ = gc.collect(heap, proc.getVm());

    try testing.expect(v.get().raw() != old);
    try testing.expectEqual(base_size, object.sizeOf(v.get()));

    // Hashing it now reads the current address, and *that* is the value fixed by
    // the next move — the state machine restarts from wherever the object is.
    const observed = object.identityHash(v.get());
    _ = gc.collect(heap, proc.getVm());
    try testing.expectEqual(observed, object.identityHash(v.get()));
}

test "an object key stays findable in a hash across a collection" {
    const proc = try Process.initWithGc(testing.allocator, try plainGc());
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const heap = rt.heap;
    const gc = heap.gc;

    const scope = proc.newScope();
    defer scope.release();

    const hash = scope.holdRef(try IdentityHash.init(rt, 0, Value.qnil));
    const key = scope.holdRef(try RString.init(rt, "the key", Value.absent));
    try hash.get().cast(IdentityHash).put(rt, key.get(), Value.fromInt(7));
    const old_key = key.get().raw();

    _ = gc.collect(heap, proc.getVm());

    try testing.expect(key.get().raw() != old_key);
    try testing.expectEqual(Value.fromInt(7), hash.get().cast(IdentityHash).get(key.get()).?);
}

/// A collector that verifies barriers and *reports* rather than panics.
///
/// `gc_verify_strict = false` is what makes the failure path testable at all: a Zig
/// test cannot catch a panic, so the only way to assert that the verifier fires is to
/// have it count.
fn verifyingGc() !*Gc {
    var gc = try Gc.init(testing.allocator);
    gc.gc_stress = false;
    gc.gc_verify_barriers = true;
    gc.gc_verify_strict = false;
    return gc;
}

test "a raw store that bypasses the write barrier is caught at the next collection" {
    const proc = try Process.initWithGc(testing.allocator, try verifyingGc());
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const heap = rt.heap;
    const gc = heap.gc;

    const scope = proc.newScope();
    defer scope.release();

    // `RArray.push` stores through `Heap.writeRef`; `RArray.slice()` hands out the
    // same slots as a plain mutable `[]Value`. So the two below are the sanctioned
    // and unsanctioned spellings of one operation, which is exactly the mistake the
    // verifier exists to catch.
    const arr = scope.holdRef(try RArray.init(rt, 2, Value.absent));
    const first = try RString.init(rt, "stored through the barrier", Value.absent);
    try arr.get().cast(RArray).push(rt, first);

    // The first collection adopts every slot at its new address. Measure from the
    // baseline after it, since the VM's own graph is traced here too.
    _ = gc.collect(heap, proc.getVm());
    const base = gc.barrier_violations;

    // Now overwrite that already-sanctioned slot the way a careless VM would.
    const smuggled = try RString.init(rt, "stored around it", Value.absent);
    arr.get().cast(RArray).slice()[0] = smuggled;

    _ = gc.collect(heap, proc.getVm());
    try testing.expectEqual(base + 1, gc.barrier_violations);
}

test "a stable edge validates without the barrier firing again" {
    const proc = try Process.initWithGc(testing.allocator, try verifyingGc());
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const heap = rt.heap;
    const gc = heap.gc;

    const scope = proc.newScope();
    defer scope.release();

    const arr = scope.holdRef(try RArray.init(rt, 2, Value.absent));
    const inner = try RString.init(rt, "written once, never rewritten", Value.absent);
    try arr.get().cast(RArray).push(rt, inner);
    const base = gc.barrier_violations;

    // Three collections, no new barrier call ever. Each one moves the edge, and
    // the reseed after it has to follow.
    _ = gc.collect(heap, proc.getVm());
    _ = gc.collect(heap, proc.getVm());
    _ = gc.collect(heap, proc.getVm());

    try testing.expectEqual(base, gc.barrier_violations);
    try testing.expectEqualStrings(
        "written once, never rewritten",
        arr.get().cast(RArray).slice()[0].cast(RString).slice(),
    );
}

test "a module reachable only through an iclass survives a collection, splice and all" {
    const proc = try Process.initWithGc(testing.allocator, try plainGc());
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const heap = rt.heap;
    const gc = heap.gc;

    const scope = proc.newScope();
    defer scope.release();

    // What `class C < B; include M; end` builds: `C -> iclass(M) -> B`. Nothing names
    // the module or the iclass but the chain itself, so both can only be found by
    // tracing — the module through the iclass's `header.class`, the iclass through
    // `C.super`.
    const superklass = try RClass.init(rt, Value.qnil, Value.qnil, Value.absent);
    const mod = try RClass.initModule(rt, Value.qnil, Value.absent);
    const name: @import("../symbol.zig").SymbolId = @fromBackingInt(@intCast(1));
    try mod.cast(RClass).constSet(rt, name, Value.fromInt(7));

    const cls = scope.holdRef(try RClass.init(rt, Value.qnil, superklass, Value.absent));
    const ic = try RClass.initIClass(rt, mod, cls.get().cast(RClass).super);
    cls.get().cast(RClass).setSuper(rt.heap, ic);

    const old_ic = ic.raw();
    const old_mod = mod.raw();

    _ = gc.collect(heap, proc.getVm());

    // Every link is a slot the collector had to rewrite: `C.super`, the iclass's
    // `header.class`, and the iclass's own `super`. A missed one leaves the walk
    // reading a poisoned old copy rather than merely losing a method.
    const moved_cls = cls.get();
    const moved_ic = moved_cls.cast(RClass).super;
    try testing.expect(moved_ic.isIClass());
    try testing.expect(gc.isLive(moved_ic));
    try testing.expect(moved_ic.raw() != old_ic);

    const moved_mod = moved_ic.resolveIClass();
    try testing.expect(gc.isLive(moved_mod));
    try testing.expect(moved_mod.raw() != old_mod);
    try testing.expectEqual(Value.fromInt(7), moved_mod.cast(RClass).constGet(name));

    // And the real superclass is still behind the splice.
    try testing.expect(gc.isLive(moved_ic.cast(RClass).super));
    try testing.expectEqual(moved_ic.cast(RClass).super, moved_cls.superclassOf());
}

test "a pinned object keeps its address through a collection that moves everything else" {
    const proc = try Process.initWithGc(testing.allocator, try plainGc());
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const heap = rt.heap;
    const gc = heap.gc;

    const scope = proc.newScope();
    defer scope.release();

    // Two survivors reachable the same way, differing only in the pin. The
    // unpinned one is the control: it *must* move, and a test where nothing moved
    // would prove nothing.
    const pinned = scope.holdRef(try RString.init(rt, "native code holds this", Value.absent));
    const loose = scope.holdRef(try RString.init(rt, "ordinary", Value.absent));
    try testing.expect(heap.pin(pinned.get()));
    try testing.expect(heap.isPinned(pinned.get()));

    const pinned_addr = pinned.get().raw();
    const loose_addr = loose.get().raw();

    _ = gc.collect(heap, proc.getVm());

    try testing.expectEqual(pinned_addr, pinned.get().raw());
    try testing.expect(loose.get().raw() != loose_addr);
    try testing.expect(!gc.isLive(Value.fromRaw(loose_addr)));

    // Not merely unmoved — still the object, still readable, and still a cell the
    // collector tracks, though everything around it in its space was poisoned.
    try testing.expect(gc.isLive(pinned.get()));
    try testing.expectEqualStrings("native code holds this", pinned.get().cast(RString).slice());

    // Pinned again through a second collection, from a retained space this time.
    _ = gc.collect(heap, proc.getVm());
    try testing.expectEqual(pinned_addr, pinned.get().raw());
    try testing.expectEqualStrings("native code holds this", pinned.get().cast(RString).slice());

    // Unpinning releases it: the very next collection relocates it like anything
    // else, which is what makes a scoped pin around a native call sound.
    try testing.expect(heap.unpin(pinned.get()));
    try testing.expect(!heap.isPinned(pinned.get()));
    _ = gc.collect(heap, proc.getVm());
    try testing.expect(pinned.get().raw() != pinned_addr);
    try testing.expectEqualStrings("native code holds this", pinned.get().cast(RString).slice());
    try testing.expectEqual(0, gc.old.items.len);
}

test "every pinned cell in a space stays put, and the dead ones around them are poisoned" {
    const proc = try Process.initWithGc(testing.allocator, try plainGc());
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const heap = rt.heap;
    const gc = heap.gc;

    const scope = proc.newScope();
    defer scope.release();

    // Allocated back to back, so all four share a space.
    const a = scope.holdRef(try RString.init(rt, "first pinned", Value.absent));
    const dead = try RString.init(rt, "between them", Value.absent);
    const b = scope.holdRef(try RString.init(rt, "second pinned", Value.absent));
    const loose = scope.holdRef(try RString.init(rt, "loose", Value.absent));
    try testing.expect(heap.pin(a.get()));
    try testing.expect(heap.pin(b.get()));
    const a_addr = a.get().raw();
    const b_addr = b.get().raw();

    _ = gc.collect(heap, proc.getVm());
    try testing.expectEqual(a_addr, a.get().raw());
    try testing.expectEqual(b_addr, b.get().raw());
    try testing.expect(!gc.isLive(dead));
    try testing.expectEqual(0xAAAA_AAAA_AAAA_AAAA, @as(*const u64, @ptrFromInt(dead.raw())).*);

    // Dropping one pin moves only that cell; the other keeps the space.
    try testing.expect(heap.unpin(a.get()));
    _ = gc.collect(heap, proc.getVm());
    try testing.expect(a.get().raw() != a_addr);
    try testing.expectEqual(b_addr, b.get().raw());
    try testing.expect(!gc.isLive(Value.fromRaw(a_addr)));
    try testing.expectEqual(1, gc.old.items.len);

    try testing.expectEqualStrings("first pinned", a.get().cast(RString).slice());
    try testing.expectEqualStrings("second pinned", b.get().cast(RString).slice());
    try testing.expectEqualStrings("loose", loose.get().cast(RString).slice());

    try testing.expect(heap.unpin(b.get()));
    _ = gc.collect(heap, proc.getVm());
    try testing.expectEqual(0, gc.old.items.len);
    try testing.expectEqualStrings("second pinned", b.get().cast(RString).slice());
}

test "pinning is a bit, not a count, and is not rooting" {
    const proc = try Process.initWithGc(testing.allocator, try plainGc());
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const heap = rt.heap;
    const gc = heap.gc;

    const doomed = blk: {
        const scope = proc.newScope();
        defer scope.release();
        const v = scope.holdRef(try RString.init(rt, "pinned", Value.absent));

        // The return value is the whole nesting protocol: the second pin reports that
        // it changed nothing, so a caller knows it does not own the unpin.
        try testing.expect(heap.pin(v.get()));
        try testing.expect(!heap.pin(v.get()));
        try testing.expect(heap.unpin(v.get()));
        try testing.expect(!heap.unpin(v.get()));
        try testing.expect(!heap.isPinned(v.get()));

        // Re-pin, then drop the only root by leaving the scope.
        try testing.expect(heap.pin(v.get()));
        break :blk v.get().raw();
    };

    // A pin does not keep anything alive: pinned and named by no root, it is reclaimed
    // — an address promise, not a liveness one.
    _ = gc.collect(heap, proc.getVm());
    try testing.expect(!gc.isLive(Value.fromRaw(doomed)));
}

test "reclaiming a pinned cell retires its pin, so a recycled address is not pinned" {
    // The hazard a side table has and a header bit does not: the bit dies with the
    // cell, an entry keyed on the address does not, and to-space is reused.
    const proc = try Process.initWithGc(testing.allocator, try plainGc());
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const heap = rt.heap;
    const gc = heap.gc;

    const addr = blk: {
        const scope = proc.newScope();
        defer scope.release();
        const doomed = scope.holdRef(try RString.init(rt, "doomed", Value.absent));
        try testing.expect(heap.pin(doomed.get()));
        break :blk doomed.get().raw();
    };

    // Rooted by nothing: reclaimed, the pin retired with it, and its space not kept.
    _ = gc.collect(heap, proc.getVm());
    try testing.expect(!gc.isLive(Value.fromRaw(addr)));
    try testing.expectEqual(0, gc.pins.count());
    try testing.expectEqual(0, gc.old.items.len);

    const scope = proc.newScope();
    defer scope.release();
    const reused = scope.holdRef(try RString.init(rt, "reused", Value.absent));
    try testing.expect(!heap.isPinned(reused.get()));

    const reused_before = reused.get().raw();
    _ = gc.collect(heap, proc.getVm());
    try testing.expect(reused.get().raw() != reused_before);
    try testing.expectEqualStrings("reused", reused.get().cast(RString).slice());
}

test "an identity hash observed on a pinned object stays derived from its address" {
    const proc = try Process.initWithGc(testing.allocator, try plainGc());
    defer proc.deinit(testing.allocator);

    const v = try proc.newString("hashed and pinned");
    try testing.expect(proc.runtime().heap.pin(v));
    const before = object.identityHash(v);

    var slots = [_]Value{v};
    var roots = Roots{ .slots = &slots };
    _ = proc.runtime().heap.gc.collect(proc.runtime().heap, &roots);

    // The hash-materializing path (`needsHashField` -> grow by a word) only runs on
    // a copy, and a pinned object is never copied. So the hash keeps coming from the
    // address — which is exactly as stable as the pin, and the cell never grew.
    try testing.expectEqual(v, slots[0]);
    try testing.expectEqual(before, object.identityHash(slots[0]));
    try testing.expectEqual(RString.cellSize("hashed and pinned".len), object.sizeOf(slots[0]));
}
