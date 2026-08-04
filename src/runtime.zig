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

    // `absent`, not `undefined`. These are roots (see `forEachRoot`), and
    // `bootstrap` allocates — so a collection can walk them while the ones below
    // the current line are still unassigned. `undefined` there is stack garbage
    // that `isHeapObject` will sometimes accept, and the mark phase then traces a
    // bogus pointer and trips the layout switch. `absent` is the sentinel that
    // exists for exactly this ("not yet written", and never a heap object), which
    // is also why `ObjectHeader.class` defaults to it.
    //
    // The same reasoning covers `classBoot` passing `self.cClass` as the class of
    // the first few cells: absent until the knot is tied at the top of
    // `bootstrap`, and skipped by the tracer until then.
    cBasicObject: Value = Value.absent,
    cObject: Value = Value.absent,
    cClass: Value = Value.absent,
    cModule: Value = Value.absent,
    cRefinement: Value = Value.absent,
    cString: Value = Value.absent,
    cArray: Value = Value.absent,
    cNumeric: Value = Value.absent,
    cInteger: Value = Value.absent,
    cNilClass: Value = Value.absent,
    cTrueClass: Value = Value.absent,
    cFalseClass: Value = Value.absent,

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

        try self.nameClass(&self.cBasicObject, "BasicObject");
        try self.nameClass(&self.cObject, "Object");
        try self.nameClass(&self.cModule, "Module");
        try self.nameClass(&self.cClass, "Class");
        try self.nameClass(&self.cString, "String");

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

    /// Give the class held in `slot` its `classpath` string.
    ///
    /// `slot` is the *address* of the root holding the class, not a copy, and the
    /// order below is the whole point: allocate the name first, then re-read the
    /// receiver. Written the obvious way —
    /// `cast(RClass, self.cObject).setClasspath(&heap, try self.newString("Object"))`
    /// — Zig evaluates the receiver into a bare `*RClass` *before* `newString` runs,
    /// so a collection there relocates the class and the store lands in a freed cell.
    fn nameClass(self: *Runtime, slot: *Value, name: []const u8) !void {
        const path = try self.newString(name);
        object.cast(object.RClass, slot.*).setClasspath(&self.heap, path);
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
            // `super` is a by-value copy — the caller read it out of a root slot
            // (`self.cObject`, `self.cModule`, ...) but this frame's copy is invisible
            // to the collector, and `newString` below allocates. Pin it, then read it
            // back through the pinned slot.
            var sup = super;
            const scope = self.heap.pushTempRoots(&.{&sup});
            defer scope.release();

            const classpath = try self.newString(name);
            // Boot the class, then bind it — `defineConst` roots it across the insert
            // and returns the (possibly relocated) value.
            const cls = try self.classBoot(classpath, sup);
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
        // Every `Value`-typed field on `Runtime` — `cObject`, `cInteger`, and the
        // rest of the core class graph — is a root, and has to be visited *as a
        // slot*. `registerGlobal` also puts each of these in `globals`, but that
        // stores a **copy**: a moving collector updates the list entry and leaves
        // the named field pointing at a cell that has been relocated out from
        // under it, after which `classOf` hands back a dangling class for every
        // fixnum. Enumerating the fields rather than listing them by hand is what
        // keeps that fixed — a core class added later is rooted by construction,
        // with no list to forget to update.
        const info = @typeInfo(Runtime).@"struct";
        inline for (info.field_names, info.field_types) |name, FieldType| {
            if (FieldType == Value) {
                const slot = &@field(self, name);
                if (slot.isHeapObject()) visit(ctx, slot);
            }
        }
        // Redundant with the field walk above for the core classes, and not
        // redundant for anything `registerGlobal` roots that has no named field.
        // Visiting a slot twice is harmless: marking is idempotent, and the
        // relocating sweep only rewrites addresses it is still forwarding.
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
    // Allocate first, compare second. Inlined as
    // `expectEqual(rt.cString, rt.classOf(try rt.newString(...)))` this reads
    // `rt.cString` *before* `newString` runs, so under a moving collector the
    // expectation is the pre-relocation address and the actual is the new one.
    const str = try rt.newString("hello");
    try testing.expectEqual(rt.cString, rt.classOf(str));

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
    _ = try rt.defineClass("Foo", rt.cObject);
    const foo_name = try rt.intern("Foo");

    _ = rt.gc.collect(&rt.heap, rt);
    // Read it back *through the constant* rather than keeping the `defineClass`
    // return value. That is both what the test is about — the constant is the only
    // thing holding this class — and what stays correct under a moving collector,
    // where a bare local is a pre-relocation address the walk never saw.
    const foo = rt.constGet(foo_name).?;
    try testing.expect(rt.gc.isLive(foo));
    try testing.expectEqualStrings("Foo", object.cast(object.RClass, foo).class2name());

    // Unbind it and it goes: a constant is an ordinary strong reference, not a
    // permanent pin. This is the case a class *table* could not express — an entry
    // indexed by an ever-growing id would keep every runtime class forever.
    //
    // Counted rather than probed by address. `isLive(foo)` would be the direct
    // question, but a reclaimed address can be handed straight back to a survivor's
    // relocated copy in the same sweep, so under `gc_compact` it answers "still
    // live" for a cell that is long gone. The class and its classpath string are the
    // two cells that lose their last reference here.
    const before = rt.gc.cellCount();
    _ = try rt.defineConst("Foo", .qnil);
    _ = rt.gc.collect(&rt.heap, rt);
    try testing.expectEqual(before - 2, rt.gc.cellCount());
}

