const std = @import("std");
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;
const Heap = @import("heap.zig").Heap;
const Runtime = @import("runtime.zig").Runtime;
const SymbolId = @import("symbol.zig").SymbolId;

pub const IdTable = struct {
    header: ObjectHeader,
    len: u32,
    /// Capacity minus one; capacity is a power of two.
    mask: u32,
    // `cap` values follow the header, then `cap` u32 keys, then `cap` flag bytes.

    /// No interned id reaches this: it would take four billion symbols.
    const empty_key = std.math.maxInt(u32);
    const min_cap = 8;

    pub fn init(rt: *Runtime, cap: u32) !Value {
        std.debug.assert(std.math.isPowerOfTwo(cap) and cap >= min_cap);
        const words = try rt.heap.allocCell(cellSize(cap));
        const tbl: *IdTable = @ptrCast(words.ptr);
        tbl.* = .{
            .header = .{ .bits = .{ .layout = .id_table } },
            .len = 0,
            .mask = cap - 1,
        };
        @memset(tbl.values(), Value.absent);
        @memset(tbl.keys(), empty_key);
        @memset(tbl.flagBytes(), 0);
        return Value.fromHeapPtr(tbl);
    }

    pub fn initDefault(rt: *Runtime) !Value {
        return init(rt, min_cap);
    }

    pub fn cellSize(cap: u32) usize {
        const bytes = @sizeOf(IdTable) + cap * (@sizeOf(Value) + @sizeOf(u32) + 1);
        return std.mem.alignForward(usize, bytes, @alignOf(IdTable));
    }

    fn capacity(self: *const IdTable) u32 {
        return self.mask + 1;
    }

    fn values(self: *IdTable) []Value {
        const bytes: [*]u8 = @ptrCast(self);
        const base: [*]Value = @ptrCast(@alignCast(bytes + @sizeOf(IdTable)));
        return base[0..self.capacity()];
    }

    fn keys(self: *IdTable) []u32 {
        const bytes: [*]u8 = @ptrCast(self);
        const base: [*]u32 = @ptrCast(@alignCast(bytes + @sizeOf(IdTable) + self.capacity() * @sizeOf(Value)));
        return base[0..self.capacity()];
    }

    /// Per-entry bits the owner gives meaning to, such as a constant's privacy. Zero
    /// for a new key.
    fn flagBytes(self: *IdTable) []u8 {
        const bytes: [*]u8 = @ptrCast(self);
        const cap = self.capacity();
        return (bytes + @sizeOf(IdTable) + cap * (@sizeOf(Value) + @sizeOf(u32)))[0..cap];
    }

    /// Fibonacci hashing: ids are small dense integers, so a multiply spreads them.
    inline fn home(self: *const IdTable, key: u32) u32 {
        return @truncate(((@as(u64, key) *% 0x9E3779B97F4A7C15) >> 32) & self.mask);
    }

    /// The slot holding `key`, or the empty slot where it would go.
    inline fn probe(self: *IdTable, key: u32) u32 {
        const ks = self.keys();
        var i = self.home(key);
        while (ks[i] != key and ks[i] != empty_key) i = (i + 1) & self.mask;
        return i;
    }

    pub fn get(self: *IdTable, id: SymbolId) ?Value {
        const i = self.probe(@backingInt(id));
        if (self.keys()[i] == empty_key) return null;
        return self.values()[i];
    }

    pub const Entry = struct { value: Value, flags: u8 };

    pub fn getEntry(self: *IdTable, id: SymbolId) ?Entry {
        const i = self.probe(@backingInt(id));
        if (self.keys()[i] == empty_key) return null;
        return .{ .value = self.values()[i], .flags = self.flagBytes()[i] };
    }

    /// False when `id` is not there.
    pub fn setFlags(self: *IdTable, id: SymbolId, flags: u8) bool {
        const i = self.probe(@backingInt(id));
        if (self.keys()[i] == empty_key) return false;
        self.flagBytes()[i] = flags;
        return true;
    }

    /// Insert or rebind `id`. `error.FullTable` when a new key would push the load
    /// past one half; the owner grows and retries. Never allocates.
    pub fn put(self: *IdTable, heap: *Heap, id: SymbolId, value: Value) error{FullTable}!void {
        const key = @backingInt(id);
        std.debug.assert(key != empty_key);
        const i = self.probe(key);
        if (self.keys()[i] == empty_key) {
            if ((self.len + 1) * 2 > self.capacity()) return error.FullTable;
            self.keys()[i] = key;
            self.flagBytes()[i] = 0;
            self.len += 1;
        }
        heap.writeRef(Value.fromHeapPtr(self), &self.values()[i], value);
    }

    /// Take `id` out; false when it was not there. With linear probing and no
    /// tombstones, the entries after it in its run shift back so lookups still reach them.
    pub fn remove(self: *IdTable, heap: *Heap, id: SymbolId) bool {
        const ks = self.keys();
        const vs = self.values();
        const fs = self.flagBytes();
        var hole = self.probe(@backingInt(id));
        if (ks[hole] == empty_key) return false;
        var j = hole;
        while (true) {
            j = (j + 1) & self.mask;
            if (ks[j] == empty_key) break;
            // An entry homed cyclically in (hole, j] is already as close as it can get.
            const h = self.home(ks[j]);
            const stays = if (hole <= j) h > hole and h <= j else h > hole or h <= j;
            if (stays) continue;
            ks[hole] = ks[j];
            fs[hole] = fs[j];
            heap.writeRef(Value.fromHeapPtr(self), &vs[hole], vs[j]);
            hole = j;
        }
        ks[hole] = empty_key;
        fs[hole] = 0;
        vs[hole] = Value.absent;
        self.len -= 1;
        return true;
    }

    /// A copy at twice the capacity. Rehashed into the fresh cell with plain stores: a
    /// young object holding old references needs no barrier.
    pub fn grow(self: *IdTable, rt: *Runtime) !Value {
        const scope = rt.newScope();
        defer scope.release();
        const held = scope.hold(IdTable, Value.fromHeapPtr(self));

        const new_val = try init(rt, held.ptr().capacity() * 2);
        // Nothing allocates from here on, so both pointers stay put.
        const old = held.ptr();
        const new = new_val.cast(IdTable);
        for (old.keys(), old.values(), old.flagBytes()) |key, value, flags| {
            if (key == empty_key) continue;
            const i = new.probe(key);
            new.keys()[i] = key;
            new.values()[i] = value;
            new.flagBytes()[i] = flags;
        }
        new.len = old.len;
        return new_val;
    }

    pub fn clone(self: *IdTable, rt: *Runtime) !Value {
        const scope = rt.newScope();
        defer scope.release();
        const held = scope.hold(IdTable, Value.fromHeapPtr(self));

        const new_val = try init(rt, held.ptr().capacity());
        const old = held.ptr();
        const new = new_val.cast(IdTable);
        for (old.keys(), old.values(), old.flagBytes()) |key, value, flags| {
            if (key == empty_key) continue;
            const i = new.probe(key);
            new.keys()[i] = key;
            new.values()[i] = value;
            new.flagBytes()[i] = flags;
        }
        new.len = old.len;
        return new_val;
    }

    pub fn forEachRef(self: *IdTable, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        for (self.keys(), self.values()) |key, *value| {
            if (key != empty_key and value.isHeapObject()) visit(ctx, value);
        }
    }

    pub fn forEachKey(self: *IdTable, ctx: anytype, comptime visit: fn (@TypeOf(ctx), SymbolId) void) void {
        for (self.keys()) |key| {
            if (key != empty_key) visit(ctx, @fromBackingInt(key));
        }
    }

    pub fn forEachEntry(self: *IdTable, ctx: anytype, comptime visit: fn (@TypeOf(ctx), SymbolId, Entry) error{OutOfMemory}!void) error{OutOfMemory}!void {
        for (self.keys(), self.values(), self.flagBytes()) |key, value, flags| {
            if (key != empty_key) try visit(ctx, @fromBackingInt(key), .{ .value = value, .flags = flags });
        }
    }
};

