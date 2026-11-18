//! Transcoding over the tries `tool/gentrans/main.rb` generates at build time.
//! A transcoder walks its trie a byte at a time to a leaf word saying what to
//! emit; an `Econv` chains transcoders along the shortest path between two
//! encodings. Input and output are plain byte slices.

const std = @import("std");
const data = @import("transcode_data");

const utf_16_32 = @import("transcode/utf_16_32.zig");
const newline = @import("transcode/newline.zig");
const gb18030 = @import("transcode/gb18030.zig");
const utf8_mac = @import("transcode/utf8_mac.zig");
const escape = @import("transcode/escape.zig");
const iso2022 = @import("transcode/iso2022.zig");
const emoji_iso2022_kddi = @import("transcode/emoji_iso2022_kddi.zig");
const cesu_8 = @import("transcode/cesu_8.zig");

const hand_written = .{ utf_16_32, newline, gb18030, utf8_mac, escape, iso2022, emoji_iso2022_kddi, cesu_8 };

pub const Word = u32;

pub const Tag = enum(u4) {
    child = 0,
    nomap = 1,
    undef = 2,
    invalid = 3,
    zero = 4,
    cp = 5,
    bytes = 6,
    fun_ii = 7,
    fun_si = 8,
    fun_io = 9,
    fun_so = 10,
    fun_sio = 11,
    lookup = 12,
    inline_bytes = 13,
    _,
};

pub inline fn tagOf(w: Word) Tag {
    return @fromBackingInt(@intCast(@as(u4, @truncate(w))));
}

pub inline fn payloadOf(w: Word) u28 {
    return @intCast(w >> 4);
}

pub inline fn word(tag: Tag, payload: u28) Word {
    return (@as(u32, payload) << 4) | @backingInt(tag);
}

pub const NOMAP = word(.nomap, 0);
pub const UNDEF = word(.undef, 0);
pub const INVALID = word(.invalid, 0);
pub const ZERObt = word(.zero, 0);
pub const FUNso = word(.fun_so, 0);
pub const FUNsi = word(.fun_si, 0);
pub const FUNio = word(.fun_io, 0);

pub fn oneByte(b: u8) Word {
    return word(.inline_bytes, 1 | (@as(u28, b) << 4));
}

pub fn twoBytes(b0: u8, b1: u8) Word {
    return word(.inline_bytes, 2 | (@as(u28, b0) << 4) | (@as(u28, b1) << 12));
}

const blob: []const u8 = data.blob;

inline fn rd16(off: usize) u16 {
    return std.mem.readInt(u16, blob[off..][0..2], .little);
}

pub inline fn rd32(off: usize) u32 {
    return std.mem.readInt(u32, blob[off..][0..4], .little);
}

inline fn rd64(off: usize) u64 {
    return std.mem.readInt(u64, blob[off..][0..8], .little);
}

const Node = struct {
    lo: u8,
    hi: u8,
    kind: u3,
    data: u32,
    ext: u32,

    fn at(index: u28) Node {
        const h = rd64(data.nodes_offset + @as(usize, index) * 8);
        return .{
            .lo = @truncate(h),
            .hi = @truncate(h >> 8),
            .kind = @truncate(h >> 16),
            .data = @truncate((h >> 19) & 0x3FFFFF),
            .ext = @truncate(h >> 41),
        };
    }

    fn entry(self: Node, i: u32) Word {
        return switch (self.kind) {
            0 => rd32(data.words_offset + (@as(usize, self.data) + i) * 4),
            1 => self.fromU16(rd16(data.u16_offset + (@as(usize, self.data) + i) * 2), .cp),
            2 => word(.cp, @intCast(self.data + i)),
            3 => self.fromU16(rd16(data.u16_offset + (@as(usize, self.data) + i) * 2), .child),
            4 => self.data,
            else => unreachable,
        };
    }

    fn fromU16(self: Node, v: u16, tag: Tag) Word {
        return switch (v) {
            0xDFFD => NOMAP,
            0xDFFE => UNDEF,
            0xDFFF => INVALID,
            0xD800...0xDFFC => rd32(data.words_offset + (@as(usize, self.ext) + v - 0xD800) * 4),
            else => word(tag, v),
        };
    }
};

pub fn lookupByte(table: Word, b: u8) Word {
    const node = Node.at(payloadOf(table));
    if (b < node.lo or b > node.hi) return INVALID;
    return node.entry(b - node.lo);
}

pub const Compat = data.Compat;

/// Scratch for a stateful transcoder, cast to its own struct.
pub const State = struct {
    bytes: [64]u8 align(8) = undefined,

    pub fn as(self: *State, comptime T: type) *T {
        comptime std.debug.assert(@sizeOf(T) <= 64);
        return @ptrCast(@alignCast(&self.bytes));
    }
};

pub const Transcoder = struct {
    src: []const u8,
    dst: []const u8,
    root: Word,
    inverse: ?u16 = null,
    unit: u8 = 1,
    max_input: u8,
    max_output: u8,
    compat: Compat,
    state_init: ?*const fn (*State) void = null,
    state_fini: ?*const fn (*State) void = null,
    func_ii: ?*const fn (*State, Word) Word = null,
    func_si: ?*const fn (*State, []const u8) Word = null,
    func_io: ?*const fn (*State, Word, []u8) usize = null,
    func_so: ?*const fn (*State, []const u8, []u8) usize = null,
    finish: ?*const fn (*State, []u8) usize = null,
    resetsize: ?*const fn (*State) usize = null,
    resetstate: ?*const fn (*State, []u8) usize = null,
    func_sio: ?*const fn (*State, []const u8, Word, []u8) usize = null,

    pub fn isDecorator(self: *const Transcoder) bool {
        return self.src.len == 0;
    }
};

pub const TableFuncs = struct {
    name: []const u8,
    func_so: ?*const fn (*State, []const u8, []u8) usize = null,
};

fn fromTable(comptime t: data.Table) Transcoder {
    var tr: Transcoder = .{
        .src = t.src,
        .dst = t.dst,
        .root = t.root,
        .inverse = t.inverse,
        .unit = t.unit,
        .max_input = t.max_input,
        .max_output = t.max_output,
        .compat = t.compat,
    };
    var attached = false;
    for (hand_written) |m| {
        if (@hasDecl(m, "table_funcs")) {
            for (m.table_funcs) |f| {
                if (std.mem.eql(u8, f.name, t.name)) {
                    tr.func_so = f.func_so;
                    attached = true;
                }
            }
        }
    }
    if (t.needs_funcs and !attached) @compileError("table " ++ t.name ++ " has function leaves but no functions");
    return tr;
}

/// Path search breaks ties by this order: files by name, and in each file the
/// tables before the hand-written transcoders.
pub const registry: []const Transcoder = blk: {
    @setEvalBranchQuota(1_000_000);
    var list: []const Transcoder = &.{};
    for (data.files) |file| {
        for (data.tables) |t| {
            if (std.mem.eql(u8, t.file, file)) list = list ++ [_]Transcoder{fromTable(t)};
        }
        for (hand_written) |m| {
            if (std.mem.eql(u8, m.file, file)) list = list ++ m.transcoders;
        }
    }
    break :blk list;
};

