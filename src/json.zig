//! `ZRuby::JSON`'s native half: a parser on Zig's `std.json`, and a generator for
//! trees made only of core values.
//!
//! The generator is a fast path. It walks without calling Ruby, so nothing can
//! allocate (and move) the tree under it, and it answers nil for anything that needs
//! a Ruby call or raises: an object with `to_json`, a subclass, a Symbol, an invalid
//! String, NaN, a nesting limit. `ZRuby::JSON::State` then generates the whole value
//! again in Ruby, which is where those cases are handled.

const std = @import("std");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RString = @import("string.zig").RString;
const RArray = @import("array.zig").RArray;
const RHash = @import("hash.zig").RHash;
const RNumeric = @import("numeric.zig").RNumeric;
const bignum = @import("bignum.zig");
const object = @import("object.zig");

const parse_symbolize_names = 1;
const parse_freeze = 2;
const parse_allow_duplicate_key = 4;

/// `Primitive.rb_zruby_json_parse(source, error_class, nesting_error_class, flags, max_nesting)`.
/// `max_nesting` 0 is unlimited, and a negative one rejects any container.
pub fn primitiveParse(rt: *Runtime, source: Value, error_class: Value, nesting_class: Value, flags_v: Value, max_nesting_v: Value) Error!Value {
    if (!source.isString()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(source)});
    const flags = flags_v.toInt();
    const max_nesting = max_nesting_v.toInt();

    // Copied out: building the result allocates, which can move the String.
    const text = try rt.mem.dupe(u8, source.cast(RString).slice());
    defer rt.mem.free(text);

    var scanner = std.json.Scanner.initCompleteInput(rt.mem, text);
    defer scanner.deinit();

    const scope = rt.newScope();
    defer scope.release();
    // Held: every value built below allocates, which can move the classes before a
    // parse error raises one.
    const err_class = scope.holdRef(error_class);
    const nest_class = scope.holdRef(nesting_class);
    // Open containers, innermost last. A key on top is waiting for its value;
    // containers are only ever Hashes and Arrays.
    const stack = scope.hold(RArray, try RArray.init(rt, 8, rt.cArray));
    // A container just closed, held while freezing it allocates.
    const done = scope.holdRef(Value.qnil);
    var depth: i64 = 0;

    while (true) {
        const token = scanner.nextAlloc(rt.mem, .alloc_if_needed) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                const line, const column = position(text, scanner.cursor);
                const what = if (err == error.UnexpectedEndOfInput) "unexpected end of input" else "unexpected token";
                return rt.raisef(err_class.get(), "{s} at line {d} column {d}", .{ what, line, column });
            },
        };
        defer switch (token) {
            .allocated_string, .allocated_number => |bytes| rt.mem.free(bytes),
            else => {},
        };

        const value = switch (token) {
            .object_begin, .array_begin => {
                depth += 1;
                if (max_nesting != 0 and depth > max_nesting) {
                    return rt.raisef(nest_class.get(), "nesting of {d} is too deep", .{depth});
                }
                // Allocated before `stack.ptr()` is read: the allocation can move it.
                const container = if (token == .object_begin) try rt.newHash(0) else try RArray.init(rt, 0, rt.cArray);
                try stack.ptr().push(rt, container);
                continue;
            },
            .object_end, .array_end => blk: {
                depth -= 1;
                done.set(stack.ptr().pop());
                if (flags & parse_freeze != 0) try object.freeze(rt, done.get());
                break :blk done.get();
            },
            .true => Value.qtrue,
            .false => Value.qfalse,
            .null => Value.qnil,
            .string, .allocated_string => |bytes| blk: {
                const is_key = stack.ptr().len() > 0 and (try stack.ptr().get(-1)).isHash();
                if (is_key and flags & parse_symbolize_names != 0) break :blk Value.fromSymbolId(try rt.intern(bytes));
                if (flags & parse_freeze != 0) break :blk try rt.newFrozenString(bytes);
                break :blk try rt.newString(bytes);
            },
            .number, .allocated_number => |bytes| try number(rt, err_class.get(), bytes),
            .end_of_document => unreachable, // the last value returns below
            else => unreachable, // partial tokens only come from streaming input
        };

        if (stack.ptr().len() == 0) {
            // Anything but whitespace after the document is an error, not ignored.
            const rest = scanner.next() catch .object_begin;
            if (rest != .end_of_document) {
                const line, const column = position(text, scanner.cursor);
                return rt.raisef(err_class.get(), "unexpected token at end of stream at line {d} column {d}", .{ line, column });
            }
            return value;
        }
        try add(rt, stack.ptr(), value, flags & parse_allow_duplicate_key != 0, err_class);
    }
}

