const std = @import("std");
const Value = @import("value.zig").Value;
const Gc = @import("gc.zig").Gc;
const Heap = @import("heap.zig").Heap;
const hash = @import("hash.zig");
const encoding = @import("encoding.zig");
const CodeRange = @import("encoding/coderange.zig").CodeRange;
const class = @import("class.zig");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;

const Process = @import("process.zig").Process;

// For the switches below only, and deliberately not re-exported: callers reach each
// type through its own file, the way `hash.RHash` already does.
const RString = @import("string.zig").RString;
const io = @import("io.zig");
const RIO = io.RIO;
const RRegexp = @import("regexp.zig").RRegexp;
const RMatchData = @import("regexp.zig").RMatchData;
const bignum = @import("bignum.zig");
const RBignum = bignum.RBignum;
const numeric = @import("numeric.zig");
const RFloat = numeric.RFloat;
const RClass = class.RClass;
const RArray = @import("array.zig").RArray;
const RRange = @import("range.zig").RRange;
const ArrayBuffer = @import("array.zig").ArrayBuffer;
const RMethod = @import("method.zig").RMethod;
const RMethodDef = @import("method.zig").RMethodDef;
const RMethodType = @import("method.zig").RMethodType;
const RRactor = @import("ractor.zig").RRactor;
const RPort = @import("ractor.zig").RPort;
const RMethodObj = @import("method.zig").RMethodObj;
const RCRef = @import("method.zig").RCRef;
const RBlock = @import("method.zig").RBlock;
const RISeq = @import("iseq.zig").RISeq;
const RCallInfo = @import("iseq.zig").RCallInfo;
const RIvarCacheTable = @import("iseq.zig").RIvarCacheTable;
const RMethodCacheTable = @import("iseq.zig").RMethodCacheTable;
const RMethodCacheEntry = @import("iseq.zig").RMethodCacheEntry;
const RIsACacheEntry = @import("iseq.zig").RIsACacheEntry;
const RConstCacheEntry = @import("iseq.zig").RConstCacheEntry;
const RException = @import("exception.zig").RException;
const RData = @import("data.zig").RData;
const RStruct = @import("struct.zig").RStruct;
const ShapeWord = @import("shape.zig").ShapeWord;
const ShapeId = @import("shape.zig").ShapeId;
const SymbolId = @import("symbol.zig").SymbolId;
const SymbolKind = @import("symbol.zig").SymbolKind;
const RSymbol = @import("symbol.zig").RSymbol;
const DynamicSymbolTable = @import("symbol.zig").DynamicSymbolTable;
const handle = @import("handle.zig");
const FieldLayout = @import("shape.zig").FieldLayout;
const RThread = @import("thread.zig").RThread;
const RFiber = @import("fiber.zig").RFiber;
const IdTable = @import("id_table.zig").IdTable;
const WeakList = @import("weak_list.zig").WeakList;
const WeakMapTable = @import("weak_map.zig").WeakMapTable;
const RWeakMap = @import("weak_map.zig").RWeakMap;
const FstringTable = @import("fstring.zig").FstringTable;

pub const Layout = enum(u8) {
    string,
    array,
    array_buffer,
    class,
    module,
    id_table,
    hash,
    set,
    st_hash,
    method,
    method_def,
    bound_method,
    iseq,
    call_info,
    ivar_cache_table,
    method_cache_table,
    method_cache_entry,
    isa_cache_entry,
    const_cache_entry,
    cref,
    block,
    object,
    fields,
    iclass,
    exception,
    data,
    io,
    range,
    regexp,
    match_data,
    thread,
    fiber,
    bignum,
    weak_list,
    fstring_table,
    dynamic_symbol_table,
    symbol,
    weak_map_table,
    weak_map,
    float,
    struct_,
    ivar_type,
    method_type,
    ractor,
    port,
};

pub const Atom = enum {
    fixnum,
    bignum,
    flonum,
    /// A Float a flonum can't hold, boxed in an `RFloat`.
    heap_float,
    symbol,
    nil,
    true_,
    false_,
    string,
    array,
    hash,
    class,
    module,
    object,
    exception,
    data,
    io,
    cref,
    block,

    /// The builtin class every value of this atom is an instance of, if there is one.
    pub fn className(atom: Atom) ?[]const u8 {
        return switch (atom) {
            .fixnum, .bignum => "Integer",
            .flonum, .heap_float => "Float",
            .symbol => "Symbol",
            .nil => "NilClass",
            .true_ => "TrueClass",
            .false_ => "FalseClass",
            .string => "String",
            .array => "Array",
            .hash => "Hash",
            else => null,
        };
    }

    /// Its class can't be subclassed, or no subclass instance can have this atom.
    pub fn isFinal(atom: Atom) bool {
        return switch (atom) {
            .fixnum, .bignum, .flonum, .heap_float, .symbol, .nil, .true_, .false_ => true,
            else => false,
        };
    }
};

pub const Atoms = std.EnumSet(Atom);

/// What an Array, a Set, or a Hash's keys hold: a small lattice, plus whether
/// nil is in there too. It is an upper bound, so removing the only String from an `any`
/// collection leaves it `any` until the collection is empty.
pub const ElementKind = bitpack struct(u8) {
    /// Of the elements that aren't nil.
    base: Base = .empty,
    nil: bool = false,

    pub const Base = enum(u7) {
        empty,
        /// Integers, by the narrowest of these that holds them all. Each one's range
        /// contains the ones before it, so where two meet is the later. A bignum is `any`.
        u8,
        i16,
        i32,
        fixnum,
        float,
        /// Subclasses of String too.
        string,
        symbol,
        /// Mixed, or something without a kind of its own.
        any,

        /// `v` isn't nil.
        inline fn of(v: Value) Base {
            if (v.isFixnum()) return ofInt(v.toInt());
            if (v.isFlonum()) return .float;
            if (v.isStaticSymbol()) return .symbol;
            if (!v.isHeapObject()) return .any;
            return switch (v.header().bits.layout) {
                .float => .float,
                .string => .string,
                .symbol => .symbol,
                else => .any,
            };
        }

        inline fn ofInt(n: i64) Base {
            if (std.math.cast(u8, n) != null) return .u8;
            if (std.math.cast(i16, n) != null) return .i16;
            return if (std.math.cast(i32, n) != null) .i32 else .fixnum;
        }

        pub inline fn isInt(self: Base) bool {
            return switch (self) {
                .u8, .i16, .i32, .fixnum => true,
                .empty, .float, .string, .symbol, .any => false,
            };
        }

        inline fn join(a: Base, b: Base) Base {
            if (a == b or b == .empty) return a;
            if (a == .empty) return b;
            return if (a.isInt() and b.isInt()) @fromBackingInt(@max(@backingInt(a), @backingInt(b))) else .any;
        }
    };

    /// No elements at all. A collection of nothing but nils has the `nil` bit.
    pub const empty: ElementKind = .{};

    pub inline fn of(v: Value) ElementKind {
        return if (v.isNil()) .{ .nil = true } else .{ .base = .of(v) };
    }

    pub inline fn join(a: ElementKind, b: ElementKind) ElementKind {
        return .{ .base = a.base.join(b.base), .nil = a.nil or b.nil };
    }

    /// The kind of a collection of kind `self` once `v` is in it.
    pub inline fn with(self: ElementKind, v: Value) ElementKind {
        return if (self.holds(v)) self else self.widened(v);
    }

    pub noinline fn widened(self: ElementKind, v: Value) ElementKind {
        return self.join(.of(v));
    }

    /// Whether a collection of kind `self` is still that kind once `v` is in it.
    pub inline fn holds(self: ElementKind, v: Value) bool {
        if (v.isFixnum()) {
            const r = fixnum_ranges[@backingInt(self.base)];
            return v.raw() +% r.bias <= r.last;
        }
        if (v.isNil()) return self.nil;
        return self.base == .any or self.base == Base.of(v);
    }

    /// The Fixnums each kind holds, as tagged words: adding `bias` to one in range gives
    /// at most `last`. A tagged word is odd, so a `last` of 0 holds none.
    const fixnum_ranges = blk: {
        const Range = struct { bias: u64 = 0, last: u64 = 0 };
        var out: [@typeInfo(Base).@"enum".field_names.len]Range = @splat(.{});
        out[@backingInt(Base.u8)] = .{ .last = (1 << 9) - 1 };
        out[@backingInt(Base.i16)] = .{ .bias = 1 << 16, .last = (1 << 17) - 1 };
        out[@backingInt(Base.i32)] = .{ .bias = 1 << 32, .last = (1 << 33) - 1 };
        out[@backingInt(Base.fixnum)] = .{ .last = std.math.maxInt(u64) };
        out[@backingInt(Base.any)] = .{ .last = std.math.maxInt(u64) };
        break :blk out;
    };

    /// Whether a declared type that let in what a collection of kind `self` holds has to
    /// let in `v`. Never for a String: `Array[MyString]` doesn't take every String.
    pub inline fn provesType(self: ElementKind, v: Value) bool {
        if (v.isNil()) return self.nil;
        return switch (self.base) {
            .u8, .i16, .i32, .fixnum => v.isFixnum(),
            .float, .symbol => self.base == Base.of(v),
            .empty, .string, .any => false,
        };
    }
};

const falsy: Atoms = .initMany(&.{ .nil, .false_ });

