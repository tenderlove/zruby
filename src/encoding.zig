const std = @import("std");
const Value = @import("value.zig").Value;
const RString = @import("string.zig").RString;
const RArray = @import("array.zig").RArray;
const RHash = @import("hash.zig").RHash;
const RData = @import("data.zig").RData;
const DataType = @import("data.zig").DataType;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;

pub const table = @import("encoding/table.zig");
pub const Index = table.Index;
pub const Entry = table.Entry;
pub const Kind = table.Kind;
pub const entries = table.entries;
pub const count = entries.len;

/// Whether `idx` names a registered encoding. `Index` is open, so a value cast
/// from a byte on disk or from a corrupt header can be out of range.
pub fn isValid(idx: Index) bool {
    return @backingInt(idx) < count;
}

pub fn get(idx: Index) *const Entry {
    std.debug.assert(isValid(idx));
    return &entries[@backingInt(idx)];
}

pub fn name(idx: Index) []const u8 {
    return get(idx).name;
}

fn orderIgnoreCase(a: []const u8, b: []const u8) std.math.Order {
    const n = @min(a.len, b.len);
    for (a[0..n], b[0..n]) |x, y| {
        const lx = std.ascii.toLower(x);
        const ly = std.ascii.toLower(y);
        if (lx != ly) return if (lx < ly) .lt else .gt;
    }
    return std.math.order(a.len, b.len);
}

/// Look up an encoding by name
pub fn fromName(n: []const u8) ?Index {
    var lo: usize = 0;
    var hi: usize = table.names.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (orderIgnoreCase(table.names[mid].name, n)) {
            .lt => lo = mid + 1,
            .gt => hi = mid,
            .eq => return table.names[mid].index,
        }
    }
    return null;
}

/// One cell per encoding, so an `Encoding` object can carry its index in
/// `RData.data` as a pointer to a real object rather than an integer smuggled
/// through a pointer field.
const index_cells: [count]Index = blk: {
    var a: [count]Index = undefined;
    for (&a, 0..) |*e, i| e.* = @fromBackingInt(@intCast(i));
    break :blk a;
};

pub const encoding_data_type: DataType = .{ .name = "encoding" };

pub const REncoding = struct {
    /// The shared object for `idx`
    pub fn of(rt: *Runtime, idx: Index) Value {
        return rt.encodings.cast(RArray).slice()[@backingInt(idx)];
    }

    /// The index behind an `Encoding` object, or null if `v` is not one.
    pub fn indexOf(v: Value) ?Index {
        const p = RData.unwrap(v, &encoding_data_type) orelse return null;
        return @as(*const Index, @ptrCast(@alignCast(p))).*;
    }

    fn indexOrRaise(rt: *Runtime, v: Value) Error!Index {
        return indexOf(v) orelse
            rt.raisef(rt.eTypeError, "not an encoding: {s}", .{rt.nameOfClassOf(v)});
    }

    /// `Encoding.find(name)`
    fn find(rt: *Runtime, _: Value, arg: Value) Error!Value {
        return of(rt, try coerce(rt, arg));
    }

    pub fn coerce(rt: *Runtime, arg: Value) Error!Index {
        if (indexOf(arg)) |idx| return idx;
        if (!arg.isString()) {
            return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(arg)});
        }
        const n = arg.cast(RString).slice();
        return fromName(n) orelse
            rt.raisef(rt.eArgumentError, "unknown encoding name - {s}", .{n});
    }

    /// `Encoding.list`
    fn list(rt: *Runtime, _: Value) Error!Value {
        const scope = rt.heap.scope();
        defer scope.release();
        const out = scope.holdRef(try rt.newArray(count));
        for (0..count) |i| {
            out.get().cast(RArray).pushPresized(&rt.heap, rt.encodings.cast(RArray).slice()[i]);
        }
        return out.get();
    }

    /// `Encoding.name_list`
    fn nameList(rt: *Runtime, _: Value) Error!Value {
        const scope = rt.heap.scope();
        defer scope.release();
        const out = scope.holdRef(try rt.newArray(table.names.len));
        for (table.names) |n| {
            try out.get().cast(RArray).push(&rt.heap, try rt.newString(n.name));
        }
        return out.get();
    }

    /// `Encoding.aliases` — alias name => the name it resolves to.
    fn aliasHash(rt: *Runtime, _: Value) Error!Value {
        const scope = rt.heap.scope();
        defer scope.release();
        const h = scope.holdRef(try RHash.init(&rt.heap, table.aliases.len, rt.cHash));
        for (table.aliases) |a| {
            const k = scope.holdRef(try rt.newString(a.name));
            const v = try rt.newString(name(a.index));
            try h.get().cast(RHash).put(rt, k.get(), v);
        }
        return h.get();
    }

    fn encName(rt: *Runtime, recv: Value) Error!Value {
        return rt.newString(name(try indexOrRaise(rt, recv)));
    }

    /// `#names`
    fn encNames(rt: *Runtime, recv: Value) Error!Value {
        const idx = try indexOrRaise(rt, recv);
        const scope = rt.heap.scope();
        defer scope.release();
        const out = scope.holdRef(try rt.newArray(4));
        try out.get().cast(RArray).push(&rt.heap, try rt.newString(name(idx)));
        for (table.aliases) |a| {
            if (a.index != idx) continue;
            try out.get().cast(RArray).push(&rt.heap, try rt.newString(a.name));
        }
        return out.get();
    }

    fn inspect(rt: *Runtime, recv: Value) Error!Value {
        const idx = try indexOrRaise(rt, recv);
        var buf: [128]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "#<Encoding:{s}{s}>", .{
            name(idx),
            if (get(idx).kind == .dummy) " (dummy)" else "",
        }) catch unreachable;
        return rt.newString(s);
    }

    fn isDummy(rt: *Runtime, recv: Value) Error!Value {
        return Value.fromBool(get(try indexOrRaise(rt, recv)).kind == .dummy);
    }

    fn isAsciiCompatible(rt: *Runtime, recv: Value) Error!Value {
        return Value.fromBool(get(try indexOrRaise(rt, recv)).asciiCompatible());
    }

    /// `String#encoding`.
    fn strEncoding(rt: *Runtime, recv: Value) Error!Value {
        return of(rt, recv.encodingOf());
    }

    /// `String#force_encoding`
    fn strForceEncoding(rt: *Runtime, recv: Value, arg: Value) Error!Value {
        if (recv.isFrozen()) {
            return rt.raisef(rt.eFrozenError, "can't modify frozen String: {s}", .{recv.cast(RString).slice()});
        }
        recv.setEncoding(try coerce(rt, arg));
        return recv;
    }

    pub fn initialize(rt: *Runtime) !void {
        rt.cEncoding = try rt.defineClass("Encoding", rt.cObject);
        try rt.undefAllocFunc(rt.cEncoding);

        const scope = rt.heap.scope();
        defer scope.release();
        const objs = scope.holdRef(try rt.newArray(count));
        // Published before the loop so a collection triggered by one of the
        // allocations below finds the array reachable from a root.
        rt.encodings = objs.get();
        for (0..count) |i| {
            const cell: *anyopaque = @constCast(@ptrCast(&index_cells[i]));
            try objs.get().cast(RArray).push(&rt.heap, try RData.init(&rt.heap, rt.cEncoding, &encoding_data_type, cell));
        }
        rt.encodings = objs.get();

        for (table.consts) |c| {
            _ = try rt.constSet(rt.cEncoding, try rt.intern(c.name), of(rt, c.index));
        }

        const meta = try rt.singletonClassOf(rt.cEncoding);
        try rt.defineMethod(meta, "find", find);
        try rt.defineMethod(meta, "list", list);
        try rt.defineMethod(meta, "name_list", nameList);
        try rt.defineMethod(meta, "aliases", aliasHash);

        try rt.defineMethod(rt.cEncoding, "name", encName);
        try rt.defineMethod(rt.cEncoding, "to_s", encName);
        try rt.defineMethod(rt.cEncoding, "names", encNames);
        try rt.defineMethod(rt.cEncoding, "inspect", inspect);
        try rt.defineMethod(rt.cEncoding, "dummy?", isDummy);
        try rt.defineMethod(rt.cEncoding, "ascii_compatible?", isAsciiCompatible);

        try rt.defineMethod(rt.cString, "encoding", strEncoding);
        try rt.defineMethod(rt.cString, "force_encoding", strForceEncoding);
    }
};

