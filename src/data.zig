const std = @import("std");
const Value = @import("value.zig").Value;
const Heap = @import("heap.zig").Heap;
const Runtime = @import("runtime.zig").Runtime;
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;

/// Records one reference slot held by a payload. C ABI, because a `DataType`
/// comes from an extension compiled separately; the context is opaque and must
/// be passed back untouched.
pub const VisitSlot = *const fn (ctx: *anyopaque, slot: *Value) callconv(.c) void;

/// The per-type description an extension registers once, statically. Never GC
/// memory and never traced: an `RData` holds it by raw pointer, so it must
/// outlive every object that names it (a `const` at file scope, in practice).
pub const DataType = extern struct {
    /// For diagnostics and for `unwrap`'s type check
    name: [*:0]const u8,

    /// Report every `Value` slot inside the payload. Omit when the payload holds
    /// no Ruby references
    mark: ?*const fn (data: *anyopaque, ctx: *anyopaque, visit: VisitSlot) callconv(.c) void = null,

    /// Release the payload. Called once, when the object dies.
    free: ?*const fn (data: *anyopaque) callconv(.c) void = null,

    /// Bytes of native memory the payload owns, for `ObjectSpace.memsize_of`.
    size: ?*const fn (data: *const anyopaque) callconv(.c) usize = null,
};

pub const CRbDataTypeFunction = extern struct {
    dmark: ?*const fn (?*anyopaque) callconv(.c) void = null,
    dfree: ?*const fn (?*anyopaque) callconv(.c) void = null,
    dsize: ?*const fn (?*const anyopaque) callconv(.c) usize = null,
    dcompact: ?*const fn (?*anyopaque) callconv(.c) void = null,
    reserved: [1]?*anyopaque = .{null},
};

pub const CRbDataType = extern struct {
    wrap_struct_name: [*:0]const u8,
    function: CRbDataTypeFunction,
    parent: ?*const CRbDataType = null,
    data: ?*anyopaque = null,
    flags: usize = 0,
};