/// What the compiler knows about a value: its representation, as atoms a guard can
/// check, and the class it is an instance of, by name.
pub const TypeSet = struct {
    atoms: Atoms,
    /// Only what the atoms can't already say; `className` reads the atoms first.
    class: Class = .any,

    pub const Class = union(enum) {
        any,
        /// This class, or a subclass of it.
        inexact: []const u8,
        /// This class and no subclass.
        exact: []const u8,

        fn name(self: Class) ?[]const u8 {
            return switch (self) {
                .any => null,
                .inexact, .exact => |n| n,
            };
        }

        fn eql(a: Class, b: Class) bool {
            if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
            return a == .any or std.mem.eql(u8, a.name().?, b.name().?);
        }

        /// Where two paths merge: exact only if both are.
        fn join(a: Class, b: Class) Class {
            const x = a.name() orelse return .any;
            const y = b.name() orelse return .any;
            if (!std.mem.eql(u8, x, y)) return .any;
            return if (a == .exact and b == .exact) a else .{ .inexact = x };
        }

        /// Both hold, so keep the more specific. Two different names can both hold
        /// when one class is a subclass of the other; `b` is the guard's, and wins
        /// unless `a` is already exact.
        fn narrow(a: Class, b: Class) Class {
            const y = b.name() orelse return a;
            const x = a.name() orelse return b;
            if (std.mem.eql(u8, x, y)) return if (b == .exact) b else a;
            return if (a == .exact) a else b;
        }
    };

    /// Nothing reaches this value.
    pub const bottom: TypeSet = .{ .atoms = .empty };

    /// Could be anything.
    pub const top: TypeSet = .{ .atoms = .full };

    /// The set packed as a bit mask, so an instruction word can carry one.
    pub const Bits = @FieldType(@FieldType(Atoms, "bits"), "mask");

    pub fn initOne(atom: Atom) TypeSet {
        if (@inComptime()) @setEvalBranchQuota(10_000);
        return .{ .atoms = .initOne(atom) };
    }

    pub fn initMany(atoms: []const Atom) TypeSet {
        if (@inComptime()) @setEvalBranchQuota(10_000);
        return .{ .atoms = .initMany(atoms) };
    }

    pub fn fromBits(bits: Bits) TypeSet {
        return .{ .atoms = .{ .bits = .{ .mask = bits } } };
    }

    pub fn toBits(self: TypeSet) Bits {
        return self.atoms.bits.mask;
    }

    pub inline fn atomIn(v: Value, bits: Bits) bool {
        const set = fromBits(bits);
        if (v.isFixnum()) return set.contains(.fixnum);
        return atomInSlow(v, set);
    }

    noinline fn atomInSlow(v: Value, set: TypeSet) bool {
        const atom = v.atomOf() orelse return false;
        return set.contains(atom);
    }

    pub fn conversionName(rt: *Runtime, v: Value) []const u8 {
        if (v.isNil()) return "nil";
        if (v == Value.qtrue) return "true";
        if (v == Value.qfalse) return "false";
        return rt.nameOfClassOf(v);
    }

    pub fn declaredName(buf: []u8, bits: Bits, class_val: ?Value) []const u8 {
        var name_buf: [128]u8 = undefined;
        const path = if (class_val) |k|
            (if (k.isHeapObject() and (k.isClass() or k.isModule())) k.cast(RClass).class2name(&name_buf) else "?")
        else
            null;
        return declaredNameWithPath(buf, bits, path);
    }

    pub fn declaredNameWithPath(buf: []u8, bits: Bits, class_path: ?[]const u8) []const u8 {
        var w = std.Io.Writer.fixed(buf);
        const set = fromBits(bits);
        var first = true;
        const sep = struct {
            fn put(wr: *std.Io.Writer, f: *bool, name: []const u8) void {
                wr.print("{s}{s}", .{ if (f.*) "" else " | ", name }) catch {};
                f.* = false;
            }
        }.put;
        if (class_path) |p| sep(&w, &first, p);
        if (set.contains(.fixnum) or set.contains(.bignum)) sep(&w, &first, "Integer");
        const named = [_]struct { Atom, []const u8 }{
            .{ .flonum, "Float" }, .{ .symbol, "Symbol" }, .{ .string, "String" }, .{ .array, "Array" }, .{ .hash, "Hash" },
        };
        for (named) |n| if (set.contains(n[0])) sep(&w, &first, n[1]);
        if (set.contains(.true_) and set.contains(.false_)) {
            sep(&w, &first, "bool");
        } else if (set.contains(.true_)) {
            sep(&w, &first, "true");
        } else if (set.contains(.false_)) sep(&w, &first, "false");
        if (set.contains(.nil)) sep(&w, &first, "nil");
        return w.buffered();
    }

    pub fn withClass(self: TypeSet, name: []const u8) TypeSet {
        return init(self.atoms, .{ .inexact = name });
    }

    pub fn withExactClass(self: TypeSet, name: []const u8) TypeSet {
        return init(self.atoms, .{ .exact = name });
    }

    /// Keeps `known` only where it says more than the atoms, so equal facts compare equal.
    /// Atoms naming a different class win.
    fn init(atoms: Atoms, known: Class) TypeSet {
        const set: TypeSet = .{ .atoms = atoms };
        if (set.isBottom()) return set;
        const implied = set.atomClass() orelse return .{ .atoms = atoms, .class = known };
        const upgrade = known == .exact and implied == .inexact and std.mem.eql(u8, known.exact, implied.inexact);
        return if (upgrade) .{ .atoms = atoms, .class = known } else set;
    }

    /// What is known about the class, from the atoms and the stored class together.
    pub fn classOf(self: TypeSet) Class {
        if (self.isBottom()) return .any;
        const implied = self.atomClass() orelse return self.class;
        return if (self.class == .exact) self.class else implied;
    }

    /// The class every value here is an instance of, a subclass's instance included.
    pub fn className(self: TypeSet) ?[]const u8 {
        return self.classOf().name();
    }

    /// The class every value here is an instance of, if no value can be a subclass's.
    pub fn exactClassName(self: TypeSet) ?[]const u8 {
        const known = self.classOf();
        return if (known == .exact) known.exact else null;
    }

    fn atomClass(self: TypeSet) ?Class {
        return switch (self.atoms.bits.mask) {
            Atoms.initOne(.fixnum).bits.mask,
            Atoms.initOne(.bignum).bits.mask,
            Atoms.initMany(&.{ .fixnum, .bignum }).bits.mask,
            => .{ .exact = "Integer" },
            Atoms.initOne(.flonum).bits.mask,
            Atoms.initOne(.heap_float).bits.mask,
            Atoms.initMany(&.{ .flonum, .heap_float }).bits.mask,
            => .{ .exact = "Float" },
            Atoms.initOne(.symbol).bits.mask => .{ .exact = "Symbol" },
            Atoms.initOne(.nil).bits.mask => .{ .exact = "NilClass" },
            Atoms.initOne(.true_).bits.mask => .{ .exact = "TrueClass" },
            Atoms.initOne(.false_).bits.mask => .{ .exact = "FalseClass" },
            Atoms.initOne(.string).bits.mask => .{ .inexact = "String" },
            Atoms.initOne(.array).bits.mask => .{ .inexact = "Array" },
            Atoms.initOne(.hash).bits.mask => .{ .inexact = "Hash" },
            else => null,
        };
    }

    /// Widening: the dataflow join, used where two paths merge.
    pub fn meet(self: TypeSet, other: TypeSet) TypeSet {
        if (self.isBottom()) return other;
        if (other.isBottom()) return self;
        return init(self.atoms.unionWith(other.atoms), self.classOf().join(other.classOf()));
    }

    /// Narrowing, used where a guard proves something. Disjoint sets give
    /// `bottom`, which is the honest answer: the guard cannot be reached.
    pub fn intersect(self: TypeSet, other: TypeSet) TypeSet {
        return init(self.atoms.intersectWith(other.atoms), self.classOf().narrow(other.classOf()));
    }

    pub fn without(self: TypeSet, other: TypeSet) TypeSet {
        return init(self.atoms.differenceWith(other.atoms), self.classOf());
    }

    pub fn eql(self: TypeSet, other: TypeSet) bool {
        return self.atoms.eql(other.atoms) and self.class.eql(other.class);
    }

    /// Every atom: a guard on it checks nothing at run time.
    pub fn hasEveryAtom(self: TypeSet) bool {
        return self.atoms.eql(.full);
    }

    pub fn contains(self: TypeSet, atom: Atom) bool {
        return self.atoms.contains(atom);
    }

    pub fn isBottom(self: TypeSet) bool {
        return self.atoms.count() == 0;
    }

    pub fn isOnly(self: TypeSet, atom: Atom) bool {
        return self.atoms.count() == 1 and self.contains(atom);
    }

    /// The single `Atom` this set contains, or null when it holds zero or more
    /// than one. Lets a caller key a table on a value's proven type.
    pub fn singleAtom(self: TypeSet) ?Atom {
        if (self.atoms.count() != 1) return null;
        var it = self.atoms.iterator();
        return it.next().?;
    }

    pub fn cannotBe(self: TypeSet, atom: Atom) bool {
        return !self.isBottom() and !self.contains(atom);
    }

    pub fn definitelyTruthy(self: TypeSet) bool {
        return !self.isBottom() and self.atoms.intersectWith(falsy).count() == 0;
    }

    /// What's left once a truthiness test passes.
    pub fn withoutFalsy(self: TypeSet) TypeSet {
        return init(self.atoms.differenceWith(falsy), self.classOf());
    }

    /// What's left once a truthiness test fails.
    pub fn onlyFalsy(self: TypeSet) TypeSet {
        return .{ .atoms = self.atoms.intersectWith(falsy) };
    }

    pub fn definitelyFalsy(self: TypeSet) bool {
        return !self.isBottom() and self.atoms.subsetOf(falsy);
    }

    pub fn format(self: TypeSet, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.hasEveryAtom()) {
            try w.print("any", .{});
        } else try self.formatAtoms(w);
        switch (self.class) {
            .any => {},
            .inexact => |name| try w.print(" {s}", .{name}),
            .exact => |name| try w.print(" exactly {s}", .{name}),
        }
    }

    fn formatAtoms(self: TypeSet, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{{", .{});
        var it = self.atoms.iterator();
        var first = true;
        while (it.next()) |atom| {
            if (!first) try w.print(", ", .{});
            try w.print("{s}", .{@tagName(atom)});
            first = false;
        }
        try w.print("}}", .{});
    }
};

pub const ObjectHeader = extern struct {
    /// Everything that fits in a word and is not a reference.
    bits: Bits,

    class: Value = Value.absent,

    pub const Bits = bitpack struct(u64) {
        layout: Layout,
        /// Bit 0 `hash_from_address`, bit 1 `has_hash_field` (see `identityHash`), bit 2
        /// `shareable_flag`, bit 3 `fstring_flag`, bit 4 `has_finalizer_flag`, bit 5
        /// `exact_builtin_flag`, bit 6 `shared_buffer_flag`, bit 7 `locked_flag`.
        flags: u8 = 0,
        payload: Payload = .{ .raw = 0 },
        shape: ShapeWord = .{ .id = .root, .layout = .none },

        /// For an object born with its one embedded field.
        pub fn embedded(layout: Layout, klass: Value) Bits {
            const start: ShapeId = if (klass.isHeapObject()) klass.cast(RClass).startShape() else .root;
            return .{ .layout = layout, .shape = .{ .id = start, .layout = .embedded, .capacity = 1 } };
        }
    };

    pub const Payload = bitpack union {
        raw: u16,
        string: bitpack struct(u16) { encoding: encoding.Enc, coderange: CodeRange = .unknown, evacuated: u1 = 0, user_flags: u5 = 0 },
        fields: bitpack struct(u16) { cap: u8, _rest: u8 = 0 },
        /// `enc` is what the compiled pattern was built for, which `prepare` can
        /// change; the source string keeps the literal's own encoding.
        regexp: bitpack struct(u16) { options: u8, enc: encoding.Enc },
        bignum: bitpack struct(u16) { negative: u1, _rest: u15 = 0 },
        block: bitpack struct(u16) { lambda: u1 = 0, proc: u1 = 0, isolated: u1 = 0, symbol_proc: u1 = 0, _rest: u12 = 0 },
        data: bitpack struct(u16) { cext: u1 = 0, user_flags: u15 = 0 },
        array: bitpack struct(u16) { elements: ElementKind, _rest: u8 = 0 },
    };

    comptime {
        std.debug.assert(@bitOffsetOf(Bits, "shape") == 32);
    }

    pub fn setClass(self: *ObjectHeader, heap: *Heap, klass: Value) void {
        _ = @atomicRmw(u8, flagsByte(Value.fromHeapPtr(self)), .And, ~exact_builtin_flag, .release);
        heap.publishRef(Value.fromHeapPtr(self), &self.class, klass);
    }

    /// Atomic, because another Ractor reads a class's shape while its owner adds
    /// ivars, and may set `flags` in the same word.
    pub fn shape(self: *const ObjectHeader) ShapeWord {
        return @bitCast(@atomicLoad(u32, shapeHalf(@constCast(self)), .acquire));
    }

    /// Release: a reader that sees the new shape sees the fields it describes.
    pub fn setShape(self: *ObjectHeader, word: ShapeWord) void {
        @atomicStore(u32, shapeHalf(self), @bitCast(word), .release);
    }

    fn shapeHalf(self: *ObjectHeader) *u32 {
        const halves: *[2]u32 = @ptrCast(&self.bits);
        return &halves[if (@import("builtin").cpu.arch.endian() == .little) 1 else 0];
    }

    pub fn fieldSlots(self: *ObjectHeader) []Value {
        const base: [*]u8 = @ptrCast(self);
        const items: [*]Value = @ptrCast(@alignCast(base + @sizeOf(ObjectHeader)));
        return items[0..self.shape().capacity];
    }

    /// The cell this receiver's fields live in: itself, or its `RFields`.
    pub fn fieldsOwner(self: *ObjectHeader) Value {
        return switch (self.shape().layout) {
            .embedded => Value.fromHeapPtr(self),
            .spilled => self.spilledFields(),
            // No field storage to own: a caller must transition first.
            .side_table, .none => unreachable,
        };
    }

    pub fn fieldsBase(self: *ObjectHeader) []Value {
        return self.fieldsBaseWith(self.shape());
    }

    pub inline fn fieldsBaseWith(self: *ObjectHeader, word: ShapeWord) []Value {
        return switch (word.layout) {
            .embedded => blk: {
                const base: [*]u8 = @ptrCast(self);
                const items: [*]Value = @ptrCast(@alignCast(base + @sizeOf(ObjectHeader)));
                break :blk items[0..word.capacity];
            },
            .spilled => self.spilledFields().cast(RFields).slots(),
            .side_table, .none => unreachable,
        };
    }

    pub inline fn fieldsOwnerWith(self: *ObjectHeader, word: ShapeWord) Value {
        return switch (word.layout) {
            .embedded => Value.fromHeapPtr(self),
            .spilled => self.spilledFields(),
            .side_table, .none => unreachable,
        };
    }

    /// Its owner replaces the `RFields` with `publishRef` when it grows.
    fn spilledFields(self: *ObjectHeader) Value {
        const base: [*]u8 = @ptrCast(self);
        const items: [*]Value = @ptrCast(@alignCast(base + @sizeOf(ObjectHeader)));
        return @atomicLoad(Value, &items[0], .acquire);
    }

    /// Whether this object was bound with type arguments.
    pub fn hasBoundType(self: *const ObjectHeader, rt: *const Runtime) bool {
        return rt.shared.shapes.at(self.shape().id).boundTypesNode() != .none;
    }

    /// Give this object, which may have no ivars yet, somewhere to put them.
    pub fn prepareFields(self: *ObjectHeader, rt: *Runtime) Error!void {
        if (self.shape().layout != .none) return;

        if (self.shape().id == .root) {
            const cls = rt.realClassOf(Value.fromHeapPtr(self));
            if (cls.isHeapObject()) self.setShape(self.shape().withId(cls.cast(RClass).startShape()));
        }
        switch (self.bits.layout) {
            .block => try @as(*RBlock, @ptrCast(self)).prepareFields(rt),
            .method => try @as(*RMethod, @ptrCast(self)).prepareFields(rt),
            .array, .string, .hash, .set, .io, .regexp, .match_data, .exception, .struct_, .range, .data => self.prepareEmbeddedField(),
            else => return rt.raisef(rt.eNotImplementedError, "instance variables on {s} are not supported yet", .{rt.nameOfClassOf(Value.fromHeapPtr(self))}),
        }
    }

    fn canPrepareFields(self: *const ObjectHeader) bool {
        return self.bits.layout == .block or self.bits.layout == .method or self.canPrepareEmbeddedField();
    }

    fn canPrepareEmbeddedField(self: *const ObjectHeader) bool {
        return switch (self.bits.layout) {
            .array, .string, .hash, .set, .io, .regexp, .match_data, .exception, .struct_, .range, .data => true,
            else => false,
        };
    }

    comptime {
        // `fieldSlots` finds an embedded ivar at the first word past the header.
        for (.{ RArray, RString, hash.RHash, hash.RSet, RIO, RRegexp, RMatchData, RException, RStruct, RRange, RData }) |T| {
            std.debug.assert(@offsetOf(T, "fields") == @sizeOf(ObjectHeader));
        }
    }

    fn prepareEmbeddedField(self: *ObjectHeader) void {
        var word = self.shape();
        word.layout = .embedded;
        word.capacity = 1;
        self.setShape(word);
    }

    // Set the layout of `self` to ".spilled".  This is only used for objects
    // that will be spilled forever (basically transitioning from none to spilled
    // immediately at first iv set).
    pub fn prepareSpilledFields(self: *ObjectHeader, rt: *Runtime) Error!void {
        const scope = rt.newScope();
        defer scope.release();
        // Held before the allocation below, which may move it: `self` is stale after.
        const obj = scope.hold(ObjectHeader, Value.fromHeapPtr(self));
        const fields = scope.holdRef(try RFields.init(rt, 1));

        // Publish the spilled shape first, so `fieldSlots()[0]` names the slot we
        // then install the `RFields` pointer into.
        var word = obj.ptr().shape();
        word.layout = .spilled;
        word.capacity = 1;
        obj.ptr().setShape(word);
        rt.heap.writeRef(obj.get(), &obj.ptr().fieldSlots()[0], fields.get());
    }

    /// A complex object's ivars by name, held where a spilled one holds its `RFields`.
    pub fn complexTable(self: *ObjectHeader) *IdTable {
        std.debug.assert(self.shape().complex);
        return @atomicLoad(Value, &self.fieldSlots()[0], .acquire).cast(IdTable);
    }

    pub fn complexGet(self: *ObjectHeader, name: SymbolId) ?Value {
        const v = self.complexTable().get(name) orelse return null;
        return if (v == Value.qundef) null else v;
    }

    pub fn complexSet(self: *ObjectHeader, rt: *Runtime, name: SymbolId, val: Value) Error!void {
        self.complexTable().put(rt.heap, name, val) catch |err| switch (err) {
            error.FullTable => {
                const scope = rt.newScope();
                defer scope.release();
                const obj = scope.hold(ObjectHeader, Value.fromHeapPtr(self));
                const v = scope.holdRef(val);
                const grown = try self.complexTable().grow(rt);
                rt.heap.publishRef(obj.get(), &obj.ptr().fieldSlots()[0], grown);
                grown.cast(IdTable).put(rt.heap, name, v.get()) catch unreachable;
            },
        };
    }

    /// Moves the ivars of an object that can't take another shape into a table by
    /// name. Its shape keeps the declarations and bound types and loses the ivars, so
    /// a slot lookup finds nothing.
    pub fn goComplex(self: *ObjectHeader, rt: *Runtime) Error!void {
        const scope = rt.newScope();
        defer scope.release();
        const obj = scope.hold(ObjectHeader, Value.fromHeapPtr(self));
        const shapes = &rt.shared.shapes;
        const count: u32 = shapes.at(obj.ptr().shape().id).fieldCount();
        const table = scope.hold(IdTable, try IdTable.init(rt, std.math.ceilPowerOfTwoAssert(u32, @max(8, (count + 1) * 2))));

        // Other Ractors read a class's ivars, so none may be partway through a read
        // while its storage changes. Only the owner writes them, so `count` holds.
        const shared = switch (obj.ptr().bits.layout) {
            .class, .module, .iclass => true,
            else => false,
        };
        if (shared) rt.heap.stopWorld();
        defer if (shared) rt.heap.restartWorld();

        // Nothing allocates from here on.
        const h = obj.ptr();
        const word = h.shape();
        const fields = h.fieldsBase();
        const t = table.ptr();
        var it = shapes.fields(word.id);
        while (it.next()) |f| {
            // Newest first: an older edge of the same name is stale.
            if (fields[f.slot] != Value.qundef and t.get(f.name) == null) t.put(rt.heap, f.name, fields[f.slot]) catch unreachable;
        }
        @memset(h.fieldSlots(), Value.qundef);
        rt.heap.writeRef(obj.get(), &h.fieldSlots()[0], table.get());
        var next = word;
        next.id = shapes.withoutFields(word.id);
        next.complex = true;
        next.layout = .side_table;
        h.setShape(next);
    }
};

pub const RFields = struct {
    header: ObjectHeader,

    pub fn init(rt: *Runtime, cap: u8) !Value {
        const words = try rt.heap.allocCell(RFields.cellSize(cap));
        const buf: *RFields = @ptrCast(words.ptr);
        buf.header = .{ .bits = .{ .layout = .fields, .payload = .{ .fields = .{ .cap = cap } } } };
        @memset(buf.slots(), Value.qundef);
        return Value.fromHeapPtr(buf);
    }

    pub fn cellSize(cap: usize) usize {
        return std.mem.alignForward(usize, @sizeOf(RFields) + cap * @sizeOf(Value), @alignOf(RFields));
    }

    pub fn capacity(self: *const RFields) u8 {
        return self.header.bits.payload.fields.cap;
    }

    pub fn slots(self: *RFields) []Value {
        const base: [*]u8 = @ptrCast(self);
        const items: [*]Value = @ptrCast(@alignCast(base + @sizeOf(RFields)));
        return items[0..self.capacity()];
    }
};

pub fn ensureFields(rt: *Runtime, obj: handle.Local(ObjectHeader), index: u8) !void {
    const have = obj.ptr().fieldsBase().len;
    if (index < have) return;
    // Doubling, floored at 4: a constructor setting three ivars should allocate
    // once. Capped at 255 because a shape's `field_count` is a u8.
    try growFields(rt, obj, @intCast(@min(255, @max(4, @as(u16, index) + 1, have * 2))));
}

fn growFields(rt: *Runtime, obj: handle.Local(ObjectHeader), want: u8) !void {
    const scope = rt.newScope();
    defer scope.release();
    const fresh = scope.holdRef(try RFields.init(rt, want));

    {
        // Copy through the barrier one slot at a time: values moving into a fresh
        // cell are edges the collector has to be told about.
        const src = obj.ptr().fieldsBase();
        const dst = fresh.get().cast(RFields).slots();
        for (src, dst[0..src.len]) |v, *slot| rt.heap.writeRef(fresh.get(), slot, v);
    }

    // A spilled object may have readers on other Ractors, who must never see its
    // fields pointer cleared.
    if (obj.ptr().shape().layout == .spilled) {
        rt.heap.publishRef(obj.get(), &obj.ptr().fieldSlots()[0], fresh.get());
        return;
    }

    @memset(obj.ptr().fieldSlots(), Value.qundef);
    rt.heap.writeRef(obj.get(), &obj.ptr().fieldSlots()[0], fresh.get());

    var word = obj.ptr().shape();
    word.layout = .spilled;
    obj.ptr().setShape(word);
}

/// Freezes `v` after making room for the field `object_id` adds, so a frozen
/// object never changes layout. `Value.freeze` only sets the bit.
pub fn freeze(rt: *Runtime, v: Value) Error!void {
    if (!v.isHeapObject() or v.isFrozen()) return;
    const scope = rt.newScope();
    defer scope.release();
    const obj = scope.hold(ObjectHeader, v);
    try reserveObjectIdField(rt, obj);
    obj.get().freeze(rt);
}

fn reserveObjectIdField(rt: *Runtime, obj: handle.Local(ObjectHeader)) Error!void {
    // Classes keep their id in `RClass.object_id`.
    if (obj.get().isClass() or obj.get().isModule() or obj.get().isIClass()) return;
    const word = obj.ptr().shape();
    if (word.has_object_id) return;
    // A table can't take the id later, when other Ractors may be reading it.
    if (word.complex) {
        _ = try RObject.objObjectId(rt, obj.get());
        return;
    }
    if (rt.shared.shapes.indexOf(word.id, .object_id) != null) return;
    if (word.layout == .none) {
        if (!obj.ptr().canPrepareFields()) return;
        try obj.ptr().prepareFields(rt);
    }
    const index = rt.shared.shapes.at(obj.ptr().shape().id).fieldCount();
    if (index < obj.ptr().fieldsBase().len) return;
    if (index == 255) return;
    try growFields(rt, obj, index + 1);
}

/// Whether `object_id` could add its field to `v` without growing it.
pub fn hasObjectIdRoom(rt: *const Runtime, v: Value) bool {
    const h = v.header();
    switch (h.bits.layout) {
        .bignum, .float, .class, .module, .iclass, .ractor, .port => return true,
        else => {},
    }
    const word = h.shape();
    if (word.has_object_id or word.complex) return true;
    return switch (word.layout) {
        .side_table => true,
        // Only blocks and methods allocate to get field storage.
        .none => h.bits.layout != .block and h.bits.layout != .method,
        .embedded, .spilled => blk: {
            if (rt.shared.shapes.indexOf(word.id, .object_id) != null) break :blk true;
            const n = rt.shared.shapes.at(word.id).fieldCount();
            break :blk n == 255 or n < h.fieldsBase().len;
        },
    };
}

pub const RObject = struct {
    header: ObjectHeader,

    comptime {
        std.debug.assert(@sizeOf(RObject) == @sizeOf(RFields));
        std.debug.assert(@sizeOf(RObject) == @sizeOf(ObjectHeader));
    }

    pub const min_capacity: u8 = 1;
    pub const max_capacity: u8 = std.math.maxInt(u8);

    pub fn shape(self: *const RObject) ShapeWord {
        return self.header.shape();
    }

    pub fn setShape(self: *RObject, word: ShapeWord) void {
        self.header.setShape(word);
    }

    /// Total cell size for `cap` embedded slots, aligned for the next object.
    pub fn cellSize(cap: usize) usize {
        return std.mem.alignForward(usize, @sizeOf(RObject) + cap * @sizeOf(Value), @alignOf(RObject));
    }

    /// How many slots this object was allocated with.
    pub fn capacity(self: *const RObject) u8 {
        return self.shape().capacity;
    }

    /// The embedded slot region. Ivars when `.embedded`; when `.spilled`, slot 0
    /// holds the `RFields` pointer and the rest are dead (and nil, so the collector
    /// does not retain what the spill copied out).
    pub fn slots(self: *RObject) []Value {
        return self.header.fieldSlots();
    }

    /// The cell this object's fields live in itself, or its `RFields`
    pub fn fieldsOwner(self: *RObject) Value {
        return self.header.fieldsOwner();
    }

    pub fn fieldsBase(self: *RObject) []Value {
        return self.header.fieldsBase();
    }

    pub fn init(rt: *Runtime, klass: Value) !Value {
        return initCapacity(rt, min_capacity, klass);
    }

    pub inline fn initCell(words: []u64, room: u8, klass: Value) Value {
        const obj: *RObject = @ptrCast(words.ptr);
        obj.* = .{ .header = .{ .bits = .{
            .layout = .object,
            .shape = .{ .id = klass.cast(RClass).startShape(), .layout = .embedded, .capacity = room },
        }, .class = klass } };
        const fields = obj.slots();
        if (room == 1) {
            fields[0] = Value.qundef;
        } else {
            @memset(fields, Value.qundef);
        }
        return Value.fromHeapPtr(obj);
    }

    /// `cap` is a hint about how many ivars this object will take, clamped up to
    /// `min_capacity`. `Runtime.ivarEstimateOf` is where the hint comes from for
    /// `Class#new`
    pub fn initCapacity(rt: *Runtime, cap: u8, klass: Value) !Value {
        const room = @max(cap, min_capacity);
        if (rt.heap.tryFastAllocCell(RObject.cellSize(room))) |words| {
            return initCell(words, room, klass);
        }
        return initCapacitySlow(rt, room, klass);
    }

    noinline fn initCapacitySlow(rt: *Runtime, room: u8, klass: Value) !Value {
        const scope = rt.newScope();
        defer scope.release();
        const cls = scope.holdRef(klass);

        const words = try rt.heap.allocCell(RObject.cellSize(room));
        return initCell(words, room, cls.get());
    }

    pub fn objectAlloc(rt: *Runtime, klass: Value) Error!Value {
        const size = klass.cast(RClass).sizeEstimate();
        return RObject.initCapacity(rt, @intCast(size), klass);
    }

    /// `Object#class`: the receiver's class. Universal, so it is defined on `Object`.
    fn objClass(rt: *Runtime, recv: Value) Error!Value {
        return rt.realClassOf(recv);
    }

    fn objSingletonClass(rt: *Runtime, recv: Value) Error!Value {
        return rt.singletonClassOf(recv);
    }

    /// `Object#is_a?`, and `#kind_of?`
    pub fn objIsA(rt: *Runtime, recv: Value, other: Value) Error!Value {
        return kindOf(rt, recv, other);
    }

    fn objEqual(_: *Runtime, l: Value, r: Value) Error!Value {
        return if (l == r) Value.qtrue else Value.qfalse;
    }

    fn objHash(_: *Runtime, recv: Value) Error!Value {
        const h = if (recv.isDynamicSymbol())
            recv.cast(RSymbol).hash
        else if (recv.isHeapObject())
            identityHash(recv)
        else
            immediateHash(recv.raw());
        return hashToFixnum(h);
    }

    fn nextObjectId(rt: *Runtime) Error!Value {
        const OBJ_ID_INCREMENT: i128 = 16;
        const n = rt.shared.next_object_id.fetchAdd(1, .monotonic);
        const raw_id: i128 = @as(i128, n) * OBJ_ID_INCREMENT;
        return bignum.RBignum.fromI128(rt, raw_id);
    }

    /// An id in a dedicated word. Another Ractor may race to install one into a
    /// shareable object, and the first to swap it in wins.
    fn installId(rt: *Runtime, recv: Value, comptime slotOf: fn (Value) *Value) Error!Value {
        const have = @atomicLoad(Value, slotOf(recv), .acquire);
        if (have != Value.absent) return have;
        const scope = rt.newScope();
        defer scope.release();
        const held = scope.holdRef(recv);
        const id_val = try nextObjectId(rt);
        const slot = slotOf(held.get());
        if (@cmpxchgStrong(Value, slot, Value.absent, id_val, .acq_rel, .acquire)) |winner| return winner;
        // Stored again for the barrier: the swap above told the collector nothing.
        rt.heap.publishRef(held.get(), slot, id_val);
        return id_val;
    }

    /// A frozen object can be shared between Ractors, so it can't take the shape
    /// transition the usual way. `freeze` left the next field slot `undef`: swap the
    /// id into it, and only the winner publishes the shape. A loser returns what won.
    /// Nothing between the swap and the shape store can reach a safepoint, so the
    /// collector never sees one without the other. Null when there's no free slot.
    fn installFrozenId(rt: *Runtime, recv: Value) Error!?Value {
        const scope = rt.newScope();
        defer scope.release();
        const obj = scope.hold(ObjectHeader, recv);
        const id_val = try nextObjectId(rt);

        var word = obj.ptr().shape();
        if (word.layout == .none) {
            if (!obj.ptr().canPrepareEmbeddedField()) return null;
            var embedded = word;
            embedded.layout = .embedded;
            embedded.capacity = 1;
            // A loser's shape was changed under it by the winner, and is re-read.
            _ = @cmpxchgStrong(u32, ObjectHeader.shapeHalf(obj.ptr()), @bitCast(word), @bitCast(embedded), .acq_rel, .acquire);
            word = obj.ptr().shape();
        }
        if (word.layout != .embedded and word.layout != .spilled) return null;
        if (word.has_object_id) return obj.ptr().fieldsBase()[rt.shared.shapes.indexOf(word.id, .object_id).?];
        const existing = rt.shared.shapes.indexOf(word.id, .object_id);
        const next_shape = if (existing != null) word.id else (try rt.shared.shapes.transition(rt.mem, word.id, .object_id)) orelse return null;
        const index = existing orelse (rt.shared.shapes.at(next_shape).fieldCount() - 1);
        const fields = obj.ptr().fieldsBase();
        if (index >= fields.len) return null;
        if (@cmpxchgStrong(Value, &fields[index], Value.qundef, id_val, .acq_rel, .acquire)) |winner| return winner;
        rt.heap.publishRef(obj.ptr().fieldsOwner(), &fields[index], id_val);

        var next = word;
        next.id = next_shape;
        next.has_object_id = true;
        obj.ptr().setShape(next);
        return id_val;
    }

    pub fn objObjectId(rt: *Runtime, recv: Value) Error!Value {
        if (!recv.isHeapObject()) {
            const raw: i64 = @bitCast(recv.raw());
            return bignum.RBignum.fromI128(rt, raw);
        }

        switch (recv.header().bits.layout) {
            .bignum => return installId(rt, recv, struct {
                fn slot(v: Value) *Value {
                    return &v.cast(RBignum).object_id;
                }
            }.slot),
            .float => return installId(rt, recv, struct {
                fn slot(v: Value) *Value {
                    return &v.cast(RFloat).object_id;
                }
            }.slot),
            .symbol => return installId(rt, recv, struct {
                fn slot(v: Value) *Value {
                    return &v.cast(RSymbol).object_id;
                }
            }.slot),
            .class, .module, .iclass => return installId(rt, recv, struct {
                fn slot(v: Value) *Value {
                    return &v.cast(RClass).object_id;
                }
            }.slot),
            .ractor => return installId(rt, recv, struct {
                fn slot(v: Value) *Value {
                    return &v.cast(RRactor).object_id;
                }
            }.slot),
            .port => return installId(rt, recv, struct {
                fn slot(v: Value) *Value {
                    return &v.cast(RPort).object_id;
                }
            }.slot),
            else => {},
        }

        if (recv.header().shape().has_object_id) {
            if (recv.header().shape().complex) return recv.header().complexGet(.object_id).?;
            const shape_id = recv.header().shape().id;
            const idx = rt.shared.shapes.indexOf(shape_id, .object_id) orelse {
                @panic("object has has_object_id flag but no .object_id in shape tree");
            };
            return recv.header().fieldsBase()[idx];
        }

        if (recv.isFrozen()) if (try installFrozenId(rt, recv)) |id| return id;

        const scope = rt.newScope();
        defer scope.release();
        const obj = scope.hold(ObjectHeader, recv);

        try obj.ptr().prepareFields(rt);

        const id_val = scope.holdRef(try nextObjectId(rt));

        const cur = obj.ptr().shape();
        const existing = if (cur.complex) null else rt.shared.shapes.indexOf(cur.id, .object_id);
        const next_shape = if (existing != null)
            cur.id
        else
            (if (cur.complex) null else try rt.shared.shapes.transition(rt.mem, cur.id, .object_id)) orelse {
                if (!cur.complex) try obj.ptr().goComplex(rt);
                try obj.ptr().complexSet(rt, .object_id, id_val.get());
                var word = obj.ptr().shape();
                word.has_object_id = true;
                obj.ptr().setShape(word);
                return id_val.get();
            };
        const index = existing orelse (rt.shared.shapes.at(next_shape).fieldCount() - 1);

        // `freeze` reserved this slot.
        std.debug.assert(!obj.ptr().shape().frozen or index < obj.ptr().fieldsBase().len);
        try ensureFields(rt, obj, index);
        rt.heap.writeRef(obj.ptr().fieldsOwner(), &obj.ptr().fieldsBase()[index], id_val.get());

        var word = obj.ptr().shape();
        word.id = next_shape;
        word.has_object_id = true;
        obj.ptr().setShape(word);

        return id_val.get();
    }

    pub fn objFrozenP(_: *Runtime, recv: Value) Error!Value {
        return if (recv.isFrozen()) Value.qtrue else Value.qfalse;
    }

    fn objFreeze(rt: *Runtime, recv: Value) Error!Value {
        if ((recv.isClass() or recv.isModule()) and !recv.isFrozen()) try rt.checkClassOwner(recv);
        const scope = rt.newScope();
        defer scope.release();
        const obj = scope.holdRef(recv);
        try freeze(rt, obj.get());
        return obj.get();
    }

    /// `respond_to?(name)` and `Primitive.rb_respond_to(obj, name)`.
    pub fn objRespondTo(rt: *Runtime, recv: Value, name: Value) Error!Value {
        if (name.trySymbolId()) |id| {
            return Value.fromBool(try respondToCheckedId(rt, recv, id, false));
        }
        return respondToChecked(rt, recv, name, false);
    }

    /// `Primitive.rb_check_respond_to(obj, name)`: the check an implicit conversion
    /// makes. Private methods count, and an overridden `respond_to?` is asked with
    /// `include_all` too when it takes a second argument.
    pub fn builtinCheckRespondTo(rt: *Runtime, recv: Value, name: Value) Error!Value {
        return Value.fromBool(try checkRespondTo(rt, recv, name));
    }

    pub fn checkRespondTo(rt: *Runtime, recv: Value, name: Value) Error!bool {
        if (name.trySymbolId()) |id| {
            return respondToCheckedId(rt, recv, id, true);
        }
        return (try respondToChecked(rt, recv, name, true)).isTruthy();
    }

    /// `Primitive.rb_check_funcall(obj, name, fallback)`: call a 0-arg conversion
    /// method (including private ones) if `obj` responds to it, otherwise return
    /// `fallback`.
    pub fn builtinCheckFuncall(rt: *Runtime, recv: Value, name: Value, fallback: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const obj = scope.holdRef(recv);
        const nm = scope.holdRef(name);
        const fb = scope.holdRef(fallback);

        var respond_overridden = false;
        const id_rt = try rt.intern("respond_to?");
        if (rt.findMethod(obj.get(), id_rt)) |mv| {
            const m = mv.cast(RMethod);
            if (!(m.builtin and m.owner == rt.mKernel)) {
                const ar = m.def.cast(RMethodDef).arity();
                const two = ar.has_rest or ar.required + ar.optional + ar.post >= 2;
                const res = if (two)
                    try rt.dispatch(id_rt, obj.get(), &.{ nm.get(), Value.qtrue })
                else
                    try rt.dispatch(id_rt, obj.get(), &.{nm.get()});
                if (!res.isTruthy()) return fb.get();
                respond_overridden = true;
            }
        }

        const id = try rt.nameArgToId(nm.get());
        if (rt.findMethodWithCref(obj.get(), id, rt.currentCref())) |found| {
            var zsuper_visi: ?RMethod.Visibility = null;
            if (rt.resolveZSuperVisi(rt.classOf(obj.get()), found, &zsuper_visi)) |resolved| {
                return rt.dispatchEntryWithBlock(resolved, id, obj.get(), &.{}, Value.qnil);
            }
        }

        var rtm_overridden = false;
        const id_rtm = try rt.intern("respond_to_missing?");
        if (rt.findMethod(obj.get(), id_rtm)) |mv| {
            const m = mv.cast(RMethod);
            if (!(m.builtin and m.owner == rt.mKernel)) {
                const res = try rt.dispatch(id_rtm, obj.get(), &.{ rt.id2sym(id), Value.qtrue });
                if (!res.isTruthy()) return fb.get();
                rtm_overridden = true;
            }
        }

        const mm = rt.findMethod(obj.get(), .method_missing) orelse return fb.get();
        const m = mm.cast(RMethod);
        if (m.builtin and m.owner == rt.cBasicObject) return fb.get();

        const saved_err = scope.holdRef(rt.ec().errinfo);
        const mm_held = scope.holdRef(mm);
        return rt.dispatchEntryWithBlock(mm_held.get(), .method_missing, obj.get(), &.{rt.id2sym(id)}, Value.qnil) catch |err| {
            if (err == error.RubyException and !respond_overridden and !rtm_overridden and rt.isKindOf(rt.ec().errinfo, rt.eNoMethodError)) {
                rt.ec().errinfo = saved_err.get();
                return fb.get();
            }
            return err;
        };
    }

    pub fn respondToCheckedId(rt: *Runtime, recv: Value, id: SymbolId, include_all: bool) Error!bool {
        if (rt.findMethod(recv, .@"respond_to?")) |mv| {
            const m = mv.cast(RMethod);
            if (m.iseq != Value.absent or m.owner != rt.mKernel) {
                const ar = m.def.cast(RMethodDef).arity();
                const two = include_all and (ar.has_rest or ar.required + ar.optional + ar.post >= 2);
                const res = if (two)
                    try rt.dispatchEntry(mv, .@"respond_to?", recv, &.{ rt.id2sym(id), Value.qtrue })
                else
                    try rt.dispatchEntry(mv, .@"respond_to?", recv, &.{rt.id2sym(id)});
                return res.isTruthy();
            }
        }
        return respondToId(rt, recv, id, include_all);
    }

    fn respondToChecked(rt: *Runtime, recv: Value, name: Value, include_all: bool) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const obj = scope.holdRef(recv);
        const nm = scope.holdRef(name);
        if (rt.findMethod(obj.get(), .@"respond_to?")) |mv| {
            const m = mv.cast(RMethod);
            if (m.iseq != Value.absent or m.owner != rt.mKernel) {
                const ar = m.def.cast(RMethodDef).arity();
                const two = include_all and (ar.has_rest or ar.required + ar.optional + ar.post >= 2);
                const res = if (two)
                    try rt.dispatchEntry(mv, .@"respond_to?", obj.get(), &.{ nm.get(), Value.qtrue })
                else
                    try rt.dispatchEntry(mv, .@"respond_to?", obj.get(), &.{nm.get()});
                return Value.fromBool(res.isTruthy());
            }
        }
        return Value.fromBool(try respondTo(rt, obj.get(), nm.get(), include_all));
    }

    /// `Kernel#respond_to?(name, include_all = false)`.
    fn objRespondToRuby(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        if (args.len < 1 or args.len > 2) return rt.raiseArityRange(args.len, 1, 2);
        const include_all = args.len == 2 and args[1].isTruthy();
        if (args[0].trySymbolId()) |id| {
            return Value.fromBool(try respondToId(rt, recv, id, include_all));
        }
        return Value.fromBool(try respondTo(rt, recv, args[0], include_all));
    }

    pub fn respondToId(rt: *Runtime, recv: Value, id: SymbolId, include_all: bool) Error!bool {
        if (rt.findMethodWithCref(recv, id, rt.currentCref())) |found| {
            var zsuper_visi: ?RMethod.Visibility = null;
            if (rt.resolveZSuperVisi(rt.classOf(recv), found, &zsuper_visi)) |resolved| {
                if (include_all) return true;
                const visi = zsuper_visi orelse resolved.cast(RMethod).visibility;
                if (visi == .public) return true;
            }
        }
        if (rt.findMethod(recv, .@"respond_to_missing?")) |rtm| {
            if (rtm.cast(RMethod).builtin and rtm.cast(RMethod).owner == rt.mKernel) return false;
            const res = try rt.dispatchEntry(rtm, .@"respond_to_missing?", recv, &.{ rt.id2sym(id), Value.fromBool(include_all) });
            return res.isTruthy();
        }
        return false;
    }

    pub fn respondTo(rt: *Runtime, recv: Value, name: Value, include_all: bool) Error!bool {
        const scope = rt.newScope();
        defer scope.release();
        const obj = scope.holdRef(recv);
        const sym = scope.holdRef(try rt.nameArgToSym(name));
        if (sym.get().trySymbolId()) |id| {
            if (rt.findMethodWithCref(obj.get(), id, rt.currentCref())) |found| {
                var zsuper_visi: ?RMethod.Visibility = null;
                if (rt.resolveZSuperVisi(rt.classOf(obj.get()), found, &zsuper_visi)) |resolved| {
                    if (include_all) return true;
                    const visi = zsuper_visi orelse resolved.cast(RMethod).visibility;
                    if (visi == .public) return true;
                }
            }
        }
        if (rt.findMethod(obj.get(), .@"respond_to_missing?")) |rtm| {
            if (rtm.cast(RMethod).builtin and rtm.cast(RMethod).owner == rt.mKernel) return false;
            const res = try rt.dispatchEntry(rtm, .@"respond_to_missing?", obj.get(), &.{ sym.get(), Value.fromBool(include_all) });
            return res.isTruthy();
        }
        return false;
    }

    /// `instance_variable_set(name, value)`, and `Primitive.rb_setiv(obj, name, value)`.
    pub fn objInstanceVariableSet(rt: *Runtime, recv: Value, name: Value, value: Value) Error!Value {
        // Held across the intern and `writeIvar`, which both can allocate.
        const scope = rt.newScope();
        defer scope.release();
        const obj = scope.holdRef(recv);
        const val = scope.holdRef(value);
        const id = (try ivarNameArg(rt, name, true)).?;

        try obj.get().writeIvar(rt, id, val.get());
        return val.get();
    }

    /// `instance_variable_get(name)`, and `Primitive.rb_getiv(obj, name)`.
    pub fn objInstanceVariableGet(rt: *Runtime, recv: Value, name: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const obj = scope.holdRef(recv);
        const id = try ivarNameArg(rt, name, false) orelse return Value.qnil;

        return obj.get().readIvar(rt, id);
    }

    /// `instance_variable_defined?(name)`, and `Primitive.rb_ivar_defined_p(obj, name)`
    pub fn objInstanceVariableDefinedP(rt: *Runtime, recv: Value, name: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const obj = scope.holdRef(recv);
        const id = try ivarNameArg(rt, name, false) orelse return Value.qfalse;
        return Value.fromBool(obj.get().ivarDefined(rt, id));
    }

    /// `remove_instance_variable(name)`, and `Primitive.rb_remove_ivar(obj, name)`.
    /// The object goes complex rather than leaving its shape, so no shape ever loses
    /// an ivar. Declared ivar types promise the ivar stays, so removing one is fatal.
    pub fn objRemoveInstanceVariable(rt: *Runtime, recv: Value, name: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const obj = scope.holdRef(recv);
        const id = (try ivarNameArg(rt, name, true)).?;

        if (obj.get().isHeapObject() and rt.shared.shapes.at(obj.get().header().shape().id).hasDecls()) {
            const err = rt.raisef(rt.eTypeError, "can't remove {s} from an instance of {s}, which declares instance variable types", .{ rt.shared.symbols.nameOf(id), rt.nameOfClassOf(obj.get()) });
            return if (err == error.RubyException) rt.raiseFatal() else err;
        }
        if (obj.get().isFrozen()) return rt.raiseFrozen(obj.get());
        if (obj.get().isClass() or obj.get().isModule()) try rt.checkIvarOwner(obj.get(), id);
        if (!obj.get().ivarDefined(rt, id)) {
            return rt.raisef(rt.eNameError, "instance variable {s} not defined", .{rt.shared.symbols.nameOf(id)});
        }
        const val = scope.holdRef(obj.get().readIvarInternal(rt, id));
        if (!obj.get().header().shape().complex) try obj.get().header().goComplex(rt);
        _ = obj.get().header().complexTable().remove(rt.heap, id);
        return val.get();
    }

    fn isValidIvarName(slice: []const u8) bool {
        if (slice.len < 2 or slice[0] != '@') return false;
        const first = slice[1];
        if (!(std.ascii.isAlphabetic(first) or first == '_' or first >= 0x80)) return false;
        for (slice[2..]) |ch| {
            if (!(std.ascii.isAlphanumeric(ch) or ch == '_' or ch >= 0x80)) return false;
        }
        return true;
    }

    /// An ivar name: a Symbol, or a String (or something with `to_str`) spelled `@x`.
    /// Null when `intern` is off and nothing has interned the name yet.
    fn ivarNameArg(rt: *Runtime, name: Value, comptime intern: bool) Error!?SymbolId {
        const scope = rt.newScope();
        defer scope.release();
        var str_val = scope.holdRef(name);

        if (!str_val.get().isSymbol() and !str_val.get().isString()) {
            const id_to_str = try rt.intern("to_str");
            if (rt.findMethod(str_val.get(), id_to_str) != null) {
                const converted = try rt.dispatch(id_to_str, str_val.get(), &.{});
                if (!converted.isString()) {
                    return rt.raisef(rt.eTypeError, "can't convert {s} into String ({s}#to_str gives {s})", .{
                        rt.nameOfClassOf(str_val.get()),
                        rt.nameOfClassOf(str_val.get()),
                        rt.nameOfClassOf(converted),
                    });
                }
                str_val = scope.holdRef(converted);
            } else {
                return rt.raisef(rt.eTypeError, "{s} is not a symbol nor a string", .{rt.nameOfClassOf(str_val.get())});
            }
        }

        const slice = if (str_val.get().isSymbol())
            rt.symName(str_val.get())
        else
            str_val.get().cast(RString).slice();

        if (!isValidIvarName(slice)) {
            return rt.raisef(rt.eNameError, "'{s}' is not allowed as an instance variable name", .{slice});
        }

        if (str_val.get().isSymbol()) {
            return if (intern) try rt.symToId(str_val.get()) else str_val.get().trySymbolId();
        }
        return if (intern) try rt.intern(slice) else rt.shared.symbols.lookup(slice);
    }

    pub fn objInstanceVariables(rt: *Runtime, recv: Value) Error!Value {
        return varNames(rt, recv, .instance);
    }

    /// `Primitive.rb_mod_cvars(mod)`: the class variables `mod` itself holds.
    pub fn modClassVariablesAt(rt: *Runtime, recv: Value) Error!Value {
        return varNames(rt, recv, .class);
    }

    fn varNames(rt: *Runtime, recv: Value, comptime kind: SymbolKind) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const obj = scope.holdRef(recv);
        const out = scope.hold(RArray, try RArray.init(rt, 0, rt.cArray));
        if (!obj.get().isHeapObject()) return out.get();

        const word = obj.get().header().shape();
        if (word.complex) {
            var names: std.ArrayList(SymbolId) = .empty;
            defer names.deinit(rt.mem);
            var entries = obj.get().header().complexTable().iterator();
            while (entries.next()) |e| {
                if (e.key.kind() == kind and e.value.* != Value.qundef) try names.append(rt.mem, e.key);
            }
            for (names.items) |n| try out.ptr().push(rt, rt.id2sym(n));
            return out.get();
        }
        if (word.layout == .none or word.id == .root) return out.get();

        const count = rt.shared.shapes.at(word.id).fieldCount();
        var names: [256]SymbolId = undefined;
        var it = rt.shared.shapes.fields(word.id);
        while (it.next()) |f| names[f.slot] = f.name;

        // Read every slot before `push` allocates: parked there, this could see
        // another Ractor's class switch to a table.
        var live: [256]SymbolId = undefined;
        var n: usize = 0;
        const fields = obj.get().header().fieldsBase();
        for (0..count) |i| {
            if (names[i].kind() != kind or fields[i] == Value.qundef) continue;
            live[n] = names[i];
            n += 1;
        }
        for (live[0..n]) |name| try out.ptr().push(rt, rt.id2sym(name));
        return out.get();
    }

    fn objMethods(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        if (args.len > 1) return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 0..1)", .{args.len});
        if (args.len > 0 and !args[0].isTruthy()) {
            return RClass.objSingletonMethods(rt, recv, args);
        }
        return RClass.collectInstanceMethods(rt, rt.classOf(recv), args, .instance, true);
    }

    fn objSingletonMethods(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return RClass.objSingletonMethods(rt, recv, args);
    }

    fn objPublicMethods(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return RClass.collectInstanceMethods(rt, rt.classOf(recv), args, .public, true);
    }

    fn objProtectedMethods(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return RClass.collectInstanceMethods(rt, rt.classOf(recv), args, .protected, true);
    }

    fn objPrivateMethods(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return RClass.collectInstanceMethods(rt, rt.classOf(recv), args, .private, true);
    }

    pub fn initialize(rt: *Runtime) !void {
        try rt.defineFrozenMethod(rt.mKernel, "class", objClass);
        try rt.defineFrozenMethod(rt.mKernel, "singleton_class", objSingletonClass);
        try rt.defineFrozenMethod(rt.mKernel, "methods", objMethods);
        try rt.defineFrozenMethod(rt.mKernel, "singleton_methods", objSingletonMethods);
        try rt.defineFrozenMethod(rt.mKernel, "public_methods", objPublicMethods);
        try rt.defineFrozenMethod(rt.mKernel, "protected_methods", objProtectedMethods);
        try rt.defineFrozenMethod(rt.mKernel, "private_methods", objPrivateMethods);
        try rt.defineFrozenMethod(rt.mKernel, "hash", objHash);
        try rt.defineFrozenMethod(rt.mKernel, "object_id", objObjectId);
        try rt.defineFrozenMethod(rt.mKernel, "eql?", objEqual);
        try rt.defineFrozenMethod(rt.mKernel, "is_a?", objIsA);
        // Defined again rather than aliased, so `Method#inspect` doesn't show it as an alias.
        try rt.defineFrozenMethod(rt.mKernel, "kind_of?", objIsA);
        try rt.defineFrozenMethod(rt.mKernel, "frozen?", objFrozenP);
        try rt.defineFrozenMethod(rt.mKernel, "freeze", objFreeze);
        try rt.defineFrozenMethod(rt.mKernel, "respond_to?", objRespondToRuby);
        try rt.defineFrozenMethod(rt.mKernel, "instance_variable_set", objInstanceVariableSet);
        try rt.defineFrozenMethod(rt.mKernel, "instance_variable_get", objInstanceVariableGet);
        try rt.defineFrozenMethod(rt.mKernel, "instance_variable_defined?", objInstanceVariableDefinedP);
        try rt.defineFrozenMethod(rt.mKernel, "instance_variables", objInstanceVariables);
        try rt.defineEntry(rt.mKernel, try rt.intern("send"), .{ .frame_special = .{ .kind = .send, .arity = -1, .lock = .frozen } }, .public);
        try rt.defineEntry(rt.mKernel, try rt.intern("public_send"), .{ .frame_special = .{ .kind = .public_send, .arity = -1, .lock = .frozen } }, .public);
        try rt.defineFrameSpecialFrozenMethod(rt.mKernel, "block_given?", .block_given, 0);
        try rt.defineFrameSpecialFrozenMethod(rt.mKernel, "binding", .binding, 0);
        {
            const scope = rt.newScope();
            defer scope.release();
            const sclass = scope.holdRef(try rt.singletonClassOf(rt.mKernel));
            inline for (.{ "block_given?", "binding" }) |name| {
                const id = try rt.intern(name);
                const entry = rt.findInstanceMethod(rt.mKernel, id).?;
                try rt.defineEntry(sclass.get(), id, .{ .existing = .{ .def = entry.cast(RMethod).def, .lock = .frozen } }, .public);
            }
        }
        try rt.defineFrozenMethod(rt.cBasicObject, "==", objEqual);
        try rt.defineFrozenMethod(rt.cBasicObject, "equal?", objEqual);
        try rt.defineFrozenMethod(rt.cBasicObject, "__id__", objObjectId);
        try rt.defineEntry(rt.cBasicObject, try rt.intern("__send__"), .{ .frame_special = .{ .kind = .send, .arity = -1, .lock = .frozen } }, .public);
        try rt.defineFrozenMethod(rt.cBasicObject, "method_missing", runtime.methodMissingDefault);
        try rt.exportMethod(rt.cBasicObject, .method_missing, .private);
        try rt.defineAllocFunc(rt.cBasicObject, objectAlloc);
    }
};

