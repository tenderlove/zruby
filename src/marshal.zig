const std = @import("std");
const Value = @import("value.zig").Value;
const SymbolId = @import("symbol.zig").SymbolId;
const Runtime = @import("runtime.zig").Runtime;
const Error = @import("runtime.zig").Error;
const handle = @import("handle.zig");
const object = @import("object.zig");
const RObject = object.RObject;
const RString = @import("string.zig").RString;
const RArray = @import("array.zig").RArray;
const hash_mod = @import("hash.zig");
const RHash = hash_mod.RHash;
const RSet = hash_mod.RSet;
const IdentityHash = hash_mod.IdentityHash;
const IdTable = @import("id_table.zig").IdTable;
const RClass = @import("class.zig").RClass;
const RBignum = @import("bignum.zig").RBignum;
const RNumeric = @import("numeric.zig").RNumeric;
const RRange = @import("range.zig").RRange;
const RRegexp = @import("regexp.zig").RRegexp;
const regexp_mod = @import("regexp.zig");
const RException = @import("exception.zig").RException;
const struct_mod = @import("struct.zig");
const RStruct = struct_mod.RStruct;
const encoding = @import("encoding.zig");
const fstring = @import("fstring.zig");

pub const MAJOR_VERSION: u8 = 4;
pub const MINOR_VERSION: u8 = 8;

const TYPE_NIL: u8 = '0';
const TYPE_TRUE: u8 = 'T';
const TYPE_FALSE: u8 = 'F';
const TYPE_FIXNUM: u8 = 'i';
const TYPE_EXTENDED: u8 = 'e';
const TYPE_UCLASS: u8 = 'C';
const TYPE_OBJECT: u8 = 'o';
const TYPE_DATA: u8 = 'd';
const TYPE_USERDEF: u8 = 'u';
const TYPE_USRMARSHAL: u8 = 'U';
const TYPE_FLOAT: u8 = 'f';
const TYPE_BIGNUM: u8 = 'l';
const TYPE_STRING: u8 = '"';
const TYPE_REGEXP: u8 = '/';
const TYPE_ARRAY: u8 = '[';
const TYPE_HASH: u8 = '{';
const TYPE_HASH_DEF: u8 = '}';
const TYPE_STRUCT: u8 = 'S';
const TYPE_MODULE_OLD: u8 = 'M';
const TYPE_CLASS: u8 = 'c';
const TYPE_MODULE: u8 = 'm';
const TYPE_SYMBOL: u8 = ':';
const TYPE_SYMLINK: u8 = ';';
const TYPE_IVAR: u8 = 'I';
const TYPE_LINK: u8 = '@';

const FIXNUM_MARSHAL_MAX: i64 = (1 << 30) - 1;
const FIXNUM_MARSHAL_MIN: i64 = -(1 << 30);

// Names only: a value held here would go stale while the dump allocates.
fn collectShapeIvars(rt: *Runtime, v: Value, out: *std.ArrayList(SymbolId), include_internal: bool) !void {
    if (!v.isHeapObject()) return;
    const sw = v.header().shape();
    const id_E = try rt.intern("E");
    const id_encoding = try rt.intern("encoding");
    const id_K = try rt.intern("K");
    if (sw.complex) {
        var it = v.header().complexTable().iterator();
        while (it.next()) |e| {
            if (e.key == id_E or e.key == id_encoding or e.key == id_K) continue;
            if (!include_internal and e.key.kind() != .instance) continue;
            if (e.value.* == Value.qundef) continue;
            try out.append(rt.mem, e.key);
        }
        return;
    }
    if (sw.id == .root or sw.layout == .none) return;
    const count = rt.shared.shapes.at(sw.id).fieldCount();
    if (count == 0) return;

    var temp: [256]SymbolId = undefined;
    const base = v.header().fieldsBase();
    var it = rt.shared.shapes.fields(sw.id);
    while (it.next()) |f| temp[f.slot] = f.name;
    for (temp[0..count], base[0..count]) |name, val| {
        if (name == id_E or name == id_encoding or name == id_K) continue;
        if (!include_internal and name.kind() != .instance) continue;
        if (val == Value.qundef) continue;
        try out.append(rt.mem, name);
    }
}

fn shapeIvarCount(rt: *Runtime, v: Value) !usize {
    var list: std.ArrayList(SymbolId) = .empty;
    defer list.deinit(rt.mem);
    try collectShapeIvars(rt, v, &list, false);
    return list.items.len;
}

fn isSubclassOf(sub: Value, sup: Value) bool {
    var cur = sub;
    while (cur.isHeapObject()) : (cur = cur.cast(RClass).getSuper()) {
        if (cur.resolveIClass() == sup) return true;
    }
    return false;
}

/// Classes written in Ruby here whose instances CRuby keeps in C, where Marshal can't
/// reach them. Their instances, and those of their subclasses, can't be dumped without
/// a `marshal_dump` or `_dump`, nor loaded as plain objects.
const opaque_classes: std.StaticStringMap(void) = .initComptime(.{
    .{"Binding"},
    .{"Enumerator"},
    .{"Enumerator::ArithmeticSequence"},
    .{"Enumerator::Chain"},
    .{"Enumerator::Generator"},
    .{"Enumerator::Product"},
    .{"Enumerator::Yielder"},
    .{"File::Stat"},
    .{"StringIO"},
    .{"StringScanner"},
    .{"Thread::Backtrace::Location"},
    .{"Thread::ConditionVariable"},
    .{"Thread::Monitor"},
    .{"Thread::Mutex"},
    .{"Thread::Queue"},
    .{"ThreadGroup"},
    .{"Time"},
    .{"TracePoint"},
    .{"ZRuby::OpenSSL::Cipher"},
    .{"ZRuby::OpenSSL::HMAC"},
});

fn isOpaque(klass: Value) bool {
    var cur = klass;
    while (cur.isHeapObject()) : (cur = cur.cast(RClass).getSuper()) {
        if (!cur.isClass()) continue;
        const path = cur.cast(RClass).classpath;
        if (path.isString() and opaque_classes.has(path.cast(RString).slice())) return true;
    }
    return false;
}

/// Whether `v` is an object in CRuby, with its instance variables in its `o` dump.
fn dumpsAsObject(v: Value) bool {
    return v.isLayout(.object) or v.isLayout(.exception) or v.isLayout(.range);
}

