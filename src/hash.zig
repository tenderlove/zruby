const std = @import("std");
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;
const Heap = @import("heap.zig").Heap;
const handle = @import("handle.zig");
const SymbolId = @import("symbol.zig").SymbolId;
const SymbolTable = @import("symbol.zig").SymbolTable;
const RString = @import("string.zig").RString;
const bignum = @import("bignum.zig");
const RNumeric = @import("numeric.zig").RNumeric;
const RArray = @import("array.zig").RArray;
const RBlock = @import("method.zig").RBlock;
const CallInfo = @import("iseq.zig").CallInfo;
const runtime = @import("runtime.zig");
const shape = @import("shape.zig");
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

        // A Float by its value, flonum or boxed alike, as `Float#hash` does...
        if (key.isFloat()) return hashBits(RNumeric.floatHash(key.floatValue()));
        // `rb_any_hash`: an immediate hashes by its word...
        if (!key.isHeapObject()) return hashBits(object.hashToFixnum(object.immediateHash(key.raw())));
        // ...and a string by its bytes. On the layout, not the class, which is CRuby's
        // check: a `String` subclass overriding `hash` is ignored here. `eql` below
        // does look at the class, so an overridden `eql?` is not — CRuby's asymmetry.
        if (key.isString()) {
            return hashBits(object.hashToFixnum(RString.hashOf(key)));
        }
        // ...and a bignum by its digits, which is `Integer#hash` too.
        if (key.isBignum()) return hashBits(object.hashToFixnum(bignum.hash(key)));

        const scope = ctx.rt.newScope();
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

        const scope = ctx.rt.newScope();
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
        fields: Value = Value.qundef,
        /// Heap reference to the `StHash`; repointed through the barrier on grow.
        table: Value = Value.absent,
        ifnone: Value = Value.qnil,
        by_identity: bool = false,
        has_default_proc: bool = false,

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

        pub fn entryBound(self: *Self) usize {
            return self.table.cast(StHash).entries_bound;
        }

        pub fn nextLiveEntry(self: *Self, index: usize, bound: usize, snapshot: usize) error{HashModified}!?usize {
            var it: Iterator = .{ .hash = self, .index = index, .rebuilds = snapshot, .bound = bound };
            _ = try it.next() orelse return null;
            return it.index - 1; // `next` left the cursor past the entry it found
        }

        pub fn entryAt(self: *Self, index: usize) ?Pair {
            const t = self.table.cast(StHash);
            if (index >= t.entries_bound) return null;
            const e = &entries(t)[index];
            if (e.isDeleted()) return null;
            return .{ .key = e.key, .value = e.record };
        }

        /// A fatal `TypeError` when `key` or `value` isn't of the type this Hash
        /// is bound with for it. Allocates only to raise.
        inline fn checkEntry(self: *const Self, rt: *Runtime, key: K, value: V) Error!void {
            if (comptime !dispatches or is_set) return;
            if (self.header.shape().id == .root) return;
            return self.checkEntryTyped(rt, key, value);
        }

        /// `checkEntry` for a store that leaves the key as it is.
        pub fn checkValue(self: *const Self, rt: *Runtime, value: V) Error!void {
            if (comptime !dispatches or is_set) return;
            if (self.header.shape().id == .root) return;
            return self.checkEntryTyped(rt, null, value);
        }

        /// Off the root shape: bound, or unbound with ivars or declarations of its own.
        fn checkEntryTyped(self: *const Self, rt: *Runtime, key: ?Value, value: Value) Error!void {
            var buf: [shape.max_bound_types]shape.BoundType = undefined;
            const args = rt.shared.shapes.boundTypes(self.header.shape().id, &buf) orelse return;
            if (args.len != 2 or rt.relaxed) return;
            if (key) |k| try args[0].check(rt, k);
            return args[1].check(rt, value);
        }

        /// Every entry of `src` against what this Hash is bound with.
        fn checkEntriesOf(self: *const Self, rt: *Runtime, src: *Self) Error!void {
            if (comptime !dispatches or is_set) return;
            const id = self.header.shape().id;
            if (id == .root or id == src.header.shape().id) return;
            var it = src.iterator();
            while (it.next() catch unreachable) |pair| try self.checkEntryTyped(rt, pair.key, pair.value);
        }

        /// Leaves this Hash unbound when an entry of `src` doesn't fit what it is bound with.
        pub fn dropBoundTypeUnlessFits(self: *Self, rt: *const Runtime, src: *Self) void {
            if (comptime !dispatches or is_set) return;
            const id = self.header.shape().id;
            if (id == .root or id == src.header.shape().id) return;
            var buf: [shape.max_bound_types]shape.BoundType = undefined;
            const args = rt.shared.shapes.boundTypes(id, &buf) orelse return;
            if (args.len != 2) return;
            var it = src.iterator();
            while (it.next() catch unreachable) |pair| {
                if (shape.fitsBoundType(rt, pair.key, args[0]) and shape.fitsBoundType(rt, pair.value, args[1])) continue;
                self.header.setShape(self.header.shape().withId(.root));
                return;
            }
        }

        /// Binds this Hash, fresh and of `src`'s class, with what `src` is bound with.
        pub fn inheritBoundType(self: *Self, rt: *const Runtime, src: *const Self) void {
            const node = rt.shared.shapes.at(src.header.shape().id).boundTypesNode();
            if (node == .none) return;
            self.header.setShape(self.header.shape().withId(node));
        }

        pub fn setEntryValueAt(self: *Self, rt: *Runtime, index: usize, val: V) bool {
            const t = self.table.cast(StHash);
            if (index >= t.entries_bound) return false;
            const e = &entries(t)[index];
            if (e.isDeleted()) return false;
            storeSlot(V, rt, Value.fromHeapPtr(t), &e.record, val);
            return true;
        }

        pub fn deleteEntryAt(self: *Self, index: usize) bool {
            const t = self.table.cast(StHash);
            if (index >= t.entries_bound) return false;
            const e = &entries(t)[index];
            if (e.isDeleted()) return false;

            const bins = t.binsPtr();
            var ind = t.hashBin(e.hash);
            var perturb: usize = @intCast(e.hash);
            while (true) {
                const bin = getBin(bins, t.size_ind, ind);
                std.debug.assert(bin != empty_bin);
                if (bin != deleted_bin and bin - entry_base == index) break;
                ind = t.secondaryHash(ind, &perturb);
            }

            setBin(bins, t.size_ind, ind, deleted_bin);
            e.hash = reserved_hash;
            clearSlot(K, &e.key);
            clearSlot(V, &e.record);
            t.num_entries -= 1;
            t.updateRangeForDeleted(index);
            return true;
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
        pub fn init(rt: *Runtime, capacity: usize, class: Value) !Value {
            const scope = rt.newScope();
            defer scope.release();
            // Class is held bc allocCell could fire a GC, which could possibly
            // move the class ref
            const cls = scope.holdRef(class);
            const table = scope.holdRef(try StHash.init(rt, getPower2(capacity), meta));

            const cell = try rt.heap.allocCell(@sizeOf(Self));
            const self: *Self = @ptrCast(cell.ptr);
            self.* = .{ .header = .{ .bits = .{ .layout = if (is_set) .set else .hash }, .class = cls.get() } };
            rt.heap.writeRef(Value.fromHeapPtr(self), &self.table, table.get());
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
            const scope = rt.newScope();
            defer scope.release();
            const hself = scope.hold(Self, Value.fromHeapPtr(self));
            const hkey = scope.holdIf(K, key);
            const ctx = keyCtx(hself, rt);

            // Hashed before any raw table pointer is taken, since it dispatches.
            const h = try doHashRt(ctx, hkey.get());
            var p = Probe.init(hself);
            return tableLookup(&p, ctx, hkey, h);
        }

        fn putPlain(self: *Self, rt: *Runtime, key: K, value: V) !void {
            return putCtx(self, {}, rt, key, value);
        }

        fn putCtx(self: *Self, ctx: Ctx, rt: *Runtime, key: K, value: V) !void {
            const scope = rt.newScope();
            defer scope.release();
            const h = scope.hold(Self, Value.fromHeapPtr(self));
            const k = scope.holdIf(K, key);
            const v = scope.holdIf(V, value);
            const hv = doHashCtx(ctx, key);

            var p = Probe.init(h.ptr());
            tablePut(&p, ctx, rt, k.get(), v.get(), hv) catch |err| switch (err) {
                error.Full => {
                    // Rebuild compacts in place or hands back a new table; only the
                    // latter needs repointing (old handle -> young table) through
                    // the barrier.
                    const rebuilt = try rebuild(h.ptr().table.cast(StHash), rt);
                    if (rebuilt.raw() != h.ptr().table.raw()) {
                        rt.heap.writeRef(h.get(), &h.ptr().table, rebuilt);
                    }
                    // Room now; the same insert cannot report `Full` again.
                    var again = Probe.init(h.ptr());
                    tablePut(&again, ctx, rt, k.get(), v.get(), hv) catch unreachable;
                },
            };
        }

        fn putRt(self: *Self, rt: *Runtime, key: K, value: V) Error!void {
            try self.checkEntry(rt, key, value);
            const scope = rt.newScope();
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
                tablePut(&p, ctx, rt, hkey, hval, h) catch |err| switch (err) {
                    error.Full => {
                        const rebuilt = try rebuild(hself.ptr().table.cast(StHash), rt);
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
            const scope = rt.newScope();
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
        pub fn clear(self: *Self, rt: *Runtime) !void {
            const scope = rt.newScope();
            defer scope.release();
            const h = scope.hold(Self, Value.fromHeapPtr(self));

            const fresh = try StHash.init(rt, minimal_power2, meta);
            // Carried over, not restarted: this counter answers "has the table changed
            // under you", and it has.
            fresh.cast(StHash).rebuilds_num = h.ptr().table.cast(StHash).rebuilds_num + 1;
            rt.heap.writeRef(h.get(), &h.ptr().table, fresh);
        }

        /// Number of live entries.
        pub fn size(self: *Self) usize {
            return self.table.cast(StHash).num_entries;
        }

        /// How many times the underlying table has been rebuilt (grown).
        pub fn rebuilds(self: *Self) usize {
            return self.table.cast(StHash).rebuilds_num;
        }

        /// A new hash of `class` holding `src`'s entries under the hashes they were
        /// stored with. Nothing is rehashed or compared, so it never runs Ruby,
        /// whatever the keys are.
        pub fn copy(rt: *Runtime, src: Value, class: Value) !Value {
            const scope = rt.newScope();
            defer scope.release();
            const from = scope.hold(Self, src);
            const out = scope.hold(Self, try Self.init(rt, from.ptr().size(), class));
            const old = from.ptr().table.cast(StHash);
            const new = out.ptr().table.cast(StHash);
            rebuildWith(new, old, old.entries_start, old.entries_bound);
            new.num_entries = old.num_entries;
            // The stored hashes are identity hashes when this is set.
            if (comptime dispatches) out.ptr().by_identity = from.ptr().by_identity;
            return out.get();
        }

        pub fn initializeCopy(rt: *Runtime, dest_arg: Value, orig_arg: Value) !Value {
            const scope = rt.newScope();
            defer scope.release();
            const dest = scope.hold(Self, dest_arg);
            const orig = scope.hold(Self, orig_arg);
            try dest.ptr().checkEntriesOf(rt, orig.ptr());
            const fresh = scope.holdRef(try StHash.init(rt, getPower2(orig.ptr().size()), meta));
            const old = orig.ptr().table.cast(StHash);
            const new = fresh.get().cast(StHash);
            rebuildWith(new, old, old.entries_start, old.entries_bound);
            new.num_entries = old.num_entries;
            if (comptime dispatches) {
                dest.ptr().by_identity = orig.ptr().by_identity;
                dest.ptr().has_default_proc = orig.ptr().has_default_proc;
            }
            rt.heap.writeRef(dest.get(), &dest.ptr().table, fresh.get());
            if (comptime !is_set) {
                rt.heap.writeRef(dest.get(), &dest.ptr().ifnone, orig.ptr().ifnone);
            }
            return dest.get();
        }

        /// `Hash.allocate`: an empty hash belonging to the class it was handed.
        fn hashAlloc(rt: *Runtime, class: Value) Error!Value {
            return Self.init(rt, 0, class);
        }

        /// `Hash#size`.
        fn hashSize(_: *Runtime, recv: Value) Error!Value {
            return Value.fromInt(@intCast(recv.cast(Self).size()));
        }

        /// `Hash#include?`/`member?`/`key?`/`has_key?`: whether `key` has an entry.
        fn hashIncludes(rt: *Runtime, recv: Value, key: Value) Error!Value {
            return if (try recv.cast(Self).includes(rt, key)) Value.qtrue else Value.qfalse;
        }

        /// `Hash#delete` / `Primitive.rb_hash_delete`
        pub fn primHashDelete(rt: *Runtime, recv: Value, key: Value, not_found: Value) Error!Value {
            if (recv.isFrozen()) return rt.raiseFrozen(recv);
            const scope = rt.newScope();
            defer scope.release();
            const h = scope.hold(Self, recv);
            const nf = scope.holdRef(not_found);
            return (try h.ptr().delete(rt, key)) orelse nf.get();
        }

        /// `Hash#[]`: the value for `key`, or the default on a miss.
        /// `Hash#[]`, which the VM's `hget` runs too.
        pub fn aref(rt: *Runtime, recv: Value, key: Value) Error!Value {
            const scope = rt.newScope();
            defer scope.release();
            const h = scope.hold(Self, recv);
            const k = scope.holdRef(key);

            // `get` dispatches `hash`/`eql?`, so `recv` may have moved by the time the
            // default is needed — read `ifnone` off the handle, not off `recv`.
            if (try h.ptr().get(rt, k.get())) |val| return val;
            if (h.get().realClassOf() != rt.cHash) {
                const default_id = try rt.intern("default");
                return rt.dispatch(default_id, h.get(), &.{k.get()});
            }
            if (h.ptr().has_default_proc) {
                const proc = scope.holdRef(h.ptr().ifnone);
                const call_id = try rt.intern("call");
                return rt.dispatch(call_id, proc.get(), &.{ h.get(), k.get() });
            }
            return h.ptr().ifnone;
        }

        pub fn primHashArefRaw(rt: *Runtime, recv: Value, key: Value, not_found: Value) Error!Value {
            const scope = rt.newScope();
            defer scope.release();
            const h = scope.hold(Self, try expectHash(rt, recv));
            const nf = scope.holdRef(not_found);
            return (try h.ptr().get(rt, key)) orelse nf.get();
        }

        /// `Hash#[]=`, answering with the stored value the way Ruby's assignment does.
        pub fn hashAset(rt: *Runtime, recv: Value, key: Value, value: Value) Error!Value {
            if (recv.isFrozen()) return rt.raiseFrozen(recv);
            const scope = rt.newScope();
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
        pub fn raiseModified(rt: *Runtime) Error {
            return rt.raiseWith(rt.eRuntimeError, "can't add a new key into hash during iteration");
        }

        /// `Hash#keys`, in insertion order. Sized to the whole hash up front, so the fill
        /// allocates nothing and the iterator's raw pointer survives the walk — the same
        /// shape as `setToA`, and the reason `next` cannot fail here.
        fn hashKeys(rt: *Runtime, recv: Value) Error!Value {
            comptime std.debug.assert(!is_set);
            const scope = rt.newScope();
            defer scope.release();
            const held = scope.hold(Self, recv);
            const arr = scope.hold(RArray, try RArray.init(rt, held.ptr().size(), rt.cArray));

            var it = held.ptr().iterator();
            while (it.next() catch unreachable) |pair| {
                arr.ptr().pushPresized(rt.heap, pair.key);
            }
            return arr.get();
        }

        /// `Hash#clear`: empty, and answers with the receiver so calls chain.
        fn hashClear(rt: *Runtime, recv: Value) Error!Value {
            comptime std.debug.assert(!is_set);
            if (recv.isFrozen()) return rt.raiseFrozen(recv);
            const scope = rt.newScope();
            defer scope.release();
            const held = scope.hold(Self, recv);
            try held.ptr().clear(rt);
            return held.get();
        }

        /// `Hash#shift`: the oldest entry as `[key, value]`, removed; `nil` when empty.
        fn hashShift(rt: *Runtime, recv: Value) Error!Value {
            comptime std.debug.assert(!is_set);
            if (recv.isFrozen()) return rt.raiseFrozen(recv);
            const scope = rt.newScope();
            defer scope.release();
            const held = scope.hold(Self, recv);
            const pair = held.ptr().shift() orelse return Value.qnil;

            // Held across the allocation below: the entry is gone, so this pair may be
            // the only reference to either half.
            const k = scope.holdRef(pair.key);
            const v = scope.holdRef(pair.value);
            const arr = try RArray.init(rt, 2, rt.cArray);
            arr.cast(RArray).pushPresized(rt.heap, k.get());
            arr.cast(RArray).pushPresized(rt.heap, v.get());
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
            try rt.defineFrozenMethod(rt.cHash, "size", hashSize);
            try rt.defineFrozenMethod(rt.cHash, "[]", aref);
            try rt.defineFrozenMethod(rt.cHash, "[]=", hashAset);
            try rt.defineFrozenMethod(rt.cHash, "include?", hashIncludes);
            try rt.defineFrozenMethod(rt.cHash, "keys", hashKeys);
            try rt.defineFrozenMethod(rt.cHash, "clear", hashClear);
            try rt.defineFrozenMethod(rt.cHash, "shift", hashShift);
            try rt.defineFrozenMethod(rt.cHash, "compare_by_identity", hashCompareById);
            try rt.defineFrozenMethod(rt.cHash, "compare_by_identity?", hashComparesById);
        }

        /// `initialize`'s `Set` half. `Set#each`, `#to_s` and `#inspect` need a block or
        /// a loop, so they are in `builtin/set.rb` instead.
        fn initializeSet(rt: *Runtime) !void {
            comptime std.debug.assert(Self == RSet);
            try rt.defineAllocFunc(rt.cSet, hashAlloc);
            try rt.defineFrozenMethod(rt.cSet, "add", setAdd);
            try rt.defineFrozenMethod(rt.cSet, "add?", setAddP);
            try rt.defineFrozenMethod(rt.cSet, "include?", hashIncludes);
            try rt.defineFrozenMethod(rt.cSet, "delete", setDelete);
            try rt.defineFrozenMethod(rt.cSet, "delete?", setDeleteP);
            try rt.defineFrozenMethod(rt.cSet, "size", hashSize);
            try rt.defineFrozenMethod(rt.cSet, "empty?", setEmpty);
            try rt.defineFrozenMethod(rt.cSet, "clear", setClear);
            try rt.defineFrozenMethod(rt.cSet, "to_a", setToA);
            try rt.defineFrozenMethod(rt.cSet, "compare_by_identity", hashCompareById);
            try rt.defineFrozenMethod(rt.cSet, "compare_by_identity?", hashComparesById);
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

            const scope = rt.newScope();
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
            const scope = rt.newScope();
            defer scope.release();
            const s = scope.hold(Self, recv);
            try s.ptr().put(rt, item, {});
            return s.get();
        }

        /// `Set#add?`: the set, or `nil` when the element was already a member.
        fn setAddP(rt: *Runtime, recv: Value, item: Value) Error!Value {
            comptime std.debug.assert(is_set);
            if (recv.isFrozen()) return rt.raiseFrozen(recv);
            const scope = rt.newScope();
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
            const scope = rt.newScope();
            defer scope.release();
            const s = scope.hold(Self, recv);
            _ = try s.ptr().delete(rt, item);
            return s.get();
        }

        /// `Set#delete?`: the set, or `nil` when the element was not a member.
        fn setDeleteP(rt: *Runtime, recv: Value, item: Value) Error!Value {
            comptime std.debug.assert(is_set);
            if (recv.isFrozen()) return rt.raiseFrozen(recv);
            const scope = rt.newScope();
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
            const scope = rt.newScope();
            defer scope.release();
            const s = scope.hold(Self, recv);
            try s.ptr().clear(rt);
            return s.get();
        }

        /// `Set#to_a`, in insertion order — which is also what `Set#each` yields, since
        /// `builtin/set.rb` walks this.
        fn setToA(rt: *Runtime, recv: Value) Error!Value {
            comptime std.debug.assert(is_set);
            const scope = rt.newScope();
            defer scope.release();
            const s = scope.hold(Self, recv);
            // Sized to the whole set, so the fill below pushes into spare capacity.
            // Nothing in the loop allocates — `ArrayBuffer.push` only stores, through a
            // barrier that cannot collect — which is what lets the iterator's raw
            // pointer survive the walk.
            const arr = scope.hold(RArray, try RArray.init(rt, s.ptr().size(), rt.cArray));

            var it = s.ptr().iterator();
            while (it.next() catch unreachable) |pair| {
                arr.ptr().pushPresized(rt.heap, pair.key);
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
        fn tablePut(p: *Probe, ctx: Ctx, rt: *Runtime, key: KeyArg, value: ValArg, h: u64) PutErr!void {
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
                        var k_to_store = keyOf(key);
                        if (comptime dispatches and !is_set) {
                            if (!ctx.by_identity and k_to_store.isString() and !k_to_store.isFrozen()) {
                                if (k_to_store.classOf() == rt.cString and k_to_store.header().shape().id == .root) {
                                    k_to_store = try RString.initFrozenFrom(rt, k_to_store, rt.cString);
                                    if (p.reload()) continue :restart;
                                } else {
                                    const scope = rt.newScope();
                                    defer scope.release();
                                    const dup_id = try rt.intern("dup");
                                    const duped = scope.holdRef(try rt.dispatch(dup_id, keyOf(key), &.{}));
                                    const freeze_id = try rt.intern("freeze");
                                    _ = try rt.dispatch(freeze_id, duped.get(), &.{});
                                    k_to_store = duped.get();
                                    if (p.reload()) continue :restart;
                                    // `dup` or `freeze` may have mutated the hash without rebuilding it.
                                    if (getBin(p.bins, p.t.size_ind, ind) != empty_bin or p.t.entries_bound == p.t.allocatedEntries()) {
                                        continue :restart;
                                    }
                                }
                            }
                        }
                        const ei = p.t.entries_bound;
                        const e = &p.es[ei];
                        // A live entry carrying the stamp would read as a tombstone.
                        std.debug.assert(h != reserved_hash);
                        e.hash = h;
                        const table = Value.fromHeapPtr(p.t);
                        storeSlot(K, rt, table, &e.key, k_to_store);
                        storeSlot(V, rt, table, &e.record, valOf(value));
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
                                    storeSlot(V, rt, table, &p.es[ei].record, valOf(value));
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
        fn rebuild(t: *StHash, rt: *Runtime) !Value {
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

            const scope = rt.newScope();
            defer scope.release();
            const held = scope.hold(StHash, Value.fromHeapPtr(t));

            const new_val = try StHash.init(rt, getPower2((2 * live) -| 1), meta);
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

pub fn primKwsplatMerge(rt: *Runtime, dst_arg: Value, src_arg: Value) Error!Value {
    if (!src_arg.isHash()) {
        return rt.raiseWith(rt.eNotImplementedError, "`**` on a non-Hash is not supported yet");
    }
    const scope = rt.newScope();
    defer scope.release();
    const dst = scope.hold(RHash, dst_arg);
    const src = scope.hold(RHash, src_arg);

    // Sized for both sides before either is walked, so no insert below can grow the
    // table and move the entries a walk is reading.
    const out = scope.hold(RHash, try RHash.init(rt, dst.ptr().size() + src.ptr().size(), rt.cHash));
    const sized = out.ptr().rebuilds();
    for ([_]*RHash{ dst.ptr(), src.ptr() }) |from| {
        var it = from.iterator();
        // Neither side is modified here, so the walk cannot see a modification.
        while (it.next() catch unreachable) |pair| {
            if (!pair.key.isSymbol()) {
                return rt.raiseWith(rt.eNotImplementedError, "a non-Symbol key in `**` is not supported yet");
            }
            try out.ptr().put(rt, pair.key, pair.value);
        }
    }
    // A rebuild here would have moved `from` out from under the walk above.
    std.debug.assert(out.ptr().rebuilds() == sized);
    return out.get();
}

pub fn primHashGetDefault(rt: *Runtime, recv: Value, proc_p: Value) Error!Value {
    const h = (try expectHash(rt, recv)).cast(RHash);
    if (proc_p.isTruthy()) {
        return if (h.has_default_proc) h.ifnone else Value.qnil;
    }
    return if (h.has_default_proc) Value.qnil else h.ifnone;
}

pub fn primHashSetDefault(rt: *Runtime, recv: Value, val: Value, is_proc: Value) Error!Value {
    const h_val = try expectHash(rt, recv);
    if (h_val.isFrozen()) return rt.raiseFrozen(h_val);
    const h = h_val.cast(RHash);
    // nil is "no default", whatever the values are bound with.
    if (!is_proc.isTruthy() and !val.isNil()) try h.checkValue(rt, val);
    h.has_default_proc = is_proc.isTruthy();
    rt.heap.writeRef(h_val, &h.ifnone, val);
    return val;
}

pub fn primHashDup(rt: *Runtime, h: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const src = scope.holdRef(h);
    const out = scope.holdRef(try RHash.copy(rt, src.get(), src.get().realClassOf()));
    out.get().cast(RHash).inheritBoundType(rt, src.get().cast(RHash));
    out.get().cast(RHash).has_default_proc = src.get().cast(RHash).has_default_proc;
    rt.heap.writeRef(out.get(), &out.get().cast(RHash).ifnone, src.get().cast(RHash).ifnone);
    return out.get();
}

pub fn primHashDropTypeUnlessFits(rt: *Runtime, h: Value, other: Value) Error!Value {
    (try expectHash(rt, h)).cast(RHash).dropBoundTypeUnlessFits(rt, (try expectHash(rt, other)).cast(RHash));
    return h;
}

pub fn primHashRehash(rt: *Runtime, recv: Value) Error!Value {
    const h = try expectHash(rt, recv);
    if (h.isFrozen()) return rt.raiseFrozen(h);
    const scope = rt.newScope();
    defer scope.release();
    const held = scope.hold(RHash, h);
    const n = held.ptr().size();
    if (n == 0) return held.get();

    const pairs = scope.hold(RArray, try RArray.init(rt, n * 2, rt.cArray));
    var it = held.ptr().iterator();
    while (it.next() catch unreachable) |pair| {
        pairs.ptr().pushPresized(rt.heap, pair.key);
        pairs.ptr().pushPresized(rt.heap, pair.value);
    }

    const fresh = try StHash.init(rt, getPower2(n), RHash.meta);
    fresh.cast(StHash).rebuilds_num = held.ptr().table.cast(StHash).rebuilds_num + 1;
    rt.heap.writeRef(held.get(), &held.ptr().table, fresh);

    var i: usize = 0;
    while (i < pairs.ptr().len()) : (i += 2) {
        const k = scope.holdRef(pairs.ptr().slice()[i]);
        const v = scope.holdRef(pairs.ptr().slice()[i + 1]);
        try held.ptr().put(rt, k.get(), v.get());
    }
    return held.get();
}

pub fn primHashInitializeCopy(rt: *Runtime, dest_arg: Value, orig_arg: Value) Error!Value {
    if (dest_arg.isHeapObject() and dest_arg.header().bits.layout == .set and
        orig_arg.isHeapObject() and orig_arg.header().bits.layout == .set)
    {
        if (dest_arg == orig_arg) return dest_arg;
        if (dest_arg.isFrozen()) return rt.raiseFrozen(dest_arg);
        return RSet.initializeCopy(rt, dest_arg, orig_arg);
    }
    const d = try expectHash(rt, dest_arg);
    const o = try expectHash(rt, orig_arg);
    if (d == o) return dest_arg;
    if (dest_arg.isFrozen()) return rt.raiseFrozen(dest_arg);
    return RHash.initializeCopy(rt, d, o);
}

/// `Primitive.rb_forward_split_kw(rest, ci)`: the keywords a call to a `...` method
/// passed, taken off the end of its gathered `rest` into a fresh Hash. `ci` is the
/// caller's CallInfo, which names them.
pub fn primForwardSplitKw(rt: *Runtime, rest_arg: Value, ci: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const rest = scope.hold(RArray, rest_arg);
    if (CallInfo.fromValue(ci).flags.has_kwsplat) {
        const h = rest.ptr().pop();
        if (!h.isHash()) return RHash.init(rt, 0, rt.cHash);
        return RHash.copy(rt, h, rt.cHash);
    }
    // The names live in `ci`'s cell, which the allocations below can move.
    const site = scope.holdRef(ci);
    const n = CallInfo.kwNamesOf(ci).len;
    const out = scope.hold(RHash, try RHash.init(rt, n, rt.cHash));
    const first = rest.ptr().len() - n;
    for (0..n) |j| {
        const name = CallInfo.kwNamesOf(site.get())[j];
        try out.ptr().put(rt, Value.fromSymbolId(name), rest.ptr().slice()[first + j]);
    }
    for (0..n) |_| _ = rest.ptr().pop();
    return out.get();
}

pub fn primCollidingKeys(rt: *Runtime, hash_arg: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const h = scope.hold(RHash, try expectHash(rt, hash_arg));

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
    const arr = try RArray.init(rt, 2, rt.cArray);
    arr.cast(RArray).pushPresized(rt.heap, pair[0]);
    arr.cast(RArray).pushPresized(rt.heap, pair[1]);
    return arr;
}

pub fn primHomeBin(rt: *Runtime, hash_arg: Value, key: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const h = scope.hold(RHash, try expectHash(rt, hash_arg));
    const k = scope.holdRef(key);
    const bits = try RHash.doHash(h.ptr().keyCtxOf(rt), k.get());
    return Value.fromInt(@intCast(h.ptr().table.cast(StHash).hashBin(bits)));
}

pub fn primHashEntryBound(rt: *Runtime, hash_arg: Value) Error!Value {
    const h = try expectHash(rt, hash_arg);
    return Value.fromInt(@intCast(h.cast(RHash).entryBound()));
}

pub fn primHashRebuilds(rt: *Runtime, hash_arg: Value) Error!Value {
    const h = try expectHash(rt, hash_arg);
    return Value.fromInt(@intCast(h.cast(RHash).rebuilds()));
}

pub fn primHashEntryNext(rt: *Runtime, hash_arg: Value, index: Value, bound: Value, rebuilds: Value) Error!Value {
    const h = try expectHash(rt, hash_arg);
    const at = h.cast(RHash).nextLiveEntry(
        try walkState(rt, index),
        try walkState(rt, bound),
        try walkState(rt, rebuilds),
    ) catch return RHash.raiseModified(rt);
    return if (at) |i| Value.fromInt(@intCast(i)) else Value.qnil;
}

pub fn primHashEntryKey(rt: *Runtime, hash_arg: Value, index: Value) Error!Value {
    return (try liveEntry(rt, hash_arg, index)).key;
}

pub fn primHashEntryValue(rt: *Runtime, hash_arg: Value, index: Value) Error!Value {
    return (try liveEntry(rt, hash_arg, index)).value;
}

pub fn primHashEntrySetValue(rt: *Runtime, hash_arg: Value, index: Value, val: Value) Error!Value {
    const h = try expectHash(rt, hash_arg);
    if (h.isFrozen()) return rt.raiseFrozen(h);
    const i = try walkState(rt, index);
    try h.cast(RHash).checkValue(rt, val);
    if (!h.cast(RHash).setEntryValueAt(rt, i, val)) {
        return rt.raisef(rt.eRuntimeError, "hash entry {d} is not live", .{i});
    }
    return val;
}

pub fn primHashEntryDelete(rt: *Runtime, hash_arg: Value, index: Value) Error!Value {
    const h = try expectHash(rt, hash_arg);
    if (h.isFrozen()) return rt.raiseFrozen(h);
    const i = try walkState(rt, index);
    if (!h.cast(RHash).deleteEntryAt(i)) {
        return rt.raisef(rt.eRuntimeError, "hash entry {d} is not live", .{i});
    }
    return Value.qnil;
}

fn liveEntry(rt: *Runtime, hash_arg: Value, index: Value) Error!RHash.Pair {
    const h = try expectHash(rt, hash_arg);
    const i = try walkState(rt, index);
    // Unreachable from `each`, which asks only for an index `primHashEntryNext` just
    // answered with and runs nothing in between. A raise rather than a read past the
    // entry array, because the alternative to a wrong index here is heap corruption.
    return h.cast(RHash).entryAt(i) orelse
        rt.raisef(rt.eRuntimeError, "hash entry {d} is not live", .{i});
}

fn walkState(rt: *Runtime, v: Value) Error!usize {
    if (!v.isFixnum() or v.toInt() < 0) {
        return rt.raiseWith(rt.eRuntimeError, "hash walk state must be a non-negative Integer");
    }
    return @intCast(v.toInt());
}

fn expectHash(rt: *Runtime, v: Value) Error!Value {
    if (!v.isHash()) return rt.raisef(rt.eTypeError, "expected a Hash, got {s}", .{rt.nameOfClassOf(v)});
    return v;
}

/// `[live, deleted]` — how many bins hold an entry vs a tombstone. A reused bin and a
/// fresh one look identical to a caller, so bin reuse (rather than a lengthening probe
/// chain) can only be checked by counting.
pub fn primBinCounts(rt: *Runtime, hash_arg: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const h = scope.hold(RHash, try expectHash(rt, hash_arg));

    // Counted before the allocation below, off the raw table pointer.
    const t = h.ptr().table.cast(StHash);
    var live: i64 = 0;
    var deleted: i64 = 0;
    var i: usize = 0;
    while (i < (@as(usize, 1) << @intCast(t.bin_power))) : (i += 1) {
        switch (getBin(t.binsPtr(), t.size_ind, i)) {
            empty_bin => {},
            deleted_bin => deleted += 1,
            else => live += 1,
        }
    }

    const arr = try RArray.init(rt, 2, rt.cArray);
    arr.cast(RArray).pushPresized(rt.heap, Value.fromInt(live));
    arr.cast(RArray).pushPresized(rt.heap, Value.fromInt(deleted));
    return arr;
}

/// The bin hash `ObjectKeyOps` computes on its fast path for `key`, as the Integer that
/// `key.hash` returns — so a test can check the shortcut has not drifted from the method.
pub fn primHashShortcut(rt: *Runtime, key: Value) Error!Value {
    const bits = try ObjectKeyOps.hash(.{ .rt = rt, .by_identity = false }, key);
    return Value.fromInt(@bitCast(bits));
}

test "a frozen hash raises FrozenError from every mutator" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const aset = try vm.expectRaises(mem, vm.eFrozenError(),
        \\ h = { 1 => 2 }
        \\ h.freeze
        \\ h[3] = 4
    );
    try testing.expectEqualStrings("can't modify frozen Hash", aset.getMessage().?.slice());

    // `compare_by_identity` counts as a mutation: it rehashes the table, so a frozen
    // hash refuses it the same way CRuby does.
    const rehash = try vm.expectRaises(mem, vm.eFrozenError(),
        \\ h = { 1 => 2 }
        \\ h.freeze
        \\ h.compare_by_identity
    );
    try testing.expectEqualStrings("can't modify frozen Hash", rehash.getMessage().?.slice());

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
    const vm = try Process.init(mem);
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
inline fn storeSlot(comptime T: type, rt: *Runtime, owner: Value, slot: *T, value: T) void {
    if (comptime T == Value) {
        rt.heap.writeRef(owner, slot, value);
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
    fn init(rt: *Runtime, power: usize, meta: Meta) !Value {
        const f = features[power];
        const cell = try rt.heap.allocCell(cellSizeFor(power, meta.entry_size));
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
const Process = @import("process.zig").Process;
const expectInts = @import("array.zig").expectInts;

test "hash: the default value is a slot the collector follows" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ s = "fallback"
        \\ [{}, Hash.new(s), s]
    )).cast(RArray);

    // Every slot the collector is handed, so the assertions below can name them.
    const Collect = struct {
        seen: [8]Value = undefined,
        n: usize = 0,
        fn f(c: *@This(), slot: *Value) void {
            std.debug.assert(slot.isHeapObject());
            c.seen[c.n] = slot.*;
            c.n += 1;
        }
        fn has(c: *const @This(), v: Value) bool {
            return std.mem.indexOfScalar(Value, c.seen[0..c.n], v) != null;
        }
    };

    // Class and table, and nothing else: `nil` is not a heap object, so an undefaulted
    // hash has no third reference.
    var plain: Collect = .{};
    object.forEachReference(try out.get(0), &plain, Collect.f);
    try testing.expectEqual(2, plain.n);

    // A heap default is a third. Without this the collector reclaims the only thing
    // keeping a `Hash.new(SomeObject.new)` default alive.
    var defaulted: Collect = .{};
    object.forEachReference(try out.get(1), &defaulted, Collect.f);
    try testing.expectEqual(3, defaulted.n);
    try testing.expect(defaulted.has(try out.get(2)));
}

test "hash put/get: insert, update, miss, and rebuild" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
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
        Value.fromInt(100), Value.qnil,         Value.fromInt(1),
        Value.fromInt(200), Value.qnil,         Value.qnil,
        Value.fromInt(1),   Value.fromInt(111), Value.fromInt(2),
    };
    for (want, 0..) |w, i| try testing.expectEqual(w, try ary.get(@intCast(i)));
}

test "hash delete: a tombstone does not cut a probe chain short" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Two keys sharing a home bin, so `b` chains off `a`. Deleting `a` leaves a
    // tombstone in that chain; reinserting `a` must reuse the tombstoned bin rather
    // than take a fresh one — otherwise the chain grows by one for good, and every
    // future probe of it pays for the delete. Reuse is invisible to behaviour, so the
    // bin counts are the only witness: reuse reads [2, 0], a lengthened chain [2, 1].
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ h = {}
        \\ keys = RubyVM::TestSupport.colliding_keys(h)
        \\ same_home = RubyVM::TestSupport.home_bin(h, keys[0]) == RubyVM::TestSupport.home_bin(h, keys[1])
        \\ h[keys[0]] = 10
        \\ h[keys[1]] = 20
        \\ after_insert = RubyVM::TestSupport.bin_counts(h)
        \\ h.delete(keys[0])
        \\ after_delete = RubyVM::TestSupport.bin_counts(h)
        \\ h[keys[0]] = 11
        \\ after_reinsert = RubyVM::TestSupport.bin_counts(h)
        \\ same_home &&
        \\   after_insert[0] == 2 && after_insert[1] == 0 &&
        \\   after_delete[0] == 1 && after_delete[1] == 1 &&
        \\   after_reinsert[0] == 2 && after_reinsert[1] == 0 &&
        \\   h[keys[0]] == 11 && h[keys[1]] == 20
    ));
}

test "hash delete: entries_start walks off the dead prefix, entries_bound holds still" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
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

test "hash delete: rebuild shrinks a table that deletion hollowed out" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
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

test "hash clear: empties the hash, debris and all, and it still works" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A grown table with a tombstone left in it is the interesting input: `clear` has
    // to shed both, leaving an empty hash that misses every old key and still answers
    // `shift`/`delete`.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ h = {}
        \\ i = 0
        \\ while i < 40
        \\   h[i] = i * 10
        \\   i = i + 1
        \\ end
        \\ h.delete(5)
        \\ h.clear
        \\ h.size == 0 && h[0].nil? && h[39].nil? && h.shift.nil? && h.delete(1).nil?
    ));
}

test "hash clear: the hash stops referring to what it held" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // From the outside, dropping everything it held just looks like an empty hash; the
    // old table cell going unreferenced is the collector's business, not observable.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ h = {}
        \\ i = 0
        \\ while i < 6
        \\   h[i] = i * 10
        \\   i = i + 1
        \\ end
        \\ h.clear
        \\ h.size == 0 && h[0].nil?
    ));
}

