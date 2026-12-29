const std = @import("std");
const Value = @import("value.zig").Value;
const bignum = @import("bignum.zig");
const RRange = @import("range.zig").RRange;
const RNumeric = @import("numeric.zig").RNumeric;
const object = @import("object.zig");
const RArray = @import("array.zig").RArray;
const encoding = @import("encoding.zig");
const regexp = @import("regexp.zig");
const fstring = @import("fstring.zig");
const ObjectHeader = object.ObjectHeader;
const Gc = @import("gc.zig").Gc;
const Heap = @import("heap.zig").Heap;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;

pub const RString = extern struct {
    header: ObjectHeader,
    /// The first ivar, or an `RFields` once there are more.
    fields: Value = Value.qundef,
    capa: usize,
    len: usize,

    pub fn isEvacuated(self: *const RString) bool {
        return self.header.bits.payload.string.evacuated == 1;
    }

    /// Raises unless the string can be changed now. Every change to its bytes asks first.
    pub fn checkModify(rt: *Runtime, v: Value) Error!void {
        if (v.isFrozen()) return rt.raiseFrozen(v);
        if (v.cast(RString).header.bits.payload.string.locked) {
            return rt.raiseWith(rt.eRuntimeError, "can't modify string; temporarily locked");
        }
    }

    /// `String#freeze`
    fn strFreeze(rt: *Runtime, recv: Value) Error!Value {
        if (recv.isFrozen()) return recv;
        try checkModify(rt, recv);
        const scope = rt.newScope();
        defer scope.release();
        const held = scope.holdRef(recv);
        try @import("object.zig").freeze(rt, recv);
        return held.get();
    }

    /// `rb_str_locktmp`: nothing can change the string until `unlock`.
    pub fn lock(rt: *Runtime, v: Value) Error!void {
        const bits = &v.cast(RString).header.bits.payload.string;
        if (bits.locked) return rt.raiseWith(rt.eRuntimeError, "temporal locking already locked string");
        bits.locked = true;
    }

    pub fn unlock(rt: *Runtime, v: Value) Error!void {
        const bits = &v.cast(RString).header.bits.payload.string;
        if (!bits.locked) return rt.raiseWith(rt.eRuntimeError, "temporal unlocking already unlocked string");
        bits.locked = false;
    }

    /// The out-of-line byte buffer of an evacuated string: an ordinary embedded
    /// string parked in the `len` word. Only meaningful once `isEvacuated`.
    fn ext(self: *const RString) *RString {
        const v: Value = @fromBackingInt(@intCast(self.len));
        return v.cast(RString);
    }

    /// Live byte length, wherever the bytes currently live.
    pub fn byteLen(self: *const RString) usize {
        return if (self.isEvacuated()) self.ext().len else self.len;
    }

    /// The byte count the cell was *allocated* for, which sizes it for the
    /// collector: `len` for a literal, more for an over-allocated backing buffer.
    pub fn allocLen(self: *const RString) usize {
        return self.capa;
    }

    /// Doubling growth, matching `ArrayBuffer`: the smallest capacity that holds
    /// `need`, doubling up from `from` (the current capacity).
    fn grownCapacity(from: usize, need: usize) usize {
        var cap = @max(from, 1);
        while (cap < need) cap = std.math.mul(usize, cap, 2) catch return need;
        return cap;
    }

    /// A fresh classless embedded buffer holding `src`'s bytes with `cap` bytes of
    /// capacity (`cap >= src` length). It is storage, not a Ruby object.
    fn initBuffer(rt: *Runtime, src: Value, cap: usize) !Value {
        const scope = rt.newScope();
        defer scope.release();
        const from = scope.hold(RString, src);
        const enc = src.encodingIndex();
        const cr = src.cachedCoderange();
        const len = from.ptr().byteLen();
        std.debug.assert(cap >= len);

        const words = try rt.heap.allocCell(RString.cellSize(cap));
        const obj: *RString = @ptrCast(words.ptr);
        obj.* = .{
            .header = .{ .bits = .{ .layout = .string, .payload = .{ .string = .{ .encoding = enc } } }, .class = Value.absent },
            .len = len,
            .capa = cap,
        };
        const dst: [*]u8 = @ptrFromInt(@intFromPtr(obj) + @sizeOf(RString));
        @memcpy(dst[0..len], from.ptr().slice());
        obj.header.bits.payload.string.coderange = cr;
        return Value.fromHeapPtr(obj);
    }

    fn stringAlloc(rt: *Runtime, class: Value) Error!Value {
        return initWith(rt, "", class, false, .ascii_8bit);
    }

    fn strHash(_: *Runtime, recv: Value) Error!Value {
        return object.hashToFixnum(hashOf(recv));
    }

    pub fn hashOf(v: Value) u64 {
        const h = object.memHash(v.cast(RString).slice());
        const idx = v.encodingIndex();
        if (v.cast(RString).byteLen() == 0 or idx == .ascii_8bit or v.asciiOnly()) return h;
        return object.mix64(h ^ @as(u64, @backingInt(idx)));
    }

    /// `String#eql?`
    fn strEql(_: *Runtime, recv: Value, other: Value) Error!Value {
        if (!other.isString()) return Value.qfalse;
        return Value.fromBool(recv.cast(RString).eql(other.cast(RString)));
    }

    /// `String#==`
    fn strEq(rt: *Runtime, recv: Value, other: Value) Error!Value {
        if (recv.raw() == other.raw()) return Value.qtrue;
        if (other.isString()) return Value.fromBool(recv.cast(RString).eql(other.cast(RString)));
        const scope = rt.newScope();
        defer scope.release();
        const recv_h = scope.holdRef(recv);
        const other_h = scope.holdRef(other);
        if (!try object.RObject.respondToCheckedId(rt, other_h.get(), .to_str, false)) return Value.qfalse;
        const res = try rt.funcall(other_h.get(), .@"==", &.{recv_h.get()});
        return Value.fromBool(res.isTruthy());
    }

    fn strCmp(rt: *Runtime, recv: Value, other: Value) Error!Value {
        if (other.isString()) return byteOrder(recv, other);
        const scope = rt.newScope();
        defer scope.release();
        const self_h = scope.holdRef(recv);
        const other_h = scope.holdRef(other);
        const id_to_str = try rt.intern("to_str");
        if (try object.RObject.respondTo(rt, other_h.get(), rt.id2sym(id_to_str), true)) {
            const s = try rt.dispatch(id_to_str, other_h.get(), &.{});
            if (s.isString()) return byteOrder(self_h.get(), s);
            if (!s.isNil()) {
                const cname = rt.nameOfClassOf(other_h.get());
                return rt.raisef(rt.eTypeError, "can't convert {s} into String ({s}#to_str gives {s})", .{ cname, cname, rt.nameOfClassOf(s) });
            }
        }
        const mid_id = try rt.intern("<=>");
        if (!try object.RObject.respondTo(rt, other_h.get(), rt.id2sym(mid_id), true)) return Value.qnil;
        // `other <=> self`, negated; an `other` that turns around and asks us again gets nil.
        const ec = rt.current_thread.cast(@import("thread.zig").RThread).state.?.ec();
        if (!try ec.recursionPush(rt.mem, rt.id2sym(mid_id), self_h.get(), other_h.get())) return Value.qnil;
        defer ec.recursionPop(rt.id2sym(mid_id), self_h.get(), other_h.get());
        const r = scope.holdRef(try rt.dispatch(mid_id, other_h.get(), &.{self_h.get()}));
        if (r.get().isNil()) return Value.qnil;
        const c = try @import("compar.zig").builtinCmpint(rt, r.get(), other_h.get(), self_h.get());
        return Value.fromInt(-c.toInt());
    }

    fn byteOrder(a: Value, b: Value) Value {
        return Value.fromInt(switch (std.mem.order(u8, a.cast(RString).slice(), b.cast(RString).slice())) {
            .lt => -1,
            .eq => 0,
            .gt => 1,
        });
    }

    /// `rb_str_eql_internal`: same length, comparable encodings, same bytes.
    /// The encoding check is what makes `"\xff".b != "\xff".force_encoding("UTF-8")`
    /// — two strings with identical bytes that do not mean the same thing.
    pub fn eql(self: *RString, other: *RString) bool {
        if (self == other) return true;
        const l = self.slice();
        const r = other.slice();
        if (l.len != r.len) return false;
        if (!Value.fromHeapPtr(self).comparableTo(Value.fromHeapPtr(other))) return false;
        return std.mem.eql(u8, l, r);
    }

    /// `String#+` — a new string with `other`'s bytes appended.
    fn strPlus(rt: *Runtime, recv: Value, other: Value) Error!Value {
        if (other.isString()) return concat(rt, recv, other, null);
        const scope = rt.newScope();
        defer scope.release();
        const lhs = scope.holdRef(recv);
        const rhs = try encoding.REncoding.coerceToStr(rt, other);
        return concat(rt, lhs.get(), rhs, null);
    }

    /// `ascii_enc` is the encoding of an ASCII-only result; null goes by the operands'.
    pub fn concat(rt: *Runtime, recv: Value, other: Value, ascii_enc: ?encoding.Enc) Error!Value {
        std.debug.assert(recv.isString() and other.isString());

        const joined_enc = try encoding.check(rt, recv, other);
        // Both operands' ranges, read before the allocation below can move them.
        const cr = encoding.coderange.mix(recv.coderange(), other.coderange());
        const enc = if (cr == .seven_bit) ascii_enc orelse joined_enc else joined_enc;

        const scope = rt.newScope();
        defer scope.release();
        // Held across the allocation below: `initSizedBuffer` can trigger a
        // compacting collection that relocates the operands, which would dangle
        // any byte pointer taken beforehand. Same reason `initFrom` holds `src`.
        const lhs = scope.hold(RString, recv);
        const rhs = scope.hold(RString, other);

        const total = lhs.ptr().byteLen() + rhs.ptr().byteLen();
        const str = try RString.initSizedBuffer(rt, total, rt.cString);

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
        return Value.fromInt(@intCast(recv.cast(RString).byteLen()));
    }

    fn strConcatBang(rt: *Runtime, recv: Value, other: Value) Error!Value {
        try checkModify(rt, recv);
        if (!other.isString()) {
            return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(other)});
        }

        const enc = try encoding.check(rt, recv, other);
        const cr = encoding.coderange.mix(recv.coderange(), other.coderange());

        const scope = rt.newScope();
        defer scope.release();
        const held = scope.hold(RString, recv);
        const rhs = scope.hold(RString, other);

        const target: *RString = if (held.ptr().isEvacuated()) held.ptr().ext() else held.ptr();
        const used = target.len;
        const add = rhs.ptr().byteLen();
        const need = std.math.add(usize, used, add) catch
            return rt.raiseWith(rt.eArgumentError, "string size too big");

        if (target.capa >= need) {
            // Room to spare: append in place. No allocation, so nothing moves.
            const dst: [*]u8 = @ptrFromInt(@intFromPtr(target) + @sizeOf(RString) + used);
            @memcpy(dst[0..add], rhs.ptr().slice());
            target.len = need;
        } else {
            // Grow the buffer by doubling, copy both halves, and repoint the handle;
            // the old buffer is now unreachable.
            const fresh = scope.holdRef(try RString.initSizedBuffer(rt, grownCapacity(target.capa, need), Value.absent));
            const a = held.ptr().slice(); // re-derived after the allocation
            const b = rhs.ptr().slice();
            const dst: [*]u8 = @ptrFromInt(fresh.get().raw() + @sizeOf(RString));
            @memcpy(dst[0..a.len], a);
            @memcpy(dst[a.len..][0..b.len], b);
            fresh.get().cast(RString).len = need;
            rt.heap.writeRef(held.get(), @ptrCast(&held.ptr().len), fresh.get());
            held.ptr().header.bits.payload.string.evacuated = 1;
        }

        // Encoding/coderange live on the handle, not the buffer.
        held.get().setEncodingIndex(enc);
        held.get().setCoderange(cr);
        return held.get();
    }

    /// `String#<<`. Codepoints and `to_str` conversion are in Ruby, in `append_other`.
    fn strAppend(rt: *Runtime, recv: Value, other: Value) Error!Value {
        if (other.isString()) return strConcatBang(rt, recv, other);
        return rt.callRuby(recv, "append_other", &.{other});
    }

    /// Also `Primitive.rb_str_buf_append(str, other)`, the String case of `String#<<`.
    pub fn concatBang(rt: *Runtime, recv: Value, other: Value) Error!Value {
        return strConcatBang(rt, recv, other);
    }

    pub fn modify(rt: *Runtime, recv: Value) Error!void {
        try checkModify(rt, recv);
        recv.setCoderange(.unknown);
    }

    pub fn modifyExpand(rt: *Runtime, recv: Value, expand: usize) Error!void {
        try checkModify(rt, recv);
        const scope = rt.newScope();
        defer scope.release();
        const held = scope.hold(RString, recv);

        const used = held.ptr().byteLen();
        const need = std.math.add(usize, used, expand) catch
            return rt.raiseWith(rt.eArgumentError, "string size too big");
        if (!held.ptr().isEvacuated()) {
            if (held.ptr().capa < need) {
                const buf = scope.holdRef(try RString.initBuffer(rt, held.get(), grownCapacity(held.ptr().capa, need)));
                const obj = held.ptr();
                rt.heap.writeRef(held.get(), @ptrCast(&obj.len), buf.get());
                obj.header.bits.payload.string.evacuated = 1;
            }
        } else {
            const buf = held.ptr().ext();
            if (buf.capa < need) {
                const fresh = scope.holdRef(try RString.initBuffer(rt, held.get(), grownCapacity(buf.capa, need)));
                rt.heap.writeRef(held.get(), @ptrCast(&held.ptr().len), fresh.get());
            }
        }
        held.get().setCoderange(.unknown);
    }

    pub fn resize(rt: *Runtime, recv: Value, new_len: usize) Error!void {
        try checkModify(rt, recv);
        const scope = rt.newScope();
        defer scope.release();
        const held = scope.hold(RString, recv);

        const old_len = held.ptr().byteLen();
        if (new_len > old_len) {
            try modifyExpand(rt, held.get(), new_len - old_len);
            const ptr = held.ptr().mutablePtr();
            @memset(ptr[old_len..new_len], 0);
        }
        if (held.ptr().isEvacuated()) {
            held.ptr().ext().len = new_len;
        } else {
            held.ptr().len = new_len;
        }
        held.get().setCoderange(.unknown);
    }

    pub fn setLen(rt: *Runtime, recv: Value, new_len: usize) Error!void {
        try checkModify(rt, recv);
        const str = recv.cast(RString);
        if (new_len > str.capacity()) return rt.raiseWith(rt.eArgumentError, "string size too big");
        if (str.isEvacuated()) {
            str.ext().len = new_len;
        } else {
            str.len = new_len;
        }
        recv.setCoderange(.unknown);
    }

    pub fn mutablePtr(self: *RString) [*]u8 {
        if (self.isEvacuated()) return self.ext().mutablePtr();
        const base: [*]u8 = @ptrCast(self);
        return base + @sizeOf(RString);
    }

    pub fn capacity(self: *const RString) usize {
        return if (self.isEvacuated()) self.ext().capa else self.capa;
    }

    /// Append `bytes` to `recv` as they are, keeping its encoding. `bytes` must not
    /// point into the Ruby heap: growing the buffer allocates.
    pub fn appendRaw(rt: *Runtime, recv: Value, bytes: []const u8) Error!void {
        try checkModify(rt, recv);
        const scope = rt.newScope();
        defer scope.release();
        const held = scope.hold(RString, recv);

        const target: *RString = if (held.ptr().isEvacuated()) held.ptr().ext() else held.ptr();
        const used = target.len;
        const need = std.math.add(usize, used, bytes.len) catch
            return rt.raiseWith(rt.eArgumentError, "string size too big");
        if (target.capa >= need) {
            const dst: [*]u8 = @ptrFromInt(@intFromPtr(target) + @sizeOf(RString) + used);
            @memcpy(dst[0..bytes.len], bytes);
            target.len = need;
        } else {
            const fresh = scope.holdRef(try RString.initSizedBuffer(rt, grownCapacity(target.capa, need), Value.absent));
            const old = held.ptr().slice();
            const dst: [*]u8 = @ptrFromInt(fresh.get().raw() + @sizeOf(RString));
            @memcpy(dst[0..old.len], old);
            @memcpy(dst[old.len..][0..bytes.len], bytes);
            fresh.get().cast(RString).len = need;
            rt.heap.writeRef(held.get(), @ptrCast(&held.ptr().len), fresh.get());
            held.ptr().header.bits.payload.string.evacuated = 1;
        }
        held.get().setCoderange(.unknown);
    }

    /// `String#[]` — `str[i]`, `str[i, len]`, and `str[other]`.
    fn strAref(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        if (args.len == 0 or args.len > 2) {
            return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 1..2)", .{args.len});
        }
        if (args.len == 1 and args[0].isString()) return strArefStr(rt, recv, args[0]);
        if (args.len == 1 and regexp.isRegexp(args[0])) return strArefRe(rt, recv, args[0], 0);
        const scope = rt.newScope();
        defer scope.release();
        // `to_int` on an index can allocate, so the receiver is read back afterwards.
        const held = scope.holdRef(recv);
        if (args.len == 2 and regexp.isRegexp(args[0])) {
            if (args[1].isString() or args[1].isSymbol()) return strArefReName(rt, recv, args[0], args[1]);
            const group = try toIndex(rt, args[1]);
            return strArefRe(rt, held.get(), args[0], group);
        }

        const total: i64 = @intCast(encoding.chars.Walker.init(recv.encodingIndex(), recv.coderange()).count(recv.cast(RString).slice()));

        var start: i64 = undefined;
        var want: i64 = 1;
        if (args.len == 1 and args[0].isLayout(.range)) {
            const bl = try RRange.begLen(rt, args[0], total) orelse return Value.qnil;
            start = bl.beg;
            want = bl.len;
        } else {
            start = try toIndex(rt, args[0]);
            if (start < 0) start += total;
            if (start < 0 or start > total) return Value.qnil;

            // `str[len]` is past the last character, but `str[len, n]` is the empty
            // string that starts where the string ends.
            if (args.len == 2) {
                want = try toIndex(rt, args[1]);
                if (want < 0) return Value.qnil;
            } else if (start == total) return Value.qnil;
        }

        const str = held.get();
        const w = encoding.chars.Walker.init(str.encodingIndex(), str.coderange());
        const bytes = str.cast(RString).slice();
        const off = w.offsetOf(bytes, @intCast(start));
        const take: usize = @intCast(@min(want, total - start));
        const len = w.offsetOf(bytes[off..], take);
        return substr(rt, str, off, len);
    }

    fn toIndex(rt: *Runtime, v: Value) Error!i64 {
        return RNumeric.toLong(rt, v);
    }

    fn strToI(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        if (args.len > 1) return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 0..1)", .{args.len});
        const base = if (args.len == 1) try toIndex(rt, args[0]) else 10;
        if (base < 0 or base == 1 or base > 36) return rt.raisef(rt.eArgumentError, "invalid radix {d}", .{base});
        return (try parseInteger(rt, recv, base, false)).?;
    }

    /// A negative base is the default when the string has no `0x`-style prefix.
    pub fn builtinStrToInum(rt: *Runtime, str: Value, base_arg: Value, strict: Value) Error!Value {
        const base = try toIndex(rt, base_arg);
        if (base < -36 or base == 1 or base > 36) return rt.raisef(rt.eArgumentError, "invalid radix {d}", .{@abs(base)});
        return (try parseInteger(rt, str, base, strict.isTruthy())) orelse Value.qnil;
    }

    pub fn builtinIntParseLenient(rt: *Runtime, str: Value, base_arg: Value) Error!Value {
        const base = try toIndex(rt, base_arg);
        if (base < 0 or base == 1 or base > 36) return rt.raisef(rt.eArgumentError, "invalid radix {d}", .{base});
        if (!startsNumber(str.cast(RString).slice(), @intCast(base))) return Value.qnil;
        return (try parseInteger(rt, str, base, false)).?;
    }

    fn startsNumber(bytes: []const u8, base_arg: u8) bool {
        var s = bytes;
        while (s.len > 0 and std.ascii.isWhitespace(s[0])) {
            if (s.len == 1) return false;
            s = s[1..];
        }
        if (s.len > 0 and (s[0] == '+' or s[0] == '-')) {
            if (s.len == 1) return false;
            s = s[1..];
        }
        var base = base_arg;
        const letter: u8 = if (s.len > 1 and s[0] == '0') std.ascii.toLower(s[1]) else 0;
        const prefix: u8 = switch (base) {
            0 => if (std.mem.indexOfScalar(u8, "xbod", letter) != null) letter else 0,
            2 => if (letter == 'b') letter else 0,
            8 => if (letter == 'o') letter else 0,
            10 => if (letter == 'd') letter else 0,
            16 => if (letter == 'x') letter else 0,
            else => 0,
        };
        if (prefix != 0) {
            if (s.len == 2) return false;
            s = s[2..];
            base = switch (prefix) {
                'x' => 16,
                'b' => 2,
                'o' => 8,
                else => 10,
            };
        } else if (base == 0) {
            base = if (letter != 0) 8 else 10;
        }
        if (s.len == 0) return false;
        if (s.len < bytes.len or s[0] == '0') return true;
        _ = std.fmt.charToDigit(s[0], base) catch return false;
        return true;
    }

    /// Strict returns nil for anything but a whole float; lenient reads the longest
    /// float prefix and returns 0.0 when there is none.
    pub fn builtinStrToDbl(rt: *Runtime, str: Value, strict: Value) Error!Value {
        if (!strict.isTruthy()) {
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(rt.mem);
            try floatPrefix(rt.mem, str.cast(RString).slice(), &buf);
            const d = std.fmt.parseFloat(f64, buf.items) catch 0.0;
            return Value.flonumFromDouble(d) orelse @import("numeric.zig").RFloat.init(rt, d);
        }
        const raw = std.mem.trim(u8, str.cast(RString).slice(), " \t\r\n\x0b\x0c");
        if (raw.len == 0) return Value.qnil;
        const body_start: usize = if (raw[0] == '+' or raw[0] == '-') 1 else 0;
        const is_hex = raw.len >= body_start + 2 and raw[body_start] == '0' and (raw[body_start + 1] == 'x' or raw[body_start + 1] == 'X');
        var in_hex_mantissa = is_hex;
        var clean: std.ArrayList(u8) = .empty;
        defer clean.deinit(rt.mem);
        for (raw, 0..) |ch, i| {
            if (is_hex and (ch == 'p' or ch == 'P')) in_hex_mantissa = false;
            if (ch == '_') {
                const ok = if (in_hex_mantissa)
                    i > body_start + 2 and i + 1 < raw.len and std.ascii.isHex(raw[i - 1]) and std.ascii.isHex(raw[i + 1])
                else
                    i > 0 and i + 1 < raw.len and std.ascii.isDigit(raw[i - 1]) and std.ascii.isDigit(raw[i + 1]);
                if (!ok) return Value.qnil;
                continue;
            }
            try clean.append(rt.mem, ch);
        }
        const s = clean.items;
        const body = if (s.len > 0 and (s[0] == '+' or s[0] == '-')) s[1..] else s;
        if (body.len == 0 or (!std.ascii.isDigit(body[0]) and body[0] != '.')) return Value.qnil;
        const d = std.fmt.parseFloat(f64, s) catch return Value.qnil;
        return Value.flonumFromDouble(d) orelse @import("numeric.zig").RFloat.init(rt, d);
    }

    /// Copies the float at the front of `bytes` into `out` without underscores, as
    /// `[sign]digits[.digits][e[sign]digits]`; `out` is "0" when there is none.
    fn floatPrefix(gpa: std.mem.Allocator, bytes: []const u8, out: *std.ArrayList(u8)) !void {
        const s = std.mem.trimStart(u8, bytes, " \t\r\n\x0b\x0c");
        var i: usize = 0;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) {
            try out.append(gpa, s[i]);
            i += 1;
        }
        const int_digits = try digitRun(gpa, s, &i, out);
        if (int_digits == 0) try out.append(gpa, '0');
        if (i + 1 < s.len and s[i] == '.' and std.ascii.isDigit(s[i + 1])) {
            try out.append(gpa, '.');
            i += 1;
            _ = try digitRun(gpa, s, &i, out);
        } else if (int_digits == 0) {
            out.items.len = 0;
            return out.append(gpa, '0');
        } else if (i < s.len and s[i] == '.' and exponentAt(s, i + 1)) {
            i += 1;
        }
        if (exponentAt(s, i)) {
            try out.append(gpa, 'e');
            i += 1;
            if (s[i] == '+' or s[i] == '-') {
                try out.append(gpa, s[i]);
                i += 1;
            }
            _ = try digitRun(gpa, s, &i, out);
        }
    }

    fn exponentAt(s: []const u8, i: usize) bool {
        if (i >= s.len or (s[i] != 'e' and s[i] != 'E')) return false;
        const j = if (i + 1 < s.len and (s[i + 1] == '+' or s[i + 1] == '-')) i + 2 else i + 1;
        return j < s.len and std.ascii.isDigit(s[j]);
    }

    /// Digits with single underscores between them; returns how many digits it took.
    fn digitRun(gpa: std.mem.Allocator, s: []const u8, i: *usize, out: *std.ArrayList(u8)) !usize {
        var n: usize = 0;
        while (i.* < s.len) {
            const c = s[i.*];
            if (std.ascii.isDigit(c)) {
                try out.append(gpa, c);
                n += 1;
            } else if (!(c == '_' and n > 0 and i.* + 1 < s.len and std.ascii.isDigit(s[i.* + 1]))) break;
            i.* += 1;
        }
        return n;
    }

    fn parseInteger(rt: *Runtime, str: Value, base: i64, strict: bool) Error!?Value {
        var mag: std.ArrayList(bignum.Digit) = .empty;
        defer mag.deinit(rt.mem);
        const negative = parseInt(rt.mem, str.cast(RString).slice(), base, strict, &mag) catch |err| switch (err) {
            error.Invalid => return null,
            error.OutOfMemory => return error.OutOfMemory,
        };
        return try bignum.RBignum.fromDigits(rt, mag.items, negative);
    }

    const ParseIntError = error{ Invalid, OutOfMemory };

    /// Fills `mag` with the magnitude's digits, least significant first, and answers
    /// whether it is negative.
    fn parseInt(gpa: std.mem.Allocator, bytes: []const u8, base_arg: i64, strict: bool, mag: *std.ArrayList(bignum.Digit)) ParseIntError!bool {
        var s = bytes;
        while (s.len > 0 and std.ascii.isWhitespace(s[0])) s = s[1..];
        var negative = false;
        if (s.len > 0 and (s[0] == '+' or s[0] == '-')) {
            negative = s[0] == '-';
            s = s[1..];
        }

        var base: u8 = if (base_arg > 0) @intCast(base_arg) else 0;
        const letter: u8 = if (s.len > 1 and s[0] == '0') std.ascii.toLower(s[1]) else 0;
        if (base == 0) {
            base = switch (letter) {
                'x' => 16,
                'b' => 2,
                'o' => 8,
                'd' => 10,
                // A bare leading `0` is octal, but it is a digit, not a prefix.
                else => if (s.len > 1 and s[0] == '0') 8 else if (base_arg < -1) @intCast(-base_arg) else 10,
            };
            if (std.mem.indexOfScalar(u8, "xbod", letter) != null) s = s[2..];
        } else if (letter == switch (base) {
            2 => @as(u8, 'b'),
            8 => 'o',
            10 => 'd',
            16 => 'x',
            else => 1, // no prefix to match
        }) s = s[2..];

        var values: std.ArrayList(u8) = .empty;
        defer values.deinit(gpa);
        var digits: usize = 0;
        var underscore = false;
        var rest: []const u8 = &.{};
        for (s, 0..) |c, i| {
            if (c == '_') {
                // Only between digits: not first, and never two in a row.
                if (digits == 0 or underscore) {
                    rest = s[i..];
                    break;
                }
                underscore = true;
                continue;
            }
            const d = std.fmt.charToDigit(c, base) catch {
                rest = s[i..];
                break;
            };
            underscore = false;
            digits += 1;
            try values.append(gpa, d);
        }
        try bignum.fromDigitValues(gpa, values.items, base, mag);
        if (strict) {
            if (digits == 0 or underscore) return error.Invalid;
            for (rest) |c| if (!std.ascii.isWhitespace(c)) return error.Invalid;
        }
        return negative;
    }

    /// `str.byteslice(start)` / `str.byteslice(start, len)` — a substring by *byte*
    /// offset, unlike `[]`, which counts characters. Cutting mid-character is allowed;
    /// the result's coderange is what `substr` derives from the bytes it kept.
    fn strByteslice(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        if (args.len == 0 or args.len > 2) {
            return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 1..2)", .{args.len});
        }
        const total: i64 = @intCast(recv.cast(RString).slice().len);
        const scope = rt.newScope();
        defer scope.release();
        const held = scope.holdRef(recv);

        if (args.len == 1 and args[0].isLayout(.range)) {
            const bl = try RRange.begLen(rt, args[0], total) orelse return Value.qnil;
            return byteSubstr(rt, held.get(), @intCast(bl.beg), @intCast(bl.len));
        }

        var start = try toIndex(rt, args[0]);
        if (start < 0) start += total;
        if (start < 0 or start > total) return Value.qnil;

        // `byteslice(n)` is the single byte at `n`; `byteslice(len, k)` is the empty
        // string that starts where the bytes end.
        var want: i64 = 1;
        if (args.len == 2) {
            want = try toIndex(rt, args[1]);
            if (want < 0) return Value.qnil;
        } else if (start == total) return Value.qnil;

        const off: usize = @intCast(start);
        const len: usize = @intCast(@min(want, total - start));
        return byteSubstr(rt, held.get(), off, len);
    }

    /// `str[re]` / `str[re, group]` — the matched text, and `$~` set either way.
    fn strArefRe(rt: *Runtime, recv: Value, re: Value, group: i64) Error!Value {
        const m = try regexp.RRegexp.matchAgainst(rt, re, recv, 0, false);
        if (m.isNil()) return Value.qnil;
        const md = m.cast(regexp.RMatchData);
        const n: i64 = @intCast(md.num_regs);
        const i = if (group < 0) group + n else group;
        if (i < 0 or i >= n or (group < 0 and i == 0)) return Value.qnil;
        return md.group(rt, @intCast(i));
    }

    fn strArefReName(rt: *Runtime, recv: Value, re: Value, name: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const name_h = scope.holdRef(name);
        const m = try regexp.RRegexp.matchAgainst(rt, re, recv, 0, false);
        if (m.isNil()) return Value.qnil;
        return regexp.mdAref(rt, m, name_h.get());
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
                return RString.initFrom(rt, needle, rt.cString);
            }
            i += w.charLen(hay[i..]);
        }
        return Value.qnil;
    }

    /// `String#bytes`
    pub fn strBytes(rt: *Runtime, recv: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const src = scope.hold(RString, recv);

        const arr = try RArray.init(rt, src.ptr().byteLen(), rt.cArray);
        // Nothing below allocates, so neither `arr` nor the slice can move.
        for (src.ptr().slice()) |b| arr.cast(RArray).pushPresized(rt.heap, Value.fromInt(b));
        return arr;
    }

    /// `String#chars`
    pub fn strChars(rt: *Runtime, recv: Value, grapheme: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const src = scope.hold(RString, recv);

        if (grapheme.isTruthy() and recv.encodingIndex() == .utf_8) {
            const bytes = src.ptr().slice();
            var n: usize = 0;
            var off: usize = 0;
            while (off < bytes.len) {
                off += regexp.graphemeClusterLen(bytes[off..]);
                n += 1;
            }
            const arr = scope.holdRef(try RArray.init(rt, n, rt.cArray));
            off = 0;
            for (0..n) |_| {
                const len = regexp.graphemeClusterLen(src.ptr().slice()[off..]);
                const piece = try substr(rt, src.get(), off, len);
                arr.get().cast(RArray).pushPresized(rt.heap, piece);
                off += len;
            }
            return arr.get();
        }

        const w = encoding.chars.Walker.init(recv.encodingIndex(), recv.coderange());
        const n = w.count(src.ptr().slice());
        const arr = scope.holdRef(try RArray.init(rt, n, rt.cArray));

        var off: usize = 0;
        for (0..n) |_| {
            // Both the receiver and the array can move under each character's
            // allocation, so the slice is re-derived every time round.
            const len = w.charLen(src.ptr().slice()[off..]);
            const piece = try substr(rt, src.get(), off, len);
            arr.get().cast(RArray).pushPresized(rt.heap, piece);
            off += len;
        }
        return arr.get();
    }

    /// `Primitive.rb_builtin_str_char_at_byte(str, off, grapheme)` — the
    /// character (or grapheme cluster) starting at byte `off`, or nil at end.
    pub fn builtinStrCharAtByte(rt: *Runtime, recv: Value, offset: Value, grapheme: Value) Error!Value {
        const off: usize = @intCast(offset.toInt());
        const bytes = recv.cast(RString).slice();
        if (off >= bytes.len) return Value.qnil;
        const len = if (grapheme.isTruthy() and recv.encodingIndex() == .utf_8)
            regexp.graphemeClusterLen(bytes[off..])
        else
            encoding.chars.Walker.init(recv.encodingIndex(), recv.coderange()).charLen(bytes[off..]);
        return substr(rt, recv, off, len);
    }

    /// `Primitive.rb_str_affix_p(str, affix, at_end)`, CRuby's `rb_str_start_with`
    /// and `rb_str_end_with` for one String affix: its bytes lead (or trail) `str`'s
    /// and meet the rest of `str` on a character boundary, so `"é"` neither starts
    /// nor ends with one of its bytes.
    pub fn builtinStrAffixP(rt: *Runtime, str: Value, affix: Value, at_end: Value) Error!Value {
        _ = try encoding.check(rt, str, affix);
        const s = str.cast(RString).slice();
        const a = affix.cast(RString).slice();
        if (a.len > s.len) return Value.qfalse;
        const w = encoding.chars.Walker.init(str.encodingIndex(), str.coderange());
        if (at_end.isTruthy()) {
            const off = s.len - a.len;
            if (!std.mem.eql(u8, s[off..], a)) return Value.qfalse;
            // Onigmo reads the byte at `off`, so an empty suffix cannot ask.
            if (w.single or a.len == 0) return Value.qtrue;
            const head = encoding.onig.c.onigenc_get_left_adjust_char_head(w.enc, s.ptr, s.ptr + off, s.ptr + s.len);
            return Value.fromBool(head == s.ptr + off);
        }
        if (!std.mem.eql(u8, s[0..a.len], a)) return Value.qfalse;
        var i: usize = 0;
        while (i < a.len) i += w.charLen(s[i..]);
        return Value.fromBool(i == a.len);
    }

    /// `Primitive.rb_str_index(str, sub, start)`: the byte offset of the first `sub`
    /// at or after byte `start`, which must be a character boundary.
    pub fn builtinStrIndex(rt: *Runtime, str: Value, sub: Value, start: Value) Error!Value {
        _ = try encoding.check(rt, str, sub);
        const s = str.cast(RString).slice();
        const n = sub.cast(RString).slice();
        const w = encoding.chars.Walker.init(str.encodingIndex(), str.coderange());
        var i: usize = @intCast(start.toInt());
        std.debug.assert(i <= s.len);
        while (i + n.len <= s.len) {
            if (std.mem.eql(u8, s[i .. i + n.len], n)) return Value.fromInt(@intCast(i));
            if (i == s.len) break;
            i += if (w.single) 1 else w.charLen(s[i..]);
        }
        return .qnil;
    }

    pub fn builtinStrCheckByteBoundary(rt: *Runtime, str: Value, pos_val: Value) Error!Value {
        const s = str.cast(RString).slice();
        const pos: usize = @intCast(pos_val.toInt());
        if (pos == 0 or pos == s.len) return .qnil;
        const w = encoding.chars.Walker.init(str.encodingIndex(), str.coderange());
        if (w.single) return .qnil;
        const head = encoding.onig.c.onigenc_get_left_adjust_char_head(w.enc, s.ptr, s.ptr + pos, s.ptr + s.len);
        if (@intFromPtr(head) != @intFromPtr(s.ptr + pos)) {
            return rt.raisef(rt.eIndexError, "offset {d} does not land on character boundary", .{pos});
        }
        return .qnil;
    }

    /// `Primitive.rb_str_rindex(str, sub, max_char)`: character offset of the last `sub`
    /// starting at or before character `max_char`.
    pub fn builtinStrRindex(rt: *Runtime, str: Value, sub: Value, max_char: Value) Error!Value {
        const s = str.cast(RString).slice();
        const w = encoding.chars.Walker.init(str.encodingIndex(), str.coderange());
        const pos_char: usize = @intCast(max_char.toInt());
        const max_byte = w.offsetOf(s, pos_char);
        return strRindexAtByte(rt, str, sub, max_byte, pos_char, false);
    }

    pub fn builtinStrByterindex(rt: *Runtime, str: Value, sub: Value, max_byte_val: Value) Error!Value {
        const max_byte: usize = @intCast(max_byte_val.toInt());
        return strRindexAtByte(rt, str, sub, max_byte, 0, true);
    }

    fn strRindexAtByte(
        rt: *Runtime,
        str: Value,
        sub: Value,
        max_byte: usize,
        pos_char: usize,
        return_bytes: bool,
    ) Error!Value {
        _ = try encoding.check(rt, str, sub);
        const s = str.cast(RString).slice();
        const n = sub.cast(RString).slice();
        if (n.len == 0) return Value.fromInt(@intCast(if (return_bytes) max_byte else pos_char));
        if (n.len > s.len) return .qnil;

        const w = encoding.chars.Walker.init(str.encodingIndex(), str.coderange());
        var i = max_byte;
        const limit = s.len - n.len;
        if (i > limit) {
            if (w.single) {
                i = limit;
            } else {
                while (i > limit) i = prevCharHead(w.enc, s, i) orelse return .qnil;
            }
        }
        while (true) {
            if (std.mem.eql(u8, s[i .. i + n.len], n)) {
                const out = if (return_bytes or w.single) i else w.count(s[0..i]);
                return Value.fromInt(@intCast(out));
            }
            if (i == 0) break;
            i = if (w.single) i - 1 else (prevCharHead(w.enc, s, i) orelse break);
        }
        return .qnil;
    }

    pub const max_capa: usize = 1 << 30;

    /// `Primitive.rb_str_new_capa(cap)`: an empty `String` whose inline buffer
    /// already has room for `cap` bytes.
    pub fn builtinStrNewCapa(rt: *Runtime, cap_v: Value) Error!Value {
        const cap = try RNumeric.toLong(rt, cap_v);
        if (cap < 0) return rt.raiseWith(rt.eArgumentError, "negative string size");
        if (cap > max_capa) return rt.raiseWith(rt.eArgumentError, "string size too big");
        return RString.initSizedBuffer(rt, @intCast(cap), rt.cString);
    }

    /// `Primitive.rb_str_set_len(str, len)` — cut `str` to its first `len` bytes in
    /// place, like CRuby's `rb_str_set_len`. `len` must be a character boundary no
    /// past the end. An embedded string keeps its `capa`, which is what sizes the cell.
    pub fn builtinStrSetLen(rt: *Runtime, recv: Value, len_arg: Value) Error!Value {
        try checkModify(rt, recv);
        const len: usize = @intCast(len_arg.toInt());
        const str = recv.cast(RString);
        std.debug.assert(len <= str.byteLen());
        if (str.isEvacuated()) str.ext().len = len else str.len = len;
        // Cutting at a boundary keeps 7-bit and valid strings so; a broken one may
        // have lost the bad bytes.
        if (recv.cachedCoderange() == .broken) recv.setCoderange(.unknown);
        return recv;
    }

    pub fn builtinStrAppendRaw(rt: *Runtime, dst: Value, src: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const held_dst = scope.holdRef(dst);
        // `appendRaw` can allocate before it copies, which would move `src` out from
        // under a slice of it.
        const bytes = try rt.mem.dupe(u8, src.cast(RString).slice());
        defer rt.mem.free(bytes);
        try RString.appendRaw(rt, held_dst.get(), bytes);
        if (held_dst.get().cachedCoderange() != .unknown) held_dst.get().setCoderange(.unknown);
        return held_dst.get();
    }

    /// A new String over `src`'s bytes `[off, off + len)`, which may split a
    /// multibyte character.
    pub fn byteSubstr(rt: *Runtime, src: Value, off: usize, len: usize) Error!Value {
        return substrInner(rt, src, off, len, false);
    }

    /// A new String over `src`'s bytes `[off, off + len)`, which must be
    /// character boundaries.
    pub fn substr(rt: *Runtime, src: Value, off: usize, len: usize) Error!Value {
        return substrInner(rt, src, off, len, true);
    }

    fn substrInner(rt: *Runtime, src: Value, off: usize, len: usize, char_aligned: bool) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const from = scope.hold(RString, src);

        const idx = src.encodingIndex();
        const cr = src.cachedCoderange();
        const out = try RString.initSizedBuffer(rt, len, rt.cString);

        // Derived only now, from the handle: the allocation above can move `src`.
        const bytes = from.ptr().slice()[off..][0..len];
        const dst: [*]u8 = @ptrFromInt(out.raw() + @sizeOf(RString));
        @memcpy(dst[0..len], bytes);
        out.cast(RString).len = len;
        out.setEncodingIndex(idx);
        out.setCoderange(if (char_aligned)
            substrCoderange(cr, bytes)
        else if (len == 0 or cr == .seven_bit)
            .seven_bit
        else
            .unknown);
        return out;
    }

    /// What a substring inherits. Cutting on character boundaries cannot break
    /// a valid string, but it can leave one with no high bytes at all.
    fn substrCoderange(src: encoding.CodeRange, bytes: []const u8) encoding.CodeRange {
        if (bytes.len == 0) return .seven_bit;
        return switch (src) {
            .seven_bit => .seven_bit,
            .valid => if (encoding.coderange.searchNonAscii(bytes) == null) .seven_bit else .valid,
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
        return RString.init(rt, text, rt.cString);
    }

    pub fn initialize(rt: *Runtime) !void {
        try rt.defineAllocFunc(rt.cString, stringAlloc);
        try rt.defineFrozenMethod(rt.cString, "freeze", strFreeze);
        try rt.defineFrozenMethod(rt.cString, "hash", strHash);
        try rt.defineFrozenMethod(rt.cString, "eql?", strEql);
        try rt.defineFrozenMethod(rt.cString, "==", strEq);
        try rt.defineFrozenMethod(rt.cString, "<=>", strCmp);
        try rt.defineFrozenMethod(rt.cString, "%", strFormat);
        try rt.defineFrozenMethod(rt.cString, "+", strPlus);
        try rt.defineFrozenMethod(rt.cString, "+@", strUplus);
        try rt.defineFrozenMethod(rt.cString, "-@", strUminus);
        try rt.defineFrozenMethod(rt.cString, "succ", strSucc);
        try rt.defineFrozenMethod(rt.cString, "succ!", strSuccBang);
        try rt.defineFrozenMethod(rt.cString, "length", strLength);
        try rt.defineFrozenMethod(rt.cString, "bytesize", strBytesize);
        try rt.defineFrozenMethod(rt.cString, "[]", strAref);
        try rt.defineFrozenMethod(rt.cString, "<<", strAppend);
        try rt.defineFrozenMethod(rt.cString, "byteslice", strByteslice);
        try rt.defineFrozenMethod(rt.cString, "to_i", strToI);
        try rt.defineFrozenMethod(rt.cString, "upcase", strUpcase);
        try rt.defineFrozenMethod(rt.cString, "upcase!", strUpcaseBang);
        try rt.defineFrozenMethod(rt.cString, "downcase", strDowncase);
        try rt.defineFrozenMethod(rt.cString, "downcase!", strDowncaseBang);
        try rt.defineFrozenMethod(rt.cString, "capitalize", strCapitalize);
        try rt.defineFrozenMethod(rt.cString, "capitalize!", strCapitalizeBang);
        try rt.defineFrozenMethod(rt.cString, "swapcase", strSwapcase);
        try rt.defineFrozenMethod(rt.cString, "swapcase!", strSwapcaseBang);
        try rt.defineFrozenMethod(rt.cString, "=~", strMatchOp);
        try rt.defineFrozenMethod(rt.cString, "match", strMatch);
        try rt.defineFrozenMethod(rt.cString, "match?", strMatchP);
        try rt.defineFrozenMethod(rt.cString, "sub", strSub);
        try rt.defineFrozenMethod(rt.cString, "gsub", strGsub);
        try rt.defineFrozenMethod(rt.cString, "dup", strDup);
        try rt.defineFrozenMethod(rt.cString, "to_sym", strToSym);
        try rt.defineFrozenMethod(rt.cString, "inspect", strInspect);
        try rt.defineFrozenMethod(rt.cString, "dump", strDump);
        try rt.defineFrozenMethod(rt.cString, "getbyte", strGetByte);
        try rt.defineFrozenMethod(rt.cString, "ord", strOrd);
        inline for (.{ .{ "===", "==" }, .{ "dedup", "-@" }, .{ "next", "succ" }, .{ "next!", "succ!" }, .{ "size", "length" }, .{ "intern", "to_sym" } }) |pair| {
            try rt.aliasMethod(rt.cString, try rt.intern(pair[0]), try rt.intern(pair[1]));
        }
    }

    const TrRange = struct { lo: u21, hi: u21 };

    /// A `tr`, `delete` or `squeeze` character set: a leading `^` negates, `\`
    /// escapes the next character, and `a-z` is a range.
    const TrSet = struct {
        negated: bool,
        ranges: std.ArrayList(TrRange) = .empty,

        fn deinit(self: *TrSet, gpa: std.mem.Allocator) void {
            self.ranges.deinit(gpa);
        }

        fn contains(self: TrSet, c: u21) bool {
            for (self.ranges.items) |r| if (c >= r.lo and c <= r.hi) return true;
            return false;
        }

        fn matches(self: TrSet, c: u21) bool {
            return self.contains(c) != self.negated;
        }

        /// Where `c` sits in the expanded set, the last place when it repeats; tr
        /// pairs that position with the replacement.
        fn lastIndexOf(self: TrSet, c: u21) ?usize {
            var off: usize = 0;
            var found: ?usize = null;
            for (self.ranges.items) |r| {
                if (c >= r.lo and c <= r.hi) found = off + (c - r.lo);
                off += @as(usize, r.hi - r.lo) + 1;
            }
            return found;
        }

        fn at(self: TrSet, i: usize) ?u21 {
            var off: usize = 0;
            for (self.ranges.items) |r| {
                const n = @as(usize, r.hi - r.lo) + 1;
                if (i < off + n) return @intCast(r.lo + (i - off));
                off += n;
            }
            return null;
        }

        fn last(self: TrSet) ?u21 {
            const items = self.ranges.items;
            return if (items.len == 0) null else items[items.len - 1].hi;
        }
    };

    /// `negatable` is false for tr's replacement, where `^` is an ordinary character.
    fn parseTrSet(rt: *Runtime, str: Value, negatable: bool) Error!TrSet {
        var cps: std.ArrayList(u21) = .empty;
        defer cps.deinit(rt.mem);
        const bytes = str.cast(RString).slice();
        if (str.encodingIndex() == .ascii_8bit) {
            for (bytes) |b| try cps.append(rt.mem, b);
        } else {
            const view = std.unicode.Utf8View.init(bytes) catch
                return rt.raisef(rt.eArgumentError, "invalid byte sequence in UTF-8", .{});
            var it = view.iterator();
            while (it.nextCodepoint()) |cp| try cps.append(rt.mem, cp);
        }

        const c = cps.items;
        var set: TrSet = .{ .negated = negatable and c.len > 1 and c[0] == '^' };
        errdefer set.deinit(rt.mem);
        var p: usize = if (set.negated) 1 else 0;
        while (p < c.len) {
            if (c[p] == '\\' and p + 1 < c.len) p += 1;
            const lo = c[p];
            var hi = lo;
            p += 1;
            if (p + 1 < c.len and c[p] == '-') {
                hi = c[p + 1];
                p += 2;
                if (lo > hi) {
                    if (lo < 0x80 and hi < 0x80) {
                        return rt.raisef(rt.eArgumentError, "invalid range \"{c}-{c}\" in string transliteration", .{ @as(u8, @intCast(lo)), @as(u8, @intCast(hi)) });
                    }
                    return rt.raisef(rt.eArgumentError, "invalid range in string transliteration", .{});
                }
            }
            try set.ranges.append(rt.mem, .{ .lo = lo, .hi = hi });
        }
        return set;
    }

    /// A String's characters: codepoints, or bytes for a binary or broken string.
    const CharIter = struct {
        s: []const u8,
        i: usize = 0,
        bytes: bool,

        fn init(str: Value) CharIter {
            const s = str.cast(RString).slice();
            return .{ .s = s, .bytes = str.encodingIndex() == .ascii_8bit or !std.unicode.utf8ValidateSlice(s) };
        }

        fn next(self: *CharIter) ?struct { c: u21, raw: []const u8 } {
            if (self.i >= self.s.len) return null;
            const n: usize = if (self.bytes) 1 else std.unicode.utf8ByteSequenceLength(self.s[self.i]) catch unreachable;
            const raw = self.s[self.i..][0..n];
            self.i += n;
            const c: u21 = if (self.bytes) raw[0] else std.unicode.utf8Decode(raw) catch unreachable;
            return .{ .c = c, .raw = raw };
        }
    };

    fn appendChar(gpa: std.mem.Allocator, out: *std.ArrayList(u8), c: u21, binary: bool) !void {
        if (binary and c < 0x100) return out.append(gpa, @intCast(c));
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(c, &buf) catch return error.OutOfMemory;
        try out.appendSlice(gpa, buf[0..n]);
    }

    /// `Primitive.rb_str_invalid_runs(str)` -> `[offset, length, ...]` for each run
    /// of invalid bytes, or nil when `str` is valid. A run is the part of a
    /// character that could still have been completed, or else one byte.
    pub fn builtinStrInvalidRuns(rt: *Runtime, str: Value) Error!Value {
        if (str.coderange() != .broken) return Value.qnil;
        var runs: std.ArrayList(usize) = .empty;
        defer runs.deinit(rt.mem);
        const s = str.cast(RString).slice();
        var i: usize = 0;
        while (i < s.len) {
            const p = utf8Prefix(s[i..]);
            if (p.complete) {
                i += p.len;
                continue;
            }
            const n = @max(p.len, 1);
            try runs.appendSlice(rt.mem, &.{ i, n });
            i += n;
        }
        const arr = try RArray.init(rt, runs.items.len, rt.cArray);
        for (runs.items) |v| arr.cast(RArray).pushPresized(rt.heap, Value.fromInt(@intCast(v)));
        return arr;
    }

    /// How many bytes at the front of `s` are a well-formed start of a UTF-8
    /// character, and whether they finish it. std has no helper for this: its
    /// validators reject a bad sequence without saying how much of it was good.
    fn utf8Prefix(s: []const u8) struct { len: usize, complete: bool } {
        const b0 = s[0];
        const need: usize = switch (b0) {
            0x00...0x7f => 1,
            0xc2...0xdf => 2,
            0xe0...0xef => 3,
            0xf0...0xf4 => 4,
            else => return .{ .len = 0, .complete = false },
        };
        const lo: u8 = switch (b0) {
            0xe0 => 0xa0,
            0xf0 => 0x90,
            else => 0x80,
        };
        const hi: u8 = switch (b0) {
            0xed => 0x9f,
            0xf4 => 0x8f,
            else => 0xbf,
        };
        var k: usize = 1;
        while (k < need) : (k += 1) {
            if (k >= s.len) return .{ .len = k, .complete = false };
            const b = s[k];
            const ok = if (k == 1) b >= lo and b <= hi else b >= 0x80 and b <= 0xbf;
            if (!ok) return .{ .len = k, .complete = false };
        }
        return .{ .len = need, .complete = true };
    }

    const BitOp = enum(u2) { count, set, clear, flip };

    /// Mask of the logical in-byte positions lo..hi. MSB-first numbering mirrors
    /// the run within the byte.
    fn bitRegionMask(lo: u3, hi: u3, lsb_first: bool) u8 {
        const m = (@as(u8, 0xff) >> (7 - hi)) & (@as(u8, 0xff) << lo);
        return if (lsb_first) m else @bitReverse(m);
    }

    fn applyBitMask(byte: *u8, mask: u8, op: BitOp) u64 {
        switch (op) {
            .count => return @popCount(byte.* & mask),
            .set => byte.* |= mask,
            .clear => byte.* &= ~mask,
            .flip => byte.* ^= mask,
        }
        return 0;
    }

    /// `Primitive.rb_str_bit_region(str, beg, len, lsb_first, op)` counts (op 0)
    /// or sets, clears or flips (1-3) the bits `[beg, beg + len)`, which the
    /// caller has bounds-checked; a mutation also needs an unfrozen `str`.
    /// Returns the count, or `str`.
    pub fn builtinStrBitRegion(rt: *Runtime, str: Value, beg_v: Value, len_v: Value, lsb_first_v: Value, op_v: Value) Error!Value {
        _ = rt;
        const op: BitOp = @fromBackingInt(@intCast(op_v.toInt()));
        const len: u64 = @intCast(len_v.toInt());
        if (op != .count) str.setCoderange(.unknown);
        if (len == 0) return if (op == .count) Value.fromInt(0) else str;
        const lsb_first = lsb_first_v.isTruthy();
        const bytes: []u8 = @constCast(str.cast(RString).slice());
        const first: u64 = @intCast(beg_v.toInt());
        const last = first + len - 1;
        const first_byte = first / 8;
        const last_byte = last / 8;
        const first_off: u3 = @intCast(first % 8);
        const last_off: u3 = @intCast(last % 8);

        var count: u64 = 0;
        if (first_byte == last_byte) {
            count = applyBitMask(&bytes[first_byte], bitRegionMask(first_off, last_off, lsb_first), op);
        } else {
            count += applyBitMask(&bytes[first_byte], bitRegionMask(first_off, 7, lsb_first), op);
            for (bytes[first_byte + 1 .. last_byte]) |*b| count += applyBitMask(b, 0xff, op);
            count += applyBitMask(&bytes[last_byte], bitRegionMask(0, last_off, lsb_first), op);
        }
        return if (op == .count) Value.fromInt(@intCast(count)) else str;
    }

    /// `Primitive.rb_str_bitwise(str, other, op)` replaces each byte of `str` with
    /// its NOT (op 0, `other` nil) or its AND, OR or XOR (1-3) with the byte of
    /// `other` at the same index. The caller checks lengths and frozenness.
    pub fn builtinStrBitwise(rt: *Runtime, str: Value, other: Value, op_v: Value) Error!Value {
        _ = rt;
        const dst: []u8 = @constCast(str.cast(RString).slice());
        str.setCoderange(.unknown);
        if (op_v.toInt() == 0) {
            for (dst) |*b| b.* = ~b.*;
            return str;
        }
        const src = other.cast(RString).slice();
        switch (op_v.toInt()) {
            1 => for (dst, src) |*d, s| {
                d.* &= s;
            },
            2 => for (dst, src) |*d, s| {
                d.* |= s;
            },
            else => for (dst, src) |*d, s| {
                d.* ^= s;
            },
        }
        return str;
    }

    /// `Primitive.rb_str_tr(str, from, to, squeeze)` -> a copy of `str` with the
    /// characters of `from` replaced by those of `to`, or nil when none was. An
    /// empty `to` deletes; `squeeze` collapses runs of one replacement.
    pub fn builtinStrTr(rt: *Runtime, str: Value, from: Value, to: Value, squeeze: Value) Error!Value {
        if (to.cast(RString).slice().len == 0) return trSets(rt, str, &.{from}, false);
        var src = try parseTrSet(rt, from, true);
        defer src.deinit(rt.mem);
        var repl = try parseTrSet(rt, to, false);
        defer repl.deinit(rt.mem);
        const last = repl.last().?;
        const binary = str.encodingIndex() == .ascii_8bit;

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(rt.mem);
        var modified = false;
        var save: ?u21 = null;
        var it = CharIter.init(str);
        while (it.next()) |ch| {
            const t: ?u21 = if (src.negated)
                (if (src.contains(ch.c)) null else last)
            else if (src.lastIndexOf(ch.c)) |i| repl.at(i) orelse last else null;
            if (t) |r| {
                modified = true;
                if (squeeze.isTruthy() and save == r) continue;
                save = r;
                try appendChar(rt.mem, &out, r, binary);
            } else {
                save = null;
                try out.appendSlice(rt.mem, ch.raw);
            }
        }
        if (!modified) return Value.qnil;
        return rt.newStringIn(out.items, str.encodingIndex());
    }

    /// `Primitive.rb_str_tr_sets(str, sets, squeeze)` -> a copy of `str` without
    /// the characters in every set, or with runs of them squeezed to one when
    /// `squeeze`; nil when nothing changed. No sets selects every character.
    pub fn builtinStrTrSets(rt: *Runtime, str: Value, sets: Value, squeeze: Value) Error!Value {
        return trSets(rt, str, sets.cast(RArray).slice(), squeeze.isTruthy());
    }

    fn trSets(rt: *Runtime, str: Value, set_strs: []const Value, squeeze: bool) Error!Value {
        var sets: std.ArrayList(TrSet) = .empty;
        defer {
            for (sets.items) |*set| set.deinit(rt.mem);
            sets.deinit(rt.mem);
        }
        for (set_strs) |v| {
            var set = try parseTrSet(rt, v, true);
            sets.append(rt.mem, set) catch |err| {
                set.deinit(rt.mem);
                return err;
            };
        }

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(rt.mem);
        var modified = false;
        var prev: ?u21 = null;
        var it = CharIter.init(str);
        outer: while (it.next()) |ch| {
            defer prev = ch.c;
            for (sets.items) |set| {
                if (!set.matches(ch.c)) {
                    try out.appendSlice(rt.mem, ch.raw);
                    continue :outer;
                }
            }
            if (squeeze and prev != ch.c) {
                try out.appendSlice(rt.mem, ch.raw);
                continue;
            }
            modified = true;
        }
        if (!modified) return Value.qnil;
        return rt.newStringIn(out.items, str.encodingIndex());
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

    /// `Primitive.rb_str_sub(str, pat, repl)`: the substituted copy, or nil when
    /// nothing matched.
    pub fn builtinStrSub(rt: *Runtime, recv: Value, pat: Value, repl: Value) Error!Value {
        return regexp.subst(rt, recv, pat, repl, false);
    }

    pub fn builtinStrGsub(rt: *Runtime, recv: Value, pat: Value, repl: Value) Error!Value {
        return regexp.subst(rt, recv, pat, repl, true);
    }

    /// `Primitive.rb_str_scan(str, pattern)` -> every match, as `scan` without a block.
    pub fn builtinStrScan(rt: *Runtime, recv: Value, arg: Value) Error!Value {
        return regexp.scan(rt, recv, arg);
    }

    fn strToSym(rt: *Runtime, recv: Value) Error!Value {
        if (recv.coderange() == .broken) {
            const scope = rt.newScope();
            defer scope.release();
            const enc_name = recv.encodingIndex().inspectName();
            const shown = scope.holdRef(try strInspect(rt, recv));
            return rt.raisef(rt.eEncodingError, "invalid symbol in encoding {s} :{s}", .{
                enc_name,
                shown.get().cast(RString).slice(),
            });
        }
        return rt.internDynamicValueWithEncoding(recv.cast(RString).slice(), recv.encodingIndex());
    }

    fn strCopy(rt: *Runtime, recv: Value) Error!Value {
        return try RString.initFrom(rt, recv, rt.realClassOf(recv));
    }

    /// A subclass or a string with ivars goes the `Object#dup` way, through
    /// `initialize_dup`.
    fn strDup(rt: *Runtime, recv: Value) Error!Value {
        const shape = recv.header().shape();
        const bare = rt.realClassOf(recv) == rt.cString and
            (shape.layout == .none or rt.shared.shapes.at(shape.id).fieldCount() == 0);
        if (bare) return strCopy(rt, recv);
        const id = try rt.intern("initialize_dup");
        const scope = rt.newScope();
        defer scope.release();
        const orig = scope.holdRef(recv);
        const d = scope.holdRef(try RClass.classAllocate(rt, rt.realClassOf(orig.get())));
        _ = try object.objInitCopy(rt, d.get(), orig.get());
        _ = try rt.funcall(d.get(), id, &.{orig.get()});
        return d.get();
    }

    /// `String#+@`: a mutable version of the string — a copy when it is frozen, and
    /// otherwise the string itself, uncopied. Not the same as `dup`, which copies
    /// either way. CRuby's `str_uplus` also copies a "chilled" string, a state with
    /// no analogue here.
    fn strUplus(rt: *Runtime, recv: Value) Error!Value {
        if (!recv.isFrozen()) return recv;
        return strCopy(rt, recv);
    }

    /// `String#-@`: the interned copy for a plain String. A subclass instance or one
    /// with ivars is only frozen, copied first when it isn't already.
    fn strUminus(rt: *Runtime, recv: Value) Error!Value {
        if (fstring.isBare(rt, recv)) return fstring.intern(rt, recv);
        if (recv.isFrozen()) return recv;
        const scope = rt.newScope();
        defer scope.release();
        const copy = scope.holdRef(try strCopy(rt, recv));
        try object.freeze(rt, copy.get());
        return copy.get();
    }

    /// `String#succ`, CRuby's `str_succ`.
    fn strSucc(rt: *Runtime, recv: Value) Error!Value {
        const idx = recv.encodingIndex();
        const enc = encoding.onig.encodingFor(idx);
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(rt.mem);
        try buf.appendSlice(rt.mem, recv.cast(RString).slice());
        try succInPlace(rt.mem, &buf, enc);
        return rt.newStringIn(buf.items, idx);
    }

    fn strSuccBang(rt: *Runtime, recv: Value) Error!Value {
        try checkModify(rt, recv);
        const idx = recv.encodingIndex();
        const enc = encoding.onig.encodingFor(idx);
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(rt.mem);
        try buf.appendSlice(rt.mem, recv.cast(RString).slice());
        try succInPlace(rt.mem, &buf, enc);

        const scope = rt.newScope();
        defer scope.release();
        const held = scope.hold(RString, recv);
        if (held.ptr().isEvacuated()) held.ptr().ext().len = 0 else held.ptr().len = 0;
        try RString.appendRaw(rt, held.get(), buf.items);
        if (held.get().cachedCoderange() != .unknown) held.get().setCoderange(.unknown);
        return held.get();
    }

    /// `Primitive.rb_str_split(str, pattern, limit)` -> the pieces, as `split`
    /// without a block.
    pub fn builtinStrSplit(rt: *Runtime, recv: Value, pattern: Value, limit: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const str_h = scope.holdRef(recv);
        const pat_h = scope.holdRef(pattern);
        const n = try toIndex(rt, limit);
        return regexp.split(rt, str_h.get(), pat_h.get(), n);
    }

    /// `String#=~`, `#match`, `#match?`. The argument is the pattern, so these
    /// are the `Regexp` methods with the operands the other way round; a String
    /// pattern is compiled on the spot, as CRuby does.
    fn strMatchOp(rt: *Runtime, recv: Value, arg: Value) Error!Value {
        if (arg.isString()) return rt.raisef(rt.eTypeError, "type mismatch: String given", .{});
        if (!regexp.isRegexp(arg)) return rt.callRuby(arg, "=~", &.{recv});
        return regexp.reverseMatch(rt, arg, recv, 0, .offset);
    }

    fn strMatch(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        if (args.len == 0 or args.len > 2) {
            return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 1..2)", .{args.len});
        }
        const scope = rt.newScope();
        defer scope.release();
        const recv_h = scope.holdRef(recv);
        const pat_h = scope.holdRef(args[0]);
        const pos_h = if (args.len == 2) scope.holdRef(args[1]) else null;
        const blk_h = scope.holdRef(rt.vm.ec.passed_block);

        const re_h = scope.holdRef(try regexp.toRegexp(rt, pat_h.get(), recv_h.get()));
        const id_match = try rt.intern("match");
        const m = if (pos_h) |p|
            try rt.funcall(re_h.get(), id_match, &.{ recv_h.get(), p.get() })
        else
            try rt.funcall(re_h.get(), id_match, &.{recv_h.get()});
        if (!m.isNil() and !blk_h.get().isNil()) {
            return rt.vm.callBlock(blk_h.get(), &.{m});
        }
        return m;
    }

    fn strMatchP(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        if (args.len == 0 or args.len > 2) {
            return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 1..2)", .{args.len});
        }
        const scope = rt.newScope();
        defer scope.release();
        const recv_h = scope.holdRef(recv);
        const pat_h = scope.holdRef(args[0]);
        const pos = if (args.len == 2) try toIndex(rt, args[1]) else 0;
        return regexp.reverseMatch(rt, pat_h.get(), recv_h.get(), pos, .boolean);
    }

    /// `String#upcase`, `#downcase`, `#capitalize`, `#swapcase`
    fn strUpcase(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return caseMap(rt, recv, .upcase, args, false);
    }

    fn strUpcaseBang(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return caseMap(rt, recv, .upcase, args, true);
    }

    fn strDowncase(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return caseMap(rt, recv, .downcase, args, false);
    }

    fn strDowncaseBang(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return caseMap(rt, recv, .downcase, args, true);
    }

    fn strCapitalize(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return caseMap(rt, recv, .capitalize, args, false);
    }

    fn strCapitalizeBang(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return caseMap(rt, recv, .capitalize, args, true);
    }

    fn strSwapcase(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return caseMap(rt, recv, .swapcase, args, false);
    }

    fn strSwapcaseBang(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return caseMap(rt, recv, .swapcase, args, true);
    }

    fn strOrd(rt: *Runtime, recv: Value) Error!Value {
        const bytes = recv.cast(RString).slice();
        if (bytes.len == 0) return rt.raiseWith(rt.eArgumentError, "empty string");
        const idx = recv.encodingIndex();
        const cp = encoding.onig.mbcToCode(bytes, idx) catch |err| switch (err) {
            error.InvalidByteSequence => return rt.raisef(rt.eArgumentError, "invalid byte sequence in {s}", .{idx.name()}),
            else => |e| return e,
        };
        return Value.fromInt(@intCast(cp));
    }

    pub fn builtinStrDowncaseFold(rt: *Runtime, s: Value) Error!Value {
        if (!s.isString()) return rt.raiseWith(rt.eTypeError, "expected String");
        const idx = s.encodingIndex();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(rt.mem);
        const changed = encoding.onig.caseMap(rt.mem, &out, s.cast(RString).slice(), idx, .downcase_fold, .{}) catch |err| switch (err) {
            error.InvalidByteSequence => return s,
            else => |e| return e,
        };
        if (!changed) return s;
        return rt.newStringIn(out.items, idx);
    }

    const CaseOptions = struct {
        op: encoding.onig.Op,
        ascii: bool = false,
        tailoring: encoding.onig.Tailoring = .{},
    };

    const CaseOptionName = enum { turkic, lithuanian, ascii, fold };

    fn caseOptionName(rt: *Runtime, v: Value) ?CaseOptionName {
        if (!v.isSymbol()) return null;
        return std.meta.stringToEnum(CaseOptionName, rt.symName(v));
    }

    /// The mapping options: `:ascii`, `:fold` (downcase only), or `:turkic` and
    /// `:lithuanian` in either order.
    fn caseOptions(rt: *Runtime, op: encoding.onig.Op, args: []const Value) Error!CaseOptions {
        var opts: CaseOptions = .{ .op = op };
        if (args.len == 0) return opts;
        if (args.len > 2) return rt.raiseWith(rt.eArgumentError, "too many options");
        const first = caseOptionName(rt, args[0]);
        switch (first orelse .ascii) {
            .turkic, .lithuanian => |n| {
                opts.tailoring.turkic = n == .turkic;
                opts.tailoring.lithuanian = n == .lithuanian;
                if (args.len == 2) {
                    const want: CaseOptionName = if (n == .turkic) .lithuanian else .turkic;
                    if (caseOptionName(rt, args[1]) != want) return rt.raiseWith(rt.eArgumentError, "invalid second option");
                    opts.tailoring = .{ .turkic = true, .lithuanian = true };
                }
                return opts;
            },
            else => {},
        }
        if (args.len > 1) return rt.raiseWith(rt.eArgumentError, "too many options");
        switch (first orelse return rt.raiseWith(rt.eArgumentError, "invalid option")) {
            .ascii => opts.ascii = true,
            .fold => {
                if (op != .downcase) return rt.raiseWith(rt.eArgumentError, "option :fold only allowed for downcasing");
                opts.op = .downcase_fold;
            },
            else => unreachable,
        }
        return opts;
    }

    /// `:ascii` mapping, which leaves every non-ASCII byte as it is.
    fn asciiCaseMap(mem: std.mem.Allocator, out: *std.ArrayList(u8), bytes: []const u8, op: encoding.onig.Op) !bool {
        try out.ensureUnusedCapacity(mem, bytes.len);
        var changed = false;
        for (bytes, 0..) |b, i| {
            const mapped = switch (op) {
                .upcase => std.ascii.toUpper(b),
                .downcase, .downcase_fold => std.ascii.toLower(b),
                .capitalize => if (i == 0) std.ascii.toUpper(b) else std.ascii.toLower(b),
                .swapcase => if (std.ascii.isUpper(b)) std.ascii.toLower(b) else std.ascii.toUpper(b),
            };
            changed = changed or mapped != b;
            out.appendAssumeCapacity(mapped);
        }
        return changed;
    }

    fn caseMap(rt: *Runtime, recv: Value, op: encoding.onig.Op, args: []const Value, bang: bool) Error!Value {
        const opts = try caseOptions(rt, op, args);
        if (bang) try checkModify(rt, recv);
        const idx = recv.encodingIndex();
        // A string with no cased characters is the common case, so the mapper
        // reports whether it wrote anything different and we copy on no.
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(rt.mem);
        const bytes = recv.cast(RString).slice();
        const changed = if (opts.ascii)
            try asciiCaseMap(rt.mem, &out, bytes, opts.op)
        else
            encoding.onig.caseMap(rt.mem, &out, bytes, idx, opts.op, opts.tailoring) catch |err| switch (err) {
                error.InvalidByteSequence => return rt.raisef(rt.eArgumentError, "input string invalid", .{}),
                else => |e| return e,
            };
        if (!changed) return if (bang) Value.qnil else initFrom(rt, recv, rt.cString);
        if (bang) {
            const scope = rt.newScope();
            defer scope.release();
            const held = scope.hold(RString, recv);
            if (held.ptr().isEvacuated()) held.ptr().ext().len = 0 else held.ptr().len = 0;
            try RString.appendRaw(rt, held.get(), out.items);
            if (held.get().cachedCoderange() != .unknown) held.get().setCoderange(.unknown);
            return held.get();
        }
        return rt.newStringIn(out.items, idx);
    }

    fn strInspect(rt: *Runtime, recv: Value) Error!Value {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(rt.mem);
        try inspectInto(rt.mem, &out, recv.cast(RString).slice(), recv.encodingIndex());
        return rt.newStringIn(out.items, .utf_8);
    }

    fn strDump(rt: *Runtime, recv: Value) Error!Value {
        const idx = recv.encodingIndex();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(rt.mem);
        try dumpInto(rt.mem, &out, recv.cast(RString).slice(), idx);
        return rt.newStringIn(out.items, idx);
    }

    /// `rb_str_dump` walks bytes, not characters: everything outside printable
    /// ASCII is `\xNN`, except a well-formed UTF-8 character, which is `\u`.
    fn dumpInto(mem: std.mem.Allocator, out: *std.ArrayList(u8), bytes: []const u8, idx: encoding.Enc) error{OutOfMemory}!void {
        const onig = encoding.onig;
        const enc = onig.encodingFor(idx);
        var buf: [16]u8 = undefined;

        try out.append(mem, '"');
        var p: usize = 0;
        while (p < bytes.len) {
            const c = bytes[p];
            p += 1;
            const short: u8 = switch (c) {
                '"', '\\' => c,
                '\n' => 'n',
                '\r' => 'r',
                '\t' => 't',
                0x0c => 'f',
                0x0b => 'v',
                0x08 => 'b',
                0x07 => 'a',
                0x1b => 'e',
                '#' => if (p < bytes.len and (bytes[p] == '$' or bytes[p] == '@' or bytes[p] == '{')) '#' else 0,
                else => 0,
            };
            if (short != 0) {
                try out.appendSlice(mem, &.{ '\\', short });
                continue;
            }
            if (std.ascii.isPrint(c)) {
                try out.append(mem, c);
                continue;
            }
            if (idx == .utf_8 and c > 0x7f) {
                if (onig.preciseLen(enc, bytes[p - 1 ..]) == .char) {
                    const n = onig.preciseLen(enc, bytes[p - 1 ..]).char;
                    const cc = enc.mbc_to_code.?(bytes.ptr + p - 1, bytes.ptr + bytes.len, enc);
                    p += n - 1;
                    try out.appendSlice(mem, if (cc <= 0xffff)
                        (std.fmt.bufPrint(&buf, "\\u{X:0>4}", .{cc}) catch unreachable)
                    else
                        (std.fmt.bufPrint(&buf, "\\u{{{X}}}", .{cc}) catch unreachable));
                    continue;
                }
            }
            try out.appendSlice(mem, (std.fmt.bufPrint(&buf, "\\x{X:0>2}", .{c}) catch unreachable));
        }
        try out.append(mem, '"');
    }

    fn strGetByte(rt: *Runtime, recv: Value, i: Value) Error!Value {
        var pos = try toIndex(rt, i);

        const total: i64 = @intCast(recv.cast(RString).slice().len);

        if (pos < 0) {
            pos += total;
        }
        if (pos < 0 or total <= pos) {
            return Value.qnil;
        }
        const byte = recv.cast(RString).slice()[@bitCast(pos)];
        return Value.fromInt(byte);
    }

    pub fn inspectInto(mem: std.mem.Allocator, out: *std.ArrayList(u8), bytes: []const u8, idx: encoding.Enc) error{OutOfMemory}!void {
        const onig = encoding.onig;
        const enc = onig.encodingFor(idx);
        const unicode = idx == .utf_8;

        try out.append(mem, '"');
        var p: usize = 0;
        // Start of the run not yet copied: runs that need no escape go in whole.
        var prev: usize = 0;
        // Room for the longest escape, `\\u{10FFFF}`.
        var buf: [16]u8 = undefined;
        while (p < bytes.len) {
            const n = switch (onig.preciseLen(enc, bytes[p..])) {
                .char => |len| len,
                .needmore, .invalid => {
                    try out.appendSlice(mem, bytes[prev..p]);
                    // A broken character shows as its bytes, a code unit at a time.
                    var k = @min(enc.min_enc_len, bytes.len - p);
                    while (k > 0) : (k -= 1) {
                        try out.appendSlice(mem, (std.fmt.bufPrint(&buf, "\\x{X:0>2}", .{bytes[p]}) catch unreachable));
                        p += 1;
                    }
                    prev = p;
                    continue;
                },
            };
            const c = enc.mbc_to_code.?(bytes.ptr + p, bytes.ptr + bytes.len, enc);
            p += n;

            // `"` and `\` always, and `#` where it would start an interpolation.
            if ((c == '"' or c == '\\' or (c == '#' and startsInterpolation(enc, bytes[p..])))) {
                try out.appendSlice(mem, bytes[prev .. p - n]);
                try out.append(mem, '\\');
                prev = p - n;
                continue;
            }

            const short: u8 = switch (c) {
                '\n' => 'n',
                '\r' => 'r',
                '\t' => 't',
                0x0c => 'f',
                0x0b => 'v',
                0x08 => 'b',
                0x07 => 'a',
                0x1b => 'e',
                else => 0,
            };
            if (short != 0) {
                try out.appendSlice(mem, bytes[prev .. p - n]);
                try out.appendSlice(mem, &.{ '\\', short });
                prev = p;
                continue;
            }

            // U+0085 (NEXT LINE) is printable to Onigmo but not to `[[:print:]]`,
            // so CRuby escapes it (Bug #16842).
            const printable = (unicode and c != 0x85 and enc.is_code_ctype.?(c, onig.c.ONIGENC_CTYPE_PRINT, enc) != 0) or
                (c < 0x80 and std.ascii.isPrint(@intCast(c)));
            if (printable) continue;

            try out.appendSlice(mem, bytes[prev .. p - n]);
            const esc = if (unicode)
                (if (c < 0x7f and std.ascii.isPrint(@intCast(c)))
                    (std.fmt.bufPrint(&buf, "{c}", .{@as(u8, @intCast(c))}) catch unreachable)
                else if (c < 0x10000)
                    (std.fmt.bufPrint(&buf, "\\u{X:0>4}", .{c}) catch unreachable)
                else
                    (std.fmt.bufPrint(&buf, "\\u{{{X}}}", .{c}) catch unreachable))
            else if (c < 0x100)
                (std.fmt.bufPrint(&buf, "\\x{X:0>2}", .{c}) catch unreachable)
            else
                (std.fmt.bufPrint(&buf, "\\x{{{X}}}", .{c}) catch unreachable);
            try out.appendSlice(mem, esc);
            prev = p;
        }
        try out.appendSlice(mem, bytes[prev..]);
        try out.append(mem, '"');
    }

    fn startsInterpolation(enc: *const encoding.onig.c.OnigEncodingType, rest: []const u8) bool {
        if (rest.len == 0) return false;
        switch (encoding.onig.preciseLen(enc, rest)) {
            .char => {},
            else => return false,
        }
        const cc = enc.mbc_to_code.?(rest.ptr, rest.ptr + rest.len, enc);
        return cc == '$' or cc == '@' or cc == '{';
    }

    fn strFormat(rt: *Runtime, recv: Value, arg: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const fmt_h = scope.holdRef(recv);
        const arg_h = scope.holdRef(arg);
        // CRuby's `rb_str_format_m`: an Array argument (or `#to_ary`) *is* the argument
        // list, so `"%s-%s" % [a, b]` fills both directives rather than printing the Array.
        if (arg_h.get().isArray()) {
            return @import("sprintf.zig").formatArgs(rt, fmt_h.get(), .{ .array = arg_h });
        }
        const id_to_ary = try rt.intern("to_ary");
        if (try object.RObject.checkRespondTo(rt, arg_h.get(), rt.id2sym(id_to_ary))) {
            const converted = try rt.dispatch(id_to_ary, arg_h.get(), &.{});
            if (!converted.isNil()) {
                if (!converted.isArray()) {
                    return rt.raisef(rt.eTypeError, "can't convert {s} into Array ({s}#to_ary gives {s})", .{
                        rt.nameOfClassOf(arg_h.get()),
                        rt.nameOfClassOf(arg_h.get()),
                        rt.nameOfClassOf(converted),
                    });
                }
                const ary_h = scope.holdRef(converted);
                return @import("sprintf.zig").formatArgs(rt, fmt_h.get(), .{ .array = ary_h });
            }
        }
        return @import("sprintf.zig").formatArgs(rt, fmt_h.get(), .{ .single = arg_h });
    }

    pub fn init(rt: *Runtime, bytes: []const u8, class: Value) !Value {
        return initWith(rt, bytes, class, false, .utf_8);
    }

    pub fn initFrozen(rt: *Runtime, bytes: []const u8, class: Value) !Value {
        return initWith(rt, bytes, class, true, .utf_8);
    }

    pub fn initIn(rt: *Runtime, bytes: []const u8, class: Value, enc: encoding.Enc) !Value {
        return initWith(rt, bytes, class, false, enc);
    }

    /// A frozen literal in the encoding its source file was written in.
    pub fn initFrozenIn(rt: *Runtime, bytes: []const u8, class: Value, enc: encoding.Enc) !Value {
        return initWith(rt, bytes, class, true, enc);
    }

    fn initWith(rt: *Runtime, bytes: []const u8, class: Value, frozen: bool, enc: encoding.Enc) !Value {
        const scope = rt.newScope();
        defer scope.release();
        const cls = scope.holdRef(class);

        // One cell holds the whole string: header + inline chars.
        const words = try rt.heap.allocCell(RString.cellSize(bytes.len));
        const obj: *RString = @ptrCast(words.ptr);
        obj.* = .{
            .header = .{ .bits = .{ .layout = .string, .payload = .{ .string = .{ .encoding = enc } } }, .class = cls.get() },
            .len = bytes.len,
            .capa = bytes.len,
        };
        const dst: [*]u8 = @ptrFromInt(@intFromPtr(obj) + @sizeOf(RString));
        @memcpy(dst[0..bytes.len], bytes);
        const v = Value.fromHeapPtr(obj);
        if (frozen) v.freeze(rt);
        return v;
    }

    pub fn initSizedBuffer(rt: *Runtime, size: usize, class: Value) !Value {
        const scope = rt.newScope();
        defer scope.release();
        const cls = scope.holdRef(class);

        // One cell holds the whole string: header + inline chars.
        const words = try rt.heap.allocCell(RString.cellSize(size));
        const obj: *RString = @ptrCast(words.ptr);
        obj.* = .{
            .header = .{ .bits = .{ .layout = .string, .payload = .{ .string = .{ .encoding = .utf_8 } } }, .class = cls.get() },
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
    pub fn initFrom(rt: *Runtime, src: Value, class: Value) !Value {
        return copyOf(rt, src, class, false);
    }

    /// `initFrom`, frozen — what a `Regexp` keeps as its source.
    pub fn initFrozenFrom(rt: *Runtime, src: Value, class: Value) !Value {
        return copyOf(rt, src, class, true);
    }

    fn copyOf(rt: *Runtime, src: Value, class: Value, frozen: bool) !Value {
        const scope = rt.newScope();
        defer scope.release();
        const from = scope.hold(RString, src);
        const cls = scope.holdRef(class);

        const len = from.ptr().byteLen();
        const enc = src.encodingIndex();
        const cr = src.cachedCoderange();
        const words = try rt.heap.allocCell(RString.cellSize(len));
        const obj: *RString = @ptrCast(words.ptr);
        obj.* = .{
            .header = .{ .bits = .{ .layout = .string, .payload = .{ .string = .{ .encoding = enc } } }, .class = cls.get() },
            .len = len,
            .capa = len,
        };
        const dst: [*]u8 = @ptrFromInt(@intFromPtr(obj) + @sizeOf(RString));
        @memcpy(dst[0..len], from.ptr().slice());
        // Same bytes, same encoding, so the source's answer still holds.
        obj.header.bits.payload.string.coderange = cr;
        const v = Value.fromHeapPtr(obj);
        if (frozen) v.freeze(rt);
        return v;
    }

    /// Total heap-cell size for a string of `len` bytes, rounded up so the
    /// next object stays aligned.
    pub fn cellSize(len: usize) usize {
        return std.mem.alignForward(usize, @sizeOf(RString) + len, @alignOf(RString));
    }

    pub fn slice(self: *const RString) []const u8 {
        if (self.isEvacuated()) return self.ext().slice();
        const base: [*]const u8 = @ptrCast(self);
        return (base + @sizeOf(RString))[0..self.len];
    }

    pub fn evacuate(rt: *Runtime, recv: Value) !void {
        if (recv.cast(RString).isEvacuated()) return;

        const scope = rt.newScope();
        defer scope.release();
        const held = scope.hold(RString, recv);

        const orig_len = held.ptr().len;
        // The backing buffer is over-allocated from birth (doubling), so the append
        // that usually triggers evacuation, and the ones after it, land in place.
        const buf = scope.holdRef(try RString.initBuffer(rt, held.get(), grownCapacity(1, orig_len)));

        const obj = held.ptr();
        rt.heap.writeRef(held.get(), @ptrCast(&obj.len), buf.get());
        obj.header.bits.payload.string.evacuated = 1;
    }
};

const testing = std.testing;
const RClass = @import("class.zig").RClass;

test "== and hash agree about which encodings make two strings different" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Two contracts, checked together the way a `Hash` relies on them:
    //   * Identical ASCII bytes are equal whatever they are tagged, and so must
    //     hash alike or a `Hash` keyed on one would miss the other.
    //   * Identical high bytes tagged UTF-8 and binary are two different strings,
    //     and the hash has to separate them or the `Hash` collapses two live keys
    //     into one.
    const agree = try vm.evalString(mem, "a = 'a'; a_bin = 'a'.b;" ++
        " hi = \"\\xc3\\xa9\".b; hi_utf8 = \"\\xc3\\xa9\";" ++
        " [a == a_bin, a.hash == a_bin.hash, !(hi == hi_utf8), !(hi.hash == hi_utf8.hash)]");
    for (agree.cast(RArray).slice()) |v| try testing.expectEqual(Value.qtrue, v);
}