/// 1-based line and column of byte `at`.
fn position(text: []const u8, at: usize) struct { usize, usize } {
    const before = text[0..@min(at, text.len)];
    const line = std.mem.countScalar(u8, before, '\n') + 1;
    const line_start = if (std.mem.lastIndexOfScalar(u8, before, '\n')) |nl| nl + 1 else 0;
    return .{ line, before.len - line_start + 1 };
}

/// Put a finished value into the innermost open container.
fn add(rt: *Runtime, stack: *const RArray, value: Value, allow_duplicate: bool, err_class: anytype) Error!void {
    const top = try stack.get(-1);
    if (top.isArray()) return top.cast(RArray).push(rt, value);
    if (top.isHash()) {
        // A key: park it on the stack until its value arrives.
        return stack.push(rt, value);
    }
    // Held: storing a String key copies it, which can move both.
    const scope = rt.newScope();
    defer scope.release();
    const key = scope.holdRef(stack.pop());
    const hash = scope.hold(RHash, try stack.get(-1));
    const before = hash.ptr().size();
    _ = try RHash.hashAset(rt, hash.get(), key.get(), value);
    if (!allow_duplicate and hash.ptr().size() == before) {
        const k = key.get();
        const name = if (k.isSymbol()) rt.id2name(k.toSymbolId()) else k.cast(RString).slice();
        return rt.raisef(err_class.get(), "duplicate key \"{s}\"", .{name});
    }
}

fn number(rt: *Runtime, error_class: Value, bytes: []const u8) Error!Value {
    if (std.mem.indexOfAny(u8, bytes, ".eE") == null) {
        if (std.fmt.parseInt(i128, bytes, 10)) |n| return RNumeric.boxInt(rt, n) else |_| {}
        // Past an i128: JSON integers are plain decimal, so each byte is a digit.
        const negative = bytes[0] == '-';
        const digits = try rt.mem.dupe(u8, bytes[@intFromBool(negative)..]);
        defer rt.mem.free(digits);
        for (digits) |*c| c.* -= '0';
        var mag: std.ArrayList(bignum.Digit) = .empty;
        defer mag.deinit(rt.mem);
        try bignum.fromDigitValues(rt.mem, digits, 10, &mag);
        return bignum.RBignum.fromDigits(rt, mag.items, negative);
    }
    const d = std.fmt.parseFloat(f64, bytes) catch return rt.raisef(error_class, "bad number {s}", .{bytes});
    return RNumeric.newFloat(rt, d);
}

const gen_allow_nan = 1;
const gen_ascii_only = 2;
const gen_script_safe = 4;
const gen_strict = 8;

/// `State`'s settings, as `ZRuby::JSON::State#__config` lays them out.
const Config = struct {
    indent: []const u8,
    space: []const u8,
    space_before: []const u8,
    object_nl: []const u8,
    array_nl: []const u8,
    flags: i64,
    max_nesting: i64,
};

/// Nesting past this hands the value to the Ruby generator rather than risk the
/// native stack on a cycle when `max_nesting` is off.
const native_depth_limit = 1000;

const Fallback = error{Fallback} || std.mem.Allocator.Error;

/// `Primitive.rb_zruby_json_generate(value, config, depth)`: the JSON text, or nil
/// when the Ruby generator has to take over. `config` is
/// `[indent, space, space_before, object_nl, array_nl, flags, max_nesting]`.
pub fn primitiveGenerate(rt: *Runtime, value: Value, config_v: Value, depth_v: Value) Error!Value {
    var strings: [5][]const u8 = undefined;
    const cfg_ary = config_v.cast(RArray);
    for (&strings, 0..) |*s, i| {
        const v = try cfg_ary.get(@intCast(i));
        s.* = if (v.isString()) v.cast(RString).slice() else "";
    }
    const config: Config = .{
        .indent = strings[0],
        .space = strings[1],
        .space_before = strings[2],
        .object_nl = strings[3],
        .array_nl = strings[4],
        .flags = (try cfg_ary.get(5)).toInt(),
        .max_nesting = (try cfg_ary.get(6)).toInt(),
    };

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(rt.mem);
    write(rt.mem, &out, rt, &config, value, @intCast(depth_v.toInt())) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Fallback => return Value.qnil,
    };
    // The config Strings were read in place; nothing allocated on the Ruby heap
    // until here.
    return rt.newString(out.items);
}

