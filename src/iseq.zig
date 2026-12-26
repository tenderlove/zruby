const std = @import("std");
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;
const ArrayBuffer = @import("array.zig").ArrayBuffer;
const RString = @import("string.zig").RString;
const Gc = @import("gc.zig").Gc;
const Heap = @import("heap.zig").Heap;
const Arity = @import("frontend/function.zig").Arity;
const Leaf = @import("frontend/function.zig").Leaf;
const Lock = @import("frontend/function.zig").Lock;

const line_program = @import("line_program.zig");
const node_program = @import("node_program.zig");

const symbol = @import("symbol.zig");
const SymbolId = symbol.SymbolId;
const ShapeId = @import("shape.zig").ShapeId;

const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Process = @import("process.zig").Process;
const interpreter = @import("backends/vm/interpreter.zig");
const method_mod = @import("method.zig");
const RMethodObj = method_mod.RMethodObj;
const RMethod = method_mod.RMethod;
const RMethodDef = method_mod.RMethodDef;

pub const CatchKind = enum(u4) { rescue, ensure };

/// One protected range and where a raise inside it goes. `end_pc` is exclusive.
pub const CatchEntry = bitpack struct(u64) {
    start_pc: u20,
    end_pc: u20,
    handler_pc: u20,
    kind: CatchKind = .rescue,
};

/// Where the pcs of a sequence came from: a `line_program` covering the whole
/// instruction stream, and the file its rows are lines in.
pub const Origins = struct {
    path: []const u8 = "",
    program: []const u8 = &.{},
    node_program: []const u8 = &.{},
};

/// A resolved source position, which is what a backtrace line and an ISeq dump both
/// want. The column is 0-based bytes and the line is 1-based, matching Prism.
pub const Position = struct {
    path: SymbolId,
    line: u32,
    column: u32,
};

/// Static, immutable metadata for one call site
///
/// This is the decoded view.  We use tagged pointers like CRuby.
pub const CallInfo = bitpack struct(u56) {
    name: SymbolId,
    argc: u15, // Argument count including the receiver
    flags: Flags,

    pub const Flags = bitpack struct(u9) {
        has_block: bool = false,
        self_call: bool = false,
        is_super: bool = false,
        has_splat: bool = false,
        has_kw: bool = false,
        has_forward: bool = false,
        has_kwsplat: bool = false,
        dispatch: bool = false,
        /// A bare name, `foo`: a missing method is a `NameError`.
        vcall: bool = false,
    };

    pub fn toValue(self: CallInfo) Value {
        return Value.fromCallInfoBits(@bitCast(self));
    }

    pub fn fromValue(v: Value) CallInfo {
        if (v.isHeapObject()) return v.cast(RCallInfo).info();
        return @bitCast(v.toCallInfoBits());
    }

    pub fn kwNamesOf(v: Value) []const SymbolId {
        if (v.isHeapObject()) return v.cast(RCallInfo).kwNames();
        return &.{};
    }
};

pub const RCallInfo = struct {
    header: ObjectHeader,
    name: SymbolId,
    argc: u15,
    flags: CallInfo.Flags,
    kw_len: u16,

    pub fn init(mem: *Heap, ci: CallInfo, kw_names: []const SymbolId) !Value {
        const obj = try initUnfilled(mem, ci, kw_names.len);
        @memcpy(obj.kwNames(), kw_names);
        return Value.fromHeapPtr(obj);
    }

    pub fn initUnfilled(mem: *Heap, ci: CallInfo, kw_len: usize) !*RCallInfo {
        const cell = try mem.allocCell(RCallInfo.cellSize(kw_len));
        const obj: *RCallInfo = @ptrCast(cell.ptr);
        obj.* = .{
            .header = .{ .bits = .{ .layout = .call_info } },
            .name = ci.name,
            .argc = ci.argc,
            .flags = ci.flags,
            .kw_len = @intCast(kw_len),
        };
        return obj;
    }

    pub fn cellSize(kw_len: usize) usize {
        return std.mem.alignForward(
            usize,
            @sizeOf(RCallInfo) + kw_len * @sizeOf(SymbolId),
            @alignOf(RCallInfo),
        );
    }

    pub fn kwNames(self: *RCallInfo) []SymbolId {
        const bytes: [*]u8 = @ptrCast(self);
        const items: [*]SymbolId = @ptrCast(@alignCast(bytes + @sizeOf(RCallInfo)));
        return items[0..self.kw_len];
    }

    pub fn info(self: *RCallInfo) CallInfo {
        return .{ .name = self.name, .argc = self.argc, .flags = self.flags };
    }
};

