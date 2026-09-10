const std = @import("std");
const build_options = @import("build_options");
const Value = @import("value.zig").Value;
const RString = @import("string.zig").RString;
const RClass = @import("class.zig").RClass;
const RArray = @import("array.zig").RArray;
const RRange = @import("range.zig").RRange;
const RMethod = @import("method.zig").RMethod;
const RMethodDef = @import("method.zig").RMethodDef;
const RCRef = @import("method.zig").RCRef;
const RBlock = @import("method.zig").RBlock;
const RISeq = @import("iseq.zig").RISeq;
const object = @import("object.zig");
const env = @import("env.zig");
const Gc = @import("gc.zig").Gc;
const Heap = @import("heap.zig").Heap;
const symbol = @import("symbol.zig");
const ShapeTree = @import("shape.zig").ShapeTree;
const ShapeId = @import("shape.zig").ShapeId;
const SymbolId = symbol.SymbolId;
const SymbolTable = symbol.SymbolTable;
const hash = @import("hash.zig");
const RHash = hash.RHash;
const RSet = hash.RSet;
const RNumeric = @import("numeric.zig").RNumeric;
const Sprintf = @import("sprintf.zig");
const IO = @import("io.zig");
const RThread = @import("thread.zig").RThread;
const REncoding = @import("encoding.zig").REncoding;
const encoding = @import("encoding.zig");
const regexp = @import("regexp.zig");
const RRegexp = regexp.RRegexp;
const RMatchData = regexp.RMatchData;
const version = @import("version.zig");
const interp = @import("backends/vm/interpreter.zig");
const VM = interp.VM;
const RObject = object.RObject;
const RFields = object.RFields;
const handle = @import("handle.zig");
const RException = @import("exception.zig").RException;
const ObjectHeader = object.ObjectHeader;

/// Errors a method call can surface. Kept here (not on the interpreter) so native
/// methods and `dispatch` share one set; `VM.Error` is a superset of it.
///
/// Short because everything a Ruby program can be blamed for is a `RubyException` now:
/// what is left is the two ways the process itself gives up, and the features that do
/// not exist yet.
pub const Error = error{
    NotImplemented,
    OutOfMemory,
    RubyException,
};

/// A native (Zig-implemented) method: `(runtime, receiver, args) -> value`. `args`
/// excludes the receiver. Stored type-erased in an `RMethodDef`; `dispatch` casts back.
pub const NativeFn = *const fn (*Runtime, Value, []const Value) Error!Value;

/// Compile-time bridge from a natural-signature method to the uniform `NativeFn`.
/// Returns the wrapped function pointer and the arity inferred from the signature
/// (`-1` when the method takes the raw `[]const Value`, otherwise one per `Value`
/// parameter after the receiver). The interpreter arity-checks before dispatch, so
/// the fixed-arity wrapper can index `args` without bounds worries.
fn nativeWrap(comptime f: anytype) struct { func: NativeFn, arity: i32 } {
    const Fn = @TypeOf(f);
    const params = @typeInfo(Fn).@"fn".param_types;

    if (params.len == 3 and params[2].? == []const Value) {
        const W = struct {
            fn call(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
                return f(rt, recv, args);
            }
        };
        return .{ .func = &W.call, .arity = -1 };
    }

    const n = params.len - 2;
    const W = struct {
        fn call(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
            var tuple: std.meta.ArgsTuple(Fn) = undefined;
            tuple[0] = rt;
            tuple[1] = recv;
            inline for (0..n) |i| tuple[i + 2] = args[i];
            return @call(.auto, f, tuple);
        }
    };
    return .{ .func = &W.call, .arity = @intCast(n) };
}

/// CRuby's `main_to_s`: `main`, and not `#<Object:0x...>`, is what the top-level
/// `self` prints as. Backs both `to_s` and `inspect` on its singleton.
fn mainToS(rt: *Runtime, _: Value) Error!Value {
    return rt.newString("main");
}

pub const AllocFn = *const fn (*Runtime, Value) Error!Value;

