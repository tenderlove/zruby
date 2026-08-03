const std = @import("std");
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;
const Gc = @import("gc.zig").Gc;
const Heap = @import("heap.zig").Heap;

// Hash table ported from st.c in CRuby.
//
// Two cells, mirroring CRuby's own split of the `RHash` Ruby object from the
// `st_table` it wraps:
//
//   RHash  — the Ruby object. Carries the class and the stable identity (its
//            object_id must not change when it grows); it just points at a table.
//   StHash — st.c's `st_table` together with its `[entries | bins]` block, in one
//            cell. Classless internal detail (like `ArrayBuffer`/`ConstTable`),
//            self-describing so the collector can size/scan it, and replaced
//            wholesale when `put` overflows it (MMTk gives allocate-and-copy, not
//            realloc).
//
// WIP / not yet ported:
//   * Deletion (deleted bins/entries, bin reuse, compaction on rebuild).
//   * The small-table (entry_power <= 4) linear-search-without-bins optimization;
//     for now every table has bins.
//   * Ruby-level `hash`/`eql?` and the "table rebuilt mid-compare" retry path.
//     `doHash`/`keyEqual` are identity placeholders — see their notes.

const empty_bin: usize = 0;
const deleted_bin: usize = 1;
const entry_base: usize = 2;

const max_power2_without_bins = 4;

const minimal_power2 = 2;
const max_power2 = @bitSizeOf(usize) - 2;

const Entry = struct {
    hash: u64,
    key: Value,
    record: Value,
};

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

/// The Ruby hash object. Carries the class; a fixed, stable cell that points at the
/// current `StHash` and repoints it on rebuild. The analog of `RString`/`RArray`.
pub const RHash = struct {
    header: ObjectHeader,
    /// Heap reference to the `StHash`; repointed through the barrier on rebuild.
    table: Value = Value.absent,

    /// Allocate an empty hash sized to hold at least `capacity` entries without a
    /// rebuild. Two cells (table, then object), like `RArray.init`: the table is
    /// rooted across the second allocation so a collection cannot reclaim it half-built.
    pub fn init(mem: *Heap, capacity: usize, class: Value) !Value {
        var table = try StHash.init(mem, getPower2(capacity));
        mem.pushTempRoot(&table);
        defer mem.popTempRoot();

        const cell = try mem.allocCell(@sizeOf(RHash));
        const self: *RHash = @ptrCast(cell.ptr);
        self.* = .{ .header = .{ .bits = .{ .layout = .hash }, .class = class } };
        mem.writeRef(Value.fromHeapPtr(self), &self.table, table);
        return Value.fromHeapPtr(self);
    }

    pub fn fromValue(v: Value) *RHash {
        return object.cast(RHash, v);
    }

    /// Look up `key`; `null` if absent. Delegates to the table.
    pub fn get(self: *RHash, key: Value) ?Value {
        return StHash.fromValue(self.table).lookup(key);
    }

    /// Insert or update `key`. Mirrors `RClass.constSet`: attempt the insert on the
    /// table, and if it is full, grow it (allocate a bigger table, copy the entries,
    /// repoint `table`) and retry. Roots the object/key/value across the growth, then
    /// re-derives them in case the allocation moved anything.
    pub fn put(self: *RHash, mem: *Heap, key: Value, value: Value) !void {
        var hv = Value.fromHeapPtr(self);
        var k = key;
        var val = value;
        mem.pushTempRoot(&hv);
        mem.pushTempRoot(&k);
        mem.pushTempRoot(&val);
        defer {
            mem.popTempRoot();
            mem.popTempRoot();
            mem.popTempRoot();
        }

        StHash.fromValue(object.cast(RHash, hv).table).put(mem, k, val) catch |err| switch (err) {
            error.Full => {
                // Grow, then repoint (old object -> young table) through the barrier.
                const grown = try StHash.fromValue(RHash.fromValue(hv).table).grow(mem);
                mem.writeRef(hv, &object.cast(RHash, hv).table, grown);
                // Room now; the same insert cannot report `Full` again.
                StHash.fromValue(RHash.fromValue(hv).table).put(mem, k, val) catch unreachable;
            },
        };
    }

    /// Number of live entries.
    pub fn size(self: *RHash) usize {
        return StHash.fromValue(self.table).num_entries;
    }

    /// How many times the underlying table has been rebuilt (grown).
    pub fn rebuilds(self: *RHash) usize {
        return StHash.fromValue(self.table).rebuilds_num;
    }
};