fn write(mem: std.mem.Allocator, out: *std.ArrayList(u8), rt: *Runtime, cfg: *const Config, v: Value, depth: usize) Fallback!void {
    if (v.isNil()) return out.appendSlice(mem, "null");
    if (v.isTrue()) return out.appendSlice(mem, "true");
    if (v.isFalse()) return out.appendSlice(mem, "false");
    if (v.isFixnum()) return out.print(mem, "{d}", .{v.toInt()});
    if (v.isFloat()) {
        if (v.isHeapObject() and v.header().class != rt.cFloat) return error.Fallback;
        const d = v.floatValue();
        if (std.math.isNan(d) or std.math.isInf(d)) return error.Fallback;
        var buf: [32]u8 = undefined;
        return out.appendSlice(mem, formatFloat(&buf, d));
    }
    if (v.isBignum()) {
        if (v.cast(bignum.RBignum).isNegative()) try out.append(mem, '-');
        return bignum.appendMagnitude(mem, out, v, 10, .lower);
    }
    if (v.isSymbol()) {
        if (cfg.flags & gen_strict == 0) return error.Fallback;
        return writeString(mem, out, rt.id2name(v.toSymbolId()), cfg.flags);
    }
    if (!v.isHeapObject()) return error.Fallback;
    if (v.isString()) {
        if (v.header().class != rt.cString) return error.Fallback;
        return writeString(mem, out, try validString(v), cfg.flags);
    }
    if (v.isArray()) {
        if (v.header().class != rt.cArray) return error.Fallback;
        const inner = try enter(cfg, depth);
        const items = v.cast(RArray).slice();
        if (items.len == 0) return out.appendSlice(mem, "[]");
        try out.append(mem, '[');
        try out.appendSlice(mem, cfg.array_nl);
        for (items, 0..) |elem, i| {
            if (i > 0) {
                try out.append(mem, ',');
                try out.appendSlice(mem, cfg.array_nl);
            }
            try repeat(mem, out, cfg.indent, inner);
            try write(mem, out, rt, cfg, elem, inner);
        }
        if (cfg.array_nl.len > 0) {
            try out.appendSlice(mem, cfg.array_nl);
            try repeat(mem, out, cfg.indent, depth);
        }
        return out.append(mem, ']');
    }
    if (v.isHash()) {
        if (v.header().class != rt.cHash) return error.Fallback;
        const inner = try enter(cfg, depth);
        if (v.cast(RHash).size() == 0) return out.appendSlice(mem, "{}");
        try out.append(mem, '{');
        var it = v.cast(RHash).iterator();
        var first = true;
        var key_kind: ?enum { string, symbol } = null;
        while (it.next() catch return error.Fallback) |pair| {
            if (!first) try out.append(mem, ',');
            first = false;
            try out.appendSlice(mem, cfg.object_nl);
            try repeat(mem, out, cfg.indent, inner);

            // Mixed key types, or any key that isn't a String or Symbol, may name one
            // key twice (`"1"` and `1`); that check is the Ruby generator's.
            const kind: @TypeOf(key_kind.?) = if (pair.key.isSymbol()) .symbol else if (pair.key.isString()) .string else return error.Fallback;
            if (key_kind) |k| {
                if (k != kind) return error.Fallback;
            } else key_kind = kind;
            try writeKey(mem, out, rt, cfg, pair.key);

            try out.appendSlice(mem, cfg.space_before);
            try out.append(mem, ':');
            try out.appendSlice(mem, cfg.space);
            try write(mem, out, rt, cfg, pair.value, inner);
        }
        if (cfg.object_nl.len > 0) {
            try out.appendSlice(mem, cfg.object_nl);
            try repeat(mem, out, cfg.indent, depth);
        }
        return out.append(mem, '}');
    }
    return error.Fallback;
}

