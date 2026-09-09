const std = @import("std");
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;
const Gc = @import("gc.zig").Gc;
const Heap = @import("heap.zig").Heap;
const handle = @import("handle.zig");
const SymbolId = @import("symbol.zig").SymbolId;
const SymbolTable = @import("symbol.zig").SymbolTable;
const RString = @import("string.zig").RString;
const RArray = @import("array.zig").RArray;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;

// Hash table ported from st.c in CRuby.
//
// Two cells, mirroring CRuby's split of the `RHash` Ruby object from the `st_table`
// it wraps — but both cells are *monomorphic* (their memory shape is the same for
// every key/value typing), so the genericity lives entirely in `Hash(K, V)`, an
// access layer, and the collector needs no per-typing code:
//
//   Hash(K, V) — the handle. A fixed `{ header, table }` cell (layout `.hash`) for
//                every typing; carries the class and points at the current table.
//                `RHash` and `SymbolIdHash` below are just instantiations.
//   StHash     — st.c's `st_table` + its `[entries | bins]` block, in one classless
//                cell (layout `.st_hash`). Self-describing: it stamps the entry
//                stride and which entry slots hold heap references, so one
//                data-driven scanner/sizer serves every typing. Replaced wholesale
//                on grow (MMTk gives allocate-and-copy, not realloc).
//
// WIP / not yet ported:
//   * The small-table (entry_power <= 4) linear-search-without-bins optimization;
//     for now every table has bins.
//   * `rb_fstring`: `#[]=` does not dup-and-freeze a String key, so mutating one
//     after insertion strands its entry. No frozen bit exists yet.
//   * `rb_exec_recursive_outer`: a self-referential key recurses until the VM's
//     re-entry limit and raises `SystemStackError` rather than terminating cleanly.
//   * `to_int` coercion of a `hash` answer; a non-Integer raises `TypeError`.

// --- reserved bin values (st.c EMPTY_BIN / DELETED_BIN / ENTRY_BASE) ---
const empty_bin: usize = 0;
const deleted_bin: usize = 1;
/// A real bin stores `entry_index + entry_base`, keeping 0/1 free as sentinels.
const entry_base: usize = 2;

/// The hash stamped on a deleted entry (st.c RESERVED_HASH_VAL). No live entry may
/// carry it, so `doHash` reroutes a key that lands here to `reserved_hash_substitution`.
const reserved_hash: u64 = std.math.maxInt(u64);
const reserved_hash_substitution: u64 = 0;

/// Keep a real hash off the tombstone stamp (st.c `normalize_hash_value`). The cost is
/// a bin shared with hash zero, for the one key in 2^64 that needs it.
fn normalizeHash(h: u64) u64 {
    return if (h == reserved_hash) reserved_hash_substitution else h;
}

/// Live entries this many times fewer than allocated ones makes a rebuild shrink the
/// table rather than keep its size (st.c REBUILD_THRESHOLD).
const rebuild_threshold = 4;

/// Below this power a table uses linear search with no bins (st.c). Not yet honored
/// — recorded so the future optimization has a name.
const max_power2_without_bins = 4;

const minimal_power2 = 2;
const max_power2 = @bitSizeOf(usize) - 2;

/// Per-size table geometry — the port of st.c's `struct st_features`.
const StFeatures = struct {
    /// Power of 2 for the number of allocated entries (equals the row index).
    entry_power: u8,
    /// Power of 2 for the number of allocated bins (2–4× the entries).
    bin_power: u8,
    /// Bin width: 0 = 8-bit, 1 = 16-bit, 2 = 32-bit, 3 = 64-bit.
    size_ind: u8,
    /// Size of the packed bins array, counted in `usize` words.
    bins_words: usize,
};

const features = blk: {
    var f: [max_power2 + 1]StFeatures = undefined;
    for (&f, 0..) |*row, n| {
        const bin_power = n + 1;
        const size_ind = if (n < 8) 0 else if (n < 16) 1 else if (n < 32) 2 else 3;
        const bin_bits = 8 << size_ind; // 8, 16, 32, or 64
        row.* = .{
            .entry_power = @intCast(n),
            .bin_power = @intCast(bin_power),
            .size_ind = size_ind,
            .bins_words = (1 << bin_power) * bin_bits / @bitSizeOf(usize),
        };
    }
    break :blk f;
};

/// How a table hashes and compares its keys — st.c's `struct st_hash_type`, which is
/// a per-table pair of `hash` and `compare` pointers rather than anything intrinsic to
/// the key. Per-table is the load-bearing part: `RHash` and the VM's internal tables
/// both key on `Value` and do not agree on what makes two keys the same, so this
/// cannot be a decl hung off `Value` itself.
///
/// An implementation is any type providing:
///
/// ```zig
/// pub fn hash(key: K) u64
/// pub fn eql(a: K, b: K) bool
/// ```
///
/// `hash` may return anything; the table normalizes the one value it reserves.
///
/// A policy that has to run Ruby code declares `pub const dispatches = true` and takes
/// a `*Runtime` first, answering `Error!u64` and `Error!bool`. That is a different
/// contract for the table too — see `ObjectKeyOps` and `Hash`'s `dispatches` block.
pub fn DefaultKeyOps(comptime K: type) type {
    return struct {
        /// For a heap `Value` key: its identity hash, which survives relocation
        /// (`object.identityHash`) — an address would not, and both collectors move.
        /// For an immediate: fmix64 of the raw word. For everything else: Wyhash of
        /// the raw bytes.
        pub fn hash(key: K) u64 {
            if (comptime K == Value) {
                return if (key.isHeapObject()) object.identityHash(key) else object.mix64(key.raw());
            }
            return std.hash.Wyhash.hash(0, std.mem.asBytes(&key));
        }

        /// `Value` keys compare by identity; other keys by value.
        pub fn eql(a: K, b: K) bool {
            return if (comptime K == Value) a.raw() == b.raw() else std.meta.eql(a, b);
        }
    };
}

pub const KeyCtx = struct { rt: *Runtime, by_identity: bool };

/// The key policy for `SymbolIdHash`. Ids compare by value, like `DefaultKeyOps` —
/// what this adds is the check that the id is one the symbol table actually handed
/// out. `SymbolId` is a non-exhaustive enum, so any u32 casts into one, and a
/// fabricated id would otherwise sit in a method table hashing and comparing fine
/// while naming nothing.
///
/// `Ctx` is how the table knows to hand the symbol table down to here — the same slot
/// `ObjectKeyOps` uses for the runtime, minus the dispatching.
pub const SymbolKeyOps = struct {
    pub const Ctx = *const SymbolTable;

    pub fn hash(syms: Ctx, key: SymbolId) u64 {
        check(syms, key);
        return std.hash.Wyhash.hash(0, std.mem.asBytes(&key));
    }

    pub fn eql(syms: Ctx, a: SymbolId, b: SymbolId) bool {
        check(syms, a);
        check(syms, b);
        return a == b;
    }

    /// A fabricated id is a VM bug, not something a Ruby program can ask for — every
    /// id reaching these tables came from `intern`. So this panics rather than
    /// raising, and goes away with the other safety checks in a fast build.
    fn check(syms: Ctx, id: SymbolId) void {
        if (std.debug.runtime_safety and !syms.isInterned(id)) {
            std.debug.panic("hash key {d} is not an interned symbol", .{@backingInt(id)});
        }
    }
};

/// This struct is the key policy for a Ruby `Hash`. Two keys are the same based
/// on `hash` and `eql?` method calls. That means we need to call back in to
/// Ruby to get the values.
///
/// `dispatches` is what tells `Hash` these hooks need the runtime, can raise,
/// and can move or replace the table from under a walk.
pub const ObjectKeyOps = struct {
    pub const dispatches = true;

    /// Calls `hash` on an object.  Has a fast path for non-heap objects and
    /// for strings.
    pub fn hash(ctx: KeyCtx, key: Value) Error!u64 {
        if (ctx.by_identity) return DefaultKeyOps(Value).hash(key);

        // `rb_any_hash`: an immediate hashes by its word...
        if (!key.isHeapObject()) return hashBits(object.hashToFixnum(object.mix64(key.raw())));
        // ...and a string by its bytes. On the layout, not the class, which is CRuby's
        // check: a `String` subclass overriding `hash` is ignored here. `eql` below
        // does look at the class, so an overridden `eql?` is not — CRuby's asymmetry.
        if (key.isString()) {
            return hashBits(object.hashToFixnum(RString.hashOf(key)));
        }

        const scope = ctx.rt.heap.scope();
        defer scope.release();
        const k = scope.holdRef(key);

        const answer = try ctx.rt.dispatch(ctx.rt.id_hash, k.get(), &.{});
        if (!answer.isFixnum()) {
            return ctx.rt.raisef(ctx.rt.eTypeError, "hash must return an Integer, got {s}", .{
                ctx.rt.nameOfClassOf(answer),
            });
        }
        return hashBits(answer);
    }

    /// Calls `eql?` on the object.
    pub fn eql(ctx: KeyCtx, a: Value, b: Value) Error!bool {
        // The same object, and every immediate pair, settles here without dispatching.
        if (a.raw() == b.raw()) return true;
        // `compare_by_identity`: nothing but the same object is equal, so a raw-word
        // mismatch is the final answer — no contents, no `eql?`.
        if (ctx.by_identity) return false;

        if (isDirectString(ctx.rt, a) and isDirectString(ctx.rt, b)) {
            return RString.eqlBytes(a, b);
        }

        const scope = ctx.rt.heap.scope();
        defer scope.release();
        const ha = scope.holdRef(a);
        const hb = scope.holdRef(b);
        // Re-read both at the call: `dispatch` allocates, and a `&.{...}` on the Zig
        // stack is not a slot the collector updates.
        return (try ctx.rt.dispatch(ctx.rt.id_eql, ha.get(), &.{hb.get()})).isTruthy();
    }

    /// A `String` and not a subclass of one — `rb_any_cmp`'s `klass == rb_cString`.
    fn isDirectString(rt: *Runtime, v: Value) bool {
        return v.isString() and rt.classOf(v).raw() == rt.cString.raw();
    }

    /// A Ruby `hash` answers with an Integer, so the table hash is that Fixnum's value
    /// widened. Sign is kept: the bin is masked off the low bits either way.
    fn hashBits(fixnum: Value) u64 {
        return @bitCast(fixnum.toInt());
    }
};

