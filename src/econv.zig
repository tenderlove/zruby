//! `Encoding::Converter`: a Ruby object wrapping a `transcode.Econv`. The
//! methods built from these live in `builtin/converter.rb`.

const std = @import("std");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RString = @import("string.zig").RString;
const RArray = @import("array.zig").RArray;
const RData = @import("data.zig").RData;
const DataType = @import("data.zig").DataType;
const encoding = @import("encoding.zig");
const REncoding = encoding.REncoding;
const Index = encoding.Index;
const transcode = @import("transcode.zig");
const Econv = transcode.Econv;
const Handle = REncoding.Handle;

const Converter = struct {
    mem: std.mem.Allocator,
    ec: *Econv,
    senc: ?Index,
    denc: ?Index,
};

fn free(p: *anyopaque) callconv(.c) void {
    const c: *Converter = @ptrCast(@alignCast(p));
    c.ec.close();
    c.mem.destroy(c);
}

pub const data_type: DataType = .{ .name = "econv", .free = free };

fn allocate(rt: *Runtime, class: Value) Error!Value {
    return RData.init(rt, class, &data_type, null);
}

fn get(rt: *Runtime, self: Value) Error!*Converter {
    if (!self.isData() or self.cast(RData).dtype != &data_type)
        return rt.raisef(rt.eTypeError, "wrong argument type {s} (expected Encoding::Converter)", .{rt.nameOfClassOf(self)});
    const p = self.cast(RData).data orelse return rt.raiseWith(rt.eTypeError, "uninitialized encoding converter");
    return @ptrCast(@alignCast(p));
}

fn encOrNil(rt: *Runtime, name: []const u8) Value {
    const idx = encoding.fromName(name) orelse return Value.qnil;
    return REncoding.of(rt, idx);
}

/// Source and destination as given to `new` or `search_convpath`: names, the
/// encodings behind them, and the flags the rest of the arguments ask for.
const Args = struct {
    s: REncoding.EncArg,
    d: REncoding.EncArg,
    flags: u32,
    opts: REncoding.EcOpts,

    fn deinit(self: *const Args, rt: *Runtime) void {
        if (self.s.owned) |o| rt.mem.free(o);
        if (self.d.owned) |o| rt.mem.free(o);
    }
};

fn econvArgs(rt: *Runtime, scope: anytype, args: []const Value) Error!Args {
    var positional = args;
    var opt: ?Handle = null;
    if (positional.len == 3 or positional.len == 4) {
        if (try REncoding.isHashLike(rt, positional[positional.len - 1])) |h| {
            opt = scope.holdRef(h);
            positional = positional[0 .. positional.len - 1];
        }
    }
    if (positional.len < 2 or positional.len > 3 or (positional.len == 3 and opt != null)) {
        return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 2..3)", .{args.len});
    }
    const held_s = scope.holdRef(positional[0]);
    const held_d = scope.holdRef(positional[1]);
    var flags: u32 = 0;
    var opts: REncoding.EcOpts = .{};
    if (positional.len == 3 and !positional[2].isNil()) {
        const v = try rt.callRuby(positional[2], "to_int", &.{});
        if (!v.isFixnum()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(v)});
        flags = @truncate(@as(u64, @bitCast(v.toInt())));
    } else if (opt) |h| {
        opts = try REncoding.prepareOptions(rt, scope, h, 0);
        flags = opts.flags;
    }
    const s = try REncoding.encArg(rt, held_s.get());
    errdefer if (s.owned) |o| rt.mem.free(o);
    const d = try REncoding.encArg(rt, held_d.get());
    return .{ .s = s, .d = d, .flags = flags, .opts = opts };
}

