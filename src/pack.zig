const std = @import("std");
const builtin = @import("builtin");
const Value = @import("value.zig").Value;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const RString = @import("string.zig").RString;
const RArray = @import("array.zig").RArray;
const Local = @import("handle.zig").Local;
const convName = @import("object.zig").TypeSet.conversionName;
const bignum = @import("bignum.zig");
const RBignum = bignum.RBignum;
const RNumeric = @import("numeric.zig").RNumeric;

const native_endian = builtin.cpu.arch.endian();

/// The types `_`/`!` and `<`/`>` may follow.
const sized_types = "sSiIlLqQjJ";

/// What one directive reads or writes per item.
const Kind = union(enum) {
    int: struct { size: u8, signed: bool, endian: std.builtin.Endian },
    float: struct { size: u8, endian: std.builtin.Endian },
    /// `a`, `A` and `Z`: one String, `count` bytes of it.
    str,
    /// `x`: `count` NUL bytes, or that many skipped.
    nul,
    /// `U`: UTF-8 character(s).
    utf8,
    /// `b`/`B` and `h`/`H`: a String of bit or hex digits, `per_byte` to a byte.
    digits: struct { per_byte: u4, high_first: bool },
    /// `m`, `M` and `u`.
    base64,
    qprint,
    uu,
    /// `w` (BER) and `r`/`R` (LEB128): 7 bits per byte, the top bit set on all but the last.
    varint: enum { ber, sleb, uleb },
    /// `@`, `X` and `^`.
    at,
    back,
    pos,
    /// `x!` and `@!`: skip to a multiple of this many bytes.
    alignment: usize,
};

const Directive = struct {
    code: u8,
    count: union(enum) { star, fixed: usize },
    kind: Kind,
};

/// The next directive in `tmpl` from `i`, or null at the end. Whitespace and
/// `#` comments between directives are skipped, as CRuby's `pack.c` does.
fn nextDirective(rt: *Runtime, mode: []const u8, tmpl: []const u8, i: *usize) Error!?Directive {
    while (i.* < tmpl.len) {
        if (std.ascii.isWhitespace(tmpl[i.*])) {
            i.* += 1;
        } else if (tmpl[i.*] == '#') {
            while (i.* < tmpl.len and tmpl[i.*] != '\n') i.* += 1;
        } else break;
    }
    if (i.* >= tmpl.len) return null;

    const code = tmpl[i.*];
    i.* += 1;

    const pack = std.mem.eql(u8, mode, "pack");
    if ((code == 'x' or code == '@') and i.* < tmpl.len and tmpl[i.*] == '!') {
        i.* += 1;
        return .{ .code = code, .count = .{ .fixed = 0 }, .kind = .{ .alignment = try alignmentSize(rt, tmpl, i) } };
    }

    var native = false;
    var explicit: ?std.builtin.Endian = null;
    while (i.* < tmpl.len) : (i.* += 1) {
        const m = tmpl[i.*];
        switch (m) {
            '_', '!' => {
                if (std.mem.indexOfScalar(u8, sized_types, code) == null) {
                    return rt.raisef(rt.eArgumentError, "'{c}' allowed only after types " ++ sized_types, .{m});
                }
                native = true;
            },
            '<', '>' => {
                if (std.mem.indexOfScalar(u8, sized_types, code) == null) {
                    return rt.raisef(rt.eArgumentError, "'{c}' allowed only after types " ++ sized_types, .{m});
                }
                if (explicit != null) return rt.raiseWith(rt.eRangeError, "Can't use both '<' and '>'");
                explicit = if (m == '<') .little else .big;
            },
            else => break,
        }
    }
    const order = explicit orelse native_endian;

    const kind: Kind = switch (code) {
        'c', 'C' => .{ .int = .{ .size = 1, .signed = code == 'c', .endian = order } },
        's', 'S' => .{ .int = .{ .size = 2, .signed = code == 's', .endian = order } },
        'i', 'I' => .{ .int = .{ .size = @sizeOf(c_int), .signed = code == 'i', .endian = order } },
        'l', 'L' => .{ .int = .{ .size = if (native) @sizeOf(c_long) else 4, .signed = code == 'l', .endian = order } },
        'q', 'Q' => .{ .int = .{ .size = 8, .signed = code == 'q', .endian = order } },
        'j', 'J' => .{ .int = .{ .size = @sizeOf(usize), .signed = code == 'j', .endian = order } },
        'n' => .{ .int = .{ .size = 2, .signed = false, .endian = .big } },
        'N' => .{ .int = .{ .size = 4, .signed = false, .endian = .big } },
        'v' => .{ .int = .{ .size = 2, .signed = false, .endian = .little } },
        'V' => .{ .int = .{ .size = 4, .signed = false, .endian = .little } },
        'd', 'D' => .{ .float = .{ .size = 8, .endian = native_endian } },
        'f', 'F' => .{ .float = .{ .size = 4, .endian = native_endian } },
        'E' => .{ .float = .{ .size = 8, .endian = .little } },
        'e' => .{ .float = .{ .size = 4, .endian = .little } },
        'G' => .{ .float = .{ .size = 8, .endian = .big } },
        'g' => .{ .float = .{ .size = 4, .endian = .big } },
        'a', 'A', 'Z' => .str,
        'x' => .nul,
        'U' => .utf8,
        'b', 'B' => .{ .digits = .{ .per_byte = 8, .high_first = code == 'B' } },
        'h', 'H' => .{ .digits = .{ .per_byte = 2, .high_first = code == 'H' } },
        'm' => .base64,
        'M' => .qprint,
        'u' => .uu,
        'w' => .{ .varint = .ber },
        'r' => .{ .varint = .sleb },
        'R' => .{ .varint = .uleb },
        '@' => .at,
        'X' => .back,
        '^' => if (pack) return unknownDirective(rt, mode, code, tmpl) else .pos,
        'p', 'P' => {
            return rt.raisef(rt.eNotImplementedError, "{s} directive '{c}' is not implemented", .{ mode, code });
        },
        else => return unknownDirective(rt, mode, code, tmpl),
    };

    if (i.* < tmpl.len and tmpl[i.*] == '*') {
        i.* += 1;
        return .{ .code = code, .count = .star, .kind = kind };
    }
    var n: usize = 0;
    var any = false;
    while (i.* < tmpl.len and std.ascii.isDigit(tmpl[i.*])) : (i.* += 1) {
        n = std.math.mul(usize, n, 10) catch return rt.raiseWith(rt.eRangeError, "pack length too big");
        n = std.math.add(usize, n, tmpl[i.*] - '0') catch return rt.raiseWith(rt.eRangeError, "pack length too big");
        any = true;
    }
    // Counts are signed longs, so anything past `maxInt(isize)` is out of range too.
    if (n > std.math.maxInt(isize)) return rt.raiseWith(rt.eRangeError, "pack length too big");
    return .{ .code = code, .count = .{ .fixed = if (any) n else @intFromBool(pack or code != '@') }, .kind = kind };
}

