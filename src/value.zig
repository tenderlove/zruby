const std = @import("std");
const SymbolId = @import("symbol.zig").SymbolId;
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const shape = @import("shape.zig");
const ShapeId = shape.ShapeId;
const Layout = @import("object.zig").Layout;
const Atom = @import("object.zig").Atom;
const encoding = @import("encoding.zig");
const coderange_mod = @import("encoding/coderange.zig");
const CodeRange = coderange_mod.CodeRange;
const RClass = @import("class.zig").RClass;
const RString = @import("string.zig").RString;
const RFloat = @import("numeric.zig").RFloat;

/// A Ruby value packed into a single machine word (a tagged pointer).
///
/// The low 3 bits are the tag. Heap objects are at least 8-byte aligned, so a
/// real object pointer has those bits clear; every immediate carries a nonzero
/// tag. This gives the property we care about most: **"is this a heap object?"
/// is a single test** — `raw & 0b111 == 0` — which a JIT lowers to one
/// `test`/`jz` and which the GC uses to decide whether a slot holds a
/// reference to trace.
///
/// The layout mirrors CRuby's flonum-enabled 64-bit scheme so an immediate
/// Float can live in the low-2-bits == `10` space:
///
///   test              meaning
///   ----------------  ------------------------------------------------------
///   raw & 1           Fixnum  -> 63-bit signed integer, value = raw >> 1
///   raw & 3 == 0b10   flonum  -> immediate Float (CRuby bit rotation)
///   raw & 7 == 0b000  heap object pointer (when the whole word is nonzero)
///   raw & 0xff == 0x0c  Symbol -> a `SymbolId`, value = raw >> 8
///   raw & 7 == 0b100  special constant (nil / true / false / undef),
///                     excluding the 0x0c symbol tag that shares this space
///
/// Symbols use an 8-bit tag (`SPECIAL_SHIFT` == 8), like CRuby, rather than the
/// old 3-bit `0b110` — that tag collided with the flonum `10` space. Symbols and
/// the special constants both sit at `raw & 7 == 0b100`; the symbol's distinct
/// low byte (`0x0c`) separates them. (CRuby uses bit 3 for that, but `qundef`'s
/// `0x1c` byte has bit 3 set, so we key on the whole low byte to keep `qundef`.)
///
/// Two reserved words act as sentinels, both chosen to be byte-repeating so a
/// region can be initialized to them with a single `@memset`:
///   * `0x0000…00` (`absent`): "not written". Zero-init
///     memory is `absent` for free, and MMTk reads a zero slot as `None`.
///   * `0x1c1c…1c` (`qundef`): a first-class "no value" that can flow through
///     code. 0x1c has the special-const tag, so the repeated word is still an
///     immediate under the single heap test and can never be mistaken for a
///     pointer.
pub const Value = enum(u64) {
    qfalse = 0x04,
    qnil = 0x24,
    qtrue = 0x14,
    qundef = 0x1c1c_1c1c_1c1c_1c1c,
    _,

    pub const TAG_BITS: u6 = 3;
    pub const TAG_MASK: u64 = (1 << TAG_BITS) - 1; // 0b111

    pub const FIXNUM_TAG: u64 = 0b001; // any word with bit 0 set
    pub const SPECIAL_TAG: u64 = 0b100; // nil / true / false / undef (and symbols)

    /// Flonum: the low two bits are `10`. This is a 2-bit tag, unlike the others,
    /// so bit 2 and up are Float payload.
    pub const FLONUM_MASK: u64 = 0b011;
    pub const FLONUM_TAG: u64 = 0b010;

    /// Symbols reserve the low 8 bits (`SPECIAL_SHIFT`), CRuby-style, so their
    /// tag lives in the special-constant space rather than the flonum space.
    pub const SPECIAL_SHIFT: u6 = 8;
    pub const SYMBOL_TAG: u64 = 0x0c;
    pub const SYMBOL_MASK: u64 = 0xff;

    /// Stack-resident block descriptor: a 16-byte aligned `*RBlock` inside
    /// `ExecutionContext.block_stack` with bit 2 (`0x04`) set.
    /// - Low 3 bits are `0b100`, so `isHeapObject()` is false (GC never traces it
    ///   as a heap object; `ExecutionContext.scanRoots` walks live `StackBlock`s).
    /// - Low 4 bits are `0x04` and `raw > qnil.raw()` (valid pointers are >= 0x1000),
    ///   disjoint from `qfalse`/`qtrue`/`qnil` (`<= 0x24`), `Symbol` (`0x0c`),
    ///   `qundef` (`0x1c`), Fixnum (`& 1`), and Flonum (`& 3 == 2`).
    /// - `raw & ~STACK_BLOCK_TAG` recovers `*RBlock` branchlessly for both heap
    ///   and stack blocks.
    pub const STACK_BLOCK_TAG: u64 = 0x04;
    pub const STACK_BLOCK_MASK: u64 = 0x0f;

    /// The byte whose repetition yields `qundef`. Use with
    /// `@memset(std.mem.sliceAsBytes(slice), Value.undef_fill_byte)`.
    pub const undef_fill_byte: u8 = 0x1c;

    /// Reserved word meaning "absent / not yet written". Zero-initialized
    /// memory is `absent` with no extra work.
    pub const absent: Value = @fromBackingInt(@intCast(0));

    pub inline fn raw(self: Value) u64 {
        return @backingInt(self);
    }

    pub inline fn fromRaw(word: u64) Value {
        return @fromBackingInt(@intCast(word));
    }

    // ---- classification: each of these is a single test ----

    /// The dispatch/scan predicate: true iff this word is a live heap object
    /// reference. The hot machine-code form is just `raw & TAG_MASK == 0`; we
    /// also exclude the reserved null word so the GC never hands MMTk a null
    /// `ObjectReference`.
    pub inline fn isHeapObject(self: Value) bool {
        return self.raw() & TAG_MASK == 0 and self.raw() != 0;
    }

    pub inline fn isFixnum(self: Value) bool {
        return self.raw() & FIXNUM_TAG != 0;
    }

    pub inline fn isFlonum(self: Value) bool {
        return self.raw() & FLONUM_MASK == FLONUM_TAG;
    }

    pub inline fn isSymbol(self: Value) bool {
        return self.raw() & SYMBOL_MASK == SYMBOL_TAG;
    }

    pub inline fn isStackBlock(self: Value) bool {
        return (self.raw() & STACK_BLOCK_MASK) == STACK_BLOCK_TAG and self.raw() > Value.qnil.raw();
    }

    pub inline fn fromStackBlock(ptr: *align(16) anyopaque) Value {
        const addr = @intFromPtr(ptr);
        std.debug.assert((addr & STACK_BLOCK_MASK) == 0 and addr > Value.qnil.raw());
        return fromRaw(addr | STACK_BLOCK_TAG);
    }

    pub inline fn isBlock(self: Value) bool {
        return self.isStackBlock() or self.isLayout(.block);
    }

    /// Recover `*T` (`*RBlock` or `*StackBlock`) from either a heap or stack block
    /// without branching.
    pub inline fn blockPtr(self: Value, comptime T: type) *T {
        std.debug.assert(self.isBlock());
        return @ptrFromInt(self.raw() & ~STACK_BLOCK_TAG);
    }

    /// One of the four special constants (nil / true / false / undef). Symbols
    /// and stack blocks share the `SPECIAL_TAG` low-3-bits space, so they are
    /// excluded here.
    pub inline fn isSpecial(self: Value) bool {
        return self.raw() & TAG_MASK == SPECIAL_TAG and !self.isSymbol() and !self.isStackBlock();
    }

    pub inline fn isHash(self: Value) bool {
        return self.isHeapObject() and self.header().bits.layout == .hash;
    }

    pub inline fn isArray(self: Value) bool {
        return self.isHeapObject() and self.header().bits.layout == .array;
    }

    pub inline fn isClass(self: Value) bool {
        return self.isHeapObject() and self.header().bits.layout == .class;
    }

    pub inline fn isModule(self: Value) bool {
        return self.isHeapObject() and self.header().bits.layout == .module;
    }

    pub inline fn isCref(self: Value) bool {
        return self.isHeapObject() and self.header().bits.layout == .cref;
    }

    pub inline fn isIClass(self: Value) bool {
        return self.isHeapObject() and self.header().bits.layout == .iclass;
    }

    /// A flonum or a boxed `RFloat`: what Ruby calls a `Float`.
    pub inline fn isFloat(self: Value) bool {
        return self.isFlonum() or (self.isHeapObject() and self.header().bits.layout == .float);
    }

    /// The double a Float holds, whichever form it is in.
    pub inline fn floatValue(self: Value) f64 {
        if (self.isFlonum()) return self.flonumToDouble();
        return self.cast(RFloat).value;
    }

    pub inline fn isBignum(self: Value) bool {
        return self.isHeapObject() and self.header().bits.layout == .bignum;
    }

    /// A Fixnum or a bignum: what Ruby calls an `Integer`.
    pub inline fn isInteger(self: Value) bool {
        return self.isFixnum() or self.isBignum();
    }

    pub inline fn isString(self: Value) bool {
        return self.isHeapObject() and self.header().bits.layout == .string;
    }

    pub inline fn isLayout(self: Value, layout: Layout) bool {
        return self.isHeapObject() and self.header().bits.layout == layout;
    }

    /// Which lattice `Atom` this value is, or null
    pub inline fn atomOf(self: Value) ?Atom {
        if (self.isFixnum()) return .fixnum;
        if (self.isFlonum()) return .flonum;
        if (self.isSymbol()) return .symbol;
        if (self.isNil()) return .nil;
        if (self.isTrue()) return .true_;
        if (self.isFalse()) return .false_;
        if (self.isStackBlock()) return .block;
        if (!self.isHeapObject()) return null;
        return switch (self.header().bits.layout) {
            .bignum => .bignum,
            .float => .heap_float,
            .string => .string,
            .array => .array,
            .hash => .hash,
            .class => .class,
            .module => .module,
            .object => .object,
            .exception => .exception,
            .data => .data,
            .io => .io,
            .cref => .cref,
            .block => .block,
            else => null,
        };
    }

    pub inline fn isData(self: Value) bool {
        return self.isHeapObject() and self.header().bits.layout == .data;
    }

    pub inline fn isIO(self: Value) bool {
        return self.isHeapObject() and self.header().bits.layout == .io;
    }

    pub inline fn isObject(self: Value) bool {
        return self.isHeapObject() and self.header().bits.layout == .object;
    }

    pub inline fn isMethod(self: Value) bool {
        return self.isHeapObject() and self.header().bits.layout == .method;
    }

    pub inline fn isMethodDef(self: Value) bool {
        return self.isHeapObject() and self.header().bits.layout == .method_def;
    }

    pub inline fn isBoundMethod(self: Value) bool {
        return self.isHeapObject() and self.header().bits.layout == .bound_method;
    }

    pub inline fn isNil(self: Value) bool {
        return self == Value.qnil;
    }

    pub inline fn isTrue(self: Value) bool {
        return self == Value.qtrue;
    }

    pub inline fn isFalse(self: Value) bool {
        return self == Value.qfalse;
    }

    pub inline fn isBoolean(self: Value) bool {
        return self.isTrue() || self.isFalse();
    }

    pub inline fn toBoolean(self: Value) bool {
        std.debug.assert(self.isBoolean());
        if (self.isTrue()) return true else return false;
    }

    pub inline fn isFakeClass(self: Value) bool {
        return self.isIClass() or self.cast(RClass).attached != Value.absent;
    }

    /// Recover the object header from any heap `Value`.
    pub inline fn header(self: Value) *ObjectHeader {
        std.debug.assert(self.isHeapObject());
        return self.cast(ObjectHeader);
    }

    pub inline fn isAbsent(self: Value) bool {
        return self.raw() == 0;
    }

    pub inline fn encodingIndex(self: Value) encoding.Enc {
        return self.header().bits.payload.string.encoding;
    }

    pub inline fn setEncodingIndex(self: Value, enc: encoding.Enc) void {
        std.debug.assert(!self.isFrozen());
        const p = &self.header().bits.payload.string;
        p.encoding = enc;
        p.coderange = .unknown;
    }

    pub inline fn cachedCoderange(self: Value) CodeRange {
        return self.header().bits.payload.string.coderange;
    }

    pub inline fn setCoderange(self: Value, cr: CodeRange) void {
        std.debug.assert(!self.isFrozen());
        self.header().bits.payload.string.coderange = cr;
    }

    /// The code range, scanning and caching on the first call
    pub fn coderange(self: Value) CodeRange {
        const cached = self.cachedCoderange();
        if (cached != .unknown) return cached;
        const cr = coderange_mod.scan(self.cast(RString).slice(), self.encodingIndex());
        self.setCoderange(cr);
        return cr;
    }

    pub fn asciiOnly(self: Value) bool {
        return self.coderange() == .seven_bit;
    }

    pub fn forceEncoding(self: Value, enc: encoding.Enc) void {
        if (self.encodingIndex() == enc) return;
        const keep = self.asciiOnly();
        self.setEncodingIndex(enc);
        if (keep) self.setCoderange(.seven_bit);
    }

    pub fn comparableTo(self: Value, other: Value) bool {
        if (self.cast(RString).byteLen() == 0 or other.cast(RString).byteLen() == 0) return true;
        const ia = self.encodingIndex();
        const ib = other.encodingIndex();
        if (ia == ib) return true;

        return self.coderange() == .seven_bit or other.coderange() == .seven_bit;
    }

    pub inline fn resolveIClass(self: Value) Value {
        return if (self.isIClass()) self.header().class else self;
    }

    /// The next *real* class up the chain, skipping iclasses
    pub inline fn superclassOf(self: Value) Value {
        var s = self.cast(RClass).getSuper();
        while (s.isIClass()) s = s.cast(RClass).getSuper();
        return s;
    }

    pub inline fn classOf(self: Value) Value {
        const cls = @atomicLoad(Value, &self.header().class, .acquire);
        std.debug.assert(cls.isHeapObject());
        return cls;
    }

    pub inline fn realClassOf(self: Value) Value {
        std.debug.assert(self.isHeapObject());
        var cls = self.classOf();
        while (cls.isHeapObject() and cls.isFakeClass()) cls = cls.cast(RClass).getSuper();
        return cls;
    }

    // ---- Fixnum ----

    pub const FIXNUM_MIN: i64 = std.math.minInt(i64) >> 1; // -2^62
    pub const FIXNUM_MAX: i64 = std.math.maxInt(i64) >> 1; //  2^62 - 1

    pub inline fn fixnumFits(i: i64) bool {
        return i >= FIXNUM_MIN and i <= FIXNUM_MAX;
    }

    /// Encode a 63-bit integer. Asserts it fits; callers that must handle
    /// overflow into a future Bignum should use `fromIntChecked`.
    pub inline fn fromInt(i: i64) Value {
        std.debug.assert(fixnumFits(i));
        const bits: u64 = @bitCast(i);
        return @fromBackingInt(@intCast((bits << 1) | FIXNUM_TAG));
    }

    pub inline fn fromIntChecked(i: i64) ?Value {
        if (!fixnumFits(i)) return null;
        return fromInt(i);
    }

    pub inline fn toInt(self: Value) i64 {
        std.debug.assert(self.isFixnum());
        // Arithmetic shift preserves sign.
        return @as(i64, @bitCast(self.raw())) >> 1;
    }

    /// The ivar read Ruby code sees; `readIvarInternal` skips the Ractor check.
    pub fn readIvar(self: Value, rt: *Runtime, name: SymbolId) runtime.Error!Value {
        const val = self.readIvarInternal(rt, name);
        return if (rt.ivarReadNeedsCheck(self, val)) rt.checkIvarRead(self, name, val) else val;
    }

    pub fn readIvarInternal(self: Value, rt: *const Runtime, name: SymbolId) Value {
        if (!self.isHeapObject()) return Value.qnil;
        const h = self.header();
        const word = h.shape();
        const index = rt.shared.shapes.indexOf(word.id, name) orelse
            return if (word.complex) h.complexGet(name) orelse Value.qnil else Value.qnil;
        return @atomicLoad(Value, &h.fieldsBase()[index], .monotonic);
    }

    pub fn ivarDefined(self: Value, rt: *const Runtime, name: SymbolId) bool {
        if (!self.isHeapObject()) return false;
        const h = self.header();
        const word = h.shape();
        if (word.complex) return h.complexGet(name) != null;
        return rt.shared.shapes.indexOf(word.id, name) != null;
    }

    pub fn cvarGet(self: Value, rt: *Runtime, name: SymbolId) runtime.Error!Value {
        std.debug.assert(self.isHeapObject());
        std.debug.assert(self.isClass() or self.isModule() or self.isIClass());

        var front: ?Value = null;
        var target: ?Value = null;
        var found_val: Value = Value.absent;

        var cur: Value = self;
        var is_first = true;
        while (cur.isHeapObject()) {
            const actual = cur.resolveIClass();
            if (actual.isHeapObject()) {
                if (actual.ivarDefined(rt, name)) {
                    if (front == null) {
                        front = actual;
                    }
                    target = actual;
                    found_val = actual.readIvarInternal(rt, name);
                }
            }
            if (is_first) {
                is_first = false;
                cur = cvarFrontKlass(cur);
            } else {
                cur = cur.cast(RClass).getSuper();
            }
        }

        if (target) |tgt| {
            if (front) |fr| {
                if (fr != tgt) {
                    var buf1: [128]u8 = undefined;
                    var buf2: [128]u8 = undefined;
                    return rt.raisef(
                        rt.eRuntimeError,
                        "class variable {s} of {s} is overtaken by {s}",
                        .{ rt.shared.symbols.nameOf(name), fr.cast(RClass).class2name(&buf1), tgt.cast(RClass).class2name(&buf2) },
                    );
                }
            }
            if (tgt.cast(RClass).owner != rt.ractor_id and !@import("ractor.zig").isShareable(rt, found_val)) {
                var buf: [128]u8 = undefined;
                return rt.raisef(rt.eRactorIsolationError, "can not read non-shareable class variable {s} of {s}, which was created by another Ractor", .{ rt.shared.symbols.nameOf(name), tgt.cast(RClass).class2name(&buf) });
            }
            return found_val;
        }

        var buf: [128]u8 = undefined;
        return rt.raisef(
            rt.eNameError,
            "uninitialized class variable {s} in {s}",
            .{ rt.shared.symbols.nameOf(name), self.resolveIClass().cast(RClass).class2name(&buf) },
        );
    }

    pub fn cvarSet(self: Value, rt: *Runtime, name: SymbolId, val: Value) runtime.Error!void {
        std.debug.assert(self.isHeapObject());
        std.debug.assert(self.isClass() or self.isModule() or self.isIClass());

        var front: ?Value = null;
        var target: ?Value = null;

        var cur: Value = self;
        var is_first = true;
        while (cur.isHeapObject()) {
            const actual = cur.resolveIClass();
            if (actual.isHeapObject()) {
                if (actual.ivarDefined(rt, name)) {
                    if (front == null) {
                        front = actual;
                    }
                    target = actual;
                }
            }
            if (is_first) {
                is_first = false;
                cur = cvarFrontKlass(cur);
            } else {
                cur = cur.cast(RClass).getSuper();
            }
        }

        if (target) |tgt| {
            if (front) |fr| {
                if (fr != tgt) {
                    var buf1: [128]u8 = undefined;
                    var buf2: [128]u8 = undefined;
                    return rt.raisef(
                        rt.eRuntimeError,
                        "class variable {s} of {s} is overtaken by {s}",
                        .{ rt.shared.symbols.nameOf(name), fr.cast(RClass).class2name(&buf1), tgt.cast(RClass).class2name(&buf2) },
                    );
                }
            }
            try rt.checkCvarOwner(tgt, name);
            return tgt.writeIvarInternal(rt, name, val);
        } else {
            const dest = cvarOwner(self);
            try rt.checkCvarOwner(dest, name);
            return dest.writeIvarInternal(rt, name, val);
        }
    }

    pub fn cvarDefined(self: Value, rt: *const Runtime, name: SymbolId) bool {
        if (!self.isHeapObject()) return false;
        if (!self.isClass() and !self.isModule() and !self.isIClass()) return false;

        var cur: Value = self;
        var is_first = true;
        while (cur.isHeapObject()) {
            const actual = cur.resolveIClass();
            if (actual.isHeapObject()) {
                if (actual.ivarDefined(rt, name)) {
                    return true;
                }
            }
            if (is_first) {
                is_first = false;
                cur = cvarFrontKlass(cur);
            } else {
                cur = cur.cast(RClass).getSuper();
            }
        }
        return false;
    }

    fn cvarFrontKlass(klass: Value) Value {
        if (klass.isHeapObject() and klass.isClass() and klass.cast(RClass).attached != Value.absent) {
            const attached = klass.cast(RClass).attached;
            if (attached.isClass() or attached.isModule()) {
                return attached;
            }
        }
        return if (klass.isHeapObject()) klass.cast(RClass).getSuper() else Value.qnil;
    }

    fn cvarOwner(v: Value) Value {
        var cur = v;
        while (cur.isHeapObject() and cur.isClass() and cur.cast(RClass).attached != Value.absent) {
            const att = cur.cast(RClass).attached;
            if (att.isClass() or att.isModule()) {
                cur = att;
            } else {
                cur = cur.cast(RClass).getSuper();
            }
        }
        return cur.resolveIClass();
    }

    /// The ivar write Ruby code sees. `writeIvarInternal` skips the Ractor check.
    pub fn writeIvar(self: Value, rt: *Runtime, name: SymbolId, val: Value) runtime.Error!void {
        if (!self.isFrozen() and isInstanceVarName(rt, name)) {
            if (self.isClass() or self.isModule()) {
                try rt.checkIvarOwner(self, name);
            } else if (object.isMarkedShareable(self)) {
                return rt.raisef(rt.eRactorIsolationError, "can't modify instance variables of a shareable {s}", .{rt.nameOfClassOf(self)});
            } else if ((self.isArray() or self.isHash()) and self.header().hasBoundType(rt)) {
                return rt.raisef(rt.eTypeError, "can't set instance variables on {s} bound with type arguments", .{rt.nameOfClassOf(self)});
            }
        }
        return self.writeIvarInternal(rt, name, val);
    }

    pub fn writeIvarInternal(self: Value, rt: *Runtime, name: SymbolId, val: Value) runtime.Error!void {
        if (self.isFrozen()) return rt.raiseFrozen(self);
        return self.writeIvarUnchecked(rt, name, val);
    }

    /// Like `writeIvarInternal`, without the frozen check — for hidden fields
    /// (like a `Binding`'s scope chain) that `freeze` does not lock.
    pub fn writeIvarUnchecked(self: Value, rt: *Runtime, name: SymbolId, val: Value) runtime.Error!void {
        const scope = rt.newScope();
        defer scope.release();
        const obj = scope.hold(ObjectHeader, self);
        const held = scope.holdRef(val);

        // Make sure we have fields to store IVs
        try obj.ptr().prepareFields(rt);

        // The tree allocates from `rt.mem`, not the object heap, so resolving the
        // name cannot move `obj` — only `ensureFields` below can.
        // The shape says where the ivar goes and what type it was declared with.
        const found = rt.shared.shapes.lookup(obj.ptr().shape().id, name);
        if (found.decl) |decl| try decl.checkWrite(rt, obj.get(), held.get());

        if (obj.ptr().shape().complex) return obj.ptr().complexSet(rt, name, held.get());

        var advance_to: ?ShapeId = null;
        var reached_cap = false;
        const index = found.slot orelse blk: {
            // A class's variations aren't counted against its own class.
            const cur = obj.get();
            const is_class = cur.isClass() or cur.isModule() or cur.isIClass();
            const cls = rt.realClassOf(cur);
            const count = if (!is_class and cls.isHeapObject()) &cls.cast(RClass).variation_count else null;
            const allow = if (count) |c| @atomicLoad(u8, c, .monotonic) < shape.max_variations else true;
            const next = try rt.shared.shapes.transitionCapped(rt.mem, obj.ptr().shape().id, name, found.decl, allow) orelse {
                try obj.ptr().goComplex(rt);
                return obj.ptr().complexSet(rt, name, held.get());
            };
            if (next.variation) if (count) |c| {
                reached_cap = @atomicRmw(u8, c, .Add, 1, .monotonic) + 1 == shape.max_variations;
            };
            advance_to = next.id;
            break :blk rt.shared.shapes.at(next.id).fieldCount() - 1;
        };

        try object.ensureFields(rt, obj, index);
        rt.heap.publishRef(obj.ptr().fieldsOwner(), &obj.ptr().fieldsBase()[index], held.get());

        // Read fresh and assign only the id: `layout` may have changed under us in
        // `ensureFields`, and `capacity` was never ours to write. An overwrite of a
        // name the object already had transitions nothing and so touches no bits.
        if (advance_to) |id| {
            var word = obj.ptr().shape();
            word.id = id;
            obj.ptr().setShape(word);
        }
        if (reached_cap) try rt.warnShapeVariations(rt.realClassOf(obj.get()));
    }

    /// `@x`, not a cvar (stored as an ivar named `@@x`) or a hidden field.
    pub fn isInstanceVarName(rt: *const Runtime, name: SymbolId) bool {
        const s = rt.shared.symbols.nameOf(name);
        return s.len > 1 and s[0] == '@' and s[1] != '@';
    }

    pub fn isFrozen(v: Value) bool {
        return !v.isHeapObject() or v.header().shape().frozen;
    }

    /// Sets the bit only; `object.freeze` also reserves `object_id`'s field.
    pub fn freeze(v: Value) void {
        if (!v.isHeapObject()) return;
        if (v.isString()) _ = v.coderange();
        var cur = v;
        while (true) {
            var word = cur.header().shape();
            word.frozen = true;
            cur.header().setShape(word);
            const cls = @atomicLoad(Value, &cur.header().class, .acquire);
            if (!cls.isHeapObject() or !cls.isClass() or cls.cast(RClass).attached != cur or cls.isFrozen()) break;
            cur = cls;
        }
    }

    // ---- Flonum (immediate Float) ----
    //
    // Ported from CRuby's `rb_float_new_inline` / `rb_float_flonum_value`
    // (internal/numeric.h). Only doubles whose exponent falls in a middle band
    // fit as an immediate; the rest (and `-0.0`) return null so the caller boxes
    // them. `+0.0` has a dedicated encoding because its bits are all zero.

    /// The `+0.0` flonum. Its natural rotation would be `0`, which collides with
    /// `absent`, so CRuby hands it this reserved word instead.
    const FLONUM_ZERO: u64 = 0x8000_0000_0000_0002;

    /// Encode `d` as an immediate flonum, or null if it must be heap-boxed.
    pub inline fn flonumFromDouble(d: f64) ?Value {
        const v: u64 = @bitCast(d);
        // Bits 62..60 — the top three exponent bits. In range when they are
        // `011` or `100` (i.e. `bits - 3` is 0 or 1), excluding the one aliasing
        // bit pattern CRuby carves out.
        const bits: i32 = @intCast((v >> 60) & 0x7);
        if (v != 0x3000_0000_0000_0000 and ((bits - 3) & ~@as(i32, 0x01)) == 0) {
            return @fromBackingInt(@intCast((std.math.rotl(u64, v, 3) & ~@as(u64, 0x01)) | FLONUM_TAG));
        } else if (v == 0) {
            return @fromBackingInt(@intCast(FLONUM_ZERO)); // +0.0
        }
        return null;
    }

    pub inline fn flonumToDouble(self: Value) f64 {
        std.debug.assert(self.isFlonum());
        const v = self.raw();
        if (v != FLONUM_ZERO) {
            const b63 = v >> 63;
            const rot = std.math.rotr(u64, (2 - b63) | (v & ~@as(u64, 0x03)), 3);
            return @bitCast(rot);
        }
        return 0.0;
    }

    // ---- Symbol ----

    pub inline fn fromSymbolId(id: SymbolId) Value {
        return @fromBackingInt(@intCast((@as(u64, @backingInt(id)) << SPECIAL_SHIFT) | SYMBOL_TAG));
    }

    pub inline fn toSymbolId(self: Value) SymbolId {
        std.debug.assert(self.isSymbol());
        return @fromBackingInt(@intCast(@as(u32, @intCast(self.raw() >> SPECIAL_SHIFT))));
    }

    // packed call info (CRuby's embedded `ci`)

    pub const PACKED_CI_TAG: u64 = 0x2c;

    pub inline fn isPackedCallInfo(self: Value) bool {
        return self.raw() & SYMBOL_MASK == PACKED_CI_TAG;
    }

    pub inline fn fromCallInfoBits(bits: u56) Value {
        return @fromBackingInt(@intCast((@as(u64, bits) << SPECIAL_SHIFT) | PACKED_CI_TAG));
    }

    pub inline fn toCallInfoBits(self: Value) u56 {
        std.debug.assert(self.isPackedCallInfo());
        return @intCast(self.raw() >> SPECIAL_SHIFT);
    }

    // ---- booleans / nil ----

    pub inline fn fromBool(b: bool) Value {
        return if (b) .qtrue else .qfalse;
    }

    /// Ruby truthiness: only `false` (0x04) and `nil` (0x24) are falsy. Because
    /// those two constants differ only in bit 5, this is a single mask-and-compare.
    pub inline fn isTruthy(self: Value) bool {
        return (self.raw() & ~@as(u64, 0x20)) != @backingInt(Value.qfalse);
    }

    // ---- heap pointers ----

    /// Wrap an object pointer. The tag is 0, so the pointer is stored verbatim
    /// — no masking in or out. That is what keeps both the single-test dispatch
    /// and MMTk slot loads free of any untag step. Pointer must be >= 8-byte
    /// aligned (MMTk's default minimum alignment satisfies this).
    pub inline fn fromHeapPtr(ptr: *anyopaque) Value {
        const word = @intFromPtr(ptr);
        std.debug.assert(word & TAG_MASK == 0);
        std.debug.assert(word != 0);
        return @fromBackingInt(@intCast(word));
    }

    pub inline fn asHeapPtr(self: Value) *anyopaque {
        std.debug.assert(self.isHeapObject());
        return @ptrFromInt(self.raw());
    }

    /// View this heap `Value` as a pointer to a concrete object type: `v.cast(RClass)`.
    pub inline fn cast(self: Value, comptime T: type) *T {
        return @ptrCast(@alignCast(self.asHeapPtr()));
    }
};