fn initByConvpath(rt: *Runtime, ec: *Econv, path: Handle, names: *[2][]const u8, encs: *[2]?Index) Error!void {
    var first = true;
    var i: usize = 0;
    while (i < path.get().cast(RArray).slice().len) : (i += 1) {
        const scope = rt.newScope();
        defer scope.release();
        const elt = scope.holdRef(path.get().cast(RArray).slice()[i]);
        var sname: []const u8 = "";
        var dname: []const u8 = undefined;
        var s_arg: ?REncoding.EncArg = null;
        var d_arg: ?REncoding.EncArg = null;
        defer if (s_arg) |a| if (a.owned) |o| rt.mem.free(o);
        defer if (d_arg) |a| if (a.owned) |o| rt.mem.free(o);
        if (try toAry(rt, elt.get())) |pair_v| {
            const pair = scope.holdRef(pair_v);
            if (pair.get().cast(RArray).slice().len != 2) return rt.raiseWith(rt.eArgumentError, "not a 2-element array in convpath");
            s_arg = try REncoding.encArg(rt, pair.get().cast(RArray).slice()[0]);
            d_arg = try REncoding.encArg(rt, pair.get().cast(RArray).slice()[1]);
            sname = s_arg.?.name;
            dname = d_arg.?.name;
        } else {
            const str = try REncoding.coerceToStr(rt, elt.get());
            d_arg = .{ .idx = null, .name = try rt.mem.dupe(u8, str.cast(RString).slice()) };
            d_arg.?.owned = @constCast(d_arg.?.name);
            dname = d_arg.?.name;
        }
        if (sname.len == 0) {
            if (!try ec.addConverter("", dname, ec.elems.items.len))
                return rt.raisef(rt.eArgumentError, "decoration failed: {s}", .{dname});
            continue;
        }
        const j = ec.elems.items.len;
        const found = try transcode.searchPath(rt.mem, sname, dname);
        const steps = found orelse return rt.raisef(rt.eArgumentError, "adding conversion failed: {s} to {s}", .{ sname, dname });
        defer rt.mem.free(steps);
        for (steps) |tr| {
            if (!try ec.addConverter(tr.src, tr.dst, ec.elems.items.len))
                return rt.raisef(rt.eArgumentError, "adding conversion failed: {s} to {s}", .{ sname, dname });
        }
        if (first) {
            first = false;
            encs[0] = s_arg.?.idx;
            names[0] = ec.elems.items[j].tc.tr.src;
        }
        encs[1] = d_arg.?.idx;
        names[1] = ec.elems.items[ec.elems.items.len - 1].tc.tr.dst;
    }
    if (first) {
        encs.* = .{ null, null };
        names.* = .{ "", "" };
    }
    ec.source_encoding_name = names[0];
    ec.destination_encoding_name = names[1];
}

fn toAry(rt: *Runtime, v: Value) Error!?Value {
    if (v.isArray()) return v;
    const id = try rt.intern("to_ary");
    if (rt.findMethod(v, id) == null) return null;
    const a = try rt.dispatch(id, v, &.{});
    return if (a.isArray()) a else null;
}

fn initialize(rt: *Runtime, self: Value, args: []const Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const held = scope.holdRef(self);
    if (self.isData() and self.cast(RData).data != null) return rt.raiseWith(rt.eTypeError, "already initialized");

    var names: [2][]const u8 = undefined;
    var encs: [2]?Index = undefined;
    var flags: u32 = 0;
    const ec: *Econv = blk: {
        if (args.len == 1) {
            if (try toAry(rt, args[0])) |path| {
                const ec = try Econv.create(rt.mem, &rt.shared.transcoders);
                errdefer ec.close();
                try initByConvpath(rt, ec, scope.holdRef(path), &names, &encs);
                break :blk ec;
            }
        }
        const a = try econvArgs(rt, scope, args);
        defer a.deinit(rt);
        flags = a.flags;
        encs = .{ a.s.idx, a.d.idx };
        const ec = try Econv.open(rt.mem, &rt.shared.transcoders, a.s.name, a.d.name, flags) orelse
            return REncoding.raiseConverterNotFound(rt, a.s.name, a.d.name, flags);
        errdefer ec.close();
        if (a.opts.replace) |r| {
            if (!try ec.setReplacement(r.get().cast(RString).slice(), r.get().encodingIndex().name()))
                return REncoding.raiseConverterNotFound(rt, a.s.name, a.d.name, flags);
        }
        break :blk ec;
    };
    errdefer ec.close();
    const c = try rt.mem.create(Converter);
    c.* = .{ .mem = rt.mem, .ec = ec, .senc = encs[0], .denc = encs[1] };
    held.get().cast(RData).data = c;
    return held.get();
}

