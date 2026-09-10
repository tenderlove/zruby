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

const interp = @import("backends/vm/interpreter.zig");
const VM = interp.VM;

// For the switches below only, and deliberately not re-exported: callers reach each
// type through its own file, the way `hash.RHash` already does.
const RString = @import("string.zig").RString;
const io = @import("io.zig");
const RIO = io.RIO;
const RRegexp = @import("regexp.zig").RRegexp;
const RMatchData = @import("regexp.zig").RMatchData;
const RClass = class.RClass;
const RArray = @import("array.zig").RArray;
const RRange = @import("range.zig").RRange;
const ArrayBuffer = @import("array.zig").ArrayBuffer;
const RMethod = @import("method.zig").RMethod;
const RMethodDef = @import("method.zig").RMethodDef;
const RMethodObj = @import("method.zig").RMethodObj;
const RCRef = @import("method.zig").RCRef;
const RBlock = @import("method.zig").RBlock;
const RISeq = @import("iseq.zig").RISeq;
const RCallInfo = @import("iseq.zig").RCallInfo;
const RException = @import("exception.zig").RException;
const RData = @import("data.zig").RData;
const ShapeWord = @import("shape.zig").ShapeWord;
const ShapeId = @import("shape.zig").ShapeId;
const FieldLayout = @import("shape.zig").FieldLayout;
const RThread = @import("thread.zig").RThread;

pub const Layout = enum(u8) {
    string,
    array,
    array_buffer,
    class,
    module,
    const_table,
    hash,
    set,
    st_hash,
    method,
    method_def,
    bound_method,
    iseq,
    call_info,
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
    // bignum, ... (later)
};

pub const ObjectHeader = extern struct {
    /// Everything that fits in a word and is not a reference.
    bits: Bits,

    class: Value = Value.absent,

    pub const Bits = packed struct(u64) {
        layout: Layout,
        /// Bit 0 `hash_from_address`, bit 1 `has_hash_field` — see `identityHash`.
        flags: u8 = 0,
        payload: Payload = .{ .raw = 0 },
        shape: ShapeWord = .{ .id = .root, .layout = .side_table },
    };

    pub const Payload = packed union {
        raw: u16,
        string: packed struct(u16) { encoding: u8, coderange: CodeRange = .unknown, _rest: u6 = 0 },
        fields: packed struct(u16) { cap: u8, _rest: u8 = 0 },
        /// `enc` is what the compiled pattern was built for, which `prepare` can
        /// change; the source string keeps the literal's own encoding.
        regexp: packed struct(u16) { options: u8, enc: u8 },
    };

    comptime {
        std.debug.assert(@bitOffsetOf(Bits, "shape") == 32);
    }

    pub fn setClass(self: *ObjectHeader, heap: *Heap, klass: Value) void {
        heap.writeRef(Value.fromHeapPtr(self), &self.class, klass);
    }

    pub fn shape(self: *const ObjectHeader) ShapeWord {
        return self.bits.shape;
    }

    pub fn setShape(self: *ObjectHeader, word: ShapeWord) void {
        self.bits.shape = word;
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
            .spilled => self.fieldSlots()[0],
            .side_table => unreachable,
        };
    }

    pub fn fieldsBase(self: *ObjectHeader) []Value {
        return switch (self.shape().layout) {
            .embedded => self.fieldSlots(),
            .spilled => self.fieldSlots()[0].cast(RFields).slots(),
            .side_table => unreachable,
        };
    }
};

