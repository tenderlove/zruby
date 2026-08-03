const std = @import("std");
const build_options = @import("build_options");
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const Gc = @import("gc.zig").Gc;
const Heap = @import("heap.zig").Heap;
const symbol = @import("symbol.zig");
const SymbolId = symbol.SymbolId;
const SymbolTable = symbol.SymbolTable;
const hash = @import("hash.zig");
const RNumeric = @import("numeric.zig").RNumeric;
const RObject = object.RObject;

/// Errors a method call can surface. Kept here (not on the interpreter) so native
/// methods and `dispatch` share one set; `VM.Error` is a superset of it.
pub const Error = error{
    UnknownBuiltin, // no method by that name — Ruby's NoMethodError, for now
    WrongNumberOfArguments,
    TypeMismatch,
    NotImplemented,
    OutOfMemory,
};

/// A native (Zig-implemented) method: `(runtime, receiver, args) -> value`. `args`
/// excludes the receiver. Stored type-erased in an `RMethod`; `dispatch` casts back.
pub const NativeFn = *const fn (*Runtime, Value, []const Value) Error!Value;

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

    cBasicObject: Value = undefined,
    cObject: Value = undefined,
    cClass: Value = undefined,
    cModule: Value = undefined,
    cRefinement: Value = undefined,
    cString: Value = undefined,
    cArray: Value = undefined,
    cNumeric: Value = undefined,
    cInteger: Value = undefined,
    cNilClass: Value = undefined,
    cTrueClass: Value = undefined,
    cFalseClass: Value = undefined,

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
        self.cBasicObject = try self.bootClass(null, "BasicObject", Value.qnil);
        self.cObject = try self.bootClass(null, "Object", self.cBasicObject);
        self.cModule = try self.bootClass(self.cObject, "Object", self.cObject);
        self.cClass = try self.bootClass(self.cObject, "Object", self.cModule);
        self.cString = try self.bootClass(self.cObject, "String", self.cObject);

        object.cast(object.ObjectHeader, self.cBasicObject).setClass(&self.heap, self.cClass);
        object.cast(object.ObjectHeader, self.cObject).setClass(&self.heap, self.cClass);
        object.cast(object.ObjectHeader, self.cModule).setClass(&self.heap, self.cClass);
        object.cast(object.ObjectHeader, self.cClass).setClass(&self.heap, self.cClass);
        object.cast(object.ObjectHeader, self.cString).setClass(&self.heap, self.cClass);

        object.cast(object.RClass, self.cBasicObject).setClasspath(&self.heap, try self.newString("BasicObject"));
        object.cast(object.RClass, self.cObject).setClasspath(&self.heap, try self.newString("Object"));
        object.cast(object.RClass, self.cModule).setClasspath(&self.heap, try self.newString("Module"));
        object.cast(object.RClass, self.cClass).setClasspath(&self.heap, try self.newString("Class"));
        object.cast(object.RClass, self.cString).setClasspath(&self.heap, try self.newString("String"));

        try self.constSet(self.cObject, try self.intern("BasicObject"), self.cBasicObject);
        try self.constSet(self.cObject, try self.intern("Object"), self.cObject);
        try self.constSet(self.cObject, try self.intern("Module"), self.cModule);
        try self.constSet(self.cObject, try self.intern("Class"), self.cClass);
        try self.constSet(self.cObject, try self.intern("String"), self.cString);

        // Use normal public API for setting up classes
        self.cRefinement = try self.defineClass("Refinement", self.cModule);
        try self.registerGlobal(self.cRefinement);

        self.cArray = try self.defineClass("Array", self.cObject);
        try self.registerGlobal(self.cArray);

        self.cNumeric = try self.defineClass("Numeric", self.cObject);
        try self.registerGlobal(self.cNumeric);

        self.cInteger = try self.defineClass("Integer", self.cNumeric);
        try self.registerGlobal(self.cInteger);

        self.cNilClass = try self.defineClass("NilClass", self.cObject);
        try self.registerGlobal(self.cNilClass);

        self.cTrueClass = try self.defineClassUnder(self.cObject, "TrueClass", self.cObject);
        try self.registerGlobal(self.cTrueClass);

        self.cFalseClass = try self.defineClassUnder(self.cObject, "FalseClass", self.cObject);
        try self.registerGlobal(self.cFalseClass);

        // Built-in methods, now that the classes they hang off of exist.
        try RObject.initialize(self);
        try RNumeric.initialize(self);
    }

    fn classBoot(self: *Runtime, name: Value, super: Value) !Value {
        return try object.RClass.init(&self.heap, name, super, self.cClass);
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
        return cls;
    }

    fn registerGlobal(self: *Runtime, obj: Value) !void {
        // No write barrier: `globals` is a precise root set, walked in full by
        // `forEachRoot` every collection (its slots handed out as `*Value` so a moving
        // plan can update them). A barrier only records edges the collector would
        // otherwise miss, and a root is never missed. This list lives off-heap
        // (`self.mem`), so `append` never triggers a GC and `obj` cannot move here.
        // Were `globals` ever a heap-managed array, the store into it would need one.
        try self.globals.append(self.mem, obj);
    }

    pub fn classOf(self: *const Runtime, v: Value) Value {
        // Fixnums first: the one case that is a bit pattern rather than a distinct
        // word, and the common one.
        if (v.isFixnum()) return self.cInteger;
        if (v.isHeapObject()) {
            const cls = object.headerOf(v).class;
            // Only `ArrayBuffer` and a mid-bootstrap class cell are classless, and
            // neither is reachable from Ruby.
            std.debug.assert(cls.isHeapObject());
            return cls;
        }

        return switch (v) {
            .qnil => self.cNilClass,
            .qtrue => self.cTrueClass,
            .qfalse => self.cFalseClass,
            .qundef => unreachable,
            // What is left is the `absent` zero and the flonum (`010`) and Symbol
            // (`110`) tags `value.zig` reserves but nothing constructs yet.
            _ => unreachable,
        };
    }

    pub fn defineClassUnder(self: *Runtime, outer: Value, name: []const u8, super: Value) !Value {
        const n = try self.symbols.intern(self.mem, name);

        if (outer.cast(object.RClass).constGet(n)) |constant| {
            if (object.isClass(constant)) {
                if (constant.cast(object.RClass).super == super) {
                    return constant;
                } else {
                    return error.SuperClassMismatch;
                }
            } else {
                return error.NotAClass;
            }
        } else {
            // Boot the class, then bind it — `defineConst` roots it across the insert
            // and returns the (possibly relocated) value.
            const cls = try self.classBoot(try self.newString(name), super);
            return try self.defineConst(name, cls);
        }
    }

    pub fn defineClass(self: *Runtime, name: []const u8, super: Value) !Value {
        return try self.defineClassUnder(self.cObject, name, super);
    }

    /// Define (or reopen) a top-level module. The mirror of `defineClass`: if the
    /// constant already exists it must itself be a module, else `error.NotAModule`.
    pub fn defineModule(self: *Runtime, name: []const u8) !Value {
        const n = try self.symbols.intern(self.mem, name);

        if (self.cObject.cast(object.RClass).constGet(n)) |constant| {
            if (!object.isModule(constant)) return error.NotAModule;
            return constant;
        } else {
            const mod = try object.RClass.initModule(&self.heap, try self.newString(name), self.cModule);
            return try self.defineConst(name, mod);
        }
    }

    pub fn constSet(self: *Runtime, class: Value, id: SymbolId, val: Value) !void {
        try class.cast(object.RClass).constSet(&self.heap, id, val);
    }

    /// Bind `name = value` in `Object`'s constant table and return the value. Roots
    /// `value` across the insert (which allocates the table) and hands back the
    /// re-derived pointer so a caller holding a freshly built, not-yet-reachable
    /// object gets one that survived any compaction.
    pub fn defineConst(self: *Runtime, name: []const u8, value: Value) !Value {
        var slot = value;
        self.heap.pushTempRoot(&slot);
        defer self.heap.popTempRoot();
        const id = try self.symbols.intern(self.mem, name);
        try self.constSet(self.cObject, id, slot);
        return slot;
    }

    pub fn constGet(self: *const Runtime, id: SymbolId) ?Value {
        // Top-level constants are `Object`'s constants, so a bare `constGet` resolves
        // against `Object`'s table — the counterpart to `defineConst`/`constSet` binding
        // there. `null` when no constant by that name is bound.
        return object.cast(object.RClass, self.cObject).constGet(id);
    }

    /// Bind a native method `name` on `class`. Creates the method's cell and, lazily,
    /// the class's method table (a `SymbolIdHash`). Roots the class and the method cell
    /// across the allocations.
    pub fn defineMethod(self: *Runtime, class: Value, name: []const u8, func: NativeFn, arity: i32) !void {
        const id = try self.intern(name);

        var cls = class;
        self.heap.pushTempRoot(&cls);
        defer self.heap.popTempRoot();

        var m = try object.RMethod.init(&self.heap, @intFromPtr(func), arity);
        self.heap.pushTempRoot(&m);
        defer self.heap.popTempRoot();

        // The method table is a stable `SymbolIdHash` handle — its own backing grows
        // internally on `put`, so unlike `constSet` we never repoint `method_table`.
        if (!cls.cast(object.RClass).method_table.isHeapObject()) {
            const mt = try hash.SymbolIdHash.init(&self.heap, 4, Value.absent);
            self.heap.writeRef(cls, &cls.cast(object.RClass).method_table, mt);
        }
        try cls.cast(object.RClass).method_table.cast(hash.SymbolIdHash).put(&self.heap, id, m);
    }

    /// Resolve `name` on `recv`'s class (walking the superclass chain) and invoke it.
    /// `error.UnknownBuiltin` if nothing along the chain defines it.
    pub fn dispatch(self: *Runtime, name: []const u8, recv: Value, args: []const Value) Error!Value {
        // A name never interned can't have been defined, so there is nothing to find.
        const id = self.symbols.lookup(name) orelse return error.UnknownBuiltin;
        var klass = self.classOf(recv);
        while (klass.isHeapObject()) : (klass = klass.cast(object.RClass).super) {
            const mt = klass.cast(object.RClass).method_table;
            if (mt.isHeapObject()) {
                if (mt.cast(hash.SymbolIdHash).get(id)) |mv| {
                    const m = mv.cast(object.RMethod);
                    if (m.arity >= 0 and @as(usize, @intCast(m.arity)) != args.len) {
                        return error.WrongNumberOfArguments;
                    }
                    const func: NativeFn = @ptrFromInt(m.func);
                    return func(self, recv, args);
                }
            }
        }
        return error.UnknownBuiltin;
    }

    pub fn newString(self: *Runtime, bytes: []const u8) !Value {
        return object.RString.init(&self.heap, bytes, self.cString);
    }

    pub fn newArray(self: *Runtime, cap: usize) !Value {
        return object.RArray.init(&self.heap, cap, self.cArray);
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
        for (self.heap.temp_roots[0..self.heap.temp_root_len]) |slot| {
            if (slot.isHeapObject()) visit(ctx, slot);
        }
    }

    /// Withdraw the root registration and release the tables. Separate from `deinit` so
    /// `VM.init`'s `errdefer` can unwind a failed bootstrap without also tearing down
    /// the heap and collector.
    fn deinitRoots(self: *Runtime) void {
        self.gc.unregister();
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

test "superclass mismatch" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    // set Foo to 1
    _ = try rt.defineClass("Foo", rt.cString);

    const cls = rt.defineClass("Foo", rt.cObject);
    try testing.expectEqual(error.SuperClassMismatch, cls);
}