const Dumper = struct {
    rt: *Runtime,
    buf: std.ArrayList(u8) = .empty,
    symbols: handle.Local(IdentityHash),
    next_sym_id: usize = 0,
    data: handle.Local(IdentityHash),
    next_obj_id: usize = 0,

    fn deinit(self: *Dumper) void {
        self.buf.deinit(self.rt.mem);
    }

    fn writeByte(self: *Dumper, b: u8) !void {
        try self.buf.append(self.rt.mem, b);
    }

    fn writeSlice(self: *Dumper, bytes: []const u8) !void {
        try self.buf.appendSlice(self.rt.mem, bytes);
    }

    fn writeLong(self: *Dumper, x: i64) Error!void {
        if (x > 0x7fffffff or x < -0x80000000) {
            return self.rt.raiseWith(self.rt.eTypeError, "long too big to dump");
        }
        if (x == 0) {
            try self.writeByte(0);
            return;
        }
        if (x > 0 and x < 123) {
            try self.writeByte(@intCast(x + 5));
            return;
        }
        if (x > -124 and x < 0) {
            try self.writeByte(@bitCast(@as(i8, @intCast(x - 5))));
            return;
        }
        var buf: [5]u8 = undefined;
        const u: u32 = @bitCast(@as(i32, @intCast(x)));
        buf[1] = @truncate(u);
        buf[2] = @truncate(u >> 8);
        buf[3] = @truncate(u >> 16);
        buf[4] = @truncate(u >> 24);
        var len: usize = 4;
        while (len > 1) : (len -= 1) {
            const fill: u8 = if (x < 0) 0xff else 0x00;
            if (buf[len] != fill) break;
        }
        buf[0] = if (x < 0) @bitCast(-@as(i8, @intCast(len))) else @intCast(len);
        try self.writeSlice(buf[0 .. len + 1]);
    }

    fn writeBytes(self: *Dumper, bytes: []const u8) Error!void {
        try self.writeLong(@intCast(bytes.len));
        try self.writeSlice(bytes);
    }

    fn writeSymbol(self: *Dumper, sym: SymbolId) Error!void {
        return self.writeSymbolVal(self.rt.id2sym(sym));
    }

    fn writeSymbolVal(self: *Dumper, sym_arg: Value) Error!void {
        if (self.symbols.ptr().get(sym_arg)) |idx_val| {
            try self.writeByte(TYPE_SYMLINK);
            try self.writeLong(idx_val.toInt());
            return;
        }
        const scope = self.rt.newScope();
        defer scope.release();
        const sym = scope.holdRef(sym_arg);
        const name = self.rt.symName(sym.get());
        var non_ascii = false;
        for (name) |b| {
            if (b >= 0x80) {
                non_ascii = true;
                break;
            }
        }
        const is_utf8 = non_ascii and std.unicode.utf8ValidateSlice(name);
        if (is_utf8) {
            try self.writeByte(TYPE_IVAR);
        }
        try self.writeByte(TYPE_SYMBOL);
        try self.writeBytes(name);
        const idx = self.next_sym_id;
        self.next_sym_id += 1;
        try self.symbols.ptr().put(self.rt, sym.get(), Value.fromInt(@intCast(idx)));
        if (is_utf8) {
            try self.writeLong(1);
            try self.writeSymbol(try self.rt.intern("E"));
            try self.writeByte(TYPE_TRUE);
        }
    }

    fn writeUnique(self: *Dumper, name: []const u8) Error!void {
        if (name.len > 0 and name[0] == '#') {
            return self.rt.raisef(self.rt.eTypeError, "can't dump anonymous class {s}", .{name});
        }
        try self.writeSymbol(try self.rt.intern(name));
    }

    fn class2path(self: *Dumper, klass: Value) Error![]const u8 {
        const cls = klass.cast(RClass);
        if (!cls.classpath.isString() or cls.attached != Value.absent) {
            var nbuf: [128]u8 = undefined;
            const kind = if (klass.isModule()) "module" else "class";
            return self.rt.raisef(self.rt.eTypeError, "can't dump anonymous {s} {s}", .{ kind, cls.class2name(&nbuf) });
        }
        const slice = cls.classpath.cast(RString).slice();
        if (slice.len > 0 and slice[0] == '#') {
            const kind = if (klass.isModule()) "module" else "class";
            return self.rt.raisef(self.rt.eTypeError, "can't dump anonymous {s} {s}", .{ kind, slice });
        }
        if (cls.temporary_name) return self.rt.raisef(self.rt.eArgumentError, "undefined class/module {s}", .{slice});
        return slice;
    }

    fn writeExtended(self: *Dumper, klass_arg: Value, check: bool) Error!void {
        var klass = klass_arg;
        if (check and klass.cast(RClass).attached != Value.absent) {
            const m_tbl = klass.cast(RClass).methodTable();
            const has_methods = m_tbl.isHeapObject() and m_tbl.cast(IdTable).len > 0;
            const has_ivars = (try shapeIvarCount(self.rt, klass)) > 0;
            if (has_methods or has_ivars) {
                return self.rt.raiseWith(self.rt.eTypeError, "singleton can't be dumped");
            }
            klass = klass.cast(RClass).getSuper();
        }
        while (klass.isHeapObject() and klass.isLayout(.iclass)) {
            const origin = klass.resolveIClass();
            if (origin.isModule()) {
                if (!origin.cast(RClass).classpath.isString()) {
                    var nbuf: [128]u8 = undefined;
                    return self.rt.raisef(self.rt.eTypeError, "can't dump anonymous class {s}", .{origin.cast(RClass).class2name(&nbuf)});
                }
                const path = try self.class2path(origin);
                try self.writeByte(TYPE_EXTENDED);
                try self.writeUnique(path);
            }
            klass = klass.cast(RClass).getSuper();
        }
    }

    fn writeClassName(self: *Dumper, klass: Value) Error!void {
        const path = try self.class2path(klass);
        const is_utf8 = for (path) |b| {
            if (b >= 0x80) break true;
        } else false;
        if (is_utf8) try self.writeByte(TYPE_IVAR);
        try self.writeByte(if (klass.isModule()) TYPE_MODULE else TYPE_CLASS);
        try self.writeBytes(path);
        if (is_utf8) {
            try self.writeLong(1);
            try self.writeSymbol(try self.rt.intern("E"));
            try self.writeByte(TYPE_TRUE);
        }
    }

    fn writeClass(self: *Dumper, tag: u8, obj: Value, check: bool) Error!void {
        const klass = obj.header().class;
        try self.writeExtended(klass, check);
        try self.writeByte(tag);
        const real_klass = self.rt.realClassOf(obj);
        const path = try self.class2path(real_klass);
        try self.writeUnique(path);
    }

    fn writeUclass(self: *Dumper, obj: Value, super: Value) Error!void {
        const klass = obj.header().class;
        try self.writeExtended(klass, true);
        const real_klass = self.rt.realClassOf(obj);
        if (real_klass != super) {
            try self.writeByte(TYPE_UCLASS);
            const path = try self.class2path(real_klass);
            try self.writeUnique(path);
        }
    }

    fn encodingValue(self: *Dumper, obj: Value) Error!Value {
        const enc: encoding.Enc = if (obj.isString())
            obj.encodingIndex()
        else if (obj.isLayout(.regexp))
            (try regexp_mod.castRegexp(self.rt, obj)).src.encodingIndex()
        else
            return Value.qnil;

        return switch (enc) {
            .ascii_8bit => Value.qnil,
            .utf_8 => Value.qtrue,
        };
    }

    fn writeEncoding(self: *Dumper, enc_val: Value, limit: i64) Error!void {
        if (enc_val.isNil()) return;
        const next_limit = if (limit >= 0) limit + 1 else limit;
        if (enc_val == Value.qfalse or enc_val == Value.qtrue) {
            try self.writeSymbol(try self.rt.intern("E"));
            try self.writeObject(enc_val, next_limit);
        } else {
            try self.writeSymbol(try self.rt.intern("encoding"));
            try self.writeObject(enc_val, next_limit);
        }
    }

    fn writeIvarList(self: *Dumper, owner: handle.Ref, ivars: []const SymbolId, limit: i64) Error!void {
        for (ivars) |name| {
            try self.writeSymbol(name);
            try self.writeObject(owner.get().readIvarInternal(self.rt, name), limit);
        }
    }

    fn writeIvars(self: *Dumper, owner: handle.Ref, ivars: []const SymbolId, enc_val: Value, limit: i64) Error!void {
        const enc_count: usize = if (enc_val.isNil()) 0 else 1;
        const total = ivars.len + enc_count;
        if (total == 0) return;
        try self.writeLong(@intCast(total));
        try self.writeEncoding(enc_val, limit);
        try self.writeIvarList(owner, ivars, limit);
    }

    fn raiseNoDump(self: *Dumper, obj: Value) Error {
        return self.rt.raisef(self.rt.eTypeError, "no _dump_data is defined for class {s}", .{self.rt.nameOfClassOf(obj)});
    }

    fn registerObj(self: *Dumper, v: Value) !void {
        const idx = self.next_obj_id;
        self.next_obj_id += 1;
        try self.data.ptr().put(self.rt, v, Value.fromInt(@intCast(idx)));
    }

    fn writeBigFixnum(self: *Dumper, val: i64) Error!void {
        try self.writeByte(TYPE_BIGNUM);
        try self.writeByte(if (val < 0) '-' else '+');
        const mag: u64 = if (val < 0) @intCast(-val) else @intCast(val);
        var shorts: [4]u16 = .{
            @truncate(mag),
            @truncate(mag >> 16),
            @truncate(mag >> 32),
            @truncate(mag >> 48),
        };
        var slen: usize = 4;
        while (slen > 0 and shorts[slen - 1] == 0) slen -= 1;
        try self.writeLong(@intCast(slen));
        for (shorts[0..slen]) |s| {
            var bytes: [2]u8 = undefined;
            std.mem.writeInt(u16, &bytes, s, .little);
            try self.writeSlice(&bytes);
        }
    }

    fn writeFloat(self: *Dumper, d: f64) Error!void {
        if (std.math.isNan(d)) {
            try self.writeBytes("nan");
        } else if (std.math.isInf(d)) {
            try self.writeBytes(if (d < 0) "-inf" else "inf");
        } else if (d == 0.0) {
            try self.writeBytes(if (std.math.signbit(d)) "-0" else "0");
        } else {
            // CRuby's `w_float`: the shortest digits, with an exponent once the
            // point falls outside them or more than three zeros before them.
            const shortest = RNumeric.shortestDigits(d);
            const digits = shortest.digits();
            const decpt = shortest.decpt;
            // Sign, 17 digits, point, and "e-324"; or "0.000" and 17 digits.
            var fbuf: [32]u8 = undefined;
            var w: std.Io.Writer = .fixed(&fbuf);
            if (d < 0) w.writeByte('-') catch unreachable;
            if (decpt < -3 or decpt > digits.len) {
                w.writeByte(digits[0]) catch unreachable;
                if (digits.len > 1) w.print(".{s}", .{digits[1..]}) catch unreachable;
                w.print("e{d}", .{decpt - 1}) catch unreachable;
            } else if (decpt > 0) {
                const point: usize = @intCast(decpt);
                w.writeAll(digits[0..point]) catch unreachable;
                if (point < digits.len) w.print(".{s}", .{digits[point..]}) catch unreachable;
            } else {
                w.writeAll("0.") catch unreachable;
                w.splatByteAll('0', @intCast(-decpt)) catch unreachable;
                w.writeAll(digits) catch unreachable;
            }
            try self.writeBytes(w.buffered());
        }
    }

    fn writeObject(self: *Dumper, obj_arg: Value, limit_arg: i64) Error!void {
        if (limit_arg == 0) {
            return self.rt.raiseWith(self.rt.eArgumentError, "exceed depth limit");
        }
        const limit = if (limit_arg > 0) limit_arg - 1 else limit_arg;

        if (obj_arg.isNil()) {
            try self.writeByte(TYPE_NIL);
            return;
        }
        if (obj_arg == Value.qtrue) {
            try self.writeByte(TYPE_TRUE);
            return;
        }
        if (obj_arg == Value.qfalse) {
            try self.writeByte(TYPE_FALSE);
            return;
        }
        if (obj_arg.isSymbol()) {
            try self.writeSymbolVal(obj_arg);
            return;
        }
        if (obj_arg.isFixnum()) {
            const n = obj_arg.toInt();
            if (n >= FIXNUM_MARSHAL_MIN and n <= FIXNUM_MARSHAL_MAX) {
                try self.writeByte(TYPE_FIXNUM);
                try self.writeLong(n);
            } else {
                self.next_obj_id += 1;
                try self.writeBigFixnum(n);
            }
            return;
        }

        if (self.data.ptr().get(obj_arg)) |idx_val| {
            try self.writeByte(TYPE_LINK);
            try self.writeLong(idx_val.toInt());
            return;
        }

        const scope = self.rt.newScope();
        defer scope.release();
        const obj = scope.holdRef(obj_arg);

        if (obj.get().isFloat()) {
            try self.registerObj(obj.get());
            try self.writeByte(TYPE_FLOAT);
            try self.writeFloat(obj.get().floatValue());
            return;
        }

        switch (obj.get().header().bits.layout) {
            .io, .match_data => return self.rt.raisef(self.rt.eTypeError, "can't dump {s}", .{self.rt.nameOfClassOf(obj.get())}),
            .method, .bound_method, .block, .thread, .fiber => return self.raiseNoDump(obj.get()),
            else => if (self.rt.realClassOf(obj.get()) == self.rt.cSourceRange) return self.raiseNoDump(obj.get()),
        }

        const id_marshal_dump = try self.rt.intern("marshal_dump");
        if (self.rt.findMethod(obj.get(), id_marshal_dump) != null) {
            try self.registerObj(obj.get());
            const dumped = scope.holdRef(try self.rt.dispatch(id_marshal_dump, obj.get(), &.{}));
            try self.writeClass(TYPE_USRMARSHAL, obj.get(), false);
            try self.writeObject(dumped.get(), limit);
            return;
        }

        const id_dump = try self.rt.intern("_dump");
        if (self.rt.findMethod(obj.get(), id_dump) != null) {
            const v = scope.holdRef(try self.rt.dispatch(id_dump, obj.get(), &.{Value.fromInt(limit)}));
            if (!v.get().isString()) {
                return self.rt.raiseWith(self.rt.eTypeError, "_dump() must return string");
            }
            var str_ivars: std.ArrayList(SymbolId) = .empty;
            defer str_ivars.deinit(self.rt.mem);
            try collectShapeIvars(self.rt, v.get(), &str_ivars, true);
            const v_enc = scope.holdRef(try self.encodingValue(v.get()));
            const has_str_iv = str_ivars.items.len > 0 or !v_enc.get().isNil();

            // Without any on the String, the object's own are dumped, but only where its
            // layout is a builtin's: `_dump` is how a plain object chooses what to keep.
            var obj_ivars: std.ArrayList(SymbolId) = .empty;
            defer obj_ivars.deinit(self.rt.mem);
            const has_obj_iv = !has_str_iv and !dumpsAsObject(obj.get());
            if (has_obj_iv) try collectShapeIvars(self.rt, obj.get(), &obj_ivars, false);
            const active_ivars = if (has_str_iv) str_ivars.items else obj_ivars.items;
            const enc_val = if (has_str_iv) v_enc.get() else if (has_obj_iv) try self.encodingValue(obj.get()) else Value.qnil;
            const has_iv = active_ivars.len > 0 or !enc_val.isNil();

            if (has_iv) try self.writeByte(TYPE_IVAR);
            try self.writeClass(TYPE_USERDEF, obj.get(), false);
            try self.writeBytes(v.get().cast(RString).slice());
            if (has_iv) {
                try self.writeIvars(if (has_str_iv) v else obj, active_ivars, enc_val, limit);
            }
            try self.registerObj(obj.get());
            return;
        }

        try self.registerObj(obj.get());

        var ivars: std.ArrayList(SymbolId) = .empty;
        defer ivars.deinit(self.rt.mem);
        const is_plain_obj = dumpsAsObject(obj.get()) or obj.get().isLayout(.set);
        if (!is_plain_obj and !obj.get().isClass() and !obj.get().isModule()) {
            try collectShapeIvars(self.rt, obj.get(), &ivars, false);
        }
        const enc_val = scope.holdRef(try self.encodingValue(obj.get()));
        const has_iv = (!is_plain_obj and !obj.get().isClass() and !obj.get().isModule()) and (ivars.items.len > 0 or !enc_val.get().isNil());

        if (has_iv) try self.writeByte(TYPE_IVAR);

        if (obj.get().isClass()) {
            if (obj.get().cast(RClass).attached != Value.absent) {
                return self.rt.raiseWith(self.rt.eTypeError, "singleton class can't be dumped");
            }
            return self.writeClassName(obj.get());
        }

        if (obj.get().isModule()) {
            return self.writeClassName(obj.get());
        }

        if (obj.get().isString()) {
            try self.writeUclass(obj.get(), self.rt.cString);
            try self.writeByte(TYPE_STRING);
            try self.writeBytes(obj.get().cast(RString).slice());
        } else if (obj.get().isLayout(.regexp)) {
            try self.writeUclass(obj.get(), self.rt.cRegexp);
            try self.writeByte(TYPE_REGEXP);
            const re = try regexp_mod.castRegexp(self.rt, obj.get());
            try self.writeBytes(re.src.cast(RString).slice());
            const opts_byte: u8 = @as(u8, @bitCast(re.options())) & 0x07;
            try self.writeByte(opts_byte);
        } else if (obj.get().isArray()) {
            try self.writeUclass(obj.get(), self.rt.cArray);
            try self.writeByte(TYPE_ARRAY);
            const len = obj.get().cast(RArray).len();
            try self.writeLong(@intCast(len));
            var i: usize = 0;
            while (i < obj.get().cast(RArray).len()) : (i += 1) {
                const elem = obj.get().cast(RArray).slice()[i];
                try self.writeObject(elem, limit);
            }
        } else if (obj.get().isHash()) {
            const h = obj.get().cast(RHash);
            try self.writeUclass(obj.get(), self.rt.cHash);
            if (h.by_identity) {
                try self.writeByte(TYPE_UCLASS);
                try self.writeUnique("Hash");
            }
            if (h.has_default_proc) return self.rt.raiseWith(self.rt.eTypeError, "can't dump hash with default proc");
            const has_def = !h.ifnone.isNil();
            try self.writeByte(if (has_def) TYPE_HASH_DEF else TYPE_HASH);
            try self.writeLong(@intCast(h.size()));
            const bound = h.entryBound();
            var i: usize = 0;
            while (i < bound) : (i += 1) {
                const pair = obj.get().cast(RHash).entryAt(i) orelse continue;
                const each = self.rt.newScope();
                defer each.release();
                const k = each.holdRef(pair.key);
                const v = each.holdRef(pair.value);
                try self.writeObject(k.get(), limit);
                try self.writeObject(v.get(), limit);
            }
            if (has_def) {
                try self.writeObject(obj.get().cast(RHash).ifnone, limit);
            }
        } else if (obj.get().isBignum()) {
            try self.writeByte(TYPE_BIGNUM);
            const b = obj.get().cast(RBignum);
            try self.writeByte(if (b.isNegative()) '-' else '+');
            const digits = b.digits();
            if (digits.len == 0) {
                try self.writeLong(0);
            } else {
                var slen: usize = digits.len * 4;
                const top = digits[digits.len - 1];
                if ((top >> 48) == 0) slen -= 1;
                if ((top >> 32) == 0) slen -= 1;
                if ((top >> 16) == 0) slen -= 1;
                try self.writeLong(@intCast(slen));
                var rem = slen;
                for (digits) |d| {
                    var shift: u6 = 0;
                    var j: usize = 0;
                    while (j < 4 and rem > 0) : ({
                        j += 1;
                        rem -= 1;
                    }) {
                        const s: u16 = @truncate(d >> shift);
                        var bytes: [2]u8 = undefined;
                        std.mem.writeInt(u16, &bytes, s, .little);
                        try self.writeSlice(&bytes);
                        if (j < 3) shift += 16;
                    }
                }
            }
        } else if (obj.get().isLayout(.range)) {
            try self.writeClass(TYPE_OBJECT, obj.get(), true);
            const r = obj.get().cast(RRange);
            const beg = scope.holdRef(r.begin);
            const end = scope.holdRef(r.end);
            const excl = Value.fromBool(r.exclude_end);
            try self.writeLong(3);
            try self.writeSymbol(try self.rt.intern("excl"));
            try self.writeObject(excl, limit);
            try self.writeSymbol(try self.rt.intern("begin"));
            try self.writeObject(beg.get(), limit);
            try self.writeSymbol(try self.rt.intern("end"));
            try self.writeObject(end.get(), limit);
            return;
        } else if (obj.get().isLayout(.set)) {
            if (limit == 0) {
                return self.rt.raiseWith(self.rt.eArgumentError, "exceed depth limit");
            }
            const inner_limit = if (limit > 0) limit - 1 else limit;
            try self.writeClass(TYPE_OBJECT, obj.get(), true);
            try self.writeLong(1);
            try self.writeSymbol(try self.rt.intern("@hash"));
            self.next_obj_id += 1;
            const s = obj.get().cast(RSet);
            if (s.by_identity) {
                try self.writeByte(TYPE_UCLASS);
                try self.writeUnique("Hash");
            }
            try self.writeByte(TYPE_HASH);
            try self.writeLong(@intCast(s.size()));
            const bound = s.entryBound();
            var i: usize = 0;
            while (i < bound) : (i += 1) {
                const pair = obj.get().cast(RSet).entryAt(i) orelse continue;
                try self.writeObject(pair.key, inner_limit);
                try self.writeByte(TYPE_TRUE);
            }
            return;
        } else if (obj.get().isLayout(.exception)) {
            try self.writeClass(TYPE_OBJECT, obj.get(), true);
            try collectShapeIvars(self.rt, obj.get(), &ivars, false);
            const bt = scope.holdRef(try RException.excBacktrace(self.rt, obj.get()));
            const msg = scope.holdRef(obj.get().cast(RException).message);
            try self.writeLong(@intCast(2 + ivars.items.len));
            try self.writeSymbol(try self.rt.intern("mesg"));
            try self.writeObject(msg.get(), limit);
            try self.writeSymbol(try self.rt.intern("bt"));
            try self.writeObject(bt.get(), limit);
            try self.writeIvarList(obj, ivars.items, limit);
            return;
        } else if (obj.get().isLayout(.struct_)) {
            try self.writeClass(TYPE_STRUCT, obj.get(), true);
            const members = scope.holdRef(struct_mod.membersOf(self.rt, self.rt.realClassOf(obj.get())) orelse
                return self.rt.raiseWith(self.rt.eTypeError, "uninitialized struct"));
            const len = obj.get().cast(RStruct).len;
            try self.writeLong(@intCast(len));
            var i: usize = 0;
            while (i < len) : (i += 1) {
                try self.writeSymbolVal(members.get().cast(RArray).slice()[i]);
                try self.writeObject(obj.get().cast(RStruct).values()[i], limit);
            }
        } else if (obj.get().isLayout(.object) and !isOpaque(obj.get().header().class)) {
            try self.writeClass(TYPE_OBJECT, obj.get(), true);
            try collectShapeIvars(self.rt, obj.get(), &ivars, false);
            try self.writeLong(@intCast(ivars.items.len));
            try self.writeIvarList(obj, ivars.items, limit);
            return;
        } else {
            return self.raiseNoDump(obj.get());
        }

        if (has_iv) {
            try self.writeIvars(obj, ivars.items, enc_val.get(), limit);
        }
    }
};

