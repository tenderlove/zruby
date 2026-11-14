const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = @import("value.zig").Value;

pub const SymbolId = enum(u32) {
    _,

    pub fn toValue(self: SymbolId) Value {
        return Value.fromSymbolId(self);
    }
};

/// Names compiled in at ids `0..names.len`, which a table looks up instead of copying.
pub const Preset = struct {
    names: []const []const u8 = &.{},
    ids: std.StaticStringMap(SymbolId) = .initComptime(.{}),

    /// One name per line.
    fn fromList(comptime text: []const u8) Preset {
        const names, const kvs = comptime blk: {
            @setEvalBranchQuota(10_000_000);
            var n: usize = 0;
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| if (line.len > 0) {
                n += 1;
            };
            var names: [n][]const u8 = undefined;
            var kvs: [n]struct { []const u8, SymbolId } = undefined;
            var i: usize = 0;
            lines.reset();
            while (lines.next()) |line| if (line.len > 0) {
                names[i] = line;
                kvs[i] = .{ line, @fromBackingInt(i) };
                i += 1;
            };
            break :blk .{ names, kvs };
        };
        return .{ .names = &names, .ids = .initComptime(kvs) };
    }
};

/// What every boot interns, from `zruby --dump-symbols` in a Debug build. A name
/// missing here is interned at run time like any other, so a stale list costs only
/// speed.
pub const builtin_preset: Preset = .fromList(@embedFile("builtin_symbols.txt"));

const no_preset: Preset = .{};

pub const SymbolTable = struct {
    preset: *const Preset = &no_preset,
    /// name -> id, for the names past `preset`. Keys are the copies `names` owns,
    /// so they are freed once, there.
    ids: std.StringHashMapUnmanaged(SymbolId) = .empty,
    /// Names past `preset`, in id order: id `preset.names.len + i` is `names[i]`.
    /// Ids are dense, which is what makes `nameOf` a load.
    names: std.ArrayList([]const u8) = .empty,
    /// Encoding index for each symbol past `preset`, parallel to `names`.
    encodings: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *SymbolTable, mem: Allocator) void {
        for (self.names.items) |n| mem.free(n);
        self.names.deinit(mem);
        self.encodings.deinit(mem);
        self.ids.deinit(mem);
    }

    pub fn intern(self: *SymbolTable, mem: Allocator, name: []const u8) !SymbolId {
        return self.internWithEncoding(mem, name, null);
    }

    pub fn internWithEncoding(self: *SymbolTable, mem: Allocator, name: []const u8, enc: ?u8) !SymbolId {
        if (self.lookup(name)) |id| return id;

        const owned = try mem.dupe(u8, name);
        errdefer mem.free(owned);

        const enc_byte: u8 = blk: {
            for (name) |b| {
                if (b & 0x80 != 0) break :blk enc orelse 1; // 1 = utf_8, 0 = us_ascii
            }
            break :blk 0;
        };

        const id: SymbolId = @fromBackingInt(@intCast(self.count()));
        try self.names.append(mem, owned);
        errdefer _ = self.names.pop();
        try self.encodings.append(mem, enc_byte);
        errdefer _ = self.encodings.pop();

        try self.ids.put(mem, owned, id);
        return id;
    }

    pub fn encodingOf(self: *const SymbolTable, id: SymbolId) u8 {
        std.debug.assert(self.isInterned(id));
        const i: usize = @backingInt(id);
        const preset = self.preset.names;
        return if (i < preset.len) 0 else self.encodings.items[i - preset.len];
    }

    pub fn nameOf(self: *const SymbolTable, id: SymbolId) []const u8 {
        std.debug.assert(self.isInterned(id));
        const i: usize = @backingInt(id);
        const preset = self.preset.names;
        return if (i < preset.len) preset[i] else self.names.items[i - preset.len];
    }

    pub fn isInterned(self: *const SymbolTable, id: SymbolId) bool {
        return @backingInt(id) < self.count();
    }

    pub fn lookup(self: *const SymbolTable, name: []const u8) ?SymbolId {
        return self.preset.ids.get(name) orelse self.ids.get(name);
    }

    pub fn count(self: *const SymbolTable) usize {
        return self.preset.names.len + self.names.items.len;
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