pub const RFields = struct {
    header: ObjectHeader,

    pub fn init(mem: *Heap, cap: u8) !Value {
        const words = try mem.allocCell(RFields.cellSize(cap));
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

    pub fn init(mem: *Heap, klass: Value) !Value {
        return initCapacity(mem, min_capacity, klass);
    }

    /// `cap` is a hint about how many ivars this object will take, clamped up to
    /// `min_capacity`. `Runtime.ivarEstimateOf` is where the hint comes from for
    /// `Class#new`
    pub fn initCapacity(mem: *Heap, cap: u8, klass: Value) !Value {
        const scope = mem.scope();
        defer scope.release();
        const cls = scope.holdRef(klass);

        const room = @max(cap, min_capacity);
        const words = try mem.allocCell(RObject.cellSize(room));
        const obj: *RObject = @ptrCast(words.ptr);
        obj.* = .{ .header = .{ .bits = .{
            .layout = .object,
            .shape = .{ .id = .root, .layout = .embedded, .capacity = room },
        }, .class = cls.get() } };
        @memset(obj.slots(), Value.qundef);
        return Value.fromHeapPtr(obj);
    }

    fn objectAlloc(rt: *Runtime, klass: Value) Error!Value {
        const size = klass.cast(RClass).size_estimate;
        return RObject.initCapacity(&rt.heap, @intCast(size), klass);
    }

    /// `Object#class`: the receiver's class. Universal, so it is defined on `Object`.
    fn objClass(rt: *Runtime, recv: Value) Error!Value {
        return rt.realClassOf(recv);
    }

    /// `Object#is_a?`, and `#kind_of?`
    fn objIsA(rt: *Runtime, recv: Value, other: Value) Error!Value {
        return kindOf(rt, recv, other);
    }

    fn objInitialize(_: *Runtime, _: Value) Error!Value {
        return Value.qnil;
    }

    fn objEqual(_: *Runtime, l: Value, r: Value) Error!Value {
        return if (l == r) Value.qtrue else Value.qfalse;
    }

    fn objHash(_: *Runtime, recv: Value) Error!Value {
        const h = if (recv.isHeapObject()) identityHash(recv) else mix64(recv.raw());
        return hashToFixnum(h);
    }

    fn objFrozenP(_: *Runtime, recv: Value) Error!Value {
        return if (recv.isFrozen()) Value.qtrue else Value.qfalse;
    }

    fn objFreeze(_: *Runtime, recv: Value) Error!Value {
        recv.freeze();
        return recv;
    }

    /// `respond_to?(name)`
    pub fn objRespondTo(rt: *Runtime, recv: Value, name: Value) Error!Value {
        const id = if (name.isSymbol())
            name.toSymbolId()
        else if (name.isString())
            try rt.intern(name.cast(RString).slice())
        else
            return rt.raisef(rt.eTypeError, "{s} is not a symbol nor a string", .{rt.nameOfClassOf(name)});
        return if (rt.findMethod(recv, id) != null) Value.qtrue else Value.qfalse;
    }

    pub fn objInstanceVariableSet(rt: *Runtime, recv: Value, name: Value, value: Value) Error!Value {
        const id = if (name.isSymbol())
            name.toSymbolId()
        else if (name.isString())
            try rt.intern(name.cast(RString).slice())
        else
            return rt.raisef(rt.eTypeError, "{s} is not a symbol nor a string", .{rt.nameOfClassOf(name)});

        try rt.ivarSet(recv, id, value);
        return value;
    }

    pub fn objSend(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        if (args.len == 0) return rt.raiseArityAtLeast(args.len, 1);
        const scope = rt.heap.scope();
        defer scope.release();
        // A String name interns, which allocates and can move the receiver. The
        // remaining arguments live in `regs`, which the collector updates in place.
        const obj = scope.holdRef(recv);
        const id = try rt.nameArgToId(args[0]);
        const blk = if (rt.vm) |vm| vm.block() else Value.qnil;
        return rt.dispatchWithBlock(id, obj.get(), args[1..], blk);
    }

    pub fn objInstanceVariableGet(rt: *Runtime, recv: Value, name: Value) Error!Value {
        const id = if (name.isSymbol())
            name.toSymbolId()
        else if (name.isString())
            try rt.intern(name.cast(RString).slice())
        else
            return rt.raisef(rt.eTypeError, "{s} is not a symbol nor a string", .{rt.nameOfClassOf(name)});

        return rt.ivarGet(recv, id);
    }

    pub fn initialize(rt: *Runtime) !void {
        try rt.defineMethod(rt.mKernel, "class", objClass);
        try rt.defineMethod(rt.mKernel, "hash", objHash);
        try rt.defineMethod(rt.mKernel, "eql?", objEqual);
        try rt.defineMethod(rt.mKernel, "is_a?", objIsA);
        try rt.defineMethod(rt.mKernel, "kind_of?", objIsA);
        try rt.defineMethod(rt.mKernel, "frozen?", objFrozenP);
        try rt.defineMethod(rt.mKernel, "freeze", objFreeze);
        try rt.defineMethod(rt.mKernel, "respond_to?", objRespondTo);
        try rt.defineMethod(rt.mKernel, "instance_variable_set", objInstanceVariableSet);
        try rt.defineMethod(rt.mKernel, "instance_variable_get", objInstanceVariableGet);
        try rt.defineMethod(rt.mKernel, "send", objSend);
        try rt.defineFrameSpecialMethod(rt.mKernel, "block_given?", .block_given, 0);
        try rt.defineMethod(rt.cBasicObject, "initialize", objInitialize);
        try rt.exportMethod(rt.cBasicObject, rt.id_initialize, .private);
        try rt.defineMethod(rt.cBasicObject, "==", objEqual);
        try rt.defineMethod(rt.cBasicObject, "equal?", objEqual);
        try rt.defineMethod(rt.cBasicObject, "__send__", objSend);
        try rt.defineAllocFunc(rt.cBasicObject, objectAlloc);
    }
};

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
    bits.flags |= hash_from_address;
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

pub fn stringHash(bytes: []const u8) u64 {
    return SipHash13.toInt(bytes, &hash_salt);
}

/// Narrow a 64-bit hash to something `Value.fromInt` accepts, preserving sign —
/// CRuby's `any_hash` (hash.c). Ruby's `hash` has to answer with an Integer, and a
/// Fixnum is two bits short of a `u64`. Shared with the eventual `any_hash` port.
pub fn hashToFixnum(h: u64) Value {
    const signed: i64 = @bitCast(h);
    return Value.fromInt(if (signed > 0) signed & Value.FIXNUM_MAX else signed | Value.FIXNUM_MIN);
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
        .string => RString.cellSize(v.cast(RString).len),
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
        .data => @sizeOf(RData),
        .io => @sizeOf(RIO),
        .thread => @sizeOf(RThread),
        .regexp => @sizeOf(RRegexp),
        .match_data => RMatchData.cellSize(v.cast(RMatchData).num_regs),
        // Variable-length like the buffers above: header + inline constant entries.
        // The type is private to `class.zig`, so the size comes from there.
        .const_table => class.constTableCellSize(v),
        .iseq => RISeq.cellSize(
            v.cast(RISeq).insn_len,
            v.cast(RISeq).catch_len,
            v.cast(RISeq).sym_len,
            v.cast(RISeq).origin_len,
            v.cast(RISeq).node_len,
        ),
        .call_info => RCallInfo.cellSize(v.cast(RCallInfo).kw_len),
        // The hash handle is fixed-size; its entries/bins live in the store below.
        .hash => @sizeOf(hash.RHash),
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
    const header = v.header();
    if (header.class.isHeapObject()) visit(ctx, &header.class);

    switch (header.bits.layout) {
        .string => {}, // raw bytes — nothing to trace
        .io => {}, // just an fd — no Ruby references
        // The pattern source; the compiled `regex_t` is malloc'd, not a cell.
        .regexp => {
            const re = v.cast(RRegexp);
            if (re.src.isHeapObject()) visit(ctx, &re.src);
        },
        // Both fields are cells; the group offsets are plain ints inline.
        .match_data => {
            const md = v.cast(RMatchData);
            if (md.str.isHeapObject()) visit(ctx, &md.str);
            if (md.regexp.isHeapObject()) visit(ctx, &md.regexp);
        },
        .data => RData.forEachReference(v, ctx, visit),
        // Message and path are `String` or nil; the backtrace is an `ArrayBuffer`.
        .exception => {
            const exc = v.cast(RException);
            if (exc.message.isHeapObject()) visit(ctx, &exc.message);
            if (exc.path.isHeapObject()) visit(ctx, &exc.path);
            if (exc.backtrace.isHeapObject()) visit(ctx, &exc.backtrace);
        },
        .class, .module, .iclass => {
            const cls = v.cast(RClass);
            if (cls.super.isHeapObject()) visit(ctx, &cls.super);
            if (cls.classpath.isHeapObject()) visit(ctx, &cls.classpath);
            // The constant table keeps its values alive: a class holds its constants,
            // so tracing here is why a class-only constant is not swept.
            if (cls.constants.isHeapObject()) visit(ctx, &cls.constants);
            // The method table keeps its methods (and, later, their bytecode) alive.
            if (cls.method_table.isHeapObject()) visit(ctx, &cls.method_table);
            if (cls.attached.isHeapObject()) visit(ctx, &cls.attached);
            if (cls.fields.isHeapObject()) visit(ctx, &cls.fields);
        },
        .thread => {
            const th = v.cast(RThread);
            if (th.fields.isHeapObject()) visit(ctx, &th.fields);
        },
        // Each entry's value is a reference; the names are `SymbolId`s, not objects.
        // `class.zig` owns the entry layout and walks it.
        .const_table => class.constTableForEachRef(v, ctx, visit),
        .array => {
            // The single reference an array holds is its buffer. The elements
            // live in — and are scanned by — that buffer, reached when the
            // collector traces it. Handed out as a `*Value` slot so a moving
            // collector can repoint it after relocating the buffer.
            visit(ctx, &v.cast(RArray).buf);
        },
        .range => {
            visit(ctx, &v.cast(RRange).begin);
            visit(ctx, &v.cast(RRange).end);
        },
        .array_buffer => {
            for (v.cast(ArrayBuffer).slice()) |*slot| {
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
        // Besides its class, a hash references its table and its default value. The
        // entries are scanned when the collector traces the table.
        // A set's handle cell has the same shape, so `RHash` reads the same two slots.
        .hash, .set => {
            const h = v.cast(hash.RHash);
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
            if (m.def.isHeapObject()) visit(ctx, &m.def);
            if (m.owner.isHeapObject()) visit(ctx, &m.owner);
        },
        .method_def => switch (v.cast(RMethodDef).kind) {
            .iseq => {
                const d = v.cast(RMethodDef);
                if (d.code.iseq.isHeapObject()) visit(ctx, &d.code.iseq);
                if (d.cref.isHeapObject()) visit(ctx, &d.cref);
            },
            // A code address, or no body at all; none has a cref.
            .native, .block_given, .block_call, .zsuper => {},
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
        },
        .block => {
            const blk = v.cast(RBlock);
            if (blk.iseq.isHeapObject()) visit(ctx, &blk.iseq);
            if (blk.cref.isHeapObject()) visit(ctx, &blk.cref);
            if (blk.self.isHeapObject()) visit(ctx, &blk.self);
            if (blk.block.isHeapObject()) visit(ctx, &blk.block);
            if (blk.ep.isHeapObject()) visit(ctx, &blk.ep);
        },
        .iseq => {
            const iseq = v.cast(RISeq);
            if (iseq.consts.isHeapObject()) visit(ctx, &iseq.consts);
            if (iseq.children.isHeapObject()) visit(ctx, &iseq.children);
            if (iseq.call_infos.isHeapObject()) visit(ctx, &iseq.call_infos);
            if (iseq.kw_names.isHeapObject()) visit(ctx, &iseq.kw_names);
        },
        .call_info => {},
    }
}

/// `Primitive.rb_reachable_objects_from(obj)` -> what the tracer visits from `obj`,
/// class first, duplicates dropped; `nil` for an immediate. Two passes because
/// allocating mid-walk would move `obj` and stale the slots the visitor is handed.
pub fn primReachableObjectsFrom(rt: *Runtime, args: []const Value) Error!Value {
    if (!args[0].isHeapObject()) return Value.qnil;

    const scope = rt.heap.scope();
    defer scope.release();
    const obj = scope.holdRef(args[0]);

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
            for (c.arr.buf.cast(ArrayBuffer).slice()) |v| {
                if (v == slot.*) return;
            }
            c.arr.pushPresized(c.heap, slot.*);
        }
    };

    const out = scope.hold(RArray, try RArray.init(&rt.heap, count, rt.cArray));
    var refs: Collect = .{ .heap = &rt.heap, .arr = out.ptr() };
    forEachReference(obj.get(), &refs, Collect.f);
    return out.get();
}

pub fn finalize(v: Value) void {
    switch (v.header().bits.layout) {
        .string, .array, .range, .array_buffer, .class, .module, .iclass, .const_table, .hash, .set, .st_hash, .method, .method_def, .bound_method, .iseq, .call_info, .cref, .block, .object, .fields, .exception, .match_data, .thread => {},
        .io => io.finalizeIO(v),
        .regexp => RRegexp.finalize(v),
        .data => RData.runFree(v),
    }
}

const testing = std.testing;

test "layout and class are independent: a String subclass still sizes and scans as a string" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    // The shape `class MyString < String` produces, hand-built because nothing
    // compiles a class definition yet: `layout = .string`, but a class of its own.
    // This is the case the design exists for — the collector must answer from
    // `bits.layout` alone and never consult `class`.
    const string_class = try RClass.init(&heap, Value.qnil, Value.absent, Value.absent);
    const my_string = try RClass.init(&heap, Value.qnil, string_class, Value.absent);
    const v = try RString.init(&heap, "hello", my_string);

    try testing.expectEqual(RString.cellSize("hello".len), sizeOf(v));
    try testing.expectEqualStrings("hello", v.cast(RString).slice());
    try testing.expectEqual(my_string, v.header().class);
    try testing.expectEqual(string_class, my_string.cast(RClass).super);

    // The one reference a string has is its class, and it is the subclass now — so
    // an anonymous class stays alive through its instances. That is the whole
    // reason this is a reference and not an index into a class table.
    var seen: ?Value = null;
    forEachReference(v, &seen, struct {
        fn f(s: *?Value, slot: *Value) void {
            testing.expect(s.* == null) catch unreachable; // exactly one
            s.* = slot.*;
        }
    }.f);
    try testing.expectEqual(my_string, seen.?);
}