pub const Runtime = struct {
    /// One entry of the constant table. Flat rather than a `SymbolId`-keyed map: the
    /// values are roots, so the walk wants a contiguous array, and there is no lookup
    /// from Ruby source yet to make `constGet`'s scan matter. It becomes a map when
    /// there is a caller that notices.
    pub const Constant = struct { name: SymbolId, value: Value };

    mem: std.mem.Allocator,
    gc: Gc,
    heap: Heap,
    booting: bool = true,
    class_count: usize = 0,
    symbols: SymbolTable = .{},
    /// Ivar layouts. Per-`Runtime` because its edges are keyed by `SymbolId`,
    /// which `symbols` above interns per-`Runtime`. Set in `init`, not defaulted:
    /// it reserves address space and can fail.
    shapes: ShapeTree,

    current_thread: Value = Value.absent,
    main_thread: Value = Value.absent,

    scheduler: @import("scheduler.zig").Scheduler = .{},

    /// A copy of the environment captured at boot and exposed through `ENV`.
    environ_map: std.process.Environ.Map = undefined,
    environ_initialized: bool = false,

    cArray: Value = Value.absent,
    cBasicObject: Value = Value.absent,
    cClass: Value = Value.absent,
    cEncoding: Value = Value.absent,
    cFalseClass: Value = Value.absent,
    cFile: Value = Value.absent,
    cFloat: Value = Value.absent,
    cFrozenCore: Value = Value.absent,
    cHash: Value = Value.absent,
    cInteger: Value = Value.absent,
    cIO: Value = Value.absent,
    cISeq: Value = Value.absent,
    cMatchData: Value = Value.absent,
    cMethod: Value = Value.absent,
    cModule: Value = Value.absent,
    cNilClass: Value = Value.absent,
    cNumeric: Value = Value.absent,
    cObject: Value = Value.absent,
    cProc: Value = Value.absent,
    cRange: Value = Value.absent,
    cRefinement: Value = Value.absent,
    cRegexp: Value = Value.absent,
    cSet: Value = Value.absent,
    cString: Value = Value.absent,
    cSymbol: Value = Value.absent,
    cThread: Value = Value.absent,
    cTrueClass: Value = Value.absent,
    mKernel: Value = Value.absent,
    mRubyVM: Value = Value.absent,
    frozen_core: Value = Value.absent,

    /// The 103 immortal `Encoding` objects, indexed by `encoding.Index`. A
    /// `Value` field, so `forEachRoot` keeps them alive by reflection.
    encodings: Value = Value.absent,

    cException: Value = Value.absent,
    eStandardError: Value = Value.absent,
    eRuntimeError: Value = Value.absent,
    eFrozenError: Value = Value.absent,
    eNoMethodError: Value = Value.absent,
    eArgumentError: Value = Value.absent,
    eNameError: Value = Value.absent,
    eTypeError: Value = Value.absent,
    eLocalJumpError: Value = Value.absent,
    eSystemStackError: Value = Value.absent,
    eIOError: Value = Value.absent,
    eScriptError: Value = Value.absent,
    eLoadError: Value = Value.absent,
    eNotImplementedError: Value = Value.absent,
    eEncodingError: Value = Value.absent,
    eRegexpError: Value = Value.absent,
    eIndexError: Value = Value.absent,
    /// `Encoding::CompatibilityError` — nested, so it is defined in `encoding.zig`
    /// alongside the class it lives under.
    eCompatibilityError: Value = Value.absent,

    /// The in flight exception or `nil`
    errinfo: Value = Value.qnil,

    /// The lexical scope a top-level program runs in: `Object`, with nothing outside
    /// it. `VM.eval` hands this to the outermost frame as its `%cref` argument, which
    /// is what makes `Foo = 1` at the top of a file bind into `Object`.
    ///
    /// Built once and reused rather than made per `eval` for the ordinary reason a
    /// singleton is: two top-level evaluations are the same lexical scope, and if they
    /// were not — `load(path, wrap: true)` wraps the program in an anonymous module —
    /// the caller would be passing its own cref in anyway. A `Value` field, so the
    /// field walk in `forEachRoot` roots it with no list to update.
    top_cref: Value = Value.absent,

    /// The object a top-level program runs as: Ruby's `main`. CRuby's `Init_top_self`
    /// builds it as a plain `Object` instance whose singleton prints as "main", and
    /// this is the same object — `VM.eval` hands it to the outermost frame as `self`.
    ///
    /// A `Value` field, so the walk in `forEachRoot` roots it.
    top_self: Value = Value.absent,

    global_variables: Value = Value.absent,

    id_initialize: SymbolId = @fromBackingInt(@intCast(std.math.maxInt(u32))),
    id_hash: SymbolId = @fromBackingInt(@intCast(std.math.maxInt(u32))),
    id_eql: SymbolId = @fromBackingInt(@intCast(std.math.maxInt(u32))),
    id_eq: SymbolId = @fromBackingInt(@intCast(std.math.maxInt(u32))),
    id_backref: SymbolId = @fromBackingInt(@intCast(std.math.maxInt(u32))),

    /// The VM that executes `.iseq` methods, set by `VM.init`. `null` for test
    /// runtimes, where `dispatch` reports `error.NotImplemented` instead.
    vm: ?*VM = null,

    pub fn init(mem: std.mem.Allocator, gc: Gc) !*Runtime {
        const rt = try mem.create(Runtime);
        errdefer mem.destroy(rt);
        rt.* = .{ .mem = mem, .gc = gc, .heap = undefined, .shapes = undefined };
        rt.shapes = try ShapeTree.init();
        // `heap` holds `&rt.gc`, which is stable because `rt` is heap-allocated.
        rt.heap = Heap.init(&rt.gc);
        object.seedHashSalt();
        return rt;
    }

    /// Define enough of the class graph to start using the main API.
    pub fn bootstrap(self: *Runtime, environ: std.process.Environ) !void {
        self.environ_map = try environ.createMap(self.mem);
        self.environ_initialized = true;
        errdefer {
            self.environ_map.deinit();
            self.environ_initialized = false;
        }

        // Onigmo's encoding registry is process-wide, so this is a no-op after
        // the first `Runtime`. See `regexp.init`.
        regexp.init();

        // Define enough stuff that we can start using the main API
        self.cBasicObject = try self.bootClass(null, "BasicObject", Value.qnil);
        self.cObject = try self.bootClass(null, "Object", self.cBasicObject);
        self.cModule = try self.bootClass(self.cObject, "Object", self.cObject);
        self.cClass = try self.bootClass(self.cObject, "Object", self.cModule);
        self.cString = try self.bootClass(self.cObject, "String", self.cObject);

        self.cBasicObject.cast(ObjectHeader).setClass(&self.heap, self.cClass);
        self.cObject.cast(ObjectHeader).setClass(&self.heap, self.cClass);
        self.cModule.cast(ObjectHeader).setClass(&self.heap, self.cClass);
        self.cClass.cast(ObjectHeader).setClass(&self.heap, self.cClass);
        self.cString.cast(ObjectHeader).setClass(&self.heap, self.cClass);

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

        // Use normal public API for setting up classes. Each lands in a `Value` field,
        // which is all it takes to be a root — see `forEachRoot`.
        self.cRefinement = try self.defineClass("Refinement", self.cModule);
        self.cArray = try self.defineClass("Array", self.cObject);
        self.cRange = try self.defineClass("Range", self.cObject);
        self.cHash = try self.defineClass("Hash", self.cObject);
        self.cSet = try self.defineClass("Set", self.cObject);
        self.cNumeric = try self.defineClass("Numeric", self.cObject);
        self.cInteger = try self.defineClass("Integer", self.cNumeric);
        self.cFloat = try self.defineClass("Float", self.cNumeric);
        self.cNilClass = try self.defineClass("NilClass", self.cObject);
        self.cTrueClass = try self.defineClassUnder(self.cObject, "TrueClass", self.cObject);
        self.cFalseClass = try self.defineClassUnder(self.cObject, "FalseClass", self.cObject);
        self.cSymbol = try self.defineClass("Symbol", self.cObject);
        self.cIO = try self.defineClass("IO", self.cObject);
        self.cThread = try self.defineClass("Thread", self.cObject);

        // File is IO with a class of its own — same `.io` layout, but its instances
        // own their descriptor (`autoclose`). The Ruby side (builtin/file.rb) reopens
        // this to hang `File.open`/`File.read` on it.
        self.cFile = try self.defineClass("File", self.cIO);

        self.cException = try self.defineClass("Exception", self.cObject);
        self.eStandardError = try self.defineClass("StandardError", self.cException);
        self.eRuntimeError = try self.defineClass("RuntimeError", self.eStandardError);
        self.eFrozenError = try self.defineClass("FrozenError", self.eRuntimeError);
        self.eArgumentError = try self.defineClass("ArgumentError", self.eStandardError);
        self.eTypeError = try self.defineClass("TypeError", self.eStandardError);
        self.eNameError = try self.defineClass("NameError", self.eStandardError);
        self.eNoMethodError = try self.defineClass("NoMethodError", self.eNameError);
        self.eLocalJumpError = try self.defineClass("LocalJumpError", self.eStandardError);
        self.eSystemStackError = try self.defineClass("SystemStackError", self.cException);
        self.eIOError = try self.defineClass("IOError", self.eStandardError);
        self.eScriptError = try self.defineClass("ScriptError", self.cException);
        self.eLoadError = try self.defineClass("LoadError", self.eScriptError);
        self.eNotImplementedError = try self.defineClass("NotImplementedError", self.eScriptError);
        self.eIndexError = try self.defineClass("IndexError", self.eStandardError);
        self.eRegexpError = try self.defineClass("RegexpError", self.eStandardError);

        // The outermost lexical scope, now that there is an `Object` for it to name.
        self.top_cref = try RCRef.init(&self.heap, self.cObject, Value.qnil, .public);

        self.id_initialize = try self.intern("initialize");
        self.id_hash = try self.intern("hash");
        self.id_eql = try self.intern("eql?");
        self.id_eq = try self.intern("==");
        self.id_backref = try self.intern("$~");

        // Before `RObject.initialize`, which defines methods on it. `Object` includes
        // it, so everything inherits from `Object` finds them.
        self.mKernel = try self.defineModule("Kernel");
        try self.includeModule(self.cObject, self.mKernel);

        try RObject.initialize(self);
        try RException.initialize(self);
        try RNumeric.initialize(self);
        try RString.initialize(self);
        try Sprintf.initialize(self);
        try RArray.initialize(self);
        try RRange.initialize(self);
        try RHash.initialize(self);
        try RSet.initialize(self);
        try RClass.initialize(self);
        try RISeq.initialize(self);
        try RMethod.initialize(self);
        try RBlock.initialize(self);
        try REncoding.initialize(self);
        try RRegexp.initialize(self);
        try RMatchData.initialize(self);
        try RThread.initialize(self);
        try env.initialize(self);

        self.mRubyVM = try self.defineModule("RubyVM");
        self.cFrozenCore = try self.defineClassUnder(self.mRubyVM, "FrozenCore", self.cBasicObject);
        self.frozen_core = try RObject.init(&self.heap, self.cFrozenCore);
        self.frozen_core.freeze();
        try self.undefAllocFunc(self.cFrozenCore);
        try self.defineMethod(self.cFrozenCore, "raise", RException.kernelRaise);

        try self.undefAllocFunc(self.cInteger);
        try self.undefAllocFunc(self.cFloat);
        try self.undefAllocFunc(self.cIO);
        try self.undefAllocFunc(self.cFile);

        // `$stdout` / `$stderr`: IO objects over fds 1 and 2, so builtin `puts`
        // and `print` can write through the object model.
        try self.globalSet(try self.intern("$stdout"), try IO.RIO.init(&self.heap, self.cIO, 1, false));
        try self.globalSet(try self.intern("$stderr"), try IO.RIO.init(&self.heap, self.cIO, 2, false));
        try self.globalSet(try self.intern("$VERBOSE"), Value.qfalse);
        try self.undefAllocFunc(self.cNilClass);
        try self.undefAllocFunc(self.cTrueClass);
        try self.undefAllocFunc(self.cFalseClass);
        try self.undefAllocFunc(self.cSymbol);
        try self.undefAllocFunc(self.cClass);
        try self.undefAllocFunc(self.cModule);

        try self.defineStringConst("RUBY_ENGINE", version.engine);
        try self.defineStringConst("RUBY_VERSION", version.version);
        try self.defineStringConst("RUBY_PLATFORM", version.platform);
        try self.defineStringConst("RUBY_DESCRIPTION", version.description);

        // Last, like CRuby's `Init_top_self`: it needs `Object` to have an allocator
        // and a `Kernel` to inherit, so everything above has to be standing first.
        try self.initTopSelf();
    }

    /// CRuby's `Init_top_self`: build `main`.
    ///
    /// It is deliberately unremarkable — a plain `Object` instance, allocated through
    /// `Object`'s own allocator the way `Object.new` would, with two singleton methods
    /// so it prints as "main" instead of `#<Object:0x...>`. Everything else that makes
    /// top-level code behave the way it does lives elsewhere: `top_cref` is what puts
    /// constants and `def`s on `Object`, not this object.
    fn initTopSelf(self: *Runtime) !void {
        const scope = self.heap.scope();
        defer scope.release();

        const alloc = self.allocFuncFor(self.cObject) orelse return error.NotImplemented;
        // Assigned before anything else allocates, so the root walk keeps it alive
        // across the metaclass and the two method cells below.
        self.top_self = try alloc(self, self.cObject);

        // Held because `defineMethod` allocates twice and can move it; `self.top_self`
        // is a root and would be updated, but the metaclass is only this local.
        const meta = scope.holdRef(try self.singletonClassOf(self.top_self));
        try self.defineMethod(meta.get(), "to_s", mainToS);
        // CRuby aliases `inspect` to `to_s` here. With no alias mechanism yet, both
        // names on one function is the same thing observably.
        try self.defineMethod(meta.get(), "inspect", mainToS);
    }

    fn defineStringConst(self: *Runtime, name: []const u8, bytes: []const u8) !void {
        const scope = self.heap.scope();
        defer scope.release();
        const str = scope.holdRef(try self.newString(bytes));
        try self.constSet(self.cObject, try self.intern(name), str.get());
    }

    /// Give the class held in `slot` its `classpath` string.
    ///
    /// `slot` is the *address* of the root holding the class, not a copy, and the
    /// order below is the whole point: allocate the name first, then re-read the
    /// receiver. Written the obvious way —
    /// `self.cObject.cast(RClass).setClasspath(&heap, try self.newString("Object"))`
    /// — Zig evaluates the receiver into a bare `*RClass` *before* `newString` runs,
    /// so a collection there relocates the class and the store lands in a freed cell.
    fn nameClass(self: *Runtime, slot: *Value, name: []const u8) !void {
        const path = try self.newString(name);
        slot.*.cast(RClass).setClasspath(&self.heap, path);
    }

    fn classBoot(self: *Runtime, name: Value, super: Value) !Value {
        const cls = try RClass.init(&self.heap, name, super, self.cClass);
        // A class with no `initialize` of its own still allocates for the inherited
        // one, and `methodTableSet` will never run for it.
        self.recomputeIvarEstimate(cls);
        return cls;
    }

    fn moduleBoot(self: *Runtime, name: Value) !Value {
        return try RClass.initModule(&self.heap, name, self.cModule);
    }

    pub fn intern(self: *Runtime, string: []const u8) !SymbolId {
        return try self.symbols.intern(self.mem, string);
    }

    // Boots a class under another class. The caller stores the result in a `Value`
    // field, which is what roots it.
    fn bootClass(self: *Runtime, outer: ?Value, name: []const u8, super: Value) !Value {
        _ = outer;

        const cls = try self.classBoot(Value.qnil, super);

        _ = try self.symbols.intern(self.mem, name);
        return cls;
    }

    pub fn classOf(self: *const Runtime, v: Value) Value {
        // Fixnums first: the one case that is a bit pattern rather than a distinct
        // word, and the common one.
        if (v.isFixnum()) return self.cInteger;
        if (v.isFlonum()) return self.cFloat;
        if (v.isSymbol()) return self.cSymbol;
        if (v.isHeapObject()) {
            const cls = v.header().class;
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
            _ => unreachable,
        };
    }

    /// Get or lazily create `obj`'s singleton class (metaclass). CRuby model: a
    /// class's metaclass has as its super the metaclass of the class's super,
    /// created on the way up and bottoming out at `Class` (so `Foo.new` still
    /// resolves and subclasses inherit class methods); any other object's
    /// singleton has the object's own class as its super. Modules interrupting a
    /// class's super chain are not handled yet — the chain stops at `Class`.
    pub fn singletonClassOf(self: *Runtime, obj_in: Value) !Value {
        const scope = self.heap.scope();
        defer scope.release();
        const obj = scope.holdRef(obj_in);

        // Already has one? Its class is a singleton whose `attached` is itself.
        const cur = self.classOf(obj.get());
        if (cur.isHeapObject() and cur.cast(RClass).attached == obj.get()) return cur;

        var super_meta: Value = self.cClass;
        if (obj.get().isClass() or obj.get().isModule()) {
            const s = obj.get().cast(RClass).super;
            if (s.isClass()) super_meta = try self.singletonClassOf(s);
        } else {
            super_meta = cur;
        }

        const sm = scope.holdRef(super_meta);
        const meta = try RClass.initSingleton(&self.heap, sm.get(), self.cClass, obj.get());
        // The allocation above may have moved `obj`; re-read before writing it.
        obj.get().cast(ObjectHeader).setClass(&self.heap, meta);
        return meta;
    }

    pub fn defineClassUnder(self: *Runtime, outer: Value, name: []const u8, super: Value) !Value {
        const n = try self.symbols.intern(self.mem, name);

        if (outer.cast(RClass).constGet(n)) |constant| {
            if (constant.isClass()) {
                if (constant.superclassOf() == super) {
                    return constant;
                } else {
                    return self.raisef(self.eTypeError, "superclass mismatch for class {s}", .{name});
                }
            } else {
                return self.raisef(self.eTypeError, "{s} is not a class", .{name});
            }
        } else {
            const scope = self.heap.scope();
            defer scope.release();
            const sup = scope.holdRef(super);
            const under = scope.holdRef(outer);

            const classpath = if (outer == self.cObject)
                try self.newString(name)
            else blk: {
                var buf: [256]u8 = undefined;
                const outer_name = under.get().cast(RClass).class2name();
                const path = std.fmt.bufPrint(&buf, "{s}::{s}", .{ outer_name, name }) catch name;
                break :blk try self.newString(path);
            };
            const cls = scope.holdRef(try self.classBoot(classpath, sup.get()));
            try self.constSet(under.get(), n, cls.get());
            return cls.get();
        }
    }

    pub fn defineClass(self: *Runtime, name: []const u8, super: Value) !Value {
        return try self.defineClassUnder(self.cObject, name, super);
    }

    /// Define (or reopen) a top-level module
    pub fn defineModule(self: *Runtime, name: []const u8) !Value {
        const n = try self.symbols.intern(self.mem, name);

        if (self.cObject.cast(RClass).constGet(n)) |constant| {
            if (!constant.isModule()) {
                return self.raisef(self.eTypeError, "{s} is not a module", .{name});
            }
            return constant;
        }

        const scope = self.heap.scope();
        defer scope.release();
        const mod = scope.holdRef(try self.moduleBoot(try self.newString(name)));
        try self.constSet(self.cObject, n, mod.get());
        return mod.get();
    }

    /// The node in `klass`'s ancestry that stands for `owner` — `owner` itself for a
    /// class or module, or the iclass proxying it. `includeModule`'s duplicate check
    /// keeps that node unique per chain, so the first hit is the only one.
    fn chainNodeFor(klass: Value, owner: Value) ?Value {
        var c = klass;
        while (c.isHeapObject()) : (c = c.cast(RClass).super) {
            if (c.resolveIClass() == owner) return c;
        }
        return null;
    }

    /// Is `owner` already somewhere in `klass`'s ancestry? Compared through
    /// `resolveIClass`, so a module reached through an iclass counts as present.
    fn chainHas(klass: Value, owner: Value) bool {
        return chainNodeFor(klass, owner) != null;
    }

    pub fn includeModule(self: *Runtime, klass: Value, mod: Value) !void {
        if (!mod.isModule()) {
            return self.raisef(
                self.eTypeError,
                "wrong argument type {s} (expected Module)",
                .{self.nameOfClassOf(mod)},
            );
        }

        const scope = self.heap.scope();
        defer scope.release();
        // Allocating an iclass can move any of these, so the walk reads them all back
        // through handles rather than from the by-value copies it was handed.
        const cls = scope.holdRef(klass);
        const insert = scope.holdRef(klass);
        const cursor = scope.holdRef(mod);

        while (cursor.get().isHeapObject()) : (cursor.set(cursor.get().cast(RClass).super)) {
            const owner = cursor.get().resolveIClass();
            if (chainHas(cls.get(), owner)) continue;

            // `initIClass` holds both arguments, so reading them here is safe; `insert`
            // is re-read after it returns.
            const ic = try RClass.initIClass(&self.heap, owner, insert.get().cast(RClass).super);
            insert.get().cast(RClass).setSuper(&self.heap, ic);
            insert.set(ic);
        }

        // The chain just grew, so a module's `initialize` may now be on it.
        self.recomputeIvarEstimate(cls.get());
    }

    pub fn constSet(self: *Runtime, class: Value, id: SymbolId, val: Value) !void {
        try class.cast(RClass).constSet(&self.heap, id, val);
    }

    pub fn defineConst(self: *Runtime, name: []const u8, value: Value) !Value {
        const scope = self.heap.scope();
        defer scope.release();
        const held = scope.holdRef(value);
        const id = try self.symbols.intern(self.mem, name);
        try self.constSet(self.cObject, id, held.get());
        return held.get();
    }

    pub fn constGet(self: *const Runtime, id: SymbolId) ?Value {
        // Top-level constants are `Object`'s constants, so a bare `constGet` resolves
        // against `Object`'s table — the counterpart to `defineConst`/`constSet` binding
        // there. `null` when no constant by that name is bound.
        return self.cObject.cast(RClass).constGet(id);
    }

    /// Set `$~` and hand the match back, so a match method can `return
    /// rt.setBackref(...)`. A plain global for now: CRuby scopes the backref to
    /// the calling frame, which means a match inside a method is visible to its
    /// caller here and is not in CRuby.
    pub fn setBackref(self: *Runtime, m: Value) Error!Value {
        try self.globalSet(self.id_backref, m);
        return m;
    }

    pub fn backref(self: *const Runtime) Value {
        return self.globalGet(self.id_backref);
    }

    pub fn globalGet(self: *const Runtime, id: SymbolId) Value {
        if (!self.global_variables.isHeapObject()) return Value.qnil;
        return self.global_variables.cast(hash.SymbolIdHash).get(&self.symbols, id) orelse Value.qnil;
    }

    pub fn globalSet(self: *Runtime, id: SymbolId, val: Value) !void {
        // Allocating the table can fire a GC that moves `val`; hold it across the init.
        const scope = self.heap.scope();
        defer scope.release();
        const held = scope.holdRef(val);
        if (!self.global_variables.isHeapObject()) {
            self.global_variables = try hash.SymbolIdHash.init(&self.heap, 4, Value.absent);
        }
        try self.global_variables.cast(hash.SymbolIdHash).put(&self.symbols, &self.heap, id, held.get());
    }

    pub fn ivarGet(self: *const Runtime, recv: Value, name: SymbolId) Value {
        if (!recv.isHeapObject()) return Value.qnil;
        const header = recv.header();
        const index = self.shapes.indexOf(header.shape().id, name) orelse return Value.qnil;
        return header.fieldsBase()[index];
    }

    pub fn ivarSet(self: *Runtime, recv: Value, name: SymbolId, val: Value) Error!void {
        if (recv.isFrozen()) return self.raiseFrozen(recv);
        if (recv.header().shape().layout == .side_table) return error.NotImplemented;

        const scope = self.heap.scope();
        defer scope.release();
        const obj = scope.hold(ObjectHeader, recv);
        const held = scope.holdRef(val);

        // The tree allocates from `self.mem`, not the object heap, so resolving the
        // name cannot move `obj` — only `ensureFields` below can.
        var advance_to: ?ShapeId = null;
        const index = self.shapes.indexOf(obj.ptr().shape().id, name) orelse blk: {
            const next = try self.shapes.transition(self.mem, obj.ptr().shape().id, name) orelse
                return error.NotImplemented; // the shape budget is spent: go complex (§6)
            advance_to = next;
            break :blk self.shapes.at(next).field_count - 1;
        };

        try self.ensureFields(obj, index);
        self.heap.writeRef(obj.ptr().fieldsOwner(), &obj.ptr().fieldsBase()[index], held.get());

        // Read fresh and assign only the id: `layout` may have changed under us in
        // `ensureFields`, and `capacity` was never ours to write. An overwrite of a
        // name the object already had transitions nothing and so touches no bits.
        if (advance_to) |id| {
            var word = obj.ptr().shape();
            word.id = id;
            obj.ptr().setShape(word);
        }
    }

    fn ensureFields(self: *Runtime, obj: handle.Local(ObjectHeader), index: u8) !void {
        const have = obj.ptr().fieldsBase().len;
        if (index < have) return;

        const scope = self.heap.scope();
        defer scope.release();
        // Doubling, floored at 4: a constructor setting three ivars should allocate
        // once. Capped at 255 because a shape's `field_count` is a u8.
        const want: u8 = @intCast(@min(255, @max(4, @as(u16, index) + 1, have * 2)));
        const fresh = scope.holdRef(try RFields.init(&self.heap, want));

        {
            // Copy through the barrier one slot at a time: values moving into a fresh
            // cell are edges the collector has to be told about.
            const src = obj.ptr().fieldsBase();
            const dst = fresh.get().cast(RFields).slots();
            for (src, dst[0..src.len]) |v, *slot| self.heap.writeRef(fresh.get(), slot, v);
        }

        // Clear the slot region before installing the pointer. Slot 0 is about to
        // become that pointer; the rest are dead once spilled, and leaving the copied
        // references there would retain them for the object's whole life — the
        // over-retention the single `forEachReference` arm depends on not existing.
        // An already-spilled receiver (a class, or an object regrowing) clears the
        // one word holding the old cell, which is what wants dropping anyway.
        @memset(obj.ptr().fieldSlots(), Value.qundef);
        self.heap.writeRef(obj.get(), &obj.ptr().fieldSlots()[0], fresh.get());

        var word = obj.ptr().shape();
        word.layout = .spilled;
        obj.ptr().setShape(word);
    }

    pub fn crefConstGet(self: *const Runtime, cref: Value, id: SymbolId) ?Value {
        _ = self;
        const innermost = cref.cast(RCRef);

        var scope: ?*RCRef = innermost;
        while (scope) |s| : (scope = s.outer()) {
            if (s.crefClass().cast(RClass).constGet(id)) |found| return found;
        }

        var klass = innermost.crefClass().cast(RClass).super;
        while (klass.isHeapObject()) : (klass = klass.cast(RClass).super) {
            if (klass.resolveIClass().cast(RClass).constGet(id)) |found| return found;
        }

        return null;
    }

    pub fn crefConstDefined(self: *const Runtime, cref: Value, id: SymbolId) bool {
        _ = self;
        const innermost = cref.cast(RCRef);

        var scope: ?*RCRef = innermost;
        while (scope) |s| : (scope = s.outer()) {
            if (s.crefClass().cast(RClass).constDefined(id)) return true;
        }

        var klass = innermost.crefClass().cast(RClass).super;
        while (klass.isHeapObject()) : (klass = klass.cast(RClass).super) {
            if (klass.resolveIClass().cast(RClass).constDefined(id)) return true;
        }

        return false;
    }

    pub fn scopedConstGet(self: *const Runtime, owner: Value, id: SymbolId) ?Value {
        _ = self;
        if (owner.resolveIClass().cast(RClass).constGet(id)) |found| return found;

        var klass = owner.superclassOf();
        while (klass.isHeapObject()) : (klass = klass.cast(RClass).super) {
            if (klass.resolveIClass().cast(RClass).constGet(id)) |found| return found;
        }

        return null;
    }

    pub fn scopedConstDefined(self: *const Runtime, owner: Value, id: SymbolId) bool {
        _ = self;
        if (owner.resolveIClass().cast(RClass).constDefined(id)) return true;

        var klass = owner.superclassOf();
        while (klass.isHeapObject()) : (klass = klass.cast(RClass).super) {
            if (klass.resolveIClass().cast(RClass).constDefined(id)) return true;
        }

        return false;
    }

    pub fn constLookup(self: *Runtime, owner: Value, id: SymbolId) Error!Value {
        const found = if (owner.isCref())
            self.crefConstGet(owner, id)
        else if (owner.isClass() or owner.isModule())
            self.scopedConstGet(owner, id)
        else
            // Only a `::` path can land here; a bare constant's operand is always
            // the cref. Naming the receiver's class rather than inspecting it, which
            // would mean a dispatch from inside the interpreter's arm.
            return self.raisef(self.eTypeError, "resolving ::{s}: expected a class/module, got {s}", .{
                self.symbols.nameOf(id),
                self.nameOfClassOf(owner),
            });

        return found orelse
            self.raisef(self.eNameError, "uninitialized constant {s}", .{self.symbols.nameOf(id)});
    }

    pub fn crefConstSet(self: *Runtime, cref: Value, id: SymbolId, val: Value) !void {
        try self.constSet(cref.cast(RCRef).crefClass(), id, val);
    }

    pub fn constAssign(self: *Runtime, owner: Value, id: SymbolId, val: Value) Error!void {
        const target = if (owner.isCref())
            owner.cast(RCRef).crefClass()
        else if (owner.isClass() or owner.isModule())
            owner
        else
            return self.raisef(self.eTypeError, "assigning ::{s}: expected a class/module, got {s}", .{
                self.symbols.nameOf(id),
                self.nameOfClassOf(owner),
            });
        if (target.isFrozen()) return self.raiseFrozen(target);
        try self.constSet(target, id, val);
    }

    /// Register a native method written with a *natural* Zig signature:
    /// `fn(*Runtime, recv)`, `fn(*Runtime, recv, a)`, `fn(*Runtime, recv, a, b)`,
    /// … each extra parameter a `Value`; or `fn(*Runtime, recv, []const Value)`
    /// for a variadic method. The arity is inferred and a wrapper with the
    /// uniform `NativeFn` shape is generated at comptime, so method bodies read
    /// their arguments by name instead of indexing an `args` slice.
    pub fn defineMethod(self: *Runtime, class: Value, name: []const u8, comptime f: anytype) !void {
        const w = comptime nativeWrap(f);
        return self.defineMethodRaw(class, name, w.func, w.arity);
    }

    pub fn defineSingletonMethod(self: *Runtime, class: Value, name: []const u8, comptime f: anytype) !void {
        const meta = try self.singletonClassOf(class);
        return try self.defineMethod(meta, name, f);
    }

    fn defineMethodRaw(self: *Runtime, class: Value, name: []const u8, func: NativeFn, arity: i32) !void {
        const scope = self.heap.scope();
        defer scope.release();
        // Interning may allocate. Keep the receiver current before it does: callers
        // commonly obtain `class` from an allocation such as `singletonClassOf`.
        const cls = scope.holdRef(class);
        const id = try self.intern(name);
        try self.defineEntry(cls.get(), id, .{ .native = .{ .func = @intFromPtr(func), .arity = arity } }, .public);
    }

    /// Register a frame-special method (`RMethodDef.initFrameSpecial`) on `class`.
    pub fn defineFrameSpecialMethod(self: *Runtime, class: Value, name: []const u8, kind: RMethodDef.Kind, arity: i32) !void {
        const id = try self.intern(name);
        try self.defineEntry(class, id, .{ .frame_special = .{ .kind = kind, .arity = arity } }, .private);
    }

    /// Which body `defineEntry` should build. A tagged union rather than four
    /// near-identical define paths, so the hold discipline the split needs — two
    /// allocations where there used to be one — lives in exactly one place.
    pub const DefSpec = union(enum) {
        native: struct { func: usize, arity: i32 },
        iseq: struct { iseq: Value, cref: Value },
        frame_special: struct { kind: RMethodDef.Kind, arity: i32 },
        zsuper,
        existing: Value,
    };

    /// Build a body and the entry that names it, and install the entry on `class`.
    /// Every reference the caller handed in is held: the def allocation can move the
    /// class, the entry allocation can move the def, and the table insert can move
    /// the entry.
    pub fn defineEntry(self: *Runtime, class: Value, id: SymbolId, spec: DefSpec, visibility: RMethod.Visibility) !void {
        const scope = self.heap.scope();
        defer scope.release();
        const cls = scope.holdRef(class);

        const def = scope.holdRef(switch (spec) {
            .native => |n| try RMethodDef.initNative(&self.heap, n.func, n.arity, id),
            .iseq => |i| try RMethodDef.initISeq(&self.heap, i.iseq, i.cref, id),
            .frame_special => |f| try RMethodDef.initFrameSpecial(&self.heap, f.kind, f.arity, id),
            .zsuper => try RMethodDef.initZSuper(&self.heap, id),
            .existing => |d| d,
        });
        const entry = scope.holdRef(try RMethod.init(&self.heap, def.get(), cls.get(), id, visibility, self.booting));

        try self.methodTableSet(cls.get(), id, entry.get());
    }

    /// The entry a class body or a top-level program runs under. In no method table:
    /// the frame header needs an entry to reach `cref` through, and this code has no
    /// name and no slot of its own.
    pub fn newFrameEntry(self: *Runtime, iseq: Value, cref: Value) !Value {
        const scope = self.heap.scope();
        defer scope.release();
        const cr = scope.holdRef(cref);
        const def = scope.holdRef(try RMethodDef.initISeq(&self.heap, iseq, cr.get(), RMethod.no_name));
        return RMethod.init(&self.heap, def.get(), cr.get().cast(RCRef).crefClass(), RMethod.no_name, .public, self.booting);
    }

    pub fn aliasMethod(self: *Runtime, class: Value, alias_id: SymbolId, original_id: SymbolId) !void {
        if (class.isFrozen()) return self.raiseFrozen(class);

        const found = self.findInstanceMethod(class, original_id) orelse
            return self.raiseUndefinedMethod(class, original_id);

        // The last delegating entry on the way up decides visibility, matching CRuby:
        // a `public :foo` below a `private :foo` does not carry into the alias.
        var visi: ?RMethod.Visibility = null;
        const orig = self.resolveZSuperVisi(class, found, &visi) orelse
            return self.raiseUndefinedMethod(class, original_id);

        return self.defineEntry(
            class,
            alias_id,
            .{ .existing = orig.cast(RMethod).def },
            visi orelse orig.cast(RMethod).visibility,
        );
    }

    pub fn defineISeqMethod(self: *Runtime, cref: Value, id: SymbolId, is: Value) !void {
        const target = cref.cast(RCRef).crefClass();

        if (target.isFrozen()) return self.raiseFrozen(target);

        const visibility = if (id == self.id_initialize)
            .private
        else
            cref.cast(RCRef).visibility;

        // All three are the caller's by-value copies — for the VM prong, registers and
        // a pool slot it read before this call. `defineEntry` holds each of them
        // across the two allocations and the table insert.
        return self.defineEntry(
            target,
            id,
            .{ .iseq = .{ .iseq = is, .cref = cref } },
            visibility,
        );
    }

    pub fn defineSingletonISeqMethod(self: *Runtime, recv: Value, id: SymbolId, cref: Value, is: Value) !void {
        if (recv.isHeapObject() and recv.isFrozen()) return self.raiseFrozen(recv);

        const scope = self.heap.scope();
        defer scope.release();
        const rec = scope.holdRef(recv);
        const cr = scope.holdRef(cref);
        const seq = scope.holdRef(is);
        // An enum value, immune to the relocations `singletonClassOf` can cause.
        const visibility = cref.cast(RCRef).visibility;

        const meta = scope.holdRef(try self.singletonClassOf(rec.get()));
        return self.defineEntry(
            meta.get(),
            id,
            .{ .iseq = .{ .iseq = seq.get(), .cref = cr.get() } },
            visibility,
        );
    }

    pub fn defineModuleISeq(self: *Runtime, cbase: Value, id: SymbolId, outer_cref: Value, iseq: Value) !Value {
        const scope = self.heap.scope();
        defer scope.release();
        // All by-value copies out of VM registers, invisible to the collector.
        const base = scope.holdRef(cbase);
        const outer = scope.holdRef(outer_cref);
        const seq = scope.holdRef(iseq);

        // CRuby names the offending value here ("5 is not a class/module"), which needs
        // an `inspect` this runtime does not have yet.
        if (!base.get().isClass() and !base.get().isModule()) {
            return self.raiseWith(self.eTypeError, "the enclosing scope is not a class or module");
        }

        const cls = if (base.get().cast(RClass).constGet(id)) |existing| reopen: {
            if (!existing.isModule()) {
                return self.raisef(self.eTypeError, "{s} is not a module", .{self.symbols.nameOf(id)});
            }
            break :reopen scope.holdRef(existing);
        } else create: {
            const classpath = try self.newString(self.symbols.nameOf(id));
            const created = scope.holdRef(try self.moduleBoot(classpath));
            // Set the class constant before executing the class body.
            try self.constSet(base.get(), id, created.get());
            break :create created;
        };

        const cref = scope.holdRef(try RCRef.init(&self.heap, cls.get(), outer.get(), .public));
        return try self.newFrameEntry(seq.get(), cref.get());
    }

    /// Returns a method entry that is used as the context for evaluating the
    /// class body.  The entry's def points at the cbase for the current class, so
    /// everything will look up the right class.
    pub fn defineClassISeq(self: *Runtime, cbase: Value, id: SymbolId, super: Value, outer_cref: Value, iseq: Value) !Value {
        const scope = self.heap.scope();
        defer scope.release();
        // All by-value copies out of VM registers, invisible to the collector.
        const base = scope.holdRef(cbase);
        const sup = scope.holdRef(super);
        const outer = scope.holdRef(outer_cref);
        const seq = scope.holdRef(iseq);

        if (!base.get().isClass() and !base.get().isModule()) {
            return self.raiseWith(self.eTypeError, "the enclosing scope is not a class or module");
        }
        if (sup.get() != Value.qnil and !sup.get().isClass()) {
            return self.raisef(
                self.eTypeError,
                "superclass must be an instance of Class (given an instance of {s})",
                .{self.nameOfClassOf(sup.get())},
            );
        }

        const cls = if (base.get().cast(RClass).constGet(id)) |existing| reopen: {
            if (!existing.isClass()) {
                return self.raisef(self.eTypeError, "{s} is not a class", .{self.symbols.nameOf(id)});
            }
            if (sup.get() != Value.qnil and existing.superclassOf() != sup.get()) {
                return self.raisef(
                    self.eTypeError,
                    "superclass mismatch for class {s}",
                    .{self.symbols.nameOf(id)},
                );
            }
            break :reopen scope.holdRef(existing);
        } else create: {
            const classpath = try self.newString(self.symbols.nameOf(id));
            const created = scope.holdRef(try self.classBoot(
                classpath,
                if (sup.get() == Value.qnil) self.cObject else sup.get(),
            ));
            // Set the class constant before executing the class body.
            try self.constSet(base.get(), id, created.get());
            break :create created;
        };

        // Give the class its metaclass now.
        _ = try self.singletonClassOf(cls.get());

        const cref = scope.holdRef(try RCRef.init(&self.heap, cls.get(), outer.get(), .public));
        return try self.newFrameEntry(seq.get(), cref.get());
    }

    pub fn defineSingletonClassISeq(self: *Runtime, recv: Value, outer_cref: Value, iseq: Value) !Value {
        const scope = self.heap.scope();
        defer scope.release();
        const r = scope.holdRef(recv);
        const outer = scope.holdRef(outer_cref);
        const seq = scope.holdRef(iseq);

        const sclass = scope.holdRef(try self.singletonClassOf(r.get()));

        const cref = scope.holdRef(try RCRef.init(&self.heap, sclass.get(), outer.get(), .public));
        return try self.newFrameEntry(seq.get(), cref.get());
    }

    fn methodTableSet(self: *Runtime, class: Value, id: SymbolId, m: Value) !void {
        const scope = self.heap.scope();
        defer scope.release();
        // The class is held because the table allocation below can move it.
        const cls = scope.hold(RClass, class);
        const meth = scope.holdRef(m);

        // What `Method#name` reports and what a visibility change reads to decide
        // whether it may mutate in place rather than install a delegating entry.
        std.debug.assert(m.cast(RMethod).owner == class);
        std.debug.assert(m.cast(RMethod).name == id);

        // The method table is a stable `SymbolIdHash` handle — its own backing grows
        // internally on `put`, so unlike `constSet` we never repoint `method_table`.
        if (!cls.ptr().method_table.isHeapObject()) {
            const mt = try hash.SymbolIdHash.init(&self.heap, 4, Value.absent);
            self.heap.writeRef(cls.get(), &cls.ptr().method_table, mt);
        }
        try cls.ptr().method_table.cast(hash.SymbolIdHash).put(&self.symbols, &self.heap, id, meth.get());

        if (id == self.id_initialize) self.recomputeIvarEstimate(cls.get());
    }

    fn recomputeIvarEstimate(self: *Runtime, class: Value) void {
        var total: usize = 0;
        var klass = class;
        while (klass.isHeapObject()) : (klass = klass.cast(RClass).super) {
            // Advance along `klass`, but read through the iclass: an included module's
            // `initialize` counts, and the iclass is a view onto the module's table.
            const mt = klass.resolveIClass().cast(RClass).method_table;
            if (!mt.isHeapObject()) continue;
            const m = mt.cast(hash.SymbolIdHash).get(&self.symbols, self.id_initialize) orelse continue;
            const def = m.cast(RMethod).body();
            if (def.kind != .iseq) continue;
            total += ivarsAssignedBy(def.iseq());
        }
        // Clamped here so the read side is a bare field access.
        class.cast(RClass).size_estimate = @min(total, RObject.max_capacity);
    }

    /// How many distinct ivars `iseq` assigns.
    fn ivarsAssignedBy(iseq: Value) u8 {
        const seq = iseq.cast(RISeq);
        const syms = seq.symbolIds();

        var seen: [RObject.max_capacity]SymbolId = undefined;
        var n: usize = 0;
        insns: for (seq.insns()) |word| {
            const op: interp.Op = @fromBackingInt(@intCast(@as(u8, @truncate(word))));
            if (op != .strivar) continue;
            const name = syms[@as(interp.SetIvar, @bitCast(word)).sym];
            // Linear, because `n` is bounded by the ivars one method assigns.
            for (seen[0..n]) |s| if (s == name) continue :insns;
            if (n == seen.len) break;
            seen[n] = name;
            n += 1;
        }
        return @intCast(n);
    }

    pub fn defineAllocFunc(self: *Runtime, class: Value, func: AllocFn) !void {
        _ = self;
        class.cast(RClass).alloc_func = func;
    }

    pub fn undefAllocFunc(self: *Runtime, class: Value) !void {
        _ = self;
        class.cast(RClass).alloc_func = undefinedAlloc;
    }

    fn undefinedAlloc(rt: *Runtime, class: Value) Error!Value {
        return rt.raisef(rt.eTypeError, "allocator undefined for {s}", .{class.cast(RClass).class2name()});
    }

    pub fn allocFuncFor(self: *const Runtime, class: Value) ?AllocFn {
        _ = self;
        var klass = class;
        while (klass.isHeapObject()) : (klass = klass.cast(RClass).super) {
            if (klass.resolveIClass().cast(RClass).alloc_func) |f| return f;
        }
        return null;
    }

    pub fn findMethod(self: *Runtime, recv: Value, id: SymbolId) ?Value {
        var klass = self.classOf(recv);
        while (klass.isHeapObject()) : (klass = klass.cast(RClass).super) {
            const mt = klass.resolveIClass().cast(RClass).method_table;
            if (mt.isHeapObject()) {
                if (mt.cast(hash.SymbolIdHash).get(&self.symbols, id)) |mv| return mv;
            }
        }
        return null;
    }

    /// Look up an *instance* method by name, starting from `class` itself (not its
    /// metaclass) and walking `super`. This is the table `def` writes into and the one
    /// `private :foo` re-tags — distinct from `findMethod`, which starts at `classOf`.
    pub fn findInstanceMethod(self: *Runtime, class: Value, id: SymbolId) ?Value {
        var klass = class;
        while (klass.isHeapObject()) : (klass = klass.cast(RClass).super) {
            const mt = klass.resolveIClass().cast(RClass).method_table;
            if (mt.isHeapObject()) {
                if (mt.cast(hash.SymbolIdHash).get(&self.symbols, id)) |mv| return mv;
            }
        }
        return null;
    }

    /// A method-name argument to `private`/`public`/`protected`: a Symbol or a String.
    pub fn nameArgToId(self: *Runtime, v: Value) !SymbolId {
        if (v.isSymbol()) return v.toSymbolId();
        if (v.isString()) return self.intern(v.cast(RString).slice());
        return self.raisef(self.eTypeError, "{s} is not a symbol nor a string", .{self.nameOfClassOf(v)});
    }

    /// Is `mod` in the receiver's ancestry?
    pub fn isKindOf(self: *const Runtime, recv: Value, mod: Value) bool {
        return chainNodeFor(self.classOf(recv), mod) != null;
    }

    /// Where a `super` from `entry` resumes: the chain node one past the one `entry`
    /// was found in. `chain` is the ancestry the finding lookup walked — `classOf(recv)`
    /// for `findMethod`, the class itself for `findInstanceMethod`. `null` means there is
    /// no enclosing method, which is `eval` and class and module bodies.
    pub fn superStartInChain(self: *const Runtime, chain: Value, entry: Value) ?Value {
        const e = entry.cast(RMethod);
        if (e.name == RMethod.no_name) return null;
        const id = e.body().original_id;
        // `owner` names the position only when the entry sits where its definition
        // does: the entry is the definition's own, and no iclass proxies it.
        if (e.name == id and !e.owner.isModule()) return e.owner.cast(RClass).super;
        // Otherwise the position is wherever this chain maps `original_id` to this same
        // definition — the includer's iclass for a module method, and the original
        // owner's node for an alias, whose own `owner` is the aliasing class.
        var k = chain;
        while (k.isHeapObject()) : (k = k.cast(RClass).super) {
            const mt = k.resolveIClass().cast(RClass).method_table;
            if (!mt.isHeapObject()) continue;
            const found = mt.cast(hash.SymbolIdHash).get(&self.symbols, id) orelse continue;
            if (found.cast(RMethod).def == e.def) return k.cast(RClass).super;
        }
        // Only reachable if the definition left the chain since the lookup — a frame
        // whose method was redefined out from under it. Degrade rather than crash.
        return e.owner.cast(RClass).super;
    }

    /// `superStartInChain` for an entry reached through `findMethod`.
    pub fn superStart(self: *const Runtime, recv: Value, entry: Value) ?Value {
        return self.superStartInChain(self.classOf(recv), entry);
    }

    pub fn resolveZSuper(self: *Runtime, chain: Value, entry: Value) ?Value {
        var ignored: ?RMethod.Visibility = null;
        return self.resolveZSuperVisi(chain, entry, &ignored);
    }

    /// `resolveZSuper`, also reporting the last delegating entry's visibility.
    /// Terminates because every hop starts strictly further down `chain`.
    pub fn resolveZSuperVisi(self: *Runtime, chain: Value, entry: Value, visi: *?RMethod.Visibility) ?Value {
        var v = entry;
        while (v.cast(RMethod).body().kind == .zsuper) {
            visi.* = v.cast(RMethod).visibility;
            const start = self.superStartInChain(chain, v) orelse return null;
            v = self.findInstanceMethod(start, v.cast(RMethod).body().original_id) orelse
                return null;
        }
        return v;
    }

    pub fn equal(self: *Runtime, a: Value, b: Value) Error!bool {
        if (a.raw() == b.raw()) return true;
        return (try self.dispatch(self.id_eq, a, &.{b})).isTruthy();
    }

    pub fn dispatch(self: *Runtime, id: SymbolId, recv: Value, args: []const Value) Error!Value {
        return self.dispatchWithBlock(id, recv, args, .qnil);
    }

    pub fn dispatchWithBlock(self: *Runtime, id: SymbolId, recv: Value, args: []const Value, blk: Value) Error!Value {
        const mv = self.findMethod(recv, id) orelse return self.raiseNoMethod(recv, id);
        return self.dispatchEntryWithBlock(mv, id, recv, args, blk);
    }

    pub fn dispatchEntry(self: *Runtime, entry: Value, id: SymbolId, recv: Value, args: []const Value) Error!Value {
        return self.dispatchEntryWithBlock(entry, id, recv, args, .qnil);
    }

    pub fn dispatchEntryWithBlock(self: *Runtime, entry: Value, id: SymbolId, recv: Value, args: []const Value, blk: Value) Error!Value {
        const mv = self.resolveZSuper(self.classOf(recv), entry) orelse return self.raiseNoMethod(recv, id);
        const def = mv.cast(RMethod).body();
        const ar = def.arity();
        if (ar.has_rest) {
            if (args.len < ar.required) return self.raiseArityAtLeast(args.len, ar.required);
        } else if (args.len != ar.required) {
            return self.raiseArity(args.len, ar.required);
        }
        switch (def.kind) {
            .native => {
                const func: NativeFn = @ptrFromInt(def.func());
                return func(self, recv, args);
            },
            .iseq => {
                const vm = self.vm orelse return error.NotImplemented;
                return vm.callISeqMethodWithBlock(mv, recv, args, blk);
            },
            .block_given => return error.NotImplemented,
            .block_call => {
                const vm = self.vm orelse return error.NotImplemented;
                return vm.callBlock(recv, args);
            },
            .zsuper => unreachable, // `resolveZSuper` returns no such entry
        }
    }

    fn raiseUndefinedMethod(self: *Runtime, class: Value, id: SymbolId) Error {
        return self.raisef(
            self.eNameError,
            "undefined method '{s}' for class '{s}'",
            .{ self.symbols.nameOf(id), class.cast(RClass).class2name() },
        );
    }

    pub fn exportMethod(self: *Runtime, class: Value, id: SymbolId, visi: RMethod.Visibility) !void {
        const found = self.findInstanceMethod(class, id) orelse
            return self.raiseUndefinedMethod(class, id);

        // What makes `private :foo` idempotent instead of stacking an entry per call.
        if (found.cast(RMethod).visibility == visi) return;

        if (found.cast(RMethod).owner == class) {
            found.cast(RMethod).visibility = visi;
            return;
        }
        try self.defineEntry(class, id, .zsuper, visi);
    }

    /// Call a Ruby method by name from native code. Interns `name` (which may
    /// allocate), finds the method on `recv`'s class, and dispatches — native
    /// directly, iseq by re-entering the VM. The caller must hold `recv` and
    /// `args` across this call if they are heap references, since interning and
    /// the method body can both trigger a collection.
    ///
    /// Prefer `dispatch` with a cached `SymbolId` on a hot path: the intern here
    /// is a table lookup *and* the one allocation callers have to hold across.
    pub fn callRuby(self: *Runtime, recv: Value, name: []const u8, args: []const Value) Error!Value {
        const id = try self.intern(name);
        return self.dispatch(id, recv, args);
    }

    pub fn newString(self: *Runtime, bytes: []const u8) !Value {
        return RString.init(&self.heap, bytes, self.cString);
    }

    pub fn newStringIn(self: *Runtime, bytes: []const u8, enc: encoding.Index) !Value {
        return RString.initIn(&self.heap, bytes, self.cString, enc);
    }

    /// A frozen string literal, for an ISeq's constant pool.
    pub fn newFrozenString(self: *Runtime, bytes: []const u8) !Value {
        return RString.initFrozen(&self.heap, bytes, self.cString);
    }

    pub fn newFrozenStringIn(self: *Runtime, bytes: []const u8, enc: encoding.Index) !Value {
        return RString.initFrozenIn(&self.heap, bytes, self.cString, enc);
    }

    /// Build an exception of `class` with `message`, for a raise from Zig. `class` is
    /// whatever `raise` was handed, so it is checked here rather than trusted.
    pub fn newException(self: *Runtime, class: Value, message: Value) !Value {
        if (!class.isClass()) return self.raiseWith(self.eTypeError, "exception class/object expected");
        return RException.init(&self.heap, class, message);
    }

    pub fn isExceptionInstance(self: *const Runtime, v: Value) bool {
        _ = self;
        return v.isHeapObject() and v.header().bits.layout == .exception;
    }

    /// Build an exception and report it as in flight. Every interpreter site that
    /// used to `return error.SomethingRubyish` becomes a call to this.
    pub fn raiseWith(self: *Runtime, class: Value, message: []const u8) Error {
        // Not through `newException`: that one checks its class and reports the failure
        // by raising, which would come back here. Every caller below passes a class
        // straight out of a bootstrap field, so the assert is the whole check needed.
        std.debug.assert(class.isClass());
        // `class` is a by-value copy out of a root slot, and `newString` below allocates:
        // a compacting collection there moves the class and leaves this frame holding its
        // old address, which the exception would then carry as its class word.
        const scope = self.heap.scope();
        defer scope.release();
        const cls = scope.holdRef(class);
        // If building the message or the exception fails there is nothing better to
        // report than the allocation failure itself, so let it propagate: an
        // out-of-memory during a raise is not a Ruby-level condition.
        const msg = self.newString(message) catch |err| return err;
        self.errinfo = RException.init(&self.heap, cls.get(), msg) catch |err| return err;
        return error.RubyException;
    }

    /// `raiseWith` with a formatted message, for the ones that name a class or a method.
    pub fn raisef(self: *Runtime, class: Value, comptime fmt: []const u8, args: anytype) Error {
        const msg = std.fmt.allocPrint(self.mem, fmt, args) catch |err| return err;
        defer self.mem.free(msg);
        return self.raiseWith(class, msg);
    }

    /// `NoMethodError` worded as CRuby words it, `prefix` naming the kind of miss. The
    /// receiver half is CRuby's `%3$s%4$s` (`rb_make_no_method_exception`): named by what
    /// it is where that reads better than naming its class.
    fn raiseNoMethodAs(self: *Runtime, comptime prefix: []const u8, recv: Value, id: SymbolId) Error {
        const name = self.symbols.nameOf(id);
        const e = self.eNoMethodError;
        if (recv == Value.qnil) return self.raisef(e, prefix ++ " '{s}' for nil", .{name});
        if (recv == Value.qtrue) return self.raisef(e, prefix ++ " '{s}' for true", .{name});
        if (recv == Value.qfalse) return self.raisef(e, prefix ++ " '{s}' for false", .{name});
        if (recv.isClass()) {
            return self.raisef(e, prefix ++ " '{s}' for class {s}", .{ name, recv.cast(RClass).class2name() });
        }
        if (recv.isModule()) {
            return self.raisef(e, prefix ++ " '{s}' for module {s}", .{ name, recv.cast(RClass).class2name() });
        }
        if (recv == self.top_self) return self.raisef(e, prefix ++ " '{s}' for main", .{name});
        return self.raisef(e, prefix ++ " '{s}' for an instance of {s}", .{ name, self.nameOfClassOf(recv) });
    }

    pub fn raiseNoMethod(self: *Runtime, recv: Value, id: SymbolId) Error {
        return self.raiseNoMethodAs("undefined method", recv, id);
    }

    /// `super` found no method above the running entry (`../ruby/vm_eval.c:995`).
    pub fn raiseNoSuperMethod(self: *Runtime, recv: Value, id: SymbolId) Error {
        return self.raiseNoMethodAs("super: no superclass method", recv, id);
    }

    /// `super` in a class body, a module body, or `eval` — the frame's entry carries
    /// `RMethod.no_name` (`../ruby/vm_insnhelper.c:5086`).
    pub fn raiseSuperOutsideMethod(self: *Runtime) Error {
        return self.raiseWith(self.eNoMethodError, "super called outside of method");
    }

    /// `NoMethodError` for a private method reached through a non-`self` receiver,
    /// worded as CRuby words it.
    pub fn raisePrivateMethod(self: *Runtime, recv: Value, id: SymbolId) Error {
        const name = self.symbols.nameOf(id);
        const e = self.eNoMethodError;
        if (recv.isClass()) {
            return self.raisef(e, "private method '{s}' called for class {s}", .{ name, recv.cast(RClass).class2name() });
        }
        if (recv.isModule()) {
            return self.raisef(e, "private method '{s}' called for module {s}", .{ name, recv.cast(RClass).class2name() });
        }
        return self.raisef(e, "private method '{s}' called for an instance of {s}", .{ name, self.nameOfClassOf(recv) });
    }

    /// `FrozenError`. CRuby appends `: <recv.inspect>`; supplied only where it costs
    /// no dispatch, since calling `inspect` from a raise path re-enters Ruby.
    pub fn raiseFrozen(self: *Runtime, recv: Value) Error {
        const e = self.eFrozenError;
        if (recv.isClass() or recv.isModule()) {
            return self.raisef(e, "can't modify frozen {s}: {s}", .{ self.nameOfClassOf(recv), recv.cast(RClass).class2name() });
        }
        if (recv == Value.qnil) return self.raiseWith(e, "can't modify frozen NilClass: nil");
        if (recv == Value.qtrue) return self.raiseWith(e, "can't modify frozen TrueClass: true");
        if (recv == Value.qfalse) return self.raiseWith(e, "can't modify frozen FalseClass: false");
        return self.raisef(e, "can't modify frozen {s}", .{self.nameOfClassOf(recv)});
    }

    /// `ArgumentError` for a fixed arity. A method whose arity is a range words its own.
    pub fn raiseArity(self: *Runtime, given: usize, expected: i32) Error {
        return self.raisef(
            self.eArgumentError,
            "wrong number of arguments (given {d}, expected {d})",
            .{ given, expected },
        );
    }

    /// `ArgumentError` for a variadic method (a `*rest` parameter): only a lower bound.
    pub fn raiseArityAtLeast(self: *Runtime, given: usize, min: usize) Error {
        return self.raisef(
            self.eArgumentError,
            "wrong number of arguments (given {d}, expected {d}+)",
            .{ given, min },
        );
    }

    /// Use this for anything user facing that wants to look at the class
    pub fn realClassOf(self: *const Runtime, v: Value) Value {
        var cls = self.classOf(v);
        while (cls.isHeapObject() and cls.isFakeClass()) cls = cls.cast(RClass).super;
        return cls;
    }

    /// The name of `v`'s class, for a message that has to say what something is.
    pub fn nameOfClassOf(self: *const Runtime, v: Value) []const u8 {
        return self.realClassOf(v).cast(RClass).class2name();
    }

    pub fn dupString(self: *Runtime, src: Value) !Value {
        return RString.initFrom(&self.heap, src, self.cString);
    }

    pub fn dupArray(self: *Runtime, src: Value) !Value {
        return RArray.dup(&self.heap, src);
    }

    pub fn dupFrozenString(self: *Runtime, src: Value) !Value {
        return RString.initFrozenFrom(&self.heap, src, self.cString);
    }

    pub fn newArray(self: *Runtime, cap: usize) !Value {
        return RArray.init(&self.heap, cap, self.cArray);
    }

    pub fn newRange(self: *Runtime, begin: Value, end: Value, exclude_end: bool) !Value {
        return RRange.init(&self.heap, self.cRange, begin, end, exclude_end);
    }

    pub fn newHash(self: *Runtime, cap: usize) !Value {
        return RHash.init(&self.heap, cap, self.cHash);
    }

    pub fn forEachRoot(self: *Runtime, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        // Every `Value`-typed field is a root and must be visited *as a slot*. A
        // parallel `globals` list once held **copies**; a moving collector updated the
        // copy and left the named field on a relocated cell, so `classOf` handed back a
        // dangling class for every fixnum. Walking the fields fixes that and retires
        // the list: a core class added later is rooted by construction. Roots that are
        // not named fields need their own walk, like the handle stack below.
        const info = @typeInfo(Runtime).@"struct";
        inline for (info.field_names, info.field_types) |name, FieldType| {
            if (FieldType == Value) {
                const slot = &@field(self, name);
                if (slot.isHeapObject()) visit(ctx, slot);
            }
        }
        // The per-thread handle stacks are scanned via each thread's `scanRoots`; this is
        // only the default stack, used before a VM boots and for a bare heap.
        for (self.heap.default_handles.handles[0..self.heap.default_handles.len]) |*slot| {
            if (slot.isHeapObject()) visit(ctx, slot);
        }
    }

    pub fn gcForFd(self: *Runtime) void {
        if (build_options.gc_backend == .zig) {
            if (self.gc.root_walk != null) {
                const stats = self.gc.collectRegistered(&self.heap);
                self.gc.afterCollect(stats.live);
            }
        } else {
            // MMTk finalization resurrects, so a single cycle may not have run the
            // `close` yet; the bounded retry in `File.open` calls this again.
            self.gc.requestGc();
        }
    }

    /// Withdraw the root registration and release the tables. Separate from `deinit` so
    /// `VM.init`'s `errdefer` can unwind a failed bootstrap without also tearing down
    /// the heap and collector.
    fn deinitRoots(self: *Runtime) void {
        self.gc.unregister();
        if (self.environ_initialized) self.environ_map.deinit();
        self.symbols.deinit(self.mem);
        self.shapes.deinit(self.mem);
    }

    pub fn deinit(self: *Runtime) void {
        self.deinitRoots();
        // Frees the registry array only; the ECs it points at are owned by the VM
        // (main_ec) and by their fibers.
        self.scheduler.deinit(self.mem);
        self.heap.deinit();
        self.gc.deinit();
        self.mem.destroy(self);
    }
};