test "String#hash reads the bytes it is given" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Content, not identity: two separate strings with the same bytes hash alike, and
    // a difference in any byte — or in how many there are — separates them.
    const bytes = try vm.evalString(mem,
        \\a = "abc"
        \\b = a.dup
        \\[!a.equal?(b), a.hash == b.hash,
        \\ !("abc".hash == "abd".hash),
        \\ !("abc".hash == "ab".hash),
        \\ "".hash == "".hash,
        \\ !("".hash == "a".hash),
        \\ "abc".hash.is_a?(Integer)]
    );
    for (bytes.cast(RArray).slice()) |v| try testing.expectEqual(Value.qtrue, v);
}

const Process = @import("process.zig").Process;

test "String#<=> converts with to_str or negates the other side's <=>" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\s = Object.new; def s.to_str; "aaa"; end
        \\c = Object.new; def c.<=> x; -1; end
        \\inv = Object.new; def inv.<=> x; x <=> self; end
        \\bad = Object.new; def bad.to_str; 1; end
        \\err = begin; "abc" <=> bad; rescue => e; e.message; end
        \\["abc" <=> s, "abc" <=> c, "abc" <=> inv, "abc" <=> Object.new, err].inspect
    );
    try testing.expectEqualStrings(
        \\[1, 1, nil, nil, "can't convert Object into String (Object#to_str gives Integer)"]
    , out.cast(RString).slice());
}

