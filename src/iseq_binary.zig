const std = @import("std");
const build_options = @import("build_options");
const vm_interp = @import("backends/vm/interpreter.zig");
const EncodedISeq = vm_interp.EncodedISeq;
const lir = @import("backends/vm/lir.zig");
const source = @import("source.zig");
const Origins = vm_interp.Origins;
const iseq_mod = @import("iseq.zig");
const CatchEntry = iseq_mod.CatchEntry;
const CallInfoEntry = vm_interp.CallInfoEntry;
const CallInfo = iseq_mod.CallInfo;
const RCallInfo = iseq_mod.RCallInfo;
const Meta = iseq_mod.Meta;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const handle = @import("handle.zig");
const Scope = handle.Scope;
const Ref = handle.Ref;
const Value = @import("value.zig").Value;
const symbol = @import("symbol.zig");
const SymbolId = symbol.SymbolId;
const RISeq = iseq_mod.RISeq;
const ArrayBuffer = @import("array.zig").ArrayBuffer;
const RArray = @import("array.zig").RArray;
const ir = @import("frontend/ir.zig");
const fstring = @import("fstring.zig");
const RBignum = @import("bignum.zig").RBignum;
const RFloat = @import("numeric.zig").RFloat;
const object = @import("object.zig");
const TypeSet = object.TypeSet;
const function_mod = @import("frontend/function.zig");
const Arity = function_mod.Arity;
const Lock = @import("frontend/rbs.zig").Lock;
const encoding = @import("encoding.zig");
const regexp = @import("regexp.zig");
const RRegexp = regexp.RRegexp;
const primitive = @import("primitive.zig");

pub const Magic = [4]u8{ 'Z', 'R', 'B', 1 };
pub const CurrentVersion = 12;

/// High bit set on an encoded symbol ref means the low 31 bits are a direct
/// `symbol.builtin_preset` `SymbolId` (no string bytes stored, no `rt.intern` at load).
pub const preset_sym_bit: u32 = 0x8000_0000;

pub const Header = extern struct {
    magic: [4]u8 = Magic,
    version: u32 = CurrentVersion,
    target_hash: u64,
    flags: u32 = 0,
    root_count: u32,
    iseq_count: u32,
    symbol_count: u32,
    string_count: u32,
    header_size: u32 = @sizeOf(Header),
    symbols_offset: u32,
    symbols_size: u32,
    strings_offset: u32,
    strings_size: u32,
    iseqs_offset: u32,
    iseqs_size: u32,
    roots_offset: u32,
    payload_offset: u32,
    payload_size: u32,
    pad: u32 = 0,
};

pub const ArityRecord = extern struct {
    required: u16,
    post: u16,
    optional: u16,
    kw_required: u16,
    kw_optional: u16,
    implicit_rest: bool = false,
    pad: u8 = 0,
    kw_req_mask: u64,
    has_rest: bool,
    forwards: bool,
    lambda: bool,
    kw_rest: bool,
    no_keywords: bool,
    has_block: bool,
    packs: bool,
    no_block: bool,
};

pub const SerializedMeta = extern struct {
    arity: ArityRecord,
    trusted: bool,
    sealed: bool,
    lock: u8,
    locals_escape: bool,
    is_method: bool,
    leaf: u8 = 0,
    qualify_owner: bool = false,
    block_level: u8 = 0,
    self_types_bits: u32,
    self_types_class_str: u32 = 0,
    self_types_exact: bool = false,
    backref_depth: u8 = 0,
    backref_slot: u16 = 0,
    leaf_val: u64 = 0,
    ivar_cache_len: u32 = 0,
};

pub const ISeqRecord = extern struct {
    name_str: u32,
    words_offset: u32,
    words_len: u32,
    consts_offset: u32,
    consts_len: u32,
    children_offset: u32,
    children_len: u32,
    symbols_offset: u32,
    symbols_len: u32,
    catches_offset: u32,
    catches_len: u32,
    call_infos_offset: u32,
    call_infos_len: u32,
    kw_names_offset: u32,
    kw_names_len: u32,
    locals_offset: u32,
    locals_len: u32,
    outer_vars_offset: u32,
    outer_vars_len: u32,
    outer_writes_offset: u32,
    outer_writes_len: u32,
    reassigned_offset: u32,
    reassigned_len: u32,
    sym_procs_offset: u32,
    sym_procs_len: u32,
    locals_in_env: u8,
    pad: [3]u8 = .{ 0, 0, 0 },
    origin_path_str: u32,
    origin_prog_offset: u32,
    origin_prog_len: u32,
    node_prog_offset: u32,
    node_prog_len: u32,
    meta: SerializedMeta,
};

pub const SerializedCallInfo = extern struct {
    name_str: u32,
    argc: u16,
    flags: u16,
    kw_names_offset: u32,
    kw_names_len: u32,
};

pub const SerializedConst = extern struct {
    tag: u8,
    extra1: u8 = 0,
    extra2: u16 = 0,
    str_or_offset: u32 = 0,
    val_or_len: u64 = 0,
};

/// A range constant's bounds are immediates, so only Fixnums and nil are valid.
fn rangeBounds(payload: []const u8, sc: SerializedConst) ![2]Value {
    const off: usize = sc.str_or_offset;
    if (off % @alignOf(u64) != 0 or off > payload.len or payload.len - off < 2 * @sizeOf(u64)) return error.CorruptBytecode;
    const words: [*]const u64 = @ptrCast(@alignCast(payload.ptr + off));
    var out: [2]Value = undefined;
    for (&out, words[0..2]) |*v, w| {
        v.* = Value.fromRaw(w);
        if (!v.isFixnum() and v.* != Value.qnil) return error.CorruptBytecode;
    }
    return out;
}

pub fn computeTargetHash() u64 {
    return computeTargetHashForTable(&primitive.table);
}

pub fn computeTargetHashForTable(prims: []const primitive.Builtin) u64 {
    var hasher = std.hash.Wyhash.init(0);
    const regs: [2]usize = .{ lir.num_regs, lir.total_regs };
    hasher.update(std.mem.sliceAsBytes(&regs));
    inline for (@typeInfo(vm_interp.Op).@"enum".field_names) |name| {
        hasher.update(name);
    }
    for (prims) |p| {
        hasher.update(p.name);
        const arity: i16 = p.arity;
        hasher.update(std.mem.asBytes(&arity));
    }
    const preset_len: usize = symbol.builtin_preset.names.len;
    hasher.update(std.mem.asBytes(&preset_len));
    for (symbol.builtin_preset.names) |name| {
        hasher.update(name);
        hasher.update("\x00");
    }
    return hasher.final();
}

const StringPool = struct {
    map: std.hash_map.String(u32) = .empty,
    list: std.ArrayList([]const u8) = .empty,
    total_bytes: usize = 0,

    fn put(self: *StringPool, alloc: std.mem.Allocator, s: []const u8) !u32 {
        if (self.map.get(s)) |idx| return idx;
        const idx: u32 = @intCast(self.list.items.len);
        try self.list.append(alloc, s);
        try self.map.put(alloc, s, idx);
        self.total_bytes += s.len;
        return idx;
    }
};

fn encodeSym(sym_pool: *StringPool, alloc: std.mem.Allocator, name: []const u8) !u32 {
    if (symbol.builtin_preset.ids.get(name)) |id| {
        return preset_sym_bit | id.staticIndex();
    }
    return try sym_pool.put(alloc, name);
}