fn inspect(rt: *Runtime, self: Value) Error!Value {
    const cname = rt.nameOfClassOf(self);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(rt.mem);
    const p = if (self.isData()) self.cast(RData).data else null;
    if (p == null) {
        try out.print(rt.mem, "#<{s}: uninitialized>", .{cname});
    } else {
        const c: *Converter = @ptrCast(@alignCast(p.?));
        try out.print(rt.mem, "#<{s}: ", .{cname});
        try transcode.description(&out, rt.mem, c.ec.source_encoding_name, c.ec.destination_encoding_name, c.ec.flags);
        try out.append(rt.mem, '>');
    }
    return rt.newString(out.items);
}

/// `[src, dst]` encodings for a transcoder, or its name for a decorator.
fn step(rt: *Runtime, tr: *const transcode.Transcoder) Error!Value {
    if (tr.isDecorator()) return rt.newString(tr.dst);
    const pair = try rt.newArray(2);
    const a = pair.cast(RArray);
    a.pushPresized(rt.heap, encOrNil(rt, tr.src));
    a.pushPresized(rt.heap, encOrNil(rt, tr.dst));
    return pair;
}

fn convpath(rt: *Runtime, self: Value) Error!Value {
    const c = try get(rt, self);
    const scope = rt.newScope();
    defer scope.release();
    const out = scope.holdRef(try rt.newArray(c.ec.elems.items.len));
    for (c.ec.elems.items) |e| {
        const v = try step(rt, e.tc.tr);
        try out.get().cast(RArray).push(rt, v);
    }
    return out.get();
}

fn sourceEncoding(rt: *Runtime, self: Value) Error!Value {
    const c = try get(rt, self);
    return if (c.senc) |i| REncoding.of(rt, i) else Value.qnil;
}

fn destinationEncoding(rt: *Runtime, self: Value) Error!Value {
    const c = try get(rt, self);
    return if (c.denc) |i| REncoding.of(rt, i) else Value.qnil;
}

fn resultSymbol(rt: *Runtime, res: transcode.Result) Error!Value {
    return Value.fromSymbolId(try rt.intern(@tagName(res)));
}

fn primitiveErrinfo(rt: *Runtime, self: Value) Error!Value {
    const c = try get(rt, self);
    const le = c.ec.last_error;
    const scope = rt.newScope();
    defer scope.release();
    const out = scope.holdRef(try rt.newArray(5));
    var items: [5]Value = .{ Value.qnil, Value.qnil, Value.qnil, Value.qnil, Value.qnil };
    var held: [5]Handle = undefined;
    for (&held) |*h| h.* = scope.holdRef(Value.qnil);
    held[0] = scope.holdRef(try resultSymbol(rt, le.result));
    if (le.source_encoding.len != 0) held[1] = scope.holdRef(try rt.newString(le.source_encoding));
    if (le.destination_encoding.len != 0) held[2] = scope.holdRef(try rt.newString(le.destination_encoding));
    if (le.error_tc != null) {
        held[3] = scope.holdRef(try RString.initIn(rt, le.error_bytes, rt.cString, .ascii_8bit));
        held[4] = scope.holdRef(try RString.initIn(rt, le.readagainBytes(), rt.cString, .ascii_8bit));
    }
    for (&items, held) |*v, h| v.* = h.get();
    for (items) |v| out.get().cast(RArray).pushPresized(rt.heap, v);
    return out.get();
}

fn insertOutput(rt: *Runtime, self: Value, string: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const held_self = scope.holdRef(self);
    var str = scope.holdRef(try REncoding.coerceToStr(rt, string));
    const c = try get(rt, held_self.get());
    const insert_enc = c.ec.encodingToInsertOutput();
    if (encoding.fromName(insert_enc)) |idx| {
        if (str.get().encodingIndex().index() != idx) {
            const args = scope.holdRef(try rt.newArray(1));
            try args.get().cast(RArray).push(rt, REncoding.of(rt, idx));
            const t = try REncoding.strTranscode(rt, scope, str, args, 0, .{});
            defer if (t.bytes) |b| rt.mem.free(b);
            if (t.bytes) |b| str = scope.holdRef(try RString.initIn(rt, b, rt.cString, t.enc orelse .ascii_8bit));
        }
    }
    const c2 = try get(rt, held_self.get());
    if (!try c2.ec.insertOutput(str.get().cast(RString).slice(), insert_enc))
        return rt.raiseWith(rt.eArgumentError, "too big string");
    return Value.qnil;
}