fn unknownDirective(rt: *Runtime, mode: []const u8, code: u8, tmpl: []const u8) Error {
    if (std.ascii.isPrint(code)) {
        return rt.raisef(rt.eArgumentError, "unknown {s} directive '{c}' in '{s}'", .{ mode, code, tmpl });
    }
    return rt.raisef(rt.eArgumentError, "unknown {s} directive '\\x{x:0>2}' in '{s}'", .{ mode, code, tmpl });
}

/// The alignment after `x!` or `@!`: a byte count, or the type whose alignment to use.
fn alignmentSize(rt: *Runtime, tmpl: []const u8, i: *usize) Error!usize {
    if (i.* < tmpl.len and std.ascii.isDigit(tmpl[i.*])) {
        const start = i.*;
        while (i.* < tmpl.len and std.ascii.isDigit(tmpl[i.*])) i.* += 1;
        const n = std.fmt.parseInt(usize, tmpl[start..i.*], 10) catch 0;
        if (n == 0) return rt.raiseWith(rt.eRangeError, "invalid alignment");
        return n;
    }
    if (i.* >= tmpl.len) return rt.raiseWith(rt.eArgumentError, "missing alignment");
    const code = tmpl[i.*];
    i.* += 1;
    var native = false;
    while (i.* < tmpl.len) : (i.* += 1) {
        switch (tmpl[i.*]) {
            '_', '!' => {
                if (std.mem.indexOfScalar(u8, sized_types, code) == null) {
                    return rt.raisef(rt.eArgumentError, "'{c}' allowed only after types " ++ sized_types, .{tmpl[i.*]});
                }
                native = true;
            },
            '<', '>' => return rt.raiseWith(rt.eArgumentError, "endian modifier is not allowed for alignment"),
            else => break,
        }
    }
    return switch (code) {
        'c', 'C' => 1,
        's', 'S', 'n', 'v' => 2,
        'i', 'I' => @alignOf(c_int),
        'l', 'L' => if (native) @alignOf(c_long) else 4,
        'q', 'Q', 'j', 'J' => 8,
        'N', 'V', 'f', 'F', 'e', 'g' => 4,
        'd', 'D', 'E', 'G' => @alignOf(f64),
        'p', 'P' => @alignOf(usize),
        else => unknownDirective(rt, "alignment", code, tmpl),
    };
}

/// `v` as an Integer, through `to_int` for anything else.
fn toInteger(rt: *Runtime, v: Value) Error!Value {
    if (v.isFixnum() or v.isBignum()) return v;
    if (v.isFloat()) {
        const d = v.floatValue();
        if (std.math.isNan(d)) return rt.raiseWith(rt.eFloatDomainError, "NaN");
        if (std.math.isInf(d)) return rt.raiseWith(rt.eFloatDomainError, if (d < 0) "-Infinity" else "Infinity");
        const t = @trunc(d);
        if (@abs(t) < 0x1p62) return Value.fromInt(@intFromFloat(t));
        return bignum.fromF64(rt, t);
    }
    const scope = rt.newScope();
    defer scope.release();
    const held = scope.holdRef(v);
    const id_to_int = try rt.intern("to_int");
    if (try @import("object.zig").RObject.respondTo(rt, held.get(), Value.fromSymbolId(id_to_int), true)) {
        const converted = try rt.dispatch(id_to_int, held.get(), &.{});
        if (converted.isFixnum() or converted.isBignum()) return converted;
        return rt.raisef(rt.eTypeError, "can't convert {s} into Integer ({s}#to_int gives {s})", .{
            convName(rt, held.get()),
            convName(rt, held.get()),
            convName(rt, converted),
        });
    }
    return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{convName(rt, held.get())});
}

/// The low 64 bits of an Integer, two's complement, the way `pack` truncates.
fn intBits(rt: *Runtime, v: Value) Error!u64 {
    const int = try toInteger(rt, v);
    if (int.isFixnum()) return @bitCast(int.toInt());
    const big = int.cast(RBignum);
    const low: u64 = if (big.digits().len > 0) big.digits()[0] else 0;
    return if (big.isNegative()) 0 -% low else low;
}

/// `v` as a Float, through `to_f` for other Numerics.
fn floatOf(rt: *Runtime, v: Value) Error!f64 {
    if (v.isFloat()) return v.floatValue();
    if (v.isFixnum()) return @floatFromInt(v.toInt());
    if (v.isBignum()) return bignum.toF64(v);
    if (v.isNil() or v.isTrue() or v.isFalse() or !rt.isKindOf(v, rt.cNumeric)) {
        return rt.raisef(rt.eTypeError, "can't convert {s} into Float", .{convName(rt, v)});
    }
    const scope = rt.newScope();
    defer scope.release();
    const held = scope.holdRef(v);
    const id_to_f = try rt.intern("to_f");
    if (!try @import("object.zig").RObject.respondTo(rt, held.get(), Value.fromSymbolId(id_to_f), true)) {
        return rt.raisef(rt.eTypeError, "can't convert {s} into Float", .{convName(rt, held.get())});
    }
    const converted = try rt.dispatch(id_to_f, held.get(), &.{});
    if (converted.isFloat()) return converted.floatValue();
    return rt.raisef(rt.eTypeError, "can't convert {s} into Float ({s}#to_f gives {s})", .{
        convName(rt, held.get()),
        convName(rt, held.get()),
        convName(rt, converted),
    });
}

fn putInt(out: *std.ArrayList(u8), mem: std.mem.Allocator, bits: u64, size: u8, endian: std.builtin.Endian) !void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, bits, endian);
    try out.appendSlice(mem, if (endian == .little) buf[0..size] else buf[8 - size ..]);
}

const uu_alphabet = "`!\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_".*;