fn writeStringTable(alloc: std.mem.Allocator, out: *std.ArrayList(u8), pool: *const StringPool) !struct { offset: u32, size: u32 } {
    try alignOut(alloc, out, 4);
    const offset: u32 = @intCast(out.items.len);
    const offsets = try alloc.alloc(u32, pool.list.items.len + 1);
    var pos: u32 = 0;
    for (pool.list.items, 0..) |s, i| {
        offsets[i] = pos;
        pos += @intCast(s.len);
    }
    offsets[pool.list.items.len] = pos;
    try out.appendSlice(alloc, std.mem.sliceAsBytes(offsets));
    for (pool.list.items) |s| try out.appendSlice(alloc, s);
    return .{ .offset = offset, .size = @intCast(out.items.len - offset) };
}

const PayloadWriter = struct {
    buf: std.ArrayList(u8),
    alloc: std.mem.Allocator,

    fn init(alloc: std.mem.Allocator) PayloadWriter {
        return .{ .buf = .empty, .alloc = alloc };
    }

    fn alignTo(self: *PayloadWriter, alignment: usize) !void {
        const rem = self.buf.items.len % alignment;
        if (rem != 0) {
            const pad = alignment - rem;
            try self.buf.appendNTimes(self.alloc, 0, pad);
        }
    }

    fn writeBytes(self: *PayloadWriter, bytes: []const u8) !u32 {
        if (bytes.len == 0) return 0;
        const offset: u32 = @intCast(self.buf.items.len);
        try self.buf.appendSlice(self.alloc, bytes);
        return offset;
    }

    fn writeSlice(self: *PayloadWriter, comptime T: type, slice: []const T) !u32 {
        if (slice.len == 0) return 0;
        try self.alignTo(@alignOf(T));
        const offset: u32 = @intCast(self.buf.items.len);
        try self.buf.appendSlice(self.alloc, std.mem.sliceAsBytes(slice));
        return offset;
    }
};

/// Serialize a list of root `EncodedISeq`s (and all their nested children)
/// into a flat, self-contained binary byte slice allocated with `alloc`.
pub fn dump(alloc: std.mem.Allocator, roots: []const EncodedISeq) ![]align(8) u8 {
    return dumpWithTargetHash(alloc, roots, computeTargetHash());
}