const testing = std.testing;

test "built-in indices match CRuby and round-trip through names" {
    try testing.expectEqual(@as(u8, 0), @backingInt(Index.ascii_8bit));
    try testing.expectEqual(@as(u8, 1), @backingInt(Index.utf_8));
    try testing.expectEqual(@as(u8, 2), @backingInt(Index.us_ascii));

    try testing.expectEqualStrings("UTF-8", name(.utf_8));
    try testing.expectEqual(Index.utf_8, fromName("UTF-8").?);
    try testing.expectEqual(Index.euc_jp, fromName("EUC-JP").?);
    try testing.expectEqual(@as(?Index, null), fromName("No-Such-Encoding"));
}

test "name lookup is case-insensitive and resolves aliases" {
    try testing.expectEqual(Index.utf_8, fromName("utf-8").?);
    try testing.expectEqual(Index.utf_8, fromName("UtF-8").?);
    // An alias resolves to its target's index; a replica gets one of its own.
    // `CP852` replicates `IBM852` — two indices, and `CP852`'s base is `IBM852`.
    try testing.expect(fromName("CP852").? != fromName("IBM852").?);
    try testing.expectEqual(fromName("IBM852").?, get(fromName("CP852").?).base.?);
    // `SJIS`, by contrast, is only a name — and, unhelpfully, a name for
    // `Windows-31J` rather than for `Shift_JIS`. CRuby does this too.
    try testing.expectEqual(fromName("Windows-31J").?, fromName("sjis").?);
    try testing.expect(fromName("Shift_JIS").? != fromName("sjis").?);
}

test "every generated name resolves, and to an in-range index" {
    for (table.names) |n| {
        const idx = fromName(n.name) orelse return error.NameDidNotResolve;
        try testing.expectEqual(n.index, idx);
        try testing.expect(isValid(idx));
    }
    try testing.expectEqual(@as(usize, 103), count);
    try testing.expectEqual(@as(usize, 171), table.names.len);
}

test "ascii compatibility follows CRuby's rule, not a stored flag" {
    // `min_len == 1 && !dummy` — see `rb_enc_asciicompat_inline`.
    try testing.expect(get(.utf_8).asciiCompatible());
    try testing.expect(get(.shift_jis).asciiCompatible());
    try testing.expect(!get(.utf_16be).asciiCompatible()); // min_len 2
    try testing.expect(!get(.utf_16).asciiCompatible()); // dummy
    for (entries) |e| {
        if (e.kind == .dummy) try testing.expect(!e.asciiCompatible());
    }
}
