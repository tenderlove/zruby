const std = @import("std");
const Value = @import("../value.zig").Value;
const Runtime = @import("../runtime.zig").Runtime;
const RString = @import("../string.zig").RString;
const Gc = @import("../gc.zig").Gc;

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
    /// When IN_USE: byte length of owned C string buffer, or element count when
    /// `FLAG_VALUE_BUF` is set.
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
pub const FLAG_FROZEN_CSTR: u32 = 1 << 5;
pub const FLAG_VALUE_BUF: u32 = 1 << 6;
pub const FLAG_FROZEN_VALUE_BUF: u32 = 1 << 7;
/// Transient per-traversal bit used only during STW `VALUE_BUF` walks and cleared before any callback/return.
const FLAG_BUF_VISITED: u32 = 1 << 8;
const FLAG_MASK: u32 = 0xFFFF;
const GEN_SHIFT: u5 = 16;

const empty_values = [_]usize{0};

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
/// C sees false as 0, as extensions written for 0 expect (#323).
pub const c_qfalse: usize = 0;

/// What C sees for an immediate: itself, except `false`, which is `c_qfalse`.
pub fn immediateToC(v: Value) usize {
    return if (v == Value.qfalse) c_qfalse else v.raw();
}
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
    pub const DirtyString = struct {
        idx: u32,
        gen: u16,
    };

    allocator: std.mem.Allocator,
    lock: std.atomic.Mutex = .unlocked,
    slabs: std.ArrayList([]HandleSlot) = .empty,
    by_value: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    registered_addrs: std.AutoHashMapUnmanaged(*usize, void) = .empty,
    freelist_head: u32 = FREE_END,
    active_count: usize = 0,
    value_buf_count: u32 = 0,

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
        slot.slot_flags &= ~(FLAG_RSTRING_PTR | FLAG_FROZEN_CSTR);
        const is_value_buf = (slot.slot_flags & FLAG_VALUE_BUF) != 0;
        if (is_value_buf) {
            slot.slot_flags &= ~(FLAG_VALUE_BUF | FLAG_FROZEN_VALUE_BUF);
            self.value_buf_count -= 1;
        }
        if (slot.slot_flags & FLAG_OWN_BUF != 0 and slot.cstr_buf != 0) {
            const len: usize = slot.cstr_len;
            if (is_value_buf) {
                self.allocator.free(@as([*]usize, @ptrFromInt(slot.cstr_buf))[0..len]);
            } else {
                self.allocator.free(@as([*]u8, @ptrFromInt(slot.cstr_buf))[0 .. len + 1]);
            }
            slot.cstr_buf = 0;
            slot.cstr_len = 0;
            slot.slot_flags &= ~FLAG_OWN_BUF;
        }
    }

    fn flushSlotUnlocked(slot: *HandleSlot, len_override: ?usize, clear_flag: bool) void {
        if (slot.slot_flags & (FLAG_IN_USE | FLAG_RSTRING_PTR) != (FLAG_IN_USE | FLAG_RSTRING_PTR)) return;
        if (slot.cstr_buf != 0 and slot.value.isString() and !slot.value.isFrozen()) {
            const rstr = slot.value.cast(RString);
            const target_len = len_override orelse rstr.byteLen();
            const copy_len = @min(target_len, @min(rstr.capacity(), @as(usize, slot.cstr_len)));
            if (copy_len > 0) {
                const dst = rstr.mutablePtr()[0..copy_len];
                const src = @as([*]const u8, @ptrFromInt(slot.cstr_buf))[0..copy_len];
                if (!std.mem.eql(u8, dst, src)) {
                    @memcpy(dst, src);
                    slot.value.setCoderange(.unknown);
                }
            }
        }
        if (clear_flag) {
            slot.slot_flags &= ~FLAG_RSTRING_PTR;
        }
    }

    /// Copy Ruby's bytes back into a live `RSTRING_PTR` buffer after Ruby code ran,
    /// so pointers C still holds see Ruby's changes and later C writes still flush.
    fn refreshSlotUnlocked(slot: *HandleSlot) void {
        if (slot.slot_flags & (FLAG_IN_USE | FLAG_RSTRING_PTR) != (FLAG_IN_USE | FLAG_RSTRING_PTR)) return;
        if (slot.cstr_buf == 0 or !slot.value.isString()) return;
        const slice = slot.value.cast(RString).slice();
        if (slice.len > slot.cstr_len) {
            // Outgrew the buffer: drop it, like a realloc would. The next RSTRING_PTR makes a new one.
            slot.slot_flags &= ~FLAG_RSTRING_PTR;
            return;
        }
        @memcpy(@as([*]u8, @ptrFromInt(slot.cstr_buf))[0..slice.len], slice);
    }

    fn liveDirtySlot(self: *HandlePool, entry: DirtyString) ?*HandleSlot {
        if (entry.idx >= self.slabs.items.len << SLAB_SHIFT) return null;
        const slot = self.slotAt(entry.idx);
        if (@as(u16, @truncate(slot.slot_flags >> GEN_SHIFT)) != entry.gen) return null;
        return slot;
    }

    /// Before Ruby code runs: copy C's writes into the strings, keeping the buffers live.
    pub fn syncDirty(self: *HandlePool, dirty: []const DirtyString) void {
        self.acquireLock();
        defer self.releaseLock();
        for (dirty) |entry| {
            if (self.liveDirtySlot(entry)) |slot| flushSlotUnlocked(slot, null, false);
        }
    }

    /// After Ruby code returns: copy Ruby's changes back into the buffers C holds.
    pub fn refreshDirty(self: *HandlePool, dirty: []const DirtyString) void {
        self.acquireLock();
        defer self.releaseLock();
        for (dirty) |entry| {
            if (self.liveDirtySlot(entry)) |slot| refreshSlotUnlocked(slot);
        }
    }

    /// On C frame exit: flush the buffers taken since `from` and stop tracking them.
    pub fn flushDirtySince(self: *HandlePool, dirty: *std.ArrayList(DirtyString), from: usize) void {
        if (dirty.items.len <= from) return;
        self.acquireLock();
        defer self.releaseLock();
        for (dirty.items[from..]) |entry| {
            if (self.liveDirtySlot(entry)) |slot| flushSlotUnlocked(slot, null, true);
        }
        dirty.shrinkRetainingCapacity(from);
    }

    /// Flush any in-place C writes for `c_str` back into the live `RString` and
    /// clear `FLAG_RSTRING_PTR` (keeping `cstr_buf` allocated so pointers into it
    /// remain valid during the caller's mutation, e.g. `rb_str_cat(s, RSTRING_PTR(s), ...)`).
    pub fn flushStringPtr(self: *HandlePool, c_str: usize, len_override: ?usize) void {
        self.acquireLock();
        defer self.releaseLock();
        const slot = self.getSlot(c_str) orelse return;
        flushSlotUnlocked(slot, len_override, true);
    }

    /// Copy in-place C writes for `c_str` into the live `RString`, keeping the
    /// `RSTRING_PTR` buffer live.
    pub fn syncStringPtr(self: *HandlePool, c_str: usize, len_override: ?usize) void {
        self.acquireLock();
        defer self.releaseLock();
        const slot = self.getSlot(c_str) orelse return;
        flushSlotUnlocked(slot, len_override, false);
    }

    pub fn rstringPtr(self: *HandlePool, rt: *Runtime, c_val: usize, val: Value) !?[*]u8 {
        const idx = decodeHandle(c_val) orelse return val.cast(RString).mutablePtr();
        var record_dirty: ?DirtyString = null;
        const ptr: [*]u8 = blk: {
            self.acquireLock();
            defer self.releaseLock();
            const slot = self.getSlot(c_val) orelse return val.cast(RString).mutablePtr();
            const rstr = val.cast(RString);
            if (val.isFrozen()) {
                if (slot.slot_flags & FLAG_FROZEN_CSTR != 0 and slot.cstr_buf != 0) {
                    break :blk @ptrFromInt(slot.cstr_buf);
                }
                const cstr = try self.setOwnedCStr(slot, rstr.slice());
                slot.slot_flags |= FLAG_FROZEN_CSTR;
                break :blk @constCast(cstr);
            }
            if (slot.slot_flags & FLAG_RSTRING_PTR != 0 and slot.cstr_buf != 0) {
                break :blk @ptrFromInt(slot.cstr_buf);
            }
            const slice = rstr.slice();
            const alloc_len = @max(slice.len, rstr.capacity());
            self.freeOwnedBuf(slot);
            const buf = try self.allocator.alloc(u8, alloc_len + 1);
            if (slice.len > 0) @memcpy(buf[0..slice.len], slice);
            @memset(buf[slice.len .. alloc_len + 1], 0);
            slot.cstr_buf = @intFromPtr(buf.ptr);
            slot.cstr_len = @intCast(alloc_len);
            slot.slot_flags |= FLAG_OWN_BUF | FLAG_RSTRING_PTR;
            record_dirty = .{ .idx = idx, .gen = @truncate(slot.slot_flags >> GEN_SHIFT) };
            break :blk buf.ptr;
        };
        if (record_dirty) |entry| {
            try rt.ec().c_dirty_strings.append(rt.mem, entry);
        }
        return ptr;
    }

    /// Return a NUL-terminated buffer for `StringValueCStr` without freeing an
    /// active `FLAG_FROZEN_CSTR` or `FLAG_RSTRING_PTR` buffer out from under
    /// existing `RSTRING_PTR` holders (including concurrent Ractors on frozen strings).
    pub fn stringValueCStr(self: *HandlePool, c_val: usize, val: Value) !?[*:0]const u8 {
        self.acquireLock();
        defer self.releaseLock();
        const slot = self.getSlot(c_val) orelse return null;
        const slice = val.cast(RString).slice();
        if (val.isFrozen()) {
            if (slot.slot_flags & FLAG_FROZEN_CSTR != 0 and slot.cstr_buf != 0) {
                return @ptrFromInt(slot.cstr_buf);
            }
            const cstr = try self.setOwnedCStr(slot, slice);
            slot.slot_flags |= FLAG_FROZEN_CSTR;
            return cstr;
        }
        if (slot.slot_flags & FLAG_RSTRING_PTR != 0 and slot.cstr_buf != 0 and slot.cstr_len >= slice.len) {
            const buf: [*]u8 = @ptrFromInt(slot.cstr_buf);
            buf[slice.len] = 0;
            return @ptrCast(buf);
        }
        return try self.setOwnedCStr(slot, slice);
    }

    pub fn setSlotCStr(self: *HandlePool, c_val: usize, bytes: []const u8) !?[*:0]const u8 {
        self.acquireLock();
        defer self.releaseLock();
        const slot = self.getSlot(c_val) orelse return null;
        return try self.setOwnedCStr(slot, bytes);
    }

    fn entryMatchesUnlocked(self: *const HandlePool, c_val: usize, v: Value) bool {
        if (!v.isHeapObject()) return c_val == immediateToC(v);
        const slot = self.getSlot(c_val) orelse return false;
        return slot.value == v;
    }

    fn toCValueUnlocked(self: *HandlePool, val: Value) !usize {
        if (!val.isHeapObject()) return immediateToC(val);
        const idx = try self.acquireIndexUnlocked(val);
        return encodeHandle(idx);
    }

    /// Materialize an 8-byte aligned `const VALUE *` buffer for `RARRAY_CONST_PTR`.
    /// Element handles stored in the buffer are kept rooted while `c_val` is marked.
    pub fn rarrayConstPtr(
        self: *HandlePool,
        _: *Runtime,
        c_val: usize,
        items: []const Value,
        is_frozen: bool,
    ) !?[*]const usize {
        self.acquireLock();
        defer self.releaseLock();
        const slot = self.getSlot(c_val) orelse return null;
        if (items.len == 0) {
            if (slot.slot_flags & FLAG_VALUE_BUF != 0) {
                self.freeOwnedBuf(slot);
            }
            return &empty_values;
        }
        if (is_frozen and (slot.slot_flags & FLAG_FROZEN_VALUE_BUF) != 0 and slot.cstr_buf != 0) {
            return @ptrFromInt(slot.cstr_buf);
        }
        if ((slot.slot_flags & FLAG_VALUE_BUF) != 0 and slot.cstr_buf != 0 and slot.cstr_len == items.len) {
            const out: [*]usize = @ptrFromInt(slot.cstr_buf);
            for (items, 0..) |v, i| {
                if (!self.entryMatchesUnlocked(out[i], v)) {
                    out[i] = try self.toCValueUnlocked(v);
                }
            }
            if (is_frozen) slot.slot_flags |= FLAG_FROZEN_VALUE_BUF;
            return out;
        }
        if (items.len > std.math.maxInt(u32)) return error.OutOfMemory;
        const buf = try self.allocator.alloc(usize, items.len);
        errdefer self.allocator.free(buf);
        for (items, 0..) |v, i| {
            buf[i] = try self.toCValueUnlocked(v);
        }
        self.freeOwnedBuf(slot);
        slot.cstr_buf = @intFromPtr(buf.ptr);
        slot.cstr_len = @intCast(items.len);
        slot.slot_flags |= FLAG_OWN_BUF | FLAG_VALUE_BUF | (if (is_frozen) FLAG_FROZEN_VALUE_BUF else 0);
        self.value_buf_count += 1;
        return buf.ptr;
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

    pub fn acquireIndex(self: *HandlePool, _: *Runtime, val: Value) !u32 {
        self.acquireLock();
        defer self.releaseLock();
        return self.acquireIndexUnlocked(val);
    }

    pub fn acquireGlobalIndex(self: *HandlePool, _: *Runtime, val: Value) !u32 {
        self.acquireLock();
        defer self.releaseLock();
        const idx = try self.acquireIndexUnlocked(val);
        self.slotAt(idx).slot_flags |= FLAG_GLOBAL | FLAG_MARKED;
        return idx;
    }

    fn acquireIndexUnlocked(self: *HandlePool, val: Value) !u32 {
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
        const gen = slot.slot_flags & ~FLAG_MASK;
        self.freelist_head = slot.cstr_len;
        slot.* = .{
            .value = val,
            .cstr_buf = 0,
            .cstr_len = 0,
            .slot_flags = gen | FLAG_IN_USE | FLAG_MARKED,
        };
        try self.by_value.put(self.allocator, val.raw(), idx);
        self.active_count += 1;
        return idx;
    }

    pub fn acquire(self: *HandlePool, _: *Runtime, val: Value) !*HandleSlot {
        self.acquireLock();
        defer self.releaseLock();
        const idx = try self.acquireIndexUnlocked(val);
        return self.slotAt(idx);
    }

    fn releaseSlotWithoutMap(self: *HandlePool, slot: *HandleSlot, idx: u32) void {
        self.freeOwnedBuf(slot);
        const next_gen: u32 = @as(u32, @as(u16, @truncate(slot.slot_flags >> GEN_SHIFT)) +% 1) << GEN_SHIFT;
        slot.value = Value.absent;
        slot.cstr_len = self.freelist_head;
        slot.slot_flags = next_gen;
        self.freelist_head = idx;
        if (self.active_count > 0) self.active_count -= 1;
    }

    pub fn releaseIndex(self: *HandlePool, idx: u32) void {
        const slot = self.slotAt(idx);
        _ = self.by_value.remove(slot.value.raw());
        self.releaseSlotWithoutMap(slot, idx);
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

    pub fn toCValue(self: *HandlePool, _: *Runtime, val: Value) !usize {
        if (!val.isHeapObject()) return immediateToC(val);
        self.acquireLock();
        defer self.releaseLock();
        const idx = try self.acquireIndexUnlocked(val);
        return encodeHandle(idx);
    }

    /// `toCValue` during a collection. `val` can be an object's old address or its new
    /// one, and `by_value` has both (`objectMoved`).
    pub fn toCValueWhileMarking(self: *HandlePool, val: Value) usize {
        if (!val.isHeapObject()) return immediateToC(val);
        self.acquireLock();
        defer self.releaseLock();
        const idx = self.by_value.get(val.raw()) orelse
            (self.acquireIndexUnlocked(Gc.forwarded(val)) catch @panic("GC OOM"));
        return encodeHandle(idx);
    }

    /// The collector moved an object. Keeps `by_value` finding its handle at either
    /// address until `afterCollect` rebuilds it.
    pub fn objectMoved(self: *HandlePool, from: usize, to: usize) void {
        if (self.active_count == 0) return;
        const idx = self.by_value.get(from) orelse return;
        self.by_value.put(self.allocator, to, idx) catch @panic("GC OOM");
    }

    pub fn toGlobalCValue(self: *HandlePool, _: *Runtime, val: Value) !usize {
        if (!val.isHeapObject()) return immediateToC(val);
        self.acquireLock();
        defer self.releaseLock();
        const idx = try self.acquireIndexUnlocked(val);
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

    /// Mark a handle discovered on a C stack during stop-the-world root scanning
    /// (caller guarantees no mutators are running).
    pub fn markHandleValueUnlocked(self: *HandlePool, c_val: usize) void {
        if ((c_val & HANDLE_TAG) == 0 or (c_val & Value.TAG_MASK) != 0) return;
        if (self.getSlot(c_val)) |slot| {
            slot.slot_flags |= FLAG_MARKED;
        }
    }

    /// Mark and trace a handle discovered during heap tracing (e.g. on a
    /// suspended Fiber's C stack), after `HandlePool.forEachRoot` has already run.
    /// Does not mutate `by_value`; `afterCollect()` rebuilds `by_value` once all
    /// forwarding/relocation finishes.
    pub fn visitHandleValue(self: *HandlePool, c_val: usize, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        if ((c_val & HANDLE_TAG) == 0 or (c_val & Value.TAG_MASK) != 0) return;
        const slot = self.getSlot(c_val) orelse return;
        if ((slot.slot_flags & FLAG_VALUE_BUF) != 0 and slot.cstr_buf != 0 and slot.cstr_len != 0) {
            const Adapter = struct {
                fn call(raw_ctx: *anyopaque, val: *Value) void {
                    const typed: @TypeOf(ctx) = @ptrCast(@alignCast(raw_ctx));
                    visit(typed, val);
                }
            };
            self.markAndVisitHandle(c_val, @ptrCast(ctx), Adapter.call);
            return;
        }
        slot.slot_flags |= FLAG_MARKED;
        if (slot.value.isHeapObject()) {
            visit(ctx, &slot.value);
        }
    }

    pub fn markGlobalValue(self: *HandlePool, c_val: usize) void {
        if ((c_val & HANDLE_TAG) == 0 or (c_val & Value.TAG_MASK) != 0) return;
        self.acquireLock();
        defer self.releaseLock();
        if (self.getSlot(c_val)) |slot| {
            slot.slot_flags |= FLAG_GLOBAL | FLAG_MARKED;
        }
    }

    fn markAndVisitOne(
        slot: *HandleSlot,
        visit_ctx: ?*anyopaque,
        visit: ?*const fn (*anyopaque, *Value) void,
    ) void {
        slot.slot_flags |= FLAG_MARKED;
        if (visit) |vfn| {
            if (slot.value.isHeapObject()) {
                vfn(visit_ctx.?, &slot.value);
            }
        }
    }

    /// Mark and optionally visit `c_val` during `RData.dmark` (`rb_gc_mark`),
    /// transitively visiting any element handles stored in `FLAG_VALUE_BUF`
    /// buffers iteratively, with cycle/DAG deduplication and full re-entrancy
    /// safety (all transient bits are cleared before any `visit` callback runs).
    pub fn markAndVisitHandle(
        self: *HandlePool,
        c_val: usize,
        visit_ctx: ?*anyopaque,
        visit: ?*const fn (*anyopaque, *Value) void,
    ) void {
        const idx = decodeHandle(c_val) orelse return;
        const slot = self.getSlot(c_val) orelse return;
        if ((slot.slot_flags & FLAG_VALUE_BUF) == 0 or slot.cstr_buf == 0 or slot.cstr_len == 0) {
            markAndVisitOne(slot, visit_ctx, visit);
            return;
        }

        // Phase 1: Pure HandlePool BFS with zero `visit` callbacks (cannot re-enter).
        var stack_buf: [64]u32 = undefined;
        var heap_buf: std.ArrayList(u32) = .empty;
        defer heap_buf.deinit(self.allocator);
        var len: usize = 0;

        slot.slot_flags |= FLAG_BUF_VISITED;
        stack_buf[0] = idx;
        len = 1;

        var head: usize = 0;
        while (head < len) : (head += 1) {
            const cur_idx = if (heap_buf.items.len != 0) heap_buf.items[head] else stack_buf[head];
            const cur = self.slotAt(cur_idx);
            if ((cur.slot_flags & FLAG_VALUE_BUF) == 0 or cur.cstr_buf == 0 or cur.cstr_len == 0) continue;
            const buf: [*]const usize = @ptrFromInt(cur.cstr_buf);
            for (buf[0..cur.cstr_len]) |elem_c_val| {
                const elem_idx = decodeHandle(elem_c_val) orelse continue;
                const elem_slot = self.getSlot(elem_c_val) orelse continue;
                if ((elem_slot.slot_flags & FLAG_BUF_VISITED) != 0) continue;
                elem_slot.slot_flags |= FLAG_BUF_VISITED;
                if (heap_buf.items.len != 0) {
                    heap_buf.append(self.allocator, elem_idx) catch @panic("GC OOM");
                } else if (len < stack_buf.len) {
                    stack_buf[len] = elem_idx;
                } else {
                    heap_buf.ensureTotalCapacity(self.allocator, stack_buf.len * 2) catch @panic("GC OOM");
                    heap_buf.appendSliceAssumeCapacity(&stack_buf);
                    heap_buf.appendAssumeCapacity(elem_idx);
                }
                len += 1;
            }
        }

        const collected: []const u32 = if (heap_buf.items.len != 0) heap_buf.items else stack_buf[0..len];
        for (collected) |cur_idx| {
            self.slotAt(cur_idx).slot_flags &= ~FLAG_BUF_VISITED;
        }

        // Phase 2: All transient bits are cleared, so `visit` may safely re-enter
        // `rb_gc_mark` (e.g. `-Dgc-verify-barriers` calling `verifyEdges` during `Gc.copy`).
        for (collected) |cur_idx| {
            markAndVisitOne(self.slotAt(cur_idx), visit_ctx, visit);
        }
    }

    /// Transitively mark every element handle stored in marked `FLAG_VALUE_BUF`
    /// buffers (iterative, zero-allocation, cycle-safe, scans each buffer once).
    fn propagateValueBufMarks(self: *HandlePool) void {
        if (self.value_buf_count == 0) return;
        var changed = true;
        while (changed) {
            changed = false;
            for (self.slabs.items) |slab| {
                for (slab) |*slot| {
                    const want = FLAG_IN_USE | FLAG_MARKED | FLAG_VALUE_BUF;
                    if (slot.slot_flags & (want | FLAG_BUF_VISITED) != want) continue;
                    slot.slot_flags |= FLAG_BUF_VISITED;
                    if (slot.cstr_buf == 0 or slot.cstr_len == 0) continue;
                    const buf: [*]const usize = @ptrFromInt(slot.cstr_buf);
                    for (buf[0..slot.cstr_len]) |elem_c_val| {
                        if (self.getSlot(elem_c_val)) |elem_slot| {
                            if (elem_slot.slot_flags & FLAG_MARKED == 0) {
                                elem_slot.slot_flags |= FLAG_MARKED;
                                if (elem_slot.slot_flags & FLAG_VALUE_BUF != 0) {
                                    changed = true;
                                }
                            }
                        }
                    }
                }
            }
        }
        for (self.slabs.items) |slab| {
            for (slab) |*slot| {
                slot.slot_flags &= ~FLAG_BUF_VISITED;
            }
        }
    }
    /// A marked handle (on a C stack, marked by a `dmark`, or global) is a root. An
    /// unmarked one is a weak reference, recorded with `gc`: C can keep a VALUE in
    /// memory no collector sees, alive through some other path (nokogiri keeps a
    /// node's in `node->_private` while a Ruby Array holds the node), so the handle
    /// lasts exactly as long as its object, which `afterCollect` then finds out.
    /// Without `weak`, the walk isn't a collection (it only forwards moved objects),
    /// so every handle is visited.
    pub fn forEachRoot(self: *HandlePool, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void, weak: ?*Gc) void {
        if (self.active_count == 0) return;
        self.propagateValueBufMarks();
        for (self.slabs.items) |slab| {
            for (slab) |*slot| {
                if ((slot.slot_flags & FLAG_IN_USE) == 0 or !slot.value.isHeapObject()) continue;
                if ((slot.slot_flags & FLAG_MARKED) == 0) {
                    if (weak) |gc| {
                        gc.recordWeakRoot(&slot.value);
                        continue;
                    }
                }
                visit(ctx, &slot.value);
            }
        }
    }

    /// Post-collection maintenance, run once all tracing and relocation have
    /// finished while the world is still stopped. Frees the weak handles whose
    /// objects died, and rebuilds `by_value` in one allocation-free pass from the
    /// final post-relocation `slot.value` addresses.
    pub fn afterCollect(self: *HandlePool) void {
        if (self.active_count == 0) return;
        self.by_value.clearRetainingCapacity();
        for (self.slabs.items, 0..) |slab, slab_i| {
            const base_idx: u32 = @intCast(slab_i << SLAB_SHIFT);
            for (slab, 0..) |*slot, slot_i| {
                if (slot.slot_flags & FLAG_IN_USE == 0) continue;
                const idx = base_idx + @as(u32, @intCast(slot_i));
                // Only heap objects get handles, so one that no longer holds one was
                // a weak handle whose object the collector found dead.
                if (!slot.value.isHeapObject()) {
                    self.releaseSlotWithoutMap(slot, idx);
                } else {
                    // Every surviving active slot was already present in `by_value`
                    // before `clearRetainingCapacity`, so capacity is guaranteed.
                    self.by_value.putAssumeCapacity(slot.value.raw(), idx);
                }
            }
        }
    }

    pub fn sweep(self: *HandlePool) void {
        self.afterCollect();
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

    // Special constants share ZRuby's native representation, except `false`, which
    // C sees as 0 so `if (v)` and `RTEST` agree.
    for ([_]Value{ .qnil, .qtrue, .qundef }) |special| {
        const c_spec = try pool.toCValue(rt, special);
        try testing.expectEqual(special.raw(), c_spec);
        try testing.expectEqual(special, pool.toValue(c_spec));
    }
    try testing.expectEqual(c_qfalse, try pool.toCValue(rt, Value.qfalse));
    try testing.expectEqual(Value.qfalse, pool.toValue(c_qfalse));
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

    // Unregistered, it is a weak handle: freed once a collection finds its object
    // dead, which is the collector clearing the slot.
    pool.unregisterAddress(&global_var);
    pool.clearMarks();
    pool.sweep();
    try testing.expect(pool.isHandleSlot(global_var));
    pool.getSlot(global_var).?.value = Value.qnil;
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

test "handle pool sweeps unreachable handles and preserves deduplication across GC.start" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);
    const rt = proc.runtime();
    const pool = &rt.shared.c_handles;

    const baseline = pool.active_count;

    // Acquire the rooted handle first so allocating `tmp_str` below cannot sweep
    // an unrooted `tmp_handle` before `GC.start` under `-Dgc-stress`.
    var rooted_handle: usize = 0;
    try pool.registerAddress(&rooted_handle);
    defer pool.unregisterAddress(&rooted_handle);
    const live_str = try rt.newString("survivor");
    rooted_handle = try pool.toCValue(rt, live_str);
    try testing.expectEqual(baseline + 1, pool.active_count);

    // Acquire an unrooted temporary handle with an owned C string buffer.
    const tmp_str = try rt.newString("ephemeral");
    const tmp_handle = try pool.toCValue(rt, tmp_str);
    _ = try pool.setSlotCStr(tmp_handle, "ephemeral");
    try testing.expect(pool.isHandleSlot(tmp_handle));
    try testing.expectEqual(baseline + 2, pool.active_count);

    // Full-heap collection sweeps `tmp_handle` (and frees its owned cstr_buf)
    // while keeping `rooted_handle` alive and updating `by_value` after relocation.
    _ = try proc.evalString(mem, "GC.start");

    try testing.expect(!pool.isHandleSlot(tmp_handle));
    try testing.expect(pool.isHandleSlot(rooted_handle));
    try testing.expectEqual(baseline + 1, pool.active_count);

    // Deduplication must return the exact same handle for the post-GC object address.
    const moved_val = pool.toValue(rooted_handle);
    try testing.expectEqualStrings("survivor", moved_val.cast(RString).slice());
    try testing.expectEqual(rooted_handle, try pool.toCValue(rt, moved_val));
}

test "an unmarked handle lives as long as its object and follows it when it moves" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);
    const rt = proc.runtime();
    const pool = &rt.shared.c_handles;

    // Only the scope keeps the string alive; nothing roots or marks its handle, as
    // when C keeps the VALUE somewhere ZRuby never scans.
    const scope = rt.newScope();
    const str = scope.holdRef(try rt.newString("held elsewhere"));
    const handle = try pool.toCValue(rt, str.get());

    _ = try proc.evalString(mem, "GC.start");
    try testing.expect(pool.isHandleSlot(handle));
    try testing.expectEqual(str.get(), pool.toValue(handle));
    try testing.expectEqual(handle, try pool.toCValue(rt, str.get()));

    // Once nothing else holds the object, a collection frees the handle too.
    scope.release();
    _ = try proc.evalString(mem, "GC.start");
    try testing.expect(!pool.isHandleSlot(handle));
}

