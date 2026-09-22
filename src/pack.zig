const std = @import("std");
const Value = @import("value.zig").Value;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const RString = @import("string.zig").RString;
const RArray = @import("array.zig").RArray;

pub fn initialize(rt: *Runtime) !void {
    try rt.defineMethod(rt.cString, "unpack", strUnpack);
}

/// One `unpack` directive: the letter and how many items it asks for.
const Directive = struct {
    code: u8,
    count: union(enum) { star, fixed: usize },

    /// Bytes per item. Only the fixed-width integer directives exist here.
    fn width(self: Directive) usize {
        return switch (self.code) {
            'N', 'V' => 4,
            'n', 'v' => 2,
            else => 1, // 'C'
        };
    }

    /// The item at `bytes[off..]`, read in this directive's width and order.
    fn read(self: Directive, bytes: []const u8, off: usize) i64 {
        return switch (self.code) {
            'N' => std.mem.readInt(u32, bytes[off..][0..4], .big),
            'V' => std.mem.readInt(u32, bytes[off..][0..4], .little),
            'n' => std.mem.readInt(u16, bytes[off..][0..2], .big),
            'v' => std.mem.readInt(u16, bytes[off..][0..2], .little),
            else => bytes[off], // 'C'
        };
    }
};

/// The next directive in `tmpl` from `i`, or null at the end. Whitespace between
/// directives is skipped, as CRuby's `pack.c` does.
fn nextDirective(rt: *Runtime, tmpl: []const u8, i: *usize) Error!?Directive {
    while (i.* < tmpl.len and std.ascii.isWhitespace(tmpl[i.*])) i.* += 1;
    if (i.* >= tmpl.len) return null;

    const code = tmpl[i.*];
    i.* += 1;
    switch (code) {
        'N', 'n', 'V', 'v', 'C' => {},
        // Everything else in CRuby's template language, and everything that is
        // not in it, lands here together — deliberately: the directives above
        // are the set ZRuby implements, not the set Ruby has.
        else => return rt.raisef(rt.eNotImplementedError, "unpack directive '{c}' is not implemented", .{code}),
    }

    if (i.* < tmpl.len and tmpl[i.*] == '*') {
        i.* += 1;
        return .{ .code = code, .count = .star };
    }
    var n: usize = 0;
    var any = false;
    while (i.* < tmpl.len and std.ascii.isDigit(tmpl[i.*])) : (i.* += 1) {
        n = n * 10 + (tmpl[i.*] - '0');
        any = true;
    }
    return .{ .code = code, .count = .{ .fixed = if (any) n else 1 } };
}

fn unpackLength(rt: *Runtime, len: usize, tmpl: []const u8) Error!usize {
    var total: usize = 0;
    var off: usize = 0;
    var i: usize = 0;
    while (try nextDirective(rt, tmpl, &i)) |dir| {
        const w = dir.width();
        const items = switch (dir.count) {
            .star => (len -| off) / w,
            .fixed => |n| n,
        };
        total += items;
        off += items * w;
    }
    return total;
}

pub fn strUnpack(rt: *Runtime, recv: Value, fmt: Value) Error!Value {
    if (!fmt.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(fmt)});
    }

    const scope = rt.newScope();
    defer scope.release();
    const src = scope.hold(RString, recv);
    const tmpl = scope.hold(RString, fmt);

    const total = try unpackLength(rt, src.ptr().len, tmpl.ptr().slice());
    const arr = try RArray.init(rt, total, rt.cArray);

    // Re-derived after that allocation, and nothing below allocates, so the two
    // slices and the Array all stay put.
    const bytes = src.ptr().slice();
    const template = tmpl.ptr().slice();
    const out = arr.cast(RArray);

    var off: usize = 0;
    var i: usize = 0;
    while (try nextDirective(rt, template, &i)) |dir| {
        const w = dir.width();
        const items = switch (dir.count) {
            .star => (bytes.len -| off) / w,
            .fixed => |n| n,
        };
        for (0..items) |_| {
            if (off + w <= bytes.len) {
                out.pushPresized(rt.heap, Value.fromInt(dir.read(bytes, off)));
                off += w;
            } else {
                out.pushPresized(rt.heap, Value.qnil);
            }
        }
    }
    return arr;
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

test "String#unpack raises NotImplementedError for any other directive" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `Q` is a real Ruby directive and `~` is not; both are outside the set
    // implemented here, which is the distinction that matters to a caller.
    const q = try vm.expectRaises(mem, vm.eNotImplementedError(), "\"abc\".unpack(\"Q\")");
    try testing.expectEqualStrings("unpack directive 'Q' is not implemented", q.getMessage().?.slice());
    const tilde = try vm.expectRaises(mem, vm.eNotImplementedError(), "\"abc\".unpack(\"~\")");
    try testing.expectEqualStrings("unpack directive '~' is not implemented", tilde.getMessage().?.slice());

    const bad = try vm.expectRaises(mem, vm.eTypeError(), "\"abc\".unpack(42)");
    try testing.expectEqualStrings("no implicit conversion of Integer into String", bad.getMessage().?.slice());
}
