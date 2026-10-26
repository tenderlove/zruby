//! Print a tree back to source: each token after its gap, in order.

const std = @import("std");
const tree = @import("tree.zig");

pub fn print(arena: std.mem.Allocator, t: *const tree.Tree, out: *std.ArrayList(u8)) !void {
    var tok = t.head;
    while (tok) |x| : (tok = x.next) {
        if (x.deleted) continue;
        try out.appendSlice(arena, x.gap);
        try out.appendSlice(arena, x.text);
    }
    try out.appendSlice(arena, t.tail);
}