/// `Primitive.rb_ary_pack(ary, fmt, buffer)`: `Array#pack`. Writes into `buffer`
/// and returns it when one is given; `@`, `X` and `x!` see what it already holds.
pub fn builtinAryPack(rt: *Runtime, ary: Value, fmt: Value, buffer: Value) Error!Value {
    if (!buffer.isNil()) {
        if (!buffer.isString()) return rt.raisef(rt.eTypeError, "buffer must be String, not {s}", .{rt.nameOfClassOf(buffer)});
        if (buffer.isFrozen()) return rt.raiseFrozen(buffer);
    }
    const scope = rt.newScope();
    defer scope.release();
    const items = scope.hold(RArray, ary);
    const tmpl = scope.hold(RString, fmt);
    const buf = scope.holdRef(buffer);

    // Built off the heap, so the bytes stay put while conversions allocate or run
    // Ruby. Items are re-read from the held Array each time for the same reason.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(rt.mem);
    if (!buffer.isNil()) try out.appendSlice(rt.mem, buffer.cast(RString).slice());
    const base = out.items.len;
    var enc: enum { binary, ascii, utf8 } = .ascii;
    var idx: usize = 0;
    var i: usize = 0;
    while (try nextDirective(rt, "pack", tmpl.ptr().slice(), &i)) |dir| {
        if (dir.kind != .alignment) switch (dir.code) {
            'U' => if (enc == .ascii) {
                enc = .utf8;
            },
            'm', 'M', 'u' => {},
            else => enc = .binary,
        };
        const len: usize = switch (dir.count) {
            .star => switch (dir.code) {
                '@', 'X', 'x', 'u' => 0,
                'M', 'm' => 1,
                else => items.ptr().len() -| idx,
            },
            .fixed => |n| n,
        };
        switch (dir.kind) {
            .alignment => |a| try out.appendNTimes(rt.mem, 0, alignPad(out.items.len - if (dir.code == '@') 0 else base, a)),
            .nul => try out.appendNTimes(rt.mem, 0, len),
            .back => {
                if (len > out.items.len) return rt.raiseWith(rt.eArgumentError, "X outside of string");
                out.shrinkRetainingCapacity(out.items.len - len);
            },
            .at => if (len > out.items.len)
                try out.appendNTimes(rt.mem, 0, len - out.items.len)
            else
                out.shrinkRetainingCapacity(len),
            .pos => unreachable,
            .str, .digits => {
                const from = try nextItem(rt, items, &idx);
                const s_val = if (from.isNil()) from else try packStr(rt, from, buf.get());
                const bytes: []const u8 = if (s_val.isNil()) "" else s_val.cast(RString).slice();
                const n = if (dir.count == .star) bytes.len else len;
                switch (dir.kind) {
                    .str => {
                        const take = @min(n, bytes.len);
                        try out.appendSlice(rt.mem, bytes[0..take]);
                        if (dir.count == .star and dir.code == 'Z') try out.append(rt.mem, 0);
                        try out.appendNTimes(rt.mem, if (dir.code == 'A') ' ' else 0, n - take);
                    },
                    .digits => |d| try packDigits(rt, &out, bytes, n, d.per_byte, d.high_first),
                    else => unreachable,
                }
            },
            .int, .float, .utf8, .varint => for (0..len) |_| {
                const from = try nextItem(rt, items, &idx);
                switch (dir.kind) {
                    .int => |k| try putInt(&out, rt.mem, try intBits(rt, from), k.size, k.endian),
                    .float => |k| {
                        const d = try floatOf(rt, from);
                        const bits: u64 = if (k.size == 8) @bitCast(d) else @as(u32, @bitCast(@as(f32, @floatCast(d))));
                        try putInt(&out, rt.mem, bits, k.size, k.endian);
                    },
                    .utf8 => {
                        const int = try toInteger(rt, from);
                        if (!int.isFixnum()) return rt.raiseWith(rt.eRangeError, "bignum too big to convert into 'long'");
                        const cp = int.toInt();
                        if (cp < 0 or cp > 0x7fff_ffff) return rt.raiseWith(rt.eRangeError, "pack(U): value out of range");
                        try putUv(rt, &out, @intCast(cp));
                    },
                    .varint => |v| try packVarint(rt, &out, try toInteger(rt, from), v),
                    else => unreachable,
                }
            },
            .base64, .uu => {
                const from = try packStr(rt, try nextItem(rt, items, &idx), buf.get());
                const bytes = from.cast(RString).slice();
                const uu = dir.kind == .uu;
                if (len == 0 and !uu) {
                    try encodeLine(rt, &out, bytes, false, false);
                    continue;
                }
                const line = if (len <= 2) 45 else if (len > 63 and dir.kind == .uu) 63 else len / 3 * 3;
                var rest = bytes;
                while (rest.len > 0) {
                    const take = @min(line, rest.len);
                    try encodeLine(rt, &out, rest[0..take], uu, true);
                    rest = rest[take..];
                }
            },
            .qprint => {
                const from = try nextItem(rt, items, &idx);
                const s_val = try objAsString(rt, from);
                if (s_val == buf.get()) return rt.raiseWith(rt.eArgumentError, "cannot pack buffer object into itself");
                try qpencode(rt, &out, s_val.cast(RString).slice(), if (len <= 1) 72 else len);
            },
        }
    }

    const result_enc: @import("encoding.zig").Enc = if (enc == .binary) .ascii_8bit else .utf_8;
    if (buf.get().isNil()) return RString.initIn(rt, out.items, rt.cString, result_enc);
    try RString.setLen(rt, buf.get(), 0);
    try RString.appendRaw(rt, buf.get(), out.items);
    if (enc != .binary) buf.get().setEncodingIndex(result_enc);
    return buf.get();
}

fn nextItem(rt: *Runtime, items: Local(RArray), idx: *usize) Error!Value {
    if (idx.* >= items.ptr().len()) return rt.raiseWith(rt.eArgumentError, "too few arguments");
    defer idx.* += 1;
    return items.ptr().slice()[idx.*];
}

/// A String argument, through `to_str`, that must not be the buffer itself.
fn packStr(rt: *Runtime, from: Value, buf: Value) Error!Value {
    const s = if (from.isString()) from else try @import("encoding.zig").REncoding.coerceToStr(rt, from);
    if (s == buf) return rt.raiseWith(rt.eArgumentError, "cannot pack buffer object into itself");
    return s;
}