test "a method entry reports its body and its owner; the body reports its code" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const owner = try RClass.init(&heap, Value.qnil, Value.absent, Value.absent);
    const cref = try RCRef.init(&heap, owner, Value.qnil, .public);
    // A fake ISeq stands in for real bytecode: nothing here runs the method, and the
    // tracer answers from `bits.layout` alone, so a class is a reference like any other.
    const iseq = try RClass.init(&heap, Value.qnil, Value.absent, Value.absent);
    const def = try RMethodDef.initISeq(&heap, iseq, cref, @fromBackingInt(0));
    const entry = try RMethod.init(&heap, def, owner, @fromBackingInt(0), .public, false);

    var seen: [4]Value = @splat(Value.absent);
    var count: usize = 0;
    var ctx = .{ .seen = &seen, .count = &count };
    const walk = struct {
        fn f(c: *@TypeOf(ctx), slot: *Value) void {
            c.seen[c.count.*] = slot.*;
            c.count.* += 1;
        }
    }.f;

    // Two, and no `header.class`: entries and defs are classless, like a cref.
    forEachReference(entry, &ctx, walk);
    try testing.expectEqual(2, count);
    try testing.expectEqual(def, seen[0]);
    // The slot a `Method` object depends on: unreported, `Method#owner` would answer
    // from a swept class.
    try testing.expectEqual(owner, seen[1]);

    count = 0;
    forEachReference(def, &ctx, walk);
    try testing.expectEqual(2, count);
    // The only thing keeping a method's bytecode alive once the program that defined
    // it has returned.
    try testing.expectEqual(iseq, seen[0]);
    try testing.expectEqual(cref, seen[1]);

    // The point of the switch above: a native body's `code` would pass
    // `isHeapObject` about half the time and be followed.
    const native = try RMethodDef.initNative(&heap, @intFromPtr(&gc), 1, @fromBackingInt(0));
    count = 0;
    forEachReference(native, &ctx, walk);
    try testing.expectEqual(0, count);

    const zsuper = try RMethodDef.initZSuper(&heap, @fromBackingInt(0));
    count = 0;
    forEachReference(zsuper, &ctx, walk);
    try testing.expectEqual(0, count);

    try testing.expectEqual(@sizeOf(RMethodDef), sizeOf(zsuper));
    try testing.expectEqual(@sizeOf(u64), @sizeOf(RMethodDef.Code));
}

