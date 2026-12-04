const std = @import("std");
const Allocator = std.mem.Allocator;
const SymbolId = @import("symbol.zig").SymbolId;
const Runtime = @import("runtime.zig").Runtime;
const RtError = @import("runtime.zig").Error;
const Value = @import("value.zig").Value;
const RArray = @import("array.zig").RArray;
const TypeSet = @import("object.zig").TypeSet;
const WeakList = @import("weak_list.zig").WeakList;
const IdTable = @import("id_table.zig").IdTable;
const RClass = @import("class.zig").RClass;
const RIvarType = @import("class.zig").RIvarType;

pub const id_bits = 19;

/// How many shapes one class may add as a second or later child. Past it, its
/// objects go complex instead.
pub const max_variations = 8;

pub const ShapeId = enum(u19) {
    root = 0,
    none = std.math.maxInt(u19),
    _,

    fn index(self: ShapeId) u32 {
        return @backingInt(self);
    }
};

comptime {
    std.debug.assert(@bitSizeOf(ShapeId) == id_bits);
}

pub const FieldLayout = enum(u2) {
    embedded,
    spilled,
    side_table,
    none,
};

pub const ShapeWord = bitpack struct(u32) {
    id: ShapeId,
    frozen: bool = false,
    complex: bool = false,
    has_object_id: bool = false,
    layout: FieldLayout,
    capacity: u8 = 0,

    pub fn withId(self: ShapeWord, new_id: ShapeId) ShapeWord {
        var out = self;
        out.id = new_id;
        return out;
    }

    pub fn raw(self: ShapeWord) u32 {
        return @bitCast(self);
    }

    pub fn guard(self: ShapeWord, comptime kind: Guard) u32 {
        return self.raw() & switch (kind) {
            .write => write_mask,
            .read => read_mask,
        };
    }

    pub const Guard = enum { write, read };
};

/// Mask of one `ShapeWord` field, derived from the struct so bit positions cannot
/// drift away from the layout the JIT encodes.
fn fieldMask(comptime name: []const u8) u32 {
    const width = @bitSizeOf(@FieldType(ShapeWord, name));
    return ((@as(u32, 1) << width) - 1) << @bitOffsetOf(ShapeWord, name);
}

pub const write_mask = fieldMask("id") | fieldMask("frozen") | fieldMask("complex");

pub const read_mask = fieldMask("id") | fieldMask("complex");

pub const private_mask = fieldMask("layout") | fieldMask("capacity");

/// What a transition adds. An ivar takes a slot: a plain one is its name, and a
/// declared one is its declaration's place in the `DeclTable`. The rest take none:
/// a declaration, which a class's objects start below, and the types an object's
/// type parameters were bound to at allocation. A bound type is one edge: its
/// atoms, or its class and whether it also takes nil. Only a class with other atoms,
/// like `Foo | Integer`, is two: a `bound_class_part` edge, then its atoms.
pub const Edge = bitpack struct(u32) {
    payload: u29,
    kind: Kind,

    pub const Kind = enum(u3) { ivar, typed_ivar, decl, bound_atoms, bound_class, bound_class_part };

    pub const BoundClass = bitpack struct(u29) { type_id: u28, nilable: bool };

    pub const max_type_id = std.math.maxInt(u28);
    pub const max_decl = std.math.maxInt(u29);

    pub fn ivar(n: SymbolId) Edge {
        return .{ .kind = .ivar, .payload = @intCast(@backingInt(n)) };
    }

    pub fn typedIvar(index: u32) Edge {
        return .{ .kind = .typed_ivar, .payload = @intCast(index) };
    }

    pub fn decl(index: u32) Edge {
        return .{ .kind = .decl, .payload = @intCast(index) };
    }

    pub fn boundClass(type_id: u32, nilable: bool) Edge {
        return .{ .kind = .bound_class, .payload = @bitCast(BoundClass{ .type_id = @intCast(type_id), .nilable = nilable }) };
    }

    pub fn boundClassPart(type_id: u32) Edge {
        return .{ .kind = .bound_class_part, .payload = @bitCast(BoundClass{ .type_id = @intCast(type_id), .nilable = false }) };
    }

    pub fn boundAtoms(atoms: TypeSet.Bits) Edge {
        return .{ .kind = .bound_atoms, .payload = atoms };
    }

    fn of(self: Edge, kind: Kind) ?u32 {
        return if (self.kind == kind) self.payload else null;
    }

    /// A plain ivar's name.
    pub fn plainName(self: Edge) ?SymbolId {
        return @fromBackingInt(self.of(.ivar) orelse return null);
    }

    pub fn typedIvarIndex(self: Edge) ?u32 {
        return self.of(.typed_ivar);
    }

    pub fn declIndex(self: Edge) ?u32 {
        return self.of(.decl);
    }

    pub fn boundClassOf(self: Edge) ?BoundClass {
        return if (self.kind == .bound_class) @bitCast(self.payload) else null;
    }

    /// The class's `type_id`, on either kind of class edge.
    pub fn boundClassId(self: Edge) ?u32 {
        return self.of(.bound_class_part) orelse (self.boundClassOf() orelse return null).type_id;
    }

    pub fn boundAtomsOf(self: Edge) ?TypeSet.Bits {
        return @intCast(self.of(.bound_atoms) orelse return null);
    }

    pub fn takesSlot(self: Edge) bool {
        return self.kind == .ivar or self.kind == .typed_ivar;
    }

    pub fn isBoundType(self: Edge) bool {
        return self.kind == .bound_atoms or self.kind == .bound_class or self.kind == .bound_class_part;
    }
};

const nil_atom: TypeSet.Bits = TypeSet.initOne(.nil).toBits();

/// What a type parameter was bound to, read back off the edges.
pub const BoundType = struct {
    atoms: TypeSet.Bits,
    type_id: ?u32 = null,

    /// A fatal `TypeError` when `val`, stored in a collection bound with this
    /// type, isn't of it. Allocates only to raise.
    pub fn check(self: BoundType, rt: *Runtime, val: Value) RtError!void {
        if (fitsBoundType(rt, val, self)) return;
        const err = raiseBoundTypeMismatch(rt, val, 0, null, self);
        return if (err == error.RubyException) rt.raiseFatal() else err;
    }
};

pub const Shape = struct {
    edge: Edge,
    parent: ShapeId,
    child: std.atomic.Value(u32) = .init(@backingInt(ShapeId.none)),
    path: Path,

    /// What a shape knows about the path from the root to it, each copied down
    /// from its parent so nothing has to walk back up for it.
    pub const Path = bitpack struct(u32) {
        field_count: u8,
        /// The nearest bound-type edge at or above this shape, where reading
        /// the type arguments starts.
        bound_types_node: ShapeId = .none,
        has_decls: bool = false,
        _pad: u4 = 0,
    };

    pub fn firstChild(self: *const Shape) ShapeId {
        return @fromBackingInt(@intCast(self.child.load(.acquire)));
    }

    pub fn fieldCount(self: *const Shape) u8 {
        return self.path.field_count;
    }

    pub fn boundTypesNode(self: *const Shape) ShapeId {
        return self.path.bound_types_node;
    }

    pub fn hasDecls(self: *const Shape) bool {
        return self.path.has_decls;
    }
};