pub const IvarCache = struct {
    pub const width = 4;

    pub const Kind = enum(u2) {
        empty = 0,
        present = 1,
        absent = 2,
        transition = 3,
    };

    pub const EntryMeta = bitpack struct(u64) {
        shape_id: ShapeId = .root,
        dest_shape_id: ShapeId = .root,
        index: u8 = 0,
        kind: Kind = .empty,
        _pad: u16 = 0,
    };

    meta: [width]u64 = @splat(0),
    hits: [width]u32 = @splat(0),
    overflow_hits: u32 = 0,
    _pad: u32 = 0,

    comptime {
        std.debug.assert(@alignOf(IvarCache) == 8);
    }

    pub inline fn lookup(self: *IvarCache, guard: u32) ?EntryMeta {
        inline for (0..width) |i| {
            const entry = self.loadMeta(i);
            if (entry.kind == .empty) return null;
            if (@backingInt(entry.shape_id) == guard) {
                self.recordHit(i);
                return entry;
            }
        }
        return null;
    }

    inline fn loadMeta(self: *const IvarCache, i: usize) EntryMeta {
        return @bitCast(@atomicLoad(u64, &self.meta[i], .acquire));
    }

    inline fn recordHit(self: *IvarCache, i: usize) void {
        const cur = @atomicLoad(u32, &self.hits[i], .monotonic);
        @atomicStore(u32, &self.hits[i], cur +% 1, .monotonic);
    }

    inline fn recordOverflow(self: *IvarCache) void {
        const cur = @atomicLoad(u32, &self.overflow_hits, .monotonic);
        @atomicStore(u32, &self.overflow_hits, cur +% 1, .monotonic);
    }

    pub fn install(self: *IvarCache, entry: EntryMeta) void {
        const raw: u64 = @bitCast(entry);
        std.debug.assert(raw != 0);
        for (0..width) |i| {
            const cur = @atomicLoad(u64, &self.meta[i], .acquire);
            if (cur == 0) {
                if (@cmpxchgStrong(u64, &self.meta[i], 0, raw, .release, .acquire)) |existing| {
                    const ex: EntryMeta = @bitCast(existing);
                    if (ex.shape_id == entry.shape_id) return;
                } else {
                    return;
                }
            } else {
                const ex: EntryMeta = @bitCast(cur);
                if (ex.shape_id == entry.shape_id) return;
            }
        }
        self.recordOverflow();
    }
};

pub const RIvarCacheTable = struct {
    header: ObjectHeader,
    len: u32,
    _pad: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(RIvarCacheTable) % @alignOf(IvarCache) == 0);
    }

    pub fn init(mem: *Heap, len: usize) !Value {
        const cell = try mem.allocCell(RIvarCacheTable.cellSize(len));
        const obj: *RIvarCacheTable = @ptrCast(cell.ptr);
        obj.* = .{
            .header = .{ .bits = .{ .layout = .ivar_cache_table } },
            .len = @intCast(len),
        };
        @memset(obj.slots(), .{});
        return Value.fromHeapPtr(obj);
    }

    pub fn cellSize(len: usize) usize {
        return std.mem.alignForward(
            usize,
            @sizeOf(RIvarCacheTable) + len * @sizeOf(IvarCache),
            @alignOf(RIvarCacheTable),
        );
    }

    pub fn slots(self: *RIvarCacheTable) []IvarCache {
        const bytes: [*]u8 = @ptrCast(self);
        const items: [*]IvarCache = @ptrCast(@alignCast(bytes + @sizeOf(RIvarCacheTable)));
        return items[0..self.len];
    }
};

