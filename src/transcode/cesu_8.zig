const t = @import("../transcode.zig");
const trees = @import("transcode_data").trees;

pub const file = "cesu_8";

/// A surrogate pair, three bytes each half, to one four-byte UTF-8 character.
fn soFrom(_: *t.State, s: []const u8, o: []u8) usize {
    const scalar: u32 = ((@as(u32, s[1] & 0x0F) << 16) | (@as(u32, s[2] & 0x3F) << 10) |
        (@as(u32, s[4] & 0x0F) << 6) | (s[5] & 0x3F)) + 0x10000;
    o[0] = @intCast(0xF0 | (scalar >> 18));
    o[1] = @intCast(0x80 | ((scalar >> 12) & 0x3F));
    o[2] = @intCast(0x80 | ((scalar >> 6) & 0x3F));
    o[3] = @intCast(0x80 | (scalar & 0x3F));
    return 4;
}

fn soTo(_: *t.State, s: []const u8, o: []u8) usize {
    const scalar: u32 = ((@as(u32, s[0] & 0x07) << 18) | (@as(u32, s[1] & 0x3F) << 12) |
        (@as(u32, s[2] & 0x3F) << 6) | (s[3] & 0x3F)) - 0x10000;
    o[0] = 0xED;
    o[1] = @intCast(0xA0 | (scalar >> 16));
    o[2] = @intCast(0x80 | ((scalar >> 10) & 0x3F));
    o[3] = 0xED;
    o[4] = @intCast(0xB0 | ((scalar >> 6) & 0x0F));
    o[5] = @intCast(0x80 | (scalar & 0x3F));
    return 6;
}

pub const transcoders = [_]t.Transcoder{
    .{ .src = "CESU-8", .dst = "UTF-8", .root = trees.from_CESU_8, .max_input = 6, .max_output = 4, .compat = .decoder, .func_so = soFrom },
    .{ .src = "UTF-8", .dst = "CESU-8", .root = trees.to_CESU_8, .max_input = 4, .max_output = 6, .compat = .encoder, .func_so = soTo },
};
