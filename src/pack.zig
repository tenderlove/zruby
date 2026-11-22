const std = @import("std");
const builtin = @import("builtin");
const Value = @import("value.zig").Value;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const RString = @import("string.zig").RString;
const RArray = @import("array.zig").RArray;
const bignum = @import("bignum.zig");
const RBignum = bignum.RBignum;
const RNumeric = @import("numeric.zig").RNumeric;

pub fn initialize(rt: *Runtime) !void {
    try rt.defineFrozenMethod(rt.cString, "unpack", strUnpack);
}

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
        'U' => if (std.mem.eql(u8, mode, "pack"))
            .utf8
        else
            return rt.raisef(rt.eNotImplementedError, "{s} directive '{c}' is not implemented", .{ mode, code }),
        'w', 'm', 'M', 'u', 'B', 'b', 'H', 'h', 'p', 'P', '@', 'X' => {
            return rt.raisef(rt.eNotImplementedError, "{s} directive '{c}' is not implemented", .{ mode, code });
        },
        else => {
            if (std.ascii.isPrint(code)) {
                return rt.raisef(rt.eArgumentError, "unknown {s} directive '{c}' in '{s}'", .{ mode, code, tmpl });
            }
            return rt.raisef(rt.eArgumentError, "unknown {s} directive '\\x{x:0>2}' in '{s}'", .{ mode, code, tmpl });
        },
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
    return .{ .code = code, .count = .{ .fixed = if (any) n else 1 }, .kind = kind };
}

/// The low 64 bits of an Integer, two's complement, the way `pack` truncates.
fn intBits(rt: *Runtime, v: Value) Error!u64 {
    if (v.isFixnum()) return @bitCast(v.toInt());
    if (v.isBignum()) {
        const big = v.cast(RBignum);
        const low: u64 = if (big.digits().len > 0) big.digits()[0] else 0;
        return if (big.isNegative()) 0 -% low else low;
    }
    if (v.isFloat()) {
        const d = v.floatValue();
        if (std.math.isNan(d)) return rt.raiseWith(rt.eFloatDomainError, "NaN");
        if (std.math.isInf(d)) return rt.raiseWith(rt.eFloatDomainError, if (d < 0) "-Infinity" else "Infinity");
        const t = @trunc(d);
        if (@abs(t) < 0x1p63) return @bitCast(@as(i64, @intFromFloat(t)));
        return intBits(rt, try bignum.fromF64(rt, t));
    }
    const scope = rt.newScope();
    defer scope.release();
    const held = scope.holdRef(v);
    const id_to_int = try rt.intern("to_int");
    if (try @import("object.zig").RObject.respondTo(rt, held.get(), Value.fromSymbolId(id_to_int), true)) {
        const converted = try rt.dispatch(id_to_int, held.get(), &.{});
        if (converted.isFixnum()) return @bitCast(converted.toInt());
        if (converted.isBignum()) {
            const big = converted.cast(RBignum);
            const low: u64 = if (big.digits().len > 0) big.digits()[0] else 0;
            return if (big.isNegative()) 0 -% low else low;
        }
        return rt.raisef(rt.eTypeError, "can't convert {s} into Integer ({s}#to_int gives {s})", .{
            convName(rt, held.get()),
            convName(rt, held.get()),
            convName(rt, converted),
        });
    }
    return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{convName(rt, held.get())});
}

fn floatOf(rt: *Runtime, v: Value) Error!f64 {
    if (v.isFloat()) return v.floatValue();
    if (v.isFixnum()) return @floatFromInt(v.toInt());
    if (v.isBignum()) return bignum.toF64(v);
    return rt.raisef(rt.eTypeError, "can't convert {s} into Float", .{convName(rt, v)});
}

/// What a conversion error calls `v`: nil, true and false by name, else the class.
fn convName(rt: *Runtime, v: Value) []const u8 {
    if (v.isNil()) return "nil";
    if (v == Value.qtrue) return "true";
    if (v == Value.qfalse) return "false";
    return rt.nameOfClassOf(v);
}