const testing = std.testing;
const Process = @import("process.zig").Process;

test "IdTable: insert, rebind, miss, and grow past the first capacity" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    const rt = vm.runtime();

    const scope = rt.newScope();
    defer scope.release();
    const tbl = scope.hold(IdTable, try IdTable.initDefault(rt));

    const n = 100;
    for (0..n) |i| {
        const id: SymbolId = @fromBackingInt(@intCast(i * 7));
        tbl.ptr().put(rt.heap, id, Value.fromInt(@intCast(i))) catch |err| switch (err) {
            error.FullTable => {
                tbl.set(try tbl.ptr().grow(rt));
                try tbl.ptr().put(rt.heap, id, Value.fromInt(@intCast(i)));
            },
        };
    }
    const t = tbl.ptr();
    try testing.expectEqual(n, t.len);
    try testing.expect(t.capacity() >= 2 * n);
    for (0..n) |i| try testing.expectEqual(Value.fromInt(@intCast(i)), t.get(@fromBackingInt(@intCast(i * 7))).?);
    try testing.expectEqual(null, t.get(@fromBackingInt(@intCast(3))));

    // Rebinding an existing key needs no room and leaves the count alone.
    try t.put(rt.heap, @fromBackingInt(@intCast(0)), Value.fromInt(-1));
    try testing.expectEqual(Value.fromInt(-1), t.get(@fromBackingInt(@intCast(0))).?);
    try testing.expectEqual(n, t.len);
}

