const std = @import("std");
const vm_interp = @import("backends/vm/interpreter.zig");
const EncodedISeq = vm_interp.EncodedISeq;
const lir = @import("backends/vm/lir.zig");
const source = @import("source.zig");
const Origins = vm_interp.Origins;
const CatchEntry = @import("iseq.zig").CatchEntry;
const CallInfoEntry = vm_interp.CallInfoEntry;
const CallInfo = @import("iseq.zig").CallInfo;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const handle = @import("handle.zig");
const Scope = handle.Scope;
const Ref = handle.Ref;
const Value = @import("value.zig").Value;
const SymbolId = @import("symbol.zig").SymbolId;
const RISeq = @import("iseq.zig").RISeq;
const object = @import("object.zig");
const TypeSet = object.TypeSet;
const function_mod = @import("frontend/function.zig");
const Arity = function_mod.Arity;
const Lock = @import("frontend/rbs.zig").Lock;
const encoding = @import("encoding.zig");
const regexp = @import("regexp.zig");
const primitive = @import("primitive.zig");

pub const Magic = [4]u8{ 'Z', 'R', 'B', 1 };
pub const CurrentVersion = 4;

pub const Header = extern struct {
    magic: [4]u8 = Magic,
    version: u32 = CurrentVersion,
    target_hash: u64,
    flags: u32 = 0,
    root_count: u32,
    iseq_count: u32,
    string_count: u32,
    header_size: u32 = @sizeOf(Header),
    strings_offset: u32,
    strings_size: u32,
    iseqs_offset: u32,
    iseqs_size: u32,
    roots_offset: u32,
    payload_offset: u32,
    payload_size: u32,
};

pub const ArityRecord = extern struct {
    required: u16,
    post: u16,
    optional: u16,
    kw_required: u16,
    kw_optional: u16,
    pad: u16 = 0,
    kw_req_mask: u64,
    has_rest: bool,
    forwards: bool,
    lambda: bool,
    kw_rest: bool,
    has_block: bool,
    packs: bool,
    pad2: [2]u8 = .{ 0, 0 },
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
    pad2: [3]u8 = .{ 0, 0, 0 },
    leaf_val: u64 = 0,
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
    flags: u8,
    pad: u8 = 0,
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
    return hasher.final();
}