test "hash clear: the table is reusable and starts its order over" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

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
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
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

    const ex = try vm.expectRaises(mem, vm.eRuntimeError(), build ++
        \\ h.each { |k, v| h[2] = 2 }
    );
    try testing.expectEqualStrings("can't add a new key into hash during iteration", ex.getMessage().?.slice());
}

test "hash iterate: an insert that rebuilds is refused" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Filling the table to exactly four means the insert inside `each` has to grow it,
    // swapping the cell out from under the walk — the case st.c recovers from by
    // re-finding its key, and the one Ruby refuses outright.
    const ex = try vm.expectRaises(mem, vm.eRuntimeError(),
        \\ h = {}
        \\ i = 0
        \\ while i < 4
        \\   h[i] = i
        \\   i = i + 1
        \\ end
        \\ h.each { |k, v| h[4] = 4 }
    );
    try testing.expectEqualStrings("can't add a new key into hash during iteration", ex.getMessage().?.slice());
}

test "hash iterate: clearing mid-walk is refused" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Ruby allows `clear` during `each`, because it clears by deleting entry by entry
    // when a walk is live. Ours swaps the table, so it has to be refused until
    // something above knows to do the same.
    const ex = try vm.expectRaises(mem, vm.eRuntimeError(),
        \\ h = {}
        \\ i = 0
        \\ while i < 8
        \\   h[i] = i
        \\   i = i + 1
        \\ end
        \\ h.each { |k, v| h.clear }
    );
    try testing.expectEqualStrings("can't add a new key into hash during iteration", ex.getMessage().?.slice());
}