const Loader = struct {
    rt: *Runtime,
    src: handle.Ref,
    is_string: bool,
    offset: usize = 0,
    symbols: handle.Local(RArray),
    data: handle.Local(RArray),
    /// Objects whose contents are still being read, to their indexes in `data`. A link
    /// to one of these isn't passed to `proc`.
    partial: handle.Local(IdentityHash),
    proc: handle.Ref,
    freeze: bool,

    fn deinit(_: *Loader) void {}

    fn readByte(self: *Loader) Error!u8 {
        if (self.is_string) {
            const slice = self.src.get().cast(RString).slice();
            if (self.offset >= slice.len) {
                return self.rt.raiseWith(self.rt.eArgumentError, "marshal data too short");
            }
            const b = slice[self.offset];
            self.offset += 1;
            return b;
        }
        const id_getbyte = try self.rt.intern("getbyte");
        const v = if (self.rt.findMethod(self.src.get(), id_getbyte) != null)
            try self.rt.dispatch(id_getbyte, self.src.get(), &.{})
        else
            try self.rt.dispatch(try self.rt.intern("getc"), self.src.get(), &.{});
        const id_eof = try self.rt.intern("EOFError");
        const eEOF = self.rt.cObject.cast(RClass).constGet(id_eof) orelse self.rt.eIOError;
        if (v.isNil()) {
            return self.rt.raiseWith(eEOF, "end of file reached");
        }
        if (v.isFixnum()) {
            return @intCast(v.toInt() & 0xff);
        }
        if (v.isString()) {
            const s = v.cast(RString).slice();
            if (s.len == 0) return self.rt.raiseWith(eEOF, "end of file reached");
            return s[0];
        }
        return self.rt.raiseWith(self.rt.eTypeError, "getbyte/getc must return Integer or String");
    }

    fn readBytesAlloc(self: *Loader, len: usize) Error![]u8 {
        const out = try self.rt.mem.alloc(u8, len);
        errdefer self.rt.mem.free(out);
        if (len == 0) return out;
        if (self.is_string) {
            const slice = self.src.get().cast(RString).slice();
            if (self.offset + len > slice.len) {
                return self.rt.raiseWith(self.rt.eArgumentError, "marshal data too short");
            }
            @memcpy(out, slice[self.offset .. self.offset + len]);
            self.offset += len;
            return out;
        }
        const v = try self.rt.dispatch(try self.rt.intern("read"), self.src.get(), &.{Value.fromInt(@intCast(len))});
        if (v.isNil() or !v.isString() or v.cast(RString).slice().len < len) {
            return self.rt.raiseWith(self.rt.eArgumentError, "marshal data too short");
        }
        @memcpy(out, v.cast(RString).slice()[0..len]);
        return out;
    }

    fn readLong(self: *Loader) Error!i64 {
        const b = try self.readByte();
        const c: i8 = @bitCast(b);
        if (c == 0) return 0;
        if (c > 0) {
            if (c > 4) return @as(i64, c) - 5;
            const len: usize = @intCast(c);
            var n: i64 = 0;
            for (0..len) |i| {
                const byte: i64 = try self.readByte();
                n |= byte << @intCast(i * 8);
            }
            return n;
        } else {
            if (c < -4) return @as(i64, c) + 5;
            const len: usize = @intCast(-c);
            var n: u64 = ~@as(u64, 0);
            for (0..len) |i| {
                const shift: u6 = @intCast(i * 8);
                const mask: u64 = @as(u64, 0xff) << shift;
                const byte: u64 = try self.readByte();
                n = (n & ~mask) | (byte << shift);
            }
            return @bitCast(n);
        }
    }

    fn readSizedBytesAlloc(self: *Loader) Error![]u8 {
        const len = try self.readLong();
        if (len < 0) {
            return self.rt.raiseWith(self.rt.eArgumentError, "negative string size (or size too big)");
        }
        return self.readBytesAlloc(@intCast(len));
    }

    fn readSymbolReal(self: *Loader, iv: bool) Error!Value {
        const bytes = try self.readSizedBytesAlloc();
        defer self.rt.mem.free(bytes);
        const scope = self.rt.newScope();
        defer scope.release();
        const sym = scope.holdRef(try self.rt.internDynamicValue(bytes));
        try self.symbols.ptr().push(self.rt, sym.get());
        if (iv) {
            var num = try self.readLong();
            while (num > 0) : (num -= 1) {
                _ = try self.readSymbol();
                _ = try self.readObject();
            }
        }
        return sym.get();
    }

    fn readSymlink(self: *Loader) Error!Value {
        const id = try self.readLong();
        const syms = self.symbols.ptr().slice();
        if (id < 0 or @as(usize, @intCast(id)) >= syms.len) {
            return self.rt.raiseWith(self.rt.eArgumentError, "bad symbol");
        }
        return syms[@intCast(id)];
    }

    fn readSymbolVal(self: *Loader) Error!Value {
        var iv = false;
        while (true) {
            const c = try self.readByte();
            switch (c) {
                TYPE_IVAR => {
                    if (iv) return self.rt.raiseWith(self.rt.eArgumentError, "dump format error (symbol with_ivar)");
                    iv = true;
                },
                TYPE_SYMBOL => return self.readSymbolReal(iv),
                TYPE_SYMLINK => {
                    if (iv) return self.rt.raiseWith(self.rt.eArgumentError, "dump format error (symlink with encoding)");
                    return self.readSymlink();
                },
                else => return self.rt.raisef(self.rt.eArgumentError, "dump format error for symbol(0x{x})", .{c}),
            }
        }
    }

    fn readSymbol(self: *Loader) Error!SymbolId {
        return self.rt.symToId(try self.readSymbolVal());
    }

    fn readUnique(self: *Loader) Error![]const u8 {
        const sym = try self.readSymbol();
        return self.rt.shared.symbols.nameOf(sym);
    }

    fn path2class(self: *Loader, path: []const u8) Error!Value {
        if (path.len == 0 or path[0] == ':') {
            return self.rt.raisef(self.rt.eArgumentError, "undefined class/module {s}", .{path});
        }
        const scope = self.rt.newScope();
        defer scope.release();
        var cur = scope.holdRef(self.rt.cObject);
        var p: usize = 0;
        var pbeg: usize = 0;
        while (p < path.len) {
            while (p < path.len and path[p] != ':') p += 1;
            if (pbeg == p) return self.rt.raisef(self.rt.eArgumentError, "undefined class/module {s}", .{path});
            const seg = path[pbeg..p];
            if (p < path.len and path[p] == ':') {
                if (p + 2 >= path.len or path[p + 1] != ':') {
                    return self.rt.raisef(self.rt.eArgumentError, "undefined class/module {s}", .{path});
                }
                p += 2;
                pbeg = p;
            }
            const id = try self.rt.intern(seg);
            const own = cur.get().resolveIClass();
            if (self.rt.constHitIn(own, id) == null) {
                return self.rt.raisef(self.rt.eArgumentError, "undefined class/module {s}", .{path[0..p]});
            }
            const next = try self.rt.ownConst(own, id) orelse
                return self.rt.raisef(self.rt.eArgumentError, "undefined class/module {s}", .{path[0..p]});
            if (!next.isClass() and !next.isModule()) {
                return self.rt.raisef(self.rt.eTypeError, "{s} does not refer to class/module", .{path});
            }
            cur = scope.holdRef(next);
        }
        return cur.get();
    }

    fn path2classOnly(self: *Loader, path: []const u8) Error!Value {
        const v = try self.path2class(path);
        if (!v.isClass()) {
            return self.rt.raisef(self.rt.eArgumentError, "{s} does not refer to class", .{path});
        }
        return v;
    }

    fn path2moduleOnly(self: *Loader, path: []const u8) Error!Value {
        const v = try self.path2class(path);
        if (!v.isModule()) {
            return self.rt.raisef(self.rt.eArgumentError, "{s} does not refer to module", .{path});
        }
        return v;
    }

    fn prepareEntry(self: *Loader) !usize {
        const idx = self.data.ptr().len();
        try self.data.ptr().push(self.rt, Value.qundef);
        return idx;
    }

    fn storeEntry(self: *Loader, idx: usize, v: Value) Error!Value {
        const stored = self.data.ptr().storeInPlace(self.rt.heap, idx, v);
        std.debug.assert(stored);
        if (!self.tracksPartial()) return v;
        const scope = self.rt.newScope();
        defer scope.release();
        const held = scope.holdRef(v);
        try self.partial.ptr().put(self.rt, held.get(), Value.fromInt(@intCast(idx)));
        return held.get();
    }

    fn tracksPartial(self: *const Loader) bool {
        return self.freeze or !self.proc.get().isNil();
    }

    fn registerEntry(self: *Loader, v: Value) !Value {
        const scope = self.rt.newScope();
        defer scope.release();
        const held = scope.holdRef(v);
        const idx = try self.prepareEntry();
        return self.storeEntry(idx, held.get());
    }

    /// Every value passes through here once it is complete: `freeze:` applies, then
    /// the proc, whose result takes the value's place. `partial` is set when the
    /// caller has more to read into it and will do this itself.
    fn leave(self: *Loader, v_arg: Value, partial: bool) Error!Value {
        if (partial or !self.tracksPartial()) return v_arg;
        const scope = self.rt.newScope();
        defer scope.release();
        const v = scope.holdRef(v_arg);
        const idx = self.partial.ptr().delete(v.get());
        return self.finish(v.get(), idx, false);
    }

    /// `leave` for an object `_load` or `marshal_load` built. It stays in `partial`, as
    /// in CRuby: the proc isn't called again for links to it. Instance variables around
    /// a `_load` object bring it to `leave` instead, and there CRuby does call it again.
    fn leaveUser(self: *Loader, v: Value, partial: bool) Error!Value {
        if (partial or !self.tracksPartial()) return v;
        return self.finish(v, self.partial.ptr().get(v), true);
    }

    fn finish(self: *Loader, v_arg: Value, idx: ?Value, stays_partial: bool) Error!Value {
        const scope = self.rt.newScope();
        defer scope.release();
        const v = scope.holdRef(v_arg);
        if (self.freeze and !v.get().isClass() and !v.get().isModule()) {
            if (v.get().isString() and fstring.isBare(self.rt, v.get())) {
                v.set(try fstring.intern(self.rt, v.get()));
                // A link finds the interned String too.
                if (idx) |i| {
                    _ = self.data.ptr().storeInPlace(self.rt.heap, @intCast(i.toInt()), v.get());
                    if (stays_partial) try self.partial.ptr().put(self.rt, v.get(), i);
                }
            } else {
                try object.freeze(self.rt, v.get());
            }
        }
        return self.callProc(v.get());
    }

    fn callProc(self: *Loader, v: Value) Error!Value {
        if (self.proc.get().isNil()) return v;
        return self.rt.dispatch(try self.rt.intern("call"), self.proc.get(), &.{v});
    }

    fn extendWithModules(self: *Loader, v_arg: Value, extmod: handle.Local(RArray)) Error!void {
        if (extmod.ptr().len() == 0) return;
        const scope = self.rt.newScope();
        defer scope.release();
        const v = scope.holdRef(v_arg);
        const sclass = scope.holdRef(try self.rt.singletonClassOf(v.get()));
        while (extmod.ptr().len() > 0) {
            const mod = extmod.ptr().pop();
            try self.rt.includeModule(sclass.get(), mod);
        }
    }

    /// A string dumped in any other encoding loads as binary: its bytes are kept.
    fn applyEncodingIvar(self: *Loader, obj: Value, val: Value) Error!void {
        const enc: encoding.Enc = if (val == Value.qfalse or val == Value.qtrue)
            .utf_8
        else if (val.isString())
            encoding.Enc.of(encoding.fromName(val.cast(RString).slice()) orelse
                return self.rt.raisef(self.rt.eArgumentError, "encoding {s} is not registered", .{val.cast(RString).slice()})) orelse .ascii_8bit
        else
            return self.rt.raisef(self.rt.eArgumentError, "dump format error (bad encoding)", .{});

        if (obj.isString()) obj.forceEncoding(enc);
    }

    fn readIvars(self: *Loader, obj_arg: Value, has_encoding: ?*bool) Error!void {
        var len = try self.readLong();
        if (len <= 0) return;
        const scope = self.rt.newScope();
        defer scope.release();
        const obj = scope.holdRef(obj_arg);
        const id_E = try self.rt.intern("E");
        const id_encoding = try self.rt.intern("encoding");
        const id_begin = try self.rt.intern("begin");
        const id_end = try self.rt.intern("end");
        const id_excl = try self.rt.intern("excl");
        const id_mesg = try self.rt.intern("mesg");
        const id_bt = try self.rt.intern("bt");
        const id_at_hash = try self.rt.intern("@hash");

        while (len > 0) : (len -= 1) {
            const each = self.rt.newScope();
            defer each.release();
            const sym = try self.readSymbol();
            const val = each.holdRef(try self.readObject());
            if (sym == id_E or sym == id_encoding) {
                if (has_encoding != null and has_encoding.?.*) {
                    return self.rt.raiseWith(self.rt.eArgumentError, "encoding specified twice");
                }
                try self.applyEncodingIvar(obj.get(), val.get());
                if (has_encoding) |p| p.* = true;
            } else if (obj.get().isLayout(.range)) {
                if (sym == id_begin) {
                    self.rt.heap.writeRef(obj.get(), &obj.get().cast(RRange).begin, val.get());
                } else if (sym == id_end) {
                    self.rt.heap.writeRef(obj.get(), &obj.get().cast(RRange).end, val.get());
                } else if (sym == id_excl) {
                    if (val.get() != Value.qtrue and val.get() != Value.qfalse) {
                        return self.rt.raisef(self.rt.eArgumentError, "expected true or false as excl for Range", .{});
                    }
                    obj.get().cast(RRange).exclude_end = val.get() == Value.qtrue;
                } else {
                    return self.rt.raisef(self.rt.eArgumentError, "bad instance variable '{s}' for class Range", .{self.rt.shared.symbols.nameOf(sym)});
                }
            } else if (obj.get().isLayout(.set) and sym == id_at_hash) {
                if (!val.get().isHash()) {
                    return self.rt.raiseWith(self.rt.eArgumentError, "dump format error for Set");
                }
                if (val.get().cast(RHash).by_identity) {
                    obj.get().cast(RSet).by_identity = true;
                }
                const bound = val.get().cast(RHash).entryBound();
                var i: usize = 0;
                while (i < bound) : (i += 1) {
                    const pair = val.get().cast(RHash).entryAt(i) orelse continue;
                    const member = self.rt.newScope();
                    defer member.release();
                    const k = member.holdRef(pair.key);
                    try obj.get().cast(RSet).put(self.rt, k.get(), {});
                }
            } else if (obj.get().isLayout(.exception) and sym == id_mesg) {
                self.rt.heap.writeRef(obj.get(), &obj.get().cast(RException).message, val.get());
            } else if (obj.get().isLayout(.exception) and sym == id_bt) {
                self.rt.heap.writeRef(obj.get(), &obj.get().cast(RException).backtrace, val.get());
            } else {
                try obj.get().writeIvar(self.rt, sym, val.get());
            }
        }
    }

    fn allocByKlass(self: *Loader, klass: Value) Error!Value {
        if (klass == self.rt.cRational or klass == self.rt.cComplex) {
            return RObject.initCapacity(self.rt, 2, klass);
        }
        if (isSubclassOf(klass, self.rt.cRange)) {
            return RRange.init(self.rt, klass, Value.qnil, Value.qnil, false);
        }
        return RClass.classAllocate(self.rt, klass);
    }

    fn readObject(self: *Loader) Error!Value {
        const scope = self.rt.newScope();
        defer scope.release();
        const extmod = scope.hold(RArray, Value.qnil);
        var has_iv = false;
        return self.readObject0(&has_iv, extmod, false);
    }

    fn readObject0(self: *Loader, ivp: ?*bool, extmod_arg: handle.Local(RArray), partial: bool) Error!Value {
        const scope = self.rt.newScope();
        defer scope.release();
        var extmod = extmod_arg;
        const c = try self.readByte();

        switch (c) {
            TYPE_LINK => {
                const id = try self.readLong();
                if (id < 0 or @as(usize, @intCast(id)) >= self.data.ptr().len()) {
                    return self.rt.raiseWith(self.rt.eArgumentError, "dump format error (unlinked)");
                }
                const v = self.data.ptr().slice()[@intCast(id)];
                if (v == Value.qundef) {
                    return self.rt.raiseWith(self.rt.eArgumentError, "dump format error (unlinked)");
                }
                if (self.partial.ptr().get(v) != null) return v;
                return self.callProc(v);
            },
            TYPE_IVAR => {
                var iv = true;
                const v = scope.holdRef(try self.readObject0(&iv, extmod, true));
                if (iv) {
                    var has_enc = false;
                    try self.readIvars(v.get(), &has_enc);
                }
                return self.leave(v.get(), partial);
            },
            TYPE_EXTENDED => {
                const path = try self.readUnique();
                const m = scope.holdRef(try self.path2moduleOnly(path));
                if (extmod.get().isNil()) {
                    extmod = scope.hold(RArray, try RArray.init(self.rt, 2, self.rt.cArray));
                }
                try extmod.ptr().push(self.rt, m.get());
                return self.readObject0(ivp, extmod, partial);
            },
            TYPE_UCLASS => {
                const path = try self.readUnique();
                const klass = scope.holdRef(try self.path2classOnly(path));
                const idx = try self.prepareEntry();
                var next_c = try self.readByte();
                var by_id = klass.get() == self.rt.cHash;
                // A subclass of Hash that compares by identity: its name, then Hash's.
                if (next_c == TYPE_UCLASS and isSubclassOf(klass.get(), self.rt.cHash)) {
                    by_id = try self.path2classOnly(try self.readUnique()) == self.rt.cHash;
                    next_c = try self.readByte();
                    if (!by_id or (next_c != TYPE_HASH and next_c != TYPE_HASH_DEF)) {
                        return self.rt.raiseWith(self.rt.eArgumentError, "dump format error (user class)");
                    }
                }
                const v = scope.holdRef(switch (next_c) {
                    TYPE_STRING => blk: {
                        if (!isSubclassOf(klass.get(), self.rt.cString)) {
                            return self.rt.raiseWith(self.rt.eArgumentError, "dump format error (user class)");
                        }
                        const bytes = try self.readSizedBytesAlloc();
                        defer self.rt.mem.free(bytes);
                        break :blk try RString.initIn(self.rt, bytes, klass.get(), .ascii_8bit);
                    },
                    TYPE_REGEXP => blk: {
                        if (!isSubclassOf(klass.get(), self.rt.cRegexp)) {
                            return self.rt.raiseWith(self.rt.eArgumentError, "dump format error (user class)");
                        }
                        break :blk try self.readRegexp(klass.get(), idx, ivp, extmod, partial);
                    },
                    TYPE_ARRAY => blk: {
                        if (!isSubclassOf(klass.get(), self.rt.cArray)) {
                            return self.rt.raiseWith(self.rt.eArgumentError, "dump format error (user class)");
                        }
                        break :blk try self.readArray(klass.get(), idx, ivp, extmod, partial);
                    },
                    TYPE_HASH, TYPE_HASH_DEF => blk: {
                        if (!isSubclassOf(klass.get(), self.rt.cHash)) {
                            return self.rt.raiseWith(self.rt.eArgumentError, "dump format error (user class)");
                        }
                        break :blk try self.readHash(klass.get(), next_c == TYPE_HASH_DEF, by_id, idx, ivp, extmod, partial);
                    },
                    else => return self.rt.raiseWith(self.rt.eArgumentError, "dump format error (user class)"),
                });
                if (next_c == TYPE_STRING) {
                    _ = try self.storeEntry(idx, v.get());
                    if (!extmod.get().isNil()) try self.extendWithModules(v.get(), extmod);
                    if (ivp) |p| {
                        if (p.*) {
                            var has_enc = false;
                            try self.readIvars(v.get(), &has_enc);
                            p.* = false;
                        }
                    }
                    return self.leave(v.get(), partial);
                }
                return v.get();
            },
            TYPE_NIL => return self.leave(Value.qnil, partial),
            TYPE_TRUE => return self.leave(Value.qtrue, partial),
            TYPE_FALSE => return self.leave(Value.qfalse, partial),
            TYPE_FIXNUM => {
                const n = try self.readLong();
                return self.leave(Value.fromInt(n), partial);
            },
            TYPE_FLOAT => {
                const bytes = try self.readSizedBytesAlloc();
                defer self.rt.mem.free(bytes);
                const d: f64 = if (std.mem.eql(u8, bytes, "nan"))
                    std.math.nan(f64)
                else if (std.mem.eql(u8, bytes, "inf"))
                    std.math.inf(f64)
                else if (std.mem.eql(u8, bytes, "-inf"))
                    -std.math.inf(f64)
                else blk: {
                    const clean = if (std.mem.indexOfScalar(u8, bytes, 0)) |nul| bytes[0..nul] else bytes;
                    break :blk std.fmt.parseFloat(f64, clean) catch
                        return self.rt.raisef(self.rt.eArgumentError, "marshal data too short", .{});
                };
                const v = scope.holdRef(try RNumeric.newFloat(self.rt, d));
                _ = try self.registerEntry(v.get());
                return self.leave(v.get(), partial);
            },
            TYPE_BIGNUM => {
                const sign = try self.readByte();
                if (sign != '+' and sign != '-') {
                    return self.rt.raisef(self.rt.eArgumentError, "dump format error (bad bignum sign)", .{});
                }
                const slen_i = try self.readLong();
                if (slen_i < 0) {
                    return self.rt.raiseWith(self.rt.eArgumentError, "negative bignum size");
                }
                const slen: usize = @intCast(slen_i);
                const raw = try self.readBytesAlloc(slen * 2);
                defer self.rt.mem.free(raw);
                const num_u64 = (slen + 3) / 4;
                const digits = try self.rt.mem.alloc(u64, num_u64);
                defer self.rt.mem.free(digits);
                @memset(digits, 0);
                for (0..slen) |i| {
                    const s = std.mem.readInt(u16, raw[i * 2 ..][0..2], .little);
                    digits[i / 4] |= @as(u64, s) << @intCast((i % 4) * 16);
                }
                const v = scope.holdRef(try RBignum.fromDigits(self.rt, digits, sign == '-'));
                _ = try self.registerEntry(v.get());
                return self.leave(v.get(), partial);
            },
            TYPE_STRING => {
                const idx = try self.prepareEntry();
                const bytes = try self.readSizedBytesAlloc();
                defer self.rt.mem.free(bytes);
                const v = scope.holdRef(try RString.initIn(self.rt, bytes, self.rt.cString, .ascii_8bit));
                _ = try self.storeEntry(idx, v.get());
                if (ivp) |p| {
                    if (p.*) {
                        var has_enc = false;
                        try self.readIvars(v.get(), &has_enc);
                        p.* = false;
                    }
                }
                return self.leave(v.get(), partial);
            },
            TYPE_REGEXP => {
                const idx = try self.prepareEntry();
                return self.readRegexp(self.rt.cRegexp, idx, ivp, extmod, partial);
            },
            TYPE_ARRAY => {
                const idx = try self.prepareEntry();
                return self.readArray(self.rt.cArray, idx, ivp, extmod, partial);
            },
            TYPE_HASH, TYPE_HASH_DEF => {
                const idx = try self.prepareEntry();
                return self.readHash(self.rt.cHash, c == TYPE_HASH_DEF, false, idx, ivp, extmod, partial);
            },
            TYPE_OBJECT => {
                const idx = try self.prepareEntry();
                const path = try self.readUnique();
                const klass = scope.holdRef(try self.path2classOnly(path));
                const v = scope.holdRef(try self.allocByKlass(klass.get()));
                const plain = switch (v.get().header().bits.layout) {
                    .object => !isOpaque(klass.get()),
                    .exception, .range, .set => true,
                    else => false,
                };
                if (!plain) return self.rt.raiseWith(self.rt.eArgumentError, "dump format error");
                _ = try self.storeEntry(idx, v.get());
                var has_enc = false;
                try self.readIvars(v.get(), &has_enc);
                if (!extmod.get().isNil()) try self.extendWithModules(v.get(), extmod);
                if (klass.get() == self.rt.cRational or klass.get() == self.rt.cComplex) {
                    try object.freeze(self.rt, v.get());
                }
                return self.leave(v.get(), partial);
            },
            TYPE_STRUCT => {
                const idx = try self.prepareEntry();
                const path = try self.readUnique();
                const klass = scope.holdRef(try self.path2classOnly(path));
                const len_i = try self.readLong();
                const v = scope.holdRef(try self.allocByKlass(klass.get()));
                if (!v.get().isLayout(.struct_)) {
                    return self.rt.raisef(self.rt.eTypeError, "class {s} not a struct", .{path});
                }
                const members = scope.holdRef(struct_mod.membersOf(self.rt, klass.get()) orelse
                    return self.rt.raiseWith(self.rt.eTypeError, "uninitialized struct"));
                if (len_i != @as(i64, @intCast(members.get().cast(RArray).len()))) {
                    return self.rt.raisef(self.rt.eTypeError, "struct {s} not compatible (struct size differs)", .{path});
                }
                _ = try self.storeEntry(idx, v.get());
                if (!extmod.get().isNil()) try self.extendWithModules(v.get(), extmod);
                var i: usize = 0;
                while (i < members.get().cast(RArray).len()) : (i += 1) {
                    const want = try self.rt.symToId(members.get().cast(RArray).slice()[i]);
                    const slot = try self.readSymbol();
                    if (slot != want) {
                        // Copied out: the names point into the symbol table, which the raise can move.
                        var wbuf: [256]u8 = undefined;
                        var sbuf: [256]u8 = undefined;
                        const wname = self.rt.id2name(want);
                        const sname = self.rt.id2name(slot);
                        const wn = wbuf[0..@min(wname.len, wbuf.len)];
                        const sn = sbuf[0..@min(sname.len, sbuf.len)];
                        @memcpy(wn, wname[0..wn.len]);
                        @memcpy(sn, sname[0..sn.len]);
                        return self.rt.raisef(self.rt.eTypeError, "struct {s} not compatible (:{s} for :{s})", .{ path, sn, wn });
                    }
                    const elem = try self.readObject();
                    self.rt.heap.writeRef(v.get(), &v.get().cast(RStruct).values()[i], elem);
                }
                // The instance variables come before `leave`, which may freeze.
                if (ivp) |p| {
                    if (p.*) {
                        var has_enc = false;
                        try self.readIvars(v.get(), &has_enc);
                        p.* = false;
                    }
                }
                // Data#initialize freezes, and CRuby's rb_struct_initialize does too.
                if (self.rt.lookupConstant("Data")) |data| {
                    if (isSubclassOf(klass.get(), data)) try object.freeze(self.rt, v.get());
                }
                return self.leave(v.get(), partial);
            },
            TYPE_USRMARSHAL => {
                const path = try self.readUnique();
                const klass = scope.holdRef(try self.path2classOnly(path));
                const v = scope.holdRef(try self.allocByKlass(klass.get()));
                if (!extmod.get().isNil()) try self.extendWithModules(v.get(), extmod);
                _ = try self.registerEntry(v.get());
                const id_marshal_load = try self.rt.intern("marshal_load");
                if (self.rt.findMethod(v.get(), id_marshal_load) == null) {
                    return self.rt.raisef(self.rt.eTypeError, "instance of {s} needs to have method 'marshal_load'", .{path});
                }
                const dump_data = scope.holdRef(try self.readObject());
                _ = try self.rt.dispatch(id_marshal_load, v.get(), &.{dump_data.get()});
                if (klass.get() == self.rt.cRational or klass.get() == self.rt.cComplex) {
                    try object.freeze(self.rt, v.get());
                }
                return self.leaveUser(v.get(), partial);
            },
            TYPE_USERDEF => {
                const path = try self.readUnique();
                const klass = scope.holdRef(try self.path2classOnly(path));
                const bytes = try self.readSizedBytesAlloc();
                defer self.rt.mem.free(bytes);
                const data_str = scope.holdRef(try RString.initIn(self.rt, bytes, self.rt.cString, .ascii_8bit));
                if (ivp) |p| {
                    if (p.*) {
                        var has_enc = false;
                        try self.readIvars(data_str.get(), &has_enc);
                        p.* = false;
                    }
                }
                const id_load = try self.rt.intern("_load");
                if (self.rt.findMethod(klass.get(), id_load) == null) {
                    return self.rt.raisef(self.rt.eTypeError, "class {s} needs to have method '_load'", .{path});
                }
                const v = scope.holdRef(try self.rt.dispatch(id_load, klass.get(), &.{data_str.get()}));
                // Numbered after its ivars, the order `dump` writes them in: a Time's
                // `zone` string comes before the Time.
                _ = try self.registerEntry(v.get());
                if (!extmod.get().isNil()) try self.extendWithModules(v.get(), extmod);
                return self.leaveUser(v.get(), partial);
            },
            TYPE_CLASS => {
                const idx = try self.prepareEntry();
                const bytes = try self.readSizedBytesAlloc();
                defer self.rt.mem.free(bytes);
                const v = scope.holdRef(try self.path2classOnly(bytes));
                _ = try self.storeEntry(idx, v.get());
                return self.leave(v.get(), partial);
            },
            TYPE_MODULE => {
                const idx = try self.prepareEntry();
                const bytes = try self.readSizedBytesAlloc();
                defer self.rt.mem.free(bytes);
                const v = scope.holdRef(try self.path2moduleOnly(bytes));
                _ = try self.storeEntry(idx, v.get());
                return self.leave(v.get(), partial);
            },
            TYPE_MODULE_OLD => {
                const idx = try self.prepareEntry();
                const bytes = try self.readSizedBytesAlloc();
                defer self.rt.mem.free(bytes);
                const v = scope.holdRef(try self.path2class(bytes));
                _ = try self.storeEntry(idx, v.get());
                return self.leave(v.get(), partial);
            },
            TYPE_SYMBOL => {
                const sym = try self.readSymbolReal(ivp != null and ivp.?.*);
                if (ivp) |p| p.* = false;
                return self.leave(sym, partial);
            },
            TYPE_SYMLINK => {
                if (ivp != null and ivp.?.*) {
                    return self.rt.raiseWith(self.rt.eArgumentError, "dump format error (symlink with encoding)");
                }
                return self.readSymlink();
            },
            else => return self.rt.raisef(self.rt.eArgumentError, "dump format error(0x{x})", .{c}),
        }
    }

    fn readRegexp(self: *Loader, klass_arg: Value, idx: usize, ivp: ?*bool, extmod: handle.Local(RArray), partial: bool) Error!Value {
        const scope = self.rt.newScope();
        defer scope.release();
        const klass = scope.holdRef(klass_arg);
        const bytes = try self.readSizedBytesAlloc();
        defer self.rt.mem.free(bytes);
        const options_byte = try self.readByte();
        const src_str = scope.holdRef(try RString.initIn(self.rt, bytes, self.rt.cString, .ascii_8bit));
        var has_enc = false;
        if (ivp) |p| {
            if (p.*) {
                try self.readIvars(src_str.get(), &has_enc);
                p.* = false;
            }
        }
        var opts: regexp_mod.Options = @bitCast(options_byte & 0x07);
        if (has_enc and src_str.get().encodingIndex() != .ascii_8bit and src_str.get().encodingIndex() != .utf_8) {
            opts.fixed_encoding = true;
        }
        const v = scope.holdRef(try RRegexp.init(self.rt, src_str.get(), opts));
        if (klass.get() != self.rt.cRegexp) {
            v.get().header().setClass(self.rt.heap, klass.get());
        }
        _ = try self.storeEntry(idx, v.get());
        if (!extmod.get().isNil()) try self.extendWithModules(v.get(), extmod);
        return self.leave(v.get(), partial);
    }

    fn readArray(self: *Loader, klass: Value, idx: usize, ivp: ?*bool, extmod: handle.Local(RArray), partial: bool) Error!Value {
        const len_i = try self.readLong();
        if (len_i < 0) {
            return self.rt.raiseWith(self.rt.eArgumentError, "negative array size (or size too big)");
        }
        const len: usize = @intCast(len_i);
        const scope = self.rt.newScope();
        defer scope.release();
        const v = scope.hold(RArray, try RArray.init(self.rt, @min(len, 1024), klass));
        _ = try self.storeEntry(idx, v.get());
        if (!extmod.get().isNil()) try self.extendWithModules(v.get(), extmod);
        for (0..len) |_| {
            const elem = try self.readObject();
            try v.ptr().push(self.rt, elem);
        }
        if (ivp) |p| {
            if (p.*) {
                var has_enc = false;
                try self.readIvars(v.get(), &has_enc);
                p.* = false;
            }
        }
        return self.leave(v.get(), partial);
    }

    fn readHash(self: *Loader, klass: Value, has_def: bool, by_id: bool, idx: usize, ivp: ?*bool, extmod: handle.Local(RArray), partial: bool) Error!Value {
        const len_i = try self.readLong();
        if (len_i < 0) {
            return self.rt.raiseWith(self.rt.eArgumentError, "negative hash size (or size too big)");
        }
        const len: usize = @intCast(len_i);
        const scope = self.rt.newScope();
        defer scope.release();
        const v = scope.hold(RHash, try RHash.init(self.rt, @min(len, 1024), klass));
        if (by_id) v.ptr().by_identity = true;
        _ = try self.storeEntry(idx, v.get());
        if (!extmod.get().isNil()) try self.extendWithModules(v.get(), extmod);
        for (0..len) |_| {
            const each = self.rt.newScope();
            defer each.release();
            const key = each.holdRef(try self.readObject());
            const val = each.holdRef(try self.readObject());
            try v.ptr().put(self.rt, key.get(), val.get());
        }
        if (has_def) {
            const def_val = try self.readObject();
            self.rt.heap.writeRef(v.get(), &v.ptr().ifnone, def_val);
        }
        if (ivp) |p| {
            if (p.*) {
                var has_enc = false;
                try self.readIvars(v.get(), &has_enc);
                p.* = false;
            }
        }
        return self.leave(v.get(), partial);
    }
};