test "String's alias names share one method, and bytes and chars yield to a block" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\pairs = [[:===, :==], [:dedup, :-@], [:next, :succ], [:next!, :succ!], [:size, :length], [:intern, :to_sym]]
        \\same = pairs.all? { |a, b| String.instance_method(a) == String.instance_method(b) }
        \\s = +"ab"
        \\seen = []
        \\[same, s.bytes { |b| seen << b }.equal?(s), s.chars { |c| seen << c }.equal?(s), seen, s.bytes, s.chars].inspect
    );
    try testing.expectEqualStrings(
        \\[true, true, true, [97, 98, "a", "b"], [97, 98], ["a", "b"]]
    , out.cast(RString).slice());
}

test "String#dup of a subclass or a string with ivars goes through initialize_dup, and clone keeps singleton mixins" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\module M; def m = :m; end
        \\module P; def m = [:p, super]; end
        \\class S < String
        \\  def initialize_copy o
        \\    @copied = o
        \\  end
        \\end
        \\s = S.new "abc"
        \\class << s; include M; prepend P; end
        \\t = +"x"
        \\t.instance_variable_set :@a, 1
        \\d = s.dup
        \\[d, d.instance_variable_get(:@copied).equal?(s), t.dup.instance_variable_get(:@a), s.clone.m, "a".freeze.send(:initialize).frozen?].inspect
    );
    try testing.expectEqualStrings(
        \\["", true, 1, [:p, :m], true]
    , out.cast(RString).slice());
}