fn enter(cfg: *const Config, depth: usize) Fallback!usize {
    if (cfg.max_nesting != 0 and @as(i64, @intCast(depth)) >= cfg.max_nesting) return error.Fallback;
    if (depth >= native_depth_limit) return error.Fallback;
    return depth + 1;
}

/// A String or Symbol key.
fn writeKey(mem: std.mem.Allocator, out: *std.ArrayList(u8), rt: *Runtime, cfg: *const Config, k: Value) Fallback!void {
    if (k.isSymbol()) return writeString(mem, out, rt.id2name(k.toSymbolId()), cfg.flags);
    if (k.header().class != rt.cString) return error.Fallback;
    return writeString(mem, out, try validString(k), cfg.flags);
}

fn validString(v: Value) Fallback![]const u8 {
    const enc = v.encodingIndex();
    const cr = v.coderange();
    if (cr == .seven_bit) return v.cast(RString).slice();
    if (cr == .broken or enc != .utf_8) return error.Fallback;
    return v.cast(RString).slice();
}

fn repeat(mem: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8, n: usize) !void {
    if (s.len == 0) return;
    for (0..n) |_| try out.appendSlice(mem, s);
}

/// `bytes` as a quoted JSON string. `bytes` is valid UTF-8.
fn writeString(mem: std.mem.Allocator, out: *std.ArrayList(u8), bytes: []const u8, flags: i64) !void {
    const ascii_only = flags & gen_ascii_only != 0;
    const script_safe = flags & gen_script_safe != 0;
    try out.append(mem, '"');
    var i: usize = 0;
    var start: usize = 0;
    while (i < bytes.len) {
        const b = bytes[i];
        if (b < 0x80) {
            const esc: ?[]const u8 = switch (b) {
                '"' => "\\\"",
                '\\' => "\\\\",
                '\n' => "\\n",
                '\r' => "\\r",
                '\t' => "\\t",
                0x08 => "\\b",
                0x0c => "\\f",
                '/' => if (script_safe) "\\/" else null,
                else => null,
            };
            if (esc != null or b < 0x20) {
                try out.appendSlice(mem, bytes[start..i]);
                if (esc) |e| try out.appendSlice(mem, e) else try out.print(mem, "\\u{x:0>4}", .{b});
                start = i + 1;
            }
            i += 1;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(b) catch unreachable;
        const cp = std.unicode.utf8Decode(bytes[i..][0..len]) catch unreachable;
        if (ascii_only or (script_safe and (cp == 0x2028 or cp == 0x2029))) {
            try out.appendSlice(mem, bytes[start..i]);
            if (cp >= 0x10000) {
                const c = cp - 0x10000;
                try out.print(mem, "\\u{x:0>4}\\u{x:0>4}", .{ 0xd800 + (c >> 10), 0xdc00 + (c & 0x3ff) });
            } else {
                try out.print(mem, "\\u{x:0>4}", .{cp});
            }
            start = i + len;
        }
        i += len;
    }
    try out.appendSlice(mem, bytes[start..]);
    try out.append(mem, '"');
}

/// `Primitive.rb_zruby_json_escape(string, flags)`: `string` quoted and escaped,
/// or nil when it isn't valid UTF-8 (or ASCII).
pub fn primitiveEscape(rt: *Runtime, str: Value, flags: Value) Error!Value {
    if (!str.isString()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(str)});
    const bytes = validString(str) catch return Value.qnil;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(rt.mem);
    try writeString(rt.mem, &out, bytes, flags.toInt());
    return rt.newString(out.items);
}

/// `Primitive.rb_zruby_json_float(float)`: a finite Float as JSON writes it.
pub fn primitiveFloat(rt: *Runtime, f: Value) Error!Value {
    var buf: [32]u8 = undefined;
    return rt.newString(formatFloat(&buf, f.floatValue()));
}

