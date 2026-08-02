const std = @import("std");
const Value = @import("value.zig").Value;
const build_options = @import("build_options");
const symbol = @import("symbol.zig");
const SymbolId = symbol.SymbolId;
const SymbolTable = symbol.SymbolTable;

const backend = build_options.gc_backend;

pub const Gc = if (backend == .zig)
    @import("gc/dummy.zig").Gc
else
    @import("gc/mmtk.zig").Gc;

pub const Layout = enum(u8) {
    string,
    array,
    array_buffer,
    class,
    const_table,
    // bignum, object, hash, ... (later)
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

    pub fn setClass(self: *ObjectHeader, class: Value) void {
        self.class = class;
    }
};

pub const RString = struct {
    header: ObjectHeader,
    len: usize,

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

// An array's element buffer cell. Internal to the object model — reached only through
// the `RArray` that owns it (`RArray.buffer`); nothing outside `object.zig` names it.
const ArrayBuffer = struct {
    header: ObjectHeader,
    len: usize,
    cap: usize,
    // `cap` inline `Value` slots follow the header, addressed by offset.

    /// Total cell size for a buffer of `cap` slots, aligned for the next object.
    fn cellSize(cap: usize) usize {
        return std.mem.alignForward(usize, @sizeOf(ArrayBuffer) + cap * @sizeOf(Value), @alignOf(ArrayBuffer));
    }

    fn slice(self: *ArrayBuffer) []Value {
        const base: [*]u8 = @ptrCast(self);
        const items: [*]Value = @ptrCast(@alignCast(base + @sizeOf(ArrayBuffer)));
        return items[0..self.len];
    }

    fn push(self: *ArrayBuffer, heap: *Heap, v: Value) void {
        std.debug.assert(self.len < self.cap); // growth (spill to a bigger buffer) comes later
        const base: [*]u8 = @ptrCast(self);
        const items: [*]Value = @ptrCast(@alignCast(base + @sizeOf(ArrayBuffer)));
        // Store through the heap's write-barrier seam: this is a
        // reference-into-heap store (an element slot of the buffer), the kind a
        // generational plan must record. No-op under MarkSweep (see `Heap.writeRef`).
        heap.writeRef(Value.fromHeapPtr(self), &items[self.len], v);
        self.len += 1;
    }
};

/// A Class object. Fixed-size: its references beyond the header are `super`, the
/// `classpath` name, and `constants` — a heap reference to a `ConstTable` cell, or
/// `absent` until the first constant is defined. The method table adds one more.
pub const RClass = struct {
    header: ObjectHeader,
    super: Value,
    classpath: Value,
    constants: Value = Value.absent,

    pub const Constant = struct { name: SymbolId, value: Value };

    /// Slots in a class's first `ConstTable`. Small: most classes name a handful of
    /// constants, and the table grows (spills to a bigger cell) once that lands.
    const initial_const_cap: usize = 4;

    pub fn getName(_: *RClass) []const u8 {
        // FIXME: actually figure out the name
        return "Foo";
    }

    pub fn class2name(self: *RClass) []const u8 {
        return cast(RString, self.classpath).slice();
    }

    pub fn setClasspath(self: *RClass, classpath: Value) void {
        // FIXME: Writebarrier
        self.classpath = classpath;
    }

    /// Look up a constant by name, or `qnil` if this class defines none by that name.
    /// A binary search: `constSet` keeps the table sorted by `SymbolId`.
    pub fn constGet(self: *RClass, name: SymbolId) Value {
        if (!self.constants.isHeapObject()) return Value.qnil;
        return cast(ConstTable, self.constants).get(name) orelse Value.qnil;
    }

    pub fn constSet(self: *RClass, heap: *Heap, name: SymbolId, value: Value) !void {
        // Root self.  We're going to allocate stuff, and that could cause
        // self to move.  We need to temporarily root it, and then re-derive
        // later in case the pointer moves.
        var cls = Value.fromHeapPtr(self);
        var val = value;
        heap.pushTempRoot(&cls);
        heap.pushTempRoot(&val);
        defer {
            heap.popTempRoot();
            heap.popTempRoot();
        }

        if (!cast(RClass, cls).constants.isHeapObject()) {
            const table = try heap.newConstTable(initial_const_cap);
            // Re-derive `self` after the allocation, then repoint through the barrier.
            heap.writeRef(cls, &cast(RClass, cls).constants, table);
        }

        cast(ConstTable, cast(RClass, cls).constants).put(heap, name, val) catch |err| switch (err) {
            error.FullTable => {
                const grown = try cast(ConstTable, cast(RClass, cls).constants).grow(heap);
                // Re-derive the class after the allocation, then repoint (old class ->
                // young table) through the barrier.
                heap.writeRef(cls, &cast(RClass, cls).constants, grown);
                // Room now; the same insert cannot report `FullTable` again.
                cast(ConstTable, cast(RClass, cls).constants).put(heap, name, val) catch unreachable;
            },
        };
    }
};

// A class's constant table cell. Internal to the object model — `RClass` reaches it
// through its `constants` slot; nothing outside `object.zig` names the type.
const ConstTable = struct {
    header: ObjectHeader,
    len: usize,
    cap: usize,
    // `cap` inline `RClass.Constant` entries follow the header, addressed by offset.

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
        var old_val = Value.fromHeapPtr(self);
        heap.pushTempRoot(&old_val);
        defer heap.popTempRoot();

        const new_val = try heap.newConstTable(self.cap * 2);
        // Re-derive `self` after the allocation; nothing allocates from here on.
        const old = cast(ConstTable, old_val);
        const new = cast(ConstTable, new_val);
        // Bulk-copy into the fresh (youngest) cell: storing existing references into a
        // new object creates no old->young edge, so no per-entry write barrier.
        @memcpy(new.base()[0..old.len], old.slice());
        new.len = old.len;
        return new_val;
    }
};

