const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;
const Runtime = @import("runtime.zig").Runtime;

/// Interned symbol identifier. The named variants occupy fixed ids `0..known_names.len`
/// in `builtin_preset`, so VM code can `switch` on or compare well-known symbols directly
/// without string lookups or per-`Runtime` `id_*` fields.
///
/// SymbolId (u32):
///
///   31  29 28 27  25 24                                       0
///  +------+--+------+-------------------------------------------+
///  | 000  | D| kind |                index (25b)                |
///  +------+--+------+-------------------------------------------+
///     |     |    |                       |
///     |     |    |                       +-- D=0 (static):  0..known_names..preset..staticCount
///     |     |    |                           D=1 (dynamic): 0..dynamicCount
///     |     |    +-- `SymbolKind`, from the name when it is interned
///     |     +-- dynamic_bit (1 << 28): 0 = static, 1 = dynamic
///     +-- always 0 so every SymbolId fits in shape.Edge's 29-bit ivar payload
///
/// Inside a 64-bit Value ((id << 8) | 0x0c):
///
///   63             40 39       37 36 35   33 32                 8 7        0
///  +-----------------+-----------+--+------+--------------------+----------+
///  |       0         |    000    | D| kind |    index (25b)     |   0x0c   |
///  +-----------------+-----------+--+------+--------------------+----------+
///                     \_______________ SymbolId ______________/  SYMBOL_TAG
/// What a name is spelled as, so a check like "is this an ivar" is a mask, not a
/// look at the bytes.
pub const SymbolKind = enum(u3) {
    other,
    /// `@x`
    instance,
    /// `@@x`
    class,
    /// `$x`
    global,

    pub fn of(name: []const u8) SymbolKind {
        if (name.len < 2) return .other;
        return switch (name[0]) {
            '$' => .global,
            '@' => if (name[1] != '@')
                (if (isIdent(name[1..])) .instance else .other)
            else if (isIdent(name[2..]))
                .class
            else
                .other,
            else => .other,
        };
    }

    fn isIdent(tail: []const u8) bool {
        if (tail.len == 0) return false;
        const first = tail[0];
        if (!(std.ascii.isAlphabetic(first) or first == '_' or first >= 0x80)) return false;
        for (tail[1..]) |ch| {
            if (!(std.ascii.isAlphanumeric(ch) or ch == '_' or ch >= 0x80)) return false;
        }
        return true;
    }
};

const kind_shift = 25;
const global_kind_bits: u32 = @as(u32, @backingInt(SymbolKind.global)) << kind_shift;

pub const SymbolId = enum(u32) {
    // Core protocol / VM dispatch ids
    initialize,
    binding,
    method_missing,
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
    initialize_copy,
    initialize_dup,
    @"respond_to?",
    @"respond_to_missing?",
    to_str,

    // Implicit `it` parameter
    it,
    @"%it",

    // Method table hooks
    method_added,
    method_removed,
    method_undefined,
    singleton_method_added,
    singleton_method_removed,
    singleton_method_undefined,

    // Called when a constant is set
    const_added,

    // Where a module keeps its autoloads
    __autoload__,
    __members__,

    // Virtual globals (no slot in `shared.global_variables`)
    // Last, so only the first needs a value: it carries the global kind, and the
    // rest count up from it. The number is how many names come before.
    @"$!" = global_kind_bits | 32,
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
    @"$=",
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
    @"$.",

    _,

    /// Bit 28 distinguishes dynamic symbols from dense static IDs while keeping
    /// every `SymbolId` within `shape.Edge`'s 29-bit ivar payload.
    pub const dynamic_bit: u32 = 1 << 28;
    pub const index_bits = kind_shift;
    const index_mask: u32 = (1 << index_bits) - 1;

    pub fn toValue(self: SymbolId) Value {
        return Value.fromSymbolId(self);
    }

    pub inline fn isStatic(self: SymbolId) bool {
        return (@backingInt(self) & dynamic_bit) == 0;
    }

    pub inline fn isDynamic(self: SymbolId) bool {
        return (@backingInt(self) & dynamic_bit) != 0;
    }

    pub inline fn kind(self: SymbolId) SymbolKind {
        return @fromBackingInt(@intCast(@as(u3, @truncate(@backingInt(self) >> kind_shift))));
    }

    pub inline fn staticIndex(self: SymbolId) u32 {
        std.debug.assert(self.isStatic());
        return @backingInt(self) & index_mask;
    }

    pub inline fn dynamicIndex(self: SymbolId) u32 {
        std.debug.assert(self.isDynamic());
        return @backingInt(self) & index_mask;
    }

    pub inline fn fromStaticIndex(idx: u32, k: SymbolKind) SymbolId {
        std.debug.assert(idx <= index_mask);
        return @fromBackingInt((@as(u32, @backingInt(k)) << kind_shift) | idx);
    }

    pub inline fn fromDynamicIndex(idx: u32, k: SymbolKind) SymbolId {
        std.debug.assert(idx <= index_mask);
        return @fromBackingInt(dynamic_bit | (@as(u32, @backingInt(k)) << kind_shift) | idx);
    }
};

