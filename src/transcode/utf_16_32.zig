const t = @import("../transcode.zig");
const trees = @import("transcode_data").trees;

pub const file = "utf_16_32";

fn fromUtf16be(_: *t.State, s: []const u8, o: []u8) usize {
    if (s[0] == 0 and s[1] < 0x80) {
        o[0] = s[1];
        return 1;
    } else if (s[0] < 0x08) {
        o[0] = 0xC0 | (s[0] << 2) | (s[1] >> 6);
        o[1] = 0x80 | (s[1] & 0x3F);
        return 2;
    } else if (s[0] & 0xF8 != 0xD8) {
        o[0] = 0xE0 | (s[0] >> 4);
        o[1] = 0x80 | ((s[0] & 0x0F) << 2) | (s[1] >> 6);
        o[2] = 0x80 | (s[1] & 0x3F);
        return 3;
    }
    const u: u8 = (((s[0] & 0x03) << 2) | (s[1] >> 6)) + 1;
    o[0] = 0xF0 | (u >> 2);
    o[1] = 0x80 | ((u & 0x03) << 4) | ((s[1] >> 2) & 0x0F);
    o[2] = 0x80 | ((s[1] & 0x03) << 4) | ((s[2] & 0x03) << 2) | (s[3] >> 6);
    o[3] = 0x80 | (s[3] & 0x3F);
    return 4;
}

fn fromUtf16le(st: *t.State, s: []const u8, o: []u8) usize {
    const swapped = [4]u8{ s[1], s[0], if (s.len > 2) s[3] else 0, if (s.len > 2) s[2] else 0 };
    return fromUtf16be(st, swapped[0..s.len], o);
}

/// The UTF-16 code units of the UTF-8 character `s`, big-endian.
fn utf16Units(s: []const u8, o: *[4]u8) usize {
    if (s[0] & 0x80 == 0) {
        o[0] = 0;
        o[1] = s[0];
        return 2;
    } else if (s[0] & 0xE0 == 0xC0) {
        o[0] = (s[0] >> 2) & 0x07;
        o[1] = ((s[0] & 0x03) << 6) | (s[1] & 0x3F);
        return 2;
    } else if (s[0] & 0xF0 == 0xE0) {
        o[0] = (s[0] << 4) | ((s[1] >> 2) ^ 0x20);
        o[1] = (s[1] << 6) | (s[2] ^ 0x80);
        return 2;
    }
    const w: u8 = (((s[0] & 0x07) << 2) | ((s[1] >> 4) & 0x03)) - 1;
    o[0] = 0xD8 | (w >> 2);
    o[1] = (w << 6) | ((s[1] & 0x0F) << 2) | ((s[2] >> 4) -% 8);
    o[2] = 0xDC | ((s[2] >> 2) & 0x03);
    o[3] = (s[2] << 6) | (s[3] & 0x7F);
    return 4;
}

fn toUtf16be(_: *t.State, s: []const u8, o: []u8) usize {
    var u: [4]u8 = undefined;
    const n = utf16Units(s, &u);
    @memcpy(o[0..n], u[0..n]);
    return n;
}

fn toUtf16le(_: *t.State, s: []const u8, o: []u8) usize {
    var u: [4]u8 = undefined;
    const n = utf16Units(s, &u);
    var i: usize = 0;
    while (i < n) : (i += 2) {
        o[i] = u[i + 1];
        o[i + 1] = u[i];
    }
    return n;
}

fn fromUtf32be(_: *t.State, s: []const u8, o: []u8) usize {
    if (s[1] == 0) {
        if (s[2] == 0 and s[3] < 0x80) {
            o[0] = s[3];
            return 1;
        } else if (s[2] < 0x08) {
            o[0] = 0xC0 | (s[2] << 2) | (s[3] >> 6);
            o[1] = 0x80 | (s[3] & 0x3F);
            return 2;
        }
        o[0] = 0xE0 | (s[2] >> 4);
        o[1] = 0x80 | ((s[2] & 0x0F) << 2) | (s[3] >> 6);
        o[2] = 0x80 | (s[3] & 0x3F);
        return 3;
    }
    o[0] = 0xF0 | (s[1] >> 2);
    o[1] = 0x80 | ((s[1] & 0x03) << 4) | (s[2] >> 4);
    o[2] = 0x80 | ((s[2] & 0x0F) << 2) | (s[3] >> 6);
    o[3] = 0x80 | (s[3] & 0x3F);
    return 4;
}

