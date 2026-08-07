const std = @import("std");
const Value = @import("value.zig").Value;
const ObjectHeader = @import("object.zig").ObjectHeader;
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