/// A typed hash. Every instantiation shares one handle shape (`{ header, table }`,
/// layout `.hash`) and one backing-store type (`StHash`); only this access layer is
/// specialized on `K`/`V`. `KeyOps` supplies the key policy — see `DefaultKeyOps`.
/// Use `RHash`/`SymbolIdHash` below, or instantiate more.
pub fn Hash(comptime K: type, comptime V: type, comptime KeyOps: type) type {
    return struct {
        header: ObjectHeader,
        /// Heap reference to the `StHash`; repointed through the barrier on grow.
        table: Value = Value.absent,
        ifnone: Value = Value.qnil,
        by_identity: if (dispatches) bool else void = if (dispatches) false else {},

        const Self = @This();

        /// Whether `KeyOps` runs Ruby code.
        const dispatches = @hasDecl(KeyOps, "dispatches") and KeyOps.dispatches;

        /// Whether `KeyOps` is handed something on every key operation. Dispatching
        /// policies always are; one that only needs to look something up asks by
        /// declaring `Ctx` — see `SymbolKeyOps`.
        const has_ctx = dispatches or @hasDecl(KeyOps, "Ctx");

        /// A record-less table: `Set`'s store. Membership is "the key landed an entry",
        /// so there is nothing for `V` to be. Also picks the cell's layout tag, which
        /// is what keeps `Value.isHash()` false for a set.
        const is_set = V == void;

        /// What the key policy is handed. Nothing by default; the runtime plus this
        /// hash's `compare_by_identity` mode when it dispatches (see `KeyCtx`);
        /// otherwise whatever the policy asked for.
        const Ctx = if (dispatches) KeyCtx else if (has_ctx) KeyOps.Ctx else void;

        /// What a probe may fail with. Empty unless the policy dispatches, so `try`
        /// on the shared internals costs nothing for the tables that cannot raise.
        const Err = if (dispatches) Error else error{};
        const PutErr = Err || error{Full};

        /// Root key and value for hashes that call back out to Ruby.
        /// If the hash doesn't call back out, then just return the thing.
        const KeyArg = if (dispatches) handle.Held(K) else K;
        const ValArg = if (dispatches) handle.Held(V) else V;

        inline fn keyOf(k: KeyArg) K {
            return if (comptime dispatches) k.get() else k;
        }
        inline fn valOf(v: ValArg) V {
            return if (comptime dispatches) v.get() else v;
        }

        /// One table entry — st.c's `struct st_table_entry`, typed. `extern` so the
        /// field offsets the store stamps for the collector are stable. `hash` leads
        /// so `StHash` can spot a tombstone without knowing `K` or `V`.
        pub const Entry = extern struct {
            hash: u64,
            key: K,
            record: V,

            comptime {
                std.debug.assert(@offsetOf(Entry, "hash") == 0);
            }

            /// Deleted, and waiting for the next rebuild (st.c DELETED_ENTRY_P).
            fn isDeleted(e: *const Entry) bool {
                return e.hash == reserved_hash;
            }
        };

        /// What `shift` and `Iterator` hand back: the `[key, value]` of `Hash#shift`.
        pub const Pair = struct { key: K, value: V };

        pub const Iterator = struct {
            hash: *Self,
            index: usize,
            rebuilds: usize,
            bound: usize,

            pub fn next(it: *Iterator) error{HashModified}!?Pair {
                // Re-read rather than cache: `clear` swaps the cell, and reading the
                // live one is how that gets noticed instead of followed.
                const t = it.hash.table.cast(StHash);
                if (t.rebuilds_num != it.rebuilds or t.entries_bound != it.bound) {
                    return error.HashModified;
                }
                const es = entries(t);
                while (it.index < it.bound) {
                    const e = &es[it.index];
                    it.index += 1;
                    if (e.isDeleted()) continue; // a hole, from before the walk or during
                    return .{ .key = e.key, .value = e.record };
                }
                return null;
            }
        };

        /// Walk the live entries in insertion order. See `Iterator` for what may and
        /// may not be done to the hash during the walk.
        pub fn iterator(self: *Self) Iterator {
            const t = self.table.cast(StHash);
            return .{
                .hash = self,
                .index = t.entries_start,
                .rebuilds = t.rebuilds_num,
                .bound = t.entries_bound,
            };
        }

        /// What `StHash.init` records so the collector can size/scan this typing.
        const meta: StHash.Meta = .{
            .entry_size = @sizeOf(Entry),
            .key_off = @offsetOf(Entry, "key"),
            .record_off = @offsetOf(Entry, "record"),
            .key_ref = K == Value,
            .record_ref = V == Value,
        };

        /// Allocate an empty hash sized to hold at least `capacity` entries without a
        /// rebuild.
        pub fn init(mem: *Heap, capacity: usize, class: Value) !Value {
            const scope = mem.scope();
            defer scope.release();
            // Class is held bc allocCell could fire a GC, which could possibly
            // move the class ref
            const cls = scope.holdRef(class);
            const table = scope.holdRef(try StHash.init(mem, getPower2(capacity), meta));

            const cell = try mem.allocCell(@sizeOf(Self));
            const self: *Self = @ptrCast(cell.ptr);
            self.* = .{ .header = .{ .bits = .{ .layout = if (is_set) .set else .hash }, .class = cls.get() } };
            mem.writeRef(Value.fromHeapPtr(self), &self.table, table.get());
            return Value.fromHeapPtr(self);
        }

        /// Switch out our hash functions at compile time. A policy that calls back
        /// out to Ruby needs a runtime; one with a context of its own takes that in
        /// the same position; one with neither takes just the key.
        pub const doHash = if (dispatches) doHashRt else if (has_ctx) doHashCtx else doHashPlain;
        pub const get = if (dispatches) getRt else if (has_ctx) getCtx else getPlain;
        pub const put = if (dispatches) putRt else if (has_ctx) putCtx else putPlain;
        pub const delete = if (dispatches) deleteRt else if (has_ctx) deleteCtx else deletePlain;
        pub const includes = if (dispatches) includesRt else if (has_ctx) includesCtx else includesPlain;

        /// The non-dispatching path, always in context form. The `Plain` wrappers below
        /// are the same thing with a `void` context, so there is one body each.
        fn doHashCtx(ctx: Ctx, key: K) u64 {
            return normalizeHash(if (comptime has_ctx) KeyOps.hash(ctx, key) else KeyOps.hash(key));
        }

        fn doHashPlain(key: K) u64 {
            return doHashCtx({}, key);
        }

        fn doHashRt(ctx: Ctx, key: K) Error!u64 {
            return normalizeHash(try KeyOps.hash(ctx, key));
        }

        /// The dispatch context for an operation on `held`: the runtime, plus whether
        /// this hash compares by identity. Read once, up front — see `KeyCtx`.
        inline fn keyCtx(held: handle.Local(Self), rt: *Runtime) Ctx {
            return .{ .rt = rt, .by_identity = held.ptr().by_identity };
        }

        fn getCtx(self: *Self, ctx: Ctx, key: K) ?V {
            var p = Probe.init(self);
            return tableLookup(&p, ctx, key, doHashCtx(ctx, key)) catch unreachable;
        }

        fn getPlain(self: *Self, key: K) ?V {
            return getCtx(self, {}, key);
        }

        fn includesCtx(self: *Self, ctx: Ctx, key: K) bool {
            return getCtx(self, ctx, key) != null;
        }

        fn includesPlain(self: *Self, key: K) bool {
            return getCtx(self, {}, key) != null;
        }

        /// Dispatches `hash`/`eql?`, so it allocates and can raise, exactly like `get`.
        fn includesRt(self: *Self, rt: *Runtime, key: K) Error!bool {
            return (try getRt(self, rt, key)) != null;
        }

        /// Hashing and comparing are Ruby method calls, so this allocates, can collect,
        /// and can raise. The caller must hold `self` and `key` if it needs them after.
        fn getRt(self: *Self, rt: *Runtime, key: K) Error!?V {
            const scope = rt.heap.scope();
            defer scope.release();
            const hself = scope.hold(Self, Value.fromHeapPtr(self));
            const hkey = scope.holdIf(K, key);
            const ctx = keyCtx(hself, rt);

            // Hashed before any raw table pointer is taken, since it dispatches.
            const h = try doHashRt(ctx, hkey.get());
            var p = Probe.init(hself);
            return tableLookup(&p, ctx, hkey, h);
        }

        fn putPlain(self: *Self, mem: *Heap, key: K, value: V) !void {
            return putCtx(self, {}, mem, key, value);
        }

        fn putCtx(self: *Self, ctx: Ctx, mem: *Heap, key: K, value: V) !void {
            const scope = mem.scope();
            defer scope.release();
            const h = scope.hold(Self, Value.fromHeapPtr(self));
            const k = scope.holdIf(K, key);
            const v = scope.holdIf(V, value);
            const hv = doHashCtx(ctx, key);

            var p = Probe.init(h.ptr());
            tablePut(&p, ctx, mem, k.get(), v.get(), hv) catch |err| switch (err) {
                error.Full => {
                    // Rebuild compacts in place or hands back a new table; only the
                    // latter needs repointing (old handle -> young table) through
                    // the barrier.
                    const rebuilt = try rebuild(h.ptr().table.cast(StHash), mem);
                    if (rebuilt.raw() != h.ptr().table.raw()) {
                        mem.writeRef(h.get(), &h.ptr().table, rebuilt);
                    }
                    // Room now; the same insert cannot report `Full` again.
                    var again = Probe.init(h.ptr());
                    tablePut(&again, ctx, mem, k.get(), v.get(), hv) catch unreachable;
                },
            };
        }

        fn putRt(self: *Self, rt: *Runtime, key: K, value: V) Error!void {
            const scope = rt.heap.scope();
            defer scope.release();
            const hself = scope.hold(Self, Value.fromHeapPtr(self));
            const hkey = scope.holdIf(K, key);
            const hval = scope.holdIf(V, value);
            const ctx = keyCtx(hself, rt);

            const h = try doHashRt(ctx, hkey.get());
            // Looped rather than retried once: a compare can run Ruby code that fills
            // the table this just grew, so `Full` is not a one-shot condition here.
            // Each round grows it again, and `eql?` running more than once for a single
            // insert is something Ruby permits.
            while (true) {
                var p = Probe.init(hself);
                tablePut(&p, ctx, &rt.heap, hkey, hval, h) catch |err| switch (err) {
                    error.Full => {
                        const rebuilt = try rebuild(hself.ptr().table.cast(StHash), &rt.heap);
                        if (rebuilt.raw() != hself.ptr().table.raw()) {
                            rt.heap.writeRef(hself.get(), &hself.ptr().table, rebuilt);
                        }
                        continue;
                    },
                    else => |e| return e,
                };
                return;
            }
        }

        /// A pure read plus the tombstoning — never allocates.
        fn deletePlain(self: *Self, key: K) ?V {
            return deleteCtx(self, {}, key);
        }

        fn deleteCtx(self: *Self, ctx: Ctx, key: K) ?V {
            var p = Probe.init(self);
            return tableDelete(&p, ctx, key, doHashCtx(ctx, key)) catch unreachable;
        }

        fn deleteRt(self: *Self, rt: *Runtime, key: K) Error!?V {
            const scope = rt.heap.scope();
            defer scope.release();
            const hself = scope.hold(Self, Value.fromHeapPtr(self));
            const hkey = scope.holdIf(K, key);
            const ctx = keyCtx(hself, rt);

            const h = try doHashRt(ctx, hkey.get());
            var p = Probe.init(hself);
            return tableDelete(&p, ctx, hkey, h);
        }

        /// Remove and return the oldest surviving entry, or `null` if the hash is
        /// empty — st.c's `st_shift`, which is what backs `Hash#shift`.
        pub fn shift(self: *Self) ?Pair {
            return tableShift(self.table.cast(StHash));
        }

        /// Drop every entry — st.c's `st_clear`, but by replacing the backing table
        /// instead of emptying it.
        ///
        /// st.c empties in place: reset the bounds, memset the bins, keep the array.
        /// That leaves a table that once held ten thousand keys sized for ten thousand
        /// keys forever, which is why Ruby follows `st_clear` with
        /// `compact_after_delete` to swap in its small-hash representation. We have no
        /// second representation, so the swap is the whole operation: a fresh minimal
        /// table right-sizes and drops every reference the old one held in one move.
        /// The old cell is garbage the moment the handle stops pointing at it.
        ///
        /// The cost is that clearing allocates, so it can collect and can fail.
        pub fn clear(self: *Self, mem: *Heap) !void {
            const scope = mem.scope();
            defer scope.release();
            const h = scope.hold(Self, Value.fromHeapPtr(self));

            const fresh = try StHash.init(mem, minimal_power2, meta);
            // Carried over, not restarted: this counter answers "has the table changed
            // under you", and it has.
            fresh.cast(StHash).rebuilds_num = h.ptr().table.cast(StHash).rebuilds_num + 1;
            mem.writeRef(h.get(), &h.ptr().table, fresh);
        }

        /// Number of live entries.
        pub fn size(self: *Self) usize {
            return self.table.cast(StHash).num_entries;
        }

        /// How many times the underlying table has been rebuilt (grown).
        pub fn rebuilds(self: *Self) usize {
            return self.table.cast(StHash).rebuilds_num;
        }

        /// `Hash.allocate`: an empty hash belonging to the class it was handed.
        fn hashAlloc(rt: *Runtime, class: Value) Error!Value {
            return Self.init(&rt.heap, 0, class);
        }

        /// `Hash#initialize`: `Hash.new` leaves the default `nil`, `Hash.new(obj)`
        /// stores `obj`. No `Hash.new { |h, k| ... }` — a `NativeFn` gets receiver and
        /// arguments, so it cannot see a block at all.
        fn hashInitialize(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
            if (args.len > 1) {
                return rt.raisef(
                    rt.eArgumentError,
                    "wrong number of arguments (given {d}, expected 0..1)",
                    .{args.len},
                );
            }
            if (args.len == 1) {
                if (recv.isFrozen()) return rt.raiseFrozen(recv);
                rt.heap.writeRef(recv, &recv.cast(Self).ifnone, args[0]);
            }
            return Value.qnil;
        }

        /// `Hash#default`: what a miss answers with.
        fn hashDefault(_: *Runtime, recv: Value) Error!Value {
            return recv.cast(Self).ifnone;
        }

        /// `Hash#size`.
        fn hashSize(_: *Runtime, recv: Value) Error!Value {
            return Value.fromInt(@intCast(recv.cast(Self).size()));
        }

        /// `Hash#include?`/`member?`/`key?`/`has_key?`: whether `key` has an entry.
        fn hashIncludes(rt: *Runtime, recv: Value, key: Value) Error!Value {
            return if (try recv.cast(Self).includes(rt, key)) Value.qtrue else Value.qfalse;
        }

        /// `Hash#delete`
        fn hashDelete(rt: *Runtime, recv: Value, key: Value) Error!Value {
            if (recv.isFrozen()) return rt.raiseFrozen(recv);
            const scope = rt.heap.scope();
            defer scope.release();
            const h = scope.hold(Self, recv);
            return (try h.ptr().delete(rt, key)) orelse Value.qnil;
        }

        /// `Hash#[]`: the value for `key`, or the default on a miss.
        fn hashAref(rt: *Runtime, recv: Value, key: Value) Error!Value {
            const scope = rt.heap.scope();
            defer scope.release();
            const h = scope.hold(Self, recv);

            // `get` dispatches `hash`/`eql?`, so `recv` may have moved by the time the
            // default is needed — read `ifnone` off the handle, not off `recv`.
            return (try h.ptr().get(rt, key)) orelse h.ptr().ifnone;
        }

        /// `Hash#[]=`, answering with the stored value the way Ruby's assignment does.
        fn hashAset(rt: *Runtime, recv: Value, key: Value, value: Value) Error!Value {
            if (recv.isFrozen()) return rt.raiseFrozen(recv);
            const scope = rt.heap.scope();
            defer scope.release();
            const h = scope.hold(Self, recv);
            const v = scope.holdRef(value);

            try h.ptr().put(rt, key, v.get());
            return v.get();
        }

        pub fn compareByIdentity(self: *Self, rt: *Runtime) Error!void {
            comptime std.debug.assert(dispatches);
            if (self.by_identity) return;
            self.by_identity = true; // a bool, so no barrier and no allocation
            // `rehash` allocates nothing here, so `self` cannot have moved.
            if (self.size() > 0) try self.rehash(keyCtxOf(self, rt));
        }

        /// Whether `compareByIdentity` has been called. Backs the `?` predicates.
        pub fn comparesByIdentity(self: *const Self) bool {
            comptime std.debug.assert(dispatches);
            return self.by_identity;
        }

        /// `Hash#compare_by_identity`
        fn hashCompareById(rt: *Runtime, recv: Value) Error!Value {
            if (recv.isFrozen()) return rt.raiseFrozen(recv);
            try recv.cast(Self).compareByIdentity(rt);
            return recv;
        }

        /// `Hash#compare_by_identity?`.
        fn hashComparesById(_: *Runtime, recv: Value) Error!Value {
            return if (recv.cast(Self).comparesByIdentity()) Value.qtrue else Value.qfalse;
        }

        /// What a walk raises when the table moved under it — CRuby's wording for the
        /// case that gets here most, an insert during `each`. A mid-walk `clear` lands
        /// here too: CRuby empties entry by entry while a walk is live, and this table
        /// swaps the cell instead, so it has to refuse rather than follow a dead one.
        fn raiseModified(rt: *Runtime) Error {
            return rt.raiseWith(rt.eRuntimeError, "can't add a new key into hash during iteration");
        }

        /// `Hash#each`: every live entry in insertion order, as `|key, value|`. Native,
        /// driving the table's own walk, rather than a Ruby loop over a snapshot the way
        /// `Set#each` goes — the refusal above is only reachable if the walk is the real
        /// one, and deleting or rebinding mid-block has to show through to the rest of it.
        fn hashEach(rt: *Runtime, recv: Value) Error!Value {
            comptime std.debug.assert(!is_set);
            const vm = rt.vm orelse return error.NotImplemented;

            const scope = rt.heap.scope();
            defer scope.release();
            const held = scope.hold(Self, recv);
            const blk = scope.holdRef(vm.block());
            if (blk.get().isNil()) {
                return rt.raiseWith(rt.eLocalJumpError, "no block given (yield)");
            }

            var it = held.ptr().iterator();
            while (true) {
                // The block body allocates, so re-anchor every round: a collection moves
                // the hash out from under the raw pointer the iterator caches. The walk's
                // own state — index, bound, rebuild count — are integers and survive.
                it.hash = held.ptr();
                const pair = (it.next() catch return raiseModified(rt)) orelse break;
                // Nothing between here and the callee's frame allocates, so the pair
                // needs no hold of its own.
                _ = try vm.callBlock(blk.get(), &.{ pair.key, pair.value });
            }
            return held.get();
        }

        /// `Hash#keys`, in insertion order. Sized to the whole hash up front, so the fill
        /// allocates nothing and the iterator's raw pointer survives the walk — the same
        /// shape as `setToA`, and the reason `next` cannot fail here.
        fn hashKeys(rt: *Runtime, recv: Value) Error!Value {
            comptime std.debug.assert(!is_set);
            const scope = rt.heap.scope();
            defer scope.release();
            const held = scope.hold(Self, recv);
            const arr = scope.hold(RArray, try RArray.init(&rt.heap, held.ptr().size(), rt.cArray));

            var it = held.ptr().iterator();
            while (it.next() catch unreachable) |pair| {
                arr.ptr().pushPresized(&rt.heap, pair.key);
            }
            return arr.get();
        }

        /// `Hash#clear`: empty, and answers with the receiver so calls chain.
        fn hashClear(rt: *Runtime, recv: Value) Error!Value {
            comptime std.debug.assert(!is_set);
            if (recv.isFrozen()) return rt.raiseFrozen(recv);
            const scope = rt.heap.scope();
            defer scope.release();
            const held = scope.hold(Self, recv);
            try held.ptr().clear(&rt.heap);
            return held.get();
        }

        /// `Hash#shift`: the oldest entry as `[key, value]`, removed; `nil` when empty.
        fn hashShift(rt: *Runtime, recv: Value) Error!Value {
            comptime std.debug.assert(!is_set);
            if (recv.isFrozen()) return rt.raiseFrozen(recv);
            const scope = rt.heap.scope();
            defer scope.release();
            const held = scope.hold(Self, recv);
            const pair = held.ptr().shift() orelse return Value.qnil;

            // Held across the allocation below: the entry is gone, so this pair may be
            // the only reference to either half.
            const k = scope.holdRef(pair.key);
            const v = scope.holdRef(pair.value);
            const arr = try RArray.init(&rt.heap, 2, rt.cArray);
            arr.cast(RArray).pushPresized(&rt.heap, k.get());
            arr.cast(RArray).pushPresized(&rt.heap, v.get());
            return arr;
        }

        inline fn keyCtxOf(self: *Self, rt: *Runtime) Ctx {
            return .{ .rt = rt, .by_identity = self.by_identity };
        }

        /// The Zig bootstrap hook, unrelated to `hashInitialize` despite the word —
        /// the same collision `object.zig` has.
        pub fn initialize(rt: *Runtime) !void {
            if (comptime is_set) return initializeSet(rt);

            // `RHash` only — the generic also backs classless tables like `SymbolIdHash`.
            comptime std.debug.assert(Self == RHash);
            try rt.defineAllocFunc(rt.cHash, hashAlloc);
            try rt.defineMethod(rt.cHash, "initialize", hashInitialize);
            try rt.defineMethod(rt.cHash, "default", hashDefault);
            try rt.defineMethod(rt.cHash, "size", hashSize);
            try rt.defineMethod(rt.cHash, "[]", hashAref);
            try rt.defineMethod(rt.cHash, "[]=", hashAset);
            try rt.defineMethod(rt.cHash, "delete", hashDelete);
            try rt.defineMethod(rt.cHash, "include?", hashIncludes);
            try rt.defineMethod(rt.cHash, "member?", hashIncludes);
            try rt.defineMethod(rt.cHash, "key?", hashIncludes);
            try rt.defineMethod(rt.cHash, "has_key?", hashIncludes);
            try rt.defineMethod(rt.cHash, "each", hashEach);
            try rt.defineMethod(rt.cHash, "keys", hashKeys);
            try rt.defineMethod(rt.cHash, "clear", hashClear);
            try rt.defineMethod(rt.cHash, "shift", hashShift);
            try rt.defineMethod(rt.cHash, "compare_by_identity", hashCompareById);
            try rt.defineMethod(rt.cHash, "compare_by_identity?", hashComparesById);
        }

        /// `initialize`'s `Set` half. `Set#each`, `#to_s` and `#inspect` need a block or
        /// a loop, so they are in `builtin/set.rb` instead.
        fn initializeSet(rt: *Runtime) !void {
            comptime std.debug.assert(Self == RSet);
            try rt.defineAllocFunc(rt.cSet, hashAlloc);
            try rt.defineMethod(rt.cSet, "initialize", setInitialize);
            try rt.defineMethod(rt.cSet, "add", setAdd);
            try rt.defineMethod(rt.cSet, "<<", setAdd);
            try rt.defineMethod(rt.cSet, "add?", setAddP);
            try rt.defineMethod(rt.cSet, "include?", hashIncludes);
            try rt.defineMethod(rt.cSet, "member?", hashIncludes);
            try rt.defineMethod(rt.cSet, "===", hashIncludes);
            try rt.defineMethod(rt.cSet, "delete", setDelete);
            try rt.defineMethod(rt.cSet, "delete?", setDeleteP);
            try rt.defineMethod(rt.cSet, "size", hashSize);
            try rt.defineMethod(rt.cSet, "length", hashSize);
            try rt.defineMethod(rt.cSet, "empty?", setEmpty);
            try rt.defineMethod(rt.cSet, "clear", setClear);
            try rt.defineMethod(rt.cSet, "to_a", setToA);
            try rt.defineMethod(rt.cSet, "compare_by_identity", hashCompareById);
            try rt.defineMethod(rt.cSet, "compare_by_identity?", hashComparesById);
        }

        /// `Set#initialize`: `Set.new` is empty, `Set.new(ary)` adds each element.
        /// Ruby takes any enumerable; walking one needs a block, which a `NativeFn`
        /// cannot see, so this takes an Array.
        fn setInitialize(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
            comptime std.debug.assert(is_set);
            if (args.len > 1) {
                return rt.raisef(
                    rt.eArgumentError,
                    "wrong number of arguments (given {d}, expected 0..1)",
                    .{args.len},
                );
            }
            if (args.len == 0 or args[0].isNil()) return Value.qnil;
            if (!args[0].isArray()) {
                return rt.raisef(
                    rt.eArgumentError,
                    "value must be enumerable ({s} given)",
                    .{rt.nameOfClassOf(args[0])},
                );
            }
            if (recv.isFrozen()) return rt.raiseFrozen(recv);

            const scope = rt.heap.scope();
            defer scope.release();
            const s = scope.hold(Self, recv);
            const src = scope.hold(RArray, args[0]);

            // Index-based, re-reading the length each round: `put` dispatches `hash`
            // and `eql?`, so both objects move and the source may even be resized.
            var i: usize = 0;
            while (i < src.ptr().len()) : (i += 1) {
                const elem = scope.holdRef(src.ptr().slice()[i]);
                try s.ptr().put(rt, elem.get(), {});
            }
            return Value.qnil;
        }

        /// `Set#add`/`Set#<<`, answering with the set so calls chain.
        fn setAdd(rt: *Runtime, recv: Value, item: Value) Error!Value {
            comptime std.debug.assert(is_set);
            if (recv.isFrozen()) return rt.raiseFrozen(recv);
            const scope = rt.heap.scope();
            defer scope.release();
            const s = scope.hold(Self, recv);
            try s.ptr().put(rt, item, {});
            return s.get();
        }

        /// `Set#add?`: the set, or `nil` when the element was already a member.
        fn setAddP(rt: *Runtime, recv: Value, item: Value) Error!Value {
            comptime std.debug.assert(is_set);
            if (recv.isFrozen()) return rt.raiseFrozen(recv);
            const scope = rt.heap.scope();
            defer scope.release();
            const s = scope.hold(Self, recv);
            const it = scope.holdRef(item);

            // Two dispatching calls, so `s` is re-derived for the second.
            if (try s.ptr().includes(rt, it.get())) return Value.qnil;
            try s.ptr().put(rt, it.get(), {});
            return s.get();
        }

        /// `Set#delete`, answering with the set whether or not anything went. Frozen is
        /// checked up front, on a miss too, the way `Hash#delete` does.
        fn setDelete(rt: *Runtime, recv: Value, item: Value) Error!Value {
            comptime std.debug.assert(is_set);
            if (recv.isFrozen()) return rt.raiseFrozen(recv);
            const scope = rt.heap.scope();
            defer scope.release();
            const s = scope.hold(Self, recv);
            _ = try s.ptr().delete(rt, item);
            return s.get();
        }

        /// `Set#delete?`: the set, or `nil` when the element was not a member.
        fn setDeleteP(rt: *Runtime, recv: Value, item: Value) Error!Value {
            comptime std.debug.assert(is_set);
            if (recv.isFrozen()) return rt.raiseFrozen(recv);
            const scope = rt.heap.scope();
            defer scope.release();
            const s = scope.hold(Self, recv);
            if ((try s.ptr().delete(rt, item)) == null) return Value.qnil;
            return s.get();
        }

        /// `Set#empty?`
        fn setEmpty(_: *Runtime, recv: Value) Error!Value {
            comptime std.debug.assert(is_set);
            return if (recv.cast(Self).size() == 0) Value.qtrue else Value.qfalse;
        }

        /// `Set#clear`
        fn setClear(rt: *Runtime, recv: Value) Error!Value {
            comptime std.debug.assert(is_set);
            if (recv.isFrozen()) return rt.raiseFrozen(recv);
            const scope = rt.heap.scope();
            defer scope.release();
            const s = scope.hold(Self, recv);
            try s.ptr().clear(&rt.heap);
            return s.get();
        }

        /// `Set#to_a`, in insertion order — which is also what `Set#each` yields, since
        /// `builtin/set.rb` walks this.
        fn setToA(rt: *Runtime, recv: Value) Error!Value {
            comptime std.debug.assert(is_set);
            const scope = rt.heap.scope();
            defer scope.release();
            const s = scope.hold(Self, recv);
            // Sized to the whole set, so the fill below pushes into spare capacity.
            // Nothing in the loop allocates — `ArrayBuffer.push` only stores, through a
            // barrier that cannot collect — which is what lets the iterator's raw
            // pointer survive the walk.
            const arr = scope.hold(RArray, try RArray.init(&rt.heap, s.ptr().size(), rt.cArray));

            var it = s.ptr().iterator();
            while (it.next() catch unreachable) |pair| {
                arr.ptr().pushPresized(&rt.heap, pair.key);
            }
            return arr.get();
        }

        // --- typed access over the monomorphic store ---

        /// The store's entry region, viewed as typed entries.
        fn entries(t: *StHash) [*]Entry {
            return @ptrCast(@alignCast(t.entriesBase()));
        }

        /// The table and the two arrays a probe walks, plus the rebuild counter that
        /// says whether they still describe the same table.
        const Probe = struct {
            owner: Owner,
            t: *StHash,
            bins: [*]u8,
            es: [*]Entry,
            rebuilds: usize,

            const Owner = if (dispatches) handle.Local(Self) else *Self;

            fn init(owner: Owner) Probe {
                const self = if (comptime dispatches) owner.ptr() else owner;
                const t = self.table.cast(StHash);
                return .{
                    .owner = owner,
                    .t = t,
                    .bins = t.binsPtr(),
                    .es = entries(t),
                    .rebuilds = t.rebuilds_num,
                };
            }

            /// Check if the table was rebuilt since the prob was made
            inline fn reload(p: *Probe) bool {
                const was = p.rebuilds;
                p.* = Probe.init(p.owner);
                return p.rebuilds != was;
            }
        };

        const Cmp = enum { eq, ne, rebuilt };

        /// Compare the searched-for `key` against the key at entry `ei`, re-deriving `p`
        /// afterwards. `key` is the left operand and so the receiver of a dispatched
        /// `eql?`
        ///
        /// Returns `.rebuilt` if the table got rebuilt while querying.
        fn compareAt(p: *Probe, ctx: Ctx, ei: usize, key: KeyArg, h: u64) Err!Cmp {
            const eq = try keyEqual(ctx, keyOf(key), p.es[ei].key);
            if (comptime dispatches) {
                // Short-circuit order matters: once the cell is replaced, `ei` need not
                // even be in range of the new entry array.
                if (p.reload() or p.es[ei].hash != h) return .rebuilt;
            }
            return if (eq) .eq else .ne;
        }

        /// Look up `key`; `null` if absent (st.c find_table_entry_ind + st_lookup).
        ///
        /// Only an empty bin ends the probe. A deleted one is stepped over, since the
        /// key may have been inserted past it before the delete. Entries reached
        /// through a bin are always live: `tableDelete` stamps bin and entry together.
        fn tableLookup(p: *Probe, ctx: Ctx, key: KeyArg, h: u64) Err!?V {
            restart: while (true) {
                var ind = p.t.hashBin(h);
                var perturb: usize = @intCast(h);
                while (true) {
                    const bin = getBin(p.bins, p.t.size_ind, ind);
                    if (bin == empty_bin) return null; // empty slot ⇒ key not present
                    if (bin != deleted_bin) {
                        const ei = bin - entry_base;
                        if (p.es[ei].hash == h) {
                            switch (try compareAt(p, ctx, ei, key, h)) {
                                .eq => return p.es[ei].record,
                                .ne => {},
                                .rebuilt => continue :restart,
                            }
                        }
                    }
                    ind = p.t.secondaryHash(ind, &perturb); // collision: keep probing
                }
            }
        }

        /// Insert or update `key` in place (st.c st_insert +
        /// find_table_bin_ptr_and_reserve). Returns `error.Full` when a new key needs
        /// an entry slot but the array is full — the caller rebuilds and retries.
        /// Allocates only inside a compare, and `p` is re-derived after each one.
        fn tablePut(p: *Probe, ctx: Ctx, mem: *Heap, key: KeyArg, value: ValArg, h: u64) PutErr!void {
            restart: while (true) {
                var ind = p.t.hashBin(h);
                var perturb: usize = @intCast(h);

                // First tombstoned bin walked over. If the key turns out to be absent
                // the new entry claims it rather than the empty bin that ended the
                // probe, which is what keeps a chain from growing by one per delete.
                // Claiming it any earlier would truncate the chain for keys already
                // living past it. Scoped to the attempt, since a restart is a new walk
                // of a table whose bins have all moved.
                var reuse: ?usize = null;

                while (true) {
                    const bin = getBin(p.bins, p.t.size_ind, ind);
                    if (bin == empty_bin) {
                        // New key, so it needs an entry slot. Nothing is mutated yet, so
                        // the caller's rebuild-and-retry starts clean.
                        if (p.t.entries_bound == p.t.allocatedEntries()) return error.Full;
                        const ei = p.t.entries_bound;
                        const e = &p.es[ei];
                        // A live entry carrying the stamp would read as a tombstone.
                        std.debug.assert(h != reserved_hash);
                        e.hash = h;
                        const table = Value.fromHeapPtr(p.t);
                        storeSlot(K, mem, table, &e.key, keyOf(key));
                        storeSlot(V, mem, table, &e.record, valOf(value));
                        p.t.entries_bound = ei + 1; // publish only after the fields are written
                        setBin(p.bins, p.t.size_ind, reuse orelse ind, ei + entry_base);
                        p.t.num_entries += 1;
                        return;
                    } else if (bin == deleted_bin) {
                        if (reuse == null) reuse = ind;
                    } else {
                        const ei = bin - entry_base;
                        if (p.es[ei].hash == h) {
                            switch (try compareAt(p, ctx, ei, key, h)) {
                                .eq => {
                                    // Rebind in place. Re-derived, so this is the live cell.
                                    const table = Value.fromHeapPtr(p.t);
                                    storeSlot(V, mem, table, &p.es[ei].record, valOf(value));
                                    return;
                                },
                                .ne => {},
                                .rebuilt => continue :restart,
                            }
                        }
                    }
                    ind = p.t.secondaryHash(ind, &perturb);
                }
            }
        }

        /// Remove `key`, returning the value it held, or `null` if it was absent —
        /// st.c's `st_general_delete`.
        ///
        /// Bin and entry are both tombstoned and neither is reclaimed: closing the gap
        /// would renumber entries that other bins point at. The next rebuild sweeps.
        fn tableDelete(p: *Probe, ctx: Ctx, key: KeyArg, h: u64) Err!?V {
            restart: while (true) {
                var ind = p.t.hashBin(h);
                var perturb: usize = @intCast(h);
                while (true) {
                    const bin = getBin(p.bins, p.t.size_ind, ind);
                    if (bin == empty_bin) return null;
                    if (bin != deleted_bin) {
                        const ei = bin - entry_base;
                        if (p.es[ei].hash == h) {
                            switch (try compareAt(p, ctx, ei, key, h)) {
                                .eq => {
                                    const e = &p.es[ei];
                                    const record = e.record;
                                    setBin(p.bins, p.t.size_ind, ind, deleted_bin);
                                    e.hash = reserved_hash;
                                    // st.c leaves these words behind; we blank them. The
                                    // scanner skips tombstones and both collectors
                                    // relocate, so anything left here is a reference
                                    // nobody updates.
                                    clearSlot(K, &e.key);
                                    clearSlot(V, &e.record);
                                    p.t.num_entries -= 1;
                                    p.t.updateRangeForDeleted(ei);
                                    return record;
                                },
                                .ne => {},
                                .rebuilt => continue :restart,
                            }
                        }
                    }
                    ind = p.t.secondaryHash(ind, &perturb);
                }
            }
        }

        /// Remove and return the oldest surviving entry — st.c's `st_shift`. `null`
        /// when nothing is left. Never allocates, so `t` cannot move here.
        ///
        /// "Oldest" is the entry array's own order, which is why that array exists:
        /// the bins are a hash index, the entries are the insertion sequence Ruby
        /// promises.
        ///
        /// The scan never actually iterates today. `updateRangeForDeleted` leaves
        /// `entries_start` on a live entry or at `entries_bound`, so the first slot
        /// looked at is always the answer. It is st.c's loop and costs nothing, so it
        /// stays as the thing that would absorb that invariant weakening.
        fn tableShift(t: *StHash) ?Pair {
            const es = entries(t);
            var i = t.entries_start;
            while (i < t.entries_bound) : (i += 1) {
                const e = &es[i];
                if (e.isDeleted()) continue;
                const pair: Pair = .{ .key = e.key, .value = e.record };

                // An entry has no back-pointer to its bin, so re-probe to find the bin
                // holding index `i`. st.c matches on hash and key here; matching on the
                // index is the same walk without the `keyEqual` call.
                const bins = t.binsPtr();
                var ind = t.hashBin(e.hash);
                var perturb: usize = @intCast(e.hash);
                while (true) {
                    const bin = getBin(bins, t.size_ind, ind);
                    // The bin is always on this path: it was placed by walking the
                    // same sequence, and nothing on the way to it can have turned
                    // empty since — a bin only goes empty at a rebuild, which clears
                    // the whole array. So an empty bin here means the table is torn.
                    std.debug.assert(bin != empty_bin);
                    if (bin != deleted_bin and bin - entry_base == i) break;
                    ind = t.secondaryHash(ind, &perturb);
                }

                setBin(bins, t.size_ind, ind, deleted_bin);
                e.hash = reserved_hash;
                clearSlot(K, &e.key);
                clearSlot(V, &e.record);
                t.num_entries -= 1;
                t.updateRangeForDeleted(i);
                return pair;
            }
            return null;
        }

        /// Make room in `t` — st.c's `rebuild_table`. Either compacts in place and
        /// returns the same table, or allocates a right-sized one. Both drop every
        /// tombstone; this is the only thing that reclaims a deleted entry slot.
        ///
        /// Compact in place when the live entries already belong in this size class
        /// (a quarter to a half of the array), or when there are too few for a smaller
        /// one to exist. Otherwise size for `2 * num_entries - 1`, which grows a full
        /// table and shrinks one that deletion has hollowed out.
        fn rebuild(t: *StHash, mem: *Heap) !Value {
            const live = t.num_entries;
            const allocated = t.allocatedEntries();

            if ((2 * live <= allocated and rebuild_threshold * live > allocated) or
                live < (1 << minimal_power2))
            {
                // Nothing allocates here, so `t` cannot move. Snapshot the live range
                // before resetting the bounds, since `rebuildWith` reads the range it
                // is also writing into.
                const start = t.entries_start;
                const bound = t.entries_bound;
                t.clearBins();
                t.entries_bound = 0;
                rebuildWith(t, t, start, bound);
                std.debug.assert(t.entries_bound == live);
                t.entries_start = 0;
                t.rebuilds_num += 1;
                return Value.fromHeapPtr(t);
            }

            const scope = mem.scope();
            defer scope.release();
            const held = scope.hold(StHash, Value.fromHeapPtr(t));

            const new_val = try StHash.init(mem, getPower2((2 * live) -| 1), meta);
            // Re-derived once after the allocation; nothing allocates from here on, so
            // raw pointers are stable for the rest of the function.
            const old = held.ptr();
            const new = new_val.cast(StHash);
            rebuildWith(new, old, old.entries_start, old.entries_bound);
            std.debug.assert(new.entries_bound == live);
            new.num_entries = live;
            new.rebuilds_num = old.rebuilds_num + 1;
            return new_val;
        }

        /// Copy `old`'s live entries in `[start, bound)` into `new`, closing the gaps —
        /// st.c's `rebuild_table_with`. `new` arrives with cleared bins and
        /// `entries_bound == 0`, and may be `old` (the in-place compaction). Aliasing
        /// is safe because the destination counts survivors in `[start, i)` and so
        /// never outruns `i`: entries only ever move down over ground already read.
        fn rebuildWith(new: *StHash, old: *StHash, start: usize, bound: usize) void {
            const src = entries(old);
            var i = start;
            while (i < bound) : (i += 1) {
                const e = &src[i];
                if (e.isDeleted()) continue;
                addDirect(new, e.hash, e.key, e.record);
            }
        }

        /// Append a known-unique entry to a table being rebuilt (st.c
        /// find_table_bin_ind_direct + set_bin). No equality checks, and no write
        /// barrier: a fresh table is the youngest cell, and in-place compaction never
        /// moves a reference out of the cell it was already in.
        fn addDirect(t: *StHash, h: u64, key: K, record: V) void {
            std.debug.assert(h != reserved_hash); // never carry a tombstone forward
            const ei = t.entries_bound;
            entries(t)[ei] = .{ .hash = h, .key = key, .record = record };
            t.entries_bound = ei + 1;
            setBin(t.binsPtr(), t.size_ind, t.freeBin(h), ei + entry_base);
        }

        /// `KeyOps.eql`, called with the context only when the policy takes one.
        fn keyEqual(ctx: Ctx, a: K, b: K) Err!bool {
            if (comptime has_ctx) return KeyOps.eql(ctx, a, b);
            return KeyOps.eql(a, b);
        }

        fn rehash(self: *Self, ctx: Ctx) Err!void {
            const t = self.table.cast(StHash);
            const es = entries(t);
            const start = t.entries_start;
            const bound = t.entries_bound;

            // Reset the index and refill it; entries slide down over any tombstones,
            // exactly as the in-place branch of `rebuild` does.
            t.clearBins();
            t.entries_bound = 0;
            var i = start;
            while (i < bound) : (i += 1) {
                const e = &es[i];
                if (e.isDeleted()) continue;
                const h = if (comptime dispatches) try doHashRt(ctx, e.key) else doHashCtx(ctx, e.key);
                addDirect(t, h, e.key, e.record);
            }
            t.entries_start = 0;
            t.rebuilds_num += 1;
        }
    };
}