/// A declared ivar type, by value: nothing here is a heap reference. The class it
/// names is found on the first write and kept as that class's `type_id`.
pub const Decl = struct {
    key: Key,
    class: std.atomic.Value(u32) = .init(0),

    pub const no_param: u8 = 0xff;

    pub const Key = struct {
        name: SymbolId,
        atoms: TypeSet.Bits,
        /// A type parameter the declaration also takes.
        param: u8 = no_param,
        /// The class as written, and the `type_id` of the class it was written in.
        path: ?SymbolId = null,
        cref: u32 = 0,
    };

    pub fn classId(self: *const Decl) ?u32 {
        const id = self.class.load(.acquire);
        return if (id == 0) null else id;
    }

    /// Returns the id every caller agrees on: the first one stored.
    pub fn resolve(self: *Decl, type_id: u32) u32 {
        std.debug.assert(type_id != 0);
        return self.class.cmpxchgStrong(0, type_id, .acq_rel, .acquire) orelse type_id;
    }

    /// A fatal `TypeError` when `val`, written to the ivar of `obj` this
    /// declares, doesn't fit. It can allocate, so the caller holds both.
    pub fn checkWrite(decl: *Decl, rt: *Runtime, obj: Value, val: Value) RtError!void {
        const key = decl.key;
        if (TypeSet.atomIn(val, key.atoms)) return;

        const scope = rt.newScope();
        defer scope.release();
        const o = scope.holdRef(obj);
        const v = scope.holdRef(val);

        var type_id: ?u32 = null;
        if (key.path != null) {
            type_id = decl.classId() orelse try resolveDeclClass(rt, o.get(), decl);
            if (type_id) |id| if (rt.isKindOfTypeId(v.get(), id)) return;
        }
        var arg: ?BoundType = null;
        if (key.param != no_param) {
            const bound = boundTypeOf(rt, o.get(), key.param);
            // An unbound object's parameter takes anything.
            if (bound.isNil()) return;
            arg = boundTypeFromValue(bound);
            if (fitsBoundType(rt, v.get(), arg.?)) return;
        }

        const class = if (type_id) |id| boundTypeClass(rt, id) else null;
        const err = if (arg) |a|
            raiseBoundTypeMismatch(rt, v.get(), key.atoms, class, a)
        else
            rt.raiseDeclaredMismatch(v.get(), key.atoms, class);
        return if (err == error.RubyException) rt.raiseFatal() else err;
    }
};

/// Every declaration made, each once. Entries never move, so reading one never
/// locks; `intern` does.
pub const DeclTable = struct {
    entries: []Decl,
    next: std.atomic.Value(u32) = .init(0),
    ids: std.AutoHashMapUnmanaged(Decl.Key, u32) = .empty,
    lock: std.atomic.Mutex = .unlocked,

    const limit = 1 << 20;

    fn init() !DeclTable {
        const bytes = try std.posix.mmap(
            null,
            limit * @sizeOf(Decl),
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
            -1,
            0,
        );
        return .{ .entries = std.mem.bytesAsSlice(Decl, bytes) };
    }

    fn deinit(self: *DeclTable, mem: Allocator) void {
        self.ids.deinit(mem);
        std.posix.munmap(@alignCast(std.mem.sliceAsBytes(self.entries)));
    }

    pub fn at(self: *const DeclTable, index: u32) *Decl {
        std.debug.assert(index < self.next.load(.acquire));
        return &self.entries[index];
    }

    pub fn indexOf(self: *const DeclTable, decl: *const Decl) u32 {
        return @intCast((@intFromPtr(decl) - @intFromPtr(self.entries.ptr)) / @sizeOf(Decl));
    }

    /// Null when the table is full.
    pub fn intern(self: *DeclTable, mem: Allocator, key: Decl.Key) !?u32 {
        while (!self.lock.tryLock()) std.Thread.yield() catch {};
        defer self.lock.unlock();
        const n = self.next.raw;
        const slot = try self.ids.getOrPut(mem, key);
        if (slot.found_existing) return slot.value_ptr.*;
        if (n >= limit) {
            self.ids.removeByPtr(slot.key_ptr);
            return null;
        }
        slot.value_ptr.* = n;
        self.entries[n] = .{ .key = key };
        self.next.store(n + 1, .release);
        return n;
    }
};