test "hash shift: finds the bin of an entry that is not in its home bin" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Both keys share a home bin, so `b` lands one step down the chain. Deleting and
    // reinserting `a` parks `a` back in the home bin (via bin reuse), leaving `b` off
    // its own home bin and reachable only by probing past `a`. `shift` then has to
    // re-probe to find `b`, the oldest survivor: anything that assumed the first bin on
    // the path is the right one would tombstone `a` and lose `b`. The observable proof
    // is the shift order — `b` before `a` — with both still resolving in between.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ h = {}
        \\ keys = RubyVM::TestSupport.colliding_keys(h)
        \\ same_home = RubyVM::TestSupport.home_bin(h, keys[0]) == RubyVM::TestSupport.home_bin(h, keys[1])
        \\ h[keys[0]] = 10
        \\ h[keys[1]] = 20
        \\ h.delete(keys[0])
        \\ h[keys[0]] = 11
        \\ first = h.shift
        \\ mid_size = h.size
        \\ a_still_there = h[keys[0]] == 11
        \\ b_shifted_out = h[keys[1]].nil?
        \\ second = h.shift
        \\ same_home &&
        \\   first[0] == keys[1] && first[1] == 20 &&
        \\   mid_size == 1 && a_still_there && b_shifted_out &&
        \\   second[0] == keys[0] && second[1] == 11 &&
        \\   h.shift.nil?
    ));
}

