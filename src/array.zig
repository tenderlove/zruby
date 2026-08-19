const std = @import("std");
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;
const Gc = @import("gc.zig").Gc;
const Heap = @import("heap.zig").Heap;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;

pub const RArray = struct {
    header: ObjectHeader,
    /// Heap reference to this array's `ArrayBuffer`.
    buf: Value,

    const initial_cap: usize = 4;

    const Self = @This();

    /// `Array.allocate`: an empty array belonging to the class it was handed.
    fn arrayAlloc(rt: *Runtime, class: Value) Error!Value {
        return RArray.init(&rt.heap, initial_cap, class);
    }

    /// `Array#length`
    fn arrayLength(_: *Runtime, recv: Value) Error!Value {
        return Value.fromInt(@intCast(recv.cast(Self).len()));
    }

    /// `Array#[]`
    fn arrayGet(_: *Runtime, recv: Value, index: Value) Error!Value {
        if (!index.isFixnum()) return error.NotImplemented;
        return recv.cast(Self).get(index.toInt());
    }

    pub fn initialize(rt: *Runtime) !void {
        try rt.defineAllocFunc(rt.cArray, arrayAlloc);
        try rt.defineMethod(rt.cArray, "length", arrayLength);
        try rt.defineMethod(rt.cArray, "[]", arrayGet);
    }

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

    pub fn get(self: *const RArray, idx: i64) Error!Value {
        var signed = idx;

        // A negative index counts back from the end, as in Ruby.
        if (signed < 0) signed += @intCast(self.len());
        if (signed < 0) return error.NotImplemented; // past the front -> IndexError, later

        const i: usize = @intCast(signed);

        if (i > self.len()) {
            return Value.qnil;
        } else {
            return self.buffer().get(i);
        }
    }

    pub fn put(self: *const RArray, heap: *Heap, idx: Value, v: Value) Error!Value {
        // Only integer indices for now; a Float or Range index is a later feature.
        if (!idx.isFixnum()) return error.NotImplemented;

        var signed = idx.toInt();
        // A negative index counts back from the end, as in Ruby.
        if (signed < 0) signed += @intCast(self.len());
        if (signed < 0) return error.NotImplemented; // past the front -> IndexError, later

        const i: usize = @intCast(signed);
        // Room for `i + 1` elements: index `i` needs slot `i` to exist.
        try self.buffer().ensureCapacity(heap, i + 1);
        self.buffer().put(heap, i, v);
        return v;
    }
};

pub const ArrayBuffer = struct {
    header: ObjectHeader,
    len: usize,
    cap: usize,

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

    pub fn ensureCapacity(self: *ArrayBuffer, heap: *Heap, size: usize) !void {
        _  = heap;
        if (self.cap < size) {
            return error.NotImplemented;
        }
    }

    pub fn get(self: *ArrayBuffer, idx: usize) Value {
        std.debug.assert(idx < self.len); // `ensureCapacity` is the caller's job
        std.debug.assert(idx >= 0);

        const base: [*]u8 = @ptrCast(self);
        const items: [*]Value = @ptrCast(@alignCast(base + @sizeOf(ArrayBuffer)));
        return items[idx];
    }

    pub fn put(self: *ArrayBuffer, heap: *Heap, idx: usize, v: Value) void {
        std.debug.assert(idx < self.cap); // `ensureCapacity` is the caller's job
        std.debug.assert(idx >= 0);

        const base: [*]u8 = @ptrCast(self);
        const items: [*]Value = @ptrCast(@alignCast(base + @sizeOf(ArrayBuffer)));
        // Writing past the end grows the array, filling the gap with nil (Ruby
        // semantics). nil is an immediate, so those slots need no write barrier.
        var i = self.len;
        while (i < idx) : (i += 1) items[i] = Value.qnil;
        heap.writeRef(Value.fromHeapPtr(self), &items[idx], v);
        if (idx + 1 > self.len) self.len = idx + 1;
    }
};

const testing = std.testing;
const RClass = @import("class.zig").RClass;
const RString = @import("string.zig").RString;
const vm_interp = @import("backends/vm/interpreter.zig");
const VM = vm_interp.VM;
const builtins = @import("builtins.zig");

test "an array points at its buffer; the buffer holds the elements" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const array_class = try RClass.init(&heap, Value.qnil, Value.absent, Value.absent);
    const av = try RArray.init(&heap, 4, array_class);
    const arr = av.cast(RArray);

    // Two references, two immediates.
    arr.push(&heap, try RString.init(&heap, "a", Value.absent));
    arr.push(&heap, Value.fromInt(123));
    arr.push(&heap, try RString.init(&heap, "b", Value.absent));
    arr.push(&heap, .qnil);

    const Counter = struct {
        fn f(c: *usize, slot: *Value) void {
            std.debug.assert(slot.isHeapObject());
            c.* += 1;
        }
    };

    // The array itself holds two references: its class, and its buffer.
    var refs: usize = 0;
    object.forEachReference(av, &refs, Counter.f);
    try testing.expectEqual(2, refs);

    // The buffer is the object that actually references the elements — two of
    // them, the immediates skipped. And *only* those two: a buffer is classless
    // (CRuby's `klass == 0`), so there is no class slot to report.
    var elems: usize = 0;
    object.forEachReference(arr.buf, &elems, Counter.f);
    try testing.expectEqual(2, elems);
    try testing.expect(!object.headerOf(arr.buf).class.isHeapObject());
}

test "an array is two cells: a fixed handle and a variable-length buffer" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const small = try RArray.init(&heap, 2, Value.absent);
    const big = try RArray.init(&heap, 64, Value.absent);

    // Object sizing is backend-agnostic: the handle is a fixed size; only the
    // buffer grows with capacity.
    try testing.expectEqual(@sizeOf(RArray), object.sizeOf(small));
    try testing.expectEqual(@sizeOf(RArray), object.sizeOf(big));
    try testing.expect(object.sizeOf(big.cast(RArray).buf) > object.sizeOf(small.cast(RArray).buf));
}

test "Array: we can make one" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem, "[].length");

    try testing.expectEqual(Value.fromInt(0), v);
}

test "array with literals" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem, "[1, 2, 3][1]");

    try testing.expectEqual(Value.fromInt(2), v);
}

test "array get last" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem, "[1, 2, 3][-1]");

    try testing.expectEqual(Value.fromInt(3), v);
}

test "array returns nil on oob" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem, "[][1]");

    try testing.expectEqual(Value.qnil, v);
}
