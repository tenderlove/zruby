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

    /// `Array#<<`
    fn arrayPush(rt: *Runtime, recv: Value, v: Value) Error!Value {
        if (recv.isFrozen()) return rt.raiseFrozen(recv);
        const scope = rt.heap.scope();
        defer scope.release();
        const held = scope.holdRef(recv);
        try held.get().cast(Self).push(&rt.heap, v);
        return held.get();
    }

    /// `Array#dup`: a shallow, mutable copy.
    fn arrayDup(rt: *Runtime, recv: Value) Error!Value {
        return RArray.dup(&rt.heap, recv);
    }

    /// `Array#pop`: remove and return the last element, or nil when empty.
    fn arrayPop(rt: *Runtime, recv: Value) Error!Value {
        if (recv.isFrozen()) return rt.raiseFrozen(recv);
        const buf = recv.cast(Self).buffer();
        if (buf.len == 0) return Value.qnil;
        const last = buf.get(buf.len - 1);
        buf.len -= 1;
        return last;
    }

    /// `Array#[]=`
    fn arraySet(rt: *Runtime, recv: Value, index: Value, v: Value) Error!Value {
        if (recv.isFrozen()) return rt.raiseFrozen(recv);
        return recv.cast(Self).put(&rt.heap, index, v);
    }

    /// `Array#delete`
    fn arrayDelete(rt: *Runtime, recv: Value, item: Value) Error!Value {
        const scope = rt.heap.scope();
        defer scope.release();
        const arr = scope.hold(Self, recv);
        const target = scope.holdRef(item);
        const last = scope.holdRef(Value.qnil);
        var found = false;

        var src: usize = 0;
        var dst: usize = 0;
        while (src < arr.ptr().len()) : (src += 1) {
            const elem = scope.holdRef(arr.ptr().buffer().get(src));
            if (try rt.equal(elem.get(), target.get())) {
                // Checked here, not up front: a miss on a frozen array is legal.
                if (arr.get().isFrozen()) return rt.raiseFrozen(arr.get());
                last.set(elem.get());
                found = true;
                continue;
            }
            if (dst != src) arr.ptr().buffer().put(&rt.heap, dst, elem.get());
            dst += 1;
        }

        if (!found) return Value.qnil;
        arr.ptr().buffer().truncate(dst);
        return last.get();
    }

    /// `Array#include?`
    fn arrayIncludes(rt: *Runtime, recv: Value, item: Value) Error!Value {
        const scope = rt.heap.scope();
        defer scope.release();
        const arr = scope.hold(Self, recv);
        const target = scope.holdRef(item);

        var i: usize = 0;
        while (i < arr.ptr().len()) : (i += 1) {
            const elem = scope.holdRef(arr.ptr().buffer().get(i));
            if (try rt.equal(elem.get(), target.get())) return Value.qtrue;
        }
        return Value.qfalse;
    }

    pub fn initialize(rt: *Runtime) !void {
        try rt.defineAllocFunc(rt.cArray, arrayAlloc);
        try rt.defineMethod(rt.cArray, "length", arrayLength);
        try rt.defineMethod(rt.cArray, "[]", arrayGet);
        try rt.defineMethod(rt.cArray, "[]=", arraySet);
        try rt.defineMethod(rt.cArray, "<<", arrayPush);
        try rt.defineMethod(rt.cArray, "dup", arrayDup);
        try rt.defineMethod(rt.cArray, "pop", arrayPop);
        try rt.defineMethod(rt.cArray, "delete", arrayDelete);
        try rt.defineMethod(rt.cArray, "include?", arrayIncludes);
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

    pub fn dup(mem: *Heap, src: Value) !Value {
        const scope = mem.scope();
        defer scope.release();
        const from = scope.hold(Self, src);
        const n = from.ptr().len();

        // Presize to exactly `n` so copying the elements never reallocates the
        // destination buffer — the run of `pushPresized`s stays allocation-free.
        const out = scope.hold(Self, try RArray.init(mem, n, from.ptr().header.class));
        var i: usize = 0;
        while (i < n) : (i += 1) {
            out.ptr().pushPresized(mem, from.ptr().buffer().get(i));
        }
        return out.get();
    }

    fn buffer(self: *const RArray) *ArrayBuffer {
        return @ptrCast(@alignCast(self.buf.asHeapPtr()));
    }

    pub fn slice(self: *const RArray) []Value {
        return self.buffer().slice();
    }

    pub fn push(self: *const RArray, heap: *Heap, v: Value) !void {
        const scope = heap.scope();
        defer scope.release();
        const arr = scope.hold(RArray, Value.fromHeapPtr(@constCast(self)));
        const hv = scope.holdRef(v);

        try arr.ptr().ensureCapacity(heap, arr.ptr().len() + 1);
        arr.ptr().buffer().push(heap, hv.get());
    }

    /// Append without growing: the caller sized the array with `init`. Allocates
    /// nothing — unlike `push`, which may reallocate the buffer — so a walk over some
    /// other object's storage stays valid across a run of these.
    pub fn pushPresized(self: *const RArray, heap: *Heap, v: Value) void {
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

        if (i >= self.len()) {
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

        const scope = heap.scope();
        defer scope.release();
        const arr = scope.hold(RArray, Value.fromHeapPtr(@constCast(self)));
        const hv = scope.holdRef(v);

        // Room for `i + 1` elements: index `i` needs slot `i` to exist.
        try arr.ptr().ensureCapacity(heap, i + 1);
        // Re-derive: growth (and rooting `v`) may have collected and moved cells.
        arr.ptr().buffer().put(heap, i, hv.get());
        return hv.get();
    }

    fn ensureCapacity(self: *const RArray, heap: *Heap, min_cap: usize) !void {
        if (self.buffer().cap >= min_cap) return;

        const scope = heap.scope();
        defer scope.release();
        const arr = scope.hold(RArray, Value.fromHeapPtr(@constCast(self)));

        var new_cap: usize = @max(arr.ptr().buffer().cap, 1);
        while (new_cap < min_cap) new_cap *= 2;

        // Allocating the fresh buffer may collect and move `arr`, so read the old
        // buffer's contents only after re-deriving through the handle.
        const fresh = scope.holdRef(try ArrayBuffer.init(heap, new_cap));
        const src = arr.ptr().buffer();
        const dst = fresh.get().cast(ArrayBuffer);
        for (src.slice(), 0..) |elem, i| {
            heap.writeRef(fresh.get(), &dst.items()[i], elem);
        }
        dst.len = src.len;

        heap.writeRef(arr.get(), &arr.ptr().buf, fresh.get());
    }

    pub fn builtinAryAtEnd(_: *Runtime, args: []const Value) Error!Value {
        const recv = args[0];
        const index = args[1];
        if (recv.cast(Self).len() == index.toInt()) {
            return Value.qtrue;
        } else {
            return Value.qfalse;
        }
    }

    pub fn builtinAryAt(_: *Runtime, args: []const Value) Error!Value {
        const recv = args[0];
        const index = args[1];
        return recv.cast(Self).get(index.toInt());
    }

    /// `Primitive.rb_builtin_ary_push(ary, v)` — append without method dispatch,
    /// so a monkeypatched `Array#<<` can't corrupt it. The compiler emits this to
    /// fold trailing args onto a splat Array (`foo(1, *a, 2)`), always on a fresh
    /// dup, so no frozen check is needed.
    pub fn builtinAryPush(rt: *Runtime, args: []const Value) Error!Value {
        const scope = rt.heap.scope();
        defer scope.release();
        const arr = scope.hold(Self, args[0]);
        try arr.ptr().push(&rt.heap, args[1]);
        return arr.get();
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

    inline fn items(self: *ArrayBuffer) [*]Value {
        const base: [*]u8 = @ptrCast(self);
        return @ptrCast(@alignCast(base + @sizeOf(ArrayBuffer)));
    }

    pub fn slice(self: *ArrayBuffer) []Value {
        return self.items()[0..self.len];
    }

    pub fn push(self: *ArrayBuffer, heap: *Heap, v: Value) void {
        std.debug.assert(self.len < self.cap);
        heap.writeRef(Value.fromHeapPtr(self), &self.items()[self.len], v);
        self.len += 1;
    }

    pub fn truncate(self: *ArrayBuffer, new_len: usize) void {
        std.debug.assert(new_len <= self.len);
        const slots = self.items();
        var i = new_len;
        while (i < self.len) : (i += 1) slots[i] = Value.qnil;
        self.len = new_len;
    }

    pub fn get(self: *ArrayBuffer, idx: usize) Value {
        std.debug.assert(idx < self.len); // bounds-checking is the caller's job
        return self.items()[idx];
    }

    pub fn put(self: *ArrayBuffer, heap: *Heap, idx: usize, v: Value) void {
        std.debug.assert(idx < self.cap); // `RArray.ensureCapacity` is the caller's job

        const slots = self.items();
        // Writing past the end grows the array, filling the gap with nil (Ruby
        // semantics). nil is an immediate, so those slots need no write barrier.
        var i = self.len;
        while (i < idx) : (i += 1) slots[i] = Value.qnil;
        heap.writeRef(Value.fromHeapPtr(self), &slots[idx], v);
        if (idx + 1 > self.len) self.len = idx + 1;
    }
};

const testing = std.testing;
const RClass = @import("class.zig").RClass;
const RString = @import("string.zig").RString;
const vm_interp = @import("backends/vm/interpreter.zig");
const VM = vm_interp.VM;

test "Array#delete removes every match and answers with the last one removed" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\x = [1, 2, 1, 3, 1]
        \\removed = x.delete(1)
        \\[removed, x.length, x[0], x[1]]
    );
    const arr = v.cast(RArray);
    try testing.expectEqual(Value.fromInt(1), try arr.get(0));
    try testing.expectEqual(Value.fromInt(2), try arr.get(1));
    try testing.expectEqual(Value.fromInt(2), try arr.get(2));
    try testing.expectEqual(Value.fromInt(3), try arr.get(3));
}

