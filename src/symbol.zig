const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = @import("value.zig").Value;

pub const SymbolId = enum(u32) {
    _,

    pub fn toValue(self: SymbolId) Value {
        return Value.fromSymbolId(self);
    }
};

pub const SymbolTable = struct {
    /// name -> id. Keys are the copies `names` owns, so they are freed once, there.
    ids: std.StringHashMapUnmanaged(SymbolId) = .empty,
    /// id -> name, indexed by the id. The id *is* the index, which is what makes
    /// `nameOf` a load and keeps ids dense.
    names: std.ArrayList([]const u8) = .empty,

    pub fn deinit(self: *SymbolTable, mem: Allocator) void {
        for (self.names.items) |n| mem.free(n);
        self.names.deinit(mem);
        self.ids.deinit(mem);
    }

    pub fn intern(self: *SymbolTable, mem: Allocator, name: []const u8) !SymbolId {
        if (self.ids.get(name)) |id| return id;

        const owned = try mem.dupe(u8, name);
        errdefer mem.free(owned);

        const id: SymbolId = @fromBackingInt(@intCast(self.names.items.len));
        try self.names.append(mem, owned);
        errdefer _ = self.names.pop();

        try self.ids.put(mem, owned, id);
        return id;
    }

    pub fn nameOf(self: *const SymbolTable, id: SymbolId) []const u8 {
        std.debug.assert(self.isInterned(id));
        return self.names.items[@backingInt(id)];
    }

    pub fn isInterned(self: *const SymbolTable, id: SymbolId) bool {
        return @backingInt(id) < self.names.items.len;
    }

    pub fn lookup(self: *const SymbolTable, name: []const u8) ?SymbolId {
        return self.ids.get(name);
    }

    pub fn count(self: *const SymbolTable) usize {
        return self.names.items.len;
    }
};

const testing = std.testing;
const Process = @import("process.zig").Process;

test "interning the same name twice gives the same id and does not grow the table" {
    const mem = testing.allocator;
    var syms: SymbolTable = .{};
    defer syms.deinit(mem);

    const first = try syms.intern(mem, "Object");
    try testing.expectEqual(1, syms.count());

    const again = try syms.intern(mem, "Object");
    try testing.expectEqual(first, again);
    try testing.expectEqual(1, syms.count());
}

test "distinct names get distinct ids, and every id names itself back" {
    const mem = testing.allocator;
    var syms: SymbolTable = .{};
    defer syms.deinit(mem);

    const wanted = [_][]const u8{ "BasicObject", "Object", "Module", "Class", "String" };
    var ids: [wanted.len]SymbolId = undefined;
    for (wanted, 0..) |name, i| ids[i] = try syms.intern(mem, name);

    try testing.expectEqual(wanted.len, syms.count());
    for (wanted, ids) |name, id| {
        try testing.expectEqualStrings(name, syms.nameOf(id));
    }
    // Dense from zero, so `nameOf` can index rather than search.
    for (ids, 0..) |id, i| try testing.expectEqual(i, @backingInt(id));
}

test "the table owns its names, so a caller's buffer can go away" {
    const mem = testing.allocator;
    var syms: SymbolTable = .{};
    defer syms.deinit(mem);

    // Interned from a mutable buffer, the way a name read out of an ISeq's string
    // table is interned from memory the ISeq owns and will free.
    var buf = [_]u8{ 'M', 'y', 'C', 'l', 'a', 's', 's' };
    const id = try syms.intern(mem, &buf);

    // The caller's bytes change (freeing them is what actually happens; scribbling is
    // the observable version of it). A borrowed key would take the map's own lookups
    // down with it, not just `nameOf`.
    @memset(&buf, '!');
    try testing.expectEqualStrings("MyClass", syms.nameOf(id));
    try testing.expectEqual(id, syms.lookup("MyClass"));
    try testing.expectEqual(null, syms.lookup("!!!!!!!"));
}

test "looking up a name that was never interned finds nothing and creates nothing" {
    const mem = testing.allocator;
    var syms: SymbolTable = .{};
    defer syms.deinit(mem);

    _ = try syms.intern(mem, "Object");
    try testing.expectEqual(null, syms.lookup("Nonesuch"));
    try testing.expectEqual(1, syms.count());
}

test "isInterned tells a real id from one cast out of thin air" {
    const mem = testing.allocator;
    var syms: SymbolTable = .{};
    defer syms.deinit(mem);

    const a = try syms.intern(mem, "a");
    const b = try syms.intern(mem, "b");
    try testing.expect(syms.isInterned(a));
    try testing.expect(syms.isInterned(b));

    // One past the end, and a wild one. Ids are dense, so the first id this table
    // has never handed out is exactly `count`.
    try testing.expect(!syms.isInterned(@fromBackingInt(@intCast(syms.count()))));
    try testing.expect(!syms.isInterned(@fromBackingInt(9999)));

    // Nothing is interned in a fresh table, not even id 0.
    var empty: SymbolTable = .{};
    defer empty.deinit(mem);
    try testing.expect(!empty.isInterned(@fromBackingInt(0)));
}

test "interpolated symbol" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    {
        const sym = try vm.evalString(mem, ":\"hello world\"");
        try testing.expect(sym.isSymbol());
        try testing.expectEqualStrings("hello world", vm.id2name(sym.toSymbolId()));
    }

    const sym = try vm.evalString(mem, "x = 'hello'; :\"#{x} world\"");
    try testing.expect(sym.isSymbol());
    try testing.expectEqualStrings("hello world", vm.id2name(sym.toSymbolId()));
}
