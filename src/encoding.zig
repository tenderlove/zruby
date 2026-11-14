const std = @import("std");
const Value = @import("value.zig").Value;
const RString = @import("string.zig").RString;
const RArray = @import("array.zig").RArray;
const RHash = @import("hash.zig").RHash;
const RData = @import("data.zig").RData;
const DataType = @import("data.zig").DataType;
const RRegexp = @import("regexp.zig").RRegexp;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;

// std.c doesn't expose nl_langinfo / CODESET, and std.c.LC has a duplicate `.serenity` prong in this Zig build.
extern "c" fn setlocale(category: c_int, locale: ?[*:0]const u8) ?[*:0]const u8;
extern "c" fn nl_langinfo(item: c_int) ?[*:0]const u8;
const LC_CTYPE: c_int = switch (@import("builtin").os.tag) {
    .macos, .ios, .tvos, .watchos, .visionos, .freebsd, .openbsd, .netbsd, .dragonfly => 2,
    else => 0,
};
const CODESET: c_int = switch (@import("builtin").os.tag) {
    .macos, .ios, .tvos, .watchos, .visionos, .freebsd, .openbsd, .netbsd, .dragonfly => 0,
    .linux => 14,
    else => 0,
};

pub const table = @import("encoding/table.zig");
pub const coderange = @import("encoding/coderange.zig");
pub const chars = @import("encoding/chars.zig");
pub const onig = @import("encoding/onig.zig");
pub const CodeRange = coderange.CodeRange;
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

