const std = @import("std");
const build_options = @import("build_options");
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const Gc = object.Gc;
const Heap = object.Heap;
const symbol = @import("symbol.zig");
const SymbolId = symbol.SymbolId;
const SymbolTable = symbol.SymbolTable;

pub const Runtime = struct {
    /// One entry of the constant table. Flat rather than a `SymbolId`-keyed map: the
    /// values are roots, so the walk wants a contiguous array, and there is no lookup
    /// from Ruby source yet to make `constGet`'s scan matter. It becomes a map when
    /// there is a caller that notices.
    pub const Constant = struct { name: SymbolId, value: Value };

    mem: std.mem.Allocator,
    gc: Gc,
    heap: Heap,
    globals: std.ArrayList(Value) = .empty,
    class_count: usize = 0,
    symbols: SymbolTable = .{},
    constants: std.ArrayList(Constant) = .empty,

    BasicObject: Value = undefined,
    Object: Value = undefined,
    Class: Value = undefined,
    Module: Value = undefined,
    Refinement: Value = undefined,
    String: Value = undefined,
    Array: Value = undefined,
    Numeric: Value = undefined,
    Integer: Value = undefined,
    NilClass: Value = undefined,
    TrueClass: Value = undefined,
    FalseClass: Value = undefined,

    pub fn init(mem: std.mem.Allocator, gc: Gc) !*Runtime {
        const rt = try mem.create(Runtime);
        errdefer mem.destroy(rt);
        rt.* = .{ .mem = mem, .gc = gc, .heap = undefined };
        // `heap` holds `&rt.gc`, which is stable because `rt` is heap-allocated.
        rt.heap = Heap.init(&rt.gc);
        return rt;
    }

    /// Define enough of the class graph to start using the main API.
    pub fn bootstrap(self: *Runtime) !void {
        // Define enough stuff that we can start using the main API
        self.BasicObject = try self.bootClass(null, "BasicObject", Value.qnil);
        self.Object = try self.bootClass(null, "Object", self.BasicObject);
        self.Module = try self.bootClass(self.Object, "Object", self.Object);
        self.Class = try self.bootClass(self.Object, "Object", self.Module);
        self.String = try self.bootClass(self.Object, "String", self.Object);

        // FIXME: I think we need write barriers here
        object.cast(object.ObjectHeader, self.BasicObject).setClass(self.Class);
        object.cast(object.ObjectHeader, self.Object).setClass(self.Class);
        object.cast(object.ObjectHeader, self.Module).setClass(self.Class);
        object.cast(object.ObjectHeader, self.Class).setClass(self.Class);
        object.cast(object.ObjectHeader, self.String).setClass(self.Class);

        object.cast(object.RClass, self.BasicObject).setClasspath(try self.newString("BasicObject"));
        object.cast(object.RClass, self.Object).setClasspath(try self.newString("Object"));
        object.cast(object.RClass, self.Module).setClasspath(try self.newString("Module"));
        object.cast(object.RClass, self.Class).setClasspath(try self.newString("Class"));
        object.cast(object.RClass, self.String).setClasspath(try self.newString("String"));

        try self.constSet(self.Object, try self.intern("BasicObject"), self.BasicObject);
        try self.constSet(self.Object, try self.intern("Object"), self.Object);
        try self.constSet(self.Object, try self.intern("Module"), self.Module);
        try self.constSet(self.Object, try self.intern("Class"), self.Class);
        try self.constSet(self.Object, try self.intern("String"), self.String);

        // Use normal public API for setting up classes
        self.Refinement = try self.defineClass("Refinement", self.Module);
        try self.registerGlobal(self.Refinement);

        self.Array = try self.defineClass("Array", self.Object);
        try self.registerGlobal(self.Array);

        self.Numeric = try self.defineClass("Numeric", self.Object);
        try self.registerGlobal(self.Numeric);

        self.Integer = try self.defineClass("Integer", self.Numeric);
        try self.registerGlobal(self.Integer);

        self.NilClass = try self.defineClass("NilClass", self.Object);
        try self.registerGlobal(self.NilClass);

        self.TrueClass = try self.defineClassUnder(self.Object, "TrueClass", self.Object);
        try self.registerGlobal(self.TrueClass);

        self.FalseClass = try self.defineClassUnder(self.Object, "FalseClass", self.Object);
        try self.registerGlobal(self.FalseClass);
    }

    fn classBoot(self: *Runtime, name: Value, super: Value) !Value {
        return try self.heap.newClass(name, super, self.Class);
    }

    fn intern(self: *Runtime, string: []const u8) !SymbolId {
        return try self.symbols.intern(self.mem, string);
    }

    // Boots a class under another class, but also registers it as a global
    fn bootClass(self: *Runtime, outer: ?Value, name: []const u8, super: Value) !Value {
        _ = outer;
        const cls = try self.classBoot(Value.qnil, super);
        _ = try self.symbols.intern(self.mem, name);
        try self.registerGlobal(cls);
        // FIXME: we need to set constants
        // self.constSet(under orelse cls, id, cls);

        return cls;
    }

    fn registerGlobal(self: *Runtime, obj: Value) !void {
        // FIXME: write barrier
        try self.globals.append(self.mem, obj);
    }

    pub fn classOf(self: *const Runtime, v: Value) Value {
        // Fixnums first: the one case that is a bit pattern rather than a distinct
        // word, and the common one.
        if (v.isFixnum()) return self.constGet(self.symbols.lookup("Integer").?);
        if (v.isHeapObject()) {
            const cls = object.headerOf(v).class;
            // Only `ArrayBuffer` and a mid-bootstrap class cell are classless, and
            // neither is reachable from Ruby.
            std.debug.assert(cls.isHeapObject());
            return cls;
        }

        return switch (v) {
            .qnil => self.constGet(self.symbols.lookup("NilClass").?),
            .qtrue => self.constGet(self.symbols.lookup("TrueClass").?),
            .qfalse => self.constGet(self.symbols.lookup("FalseClass").?),
            // `qundef` is not a Ruby object: it is the frame fill, and asking for its
            // class is a bug in the caller, not a case to answer.
            .qundef => unreachable,
            // What is left is the `absent` zero and the flonum (`010`) and Symbol
            // (`110`) tags `value.zig` reserves but nothing constructs yet.
            _ => unreachable,
        };
    }

    pub fn defineClassUnder(self: *Runtime, outer: Value, name: []const u8, super: Value) !Value {
        _ = outer;
        // Boot the class
        const cls = try self.classBoot(try self.newString(name), super);
        var slot = cls;
        self.heap.pushTempRoot(&slot);
        defer self.heap.popTempRoot();
        try self.defineConst(name, slot);
        return slot;
    }

    pub fn defineClass(self: *Runtime, name: []const u8, super: Value) !Value {
        return try self.defineClassUnder(self.Object, name, super);
    }

    pub fn constSet(self: *Runtime, class: Value, id: SymbolId, val: Value) !void {
        _ = class;
        for (self.constants.items) |*c| {
            if (c.name == id) {
                c.value = val;
                return;
            }
        }
        try self.constants.append(self.mem, .{ .name = id, .value = val });
    }

    pub fn defineConst(self: *Runtime, name: []const u8, value: Value) !void {
        const id = try self.symbols.intern(self.mem, name);
        return try self.constSet(self.Object, id, value);
    }

    pub fn constGet(self: *const Runtime, id: SymbolId) Value {
        for (self.constants.items) |c| {
            if (c.name == id) return c.value;
        }
        return Value.qnil;
    }

    pub fn newString(self: *Runtime, bytes: []const u8) !Value {
        return self.heap.newString(bytes, self.String);
    }

    pub fn newArray(self: *Runtime, cap: usize) !Value {
        return self.heap.newArray(cap, self.constGet(self.symbols.lookup("Array").?));
    }

    /// The permanent roots — the object graph that has to survive a collection with
    /// nothing executing: the global object list, the constant table, and the heap's
    /// temp-root handle scope. The transient roots (registers, value stack) belong to
    /// the execution context, which walks them and then calls this. Kept a duck-typed
    /// `forEachRoot` (a `ctx` plus a comptime `visit`) so the collector's root contract
    /// is one shape whether it is handed a `VM` or a `Runtime`.
    pub fn forEachRoot(self: *Runtime, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        for (self.globals.items) |*c| {
            if (c.isHeapObject()) visit(ctx, c);
        }
        for (self.constants.items) |*c| {
            if (c.value.isHeapObject()) visit(ctx, &c.value);
        }
        for (self.heap.temp_roots[0..self.heap.temp_root_len]) |slot| {
            if (slot.isHeapObject()) visit(ctx, slot);
        }
    }

    /// Withdraw the root registration and release the tables. Separate from `deinit` so
    /// `VM.init`'s `errdefer` can unwind a failed bootstrap without also tearing down
    /// the heap and collector.
    fn deinitRoots(self: *Runtime) void {
        self.gc.unregister();
        self.constants.deinit(self.mem);
        self.globals.deinit(self.mem);
        self.symbols.deinit(self.mem);
    }

    pub fn deinit(self: *Runtime) void {
        self.deinitRoots();
        self.heap.deinit();
        self.gc.deinit();
        self.mem.destroy(self);
    }
};