fn toLimitInt(rt: *Runtime, v: Value) Error!i64 {
    if (v.isFixnum()) return v.toInt();
    if (v.isBignum()) return rt.raiseWith(rt.eRangeError, "bignum too big to convert into 'long'");
    const id_to_int = try rt.intern("to_int");
    if (rt.findMethod(v, id_to_int) == null) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(v)});
    }
    const iv = try rt.dispatch(id_to_int, v, &.{});
    if (iv.isFixnum()) return iv.toInt();
    if (iv.isBignum()) return rt.raiseWith(rt.eRangeError, "bignum too big to convert into 'long'");
    return rt.raisef(rt.eTypeError, "can't convert {s} to Integer ({s}#to_int gives {s})", .{
        rt.nameOfClassOf(v),
        rt.nameOfClassOf(v),
        rt.nameOfClassOf(iv),
    });
}

pub fn primitiveDump(rt: *Runtime, args_arr: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const args = scope.hold(RArray, args_arr);
    const argc = args.ptr().len();
    const obj = scope.holdRef(args.ptr().slice()[0]);
    var port = scope.holdRef(Value.qnil);
    var limit: i64 = -1;

    if (argc == 2) {
        const a1 = args.ptr().slice()[1];
        if (a1.isFixnum() or a1.isBignum()) {
            limit = try toLimitInt(rt, a1);
        } else if (a1.isNil()) {
            return rt.raiseWith(rt.eTypeError, "instance of IO needed");
        } else {
            port = scope.holdRef(a1);
        }
    } else if (argc == 3) {
        const a1 = args.ptr().slice()[1];
        const a2 = args.ptr().slice()[2];
        limit = try toLimitInt(rt, a2);
        if (a1.isNil()) {
            return rt.raiseWith(rt.eTypeError, "instance of IO needed");
        }
        port = scope.holdRef(a1);
    }

    const id_write = try rt.intern("write");
    if (!port.get().isNil()) {
        if (rt.findMethod(port.get(), id_write) == null) {
            return rt.raiseWith(rt.eTypeError, "instance of IO needed");
        }
        const id_binmode = try rt.intern("binmode");
        if (rt.findMethod(port.get(), id_binmode) != null) {
            _ = try rt.dispatch(id_binmode, port.get(), &.{});
        }
    }

    const symbols = scope.hold(IdentityHash, try IdentityHash.init(rt, 8, Value.absent));
    const data = scope.hold(IdentityHash, try IdentityHash.init(rt, 8, Value.absent));

    var dumper: Dumper = .{
        .rt = rt,
        .symbols = symbols,
        .data = data,
    };
    defer dumper.deinit();

    try dumper.writeByte(MAJOR_VERSION);
    try dumper.writeByte(MINOR_VERSION);
    try dumper.writeObject(obj.get(), limit);

    const out_str = scope.holdRef(try RString.initIn(rt, dumper.buf.items, rt.cString, .ascii_8bit));
    if (!port.get().isNil()) {
        _ = try rt.dispatch(id_write, port.get(), &.{out_str.get()});
        return port.get();
    }
    return out_str.get();
}