fn putInt(out: *std.ArrayList(u8), mem: std.mem.Allocator, bits: u64, size: u8, endian: std.builtin.Endian) !void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, bits, endian);
    try out.appendSlice(mem, if (endian == .little) buf[0..size] else buf[8 - size ..]);
}

/// `Primitive.rb_ary_pack(ary, fmt, buffer)`: `Array#pack`. Appends to `buffer`
/// and returns it when one is given.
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

    // Built off the heap, so the bytes stay put while a Float-to-bignum conversion
    // allocates. Items are re-read from the held Array each time for the same reason.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(rt.mem);
    var idx: usize = 0;
    var any = false;
    var is_utf8 = false;
    var i: usize = 0;
    while (try nextDirective(rt, "pack", tmpl.ptr().slice(), &i)) |dir| {
        any = true;
        switch (dir.kind) {
            .nul => {
                const n = switch (dir.count) {
                    .star => 0,
                    .fixed => |n| n,
                };
                try out.appendNTimes(rt.mem, 0, n);
            },
            .str => {
                if (idx >= items.ptr().len()) return rt.raiseWith(rt.eArgumentError, "too few arguments");
                const from = items.ptr().slice()[idx];
                idx += 1;
                if (!from.isNil() and from == buf.get()) {
                    return rt.raiseWith(rt.eArgumentError, "cannot pack buffer object into itself");
                }
                const s_val = if (from.isNil()) Value.qnil else if (from.isString()) from else try @import("encoding.zig").REncoding.coerceToStr(rt, from);
                const bytes: []const u8 = if (s_val.isNil()) "" else s_val.cast(RString).slice();
                switch (dir.count) {
                    .star => {
                        try out.appendSlice(rt.mem, bytes);
                        if (dir.code == 'Z') try out.append(rt.mem, 0);
                    },
                    .fixed => |n| {
                        const take = @min(n, bytes.len);
                        try out.appendSlice(rt.mem, bytes[0..take]);
                        try out.appendNTimes(rt.mem, if (dir.code == 'A') ' ' else 0, n - take);
                    },
                }
            },
            .int, .float => {
                const n = switch (dir.count) {
                    .star => items.ptr().len() -| idx,
                    .fixed => |n| n,
                };
                for (0..n) |_| {
                    if (idx >= items.ptr().len()) return rt.raiseWith(rt.eArgumentError, "too few arguments");
                    const from = items.ptr().slice()[idx];
                    idx += 1;
                    switch (dir.kind) {
                        .int => |k| try putInt(&out, rt.mem, try intBits(rt, from), k.size, k.endian),
                        .float => |k| {
                            const d = try floatOf(rt, from);
                            const bits: u64 = if (k.size == 8) @bitCast(d) else @as(u32, @bitCast(@as(f32, @floatCast(d))));
                            try putInt(&out, rt.mem, bits, k.size, k.endian);
                        },
                        else => unreachable,
                    }
                }
            },
            .utf8 => {
                is_utf8 = true;
                const n = switch (dir.count) {
                    .star => items.ptr().len() -| idx,
                    .fixed => |n| n,
                };
                for (0..n) |_| {
                    if (idx >= items.ptr().len()) return rt.raiseWith(rt.eArgumentError, "too few arguments");
                    const from = items.ptr().slice()[idx];
                    idx += 1;
                    const bits = try intBits(rt, from);
                    const cp = std.math.cast(u21, @as(i64, @bitCast(bits))) orelse
                        return rt.raiseWith(rt.eRangeError, "pack(U): value out of range");
                    var ubuf: [4]u8 = undefined;
                    const ulen = std.unicode.utf8Encode(cp, &ubuf) catch
                        return rt.raiseWith(rt.eRangeError, "pack(U): value out of range");
                    try out.appendSlice(rt.mem, ubuf[0..ulen]);
                }
            },
        }
    }

    const enc: @import("encoding.zig").Index = if (any and !is_utf8) .ascii_8bit else .utf_8;
    if (buf.get().isNil()) {
        return RString.initIn(rt, out.items, rt.cString, enc);
    }
    try RString.appendRaw(rt, buf.get(), out.items);
    if (!any or is_utf8) buf.get().setEncodingIndex(enc);
    return buf.get();
}