test "define class when original wasn't a class" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    const name = try rt.symbols.intern(mem, "Foo");

    // set Foo to 1
    try rt.cObject.cast(object.RClass).constSet(&rt.heap, name, Value.fromInt(1));

    const cls = rt.defineClass("Foo", rt.cObject);
    try testing.expectEqual(error.NotAClass, cls);
}

test "define class twice returns same value" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    const cls = try rt.defineClass("Foo", rt.cObject);
    try testing.expectEqual(rt.cClass, rt.classOf(cls));
    try testing.expectEqual(cls, try rt.defineClass("Foo", rt.cObject));
}

test "modules are tagged distinctly from classes" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    const mod = try rt.defineModule("Foo");
    try testing.expect(object.isModule(mod));
    try testing.expect(!object.isClass(mod));

    // Reopening a module with `class` is a TypeError: the constant is not a class.
    try testing.expectError(error.NotAClass, rt.defineClass("Foo", rt.cObject));
    // And `module` on it just returns it again.
    try testing.expectEqual(mod, try rt.defineModule("Foo"));
}

fn answer42(_: *Runtime, _: Value, _: []const Value) Error!Value {
    return Value.fromInt(42);
}

test "method dispatch: definition, inheritance, and miss" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    // Defined on Numeric; a Fixnum receiver finds it by walking Integer -> Numeric.
    try rt.defineMethod(rt.cNumeric, "answer", answer42, 0);
    try testing.expectEqual(Value.fromInt(42), try rt.dispatch("answer", Value.fromInt(7), &.{}));

    // The real `Integer#+` registered by `RNumeric.initialize`.
    try testing.expectEqual(Value.fromInt(5), try rt.dispatch("+", Value.fromInt(2), &.{Value.fromInt(3)}));

    // A name nothing defines (and was never even interned) is `UnknownBuiltin`.
    try testing.expectError(error.UnknownBuiltin, rt.dispatch("nope", Value.fromInt(1), &.{}));
    // Wrong arity is caught before the native runs.
    try testing.expectError(error.WrongNumberOfArguments, rt.dispatch("answer", Value.fromInt(7), &.{Value.fromInt(1)}));
}