/// Shapes never move or change once published, so `find` and `indexOf` never lock.
/// Adding a shape takes `lock`.
pub const ShapeTree = struct {
    arena: []Shape,
    decls: DeclTable,
    next: std.atomic.Value(u32) = .init(0),
    /// `(parent, edge)` -> child, for every child but a parent's first.
    index: std.atomic.Value(?*Index) = .init(null),
    retired: std.ArrayList(*Index) = .empty,
    indexed: u32 = 0,
    lock: std.atomic.Mutex = .unlocked,
    limit: u32,

    const Self = @This();

    /// Open addressing over child ids; 0 (the root, never a child) is empty.
    const Index = struct {
        slots: []std.atomic.Value(u32),

        fn create(mem: Allocator, len: usize) !*Index {
            const self = try mem.create(Index);
            errdefer mem.destroy(self);
            self.slots = try mem.alloc(std.atomic.Value(u32), len);
            @memset(self.slots, .init(0));
            return self;
        }

        fn destroy(self: *Index, mem: Allocator) void {
            mem.free(self.slots);
            mem.destroy(self);
        }
    };

    pub fn init() !Self {
        return initCapacity(@backingInt(ShapeId.none));
    }

    pub fn initCapacity(limit: u32) !Self {
        std.debug.assert(limit > 0 and limit <= @backingInt(ShapeId.none));

        const bytes = try std.posix.mmap(
            null,
            @as(usize, limit) * @sizeOf(Shape),
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
            -1,
            0,
        );

        errdefer std.posix.munmap(bytes);
        var self: Self = .{
            .arena = std.mem.bytesAsSlice(Shape, bytes),
            .decls = try DeclTable.init(),
            .limit = limit,
        };

        // The root has to be offset 0, because that is the shape id a freshly
        // allocated object is born with.
        self.arena[0] = .{
            .edge = @fromBackingInt(0),
            .parent = .none,
            .path = .{ .field_count = 0 },
        };
        self.next.raw = 1;

        return self;
    }

    pub fn deinit(self: *Self, mem: Allocator) void {
        if (self.index.raw) |x| x.destroy(mem);
        for (self.retired.items) |x| x.destroy(mem);
        self.retired.deinit(mem);
        self.decls.deinit(mem);
        std.posix.munmap(@alignCast(std.mem.sliceAsBytes(self.arena)));
        self.* = undefined;
    }

    pub fn at(self: *const Self, id: ShapeId) *Shape {
        std.debug.assert(id.index() < self.count());
        return &self.arena[id.index()];
    }

    pub fn count(self: *const Self) u32 {
        return self.next.load(.acquire);
    }

    /// The child of `parent` that adds `edge`, if it already exists.
    pub fn find(self: *const Self, parent: ShapeId, edge: Edge) ?ShapeId {
        const first = self.at(parent).firstChild();
        if (first != .none and self.at(first).edge == edge) return first;
        const index = self.index.load(.acquire) orelse return null;
        const mask = index.slots.len - 1;
        var i = hashOf(parent, edge) & mask;
        while (true) : (i = (i + 1) & mask) {
            const v = index.slots[i].load(.acquire);
            if (v == 0) return null;
            const s = self.at(@fromBackingInt(@intCast(v)));
            if (s.parent == parent and s.edge == edge) return @fromBackingInt(@intCast(v));
        }
    }

    /// A declared ivar's edge carries its declaration, so a later write finds the
    /// type where it finds the slot.
    pub fn transition(self: *Self, mem: Allocator, parent: ShapeId, name: SymbolId) !?ShapeId {
        return self.transitionDeclared(mem, parent, name, self.lookup(parent, name).decl);
    }

    /// `transition` for a caller whose `lookup` already found `name`'s declaration.
    pub fn transitionDeclared(self: *Self, mem: Allocator, parent: ShapeId, name: SymbolId, decl: ?*const Decl) !?ShapeId {
        const t = try self.transitionCapped(mem, parent, name, decl, true) orelse return null;
        return t.id;
    }

    /// `transitionDeclared` that also returns null, without `allow_variation`, when
    /// the shape would be a new second or later child of `parent`.
    pub fn transitionCapped(self: *Self, mem: Allocator, parent: ShapeId, name: SymbolId, decl: ?*const Decl, allow_variation: bool) !?Added {
        const edge: Edge = if (decl) |d| .typedIvar(self.decls.indexOf(d)) else .ivar(name);
        return self.add(mem, parent, edge, allow_variation);
    }

    /// The nearest shape at or above `id` with no ivars: its declarations and bound
    /// types, which a complex object keeps.
    pub fn withoutFields(self: *const Self, id: ShapeId) ShapeId {
        var cur = id;
        while (self.at(cur).fieldCount() != 0) cur = self.at(cur).parent;
        return cur;
    }

    /// The ivar an edge adds, if it adds one.
    pub fn nameOf(self: *const Self, edge: Edge) ?SymbolId {
        if (edge.typedIvarIndex()) |i| return self.decls.at(i).key.name;
        return edge.plainName();
    }

    /// `variation` says the shape is new and not its parent's first child.
    pub const Added = struct { id: ShapeId, created: bool, variation: bool = false };

    /// One bound-type edge below `parent`, which has no ivars yet: an object is
    /// bound before it has any. `created` says the edge is new, which a class
    /// edge's caller needs to know.
    pub fn transitionBoundType(self: *Self, mem: Allocator, parent: ShapeId, edge: Edge) !?Added {
        std.debug.assert(edge.isBoundType());
        std.debug.assert(self.at(parent).fieldCount() == 0);
        return self.add(mem, parent, edge, true);
    }

    /// One declaration edge below `parent`, which is `root` or another declaration:
    /// they come before everything else on a path.
    pub fn transitionDecl(self: *Self, mem: Allocator, parent: ShapeId, key: Decl.Key) !?ShapeId {
        const index = try self.decls.intern(mem, key) orelse return null;
        return self.addDecl(mem, parent, index);
    }

    /// A declaration edge for an entry already in `decls`.
    pub fn addDecl(self: *Self, mem: Allocator, parent: ShapeId, index: u32) !?ShapeId {
        std.debug.assert(parent == .root or self.at(parent).edge.declIndex() != null);
        const t = try self.add(mem, parent, .decl(index), true) orelse return null;
        return t.id;
    }

    fn add(self: *Self, mem: Allocator, parent: ShapeId, edge: Edge, allow_variation: bool) !?Added {
        if (self.find(parent, edge)) |existing| return .{ .id = existing, .created = false };

        while (!self.lock.tryLock()) std.Thread.yield() catch {};
        defer self.lock.unlock();
        if (self.find(parent, edge)) |existing| return .{ .id = existing, .created = false };

        // `field_count` is a u8, so a shape 255 ivars deep stops here and the
        // caller goes complex
        const p = self.at(parent);
        const slotless = !edge.takesSlot();
        const bound_type = edge.isBoundType();
        if (!slotless and p.fieldCount() == std.math.maxInt(u8)) return null;
        const n = self.next.raw;
        if (n >= self.limit) return null;

        // Room is made before the shape exists: a failure here must not leave one
        // allocated that nothing can reach.
        const first = p.firstChild() == .none;
        if (!first and !allow_variation) return null;
        const index = if (first) null else try self.reserveIndex(mem);

        const id: ShapeId = @fromBackingInt(@intCast(n));
        self.arena[n] = .{
            .edge = edge,
            .parent = parent,
            .path = .{
                .field_count = if (slotless) p.fieldCount() else p.fieldCount() + 1,
                .bound_types_node = if (bound_type) id else p.boundTypesNode(),
                .has_decls = p.hasDecls() or edge.kind == .decl,
            },
        };
        self.next.store(n + 1, .release);
        if (index) |x| {
            self.put(x, id);
            self.indexed += 1;
        } else {
            p.child.store(@backingInt(id), .release);
        }
        return .{ .id = id, .created = true, .variation = !first };
    }

    /// The types objects of shape `id` were bound with, in order, or an empty slice
    /// when they weren't. Null when `out` is too short.
    pub fn boundTypes(self: *const Self, id: ShapeId, out: []BoundType) ?[]BoundType {
        var cur = self.at(id).boundTypesNode();
        var n: usize = 0;
        while (cur != .none and cur != .root) : (cur = self.at(cur).parent) {
            const edge = self.at(cur).edge;
            const bound: BoundType = switch (edge.kind) {
                .bound_atoms => .{ .atoms = edge.boundAtomsOf().? },
                .bound_class => .{
                    .atoms = if (edge.boundClassOf().?.nilable) nil_atom else 0,
                    .type_id = edge.boundClassOf().?.type_id,
                },
                // The class of the atoms edge just below it.
                .bound_class_part => {
                    out[n - 1].type_id = edge.payload;
                    continue;
                },
                .decl, .ivar, .typed_ivar => break,
            };
            if (n == out.len) return null;
            out[n] = bound;
            n += 1;
        }
        std.mem.reverse(BoundType, out[0..n]);
        return out[0..n];
    }

    pub fn indexOf(self: *const Self, id: ShapeId, name: SymbolId) ?u8 {
        var it = self.fields(id);
        while (it.next()) |f| if (f.name == name) return f.slot;
        return null;
    }

    pub const Found = struct { slot: ?u8 = null, decl: ?*Decl = null };

    /// `name`'s slot and its declared type, in one walk up from `id`. The walk ends
    /// at the ivar's own edge once it has been written.
    pub fn lookup(self: *const Self, id: ShapeId, name: SymbolId) Found {
        var cur = id;
        while (true) {
            const s = self.at(cur);
            if (s.parent == .none) return .{};
            switch (s.edge.kind) {
                .ivar => if (s.edge.plainName().? == name) return .{ .slot = s.fieldCount() - 1 },
                .typed_ivar, .decl => {
                    const d = self.decls.at(s.edge.payload);
                    if (d.key.name == name) return .{ .slot = if (s.edge.kind == .typed_ivar) s.fieldCount() - 1 else null, .decl = d };
                },
                .bound_atoms, .bound_class, .bound_class_part => {},
            }
            cur = s.parent;
        }
    }

    pub const Field = struct { name: SymbolId, slot: u8 };

    /// The ivars on the path to `id`, newest first.
    pub fn fields(self: *const Self, id: ShapeId) Fields {
        return .{ .tree = self, .cur = id };
    }

    pub const Fields = struct {
        tree: *const Self,
        cur: ShapeId,

        pub fn next(self: *Fields) ?Field {
            while (true) {
                const s = self.tree.at(self.cur);
                if (s.parent == .none) return null;
                self.cur = s.parent;
                if (self.tree.nameOf(s.edge)) |n| return .{ .name = n, .slot = s.fieldCount() - 1 };
            }
        }
    };

    /// Under `lock`: an index with room for one more child, grown and republished
    /// first if it is half full.
    fn reserveIndex(self: *Self, mem: Allocator) !*Index {
        const old = self.index.raw;
        if (old) |x| {
            if ((self.indexed + 1) * 2 <= x.slots.len) return x;
        }
        var len: usize = if (old) |x| x.slots.len * 2 else 1024;
        while ((self.indexed + 1) * 2 > len) len *= 2;
        const grown = try Index.create(mem, len);
        errdefer grown.destroy(mem);
        if (old) |x| {
            try self.retired.ensureUnusedCapacity(mem, 1);
            for (x.slots) |*v| {
                if (v.raw != 0) self.put(grown, @fromBackingInt(@intCast(v.raw)));
            }
        }
        self.index.store(grown, .release);
        if (old) |x| self.retired.appendAssumeCapacity(x);
        return grown;
    }

    fn put(self: *const Self, index: *Index, id: ShapeId) void {
        const s = &self.arena[id.index()];
        const mask = index.slots.len - 1;
        var i = hashOf(s.parent, s.edge) & mask;
        while (index.slots[i].raw != 0) i = (i + 1) & mask;
        index.slots[i].store(@backingInt(id), .release);
    }

    fn hashOf(parent: ShapeId, edge: Edge) usize {
        const key = (@as(u64, @backingInt(parent)) << 32) | @backingInt(edge);
        return @truncate(std.hash.int(key));
    }
};

const testing = std.testing;