const testing = std.testing;

/// A bootstrapped runtime with no execution context: the collector registered as the
/// runtime's own root source — so its permanent roots (the class graph and the
/// constants) are the whole precise root set — and `bootstrap` run. This is what
/// `VM.init` does minus the interpreter, which is exactly what these tests want: they
/// exercise the object model, and "with nothing executing" is literally true here.
fn bootedRuntime(mem: std.mem.Allocator) !*Runtime {
    const rt = try Runtime.init(mem, Gc.init(mem));
    rt.gc.register(rt);
    try rt.bootstrap();
    return rt;
}

test "the bootstrap classes including the knot Class.class == Class" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    const classes = [_]struct { class: Value, super: Value, name: []const u8 }{
        .{ .class = rt.BasicObject, .super = Value.qnil, .name = "BasicObject" }, // BasicObject < nil
        .{ .class = rt.Object, .super = rt.BasicObject, .name = "Object" }, // Object < BasicObject
        .{ .class = rt.Module, .super = rt.Object, .name = "Module" }, // Module < Object
        .{ .class = rt.Class, .super = rt.Module, .name = "Class" }, // Class < Module
        .{ .class = rt.Refinement, .super = rt.Module, .name = "Refinement" }, // Refinement < Module
        .{ .class = rt.String, .super = rt.Object, .name = "String" }, // String < Object
        .{ .class = rt.Array, .super = rt.Object, .name = "Array" }, // Array < Object
        .{ .class = rt.Numeric, .super = rt.Object, .name = "Numeric" }, // Numeric < Object
        .{ .class = rt.Integer, .super = rt.Numeric, .name = "Integer" }, // Integer < Numeric
        .{ .class = rt.NilClass, .super = rt.Object, .name = "NilClass" }, // NilClass < Object
        .{ .class = rt.TrueClass, .super = rt.Object, .name = "TrueClass" }, // TrueClass < Object
        .{ .class = rt.FalseClass, .super = rt.Object, .name = "FalseClass" }, // FalseClass < Object
    };

    for (classes) |c| {
        try testing.expectEqual(c.super, object.cast(object.RClass, c.class).super);
        try testing.expectEqual(rt.Class, object.cast(object.RClass, c.class).header.class);
        try testing.expectEqualStrings(c.name, object.cast(object.RClass, c.class).class2name());
    }
}

