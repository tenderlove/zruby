const std = @import("std");
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;
const cast = object.cast;
const ArrayBuffer = @import("array.zig").ArrayBuffer;
const Gc = @import("gc.zig").Gc;
const Heap = @import("heap.zig").Heap;

const symbol = @import("symbol.zig");
const SymbolId = symbol.SymbolId;

/// A compiled instruction sequence.
pub const RISeq = struct {
    header: ObjectHeader,
    /// `ArrayBuffer` of `load_const` operands, or `absent`. Traced.
    consts: Value = Value.absent,
    /// `ArrayBuffer` of `new_string` literals, each an `RString`, or `absent`.
    literals: Value = Value.absent,
    /// `ArrayBuffer` of child `RISeq` references, or `absent`. Traced.
    children: Value = Value.absent,
    name: SymbolId,
    sym_len: u32,
    insn_len: usize,

    pub fn init(
        mem: *Heap,
        name: SymbolId,
        words: []const u64,
        consts: Value,
        literals: Value,
        children: Value,
        symbols: []const SymbolId,
    ) !Value {
        const scope = mem.scope();
        defer scope.release();
        const k = scope.holdRef(consts);
        const l = scope.holdRef(literals);
        const c = scope.holdRef(children);

        const cell = try mem.allocCell(RISeq.cellSize(words.len, symbols.len));
        const obj: *RISeq = @ptrCast(cell.ptr);
        // The three reference slots default to `absent`, so the cell is traceable
        // from here on even though the stores below have not happened yet.
        obj.* = .{
            .header = .{ .bits = .{ .layout = .iseq } },
            .name = name,
            .sym_len = @intCast(symbols.len),
            .insn_len = words.len,
        };
        @memcpy(obj.insns(), words);
        @memcpy(obj.symbolIds(), symbols);
        mem.writeRef(Value.fromHeapPtr(obj), &obj.consts, k.get());
        mem.writeRef(Value.fromHeapPtr(obj), &obj.literals, l.get());
        mem.writeRef(Value.fromHeapPtr(obj), &obj.children, c.get());
        return Value.fromHeapPtr(obj);
    }

    /// Total cell size for the two inline regions, aligned for the next object.
    pub fn cellSize(insn_len: usize, sym_len: usize) usize {
        return std.mem.alignForward(
            usize,
            @sizeOf(RISeq) + insn_len * @sizeOf(u64) + sym_len * @sizeOf(SymbolId),
            @alignOf(RISeq),
        );
    }

    pub fn insns(self: *RISeq) []u64 {
        const bytes: [*]u8 = @ptrCast(self);
        const items: [*]u64 = @ptrCast(@alignCast(bytes + @sizeOf(RISeq)));
        return items[0..self.insn_len];
    }

    pub fn symbolIds(self: *RISeq) []SymbolId {
        const bytes: [*]u8 = @ptrCast(self);
        const off = @sizeOf(RISeq) + self.insn_len * @sizeOf(u64);
        const items: [*]SymbolId = @ptrCast(@alignCast(bytes + off));
        return items[0..self.sym_len];
    }

    pub fn constSlice(self: *RISeq) []Value {
        return bufferSlice(self.consts);
    }

    pub fn literalSlice(self: *RISeq) []Value {
        return bufferSlice(self.literals);
    }

    pub fn childSlice(self: *RISeq) []Value {
        return bufferSlice(self.children);
    }

    fn bufferSlice(buf: Value) []Value {
        if (!buf.isHeapObject()) return &.{};
        return cast(ArrayBuffer, buf).slice();
    }
};

const testing = std.testing;

test "an ISeq's two inline regions size independently" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const words = [_]u64{ 0, 0, 0, 0 };
    const syms = [_]SymbolId{ @enumFromInt(1), @enumFromInt(2), @enumFromInt(3) };
    const none = Value.absent;

    const small = try RISeq.init(&heap, @enumFromInt(0), words[0..1], none, none, none, syms[0..1]);
    const more_words = try RISeq.init(&heap, @enumFromInt(0), words[0..4], none, none, none, syms[0..1]);
    const more_syms = try RISeq.init(&heap, @enumFromInt(0), words[0..1], none, none, none, syms[0..3]);

    // Both regions have to be in `cellSize`, and each has to be multiplied by its own
    // element width. Growing one at a time is what distinguishes that from a formula
    // that happens to be big enough — a `sym_len * 8` would pass a test that only ever
    // grew the words.
    try testing.expect(object.sizeOf(more_words) > object.sizeOf(small));
    try testing.expect(object.sizeOf(more_syms) > object.sizeOf(small));
    try testing.expectEqual(RISeq.cellSize(1, 1), object.sizeOf(small));
    try testing.expectEqual(object.sizeOf(small) + 3 * @sizeOf(u64), object.sizeOf(more_words));

    // And the second region has to start after the first, not overlap it: reading the
    // ids back is the only thing that catches a `symbolIds` offset computed from
    // `@sizeOf(RISeq)` alone.
    try testing.expectEqualSlices(u64, words[0..4], cast(RISeq, more_words).insns());
    try testing.expectEqualSlices(SymbolId, syms[0..3], cast(RISeq, more_syms).symbolIds());

    // Empty pools cost no cell at all, which is why they are `absent` rather than
    // zero-capacity buffers.
    try testing.expectEqual(Value.absent, cast(RISeq, small).consts);
    try testing.expectEqual(0, cast(RISeq, small).constSlice().len);
}
