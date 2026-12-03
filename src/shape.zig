const std = @import("std");
const Allocator = std.mem.Allocator;
const SymbolId = @import("symbol.zig").SymbolId;
const Runtime = @import("runtime.zig").Runtime;
const RtError = @import("runtime.zig").Error;
const Value = @import("value.zig").Value;
const RArray = @import("array.zig").RArray;
const TypeSet = @import("object.zig").TypeSet;
const WeakList = @import("weak_list.zig").WeakList;

pub const id_bits = 19;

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

/// What a transition adds: an ivar, or with the top bit set, part of a type argument
/// an object was bound with at allocation, which takes no slot. An argument is an
/// atoms edge, after a class edge when it names a class, so `Foo?` is two edges and
/// `Integer` one.
pub const Edge = enum(u32) {
    _,

    const typearg_bit: u32 = 1 << 31;
    const class_bit: u32 = 1 << 30;
    pub const max_type_id: u32 = class_bit - 1;

    pub fn ivar(n: SymbolId) Edge {
        std.debug.assert(@backingInt(n) & typearg_bit == 0);
        return @fromBackingInt(@backingInt(n));
    }

    pub fn typeArgClass(type_id: u32) Edge {
        std.debug.assert(type_id <= max_type_id);
        return @fromBackingInt(typearg_bit | class_bit | type_id);
    }

    pub fn typeArgAtoms(atoms: TypeSet.Bits) Edge {
        return @fromBackingInt(typearg_bit | @as(u32, atoms));
    }

    pub fn name(self: Edge) ?SymbolId {
        if (@backingInt(self) & typearg_bit != 0) return null;
        return @fromBackingInt(@backingInt(self));
    }

    pub fn isTypeArg(self: Edge) bool {
        return @backingInt(self) & typearg_bit != 0;
    }

    /// The class's `type_id`, on a class edge.
    pub fn typeArgClassId(self: Edge) ?u32 {
        if (@backingInt(self) & (typearg_bit | class_bit) != typearg_bit | class_bit) return null;
        return @backingInt(self) & max_type_id;
    }

    pub fn typeArgAtomsOf(self: Edge) ?TypeSet.Bits {
        if (@backingInt(self) & (typearg_bit | class_bit) != typearg_bit) return null;
        return @intCast(@backingInt(self) & max_type_id);
    }
};

/// A type argument read back off the edges.
pub const TypeArg = struct {
    atoms: TypeSet.Bits,
    type_id: ?u32 = null,
};

pub const Shape = struct {
    edge: Edge,
    parent: ShapeId,
    child: std.atomic.Value(u32) = .init(@backingInt(ShapeId.none)),
    field_count: u8,
    /// The last type-argument node on the path, copied down so reading the
    /// arguments starts there. Three bytes, in what would be padding.
    typeargs_node: [3]u8 = std.mem.toBytes(@as(u24, @backingInt(ShapeId.none)))[0..3].*,

    pub fn firstChild(self: *const Shape) ShapeId {
        return @fromBackingInt(@intCast(self.child.load(.acquire)));
    }

    pub fn typeArgsNode(self: *const Shape) ShapeId {
        return @fromBackingInt(@intCast(std.mem.readInt(u24, &self.typeargs_node, .little)));
    }

    fn setTypeArgsNode(self: *Shape, id: ShapeId) void {
        std.mem.writeInt(u24, &self.typeargs_node, @backingInt(id), .little);
    }
};

