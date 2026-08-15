const std = @import("std");
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;
const Layout = object.Layout;
const Gc = @import("gc.zig").Gc;
const Heap = @import("heap.zig").Heap;

const RString = @import("string.zig").RString;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;

const symbol = @import("symbol.zig");
const SymbolId = symbol.SymbolId;
const SymbolTable = symbol.SymbolTable;

pub const RClass = struct {
    header: ObjectHeader,
    super: Value,
    classpath: Value,
    constants: Value = Value.absent,
    method_table: Value = Value.absent,
    alloc_func: ?runtime.AllocFn = null,
    /// For a singleton class (metaclass), the object it is the singleton of;
    /// `absent` for an ordinary class.
    attached: Value = Value.absent,

    pub const Constant = struct { name: SymbolId, value: Value };

    /// Slots in a class's first `ConstTable`. Small: most classes name a handful of
    /// constants, and the table grows (spills to a bigger cell) once that lands.
    const initial_const_cap: usize = 4;

    pub fn init(mem: *Heap, classpath: Value, super: Value, class: Value) !Value {
        return initWithLayout(mem, .class, classpath, super, class, Value.absent);
    }

    pub fn initModule(mem: *Heap, classpath: Value, class: Value) !Value {
        return initWithLayout(mem, .module, classpath, Value.qnil, class, Value.absent);
    }

    pub fn initIClass(mem: *Heap, module: Value, super: Value) !Value {
        return initWithLayout(mem, .iclass, Value.absent, super, module, Value.absent);
    }

    /// A singleton class (metaclass) of `attached`: anonymous, layout `.class`,
    /// with `super` the (already-resolved) metaclass of `attached`'s super.
    pub fn initSingleton(mem: *Heap, super: Value, class: Value, attached: Value) !Value {
        return initWithLayout(mem, .class, Value.qnil, super, class, attached);
    }

    fn initWithLayout(mem: *Heap, layout: Layout, classpath: Value, super: Value, class: Value, attached: Value) !Value {
        const scope = mem.scope();
        defer scope.release();
        const path = scope.holdRef(classpath);
        const sup = scope.holdRef(super);
        const meta = scope.holdRef(class);
        const att = scope.holdRef(attached);

        const words = try mem.allocCell(@sizeOf(RClass));
        const cls: *RClass = @ptrCast(words.ptr);
        cls.* = .{
            .header = .{ .bits = .{ .layout = layout }, .class = meta.get() },
            .super = sup.get(),
            .classpath = path.get(),
            .attached = att.get(),
        };
        return Value.fromHeapPtr(cls);
    }

    pub fn class2name(self: *RClass) []const u8 {
        return self.classpath.cast(RString).slice();
    }

    pub fn setClasspath(self: *RClass, heap: *Heap, classpath: Value) void {
        heap.writeRef(Value.fromHeapPtr(self), &self.classpath, classpath);
    }

    pub fn setSuper(self: *RClass, heap: *Heap, super: Value) void {
        heap.writeRef(Value.fromHeapPtr(self), &self.super, super);
    }

    /// Look up a constant by name, or `null` if this class defines none by that name.
    /// A binary search: `constSet` keeps the table sorted by `SymbolId`.
    pub fn constGet(self: *RClass, name: SymbolId) ?Value {
        if (!self.constants.isHeapObject()) return null;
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

    fn classAllocate(rt: *Runtime, recv: Value, _: []const Value) Error!Value {
        // Not every class has an allocator, and the ones that do not are answering
        // correctly rather than missing a step.
        if (!object.isClass(recv)) {
            return rt.raisef(rt.eTypeError, "allocator undefined for {s}", .{rt.nameOfClassOf(recv)});
        }
        const alloc = rt.allocFuncFor(recv) orelse
            return rt.raisef(rt.eTypeError, "allocator undefined for {s}", .{recv.cast(RClass).class2name()});
        return alloc(rt, recv);
    }

    /// `Class#new`: allocate, initialize, and hand back the object
    ///
    /// `args` is the caller's to root: `classAllocate` can collect and move what it
    /// names. The VM is covered — its arguments live in the register file, which
    /// `forEachRoot` walks as slots, so relocation rewrites this very memory. A Zig
    /// caller passing a stack literal (`&.{obj}`) gets no such fixup and would hand
    /// `initialize` a stale address.
    fn classNew(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        const scope = rt.heap.scope();
        defer scope.release();
        const obj = scope.holdRef(try classAllocate(rt, recv, &.{}));
        _ = try rt.dispatch(rt.id_initialize, obj.get(), args);
        return obj.get();
    }

    /// `Module#include`
    fn modInclude(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        if (!object.isClass(recv) and !object.isModule(recv)) {
            return rt.raiseWith(rt.eTypeError, "the receiver is not a class or module");
        }

        // Each `includeModule` allocates, so the receiver is held: the by-value copy
        // would be stale by the second argument. `args` needs no handle — it is the
        // caller's to root, and the VM's register file is walked as slots.
        const scope = rt.heap.scope();
        defer scope.release();
        const cls = scope.holdRef(recv);

        var i = args.len;
        while (i > 0) {
            i -= 1;
            if (!object.isModule(args[i])) {
                return rt.raisef(
                    rt.eTypeError,
                    "wrong argument type {s} (expected Module)",
                    .{rt.nameOfClassOf(args[i])},
                );
            }
            try rt.includeModule(cls.get(), args[i]);
        }
        return cls.get();
    }

    /// `Module#===`
    fn modEqq(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return object.kindOf(rt, args[0], recv);
    }

    /// `Module#name
    fn modName(_: *Runtime, self: Value, _: []const Value) Error!Value {
        return self.cast(RClass).classpath;
    }

    pub fn initialize(rt: *Runtime) !void {
        try rt.defineMethod(rt.cClass, "allocate", classAllocate, 0);
        try rt.defineMethod(rt.cClass, "new", classNew, -1);
        try rt.defineMethod(rt.cModule, "include", modInclude, -1);
        try rt.defineMethod(rt.cModule, "===", modEqq, 1);
        try rt.defineMethod(rt.cModule, "name", modName, 0);
    }
};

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
        // Open a slot at `idx` by shifting the tail up one. No new object-to-object edge
        // — these are references the table already holds — but each one lands in a
        // *different slot*, and the barrier tracks slots, so it has to see them.
        var i = self.len;
        while (i > idx) : (i -= 1) {
            entries[i].name = entries[i - 1].name;
            heap.writeRef(Value.fromHeapPtr(self), &entries[i].value, entries[i - 1].value);
        }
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
        const new = new_val.cast(ConstTable);
        // Bulk-copy into the fresh (youngest) cell: storing existing references into a
        // new object creates no old->young edge, so no per-entry write barrier.
        @memcpy(new.base()[0..old.len], old.slice());
        new.len = old.len;
        return new_val;
    }
};