pub fn builtinIsHeapObject(_: *Runtime, v: Value) Error!Value {
    return Value.fromBool(v.isHeapObject());
}

fn copyObjectFields(rt: *Runtime, dest_val: Value, orig_val: Value) Error!Value {
    // An exception's message and backtrace live beside its ivars.
    if (orig_val.header().bits.layout == .exception and dest_val.header().bits.layout == .exception) {
        const o = orig_val.cast(RException);
        rt.heap.writeRef(dest_val, &dest_val.cast(RException).message, o.message);
        rt.heap.writeRef(dest_val, &dest_val.cast(RException).path, o.path);
        rt.heap.writeRef(dest_val, &dest_val.cast(RException).backtrace, o.backtrace);
        rt.heap.writeRef(dest_val, &dest_val.cast(RException).backtrace_locations, o.backtrace_locations);
        rt.heap.writeRef(dest_val, &dest_val.cast(RException).cause, o.cause);
    }
    const orig_shape = orig_val.header().shape();
    if (orig_shape.complex) {
        const scope = rt.newScope();
        defer scope.release();
        const dest = scope.hold(ObjectHeader, dest_val);
        const orig = scope.hold(ObjectHeader, orig_val);

        try dest.ptr().prepareFields(rt);
        const table = try orig.ptr().complexTable().clone(rt);
        _ = table.cast(IdTable).remove(rt.heap, .object_id);

        const h = dest.ptr();
        @memset(h.fieldSlots(), Value.qundef);
        rt.heap.writeRef(dest.get(), &h.fieldSlots()[0], table);
        var word = h.shape();
        word.id = orig.ptr().shape().id;
        word.complex = true;
        word.layout = .side_table;
        h.setShape(word);
        return dest.get();
    }
    const count = rt.shared.shapes.at(orig_shape.id).fieldCount();
    if (count == 0) {
        // Bound types and declarations are on the shape too.
        const h = dest_val.header();
        h.setShape(h.shape().withId(orig_shape.id));
        return dest_val;
    }
    const scope = rt.newScope();
    defer scope.release();
    const dest = scope.hold(ObjectHeader, dest_val);
    const orig = scope.hold(ObjectHeader, orig_val);

    try dest.ptr().prepareFields(rt);
    try ensureFields(rt, dest, count - 1);

    const id_slot: ?u8 = if (orig_shape.has_object_id) rt.shared.shapes.indexOf(orig_shape.id, .object_id).? else null;
    for (0..count) |i| {
        if (id_slot != null and i == id_slot.?) {
            dest.ptr().fieldsBase()[i] = Value.qundef;
        } else {
            const v = orig.ptr().fieldsBase()[i];
            rt.heap.writeRef(dest.ptr().fieldsOwner(), &dest.ptr().fieldsBase()[i], v);
        }
    }

    var word = dest.ptr().shape();
    word.id = orig_shape.id;
    dest.ptr().setShape(word);
    return dest.get();
}