/// The shortest round-tripping digits, laid out as the json gem's `fpconv` does:
/// plain decimals for moderate exponents, `1.5e+20` style past them.
fn formatFloat(buf: *[32]u8, d: f64) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    if (std.math.signbit(d)) w.writeByte('-') catch unreachable;
    if (d == 0) {
        w.writeAll("0.0") catch unreachable;
        return w.buffered();
    }

    var sci_buf: [40]u8 = undefined;
    const sci = std.fmt.bufPrint(&sci_buf, "{e}", .{@abs(d)}) catch unreachable;
    const e_at = std.mem.indexOfScalar(u8, sci, 'e').?;
    var digit_buf: [20]u8 = undefined;
    var n: usize = 0;
    for (sci[0..e_at]) |ch| if (ch != '.') {
        digit_buf[n] = ch;
        n += 1;
    };
    while (n > 1 and digit_buf[n - 1] == '0') n -= 1;
    const digits = digit_buf[0..n];
    const exp10 = std.fmt.parseInt(i32, sci[e_at + 1 ..], 10) catch unreachable;
    // `fpconv`'s K: the value is `digits * 10^k`.
    const k: i32 = exp10 - @as(i32, @intCast(n)) + 1;
    const exp: u32 = @abs(k + @as(i32, @intCast(n)) - 1);

    if (k >= 0 and exp < 15) {
        w.writeAll(digits) catch unreachable;
        w.splatByteAll('0', @intCast(k)) catch unreachable;
        w.writeAll(".0") catch unreachable;
    } else if (k < 0 and (k > -7 or exp < 10)) {
        const offset: i32 = @as(i32, @intCast(n)) + k;
        if (offset <= 0) {
            w.writeAll("0.") catch unreachable;
            w.splatByteAll('0', @intCast(-offset)) catch unreachable;
            w.writeAll(digits) catch unreachable;
        } else {
            const at: usize = @intCast(offset);
            w.print("{s}.{s}", .{ digits[0..at], digits[at..] }) catch unreachable;
        }
    } else {
        w.writeByte(digits[0]) catch unreachable;
        if (n > 1) w.print(".{s}", .{digits[1..]}) catch unreachable;
        w.print("e{c}{d}", .{ @as(u8, if (k + @as(i32, @intCast(n)) - 1 < 0) '-' else '+'), exp }) catch unreachable;
    }
    return w.buffered();
}

const testing = std.testing;
const Process = @import("process.zig").Process;

test "ZRuby::JSON.parse builds Hashes, Arrays and scalars" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    try testing.expectEqual(Value.qtrue, try proc.evalString(mem,
        \\h = ZRuby::JSON.parse('{"a": [1, -2.5, "x\n", true, false, null, {"b": {}}], "big": 123456789012345678901234567890}')
        \\a = h["a"]
        \\a[0] == 1 && a[1] == -2.5 && a[2] == "x\n" && a[3] == true && a[4] == false &&
        \\  a[5].nil? && a[6]["b"].size == 0 && h["big"] == 123456789012345678901234567890 && h.size == 2
    ));
    try testing.expectEqual(Value.qtrue, try proc.evalString(mem,
        \\begin
        \\  ZRuby::JSON.parse("[1,")
        \\  false
        \\rescue ZRuby::JSON::ParserError
        \\  true
        \\end
    ));
}

test "ZRuby::JSON.parse takes symbolize_names, freeze and max_nesting" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    const v = try proc.evalString(mem,
        \\a = ZRuby::JSON.parse('{"a": ["x"]}', symbolize_names: true)
        \\f = ZRuby::JSON.parse('{"a": ["x"]}', freeze: true)
        \\deep = begin; ZRuby::JSON.parse("[[[1]]]", max_nesting: 2); rescue ZRuby::JSON::NestingError => e; e.message; end
        \\dup = begin; ZRuby::JSON.parse('{"a":1,"a":2}'); rescue ZRuby::JSON::ParserError => e; e.message; end
        \\[a, f.frozen?, f["a"].frozen?, f["a"][0].frozen?, deep, dup].inspect
    );
    try testing.expectEqualStrings(
        \\[{a: ["x"]}, true, true, true, "nesting of 3 is too deep", "duplicate key \"a\""]
    , v.cast(RString).slice());
}

