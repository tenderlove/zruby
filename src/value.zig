const std = @import("std");
const SymbolId = @import("symbol.zig").SymbolId;
const ObjectHeader = @import("object.zig").ObjectHeader;

/// A Ruby value packed into a single machine word (a tagged pointer).
///
/// The low 3 bits are the tag. Heap objects are at least 8-byte aligned, so a
/// real object pointer has those bits clear; every immediate carries a nonzero
/// tag. This gives the property we care about most: **"is this a heap object?"
/// is a single test** — `raw & 0b111 == 0` — which a JIT lowers to one
/// `test`/`jz` and which the GC uses to decide whether a slot holds a
/// reference to trace.
///
///   tag  meaning
///   ---  -------------------------------------------------------------
///   000  heap object pointer (when the whole word is nonzero)
///   xx1  Fixnum  -> 63-bit signed integer, value = raw >> 1
///   010  flonum  (reserved for immediate Float, not yet used)
///   100  special constant (nil / true / false / undef)
///   110  Symbol  -> a `SymbolId`, value = raw >> 3
///
/// Two reserved words act as sentinels, both chosen to be byte-repeating so a
/// region can be initialized to them with a single `@memset`:
///   * `0x0000…00` (`absent`): "not written". Zero-init
///     memory is `absent` for free, and MMTk reads a zero slot as `None`.
///   * `0x1c1c…1c` (`qundef`): a first-class "no value" that can flow through
///     code. 0x1c has the special-const tag, so the repeated word is still an
///     immediate under the single heap test and can never be mistaken for a
///     pointer.
pub const Value = enum(u64) {
    qfalse = 0x04,
    qnil = 0x0c,
    qtrue = 0x14,
    qundef = 0x1c1c_1c1c_1c1c_1c1c,
    _,

    pub const TAG_BITS: u6 = 3;
    pub const TAG_MASK: u64 = (1 << TAG_BITS) - 1; // 0b111

    pub const FIXNUM_TAG: u64 = 0b001; // any word with bit 0 set
    pub const FLONUM_TAG: u64 = 0b010; // reserved
    pub const SPECIAL_TAG: u64 = 0b100;
    pub const SYMBOL_TAG: u64 = 0b110;

    /// The byte whose repetition yields `qundef`. Use with
    /// `@memset(std.mem.sliceAsBytes(slice), Value.undef_fill_byte)`.
    pub const undef_fill_byte: u8 = 0x1c;

    /// Reserved word meaning "absent / not yet written". Zero-initialized
    /// memory is `absent` with no extra work.
    pub const absent: Value = @enumFromInt(0);

    pub inline fn raw(self: Value) u64 {
        return @intFromEnum(self);
    }

    pub inline fn fromRaw(word: u64) Value {
        return @enumFromInt(word);
    }

    // ---- classification: each of these is a single test ----

    /// The dispatch/scan predicate: true iff this word is a live heap object
    /// reference. The hot machine-code form is just `raw & TAG_MASK == 0`; we
    /// also exclude the reserved null word so the GC never hands MMTk a null
    /// `ObjectReference`.
    pub inline fn isHeapObject(self: Value) bool {
        return self.raw() & TAG_MASK == 0 and self.raw() != 0;
    }

    pub inline fn isFixnum(self: Value) bool {
        return self.raw() & FIXNUM_TAG != 0;
    }

    pub inline fn isSpecial(self: Value) bool {
        return self.raw() & TAG_MASK == SPECIAL_TAG;
    }

    pub inline fn isSymbol(self: Value) bool {
        return self.raw() & TAG_MASK == SYMBOL_TAG;
    }

    pub inline fn isHash(self: Value) bool {
        return self.isHeapObject() and self.header().bits.layout == .string;
    }

    pub inline fn header(self: Value) *ObjectHeader {
        std.debug.assert(self.isHeapObject());
        return self.cast(ObjectHeader);
    }

    pub inline fn isAbsent(self: Value) bool {
        return self.raw() == 0;
    }

    // ---- Fixnum ----

    pub const FIXNUM_MIN: i64 = std.math.minInt(i64) >> 1; // -2^62
    pub const FIXNUM_MAX: i64 = std.math.maxInt(i64) >> 1; //  2^62 - 1

    pub inline fn fixnumFits(i: i64) bool {
        return i >= FIXNUM_MIN and i <= FIXNUM_MAX;
    }

    /// Encode a 63-bit integer. Asserts it fits; callers that must handle
    /// overflow into a future Bignum should use `fromIntChecked`.
    pub inline fn fromInt(i: i64) Value {
        std.debug.assert(fixnumFits(i));
        const bits: u64 = @bitCast(i);
        return @enumFromInt((bits << 1) | FIXNUM_TAG);
    }

    pub inline fn fromIntChecked(i: i64) ?Value {
        if (!fixnumFits(i)) return null;
        return fromInt(i);
    }

    pub inline fn toInt(self: Value) i64 {
        std.debug.assert(self.isFixnum());
        // Arithmetic shift preserves sign.
        return @as(i64, @bitCast(self.raw())) >> 1;
    }

    // ---- Symbol ----

    pub inline fn fromSymbolId(id: SymbolId) Value {
        return @enumFromInt((@as(u64, @intFromEnum(id)) << TAG_BITS) | SYMBOL_TAG);
    }

    pub inline fn toSymbolId(self: Value) SymbolId {
        std.debug.assert(self.isSymbol());
        return @enumFromInt(@as(u32, @intCast(self.raw() >> TAG_BITS)));
    }

    // ---- booleans / nil ----

    pub inline fn fromBool(b: bool) Value {
        return if (b) .qtrue else .qfalse;
    }

    /// Ruby truthiness: only `false` and `nil` are falsy. Because those two
    /// constants differ only in bit 3, this is a single mask-and-compare.
    pub inline fn isTruthy(self: Value) bool {
        return (self.raw() & ~@as(u64, 0x08)) != @intFromEnum(Value.qfalse);
    }

    // ---- heap pointers ----

    /// Wrap an object pointer. The tag is 0, so the pointer is stored verbatim
    /// — no masking in or out. That is what keeps both the single-test dispatch
    /// and MMTk slot loads free of any untag step. Pointer must be >= 8-byte
    /// aligned (MMTk's default minimum alignment satisfies this).
    pub inline fn fromHeapPtr(ptr: *anyopaque) Value {
        const word = @intFromPtr(ptr);
        std.debug.assert(word & TAG_MASK == 0);
        std.debug.assert(word != 0);
        return @enumFromInt(word);
    }

    pub inline fn asHeapPtr(self: Value) *anyopaque {
        std.debug.assert(self.isHeapObject());
        return @ptrFromInt(self.raw());
    }

    /// View this heap `Value` as a pointer to a concrete object type: `v.cast(RClass)`.
    /// The object model's reinterpret primitive, as a value-first method so call sites
    /// read left-to-right without an `object.` prefix.
    pub inline fn cast(self: Value, comptime T: type) *T {
        return @ptrCast(@alignCast(self.asHeapPtr()));
    }
};