/// Names of the named `SymbolId` variants, in exact enum-index order `0..known_names.len`.
const known_names: [@typeInfo(SymbolId).@"enum".field_names.len][]const u8 = blk: {
    const info = @typeInfo(SymbolId).@"enum";
    var out: [info.field_names.len][]const u8 = undefined;
    for (info.field_names, info.field_values, 0..) |name, v, i| {
        const id: SymbolId = @fromBackingInt(v);
        if (id.staticIndex() != i) @compileError("well-known SymbolId variants must be dense from 0: " ++ name);
        if (id.kind() != SymbolKind.of(name)) @compileError("well-known SymbolId variant has the wrong kind: " ++ name);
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
                kvs[i] = .{ f, SymbolId.fromStaticIndex(i, .of(f)) };
                i += 1;
            }
            lines.reset();
            while (lines.next()) |line| {
                if (line.len == 0 or fixed_set.has(line)) continue;
                names[i] = line;
                kvs[i] = .{ line, SymbolId.fromStaticIndex(i, .of(line)) };
                i += 1;
            }
            break :blk .{ names, kvs };
        };
        return .{ .names = &names, .ids = .initComptime(kvs) };
    }

    pub fn idAt(self: *const Preset, i: usize) SymbolId {
        return SymbolId.fromStaticIndex(@intCast(i), .of(self.names[i]));
    }
};

/// Well-known symbols plus what every boot interns, from `zruby --dump-symbols` in a
/// Debug build. Names missing from `builtin_symbols.txt` are interned at run time like
/// any other; the named `SymbolId` variants always stay pinned at `0..known_names.len`.
pub const builtin_preset: Preset = .fromList(&known_names, @embedFile("builtin_symbols.txt"));

const no_preset: Preset = .{};