pub fn find(src: []const u8, dst: []const u8) ?*const Transcoder {
    for (registry) |*tr| {
        if (std.ascii.eqlIgnoreCase(tr.src, src) and std.ascii.eqlIgnoreCase(tr.dst, dst)) return tr;
    }
    return null;
}

/// An encoder rebuilt from its decoder's trie on first use.
pub const InverseMap = struct {
    cps: []u32,
    /// The key bytes for `cps[i]`, first byte lowest.
    keys: []u32,
    lens: []u8,

    fn build(mem: std.mem.Allocator, spec: data.Inverse) !*InverseMap {
        const Pair = struct { cp: u32, seq: u32, key: u32, len: u8 };
        var pairs: std.ArrayList(Pair) = .empty;
        defer pairs.deinit(mem);
        const Walk = struct {
            fn go(list: *std.ArrayList(Pair), m: std.mem.Allocator, table: Word, key: u32, depth: u5) !void {
                const node = Node.at(payloadOf(table));
                var b: u32 = node.lo;
                while (b <= node.hi) : (b += 1) {
                    const w = node.entry(b - node.lo);
                    const k = key | (b << (8 * @as(u5, depth)));
                    switch (tagOf(w)) {
                        .child => try go(list, m, w, k, depth + 1),
                        .cp => {
                            const seq: u32 = @intCast(list.items.len);
                            try list.append(m, .{ .cp = payloadOf(w), .seq = seq, .key = k, .len = @as(u8, depth) + 1 });
                        },
                        else => {},
                    }
                }
            }
        };
        try Walk.go(&pairs, mem, spec.decoder, 0, 0);
        std.sort.pdq(Pair, pairs.items, {}, struct {
            fn lt(_: void, a: Pair, b: Pair) bool {
                return a.cp < b.cp or (a.cp == b.cp and a.seq < b.seq);
            }
        }.lt);
        var n: usize = 0;
        for (pairs.items, 0..) |p, i| {
            const dup = n > 0 and pairs.items[n - 1].cp == p.cp;
            if (dup) {
                if (spec.tie_last) pairs.items[n - 1] = p;
            } else {
                pairs.items[n] = pairs.items[i];
                n += 1;
            }
        }
        const self = try mem.create(InverseMap);
        errdefer mem.destroy(self);
        self.cps = try mem.alloc(u32, n);
        errdefer mem.free(self.cps);
        self.keys = try mem.alloc(u32, n);
        errdefer mem.free(self.keys);
        self.lens = try mem.alloc(u8, n);
        for (pairs.items[0..n], 0..) |p, i| {
            self.cps[i] = p.cp;
            self.keys[i] = p.key;
            self.lens[i] = p.len;
        }
        return self;
    }

    fn destroy(self: *InverseMap, mem: std.mem.Allocator) void {
        mem.free(self.cps);
        mem.free(self.keys);
        mem.free(self.lens);
        mem.destroy(self);
    }

    fn get(self: *const InverseMap, cp: u32) ?usize {
        return std.sort.binarySearch(u32, self.cps, cp, struct {
            fn order(c: u32, item: u32) std.math.Order {
                return std.math.order(c, item);
            }
        }.order);
    }
};

pub const Context = struct {
    inverses: [data.inverses.len]?*InverseMap = @splat(null),

    pub fn deinit(self: *Context, mem: std.mem.Allocator) void {
        for (&self.inverses) |*slot| {
            if (slot.*) |m| m.destroy(mem);
            slot.* = null;
        }
    }

    /// Built on first use by whichever Ractor gets there; one that loses the race
    /// frees its copy.
    fn inverse(self: *Context, mem: std.mem.Allocator, index: u16) !*InverseMap {
        if (@atomicLoad(?*InverseMap, &self.inverses[index], .acquire)) |m| return m;
        const m = try InverseMap.build(mem, data.inverses[index]);
        if (@cmpxchgStrong(?*InverseMap, &self.inverses[index], null, m, .acq_rel, .acquire)) |winner| {
            m.destroy(mem);
            return winner.?;
        }
        return m;
    }
};

fn inverseException(spec: data.Inverse, cp: u32) ?Word {
    var lo: usize = 0;
    var hi: usize = spec.exc_len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const off = data.exc_offset + (@as(usize, spec.exc_start) + mid) * 8;
        const head = rd32(off);
        const first = head & 0x1FFFFF;
        const last = first + (head >> 21);
        if (cp < first) {
            hi = mid;
        } else if (cp > last) {
            lo = mid + 1;
        } else {
            return rd32(off + 4);
        }
    }
    return null;
}

pub const Result = enum {
    invalid_byte_sequence,
    undefined_conversion,
    destination_buffer_full,
    source_buffer_empty,
    finished,
    after_output,
    incomplete_input,
};

pub const INVALID_MASK: u32 = 0x0000000f;
pub const INVALID_REPLACE: u32 = 0x00000002;
pub const UNDEF_MASK: u32 = 0x000000f0;
pub const UNDEF_REPLACE: u32 = 0x00000020;
pub const UNDEF_HEX_CHARREF: u32 = 0x00000030;
pub const ERROR_HANDLER_MASK: u32 = 0x000000ff;
pub const DECORATOR_MASK: u32 = 0x0001ff00;
pub const NEWLINE_DECORATOR_MASK: u32 = 0x00007f00;
pub const UNIVERSAL_NEWLINE_DECORATOR: u32 = 0x00000100;
pub const CRLF_NEWLINE_DECORATOR: u32 = 0x00001000;
pub const CR_NEWLINE_DECORATOR: u32 = 0x00002000;
pub const LF_NEWLINE_DECORATOR: u32 = 0x00004000;
pub const XML_TEXT_DECORATOR: u32 = 0x00008000;
pub const XML_ATTR_CONTENT_DECORATOR: u32 = 0x00010000;
pub const STATEFUL_DECORATOR_MASK: u32 = 0x00f00000;
pub const XML_ATTR_QUOTE_DECORATOR: u32 = 0x00100000;
pub const PARTIAL_INPUT: u32 = 0x00020000;
pub const AFTER_OUTPUT: u32 = 0x00040000;

const Pc = enum(u8) {
    top,
    check_input,
    follow_byte,
    follow_info,
    child_more,
    emit,
    emit_bytes,
    fun_io,
    fun_so,
    fun_sio,
    invalid_wait,
    incomplete,
    finish,
    finished,
};

