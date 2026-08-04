const std = @import("std");
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;
const Gc = @import("gc.zig").Gc;
const Heap = @import("heap.zig").Heap;
const SymbolId = @import("symbol.zig").SymbolId;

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
//   * Deletion (deleted bins/entries, bin reuse, compaction on rebuild).
//   * The small-table (entry_power <= 4) linear-search-without-bins optimization;
//     for now every table has bins.
//   * Ruby-level `hash`/`eql?` and the "table rebuilt mid-compare" retry path.
//     `doHash`/`keyEqual` are placeholders — see their notes.

// --- reserved bin values (st.c EMPTY_BIN / DELETED_BIN / ENTRY_BASE) ---
const empty_bin: usize = 0;
const deleted_bin: usize = 1;
/// A real bin stores `entry_index + entry_base`, keeping 0/1 free as sentinels.
const entry_base: usize = 2;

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

/// A typed hash. Every instantiation shares one handle shape (`{ header, table }`,
/// layout `.hash`) and one backing-store type (`StHash`); only this access layer is
/// specialized on `K`/`V`. Use `RHash`/`SymbolIdHash` below, or instantiate more.
pub fn Hash(comptime K: type, comptime V: type) type {
    return struct {
        header: ObjectHeader,
        /// Heap reference to the `StHash`; repointed through the barrier on grow.
        table: Value = Value.absent,

        const Self = @This();

        /// One table entry — st.c's `struct st_table_entry`, typed. `extern` so the
        /// field offsets the store stamps for the collector are stable.
        pub const Entry = extern struct { hash: u64, key: K, record: V };

        /// What `StHash.init` records so the collector can size/scan this typing.
        const meta: StHash.Meta = .{
            .entry_size = @sizeOf(Entry),
            .key_off = @offsetOf(Entry, "key"),
            .record_off = @offsetOf(Entry, "record"),
            .key_ref = K == Value,
            .record_ref = V == Value,
        };

        /// Allocate an empty hash sized to hold at least `capacity` entries without a
        /// rebuild. Two cells (table, then handle), like `RArray.init`: the table is
        /// rooted across the second allocation so a collection cannot reclaim it
        /// half-built. `class` is `Value.absent` for a classless internal table.
        pub fn init(mem: *Heap, capacity: usize, class: Value) !Value {
            var table = try StHash.init(mem, getPower2(capacity), meta);
            mem.pushTempRoot(&table);
            defer mem.popTempRoot();

            const cell = try mem.allocCell(@sizeOf(Self));
            const self: *Self = @ptrCast(cell.ptr);
            self.* = .{ .header = .{ .bits = .{ .layout = .hash }, .class = class } };
            mem.writeRef(Value.fromHeapPtr(self), &self.table, table);
            return Value.fromHeapPtr(self);
        }

        /// Look up `key`; `null` if absent. Delegates to the table.
        pub fn get(self: *Self, key: K) ?V {
            return tableLookup(self.table.cast(StHash), key);
        }

        /// Insert or update `key`. Mirrors `RClass.constSet`: attempt the insert, and
        /// if the table is full grow it (allocate a bigger one, copy, repoint `table`)
        /// and retry. Roots the handle across the growth — and the key/value too, but
        /// only when they are heap `Value`s — then re-derives after the allocation.
        pub fn put(self: *Self, mem: *Heap, key: K, value: V) !void {
            var hv = Value.fromHeapPtr(self);
            var kk = key;
            var vv = value;
            mem.pushTempRoot(&hv);
            if (comptime K == Value) mem.pushTempRoot(&kk);
            if (comptime V == Value) mem.pushTempRoot(&vv);
            defer mem.popTempRoot();
            defer if (comptime K == Value) mem.popTempRoot();
            defer if (comptime V == Value) mem.popTempRoot();

            tablePut(hv.cast(Self).table.cast(StHash), mem, kk, vv) catch |err| switch (err) {
                error.Full => {
                    // Grow, then repoint (old handle -> young table) through the barrier.
                    const grown = try grow(hv.cast(Self).table.cast(StHash), mem);
                    mem.writeRef(hv, &hv.cast(Self).table, grown);
                    // Room now; the same insert cannot report `Full` again.
                    tablePut(hv.cast(Self).table.cast(StHash), mem, kk, vv) catch unreachable;
                },
            };
        }

        /// Number of live entries.
        pub fn size(self: *Self) usize {
            return self.table.cast(StHash).num_entries;
        }

        /// How many times the underlying table has been rebuilt (grown).
        pub fn rebuilds(self: *Self) usize {
            return self.table.cast(StHash).rebuilds_num;
        }

        // --- typed access over the monomorphic store ---

        /// The store's entry region, viewed as typed entries.
        fn entries(t: *StHash) [*]Entry {
            return @ptrCast(@alignCast(t.entriesBase()));
        }

        /// Look up `key`; `null` if absent (st.c find_table_entry_ind + st_lookup).
        /// A pure read — never allocates.
        fn tableLookup(t: *StHash, key: K) ?V {
            const bins = t.binsPtr();
            const es = entries(t);
            const h = doHash(key);
            var ind = t.hashBin(h);
            var perturb: usize = @intCast(h);
            while (true) {
                const bin = getBin(bins, t.size_ind, ind);
                if (bin == empty_bin) return null; // empty slot ⇒ key not present
                if (bin != deleted_bin) {
                    const e = &es[bin - entry_base];
                    if (e.hash == h and keyEqual(e.key, key)) return e.record;
                }
                ind = t.secondaryHash(ind, &perturb); // collision: keep probing
            }
        }

        /// Insert or update `key` in place (st.c st_insert, sans deletion). Returns
        /// `error.Full` when a new key needs a slot but the array is full — the caller
        /// grows and retries. Never allocates, so `t` cannot move here.
        fn tablePut(t: *StHash, mem: *Heap, key: K, value: V) error{Full}!void {
            const bins = t.binsPtr();
            const es = entries(t);
            const h = doHash(key);
            var ind = t.hashBin(h);
            var perturb: usize = @intCast(h);
            const table = Value.fromHeapPtr(t);
            while (true) {
                const bin = getBin(bins, t.size_ind, ind);
                if (bin == empty_bin) {
                    // New key: it needs a fresh entry slot. Hand it back to grow if full.
                    if (t.entries_bound == t.allocatedEntries()) return error.Full;
                    const ei = t.entries_bound;
                    const e = &es[ei];
                    e.hash = h;
                    storeSlot(K, mem, table, &e.key, key);
                    storeSlot(V, mem, table, &e.record, value);
                    t.entries_bound = ei + 1; // publish only after the fields are written
                    setBin(bins, t.size_ind, ind, ei + entry_base);
                    t.num_entries += 1;
                    return;
                } else if (bin != deleted_bin) {
                    const e = &es[bin - entry_base];
                    if (e.hash == h and keyEqual(e.key, key)) {
                        storeSlot(V, mem, table, &e.record, value); // rebind in place
                        return;
                    }
                }
                ind = t.secondaryHash(ind, &perturb);
            }
        }

        /// Allocate a larger table, copy the live entries into it, and return it — st.c's
        /// `rebuild_table` (allocate-new branch; nothing to compact without deletion).
        /// Like `ConstTable.grow`: roots itself across the allocation and re-derives after.
        fn grow(t: *StHash, mem: *Heap) !Value {
            var old_val = Value.fromHeapPtr(t);
            mem.pushTempRoot(&old_val);
            defer mem.popTempRoot();

            const new_val = try StHash.init(mem, getPower2((2 * t.num_entries) -| 1), meta);
            // Re-derive after the allocation; nothing allocates from here on.
            const old = old_val.cast(StHash);
            const new = new_val.cast(StHash);
            var i = old.entries_start;
            while (i < old.entries_bound) : (i += 1) {
                const e = &entries(old)[i];
                addDirect(new, e.hash, e.key, e.record);
            }
            new.num_entries = old.num_entries; // unchanged without deletion
            new.rebuilds_num = old.rebuilds_num + 1;
            return new_val;
        }

        /// Insert a known-unique entry into a fresh table during grow (st.c
        /// find_table_bin_ind_direct + set_bin). No equality checks and no write
        /// barrier: storing existing references into the youngest cell creates no
        /// old→young edge.
        fn addDirect(t: *StHash, h: u64, key: K, record: V) void {
            const bins = t.binsPtr();
            var ind = t.hashBin(h);
            var perturb: usize = @intCast(h);
            while (getBin(bins, t.size_ind, ind) != empty_bin) {
                ind = t.secondaryHash(ind, &perturb);
            }
            const ei = t.entries_bound;
            entries(t)[ei] = .{ .hash = h, .key = key, .record = record };
            t.entries_bound = ei + 1;
            setBin(bins, t.size_ind, ind, ei + entry_base);
        }

        /// Placeholder hash. For `Value` keys: fmix64 of the raw word. For other
        /// keys: Wyhash of the raw bytes.
        ///
        /// TODO: Ruby `hash`, and content hashing. Hashing the raw word means a
        /// *heap* key hashes by address, and both collectors now relocate — the Zig
        /// one under `-Dgc-compact`, MMTk under GenCopy — so every such key lands
        /// in the wrong bin the moment its object moves. Latent only because the one
        /// instantiation in the tree (`SymbolIdHash`, the method tables) keys on an
        /// integer id. The fix is a content hash for heap keys, not a pin: a
        /// `Hash` with object keys is otherwise unimplementable on a moving plan.
        fn doHash(key: K) u64 {
            if (comptime K == Value) {
                var h = key.raw();
                h ^= h >> 33;
                h *%= 0xff51afd7ed558ccd;
                h ^= h >> 33;
                h *%= 0xc4ceb9fe1a85ec53;
                h ^= h >> 33;
                return h;
            }
            return std.hash.Wyhash.hash(0, std.mem.asBytes(&key));
        }

        /// Placeholder equality. `Value` keys compare by identity (TODO: Ruby `eql?`);
        /// other keys by value.
        fn keyEqual(a: K, b: K) bool {
            return if (comptime K == Value) a.raw() == b.raw() else std.meta.eql(a, b);
        }
    };
}