/// The Ruby hash object — `Value` keys and values. Init passes the real `Hash` class.
/// Keys compare the way Ruby's `hash`/`eql?` say they do, so every operation taking a
/// key needs a `*Runtime` and can raise.
pub const RHash = Hash(Value, Value, ObjectKeyOps);

/// `Value` keys compared by identity — the st.c port on its own, with no Ruby in the
/// loop. What the table tests exercise, and what `compare_by_identity` will want.
pub const IdentityHash = Hash(Value, Value, DefaultKeyOps(Value));

/// A VM-internal table keyed by interned symbol (constants, methods, ivars, globals).
/// Classless — pass `Value.absent` as the class.
pub const SymbolIdHash = Hash(SymbolId, Value, SymbolKeyOps);

pub const RSet = Hash(Value, void, ObjectKeyOps);

pub fn primCollidingKeys(rt: *Runtime, args: []const Value) Error!Value {
    const scope = rt.heap.scope();
    defer scope.release();
    const h = scope.hold(RHash, try expectHash(rt, args[0]));

    var first_in_bin: std.AutoHashMapUnmanaged(usize, Value) = .empty;
    defer first_in_bin.deinit(rt.mem);

    const bins: i64 = @intCast(@as(usize, 1) << @intCast(h.ptr().table.cast(StHash).bin_power));
    var i: i64 = 0;
    const pair = while (i <= bins) : (i += 1) {
        const key = Value.fromInt(i);
        // Re-read the table every round: hashing dispatches unless the hash compares
        // by identity, and dispatching allocates.
        const bin = h.ptr().table.cast(StHash).hashBin(try RHash.doHash(h.ptr().keyCtxOf(rt), key));
        const gop = try first_in_bin.getOrPut(rt.mem, bin);
        if (gop.found_existing) break [2]Value{ gop.value_ptr.*, key };
        gop.value_ptr.* = key;
    } else unreachable; // more candidates than bins

    // Both are Fixnums, so there is nothing for the allocation below to move.
    const arr = try RArray.init(&rt.heap, 2, rt.cArray);
    arr.cast(RArray).pushPresized(&rt.heap, pair[0]);
    arr.cast(RArray).pushPresized(&rt.heap, pair[1]);
    return arr;
}