/// st.c's `st_table` plus its `[entries | bins]` block, in one classless, reallocated-
/// on-grow cell. Self-describing (carries its own geometry + live bounds) so the
/// collector can size and scan it standalone. Layout:
///
///     [ StHash header ][ 2^entry_power × Entry ][ features[entry_power].bins_words words of bins ]
const StHash = struct {
    header: ObjectHeader,
    entry_power: u8,
    bin_power: u8,
    size_ind: u8,
    num_entries: usize = 0,
    rebuilds_num: usize = 0,
    entries_start: usize = 0,
    entries_bound: usize = 0,

    /// Allocate a zeroed table for `2^power` entries. Bins are set to `empty_bin` (0);
    /// entries need no init because only the `[start, bound)` range is ever read/scanned.
    fn init(mem: *Heap, power: usize) !Value {
        const f = features[power];
        const cell = try mem.allocCell(cellSizeForPower(power));
        const t: *StHash = @ptrCast(cell.ptr);
        t.* = .{
            .header = .{ .bits = .{ .layout = .st_hash } },
            .entry_power = @intCast(power),
            .bin_power = f.bin_power,
            .size_ind = f.size_ind,
        };
        const bins = t.binsPtr();
        @memset(bins[0 .. f.bins_words * @sizeOf(usize)], 0);
        return Value.fromHeapPtr(t);
    }

    // --- geometry (st.c get_allocated_entries / get_bins_num / bins_mask) ---
    fn allocatedEntries(t: *StHash) usize {
        return @as(usize, 1) << @intCast(t.entry_power);
    }
    fn binsMask(t: *StHash) usize {
        return (@as(usize, 1) << @intCast(t.bin_power)) - 1;
    }

    // Entries sit right after the header; bins right after the entries.
    fn entriesPtr(t: *StHash) [*]Entry {
        const base: [*]u8 = @ptrCast(t);
        return @ptrCast(@alignCast(base + @sizeOf(StHash)));
    }
    fn binsPtr(t: *StHash) [*]u8 {
        const base: [*]u8 = @ptrCast(t.entriesPtr());
        return base + t.allocatedEntries() * @sizeOf(Entry);
    }

    // --- probing (st.c hash_bin / secondary_hash) ---
    fn hashBin(t: *StHash, h: u64) usize {
        return @as(usize, @intCast(h)) & t.binsMask();
    }
    fn secondaryHash(t: *StHash, ind: usize, perturb: *usize) usize {
        perturb.* >>= 11;
        return t.hashBin((ind << 2) +% ind +% perturb.* +% 1); // ind*5 + perturb + 1, wrapping
    }

    fn cellSizeForPower(power: usize) usize {
        const f = features[power];
        const entries_bytes = (@as(usize, 1) << @intCast(power)) * @sizeOf(Entry);
        const bins_bytes = f.bins_words * @sizeOf(usize);
        return std.mem.alignForward(usize, @sizeOf(StHash) + entries_bytes + bins_bytes, @alignOf(StHash));
    }

    /// Look up `key`; `null` if absent (st.c find_table_entry_ind + st_lookup).
    /// A pure read — never allocates.
    fn lookup(t: *StHash, key: Value) ?Value {
        const bins = t.binsPtr();
        const entries = t.entriesPtr();
        const h = doHash(key);
        var ind = t.hashBin(h);
        var perturb: usize = @intCast(h);
        while (true) {
            const bin = getBin(bins, t.size_ind, ind);
            if (bin == empty_bin) return null; // empty slot ⇒ key not present
            if (bin != deleted_bin) {
                const e = &entries[bin - entry_base];
                if (e.hash == h and keyEqual(e.key, key)) return e.record;
            }
            ind = t.secondaryHash(ind, &perturb); // collision: keep probing
        }
    }

    /// Insert or update `key` in place (st.c st_insert, sans deletion). Returns
    /// `error.Full` when a new key needs an entry slot but the array is full — the
    /// caller grows and retries, like `ConstTable.put`. Never allocates, so `t`
    /// cannot move here.
    fn put(t: *StHash, mem: *Heap, key: Value, value: Value) error{Full}!void {
        const bins = t.binsPtr();
        const entries = t.entriesPtr();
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
                const e = &entries[ei];
                e.hash = h;
                // key/record are heap slots inside this cell → write barrier.
                mem.writeRef(table, &e.key, key);
                mem.writeRef(table, &e.record, value);
                t.entries_bound = ei + 1; // publish only after the fields are written
                setBin(bins, t.size_ind, ind, ei + entry_base);
                t.num_entries += 1;
                return;
            } else if (bin != deleted_bin) {
                const e = &entries[bin - entry_base];
                if (e.hash == h and keyEqual(e.key, key)) {
                    mem.writeRef(table, &e.record, value); // rebind in place
                    return;
                }
            }
            ind = t.secondaryHash(ind, &perturb);
        }
    }

    /// Allocate a larger table, copy the live entries into it, and return it — st.c's
    /// `rebuild_table` (allocate-new branch; nothing to compact without deletion).
    /// Like `ConstTable.grow`: roots itself across the allocation and re-derives after.
    /// The caller repoints the `RHash` at the result.
    fn grow(t: *StHash, mem: *Heap) !Value {
        var old_val = Value.fromHeapPtr(t);
        mem.pushTempRoot(&old_val);
        defer mem.popTempRoot();

        const new_val = try StHash.init(mem, getPower2((2 * t.num_entries) -| 1));
        // Re-derive after the allocation; nothing allocates from here on.
        const old = StHash.fromValue(old_val);
        const new = StHash.fromValue(new_val);
        var i = old.entries_start;
        while (i < old.entries_bound) : (i += 1) {
            const e = &old.entriesPtr()[i];
            new.addDirect(e.hash, e.key, e.record);
        }
        new.num_entries = old.num_entries; // unchanged without deletion
        new.rebuilds_num = old.rebuilds_num + 1;
        return new_val;
    }

    /// Insert a known-unique entry into a fresh table during grow (st.c
    /// find_table_bin_ind_direct + set_bin). No equality checks (keys are already
    /// distinct) and no write barrier: storing existing references into the youngest
    /// cell creates no old→young edge.
    fn addDirect(t: *StHash, h: u64, key: Value, record: Value) void {
        const bins = t.binsPtr();
        var ind = t.hashBin(h);
        var perturb: usize = @intCast(h);
        while (getBin(bins, t.size_ind, ind) != empty_bin) {
            ind = t.secondaryHash(ind, &perturb);
        }
        const ei = t.entries_bound;
        t.entriesPtr()[ei] = .{ .hash = h, .key = key, .record = record };
        t.entries_bound = ei + 1;
        setBin(bins, t.size_ind, ind, ei + entry_base);
    }

    pub fn fromValue(v: Value) *StHash {
        return object.cast(StHash, v);
    }
};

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