pub const RData = extern struct {
    header: ObjectHeader,
    fields: Value = .qundef,
    dtype: *const DataType,
    data: ?*anyopaque,

    /// Wrap `data` as an instance of `class`.
    pub fn init(rt: *Runtime, class: Value, dtype: *const DataType, data: ?*anyopaque) !Value {
        const scope = rt.newScope();
        defer scope.release();
        const cls = scope.holdRef(class);

        const words = try rt.heap.allocCell(@sizeOf(RData));
        const d: *RData = @ptrCast(words.ptr);
        d.* = .{
            .header = .{ .bits = .{ .layout = .data }, .class = cls.get() },
            .dtype = dtype,
            .data = data,
        };
        const v = Value.fromHeapPtr(d);
        if (dtype.free != null) rt.heap.registerFinalizer(v);
        return v;
    }

    pub fn initCExt(rt: *Runtime, class: Value, c_dtype: *const CRbDataType, data: ?*anyopaque) !Value {
        const scope = rt.newScope();
        defer scope.release();
        const cls = scope.holdRef(class);

        const words = try rt.heap.allocCell(@sizeOf(RData));
        const d: *RData = @ptrCast(words.ptr);
        d.* = .{
            .header = .{
                .bits = .{
                    .layout = .data,
                    .payload = .{ .data = .{ .cext = 1, .user_flags = 0 } },
                },
                .class = cls.get(),
            },
            .dtype = @ptrCast(c_dtype),
            .data = data,
        };
        const v = Value.fromHeapPtr(d);
        if (c_dtype.function.dfree != null) rt.heap.registerFinalizer(v);
        return v;
    }

    pub fn isCExt(self: *const RData) bool {
        return self.header.bits.payload.data.cext == 1;
    }

    pub fn cDataType(self: *const RData) *const CRbDataType {
        std.debug.assert(self.isCExt());
        return @ptrCast(self.dtype);
    }

    pub fn unwrap(v: Value, dtype: *const DataType) ?*anyopaque {
        if (!v.isData()) return null;
        const d = v.cast(RData);
        if (d.isCExt() or d.dtype != dtype) return null;
        return d.data;
    }

    pub fn runFree(v: Value) void {
        const d = v.cast(RData);
        const payload = d.data orelse return;
        d.data = null;
        if (d.isCExt()) {
            const c_dtype = d.cDataType();
            if (c_dtype.function.dfree) |dfree| {
                if (@intFromPtr(dfree) == std.math.maxInt(usize)) {
                    std.c.free(payload);
                } else {
                    dfree(payload);
                }
            }
            return;
        }
        if (d.dtype.free) |f| f(payload);
    }

    /// Bytes of native memory the payload owns. Zero when the type does not say.
    pub fn memsize(v: Value) usize {
        const d = v.cast(RData);
        const payload = d.data orelse return 0;
        if (d.isCExt()) {
            const f = d.cDataType().function.dsize orelse return 0;
            return f(payload);
        }
        const f = d.dtype.size orelse return 0;
        return f(payload);
    }

    pub fn forEachReference(
        v: Value,
        ctx: anytype,
        comptime visit: fn (@TypeOf(ctx), *Value) void,
    ) void {
        const d = v.cast(RData);
        if (d.fields.isHeapObject()) visit(ctx, &d.fields);
        const payload = d.data orelse return;
        if (d.isCExt()) {
            const dmark = d.cDataType().function.dmark orelse return;
            const bridge_mod = @import("capi/bridge.zig");
            const CBridge = struct {
                inner: @TypeOf(ctx),
                fn f(erased: *anyopaque, slot: *Value) void {
                    const self: *@This() = @ptrCast(@alignCast(erased));
                    if (slot.isHeapObject()) visit(self.inner, slot);
                }
            };
            var cb = CBridge{ .inner = ctx };
            bridge_mod.runCExtMark(dmark, payload, &cb, CBridge.f);
            return;
        }
        const mark = d.dtype.mark orelse return;

        const Bridge = struct {
            inner: @TypeOf(ctx),
            fn f(erased: *anyopaque, slot: *Value) callconv(.c) void {
                const self: *@This() = @ptrCast(@alignCast(erased));
                if (slot.isHeapObject()) visit(self.inner, slot);
            }
        };
        var bridge = Bridge{ .inner = ctx };
        mark(payload, &bridge, Bridge.f);
    }
};

const testing = std.testing;
const Gc = @import("gc.zig").Gc;
const RString = @import("string.zig").RString;
const RClass = @import("class.zig").RClass;

/// A payload with both halves of the contract: heap references the collector must
/// trace and rewrite, and native memory that has to come back on death.
const Wrapped = struct {
    /// Two reference slots and one deliberately holding an immediate, so the
    /// filtering in `forEachReference` is exercised rather than assumed.
    refs: [3]Value,
    freed_flag: *bool,

    var frees: usize = 0;

    fn mark(data: *anyopaque, ctx: *anyopaque, visit: VisitSlot) callconv(.c) void {
        const self: *Wrapped = @ptrCast(@alignCast(data));
        // Handed over unconditionally, immediates included — the documented
        // contract, and the reason the bridge filters.
        for (&self.refs) |*slot| visit(ctx, slot);
    }

    fn free(data: *anyopaque) callconv(.c) void {
        const self: *Wrapped = @ptrCast(@alignCast(data));
        self.freed_flag.* = true;
        frees += 1;
        testing.allocator.destroy(self);
    }

    fn size(data: *const anyopaque) callconv(.c) usize {
        _ = data;
        return @sizeOf(Wrapped);
    }

    const dtype: DataType = .{
        .name = "Wrapped",
        .mark = mark,
        .free = free,
        .size = size,
    };
};

/// Same shape, no vtable entries at all — the plain "wrap a borrowed pointer"
/// case, which must allocate no finalizer and trace nothing.
const Inert = struct {
    const dtype: DataType = .{ .name = "Inert" };
};

fn newWrapped(freed_flag: *bool) !*Wrapped {
    const w = try testing.allocator.create(Wrapped);
    w.* = .{ .refs = @splat(Value.qnil), .freed_flag = freed_flag };
    return w;
}

const Process = @import("process.zig").Process;