fn lastError(rt: *Runtime, self: Value) Error!Value {
    const c = try get(rt, self);
    return REncoding.econvException(rt, c.ec);
}

fn replacement(rt: *Runtime, self: Value) Error!Value {
    const c = try get(rt, self);
    const bytes = c.ec.replacementString();
    return RString.initIn(rt, bytes, rt.cString, encoding.encOfName(c.ec.replacement_enc));
}

fn setReplacement(rt: *Runtime, self: Value, arg: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const held_self = scope.holdRef(self);
    const held_arg = scope.holdRef(arg);
    const str = try REncoding.coerceToStr(rt, arg);
    const c = try get(rt, held_self.get());
    if (!try c.ec.setReplacement(str.cast(RString).slice(), str.encodingIndex().name()))
        return rt.raiseWith(rt.eUndefinedConversionError, "replacement character setup failed");
    return held_arg.get();
}

fn equal(rt: *Runtime, self: Value, other: Value) Error!Value {
    const a = (try get(rt, self)).ec;
    if (!other.isData() or other.cast(RData).dtype != &data_type) return Value.qnil;
    const p = other.cast(RData).data orelse return Value.qfalse;
    const b = @as(*Converter, @ptrCast(@alignCast(p))).ec;
    const eql = std.mem.eql;
    const same = eql(u8, a.source_encoding_name, b.source_encoding_name) and
        eql(u8, a.destination_encoding_name, b.destination_encoding_name) and
        a.flags == b.flags and
        eql(u8, a.replacement_enc, b.replacement_enc) and
        eql(u8, a.replacement orelse "", b.replacement orelse "") and
        a.elems.items.len == b.elems.items.len and
        for (a.elems.items, b.elems.items) |x, y| {
            if (x.tc.tr != y.tc.tr) break false;
        } else true;
    return Value.fromBool(same);
}

fn asciicompatEncoding(rt: *Runtime, _: Value, arg: Value) Error!Value {
    const a = try REncoding.encArg(rt, arg);
    defer if (a.owned) |o| rt.mem.free(o);
    const name = transcode.asciicompatEncoding(a.name) orelse return Value.qnil;
    return encOrNil(rt, name);
}

fn searchConvpath(rt: *Runtime, _: Value, args: []const Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const a = try econvArgs(rt, scope, args);
    defer a.deinit(rt);
    const path = try transcode.searchPath(rt.mem, a.s.name, a.d.name) orelse
        return REncoding.raiseConverterNotFound(rt, a.s.name, a.d.name, a.flags);
    defer rt.mem.free(path);

    var names: [8][]const u8 = undefined;
    const n_dec = transcode.decoratorNames(a.flags, &names) orelse
        return REncoding.raiseConverterNotFound(rt, a.s.name, a.d.name, a.flags);
    // Decorators go before a final encoder into an ASCII-incompatible encoding.
    const last = path[path.len - 1];
    const split = if (n_dec > 0 and last.compat == .encoder) path.len - 1 else path.len;

    const out = scope.holdRef(try rt.newArray(path.len + n_dec));
    for (path[0..split]) |tr| {
        const v = try step(rt, tr);
        try out.get().cast(RArray).push(rt, v);
    }
    for (names[0..n_dec]) |d| {
        const v = try rt.newString(d);
        try out.get().cast(RArray).push(rt, v);
    }
    for (path[split..]) |tr| {
        const v = try step(rt, tr);
        try out.get().cast(RArray).push(rt, v);
    }
    return out.get();
}