pub fn objInitCopy(rt: *Runtime, dest_val: Value, orig_val: Value) Error!Value {
    if (!orig_val.isHeapObject() or !dest_val.isHeapObject()) return dest_val;
    const scope = rt.newScope();
    defer scope.release();
    const orig = scope.holdRef(orig_val);
    const dest = scope.holdRef(try copyObjectFields(rt, dest_val, orig_val));
    if (hasFinalizer(orig.get())) {
        try rt.copyFinalizer(dest.get(), orig.get());
    }
    return dest.get();
}

/// Direct C-level clone (equivalent to CRuby's `rb_obj_clone`), bypassing any
/// Ruby-level `#clone` override on `orig_val`.
pub fn objClone(rt: *Runtime, orig_val: Value) Error!Value {
    if (!orig_val.isHeapObject() or orig_val.isBignum() or orig_val.isFloat() or orig_val.isDynamicSymbol()) return orig_val;
    const scope = rt.newScope();
    defer scope.release();
    const orig = scope.holdRef(orig_val);
    const klass = rt.realClassOf(orig.get());
    const dest = scope.holdRef(try class.RClass.classAllocate(rt, klass));
    _ = try objInitCopy(rt, dest.get(), orig.get());
    _ = try objCloneSingletonClass(rt, dest.get(), orig.get());
    _ = try rt.funcall(dest.get(), .initialize_clone, &.{orig.get()});
    if (orig.get().isFrozen()) _ = try rt.funcall(dest.get(), .freeze, &.{});
    return dest.get();
}