test "a core class outlives its own constant, because the class table roots it too" {
    if (build_options.gc_backend != .zig) return error.SkipZigTest;

    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    // `bootstrap` puts every core class in *both* tables, so while both agree either
    // one alone would keep it alive and neither walk is falsifiable. Take the constant
    // away — Ruby's `Integer = 1`, which warns and rebinds — and the global list is the
    // only thing left holding the cell.
    _ = try rt.defineConst("Integer", Value.fromInt(1));
    _ = rt.gc.collect(&rt.heap, rt);

    // It has to survive: `classOf` reads that cell on every fixnum, so reclaiming it
    // would be a dangling read on the next arithmetic, not mere over-collection.
    // Asked through `rt.cInteger` rather than a copy taken before the collection —
    // that field is a root, so under `gc_compact` it names the relocated cell, and a
    // stale local would fail here for the wrong reason. Reading the classpath back
    // out is the part that would not survive a bogus answer: it dereferences the
    // class *and* the string hanging off it.
    try testing.expect(rt.gc.isLive(rt.cInteger));
    try testing.expectEqualStrings("Integer", object.cast(object.RClass, rt.cInteger).class2name());
}

test "the core class fields are roots in their own right, so relocation updates them" {
    if (build_options.gc_backend != .zig) return error.SkipZigTest;

    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    // Compaction is switched on *after* boot so the addresses below are the ones
    // bootstrap produced; what is under test is the fix-up, not the bootstrap.
    rt.gc.gc_compact = true;

    const old_integer = rt.cInteger.raw();
    const old_string = rt.cString.raw();
    _ = rt.gc.collect(&rt.heap, rt);

    // Every core class is named twice: by its `Runtime` field and by a *copy* of
    // that field in `globals`. `forEachRoot` used to walk only the copies, which a
    // moving collector happily updates while leaving the field naming a cell that
    // has been relocated out from under it. Nothing failed then only because
    // nothing moved.
    try testing.expect(rt.cInteger.raw() != old_integer);
    try testing.expect(rt.cString.raw() != old_string);

    // The consequence the field walk exists to prevent: `classOf` reads `cInteger`
    // on every fixnum and `RString.init` reads `cString` on every string literal,
    // so a stale field is a dangling class on the next arithmetic — not a leak.
    try testing.expectEqual(rt.cInteger, rt.classOf(Value.fromInt(1)));
    try testing.expectEqualStrings("Integer", object.cast(object.RClass, rt.cInteger).class2name());

    const str = try rt.newString("hello");
    try testing.expectEqual(rt.cString, rt.classOf(str));
}