pub const Heap = struct {
    pub const temp_root_cap: usize = 8;

    gc: *Gc,

    // Use temp roots when we need multiple allocations in Zig code.
    // See pushTempRoot
    temp_roots: [temp_root_cap]*Value = undefined,
    temp_root_len: usize = 0,

    pub fn init(gc: *Gc) Heap {
        return .{ .gc = gc };
    }

    /// Pin `slot` as a root for the duration of the enclosing allocation(s) —
    /// the invariant is that no heap object may be live across an `allocCell`
    /// unless it is reachable from a root (the frame env or a temp root). Pair
    /// every push with a `popTempRoot`, typically via `defer`.
    pub fn pushTempRoot(self: *Heap, slot: *Value) void {
        std.debug.assert(self.temp_root_len < temp_root_cap);
        self.temp_roots[self.temp_root_len] = slot;
        self.temp_root_len += 1;
    }

    pub fn popTempRoot(self: *Heap) void {
        std.debug.assert(self.temp_root_len > 0);
        self.temp_root_len -= 1;
    }

    /// Teardown. The `Gc` owns every object cell and frees them in its own `deinit`,
    /// and `temp_roots` is inline, so there is no memory to release here — only a
    /// registration to withdraw.
    pub fn deinit(self: *Heap) void {
        // Paired with a `Gc.registerHeap`, if the caller made one. A VM doesn't:
        // `VM.forEachRoot` walks these temp roots itself. Identity-checked on the way
        // out, so a heap going away cannot unroot one that registered after it.
        self.gc.unregisterHeap(self);
    }

    /// Allocate one raw object cell of `size` bytes from the collector — the
    /// seam between the object model and memory. `Gc.alloc` guarantees the
    /// 8-byte alignment `Value` requires and records the cell for reclamation;
    /// under MMTk it may collect first. The returned slice is the raw cell;
    /// callers write the header.
    fn allocCell(self: *Heap, size: usize) ![]u64 {
        return self.gc.alloc(size);
    }

    /// Store `value` into `slot` (a field of heap object `obj`), running the
    /// collector's write barrier — the mutation-side seam, paired with
    /// `allocCell`. Like allocation, it delegates to the `Gc`, so callers mutate
    /// through the heap and never touch the collector directly. No-op barrier
    /// under MarkSweep; see `Gc.writeRef`.
    pub fn writeRef(self: *Heap, obj: Value, slot: *Value, value: Value) void {
        self.gc.writeRef(obj, slot, value);
    }

    /// Ask for a collection — the hook behind `GC.start`. What that means depends on
    /// the backend: MMTk collects then and there, the Zig collector records the
    /// request. See `Gc.requestGc`.
    pub fn requestGc(self: *Heap) void {
        self.gc.requestGc();
    }

    /// `class` is passed in rather than looked up: the class table belongs to the VM,
    /// and the heap allocates cells. `Value.absent` makes a classless cell, which is
    /// what the collector's own tests want.
    pub fn newString(self: *Heap, bytes: []const u8, class: Value) !Value {
        // One cell holds the whole string: header + inline chars.
        const words = try self.allocCell(RString.cellSize(bytes.len));
        const obj: *RString = @ptrCast(words.ptr);
        obj.* = .{
            .header = .{ .bits = .{ .layout = .string }, .class = class },
            .len = bytes.len,
        };
        const dst: [*]u8 = @ptrFromInt(@intFromPtr(obj) + @sizeOf(RString));
        @memcpy(dst[0..bytes.len], bytes);
        return Value.fromHeapPtr(obj);
    }

    pub fn newClass(self: *Heap, classpath: Value, super: Value, class: Value) !Value {
        const words = try self.allocCell(@sizeOf(RClass));
        const cls: *RClass = @ptrCast(words.ptr);
        cls.* = .{
            .header = .{ .bits = .{ .layout = .class }, .class = class },
            .super = super,
            .classpath = classpath,
        };
        return Value.fromHeapPtr(cls);
    }

    /// A class's constant table, sized for `cap` entries. Classless (`absent`), like
    /// `ArrayBuffer`: it is an implementation detail of the class that holds it, not a
    /// Ruby object anything can name.
    pub fn newConstTable(self: *Heap, cap: usize) !Value {
        const words = try self.allocCell(ConstTable.cellSize(cap));
        const tbl: *ConstTable = @ptrCast(words.ptr);
        tbl.* = .{
            .header = .{ .bits = .{ .layout = .const_table } },
            .len = 0,
            .cap = cap,
        };
        return Value.fromHeapPtr(tbl);
    }

    pub fn newArray(self: *Heap, cap: usize, class: Value) !Value {
        // Two GC-managed cells: the element buffer and the array handle that
        // points at it. Allocate the buffer first — if the handle's cell then
        // fails, the buffer is a valid standalone garbage cell (reclaimed on the
        // next sweep or at deinit), never a half-formed object the collector
        // could trip over.
        const buf_words = try self.allocCell(ArrayBuffer.cellSize(cap));
        const buf: *ArrayBuffer = @ptrCast(buf_words.ptr);
        // Classless (`class` defaults to `absent`, CRuby's `klass == 0`): a buffer
        // is an implementation detail of the array holding it, not a Ruby object.
        // Nothing in Ruby can name one, and `classOf` on one is a bug rather than a
        // question with an answer.
        buf.* = .{ .header = .{ .bits = .{ .layout = .array_buffer } }, .len = 0, .cap = cap };

        var buf_val = Value.fromHeapPtr(buf);
        self.pushTempRoot(&buf_val); // Temp root so we can allocate
        defer self.popTempRoot();

        const arr_words = try self.allocCell(@sizeOf(RArray));
        const arr: *RArray = @ptrCast(arr_words.ptr);
        arr.header = .{ .bits = .{ .layout = .array }, .class = class };
        self.writeRef(Value.fromHeapPtr(arr), &arr.buf, buf_val);
        return Value.fromHeapPtr(arr);
    }
};