/// `to_s`, falling back to the default `#<Foo:0x...>` form when it returns something else.
fn objAsString(rt: *Runtime, v: Value) Error!Value {
    if (v.isString()) return v;
    const scope = rt.newScope();
    defer scope.release();
    const held = scope.holdRef(v);
    const s = try rt.dispatch(try rt.intern("to_s"), held.get(), &.{});
    if (s.isString()) return s;
    return RString.anyToS(rt, held.get());
}

/// `b`/`B`/`h`/`H`: the low bit or nibble of each of `n` characters, then padding.
fn packDigits(rt: *Runtime, out: *std.ArrayList(u8), bytes: []const u8, n: usize, per_byte: u4, high_first: bool) Error!void {
    const take = @min(n, bytes.len);
    const width: usize = 8 / @as(usize, per_byte);
    const start = out.items.len;
    try out.appendNTimes(rt.mem, 0, (take + per_byte - 1) / per_byte);
    for (bytes[0..take], 0..) |c, k| {
        const v: u8 = if (per_byte == 8) c & 1 else if (std.ascii.isAlphabetic(c)) ((c & 15) + 9) & 15 else c & 15;
        const slot = k % per_byte;
        const shift: u3 = @intCast(if (high_first) 8 - width * (slot + 1) else width * slot);
        out.items[start + k / per_byte] |= v << shift;
    }
    // Past the end of the string, padding is counted oddly, but that is what Ruby writes.
    if (n > bytes.len) {
        const pad = if (per_byte == 8) (n - bytes.len + 1) / 2 else (n + 1) / 2 - (bytes.len + 1) / 2;
        try out.appendNTimes(rt.mem, 0, pad);
    }
}

/// `U`: up to the old six-byte forms, so not std.unicode.
fn putUv(rt: *Runtime, out: *std.ArrayList(u8), uv: u32) Error!void {
    if (uv < 0x80) return out.append(rt.mem, @intCast(uv));
    const n: u5 = if (uv < 0x800) 2 else if (uv < 0x10000) 3 else if (uv < 0x200000) 4 else if (uv < 0x4000000) 5 else 6;
    const lead = [_]u8{ 0, 0, 0xc0, 0xe0, 0xf0, 0xf8, 0xfc };
    try out.append(rt.mem, lead[n] | @as(u8, @intCast(uv >> (6 * (n - 1)))));
    var k: u5 = n - 1;
    while (k > 0) {
        k -= 1;
        try out.append(rt.mem, 0x80 | @as(u8, @intCast((uv >> (6 * k)) & 0x3f)));
    }
}

/// `w` and `r`/`R`: 7 bits a byte, the top bit set on all but the last.
fn packVarint(rt: *Runtime, out: *std.ArrayList(u8), int: Value, kind: @FieldType(Kind, "varint")) Error!void {
    var small: [1]bignum.Digit = undefined;
    const negative, const mag: []const bignum.Digit = if (int.isFixnum()) blk: {
        const v = int.toInt();
        small[0] = @abs(v);
        break :blk .{ v < 0, &small };
    } else .{ int.cast(RBignum).isNegative(), int.cast(RBignum).digits() };
    if (negative) switch (kind) {
        .ber => return rt.raiseWith(rt.eArgumentError, "can't compress negative numbers"),
        .uleb => return rt.raiseWith(rt.eArgumentError, "can't encode negative numbers in ULEB128"),
        .sleb => {},
    };

    var top = mag.len;
    while (top > 0 and mag[top - 1] == 0) top -= 1;
    const bit_len = if (top == 0) 0 else top * 64 - @clz(mag[top - 1]);
    const groups = @max(1, (bit_len + 6) / 7);
    // A signed value whose top group is full needs one more for its sign.
    const extra = kind == .sleb and bit_len > 0 and bit_len % 7 == 0;

    // Two's complement for a negative `r`, with room for every group.
    const words = try rt.mem.alloc(bignum.Digit, top + 1);
    defer rt.mem.free(words);
    @memset(words, 0);
    @memcpy(words[0..top], mag[0..top]);
    if (negative) {
        var carry: u1 = 1;
        for (words) |*w| {
            const sum = @addWithOverflow(~w.*, carry);
            w.* = sum[0];
            carry = sum[1];
        }
    }
    const start = out.items.len;
    for (0..groups) |g| {
        const k = if (kind == .ber) groups - 1 - g else g;
        const bit = k * 7;
        var v = words[bit / 64] >> @intCast(bit % 64);
        if (bit % 64 > 57) v |= words[bit / 64 + 1] << @intCast(64 - bit % 64);
        try out.append(rt.mem, @as(u8, @truncate(v)) & 0x7f);
    }
    if (extra) try out.append(rt.mem, if (negative) 0x7f else 0);
    for (out.items[start .. out.items.len - 1]) |*b| b.* |= 0x80;
}

/// One line of `m`, or of `u` with its length character first. Not std.base64:
/// uuencoding pads with '`', which is also in its alphabet.
fn encodeLine(rt: *Runtime, out: *std.ArrayList(u8), bytes: []const u8, uu: bool, newline: bool) Error!void {
    const table = if (uu) uu_alphabet else std.base64.standard_alphabet_chars;
    const pad: u8 = if (uu) '`' else '=';
    if (uu) try out.append(rt.mem, @intCast(bytes.len + ' '));
    var k: usize = 0;
    while (k < bytes.len) : (k += 3) {
        const b0 = bytes[k];
        const b1: u8 = if (k + 1 < bytes.len) bytes[k + 1] else 0;
        const b2: u8 = if (k + 2 < bytes.len) bytes[k + 2] else 0;
        try out.appendSlice(rt.mem, &.{
            table[b0 >> 2],
            table[((b0 << 4) & 0o60) | (b1 >> 4)],
            if (k + 1 < bytes.len) table[((b1 << 2) & 0o74) | (b2 >> 6)] else pad,
            if (k + 2 < bytes.len) table[b2 & 0o77] else pad,
        });
    }
    if (newline) try out.append(rt.mem, '\n');
}