test "a data object reports its payload's reference slots, and only the references" {
    const proc = try Process.init(testing.allocator);
    defer proc.deinit(testing.allocator);

    var freed = false;
    const w = try newWrapped(&freed);

    const scope = proc.newScope();
    defer scope.release();

    const klass = scope.holdRef(try RClass.init(proc.runtime(), Value.qnil, Value.absent, Value.absent));
    const obj = scope.holdRef(try RData.init(proc.runtime(), klass.get(), &Wrapped.dtype, w));

    // Through `Heap.writeRef`, exactly like a field inside a cell. A payload slot
    // is off-heap, but the *edge* is owned by the data object, and a generational
    // plan reaches it by re-scanning that object out of its remembered set. A raw
    // `w.refs[0] =` here is the bug `-Dgc-verify-barriers` exists to catch.
    proc.runtime().heap.writeRef(obj.get(), &w.refs[0], try RString.init(proc.runtime(), "a", Value.absent));
    proc.runtime().heap.writeRef(obj.get(), &w.refs[1], Value.fromInt(7)); // an immediate, deliberately
    proc.runtime().heap.writeRef(obj.get(), &w.refs[2], try RString.init(proc.runtime(), "b", Value.absent));

    var slots: [8]*Value = undefined;
    var count: usize = 0;
    var ctx = .{ .slots = &slots, .count = &count };
    object.forEachReference(obj.get(), &ctx, struct {
        fn f(c: *@TypeOf(ctx), slot: *Value) void {
            c.slots[c.count.*] = slot;
            c.count.* += 1;
        }
    }.f);

    // The class, plus the payload's two references. Not the fixnum: an address
    // handed to MMTk must hold a real reference, so the bridge filters.
    try testing.expectEqual(3, count);
    try testing.expectEqual(&obj.get().header().class, slots[0]);
    try testing.expectEqual(&w.refs[0], slots[1]);
    try testing.expectEqual(&w.refs[2], slots[2]);

    // The slots are inside the payload, not inside the cell — which is exactly why
    // a moving plan can rewrite them without the cell moving.
    try testing.expect(@intFromPtr(slots[1]) < obj.get().raw() or
        @intFromPtr(slots[1]) >= obj.get().raw() + @sizeOf(RData));

    // Release the payload before leaving. Not tidiness: MMTk's heap is
    // process-global and outlives a test, so this cell is still traceable by a
    // collection some *later* test triggers — and a payload freed by the testing
    // allocator at teardown would be read by that trace.
    //
    // `runFree` is what makes that safe, and it is the property worth having
    // anyway: it nulls `data`, so the leftover object reports no references and
    // finalizes to nothing however many times it is later handed back.
    RData.runFree(obj.get());
    try testing.expect(freed);
    try testing.expect(RData.unwrap(obj.get(), &Wrapped.dtype) == null);
}

test "a payload's references keep their objects alive, and follow them when they move" {
    if (@import("build_options").gc_backend != .zig) return error.SkipZigTest;

    const gc = try Gc.init(testing.allocator);
    const proc = try Process.initWithGc(testing.allocator, gc);
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const heap = rt.heap;

    var freed = false;
    const w = try newWrapped(&freed);

    const scope = proc.newScope();
    defer scope.release();
    const obj = scope.holdRef(try RData.init(rt, Value.qnil, &Wrapped.dtype, w));
    heap.writeRef(obj.get(), &w.refs[0], try RString.init(rt, "payload", Value.absent));

    // Nothing but the payload names this string. If `mark` were not traced it
    // would be swept here; if it reported a copy rather than a slot, the
    // relocation below would leave `refs[0]` naming a poisoned cell.
    const before = w.refs[0];
    _ = gc.collect(heap, proc.getVm());

    const after = obj.get().cast(RData).data.?;
    const moved: *Wrapped = @ptrCast(@alignCast(after));
    try testing.expect(moved.refs[0] != before); // the string relocated...
    try testing.expectEqualStrings("payload", moved.refs[0].cast(RString).slice()); // ...intact
}