pub fn primHomeBin(rt: *Runtime, args: []const Value) Error!Value {
    const scope = rt.heap.scope();
    defer scope.release();
    const h = scope.hold(RHash, try expectHash(rt, args[0]));
    const k = scope.holdRef(args[1]);
    const bits = try RHash.doHash(h.ptr().keyCtxOf(rt), k.get());
    return Value.fromInt(@intCast(h.ptr().table.cast(StHash).hashBin(bits)));
}

fn expectHash(rt: *Runtime, v: Value) Error!Value {
    if (!v.isHash()) return rt.raisef(rt.eTypeError, "expected a Hash, got {s}", .{rt.nameOfClassOf(v)});
    return v;
}

test "a frozen hash raises FrozenError from every mutator" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    try runtime.expectRaised(vm.rt, &vm.rt.eFrozenError, "can't modify frozen Hash", vm.evalString(mem,
        \\ h = { 1 => 2 }
        \\ h.freeze
        \\ h[3] = 4
    ));

    // `compare_by_identity` counts as a mutation: it rehashes the table, so a frozen
    // hash refuses it the same way CRuby does.
    try runtime.expectRaised(vm.rt, &vm.rt.eFrozenError, "can't modify frozen Hash", vm.evalString(mem,
        \\ h = { 1 => 2 }
        \\ h.freeze
        \\ h.compare_by_identity
    ));

    // Reading is not mutating.
    const ret = try vm.evalString(mem,
        \\ h = { 1 => 2 }
        \\ h.freeze
        \\ [h[1], h.size]
    );
    const ary = ret.cast(RArray);
    try testing.expectEqual(Value.fromInt(2), try ary.get(0));
    try testing.expectEqual(Value.fromInt(1), try ary.get(1));
}

// `Set` is `RSet` — the same table with no value half — so this is where the
// value-less instantiation gets exercised.
test "Set: compare_by_identity rehashes the members already in the set" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const ret = try vm.evalString(mem,
        \\ s = Set.new
        \\ a = "x"
        \\ b = a.dup
        \\ s << a
        \\ r = [s.include?(a), s.include?(b), s.size]
        \\ s.compare_by_identity
        \\ r << s.include?(a)
        \\ r << s.include?(b)
        \\ r << s.size
        \\ s << b
        \\ r << s.size
        \\ r
    );
    const ary = ret.cast(RArray);

    // Content-equal twins are one member...
    try testing.expectEqual(Value.qtrue, try ary.get(0));
    try testing.expectEqual(Value.qtrue, try ary.get(1));
    try testing.expectEqual(Value.fromInt(1), try ary.get(2));

    // ...and after the switch the member already in the set is still found, while its
    // twin is not. A rehash that dropped what it held would fail the first of these.
    try testing.expectEqual(Value.qtrue, try ary.get(3));
    try testing.expectEqual(Value.qfalse, try ary.get(4));
    try testing.expectEqual(Value.fromInt(1), try ary.get(5));
    try testing.expectEqual(Value.fromInt(2), try ary.get(6));
}

/// Write `value` into `slot`, going through the write barrier only when `T` is a heap
/// `Value` (the barrier records old→young edges; a plain `SymbolId`/int needs none).
inline fn storeSlot(comptime T: type, mem: *Heap, owner: Value, slot: *T, value: T) void {
    if (comptime T == Value) {
        mem.writeRef(owner, slot, value);
    } else {
        slot.* = value;
    }
}

/// Blank a dead entry slot. Only references need it — a leftover `SymbolId` is inert,
/// a leftover `Value` is a pointer the collector will not update. No barrier: dropping
/// a reference adds no old→young edge.
inline fn clearSlot(comptime T: type, slot: *T) void {
    if (comptime T == Value) slot.* = Value.absent;
}

/// st.c's `st_table` + its `[entries | bins]` block, in one classless, reallocated-on-
/// grow cell. Monomorphic and self-describing (carries its geometry, live bounds, and
/// the entry metadata `Hash(K, V)` stamps) so the collector can size/scan any typing
/// through one path. Beyond the stamped offsets it assumes one thing about entry
/// layout: the `hash` word leads, so a tombstone can be spotted without knowing the
/// typing. `Hash(K, V).Entry` asserts that at comptime. Layout:
///
///     [ StHash header ][ 2^entry_power × entry ][ features[entry_power].bins_words words of bins ]
const StHash = struct {
    header: ObjectHeader,
    entry_power: u8,
    bin_power: u8,
    size_ind: u8,
    // Entry metadata stamped by `Hash(K, V).init`, so the collector needs no typing:
    entry_size: u16, // stride of one entry
    key_off: u16, // byte offset of the key within an entry
    record_off: u16, // byte offset of the record within an entry
    key_ref: bool, // the key slot is a heap Value → trace it
    record_ref: bool, // the record slot is a heap Value → trace it
    num_entries: usize = 0,
    rebuilds_num: usize = 0,
    entries_start: usize = 0,
    entries_bound: usize = 0,

    const Meta = struct {
        entry_size: u16,
        key_off: u16,
        record_off: u16,
        key_ref: bool,
        record_ref: bool,
    };

    /// Allocate a zeroed table for `2^power` entries with the given entry metadata.
    /// Bins are set to `empty_bin` (0); entries need no init because only the
    /// `[start, bound)` range is ever read/scanned.
    fn init(mem: *Heap, power: usize, meta: Meta) !Value {
        const f = features[power];
        const cell = try mem.allocCell(cellSizeFor(power, meta.entry_size));
        const t: *StHash = @ptrCast(cell.ptr);
        t.* = .{
            .header = .{ .bits = .{ .layout = .st_hash } },
            .entry_power = @intCast(power),
            .bin_power = f.bin_power,
            .size_ind = f.size_ind,
            .entry_size = meta.entry_size,
            .key_off = meta.key_off,
            .record_off = meta.record_off,
            .key_ref = meta.key_ref,
            .record_ref = meta.record_ref,
        };
        t.clearBins();
        return Value.fromHeapPtr(t);
    }

    /// Set every bin to `empty_bin` (st.c `initialize_bins`) — how a fresh cell is made
    /// usable, and how a rebuild drops all its deleted bins at once.
    fn clearBins(t: *StHash) void {
        const words = features[t.entry_power].bins_words;
        @memset(t.binsPtr()[0 .. words * @sizeOf(usize)], 0);
    }

    /// The `hash` word of entry `i`, read without knowing `K` or `V` — see the type's
    /// note on offset 0.
    fn entryHash(t: *StHash, i: usize) u64 {
        const p: *const u64 = @ptrCast(@alignCast(t.entriesBase() + i * t.entry_size));
        return p.*;
    }

    fn entryDeleted(t: *StHash, i: usize) bool {
        return t.entryHash(i) == reserved_hash;
    }

    /// Where an entry known not to be in the table belongs — st.c's
    /// `find_table_bin_ind_direct`. A deleted bin serves as well as an empty one.
    ///
    /// Terminates because bins are twice the entries and each insert consumes one bin
    /// for one entry, so at most half the bins can be non-empty.
    fn freeBin(t: *StHash, h: u64) usize {
        const bins = t.binsPtr();
        var ind = t.hashBin(h);
        var perturb: usize = @intCast(h);
        while (getBin(bins, t.size_ind, ind) > deleted_bin) {
            ind = t.secondaryHash(ind, &perturb);
        }
        return ind;
    }

    /// Advance `entries_start` past the tombstones deleting entry `n` exposed, so scans
    /// and rebuilds skip a dead prefix — st.c's `update_range_for_deleted`.
    ///
    /// `entries_bound` deliberately never rewinds, even when the last entry goes: it is
    /// the bump pointer, so rewinding would reissue an index live bins still hold. It
    /// is also the rebuild trigger, so holding it still is what guarantees a
    /// tombstone-filled table eventually gets swept.
    ///
    /// st.c also caps `entries_start`, because its field is narrower than an entry
    /// index. Ours is a `usize`, so there is nothing to cap.
    fn updateRangeForDeleted(t: *StHash, n: usize) void {
        if (t.entries_start != n) return;
        var start = n + 1;
        while (start < t.entries_bound and t.entryDeleted(start)) start += 1;
        t.entries_start = start;
    }

    // --- geometry (st.c get_allocated_entries / bins_mask) ---
    fn allocatedEntries(t: *StHash) usize {
        return @as(usize, 1) << @intCast(t.entry_power);
    }
    fn binsMask(t: *StHash) usize {
        return (@as(usize, 1) << @intCast(t.bin_power)) - 1;
    }

    // Entries sit right after the (fixed-size) header; bins right after the entries.
    fn entriesBase(t: *StHash) [*]u8 {
        const base: [*]u8 = @ptrCast(t);
        return base + @sizeOf(StHash);
    }
    fn binsPtr(t: *StHash) [*]u8 {
        return t.entriesBase() + t.allocatedEntries() * t.entry_size;
    }

    // --- probing (st.c hash_bin / secondary_hash) ---
    fn hashBin(t: *StHash, h: u64) usize {
        return @as(usize, @intCast(h)) & t.binsMask();
    }
    fn secondaryHash(t: *StHash, ind: usize, perturb: *usize) usize {
        perturb.* >>= 11;
        return t.hashBin((ind << 2) +% ind +% perturb.* +% 1); // ind*5 + perturb + 1, wrapping
    }
};

fn cellSizeFor(power: usize, entry_size: usize) usize {
    const f = features[power];
    const bytes = @sizeOf(StHash) + (@as(usize, 1) << @intCast(power)) * entry_size + f.bins_words * @sizeOf(usize);
    return std.mem.alignForward(usize, bytes, @alignOf(StHash));
}