test "the bootstrap classes including the knot Class.class == Class" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    const classes = [_]struct { class: Value, super: Value, name: []const u8 }{
        .{ .class = rt.cBasicObject, .super = Value.qnil, .name = "BasicObject" }, // BasicObject < nil
        .{ .class = rt.cObject, .super = rt.cBasicObject, .name = "Object" }, // Object < BasicObject
        .{ .class = rt.cModule, .super = rt.cObject, .name = "Module" }, // Module < Object
        .{ .class = rt.cClass, .super = rt.cModule, .name = "Class" }, // Class < Module
        .{ .class = rt.cRefinement, .super = rt.cModule, .name = "Refinement" }, // Refinement < Module
        .{ .class = rt.cString, .super = rt.cObject, .name = "String" }, // String < Object
        .{ .class = rt.cArray, .super = rt.cObject, .name = "Array" }, // Array < Object
        .{ .class = rt.cNumeric, .super = rt.cObject, .name = "Numeric" }, // Numeric < Object
        .{ .class = rt.cInteger, .super = rt.cNumeric, .name = "Integer" }, // Integer < Numeric
        .{ .class = rt.cNilClass, .super = rt.cObject, .name = "NilClass" }, // NilClass < Object
        .{ .class = rt.cTrueClass, .super = rt.cObject, .name = "TrueClass" }, // TrueClass < Object
        .{ .class = rt.cFalseClass, .super = rt.cObject, .name = "FalseClass" }, // FalseClass < Object
    };

    for (classes) |c| {
        try testing.expectEqual(c.super, object.cast(object.RClass, c.class).super);
        try testing.expectEqual(rt.cClass, object.cast(object.RClass, c.class).header.class);
        try testing.expectEqualStrings(c.name, object.cast(object.RClass, c.class).class2name());
    }
}

