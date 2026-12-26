const std = @import("std");
const handle = @import("handle.zig");
const encoding = @import("encoding.zig");
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;
const Layout = object.Layout;
const Gc = @import("gc.zig").Gc;
const Heap = @import("heap.zig").Heap;

const RString = @import("string.zig").RString;
const RHash = @import("hash.zig").RHash;
const RException = @import("exception.zig").RException;
const RFields = object.RFields;
const RArray = @import("array.zig").RArray;
const RMethod = @import("method.zig").RMethod;
const RCRef = @import("method.zig").RCRef;
const IdTable = @import("id_table.zig").IdTable;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;

const symbol = @import("symbol.zig");
const shape = @import("shape.zig");
const WeakList = @import("weak_list.zig").WeakList;
const SymbolId = symbol.SymbolId;
const SymbolTable = symbol.SymbolTable;

pub const RIvarType = struct {
    header: ObjectHeader,
    atoms: object.TypeSet.Bits,
    /// A type parameter the declaration also takes, `no_param` for none.
    param: u8 = no_param,
    class_path: Value,
    cref: Value,
    /// Its entry in the shape tree's `decls`, when it types an ivar.
    decl: u32 = 0,

    pub const no_param: u8 = 0xff;

    pub fn init(rt: *Runtime, atoms: object.TypeSet.Bits, param: u8, class_path: Value, cref: Value) !Value {
        const scope = rt.newScope();
        defer scope.release();
        const path = scope.holdRef(class_path);
        const cr = scope.holdRef(cref);

        const words = try rt.heap.allocCell(@sizeOf(RIvarType));
        const it: *RIvarType = @ptrCast(words.ptr);
        it.* = .{
            .header = .{ .bits = .{ .layout = .ivar_type } },
            .atoms = atoms,
            .param = param,
            .class_path = path.get(),
            .cref = cr.get(),
        };
        return Value.fromHeapPtr(it);
    }

    /// The class the path names, looked up from where the declaration was written.
    pub fn resolveClass(self: *RIvarType, rt: *Runtime) Error!?Value {
        if (!self.class_path.isHeapObject()) return null;
        const path = try rt.mem.dupe(u8, self.class_path.cast(RString).slice());
        defer rt.mem.free(path);
        return try rt.constLookupPath(self.cref, path);
    }

    pub fn format(self: *const RIvarType, buf: []u8) []const u8 {
        const path = if (self.class_path.isHeapObject()) self.class_path.cast(RString).slice() else null;
        return object.TypeSet.declaredNameWithPath(buf, self.atoms, path);
    }
};