test "String#* takes any long count and refuses a result too long to hold" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\errs = [-(2**63), 2**62, 2**64].map { |n| begin; "abc" * n; rescue => e; [e.class, e.message]; end }
        \\["" * (2**63 - 1), "ab" * 2, errs].inspect
    );
    try testing.expectEqualStrings(
        \\["", "abab", [[ArgumentError, "negative argument"], [ArgumentError, "argument too big"], [RangeError, "bignum too big to convert into 'long'"]]]
    , out.cast(RString).slice());
}

test "String#+ derives the result encoding and range from its operands" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // 7-bit ASCII added to a binary string yields binary, not the UTF-8 the old
    // `initSizedBuffer` used to stamp on everything — and the high byte leaves it
    // valid-but-not-7-bit.
    const mixed = try vm.evalString(mem, "s = 'abc' + \"\\xff\".dup.force_encoding('BINARY'); [s.encoding.name, s.valid_encoding?, s.ascii_only?]");
    const parts = mixed.cast(RArray).slice();
    try testing.expectEqualStrings("ASCII-8BIT", parts[0].cast(RString).slice());
    try testing.expectEqual(Value.qtrue, parts[1]); // valid_encoding?
    try testing.expectEqual(Value.qfalse, parts[2]); // ascii_only?

    // Two 7-bit operands stay 7-bit, which `ascii_only?` reports.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "('abc' + 'abc').ascii_only?"));

    // Two non-ASCII strings in different encodings have no result to give.
    const ex = try vm.expectRaises(mem, vm.eCompatibilityError(), "'caf\xc3\xa9' + \"\\xff\".dup.force_encoding('BINARY')");
    try testing.expectEqualStrings("incompatible character encodings: UTF-8 and BINARY (ASCII-8BIT)", ex.getMessage().?.slice());
}