pub fn primitiveLoad(rt: *Runtime, source_arg: Value, proc_arg: Value, freeze_arg: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    var src = scope.holdRef(source_arg);
    const proc = scope.holdRef(proc_arg);

    var is_string = src.get().isString();
    if (!is_string) {
        const id_to_str = try rt.intern("to_str");
        if (rt.findMethod(src.get(), id_to_str) != null) {
            const converted = try rt.dispatch(id_to_str, src.get(), &.{});
            if (!converted.isString()) {
                return rt.raisef(rt.eTypeError, "can't convert {s} to String ({s}#to_str gives {s})", .{
                    rt.nameOfClassOf(src.get()),
                    rt.nameOfClassOf(src.get()),
                    rt.nameOfClassOf(converted),
                });
            }
            src = scope.holdRef(converted);
            is_string = true;
        }
    }

    if (!is_string) {
        const id_read = try rt.intern("read");
        const id_getc = try rt.intern("getc");
        const id_getbyte = try rt.intern("getbyte");
        if (rt.findMethod(src.get(), id_read) == null or
            (rt.findMethod(src.get(), id_getc) == null and rt.findMethod(src.get(), id_getbyte) == null))
        {
            return rt.raiseWith(rt.eTypeError, "instance of IO needed");
        }
        const id_binmode = try rt.intern("binmode");
        if (rt.findMethod(src.get(), id_binmode) != null) {
            _ = try rt.dispatch(id_binmode, src.get(), &.{});
        }
    }

    const symbols = scope.hold(RArray, try RArray.init(rt, 16, rt.cArray));
    const data = scope.hold(RArray, try RArray.init(rt, 16, rt.cArray));
    const partial = scope.hold(IdentityHash, try IdentityHash.init(rt, 8, Value.absent));
    var loader: Loader = .{
        .rt = rt,
        .src = src,
        .is_string = is_string,
        .symbols = symbols,
        .data = data,
        .partial = partial,
        .proc = proc,
        .freeze = freeze_arg.isTruthy(),
    };
    defer loader.deinit();

    const major = try loader.readByte();
    const minor = try loader.readByte();
    if (major != MAJOR_VERSION or minor > MINOR_VERSION) {
        return rt.raisef(
            rt.eTypeError,
            "incompatible marshal file format (can't be read)\n\tformat version {d}.{d} required; {d}.{d} given",
            .{ MAJOR_VERSION, MINOR_VERSION, major, minor },
        );
    }

    return loader.readObject();
}

