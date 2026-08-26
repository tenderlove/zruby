const std = @import("std");
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const encoding = @import("encoding.zig");
const ObjectHeader = object.ObjectHeader;
const Gc = @import("gc.zig").Gc;
const Heap = @import("heap.zig").Heap;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;

pub const RString = struct {
    header: ObjectHeader,
    capa: usize,
    len: usize,

    fn stringAlloc(rt: *Runtime, class: Value) Error!Value {
        return RString.init(&rt.heap, "", class);
    }

    fn strHash(_: *Runtime, recv: Value) Error!Value {
        return object.hashToFixnum(object.stringHash(recv.cast(RString).slice()));
    }

    /// `String#eql?`, and `String#==`
    fn strEql(_: *Runtime, recv: Value, other: Value) Error!Value {
        if (!other.isString()) return Value.qfalse;
        const l = recv.cast(RString).slice();
        const r = other.cast(RString).slice();
        return if (std.mem.eql(u8, l, r)) Value.qtrue else Value.qfalse;
    }

    /// `String#+` — a new string with `other`'s bytes appended. The operand must
    /// be a String.
    fn strPlus(rt: *Runtime, recv: Value, other: Value) Error!Value {
        if (!other.isString()) {
            return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(other)});
        }
        return concat(rt, recv, other);
    }

    pub fn concat(rt: *Runtime, recv: Value, other: Value) Error!Value {
        // Callers check: `String#+` raises TypeError, `concatstring`'s operands come
        // from literals and `anytostring`. Nothing here can raise, only fail to allocate.
        std.debug.assert(recv.isString() and other.isString());

        const scope = rt.heap.scope();
        defer scope.release();
        // Held across the allocation below: `initSizedBuffer` can trigger a
        // compacting collection that relocates the operands, which would dangle
        // any byte pointer taken beforehand. Same reason `initFrom` holds `src`.
        const lhs = scope.hold(RString, recv);
        const rhs = scope.hold(RString, other);

        const total = lhs.ptr().len + rhs.ptr().len;
        const str = try RString.initSizedBuffer(&rt.heap, total, rt.cString);

        // Derive the slices only now, from the (possibly-moved) handles. Nothing
        // allocates after this, so `str` itself needs no handle.
        const l = lhs.ptr().slice();
        const r = rhs.ptr().slice();
        const dst: [*]u8 = @ptrFromInt(str.raw() + @sizeOf(RString));
        @memcpy(dst[0..l.len], l);
        @memcpy(dst[l.len..][0..r.len], r);
        str.cast(RString).len = total;

        return str;
    }

    pub fn anyToS(rt: *Runtime, v: Value) Error!Value {
        var buf: [256]u8 = undefined;
        const name = rt.nameOfClassOf(v);
        // Truncated rather than erroring: a class name long enough to overflow
        // this still wants *some* representation.
        const text = std.fmt.bufPrint(&buf, "#<{s}:0x{x:0>16}>", .{ name, v.raw() }) catch
            std.fmt.bufPrint(&buf, "#<{s}>", .{name[0..@min(name.len, 200)]}) catch unreachable;
        return RString.init(&rt.heap, text, rt.cString);
    }

    pub fn initialize(rt: *Runtime) !void {
        try rt.defineAllocFunc(rt.cString, stringAlloc);
        try rt.defineMethod(rt.cString, "hash", strHash);
        try rt.defineMethod(rt.cString, "eql?", strEql);
        try rt.defineMethod(rt.cString, "==", strEql);
        try rt.defineMethod(rt.cString, "%", strFormat);
        try rt.defineMethod(rt.cString, "+", strPlus);
    }

    fn strFormat(rt: *Runtime, recv: Value, arg: Value) Error!Value {
        return @import("sprintf.zig").format(rt, recv.cast(RString).slice(), &.{arg});
    }

    pub fn init(mem: *Heap, bytes: []const u8, class: Value) !Value {
        return initWith(mem, bytes, class, false);
    }

    pub fn initFrozen(mem: *Heap, bytes: []const u8, class: Value) !Value {
        return initWith(mem, bytes, class, true);
    }

    fn initWith(mem: *Heap, bytes: []const u8, class: Value, frozen: bool) !Value {
        const scope = mem.scope();
        defer scope.release();
        const cls = scope.holdRef(class);

        // One cell holds the whole string: header + inline chars.
        const words = try mem.allocCell(RString.cellSize(bytes.len));
        const obj: *RString = @ptrCast(words.ptr);
        obj.* = .{
            .header = .{ .bits = .{ .layout = .string, .payload = .{ .string = .{ .encoding = @backingInt(encoding.Index.utf_8) } } }, .class = cls.get() },
            .len = bytes.len,
            .capa = bytes.len,
        };
        obj.header.bits.shape.frozen = frozen;
        const dst: [*]u8 = @ptrFromInt(@intFromPtr(obj) + @sizeOf(RString));
        @memcpy(dst[0..bytes.len], bytes);
        return Value.fromHeapPtr(obj);
    }

    pub fn initSizedBuffer(mem: *Heap, size: usize, class: Value) !Value {
        const scope = mem.scope();
        defer scope.release();
        const cls = scope.holdRef(class);

        // One cell holds the whole string: header + inline chars.
        const words = try mem.allocCell(RString.cellSize(size));
        const obj: *RString = @ptrCast(words.ptr);
        obj.* = .{
            .header = .{ .bits = .{ .layout = .string, .payload = .{ .string = .{ .encoding = @backingInt(encoding.Index.utf_8) } } }, .class = cls.get() },
            .len = 0,
            .capa = size,
        };
        return Value.fromHeapPtr(obj);
    }

    /// Copy an existing heap string `String#dup`
    ///
    /// Unlike `init`, the memcpy source is itself a heap cell, so a collection
    /// serviced inside `allocCell` can move it. `src` is therefore held and
    /// re-derived after the allocation, and the length is read out first as a
    /// `usize` copy that no relocation can invalidate.
    pub fn initFrom(mem: *Heap, src: Value, class: Value) !Value {
        const scope = mem.scope();
        defer scope.release();
        const from = scope.hold(RString, src);
        const cls = scope.holdRef(class);

        const len = from.ptr().len;
        const enc = src.encodingOf();
        const words = try mem.allocCell(RString.cellSize(len));
        const obj: *RString = @ptrCast(words.ptr);
        obj.* = .{
            .header = .{ .bits = .{ .layout = .string, .payload = .{ .string = .{ .encoding = @backingInt(enc) } } }, .class = cls.get() },
            .len = len,
            .capa = len,
        };
        const dst: [*]u8 = @ptrFromInt(@intFromPtr(obj) + @sizeOf(RString));
        @memcpy(dst[0..len], from.ptr().slice());
        return Value.fromHeapPtr(obj);
    }

    /// Total heap-cell size for a string of `len` bytes, rounded up so the
    /// next object stays aligned.
    pub fn cellSize(len: usize) usize {
        return std.mem.alignForward(usize, @sizeOf(RString) + len, @alignOf(RString));
    }

    pub fn slice(self: *const RString) []const u8 {
        const base: [*]const u8 = @ptrCast(self);
        return (base + @sizeOf(RString))[0..self.len];
    }
};