/// `extern`, so the fields stay in the order written: the header first, then
/// `fields` where an `RObject`'s spilled fields are.
pub const RClass = extern struct {
    header: ObjectHeader,
    /// Own ivars (`RFields`), placed at the spilled `RObject` fields offset so `object.zig` accessors work unchanged.
    fields: Value,
    super: Value,
    classpath: Value,
    /// `classpath` is not a constant path from `Object`: `set_temporary_name` gave it, or
    /// an anonymous module encloses it. The first such path replaces it.
    temporary_name: bool = false,
    constants: Value = Value.absent,
    /// Where the constants in `constants` were set, each a packed `ConstLocation`. One
    /// that a builtin or native code set has none.
    const_locations: Value = Value.absent,
    method_table: Value = Value.absent,
    /// A `runtime.AllocFn`, which an `extern struct` can't hold as one. See `allocFunc`.
    alloc_func: *const anyopaque = @ptrCast(&runtime.Runtime.undefinedAlloc),
    cext_alloc_func: ?runtime.CextAllocFn = null,
    own_alloc_func: bool = false,
    attached: Value = Value.absent,
    includers: Value = Value.absent,
    /// Origin iclass holding this class/module's own methods once modules are prepended.
    origin: Value = Value.absent,
    /// A `WeakList` of the classes made with this one as their superclass, so an
    /// include here can be checked against what they already define.
    subclasses: Value = Value.absent,
    size_estimate: usize = 0,
    /// Made while the builtins load. See `Runtime.checkRedefinable`.
    builtin: bool = false,
    /// Tagged `# @final`: nothing may inherit from it.
    final: bool = false,
    /// Shapes its instances added as a second or later child. See `shape.max_variations`.
    variation_count: u8 = 0,
    /// The Ractor that made it, and the only one that may change its method and
    /// constant tables. See `Runtime.checkClassOwner`.
    owner: u32 = 0,
    // Stable ID used for doing type checks. This id is referenced from the
    // shape tree so we don't have to trace and update it.
    type_id: u32 = 0,
    refinements: Value = Value.absent,
    activated_refinements: Value = Value.absent,
    refined_class: Value = Value.absent,
    defined_at: Value = Value.absent,
    ivar_types: Value = Value.absent,
    /// The `ShapeId` a new instance has: a declaration edge per ivar type declared
    /// on the ancestor chain. See `rebuildStarts`.
    start: u32 = @backingInt(shape.ShapeId.root),
    /// From `#: [E, F < Numeric]` above the class body, a frozen `[names, constraints]`:
    /// the Symbols, then per parameter the atoms and class of its upper bound, lower
    /// bound and fixed type, nil where it has none, or nil when no parameter has any.
    type_params: Value = Value.absent,
    is_refinement: bool = false,
    /// Kept out of the fields, where adding it would change the shape: any Ractor may
    /// ask, but only the owner may change the shape.
    object_id: Value = Value.absent,

    comptime {
        std.debug.assert(@offsetOf(RClass, "fields") == @sizeOf(ObjectHeader));
    }

    pub const Constant = struct { name: SymbolId, value: Value, private: bool = false, deprecated: bool = false };

    /// `IdTable` flag for a constant made private with `private_constant`.
    const const_private: u8 = 1;
    /// `IdTable` flag for a constant marked deprecated with `deprecate_constant`.
    const const_deprecated: u8 = 2;

    /// The method table, read without a lock: its owner replaces it with
    /// `publishRef` when it grows.
    pub fn methodTable(self: *const RClass) Value {
        return @atomicLoad(Value, &self.method_table, .acquire);
    }

    pub fn constTable(self: *const RClass) Value {
        return @atomicLoad(Value, &self.constants, .acquire);
    }

    /// Slots in a class's initial `RFields`
    const initial_fields_cap: u8 = 4;

    pub fn init(rt: *Runtime, classpath: Value, super: Value, class: Value) !Value {
        return initWithLayout(rt, .class, classpath, super, class, Value.absent, null);
    }

    pub fn initModule(rt: *Runtime, classpath: Value, class: Value) !Value {
        return initWithLayout(rt, .module, classpath, Value.qnil, class, Value.absent, null);
    }

    pub fn initIClass(rt: *Runtime, module: Value, super: Value) !Value {
        return initWithLayout(rt, .iclass, Value.absent, super, module, Value.absent, null);
    }

    /// The module `defined_at.refine(refined)` makes.
    pub fn initRefinement(rt: *Runtime, super: Value, refined: Value, defined_at: Value) !Value {
        return initWithLayout(rt, .module, Value.qnil, super, rt.cRefinement, Value.absent, .{ .refined = refined, .defined_at = defined_at });
    }

    /// The iclass that puts `refinement` in front of `refined` where it is active.
    pub fn initRefinementIClass(rt: *Runtime, refinement: Value, super: Value, refined: Value) !Value {
        return initWithLayout(rt, .iclass, Value.absent, super, refinement, Value.absent, .{ .refined = refined });
    }

    const Refines = struct { refined: Value, defined_at: Value = Value.absent };

    /// A singleton class (metaclass) of `attached`: anonymous, layout `.class`,
    /// with `super` the (already-resolved) metaclass of `attached`'s super.
    pub fn initSingleton(rt: *Runtime, super: Value, class: Value, attached: Value) !Value {
        return initWithLayout(rt, .class, Value.qnil, super, class, attached, null);
    }

    fn initWithLayout(rt: *Runtime, layout: Layout, classpath: Value, super: Value, class: Value, attached: Value, refines: ?Refines) !Value {
        const scope = rt.newScope();
        defer scope.release();
        const path = scope.holdRef(classpath);
        const sup = scope.holdRef(super);
        const meta = scope.holdRef(class);
        const att = scope.holdRef(attached);
        const refined = scope.holdRef(if (refines) |r| r.refined else Value.absent);
        const defined_at = scope.holdRef(if (refines) |r| r.defined_at else Value.absent);

        const flds = scope.holdRef(try RFields.init(rt, initial_fields_cap));

        const owner: u32 = if (att.get() != Value.absent) blk: {
            const a = att.get();
            if (a.isClass() or a.isModule()) break :blk a.cast(RClass).owner;
            if (@import("ractor.zig").isShareable(rt, a)) break :blk 0;
            break :blk rt.ractor_id;
        } else rt.ractor_id;

        const words = try rt.heap.allocCell(@sizeOf(RClass));
        const cls: *RClass = @ptrCast(words.ptr);
        var alloc_fn: runtime.AllocFn = runtime.Runtime.undefinedAlloc;
        var cext_fn: ?runtime.CextAllocFn = null;
        var own_alloc = false;
        if (layout == .class) {
            if (att.get() != Value.absent) {
                alloc_fn = runtime.Runtime.singletonAlloc;
                own_alloc = true;
            } else {
                const s = realSuper(sup.get());
                if (s.isClass()) {
                    const sc = s.cast(RClass);
                    alloc_fn = sc.allocFunc();
                    cext_fn = sc.cextAllocFunc();
                }
            }
        }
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
            .alloc_func = @ptrCast(alloc_fn),
            .cext_alloc_func = cext_fn,
            .own_alloc_func = own_alloc,
            .attached = att.get(),
            .refined_class = refined.get(),
            .defined_at = defined_at.get(),
            .is_refinement = refines != null,
            .builtin = rt.booting,
            .owner = owner,
            .type_id = rt.shared.next_type_id.fetchAdd(1, .monotonic),
        };
        if (layout == .class) {
            const s = realSuper(sup.get());
            if (s.isClass()) cls.start = s.cast(RClass).start;
        }
        return Value.fromHeapPtr(cls);
    }

    pub const OwnerQual = struct {
        name: []const u8,
        sep: u8,
    };

    /// Permanent owner prefix for backtrace labels: `K#` for a named class/module,
    /// `K.` for a named class/module's singleton class, null for anonymous classes
    /// and instance singleton classes.
    pub fn backtraceQualifier(owner_val: Value) ?OwnerQual {
        if (!owner_val.isHeapObject()) return null;
        const resolved = owner_val.resolveIClass();
        if (!resolved.isClass() and !resolved.isModule()) return null;
        const cls = resolved.cast(RClass);
        if (cls.attached != Value.absent) {
            if (!cls.attached.isClass() and !cls.attached.isModule()) return null;
            const att = cls.attached.cast(RClass);
            if (att.attached != Value.absent) return null;
            const n = permanentName(att) orelse return null;
            return .{ .name = n, .sep = '.' };
        }
        const n = permanentName(cls) orelse return null;
        return .{ .name = n, .sep = '#' };
    }

    pub fn permanentName(cls: *const RClass) ?[]const u8 {
        if (!cls.classpath.isString() or cls.temporary_name) return null;
        return cls.classpath.cast(RString).slice();
    }

    /// The modules a rename is inside of, so that one holding itself ends it.
    const Renaming = struct { mod: handle.Ref, up: ?*const Renaming };

    /// Names `mod`, or with nil takes its name away, and gives every module under it that
    /// has no permanent name one to match.
    fn rename(rt: *Runtime, mod: Value, path: Value, temporary: bool, up: ?*const Renaming) Error!void {
        const scope = rt.newScope();
        defer scope.release();
        const m = scope.hold(RClass, mod);
        rt.heap.writeRef(m.get(), &m.ptr().classpath, path);
        m.ptr().temporary_name = temporary and !path.isNil();

        if (!m.ptr().constTable().isHeapObject()) return;
        const child = scope.holdRef(Value.qnil);
        const here: Renaming = .{ .mod = scope.holdRef(m.get()), .up = up };
        var it = m.ptr().constTable().cast(IdTable).iterator();
        next: while (it.next()) |slot| {
            // A name allocates, which can move the table but never changes its slots.
            defer it.table = m.ptr().constTable().cast(IdTable);
            if (!takesName(slot.value.*)) continue;
            child.set(slot.value.*);
            var outer: ?*const Renaming = &here;
            while (outer) |o| : (outer = o.up) if (o.mod.get() == child.get()) continue :next;
            const under = if (m.ptr().classpath.isNil()) Value.qnil else try rt.classPathUnder(m.get(), rt.shared.symbols.nameOf(slot.key));
            try rename(rt, child.get(), under, temporary, &here);
        }
    }

    /// True for a class or module that assigning to a constant may still name.
    fn takesName(v: Value) bool {
        if (!v.isClass() and !v.isModule()) return false;
        const cls = v.cast(RClass);
        return cls.attached == Value.absent and permanentName(cls) == null;
    }

    /// Names `val` after the constant `name` of `outer`. Under a module that has no
    /// permanent name itself, `val` only gets a temporary one, and keeps one it has.
    fn nameAfterConst(rt: *Runtime, outer: Value, name: SymbolId, val: Value) Error!void {
        if (!takesName(val)) return;
        const permanent = outer == rt.cObject or permanentName(outer.cast(RClass)) != null;
        if (!permanent and !val.cast(RClass).classpath.isNil()) return;

        const scope = rt.newScope();
        defer scope.release();
        const v = scope.hold(RClass, val);
        const path = try rt.classPathUnder(outer, rt.shared.symbols.nameOf(name));
        if (permanent) return rename(rt, v.get(), path, false, null);
        rt.heap.writeRef(v.get(), &v.ptr().classpath, path);
        v.ptr().temporary_name = true;
    }

    /// `Module#set_temporary_name`
    fn modSetTemporaryName(rt: *Runtime, recv: Value, name: Value) Error!Value {
        if (permanentName(recv.cast(RClass)) != null) return rt.raiseWith(rt.eRuntimeError, "can't change permanent name");
        const scope = rt.newScope();
        defer scope.release();
        const mod = scope.holdRef(recv);
        try rt.checkClassOwner(mod.get());
        if (name.isNil()) {
            try rename(rt, mod.get(), Value.qnil, true, null);
            return mod.get();
        }
        const str = try encoding.REncoding.coerceToStr(rt, name);
        const s = str.cast(RString);
        if (s.slice().len == 0) return rt.raiseWith(rt.eArgumentError, "empty class/module name");
        if (isConstPath(s.slice(), str.encodingIndex())) {
            return rt.raiseWith(rt.eArgumentError, "the temporary name must not be a constant path to avoid confusion");
        }
        const path = try rt.dupFrozenString(str);
        try rename(rt, mod.get(), path, true, null);
        return mod.get();
    }

    /// `A`, `A::B` or `::A`.
    fn isConstPath(path: []const u8, enc: encoding.Enc) bool {
        const relative = if (std.mem.startsWith(u8, path, "::")) path[2..] else path;
        var names = std.mem.splitSequence(u8, relative, "::");
        while (names.next()) |name| if (!isConstName(name, enc)) return false;
        return true;
    }

    pub fn ownerName(self: *RClass, buf: []u8) []const u8 {
        if (self.attached != Value.absent) return attachedName(self.attached, buf);
        return self.class2name(buf);
    }

    pub fn class2name(self: *RClass, buf: []u8) []const u8 {
        if (self.classpath.isHeapObject()) return self.classpath.cast(RString).slice();

        // A singleton class is named after what it is attached to, so `class << self`
        // in module `IPS` reads `#<Class:IPS>`.
        if (self.attached != Value.absent) {
            var inner: [96]u8 = undefined;
            return std.fmt.bufPrint(buf, "#<Class:{s}>", .{attachedName(self.attached, &inner)}) catch "#<Class>";
        }

        if (Value.fromHeapPtr(self).isModule()) {
            return std.fmt.bufPrint(buf, "#<Module:0x{x:0>16}>", .{@intFromPtr(self)}) catch "#<Module>";
        }
        return std.fmt.bufPrint(buf, "#<Class:0x{x:0>16}>", .{@intFromPtr(self)}) catch "#<Class>";
    }

    fn attachedName(v: Value, buf: []u8) []const u8 {
        if (v.isClass() or v.isModule()) return v.cast(RClass).class2name(buf);
        if (!v.isHeapObject()) return "#<Object>";

        var cls = v.header().class;
        while (cls.isHeapObject() and cls.isFakeClass()) cls = cls.cast(RClass).getSuper();
        var inner: [64]u8 = undefined;
        const cname = if (cls.isHeapObject()) cls.cast(RClass).class2name(&inner) else "Object";
        return std.fmt.bufPrint(buf, "#<{s}:0x{x:0>16}>", .{ cname, v.raw() }) catch "#<Object>";
    }

    pub fn setClasspath(self: *RClass, heap: *Heap, classpath: Value) void {
        heap.writeRef(Value.fromHeapPtr(self), &self.classpath, classpath);
    }

    pub fn setIvarType(self_val: Value, rt: *Runtime, name: SymbolId, atoms: object.TypeSet.Bits, param: u8, class_path: Value, cref: Value) !void {
        const scope = rt.newScope();
        defer scope.release();
        const cls = scope.holdRef(self_val);
        const path = scope.holdRef(class_path);
        const cr = scope.holdRef(cref);

        var key: shape.Decl.Key = .{ .name = name, .atoms = atoms, .param = param };
        if (path.get().isHeapObject()) {
            // Copied out: interning can allocate, and the String can move.
            const copy = try rt.mem.dupe(u8, path.get().cast(RString).slice());
            defer rt.mem.free(copy);
            key.path = try rt.intern(copy);
            key.cref = cls.get().cast(RClass).type_id;
        }
        const decl = try rt.shared.shapes.decls.intern(rt.mem, key) orelse return raiseTooManyDecls(rt);
        const it_val = scope.holdRef(try RIvarType.init(rt, atoms, param, path.get(), cr.get()));
        it_val.get().cast(RIvarType).decl = decl;

        if (!cls.get().cast(RClass).ivar_types.isHeapObject()) {
            const tbl = try IdTable.initDefault(rt);
            rt.heap.writeRef(cls.get(), &cls.get().cast(RClass).ivar_types, tbl);
        }

        const tbl_val = cls.get().cast(RClass).ivar_types;
        tbl_val.cast(IdTable).put(rt.heap, name, it_val.get()) catch |err| switch (err) {
            error.FullTable => {
                const grown = try tbl_val.cast(IdTable).grow(rt);
                rt.heap.writeRef(cls.get(), &cls.get().cast(RClass).ivar_types, grown);
                grown.cast(IdTable).put(rt.heap, name, it_val.get()) catch unreachable;
            },
        };
        rt.lockHierarchy();
        defer rt.unlockHierarchy();
        try rebuildStarts(cls.get(), rt);
    }

    pub fn startShape(self: *const RClass) shape.ShapeId {
        return @fromBackingInt(@intCast(@atomicLoad(u32, &self.start, .acquire)));
    }

    /// Sets where instances of `class` and of everything below it start, after its
    /// declared ivar types or its ancestors changed. Under `Runtime.lockHierarchy`.
    pub fn rebuildStarts(class: Value, rt: *Runtime) Error!void {
        std.debug.assert(rt.shared.hierarchy.heldBy(rt));
        if (rt.relaxed) return;
        const start = try buildStart(class, rt);
        const cls = class.cast(RClass);
        if (start == cls.startShape()) return;
        @atomicStore(u32, &cls.start, @backingInt(start), .release);

        const subs = cls.weakList("subclasses");
        if (subs.isHeapObject()) {
            for (subs.cast(WeakList).slots()) |sub| {
                if (sub.isHeapObject()) try rebuildStarts(sub, rt);
            }
        }
        const includers = cls.weakList("includers");
        if (includers.isHeapObject()) {
            for (includers.cast(WeakList).slots()) |ic| {
                if (ic.isHeapObject()) try rebuildStarts(ic.cast(RClass).attached, rt);
            }
        }
    }

    /// `node` is a class, a module, or an iclass on the way up to the next class,
    /// whose start already covers everything above it.
    fn buildStart(node: Value, rt: *Runtime) Error!shape.ShapeId {
        const shapes = &rt.shared.shapes;
        const sup = node.cast(RClass).getSuper();
        var cur: shape.ShapeId = if (!sup.isHeapObject())
            .root
        else if (sup.isIClass())
            try buildStart(sup, rt)
        else
            sup.cast(RClass).startShape();

        const owner = node.resolveIClass();
        const tbl = owner.cast(RClass).ivar_types;
        if (!tbl.isHeapObject()) return cur;
        var types = tbl.cast(IdTable).valueIterator();
        while (types.next()) |v| {
            const own = shapes.decls.at(v.cast(RIvarType).decl);
            if (shapes.lookup(cur, own.key.name).decl) |above| {
                if (above.key.atoms == own.key.atoms and above.key.param == own.key.param and above.key.path == own.key.path) continue;
                return raiseRedeclared(rt, owner, above.key, own.key);
            }
            cur = try shapes.addDecl(rt.mem, cur, v.cast(RIvarType).decl) orelse return raiseTooManyDecls(rt);
        }
        return cur;
    }

    fn raiseTooManyDecls(rt: *Runtime) Error {
        return rt.raisef(rt.eTypeError, "too many instance variable type declarations", .{});
    }

    fn raiseRedeclared(rt: *Runtime, cls: Value, above: shape.Decl.Key, own: shape.Decl.Key) Error {
        var cls_buf: [128]u8 = undefined;
        var above_buf: [256]u8 = undefined;
        var own_buf: [256]u8 = undefined;
        const symbols = &rt.shared.symbols;
        const err = rt.raisef(rt.eTypeError, "{s} declares `{s}` as {s}, and an ancestor declares it as {s}", .{
            cls.cast(RClass).class2name(&cls_buf),
            symbols.nameOf(own.name),
            object.TypeSet.declaredNameWithPath(&own_buf, own.atoms, if (own.path) |p| symbols.nameOf(p) else null),
            object.TypeSet.declaredNameWithPath(&above_buf, above.atoms, if (above.path) |p| symbols.nameOf(p) else null),
        });
        return if (err == error.RubyException) rt.raiseFatal() else err;
    }

    /// A class reopened with other names is an error: a check reads a parameter by
    /// its position. So is a subclass whose names don't start with its superclass's.
    pub fn setTypeParams(self_val: Value, rt: *Runtime, params: Value) !void {
        const cls = self_val.cast(RClass);
        var name_buf: [128]u8 = undefined;
        var old_buf: [256]u8 = undefined;
        var new_buf: [256]u8 = undefined;
        const names = params.cast(RArray).slice()[0];
        const constraints = params.cast(RArray).slice()[1];
        const new = names.cast(RArray).slice();
        const most = @import("shape.zig").max_bound_types;
        if (new.len > most) {
            return rt.raisef(rt.eTypeError, "{s} has {d} type parameters, and the most a class can have is {d}", .{ cls.class2name(&name_buf), new.len, most });
        }
        if (cls.type_params.isHeapObject()) {
            const old = cls.typeParamNames();
            if (std.mem.eql(Value, old, new)) return;
            return rt.raisef(rt.eTypeError, "{s} already has type parameters {s}, not {s}", .{
                cls.class2name(&name_buf),
                typeParamList(rt, &old_buf, old),
                typeParamList(rt, &new_buf, new),
            });
        }
        if (typeParamsOwner(cls.getSuper())) |parent| {
            const inherited = parent.typeParamNames();
            if (new.len < inherited.len or !std.mem.eql(Value, new[0..inherited.len], inherited)) {
                var parent_buf: [128]u8 = undefined;
                return rt.raisef(rt.eTypeError, "{s}'s type parameters {s} don't start with {s}'s {s}", .{
                    cls.class2name(&name_buf),
                    typeParamList(rt, &new_buf, new),
                    parent.class2name(&parent_buf),
                    typeParamList(rt, &old_buf, inherited),
                });
            }
        }
        if (constraints.isHeapObject()) {
            for (constraints.cast(RArray).slice(), 0..) |v, i| {
                if (i % 2 == 0 or v.isNil() or v.isClass() or v.isModule()) continue;
                return rt.raisef(rt.eTypeError, "a type parameter of {s} is bounded by a {s}, not a class or module", .{ cls.class2name(&name_buf), rt.nameOfClassOf(v) });
            }
        }
        names.freeze(rt);
        if (constraints.isHeapObject()) constraints.freeze(rt);
        params.freeze(rt);
        rt.heap.writeRef(self_val, &cls.type_params, params);
        if (constraints.isHeapObject()) try rememberFixedClasses(rt, self_val);
    }

    /// A fixed type's class, so an error can name it as it names a bound argument's.
    fn rememberFixedClasses(rt: *Runtime, self_val: Value) !void {
        const scope = rt.newScope();
        defer scope.release();
        const cls = scope.holdRef(self_val);
        var i: usize = 0;
        // Re-read every time round: remembering one allocates.
        while (i < cls.get().cast(RClass).typeParamNames().len) : (i += 1) {
            const f = cls.get().cast(RClass).typeConstraint(i, .fixed) orelse continue;
            if (f.class) |k| try @import("shape.zig").rememberBoundTypeClass(rt, k);
        }
    }

    /// The class whose `#: [...]` binds an instance of `cls_val`: it, or the nearest
    /// superclass that declares type parameters.
    pub fn typeParamsOwner(cls_val: Value) ?*RClass {
        var c = cls_val;
        while (c.isHeapObject()) : (c = c.cast(RClass).getSuper()) {
            if (c.cast(RClass).type_params.isHeapObject()) return c.cast(RClass);
        }
        return null;
    }

    pub const TypeConstraint = struct {
        atoms: object.TypeSet.Bits,
        class: ?Value,
    };

    pub const ConstraintKind = enum(u2) { upper, lower, fixed };

    /// On a class that declares type parameters.
    pub fn typeParamNames(self: *const RClass) []Value {
        return self.type_params.cast(RArray).slice()[0].cast(RArray).slice();
    }

    pub fn typeConstraint(self: *const RClass, index: usize, kind: ConstraintKind) ?TypeConstraint {
        const constraints = self.type_params.cast(RArray).slice()[1];
        if (!constraints.isHeapObject()) return null;
        const items = constraints.cast(RArray).slice();
        const at = index * 6 + @as(usize, @backingInt(kind)) * 2;
        if (at + 1 >= items.len or items[at].isNil()) return null;
        return .{ .atoms = @intCast(items[at].toInt()), .class = if (items[at + 1].isNil()) null else items[at + 1] };
    }

    /// How many type parameters an instance's binding may leave off: the fixed ones
    /// at the end.
    pub fn omittableTypeParams(self: *const RClass) usize {
        var i = self.typeParamNames().len;
        var n: usize = 0;
        while (i > 0 and self.typeConstraint(i - 1, .fixed) != null) : (i -= 1) n += 1;
        return n;
    }

    fn typeParamList(rt: *Runtime, buf: []u8, names: []const Value) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        w.writeByte('[') catch {};
        for (names, 0..) |n, i| {
            if (i > 0) w.writeAll(", ") catch {};
            w.writeAll(rt.shared.symbols.nameOf(n.toSymbolId())) catch {};
        }
        w.writeByte(']') catch {};
        return w.buffered();
    }

    pub fn chainMethodTable(node: Value) Value {
        if (!node.isIClass() and node.cast(RClass).getOrigin() != Value.absent) return Value.absent;
        return node.resolveIClass().cast(RClass).methodTable();
    }

    pub fn isPrependedHead(node: Value) bool {
        return !node.isIClass() and node.cast(RClass).getOrigin() != Value.absent;
    }

    /// Read without a lock: an include repoints it with `publishRef`.
    pub fn getSuper(self: *const RClass) Value {
        return @atomicLoad(Value, &self.super, .acquire);
    }

    /// `includers` or `subclasses`, which another Ractor may replace under
    /// `Runtime.lockHierarchy`.
    pub fn weakList(self: *const RClass, comptime field: []const u8) Value {
        return @atomicLoad(Value, &@field(self, field), .acquire);
    }

    /// Relaxed: an include may recompute it for a class that another Ractor is
    /// instantiating, and either estimate is fine.
    pub fn sizeEstimate(self: *const RClass) usize {
        return @atomicLoad(usize, &self.size_estimate, .monotonic);
    }

    pub fn setSizeEstimate(self: *RClass, n: usize) void {
        @atomicStore(usize, &self.size_estimate, n, .monotonic);
    }

    pub fn allocFunc(self: *const RClass) runtime.AllocFn {
        return @ptrCast(@alignCast(@atomicLoad(*const anyopaque, &self.alloc_func, .acquire)));
    }

    pub fn cextAllocFunc(self: *const RClass) ?runtime.CextAllocFn {
        return @atomicLoad(?runtime.CextAllocFn, &self.cext_alloc_func, .acquire);
    }

    pub fn setAllocFuncs(self: *RClass, func: runtime.AllocFn, cext_func: ?runtime.CextAllocFn) void {
        @atomicStore(?runtime.CextAllocFn, &self.cext_alloc_func, cext_func, .monotonic);
        @atomicStore(*const anyopaque, &self.alloc_func, @ptrCast(func), .release);
    }

    pub fn realSuper(super: Value) Value {
        var s = super;
        while (s.isHeapObject() and !s.isClass()) s = s.cast(RClass).getSuper();
        return s;
    }

    /// Set once, by the first prepend, after `super` points at it.
    pub fn getOrigin(self: *const RClass) Value {
        return @atomicLoad(Value, &self.origin, .acquire);
    }

    pub fn setSuper(self: *RClass, heap: *Heap, super: Value) void {
        heap.publishRef(Value.fromHeapPtr(self), &self.super, super);
    }

    /// Look up a constant by name, or `null` if this class defines none by that name.
    /// A pending autoload holds `Value.absent` and reads as missing here; see
    /// `constEntry` for the raw slot.
    pub fn constGet(self: *RClass, name: SymbolId) ?Value {
        const v = self.constEntry(name) orelse return null;
        return if (v == Value.absent) null else v;
    }

    pub fn constEntry(self: *RClass, name: SymbolId) ?Value {
        if (!self.constTable().isHeapObject()) return null;
        return self.constTable().cast(IdTable).get(name);
    }

    pub fn constLookupEntry(self: *RClass, name: SymbolId) ?Constant {
        if (!self.constTable().isHeapObject()) return null;
        const e = self.constTable().cast(IdTable).getEntry(name) orelse return null;
        return .{
            .name = name,
            .value = e.value,
            .private = e.flags & const_private != 0,
            .deprecated = e.flags & const_deprecated != 0,
        };
    }

    /// False when this class defines no constant `name`.
    pub fn setConstPrivate(self: *RClass, name: SymbolId, private: bool) bool {
        if (!self.constTable().isHeapObject()) return false;
        return if (private)
            self.constTable().cast(IdTable).updateFlags(name, const_private, 0)
        else
            self.constTable().cast(IdTable).updateFlags(name, 0, const_private);
    }

    pub fn setConstDeprecated(self: *RClass, name: SymbolId) bool {
        if (!self.constTable().isHeapObject()) return false;
        return self.constTable().cast(IdTable).updateFlags(name, const_deprecated, 0);
    }

    pub fn isAutoload(self: *RClass, name: SymbolId) bool {
        return self.constEntry(name) == Value.absent;
    }

    pub fn constRemove(self: *RClass, heap: *Heap, name: SymbolId) void {
        if (!self.constTable().isHeapObject()) return;
        _ = self.constTable().cast(IdTable).remove(heap, name);
        self.clearConstLocation(heap, name);
    }

    pub fn removeAutoloadPlaceholder(self: *RClass, heap: *Heap, name: SymbolId) void {
        std.debug.assert(self.constTable().isHeapObject());

        if (self.isAutoload(name)) {
            self.constRemove(heap, name);
        }
    }

    /// True if const is defined on _this_ class, otherwise false
    pub fn constDefined(self: *RClass, name: SymbolId) bool {
        if (!self.constTable().isHeapObject()) return false;
        return self.constTable().cast(IdTable).get(name) != null;
    }

    pub fn constSet(self: *RClass, rt: *Runtime, name: SymbolId, value: Value) !void {
        try rt.checkConstOwner(Value.fromHeapPtr(self));
        // Hold self.  We're going to allocate stuff, and that could cause self to
        // move.  Every read below goes through the handle, so each one re-derives
        // against wherever the class ended up.
        const scope = rt.newScope();
        defer scope.release();
        const cls = scope.hold(RClass, Value.fromHeapPtr(self));
        const val = scope.holdRef(value);

        if (!rt.booting and cls.ptr().builtin) {
            if (cls.ptr().constGet(name)) |existing| {
                if ((existing.isClass() or existing.isModule()) and existing.cast(RClass).builtin and existing != val.get()) {
                    try rt.saveShadowedBuiltin(&rt.shared.shadowed_builtin_consts, cls.get(), name, existing);
                }
            }
        }

        // First, so that a Ractor which finds the constant finds it named.
        try nameAfterConst(rt, cls.get(), name, val.get());

        try tablePut(rt, cls, "constants", name, val.get());
    }

    /// Sets `name` in one of the class's `IdTable`s, making or growing the table to fit.
    fn tablePut(rt: *Runtime, cls: anytype, comptime field: []const u8, name: SymbolId, value: Value) !void {
        const scope = rt.newScope();
        defer scope.release();
        const val = scope.holdRef(value);
        if (!@field(cls.ptr(), field).isHeapObject()) {
            const table = try IdTable.initDefault(rt);
            // `cls.ptr()` re-derives after the allocation; repoint through the barrier.
            rt.heap.publishRef(cls.get(), &@field(cls.ptr(), field), table);
        }

        @field(cls.ptr(), field).cast(IdTable).put(rt.heap, name, val.get()) catch |err| switch (err) {
            error.FullTable => {
                const grown = try @field(cls.ptr(), field).cast(IdTable).grow(rt);
                // Re-derived after the allocation, then repointed (old class -> young
                // table) through the barrier.
                rt.heap.publishRef(cls.get(), &@field(cls.ptr(), field), grown);
                // Room now; the same insert cannot report `FullTable` again.
                @field(cls.ptr(), field).cast(IdTable).put(rt.heap, name, val.get()) catch unreachable;
            },
        };
    }

    /// Fits a fixnum: a path is an interned symbol, which is never collected.
    pub const ConstLocation = bitpack struct(u61) {
        line: u29,
        path: SymbolId,

        fn toValue(self: ConstLocation) Value {
            return Value.fromInt(@as(u61, @bitCast(self)));
        }

        fn fromValue(v: Value) ConstLocation {
            return @bitCast(@as(u61, @intCast(v.toInt())));
        }
    };

    pub fn constLocationTable(self: *const RClass) Value {
        return @atomicLoad(Value, &self.const_locations, .acquire);
    }

    /// Null clears what an earlier value of the constant left.
    pub fn setConstLocation(self: *RClass, rt: *Runtime, name: SymbolId, location: ?ConstLocation) !void {
        const loc = location orelse return self.clearConstLocation(rt.heap, name);
        const scope = rt.newScope();
        defer scope.release();
        try tablePut(rt, scope.hold(RClass, Value.fromHeapPtr(self)), "const_locations", name, loc.toValue());
    }

    fn clearConstLocation(self: *RClass, heap: *Heap, name: SymbolId) void {
        if (!self.constLocationTable().isHeapObject()) return;
        _ = self.constLocationTable().cast(IdTable).remove(heap, name);
    }

    fn constLocation(self: *RClass, name: SymbolId) ?ConstLocation {
        if (!self.constLocationTable().isHeapObject()) return null;
        return .fromValue(self.constLocationTable().cast(IdTable).get(name) orelse return null);
    }

    pub fn checkInheritable(self: *RClass, rt: *Runtime) Error!void {
        if (!self.final or rt.relaxed) return;
        var buf: [128]u8 = undefined;
        return rt.raisef(rt.eRuntimeError, "{s} was declared as final and cannot be inherited", .{self.class2name(&buf)});
    }

    /// Marks this class as one nothing may inherit from.
    pub fn declareFinal(self: *RClass, rt: *Runtime) Error!void {
        if (self.final or rt.relaxed) return;
        const subs = self.weakList("subclasses");
        if (subs.isHeapObject()) for (subs.cast(WeakList).slots()) |sub| {
            if (!sub.isHeapObject() or sub.cast(RClass).attached != Value.absent) continue;
            var buf: [128]u8 = undefined;
            var sub_buf: [128]u8 = undefined;
            return rt.raisef(rt.eRuntimeError, "{s} was declared as final but {s} inherits from it", .{ self.class2name(&buf), sub.cast(RClass).class2name(&sub_buf) });
        };
        self.final = true;
        // What it had before it was tagged.
        const mt = self.methodTable();
        if (!mt.isHeapObject()) return;
        const Lock = struct {
            fn visit(_: *@This(), slot: *Value) void {
                if (!slot.isHeapObject()) return;
                const entry = slot.cast(RMethod);
                if (entry.body().kind != .zsuper) entry.lock = .final;
            }
        };
        var lock: Lock = .{};
        mt.cast(IdTable).forEachRef(&lock, Lock.visit);
    }

    /// `Primitive.rb_class_new(klass, super)`: an anonymous subclass of `super`, with
    /// its metaclass made up front as every class's is.
    pub fn primitiveClassNew(rt: *Runtime, super: Value) Error!Value {
        try checkSuperclass(rt, super);
        const scope = rt.newScope();
        defer scope.release();
        const cls = scope.holdRef(try rt.classBoot(Value.qnil, super));
        try rt.ensureMetaclass(cls.get());
        return cls.get();
    }

    pub fn checkSuperclass(rt: *Runtime, super: Value) Error!void {
        if (!super.isClass()) return rt.raisef(rt.eTypeError, "superclass must be an instance of Class (given an instance of {s})", .{rt.nameOfClassOf(super)});
        if (super.cast(RClass).attached != Value.absent) return rt.raiseWith(rt.eTypeError, "can't make subclass of singleton class");
        if (super == rt.cClass) return rt.raiseWith(rt.eTypeError, "can't make subclass of Class");
        try super.cast(RClass).checkInheritable(rt);
    }

    /// What `Class.allocate` makes: no superclass until `Class#initialize` gives it one.
    pub fn uninitializedClassAlloc(rt: *Runtime, class: Value) Error!Value {
        return RClass.init(rt, Value.qnil, Value.qnil, class);
    }

    pub fn isUninitialized(rt: *Runtime, class: Value) bool {
        const c = class.cast(RClass);
        return class.isClass() and c.getSuper() == Value.qnil and c.attached == Value.absent and class != rt.cBasicObject;
    }

    /// `Primitive.rb_class_initialize(klass, super)`: gives a class from `Class.allocate`
    /// its superclass.
    pub fn primitiveClassInitialize(rt: *Runtime, klass: Value, super: Value) Error!Value {
        if (!isUninitialized(rt, klass)) return rt.raiseWith(rt.eTypeError, "already initialized class");
        try checkSuperclass(rt, super);
        const scope = rt.newScope();
        defer scope.release();
        try rt.checkClassOwner(klass);
        const k = scope.hold(RClass, klass);
        const s = scope.holdRef(super);
        // A singleton class made before now has `Class` as its super; it needs the
        // superclass's metaclass instead.
        const early_meta = rt.classOf(k.get());
        const had_meta = early_meta.cast(RClass).attached == k.get();
        const super_meta = scope.holdRef(if (had_meta) try rt.singletonClassOf(s.get()) else Value.qnil);
        k.ptr().setSuper(rt.heap, s.get());
        {
            rt.lockHierarchy();
            defer rt.unlockHierarchy();
            k.ptr().setAllocFuncs(s.get().cast(RClass).allocFunc(), s.get().cast(RClass).cextAllocFunc());
            try rt.appendWeak(s.get(), "subclasses", k.get());
            try rebuildStarts(k.get(), rt);
            if (had_meta) {
                rt.classOf(k.get()).cast(RClass).setSuper(rt.heap, super_meta.get());
                try rt.appendWeak(super_meta.get(), "subclasses", rt.classOf(k.get()));
            }
        }
        rt.recomputeIvarEstimate(k.get());
        try rt.ensureMetaclass(k.get());
        return k.get();
    }

    /// `Primitive.rb_class_subclasses(klass)`
    pub fn primitiveClassSubclasses(rt: *Runtime, klass: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const k = scope.hold(RClass, klass);
        rt.lockHierarchy();
        defer rt.unlockHierarchy();
        var n: usize = 0;
        if (k.ptr().weakList("subclasses").isHeapObject()) {
            for (k.ptr().weakList("subclasses").cast(WeakList).slots()) |sub| {
                if (isListedSubclass(sub)) n += 1;
            }
        }
        const out = try RArray.init(rt, n, rt.cArray);
        if (n == 0) return out;
        for (k.ptr().weakList("subclasses").cast(WeakList).slots()) |sub| {
            if (isListedSubclass(sub)) out.cast(RArray).pushPresized(rt.heap, sub);
        }
        return out;
    }

    fn isListedSubclass(sub: Value) bool {
        return sub.isHeapObject() and sub.cast(RClass).attached == Value.absent;
    }

    /// `Primitive.rb_mod_singleton_class_p(mod)`
    pub fn primitiveModSingletonClassP(_: *Runtime, mod: Value) Error!Value {
        return Value.fromBool(mod.isClass() and mod.cast(RClass).attached != Value.absent);
    }

    /// `Primitive.rb_class_attached_object(klass)`
    pub fn primitiveClassAttachedObject(rt: *Runtime, klass: Value) Error!Value {
        const att = klass.cast(RClass).attached;
        if (att != Value.absent) return att;
        var buf: [128]u8 = undefined;
        return rt.raisef(rt.eTypeError, "'{s}' is not a singleton class", .{klass.cast(RClass).class2name(&buf)});
    }

    /// What `Module.new` allocates: an anonymous instance of `klass`, `Module` or a
    /// subclass of it.
    pub fn anonymousModuleAlloc(rt: *Runtime, klass: Value) Error!Value {
        return initModule(rt, Value.qnil, klass);
    }

    /// `Primitive.rb_autoload(target, name, path)`. `target` is the module to register
    /// on, or for `Kernel#autoload` the caller's cref, whose class (past any singleton)
    /// takes the entry.
    pub fn primitiveAutoload(rt: *Runtime, target: Value, name: Value, path: Value) Error!Value {
        var mod = target;
        if (mod.isCref()) {
            mod = mod.cast(RCRef).crefClass();
            while (mod.cast(RClass).attached != Value.absent) mod = mod.cast(RClass).getSuper();
        }
        if (!mod.isClass() and !mod.isModule()) {
            return rt.raisef(rt.eTypeError, "{s} is not a class/module", .{rt.nameOfClassOf(mod)});
        }
        const scope = rt.newScope();
        defer scope.release();
        const m = scope.holdRef(mod);
        const p = scope.holdRef(path);
        const id = try autoloadName(rt, name);
        try rt.checkClassOwner(m.get());
        if (!(rt.booting and p.get().isFixnum())) {
            if (!p.get().isString()) {
                return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(p.get())});
            }
            if (p.get().cast(RString).slice().len == 0) return rt.raiseWith(rt.eArgumentError, "empty file name");
        }
        if (m.get().cast(RClass).constGet(id) != null) return Value.qnil;
        if (m.get().isFrozen()) return rt.raiseFrozen(m.get());

        const key = try rt.intern("__autoload__");
        var table = scope.holdRef(m.get().readIvarInternal(rt, key));
        if (!table.get().isHeapObject()) {
            table = scope.holdRef(try RHash.init(rt, 4, rt.cHash));
            try m.get().writeIvarInternal(rt, key, table.get());
        }
        _ = try RHash.hashAset(rt, table.get(), Value.fromSymbolId(id), p.get());
        try m.get().cast(RClass).constSet(rt, id, Value.absent);
        try rt.constAdded(m.get(), id, .call);
        return Value.qnil;
    }

    /// `Primitive.rb_autoload_path(target, name, inherit)`: the file a pending autoload
    /// for `name` would load, nil when there is none. `target` is a module, or for
    /// `Kernel#autoload?` the caller's cref.
    pub fn primitiveAutoloadPath(rt: *Runtime, target: Value, name: Value, inherit: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        var mod = target;
        if (mod.isCref()) {
            mod = mod.cast(RCRef).crefClass();
        }
        const m = scope.holdRef(mod);
        const inh = inherit.isTruthy();
        const id = try rt.nameArgToId(name);
        const owner = if (inh)
            (rt.ancestorConstGet(m.get(), id) orelse return Value.qnil).owner
        else
            m.get().resolveIClass();
        if (!owner.cast(RClass).isAutoload(id)) return Value.qnil;
        const owner_h = scope.holdRef(owner);
        const table = owner_h.get().readIvarInternal(rt, try rt.intern("__autoload__"));
        if (!table.isHeapObject()) return Value.qnil;
        const val = try RHash.aref(rt, table, Value.fromSymbolId(id));
        return if (val.isString()) val else Value.qnil;
    }

    fn autoloadName(rt: *Runtime, name: Value) Error!SymbolId {
        if (name.isSymbol()) {
            const id = name.toSymbolId();
            const str = rt.shared.symbols.nameOf(id);
            if (!isConstName(str, rt.symbolEncoding(id))) return rt.raisef(rt.eNameError, "autoload must be constant name: {s}", .{str});
            return id;
        }
        if (name.isString()) {
            const bytes = name.cast(RString).slice();
            const enc = name.encodingIndex();
            if (!isConstName(bytes, enc)) return rt.raisef(rt.eNameError, "autoload must be constant name: {s}", .{bytes});
            return rt.internWithEncoding(bytes, enc);
        }
        return rt.raisef(rt.eTypeError, "{s} is not a symbol nor a string", .{rt.nameOfClassOf(name)});
    }

    pub fn primitiveModDup(rt: *Runtime, self: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const s = scope.holdRef(self);

        if (s.get() == rt.cBasicObject) return rt.raiseWith(rt.eTypeError, "can't copy the root class");
        if (s.get().isClass()) {
            if (s.get().cast(RClass).attached != Value.absent) return rt.raiseWith(rt.eTypeError, "can't copy singleton class");
            // The real superclass now, so the metaclass made below has the right super.
            const sup = realSuper(s.get().cast(RClass).getSuper());
            const cls = scope.hold(RClass, try RClass.init(rt, Value.qnil, sup, rt.realClassOf(s.get())));
            try rt.ensureMetaclass(cls.get());
            return cls.get();
        }
        if (s.get().isModule()) {
            return try RClass.initModule(rt, Value.qnil, rt.realClassOf(s.get()));
        }
        return rt.raiseWith(rt.eTypeError, "receiver must be class or module");
    }

    pub fn classAllocate(rt: *Runtime, recv: Value) Error!Value {
        if (!recv.isClass()) return notClassAllocError(rt, recv);
        return recv.cast(RClass).allocFunc()(rt, recv);
    }

    noinline fn notClassAllocError(rt: *Runtime, recv: Value) Error!Value {
        return rt.raisef(rt.eTypeError, "allocator undefined for {s}", .{rt.nameOfClassOf(recv)});
    }

    pub fn primitiveModInitCopy(rt: *Runtime, dest: Value, orig: Value) Error!Value {
        if (!dest.isClass() and !dest.isModule()) return rt.raiseWith(rt.eTypeError, "receiver must be class or module");
        if (!orig.isClass() and !orig.isModule()) return rt.raiseWith(rt.eTypeError, "origin must be class or module");

        const scope = rt.newScope();
        defer scope.release();
        if (orig.cast(RClass).owner != rt.ractor_id) return rt.raiseWith(rt.eRactorIsolationError, "can not copy a class/module created by another Ractor");
        const d = scope.hold(RClass, dest);
        const o = scope.hold(RClass, orig);

        const origin = o.ptr().getOrigin();
        d.ptr().setSuper(rt.heap, (if (origin.isHeapObject()) origin else o.get()).cast(RClass).getSuper());
        {
            rt.lockHierarchy();
            defer rt.unlockHierarchy();
            try rebuildStarts(d.get(), rt);
        }

        if (o.get().isClass()) {
            d.ptr().own_alloc_func = o.ptr().own_alloc_func;
            d.ptr().setAllocFuncs(o.ptr().allocFunc(), o.ptr().cextAllocFunc());
            d.ptr().setSizeEstimate(o.ptr().sizeEstimate());
            rt.lockHierarchy();
            defer rt.unlockHierarchy();
            const sup = realSuper(d.ptr().getSuper());
            if (sup.isClass()) try rt.appendWeak(sup, "subclasses", d.get());
        }

        if (o.ptr().is_refinement) {
            d.ptr().is_refinement = true;
            if (o.ptr().refined_class.isHeapObject()) rt.heap.writeRef(d.get(), &d.ptr().refined_class, o.ptr().refined_class);
            if (o.ptr().defined_at.isHeapObject()) rt.heap.writeRef(d.get(), &d.ptr().defined_at, o.ptr().defined_at);
        }

        try copyConstants(rt, d, o);

        if (o.ptr().methodTable().isHeapObject()) {
            const mt = try o.ptr().methodTable().cast(IdTable).copyTo(rt, d.get());
            rt.heap.publishRef(d.get(), &d.ptr().method_table, mt);
        }

        _ = try object.objCloneSingletonClass(rt, d.get(), o.get());
        try copyPrepends(rt, d.get(), o.get());
        return d.get();
    }

    /// Gives `dest` its own copies of `orig`'s constants and their locations.
    pub fn copyConstants(rt: *Runtime, dest: anytype, orig: @TypeOf(dest)) !void {
        inline for (.{ "constants", "const_locations" }) |field| {
            const table = @field(orig.ptr(), field);
            if (table.isHeapObject()) {
                const copy = try table.cast(IdTable).clone(rt);
                rt.heap.publishRef(dest.get(), &@field(dest.ptr(), field), copy);
            }
        }
    }

    fn copyPrepends(rt: *Runtime, dest: Value, orig: Value) Error!void {
        const origin = orig.cast(RClass).getOrigin();
        if (!origin.isHeapObject()) return;
        const scope = rt.newScope();
        defer scope.release();
        const d = scope.holdRef(dest);
        const o = scope.holdRef(orig);
        var n: usize = 0;
        var p = orig.cast(RClass).getSuper();
        while (p != origin) : (p = p.cast(RClass).getSuper()) n += 1;
        const mods = scope.holdRef(try RArray.init(rt, n, rt.cArray));
        p = o.get().cast(RClass).getSuper();
        while (p != o.get().cast(RClass).getOrigin()) : (p = p.cast(RClass).getSuper()) mods.get().cast(RArray).pushPresized(rt.heap, p.resolveIClass());
        // Reverse order so earlier modules stay on top.
        var i = n;
        while (i > 0) {
            i -= 1;
            try rt.prependModule(d.get(), mods.get().cast(RArray).slice()[i]);
        }
    }

    fn modNesting(rt: *Runtime, _: Value) Error!Value {
        var n: usize = 0;
        var scope: ?*RCRef = rt.vm.callerCref().cast(RCRef);
        while (scope) |sc| : (scope = sc.outer()) {
            if (sc.outer() != null and !sc.pushed_by_eval) n += 1;
        }
        const out = try RArray.init(rt, n, rt.cArray);
        // Walk again: RArray.init may have moved the scopes.
        scope = rt.vm.callerCref().cast(RCRef);
        while (scope) |sc| : (scope = sc.outer()) {
            if (sc.outer() != null and !sc.pushed_by_eval) out.cast(RArray).pushPresized(rt.heap, sc.class_or_self);
        }
        return out;
    }

    pub fn primPrependModule(rt: *Runtime, klass: Value, mod: Value) Error!Value {
        if (!klass.isClass() and !klass.isModule()) {
            return rt.raisef(rt.eTypeError, "wrong argument type {s} (expected Class)", .{rt.nameOfClassOf(klass)});
        }
        try rt.prependModule(klass, mod);
        return klass;
    }

    /// `Module#include`
    pub fn modInclude(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        if (!recv.isClass() and !recv.isModule()) {
            return rt.raiseWith(rt.eTypeError, "the receiver is not a class or module");
        }

        // Each `includeModule` allocates, so the receiver is held: the by-value copy
        // would be stale by the second argument. `args` needs no handle — it is the
        // caller's to root, and the VM's register file is walked as slots.
        const scope = rt.newScope();
        defer scope.release();
        const cls = scope.holdRef(recv);
        const append_features_id = try rt.intern("append_features");
        const included_id = try rt.intern("included");

        var i = args.len;
        while (i > 0) {
            i -= 1;
            const mod = scope.holdRef(args[i]);
            if (!mod.get().isModule()) {
                return rt.raisef(
                    rt.eTypeError,
                    "wrong argument type {s} (expected Module)",
                    .{rt.nameOfClassOf(mod.get())},
                );
            }
            if (mod.get().cast(RClass).is_refinement) {
                return rt.raiseWith(rt.eTypeError, "Cannot include refinement");
            }
            _ = try rt.funcall(mod.get(), append_features_id, &.{cls.get()});
            _ = try rt.funcall(mod.get(), included_id, &.{cls.get()});
        }
        return cls.get();
    }

    /// `Module#include?`
    fn modIncludeP(rt: *Runtime, recv: Value, mod: Value) Error!Value {
        if (!mod.isModule()) {
            return rt.raisef(rt.eTypeError, "wrong argument type {s} (expected Module)", .{rt.nameOfClassOf(mod)});
        }
        var c = recv;
        if (c.isHeapObject()) c = c.cast(RClass).super;
        while (c.isHeapObject()) : (c = c.cast(RClass).super) {
            if (isPrependedHead(c)) continue;
            const resolved = c.resolveIClass();
            if (resolved == recv) continue;
            if (resolved == mod) return Value.qtrue;
        }
        return Value.qfalse;
    }

    fn modAppendFeatures(rt: *Runtime, recv: Value, mod: Value) Error!Value {
        if (!mod.isClass() and !mod.isModule()) {
            return rt.raisef(rt.eTypeError, "wrong argument type {s} (expected Module)", .{rt.nameOfClassOf(mod)});
        }
        const scope = rt.newScope();
        defer scope.release();
        const self_h = scope.holdRef(recv);
        try rt.includeModule(mod, self_h.get());
        return self_h.get();
    }

    fn modIncluded(_: *Runtime, _: Value, _: Value) Error!Value {
        return Value.qnil;
    }

    pub fn primitiveModIncludeModule(rt: *Runtime, cls: Value, mod: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const cls_h = scope.holdRef(cls);
        try rt.includeModule(cls_h.get(), mod);
        return cls_h.get();
    }

    /// `Module#===`
    fn modEqq(rt: *Runtime, recv: Value, other: Value) Error!Value {
        return object.kindOf(rt, other, recv);
    }

    /// `Module#name
    fn modName(_: *Runtime, self: Value) Error!Value {
        return self.cast(RClass).classpath;
    }

    fn modToS(rt: *Runtime, self: Value) Error!Value {
        const cls = self.cast(RClass);
        if (cls.classpath.isHeapObject()) return RString.initFrom(rt, cls.classpath, rt.cString);
        var buf: [128]u8 = undefined;
        return RString.init(rt, cls.class2name(&buf), rt.cString);
    }

    /// `Module#ancestors`: the receiver, then everything method lookup walks above
    /// it, with each iclass reported as the module it stands for.
    pub fn modAncestors(rt: *Runtime, recv: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const cls = scope.holdRef(recv);

        var n: usize = 0;
        var c = recv;
        while (c.isHeapObject()) : (c = c.cast(RClass).getSuper()) n += 1;

        // Sized to the walk so the fill is allocation-free: iclasses and singletons on
        // the chain are named by nothing else, and a growing push would move them
        // out from under the cursor.
        const out = scope.hold(RArray, try RArray.init(rt, n, rt.cArray));
        c = cls.get();
        while (c.isHeapObject()) : (c = c.cast(RClass).getSuper()) {
            // Skip the head class; its origin iclass appears after the prepended modules.
            if (isPrependedHead(c)) continue;
            out.ptr().pushPresized(rt.heap, c.resolveIClass());
        }
        return out.get();
    }

    /// `Module#constants`: the public constants this module defines and, with
    /// `inherit`, those its ancestors do, stopping short of `Object` unless the
    /// receiver is `Object`.
    fn modConstants(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        if (args.len > 1) return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 0..1)", .{args.len});
        const inherit = args.len == 0 or args[0].isTruthy();

        // Gathered before the Array exists, so nothing moves under the walk.
        const Collect = struct {
            rt: *Runtime,
            names: std.ArrayList(SymbolId) = .empty,
            fn add(self: *@This(), name: SymbolId, e: IdTable.Entry) error{OutOfMemory}!void {
                if (e.flags & const_private != 0) return;
                if (std.mem.indexOfScalar(SymbolId, self.names.items, name) != null) return;
                try self.names.append(self.rt.mem, name);
            }
        };
        var collect: Collect = .{ .rt = rt };
        defer collect.names.deinit(rt.mem);
        const names = &collect.names;
        var c = recv;
        while (c.isHeapObject()) : (c = c.cast(RClass).getSuper()) {
            const node = c.resolveIClass();
            if (node == rt.cObject and recv != rt.cObject) break;
            const tbl = node.cast(RClass).constTable();
            if (tbl.isHeapObject()) try tbl.cast(IdTable).forEachEntry(&collect, Collect.add);
            if (!inherit) break;
        }

        const out = try RArray.init(rt, names.items.len, rt.cArray);
        for (names.items) |id| out.cast(RArray).pushPresized(rt.heap, Value.fromSymbolId(id));
        return out;
    }

    /// `Module#remove_const`: take `name` out of this module's own table and return
    /// what it held, nil for an autoload that never ran.
    fn modRemoveConst(rt: *Runtime, recv: Value, name: Value) Error!Value {
        if (recv.isFrozen()) return rt.raiseFrozen(recv);
        const scope = rt.newScope();
        defer scope.release();
        const mod = scope.holdRef(recv);
        const id = try constNameArg(rt, name, "'{s}' is not allowed as a constant variable name");
        try rt.checkConstOwner(mod.get());
        const entry = mod.get().cast(RClass).constLookupEntry(id) orelse {
            var buf: [128]u8 = undefined;
            return rt.raisef(rt.eNameError, "constant {s}::{s} not defined", .{ mod.get().cast(RClass).class2name(&buf), rt.id2name(id) });
        };
        const old = scope.holdRef(if (entry.value == Value.absent) Value.qnil else entry.value);
        if (!rt.booting and mod.get().cast(RClass).builtin and
            (old.get().isClass() or old.get().isModule()) and old.get().cast(RClass).builtin)
        {
            try rt.saveShadowedBuiltin(&rt.shared.shadowed_builtin_consts, mod.get(), id, old.get());
        }
        mod.get().cast(RClass).constRemove(rt.heap, id);
        if (entry.deprecated) try rt.warnDeprecatedConst(mod.get(), id, null);
        return old.get();
    }

    pub const MethodFilter = enum {
        instance,
        private,
        public,
        protected,
    };

    pub fn collectInstanceMethods(rt: *Runtime, recv: Value, args: []const Value, comptime filter: MethodFilter, comptime for_obj: bool) Error!Value {
        if (args.len > 1) return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 0..1)", .{args.len});
        const inherit = args.len == 0 or args[0].isTruthy();

        const Collect = struct {
            mem: std.mem.Allocator,
            table: *IdTable,
            seen: std.AutoHashMapUnmanaged(SymbolId, void) = .empty,
            names: std.ArrayList(SymbolId) = .empty,
            failed: bool = false,

            fn visit(self: *@This(), id: SymbolId) void {
                self.add(id) catch {
                    self.failed = true;
                };
            }

            fn add(self: *@This(), id: SymbolId) !void {
                const gop = try self.seen.getOrPut(self.mem, id);
                if (gop.found_existing) return;
                const entry = self.table.get(id).?;
                if (!entry.isHeapObject()) return;
                const visi = entry.cast(RMethod).visibility;
                const keep = switch (filter) {
                    .instance => visi != .private,
                    .private => visi == .private,
                    .public => visi == .public,
                    .protected => visi == .protected,
                };
                if (!keep) return;
                try self.names.append(self.mem, id);
            }
        };

        // Gathered before the Array exists, so nothing moves under the walk.
        var collect: Collect = .{ .mem = rt.mem, .table = undefined };
        defer collect.seen.deinit(rt.mem);
        defer collect.names.deinit(rt.mem);
        var c = recv;
        if (for_obj) {
            while (c.isHeapObject() and (c.cast(RClass).attached != Value.absent or c.isLayout(.iclass))) : (c = c.cast(RClass).getSuper()) {
                const mt = chainMethodTable(c);
                if (mt.isHeapObject()) {
                    collect.table = mt.cast(IdTable);
                    mt.cast(IdTable).forEachKey(&collect, Collect.visit);
                    if (collect.failed) return error.OutOfMemory;
                }
            }
        }
        var prepended = false;
        if (!inherit and c.isHeapObject()) {
            const origin = c.cast(RClass).getOrigin();
            if (origin.isHeapObject()) {
                c = origin;
                prepended = true;
            }
        }
        while (c.isHeapObject()) : (c = c.cast(RClass).getSuper()) {
            const mt = if (inherit) chainMethodTable(c) else c.resolveIClass().cast(RClass).methodTable();
            if (mt.isHeapObject()) {
                collect.table = mt.cast(IdTable);
                mt.cast(IdTable).forEachKey(&collect, Collect.visit);
                if (collect.failed) return error.OutOfMemory;
            }
            if (c.isLayout(.iclass) and !prepended) continue;
            if (!inherit) break;
        }

        const out = try RArray.init(rt, collect.names.items.len, rt.cArray);
        for (collect.names.items) |id| out.cast(RArray).pushPresized(rt.heap, Value.fromSymbolId(id));
        return out;
    }

    fn modInstanceMethods(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return collectInstanceMethods(rt, recv, args, .instance, false);
    }

    fn modPrivateInstanceMethods(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return collectInstanceMethods(rt, recv, args, .private, false);
    }

    fn modPublicInstanceMethods(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return collectInstanceMethods(rt, recv, args, .public, false);
    }

    fn modProtectedInstanceMethods(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return collectInstanceMethods(rt, recv, args, .protected, false);
    }

    fn checkMethodDefined(rt: *Runtime, recv: Value, args: []const Value, comptime filter: MethodFilter) Error!Value {
        if (args.len < 1 or args.len > 3) return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 1..3)", .{args.len});
        const id = try rt.nameArgToId(args[0]);
        const inherit = args.len < 2 or args[1].isTruthy();
        const include_all = args.len >= 3 and args[2].isTruthy();

        var c = recv;
        while (c.isHeapObject()) : (c = c.cast(RClass).getSuper()) {
            const mt = if (inherit) chainMethodTable(c) else c.resolveIClass().cast(RClass).methodTable();
            if (mt.isHeapObject()) {
                if (mt.cast(IdTable).get(id)) |mv| {
                    if (mv == .qundef) return Value.qfalse;
                    if (mv.isHeapObject()) {
                        const visi = mv.cast(RMethod).visibility;
                        const ok = switch (filter) {
                            .instance => if (include_all) true else visi != .private,
                            .private => visi == .private,
                            .public => visi == .public,
                            .protected => visi == .protected,
                        };
                        return Value.fromBool(ok);
                    }
                }
            }
            if (!inherit) break;
        }
        return Value.qfalse;
    }

    fn modMethodDefined(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return checkMethodDefined(rt, recv, args, .instance);
    }

    fn modPublicMethodDefined(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return checkMethodDefined(rt, recv, args, .public);
    }

    fn modPrivateMethodDefined(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return checkMethodDefined(rt, recv, args, .private);
    }

    fn modProtectedMethodDefined(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return checkMethodDefined(rt, recv, args, .protected);
    }

    pub fn objSingletonMethods(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        if (args.len > 1) return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 0..1)", .{args.len});
        const recur = args.len == 0 or args[0].isTruthy();

        const cur = rt.classOf(recv);
        if (!cur.isHeapObject() or cur.cast(RClass).attached != recv) {
            return try RArray.init(rt, 0, rt.cArray);
        }

        const Collect = struct {
            mem: std.mem.Allocator,
            table: *IdTable,
            seen: std.AutoHashMapUnmanaged(SymbolId, void) = .empty,
            names: std.ArrayList(SymbolId) = .empty,
            failed: bool = false,

            fn visit(self: *@This(), id: SymbolId) void {
                self.add(id) catch {
                    self.failed = true;
                };
            }

            fn add(self: *@This(), id: SymbolId) !void {
                const gop = try self.seen.getOrPut(self.mem, id);
                if (gop.found_existing) return;
                const entry = self.table.get(id).?;
                if (!entry.isHeapObject()) return;
                if (entry.cast(RMethod).visibility == .private) return;
                try self.names.append(self.mem, id);
            }
        };

        var collect: Collect = .{ .mem = rt.mem, .table = undefined };
        defer collect.seen.deinit(rt.mem);
        defer collect.names.deinit(rt.mem);

        var c = cur;
        while (c.isHeapObject() and (c.cast(RClass).attached != Value.absent or c.isLayout(.iclass))) : (c = c.cast(RClass).getSuper()) {
            const mt = if (recur) chainMethodTable(c) else c.resolveIClass().cast(RClass).methodTable();
            if (mt.isHeapObject()) {
                collect.table = mt.cast(IdTable);
                mt.cast(IdTable).forEachKey(&collect, Collect.visit);
                if (collect.failed) return error.OutOfMemory;
            }
            if (!recur) break;
        }

        const out = try RArray.init(rt, collect.names.items.len, rt.cArray);
        for (collect.names.items) |id| out.cast(RArray).pushPresized(rt.heap, Value.fromSymbolId(id));
        return out;
    }

    fn setMethodVisibility(rt: *Runtime, target_class: Value, args: []const Value, visi: RMethod.Visibility) !void {
        const scope = rt.newScope();
        defer scope.release();
        const cls = scope.holdRef(target_class);

        if (args.len == 1 and args[0].isArray()) {
            const ary = scope.holdRef(args[0]);
            var i: usize = 0;
            const n = ary.get().cast(RArray).len();
            while (i < n) : (i += 1) {
                const elem = try ary.get().cast(RArray).get(@intCast(i));
                const id = try rt.nameArgToId(elem);
                try rt.exportMethod(cls.get(), id, visi);
            }
        } else {
            for (args) |a| {
                const id = try rt.nameArgToId(a);
                try rt.exportMethod(cls.get(), id, visi);
            }
        }
    }

    fn setVisibility(rt: *Runtime, recv: Value, args: []const Value, visi: RMethod.Visibility) Error!Value {
        if (args.len == 0) {
            // The class body's cref is the caller's frame cref.
            const vm = rt.vm;
            const cref = vm.callerCref().cast(RCRef);
            cref.visibility = visi;
            cref.is_module_func = false;
            return Value.qnil;
        }

        try setMethodVisibility(rt, recv, args, visi);

        if (args.len == 1) return args[0];

        const scope = rt.newScope();
        defer scope.release();
        const arr = scope.holdRef(try RArray.init(rt, args.len, rt.cArray));
        for (args) |a| try arr.get().cast(RArray).push(rt, a);
        return arr.get();
    }

    fn setClassMethodVisibility(rt: *Runtime, recv: Value, args: []const Value, visi: RMethod.Visibility) Error!Value {
        if (recv.isFrozen()) return rt.raiseFrozen(recv);
        if (args.len == 0) return recv;

        const scope = rt.newScope();
        defer scope.release();
        const obj = scope.holdRef(recv);
        const sclass = scope.holdRef(try rt.singletonClassOf(obj.get()));

        try setMethodVisibility(rt, sclass.get(), args, visi);
        return obj.get();
    }

    /// `Module#attr_reader`, `#attr_writer` and `#attr_accessor`. Each name gets an
    /// `.ivar_get` or `.ivar_set` entry, whose whole body is the `@`-prefixed slot — so
    /// the call site touches the slot instead of entering a method.
    fn defineAttrs(rt: *Runtime, recv: Value, args: []const Value, read: bool, write: bool) Error!Value {
        if (recv.isFrozen()) return rt.raiseFrozen(recv);

        // `recv` is held: interning each name allocates, which can move the class out
        // from under this by-value copy. The arguments live in the caller's register
        // file, which the collector walks, so they need no hold.
        const scope = rt.newScope();
        defer scope.release();
        const cls = scope.holdRef(recv);
        const out = scope.holdRef(try RArray.init(rt, args.len, rt.cArray));

        for (args) |a| {
            const id = try rt.nameArgToId(a);
            const name = rt.id2name(id);
            if (!isAttrName(name)) {
                return rt.raisef(rt.eNameError, "invalid attribute name '{s}'", .{name});
            }

            // One buffer holds `@x=`, because `id2name` points into the symbol table and
            // the first `intern` below can move it. `@x` and `x=` are slices of it.
            var buf: [256]u8 = undefined;
            if (name.len + 2 > buf.len) return rt.raisef(rt.eNameError, "invalid attribute name '{s}'", .{name});
            buf[0] = '@';
            @memcpy(buf[1..][0..name.len], name);
            buf[name.len + 1] = '=';
            const ivar = try rt.intern(buf[0 .. name.len + 1]);

            if (read) {
                try rt.defineEntry(cls.get(), id, .{ .ivar_access = .{ .kind = .ivar_get, .ivar = ivar } }, .public);
                try out.get().cast(RArray).push(rt, Value.fromSymbolId(id));
            }
            if (write) {
                const setter = try rt.intern(buf[1 .. name.len + 2]);
                try rt.defineEntry(cls.get(), setter, .{ .ivar_access = .{ .kind = .ivar_set, .ivar = ivar } }, .public);
                try out.get().cast(RArray).push(rt, Value.fromSymbolId(setter));
            }
        }
        return out.get();
    }

    fn modAttrReader(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return defineAttrs(rt, recv, args, true, false);
    }

    fn modAttrWriter(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return defineAttrs(rt, recv, args, false, true);
    }

    fn modAttrAccessor(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return defineAttrs(rt, recv, args, true, true);
    }

    fn modAliasMethod(rt: *Runtime, recv: Value, new_name: Value, old_name: Value) Error!Value {
        const old_id = try rt.nameArgToId(old_name);
        const new_id = try rt.nameArgToId(new_name);
        try rt.aliasMethod(recv, new_id, old_id);
        return Value.fromSymbolId(new_id);
    }

    fn modUndefMethod(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        if (recv.isFrozen()) return rt.raiseFrozen(recv);
        const scope = rt.newScope();
        defer scope.release();
        const cls = scope.holdRef(recv);
        for (args) |a| {
            const id = try rt.nameArgToId(a);
            try rt.undefMethod(cls.get(), id);
        }
        return cls.get();
    }

    /// `Module#const_missing`, the default: the NameError for a constant nothing
    /// defines, or for a private one reached from outside.
    fn modConstMissing(rt: *Runtime, recv: Value, name: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const mod = scope.holdRef(recv);
        // Interning a String name can allocate, so the root is read after it.
        const id = try rt.nameArgToId(name);
        const ref = rt.vm.ec.private_const_ref;
        rt.vm.ec.private_const_ref = .qnil;
        const private = !ref.isNil();
        const target = scope.holdRef(if (private) ref else mod.get());

        const msg_bytes = if (!private and target.get() == rt.cObject)
            try std.fmt.allocPrint(rt.mem, "uninitialized constant {s}", .{rt.id2name(id)})
        else blk: {
            const path = scope.holdRef(try constOwnerName(rt, target.get()));
            const args = .{ path.get().cast(RString).slice(), rt.id2name(id) };
            break :blk if (private)
                try std.fmt.allocPrint(rt.mem, "private constant {s}::{s} referenced", args)
            else
                try std.fmt.allocPrint(rt.mem, "uninitialized constant {s}::{s}", args);
        };
        defer rt.mem.free(msg_bytes);
        const msg = scope.holdRef(try rt.newString(msg_bytes));
        const exc = scope.holdRef(try RException.init(rt, rt.eNameError, msg.get()));
        const id_name = try rt.intern("@name");
        try exc.get().writeIvar(rt, id_name, Value.fromSymbolId(id));
        const id_recv = try rt.intern("@receiver");
        try exc.get().writeIvar(rt, id_recv, target.get());
        return rt.raiseException(exc.get());
    }

    /// The module's `#name`, or its `#inspect` when that is nil.
    fn constOwnerName(rt: *Runtime, mod_in: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const mod = scope.holdRef(mod_in);
        const name = try rt.callRuby(mod.get(), "name", &.{});
        if (name.isString()) return name;
        const inspected = try rt.callRuby(mod.get(), "inspect", &.{});
        if (inspected.isString()) return inspected;
        var buf: [128]u8 = undefined;
        return rt.newString(mod.get().cast(RClass).class2name(&buf));
    }

    fn modRemoveMethod(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const cls = scope.holdRef(recv);
        for (args) |a| {
            const id = try rt.nameArgToId(a);
            try rt.removeMethod(cls.get(), id);
        }
        return cls.get();
    }

    /// A name `@` can be put in front of: what Ruby would accept as a local variable.
    fn isAttrName(name: []const u8) bool {
        if (name.len == 0) return false;
        if (std.ascii.isDigit(name[0])) return false;
        for (name) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch < 0x80) return false;
        }
        return true;
    }

    pub fn modPrivate(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return setVisibility(rt, recv, args, .private);
    }

    pub fn modPublic(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return setVisibility(rt, recv, args, .public);
    }

    fn modProtected(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return setVisibility(rt, recv, args, .protected);
    }

    fn modPrivateClassMethod(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return setClassMethodVisibility(rt, recv, args, .private);
    }

    fn modPublicClassMethod(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return setClassMethodVisibility(rt, recv, args, .public);
    }

    fn raiseUndefinedConstant(rt: *Runtime, mod: Value, name: []const u8) Error {
        var buf: [128]u8 = undefined;
        return rt.raisef(rt.eNameError, "constant {s}::{s} not defined", .{ mod.cast(RClass).class2name(&buf), name });
    }

    fn setConstVisibility(rt: *Runtime, recv: Value, args: []const Value, is_private: bool) Error!Value {
        try rt.checkConstOwner(recv);
        if (recv.isFrozen()) return rt.raiseFrozen(recv);
        if (args.len == 0) return recv;

        for (args) |a| {
            const name = if (a.isSymbol())
                rt.shared.symbols.nameOf(a.toSymbolId())
            else if (a.isString())
                a.cast(RString).slice()
            else
                return rt.raisef(rt.eTypeError, "{s} is not a symbol nor a string", .{rt.nameOfClassOf(a)});

            const id = rt.isInterned(name) orelse return raiseUndefinedConstant(rt, recv, name);
            if (!recv.cast(RClass).setConstPrivate(id, is_private)) return raiseUndefinedConstant(rt, recv, name);
        }
        return recv;
    }

    fn modPrivateConstant(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return setConstVisibility(rt, recv, args, true);
    }

    fn modPublicConstant(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        return setConstVisibility(rt, recv, args, false);
    }

    pub fn primitiveModDeprecateConstant(rt: *Runtime, recv: Value, names: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const mod = scope.holdRef(recv);
        const ary = scope.hold(RArray, names);
        try rt.checkConstOwner(mod.get());
        if (mod.get().isFrozen()) return rt.raiseFrozen(mod.get());

        const len = ary.ptr().len();
        for (0..len) |i| {
            const elem = try ary.ptr().get(@intCast(i));
            const id = try rt.nameArgToId(elem);
            if (!mod.get().cast(RClass).setConstDeprecated(id)) {
                return raiseUndefinedConstant(rt, mod.get(), rt.id2name(id));
            }
        }
        return mod.get();
    }

    fn modModuleFunction(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        if (!recv.isModule()) {
            return rt.raisef(rt.eTypeError, "module_function must be called for modules", .{});
        }

        if (args.len == 0) {
            const vm = rt.vm;
            const cref = vm.callerCref().cast(RCRef);
            cref.visibility = .private;
            cref.is_module_func = true;
            return Value.qnil;
        }

        if (recv.isFrozen()) return rt.raiseFrozen(recv);

        const scope = rt.newScope();
        defer scope.release();
        const mod = scope.holdRef(recv);

        try setMethodVisibility(rt, mod.get(), args, .private);

        const sclass = scope.holdRef(try rt.singletonClassOf(mod.get()));

        for (args) |a| {
            const id = try rt.nameArgToId(a);
            var m: ?Value = mod.get();
            var me: ?Value = null;
            while (m) |curr| {
                me = rt.findInstanceMethod(curr, id);
                if (me == null and curr.isModule()) {
                    me = rt.findInstanceMethod(rt.cObject, id);
                }
                const entry = me orelse break;
                if (entry.cast(RMethod).body().kind != .zsuper) {
                    break;
                }
                const next_super = curr.cast(RClass).getSuper();
                if (next_super.isHeapObject()) {
                    m = next_super;
                } else {
                    break;
                }
            }
            const found_entry = me orelse return rt.raiseUndefinedMethod(mod.get(), id);
            const body = found_entry.cast(RMethod).body();
            if (body.kind == .zsuper) {
                try rt.defineEntry(sclass.get(), id, .zsuper, .public);
            } else {
                try rt.defineEntry(sclass.get(), id, .{ .existing = .{ .def = found_entry.cast(RMethod).def, .module_alias = found_entry.cast(RMethod).module_alias } }, .public);
            }
        }

        if (args.len == 1) return args[0];

        const arr = scope.holdRef(try RArray.init(rt, args.len, rt.cArray));
        for (args) |a| try arr.get().cast(RArray).push(rt, a);
        return arr.get();
    }

    fn isConstName(name: []const u8, enc: encoding.Enc) bool {
        if (name.len == 0) return false;
        if (enc == .utf_8 and !std.unicode.utf8ValidateSlice(name)) return false;
        if (std.ascii.isAscii(name[0])) {
            if (!std.ascii.isUpper(name[0])) return false;
        } else {
            if (enc != .utf_8) return false;
            const code = encoding.onig.mbcToCode(name, .utf_8) catch return false;
            if (!encoding.onig.isConstStart(code)) return false;
        }
        for (name) |ch| {
            if (std.ascii.isAscii(ch) and !std.ascii.isAlphanumeric(ch) and ch != '_') return false;
        }
        return true;
    }

    fn constOwnerOf(owner: Value, id: SymbolId) ?Value {
        const own = owner.resolveIClass();
        if (own.cast(RClass).constDefined(id)) return own;

        // `.super`, not `superclassOf`: that one skips iclasses, which would walk
        // straight past every module `owner` includes. `scopedConstGet` walks it
        // this way.
        var klass = owner.cast(RClass).getSuper();
        while (klass.isHeapObject()) : (klass = klass.cast(RClass).getSuper()) {
            const node = klass.resolveIClass();
            if (node.cast(RClass).constDefined(id)) return node;
        }
        return null;
    }

    const ConstReach = enum {
        here,
        ancestry_or_object,
        ancestry_below_object,
    };

    fn constNodeFor(rt: *Runtime, mod: Value, id: SymbolId, reach: ConstReach) ?Value {
        switch (reach) {
            .here => {
                const own = mod.resolveIClass();
                return if (own.cast(RClass).constDefined(id)) own else null;
            },
            .ancestry_or_object => {
                if (constOwnerOf(mod, id)) |node| return node;
                return if (mod.isModule()) constOwnerOf(rt.cObject, id) else null;
            },
            .ancestry_below_object => {
                const node = constOwnerOf(mod, id) orelse return null;
                if (node == rt.cObject and mod != rt.cObject) return null;
                return node;
            },
        }
    }

    fn wrongConstName(rt: *Runtime, name: []const u8) Error {
        return rt.raisef(rt.eNameError, "wrong constant name {s}", .{name});
    }

    /// Splits a path like `A::B` or `::A::B` into its names.
    const ConstPath = struct {
        str: handle.Local(RString),
        pos: usize = 0,

        const Segment = struct {
            /// Points into the path, so it goes stale once anything allocates.
            name: []const u8,
            /// The first name of a relative path, searched for as a bare constant is.
            bare: bool,
            last: bool,
        };

        fn init(rt: *Runtime, str: handle.Local(RString)) Error!ConstPath {
            if (str.ptr().slice().len == 0) return wrongConstName(rt, "");
            return .{ .str = str, .pos = if (isAbsolute(str)) 2 else 0 };
        }

        /// The bound is CRuby's: there has to be a name after the separator.
        fn isAbsolute(str: handle.Local(RString)) bool {
            const bytes = str.ptr().slice();
            return bytes.len > 2 and std.mem.startsWith(u8, bytes, "::");
        }

        /// Raises when the separators are malformed. The name itself isn't checked.
        fn next(self: *ConstPath, rt: *Runtime) Error!Segment {
            const bytes = self.str.ptr().slice();
            const start = self.pos;
            const end = std.mem.indexOfScalarPos(u8, bytes, start, ':') orelse bytes.len;
            if (end == start) return wrongConstName(rt, bytes);
            const last = end == bytes.len;
            if (!last and (end + 2 >= bytes.len or bytes[end + 1] != ':')) return wrongConstName(rt, bytes);
            self.pos = if (last) end else end + 2;
            return .{ .name = bytes[start..end], .bare = start == 0, .last = last };
        }
    };

    fn modConstDefined(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        if (args.len < 1 or args.len > 2) {
            return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 1..2)", .{args.len});
        }
        std.debug.assert(recv.isClass() or recv.isModule());

        const inherit = args.len < 2 or args[1].isTruthy();

        const scope = rt.newScope();
        defer scope.release();
        // Held because the walk dereferences both on every iteration.
        var mod = scope.holdRef(recv);

        if (args[0].isSymbol()) {
            const id = args[0].toSymbolId();
            const name = rt.shared.symbols.nameOf(id);
            if (!isConstName(name, rt.symbolEncoding(id))) return wrongConstName(rt, name);
            const reach: ConstReach = if (inherit) .ancestry_or_object else .here;
            return Value.fromBool(constNodeFor(rt, mod.get(), id, reach) != null);
        }
        if (!args[0].isString()) {
            return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(args[0])});
        }
        const str = scope.hold(RString, args[0]);
        var path = try ConstPath.init(rt, str);
        if (ConstPath.isAbsolute(str)) mod.set(rt.cObject);

        while (true) {
            const seg = try path.next(rt);
            if (!isConstName(seg.name, str.get().encodingIndex())) return wrongConstName(rt, seg.name);
            const id = rt.isInterned(seg.name) orelse return Value.qfalse;

            // A name under a `::` is scoped, and so does not see `Object`.
            const reach: ConstReach = if (!inherit) .here else if (seg.bare) .ancestry_or_object else .ancestry_below_object;
            const node = constNodeFor(rt, mod.get(), id, reach) orelse return Value.qfalse;
            if (seg.last) return Value.qtrue;

            // A pending autoload in the middle of a path has to load to be walked.
            const held_node = scope.holdRef(node);
            if (held_node.get().cast(RClass).isAutoload(id)) _ = try rt.autoloadConst(held_node.get(), id);
            mod.set(held_node.get().cast(RClass).constGet(id) orelse return Value.qfalse);
            if (!mod.get().isClass() and !mod.get().isModule()) {
                return rt.raisef(rt.eTypeError, "{s} does not refer to class/module", .{str.ptr().slice()});
            }
        }
    }

    /// One step of `const_get`: `id` in `mod` as far as `reach` allows, running an
    /// autoload on the way and asking `const_missing` when it isn't there.
    fn constGetIn(rt: *Runtime, mod_in: Value, id: SymbolId, reach: ConstReach) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const mod = scope.holdRef(mod_in);
        while (true) {
            const node = scope.holdRef(constNodeFor(rt, mod.get(), id, reach) orelse break);
            const entry = node.get().cast(RClass).constLookupEntry(id) orelse break;
            if (entry.value == Value.absent) {
                if (!try rt.autoloadConst(node.get(), id)) break;
                continue;
            }
            const val = scope.holdRef(try rt.checkConstRead(node.get(), id, entry.value));
            if (entry.deprecated) try rt.warnDeprecatedConst(node.get(), id, null);
            return val.get();
        }
        const missing = try rt.intern("const_missing");
        return rt.funcall(mod.get(), missing, &.{Value.fromSymbolId(id)});
    }

    fn modConstGet(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        if (args.len < 1 or args.len > 2) {
            return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 1..2)", .{args.len});
        }
        const inherit = args.len < 2 or args[1].isTruthy();

        const scope = rt.newScope();
        defer scope.release();
        var mod = scope.holdRef(recv);

        if (args[0].isSymbol()) {
            const id = args[0].toSymbolId();
            if (!isConstName(rt.shared.symbols.nameOf(id), rt.symbolEncoding(id))) return wrongConstName(rt, rt.shared.symbols.nameOf(id));
            return constGetIn(rt, mod.get(), id, if (inherit) .ancestry_or_object else .here);
        }
        if (!args[0].isString()) {
            return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(args[0])});
        }
        const str = scope.hold(RString, args[0]);
        var path = try ConstPath.init(rt, str);
        if (ConstPath.isAbsolute(str)) mod.set(rt.cObject);

        while (true) {
            const seg = try path.next(rt);
            if (!mod.get().isClass() and !mod.get().isModule()) {
                return rt.raisef(rt.eTypeError, "{s} does not refer to class/module", .{str.ptr().slice()});
            }
            if (!isConstName(seg.name, str.get().encodingIndex())) return wrongConstName(rt, seg.name);
            const id = try rt.intern(seg.name);

            const reach: ConstReach = if (!inherit) .here else if (seg.bare) .ancestry_or_object else .ancestry_below_object;
            mod.set(try constGetIn(rt, mod.get(), id, reach));
            if (seg.last) return mod.get();
        }
    }

    /// `Module#const_source_location`. As in CRuby, only the first name of a path is
    /// looked up in the ancestors.
    fn modConstSourceLocation(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        if (args.len < 1 or args.len > 2) {
            return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 1..2)", .{args.len});
        }
        var reach: ConstReach = if (args.len < 2 or args[1].isTruthy()) .ancestry_or_object else .here;

        const scope = rt.newScope();
        defer scope.release();
        var mod = scope.holdRef(recv);

        if (args[0].isSymbol()) {
            const id = args[0].toSymbolId();
            const name = rt.shared.symbols.nameOf(id);
            if (!isConstName(name, rt.symbolEncoding(id))) return wrongConstName(rt, name);
            return constLocationIn(rt, mod.get(), id, reach);
        }
        const str = scope.hold(RString, try encoding.REncoding.coerceToStr(rt, args[0]));
        var path = try ConstPath.init(rt, str);
        if (ConstPath.isAbsolute(str)) mod.set(rt.cObject);

        while (true) {
            const seg = try path.next(rt);
            if (!isConstName(seg.name, str.get().encodingIndex())) return wrongConstName(rt, seg.name);
            const id = rt.isInterned(seg.name) orelse return Value.qnil;
            if (seg.last) return constLocationIn(rt, mod.get(), id, reach);

            mod.set(try constGetIn(rt, mod.get(), id, reach));
            if (!mod.get().isClass() and !mod.get().isModule()) {
                return rt.raisef(rt.eTypeError, "{s} does not refer to class/module", .{str.ptr().slice()});
            }
            reach = .here;
        }
    }

    /// `[path, line]`, empty when the constant has no Ruby location, nil without one.
    fn constLocationIn(rt: *Runtime, mod: Value, id: SymbolId, reach: ConstReach) Error!Value {
        const node = constNodeFor(rt, mod, id, reach) orelse return Value.qnil;
        const loc = node.cast(RClass).constLocation(id);
        const scope = rt.newScope();
        defer scope.release();
        const out = scope.hold(RArray, try RArray.init(rt, 2, rt.cArray));
        if (loc) |l| {
            const path = try rt.newFrozenString(rt.id2name(l.path));
            out.ptr().pushPresized(rt.heap, path);
            out.ptr().pushPresized(rt.heap, Value.fromInt(l.line));
        }
        return out.get();
    }

    fn constNameArg(rt: *Runtime, v: Value, comptime fmt: []const u8) Error!SymbolId {
        if (v.isSymbol()) {
            const id = v.toSymbolId();
            const str = rt.shared.symbols.nameOf(id);
            if (!isConstName(str, rt.symbolEncoding(id))) return rt.raisef(rt.eNameError, fmt, .{str});
            return id;
        }
        const scope = rt.newScope();
        defer scope.release();
        const s = scope.holdRef(v);
        if (!s.get().isString()) {
            const id_to_str = try rt.intern("to_str");
            if (try object.RObject.checkRespondTo(rt, s.get(), Value.fromSymbolId(id_to_str))) {
                const res = try rt.dispatch(id_to_str, s.get(), &.{});
                if (!res.isString()) {
                    const obj_cls = rt.nameOfClassOf(s.get());
                    return rt.raisef(rt.eTypeError, "can't convert {s} into String ({s}#to_str gives {s})", .{ obj_cls, obj_cls, rt.nameOfClassOf(res) });
                }
                s.set(res);
            } else {
                return rt.raisef(rt.eTypeError, "{s} is not a symbol nor a string", .{rt.nameOfClassOf(s.get())});
            }
        }
        const bytes = s.get().cast(RString).slice();
        const enc = s.get().encodingIndex();
        if (!isConstName(bytes, enc)) return rt.raisef(rt.eNameError, fmt, .{bytes});
        return rt.internDynamicWithEncoding(bytes, enc);
    }

    fn modConstSet(rt: *Runtime, recv: Value, name: Value, value: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        // Held across the intern, which can allocate.
        const mod = scope.holdRef(recv);
        const val = scope.holdRef(value);
        const id = try constNameArg(rt, name, "wrong constant name {s}");
        try rt.constAssign(mod.get(), id, val.get(), null, .call);
        return val.get();
    }

    fn cvarId(rt: *Runtime, arg: Value) Error!SymbolId {
        const id = try rt.nameArgToId(arg);
        if (id.kind() != .class) {
            return rt.raisef(rt.eNameError, "'{s}' is not allowed as a class variable name", .{rt.id2name(id)});
        }
        return id;
    }

    /// The class goes complex rather than leaving its shape, as `remove_instance_variable` does.
    fn modRemoveClassVariable(rt: *Runtime, recv: Value, name: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const mod = scope.holdRef(recv);
        const id = try rt.nameArgToId(name);
        if (id.kind() != .class) return rt.raisef(rt.eNameError, "wrong class variable name {s}", .{rt.id2name(id)});
        if (mod.get().isFrozen()) return rt.raiseFrozen(mod.get());
        if (!mod.get().ivarDefined(rt, id)) {
            var buf: [128]u8 = undefined;
            const path = mod.get().cast(RClass).class2name(&buf);
            if (mod.get().cvarDefined(rt, id)) return rt.raisef(rt.eNameError, "cannot remove {s} for {s}", .{ rt.id2name(id), path });
            return rt.raisef(rt.eNameError, "class variable {s} not defined for {s}", .{ rt.id2name(id), path });
        }
        try rt.checkCvarOwner(mod.get(), id);
        const val = scope.holdRef(mod.get().readIvarInternal(rt, id));
        if (!mod.get().header().shape().complex) try mod.get().header().goComplex(rt);
        _ = mod.get().header().complexTable().remove(rt.heap, id);
        return val.get();
    }

    fn modClassVariableGet(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        if (args.len != 1) return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 1)", .{args.len});
        std.debug.assert(recv.isClass() or recv.isModule());
        const id = try cvarId(rt, args[0]);
        return recv.cvarGet(rt, id);
    }

    fn modClassVariableSet(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        if (args.len != 2) return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 2)", .{args.len});
        std.debug.assert(recv.isClass() or recv.isModule());
        const id = try cvarId(rt, args[0]);
        try recv.cvarSet(rt, id, args[1]);
        return args[1];
    }

    fn modClassVariableDefined(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        if (args.len != 1) return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 1)", .{args.len});
        std.debug.assert(recv.isClass() or recv.isModule());
        const id = try cvarId(rt, args[0]);
        return Value.fromBool(recv.cvarDefined(rt, id));
    }

    pub fn initialize(rt: *Runtime) !void {
        try rt.defineFrozenMethod(rt.cClass, "allocate", classAllocate);
        // `Module` and its subclasses don't answer to it, but `Class` does.
        try rt.undefMethod(try rt.singletonClassOf(rt.cModule), try rt.intern("allocate"));
        try rt.defineSingletonFrozenMethod(rt.cClass, "allocate", classAllocate);
        try rt.defineFrozenMethod(rt.cModule, "const_defined?", modConstDefined);
        try rt.defineFrozenMethod(rt.cModule, "const_set", modConstSet);
        try rt.defineFrozenMethod(rt.cModule, "const_source_location", modConstSourceLocation);
        try rt.defineFrozenMethod(rt.cModule, "const_get", modConstGet);
        try rt.defineFrozenMethod(rt.cModule, "include", modInclude);
        try rt.defineFrozenMethod(rt.cModule, "include?", modIncludeP);
        try rt.definePrivateFrozenMethod(rt.cModule, "append_features", modAppendFeatures);
        try rt.definePrivateFrozenMethod(rt.cModule, "included", modIncluded);
        try rt.defineSingletonMethod(rt.cModule, "nesting", modNesting);
        // Final so the compiler can fold `::String === x` into a type test.
        try rt.defineFinalMethod(rt.cModule, "===", modEqq);
        try rt.defineFrozenMethod(rt.cModule, "name", modName);
        try rt.defineFrozenMethod(rt.cModule, "set_temporary_name", modSetTemporaryName);
        try rt.defineFrozenMethod(rt.cModule, "ancestors", modAncestors);
        try rt.defineFrozenMethod(rt.cModule, "constants", modConstants);
        try rt.definePrivateFrozenMethod(rt.cModule, "remove_const", modRemoveConst);
        try rt.defineFrozenMethod(rt.cModule, "instance_methods", modInstanceMethods);
        try rt.defineFrozenMethod(rt.cModule, "private_instance_methods", modPrivateInstanceMethods);
        try rt.defineFrozenMethod(rt.cModule, "public_instance_methods", modPublicInstanceMethods);
        try rt.defineFrozenMethod(rt.cModule, "protected_instance_methods", modProtectedInstanceMethods);
        try rt.defineFrozenMethod(rt.cModule, "method_defined?", modMethodDefined);
        try rt.defineFrozenMethod(rt.cModule, "public_method_defined?", modPublicMethodDefined);
        try rt.defineFrozenMethod(rt.cModule, "private_method_defined?", modPrivateMethodDefined);
        try rt.defineFrozenMethod(rt.cModule, "protected_method_defined?", modProtectedMethodDefined);
        try rt.defineFrozenMethod(rt.cModule, "to_s", modToS);
        try rt.defineFrozenMethod(rt.cModule, "inspect", modToS);
        try rt.defineFrozenMethod(rt.cModule, "attr_reader", modAttrReader);
        try rt.defineFrozenMethod(rt.cModule, "attr_writer", modAttrWriter);
        try rt.defineFrozenMethod(rt.cModule, "attr_accessor", modAttrAccessor);
        try rt.defineFrozenMethod(rt.cModule, "alias_method", modAliasMethod);
        try rt.defineFrozenMethod(rt.cModule, "undef_method", modUndefMethod);
        try rt.defineFrozenMethod(rt.cModule, "remove_method", modRemoveMethod);
        try rt.defineFrozenMethod(rt.cModule, "const_missing", modConstMissing);
        try rt.defineFrozenMethod(rt.cModule, "private", modPrivate);
        try rt.defineFrozenMethod(rt.cModule, "public", modPublic);
        try rt.defineFrozenMethod(rt.cModule, "protected", modProtected);
        try rt.defineFrozenMethod(rt.cModule, "private_class_method", modPrivateClassMethod);
        try rt.defineFrozenMethod(rt.cModule, "public_class_method", modPublicClassMethod);
        try rt.defineFrozenMethod(rt.cModule, "private_constant", modPrivateConstant);
        try rt.defineFrozenMethod(rt.cModule, "public_constant", modPublicConstant);
        try rt.defineFrozenMethod(rt.cModule, "class_variable_get", modClassVariableGet);
        try rt.defineFrozenMethod(rt.cModule, "class_variable_set", modClassVariableSet);
        try rt.defineFrozenMethod(rt.cModule, "class_variable_defined?", modClassVariableDefined);
        try rt.defineFrozenMethod(rt.cModule, "remove_class_variable", modRemoveClassVariable);
        try rt.definePrivateFrozenMethod(rt.cModule, "module_function", modModuleFunction);
    }
};

