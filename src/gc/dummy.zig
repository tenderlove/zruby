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

/// Words in a span of small cells: 256 KiB.
const span_words: usize = 32 * 1024;
/// The largest cell that shares a span; anything bigger gets a span to itself.
const max_small_words: usize = 512;

/// Slot sizes in words: every size up to 16, then four per doubling.
const size_classes = blk: {
    var sizes: [36]u32 = undefined;
    var n: usize = 0;
    for (1..17) |w| {
        sizes[n] = w;
        n += 1;
    }
    var p: u32 = 16;
    while (p < max_small_words) : (p *= 2) {
        for (1..5) |k| {
            sizes[n] = p + k * (p / 4);
            n += 1;
        }
    }
    std.debug.assert(n == sizes.len and sizes[n - 1] == max_small_words);
    break :blk sizes;
};

/// The size class a cell of `n` words lands in, by `n`.
const class_of_words = blk: {
    var table: [max_small_words + 1]u8 = undefined;
    var class: u8 = 0;
    for (0..max_small_words + 1) |w| {
        while (size_classes[class] < w) class += 1;
        table[w] = class;
    }
    break :blk table;
};

const poison: u64 = 0xAAAA_AAAA_AAAA_AAAA;

/// A run of same-sized slots, or a single large cell.
const Span = struct {
    words: []u64,
    slot_words: usize,
    /// Slots handed out at least once. The ones past it have never held a cell.
    bump: usize = 0,
    /// Whether each slot holds a cell.
    allocated: std.bit_set.Dynamic,
    /// Whether each slot's cell was marked live this cycle.
    marked: std.bit_set.Dynamic,
    /// Its size class, or null for a large cell's span.
    class: ?u8,

    fn base(self: *const Span) usize {
        return @intFromPtr(self.words.ptr);
    }

    fn slotCount(self: *const Span) usize {
        return self.words.len / self.slot_words;
    }

    fn slot(self: *const Span, i: usize) []u64 {
        return self.words[i * self.slot_words ..][0..self.slot_words];
    }

    fn cell(self: *const Span, i: usize) Value {
        return Value.fromRaw(@intFromPtr(self.slot(i).ptr));
    }
};

/// One slot of one span: where a cell lives.
const Slot = struct { span: *Span, index: usize };