pub fn dumpWithTargetHash(alloc: std.mem.Allocator, roots: []const EncodedISeq, target_hash: u64) ![]align(8) u8 {
    var sym_pool: StringPool = .{};
    var lit_pool: StringPool = .{};

    var all_iseqs: std.ArrayList(*const EncodedISeq) = .empty;
    var iseq_map: std.hash_map.Auto(*const EncodedISeq, u32) = .empty;

    // Collect all iseqs in post-order (children before parent)
    for (roots) |*root| {
        try collectISeq(alloc, root, &all_iseqs, &iseq_map);
    }

    var payload = PayloadWriter.init(alloc);

    // Build ISeq records
    const records = try alloc.alloc(ISeqRecord, all_iseqs.items.len);
    for (all_iseqs.items, records) |iseq, *rec| {
        const words_offset = try payload.writeSlice(u64, iseq.words);
        const catches_offset = try payload.writeSlice(CatchEntry, iseq.catches);

        // Children indices
        const child_indices = try alloc.alloc(u32, iseq.children.len);
        for (iseq.children, child_indices) |*child, *idx| {
            idx.* = iseq_map.get(child).?;
        }
        const children_offset = try payload.writeSlice(u32, child_indices);

        // Symbols refs
        const sym_indices = try alloc.alloc(u32, iseq.symbols.len);
        for (iseq.symbols, sym_indices) |s, *idx| idx.* = try encodeSym(&sym_pool, alloc, s);
        const symbols_offset = try payload.writeSlice(u32, sym_indices);

        // Locals refs
        const local_indices = try alloc.alloc(u32, iseq.locals.len);
        for (iseq.locals, local_indices) |s, *idx| idx.* = try encodeSym(&sym_pool, alloc, s);
        const locals_offset = try payload.writeSlice(u32, local_indices);

        const outer_indices = try alloc.alloc(u32, iseq.outer_vars.len);
        for (iseq.outer_vars, outer_indices) |s, *idx| idx.* = try encodeSym(&sym_pool, alloc, s);
        const outer_vars_offset = try payload.writeSlice(u32, outer_indices);

        const outer_write_indices = try alloc.alloc(u32, iseq.outer_writes.len);
        for (iseq.outer_writes, outer_write_indices) |s, *idx| idx.* = try encodeSym(&sym_pool, alloc, s);
        const outer_writes_offset = try payload.writeSlice(u32, outer_write_indices);

        const reassigned_indices = try alloc.alloc(u32, iseq.reassigned.len);
        for (iseq.reassigned, reassigned_indices) |s, *idx| idx.* = try encodeSym(&sym_pool, alloc, s);
        const reassigned_offset = try payload.writeSlice(u32, reassigned_indices);

        const sym_proc_indices = try alloc.alloc(u32, iseq.sym_procs.len);
        for (iseq.sym_procs, sym_proc_indices) |s, *idx| idx.* = try encodeSym(&sym_pool, alloc, s);
        const sym_procs_offset = try payload.writeSlice(u32, sym_proc_indices);

        // Keyword names refs
        const kw_indices = try alloc.alloc(u32, iseq.kw_names.len);
        for (iseq.kw_names, kw_indices) |s, *idx| idx.* = try encodeSym(&sym_pool, alloc, s);
        const kw_names_offset = try payload.writeSlice(u32, kw_indices);

        // Origins byte programs
        const origin_prog_offset = try payload.writeBytes(iseq.origins.program);
        const node_prog_offset = try payload.writeBytes(iseq.origins.node_program);

        // Call infos
        const call_infos_offset = if (iseq.call_infos.len == 0) 0 else blk: {
            const serialized_ci = try alloc.alloc(SerializedCallInfo, iseq.call_infos.len);
            for (iseq.call_infos, serialized_ci) |ci, *sci| {
                const ci_kw_indices = try alloc.alloc(u32, ci.kw_names.len);
                for (ci.kw_names, ci_kw_indices) |kwn, *slot| slot.* = try encodeSym(&sym_pool, alloc, kwn);
                const ci_kw_offset = try payload.writeSlice(u32, ci_kw_indices);
                sci.* = .{
                    .name_str = try encodeSym(&sym_pool, alloc, ci.name),
                    .argc = ci.argc,
                    .flags = @as(u9, @bitCast(ci.flags)),
                    .kw_names_offset = ci_kw_offset,
                    .kw_names_len = @intCast(ci.kw_names.len),
                };
            }
            break :blk try payload.writeSlice(SerializedCallInfo, serialized_ci);
        };

        // Consts
        const consts_offset = if (iseq.consts.len == 0) 0 else blk: {
            const serialized_c = try alloc.alloc(SerializedConst, iseq.consts.len);
            for (iseq.consts, serialized_c) |c, *sc| {
                switch (c) {
                    .imm => |v| sc.* = .{ .tag = 0, .val_or_len = v.raw() },
                    .str => |x| sc.* = .{ .tag = 1, .extra1 = @intCast(@backingInt(x.enc)), .str_or_offset = try lit_pool.put(alloc, x.bytes) },
                    .big => |x| {
                        const digits_off = try payload.writeSlice(u64, x.digits);
                        sc.* = .{
                            .tag = 2,
                            .extra1 = @intFromBool(x.negative),
                            .str_or_offset = digits_off,
                            .val_or_len = x.digits.len,
                        };
                    },
                    .float => |d| sc.* = .{ .tag = 3, .val_or_len = @bitCast(d) },
                    .encoding => |e| sc.* = .{ .tag = 4, .extra1 = @intCast(@backingInt(e)) },
                    .regexp => |x| sc.* = .{
                        .tag = 5,
                        .extra1 = @intCast(@backingInt(x.enc)),
                        .extra2 = @as(u8, @bitCast(x.options)),
                        .str_or_offset = try lit_pool.put(alloc, x.bytes),
                    },
                    .class => |name| sc.* = .{ .tag = 6, .str_or_offset = try encodeSym(&sym_pool, alloc, name) },
                    .method => |name| sc.* = .{ .tag = 7, .str_or_offset = try encodeSym(&sym_pool, alloc, name) },
                    .array => |elems| {
                        const serialized_elems = try alloc.alloc(SerializedConst, elems.len);
                        for (elems, serialized_elems) |el, *se| {
                            switch (el) {
                                .imm => |v| se.* = .{ .tag = 0, .val_or_len = v.raw() },
                                .str => |x| se.* = .{ .tag = 1, .extra1 = @intCast(@backingInt(x.enc)), .str_or_offset = try lit_pool.put(alloc, x.bytes) },
                                .sym => |name| se.* = .{ .tag = 6, .str_or_offset = try encodeSym(&sym_pool, alloc, name) },
                            }
                        }
                        const elems_off = if (elems.len == 0) 0 else try payload.writeSlice(SerializedConst, serialized_elems);
                        sc.* = .{ .tag = 8, .str_or_offset = elems_off, .val_or_len = elems.len };
                    },
                    .range => |r| sc.* = .{
                        .tag = 9,
                        .extra1 = @intFromBool(r.exclude),
                        .str_or_offset = try payload.writeSlice(u64, &.{ r.begin.raw(), r.end.raw() }),
                    },
                }
            }
            break :blk try payload.writeSlice(SerializedConst, serialized_c);
        };

        const arity = iseq.meta.arity;
        rec.* = .{
            .name_str = try encodeSym(&sym_pool, alloc, iseq.name),
            .words_offset = words_offset,
            .words_len = @intCast(iseq.words.len),
            .consts_offset = consts_offset,
            .consts_len = @intCast(iseq.consts.len),
            .children_offset = children_offset,
            .children_len = @intCast(iseq.children.len),
            .symbols_offset = symbols_offset,
            .symbols_len = @intCast(iseq.symbols.len),
            .catches_offset = catches_offset,
            .catches_len = @intCast(iseq.catches.len),
            .call_infos_offset = call_infos_offset,
            .call_infos_len = @intCast(iseq.call_infos.len),
            .kw_names_offset = kw_names_offset,
            .kw_names_len = @intCast(iseq.kw_names.len),
            .locals_offset = locals_offset,
            .locals_len = @intCast(iseq.locals.len),
            .outer_vars_offset = outer_vars_offset,
            .outer_vars_len = @intCast(iseq.outer_vars.len),
            .outer_writes_offset = outer_writes_offset,
            .outer_writes_len = @intCast(iseq.outer_writes.len),
            .reassigned_offset = reassigned_offset,
            .reassigned_len = @intCast(iseq.reassigned.len),
            .sym_procs_offset = sym_procs_offset,
            .sym_procs_len = @intCast(iseq.sym_procs.len),
            .locals_in_env = @intFromBool(iseq.locals_in_env),
            .origin_path_str = try encodeSym(&sym_pool, alloc, iseq.origins.path),
            .origin_prog_offset = origin_prog_offset,
            .origin_prog_len = @intCast(iseq.origins.program.len),
            .node_prog_offset = node_prog_offset,
            .node_prog_len = @intCast(iseq.origins.node_program.len),
            .meta = .{
                .arity = .{
                    .required = arity.required,
                    .post = arity.post,
                    .optional = arity.optional,
                    .kw_required = arity.kw_required,
                    .kw_optional = arity.kw_optional,
                    .kw_req_mask = arity.kw_req_mask,
                    .has_rest = arity.has_rest,
                    .implicit_rest = arity.implicit_rest,
                    .forwards = arity.forwards,
                    .lambda = arity.lambda,
                    .kw_rest = arity.kw_rest,
                    .no_keywords = arity.no_keywords,
                    .has_block = arity.has_block,
                    .packs = arity.packs,
                    .no_block = arity.no_block,
                },
                .trusted = iseq.meta.trusted,
                .sealed = iseq.meta.sealed,
                .lock = @backingInt(iseq.meta.lock),
                .locals_escape = iseq.meta.locals_escape,
                .backref_slot = iseq.meta.backref_slot,
                .backref_depth = iseq.meta.backref_depth,
                .is_method = iseq.meta.is_method,
                .qualify_owner = iseq.meta.qualify_owner,
                .block_level = iseq.meta.block_level,
                .leaf = @bitCast(iseq.meta.leaf),
                .leaf_val = iseq.meta.leaf_val.raw(),
                .self_types_bits = iseq.meta.self_types.toBits(),
                .ivar_cache_len = iseq.meta.ivar_cache_len,
            },
        };
    }

    // Root indices
    const root_indices = try alloc.alloc(u32, roots.len);
    for (roots, root_indices) |*r, *idx| {
        idx.* = iseq_map.get(r).?;
    }

    // Assemble final binary buffer
    var out: std.ArrayList(u8) = .empty;

    // 1. Placeholder header
    const header_offset = out.items.len;
    try out.appendNTimes(alloc, 0, @sizeOf(Header));

    // 2. Non-preset symbol table & literal string table
    const sym_tbl = try writeStringTable(alloc, &out, &sym_pool);
    const str_tbl = try writeStringTable(alloc, &out, &lit_pool);

    // 3. ISeq records table (8-byte aligned)
    try alignOut(alloc, &out, 8);
    const iseqs_offset: u32 = @intCast(out.items.len);
    try out.appendSlice(alloc, std.mem.sliceAsBytes(records));
    const iseqs_size: u32 = @intCast(out.items.len - iseqs_offset);

    // 4. Roots table (4-byte aligned)
    try alignOut(alloc, &out, 4);
    const roots_offset: u32 = @intCast(out.items.len);
    try out.appendSlice(alloc, std.mem.sliceAsBytes(root_indices));

    // 5. Payload arena (8-byte aligned)
    try alignOut(alloc, &out, 8);
    const payload_offset: u32 = @intCast(out.items.len);
    try out.appendSlice(alloc, payload.buf.items);
    const payload_size: u32 = @intCast(payload.buf.items.len);

    // Write completed header
    const final_header: Header = .{
        .target_hash = target_hash,
        .root_count = @intCast(roots.len),
        .iseq_count = @intCast(all_iseqs.items.len),
        .symbol_count = @intCast(sym_pool.list.items.len),
        .string_count = @intCast(lit_pool.list.items.len),
        .symbols_offset = sym_tbl.offset,
        .symbols_size = sym_tbl.size,
        .strings_offset = str_tbl.offset,
        .strings_size = str_tbl.size,
        .iseqs_offset = iseqs_offset,
        .iseqs_size = iseqs_size,
        .roots_offset = roots_offset,
        .payload_offset = payload_offset,
        .payload_size = payload_size,
    };
    @memcpy(out.items[header_offset..][0..@sizeOf(Header)], std.mem.asBytes(&final_header));

    const aligned = try alloc.alignedAlloc(u8, .@"8", out.items.len);
    @memcpy(aligned, out.items);
    out.deinit(alloc);
    return aligned;
}

fn alignOut(alloc: std.mem.Allocator, list: *std.ArrayList(u8), alignment: usize) !void {
    const rem = list.items.len % alignment;
    if (rem != 0) {
        try list.appendNTimes(alloc, 0, alignment - rem);
    }
}

fn collectISeq(
    alloc: std.mem.Allocator,
    iseq: *const EncodedISeq,
    list: *std.ArrayList(*const EncodedISeq),
    map: *std.hash_map.Auto(*const EncodedISeq, u32),
) !void {
    if (map.contains(iseq)) return;
    for (iseq.children) |*child| {
        try collectISeq(alloc, child, list, map);
    }
    const idx: u32 = @intCast(list.items.len);
    try list.append(alloc, iseq);
    try map.put(alloc, iseq, idx);
}