const testing = std.testing;
const Process = @import("process.zig").Process;

test "Marshal loads a string in any other encoding as binary" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\sjis = Marshal.load("\x04\bI\"\a\x82\xA0\x06:\rencoding\"\x0EShift_JIS".b)
        \\ascii = Marshal.load("\x04\bI\"\x06a\x06:\x06EF".b)
        \\[sjis.bytes, sjis.encoding, ascii.encoding, Marshal.load(Marshal.dump("あ")).encoding, Marshal.load(Marshal.dump("\xff".b)).encoding].inspect
    );
    try testing.expectEqualStrings(
        "[[130, 160], #<Encoding:BINARY (ASCII-8BIT)>, #<Encoding:UTF-8>, #<Encoding:UTF-8>, #<Encoding:BINARY (ASCII-8BIT)>]",
        out.cast(RString).slice(),
    );
}

test "Marshal dumps a Float in CRuby's shortest form, however large or small" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // CRuby's bytes after the 4-byte header ("\x04\bf" and the length).
    const out = try vm.evalString(mem,
        \\fs = [1.0e300, -1.0e-300, 100.0, 1.5, 0.001, 0.0001, 123456789012345680.0, 1.0e16, 5.0e-324, 1.7976931348623157e308, -2.5e-5, 12345.678]
        \\[fs.map { |f| Marshal.dump(f)[4..] }, fs.all? { |f| Marshal.load(Marshal.dump(f)).eql?(f) }].inspect
    );
    try testing.expectEqualStrings(
        \\[["1e300", "-1e-300", "1e2", "1.5", "0.001", "0.0001", "1.2345678901234568e17", "1e16", "5e-324", "1.7976931348623157e308", "-2.5e-5", "12345.678"], true]
    , out.cast(RString).slice());
}

