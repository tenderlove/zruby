const std = @import("std");
const Value = @import("value.zig").Value;
const symbol = @import("symbol.zig");
const SymbolId = symbol.SymbolId;
const SymbolTable = symbol.SymbolTable;
const Gc = @import("gc.zig").Gc;
const Heap = @import("heap.zig").Heap;
const hash = @import("hash.zig");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;

pub const Layout = enum(u8) {
    string,
    array,
    array_buffer,
    class,
    module,
    const_table,
    hash,
    st_hash,
    method,
    iseq,
    // bignum, object, ... (later)
};

/// The common prefix of every heap object: two words, 8-byte aligned, so a
/// `Value` heap pointer (tag `000`) points straight at it. Same shape as CRuby's
/// `RBasic { VALUE flags; VALUE klass; }`, and for the same reason — the two
/// fields answer to two different consumers.
///
/// Note what is deliberately *not* here: MMTk's own GC metadata (mark bit, and
/// a forwarding word for moving plans). We let MMTk keep those in **side
/// metadata**, so this header stays pure VM state and we never have to reserve
/// bits for the collector.
pub const ObjectHeader = extern struct {
    /// Everything that fits in a word and is not a reference.
    bits: Bits,

    class: Value = Value.absent,

    /// The word that is not a reference: what the collector reads, plus room for
    /// what Ruby will need.
    pub const Bits = packed struct(u64) {
        layout: Layout,
        flags: u8 = 0,
        /// Where a shape id goes once objects have instance variables — 32 of
        /// these 48 bits, if a narrowed field-tree index fits (CRuby spends 19 of
        /// its 32 shape-id bits on the tree proper; the rest are capacity and
        /// flags). The likelier answer is that the ivar-bearing layout carries its
        /// own shape word instead: `RString`/`RArray`/`ArrayBuffer` will never
        /// have a shape, and CRuby only pays for one on every object because on
        /// 64-bit it is free in the unused upper half of `flags`.
        _reserved: u48 = 0,
    };

    pub fn setClass(self: *ObjectHeader, heap: *Heap, class: Value) void {
        heap.writeRef(Value.fromHeapPtr(self), &self.class, class);
    }
};

pub const RObject = struct {
    header: ObjectHeader,
    len: usize,

    /// `Object#class`: the receiver's class. Universal, so it is defined on `Object`.
    fn objClass(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        _ = args;
        return rt.classOf(recv);
    }

    pub fn initialize(rt: *Runtime) !void {
        try rt.defineMethod(rt.cObject, "class", objClass, 0);
    }
};