const StringPool = struct {
    map: std.StringHashMap(u32),
    list: std.ArrayList([]const u8),
    total_bytes: usize = 0,

    fn init(alloc: std.mem.Allocator) !StringPool {
        var self = StringPool{
            .map = std.StringHashMap(u32).init(alloc),
            .list = std.ArrayList([]const u8).empty,
        };
        // Index 0 represents empty string ""
        try self.list.append(alloc, "");
        try self.map.put("", 0);
        return self;
    }

    fn put(self: *StringPool, alloc: std.mem.Allocator, s: []const u8) !u32 {
        if (self.map.get(s)) |idx| return idx;
        const idx: u32 = @intCast(self.list.items.len);
        try self.list.append(alloc, s);
        try self.map.put(s, idx);
        self.total_bytes += s.len;
        return idx;
    }
};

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
    var pool = try StringPool.init(alloc);

    var all_iseqs: std.ArrayList(*const EncodedISeq) = .empty;
    var iseq_map: std.AutoHashMap(*const EncodedISeq, u32) = .init(alloc);

    // Collect all iseqs in post-order (children before parent)
    for (roots) |*root| {
        try collectISeq(alloc, root, &all_iseqs, &iseq_map);
    }

    // Intern all strings into string pool
    for (all_iseqs.items) |iseq| {
        _ = try pool.put(alloc, iseq.name);
        _ = try pool.put(alloc, iseq.origins.path);
        for (iseq.symbols) |s| _ = try pool.put(alloc, s);
        for (iseq.locals) |s| _ = try pool.put(alloc, s);
        for (iseq.outer_vars) |s| _ = try pool.put(alloc, s);
        for (iseq.outer_writes) |s| _ = try pool.put(alloc, s);
        for (iseq.reassigned) |s| _ = try pool.put(alloc, s);
        for (iseq.kw_names) |s| _ = try pool.put(alloc, s);
        for (iseq.call_infos) |ci| {
            _ = try pool.put(alloc, ci.name);
            for (ci.kw_names) |kwn| _ = try pool.put(alloc, kwn);
        }
        for (iseq.consts) |c| {
            switch (c) {
                .str => |x| _ = try pool.put(alloc, x.bytes),
                .regexp => |x| _ = try pool.put(alloc, x.bytes),
                .class => |name| _ = try pool.put(alloc, name),
                .method => |name| _ = try pool.put(alloc, name),
                else => {},
            }
        }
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

        // Symbols indices
        const sym_indices = try alloc.alloc(u32, iseq.symbols.len);
        for (iseq.symbols, sym_indices) |s, *idx| idx.* = pool.map.get(s).?;
        const symbols_offset = try payload.writeSlice(u32, sym_indices);

        // Locals indices
        const local_indices = try alloc.alloc(u32, iseq.locals.len);
        for (iseq.locals, local_indices) |s, *idx| idx.* = pool.map.get(s).?;
        const locals_offset = try payload.writeSlice(u32, local_indices);

        const outer_indices = try alloc.alloc(u32, iseq.outer_vars.len);
        for (iseq.outer_vars, outer_indices) |s, *idx| idx.* = pool.map.get(s).?;
        const outer_vars_offset = try payload.writeSlice(u32, outer_indices);

        const outer_write_indices = try alloc.alloc(u32, iseq.outer_writes.len);
        for (iseq.outer_writes, outer_write_indices) |s, *idx| idx.* = pool.map.get(s).?;
        const outer_writes_offset = try payload.writeSlice(u32, outer_write_indices);

        const reassigned_indices = try alloc.alloc(u32, iseq.reassigned.len);
        for (iseq.reassigned, reassigned_indices) |s, *idx| idx.* = pool.map.get(s).?;
        const reassigned_offset = try payload.writeSlice(u32, reassigned_indices);

        // Keyword names indices
        const kw_indices = try alloc.alloc(u32, iseq.kw_names.len);
        for (iseq.kw_names, kw_indices) |s, *idx| idx.* = pool.map.get(s).?;
        const kw_names_offset = try payload.writeSlice(u32, kw_indices);

        // Origins byte programs
        const origin_prog_offset = try payload.writeBytes(iseq.origins.program);
        const node_prog_offset = try payload.writeBytes(iseq.origins.node_program);

        // Call infos
        const call_infos_offset = if (iseq.call_infos.len == 0) 0 else blk: {
            const serialized_ci = try alloc.alloc(SerializedCallInfo, iseq.call_infos.len);
            for (iseq.call_infos, serialized_ci) |ci, *sci| {
                const ci_kw_indices = try alloc.alloc(u32, ci.kw_names.len);
                for (ci.kw_names, ci_kw_indices) |kwn, *slot| slot.* = pool.map.get(kwn).?;
                const ci_kw_offset = try payload.writeSlice(u32, ci_kw_indices);
                sci.* = .{
                    .name_str = pool.map.get(ci.name).?,
                    .argc = ci.argc,
                    .flags = @bitCast(ci.flags),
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
                    .str => |x| sc.* = .{ .tag = 1, .extra1 = @intCast(@intFromEnum(x.enc)), .str_or_offset = pool.map.get(x.bytes).? },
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
                    .encoding => |e| sc.* = .{ .tag = 4, .extra1 = @intCast(@intFromEnum(e)) },
                    .regexp => |x| sc.* = .{
                        .tag = 5,
                        .extra1 = @intCast(@intFromEnum(x.enc)),
                        .extra2 = @as(u8, @bitCast(x.options)),
                        .str_or_offset = pool.map.get(x.bytes).?,
                    },
                    .class => |name| sc.* = .{ .tag = 6, .str_or_offset = pool.map.get(name).? },
                    .method => |name| sc.* = .{ .tag = 7, .str_or_offset = pool.map.get(name).? },
                }
            }
            break :blk try payload.writeSlice(SerializedConst, serialized_c);
        };

        const arity = iseq.meta.arity;
        rec.* = .{
            .name_str = pool.map.get(iseq.name).?,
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
            .locals_in_env = @intFromBool(iseq.locals_in_env),
            .origin_path_str = pool.map.get(iseq.origins.path).?,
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
                    .forwards = arity.forwards,
                    .lambda = arity.lambda,
                    .kw_rest = arity.kw_rest,
                    .has_block = arity.has_block,
                    .packs = arity.packs,
                },
                .trusted = iseq.meta.trusted,
                .sealed = iseq.meta.sealed,
                .lock = @intFromEnum(iseq.meta.lock),
                .locals_escape = iseq.meta.locals_escape,
                .is_method = iseq.meta.is_method,
                .qualify_owner = iseq.meta.qualify_owner,
                .block_level = iseq.meta.block_level,
                .leaf = @bitCast(iseq.meta.leaf),
                .leaf_val = iseq.meta.leaf_val.raw(),
                .self_types_bits = iseq.meta.self_types.toBits(),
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

    // 2. String table (offsets array + bytes)
    try alignOut(alloc, &out, 4);
    const strings_offset: u32 = @intCast(out.items.len);
    const str_offsets = try alloc.alloc(u32, pool.list.items.len + 1);
    var str_pos: u32 = 0;
    for (pool.list.items, 0..) |s, i| {
        str_offsets[i] = str_pos;
        str_pos += @intCast(s.len);
    }
    str_offsets[pool.list.items.len] = str_pos;
    try out.appendSlice(alloc, std.mem.sliceAsBytes(str_offsets));
    for (pool.list.items) |s| try out.appendSlice(alloc, s);
    const strings_size: u32 = @intCast(out.items.len - strings_offset);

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
        .string_count = @intCast(pool.list.items.len),
        .strings_offset = strings_offset,
        .strings_size = strings_size,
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
    map: *std.AutoHashMap(*const EncodedISeq, u32),
) !void {
    if (map.contains(iseq)) return;
    for (iseq.children) |*child| {
        try collectISeq(alloc, child, list, map);
    }
    const idx: u32 = @intCast(list.items.len);
    try list.append(alloc, iseq);
    try map.put(iseq, idx);
}