test "Array#delete compares with == , not identity" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Two distinct String objects with equal contents: identity would miss.
    const v = try vm.evalString(mem,
        \\x = ["ab"]
        \\removed = x.delete("a" + "b")
        \\[x.length, removed == "ab"]
    );
    const arr = v.cast(RArray);
    try testing.expectEqual(Value.fromInt(0), try arr.get(0));
    try testing.expectEqual(Value.qtrue, try arr.get(1));
}

test "Array#delete answers nil on a miss, leaving the array alone" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\x = [1, 2]
        \\[x.delete(9), x.length]
    );
    const arr = v.cast(RArray);
    try testing.expectEqual(Value.qnil, try arr.get(0));
    try testing.expectEqual(Value.fromInt(2), try arr.get(1));
}

test "Array#delete raises on a frozen array only when it would remove something" {
    const rt = try runtime.bootedRuntime(testing.allocator);
    defer rt.deinit();

    const scope = rt.heap.scope();
    defer scope.release();
    const arr = scope.holdRef(try rt.newArray(2));
    _ = try rt.callRuby(arr.get(), "<<", &.{Value.fromInt(1)});
    arr.get().freeze();

    // A miss changes nothing, so it is not a modification.
    try testing.expectEqual(Value.qnil, try rt.callRuby(arr.get(), "delete", &.{Value.fromInt(2)}));
    try runtime.expectRaised(rt, &rt.eFrozenError, "can't modify frozen Array", rt.callRuby(arr.get(), "delete", &.{Value.fromInt(1)}));
    try testing.expectEqual(Value.fromInt(1), try rt.callRuby(arr.get(), "length", &.{}));
}

