const std = @import("std");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RString = @import("string.zig").RString;
const RArray = @import("array.zig").RArray;
const RNumeric = @import("numeric.zig").RNumeric;
const RBignum = @import("bignum.zig").RBignum;
const RData = @import("data.zig").RData;
const DataType = @import("data.zig").DataType;
const RClass = @import("class.zig").RClass;
const flate = std.compress.flate;
const Adler32 = std.hash.Adler32;
const Crc32 = std.hash.Crc32;

const MAX_WBITS: i32 = 15;
const MAX_MEM_LEVEL: i32 = 9;
const Z_FIXED: i32 = 4;

const Flush = enum(i32) {
    no_flush = 0,
    partial_flush = 1,
    sync_flush = 2,
    full_flush = 3,
    finish = 4,

    fn fromInt(n: i32) ?Flush {
        return switch (n) {
            0 => .no_flush,
            1 => .partial_flush,
            2 => .sync_flush,
            3 => .full_flush,
            4 => .finish,
            else => null,
        };
    }
};

const Strategy = enum(i32) {
    default = 0,
    filtered = 1,
    huffman_only = 2,
    rle = 3,
    fixed = 4,
};

const StreamDataType = enum(i32) {
    binary = 0,
    text = 1,
    unknown = 2,

    fn guess(bytes: []const u8) StreamDataType {
        for (bytes) |b| {
            if (b < 7 or (b >= 14 and b < 32)) return .binary;
        }
        return if (bytes.len > 0) .text else .unknown;
    }
};

const Container = enum {
    zlib,
    gzip,
    raw,
    auto,

    fn fromDeflateWbits(wbits: i32) ?Container {
        return switch (wbits) {
            8...15 => .zlib,
            -15...-8 => .raw,
            24...31 => .gzip,
            else => null,
        };
    }

    fn fromInflateWbits(wbits: i32) ?Container {
        return switch (wbits) {
            0, 8...15 => .zlib,
            -15...-8 => .raw,
            24...31 => .gzip,
            40...47 => .auto,
            else => null,
        };
    }
};

fn valueToU32Checksum(rt: *Runtime, v: Value) Error!u32 {
    if (v.isFixnum()) return @truncate(@as(u64, @bitCast(v.toInt())));
    if (v.isBignum()) {
        const b = v.cast(RBignum);
        const ds = b.digits();
        if (ds.len > 1) {
            return rt.raiseWith(rt.eRangeError, "bignum too big to convert into 'unsigned long'");
        }
        const word = if (ds.len == 1) ds[0] else 0;
        return @truncate(if (b.isNegative()) 0 -% word else word);
    }
    return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(v)});
}

fn adler32Update(adler: u32, data: []const u8) u32 {
    const base: u32 = 65521;
    if (data.len == 0) return adler;
    var s1: u32 = adler & 0xffff;
    var s2: u32 = (adler >> 16) & 0xffff;
    if (s1 >= base or s2 >= base) {
        s1 %= base;
        s2 %= base;
    }
    return Adler32.permute((s2 << 16) | s1, data);
}

fn crc32Update(crc: u32, data: []const u8) u32 {
    if (data.len == 0) return crc;
    var h: Crc32 = .{ .crc = ~crc };
    h.update(data);
    return h.final();
}

pub fn primAdler32(rt: *Runtime, str_arg: Value, sum_arg: Value) Error!Value {
    const init_sum: u32 = if (!sum_arg.isNil()) try valueToU32Checksum(rt, sum_arg) else 1;
    if (str_arg.isNil()) return RNumeric.boxInt(rt, init_sum);
    if (!str_arg.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(str_arg)});
    }
    return RNumeric.boxInt(rt, adler32Update(init_sum, str_arg.cast(RString).slice()));
}

pub fn primCrc32(rt: *Runtime, str_arg: Value, sum_arg: Value) Error!Value {
    const init_sum: u32 = if (!sum_arg.isNil()) try valueToU32Checksum(rt, sum_arg) else 0;
    if (str_arg.isNil()) return RNumeric.boxInt(rt, init_sum);
    if (!str_arg.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(str_arg)});
    }
    return RNumeric.boxInt(rt, crc32Update(init_sum, str_arg.cast(RString).slice()));
}

pub fn primCrcTable(rt: *Runtime) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const ary = scope.hold(RArray, try RArray.init(rt, 256, rt.cArray));
    for (0..256) |i| {
        var c: u32 = @intCast(i);
        for (0..8) |_| {
            c = if (c & 1 != 0) 0xedb88320 ^ (c >> 1) else c >> 1;
        }
        const val = try RNumeric.boxInt(rt, c);
        ary.ptr().pushPresized(rt.heap, val);
    }
    return ary.get();
}

fn raiseZlibError(rt: *Runtime, class_name: []const u8, msg: []const u8) Error {
    const zruby_id = try rt.intern("ZRuby");
    const zlib_id = try rt.intern("Zlib");
    const m_zlib = blk: {
        if (rt.cObject.cast(RClass).constGet(zruby_id)) |m_zruby| {
            if (m_zruby.cast(RClass).constGet(zlib_id)) |mz| break :blk mz;
        }
        break :blk rt.cObject.cast(RClass).constGet(zlib_id) orelse
            return rt.raiseWith(rt.eStandardError, msg);
    };
    const err_id = try rt.intern(class_name);
    const err_cls = m_zlib.cast(RClass).constGet(err_id) orelse
        return rt.raiseWith(rt.eStandardError, msg);
    return rt.raiseWith(err_cls, msg);
}