fn fromUtf32le(st: *t.State, s: []const u8, o: []u8) usize {
    return fromUtf32be(st, &.{ s[3], s[2], s[1], s[0] }, o);
}

fn utf32Bytes(s: []const u8, o: *[4]u8) void {
    o[0] = 0;
    if (s[0] & 0x80 == 0) {
        o[1] = 0;
        o[2] = 0;
        o[3] = s[0];
    } else if (s[0] & 0xE0 == 0xC0) {
        o[1] = 0;
        o[2] = (s[0] >> 2) & 0x07;
        o[3] = ((s[0] & 0x03) << 6) | (s[1] & 0x3F);
    } else if (s[0] & 0xF0 == 0xE0) {
        o[1] = 0;
        o[2] = (s[0] << 4) | ((s[1] >> 2) ^ 0x20);
        o[3] = (s[1] << 6) | (s[2] ^ 0x80);
    } else {
        o[1] = ((s[0] & 0x07) << 2) | ((s[1] >> 4) & 0x03);
        o[2] = ((s[1] & 0x0F) << 4) | ((s[2] >> 2) & 0x0F);
        o[3] = ((s[2] & 0x03) << 6) | (s[3] & 0x3F);
    }
}

fn toUtf32be(_: *t.State, s: []const u8, o: []u8) usize {
    var b: [4]u8 = undefined;
    utf32Bytes(s, &b);
    @memcpy(o[0..4], &b);
    return 4;
}

fn toUtf32le(_: *t.State, s: []const u8, o: []u8) usize {
    var b: [4]u8 = undefined;
    utf32Bytes(s, &b);
    o[0..4].* = .{ b[3], b[2], b[1], b[0] };
    return 4;
}

/// The byte order a BOM picked: 0 until one is seen, then BE or LE.
const BE = 1;
const LE = 2;

fn initState(st: *t.State) void {
    st.bytes[0] = 0;
}

fn siFromUtf16(st: *t.State, s: []const u8) t.Word {
    switch (st.bytes[0]) {
        0 => {
            if (s[0] == 0xFE and s[1] == 0xFF) {
                st.bytes[0] = BE;
                return t.ZERObt;
            } else if (s[0] == 0xFF and s[1] == 0xFE) {
                st.bytes[0] = LE;
                return t.ZERObt;
            }
        },
        BE => {
            if (s[0] < 0xD8 or 0xDF < s[0]) return t.FUNso;
            if (s[0] <= 0xDB) return trees.from_UTF_16BE_D8toDB_00toFF;
        },
        LE => {
            if (s[1] < 0xD8 or 0xDF < s[1]) return t.FUNso;
            if (s[1] <= 0xDB) return trees.from_UTF_16LE_00toFF_D8toDB;
        },
        else => {},
    }
    return t.INVALID;
}

fn soFromUtf16(st: *t.State, s: []const u8, o: []u8) usize {
    return switch (st.bytes[0]) {
        BE => fromUtf16be(st, s, o),
        LE => fromUtf16le(st, s, o),
        else => 0,
    };
}

fn siFromUtf32(st: *t.State, s: []const u8) t.Word {
    switch (st.bytes[0]) {
        0 => {
            if (s[0] == 0 and s[1] == 0 and s[2] == 0xFE and s[3] == 0xFF) {
                st.bytes[0] = BE;
                return t.ZERObt;
            } else if (s[0] == 0xFF and s[1] == 0xFE and s[2] == 0 and s[3] == 0) {
                st.bytes[0] = LE;
                return t.ZERObt;
            }
        },
        BE => if (s[0] == 0 and ((0 < s[1] and s[1] <= 0x10) or (s[1] == 0 and (s[2] < 0xD8 or 0xDF < s[2])))) return t.FUNso,
        LE => if (s[3] == 0 and ((0 < s[2] and s[2] <= 0x10) or (s[2] == 0 and (s[1] < 0xD8 or 0xDF < s[1])))) return t.FUNso,
        else => {},
    }
    return t.INVALID;
}

