const std = @import("std");
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;
const ArrayBuffer = @import("array.zig").ArrayBuffer;
const Gc = @import("gc.zig").Gc;
const Heap = @import("heap.zig").Heap;

const symbol = @import("symbol.zig");
const SymbolId = symbol.SymbolId;

const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;

/// One protected range and where a raise inside it goes. `end_pc` is exclusive.
pub const CatchEntry = packed struct(u64) {
    start_pc: u16,
    end_pc: u16,
    handler_pc: u16,
    _pad: u16 = 0,
};

pub const OriginEntry = extern struct {
    path: SymbolId,
    line: u32,
    column: u16,
    caller: u16 = no_caller,

    pub const no_caller = std.math.maxInt(u16);
    pub const max_column = std.math.maxInt(u16);
};

pub const OriginSite = packed struct(u32) {
    pc: u16,
    entry: u16,
};

pub const Origins = struct {
    /// Distinct positions, indexed by `OriginSite.entry` and by `OriginEntry.caller`.
    entries: []const OriginEntry = &.{},
    /// Ascending by `pc`, which is what makes the lookup a binary search.
    sites: []const OriginSite = &.{},
};

/// Static, immutable metadata for one call site
///
/// This is the decoded view.  We use tagged pointers like CRuby.
pub const CallInfo = packed struct(u56) {
    name: SymbolId,
    argc: u16, // Argument count including the receiver
    flags: Flags,

    pub const Flags = packed struct(u8) {
        has_block: bool = false,
        self_call: bool = false,
        _pad: u6 = 0,
    };

    /// As a packed immediate `Value`, for a call site that fits one (all of them, today).
    pub fn toValue(self: CallInfo) Value {
        return Value.fromCallInfoBits(@bitCast(self));
    }

    /// The inverse of `toValue`. Asserts the slot is a packed immediate; the heap-object
    /// fallback (kwargs) is not built yet, so a non-immediate here is a bug, not a case.
    pub fn fromValue(v: Value) CallInfo {
        return @bitCast(v.toCallInfoBits());
    }
};

