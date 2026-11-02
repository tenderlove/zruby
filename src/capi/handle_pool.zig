const std = @import("std");
const Value = @import("../value.zig").Value;
const Runtime = @import("../runtime.zig").Runtime;

/// A stable 64-byte handle slot handed to C code as `VALUE`.
///
/// Layout matches CRuby's `struct RString` / `struct RBasic` layout so that
/// C inline macros (`RBASIC`, `RB_TYPE_P`, `RSTRING_PTR`, `RSTRING_LEN`) work directly:
///
///   offset  0: flags (8 bytes) -> `RBasic.flags` with type tag and `RSTRING_NOEMBED`
///   offset  8: klass (8 bytes) -> `RBasic.klass` (class or module)
///   offset 16: len   (8 bytes) -> `RString.len` (string byte length)
///   offset 24: ptr   (8 bytes) -> `RString.as.heap.ptr` (pointer to string bytes)
///   offset 32: value (8 bytes) -> the actual moving GC `Value`
///   offset 40: next  (8 bytes) -> freelist pointer
///   offset 48: slot_flags (4 bytes) -> IN_USE, MARKED, GLOBAL
///   offset 52: generation (4 bytes)
///   offset 56: _pad (8 bytes)
pub const HandleSlot = extern struct {
    flags: usize = 0,
    klass: usize = 0,
    len: usize = 0,
    ptr: usize = 0,
    value: Value = Value.absent,
    next: ?*HandleSlot = null,
    slot_flags: u32 = 0,
    generation: u32 = 0,
    _pad: u64 = 0,

    comptime {
        std.debug.assert(@sizeOf(HandleSlot) == 64);
        std.debug.assert(@alignOf(HandleSlot) == 8);
    }
};

pub const FLAG_IN_USE: u32 = 1 << 0;
pub const FLAG_MARKED: u32 = 1 << 1;
pub const FLAG_GLOBAL: u32 = 1 << 2;
pub const FLAG_OWN_BUF: u32 = 1 << 3;

pub const CRUBY_Qfalse: usize = 0x00;
pub const CRUBY_Qnil: usize = 0x04;
pub const CRUBY_Qtrue: usize = 0x14;
pub const CRUBY_Qundef: usize = 0x24;

// CRuby value types and flags matching ruby.h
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

pub const RSTRING_NOEMBED: usize = 1 << 13;