// --- packed bin access: element width chosen by size_ind (st.c get_bin/set_bin) ---
fn getBin(bins: [*]u8, size_ind: u8, n: usize) usize {
    return switch (size_ind) {
        0 => bins[n],
        1 => @as([*]u16, @ptrCast(@alignCast(bins)))[n],
        2 => @as([*]u32, @ptrCast(@alignCast(bins)))[n],
        else => @as([*]usize, @ptrCast(@alignCast(bins)))[n],
    };
}
fn setBin(bins: [*]u8, size_ind: u8, n: usize, v: usize) void {
    switch (size_ind) {
        0 => bins[n] = @intCast(v),
        1 => @as([*]u16, @ptrCast(@alignCast(bins)))[n] = @intCast(v),
        2 => @as([*]u32, @ptrCast(@alignCast(bins)))[n] = @intCast(v),
        else => @as([*]usize, @ptrCast(@alignCast(bins)))[n] = v,
    }
}

/// Size of an `StHash` cell — the `.st_hash` arm of `object.sizeOf`. Data-driven off
/// the stamped `entry_size`, so it serves every `Hash(K, V)`.
pub fn stHashCellSize(v: Value) usize {
    const t = v.cast(StHash);
    return cellSizeFor(t.entry_power, t.entry_size);
}

/// Visit the references an `StHash` holds — the `.st_hash` arm of
/// `object.forEachReference`. Walks the live entry range and, per the stamped
/// metadata, traces whichever of key/record are heap `Value`s; the packed integer
/// bins hold no references and are skipped.
pub fn stHashForEachRef(v: Value, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
    const t = v.cast(StHash);
    if (!t.key_ref and !t.record_ref) return; // e.g. an int→int table traces nothing
    const base = t.entriesBase();
    var i = t.entries_start;
    while (i < t.entries_bound) : (i += 1) {
        // Tombstones sit inside the live range until the next rebuild. `tableDelete`
        // already blanked their slots, so this skip changes nothing today; it is here
        // so the scan stays correct on its own terms if that ever stops being true.
        if (t.entryDeleted(i)) continue;
        const e = base + i * t.entry_size;
        if (t.key_ref) {
            const slot: *Value = @ptrCast(@alignCast(e + t.key_off));
            if (slot.isHeapObject()) visit(ctx, slot);
        }
        if (t.record_ref) {
            const slot: *Value = @ptrCast(@alignCast(e + t.record_off));
            if (slot.isHeapObject()) visit(ctx, slot);
        }
    }
}

/// Smallest n >= minimal_power2 such that 2^n > hint (st.c get_power2).
fn getPower2(hint: usize) usize {
    const n: usize = @bitSizeOf(usize) - @clz(hint);
    std.debug.assert(n <= max_power2);
    return @max(n, minimal_power2);
}

const testing = std.testing;
const RClass = @import("class.zig").RClass;
const vm_interp = @import("backends/vm/interpreter.zig");
const VM = vm_interp.VM;

/// How the bins of `t` are divided up. A reused bin and a fresh one look the same to
/// a caller, so bin reuse can only be checked by looking.
const BinCensus = struct { live: usize, deleted: usize };

/// What bin `n` holds: `empty_bin`, `deleted_bin`, or `entry_base + entry index`.
fn binAt(t: *StHash, n: usize) usize {
    return getBin(t.binsPtr(), t.size_ind, n);
}

fn censusBins(t: *StHash) BinCensus {
    const bins = t.binsPtr();
    var c: BinCensus = .{ .live = 0, .deleted = 0 };
    var i: usize = 0;
    while (i < (@as(usize, 1) << @intCast(t.bin_power))) : (i += 1) {
        switch (getBin(bins, t.size_ind, i)) {
            empty_bin => {},
            deleted_bin => c.deleted += 1,
            else => c.live += 1,
        }
    }
    return c;
}

test "hash: the default value is a slot the collector follows" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const cls = try RClass.init(&heap, Value.qnil, Value.absent, Value.absent);
    const v = try IdentityHash.init(&heap, 0, cls);
    const h = v.cast(IdentityHash);

    const Counter = struct {
        fn f(c: *usize, slot: *Value) void {
            std.debug.assert(slot.isHeapObject());
            c.* += 1;
        }
    };

    // Class and table to start with; `nil` is not a heap object, so the default is
    // not yet a reference.
    var refs: usize = 0;
    object.forEachReference(v, &refs, Counter.f);
    try testing.expectEqual(2, refs);

    // Give it a heap default and it becomes a third. Without this the collector
    // reclaims the only thing keeping a `Hash.new(SomeObject.new)` default alive.
    heap.writeRef(v, &h.ifnone, try RString.init(&heap, "fallback", Value.absent));
    refs = 0;
    object.forEachReference(v, &refs, Counter.f);
    try testing.expectEqual(3, refs);
}

test "hash put/get: insert, update, miss, and rebuild" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const ret = try vm.evalString(mem,
        \\ h = {}
        \\ h[1] = 100
        \\ h[2] = 200
        \\ r = [h[1], h[2]]
        \\ # Rebind an existing key: value changes, count does not.
        \\ h[1] = 111
        \\ r << h[1] << h.size
        \\ # A missing key reads as the default, which is nil here.
        \\ r << h[999]
        \\ # Insert well past the initial capacity (2^2 = 4) to force several
        \\ # rebuilds, then confirm every key still resolves.
        \\ i = 0
        \\ while i < 50
        \\   h[i] = i * 10
        \\   i = i + 1
        \\ end
        \\ ok = true
        \\ i = 0
        \\ while i < 50
        \\   ok = false unless h[i] == i * 10
        \\   i = i + 1
        \\ end
        \\ r << ok << h.size
        \\ [r, h]
    );
    const ary = ret.cast(RArray);
    const r = (try ary.get(0)).cast(RArray);

    try testing.expectEqual(Value.fromInt(100), try r.get(0));
    try testing.expectEqual(Value.fromInt(200), try r.get(1));
    try testing.expectEqual(Value.fromInt(111), try r.get(2));
    try testing.expectEqual(Value.fromInt(2), try r.get(3));
    try testing.expectEqual(Value.qnil, try r.get(4));
    try testing.expectEqual(Value.qtrue, try r.get(5));
    try testing.expectEqual(Value.fromInt(50), try r.get(6));

    // The rebuild count is the one part of this with no Ruby spelling: 50 keys out of
    // an initial four entries has to have grown the table more than once.
    try testing.expect((try ary.get(1)).cast(RHash).rebuilds() > 0);
}

test "hash delete: removes the key, reports the old value, and misses after" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const ret = try vm.evalString(mem,
        \\ h = { 1 => 100, 2 => 200 }
        \\ r = [h.delete(1), h[1], h.size]
        \\ # The other key is untouched.
        \\ r << h[2]
        \\ # Deleting what is not there is a miss, not a decrement.
        \\ r << h.delete(1) << h.delete(999) << h.size
        \\ # Reinsert: the key comes back with no trace of having been deleted.
        \\ h[1] = 111
        \\ r << h[1] << h.size
    );
    const ary = ret.cast(RArray);

    const want = [_]Value{
        Value.fromInt(100), Value.qnil,          Value.fromInt(1),
        Value.fromInt(200), Value.qnil,          Value.qnil,
        Value.fromInt(1),   Value.fromInt(111),  Value.fromInt(2),
    };
    for (want, 0..) |w, i| try testing.expectEqual(w, try ary.get(@intCast(i)));
}

test "hash delete: a tombstone does not cut a probe chain short" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Both keys probe to the same bin, so the second sits one step past the first.
    // Deleting the first has to leave a "keep going" marker; a bin that read as empty
    // would make the second unreachable.
    const out = (try vm.evalString(mem,
        \\ h = {}
        \\ keys = RubyVM::TestSupport.colliding_keys(h)
        \\ a = keys[0]
        \\ b = keys[1]
        \\ bins = [RubyVM::TestSupport.home_bin(h, a), RubyVM::TestSupport.home_bin(h, b)]
        \\ h[a] = 10
        \\ h[b] = 20
        \\ gone = h.delete(a)
        \\ # Deletion still works from the middle of a chain it has already holed.
        \\ [bins[0], bins[1], gone, h[b], h[a], h.delete(b), h.size]
    )).cast(RArray);

    // The premise, checked rather than assumed: with no collision there is no chain
    // here, and nothing below ever probes over the tombstone.
    try testing.expectEqual(try out.get(0), try out.get(1));

    try testing.expectEqual(Value.fromInt(10), try out.get(2));
    try testing.expectEqual(Value.fromInt(20), try out.get(3));
    try testing.expectEqual(Value.qnil, try out.get(4));
    try testing.expectEqual(Value.fromInt(20), try out.get(5));
    try testing.expectEqual(Value.fromInt(0), try out.get(6));
}

test "hash delete: an insert reclaims the tombstoned bin instead of a fresh one" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);
    const rt = vm.rt;

    // Built in Ruby, then driven from here: the census between steps is the whole
    // point of the test and has no Ruby spelling.
    const scope = rt.heap.scope();
    defer scope.release();
    const out = scope.hold(RArray, try vm.evalString(mem,
        \\ h = {}
        \\ keys = RubyVM::TestSupport.colliding_keys(h)
        \\ h[keys[0]] = 10
        \\ h[keys[1]] = 20
        \\ [h, keys[0], keys[1], RubyVM::TestSupport.home_bin(h, keys[0]), RubyVM::TestSupport.home_bin(h, keys[1])]
    ));
    const h = scope.hold(RHash, try out.ptr().get(0));
    // Fixnums, so there is nothing here for a later allocation to move.
    const keys = [2]Value{ try out.ptr().get(1), try out.ptr().get(2) };
    // The premise: with no collision there is no chain, and the reinsert below has a
    // free bin waiting for it whether or not tombstones are reused.
    try testing.expectEqual(try out.ptr().get(3), try out.ptr().get(4));

    try testing.expectEqual(BinCensus{ .live = 2, .deleted = 0 }, censusBins(h.ptr().table.cast(StHash)));

    // Delete the head of the chain, leaving a tombstone every later probe walks over.
    _ = try rt.dispatch(try rt.intern("delete"), h.get(), &.{keys[0]});
    try testing.expectEqual(BinCensus{ .live = 1, .deleted = 1 }, censusBins(h.ptr().table.cast(StHash)));

    // Reinserting probes to the end of the chain, then comes back for the tombstone.
    // Without reuse this reads `{ .live = 2, .deleted = 1 }` — the chain permanently
    // one longer, and every future probe of it paying for the delete.
    _ = try rt.dispatch(try rt.intern("[]="), h.get(), &.{ keys[0], Value.fromInt(11) });
    try testing.expectEqual(BinCensus{ .live = 2, .deleted = 0 }, censusBins(h.ptr().table.cast(StHash)));

    const aref = try rt.intern("[]");
    try testing.expectEqual(Value.fromInt(11), try rt.dispatch(aref, h.get(), &.{keys[0]}));
    try testing.expectEqual(Value.fromInt(20), try rt.dispatch(aref, h.get(), &.{keys[1]}));
}

test "hash delete: entries_start walks off the dead prefix, entries_bound holds still" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Entries land in insertion order, so keys 0..7 occupy entry slots 0..7. Each
    // checkpoint re-runs the fill: `evalString` starts a fresh top level, so the only
    // way to hold a hash still between two states is to build it twice.
    const fill =
        \\ h = {}
        \\ i = 0
        \\ while i < 8
        \\   h[i] = i
        \\   i = i + 1
        \\ end
        \\
    ;

    {
        const t = (try vm.evalString(mem, fill ++ "h")).cast(RHash).table.cast(StHash);
        try testing.expectEqual(0, t.entries_start);
        try testing.expectEqual(8, t.entries_bound);
    }
    {
        // A hole in the middle moves nothing: the prefix is still live.
        const t = (try vm.evalString(mem, fill ++ "h.delete(3); h")).cast(RHash).table.cast(StHash);
        try testing.expectEqual(0, t.entries_start);
        try testing.expectEqual(8, t.entries_bound);
    }
    {
        // Deleting slot 0 skips the whole dead run behind it — 1, 2, and the earlier
        // hole at 3 — and stops on the first live slot. Losing the last entry after
        // that does not rewind the bump pointer.
        const h = (try vm.evalString(mem, fill ++
            \\ h.delete(3)
            \\ h.delete(1)
            \\ h.delete(2)
            \\ h.delete(0)
            \\ h.delete(7)
            \\ h
        )).cast(RHash);
        const t = h.table.cast(StHash);
        try testing.expectEqual(4, t.entries_start);
        try testing.expectEqual(8, t.entries_bound);
        try testing.expectEqual(3, h.size());
    }
}

test "hash delete: rebuild compacts in place when the table is the right size" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);
    const rt = vm.rt;

    // Doubling from 4 lands exactly on `allocated == bound == 128` after 128 keys.
    // Then delete 5 of every 8. Entries land in insertion order, so this leaves 48
    // live ones with tombstones interleaved between them rather than bunched at the
    // front — `entries_start` can only skip the first five, so the rebuild has to walk
    // over the rest. 48 is between a quarter and a half of 128, so it stays in place.
    const hv = try vm.evalString(mem,
        \\ h = {}
        \\ i = 0
        \\ while i < 128
        \\   h[i] = i * 10
        \\   i = i + 1
        \\ end
        \\ i = 0
        \\ while i < 128
        \\   j = 0
        \\   while j < 5
        \\     h.delete(i + j)
        \\     j = j + 1
        \\   end
        \\   i = i + 8
        \\ end
        \\ h
    );

    const scope = rt.heap.scope();
    defer scope.release();
    const held = scope.hold(RHash, hv);
    try testing.expectEqual(48, held.ptr().size());
    try testing.expectEqual(128, held.ptr().table.cast(StHash).allocatedEntries());
    try testing.expectEqual(5, held.ptr().table.cast(StHash).entries_start);

    // The table cell as it stands. Held, so a collection during the insert below
    // cannot leave the identity check comparing against an address that moved.
    const before = scope.holdRef(held.ptr().table);
    const rebuilds = held.ptr().rebuilds();

    // The insert that forces the rebuild, driven from here rather than from the Ruby
    // above so the before/after snapshot straddles exactly one `[]=`.
    const id_aset = try rt.intern("[]=");
    _ = try rt.dispatch(id_aset, held.get(), &.{ Value.fromInt(1000), Value.fromInt(1000) });

    // Same cell: nothing allocated, the entries slid down over the tombstones.
    try testing.expectEqual(before.get(), held.ptr().table);
    const t = held.ptr().table.cast(StHash);
    try testing.expectEqual(rebuilds + 1, held.ptr().rebuilds());
    try testing.expectEqual(128, t.allocatedEntries());
    try testing.expectEqual(49, t.entries_bound); // 48 survivors, then the new key
    try testing.expectEqual(0, t.entries_start);
    try testing.expectEqual(BinCensus{ .live = 49, .deleted = 0 }, censusBins(t));

    // Every survivor still resolves through the rebuilt bins.
    var i: i64 = 0;
    while (i < 128) : (i += 1) {
        const got = try held.ptr().get(rt, Value.fromInt(i));
        if (@mod(i, 8) < 5) {
            try testing.expect(got == null);
        } else {
            try testing.expectEqual(Value.fromInt(i * 10), got.?);
        }
    }
    try testing.expectEqual(Value.fromInt(1000), (try held.ptr().get(rt, Value.fromInt(1000))).?);
}

