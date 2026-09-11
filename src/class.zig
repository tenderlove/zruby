const std = @import("std");
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;
const Layout = object.Layout;
const Gc = @import("gc.zig").Gc;
const Heap = @import("heap.zig").Heap;

const RString = @import("string.zig").RString;
const RFields = object.RFields;
const RArray = @import("array.zig").RArray;
const RMethod = @import("method.zig").RMethod;
const RCRef = @import("method.zig").RCRef;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;

const symbol = @import("symbol.zig");
const SymbolId = symbol.SymbolId;
const SymbolTable = symbol.SymbolTable;

pub const RClass = struct {
    header: ObjectHeader,
    /// This class's own ivars, always present and always an `RFields`. It sits at
    /// exactly the offset where a spilled `RObject` keeps its fields pointer, so a
    /// class is just an object that skipped the embedded stage and every accessor
    /// in `object.zig` works on it unchanged. No default, deliberately: a
    /// construction site that forgot it would read ivars out of `absent`.
    fields: Value,
    super: Value,
    classpath: Value,
    constants: Value = Value.absent,
    method_table: Value = Value.absent,
    alloc_func: ?runtime.AllocFn = null,
    /// For a singleton class (metaclass), the object it is the singleton of;
    /// `absent` for an ordinary class.
    attached: Value = Value.absent,
    size_estimate: usize = 0,

    comptime {
        std.debug.assert(@offsetOf(RClass, "fields") == @sizeOf(ObjectHeader));
    }

    pub const Constant = struct { name: SymbolId, value: Value };

    /// Slots in a class's initial `RFields`
    const initial_fields_cap: u8 = 4;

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

        const flds = scope.holdRef(try RFields.init(mem, initial_fields_cap));

        const words = try mem.allocCell(@sizeOf(RClass));
        const cls: *RClass = @ptrCast(words.ptr);
        cls.* = .{
            // Born `.spilled`: the fields cell is the storage, so there is no
            // embedded stage and no transition to one. `capacity` is the single
            // word `fields` occupies.
            .header = .{ .bits = .{
                .layout = layout,
                .shape = .{ .id = .root, .layout = .spilled, .capacity = 1 },
            }, .class = meta.get() },
            .fields = flds.get(),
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

    /// True if const is defined on _this_ class, otherwise false
    pub fn constDefined(self: *RClass, name: SymbolId) bool {
        if (!self.constants.isHeapObject()) return false;
        return self.constants.cast(ConstTable).includes(name);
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

    fn classAllocate(rt: *Runtime, recv: Value) Error!Value {
        // Not every class has an allocator, and the ones that do not are answering
        // correctly rather than missing a step.
        if (!recv.isClass()) {
            return rt.raisef(rt.eTypeError, "allocator undefined for {s}", .{rt.nameOfClassOf(recv)});
        }
        const alloc = rt.allocFuncFor(recv) orelse
            return rt.raisef(rt.eTypeError, "allocator undefined for {s}", .{recv.cast(RClass).class2name()});
        return alloc(rt, recv);
    }

    /// `Module#include`
    fn modInclude(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        if (!recv.isClass() and !recv.isModule()) {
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
            if (!args[i].isModule()) {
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
    fn modEqq(rt: *Runtime, recv: Value, other: Value) Error!Value {
        return object.kindOf(rt, other, recv);
    }

    /// `Module#name
    fn modName(_: *Runtime, self: Value) Error!Value {
        return self.cast(RClass).classpath;
    }

    /// `Module#ancestors`: the receiver, then everything method lookup walks above
    /// it, with each iclass reported as the module it stands for.
    fn modAncestors(rt: *Runtime, recv: Value) Error!Value {
        const scope = rt.heap.scope();
        defer scope.release();
        const cls = scope.holdRef(recv);

        var n: usize = 0;
        var c = recv;
        while (c.isHeapObject()) : (c = c.cast(RClass).super) n += 1;

        // Sized to the walk so the fill is allocation-free: iclasses and singletons on
        // the chain are named by nothing else, and a growing push would move them
        // out from under the cursor.
        const out = scope.hold(RArray, try RArray.init(&rt.heap, n, rt.cArray));
        c = cls.get();
        while (c.isHeapObject()) : (c = c.cast(RClass).super) {
            out.ptr().pushPresized(&rt.heap, c.resolveIClass());
        }
        return out.get();
    }

    fn setVisibility(rt: *Runtime, recv: Value, args: []const Value, visi: RMethod.Visibility) Error!Value {
        if (args.len == 0) {
            // The class body's cref is the caller's frame cref.
            const vm = rt.vm orelse return error.NotImplemented;
            vm.callerCref().cast(RCRef).visibility = visi;
            return Value.qnil;
        }

        // `recv` is held: `nameArgToId` interns string arguments, and that allocation
        // could move the class out from under the by-value copy. The `args` values live
        // in the caller's register file, which the collector walks, so they need no hold.
        const scope = rt.heap.scope();
        defer scope.release();
        const cls = scope.holdRef(recv);

        for (args) |a| {
            const id = try rt.nameArgToId(a);
            try rt.exportMethod(cls.get(), id, visi);
        }

        if (args.len == 1) return args[0];

        const arr = scope.holdRef(try RArray.init(&rt.heap, args.len, rt.cArray));
        for (args) |a| try arr.get().cast(RArray).push(&rt.heap, a);
        return arr.get();
    }

    fn modPrivate(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return setVisibility(rt, recv, args, .private);
    }

    fn modPublic(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return setVisibility(rt, recv, args, .public);
    }

    fn modProtected(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return setVisibility(rt, recv, args, .protected);
    }

    pub fn initialize(rt: *Runtime) !void {
        try rt.defineMethod(rt.cClass, "allocate", classAllocate);
        try rt.defineMethod(rt.cModule, "include", modInclude);
        try rt.defineMethod(rt.cModule, "===", modEqq);
        try rt.defineMethod(rt.cModule, "name", modName);
        try rt.defineMethod(rt.cModule, "ancestors", modAncestors);
        try rt.defineMethod(rt.cModule, "to_s", modName);
        try rt.defineMethod(rt.cModule, "private", modPrivate);
        try rt.defineMethod(rt.cModule, "public", modPublic);
        try rt.defineMethod(rt.cModule, "protected", modProtected);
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
        return std.math.order(key, @backingInt(entry.name));
    }

    fn insertionPoint(self: *ConstTable, name: SymbolId) usize {
        return std.sort.lowerBound(RClass.Constant, self.slice(), @backingInt(name), orderByName);
    }

    fn get(self: *ConstTable, name: SymbolId) ?Value {
        const items = self.slice();
        const idx = self.insertionPoint(name);
        if (idx < items.len and items[idx].name == name) return items[idx].value;
        return null;
    }

    fn includes(self: *ConstTable, name: SymbolId) bool {
        const items = self.slice();
        const idx = self.insertionPoint(name);
        if (idx < items.len and items[idx].name == name) return true;
        return false;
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
const Context = @import("context.zig").Context;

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
        if (i > 0) try testing.expect(@backingInt(table.slice()[i - 1].name) < @backingInt(entry.name));
    }

    // Rebinding overwrites in place; the entry count does not grow.
    try rclass.constSet(&heap, c, Value.fromInt(30));
    try testing.expectEqual(Value.fromInt(30), rclass.constGet(c));
    try testing.expectEqual(@as(usize, 4), table.len);

    // A still-undefined name is a miss, now that there is a table to miss in.
    const unknown = try symbols.intern(testing.allocator, "Z");
    try testing.expectEqual(null, rclass.constGet(unknown));
}

pub fn expectAncestry(expected: []const []const u8, got: Value) !void {
    const arr = got.cast(RArray);
    try testing.expectEqual(expected.len, arr.len());
    for (expected, 0..) |want, i| {
        try testing.expectEqualStrings(want, (try arr.get(@intCast(i))).cast(RClass).class2name());
    }
}

test "Module#ancestors lists the lookup chain in order" {
    const mem = testing.allocator;
    const vm = try Context.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ module M; end
        \\ module N; end
        \\ class C
        \\   include M
        \\ end
        \\ class D < C
        \\   include N
        \\ end
        \\ [D.ancestors, C.ancestors, Object.ancestors, M.ancestors, Class.ancestors]
    )).cast(RArray);

    // A module lands directly above the class that included it, and below anything
    // that class inherits — the order method lookup actually takes.
    try expectAncestry(&.{ "D", "N", "C", "M", "Object", "Kernel", "BasicObject" }, try out.get(0));
    try expectAncestry(&.{ "C", "M", "Object", "Kernel", "BasicObject" }, try out.get(1));
    try expectAncestry(&.{ "Object", "Kernel", "BasicObject" }, try out.get(2));
    // A module that includes nothing is its own whole chain.
    try expectAncestry(&.{"M"}, try out.get(3));
    try expectAncestry(&.{ "Class", "Module", "Object", "Kernel", "BasicObject" }, try out.get(4));
}

test "Module#ancestors reports an included module, not the iclass standing for it" {
    const mem = testing.allocator;
    const vm = try Context.init(mem);
    defer vm.deinit(mem);

    // The entry has to be `M` itself: an iclass is an internal node with no name and
    // no identity a program can match against.
    const out = (try vm.evalString(mem,
        \\ module M; end
        \\ class C
        \\   include M
        \\ end
        \\ [C.ancestors[1].equal?(M), C.ancestors[0].equal?(C), C.ancestors[2].equal?(Object)]
    )).cast(RArray);

    try testing.expectEqual(Value.qtrue, try out.get(0));
    try testing.expectEqual(Value.qtrue, try out.get(1));
    try testing.expectEqual(Value.qtrue, try out.get(2));
}
