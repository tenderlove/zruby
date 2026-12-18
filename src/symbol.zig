const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = @import("value.zig").Value;

/// Interned symbol identifier. The named variants occupy fixed ids `0..known_names.len`
/// in `builtin_preset`, so VM code can `switch` on or compare well-known symbols directly
/// without string lookups or per-`Runtime` `id_*` fields.
pub const SymbolId = enum(u32) {
    // Core protocol / VM dispatch ids
    initialize,
    binding,
    method_missing,
    singleton_method_added,
    singleton_method_removed,
    singleton_method_undefined,
    hash,
    @"eql?",
    @"==",
    object_id,
    freeze,
    write,
    yield,
    eval,
    instance_eval,
    module_eval,
    class_eval,
    ruby2_keywords,
    initialize_clone,

    // Virtual globals (no slot in `shared.global_variables`)
    @"$!",
    @"$@",
    @"$~",
    @"$&",
    @"$`",
    @"$'",
    @"$+",
    @"$?",

    // Hooked setter & Ractor-local globals
    @"$$",
    @"$LOAD_PATH",
    @"$LOADED_FEATURES",
    @"$-a",
    @"$-l",
    @"$-p",
    @"$-W",
    @"$FILENAME",
    @"$*",
    @"$<",
    @"$/",
    @"$,",
    @"$\\",
    @"$;",
    @"$stdin",
    @"$stdout",
    @"$>",
    @"$stderr",
    @"$0",
    @"$-i",
    @"$VERBOSE",
    @"$-v",
    @"$-w",
    @"$DEBUG",
    @"$-d",
    @"$_",
    @"$-0",

    // Implicit `it` parameter
    it,
    @"%it",

    _,

    pub fn toValue(self: SymbolId) Value {
        return Value.fromSymbolId(self);
    }
};

/// Names of the named `SymbolId` variants, in exact enum-index order `0..known_names.len`.
const known_names: [@typeInfo(SymbolId).@"enum".field_names.len][]const u8 = blk: {
    const info = @typeInfo(SymbolId).@"enum";
    var out: [info.field_names.len][]const u8 = undefined;
    for (info.field_names, info.field_values, 0..) |name, v, i| {
        if (v != i) @compileError("well-known SymbolId variants must be dense from 0");
        if (name.len == 0) @compileError("well-known SymbolId name must not be empty");
        for (name) |b| {
            if (b >= 0x80 or b == '\n' or b == '\r') @compileError("well-known SymbolId name must be single-line ASCII: " ++ name);
        }
        out[i] = name;
    }
    break :blk out;
};

/// Names compiled in at ids `0..names.len`, which a table looks up instead of copying.
pub const Preset = struct {
    names: []const []const u8 = &.{},
    ids: std.StaticStringMap(SymbolId) = .initComptime(.{}),

    /// Fixed well-known names at `0..fixed.len`, followed by any additional names
    /// (one per line) from `text` not already in `fixed`.
    fn fromList(comptime fixed: []const []const u8, comptime text: []const u8) Preset {
        const names, const kvs = comptime blk: {
            @setEvalBranchQuota(10_000_000);
            var fixed_kvs: [fixed.len]struct { []const u8 } = undefined;
            for (fixed, 0..) |f, i| fixed_kvs[i] = .{f};
            const fixed_set = std.StaticStringMap(void).initComptime(fixed_kvs);

            var n: usize = fixed.len;
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| {
                if (line.len > 0 and !fixed_set.has(line)) n += 1;
            }
            var names: [n][]const u8 = undefined;
            var kvs: [n]struct { []const u8, SymbolId } = undefined;
            var i: usize = 0;
            for (fixed) |f| {
                names[i] = f;
                kvs[i] = .{ f, @fromBackingInt(i) };
                i += 1;
            }
            lines.reset();
            while (lines.next()) |line| {
                if (line.len == 0 or fixed_set.has(line)) continue;
                names[i] = line;
                kvs[i] = .{ line, @fromBackingInt(i) };
                i += 1;
            }
            break :blk .{ names, kvs };
        };
        return .{ .names = &names, .ids = .initComptime(kvs) };
    }
};