test "hash delete: rebuild shrinks a table that deletion hollowed out" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Down to 10 live in a 128-entry array: too sparse to keep, so the rebuild sizes a
    // new table to the survivors rather than compacting in place.
    const hollow =
        \\ h = {}
        \\ i = 0
        \\ while i < 128
        \\   h[i] = i * 10
        \\   i = i + 1
        \\ end
        \\ i = 0
        \\ while i < 118
        \\   h.delete(i)
        \\   i = i + 1
        \\ end
        \\
    ;

    {
        const h = (try vm.evalString(mem, hollow ++ "h")).cast(RHash);
        try testing.expectEqual(10, h.size());
        // Still 128 entries: deleting never resizes, it only leaves tombstones.
        try testing.expectEqual(128, h.table.cast(StHash).allocatedEntries());
    }
    {
        const ary = (try vm.evalString(mem, hollow ++
            \\ h[1000] = 1000
            \\ ok = true
            \\ i = 118
            \\ while i < 128
            \\   ok = false unless h[i] == i * 10
            \\   i = i + 1
            \\ end
            \\ ok = false unless h[1000] == 1000
            \\ [h, ok]
        )).cast(RArray);
        try testing.expectEqual(Value.qtrue, try ary.get(1));

        const h = (try ary.get(0)).cast(RHash);
        // 2 * 10 - 1 = 19 -> the next power of two up is 32.
        const t = h.table.cast(StHash);
        try testing.expectEqual(32, t.allocatedEntries());
        try testing.expectEqual(11, t.entries_bound);
        try testing.expectEqual(11, h.size());
    }
}

test "hash delete: churn does not leak entries or lose keys" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // A sliding window of 32 live keys over 2000 inserts. Each insert past the first
    // 32 is paired with a delete, so the table only stays bounded if rebuilds really
    // reclaim the tombstoned entry slots.
    const ret = try vm.evalString(mem,
        \\ h = {}
        \\ i = 0
        \\ while i < 2000
        \\   h[i] = i * 3
        \\   h.delete(i - 32) if i > 31
        \\   i = i + 1
        \\ end
        \\ # The window that should be live, and one key that should not be.
        \\ ok = true
        \\ i = 1968
        \\ while i < 2000
        \\   ok = false unless h[i] == i * 3
        \\   i = i + 1
        \\ end
        \\ ok = false unless h[1967] == nil
        \\ [h, ok]
    );
    const ary = ret.cast(RArray);
    try testing.expectEqual(Value.qtrue, try ary.get(1));

    const h = (try ary.get(0)).cast(RHash);
    try testing.expectEqual(32, h.size());
    const t = h.table.cast(StHash);
    try testing.expect(t.allocatedEntries() <= 128);
    try testing.expect(t.entries_bound <= t.allocatedEntries());
    try testing.expect(t.entries_start <= t.entries_bound);
}

test "hash delete: a hash emptied entirely still works" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const ret = try vm.evalString(mem,
        \\ h = {}
        \\ i = 0
        \\ while i < 40
        \\   h[i] = i
        \\   i = i + 1
        \\ end
        \\ # Every delete answers with what was stored, so the sum pins all 40 down.
        \\ drained = 0
        \\ i = 0
        \\ while i < 40
        \\   drained = drained + h.delete(i)
        \\   i = i + 1
        \\ end
        \\ r = [drained, h.size]
        \\ # Lookups on an all-tombstone table terminate: bins are twice the entries,
        \\ # so an empty bin always survives to end the probe.
        \\ misses = true
        \\ i = 0
        \\ while i < 40
        \\   misses = false unless h[i] == nil
        \\   i = i + 1
        \\ end
        \\ r << misses
        \\ # And it refills.
        \\ i = 0
        \\ while i < 40
        \\   h[i] = i * 7
        \\   i = i + 1
        \\ end
        \\ refilled = true
        \\ i = 0
        \\ while i < 40
        \\   refilled = false unless h[i] == i * 7
        \\   i = i + 1
        \\ end
        \\ r << refilled << h.size
    );
    const ary = ret.cast(RArray);

    try testing.expectEqual(Value.fromInt(780), try ary.get(0)); // 0 + 1 + ... + 39
    try testing.expectEqual(Value.fromInt(0), try ary.get(1));
    try testing.expectEqual(Value.qtrue, try ary.get(2));
    try testing.expectEqual(Value.qtrue, try ary.get(3));
    try testing.expectEqual(Value.fromInt(40), try ary.get(4));
}

/// Unwraps a Ruby array the test source built. `Array#==` is not defined yet, so the
/// comparison lands here.
fn expectIntArray(expected: []const i64, v: Value) !void {
    const a = v.cast(RArray);
    try testing.expectEqual(expected.len, a.len());
    for (expected, 0..) |want, i| try testing.expectEqual(Value.fromInt(want), try a.get(@intCast(i)));
}

test "hash shift: drains in insertion order, then reports empty" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qnil, try vm.evalString(mem, "({}).shift"));

    // Insertion order survives the rebuilds that inserting 40 keys forced. Each round
    // records the pair, what is left, and whether the key just taken is really gone.
    const out = (try vm.evalString(mem,
        \\ h = {}
        \\ i = 0
        \\ while i < 40
        \\   h[i] = i * 10
        \\   i = i + 1
        \\ end
        \\ keys = []
        \\ values = []
        \\ sizes = []
        \\ still_there = []
        \\ i = 0
        \\ while i < 40
        \\   pair = h.shift
        \\   keys << pair[0]
        \\   values << pair[1]
        \\   sizes << h.size
        \\   still_there << h.include?(i)
        \\   i = i + 1
        \\ end
        \\ [keys, values, sizes, still_there, h.shift, h.size]
    )).cast(RArray);

    const keys = (try out.get(0)).cast(RArray);
    const values = (try out.get(1)).cast(RArray);
    const sizes = (try out.get(2)).cast(RArray);
    const still_there = (try out.get(3)).cast(RArray);
    try testing.expectEqual(40, keys.len());
    for (0..40) |n| {
        const i: i64 = @intCast(n);
        try testing.expectEqual(Value.fromInt(i), try keys.get(i));
        try testing.expectEqual(Value.fromInt(i * 10), try values.get(i));
        try testing.expectEqual(Value.fromInt(39 - i), try sizes.get(i));
        try testing.expectEqual(Value.qfalse, try still_there.get(i));
    }
    try testing.expectEqual(Value.qnil, try out.get(4));
    try testing.expectEqual(Value.fromInt(0), try out.get(5));
}

test "hash shift: rebinding a key does not move it in the order" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ h = {}
        \\ h[1] = 10
        \\ h[2] = 20
        \\ # A rebind writes the record in place, so key 1 keeps its entry slot and
        \\ # stays the oldest — which is what Ruby promises.
        \\ h[1] = 11
        \\ first = h.shift
        \\ # Deleting and reinserting, on the other hand, does move it to the back.
        \\ h[3] = 30
        \\ h.delete(2)
        \\ h[2] = 22
        \\ [first, h.shift, h.shift, h.shift]
    )).cast(RArray);

    try expectIntArray(&.{ 1, 11 }, try out.get(0));
    try expectIntArray(&.{ 3, 30 }, try out.get(1));
    try expectIntArray(&.{ 2, 22 }, try out.get(2));
    try testing.expectEqual(Value.qnil, try out.get(3));
}

test "hash shift: skips holes left by delete" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Take out the front of the entry array by key, then shift: it has to land on
    // the first survivor, not on a tombstone.
    try expectIntArray(&.{ 2, 4, 3 }, try vm.evalString(mem,
        \\ h = {}
        \\ i = 0
        \\ while i < 8
        \\   h[i] = i
        \\   i = i + 1
        \\ end
        \\ h.delete(0)
        \\ h.delete(1)
        \\ h.delete(3)
        \\ first = h.shift[0]
        \\ second = h.shift[0]
        \\ [first, second, h.size]
    ));
}

test "hash shift: interleaving with put keeps the queue honest" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Used as a FIFO across enough traffic to force rebuilds under it. The loop
    // records only what went wrong, so a failure names the round it happened on.
    const out = (try vm.evalString(mem,
        \\ h = {}
        \\ i = 0
        \\ while i < 16
        \\   h[i] = i
        \\   i = i + 1
        \\ end
        \\ bad = []
        \\ i = 16
        \\ while i < 2000
        \\   h[i] = i
        \\   pair = h.shift
        \\   bad << i unless pair[0] == i - 16
        \\   bad << i unless pair[1] == i - 16
        \\   bad << i unless h.size == 16
        \\   i = i + 1
        \\ end
        \\ tail = []
        \\ i = 0
        \\ while i < 16
        \\   tail << h.shift[0]
        \\   i = i + 1
        \\ end
        \\ [bad, tail, h.shift]
    )).cast(RArray);

    try expectIntArray(&.{}, try out.get(0));
    const tail = (try out.get(1)).cast(RArray);
    try testing.expectEqual(16, tail.len());
    for (0..16) |n| {
        const i: i64 = @intCast(n);
        try testing.expectEqual(Value.fromInt(1984 + i), try tail.get(i));
    }
    try testing.expectEqual(Value.qnil, try out.get(2));
}

test "hash clear: swaps in a fresh minimal table" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);
    const rt = vm.rt;

    // Leave a tombstone behind too, so there is both kinds of debris to shed.
    const hv = try vm.evalString(mem,
        \\ h = {}
        \\ i = 0
        \\ while i < 40
        \\   h[i] = i * 10
        \\   i = i + 1
        \\ end
        \\ h.delete(5)
        \\ h
    );

    const scope = rt.heap.scope();
    defer scope.release();
    const held = scope.hold(RHash, hv);
    try testing.expect(held.ptr().table.cast(StHash).allocatedEntries() > 4);
    const before = scope.holdRef(held.ptr().table);
    const rebuilds = held.ptr().rebuilds();

    _ = try rt.dispatch(try rt.intern("clear"), held.get(), &.{});

    // A different cell, sized back down. The old one is unreferenced from here on,
    // which is what drops the 40 keys and values in one move.
    try testing.expect(before.get().raw() != held.ptr().table.raw());
    const t = held.ptr().table.cast(StHash);
    try testing.expectEqual(4, t.allocatedEntries());
    try testing.expectEqual(rebuilds + 1, held.ptr().rebuilds());

    try testing.expectEqual(0, held.ptr().size());
    try testing.expectEqual(0, t.entries_start);
    try testing.expectEqual(0, t.entries_bound);
    try testing.expectEqual(BinCensus{ .live = 0, .deleted = 0 }, censusBins(t));

    var i: i64 = 0;
    while (i < 40) : (i += 1) try testing.expect(try held.ptr().get(rt, Value.fromInt(i)) == null);
    try testing.expectEqual(Value.qnil, try rt.dispatch(try rt.intern("shift"), held.get(), &.{}));
    try testing.expectEqual(Value.qnil, try rt.dispatch(try rt.intern("delete"), held.get(), &.{Value.fromInt(1)}));
}

test "hash clear: the hash stops referring to what it held" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);
    const rt = vm.rt;

    const hv = try vm.evalString(mem,
        \\ h = {}
        \\ i = 0
        \\ while i < 6
        \\   h[i] = i * 10
        \\   i = i + 1
        \\ end
        \\ h
    );

    const scope = rt.heap.scope();
    defer scope.release();
    const held = scope.hold(RHash, hv);
    const old = scope.holdRef(held.ptr().table);

    _ = try rt.dispatch(try rt.intern("clear"), held.get(), &.{});

    // The old cell still holds the keys — nothing overwrote it — but the hash no
    // longer names it, so the collector is free to take it and everything it kept
    // alive. That indirection is the whole reclamation story; there is no slot
    // blanking to get wrong.
    try testing.expectEqual(Value.fromInt(0), RHash.entries(old.get().cast(StHash))[0].key);
    try testing.expect(old.get().raw() != held.ptr().table.raw());
    try testing.expectEqual(0, held.ptr().table.cast(StHash).entries_bound);
}

test "hash clear: the table is reusable and starts its order over" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);
    const rt = vm.rt;

    {
        // Clearing an untouched hash is legal and still counts as a rebuild — the only
        // thing that says so, since nothing else about the table moves.
        const scope = rt.heap.scope();
        defer scope.release();
        const held = scope.hold(RHash, try vm.evalString(mem, "{}"));
        const rebuilds = held.ptr().rebuilds();
        _ = try rt.dispatch(try rt.intern("clear"), held.get(), &.{});
        try testing.expectEqual(rebuilds + 1, held.ptr().rebuilds());
        try testing.expectEqual(0, held.ptr().size());
    }

    // Refill in a different order and shift it back out: the insertion order is the
    // new one, with nothing surviving from before the clear.
    const out = (try vm.evalString(mem,
        \\ h = {}
        \\ i = 0
        \\ while i < 40
        \\   h[i] = i
        \\   i = i + 1
        \\ end
        \\ h.clear
        \\ i = 40
        \\ while i > 0
        \\   h[i] = i * 2
        \\   i = i - 1
        \\ end
        \\ size = h.size
        \\ keys = []
        \\ values = []
        \\ i = 40
        \\ while i > 0
        \\   pair = h.shift
        \\   keys << pair[0]
        \\   values << pair[1]
        \\   i = i - 1
        \\ end
        \\ [size, keys, values, h.shift]
    )).cast(RArray);

    try testing.expectEqual(Value.fromInt(40), try out.get(0));
    const keys = (try out.get(1)).cast(RArray);
    const values = (try out.get(2)).cast(RArray);
    try testing.expectEqual(40, keys.len());
    for (0..40) |n| {
        const i: i64 = 40 - @as(i64, @intCast(n));
        try testing.expectEqual(Value.fromInt(i), try keys.get(@intCast(n)));
        try testing.expectEqual(Value.fromInt(i * 2), try values.get(@intCast(n)));
    }
    try testing.expectEqual(Value.qnil, try out.get(3));
}

test "hash iterate: hands back every live entry in insertion order" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Enough traffic to rebuild underneath, since a rebuild rewrites the entry array
    // and the order has to come out the other side. Walked twice: `each` leaves the
    // hash as it found it, so the second pass sees the same thing.
    const out = (try vm.evalString(mem,
        \\ h = {}
        \\ i = 0
        \\ while i < 200
        \\   h[i] = i * 3
        \\   i = i + 1
        \\ end
        \\ keys = []
        \\ values = []
        \\ again = []
        \\ h.each { |k, v| keys << k; values << v }
        \\ h.each { |k, v| again << k }
        \\ [keys, values, again, h.keys]
    )).cast(RArray);

    const keys = (try out.get(0)).cast(RArray);
    const values = (try out.get(1)).cast(RArray);
    const again = (try out.get(2)).cast(RArray);
    const from_keys = (try out.get(3)).cast(RArray);
    try testing.expectEqual(200, keys.len());
    try testing.expectEqual(200, again.len());
    try testing.expectEqual(200, from_keys.len());
    for (0..200) |n| {
        const i: i64 = @intCast(n);
        try testing.expectEqual(Value.fromInt(i), try keys.get(i));
        try testing.expectEqual(Value.fromInt(i * 3), try values.get(i));
        try testing.expectEqual(Value.fromInt(i), try again.get(i));
        try testing.expectEqual(Value.fromInt(i), try from_keys.get(i));
    }
}

test "hash iterate: an empty hash yields nothing" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Emptied by deletion is a different shape from never filled: the entry array is
    // all tombstones rather than untouched.
    const out = (try vm.evalString(mem,
        \\ fresh = []
        \\ ({}).each { |k, v| fresh << k }
        \\ h = {}
        \\ h[1] = 1
        \\ h[2] = 2
        \\ h.delete(1)
        \\ h.delete(2)
        \\ emptied = []
        \\ h.each { |k, v| emptied << k }
        \\ [fresh, emptied, h.keys]
    )).cast(RArray);

    try expectIntArray(&.{}, try out.get(0));
    try expectIntArray(&.{}, try out.get(1));
    try expectIntArray(&.{}, try out.get(2));
}

test "hash iterate: steps over holes left by delete" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Holes at the front, in the middle, and at the back, so the skip has to work
    // at the start of the walk, mid-walk, and on the way to the end.
    try expectIntArray(&.{ 2, 3, 4, 8, 9, 10 }, try vm.evalString(mem,
        \\ h = {}
        \\ i = 0
        \\ while i < 12
        \\   h[i] = i
        \\   i = i + 1
        \\ end
        \\ h.delete(0)
        \\ h.delete(1)
        \\ h.delete(5)
        \\ h.delete(6)
        \\ h.delete(7)
        \\ h.delete(11)
        \\ got = []
        \\ h.each { |k, v| got << k }
        \\ got
    ));
}