// ---- tests ----

const testing = std.testing;

test "special constants are immediates, not heap objects" {
    for ([_]Value{ .qnil, .qtrue, .qfalse, .qundef }) |v| {
        try testing.expect(!v.isHeapObject());
        try testing.expect(!v.isFixnum());
        try testing.expect(v.isSpecial());
    }
}

test "absent (0) is the null sentinel, distinct from every constant" {
    try testing.expect(Value.absent.isAbsent());
    try testing.expect(!Value.absent.isHeapObject()); // excluded despite tag 0
    try testing.expect(!Value.absent.isSpecial());
    try testing.expect(Value.absent != Value.qnil);
    try testing.expect(Value.absent != Value.qundef);
}

test "symbols are immediates carrying an id, and only that id" {
    // 0 included: the smallest id must still be distinguishable from `absent`, whose
    // payload is also zero — the tag is the only thing separating them.
    for ([_]u32{ 0, 1, 42, std.math.maxInt(u32) }) |raw_id| {
        const id: SymbolId = @enumFromInt(raw_id);
        const sym = Value.fromSymbolId(id);

        try testing.expect(sym.isSymbol());
        try testing.expectEqual(id, sym.toSymbolId());

        // Nothing that scans or dispatches on a word may mistake it for anything else.
        try testing.expect(!sym.isHeapObject());
        try testing.expect(!sym.isFixnum());
        try testing.expect(!sym.isSpecial());
        try testing.expect(!sym.isAbsent());
        try testing.expect(sym.isTruthy());
    }

    // Equality is word equality, which is what lets `==` and `hash` work on symbols
    // with no symbol-specific code at all.
    const a: SymbolId = @enumFromInt(7);
    const b: SymbolId = @enumFromInt(8);
    try testing.expectEqual(Value.fromSymbolId(a), Value.fromSymbolId(a));
    try testing.expect(Value.fromSymbolId(a) != Value.fromSymbolId(b));
}

test "qundef is a repeating byte so memset produces it" {
    var slots: [4]Value = undefined;
    @memset(std.mem.sliceAsBytes(slots[0..]), Value.undef_fill_byte);
    for (slots) |v| try testing.expectEqual(Value.qundef, v);
}

test "truthiness: only nil and false are falsy" {
    try testing.expect(!Value.qnil.isTruthy());
    try testing.expect(!Value.qfalse.isTruthy());
    try testing.expect(Value.qtrue.isTruthy());
    try testing.expect(Value.fromInt(0).isTruthy()); // 0 is truthy in Ruby
    try testing.expect(Value.fromInt(-1).isTruthy());
}

test "fixnum round-trips across the 63-bit range" {
    const cases = [_]i64{ 0, 1, -1, 2, -2, 42, -42, Value.FIXNUM_MAX, Value.FIXNUM_MIN };
    for (cases) |i| {
        const v = Value.fromInt(i);
        try testing.expect(v.isFixnum());
        try testing.expect(!v.isHeapObject());
        try testing.expectEqual(i, v.toInt());
    }
}

test "fromIntChecked rejects values outside fixnum range" {
    try testing.expect(Value.fromIntChecked(Value.FIXNUM_MAX) != null);
    try testing.expect(Value.fromIntChecked(Value.FIXNUM_MIN) != null);
    try testing.expect(Value.fromIntChecked(Value.FIXNUM_MAX + 1) == null);
    try testing.expect(Value.fromIntChecked(Value.FIXNUM_MIN - 1) == null);
}

test "heap pointers store verbatim and classify with one test" {
    var obj: u64 align(8) = 0xdead;
    const v = Value.fromHeapPtr(&obj);
    try testing.expect(v.isHeapObject());
    try testing.expect(!v.isFixnum());
    try testing.expect(!v.isSpecial());
    try testing.expectEqual(@as(*anyopaque, @ptrCast(&obj)), v.asHeapPtr());
    // No tag bits were added: the raw word is exactly the pointer.
    try testing.expectEqual(@intFromPtr(&obj), v.raw());
}