pub fn constTableCellSize(v: Value) usize {
    return ConstTable.cellSize(v.cast(ConstTable).cap);
}

pub fn constTableForEachRef(v: Value, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
    for (v.cast(ConstTable).slice()) |*c| {
        if (c.value.isHeapObject()) visit(ctx, &c.value);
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
    const rclass = class.cast(RClass);

    // Interned in one order (ascending `SymbolId`s)...
    const a = try symbols.intern(testing.allocator, "A");
    const b = try symbols.intern(testing.allocator, "B");
    const c = try symbols.intern(testing.allocator, "C");
    const d = try symbols.intern(testing.allocator, "D");

    // An unknown name is a miss, before any table has even been allocated.
    try testing.expectEqual(null, rclass.constGet(a));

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
    const table = rclass.constants.cast(ConstTable);
    for (table.slice(), 0..) |entry, i| {
        if (i > 0) try testing.expect(@intFromEnum(table.slice()[i - 1].name) < @intFromEnum(entry.name));
    }

    // Rebinding overwrites in place; the entry count does not grow.
    try rclass.constSet(&heap, c, Value.fromInt(30));
    try testing.expectEqual(Value.fromInt(30), rclass.constGet(c));
    try testing.expectEqual(@as(usize, 4), table.len);

    // A still-undefined name is a miss, now that there is a table to miss in.
    const unknown = try symbols.intern(testing.allocator, "Z");
    try testing.expectEqual(null, rclass.constGet(unknown));
}