test "hash iterate: deleting entries mid-walk is allowed" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // `delete_if`: drop each entry as it comes back. Deletion never rebuilds, so the
    // walk is undisturbed and every key still shows up exactly once.
    const out = (try vm.evalString(mem,
        \\ h = {}
        \\ i = 0
        \\ while i < 30
        \\   h[i] = i
        \\   i = i + 1
        \\ end
        \\ keys = []
        \\ dropped = []
        \\ h.each do |k, v|
        \\   keys << k
        \\   dropped << h.delete(k)
        \\ end
        \\ [keys, dropped, h.size]
    )).cast(RArray);

    const keys = (try out.get(0)).cast(RArray);
    const dropped = (try out.get(1)).cast(RArray);
    try testing.expectEqual(30, keys.len());
    for (0..30) |n| {
        const i: i64 = @intCast(n);
        try testing.expectEqual(Value.fromInt(i), try keys.get(i));
        try testing.expectEqual(Value.fromInt(i), try dropped.get(i));
    }
    try testing.expectEqual(Value.fromInt(0), try out.get(2));
}

test "hash iterate: a key deleted ahead of the walk is not visited" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Ruby agrees: deleting a key the block has not reached yet means the block
    // never sees it.
    try expectIntArray(&.{ 0, 1, 2, 3, 5 }, try vm.evalString(mem,
        \\ h = {}
        \\ i = 0
        \\ while i < 6
        \\   h[i] = i
        \\   i = i + 1
        \\ end
        \\ got = []
        \\ h.each do |k, v|
        \\   got << k
        \\   h.delete(4) if k == 1
        \\ end
        \\ got
    ));
}

test "hash iterate: rebinding a key mid-walk is allowed and shows through" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Writing over an existing key rewrites the record in place — no new entry, no
    // rebuild — so the walk carries on and later entries hand back the new value.
    const out = (try vm.evalString(mem,
        \\ h = {}
        \\ i = 0
        \\ while i < 6
        \\   h[i] = i
        \\   i = i + 1
        \\ end
        \\ got = []
        \\ h.each do |k, v|
        \\   if k == 0
        \\     j = 0
        \\     while j < 6
        \\       h[j] = j * 100
        \\       j = j + 1
        \\     end
        \\   else
        \\     got << k
        \\     got << v
        \\   end
        \\ end
        \\ [got, h.size]
    )).cast(RArray);

    try expectIntArray(&.{ 1, 100, 2, 200, 3, 300, 4, 400, 5, 500 }, try out.get(0));
    try testing.expectEqual(Value.fromInt(6), try out.get(1));
}

test "hash iterate: adding a key mid-walk is refused" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const build =
        \\ h = {}
        \\ h[0] = 0
        \\ h[1] = 1
        \\
    ;

    // Two of four slots used, so the insert inside the block has room and cannot
    // rebuild. The only thing that moves is `entries_bound`, which is therefore the
    // check that has to catch this.
    const rebuilds = blk: {
        const h = (try vm.evalString(mem, build ++ "h")).cast(RHash);
        const t = h.table.cast(StHash);
        try testing.expect(t.entries_bound < t.allocatedEntries());
        break :blk h.rebuilds();
    };
    {
        const h = (try vm.evalString(mem, build ++ "h[2] = 2\n h")).cast(RHash);
        try testing.expectEqual(rebuilds, h.rebuilds());
    }

    try runtime.expectRaised(vm.rt, &vm.rt.eRuntimeError, "can't add a new key into hash during iteration", vm.evalString(mem, build ++
        \\ h.each { |k, v| h[2] = 2 }
    ));
}

test "hash iterate: an insert that rebuilds is refused" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);
    const rt = vm.rt;

    // Fill the entry array exactly, so the next insert has to grow the table. That
    // swaps the cell out from under the walk — the case st.c recovers from by
    // re-finding its key, and the one Ruby refuses outright.
    const build =
        \\ h = {}
        \\ i = 0
        \\ while i < 4
        \\   h[i] = i
        \\   i = i + 1
        \\ end
        \\
    ;
    {
        const scope = rt.heap.scope();
        defer scope.release();
        const held = scope.hold(RHash, try vm.evalString(mem, build ++ "h"));
        try testing.expectEqual(4, held.ptr().table.cast(StHash).allocatedEntries());
        try testing.expectEqual(4, held.ptr().table.cast(StHash).entries_bound);

        const before = scope.holdRef(held.ptr().table);
        _ = try rt.dispatch(try rt.intern("[]="), held.get(), &.{ Value.fromInt(4), Value.fromInt(4) });
        try testing.expect(before.get().raw() != held.ptr().table.raw());
    }

    try runtime.expectRaised(vm.rt, &vm.rt.eRuntimeError, "can't add a new key into hash during iteration", vm.evalString(mem, build ++
        \\ h.each { |k, v| h[4] = 4 }
    ));
}

test "hash iterate: clearing mid-walk is refused" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Ruby allows `clear` during `each`, because it clears by deleting entry by entry
    // when a walk is live. Ours swaps the table, so it has to be refused until
    // something above knows to do the same.
    try runtime.expectRaised(vm.rt, &vm.rt.eRuntimeError, "can't add a new key into hash during iteration", vm.evalString(mem,
        \\ h = {}
        \\ i = 0
        \\ while i < 8
        \\   h[i] = i
        \\   i = i + 1
        \\ end
        \\ h.each { |k, v| h.clear }
    ));
}

test "hash shift: finds the bin of an entry that is not in its home bin" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);
    const rt = vm.rt;

    const scope = rt.heap.scope();
    defer scope.release();
    const out = scope.hold(RArray, try vm.evalString(mem,
        \\ h = {}
        \\ keys = RubyVM::TestSupport.colliding_keys(h)
        \\ [h, keys[0], keys[1], RubyVM::TestSupport.home_bin(h, keys[0]), RubyVM::TestSupport.home_bin(h, keys[1])]
    ));
    const h = scope.hold(RHash, try out.ptr().get(0));
    // Fixnums, so there is nothing here for a later allocation to move.
    const keys = [2]Value{ try out.ptr().get(1), try out.ptr().get(2) };

    // The premise, checked rather than assumed: without a shared bin the setup below
    // degrades into an ordinary shift and the re-probe never runs.
    try testing.expectEqual(try out.ptr().get(3), try out.ptr().get(4));
    const home: usize = @intCast((try out.ptr().get(3)).toInt());

    // Set up the case the re-probe exists for. Both keys share a home bin, so `b`
    // lands one step down the chain. Deleting and reinserting `a` then parks entry 2
    // in the *home* bin, via bin reuse. Now walking `b`'s probe from its home bin
    // hits `a`'s entry first: anything that assumed the first bin on the path is the
    // right one would tombstone `a` and lose `b`.
    //
    // Driven from here rather than from Ruby source because the keys are found at
    // runtime — there is no literal to write them as. Three entry slots of four, so
    // nothing below grows the table and moves the bins the collision was picked for.
    const aset = try rt.intern("[]=");
    const delete = try rt.intern("delete");
    _ = try rt.dispatch(aset, h.get(), &.{ keys[0], Value.fromInt(10) });
    _ = try rt.dispatch(aset, h.get(), &.{ keys[1], Value.fromInt(20) });
    // `a` took the home bin, so `b` is the one sitting off its own.
    try testing.expectEqual(entry_base + 0, binAt(h.ptr().table.cast(StHash), home));

    _ = try rt.dispatch(delete, h.get(), &.{keys[0]});
    _ = try rt.dispatch(aset, h.get(), &.{ keys[0], Value.fromInt(11) });
    try testing.expectEqual(4, h.ptr().table.cast(StHash).allocatedEntries());
    // The reinsert reclaimed that bin, so the home bin now names entry 2 — and `b`,
    // still at entry 1, is only reachable by probing past it.
    try testing.expectEqual(entry_base + 2, binAt(h.ptr().table.cast(StHash), home));

    // `b` is now the oldest survivor: `a`'s reinsert put it in a later entry slot.
    const first = h.ptr().shift().?;
    try testing.expectEqual(keys[1], first.key);
    try testing.expectEqual(Value.fromInt(20), first.value);
    try testing.expectEqual(1, h.ptr().size());
    try testing.expectEqual(Value.fromInt(11), (try h.ptr().get(rt, keys[0])).?);
    try testing.expect(try h.ptr().get(rt, keys[1]) == null);

    const second = h.ptr().shift().?;
    try testing.expectEqual(keys[0], second.key);
    try testing.expectEqual(Value.fromInt(11), second.value);
    try testing.expect(h.ptr().shift() == null);
    try testing.expectEqual(BinCensus{ .live = 0, .deleted = 2 }, censusBins(h.ptr().table.cast(StHash)));
}

/// `n` interned symbols. `SymbolKeyOps` only accepts ids the table handed out, so a
/// test keyed by symbols needs a real one — hence the `VM` in every test below.
fn internSeq(rt: *Runtime, comptime n: usize) ![n]SymbolId {
    var ids: [n]SymbolId = undefined;
    for (&ids, 0..) |*id, i| {
        var buf: [24]u8 = undefined;
        id.* = try rt.intern(try std.fmt.bufPrint(&buf, "hash_test_sym_{d}", .{i}));
    }
    return ids;
}

test "hash shift: works on a hash whose keys are not references" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);
    const rt = vm.rt;

    const ids = try internSeq(rt, 20);
    const scope = rt.heap.scope();
    defer scope.release();
    const h = scope.hold(SymbolIdHash, try SymbolIdHash.init(&rt.heap, 0, Value.absent));

    for (ids, 0..) |id, i| {
        try h.ptr().put(&rt.symbols, &rt.heap, id, Value.fromInt(@intCast(i * 2)));
    }

    for (ids, 0..) |id, i| {
        const pair = h.ptr().shift().?;
        try testing.expectEqual(id, pair.key);
        try testing.expectEqual(Value.fromInt(@intCast(i * 2)), pair.value);
    }
    try testing.expect(h.ptr().shift() == null);
}

test "hash iterate: works on a hash whose keys are not references" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);
    const rt = vm.rt;

    const ids = try internSeq(rt, 20);
    const scope = rt.heap.scope();
    defer scope.release();
    const h = scope.hold(SymbolIdHash, try SymbolIdHash.init(&rt.heap, 0, Value.absent));

    for (ids, 0..) |id, i| {
        try h.ptr().put(&rt.symbols, &rt.heap, id, Value.fromInt(@intCast(i * 2)));
    }
    _ = h.ptr().delete(&rt.symbols, ids[7]);

    // Nothing in the walk allocates, so the iterator's raw pointer stays good.
    var seen: usize = 0;
    var it = h.ptr().iterator();
    while (try it.next()) |pair| : (seen += 1) {
        const want = if (seen < 7) seen else seen + 1;
        try testing.expectEqual(ids[want], pair.key);
        try testing.expectEqual(Value.fromInt(@intCast(want * 2)), pair.value);
    }
    try testing.expectEqual(19, seen);
}

// --- the Ruby `Hash` class ---
//
// Driven through a `VM` and real Ruby source, so a test reaches `hashAlloc` and
// `hashInitialize` by the path a compiled `Hash.new` takes. Where an assertion has no
// Ruby spelling — a rebuild count, a bin census — the Ruby builds the hash and the
// Zig reads the table it hands back.

test "Hash is bound as a top-level constant naming the class RHash allocates" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);
    const rt = vm.rt;

    // A literal reaches the class through `rt.cHash` and Ruby source through the
    // constant; the two must name one object.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "x = {}; x.class.equal?(Hash)"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "Hash.new.class.equal?(Hash)"));

    // Allocate first, then read `rt.cHash`: as one expression Zig evaluates the
    // expected side before the call, naming a cell compaction has since moved off.
    // The trap `nameClass` documents.
    const h = try rt.newHash(0);
    try testing.expectEqual(rt.cHash, rt.classOf(h));
}

test "Hash.new makes a working empty hash" {
    const vm = try VM.init(testing.allocator);
    defer vm.deinit(testing.allocator);
    const rt = vm.rt;

    const scope = rt.heap.scope();
    defer scope.release();
    const h = scope.hold(RHash, try rt.dispatch(try rt.intern("new"), rt.cHash, &.{}));

    try testing.expectEqual(rt.cHash, rt.classOf(h.get()));
    try testing.expectEqual(object.Layout.hash, h.get().header().bits.layout);
    try testing.expectEqual(0, h.ptr().size());

    // Out of the allocator it already has a table, not an absent slot to trip on.
    try h.ptr().put(rt, Value.fromInt(1), Value.fromInt(2));
    try testing.expectEqual(Value.fromInt(2), (try h.ptr().get(rt, Value.fromInt(1))).?);
    const size = try rt.dispatch(try rt.intern("size"), h.get(), &.{});
    try testing.expectEqual(Value.fromInt(1), size);
}

test "Hash#initialize keeps the default value it is given" {
    const vm = try VM.init(testing.allocator);
    defer vm.deinit(testing.allocator);
    const rt = vm.rt;

    const id_new = try rt.intern("new");
    const id_default = try rt.intern("default");

    // No argument leaves it nil, which is what a miss answers with in Ruby.
    const plain = try rt.dispatch(id_new, rt.cHash, &.{});
    try testing.expectEqual(Value.qnil, try rt.dispatch(id_default, plain, &.{}));

    const boxed = try rt.dispatch(id_new, rt.cHash, &.{Value.fromInt(7)});
    try testing.expectEqual(Value.fromInt(7), try rt.dispatch(id_default, boxed, &.{}));

    // A heap default is what the write barrier is for. Dispatched at an existing hash
    // rather than through `Class#new`, which allocates after this frame builds the
    // argument array: the VM's arguments live in the rooted register file and get
    // updated in place, but a `&.{...}` on the Zig stack does not. `hashInitialize`
    // allocates nothing, so the array stays good here.
    const scope = rt.heap.scope();
    defer scope.release();
    const h = scope.holdRef(try rt.newHash(0));
    const str = scope.holdRef(try rt.newString("fallback"));
    _ = try rt.dispatch(rt.id_initialize, h.get(), &.{str.get()});
    try testing.expectEqual(str.get(), try rt.dispatch(id_default, h.get(), &.{}));
}

test "Hash#initialize rejects more arguments than it takes" {
    const vm = try VM.init(testing.allocator);
    defer vm.deinit(testing.allocator);
    const rt = vm.rt;

    // Arity -1, so `dispatch` waves it through and the method counts for itself.
    try runtime.expectRaised(rt, &rt.eArgumentError, "wrong number of arguments (given 2, expected 0..1)", rt.dispatch(
        try rt.intern("new"),
        rt.cHash,
        &.{ Value.fromInt(1), Value.fromInt(2) },
    ));
}

/// A key policy where keys are equal when they agree mod 10, so `3` and `13` are the
/// same key. Nothing about `i64` says that — it has to come from the ops type.
const ModTenKeyOps = struct {
    pub fn hash(key: i64) u64 {
        return @intCast(@mod(key, 10));
    }
    pub fn eql(a: i64, b: i64) bool {
        return @mod(a, 10) == @mod(b, 10);
    }
};

test "hash: the key policy comes from KeyOps, not from the key type" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const ModTenHash = Hash(i64, Value, ModTenKeyOps);
    const v = try ModTenHash.init(&heap, 0, Value.absent);
    const h = v.cast(ModTenHash);

    try h.put(&heap, 3, Value.fromInt(100));

    // Both hooks have to be in play to get here: `hash` to land 13 in 3's bin, `eql`
    // to recognize it once there.
    try testing.expectEqual(Value.fromInt(100), h.get(13).?);
    try h.put(&heap, 23, Value.fromInt(200));
    try testing.expectEqual(1, h.size()); // a rebind, not a second key
    try testing.expectEqual(Value.fromInt(200), h.get(3).?);
    try testing.expect(h.get(4) == null);

    // Deletion and shift run through the same policy.
    try h.put(&heap, 7, Value.fromInt(700));
    try testing.expectEqual(Value.fromInt(200), h.delete(33).?);
    try testing.expectEqual(1, h.size());
    const pair = h.shift().?;
    try testing.expectEqual(7, pair.key);
    try testing.expectEqual(Value.fromInt(700), pair.value);
    try testing.expect(h.shift() == null);
}

