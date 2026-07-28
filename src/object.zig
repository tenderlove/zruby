const std = @import("std");
const Value = @import("value.zig").Value;
const build_options = @import("build_options");

/// Which collector owns runtime memory. `.zig` (default) is the in-tree
/// mark-sweep collector; `.mmtk` routes allocation through MMTk. Resolved at
/// comptime so the unused backend costs nothing.
const backend = build_options.gc_backend;

/// The collector that owns runtime memory, selected at comptime. `Heap` holds a
/// `*Gc` and asks it for cells (`allocCell` → `gc.alloc`); the collector owns
/// the sweep list and reclaims them. Importing the type here (rather than
/// switching on `backend` at each allocation) is what makes allocation
/// backend-agnostic. Re-exported as `object.Gc` so the VM and the tests name one
/// definition rather than switching on `backend` themselves.
pub const Gc = if (backend == .zig)
    @import("gc.zig").Gc
else
    @import("mmtk_gc.zig").Gc;

/// Identifies a heap object's layout. Today this is a small tag; it will grow
/// into a `*Class` pointer (carrying the method table and instance shape) once
/// the class model exists. It lives in the object header so the collector can
/// size and scan any object given only its address.
pub const ObjectType = enum(u8) {
    string,
    array,
    array_buffer,
    // bignum, object, class, hash, ... (later)
};

/// The common prefix of every heap object: one word, 8-byte aligned, so a
/// `Value` heap pointer (tag `000`) points straight at it.
///
/// Note what is deliberately *not* here: MMTk's own GC metadata (mark bit, and
/// a forwarding word for moving plans). We let MMTk keep those in **side
/// metadata**, so this header stays pure VM state and we never have to reserve
/// bits for the collector. `flags` is reserved for VM-level bits (frozen, etc.).
pub const ObjectHeader = packed struct(u64) {
    type: ObjectType,
    flags: u8 = 0,
    _reserved: u48 = 0,
};

/// A String object. The character bytes are stored **inline**, immediately
/// after this header, in the same heap cell — so a string is a single
/// variable-length object: the cell is `@sizeOf(RString) + len` bytes. This is
/// what MMTk is built for: the collector copies/reclaims the chars along with
/// the cell (no separate buffer, no finalizer to free one), and it learns the
/// size from `sizeOf` (its `ObjectModel::get_current_size`).
///
/// Zig has no flexible-array member, so the trailing bytes are addressed by
/// offset from the object rather than a struct field.
///
/// (Mutable/growable strings that outgrow their cell will spill to a separate
/// GC-managed buffer object later — CRuby's embed-then-heap split. `len`-only
/// for now keeps immutable literals simple.)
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

/// An Array object: a small, fixed-size *handle* whose only field is a
/// reference to its element storage. Splitting the elements into a separate
/// `ArrayBuffer` (CRuby's `RArray` / `RARRAY_PTR` split) means the array's
/// address — its identity — never changes, even when growth forces the elements
/// into a larger buffer. Every `Value` aliasing the array keeps working; only
/// the `buf` field is repointed. The buffer is itself a GC-managed cell, so
/// there is no off-heap allocation to free and no finalizer.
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