test "a bound method reports its receiver, class, owner, and entry" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const cls = try RClass.init(&heap, Value.qnil, Value.absent, Value.absent);
    const owner = try RClass.init(&heap, Value.qnil, Value.absent, Value.absent);
    const def = try RMethodDef.initNative(&heap, @intFromPtr(&gc), 0, @fromBackingInt(0));
    const entry = try RMethod.init(&heap, def, owner, @fromBackingInt(0), .public, false);
    const recv = try RObject.init(&heap, cls);
    const m = try RMethodObj.init(&heap, cls, recv, cls, owner, entry);

    var seen: [8]Value = @splat(Value.absent);
    var count: usize = 0;
    var ctx = .{ .seen = &seen, .count = &count };
    const walk = struct {
        fn f(c: *@TypeOf(ctx), slot: *Value) void {
            c.seen[c.count.*] = slot.*;
            c.count.* += 1;
        }
    }.f;

    forEachReference(m, &ctx, walk);
    try testing.expectEqual(5, count);
    // `header.class` first, then the four fields.
    try testing.expectEqual(cls, seen[0]);
    try testing.expectEqual(recv, seen[1]);
    try testing.expectEqual(cls, seen[2]);
    try testing.expectEqual(owner, seen[3]);
    // Unreported, a live `Method` has its def and bytecode swept from under it.
    try testing.expectEqual(entry, seen[4]);

    try testing.expectEqual(@sizeOf(RMethodObj), sizeOf(m));
}