/// Well-known symbols plus what every boot interns, from `zruby --dump-symbols` in a
/// Debug build. Names missing from `builtin_symbols.txt` are interned at run time like
/// any other; the named `SymbolId` variants always stay pinned at `0..known_names.len`.
pub const builtin_preset: Preset = .fromList(&known_names, @embedFile("builtin_symbols.txt"));

const no_preset: Preset = .{};

/// Interned names. Lookups never lock: ids only ever get added, and an entry never
/// moves once written. Adding a name takes `lock`.
pub const SymbolTable = struct {
    preset: *const Preset = &no_preset,
    /// Entries by id, preset ids included, in chunks that never move: chunk `k`
    /// holds `chunk_base << k` entries.
    chunks: [chunk_count]std.atomic.Value(?[*]Entry) = @splat(.init(null)),
    /// Ids handed out past `preset`. Published after the entry is written.
    added: std.atomic.Value(u32) = .init(0),
    /// name -> id for the names past `preset`.
    index: std.atomic.Value(?*Index) = .init(null),
    /// Indexes a grow replaced. A reader may still be probing one, so they live
    /// until `deinit`; each is half the size of the next.
    retired: std.ArrayList(*Index) = .empty,
    lock: std.atomic.Mutex = .unlocked,

    pub const Entry = struct {
        /// The name, owned by the table. Empty for a preset id, whose name is
        /// `preset.names[id]`.
        bytes: []const u8 = &.{},
        /// The symbol's frozen String, carrying its encoding: what `Symbol#name`
        /// returns. Set before the id is published for a name with non-ASCII bytes,
        /// on first ask for an ASCII one, whose encoding is US-ASCII.
        str: std.atomic.Value(Value) = .init(Value.absent),
    };

    const chunk_base: usize = 512;
    const chunk_count = 32 - std.math.log2_int(usize, chunk_base);

    /// Open addressing over ids + 1; 0 is an empty slot.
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

    pub fn deinit(self: *SymbolTable, mem: Allocator) void {
        const preset = self.preset.names.len;
        for (preset..self.count()) |i| mem.free(self.entryAt(i).bytes);
        for (&self.chunks, 0..) |*c, k| {
            if (c.raw) |p| mem.free(p[0 .. chunk_base << @intCast(k)]);
        }
        if (self.index.raw) |x| x.destroy(mem);
        for (self.retired.items) |x| x.destroy(mem);
        self.retired.deinit(mem);
    }

    /// Interns `name` with no String. For an ASCII name, or a table outside any
    /// runtime; `Runtime.intern` makes the String a non-ASCII name needs.
    pub fn intern(self: *SymbolTable, mem: Allocator, name: []const u8) !SymbolId {
        if (self.lookup(name)) |id| return id;
        return self.insert(mem, try mem.dupe(u8, name), Value.absent);
    }

    /// Adds `owned`, which the table takes, with `str` as its String, unless another
    /// thread added it first: then `owned` is freed and that id returned.
    pub fn insert(self: *SymbolTable, mem: Allocator, owned: []const u8, str: Value) !SymbolId {
        errdefer mem.free(owned);
        self.acquire();
        defer self.lock.unlock();
        if (self.lookup(owned)) |id| {
            mem.free(owned);
            return id;
        }
        const i = self.count();
        if (i >= std.math.maxInt(u32)) return error.OutOfMemory;
        const index = try self.reserveIndex(mem);
        const e = try self.ensureEntry(mem, i);
        e.bytes = owned;
        e.str.store(str, .monotonic);
        self.added.store(@intCast(i + 1 - self.preset.names.len), .release);
        put(index, owned, @intCast(i));
        return @fromBackingInt(@intCast(i));
    }

    pub fn nameOf(self: *const SymbolTable, id: SymbolId) []const u8 {
        std.debug.assert(self.isInterned(id));
        const i: usize = @backingInt(id);
        const preset = self.preset.names;
        return if (i < preset.len) preset[i] else self.entryAt(i).bytes;
    }

    /// The symbol's String, or null when none has been made yet.
    pub fn stringOf(self: *const SymbolTable, id: SymbolId) ?Value {
        std.debug.assert(self.isInterned(id));
        const c = self.chunks[chunkOf(@backingInt(id)).k].load(.acquire) orelse return null;
        const v = c[chunkOf(@backingInt(id)).off].str.load(.acquire);
        return if (v == Value.absent) null else v;
    }

    /// Records `str` as the symbol's String unless one is already there, and returns
    /// whichever won.
    pub fn publishString(self: *SymbolTable, mem: Allocator, id: SymbolId, str: Value) !Value {
        const i: usize = @backingInt(id);
        const e = if (self.chunks[chunkOf(i).k].load(.acquire)) |c| &c[chunkOf(i).off] else blk: {
            self.acquire();
            defer self.lock.unlock();
            break :blk try self.ensureEntry(mem, i);
        };
        return e.str.cmpxchgStrong(Value.absent, str, .acq_rel, .acquire) orelse str;
    }

    pub fn isInterned(self: *const SymbolTable, id: SymbolId) bool {
        return @backingInt(id) < self.count();
    }

    pub fn lookup(self: *const SymbolTable, name: []const u8) ?SymbolId {
        if (self.preset.ids.get(name)) |id| return id;
        const index = self.index.load(.acquire) orelse return null;
        const mask = index.slots.len - 1;
        var at = hashOf(name) & mask;
        while (true) : (at = (at + 1) & mask) {
            const v = index.slots[at].load(.acquire);
            if (v == 0) return null;
            if (std.mem.eql(u8, self.entryAt(v - 1).bytes, name)) return @fromBackingInt(v - 1);
        }
    }

    pub fn count(self: *const SymbolTable) usize {
        return self.preset.names.len + self.added.load(.acquire);
    }

    /// Visits each symbol's String as a root slot.
    pub fn forEachRoot(self: *SymbolTable, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        for (&self.chunks, 0..) |*c, k| {
            const p = c.raw orelse continue;
            for (p[0 .. chunk_base << @intCast(k)]) |*e| {
                if (e.str.raw.isHeapObject()) visit(ctx, &e.str.raw);
            }
        }
    }

    fn acquire(self: *SymbolTable) void {
        while (!self.lock.tryLock()) std.Thread.yield() catch {};
    }

    fn chunkOf(i: usize) struct { k: usize, off: usize } {
        const j = i + chunk_base;
        const k = std.math.log2_int(usize, j) - std.math.log2_int(usize, chunk_base);
        return .{ .k = k, .off = j - (chunk_base << @intCast(k)) };
    }

    fn entryAt(self: *const SymbolTable, i: usize) *Entry {
        const at = chunkOf(i);
        return &self.chunks[at.k].load(.acquire).?[at.off];
    }

    /// Under `lock`.
    fn ensureEntry(self: *SymbolTable, mem: Allocator, i: usize) !*Entry {
        const at = chunkOf(i);
        if (self.chunks[at.k].raw) |c| return &c[at.off];
        const c = try mem.alloc(Entry, chunk_base << @intCast(at.k));
        @memset(c, .{});
        self.chunks[at.k].store(c.ptr, .release);
        return &c[at.off];
    }

    /// Under `lock`: an index with room for one more name, grown and republished
    /// first if it is half full.
    fn reserveIndex(self: *SymbolTable, mem: Allocator) !*Index {
        const names = self.added.raw;
        if (self.index.raw) |x| {
            if ((names + 1) * 2 <= x.slots.len) return x;
        }
        const old = self.index.raw;
        var len: usize = if (old) |x| x.slots.len * 2 else 1024;
        while ((names + 1) * 2 > len) len *= 2;
        const grown = try Index.create(mem, len);
        errdefer grown.destroy(mem);
        if (old != null) try self.retired.ensureUnusedCapacity(mem, 1);
        const preset = self.preset.names.len;
        for (preset..preset + names) |i| put(grown, self.entryAt(i).bytes, @intCast(i));
        self.index.store(grown, .release);
        if (old) |x| self.retired.appendAssumeCapacity(x);
        return grown;
    }

    fn put(index: *Index, name: []const u8, id: u32) void {
        const mask = index.slots.len - 1;
        var at = hashOf(name) & mask;
        while (index.slots[at].raw != 0) at = (at + 1) & mask;
        index.slots[at].store(id + 1, .release);
    }

    fn hashOf(name: []const u8) usize {
        return @truncate(std.hash.Wyhash.hash(0, name));
    }
};