pub const Transcoding = struct {
    tr: *const Transcoder,
    ctx: *Context,
    mem: std.mem.Allocator,
    resume_position: Pc = .top,
    after_emit: Pc = .top,
    next_table: Word = 0,
    next_info: Word = 0,
    next_byte: u8 = 0,
    output_index: usize = 0,
    recognized_len: usize = 0,
    readagain_len: usize = 0,
    writebuf_off: usize = 0,
    writebuf_len: usize = 0,
    readbuf: []u8,
    writebuf: []u8,
    state: State = .{},

    fn open(mem: std.mem.Allocator, ctx: *Context, tr: *const Transcoder) !*Transcoding {
        if (tr.inverse) |i| _ = try ctx.inverse(mem, i);
        const tc = try mem.create(Transcoding);
        errdefer mem.destroy(tc);
        const readbuf = try mem.alloc(u8, @max(tr.max_input, 8));
        errdefer mem.free(readbuf);
        const writebuf = try mem.alloc(u8, @max(@max(tr.max_output, tr.max_input), 8));
        tc.* = .{ .tr = tr, .ctx = ctx, .mem = mem, .readbuf = readbuf, .writebuf = writebuf };
        if (tr.state_init) |f| f(&tc.state);
        return tc;
    }

    fn close(tc: *Transcoding) void {
        if (tc.tr.state_fini) |f| f(&tc.state);
        tc.mem.free(tc.readbuf);
        tc.mem.free(tc.writebuf);
        tc.mem.destroy(tc);
    }

    pub fn readagainBytes(tc: *const Transcoding) []const u8 {
        return tc.readbuf[tc.recognized_len..][0..tc.readagain_len];
    }

    /// Bytes an invalid sequence handed back are read before new input.
    fn convert(tc: *Transcoding, in: []const u8, in_pos: *usize, out: []u8, out_pos: *usize, opt: u32) Result {
        if (tc.readagain_len != 0) {
            var buf: [64]u8 = undefined;
            const n = tc.readagain_len;
            @memcpy(buf[0..n], tc.readbuf[tc.recognized_len..][0..n]);
            tc.readagain_len = 0;
            var pos: usize = 0;
            const res = tc.run(buf[0..n], &pos, out, out_pos, opt | PARTIAL_INPUT);
            if (res != .source_buffer_empty) {
                const rest = n - pos;
                @memcpy(tc.readbuf[tc.recognized_len + tc.readagain_len ..][0..rest], buf[pos..n]);
                tc.readagain_len += rest;
                return res;
            }
        }
        return tc.run(in, in_pos, out, out_pos, opt);
    }

    const Run = struct {
        tc: *Transcoding,
        in: []const u8,
        in_pos: *usize,
        in_start: usize,
        inchar_start: usize,
        in_p: usize,
        out: []u8,
        out_pos: *usize,
        out_start: usize,
        out_p: usize,
        readagain_len: usize = 0,

        fn pause(r: *Run, ret: Result, pc: Pc) Result {
            const tc = r.tc;
            tc.resume_position = pc;
            const n = r.in_p - r.inchar_start;
            if (n > 0) std.mem.copyForwards(u8, tc.readbuf[tc.recognized_len..][0..n], r.in[r.inchar_start..r.in_p]);
            r.in_pos.* = r.in_p;
            r.out_pos.* = r.out_p;
            tc.recognized_len += n;
            if (r.readagain_len != 0) {
                tc.recognized_len -= r.readagain_len;
                tc.readagain_len = r.readagain_len;
            }
            return ret;
        }

        fn charStart(r: *Run) []const u8 {
            const tc = r.tc;
            const n = r.in_p - r.inchar_start;
            if (r.inchar_start - r.in_start < tc.recognized_len) {
                @memcpy(tc.readbuf[tc.recognized_len..][0..n], r.in[r.inchar_start..r.in_p]);
                return tc.readbuf[0 .. tc.recognized_len + n];
            }
            return r.in[r.inchar_start - tc.recognized_len .. r.in_p];
        }

        fn afterOutput(r: *const Run, opt: u32) bool {
            return opt & AFTER_OUTPUT != 0 and r.out_start != r.out_p;
        }
    };

    /// A resumable state machine: each `return r.pause(...)` records in
    /// `resume_position` where the next call carries on.
    fn run(tc: *Transcoding, in: []const u8, in_pos: *usize, out: []u8, out_pos: *usize, opt: u32) Result {
        const tr = tc.tr;
        const unitlen: usize = tr.unit;
        var r: Run = .{
            .tc = tc,
            .in = in,
            .in_pos = in_pos,
            .in_start = in_pos.*,
            .inchar_start = in_pos.*,
            .in_p = in_pos.*,
            .out = out,
            .out_pos = out_pos,
            .out_start = out_pos.*,
            .out_p = out_pos.*,
        };

        sw: switch (tc.resume_position) {
            .top => {
                r.inchar_start = r.in_p;
                tc.recognized_len = 0;
                tc.next_table = tr.root;
                if (r.afterOutput(opt)) return r.pause(.after_output, .check_input);
                continue :sw .check_input;
            },
            .check_input => {
                if (r.in_p >= in.len) {
                    if (opt & PARTIAL_INPUT == 0) continue :sw .finish;
                    return r.pause(.source_buffer_empty, .top);
                }
                tc.next_byte = in[r.in_p];
                r.in_p += 1;
                continue :sw .follow_byte;
            },
            .follow_byte => {
                tc.next_info = lookupByte(tc.next_table, tc.next_byte);
                continue :sw .follow_info;
            },
            .follow_info => switch (tagOf(tc.next_info)) {
                .nomap => {
                    const n = r.in_p - r.inchar_start;
                    @memcpy(tc.writebuf[0..n], in[r.inchar_start..r.in_p]);
                    tc.writebuf_len = n;
                    tc.writebuf_off = 0;
                    tc.after_emit = .top;
                    continue :sw .emit;
                },
                .child => {
                    if (r.afterOutput(opt)) return r.pause(.after_output, .child_more);
                    continue :sw .child_more;
                },
                .zero => continue :sw .top,
                .cp => {
                    tc.writebuf_len = std.unicode.utf8Encode(@intCast(payloadOf(tc.next_info)), tc.writebuf) catch unreachable;
                    tc.writebuf_off = 0;
                    tc.after_emit = .top;
                    continue :sw .emit;
                },
                .inline_bytes => {
                    const p = payloadOf(tc.next_info);
                    const n: usize = p & 0xF;
                    for (0..n) |i| tc.writebuf[i] = @truncate(p >> @intCast(4 + 8 * i));
                    tc.writebuf_len = n;
                    tc.writebuf_off = 0;
                    tc.after_emit = .top;
                    continue :sw .emit;
                },
                .bytes => {
                    tc.output_index = 0;
                    continue :sw .emit_bytes;
                },
                .fun_ii => {
                    tc.next_info = tr.func_ii.?(&tc.state, tc.next_info);
                    continue :sw .follow_info;
                },
                .fun_si => {
                    tc.next_info = tr.func_si.?(&tc.state, r.charStart());
                    continue :sw .follow_info;
                },
                .fun_io => continue :sw .fun_io,
                .fun_so => continue :sw .fun_so,
                .fun_sio => continue :sw .fun_sio,
                .lookup => {
                    const ch = r.charStart();
                    const cp = std.unicode.utf8Decode(ch) catch unreachable;
                    const spec = data.inverses[tr.inverse.?];
                    if (inverseException(spec, cp)) |w| {
                        tc.next_info = w;
                        continue :sw .follow_info;
                    }
                    // Built by `open`, so this can't fail here.
                    const map = tc.ctx.inverses[tr.inverse.?].?;
                    const at = map.get(cp) orelse {
                        tc.next_info = UNDEF;
                        continue :sw .follow_info;
                    };
                    const n: usize = map.lens[at];
                    for (0..n) |i| tc.writebuf[i] = @truncate(map.keys[at] >> @intCast(8 * i));
                    tc.writebuf_len = n;
                    tc.writebuf_off = 0;
                    tc.after_emit = .top;
                    continue :sw .emit;
                },
                .invalid => {
                    const seen = tc.recognized_len + (r.in_p - r.inchar_start);
                    if (seen <= unitlen) {
                        if (seen < unitlen and r.afterOutput(opt)) return r.pause(.after_output, .invalid_wait);
                        continue :sw .invalid_wait;
                    }
                    const discard_len = ((seen - 1) / unitlen) * unitlen;
                    r.readagain_len = seen - discard_len;
                    return r.pause(.invalid_byte_sequence, .top);
                },
                .undef => return r.pause(.undefined_conversion, .top),
                _ => unreachable,
            },
            .child_more => {
                if (r.in_p >= in.len) {
                    if (opt & PARTIAL_INPUT == 0) continue :sw .incomplete;
                    return r.pause(.source_buffer_empty, .child_more);
                }
                tc.next_byte = in[r.in_p];
                r.in_p += 1;
                tc.next_table = tc.next_info;
                continue :sw .follow_byte;
            },
            .emit => {
                while (tc.writebuf_off < tc.writebuf_len) {
                    if (r.out_p >= out.len) return r.pause(.destination_buffer_full, .emit);
                    out[r.out_p] = tc.writebuf[tc.writebuf_off];
                    r.out_p += 1;
                    tc.writebuf_off += 1;
                }
                continue :sw tc.after_emit;
            },
            .emit_bytes => {
                const p = payloadOf(tc.next_info);
                const len: usize = (p & 0xFF) + 1;
                const off: usize = data.bytes_offset + (p >> 8);
                while (tc.output_index < len) {
                    if (r.out_p >= out.len) return r.pause(.destination_buffer_full, .emit_bytes);
                    out[r.out_p] = blob[off + tc.output_index];
                    r.out_p += 1;
                    tc.output_index += 1;
                }
                continue :sw .top;
            },
            .fun_io => {
                if (r.out_p >= out.len) return r.pause(.destination_buffer_full, .fun_io);
                if (tr.max_output <= out.len - r.out_p) {
                    r.out_p += tr.func_io.?(&tc.state, tc.next_info, out[r.out_p..]);
                    continue :sw .top;
                }
                tc.writebuf_len = tr.func_io.?(&tc.state, tc.next_info, tc.writebuf);
                tc.writebuf_off = 0;
                tc.after_emit = .top;
                continue :sw .emit;
            },
            .fun_so => {
                if (r.out_p >= out.len) return r.pause(.destination_buffer_full, .fun_so);
                const ch = r.charStart();
                if (tr.max_output <= out.len - r.out_p) {
                    r.out_p += tr.func_so.?(&tc.state, ch, out[r.out_p..]);
                    continue :sw .top;
                }
                tc.writebuf_len = tr.func_so.?(&tc.state, ch, tc.writebuf);
                tc.writebuf_off = 0;
                tc.after_emit = .top;
                continue :sw .emit;
            },
            .fun_sio => {
                if (r.out_p >= out.len) return r.pause(.destination_buffer_full, .fun_sio);
                const ch = r.charStart();
                if (tr.max_output <= out.len - r.out_p) {
                    r.out_p += tr.func_sio.?(&tc.state, ch, tc.next_info, out[r.out_p..]);
                    continue :sw .top;
                }
                tc.writebuf_len = tr.func_sio.?(&tc.state, ch, tc.next_info, tc.writebuf);
                tc.writebuf_off = 0;
                tc.after_emit = .top;
                continue :sw .emit;
            },
            .invalid_wait => {
                if (opt & PARTIAL_INPUT != 0 and tc.recognized_len + (in.len - r.inchar_start) < unitlen) {
                    r.in_p = in.len;
                    return r.pause(.source_buffer_empty, .invalid_wait);
                }
                if (tc.recognized_len + (in.len - r.inchar_start) <= unitlen) {
                    r.in_p = in.len;
                } else {
                    r.in_p = r.inchar_start + (unitlen - tc.recognized_len);
                }
                return r.pause(.invalid_byte_sequence, .top);
            },
            .incomplete => return r.pause(.incomplete_input, .top),
            .finish => {
                if (tr.finish) |f| {
                    if (r.out_p >= out.len) return r.pause(.destination_buffer_full, .finish);
                    if (tr.max_output <= out.len - r.out_p) {
                        r.out_p += f(&tc.state, out[r.out_p..]);
                    } else {
                        tc.writebuf_len = f(&tc.state, tc.writebuf);
                        tc.writebuf_off = 0;
                        tc.after_emit = .finished;
                        continue :sw .emit;
                    }
                }
                continue :sw .finished;
            },
            .finished => return r.pause(.finished, .finished),
        }
    }
};