test "the arena holds no heap references, so the collector never has to see it" {
    inline for (@typeInfo(Shape).@"struct".field_types) |F| {
        comptime std.debug.assert(F != Value);
        comptime std.debug.assert(std.meta.activeTag(@typeInfo(F)) != .pointer);
        comptime std.debug.assert(std.meta.activeTag(@typeInfo(F)) != .optional);
    }
}

test "the root is offset 0, parentless, and has no fields" {
    var tree = try ShapeTree.init();
    defer tree.deinit(testing.allocator);

    try testing.expectEqual(0, @backingInt(ShapeId.root));
    try testing.expectEqual(1, tree.count());
    const r = tree.at(.root);
    try testing.expectEqual(ShapeId.none, r.parent); // the only parentless shape
    try testing.expectEqual(ShapeId.none, r.firstChild());
    try testing.expectEqual(0, r.fieldCount());
}

test "the same (parent, name) always transitions to the same shape" {
    var tree = try ShapeTree.init();
    defer tree.deinit(testing.allocator);
    const mem = testing.allocator;

    const x: SymbolId = @fromBackingInt(@intCast(1));
    const a = (try tree.transition(mem, .root, x)).?;
    const b = (try tree.transition(mem, .root, x)).?;

    // The property inline caches depend on: a cached transition stays correct
    // forever because the second ask cannot produce a different node.
    try testing.expectEqual(a, b);
    try testing.expectEqual(2, tree.count());
    try testing.expectEqual(Edge.ivar(x), tree.at(a).edge);
    try testing.expectEqual(ShapeId.root, tree.at(a).parent);
    try testing.expectEqual(1, tree.at(a).fieldCount());
}

test "a second child spills to the edge map and both stay findable" {
    var tree = try ShapeTree.init();
    defer tree.deinit(testing.allocator);
    const mem = testing.allocator;

    const x: SymbolId = @fromBackingInt(@intCast(1));
    const y: SymbolId = @fromBackingInt(@intCast(2));

    // Two different ivars written first: the shape variation the whole tree
    // exists to distinguish.
    const sx = (try tree.transition(mem, .root, x)).?;
    const sy = (try tree.transition(mem, .root, y)).?;
    try testing.expect(sx != sy);

    // The first child lives inline in `root.child`, the second in the index, and
    // lookup has to find either.
    try testing.expectEqual(sx, tree.find(.root, .ivar(x)).?);
    try testing.expectEqual(sy, tree.find(.root, .ivar(y)).?);
    try testing.expectEqual(null, tree.find(.root, .ivar(@fromBackingInt(@intCast(3)))));

    // Both are one field deep: they are siblings, not a chain.
    try testing.expectEqual(1, tree.at(sx).fieldCount());
    try testing.expectEqual(1, tree.at(sy).fieldCount());
}

const Transitioner = struct {
    tree: *ShapeTree,
    tag: u32,
    shared: [shared_names]ShapeId = undefined,
    failed: bool = false,

    const shared_names = 64;
    const own_names = 2000;

    fn run(self: *Transitioner) void {
        self.work() catch {
            self.failed = true;
        };
    }

    fn work(self: *Transitioner) !void {
        const mem = std.heap.smp_allocator;
        // Every thread adds the same first ivars to the root and to each other's
        // shapes, then a chain of its own: siblings race for the same edges.
        for (0..shared_names) |i| {
            self.shared[i] = (try self.tree.transition(mem, .root, @fromBackingInt(@intCast(i)))).?;
        }
        var cur = self.shared[self.tag % shared_names];
        for (0..own_names) |i| {
            const name: SymbolId = @fromBackingInt(@intCast(1000 + self.tag * own_names + i));
            const sib = (try self.tree.transition(mem, self.shared[i % shared_names], name)).?;
            if (self.tree.find(self.shared[i % shared_names], .ivar(name)) != sib) return error.Lost;
            if (i % 50 == 0) cur = (try self.tree.transition(mem, cur, @fromBackingInt(@backingInt(name) + 1_000_000))).?;
        }
    }
};

test "threads adding the same transitions agree on every shape" {
    var tree = try ShapeTree.init();
    defer tree.deinit(std.heap.smp_allocator);

    var workers: [8]Transitioner = undefined;
    var threads: [8]std.Thread = undefined;
    for (&workers, &threads, 0..) |*w, *t, i| {
        w.* = .{ .tree = &tree, .tag = @intCast(i) };
        t.* = try std.Thread.spawn(.{}, Transitioner.run, .{w});
    }
    for (threads) |t| t.join();

    for (workers) |w| {
        try testing.expect(!w.failed);
        try testing.expectEqualSlices(ShapeId, &workers[0].shared, &w.shared);
    }
    // No (parent, name) was added twice.
    const own = Transitioner.own_names;
    const expected = 1 + Transitioner.shared_names + workers.len * (own + own / 50);
    try testing.expectEqual(expected, tree.count());
}

test "order of definition produces distinct shapes and distinct indices" {
    var tree = try ShapeTree.init();
    defer tree.deinit(testing.allocator);
    const mem = testing.allocator;

    const x: SymbolId = @fromBackingInt(@intCast(1));
    const y: SymbolId = @fromBackingInt(@intCast(2));

    // `@x` then `@y` versus `@y` then `@x` — same ivars, different layout. This
    // is the case that makes a shape a tree rather than a set, and the reason
    // CRuby warns about inconsistent ivar order.
    const xy = (try tree.transition(mem, (try tree.transition(mem, .root, x)).?, y)).?;
    const yx = (try tree.transition(mem, (try tree.transition(mem, .root, y)).?, x)).?;
    try testing.expect(xy != yx);

    try testing.expectEqual(2, tree.at(xy).fieldCount());
    try testing.expectEqual(2, tree.at(yx).fieldCount());

    // ...and the indices are swapped between them, which is why an inline cache
    // has to key on the shape and not just the name.
    try testing.expectEqual(0, tree.indexOf(xy, x).?);
    try testing.expectEqual(1, tree.indexOf(xy, y).?);
    try testing.expectEqual(0, tree.indexOf(yx, y).?);
    try testing.expectEqual(1, tree.indexOf(yx, x).?);

    // An ivar the shape does not define reads as absent, not as index 0.
    try testing.expectEqual(null, tree.indexOf(xy, @fromBackingInt(@intCast(3))));
}

test "a bound-type edge takes no slot, so the ivars below it keep theirs" {
    var tree = try ShapeTree.init();
    defer tree.deinit(testing.allocator);
    const mem = testing.allocator;

    const x: SymbolId = @fromBackingInt(@intCast(1));
    const ints = TypeSet.initMany(&.{ .fixnum, .bignum }).toBits();
    const bound = (try tree.transitionBoundType(mem, .root, .boundAtoms(ints))).?;
    try testing.expect(bound.created);
    try testing.expectEqual(0, tree.at(bound.id).fieldCount());
    try testing.expectEqual(null, tree.nameOf(tree.at(bound.id).edge));

    const bound_x = (try tree.transition(mem, bound.id, x)).?;
    const plain_x = (try tree.transition(mem, .root, x)).?;
    try testing.expect(bound_x != plain_x);
    try testing.expectEqual(tree.indexOf(plain_x, x).?, tree.indexOf(bound_x, x).?);
    try testing.expectEqual(1, tree.at(bound_x).fieldCount());
}