test "ZRuby::JSON.generate round-trips what parse builds" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    const text =
        \\{"k":[1,{"z":null,"q":"a\"b\n"}],"e":[],"f":-0.5,"big":-1180591620717411303424}
    ;
    const out = try proc.evalString(mem, "ZRuby::JSON.generate(ZRuby::JSON.parse('" ++ text ++ "'))");
    try testing.expectEqualStrings(text, out.cast(RString).slice());

    const keys = try proc.evalString(mem, "ZRuby::JSON.generate({ a: :b, 1 => [nil, true] })");
    try testing.expectEqualStrings(
        \\{"a":"b","1":[null,true]}
    , keys.cast(RString).slice());
}

test "ZRuby::JSON writes Floats the way the json gem does" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    const v = try proc.evalString(mem, "ZRuby::JSON.generate([0.0, -0.0, 100.0, 1e15, 1e20, 1.5e-9, 1e-10, 123456.789, 5e-324, 1.7976931348623157e308])");
    try testing.expectEqualStrings("[0.0,-0.0,100.0,1e+15,1e+20,0.0000000015,1e-10,123456.789,5e-324,1.7976931348623157e+308]", v.cast(RString).slice());
}

test "ZRuby::JSON.generate calls to_json on other objects and pretty-prints" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    const v = try proc.evalString(mem,
        \\o = Object.new
        \\def o.to_json(*) = '"custom"'
        \\p = Object.new
        \\def p.to_s = "plain"
        \\[ZRuby::JSON.generate([o, p, :sym]), ZRuby::JSON.pretty_generate({"a" => [1, {}], "b" => []})].inspect
    );
    try testing.expectEqualStrings(
        \\["[\"custom\",\"plain\",\"sym\"]", "{\n  \"a\": [\n    1,\n    {}\n  ],\n  \"b\": []\n}"]
    , v.cast(RString).slice());
}

test "ZRuby::JSON rejects every container under a negative max_nesting" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    const v = try proc.evalString(mem,
        \\parse = begin; ZRuby::JSON.parse("[1]", max_nesting: -1); rescue ZRuby::JSON::NestingError => e; e.message; end
        \\gen = begin; ZRuby::JSON.generate([1], max_nesting: -1); rescue ZRuby::JSON::NestingError => e; e.message[/\A[^.]*/]; end
        \\[parse, gen, ZRuby::JSON.parse("1", max_nesting: -1), ZRuby::JSON.generate(1, max_nesting: -1)].inspect
    );
    try testing.expectEqualStrings(
        \\["nesting of 1 is too deep", "nesting of 1 is too deep", 1, "1"]
    , v.cast(RString).slice());
}

test "ZRuby::JSON.generate raises on keys that convert to the same name" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    const v = try proc.evalString(mem,
        \\[{"1" => 1, 1 => 2}, {nil => 1, "" => 2}, {1 => 1, 2 => 2}].map do |h|
        \\  ZRuby::JSON.generate(h)
        \\rescue ZRuby::JSON::GeneratorError => e
        \\  e.message
        \\end.inspect
    );
    try testing.expectEqualStrings(
        \\["detected duplicate key \"1\" in {\"1\" => 1, 1 => 2}", "detected duplicate key \"\" in {nil => 1, \"\" => 2}", "{\"1\":1,\"2\":2}"]
    , v.cast(RString).slice());
}

test "ZRuby::JSON::Coder rejects core subclasses and leaves on_load to parsing" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    const v = try proc.evalString(mem,
        \\calls = 0
        \\coder = ZRuby::JSON::Coder.new(on_load: ->(x) { calls += 1; x })
        \\built = calls
        \\sub = begin; coder.dump(Class.new(String).new("x")); rescue ZRuby::JSON::GeneratorError => e; e.message.end_with?("not allowed in JSON"); end
        \\coder.load("[1]")
        \\[built, sub, calls].inspect
    );
    try testing.expectEqualStrings("[0, true, 2]", v.cast(RString).slice());
}

test "ZRuby::JSON.parse keeps freeze: when on_load rebuilds the tree" {
    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    const v = try proc.evalString(mem,
        \\h = ZRuby::JSON.parse('{"a":[1]}', freeze: true, on_load: ->(x) { x })
        \\[h.frozen?, h["a"].frozen?, ZRuby::JSON::State.new(ZRuby::JSON::State.new.to_h).max_nesting].inspect
    );
    try testing.expectEqualStrings("[true, true, 100]", v.cast(RString).slice());
}