fn discardPrefix(buf: *std.ArrayList(u8), n: usize) void {
    if (n == 0) return;
    if (n >= buf.items.len) {
        buf.clearRetainingCapacity();
    } else {
        const rem = buf.items.len - n;
        std.mem.copyForwards(u8, buf.items[0..rem], buf.items[n..]);
        buf.items.len = rem;
    }
}

const Deflate = struct {
    const State = union(enum) {
        uninit,
        comp: flate.Compress,
        raw: flate.Compress.Raw,
        huff: flate.Compress.Huffman,
    };

    mem: std.mem.Allocator,
    ready: bool = false,
    finished: bool = false,
    in_stream: bool = false,
    header_written: bool = false,
    level: i32 = -1,
    wbits: i32 = MAX_WBITS,
    mem_level: i32 = 8,
    strategy: i32 = @intFromEnum(Strategy.default),
    container: Container = .zlib,
    adler: u32 = 1,
    crc: u32 = 0,
    total_in: u64 = 0,
    total_out: u64 = 0,
    avail_out_cap: u32 = 0,
    data_type: StreamDataType = .unknown,
    dict_adler: ?u32 = null,
    dict_bytes: std.ArrayList(u8) = .empty,
    input_buf: std.ArrayList(u8) = .empty,
    out_buf: std.ArrayList(u8) = .empty,
    unprocessed_in: std.ArrayList(u8) = .empty,
    window_buf: []u8 = &.{},
    state: State = .uninit,

    const rdata_type: DataType = .{
        .name = "zlib/deflate",
        .free = free,
        .size = size,
    };

    fn free(data: *anyopaque) callconv(.c) void {
        const self: *Deflate = @ptrCast(@alignCast(data));
        self.deinitBuffers();
        self.mem.destroy(self);
    }

    fn size(_: *const anyopaque) callconv(.c) usize {
        return @sizeOf(Deflate);
    }

    fn unwrap(rt: *Runtime, obj: Value, check_ready: bool) Error!*Deflate {
        const ptr = RData.unwrap(obj, &rdata_type) orelse
            return raiseZlibError(rt, "Error", "stream is not ready");
        const self: *Deflate = @ptrCast(@alignCast(ptr));
        if (check_ready and !self.ready) {
            return raiseZlibError(rt, "Error", "stream is not ready");
        }
        return self;
    }

    fn deinitBuffers(self: *Deflate) void {
        self.dict_bytes.deinit(self.mem);
        self.dict_bytes = .empty;
        self.input_buf.deinit(self.mem);
        self.input_buf = .empty;
        self.out_buf.deinit(self.mem);
        self.out_buf = .empty;
        self.unprocessed_in.deinit(self.mem);
        self.unprocessed_in = .empty;
        if (self.window_buf.len != 0) {
            self.mem.free(self.window_buf);
            self.window_buf = &.{};
        }
    }

    fn reset(self: *Deflate) void {
        self.finished = false;
        self.in_stream = false;
        self.header_written = false;
        self.adler = 1;
        self.crc = 0;
        self.total_in = 0;
        self.total_out = 0;
        self.avail_out_cap = 0;
        self.data_type = .unknown;
        self.dict_adler = null;
        self.dict_bytes.clearRetainingCapacity();
        self.input_buf.clearRetainingCapacity();
        self.out_buf.clearRetainingCapacity();
        self.unprocessed_in.clearRetainingCapacity();
        self.state = .uninit;
    }

    fn end(self: *Deflate) void {
        self.ready = false;
        self.deinitBuffers();
        self.state = .uninit;
    }

    fn optionsForLevel(level: i32) flate.Compress.Options {
        return switch (level) {
            1 => .level_1,
            2 => .level_2,
            3 => .level_3,
            4 => .level_4,
            5 => .level_5,
            6, -1 => .level_6,
            7 => .level_7,
            8 => .level_8,
            9 => .level_9,
            else => .default,
        };
    }

    fn zlibHeader(self: *const Deflate) [6]u8 {
        const cmf: u8 = 0x78;
        const flevel: u8 = switch (self.level) {
            0, 1 => 0,
            2...5 => 1,
            9 => 3,
            else => 2,
        };
        const fdict: u8 = if (self.dict_adler != null) 1 else 0;
        var flg: u8 = (flevel << 6) | (fdict << 5);
        const rem: u16 = ((@as(u16, cmf) << 8) | flg) % 31;
        if (rem != 0) flg += @intCast(31 - rem);
        var out: [6]u8 = .{ cmf, flg, 0, 0, 0, 0 };
        if (self.dict_adler) |da| {
            std.mem.writeInt(u32, out[2..6], da, .big);
        }
        return out;
    }

    fn preloadDictionary(c: *flate.Compress, dict: []const u8) void {
        const window = if (dict.len > flate.history_len) dict[dict.len - flate.history_len ..] else dict;
        @memcpy(c.writer.buffer[0..window.len], window);
        c.writer.end = window.len;
        c.history_len = @intCast(window.len);
        if (window.len >= 3) {
            var i: usize = 0;
            while (i + 2 < window.len) : (i += 1) {
                const seq: u32 = (@as(u32, window[i]) << 16) | (@as(u32, window[i + 1]) << 8) | window[i + 2];
                const h: u16 = @intCast((seq *% 0x9E3779B1) >> (32 - 15));
                c.lookup.chain_pos +%= 1;
                const prev = c.lookup.head[h];
                c.lookup.chain[c.lookup.chain_pos] = @bitCast((c.lookup.chain_pos -% prev.value) |
                    (prev.int() & (@as(u16, 1) << 15)));
                c.lookup.head[h] = .{ .value = c.lookup.chain_pos, .is_null = false };
            }
        }
    }

    fn ensureEncoder(self: *Deflate) !void {
        if (self.window_buf.len == 0) {
            self.window_buf = try self.mem.alloc(u8, flate.max_window_len * 2);
        }
        if (!self.header_written) {
            switch (self.container) {
                .zlib => {
                    const hdr = self.zlibHeader();
                    const len: usize = if (self.dict_adler != null) 6 else 2;
                    try self.out_buf.appendSlice(self.mem, hdr[0..len]);
                    self.total_out += len;
                },
                .gzip => {
                    const xfl: u8 = if (self.level == 1) 4 else if (self.level == 9) 2 else 0;
                    const hdr = [10]u8{ 0x1f, 0x8b, 0x08, 0x00, 0, 0, 0, 0, xfl, 0x03 };
                    try self.out_buf.appendSlice(self.mem, &hdr);
                    self.total_out += 10;
                },
                .raw, .auto => {},
            }
            self.header_written = true;
        }
        if (self.state != .uninit) return;

        var dummy_buf: [16]u8 = undefined;
        var dummy_w: std.Io.Writer = .fixed(&dummy_buf);

        if (self.level == 0) {
            self.state = .{ .raw = try flate.Compress.Raw.init(&dummy_w, self.window_buf, .raw) };
        } else if (self.strategy == @intFromEnum(Strategy.huffman_only)) {
            self.state = .{ .huff = try flate.Compress.Huffman.init(&dummy_w, self.window_buf, .raw) };
        } else {
            self.state = .{ .comp = try flate.Compress.init(&dummy_w, self.window_buf, .raw, optionsForLevel(self.level)) };
            if (self.dict_bytes.items.len > 0) {
                preloadDictionary(&self.state.comp, self.dict_bytes.items);
            }
        }
    }

    fn writeFooter(self: *Deflate) !void {
        switch (self.container) {
            .zlib => {
                var f: [4]u8 = undefined;
                std.mem.writeInt(u32, &f, self.adler, .big);
                try self.out_buf.appendSlice(self.mem, &f);
                self.total_out += 4;
            },
            .gzip => {
                var f: [8]u8 = undefined;
                std.mem.writeInt(u32, f[0..4], self.crc, .little);
                std.mem.writeInt(u32, f[4..8], @truncate(self.total_in), .little);
                try self.out_buf.appendSlice(self.mem, &f);
                self.total_out += 8;
            },
            .raw, .auto => {},
        }
    }

    fn recordInput(self: *Deflate, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        self.adler = adler32Update(self.adler, bytes);
        self.crc = crc32Update(self.crc, bytes);
        self.total_in += bytes.len;
        if (self.data_type == .unknown) self.data_type = .guess(bytes);
        try self.input_buf.appendSlice(self.mem, bytes);
    }

    fn process(self: *Deflate, src: []const u8, flush: Flush) !void {
        if (self.unprocessed_in.items.len > 0) {
            try self.recordInput(self.unprocessed_in.items);
            self.unprocessed_in.clearRetainingCapacity();
        }
        try self.recordInput(src);

        const data = self.input_buf.items;
        if (flush == .no_flush and data.len < 16384 and self.state == .uninit) {
            self.in_stream = true;
            return;
        }

        try self.ensureEncoder();
        var out_alloc = std.Io.Writer.Allocating.fromArrayList(self.mem, &self.out_buf);
        defer self.out_buf = out_alloc.toArrayList();
        try out_alloc.ensureUnusedCapacity(32);

        const before_out = out_alloc.writer.end;
        const w: *std.Io.Writer = switch (self.state) {
            .comp => |*c| blk: {
                c.bit_writer.output = &out_alloc.writer;
                break :blk &c.writer;
            },
            .raw => |*r| blk: {
                r.output = &out_alloc.writer;
                break :blk &r.writer;
            },
            .huff => |*h| blk: {
                h.bit_writer.output = &out_alloc.writer;
                break :blk &h.writer;
            },
            .uninit => unreachable,
        };

        if (data.len > 0) try w.writeAll(data);
        self.input_buf.clearRetainingCapacity();

        switch (flush) {
            .finish => {
                switch (self.state) {
                    .comp => |*c| try c.finish(),
                    .raw => |*r| try r.finish(),
                    .huff => |*h| try h.finish(),
                    .uninit => unreachable,
                }
                self.total_out += out_alloc.writer.end - before_out;
                self.out_buf = out_alloc.toArrayList();
                try self.writeFooter();
                out_alloc = std.Io.Writer.Allocating.fromArrayList(self.mem, &self.out_buf);
                self.finished = true;
                self.in_stream = false;
                self.state = .uninit;
            },
            .sync_flush, .full_flush, .partial_flush => {
                try w.flush();
                self.total_out += out_alloc.writer.end - before_out;
                self.in_stream = true;
                if (flush == .full_flush and self.state == .comp) {
                    self.state.comp.lookup.head = @splat(.{ .value = std.math.maxInt(u15), .is_null = true });
                    self.state.comp.history_len = 0;
                    self.state.comp.writer.end = 0;
                }
            },
            .no_flush => {
                self.total_out += out_alloc.writer.end - before_out;
                self.in_stream = true;
            },
        }
    }
};

