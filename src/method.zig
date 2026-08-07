const std = @import("std");
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;
const Heap = @import("heap.zig").Heap;

/// A method — for now, a native (Zig) function plus its arity. Stored in a class's
/// method table. The function pointer is kept as a `usize` so this file need not
/// name the `Runtime`-typed signature (which would import-cycle); the caller that
/// invokes it — `Runtime.dispatch` — casts it back. Classless and reference-free.
pub const RMethod = struct {
    pub const Visibility = enum {
        public,
        private,
        protected,
    };

    header: ObjectHeader,
    /// `@intFromPtr` of a native function pointer; `@ptrFromInt`-ed back at the call site.
    func: usize,
    /// Fixed argument count, excluding the receiver. `-1` for varargs (not used yet).
    arity: i32,
    visibility: Visibility,

    pub fn init(mem: *Heap, func: usize, arity: i32, visibility: Visibility) !Value {
        const words = try mem.allocCell(@sizeOf(RMethod));
        const m: *RMethod = @ptrCast(words.ptr);
        m.* = .{ .header = .{ .bits = .{ .layout = .method } }, .func = func, .arity = arity, .visibility = visibility };
        return Value.fromHeapPtr(m);
    }
};

/// A lexical scope, in the sense constant lookup means it: the chain of `class` and
/// `module` bodies a piece of code is written *inside*. CRuby's `rb_cref_t`, with the
/// same three fields.
pub const RCRef = struct {
    header: ObjectHeader,
    /// The class or module whose body this is: what `X = 1` binds into, and the first
    /// table a constant read searches. Named `class_or_self` because `instance_eval`
    /// will eventually put a non-class here, which is also why nothing below casts it
    /// without checking.
    class_or_self: Value,
    next: Value,
    visibility: RMethod.Visibility,

    pub fn init(mem: *Heap, class_or_self: Value, next: Value, visibility: RMethod.Visibility) !Value {
        // Both arguments are the caller's by-value copies, invisible to the collector,
        // and `allocCell` below may move what they point at. Held, then read back.
        const scope = mem.scope();
        defer scope.release();
        const cos = scope.holdRef(class_or_self);
        const nxt = scope.holdRef(next);

        const words = try mem.allocCell(@sizeOf(RCRef));
        const cref: *RCRef = @ptrCast(words.ptr);
        cref.* = .{
            .header = .{ .bits = .{ .layout = .cref } },
            .class_or_self = cos.get(),
            .next = nxt.get(),
            .visibility = visibility,
        };
        return Value.fromHeapPtr(cref);
    }

    pub fn outer(self: *const RCRef) ?*RCRef {
        if (!self.next.isHeapObject()) return null;
        return self.next.cast(RCRef);
    }

    pub fn crefClass(self: *RCRef) Value {
        const k = self.class_or_self;
        std.debug.assert(object.isClass(k) or object.isModule(k));
        return k;
    }
};