const testing = std.testing;
const Process = @import("process.zig").Process;

pub fn expectAncestry(expected: []const []const u8, got: Value) !void {
    const arr = got.cast(RArray);
    try testing.expectEqual(expected.len, arr.len());
    for (expected, 0..) |want, i| {
        var buf: [128]u8 = undefined;
        try testing.expectEqualStrings(want, (try arr.get(@intCast(i))).cast(RClass).class2name(&buf));
    }
}

test "autoload loads its file on first reference, including from a class body" {
    const mem = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", mem);
    defer mem.free(root);

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const src = try std.fmt.allocPrint(mem,
        \\File.write("{0s}/a.rb", "class AutoA; def self.ok; :ok; end; end")
        \\File.write("{0s}/empty.rb", "")
        \\autoload :AutoA, "{0s}/a.rb"
        \\autoload :AutoEmpty, "{0s}/empty.rb"
        \\autoload :AutoMissing, "{0s}/missing.rb"
        \\module AutoM
        \\  autoload :C, "{0s}/empty.rb"
        \\  class C; end
        \\end
        \\out = []
        \\out << Object.autoload?(:AutoA)
        \\out << AutoA.ok
        \\out << Object.autoload?(:AutoA)
        \\out << (begin; AutoEmpty; rescue NameError; :name_error; end)
        \\out << (begin; AutoMissing; rescue LoadError; :load_error; end)
        \\out << AutoM::C.name
        \\out.inspect
    , .{root});
    defer mem.free(src);
    const want = try std.fmt.allocPrint(mem, "[\"{s}/a.rb\", :ok, nil, :name_error, :load_error, \"AutoM::C\"]", .{root});
    defer mem.free(want);

    try testing.expectEqualStrings(want, (try vm.evalString(mem, src)).cast(RString).slice());
}