const testing = std.testing;

/// Expect `result` to have raised `class` with `message`, reading the object back out of
/// `errinfo` where a raise leaves it.
///
/// `class` comes in by pointer, not by value: `result` is evaluated before this call and
/// may have collected, so a `Value` argument would be the pre-collection address of a
/// class the compaction has since moved.
pub fn expectRaised(rt: *Runtime, class: *const Value, message: []const u8, result: anytype) !void {
    try testing.expect(class.isHeapObject());
    try testing.expectError(error.RubyException, result);
    try testing.expectEqual(class.*, rt.classOf(rt.errinfo));
    try testing.expectEqualStrings(message, rt.errinfo.cast(RException).message.cast(RString).slice());
}

/// A bootstrapped runtime with no execution context: the collector registered as the
/// runtime's own root source — so its permanent roots (the class graph and the
/// constants) are the whole precise root set — and `bootstrap` run. This is what
/// `VM.init` does minus the interpreter, which is exactly what these tests want: they
/// exercise the object model, and "with nothing executing" is literally true here.
/// A registered, bootstrapped runtime — the harness for any test that needs the class
/// graph but not the compiler. `pub` so the files that own a core class (`hash.zig`,
/// and whatever follows) can test their own `initialize` without going through the VM.
pub fn bootedRuntime(mem: std.mem.Allocator) !*Runtime {
    const rt = try Runtime.init(mem, Gc.init(mem));
    rt.gc.register(rt);
    try rt.bootstrap(testing.environ);
    return rt;
}