/// Breadth-first over the registry.
pub fn searchPath(mem: std.mem.Allocator, sname: []const u8, dname: []const u8) !?[]*const Transcoder {
    if (std.ascii.eqlIgnoreCase(sname, dname)) return null;
    const Visit = struct { enc: []const u8, via: ?*const Transcoder };
    var visited: std.ArrayList(Visit) = .empty;
    defer visited.deinit(mem);
    try visited.append(mem, .{ .enc = sname, .via = null });
    var head: usize = 0;
    const found: bool = search: while (head < visited.items.len) : (head += 1) {
        const q = visited.items[head].enc;
        for (registry) |*tr| {
            if (!std.ascii.eqlIgnoreCase(tr.src, q)) continue;
            if (std.ascii.eqlIgnoreCase(tr.dst, dname)) {
                try visited.append(mem, .{ .enc = tr.dst, .via = tr });
                break :search true;
            }
        }
        for (registry) |*tr| {
            if (!std.ascii.eqlIgnoreCase(tr.src, q)) continue;
            const seen = for (visited.items) |v| {
                if (std.ascii.eqlIgnoreCase(v.enc, tr.dst)) break true;
            } else false;
            if (!seen) try visited.append(mem, .{ .enc = tr.dst, .via = tr });
        }
    } else false;
    if (!found) return null;

    var path: std.ArrayList(*const Transcoder) = .empty;
    errdefer path.deinit(mem);
    var at = visited.items[visited.items.len - 1];
    while (at.via) |tr| {
        try path.append(mem, tr);
        at = for (visited.items) |v| {
            if (std.ascii.eqlIgnoreCase(v.enc, tr.src)) break v;
        } else unreachable;
    }
    std.mem.reverse(*const Transcoder, path.items);
    return try path.toOwnedSlice(mem);
}

pub fn asciicompatEncoding(name: []const u8) ?[]const u8 {
    var only: ?*const Transcoder = null;
    for (registry) |*tr| {
        if (!std.ascii.eqlIgnoreCase(tr.src, name)) continue;
        if (only != null) return null;
        only = tr;
    }
    const tr = only orelse return null;
    return if (tr.compat == .decoder) tr.dst else null;
}