test "classOf answers for every kind of Value, immediates included" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    try testing.expectEqual(rt.cInteger, rt.classOf(Value.fromInt(1)));
    try testing.expectEqual(rt.cNilClass, rt.classOf(Value.qnil));
    try testing.expectEqual(rt.cTrueClass, rt.classOf(Value.qtrue));
    try testing.expectEqual(rt.cFalseClass, rt.classOf(Value.qfalse));
    try testing.expectEqual(rt.cString, rt.classOf(try rt.newString("hello")));

    const cls = try rt.defineClass("Foo", rt.cObject);
    try testing.expectEqual(rt.cClass, rt.classOf(cls));
}

test "a class held only by its constant survives a collection with nothing executing" {
    if (build_options.gc_backend != .zig) return error.SkipZigTest;

    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    // What `class Foo; end` will produce: a class with no entry in `classes`, in no
    // register and on no stack, reachable only through the constant that names it.
    const foo = try rt.defineClass("Foo", rt.cObject);

    _ = rt.gc.collect(&rt.heap, rt);
    // It survives: the constant that names it is a real reference the walk has to trace.
    try testing.expect(rt.gc.isLive(foo));
    try testing.expectEqualStrings("Foo", object.cast(object.RClass, foo).class2name());

    // Unbind it and it goes: a constant is an ordinary strong reference, not a
    // permanent pin. This is the case a class *table* could not express — an entry
    // indexed by an ever-growing id would keep every runtime class forever.
    _ = try rt.defineConst("Foo", .qnil);
    _ = rt.gc.collect(&rt.heap, rt);
    try testing.expect(!rt.gc.isLive(foo));
}

test "a core class outlives its own constant, because the class table roots it too" {
    if (build_options.gc_backend != .zig) return error.SkipZigTest;

    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();
    const integer = rt.cInteger;

    // `bootstrap` puts every core class in *both* tables, so while both agree either
    // one alone would keep it alive and neither walk is falsifiable. Take the constant
    // away — Ruby's `Integer = 1`, which warns and rebinds — and the global list is the
    // only thing left holding the cell.
    _ = try rt.defineConst("Integer", Value.fromInt(1));
    _ = rt.gc.collect(&rt.heap, rt);

    // It has to survive: `classOf` reads that cell on every fixnum, so reclaiming it
    // would be a dangling read on the next arithmetic, not mere over-collection.
    try testing.expect(rt.gc.isLive(integer));
}