/// `M`: quoted-printable, a soft line break once a line passes `width`.
fn qpencode(rt: *Runtime, out: *std.ArrayList(u8), bytes: []const u8, width: usize) Error!void {
    var n: usize = 0;
    var prev: ?u8 = null;
    for (bytes) |c| {
        if (c > 126 or (c < 32 and c != '\n' and c != '\t') or c == '=') {
            try out.appendSlice(rt.mem, &.{ '=', "0123456789ABCDEF"[c >> 4], "0123456789ABCDEF"[c & 15] });
            n += 3;
            prev = null;
        } else if (c == '\n') {
            if (prev == ' ' or prev == '\t') try out.appendSlice(rt.mem, "=\n");
            try out.append(rt.mem, c);
            n = 0;
            prev = c;
        } else {
            try out.append(rt.mem, c);
            n += 1;
            prev = c;
        }
        if (n > width) {
            try out.appendSlice(rt.mem, "=\n");
            n = 0;
            prev = '\n';
        }
    }
    if (n > 0) try out.appendSlice(rt.mem, "=\n");
}


fn readBits(bytes: []const u8, size: u8, endian: std.builtin.Endian) u64 {
    var buf: [8]u8 = @splat(0);
    if (endian == .little) {
        @memcpy(buf[0..size], bytes[0..size]);
        return std.mem.readInt(u64, &buf, .little);
    }
    @memcpy(buf[8 - size ..], bytes[0..size]);
    return std.mem.readInt(u64, &buf, .big);
}

/// `Primitive.rb_str_unpack(str, fmt, offset, one)`: `String#unpack`, or with `one`
/// `String#unpack1`, which returns the first value and stops there.
pub fn builtinStrUnpack(rt: *Runtime, recv: Value, fmt: Value, offset: Value, one: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const src = scope.hold(RString, recv);
    const fmt_str = if (fmt.isString()) fmt else try @import("encoding.zig").REncoding.coerceToStr(rt, fmt);
    const tmpl = scope.hold(RString, fmt_str);
    const arr = scope.hold(RArray, try RArray.init(rt, 0, rt.cArray));

    const len = src.ptr().byteLen();
    const start = offset.toInt();
    const from = if (start < 0) start + @as(i64, @intCast(len)) else start;
    if (from < 0 or from > len) return rt.raiseWith(rt.eArgumentError, "offset outside of string");
    const base: usize = @intCast(from);

    // Every value made can allocate, so the source bytes and the template are
    // re-read after each one.
    var off = base;
    var i: usize = 0;
    while (try nextDirective(rt, "unpack", tmpl.ptr().slice(), &i)) |dir| {
        const rest = len - off;
        const n = switch (dir.count) {
            .star => rest,
            .fixed => |n| n,
        };
        switch (dir.kind) {
            .nul => {
                if (n > rest) return rt.raiseWith(rt.eArgumentError, "x outside of string");
                off += n;
            },
            .alignment => |a| {
                const pad = alignPad(off - if (dir.code == '@') 0 else base, a);
                if (pad > rest) {
                    return rt.raiseWith(rt.eArgumentError, if (dir.code == '@') "@ outside of string" else "x outside of string");
                }
                off += pad;
            },
            .at => {
                if (n > len) return rt.raiseWith(rt.eArgumentError, "@ outside of string");
                off = n;
            },
            .back => {
                if (n > off) return rt.raiseWith(rt.eArgumentError, "X outside of string");
                off -= n;
            },
            .pos => try arr.ptr().push(rt, Value.fromInt(@intCast(off))),
            .str => {
                const take = @min(n, rest);
                const field = src.ptr().slice()[off..][0..take];
                var keep = field.len;
                var advance = take;
                switch (dir.code) {
                    'A' => while (keep > 0 and (field[keep - 1] == ' ' or field[keep - 1] == 0)) {
                        keep -= 1;
                    },
                    'Z' => if (std.mem.indexOfScalar(u8, field, 0)) |nul| {
                        keep = nul;
                        // `Z*` stops just past the NUL; a counted `Z` uses its whole width.
                        if (dir.count == .star) advance = nul + 1;
                    },
                    else => {},
                }
                try pushStr(rt, arr, try RString.substr(rt, src.get(), off, keep), .ascii_8bit);
                off += advance;
            },
            .int, .float => {
                const w: u8 = switch (dir.kind) {
                    .int => |k| k.size,
                    .float => |k| k.size,
                    else => unreachable,
                };
                const fits = rest / w;
                const items = if (dir.count == .star) fits else n;
                for (0..items) |item| {
                    if (item >= fits) {
                        try arr.ptr().push(rt, Value.qnil);
                        continue;
                    }
                    const raw = src.ptr().slice()[off..];
                    off += w;
                    const v = switch (dir.kind) {
                        .int => |k| blk: {
                            const bits = readBits(raw, k.size, k.endian);
                            if (!k.signed) break :blk try RBignum.fromI128(rt, bits);
                            const shift: u6 = @intCast(64 - @as(u32, k.size) * 8);
                            const signed: i64 = @as(i64, @bitCast(bits << shift)) >> shift;
                            break :blk try RBignum.fromI128(rt, signed);
                        },
                        .float => |k| blk: {
                            const bits = readBits(raw, k.size, k.endian);
                            const d: f64 = if (k.size == 8) @bitCast(bits) else @as(f32, @bitCast(@as(u32, @truncate(bits))));
                            break :blk try RNumeric.newFloat(rt, d);
                        },
                        else => unreachable,
                    };
                    try arr.ptr().push(rt, v);
                }
            },
            .utf8 => {
                var left = @min(n, rest);
                while (left > 0 and off < len) : (left -= 1) {
                    const cp = try utf8ToUv(rt, src.ptr().slice()[off..len], &off);
                    const v = try RBignum.fromI128(rt, cp);
                    try arr.ptr().push(rt, v);
                }
            },
            .digits => |d| {
                const count = if (dir.count == .star or n > rest * d.per_byte) rest * d.per_byte else n;
                var out = try std.ArrayList(u8).initCapacity(rt.mem, count);
                defer out.deinit(rt.mem);
                const bytes = src.ptr().slice()[off..];
                const width: usize = 8 / @as(usize, d.per_byte);
                for (0..count) |k| {
                    const slot = k % d.per_byte;
                    const shift: u3 = @intCast(if (d.high_first) 8 - width * (slot + 1) else width * slot);
                    const v = (bytes[k / d.per_byte] >> shift) & ((@as(u8, 1) << @intCast(width)) - 1);
                    out.appendAssumeCapacity("0123456789abcdef"[v]);
                }
                off += (count + d.per_byte - 1) / d.per_byte;
                try pushStr(rt, arr, try RString.initIn(rt, out.items, rt.cString, .utf_8), .utf_8);
            },
            .base64, .qprint, .uu => {
                var out: std.ArrayList(u8) = .empty;
                defer out.deinit(rt.mem);
                const bytes = src.ptr().slice()[0..len];
                off = switch (dir.kind) {
                    .base64 => if (n == 0)
                        try decodeBase64Strict(rt, &out, bytes[off..], len)
                    else
                        try decodeBase64(rt, &out, bytes, off),
                    .qprint => try decodeQprint(rt, &out, bytes, off),
                    .uu => try decodeUu(rt, &out, bytes, off),
                    else => unreachable,
                };
                try pushStr(rt, arr, try RString.initIn(rt, out.items, rt.cString, .ascii_8bit), .ascii_8bit);
            },
            .varint => |v| {
                var left = n;
                var s0 = off;
                while (left > 0 and off < len) {
                    const last = src.ptr().slice()[off] & 0x80 == 0;
                    off += 1;
                    if (!last) continue;
                    const value = try varintValue(rt, src.ptr().slice()[s0..off], v);
                    try arr.ptr().push(rt, value);
                    left -= 1;
                    s0 = off;
                }
                if (v != .ber and dir.count != .star) {
                    for (0..left) |_| try arr.ptr().push(rt, Value.qnil);
                }
            },
        }
        if (one.isTruthy() and arr.ptr().len() > 0) return arr.ptr().slice()[0];
    }
    return if (one.isTruthy()) Value.qnil else arr.get();
}