test "type arguments read back in order from any shape below them" {
    var tree = try ShapeTree.init();
    defer tree.deinit(testing.allocator);
    const mem = testing.allocator;

    const x: SymbolId = @fromBackingInt(@intCast(1));
    const ints = TypeSet.initMany(&.{ .fixnum, .bignum }).toBits();
    const nil = TypeSet.initOne(.nil).toBits();

    // `[Integer, Foo?]`, with `Foo` the class whose id is 812.
    const first = (try tree.transitionBoundType(mem, .root, .boundAtoms(ints))).?;
    const last = (try tree.transitionBoundType(mem, first.id, .boundClass(812, true))).?;
    try testing.expect(last.created);
    const with_x = (try tree.transition(mem, last.id, x)).?;

    var buf: [4]BoundType = undefined;
    const args = tree.boundTypes(with_x, &buf).?;
    try testing.expectEqual(2, args.len);
    try testing.expectEqual(BoundType{ .atoms = ints }, args[0]);
    try testing.expectEqual(BoundType{ .atoms = nil, .type_id = 812 }, args[1]);
    try testing.expectEqual(null, tree.boundTypes(with_x, buf[0..1]));
    try testing.expectEqual(0, tree.boundTypes((try tree.transition(mem, .root, x)).?, &buf).?.len);

    // The same arguments find the same shapes, which is all the interning there is.
    const again = (try tree.transitionBoundType(mem, first.id, .boundClass(812, true))).?;
    try testing.expectEqual(last.id, again.id);
    try testing.expect(!again.created);
    const other = (try tree.transitionBoundType(mem, first.id, .boundClass(813, true))).?;
    try testing.expect(other.id != last.id);
    const required = (try tree.transitionBoundType(mem, first.id, .boundClass(812, false))).?;
    try testing.expect(required.id != last.id);

    // `[Foo | Integer, Foo]`: only a class with other atoms takes two edges.
    const part = (try tree.transitionBoundType(mem, .root, .boundClassPart(812))).?;
    const mixed = (try tree.transitionBoundType(mem, part.id, .boundAtoms(ints))).?;
    const plain = (try tree.transitionBoundType(mem, mixed.id, .boundClass(812, false))).?;
    const two = tree.boundTypes(plain.id, &buf).?;
    try testing.expectEqual(2, two.len);
    try testing.expectEqual(BoundType{ .atoms = ints, .type_id = 812 }, two[0]);
    try testing.expectEqual(BoundType{ .atoms = 0, .type_id = 812 }, two[1]);
}

test "fields skips bound-type edges" {
    var tree = try ShapeTree.init();
    defer tree.deinit(testing.allocator);
    const mem = testing.allocator;

    const x: SymbolId = @fromBackingInt(@intCast(1));
    const y: SymbolId = @fromBackingInt(@intCast(2));
    const bound = (try tree.transitionBoundType(mem, .root, .boundClass(7, false))).?;
    const xy = (try tree.transition(mem, (try tree.transition(mem, bound.id, x)).?, y)).?;

    var it = tree.fields(xy);
    try testing.expectEqual(ShapeTree.Field{ .name = y, .slot = 1 }, it.next().?);
    try testing.expectEqual(ShapeTree.Field{ .name = x, .slot = 0 }, it.next().?);
    try testing.expectEqual(null, it.next());

    var none = tree.fields(bound.id);
    try testing.expectEqual(null, none.next());
}

test "a declaration edge takes no slot and is found with the ivar's slot" {
    var tree = try ShapeTree.init();
    defer tree.deinit(testing.allocator);
    const mem = testing.allocator;

    const x: SymbolId = @fromBackingInt(@intCast(1));
    const y: SymbolId = @fromBackingInt(@intCast(2));
    const ints = TypeSet.initMany(&.{ .fixnum, .bignum }).toBits();
    const dx = (try tree.transitionDecl(mem, .root, .{ .name = x, .atoms = ints })).?;
    const dxy = (try tree.transitionDecl(mem, dx, .{ .name = y, .atoms = 0, .path = @fromBackingInt(@intCast(9)), .cref = 4 })).?;
    try testing.expectEqual(0, tree.at(dxy).fieldCount());

    const declared = tree.lookup(dxy, x);
    try testing.expectEqual(null, declared.slot);
    try testing.expectEqual(ints, declared.decl.?.key.atoms);

    const with_y = (try tree.transition(mem, dxy, y)).?;
    const both = (try tree.transition(mem, with_y, x)).?;
    try testing.expectEqual(1, tree.lookup(both, x).slot.?);
    try testing.expectEqual(ints, tree.lookup(both, x).decl.?.key.atoms);
    try testing.expectEqual(0, tree.lookup(both, y).slot.?);
    try testing.expectEqual(4, tree.lookup(both, y).decl.?.key.cref);
    try testing.expectEqual(ShapeTree.Found{}, tree.lookup(both, @fromBackingInt(@intCast(3))));

    // The ivar's own edge carries the declaration, so finding the slot finds it.
    try testing.expectEqual(tree.decls.at(tree.at(both).edge.typedIvarIndex().?), tree.lookup(both, x).decl.?);
    try testing.expect(tree.at(with_y).edge.typedIvarIndex() != null);
    const z: SymbolId = @fromBackingInt(@intCast(3));
    const with_z = (try tree.transition(mem, both, z)).?;
    try testing.expectEqual(z, tree.at(with_z).edge.plainName().?);
    try testing.expectEqual(2, tree.indexOf(with_z, z).?);
    try testing.expectEqual(1, tree.indexOf(with_z, x).?);

    // Undeclared, the same ivars keep the same slots.
    const plain = (try tree.transition(mem, (try tree.transition(mem, .root, y)).?, x)).?;
    try testing.expectEqual(1, tree.lookup(plain, x).slot.?);
    try testing.expectEqual(null, tree.lookup(plain, x).decl);

    var it = tree.fields(both);
    try testing.expectEqual(ShapeTree.Field{ .name = x, .slot = 1 }, it.next().?);
    try testing.expectEqual(ShapeTree.Field{ .name = y, .slot = 0 }, it.next().?);
    try testing.expectEqual(null, it.next());
}

test "the same declarations in the same order share a shape" {
    var tree = try ShapeTree.init();
    defer tree.deinit(testing.allocator);
    const mem = testing.allocator;

    const x: SymbolId = @fromBackingInt(@intCast(1));
    const ints = TypeSet.initMany(&.{ .fixnum, .bignum }).toBits();
    const nil = TypeSet.initOne(.nil).toBits();
    const a = (try tree.transitionDecl(mem, .root, .{ .name = x, .atoms = ints })).?;
    const b = (try tree.transitionDecl(mem, .root, .{ .name = x, .atoms = ints })).?;
    try testing.expectEqual(a, b);
    try testing.expectEqual(1, tree.decls.next.load(.acquire));

    const other = (try tree.transitionDecl(mem, .root, .{ .name = x, .atoms = nil })).?;
    try testing.expect(other != a);
    const scoped = (try tree.transitionDecl(mem, .root, .{ .name = x, .atoms = ints, .cref = 7 })).?;
    try testing.expect(scoped != a);
}

test "type arguments below declarations read back without them" {
    var tree = try ShapeTree.init();
    defer tree.deinit(testing.allocator);
    const mem = testing.allocator;

    const x: SymbolId = @fromBackingInt(@intCast(1));
    const ints = TypeSet.initMany(&.{ .fixnum, .bignum }).toBits();
    const declared = (try tree.transitionDecl(mem, .root, .{ .name = x, .atoms = ints, .param = 0 })).?;
    const bound = (try tree.transitionBoundType(mem, declared, .boundClass(812, false))).?;
    const with_x = (try tree.transition(mem, bound.id, x)).?;

    var buf: [4]BoundType = undefined;
    const args = tree.boundTypes(with_x, &buf).?;
    try testing.expectEqual(1, args.len);
    try testing.expectEqual(BoundType{ .atoms = 0, .type_id = 812 }, args[0]);
    try testing.expectEqual(0, tree.boundTypes(declared, &buf).?.len);
    try testing.expectEqual(0, tree.lookup(with_x, x).decl.?.key.param);
}

test "a declaration's class is the first one resolved" {
    var tree = try ShapeTree.init();
    defer tree.deinit(testing.allocator);

    const i = (try tree.decls.intern(testing.allocator, .{ .name = @fromBackingInt(@intCast(1)), .atoms = 0 })).?;
    const d = tree.decls.at(i);
    try testing.expectEqual(null, d.classId());
    try testing.expectEqual(5, d.resolve(5));
    try testing.expectEqual(5, d.resolve(6));
    try testing.expectEqual(5, d.classId().?);
}

test "a shape stays 16 bytes" {
    try testing.expectEqual(16, @sizeOf(Shape));
}