test "IdTable: the collector sees each value and nothing else" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    const rt = vm.runtime();

    const scope = rt.newScope();
    defer scope.release();
    const str = scope.holdRef(try rt.newString("kept"));
    const tbl = scope.hold(IdTable, try IdTable.initDefault(rt));
    try tbl.ptr().put(rt.heap, @fromBackingInt(@intCast(1)), str.get());
    try tbl.ptr().put(rt.heap, @fromBackingInt(@intCast(2)), Value.fromInt(5));

    const Collect = struct {
        n: usize = 0,
        last: Value = Value.absent,
        fn f(c: *@This(), slot: *Value) void {
            c.n += 1;
            c.last = slot.*;
        }
    };
    var c: Collect = .{};
    object.forEachReference(tbl.get(), &c, Collect.f);
    // A classless cell: the string is the only reference.
    try testing.expectEqual(1, c.n);
    try testing.expectEqual(str.get(), c.last);
}

test "IdTable: flags follow their entry through a grow and a removal" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    const rt = vm.runtime();

    const scope = rt.newScope();
    defer scope.release();
    const tbl = scope.hold(IdTable, try IdTable.initDefault(rt));

    const n = 40;
    for (0..n) |i| {
        const id: SymbolId = @fromBackingInt(@intCast(i));
        tbl.ptr().put(rt.heap, id, Value.fromInt(@intCast(i))) catch |err| switch (err) {
            error.FullTable => {
                tbl.set(try tbl.ptr().grow(rt));
                try tbl.ptr().put(rt.heap, id, Value.fromInt(@intCast(i)));
            },
        };
        if (i % 3 == 0) try testing.expect(tbl.ptr().setFlags(id, 1));
    }
    // Removals shift later entries back; their flags have to move with them.
    for (0..n) |i| if (i % 5 == 0) try testing.expect(tbl.ptr().remove(rt.heap, @fromBackingInt(@intCast(i))));

    const t = tbl.ptr();
    for (0..n) |i| {
        const e = t.getEntry(@fromBackingInt(@intCast(i)));
        if (i % 5 == 0) {
            try testing.expectEqual(null, e);
            continue;
        }
        try testing.expectEqual(Value.fromInt(@intCast(i)), e.?.value);
        try testing.expectEqual(@as(u8, if (i % 3 == 0) 1 else 0), e.?.flags);
    }
    try testing.expect(!t.setFlags(@fromBackingInt(@intCast(999)), 1));

    // Rebinding keeps the flags; a fresh key starts at zero.
    try t.put(rt.heap, @fromBackingInt(@intCast(3)), Value.fromInt(-3));
    try testing.expectEqual(@as(u8, 1), t.getEntry(@fromBackingInt(@intCast(3))).?.flags);
}