pub const DeserializeError = error{
    BufferTooSmall,
    InvalidMagic,
    IncompatibleVersion,
    IncompatibleTargetHash,
    CorruptBytecode,
    OutOfMemory,
};

fn readStringTable(alloc: std.mem.Allocator, bytes: []const u8, offset: u32, count: u32) DeserializeError![]const []const u8 {
    const offsets_size = (@as(usize, count) + 1) * @sizeOf(u32);
    if (@as(usize, offset) + offsets_size > bytes.len) return error.CorruptBytecode;
    const offsets: [*]const u32 = @ptrCast(@alignCast(bytes.ptr + offset));
    const bytes_start = @as(usize, offset) + offsets_size;
    const out = try alloc.alloc([]const u8, count);
    for (0..count) |i| {
        const start = offsets[i];
        const end = offsets[i + 1];
        if (bytes_start + end > bytes.len or start > end) return error.CorruptBytecode;
        out[i] = bytes[bytes_start + start .. bytes_start + end];
    }
    return out;
}

inline fn resolveSymName(sym_strings: []const []const u8, ref: u32) DeserializeError![]const u8 {
    if ((ref & preset_sym_bit) != 0) {
        const idx = ref & ~preset_sym_bit;
        if (idx >= symbol.builtin_preset.names.len) return error.CorruptBytecode;
        return symbol.builtin_preset.names[idx];
    }
    if (ref >= sym_strings.len) return error.CorruptBytecode;
    return sym_strings[ref];
}

inline fn resolveSymId(sym_lut: []const SymbolId, ref: u32) DeserializeError!SymbolId {
    if ((ref & preset_sym_bit) != 0) {
        const idx = ref & ~preset_sym_bit;
        if (idx >= symbol.builtin_preset.names.len) return error.CorruptBytecode;
        return symbol.builtin_preset.idAt(idx);
    }
    if (ref >= sym_lut.len) return error.CorruptBytecode;
    return sym_lut[ref];
}

fn fillSymIds(dst: []SymbolId, sym_lut: []const SymbolId, payload: []const u8, offset: u32) DeserializeError!void {
    if (dst.len == 0) return;
    if (@as(usize, offset) + dst.len * @sizeOf(u32) > payload.len) return error.CorruptBytecode;
    const refs: [*]const u32 = @ptrCast(@alignCast(payload.ptr + offset));
    for (dst, 0..) |*slot, i| {
        slot.* = try resolveSymId(sym_lut, refs[i]);
    }
}

/// Deserialize a binary byte buffer into an array of root `EncodedISeq`s.
/// Strings and byte slices in the returned ISeqs point directly into `bytes`.
fn readNames(alloc: std.mem.Allocator, payload: []const u8, sym_strings: []const []const u8, offset: u32, len: u32) DeserializeError![]const []const u8 {
    if (len == 0) return &.{};
    if (@as(usize, offset) + @as(usize, len) * @sizeOf(u32) > payload.len) return error.CorruptBytecode;
    const indices: [*]const u32 = @ptrCast(@alignCast(payload.ptr + offset));
    const list = try alloc.alloc([]const u8, len);
    for (0..len) |o| list[o] = try resolveSymName(sym_strings, indices[o]);
    return list;
}

const ParsedHeader = struct {
    bytes: []const u8,
    header: *const Header,
    records: []const ISeqRecord,
    root_indices: []const u32,
    payload: []const u8,
};

fn parseHeader(alloc: std.mem.Allocator, raw_bytes: []const u8) DeserializeError!ParsedHeader {
    var bytes = raw_bytes;
    if (@intFromPtr(bytes.ptr) % 8 != 0) {
        const aligned = try alloc.alignedAlloc(u8, .@"8", raw_bytes.len);
        @memcpy(aligned, raw_bytes);
        bytes = aligned;
    }
    if (bytes.len < @sizeOf(Header)) return error.BufferTooSmall;
    const header: *const Header = @ptrCast(@alignCast(bytes.ptr));
    if (!std.mem.eql(u8, &header.magic, &Magic)) return error.InvalidMagic;
    if (header.version != CurrentVersion) return error.IncompatibleVersion;
    if (header.target_hash != computeTargetHash()) return error.IncompatibleTargetHash;

    if (@as(usize, header.iseqs_offset) + @as(usize, header.iseq_count) * @sizeOf(ISeqRecord) > bytes.len) return error.CorruptBytecode;
    const records: [*]const ISeqRecord = @ptrCast(@alignCast(bytes.ptr + header.iseqs_offset));

    if (@as(usize, header.roots_offset) + @as(usize, header.root_count) * @sizeOf(u32) > bytes.len) return error.CorruptBytecode;
    const root_indices: [*]const u32 = @ptrCast(@alignCast(bytes.ptr + header.roots_offset));

    if (@as(usize, header.payload_offset) + @as(usize, header.payload_size) > bytes.len) return error.CorruptBytecode;
    return .{
        .bytes = bytes,
        .header = header,
        .records = records[0..header.iseq_count],
        .root_indices = root_indices[0..header.root_count],
        .payload = bytes[header.payload_offset..][0..header.payload_size],
    };
}