test "a cref reports the class it names and the scope outside it" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const outer_class = try RClass.init(&heap, Value.qnil, Value.absent, Value.absent);
    const outer = try RCRef.init(&heap, outer_class, Value.qnil, .public);
    const inner_class = try RClass.init(&heap, Value.qnil, Value.absent, Value.absent);
    const inner = try RCRef.init(&heap, inner_class, outer, .public);

    // Exactly two, and not three: a cref is classless, so the `header.class` slot every
    // other object contributes is `absent` here and the tracer skips it.
    var seen: [4]Value = @splat(Value.absent);
    var count: usize = 0;
    var ctx = .{ .seen = &seen, .count = &count };
    forEachReference(inner, &ctx, struct {
        fn f(c: *@TypeOf(ctx), slot: *Value) void {
            c.seen[c.count.*] = slot.*;
            c.count.* += 1;
        }
    }.f);

    try testing.expectEqual(2, count);
    try testing.expectEqual(inner_class, seen[0]);
    // The one that matters: an outer scope is reachable through this slot and no other,
    // so a cref that failed to report `next` would have the enclosing scope swept while
    // code inside it was still running.
    try testing.expectEqual(outer, seen[1]);

    // ...and the outermost scope terminates the walk with an immediate, not a pointer.
    count = 0;
    forEachReference(outer, &ctx, struct {
        fn f(c: *@TypeOf(ctx), slot: *Value) void {
            c.seen[c.count.*] = slot.*;
            c.count.* += 1;
        }
    }.f);
    try testing.expectEqual(1, count);
    try testing.expectEqual(outer_class, seen[0]);
}