pub const RString = struct {
    header: ObjectHeader,
    len: usize,

    pub fn init(mem: *Heap, bytes: []const u8, class: Value) !Value {
        const scope = mem.scope();
        defer scope.release();
        const cls = scope.holdRef(class);

        // One cell holds the whole string: header + inline chars.
        const words = try mem.allocCell(RString.cellSize(bytes.len));
        const obj: *RString = @ptrCast(words.ptr);
        obj.* = .{
            .header = .{ .bits = .{ .layout = .string }, .class = cls.get() },
            .len = bytes.len,
        };
        const dst: [*]u8 = @ptrFromInt(@intFromPtr(obj) + @sizeOf(RString));
        @memcpy(dst[0..bytes.len], bytes);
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
        const words = try mem.allocCell(RString.cellSize(len));
        const obj: *RString = @ptrCast(words.ptr);
        obj.* = .{
            .header = .{ .bits = .{ .layout = .string }, .class = cls.get() },
            .len = len,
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

pub const RArray = struct {
    header: ObjectHeader,
    /// Heap reference to this array's `ArrayBuffer`.
    buf: Value,

    pub fn init(mem: *Heap, cap: usize, class: Value) !Value {
        const scope = mem.scope();
        defer scope.release();
        const cls = scope.holdRef(class);

        const buf_ref = scope.holdRef(try ArrayBuffer.init(mem, cap));

        const arr_words = try mem.allocCell(@sizeOf(RArray));
        const arr: *RArray = @ptrCast(arr_words.ptr);
        arr.header = .{ .bits = .{ .layout = .array }, .class = cls.get() };
        mem.writeRef(Value.fromHeapPtr(arr), &arr.buf, buf_ref.get());
        return Value.fromHeapPtr(arr);
    }

    fn buffer(self: *const RArray) *ArrayBuffer {
        return @ptrCast(@alignCast(self.buf.asHeapPtr()));
    }

    pub fn slice(self: *const RArray) []Value {
        return self.buffer().slice();
    }

    pub fn push(self: *const RArray, heap: *Heap, v: Value) void {
        self.buffer().push(heap, v);
    }

    pub fn len(self: *const RArray) usize {
        return self.buffer().len;
    }
};

pub const ArrayBuffer = struct {
    header: ObjectHeader,
    len: usize,
    cap: usize,
    // `cap` inline `Value` slots follow the header, addressed by offset.

    /// Allocate an empty buffer with room for `cap` slots. The caller is
    /// responsible for rooting the result before its next allocation
    pub fn init(mem: *Heap, cap: usize) !Value {
        const words = try mem.allocCell(ArrayBuffer.cellSize(cap));
        const buf: *ArrayBuffer = @ptrCast(words.ptr);
        buf.* = .{ .header = .{ .bits = .{ .layout = .array_buffer } }, .len = 0, .cap = cap };
        return Value.fromHeapPtr(buf);
    }

    /// Total cell size for a buffer of `cap` slots, aligned for the next object.
    pub fn cellSize(cap: usize) usize {
        return std.mem.alignForward(usize, @sizeOf(ArrayBuffer) + cap * @sizeOf(Value), @alignOf(ArrayBuffer));
    }

    pub fn slice(self: *ArrayBuffer) []Value {
        const base: [*]u8 = @ptrCast(self);
        const items: [*]Value = @ptrCast(@alignCast(base + @sizeOf(ArrayBuffer)));
        return items[0..self.len];
    }

    pub fn push(self: *ArrayBuffer, heap: *Heap, v: Value) void {
        std.debug.assert(self.len < self.cap); // growth (spill to a bigger buffer) comes later
        const base: [*]u8 = @ptrCast(self);
        const items: [*]Value = @ptrCast(@alignCast(base + @sizeOf(ArrayBuffer)));
        heap.writeRef(Value.fromHeapPtr(self), &items[self.len], v);
        self.len += 1;
    }
};

pub const RClass = struct {
    header: ObjectHeader,
    super: Value,
    classpath: Value,
    constants: Value = Value.absent,
    method_table: Value = Value.absent,

    pub const Constant = struct { name: SymbolId, value: Value };

    /// Slots in a class's first `ConstTable`. Small: most classes name a handful of
    /// constants, and the table grows (spills to a bigger cell) once that lands.
    const initial_const_cap: usize = 4;

    pub fn init(mem: *Heap, classpath: Value, super: Value, class: Value) !Value {
        return initWithLayout(mem, .class, classpath, super, class);
    }

    pub fn initModule(mem: *Heap, classpath: Value, class: Value) !Value {
        return initWithLayout(mem, .module, classpath, Value.qnil, class);
    }

    fn initWithLayout(mem: *Heap, layout: Layout, classpath: Value, super: Value, class: Value) !Value {
        const scope = mem.scope();
        defer scope.release();
        const path = scope.holdRef(classpath);
        const sup = scope.holdRef(super);
        const meta = scope.holdRef(class);

        const words = try mem.allocCell(@sizeOf(RClass));
        const cls: *RClass = @ptrCast(words.ptr);
        cls.* = .{
            .header = .{ .bits = .{ .layout = layout }, .class = meta.get() },
            .super = sup.get(),
            .classpath = path.get(),
        };
        return Value.fromHeapPtr(cls);
    }

    pub fn class2name(self: *RClass) []const u8 {
        return self.classpath.cast(RString).slice();
    }

    pub fn setClasspath(self: *RClass, heap: *Heap, classpath: Value) void {
        heap.writeRef(Value.fromHeapPtr(self), &self.classpath, classpath);
    }

    /// Look up a constant by name, or `qnil` if this class defines none by that name.
    /// A binary search: `constSet` keeps the table sorted by `SymbolId`.
    pub fn constGet(self: *RClass, name: SymbolId) ?Value {
        if (!self.constants.isHeapObject()) return Value.qnil;
        return self.constants.cast(ConstTable).get(name);
    }

    pub fn constSet(self: *RClass, heap: *Heap, name: SymbolId, value: Value) !void {
        // Hold self.  We're going to allocate stuff, and that could cause self to
        // move.  Every read below goes through the handle, so each one re-derives
        // against wherever the class ended up.
        const scope = heap.scope();
        defer scope.release();
        const cls = scope.hold(RClass, Value.fromHeapPtr(self));
        const val = scope.holdRef(value);

        if (!cls.ptr().constants.isHeapObject()) {
            const table = try ConstTable.init(heap, initial_const_cap);
            // `cls.ptr()` re-derives after the allocation; repoint through the barrier.
            heap.writeRef(cls.get(), &cls.ptr().constants, table);
        }

        cls.ptr().constants.cast(ConstTable).put(heap, name, val.get()) catch |err| switch (err) {
            error.FullTable => {
                const grown = try cls.ptr().constants.cast(ConstTable).grow(heap);
                // Re-derived after the allocation, then repointed (old class -> young
                // table) through the barrier.
                heap.writeRef(cls.get(), &cls.ptr().constants, grown);
                // Room now; the same insert cannot report `FullTable` again.
                cls.ptr().constants.cast(ConstTable).put(heap, name, val.get()) catch unreachable;
            },
        };
    }
};

/// A method — for now, a native (Zig) function plus its arity. Stored in a class's
/// method table. The function pointer is kept as a `usize` so `object.zig` need not
/// name the `Runtime`-typed signature (which would import-cycle); the caller that
/// invokes it — `Runtime.dispatch` — casts it back. Classless and reference-free.
pub const RMethod = struct {
    header: ObjectHeader,
    /// `@intFromPtr` of a native function pointer; `@ptrFromInt`-ed back at the call site.
    func: usize,
    /// Fixed argument count, excluding the receiver. `-1` for varargs (not used yet).
    arity: i32,

    pub fn init(mem: *Heap, func: usize, arity: i32) !Value {
        const words = try mem.allocCell(@sizeOf(RMethod));
        const m: *RMethod = @ptrCast(words.ptr);
        m.* = .{ .header = .{ .bits = .{ .layout = .method } }, .func = func, .arity = arity };
        return Value.fromHeapPtr(m);
    }
};

/// A compiled instruction sequence.
pub const RISeq = struct {
    header: ObjectHeader,
    /// `ArrayBuffer` of `load_const` operands, or `absent`. Traced.
    consts: Value = Value.absent,
    /// `ArrayBuffer` of `new_string` literals, each an `RString`, or `absent`.
    literals: Value = Value.absent,
    /// `ArrayBuffer` of child `RISeq` references, or `absent`. Traced.
    children: Value = Value.absent,
    name: SymbolId,
    sym_len: u32,
    insn_len: usize,

    pub fn init(
        mem: *Heap,
        name: SymbolId,
        words: []const u64,
        consts: Value,
        literals: Value,
        children: Value,
        symbols: []const SymbolId,
    ) !Value {
        const scope = mem.scope();
        defer scope.release();
        const k = scope.holdRef(consts);
        const l = scope.holdRef(literals);
        const c = scope.holdRef(children);

        const cell = try mem.allocCell(RISeq.cellSize(words.len, symbols.len));
        const obj: *RISeq = @ptrCast(cell.ptr);
        // The three reference slots default to `absent`, so the cell is traceable
        // from here on even though the stores below have not happened yet.
        obj.* = .{
            .header = .{ .bits = .{ .layout = .iseq } },
            .name = name,
            .sym_len = @intCast(symbols.len),
            .insn_len = words.len,
        };
        @memcpy(obj.insns(), words);
        @memcpy(obj.symbolIds(), symbols);
        mem.writeRef(Value.fromHeapPtr(obj), &obj.consts, k.get());
        mem.writeRef(Value.fromHeapPtr(obj), &obj.literals, l.get());
        mem.writeRef(Value.fromHeapPtr(obj), &obj.children, c.get());
        return Value.fromHeapPtr(obj);
    }

    /// Total cell size for the two inline regions, aligned for the next object.
    pub fn cellSize(insn_len: usize, sym_len: usize) usize {
        return std.mem.alignForward(
            usize,
            @sizeOf(RISeq) + insn_len * @sizeOf(u64) + sym_len * @sizeOf(SymbolId),
            @alignOf(RISeq),
        );
    }

    pub fn insns(self: *RISeq) []u64 {
        const bytes: [*]u8 = @ptrCast(self);
        const items: [*]u64 = @ptrCast(@alignCast(bytes + @sizeOf(RISeq)));
        return items[0..self.insn_len];
    }

    pub fn symbolIds(self: *RISeq) []SymbolId {
        const bytes: [*]u8 = @ptrCast(self);
        const off = @sizeOf(RISeq) + self.insn_len * @sizeOf(u64);
        const items: [*]SymbolId = @ptrCast(@alignCast(bytes + off));
        return items[0..self.sym_len];
    }

    pub fn constSlice(self: *RISeq) []Value {
        return bufferSlice(self.consts);
    }

    pub fn literalSlice(self: *RISeq) []Value {
        return bufferSlice(self.literals);
    }

    pub fn childSlice(self: *RISeq) []Value {
        return bufferSlice(self.children);
    }

    fn bufferSlice(buf: Value) []Value {
        if (!buf.isHeapObject()) return &.{};
        return cast(ArrayBuffer, buf).slice();
    }
};

// A class's constant table cell. Internal to the object model — `RClass` reaches it
// through its `constants` slot; nothing outside `object.zig` names the type.
const ConstTable = struct {
    header: ObjectHeader,
    len: usize,
    cap: usize,
    // `cap` inline `RClass.Constant` entries follow the header, addressed by offset.

    pub fn init(mem: *Heap, cap: usize) !Value {
        const words = try mem.allocCell(ConstTable.cellSize(cap));
        const tbl: *ConstTable = @ptrCast(words.ptr);
        tbl.* = .{
            .header = .{ .bits = .{ .layout = .const_table } },
            .len = 0,
            .cap = cap,
        };
        return Value.fromHeapPtr(tbl);
    }
    /// Total cell size for a table of `cap` entries, aligned for the next object.
    fn cellSize(cap: usize) usize {
        return std.mem.alignForward(usize, @sizeOf(ConstTable) + cap * @sizeOf(RClass.Constant), @alignOf(ConstTable));
    }

    fn base(self: *ConstTable) [*]RClass.Constant {
        const bytes: [*]u8 = @ptrCast(self);
        return @ptrCast(@alignCast(bytes + @sizeOf(ConstTable)));
    }

    fn slice(self: *ConstTable) []RClass.Constant {
        return self.base()[0..self.len];
    }

    fn orderByName(key: u32, entry: RClass.Constant) std.math.Order {
        return std.math.order(key, @intFromEnum(entry.name));
    }

    fn insertionPoint(self: *ConstTable, name: SymbolId) usize {
        return std.sort.lowerBound(RClass.Constant, self.slice(), @intFromEnum(name), orderByName);
    }

    fn get(self: *ConstTable, name: SymbolId) ?Value {
        const items = self.slice();
        const idx = self.insertionPoint(name);
        if (idx < items.len and items[idx].name == name) return items[idx].value;
        return null;
    }

    /// Insert or rebind `name`. Returns `error.FullTable` when there is no
    /// room for a new entry. This method never allocates, so it never moves
    /// anything.
    fn put(self: *ConstTable, heap: *Heap, name: SymbolId, value: Value) !void {
        const entries = self.base();
        const idx = self.insertionPoint(name);
        if (idx < self.len and entries[idx].name == name) {
            // Rebinding an existing constant: a reference store through the barrier.
            heap.writeRef(Value.fromHeapPtr(self), &entries[idx].value, value);
            return;
        }
        // No room for a new entry: hand it back to the owner to grow and retry.
        if (self.len == self.cap) return error.FullTable;
        // Open a slot at `idx` by shifting the tail up one. These are references the
        // table already holds, only reordered within the same cell, so the shift needs
        // no write barrier — it introduces no new object-to-object edge.
        var i = self.len;
        while (i > idx) : (i -= 1) entries[i] = entries[i - 1];
        entries[idx].name = name;
        // The one genuinely new reference goes through the barrier.
        heap.writeRef(Value.fromHeapPtr(self), &entries[idx].value, value);
        self.len += 1;
    }

    fn grow(self: *ConstTable, heap: *Heap) !Value {
        const scope = heap.scope();
        defer scope.release();
        const held = scope.hold(ConstTable, Value.fromHeapPtr(self));

        const new_val = try ConstTable.init(heap, held.ptr().cap * 2);
        // Re-derived once after the allocation; nothing allocates from here on, so a
        // raw pointer is stable for the rest of the function.
        const old = held.ptr();
        const new = cast(ConstTable, new_val);
        // Bulk-copy into the fresh (youngest) cell: storing existing references into a
        // new object creates no old->young edge, so no per-entry write barrier.
        @memcpy(new.base()[0..old.len], old.slice());
        new.len = old.len;
        return new_val;
    }
};

/// View a heap `Value` as a pointer to a concrete object type. A thin alias for
/// `Value.cast`; prefer the value-first `v.cast(T)` at new call sites.
pub inline fn cast(comptime T: type, v: Value) *T {
    return v.cast(T);
}

/// Recover the object header from any heap `Value`.
pub inline fn headerOf(v: Value) *ObjectHeader {
    std.debug.assert(v.isHeapObject());
    return cast(ObjectHeader, v);
}

pub inline fn isClass(v: Value) bool {
    return v.isHeapObject() and headerOf(v).bits.layout == .class;
}

pub inline fn isModule(v: Value) bool {
    return v.isHeapObject() and headerOf(v).bits.layout == .module;
}

/// Size in bytes of the heap cell `v` — the VM side of MMTk's
/// `ObjectModel::get_current_size`, used to sweep/copy. Only the cell counts;
/// the off-heap `bytes`/`items` buffers are separate allocations today.
pub fn sizeOf(v: Value) usize {
    return switch (headerOf(v).bits.layout) {
        // Variable-length: header + inline chars/slots. This is why
        // `get_current_size` exists — the size isn't a compile-time constant.
        .string => RString.cellSize(cast(RString, v).len),
        .array_buffer => ArrayBuffer.cellSize(cast(ArrayBuffer, v).cap),
        // The array handle is a fixed two-word cell; its elements live in the
        // separately-sized buffer above.
        .array => @sizeOf(RArray),
        // Note that this reads only `bits.layout`, never `class`: a classless cell
        // (mid-bootstrap, or an `ArrayBuffer`) sizes correctly, and no moving plan
        // can hand us a stale class here because we never look.
        .class, .module => @sizeOf(RClass),
        .method => @sizeOf(RMethod),
        // Variable-length like the buffers above: header + inline constant entries.
        .const_table => ConstTable.cellSize(cast(ConstTable, v).cap),
        .iseq => RISeq.cellSize(cast(RISeq, v).insn_len, cast(RISeq, v).sym_len),
        // The hash handle is fixed-size; its entries/bins live in the store below.
        .hash => @sizeOf(hash.RHash),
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
    const header = headerOf(v);
    if (header.class.isHeapObject()) visit(ctx, &header.class);

    switch (header.bits.layout) {
        .string => {}, // raw bytes — nothing to trace
        // A class's own reference is its superclass, so an ancestor outlives every
        // descendant. Its name is a static string, not an object. The method table
        // will add one more slot here. A module shares the layout, minus a superclass.
        .class, .module => {
            const cls = cast(RClass, v);
            if (cls.super.isHeapObject()) visit(ctx, &cls.super);
            if (cls.classpath.isHeapObject()) visit(ctx, &cls.classpath);
            // The constant table keeps its values alive: a class holds its constants,
            // so tracing here is why a class-only constant is not swept.
            if (cls.constants.isHeapObject()) visit(ctx, &cls.constants);
            // The method table keeps its methods (and, later, their bytecode) alive.
            if (cls.method_table.isHeapObject()) visit(ctx, &cls.method_table);
        },
        // Each entry's value is a reference; the names are `SymbolId`s, not objects.
        .const_table => {
            for (cast(ConstTable, v).slice()) |*c| {
                if (c.value.isHeapObject()) visit(ctx, &c.value);
            }
        },
        .array => {
            // The single reference an array holds is its buffer. The elements
            // live in — and are scanned by — that buffer, reached when the
            // collector traces it. Handed out as a `*Value` slot so a moving
            // collector can repoint it after relocating the buffer.
            visit(ctx, &cast(RArray, v).buf);
        },
        .array_buffer => {
            for (cast(ArrayBuffer, v).slice()) |*slot| {
                if (slot.isHeapObject()) visit(ctx, slot);
            }
        },
        // The object's one reference (besides its class) is its table; the entries
        // it holds are scanned when the collector traces that table.
        .hash => {
            const h = cast(hash.RHash, v);
            if (h.table.isHeapObject()) visit(ctx, &h.table);
        },
        // The table owns the entry records. `hash.zig` walks the live range and
        // reports each entry's key/record; the packed integer bins are never traced.
        .st_hash => hash.stHashForEachRef(v, ctx, visit),
        // A native method holds only a raw function pointer and an arity — no refs.
        .method => {},
        .iseq => {
            const iseq = cast(RISeq, v);
            if (iseq.consts.isHeapObject()) visit(ctx, &iseq.consts);
            if (iseq.literals.isHeapObject()) visit(ctx, &iseq.literals);
            if (iseq.children.isHeapObject()) visit(ctx, &iseq.children);
        },
    }
}

/// Release any memory `v` owns *outside* its own cell — the VM side of MMTk's
/// finalizer / CRuby's per-type `free` function. The collector calls this on an
/// object just before reclaiming its cell; the heap frees the cell itself.
///
/// Every runtime object's storage now lives inside its own GC-managed cell
/// (strings' chars and arrays' element buffers alike), so nothing here owns
/// off-heap memory and every arm is empty — the payoff of making the array
/// buffer a real cell. The hook stays because MMTk requires it and future
/// objects that wrap OS resources (a File's fd, a socket) will close them here;
/// the exhaustive switch also forces this decision for each new type.
pub fn finalize(v: Value, backing: std.mem.Allocator) void {
    _ = backing;
    switch (headerOf(v).bits.layout) {
        .string, .array, .array_buffer, .class, .module, .const_table, .hash, .st_hash, .method, .iseq => {},
    }
}

const testing = std.testing;

test "class constants: sorted insert and binary-search lookup" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    var symbols: SymbolTable = .{};
    defer symbols.deinit(testing.allocator);

    const class = try RClass.init(&heap, Value.qnil, Value.absent, Value.absent);
    const rclass = cast(RClass, class);

    // Interned in one order (ascending `SymbolId`s)...
    const a = try symbols.intern(testing.allocator, "A");
    const b = try symbols.intern(testing.allocator, "B");
    const c = try symbols.intern(testing.allocator, "C");
    const d = try symbols.intern(testing.allocator, "D");

    // An unknown name reads as `qnil`, before any table has even been allocated.
    try testing.expectEqual(Value.qnil, rclass.constGet(a));

    // ...but defined out of order, so the sorted insert has to shift existing entries.
    try rclass.constSet(&heap, c, Value.fromInt(3));
    try rclass.constSet(&heap, a, Value.fromInt(1));
    try rclass.constSet(&heap, d, Value.fromInt(4));
    try rclass.constSet(&heap, b, Value.fromInt(2));

    // Every name reads back its value regardless of the order it was set in.
    try testing.expectEqual(Value.fromInt(1), rclass.constGet(a));
    try testing.expectEqual(Value.fromInt(2), rclass.constGet(b));
    try testing.expectEqual(Value.fromInt(3), rclass.constGet(c));
    try testing.expectEqual(Value.fromInt(4), rclass.constGet(d));

    // The entries are physically ordered by `SymbolId` — the invariant the binary
    // search depends on.
    const table = cast(ConstTable, rclass.constants);
    for (table.slice(), 0..) |entry, i| {
        if (i > 0) try testing.expect(@intFromEnum(table.slice()[i - 1].name) < @intFromEnum(entry.name));
    }

    // Rebinding overwrites in place; the entry count does not grow.
    try rclass.constSet(&heap, c, Value.fromInt(30));
    try testing.expectEqual(Value.fromInt(30), rclass.constGet(c));
    try testing.expectEqual(@as(usize, 4), table.len);

    // A still-undefined name is `qnil`.
    const unknown = try symbols.intern(testing.allocator, "Z");
    try testing.expectEqual(null, rclass.constGet(unknown));
}

test "a string is a heap object the header can identify and size" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const string_class = try RClass.init(&heap,Value.qnil, Value.absent, Value.absent);
    const v = try RString.init(&heap,"hello", string_class);
    try testing.expect(v.isHeapObject());
    try testing.expectEqual(Layout.string, headerOf(v).bits.layout);
    try testing.expectEqual(RString.cellSize("hello".len), sizeOf(v));
    // Layout and class are separate fields that happen to agree for a direct
    // instance of `String`. A subclass is where they part; see the test below.
    try testing.expectEqual(string_class, headerOf(v).class);

    try testing.expectEqualStrings("hello", cast(RString, v).slice());
}

test "layout and class are independent: a String subclass still sizes and scans as a string" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    // The shape `class MyString < String` produces, hand-built because nothing
    // compiles a class definition yet: `layout = .string`, but a class of its own.
    // This is the case the design exists for — the collector must answer from
    // `bits.layout` alone and never consult `class`.
    const string_class = try RClass.init(&heap,Value.qnil, Value.absent, Value.absent);
    const my_string = try RClass.init(&heap,Value.qnil, string_class, Value.absent);
    const v = try RString.init(&heap,"hello", my_string);

    try testing.expectEqual(RString.cellSize("hello".len), sizeOf(v));
    try testing.expectEqualStrings("hello", cast(RString, v).slice());
    try testing.expectEqual(my_string, headerOf(v).class);
    try testing.expectEqual(string_class, cast(RClass, my_string).super);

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

test "string chars are inline: cell size grows with length" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const short = try RString.init(&heap,"hi", Value.absent);
    const long = try RString.init(&heap,"a considerably longer string", Value.absent);
    try testing.expect(sizeOf(long) > sizeOf(short));
    try testing.expectEqual(RString.cellSize(2), sizeOf(short));

    // The chars sit immediately after the header, in the same cell.
    const s = cast(RString, short);
    const at_offset: [*]const u8 = @ptrFromInt(@intFromPtr(s) + @sizeOf(RString));
    try testing.expectEqualStrings("hi", at_offset[0..s.len]);
}

test "a string's only reference is its class" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    // The chars are raw bytes, so a string holds nothing of its own to trace — but
    // every object references its class, and that slot is reported before the
    // per-layout switch is even reached.
    const string_class = try RClass.init(&heap,Value.qnil, Value.absent, Value.absent);
    const v = try RString.init(&heap,"no refs of its own", string_class);
    var count: usize = 0;
    forEachReference(v, &count, struct {
        fn f(c: *usize, _: *Value) void {
            c.* += 1;
        }
    }.f);
    try testing.expectEqual(1, count);
}

