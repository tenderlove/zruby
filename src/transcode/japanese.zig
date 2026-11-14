const t = @import("../transcode.zig");
const trees = @import("transcode_data").trees;

pub const file = "japanese";

fn soEucjpToSjis(_: *t.State, s: []const u8, o: []u8) usize {
    if (s[0] == 0x8e) {
        o[0] = s[1];
        return 1;
    }
    const m: u32 = s[0] & 1;
    var h: u32 = (s[0] + m) >> 1;
    h += if (s[0] < 0xdf) 0x30 else 0x70;
    var l: u32 = s[1] - m * 94 - 3;
    if (0x7f <= l) l += 1;
    o[0] = @truncate(h);
    o[1] = @truncate(l);
    return 2;
}

fn soSjisToEucjp(_: *t.State, s: []const u8, o: []u8) usize {
    if (s.len == 1) {
        o[0] = 0x8e;
        o[1] = s[0];
        return 2;
    }
    var h: u32 = s[0];
    var l: u32 = s[1];
    if (0xe0 <= h) h -= 64;
    l += if (l < 0x80) 0x61 else 0x60;
    h = h * 2 - 0x61;
    if (0xfe < l) {
        l -= 94;
        h += 1;
    }
    o[0] = @truncate(h);
    o[1] = @truncate(l);
    return 2;
}

pub const transcoders = [_]t.Transcoder{
    .{ .src = "EUC-JP", .dst = "Shift_JIS", .root = trees.eucjp2sjis, .max_input = 3, .max_output = 2, .compat = .converter, .func_so = soEucjpToSjis },
    .{ .src = "Shift_JIS", .dst = "EUC-JP", .root = trees.sjis2eucjp, .max_input = 2, .max_output = 2, .compat = .converter, .func_so = soSjisToEucjp },
};