/// Shapes never move or change once published, so `find` and `indexOf` never lock.
/// Adding a shape takes `lock`.
pub const ShapeTree = struct {
    arena: []Shape,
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

        var self: Self = .{
            .arena = std.mem.bytesAsSlice(Shape, bytes),
            .limit = limit,
        };

        // The root has to be offset 0, because that is the shape id a freshly
        // allocated object is born with.
        self.arena[0] = .{
            .edge = @fromBackingInt(0),
            .parent = .none,
            .field_count = 0,
        };
        self.next.raw = 1;

        return self;
    }

    pub fn deinit(self: *Self, mem: Allocator) void {
        if (self.index.raw) |x| x.destroy(mem);
        for (self.retired.items) |x| x.destroy(mem);
        self.retired.deinit(mem);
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

    pub fn transition(self: *Self, mem: Allocator, parent: ShapeId, name: SymbolId) !?ShapeId {
        const t = try self.add(mem, parent, .ivar(name)) orelse return null;
        return t.id;
    }

    pub const Added = struct { id: ShapeId, created: bool };

    /// One type-argument edge below `parent`, which is `root` or the edge before
    /// it: an object is bound before it has any ivars. `created` says the edge is
    /// new, which a class edge's caller needs to know.
    pub fn transitionTypeArg(self: *Self, mem: Allocator, parent: ShapeId, edge: Edge) !?Added {
        std.debug.assert(edge.isTypeArg());
        std.debug.assert(parent == .root or self.at(parent).edge.isTypeArg());
        return self.add(mem, parent, edge);
    }

    fn add(self: *Self, mem: Allocator, parent: ShapeId, edge: Edge) !?Added {
        if (self.find(parent, edge)) |existing| return .{ .id = existing, .created = false };

        while (!self.lock.tryLock()) std.Thread.yield() catch {};
        defer self.lock.unlock();
        if (self.find(parent, edge)) |existing| return .{ .id = existing, .created = false };

        // `field_count` is a u8, so a shape 255 ivars deep stops here and the
        // caller goes complex
        const p = self.at(parent);
        const typearg = edge.isTypeArg();
        if (!typearg and p.field_count == std.math.maxInt(u8)) return null;
        const n = self.next.raw;
        if (n >= self.limit) return null;

        // Room is made before the shape exists: a failure here must not leave one
        // allocated that nothing can reach.
        const first = p.firstChild() == .none;
        const index = if (first) null else try self.reserveIndex(mem);

        const id: ShapeId = @fromBackingInt(@intCast(n));
        self.arena[n] = .{
            .edge = edge,
            .parent = parent,
            .field_count = if (typearg) p.field_count else p.field_count + 1,
        };
        self.arena[n].setTypeArgsNode(if (typearg) id else p.typeArgsNode());
        self.next.store(n + 1, .release);
        if (index) |x| {
            self.put(x, id);
            self.indexed += 1;
        } else {
            p.child.store(@backingInt(id), .release);
        }
        return .{ .id = id, .created = true };
    }

    /// The type arguments objects of shape `id` were bound with, in order, or an
    /// empty slice when they weren't. Null when `out` is too short.
    pub fn typeArgs(self: *const Self, id: ShapeId, out: []TypeArg) ?[]TypeArg {
        var cur = self.at(id).typeArgsNode();
        var n: usize = 0;
        // Upward, each argument is its atoms edge, then its class edge if any.
        while (cur != .none and cur != .root) {
            const s = self.at(cur);
            if (s.edge.typeArgAtomsOf()) |atoms| {
                if (n == out.len) return null;
                out[n] = .{ .atoms = atoms };
                n += 1;
            } else out[n - 1].type_id = s.edge.typeArgClassId().?;
            cur = s.parent;
        }
        std.mem.reverse(TypeArg, out[0..n]);
        return out[0..n];
    }

    pub fn indexOf(self: *const Self, id: ShapeId, name: SymbolId) ?u8 {
        var it = self.fields(id);
        while (it.next()) |f| if (f.name == name) return f.slot;
        return null;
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
                if (s.edge.name()) |n| return .{ .name = n, .slot = s.field_count - 1 };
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
    try testing.expectEqual(0, r.field_count);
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
    try testing.expectEqual(1, tree.at(a).field_count);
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
    try testing.expectEqual(1, tree.at(sx).field_count);
    try testing.expectEqual(1, tree.at(sy).field_count);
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

    try testing.expectEqual(2, tree.at(xy).field_count);
    try testing.expectEqual(2, tree.at(yx).field_count);

    // ...and the indices are swapped between them, which is why an inline cache
    // has to key on the shape and not just the name.
    try testing.expectEqual(0, tree.indexOf(xy, x).?);
    try testing.expectEqual(1, tree.indexOf(xy, y).?);
    try testing.expectEqual(0, tree.indexOf(yx, y).?);
    try testing.expectEqual(1, tree.indexOf(yx, x).?);

    // An ivar the shape does not define reads as absent, not as index 0.
    try testing.expectEqual(null, tree.indexOf(xy, @fromBackingInt(@intCast(3))));
}

test "a type-argument edge takes no slot, so the ivars below it keep theirs" {
    var tree = try ShapeTree.init();
    defer tree.deinit(testing.allocator);
    const mem = testing.allocator;

    const x: SymbolId = @fromBackingInt(@intCast(1));
    const ints = TypeSet.initMany(&.{ .fixnum, .bignum }).toBits();
    const bound = (try tree.transitionTypeArg(mem, .root, .typeArgAtoms(ints))).?;
    try testing.expect(bound.created);
    try testing.expectEqual(0, tree.at(bound.id).field_count);
    try testing.expectEqual(null, tree.at(bound.id).edge.name());

    const bound_x = (try tree.transition(mem, bound.id, x)).?;
    const plain_x = (try tree.transition(mem, .root, x)).?;
    try testing.expect(bound_x != plain_x);
    try testing.expectEqual(tree.indexOf(plain_x, x).?, tree.indexOf(bound_x, x).?);
    try testing.expectEqual(1, tree.at(bound_x).field_count);
}

test "type arguments read back in order from any shape below them" {
    var tree = try ShapeTree.init();
    defer tree.deinit(testing.allocator);
    const mem = testing.allocator;

    const x: SymbolId = @fromBackingInt(@intCast(1));
    const ints = TypeSet.initMany(&.{ .fixnum, .bignum }).toBits();
    const nil = TypeSet.initOne(.nil).toBits();

    // `[Integer, Foo?]`, with `Foo` the class whose id is 812.
    const first = (try tree.transitionTypeArg(mem, .root, .typeArgAtoms(ints))).?;
    const class = (try tree.transitionTypeArg(mem, first.id, .typeArgClass(812))).?;
    const last = (try tree.transitionTypeArg(mem, class.id, .typeArgAtoms(nil))).?;
    try testing.expect(class.created);
    const with_x = (try tree.transition(mem, last.id, x)).?;

    var buf: [4]TypeArg = undefined;
    const args = tree.typeArgs(with_x, &buf).?;
    try testing.expectEqual(2, args.len);
    try testing.expectEqual(TypeArg{ .atoms = ints }, args[0]);
    try testing.expectEqual(TypeArg{ .atoms = nil, .type_id = 812 }, args[1]);
    try testing.expectEqual(null, tree.typeArgs(with_x, buf[0..1]));
    try testing.expectEqual(0, tree.typeArgs((try tree.transition(mem, .root, x)).?, &buf).?.len);

    // The same arguments find the same shapes, which is all the interning there is.
    const again = (try tree.transitionTypeArg(mem, first.id, .typeArgClass(812))).?;
    try testing.expectEqual(class.id, again.id);
    try testing.expect(!again.created);
    const other = (try tree.transitionTypeArg(mem, first.id, .typeArgClass(813))).?;
    try testing.expect(other.id != class.id);
}

test "fields skips type-argument edges" {
    var tree = try ShapeTree.init();
    defer tree.deinit(testing.allocator);
    const mem = testing.allocator;

    const x: SymbolId = @fromBackingInt(@intCast(1));
    const y: SymbolId = @fromBackingInt(@intCast(2));
    const class = (try tree.transitionTypeArg(mem, .root, .typeArgClass(7))).?;
    const bound = (try tree.transitionTypeArg(mem, class.id, .typeArgAtoms(0))).?;
    const xy = (try tree.transition(mem, (try tree.transition(mem, bound.id, x)).?, y)).?;

    var it = tree.fields(xy);
    try testing.expectEqual(ShapeTree.Field{ .name = y, .slot = 1 }, it.next().?);
    try testing.expectEqual(ShapeTree.Field{ .name = x, .slot = 0 }, it.next().?);
    try testing.expectEqual(null, it.next());

    var none = tree.fields(bound.id);
    try testing.expectEqual(null, none.next());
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

/// `Primitive.rb_shape_node(id)` -> `[edge_name, parent_id, field_count, typeargs,
/// typearg]`, the tree node `id` names. The root has no edge and no parent, so both
/// read as nil there, and a type-argument edge has no name. `typeargs` is the last
/// type-argument node, nil on unbound shapes. `typearg` is what a type-argument edge
/// adds: its class (or the class's id once it's collected), or its atoms.
pub fn primShapeNode(rt: *Runtime, id: Value) RtError!Value {
    const raw = id.toInt();
    if (raw < 0 or raw >= rt.shared.shapes.count()) {
        return rt.raisef(rt.eIndexError, "no shape with id {d}", .{raw});
    }
    const scope = rt.newScope();
    defer scope.release();
    const node = rt.shared.shapes.at(@fromBackingInt(@intCast(raw)));
    const is_root = node.parent == .none;
    const name = if (is_root) null else node.edge.name();
    const typearg = scope.holdRef(if (node.edge.typeArgClassId()) |type_id|
        typeArgClass(rt, type_id) orelse Value.fromInt(type_id)
    else if (node.edge.typeArgAtomsOf()) |atoms|
        try atomNames(rt, atoms)
    else
        Value.qnil);
    const out = try RArray.init(rt, 5, rt.cArray);
    // Read after the allocation, which can move the held `typearg`.
    const items = [_]Value{
        if (name) |n| Value.fromSymbolId(n) else Value.qnil,
        if (is_root) Value.qnil else Value.fromInt(@backingInt(node.parent)),
        Value.fromInt(node.field_count),
        if (node.typeArgsNode() == .none) Value.qnil else Value.fromInt(@backingInt(node.typeArgsNode())),
        typearg.get(),
    };
    for (items) |v| out.cast(RArray).pushPresized(rt.heap, v);
    return out;
}

const atom_bits = @bitSizeOf(TypeSet.Bits);
const class_flag: i64 = 1 << (atom_bits + 30);

/// A type argument as a Fixnum, what `gettypearg` gives a check: nothing to
/// allocate, nothing to root.
pub fn typeArgValue(arg: TypeArg) Value {
    var bits: i64 = arg.atoms;
    if (arg.type_id) |id| bits |= class_flag | (@as(i64, id) << atom_bits);
    return Value.fromInt(bits);
}

pub fn typeArgFromValue(v: Value) TypeArg {
    const bits = v.toInt();
    return .{
        .atoms = @intCast(bits & ((1 << atom_bits) - 1)),
        .type_id = if (bits & class_flag != 0) @intCast((bits >> atom_bits) & Edge.max_type_id) else null,
    };
}

/// The most type parameters a class can declare, so the most an object is bound with.
pub const max_type_args = 16;

/// The type argument `recv` was bound with at `index`, or its class's fixed type
/// there; nil when it has neither.
pub fn typeArgOf(rt: *Runtime, recv: Value, index: u8) Value {
    const RClass = @import("class.zig").RClass;
    if (!recv.isHeapObject()) return Value.qnil;
    var buf: [max_type_args]TypeArg = undefined;
    if (rt.shared.shapes.typeArgs(recv.header().shape().id, &buf)) |args| {
        if (index < args.len) return typeArgValue(args[index]);
    }
    const owner = RClass.typeParamsOwner(rt.classOf(recv)) orelse return Value.qnil;
    const fixed = owner.typeConstraint(index, .fixed) orelse return Value.qnil;
    const type_id = if (fixed.class) |k| k.cast(RClass).type_id else null;
    if (type_id != null and type_id.? > Edge.max_type_id) return Value.qnil;
    return typeArgValue(.{ .atoms = fixed.atoms, .type_id = type_id });
}

pub fn fitsTypeArg(rt: *const Runtime, val: Value, arg: TypeArg) bool {
    return TypeSet.atomIn(val, arg.atoms) or (arg.type_id != null and rt.isKindOfTypeId(val, arg.type_id.?));
}

/// The `TypeError` for a value that fits neither its declared type nor `arg`.
/// Callers make it fatal.
pub fn raiseTypeArgMismatch(rt: *Runtime, val: Value, atoms: TypeSet.Bits, class: ?Value, arg: TypeArg) RtError {
    const scope = rt.newScope();
    defer scope.release();
    // Finding the class takes a lock that can wait out a collection.
    const v = scope.holdRef(val);
    const k = scope.holdRef(class orelse Value.qnil);
    const named = if (class == null) (if (arg.type_id) |id| typeArgClass(rt, id) else null) else null;
    return rt.raiseDeclaredMismatch(v.get(), atoms | arg.atoms, if (class != null) k.get() else named);
}

/// One type argument as written at a binding: its atoms, and the class it names.
pub const BindArg = struct {
    atoms: TypeSet.Bits,
    class: ?Value = null,
};

/// The shape an object bound with `args` starts from, before it has any ivars.
pub fn typeArgShape(rt: *Runtime, args: []const BindArg) RtError!ShapeId {
    const scope = rt.newScope();
    defer scope.release();
    // A step can allocate, so every class is held before the first one runs.
    var held: [max_type_args]@TypeOf(scope.holdRef(Value.qnil)) = undefined;
    if (args.len > held.len) return rt.raisef(rt.eTypeError, "more than {d} type arguments", .{held.len});
    for (args, 0..) |a, i| held[i] = scope.holdRef(a.class orelse Value.qnil);

    var cur: ShapeId = .root;
    for (args, 0..) |a, i| {
        cur = try typeArgStep(rt, cur, if (a.class != null) held[i].get() else null, a.atoms);
    }
    return cur;
}

/// Type argument `index` of `count` for a fresh `obj`, from `bindtypearg`. The first
/// checks the count against what `obj`'s class declares.
pub fn bindTypeArg(rt: *Runtime, obj_in: Value, class: ?Value, atoms: TypeSet.Bits, index: u8, count: u8) RtError!void {
    const RClass = @import("class.zig").RClass;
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

    const cur = obj.get().header().shape().id;
    if (cur != .root and !rt.shared.shapes.at(cur).edge.isTypeArg()) {
        return rt.raisef(rt.eTypeError, "can't bind type arguments to an object that has instance variables", .{});
    }
    const next = try typeArgStep(rt, cur, class, atoms);
    // Read after the step, which can allocate.
    const h = obj.get().header();
    h.setShape(h.shape().withId(next));
}

/// `untyped` meets any constraint, as it does any check.
fn checkConstraints(rt: *Runtime, cls: *@import("class.zig").RClass, owner: *@import("class.zig").RClass, index: u8, class: ?Value, atoms: TypeSet.Bits) RtError!void {
    if (class == null and atoms == TypeSet.top.toBits()) return;
    if (class) |k| if (!k.isClass() and !k.isModule()) return;
    const arg: @import("class.zig").RClass.TypeConstraint = .{ .atoms = atoms, .class = class };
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
fn within(rt: *Runtime, sub: @import("class.zig").RClass.TypeConstraint, sup: @import("class.zig").RClass.TypeConstraint) bool {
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

fn raiseConstraint(rt: *Runtime, cls: *@import("class.zig").RClass, owner: *@import("class.zig").RClass, index: u8, what: []const u8, bound: @import("class.zig").RClass.TypeConstraint, arg: @import("class.zig").RClass.TypeConstraint) RtError {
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

/// One argument's edges below `parent`: its class's, if it names one, then its atoms'.
fn typeArgStep(rt: *Runtime, parent: ShapeId, class_in: ?Value, atoms: TypeSet.Bits) RtError!ShapeId {
    var cur = parent;
    if (class_in) |class| {
        if (!class.isClass() and !class.isModule()) return rt.raisef(rt.eTypeError, "a type argument names a {s}, not a class or module", .{rt.nameOfClassOf(class)});
        const type_id = class.cast(@import("class.zig").RClass).type_id;
        if (type_id > Edge.max_type_id) return rt.raisef(rt.eTypeError, "too many classes for a type argument", .{});
        const t = try rt.shared.shapes.transitionTypeArg(rt.mem, cur, .typeArgClass(type_id)) orelse return error.NotImplemented;
        cur = t.id;
        if (t.created) try rememberTypeArgClass(rt, class);
    }
    const t = try rt.shared.shapes.transitionTypeArg(rt.mem, cur, .typeArgAtoms(atoms)) orelse return error.NotImplemented;
    return t.id;
}

pub fn rememberTypeArgClass(rt: *Runtime, class: Value) RtError!void {
    const scope = rt.newScope();
    defer scope.release();
    // Held first: taking the lock can wait out a collection.
    const c = scope.holdRef(class);
    rt.lockHierarchy();
    defer rt.unlockHierarchy();
    if (!rt.shared.typearg_classes.isHeapObject()) {
        rt.shared.typearg_classes = try WeakList.initDefault(rt);
    }
    rt.shared.typearg_classes = try WeakList.append(rt, rt.shared.typearg_classes, c.get());
}

/// The class a type-argument edge names, for an error. A linear search: it only
/// runs when a check has already failed.
pub fn typeArgClass(rt: *Runtime, type_id: u32) ?Value {
    rt.lockHierarchy();
    defer rt.unlockHierarchy();
    if (!rt.shared.typearg_classes.isHeapObject()) return null;
    for (rt.shared.typearg_classes.cast(WeakList).slots()) |c| {
        if (c.isHeapObject() and c.cast(@import("class.zig").RClass).type_id == type_id) return c;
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