// --- the Ruby `Hash` class ---
//
// Driven through a `Context` and real Ruby source, so a test reaches `hashAlloc` and
// `hashInitialize` by the path a compiled `Hash.new` takes. Where an assertion has no
// Ruby spelling — bin reuse, a key sitting off its home bin — `RubyVM::TestSupport`
// exposes just enough of the table (`bin_counts`, `home_bin`, `colliding_keys`) to
// check it from Ruby.

test "Hash: Enumerable runs over the pairs, and select and reject stay Hashes" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\h = {a: 1, b: 2}
        \\h.is_a?(Enumerable) &&
        \\  h.to_a == [[:a, 1], [:b, 2]] &&
        \\  h.map { |k, v| v * 2 } == [2, 4] &&
        \\  h.find { |k, v| v == 2 } == [:b, 2] &&
        \\  h.include?(:a) && !h.include?([:a, 1])
    ));

    // CRuby hands these blocks the pair as two values, so one parameter is the key.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\h = Hash.new(5).compare_by_identity
        \\h["x"] = 1
        \\h["y"] = 2
        \\s = h.select { |k| k == "x" }
        \\r = h.reject { |k, v| v == 1 }
        \\s.is_a?(Hash) && s.keys == ["x"] && s.compare_by_identity? && s.default.nil? &&
        \\  r.keys == ["y"] && h.filter { |k, v| v > 1 }.keys == ["y"]
    ));
}