test "running out of shapes answers null instead of failing" {
    // A tiny arena so exhaustion is reachable. The root consumes one, leaving
    // three transitions before the tree is full.
    var tree = try ShapeTree.initCapacity(4);
    defer tree.deinit(testing.allocator);
    const mem = testing.allocator;

    var cur: ShapeId = .root;
    for (1..4) |i| {
        cur = (try tree.transition(mem, cur, @fromBackingInt(@intCast(@as(u32, @intCast(i)))))).?;
    }
    try testing.expectEqual(4, tree.count());

    // Full. This is not an error: the caller's answer is to stop tracking a
    // layout and put the object's ivars in a hash instead, the way CRuby falls
    // back to COMPLEX when `shape_get_next` returns NULL.
    try testing.expectEqual(null, try tree.transition(mem, cur, @fromBackingInt(@intCast(99))));
    try testing.expectEqual(4, tree.count());

    // And an existing edge still resolves after the arena is full, so a cache
    // hit keeps working once new shapes stop being available.
    try testing.expectEqual(cur, tree.find(tree.at(cur).parent, tree.at(cur).edge).?);
}

test "a reserved-but-untouched arena does not cost resident memory" {
    // The reason this is `mmap` and not a heap allocation: the default tree
    // reserves 8MiB of address space, and a `Runtime` that never defines an ivar
    // must not pay for it. Nothing portable reads RSS, so what is pinned here is
    // the arithmetic that makes the claim true — the reservation is address
    // space measured in pages, and only the root's page is written.
    var tree = try ShapeTree.init();
    defer tree.deinit(testing.allocator);

    // Every offset the id space can name is backed by the reservation. That is
    // what lets an offset be used unchecked: there is no growable table it could
    // outrun, so the only bound to test is `limit`, and only when allocating.
    try testing.expectEqual(@backingInt(ShapeId.none), tree.arena.len);

    // Hundreds of pages reserved against one shape written, so at most one is
    // dirty. Nothing portable reads RSS, so the ratio is what gets pinned.
    const reserved = tree.arena.len * @sizeOf(Shape);
    try testing.expect(reserved / std.heap.page_size_min >= 100);
    try testing.expectEqual(1, tree.count());
}

test "the shape word matches the layout the JIT encodes" {
    // One 32-bit load at a 4-byte boundary is the whole reason this struct is
    // packed the way it is, so both the width and every bit position are pinned.
    try testing.expectEqual(32, @bitSizeOf(ShapeWord));
    try testing.expectEqual(0, @bitOffsetOf(ShapeWord, "id"));
    try testing.expectEqual(19, @bitOffsetOf(ShapeWord, "frozen"));
    try testing.expectEqual(20, @bitOffsetOf(ShapeWord, "complex"));
    try testing.expectEqual(21, @bitOffsetOf(ShapeWord, "has_object_id"));
    try testing.expectEqual(22, @bitOffsetOf(ShapeWord, "layout"));
    try testing.expectEqual(24, @bitOffsetOf(ShapeWord, "capacity"));

    // No spare bits: widening `id_bits` has to come out of `capacity`, and
    // `capacity` is what unblocks embedded fields.
    try testing.expectEqual(32, id_bits + 3 + 2 + 8);
}

test "guard masks are the documented immediates" {
    try testing.expectEqual(0x0007_FFFF, fieldMask("id"));
    try testing.expectEqual(0x0008_0000, fieldMask("frozen"));
    try testing.expectEqual(0x0010_0000, fieldMask("complex"));
    try testing.expectEqual(0x0020_0000, fieldMask("has_object_id"));
    try testing.expectEqual(0x00C0_0000, fieldMask("layout"));
    try testing.expectEqual(0xFF00_0000, fieldMask("capacity"));

    try testing.expectEqual(0x001F_FFFF, write_mask);
    try testing.expectEqual(0x0017_FFFF, read_mask);
    try testing.expectEqual(0xFFC0_0000, private_mask);

    // object_id is in neither guard: it is derivable from the path, so it adds
    // nothing to a compare that already includes the id.
    try testing.expectEqual(0, write_mask & fieldMask("has_object_id"));
    try testing.expectEqual(0, read_mask & fieldMask("has_object_id"));

    // Nor is layout, which is exactly what the uniform slot offset buys.
    try testing.expectEqual(0, write_mask & fieldMask("layout"));
    try testing.expectEqual(0, read_mask & fieldMask("layout"));
}

test "freezing invalidates a write cache but not a read cache" {
    // The reason FROZEN lives in the word at all: the store fast path never tests
    // it, the guard miss does the work and the slow path raises.
    const w: ShapeWord = .{ .id = .root, .layout = .spilled };
    var frozen = w;
    frozen.frozen = true;

    try testing.expect(w.guard(.write) != frozen.guard(.write));
    try testing.expectEqual(w.guard(.read), frozen.guard(.read));

    // Going complex must miss on both: the storage is a hash, so a dense-index
    // store or load would go to the wrong place.
    var complex = w;
    complex.complex = true;
    try testing.expect(w.guard(.write) != complex.guard(.write));
    try testing.expect(w.guard(.read) != complex.guard(.read));
}

test "an object keeps its cache entries when it spills" {
    // The reason the slot offsets are unified. Outgrowing embedded capacity is a
    // one-way transition every growing object makes; were layout guard input, it
    // would dead-cache every site that had already read that object.
    const embedded: ShapeWord = .{ .id = .root, .layout = .embedded, .capacity = 3 };
    var spilled = embedded;
    spilled.layout = .spilled;
    spilled.capacity = 0; // capacity moves into the side cell

    try testing.expectEqual(embedded.guard(.read), spilled.guard(.read));
    try testing.expectEqual(embedded.guard(.write), spilled.guard(.write));
}

test "capacity and object_id do not perturb either guard" {
    // What the masks buy: one cache entry serving objects that differ in bits the
    // operation does not care about.
    const w: ShapeWord = .{ .id = .root, .layout = .spilled };
    var other = w;
    other.capacity = 12;
    other.has_object_id = true;

    try testing.expectEqual(w.guard(.write), other.guard(.write));
    try testing.expectEqual(w.guard(.read), other.guard(.read));

    // A side-table receiver is not densely indexed, so it must miss — but through
    // `complex`, not through a layout compare, since layout is not guard input.
    var side = w;
    side.layout = .side_table;
    side.complex = true;
    try testing.expect(w.guard(.write) != side.guard(.write));
    try testing.expect(w.guard(.read) != side.guard(.read));
}

test "a transition carries every flag and swaps only the id" {
    var tree = try ShapeTree.init();
    defer tree.deinit(testing.allocator);

    const next = (try tree.transition(testing.allocator, .root, @fromBackingInt(@intCast(1)))).?;
    const before: ShapeWord = .{
        .id = .root,
        .layout = .side_table,
        .frozen = true,
        .capacity = 7,
    };
    const after = before.withId(next);

    // CRuby's `offset | RSHAPE_FLAGS(prev)` (shape.c:382): frozen survives a
    // transition, which is what makes `freeze` a pure bit-or with no tree walk.
    try testing.expectEqual(next, after.id);
    try testing.expect(after.frozen);
    try testing.expectEqual(FieldLayout.side_table, after.layout);
    try testing.expectEqual(7, after.capacity);
}

// -- Test-only Ruby surface: `RubyVM::Shape`. See `builtin/ruby_vm/shape.rb`. --

fn boolValue(b: bool) Value {
    return if (b) Value.qtrue else Value.qfalse;
}

/// Builds `[a, b, c]`. Every caller here passes immediates, so nothing needs holding.
fn tuple(rt: *Runtime, items: []const Value) RtError!Value {
    const arr = try RArray.init(rt, items.len, rt.cArray);
    for (items) |v| arr.cast(RArray).pushPresized(rt.heap, v);
    return arr;
}