fn ivarFixture(rt: *Runtime, const_name: []const u8) !SymbolId {
    _ = try rt.defineConst(const_name, try RObject.init(&rt.heap, rt.cObject));
    return rt.intern(const_name);
}

test "an unset ivar reads as nil; a set one round-trips" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // `@nope` is nil rather than an error, which is what keeps the eventual
    // `load_field` free of an allocator effect.
    const out = (try vm.evalString(mem,
        \\ o = Object.new
        \\ unset = o.instance_variable_get(:@a)
        \\ o.instance_variable_set(:@a, 1)
        \\ [unset, o.instance_variable_get(:@a), o.instance_variable_get(:@b)]
    )).cast(RArray);

    try testing.expectEqual(Value.qnil, try out.get(0));
    try testing.expectEqual(Value.fromInt(1), try out.get(1));
    try testing.expectEqual(Value.qnil, try out.get(2));
}

test "the first ivar is embedded, and rebinding it does not advance the shape" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // One slot comes with the object, so the first ivar needs no cell at all. And
    // overwriting reuses the index, so the shape must not advance — an assignment to
    // a name the object already has is not a new variation.
    const out = (try vm.evalString(mem,
        \\ o = Object.new
        \\ o.instance_variable_set(:@a, 1)
        \\ first = RubyVM::Shape.of(o)
        \\ o.instance_variable_set(:@a, 2)
        \\ again = RubyVM::Shape.of(o)
        \\ [first.storage, first.field_count, first.edge_name,
        \\  first.id == again.id, o.instance_variable_get(:@a)]
    )).cast(RArray);

    try testing.expectEqual(Value.fromSymbolId(try vm.rt.intern("embedded")), try out.get(0));
    try testing.expectEqual(Value.fromInt(1), try out.get(1));
    try testing.expectEqual(Value.fromSymbolId(try vm.rt.intern("@a")), try out.get(2));
    try testing.expectEqual(Value.qtrue, try out.get(3));
    try testing.expectEqual(Value.fromInt(2), try out.get(4));
}