// ---- the two hooks MMTk needs from the VM ----

/// View a heap `Value` as a pointer to a concrete object type.
pub inline fn cast(comptime T: type, v: Value) *T {
    return @ptrCast(@alignCast(v.asHeapPtr()));
}

/// Recover the object header from any heap `Value`.
pub inline fn headerOf(v: Value) *ObjectHeader {
    std.debug.assert(v.isHeapObject());
    return cast(ObjectHeader, v);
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
        .class => @sizeOf(RClass),
        // Variable-length like the buffers above: header + inline constant entries.
        .const_table => ConstTable.cellSize(cast(ConstTable, v).cap),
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
        // will add one more slot here.
        .class => {
            const cls = cast(RClass, v);
            if (cls.super.isHeapObject()) visit(ctx, &cls.super);
            if (cls.classpath.isHeapObject()) visit(ctx, &cls.classpath);
            // The constant table keeps its values alive: a class holds its constants,
            // so tracing here is why a class-only constant is not swept.
            if (cls.constants.isHeapObject()) visit(ctx, &cls.constants);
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
        .string, .array, .array_buffer, .class, .const_table => {},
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

    const class = try heap.newClass(Value.qnil, Value.absent, Value.absent);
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
    try testing.expectEqual(Value.qnil, rclass.constGet(unknown));
}

test "a string is a heap object the header can identify and size" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const string_class = try heap.newClass(Value.qnil, Value.absent, Value.absent);
    const v = try heap.newString("hello", string_class);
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
    const string_class = try heap.newClass(Value.qnil, Value.absent, Value.absent);
    const my_string = try heap.newClass(Value.qnil, string_class, Value.absent);
    const v = try heap.newString("hello", my_string);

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

    const short = try heap.newString("hi", Value.absent);
    const long = try heap.newString("a considerably longer string", Value.absent);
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
    const string_class = try heap.newClass(Value.qnil, Value.absent, Value.absent);
    const v = try heap.newString("no refs of its own", string_class);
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

    const array_class = try heap.newClass(Value.qnil, Value.absent, Value.absent);
    const av = try heap.newArray(4, array_class);
    const arr = cast(RArray, av);

    // Two references, two immediates.
    arr.push(&heap, try heap.newString("a", Value.absent));
    arr.push(&heap, Value.fromInt(123));
    arr.push(&heap, try heap.newString("b", Value.absent));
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

test "an array is two cells: a fixed handle and a variable-length buffer" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const small = try heap.newArray(2, Value.absent);
    const big = try heap.newArray(64, Value.absent);

    // Object sizing is backend-agnostic: the handle is a fixed size; only the
    // buffer grows with capacity.
    try testing.expectEqual(@sizeOf(RArray), sizeOf(small));
    try testing.expectEqual(@sizeOf(RArray), sizeOf(big));
    try testing.expect(sizeOf(cast(RArray, big).buf) > sizeOf(cast(RArray, small).buf));
}