/// Interned names. Lookups never lock: ids only ever get added, and an entry never
/// moves once written. Adding a name takes `lock`. Static ids (preset + source) stay
/// dense from 0; dynamic ids (runtime `to_sym`, etc.) carry `SymbolId.dynamic_bit`.
pub const SymbolTable = struct {
    preset: *const Preset = &no_preset,
    /// Static entries by id, preset ids included, in chunks that never move: chunk `k`
    /// holds `chunk_base << k` entries.
    chunks: [chunk_count]std.atomic.Value(?[*]Entry) = @splat(.init(null)),
    /// Dynamic entries by `id.dynamicIndex()`, in the same chunk layout.
    dynamic_chunks: [chunk_count]std.atomic.Value(?[*]Entry) = @splat(.init(null)),
    /// Static ids handed out past `preset`. Published after the entry is written.
    added: std.atomic.Value(u32) = .init(0),
    /// Dynamic ids handed out. Published after the entry is written.
    dynamic_added: std.atomic.Value(u32) = .init(0),
    /// name -> encoded slot for non-preset names (both static and dynamic).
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
        /// For pinned dynamic entries (`dynamic_chunks`), the rooted `RSymbol`
        /// heap object. Absent for static entries.
        sym: std.atomic.Value(Value) = .init(Value.absent),
    };

    const chunk_base: usize = 512;
    const chunk_count = (SymbolId.index_bits + 1) - std.math.log2_int(usize, chunk_base);
    const max_index: usize = (1 << SymbolId.index_bits) - 1;

    /// Open addressing over encoded slots: 0 is empty, and an id is stored as its
    /// value plus one.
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

    inline fn encodeSlot(id: SymbolId) u32 {
        return @backingInt(id) + 1;
    }

    inline fn decodeSlot(v: u32) SymbolId {
        std.debug.assert(v != 0);
        return @fromBackingInt(v - 1);
    }

    pub fn deinit(self: *SymbolTable, mem: Allocator) void {
        const preset = self.preset.names.len;
        for (preset..self.staticCount()) |i| mem.free(entryAtChunks(&self.chunks, i).bytes);
        for (0..self.dynamicCount()) |i| mem.free(entryAtChunks(&self.dynamic_chunks, i).bytes);
        for (&self.chunks, 0..) |*c, k| {
            if (c.raw) |p| mem.free(p[0 .. chunk_base << @intCast(k)]);
        }
        for (&self.dynamic_chunks, 0..) |*c, k| {
            if (c.raw) |p| mem.free(p[0 .. chunk_base << @intCast(k)]);
        }
        if (self.index.raw) |x| x.destroy(mem);
        for (self.retired.items) |x| x.destroy(mem);
        self.retired.deinit(mem);
    }

    /// Interns `name` as a static symbol with no String. For an ASCII name, or a table
    /// outside any runtime; `Runtime.intern` makes the String a non-ASCII name needs.
    pub fn intern(self: *SymbolTable, mem: Allocator, name: []const u8) !SymbolId {
        if (self.lookup(name)) |id| return id;
        return self.insert(mem, try mem.dupe(u8, name), Value.absent);
    }

    /// Adds `owned` as a static symbol, which the table takes, with `str` as its String,
    /// unless another thread added it first: then `owned` is freed and that id returned.
    pub fn insert(self: *SymbolTable, mem: Allocator, owned: []const u8, str: Value) !SymbolId {
        return self.insertKind(mem, owned, str, false);
    }

    /// Pins an existing heap `RSymbol` into `dynamic_chunks`, rooting it for the
    /// lifetime of the process so `id -> sym` preserves Ruby object identity.
    pub fn insertPinnedDynamic(self: *SymbolTable, mem: Allocator, owned: []const u8, sym_val: Value) !SymbolId {
        errdefer mem.free(owned);
        self.acquire();
        defer self.lock.unlock();
        if (self.lookup(owned)) |id| {
            mem.free(owned);
            return id;
        }
        const index = try self.reserveIndex(mem);
        const i: usize = self.dynamic_added.raw;
        if (i >= max_index) return error.OutOfMemory;
        const e = try ensureEntryIn(&self.dynamic_chunks, mem, i);
        const rsym = sym_val.cast(RSymbol);
        e.bytes = owned;
        e.str.store(rsym.str, .monotonic);
        e.sym.store(sym_val, .monotonic);
        const id = SymbolId.fromDynamicIndex(@intCast(i), .of(owned));
        self.dynamic_added.store(@intCast(i + 1), .release);
        put(index, owned, id);
        rsym.pinned_id.store(@backingInt(id), .release);
        return id;
    }

    pub fn pinnedSymOf(self: *const SymbolTable, id: SymbolId) Value {
        std.debug.assert(id.isDynamic() and self.isInterned(id));
        const sym = entryAtChunks(&self.dynamic_chunks, id.dynamicIndex()).sym.load(.acquire);
        std.debug.assert(sym.isDynamicSymbol());
        return sym;
    }

    pub fn symOf(self: *const SymbolTable, id: SymbolId) Value {
        return if (id.isStatic()) Value.fromSymbolId(id) else self.pinnedSymOf(id);
    }

    fn insertKind(self: *SymbolTable, mem: Allocator, owned: []const u8, str: Value, dynamic: bool) !SymbolId {
        errdefer mem.free(owned);
        self.acquire();
        defer self.lock.unlock();
        if (self.lookup(owned)) |id| {
            mem.free(owned);
            return id;
        }
        const index = try self.reserveIndex(mem);
        if (dynamic) {
            const i: usize = self.dynamic_added.raw;
            if (i >= max_index) return error.OutOfMemory;
            const e = try ensureEntryIn(&self.dynamic_chunks, mem, i);
            e.bytes = owned;
            e.str.store(str, .monotonic);
            const id = SymbolId.fromDynamicIndex(@intCast(i), .of(owned));
            self.dynamic_added.store(@intCast(i + 1), .release);
            put(index, owned, id);
            return id;
        }
        const i = self.preset.names.len + self.added.raw;
        if (i >= max_index) return error.OutOfMemory;
        const e = try ensureEntryIn(&self.chunks, mem, i);
        e.bytes = owned;
        e.str.store(str, .monotonic);
        const id = SymbolId.fromStaticIndex(@intCast(i), .of(owned));
        self.added.store(@intCast(i + 1 - self.preset.names.len), .release);
        put(index, owned, id);
        return id;
    }

    pub fn nameOf(self: *const SymbolTable, id: SymbolId) []const u8 {
        std.debug.assert(self.isInterned(id));
        if (id.isDynamic()) return entryAtChunks(&self.dynamic_chunks, id.dynamicIndex()).bytes;
        const i: usize = id.staticIndex();
        const preset = self.preset.names;
        return if (i < preset.len) preset[i] else entryAtChunks(&self.chunks, i).bytes;
    }

    /// The symbol's String, or null when none has been made yet.
    pub fn stringOf(self: *const SymbolTable, id: SymbolId) ?Value {
        std.debug.assert(self.isInterned(id));
        const chunks = if (id.isDynamic()) &self.dynamic_chunks else &self.chunks;
        const idx: usize = if (id.isDynamic()) id.dynamicIndex() else id.staticIndex();
        const at = chunkOf(idx);
        const c = chunks[at.k].load(.acquire) orelse return null;
        const v = c[at.off].str.load(.acquire);
        return if (v == Value.absent) null else v;
    }

    /// Records `str` as the symbol's String unless one is already there, and returns
    /// whichever won.
    pub fn publishString(self: *SymbolTable, mem: Allocator, id: SymbolId, str: Value) !Value {
        const chunks = if (id.isDynamic()) &self.dynamic_chunks else &self.chunks;
        const idx: usize = if (id.isDynamic()) id.dynamicIndex() else id.staticIndex();
        const at = chunkOf(idx);
        const e = if (chunks[at.k].load(.acquire)) |c| &c[at.off] else blk: {
            self.acquire();
            defer self.lock.unlock();
            break :blk try ensureEntryIn(chunks, mem, idx);
        };
        return e.str.cmpxchgStrong(Value.absent, str, .acq_rel, .acquire) orelse str;
    }

    pub fn isInterned(self: *const SymbolTable, id: SymbolId) bool {
        return if (id.isDynamic())
            id.dynamicIndex() < self.dynamicCount()
        else
            id.staticIndex() < self.staticCount();
    }

    pub fn lookup(self: *const SymbolTable, name: []const u8) ?SymbolId {
        if (self.preset.ids.get(name)) |id| return id;
        const index = self.index.load(.acquire) orelse return null;
        const mask = index.slots.len - 1;
        var at = hashOf(name) & mask;
        while (true) : (at = (at + 1) & mask) {
            const v = index.slots[at].load(.acquire);
            if (v == 0) return null;
            const id = decodeSlot(v);
            const bytes = if (id.isDynamic())
                entryAtChunks(&self.dynamic_chunks, id.dynamicIndex()).bytes
            else
                entryAtChunks(&self.chunks, id.staticIndex()).bytes;
            if (std.mem.eql(u8, bytes, name)) return id;
        }
    }

    /// The `i`th static id, for walking every symbol.
    pub fn staticIdAt(self: *const SymbolTable, i: usize) SymbolId {
        const preset = self.preset.names;
        const name = if (i < preset.len) preset[i] else entryAtChunks(&self.chunks, i).bytes;
        return SymbolId.fromStaticIndex(@intCast(i), .of(name));
    }

    pub fn dynamicIdAt(self: *const SymbolTable, i: usize) SymbolId {
        return SymbolId.fromDynamicIndex(@intCast(i), .of(entryAtChunks(&self.dynamic_chunks, i).bytes));
    }

    pub fn staticCount(self: *const SymbolTable) usize {
        return self.preset.names.len + self.added.load(.acquire);
    }

    pub fn dynamicCount(self: *const SymbolTable) usize {
        return self.dynamic_added.load(.acquire);
    }

    pub fn count(self: *const SymbolTable) usize {
        return self.staticCount() + self.dynamicCount();
    }

    /// Visits each symbol's String (and pinned dynamic `RSymbol`) as a root slot.
    pub fn forEachRoot(self: *SymbolTable, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        for (&self.chunks, 0..) |*c, k| {
            const p = c.raw orelse continue;
            for (p[0 .. chunk_base << @intCast(k)]) |*e| {
                if (e.str.raw.isHeapObject()) visit(ctx, &e.str.raw);
            }
        }
        for (&self.dynamic_chunks, 0..) |*c, k| {
            const p = c.raw orelse continue;
            for (p[0 .. chunk_base << @intCast(k)]) |*e| {
                if (e.str.raw.isHeapObject()) visit(ctx, &e.str.raw);
                if (e.sym.raw.isHeapObject()) visit(ctx, &e.sym.raw);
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

    fn entryAtChunks(chunks: *const [chunk_count]std.atomic.Value(?[*]Entry), i: usize) *Entry {
        const at = chunkOf(i);
        return &chunks[at.k].load(.acquire).?[at.off];
    }

    /// Under `lock`.
    fn ensureEntryIn(chunks: *[chunk_count]std.atomic.Value(?[*]Entry), mem: Allocator, i: usize) !*Entry {
        const at = chunkOf(i);
        if (chunks[at.k].raw) |c| return &c[at.off];
        const c = try mem.alloc(Entry, chunk_base << @intCast(at.k));
        @memset(c, .{});
        chunks[at.k].store(c.ptr, .release);
        return &c[at.off];
    }

    /// Under `lock`: an index with room for one more name, grown and republished
    /// first if it is half full.
    fn reserveIndex(self: *SymbolTable, mem: Allocator) !*Index {
        const static_added: usize = self.added.raw;
        const dyn_added: usize = self.dynamic_added.raw;
        const names = static_added + dyn_added;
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
        for (preset..preset + static_added) |i| {
            const bytes = entryAtChunks(&self.chunks, i).bytes;
            put(grown, bytes, SymbolId.fromStaticIndex(@intCast(i), .of(bytes)));
        }
        for (0..dyn_added) |i| {
            const bytes = entryAtChunks(&self.dynamic_chunks, i).bytes;
            put(grown, bytes, SymbolId.fromDynamicIndex(@intCast(i), .of(bytes)));
        }
        self.index.store(grown, .release);
        if (old) |x| self.retired.appendAssumeCapacity(x);
        return grown;
    }

    fn put(index: *Index, name: []const u8, id: SymbolId) void {
        const mask = index.slots.len - 1;
        var at = hashOf(name) & mask;
        while (index.slots[at].raw != 0) at = (at + 1) & mask;
        index.slots[at].store(encodeSlot(id), .release);
    }

    fn hashOf(name: []const u8) usize {
        return @truncate(std.hash.Wyhash.hash(0, name));
    }
};

/// A garbage-collectable dynamic Symbol allocated on the Ruby heap.
/// Static symbols remain immediate `Value`s; a dynamic symbol is created by
/// runtime conversions (`String#to_sym`, `:"#{x}"`, `JSON.parse`, `Marshal.load`)
/// and collected once unreachable unless pinned to a `SymbolId`.
pub const RSymbol = struct {
    header: ObjectHeader,
    /// The symbol's frozen `RString`, carrying its bytes and encoding.
    str: Value,
    /// Lazily assigned by `Object#object_id`, like `RBignum` / `RFloat`.
    object_id: Value = Value.absent,
    /// Precomputed hash for `Hash` keys and `Symbol#hash`.
    hash: u64,
    /// Pinned `SymbolId` once promoted to a permanent ID, or `unpinned`.
    pinned_id: std.atomic.Value(u32) = .init(unpinned),

    pub const unpinned: u32 = std.math.maxInt(u32);

    pub fn init(rt: *Runtime, str: Value, hash: u64) !Value {
        const scope = rt.newScope();
        defer scope.release();
        const s = scope.holdRef(str);
        const words = try rt.heap.allocCell(@sizeOf(RSymbol));
        const sym: *RSymbol = @ptrCast(words.ptr);
        sym.* = .{
            .header = .{ .bits = .{ .layout = .symbol }, .class = rt.cSymbol },
            .str = Value.absent,
            .hash = hash,
        };
        const sym_v = Value.fromHeapPtr(sym);
        sym_v.freeze(rt);
        object.markShareable(sym_v);
        object.markShareable(s.get());
        rt.heap.writeRef(sym_v, &sym.str, s.get());
        return sym_v;
    }

    pub inline fn pinnedId(self: *const RSymbol) ?SymbolId {
        const raw = self.pinned_id.load(.acquire);
        return if (raw == unpinned) null else @fromBackingInt(raw);
    }

    pub inline fn nameSlice(self: *const RSymbol) []const u8 {
        return self.str.cast(RString).slice();
    }
};

/// Weak open-addressed table of live dynamic `RSymbol`s, mirroring `FstringTable`.
/// Lookups are lock-free; insertions take `Shared.dynamic_symbol_lock`.
pub const DynamicSymbolTable = struct {
    header: ObjectHeader,
    cap: u32,
    /// Slots that aren't `absent`, cleared ones included.
    used: u32,
    // `cap` hashes, then `cap` slots.

    const min_cap = 256;

    pub fn cellSize(cap: u32) usize {
        return @sizeOf(DynamicSymbolTable) + @as(usize, cap) * (@sizeOf(u64) + @sizeOf(Value));
    }

    pub fn init(rt: *Runtime, cap: u32) !Value {
        std.debug.assert(std.math.isPowerOfTwo(cap));
        const words = try rt.heap.allocCell(cellSize(cap));
        const t: *DynamicSymbolTable = @ptrCast(words.ptr);
        t.* = .{ .header = .{ .bits = .{ .layout = .dynamic_symbol_table } }, .cap = cap, .used = 0 };
        @memset(t.hashes(), 0);
        @memset(t.slots(), Value.absent);
        return Value.fromHeapPtr(t);
    }

    pub fn hashes(self: *DynamicSymbolTable) []u64 {
        const base: [*]u64 = @ptrCast(@alignCast(@as([*]u8, @ptrCast(self)) + @sizeOf(DynamicSymbolTable)));
        return base[0..self.cap];
    }

    pub fn slots(self: *DynamicSymbolTable) []Value {
        const base: [*]Value = @ptrCast(@alignCast(@as([*]u8, @ptrCast(self.hashes().ptr + self.cap))));
        return base[0..self.cap];
    }

    pub fn hashOf(bytes: []const u8) u64 {
        return object.mix64(object.memHash(bytes));
    }

    pub fn current(rt: *Runtime) ?*DynamicSymbolTable {
        const t = @atomicLoad(Value, &rt.shared.dynamic_symbols, .acquire);
        return if (t.isHeapObject()) t.cast(DynamicSymbolTable) else null;
    }

    pub fn find(self: *DynamicSymbolTable, bytes: []const u8, hash: u64) ?Value {
        const mask = self.cap - 1;
        var i: u32 = @truncate(hash & mask);
        var d: u32 = 0;
        while (true) {
            const k = @atomicLoad(Value, &self.slots()[i], .acquire);
            if (k == Value.absent) return null;
            if (k.isHeapObject() and self.hashes()[i] == hash and
                std.mem.eql(u8, k.cast(RSymbol).nameSlice(), bytes)) return k;
            d += 1;
            i = (i + d) & mask;
        }
    }

    fn freeSlot(self: *DynamicSymbolTable, hash: u64) u32 {
        const mask = self.cap - 1;
        var i: u32 = @truncate(hash & mask);
        var d: u32 = 0;
        while (self.slots()[i].isHeapObject()) {
            d += 1;
            i = (i + d) & mask;
        }
        return i;
    }

    pub fn liveCount(self: *DynamicSymbolTable) u32 {
        var n: u32 = 0;
        for (self.slots()) |*slot| {
            n += @intFromBool(@atomicLoad(Value, slot, .acquire).isHeapObject());
        }
        return n;
    }

    pub fn forEachWeakRef(self: *DynamicSymbolTable, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        for (self.slots()) |*slot| {
            if (slot.isHeapObject()) visit(ctx, slot);
        }
    }

    /// Under `rt.shared.dynamic_symbol_lock`.
    pub fn ensureRoom(rt: *Runtime) !void {
        if (current(rt)) |t| {
            if (@as(u64, t.used + 1) * 4 <= @as(u64, t.cap) * 3) return;
        }
        const live = if (current(rt)) |t| t.liveCount() else 0;
        const cap = std.math.ceilPowerOfTwo(u32, @max(min_cap, (live + 1) * 2)) catch return error.OutOfMemory;
        const fresh = try init(rt, cap);

        const to = fresh.cast(DynamicSymbolTable);
        if (current(rt)) |from| {
            for (from.slots(), from.hashes()) |k, hash| {
                if (!k.isHeapObject()) continue;
                const i = to.freeSlot(hash);
                to.hashes()[i] = hash;
                rt.heap.writeRef(fresh, &to.slots()[i], k);
                to.used += 1;
            }
        }
        @atomicStore(Value, &rt.shared.dynamic_symbols, fresh, .release);
    }

    /// Under `rt.shared.dynamic_symbol_lock`, after `ensureRoom`.
    pub fn putHeld(rt: *Runtime, sym: Value, hash: u64) void {
        const table_v = rt.shared.dynamic_symbols;
        const t = table_v.cast(DynamicSymbolTable);
        const i = t.freeSlot(hash);
        if (t.slots()[i] == Value.absent) t.used += 1;
        t.hashes()[i] = hash;
        rt.heap.publishRef(table_v, &t.slots()[i], sym);
    }
};

/// Process-wide, lock-free 2-level paged LUT mapping static `SymbolId`s that appear
/// as literal `&:sym` / `:sym.to_proc` to their prebuilt 1-arg and 2-arg fast
/// `RBlock`s. Populated at ISeq load time; readers take no lock across Ractors
/// but we do need to lock on insert because you can load code in a Ractor
/// after boot
pub const SymbolFastLut = struct {
    const page_shift = 6;
    const page_syms = 1 << page_shift;
    const Page = [page_syms][2]std.atomic.Value(Value);

    const dir_base: usize = 64;
    const dir_chunk_count = (SymbolId.index_bits + 1 - page_shift) - std.math.log2_int(usize, dir_base);

    dir_chunks: [dir_chunk_count]std.atomic.Value(?[*]std.atomic.Value(?*Page)) = @splat(.init(null)),
    /// Serializes directory-chunk and page creation in `publish` when Ractors
    /// concurrently load new ISeqs (`eval`/`require`); `get` never locks.
    lock: std.atomic.Mutex = .unlocked,

    pub inline fn get(self: *const SymbolFastLut, id: SymbolId, comptime arity: u8) ?Value {
        comptime std.debug.assert(arity == 1 or arity == 2);
        if (!id.isStatic()) return null;
        const idx: usize = id.staticIndex();
        const at = dirChunkOf(idx >> page_shift);
        const chunk = self.dir_chunks[at.k].load(.acquire) orelse return null;
        const page = chunk[at.off].load(.acquire) orelse return null;
        const v = page[idx & (page_syms - 1)][arity - 1].load(.acquire);
        return if (v.isHeapObject()) v else null;
    }

    pub fn publish(self: *SymbolFastLut, mem: Allocator, id: SymbolId, fast1: Value, fast2: Value) !void {
        std.debug.assert(id.isStatic());
        std.debug.assert(fast1.isHeapObject() and fast2.isHeapObject());
        const idx: usize = id.staticIndex();
        const at = dirChunkOf(idx >> page_shift);
        const slot = idx & (page_syms - 1);

        self.acquire();
        defer self.lock.unlock();

        const chunk = self.dir_chunks[at.k].raw orelse blk: {
            const c = try mem.alloc(std.atomic.Value(?*Page), dir_base << @intCast(at.k));
            @memset(c, .init(null));
            self.dir_chunks[at.k].store(c.ptr, .release);
            break :blk c.ptr;
        };
        const page = chunk[at.off].raw orelse blk: {
            const p = try mem.create(Page);
            for (p) |*pair| pair.* = .{ .init(Value.absent), .init(Value.absent) };
            chunk[at.off].store(p, .release);
            break :blk p;
        };
        if (page[slot][0].raw.isHeapObject()) return;
        page[slot][1].store(fast2, .release);
        page[slot][0].store(fast1, .release);
    }

    pub fn forEachRoot(self: *SymbolFastLut, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        for (&self.dir_chunks, 0..) |*c, k| {
            const chunk = c.raw orelse continue;
            for (chunk[0 .. dir_base << @intCast(k)]) |*p| {
                const page = p.raw orelse continue;
                for (page) |*pair| {
                    if (pair[0].raw.isHeapObject()) visit(ctx, &pair[0].raw);
                    if (pair[1].raw.isHeapObject()) visit(ctx, &pair[1].raw);
                }
            }
        }
    }

    pub fn deinit(self: *SymbolFastLut, mem: Allocator) void {
        for (&self.dir_chunks, 0..) |*c, k| {
            const chunk = c.raw orelse continue;
            const slice = chunk[0 .. dir_base << @intCast(k)];
            for (slice) |*p| {
                if (p.raw) |page| mem.destroy(page);
            }
            mem.free(slice);
        }
    }

    fn acquire(self: *SymbolFastLut) void {
        while (!self.lock.tryLock()) std.Thread.yield() catch {};
    }

    inline fn dirChunkOf(page_idx: usize) struct { k: usize, off: usize } {
        if (page_idx < dir_base) return .{ .k = 0, .off = page_idx };
        const j = page_idx + dir_base;
        const k = std.math.log2_int(usize, j) - std.math.log2_int(usize, dir_base);
        return .{ .k = k, .off = j - (dir_base << @intCast(k)) };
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
        try testing.expectEqual(@as(u32, i), id.staticIndex());
        try testing.expectEqual(SymbolKind.of(expected), id.kind());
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

test "static and dynamic symbols stay separated while preserving Ruby identity" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    const rt = vm.runtime();

    // Warm up `evalString` so its `"-e"` origin path is already interned.
    _ = try vm.evalString(mem, "nil");

    const static_before = rt.shared.symbols.staticCount();
    const dyn_before = rt.shared.symbols.dynamicCount();

    const s_lit = try vm.evalString(mem, ":static_sym_test_unique");
    try testing.expect(s_lit.toSymbolId().isStatic());
    try testing.expectEqual(static_before + 1, rt.shared.symbols.staticCount());
    try testing.expectEqual(dyn_before, rt.shared.symbols.dynamicCount());

    // Converting a String with the same name returns the existing static symbol.
    const s_same = try vm.evalString(mem, "\"static_sym_test_unique\".to_sym");
    try testing.expectEqual(s_lit, s_same);
    try testing.expect(s_same.toSymbolId().isStatic());

    // A brand-new runtime String#to_sym or interpolated symbol produces a heap dynamic symbol
    // without growing staticCount or pinning it into SymbolTable.dynamic_chunks.
    const s_dyn = try vm.evalString(mem, "(\"dyn_sym_test_\" + \"123\").to_sym");
    try testing.expect(s_dyn.isDynamicSymbol());
    try testing.expectEqual(@as(?SymbolId, null), s_dyn.trySymbolId());
    const s_interp = try vm.evalString(mem, "n = 456; :\"interp_sym_test_#{n}\"");
    try testing.expect(s_interp.isDynamicSymbol());
    try testing.expectEqual(static_before + 1, rt.shared.symbols.staticCount());
    try testing.expectEqual(dyn_before, rt.shared.symbols.dynamicCount());

    // Later source referencing the same name pins the live dynamic symbol and preserves `equal?`.
    // Build the eval source dynamically so it compiles at run time (not via compile-time `eval_inline`).
    const eq = try vm.evalString(mem, "d = (\"dyn_sym_test_\" + \"123\").to_sym; e = eval(\":dyn_sym_test_\" + \"123\"); [d.equal?(e), d.object_id == e.object_id, Symbol.all_symbols.include?(d), Symbol.all_symbols.include?(:static_sym_test_unique), d.to_s].inspect");
    try testing.expectEqualStrings("[true, true, true, true, \"dyn_sym_test_123\"]", eq.cast(RString).slice());
    try testing.expectEqual(dyn_before + 1, rt.shared.symbols.dynamicCount());

    // Unreferenced dynamic symbols are collected by GC, while held ones survive growth and GC.
    _ = try vm.evalString(mem,
        \\def make_dyn_syms count
        \\  out = []
        \\  i = 0
        \\  while i < count
        \\    out << "bulk_dyn_sym_#{i}".to_sym
        \\    i += 1
        \\  end
        \\  out
        \\end
        \\make_dyn_syms(0)
    );
    const static_after_def = rt.shared.symbols.staticCount();
    const dyn_before_bulk = rt.shared.symbols.dynamicCount();
    const many = try vm.evalString(mem,
        \\a = make_dyn_syms(600)
        \\GC.start
        \\[a[0].to_s, a[599].to_s, a[0].equal?("bulk_dyn_sym_0".to_sym), a.length].inspect
    );
    try testing.expectEqualStrings("[\"bulk_dyn_sym_0\", \"bulk_dyn_sym_599\", true, 600]", many.cast(RString).slice());
    try testing.expectEqual(static_after_def, rt.shared.symbols.staticCount());
    try testing.expectEqual(dyn_before_bulk, rt.shared.symbols.dynamicCount());

    // Dropping references lets GC collect the dynamic symbols from DynamicSymbolTable.
    rt.collectNow();
    try testing.expect(DynamicSymbolTable.current(rt).?.find("bulk_dyn_sym_0", DynamicSymbolTable.hashOf("bulk_dyn_sym_0")) == null);

    // Dynamic symbol names work as ivar shape edges (fitting in Edge's u29 payload).
    const iv = try vm.evalString(mem,
        \\o = Object.new
        \\name = "@dyn_ivar_#{123}"
        \\o.instance_variable_set(name, 99)
        \\[o.instance_variable_get(name), o.instance_variables.first.to_s].inspect
    );
    try testing.expectEqualStrings("[99, \"@dyn_ivar_123\"]", iv.cast(RString).slice());
}

test "Symbol#to_proc prebuilds Shared.sym_fast at load time for literal sites only" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    const rt = vm.runtime();
    const RBlock = @import("method.zig").RBlock;
    const ArrayBuffer = @import("array.zig").ArrayBuffer;
    const primitive = @import("primitive.zig");

    // Defining (without calling) a method with literal `&:sym` and `:sym.to_proc`
    // populates `Shared.sym_fast` at load time, before any runtime `to_proc` call.
    _ = try vm.evalString(mem,
        \\def unused_sym_proc_sites
        \\  [].map(&:compile_time_amp_sym)
        \\  :compile_time_call_sym.to_proc
        \\end
    );
    const amp_id = try rt.intern("compile_time_amp_sym");
    const call_id = try rt.intern("compile_time_call_sym");
    try testing.expect(amp_id.isStatic());
    try testing.expect(call_id.isStatic());
    try testing.expect(rt.shared.sym_fast.get(amp_id, 1).?.isLayout(.block));
    try testing.expect(rt.shared.sym_fast.get(amp_id, 2).?.isLayout(.block));
    try testing.expect(rt.shared.sym_fast.get(call_id, 1).?.isLayout(.block));
    try testing.expect(rt.shared.sym_fast.get(call_id, 2).?.isLayout(.block));

    // A second Ractor sees the exact same prebuilt fast blocks lock-free.
    const rt2 = try Runtime.initRactor(rt);
    try testing.expectEqual(rt.shared.sym_fast.get(amp_id, 1), rt2.shared.sym_fast.get(amp_id, 1));
    try testing.expectEqual(rt.shared.sym_fast.get(amp_id, 2), rt2.shared.sym_fast.get(amp_id, 2));

    // Indirect static `sym.to_proc` caches only the Ruby Proc in `Runtime.sym_proc_cache`
    // (1 sparse page) and does not populate `Shared.sym_fast` at runtime.
    const p_indirect = try vm.evalString(mem, "s = :indirect_only_static_sym; s.to_proc");
    try testing.expect(p_indirect.cast(RBlock).isSymbolProc());
    const indirect_id = try rt.intern("indirect_only_static_sym");
    try testing.expect(indirect_id.isStatic());
    try testing.expectEqual(p_indirect, primitive.symLutGet(rt.sym_proc_cache, indirect_id.staticIndex()));
    try testing.expectEqual(@as(?Value, null), rt.shared.sym_fast.get(indirect_id, 1));
    try testing.expectEqual(@as(?Value, null), rt.shared.sym_fast.get(indirect_id, 2));

    const pages = rt.sym_proc_cache.cast(ArrayBuffer);
    var allocated_pages: usize = 0;
    for (pages.slice()) |entry| {
        if (entry.isHeapObject()) allocated_pages += 1;
    }
    try testing.expectEqual(@as(usize, 1), allocated_pages);
    const dir_len_before = pages.len;

    // A dynamic symbol skips both caches, even if later literal source mentions `&:name`.
    const p_dyn = try vm.evalString(mem, "$keep_dyn_proc = (\"dyn_to_proc_\" + \"99\").to_sym.to_proc");
    try testing.expect(p_dyn.cast(RBlock).isSymbolProc());
    try testing.expectEqual(dir_len_before, rt.sym_proc_cache.cast(ArrayBuffer).len);
    _ = try vm.evalString(mem, "def late_dyn_site; [].map(&:dyn_to_proc_99); end");
    const dyn_id = try rt.intern("dyn_to_proc_99");
    try testing.expect(dyn_id.isDynamic());
    try testing.expectEqual(@as(?Value, null), rt.shared.sym_fast.get(dyn_id, 1));
}

test "SymbolTable and SymbolFastLut chunk arrays cover max_index and SymbolKind validates names" {
    try testing.expect(SymbolTable.chunkOf(SymbolTable.max_index).k < SymbolTable.chunk_count);
    try testing.expect(SymbolFastLut.dirChunkOf(SymbolTable.max_index >> SymbolFastLut.page_shift).k < SymbolFastLut.dir_chunk_count);

    try testing.expectEqual(SymbolKind.instance, SymbolKind.of("@a"));
    try testing.expectEqual(SymbolKind.instance, SymbolKind.of("@_1"));
    try testing.expectEqual(SymbolKind.other, SymbolKind.of("@1"));
    try testing.expectEqual(SymbolKind.other, SymbolKind.of("@a b"));
    try testing.expectEqual(SymbolKind.class, SymbolKind.of("@@a"));
    try testing.expectEqual(SymbolKind.class, SymbolKind.of("@@_1"));
    try testing.expectEqual(SymbolKind.other, SymbolKind.of("@@"));
    try testing.expectEqual(SymbolKind.other, SymbolKind.of("@@1"));
    try testing.expectEqual(SymbolKind.other, SymbolKind.of("@@@"));
    try testing.expectEqual(SymbolKind.other, SymbolKind.of("@@a b"));
    try testing.expectEqual(SymbolKind.global, SymbolKind.of("$x"));
}