test "the second ivar spills, and takes the first with it" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // The second ivar cannot fit, so slot 0 stops being an ivar and becomes the
    // pointer. `@a` only survives if the spill copied it out first.
    const out = (try vm.evalString(mem,
        \\ o = Object.new
        \\ o.instance_variable_set(:@a, 1)
        \\ before = RubyVM::Shape.of(o).storage
        \\ o.instance_variable_set(:@b, 2)
        \\ after = RubyVM::Shape.of(o)
        \\ [before, after.storage, after.field_count,
        \\  o.instance_variable_get(:@a), o.instance_variable_get(:@b), o.class]
    )).cast(RArray);

    try testing.expectEqual(Value.fromSymbolId(try vm.rt.intern("embedded")), try out.get(0));
    try testing.expectEqual(Value.fromSymbolId(try vm.rt.intern("spilled")), try out.get(1));
    try testing.expectEqual(Value.fromInt(2), try out.get(2));
    try testing.expectEqual(Value.fromInt(1), try out.get(3));
    try testing.expectEqual(Value.fromInt(2), try out.get(4));
    // Spilling must not change what the object *is*.
    try testing.expectEqual(vm.rt.cObject, try out.get(5));
}

test "a spilled object is the same size, and slot 0 becomes a fields cell" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const obj = try vm.evalString(mem,
        \\ o = Object.new
        \\ o.instance_variable_set(:@a, 1)
        \\ o.instance_variable_set(:@b, 2)
        \\ o
    );

    // Neither of these has a Ruby spelling: the cell size the collector reads back
    // out of the header, and the tag on whatever slot 0 now points at.
    try testing.expectEqual(object.RObject.cellSize(1), object.sizeOf(obj));
    try testing.expectEqual(object.Layout.fields, obj.cast(RObject).slots()[0].header().bits.layout);
}

/// A class whose `initialize` assigns three ivars, so its instances are born three
/// slots wide. `n` gates two of them, which is how a test gets a wide object with
/// slots nobody has written: the estimate counts assignments in the iseq, not the
/// ones a particular call reaches.
const wide_class =
    \\ class Wide
    \\   def initialize(n)
    \\     @a = 1
    \\     if n > 1
    \\       @b = 2
    \\       @c = 3
    \\     end
    \\   end
    \\ end
    \\
;

test "a wider-than-minimum object embeds more, and spills only once it is full" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem, wide_class ++
        \\ w = Wide.new(3)
        \\ born = RubyVM::Shape.of(w)
        \\ # Three ivars, three embedded slots: no cell at any point.
        \\ w.instance_variable_set(:@d, 4)
        \\ full = RubyVM::Shape.of(w)
        \\ [born.capacity, born.storage, born.field_count, full.storage, full.field_count,
        \\  w.instance_variable_get(:@a), w.instance_variable_get(:@d)]
    )).cast(RArray);

    try testing.expectEqual(Value.fromInt(3), try out.get(0));
    try testing.expectEqual(Value.fromSymbolId(try vm.rt.intern("embedded")), try out.get(1));
    try testing.expectEqual(Value.fromInt(3), try out.get(2));
    // The fourth is what spills, and the three earlier values have to come along.
    try testing.expectEqual(Value.fromSymbolId(try vm.rt.intern("spilled")), try out.get(3));
    try testing.expectEqual(Value.fromInt(4), try out.get(4));
    try testing.expectEqual(Value.fromInt(1), try out.get(5));
    try testing.expectEqual(Value.fromInt(4), try out.get(6));
}

test "unwritten slots are undefined, and the collector sizes the object from the header" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Three slots wide with only `@a` assigned, so the slots past it stay unwritten —
    // including `baseSizeOf` recovering a size it cannot get from `@sizeOf`.
    const obj = try vm.evalString(mem, wide_class ++ "Wide.new(1)");

    try testing.expectEqual(3, obj.cast(RObject).capacity());
    try testing.expectEqual(object.RObject.cellSize(3), object.sizeOf(obj));
    try testing.expectEqual(Value.qundef, obj.cast(RObject).slots()[1]);
}