// ---- tests ----

const testing = std.testing;

test "special constants are immediates, not heap objects" {
    for ([_]Value{ .qnil, .qtrue, .qfalse, .qundef }) |v| {
        try testing.expect(!v.isHeapObject());
        try testing.expect(!v.isFixnum());
        try testing.expect(v.isSpecial());
    }
}

test "absent (0) is the null sentinel, distinct from every constant" {
    try testing.expect(Value.absent.isAbsent());
    try testing.expect(!Value.absent.isHeapObject()); // excluded despite tag 0
    try testing.expect(!Value.absent.isSpecial());
    try testing.expect(Value.absent != Value.qnil);
    try testing.expect(Value.absent != Value.qundef);
}

test "symbols are immediates carrying an id, and only that id" {
    // 0 included: the smallest id must still be distinguishable from `absent`, whose
    // payload is also zero — the tag is the only thing separating them.
    for ([_]u32{ 0, 1, 42, std.math.maxInt(u32) }) |raw_id| {
        const id: SymbolId = @fromBackingInt(@intCast(raw_id));
        const sym = Value.fromSymbolId(id);

        try testing.expect(sym.isSymbol());
        try testing.expectEqual(id, sym.toSymbolId());

        // Nothing that scans or dispatches on a word may mistake it for anything else.
        try testing.expect(!sym.isHeapObject());
        try testing.expect(!sym.isFixnum());
        try testing.expect(!sym.isSpecial());
        try testing.expect(!sym.isAbsent());
        try testing.expect(sym.isTruthy());
    }

    // Equality is word equality, which is what lets `==` and `hash` work on symbols
    // with no symbol-specific code at all.
    const a: SymbolId = @fromBackingInt(@intCast(7));
    const b: SymbolId = @fromBackingInt(@intCast(8));
    try testing.expectEqual(Value.fromSymbolId(a), Value.fromSymbolId(a));
    try testing.expect(Value.fromSymbolId(a) != Value.fromSymbolId(b));
}