test "Object#hash answers a Fixnum, the same one every time, and differs per object" {
    const rt = try runtime.bootedRuntime(testing.allocator);
    defer rt.deinit();

    const scope = rt.heap.scope();
    defer scope.release();
    const id_hash = try rt.intern("hash");
    const id_alloc = try rt.intern("allocate");

    // Plain objects rather than strings: `String#hash` overrides this one, so a string
    // receiver would not reach it.
    const a = scope.holdRef(try rt.dispatch(id_alloc, rt.cObject, &.{}));
    const b = scope.holdRef(try rt.dispatch(id_alloc, rt.cObject, &.{}));

    const ha = try rt.dispatch(id_hash, a.get(), &.{});
    // A Fixnum, not a raw u64: `hash` is Ruby-visible and has to answer an Integer.
    try testing.expect(ha.isFixnum());
    try testing.expectEqual(ha, try rt.dispatch(id_hash, a.get(), &.{}));

    // Two objects that are alike in every visible way still hash apart — this is
    // identity, which is what `Object#hash` is for.
    try testing.expect(ha != try rt.dispatch(id_hash, b.get(), &.{}));
}

test "stringHash reads the bytes it is given" {
    try testing.expectEqual(stringHash("abc"), stringHash("abc"));
    try testing.expect(stringHash("abc") != stringHash("abd"));
    try testing.expect(stringHash("abc") != stringHash("ab"));
    try testing.expectEqual(stringHash(""), stringHash(""));
    try testing.expect(stringHash("") != stringHash("a"));

    // A separate buffer with the same bytes: the input is content, not a pointer.
    var copy = [_]u8{ 'a', 'b', 'c' };
    try testing.expectEqual(stringHash("abc"), stringHash(&copy));
}