test "Array#include? searches by ==" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\x = [1, "ab", 3]
        \\[x.include?("a" + "b"), x.include?(2), [].include?(nil)]
    );
    const arr = v.cast(RArray);
    try testing.expectEqual(Value.qtrue, try arr.get(0));
    try testing.expectEqual(Value.qfalse, try arr.get(1));
    try testing.expectEqual(Value.qfalse, try arr.get(2));
}

test "a frozen array raises FrozenError from every mutator" {
    const rt = try runtime.bootedRuntime(testing.allocator);
    defer rt.deinit();

    const scope = rt.heap.scope();
    defer scope.release();
    const arr = scope.holdRef(try rt.newArray(2));
    _ = try rt.callRuby(arr.get(), "<<", &.{Value.fromInt(1)});
    arr.get().freeze();

    // Every method that writes checks, so freezing is not defeated by picking the
    // other one. A read still works.
    try runtime.expectRaised(rt, &rt.eFrozenError, "can't modify frozen Array", rt.callRuby(arr.get(), "<<", &.{Value.fromInt(2)}));
    try runtime.expectRaised(rt, &rt.eFrozenError, "can't modify frozen Array", rt.callRuby(arr.get(), "[]=", &.{ Value.fromInt(0), Value.fromInt(9) }));
    try testing.expectEqual(Value.fromInt(1), try rt.callRuby(arr.get(), "[]", &.{Value.fromInt(0)}));
    try testing.expectEqual(Value.fromInt(1), try rt.callRuby(arr.get(), "length", &.{}));
}