pub fn deserialize(alloc: std.mem.Allocator, raw_bytes: []const u8) DeserializeError![]const EncodedISeq {
    const parsed = try parseHeader(alloc, raw_bytes);
    const header = parsed.header;
    const sym_strings = try readStringTable(alloc, parsed.bytes, header.symbols_offset, header.symbol_count);
    const strings = try readStringTable(alloc, parsed.bytes, header.strings_offset, header.string_count);
    const payload = parsed.payload;

    const iseqs = try alloc.alloc(EncodedISeq, header.iseq_count);
    for (parsed.records, 0..) |rec, i| {
        const words: []const u64 = if (rec.words_len == 0) &.{} else blk: {
            if (@as(usize, rec.words_offset) + @as(usize, rec.words_len) * @sizeOf(u64) > payload.len) return error.CorruptBytecode;
            const ptr: [*]const u64 = @ptrCast(@alignCast(payload.ptr + rec.words_offset));
            break :blk ptr[0..rec.words_len];
        };

        const catches: []const CatchEntry = if (rec.catches_len == 0) &.{} else blk: {
            if (@as(usize, rec.catches_offset) + @as(usize, rec.catches_len) * @sizeOf(CatchEntry) > payload.len) return error.CorruptBytecode;
            const ptr: [*]const CatchEntry = @ptrCast(@alignCast(payload.ptr + rec.catches_offset));
            break :blk ptr[0..rec.catches_len];
        };

        const children = if (rec.children_len == 0) &[_]EncodedISeq{} else blk: {
            if (@as(usize, rec.children_offset) + @as(usize, rec.children_len) * @sizeOf(u32) > payload.len) return error.CorruptBytecode;
            const child_indices: [*]const u32 = @ptrCast(@alignCast(payload.ptr + rec.children_offset));
            const list = try alloc.alloc(EncodedISeq, rec.children_len);
            for (0..rec.children_len) |c| {
                if (child_indices[c] >= i) return error.CorruptBytecode;
                list[c] = iseqs[child_indices[c]];
            }
            break :blk list;
        };

        const symbols = try readNames(alloc, payload, sym_strings, rec.symbols_offset, rec.symbols_len);
        const locals = try readNames(alloc, payload, sym_strings, rec.locals_offset, rec.locals_len);
        const outer_vars = try readNames(alloc, payload, sym_strings, rec.outer_vars_offset, rec.outer_vars_len);
        const outer_writes = try readNames(alloc, payload, sym_strings, rec.outer_writes_offset, rec.outer_writes_len);
        const reassigned = try readNames(alloc, payload, sym_strings, rec.reassigned_offset, rec.reassigned_len);
        const sym_procs = try readNames(alloc, payload, sym_strings, rec.sym_procs_offset, rec.sym_procs_len);
        const kw_names = try readNames(alloc, payload, sym_strings, rec.kw_names_offset, rec.kw_names_len);

        const origins_prog = if (rec.origin_prog_len == 0) "" else blk: {
            if (@as(usize, rec.origin_prog_offset) + @as(usize, rec.origin_prog_len) > payload.len) return error.CorruptBytecode;
            break :blk payload[rec.origin_prog_offset..][0..rec.origin_prog_len];
        };
        const node_prog = if (rec.node_prog_len == 0) "" else blk: {
            if (@as(usize, rec.node_prog_offset) + @as(usize, rec.node_prog_len) > payload.len) return error.CorruptBytecode;
            break :blk payload[rec.node_prog_offset..][0..rec.node_prog_len];
        };

        const call_infos = if (rec.call_infos_len == 0) &[_]CallInfoEntry{} else blk: {
            if (@as(usize, rec.call_infos_offset) + @as(usize, rec.call_infos_len) * @sizeOf(SerializedCallInfo) > payload.len) return error.CorruptBytecode;
            const sci_ptr: [*]const SerializedCallInfo = @ptrCast(@alignCast(payload.ptr + rec.call_infos_offset));
            const list = try alloc.alloc(CallInfoEntry, rec.call_infos_len);
            for (0..rec.call_infos_len) |ci_idx| {
                const sci = sci_ptr[ci_idx];
                const ci_kw_names = try readNames(alloc, payload, sym_strings, sci.kw_names_offset, sci.kw_names_len);
                list[ci_idx] = .{
                    .name = try resolveSymName(sym_strings, sci.name_str),
                    .argc = std.math.cast(u15, sci.argc) orelse return error.CorruptBytecode,
                    .flags = @bitCast(std.math.cast(u9, sci.flags) orelse return error.CorruptBytecode),
                    .kw_names = ci_kw_names,
                };
            }
            break :blk list;
        };

        const consts = if (rec.consts_len == 0) &[_]lir.Immediate{} else blk: {
            if (@as(usize, rec.consts_offset) + @as(usize, rec.consts_len) * @sizeOf(SerializedConst) > payload.len) return error.CorruptBytecode;
            const sc_ptr: [*]const SerializedConst = @ptrCast(@alignCast(payload.ptr + rec.consts_offset));
            const list = try alloc.alloc(lir.Immediate, rec.consts_len);
            for (0..rec.consts_len) |c_idx| {
                const sc = sc_ptr[c_idx];
                list[c_idx] = switch (sc.tag) {
                    0 => .{ .imm = Value.fromRaw(sc.val_or_len) },
                    1 => .{ .str = .{ .bytes = strings[sc.str_or_offset], .enc = @fromBackingInt(@intCast(sc.extra1)) } },
                    2 => blk_big: {
                        const digits_len = sc.val_or_len;
                        const dptr: [*]const u64 = @ptrCast(@alignCast(payload.ptr + sc.str_or_offset));
                        break :blk_big .{ .big = .{ .digits = dptr[0..digits_len], .negative = sc.extra1 != 0 } };
                    },
                    3 => .{ .float = @bitCast(sc.val_or_len) },
                    4 => .{ .encoding = @fromBackingInt(@intCast(sc.extra1)) },
                    5 => .{ .regexp = .{
                        .bytes = strings[sc.str_or_offset],
                        .enc = @fromBackingInt(@intCast(sc.extra1)),
                        .options = @bitCast(@as(u8, @truncate(sc.extra2))),
                    } },
                    6 => .{ .class = try resolveSymName(sym_strings, sc.str_or_offset) },
                    7 => .{ .method = try resolveSymName(sym_strings, sc.str_or_offset) },
                    8 => blk_arr: {
                        const elems_len = std.math.cast(usize, sc.val_or_len) orelse return error.CorruptBytecode;
                        if (elems_len == 0) break :blk_arr .{ .array = &.{} };
                        const off: usize = sc.str_or_offset;
                        if (off > payload.len or off % @alignOf(SerializedConst) != 0) return error.CorruptBytecode;
                        if (elems_len > (payload.len - off) / @sizeOf(SerializedConst)) return error.CorruptBytecode;
                        const se_ptr: [*]const SerializedConst = @ptrCast(@alignCast(payload.ptr + off));
                        const elems = try alloc.alloc(ir.ConstElem, elems_len);
                        for (0..elems_len) |e_idx| {
                            const se = se_ptr[e_idx];
                            elems[e_idx] = switch (se.tag) {
                                0 => .{ .imm = Value.fromRaw(se.val_or_len) },
                                1 => blk_estr: {
                                    if (se.str_or_offset >= strings.len) return error.CorruptBytecode;
                                    const enc = std.enums.fromInt(encoding.Enc, se.extra1) orelse return error.CorruptBytecode;
                                    break :blk_estr .{ .str = .{ .bytes = strings[se.str_or_offset], .enc = enc } };
                                },
                                6 => .{ .sym = try resolveSymName(sym_strings, se.str_or_offset) },
                                else => return error.CorruptBytecode,
                            };
                        }
                        break :blk_arr .{ .array = elems };
                    },
                    9 => blk_range: {
                        const b = try rangeBounds(payload, sc);
                        break :blk_range .{ .range = .{ .begin = b[0], .end = b[1], .exclude = sc.extra1 != 0 } };
                    },
                    else => return error.CorruptBytecode,
                };
            }
            break :blk list;
        };

        const m = rec.meta;
        if (m.ivar_cache_len > vm_interp.no_ic) return error.CorruptBytecode;
        const ar = m.arity;
        iseqs[i] = .{
            .name = try resolveSymName(sym_strings, rec.name_str),
            .words = words,
            .consts = consts,
            .children = children,
            .symbols = symbols,
            .catches = catches,
            .call_infos = call_infos,
            .kw_names = kw_names,
            .locals = locals,
            .locals_in_env = rec.locals_in_env != 0,
            .outer_vars = outer_vars,
            .outer_writes = outer_writes,
            .reassigned = reassigned,
            .sym_procs = sym_procs,
            .origins = .{
                .path = try resolveSymName(sym_strings, rec.origin_path_str),
                .program = origins_prog,
                .node_program = node_prog,
            },
            .meta = .{
                .arity = .{
                    .required = ar.required,
                    .post = ar.post,
                    .optional = ar.optional,
                    .kw_required = ar.kw_required,
                    .kw_optional = ar.kw_optional,
                    .kw_req_mask = ar.kw_req_mask,
                    .has_rest = ar.has_rest,
                    .implicit_rest = ar.implicit_rest,
                    .forwards = ar.forwards,
                    .lambda = ar.lambda,
                    .kw_rest = ar.kw_rest,
                    .no_keywords = ar.no_keywords,
                    .has_block = ar.has_block,
                    .packs = ar.packs,
                    .no_block = ar.no_block,
                },
                .trusted = m.trusted,
                .sealed = m.sealed,
                .lock = @fromBackingInt(@intCast(m.lock)),
                .locals_escape = m.locals_escape,
                .backref_slot = m.backref_slot,
                .backref_depth = m.backref_depth,
                .is_method = m.is_method,
                .qualify_owner = m.qualify_owner,
                .block_level = m.block_level,
                .leaf = @bitCast(m.leaf),
                .leaf_val = Value.fromRaw(m.leaf_val),
                .self_types = TypeSet.fromBits(@truncate(m.self_types_bits)),
                .ivar_cache_len = m.ivar_cache_len,
            },
        };
    }

    const roots = try alloc.alloc(EncodedISeq, header.root_count);
    for (parsed.root_indices, roots) |r_idx, *slot| {
        if (r_idx >= header.iseq_count) return error.CorruptBytecode;
        slot.* = iseqs[r_idx];
    }
    return roots;
}