const testing = std.testing;
const RClass = @import("class.zig").RClass;

test "a string is a heap object the header can identify and size" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const string_class = try RClass.init(&heap, Value.qnil, Value.absent, Value.absent);
    const v = try RString.init(&heap, "hello", string_class);
    try testing.expect(v.isHeapObject());
    try testing.expectEqual(object.Layout.string, v.header().bits.layout);
    try testing.expectEqual(RString.cellSize("hello".len), object.sizeOf(v));
    // Layout and class are separate fields that happen to agree for a direct
    // instance of `String`. A subclass is where they part; see the header-contract
    // test in `object.zig`.
    try testing.expectEqual(string_class, v.header().class);

    try testing.expectEqualStrings("hello", v.cast(RString).slice());
}

test "a new string is tagged UTF-8, and a dup inherits the tag" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const v = try RString.init(&heap, "hi", Value.absent);
    try testing.expectEqual(encoding.Index.utf_8, v.encodingOf());

    // Re-tag, then dup: the copy carries the source's encoding, not the default.
    v.setEncoding(.us_ascii);
    const dup = try RString.initFrom(&heap, v, Value.absent);
    try testing.expectEqual(encoding.Index.us_ascii, dup.encodingOf());
}

test "string chars are inline: cell size grows with length" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const short = try RString.init(&heap, "hi", Value.absent);
    const long = try RString.init(&heap, "a considerably longer string", Value.absent);
    try testing.expect(object.sizeOf(long) > object.sizeOf(short));
    try testing.expectEqual(RString.cellSize(2), object.sizeOf(short));

    // The chars sit immediately after the header, in the same cell.
    const s = short.cast(RString);
    const at_offset: [*]const u8 = @ptrFromInt(@intFromPtr(s) + @sizeOf(RString));
    try testing.expectEqualStrings("hi", at_offset[0..s.len]);
}

test "a frozen literal is frozen from birth, and a copy of one is not" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    // `initFrozen` is what the ISeq's constant pool builds its string literals with,
    // and `ldrimm` hands that object itself to every execution — so the bit has to be
    // set by the constructor rather than by a `freeze()` afterwards, which would leave
    // a window where a mutable literal is reachable.
    const literal = try RString.initFrozen(&heap, "lit", Value.absent);
    try testing.expect(literal.isFrozen());
    try testing.expect(!(try RString.init(&heap, "lit", Value.absent)).isFrozen());

    // Which is the whole point of `dupstr`: the copy a non-frozen file gets is
    // writable even though the pool's original is not.
    try testing.expect(!(try RString.initFrom(&heap, literal, Value.absent)).isFrozen());
}