test "a thread that hits an autoload mid-load waits for it, even after the file referenced the constant" {
    const mem = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", mem);
    defer mem.free(root);

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const src = try std.fmt.allocPrint(mem,
        \\File.write("{0s}/race.rb", "begin; AutoRace; rescue NameError; end\nThread.pass\nclass AutoRace; def self.ok; :ok; end; end\n")
        \\autoload :AutoRace, "{0s}/race.rb"
        \\t = Thread.new {{ begin; AutoRace.ok; rescue NameError; :name_error; end }}
        \\[AutoRace.ok, t.value].inspect
    , .{root});
    defer mem.free(src);

    try testing.expectEqualStrings("[:ok, :ok]", (try vm.evalString(mem, src)).cast(RString).slice());
}

test "const_defined? walks the ancestry, and inherit: false stops at the receiver" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ class C; X = 1; end
        \\ class D < C; end
        \\ module N; Y = 2; end
        \\ class E; include N; end
        \\ [C.const_defined?(:X), D.const_defined?(:X), D.const_defined?(:X, false),
        \\  C.const_defined?(:X, false), E.const_defined?(:Y), C.const_defined?(:Nope)]
    )).cast(RArray);

    try testing.expectEqual(Value.qtrue, try out.get(0));
    // Inherited through the superclass, and not seen once the walk is switched off.
    try testing.expectEqual(Value.qtrue, try out.get(1));
    try testing.expectEqual(Value.qfalse, try out.get(2));
    try testing.expectEqual(Value.qtrue, try out.get(3));
    // Through an included module, which the walk reaches by way of its iclass.
    try testing.expectEqual(Value.qtrue, try out.get(4));
    try testing.expectEqual(Value.qfalse, try out.get(5));
}

