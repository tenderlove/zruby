//! Handle scopes.
//!
//! This is for rooting references in Zig code when we need to allocat things.
//! Heap objects can move any time allocCell is called, so we need to access
//! them through a handle.

const std = @import("std");
const Value = @import("value.zig").Value;
const Heap = @import("heap.zig").Heap;

/// A rooted reference to a `T`. Copyable and register-sized: every call site
/// that has a handle already has the `*Heap` in a register, so reaching the slot
/// is an add and a load.
pub fn Local(comptime T: type) type {
    return struct {
        heap: *Heap,
        index: u32,

        const Self = @This();

        inline fn slotPtr(self: Self) *Value {
            // Reading a handle after its scope released names a slot that a later
            // scope is free to reuse. The released slot sits above the live length,
            // so this catches the common shape of that bug.
            const stack = self.heap.handleStack();
            std.debug.assert(self.index < stack.len);
            return &stack.handles[self.index];
        }

        /// The current value. Re-read on every call — that is the point.
        pub inline fn get(self: Self) Value {
            return self.slotPtr().*;
        }

        /// The current object pointer. Valid until the next allocation; call this
        /// again afterwards rather than hoisting the result past one.
        pub inline fn ptr(self: Self) *T {
            return self.slotPtr().cast(T);
        }

        /// Repoint the handle. Not a write barrier: the handle stack is a precise
        /// root set walked in full every collection, so it holds no edge the
        /// collector could miss.
        pub inline fn set(self: Self, v: Value) void {
            self.slotPtr().* = v;
        }
    };
}

/// A handle held only to keep something alive, with no typed access. `ptr()`
/// exists on it but is not useful; use `get()`.
pub const Ref = Local(anyopaque);

/// A `K`/`V` in a generic container, which may or may not be a reference. When
/// it is, it lives in a handle slot; when it isn't, it is the plain copy and
/// costs nothing. Lets `Hash(K, V)` root uniformly instead of branching on
/// `comptime K == Value` at both the push and the pop.
pub fn Held(comptime T: type) type {
    if (T == Value) return Ref;
    return struct {
        v: T,

        pub inline fn get(self: @This()) T {
            return self.v;
        }
    };
}

/// A group of handles released together. Nestable: `release` restores the mark,
/// dropping every handle this scope made and none an outer scope made. Obtain
/// one with `Heap.scope` and pair it with a `defer`:
///
/// ```zig
/// const scope = mem.scope();
/// defer scope.release();
/// const cls = scope.holdRef(class);
///
/// const words = try mem.allocCell(...);   // may collect, and may move the class
/// header.class = cls.get();               // reads what the collector left behind
/// ```
pub const Scope = struct {
    heap: *Heap,
    mark: u32,

    /// Hold `v` with typed access, for a value this scope will dereference.
    pub fn hold(self: Scope, comptime T: type, v: Value) Local(T) {
        return .{ .heap = self.heap, .index = self.heap.pushHandle(v) };
    }

    /// Hold `v` only to keep it alive across an allocation.
    ///
    /// Immediates are fine to pass — the root walkers skip them — so a caller
    /// need not test what it is handing over.
    pub fn holdRef(self: Scope, v: Value) Ref {
        return self.hold(anyopaque, v);
    }

    /// Hold `v` if `T` is a reference type, and pass it through untouched
    /// otherwise. For generic containers; see `Held`.
    pub fn holdIf(self: Scope, comptime T: type, v: T) Held(T) {
        if (comptime T == Value) return self.holdRef(v);
        return .{ .v = v };
    }

    pub fn release(self: Scope) void {
        const stack = self.heap.handleStack();
        std.debug.assert(stack.len >= self.mark);
        stack.len = self.mark;
    }
};

const testing = std.testing;
const Gc = @import("gc.zig").Gc;
const RString = @import("string.zig").RString;

test "a handle reads through its slot, so a relocation is visible to the holder" {
    var gc = try Gc.init(testing.allocator);
    defer gc.deinit(testing.allocator);
    var heap = try Heap.init(testing.allocator, gc);
    defer heap.deinit(testing.allocator, );

    const v = try RString.init(heap, "held", Value.absent);

    const scope = heap.scope();
    defer scope.release();
    const held = scope.holdRef(v);
    try testing.expectEqual(v, held.get());

    // Stand in for a collection that relocated the cell: the collector rewrites
    // the slot it was handed, and the handle — which re-reads it — follows. A
    // by-value copy like `v` is what cannot follow, which is the whole reason
    // this indirection exists.
    const moved = try RString.init(heap, "moved", Value.absent);
    held.set(moved);
    try testing.expectEqual(moved, held.get());
    try testing.expect(held.get() != v);
}

test "release restores the mark, so nesting drops the inner scope only" {
    var gc = try Gc.init(testing.allocator);
    defer gc.deinit(testing.allocator);
    var heap = try Heap.init(testing.allocator, gc);
    defer heap.deinit(testing.allocator);

    const outer = heap.scope();
    defer outer.release();
    const a = outer.holdRef(Value.fromInt(1));
    try testing.expectEqual(@as(u32, 1), heap.handleStack().len);

    {
        const inner = heap.scope();
        defer inner.release();
        _ = inner.holdRef(Value.fromInt(2));
        _ = inner.holdRef(Value.fromInt(3));
        try testing.expectEqual(@as(u32, 3), heap.handleStack().len);
    }

    // The inner scope's two handles are gone; the outer scope's one is not, and
    // still reads back what it held. One release regardless of how many handles
    // the scope made is the property that makes a `comptime`-varying count safe.
    try testing.expectEqual(@as(u32, 1), heap.handleStack().len);
    try testing.expectEqual(Value.fromInt(1), a.get());
}

test "holdIf roots a Value and passes a non-reference through" {
    var gc = try Gc.init(testing.allocator);
    defer gc.deinit(testing.allocator);
    var heap = try Heap.init(testing.allocator, gc);
    defer heap.deinit(testing.allocator);

    const scope = heap.scope();
    defer scope.release();

    // A `Value` takes a slot...
    const v = scope.holdIf(Value, Value.fromInt(7));
    try testing.expectEqual(@as(u32, 1), heap.handleStack().len);
    try testing.expectEqual(Value.fromInt(7), v.get());

    // ...and anything else does not, while presenting the same `get()`.
    const n = scope.holdIf(u32, 9);
    try testing.expectEqual(@as(u32, 1), heap.handleStack().len);
    try testing.expectEqual(@as(u32, 9), n.get());
}

test "the handle stack is what the root walk sees" {
    var gc = try Gc.init(testing.allocator);
    defer gc.deinit(testing.allocator);
    var heap = try Heap.init(testing.allocator, gc);
    defer heap.deinit(testing.allocator);

    const scope = heap.scope();
    defer scope.release();

    // Two references and an immediate. A constructor holds whatever it was
    // handed without testing it, so an immediate in a slot is ordinary — the
    // walkers filter, the callers do not.
    _ = scope.holdRef(try RString.init(heap, "a", Value.absent));
    _ = scope.holdRef(Value.fromInt(41));
    _ = scope.holdRef(try RString.init(heap, "b", Value.absent));

    var refs: usize = 0;
    for (heap.handleStack().handles[0..heap.handleStack().len]) |*slot| {
        if (slot.isHeapObject()) refs += 1;
    }
    try testing.expectEqual(@as(usize, 2), refs);
}