test "Hash is bound as a top-level constant naming the class RHash allocates" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A literal reaches the class through `rt.cHash` and Ruby source through the
    // constant; the two must name one object.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "x = {}; x.class.equal?(Hash)"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "Hash.new.class.equal?(Hash)"));

    const h = try vm.newHash(0);
    try testing.expectEqual(vm.cHash(), h.classOf());
}

test "Hash.new makes a working empty hash" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A `Hash`, empty out of the allocator, and usable straight away — it already has
    // a table, so the first insert has no absent slot to trip on.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ h = Hash.new
        \\ was_empty = h.size == 0
        \\ h[1] = 2
        \\ h.class.equal?(Hash) && was_empty && h.size == 1 && h[1] == 2
    ));
}

test "Hash#initialize keeps the default value it is given" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // No argument leaves the default nil, which is what a miss answers with in Ruby.
    try testing.expectEqual(Value.qnil, try vm.evalString(mem, "Hash.new.default"));
    try testing.expectEqual(Value.fromInt(7), try vm.evalString(mem, "Hash.new(7).default"));
    // A heap default is what the write barrier is for; it round-trips too.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\Hash.new("fallback").default == "fallback"
    ));
}

test "Hash#initialize rejects more arguments than it takes" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Arity -1, so `dispatch` waves it through and the method counts for itself.
    const ex = try vm.expectRaises(mem, vm.eArgumentError(), "Hash.new(1, 2)");
    try testing.expectEqualStrings("wrong number of arguments (given 2, expected 0..1)", ex.getMessage().?.slice());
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