/// The element storage for an Array: a variable-length cell holding `Value`
/// slots inline, exactly like `RString` holds chars inline — but its payload is
/// *references*, so unlike a string the collector must **scan** it (see
/// `forEachReference`). It is fully self-describing (`len`/`cap` live here), so
/// it can be sized and traced on its own, with no help from the owning array.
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

    /// Teardown. The `Gc` owns every object cell and frees them in its own
    /// `deinit`, so the heap itself owns nothing to release here (the temp-root
    /// scope is inline). A method is kept for symmetry and so a future off-GC
    /// field on `Heap` has a home to be freed from.
    pub fn deinit(self: *Heap) void {
        _ = self;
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
        // One cell holds the whole string: header + inline chars.
        const words = try self.allocCell(RString.cellSize(bytes.len));
        const obj: *RString = @ptrCast(words.ptr);
        obj.* = .{ .header = .{ .type = .string }, .len = bytes.len };
        const dst: [*]u8 = @ptrFromInt(@intFromPtr(obj) + @sizeOf(RString));
        @memcpy(dst[0..bytes.len], bytes);
        return Value.fromHeapPtr(obj);
    }

    pub fn newArray(self: *Heap, cap: usize) !Value {
        // Two GC-managed cells: the element buffer and the array handle that
        // points at it. Allocate the buffer first — if the handle's cell then
        // fails, the buffer is a valid standalone garbage cell (reclaimed on the
        // next sweep or at deinit), never a half-formed object the collector
        // could trip over.
        const buf_words = try self.allocCell(ArrayBuffer.cellSize(cap));
        const buf: *ArrayBuffer = @ptrCast(buf_words.ptr);
        buf.* = .{ .header = .{ .type = .array_buffer }, .len = 0, .cap = cap };

        var buf_val = Value.fromHeapPtr(buf);
        self.pushTempRoot(&buf_val); // Temp root so we can allocate
        defer self.popTempRoot();

        const arr_words = try self.allocCell(@sizeOf(RArray));
        const arr: *RArray = @ptrCast(arr_words.ptr);
        arr.header = .{ .type = .array };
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
    return switch (headerOf(v).type) {
        // Variable-length: header + inline chars/slots. This is why
        // `get_current_size` exists — the size isn't a compile-time constant.
        .string => RString.cellSize(cast(RString, v).len),
        .array_buffer => ArrayBuffer.cellSize(cast(ArrayBuffer, v).cap),
        // The array handle is a fixed two-word cell; its elements live in the
        // separately-sized buffer above.
        .array => @sizeOf(RArray),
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
    switch (headerOf(v).type) {
        .string => {}, // raw bytes — nothing to trace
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
    switch (headerOf(v).type) {
        .string, .array, .array_buffer => {},
    }
}

const testing = std.testing;

test "a string is a heap object the header can identify and size" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const v = try heap.newString("hello");
    try testing.expect(v.isHeapObject());
    try testing.expectEqual(ObjectType.string, headerOf(v).type);
    try testing.expectEqual(RString.cellSize("hello".len), sizeOf(v));

    try testing.expectEqualStrings("hello", cast(RString, v).slice());
}

test "string chars are inline: cell size grows with length" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const short = try heap.newString("hi");
    const long = try heap.newString("a considerably longer string");
    try testing.expect(sizeOf(long) > sizeOf(short));
    try testing.expectEqual(RString.cellSize(2), sizeOf(short));

    // The chars sit immediately after the header, in the same cell.
    const s = cast(RString, short);
    const at_offset: [*]const u8 = @ptrFromInt(@intFromPtr(s) + @sizeOf(RString));
    try testing.expectEqualStrings("hi", at_offset[0..s.len]);
}

test "strings report no references to trace" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const v = try heap.newString("no refs here");
    var count: usize = 0;
    forEachReference(v, &count, struct {
        fn f(c: *usize, _: *Value) void {
            c.* += 1;
        }
    }.f);
    try testing.expectEqual(0, count);
}

test "an array points at its buffer; the buffer holds the elements" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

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

    // The array itself holds exactly one reference: its buffer.
    var refs: usize = 0;
    forEachReference(av, &refs, Counter.f);
    try testing.expectEqual(1, refs);

    // The buffer is the object that actually references the elements — two of
    // them, the immediates skipped.
    var elems: usize = 0;
    forEachReference(arr.buf, &elems, Counter.f);
    try testing.expectEqual(2, elems);
}

test "an array is two cells: a fixed handle and a variable-length buffer" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const small = try heap.newArray(2);
    const big = try heap.newArray(64);

    // Object sizing is backend-agnostic: the handle is a fixed size; only the
    // buffer grows with capacity.
    try testing.expectEqual(@sizeOf(RArray), sizeOf(small));
    try testing.expectEqual(@sizeOf(RArray), sizeOf(big));
    try testing.expect(sizeOf(cast(RArray, big).buf) > sizeOf(cast(RArray, small).buf));
}