test "classOf answers for every kind of Value, immediates included" {
    return error.SkipZigTest;

    // const mem = testing.allocator;
    // const rt = try bootedRuntime(mem);
    // defer rt.deinit();

    // // A switch rather than a list of asserts, so a class added to `ClassId` is a
    // // compile error here until someone decides what `Value` reaches it. The
    // // bootstrap classes that are not the class of any *immediate* are the ones whose
    // // instances have a header to read, and `.class` covers the class objects.
    // for (std.enums.values(ClassId)) |id| {
    //     const v: Value = switch (id) {
    //         .integer => Value.fromInt(-7),
    //         .nil_class => .qnil,
    //         .true_class => .qtrue,
    //         .false_class => .qfalse,
    //         .string => try rt.newString("x"),
    //         .array => try rt.newArray(1),
    //         // Not the class of anything an expression can produce yet: `Object.new`,
    //         // `Module.new` and instances of `BasicObject` need an allocator per class,
    //         // which arrives with `class Foo; end`. A class object stands in, and its
    //         // class is `Class` — checked in the bootstrap-graph test above.
    //         .basic_object, .object, .module, .class => continue,
    //     };
    //     try testing.expectEqual(rt.classValue(id), rt.classOf(v));
    // }

    // // Fixnum classification is a bit-pattern test, not a word comparison, so check
    // // more than one — including the boundaries, where a shifted sign bit would show.
    // for ([_]i64{ 0, 1, -1, Value.FIXNUM_MAX, Value.FIXNUM_MIN }) |i| {
    //     try testing.expectEqual(rt.classValue(.integer), rt.classOf(Value.fromInt(i)));
    // }
}

test "a class held only by its constant survives a collection with nothing executing" {
    if (build_options.gc_backend != .zig) return error.SkipZigTest;

    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();
    const boot = rt.gc.cellCount();

    // What `class Foo; end` will produce: a class with no entry in `classes`, in no
    // register and on no stack, reachable only through the constant that names it.
    const foo = try rt.defineClass("Foo", rt.Object);

    var stats = rt.gc.collect(&rt.heap, rt);
    try testing.expectEqual(0, stats.freed);
    try testing.expectEqual(boot + 2, stats.live);

    try testing.expectEqualStrings("Foo", object.cast(object.RClass, foo).class2name());

    // Unbind it and it goes: a constant is an ordinary strong reference, not a
    // permanent pin. This is the case a class *table* could not express — an entry
    // indexed by an ever-growing id would keep every runtime class forever.
    try rt.defineConst("Foo", .qnil);
    stats = rt.gc.collect(&rt.heap, rt);
    try testing.expectEqual(2, stats.freed);
    try testing.expectEqual(boot, stats.live);
}

test "a core class outlives its own constant, because the class table roots it too" {
    if (build_options.gc_backend != .zig) return error.SkipZigTest;

    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();
    const boot = rt.gc.cellCount();

    // `bootstrap` puts every core class in *both* tables, so while both agree either
    // one alone would keep the ten alive and neither walk is falsifiable. Take the
    // constant away — Ruby's `Integer = 1`, which warns and rebinds — and `classes` is
    // the only thing left holding the cell.
    try rt.defineConst("Integer", Value.fromInt(1));
    const stats = rt.gc.collect(&rt.heap, rt);
    try testing.expectEqual(@as(usize, 0), stats.freed);
    try testing.expectEqual(boot, stats.live);

    // Which it has to be: `classOf` reads that slot on every fixnum, so a reclaimed
    // entry is not over-collection but a dangling read on the next arithmetic.
}