/// Materialize a serialized bytecode image directly into heap `RISeq` cells on `rt`
/// in a single post-order pass: preset symbols skip interning, non-preset symbols and
/// literal fstrings are deduplicated once per image, and no intermediate `EncodedISeq`
/// slices are allocated. Returns root `Ref`s held in `scope`.
pub fn load(alloc: std.mem.Allocator, rt: *Runtime, scope: *Scope, bytes: []const u8) ![]Ref {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const scratch = arena.allocator();

    const parsed = try parseHeader(scratch, bytes);
    const header = parsed.header;
    const sym_strings = try readStringTable(scratch, parsed.bytes, header.symbols_offset, header.symbol_count);
    const strings = try readStringTable(scratch, parsed.bytes, header.strings_offset, header.string_count);
    const payload = parsed.payload;

    // Intern each unique non-preset symbol once for the whole binary image.
    const sym_lut = try scratch.alloc(SymbolId, sym_strings.len);
    for (sym_strings, sym_lut) |name, *slot| {
        slot.* = try rt.intern(name);
    }

    // Reserve root Ref slots in caller's `scope` before opening the nested `load_scope`
    // so `load_scope.release()` unwinds cleanly in LIFO order.
    const iseqs = try alloc.alloc(Ref, header.root_count);
    for (iseqs) |*slot| slot.* = scope.holdRef(Value.qnil);

    const load_scope = rt.newScope();
    defer load_scope.release();

    const built_iseqs = load_scope.hold(ArrayBuffer, try ArrayBuffer.init(rt, header.iseq_count));

    // Cache one fstring per literal string index so repeated literals across ISeqs
    // skip fstring hashing/lookup on subsequent occurrences.
    const fstring_cache = load_scope.hold(ArrayBuffer, if (strings.len == 0)
        Value.absent
    else blk: {
        const buf = try ArrayBuffer.init(rt, strings.len);
        const ab = buf.cast(ArrayBuffer);
        for (0..strings.len) |_| ab.push(rt.heap, Value.absent);
        break :blk buf;
    });
    const fstring_enc = try scratch.alloc(u8, strings.len);
    @memset(fstring_enc, 0xff);

    for (parsed.records, 0..) |rec, i| {
        const item_scope = rt.newScope();
        defer item_scope.release();

        const words: []const u64 = if (rec.words_len == 0) &.{} else blk: {
            if (@as(usize, rec.words_offset) + @as(usize, rec.words_len) * @sizeOf(u64) > payload.len) return error.CorruptBytecode;
            const ptr: [*]const u64 = @ptrCast(@alignCast(payload.ptr + rec.words_offset));
            break :blk ptr[0..rec.words_len];
        };

        const catches: []const CatchEntry = if (rec.catches_len == 0) &.{} else blk: {
            if (@as(usize, rec.catches_offset) + @as(usize, rec.catches_len) * @sizeOf(CatchEntry) > payload.len) return error.CorruptBytecode;
            const ptr: [*]const CatchEntry = @ptrCast(@alignCast(payload.ptr + rec.catches_offset));
            break :blk ptr[0..rec.catches_len];
        };

        const children_ref = item_scope.holdRef(if (rec.children_len == 0)
            Value.absent
        else
            try ArrayBuffer.init(rt, rec.children_len));
        if (rec.children_len > 0) {
            if (@as(usize, rec.children_offset) + @as(usize, rec.children_len) * @sizeOf(u32) > payload.len) return error.CorruptBytecode;
            const child_indices: [*]const u32 = @ptrCast(@alignCast(payload.ptr + rec.children_offset));
            const dst = children_ref.get().cast(ArrayBuffer);
            const built = built_iseqs.ptr();
            for (0..rec.children_len) |c| {
                if (child_indices[c] >= i) return error.CorruptBytecode;
                dst.push(rt.heap, built.get(child_indices[c]));
            }
        }

        const consts_ref = item_scope.holdRef(if (rec.consts_len == 0)
            Value.absent
        else
            try ArrayBuffer.init(rt, rec.consts_len));
        if (rec.consts_len > 0) {
            if (@as(usize, rec.consts_offset) + @as(usize, rec.consts_len) * @sizeOf(SerializedConst) > payload.len) return error.CorruptBytecode;
            const sc_ptr: [*]const SerializedConst = @ptrCast(@alignCast(payload.ptr + rec.consts_offset));
            for (0..rec.consts_len) |c_idx| {
                const sc = sc_ptr[c_idx];
                const val: Value = switch (sc.tag) {
                    0 => Value.fromRaw(sc.val_or_len),
                    1 => blk_str: {
                        const idx = sc.str_or_offset;
                        if (idx >= strings.len) return error.CorruptBytecode;
                        if (fstring_enc[idx] == sc.extra1) {
                            break :blk_str fstring_cache.ptr().get(idx);
                        }
                        const s = try fstring.internBytes(rt, strings[idx], @fromBackingInt(@intCast(sc.extra1)));
                        if (fstring_enc[idx] == 0xff) {
                            fstring_enc[idx] = sc.extra1;
                            rt.heap.writeRef(fstring_cache.get(), &fstring_cache.ptr().slice()[idx], s);
                        }
                        break :blk_str s;
                    },
                    2 => blk_big: {
                        const digits_len = sc.val_or_len;
                        if (@as(usize, sc.str_or_offset) + digits_len * @sizeOf(u64) > payload.len) return error.CorruptBytecode;
                        const dptr: [*]const u64 = @ptrCast(@alignCast(payload.ptr + sc.str_or_offset));
                        break :blk_big try RBignum.fromDigits(rt, dptr[0..digits_len], sc.extra1 != 0);
                    },
                    3 => try RFloat.init(rt, @bitCast(sc.val_or_len)),
                    4 => encoding.REncoding.of(rt, @fromBackingInt(@intCast(sc.extra1))),
                    5 => blk_re: {
                        if (sc.str_or_offset >= strings.len) return error.CorruptBytecode;
                        const pat = try rt.newFrozenStringIn(strings[sc.str_or_offset], @fromBackingInt(@intCast(sc.extra1)));
                        break :blk_re try RRegexp.init(rt, pat, @bitCast(@as(u8, @truncate(sc.extra2))));
                    },
                    6, 7 => Value.fromSymbolId(try resolveSymId(sym_lut, sc.str_or_offset)),
                    8 => blk_arr: {
                        const elems_len = std.math.cast(usize, sc.val_or_len) orelse return error.CorruptBytecode;
                        const off: usize = sc.str_or_offset;
                        if (elems_len > 0) {
                            if (off > payload.len or off % @alignOf(SerializedConst) != 0) return error.CorruptBytecode;
                            if (elems_len > (payload.len - off) / @sizeOf(SerializedConst)) return error.CorruptBytecode;
                        }
                        const arr = item_scope.holdRef(try rt.newArray(elems_len));
                        if (elems_len > 0) {
                            const se_ptr: [*]const SerializedConst = @ptrCast(@alignCast(payload.ptr + off));
                            for (0..elems_len) |e_idx| {
                                const se = se_ptr[e_idx];
                                const ev: Value = switch (se.tag) {
                                    0 => Value.fromRaw(se.val_or_len),
                                    1 => blk_estr: {
                                        const idx = se.str_or_offset;
                                        if (idx >= strings.len) return error.CorruptBytecode;
                                        const enc = std.enums.fromInt(encoding.Enc, se.extra1) orelse return error.CorruptBytecode;
                                        if (fstring_enc[idx] == se.extra1) break :blk_estr fstring_cache.ptr().get(idx);
                                        const s = try fstring.internBytes(rt, strings[idx], enc);
                                        if (fstring_enc[idx] == 0xff) {
                                            fstring_enc[idx] = se.extra1;
                                            rt.heap.writeRef(fstring_cache.get(), &fstring_cache.ptr().slice()[idx], s);
                                        }
                                        break :blk_estr s;
                                    },
                                    6 => Value.fromSymbolId(try resolveSymId(sym_lut, se.str_or_offset)),
                                    else => return error.CorruptBytecode,
                                };
                                arr.get().cast(RArray).pushPresized(rt.heap, ev);
                            }
                        }
                        try object.freeze(rt, arr.get());
                        break :blk_arr arr.get();
                    },
                    9 => blk_range: {
                        const b = try rangeBounds(payload, sc);
                        break :blk_range try rt.newRange(b[0], b[1], sc.extra1 != 0);
                    },
                    else => return error.CorruptBytecode,
                };
                consts_ref.get().cast(ArrayBuffer).push(rt.heap, val);
            }
        }

        const call_infos_ref = item_scope.holdRef(if (rec.call_infos_len == 0)
            Value.absent
        else
            try ArrayBuffer.init(rt, rec.call_infos_len));
        if (rec.call_infos_len > 0) {
            if (@as(usize, rec.call_infos_offset) + @as(usize, rec.call_infos_len) * @sizeOf(SerializedCallInfo) > payload.len) return error.CorruptBytecode;
            const sci_ptr: [*]const SerializedCallInfo = @ptrCast(@alignCast(payload.ptr + rec.call_infos_offset));
            for (0..rec.call_infos_len) |ci_idx| {
                const sci = sci_ptr[ci_idx];
                const info: CallInfo = .{
                    .name = try resolveSymId(sym_lut, sci.name_str),
                    .argc = std.math.cast(u15, sci.argc) orelse return error.CorruptBytecode,
                    .flags = @bitCast(std.math.cast(u9, sci.flags) orelse return error.CorruptBytecode),
                };
                const val = if (sci.kw_names_len == 0)
                    info.toValue()
                else blk_ci: {
                    if (@as(usize, sci.kw_names_offset) + @as(usize, sci.kw_names_len) * @sizeOf(u32) > payload.len) return error.CorruptBytecode;
                    const kw_refs: [*]const u32 = @ptrCast(@alignCast(payload.ptr + sci.kw_names_offset));
                    const kw_slice = kw_refs[0..sci.kw_names_len];
                    for (sci_ptr[0..ci_idx], 0..) |earlier, j| {
                        if (earlier.kw_names_len == sci.kw_names_len and
                            earlier.name_str == sci.name_str and
                            earlier.argc == sci.argc and
                            earlier.flags == sci.flags)
                        {
                            const earlier_refs: [*]const u32 = @ptrCast(@alignCast(payload.ptr + earlier.kw_names_offset));
                            if (std.mem.eql(u32, earlier_refs[0..earlier.kw_names_len], kw_slice)) {
                                break :blk_ci call_infos_ref.get().cast(ArrayBuffer).get(j);
                            }
                        }
                    }
                    const rci = try RCallInfo.initUnfilled(rt.heap, info, sci.kw_names_len);
                    for (rci.kwNames(), kw_slice) |*slot, ref| slot.* = try resolveSymId(sym_lut, ref);
                    break :blk_ci Value.fromHeapPtr(rci);
                };
                call_infos_ref.get().cast(ArrayBuffer).push(rt.heap, val);
            }
        }

        const kw_names_ref = item_scope.holdRef(if (rec.kw_names_len == 0)
            Value.absent
        else
            try ArrayBuffer.init(rt, rec.kw_names_len));
        if (rec.kw_names_len > 0) {
            if (@as(usize, rec.kw_names_offset) + @as(usize, rec.kw_names_len) * @sizeOf(u32) > payload.len) return error.CorruptBytecode;
            const kw_refs: [*]const u32 = @ptrCast(@alignCast(payload.ptr + rec.kw_names_offset));
            const dst = kw_names_ref.get().cast(ArrayBuffer);
            for (0..rec.kw_names_len) |k| {
                dst.push(rt.heap, Value.fromSymbolId(try resolveSymId(sym_lut, kw_refs[k])));
            }
        }

        const origins_prog = if (rec.origin_prog_len == 0) "" else blk: {
            if (@as(usize, rec.origin_prog_offset) + @as(usize, rec.origin_prog_len) > payload.len) return error.CorruptBytecode;
            break :blk payload[rec.origin_prog_offset..][0..rec.origin_prog_len];
        };
        const node_prog = if (rec.node_prog_len == 0) "" else blk: {
            if (@as(usize, rec.node_prog_offset) + @as(usize, rec.node_prog_len) > payload.len) return error.CorruptBytecode;
            break :blk payload[rec.node_prog_offset..][0..rec.node_prog_len];
        };

        const origin_path_raw = try resolveSymId(sym_lut, rec.origin_path_str);
        const origin_path_name = rt.shared.symbols.nameOf(origin_path_raw);
        const origin_path: SymbolId = if (origin_path_name.len == 0)
            @fromBackingInt(0)
        else
            origin_path_raw;
        const absolute_path: SymbolId = if (std.mem.startsWith(u8, origin_path_name, "(eval at "))
            @fromBackingInt(0)
        else
            origin_path;

        const m = rec.meta;
        if (m.ivar_cache_len > vm_interp.no_ic) return error.CorruptBytecode;
        const ar = m.arity;
        const meta: Meta = .{
            .arity = .{
                .required = ar.required,
                .post = ar.post,
                .optional = ar.optional,
                .kw_required = ar.kw_required,
                .kw_optional = ar.kw_optional,
                .kw_req_mask = ar.kw_req_mask,
                .has_rest = ar.has_rest,
                .implicit_rest = ar.implicit_rest,
                .forwards = ar.forwards,
                .lambda = ar.lambda,
                .kw_rest = ar.kw_rest,
                .no_keywords = ar.no_keywords,
                .has_block = ar.has_block,
                .packs = ar.packs,
                .no_block = ar.no_block,
            },
            .locals_in_env = rec.locals_in_env != 0,
            .locals_escape = m.locals_escape,
            .backref_slot = m.backref_slot,
            .backref_depth = m.backref_depth,
            .is_method = m.is_method,
            .qualify_owner = m.qualify_owner,
            .block_level = m.block_level,
            .leaf = @bitCast(m.leaf),
            .leaf_val = Value.fromRaw(m.leaf_val),
            .trusted = m.trusted,
            .sealed = m.sealed,
            .lock = @fromBackingInt(@intCast(m.lock)),
            .self_types = TypeSet.fromBits(@truncate(m.self_types_bits)),
            .ivar_cache_len = m.ivar_cache_len,
        };

        const obj = try RISeq.initUnfilled(
            rt,
            try resolveSymId(sym_lut, rec.name_str),
            origin_path,
            absolute_path,
            words,
            consts_ref.get(),
            children_ref.get(),
            catches,
            call_infos_ref.get(),
            kw_names_ref.get(),
            origins_prog,
            node_prog,
            .{
                .sym_len = rec.symbols_len,
                .local_len = rec.locals_len,
                .outer_len = rec.outer_vars_len,
                .outer_write_len = rec.outer_writes_len,
                .reassigned_len = rec.reassigned_len,
            },
            meta,
            rt.cISeq,
        );
        try fillSymIds(obj.symbolIds(), sym_lut, payload, rec.symbols_offset);
        try fillSymIds(obj.localIds(), sym_lut, payload, rec.locals_offset);
        try fillSymIds(obj.outerIds(), sym_lut, payload, rec.outer_vars_offset);
        try fillSymIds(obj.outerWriteIds(), sym_lut, payload, rec.outer_writes_offset);
        try fillSymIds(obj.reassignedIds(), sym_lut, payload, rec.reassigned_offset);

        built_iseqs.ptr().push(rt.heap, Value.fromHeapPtr(obj));

        if (rec.sym_procs_len > 0) {
            if (@as(usize, rec.sym_procs_offset) + @as(usize, rec.sym_procs_len) * @sizeOf(u32) > payload.len) return error.CorruptBytecode;
            const sp_refs: [*]const u32 = @ptrCast(@alignCast(payload.ptr + rec.sym_procs_offset));
            for (sp_refs[0..rec.sym_procs_len]) |ref| {
                try vm_interp.ensureSymbolFastBlocks(rt, try resolveSymId(sym_lut, ref));
            }
        }
    }

    for (parsed.root_indices, iseqs) |r_idx, *slot| {
        if (r_idx >= header.iseq_count) return error.CorruptBytecode;
        var val = built_iseqs.ptr().get(r_idx);
        if (build_options.lift_round_trip) {
            val = try vm_interp.roundTrip(alloc, rt, val, lir.num_regs);
        }
        slot.set(val);
    }
    return iseqs;
}