/// `arr` is read only after `v` exists, since making `v` can move it.
fn pushStr(rt: *Runtime, arr: Local(RArray), v: Value, enc: @import("encoding.zig").Enc) Error!void {
    v.setEncodingIndex(enc);
    v.setCoderange(.unknown);
    try arr.ptr().push(rt, v);
}

fn alignPad(pos: usize, alignment: usize) usize {
    if (alignment <= 1) return 0;
    const m = pos % alignment;
    return if (m == 0) 0 else alignment - m;
}

/// One character of `U`, which takes the old six-byte forms too, so not std.unicode.
fn utf8ToUv(rt: *Runtime, bytes: []const u8, off: *usize) Error!u32 {
    const c = bytes[0];
    if (c & 0x80 == 0) {
        off.* += 1;
        return c;
    }
    const n: usize = if (c & 0x40 == 0) 0 else if (c & 0x20 == 0) 2 else if (c & 0x10 == 0) 3 else if (c & 0x08 == 0) 4 else if (c & 0x04 == 0) 5 else if (c & 0x02 == 0) 6 else 0;
    if (n == 0) return rt.raiseWith(rt.eArgumentError, "malformed UTF-8 character");
    if (n > bytes.len) {
        return rt.raisef(rt.eArgumentError, "malformed UTF-8 character (expected {d} bytes, given {d} bytes)", .{ n, bytes.len });
    }
    var uv: u32 = c & (@as(u8, 0x7f) >> @intCast(n));
    for (bytes[1..n]) |b| {
        if (b & 0xc0 != 0x80) return rt.raiseWith(rt.eArgumentError, "malformed UTF-8 character");
        uv = (uv << 6) | (b & 0x3f);
    }
    const limits = [_]u32{ 0, 0x80, 0x800, 0x10000, 0x200000, 0x4000000 };
    if (uv < limits[n - 1]) return rt.raiseWith(rt.eArgumentError, "redundant UTF-8 sequence");
    off.* += n;
    return uv;
}

/// A `w` or `r`/`R` integer from its bytes, the last of which has the top bit clear.
fn varintValue(rt: *Runtime, bytes: []const u8, kind: @FieldType(Kind, "varint")) Error!Value {
    const nbits = bytes.len * 7;
    var mag = try rt.mem.alloc(bignum.Digit, (nbits + 63) / 64);
    defer rt.mem.free(mag);
    @memset(mag, 0);
    for (bytes, 0..) |b, k| {
        const group = if (kind == .ber) bytes.len - 1 - k else k;
        const bit = group * 7;
        const v: u64 = b & 0x7f;
        mag[bit / 64] |= v << @intCast(bit % 64);
        if (bit % 64 > 57) mag[bit / 64 + 1] |= v >> @intCast(64 - bit % 64);
    }
    const negative = kind == .sleb and bytes[bytes.len - 1] & 0x40 != 0;
    if (!negative) return RBignum.fromDigits(rt, mag, false);
    // Two's complement over `nbits`: the value less 2**nbits.
    const scope = rt.newScope();
    defer scope.release();
    const v = scope.holdRef(try RBignum.fromDigits(rt, mag, false));
    const range = try bignum.lshift(rt, Value.fromInt(1), nbits);
    return bignum.minus(rt, v.get(), range);
}

const b64_table: [256]i8 = blk: {
    var t: [256]i8 = @splat(-1);
    for (std.base64.standard_alphabet_chars, 0..) |ch, k| t[ch] = k;
    break :blk t;
};

/// `m0`: strict base64, padding required. Returns the offset past it.
fn decodeBase64Strict(rt: *Runtime, out: *std.ArrayList(u8), bytes: []const u8, end: usize) Error!usize {
    const dec = std.base64.standard.Decoder;
    const size = dec.calcSizeForSlice(bytes) catch return rt.raiseWith(rt.eArgumentError, "invalid base64");
    try out.resize(rt.mem, size);
    dec.decode(out.items, bytes) catch return rt.raiseWith(rt.eArgumentError, "invalid base64");
    return end;
}