/// A compiled instruction sequence.
pub const RISeq = struct {
    header: ObjectHeader,
    /// `ArrayBuffer` of `load_const` operands, or `absent`. Traced.
    consts: Value = Value.absent,
    /// `ArrayBuffer` of `new_string` literals, each an `RString`, or `absent`.
    literals: Value = Value.absent,
    /// `ArrayBuffer` of child `RISeq` references, or `absent`. Traced.
    children: Value = Value.absent,
    call_infos: Value = Value.absent,
    name: SymbolId,
    sym_len: u32,
    catch_len: u32,
    origin_len: u32,
    site_len: u32,
    insn_len: usize,

    pub fn init(
        mem: *Heap,
        name: SymbolId,
        words: []const u64,
        consts: Value,
        literals: Value,
        children: Value,
        symbols: []const SymbolId,
        catches: []const CatchEntry,
        call_infos: Value,
        origins: Origins,
    ) !Value {
        const scope = mem.scope();
        defer scope.release();
        const k = scope.holdRef(consts);
        const l = scope.holdRef(literals);
        const c = scope.holdRef(children);
        const ci = scope.holdRef(call_infos);

        const cell = try mem.allocCell(RISeq.cellSize(
            words.len,
            catches.len,
            symbols.len,
            origins.entries.len,
            origins.sites.len,
        ));
        const obj: *RISeq = @ptrCast(cell.ptr);
        // The four reference slots default to `absent`, so the cell is traceable
        // from here on even though the stores below have not happened yet.
        obj.* = .{
            .header = .{ .bits = .{ .layout = .iseq } },
            .name = name,
            .sym_len = @intCast(symbols.len),
            .catch_len = @intCast(catches.len),
            .origin_len = @intCast(origins.entries.len),
            .site_len = @intCast(origins.sites.len),
            .insn_len = words.len,
        };
        @memcpy(obj.insns(), words);
        @memcpy(obj.catchTable(), catches);
        @memcpy(obj.symbolIds(), symbols);
        @memcpy(obj.originEntries(), origins.entries);
        @memcpy(obj.originSites(), origins.sites);
        mem.writeRef(Value.fromHeapPtr(obj), &obj.consts, k.get());
        mem.writeRef(Value.fromHeapPtr(obj), &obj.literals, l.get());
        mem.writeRef(Value.fromHeapPtr(obj), &obj.children, c.get());
        mem.writeRef(Value.fromHeapPtr(obj), &obj.call_infos, ci.get());
        return Value.fromHeapPtr(obj);
    }

    /// Total cell size for the five inline regions, aligned for the next object.
    /// The two word-wide regions come first so the 4-byte tables after them cannot
    /// leave one misaligned.
    pub fn cellSize(
        insn_len: usize,
        catch_len: usize,
        sym_len: usize,
        origin_len: usize,
        site_len: usize,
    ) usize {
        return std.mem.alignForward(
            usize,
            @sizeOf(RISeq) +
                insn_len * @sizeOf(u64) +
                catch_len * @sizeOf(CatchEntry) +
                sym_len * @sizeOf(SymbolId) +
                origin_len * @sizeOf(OriginEntry) +
                site_len * @sizeOf(OriginSite),
            @alignOf(RISeq),
        );
    }

    pub fn insns(self: *RISeq) []u64 {
        const bytes: [*]u8 = @ptrCast(self);
        const items: [*]u64 = @ptrCast(@alignCast(bytes + @sizeOf(RISeq)));
        return items[0..self.insn_len];
    }

    pub fn catchTable(self: *RISeq) []CatchEntry {
        const bytes: [*]u8 = @ptrCast(self);
        const off = @sizeOf(RISeq) + self.insn_len * @sizeOf(u64);
        const items: [*]CatchEntry = @ptrCast(@alignCast(bytes + off));
        return items[0..self.catch_len];
    }

    /// Where a raise at `pc` in this sequence goes, or null when nothing here
    /// covers it and the unwind has to continue into the caller.
    pub fn handlerFor(self: *RISeq, pc: usize) ?usize {
        for (self.catchTable()) |row| {
            if (pc >= row.start_pc and pc < row.end_pc) return row.handler_pc;
        }
        return null;
    }

    pub fn symbolIds(self: *RISeq) []SymbolId {
        const bytes: [*]u8 = @ptrCast(self);
        const off = @sizeOf(RISeq) +
            self.insn_len * @sizeOf(u64) +
            self.catch_len * @sizeOf(CatchEntry);
        const items: [*]SymbolId = @ptrCast(@alignCast(bytes + off));
        return items[0..self.sym_len];
    }

    pub fn originEntries(self: *RISeq) []OriginEntry {
        const bytes: [*]u8 = @ptrCast(self);
        const off = @sizeOf(RISeq) +
            self.insn_len * @sizeOf(u64) +
            self.catch_len * @sizeOf(CatchEntry) +
            self.sym_len * @sizeOf(SymbolId);
        const items: [*]OriginEntry = @ptrCast(@alignCast(bytes + off));
        return items[0..self.origin_len];
    }

    pub fn originSites(self: *RISeq) []OriginSite {
        const bytes: [*]u8 = @ptrCast(self);
        const off = @sizeOf(RISeq) +
            self.insn_len * @sizeOf(u64) +
            self.catch_len * @sizeOf(CatchEntry) +
            self.sym_len * @sizeOf(SymbolId) +
            self.origin_len * @sizeOf(OriginEntry);
        const items: [*]OriginSite = @ptrCast(@alignCast(bytes + off));
        return items[0..self.site_len];
    }

    pub fn originAt(self: *RISeq, pc: usize) ?OriginEntry {
        const sites = self.originSites();
        if (sites.len == 0) return null;
        // Row pcs are `u16` like the catch table's, so a pc past that range is past
        // every row: clamping answers with the last one rather than with nothing.
        const key: u16 = @intCast(@min(pc, std.math.maxInt(u16)));
        const i = std.sort.upperBound(OriginSite, sites, key, orderSitePc);
        if (i == 0) return null;
        return self.originEntries()[sites[i - 1].entry];
    }

    fn orderSitePc(context: u16, item: OriginSite) std.math.Order {
        return std.math.order(context, item.pc);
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

    pub fn callInfoSlice(self: *RISeq) []Value {
        return bufferSlice(self.call_infos);
    }

    fn bufferSlice(buf: Value) []Value {
        if (!buf.isHeapObject()) return &.{};
        return buf.cast(ArrayBuffer).slice();
    }

    pub fn initialize(rt: *Runtime) !void {
        const mRubyVM = try rt.defineModule("RubyVM");
        _ = try rt.defineClassUnder(mRubyVM, "InstructionSequence", rt.cObject);
    }
};

const testing = std.testing;

/// `originAt`'s line, which is the field every assertion about it wants.
fn lineAt(iseq: Value, pc: usize) ?u32 {
    const entry = iseq.cast(RISeq).originAt(pc) orelse return null;
    return entry.line;
}

test "an ISeq's five inline regions size independently" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const words = [_]u64{ 0, 0, 0, 0 };
    const syms = [_]SymbolId{ @fromBackingInt(@intCast(1)), @fromBackingInt(@intCast(2)), @fromBackingInt(@intCast(3)) };
    const rows = [_]CatchEntry{
        .{ .start_pc = 1, .end_pc = 2, .handler_pc = 3 },
        .{ .start_pc = 0, .end_pc = 4, .handler_pc = 5 },
    };
    const entries = [_]OriginEntry{
        .{ .path = @fromBackingInt(@intCast(7)), .line = 3, .column = 4 },
        .{ .path = @fromBackingInt(@intCast(8)), .line = 9, .column = 0 },
    };
    const sites = [_]OriginSite{
        .{ .pc = 1, .entry = 0 },
        .{ .pc = 3, .entry = 1 },
    };
    const none = Value.absent;

    const small = try RISeq.init(&heap, @fromBackingInt(@intCast(0)), words[0..1], none, none, none, syms[0..1], &.{}, none, .{});
    const more_words = try RISeq.init(&heap, @fromBackingInt(@intCast(0)), words[0..4], none, none, none, syms[0..1], &.{}, none, .{});
    const more_syms = try RISeq.init(&heap, @fromBackingInt(@intCast(0)), words[0..1], none, none, none, syms[0..3], &.{}, none, .{});
    const with_rows = try RISeq.init(&heap, @fromBackingInt(@intCast(0)), words[0..1], none, none, none, syms[0..1], rows[0..2], none, .{});
    const with_origins = try RISeq.init(&heap, @fromBackingInt(@intCast(0)), words[0..4], none, none, none, syms[0..1], rows[0..2], none, .{
        .entries = &entries,
        .sites = &sites,
    });

    // Every region has to be in `cellSize`, and each has to be multiplied by its own
    // element width. Growing one at a time is what distinguishes that from a formula
    // that happens to be big enough — a `sym_len * 8` would pass a test that only ever
    // grew the words.
    try testing.expect(object.sizeOf(more_words) > object.sizeOf(small));
    try testing.expect(object.sizeOf(more_syms) > object.sizeOf(small));
    try testing.expect(object.sizeOf(with_rows) > object.sizeOf(small));
    try testing.expect(object.sizeOf(with_origins) > object.sizeOf(with_rows));
    try testing.expectEqual(RISeq.cellSize(1, 0, 1, 0, 0), object.sizeOf(small));
    try testing.expectEqual(object.sizeOf(small) + 3 * @sizeOf(u64), object.sizeOf(more_words));

    // And each region has to start after the one before it, not overlap it: reading the
    // contents back is the only thing that catches an offset computed from
    // `@sizeOf(RISeq)` alone. The catch table sits between the words and the ids, so
    // `with_rows` is what catches a `symbolIds` that forgot to skip it.
    try testing.expectEqualSlices(u64, words[0..4], more_words.cast(RISeq).insns());
    try testing.expectEqualSlices(SymbolId, syms[0..3], more_syms.cast(RISeq).symbolIds());
    try testing.expectEqualSlices(CatchEntry, rows[0..2], with_rows.cast(RISeq).catchTable());
    try testing.expectEqualSlices(SymbolId, syms[0..1], with_rows.cast(RISeq).symbolIds());
    // The origin regions come after all three of those, so reading both back is what
    // catches an offset that forgot one of the tables in front of it.
    try testing.expectEqualSlices(OriginEntry, &entries, with_origins.cast(RISeq).originEntries());
    try testing.expectEqualSlices(OriginSite, &sites, with_origins.cast(RISeq).originSites());

    // Innermost first, so the narrower row wins on a pc both cover.
    try testing.expectEqual(@as(?usize, 3), with_rows.cast(RISeq).handlerFor(1));
    try testing.expectEqual(@as(?usize, 5), with_rows.cast(RISeq).handlerFor(2));
    // `end_pc` is exclusive, and a pc past every row has no handler here.
    try testing.expectEqual(@as(?usize, null), with_rows.cast(RISeq).handlerFor(4));
    try testing.expectEqual(@as(?usize, null), small.cast(RISeq).handlerFor(0));

    // A pc with its own row answers with it; a pc between two rows answers with the
    // one before it, because only faulting pcs get a row and the expression they
    // belong to is the last one entered.
    try testing.expectEqual(@as(?u32, 3), lineAt(with_origins, 1));
    try testing.expectEqual(@as(?u32, 3), lineAt(with_origins, 2));
    try testing.expectEqual(@as(?u32, 9), lineAt(with_origins, 3));
    // Past every row, and past the `u16` a row's pc is stored in.
    try testing.expectEqual(@as(?u32, 9), lineAt(with_origins, 4));
    try testing.expectEqual(@as(?u32, 9), lineAt(with_origins, 1 << 20));
    // Before the first row, and in a sequence that carries no rows at all.
    try testing.expectEqual(@as(?u32, null), lineAt(with_origins, 0));
    try testing.expectEqual(@as(?u32, null), lineAt(small, 0));
    // The entry a row points at, not the row's own index.
    try testing.expectEqual(@as(u32, 0), with_origins.cast(RISeq).originAt(3).?.column);
    try testing.expectEqual(OriginEntry.no_caller, with_origins.cast(RISeq).originAt(3).?.caller);

    // Empty pools cost no cell at all, which is why they are `absent` rather than
    // zero-capacity buffers.
    try testing.expectEqual(Value.absent, small.cast(RISeq).consts);
    try testing.expectEqual(0, small.cast(RISeq).constSlice().len);
    try testing.expectEqual(Value.absent, small.cast(RISeq).call_infos);
    try testing.expectEqual(0, small.cast(RISeq).callInfoSlice().len);
}

test "a CallInfo round-trips through its packed immediate Value" {
    const ci: CallInfo = .{ .name = @fromBackingInt(@intCast(1234)), .argc = 3, .flags = .{ .self_call = true } };
    const v = ci.toValue();
    // An immediate, so the collector skips it and it costs no cell.
    try testing.expect(!v.isHeapObject());
    try testing.expectEqual(ci, CallInfo.fromValue(v));
}