pub fn inspectName(idx: Index) []const u8 {
    return if (idx == .ascii_8bit) "BINARY (ASCII-8BIT)" else name(idx);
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

pub fn compatible(a: Value, b: Value) ?Index {
    const ia = a.encodingIndex();
    const ib = b.encodingIndex();
    if (ia == ib) return ia;

    if (b.cast(RString).byteLen() == 0) return ia;
    if (a.cast(RString).byteLen() == 0) {
        return if (get(ia).asciiCompatible() and b.asciiOnly()) ia else ib;
    }
    if (!get(ia).asciiCompatible() or !get(ib).asciiCompatible()) return null;

    // Whichever side is pure ASCII yields to the other; if neither is, two
    // different encodings have no common reading.
    const ca = a.coderange();
    const cb = b.coderange();
    if (ca != cb) {
        if (ca == .seven_bit) return ib;
        if (cb == .seven_bit) return ia;
    }
    if (cb == .seven_bit) return ia;
    if (ca == .seven_bit) return ib;
    return null;
}

/// `compatible`, raising `Encoding::CompatibilityError` instead of answering null.
pub fn check(rt: *Runtime, a: Value, b: Value) Error!Index {
    return compatible(a, b) orelse rt.raisef(
        rt.eCompatibilityError,
        "incompatible character encodings: {s} and {s}",
        .{ inspectName(a.encodingIndex()), inspectName(b.encodingIndex()) },
    );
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
        if (indexOf(arg)) |idx| return of(rt, idx);
        const s = try coerceToStr(rt, arg);
        const n = s.cast(RString).slice();
        if (std.ascii.eqlIgnoreCase(n, "locale")) {
            const charmap = rt.locale_charmap_str.cast(RString).slice();
            return of(rt, fromName(charmap) orelse .us_ascii);
        }
        if (std.ascii.eqlIgnoreCase(n, "external") or std.ascii.eqlIgnoreCase(n, "filesystem")) {
            return rt.default_external_encoding;
        }
        if (std.ascii.eqlIgnoreCase(n, "internal")) {
            return rt.default_internal_encoding;
        }
        return of(rt, fromName(n) orelse
            return rt.raisef(rt.eArgumentError, "unknown encoding name - {s}", .{n}));
    }

    fn coerceToStr(rt: *Runtime, arg: Value) Error!Value {
        if (arg.isString()) return arg;
        const scope = rt.newScope();
        defer scope.release();
        const held = scope.holdRef(arg);
        const id_to_str = try rt.intern("to_str");
        if (rt.findMethod(held.get(), id_to_str) != null) {
            const converted = try rt.dispatch(id_to_str, held.get(), &.{});
            if (!converted.isString()) {
                return rt.raisef(rt.eTypeError, "can't convert {s} into String ({s}#to_str gives {s})", .{
                    rt.nameOfClassOf(held.get()),
                    rt.nameOfClassOf(held.get()),
                    rt.nameOfClassOf(converted),
                });
            }
            return converted;
        }
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(held.get())});
    }

    pub fn coerce(rt: *Runtime, arg: Value) Error!Index {
        if (indexOf(arg)) |idx| return idx;
        const s = try coerceToStr(rt, arg);
        const n = s.cast(RString).slice();
        return fromName(n) orelse
            rt.raisef(rt.eArgumentError, "unknown encoding name - {s}", .{n});
    }

    fn localeCharmap(rt: *Runtime, _: Value) Error!Value {
        return rt.newString(rt.locale_charmap_str.cast(RString).slice());
    }

    fn defaultExternal(rt: *Runtime, _: Value) Error!Value {
        return rt.default_external_encoding;
    }

    fn setDefaultExternal(rt: *Runtime, _: Value, arg: Value) Error!Value {
        if (arg.isNil()) {
            return rt.raisef(rt.eArgumentError, "default external cannot be nil", .{});
        }
        const enc = try find(rt, Value.qnil, arg);
        rt.default_external_encoding = enc;
        return arg;
    }

    fn defaultInternal(rt: *Runtime, _: Value) Error!Value {
        return rt.default_internal_encoding;
    }

    fn setDefaultInternal(rt: *Runtime, _: Value, arg: Value) Error!Value {
        if (arg.isNil()) {
            rt.default_internal_encoding = Value.qnil;
            return Value.qnil;
        }
        const enc = try find(rt, Value.qnil, arg);
        rt.default_internal_encoding = enc;
        return arg;
    }

    const EncInfo = struct {
        idx: Index,
        empty: bool,
        seven_bit: bool,
    };

    fn encInfoOf(rt: *Runtime, v: Value) ?EncInfo {
        if (v.isString()) {
            return .{
                .idx = v.encodingIndex(),
                .empty = v.cast(RString).byteLen() == 0,
                .seven_bit = v.coderange() == .seven_bit,
            };
        }
        if (v.isSymbol()) {
            const bytes = rt.symbols.nameOf(v.toSymbolId());
            const seven_bit = coderange.searchNonAscii(bytes) == null;
            return .{
                .idx = if (seven_bit) .us_ascii else .utf_8,
                .empty = bytes.len == 0,
                .seven_bit = seven_bit,
            };
        }
        if (v.isHeapObject() and v.header().bits.layout == .regexp) {
            const re = v.cast(RRegexp);
            const src = re.src;
            return .{
                .idx = re.encIndex(),
                .empty = src.cast(RString).byteLen() == 0,
                .seven_bit = src.coderange() == .seven_bit,
            };
        }
        if (indexOf(v)) |idx| {
            return .{
                .idx = idx,
                .empty = false,
                .seven_bit = idx == .us_ascii,
            };
        }
        return null;
    }

    fn encCompatible(rt: *Runtime, _: Value, a: Value, b: Value) Error!Value {
        const ia = encInfoOf(rt, a) orelse return Value.qnil;
        const ib = encInfoOf(rt, b) orelse return Value.qnil;

        const res: ?Index = blk: {
            if (ia.idx == ib.idx) break :blk ia.idx;
            if (ib.empty) break :blk ia.idx;
            if (ia.empty) {
                break :blk if (get(ia.idx).asciiCompatible() and ib.seven_bit) ia.idx else ib.idx;
            }
            if (!get(ia.idx).asciiCompatible() or !get(ib.idx).asciiCompatible()) break :blk null;
            if (ia.seven_bit != ib.seven_bit) break :blk if (ia.seven_bit) ib.idx else ia.idx;
            if (ib.seven_bit) break :blk ia.idx;
            break :blk null;
        };
        return if (res) |idx| of(rt, idx) else Value.qnil;
    }

    /// `Encoding.list`
    fn list(rt: *Runtime, _: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const out = scope.holdRef(try rt.newArray(count));
        for (0..count) |i| {
            out.get().cast(RArray).pushPresized(rt.heap, rt.encodings.cast(RArray).slice()[i]);
        }
        return out.get();
    }

    /// `Encoding.name_list`
    fn nameList(rt: *Runtime, _: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const out = scope.holdRef(try rt.newArray(table.names.len));
        for (table.names) |n| {
            const s = try rt.newString(n.name);
            try out.get().cast(RArray).push(rt, s);
        }
        return out.get();
    }

    /// `Encoding.aliases` — alias name => the name it resolves to.
    fn aliasHash(rt: *Runtime, _: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const h = scope.holdRef(try RHash.init(rt, table.aliases.len + 4, rt.cHash));
        for (table.aliases) |a| {
            const k = scope.holdRef(try rt.newString(a.name));
            const v = try rt.newString(name(a.index));
            try h.get().cast(RHash).put(rt, k.get(), v);
        }
        const locale_idx = fromName(rt.locale_charmap_str.cast(RString).slice()) orelse .us_ascii;
        const ext_name = name(indexOf(rt.default_external_encoding).?);
        const specials = [_]struct { []const u8, []const u8 }{
            .{ "locale", name(locale_idx) },
            .{ "external", ext_name },
            .{ "filesystem", ext_name },
        };
        for (specials) |sp| {
            const k = scope.holdRef(try rt.newString(sp[0]));
            const v = try rt.newString(sp[1]);
            try h.get().cast(RHash).put(rt, k.get(), v);
        }
        if (indexOf(rt.default_internal_encoding)) |int_idx| {
            const k = scope.holdRef(try rt.newString("internal"));
            const v = try rt.newString(name(int_idx));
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
        const scope = rt.newScope();
        defer scope.release();
        const out = scope.holdRef(try rt.newArray(4));
        const first = try rt.newString(name(idx));
        try out.get().cast(RArray).push(rt, first);
        for (table.aliases) |a| {
            if (a.index != idx) continue;
            const s = try rt.newString(a.name);
            try out.get().cast(RArray).push(rt, s);
        }
        return out.get();
    }

    fn inspect(rt: *Runtime, recv: Value) Error!Value {
        const idx = try indexOrRaise(rt, recv);
        var buf: [128]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "#<Encoding:{s}{s}>", .{
            inspectName(idx),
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

    fn encDump(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        if (args.len > 1) return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 0..1)", .{args.len});
        return RString.initIn(rt, name(try indexOrRaise(rt, recv)), rt.cString, .ascii_8bit);
    }

    /// `String#encoding`.
    fn strEncoding(rt: *Runtime, recv: Value) Error!Value {
        return of(rt, recv.encodingIndex());
    }

    /// `String#force_encoding`
    fn strForceEncoding(rt: *Runtime, recv: Value, arg: Value) Error!Value {
        if (recv.isFrozen()) {
            return rt.raisef(rt.eFrozenError, "can't modify frozen String: {s}", .{recv.cast(RString).slice()});
        }
        recv.forceEncoding(try coerce(rt, arg));
        return recv;
    }

    /// `String#valid_encoding?`
    fn strValidEncoding(_: *Runtime, recv: Value) Error!Value {
        return Value.fromBool(recv.coderange() != .broken);
    }

    /// `String#ascii_only?`
    fn strAsciiOnly(_: *Runtime, recv: Value) Error!Value {
        return Value.fromBool(recv.asciiOnly());
    }

    pub fn initialize(rt: *Runtime) !void {
        rt.cEncoding = try rt.defineClass("Encoding", rt.cObject);
        try rt.undefAllocFunc(rt.cEncoding);
        rt.eEncodingError = try rt.defineClass("EncodingError", rt.eStandardError);
        rt.eCompatibilityError = try rt.defineClassUnder(rt.cEncoding, "CompatibilityError", rt.eEncodingError);

        const scope = rt.newScope();
        defer scope.release();
        const objs = scope.holdRef(try rt.newArray(count));
        // Published before the loop so a collection triggered by one of the
        // allocations below finds the array reachable from a root.
        rt.encodings = objs.get();
        for (0..count) |i| {
            const cell: *anyopaque = @ptrCast(@constCast(&index_cells[i]));
            // `RData.init` allocates. Root its result before forming the array
            // receiver: a compacting collection moves `objs`, invalidating any
            // `RArray` pointer obtained before that allocation.
            const encoding = scope.holdRef(try RData.init(rt, rt.cEncoding, &encoding_data_type, cell));
            try objs.get().cast(RArray).push(rt, encoding.get());
        }
        rt.encodings = objs.get();

        for (table.consts) |c| {
            _ = try rt.constSet(rt.cEncoding, try rt.intern(c.name), of(rt, c.index));
        }

        _ = setlocale(LC_CTYPE, "");
        const codeset_z = nl_langinfo(CODESET);
        const codeset = if (codeset_z) |p| std.mem.span(p) else "US-ASCII";
        const charmap = if (codeset.len == 0) "US-ASCII" else codeset;
        rt.locale_charmap_str = try rt.newString(charmap);
        const locale_idx = fromName(charmap) orelse .us_ascii;
        rt.default_external_encoding = of(rt, locale_idx);
        rt.default_internal_encoding = Value.qnil;

        const meta = scope.holdRef(try rt.singletonClassOf(rt.cEncoding));
        try rt.defineFrozenMethod(meta.get(), "find", find);
        try rt.defineFrozenMethod(meta.get(), "list", list);
        try rt.defineFrozenMethod(meta.get(), "name_list", nameList);
        try rt.defineFrozenMethod(meta.get(), "aliases", aliasHash);
        try rt.defineFrozenMethod(meta.get(), "locale_charmap", localeCharmap);
        try rt.defineFrozenMethod(meta.get(), "default_external", defaultExternal);
        try rt.defineFrozenMethod(meta.get(), "default_external=", setDefaultExternal);
        try rt.defineFrozenMethod(meta.get(), "default_internal", defaultInternal);
        try rt.defineFrozenMethod(meta.get(), "default_internal=", setDefaultInternal);
        try rt.defineFrozenMethod(meta.get(), "compatible?", encCompatible);
        try rt.defineFrozenMethod(meta.get(), "_load", find);

        try rt.defineFrozenMethod(rt.cEncoding, "name", encName);
        try rt.aliasMethod(rt.cEncoding, try rt.intern("to_s"), try rt.intern("name"));
        try rt.defineFrozenMethod(rt.cEncoding, "names", encNames);
        try rt.defineFrozenMethod(rt.cEncoding, "inspect", inspect);
        try rt.defineFrozenMethod(rt.cEncoding, "dummy?", isDummy);
        try rt.defineFrozenMethod(rt.cEncoding, "ascii_compatible?", isAsciiCompatible);
        try rt.defineFrozenMethod(rt.cEncoding, "_dump", encDump);

        try rt.defineFrozenMethod(rt.cString, "encoding", strEncoding);
        try rt.defineFrozenMethod(rt.cString, "force_encoding", strForceEncoding);
        try rt.defineFrozenMethod(rt.cString, "valid_encoding?", strValidEncoding);
        try rt.defineFrozenMethod(rt.cString, "ascii_only?", strAsciiOnly);
    }
};

const testing = std.testing;

const Gc = @import("gc.zig").Gc;
const Process = @import("process.zig").Process;

/// A string on a bare heap, tagged `idx`. No runtime: nothing below `check`
/// needs one, and these are pure functions of two `Value`s.
fn str(vm: *Process, bytes: []const u8, idx: Index) !Value {
    const v = try vm.newString(bytes);
    v.setEncodingIndex(idx);
    return v;
}

test "the code range is scanned once and cached in the header" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try str(vm, "caf\xc3\xa9", .utf_8);
    try testing.expectEqual(CodeRange.unknown, v.cachedCoderange());
    try testing.expectEqual(CodeRange.valid, v.coderange());
    try testing.expectEqual(CodeRange.valid, v.cachedCoderange());

    // Retagging invalidates it: the same bytes mean something else now.
    v.forceEncoding(.ascii_8bit);
    try testing.expectEqual(CodeRange.unknown, v.cachedCoderange());

    // Except when the string is ASCII-only, which no ASCII-compatible encoding
    // can change, so that one answer survives.
    const a = try str(vm, "abc", .utf_8);
    try testing.expectEqual(CodeRange.seven_bit, a.coderange());
    a.forceEncoding(.iso_8859_1);
    try testing.expectEqual(CodeRange.seven_bit, a.cachedCoderange());
}