/// Size of an `StHash` cell — the `.st_hash` arm of `object.sizeOf`.
pub fn stHashCellSize(v: Value) usize {
    return StHash.cellSizeForPower(StHash.fromValue(v).entry_power);
}

/// Visit the references an `StHash` holds — the `.st_hash` arm of
/// `object.forEachReference`. Walks the live entry range; the packed integer bins
/// hold no references and are skipped.
pub fn stHashForEachRef(v: Value, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
    const t = StHash.fromValue(v);
    const entries = t.entriesPtr();
    var i = t.entries_start;
    while (i < t.entries_bound) : (i += 1) {
        const e = &entries[i];
        // (No deletion yet, so every slot in range is live.)
        if (e.key.isHeapObject()) visit(ctx, &e.key);
        if (e.record.isHeapObject()) visit(ctx, &e.record);
    }
}

/// Smallest n >= minimal_power2 such that 2^n > hint (st.c get_power2).
fn getPower2(hint: usize) usize {
    const n: usize = @bitSizeOf(usize) - @clz(hint);
    std.debug.assert(n <= max_power2);
    return @max(n, minimal_power2);
}

/// Placeholder hash: fmix64 of the raw word. TODO: dispatch to Ruby's `hash`, and
/// hash *content* rather than the raw pointer — a moving collector rehomes objects,
/// so a pointer-derived hash is only stable under the non-moving backend.
fn doHash(key: Value) u64 {
    var h = key.raw();
    h ^= h >> 33;
    h *%= 0xff51afd7ed558ccd;
    h ^= h >> 33;
    h *%= 0xc4ceb9fe1a85ec53;
    h ^= h >> 33;
    return h;
}

/// Placeholder equality: identity (same raw word). TODO: Ruby-level `eql?`.
fn keyEqual(a: Value, b: Value) bool {
    return a.raw() == b.raw();
}

const testing = std.testing;

test "allocate hash" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const v = try RHash.init(&heap, 0, Value.qnil);
    const obj = RHash.fromValue(v);
    try testing.expect(v.isHeapObject());
    try testing.expectEqual(0, obj.size());
}

test "hash put/get: insert, update, miss, and rebuild" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const v = try RHash.init(&heap, 0, Value.qnil);
    const h = RHash.fromValue(v);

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