pub fn objCloneSingletonClass(rt: *Runtime, dest_val: Value, orig_val: Value) Error!Value {
    if (!orig_val.isHeapObject() or !dest_val.isHeapObject()) return dest_val;
    const orig_meta = rt.classOf(orig_val);
    if (!orig_meta.isHeapObject()) return dest_val;
    const om_ptr = orig_meta.cast(class.RClass);
    if (om_ptr.attached != orig_val) return dest_val;

    const scope = rt.newScope();
    defer scope.release();
    const dest = scope.holdRef(dest_val);
    const om = scope.hold(class.RClass, orig_meta);
    const dest_meta = scope.hold(class.RClass, try rt.singletonClassOf(dest.get()));
    _ = try copyObjectFields(rt, dest_meta.get(), om.get());

    if (om.ptr().methodTable().isHeapObject()) {
        const mt = try om.ptr().methodTable().cast(IdTable).copyTo(rt, dest_meta.get());
        rt.heap.publishRef(dest_meta.get(), &dest_meta.ptr().method_table, mt);
    }
    try class.RClass.copyConstants(rt, dest_meta, om);

    // Modules mixed into the singleton class, nearest first; prepends sit above its
    // origin iclass.
    const prepends = scope.holdRef(try rt.newArray(0));
    const includes = scope.holdRef(try rt.newArray(0));
    const node = scope.holdRef(Value.qnil);
    var past_origin = !om.ptr().getOrigin().isHeapObject();
    var p = om.ptr().getSuper();
    while (p.isIClass()) : (p = p.cast(class.RClass).getSuper()) {
        const mod = p.resolveIClass();
        if (mod == om.get()) {
            past_origin = true;
            continue;
        }
        const list = if (past_origin) includes else prepends;
        // Holds `p` across the push, which can move it.
        node.set(p);
        try list.get().cast(RArray).push(rt, mod);
        p = node.get();
    }
    var i = includes.get().cast(RArray).len();
    while (i > 0) : (i -= 1) try rt.includeModule(dest_meta.get(), includes.get().cast(RArray).slice()[i - 1]);
    i = prepends.get().cast(RArray).len();
    while (i > 0) : (i -= 1) try rt.prependModule(dest_meta.get(), prepends.get().cast(RArray).slice()[i - 1]);
    return dest.get();
}

/// CRuby's `rb_obj_is_kind_of`: the shared body of `Object#is_a?` and
/// `Module#===`, argument check included, so the two cannot drift apart.
pub fn kindOf(rt: *Runtime, obj: Value, mod: Value) Error!Value {
    if (!mod.isClass() and !mod.isModule()) {
        return rt.raiseWith(rt.eTypeError, "class or module required");
    }
    return if (rt.isKindOf(obj, mod)) Value.qtrue else Value.qfalse;
}

/// Hash observed, but still recomputed from the address on every read.
const hash_from_address: u8 = 1 << 0;
/// Materialized into the trailing word.
const has_hash_field: u8 = 1 << 1;
/// Set once a Ractor finds the object deep-frozen, and never cleared.
const shareable_flag: u8 = 1 << 2;
/// Set on strings in the fstring table; cannot have a singleton class.
const fstring_flag: u8 = 1 << 3;
/// Set while the object has at least one finalizer registered (CRuby's `FL_FINALIZE`).
const has_finalizer_flag: u8 = 1 << 4;
/// Set on direct builtin instances (e.g. `Array`) when `!rt.relaxed`, cleared by `setClass`.
pub const exact_builtin_flag: u8 = 1 << 5;
/// Set on an Array whose buffer another Array may be using too, so it can't write to it.
const shared_buffer_flag: u8 = 1 << 6;

pub inline fn hasSharedBuffer(header: *const ObjectHeader) bool {
    return header.bits.flags & shared_buffer_flag != 0;
}

pub fn setSharedBuffer(v: Value, shared: bool) void {
    if (shared) {
        _ = @atomicRmw(u8, flagsByte(v), .Or, shared_buffer_flag, .monotonic);
    } else {
        _ = @atomicRmw(u8, flagsByte(v), .And, ~shared_buffer_flag, .monotonic);
    }
}

/// A String that nothing may modify for now. See `RString.lock`.
const locked_flag: u8 = 1 << 7;

pub fn isLocked(v: Value) bool {
    return @atomicLoad(u8, flagsByte(v), .monotonic) & locked_flag != 0;
}

/// Returns whether it was locked before.
pub fn setLocked(v: Value, locked: bool) bool {
    const old = if (locked)
        @atomicRmw(u8, flagsByte(v), .Or, locked_flag, .acquire)
    else
        @atomicRmw(u8, flagsByte(v), .And, ~locked_flag, .release);
    return old & locked_flag != 0;
}

/// Its own byte, so setting a flag can't clobber a shape another Ractor is storing.
fn flagsByte(v: Value) *u8 {
    return @ptrCast(@as([*]u8, @ptrCast(&v.header().bits)) + @bitOffsetOf(ObjectHeader.Bits, "flags") / 8);
}

/// Its own byte for the same reason as `flagsByte`.
pub inline fn elementKindByte(header: *ObjectHeader) *ElementKind {
    return @ptrCast(@as([*]u8, @ptrCast(&header.bits)) + @bitOffsetOf(ObjectHeader.Bits, "payload") / 8);
}

pub fn hasFinalizer(v: Value) bool {
    return @atomicLoad(u8, flagsByte(v), .acquire) & has_finalizer_flag != 0;
}

pub fn setHasFinalizer(v: Value) void {
    _ = @atomicRmw(u8, flagsByte(v), .Or, has_finalizer_flag, .release);
}

pub fn clearHasFinalizer(v: Value) void {
    _ = @atomicRmw(u8, flagsByte(v), .And, ~has_finalizer_flag, .release);
}

pub fn isMarkedShareable(v: Value) bool {
    return @atomicLoad(u8, flagsByte(v), .acquire) & shareable_flag != 0;
}

pub fn markShareable(v: Value) void {
    _ = @atomicRmw(u8, flagsByte(v), .Or, shareable_flag, .release);
}

pub fn isFstring(v: Value) bool {
    return @atomicLoad(u8, flagsByte(v), .acquire) & fstring_flag != 0;
}

pub fn markFstring(v: Value) void {
    _ = @atomicRmw(u8, flagsByte(v), .Or, fstring_flag, .release);
}

pub fn mix64(word: u64) u64 {
    var h = word;
    h ^= h >> 33;
    h *%= 0xff51afd7ed558ccd;
    h ^= h >> 33;
    h *%= 0xc4ceb9fe1a85ec53;
    h ^= h >> 33;
    return h;
}

/// The identity hash of a heap object, fixed for its lifetime and assigned here on
/// first call. Allocates nothing and needs no write barrier — a flag bit is not a
/// reference — so this is callable anywhere a `Value` is, `KeyOps.hash` included.
pub fn identityHash(v: Value) u64 {
    const bits = &v.header().bits;
    if (bits.flags & has_hash_field != 0) return hashFieldPtr(v).*;
    _ = @atomicRmw(u8, flagsByte(v), .Or, hash_from_address, .monotonic);
    return mix64(v.raw());
}

const SipHash13 = std.crypto.auth.siphash.SipHash64(1, 3);

var hash_salt: [SipHash13.key_length]u8 = @splat(0);
var salt_seeded = false;

/// `Init_RandomSeedCore`'s job. Idempotent, so several `Runtime`s in one process share
/// the first one's salt.
pub fn seedHashSalt() void {
    if (salt_seeded) return;
    salt_seeded = true;
    if (@TypeOf(std.c.arc4random_buf) != void) {
        std.c.arc4random_buf(&hash_salt, hash_salt.len);
    } else if (@TypeOf(std.c.getrandom) != void) {
        var filled: usize = 0;
        while (filled < hash_salt.len) {
            const n = std.c.getrandom(hash_salt[filled..].ptr, hash_salt.len - filled, 0);
            // Only EINTR is worth retrying; anything else means no entropy at all,
            // and a predictable salt is not something to continue quietly with.
            if (n < 0) {
                if (std.posix.errno(n) == .INTR) continue;
                @panic("getrandom failed seeding the hash salt");
            }
            filled += @intCast(n);
        }
    } else {
        @compileError("no OS entropy source for this target");
    }
}

/// The `hash` of an immediate or Float word, keyed per process like `memHash`.
/// A salted `mix64` would not do: it inverts, so one known `hash` gives the salt away.
pub fn immediateHash(word: u64) u64 {
    return memHash(std.mem.asBytes(&word));
}

pub fn memHash(bytes: []const u8) u64 {
    return SipHash13.toInt(bytes, &hash_salt);
}

/// Narrow a 64-bit hash to something `Value.fromInt` accepts, preserving sign —
/// CRuby's `any_hash` (hash.c). Ruby's `hash` has to answer with an Integer, and a
/// Fixnum is two bits short of a `u64`. Shared with the eventual `any_hash` port.
pub fn hashToFixnum(h: u64) Value {
    const signed: i64 = @bitCast(h);
    return Value.fromInt(if (signed > 0) signed & Value.FIXNUM_MAX else signed | Value.FIXNUM_MIN);
}

/// Seed a combined hash from `word` (Array#hash, Struct#hash, ...), and the C API's
/// `rb_hash_start`.
pub fn hashStart(word: u64) u64 {
    return memHash(std.mem.asBytes(&word));
}

/// Fold `word` into the combined hash `h`, and the C API's `rb_hash_uint`.
pub fn hashUint(h: u64, word: u64) u64 {
    return mix64(h ^ mix64(word));
}

pub fn builtinHashStart(rt: *Runtime, n: Value) Error!Value {
    return hashToFixnum(hashStart(try hashWord(rt, n)));
}

pub fn builtinHashUint(rt: *Runtime, h: Value, n: Value) Error!Value {
    return hashToFixnum(hashUint(try hashWord(rt, h), try hashWord(rt, n)));
}

fn hashWord(rt: *Runtime, n: Value) Error!u64 {
    if (n.isFixnum()) return @bitCast(n.toInt());
    if (n.isBignum()) return @import("bignum.zig").hash(n);
    return rt.raisef(rt.eTypeError, "hash must return an Integer, got {s}", .{rt.nameOfClassOf(n)});
}

/// The trailing word. Sits at `baseSizeOf`, which does not depend on the flag, so
/// this is equally valid either side of `installIdentityHash`.
fn hashFieldPtr(v: Value) *u64 {
    return @ptrFromInt(v.raw() + baseSizeOf(v));
}

/// Whether relocating `v` has to grow it by a word.
pub fn needsHashField(v: Value) bool {
    return v.header().bits.flags & hash_from_address != 0;
}

pub fn installIdentityHash(dst: Value, from_addr: usize) void {
    hashFieldPtr(dst).* = mix64(from_addr);
    const bits = &dst.header().bits;
    bits.flags = (bits.flags & ~hash_from_address) | has_hash_field;
}