const testing = std.testing;
const Process = @import("process.zig").Process;
const RString = @import("string.zig").RString;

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

const Interner = struct {
    syms: *SymbolTable,
    tag: usize,
    shared: [shared_names]SymbolId = undefined,
    failed: bool = false,

    const shared_names = 300;
    const own_names = 3000;

    fn run(self: *Interner) void {
        self.work() catch {
            self.failed = true;
        };
    }

    fn work(self: *Interner) !void {
        const mem = std.heap.smp_allocator;
        var buf: [32]u8 = undefined;
        for (0..own_names) |i| {
            const own = try std.fmt.bufPrint(&buf, "t{d}_{d}", .{ self.tag, i });
            const id = try self.syms.intern(mem, own);
            if (!std.mem.eql(u8, self.syms.nameOf(id), own)) return error.WrongName;
            const shared = try std.fmt.bufPrint(&buf, "shared_{d}", .{i % shared_names});
            const sid = try self.syms.intern(mem, shared);
            if (self.syms.lookup(shared) != sid) return error.WrongLookup;
            if (i < shared_names) self.shared[i] = sid;
        }
    }
};

test "threads interning overlapping names agree on every id" {
    const mem = std.heap.smp_allocator;
    var syms: SymbolTable = .{};
    defer syms.deinit(mem);

    var workers: [8]Interner = undefined;
    var threads: [8]std.Thread = undefined;
    for (&workers, &threads, 0..) |*w, *t, i| {
        w.* = .{ .syms = &syms, .tag = i };
        t.* = try std.Thread.spawn(.{}, Interner.run, .{w});
    }
    for (threads) |t| t.join();

    for (workers) |w| {
        try testing.expect(!w.failed);
        try testing.expectEqualSlices(SymbolId, &workers[0].shared, &w.shared);
    }
    try testing.expectEqual(Interner.shared_names + workers.len * Interner.own_names, syms.count());
    var buf: [32]u8 = undefined;
    for (0..workers.len) |t| for (0..Interner.own_names) |i| {
        const name = try std.fmt.bufPrint(&buf, "t{d}_{d}", .{ t, i });
        try testing.expectEqualStrings(name, syms.nameOf(syms.lookup(name).?));
    };
}

