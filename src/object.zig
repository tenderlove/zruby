const std = @import("std");
const Value = @import("value.zig").Value;
const build_options = @import("build_options");

const backend = build_options.gc_backend;

pub const Gc = if (backend == .zig)
    @import("gc.zig").Gc
else
    @import("mmtk_gc.zig").Gc;

pub const Layout = enum(u8) {
    string,
    array,
    array_buffer,
    class,
    // bignum, object, hash, ... (later)
};

pub const ClassId = enum(u32) {
    // In `Heap.bootstrap`'s creation order. `Layout.class` objects, one heap cell
    // each, reachable by this id for the life of the heap.
    basic_object,
    object,
    module,
    class,
    string,
    array,
    integer,
    nil_class,
    true_class,
    false_class,

    /// The size of `Heap.classes`.
    pub const count: usize = @intFromEnum(ClassId.false_class) + 1;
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

    pub fn buffer(self: *const RArray) *ArrayBuffer {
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
        // Store through the heap's write-barrier seam: this is a
        // reference-into-heap store (an element slot of the buffer), the kind a
        // generational plan must record. No-op under MarkSweep (see `Heap.writeRef`).
        heap.writeRef(Value.fromHeapPtr(self), &items[self.len], v);
        self.len += 1;
    }
};

/// A Class object. Fixed-size; its one reference beyond the header is `super`.
/// The method table and the constant table will each add another.
pub const RClass = struct {
    header: ObjectHeader,
    super: Value = Value.absent,
    name: []const u8,
};