pub fn primDeflateAlloc(rt: *Runtime, class: Value) Error!Value {
    const p = try rt.mem.create(Deflate);
    p.* = .{ .mem = rt.mem };
    errdefer rt.mem.destroy(p);
    return RData.init(rt, class, &Deflate.rdata_type, p);
}

pub fn primDeflateInit(rt: *Runtime, self: Value, level_v: Value, wbits_v: Value, memlevel_v: Value, strategy_v: Value) Error!Value {
    const level: i32 = @intCast(level_v.toInt());
    const wbits: i32 = @intCast(wbits_v.toInt());
    const memlevel: i32 = @intCast(memlevel_v.toInt());
    const strategy: i32 = @intCast(strategy_v.toInt());

    if (level < -1 or level > 9) return raiseZlibError(rt, "StreamError", "stream error");
    if (memlevel < 1 or memlevel > MAX_MEM_LEVEL) return raiseZlibError(rt, "StreamError", "stream error");
    if (strategy < 0 or strategy > Z_FIXED) return raiseZlibError(rt, "StreamError", "stream error");
    const container = Container.fromDeflateWbits(wbits) orelse return raiseZlibError(rt, "StreamError", "stream error");

    const p = try Deflate.unwrap(rt, self, false);
    p.deinitBuffers();
    p.* = .{
        .mem = rt.mem,
        .ready = true,
        .level = level,
        .wbits = wbits,
        .mem_level = memlevel,
        .strategy = strategy,
        .container = container,
    };
    return self;
}