test "const_defined? sees Object's constants from a class but not through a scope" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ class C; X = 1; end
        \\ module M; end
        \\ [String.const_defined?(:Integer), M.const_defined?(:Integer),
        \\  M.const_defined?(:Integer, false), Object.const_defined?("C::Integer")]
    )).cast(RArray);

    // A class reaches Object up its superclass chain; a module has no superclass at
    // all, so the top-level fallback is what answers for it.
    try testing.expectEqual(Value.qtrue, try out.get(0));
    try testing.expectEqual(Value.qtrue, try out.get(1));
    try testing.expectEqual(Value.qfalse, try out.get(2));
    // But a scoped path does not fall back: `C::Integer` is not a thing.
    try testing.expectEqual(Value.qfalse, try out.get(3));
}

test "const_defined? takes a path, and an absolute one restarts at Object" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ class C; X = 1; end
        \\ [Object.const_defined?("C::X"), Object.const_defined?("C::Nope"),
        \\  Object.const_defined?("::C"), C.const_defined?("::C"),
        \\  Object.const_defined?("Nope::C")]
    )).cast(RArray);

    try testing.expectEqual(Value.qtrue, try out.get(0));
    try testing.expectEqual(Value.qfalse, try out.get(1));
    try testing.expectEqual(Value.qtrue, try out.get(2));
    try testing.expectEqual(Value.qtrue, try out.get(3));
    // A missing segment is a false, not a raise: only the *name* has to be well formed.
    try testing.expectEqual(Value.qfalse, try out.get(4));
}