pub const Heap = struct {
    pub const temp_root_cap: usize = 8;

    gc: *Gc,

    // Use temp roots when we need multiple allocations in Zig code.
    // See pushTempRoot
    temp_roots: [temp_root_cap]*Value = undefined,
    temp_root_len: usize = 0,

    /// The classes the runtime has to be able to name: the bootstrap graph, one
    /// heap cell each, indexed by `ClassId`. Also the heap's **permanent root set**
    /// — the only classes that are permanently rooted, because these ten are the
    /// only ones the runtime itself holds. A user-defined or anonymous class never
    /// appears here; it is kept alive by its instances and its constant, and is
    /// collected when those go.
    ///
    /// Permanent because these are rooted for the life of the heap rather than for
    /// the extent of an `eval`. The VM's own root walker is installed by `VM.eval`
    /// and cleared on the way out (`gc_roots.setRootWalker`), so a collection
    /// forced with nothing executing sees no VM roots at all — and `Integer` has to
    /// survive that. This is the first root source that is not the VM, and the
    /// reason it cannot be.
    ///
    /// Empty until `bootstrap` runs; `class_count` is how much of it is live, so a
    /// heap mid-bootstrap roots exactly the cells it has made so far.
    classes: [ClassId.count]Value = undefined,
    class_count: usize = 0,

    pub fn init(gc: *Gc) Heap {
        return .{ .gc = gc };
    }

    /// Create the bootstrap class graph. A second phase rather than part of `init`
    /// for two reasons: it allocates, so it can fail, and it needs a settled
    /// `*Heap` to register as a root source — `init` returns by value, so `&self`
    /// inside it is a temporary. CRuby splits it the same way, and for the same
    /// reason `rb_call_inits` exists at all.
    ///
    /// **Must be called before any other allocation**, since every object's header
    /// names its class and `String` has to exist before the first string does.
    /// `newString`/`newArray` assert it.
    ///
    /// Two passes, mirroring `Init_class_hierarchy` (`class.c:1328`). Every cell is
    /// created *classless* — `class = .absent`, CRuby's `klass == 0` — because
    /// `Class` does not exist yet while the first cells are being allocated; the
    /// second pass points every one of them at it. That this is safe at all is the
    /// payoff of keeping `Layout` out of the class: `sizeOf` and `forEachReference`
    /// work on a cell that has no class, which is exactly the window pass 1 runs in.
    ///
    /// CRuby needs five `RBASIC_SET_CLASS` calls for the same job.
    pub fn bootstrap(self: *Heap) !void {
        std.debug.assert(self.class_count == 0);

        // Before the first allocation, not after: each `bootClass` below can
        // collect, and a class cell already made is reachable from nothing but
        // this table. `class_count` grows with the table, so a collection part-way
        // through roots exactly what exists.
        self.gc.registerHeap(self);

        // Pass 1: allocate, classless. A superclass's *cell* is read here, so each
        // one must already exist — hence the order, which is `Init_class_hierarchy`'s.
        try self.bootClass(.basic_object, null, "BasicObject");
        try self.bootClass(.object, .basic_object, "Object");
        try self.bootClass(.module, .object, "Module");
        try self.bootClass(.class, .module, "Class");
        try self.bootClass(.string, .object, "String");
        try self.bootClass(.array, .object, "Array");
        try self.bootClass(.integer, .object, "Integer");
        try self.bootClass(.nil_class, .object, "NilClass");
        try self.bootClass(.true_class, .object, "TrueClass");
        try self.bootClass(.false_class, .object, "FalseClass");
        std.debug.assert(self.class_count == ClassId.count);

        // Pass 2: every class is an instance of `Class`, `Class` included — the
        // knot, `Class.class == Class`.
        const class_class = self.classes[@intFromEnum(ClassId.class)];
        for (&self.classes) |*entry| {
            self.writeRef(entry.*, &headerOf(entry.*).class, class_class);
        }

        // Nothing left classless. CRuby maintains this invariant by hand across its
        // five `RBASIC_SET_CLASS` calls; here it is one assertion.
        for (self.classes) |cls| {
            std.debug.assert(headerOf(cls).class.raw() == class_class.raw());
        }
    }

    /// Allocate one class cell for `id` and record it in the table. Classless on
    /// purpose — see `bootstrap`. `super` is `null` only for `BasicObject`.
    fn bootClass(self: *Heap, id: ClassId, super: ?ClassId, name: []const u8) !void {
        std.debug.assert(self.class_count == @intFromEnum(id));
        const words = try self.allocCell(@sizeOf(RClass));
        const cls: *RClass = @ptrCast(words.ptr);
        cls.* = .{
            .header = .{ .bits = .{ .layout = .class } },
            .super = if (super) |s| self.classValue(s) else Value.absent,
            .name = name,
        };
        self.classes[@intFromEnum(id)] = Value.fromHeapPtr(cls);
        self.class_count += 1;
    }

    /// The class object named by `id`. Only valid once `bootstrap` has created it.
    pub fn classValue(self: *const Heap, id: ClassId) Value {
        std.debug.assert(@intFromEnum(id) < self.class_count);
        return self.classes[@intFromEnum(id)];
    }

    /// The class of any `Value` — CRuby's `rb_class_of`
    /// (`include/ruby/internal/globals.h:174`), and the same shape: a tag switch
    /// that reaches the header only for heap objects. Everything else has a class
    /// fixed at bootstrap, because an immediate has nowhere to store one — which is
    /// the entire reason `ClassId` and `classes` exist.
    pub fn classOf(self: *const Heap, v: Value) Value {
        // Fixnums first: the one case that is a bit pattern rather than a distinct
        // word, and the common one.
        if (v.isFixnum()) return self.classValue(.integer);
        if (v.isHeapObject()) {
            const cls = headerOf(v).class;
            // Only `ArrayBuffer` and a mid-bootstrap class cell are classless, and
            // neither is reachable from Ruby.
            std.debug.assert(cls.isHeapObject());
            return cls;
        }

        return switch (v) {
            .qnil => self.classValue(.nil_class),
            .qtrue => self.classValue(.true_class),
            .qfalse => self.classValue(.false_class),
            // `qundef` is not a Ruby object: it is the frame fill, and asking for
            // its class is a bug in the caller, not a case to answer.
            .qundef => unreachable,
            // What is left is the `absent` zero and the flonum (`010`) and Symbol
            // (`110`) tags `value.zig` reserves but nothing constructs yet. Those
            // two become `Float` and `Symbol` when they are built; `absent` never
            // had a class to report.
            _ => unreachable,
        };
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

    /// Teardown. The `Gc` owns every object cell and frees them in its own
    /// `deinit`, and both root sets are inline (`temp_roots`, `classes`), so there
    /// is no memory to release here — only a registration to withdraw.
    pub fn deinit(self: *Heap) void {
        // Paired with the `registerHeap` in `bootstrap`. Identity-checked on the
        // way out, so a heap going away cannot unroot one that registered after it.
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

    pub fn newString(self: *Heap, bytes: []const u8) !Value {
        std.debug.assert(self.class_count == ClassId.count); // `bootstrap` first
        // One cell holds the whole string: header + inline chars.
        const words = try self.allocCell(RString.cellSize(bytes.len));
        const obj: *RString = @ptrCast(words.ptr);
        obj.* = .{
            .header = .{ .bits = .{ .layout = .string }, .class = self.classValue(.string) },
            .len = bytes.len,
        };
        const dst: [*]u8 = @ptrFromInt(@intFromPtr(obj) + @sizeOf(RString));
        @memcpy(dst[0..bytes.len], bytes);
        return Value.fromHeapPtr(obj);
    }

    /// Create a class. The runtime path behind `Class.new` and `class Foo; end`, and
    /// unlike `bootClass` it makes an ordinary object: rooted by whoever holds it,
    /// collected when nobody does. `name` is `""` for an anonymous class.
    ///
    /// Nothing registers it anywhere. That is the point — a class the runtime does
    /// not have to be able to name is a class the runtime does not have to keep.
    pub fn newClass(self: *Heap, name: []const u8, super: Value) !Value {
        std.debug.assert(self.class_count == ClassId.count); // `bootstrap` first
        const words = try self.allocCell(@sizeOf(RClass));
        const cls: *RClass = @ptrCast(words.ptr);
        cls.* = .{
            .header = .{ .bits = .{ .layout = .class }, .class = self.classValue(.class) },
            .super = super,
            .name = name,
        };
        return Value.fromHeapPtr(cls);
    }

    pub fn newArray(self: *Heap, cap: usize) !Value {
        std.debug.assert(self.class_count == ClassId.count); // `bootstrap` first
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
        arr.header = .{ .bits = .{ .layout = .array }, .class = self.classValue(.array) };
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
        // and the constant table will each add a slot here.
        .class => {
            const cls = cast(RClass, v);
            if (cls.super.isHeapObject()) visit(ctx, &cls.super);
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
        .string, .array, .array_buffer, .class => {},
    }
}

const testing = std.testing;

test "a string is a heap object the header can identify and size" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();
    try heap.bootstrap();

    const v = try heap.newString("hello");
    try testing.expect(v.isHeapObject());
    try testing.expectEqual(Layout.string, headerOf(v).bits.layout);
    try testing.expectEqual(RString.cellSize("hello".len), sizeOf(v));
    // Layout and class are separate fields that happen to agree for a direct
    // instance of `String`. A subclass is where they part; see the test below.
    try testing.expectEqual(heap.classValue(.string), headerOf(v).class);

    try testing.expectEqualStrings("hello", cast(RString, v).slice());
}

test "the bootstrap graph, including the knot Class.class == Class" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();
    try heap.bootstrap();

    // Every class is an instance of `Class` — `Class` included. That last one is the
    // knot `Init_class_hierarchy` has to tie with a second pass, because the object
    // that has to be its own class does not exist while it is being made.
    try testing.expectEqual(heap.classValue(.class), heap.classOf(heap.classValue(.class)));
    // Nothing was left classless when pass 2 finished, which is the invariant CRuby
    // maintains by hand across five `RBASIC_SET_CLASS` calls.
    for (heap.classes) |cls| {
        try testing.expectEqual(heap.classValue(.class), heap.classOf(cls));
        try testing.expectEqual(Layout.class, headerOf(cls).bits.layout);
    }

    // The ancestry. `Class < Module < Object < BasicObject`, and `BasicObject` is
    // where it stops — the only class with no superclass at all.
    const super = struct {
        fn of(h: *const Heap, id: ClassId) Value {
            return cast(RClass, h.classValue(id)).super;
        }
    }.of;
    try testing.expectEqual(Value.absent, super(&heap, .basic_object));
    try testing.expectEqual(heap.classValue(.basic_object), super(&heap, .object));
    try testing.expectEqual(heap.classValue(.object), super(&heap, .module));
    try testing.expectEqual(heap.classValue(.module), super(&heap, .class));
    for ([_]ClassId{ .string, .array, .integer, .nil_class, .true_class, .false_class }) |id| {
        try testing.expectEqual(heap.classValue(.object), super(&heap, id));
    }
}

test "classOf answers for every kind of Value, immediates included" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();
    try heap.bootstrap();

    // A switch rather than a list of asserts, so a class added to `ClassId` is a
    // compile error here until someone decides what `Value` reaches it. The
    // bootstrap classes that are not the class of any *immediate* are the ones whose
    // instances have a header to read, and `.class` covers the class objects.
    for (std.enums.values(ClassId)) |id| {
        const v: Value = switch (id) {
            .integer => Value.fromInt(-7),
            .nil_class => .qnil,
            .true_class => .qtrue,
            .false_class => .qfalse,
            .string => try heap.newString("x"),
            .array => try heap.newArray(1),
            // Not the class of anything an expression can produce yet: `Object.new`,
            // `Module.new` and instances of `BasicObject` need an allocator per class,
            // which arrives with `class Foo; end`. A class object stands in, and its
            // class is `Class` — checked in the bootstrap-graph test above.
            .basic_object, .object, .module, .class => continue,
        };
        try testing.expectEqual(heap.classValue(id), heap.classOf(v));
    }

    // Fixnum classification is a bit-pattern test, not a word comparison, so check
    // more than one — including the boundaries, where a shifted sign bit would show.
    for ([_]i64{ 0, 1, -1, Value.FIXNUM_MAX, Value.FIXNUM_MIN }) |i| {
        try testing.expectEqual(heap.classValue(.integer), heap.classOf(Value.fromInt(i)));
    }
}