pub fn hasConvpath(mem: std.mem.Allocator, sname: []const u8, dname: []const u8) !bool {
    if (sname.len == 0 and dname.len == 0) return true;
    const path = try searchPath(mem, sname, dname) orelse return false;
    mem.free(path);
    return true;
}

const Buf = struct {
    buf: []u8 = &.{},
    start: usize = 0,
    end: usize = 0,

    fn deinit(self: *Buf, mem: std.mem.Allocator) void {
        mem.free(self.buf);
        self.* = .{};
    }
};

pub const Elem = struct {
    tc: *Transcoding,
    out: Buf,
    last_result: Result,
};

pub const LastError = struct {
    result: Result = .source_buffer_empty,
    error_tc: ?*Transcoding = null,
    source_encoding: []const u8 = "",
    destination_encoding: []const u8 = "",
    error_bytes: []const u8 = &.{},
    readagain_len: usize = 0,

    pub fn readagainBytes(self: *const LastError) []const u8 {
        const tc = self.error_tc orelse return &.{};
        return tc.readbuf[self.error_bytes.len..][0..self.readagain_len];
    }
};

pub const Econv = struct {
    mem: std.mem.Allocator,
    ctx: *Context,
    flags: u32 = 0,
    source_encoding_name: []const u8 = "",
    destination_encoding_name: []const u8 = "",
    started: bool = false,
    replacement: ?[]const u8 = null,
    replacement_enc: []const u8 = "",
    replacement_allocated: bool = false,
    in: Buf = .{},
    elems: std.ArrayList(Elem) = .empty,
    num_finished: usize = 0,
    last_tc: ?*Transcoding = null,
    last_error: LastError = .{},

    pub fn create(mem: std.mem.Allocator, ctx: *Context) !*Econv {
        const ec = try mem.create(Econv);
        ec.* = .{ .mem = mem, .ctx = ctx };
        return ec;
    }

    pub fn close(ec: *Econv) void {
        if (ec.replacement_allocated) ec.mem.free(ec.replacement.?);
        for (ec.elems.items) |*e| {
            e.tc.close();
            e.out.deinit(ec.mem);
        }
        ec.in.deinit(ec.mem);
        ec.elems.deinit(ec.mem);
        ec.mem.destroy(ec);
    }

    fn addTranscoderAt(ec: *Econv, tr: *const Transcoder, i: usize) !void {
        const buf = try ec.mem.alloc(u8, 4096);
        errdefer ec.mem.free(buf);
        const tc = try Transcoding.open(ec.mem, ec.ctx, tr);
        errdefer tc.close();
        try ec.elems.insert(ec.mem, i, .{ .tc = tc, .out = .{ .buf = buf }, .last_result = .source_buffer_empty });
        if (!tr.isDecorator()) {
            var j = ec.elems.items.len;
            while (j > i) {
                j -= 1;
                const t = ec.elems.items[j].tc;
                if (!t.tr.isDecorator()) {
                    ec.last_tc = t;
                    break;
                }
            }
        }
    }

    fn open0(mem: std.mem.Allocator, ctx: *Context, sname: []const u8, dname: []const u8, ecflags: u32) error{OutOfMemory}!?*Econv {
        const ec = try create(mem, ctx);
        errdefer ec.close();
        if (sname.len == 0 and dname.len == 0) {
            ec.flags = ecflags;
            return ec;
        }
        const path = try searchPath(mem, sname, dname) orelse {
            ec.close();
            return null;
        };
        defer mem.free(path);
        for (path) |tr| try ec.addTranscoderAt(tr, ec.elems.items.len);
        ec.flags = ecflags;
        ec.source_encoding_name = path[0].src;
        ec.destination_encoding_name = path[path.len - 1].dst;
        return ec;
    }

    /// Null when there is no path or the decorators can't be combined.
    pub fn open(mem: std.mem.Allocator, ctx: *Context, sname: []const u8, dname: []const u8, ecflags: u32) error{OutOfMemory}!?*Econv {
        var decorators: [8][]const u8 = undefined;
        const n = decoratorNames(ecflags, &decorators) orelse return null;
        const ec = try open0(mem, ctx, sname, dname, ecflags & ERROR_HANDLER_MASK) orelse return null;
        errdefer ec.close();
        for (decorators[0..n]) |d| {
            if (!try ec.decorateAtLast(d)) {
                ec.close();
                return null;
            }
        }
        ec.flags |= ecflags & ~ERROR_HANDLER_MASK;
        return ec;
    }

    pub fn addConverter(ec: *Econv, sname: []const u8, dname: []const u8, n: usize) !bool {
        if (ec.started) return false;
        const tr = find(sname, dname) orelse return false;
        try ec.addTranscoderAt(tr, n);
        return true;
    }

    pub fn decorateAtFirst(ec: *Econv, decorator_name: []const u8) !bool {
        if (ec.elems.items.len == 0) return ec.addConverter("", decorator_name, 0);
        const tr = ec.elems.items[0].tc.tr;
        if (!tr.isDecorator() and tr.compat == .decoder) return ec.addConverter("", decorator_name, 1);
        return ec.addConverter("", decorator_name, 0);
    }

    pub fn decorateAtLast(ec: *Econv, decorator_name: []const u8) !bool {
        const n = ec.elems.items.len;
        if (n == 0) return ec.addConverter("", decorator_name, 0);
        const tr = ec.elems.items[n - 1].tc.tr;
        if (!tr.isDecorator() and tr.compat == .encoder) return ec.addConverter("", decorator_name, n - 1);
        return ec.addConverter("", decorator_name, n);
    }

    pub fn binmode(ec: *Econv) void {
        const dname: ?[]const u8 = switch (ec.flags & NEWLINE_DECORATOR_MASK) {
            UNIVERSAL_NEWLINE_DECORATOR => "universal_newline",
            CRLF_NEWLINE_DECORATOR => "crlf_newline",
            CR_NEWLINE_DECORATOR => "cr_newline",
            LF_NEWLINE_DECORATOR => "lf_newline",
            else => null,
        };
        if (dname) |d| {
            const target = find("", d).?;
            var j: usize = 0;
            for (ec.elems.items) |e| {
                if (e.tc.tr == target) {
                    e.tc.close();
                    var out = e.out;
                    out.deinit(ec.mem);
                } else {
                    ec.elems.items[j] = e;
                    j += 1;
                }
            }
            ec.elems.shrinkRetainingCapacity(j);
        }
        ec.flags &= ~NEWLINE_DECORATOR_MASK;
    }

    fn transSweep(ec: *Econv, input: []const u8, in_pos: *usize, output: []u8, out_pos: *usize, flags0: u32, start0: usize) ?usize {
        var flags = flags0;
        var start = start0;
        const n = ec.elems.items.len;
        var again = true;
        while (again) {
            again = false;
            var i = start;
            while (i < n) : (i += 1) {
                const te = &ec.elems.items[i];
                var src: []const u8 = input;
                var ipp: *usize = in_pos;
                if (i != 0) {
                    const prev = &ec.elems.items[i - 1];
                    src = prev.out.buf[0..prev.out.end];
                    ipp = &prev.out.start;
                }
                var dst: []u8 = output;
                var opp: *usize = out_pos;
                if (i != n - 1) {
                    if (te.out.start != 0) {
                        const len = te.out.end - te.out.start;
                        std.mem.copyForwards(u8, te.out.buf[0..len], te.out.buf[te.out.start..te.out.end]);
                        te.out.start = 0;
                        te.out.end = len;
                    }
                    dst = te.out.buf;
                    opp = &te.out.end;
                }
                var f = flags;
                if (ec.num_finished != i) f |= PARTIAL_INPUT;
                if (i == 0 and flags & AFTER_OUTPUT != 0) {
                    start = 1;
                    flags &= ~AFTER_OUTPUT;
                }
                if (i != 0) f &= ~AFTER_OUTPUT;
                const iold = ipp.*;
                const oold = opp.*;
                const res = te.tc.convert(src, ipp, dst, opp, f);
                te.last_result = res;
                if (iold != ipp.* or oold != opp.*) again = true;
                switch (res) {
                    .invalid_byte_sequence, .incomplete_input, .undefined_conversion, .after_output => return i,
                    .destination_buffer_full, .source_buffer_empty => {},
                    .finished => ec.num_finished = i + 1,
                }
            }
        }
        return null;
    }

    fn transConv(ec: *Econv, input: []const u8, in_pos: *usize, output: []u8, out_pos: *usize, flags: u32, result_position: *?usize) Result {
        const items = ec.elems.items;
        const n = items.len;
        if (items[0].last_result == .after_output) items[0].last_result = .source_buffer_empty;

        var sweep_start: usize = 0;
        found: {
            var i = n;
            while (i > 0) {
                i -= 1;
                switch (items[i].last_result) {
                    .invalid_byte_sequence, .incomplete_input, .undefined_conversion, .after_output, .finished => {
                        sweep_start = i + 1;
                        break :found;
                    },
                    .destination_buffer_full, .source_buffer_empty => {},
                }
            }
            if (items[n - 1].last_result == .destination_buffer_full and flags & AFTER_OUTPUT != 0) {
                var empty_pos: usize = 0;
                const res = ec.transConv(&.{}, &empty_pos, output, out_pos, (flags & ~AFTER_OUTPUT) | PARTIAL_INPUT, result_position);
                return if (res == .source_buffer_empty) .after_output else res;
            }
            sweep_start = 0;
        }

        while (ec.transSweep(input, in_pos, output, out_pos, flags, sweep_start)) |needreport| {
            if (needreport == n - 1) break;
            sweep_start = needreport + 1;
        }

        var i = n;
        while (i > 0) {
            i -= 1;
            const res = items[i].last_result;
            if (res != .source_buffer_empty) {
                switch (res) {
                    .invalid_byte_sequence, .incomplete_input, .undefined_conversion, .after_output => items[i].last_result = .source_buffer_empty,
                    else => {},
                }
                result_position.* = i;
                return res;
            }
        }
        result_position.* = null;
        return .source_buffer_empty;
    }

    fn convert0(ec: *Econv, input: []const u8, in_pos: *usize, output: []u8, out_pos: *usize, flags0: u32) Result {
        var flags = flags0;
        ec.last_error = .{};
        var result_position: ?usize = null;
        const res: Result = res: {
            if (ec.elems.items.len == 0) {
                if (ec.in.buf.len != 0 and ec.in.start != ec.in.end) {
                    const pending = ec.in.end - ec.in.start;
                    if (output.len - out_pos.* < pending) {
                        const len = output.len - out_pos.*;
                        @memcpy(output[out_pos.*..][0..len], ec.in.buf[ec.in.start..][0..len]);
                        out_pos.* = output.len;
                        ec.in.start += len;
                        break :res .destination_buffer_full;
                    }
                    @memcpy(output[out_pos.*..][0..pending], ec.in.buf[ec.in.start..ec.in.end]);
                    out_pos.* += pending;
                    ec.in.start = 0;
                    ec.in.end = 0;
                    if (flags & AFTER_OUTPUT != 0) break :res .after_output;
                }
                const len = @min(output.len - out_pos.*, input.len - in_pos.*);
                if (len > 0 and flags & AFTER_OUTPUT != 0) {
                    output[out_pos.*] = input[in_pos.*];
                    out_pos.* += 1;
                    in_pos.* += 1;
                    break :res .after_output;
                }
                @memcpy(output[out_pos.*..][0..len], input[in_pos.*..][0..len]);
                out_pos.* += len;
                in_pos.* += len;
                if (in_pos.* != input.len) break :res .destination_buffer_full;
                if (flags & PARTIAL_INPUT != 0) break :res .source_buffer_empty;
                break :res .finished;
            }

            var has_output = false;
            const last = &ec.elems.items[ec.elems.items.len - 1];
            if (last.out.start != last.out.end) {
                const pending = last.out.end - last.out.start;
                if (output.len - out_pos.* < pending) {
                    const len = output.len - out_pos.*;
                    @memcpy(output[out_pos.*..][0..len], last.out.buf[last.out.start..][0..len]);
                    out_pos.* = output.len;
                    last.out.start += len;
                    break :res .destination_buffer_full;
                }
                @memcpy(output[out_pos.*..][0..pending], last.out.buf[last.out.start..last.out.end]);
                out_pos.* += pending;
                last.out.start = 0;
                last.out.end = 0;
                has_output = true;
            }

            if (ec.in.buf.len != 0 and ec.in.start != ec.in.end) {
                const r = ec.transConv(ec.in.buf[0..ec.in.end], &ec.in.start, output, out_pos, (flags & ~AFTER_OUTPUT) | PARTIAL_INPUT, &result_position);
                if (r != .source_buffer_empty) break :res r;
            }

            if (has_output and flags & AFTER_OUTPUT != 0 and in_pos.* != input.len) {
                const r = ec.transConv(input[0..in_pos.*], in_pos, output, out_pos, flags, &result_position);
                break :res if (r == .source_buffer_empty) .after_output else r;
            }
            if (flags & AFTER_OUTPUT != 0 or ec.elems.items.len == 1) {
                break :res ec.transConv(input, in_pos, output, out_pos, flags, &result_position);
            }
            flags |= AFTER_OUTPUT;
            while (true) {
                const r = ec.transConv(input, in_pos, output, out_pos, flags, &result_position);
                if (r != .after_output) break :res r;
            }
        };

        ec.last_error.result = res;
        switch (res) {
            .invalid_byte_sequence, .incomplete_input, .undefined_conversion => {
                const tc = ec.elems.items[result_position.?].tc;
                ec.last_error.error_tc = tc;
                ec.last_error.source_encoding = tc.tr.src;
                ec.last_error.destination_encoding = tc.tr.dst;
                ec.last_error.error_bytes = tc.readbuf[0..tc.recognized_len];
                ec.last_error.readagain_len = tc.readagain_len;
            },
            else => {},
        }
        return res;
    }

    /// A null `input` means the input has ended.
    pub fn convert(ec: *Econv, input: ?[]const u8, in_pos: ?*usize, output: ?[]u8, out_pos: ?*usize, flags: u32) error{OutOfMemory}!Result {
        ec.started = true;
        var empty_in: usize = 0;
        var empty_out: usize = 0;
        const src = input orelse &.{};
        const ipp = in_pos orelse &empty_in;
        const dst: []u8 = output orelse &.{};
        const opp = out_pos orelse &empty_out;
        while (true) {
            const ret = ec.convert0(src, ipp, dst, opp, flags);
            if (ret == .invalid_byte_sequence or ret == .incomplete_input) {
                if (ec.flags & INVALID_MASK == INVALID_REPLACE) {
                    if (try ec.outputReplacementCharacter()) continue;
                }
            }
            if (ret == .undefined_conversion) {
                switch (ec.flags & UNDEF_MASK) {
                    UNDEF_REPLACE => if (try ec.outputReplacementCharacter()) continue,
                    UNDEF_HEX_CHARREF => if (try ec.outputHexCharref()) continue,
                    else => {},
                }
            }
            return ret;
        }
    }

    pub fn encodingToInsertOutput(ec: *const Econv) []const u8 {
        const tc = ec.last_tc orelse return "";
        return if (tc.tr.compat == .encoder) tc.tr.src else tc.tr.dst;
    }

    /// False when `str` can't be converted to the chain's insert encoding.
    pub fn insertOutput(ec: *Econv, str: []const u8, str_encoding: []const u8) error{OutOfMemory}!bool {
        const insert_encoding = ec.encodingToInsertOutput();
        ec.started = true;
        if (str.len == 0) return true;

        var converted: ?[]u8 = null;
        defer if (converted) |c| ec.mem.free(c);
        const insert_str: []const u8 = if (std.ascii.eqlIgnoreCase(insert_encoding, str_encoding))
            str
        else blk: {
            converted = try allocateConvertedString(ec.mem, ec.ctx, str_encoding, insert_encoding, str) orelse return false;
            break :blk converted.?;
        };

        var need = insert_str.len;
        var tc: ?*Transcoding = null;
        const n = ec.elems.items.len;
        const buf: *Buf = blk: {
            if (n == 0) break :blk &ec.in;
            const last = ec.elems.items[n - 1].tc;
            if (last.tr.compat == .encoder) {
                tc = last;
                need += last.readagain_len;
                break :blk if (n == 1) &ec.in else &ec.elems.items[n - 2].out;
            }
            tc = last;
            break :blk &ec.elems.items[n - 1].out;
        };

        if (buf.buf.len == 0) {
            buf.buf = try ec.mem.alloc(u8, need);
            buf.start = 0;
            buf.end = 0;
        } else if (buf.buf.len - buf.end < need) {
            const len = buf.end - buf.start;
            std.mem.copyForwards(u8, buf.buf[0..len], buf.buf[buf.start..buf.end]);
            buf.start = 0;
            buf.end = len;
            if (buf.buf.len - buf.end < need) {
                buf.buf = try ec.mem.realloc(buf.buf, buf.end + need);
            }
        }

        @memcpy(buf.buf[buf.end..][0..insert_str.len], insert_str);
        buf.end += insert_str.len;
        if (tc) |t| {
            if (t.tr.compat == .encoder) {
                @memcpy(buf.buf[buf.end..][0..t.readagain_len], t.readbuf[t.recognized_len..][0..t.readagain_len]);
                buf.end += t.readagain_len;
                t.readagain_len = 0;
            }
        }
        return true;
    }

    fn makeReplacement(ec: *Econv) void {
        if (ec.replacement != null) return;
        const ins_enc = ec.encodingToInsertOutput();
        if (ins_enc.len != 0) {
            if (std.ascii.eqlIgnoreCase(ins_enc, "UTF-8")) {
                ec.replacement = "\xEF\xBF\xBD";
                ec.replacement_enc = "UTF-8";
            } else {
                ec.replacement = "?";
                ec.replacement_enc = "US-ASCII";
            }
        } else {
            ec.replacement = "?";
            ec.replacement_enc = "";
        }
        ec.replacement_allocated = false;
    }

    pub fn setReplacement(ec: *Econv, str: []const u8, encname: []const u8) !bool {
        const encname2 = ec.encodingToInsertOutput();
        var copy: []u8 = undefined;
        var enc: []const u8 = undefined;
        if (encname2.len == 0 or std.ascii.eqlIgnoreCase(encname, encname2)) {
            copy = try ec.mem.dupe(u8, str);
            enc = encname;
        } else {
            copy = try allocateConvertedString(ec.mem, ec.ctx, encname, encname2, str) orelse return false;
            enc = encname2;
        }
        if (ec.replacement_allocated) ec.mem.free(ec.replacement.?);
        ec.replacement = copy;
        ec.replacement_enc = enc;
        ec.replacement_allocated = true;
        return true;
    }

    pub fn replacementString(ec: *Econv) []const u8 {
        ec.makeReplacement();
        return ec.replacement.?;
    }

    fn outputReplacementCharacter(ec: *Econv) error{OutOfMemory}!bool {
        ec.makeReplacement();
        return ec.insertOutput(ec.replacement.?, ec.replacement_enc);
    }

    fn outputHexCharref(ec: *Econv) error{OutOfMemory}!bool {
        var converted: ?[]u8 = null;
        defer if (converted) |c| ec.mem.free(c);
        const utf: []const u8 = if (std.ascii.eqlIgnoreCase(ec.last_error.source_encoding, "UTF-32BE"))
            ec.last_error.error_bytes
        else blk: {
            converted = try allocateConvertedString(ec.mem, ec.ctx, ec.last_error.source_encoding, "UTF-32BE", ec.last_error.error_bytes) orelse return false;
            break :blk converted.?;
        };
        if (utf.len % 4 != 0) return false;
        var p: usize = 0;
        while (p + 4 <= utf.len) : (p += 4) {
            const u = std.mem.readInt(u32, utf[p..][0..4], .big);
            var buf: [16]u8 = undefined;
            const ref = std.fmt.bufPrint(&buf, "&#x{X};", .{u}) catch unreachable;
            if (!try ec.insertOutput(ref, "US-ASCII")) return false;
        }
        return true;
    }

    pub fn putbackable(ec: *const Econv) usize {
        if (ec.elems.items.len == 0) return 0;
        return ec.elems.items[0].tc.readagain_len;
    }

    pub fn putback(ec: *Econv, p: []u8) void {
        if (ec.elems.items.len == 0 or p.len == 0) return;
        const tc = ec.elems.items[0].tc;
        @memcpy(p, tc.readbuf[tc.recognized_len + tc.readagain_len - p.len ..][0..p.len]);
        tc.readagain_len -= p.len;
    }
};

