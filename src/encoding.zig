const std = @import("std");
const Value = @import("value.zig").Value;
const RString = @import("string.zig").RString;
const RArray = @import("array.zig").RArray;
const RHash = @import("hash.zig").RHash;
const RData = @import("data.zig").RData;
const DataType = @import("data.zig").DataType;
const RRegexp = @import("regexp.zig").RRegexp;
const runtime = @import("runtime.zig");
const transcode = @import("transcode.zig");
const handle = @import("handle.zig");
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
pub const index_cells: [count]Index = blk: {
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

    pub fn coerceToStr(rt: *Runtime, arg: Value) Error!Value {
        if (arg.isString()) return arg;
        const scope = rt.newScope();
        defer scope.release();
        const held = scope.holdRef(arg);
        const id_to_str = try rt.intern("to_str");
        if (try @import("object.zig").RObject.respondTo(rt, held.get(), Value.fromSymbolId(id_to_str), true)) {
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
        is_regexp: bool = false,
        is_str: bool = false,
    };

    fn encInfoOf(rt: *Runtime, v: Value) ?EncInfo {
        if (v.isString()) {
            return .{
                .idx = v.encodingIndex(),
                .empty = v.cast(RString).byteLen() == 0,
                .seven_bit = v.coderange() == .seven_bit,
                .is_str = true,
            };
        }
        if (v.isSymbol()) {
            const sym_id = v.toSymbolId();
            const bytes = rt.symbols.nameOf(sym_id);
            return .{
                .idx = rt.symbolEncoding(sym_id),
                .empty = bytes.len == 0,
                .seven_bit = coderange.searchNonAscii(bytes) == null,
            };
        }
        if (v.isHeapObject() and v.header().bits.layout == .regexp) {
            const re = v.cast(RRegexp);
            const src = re.src;
            return .{
                .idx = re.encIndex(),
                .empty = src.cast(RString).byteLen() == 0,
                .seven_bit = src.coderange() == .seven_bit,
                .is_regexp = true,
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
            if (ib.is_str and ib.empty) break :blk ia.idx;
            if (ia.is_str and ia.empty) {
                break :blk if (get(ia.idx).asciiCompatible() and ib.seven_bit) ia.idx else ib.idx;
            }
            if (!get(ia.idx).asciiCompatible() or !get(ib.idx).asciiCompatible()) break :blk null;
            if (ia.is_regexp and ib.is_str and ib.seven_bit) break :blk ib.idx;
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

    pub fn isHashLike(rt: *Runtime, v: Value) Error!?Value {
        if (v.isHash()) return v;
        const id = try rt.intern("to_hash");
        if (rt.findMethod(v, id) != null) {
            const h = try rt.dispatch(id, v, &.{});
            if (!h.isHash()) {
                return rt.raisef(rt.eTypeError, "can't convert {s} into Hash ({s}#to_hash gives {s})", .{
                    rt.nameOfClassOf(v),
                    rt.nameOfClassOf(v),
                    rt.nameOfClassOf(h),
                });
            }
            return h;
        }
        return null;
    }

    fn isSym(rt: *Runtime, v: Value, n: []const u8) bool {
        return v.isSymbol() and std.mem.eql(u8, rt.symbols.nameOf(v.toSymbolId()), n);
    }

    fn opt(rt: *Runtime, h: Handle, key: []const u8) Error!Value {
        const k = Value.fromSymbolId(try rt.intern(key));
        return (try h.get().cast(RHash).get(rt, k)) orelse Value.qnil;
    }

    pub const Handle = handle.Ref;

    fn econvOpts(rt: *Runtime, h: Handle, ecflags0: u32) Error!u32 {
        var ecflags = ecflags0;
        var v = try opt(rt, h, "invalid");
        if (!v.isNil()) {
            if (!isSym(rt, v, "replace")) return rt.raiseWith(rt.eArgumentError, "unknown value for invalid character option");
            ecflags |= transcode.INVALID_REPLACE;
        }
        v = try opt(rt, h, "undef");
        if (!v.isNil()) {
            if (!isSym(rt, v, "replace")) return rt.raiseWith(rt.eArgumentError, "unknown value for undefined character option");
            ecflags |= transcode.UNDEF_REPLACE;
        }
        v = try opt(rt, h, "replace");
        if (!v.isNil() and ecflags & transcode.INVALID_REPLACE == 0) ecflags |= transcode.UNDEF_REPLACE;

        v = try opt(rt, h, "xml");
        if (!v.isNil()) {
            if (isSym(rt, v, "text")) {
                ecflags |= transcode.XML_TEXT_DECORATOR | transcode.UNDEF_HEX_CHARREF;
            } else if (isSym(rt, v, "attr")) {
                ecflags |= transcode.XML_ATTR_CONTENT_DECORATOR | transcode.XML_ATTR_QUOTE_DECORATOR | transcode.UNDEF_HEX_CHARREF;
            } else if (v.isSymbol()) {
                return rt.raisef(rt.eArgumentError, "unexpected value for xml option: {s}", .{rt.symbols.nameOf(v.toSymbolId())});
            } else {
                return rt.raiseWith(rt.eArgumentError, "unexpected value for xml option");
            }
        }

        var newlineflag: u2 = 0;
        v = try opt(rt, h, "newline");
        if (!v.isNil()) {
            newlineflag = 2;
            ecflags &= ~transcode.NEWLINE_DECORATOR_MASK;
            if (isSym(rt, v, "universal")) {
                ecflags |= transcode.UNIVERSAL_NEWLINE_DECORATOR;
            } else if (isSym(rt, v, "crlf")) {
                ecflags |= transcode.CRLF_NEWLINE_DECORATOR;
            } else if (isSym(rt, v, "cr")) {
                ecflags |= transcode.CR_NEWLINE_DECORATOR;
            } else if (isSym(rt, v, "lf")) {
                ecflags |= transcode.LF_NEWLINE_DECORATOR;
            } else if (v.isSymbol()) {
                return rt.raisef(rt.eArgumentError, "unexpected value for newline option: {s}", .{rt.symbols.nameOf(v.toSymbolId())});
            } else {
                return rt.raiseWith(rt.eArgumentError, "unexpected value for newline option");
            }
        }
        var setflags: u32 = 0;
        const names = [_]struct { []const u8, u32 }{
            .{ "universal_newline", transcode.UNIVERSAL_NEWLINE_DECORATOR },
            .{ "crlf_newline", transcode.CRLF_NEWLINE_DECORATOR },
            .{ "cr_newline", transcode.CR_NEWLINE_DECORATOR },
            .{ "lf_newline", transcode.LF_NEWLINE_DECORATOR },
        };
        for (names) |n| {
            v = try opt(rt, h, n[0]);
            if (v.isTruthy()) setflags |= n[1];
            if (!v.isNil()) newlineflag |= 1;
        }
        switch (newlineflag) {
            1 => ecflags = (ecflags & ~transcode.NEWLINE_DECORATOR_MASK) | setflags,
            3 => if (rt.globalGet(try rt.intern("$VERBOSE")) == Value.qtrue)
                try rt.warn(null, null, ":newline option precedes other newline options"),
            else => {},
        }
        return ecflags;
    }

    pub const EcOpts = struct {
        flags: u32 = 0,
        replace: ?Handle = null,
        fallback: ?Handle = null,
    };

    pub fn prepareOptions(rt: *Runtime, scope: handle.Scope, h: Handle, ecflags: u32) Error!EcOpts {
        var out: EcOpts = .{ .flags = try econvOpts(rt, h, ecflags) };
        var v = try opt(rt, h, "replace");
        if (!v.isNil()) {
            const s = scope.holdRef(try coerceToStr(rt, v));
            if (s.get().coderange() == .broken) {
                const dumped = try rt.callRuby(s.get(), "dump", &.{});
                return rt.raisef(rt.eArgumentError, "replacement string is broken: {s} as {s}", .{
                    dumped.cast(RString).slice(),
                    name(s.get().encodingIndex()),
                });
            }
            out.replace = s;
        }
        v = try opt(rt, h, "fallback");
        if (!v.isNil()) {
            const held = scope.holdRef(v);
            if (try isHashLike(rt, held.get())) |hash| {
                out.fallback = scope.holdRef(hash);
            } else if (rt.isKindOf(held.get(), rt.cProc) or rt.isKindOf(held.get(), rt.cMethod) or blk: {
                const aref = try rt.intern("[]");
                break :blk rt.findMethod(held.get(), aref) != null;
            }) {
                out.fallback = held;
            }
        }
        return out;
    }

    /// An encoding argument: its index when it names one, and the name either way.
    pub const EncArg = struct { idx: ?Index, name: []const u8, owned: ?[]u8 = null };

    pub fn encArg(rt: *Runtime, arg: Value) Error!EncArg {
        if (indexOf(arg)) |idx| return .{ .idx = idx, .name = name(idx) };
        const s = try coerceToStr(rt, arg);
        const n = s.cast(RString).slice();
        const idx: ?Index = if (std.ascii.eqlIgnoreCase(n, "locale"))
            fromName(rt.locale_charmap_str.cast(RString).slice()) orelse .us_ascii
        else if (std.ascii.eqlIgnoreCase(n, "external") or std.ascii.eqlIgnoreCase(n, "filesystem"))
            indexOf(rt.default_external_encoding)
        else if (std.ascii.eqlIgnoreCase(n, "internal"))
            indexOf(rt.default_internal_encoding)
        else
            fromName(n);
        if (idx) |i| return .{ .idx = i, .name = name(i) };
        const owned = try rt.mem.dupe(u8, n);
        return .{ .idx = null, .name = owned, .owned = owned };
    }

    pub fn raiseConverterNotFound(rt: *Runtime, sname: []const u8, dname: []const u8, ecflags: u32) Error {
        var msg: std.ArrayList(u8) = .empty;
        defer msg.deinit(rt.mem);
        try msg.appendSlice(rt.mem, "code converter not found (");
        try transcode.description(&msg, rt.mem, sname, dname, ecflags);
        try msg.append(rt.mem, ')');
        return rt.raiseWith(rt.eConverterNotFoundError, msg.items);
    }

    fn dumpBytes(rt: *Runtime, bytes: []const u8) Error!Value {
        const s = try RString.initIn(rt, bytes, rt.cString, .ascii_8bit);
        return rt.callRuby(s, "dump", &.{});
    }

    fn setHidden(rt: *Runtime, obj: Handle, key: []const u8, v: Value) Error!void {
        const scope = rt.newScope();
        defer scope.release();
        const held = scope.holdRef(v);
        const id = try rt.intern(key);
        try obj.get().ivarSet(rt, id, held.get());
    }

    /// The exception for the error `ec` stopped on.
    pub fn econvException(rt: *Runtime, ec: *transcode.Econv) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const le = ec.last_error;
        switch (le.result) {
            .invalid_byte_sequence, .incomplete_input, .undefined_conversion => {},
            else => return Value.qnil,
        }
        var msg: std.ArrayList(u8) = .empty;
        defer msg.deinit(rt.mem);
        var exc: Handle = undefined;
        switch (le.result) {
            .invalid_byte_sequence, .incomplete_input => {
                const bytes = scope.holdRef(try RString.initIn(rt, le.error_bytes, rt.cString, .ascii_8bit));
                const dumped = try dumpBytes(rt, le.error_bytes);
                var again = scope.holdRef(Value.qnil);
                if (le.result == .incomplete_input) {
                    try msg.print(rt.mem, "incomplete {s} on {s}", .{ dumped.cast(RString).slice(), le.source_encoding });
                } else if (le.readagain_len != 0) {
                    const held_dumped = scope.holdRef(dumped);
                    again = scope.holdRef(try RString.initIn(rt, le.readagainBytes(), rt.cString, .ascii_8bit));
                    const dumped2 = try dumpBytes(rt, le.readagainBytes());
                    try msg.print(rt.mem, "{s} followed by {s} on {s}", .{ held_dumped.get().cast(RString).slice(), dumped2.cast(RString).slice(), le.source_encoding });
                } else {
                    try msg.print(rt.mem, "{s} on {s}", .{ dumped.cast(RString).slice(), le.source_encoding });
                }
                const m = try rt.newString(msg.items);
                exc = scope.holdRef(try rt.newException(rt.eInvalidByteSequenceError, m));
                try setHidden(rt, exc, "error_bytes", bytes.get());
                try setHidden(rt, exc, "readagain_bytes", again.get());
                try setHidden(rt, exc, "incomplete_input", Value.fromBool(le.result == .incomplete_input));
            },
            .undefined_conversion => {
                var shown: ?[]const u8 = null;
                var buf: [16]u8 = undefined;
                if (std.mem.eql(u8, le.source_encoding, "UTF-8")) {
                    if (std.unicode.utf8ByteSequenceLength(le.error_bytes[0])) |n| {
                        if (n == le.error_bytes.len) {
                            if (std.unicode.utf8Decode(le.error_bytes)) |cp| {
                                shown = std.fmt.bufPrint(&buf, "U+{X:0>4}", .{cp}) catch unreachable;
                            } else |_| {}
                        }
                    } else |_| {}
                }
                const dumped = if (shown == null) scope.holdRef(try dumpBytes(rt, le.error_bytes)) else null;
                const what = shown orelse dumped.?.get().cast(RString).slice();
                if (std.mem.eql(u8, le.source_encoding, ec.source_encoding_name) and
                    std.mem.eql(u8, le.destination_encoding, ec.destination_encoding_name))
                {
                    try msg.print(rt.mem, "{s} from {s} to {s}", .{ what, le.source_encoding, le.destination_encoding });
                } else {
                    try msg.print(rt.mem, "{s} to {s} in conversion from {s}", .{ what, le.destination_encoding, ec.source_encoding_name });
                    for (ec.elems.items) |e| {
                        if (!e.tc.tr.isDecorator()) try msg.print(rt.mem, " to {s}", .{e.tc.tr.dst});
                    }
                }
                const bytes = scope.holdRef(try RString.initIn(rt, le.error_bytes, rt.cString, fromName(le.source_encoding) orelse .ascii_8bit));
                const m = try rt.newString(msg.items);
                exc = scope.holdRef(try rt.newException(rt.eUndefinedConversionError, m));
                try setHidden(rt, exc, "error_char", bytes.get());
            },
            else => unreachable,
        }
        try setHidden(rt, exc, "source_encoding_name", try rt.newString(le.source_encoding));
        try setHidden(rt, exc, "destination_encoding_name", try rt.newString(le.destination_encoding));
        if (fromName(le.source_encoding)) |i| try setHidden(rt, exc, "source_encoding", of(rt, i));
        if (fromName(le.destination_encoding)) |i| try setHidden(rt, exc, "destination_encoding", of(rt, i));
        return exc.get();
    }

    fn fallbackCall(rt: *Runtime, fallback: Handle, c: Handle) Error!Value {
        const f = fallback.get();
        const callable = !f.isHash() and (rt.isKindOf(f, rt.cProc) or rt.isKindOf(f, rt.cMethod));
        const id = try rt.intern(if (callable) "call" else "[]");
        return rt.dispatch(id, fallback.get(), &.{c.get()});
    }

    /// Converts `src` and returns the result, owned.
    pub fn convertBytes(rt: *Runtime, src: []const u8, sname: []const u8, dname: []const u8, ecflags: u32, opts: EcOpts) Error![]u8 {
        return transcodeLoop(rt, null, src, sname, dname, ecflags, opts);
    }

    /// Converts `src` (a copy of `source`'s bytes when `source` is non-null) and returns the result, owned.
    fn transcodeLoop(rt: *Runtime, source: ?Handle, src: []const u8, sname: []const u8, dname: []const u8, ecflags: u32, opts: EcOpts) Error![]u8 {
        const ec = try transcode.Econv.open(rt.mem, &rt.transcoders, sname, dname, ecflags) orelse
            return raiseConverterNotFound(rt, sname, dname, ecflags);
        defer ec.close();
        if (opts.replace) |r| {
            if (!try ec.setReplacement(r.get().cast(RString).slice(), name(r.get().encodingIndex())))
                return raiseConverterNotFound(rt, sname, dname, ecflags);
        }
        const max_output: usize = if (ec.last_tc) |tc| tc.tr.max_output else 1;

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(rt.mem);
        try out.ensureTotalCapacity(rt.mem, src.len + 30);
        var in_pos: usize = 0;
        while (true) {
            var pos = out.items.len;
            const ret = try ec.convert(src, &in_pos, out.allocatedSlice(), &pos, 0);
            out.items.len = pos;
            if (opts.fallback != null and ret == .undefined_conversion) {
                const scope = rt.newScope();
                defer scope.release();
                const le = ec.last_error;
                const c = scope.holdRef(try RString.initIn(rt, le.error_bytes, rt.cString, fromName(le.source_encoding) orelse .ascii_8bit));
                var rep = scope.holdRef(try fallbackCall(rt, opts.fallback.?, c));
                if (!rep.get().isNil() and rep.get() != Value.absent) rep = scope.holdRef(try coerceToStr(rt, rep.get()));
                if (source) |src_h| {
                    if (!std.mem.eql(u8, src_h.get().cast(RString).slice(), src))
                        return rt.raiseWith(rt.eRuntimeError, "string modified");
                }
                if (!rep.get().isNil() and rep.get() != Value.absent) {
                    if (!try ec.insertOutput(rep.get().cast(RString).slice(), name(rep.get().encodingIndex())))
                        return rt.raiseWith(rt.eArgumentError, "too big fallback string");
                    continue;
                }
            }
            switch (ret) {
                .invalid_byte_sequence, .incomplete_input, .undefined_conversion => {
                    rt.errinfo = try econvException(rt, ec);
                    return error.RubyException;
                },
                .destination_buffer_full => {
                    try out.ensureTotalCapacity(rt.mem, (out.items.len + max_output) * 2);
                    continue;
                },
                else => break,
            }
        }
        return out.toOwnedSlice(rt.mem);
    }

    /// The bytes of `str` with invalid sequences replaced, or null when there are
    /// none. `repl` must already be a valid string compatible with `idx`.
    fn scrub(rt: *Runtime, bytes: []const u8, idx: Index, repl: ?[]const u8) Error!?[]u8 {
        const e = get(idx);
        if (e.kind == .dummy) return null;
        const enc = onig.encodingFor(idx) orelse return null;
        const rep: []const u8 = repl orelse if (e.asciiCompatible())
            (if (idx == .utf_8) "\xEF\xBF\xBD" else "?")
        else switch (idx) {
            .utf_16be => "\xFF\xFD",
            .utf_16le => "\xFD\xFF",
            .utf_32be => "\x00\x00\xFF\xFD",
            .utf_32le => "\xFD\xFF\x00\x00",
            else => "?",
        };
        const minlen: usize = e.min_len;
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(rt.mem);
        var dirty = false;
        var p: usize = 0;
        var p1: usize = 0;
        while (p < bytes.len) {
            switch (onig.preciseLen(enc, bytes[p..])) {
                .needmore => break,
                .char => |n| p += n,
                .invalid => {
                    dirty = true;
                    try buf.appendSlice(rt.mem, bytes[p1..p]);
                    var clen: usize = @min(e.max_len, bytes.len - p);
                    if (clen <= minlen * 2) {
                        clen = minlen;
                    } else {
                        clen -= minlen;
                        while (clen > minlen) : (clen -= minlen) {
                            switch (onig.preciseLen(enc, bytes[p .. p + clen])) {
                                .needmore => break,
                                .invalid => {},
                                .char => unreachable,
                            }
                        }
                    }
                    try buf.appendSlice(rt.mem, rep);
                    p += clen;
                    p1 = p;
                },
            }
        }
        if (!dirty and p == bytes.len) {
            buf.deinit(rt.mem);
            return null;
        }
        try buf.appendSlice(rt.mem, bytes[p1..p]);
        if (p < bytes.len) try buf.appendSlice(rt.mem, rep);
        return try buf.toOwnedSlice(rt.mem);
    }

    /// The result of a conversion: the target index, or null when the string
    /// comes back as it was, and the new bytes when there are any.
    pub const Transcoded = struct { idx: ?Index, bytes: ?[]u8 = null };

    pub fn strTranscode(rt: *Runtime, scope: handle.Scope, self_str: Handle, args: Handle, ecflags0: u32, opts: EcOpts) Error!Transcoded {
        const argc = args.get().cast(RArray).slice().len;
        var ecflags = ecflags0;
        var explicitly_invalid_replace = true;
        const arg1 = scope.holdRef(if (argc == 0) blk: {
            var a = rt.default_internal_encoding;
            if (a.isNil()) {
                if (ecflags == 0) return .{ .idx = null };
                a = of(rt, self_str.get().encodingIndex());
            }
            if (ecflags & transcode.INVALID_MASK == 0) explicitly_invalid_replace = false;
            ecflags |= transcode.INVALID_REPLACE | transcode.UNDEF_REPLACE;
            break :blk a;
        } else args.get().cast(RArray).slice()[0]);
        const has_arg2 = argc > 1 and !args.get().cast(RArray).slice()[1].isNil();
        const d = try encArg(rt, arg1.get());
        defer if (d.owned) |o| rt.mem.free(o);
        const s: EncArg = if (!has_arg2) .{ .idx = self_str.get().encodingIndex(), .name = name(self_str.get().encodingIndex()) } else try encArg(rt, args.get().cast(RArray).slice()[1]);
        defer if (s.owned) |o| rt.mem.free(o);
        var sname = s.name;
        var dname = d.name;
        const target: Index = d.idx orelse .ascii_8bit;
        const keep: ?Index = if (!has_arg2) null else target;

        const src = try rt.mem.dupe(u8, self_str.get().cast(RString).slice());
        defer rt.mem.free(src);
        var converted: ?[]u8 = null;
        defer if (converted) |c| rt.mem.free(c);
        var input: []const u8 = src;

        const decorators = transcode.NEWLINE_DECORATOR_MASK | transcode.XML_TEXT_DECORATOR |
            transcode.XML_ATTR_CONTENT_DECORATOR | transcode.XML_ATTR_QUOTE_DECORATOR;
        if (ecflags & decorators == 0) {
            if (s.idx != null and s.idx == d.idx) {
                if (ecflags & transcode.INVALID_MASK != 0 and explicitly_invalid_replace) {
                    var rep: ?[]const u8 = null;
                    if (opts.replace) |r| {
                        try checkReplacement(rt, r.get(), s.idx.?);
                        rep = r.get().cast(RString).slice();
                    }
                    const fixed = try scrub(rt, src, s.idx.?, rep);
                    return .{ .idx = target, .bytes = fixed };
                }
                return .{ .idx = keep };
            }
            if (s.idx != null and d.idx != null and get(s.idx.?).asciiCompatible() and get(d.idx.?).asciiCompatible() and
                self_str.get().coderange() == .seven_bit)
            {
                return .{ .idx = target };
            }
            if (std.ascii.eqlIgnoreCase(sname, dname)) return .{ .idx = keep };
        } else {
            if (s.idx != null and d.idx != null and !get(s.idx.?).asciiCompatible() and !get(d.idx.?).asciiCompatible()) {
                converted = transcode.allocateConvertedString(rt.mem, &rt.transcoders, sname, "UTF-8", src) catch |err| return err;
                if (converted) |c| {
                    input = c;
                    sname = "UTF-8";
                }
            }
            if (std.ascii.eqlIgnoreCase(sname, dname)) {
                sname = "";
                dname = "";
            }
        }

        const out = try transcodeLoop(rt, self_str, input, sname, dname, ecflags, opts);
        return .{ .idx = target, .bytes = out };
    }

    /// A `replace:` string must be valid and readable in `idx`.
    fn checkReplacement(rt: *Runtime, r: Value, idx: Index) Error!void {
        const cr = r.coderange();
        if (cr == .broken) {
            const shown = try rt.callRuby(r, "inspect", &.{});
            return rt.raisef(rt.eArgumentError, "replacement must be valid byte sequence '{s}'", .{shown.cast(RString).slice()});
        }
        const ok = if (cr == .seven_bit) get(idx).min_len == 1 else r.encodingIndex() == idx;
        if (!ok) return rt.raisef(rt.eCompatibilityError, "incompatible character encodings: {s} and {s}", .{
            inspectName(idx),
            inspectName(r.encodingIndex()),
        });
    }

    fn encodeImpl(rt: *Runtime, recv: Value, args: []const Value, in_place: bool) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const held = scope.holdRef(recv);

        if (in_place and held.get().isFrozen()) {
            return rt.raisef(rt.eFrozenError, "can't modify frozen String: {s}", .{held.get().cast(RString).slice()});
        }
        var pos_args = args;
        var opts: EcOpts = .{};
        if (pos_args.len > 0) {
            if (try isHashLike(rt, pos_args[pos_args.len - 1])) |h| {
                const held_opts = scope.holdRef(h);
                pos_args = pos_args[0 .. pos_args.len - 1];
                opts = try prepareOptions(rt, scope, held_opts, 0);
            }
        }
        if (pos_args.len > 2) {
            return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 0..2)", .{pos_args.len});
        }
        const held_args = scope.holdRef(try rt.newArray(pos_args.len));
        for (pos_args) |a| try held_args.get().cast(RArray).push(rt, a);

        const t = try strTranscode(rt, scope, held, held_args, opts.flags, opts);
        defer if (t.bytes) |b| rt.mem.free(b);

        if (in_place) {
            const idx = t.idx orelse return held.get();
            if (t.bytes) |b| {
                _ = try RString.builtinStrSetLen(rt, held.get(), Value.fromInt(0));
                try RString.appendRaw(rt, held.get(), b);
            }
            held.get().forceEncoding(idx);
            return held.get();
        }
        const idx = t.idx orelse return RString.initFrom(rt, held.get(), rt.realClassOf(held.get()));
        if (t.bytes) |b| return RString.initIn(rt, b, rt.realClassOf(held.get()), idx);
        const copy = try RString.initFrom(rt, held.get(), rt.realClassOf(held.get()));
        copy.forceEncoding(idx);
        return copy;
    }

    fn errorIvar(comptime key: []const u8) fn (*Runtime, Value) Error!Value {
        return struct {
            fn read(rt: *Runtime, recv: Value) Error!Value {
                return recv.ivarGet(rt, try rt.intern(key));
            }
        }.read;
    }

    fn strEncode(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return encodeImpl(rt, recv, args, false);
    }

    fn strEncodeBang(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return encodeImpl(rt, recv, args, true);
    }

    pub fn initialize(rt: *Runtime) !void {
        rt.cEncoding = try rt.defineClass("Encoding", rt.cObject);
        try rt.undefAllocFunc(rt.cEncoding);
        rt.eEncodingError = try rt.defineClass("EncodingError", rt.eStandardError);
        rt.eCompatibilityError = try rt.defineClassUnder(rt.cEncoding, "CompatibilityError", rt.eEncodingError);
        rt.eConverterNotFoundError = try rt.defineClassUnder(rt.cEncoding, "ConverterNotFoundError", rt.eEncodingError);
        rt.eInvalidByteSequenceError = try rt.defineClassUnder(rt.cEncoding, "InvalidByteSequenceError", rt.eEncodingError);
        rt.eUndefinedConversionError = try rt.defineClassUnder(rt.cEncoding, "UndefinedConversionError", rt.eEncodingError);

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
        try rt.defineFrozenMethod(rt.cString, "encode", strEncode);
        try rt.defineFrozenMethod(rt.cString, "encode!", strEncodeBang);

        try @import("econv.zig").initialize_class(rt);

        inline for (.{ "error_bytes", "readagain_bytes", "source_encoding_name", "destination_encoding_name", "source_encoding", "destination_encoding" }) |k| {
            try rt.defineFrozenMethod(rt.eInvalidByteSequenceError, k, errorIvar(k));
        }
        try rt.defineFrozenMethod(rt.eInvalidByteSequenceError, "incomplete_input?", errorIvar("incomplete_input"));
        inline for (.{ "error_char", "source_encoding_name", "destination_encoding_name", "source_encoding", "destination_encoding" }) |k| {
            try rt.defineFrozenMethod(rt.eUndefinedConversionError, k, errorIvar(k));
        }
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

test "encode converts through the generated tables and reports what stopped it" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\sjis = "aあ亜".encode("Windows-31J")
        \\back = sjis.encode("UTF-8")
        \\undefined = begin; "あ".encode("ISO-8859-1"); rescue => e; [e.class, e.message, e.error_char]; end
        \\bad = begin; "\x82\x20".force_encoding("Shift_JIS").encode("UTF-8"); rescue => e; [e.message, e.error_bytes, e.readagain_bytes]; end
        \\[sjis.bytes, back == "aあ亜", undefined, bad, "あ".encode("ISO-8859-1", undef: :replace)].inspect
    );
    try testing.expectEqualStrings(
        \\[[97, 130, 160, 136, 159], true, [Encoding::UndefinedConversionError, "U+3042 from UTF-8 to ISO-8859-1", "あ"], ["\"\\x82\" followed by \" \" on Shift_JIS", "\x82", " "], "?"]
    , out.cast(RString).slice());
}

test "encode handles the stateful encodings: ISO-2022-JP, CESU-8 and UTF8-MAC" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\jis = "aあb".encode("ISO-2022-JP")
        \\cesu = "\u{1F600}".encode("CESU-8")
        \\mac = "é".encode("UTF-8", "UTF8-MAC")
        \\[jis.bytes, jis.encode("UTF-8") == "aあb", cesu.bytesize, cesu.encode("UTF-8", "CESU-8") == "\u{1F600}", mac == "é"].inspect
    );
    try testing.expectEqualStrings("[[97, 27, 36, 66, 36, 34, 27, 40, 66, 98], true, 6, true, true]", out.cast(RString).slice());
}