test "hash: a hash landing on the tombstone stamp is nudged off it" {
    // No key we can name reaches this branch — it needs an fmix64 or Wyhash output of
    // all ones — so the guard is tested where it can be reached rather than through
    // `put`. `addDirect` and `tablePut` assert the invariant it upholds, which is what
    // every other test in this file exercises.
    try testing.expectEqual(reserved_hash_substitution, normalizeHash(reserved_hash));
    try testing.expectEqual(reserved_hash - 1, normalizeHash(reserved_hash - 1));
    try testing.expectEqual(0, normalizeHash(0));
}

test "hash delete: works on a hash whose keys are not references" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);
    const rt = vm.rt;

    const ids = try internSeq(rt, 40);
    const scope = rt.heap.scope();
    defer scope.release();
    const h = scope.hold(SymbolIdHash, try SymbolIdHash.init(&rt.heap, 0, Value.absent));

    for (ids, 0..) |id, i| {
        try h.ptr().put(&rt.symbols, &rt.heap, id, Value.fromInt(@intCast(i)));
    }

    var i: usize = 0;
    while (i < 40) : (i += 2) {
        try testing.expectEqual(Value.fromInt(@intCast(i)), h.ptr().delete(&rt.symbols, ids[i]).?);
    }
    try testing.expectEqual(20, h.ptr().size());

    for (ids, 0..) |id, n| {
        const got = h.ptr().get(&rt.symbols, id);
        if (n % 2 == 0) {
            try testing.expect(got == null);
        } else {
            try testing.expectEqual(Value.fromInt(@intCast(n)), got.?);
        }
    }
}

test "SymbolIdHash: a generic hash keyed by a non-reference type" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);
    const rt = vm.rt;

    // 50 keys plus one that is interned but never stored, for the miss.
    const ids = try internSeq(rt, 51);
    const scope = rt.heap.scope();
    defer scope.release();

    // Classless internal table: SymbolId keys (not traced), Value records (traced).
    const h = scope.hold(SymbolIdHash, try SymbolIdHash.init(&rt.heap, 0, Value.absent));

    try h.ptr().put(&rt.symbols, &rt.heap, ids[0], Value.fromInt(10));
    try h.ptr().put(&rt.symbols, &rt.heap, ids[1], Value.fromInt(20));
    try testing.expectEqual(Value.fromInt(10), h.ptr().get(&rt.symbols, ids[0]).?);
    try testing.expectEqual(Value.fromInt(20), h.ptr().get(&rt.symbols, ids[1]).?);
    try testing.expect(h.ptr().get(&rt.symbols, ids[50]) == null);

    // Grow across many symbol keys.
    for (ids[0..50], 0..) |id, i| {
        try h.ptr().put(&rt.symbols, &rt.heap, id, Value.fromInt(@intCast(i)));
    }
    for (ids[0..50], 0..) |id, i| {
        try testing.expectEqual(Value.fromInt(@intCast(i)), h.ptr().get(&rt.symbols, id).?);
    }
    try testing.expect(h.ptr().rebuilds() > 0);

    // Every id above is one `intern` handed out, which is the whole condition
    // `SymbolKeyOps` checks. It panics on anything else rather than raising, so what
    // a test can reach is the predicate the panic reads: the first id past the end.
    try testing.expect(rt.symbols.isInterned(ids[50]));
    try testing.expect(!rt.symbols.isInterned(@fromBackingInt(@intCast(rt.symbols.count()))));
}

// --- `ObjectKeyOps`: keys compared the way Ruby compares them ---

test "ObjectKeyOps: a shortcut answers the same number the Ruby method would" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);
    const rt = vm.rt;

    const scope = rt.heap.scope();
    defer scope.release();

    // The invariant behind every shortcut: which path a key takes must not change the
    // bin it lands in. Asserted against the methods rather than behaviorally, because
    // no key can reach the table both ways today — a shortcut that drifted would go
    // unnoticed until one could.
    //
    // Each string is held as it is made, not collected into an array first: the next
    // `newString` would move the one before it.
    for ([_][]const u8{ "abc", "" }) |bytes| {
        const held = scope.holdRef(try rt.newString(bytes));
        const shortcut = try ObjectKeyOps.hash(.{ .rt = rt, .by_identity = false }, held.get());
        const dispatched = try rt.dispatch(rt.id_hash, held.get(), &.{});
        try testing.expectEqual(shortcut, @as(u64, @bitCast(dispatched.toInt())));
    }

    const immediates = [_]Value{
        Value.fromInt(1234),
        Value.fromInt(-1),
        Value.qnil,
        Value.qtrue,
        Value.qfalse,
        Value.fromSymbolId(try rt.intern("sym")),
    };
    for (immediates) |v| {
        const shortcut = try ObjectKeyOps.hash(.{ .rt = rt, .by_identity = false }, v);
        const dispatched = try rt.dispatch(rt.id_hash, v, &.{});
        try testing.expectEqual(shortcut, @as(u64, @bitCast(dispatched.toInt())));
    }
}

test "RHash: two distinct strings with the same bytes are one key" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const ret = try vm.evalString(mem,
        \\ h = {}
        \\ a = "abc"
        \\ b = a.dup
        \\ c = "abd"
        \\ r = [a.equal?(b)]
        \\ h[a] = 1
        \\ r << h[b] << h.size
        \\ h[b] = 2
        \\ r << h[a] << h.size
        \\ r << h[c]
        \\ r << h.delete(b) << h.size
    );
    const ary = ret.cast(RArray);

    // The premise: two objects, not one. Identity hashing is what used to make these
    // two keys, and it is the bug this whole path exists to fix.
    try testing.expectEqual(Value.qfalse, try ary.get(0));

    try testing.expectEqual(Value.fromInt(1), try ary.get(1));
    try testing.expectEqual(Value.fromInt(1), try ary.get(2));

    // Storing through the twin rebinds the one entry rather than adding a second.
    try testing.expectEqual(Value.fromInt(2), try ary.get(3));
    try testing.expectEqual(Value.fromInt(1), try ary.get(4));

    // Different bytes are still a different key, and the twin can delete the entry.
    try testing.expectEqual(Value.qnil, try ary.get(5));
    try testing.expectEqual(Value.fromInt(2), try ary.get(6));
    try testing.expectEqual(Value.fromInt(0), try ary.get(7));
}

test "RHash: immediate keys round-trip" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const ret = try vm.evalString(mem,
        \\ h = {}
        \\ h[0] = 0
        \\ h[-1] = 1
        \\ h[2147483647] = 2
        \\ h[nil] = 3
        \\ h[true] = 4
        \\ h[false] = 5
        \\ h[:sym] = 6
        \\ [h.size, h[0], h[-1], h[2147483647], h[nil], h[true], h[false], h[:sym]]
    );
    const ary = ret.cast(RArray);

    try testing.expectEqual(Value.fromInt(7), try ary.get(0));
    // Each key reads back the value stored under it, so `nil`, `false` and `0` are
    // three keys and not one — every immediate hashes by its own word.
    for (1..8) |i| {
        try testing.expectEqual(Value.fromInt(@intCast(i - 1)), try ary.get(@intCast(i)));
    }
}

test "Hash#[] and #[]= reach the key policy, and a miss answers with the default" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const ret = try vm.evalString(mem,
        \\ x = Hash.new(9)
        \\ y = x["nope"]
        \\ z = x.send(:[]=, "k", 4)
        \\ [y, z]
    );
    const ary = ret.cast(RArray);

    // `#[]=` answers with the value, the way Ruby's assignment expression does.
    try testing.expectEqual(Value.fromInt(4), ary.get(1));

    // A miss answers with `ifnone`, read off the receiver after the probe dispatched.
    try testing.expectEqual(Value.fromInt(9), ary.get(0));
}

test "Hash#include? reports key presence, not value truthiness" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const ret = try vm.evalString(mem,
        \\ x = { 1 => nil }
        \\ [
        \\   x.include?(1),
        \\   x.include?(2),
        \\   x.member?(1),
        \\   x.member?(2),
        \\   x.key?(1),
        \\   x.key?(2),
        \\   x.has_key?(1),
        \\   x.has_key?(2),
        \\ ]
    );
    const ary = ret.cast(RArray);

    for (ary.slice(), 0..) |elem, i| {
        if (i % 2 == 0) {
            try testing.expectEqual(Value.qtrue, elem);
        } else {
            try testing.expectEqual(Value.qfalse, elem);
        }
    }
}

test "Hash#delete answers with the removed value, or nil when there was no entry" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const ret = try vm.evalString(mem, "x = { 1 => 42 }; [x.delete(2), x.delete(1)]");
    const ary = ret.cast(RArray);

    try testing.expectEqual(Value.qnil, ary.get(0));
    try testing.expectEqual(Value.fromInt(42), ary.get(1));
}

test "Hash#delete raises on a frozen hash even when the key is absent" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const ret = vm.evalString(mem, "x = {}.freeze; x.delete(1)");

    try runtime.expectRaised(vm.rt, &vm.rt.eFrozenError, "can't modify frozen Hash", ret);
}

test "Hash#compare_by_identity: content-equal strings become distinct keys, and it rehashes" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const list = try vm.evalString(mem, 
        \\h = {}.compare_by_identity
        \\s = 'k'
        \\t = s.dup
        \\h[s] = 1
        \\h[t] = 2
        \\[h[s], h[t]]
    );

    const ary = list.cast(RArray);

    try testing.expectEqual(Value.fromInt(1), try ary.get(0));
    try testing.expectEqual(Value.fromInt(2), try ary.get(1));
}

test "Hash#compare_by_identity? reports the mode and the switch is idempotent" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const list = try vm.evalString(mem,
        \\ list = []
        \\ h = {}
        \\ list << h.compare_by_identity?
        \\ h.compare_by_identity
        \\ list << h.compare_by_identity?
        \\ list
    );
    const ary = list.cast(RArray);

    try testing.expectEqual(Value.qfalse, try ary.get(0));
    try testing.expectEqual(Value.qtrue, try ary.get(1));
}

test "Hash#compare_by_identity: immediate keys are unaffected" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem, "h = {}; h[7] = 70; h.compare_by_identity; h[7]");
    try testing.expectEqual(Value.fromInt(70), v);

    const size = try vm.evalString(mem, "h = {}; h[7] = 70; h.compare_by_identity; h[7] = 77; h.size");
    try testing.expectEqual(Value.fromInt(1), size); // a rebind, not a second key
}

test "Set: we can make one" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.fromInt(0), try vm.evalString(mem, "s = Set.new; s.length"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "Set.new.empty?"));
}

test "Set: adding dedupes, and answers with the set so calls chain" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.fromInt(2), try vm.evalString(mem,
        \\s = Set.new
        \\s << 1
        \\s.add 2
        \\s.add 1
        \\s.length
    ));
    // `add` chains; `add?` is the same but answers nil on a member already there.
    try testing.expectEqual(Value.fromInt(3), try vm.evalString(mem, "Set.new.add(1).add(2).add(3).size"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "s = Set.new; s << 1; s.add?(1).nil?"));
    try testing.expectEqual(Value.fromInt(2), try vm.evalString(mem, "s = Set.new; s << 1; s.add?(2).length"));
}

test "Set: membership goes through hash and eql?, and compare_by_identity switches to identity" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "s = Set.new; s << 1; s.include?(1)"));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "s = Set.new; s << 1; s.member?(9)"));
    // `Set#===` is membership, not `Object#===`'s equality.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "s = Set.new; s << 1; s === 1"));

    // Two equal strings are one member...
    try testing.expectEqual(Value.fromInt(1), try vm.evalString(mem,
        \\s = Set.new
        \\s << "x"
        \\s << "x"
        \\s.length
    ));
    // ...until the set compares by identity, where they are two.
    try testing.expectEqual(Value.fromInt(2), try vm.evalString(mem,
        \\s = Set.new
        \\s.compare_by_identity
        \\s << "x".to_s
        \\s << "x".to_s
        \\s.length
    ));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "Set.new.compare_by_identity?"));
}

test "Set: deleting answers with the set, delete? with nil on a miss" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // `delete` answers with the set whether or not anything went.
    try testing.expectEqual(Value.fromInt(1), try vm.evalString(mem, "s = Set.new; s << 1; s << 2; s.delete(1).length"));
    try testing.expectEqual(Value.fromInt(2), try vm.evalString(mem, "s = Set.new; s << 1; s << 2; s.delete(9).length"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "s = Set.new; s << 1; s.delete?(9).nil?"));
    try testing.expectEqual(Value.fromInt(0), try vm.evalString(mem, "s = Set.new; s << 1; s.delete?(1).length"));
    try testing.expectEqual(Value.fromInt(0), try vm.evalString(mem, "s = Set.new; s << 1; s << 2; s.clear.size"));
}

test "Set: Set.new takes an array, dedupes it, and to_a gives insertion order back" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.fromInt(3), try vm.evalString(mem, "Set.new([1, 2, 2, 3]).length"));
    try testing.expectEqual(Value.fromInt(0), try vm.evalString(mem, "Set.new(nil).length"));
    try testing.expectEqual(Value.fromInt(3), try vm.evalString(mem, "Set.new([1, 2, 3]).to_a.length"));

    // Insertion order, with a re-added element keeping its original place.
    const order = try vm.evalString(mem,
        \\s = Set.new([3, 1, 2])
        \\s << 3
        \\out = ""
        \\s.to_a.each { |x| out = out + x.inspect }
        \\out
    );
    try testing.expectEqualStrings("312", order.cast(RString).slice());

    // Not an array, and too many arguments, are both ArgumentError.
    try testing.expectEqual(Value.fromInt(1), try vm.evalString(mem,
        \\begin
        \\  Set.new(5)
        \\rescue ArgumentError
        \\  1
        \\end
    ));
    try testing.expectEqual(Value.fromInt(1), try vm.evalString(mem,
        \\begin
        \\  Set.new(1, 2)
        \\rescue ArgumentError
        \\  1
        \\end
    ));
}

test "Set: each yields every member once, in insertion order" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.fromInt(6), try vm.evalString(mem,
        \\n = 0
        \\Set.new([1, 2, 3, 2]).each { |x| n = n + x }
        \\n
    ));
    // `each` answers with the set.
    try testing.expectEqual(Value.fromInt(3), try vm.evalString(mem, "Set.new([1, 2, 3]).each { |x| x }.length"));

    const seen = try vm.evalString(mem,
        \\out = ""
        \\Set.new([3, 1, 2]).each { |x| out = out + x.inspect }
        \\out
    );
    try testing.expectEqualStrings("312", seen.cast(RString).slice());
}

test "Set: inspect and to_s read Set[...]" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const empty = try vm.evalString(mem, "Set.new.inspect");
    try testing.expectEqualStrings("Set[]", empty.cast(RString).slice());

    const ints = try vm.evalString(mem, "Set.new([1, 2, 3]).inspect");
    try testing.expectEqualStrings("Set[1, 2, 3]", ints.cast(RString).slice());

    // Members are inspected, not to_s'd, so strings keep their quotes.
    const strs = try vm.evalString(mem, "Set.new([\"a\", \"b\"]).to_s");
    try testing.expectEqualStrings("Set[\"a\", \"b\"]", strs.cast(RString).slice());
}

test "Set: a set is not a hash, so the aset fast path cannot write into its store" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // The store holds no records, so `.aset`'s `isHash()` fast path writing one would
    // corrupt the heap. The dedicated `.set` layout tag is what sends this to dispatch
    // instead, where it lands on a missing method.
    try testing.expectEqual(Value.fromInt(1), try vm.evalString(mem,
        \\begin
        \\  Set.new[1] = 2
        \\rescue NoMethodError
        \\  1
        \\end
    ));
}