test "the hash salt is seeded from the OS, not left at zero" {
    // Booting a runtime is what seeds it, and the salt is what makes a string hash
    // unpredictable across processes. Zero is the one value that would mean the
    // seeding never ran, so it is the property worth pinning.
    const rt = try runtime.bootedRuntime(testing.allocator);
    defer rt.deinit();

    var zeros: [hash_salt.len]u8 = @splat(0);
    try testing.expect(!std.mem.eql(u8, &hash_salt, &zeros));
}

test "every layout carries a shape word, so frozen is readable without a layout test" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    // One cell per layout family that allocates without a booted runtime. The point
    // is that `freeze`/`isFrozen` never switch on `bits.layout` — a String's word is
    // in the same bits as an RObject's.
    const cells = [_]Value{
        try RString.init(&heap, "str", Value.absent),
        try RArray.init(&heap, 2, Value.absent),
        try RClass.init(&heap, Value.qnil, Value.absent, Value.absent),
        try RObject.init(&heap, Value.absent),
        try RFields.init(&heap, 2),
        try RCRef.init(&heap, Value.qnil, Value.qnil, .public),
    };

    for (cells) |v| {
        try testing.expect(!v.isFrozen());
        v.freeze();
        try testing.expect(v.isFrozen());
        // Freezing touches nothing else: it is one bit of the shape word.
        try testing.expectEqual(ShapeId.root, v.header().shape().id);
    }
}