test "const_defined? does not intern the name it was asked about" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Warm first: the very first call interns whatever the compiler needs.
    _ = try vm.evalString(mem, "Object.const_defined?(\"Warm\")");

    const before = vm.runtime().shared.symbols.count();
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "Object.const_defined?(\"NeverSeen\")"));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "Object.const_defined?(\"AlsoNeverSeen::Deeper\")"));
    try testing.expectEqual(before, vm.runtime().shared.symbols.count());
}

test "const_defined? refuses a name that could not be a constant" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ class C; X = 1; end
        \\ def msg
        \\   yield
        \\   "no raise"
        \\ rescue NameError, TypeError, ArgumentError => e
        \\   "#{e.class}: #{e.message}"
        \\ end
        \\ [msg { Object.const_defined?(:foo) },
        \\  msg { Object.const_defined?("C::") },
        \\  msg { Object.const_defined?("C:X") },
        \\  msg { Object.const_defined?(123) },
        \\  msg { Object.const_defined?("C::X::Y") },
        \\  msg { Object.const_defined? }]
    )).cast(RArray);

    try testing.expectEqualStrings("NameError: wrong constant name foo", (try out.get(0)).cast(RString).slice());
    // A trailing or single colon leaves a segment that cannot be a name.
    try testing.expectEqualStrings("NameError: wrong constant name C::", (try out.get(1)).cast(RString).slice());
    try testing.expectEqualStrings("NameError: wrong constant name C:X", (try out.get(2)).cast(RString).slice());
    try testing.expectEqualStrings("TypeError: no implicit conversion of Integer into String", (try out.get(3)).cast(RString).slice());
    // `C::X` resolves, but it is an Integer, so there is nothing to scope into.
    try testing.expectEqualStrings("TypeError: C::X::Y does not refer to class/module", (try out.get(4)).cast(RString).slice());
    try testing.expectEqualStrings("ArgumentError: wrong number of arguments (given 0, expected 1..2)", (try out.get(5)).cast(RString).slice());
}

test "Module#ancestors lists the lookup chain in order" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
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
    const vm = try Process.init(mem);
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

test "attr_reader defines a method that reads the slot" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // An unset slot reads nil, the same answer `@z` would give in a method body.
    const out = (try vm.evalString(mem,
        \\ class Point
        \\   def initialize(x, y)
        \\     @x = x
        \\     @y = y
        \\   end
        \\   attr_reader :x, :y
        \\   attr_reader "z"
        \\ end
        \\ p = Point.new(3, 4)
        \\ [p.x, p.y, p.z, p.method(:x).call, p.method(:x).arity, p.send(:y)]
    )).cast(RArray);

    try testing.expectEqual(Value.fromInt(3), try out.get(0));
    try testing.expectEqual(Value.fromInt(4), try out.get(1));
    try testing.expectEqual(Value.qnil, try out.get(2));
    // The re-entrant path answers the same slot as the call opcode's.
    try testing.expectEqual(Value.fromInt(3), try out.get(3));
    try testing.expectEqual(Value.fromInt(0), try out.get(4));
    try testing.expectEqual(Value.fromInt(4), try out.get(5));
}

test "an attr_reader is an ordinary entry in the method table" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Nothing about the kind changes lookup: a subclass, a singleton and a later
    // `def` all override it the way they override any other method.
    const out = (try vm.evalString(mem,
        \\ class Base
        \\   def initialize; @v = 1; end
        \\   attr_reader :v
        \\ end
        \\ class Sub < Base
        \\   def v; 2; end
        \\ end
        \\ one = Base.new
        \\ def one.v; 3; end
        \\ [Base.new.v, Sub.new.v, one.v]
    )).cast(RArray);

    try testing.expectEqual(Value.fromInt(1), try out.get(0));
    try testing.expectEqual(Value.fromInt(2), try out.get(1));
    try testing.expectEqual(Value.fromInt(3), try out.get(2));
}

test "attr_reader answers the names it defined, and refuses what it cannot" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ class C
        \\   $names = attr_reader(:a, :b)
        \\ end
        \\ arity = begin
        \\   C.new.a(1)
        \\ rescue ArgumentError => e
        \\   e.message
        \\ end
        \\ bad = begin
        \\   C.attr_reader(:"a b")
        \\ rescue NameError => e
        \\   e.message
        \\ end
        \\ class F; end
        \\ F.freeze
        \\ frozen = begin
        \\   F.attr_reader(:q)
        \\ rescue FrozenError => e
        \\   e.message
        \\ end
        \\ [$names, arity, bad, frozen]
    )).cast(RArray);

    const names = (try out.get(0)).cast(RArray);
    try testing.expectEqual(2, names.len());
    try testing.expectEqualStrings("a", vm.id2name((try names.get(0)).toSymbolId()));
    try testing.expectEqualStrings("b", vm.id2name((try names.get(1)).toSymbolId()));
    try testing.expectEqualStrings("wrong number of arguments (given 1, expected 0)", (try out.get(1)).cast(RString).slice());
    try testing.expectEqualStrings("invalid attribute name 'a b'", (try out.get(2)).cast(RString).slice());
    try testing.expectEqualStrings("can't modify frozen Class: F", (try out.get(3)).cast(RString).slice());
}

test "attr_writer defines a method that writes the slot" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `p.x = 3` is the call opcode's path, `send` and `method(...).call` the
    // re-entrant one. All three answer the value written, as Ruby's setters do.
    const out = (try vm.evalString(mem,
        \\ class Point
        \\   attr_writer :x
        \\   attr_writer "y"
        \\   attr_reader :x, :y
        \\ end
        \\ p = Point.new
        \\ a = (p.x = 3)
        \\ b = p.send(:y=, 4)
        \\ c = p.method(:x=).call(5)
        \\ [a, b, c, p.x, p.y, p.method(:x=).arity]
    )).cast(RArray);

    try testing.expectEqual(Value.fromInt(3), try out.get(0));
    try testing.expectEqual(Value.fromInt(4), try out.get(1));
    try testing.expectEqual(Value.fromInt(5), try out.get(2));
    try testing.expectEqual(Value.fromInt(5), try out.get(3));
    try testing.expectEqual(Value.fromInt(4), try out.get(4));
    try testing.expectEqual(Value.fromInt(1), try out.get(5));
}