// Function metadata.  Insns don't tell us any of this stuff, so we'll
// store it in here.
pub const Meta = struct {
    arity: Arity = .{},
    locals: []const SymbolId = &.{},
    /// See `Scope.outer_vars`.
    outer_vars: []const SymbolId = &.{},
    /// See `Scope.outer_writes`.
    outer_writes: []const SymbolId = &.{},
    /// Locals that may be reassigned. See `Scope.VarInfo.writes`.
    reassigned: []const SymbolId = &.{},
    locals_in_env: bool = false,
    /// An `eval` or `binding` call site is here
    locals_escape: bool = false,
    /// See `Function.backref_slot`.
    backref_slot: u16 = @import("frontend/function.zig").no_backref,
    backref_depth: u8 = 0,
    /// A `def` body, where an eval'd `yield` or `super` is valid.
    is_method: bool = false,
    /// True when the label should be qualified with the method owner (`K#foo`, `K.go`, `block in K#foo`).
    qualify_owner: bool = false,
    /// 0 for non-blocks; 1+ for nested block depth in backtrace labels.
    block_level: u8 = 0,
    leaf: Leaf = .{},
    leaf_val: Value = Value.absent,
    trusted: bool = false,
    sealed: bool = false,
    lock: Lock = .none,
    /// What `self` is known to be on entry, which the code no longer says once its
    /// guards are gone. `bottom` when nothing is.
    self_types: object.TypeSet = .bottom,
    ivar_cache_len: u32 = 0,
};