test "a multi-byte encoding scans and caches like any other" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try str(vm, "\xa4\xa2", .euc_jp);
    try testing.expectEqual(CodeRange.valid, v.coderange());
    try testing.expectEqual(CodeRange.valid, v.cachedCoderange());

    const bad = try str(vm, "\xa4\x20", .euc_jp);
    try testing.expectEqual(CodeRange.broken, bad.coderange());
}

test "compatible: whichever side is pure ASCII yields to the other" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Held: every `str` after the first allocates, and a moving collector relocates (or,
    // for an unrooted value, reclaims) the ones made before it.
    const scope = vm.newScope();
    defer scope.release();

    const ascii = scope.holdRef(try str(vm, "abc", .utf_8));
    const utf8 = scope.holdRef(try str(vm, "caf\xc3\xa9", .utf_8));
    const bin = scope.holdRef(try str(vm, "\xff\xfe", .ascii_8bit));
    const empty = scope.holdRef(try str(vm, "", .ascii_8bit));
    const latin = scope.holdRef(try str(vm, "\xe9", .iso_8859_1));

    try testing.expectEqual(Index.utf_8, compatible(ascii.get(), utf8.get()).?);
    // 7-bit on the left, so the binary side wins even though it is the operand.
    try testing.expectEqual(Index.ascii_8bit, compatible(ascii.get(), bin.get()).?);
    try testing.expectEqual(Index.ascii_8bit, compatible(bin.get(), ascii.get()).?);
    // An empty right operand never forces anything...
    try testing.expectEqual(Index.utf_8, compatible(utf8.get(), empty.get()).?);
    // ...but an empty *left* one still wins when the right side is ASCII-only,
    // which is the asymmetry in `enc_compatible_latter`, not a slip here.
    try testing.expectEqual(Index.ascii_8bit, compatible(empty.get(), ascii.get()).?);
    // Two non-ASCII strings in different encodings have no common reading.
    try testing.expectEqual(null, compatible(utf8.get(), bin.get()));
    try testing.expectEqual(null, compatible(utf8.get(), latin.get()));
    // Neither does anything at all with a non-ASCII-compatible encoding.
    const be = scope.holdRef(try str(vm, "\x00a", .utf_16be));
    try testing.expectEqual(null, compatible(ascii.get(), be.get()));
}