/// How many values `tmpl` unpacks from `len` bytes, so the Array is sized once.
fn unpackLength(rt: *Runtime, len: usize, tmpl: []const u8) Error!usize {
    var total: usize = 0;
    var off: usize = 0;
    var i: usize = 0;
    while (try nextDirective(rt, "unpack", tmpl, &i)) |dir| {
        switch (dir.kind) {
            .nul => off += switch (dir.count) {
                .star => len -| off,
                .fixed => |n| n,
            },
            .str => {
                total += 1;
                off += switch (dir.count) {
                    .star => len -| off,
                    .fixed => |n| @min(n, len -| off),
                };
            },
            .int, .float => {
                const w: usize = switch (dir.kind) {
                    .int => |k| k.size,
                    .float => |k| k.size,
                    else => unreachable,
                };
                const n = switch (dir.count) {
                    .star => (len -| off) / w,
                    .fixed => |n| n,
                };
                total += n;
                off += @min(n, (len -| off) / w) * w;
            },
            .utf8 => unreachable,
        }
    }
    return total;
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

pub fn strUnpack(rt: *Runtime, recv: Value, fmt: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const src = scope.hold(RString, recv);
    const fmt_str = if (fmt.isString()) fmt else try @import("encoding.zig").REncoding.coerceToStr(rt, fmt);
    const tmpl = scope.hold(RString, fmt_str);

    const total = try unpackLength(rt, src.ptr().byteLen(), tmpl.ptr().slice());
    const arr = scope.hold(RArray, try RArray.init(rt, total, rt.cArray));

    // Floats, bignums and Strings allocate, so the source bytes, the template and
    // the Array are re-derived after every value made.
    var off: usize = 0;
    var i: usize = 0;
    while (try nextDirective(rt, "unpack", tmpl.ptr().slice(), &i)) |dir| {
        const len = src.ptr().byteLen();
        switch (dir.kind) {
            .nul => {
                const n = switch (dir.count) {
                    .star => len -| off,
                    .fixed => |n| n,
                };
                if (n > len -| off) return rt.raiseWith(rt.eArgumentError, "x outside of string");
                off += n;
            },
            .str => {
                const n = switch (dir.count) {
                    .star => len -| off,
                    .fixed => |n| @min(n, len -| off),
                };
                const field = src.ptr().slice()[off..][0..n];
                var keep = field.len;
                var advance = n;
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
                const v = try RString.substr(rt, src.get(), off, keep);
                v.setEncodingIndex(.ascii_8bit);
                v.setCoderange(.unknown);
                arr.ptr().pushPresized(rt.heap, v);
                off += advance;
            },
            .int, .float => {
                const w: u8 = switch (dir.kind) {
                    .int => |k| k.size,
                    .float => |k| k.size,
                    else => unreachable,
                };
                const n = switch (dir.count) {
                    .star => (len -| off) / w,
                    .fixed => |n| n,
                };
                for (0..n) |_| {
                    if (off + w > src.ptr().byteLen()) {
                        arr.ptr().pushPresized(rt.heap, Value.qnil);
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
                    arr.ptr().pushPresized(rt.heap, v);
                }
            },
            .utf8 => unreachable,
        }
    }
    return arr.get();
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
    vm.allowRedefinition();

    const tilde = try vm.expectRaises(mem, vm.eArgumentError(), "\"abc\".unpack(\"~\")");
    try testing.expectEqualStrings("unknown unpack directive '~' in '~'", tilde.getMessage().?.slice());
    const u = try vm.expectRaises(mem, vm.eNotImplementedError(), "\"abc\".unpack(\"U\")");
    try testing.expectEqualStrings("unpack directive 'U' is not implemented", u.getMessage().?.slice());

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