pub const HandlePool = struct {
    allocator: std.mem.Allocator,
    slabs: std.ArrayList(Slab) = .empty,
    freelist: ?*HandleSlot = null,
    active_count: usize = 0,

    pub const Slab = struct {
        slots: []HandleSlot,
        start: usize,
        end: usize,
    };

    pub const SLAB_CAPACITY = 1024; // 64KB per slab

    pub fn init(allocator: std.mem.Allocator) HandlePool {
        return .{
            .allocator = allocator,
            .slabs = .empty,
        };
    }

    pub fn deinit(self: *HandlePool) void {
        for (self.slabs.items) |slab| {
            for (slab.slots) |*slot| {
                if (slot.slot_flags & FLAG_OWN_BUF != 0 and slot.ptr != 0) {
                    self.allocator.free(@as([*]u8, @ptrFromInt(slot.ptr))[0 .. slot.len + 1]);
                }
            }
            self.allocator.free(slab.slots);
        }
        self.slabs.deinit(self.allocator);
    }

    fn grow(self: *HandlePool) !void {
        const slots = try self.allocator.alloc(HandleSlot, SLAB_CAPACITY);
        const start = @intFromPtr(slots.ptr);
        const end = start + SLAB_CAPACITY * @sizeOf(HandleSlot);

        for (0..SLAB_CAPACITY) |i| {
            slots[i] = .{
                .next = if (i + 1 < SLAB_CAPACITY) &slots[i + 1] else self.freelist,
            };
        }
        self.freelist = &slots[0];
        try self.slabs.append(self.allocator, .{
            .slots = slots,
            .start = start,
            .end = end,
        });
    }

    pub fn acquire(self: *HandlePool, rt: *Runtime, val: Value) !*HandleSlot {
        if (self.freelist == null) {
            try self.grow();
        }
        const slot = self.freelist.?;
        self.freelist = slot.next;
        slot.next = null;
        slot.slot_flags = FLAG_IN_USE | FLAG_MARKED;
        slot.value = val;
        self.updateSlot(rt, slot, val);
        self.active_count += 1;
        return slot;
    }

    pub fn updateSlot(self: *HandlePool, rt: *Runtime, slot: *HandleSlot, val: Value) void {
        _ = self;
        slot.value = val;
        if (!val.isHeapObject()) {
            slot.flags = 0;
            slot.klass = 0;
            slot.len = 0;
            slot.ptr = 0;
            return;
        }

        const RString = @import("../string.zig").RString;
        if (val.isString()) {
            const rstr = val.cast(RString);
            const slice = rstr.slice();
            slot.flags = RUBY_T_STRING | RSTRING_NOEMBED;
            slot.klass = @intFromEnum(rt.cString);
            slot.len = slice.len;
            if (slot.slot_flags & FLAG_OWN_BUF == 0) {
                slot.ptr = @intFromPtr(slice.ptr);
            }
        } else if (val.isClass()) {
            slot.flags = RUBY_T_CLASS;
            slot.klass = @intFromEnum(rt.cClass);
            slot.len = 0;
            slot.ptr = 0;
        } else if (val.isModule()) {
            slot.flags = RUBY_T_MODULE;
            slot.klass = @intFromEnum(rt.cModule);
            slot.len = 0;
            slot.ptr = 0;
        } else if (val.isArray()) {
            slot.flags = RUBY_T_ARRAY;
            slot.klass = @intFromEnum(rt.cArray);
            slot.len = 0;
            slot.ptr = 0;
        } else if (val.isHash()) {
            slot.flags = RUBY_T_HASH;
            slot.klass = @intFromEnum(rt.cHash);
            slot.len = 0;
            slot.ptr = 0;
        } else if (val.isData()) {
            slot.flags = RUBY_T_DATA;
            slot.klass = @intFromEnum(rt.classOf(val));
            slot.len = 0;
            slot.ptr = 0;
        } else {
            slot.flags = RUBY_T_OBJECT;
            slot.klass = @intFromEnum(rt.classOf(val));
            slot.len = 0;
            slot.ptr = 0;
        }
    }

    pub fn release(self: *HandlePool, slot: *HandleSlot) void {
        if (slot.slot_flags & FLAG_OWN_BUF != 0 and slot.ptr != 0) {
            self.allocator.free(@as([*]u8, @ptrFromInt(slot.ptr))[0 .. slot.len + 1]);
        }
        slot.value = Value.absent;
        slot.slot_flags = 0;
        slot.flags = 0;
        slot.klass = 0;
        slot.len = 0;
        slot.ptr = 0;
        slot.next = self.freelist;
        self.freelist = slot;
        if (self.active_count > 0) self.active_count -= 1;
    }

    pub fn isHandleSlot(self: *const HandlePool, addr: usize) bool {
        if (addr & (@alignOf(HandleSlot) - 1) != 0) return false;
        for (self.slabs.items) |slab| {
            if (addr >= slab.start and addr < slab.end) {
                const slot: *const HandleSlot = @ptrFromInt(addr);
                return (slot.slot_flags & FLAG_IN_USE) != 0;
            }
        }
        return false;
    }

    pub inline fn isImmediate(c_val: usize) bool {
        return c_val == CRUBY_Qfalse or c_val == CRUBY_Qnil or c_val == CRUBY_Qtrue or c_val == CRUBY_Qundef or (c_val & Value.TAG_MASK) != 0;
    }

    pub inline fn toValue(self: *const HandlePool, c_val: usize) Value {
        _ = self;
        return switch (c_val) {
            CRUBY_Qfalse => .qfalse,
            CRUBY_Qnil => .qnil,
            CRUBY_Qtrue => .qtrue,
            CRUBY_Qundef => .qundef,
            else => {
                if ((c_val & Value.TAG_MASK) != 0) return @enumFromInt(c_val);
                const slot: *const HandleSlot = @ptrFromInt(c_val);
                return slot.value;
            },
        };
    }

    pub fn toCValue(self: *HandlePool, rt: *Runtime, val: Value) !usize {
        return switch (val) {
            .qfalse => CRUBY_Qfalse,
            .qnil => CRUBY_Qnil,
            .qtrue => CRUBY_Qtrue,
            .qundef => CRUBY_Qundef,
            else => {
                if (!val.isHeapObject()) return @intFromEnum(val);
                const slot = try self.acquire(rt, val);
                return @intFromPtr(slot);
            },
        };
    }

    pub fn clearMarks(self: *HandlePool) void {
        if (self.active_count == 0) return;
        for (self.slabs.items) |slab| {
            for (slab.slots) |*slot| {
                if (slot.slot_flags & FLAG_IN_USE != 0) {
                    if (slot.slot_flags & FLAG_GLOBAL == 0) {
                        slot.slot_flags &= ~FLAG_MARKED;
                    }
                }
            }
        }
    }

    pub fn markHandle(self: *HandlePool, slot: *HandleSlot) void {
        _ = self;
        slot.slot_flags |= FLAG_MARKED;
    }

    pub fn forEachRoot(self: *HandlePool, rt: *Runtime, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        if (self.active_count == 0) return;
        for (self.slabs.items) |slab| {
            for (slab.slots) |*slot| {
                if ((slot.slot_flags & FLAG_IN_USE) != 0 and (slot.slot_flags & FLAG_MARKED) != 0) {
                    if (slot.value.isHeapObject()) {
                        visit(ctx, &slot.value);
                        self.updateSlot(rt, slot, slot.value);
                    }
                }
            }
        }
    }

    pub fn refreshAllSlots(self: *HandlePool, rt: *Runtime) void {
        if (self.active_count == 0) return;
        for (self.slabs.items) |slab| {
            for (slab.slots) |*slot| {
                if ((slot.slot_flags & FLAG_IN_USE) != 0) {
                    if (slot.value.isHeapObject()) {
                        self.updateSlot(rt, slot, slot.value);
                    }
                }
            }
        }
    }

    pub fn sweep(self: *HandlePool) void {
        if (self.active_count == 0) return;
        for (self.slabs.items) |slab| {
            for (slab.slots) |*slot| {
                if (slot.slot_flags & FLAG_IN_USE != 0) {
                    if (slot.slot_flags & FLAG_MARKED != 0) {
                        // Mark bit remains active or can be cleared at start of next cycle
                    } else {
                        self.release(slot);
                    }
                }
            }
        }
    }
};