/// Null if any byte fails to convert.
pub fn allocateConvertedString(mem: std.mem.Allocator, ctx: *Context, sname: []const u8, dname: []const u8, str: []const u8) error{OutOfMemory}!?[]u8 {
    const ec = try Econv.open(mem, ctx, sname, dname, 0) orelse return null;
    defer ec.close();
    var out = try mem.alloc(u8, @max(str.len, 1));
    errdefer mem.free(out);
    var in_pos: usize = 0;
    var out_pos: usize = 0;
    var res = try ec.convert(str, &in_pos, out, &out_pos, 0);
    while (res == .destination_buffer_full) {
        out = try mem.realloc(out, out.len * 2);
        res = try ec.convert(str, &in_pos, out, &out_pos, 0);
    }
    if (res != .finished) {
        mem.free(out);
        return null;
    }
    return try mem.realloc(out, out_pos);
}

pub fn decoratorNames(ecflags: u32, out: *[8][]const u8) ?usize {
    switch (ecflags & NEWLINE_DECORATOR_MASK) {
        UNIVERSAL_NEWLINE_DECORATOR, CRLF_NEWLINE_DECORATOR, CR_NEWLINE_DECORATOR, LF_NEWLINE_DECORATOR, 0 => {},
        else => return null,
    }
    if (ecflags & XML_TEXT_DECORATOR != 0 and ecflags & XML_ATTR_CONTENT_DECORATOR != 0) return null;
    var n: usize = 0;
    if (ecflags & XML_TEXT_DECORATOR != 0) {
        out[n] = "xml_text_escape";
        n += 1;
    }
    if (ecflags & XML_ATTR_CONTENT_DECORATOR != 0) {
        out[n] = "xml_attr_content_escape";
        n += 1;
    }
    if (ecflags & XML_ATTR_QUOTE_DECORATOR != 0) {
        out[n] = "xml_attr_quote";
        n += 1;
    }
    if (ecflags & CRLF_NEWLINE_DECORATOR != 0) {
        out[n] = "crlf_newline";
        n += 1;
    }
    if (ecflags & CR_NEWLINE_DECORATOR != 0) {
        out[n] = "cr_newline";
        n += 1;
    }
    if (ecflags & LF_NEWLINE_DECORATOR != 0) {
        out[n] = "lf_newline";
        n += 1;
    }
    if (ecflags & UNIVERSAL_NEWLINE_DECORATOR != 0) {
        out[n] = "universal_newline";
        n += 1;
    }
    return n;
}