test "qundef is a repeating byte so memset produces it" {
    var slots: [4]Value = undefined;
    @memset(std.mem.sliceAsBytes(slots[0..]), Value.undef_fill_byte);
    for (slots) |v| try testing.expectEqual(Value.qundef, v);
}

test "truthiness: only nil and false are falsy" {
    try testing.expect(!Value.qnil.isTruthy());
    try testing.expect(!Value.qfalse.isTruthy());
    try testing.expect(Value.qtrue.isTruthy());
    try testing.expect(Value.fromInt(0).isTruthy()); // 0 is truthy in Ruby
    try testing.expect(Value.fromInt(-1).isTruthy());
}

test "fixnum round-trips across the 63-bit range" {
    const cases = [_]i64{ 0, 1, -1, 2, -2, 42, -42, Value.FIXNUM_MAX, Value.FIXNUM_MIN };
    for (cases) |i| {
        const v = Value.fromInt(i);
        try testing.expect(v.isFixnum());
        try testing.expect(!v.isHeapObject());
        try testing.expectEqual(i, v.toInt());
    }
}

test "fromIntChecked rejects values outside fixnum range" {
    try testing.expect(Value.fromIntChecked(Value.FIXNUM_MAX) != null);
    try testing.expect(Value.fromIntChecked(Value.FIXNUM_MIN) != null);
    try testing.expect(Value.fromIntChecked(Value.FIXNUM_MAX + 1) == null);
    try testing.expect(Value.fromIntChecked(Value.FIXNUM_MIN - 1) == null);
}