test "a substring inherits the encoding" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ s = "a\xc3\xa9caf\xc3\xa9"
        \\ head = s.byteslice(0, 3)
        \\ middle = s.byteslice(3, 3)
        \\ bad = "\xff\xff"
        \\ s.valid_encoding? && !s.ascii_only? &&
        \\   head.encoding.name == "UTF-8" && head.valid_encoding? && !head.ascii_only? &&
        \\   middle == "caf" && middle.ascii_only? &&
        \\   !bad.valid_encoding? &&
        \\   !bad.byteslice(0, 1).valid_encoding?
    ));
}

test "chars and bytes survive a collection under every allocation" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const cs = try vm.evalString(mem, "x = 'a\xc3\xa9\xe6\xbc\xa2'; x.chars");

    try testing.expectEqual(3, cs.cast(RArray).len());
    try testing.expectEqualStrings("a", cs.cast(RArray).slice()[0].cast(RString).slice());
    try testing.expectEqualStrings("\xc3\xa9", cs.cast(RArray).slice()[1].cast(RString).slice());
    try testing.expectEqualStrings("\xe6\xbc\xa2", cs.cast(RArray).slice()[2].cast(RString).slice());

    const bs = try vm.evalString(mem, "x = 'a\xc3\xa9\xe6\xbc\xa2'; x.bytes");
    try testing.expectEqual(6, bs.cast(RArray).len());
    try testing.expectEqual(0xa2, bs.cast(RArray).slice()[5].toInt());
}