test "comparable is weaker than compatible" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Held: each `str` allocates, and under a moving collector that relocates (or, for
    // an unrooted value, reclaims) the strings made before it. The handles follow.
    const scope = vm.newScope();
    defer scope.release();

    const bin = scope.holdRef(try str(vm, "\xff", .ascii_8bit));
    const latin = scope.holdRef(try str(vm, "\xff", .iso_8859_1));
    const ascii = scope.holdRef(try str(vm, "a", .utf_8));
    const binascii = scope.holdRef(try str(vm, "a", .ascii_8bit));

    // Same bytes, two encodings, neither 7-bit: not the same string.
    try testing.expect(!bin.get().comparableTo(latin.get()));
    // Same bytes, one of them 7-bit and both encodings ASCII-compatible: equal,
    // even though `compatible` would still have to pick a side.
    try testing.expect(ascii.get().comparableTo(binascii.get()));
    // An empty operand compares with anything, including an incompatible encoding.
    const be = scope.holdRef(try str(vm, "", .utf_16be));
    try testing.expect(be.get().comparableTo(bin.get()));
}

test "built-in indices match CRuby and round-trip through names" {
    try testing.expectEqual(0, @backingInt(Index.ascii_8bit));
    try testing.expectEqual(1, @backingInt(Index.utf_8));
    try testing.expectEqual(2, @backingInt(Index.us_ascii));

    try testing.expectEqualStrings("UTF-8", name(.utf_8));
    try testing.expectEqual(Index.utf_8, fromName("UTF-8").?);
    try testing.expectEqual(Index.euc_jp, fromName("EUC-JP").?);
    try testing.expectEqual(null, fromName("No-Such-Encoding"));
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
    try testing.expectEqual(103, count);
    try testing.expectEqual(171, table.names.len);
}

test "ascii compatibility is derived, not a stored flag" {
    // `min_len == 1 and not dummy`.
    try testing.expect(get(.utf_8).asciiCompatible());
    try testing.expect(get(.shift_jis).asciiCompatible());
    try testing.expect(!get(.utf_16be).asciiCompatible()); // min_len 2
    try testing.expect(!get(.utf_16).asciiCompatible()); // dummy
    for (entries) |e| {
        if (e.kind == .dummy) try testing.expect(!e.asciiCompatible());
    }
}