test "SymbolKeyOps: ids hash and compare by value, off a bare symbol table" {
    const mem = testing.allocator;
    var syms: SymbolTable = .{};
    defer syms.deinit(mem);

    const a = try syms.intern(mem, "alpha");
    const b = try syms.intern(mem, "beta");

    // The whole policy `SymbolIdHash` layers over the generic table: an id hashes the
    // same every time and compares equal only to itself. The table's own mechanics
    // (grow, rebuild, shift, delete) are covered through `RHash`, and its live use of a
    // non-reference key type is exercised by the runtime's own symbol-keyed tables.
    try testing.expectEqual(SymbolKeyOps.hash(&syms, a), SymbolKeyOps.hash(&syms, a));
    try testing.expect(SymbolKeyOps.eql(&syms, a, a));
    try testing.expect(!SymbolKeyOps.eql(&syms, a, b));
}

// --- `ObjectKeyOps`: keys compared the way Ruby compares them ---

test "ObjectKeyOps: a shortcut answers the same number the Ruby method would" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The invariant behind every shortcut: which path a key takes must not change the
    // number it hashes to. Checked against `#hash` directly, because no key reaches the
    // table both ways today — a shortcut that drifted would go unnoticed until one
    // could. Strings and immediates alike, since each has its own fast path.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ ks = ["abc", "", 1234, -1, nil, true, false, :sym]
        \\ ok = true
        \\ i = 0
        \\ while i < ks.length
        \\   k = ks[i]
        \\   ok = ok && (RubyVM::TestSupport.hash_shortcut(k) == k.hash)
        \\   i = i + 1
        \\ end
        \\ ok
    ));
}

