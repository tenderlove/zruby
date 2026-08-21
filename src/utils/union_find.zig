const std = @import("std");

pub fn UnionFind(comptime Index: type) type {
    return struct {
        const Self = @This();

        parent: []Index,
        flat: bool,

        pub fn init(mem: std.mem.Allocator, count: usize) !Self {
            std.debug.assert(count <= std.math.maxInt(Index));

            const parent = try mem.alloc(Index, count);
            for (parent, 0..) |*p, i| p.* = @intCast(i);
            return .{ .parent = parent, .flat = true };
        }

        pub fn deinit(self: *Self, mem: std.mem.Allocator) void {
            mem.free(self.parent);
            self.* = undefined;
        }

        /// The representative of `x`'s set, compressing the path it walked.
        pub fn find(self: *Self, x: Index) Index {
            var r = x;
            while (self.parent[r] != r) r = self.parent[r];

            var w = x;
            while (self.parent[w] != r) {
                const next = self.parent[w];
                self.parent[w] = r;
                w = next;
            }
            return r;
        }

        /// Put `a` and `b` in one set with `b` as the representative: after this,
        /// `classOf` is `b` for every member of either set.
        pub fn unite(self: *Self, a: Index, b: Index) void {
            self.reroot(b);
            const ra = self.find(a);
            if (ra != b) self.parent[ra] = b;
            self.flat = false;
        }

        /// Turn `x` into the root of its own set by reversing its path upward.
        fn reroot(self: *Self, x: Index) void {
            var prev = x;
            var cur = self.parent[x];
            self.parent[x] = x;
            while (true) {
                const next = self.parent[cur];
                self.parent[cur] = prev;
                if (cur == next) break;
                prev = cur;
                cur = next;
            }
        }

        pub fn flatten(self: *Self) void {
            for (self.parent, 0..) |*p, i| p.* = self.find(@intCast(i));
            self.flat = true;
        }

        pub fn classOf(self: *const Self, x: Index) Index {
            std.debug.assert(self.flat);
            return self.parent[x];
        }

        pub fn same(self: *const Self, a: Index, b: Index) bool {
            return self.classOf(a) == self.classOf(b);
        }
    };
}

const Test = UnionFind(u32);

test "every index starts alone, and is its own name" {
    var uf = try Test.init(std.testing.allocator, 4);
    defer uf.deinit(std.testing.allocator);

    for (0..4) |i| try std.testing.expectEqual(@as(u32, @intCast(i)), uf.classOf(@intCast(i)));
    try std.testing.expect(!uf.same(1, 2));
}

test "the second argument names the set, in whichever order it is given" {
    // The contract is the caller's choice, so the two orders have to give the two
    // different answers rather than the same one.
    for ([_][2]u32{ .{ 2, 7 }, .{ 7, 2 } }) |pair| {
        var uf = try Test.init(std.testing.allocator, 8);
        defer uf.deinit(std.testing.allocator);

        uf.unite(pair[0], pair[1]);
        uf.flatten();

        try std.testing.expectEqual(pair[1], uf.classOf(2));
        try std.testing.expectEqual(pair[1], uf.classOf(7));
        try std.testing.expect(uf.same(2, 7));
    }
}

test "a representative chosen from inside a set re-roots that set" {
    var uf = try Test.init(std.testing.allocator, 4);
    defer uf.deinit(std.testing.allocator);

    uf.unite(0, 1);
    uf.unite(2, 1);
    // 1 names the set; now ask for a member that is not the root.
    uf.unite(3, 2);
    uf.flatten();

    for (0..4) |i| try std.testing.expectEqual(2, uf.classOf(@intCast(i)));
}

test "unions compose transitively, and leave other sets alone" {
    var uf = try Test.init(std.testing.allocator, 8);
    defer uf.deinit(std.testing.allocator);

    // Two chains that never touch: nothing merges sets that were not united.
    uf.unite(5, 3);
    uf.unite(3, 1);
    uf.unite(6, 4);
    uf.flatten();

    for ([_]u32{ 1, 3, 5 }) |i| try std.testing.expectEqual(1, uf.classOf(i));
    for ([_]u32{ 4, 6 }) |i| try std.testing.expectEqual(4, uf.classOf(i));
    try std.testing.expect(!uf.same(1, 4));
    try std.testing.expectEqual(7, uf.classOf(7));
}

test "moving the representative down a chain leaves the chain behind it" {
    var uf = try Test.init(std.testing.allocator, 6);
    defer uf.deinit(std.testing.allocator);

    // Each union hands the name to a fresh index, and re-rooting reverses one edge
    // rather than shortening anything: the depth is the price of letting the caller
    // name the set. `flatten` is what pays it back.
    var i: u32 = 5;
    while (i > 0) : (i -= 1) uf.unite(i - 1, i);

    var depth: usize = 0;
    var cur: u32 = 5;
    while (uf.parent[cur] != cur) : (depth += 1) cur = uf.parent[cur];
    try std.testing.expectEqual(4, depth);
    try std.testing.expectEqual(1, uf.find(5));

    uf.flatten();
    for (0..6) |j| try std.testing.expectEqual(1, uf.classOf(@intCast(j)));
}

test "flatten is idempotent, and a later union needs another one" {
    var uf = try Test.init(std.testing.allocator, 4);
    defer uf.deinit(std.testing.allocator);

    uf.unite(1, 2);
    uf.flatten();
    const once = try std.testing.allocator.dupe(u32, uf.parent);
    defer std.testing.allocator.free(once);

    uf.flatten();
    try std.testing.expectEqualSlices(u32, once, uf.parent);

    // A union after flattening un-flattens: `classOf` would be reading a parent
    // rather than a name, which is what its assert is there to catch.
    uf.unite(3, 2);
    try std.testing.expect(!uf.flat);
    uf.flatten();
    for ([_]u32{ 1, 2, 3 }) |i| try std.testing.expectEqual(2, uf.classOf(i));
}