/// `Primitive.rb_econv_primitive_convert(ec, input, output, offset, size, flags)`:
/// the conversion behind `primitive_convert`, `convert` and `finish`, with the
/// arguments already checked and coerced.
pub fn primConvert(rt: *Runtime, self: Value, input: Value, output: Value, offset_v: Value, size_v: Value, flags_v: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const held_self = scope.holdRef(self);
    const held_out = scope.holdRef(output);
    const held_in = scope.holdRef(input);
    const c = try get(rt, held_self.get());
    if (held_out.get().isFrozen())
        return rt.raisef(rt.eFrozenError, "can't modify frozen String: {s}", .{held_out.get().cast(RString).slice()});

    const out_len = held_out.get().cast(RString).slice().len;
    const offset: i64 = if (offset_v.isNil()) @intCast(out_len) else offset_v.toInt();
    if (offset < 0) return rt.raiseWith(rt.eArgumentError, "negative output_byteoffset");
    if (offset > out_len) return rt.raiseWith(rt.eArgumentError, "output_byteoffset too big");
    const limit: ?usize = if (size_v.isNil()) null else blk: {
        const n = size_v.toInt();
        if (n < 0) return rt.raiseWith(rt.eArgumentError, "negative output_bytesize");
        break :blk @intCast(n);
    };
    const flags: u32 = @truncate(@as(u64, @bitCast(flags_v.toInt())));

    const src: ?[]u8 = if (held_in.get().isNil()) null else try rt.mem.dupe(u8, held_in.get().cast(RString).slice());
    defer if (src) |s| rt.mem.free(s);
    var in_pos: usize = 0;

    var produced: std.ArrayList(u8) = .empty;
    defer produced.deinit(rt.mem);
    var res: transcode.Result = undefined;
    if (limit) |n| {
        try produced.ensureTotalCapacity(rt.mem, n);
        var pos: usize = 0;
        res = try c.ec.convert(src, &in_pos, produced.allocatedSlice()[0..n], &pos, flags);
        produced.items.len = pos;
    } else {
        try produced.ensureTotalCapacity(rt.mem, @max(if (src) |s| s.len else 0, 16));
        while (true) {
            var pos = produced.items.len;
            res = try c.ec.convert(src, &in_pos, produced.allocatedSlice(), &pos, flags);
            produced.items.len = pos;
            if (res != .destination_buffer_full) break;
            try produced.ensureTotalCapacity(rt.mem, produced.capacity * 2);
        }
    }

    _ = try RString.builtinStrSetLen(rt, held_out.get(), Value.fromInt(offset));
    try RString.appendRaw(rt, held_out.get(), produced.items);
    if (src) |s| {
        if (held_in.get().isFrozen())
            return rt.raisef(rt.eFrozenError, "can't modify frozen String: {s}", .{held_in.get().cast(RString).slice()});
        const rest = s[in_pos..];
        _ = try RString.builtinStrSetLen(rt, held_in.get(), Value.fromInt(0));
        try RString.appendRaw(rt, held_in.get(), rest);
    }
    const c2 = try get(rt, held_self.get());
    held_out.get().forceEncoding(if (c2.denc == .utf_8) .utf_8 else .ascii_8bit);
    return resultSymbol(rt, res);
}

/// `Primitive.rb_econv_putback(ec, max)`: up to `max` (nil for all) bytes the
/// first transcoder is holding to read again.
pub fn primPutback(rt: *Runtime, self: Value, max: Value) Error!Value {
    const c = try get(rt, self);
    var n = c.ec.putbackable();
    if (!max.isNil()) n = @min(n, @as(usize, @intCast(@max(max.toInt(), 0))));
    var buf: [64]u8 = undefined;
    c.ec.putback(buf[0..n]);
    return RString.initIn(rt, buf[0..n], rt.cString, if (c.senc == .utf_8) .utf_8 else .ascii_8bit);
}

/// `Primitive.rb_econv_raise(ec)`: raises the error the last conversion stopped on.
pub fn primRaise(rt: *Runtime, self: Value) Error!Value {
    const c = try get(rt, self);
    rt.ec().errinfo = try REncoding.econvException(rt, c.ec);
    return error.RubyException;
}

