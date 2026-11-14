const std = @import("std");
const t = @import("../transcode.zig");
const data = @import("transcode_data");

pub const file = "gb18030";

const Run = struct { lin: u32, cp: u32, len: u32 };

fn run(i: usize) Run {
    const off = data.runs_offset + (data.gb18030_runs_start + i) * 12;
    return .{ .lin = t.rd32(off), .cp = t.rd32(off + 4), .len = t.rd32(off + 8) };
}

/// Runs are ordered by both their linear code and their codepoint.
fn findRun(key: u32, comptime by_cp: bool) Run {
    var lo: usize = 0;
    var hi: usize = data.gb18030_runs_len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const r = run(mid);
        const start = if (by_cp) r.cp else r.lin;
        if (key < start) {
            hi = mid;
        } else if (key >= start + r.len) {
            lo = mid + 1;
        } else {
            return r;
        }
    }
    unreachable;
}

fn linear(s: []const u8) u32 {
    return ((@as(u32, s[0]) * 10 + s[1]) * 126 + s[2]) * 10 + s[3];
}

fn soFrom(_: *t.State, s: []const u8, o: []u8) usize {
    const cp: u21 = if (s[0] >= 0x90)
        @intCast((@as(u32, s[0]) - 0x90) * 12600 + (@as(u32, s[1]) - 0x30) * 1260 + (@as(u32, s[2]) - 0x81) * 10 + (s[3] - 0x30) + 0x10000)
    else blk: {
        const lin = linear(s);
        const r = findRun(lin, false);
        break :blk @intCast(r.cp + (lin - r.lin));
    };
    return std.unicode.utf8Encode(cp, o) catch unreachable;
}

fn soTo(_: *t.State, s: []const u8, o: []u8) usize {
    const cp = std.unicode.utf8Decode(s) catch unreachable;
    var u: u32 = undefined;
    var first: u8 = undefined;
    if (cp >= 0x10000) {
        u = cp - 0x10000;
        first = 0x90;
    } else {
        const r = findRun(cp, true);
        u = r.lin + (cp - r.cp) - data.gb18030_linear_base;
        first = 0x81;
    }
    o[3] = @intCast(0x30 + u % 10);
    u /= 10;
    o[2] = @intCast(0x81 + u % 126);
    u /= 126;
    o[1] = @intCast(0x30 + u % 10);
    o[0] = @intCast(first + u / 10);
    return 4;
}

pub const transcoders = [_]t.Transcoder{
    .{ .src = "GB18030", .dst = "UTF-8", .root = data.trees.from_GB18030, .max_input = 4, .max_output = 4, .compat = .converter, .func_so = soFrom },
    .{ .src = "UTF-8", .dst = "GB18030", .root = data.utf8_lookup, .inverse = data.inverse.to_GB18030, .max_input = 4, .max_output = 4, .compat = .converter, .func_so = soTo },
};