test "RHash: two distinct strings with the same bytes are one key" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const ret = try vm.evalString(mem, "x = { 1 => 42 }; [x.delete(2), x.delete(1)]");
    const ary = ret.cast(RArray);

    try testing.expectEqual(Value.qnil, ary.get(0));
    try testing.expectEqual(Value.fromInt(42), ary.get(1));
}

test "Hash#delete raises on a frozen hash even when the key is absent" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const ex = try vm.expectRaises(mem, vm.eFrozenError(), "x = {}.freeze; x.delete(1)");
    try testing.expectEqualStrings("can't modify frozen Hash", ex.getMessage().?.slice());
}

test "Hash#compare_by_identity: content-equal strings become distinct keys, and it rehashes" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem, "h = {}; h[7] = 70; h.compare_by_identity; h[7]");
    try testing.expectEqual(Value.fromInt(70), v);

    const size = try vm.evalString(mem, "h = {}; h[7] = 70; h.compare_by_identity; h[7] = 77; h.size");
    try testing.expectEqual(Value.fromInt(1), size); // a rebind, not a second key
}

test "Set: we can make one" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.fromInt(0), try vm.evalString(mem, "s = Set.new; s.length"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "Set.new.empty?"));
}

test "Set: adding dedupes, and answers with the set so calls chain" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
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
        \\s << "x".dup
        \\s << "x".dup
        \\s.length
    ));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "Set.new.compare_by_identity?"));
}

test "`Hash#each` packs the pair unless the block wants both halves" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // CRuby yields one `[key, value]` unless the block wants more than one value, in
    // which case it yields the two separately: `each_pair_i` and `each_pair_i_fast`,
    // split on `min > 1`. Every shape below is folded to digits so both what bound
    // and how much of it shows in one number.
    const out = try vm.evalString(mem,
        \\h = {1 => 2}
        \\out = []
        \\h.each { |k, v| out << k * 10 + v }
        \\h.each { |x| out << x.length * 100 + x[0] * 10 + x[1] }
        \\h.each { |*a| out << a.length * 100 + a[0][0] * 10 + a[0][1] }
        \\h.each { |k, *r| out << k * 100 + r.length * 10 + r[0] }
        \\h.each { |k, v, w| out << k * 100 + v * 10 + (w.nil? ? 9 : 0) }
        \\out
    );

    // `|k, v|` takes the pair apart; `|x|` and `|*a|` get it whole, one as the pair
    // and one as a single-element gather; `|k, *r|` comes back apart through the
    // auto-splat, and a third parameter binds nil.
    try expectInts(&.{ 12, 212, 112, 112, 129 }, out);
}

test "`Hash#each` allocates a pair only for the block shapes that need one" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // What the block-arity branch in `builtin/hash.rb` is for. Compiling the source
    // and building the hash both allocate, so neither delta means anything on its
    // own — only the difference between the two block shapes, which cancels
    // everything the two runs share.
    const S = struct {
        fn allocsFor(p: *Process, m: std.mem.Allocator, comptime block: []const u8) !u64 {
            const src =
                \\h = {}
                \\i = 0
                \\while i <
            ;
            const tail = "\nh[i] = i\ni = i.succ\nend\nh.each " ++ block;

            const before = p.allocationCount();
            _ = try p.evalString(m, src ++ " 1" ++ tail);
            const one = p.allocationCount() - before;

            const before_many = p.allocationCount();
            _ = try p.evalString(m, src ++ " 21" ++ tail);
            return (p.allocationCount() - before_many) - one;
        }
    };

    const both = try S.allocsFor(vm, mem, "{ |k, v| }");
    const packed_pair = try S.allocsFor(vm, mem, "{ |x| }");

    // Twenty more entries, and forty more cells: one `[key, value]` each, which is
    // an `RArray` plus the `ArrayBuffer` holding the two halves.
    try testing.expectEqual(@as(u64, 40), packed_pair - both);
}

test "the `Hash#each` cursor refuses an index that names no live entry" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Unreachable from `each`, which only ever asks for the index it was just handed.
    // The guard is here because the alternative to raising is a read past the entry
    // array — so it gets a test even though no Ruby can reach it.
    const gone = try vm.expectRaises(mem, vm.eRuntimeError(),
        \\h = { 1 => 2 }
        \\RubyVM::TestSupport.hash_entry_key(h, 9)
    );
    try testing.expectEqualStrings("hash entry 9 is not live", gone.getMessage().?.slice());

    const negative = try vm.expectRaises(mem, vm.eRuntimeError(),
        \\h = { 1 => 2 }
        \\RubyVM::TestSupport.hash_entry_key(h, -1)
    );
    try testing.expectEqualStrings(
        "hash walk state must be a non-negative Integer",
        negative.getMessage().?.slice(),
    );
}

