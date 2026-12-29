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
pub const Enc = @import("encoding/enc.zig").Enc;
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

/// The tag for bytes in the encoding called `n`: UTF-8 if that is what they
/// are, binary for everything else.
pub fn encOfName(n: []const u8) Enc {
    return if (fromName(n) == .utf_8) .utf_8 else .ascii_8bit;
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

pub fn compatible(a: Value, b: Value) ?Enc {
    const ia = a.encodingIndex();
    const ib = b.encodingIndex();
    if (ia == ib) return ia;

    if (b.cast(RString).byteLen() == 0) return ia;
    if (a.cast(RString).byteLen() == 0) return if (b.asciiOnly()) ia else ib;

    // Whichever side is pure ASCII yields to the other.
    if (b.coderange() == .seven_bit) return ia;
    if (a.coderange() == .seven_bit) return ib;
    return null;
}

pub fn raiseIncompatible(rt: *Runtime, a: Value, b: Value) Error {
    return rt.raisef(
        rt.eCompatibilityError,
        "incompatible character encodings: {s} and {s}",
        .{ a.encodingIndex().inspectName(), b.encodingIndex().inspectName() },
    );
}

/// `compatible`, raising `Encoding::CompatibilityError` instead of returning null.
pub fn check(rt: *Runtime, a: Value, b: Value) Error!Enc {
    return compatible(a, b) orelse raiseIncompatible(rt, a, b);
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
        if (special(rt, n)) |enc| return enc;
        return of(rt, fromName(n) orelse
            return rt.raisef(rt.eArgumentError, "unknown encoding name - {s}", .{n}));
    }

    /// The encoding a special name stands for; nil for "internal" when no default is set.
    fn special(rt: *Runtime, n: []const u8) ?Value {
        if (std.ascii.eqlIgnoreCase(n, "locale")) {
            return of(rt, fromName(rt.locale_charmap_str.cast(RString).slice()) orelse .utf_8);
        }
        if (std.ascii.eqlIgnoreCase(n, "external") or std.ascii.eqlIgnoreCase(n, "filesystem")) {
            return rt.shared.defaultExternal();
        }
        if (std.ascii.eqlIgnoreCase(n, "internal")) return rt.shared.defaultInternal();
        return null;
    }

    pub fn coerceToStr(rt: *Runtime, arg: Value) Error!Value {
        if (arg.isString()) return arg;
        const scope = rt.newScope();
        defer scope.release();
        const held = scope.holdRef(arg);
        const id_to_str = try rt.intern("to_str");
        if (try @import("object.zig").RObject.checkRespondTo(rt, held.get(), rt.id2sym(id_to_str))) {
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
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{@import("object.zig").TypeSet.conversionName(rt, held.get())});
    }

    pub fn coerce(rt: *Runtime, arg: Value) Error!Index {
        if (indexOf(arg)) |idx| return idx;
        const s = try coerceToStr(rt, arg);
        const n = s.cast(RString).slice();
        if (special(rt, n)) |enc| return indexOf(enc) orelse .ascii_8bit;
        return fromName(n) orelse
            rt.raisef(rt.eArgumentError, "unknown encoding name - {s}", .{n});
    }

    /// A String can only be UTF-8 or binary, so any other name is refused.
    pub fn coerceEnc(rt: *Runtime, arg: Value) Error!Enc {
        const idx = try coerce(rt, arg);
        return Enc.of(idx) orelse rt.raisef(
            rt.eArgumentError,
            "a String is UTF-8 or ASCII-8BIT; convert {s} bytes with encode(\"UTF-8\", \"{s}\")",
            .{ name(idx), name(idx) },
        );
    }

    fn localeCharmap(rt: *Runtime, _: Value) Error!Value {
        return RString.initFrom(rt, rt.locale_charmap_str, rt.cString);
    }

    fn defaultExternal(rt: *Runtime, _: Value) Error!Value {
        return rt.shared.defaultExternal();
    }

    fn setDefaultExternal(rt: *Runtime, _: Value, arg: Value) Error!Value {
        if (arg.isNil()) {
            return rt.raisef(rt.eArgumentError, "default external cannot be nil", .{});
        }
        const enc = try find(rt, Value.qnil, arg);
        rt.shared.setDefaultExternal(enc);
        return arg;
    }

    fn defaultInternal(rt: *Runtime, _: Value) Error!Value {
        return rt.shared.defaultInternal();
    }

    fn setDefaultInternal(rt: *Runtime, _: Value, arg: Value) Error!Value {
        if (arg.isNil()) {
            rt.shared.setDefaultInternal(Value.qnil);
            return Value.qnil;
        }
        const enc = try find(rt, Value.qnil, arg);
        rt.shared.setDefaultInternal(enc);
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
                .idx = v.encodingIndex().index(),
                .empty = v.cast(RString).byteLen() == 0,
                .seven_bit = v.coderange() == .seven_bit,
                .is_str = true,
            };
        }
        if (v.isSymbol()) {
            const bytes = rt.symName(v);
            return .{
                .idx = rt.symEncoding(v).index(),
                .empty = bytes.len == 0,
                .seven_bit = coderange.searchNonAscii(bytes) == null,
            };
        }
        if (v.isHeapObject() and v.header().bits.layout == .regexp) {
            const re = v.cast(RRegexp);
            // An uninitialized Regexp has no source.
            const src: ?Value = if (re.ptr == null) null else re.src;
            return .{
                .idx = re.encIndex().index(),
                .empty = if (src) |s| s.cast(RString).byteLen() == 0 else true,
                .seven_bit = if (src) |s| s.coderange() == .seven_bit else false,
                .is_regexp = true,
            };
        }
        if (indexOf(v)) |idx| {
            return .{
                .idx = idx,
                .empty = false,
                .seven_bit = false,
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
        const out = scope.holdRef(try rt.newArray(table.names.len + 4));
        for (table.names) |n| {
            const s = try rt.newString(n.name);
            try out.get().cast(RArray).push(rt, s);
        }
        for (specials(rt)) |sp| {
            const s = try rt.newString(sp[0]);
            try out.get().cast(RArray).push(rt, s);
        }
        return out.get();
    }

    /// The special names and the encodings they currently stand for; "internal" is null when unset.
    fn specials(rt: *Runtime) [4]struct { []const u8, ?Index } {
        const ext_idx = indexOf(rt.shared.defaultExternal()).?;
        return .{
            .{ "locale", fromName(rt.locale_charmap_str.cast(RString).slice()) orelse .utf_8 },
            .{ "external", ext_idx },
            .{ "filesystem", ext_idx },
            .{ "internal", indexOf(rt.shared.defaultInternal()) },
        };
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
        for (specials(rt)) |sp| {
            const idx = sp[1] orelse continue;
            const k = scope.holdRef(try rt.newString(sp[0]));
            const v = try rt.newString(name(idx));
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
        for (specials(rt)) |sp| {
            if (sp[1] != idx) continue;
            const s = try rt.newString(sp[0]);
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
        return of(rt, recv.encodingIndex().index());
    }

    /// `String#force_encoding`
    fn strForceEncoding(rt: *Runtime, recv: Value, arg: Value) Error!Value {
        if (recv.isFrozen()) {
            return rt.raiseFrozen(recv);
        }
        try RString.checkModify(rt, recv);
        const scope = rt.newScope();
        defer scope.release();
        const held = scope.holdRef(recv);
        const enc = try coerceEnc(rt, arg);
        held.get().forceEncoding(enc);
        return held.get();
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
        return v.isSymbol() and std.mem.eql(u8, rt.symName(v), n);
    }

    fn opt(rt: *Runtime, h: Handle, key: []const u8) Error!Value {
        const k = rt.id2sym(try rt.intern(key));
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
                return rt.raisef(rt.eArgumentError, "unexpected value for xml option: {s}", .{rt.symName(v)});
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
                return rt.raisef(rt.eArgumentError, "unexpected value for newline option: {s}", .{rt.symName(v)});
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
                    s.get().encodingIndex().name(),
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
        const idx: ?Index = if (special(rt, n)) |enc| indexOf(enc) else fromName(n);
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
        try obj.get().writeIvarInternal(rt, id, held.get());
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
                const bytes = scope.holdRef(try RString.initIn(rt, le.error_bytes, rt.cString, encOfName(le.source_encoding)));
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
        const ec = try transcode.Econv.open(rt.mem, &rt.shared.transcoders, sname, dname, ecflags) orelse
            return raiseConverterNotFound(rt, sname, dname, ecflags);
        defer ec.close();
        if (opts.replace) |r| {
            if (!try ec.setReplacement(r.get().cast(RString).slice(), r.get().encodingIndex().name()))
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
                const c = scope.holdRef(try RString.initIn(rt, le.error_bytes, rt.cString, encOfName(le.source_encoding)));
                var rep = scope.holdRef(try fallbackCall(rt, opts.fallback.?, c));
                if (!rep.get().isNil() and rep.get() != Value.absent) rep = scope.holdRef(try coerceToStr(rt, rep.get()));
                if (source) |src_h| {
                    if (!std.mem.eql(u8, src_h.get().cast(RString).slice(), src))
                        return rt.raiseWith(rt.eRuntimeError, "string modified");
                }
                if (!rep.get().isNil() and rep.get() != Value.absent) {
                    if (!try ec.insertOutput(rep.get().cast(RString).slice(), rep.get().encodingIndex().name()))
                        return rt.raiseWith(rt.eArgumentError, "too big fallback string");
                    continue;
                }
            }
            switch (ret) {
                .invalid_byte_sequence, .incomplete_input, .undefined_conversion => {
                    return rt.raiseException(try econvException(rt, ec));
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

    /// The bytes of a UTF-8 string with invalid sequences replaced, or null
    /// when there are none.
    fn scrub(rt: *Runtime, bytes: []const u8, repl: ?[]const u8) Error!?[]u8 {
        const enc = onig.encodingFor(.utf_8);
        const rep: []const u8 = repl orelse "\xEF\xBF\xBD";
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
                    var clen: usize = @min(4, bytes.len - p);
                    if (clen <= 2) {
                        clen = 1;
                    } else {
                        clen -= 1;
                        while (clen > 1) : (clen -= 1) {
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

    /// The result of a conversion: the tag for the result, or null when the
    /// string comes back as it was, and the new bytes when there are any.
    pub const Transcoded = struct { enc: ?Enc, bytes: ?[]u8 = null };

    /// Converts between UTF-8 and one named encoding. The result is tagged
    /// UTF-8 when that is the destination and binary otherwise; a source
    /// encoding names what the receiver's bytes are, whatever its tag.
    pub fn strTranscode(rt: *Runtime, scope: handle.Scope, self_str: Handle, args: Handle, ecflags0: u32, opts: EcOpts) Error!Transcoded {
        const argc = args.get().cast(RArray).slice().len;
        var ecflags = ecflags0;
        var explicitly_invalid_replace = true;
        const self_idx = self_str.get().encodingIndex().index();
        const arg1 = scope.holdRef(if (argc == 0) blk: {
            var a = rt.shared.defaultInternal();
            if (a.isNil()) {
                if (ecflags == 0) return .{ .enc = null };
                a = of(rt, self_idx);
            }
            if (ecflags & transcode.INVALID_MASK == 0) explicitly_invalid_replace = false;
            ecflags |= transcode.INVALID_REPLACE | transcode.UNDEF_REPLACE;
            break :blk a;
        } else args.get().cast(RArray).slice()[0]);
        const has_arg2 = argc > 1 and !args.get().cast(RArray).slice()[1].isNil();
        const d = try encArg(rt, arg1.get());
        defer if (d.owned) |o| rt.mem.free(o);
        const s: EncArg = if (!has_arg2) .{ .idx = self_idx, .name = name(self_idx) } else try encArg(rt, args.get().cast(RArray).slice()[1]);
        defer if (s.owned) |o| rt.mem.free(o);
        var sname = s.name;
        var dname = d.name;
        const target: Enc = if (d.idx == .utf_8) .utf_8 else .ascii_8bit;
        const keep: ?Enc = if (!has_arg2) null else target;

        const src = try rt.mem.dupe(u8, self_str.get().cast(RString).slice());
        defer rt.mem.free(src);

        const decorators = transcode.NEWLINE_DECORATOR_MASK | transcode.XML_TEXT_DECORATOR |
            transcode.XML_ATTR_CONTENT_DECORATOR | transcode.XML_ATTR_QUOTE_DECORATOR;
        const same = (s.idx != null and s.idx == d.idx) or std.ascii.eqlIgnoreCase(sname, dname);
        if (ecflags & decorators == 0) {
            if (same) {
                if (s.idx == .utf_8 and ecflags & transcode.INVALID_MASK != 0 and explicitly_invalid_replace) {
                    var rep: ?[]const u8 = null;
                    if (opts.replace) |r| {
                        try checkReplacement(rt, r.get());
                        rep = r.get().cast(RString).slice();
                    }
                    const fixed = try scrub(rt, src, rep);
                    return .{ .enc = target, .bytes = fixed };
                }
                return .{ .enc = keep };
            }
            if (s.idx != null and d.idx != null and get(s.idx.?).asciiCompatible() and get(d.idx.?).asciiCompatible() and
                coderange.searchNonAscii(src) == null)
            {
                return .{ .enc = target };
            }
            if (std.ascii.eqlIgnoreCase(sname, dname)) return .{ .enc = keep };
        } else if (same) {
            sname = "";
            dname = "";
        }
        if (!same and s.idx != null and d.idx != null and s.idx != .utf_8 and d.idx != .utf_8)
            return raiseConverterNotFound(rt, sname, dname, ecflags);

        const out = try transcodeLoop(rt, self_str, src, sname, dname, ecflags, opts);
        return .{ .enc = target, .bytes = out };
    }

    /// A `replace:` string for a UTF-8 scrub must be valid UTF-8.
    fn checkReplacement(rt: *Runtime, r: Value) Error!void {
        const cr = r.coderange();
        if (cr == .broken) {
            const shown = try rt.callRuby(r, "inspect", &.{});
            return rt.raisef(rt.eArgumentError, "replacement must be valid byte sequence '{s}'", .{shown.cast(RString).slice()});
        }
        if (cr != .seven_bit and r.encodingIndex() != .utf_8) return rt.raisef(rt.eCompatibilityError, "incompatible character encodings: {s} and {s}", .{
            Enc.utf_8.inspectName(),
            r.encodingIndex().inspectName(),
        });
    }

    fn encodeImpl(rt: *Runtime, recv: Value, args: []const Value, in_place: bool) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const held = scope.holdRef(recv);

        if (in_place and held.get().isFrozen()) {
            return rt.raiseFrozen(held.get());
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
            const idx = t.enc orelse return held.get();
            if (t.bytes) |b| {
                _ = try RString.builtinStrSetLen(rt, held.get(), Value.fromInt(0));
                try RString.appendRaw(rt, held.get(), b);
            }
            held.get().forceEncoding(idx);
            return held.get();
        }
        const idx = t.enc orelse return RString.initFrom(rt, held.get(), rt.realClassOf(held.get()));
        if (t.bytes) |b| return RString.initIn(rt, b, rt.realClassOf(held.get()), idx);
        const copy = try RString.initFrom(rt, held.get(), rt.realClassOf(held.get()));
        copy.forceEncoding(idx);
        return copy;
    }

    fn errorIvar(comptime key: []const u8) fn (*Runtime, Value) Error!Value {
        return struct {
            fn read(rt: *Runtime, recv: Value) Error!Value {
                return recv.readIvarInternal(rt, try rt.intern(key));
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
            // Immutable, and named by constants every Ractor reads.
            @import("object.zig").markShareable(encoding.get());
            try objs.get().cast(RArray).push(rt, encoding.get());
        }
        rt.encodings = objs.get();

        for (table.consts) |c| {
            _ = try rt.constSet(rt.cEncoding, try rt.intern(c.name), of(rt, c.index));
        }
        {
            const uv = scope.holdRef(try rt.newFrozenString(@import("build_options").unicode_version));
            @import("object.zig").markShareable(uv.get());
            const id_uv = try rt.intern("UNICODE_VERSION");
            try rt.constSet(rt.cEncoding, id_uv, uv.get());
        }

        _ = setlocale(LC_CTYPE, "");
        const codeset_z = nl_langinfo(CODESET);
        const codeset = if (codeset_z) |p| std.mem.span(p) else "US-ASCII";
        const charmap = if (codeset.len == 0) "US-ASCII" else codeset;
        rt.locale_charmap_str = try rt.newString(charmap);
        const locale_idx = fromName(charmap) orelse .utf_8;
        rt.shared.setDefaultExternal(of(rt, locale_idx));
        rt.shared.setDefaultInternal(Value.qnil);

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

/// A string on a bare heap, tagged `enc`.
fn str(vm: *Process, bytes: []const u8, enc: Enc) !Value {
    const v = try vm.newString(bytes);
    v.setEncodingIndex(enc);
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

    // Except when the string is ASCII-only, which retagging cannot change.
    const a = try str(vm, "abc", .utf_8);
    try testing.expectEqual(CodeRange.seven_bit, a.coderange());
    a.forceEncoding(.ascii_8bit);
    try testing.expectEqual(CodeRange.seven_bit, a.cachedCoderange());
}

test "compatible: whichever side is pure ASCII yields to the other" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const scope = vm.newScope();
    defer scope.release();

    const ascii = scope.holdRef(try str(vm, "abc", .utf_8));
    const utf8 = scope.holdRef(try str(vm, "caf\xc3\xa9", .utf_8));
    const bin = scope.holdRef(try str(vm, "\xff\xfe", .ascii_8bit));
    const empty = scope.holdRef(try str(vm, "", .ascii_8bit));

    try testing.expectEqual(Enc.utf_8, compatible(ascii.get(), utf8.get()).?);
    try testing.expectEqual(Enc.ascii_8bit, compatible(ascii.get(), bin.get()).?);
    try testing.expectEqual(Enc.ascii_8bit, compatible(bin.get(), ascii.get()).?);
    // An empty right operand never forces anything...
    try testing.expectEqual(Enc.utf_8, compatible(utf8.get(), empty.get()).?);
    // ...but an empty left one still wins when the right side is ASCII-only.
    try testing.expectEqual(Enc.ascii_8bit, compatible(empty.get(), ascii.get()).?);
    try testing.expectEqual(null, compatible(utf8.get(), bin.get()));
}

test "comparable is weaker than compatible" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const scope = vm.newScope();
    defer scope.release();

    const bin = scope.holdRef(try str(vm, "\xc3\xa9", .ascii_8bit));
    const utf8 = scope.holdRef(try str(vm, "\xc3\xa9", .utf_8));
    const ascii = scope.holdRef(try str(vm, "a", .utf_8));
    const binascii = scope.holdRef(try str(vm, "a", .ascii_8bit));

    // Same bytes, two encodings, neither 7-bit: not the same string.
    try testing.expect(!bin.get().comparableTo(utf8.get()));
    try testing.expect(ascii.get().comparableTo(binascii.get()));
}

test "the two String encodings sit at indices 0 and 1, and US-ASCII is a name for UTF-8" {
    try testing.expectEqual(0, @backingInt(Index.ascii_8bit));
    try testing.expectEqual(1, @backingInt(Index.utf_8));

    try testing.expectEqualStrings("UTF-8", name(.utf_8));
    try testing.expectEqual(Index.utf_8, fromName("UTF-8").?);
    try testing.expectEqual(Index.utf_8, fromName("US-ASCII").?);
    try testing.expectEqual(Index.utf_8, fromName("ASCII").?);
    try testing.expectEqual(Index.euc_jp, fromName("EUC-JP").?);
    try testing.expectEqual(null, fromName("No-Such-Encoding"));

    try testing.expectEqual(Enc.utf_8, Enc.of(.utf_8).?);
    try testing.expectEqual(null, Enc.of(.euc_jp));
    try testing.expectEqual(Enc.ascii_8bit, encOfName("Shift_JIS"));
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
    try testing.expectEqual(102, count);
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

test "encode converts named bytes to UTF-8 and UTF-8 to binary bytes in a named encoding" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\sjis = "aあ亜".encode("Windows-31J")
        \\back = sjis.encode("UTF-8", "Windows-31J")
        \\undefined = begin; "あ".encode("ISO-8859-1"); rescue => e; [e.class, e.message, e.error_char]; end
        \\bad = begin; "\x82\x20".b.encode("UTF-8", "Shift_JIS"); rescue => e; [e.message, e.error_bytes, e.readagain_bytes]; end
        \\[sjis.bytes, sjis.encoding, back, back.encoding, undefined, bad, "あ".encode("ISO-8859-1", undef: :replace)].inspect
    );
    try testing.expectEqualStrings(
        \\[[97, 130, 160, 136, 159], #<Encoding:BINARY (ASCII-8BIT)>, "aあ亜", #<Encoding:UTF-8>, [Encoding::UndefinedConversionError, "U+3042 from UTF-8 to ISO-8859-1", "あ"], ["\"\\x82\" followed by \" \" on Shift_JIS", "\x82", " "], "?"]
    , out.cast(RString).slice());
}

test "encode raises when neither end is UTF-8 or the source encoding of binary bytes is not named" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\sjis = "あ".encode("Shift_JIS")
        \\pair = begin; sjis.encode("EUC-JP", "Shift_JIS"); rescue => e; [e.class, e.message]; end
        \\unnamed = begin; sjis.encode("UTF-8"); rescue => e; e.class; end
        \\s = sjis.dup
        \\s.encode!("UTF-8", "Shift_JIS")
        \\[pair, unnamed, s, "abc".b.encode("UTF-8").encoding].inspect
    );
    try testing.expectEqualStrings(
        \\[[Encoding::ConverterNotFoundError, "code converter not found (Shift_JIS to EUC-JP)"], Encoding::UndefinedConversionError, "あ", #<Encoding:UTF-8>]
    , out.cast(RString).slice());
}

test "force_encoding accepts only UTF-8 and binary, and US-ASCII means UTF-8" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\named = begin; (+"a").force_encoding("Shift_JIS"); rescue => e; [e.class, e.message]; end
        \\[named, (+"a").force_encoding("US-ASCII").encoding, (+"a").force_encoding(Encoding::BINARY).encoding, Encoding::US_ASCII.equal?(Encoding::UTF_8), Encoding::Shift_JIS.name].inspect
    );
    try testing.expectEqualStrings(
        \\[[ArgumentError, "a String is UTF-8 or ASCII-8BIT; convert Shift_JIS bytes with encode(\"UTF-8\", \"Shift_JIS\")"], #<Encoding:UTF-8>, #<Encoding:BINARY (ASCII-8BIT)>, true, "Shift_JIS"]
    , out.cast(RString).slice());
}

test "force_encoding resolves the special names, and an unset internal means binary" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\Encoding.default_internal = nil
        \\unset = (+"a").force_encoding("internal").encoding
        \\Encoding.default_internal = "UTF-8"
        \\[unset, (+"a").force_encoding("internal").encoding, (+"a").force_encoding("external").encoding].inspect
    );
    try testing.expectEqualStrings(
        \\[#<Encoding:BINARY (ASCII-8BIT)>, #<Encoding:UTF-8>, #<Encoding:UTF-8>]
    , out.cast(RString).slice());
}

test "encode handles the stateful encodings: ISO-2022-JP, CESU-8 and UTF8-MAC" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\jis = "aあb".encode("ISO-2022-JP")
        \\cesu = "\u{1F600}".encode("CESU-8")
        \\mac = "é".encode("UTF-8", "UTF8-MAC")
        \\[jis.bytes, jis.encode("UTF-8", "ISO-2022-JP") == "aあb", cesu.bytesize, cesu.encode("UTF-8", "CESU-8") == "\u{1F600}", mac == "é"].inspect
    );
    try testing.expectEqualStrings("[[97, 27, 36, 66, 36, 34, 27, 40, 66, 98], true, 6, true, true]", out.cast(RString).slice());
}