pub fn primDeflateCopy(rt: *Runtime, self: Value, orig: Value) Error!Value {
    const dst = try Deflate.unwrap(rt, self, false);
    const src = try Deflate.unwrap(rt, orig, true);
    if (dst == src) return self;

    dst.deinitBuffers();
    dst.* = .{
        .mem = rt.mem,
        .ready = src.ready,
        .finished = src.finished,
        .in_stream = src.in_stream,
        .header_written = src.header_written,
        .level = src.level,
        .wbits = src.wbits,
        .mem_level = src.mem_level,
        .strategy = src.strategy,
        .container = src.container,
        .adler = src.adler,
        .crc = src.crc,
        .total_in = src.total_in,
        .total_out = src.total_out,
        .avail_out_cap = src.avail_out_cap,
        .data_type = src.data_type,
        .dict_adler = src.dict_adler,
    };
    try dst.dict_bytes.appendSlice(rt.mem, src.dict_bytes.items);
    try dst.input_buf.appendSlice(rt.mem, src.input_buf.items);
    try dst.out_buf.appendSlice(rt.mem, src.out_buf.items);
    try dst.unprocessed_in.appendSlice(rt.mem, src.unprocessed_in.items);
    return self;
}

pub fn primDeflateRun(rt: *Runtime, self: Value, src_v: Value, flush_v: Value) Error!Value {
    const p = try Deflate.unwrap(rt, self, true);
    const flush = Flush.fromInt(@intCast(flush_v.toInt())) orelse
        return raiseZlibError(rt, "StreamError", "stream error");
    if (p.finished) {
        if (!src_v.isNil()) {
            const s = src_v.cast(RString).slice();
            if (s.len > 0 or flush != .no_flush) {
                return raiseZlibError(rt, "StreamError", "stream error");
            }
        }
        return Value.qnil;
    }

    const src = if (src_v.isNil()) "" else src_v.cast(RString).slice();
    const actual_flush: Flush = if (src_v.isNil()) .finish else flush;
    if (actual_flush != .no_flush or src.len > 0) {
        p.process(src, actual_flush) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
        };
    }
    return Value.qnil;
}

pub fn primDeflateStoreUnprocessed(rt: *Runtime, self: Value, src_v: Value) Error!Value {
    const p = try Deflate.unwrap(rt, self, true);
    if (!src_v.isNil()) {
        const s = src_v.cast(RString).slice();
        if (s.len > 0) try p.unprocessed_in.appendSlice(rt.mem, s);
    }
    return Value.qnil;
}

pub fn primDeflateParams(rt: *Runtime, self: Value, level_v: Value, strategy_v: Value) Error!Value {
    const p = try Deflate.unwrap(rt, self, true);
    const level: i32 = @intCast(level_v.toInt());
    const strategy: i32 = @intCast(strategy_v.toInt());
    if (level < -1 or level > 9 or strategy < 0 or strategy > Z_FIXED) {
        return raiseZlibError(rt, "StreamError", "stream error");
    }
    if (p.input_buf.items.len > 0 or p.state != .uninit) {
        p.process("", .sync_flush) catch return error.OutOfMemory;
        p.state = .uninit;
    }
    p.level = level;
    p.strategy = strategy;
    return Value.qnil;
}

pub fn primDeflateSetDictionary(rt: *Runtime, self: Value, dict_v: Value) Error!Value {
    const p = try Deflate.unwrap(rt, self, true);
    if (p.in_stream or p.header_written or p.total_in > 0 or p.container == .gzip) {
        return raiseZlibError(rt, "StreamError", "stream error");
    }
    const dict = dict_v.cast(RString).slice();
    p.dict_bytes.clearRetainingCapacity();
    try p.dict_bytes.appendSlice(rt.mem, dict);
    if (p.container == .zlib) {
        p.dict_adler = adler32Update(1, dict);
        p.adler = 1;
    }
    return dict_v;
}