/// The Ruby hash object — `Value` keys and values. Init passes the real `Hash` class.
pub const RHash = Hash(Value, Value);

/// A VM-internal table keyed by interned symbol (constants, methods, ivars, globals).
/// Classless — pass `Value.absent` as the class.
pub const SymbolIdHash = Hash(SymbolId, Value);

/// Write `value` into `slot`, going through the write barrier only when `T` is a heap
/// `Value` (the barrier records old→young edges; a plain `SymbolId`/int needs none).
inline fn storeSlot(comptime T: type, mem: *Heap, owner: Value, slot: *T, value: T) void {
    if (comptime T == Value) {
        mem.writeRef(owner, slot, value);
    } else {
        slot.* = value;
    }
}

/// st.c's `st_table` + its `[entries | bins]` block, in one classless, reallocated-on-
/// grow cell. Monomorphic and self-describing (carries its geometry, live bounds, and
/// the entry metadata `Hash(K, V)` stamps) so the collector can size/scan any typing
/// through one path. Layout:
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
        const bins = t.binsPtr();
        @memset(bins[0 .. f.bins_words * @sizeOf(usize)], 0);
        return Value.fromHeapPtr(t);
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
        // (No deletion yet, so every slot in range is live.)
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

test "allocate hash" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const v = try RHash.init(&heap, 0, Value.qnil);
    const obj = v.cast(RHash);
    try testing.expect(v.isHeapObject());
    try testing.expectEqual(0, obj.size());
}

