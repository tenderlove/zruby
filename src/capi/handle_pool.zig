const std = @import("std");
const Value = @import("../value.zig").Value;
const Runtime = @import("../runtime.zig").Runtime;
const RString = @import("../string.zig").RString;

/// A stable 24-byte handle slot referenced by an index-based `VALUE` in C.
///
/// An index-based handle encodes `HANDLE_TAG | (slot_index << 3)` as the C `VALUE`:
/// - `HANDLE_TAG` (`0x8000_0000_0000_0000`) sets bit 63, which is never set on native
///   user-space pointers, small integers, or stack counters on the C stack, preventing
///   false positives during conservative C stack scanning while keeping O(1) slab indexing.
/// - Low 3 bits are `0b000` (matching the heap-object tag in `Value.TAG_MASK`), so
///   immediates (`Fixnum`, `Flonum`, `Symbol`, `qfalse`, `qnil`, `qtrue`, `qundef`)
///   remain completely disjoint from handles.
/// - Looking up or validating a handle is O(1): `idx = (c_val & ~HANDLE_TAG) >> 3`,
///   `slab = slabs[idx >> SLAB_SHIFT]`, `slot = &slab[idx & SLAB_MASK]`.
pub const HandleSlot = extern struct {
    value: Value = Value.absent,
    cstr_buf: usize = 0,
    /// When IN_USE: length of owned C string buffer.
    /// When free: next free slot index (or `FREE_END`).
    cstr_len: u32 = 0,
    slot_flags: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(HandleSlot) == 24);
        std.debug.assert(@alignOf(HandleSlot) == 8);
    }
};

pub const FLAG_IN_USE: u32 = 1 << 0;
pub const FLAG_MARKED: u32 = 1 << 1;
pub const FLAG_GLOBAL: u32 = 1 << 2;
pub const FLAG_OWN_BUF: u32 = 1 << 3;
pub const FLAG_RSTRING_PTR: u32 = 1 << 4;

const FREE_END: u32 = std.math.maxInt(u32);

// Value types matching ZRuby's ruby.h
pub const RUBY_T_NONE: usize = 0x00;
pub const RUBY_T_OBJECT: usize = 0x01;
pub const RUBY_T_CLASS: usize = 0x02;
pub const RUBY_T_MODULE: usize = 0x03;
pub const RUBY_T_FLOAT: usize = 0x04;
pub const RUBY_T_STRING: usize = 0x05;
pub const RUBY_T_REGEXP: usize = 0x06;
pub const RUBY_T_ARRAY: usize = 0x07;
pub const RUBY_T_HASH: usize = 0x08;
pub const RUBY_T_STRUCT: usize = 0x09;
pub const RUBY_T_BIGNUM: usize = 0x0a;
pub const RUBY_T_FILE: usize = 0x0b;
pub const RUBY_T_DATA: usize = 0x0c;
pub const RUBY_T_MATCH: usize = 0x0d;
pub const RUBY_T_COMPLEX: usize = 0x0e;
pub const RUBY_T_RATIONAL: usize = 0x0f;
pub const RUBY_T_NIL: usize = 0x11;
pub const RUBY_T_TRUE: usize = 0x12;
pub const RUBY_T_FALSE: usize = 0x13;
pub const RUBY_T_SYMBOL: usize = 0x14;
pub const RUBY_T_FIXNUM: usize = 0x15;
pub const RUBY_T_UNDEF: usize = 0x16;
pub const RUBY_T_MASK: usize = 0x1f;