const Inflate = struct {
    const Attempt = union(enum) {
        finished: usize,
        need_more: usize,
        corrupt: []const u8,
    };

    const HeaderStep = union(enum) {
        ready,
        need_more,
        need_dict,
        err: []const u8,
    };

    mem: std.mem.Allocator,
    ready: bool = false,
    finished: bool = false,
    in_stream: bool = false,
    header_parsed: bool = false,
    need_dict: bool = false,
    at_sync_point: bool = false,
    wbits: i32 = MAX_WBITS,
    container: Container = .zlib,
    actual_container: Container = .zlib,
    adler: u32 = 1,
    crc: u32 = 0,
    expected_dict_adler: u32 = 0,
    total_in: u64 = 0,
    total_out: u64 = 0,
    avail_out_cap: u32 = 0,
    data_type: StreamDataType = .unknown,
    dict_bytes: std.ArrayList(u8) = .empty,
    input_buf: std.ArrayList(u8) = .empty,
    raw_deflate_buf: std.ArrayList(u8) = .empty,
    raw_consumed: usize = 0,
    out_buf: std.ArrayList(u8) = .empty,

    const rdata_type: DataType = .{
        .name = "zlib/inflate",
        .free = free,
        .size = size,
    };

    fn free(data: *anyopaque) callconv(.c) void {
        const self: *Inflate = @ptrCast(@alignCast(data));
        self.deinitBuffers();
        self.mem.destroy(self);
    }

    fn size(_: *const anyopaque) callconv(.c) usize {
        return @sizeOf(Inflate);
    }

    fn unwrap(rt: *Runtime, obj: Value, check_ready: bool) Error!*Inflate {
        const ptr = RData.unwrap(obj, &rdata_type) orelse
            return raiseZlibError(rt, "Error", "stream is not ready");
        const self: *Inflate = @ptrCast(@alignCast(ptr));
        if (check_ready and !self.ready) {
            return raiseZlibError(rt, "Error", "stream is not ready");
        }
        return self;
    }

    fn deinitBuffers(self: *Inflate) void {
        self.dict_bytes.deinit(self.mem);
        self.dict_bytes = .empty;
        self.input_buf.deinit(self.mem);
        self.input_buf = .empty;
        self.raw_deflate_buf.deinit(self.mem);
        self.raw_deflate_buf = .empty;
        self.out_buf.deinit(self.mem);
        self.out_buf = .empty;
    }

    fn reset(self: *Inflate) void {
        self.finished = false;
        self.in_stream = false;
        self.header_parsed = false;
        self.need_dict = false;
        self.at_sync_point = false;
        self.actual_container = if (self.container == .auto) .zlib else self.container;
        self.adler = 1;
        self.crc = 0;
        self.expected_dict_adler = 0;
        self.total_in = 0;
        self.total_out = 0;
        self.avail_out_cap = 0;
        self.data_type = .unknown;
        self.dict_bytes.clearRetainingCapacity();
        self.input_buf.clearRetainingCapacity();
        self.raw_deflate_buf.clearRetainingCapacity();
        self.raw_consumed = 0;
        self.out_buf.clearRetainingCapacity();
    }

    fn end(self: *Inflate) void {
        self.ready = false;
        self.deinitBuffers();
    }

    fn parseHeader(self: *Inflate) HeaderStep {
        const in = self.input_buf.items;
        const kind: Container = if (self.container == .auto) blk: {
            if (in.len < 2) return .need_more;
            break :blk if (in[0] == 0x1f and in[1] == 0x8b) .gzip else .zlib;
        } else self.container;
        self.actual_container = kind;

        switch (kind) {
            .raw, .auto => {
                self.header_parsed = true;
                return .ready;
            },
            .zlib => {
                if (in.len < 2) return .need_more;
                const cmf = in[0];
                const flg = in[1];
                if ((cmf & 0x0f) != 8 or (cmf >> 4) > 7 or ((@as(u16, cmf) << 8) | flg) % 31 != 0) {
                    return .{ .err = "incorrect header check" };
                }
                if ((flg & 0x20) != 0) {
                    if (in.len < 6) return .need_more;
                    self.expected_dict_adler = std.mem.readInt(u32, in[2..6], .big);
                    self.adler = self.expected_dict_adler;
                    discardPrefix(&self.input_buf, 6);
                    self.total_in += 6;
                    self.header_parsed = true;
                    self.need_dict = true;
                    return .need_dict;
                }
                discardPrefix(&self.input_buf, 2);
                self.total_in += 2;
                self.header_parsed = true;
                self.adler = 1;
                return .ready;
            },
            .gzip => {
                if (in.len < 10) return .need_more;
                if (in[0] != 0x1f or in[1] != 0x8b or in[2] != 8) {
                    return .{ .err = "incorrect header check" };
                }
                const flags = in[3];
                if ((flags & 0xe0) != 0) return .{ .err = "invalid header flags" };
                var pos: usize = 10;
                if ((flags & 0x04) != 0) {
                    if (in.len < pos + 2) return .need_more;
                    const xlen = std.mem.readInt(u16, in[pos..][0..2], .little);
                    pos += 2 + xlen;
                    if (in.len < pos) return .need_more;
                }
                if ((flags & 0x08) != 0) {
                    const zero = std.mem.indexOfScalarPos(u8, in, pos, 0) orelse return .need_more;
                    pos = zero + 1;
                }
                if ((flags & 0x10) != 0) {
                    const zero = std.mem.indexOfScalarPos(u8, in, pos, 0) orelse return .need_more;
                    pos = zero + 1;
                }
                if ((flags & 0x02) != 0) {
                    if (in.len < pos + 2) return .need_more;
                    pos += 2;
                }
                discardPrefix(&self.input_buf, pos);
                self.total_in += pos;
                self.header_parsed = true;
                self.crc = 0;
                return .ready;
            },
        }
    }

    fn decompressRaw(self: *const Inflate, out_list: *std.ArrayList(u8)) !Attempt {
        var r: std.Io.Reader = .fixed(self.raw_deflate_buf.items);
        var d: flate.Decompress = .init(&r, .raw, &.{});

        var window_list: std.ArrayList(u8) = .empty;
        defer window_list.deinit(self.mem);
        const dict = self.dict_bytes.items;
        try window_list.ensureTotalCapacity(self.mem, flate.max_window_len + dict.len + 4096);
        if (dict.len > 0) {
            const win_dict = if (dict.len > flate.history_len) dict[dict.len - flate.history_len ..] else dict;
            try window_list.appendSlice(self.mem, win_dict);
        }
        const dict_prefix_len = window_list.items.len;

        var aw = std.Io.Writer.Allocating.fromArrayList(self.mem, &window_list);
        defer window_list = aw.toArrayList();
        try aw.ensureUnusedCapacity(flate.max_window_len);

        while (true) {
            _ = d.reader.stream(&aw.writer, .unlimited) catch |err| switch (err) {
                error.EndOfStream => break,
                error.WriteFailed => return error.OutOfMemory,
                error.ReadFailed => {
                    try out_list.appendSlice(self.mem, aw.written()[dict_prefix_len..]);
                    const derr = d.err orelse error.EndOfStream;
                    return switch (derr) {
                        error.EndOfStream => .{ .need_more = r.seek },
                        error.InvalidBlockType => .{ .corrupt = "invalid block type" },
                        error.WrongStoredBlockNlen => .{ .corrupt = "invalid stored block lengths" },
                        error.InvalidMatch => .{ .corrupt = "invalid distance too far back" },
                        error.InvalidCode,
                        error.InvalidDynamicBlockHeader,
                        error.OversubscribedHuffmanTree,
                        error.IncompleteHuffmanTree,
                        error.MissingEndOfBlockCode,
                        => .{ .corrupt = "invalid code lengths set" },
                        else => .{ .corrupt = "incorrect data check" },
                    };
                },
            };
        }

        try out_list.appendSlice(self.mem, aw.written()[dict_prefix_len..]);
        return .{ .finished = r.seek };
    }

    fn recordProgress(self: *Inflate, decompressed: []const u8, consumed: usize) !void {
        if (decompressed.len > self.total_out) {
            const new_bytes = decompressed[@intCast(self.total_out)..];
            try self.out_buf.appendSlice(self.mem, new_bytes);
            self.adler = adler32Update(self.adler, new_bytes);
            self.crc = crc32Update(self.crc, new_bytes);
            self.total_out = decompressed.len;
        }
        if (consumed > self.raw_consumed) {
            self.total_in += consumed - self.raw_consumed;
            self.raw_consumed = consumed;
        }
    }

    fn run(self: *Inflate, rt: *Runtime, src_v: Value, is_finish: bool) Error!void {
        if (self.finished) {
            if (self.input_buf.items.len > 0) {
                try self.out_buf.appendSlice(self.mem, self.input_buf.items);
                self.input_buf.clearRetainingCapacity();
            }
            if (!src_v.isNil()) {
                const s = src_v.cast(RString).slice();
                if (s.len > 0) try self.out_buf.appendSlice(self.mem, s);
            }
            return;
        }

        if (!src_v.isNil()) {
            const s = src_v.cast(RString).slice();
            if (s.len > 0) try self.input_buf.appendSlice(self.mem, s);
        }

        if (self.need_dict) return raiseZlibError(rt, "NeedDict", "need dictionary");

        if (!self.header_parsed) {
            switch (self.parseHeader()) {
                .ready => {},
                .need_more => {
                    if (is_finish) return raiseZlibError(rt, "BufError", "buffer error");
                    return;
                },
                .need_dict => return raiseZlibError(rt, "NeedDict", "need dictionary"),
                .err => |msg| return raiseZlibError(rt, "DataError", msg),
            }
        }

        if (self.input_buf.items.len > 0) {
            try self.raw_deflate_buf.appendSlice(self.mem, self.input_buf.items);
            self.input_buf.clearRetainingCapacity();
        }

        if (self.raw_deflate_buf.items.len == 0 and !is_finish) return;

        var temp_out: std.ArrayList(u8) = .empty;
        defer temp_out.deinit(self.mem);

        switch (try self.decompressRaw(&temp_out)) {
            .corrupt => |msg| return raiseZlibError(rt, "DataError", msg),
            .need_more => |consumed| {
                try self.recordProgress(temp_out.items, consumed);
                self.in_stream = true;
                if (is_finish) return raiseZlibError(rt, "BufError", "buffer error");
            },
            .finished => |consumed| {
                try self.recordProgress(temp_out.items, consumed);
                const trailing = self.raw_deflate_buf.items[consumed..];
                switch (self.actual_container) {
                    .zlib => {
                        if (trailing.len < 4) {
                            if (is_finish) return raiseZlibError(rt, "BufError", "buffer error");
                            return;
                        }
                        const expected_adler = std.mem.readInt(u32, trailing[0..4], .big);
                        self.total_in += 4;
                        try self.input_buf.appendSlice(self.mem, trailing[4..]);
                        self.raw_deflate_buf.clearRetainingCapacity();
                        self.raw_consumed = 0;
                        if (self.adler != expected_adler) {
                            return raiseZlibError(rt, "DataError", "incorrect data check");
                        }
                    },
                    .gzip => {
                        if (trailing.len < 8) {
                            if (is_finish) return raiseZlibError(rt, "BufError", "buffer error");
                            return;
                        }
                        const expected_crc = std.mem.readInt(u32, trailing[0..4], .little);
                        const expected_isize = std.mem.readInt(u32, trailing[4..8], .little);
                        self.total_in += 8;
                        try self.input_buf.appendSlice(self.mem, trailing[8..]);
                        self.raw_deflate_buf.clearRetainingCapacity();
                        self.raw_consumed = 0;
                        if (self.crc != expected_crc or @as(u32, @truncate(self.total_out)) != expected_isize) {
                            return raiseZlibError(rt, "DataError", "incorrect data check");
                        }
                    },
                    .raw, .auto => {
                        try self.input_buf.appendSlice(self.mem, trailing);
                        self.raw_deflate_buf.clearRetainingCapacity();
                        self.raw_consumed = 0;
                    },
                }
                self.finished = true;
                self.in_stream = false;
            },
        }
    }

    fn setDictionary(self: *Inflate, rt: *Runtime, dict: []const u8) Error!void {
        if (self.actual_container == .zlib) {
            if (!self.need_dict) return raiseZlibError(rt, "StreamError", "stream error");
            if (adler32Update(1, dict) != self.expected_dict_adler) {
                return raiseZlibError(rt, "DataError", "incorrect data check");
            }
            self.need_dict = false;
            self.adler = 1;
        } else if (self.actual_container == .gzip) {
            return raiseZlibError(rt, "StreamError", "stream error");
        }
        self.dict_bytes.clearRetainingCapacity();
        try self.dict_bytes.appendSlice(self.mem, dict);
    }

    fn sync(self: *Inflate, s: []const u8) !bool {
        if (s.len > 0) try self.input_buf.appendSlice(self.mem, s);
        const buf = self.input_buf.items;
        const marker = [_]u8{ 0x00, 0x00, 0xff, 0xff };
        if (std.mem.indexOf(u8, buf, &marker)) |idx| {
            const after = idx + 4;
            self.total_in += after;
            discardPrefix(&self.input_buf, after);
            self.raw_deflate_buf.clearRetainingCapacity();
            self.raw_consumed = 0;
            self.header_parsed = true;
            self.need_dict = false;
            self.at_sync_point = true;
            return true;
        }
        self.total_in += buf.len;
        self.input_buf.clearRetainingCapacity();
        return false;
    }
};