test "Hash#merge!: a present key is overwritten in place, a new one lands at the end" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `merge!` answers with the receiver, and `update` is the same method.
    const ret = try vm.evalString(mem,
        \\h = { :a => 1, :b => 2 }
        \\same = h.merge!({ :b => 3, :c => 4 }).equal?(h)
        \\h.update({ :a => 9 })
        \\[h[:a], h[:b], h[:c], same ? 1 : 0]
    );

    try expectInts(&.{ 9, 3, 4, 1 }, ret);

    // An overwrite keeps the key where it was; only `:c` was appended.
    const keys = try vm.evalString(mem, "h = { 1 => 0, 2 => 0 }; h.merge!({ 1 => 0, 3 => 0 }); h.keys");
    try expectInts(&.{ 1, 2, 3 }, keys);
}

test "Hash#merge!: the block resolves collisions only, across every hash in turn" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Each hash is folded in before the next, so `:a` reaches the block twice and
    // sees the running total, while `:c` is new and never reaches it at all.
    const ret = try vm.evalString(mem,
        \\h = { :a => 1, :b => 2 }
        \\h.merge!({ :a => 10 }, { :a => 100, :c => 5 }) { |_, old, new| old + new }
        \\[h[:a], h[:b], h[:c]]
    );

    try expectInts(&.{ 111, 2, 5 }, ret);
}

test "Hash#merge!: a frozen receiver raises before the arguments are looked at" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Nothing is copied in here, so only the up-front check can raise.
    const ex = try vm.expectRaises(mem, vm.eFrozenError(), "{}.freeze.merge!");
    try testing.expectEqualStrings("can't modify frozen Hash", ex.getMessage().?.slice());
}

test "Hash#merge!: an argument that is not a hash goes through to_hash" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.fromInt(9), try vm.evalString(mem,
        \\class Convertible
        \\  def to_hash; { :z => 9 }; end
        \\end
        \\{}.merge!(Convertible.new)[:z]
    ));

    const bad = try vm.expectRaises(mem, vm.eTypeError(), "{}.merge!(1)");
    try testing.expectEqualStrings("no implicit conversion of Integer into Hash", bad.getMessage().?.slice());

    const mismatch = try vm.expectRaises(mem, vm.eTypeError(),
        \\class Liar
        \\  def to_hash; 42; end
        \\end
        \\{}.merge!(Liar.new)
    );
    try testing.expectEqualStrings(
        "can't convert Liar into Hash (Liar#to_hash gives Integer)",
        mismatch.getMessage().?.slice(),
    );
}

test "Hash#merge!: a key whose hash and eql? are Ruby, through the inlined hget" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The resolve path reads `self[key]`, which the inliner leaves as an `hget`
    // whose lookup runs `Key#eql?` with every live register of merge! saved.
    try testing.expectEqual(Value.fromInt(21507), try vm.evalString(mem,
        \\class Key
        \\  attr_reader :n
        \\  def initialize(n); @n = n; end
        \\  def hash; @n.hash; end
        \\  def eql?(o); o.is_a?(Key) && n == o.n; end
        \\end
        \\h = { Key.new(1) => 10 }
        \\h.merge!({ Key.new(1) => 5, Key.new(2) => 7 }) { |k, old, new| old + new }
        \\h.size * 10000 + h[Key.new(1)] * 100 + h[Key.new(2)]
    ));

    // `key?` makes the first `eql?` call and the `hget` the second, which raises
    // out of the middle of merge!.
    try testing.expectEqual(Value.fromInt(1), try vm.evalString(mem,
        \\class Flaky
        \\  $calls = 0
        \\  def hash; 1; end
        \\  def eql?(o); $calls = $calls + 1; raise "boom" if $calls == 2; true; end
        \\end
        \\h = { Flaky.new => 10 }
        \\begin
        \\  h.merge!({ Flaky.new => 5 }) { |k, old, new| old + new }
        \\  0
        \\rescue RuntimeError
        \\  1
        \\end
    ));
}

test "Set: `each` plus Enumerable is the whole contract" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `src/builtin/set.rb` defines `each` and `inspect` and nothing else; every
    // method below comes from the module.
    const ret = (try vm.evalString(mem,
        \\s = Set.new
        \\s << 1
        \\s << 2
        \\s << 3
        \\s << 2
        \\[s.map { |x| x * 2 }, s.select { |x| x > 1 }, s.count, s.sum,
        \\ s.inject { |a, b| a + b }, s.find { |x| x > 1 }, s.to_a, s.first,
        \\ s.any? { |x| x > 2 }, s.all? { |x| x > 0 }]
    )).cast(RArray);

    // The duplicate `2` never reaches the block: the walk is over members.
    try expectInts(&.{ 2, 4, 6 }, try ret.get(0));
    try expectInts(&.{ 2, 3 }, try ret.get(1));
    try testing.expectEqual(Value.fromInt(3), try ret.get(2));
    try testing.expectEqual(Value.fromInt(6), try ret.get(3));
    try testing.expectEqual(Value.fromInt(6), try ret.get(4));
    try testing.expectEqual(Value.fromInt(2), try ret.get(5));
    try expectInts(&.{ 1, 2, 3 }, try ret.get(6));
    try testing.expectEqual(Value.fromInt(1), try ret.get(7));
    try testing.expectEqual(Value.qtrue, try ret.get(8));
    try testing.expectEqual(Value.qtrue, try ret.get(9));
}

test "Set: deleting answers with the set, delete? with nil on a miss" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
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

test "Hash#inspect writes a bare-name Symbol key as `k:`, and a cycle through Arrays as `...`" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const cases = [_][2][]const u8{
        .{ "{}.inspect", "{}" },
        .{ "{a: 1, \"b\" => 2, 3 => nil}.inspect", "{a: 1, \"b\" => 2, 3 => nil}" },
        .{ "{a?: 1, :\"x y\" => 2, :c= => 3, :+ => 4, :@i => 5}.to_s", "{a?: 1, \"x y\": 2, \"c=\": 3, \"+\": 4, \"@i\": 5}" },
        .{ "h = {}; h[:me] = h; h.inspect", "{me: {...}}" },
        // The Array and the Hash share one guard, so the cycle stops at the Array.
        .{ "a = []; a << {k: a}; a.inspect", "[{k: [...]}]" },
        // A raise inside leaves no guard entry behind to make the retry look recursive.
        .{
            \\class Bad; def inspect = raise("x"); end
            \\h = {a: [[Bad.new]]}
            \\begin; h.inspect; rescue; end
            \\h[:a] = [[1]]
            \\h.inspect
            ,
            "{a: [[1]]}",
        },
    };
    for (cases) |case| {
        const out = try vm.evalString(mem, case[0]);
        try testing.expectEqualStrings(case[1], out.cast(RString).slice());
    }
}

test "Hash#merge copies the receiver, its default and class, then merges into the copy" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\class MyH < Hash; end
        \\h = Hash.new(5)
        \\h[:a] = 1
        \\m = h.merge({b: 2})
        \\i = {}.compare_by_identity
        \\[m, m[:zz], h, h.merge({a: 9}) { |k, o, n| o + n }, h.merge({c: 1}, {d: 2}),
        \\ i.merge({}).compare_by_identity?, MyH.new.merge({}).class].inspect
    );
    try testing.expectEqualStrings("[{a: 1, b: 2}, 5, {a: 1}, {a: 10}, {a: 1, c: 1, d: 2}, true, MyH]", v.cast(RString).slice());
}