/// A size class: slots freed by the sweep, and the span still handing out fresh
/// ones.
const Class = struct {
    free: std.ArrayList(Slot) = .empty,
    fresh: ?*Span = null,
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

/// A tracing mark-sweep collector — the in-Zig stand-in for an MMTk `MarkSweep`
/// plan. It is deliberately written against the *same three VM hooks* the MMTk
/// binding will use, so proving it correct here proves the hook surface is
/// sufficient before any Rust is involved:
///
///   * roots        — `anytype.forEachRoot(ctx, visit)` (`vm.interpreter.VM`)
///   * object graph — `object.forEachReference` (MMTk `Scanning::scan_object`)
///   * reclamation  — `Gc.spans` + `object.finalize` (sweep)
///
/// Cells live in spans of one size class each, like MMTk's `MarkSweep` space,
/// with large cells in spans of their own. The mark bit lives in **side
/// metadata** — a bitmap per span, out of band from the object header — so the
/// header stays pure VM state, as MMTk keeps it.
///
/// Non-moving by default, and **relocating on demand** (`gc_compact`). The
/// hooks all deal in `*Value` rather than `Value` precisely so a copying plan
/// can write through the slots; with `gc_compact` set, this collector is that
/// plan. It is deliberately the most hostile one available: every surviving
/// object relocates on every collection, where GenCopy only moves the nursery and
/// from-space and Immix mostly does not move at all. Paired with `gc_stress` (collect at
/// every allocation) it turns the whole test suite into a rooting-bug detector
/// — a stale `*T` or interior slice held across an allocation becomes a read of
/// a poisoned, freed cell instead of a plausible stale copy.
///
/// That hostility is the point. This collector's job is to falsify the VM's
/// rooting discipline, not to model what MMTk will actually run.
pub const Gc = struct {
    /// Live-cell count at which the next allocation arms a collection.
    /// Recomputed after each collection by heap-doubling, so amortized GC cost
    /// stays proportional to live size.
    pub const initial_gc_cells: usize = 128;
    pub const heap_growth: usize = 2;

    /// Where spans come from, and the collector's own tables. Only spans are
    /// allocated here, never single cells, so the testing allocator's checks stay
    /// cheap under test.
    backing: std.mem.Allocator,

    /// Every span, sorted by address, so `slotOf` can find the one holding an
    /// address.
    spans: std.ArrayList(*Span) = .empty,
    classes: [size_classes.len]Class = @splat(.{}),
    /// Cells allocated and not yet freed.
    live_cells: usize = 0,
    /// Collect once `live_cells` reaches this many. See `afterCollect`.
    next_gc_cells: usize = initial_gc_cells,
    /// Floor for `next_gc_cells`, so a near-empty heap doesn't collect on every
    /// cell.
    min_gc_cells: usize = initial_gc_cells,

    /// Allocation-driven collection trigger. `alloc` *sets* this when the
    /// live-cell count reaches `next_gc_cells` (or unconditionally under
    /// `gc_stress`); `afterCollect` clears it.
    ///
    /// Arming and collecting are one allocation apart, deliberately: the request
    /// is raised at the *end* of `alloc`, where the new cell is allocated but not
    /// yet reachable from any root, and serviced at the *start* of the next one,
    /// where the caller has had its chance to root it. `requestGc` (the `GC.start`
    /// hook) arms it directly for the same reason.
    gc_requested: bool = false,
    /// Ruby's `GC.stress`: arm after *every* allocation rather than at a
    /// threshold. Off in production; `-Dgc-stress` flips the default so the whole
    /// suite asks for the collector at maximum frequency.
    gc_stress: bool = build_options.gc_stress,

    /// Nanoseconds spent inside `collect`, which `GC.total_time` reports. CRuby
    /// measures the same way — its MMTk binding times the stop-the-world span in
    /// `gc/mmtk/mmtk.c` rather than asking the collector — because a collector's
    /// own timers are its business. See `totalTimeNs`.
    total_time_ns: u64 = 0,

    /// Relocate every survivor on every collection instead of sweeping in place.
    /// `-Dgc-compact` flips the default. See the type doc: this is the falsifier
    /// for the VM's "re-derive after the allocation" discipline.
    gc_compact: bool = build_options.gc_compact,

    /// Check that every traced reference edge went through `Heap.writeRef`.
    /// `-Dgc-verify-barriers` flips the default. See `sanctioned`.
    gc_verify_barriers: bool = build_options.gc_verify_barriers,
    /// Whether a barrier violation panics as well as counting. On by default: a
    /// bypassed store is a bug, and the point of the check is to stop at the
    /// collection that noticed rather than at the corruption three cycles later.
    /// The test for the failure path itself clears this, since a panic is not a
    /// thing a Zig test can catch.
    gc_verify_strict: bool = true,
    /// Survivors relocated, cumulative across collections. A test that needs to know
    /// the heap really moved cannot compare addresses across more than one cycle: old
    /// blocks are freed at the end of each sweep, so the next cycle may hand the same
    /// address back and a cell can land where it started.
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
    /// false-positive on every stable edge — every reference that is simply never
    /// rewritten, which is most of them. Recording what the barrier last sanctioned
    /// lets a stable edge validate for free, and still catches an overwrite: a raw
    /// `slot.* =` changes the value without updating this table, so the next trace
    /// finds a slot whose contents disagree with what the barrier last saw.
    sanctioned: std.AutoHashMapUnmanaged(usize, u64) = .empty,

    /// Side metadata: the address of every pinned object — "do not relocate this".
    /// The counterpart to MMTk's `LOCAL_PINNING_BIT_SPEC`, which is likewise on the
    /// side; under `-Dgc=mmtk` this table does not exist at all, because MMTk keeps
    /// the state itself and `Gc.isPinned` reads it back out.
    ///
    /// On the side rather than in `ObjectHeader.bits.flags`, where a spare bit was
    /// going begging. The header is VM state; the claim in `object.zig` that it
    /// carries no collector bits is worth more than the byte, and a set of addresses
    /// is a cheap enough thing to keep.
    ///
    /// Unlike the mark bits, this is **not** cleared between collections: a pin outlives
    /// the cycle that observed it, and is dropped only by `unpin` or by the sweep
    /// reclaiming the cell (see `freeSlot` — a stale entry would otherwise
    /// pin whatever new object landed on the recycled address).
    pins: std.AutoHashMapUnmanaged(usize, void) = .empty,
    /// The gray stack: marked-but-not-yet-scanned objects. Draining it to empty
    /// is the transitive closure.
    worklist: std.ArrayList(Value) = .empty,
    /// The weak slots of every object marked this cycle (`object.forEachWeakReference`),
    /// cleared or kept once marking is done.
    weak_slots: std.ArrayList(*Value) = .empty,

    /// Compacting sweep only: old cell address -> new cell address, built by the
    /// relocation pass and consumed by the fix-up pass. Empty between collections.
    forwards: std.AutoHashMapUnmanaged(usize, usize) = .empty,
    /// Compacting sweep only: the survivors to move, then each one's
    /// *pre-relocation* slot, held until the fix-up pass finishes. See
    /// `compactingSweep` for why they cannot be freed as they are copied.
    old_blocks: std.ArrayList(Slot) = .empty,
    /// Slots freed by the collection under way. They join their free lists only
    /// once it ends, so a compaction's copies never land on an address it just
    /// reclaimed, and a stale reference to one stays detectable a little longer.
    reclaimed: std.ArrayList(Slot) = .empty,


    /// Reentrancy guard. `collect` allocates its scratch through `backing`
    /// directly and never through `alloc`, so it must never re-enter — an
    /// allocation from inside a collection would mark against a half-built
    /// forwarding table.
    in_collection: bool = false,

    /// The registered mutator root source, type-erased. `register` takes
    /// `anytype`, so the concrete type exists only there; it is recovered by
    /// instantiating a monomorphized `Walker(T).walk` that casts `root_ctx` back
    /// before calling `forEachRoot`. Same shape as `mmtk.zig`'s `mmtk_roots`,
    /// minus the C ABI bridge. The pairing is the invariant: `root_ctx` is only
    /// ever read by the walker registered in the same `register` call.
    root_ctx: ?*anyopaque = null,
    root_walk: ?RootWalk = null,

    /// Records one root slot. A runtime fn pointer rather than a comptime one
    /// because the erased walker cannot be generic over the visitor, and the
    /// collector needs two different visitors (mark, then forward).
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
        gc.* = .{ .backing = mem };
        return gc;
    }

    pub fn beforeFork(_: *Gc) void {}
    pub fn afterFork(_: *Gc) void {}

    /// Register the mutator's root source for the VM's whole life — mutator and
    /// permanent roots alike, since `VM.forEachRoot` walks both.
    ///
    /// This used to be a no-op, on the reasoning that the Zig collector is always
    /// called with its roots in hand (`collect`'s two parameters) and so has no
    /// need of a registry. That was true only while nothing but a test could start
    /// a collection. `alloc` now services `gc_requested` itself, and it has no
    /// `roots` argument — so the root set has to be discoverable from the `Gc`.
    ///
    /// `roots` is `anytype` to match `collect`, which duck-types its root source on
    /// `forEachRoot`: `vm.interpreter.VM` in a real run, a fixed slot array in the
    /// tests below.
    pub fn register(self: *Gc, roots: anytype) void {
        self.root_ctx = roots;
        self.root_walk = Walker(@TypeOf(roots)).walk;
    }

    /// A no-op: this collector belongs to its `Process`, and `deinit` frees every cell.
    pub fn reclaimAll(_: *Gc) void {}

    pub fn unregister(self: *Gc) void {
        self.root_ctx = null;
        self.root_walk = null;
    }

    /// Publishing a bare `Heap`'s handle stack stays a no-op here: `allocCell`
    /// hands its `*Heap` to `alloc` on every call, so this collector reaches the
    /// handles directly and never needs them registered. MMTk does — its
    /// collector runs on a worker thread and pulls roots across the C ABI — so the
    /// pair stays on the interface.
    pub fn registerHeap(_: *Gc, _: *Heap) void {}
    pub fn unregisterHeap(_: *Gc, _: *Heap) void {}

    /// Also a no-op, and for the same shape of reason: this collector's sweep
    /// walks the spans and finalizes every cell it reclaims, so an object that owns
    /// native state is already covered without joining a table. MMTk has no sweep
    /// the VM can see and does keep one. See `Heap.registerFinalizer`.
    pub fn registerFinalizer(_: *Gc, _: Value) void {}

    /// Forbid relocation of `obj` until `unpin`. Answers true when this call is what
    /// pinned it — see `Heap.pin` for the contract the two backends share.
    ///
    /// A set membership, so it is a bit and not a count, which is MMTk's semantics
    /// exactly.
    pub fn pin(self: *Gc, obj: Value) bool {
        std.debug.assert(obj.isHeapObject());
        const gop = self.pins.getOrPut(self.backing, obj.raw()) catch @panic("GC OOM");
        return !gop.found_existing;
    }

    pub fn unpin(self: *Gc, obj: Value) bool {
        std.debug.assert(obj.isHeapObject());
        return self.pins.remove(obj.raw());
    }

    pub fn isPinned(self: *const Gc, obj: Value) bool {
        std.debug.assert(obj.isHeapObject());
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
    /// `forEachRoot` contract `collect` expects of an explicit one. Bridges back
    /// from the erased `VisitSlot` to a comptime visitor; no roots registered
    /// means an empty root set, which is what a collection with nothing executing
    /// should see.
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

    /// Allocate one object cell of `size` bytes, 8-byte aligned (allocating as
    /// `u64` guarantees the alignment `Value` requires) and record it for the
    /// sweeper. The returned slice is the raw cell; the caller writes the header.
    ///
    /// **Services an armed collection on the way in, before the new cell exists.**
    /// The distinction matters and used to be got wrong here: collecting *after*
    /// the cell is handed out reclaims it immediately, because it is not yet
    /// stored anywhere a root can reach. Collecting on entry has no such problem,
    /// and it is the exact safepoint `Heap.scope` is documented against —
    /// anything the caller means to keep is already held by the time it asks for
    /// another cell. That makes this the most valuable place in the system to
    /// collect: every rooting bug in the object model is a bug about surviving an
    /// allocation.
    ///
    /// `heap` is here for its handle stack, which the collection needs and
    /// which the `Gc` has no other way to reach.
    pub fn alloc(self: *Gc, heap: *Heap, size: usize) ![]u64 {
        if (self.gc_requested and self.root_walk != null) {
            const stats = self.collectRegistered(heap);
            self.afterCollect(stats.live);
        }

        const words = try self.allocSlot(@max(1, (size + 7) / 8));
        // Arm the *next* allocation rather than collecting now — see above.
        if (self.gc_stress or self.live_cells >= self.next_gc_cells) {
            self.gc_requested = true;
        }
        return words;
    }

    /// A cell of `nwords`, without a collection: from the class's free list, then its
    /// fresh span, then a new span.
    fn allocSlot(self: *Gc, nwords: usize) ![]u64 {
        if (nwords > max_small_words) return self.allocLarge(nwords);
        const class = &self.classes[class_of_words[nwords]];
        const at: Slot = class.free.pop() orelse blk: {
            if (class.fresh) |span| if (span.bump < span.slotCount()) {
                span.bump += 1;
                break :blk .{ .span = span, .index = span.bump - 1 };
            };
            const span = try self.newSpan(span_words, size_classes[class_of_words[nwords]], class_of_words[nwords]);
            class.fresh = span;
            span.bump = 1;
            break :blk .{ .span = span, .index = 0 };
        };
        at.span.allocated.set(at.index);
        self.live_cells += 1;
        return at.span.slot(at.index)[0..nwords];
    }

    fn allocLarge(self: *Gc, nwords: usize) ![]u64 {
        const span = try self.newSpan(nwords, nwords, null);
        span.bump = 1;
        span.allocated.set(0);
        self.live_cells += 1;
        return span.words;
    }

    fn newSpan(self: *Gc, words: usize, slot_words: usize, class: ?u8) !*Span {
        const span = try self.backing.create(Span);
        errdefer self.backing.destroy(span);
        const n = words / slot_words;
        span.* = .{
            .words = try self.backing.alloc(u64, n * slot_words),
            .slot_words = slot_words,
            .allocated = try .initEmpty(self.backing, n),
            .marked = try .initEmpty(self.backing, n),
            .class = class,
        };
        const at = std.sort.lowerBound(*Span, self.spans.items, span.base(), struct {
            fn order(key: usize, sp: *Span) std.math.Order {
                return std.math.order(key, sp.base());
            }
        }.order);
        try self.spans.insert(self.backing, at, span);
        return span;
    }

    fn destroySpan(self: *Gc, span: *Span) void {
        self.backing.free(span.words);
        span.allocated.deinit(self.backing);
        span.marked.deinit(self.backing);
        self.backing.destroy(span);
    }

    /// The slot holding the cell that starts at `addr`, or null when no cell does.
    fn slotOf(self: *const Gc, addr: usize) ?Slot {
        const spans = self.spans.items;
        const after = std.sort.upperBound(*Span, spans, addr, struct {
            fn order(key: usize, sp: *Span) std.math.Order {
                return std.math.order(key, sp.base());
            }
        }.order);
        if (after == 0) return null;
        const span = spans[after - 1];
        const offset = addr - span.base();
        const slot_bytes = span.slot_words * @sizeOf(u64);
        if (offset >= span.words.len * @sizeOf(u64) or offset % slot_bytes != 0) return null;
        const index = offset / slot_bytes;
        if (!span.allocated.isSet(index)) return null;
        return .{ .span = span, .index = index };
    }

    pub fn writeRef(self: *Gc, obj: Value, slot: *Value, value: Value) void {
        slot.* = value;
        _ = obj;
        if (!self.gc_verify_barriers) return;
        // Immediates are recorded like anything else. A slot holding one is not an
        // edge and the tracer never visits it, so the entry is inert — but recording
        // it keeps this path branch-free and means overwriting a reference *with* an
        // immediate leaves no stale entry behind to mislead a later cycle.
        self.sanctioned.put(self.backing, @intFromPtr(slot), value.raw()) catch @panic("GC OOM");
    }

    /// Number of live object cells currently tracked — a cheap handle for tests
    /// to observe what a collection reclaimed.
    /// Nanoseconds spent collecting, ever. The counter behind `GC.total_time`.
    pub fn totalTimeNs(self: *const Gc) u64 {
        return self.total_time_ns;
    }

    pub fn cellCount(self: *const Gc) usize {
        return self.live_cells;
    }

    /// Whether `v`'s cell is still live — tracked by the collector rather than swept.
    /// The per-object counterpart to `cellCount`: it lets a test assert the fate of a
    /// *specific* object after a `collect` ("this survived", "that was reclaimed")
    /// instead of counting totals, which couples tests to unrelated allocation.
    /// Zig-collector only — MMTk owns liveness and exposes none.
    pub fn isLive(self: *const Gc, v: Value) bool {
        if (!v.isHeapObject()) return false;
        return self.slotOf(@intFromPtr(v.asHeapPtr())) != null;
    }

    /// Ask for a collection regardless of heap size — the hook behind an explicit
    /// `GC.start`. Records the request only; `afterCollect` retires it.
    pub fn requestGc(self: *Gc) void {
        self.gc_requested = true;
    }

    /// Clear the trigger after a collection reclaimed the heap down to `live`
    /// cells, and set the next threshold by heap-doubling.
    pub fn afterCollect(self: *Gc, live: usize) void {
        self.gc_requested = false;
        self.next_gc_cells = @max(self.min_gc_cells, live * heap_growth);
    }

    pub fn deinit(self: *Gc, mem: std.mem.Allocator) void {
        // The Gc owns every object cell, so shutdown finalizes them all and frees
        // the spans — no collection required to avoid leaks at teardown.
        for (self.spans.items) |span| {
            var it = span.allocated.iterator(.{});
            while (it.next()) |i| object.finalize(span.cell(i));
            self.destroySpan(span);
        }
        self.spans.deinit(self.backing);
        for (&self.classes) |*class| class.free.deinit(self.backing);
        self.reclaimed.deinit(self.backing);
        self.pins.deinit(self.backing);
        self.worklist.deinit(self.backing);
        self.weak_slots.deinit(self.backing);
        // Both are empty between collections — `compactingSweep` drains
        // `old_blocks` before it returns — so this only releases their capacity.
        self.forwards.deinit(self.backing);
        self.old_blocks.deinit(self.backing);
        self.sanctioned.deinit(self.backing);
        mem.destroy(self);
    }

    fn mark(self: *Gc, backing: std.mem.Allocator, slot: *Value) void {
        const obj = slot.*;
        std.debug.assert(obj.isHeapObject());
        // Every address reached from a root or a reference slot must be a cell this
        // collector handed out. It is the cheapest possible statement of the rooting
        // invariant, and it is where a violation is still attributable: one
        // allocation later the address has been recycled or poisoned, and the failure
        // surfaces as a corrupt `layout` byte in `forEachReference` with no way back
        // to the slot that named it. Free, since marking needs the slot anyway.
        const at = self.slotOf(obj.raw()) orelse {
            std.debug.print(
                "GC: slot @0x{x} names 0x{x}, which is not a live cell — " ++
                    "something held a Value across an allocation without rooting it\n",
                .{ @intFromPtr(slot), obj.raw() },
            );
            @panic("traced a dangling reference");
        };
        if (at.span.marked.isSet(at.index)) return;
        at.span.marked.set(at.index);
        self.worklist.append(backing, obj) catch @panic("GC OOM");
    }

    fn isMarked(self: *const Gc, addr: usize) bool {
        const at = self.slotOf(addr) orelse return false;
        return at.span.marked.isSet(at.index);
    }

    fn verifyEdge(self: *Gc, parent: Value, slot: *Value) void {
        const last = self.sanctioned.get(@intFromPtr(slot)) orelse return;
        const actual = slot.*.raw();
        if (last == actual) return;

        self.barrier_violations += 1;
        // Strict mode only, and not merely to reduce noise: `zig build test` reports a
        // test step as *failed* when the test binary writes anything to stderr, even
        // with every test passing. The one caller that clears `strict` is the test that
        // triggers a violation on purpose, so a report here would fail the build on a
        // green suite. Counting mode asserts on `barrier_violations`; strict mode is the
        // one that needs prose, because it is about to abort.
        if (!self.gc_verify_strict) return;

        // The offset is the useful half of the report: a cell start plus a byte
        // offset identifies the field, which a bare slot address does not. Heap
        // references are stored verbatim and an object reference *is* its cell
        // start, so the subtraction is exact.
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
        for (self.spans.items) |span| {
            var it = span.allocated.iterator(.{});
            while (it.next()) |i| object.forEachReference(span.cell(i), self, adopt);
        }
    }

    pub fn collect(self: *Gc, _: *Heap, roots: anytype) Stats {
        // `collect` takes its scratch from `backing` directly, never from `alloc`,
        // so it can never re-enter. An allocation from inside a collection would
        // mark against a half-built forwarding table.
        std.debug.assert(!self.in_collection);
        self.in_collection = true;
        defer self.in_collection = false;
        // Collecting on the interpreter thread means a paused interpreter is a frozen
        // heap anyway; this only labels the samples that land here.
        sampler.gcBegin();
        defer sampler.gcEnd();

        // Every collection lands here — an allocation-driven one, `gc_stress`, and
        // `collectRegistered` alike — so this is the one place the clock belongs.
        const started = monotonicNs();
        defer self.total_time_ns += monotonicNs() - started;
        defer self.releaseReclaimed();

        const backing = self.backing;

        // A fresh cycle starts with nothing marked. Retain the capacity so
        // repeated collections don't re-grow the table.
        self.worklist.clearRetainingCapacity();
        self.weak_slots.clearRetainingCapacity();

        for (self.spans.items) |span| span.marked.unsetAll();

        // --- mark: seed from roots, then trace to fixpoint ---
        // `parent` is meaningful only while draining the worklist, where it names the
        // object whose slots are being visited. The root walks leave it `absent`; they
        // use a visitor that never reads it, because a root is not an edge out of an
        // object and is not the barrier's business (see `verifyEdge`).
        const Ctx = struct { gc: *Gc, backing: std.mem.Allocator, parent: Value = Value.absent };
        var ctx = Ctx{ .gc = self, .backing = backing };
        roots.forEachRoot(&ctx, struct {
            fn f(c: *Ctx, slot: *Value) void {
                c.gc.mark(c.backing, slot);
            }
        }.f);

        while (self.worklist.pop()) |obj| {
            ctx.parent = obj;
            object.forEachReference(obj, &ctx, struct {
                fn f(c: *Ctx, slot: *Value) void {
                    // Check before marking, so the report describes the slot as the
                    // mutator left it. `mark`'s own dangling-reference check would
                    // otherwise fire first on the very corruption a bypassed barrier
                    // causes, and blame the rooting discipline for it.
                    if (c.gc.gc_verify_barriers) c.gc.verifyEdge(c.parent, slot);
                    c.gc.mark(c.backing, slot);
                }
            }.f);
            object.forEachWeakReference(obj, &ctx, struct {
                fn f(c: *Ctx, slot: *Value) void {
                    c.gc.weak_slots.append(c.backing, slot) catch @panic("GC OOM");
                }
            }.f);
        }
        // Before either sweep: the dead cells are still there to compare against, and
        // a compacting sweep then copies the cleared slots.
        for (self.weak_slots.items) |slot| {
            if (!self.isMarked(slot.raw())) slot.* = Value.qnil;
        }
        // Not generational: every collection is the whole heap.
        sampler.gcTraced(true);

        if (self.gc_compact) {
            const stats = self.compactingSweep(roots);
            // After the fix-up pass, so the slots read here hold post-relocation
            // addresses.
            if (self.gc_verify_barriers) self.reseedSanctioned();
            return stats;
        }

        // --- sweep: reclaim every unmarked cell, in place ---
        var freed: usize = 0;
        for (self.spans.items) |span| {
            var it = span.allocated.iterator(.{});
            while (it.next()) |i| {
                if (span.marked.isSet(i)) continue;
                object.finalize(span.cell(i));
                self.freeSlot(.{ .span = span, .index = i });
                freed += 1;
            }
        }
        self.releaseEmptyLargeSpans();

        // After the sweep: entries for slots in the cells just freed have to go, or a
        // recycled address carries a dead object's value into the next cycle.
        if (self.gc_verify_barriers) self.reseedSanctioned();

        return .{ .freed = freed, .live = self.live_cells };
    }

    /// The moving sweep: every survivor is copied to a fresh cell and every slot
    /// naming it is rewritten. Runs after marking, in place of the in-place sweep.
    ///
    /// Three passes, and the order between the last two is load-bearing:
    ///
    ///   1. **relocate** — copy each survivor, record `old -> new`, keep the old
    ///      block allocated.
    ///   2. **fix up** — rewrite every root slot and every reference slot that
    ///      names an old address.
    ///   3. **poison and free** the old blocks.
    ///
    /// Step 3 cannot be folded into step 1. Freeing a survivor's old block as it
    /// is copied lets `backing` hand that same address straight back as a *later*
    /// survivor's new block; the forwarding table then holds `X -> Y` while a live
    /// object sits at `X`, and the fix-up pass rewrites a slot that was already
    /// correct into one pointing at the wrong object. Holding the old blocks until
    /// the walk is done keeps the old and new address ranges disjoint, which also
    /// makes it harmless to visit the same slot twice (a slot already rewritten
    /// holds a new address, and no new address is a key).
    ///
    /// Garbage cells *are* freed in step 1. Their addresses were never marked, so
    /// they are never forwarding-table keys, and reusing one for a new cell is
    /// invisible to the walk.
    fn compactingSweep(self: *Gc, roots: anytype) Stats {
        const backing = self.backing;
        self.forwards.clearRetainingCapacity();
        self.old_blocks.clearRetainingCapacity();

        // --- 1: reclaim everything unmarked, and list the survivors to move ---
        var freed: usize = 0;
        for (self.spans.items) |span| {
            var it = span.allocated.iterator(.{});
            while (it.next()) |i| {
                const at: Slot = .{ .span = span, .index = i };
                if (!span.marked.isSet(i)) {
                    object.finalize(span.cell(i));
                    self.freeSlot(at);
                    freed += 1;
                    continue;
                }
                // A pinned survivor stays exactly where it is. It keeps its cell, so
                // it gets no forwarding entry (nothing names an address that changed)
                // and its slot does not join `old_blocks` (it must not be poisoned or
                // freed). Pinning promises an address and nothing else: the object was
                // still marked, still traced, and would still have been reclaimed
                // above had it been unreachable.
                //
                // It also cannot owe an identity hash by the time it matters — the
                // hash is derived from the address, and this address is now permanent
                // for as long as the pin holds. `needsHashField` stays true and keeps
                // deriving the same value, which is exactly right.
                if (self.pins.contains(span.cell(i).raw())) continue;
                self.old_blocks.append(backing, at) catch @panic("GC OOM");
            }
        }
        self.releaseEmptyLargeSpans();

        // --- 2: relocate every survivor, keeping its old slot allocated ---
        for (self.old_blocks.items) |at| {
            const old = at.span.cell(at.index);
            const addr = old.raw();
            // One word longer if this object owes an identity hash: the value the
            // mutator saw came from `addr`, which is about to stop meaning anything,
            // so the move is the last chance to pin it (`object.identityHash`).
            const owes_hash = object.needsHashField(old);
            const slot = at.span.slot(at.index);
            const fits = @max(slot.len, (object.sizeOf(old) + 7) / 8);
            const moved = self.allocSlot(fits + @intFromBool(owes_hash)) catch @panic("GC OOM");
            @memcpy(moved[0..slot.len], slot);
            if (owes_hash) object.installIdentityHash(Value.fromRaw(@intFromPtr(moved.ptr)), addr);
            self.forwards.put(backing, addr, @intFromPtr(moved.ptr)) catch @panic("GC OOM");
            self.relocations += 1;
        }

        // --- 3: repoint every slot that named a relocated cell ---
        const forward = struct {
            fn f(gc: *Gc, slot: *Value) void {
                if (gc.forwards.get(slot.raw())) |moved| slot.* = Value.fromRaw(moved);
            }
        }.f;

        roots.forEachRoot(self, forward);
        // The old copies are visited too, harmlessly: they are about to go. Nothing
        // here dereferences a reference — `forEachReference` switches on the layout
        // byte and reads lengths, all of which came across in the copy.
        for (self.spans.items) |span| {
            var it = span.allocated.iterator(.{});
            while (it.next()) |i| {
                object.forEachReference(span.cell(i), self, forward);
                object.forEachWeakReference(span.cell(i), self, forward);
            }
        }

        // --- 4: now the old slots can go, poisoned so a pointer the VM failed to
        // re-derive reads as obvious garbage rather than as a plausible stale copy.
        for (self.old_blocks.items) |at| self.freeSlot(at);
        self.old_blocks.clearRetainingCapacity();
        self.releaseEmptyLargeSpans();

        return .{ .freed = freed, .live = self.live_cells };
    }

    /// Poison a cell's slot and give it back: to its class's free list, or for a large
    /// cell, its span to `releaseEmptyLargeSpans`. Retires any pin on the way out, or
    /// a stale entry would pin whatever new object landed on the recycled address.
    fn freeSlot(self: *Gc, at: Slot) void {
        const slot = at.span.slot(at.index);
        _ = self.pins.remove(@intFromPtr(slot.ptr));
        @memset(slot, poison);
        at.span.allocated.unset(at.index);
        self.live_cells -= 1;
        if (at.span.class != null) self.reclaimed.append(self.backing, at) catch @panic("GC OOM");
    }

    fn releaseReclaimed(self: *Gc) void {
        for (self.reclaimed.items) |at| {
            self.classes[at.span.class.?].free.append(self.backing, at) catch @panic("GC OOM");
        }
        self.reclaimed.clearRetainingCapacity();
    }

    fn releaseEmptyLargeSpans(self: *Gc) void {
        var write: usize = 0;
        for (self.spans.items) |span| {
            if (span.class == null and span.allocated.count() == 0) {
                self.destroySpan(span);
                continue;
            }
            self.spans.items[write] = span;
            write += 1;
        }
        self.spans.shrinkRetainingCapacity(write);
    }
};

const testing = std.testing;

/// A `Gc` with both hostility levers off, whatever `-Dgc-stress`/`-Dgc-compact`
/// made the default.
///
/// The tests below assert exact reclamation arithmetic — "this collection freed
/// two cells", "the survivor is still at this address". Stress-collecting during
/// setup changes the counts, and relocating survivors invalidates every `Value`
/// held in a Zig local across a `collect`. Both are the point of those modes and
/// neither is what these tests are about: they check the collector's own
/// mechanics, and are the oracle the hostile modes have to agree with. The
/// hostile paths get their own tests at the bottom of this file, plus the rest of
/// the suite run under `-Dgc-stress -Dgc-compact`.
fn plainGc() !*Gc {
    var gc = try Gc.init(testing.allocator);
    gc.gc_stress = false;
    gc.gc_compact = false;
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

test "sweep reclaims objects no root points at, keeps the rooted ones" {
    const proc = try Process.initWithGc(testing.allocator, try plainGc());
    defer proc.deinit(testing.allocator);
    const heap = proc.runtime().heap;
    const gc = heap.gc;

    // The survivor is held through a scope, which lives on the ec's handle stack — a
    // real VM root — so collecting against the VM keeps it and the whole bootstrap
    // graph, and reclaims only what nothing points at.
    const scope = proc.newScope();
    defer scope.release();
    const keep = scope.holdRef(try proc.newString("rooted"));
    _ = try proc.newString("garbage 1"); // reachable from nothing
    _ = try proc.newString("garbage 2");

    const before = gc.cellCount();
    _ = gc.collect(heap, proc.getVm());

    // The two unrooted strings are gone (a strict drop, not an exact census that the
    // bootstrap graph would make brittle), and the held one survives intact.
    try testing.expect(gc.cellCount() < before);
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
    const inner = try RString.init(rt, "held only by the array", Value.absent);
    try arr.get().cast(RArray).push(rt, inner);
    const garbage = try RString.init(rt, "unreachable", Value.absent);

    _ = gc.collect(heap, proc.getVm());

    try testing.expect(gc.isLive(inner)); // reached two edges deep
    try testing.expect(!gc.isLive(garbage));
    try testing.expectEqualStrings("held only by the array", inner.cast(RString).slice());
}

test "a reference cycle does not wedge the mark phase" {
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
    const garbage = try RArray.init(rt, 1, Value.absent); // unrooted

    _ = gc.collect(heap, proc.getVm()); // must terminate despite the cycle

    try testing.expect(gc.isLive(a.get()));
    try testing.expect(gc.isLive(b.get()));
    try testing.expect(!gc.isLive(garbage));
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
    // range (`(1..)`) are not references, and handing either to the marker trips its
    // rooting assert.
    const lo = scope.holdRef(try proc.newString("a"));
    const hi = scope.holdRef(try proc.newString("z"));
    const strs = scope.holdRef(try RRange.init(rt, rt.cRange, lo.get(), hi.get(), false));
    const open = scope.holdRef(try RRange.init(rt, rt.cRange, Value.fromInt(1), Value.qnil, false));

    _ = gc.collect(heap, proc.getVm());

    try testing.expect(gc.isLive(strs.get().cast(RRange).begin));
    try testing.expectEqualStrings("a", strs.get().cast(RRange).begin.cast(RString).slice());
    try testing.expectEqual(Value.fromInt(1), open.get().cast(RRange).begin);
    try testing.expectEqual(Value.qnil, open.get().cast(RRange).end);
}

test "collecting reclaims every object no root points at" {
    const proc = try Process.initWithGc(testing.allocator, try plainGc());
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const heap = rt.heap;
    const gc = heap.gc;

    // Nothing holds these, so nothing marks them: they are all reclaimed while the
    // VM's own graph (which the roots do reach) survives.
    const str = try RString.init(rt, "x", Value.absent);
    const arr = try RArray.init(rt, 3, Value.absent); // handle + buffer

    _ = gc.collect(heap, proc.getVm());

    try testing.expect(!gc.isLive(str));
    try testing.expect(!gc.isLive(arr));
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
    const garbage = try RString.init(rt, "garbage", Value.absent);
    // Plain settings, so nothing armed a collection on its own.
    try testing.expect(!gc.gc_requested);

    // The hook behind `GC.start`. All it does is record the wish; whoever runs the
    // collector is the one who acts on it.
    gc.requestGc();
    try testing.expect(gc.gc_requested);

    _ = gc.collect(heap, proc.getVm());
    try testing.expect(gc.isLive(keep.get()));
    try testing.expect(!gc.isLive(garbage));

    // Collecting does *not* clear the request — `afterCollect` does, so it stays armed
    // until whoever paired the two calls acts on the live count.
    try testing.expect(gc.gc_requested);
    gc.afterCollect(gc.cellCount());
    try testing.expect(!gc.gc_requested);

    // `GC.stress`: arm after *every* allocation, however small the heap.
    gc.gc_stress = true;
    _ = try RString.init(rt, "armed the moment it exists", Value.absent);
    try testing.expect(gc.gc_requested);
    gc.gc_stress = false;
}

test "a class with no name in the table lives and dies with its instances" {
    const proc = try Process.initWithGc(testing.allocator, try plainGc());
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const heap = rt.heap;
    const gc = heap.gc;

    // What `Class.new` produces: a class the runtime has no name for and does not
    // root. This is the case a class *table* could not express — an entry indexed by
    // an ever-growing id is a strong root, so a program generating classes at runtime
    // would never be able to reclaim one.
    const anon = try RClass.init(rt, Value.qnil, Value.absent, Value.absent);
    const inst = try RString.init(rt, "an instance", anon);

    {
        // Rooting only the *instance*: the class survives because the instance's header
        // references it, traced by `forEachReference` like any other slot.
        const scope = proc.newScope();
        defer scope.release();
        _ = scope.holdRef(inst);
        _ = gc.collect(heap, proc.getVm());
        try testing.expect(gc.isLive(anon));
        try testing.expect(gc.isLive(inst));
        try testing.expectEqual(Value.qnil, anon.cast(RClass).classpath);
    }

    // Drop the instance and the class goes with it: nothing points at either now.
    _ = gc.collect(heap, proc.getVm());
    try testing.expect(!gc.isLive(anon));
    try testing.expect(!gc.isLive(inst));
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
    const garbage = try RString.init(rt, "unrooted garbage", Value.absent);

    // Root only the class. The secret survives via class -> const_table -> value; the
    // garbage, which nothing references, is reclaimed.
    _ = gc.collect(heap, proc.getVm());
    try testing.expect(gc.isLive(secret));
    try testing.expect(!gc.isLive(garbage));
    try testing.expectEqual(secret, holder.get().cast(RClass).constGet(name));
    try testing.expectEqualStrings("only reachable via the constant", secret.cast(RString).slice());
}

test "an ISeq's operand pools are traced, so a heap constant in one is not garbage" {
    const proc = try Process.initWithGc(testing.allocator, try plainGc());
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const heap = rt.heap;
    const gc = heap.gc;

    const scope = proc.newScope();
    defer scope.release();

    // The bug this exists to prevent. Until an ISeq was a cell, `consts` was a plain
    // `[]Value` nothing traced, latent only because every `ldrimm` operand the compiler
    // emitted was a Fixnum. Frozen string literals live in that pool now, so put a heap
    // object in it: the previous shape would hand `eval` a freed cell, here it is an
    // ordinary traced edge.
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
    const garbage = try RString.init(rt, "unrooted garbage", Value.absent);

    // Root only the ISeq. Both operands survive two edges deep — iseq -> buffer ->
    // operand — and the buffers themselves survive because nothing but tracing names
    // them at all.
    _ = gc.collect(heap, proc.getVm());

    try testing.expect(gc.isLive(operand));
    try testing.expect(gc.isLive(literal));
    try testing.expect(!gc.isLive(garbage));
    try testing.expectEqualStrings(
        "a heap ldrimm operand",
        iseq.get().cast(RISeq).constSlice()[0].cast(RString).slice(),
    );
    try testing.expectEqualStrings(
        "a frozen string literal",
        iseq.get().cast(RISeq).constSlice()[1].cast(RString).slice(),
    );

    // The symbol region is inline `u32`s and deliberately *not* traced: the names those
    // ids index live in the `SymbolTable`'s own immovable allocation, which outlives
    // every ISeq. Reading one back after a collection is the claim.
    try testing.expectEqual(2, @backingInt(iseq.get().cast(RISeq).symbolIds()[0]));
}

test "a child ISeq is reachable only through its parent, and dies with it" {
    const proc = try Process.initWithGc(testing.allocator, try plainGc());
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const heap = rt.heap;
    const gc = heap.gc;

    // The shape `def` produces: a nested method body the outer sequence names by index
    // and nothing else names at all. This is what `define_method` will need, and the
    // reason a malloc'd ISeq could never be the target of a method-table edge.
    var child_words = [_]u64{1};
    const child = try RISeq.init(rt, @fromBackingInt(@intCast(1)), &child_words, Value.absent, Value.absent, &.{}, &.{}, Value.absent, Value.absent, .{}, .{}, Value.absent);

    const children = try ArrayBuffer.init(rt, 1);
    children.cast(ArrayBuffer).push(rt.heap, child);

    var parent_words = [_]u64{2};
    const parent = try RISeq.init(rt, @fromBackingInt(@intCast(2)), &parent_words, Value.absent, children, &.{}, &.{}, Value.absent, Value.absent, .{}, .{}, Value.absent);

    {
        const scope = proc.newScope();
        defer scope.release();
        _ = scope.holdRef(parent);
        _ = gc.collect(heap, proc.getVm());
        try testing.expect(gc.isLive(child)); // reached only via parent -> children -> child
        try testing.expect(gc.isLive(parent));
    }

    // Drop the parent and the whole tree goes in one collection — an ISeq is an
    // ordinary object, not a permanent pin, which is the half of this that the old
    // `ISeq.deinit` recursion was hand-written to do.
    _ = gc.collect(heap, proc.getVm());
    try testing.expect(!gc.isLive(child));
    try testing.expect(!gc.isLive(parent));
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
    const garbage = try RString.init(rt, "garbage", Value.absent);

    _ = gc.collect(heap, proc.getVm());
    try testing.expect(gc.isLive(keep.get()));
    try testing.expect(!gc.isLive(garbage));

    // Idempotent: with the roots unchanged, a second pass frees nothing new and the
    // survivor is still there.
    _ = gc.collect(heap, proc.getVm());
    try testing.expect(gc.isLive(keep.get()));
}

/// A collector that relocates but does not stress: `gc_compact` on, `gc_stress`
/// off. The two tests below are about what compaction *does*, so setup has to be
/// deterministic — with stress on, `RArray.init`'s two allocations would each
/// service a collection and the addresses recorded before `collect` would already
/// be one relocation out of date. The interaction of the two modes is covered by
/// running the rest of the suite under `-Dgc-stress -Dgc-compact`.
fn compactingGc() !*Gc {
    var gc = try Gc.init(testing.allocator);
    gc.gc_stress = false;
    gc.gc_compact = true;
    gc.gc_verify_barriers = false;
    return gc;
}

test "compaction relocates every survivor and rewrites every slot naming one" {
    const proc = try Process.initWithGc(testing.allocator, try compactingGc());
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

    // Every one of the three moved. This collector relocates unconditionally, so
    // "did not move" is a fix-up bug and never a legitimate outcome. The held array is
    // re-read through its handle, which the collector rewrote.
    try testing.expect(arr.get().raw() != old_arr);
    const buf = arr.get().cast(RArray).buf;
    try testing.expect(buf.raw() != old_buf);
    const moved_inner = arr.get().cast(RArray).slice()[0];
    try testing.expect(moved_inner.raw() != old_inner);

    // And the graph still reads through the root, which is the part that fails if
    // fix-up updated the root but missed a reference slot: the string's bytes came
    // across the relocation and the two interior edges point at the new cells.
    try testing.expectEqualStrings(
        "held only by the array",
        moved_inner.cast(RString).slice(),
    );
    try testing.expect(gc.isLive(arr.get()));
    try testing.expect(gc.isLive(buf));
    try testing.expect(gc.isLive(moved_inner));
}

test "a Value held across a compacting collection goes stale, and isLive says so" {
    const proc = try Process.initWithGc(testing.allocator, try compactingGc());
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
    // it still names the pre-relocation address — which by then has been poisoned and
    // freed. `isLive` answering `false` for it is what makes the rest of the suite's
    // rooting bugs detectable rather than merely latent. The handle followed the move.
    try testing.expect(!gc.isLive(Value.fromRaw(before)));
    try testing.expect(gc.isLive(survivor.get()));
    try testing.expect(survivor.get().raw() != before);
    try testing.expectEqualStrings("survivor", survivor.get().cast(RString).slice());
}

test "an identity hash observed before a relocation survives it" {
    const proc = try Process.initWithGc(testing.allocator, try compactingGc());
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
    const proc = try Process.initWithGc(testing.allocator, try compactingGc());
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

    // Hashing it now reads the current address, and *that* is the value pinned by
    // the next move — the state machine restarts from wherever the object is.
    const observed = object.identityHash(v.get());
    _ = gc.collect(heap, proc.getVm());
    try testing.expectEqual(observed, object.identityHash(v.get()));
}

test "an object key stays findable in a hash across a compacting collection" {
    const proc = try Process.initWithGc(testing.allocator, try compactingGc());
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
/// have it count. Production keeps `strict` on — a bypassed store is a bug, and the
/// point of the check is to stop at the collection that noticed it.
fn verifyingGc() !*Gc {
    var gc = try Gc.init(testing.allocator);
    gc.gc_stress = false;
    gc.gc_compact = false;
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

    // The first collection adopts the buffer's element slot: it has never been traced
    // before, which is not a violation (see `verifyEdge`). Measure from the baseline
    // after adoption, since the VM's own graph is traced here too.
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

    // Three collections, no new barrier call ever. This is what pins the decision to key
    // `sanctioned` on the stored *value* rather than on a "the barrier fired for this
    // slot since the last GC" flag: a flag would have to be cleared each cycle, and
    // every one of these collections would then report a violation for an edge that
    // nothing ever touched. Most edges in a real heap are this kind.
    _ = gc.collect(heap, proc.getVm());
    _ = gc.collect(heap, proc.getVm());
    _ = gc.collect(heap, proc.getVm());

    try testing.expectEqual(base, gc.barrier_violations);
    try testing.expectEqualStrings(
        "written once, never rewritten",
        arr.get().cast(RArray).slice()[0].cast(RString).slice(),
    );
}

test "a module reachable only through an iclass survives compaction, splice and all" {
    const proc = try Process.initWithGc(testing.allocator, try compactingGc());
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
    // reading a freed cell rather than merely losing a method.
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
    const proc = try Process.initWithGc(testing.allocator, try compactingGc());
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const heap = rt.heap;
    const gc = heap.gc;

    const scope = proc.newScope();
    defer scope.release();

    // Two survivors reachable the same way, differing only in the pin. The
    // unpinned one is the control: this collector relocates unconditionally, so it
    // *must* move, and a test where nothing moved would prove nothing.
    const pinned = scope.holdRef(try RString.init(rt, "native code holds this", Value.absent));
    const loose = scope.holdRef(try RString.init(rt, "ordinary", Value.absent));
    try testing.expect(heap.pin(pinned.get()));
    try testing.expect(heap.isPinned(pinned.get()));

    const pinned_addr = pinned.get().raw();
    const loose_addr = loose.get().raw();

    _ = gc.collect(heap, proc.getVm());

    try testing.expectEqual(pinned_addr, pinned.get().raw());
    try testing.expect(loose.get().raw() != loose_addr);

    // Not merely unmoved — still the object, still readable, and still the cell the
    // collector tracks. A pinned survivor that was skipped by the relocation pass
    // but dropped from `cells` would satisfy the address check and fail here.
    try testing.expect(gc.isLive(pinned.get()));
    try testing.expectEqualStrings("native code holds this", pinned.get().cast(RString).slice());

    // Unpinning releases it: the very next collection relocates it like anything
    // else, which is what makes a scoped pin around a native call sound.
    try testing.expect(heap.unpin(pinned.get()));
    try testing.expect(!heap.isPinned(pinned.get()));
    _ = gc.collect(heap, proc.getVm());
    try testing.expect(pinned.get().raw() != pinned_addr);
    try testing.expectEqualStrings("native code holds this", pinned.get().cast(RString).slice());
}

test "pinning is a bit, not a count, and is not rooting" {
    const proc = try Process.initWithGc(testing.allocator, try compactingGc());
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
    // — an address promise, not a liveness one. Conflating the two would leak every
    // object a native frame ever touched.
    _ = gc.collect(heap, proc.getVm());
    try testing.expect(!gc.isLive(Value.fromRaw(doomed)));
}

test "reclaiming a pinned cell retires its pin, so a recycled address is not pinned" {
    // The hazard a side table has and a header bit does not: the bit dies with the
    // cell, an entry keyed on the address does not. `backing` hands the same block
    // straight back for a same-sized allocation, so a leaked entry would pin an
    // unrelated new object — silently, and only under compaction.
    const proc = try Process.initWithGc(testing.allocator, try compactingGc());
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

    // Rooted by nothing: reclaimed, and the pin retired with it.
    _ = gc.collect(heap, proc.getVm());
    try testing.expect(!gc.isLive(Value.fromRaw(addr)));
    try testing.expectEqual(0, gc.pins.count());

    // Same byte size, so the allocator is free to reuse the block. Whether it
    // actually does is its business — the assertion is about the pin state, which
    // must be "not pinned" either way.
    const scope = proc.newScope();
    defer scope.release();
    const reused = scope.holdRef(try RString.init(rt, "reused", Value.absent));
    try testing.expect(!heap.isPinned(reused.get()));

    const reused_before = reused.get().raw();
    _ = gc.collect(heap, proc.getVm());

    // It relocated like any unpinned survivor. Had the stale entry survived *and*
    // the address been recycled, this would have stayed put.
    if (reused_before == addr) try testing.expect(reused.get().raw() != addr);
    try testing.expectEqualStrings("reused", reused.get().cast(RString).slice());
}

test "an identity hash observed on a pinned object stays derived from its address" {
    const proc = try Process.initWithGc(testing.allocator, try compactingGc());
    defer proc.deinit(testing.allocator);

    const v = try proc.newString("hashed and pinned");
    try testing.expect(proc.runtime().heap.pin(v));
    const before = object.identityHash(v);

    var slots = [_]Value{v};
    var roots = Roots{ .slots = &slots };
    _ = proc.runtime().heap.gc.collect(proc.runtime().heap, &roots);

    // The hash-materializing path (`needsHashField` -> grow by a word) only runs on
    // relocation, and a pinned object never relocates. So the hash keeps coming from
    // the address — which is exactly as stable as the pin, and the cell never grew.
    try testing.expectEqual(v, slots[0]);
    try testing.expectEqual(before, object.identityHash(slots[0]));
    try testing.expectEqual(RString.cellSize("hashed and pinned".len), object.sizeOf(slots[0]));
}
