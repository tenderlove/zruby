const std = @import("std");
const Allocator = std.mem.Allocator;
const SymbolId = @import("symbol.zig").SymbolId;
const Runtime = @import("runtime.zig").Runtime;
const RtError = @import("runtime.zig").Error;
const Value = @import("value.zig").Value;
const RArray = @import("array.zig").RArray;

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

/// A tuple of type arguments an object was bound with when it was allocated.
pub const TypeArgsId = enum(u16) {
    none = 0,
    _,
};

/// What a transition adds: an ivar, or with the top bit set, the type arguments
/// of an object bound at allocation, which take no slot.
pub const Edge = enum(u32) {
    _,

    const typeargs_bit: u32 = 1 << 31;

    pub fn ivar(n: SymbolId) Edge {
        std.debug.assert(@backingInt(n) & typeargs_bit == 0);
        return @fromBackingInt(@backingInt(n));
    }

    pub fn typeargs(id: TypeArgsId) Edge {
        return @fromBackingInt(typeargs_bit | @backingInt(id));
    }

    pub fn name(self: Edge) ?SymbolId {
        if (@backingInt(self) & typeargs_bit != 0) return null;
        return @fromBackingInt(@backingInt(self));
    }

    pub fn typeArgs(self: Edge) ?TypeArgsId {
        if (@backingInt(self) & typeargs_bit == 0) return null;
        return @fromBackingInt(@as(u16, @truncate(@backingInt(self))));
    }
};

pub const Shape = struct {
    edge: Edge,
    parent: ShapeId,
    child: std.atomic.Value(u32) = .init(@backingInt(ShapeId.none)),
    field_count: u8,
    /// Copied down from the one `typeargs` edge on the path, so reading it never
    /// walks the tree.
    typeargs: TypeArgsId = .none,

    pub fn firstChild(self: *const Shape) ShapeId {
        return @fromBackingInt(@intCast(self.child.load(.acquire)));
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
        return self.add(mem, parent, .ivar(name));
    }

    /// The shape an object starts from when it is bound to `id` at allocation, before
    /// it has any ivars.
    pub fn transitionTypeArgs(self: *Self, mem: Allocator, id: TypeArgsId) !?ShapeId {
        std.debug.assert(id != .none);
        return self.add(mem, .root, .typeargs(id));
    }

    fn add(self: *Self, mem: Allocator, parent: ShapeId, edge: Edge) !?ShapeId {
        if (self.find(parent, edge)) |existing| return existing;

        while (!self.lock.tryLock()) std.Thread.yield() catch {};
        defer self.lock.unlock();
        if (self.find(parent, edge)) |existing| return existing;

        // `field_count` is a u8, so a shape 255 ivars deep stops here and the
        // caller goes complex
        const p = self.at(parent);
        const typeargs = edge.typeArgs();
        if (typeargs == null and p.field_count == std.math.maxInt(u8)) return null;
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
            .field_count = if (typeargs == null) p.field_count + 1 else p.field_count,
            .typeargs = typeargs orelse p.typeargs,
        };
        self.next.store(n + 1, .release);
        if (index) |x| {
            self.put(x, id);
            self.indexed += 1;
        } else {
            p.child.store(@backingInt(id), .release);
        }
        return id;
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

test "a typeargs edge takes no slot, so the ivars below it keep theirs" {
    var tree = try ShapeTree.init();
    defer tree.deinit(testing.allocator);
    const mem = testing.allocator;

    const x: SymbolId = @fromBackingInt(@intCast(1));
    const ints: TypeArgsId = @fromBackingInt(1);
    const bound = (try tree.transitionTypeArgs(mem, ints)).?;
    try testing.expectEqual(0, tree.at(bound).field_count);
    try testing.expectEqual(ints, tree.at(bound).edge.typeArgs().?);
    try testing.expectEqual(null, tree.at(bound).edge.name());

    const bound_x = (try tree.transition(mem, bound, x)).?;
    const plain_x = (try tree.transition(mem, .root, x)).?;
    try testing.expect(bound_x != plain_x);
    try testing.expectEqual(tree.indexOf(plain_x, x).?, tree.indexOf(bound_x, x).?);
    try testing.expectEqual(1, tree.at(bound_x).field_count);
}

test "type args are copied down every transition and differ by tuple" {
    var tree = try ShapeTree.init();
    defer tree.deinit(testing.allocator);
    const mem = testing.allocator;

    const x: SymbolId = @fromBackingInt(@intCast(1));
    const y: SymbolId = @fromBackingInt(@intCast(2));
    const ints: TypeArgsId = @fromBackingInt(1);
    const strs: TypeArgsId = @fromBackingInt(2);

    const a = (try tree.transitionTypeArgs(mem, ints)).?;
    try testing.expectEqual(a, (try tree.transitionTypeArgs(mem, ints)).?);
    const b = (try tree.transitionTypeArgs(mem, strs)).?;
    try testing.expect(a != b);

    const axy = (try tree.transition(mem, (try tree.transition(mem, a, x)).?, y)).?;
    try testing.expectEqual(ints, tree.at(axy).typeargs);
    try testing.expectEqual(strs, tree.at((try tree.transition(mem, b, x)).?).typeargs);
    try testing.expectEqual(TypeArgsId.none, tree.at((try tree.transition(mem, .root, x)).?).typeargs);
}

test "fields skips the typeargs edge" {
    var tree = try ShapeTree.init();
    defer tree.deinit(testing.allocator);
    const mem = testing.allocator;

    const x: SymbolId = @fromBackingInt(@intCast(1));
    const y: SymbolId = @fromBackingInt(@intCast(2));
    const bound = (try tree.transitionTypeArgs(mem, @fromBackingInt(1))).?;
    const xy = (try tree.transition(mem, (try tree.transition(mem, bound, x)).?, y)).?;

    var it = tree.fields(xy);
    try testing.expectEqual(ShapeTree.Field{ .name = y, .slot = 1 }, it.next().?);
    try testing.expectEqual(ShapeTree.Field{ .name = x, .slot = 0 }, it.next().?);
    try testing.expectEqual(null, it.next());

    var none = tree.fields(bound);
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

/// `Primitive.rb_shape_node(id)` -> `[edge_name, parent_id, field_count, typeargs]`,
/// the tree node `id` names. The root has no edge and no parent, so both read as nil
/// there, and a typeargs edge has no name. `typeargs` is nil on unbound shapes.
pub fn primShapeNode(rt: *Runtime, id: Value) RtError!Value {
    const raw = id.toInt();
    if (raw < 0 or raw >= rt.shared.shapes.count()) {
        return rt.raisef(rt.eIndexError, "no shape with id {d}", .{raw});
    }
    const node = rt.shared.shapes.at(@fromBackingInt(@intCast(raw)));
    const is_root = node.parent == .none;
    const name = if (is_root) null else node.edge.name();
    return tuple(rt, &.{
        if (name) |n| Value.fromSymbolId(n) else Value.qnil,
        if (is_root) Value.qnil else Value.fromInt(@backingInt(node.parent)),
        Value.fromInt(node.field_count),
        if (node.typeargs == .none) Value.qnil else Value.fromInt(@backingInt(node.typeargs)),
    });
}

/// `Primitive.rb_shape_tree_info` -> `[used, limit]`. `Shape.shapes_available` is the
/// difference; a test that wants to reach the limit needs to know both.
pub fn primShapeTreeInfo(rt: *Runtime) RtError!Value {
    return tuple(rt, &.{ Value.fromInt(rt.shared.shapes.count()), Value.fromInt(rt.shared.shapes.limit) });
}