test "spilling drops the embedded references it copied out" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Three slots wide with two of them heap references, then a fourth ivar to force
    // the spill. The strings are now reachable only through the cell.
    const obj = try vm.evalString(mem,
        \\ class Spiller
        \\   def initialize; @a = "x"; @b = "y"; @c = 1; end
        \\ end
        \\ s = Spiller.new
        \\ s.instance_variable_set(:@d, 2)
        \\ s
    );
    try testing.expectEqual(.spilled, obj.cast(RObject).shape().layout);

    // The `.object` arm of `forEachReference` traces every slot holding a reference,
    // with no test for which layout the object is in. So a stale embedded copy of
    // `@a` would be traced as well and retain that string for the object's life. The
    // spill clearing the slots it copied out is what keeps that arm correct, and this
    // is that claim: two references out of a spilled object, its class and its cell.
    const Collect = struct {
        seen: [8]Value = undefined,
        n: usize = 0,
        fn f(c: *@This(), slot: *Value) void {
            c.seen[c.n] = slot.*;
            c.n += 1;
        }
        fn has(c: *const @This(), v: Value) bool {
            return std.mem.indexOfScalar(Value, c.seen[0..c.n], v) != null;
        }
    };
    var refs: Collect = .{};
    object.forEachReference(obj, &refs, Collect.f);
    try testing.expectEqual(2, refs.n);
    try testing.expect(refs.has(vm.rt.classOf(obj)));
    try testing.expect(refs.has(obj.cast(RObject).slots()[0]));
}

test "the fields cell grows, and the values set before the growth come with it" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Six names against an initial capacity of four, so the cell is replaced part
    // way through and the earlier values only survive if the copy happens.
    const out = (try vm.evalString(mem,
        \\ o = Object.new
        \\ o.instance_variable_set(:@v0, 0)
        \\ o.instance_variable_set(:@v1, 1)
        \\ o.instance_variable_set(:@v2, 2)
        \\ o.instance_variable_set(:@v3, 3)
        \\ o.instance_variable_set(:@v4, 4)
        \\ o.instance_variable_set(:@v5, 5)
        \\ [o.instance_variable_get(:@v0), o.instance_variable_get(:@v3),
        \\  o.instance_variable_get(:@v5), RubyVM::Shape.of(o).field_count, o]
    )).cast(RArray);

    try testing.expectEqual(Value.fromInt(0), try out.get(0));
    try testing.expectEqual(Value.fromInt(3), try out.get(1));
    try testing.expectEqual(Value.fromInt(5), try out.get(2));
    try testing.expectEqual(Value.fromInt(6), try out.get(3));
    // No Ruby spelling: the cell has to have actually been replaced by a wider one.
    try testing.expect((try out.get(4)).cast(RObject).fieldsBase().len >= 6);
}

test "two objects written in the same order share a shape, and so share indices" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // The whole point of a shape tree: `@a` then `@b` walks the same two edges the
    // second time, so one cached (shape, index) pair serves both receivers.
    const out = (try vm.evalString(mem,
        \\ a = Object.new
        \\ a.instance_variable_set(:@a, 1)
        \\ a.instance_variable_set(:@b, 2)
        \\ b = Object.new
        \\ b.instance_variable_set(:@a, 3)
        \\ b.instance_variable_set(:@b, 4)
        \\ [RubyVM::Shape.of(a).id, RubyVM::Shape.of(b).id, b.instance_variable_get(:@b)]
    )).cast(RArray);

    try testing.expectEqual(try out.get(0), try out.get(1));
    try testing.expectEqual(Value.fromInt(4), try out.get(2));
}

test "a frozen receiver raises FrozenError on an ivar store, and keeps the ivars it has" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // A new name (which would transition the shape) and an overwrite of one it
    // already has (which would not). Both raise. Reads are unaffected and the
    // pre-freeze value is intact: `frozen` shares the shape word with `id`, so a
    // careless write to either would show up here.
    const out = (try vm.evalString(mem,
        \\ o = Object.new
        \\ o.instance_variable_set(:@a, 1)
        \\ o.freeze
        \\ c = []
        \\ m = []
        \\ begin; o.instance_variable_set(:@b, 2); rescue => e; c << e.class; m << e.message; end
        \\ begin; o.instance_variable_set(:@a, 3); rescue => e; c << e.class; m << e.message; end
        \\ [c.length, c[0], m[0], c[1], m[1],
        \\  o.instance_variable_get(:@a), o.instance_variable_get(:@b), o.frozen?]
    )).cast(RArray);

    // The class by identity, not by name: `expectRaised` checks it that way, and the
    // ported test would otherwise pass for any exception carrying the right message.
    try testing.expectEqual(Value.fromInt(2), try out.get(0));
    try testing.expectEqual(vm.rt.eFrozenError, try out.get(1));
    try testing.expectEqualStrings("can't modify frozen Object", (try out.get(2)).cast(RString).slice());
    try testing.expectEqual(vm.rt.eFrozenError, try out.get(3));
    try testing.expectEqualStrings("can't modify frozen Object", (try out.get(4)).cast(RString).slice());
    try testing.expectEqual(Value.fromInt(1), try out.get(5));
    try testing.expectEqual(Value.qnil, try out.get(6));
    try testing.expectEqual(Value.qtrue, try out.get(7));
}

test "FrozenError names the receiver where that costs no dispatch" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // `realClassOf` skips the metaclass, so a class reports `Class` and a module
    // `Module` — the same pair CRuby prints. Immediates are frozen by construction,
    // so they reach the same raise; nil is top-level `self`, which makes `@a = 1` at
    // the top level this error. No inspect suffix on the Integer: naming it would
    // need a dispatch.
    const out = (try vm.evalString(mem,
        \\ class Sealed; end
        \\ Sealed.freeze
        \\ module Locked; end
        \\ Locked.freeze
        \\ r = []
        \\ [Sealed, Locked, nil, true, false, 1].each do |x|
        \\   begin
        \\     x.instance_variable_set(:@a, 1)
        \\   rescue => e
        \\     r << e.class
        \\     r << e.message
        \\   end
        \\ end
        \\ r
    )).cast(RArray);

    const expected = [_][]const u8{
        "can't modify frozen Class: Sealed",
        "can't modify frozen Module: Locked",
        "can't modify frozen NilClass: nil",
        "can't modify frozen TrueClass: true",
        "can't modify frozen FalseClass: false",
        "can't modify frozen Integer",
    };
    try testing.expectEqual(expected.len * 2, out.len());
    for (expected, 0..) |want, i| {
        const at: i64 = @intCast(i * 2);
        try testing.expectEqual(vm.rt.eFrozenError, try out.get(at));
        try testing.expectEqualStrings(want, (try out.get(at + 1)).cast(RString).slice());
    }
}

test "a frozen class refuses a constant assignment" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // The raise, and the constant genuinely not landing: a check that fired after
    // the store would still pass on the message alone.
    const out = (try vm.evalString(mem,
        \\ class Shut; end
        \\ Shut.freeze
        \\ c = nil
        \\ m = nil
        \\ begin; Shut::K = 1; rescue => e; c = e.class; m = e.message; end
        \\ after = nil
        \\ begin; Shut::K; rescue => e; after = e.class; end
        \\ [c, m, after]
    )).cast(RArray);

    try testing.expectEqual(vm.rt.eFrozenError, try out.get(0));
    try testing.expectEqualStrings("can't modify frozen Class: Shut", (try out.get(1)).cast(RString).slice());
    try testing.expectEqual(vm.rt.eNameError, try out.get(2));
}

test "FrozenError is a RuntimeError, so a bare rescue catches it" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // The ancestry stated as the behavior that depends on it: code meaning to catch
    // a frozen-object write writes `rescue RuntimeError` or less. An arm that failed
    // to match would let the exception out and fail the eval outright.
    const out = (try vm.evalString(mem,
        \\ o = Object.new
        \\ o.freeze
        \\ r = []
        \\ begin; o.instance_variable_set(:@a, 1); rescue RuntimeError => e; r << e.class.name; end
        \\ begin; o.instance_variable_set(:@a, 1); rescue StandardError => e; r << e.class.name; end
        \\ begin; o.instance_variable_set(:@a, 1); rescue => e; r << e.class.name; end
        \\ r
    )).cast(RArray);

    try testing.expectEqual(3, out.len());
    for (0..3) |i| {
        try testing.expectEqualStrings("FrozenError", (try out.get(@intCast(i))).cast(RString).slice());
    }
}

test "an ivar keeps its value alive across a collection, and the cell is repointed" {
    if (build_options.gc_backend != .zig) return error.SkipZigTest;

    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Rooted by its constant and re-read after the collect, not held in a scope:
    // `Runtime.forEachRoot` only walks `default_handles`, so a handle taken here
    // would be left pointing at the pre-move address. Two ivars so the object
    // spills — with one it would stay embedded and the cell arm would go untested.
    _ = try vm.evalString(mem,
        \\ O = Object.new
        \\ O.instance_variable_set(:@a, "kept")
        \\ O.instance_variable_set(:@b, 1)
    );
    const at_o = try vm.rt.intern("O");
    const at_a = try vm.rt.intern("@a");

    // The premise, both halves: behind a cell, and the string is a fresh allocation
    // no other name holds, so it survives only if the collector walks object to cell
    // to slot.
    try testing.expectEqual(.spilled, vm.rt.constGet(at_o).?.cast(RObject).shape().layout);
    try testing.expect(vm.rt.ivarGet(vm.rt.constGet(at_o).?, at_a).isHeapObject());

    _ = vm.rt.gc.collect(&vm.rt.heap, vm.rt);

    const kept = vm.rt.ivarGet(vm.rt.constGet(at_o).?, at_a);
    try testing.expect(vm.rt.gc.isLive(kept));
    try testing.expectEqualStrings("kept", kept.cast(RString).slice());
}

test "a class stores its own ivars, and a subclass does not inherit them" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Class-level ivars are per-class storage, not looked up along the ancestor
    // chain — CRuby answers nil for the child too.
    const out = (try vm.evalString(mem,
        \\ class Parent; end
        \\ before = Parent.instance_variable_get(:@a)
        \\ Parent.instance_variable_set(:@a, 1)
        \\ class Child < Parent; end
        \\ [before, Parent.instance_variable_get(:@a), Child.instance_variable_get(:@a)]
    )).cast(RArray);

    try testing.expectEqual(Value.qnil, try out.get(0));
    try testing.expectEqual(Value.fromInt(1), try out.get(1));
    try testing.expectEqual(Value.qnil, try out.get(2));
}

test "a module and a singleton class have field storage too" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Both go through `RClass.initWithLayout`, so both are born spilled with a
    // fields cell. A singleton is the case that would break first if only `.class`
    // were wired up.
    const out = (try vm.evalString(mem,
        \\ module M; end
        \\ M.instance_variable_set(:@a, 1)
        \\ meta = class << Object.new; self; end
        \\ meta.instance_variable_set(:@a, 2)
        \\ [M.instance_variable_get(:@a), RubyVM::Shape.of(M).storage,
        \\  meta.instance_variable_get(:@a), RubyVM::Shape.of(meta).storage]
    )).cast(RArray);

    const spilled = Value.fromSymbolId(try vm.rt.intern("spilled"));
    try testing.expectEqual(Value.fromInt(1), try out.get(0));
    try testing.expectEqual(spilled, try out.get(1));
    try testing.expectEqual(Value.fromInt(2), try out.get(2));
    try testing.expectEqual(spilled, try out.get(3));
}

test "a class past its initial fields capacity regrows and keeps every ivar" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // A class is born `.spilled` with room for `RClass.initial_fields_cap`, so seven
    // names cross into `ensureFields`' grow-and-copy path. It stays spilled: there is
    // no embedded stage to leave.
    const out = (try vm.evalString(mem,
        \\ class Wide; end
        \\ Wide.instance_variable_set(:@a, 0)
        \\ Wide.instance_variable_set(:@b, 1)
        \\ Wide.instance_variable_set(:@c, 2)
        \\ Wide.instance_variable_set(:@d, 3)
        \\ Wide.instance_variable_set(:@e, 4)
        \\ Wide.instance_variable_set(:@f, 5)
        \\ Wide.instance_variable_set(:@g, 6)
        \\ [Wide.instance_variable_get(:@a), Wide.instance_variable_get(:@d),
        \\  Wide.instance_variable_get(:@g), RubyVM::Shape.of(Wide).storage,
        \\  RubyVM::Shape.of(Wide).field_count]
    )).cast(RArray);

    try testing.expectEqual(Value.fromInt(0), try out.get(0));
    try testing.expectEqual(Value.fromInt(3), try out.get(1));
    try testing.expectEqual(Value.fromInt(6), try out.get(2));
    try testing.expectEqual(Value.fromSymbolId(try vm.rt.intern("spilled")), try out.get(3));
    try testing.expectEqual(Value.fromInt(7), try out.get(4));
}

test "a class ivar keeps its value alive across a collection" {
    if (build_options.gc_backend != .zig) return error.SkipZigTest;

    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // A class is born spilled, so one ivar is already behind a cell. Fails unless
    // `forEachReference`'s `.class` arm reports `fields`. Re-read through the
    // constant after the collect, for the reason the object version documents.
    _ = try vm.evalString(mem,
        \\ class Holder; end
        \\ Holder.instance_variable_set(:@a, "kept")
    );
    const at_holder = try vm.rt.intern("Holder");
    const at_a = try vm.rt.intern("@a");

    try testing.expectEqual(.spilled, vm.rt.constGet(at_holder).?.header().shape().layout);
    try testing.expect(vm.rt.ivarGet(vm.rt.constGet(at_holder).?, at_a).isHeapObject());

    _ = vm.rt.gc.collect(&vm.rt.heap, vm.rt);

    const kept = vm.rt.ivarGet(vm.rt.constGet(at_holder).?, at_a);
    try testing.expect(vm.rt.gc.isLive(kept));
    try testing.expectEqualStrings("kept", kept.cast(RString).slice());
}

test "superclass mismatch" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    // set Foo to 1
    _ = try rt.defineClass("Foo", rt.cString);

    try expectRaised(rt, &rt.eTypeError, "superclass mismatch for class Foo", rt.defineClass("Foo", rt.cObject));
}

test "define class when original wasn't a class" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    const name = try rt.symbols.intern(mem, "Foo");

    // set Foo to 1
    try rt.cObject.cast(RClass).constSet(&rt.heap, name, Value.fromInt(1));

    try expectRaised(rt, &rt.eTypeError, "Foo is not a class", rt.defineClass("Foo", rt.cObject));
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

    // Held, not a by-value local: the raise below builds a message and an exception, and
    // a compacting collection there moves the module out from under a plain copy.
    const scope = rt.heap.scope();
    defer scope.release();
    const mod = scope.holdRef(try rt.defineModule("Foo"));
    try testing.expect(mod.get().isModule());
    try testing.expect(!mod.get().isClass());

    // Reopening a module with `class` is a TypeError: the constant is not a class.
    try expectRaised(rt, &rt.eTypeError, "Foo is not a class", rt.defineClass("Foo", rt.cObject));
    // And `module` on it just returns it again.
    try testing.expectEqual(mod.get(), try rt.defineModule("Foo"));
}