pub fn primInflateAlloc(rt: *Runtime, class: Value) Error!Value {
    const p = try rt.mem.create(Inflate);
    p.* = .{ .mem = rt.mem };
    errdefer rt.mem.destroy(p);
    return RData.init(rt, class, &Inflate.rdata_type, p);
}

pub fn primInflateInit(rt: *Runtime, self: Value, wbits_v: Value) Error!Value {
    const wbits: i32 = @intCast(wbits_v.toInt());
    const container = Container.fromInflateWbits(wbits) orelse
        return raiseZlibError(rt, "StreamError", "stream error");
    const p = try Inflate.unwrap(rt, self, false);
    p.deinitBuffers();
    p.* = .{
        .mem = rt.mem,
        .ready = true,
        .wbits = wbits,
        .container = container,
        .actual_container = if (container == .auto) .zlib else container,
    };
    return self;
}

pub fn primInflateRun(rt: *Runtime, self: Value, src_v: Value, finish_v: Value) Error!Value {
    const p = try Inflate.unwrap(rt, self, true);
    try p.run(rt, src_v, finish_v.isTruthy());
    return Value.qnil;
}

pub fn primInflateSetDictionary(rt: *Runtime, self: Value, dict_v: Value) Error!Value {
    const p = try Inflate.unwrap(rt, self, true);
    try p.setDictionary(rt, dict_v.cast(RString).slice());
    return dict_v;
}