test "free runs when the object dies, exactly once, and never for a live one" {
    if (@import("build_options").gc_backend != .zig) return error.SkipZigTest;

    const gc = try Gc.init(testing.allocator);
    const proc = try Process.initWithGc(testing.allocator, gc);
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();
    const heap = rt.heap;

    const before = Wrapped.frees;
    var live_freed = false;
    var dead_freed = false;

    const scope = proc.newScope();
    defer scope.release();
    const live = scope.holdRef(try RData.init(rt, Value.qnil, &Wrapped.dtype, try newWrapped(&live_freed)));
    // Held by nothing: unreachable the moment it is returned.
    _ = try RData.init(rt, Value.qnil, &Wrapped.dtype, try newWrapped(&dead_freed));

    _ = gc.collect(heap, proc.getVm());

    try testing.expect(dead_freed);
    try testing.expect(!live_freed);
    try testing.expectEqual(before + 1, Wrapped.frees);

    // A second collection must not re-free the one already gone, nor free the
    // survivor, which the handle still roots.
    _ = gc.collect(heap, proc.getVm());
    try testing.expectEqual(before + 1, Wrapped.frees);
    try testing.expect(!live_freed);

    // The survivor is released at scope exit and finalized at teardown rather than leaked.
    _ = live;
}

test "teardown frees what is still live, and a finalized object is inert" {
    if (@import("build_options").gc_backend != .zig) return error.SkipZigTest;

    var freed = false;
    {
        const proc = try Process.init(testing.allocator);
        const obj = try RData.init(proc.runtime(), Value.qnil, &Wrapped.dtype, try newWrapped(&freed));

        // Freeing by hand leaves the object safe to keep using: no payload, so no
        // references and no size, and a second free is a no-op.
        RData.runFree(obj);
        try testing.expect(freed);
        try testing.expect(RData.unwrap(obj, &Wrapped.dtype) == null);
        try testing.expectEqual(0, RData.memsize(obj));
        RData.runFree(obj);

        var count: usize = 0;
        object.forEachReference(obj, &count, struct {
            fn f(c: *usize, _: *Value) void {
                c.* += 1;
            }
        }.f);
        try testing.expectEqual(0, count); // classless, payload gone
        proc.deinit(testing.allocator);
    }

    // A second object, never freed by hand, released by `Gc.deinit` instead.
    var teardown_freed = false;
    {
        const proc = try Process.init(testing.allocator);
        defer proc.deinit(testing.allocator);
        _ = try RData.init(proc.runtime(), Value.qnil, &Wrapped.dtype, try newWrapped(&teardown_freed));
    }
    try testing.expect(teardown_freed);
}

test "a type with no vtable traces nothing, sizes as zero, and needs no finalizer" {
    const proc = try Process.init(testing.allocator);
    defer proc.deinit(testing.allocator);

    const scope = proc.newScope();
    defer scope.release();

    var borrowed: u64 = 0xfeed;
    const obj = scope.holdRef(try RData.init(proc.runtime(), Value.qnil, &Inert.dtype, &borrowed));

    try testing.expectEqual(@sizeOf(RData), object.sizeOf(obj.get()));
    try testing.expectEqual(0, RData.memsize(obj.get()));
    try testing.expectEqual(@as(?*anyopaque, &borrowed), RData.unwrap(obj.get(), &Inert.dtype));
    // Wrong type: the descriptor's address is the identity, so a same-shaped
    // payload under another type does not unwrap.
    try testing.expect(RData.unwrap(obj.get(), &Wrapped.dtype) == null);

    var count: usize = 0;
    object.forEachReference(obj.get(), &count, struct {
        fn f(c: *usize, _: *Value) void {
            c.* += 1;
        }
    }.f);
    try testing.expectEqual(0, count); // classless and no `mark`

    // `runFree` on a type with no `free` clears the payload and calls nothing.
    RData.runFree(obj.get());
    try testing.expect(RData.unwrap(obj.get(), &Inert.dtype) == null);
}

/// A root source of the shape `Gc.collect` duck-types on, for the tests above.
const SlotRoots = struct {
    slots: []Value,

    pub fn forEachRoot(self: *SlotRoots, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        for (self.slots) |*slot| {
            if (slot.isHeapObject()) visit(ctx, slot);
        }
    }
};