test "handle pool rebuilds by_value after deferred relocation and preserves handles on minor GC" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);
    const rt = proc.runtime();

    var pool = HandlePool.init(mem);
    defer pool.deinit();

    const scope = rt.newScope();
    defer scope.release();
    const s1 = scope.holdRef(try rt.newString("first"));
    const s2 = scope.holdRef(try rt.newString("second"));
    const h1 = try pool.toCValue(rt, s1.get());

    // Simulate MMTk's deferred relocation: `forEachRoot` records the slot address,
    // then the collector moves the object and updates `slot.*` before `afterCollect`.
    var recorded_slot: ?*Value = null;
    const Recorder = struct {
        slot: *?*Value,
        fn visit(self: *@This(), s: *Value) void {
            self.slot.* = s;
        }
    };
    var rec = Recorder{ .slot = &recorded_slot };
    pool.forEachRoot(&rec, Recorder.visit, rt.heap.gc);
    try testing.expect(recorded_slot != null);
    recorded_slot.?.* = s2.get();

    // Unmarked, the handle is weak: it lives while its object does, and `by_value`
    // re-keys to the object's new address.
    pool.clearMarks();
    pool.afterCollect();
    try testing.expect(pool.isHandleSlot(h1));
    try testing.expectEqual(h1, try pool.toCValue(rt, s2.get()));
    try testing.expect(pool.by_value.get(s1.get().raw()) == null);
}