/// `m`: base64 that skips anything outside the alphabet and stops at `=`.
fn decodeBase64(rt: *Runtime, out: *std.ArrayList(u8), bytes: []const u8, start: usize) Error!usize {
    var s = start;
    var q: [4]i8 = .{ -1, -1, -1, -1 };
    outer: while (s < bytes.len) {
        q = .{ -1, -1, -1, -1 };
        for (&q, 0..) |*slot, k| {
            while (s < bytes.len) : (s += 1) {
                slot.* = b64_table[bytes[s]];
                if (slot.* != -1 or (k >= 2 and bytes[s] == '=')) break;
            }
            if (s >= bytes.len or bytes[s] == '=') break :outer;
            s += 1;
        }
        const a: u8 = @intCast(q[0]);
        const b: u8 = @intCast(q[1]);
        const c: u8 = @intCast(q[2]);
        const d: u8 = @intCast(q[3]);
        try out.appendSlice(rt.mem, &.{ (a << 2) | (b >> 4), (b << 4) | (c >> 2), (c << 6) | d });
        q[0] = -1;
    }
    if (q[0] != -1 and q[1] != -1) {
        const a: u8 = @intCast(q[0]);
        const b: u8 = @intCast(q[1]);
        try out.append(rt.mem, (a << 2) | (b >> 4));
        if (q[2] != -1) try out.append(rt.mem, (b << 4) | (@as(u8, @intCast(q[2])) >> 2));
    }
    return s;
}

/// `M`: quoted-printable. A broken escape ends the decoding and the rest is kept as is.
fn decodeQprint(rt: *Runtime, out: *std.ArrayList(u8), bytes: []const u8, start: usize) Error!usize {
    var s = start;
    var kept = start;
    while (s < bytes.len) {
        if (bytes[s] == '=') {
            s += 1;
            if (s == bytes.len) break;
            if (s + 1 < bytes.len and bytes[s] == '\r' and bytes[s + 1] == '\n') s += 1;
            if (bytes[s] != '\n') {
                const hi = std.fmt.charToDigit(bytes[s], 16) catch break;
                s += 1;
                if (s == bytes.len) break;
                const lo = std.fmt.charToDigit(bytes[s], 16) catch break;
                try out.append(rt.mem, (hi << 4) | lo);
            }
        } else {
            try out.append(rt.mem, bytes[s]);
        }
        s += 1;
        kept = s;
    }
    try out.appendSlice(rt.mem, bytes[kept..]);
    return s;
}

/// `u`: uuencoded lines, each led by its length.
fn decodeUu(rt: *Runtime, out: *std.ArrayList(u8), bytes: []const u8, start: usize) Error!usize {
    const cap = (bytes.len - start) * 3 / 4;
    var s = start;
    while (s < bytes.len and bytes[s] > ' ' and bytes[s] < 'a') {
        var line: usize = (bytes[s] - ' ') & 0o77;
        s += 1;
        if (out.items.len + line > cap) line = cap - out.items.len;
        while (line > 0) {
            var q: [4]u8 = undefined;
            for (&q) |*slot| {
                if (s < bytes.len and bytes[s] >= ' ' and bytes[s] < 'a') {
                    slot.* = (bytes[s] - ' ') & 0o77;
                    s += 1;
                } else slot.* = 0;
            }
            const hunk = [3]u8{ (q[0] << 2) | (q[1] >> 4), (q[1] << 4) | (q[2] >> 2), (q[2] << 6) | q[3] };
            const take = @min(line, 3);
            try out.appendSlice(rt.mem, hunk[0..take]);
            line -= take;
        }
        // A checksum byte, then the line end.
        if (s < bytes.len and bytes[s] != '\r' and bytes[s] != '\n') s += 1;
        if (s < bytes.len and bytes[s] == '\r') s += 1;
        if (s < bytes.len and bytes[s] == '\n') s += 1;
    }
    return s;
}


const testing = std.testing;
const Process = @import("process.zig").Process;
const expectInts = @import("array.zig").expectInts;

test "String#unpack reads the fixed-width integer directives" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Byte order is the whole point of the pairs: the same two bytes either way up.
    try expectInts(&.{258}, try vm.evalString(mem, "\"\\x00\\x00\\x01\\x02\".unpack(\"N\")"));
    try expectInts(&.{67305985}, try vm.evalString(mem, "\"\\x01\\x02\\x03\\x04\".unpack(\"V\")"));
    try expectInts(&.{258}, try vm.evalString(mem, "\"\\x01\\x02\".unpack(\"n\")"));
    try expectInts(&.{513}, try vm.evalString(mem, "\"\\x01\\x02\".unpack(\"v\")"));
    try expectInts(&.{ 97, 98, 99 }, try vm.evalString(mem, "\"abc\".unpack(\"C*\")"));

    // A count, a mix, and the whole-string `*`. Whitespace between directives is
    // skipped, as CRuby's template parser does.
    try expectInts(&.{ 97, 98, 99 }, try vm.evalString(mem, "\"abc\".unpack(\"C3\")"));
    try expectInts(&.{ 24930, 99 }, try vm.evalString(mem, "\"abcdef\".unpack(\"nC\")"));
    try expectInts(&.{ 24930, 25444, 25958 }, try vm.evalString(mem, "\"abcdef\".unpack(\"n*\")"));
    try expectInts(&.{ 97, 98 }, try vm.evalString(mem, "\"abc\".unpack(\" C  C \")"));

    // The widest `N` is a Fixnum, not a negative i32.
    try expectInts(&.{4294967295}, try vm.evalString(mem, "\"\\xff\\xff\\xff\\xff\".unpack(\"N\")"));

    // `*` takes what is left and stops; a partial item at the end is not one.
    try expectInts(&.{ 24930, 25444 }, try vm.evalString(mem, "\"abcde\".unpack(\"n*\")"));
    try testing.expectEqual(Value.fromInt(0), try vm.evalString(mem, "\"abc\".unpack(\"C0\").length"));
    try testing.expectEqual(Value.fromInt(0), try vm.evalString(mem, "\"\".unpack(\"C*\").length"));
}

test "String#unpack yields nil for a directive past the end" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A fixed count takes itself however little is there, so the short items are
    // nil rather than absent — CRuby's behaviour.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ a = "ab".unpack("N")
        \\ b = "ab".unpack("N2")
        \\ a.length.equal?(1) && a[0].nil? &&
        \\   b.length.equal?(2) && b[0].nil? && b[1].nil?
    ));
}

test "unpack raises ArgumentError for an unknown directive, NotImplementedError for a missing one" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    vm.setRelaxed();

    const tilde = try vm.expectRaises(mem, vm.eArgumentError(), "\"abc\".unpack(\"~\")");
    try testing.expectEqualStrings("unknown unpack directive '~' in '~'", tilde.getMessage().?.slice());
    const p = try vm.expectRaises(mem, vm.eNotImplementedError(), "\"abc\".unpack(\"p\")");
    try testing.expectEqualStrings("unpack directive 'p' is not implemented", p.getMessage().?.slice());

    const bad = try vm.expectRaises(mem, vm.eTypeError(), "\"abc\".unpack(42)");
    try testing.expectEqualStrings("no implicit conversion of Integer into String", bad.getMessage().?.slice());
}