test "hash put/get: insert, update, miss, and rebuild" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const v = try RHash.init(&heap, 0, Value.qnil);
    const h = v.cast(RHash);

    try h.put(&heap, Value.fromInt(1), Value.fromInt(100));
    try h.put(&heap, Value.fromInt(2), Value.fromInt(200));
    try testing.expectEqual(Value.fromInt(100), h.get(Value.fromInt(1)).?);
    try testing.expectEqual(Value.fromInt(200), h.get(Value.fromInt(2)).?);

    // Rebind an existing key: value changes, count does not.
    try h.put(&heap, Value.fromInt(1), Value.fromInt(111));
    try testing.expectEqual(Value.fromInt(111), h.get(Value.fromInt(1)).?);
    try testing.expectEqual(2, h.size());

    // A missing key reads as null.
    try testing.expect(h.get(Value.fromInt(999)) == null);

    // Insert well past the initial capacity (2^2 = 4) to force several rebuilds,
    // then confirm every key still resolves.
    var i: i64 = 0;
    while (i < 50) : (i += 1) try h.put(&heap, Value.fromInt(i), Value.fromInt(i * 10));
    i = 0;
    while (i < 50) : (i += 1) try testing.expectEqual(Value.fromInt(i * 10), h.get(Value.fromInt(i)).?);
    try testing.expect(h.rebuilds() > 0);
}

test "SymbolIdHash: a generic hash keyed by a non-reference type" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    // Classless internal table: SymbolId keys (not traced), Value records (traced).
    const v = try SymbolIdHash.init(&heap, 0, Value.absent);
    const h = v.cast(SymbolIdHash);

    const a: SymbolId = @enumFromInt(1);
    const b: SymbolId = @enumFromInt(2);
    try h.put(&heap, a, Value.fromInt(10));
    try h.put(&heap, b, Value.fromInt(20));
    try testing.expectEqual(Value.fromInt(10), h.get(a).?);
    try testing.expectEqual(Value.fromInt(20), h.get(b).?);
    try testing.expect(h.get(@as(SymbolId, @enumFromInt(3))) == null);

    // Grow across many symbol keys.
    var i: u32 = 0;
    while (i < 50) : (i += 1) try h.put(&heap, @enumFromInt(i), Value.fromInt(@intCast(i)));
    i = 0;
    while (i < 50) : (i += 1) try testing.expectEqual(Value.fromInt(@intCast(i)), h.get(@enumFromInt(i)).?);
    try testing.expect(h.rebuilds() > 0);
}