const testing = std.testing;
const Process = @import("process.zig").Process;
const Compiler = @import("frontend/compiler.zig").Compiler;

test "iseq_binary dump and deserialize single script" {
    const mem = testing.allocator;
    const code =
        \\def add(a, b = 1)
        \\  a + b
        \\end
        \\add(41)
    ;
    var arena = std.heap.ArenaAllocator.init(mem);
    defer arena.deinit();
    const scratch = arena.allocator();

    const iseq = try Compiler.compileISeq(scratch, code, "test.rb", .{});
    const bytes = try dump(scratch, &.{iseq});

    const roots = try deserialize(scratch, bytes);
    try testing.expectEqual(1, roots.len);

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const scope = vm.newScope();
    defer scope.release();

    const val = scope.holdRef(try vm_interp.loadISeq(mem, vm.runtime(), roots[0]));
    vm_interp.link(vm.runtime(), val.get().cast(RISeq));
    const result = try vm.eval(val.get());
    try testing.expectEqual(42, result.toInt());
}

test "iseq_binary round-trip with multiple roots and literals" {
    const mem = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(mem);
    defer arena.deinit();
    const scratch = arena.allocator();

    const code1 = "class Foo; def bar; :baz; end; end";
    const code2 = "Foo.new.bar";

    const iseq1 = try Compiler.compileISeq(scratch, code1, "file1.rb", .{});
    const iseq2 = try Compiler.compileISeq(scratch, code2, "file2.rb", .{});

    const bytes = try dump(scratch, &.{ iseq1, iseq2 });

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    var scope = vm.newScope();
    defer scope.release();

    const iseq_refs = try load(mem, vm.runtime(), &scope, bytes);
    defer mem.free(iseq_refs);
    try testing.expectEqual(2, iseq_refs.len);

    _ = try vm.eval(iseq_refs[0].get());
    vm_interp.link(vm.runtime(), iseq_refs[0].get().cast(RISeq));

    const result = try vm.eval(iseq_refs[1].get());
    vm_interp.link(vm.runtime(), iseq_refs[1].get().cast(RISeq));

    try testing.expectEqualStrings("baz", vm.runtime().id2name(result.toSymbolId()));
}