pub fn primInflateSync(rt: *Runtime, self: Value, src_v: Value) Error!Value {
    const p = try Inflate.unwrap(rt, self, true);
    return Value.fromBool(try p.sync(src_v.cast(RString).slice()));
}

pub fn primInflateSyncPointP(rt: *Runtime, self: Value) Error!Value {
    const p = try Inflate.unwrap(rt, self, true);
    return Value.fromBool(p.at_sync_point);
}

const Stream = union(enum) {
    deflate: *Deflate,
    inflate: *Inflate,

    fn unwrap(rt: *Runtime, obj: Value, check_ready: bool) Error!Stream {
        if (RData.unwrap(obj, &Deflate.rdata_type)) |ptr| {
            const p: *Deflate = @ptrCast(@alignCast(ptr));
            if (check_ready and !p.ready) return raiseZlibError(rt, "Error", "stream is not ready");
            return .{ .deflate = p };
        }
        if (RData.unwrap(obj, &Inflate.rdata_type)) |ptr| {
            const p: *Inflate = @ptrCast(@alignCast(ptr));
            if (check_ready and !p.ready) return raiseZlibError(rt, "Error", "stream is not ready");
            return .{ .inflate = p };
        }
        return raiseZlibError(rt, "Error", "stream is not ready");
    }

    fn outBuf(self: Stream) *std.ArrayList(u8) {
        return switch (self) {
            inline else => |p| &p.out_buf,
        };
    }

    fn nextInBuf(self: Stream) *std.ArrayList(u8) {
        return switch (self) {
            .deflate => |p| &p.unprocessed_in,
            .inflate => |p| &p.input_buf,
        };
    }

    fn detachBuffer(self: Stream, rt: *Runtime) Error!Value {
        const buf = self.outBuf();
        const res = try rt.newStringIn(buf.items, .ascii_8bit);
        buf.clearRetainingCapacity();
        switch (self) {
            inline else => |p| p.avail_out_cap = 0,
        }
        return res;
    }

    fn shiftBuffer(self: Stream, rt: *Runtime, max_len: usize) Error!Value {
        const buf = self.outBuf();
        if (buf.items.len == 0 or (max_len > 0 and buf.items.len < max_len)) return Value.qnil;
        const take = if (max_len == 0 or max_len >= buf.items.len) buf.items.len else max_len;
        const res = try rt.newStringIn(buf.items[0..take], .ascii_8bit);
        discardPrefix(buf, take);
        return res;
    }

    fn flushNextIn(self: Stream, rt: *Runtime) Error!Value {
        const buf = self.nextInBuf();
        const res = try rt.newStringIn(buf.items, .ascii_8bit);
        buf.clearRetainingCapacity();
        return res;
    }

    fn setAvailOut(self: Stream, mem: std.mem.Allocator, cap: u32) !void {
        switch (self) {
            inline else => |p| {
                try p.out_buf.ensureUnusedCapacity(mem, cap);
                p.avail_out_cap = cap;
            },
        }
    }

    fn adler(self: Stream) u32 {
        return switch (self) {
            .deflate => |p| if (p.container == .gzip) p.crc else p.adler,
            .inflate => |p| if (p.actual_container == .gzip) p.crc else p.adler,
        };
    }
};

