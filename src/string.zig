const std = @import("std");
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const RArray = @import("array.zig").RArray;
const encoding = @import("encoding.zig");
const regexp = @import("regexp.zig");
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
        return object.hashToFixnum(hashOf(recv));
    }

    pub fn hashOf(v: Value) u64 {
        const h = object.stringHash(v.cast(RString).slice());
        const idx = v.encodingIndex();
        if (v.cast(RString).len == 0 or idx == .ascii_8bit or v.asciiOnly()) return h;
        return object.mix64(h ^ @as(u64, @backingInt(idx)));
    }

    /// `String#eql?`, and `String#==`
    fn strEql(_: *Runtime, recv: Value, other: Value) Error!Value {
        if (!other.isString()) return Value.qfalse;
        return Value.fromBool(eqlBytes(recv, other));
    }

    /// `rb_str_eql_internal`: same length, comparable encodings, same bytes.
    /// The encoding check is what makes `"\xff".b != "\xff".force_encoding("UTF-8")`
    /// — two strings with identical bytes that do not mean the same thing.
    pub fn eqlBytes(a: Value, b: Value) bool {
        if (a.raw() == b.raw()) return true;
        const l = a.cast(RString).slice();
        const r = b.cast(RString).slice();
        if (l.len != r.len) return false;
        if (!a.comparableTo(b)) return false;
        return std.mem.eql(u8, l, r);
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
        std.debug.assert(recv.isString() and other.isString());

        const enc = try encoding.check(rt, recv, other);
        // Both operands' ranges, read before the allocation below can move them.
        const cr = encoding.coderange.mix(recv.coderange(), other.coderange());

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
        str.setEncodingIndex(enc);
        str.setCoderange(cr);

        return str;
    }

    /// `String#length`, `#size`
    fn strLength(_: *Runtime, recv: Value) Error!Value {
        return Value.fromInt(@intCast(charCount(recv)));
    }

    pub fn charCount(v: Value) usize {
        const w = encoding.chars.Walker.init(v.encodingIndex(), v.coderange());
        return w.count(v.cast(RString).slice());
    }

    /// `String#bytesize`
    fn strBytesize(_: *Runtime, recv: Value) Error!Value {
        return Value.fromInt(@intCast(recv.cast(RString).len));
    }

    /// `String#[]` — `str[i]`, `str[i, len]`, and `str[other]`.
    fn strAref(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        if (args.len == 0 or args.len > 2) {
            return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 1..2)", .{args.len});
        }
        if (args.len == 1 and args[0].isString()) return strArefStr(rt, recv, args[0]);
        if (args.len == 1 and regexp.isRegexp(args[0])) return strArefRe(rt, recv, args[0], 0);
        if (args.len == 2 and regexp.isRegexp(args[0])) return strArefRe(rt, recv, args[0], try toIndex(rt, args[1]));

        const w = encoding.chars.Walker.init(recv.encodingIndex(), recv.coderange());
        const bytes = recv.cast(RString).slice();
        const total: i64 = @intCast(w.count(bytes));

        var start = try toIndex(rt, args[0]);
        if (start < 0) start += total;
        if (start < 0 or start > total) return Value.qnil;

        // `str[len]` is past the last character, but `str[len, n]` is the empty
        // string that starts where the string ends.
        var want: i64 = 1;
        if (args.len == 2) {
            want = try toIndex(rt, args[1]);
            if (want < 0) return Value.qnil;
        } else if (start == total) return Value.qnil;

        const off = w.offsetOf(bytes, @intCast(start));
        const take: usize = @intCast(@min(want, total - start));
        const len = w.offsetOf(bytes[off..], take);
        return substr(rt, recv, off, len);
    }

    fn toIndex(rt: *Runtime, v: Value) Error!i64 {
        if (!v.isFixnum()) {
            return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(v)});
        }
        return v.toInt();
    }

    /// `str[re]` / `str[re, group]` — the matched text, and `$~` set either way.
    fn strArefRe(rt: *Runtime, recv: Value, re: Value, group: i64) Error!Value {
        const m = try regexp.RRegexp.matchAgainst(rt, re, recv, 0);
        if (m.isNil()) return Value.qnil;
        const md = m.cast(regexp.RMatchData);
        const n: i64 = @intCast(md.num_regs);
        const i = if (group < 0) group + n else group;
        if (i < 0 or i >= n) return Value.qnil;
        return md.group(rt, @intCast(i));
    }

    /// `str[other]` — `other` back again if it occurs in `str`, else nil.
    fn strArefStr(rt: *Runtime, recv: Value, needle: Value) Error!Value {
        _ = try encoding.check(rt, recv, needle);

        const hay = recv.cast(RString).slice();
        const pin = needle.cast(RString).slice();
        const w = encoding.chars.Walker.init(recv.encodingIndex(), recv.coderange());

        // Only character boundaries are candidates: a Shift_JIS trail byte can
        // equal an ASCII byte, so a plain byte search would match mid-character.
        var i: usize = 0;
        while (i + pin.len <= hay.len) {
            if (std.mem.eql(u8, hay[i..][0..pin.len], pin)) {
                return RString.initFrom(&rt.heap, needle, rt.cString);
            }
            i += w.charLen(hay[i..]);
        }
        return Value.qnil;
    }

    /// `String#bytes`
    pub fn strBytes(rt: *Runtime, recv: Value) Error!Value {
        const scope = rt.heap.scope();
        defer scope.release();
        const src = scope.hold(RString, recv);

        const arr = try RArray.init(&rt.heap, src.ptr().len, rt.cArray);
        // Nothing below allocates, so neither `arr` nor the slice can move.
        for (src.ptr().slice()) |b| arr.cast(RArray).pushPresized(&rt.heap, Value.fromInt(b));
        return arr;
    }

    /// `String#chars`
    pub fn strChars(rt: *Runtime, recv: Value) Error!Value {
        const scope = rt.heap.scope();
        defer scope.release();
        const src = scope.hold(RString, recv);

        const w = encoding.chars.Walker.init(recv.encodingIndex(), recv.coderange());
        const n = w.count(src.ptr().slice());
        const arr = scope.holdRef(try RArray.init(&rt.heap, n, rt.cArray));

        var off: usize = 0;
        for (0..n) |_| {
            // Both the receiver and the array can move under each character's
            // allocation, so the slice is re-derived every time round.
            const len = w.charLen(src.ptr().slice()[off..]);
            const piece = try substr(rt, src.get(), off, len);
            arr.get().cast(RArray).pushPresized(&rt.heap, piece);
            off += len;
        }
        return arr.get();
    }

    /// `Primitive.rb_builtin_str_char_at_byte(str, off)` — the character
    /// starting at byte `off`, or nil once `off` reaches the end. `each_char`
    /// walks with this so it costs one pass rather than one per character.
    pub fn builtinStrCharAtByte(rt: *Runtime, args: []const Value) Error!Value {
        const recv = args[0];
        const off: usize = @intCast(args[1].toInt());
        const bytes = recv.cast(RString).slice();
        if (off >= bytes.len) return Value.qnil;
        const w = encoding.chars.Walker.init(recv.encodingIndex(), recv.coderange());
        return substr(rt, recv, off, w.charLen(bytes[off..]));
    }

    /// A new String over `src`'s bytes `[off, off + len)`, which must be
    /// character boundaries.
    pub fn substr(rt: *Runtime, src: Value, off: usize, len: usize) Error!Value {
        const scope = rt.heap.scope();
        defer scope.release();
        const from = scope.hold(RString, src);

        const idx = src.encodingIndex();
        const cr = src.cachedCoderange();
        const out = try RString.initSizedBuffer(&rt.heap, len, rt.cString);

        // Derived only now, from the handle: the allocation above can move `src`.
        const bytes = from.ptr().slice()[off..][0..len];
        const dst: [*]u8 = @ptrFromInt(out.raw() + @sizeOf(RString));
        @memcpy(dst[0..len], bytes);
        out.cast(RString).len = len;
        out.setEncodingIndex(idx);
        out.setCoderange(substrCoderange(cr, idx, bytes));
        return out;
    }

    /// What a substring inherits. Cutting on character boundaries cannot break
    /// a valid string, but it can leave one with no high bytes at all.
    fn substrCoderange(src: encoding.CodeRange, idx: encoding.Index, bytes: []const u8) encoding.CodeRange {
        const compatible = encoding.get(idx).asciiCompatible();
        if (bytes.len == 0) return if (compatible) .seven_bit else .valid;
        return switch (src) {
            .seven_bit => .seven_bit,
            .valid => if (compatible and encoding.coderange.searchNonAscii(bytes) == null) .seven_bit else .valid,
            else => .unknown,
        };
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
        try rt.defineMethod(rt.cString, "length", strLength);
        try rt.defineMethod(rt.cString, "size", strLength);
        try rt.defineMethod(rt.cString, "bytesize", strBytesize);
        try rt.defineMethod(rt.cString, "[]", strAref);
        try rt.defineMethod(rt.cString, "bytes", strBytes);
        try rt.defineMethod(rt.cString, "chars", strChars);
        try rt.defineMethod(rt.cString, "upcase", strUpcase);
        try rt.defineMethod(rt.cString, "downcase", strDowncase);
        try rt.defineMethod(rt.cString, "capitalize", strCapitalize);
        try rt.defineMethod(rt.cString, "swapcase", strSwapcase);
        try rt.defineMethod(rt.cString, "=~", strMatchOp);
        try rt.defineMethod(rt.cString, "match", strMatch);
        try rt.defineMethod(rt.cString, "match?", strMatchP);
        try rt.defineMethod(rt.cString, "sub", strSub);
        try rt.defineMethod(rt.cString, "gsub", strGsub);
        try rt.defineMethod(rt.cString, "scan", strScan);
        try rt.defineMethod(rt.cString, "split", strSplit);
    }

    /// `String#sub` and `#gsub`. Only the two-argument form: the block and Hash
    /// forms need a native method to yield, which zruby cannot do yet.
    fn strSub(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return substArgs(rt, recv, args, false);
    }

    fn strGsub(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return substArgs(rt, recv, args, true);
    }

    fn substArgs(rt: *Runtime, recv: Value, args: []const Value, global: bool) Error!Value {
        if (args.len != 2) {
            return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 2)", .{args.len});
        }
        return regexp.subst(rt, recv, args[0], args[1], global);
    }

    fn strScan(rt: *Runtime, recv: Value, arg: Value) Error!Value {
        return regexp.scan(rt, recv, arg);
    }

    fn strSplit(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        if (args.len > 2) {
            return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 0..2)", .{args.len});
        }
        const pattern = if (args.len > 0) args[0] else Value.qnil;
        const limit = if (args.len > 1) try toIndex(rt, args[1]) else 0;
        return regexp.split(rt, recv, pattern, limit);
    }

    /// `String#=~`, `#match`, `#match?`. The argument is the pattern, so these
    /// are the `Regexp` methods with the operands the other way round; a String
    /// pattern is compiled on the spot, as CRuby does.
    fn strMatchOp(rt: *Runtime, recv: Value, arg: Value) Error!Value {
        if (arg.isString()) return rt.raisef(rt.eTypeError, "type mismatch: String given", .{});
        return regexp.reverseMatch(rt, arg, recv, .offset);
    }

    fn strMatch(rt: *Runtime, recv: Value, arg: Value) Error!Value {
        return regexp.reverseMatch(rt, arg, recv, .match_data);
    }

    fn strMatchP(rt: *Runtime, recv: Value, arg: Value) Error!Value {
        return regexp.reverseMatch(rt, arg, recv, .boolean);
    }

    /// `String#upcase`, `#downcase`, `#capitalize`, `#swapcase`
    fn strUpcase(rt: *Runtime, recv: Value) Error!Value {
        return caseMap(rt, recv, .upcase);
    }

    fn strDowncase(rt: *Runtime, recv: Value) Error!Value {
        return caseMap(rt, recv, .downcase);
    }

    fn strCapitalize(rt: *Runtime, recv: Value) Error!Value {
        return caseMap(rt, recv, .capitalize);
    }

    fn strSwapcase(rt: *Runtime, recv: Value) Error!Value {
        return caseMap(rt, recv, .swapcase);
    }

    fn caseMap(rt: *Runtime, recv: Value, op: encoding.onig.Op) Error!Value {
        const idx = recv.encodingIndex();
        // A string with no cased characters is the common case, so the mapper
        // reports whether it wrote anything different and we copy on no.
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(rt.mem);
        const changed = encoding.onig.caseMap(rt.mem, &out, recv.cast(RString).slice(), idx, op) catch |err| switch (err) {
            error.InvalidByteSequence => return rt.raisef(rt.eArgumentError, "input string invalid", .{}),
            error.UnknownEncoding => return rt.raisef(rt.eArgumentError, "unknown encoding", .{}),
            else => |e| return e,
        };
        if (!changed) return initFrom(&rt.heap, recv, rt.cString);
        return rt.newStringIn(out.items, idx);
    }

    fn strFormat(rt: *Runtime, recv: Value, arg: Value) Error!Value {
        return @import("sprintf.zig").format(rt, recv.cast(RString).slice(), &.{arg});
    }

    pub fn init(mem: *Heap, bytes: []const u8, class: Value) !Value {
        return initWith(mem, bytes, class, false, .utf_8);
    }

    pub fn initFrozen(mem: *Heap, bytes: []const u8, class: Value) !Value {
        return initWith(mem, bytes, class, true, .utf_8);
    }

    pub fn initIn(mem: *Heap, bytes: []const u8, class: Value, enc: encoding.Index) !Value {
        return initWith(mem, bytes, class, false, enc);
    }

    /// A frozen literal in the encoding its source file was written in.
    pub fn initFrozenIn(mem: *Heap, bytes: []const u8, class: Value, enc: encoding.Index) !Value {
        return initWith(mem, bytes, class, true, enc);
    }

    fn initWith(mem: *Heap, bytes: []const u8, class: Value, frozen: bool, enc: encoding.Index) !Value {
        const scope = mem.scope();
        defer scope.release();
        const cls = scope.holdRef(class);

        // One cell holds the whole string: header + inline chars.
        const words = try mem.allocCell(RString.cellSize(bytes.len));
        const obj: *RString = @ptrCast(words.ptr);
        obj.* = .{
            .header = .{ .bits = .{ .layout = .string, .payload = .{ .string = .{ .encoding = @backingInt(enc) } } }, .class = cls.get() },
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
        return copyOf(mem, src, class, false);
    }

    /// `initFrom`, frozen — what a `Regexp` keeps as its source.
    pub fn initFrozenFrom(mem: *Heap, src: Value, class: Value) !Value {
        return copyOf(mem, src, class, true);
    }

    fn copyOf(mem: *Heap, src: Value, class: Value, frozen: bool) !Value {
        const scope = mem.scope();
        defer scope.release();
        const from = scope.hold(RString, src);
        const cls = scope.holdRef(class);

        const len = from.ptr().len;
        const enc = src.encodingIndex();
        const cr = src.cachedCoderange();
        const words = try mem.allocCell(RString.cellSize(len));
        const obj: *RString = @ptrCast(words.ptr);
        obj.* = .{
            .header = .{ .bits = .{ .layout = .string, .payload = .{ .string = .{ .encoding = @backingInt(enc) } } }, .class = cls.get() },
            .len = len,
            .capa = len,
        };
        obj.header.bits.shape.frozen = frozen;
        const dst: [*]u8 = @ptrFromInt(@intFromPtr(obj) + @sizeOf(RString));
        @memcpy(dst[0..len], from.ptr().slice());
        // Same bytes, same encoding, so the source's answer still holds.
        obj.header.bits.payload.string.coderange = cr;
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

test "== and hash agree about which encodings make two strings different" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const tag = struct {
        fn f(h: *Heap, bytes: []const u8, idx: encoding.Index) !Value {
            const v = try RString.init(h, bytes, Value.absent);
            v.setEncodingIndex(idx);
            return v;
        }
    }.f;

    // Identical bytes, both ASCII: equal whatever they are tagged, and so they
    // must hash alike or a `Hash` keyed on one would miss the other.
    const a = try tag(&heap, "a", .utf_8);
    const a_bin = try tag(&heap, "a", .ascii_8bit);
    try testing.expect(RString.eqlBytes(a, a_bin));
    try testing.expectEqual(RString.hashOf(a), RString.hashOf(a_bin));

    // Identical bytes, neither ASCII: two different strings, and the hash has
    // to separate them or the `Hash` collapses two live keys into one.
    const hi = try tag(&heap, "\xff", .ascii_8bit);
    const hi_latin = try tag(&heap, "\xff", .iso_8859_1);
    try testing.expect(!RString.eqlBytes(hi, hi_latin));
    try testing.expect(RString.hashOf(hi) != RString.hashOf(hi_latin));

    // ASCII-8BIT is index 0, CRuby's "do not mix" sentinel, so a binary string
    // hashes on bytes alone however high they go.
    try testing.expectEqual(object.stringHash("\xff"), RString.hashOf(hi));
}

test "String#+ derives the result encoding and range from its operands" {
    const mem = testing.allocator;
    const rt = try runtime.bootedRuntime(mem);
    defer rt.deinit();

    const scope = rt.heap.scope();
    defer scope.release();
    const ascii = scope.holdRef(try rt.newString("abc"));
    const utf8 = scope.holdRef(try rt.newString("caf\xc3\xa9"));
    const bin = scope.holdRef(try rt.newString("\xff"));
    bin.get().setEncodingIndex(.ascii_8bit);

    // 7-bit yields, so the result is binary rather than the UTF-8 the old
    // `initSizedBuffer` used to stamp on everything.
    const mixed = try RString.concat(rt, ascii.get(), bin.get());
    try testing.expectEqual(encoding.Index.ascii_8bit, mixed.encodingIndex());
    try testing.expectEqual(encoding.CodeRange.valid, mixed.cachedCoderange());

    // Two 7-bit operands stay 7-bit, computed rather than rescanned.
    const both = try RString.concat(rt, ascii.get(), ascii.get());
    try testing.expectEqual(encoding.CodeRange.seven_bit, both.cachedCoderange());

    // Two non-ASCII strings in different encodings have no result to give.
    try runtime.expectRaised(
        rt,
        &rt.eCompatibilityError,
        "incompatible character encodings: UTF-8 and BINARY (ASCII-8BIT)",
        RString.concat(rt, utf8.get(), bin.get()),
    );
}

test "a substring inherits the encoding, and only the range it has earned" {
    const mem = testing.allocator;
    const rt = try runtime.bootedRuntime(mem);
    defer rt.deinit();

    const scope = rt.heap.scope();
    defer scope.release();
    // "aécafé" — a valid UTF-8 string with ASCII on both sides of a high byte.
    const s = scope.holdRef(try rt.newString("a\xc3\xa9caf\xc3\xa9"));
    try testing.expectEqual(encoding.CodeRange.valid, s.get().coderange());

    // A cut that keeps a multi-byte character is still valid...
    const head = try RString.substr(rt, s.get(), 0, 3);
    try testing.expectEqual(encoding.Index.utf_8, head.encodingIndex());
    try testing.expectEqual(encoding.CodeRange.valid, head.cachedCoderange());

    // ...and one that does not is 7-bit, which is what makes the next
    // `length` on it a subtraction rather than a walk.
    const middle = try RString.substr(rt, s.get(), 3, 3);
    try testing.expectEqualStrings("caf", middle.cast(RString).slice());
    try testing.expectEqual(encoding.CodeRange.seven_bit, middle.cachedCoderange());

    // A broken source says nothing about its parts, so they are rescanned.
    const bad = scope.holdRef(try rt.newString("\xff\xff"));
    try testing.expectEqual(encoding.CodeRange.broken, bad.get().coderange());
    try testing.expectEqual(encoding.CodeRange.unknown, (try RString.substr(rt, bad.get(), 0, 1)).cachedCoderange());
}

test "chars and bytes survive a collection under every allocation" {
    const mem = testing.allocator;
    const rt = try runtime.bootedRuntime(mem);
    defer rt.deinit();

    const scope = rt.heap.scope();
    defer scope.release();
    const s = scope.holdRef(try rt.newString("a\xc3\xa9\xe6\xbc\xa2"));

    // Every character is a fresh allocation that can move both the receiver and
    // the array being filled, which is what this is really testing.
    const cs = try RString.strChars(rt, s.get());
    try testing.expectEqual(@as(usize, 3), cs.cast(RArray).len());
    try testing.expectEqualStrings("a", cs.cast(RArray).slice()[0].cast(RString).slice());
    try testing.expectEqualStrings("\xc3\xa9", cs.cast(RArray).slice()[1].cast(RString).slice());
    try testing.expectEqualStrings("\xe6\xbc\xa2", cs.cast(RArray).slice()[2].cast(RString).slice());

    const bs = try RString.strBytes(rt, s.get());
    try testing.expectEqual(@as(usize, 6), bs.cast(RArray).len());
    try testing.expectEqual(@as(i64, 0xa2), bs.cast(RArray).slice()[5].toInt());
}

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
    try testing.expectEqual(encoding.Index.utf_8, v.encodingIndex());

    // Re-tag, then dup: the copy carries the source's encoding, not the default.
    v.setEncodingIndex(.us_ascii);
    const dup = try RString.initFrom(&heap, v, Value.absent);
    try testing.expectEqual(encoding.Index.us_ascii, dup.encodingIndex());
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

    // Which is the whole point of `dup`: the copy a non-frozen file gets is
    // writable even though the pool's original is not.
    try testing.expect(!(try RString.initFrom(&heap, literal, Value.absent)).isFrozen());
}