fn soFromUtf32(st: *t.State, s: []const u8, o: []u8) usize {
    return switch (st.bytes[0]) {
        BE => fromUtf32be(st, s, o),
        LE => fromUtf32le(st, s, o),
        else => 0,
    };
}

fn soToUtf16(st: *t.State, s: []const u8, o: []u8) usize {
    if (st.bytes[0] == 0) {
        o[0] = 0xFE;
        o[1] = 0xFF;
        st.bytes[0] = 1;
        return 2 + toUtf16be(st, s, o[2..]);
    }
    return toUtf16be(st, s, o);
}

fn soToUtf32(st: *t.State, s: []const u8, o: []u8) usize {
    if (st.bytes[0] == 0) {
        o[0..4].* = .{ 0, 0, 0xFE, 0xFF };
        st.bytes[0] = 1;
        return 4 + toUtf32be(st, s, o[4..]);
    }
    return toUtf32be(st, s, o);
}

pub const transcoders = [_]t.Transcoder{
    .{ .src = "UTF-16BE", .dst = "UTF-8", .root = trees.from_UTF_16BE, .unit = 2, .max_input = 4, .max_output = 4, .compat = .decoder, .func_so = fromUtf16be },
    .{ .src = "UTF-8", .dst = "UTF-16BE", .root = trees.from_UTF_8, .max_input = 4, .max_output = 4, .compat = .encoder, .func_so = toUtf16be },
    .{ .src = "UTF-16LE", .dst = "UTF-8", .root = trees.from_UTF_16LE, .unit = 2, .max_input = 4, .max_output = 4, .compat = .decoder, .func_so = fromUtf16le },
    .{ .src = "UTF-8", .dst = "UTF-16LE", .root = trees.from_UTF_8, .max_input = 4, .max_output = 4, .compat = .encoder, .func_so = toUtf16le },
    .{ .src = "UTF-32BE", .dst = "UTF-8", .root = trees.from_UTF_32BE, .unit = 4, .max_input = 4, .max_output = 4, .compat = .decoder, .func_so = fromUtf32be },
    .{ .src = "UTF-8", .dst = "UTF-32BE", .root = trees.from_UTF_8, .max_input = 4, .max_output = 4, .compat = .encoder, .func_so = toUtf32be },
    .{ .src = "UTF-32LE", .dst = "UTF-8", .root = trees.from_UTF_32LE, .unit = 4, .max_input = 4, .max_output = 4, .compat = .decoder, .func_so = fromUtf32le },
    .{ .src = "UTF-8", .dst = "UTF-32LE", .root = trees.from_UTF_8, .max_input = 4, .max_output = 4, .compat = .encoder, .func_so = toUtf32le },
    .{ .src = "UTF-16", .dst = "UTF-8", .root = trees.from_UTF_16, .unit = 2, .max_input = 4, .max_output = 4, .compat = .decoder, .state_init = initState, .func_si = siFromUtf16, .func_so = soFromUtf16 },
    .{ .src = "UTF-8", .dst = "UTF-16", .root = trees.from_UTF_8, .max_input = 4, .max_output = 6, .compat = .encoder, .state_init = initState, .func_so = soToUtf16 },
    .{ .src = "UTF-32", .dst = "UTF-8", .root = trees.from_UTF_32, .unit = 4, .max_input = 4, .max_output = 4, .compat = .decoder, .state_init = initState, .func_si = siFromUtf32, .func_so = soFromUtf32 },
    .{ .src = "UTF-8", .dst = "UTF-32", .root = trees.from_UTF_8, .max_input = 4, .max_output = 8, .compat = .encoder, .state_init = initState, .func_so = soToUtf32 },
};