test "a class resolves its ivars through the same accessor a spilled object does" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const cls = try RClass.init(&heap, Value.qnil, Value.absent, Value.absent);

    // Born spilled with the fields cell already there, so `fieldsBase` is total on a
    // class: no absent case and no embedded stage. The `@offsetOf` assert in
    // `class.zig` is what makes this read the `fields` word rather than `super`.
    try testing.expectEqual(FieldLayout.spilled, cls.header().shape().layout);
    try testing.expectEqual(cls.cast(RClass).fields, cls.header().fieldsOwner());
    try testing.expect(cls.header().fieldsBase().len > 0);

    // Every slot starts undefined, which is what makes an unset name read as nil
    // rather than as a stale reference the collector would then trace.
    for (cls.header().fieldsBase()) |slot| try testing.expectEqual(Value.qundef, slot);
}

test "a class reports its fields cell, so a class-level ivar is not collected" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const cls = try RClass.init(&heap, Value.qnil, Value.absent, Value.absent);

    // The one arm that fails silently: an unreported cell means a live class with its
    // ivars swept. Checked here rather than only through a collection so it runs on
    // every GC backend.
    var seen = false;
    var ctx = .{ .fields = cls.cast(RClass).fields, .seen = &seen };
    forEachReference(cls, &ctx, struct {
        fn f(c: *@TypeOf(ctx), slot: *Value) void {
            if (slot.* == c.fields) c.seen.* = true;
        }
    }.f);
    try testing.expect(seen);
}

test "an immediate has no header and is frozen" {
    // Nothing to mutate and nowhere to record a bit, so the answer is a constant.
    for ([_]Value{ Value.fromInt(1), Value.qnil, Value.qtrue, Value.qfalse }) |v| {
        try testing.expect(v.isFrozen());
    }
}

test "immediates reach Object#hash and hash by their word" {
    const rt = try runtime.bootedRuntime(testing.allocator);
    defer rt.deinit();

    const id_hash = try rt.intern("hash");

    // `1.hash` resolves Integer -> Numeric -> Object, so the same method serves a
    // receiver with no header to record anything in. Its word *is* its identity.
    for ([_]Value{ Value.fromInt(1), Value.qnil, Value.qtrue }) |v| {
        const h = try rt.dispatch(id_hash, v, &.{});
        try testing.expect(h.isFixnum());
        try testing.expectEqual(h, try rt.dispatch(id_hash, v, &.{}));
    }

    // Equal fixnums are the same word, so they hash alike — which is what a `Hash`
    // keyed by integers needs, and comes for free from hashing the word.
    try testing.expectEqual(
        try rt.dispatch(id_hash, Value.fromInt(42), &.{}),
        try rt.dispatch(id_hash, Value.fromInt(42), &.{}),
    );
    try testing.expect(
        try rt.dispatch(id_hash, Value.fromInt(1), &.{}) !=
            try rt.dispatch(id_hash, Value.fromInt(2), &.{}),
    );
}

test "a string's only reference is its class" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    // The chars are raw bytes, so a string holds nothing of its own to trace — but
    // every object references its class, and that slot is reported before the
    // per-layout switch is even reached.
    const string_class = try RClass.init(&heap, Value.qnil, Value.absent, Value.absent);
    const v = try RString.init(&heap, "no refs of its own", string_class);
    var count: usize = 0;
    forEachReference(v, &count, struct {
        fn f(c: *usize, _: *Value) void {
            c.* += 1;
        }
    }.f);
    try testing.expectEqual(1, count);
}

test "ObjectSpace.reachable_objects_from reports the class first, once each" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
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
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem, "o = Object.new; o.instance_variable_set(:@foo, 123); o.instance_variable_get(:@foo)");
    try testing.expectEqual(Value.fromInt(123), result);
}

test "send dispatches by name, forwards its arguments and its block, and reaches a private method" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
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
    const vm = try VM.init(mem);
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