pub fn sizeWhenCopied(v: Value) usize {
    return sizeOf(v) + if (needsHashField(v)) @as(usize, @sizeOf(u64)) else 0;
}

/// Size in bytes of the heap cell `v` — the VM side of MMTk's
/// `ObjectModel::get_current_size`, used to sweep/copy. Only the cell counts;
/// the off-heap `bytes`/`items` buffers are separate allocations today.
pub fn sizeOf(v: Value) usize {
    const has_field = v.header().bits.flags & has_hash_field != 0;
    return baseSizeOf(v) + if (has_field) @as(usize, @sizeOf(u64)) else 0;
}

/// `sizeOf` without the optional identity-hash word, which is also the offset that
/// word sits at.
fn baseSizeOf(v: Value) usize {
    return switch (v.header().bits.layout) {
        // Variable-length: header + inline chars/slots. This is why
        // `get_current_size` exists — the size isn't a compile-time constant.
        .string => RString.cellSize(v.cast(RString).allocLen()),
        .array_buffer => ArrayBuffer.cellSize(v.cast(ArrayBuffer).cap),
        // The array handle is a fixed two-word cell; its elements live in the
        // separately-sized buffer above.
        .array => @sizeOf(RArray),
        .range => @sizeOf(RRange),
        // Note that this reads only `bits.layout`, never `class`: a classless cell
        // (mid-bootstrap, or an `ArrayBuffer`) sizes correctly, and no moving plan
        // can hand us a stale class here because we never look.
        .class, .module, .iclass => @sizeOf(RClass),
        .method => @sizeOf(RMethod),
        .method_def => @sizeOf(RMethodDef),
        .bound_method => @sizeOf(RMethodObj),
        .cref => @sizeOf(RCRef),
        .block => @sizeOf(RBlock),
        .object => RObject.cellSize(v.cast(RObject).capacity()),
        .fields => RFields.cellSize(v.cast(RFields).capacity()),
        .exception => @sizeOf(RException),
        .struct_ => RStruct.cellSize(v.cast(RStruct).len),
        .data => @sizeOf(RData),
        .io => @sizeOf(RIO),
        .thread => @sizeOf(RThread),
        .fiber => @sizeOf(RFiber),
        .regexp => @sizeOf(RRegexp),
        .match_data => RMatchData.cellSize(v.cast(RMatchData).num_regs),
        .bignum => RBignum.cellSize(v.cast(RBignum).capa),
        .float => @sizeOf(RFloat),
        // Variable-length like the buffers above: header + inline constant entries.
        // The type is private to `class.zig`, so the size comes from there.
        .id_table => IdTable.cellSize(v.cast(IdTable).mask + 1),
        .ivar_type => @sizeOf(class.RIvarType),
        .method_type => @sizeOf(RMethodType),
        .ractor => @sizeOf(RRactor),
        .port => @sizeOf(RPort),
        .weak_list => WeakList.cellSize(v.cast(WeakList).cap),
        .fstring_table => FstringTable.cellSize(v.cast(FstringTable).cap),
        .dynamic_symbol_table => DynamicSymbolTable.cellSize(v.cast(DynamicSymbolTable).cap),
        .symbol => @sizeOf(RSymbol),
        .weak_map_table => WeakMapTable.cellSize(v.cast(WeakMapTable).cap),
        .weak_map => @sizeOf(RWeakMap),
        .iseq => RISeq.cellSize(
            v.cast(RISeq).insn_len,
            v.cast(RISeq).catch_len,
            v.cast(RISeq).sym_len,
            v.cast(RISeq).namesLen(),
            v.cast(RISeq).origin_len,
            v.cast(RISeq).node_len,
        ),
        .call_info => RCallInfo.cellSize(v.cast(RCallInfo).kw_len),
        .ivar_cache_table => RIvarCacheTable.cellSize(v.cast(RIvarCacheTable).len),
        .method_cache_table => RMethodCacheTable.cellSize(v.cast(RMethodCacheTable).len),
        .method_cache_entry => @sizeOf(RMethodCacheEntry),
        .isa_cache_entry => @sizeOf(RIsACacheEntry),
        .const_cache_entry => @sizeOf(RConstCacheEntry),
        // The hash handle is fixed-size; its entries/bins live in the store below.
        .hash => comptime blk: {
            // Every table with this layout answers to the one size.
            std.debug.assert(@sizeOf(hash.IdentityHash) == @sizeOf(hash.RHash));
            std.debug.assert(@sizeOf(hash.SymbolIdHash) == @sizeOf(hash.RHash));
            break :blk @sizeOf(hash.RHash);
        },
        .set => @sizeOf(hash.RSet),
        // Variable-length: header + entries array + packed bins (see `hash.zig`).
        .st_hash => hash.stHashCellSize(v),
    };
}

/// Visit every heap-object reference held by `v` — the VM side of MMTk's
/// `Scanning::scan_object`. The collector traces whatever this reports, and
/// (for moving plans) may rewrite the slot, which is why we hand out `*Value`.
/// Strings hold no references; arrays report their live, non-immediate elements.
pub fn forEachReference(
    v: Value,
    ctx: anytype,
    comptime visit: fn (@TypeOf(ctx), *Value) void,
) void {
    forEachReferenceEx(v, ctx, visit, false);
}

/// Like `forEachReference`, but visits only write-barrier-verified edges
/// (skipping off-heap fiber stacks, suspended C-stack handles, and C-extension
/// `RData` `dmark` callbacks that trace into `HandlePool`, while still visiting
/// native Zig `RData` payload edges). Used by the barrier verifier
/// (`verifyEdges` / `reseedSanctioned`), which is read-only.
pub fn forEachBarrierReference(
    v: Value,
    ctx: anytype,
    comptime visit: fn (@TypeOf(ctx), *Value) void,
) void {
    forEachReferenceEx(v, ctx, visit, true);
}

fn forEachReferenceEx(
    v: Value,
    ctx: anytype,
    comptime visit: fn (@TypeOf(ctx), *Value) void,
    comptime barrier_only: bool,
) void {
    const header = v.header();
    if (header.class.isHeapObject()) visit(ctx, &header.class);

    switch (header.bits.layout) {
        .string => {
            const s = v.cast(RString);
            if (s.fields.isHeapObject()) visit(ctx, &s.fields);
            if (s.isEvacuated()) visit(ctx, @ptrCast(&s.len));
        },
        .io => {
            const f = v.cast(RIO);
            if (f.fields.isHeapObject()) visit(ctx, &f.fields);
            if (f.ecopts.isHeapObject()) visit(ctx, &f.ecopts);
            if (f.pushback.isHeapObject()) visit(ctx, &f.pushback);
        },
        .bignum => {
            const b = v.cast(RBignum);
            if (b.object_id.isHeapObject()) visit(ctx, &b.object_id);
        },
        .float => {
            const f = v.cast(RFloat);
            if (f.object_id.isHeapObject()) visit(ctx, &f.object_id);
        },
        .symbol => {
            const sym = v.cast(RSymbol);
            if (sym.str.isHeapObject()) visit(ctx, &sym.str);
            if (sym.object_id.isHeapObject()) visit(ctx, &sym.object_id);
        },
        // The pattern source; the compiled `regex_t` is malloc'd, not a cell.
        .regexp => {
            const re = v.cast(RRegexp);
            if (re.fields.isHeapObject()) visit(ctx, &re.fields);
            if (re.src.isHeapObject()) visit(ctx, &re.src);
        },
        // Both fields are cells; the group offsets are plain ints inline.
        .match_data => {
            const md = v.cast(RMatchData);
            if (md.fields.isHeapObject()) visit(ctx, &md.fields);
            if (md.str.isHeapObject()) visit(ctx, &md.str);
            if (md.regexp.isHeapObject()) visit(ctx, &md.regexp);
        },
        .data => RData.forEachReference(v, ctx, visit, barrier_only),
        // The first ivar or an `RFields`, then the member values.
        .struct_ => {
            const s = v.cast(RStruct);
            if (s.fields.isHeapObject()) visit(ctx, &s.fields);
            for (s.values()) |*slot| if (slot.isHeapObject()) visit(ctx, slot);
        },
        // Fields are an ivar or an `RFields`; message and path are `String` or nil;
        // the backtrace is an `ArrayBuffer`.
        .exception => {
            const exc = v.cast(RException);
            if (exc.fields.isHeapObject()) visit(ctx, &exc.fields);
            if (exc.message.isHeapObject()) visit(ctx, &exc.message);
            if (exc.path.isHeapObject()) visit(ctx, &exc.path);
            if (exc.backtrace.isHeapObject()) visit(ctx, &exc.backtrace);
            if (exc.backtrace_locations.isHeapObject()) visit(ctx, &exc.backtrace_locations);
            if (exc.cause.isHeapObject()) visit(ctx, &exc.cause);
        },
        .class, .module, .iclass => {
            const cls = v.cast(RClass);
            if (cls.super.isHeapObject()) visit(ctx, &cls.super);
            if (cls.classpath.isHeapObject()) visit(ctx, &cls.classpath);
            // The constant table keeps its values alive: a class holds its constants,
            // so tracing here is why a class-only constant is not swept.
            if (cls.constTable().isHeapObject()) visit(ctx, &cls.constants);
            if (cls.constLocationTable().isHeapObject()) visit(ctx, &cls.const_locations);
            // The method table keeps its methods (and, later, their bytecode) alive.
            if (cls.methodTable().isHeapObject()) visit(ctx, &cls.method_table);
            if (cls.attached.isHeapObject()) visit(ctx, &cls.attached);
            if (cls.includers.isHeapObject()) visit(ctx, &cls.includers);
            if (cls.origin.isHeapObject()) visit(ctx, &cls.origin);
            if (cls.subclasses.isHeapObject()) visit(ctx, &cls.subclasses);
            if (cls.fields.isHeapObject()) visit(ctx, &cls.fields);
            if (cls.refinements.isHeapObject()) visit(ctx, &cls.refinements);
            if (cls.activated_refinements.isHeapObject()) visit(ctx, &cls.activated_refinements);
            if (cls.refined_class.isHeapObject()) visit(ctx, &cls.refined_class);
            if (cls.defined_at.isHeapObject()) visit(ctx, &cls.defined_at);
            if (cls.ivar_types.isHeapObject()) visit(ctx, &cls.ivar_types);
            if (cls.type_params.isHeapObject()) visit(ctx, &cls.type_params);
            if (cls.object_id.isHeapObject()) visit(ctx, &cls.object_id);
        },
        .ivar_type => {
            const it = v.cast(class.RIvarType);
            if (it.class_path.isHeapObject()) visit(ctx, &it.class_path);
            if (it.cref.isHeapObject()) visit(ctx, &it.cref);
        },
        .thread => {
            const th = v.cast(RThread);
            if (th.fields.isHeapObject()) visit(ctx, &th.fields);
            if (th.result.isHeapObject()) visit(ctx, &th.result);
            if (th.exception.isHeapObject()) visit(ctx, &th.exception);
            if (th.joining.isHeapObject()) visit(ctx, &th.joining);
            if (th.root_fiber.isHeapObject()) visit(ctx, &th.root_fiber);
        },
        .fiber => RFiber.forEachReference(v, ctx, visit, barrier_only),
        // Each entry's value is a reference; the names are `SymbolId`s, not objects.
        // `class.zig` owns the entry layout and walks it.
        // Keys are `SymbolId`s; only the values are references.
        .id_table => v.cast(IdTable).forEachRef(ctx, visit),
        // Only through `forEachWeakReference`.
        .weak_list, .fstring_table, .dynamic_symbol_table => {},
        // A WeakKeyMap's values; everything else in it is weak.
        .weak_map_table => v.cast(WeakMapTable).forEachStrongRef(ctx, visit),
        .weak_map => {
            const m = v.cast(RWeakMap);
            if (m.fields.isHeapObject()) visit(ctx, &m.fields);
            if (m.table.isHeapObject()) visit(ctx, &m.table);
        },
        .array => {
            // The elements live in, and are scanned by, the buffer.
            const a = v.cast(RArray);
            if (a.fields.isHeapObject()) visit(ctx, &a.fields);
            visit(ctx, &a.buf);
        },
        .range => {
            const r = v.cast(RRange);
            if (r.fields.isHeapObject()) visit(ctx, &r.fields);
            if (r.begin.isHeapObject()) visit(ctx, &r.begin);
            if (r.end.isHeapObject()) visit(ctx, &r.end);
        },
        .array_buffer => {
            const buf = v.cast(ArrayBuffer);
            for (buf.slice()) |*slot| {
                if (slot.isHeapObject()) visit(ctx, slot);
            }
        },
        // One arm for both layouts, and it needs no `layout` test: an embedded slot
        // holding a reference is an ivar to trace, and a spilled slot 0 is the cell to
        // trace. What makes that safe is the spill clearing the slots it copied out —
        // otherwise the dead ones would retain garbage for the object's life.
        .object => {
            for (v.cast(RObject).slots()) |*slot| {
                if (slot.isHeapObject()) visit(ctx, slot);
            }
        },
        .fields => {
            for (v.cast(RFields).slots()) |*slot| {
                if (slot.isHeapObject()) visit(ctx, slot);
            }
        },
        // Besides its class, a hash references its ivars, its table and its default
        // value. The entries are scanned when the collector traces the table.
        // A set's handle cell has the same shape, so `RHash` reads the same slots.
        .hash, .set => {
            const h = v.cast(hash.RHash);
            if (h.fields.isHeapObject()) visit(ctx, &h.fields);
            if (h.table.isHeapObject()) visit(ctx, &h.table);
            if (h.ifnone.isHeapObject()) visit(ctx, &h.ifnone);
        },
        // The table owns the entry records. `hash.zig` walks the live range and
        // reports each entry's key/record; the packed integer bins are never traced.
        .st_hash => hash.stHashForEachRef(v, ctx, visit),
        // An entry keeps its body alive, and its owner: the class is normally what
        // reaches the entry rather than the other way round, but a `Method` object
        // holds an entry directly, and `Method#owner` has to still answer.
        .method => {
            const m = v.cast(RMethod);
            if (m.fields.isHeapObject()) visit(ctx, &m.fields);
            if (m.iseq.isHeapObject()) visit(ctx, &m.iseq);
            if (m.def.isHeapObject()) visit(ctx, &m.def);
            if (m.owner.isHeapObject()) visit(ctx, &m.owner);
            if (m.defined_class.isHeapObject()) visit(ctx, &m.defined_class);
        },
        .method_def => {
            const d = v.cast(RMethodDef);
            if (d.method_type.isHeapObject()) visit(ctx, &d.method_type);
            if (d.overloads.isHeapObject()) visit(ctx, &d.overloads);
            if (d.original_owner.isHeapObject()) visit(ctx, &d.original_owner);
            switch (d.kind) {
                .iseq => {
                    if (d.code.iseq.isHeapObject()) visit(ctx, &d.code.iseq);
                    if (d.cref.isHeapObject()) visit(ctx, &d.cref);
                    if (d.leaf_val.isHeapObject()) visit(ctx, &d.leaf_val);
                },
                .bmethod => {
                    if (d.code.iseq.isHeapObject()) visit(ctx, &d.code.iseq);
                    if (d.cref.isHeapObject()) visit(ctx, &d.cref);
                    if (d.ep.isHeapObject()) visit(ctx, &d.ep);
                    if (d.block.isHeapObject()) visit(ctx, &d.block);
                },
                // A code address, a symbol id, or no body at all; none has a cref.
                .native, .cext, .block_given, .block_call, .zsuper, .send, .public_send, .method_call, .bind_call, .missing, .ivar_get, .ivar_set, .struct_aref, .struct_aset, .binding => {},
            }
        },
        .method_type => {
            const mt = v.cast(RMethodType);
            if (mt.cref.isHeapObject()) visit(ctx, &mt.cref);
            if (mt.texts.isHeapObject()) visit(ctx, &mt.texts);
        },
        .ractor => {
            const r = v.cast(RRactor);
            inline for (.{ &r.name, &r.location, &r.body, &r.args, &r.value, &r.port, &r.requests, &r.monitors, &r.object_id }) |slot| {
                if (slot.isHeapObject()) visit(ctx, slot);
            }
        },
        .port => {
            const p = v.cast(RPort);
            inline for (.{ &p.owner, &p.head, &p.tail, &p.object_id }) |slot| {
                if (slot.isHeapObject()) visit(ctx, slot);
            }
        },
        // `entry` is the one that fails silently: unvisited, a live `Method` has its
        // def and bytecode swept from under it.
        .bound_method => {
            const m = v.cast(RMethodObj);
            if (m.recv.isHeapObject()) visit(ctx, &m.recv);
            if (m.klass.isHeapObject()) visit(ctx, &m.klass);
            if (m.owner.isHeapObject()) visit(ctx, &m.owner);
            if (m.entry.isHeapObject()) visit(ctx, &m.entry);
        },
        // Both of a cref's fields. Tracing `next` is what keeps a whole lexical chain
        // alive from its innermost scope, which is the only thing that holds one: an
        // inner cref is reachable from running code, its outer ones only through here.
        .cref => {
            const cref = v.cast(RCRef);
            if (cref.class_or_self.isHeapObject()) visit(ctx, &cref.class_or_self);
            if (cref.next.isHeapObject()) visit(ctx, &cref.next);
            if (cref.refinements.isHeapObject()) visit(ctx, &cref.refinements);
        },
        .block => {
            const blk = v.cast(RBlock);
            if (blk.fields.isHeapObject()) visit(ctx, &blk.fields);
            if (blk.iseq.isHeapObject()) visit(ctx, &blk.iseq);
            if (blk.cref.isHeapObject()) visit(ctx, &blk.cref);
            if (blk.self.isHeapObject()) visit(ctx, &blk.self);
            if (blk.block.isHeapObject()) visit(ctx, &blk.block);
            if (blk.ep.isHeapObject()) visit(ctx, &blk.ep);
            if (blk.home.isHeapObject()) visit(ctx, &blk.home);
        },
        .iseq => {
            const iseq = v.cast(RISeq);
            if (iseq.consts.isHeapObject()) visit(ctx, &iseq.consts);
            if (iseq.children.isHeapObject()) visit(ctx, &iseq.children);
            if (iseq.call_infos.isHeapObject()) visit(ctx, &iseq.call_infos);
            if (iseq.kw_names.isHeapObject()) visit(ctx, &iseq.kw_names);
            if (iseq.ivar_caches.isHeapObject()) visit(ctx, &iseq.ivar_caches);
            if (iseq.method_caches.isHeapObject()) visit(ctx, &iseq.method_caches);
            if (iseq.const_caches.isHeapObject()) visit(ctx, &iseq.const_caches);
        },
        .call_info, .ivar_cache_table => {},
        .method_cache_table => {
            const tbl = v.cast(RMethodCacheTable);
            for (tbl.hotSlots()) |*s| {
                if (s.entry.isHeapObject()) visit(ctx, &s.entry);
            }
            for (tbl.coldSlots()) |*p| {
                for (&p.entries) |*e| {
                    if (e.isHeapObject()) visit(ctx, e);
                }
            }
        },
        .const_cache_entry => {
            const e = v.cast(RConstCacheEntry);
            if (e.owner.isHeapObject()) visit(ctx, &e.owner);
            if (e.target.isHeapObject()) visit(ctx, &e.target);
        },
        .method_cache_entry => {
            const e = v.cast(RMethodCacheEntry);
            if (e.recv_class.isHeapObject()) visit(ctx, &e.recv_class);
            if (e.target.isHeapObject()) visit(ctx, &e.target);
        },
        .isa_cache_entry => {
            const e = v.cast(RIsACacheEntry);
            if (e.recv_class.isHeapObject()) visit(ctx, &e.recv_class);
            if (e.mod.isHeapObject()) visit(ctx, &e.mod);
        },
    }
}