pub const DeserializeError = error{
    BufferTooSmall,
    InvalidMagic,
    IncompatibleVersion,
    IncompatibleTargetHash,
    CorruptBytecode,
    OutOfMemory,
};

/// Deserialize a binary byte buffer into an array of root `EncodedISeq`s.
/// Strings and byte slices in the returned ISeqs point directly into `bytes`.
fn readNames(alloc: std.mem.Allocator, payload: []const u8, strings: []const []const u8, offset: u32, len: u32) DeserializeError![]const []const u8 {
    if (len == 0) return &.{};
    if (offset + len * @sizeOf(u32) > payload.len) return error.CorruptBytecode;
    const indices: [*]const u32 = @ptrCast(@alignCast(payload.ptr + offset));
    const list = try alloc.alloc([]const u8, len);
    for (0..len) |o| list[o] = strings[indices[o]];
    return list;
}

pub fn deserialize(alloc: std.mem.Allocator, raw_bytes: []const u8) DeserializeError![]const EncodedISeq {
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

    const str_count = header.string_count;
    const offsets_size = (str_count + 1) * @sizeOf(u32);
    if (header.strings_offset + offsets_size > bytes.len) return error.CorruptBytecode;

    const str_offsets: [*]const u32 = @ptrCast(@alignCast(bytes.ptr + header.strings_offset));
    const str_bytes_start = header.strings_offset + offsets_size;

    const strings = try alloc.alloc([]const u8, str_count);
    for (0..str_count) |i| {
        const start = str_offsets[i];
        const end = str_offsets[i + 1];
        if (str_bytes_start + end > bytes.len) return error.CorruptBytecode;
        strings[i] = bytes[str_bytes_start + start .. str_bytes_start + end];
    }

    if (header.iseqs_offset + header.iseq_count * @sizeOf(ISeqRecord) > bytes.len) return error.CorruptBytecode;
    const records: [*]const ISeqRecord = @ptrCast(@alignCast(bytes.ptr + header.iseqs_offset));

    const payload = bytes[header.payload_offset..];
    if (header.payload_offset + header.payload_size > bytes.len) return error.CorruptBytecode;

    const iseqs = try alloc.alloc(EncodedISeq, header.iseq_count);
    for (0..header.iseq_count) |i| {
        const rec = records[i];

        // Words
        const words: []const u64 = if (rec.words_len == 0) &.{} else blk: {
            if (rec.words_offset + rec.words_len * @sizeOf(u64) > payload.len) return error.CorruptBytecode;
            const ptr: [*]const u64 = @ptrCast(@alignCast(payload.ptr + rec.words_offset));
            break :blk ptr[0..rec.words_len];
        };

        // Catches
        const catches: []const CatchEntry = if (rec.catches_len == 0) &.{} else blk: {
            if (rec.catches_offset + rec.catches_len * @sizeOf(CatchEntry) > payload.len) return error.CorruptBytecode;
            const ptr: [*]const CatchEntry = @ptrCast(@alignCast(payload.ptr + rec.catches_offset));
            break :blk ptr[0..rec.catches_len];
        };

        // Children
        const children = if (rec.children_len == 0) &[_]EncodedISeq{} else blk: {
            if (rec.children_offset + rec.children_len * @sizeOf(u32) > payload.len) return error.CorruptBytecode;
            const child_indices: [*]const u32 = @ptrCast(@alignCast(payload.ptr + rec.children_offset));
            const list = try alloc.alloc(EncodedISeq, rec.children_len);
            for (0..rec.children_len) |c| {
                list[c] = iseqs[child_indices[c]];
            }
            break :blk list;
        };

        // Symbols
        const symbols = if (rec.symbols_len == 0) &[_][]const u8{} else blk: {
            if (rec.symbols_offset + rec.symbols_len * @sizeOf(u32) > payload.len) return error.CorruptBytecode;
            const sym_indices: [*]const u32 = @ptrCast(@alignCast(payload.ptr + rec.symbols_offset));
            const list = try alloc.alloc([]const u8, rec.symbols_len);
            for (0..rec.symbols_len) |s| list[s] = strings[sym_indices[s]];
            break :blk list;
        };

        // Locals
        const locals = if (rec.locals_len == 0) &[_][]const u8{} else blk: {
            if (rec.locals_offset + rec.locals_len * @sizeOf(u32) > payload.len) return error.CorruptBytecode;
            const loc_indices: [*]const u32 = @ptrCast(@alignCast(payload.ptr + rec.locals_offset));
            const list = try alloc.alloc([]const u8, rec.locals_len);
            for (0..rec.locals_len) |l| list[l] = strings[loc_indices[l]];
            break :blk list;
        };

        const outer_vars = try readNames(alloc, payload, strings, rec.outer_vars_offset, rec.outer_vars_len);
        const outer_writes = try readNames(alloc, payload, strings, rec.outer_writes_offset, rec.outer_writes_len);
        const reassigned = try readNames(alloc, payload, strings, rec.reassigned_offset, rec.reassigned_len);

        // Keyword names
        const kw_names = if (rec.kw_names_len == 0) &[_][]const u8{} else blk: {
            if (rec.kw_names_offset + rec.kw_names_len * @sizeOf(u32) > payload.len) return error.CorruptBytecode;
            const kw_indices: [*]const u32 = @ptrCast(@alignCast(payload.ptr + rec.kw_names_offset));
            const list = try alloc.alloc([]const u8, rec.kw_names_len);
            for (0..rec.kw_names_len) |k| list[k] = strings[kw_indices[k]];
            break :blk list;
        };

        // Origins
        const origins_prog = if (rec.origin_prog_len == 0) "" else payload[rec.origin_prog_offset..][0..rec.origin_prog_len];
        const node_prog = if (rec.node_prog_len == 0) "" else payload[rec.node_prog_offset..][0..rec.node_prog_len];

        // Call Infos
        const call_infos = if (rec.call_infos_len == 0) &[_]CallInfoEntry{} else blk: {
            if (rec.call_infos_offset + rec.call_infos_len * @sizeOf(SerializedCallInfo) > payload.len) return error.CorruptBytecode;
            const sci_ptr: [*]const SerializedCallInfo = @ptrCast(@alignCast(payload.ptr + rec.call_infos_offset));
            const list = try alloc.alloc(CallInfoEntry, rec.call_infos_len);
            for (0..rec.call_infos_len) |ci_idx| {
                const sci = sci_ptr[ci_idx];
                const ci_kw_names = if (sci.kw_names_len == 0) &[_][]const u8{} else kwn_blk: {
                    const kwn_indices: [*]const u32 = @ptrCast(@alignCast(payload.ptr + sci.kw_names_offset));
                    const kwn_list = try alloc.alloc([]const u8, sci.kw_names_len);
                    for (0..sci.kw_names_len) |k| kwn_list[k] = strings[kwn_indices[k]];
                    break :kwn_blk kwn_list;
                };
                list[ci_idx] = .{
                    .name = strings[sci.name_str],
                    .argc = sci.argc,
                    .flags = @bitCast(sci.flags),
                    .kw_names = ci_kw_names,
                };
            }
            break :blk list;
        };

        // Consts
        const consts = if (rec.consts_len == 0) &[_]lir.Immediate{} else blk: {
            if (rec.consts_offset + rec.consts_len * @sizeOf(SerializedConst) > payload.len) return error.CorruptBytecode;
            const sc_ptr: [*]const SerializedConst = @ptrCast(@alignCast(payload.ptr + rec.consts_offset));
            const list = try alloc.alloc(lir.Immediate, rec.consts_len);
            for (0..rec.consts_len) |c_idx| {
                const sc = sc_ptr[c_idx];
                list[c_idx] = switch (sc.tag) {
                    0 => .{ .imm = Value.fromRaw(sc.val_or_len) },
                    1 => .{ .str = .{ .bytes = strings[sc.str_or_offset], .enc = @enumFromInt(sc.extra1) } },
                    2 => blk_big: {
                        const digits_len = sc.val_or_len;
                        const dptr: [*]const u64 = @ptrCast(@alignCast(payload.ptr + sc.str_or_offset));
                        break :blk_big .{ .big = .{ .digits = dptr[0..digits_len], .negative = sc.extra1 != 0 } };
                    },
                    3 => .{ .float = @bitCast(sc.val_or_len) },
                    4 => .{ .encoding = @enumFromInt(sc.extra1) },
                    5 => .{ .regexp = .{
                        .bytes = strings[sc.str_or_offset],
                        .enc = @enumFromInt(sc.extra1),
                        .options = @bitCast(@as(u8, @truncate(sc.extra2))),
                    } },
                    6 => .{ .class = strings[sc.str_or_offset] },
                    7 => .{ .method = strings[sc.str_or_offset] },
                    else => return error.CorruptBytecode,
                };
            }
            break :blk list;
        };

        const m = rec.meta;
        const ar = m.arity;
        iseqs[i] = .{
            .name = strings[rec.name_str],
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
            .origins = .{
                .path = strings[rec.origin_path_str],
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
                    .forwards = ar.forwards,
                    .lambda = ar.lambda,
                    .kw_rest = ar.kw_rest,
                    .has_block = ar.has_block,
                    .packs = ar.packs,
                },
                .trusted = m.trusted,
                .sealed = m.sealed,
                .lock = @enumFromInt(m.lock),
                .locals_escape = m.locals_escape,
                .is_method = m.is_method,
                .qualify_owner = m.qualify_owner,
                .block_level = m.block_level,
                .leaf = @bitCast(m.leaf),
                .leaf_val = Value.fromRaw(m.leaf_val),
                .self_types = TypeSet.fromBits(@truncate(m.self_types_bits)),
            },
        };
    }

    if (header.roots_offset + header.root_count * @sizeOf(u32) > bytes.len) return error.CorruptBytecode;
    const root_indices: [*]const u32 = @ptrCast(@alignCast(bytes.ptr + header.roots_offset));
    const roots = try alloc.alloc(EncodedISeq, header.root_count);
    for (0..header.root_count) |r| {
        roots[r] = iseqs[root_indices[r]];
    }
    return roots;
}

/// Materialize a serialized bytecode image into heap `RISeq` cells on `rt`.
/// Returns the array of root instruction sequences, held in `scope`.
pub fn load(alloc: std.mem.Allocator, rt: *Runtime, scope: *Scope, bytes: []const u8) ![]Ref {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const scratch = arena.allocator();

    const roots = try deserialize(scratch, bytes);
    const iseqs = try alloc.alloc(Ref, roots.len);
    for (roots, iseqs) |root, *slot| {
        slot.* = scope.holdRef(try vm_interp.loadISeq(alloc, rt, root));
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

test "iseq_binary can serialize and reload all builtins" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    const builtins = @import("builtins.zig");
    const encoded = try builtins.compile(scratch);
    const bytes = try dump(scratch, encoded);

    const reloaded = try deserialize(scratch, bytes);
    try testing.expectEqual(encoded.len, reloaded.len);

    const vm = try Process.init(testing.allocator);
    defer vm.deinit(testing.allocator);
    vm.allowRedefinition();

    try builtins.loadEncoded(scratch, vm.vm, reloaded);
}