test "flonum round-trips representable doubles as immediates" {
    const cases = [_]f64{ 0.0, 1.0, -1.0, 0.5, 2.0, -2.5, 3.14, 100.0, -100.0, 1.0e10, 1.0e-10 };
    for (cases) |d| {
        const v = Value.flonumFromDouble(d) orelse {
            std.debug.print("expected {d} to be an immediate flonum\n", .{d});
            return error.TestExpectedEqual;
        };
        try testing.expect(v.isFlonum());
        // A flonum is not any other immediate, and not a heap object.
        try testing.expect(!v.isHeapObject());
        try testing.expect(!v.isFixnum());
        try testing.expect(!v.isSymbol());
        try testing.expect(!v.isSpecial());
        try testing.expect(v.isTruthy()); // every Float, including 0.0, is truthy
        try testing.expectEqual(d, v.flonumToDouble());
    }
}

test "flonum boxes out-of-band magnitudes" {
    // Very large / very small exponents fall outside the immediate band.
    try testing.expect(Value.flonumFromDouble(1.0e300) == null);
    try testing.expect(Value.flonumFromDouble(1.0e-300) == null);
    // -0.0 is deliberately boxed (only +0.0 gets the immediate encoding).
    try testing.expect(Value.flonumFromDouble(-0.0) == null);
}