test "pack and unpack round-trip integers of every width, order and sign" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\[[1, -1, 258].pack("cCn").bytes, [1, 2].pack("s<s>").bytes,
        \\ [-1].pack("Q").unpack("Q"), [-1].pack("q").unpack("q"), [2**64 + 5].pack("Q").unpack("Q"),
        \\ "\xff\xfe".unpack("s<"), "\xff\xff\xff\xff".unpack("lL"), [3.7, -3.7].pack("cc").unpack("cc"),
        \\ [1, 2].pack("C # a comment\nC").bytes].inspect
    );
    try testing.expectEqualStrings(
        "[[1, 255, 1, 2], [1, 0, 0, 2], [18446744073709551615], [-1], [5], [-257], [-1, nil], [3, -3], [1, 2]]",
        v.cast(RString).slice(),
    );
}

test "pack and unpack floats in either byte order" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\x = 1.23
        \\[[x, x * 2].pack("E*").unpack("E*") == [x, x * 2], [1.5].pack("e").unpack("e"),
        \\ [1.5].pack("g").bytes, [2.5].pack("G").unpack1("G"), [2].pack("d").unpack("d")].inspect
    );
    try testing.expectEqualStrings("[true, [1.5], [63, 192, 0, 0], 2.5, [2.0]]", v.cast(RString).slice());
}

test "pack pads strings and x, and unpack trims them by directive" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\[["ab", "cd", "ef"].pack("a4A4Z*"), ["abc"].pack("a"), [1, 2].pack("CxC").bytes,
        \\ "ab\0\0cd  ef\0gh".unpack("a4A4Z*a*"), "ab\0cd".unpack("Z5"), "\x01\x00\x02".unpack("CxC"),
        \\ [1].pack("C").encoding, [].pack("").encoding].inspect
    );
    try testing.expectEqualStrings(
        \\["ab\x00\x00cd  ef\x00", "a", [1, 0, 2], ["ab\x00\x00", "cd", "ef", "gh"], ["ab"], [1, 2], #<Encoding:BINARY (ASCII-8BIT)>, #<Encoding:UTF-8>]
    , v.cast(RString).slice());
}

test "pack appends to a buffer, keeping its encoding" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\b = +"x"
        \\back = [4.56].pack("E", buffer: b)
        \\[back.equal?(b), b.bytesize, b.encoding, b.byteslice(1, 8).unpack1("E")].inspect
    );
    try testing.expectEqualStrings("[true, 9, #<Encoding:UTF-8>, 4.56]", v.cast(RString).slice());
}

test "pack raises on a bad directive, a missing item, or an item of the wrong kind" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\b = +""
        \\[[[1], "y"], [[1], "C!"], [[], "C"], [[1], "s<>"], [[nil], "C"], [["x"], "C"], [[nil], "E"],
        \\ [[1], "a"], [[b], "a"]].map do |a, f|
        \\  a.pack(f, buffer: b)
        \\rescue => e
        \\  [e.class, e.message]
        \\end.inspect
    );
    try testing.expectEqualStrings(
        \\[[ArgumentError, "unknown pack directive 'y' in 'y'"], [ArgumentError, "'!' allowed only after types sSiIlLqQjJ"], [ArgumentError, "too few arguments"], [RangeError, "Can't use both '<' and '>'"], [TypeError, "no implicit conversion of nil into Integer"], [TypeError, "no implicit conversion of String into Integer"], [TypeError, "can't convert nil into Float"], [TypeError, "no implicit conversion of Integer into String"], [ArgumentError, "cannot pack buffer object into itself"]]
    , v.cast(RString).slice());
}

test "pack encodes bits, hex, base64, uuencode, quoted-printable, varints and moves" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\[[["1010", "a1"], "B*H*"], [["hello"], "m"], [["hello"], "u"], [["a=\tb \n"], "M"],
        \\ [[128, -64, 2**64], "wrR"], [[0x3042], "U"], [[1, 2, 3], "CCX2C@5"]].map do |a, f|
        \\  a.pack(f)
        \\end.inspect
    );
    try testing.expectEqualStrings(
        \\["\xA0\xA1", "aGVsbG8=\n", "%:&5L;&\\`\n", "a=3D\tb =\n\n", "\x81\x00\xC0\x7F\x80\x80\x80\x80\x80\x80\x80\x80\x80\x02", "あ", "\x03\x00\x00\x00\x00"]
    , v.cast(RString).slice());

    // `@` is absolute in the buffer, so it cuts what was there.
    const at = try vm.evalString(mem, "[1].pack(\"@2C\", buffer: +\"abcd\").inspect");
    try testing.expectEqualStrings("\"ab\\u0001\"", at.cast(RString).slice());
}

test "String#unpack decodes the string, encoding and moving directives" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const cases = [_]struct { src: [:0]const u8, want: []const u8 }{
        .{ .src = "\"abc\".unpack(\"CC\", offset: -2).inspect", .want = "[98, 99]" },
        .{ .src = "\"abcdef\".unpack(\"C3X2C^@!4C\").inspect", .want = "[97, 98, 99, 98, 2, 101]" },
        .{ .src = "\"\\x01\\xa5\".b.unpack(\"B8h*\").inspect", .want = "[\"00000001\", \"5a\"]" },
        .{ .src = "\"aGVs\\nbG8=\".unpack1(\"m\")", .want = "hello" },
        .{ .src = "\"a=3Db\".unpack1(\"M\")", .want = "a=b" },
        .{ .src = "\"#86)C\\n\".unpack1(\"u\")", .want = "abc" },
        .{ .src = "\"\\u3042!\".unpack(\"U*\").inspect", .want = "[12354, 33]" },
        .{ .src = "\"\\x81\\x00\\x7f\\x80\\x01\".b.unpack(\"w2R*\").inspect", .want = "[128, 127, 128]" },
        .{ .src = "\"\\x40\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\x7f\".b.unpack(\"r*\").inspect", .want = "[-64, -1]" },
    };
    for (cases) |c| {
        try testing.expectEqualStrings(c.want, (try vm.evalString(mem, c.src)).cast(RString).slice());
    }
}