fn answer42(_: *Runtime, _: Value) Error!Value {
    return Value.fromInt(42);
}

test "method dispatch: definition, inheritance, and miss" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    // Defined on Numeric; a Fixnum receiver finds it by walking Integer -> Numeric.
    try rt.defineMethod(rt.cNumeric, "answer", answer42);
    const answer = try rt.intern("answer");
    try testing.expectEqual(Value.fromInt(42), try rt.dispatch(answer, Value.fromInt(7), &.{}));

    // The real `Integer#+` registered by `RNumeric.initialize`.
    try testing.expectEqual(Value.fromInt(5), try rt.dispatch(try rt.intern("+"), Value.fromInt(2), &.{Value.fromInt(3)}));

    try expectRaised(
        rt,
        &rt.eNoMethodError,
        "undefined method 'nope' for an instance of Integer",
        rt.dispatch(try rt.intern("nope"), Value.fromInt(1), &.{}),
    );
    // Wrong arity is caught before the native runs.
    try expectRaised(
        rt,
        &rt.eArgumentError,
        "wrong number of arguments (given 1, expected 0)",
        rt.dispatch(answer, Value.fromInt(7), &.{Value.fromInt(1)}),
    );
}

fn nonSingletonClassOf(v: Value) Value {
    var c = v.header().class;
    while (c.isHeapObject() and c.cast(RClass).attached != Value.absent) c = c.header().class;
    return c;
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
        // `superclassOf`, not the raw `super`: `Object` includes `Kernel`, so its own
        // `super` is that iclass and `BasicObject` is one link further up.
        try testing.expectEqual(c.super, c.class.superclassOf());
        try testing.expectEqual(rt.cClass, nonSingletonClassOf(c.class));
        try testing.expectEqualStrings(c.name, c.class.cast(RClass).class2name());
    }

    // And that link is really there, rather than the walk having been made lenient:
    // `Object`'s immediate superclass is the iclass standing for `Kernel`.
    const spliced = rt.cObject.cast(RClass).super;
    try testing.expect(spliced.isIClass());
    try testing.expectEqual(rt.mKernel, spliced.resolveIClass());
    try testing.expectEqual(rt.cBasicObject, spliced.cast(RClass).super);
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
    try testing.expectEqualStrings("Foo", foo.cast(RClass).class2name());

    // Unbind it and it goes: a constant is an ordinary strong reference, not a
    // permanent pin. This is the case a class *table* could not express — an entry
    // indexed by an ever-growing id would keep every runtime class forever.
    //
    // Counted rather than probed by address. `isLive(foo)` would be the direct
    // question, but a reclaimed address can be handed straight back to a survivor's
    // relocated copy in the same sweep, so under `gc_compact` it answers "still
    // live" for a cell that is long gone. The class, its classpath string, and the
    // `RFields` holding its class-level ivars are the three cells that lose their
    // last reference here.
    const before = rt.gc.cellCount();
    _ = try rt.defineConst("Foo", .qnil);
    _ = rt.gc.collect(&rt.heap, rt);
    try testing.expectEqual(before - 3, rt.gc.cellCount());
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
    try testing.expectEqualStrings("Integer", rt.cInteger.cast(RClass).class2name());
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

    // Each core class used to be named twice: by its `Runtime` field and by a *copy* in
    // a `globals` list. `forEachRoot` walked only the copies, updating those and leaving
    // the fields on relocated cells. It held up only while nothing moved.
    try testing.expect(rt.cInteger.raw() != old_integer);
    try testing.expect(rt.cString.raw() != old_string);

    // The consequence the field walk exists to prevent: `classOf` reads `cInteger`
    // on every fixnum and `RString.init` reads `cString` on every string literal,
    // so a stale field is a dangling class on the next arithmetic — not a leak.
    try testing.expectEqual(rt.cInteger, rt.classOf(Value.fromInt(1)));
    try testing.expectEqualStrings("Integer", rt.cInteger.cast(RClass).class2name());

    const str = try rt.newString("hello");
    try testing.expectEqual(rt.cString, rt.classOf(str));
}

test "a constant read searches the lexical chain before the class hierarchy" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    // Handles throughout, because every step here allocates and the collector is
    // registered: a bare local naming a class would be a pre-relocation address by the
    // time the next `RCRef.init` returned.
    const scope = rt.heap.scope();
    defer scope.release();

    // `class Outer; class Inner; ...; end; end`, hand-built — nothing compiles a class
    // body yet. Note what `Inner` is *not*: a subclass of `Outer`. Both descend from
    // `Object`, so the lexical relationship between them exists nowhere in the class
    // graph, which is the entire reason a cref chain is a separate structure.
    const outer_class = scope.holdRef(try rt.defineClass("Outer", rt.cObject));
    const inner_class = scope.holdRef(try rt.defineClass("Inner", rt.cObject));

    const foo = try rt.intern("Foo");
    try rt.constSet(rt.cObject, foo, Value.fromInt(1)); // ::Foo
    try rt.constSet(outer_class.get(), foo, Value.fromInt(2)); // Outer::Foo

    const outer_cref = scope.holdRef(try RCRef.init(&rt.heap, outer_class.get(), rt.top_cref, .public));
    const inner_cref = scope.holdRef(try RCRef.init(&rt.heap, inner_class.get(), outer_cref.get(), .public));

    // `Inner` names no constant of its own and its ancestry runs straight to `Object`,
    // so a lookup that knew only the class graph would answer 1. The enclosing scope
    // gets there first.
    try testing.expectEqual(Value.fromInt(2), rt.crefConstGet(inner_cref.get(), foo));

    // A name no enclosing scope binds still reaches the top level, because `Object` is
    // both the outermost scope and an ancestor of everything.
    const bar = try rt.intern("Bar");
    try rt.constSet(rt.cObject, bar, Value.fromInt(3));
    try testing.expectEqual(Value.fromInt(3), rt.crefConstGet(inner_cref.get(), bar));

    // And a name nothing binds is a miss rather than a nil — what `get_constant` turns
    // into a NameError.
    try testing.expectEqual(null, rt.crefConstGet(inner_cref.get(), try rt.intern("Nope")));
}

test "a constant read falls back to the ancestors of the innermost scope" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    const scope = rt.heap.scope();
    defer scope.release();

    const parent = scope.holdRef(try rt.defineClass("Parent", rt.cObject));
    const child = scope.holdRef(try rt.defineClass("Child", parent.get()));

    const foo = try rt.intern("Foo");
    try rt.constSet(parent.get(), foo, Value.fromInt(7));

    // The mirror of the test above: `Parent` appears in the cref chain nowhere — the
    // chain is `Child`, then top level — and is found only as `Child`'s superclass.
    // Inheritance and lexical nesting are separate searches and this is the other one.
    const cref = scope.holdRef(try RCRef.init(&rt.heap, child.get(), rt.top_cref, .public));
    try testing.expectEqual(Value.fromInt(7), rt.crefConstGet(cref.get(), foo));
}

test "a constant assignment binds in the innermost lexical scope" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    const scope = rt.heap.scope();
    defer scope.release();

    const outer_class = scope.holdRef(try rt.defineClass("Outer", rt.cObject));
    const cref = scope.holdRef(try RCRef.init(&rt.heap, outer_class.get(), rt.top_cref, .public));

    const foo = try rt.intern("Foo");
    try rt.crefConstSet(cref.get(), foo, Value.fromInt(5));

    // Bound on `Outer` and nowhere else. A read searches outward; a write never does,
    // so `Foo = 5` inside a class body is `Outer::Foo` even when `::Foo` already exists.
    try testing.expectEqual(Value.fromInt(5), outer_class.get().cast(RClass).constGet(foo));
    try testing.expectEqual(null, rt.constGet(foo));

    // The top-level cref is the same mechanism with a chain of one, and it is what
    // makes `Foo = 1` at the top of a file an `Object` constant.
    try rt.crefConstSet(rt.top_cref, foo, Value.fromInt(6));
    try testing.expectEqual(Value.fromInt(6), rt.constGet(foo).?);
}

test "an outer lexical scope is held alive by the cref chain and nothing else" {
    if (build_options.gc_backend != .zig) return error.SkipZigTest;

    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    const scope = rt.heap.scope();
    defer scope.release();

    // An anonymous scope: no constant names this class, so the only reference to it in
    // the whole heap is the `class_or_self` slot of a cref that is itself reachable
    // only through the `next` slot of the inner one. Both edges have to be traced or
    // the chain is swept out from under running code.
    const anon = try RClass.init(&rt.heap, try rt.newString("anon"), rt.cObject, rt.cClass);
    const outer_cref = try RCRef.init(&rt.heap, anon, rt.top_cref, .public);
    const inner = scope.holdRef(try RCRef.init(&rt.heap, rt.cObject, outer_cref, .public));

    const foo = try rt.intern("Foo");
    try rt.constSet(inner.get().cast(RCRef).outer().?.class_or_self, foo, Value.fromInt(9));

    rt.gc.gc_compact = true;
    _ = rt.gc.collect(&rt.heap, rt);

    // Re-derived through the held inner cref rather than off the locals above, which
    // the compacting collection has just invalidated. Reading the constant back is what
    // proves the whole chain survived: it dereferences `next`, then `class_or_self`,
    // then that class's constant table.
    const survived = inner.get().cast(RCRef).outer().?;
    try testing.expect(rt.gc.isLive(inner.get().cast(RCRef).next));
    try testing.expectEqual(Value.fromInt(9), survived.class_or_self.cast(RClass).constGet(foo));
    try testing.expectEqual(Value.fromInt(9), rt.crefConstGet(inner.get(), foo));
}

test "an allocator is looked up through the ancestry, not copied at class creation" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    // `Foo` never registers one, so every answer here comes from an ancestor.
    const foo = try rt.defineClass("Foo", rt.cObject);
    const inherited = rt.allocFuncFor(foo);
    try testing.expect(inherited != null);
    // The same function `BasicObject` holds — inheritance is the walk finding it there,
    // not a copy taken when `Foo` was defined.
    try testing.expectEqual(rt.allocFuncFor(rt.cBasicObject), inherited);

    // Redefining an ancestor's allocator reaches a class that already existed. This is
    // the difference a walk makes: a copy-at-creation scheme would leave `Foo` on the
    // allocator that was current when it was defined.
    try rt.undefAllocFunc(rt.cObject);
    try expectRaised(
        rt,
        &rt.eTypeError,
        "allocator undefined for Foo",
        rt.dispatch(try rt.intern("allocate"), foo, &.{}),
    );

    // And the walk stops at the nearest ancestor that answers, so undefining on
    // `Object` did not disturb `BasicObject` below it.
    try testing.expect(rt.allocFuncFor(rt.cBasicObject) != null);
}

test "the class an object reports skips the singleton and iclass links" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    // Held, not copied: `rt`'s own class fields are roots, but a local is not, so under
    // a compacting collector it goes stale the moment anything below allocates.
    const scope = rt.heap.scope();
    defer scope.release();

    const obj = scope.holdRef(try rt.dispatch(try rt.intern("allocate"), rt.cObject, &.{}));
    try testing.expectEqual(rt.cObject, rt.realClassOf(obj.get()));

    // Giving it a singleton changes where lookup starts but not what it *is* — the bug
    // this fixes made `Object.new.tap { |o| def o.f; end }.class` an anonymous class,
    // whose `name` is nil, so printing it raised.
    const meta = scope.holdRef(try rt.singletonClassOf(obj.get()));
    try testing.expectEqual(meta.get(), rt.classOf(obj.get()));
    try testing.expectEqual(rt.cObject, rt.realClassOf(obj.get()));

    // A class reports `Class` for the same reason: every step up from its metaclass is
    // another metaclass until the chain bottoms out at a real one.
    const foo = scope.holdRef(try rt.defineClass("Foo", rt.cObject));
    try testing.expectEqual(rt.cClass, rt.realClassOf(foo.get()));

    // A module included into the *singleton* — what `obj.extend(M)` will compile to —
    // puts an iclass between the singleton and the real class, and it is no more of an
    // answer than the singleton was. Done by hand because `extend` does not exist yet.
    const m = scope.holdRef(try rt.defineModule("Mixin"));
    try rt.includeModule(rt.classOf(obj.get()), m.get());
    try testing.expect(rt.classOf(obj.get()).cast(RClass).super.isIClass());
    try testing.expectEqual(rt.cObject, rt.realClassOf(obj.get()));
}

test "a class that defines its own allocator overrides the inherited one" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    // `String`'s is registered on `String` itself, so it must win over the one
    // `BasicObject` offers — otherwise every `String.new` would be a plain object
    // wearing `String` as its class.
    try testing.expect(rt.allocFuncFor(rt.cString) != rt.allocFuncFor(rt.cBasicObject));

    const s = try rt.dispatch(try rt.intern("allocate"), rt.cString, &.{});
    try testing.expectEqual(object.Layout.string, s.header().bits.layout);
    try testing.expectEqual(rt.cString, rt.classOf(s));
}

/// Distinguishable answers for the include-ordering tests below, where which method
/// was found matters and what it computes does not.
fn answers1(_: *Runtime, _: Value) Error!Value {
    return Value.fromInt(1);
}

fn answers2(_: *Runtime, _: Value) Error!Value {
    return Value.fromInt(2);
}

/// How many links `klass`'s ancestry has, iclasses included — what the duplicate
/// check is there to keep from growing.
fn chainLength(klass: Value) usize {
    var n: usize = 0;
    var c = klass;
    while (c.isHeapObject()) : (c = c.cast(RClass).super) n += 1;
    return n;
}

test "an included module's methods are callable on instances of the including class" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    // Held, not copied: every `defineMethod` and `defineClass` below allocates, and
    // under a moving collector a by-value class goes stale at the first one.
    const scope = rt.heap.scope();
    defer scope.release();

    const mod = scope.holdRef(try rt.defineModule("M"));
    try rt.defineMethod(mod.get(), "before", answers1);

    const cls = scope.holdRef(try rt.defineClass("C", rt.cObject));
    try rt.includeModule(cls.get(), mod.get());

    // Defined on the module *after* the include. The iclass holds no table of its
    // own — only the module it stands for — so the lookup reaches this. An iclass
    // that copied `method_table` at include time would miss it.
    try rt.defineMethod(mod.get(), "after", answers2);

    const obj = scope.holdRef(try rt.dispatch(try rt.intern("allocate"), cls.get(), &.{}));
    try testing.expectEqual(1, (try rt.dispatch(try rt.intern("before"), obj.get(), &.{})).toInt());
    try testing.expectEqual(2, (try rt.dispatch(try rt.intern("after"), obj.get(), &.{})).toInt());
}