pub const HandlePool = struct {
    allocator: std.mem.Allocator,
    lock: std.atomic.Mutex = .unlocked,
    slabs: std.ArrayList([]HandleSlot) = .empty,
    by_value: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    registered_addrs: std.AutoHashMapUnmanaged(*usize, void) = .empty,
    freelist_head: u32 = FREE_END,
    active_count: usize = 0,
    rstring_ptr_count: u32 = 0,

    fn acquireLock(self: *HandlePool) void {
        while (!self.lock.tryLock()) std.Thread.yield() catch {};
    }

    fn releaseLock(self: *HandlePool) void {
        self.lock.unlock();
    }

    pub const SLAB_SHIFT: u5 = 11;
    pub const SLAB_CAPACITY: usize = @as(usize, 1) << SLAB_SHIFT; // 2048 slots (48KB per slab)
    pub const SLAB_MASK: usize = SLAB_CAPACITY - 1;

    pub fn init(allocator: std.mem.Allocator) HandlePool {
        return .{
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *HandlePool) void {
        for (self.slabs.items) |slab| {
            for (slab) |*slot| {
                if (slot.slot_flags & FLAG_IN_USE != 0) {
                    self.freeOwnedBuf(slot);
                }
            }
            self.allocator.free(slab);
        }
        self.slabs.deinit(self.allocator);
        self.by_value.deinit(self.allocator);
        self.registered_addrs.deinit(self.allocator);
    }

    pub const HANDLE_TAG: usize = 0x8000_0000_0000_0000;

    pub inline fn encodeHandle(idx: u32) usize {
        return HANDLE_TAG | (@as(usize, idx) << Value.TAG_BITS);
    }

    pub inline fn decodeHandle(c_val: usize) ?u32 {
        if ((c_val & HANDLE_TAG) == 0 or (c_val & Value.TAG_MASK) != 0) return null;
        const shifted = (c_val & ~HANDLE_TAG) >> Value.TAG_BITS;
        if (shifted >= FREE_END) return null;
        return @intCast(shifted);
    }

    pub inline fn slotAt(self: *const HandlePool, idx: u32) *HandleSlot {
        const i: usize = idx;
        return &self.slabs.items[i >> SLAB_SHIFT][i & SLAB_MASK];
    }

    pub fn getSlot(self: *const HandlePool, c_val: usize) ?*HandleSlot {
        const idx = decodeHandle(c_val) orelse return null;
        const total = self.slabs.items.len << SLAB_SHIFT;
        if (idx >= total) return null;
        const slot = self.slotAt(idx);
        if ((slot.slot_flags & FLAG_IN_USE) == 0) return null;
        return slot;
    }

    pub fn isHandleSlot(self: *HandlePool, c_val: usize) bool {
        self.acquireLock();
        defer self.releaseLock();
        return self.getSlot(c_val) != null;
    }

    pub fn freeOwnedBuf(self: *HandlePool, slot: *HandleSlot) void {
        if (slot.slot_flags & FLAG_RSTRING_PTR != 0) {
            slot.slot_flags &= ~FLAG_RSTRING_PTR;
            self.rstring_ptr_count -= 1;
        }
        if (slot.slot_flags & FLAG_OWN_BUF != 0 and slot.cstr_buf != 0) {
            const len: usize = slot.cstr_len;
            self.allocator.free(@as([*]u8, @ptrFromInt(slot.cstr_buf))[0 .. len + 1]);
            slot.cstr_buf = 0;
            slot.cstr_len = 0;
            slot.slot_flags &= ~FLAG_OWN_BUF;
        }
    }

    pub fn syncStringPtrs(self: *HandlePool) void {
        self.acquireLock();
        defer self.releaseLock();
        if (self.rstring_ptr_count == 0) return;
        for (self.slabs.items) |slab| {
            for (slab) |*slot| {
                if (slot.slot_flags & (FLAG_IN_USE | FLAG_RSTRING_PTR) != (FLAG_IN_USE | FLAG_RSTRING_PTR)) continue;
                if (slot.cstr_buf != 0 and slot.value.isString() and !slot.value.isFrozen()) {
                    const rstr = slot.value.cast(RString);
                    const copy_len = @min(rstr.byteLen(), @as(usize, slot.cstr_len));
                    if (copy_len > 0) {
                        @memcpy(rstr.mutablePtr()[0..copy_len], @as([*]const u8, @ptrFromInt(slot.cstr_buf))[0..copy_len]);
                    }
                }
                slot.slot_flags &= ~FLAG_RSTRING_PTR;
                self.rstring_ptr_count -= 1;
                if (self.rstring_ptr_count == 0) return;
            }
        }
    }

    pub fn flushStringPtr(self: *HandlePool, c_str: usize, val: Value, ulen: usize) void {
        self.acquireLock();
        defer self.releaseLock();
        const slot = self.getSlot(c_str) orelse return;
        if (slot.slot_flags & FLAG_RSTRING_PTR != 0 and slot.cstr_buf != 0 and val.isString() and !val.isFrozen()) {
            const copy_len = @min(ulen, @as(usize, slot.cstr_len));
            if (copy_len > 0) {
                @memcpy(val.cast(RString).mutablePtr()[0..copy_len], @as([*]const u8, @ptrFromInt(slot.cstr_buf))[0..copy_len]);
            }
            slot.slot_flags &= ~FLAG_RSTRING_PTR;
            self.rstring_ptr_count -= 1;
        }
    }

    pub fn rstringPtr(self: *HandlePool, c_val: usize, val: Value) !?[*]u8 {
        self.acquireLock();
        defer self.releaseLock();
        const slot = self.getSlot(c_val) orelse return val.cast(RString).mutablePtr();
        if (slot.slot_flags & FLAG_RSTRING_PTR != 0 and slot.cstr_buf != 0) {
            return @ptrFromInt(slot.cstr_buf);
        }
        const slice = val.cast(RString).slice();
        const cstr = try self.setOwnedCStr(slot, slice);
        slot.slot_flags |= FLAG_RSTRING_PTR;
        self.rstring_ptr_count += 1;
        return @constCast(cstr);
    }

    pub fn setSlotCStr(self: *HandlePool, c_val: usize, bytes: []const u8) !?[*:0]const u8 {
        self.acquireLock();
        defer self.releaseLock();
        const slot = self.getSlot(c_val) orelse return null;
        return try self.setOwnedCStr(slot, bytes);
    }

    pub fn attachOwnedBuf(self: *HandlePool, c_val: usize, buf: []u8, byte_len: usize) bool {
        self.acquireLock();
        defer self.releaseLock();
        const slot = self.getSlot(c_val) orelse return false;
        self.freeOwnedBuf(slot);
        slot.cstr_buf = @intFromPtr(buf.ptr);
        slot.cstr_len = @intCast(byte_len);
        slot.slot_flags |= FLAG_OWN_BUF;
        return true;
    }

    pub fn setOwnedCStr(self: *HandlePool, slot: *HandleSlot, bytes: []const u8) ![*:0]const u8 {
        self.freeOwnedBuf(slot);
        const buf = try self.allocator.alloc(u8, bytes.len + 1);
        @memcpy(buf[0..bytes.len], bytes);
        buf[bytes.len] = 0;
        slot.cstr_buf = @intFromPtr(buf.ptr);
        slot.cstr_len = @intCast(bytes.len);
        slot.slot_flags |= FLAG_OWN_BUF;
        return @ptrCast(buf.ptr);
    }

    fn grow(self: *HandlePool) !void {
        const base_idx: u32 = @intCast(self.slabs.items.len << SLAB_SHIFT);
        const slots = try self.allocator.alloc(HandleSlot, SLAB_CAPACITY);
        errdefer self.allocator.free(slots);

        for (0..SLAB_CAPACITY) |i| {
            const next_idx: u32 = if (i + 1 < SLAB_CAPACITY)
                base_idx + @as(u32, @intCast(i + 1))
            else
                self.freelist_head;
            slots[i] = .{
                .value = Value.absent,
                .cstr_len = next_idx,
                .slot_flags = 0,
            };
        }
        try self.slabs.append(self.allocator, slots);
        self.freelist_head = base_idx;
    }

    pub fn acquireIndex(self: *HandlePool, rt: *Runtime, val: Value) !u32 {
        self.acquireLock();
        defer self.releaseLock();
        return self.acquireIndexUnlocked(rt, val);
    }

    pub fn acquireGlobalIndex(self: *HandlePool, rt: *Runtime, val: Value) !u32 {
        self.acquireLock();
        defer self.releaseLock();
        const idx = try self.acquireIndexUnlocked(rt, val);
        self.slotAt(idx).slot_flags |= FLAG_GLOBAL | FLAG_MARKED;
        return idx;
    }

    fn acquireIndexUnlocked(self: *HandlePool, rt: *Runtime, val: Value) !u32 {
        std.debug.assert(val.isHeapObject());
        if (self.by_value.get(val.raw())) |existing_idx| {
            const slot = self.slotAt(existing_idx);
            slot.slot_flags |= FLAG_MARKED;
            return existing_idx;
        }

        if (self.freelist_head == FREE_END) {
            try self.grow();
        }
        const idx = self.freelist_head;
        const slot = self.slotAt(idx);
        self.freelist_head = slot.cstr_len;
        slot.* = .{
            .value = val,
            .cstr_buf = 0,
            .cstr_len = 0,
            .slot_flags = FLAG_IN_USE | FLAG_MARKED,
        };
        _ = rt;
        try self.by_value.put(self.allocator, val.raw(), idx);
        self.active_count += 1;
        return idx;
    }

    pub fn acquire(self: *HandlePool, rt: *Runtime, val: Value) !*HandleSlot {
        self.acquireLock();
        defer self.releaseLock();
        const idx = try self.acquireIndexUnlocked(rt, val);
        return self.slotAt(idx);
    }

    pub fn releaseIndex(self: *HandlePool, idx: u32) void {
        const slot = self.slotAt(idx);
        _ = self.by_value.remove(slot.value.raw());
        self.freeOwnedBuf(slot);
        slot.value = Value.absent;
        slot.cstr_len = self.freelist_head;
        slot.slot_flags = 0;
        self.freelist_head = idx;
        if (self.active_count > 0) self.active_count -= 1;
    }

    pub inline fn isImmediate(c_val: usize) bool {
        return (c_val & Value.TAG_MASK) != 0;
    }

    pub inline fn toValue(self: *HandlePool, c_val: usize) Value {
        if (c_val == 0) return .qfalse;
        if ((c_val & Value.TAG_MASK) != 0) return Value.fromRaw(c_val);
        self.acquireLock();
        defer self.releaseLock();
        const slot = self.getSlot(c_val) orelse @panic("invalid or freed C VALUE handle");
        return slot.value;
    }

    pub fn toCValue(self: *HandlePool, rt: *Runtime, val: Value) !usize {
        if (!val.isHeapObject()) return val.raw();
        self.acquireLock();
        defer self.releaseLock();
        const idx = try self.acquireIndexUnlocked(rt, val);
        return encodeHandle(idx);
    }

    pub fn toGlobalCValue(self: *HandlePool, rt: *Runtime, val: Value) !usize {
        if (!val.isHeapObject()) return val.raw();
        self.acquireLock();
        defer self.releaseLock();
        const idx = try self.acquireIndexUnlocked(rt, val);
        self.slotAt(idx).slot_flags |= FLAG_GLOBAL | FLAG_MARKED;
        return encodeHandle(idx);
    }

    pub fn registerAddress(self: *HandlePool, addr: *usize) !void {
        self.acquireLock();
        defer self.releaseLock();
        try self.registered_addrs.put(self.allocator, addr, {});
        self.markHandleValueUnlocked(addr.*);
    }

    pub fn unregisterAddress(self: *HandlePool, addr: *usize) void {
        self.acquireLock();
        defer self.releaseLock();
        _ = self.registered_addrs.remove(addr);
    }

    pub fn clearMarks(self: *HandlePool) void {
        if (self.active_count == 0) return;
        for (self.slabs.items) |slab| {
            for (slab) |*slot| {
                if (slot.slot_flags & FLAG_IN_USE != 0) {
                    if (slot.slot_flags & FLAG_GLOBAL == 0) {
                        slot.slot_flags &= ~FLAG_MARKED;
                    }
                }
            }
        }
        var it = self.registered_addrs.keyIterator();
        while (it.next()) |addr| {
            self.markHandleValueUnlocked(addr.*.*);
        }
    }

    pub fn markHandle(self: *HandlePool, slot: *HandleSlot) void {
        _ = self;
        slot.slot_flags |= FLAG_MARKED;
    }

    pub fn markHandleValue(self: *HandlePool, c_val: usize) void {
        if ((c_val & HANDLE_TAG) == 0 or (c_val & Value.TAG_MASK) != 0) return;
        self.acquireLock();
        defer self.releaseLock();
        self.markHandleValueUnlocked(c_val);
    }

    pub fn markGlobalValue(self: *HandlePool, c_val: usize) void {
        if ((c_val & HANDLE_TAG) == 0 or (c_val & Value.TAG_MASK) != 0) return;
        self.acquireLock();
        defer self.releaseLock();
        if (self.getSlot(c_val)) |slot| {
            slot.slot_flags |= FLAG_GLOBAL | FLAG_MARKED;
        }
    }

    fn markHandleValueUnlocked(self: *HandlePool, c_val: usize) void {
        if (self.getSlot(c_val)) |slot| {
            slot.slot_flags |= FLAG_MARKED;
        }
    }

    pub fn forEachRoot(self: *HandlePool, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        if (self.active_count == 0) return;
        self.by_value.clearRetainingCapacity();
        for (self.slabs.items, 0..) |slab, slab_i| {
            const base_idx: u32 = @intCast(slab_i << SLAB_SHIFT);
            for (slab, 0..) |*slot, slot_i| {
                if ((slot.slot_flags & FLAG_IN_USE) != 0 and (slot.slot_flags & FLAG_MARKED) != 0) {
                    if (slot.value.isHeapObject()) {
                        visit(ctx, &slot.value);
                        self.by_value.put(self.allocator, slot.value.raw(), base_idx + @as(u32, @intCast(slot_i))) catch @panic("GC OOM");
                    }
                }
            }
        }
    }

    pub fn sweep(self: *HandlePool) void {
        if (self.active_count == 0) return;
        for (self.slabs.items, 0..) |slab, slab_i| {
            const base_idx: u32 = @intCast(slab_i << SLAB_SHIFT);
            for (slab, 0..) |*slot, slot_i| {
                if (slot.slot_flags & FLAG_IN_USE != 0) {
                    if (slot.slot_flags & FLAG_MARKED == 0) {
                        self.releaseIndex(base_idx + @as(u32, @intCast(slot_i)));
                    }
                }
            }
        }
    }
};

const testing = std.testing;
const Process = @import("../process.zig").Process;

test "handle pool allocates index-based handles, deduplicates, and converts back to value" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);
    const rt = proc.runtime();

    var pool = HandlePool.init(mem);
    defer pool.deinit();

    const str = try rt.newString("hello world");
    const c_val = try pool.toCValue(rt, str);

    // First handle is index 0 -> encoded as HANDLE_TAG | (0 << 3)
    try testing.expectEqual(HandlePool.HANDLE_TAG, c_val);
    try testing.expectEqual(@as(usize, 0), c_val & Value.TAG_MASK);
    try testing.expect(pool.isHandleSlot(c_val));
    try testing.expect(!pool.isHandleSlot(c_val + 8)); // index 1 is not in use
    try testing.expect(!pool.isHandleSlot(8)); // small untagged multiple of 8 is not a handle

    // Deduplication: acquiring a handle for the same Value returns the exact same encoded index
    const c_val2 = try pool.toCValue(rt, str);
    try testing.expectEqual(c_val, c_val2);

    // toValue yields the exact original Value
    try testing.expectEqual(str, pool.toValue(c_val));

    // Immediates pass through verbatim without allocating a slot
    const fixnum = Value.fromInt(42);
    const c_fixnum = try pool.toCValue(rt, fixnum);
    try testing.expectEqual(fixnum.raw(), c_fixnum);
    try testing.expect(!pool.isHandleSlot(c_fixnum));
    try testing.expectEqual(fixnum, pool.toValue(c_fixnum));

    // Special constants share ZRuby's native representation
    for ([_]Value{ .qfalse, .qnil, .qtrue, .qundef }) |special| {
        const c_spec = try pool.toCValue(rt, special);
        try testing.expectEqual(special.raw(), c_spec);
        try testing.expectEqual(special, pool.toValue(c_spec));
    }
}

