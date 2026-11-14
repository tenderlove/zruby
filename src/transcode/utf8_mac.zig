const std = @import("std");
const t = @import("../transcode.zig");

pub const file = "utf8_mac";

fn hangulDecompose(_: *t.State, s: []const u8, o: []u8) usize {
    const cp = std.unicode.utf8Decode(s) catch unreachable;
    const i = cp - 0xAC00;
    var n: usize = std.unicode.utf8Encode(@intCast(0x1100 + i / 588), o) catch unreachable;
    n += std.unicode.utf8Encode(@intCast(0x1161 + (i % 588) / 28), o[n..]) catch unreachable;
    if (i % 28 != 0) n += std.unicode.utf8Encode(@intCast(0x11A7 + i % 28), o[n..]) catch unreachable;
    return n;
}

pub const table_funcs = [_]t.TableFuncs{
    .{ .name = "to_UTF8_MAC", .func_so = hangulDecompose },
};

pub const transcoders = [_]t.Transcoder{};