test "iseq_binary round-trips an iseq field for field" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    // Children, keywords, catch tables, captured and reassigned locals, splats,
    // block args and every kind of literal, so each field has something in it.
    const code =
        \\class Foo
        \\  LITERALS = [1208925819614629174706176, -1208925819614629174706176, 5.0e-324, -0.0, __ENCODING__]
        \\  def bar a, b = 1, *rest, key:, opt: 2, **kw, &blk
        \\    total = 0
        \\    [a, b, *rest].each { |x| total += x }
        \\    begin
        \\      Integer("x")
        \\    rescue ArgumentError => e
        \\      total -= 1
        \\    ensure
        \\      total += 1
        \\    end
        \\    blk&.call(total, key: key, **kw)
        \\    [total, 1.5, "str", :sym, /re+/i, 1..3, LITERALS, opt]
        \\  end
        \\end
        \\Foo.new.bar(1, 2, 3, key: 4) { |t, **| t }
    ;
    const iseq = try Compiler.compileISeq(scratch, code, "round_trip.rb", .{});
    const bytes = try dump(scratch, &.{iseq});
    const roots = try deserialize(scratch, bytes);
    try testing.expectEqual(1, roots.len);
    try testing.expectEqualDeep(iseq, roots[0]);

    // Direct `load` executes identically and bakes preset symbols without emitting
    // them into the non-preset symbol table.
    const header: *const Header = @ptrCast(@alignCast(bytes.ptr));
    try testing.expect(header.symbol_count < 20);

    const vm = try Process.init(testing.allocator);
    defer vm.deinit(testing.allocator);
    var scope = vm.newScope();
    defer scope.release();
    const iseq_refs = try load(testing.allocator, vm.runtime(), &scope, bytes);
    defer testing.allocator.free(iseq_refs);
    vm_interp.link(vm.runtime(), iseq_refs[0].get().cast(RISeq));
    const res = scope.hold(@import("array.zig").RArray, try vm.eval(iseq_refs[0].get()));
    try testing.expectEqual(Value.fromInt(6), try res.ptr().get(0));
    try testing.expectEqual(@as(f64, 1.5), (try res.ptr().get(1)).floatValue());
    try testing.expectEqualStrings("str", (try res.ptr().get(2)).cast(RString).slice());
    try testing.expectEqualStrings("sym", vm.runtime().id2name((try res.ptr().get(3)).toSymbolId()));
    try testing.expect((try res.ptr().get(3)).toSymbolId().isStatic());
    const re = scope.holdRef(try res.ptr().get(4));
    try testing.expect(re.get().isLayout(.regexp));
    const src_v = try vm.runtime().funcall(re.get(), try vm.runtime().intern("source"), &.{});
    try testing.expectEqualStrings("re+", src_v.cast(RString).slice());
    const subject = scope.holdRef(try vm.runtime().newString("REEE"));
    try testing.expectEqual(Value.fromInt(0), try vm.runtime().funcall(re.get(), try vm.runtime().intern("=~"), &.{subject.get()}));
    try testing.expectEqual(Value.fromInt(2), try res.ptr().get(7));
}

test "iseq_binary round-trips sym_procs and populates Shared.sym_fast on load" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    const code =
        \\def never_called
        \\  [].map(&:bin_loaded_amp_sym)
        \\  :bin_loaded_call_sym.to_proc
        \\end
    ;
    const iseq = try Compiler.compileISeq(scratch, code, "sym_procs.rb", .{});
    try testing.expectEqual(@as(usize, 2), iseq.sym_procs.len);
    const bytes = try dump(scratch, &.{iseq});
    const roots = try deserialize(scratch, bytes);
    try testing.expectEqualDeep(iseq, roots[0]);

    const vm = try Process.init(testing.allocator);
    defer vm.deinit(testing.allocator);
    const rt = vm.runtime();
    var scope = vm.newScope();
    defer scope.release();
    const iseq_refs = try load(testing.allocator, rt, &scope, bytes);
    defer testing.allocator.free(iseq_refs);

    const amp_id = try rt.intern("bin_loaded_amp_sym");
    const call_id = try rt.intern("bin_loaded_call_sym");
    try testing.expect(rt.shared.sym_fast.get(amp_id, 1).?.isLayout(.block));
    try testing.expect(rt.shared.sym_fast.get(amp_id, 2).?.isLayout(.block));
    try testing.expect(rt.shared.sym_fast.get(call_id, 1).?.isLayout(.block));
    try testing.expect(rt.shared.sym_fast.get(call_id, 2).?.isLayout(.block));
}

const RString = @import("string.zig").RString;