const testing = std.testing;
const Process = @import("../process.zig").Process;

test "handle pool allocates 64-byte slots, updates string fields, and converts back to value" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);
    const rt = proc.runtime();

    var pool = HandlePool.init(mem);
    defer pool.deinit();

    const str = try rt.newString("hello world");
    const c_val = try pool.toCValue(rt, str);

    // C value is a pointer with low 3 bits clear
    try testing.expectEqual(@as(usize, 0), c_val & Value.TAG_MASK);
    try testing.expect(pool.isHandleSlot(c_val));

    const slot: *HandleSlot = @ptrFromInt(c_val);
    try testing.expectEqual(RUBY_T_STRING | RSTRING_NOEMBED, slot.flags);
    try testing.expectEqual(@as(usize, 11), slot.len);
    try testing.expectEqualStrings("hello world", @as([*]const u8, @ptrFromInt(slot.ptr))[0..slot.len]);

    // toValue yields the exact original Value
    try testing.expectEqual(str, pool.toValue(c_val));

    // Immediates pass through without allocating a slot
    const fixnum = Value.fromInt(42);
    const c_fixnum = try pool.toCValue(rt, fixnum);
    try testing.expectEqual(@intFromEnum(fixnum), c_fixnum);
    try testing.expect(!pool.isHandleSlot(c_fixnum));
    try testing.expectEqual(fixnum, pool.toValue(c_fixnum));

    // Special constants map correctly to/from CRuby representation
    try testing.expectEqual(CRUBY_Qfalse, try pool.toCValue(rt, .qfalse));
    try testing.expectEqual(Value.qfalse, pool.toValue(CRUBY_Qfalse));
    try testing.expectEqual(CRUBY_Qnil, try pool.toCValue(rt, .qnil));
    try testing.expectEqual(Value.qnil, pool.toValue(CRUBY_Qnil));
    try testing.expectEqual(CRUBY_Qtrue, try pool.toCValue(rt, .qtrue));
    try testing.expectEqual(Value.qtrue, pool.toValue(CRUBY_Qtrue));
    try testing.expectEqual(CRUBY_Qundef, try pool.toCValue(rt, .qundef));
    try testing.expectEqual(Value.qundef, pool.toValue(CRUBY_Qundef));
}