/// `Primitive.rb_reachable_objects_from(obj)` -> what the tracer visits from `obj`,
/// class first, duplicates dropped; `nil` for an immediate. Two passes because
/// allocating mid-walk would move `obj` and stale the slots the visitor is handed.
pub fn primReachableObjectsFrom(rt: *Runtime, from: Value) Error!Value {
    if (!from.isHeapObject()) return Value.qnil;

    const scope = rt.newScope();
    defer scope.release();
    const obj = scope.holdRef(from);

    var count: usize = 0;
    forEachReference(obj.get(), &count, struct {
        fn visit(n: *usize, _: *Value) void {
            n.* += 1;
        }
    }.visit);

    // Skips what is already there by scanning it: these are short, and an identity
    // `Hash` would allocate.
    const Collect = struct {
        heap: *Heap,
        arr: *RArray,

        fn f(c: *@This(), slot: *Value) void {
            for (c.arr.slice()) |v| {
                if (v == slot.*) return;
            }
            c.arr.pushPresized(c.heap, slot.*);
        }
    };

    const out = scope.hold(RArray, try RArray.init(rt, count, rt.cArray));
    var refs: Collect = .{ .heap = rt.heap, .arr = out.ptr() };
    forEachReference(obj.get(), &refs, Collect.f);
    return out.get();
}

/// The slots `v` holds without keeping alive. A collector clears the ones whose
/// object died, once the trace is done, and repoints the rest.
pub fn forEachWeakReference(
    v: Value,
    ctx: anytype,
    comptime visit: fn (@TypeOf(ctx), *Value) void,
) void {
    switch (v.header().bits.layout) {
        .weak_list => v.cast(WeakList).forEachWeakRef(ctx, visit),
        .fstring_table => v.cast(FstringTable).forEachWeakRef(ctx, visit),
        .dynamic_symbol_table => v.cast(DynamicSymbolTable).forEachWeakRef(ctx, visit),
        .weak_map_table => v.cast(WeakMapTable).forEachWeakRef(ctx, visit),
        else => {},
    }
}

pub fn finalize(v: Value) void {
    switch (v.header().bits.layout) {
        .string, .array, .range, .array_buffer, .class, .module, .iclass, .id_table, .hash, .set, .st_hash, .method, .method_def, .bound_method, .iseq, .call_info, .ivar_cache_table, .method_cache_table, .method_cache_entry, .isa_cache_entry, .const_cache_entry, .cref, .block, .object, .fields, .exception, .match_data, .thread, .bignum, .weak_list, .fstring_table, .dynamic_symbol_table, .symbol, .weak_map_table, .weak_map, .float, .struct_, .ivar_type, .method_type, .ractor, .port => {},
        .fiber => RFiber.finalize(v),
        .io => io.finalizeIO(v),
        .regexp => RRegexp.finalize(v),
        .data => RData.runFree(v),
    }
}

const build_options = @import("build_options");
const testing = std.testing;

test "a nested scope's constants still resolve after a collection" {
    if (build_options.gc_backend != .zig) return error.SkipZigTest;

    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The constant `Outer` roots the module, but the cref cell naming it in `Inner`'s
    // lexical scope is a different object, reached only through the inner cref's
    // `next`. If a collection sweeps it, `K` resolves through a dangling pointer — so
    // this test earns its keep under `-Dgc-stress`, which collects on every alloc.
    _ = try vm.evalString(mem,
        \\module Outer
        \\  K = 99
        \\  class Inner
        \\    def read; K; end
        \\  end
        \\end
    );
    try testing.expectEqual(Value.fromInt(99), try vm.evalString(mem, "Outer::Inner.new.read"));
}

test "Object#hash answers a Fixnum, the same one every time, and differs per object" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Plain objects rather than strings: `String#hash` overrides this one, so a
    // string receiver would not reach it.
    const out = (try vm.evalString(mem,
        \\a = Object.new
        \\b = Object.new
        \\[a.hash, b.hash, a.hash]
    )).cast(RArray);

    // A Fixnum, not a raw u64: `hash` is Ruby-visible and has to answer an Integer.
    try testing.expect((try out.get(0)).isFixnum());
    try testing.expectEqual(try out.get(0), try out.get(2));

    // Two objects that are alike in every visible way still hash apart — this is
    // identity, which is what `Object#hash` is for.
    try testing.expect((try out.get(0)) != try out.get(1));
}

test "the hash salt is seeded from the OS, not left at zero" {
    // Booting a runtime is what seeds it, and the salt is what makes a string hash
    // unpredictable across processes. Zero is the one value that would mean the
    // seeding never ran, so it is the property worth pinning.
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    var zeros: [hash_salt.len]u8 = @splat(0);
    try testing.expect(!std.mem.eql(u8, &hash_salt, &zeros));
}

test "an immediate has no header and is frozen" {
    // Nothing to mutate and nowhere to record a bit, so the answer is a constant.
    for ([_]Value{ Value.fromInt(1), Value.qnil, Value.qtrue, Value.qfalse }) |v| {
        try testing.expect(v.isFrozen());
    }
}

test "immediates reach Object#hash and hash by their word" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `1.hash` resolves Integer -> Numeric -> Object, so the same method serves a
    // receiver with no header to record anything in. Its word *is* its identity,
    // which is also why equal fixnums hash alike — what a `Hash` keyed by integers
    // needs, and free from hashing the word.
    const out = try vm.evalString(mem,
        \\[1.hash.is_a?(Integer), nil.hash.is_a?(Integer), true.hash.is_a?(Integer),
        \\ 1.hash == 1.hash, nil.hash == nil.hash, true.hash == true.hash,
        \\ 42.hash == 42.hash, !(1.hash == 2.hash)]
    );
    for (out.cast(RArray).slice()) |v| try testing.expectEqual(Value.qtrue, v);
}

test "ObjectSpace.reachable_objects_from reports the class first, once each" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // One level of the tracer, not a transitive walk — so an Array reports its
    // buffer rather than its elements, unlike CRuby, where there is no buffer cell.
    const out = (try vm.evalString(mem,
        \\class Holder
        \\  def initialize(v)
        \\    @a = v
        \\    @b = v
        \\    @c = 7
        \\  end
        \\end
        \\s = "shared"
        \\[ObjectSpace.reachable_objects_from(Holder.new(s)), Holder, s,
        \\ ObjectSpace.reachable_objects_from(:sym)]
    )).cast(RArray);

    // `@a` and `@b` name the same string, and `@c` is an immediate.
    const seen = (try out.get(0)).cast(RArray);
    try testing.expectEqual(@as(usize, 2), seen.len());
    try testing.expectEqual(try out.get(1), try seen.get(0));
    try testing.expectEqual(try out.get(2), try seen.get(1));

    try testing.expectEqual(Value.qnil, try out.get(3));
}

test "we can set and get instance variables" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem, "o = Object.new; o.instance_variable_set(:@foo, 123); o.instance_variable_get(:@foo)");
    try testing.expectEqual(Value.fromInt(123), result);
}

test "send dispatches by name, forwards its arguments and its block, and reaches a private method" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const ret = try vm.evalString(mem,
        \\ class A
        \\   def pub(a, b)
        \\     a + b
        \\   end
        \\   def blocky
        \\     yield 7
        \\   end
        \\   private
        \\   def secret
        \\     42
        \\   end
        \\ end
        \\ a = A.new
        \\ [
        \\   a.send(:pub, 1, 2),
        \\   a.send("pub", 3, 4),
        \\   a.__send__(:pub, 5, 6),
        \\   a.send(:secret),
        \\   a.send(:blocky) { |x| x * 2 },
        \\ ]
    );
    const ary = ret.cast(RArray);
    try testing.expectEqual(Value.fromInt(3), try ary.get(0));
    try testing.expectEqual(Value.fromInt(7), try ary.get(1));
    try testing.expectEqual(Value.fromInt(11), try ary.get(2));
    // `send` names the method but is not a call site, so `private` does not apply.
    try testing.expectEqual(Value.fromInt(42), try ary.get(3));
    try testing.expectEqual(Value.fromInt(14), try ary.get(4));
}

test "send needs a name, and the name has to be one" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const ret = try vm.evalString(mem,
        \\ o = Object.new
        \\ [
        \\   (begin; o.send; rescue ArgumentError => e; e.class.name; end),
        \\   (begin; o.send(1); rescue TypeError => e; e.class.name; end),
        \\   (begin; o.send(:nope); rescue NoMethodError => e; e.class.name; end),
        \\ ]
    );
    const ary = ret.cast(RArray);
    try testing.expectEqualStrings("ArgumentError", (try ary.get(0)).cast(RString).slice());
    try testing.expectEqualStrings("TypeError", (try ary.get(1)).cast(RString).slice());
    try testing.expectEqualStrings("NoMethodError", (try ary.get(2)).cast(RString).slice());
}

test "true, false and nil answer &, | and ^ by truthiness" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Folded to 1/0 so a whole table checks at once. Unlike `&&`/`||` these are
    // method calls, so the right side is always evaluated.
    try @import("array.zig").expectInts(&.{ 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 0, 1, 0 }, try vm.evalString(mem,
        \\[true & 1, true & nil, true | nil, true ^ 1, true ^ nil, false & 1, false | 1,
        \\ false | nil, false ^ 1, false ^ nil, nil & 1, nil | 1, nil ^ nil].map { |b| b ? 1 : 0 }
    ));
}

test "Hash, Set, IO, Regexp and MatchData hold ivars, past the one embedded slot" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\class MyRe < Regexp; end
        \\class MyHash < Hash
        \\  def initialize
        \\    super
        \\    @note = :hi
        \\  end
        \\  attr_reader :note
        \\end
        \\objs = [{a: 1}, Set.new, $stdout, MyRe.new("x"), "x".match(/x/)]
        \\got = objs.map do |o|
        \\  o.instance_variable_set(:@a, 1)
        \\  o.instance_variable_set(:@b, [2])
        \\  [o.instance_variable_get(:@a), o.instance_variable_get(:@b), o.instance_variable_get(:@c)]
        \\end
        \\h = MyHash.new
        \\h[:k] = :v
        \\[got, h.note, h].inspect
    );
    try testing.expectEqualStrings("[[[1, [2], nil], [1, [2], nil], [1, [2], nil], [1, [2], nil], [1, [2], nil]], :hi, {k: :v}]", v.cast(RString).slice());
}

test "object_id and __id__ return stable, unique IDs for heap objects and immediates" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\o1 = Object.new
        \\o2 = Object.new
        \\b1 = BasicObject.new
        \\s = "hello"
        \\f = Object.new.freeze
        \\
        \\# Stability
        \\stable = (o1.object_id == o1.object_id) && (o1.__id__ == o1.object_id) && (b1.__id__ == b1.__id__)
        \\
        \\# Uniqueness
        \\distinct = (o1.object_id != o2.object_id)
        \\
        \\# Frozen objects support object_id
        \\frozen_ok = (f.object_id == f.object_id) && f.frozen?
        \\
        \\# Setting instance variables does not invalidate object_id
        \\id_before = o1.object_id
        \\o1.instance_variable_set(:@x, 99)
        \\iv_ok = (o1.object_id == id_before) && (o1.instance_variable_get(:@x) == 99)
        \\
        \\# Immediates
        \\imms = [
        \\  1.object_id,
        \\  0.object_id,
        \\  (-1).object_id,
        \\  true.object_id,
        \\  false.object_id,
        \\  nil.object_id,
        \\  :foo.object_id == :foo.object_id,
        \\]
        \\
        \\# Other built-in types
        \\ary = []
        \\str = "xyz"
        \\h = {}
        \\r = (1..2)
        \\types_ok = (ary.object_id == ary.object_id) &&
        \\           (str.object_id == str.object_id) &&
        \\           (h.object_id == h.object_id) &&
        \\           (r.object_id == r.object_id) &&
        \\           (String.object_id == String.object_id) &&
        \\           (Kernel.object_id == Kernel.object_id)
        \\
        \\[stable, distinct, frozen_ok, iv_ok, imms, types_ok].inspect
    );
    try testing.expectEqualStrings(
        \\[true, true, true, true, [3, 1, -1, 20, 4, 36, true], true]
    , v.cast(RString).slice());
}