test "layout and class are independent: a String subclass still sizes and scans as a string" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();
    try heap.bootstrap();

    // The shape `class MyString < String` produces, hand-built because nothing
    // compiles a class definition yet: `layout = .string`, but a class of its own.
    // This is the case the design exists for — the collector must answer from
    // `bits.layout` alone and never consult `class`.
    const v = try heap.newString("hello");
    const my_string = try heap.newClass("MyString", heap.classValue(.string));
    headerOf(v).class = my_string;

    try testing.expectEqual(RString.cellSize("hello".len), sizeOf(v));
    try testing.expectEqualStrings("hello", cast(RString, v).slice());
    try testing.expectEqual(my_string, heap.classOf(v));
    try testing.expectEqual(heap.classValue(.string), cast(RClass, my_string).super);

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
    try heap.bootstrap();

    const short = try heap.newString("hi");
    const long = try heap.newString("a considerably longer string");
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
    try heap.bootstrap();

    // The chars are raw bytes, so a string holds nothing of its own to trace — but
    // every object references its class, and that slot is reported before the
    // per-layout switch is even reached.
    const v = try heap.newString("no refs of its own");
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
    try heap.bootstrap();

    const av = try heap.newArray(4);
    const arr = cast(RArray, av);

    // Two references, two immediates.
    arr.push(&heap, try heap.newString("a"));
    arr.push(&heap, Value.fromInt(123));
    arr.push(&heap, try heap.newString("b"));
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
    try heap.bootstrap();

    const small = try heap.newArray(2);
    const big = try heap.newArray(64);

    // Object sizing is backend-agnostic: the handle is a fixed size; only the
    // buffer grows with capacity.
    try testing.expectEqual(@sizeOf(RArray), sizeOf(small));
    try testing.expectEqual(@sizeOf(RArray), sizeOf(big));
    try testing.expect(sizeOf(cast(RArray, big).buf) > sizeOf(cast(RArray, small).buf));
}