/// A compiled instruction sequence.
pub const RISeq = extern struct {
    header: ObjectHeader,
    /// `ArrayBuffer` of `ldrimm` operands, or `absent`. Traced — a string literal's
    /// entry is a frozen `RString`, so tracing this is what keeps it alive.
    consts: Value = Value.absent,
    /// `ArrayBuffer` of child `RISeq` references, or `absent`. Traced.
    children: Value = Value.absent,
    call_infos: Value = Value.absent,
    kw_names: Value = Value.absent,
    ivar_caches: Value = Value.absent,
    /// Immediate return value for `.imm` leaf bodies (never a heap reference).
    leaf_val: Value = Value.absent,
    insn_len: usize,
    arity: Arity,
    name: SymbolId,
    origin_path: SymbolId,
    absolute_path: SymbolId,
    sym_len: u32,
    catch_len: u32,
    origin_len: u32,
    node_len: u32,
    local_len: u32,
    outer_len: u32,
    outer_write_len: u32,
    reassigned_len: u32,
    /// `Meta.self_types`, as atom bits.
    self_types: u32,
    locals_in_env: bool,
    locals_escape: bool,
    backref_slot: u16,
    backref_depth: u8,
    is_method: bool,
    qualify_owner: bool,
    block_level: u8,
    trusted: bool,
    sealed: bool,
    lock: Lock,
    leaf: Leaf,
    /// Set once an `END` block's body is registered.
    end_registered: bool = false,

    const Self = @This();

    comptime {
        std.debug.assert(@offsetOf(Self, "header") == 0);
    }

    pub const DirectCounts = struct {
        sym_len: usize,
        local_len: usize,
        outer_len: usize,
        outer_write_len: usize,
        reassigned_len: usize,
    };

    pub fn init(
        rt: *Runtime,
        name: SymbolId,
        words: []const u64,
        consts: Value,
        children: Value,
        symbols: []const SymbolId,
        catches: []const CatchEntry,
        call_infos: Value,
        kw_names: Value,
        origins: Origins,
        meta: Meta,
        class: Value,
    ) !Value {
        const scope = rt.newScope();
        defer scope.release();
        const k = scope.holdRef(consts);
        const c = scope.holdRef(children);
        const ci = scope.holdRef(call_infos);
        const kw = scope.holdRef(kw_names);
        const cls = scope.holdRef(class);

        const origin_path: SymbolId = if (origins.path.len == 0) @fromBackingInt(0) else try rt.intern(origins.path);
        const absolute_path: SymbolId = if (std.mem.startsWith(u8, origins.path, "(eval at ")) @fromBackingInt(0) else origin_path;

        const obj = try initUnfilled(
            rt,
            name,
            origin_path,
            absolute_path,
            words,
            k.get(),
            c.get(),
            catches,
            ci.get(),
            kw.get(),
            origins.program,
            origins.node_program,
            .{
                .sym_len = symbols.len,
                .local_len = meta.locals.len,
                .outer_len = meta.outer_vars.len,
                .outer_write_len = meta.outer_writes.len,
                .reassigned_len = meta.reassigned.len,
            },
            meta,
            cls.get(),
        );
        @memcpy(obj.symbolIds(), symbols);
        @memcpy(obj.localIds(), meta.locals);
        @memcpy(obj.outerIds(), meta.outer_vars);
        @memcpy(obj.outerWriteIds(), meta.outer_writes);
        @memcpy(obj.reassignedIds(), meta.reassigned);
        return Value.fromHeapPtr(obj);
    }

    /// Allocate an `RISeq` whose inline `SymbolId` tables will be populated directly
    /// by the caller (used by `iseq_binary.load` to avoid temporary `[]SymbolId` buffers).
    pub fn initUnfilled(
        rt: *Runtime,
        name: SymbolId,
        origin_path: SymbolId,
        absolute_path: SymbolId,
        words: []const u64,
        consts: Value,
        children: Value,
        catches: []const CatchEntry,
        call_infos: Value,
        kw_names: Value,
        origin_prog: []const u8,
        node_prog: []const u8,
        counts: DirectCounts,
        meta: Meta,
        class: Value,
    ) !*RISeq {
        const scope = rt.newScope();
        defer scope.release();
        const k = scope.holdRef(consts);
        const c = scope.holdRef(children);
        const ci = scope.holdRef(call_infos);
        const kw = scope.holdRef(kw_names);
        const cls = scope.holdRef(class);
        const ic_table = scope.holdRef(if (meta.ivar_cache_len == 0)
            Value.absent
        else
            try RIvarCacheTable.init(rt.heap, meta.ivar_cache_len));

        const cell = try rt.heap.allocCell(RISeq.cellSize(
            words.len,
            catches.len,
            counts.sym_len,
            counts.local_len + counts.outer_len + counts.outer_write_len + counts.reassigned_len,
            origin_prog.len,
            node_prog.len,
        ));
        const obj: *RISeq = @ptrCast(cell.ptr);
        // The reference slots default to `absent`, so the cell is traceable from here on.
        obj.* = .{
            .header = .{ .bits = .{ .layout = .iseq }, .class = cls.get() },
            .name = name,
            .origin_path = origin_path,
            .absolute_path = absolute_path,
            .sym_len = @intCast(counts.sym_len),
            .catch_len = @intCast(catches.len),
            .origin_len = @intCast(origin_prog.len),
            .node_len = @intCast(node_prog.len),
            .arity = meta.arity,
            .local_len = @intCast(counts.local_len),
            .outer_len = @intCast(counts.outer_len),
            .outer_write_len = @intCast(counts.outer_write_len),
            .reassigned_len = @intCast(counts.reassigned_len),
            .locals_in_env = meta.locals_in_env,
            .locals_escape = meta.locals_escape,
            .backref_slot = meta.backref_slot,
            .backref_depth = meta.backref_depth,
            .is_method = meta.is_method,
            .qualify_owner = meta.qualify_owner,
            .block_level = meta.block_level,
            .leaf = meta.leaf,
            .leaf_val = meta.leaf_val,
            .trusted = meta.trusted,
            .sealed = meta.sealed,
            .lock = meta.lock,
            .self_types = meta.self_types.toBits(),
            .insn_len = words.len,
        };
        @memcpy(obj.insns(), words);
        @memcpy(obj.catchTable(), catches);
        @memcpy(obj.originProgram(), origin_prog);
        @memcpy(obj.nodeProgram(), node_prog);
        rt.heap.writeRef(Value.fromHeapPtr(obj), &obj.consts, k.get());
        rt.heap.writeRef(Value.fromHeapPtr(obj), &obj.children, c.get());
        rt.heap.writeRef(Value.fromHeapPtr(obj), &obj.call_infos, ci.get());
        rt.heap.writeRef(Value.fromHeapPtr(obj), &obj.kw_names, kw.get());
        rt.heap.writeRef(Value.fromHeapPtr(obj), &obj.ivar_caches, ic_table.get());
        return obj;
    }

    /// Total cell size for the five inline regions, aligned for the next object.
    /// Widest first: the word-wide regions, then the 4-byte table, then the two byte
    /// programs, which align nothing after them.
    pub fn cellSize(
        insn_len: usize,
        catch_len: usize,
        sym_len: usize,
        /// The locals and the name lists after them (see `namesLen`).
        local_len: usize,
        origin_len: usize,
        node_len: usize,
    ) usize {
        return std.mem.alignForward(
            usize,
            @sizeOf(RISeq) +
                insn_len * @sizeOf(u64) +
                catch_len * @sizeOf(CatchEntry) +
                sym_len * @sizeOf(SymbolId) +
                local_len * @sizeOf(SymbolId) +
                origin_len +
                node_len,
            @alignOf(RISeq),
        );
    }

    pub fn insns(self: *RISeq) []u64 {
        const bytes: [*]u8 = @ptrCast(self);
        const items: [*]u64 = @ptrCast(@alignCast(bytes + @sizeOf(RISeq)));
        return items[0..self.insn_len];
    }

    pub fn catchTable(self: *RISeq) []CatchEntry {
        const bytes: [*]u8 = @ptrCast(self);
        const off = @sizeOf(RISeq) + self.insn_len * @sizeOf(u64);
        const items: [*]CatchEntry = @ptrCast(@alignCast(bytes + off));
        return items[0..self.catch_len];
    }

    /// Where a raise at `pc` in this sequence goes, or null when nothing here
    /// covers it and the unwind has to continue into the caller.
    pub fn handlerFor(self: *RISeq, pc: usize) ?usize {
        for (self.catchTable()) |row| {
            if (pc >= row.start_pc and pc < row.end_pc) return row.handler_pc;
        }
        return null;
    }

    pub fn ensureCovers(self: *RISeq, pc: usize) bool {
        for (self.catchTable()) |row| {
            if (row.kind == .ensure and pc >= row.start_pc and pc < row.end_pc) return true;
        }
        return false;
    }

    pub fn symbolIds(self: *RISeq) []SymbolId {
        const bytes: [*]u8 = @ptrCast(self);
        const off = @sizeOf(RISeq) +
            self.insn_len * @sizeOf(u64) +
            self.catch_len * @sizeOf(CatchEntry);
        const items: [*]SymbolId = @ptrCast(@alignCast(bytes + off));
        return items[0..self.sym_len];
    }

    pub fn localIds(self: *RISeq) []SymbolId {
        const bytes: [*]u8 = @ptrCast(self);
        const off = @sizeOf(RISeq) +
            self.insn_len * @sizeOf(u64) +
            self.catch_len * @sizeOf(CatchEntry) +
            self.sym_len * @sizeOf(SymbolId);
        const items: [*]SymbolId = @ptrCast(@alignCast(bytes + off));
        return items[0..self.local_len];
    }

    /// Stored right after the locals, and counted with them in the cell size.
    pub fn outerIds(self: *RISeq) []SymbolId {
        const locals = self.localIds();
        return locals.ptr[locals.len..][0..self.outer_len];
    }

    pub fn outerWriteIds(self: *RISeq) []SymbolId {
        const outer = self.outerIds();
        return outer.ptr[outer.len..][0..self.outer_write_len];
    }

    pub fn reassignedIds(self: *RISeq) []SymbolId {
        const writes = self.outerWriteIds();
        return writes.ptr[writes.len..][0..self.reassigned_len];
    }

    /// Every name in the table: locals, outer variables, outer writes, reassigned.
    pub fn namesLen(self: *const RISeq) usize {
        return self.local_len + self.outer_len + self.outer_write_len + self.reassigned_len;
    }

    pub fn envSize(self: *RISeq) u16 {
        return if (self.locals_in_env) @intCast(self.local_len) else 0;
    }

    pub fn originProgram(self: *RISeq) []u8 {
        const bytes: [*]u8 = @ptrCast(self);
        const off = @sizeOf(RISeq) +
            self.insn_len * @sizeOf(u64) +
            self.catch_len * @sizeOf(CatchEntry) +
            self.sym_len * @sizeOf(SymbolId) +
            self.namesLen() * @sizeOf(SymbolId);
        return bytes[off..][0..self.origin_len];
    }

    pub fn positionAt(self: *RISeq, pc: usize) ?Position {
        if (self.origin_len == 0) return null;
        const key: u32 = @intCast(@min(pc, std.math.maxInt(u32)));
        const row = line_program.lookup(self.originProgram(), key) orelse return null;
        return .{ .path = self.origin_path, .line = row.line, .column = row.column };
    }

    /// The node program sits after the line program, the last of the byte regions.
    pub fn nodeProgram(self: *RISeq) []u8 {
        const bytes: [*]u8 = @ptrCast(self);
        const off = @sizeOf(RISeq) +
            self.insn_len * @sizeOf(u64) +
            self.catch_len * @sizeOf(CatchEntry) +
            self.sym_len * @sizeOf(SymbolId) +
            self.namesLen() * @sizeOf(SymbolId) +
            self.origin_len;
        return bytes[off..][0..self.node_len];
    }

    /// The Prism `node_id` `pc` came from, or null when this sequence carries no node
    /// program or nothing covers `pc`. A 0 result means the covering row was interned
    /// from a bare location rather than a whole node.
    pub fn nodeAt(self: *RISeq, pc: usize) ?u32 {
        if (self.node_len == 0) return null;
        const key: u32 = @intCast(@min(pc, std.math.maxInt(u32)));
        const row = node_program.lookup(self.nodeProgram(), key) orelse return null;
        return row.node_id;
    }

    pub fn constSlice(self: *RISeq) []Value {
        return bufferSlice(self.consts);
    }

    pub fn childSlice(self: *RISeq) []Value {
        return bufferSlice(self.children);
    }

    pub fn callInfoSlice(self: *RISeq) []Value {
        return bufferSlice(self.call_infos);
    }

    pub inline fn ivarCaches(self: *RISeq) []IvarCache {
        if (!self.ivar_caches.isHeapObject()) return &.{};
        return self.ivar_caches.cast(RIvarCacheTable).slots();
    }

    pub fn toValue(self: *RISeq) Value {
        return Value.fromHeapPtr(self);
    }

    /// This method's declared keyword names, sorted by name, each a symbol `Value`.
    /// Empty for a method with no keyword parameters.
    pub fn kwNameSlice(self: *RISeq) []Value {
        return bufferSlice(self.kw_names);
    }

    fn bufferSlice(buf: Value) []Value {
        if (!buf.isHeapObject()) return &.{};
        return buf.cast(ArrayBuffer).slice();
    }

    pub fn setAbsolutePathTree(self: *RISeq, abs_id: SymbolId) void {
        const orig = self.origin_path;
        self.absolute_path = abs_id;
        for (self.childSlice()) |child| {
            const c = child.cast(RISeq);
            if (c.origin_path == orig) c.setAbsolutePathTree(abs_id);
        }
    }

    pub fn setPathTree(self: *RISeq, rt: *Runtime, path_id: SymbolId, path_str: Value) void {
        const orig = self.origin_path;
        const orig_name = rt.shared.symbols.nameOf(orig);
        self.origin_path = path_id;
        self.absolute_path = path_id;
        if (orig_name.len > 0 and self.consts.isHeapObject()) {
            for (self.constSlice()) |*slot| {
                if (slot.isString() and std.mem.eql(u8, slot.cast(RString).slice(), orig_name)) {
                    rt.heap.writeRef(self.consts, slot, path_str);
                }
            }
        }
        for (self.childSlice()) |child| {
            const c = child.cast(RISeq);
            if (c.origin_path == orig) c.setPathTree(rt, path_id, path_str);
        }
    }

    fn originPath(rt: *Runtime, recv: Value) !Value {
        const name = rt.shared.symbols.nameOf(recv.cast(Self).origin_path);
        return try rt.newFrozenString(name);
    }

    fn absolutePath(rt: *Runtime, recv: Value) !Value {
        const id = recv.cast(Self).absolute_path;
        if (@backingInt(id) == 0) return Value.qnil;
        return try rt.newFrozenString(rt.shared.symbols.nameOf(id));
    }

    fn iseqOf(_: *Runtime, _: Value, method: Value) !Value {
        if (method.isBoundMethod()) {
            const bound = method.cast(RMethodObj);
            std.debug.assert(bound.entry.isMethod());
            const meth = bound.entry.cast(RMethod);
            std.debug.assert(meth.def.isMethodDef());
            const definition = meth.def.cast(RMethodDef);
            if (definition.kind == .iseq) {
                return definition.code.iseq;
            } else {
                return Value.qnil;
            }
        }
        return Value.qnil;
    }

    fn iseqDisasm(rt: *Runtime, self: Value) !Value {
        var out: std.Io.Writer.Allocating = .init(rt.mem);
        defer out.deinit();
        interpreter.dump(rt.mem, rt, self, &out.writer) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return rt.raisef(rt.eRuntimeError, "cannot disassemble ISeq: {t}", .{err}),
        };
        return try rt.newString(out.writer.buffered());
    }

    pub fn initialize(rt: *Runtime) !void {
        rt.mRubyVM = try rt.defineModule("RubyVM");
        rt.cISeq = try rt.defineClassUnder(rt.mRubyVM, "InstructionSequence", rt.cObject);
        try rt.defineFrozenMethod(rt.cISeq, "path", originPath);
        try rt.defineFrozenMethod(rt.cISeq, "absolute_path", absolutePath);
        try rt.defineFrozenMethod(rt.cISeq, "disasm", iseqDisasm);
        try rt.defineSingletonFrozenMethod(rt.cISeq, "of", iseqOf);
    }
};

