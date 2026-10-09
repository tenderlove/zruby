//! `ZRuby::JSON`: JSON text to Ruby values and back, on Zig's `std.json`.
//!
//! Objects become Hashes with String keys, arrays Arrays, numbers Integers (Bignums
//! past a Fixnum) or Floats. Generating goes the other way, and also takes Symbols
//! (as strings) and Integer hash keys; anything else is a TypeError rather than a
//! `to_s` call, which keeps the walk free of Ruby calls and so of allocation.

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

/// `ZRuby::JSON.parse`'s Primitive (`args = { source, error_class }`).
pub fn primitiveParse(rt: *Runtime, source: Value, error_class: Value) Error!Value {
    if (!source.isString()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(source)});

    // Copied out: building the result allocates, which can move the String.
    const text = try rt.mem.dupe(u8, source.cast(RString).slice());
    defer rt.mem.free(text);

    var scanner = std.json.Scanner.initCompleteInput(rt.mem, text);
    defer scanner.deinit();

    const scope = rt.newScope();
    defer scope.release();
    // Held: every value built below allocates, which can move the class before a
    // parse error raises it.
    const err_class = scope.holdRef(error_class);
    // Open containers, innermost last. A String on top is an object key waiting for
    // its value; containers are only ever Hashes and Arrays.
    const stack = scope.hold(RArray, try RArray.init(rt, 8, rt.cArray));

    while (true) {
        const token = scanner.nextAlloc(rt.mem, .alloc_if_needed) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return rt.raisef(err_class.get(), "{s} at byte {d}", .{ @errorName(err), scanner.cursor }),
        };
        defer switch (token) {
            .allocated_string, .allocated_number => |bytes| rt.mem.free(bytes),
            else => {},
        };

        const value = switch (token) {
            // Allocated before `stack.ptr()` is read: the allocation can move it.
            .object_begin => {
                const h = try rt.newHash(0);
                try stack.ptr().push(rt, h);
                continue;
            },
            .array_begin => {
                const a = try RArray.init(rt, 0, rt.cArray);
                try stack.ptr().push(rt, a);
                continue;
            },
            .object_end, .array_end => stack.ptr().pop(),
            .true => Value.qtrue,
            .false => Value.qfalse,
            .null => Value.qnil,
            .string, .allocated_string => |bytes| try rt.newString(bytes),
            .number, .allocated_number => |bytes| try number(rt, err_class.get(), bytes),
            .end_of_document => unreachable, // the last value returns below
            else => unreachable, // partial tokens only come from streaming input
        };

        if (stack.ptr().len() == 0) return value;
        try add(rt, stack.ptr(), value);
    }
}

/// Put a finished value into the innermost open container.
fn add(rt: *Runtime, stack: *const RArray, value: Value) Error!void {
    const top = try stack.get(-1);
    if (top.isArray()) return top.cast(RArray).push(rt, value);
    if (top.isHash()) {
        // A key: park it on the stack until its value arrives.
        return stack.push(rt, value);
    }
    const key = stack.pop();
    _ = try RHash.hashAset(rt, try stack.get(-1), key, value);
}

fn number(rt: *Runtime, error_class: Value, bytes: []const u8) Error!Value {
    if (std.mem.indexOfAny(u8, bytes, ".eE") == null) {
        if (std.fmt.parseInt(i128, bytes, 10)) |n| return RNumeric.boxInt(rt, n) else |_| {}
    }
    const d = std.fmt.parseFloat(f64, bytes) catch return rt.raisef(error_class, "bad number {s}", .{bytes});
    return RNumeric.newFloat(d);
}

/// `ZRuby::JSON.generate`'s Primitive (`args = { value }`).
pub fn primitiveGenerate(rt: *Runtime, value: Value) Error!Value {
    var out: std.Io.Writer.Allocating = .init(rt.mem);
    defer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    var problem: ?Value = null;
    write(rt, &jw, value, 0, &problem) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        error.Unsupported => {
            const bad = problem.?;
            return rt.raisef(rt.eTypeError, "{s} is not valid JSON", .{rt.nameOfClassOf(bad)});
        },
        error.TooDeep => return rt.raiseWith(rt.eArgumentError, "nesting too deep (a cycle?)"),
    };
    return rt.newString(out.written());
}

const max_depth = 1000;

const WriteError = std.Io.Writer.Error || error{ Unsupported, TooDeep };

fn write(rt: *Runtime, jw: *std.json.Stringify, v: Value, depth: usize, problem: *?Value) WriteError!void {
    if (depth > max_depth) return error.TooDeep;
    if (v.isNil()) return jw.write(null);
    if (v.isTrue()) return jw.write(true);
    if (v.isFalse()) return jw.write(false);
    if (v.isFixnum()) return jw.write(v.toInt());
    if (v.isFlonum()) {
        var buf: [66]u8 = undefined;
        return jw.print("{s}", .{RNumeric.formatFloat(&buf, v.flonumToDouble())});
    }
    if (v.isSymbol()) return jw.write(rt.id2name(v.toSymbolId()));
    if (v.isString()) return jw.write(v.cast(RString).slice());
    if (v.isBignum()) {
        var digits: std.ArrayList(u8) = .empty;
        defer digits.deinit(rt.mem);
        if (v.cast(bignum.RBignum).isNegative()) digits.append(rt.mem, '-') catch return error.WriteFailed;
        bignum.appendMagnitude(rt.mem, &digits, v, 10, .lower) catch return error.WriteFailed;
        return jw.print("{s}", .{digits.items});
    }
    if (v.isArray()) {
        try jw.beginArray();
        for (v.cast(RArray).slice()) |elem| try write(rt, jw, elem, depth + 1, problem);
        return jw.endArray();
    }
    if (v.isHash()) {
        try jw.beginObject();
        var it = v.cast(RHash).iterator();
        while (it.next() catch return error.Unsupported) |pair| {
            try writeKey(rt, jw, pair.key, problem);
            try write(rt, jw, pair.value, depth + 1, problem);
        }
        return jw.endObject();
    }
    problem.* = v;
    return error.Unsupported;
}

fn writeKey(rt: *Runtime, jw: *std.json.Stringify, k: Value, problem: *?Value) WriteError!void {
    if (k.isString()) return jw.objectField(k.cast(RString).slice());
    if (k.isSymbol()) return jw.objectField(rt.id2name(k.toSymbolId()));
    if (k.isFixnum()) {
        var buf: [24]u8 = undefined;
        return jw.objectField(std.fmt.bufPrint(&buf, "{d}", .{k.toInt()}) catch unreachable);
    }
    problem.* = k;
    return error.Unsupported;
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

    try testing.expectEqual(Value.qtrue, try proc.evalString(mem,
        \\begin
        \\  ZRuby::JSON.generate([Object.new])
        \\  false
        \\rescue TypeError
        \\  true
        \\end
    ));
}