pub fn initialize_class(rt: *Runtime) !void {
    const scope = rt.newScope();
    defer scope.release();
    rt.cEncodingConverter = try rt.defineClassUnder(rt.cEncoding, "Converter", rt.cObject);
    const cls = rt.cEncodingConverter;
    try rt.defineAllocFunc(cls, allocate);
    try rt.defineSingletonMethod(cls, "asciicompat_encoding", asciicompatEncoding);
    try rt.defineSingletonMethod(cls, "search_convpath", searchConvpath);
    try rt.defineFrozenMethod(cls, "initialize", initialize);
    try rt.defineFrozenMethod(cls, "inspect", inspect);
    try rt.defineFrozenMethod(cls, "convpath", convpath);
    try rt.defineFrozenMethod(cls, "source_encoding", sourceEncoding);
    try rt.defineFrozenMethod(cls, "destination_encoding", destinationEncoding);
    try rt.defineFrozenMethod(cls, "primitive_errinfo", primitiveErrinfo);
    try rt.defineFrozenMethod(cls, "insert_output", insertOutput);
    try rt.defineFrozenMethod(cls, "last_error", lastError);
    try rt.defineFrozenMethod(cls, "replacement", replacement);
    try rt.defineFrozenMethod(cls, "replacement=", setReplacement);
    try rt.defineFrozenMethod(cls, "==", equal);

    const consts = [_]struct { []const u8, u32 }{
        .{ "INVALID_MASK", transcode.INVALID_MASK },
        .{ "INVALID_REPLACE", transcode.INVALID_REPLACE },
        .{ "UNDEF_MASK", transcode.UNDEF_MASK },
        .{ "UNDEF_REPLACE", transcode.UNDEF_REPLACE },
        .{ "UNDEF_HEX_CHARREF", transcode.UNDEF_HEX_CHARREF },
        .{ "PARTIAL_INPUT", transcode.PARTIAL_INPUT },
        .{ "AFTER_OUTPUT", transcode.AFTER_OUTPUT },
        .{ "UNIVERSAL_NEWLINE_DECORATOR", transcode.UNIVERSAL_NEWLINE_DECORATOR },
        .{ "LF_NEWLINE_DECORATOR", transcode.LF_NEWLINE_DECORATOR },
        .{ "CRLF_NEWLINE_DECORATOR", transcode.CRLF_NEWLINE_DECORATOR },
        .{ "CR_NEWLINE_DECORATOR", transcode.CR_NEWLINE_DECORATOR },
        .{ "XML_TEXT_DECORATOR", transcode.XML_TEXT_DECORATOR },
        .{ "XML_ATTR_CONTENT_DECORATOR", transcode.XML_ATTR_CONTENT_DECORATOR },
        .{ "XML_ATTR_QUOTE_DECORATOR", transcode.XML_ATTR_QUOTE_DECORATOR },
    };
    for (consts) |k| {
        const id = try rt.intern(k[0]);
        try rt.constSet(rt.cEncodingConverter, id, Value.fromInt(k[1]));
    }
}

const testing = std.testing;
const Process = @import("process.zig").Process;

test "Encoding::Converter output is UTF-8 when that is the destination and binary otherwise" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\to = Encoding::Converter.new("Shift_JIS", "UTF-8").convert("\x82\xA0".b)
        \\from = Encoding::Converter.new("UTF-8", "EUC-JP").convert("あ")
        \\[to, to.encoding, from.bytes, from.encoding].inspect
    );
    try testing.expectEqualStrings(
        \\["あ", #<Encoding:UTF-8>, [164, 162], #<Encoding:BINARY (ASCII-8BIT)>]
    , out.cast(RString).slice());
}

test "Encoding::Converter converts in pieces and reports where it stopped" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\ec = Encoding::Converter.new("UTF-8", "ISO-2022-JP")
        \\parts = [ec.convert("\xE3"), ec.convert("\x81\x82"), ec.finish].map(&:bytes)
        \\ec = Encoding::Converter.new("UTF-16BE", "UTF-8")
        \\res = ec.primitive_convert(src = "\xd8\x00\x00@".b, dst = +"", nil, 10)
        \\[parts, res, ec.primitive_errinfo, src, ec.convpath.size, Encoding::Converter.search_convpath("ISO-8859-1", "EUC-JP").size].inspect
    );
    try testing.expectEqualStrings(
        \\[[[], [27, 36, 66, 36, 34], [27, 40, 66]], :invalid_byte_sequence, [:invalid_byte_sequence, "UTF-16BE", "UTF-8", "\xD8\x00", "\x00"], "@", 1, 2]
    , out.cast(RString).slice());
}