/// `Primitive.rb_shape_word_of(obj)` -> `[id, storage, capacity, frozen, complex,
/// has_object_id]`. These live in the object header rather than the tree, so they are
/// the fields only `Shape.of` can answer — `find_by_id` leaves them nil.
pub fn primShapeWordOf(rt: *Runtime, obj: Value) RtError!Value {
    if (!obj.isHeapObject()) {
        return rt.raisef(rt.eTypeError, "{s} has no shape", .{rt.nameOfClassOf(obj)});
    }
    const w = obj.header().shape();
    // `@tagName` so the symbol cannot drift away from `FieldLayout`.
    const storage = Value.fromSymbolId(try rt.intern(@tagName(w.layout)));
    return tuple(rt, &.{
        Value.fromInt(@backingInt(w.id)),
        storage,
        Value.fromInt(w.capacity),
        boolValue(w.frozen),
        boolValue(w.complex),
        boolValue(w.has_object_id),
    });
}

/// `Primitive.rb_shape_node(id)` -> `[edge_name, parent_id, field_count, bound_types,
/// bound_type]`, the tree node `id` names. The root has no edge and no parent, so both
/// read as nil there, and a bound-type edge has no name. `bound_types` is the last
/// bound-type node, nil on unbound shapes. `bound_type` is what a bound-type edge
/// adds: its atoms, or its class (the class's id once it's collected), in an Array
/// with `:nil` when it takes nil too.
pub fn primShapeNode(rt: *Runtime, id: Value) RtError!Value {
    const raw = id.toInt();
    if (raw < 0 or raw >= rt.shared.shapes.count()) {
        return rt.raisef(rt.eIndexError, "no shape with id {d}", .{raw});
    }
    const scope = rt.newScope();
    defer scope.release();
    const node = rt.shared.shapes.at(@fromBackingInt(@intCast(raw)));
    const is_root = node.parent == .none;
    const name = if (is_root) null else rt.shared.shapes.nameOf(node.edge);
    const nilable = if (node.edge.boundClassOf()) |c| c.nilable else false;
    var bound_type = scope.holdRef(if (node.edge.boundClassId()) |type_id|
        boundTypeClass(rt, type_id) orelse Value.fromInt(type_id)
    else if (node.edge.boundAtomsOf()) |atoms|
        try atomNames(rt, atoms)
    else
        Value.qnil);
    if (nilable) {
        const nil_sym = try rt.intern("nil");
        const pair = try RArray.init(rt, 2, rt.cArray);
        pair.cast(RArray).pushPresized(rt.heap, bound_type.get());
        pair.cast(RArray).pushPresized(rt.heap, Value.fromSymbolId(nil_sym));
        bound_type = scope.holdRef(pair);
    }
    const out = try RArray.init(rt, 5, rt.cArray);
    // Read after the allocation, which can move the held `bound_type`.
    const items = [_]Value{
        if (name) |n| Value.fromSymbolId(n) else Value.qnil,
        if (is_root) Value.qnil else Value.fromInt(@backingInt(node.parent)),
        Value.fromInt(node.fieldCount()),
        if (node.boundTypesNode() == .none) Value.qnil else Value.fromInt(@backingInt(node.boundTypesNode())),
        bound_type.get(),
    };
    for (items) |v| out.cast(RArray).pushPresized(rt.heap, v);
    return out;
}

const atom_bits = @bitSizeOf(TypeSet.Bits);
const class_flag: i64 = 1 << (atom_bits + 30);

/// A type argument as a Fixnum, what `getboundtype` gives a check: nothing to
/// allocate, nothing to root.
pub fn boundTypeValue(arg: BoundType) Value {
    var bits: i64 = arg.atoms;
    if (arg.type_id) |id| bits |= class_flag | (@as(i64, id) << atom_bits);
    return Value.fromInt(bits);
}

pub fn boundTypeFromValue(v: Value) BoundType {
    const bits = v.toInt();
    return .{
        .atoms = @intCast(bits & ((1 << atom_bits) - 1)),
        .type_id = if (bits & class_flag != 0) @intCast((bits >> atom_bits) & Edge.max_type_id) else null,
    };
}

/// The most type parameters a class can declare, so the most an object is bound with.
pub const max_bound_types = 16;

/// The type argument `recv` was bound with at `index`, or its class's fixed type
/// there; nil when it has neither.
pub fn boundTypeOf(rt: *Runtime, recv: Value, index: u8) Value {
    if (!recv.isHeapObject()) return Value.qnil;
    var buf: [max_bound_types]BoundType = undefined;
    if (rt.shared.shapes.boundTypes(recv.header().shape().id, &buf)) |args| {
        if (index < args.len) return boundTypeValue(args[index]);
    }
    const owner = RClass.typeParamsOwner(rt.classOf(recv)) orelse return Value.qnil;
    const fixed = owner.typeConstraint(index, .fixed) orelse return Value.qnil;
    const type_id = if (fixed.class) |k| k.cast(RClass).type_id else null;
    if (type_id != null and type_id.? > Edge.max_type_id) return Value.qnil;
    return boundTypeValue(.{ .atoms = fixed.atoms, .type_id = type_id });
}

pub fn fitsBoundType(rt: *const Runtime, val: Value, arg: BoundType) bool {
    return TypeSet.atomIn(val, arg.atoms) or (arg.type_id != null and rt.isKindOfTypeId(val, arg.type_id.?));
}

/// The `TypeError` for a value that fits neither its declared type nor `arg`.
/// Callers make it fatal.
pub fn raiseBoundTypeMismatch(rt: *Runtime, val: Value, atoms: TypeSet.Bits, class: ?Value, arg: BoundType) RtError {
    const scope = rt.newScope();
    defer scope.release();
    // Finding the class takes a lock that can wait out a collection.
    const v = scope.holdRef(val);
    const k = scope.holdRef(class orelse Value.qnil);
    const named = if (class == null) (if (arg.type_id) |id| boundTypeClass(rt, id) else null) else null;
    return rt.raiseDeclaredMismatch(v.get(), atoms | arg.atoms, if (class != null) k.get() else named);
}

/// The class `decl`'s path names, looked up from where the declaration was
/// written and then kept: every later write reads it from `decl`.
fn resolveDeclClass(rt: *Runtime, obj: Value, decl: *Decl) RtError!?u32 {
    var c = rt.classOf(obj);
    const declared = while (c.isHeapObject()) : (c = c.cast(RClass).getSuper()) {
        const owner = c.resolveIClass().cast(RClass);
        if (owner.type_id != decl.key.cref or !owner.ivar_types.isHeapObject()) continue;
        if (owner.ivar_types.cast(IdTable).get(decl.key.name)) |it| break it;
    } else return null;

    const scope = rt.newScope();
    defer scope.release();
    const class = scope.holdRef(try declared.cast(RIvarType).resolveClass(rt) orelse return null);
    if (!class.get().isClass() and !class.get().isModule()) return null;
    try rememberBoundTypeClass(rt, class.get());
    return decl.resolve(class.get().cast(RClass).type_id);
}

/// One type argument as written at a binding: its atoms, and the class it names.
pub const BindArg = struct {
    atoms: TypeSet.Bits,
    class: ?Value = null,
};

/// The shape an object bound with `args` starts from, before it has any ivars.
pub fn boundTypeShape(rt: *Runtime, args: []const BindArg) RtError!ShapeId {
    const scope = rt.newScope();
    defer scope.release();
    // A step can allocate, so every class is held before the first one runs.
    var held: [max_bound_types]@TypeOf(scope.holdRef(Value.qnil)) = undefined;
    if (args.len > held.len) return rt.raisef(rt.eTypeError, "more than {d} type arguments", .{held.len});
    for (args, 0..) |a, i| held[i] = scope.holdRef(a.class orelse Value.qnil);

    var cur: ShapeId = .root;
    for (args, 0..) |a, i| {
        cur = try boundTypeStep(rt, cur, if (a.class != null) held[i].get() else null, a.atoms);
    }
    return cur;
}