test "object_id is thread-safe across concurrent threads" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\threads = 4.times.map do
        \\  Thread.new do
        \\    50.times.map { Object.new.object_id }
        \\  end
        \\end
        \\ids = threads.flat_map(&:value)
        \\h = {}
        \\ids.each { |id| h[id] = true }
        \\[ids.size, h.size].inspect
    );
    try testing.expectEqualStrings("[200, 200]", v.cast(RString).slice());
}

test "freeze makes room for object_id, so a frozen object keeps its layout" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\class Two
        \\  def initialize
        \\    @a = 1
        \\    @b = 2
        \\  end
        \\end
        \\Two.new
        \\h = {}
        \\h.instance_variable_set(:@a, 1)
        \\s = +"x"
        \\s.instance_variable_set(:@a, 1)
        \\objs = [Two.new, h, [1], s, Object.new, Rational(1, 2)].map(&:freeze)
        \\before = objs.map { |o| RubyVM::Shape.of(o).storage }
        \\ids = objs.map(&:object_id)
        \\[before, objs.map { |o| RubyVM::Shape.of(o).storage } == before, objs.map(&:object_id) == ids,
        \\ h.instance_variable_get(:@a), s.instance_variable_get(:@a)].inspect
    );
    try testing.expectEqualStrings(
        "[[:spilled, :spilled, :embedded, :spilled, :embedded, :spilled], true, true, 1, 1]",
        v.cast(RString).slice(),
    );
}

test "Object#dup returns a copy with ivars and runs initialize_dup, leaving frozen behind" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\class Person
        \\  attr_accessor :name, :age
        \\  def initialize name, age
        \\    @name = name
        \\    @age = age
        \\  end
        \\end
        \\class CustomCopy
        \\  attr_accessor :x, :seen
        \\  def initialize x
        \\    @x = x
        \\  end
        \\  def initialize_copy orig
        \\    super
        \\    @seen = @x
        \\    @x = 99
        \\  end
        \\end
        \\p1 = Person.new("Ada", 36)
        \\def p1.only_on_p1; :nope; end
        \\p1.freeze
        \\p2 = p1.dup
        \\c1 = CustomCopy.new(10)
        \\c2 = c1.dup
        \\s1 = Struct.new(:a, :b).new(1, 2)
        \\s2 = s1.dup
        \\h1 = { a: 1, b: 2 }
        \\h2 = h1.dup
        \\[p2.equal?(p1), p2.name, p2.age, p2.frozen?, p2.respond_to?(:only_on_p1), p2.object_id != p1.object_id,
        \\ c2.seen, c2.x,
        \\ s2.equal?(s1), s2.a, s2.b,
        \\ h2.equal?(h1), h2[:a], h2[:b],
        \\ nil.dup == nil, true.dup == true, false.dup == false, 1.dup == 1, :foo.dup == :foo].inspect
    );
    try testing.expectEqualStrings("[false, \"Ada\", 36, false, false, true, 10, 99, false, 1, 2, false, 1, 2, true, true, true, true, true]", v.cast(RString).slice());
}

test "Object#dup uses internal allocator and does not call .allocate" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\klass = Class.new
        \\def klass.allocate
        \\  raise "allocate should not be called"
        \\end
        \\inst = klass.new
        \\d = inst.dup
        \\d.class.equal?(klass).inspect
    );
    try testing.expectEqualStrings("true", v.cast(RString).slice());
}

test "instance_variable_defined? checks if an instance variable is defined on the object" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\o = Object.new
        \\o.instance_variable_set(:@a, 1)
        \\o.instance_variable_set(:@b, nil)
        \\class Named
        \\  def to_str; "@a"; end
        \\end
        \\bad_names = []
        \\[:foo, "bar", :"@", "@", :"@1"].each do |n|
        \\  begin
        \\    o.instance_variable_defined?(n)
        \\  rescue NameError
        \\    bad_names << n
        \\  end
        \\end
        \\type_err = false
        \\begin
        \\  o.instance_variable_defined?(123)
        \\rescue TypeError
        \\  type_err = true
        \\end
        \\[o.instance_variable_defined?(:@a),
        \\ o.instance_variable_defined?("@a"),
        \\ o.instance_variable_defined?(:@b),
        \\ o.instance_variable_defined?(:@c),
        \\ o.instance_variable_defined?(Named.new),
        \\ nil.instance_variable_defined?(:@a),
        \\ true.instance_variable_defined?(:@a),
        \\ false.instance_variable_defined?(:@a),
        \\ 1.instance_variable_defined?(:@a),
        \\ :sym.instance_variable_defined?(:@a),
        \\ bad_names.size,
        \\ type_err].inspect
    );
    try testing.expectEqualStrings("[true, true, true, false, true, false, false, false, false, false, 5, true]", v.cast(RString).slice());
}

test "an object starts at its class's start shape, whatever its layout" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.evalString(mem,
        \\class StartObj
        \\  #: Integer
        \\  attr_accessor :n
        \\end
        \\class StartErr < StandardError
        \\  #: Integer
        \\  attr_accessor :code
        \\end
        \\class StartStr < String
        \\  #: Integer
        \\  attr_accessor :n
        \\end
        \\class StartPoint < Struct.new(:x)
        \\  #: Integer
        \\  attr_accessor :n
        \\end
    );
    const cases = [_][2][]const u8{
        .{ "StartObj", "StartObj.new" },
        .{ "StartObj", "StartObj.allocate" },
        .{ "StartObj", "Marshal.load(Marshal.dump(StartObj.new))" },
        .{ "StartErr", "StartErr.new('x')" },
        .{ "StartPoint", "StartPoint.new(1)" },
    };
    for (cases) |c| {
        const start = (try vm.evalString(mem, c[0])).cast(RClass).startShape();
        try testing.expect(start != .root);
        try testing.expectEqual(start, (try vm.evalString(mem, c[1])).header().shape().id);
    }

    // A String has no ivar storage until its first ivar.
    const str_start = (try vm.evalString(mem, "StartStr")).cast(RClass).startShape();
    const written = try vm.evalString(mem, "s = StartStr.new('x'); s.n = 1; s");
    try testing.expectEqual(str_start, vm.runtime().shared.shapes.at(written.header().shape().id).parent);

    const result = try vm.evalString(mem,
        \\o = StartObj.new
        \\o.n = 1
        \\e = StartErr.new('x')
        \\e.code = 5
        \\[o.n, o.instance_variables, StartObj.new.instance_variables, Marshal.load(Marshal.dump(e)).code].inspect
    );
    try testing.expectEqualStrings("[1, [:@n], [], 5]", result.cast(RString).slice());
}

test "a copy of a bound object with no ivars keeps what it is bound to" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.evalString(mem,
        \\#: [E]
        \\class CopyBag
        \\  #: Integer
        \\  attr_accessor :n
        \\  #: (E) -> void
        \\  def add(v) = @v = v
        \\end
        \\bag = CopyBag.new #: CopyBag[Integer]
        \\$bag = bag
    );
    const orig = (try vm.evalString(mem, "$bag")).header().shape().id;
    try testing.expect(orig != (try vm.evalString(mem, "CopyBag")).cast(RClass).startShape());
    try testing.expectEqual(orig, (try vm.evalString(mem, "$bag.dup")).header().shape().id);
    try testing.expectEqual(orig, (try vm.evalString(mem, "$bag.clone")).header().shape().id);
}

test "a class past its shape variations puts new layouts in a table" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\class Varied
        \\  attr_reader :z
        \\  def initialize i
        \\    instance_variable_set(:"@v#{i}", i)
        \\    @z = i * 2
        \\  end
        \\end
        \\before = RubyVM::Shape.shapes_available
        \\objs = 40.times.map { |i| Varied.new(i) }
        \\used = before - RubyVM::Shape.shapes_available
        \\o = objs.last
        \\s = RubyVM::Shape.of(o)
        \\[RubyVM::Shape.of(objs.first).complex?, s.complex?, s.storage, used < 40,
        \\ objs.sum(&:z), o.instance_variables.sort, o.instance_variable_get(:@v39),
        \\ o.instance_variable_defined?(:@v39), o.instance_variable_defined?(:@v1),
        \\ o.instance_variable_get(:@v1), o.instance_eval { [defined?(@z), defined?(@q)] }].inspect
    );
    try testing.expectEqualStrings(
        "[false, true, :side_table, true, 1560, [:@v39, :@z], 39, true, false, nil, [\"instance-variable\", nil]]",
        v.cast(RString).slice(),
    );
}

test "an object takes more than 255 ivars" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\o = Object.new
        \\a = [1, 2]
        \\300.times do |i|
        \\  o.instance_variable_set(:"@v#{i}", i)
        \\  a.instance_variable_set(:"@v#{i}", i)
        \\end
        \\[o, a].map { |x|
        \\  [x.instance_variables.size, 300.times.sum { |i| x.instance_variable_get(:"@v#{i}") }, RubyVM::Shape.of(x).complex?]
        \\}.inspect + a.inspect
    );
    try testing.expectEqualStrings("[[300, 44850, true], [300, 44850, true]][1, 2]", v.cast(RString).slice());
}

test "a complex object copies, dumps, freezes and keeps its object_id" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\o = Object.new
        \\300.times { |i| o.instance_variable_set(:"@v#{i}", i) }
        \\id = o.object_id
        \\d = o.dup
        \\d.instance_variable_set(:@extra, 1)
        \\m = Marshal.load(Marshal.dump(o))
        \\c = Ractor.new(o) { |x| [x.instance_variables.size, x.instance_variable_get(:@v299)] }.value
        \\late = Object.new
        \\300.times { |i| late.instance_variable_set(:"@v#{i}", i) }
        \\late.freeze
        \\o.freeze
        \\[o.object_id == id, d.object_id != id, d.instance_variables.size, o.instance_variables.size,
        \\ RubyVM::Shape.of(d).complex?, m.instance_variables.size, m.instance_variable_get(:@v7), c,
        \\ late.object_id == late.object_id, late.instance_variables.size,
        \\ (o.instance_variable_set(:@q, 1) rescue $!.class), Ractor.make_shareable(o).instance_variable_get(:@v3)].inspect
    );
    try testing.expectEqualStrings(
        "[true, true, 301, 300, true, 300, 7, [300, 299], true, 300, FrozenError, 3]",
        v.cast(RString).slice(),
    );
}

test "a complex object's declared ivar types are still checked" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\class TypedVaried
        \\  #: Integer
        \\  attr_accessor :n
        \\  def initialize i
        \\    instance_variable_set(:"@v#{i}", i)
        \\    @n = i
        \\  end
        \\end
        \\$typed = 20.times.map { |i| TypedVaried.new(i) }.last
        \\[RubyVM::Shape.of($typed).complex?, $typed.n].inspect
    );
    try testing.expectEqualStrings("[true, 19]", v.cast(RString).slice());
    try testing.expectError(error.RubyException, vm.evalString(mem, "$typed.n = 'str'"));
}

test "remove_instance_variable returns the value and makes the object complex" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\class Pair
        \\  def initialize; @a = 1; @b = 2; end
        \\  def a = @a
        \\  def b = @b
        \\end
        \\pr = Pair.new
        \\pr.a
        \\id = pr.object_id
        \\removed = pr.remove_instance_variable(:@a)
        \\after = [pr.a, pr.b, pr.instance_variable_defined?(:@a), pr.instance_variables, RubyVM::Shape.of(pr).complex?]
        \\pr.instance_variable_set("@a", 3)
        \\again = [pr.remove_instance_variable("@a"), pr.instance_variables, pr.object_id == id]
        \\copies = [pr.dup.instance_variables, Marshal.load(Marshal.dump(pr)).instance_variables]
        \\s = +"str"
        \\s.instance_variable_set(:@x, 1)
        \\[removed, after, again, copies, s.remove_instance_variable(:@x), s.instance_variables, Pair.new.a].inspect
    );
    try testing.expectEqualStrings(
        "[1, [nil, 2, false, [:@b], true], [3, [:@b], true], [[:@b], [:@b]], 1, [], 1]",
        v.cast(RString).slice(),
    );
}

test "remove_instance_variable on a class or module keeps its other ivars and class variables" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\class Klass
        \\  @a = 1
        \\  @b = 2
        \\  @@c = 3
        \\  def self.b = @b
        \\  def self.c = @@c
        \\  def c = @@c
        \\end
        \\module Mod; @m = 1; @n = 2; end
        \\class Sub < Klass; end
        \\removed = [Klass.remove_instance_variable(:@a), Mod.remove_instance_variable(:@m)]
        \\Klass.class_variable_set(:@@d, 4)
        \\Klass.instance_variable_set(:@e, 5)
        \\[removed, Klass.instance_variables.sort, Klass.b, Klass.c, Klass.new.c, Sub.new.c, Sub.class_variable_get(:@@d),
        \\ Klass.class_variable_defined?(:@@c), Klass.instance_variable_get(:@e), RubyVM::Shape.of(Klass).complex?,
        \\ Mod.instance_variables].inspect
    );
    try testing.expectEqualStrings(
        "[[1, 1], [:@b, :@e], 2, 3, 3, 3, 4, true, 5, true, [:@n]]",
        v.cast(RString).slice(),
    );
}

test "remove_instance_variable raises for a missing, misnamed or frozen ivar" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\o = Object.new
        \\o.instance_variable_set(:@a, 1)
        \\errs = [:@zz, :zz, 1].map do |n|
        \\  o.remove_instance_variable(n)
        \\rescue => e
        \\  [e.class, e.message]
        \\end
        \\o.freeze
        \\frozen = [o, 1].map do |r|
        \\  r.remove_instance_variable(:@a)
        \\rescue => e
        \\  e.class
        \\end
        \\[errs, frozen].inspect
    );
    try testing.expectEqualStrings(
        "[[[NameError, \"instance variable @zz not defined\"], [NameError, \"'zz' is not allowed as an instance variable name\"], [TypeError, \"Integer is not a symbol nor a string\"]], [FrozenError, FrozenError]]",
        v.cast(RString).slice(),
    );
}

test "remove_instance_variable on an object with declared ivar types is fatal" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.evalString(mem,
        \\class Declared
        \\  #: Integer
        \\  attr_reader :n
        \\  def initialize; @n = 1; @free = 2; end
        \\end
        \\class FromParam
        \\  #: (String) -> void
        \\  def initialize name; @name = name; @free = 2; end
        \\end
    );
    for ([_][]const u8{ "Declared.new", "FromParam.new('x')" }) |make| {
        var buf: [256]u8 = undefined;
        const src = try std.fmt.bufPrint(&buf,
            \\$state = []
            \\begin
            \\  {s}.remove_instance_variable(:@free)
            \\rescue Exception
            \\  $state << :rescued
            \\ensure
            \\  $state << :ensured
            \\end
        , .{make});
        try testing.expectError(error.RubyException, vm.evalString(mem, src));
        const v = try vm.evalString(mem, "$state.inspect");
        try testing.expectEqualStrings("[:ensured]", v.cast(RString).slice());
    }
}

test "reaching the shape variation cap warns once under Warning[:performance]" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\$w = []
        \\def Warning.warn msg, category: nil
        \\  $w << msg
        \\end
        \\class Quiet
        \\  def initialize i
        \\    instance_variable_set(:"@v#{i}", i)
        \\  end
        \\end
        \\class Loud < Quiet; end
        \\20.times { |i| Quiet.new(i) }
        \\quiet = $w.size
        \\Warning[:performance] = true
        \\20.times { |i| Loud.new(i + 100) }
        \\[quiet, $w.size, $w[0].lines.first].inspect
    );
    try testing.expectEqualStrings(
        "[0, 1, \"-e:7: warning: The class Loud reached 8 shape variations, instance variables accesses will be slower and memory usage increased.\\n\"]",
        v.cast(RString).slice(),
    );
}

test "writeIvarUnchecked uses rooted object after prepareFields moves it" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    if (@hasField(Gc, "gc_stress")) vm.runtime().shared.gc.gc_stress = true;

    const v = try vm.evalString(mem,
        \\a = -> {}
        \\a.instance_variable_set(:@x, 1)
        \\b = proc {}
        \\b.instance_variable_set(:@y, 2)
        \\[a.instance_variable_get(:@x), b.instance_variable_get(:@y)].inspect
    );
    try testing.expectEqualStrings("[1, 2]", v.cast(RString).slice());
}