test "Symbol#name and #to_s return the symbol's frozen String, in its encoding" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\a = :plain.name
        \\GC.start
        \\l = "caf\xE9".b.to_sym
        \\[a.frozen?, a.equal?(:plain.to_s), a.encoding, :"é".encoding, l.encoding, l.name.encoding,
        \\ "abc".b.to_sym.encoding].inspect
    );
    try testing.expectEqualStrings(
        "[true, true, #<Encoding:UTF-8>, #<Encoding:UTF-8>, #<Encoding:BINARY (ASCII-8BIT)>, #<Encoding:BINARY (ASCII-8BIT)>, #<Encoding:UTF-8>]",
        out.cast(RString).slice(),
    );
}

test "well-known SymbolIds occupy fixed prefix of builtin_preset with no duplicates" {
    const info = @typeInfo(SymbolId).@"enum";
    inline for (info.field_names, info.field_values, 0..) |expected, v, i| {
        const id: SymbolId = @fromBackingInt(v);
        try testing.expectEqual(@as(u32, i), @backingInt(id));
        try testing.expectEqualStrings(expected, builtin_preset.names[i]);
        try testing.expectEqual(id, builtin_preset.ids.get(expected).?);
    }

    // Verify no duplicate names in builtin_preset (deduplication against builtin_symbols.txt).
    var seen: std.hash_map.String(void) = .empty;
    defer seen.deinit(testing.allocator);
    for (builtin_preset.names) |name| {
        const gop = try seen.getOrPut(testing.allocator, name);
        try testing.expect(!gop.found_existing);
    }

    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    const rt = vm.runtime();
    inline for (info.field_names, info.field_values) |expected, v| {
        const id: SymbolId = @fromBackingInt(v);
        try testing.expectEqual(id, try rt.intern(expected));
        try testing.expectEqualStrings(expected, rt.shared.symbols.nameOf(id));
    }
}