pub fn primZstreamDetachBuffer(rt: *Runtime, self: Value) Error!Value {
    const s = try Stream.unwrap(rt, self, false);
    return s.detachBuffer(rt);
}

pub fn primZstreamShiftBuffer(rt: *Runtime, self: Value, max_v: Value) Error!Value {
    const s = try Stream.unwrap(rt, self, false);
    const max_i = max_v.toInt();
    return s.shiftBuffer(rt, if (max_i <= 0) 0 else @intCast(max_i));
}

pub fn primZstreamFlushNextIn(rt: *Runtime, self: Value) Error!Value {
    const s = try Stream.unwrap(rt, self, false);
    return s.flushNextIn(rt);
}

pub fn primZstreamAvailIn(rt: *Runtime, self: Value) Error!Value {
    const s = try Stream.unwrap(rt, self, false);
    return RNumeric.boxInt(rt, s.nextInBuf().items.len);
}

pub fn primZstreamAvailOut(rt: *Runtime, self: Value) Error!Value {
    const s = try Stream.unwrap(rt, self, false);
    const cap = switch (s) {
        inline else => |p| p.avail_out_cap,
    };
    return RNumeric.boxInt(rt, cap);
}

pub fn primZstreamSetAvailOut(rt: *Runtime, self: Value, size_v: Value) Error!Value {
    const s = try Stream.unwrap(rt, self, true);
    const size_i = size_v.toInt();
    try s.setAvailOut(rt.mem, if (size_i < 0) 0 else @intCast(size_i));
    return size_v;
}

pub fn primZstreamTotalIn(rt: *Runtime, self: Value) Error!Value {
    const s = try Stream.unwrap(rt, self, true);
    const tot = switch (s) {
        inline else => |p| p.total_in,
    };
    return RNumeric.boxInt(rt, tot);
}

pub fn primZstreamTotalOut(rt: *Runtime, self: Value) Error!Value {
    const s = try Stream.unwrap(rt, self, true);
    const tot = switch (s) {
        inline else => |p| p.total_out,
    };
    return RNumeric.boxInt(rt, tot);
}

pub fn primZstreamDataType(rt: *Runtime, self: Value) Error!Value {
    const s = try Stream.unwrap(rt, self, true);
    const dt = switch (s) {
        inline else => |p| p.data_type,
    };
    return Value.fromInt(@intFromEnum(dt));
}

pub fn primZstreamAdler(rt: *Runtime, self: Value) Error!Value {
    const s = try Stream.unwrap(rt, self, true);
    return RNumeric.boxInt(rt, s.adler());
}

pub fn primZstreamFinishedP(rt: *Runtime, self: Value) Error!Value {
    const s = try Stream.unwrap(rt, self, true);
    return Value.fromBool(switch (s) {
        inline else => |p| p.finished,
    });
}

pub fn primZstreamClosedP(rt: *Runtime, self: Value) Error!Value {
    const s = try Stream.unwrap(rt, self, false);
    return Value.fromBool(switch (s) {
        inline else => |p| !p.ready,
    });
}

pub fn primZstreamReset(rt: *Runtime, self: Value) Error!Value {
    const s = try Stream.unwrap(rt, self, true);
    switch (s) {
        inline else => |p| p.reset(),
    }
    return Value.qnil;
}

pub fn primZstreamEnd(rt: *Runtime, self: Value) Error!Value {
    const s = try Stream.unwrap(rt, self, true);
    switch (s) {
        inline else => |p| p.end(),
    }
    return Value.qnil;
}