pub fn description(out: *std.ArrayList(u8), mem: std.mem.Allocator, sname: []const u8, dname: []const u8, ecflags: u32) !void {
    var has = false;
    if (sname.len != 0 or dname.len != 0) {
        if (sname.len == 0) {
            try out.appendSlice(mem, dname);
        } else if (dname.len == 0) {
            try out.appendSlice(mem, sname);
        } else {
            try out.print(mem, "{s} to {s}", .{ sname, dname });
        }
        has = true;
    }
    if (ecflags & (NEWLINE_DECORATOR_MASK | XML_TEXT_DECORATOR | XML_ATTR_CONTENT_DECORATOR | XML_ATTR_QUOTE_DECORATOR) != 0) {
        if (has) try out.appendSlice(mem, " with ");
        var pre: []const u8 = "";
        const names = [_]struct { u32, []const u8 }{
            .{ UNIVERSAL_NEWLINE_DECORATOR, "universal_newline" },
            .{ CRLF_NEWLINE_DECORATOR, "crlf_newline" },
            .{ CR_NEWLINE_DECORATOR, "cr_newline" },
            .{ LF_NEWLINE_DECORATOR, "lf_newline" },
            .{ XML_TEXT_DECORATOR, "xml_text" },
            .{ XML_ATTR_CONTENT_DECORATOR, "xml_attr_content" },
            .{ XML_ATTR_QUOTE_DECORATOR, "xml_attr_quote" },
        };
        for (names) |nm| {
            if (ecflags & nm[0] != 0) {
                try out.appendSlice(mem, pre);
                try out.appendSlice(mem, nm[1]);
                pre = ",";
            }
        }
        has = true;
    }
    if (!has) try out.appendSlice(mem, "no-conversion");
}