test "a new string is tagged UTF-8" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqualStrings("UTF-8", (try vm.evalString(mem, "'hi'.encoding.name")).cast(RString).slice());
}

test "string chars are inline: cell size grows with length" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const scope = vm.scope();
    defer scope.release();
    const short = scope.holdRef(try vm.evalString(mem, "'hi'"));
    const long = scope.holdRef(try vm.evalString(mem, "'a considerably longer string'"));
    try testing.expect(object.sizeOf(long.get()) > object.sizeOf(short.get()));
    try testing.expectEqual(RString.cellSize(2), object.sizeOf(short.get()));

    // The chars sit immediately after the header, in the same cell.
    const s = short.get().cast(RString);
    const at_offset: [*]const u8 = @ptrFromInt(@intFromPtr(s) + @sizeOf(RString));
    try testing.expectEqualStrings("hi", at_offset[0..s.len]);
}

test "String#+@ copies a frozen string and answers a mutable one, or hands back the string itself" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = (try vm.evalString(mem,
        \\frozen = "abc".freeze
        \\thawed = +frozen
        \\thawed << "d"
        \\mutable = "xyz".dup
        \\[thawed, thawed.frozen?, thawed.equal?(frozen), (+mutable).equal?(mutable)]
    )).cast(RArray);

    // The copy is mutable, which is the whole point of the method.
    try testing.expectEqualStrings("abcd", (try v.get(0)).cast(RString).slice());
    try testing.expectEqual(Value.qfalse, try v.get(1));
    try testing.expectEqual(Value.qfalse, try v.get(2));
    // Already mutable: answers `self`, where `dup` would have made a copy.
    try testing.expectEqual(Value.qtrue, try v.get(3));
}