test "a write through attr_accessor survives the collections it causes" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Each iteration allocates a receiver, a String and an Array, and the writes
    // transition the receiver's shape. Nothing here holds the receiver or the value
    // across `writeIvar`, so a moved object would show up as a wrong sum.
    const out = try vm.evalString(mem,
        \\ class C
        \\   attr_accessor :a, :b
        \\ end
        \\ sum = 0
        \\ i = 0
        \\ while i < 5000
        \\   o = C.new
        \\   o.a = "str#{i}"
        \\   o.b = [i, i + 1]
        \\   sum += o.b[1] if o.a == "str#{i}"
        \\   i += 1
        \\ end
        \\ sum
    );

    try testing.expectEqual(Value.fromInt(12502500), out);
}

test "a frozen receiver raises from the call site, with no setter frame" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `.ivar_set` pushes no frame, so the raise has to reach the caller's handler
    // directly — which is also where CRuby's backtrace starts for an `attr_writer`.
    const out = (try vm.evalString(mem,
        \\ class C
        \\   attr_accessor :x
        \\ end
        \\ o = C.new
        \\ o.x = 1
        \\ o.freeze
        \\ msg = begin
        \\   o.x = 2
        \\ rescue FrozenError => e
        \\   /\Acan't modify frozen C: #<C:0x[0-9a-f]{16}>\z/.match?(e.message) && e.receiver.equal?(o)
        \\ end
        \\ [msg, o.x]
    )).cast(RArray);

    try testing.expectEqual(Value.qtrue, try out.get(0));
    try testing.expectEqual(Value.fromInt(1), try out.get(1));
}

test "attr_writer and attr_accessor answer the names they defined" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ class C
        \\   $w = attr_writer(:a)
        \\   $rw = attr_accessor(:b, :c)
        \\ end
        \\ arity = begin
        \\   C.new.send(:a=, 1, 2)
        \\ rescue ArgumentError => e
        \\   e.message
        \\ end
        \\ bad = begin
        \\   C.attr_accessor(:"a b")
        \\ rescue NameError => e
        \\   e.message
        \\ end
        \\ [$w, $rw, arity, bad]
    )).cast(RArray);

    // A reader comes before its writer, one pair per name given.
    const w = (try out.get(0)).cast(RArray);
    try testing.expectEqual(1, w.len());
    try testing.expectEqualStrings("a=", vm.id2name((try w.get(0)).toSymbolId()));

    const rw = (try out.get(1)).cast(RArray);
    try testing.expectEqual(4, rw.len());
    try testing.expectEqualStrings("b", vm.id2name((try rw.get(0)).toSymbolId()));
    try testing.expectEqualStrings("b=", vm.id2name((try rw.get(1)).toSymbolId()));
    try testing.expectEqualStrings("c", vm.id2name((try rw.get(2)).toSymbolId()));
    try testing.expectEqualStrings("c=", vm.id2name((try rw.get(3)).toSymbolId()));

    try testing.expectEqualStrings("wrong number of arguments (given 2, expected 1)", (try out.get(2)).cast(RString).slice());
    try testing.expectEqualStrings("invalid attribute name 'a b'", (try out.get(3)).cast(RString).slice());
}

test "alias_method copies the definition it finds, and answers the new name" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The keyword's target is the cref; this form's is the receiver, so the cases
    // that matter are the ones where those differ: an explicit receiver, a singleton
    // class, and a name that is only a value at run time.
    const out = (try vm.evalString(mem,
        \\ class A
        \\   def foo; :foo; end
        \\   $answer = alias_method(:bar, :foo)
        \\   def foo; :redefined; end
        \\ end
        \\ class B; def a; :a; end; end
        \\ B.alias_method("s", "a")
        \\ module M
        \\   def self.run; :run; end
        \\   class << self
        \\     alias_method :ips, :run
        \\   end
        \\ end
        \\ class T
        \\   def a; :a; end
        \\   ["x", "y"].each { |n| alias_method n, :a }
        \\ end
        \\ [$answer, A.new.bar, A.new.foo, B.new.s, M.ips, T.new.x, T.new.y]
    )).cast(RArray);

    try testing.expectEqualStrings("bar", vm.id2name((try out.get(0)).toSymbolId()));
    // A snapshot, not a forward: `foo` was redefined after the alias was taken.
    try testing.expectEqualStrings("foo", vm.id2name((try out.get(1)).toSymbolId()));
    try testing.expectEqualStrings("redefined", vm.id2name((try out.get(2)).toSymbolId()));
    try testing.expectEqualStrings("a", vm.id2name((try out.get(3)).toSymbolId()));
    try testing.expectEqualStrings("run", vm.id2name((try out.get(4)).toSymbolId()));
    try testing.expectEqualStrings("a", vm.id2name((try out.get(5)).toSymbolId()));
    try testing.expectEqualStrings("a", vm.id2name((try out.get(6)).toSymbolId()));
}

test "alias_method keeps the original's visibility, owner and place in the chain" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ class D
        \\   def priv; :priv; end
        \\   private :priv
        \\   alias_method :m_priv, :priv
        \\   def reach; m_priv; end
        \\ end
        \\ blocked = begin
        \\   D.new.m_priv
        \\ rescue NoMethodError => e
        \\   e.message
        \\ end
        \\ class P; def a; :p; end; end
        \\ class Q < P; alias_method :b, :a; end
        \\ untouched = begin
        \\   P.new.b
        \\ rescue NoMethodError => e
        \\   e.message
        \\ end
        \\ class R; def a; 1; end; end
        \\ class S < R
        \\   def a; super + 10; end
        \\   alias_method :b, :a
        \\ end
        \\ [D.new.reach, blocked, Q.new.b, untouched, S.new.b]
    )).cast(RArray);

    try testing.expectEqualStrings("priv", vm.id2name((try out.get(0)).toSymbolId()));
    try testing.expectEqualStrings("private method 'm_priv' called for an instance of D", (try out.get(1)).cast(RString).slice());
    // The alias lands on the subclass alone, and `super` from it still finds `R#a`.
    try testing.expectEqualStrings("p", vm.id2name((try out.get(2)).toSymbolId()));
    try testing.expectEqualStrings("undefined method 'b' for an instance of P", (try out.get(3)).cast(RString).slice());
    try testing.expectEqual(Value.fromInt(11), try out.get(4));
}

test "alias_method refuses what it cannot alias" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ class F; end
        \\ missing = begin
        \\   F.alias_method(:x, :nope)
        \\ rescue NameError => e
        \\   e.message
        \\ end
        \\ bad_old = begin
        \\   F.alias_method(:x, 1)
        \\ rescue TypeError => e
        \\   e.message
        \\ end
        \\ arity = begin
        \\   F.alias_method(:x)
        \\ rescue ArgumentError => e
        \\   e.message
        \\ end
        \\ class G; def a; end; end
        \\ G.freeze
        \\ frozen = begin
        \\   G.alias_method(:b, :a)
        \\ rescue FrozenError => e
        \\   e.message
        \\ end
        \\ [missing, bad_old, arity, frozen]
    )).cast(RArray);

    try testing.expectEqualStrings("undefined method 'nope' for class 'F'", (try out.get(0)).cast(RString).slice());
    try testing.expectEqualStrings("Integer is not a symbol nor a string", (try out.get(1)).cast(RString).slice());
    try testing.expectEqualStrings("wrong number of arguments (given 1, expected 2)", (try out.get(2)).cast(RString).slice());
    try testing.expectEqualStrings("can't modify frozen Class: G", (try out.get(3)).cast(RString).slice());
}

test "cvars work" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ class F
        \\   @@foo = 123
        \\   def self.foo; @@foo; end
        \\ end
        \\ F.foo
    ));

    try testing.expectEqual(Value.fromInt(123), out);
}

test "cvars read from parent" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ class A
        \\   @@foo = 123
        \\ end
        \\ class B < A
        \\   def self.foo; @@foo; end
        \\ end
        \\ B.foo
    ));

    try testing.expectEqual(Value.fromInt(123), out);
}

test "cvars write updates parent" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ class A
        \\   @@foo = 123
        \\   def self.foo; @@foo; end
        \\ end
        \\ class B < A
        \\   def self.set_foo val
        \\     @@foo = val
        \\   end
        \\ end
        \\ B.set_foo 456
        \\ A.foo
    ));

    try testing.expectEqual(Value.fromInt(456), out);
}

test "cvars with included module" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ module M
        \\   @@foo = 42
        \\   def self.foo; @@foo; end
        \\ end
        \\ class C
        \\   include M
        \\   def self.foo; @@foo; end
        \\   def self.set_foo val
        \\     @@foo = val
        \\   end
        \\ end
        \\ C.set_foo 99
        \\ [C.foo, M.foo]
    )).cast(RArray);

    try testing.expectEqual(Value.fromInt(99), try out.get(0));
    try testing.expectEqual(Value.fromInt(99), try out.get(1));
}

test "uninitialized cvar raises NameError" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ class X
        \\   def self.foo; @@uninit; end
        \\ end
        \\ begin
        \\   X.foo
        \\ rescue NameError => e
        \\   e.message
        \\ end
    )).cast(RString);

    try testing.expectEqualStrings("uninitialized class variable @@uninit in X", out.slice());
}

test "cvar overtaken raises RuntimeError" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ class Parent; end
        \\ class Child < Parent
        \\   @@foo = 1
        \\   def self.foo; @@foo; end
        \\ end
        \\ class Parent
        \\   @@foo = 2
        \\ end
        \\ begin
        \\   Child.foo
        \\ rescue RuntimeError => e
        \\   e.message
        \\ end
    )).cast(RString);

    try testing.expectEqualStrings("class variable @@foo of Child is overtaken by Parent", out.slice());
}

test "defined cvar" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ class D
        \\   @@foo = 1
        \\   def self.check
        \\     [defined?(@@foo), defined?(@@bar)]
        \\   end
        \\ end
        \\ D.check
    )).cast(RArray);

    try testing.expectEqualStrings("class variable", (try out.get(0)).cast(RString).slice());
    try testing.expectEqual(Value.qnil, try out.get(1));
}

test "cvar operator and or write" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ class Op
        \\   @@count = 10
        \\   @@count += 5
        \\   @@cached ||= 20
        \\   @@cached ||= 30
        \\   def self.vals; [@@count, @@cached]; end
        \\ end
        \\ Op.vals
    )).cast(RArray);

    try testing.expectEqual(Value.fromInt(15), try out.get(0));
    try testing.expectEqual(Value.fromInt(20), try out.get(1));
}

test "class_variable_get and set methods" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ class C
        \\   class_variable_set :@@x, 99
        \\   [class_variable_defined?(:@@x), class_variable_get(:@@x), class_variable_defined?(:@@y)]
        \\ end
    )).cast(RArray);

    try testing.expectEqual(Value.qtrue, try out.get(0));
    try testing.expectEqual(Value.fromInt(99), try out.get(1));
    try testing.expectEqual(Value.qfalse, try out.get(2));
}

test "private_class_method and public_class_method" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ class C
        \\   def self.cm1; 10; end
        \\   def self.cm2; 20; end
        \\   def self.cm3; 30; end
        \\   def self.call_private; cm1 + cm2; end
        \\   private_class_method :cm1, "cm2"
        \\ end
        \\
        \\ r1 = begin; C.cm1; false; rescue NoMethodError; true; end
        \\ r2 = begin; C.cm2; false; rescue NoMethodError; true; end
        \\ r3 = C.cm3
        \\ r4 = C.call_private
        \\
        \\ C.public_class_method :cm1
        \\ r5 = C.cm1
        \\
        \\ C.private_class_method [:cm3]
        \\ r6 = begin; C.cm3; false; rescue NoMethodError; true; end
        \\
        \\ [r1, r2, r3, r4, r5, r6]
    )).cast(RArray);

    try testing.expectEqual(Value.qtrue, try out.get(0));
    try testing.expectEqual(Value.qtrue, try out.get(1));
    try testing.expectEqual(Value.fromInt(30), try out.get(2));
    try testing.expectEqual(Value.fromInt(30), try out.get(3));
    try testing.expectEqual(Value.fromInt(10), try out.get(4));
    try testing.expectEqual(Value.qtrue, try out.get(5));
}

test "module_function defines public singleton copy and makes instance method private" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ module M
        \\   def f1; 1; end
        \\   def f2; 2; end
        \\   module_function :f1
        \\   module_function
        \\   def f3; 3; end
        \\ end
        \\
        \\ class C
        \\   include M
        \\   def call_f1; f1; end
        \\   def call_f3; f3; end
        \\ end
        \\
        \\ r1 = M.f1
        \\ r2 = M.f3
        \\ r3 = begin; M.f2; false; rescue NoMethodError; true; end
        \\ r4 = C.new.call_f1
        \\ r5 = C.new.call_f3
        \\ r6 = begin; C.new.f1; false; rescue NoMethodError; true; end
        \\ r7 = begin; C.new.f3; false; rescue NoMethodError; true; end
        \\ r8 = begin; class Bad; module_function; end; false; rescue TypeError => e; e.message; end
        \\
        \\ [r1, r2, r3, r4, r5, r6, r7, r8]
    )).cast(RArray);

    try testing.expectEqual(Value.fromInt(1), try out.get(0));
    try testing.expectEqual(Value.fromInt(3), try out.get(1));
    try testing.expectEqual(Value.qtrue, try out.get(2));
    try testing.expectEqual(Value.fromInt(1), try out.get(3));
    try testing.expectEqual(Value.fromInt(3), try out.get(4));
    try testing.expectEqual(Value.qtrue, try out.get(5));
    try testing.expectEqual(Value.qtrue, try out.get(6));
    try testing.expectEqualStrings("module_function must be called for modules", (try out.get(7)).cast(RString).slice());
}

test "private_constant and public_constant" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ module M
        \\   FOO = 10
        \\   BAR = 20
        \\   class Inner
        \\     VAL = 1
        \\   end
        \\   private_constant :FOO, "BAR", :Inner
        \\   def self.lexical_foo; FOO; end
        \\   def self.lexical_defined; defined?(FOO); end
        \\ end
        \\
        \\ class Sub
        \\   include M
        \\   def self.inherited_foo; FOO; end
        \\ end
        \\
        \\ r1 = M.lexical_foo
        \\ r2 = Sub.inherited_foo
        \\ r3 = begin; M::FOO; rescue NameError => e; e.message; end
        \\ r4 = begin; Sub::FOO; rescue NameError => e; e.message; end
        \\ r5 = defined?(M::FOO)
        \\ r6 = M.lexical_defined
        \\ r7 = M.const_defined?(:FOO)
        \\
        \\ module M; FOO = 15; end
        \\ r8 = begin; M::FOO; rescue NameError => e; e.message; end
        \\
        \\ M.public_constant :FOO
        \\ r9 = M::FOO
        \\ r10 = defined?(M::FOO)
        \\
        \\ r11 = begin; class M::Inner; end; rescue NameError => e; e.message; end
        \\ module M
        \\   class Inner
        \\     VAL = 2
        \\   end
        \\   def self.inner_val; Inner::VAL; end
        \\ end
        \\ r12 = M.inner_val
        \\
        \\ r13 = begin; M.private_constant(:NOPE); rescue NameError => e; e.message; end
        \\ r14 = begin; Sub.private_constant(:BAR); rescue NameError => e; e.message; end
        \\ r15 = begin; M.private_constant(123); rescue TypeError => e; e.message; end
        \\
        \\ module FrozenMod
        \\   X = 1
        \\ end
        \\ FrozenMod.freeze
        \\ r16 = begin; FrozenMod.private_constant(:X); rescue FrozenError => e; e.message; end
        \\
        \\ [r1, r2, r3, r4, r5, r6, r7, r8, r9, r10, r11, r12, r13, r14, r15, r16]
    )).cast(RArray);

    try testing.expectEqual(Value.fromInt(10), try out.get(0));
    try testing.expectEqual(Value.fromInt(10), try out.get(1));
    try testing.expectEqualStrings("private constant M::FOO referenced", (try out.get(2)).cast(RString).slice());
    try testing.expectEqualStrings("private constant M::FOO referenced", (try out.get(3)).cast(RString).slice());
    try testing.expectEqual(Value.qnil, try out.get(4));
    try testing.expectEqualStrings("constant", (try out.get(5)).cast(RString).slice());
    try testing.expectEqual(Value.qtrue, try out.get(6));
    try testing.expectEqualStrings("private constant M::FOO referenced", (try out.get(7)).cast(RString).slice());
    try testing.expectEqual(Value.fromInt(15), try out.get(8));
    try testing.expectEqualStrings("constant", (try out.get(9)).cast(RString).slice());
    try testing.expectEqualStrings("private constant M::Inner referenced", (try out.get(10)).cast(RString).slice());
    try testing.expectEqual(Value.fromInt(2), try out.get(11));
    try testing.expectEqualStrings("constant M::NOPE not defined", (try out.get(12)).cast(RString).slice());
    try testing.expectEqualStrings("constant Sub::BAR not defined", (try out.get(13)).cast(RString).slice());
    try testing.expectEqualStrings("Integer is not a symbol nor a string", (try out.get(14)).cast(RString).slice());
    try testing.expectEqualStrings("can't modify frozen Module: FrozenMod", (try out.get(15)).cast(RString).slice());
}

test "Module#constants lists public constants, an ancestor's too unless inherit is false" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\module M; X = 1; Y = 2; private_constant :Y; end
        \\class C; include M; Z = 3; end
        \\class Sub < C; end
        \\mod = Module.new
        \\mod.instance_eval %{ Const = 1 }
        \\[M.constants, C.constants(false), C.constants.include?(:X), Sub.constants.include?(:Z),
        \\ Sub.constants.include?(:String), Object.constants.include?(:String),
        \\ mod.singleton_class.constants].inspect
    );
    try testing.expectEqualStrings("[[:X], [:Z], true, true, false, true, [:Const]]", v.cast(RString).slice());
}