const testing = std.testing;

fn convertAll(sname: []const u8, dname: []const u8, ecflags: u32, src: []const u8) !struct { Result, []u8 } {
    var ctx: Context = .{};
    defer ctx.deinit(testing.allocator);
    const ec = (try Econv.open(testing.allocator, &ctx, sname, dname, ecflags)).?;
    defer ec.close();
    var out: [256]u8 = undefined;
    var in_pos: usize = 0;
    var out_pos: usize = 0;
    const res = try ec.convert(src, &in_pos, &out, &out_pos, 0);
    return .{ res, try testing.allocator.dupe(u8, out[0..out_pos]) };
}

test "decodes Windows-31J and encodes it back through the inverse" {
    const res, const utf8 = try convertAll("Windows-31J", "UTF-8", 0, "a\x82\xa0\x88\x9f");
    defer testing.allocator.free(utf8);
    try testing.expectEqual(Result.finished, res);
    try testing.expectEqualStrings("a\u{3042}\u{4E9C}", utf8);

    const res2, const sjis = try convertAll("UTF-8", "Windows-31J", 0, utf8);
    defer testing.allocator.free(sjis);
    try testing.expectEqual(Result.finished, res2);
    try testing.expectEqualStrings("a\x82\xa0\x88\x9f", sjis);
}

test "finds a path through UTF-8 and reports where an undefined character stopped it" {
    const res, const out = try convertAll("EUC-JP", "ISO-8859-1", 0, "a\xa4\xa2");
    defer testing.allocator.free(out);
    try testing.expectEqual(Result.undefined_conversion, res);
    try testing.expectEqualStrings("a", out);
}

test "replaces invalid bytes when asked" {
    const res, const out = try convertAll("Shift_JIS", "UTF-8", INVALID_REPLACE, "\x81\x20x");
    defer testing.allocator.free(out);
    try testing.expectEqual(Result.finished, res);
    try testing.expectEqualStrings("\u{FFFD} x", out);
}

test "converts GB18030 four-byte codes both ways" {
    const res, const out = try convertAll("GB18030", "UTF-8", 0, "\x81\x30\x81\x30\x90\x30\x81\x30");
    defer testing.allocator.free(out);
    try testing.expectEqual(Result.finished, res);
    try testing.expectEqualStrings("\u{80}\u{10000}", out);
    const res2, const back = try convertAll("UTF-8", "GB18030", 0, out);
    defer testing.allocator.free(back);
    try testing.expectEqual(Result.finished, res2);
    try testing.expectEqualStrings("\x81\x30\x81\x30\x90\x30\x81\x30", back);
}

test "adds a BOM for UTF-16 and normalizes newlines with a decorator" {
    const res, const out = try convertAll("UTF-8", "UTF-16", 0, "a");
    defer testing.allocator.free(out);
    try testing.expectEqual(Result.finished, res);
    try testing.expectEqualStrings("\xFE\xFF\x00a", out);
    const res2, const nl = try convertAll("", "", UNIVERSAL_NEWLINE_DECORATOR, "a\r\nb\rc");
    defer testing.allocator.free(nl);
    try testing.expectEqual(Result.finished, res2);
    try testing.expectEqualStrings("a\nb\nc", nl);
}