test "heap pointers store verbatim and classify with one test" {
    var obj: u64 align(8) = 0xdead;
    const v = Value.fromHeapPtr(&obj);
    try testing.expect(v.isHeapObject());
    try testing.expect(!v.isFixnum());
    try testing.expect(!v.isSpecial());
    try testing.expectEqual(@as(*anyopaque, @ptrCast(&obj)), v.asHeapPtr());
    // No tag bits were added: the raw word is exactly the pointer.
    try testing.expectEqual(@intFromPtr(&obj), v.raw());
}

test "atomOf classifies immediates, which have no Layout" {
    // A `guardtype` on any of these is exactly what a `guardlayout` could not
    // express: none of them has an object header to read a layout out of.
    try std.testing.expectEqual(Atom.fixnum, Value.fromInt(7).atomOf());
    try std.testing.expectEqual(Atom.nil, Value.qnil.atomOf());
    try std.testing.expectEqual(Atom.true_, Value.qtrue.atomOf());
    try std.testing.expectEqual(Atom.false_, Value.qfalse.atomOf());

    // `undef` is not a Ruby value and has no atom, so a guard on it fails
    // rather than passing by accident.
    try std.testing.expectEqual(null, Value.qundef.atomOf());
}

test "stack_block: value tag is disjoint from heap objects and all immediates" {
    var dummy: [4]u64 align(16) = .{ 0, 0, 0, 0 };
    const v = Value.fromStackBlock(&dummy);

    try testing.expect(v.isStackBlock());
    try testing.expect(v.isBlock());
    try testing.expect(!v.isHeapObject());
    try testing.expect(!v.isSpecial());
    try testing.expect(v.isTruthy());
    try testing.expect(!v.isFixnum());
    try testing.expect(!v.isFlonum());
    try testing.expect(!v.isSymbol());
    try testing.expect(!v.isNil());
    try testing.expect(!v.isLayout(.block));
    try testing.expectEqual(Atom.block, v.atomOf());
    try testing.expectEqual(@as(*[4]u64, &dummy), v.blockPtr([4]u64));
    try testing.expect(v == v);
    try testing.expect(v != Value.qnil);

    // Special constants and symbols must never misclassify as stack blocks.
    for ([_]Value{ Value.qfalse, Value.qtrue, Value.qnil, Value.qundef, Value.absent, Value.fromInt(0), Value.fromInt(4), Value.fromSymbolId(@enumFromInt(1)) }) |other| {
        try testing.expect(!other.isStackBlock());
        try testing.expect(!other.isBlock());
    }
}