const testing = std.testing;

/// `positionAt`'s line, which is the field every assertion about it wants.
fn lineAt(iseq: Value, pc: usize) ?u32 {
    const pos = iseq.cast(RISeq).positionAt(pc) orelse return null;
    return pos.line;
}

test "an ISeq's four inline regions size independently" {
    const proc = try Process.init(testing.allocator);
    defer proc.deinit(testing.allocator);

    const words = [_]u64{ 0, 0, 0, 0 };
    const syms = [_]SymbolId{ @fromBackingInt(@intCast(1)), @fromBackingInt(@intCast(2)), @fromBackingInt(@intCast(3)) };
    const rows = [_]CatchEntry{
        .{ .start_pc = 1, .end_pc = 2, .handler_pc = 3 },
        .{ .start_pc = 0, .end_pc = 4, .handler_pc = 5 },
    };
    // A row at pc 1 and another at pc 3, encoded the way `encode` would.
    var program: line_program.Encoder = .{};
    defer program.deinit(testing.allocator);
    try program.row(testing.allocator, .{ .pc = 1, .line = 3, .column = 4 });
    try program.row(testing.allocator, .{ .pc = 3, .line = 9, .column = 0 });
    const none = Value.absent;

    // Held: each `RISeq.init` allocates, and under a moving collector that relocates (or,
    // for an unrooted value, reclaims) every ISeq made before it — and they are all read
    // back after the last one is built.
    const scope = proc.newScope();
    defer scope.release();

    const small = scope.holdRef(try RISeq.init(proc.runtime(), @fromBackingInt(@intCast(0)), words[0..1], none, none, syms[0..1], &.{}, none, none, .{}, .{}, none));
    const more_words = scope.holdRef(try RISeq.init(proc.runtime(), @fromBackingInt(@intCast(0)), words[0..4], none, none, syms[0..1], &.{}, none, none, .{}, .{}, none));
    const more_syms = scope.holdRef(try RISeq.init(proc.runtime(), @fromBackingInt(@intCast(0)), words[0..1], none, none, syms[0..3], &.{}, none, none, .{}, .{}, none));
    const with_rows = scope.holdRef(try RISeq.init(proc.runtime(), @fromBackingInt(@intCast(0)), words[0..1], none, none, syms[0..1], rows[0..2], none, none, .{}, .{}, none));
    const with_origins = scope.holdRef(try RISeq.init(proc.runtime(), @fromBackingInt(@intCast(0)), words[0..4], none, none, syms[0..1], rows[0..2], none, none, .{
        .path = "a.rb",
        .program = program.bytes.items,
    }, .{}, none));

    // Every region has to be in `cellSize`, and each has to be multiplied by its own
    // element width. Growing one at a time is what distinguishes that from a formula
    // that happens to be big enough — a `sym_len * 8` would pass a test that only ever
    // grew the words.
    try testing.expect(object.sizeOf(more_words.get()) > object.sizeOf(small.get()));
    try testing.expect(object.sizeOf(more_syms.get()) > object.sizeOf(small.get()));
    try testing.expect(object.sizeOf(with_rows.get()) > object.sizeOf(small.get()));
    try testing.expectEqual(RISeq.cellSize(1, 0, 1, 0, 0, 0), object.sizeOf(small.get()));
    try testing.expectEqual(object.sizeOf(small.get()) + 3 * @sizeOf(u64), object.sizeOf(more_words.get()));

    // And each region has to start after the one before it, not overlap it: reading the
    // contents back is the only thing that catches an offset computed from
    // `@sizeOf(RISeq)` alone. The catch table sits between the words and the ids, so
    // `with_rows` is what catches a `symbolIds` that forgot to skip it.
    try testing.expectEqualSlices(u64, words[0..4], more_words.get().cast(RISeq).insns());
    try testing.expectEqualSlices(SymbolId, syms[0..3], more_syms.get().cast(RISeq).symbolIds());
    try testing.expectEqualSlices(CatchEntry, rows[0..2], with_rows.get().cast(RISeq).catchTable());
    try testing.expectEqualSlices(SymbolId, syms[0..1], with_rows.get().cast(RISeq).symbolIds());
    // The program comes after all three of those, so reading it back is what catches an
    // offset that forgot one of the tables in front of it.
    try testing.expectEqualSlices(u8, program.bytes.items, with_origins.get().cast(RISeq).originProgram());

    // Innermost first, so the narrower row wins on a pc both cover.
    try testing.expectEqual(3, with_rows.get().cast(RISeq).handlerFor(1));
    try testing.expectEqual(5, with_rows.get().cast(RISeq).handlerFor(2));
    // `end_pc` is exclusive, and a pc past every row has no handler here.
    try testing.expectEqual(null, with_rows.get().cast(RISeq).handlerFor(4));
    try testing.expectEqual(null, small.get().cast(RISeq).handlerFor(0));

    // `ensureCovers` reads the same rows but only answers for `ensure` ones. Both rows
    // above are `rescue`, and a return may cross those freely.
    try testing.expect(!with_rows.get().cast(RISeq).ensureCovers(1));
    const mixed = [_]CatchEntry{
        .{ .start_pc = 1, .end_pc = 2, .handler_pc = 3, .kind = .rescue },
        .{ .start_pc = 2, .end_pc = 4, .handler_pc = 5, .kind = .ensure },
    };
    const with_mixed = try RISeq.init(proc.runtime(), @fromBackingInt(@intCast(0)), words[0..1], none, none, syms[0..1], mixed[0..2], none, none, .{}, .{}, none);
    try testing.expect(!with_mixed.cast(RISeq).ensureCovers(1));
    try testing.expect(with_mixed.cast(RISeq).ensureCovers(3));
    // Exclusive `end_pc` here too.
    try testing.expect(!with_mixed.cast(RISeq).ensureCovers(4));

    // A pc with its own row answers with it; a pc between two rows answers with the one
    // before it, because a row is where the position changed.
    try testing.expectEqual(3, lineAt(with_origins.get(), 1));
    try testing.expectEqual(3, lineAt(with_origins.get(), 2));
    try testing.expectEqual(9, lineAt(with_origins.get(), 3));
    // Past every row, and past the `u32` a row's pc is stored in.
    try testing.expectEqual(9, lineAt(with_origins.get(), 4));
    try testing.expectEqual(9, lineAt(with_origins.get(), 1 << 40));
    // Before the first row, and in a sequence that carries no program at all.
    try testing.expectEqual(null, lineAt(with_origins.get(), 0));
    try testing.expectEqual(null, lineAt(small.get(), 0));
    // The path is on the sequence, not in the row.
    try testing.expectEqualStrings("a.rb", proc.runtime().id2name(with_origins.get().cast(RISeq).positionAt(3).?.path));
    try testing.expectEqual(0, with_origins.get().cast(RISeq).positionAt(3).?.column);

    // Empty pools cost no cell at all, which is why they are `absent` rather than
    // zero-capacity buffers.
    try testing.expectEqual(Value.absent, small.get().cast(RISeq).consts);
    try testing.expectEqual(0, small.get().cast(RISeq).constSlice().len);
    try testing.expectEqual(Value.absent, small.get().cast(RISeq).call_infos);
    try testing.expectEqual(0, small.get().cast(RISeq).callInfoSlice().len);
}

test "a CallInfo round-trips through its packed immediate Value" {
    const ci: CallInfo = .{ .name = @fromBackingInt(@intCast(1234)), .argc = 3, .flags = .{ .self_call = true } };
    const v = ci.toValue();
    // An immediate, so the collector skips it and it costs no cell.
    try testing.expect(!v.isHeapObject());
    try testing.expectEqual(ci, CallInfo.fromValue(v));
}