test "Marshal round-trips core types, links, and user hooks" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ a = [nil, true, false, 0, 42, -42, (1 << 30), -(1 << 30) - 1, 1 << 80, -(1 << 80)]
        \\ b = [1.5, -0.0, 1.0 / 0.0, -1.0 / 0.0, :sym, :"utf8_\u{3042}", "hello", "bin".b]
        \\ c = [Rational(2, 3), Complex(1, -2), Encoding::UTF_8, Encoding::EUC_JP, String, Comparable]
        \\ Marshal.load(Marshal.dump([a, b, c])) == [a, b, c]
    ));

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ r1, r2, re, h, s = Marshal.load(Marshal.dump([1..5, 1...5, /abc/i, { "k" => [1, 2] }, Set.new([10, 20])]))
        \\ r1.begin == 1 && r1.end == 5 && !r1.exclude_end? &&
        \\   r2.begin == 1 && r2.end == 5 && r2.exclude_end? &&
        \\   re.source == "abc" && re.options == (/abc/i).options &&
        \\   h["k"] == [1, 2] && s.to_a == [10, 20]
    ));

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ cyc = []
        \\ cyc << cyc
        \\ loaded = Marshal.load(Marshal.dump(cyc))
        \\ loaded.equal?(loaded[0])
    ));

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ class UserMarshalBox
        \\   attr_reader :v
        \\   def initialize v
        \\     @v = v
        \\   end
        \\   def marshal_dump
        \\     [@v, @v * 2]
        \\   end
        \\   def marshal_load data
        \\     @v = data[0] + data[1]
        \\   end
        \\ end
        \\ class UserDefBox
        \\   attr_reader :s
        \\   def initialize s
        \\     @s = s
        \\   end
        \\   def _dump limit
        \\     @s.upcase
        \\   end
        \\   def self._load str
        \\     new(str)
        \\   end
        \\ end
        \\ u1 = Marshal.load(Marshal.dump(UserMarshalBox.new(7)))
        \\ u2 = Marshal.load(Marshal.dump(UserDefBox.new("abc")))
        \\ u1.v == 21 && u2.s == "ABC"
    ));

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ frozen_arr = Marshal.load(Marshal.dump(["a", [1, 2]]), freeze: true)
        \\ frozen_arr.frozen? && frozen_arr[0].frozen? && frozen_arr[1].frozen?
    ));
}

test "Marshal dumps an object whose ivars hold heap values" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ o = Object.new
        \\ 200.times { |i| o.instance_variable_set(:"@v#{i}", ["s#{i}", i.to_f]) }
        \\ s = +"str"
        \\ s.instance_variable_set(:@a, ["x", "y"])
        \\ c = Marshal.load(Marshal.dump([o, s]))
        \\ c[0].instance_variables.size == 200 &&
        \\   c[0].instance_variable_get(:@v199) == ["s199", 199.0] &&
        \\   c[1].instance_variable_get(:@a) == ["x", "y"]
    ));
}