test "an array points at its buffer; the buffer holds the elements" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const array_class = try RClass.init(&heap,Value.qnil, Value.absent, Value.absent);
    const av = try RArray.init(&heap,4, array_class);
    const arr = cast(RArray, av);

    // Two references, two immediates.
    arr.push(&heap, try RString.init(&heap,"a", Value.absent));
    arr.push(&heap, Value.fromInt(123));
    arr.push(&heap, try RString.init(&heap,"b", Value.absent));
    arr.push(&heap, .qnil);

    const Counter = struct {
        fn f(c: *usize, slot: *Value) void {
            std.debug.assert(slot.isHeapObject());
            c.* += 1;
        }
    };

    // The array itself holds two references: its class, and its buffer.
    var refs: usize = 0;
    forEachReference(av, &refs, Counter.f);
    try testing.expectEqual(2, refs);

    // The buffer is the object that actually references the elements — two of
    // them, the immediates skipped. And *only* those two: a buffer is classless
    // (CRuby's `klass == 0`), so there is no class slot to report.
    var elems: usize = 0;
    forEachReference(arr.buf, &elems, Counter.f);
    try testing.expectEqual(2, elems);
    try testing.expect(!headerOf(arr.buf).class.isHeapObject());
}

test "an ISeq's two inline regions size independently" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const words = [_]u64{ 0, 0, 0, 0 };
    const syms = [_]SymbolId{ @enumFromInt(1), @enumFromInt(2), @enumFromInt(3) };
    const none = Value.absent;

    const small = try RISeq.init(&heap, @enumFromInt(0), words[0..1], none, none, none, syms[0..1]);
    const more_words = try RISeq.init(&heap, @enumFromInt(0), words[0..4], none, none, none, syms[0..1]);
    const more_syms = try RISeq.init(&heap, @enumFromInt(0), words[0..1], none, none, none, syms[0..3]);

    // Both regions have to be in `cellSize`, and each has to be multiplied by its own
    // element width. Growing one at a time is what distinguishes that from a formula
    // that happens to be big enough — a `sym_len * 8` would pass a test that only ever
    // grew the words.
    try testing.expect(sizeOf(more_words) > sizeOf(small));
    try testing.expect(sizeOf(more_syms) > sizeOf(small));
    try testing.expectEqual(RISeq.cellSize(1, 1), sizeOf(small));
    try testing.expectEqual(sizeOf(small) + 3 * @sizeOf(u64), sizeOf(more_words));

    // And the second region has to start after the first, not overlap it: reading the
    // ids back is the only thing that catches a `symbolIds` offset computed from
    // `@sizeOf(RISeq)` alone.
    try testing.expectEqualSlices(u64, words[0..4], cast(RISeq, more_words).insns());
    try testing.expectEqualSlices(SymbolId, syms[0..3], cast(RISeq, more_syms).symbolIds());

    // Empty pools cost no cell at all, which is why they are `absent` rather than
    // zero-capacity buffers.
    try testing.expectEqual(Value.absent, cast(RISeq, small).consts);
    try testing.expectEqual(0, cast(RISeq, small).constSlice().len);
}

test "an array is two cells: a fixed handle and a variable-length buffer" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const small = try RArray.init(&heap,2, Value.absent);
    const big = try RArray.init(&heap,64, Value.absent);

    // Object sizing is backend-agnostic: the handle is a fixed size; only the
    // buffer grows with capacity.
    try testing.expectEqual(@sizeOf(RArray), sizeOf(small));
    try testing.expectEqual(@sizeOf(RArray), sizeOf(big));
    try testing.expect(sizeOf(cast(RArray, big).buf) > sizeOf(cast(RArray, small).buf));
}