test "remove_const takes a constant out of its own module and returns its value" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\class D
        \\  Q = 1
        \\  def q = Q
        \\end
        \\errs = []
        \\removed = D.send(:remove_const, :Q)
        \\begin; D.send(:remove_const, :Q); rescue NameError => e; errs << e.message; end
        \\begin; D.send(:remove_const, "q"); rescue NameError => e; errs << e.message; end
        \\begin; D.remove_const(:Q); rescue NoMethodError; errs << :private; end
        \\Object.send(:remove_const, :TrueClass)
        \\gone = begin; D.new.q; rescue NameError; :gone; end
        \\[removed, D.const_defined?(:Q), gone, true.inspect, errs].inspect
    );
    try testing.expectEqualStrings(
        \\[1, false, :gone, "true", ["constant D::Q not defined", "'q' is not allowed as a constant variable name", :private]]
    , v.cast(RString).slice());
}

test "instance_methods lists public and protected methods, hiding what a subclass undefines or makes private" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\class P; def a; end; def b; end; private def c; end; protected def d; end; end
        \\class Q < P; def e; end; undef_method :a; private :b; end
        \\mine = P.instance_methods(false)
        \\all = Q.instance_methods
        \\[mine.size, [:a, :b, :d].all? { |m| mine.include?(m) }, Q.instance_methods(false),
        \\ all.include?(:a), all.include?(:b), all.include?(:c), all.include?(:d), all.include?(:e),
        \\ all.include?(:inspect)].inspect
    );
    try testing.expectEqualStrings("[3, true, [:e], false, false, false, true, true, true]", v.cast(RString).slice());
}

test "a constant lookup that misses calls const_missing, on the lexical class or the scoped module" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\$i = 0
        \\class C; def self.const_missing(name) = $i += 1; end
        \\3.times { C::FOO }
        \\class E; def self.const_missing(n) = [n, self]; end
        \\class F < E; end
        \\class Container
        \\  CONST = 1
        \\  def const = CONST
        \\  def self.const_missing(name) = "missing"
        \\  remove_const :CONST
        \\end
        \\class Hidden
        \\  CONST = 1
        \\  def self.const_missing(name) = "hidden"
        \\  private_constant :CONST
        \\end
        \\module M
        \\  Foo = 1
        \\  Bar = 2
        \\  @count = 0
        \\  def self.const_missing(name) = (@count += 1) == 1 ? Foo : Bar
        \\end
        \\[$i, E::Hey, F::Hey, Container.new.const, Hidden::CONST, M::Baz, M::Baz].inspect
    );
    try testing.expectEqualStrings(
        \\[3, [:Hey, E], [:Hey, F], "missing", "hidden", 1, 2]
    , v.cast(RString).slice());
}

test "the default const_missing names the module the lookup went through" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\def msg = yield rescue $!.message
        \\class D; def q = Q; end
        \\module Outer; module Inner; def self.x = Zzz; end; end
        \\module P; X = 1; private_constant :X; end
        \\class G; def self.const_missing(n) = super; end
        \\[msg { Nope }, msg { D.new.q }, msg { Outer::Inner.x }, msg { Object::Undefd },
        \\ msg { P::X }, msg { G::Abc }].inspect
    );
    try testing.expectEqualStrings(
        \\["uninitialized constant Nope", "uninitialized constant D::Q", "uninitialized constant Outer::Inner::Zzz", "uninitialized constant Undefd", "private constant P::X referenced", "uninitialized constant G::Abc"]
    , v.cast(RString).slice());
}

test "a const_missing that parks before its super still reports its own private miss" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The other thread's miss lands while `P.const_missing` sleeps; with the private
    // reference shared across threads it would clear main's.
    const v = try vm.evalString(mem,
        \\module P; X = 1; private_constant :X; def self.const_missing(n) = (sleep 0.01; super); end
        \\module Q; def self.const_missing(n) = super; end
        \\t = Thread.new { begin; Q::Missing; rescue NameError => e; e.message; end }
        \\m = begin; P::X; rescue NameError => e; e.message; end
        \\[m, t.value].inspect
    );
    try testing.expectEqualStrings(
        \\["private constant P::X referenced", "uninitialized constant Q::Missing"]
    , v.cast(RString).slice());
}

test "const_set binds a constant, names an anonymous class, and refuses a bad name" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\module M; end
        \\M.const_set(:A, 1)
        \\M.const_set("K", Class.new)
        \\bad = begin
        \\  M.const_set(:lower, 2)
        \\rescue NameError => e
        \\  e.message
        \\end
        \\[M::A, M::K.name, bad].inspect
    );
    try testing.expectEqualStrings("[1, \"M::K\", \"wrong constant name lower\"]", v.cast(RString).slice());
}

test "Class#dup and Module#dup copy superclass, constants, methods, and singleton methods" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\module M
        \\  CONST = :m_const
        \\  def m_method; :m; end
        \\  def self.s_mod; :s_mod; end
        \\end
        \\m2 = M.dup
        \\
        \\class Base
        \\  def base_method; :base; end
        \\end
        \\class C < Base
        \\  C_CONST = :c_const
        \\  def c_method; :c; end
        \\  def self.s_class; :s_class; end
        \\end
        \\C.include m2
        \\c2 = C.dup
        \\
        \\[
        \\  m2.class == Module,
        \\  m2.name.nil?,
        \\  m2::CONST,
        \\  m2.s_mod,
        \\  c2.class == Class,
        \\  c2.superclass == Base,
        \\  c2.name.nil?,
        \\  c2::C_CONST,
        \\  c2.s_class,
        \\  c2.new.c_method,
        \\  c2.new.m_method,
        \\  c2.new.base_method,
        \\].inspect
    );
    try testing.expectEqualStrings("[true, true, :m_const, :s_mod, true, true, true, :c_const, :s_class, :c, :m, :base]", v.cast(RString).slice());
}

test "Object#extend calls extend_object and extended in reverse argument order" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\log = []
        \\m1 = Module.new do
        \\  define_singleton_method(:extend_object) { |o| log << [:eo1, o]; super(o) }
        \\  define_singleton_method(:extended) { |o| log << [:ex1, o] }
        \\  def tag = :m1
        \\end
        \\m2 = Module.new do
        \\  define_singleton_method(:extend_object) { |o| log << [:eo2, o]; super(o) }
        \\  define_singleton_method(:extended) { |o| log << [:ex2, o] }
        \\  def tag = :m2
        \\end
        \\obj = +"x"
        \\ret = obj.extend(m1, m2)
        \\empty_err = begin; obj.extend; rescue ArgumentError => e; e.message; end
        \\type_err = begin; obj.extend(String); rescue TypeError => e; e.message; end
        \\sub = Class.new { undef_method :initialize_copy }
        \\[ret.equal?(obj), obj.tag, log, empty_err, type_err, sub.private_method_defined?(:initialize_copy)].inspect
    );
    try testing.expectEqualStrings(
        \\[true, :m1, [[:eo2, "x"], [:ex2, "x"], [:eo1, "x"], [:ex1, "x"]], "wrong number of arguments (given 0, expected 1+)", "wrong argument type Class (expected Module)", false]
    , v.cast(RString).slice());
}

test "const_get follows a path, searches ancestors, and falls back to const_missing" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\module M; X = 1; end
        \\class A; include M; class B; Z = 3; end; end
        \\class D; def self.const_missing(n) = n; end
        \\[Object.const_get("A::B::Z"), A.const_get(:X), (A.const_get(:X, false) rescue "no"), D.const_get("Q")].inspect
    );
    try testing.expectEqualStrings("[3, 1, \"no\", :Q]", out.cast(RString).slice());
}

test "prepend puts a module ahead of the class's own methods, with super reaching them" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\module Loud; def hi = "LOUD #{super}"; end
        \\class Base; def hi = "base"; end
        \\class C < Base; def hi = "c+#{super}"; prepend Loud; end
        \\class C; def bye = 1; end
        \\[C.new.hi, C.ancestors.take(3), C.instance_methods(false).size, C.instance_method(:hi).owner].inspect
    );
    try testing.expectEqualStrings("[\"LOUD c+base\", [Loud, C, Base], 2, Loud]", out.cast(RString).slice());
}

test "prepend reaches classes that already include the module, and calls prepended" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\log = []
        \\m = Module.new
        \\m.define_singleton_method(:prepended) { |base| log << base }
        \\a = Module.new
        \\b = Class.new { include a }
        \\a.prepend(m)
        \\[b.ancestors.take(3) == [b, m, a], log == [a], (a.prepend(a) rescue $!.message)].inspect
    );
    try testing.expectEqualStrings("[true, true, \"cyclic prepend detected\"]", out.cast(RString).slice());
}

test "Module.nesting lists the enclosing scopes, innermost first" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\module A; module B; $n = Module.nesting; end; end
        \\[$n, Module.nesting].inspect
    );
    try testing.expectEqualStrings("[[A::B, A], []]", out.cast(RString).slice());
}

test "inherited runs for class definitions and Class.new, after the constant is set and before the body" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\$log = []
        \\class Base
        \\  def self.inherited sub
        \\    $log << [self, sub.name]
        \\    super
        \\  end
        \\end
        \\class Child < Base; $log << :body; end
        \\class Child < Base; end
        \\Class.new(Base) { $log << :block }
        \\$log << Base.subclasses.size
        \\class Struct; def self.inherited(sub) = ($log << :struct; super); end
        \\Struct.new(:a)
        \\$log.inspect
    );
    try testing.expectEqualStrings(
        "[[Base, \"Child\"], :body, [Base, nil], :block, 2, :struct]",
        out.cast(RString).slice(),
    );
}

test "Class.allocate returns an uninitialized class that Class#initialize sets up once" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\c = Class.allocate
        \\r = [(c.new rescue $!.message), (c.superclass rescue $!.message)]
        \\c.send(:initialize, String) { def hi = :hi }
        \\r << c.superclass << c.new.hi << (c.send(:initialize) rescue $!.message)
        \\r << (c.attached_object rescue $!.message).start_with?("'#<Class:")
        \\r << c.singleton_class.attached_object.equal?(c)
        \\class Base; def self.cm = :cm; end
        \\early = Class.allocate
        \\early.singleton_class
        \\early.send(:initialize, Base)
        \\r << early.cm
        \\r.inspect
    );
    try testing.expectEqualStrings(
        "[\"can't instantiate uninitialized class\", \"uninitialized class\", String, :hi, \"already initialized class\", true, true, :cm]",
        out.cast(RString).slice(),
    );
}

test "dup keeps the singleton class's ancestors" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\module Greet; def hello = :hello; end
        \\class Base; def self.message = :text; end
        \\module Loud; def message = [:loud, super]; end
        \\class Sub < Base; extend Greet; singleton_class.prepend Loud; end
        \\d = Sub.dup
        \\[d.hello, d.message, d.superclass, (BasicObject.dup rescue $!.message)].inspect
    );
    try testing.expectEqualStrings(
        "[:hello, [:loud, :text], Base, \"can't copy the root class\"]",
        out.cast(RString).slice(),
    );
}

test "alloc_func bubbles down to subclasses without clobbering overrides and rejects singleton classes" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\module M; end
        \\class A; end
        \\class B < A; include M; end
        \\class C < B; end
        \\class D < C; end
        \\E = B.dup
        \\[
        \\  D.new.class == D,
        \\  E.new.class == E,
        \\  (Object.new.singleton_class.allocate rescue [$!.class, $!.message]),
        \\  (Object.singleton_class.allocate rescue [$!.class, $!.message]),
        \\  (Integer.allocate rescue $!.class),
        \\].inspect
    );
    try testing.expectEqualStrings(
        "[true, true, [TypeError, \"can't create instance of singleton class\"], [TypeError, \"can't create instance of singleton class\"], TypeError]",
        out.cast(RString).slice(),
    );

    // Late allocator changes on A bubble to B and E, but stop at C which defines its own.
    const rt = vm.runtime();
    const id_a = try rt.intern("A");
    const id_c = try rt.intern("C");
    const a = rt.cObject.cast(RClass).constGet(id_a).?;
    const c = rt.cObject.cast(RClass).constGet(id_c).?;
    const custom = struct {
        fn alloc(_: *Runtime, klass: Value) Error!Value {
            return klass.cast(RClass).classpath;
        }
    }.alloc;
    try rt.defineAllocFunc(c, custom);
    try rt.undefAllocFunc(a);

    const after = try vm.evalString(mem,
        \\[
        \\  (A.allocate rescue $!.class),
        \\  (B.allocate rescue $!.class),
        \\  (E.allocate rescue $!.class),
        \\  C.allocate,
        \\  D.allocate,
        \\].inspect
    );
    try testing.expectEqualStrings("[TypeError, TypeError, TypeError, \"C\", \"D\"]", after.cast(RString).slice());
}

test "a class's instances start below its declared ivar types, and a subclass with none starts where its parent does" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    const rt = vm.runtime();

    _ = try vm.evalString(mem,
        \\class StartPlain; end
        \\class StartParent
        \\  #: Integer
        \\  attr_reader :n
        \\end
        \\class StartChild < StartParent; end
        \\class StartGrandchild < StartChild
        \\  #: StartPlain?
        \\  attr_reader :plain
        \\  #: Integer
        \\  attr_reader :n
        \\end
        \\class StartTwin
        \\  #: Integer
        \\  attr_reader :n
        \\end
    );
    const shapes = &rt.shared.shapes;
    const ints = object.TypeSet.initMany(&.{ .fixnum, .bignum }).toBits();
    const n = try rt.intern("@n");

    try testing.expectEqual(shape.ShapeId.root, (try vm.evalString(mem, "StartPlain")).cast(RClass).startShape());
    const parent = (try vm.evalString(mem, "StartParent")).cast(RClass).startShape();
    try testing.expect(parent != .root);
    try testing.expectEqual(ints, shapes.lookup(parent, n).decl.?.key.atoms);
    try testing.expectEqual(0, shapes.at(parent).fieldCount());
    try testing.expectEqual(parent, (try vm.evalString(mem, "StartChild")).cast(RClass).startShape());
    try testing.expectEqual(parent, (try vm.evalString(mem, "StartTwin")).cast(RClass).startShape());

    const grandchild = (try vm.evalString(mem, "StartGrandchild")).cast(RClass).startShape();
    try testing.expectEqual(parent, shapes.at(grandchild).parent);
    const plain = shapes.lookup(grandchild, try rt.intern("@plain")).decl.?;
    try testing.expectEqualStrings("StartPlain", rt.shared.symbols.nameOf(plain.key.path.?));
    try testing.expectEqual((try vm.evalString(mem, "StartGrandchild")).cast(RClass).type_id, plain.key.cref);
}

test "a late declaration or include moves where every class below starts" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    const rt = vm.runtime();

    _ = try vm.evalString(mem,
        \\class LateParent; end
        \\class LateChild < LateParent; end
        \\module LateNamed
        \\  #: String
        \\  attr_reader :name
        \\end
        \\module LateOuter; end
        \\class LateHost; include LateOuter; end
    );
    const shapes = &rt.shared.shapes;
    try testing.expectEqual(shape.ShapeId.root, (try vm.evalString(mem, "LateChild")).cast(RClass).startShape());
    try testing.expectEqual(shape.ShapeId.root, (try vm.evalString(mem, "LateHost")).cast(RClass).startShape());

    _ = try vm.evalString(mem,
        \\class LateParent
        \\  #: Integer
        \\  attr_reader :n
        \\end
        \\module LateOuter; include LateNamed; end
    );
    const child = (try vm.evalString(mem, "LateChild")).cast(RClass).startShape();
    try testing.expect(shapes.lookup(child, try rt.intern("@n")).decl != null);
    try testing.expectEqual(child, (try vm.evalString(mem, "LateParent")).cast(RClass).startShape());
    const host = (try vm.evalString(mem, "LateHost")).cast(RClass).startShape();
    try testing.expect(shapes.lookup(host, try rt.intern("@name")).decl != null);

    _ = try vm.evalString(mem, "class LateChild; include LateNamed; end");
    const both = (try vm.evalString(mem, "LateChild")).cast(RClass).startShape();
    try testing.expect(shapes.lookup(both, try rt.intern("@n")).decl != null);
    try testing.expect(shapes.lookup(both, try rt.intern("@name")).decl != null);
}

test "declaring an ancestor's ivar as another type raises at the declaration" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectError(error.RubyException, vm.evalString(mem,
        \\class ClashParent
        \\  #: Integer
        \\  attr_reader :n
        \\end
        \\class ClashChild < ClashParent
        \\  #: String
        \\  attr_reader :n
        \\end
    ));
    const raised = vm.runtime().unwrapFatal(vm.vm.ec.errinfo).cast(RException);
    try testing.expectEqualStrings("ClashChild declares `@n` as String, and an ancestor declares it as Integer", raised.getMessage().?.slice());
}

test "an ancestor declaring a descendant's ivar as another type raises at the declaration" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectError(error.RubyException, vm.evalString(mem,
        \\class LateClashParent; end
        \\class LateClashChild < LateClashParent
        \\  #: String
        \\  attr_reader :n
        \\end
        \\class LateClashParent
        \\  #: Integer
        \\  attr_reader :n
        \\end
    ));
    const raised = vm.runtime().unwrapFatal(vm.vm.ec.errinfo).cast(RException);
    try testing.expectEqualStrings("LateClashChild declares `@n` as String, and an ancestor declares it as Integer", raised.getMessage().?.slice());
}

test "a copy of a class starts where the original's superclass does" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.evalString(mem,
        \\class CopyParent
        \\  #: Integer
        \\  attr_reader :n
        \\end
        \\class CopyChild < CopyParent; end
        \\CopyDup = CopyChild.dup
    );
    const parent = (try vm.evalString(mem, "CopyParent")).cast(RClass).startShape();
    try testing.expect(parent != .root);
    try testing.expectEqual(parent, (try vm.evalString(mem, "CopyDup")).cast(RClass).startShape());
}