test "String#to_i reads the leading integer the way CRuby does" {
    const expectInts = @import("array.zig").expectInts;
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Whitespace and a sign lead; anything else ends the number, and no number is 0.
    // A prefix only counts when it names the base, and underscores sit between digits.
    try expectInts(&.{ 42, -42, 42, 0, 42, 0, 1000, 1, 0, 1, 0, 19, 17, 3 }, try vm.evalString(mem,
        \\[" 42", "-42", "+42", "- 42", "42abc", "abc", "1_000", "1__000", "_1", "1_",
        \\ "0x1A", "0d19", "017", "3.7"].map { |s| s.to_i }
    ));
    try expectInts(&.{ 26, 26, 5, 15, 15, 1295 }, try vm.evalString(mem,
        \\["1A".to_i(16), "0x1a".to_i(16), "0b101".to_i(2), "0o17".to_i(8), "0_17".to_i(8), "zz".to_i(36)]
    ));
    // Base 0 reads the base off the prefix; a bare leading 0 is octal.
    try expectInts(&.{ 26, 3, 15, 15, 42, 19, -16 }, try vm.evalString(mem,
        \\["0x1A", "0b11", "0o17", "017", "42", "0d19", "-0x10"].map { |s| s.to_i(0) }
    ));
    try expectInts(&.{ 4611686018427387903, -4611686018427387904 }, try vm.evalString(mem,
        \\["4611686018427387903".to_i, "-4611686018427387904".to_i]
    ));

    const ex = try vm.expectRaises(mem, vm.eArgumentError(), "\"1\".to_i(1)");
    try testing.expectEqualStrings("invalid radix 1", ex.getMessage().?.slice());
    _ = try vm.expectRaises(mem, vm.eArgumentError(), "\"1\".to_i(37)");
    _ = try vm.expectRaises(mem, vm.eTypeError(), "\"1\".to_i(\"x\")");
}

test "Integer() parses a String strictly and converts everything else" {
    const expectInts = @import("array.zig").expectInts;
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try expectInts(&.{ 42, 3, -3, 42, 26, 15, 1000, 35, 3, 3 }, try vm.evalString(mem,
        \\[Integer(42), Integer(3.99), Integer(-3.99), Integer("  42  "), Integer("0x1A"),
        \\ Integer("017"), Integer("1_000"), Integer("z", 36), Integer("11", 2), Integer("11", -2)]
    ));
    // `to_int` first, then `to_str`, then `to_i`.
    try expectInts(&.{ 7, 5, 8 }, try vm.evalString(mem,
        \\a = Object.new; def a.to_int = 7
        \\b = Object.new; def b.to_str = "0b101"
        \\c = Object.new; def c.to_i = 8
        \\[Integer(a), Integer(b), Integer(c)]
    ));

    // Anything but whitespace around the number is refused, where `to_i` stops short.
    inline for (.{ "42abc", "", "1__0", "_1", "1_", "4 2", "0x", "12.5", "-" }) |bad| {
        const ex = try vm.expectRaises(mem, vm.eArgumentError(), "Integer(\"" ++ bad ++ "\")");
        try testing.expectEqualStrings("invalid value for Integer(): \"" ++ bad ++ "\"", ex.getMessage().?.slice());
    }
    const cases = [_]struct { src: []const u8, msg: []const u8 }{
        .{ .src = "Integer(nil)", .msg = "can't convert nil into Integer" },
        .{ .src = "Integer(Object.new)", .msg = "can't convert Object into Integer" },
    };
    for (cases) |c| {
        const ex = try vm.expectRaises(mem, vm.eTypeError(), c.src);
        try testing.expectEqualStrings(c.msg, ex.getMessage().?.slice());
    }
    const base = try vm.expectRaises(mem, vm.eArgumentError(), "Integer(42, 16)");
    try testing.expectEqualStrings("base specified for non string value", base.getMessage().?.slice());
    _ = try vm.expectRaises(mem, vm.eArgumentError(), "Integer(\"1\", 37)");
}

test "end_with? takes Strings only, matched at the back on a character boundary" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\def t
        \\  yield
        \\rescue => e
        \\  [e.class, e.message]
        \\end
        \\o = Object.new
        \\def o.to_str = "lo"
        \\["hello".end_with?("lo"), "hello".end_with?("x", "llo"), "hello".end_with?(""), "hello".end_with?, "".end_with?(""),
        \\ "lo".end_with?("hello"), "héllo".end_with?("éllo"), "é".end_with?("\xA9"), "aé".end_with?("é"), "hello".end_with?(o),
        \\ t { "a".end_with?(1) }, t { "a".end_with?(nil) }, t { "a".end_with?(/a/) }].inspect
    );
    try testing.expectEqualStrings(
        \\[true, true, true, false, true, false, true, false, true, true, [TypeError, "no implicit conversion of Integer into String"], [TypeError, "no implicit conversion of nil into String"], [TypeError, "no implicit conversion of Regexp into String"]]
    , v.cast(RString).slice());
}

test "start_with? takes Strings and Regexps, at a character boundary and anchored at the front" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A broken first byte is not a prefix of "é", and a Regexp that only matches
    // later leaves `$~` nil.
    const v = try vm.evalString(mem,
        \\def t
        \\  yield
        \\rescue => e
        \\  [e.class, e.message]
        \\end
        \\o = Object.new
        \\def o.to_str = "he"
        \\r = ["hello".start_with?("he"), "hello".start_with?("x", "hel"), "hello".start_with?, "hello".start_with?(""), "".start_with?(""),
        \\ "hi".start_with?("hii"), "é".start_with?("\xC3"), "éa".start_with?("é"), "hello".start_with?(o),
        \\ t { "a".start_with?(1) }, t { "a".start_with?(nil) }]
        \\m1 = "hello".start_with?(/l+/)
        \\d1 = $~
        \\m2 = "hello".start_with?(/h(e)/)
        \\d2 = $~ && $~[1]
        \\m3 = "xab".start_with?(/ab/)
        \\d3 = $~
        \\[r, m1, d1, m2, d2, m3, d3, "hello".start_with?(/z/, "he")].inspect
    );
    try testing.expectEqualStrings(
        \\[[true, true, false, true, true, false, false, true, true, [TypeError, "no implicit conversion of Integer into String"], [TypeError, "no implicit conversion of nil into String"]], false, nil, true, "e", false, nil, true]
    , v.cast(RString).slice());
}

test "String#[] and Array#[] take a Range, counted in characters for a String" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\def t
        \\  yield
        \\rescue => e
        \\  [e.class, e.message]
        \\end
        \\s = "hello.config"
        \\a = [1, 2, 3, 4, 5]
        \\u = "héllo"
        \\[s[-6..-1], s[0..4], s[0...4], s[6..], s[..4], s[12..], s[13..], s[-20..2], s[3..1], s[0..-20], s[2..100],
        \\ u[1..2], u[-3..], u[0...1], a[1..2], a[-2..], a[..1], a[5..], a[6..], a[3..1], a[1...-1], a[-9..1], a[1..2.5],
        \\ t { s[nil..nil] }, t { s[1..(2**64)] }].inspect
    );
    try testing.expectEqualStrings(
        \\["config", "hello", "hell", "config", "hello", "", nil, nil, "", "", "llo.config", "él", "llo", "h", [2, 3], [4, 5], [1, 2], [], nil, [], [2, 3, 4], nil, [2, 3], "hello.config", [RangeError, "bignum too big to convert into 'long'"]]
    , v.cast(RString).slice());
}

test "String#inspect escapes controls, quotes and broken or binary bytes" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Quotes, backslashes and the `#` that would start an interpolation; the short
    // escapes; other controls as \u; printable Unicode as is, U+0085 not; broken
    // bytes as \x; a binary high byte as \x.
    const v = try vm.evalString(mem,
        \\["say \"hi\"", "back\\slash", "\#{x}", "\#$x", "\#@x", "#x", "a#", "\n\r\t\f\v\b\a\e", "\0\x01\x7f",
        \\ "héllo 日本 😀", "\u0085", "\xff", "ab\xe3\x81", "\xff\x00a".dup.force_encoding("ASCII-8BIT"),
        \\ "a\xffb".dup.force_encoding("US-ASCII")].map { |s| s.inspect }.join(" ")
    );
    try testing.expectEqualStrings(
        \\"say \"hi\"" "back\\slash" "\#{x}" "\#$x" "\#@x" "#x" "a#" "\n\r\t\f\v\b\a\e" "\u0000\u0001\u007F" "héllo 日本 😀" "\u0085" "\xFF" "ab\xE3\x81" "\xFF\x00a" "a\xFFb"
    , v.cast(RString).slice());
}

test "String#dump escapes every byte outside printable ASCII, UTF-8 characters as \\u" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\["say \"hi\"", "back\\slash", "\#{x}", "\#$x", "\#@x", "#x", "a#", "\n\r\t\f\v\b\a\e", "\0\x01\x7f",
        \\ "héllo 日本 😀", "\u0085", "\xff", "ab\xe3\x81", "\xff\x00a".b, "caf\xe9".b,
        \\ "".b].map { |s| s.dump }.join(" ") + " " + ["é".dump.encoding, "é".b.dump.encoding].inspect
    );
    try testing.expectEqualStrings(
        \\"say \"hi\"" "back\\slash" "\#{x}" "\#$x" "\#@x" "#x" "a#" "\n\r\t\f\v\b\a\e" "\x00\x01\x7F" "h\u00E9llo \u65E5\u672C \u{1F600}" "\u0085" "\xFF" "ab\xE3\x81" "\xFF\x00a" "caf\xE9" "" [#<Encoding:UTF-8>, #<Encoding:BINARY (ASCII-8BIT)>]
    , v.cast(RString).slice());
}

test "String#[]= replaces characters in place by index, start and length, or range" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\def t
        \\  yield
        \\rescue => e
        \\  [e.class, e.message]
        \\end
        \\s = +"héllo"
        \\a = []
        \\x = s.dup; x[1, 2] = "EE"; a << x
        \\x = s.dup; x[-2, 5] = "!"; a << x
        \\x = s.dup; x[5, 0] = "+"; a << x
        \\x = s.dup; x[0] = "J"; a << x
        \\x = s.dup; x[1..2] = "-"; a << x
        \\x = s.dup; x[3..] = ""; a << x
        \\x = s.dup; x[0, 1] = x; a << x
        \\x = s.dup; x[5] = "!"; a << x
        \\x = s.dup; x[1...-1] = "_"; a << x
        \\a << t { s.dup[6, 1] = "x" } << t { s.dup[0, -1] = "x" } << t { s.dup[-6] = "x" } << t { s.dup[7..8] = "x" }
        \\a << t { s.dup[nil] = "x" } << t { s.dup[0] = 1 } << (s.dup[1, 1] = "Z")
        \\a.inspect
    );
    try testing.expectEqualStrings(
        \\["hEElo", "hél!", "héllo+", "Jéllo", "h-lo", "hél", "hélloéllo", "héllo!", "h_o", [IndexError, "index 6 out of string"], [IndexError, "negative length -1"], [IndexError, "index -6 out of string"], [RangeError, "7..8 out of range"], [TypeError, "no implicit conversion of nil into Integer"], [TypeError, "no implicit conversion of Integer into String"], "Z"]
    , v.cast(RString).slice());
}

test "String#ljust pads on the right in characters, repeating and truncating the pad" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    vm.setRelaxed();

    const v = try vm.evalString(mem,
        \\def t
        \\  yield
        \\rescue => e
        \\  [e.class, e.message]
        \\end
        \\o = Object.new
        \\def o.to_int = 6
        \\s = Object.new
        \\def s.to_str = "-"
        \\["abc".ljust(6), "abc".ljust(2), "abc".ljust(-1), "abc".ljust(8, "12"), "abc".ljust(7, "123"), "é".ljust(3, "ü"),
        \\ "ab".ljust(o, s), "ab".ljust(5.9), "x".freeze.ljust(1).frozen?,
        \\ t { "a".ljust(3, "") }, t { "a".ljust(nil) }, t { "a".ljust(3, 1) }].inspect
    );
    try testing.expectEqualStrings(
        \\["abc   ", "abc", "abc", "abc12121", "abc1231", "éüü", "ab----", "ab   ", false, [ArgumentError, "zero width padding"], [TypeError, "no implicit conversion of nil into Integer"], [TypeError, "no implicit conversion of Integer into String"]]
    , v.cast(RString).slice());
}

test "String#* converts its count like NUM2LONG, and Float#ceil rounds up" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    vm.setRelaxed();

    const v = try vm.evalString(mem,
        \\def t
        \\  yield
        \\rescue => e
        \\  [e.class, e.message]
        \\end
        \\o = Object.new
        \\def o.to_int = 2
        \\b = Object.new
        \\def b.to_int = "x"
        \\[2.5.ceil, -2.5.ceil, 3.0.ceil, -0.5.ceil, 1e20.ceil, "ab" * 3, "ab" * 0, "é" * 2, "ab" * 2.7, "ab" * o,
        \\ t { "a" * -1 }, t { "a" * "2" }, t { "a" * nil }, t { "a" * 2**64 }, t { "a" * b }, t { "a" * true }].inspect
    );
    try testing.expectEqualStrings(
        \\[3, -2, 3, 0, 100000000000000000000, "ababab", "", "éé", "abab", "abab", [ArgumentError, "negative argument"], [TypeError, "no implicit conversion of String into Integer"], [TypeError, "no implicit conversion of nil into Integer"], [RangeError, "bignum too big to convert into 'long'"], [TypeError, "can't convert Object into Integer (Object#to_int gives String)"], [TypeError, "no implicit conversion of true into Integer"]]
    , v.cast(RString).slice());
}

const OnigEnc = *const encoding.onig.c.OnigEncodingType;
const Neighbor = enum { not_char, found, wrapped };
const mbc_maxlen = encoding.onig.c.ONIGENC_CODE_TO_MBC_MAXLEN;

fn charLenAt(enc: OnigEnc, bytes: []const u8) ?usize {
    return switch (encoding.onig.preciseLen(enc, bytes)) {
        .char => |n| n,
        else => null,
    };
}