/// Type argument `index` of `count` for a fresh `obj`, from `bindtype`. The first
/// checks the count against what `obj`'s class declares.
pub fn bindType(rt: *Runtime, obj_in: Value, class: ?Value, atoms: TypeSet.Bits, index: u8, count: u8) RtError!void {
    const scope = rt.newScope();
    defer scope.release();
    const obj = scope.holdRef(obj_in);

    const cls = rt.classOf(obj.get()).cast(RClass);
    var buf: [128]u8 = undefined;
    const owner = RClass.typeParamsOwner(rt.classOf(obj.get())) orelse
        return rt.raisef(rt.eTypeError, "{s} takes no type arguments", .{cls.class2name(&buf)});
    if (index == 0) {
        const declared = owner.typeParamNames().len;
        const fewest = declared - owner.omittableTypeParams();
        if (count > declared or count < fewest) {
            var want_buf: [32]u8 = undefined;
            const want = if (fewest == declared)
                std.fmt.bufPrint(&want_buf, "{d}", .{declared}) catch unreachable
            else
                std.fmt.bufPrint(&want_buf, "{d}..{d}", .{ fewest, declared }) catch unreachable;
            return rt.raisef(rt.eTypeError, "wrong number of type arguments for {s} (given {d}, expected {s})", .{ cls.class2name(&buf), count, want });
        }
    }
    try checkConstraints(rt, cls, owner, index, class, atoms);

    var cur = obj.get().header().shape().id;
    if (cur == .root) cur = rt.realClassOf(obj.get()).cast(RClass).startShape();
    if (rt.shared.shapes.at(cur).fieldCount() != 0) {
        return rt.raisef(rt.eTypeError, "can't bind type arguments to an object that has instance variables", .{});
    }
    const next = try boundTypeStep(rt, cur, class, atoms);
    // Read after the step, which can allocate.
    const h = obj.get().header();
    h.setShape(h.shape().withId(next));
}

/// `untyped` meets any constraint, as it does any check.
fn checkConstraints(rt: *Runtime, cls: *RClass, owner: *RClass, index: u8, class: ?Value, atoms: TypeSet.Bits) RtError!void {
    if (class == null and atoms == TypeSet.top.toBits()) return;
    if (class) |k| if (!k.isClass() and !k.isModule()) return;
    const arg: RClass.TypeConstraint = .{ .atoms = atoms, .class = class };
    if (owner.typeConstraint(index, .fixed)) |f| {
        const same = f.atoms == atoms and (if (f.class) |fk| class != null and fk == class.? else class == null);
        if (!same) return raiseConstraint(rt, cls, owner, index, "is fixed to", f, arg);
        return;
    }
    if (owner.typeConstraint(index, .upper)) |u| {
        if (!within(rt, arg, u)) return raiseConstraint(rt, cls, owner, index, "must be <", u, arg);
    }
    if (owner.typeConstraint(index, .lower)) |l| {
        if (!within(rt, l, arg)) return raiseConstraint(rt, cls, owner, index, "must be >", l, arg);
    }
}

/// Whether every value of type `sub` is of type `sup`.
fn within(rt: *Runtime, sub: RClass.TypeConstraint, sup: RClass.TypeConstraint) bool {
    const Atom = @import("object.zig").Atom;
    const sub_set = TypeSet.fromBits(sub.atoms);
    const sup_set = TypeSet.fromBits(sup.atoms);
    inline for (@typeInfo(Atom).@"enum".field_names) |n| {
        const a = @field(Atom, n);
        if (sub_set.contains(a) and !sup_set.contains(a)) {
            const k = sup.class orelse return false;
            const name = a.className() orelse return false;
            if (!rt.inheritsFrom(rt.resolveConstant(name), k)) return false;
        }
    }
    if (sub.class) |c| {
        const k = sup.class orelse return false;
        if (!rt.inheritsFrom(c, k)) return false;
    }
    return true;
}

fn raiseConstraint(rt: *Runtime, cls: *RClass, owner: *RClass, index: u8, what: []const u8, bound: RClass.TypeConstraint, arg: RClass.TypeConstraint) RtError {
    var cls_buf: [128]u8 = undefined;
    var bound_buf: [256]u8 = undefined;
    var arg_buf: [256]u8 = undefined;
    const param = rt.shared.symbols.nameOf(owner.typeParamNames()[index].toSymbolId());
    return rt.raisef(rt.eTypeError, "{s}'s {s} {s} {s}, not {s}", .{
        cls.class2name(&cls_buf),
        param,
        what,
        TypeSet.declaredName(&bound_buf, bound.atoms, bound.class),
        TypeSet.declaredName(&arg_buf, arg.atoms, arg.class),
    });
}

/// One bound type's edge below `parent`, or its two when it's a class with atoms
/// other than nil.
fn boundTypeStep(rt: *Runtime, parent: ShapeId, class_in: ?Value, atoms: TypeSet.Bits) RtError!ShapeId {
    const shapes = &rt.shared.shapes;
    const class = class_in orelse {
        const t = try shapes.transitionBoundType(rt.mem, parent, .boundAtoms(atoms)) orelse return error.NotImplemented;
        return t.id;
    };
    if (!class.isClass() and !class.isModule()) return rt.raisef(rt.eTypeError, "a type argument names a {s}, not a class or module", .{rt.nameOfClassOf(class)});
    const type_id = class.cast(RClass).type_id;
    if (type_id > Edge.max_type_id) return rt.raisef(rt.eTypeError, "too many classes for a type argument", .{});
    const whole = atoms & ~nil_atom == 0;
    const edge: Edge = if (whole) .boundClass(type_id, atoms != 0) else .boundClassPart(type_id);
    const t = try shapes.transitionBoundType(rt.mem, parent, edge) orelse return error.NotImplemented;
    if (t.created) try rememberBoundTypeClass(rt, class);
    if (whole) return t.id;
    const rest = try shapes.transitionBoundType(rt.mem, t.id, .boundAtoms(atoms)) orelse return error.NotImplemented;
    return rest.id;
}

pub fn rememberBoundTypeClass(rt: *Runtime, class: Value) RtError!void {
    const scope = rt.newScope();
    defer scope.release();
    // Held first: taking the lock can wait out a collection.
    const c = scope.holdRef(class);
    rt.lockHierarchy();
    defer rt.unlockHierarchy();
    if (!rt.shared.bound_type_classes.isHeapObject()) {
        rt.shared.bound_type_classes = try WeakList.initDefault(rt);
    }
    rt.shared.bound_type_classes = try WeakList.append(rt, rt.shared.bound_type_classes, c.get());
}

/// The class a bound-type edge names, for an error. A linear search: it only
/// runs when a check has already failed.
pub fn boundTypeClass(rt: *Runtime, type_id: u32) ?Value {
    rt.lockHierarchy();
    defer rt.unlockHierarchy();
    if (!rt.shared.bound_type_classes.isHeapObject()) return null;
    for (rt.shared.bound_type_classes.cast(WeakList).slots()) |c| {
        if (c.isHeapObject() and c.cast(RClass).type_id == type_id) return c;
    }
    return null;
}

fn atomNames(rt: *Runtime, atoms: TypeSet.Bits) RtError!Value {
    const scope = rt.newScope();
    defer scope.release();
    const set = TypeSet.fromBits(atoms);
    const arr = scope.hold(RArray, try RArray.init(rt, 0, rt.cArray));
    inline for (@typeInfo(@import("object.zig").Atom).@"enum".field_names) |n| {
        if (set.contains(@field(@import("object.zig").Atom, n))) {
            const sym = Value.fromSymbolId(try rt.intern(n));
            try arr.ptr().push(rt, sym);
        }
    }
    return arr.get();
}

/// `Primitive.rb_shape_tree_info` -> `[used, limit]`. `Shape.shapes_available` is the
/// difference; a test that wants to reach the limit needs to know both.
pub fn primShapeTreeInfo(rt: *Runtime) RtError!Value {
    return tuple(rt, &.{ Value.fromInt(rt.shared.shapes.count()), Value.fromInt(rt.shared.shapes.limit) });
}