test "an array points at its buffer; the buffer holds the elements" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const array_class = try RClass.init(&heap, Value.qnil, Value.absent, Value.absent);
    const av = try RArray.init(&heap, 4, array_class);
    const arr = av.cast(RArray);

    // Two references, two immediates.
    try arr.push(&heap, try RString.init(&heap, "a", Value.absent));
    try arr.push(&heap, Value.fromInt(123));
    try arr.push(&heap, try RString.init(&heap, "b", Value.absent));
    try arr.push(&heap, .qnil);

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
    try testing.expect(!arr.buf.header().class.isHeapObject());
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

test "an array grows past its initial capacity, preserving its elements" {
    var gc = Gc.init(testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    // Hold the array in a handle: growing it allocates, which may collect and
    // move the cell, so a raw `Value` copy would go stale mid-loop.
    const scope = heap.scope();
    defer scope.release();
    const arr = scope.hold(RArray, try RArray.init(&heap, RArray.initial_cap, Value.absent));
    const start_buf = arr.ptr().buf;

    // Push well past the initial capacity, exercising the barriered copy into
    // each successively larger buffer.
    var i: i64 = 0;
    while (i < 100) : (i += 1) {
        try arr.ptr().push(&heap, Value.fromInt(i));
    }

    // The array grew: same handle, but a fresh (larger) buffer.
    try testing.expectEqual(@as(usize, 100), arr.ptr().len());
    try testing.expect(arr.ptr().buffer().cap >= 100);
    try testing.expect(arr.ptr().buf.raw() != start_buf.raw());

    // Every element survived the reallocation, in order.
    i = 0;
    while (i < 100) : (i += 1) {
        try testing.expectEqual(Value.fromInt(i), try arr.ptr().get(i));
    }
    try testing.expectEqual(Value.qnil, try arr.ptr().get(100));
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

test "array push works" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem, "x = []; x << 1; x[0] + x.length");

    try testing.expectEqual(Value.fromInt(2), v);
}

test "array index assignment returns the assigned value" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem, "x = []; x[0] = 42");

    try testing.expectEqual(Value.fromInt(42), v);
}

test "array index assignment grows the array, filling the gap with nil" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Assigning past the end grows well beyond the initial capacity of 4.
    const v = try vm.evalString(mem, "x = []; x[10] = 7; x[10] + x.length");

    try testing.expectEqual(Value.fromInt(18), v); // 7 + length 11
}