test "handle pool keeps RData dmark handles alive across GC.start and sweeps them when dead" {
    const data_mod = @import("../data.zig");
    const bridge = @import("bridge.zig");

    const Holder = struct {
        handle: usize = 0,
        fn dmark(ptr: ?*anyopaque) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(ptr orelse return));
            bridge.rb_gc_mark(self.handle);
        }
    };

    const dtype = data_mod.CRbDataType{
        .wrap_struct_name = "handle_pool_test_rdata",
        .function = .{ .dmark = Holder.dmark, .dfree = null, .dsize = null },
    };

    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);
    const rt = proc.runtime();
    const pool = &rt.shared.c_handles;

    var holder = Holder{};
    const sym = try rt.intern("$handle_pool_rdata_test");
    {
        const scope = rt.newScope();
        defer scope.release();
        const rdata = scope.holdRef(try data_mod.RData.initCExt(rt, rt.cObject, &dtype, &holder));
        const str = try rt.newString("marked_by_rdata");
        holder.handle = try pool.toCValue(rt, str);
        try rt.globalSet(sym, rdata.get());
    }

    // While the RData is reachable, dmark -> rb_gc_mark keeps the handle alive
    // (even on MMTk's GC worker thread) and preserves post-GC deduplication.
    _ = try proc.evalString(mem, "GC.start");
    try testing.expect(pool.isHandleSlot(holder.handle));
    const moved = pool.toValue(holder.handle);
    try testing.expectEqualStrings("marked_by_rdata", moved.cast(RString).slice());
    try testing.expectEqual(holder.handle, try pool.toCValue(rt, moved));

    // Once the RData becomes unreachable, the next major GC sweeps the handle.
    try rt.globalSet(sym, Value.qnil);
    _ = try proc.evalString(mem, "GC.start");
    try testing.expect(!pool.isHandleSlot(holder.handle));
}