fn codepointOf(enc: OnigEnc, p: []const u8) u32 {
    return enc.mbc_to_code.?(p.ptr, p.ptr + p.len, enc);
}

fn isCtype(enc: OnigEnc, code: u32, ctype: c_uint) bool {
    return enc.is_code_ctype.?(code, ctype, enc) != 0;
}

fn prevCharHead(enc: OnigEnc, bytes: []const u8, at: usize) ?usize {
    if (at == 0) return null;
    const head = enc.left_adjust_char_head.?(bytes.ptr, bytes.ptr + at - 1, bytes.ptr + bytes.len, enc);
    return @intFromPtr(head) - @intFromPtr(bytes.ptr);
}

/// Step the character filling `p` by one, `up` or down, staying the same width.
/// CRuby's `enc_succ_char` and `enc_pred_char`.
fn stepChar(enc: OnigEnc, p: []u8, up: bool) Neighbor {
    if (enc.min_enc_len > 1) {
        if (charLenAt(enc, p) == null) return .not_char;
        var code = codepointOf(enc, p);
        if (up) code += 1 else {
            if (code == 0) return .not_char;
            code -= 1;
        }
        const l = enc.code_to_mbclen.?(code, enc);
        if (l <= 0) return .not_char;
        if (l != p.len) return .wrapped;
        _ = enc.code_to_mbc.?(code, p.ptr, enc);
        return if (charLenAt(enc, p) == null) .not_char else .found;
    }
    const wrap: u8 = if (up) 0xff else 0x00;
    const fill: u8 = if (up) 0x00 else 0xff;
    while (true) {
        var i = p.len;
        while (i > 0 and p[i - 1] == wrap) : (i -= 1) p[i - 1] = fill;
        if (i == 0) return .wrapped;
        i -= 1;
        if (up) p[i] += 1 else p[i] -= 1;
        const r = encoding.onig.preciseLen(enc, p);
        switch (r) {
            .char => |l| {
                if (l == p.len) return .found;
                @memset(p[l..], wrap);
            },
            .invalid => if (i < p.len - 1) {
                var len2 = p.len - 1;
                while (len2 > 0) : (len2 -= 1) {
                    if (encoding.onig.preciseLen(enc, p[0..len2]) != .invalid) break;
                }
                @memset(p[len2 + 1 ..], wrap);
            },
            .needmore => {},
        }
    }
}

/// Step an alphanumeric `p` within its run (`a`..`z`, `0`..`9`, ...), or wrap it to
/// the start of the run and leave in `carry` what carries out. CRuby's
/// `enc_succ_alnum_char`.
fn succAlnumChar(enc: OnigEnc, p: []u8, carry: *[mbc_maxlen]u8) Neighbor {
    const DIGIT = encoding.onig.c.ONIGENC_CTYPE_DIGIT;
    const ALPHA = encoding.onig.c.ONIGENC_CTYPE_ALPHA;
    const first = codepointOf(enc, p);
    const ctype: c_uint = if (isCtype(enc, first, DIGIT)) DIGIT else if (isCtype(enc, first, ALPHA)) ALPHA else return .not_char;

    var save: [mbc_maxlen]u8 = undefined;
    @memcpy(save[0..p.len], p);
    // One gap is skipped, like U+03A2 between the Greek capitals.
    for (0..2) |_| {
        if (stepChar(enc, p, true) == .found and isCtype(enc, codepointOf(enc, p), ctype)) return .found;
    }
    @memcpy(p, save[0..p.len]);

    var range: usize = 1;
    while (true) {
        @memcpy(save[0..p.len], p);
        if (stepChar(enc, p, false) != .found or !isCtype(enc, codepointOf(enc, p), ctype)) {
            @memcpy(p, save[0..p.len]);
            break;
        }
        range += 1;
    }
    if (range == 1) return .not_char;

    @memcpy(carry[0..p.len], p);
    if (ctype == DIGIT) _ = stepChar(enc, carry[0..p.len], true);
    return .wrapped;
}

fn succInPlace(mem: std.mem.Allocator, buf: *std.ArrayList(u8), enc: OnigEnc) !void {
    if (buf.items.len == 0) return;
    var carry: [mbc_maxlen]u8 = undefined;
    carry[0] = 1;
    var carry_len: usize = 1;
    var carry_pos: usize = 0;
    var neighbor: Neighbor = .found;
    var last_alnum: ?usize = null;
    var found_alnum = false;

    const bytes = buf.items;
    var s = bytes.len;
    while (prevCharHead(enc, bytes, s)) |at| {
        s = at;
        if (neighbor == .not_char) if (last_alnum) |la| {
            const stop = if (std.ascii.isAlphabetic(bytes[la]))
                std.ascii.isDigit(bytes[s])
            else if (std.ascii.isDigit(bytes[la]))
                std.ascii.isAlphabetic(bytes[s])
            else
                false;
            if (stop) break;
        };
        const l = charLenAt(enc, bytes[s..]) orelse continue;
        neighbor = succAlnumChar(enc, bytes[s..][0..l], &carry);
        switch (neighbor) {
            .not_char => continue,
            .found => return,
            .wrapped => last_alnum = s,
        }
        found_alnum = true;
        carry_pos = s;
        carry_len = l;
    }

    if (!found_alnum) {
        s = bytes.len;
        while (prevCharHead(enc, bytes, s)) |at| {
            s = at;
            const l = charLenAt(enc, bytes[s..]) orelse continue;
            var tmp: [mbc_maxlen]u8 = undefined;
            @memcpy(tmp[0..l], bytes[s..][0..l]);
            switch (stepChar(enc, tmp[0..l], true)) {
                .found => {
                    @memcpy(bytes[s..][0..l], tmp[0..l]);
                    return;
                },
                .wrapped => @memcpy(bytes[s..][0..l], tmp[0..l]),
                .not_char => {},
            }
            // Wrapped to all zeroes: on to the next valid character.
            if (charLenAt(enc, bytes[s..][0..l]) != l) _ = stepChar(enc, bytes[s..][0..l], true);
            carry_pos = s;
        }
    }
    try buf.insertSlice(mem, carry_pos, carry[0..carry_len]);
}

test "String#sub! and #gsub! edit in place and return nil when nothing matched" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\t = +"aa"
        \\u = +"hello"
        \\v = +"a.b.c"
        \\frozen = begin
        \\  "abc".freeze.sub!("z", "y")
        \\rescue FrozenError => e
        \\  e.class
        \\end
        \\[t.sub!("a", "a"), u.gsub!(/l/) { |m| m.upcase }, u.sub!(/x/, ""), u.gsub!(/q/) { 1 },
        \\ v.gsub!(".", "-"), v.sub!("-", "+"), v, frozen].inspect
    );
    try testing.expectEqualStrings("[\"aa\", \"heLLo\", nil, nil, \"a+b-c\", \"a+b-c\", \"a+b-c\", FrozenError]", v.cast(RString).slice());
}

test "String#replace takes the other string's bytes and encoding, and to_str returns self" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\s = (+"abc").force_encoding("BINARY")
        \\same = s.replace("é")
        \\x = "x"
        \\[same.equal?(s), s, s.encoding, (+"xyz").replace("q"), x.to_str.equal?(x)].inspect
    );
    try testing.expectEqualStrings("[true, \"é\", #<Encoding:UTF-8>, \"q\", true]", v.cast(RString).slice());
}

test "String#b returns a binary copy, a plain String even from a subclass" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\class S < String; end
        \\s = S.new("x")
        \\src = "é"
        \\c = src.b
        \\c << "z"
        \\[c, c.encoding, src, src.encoding, s.b.class, "a".freeze.b.frozen?, "\xFF".b].inspect
    );
    try testing.expectEqualStrings("[\"\\xC3\\xA9z\", #<Encoding:BINARY (ASCII-8BIT)>, \"é\", #<Encoding:UTF-8>, String, false, \"\\xFF\"]", v.cast(RString).slice());
}

test "String.new copies its source, takes encoding: and capacity:, and is empty binary without one" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\class S < String; end
        \\src = +"src"
        \\cp = String.new(src)
        \\cp << "!"
        \\grown = String.new
        \\grown << "é"
        \\bad = begin
        \\  String.new(nil)
        \\rescue TypeError => e
        \\  e.message
        \\end
        \\[String.new, String.new.encoding, src, cp, S.new("x").class, String.new("abc", encoding: "BINARY").encoding,
        \\ String.new(capacity: 10).encoding, grown.encoding, bad].inspect
    );
    try testing.expectEqualStrings("[\"\", #<Encoding:BINARY (ASCII-8BIT)>, \"src\", \"src!\", S, #<Encoding:BINARY (ASCII-8BIT)>, #<Encoding:BINARY (ASCII-8BIT)>, #<Encoding:UTF-8>, \"no implicit conversion of nil into String\"]", v.cast(RString).slice());
}

test "bytes of a string that was appended to in place" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\s = +"a"
        \\s << "b"
        \\s.bytes.inspect
    );
    try testing.expectEqualStrings("[97, 98]", out.cast(RString).slice());
}

test "String#delete_prefix and delete_prefix! strip a matching prefix" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    vm.setRelaxed();

    const out = try vm.evalString(mem,
        \\f = "hello".freeze
        \\m = +"hello"
        \\r1 = m.delete_prefix!("he")
        \\r2 = m.delete_prefix!("no")
        \\r3 = m.delete_prefix!("")
        \\bad = begin; "a".delete_prefix(1); rescue TypeError => e; e.class; end
        \\frz = begin; f.delete_prefix!("he"); rescue FrozenError => e; e.class; end
        \\[f.delete_prefix("he"), f.delete_prefix("he").frozen?, f.delete_prefix("no"), f.delete_prefix("no").frozen?,
        \\ f.delete_prefix("no").equal?(f), "éa".delete_prefix("é"), "é".delete_prefix("\xC3"),
        \\ r1, m, r2, r3, bad, frz].inspect
    );
    try testing.expectEqualStrings(
        \\["llo", false, "hello", false, false, "a", "é", "llo", "llo", nil, nil, TypeError, FrozenError]
    , out.cast(RString).slice());
}

test "String#delete and delete! remove matching characters" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\m = +"hello"
        \\r1 = m.delete!("l")
        \\r2 = m.delete!("z")
        \\noarg = begin; "a".delete; rescue ArgumentError => e; e.class; end
        \\badrange = begin; "a".delete("z-a"); rescue ArgumentError => e; e.class; end
        \\frz = begin; "a".freeze.delete!("a"); rescue FrozenError => e; e.class; end
        \\["hello".delete("l", "lo"), "hello".delete("aeiou", "^e"), "hello".delete("ej-m"),
        \\ "hello".delete("^el"), "a^b".delete("^"), r1, m, r2, noarg, badrange, frz].inspect
    );
    try testing.expectEqualStrings(
        \\["heo", "hell", "ho", "ell", "ab", "heo", "heo", nil, ArgumentError, ArgumentError, FrozenError]
    , out.cast(RString).slice());
}

test "a string keeps its first ivar in its fields word and spills the second" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    const out = try vm.evalString(mem,
        \\s = +"hello"
        \\s.instance_variable_set(:@a, [1])
        \\one = RubyVM::Shape.of(s)
        \\s.instance_variable_set(:@b, "two")
        \\two = RubyVM::Shape.of(s)
        \\s << " world"
        \\f = "frozen".freeze
        \\f.object_id
        \\[one.storage, one.capacity, two.storage, s, s.instance_variable_get(:@a), s.instance_variable_get(:@b),
        \\ RubyVM::Shape.of(f).storage, f.object_id == f.object_id].inspect
    );
    try testing.expectEqualStrings(
        "[:embedded, 1, :spilled, \"hello world\", [1], \"two\", :embedded, true]",
        out.cast(RString).slice(),
    );
}

test "String#grapheme_clusters and each_grapheme_cluster split extended grapheme clusters" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    const out = try vm.evalString(mem,
        \\"foo" =~ /(foo)/
        \\s = "ab\u{1f3f3}\u{fe0f}\u{200d}\u{1f308}\u{1F43E}"
        \\a = []
        \\ret = s.each_grapheme_cluster { |c| a << c }
        \\mut = +"a\r\nb"
        \\seen = []
        \\mut.each_grapheme_cluster { |c| seen << c; mut.clear }
        \\[
        \\  s.grapheme_clusters == ["a", "b", "\u{1f3f3}\u{fe0f}\u{200d}\u{1f308}", "\u{1F43E}"],
        \\  a == s.grapheme_clusters,
        \\  ret.equal?(s),
        \\  s.each_grapheme_cluster.size,
        \\  seen,
        \\  "a\r\nb".b.grapheme_clusters,
        \\  $1,
        \\].inspect
    );
    try testing.expectEqualStrings(
        "[true, true, true, 4, [\"a\", \"\\r\\n\", \"b\"], [\"a\", \"\\r\", \"\\n\", \"b\"], \"foo\"]",
        out.cast(RString).slice(),
    );
}

test "builtinStrNewCapa returns an empty embedded string with exact capacity and validates bounds" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const rt = vm.runtime();
    const scope = rt.newScope();
    defer scope.release();

    const presized = scope.hold(RString, try RString.builtinStrNewCapa(rt, Value.fromInt(64)));
    try testing.expectEqual(@as(usize, 0), presized.ptr().byteLen());
    try testing.expectEqual(@as(usize, 64), presized.ptr().capacity());
    try testing.expect(!presized.ptr().isEvacuated());

    const chunk = scope.holdRef(try rt.newString("abcd"));
    for (0..16) |_| {
        _ = try RString.concatBang(rt, presized.get(), chunk.get());
    }
    try testing.expectEqual(@as(usize, 64), presized.ptr().byteLen());
    try testing.expectEqual(@as(usize, 64), presized.ptr().capacity());
    try testing.expect(!presized.ptr().isEvacuated());

    // Appending past capacity evacuates and grows.
    _ = try RString.concatBang(rt, presized.get(), chunk.get());
    try testing.expectEqual(@as(usize, 68), presized.ptr().byteLen());
    try testing.expect(presized.ptr().isEvacuated());
    try testing.expect(presized.ptr().capacity() >= 68);

    const empty = scope.hold(RString, try RString.builtinStrNewCapa(rt, Value.fromInt(0)));
    try testing.expectEqual(@as(usize, 0), empty.ptr().byteLen());
    try testing.expectEqual(@as(usize, 0), empty.ptr().capacity());
    _ = try RString.concatBang(rt, empty.get(), chunk.get());
    try testing.expectEqualStrings("abcd", empty.ptr().slice());

    try testing.expectError(error.RubyException, RString.builtinStrNewCapa(rt, Value.fromInt(-1)));
    try testing.expectError(error.RubyException, RString.builtinStrNewCapa(rt, Value.fromInt((1 << 30) + 1)));

    const repeated = try vm.evalString(mem, "\"abc\" * 100");
    try testing.expectEqual(@as(usize, 300), repeated.cast(RString).byteLen());
    try testing.expectEqual(@as(usize, 300), repeated.cast(RString).capacity());
    try testing.expect(!repeated.cast(RString).isEvacuated());

    const reversed = try vm.evalString(mem, "\"héllo\".reverse");
    try testing.expectEqualStrings("olléh", reversed.cast(RString).slice());
    try testing.expectEqual(@as(usize, 6), reversed.cast(RString).capacity());
    try testing.expect(!reversed.cast(RString).isEvacuated());
}