test "handle pool keeps registered addresses alive even when assigned after registration" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);
    const rt = proc.runtime();

    var pool = HandlePool.init(mem);
    defer pool.deinit();

    var global_var: usize = 0;
    try pool.registerAddress(&global_var);

    const str = try rt.newString("registered");
    global_var = try pool.toCValue(rt, str);

    pool.clearMarks();
    pool.sweep();
    try testing.expect(pool.isHandleSlot(global_var));

    pool.unregisterAddress(&global_var);
    pool.clearMarks();
    pool.sweep();
    try testing.expect(!pool.isHandleSlot(global_var));
}

test "handle pool allows concurrent handle acquisition across OS threads" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);
    const rt = proc.runtime();

    var pool = HandlePool.init(mem);
    defer pool.deinit();

    const str = try rt.newString("shared_handle");
    const Worker = struct {
        pool: *HandlePool,
        rt: *Runtime,
        val: Value,
        results: [64]usize = undefined,

        fn run(self: *@This()) void {
            for (&self.results) |*dst| {
                dst.* = self.pool.toCValue(self.rt, self.val) catch unreachable;
            }
        }
    };

    var w1 = Worker{ .pool = &pool, .rt = rt, .val = str };
    var w2 = Worker{ .pool = &pool, .rt = rt, .val = str };
    const t1 = try std.Thread.spawn(.{}, Worker.run, .{&w1});
    const t2 = try std.Thread.spawn(.{}, Worker.run, .{&w2});
    t1.join();
    t2.join();

    const expected = w1.results[0];
    try testing.expect(pool.isHandleSlot(expected));
    try testing.expectEqual(str, pool.toValue(expected));
    for (w1.results, w2.results) |a, b| {
        try testing.expectEqual(expected, a);
        try testing.expectEqual(expected, b);
    }
}
