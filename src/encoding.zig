const std = @import("std");

pub const Index = enum(u8) {
    ascii_8bit = 0,
    utf_8 = 1,
    us_ascii = 2,
    _,
};

pub const Encoding = struct {
    name: []const u8,
};

pub const table = [_]Encoding{
    .{ .name = "ASCII-8BIT" }, // Index.ascii_8bit
    .{ .name = "UTF-8" }, // Index.utf_8
    .{ .name = "US-ASCII" }, // Index.us_ascii
};

pub fn get(idx: Index) Encoding {
    const i = @backingInt(idx);
    std.debug.assert(i < table.len);
    return table[i];
}

pub fn name(idx: Index) []const u8 {
    return get(idx).name;
}

pub fn fromName(n: []const u8) ?Index {
    for (table, 0..) |e, i| {
        if (std.mem.eql(u8, e.name, n)) return @fromBackingInt(@intCast(i));
    }
    return null;
}

test "built-in indices match CRuby and round-trip through names" {
    try std.testing.expectEqual(@as(u8, 0), @backingInt(Index.ascii_8bit));
    try std.testing.expectEqual(@as(u8, 1), @backingInt(Index.utf_8));
    try std.testing.expectEqual(@as(u8, 2), @backingInt(Index.us_ascii));

    try std.testing.expectEqualStrings("UTF-8", name(.utf_8));
    try std.testing.expectEqual(Index.utf_8, fromName("UTF-8").?);
    try std.testing.expectEqual(@as(?Index, null), fromName("EUC-JP"));
}