test "a constant on an included module resolves through the including class" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    const scope = rt.heap.scope();
    defer scope.release();

    const mod = scope.holdRef(try rt.defineModule("M"));
    const id = try rt.intern("K");
    try rt.constSet(mod.get(), id, Value.fromInt(99));

    const cls = scope.holdRef(try rt.defineClass("C", rt.cObject));
    try rt.includeModule(cls.get(), mod.get());

    // A cref naming `C` and nothing outside it, so the answer can only come from the
    // ancestor walk — the lexical loop above it finds nothing.
    const cref = scope.holdRef(try RCRef.init(&rt.heap, cls.get(), Value.qnil, .public));
    try testing.expectEqual(Value.fromInt(99), rt.crefConstGet(cref.get(), id).?);
}

test "including the same module twice does not lengthen the ancestry" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    const scope = rt.heap.scope();
    defer scope.release();

    const mod = scope.holdRef(try rt.defineModule("M"));
    const cls = scope.holdRef(try rt.defineClass("C", rt.cObject));

    const before = chainLength(cls.get());
    try rt.includeModule(cls.get(), mod.get());
    const once = chainLength(cls.get());
    try testing.expectEqual(before + 1, once);

    try rt.includeModule(cls.get(), mod.get());
    try testing.expectEqual(once, chainLength(cls.get()));

    // The same skip covers inheritance: `D < C` already has `M` in its chain, so
    // including it again splices nothing.
    const sub = scope.holdRef(try rt.defineClass("D", cls.get()));
    const sub_before = chainLength(sub.get());
    try rt.includeModule(sub.get(), mod.get());
    try testing.expectEqual(sub_before, chainLength(sub.get()));
}

test "including a module brings in what that module itself includes" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    const scope = rt.heap.scope();
    defer scope.release();

    const a = scope.holdRef(try rt.defineModule("A"));
    try rt.defineMethod(a.get(), "from_a", answers1);

    const b = scope.holdRef(try rt.defineModule("B"));
    try rt.includeModule(b.get(), a.get());

    const cls = scope.holdRef(try rt.defineClass("C", rt.cObject));
    try rt.includeModule(cls.get(), b.get());

    const obj = scope.holdRef(try rt.dispatch(try rt.intern("allocate"), cls.get(), &.{}));
    try testing.expectEqual(1, (try rt.dispatch(try rt.intern("from_a"), obj.get(), &.{})).toInt());

    // And in Ruby's order — `[C, B, A]`, so `B` shadows `A`, not the other way round.
    const first = cls.get().cast(RClass).super;
    try testing.expectEqual(b.get(), first.resolveIClass());
    try testing.expectEqual(a.get(), first.cast(RClass).super.resolveIClass());
}

test "the last include wins when two modules define the same method" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    const scope = rt.heap.scope();
    defer scope.release();

    const a = scope.holdRef(try rt.defineModule("A"));
    try rt.defineMethod(a.get(), "foo", answers1);
    const b = scope.holdRef(try rt.defineModule("B"));
    try rt.defineMethod(b.get(), "foo", answers2);

    const cls = scope.holdRef(try rt.defineClass("C", rt.cObject));
    try rt.includeModule(cls.get(), a.get());
    try rt.includeModule(cls.get(), b.get());

    const obj = scope.holdRef(try rt.dispatch(try rt.intern("allocate"), cls.get(), &.{}));
    try testing.expectEqual(2, (try rt.dispatch(try rt.intern("foo"), obj.get(), &.{})).toInt());
}

fn superOf(n: Value) Value {
    return n.cast(RClass).super;
}

test "superStart on a class-owned entry is the owner's own super" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    const scope = rt.heap.scope();
    defer scope.release();

    const a = scope.holdRef(try rt.defineClass("A", rt.cObject));
    try rt.defineMethod(a.get(), "foo", answers1);
    const b = scope.holdRef(try rt.defineClass("B", a.get()));
    try rt.defineMethod(b.get(), "foo", answers2);

    const id = try rt.intern("foo");
    const in_a = rt.findInstanceMethod(a.get(), id).?;
    const in_b = rt.findInstanceMethod(b.get(), id).?;

    // Reached from a `B` chain, `B`'s own entry still resumes at `A` — the owner names
    // the position, so no walk happens.
    try testing.expectEqual(a.get(), rt.superStartInChain(b.get(), in_b).?);
    try testing.expectEqual(rt.cObject, rt.superStartInChain(b.get(), in_a).?);
}

test "superStart on a module-owned entry resumes past the includer's iclass" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    const scope = rt.heap.scope();
    defer scope.release();

    const m = scope.holdRef(try rt.defineModule("M"));
    try rt.defineMethod(m.get(), "foo", answers1);

    const base = scope.holdRef(try rt.defineClass("Base", rt.cObject));
    const c = scope.holdRef(try rt.defineClass("C", base.get()));
    try rt.includeModule(c.get(), m.get());

    const entry = rt.findInstanceMethod(c.get(), try rt.intern("foo")).?;
    // The entry lives in `M`'s table, so `owner.super` would be `M`'s own chain — nil.
    // The answer has to come from `C`'s chain: `C -> iclass(M) -> Base`.
    try testing.expectEqual(m.get(), entry.cast(RMethod).owner);
    try testing.expectEqual(base.get(), rt.superStartInChain(c.get(), entry).?);
}

test "one module's entry resumes differently for two includers" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    const scope = rt.heap.scope();
    defer scope.release();

    const m = scope.holdRef(try rt.defineModule("M"));
    try rt.defineMethod(m.get(), "foo", answers1);

    const a = scope.holdRef(try rt.defineClass("A", rt.cObject));
    const b = scope.holdRef(try rt.defineClass("B", rt.cObject));
    const c = scope.holdRef(try rt.defineClass("C", a.get()));
    const d = scope.holdRef(try rt.defineClass("D", b.get()));
    try rt.includeModule(c.get(), m.get());
    try rt.includeModule(d.get(), m.get());

    const id = try rt.intern("foo");
    const via_c = rt.findInstanceMethod(c.get(), id).?;
    const via_d = rt.findInstanceMethod(d.get(), id).?;

    // One cell, two resume points. This is why the position cannot be a field on the
    // entry as things stand, and why a cache keyed on the entry pointer alone would be
    // wrong: the answer is a property of the chain the lookup walked.
    try testing.expectEqual(via_c, via_d);
    try testing.expectEqual(a.get(), rt.superStartInChain(c.get(), via_c).?);
    try testing.expectEqual(b.get(), rt.superStartInChain(d.get(), via_d).?);
}

test "superStart through two nested modules lands below both iclasses" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    const scope = rt.heap.scope();
    defer scope.release();

    const inner = scope.holdRef(try rt.defineModule("Inner"));
    try rt.defineMethod(inner.get(), "foo", answers1);
    const outer = scope.holdRef(try rt.defineModule("Outer"));
    try rt.includeModule(outer.get(), inner.get());

    const base = scope.holdRef(try rt.defineClass("Base", rt.cObject));
    try rt.defineMethod(base.get(), "foo", answers2);
    const c = scope.holdRef(try rt.defineClass("C", base.get()));
    try rt.includeModule(c.get(), outer.get());

    // `C -> iclass(Outer) -> iclass(Inner) -> Base`. `Inner`'s entry resumes at `Base`,
    // which `Inner`'s own chain does not reach.
    const entry = rt.findInstanceMethod(c.get(), try rt.intern("foo")).?;
    try testing.expectEqual(inner.get(), entry.cast(RMethod).owner);
    try testing.expectEqual(base.get(), rt.superStartInChain(c.get(), entry).?);
    try testing.expectEqual(Value.qnil, superOf(inner.get()));
}

test "superStart on a singleton-owned entry is the metaclass's super" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    const scope = rt.heap.scope();
    defer scope.release();

    const a = scope.holdRef(try rt.defineClass("A", rt.cObject));
    const meta = scope.holdRef(try rt.singletonClassOf(a.get()));
    try rt.defineMethod(meta.get(), "make", answers1);

    // A metaclass has layout `.class`, so this takes the one-field-read branch.
    const entry = rt.findMethod(a.get(), try rt.intern("make")).?;
    try testing.expectEqual(meta.get(), entry.cast(RMethod).owner);
    try testing.expectEqual(superOf(meta.get()), rt.superStart(a.get(), entry).?);
}

test "superStart on an alias resumes past the definition, not past the aliasing class" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    const scope = rt.heap.scope();
    defer scope.release();

    const m = scope.holdRef(try rt.defineModule("M"));
    try rt.defineMethod(m.get(), "foo", answers1);
    const base = scope.holdRef(try rt.defineClass("Base", rt.cObject));
    const d = scope.holdRef(try rt.defineClass("D", base.get()));
    try rt.includeModule(d.get(), m.get());

    const foo = try rt.intern("foo");
    const bar = try rt.intern("bar");
    try rt.aliasMethod(d.get(), bar, foo);

    // The alias entry's owner is `D` — where the alias was written, not where the
    // definition lives. Resuming past `D` would find `M#foo` again and run it twice.
    const alias = rt.findInstanceMethod(d.get(), bar).?;
    try testing.expectEqual(d.get(), alias.cast(RMethod).owner);
    try testing.expectEqual(base.get(), rt.superStartInChain(d.get(), alias).?);

    // Reached under its own name, the same definition resumes at the same place.
    const direct = rt.findInstanceMethod(d.get(), foo).?;
    try testing.expectEqual(alias.cast(RMethod).def, direct.cast(RMethod).def);
    try testing.expectEqual(base.get(), rt.superStartInChain(d.get(), direct).?);
}

test "superStart on an alias of an inherited method resumes above the definer" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    const scope = rt.heap.scope();
    defer scope.release();

    const top = scope.holdRef(try rt.defineClass("Top", rt.cObject));
    try rt.defineMethod(top.get(), "foo", answers1);
    const base = scope.holdRef(try rt.defineClass("Base", top.get()));
    try rt.defineMethod(base.get(), "foo", answers2);
    const d = scope.holdRef(try rt.defineClass("D", base.get()));

    const foo = try rt.intern("foo");
    const bar = try rt.intern("bar");
    try rt.aliasMethod(d.get(), bar, foo);

    const alias = rt.findInstanceMethod(d.get(), bar).?;
    try testing.expectEqual(top.get(), rt.superStartInChain(d.get(), alias).?);
}

test "a module's metaclass chain reaches Class, not Module" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    const scope = rt.heap.scope();
    defer scope.release();

    // Pre-existing and pinned here because `super` is what exposes it: `def self.foo`
    // in a module resumes above `metaclass(M)`, and Ruby puts `Module` there where
    // `singletonClassOf` puts `Class`. Both raise NoMethodError today, so the
    // divergence is not yet observable from Ruby.
    const m = scope.holdRef(try rt.defineModule("M"));
    const meta = try rt.singletonClassOf(m.get());
    try testing.expectEqual(rt.cClass, meta.cast(RClass).super);
}

test "a zsuper entry on a module delegates through the receiver's chain" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    const scope = rt.heap.scope();
    defer scope.release();

    const inner = scope.holdRef(try rt.defineModule("Inner"));
    try rt.defineMethod(inner.get(), "foo", answers1);
    const outer = scope.holdRef(try rt.defineModule("Outer"));
    try rt.includeModule(outer.get(), inner.get());

    const foo = try rt.intern("foo");
    try rt.exportMethod(outer.get(), foo, .private);

    const base = scope.holdRef(try rt.defineClass("Base", rt.cObject));
    try rt.defineMethod(base.get(), "foo", answers2);
    const c = scope.holdRef(try rt.defineClass("C", base.get()));
    try rt.includeModule(c.get(), outer.get());

    // The delegating entry sits on `Outer`; the body it resolves to is `Inner`'s, not
    // `Base`'s, and its private tag is what the last hop reports.
    const found = rt.findInstanceMethod(c.get(), foo).?;
    try testing.expectEqual(outer.get(), found.cast(RMethod).owner);
    try testing.expectEqual(RMethodDef.Kind.zsuper, found.cast(RMethod).body().kind);

    var visi: ?RMethod.Visibility = null;
    const target = rt.resolveZSuperVisi(c.get(), found, &visi).?;
    try testing.expectEqual(inner.get(), target.cast(RMethod).owner);
    try testing.expectEqual(RMethod.Visibility.private, visi.?);
}

test "superStart reports no enclosing method for a frame entry" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    const scope = rt.heap.scope();
    defer scope.release();

    // What `eval`, `.defclass`, and `.defmodule` put in a frame's method slot. The
    // `no_name` sentinel is how `super` outside a method is detected.
    const entry = scope.holdRef(try rt.newFrameEntry(Value.qnil, rt.top_cref));
    try testing.expectEqual(null, rt.superStartInChain(rt.cObject, entry.get()));
}

test "Module#include rejects an argument that is not a module" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    const scope = rt.heap.scope();
    defer scope.release();
    const cls = scope.holdRef(try rt.defineClass("C", rt.cObject));

    // Ruby's TypeError. A Fixnum, so the stack literal holds nothing the collector
    // could move — the multi-module case needs arguments in rooted slots, and is
    // tested through the VM in `builtins.zig` for that reason.
    try expectRaised(
        rt,
        &rt.eTypeError,
        "wrong argument type Integer (expected Module)",
        rt.dispatch(try rt.intern("include"), cls.get(), &.{Value.fromInt(1)}),
    );
}

test "Kernel owns hash, class and block_given?, and Object finds them through it" {
    const mem = testing.allocator;
    const rt = try bootedRuntime(mem);
    defer rt.deinit();

    // Not on `Object` itself — the whole point of the move — but reachable from any
    // object, because `Object` includes `Kernel`.
    for ([_][]const u8{ "hash", "class", "block_given?" }) |name| {
        const id = try rt.intern(name);
        const kernel_mt = rt.mKernel.cast(RClass).method_table;
        try testing.expect(kernel_mt.cast(hash.SymbolIdHash).get(&rt.symbols, id) != null);
        const obj_mt = rt.cObject.cast(RClass).method_table;
        if (obj_mt.isHeapObject()) {
            try testing.expect(obj_mt.cast(hash.SymbolIdHash).get(&rt.symbols, id) == null);
        }
        try testing.expect(rt.findMethod(rt.cObject, id) != null);
    }

    const scope = rt.heap.scope();
    defer scope.release();
    const obj = scope.holdRef(try rt.dispatch(try rt.intern("allocate"), rt.cObject, &.{}));
    try testing.expectEqual(rt.cObject, try rt.dispatch(try rt.intern("class"), obj.get(), &.{}));
    try testing.expectEqual(
        object.hashToFixnum(object.identityHash(obj.get())),
        try rt.dispatch(try rt.intern("hash"), obj.get(), &.{}),
    );
}
