const std = @import("std");

pub const Row = struct {
    pc: u32,
    node_id: u32, // 0 means "no node" 
};

/// Builds a program from rows in ascending pc order.
pub const Encoder = struct {
    bytes: std.ArrayListUnmanaged(u8) = .empty,

    // The decoder starts from pc 0, mirrored here so each row's pc is written as a
    // delta from the one before it.
    pc: u32 = 0,

    pub fn deinit(self: *Encoder, mem: std.mem.Allocator) void {
        self.bytes.deinit(mem);
    }

    /// Append `row`. Rows must be ascending by pc and a pc may only appear once: a
    /// program is read forward, so a backwards row would be unreachable.
    pub fn row(self: *Encoder, mem: std.mem.Allocator, r: Row) !void {
        std.debug.assert(r.pc >= self.pc);
        std.debug.assert(self.bytes.items.len == 0 or r.pc > self.pc);

        try self.uleb(mem, r.pc - self.pc);
        try self.uleb(mem, r.node_id);
        self.pc = r.pc;
    }

    fn uleb(self: *Encoder, mem: std.mem.Allocator, value: u32) !void {
        var v = value;
        while (true) {
            const byte: u8 = @intCast(v & 0x7f);
            v >>= 7;
            try self.bytes.append(mem, if (v == 0) byte else byte | 0x80);
            if (v == 0) return;
        }
    }
};

/// Replays a program, yielding one `Row` per emitted row.
pub const Iterator = struct {
    program: []const u8,
    at: usize = 0,

    pc: u32 = 0,

    pub fn next(self: *Iterator) ?Row {
        // A row is a (pc delta, node id) pair; a truncated pair ends the program the
        // same way running out of bytes does.
        const pc_delta = self.uleb() orelse return null;
        const node_id = self.uleb() orelse return null;
        self.pc += pc_delta;
        return .{ .pc = self.pc, .node_id = node_id };
    }

    fn uleb(self: *Iterator) ?u32 {
        var result: u32 = 0;
        var shift: u5 = 0;
        while (self.at < self.program.len) {
            const byte = self.program[self.at];
            self.at += 1;
            result |= @as(u32, byte & 0x7f) << shift;
            if (byte & 0x80 == 0) return result;
            shift = std.math.add(u5, shift, 7) catch return null;
        }
        return null;
    }
};

/// The node id at `pc`: the last row at or before it, or null when the program has no
/// row that early.
pub fn lookup(program: []const u8, pc: u32) ?Row {
    var it: Iterator = .{ .program = program };
    var found: ?Row = null;
    while (it.next()) |r| {
        if (r.pc > pc) break;
        found = r;
    }
    return found;
}

const testing = std.testing;

fn roundTrip(rows: []const Row) ![]u8 {
    const mem = testing.allocator;
    var enc: Encoder = .{};
    errdefer enc.deinit(mem);
    for (rows) |r| try enc.row(mem, r);

    var it: Iterator = .{ .program = enc.bytes.items };
    for (rows) |want| {
        const got = it.next() orelse return error.ProgramEndedEarly;
        try testing.expectEqual(want, got);
    }
    try testing.expectEqual(@as(?Row, null), it.next());

    return enc.bytes.toOwnedSlice(mem);
}

test "a program round-trips its rows" {
    const rows = [_]Row{
        .{ .pc = 0, .node_id = 1 },
        .{ .pc = 2, .node_id = 7 },
        // A later pc referring to an earlier node: node ids are not monotonic.
        .{ .pc = 5, .node_id = 3 },
        .{ .pc = 6, .node_id = 900 },
        // 0 is a legal node id here (it means "no node"), and the first program row
        // starting at a nonzero pc is fine too.
        .{ .pc = 9, .node_id = 0 },
    };
    const program = try roundTrip(&rows);
    defer testing.allocator.free(program);
}

test "lookup answers for a pc between rows and refuses one before the first" {
    const mem = testing.allocator;
    var enc: Encoder = .{};
    defer enc.deinit(mem);
    // Deliberately starting at pc 3, which leaves 0..2 unattributed.
    try enc.row(mem, .{ .pc = 3, .node_id = 10 });
    try enc.row(mem, .{ .pc = 8, .node_id = 11 });
    const program = enc.bytes.items;

    try testing.expectEqual(@as(?Row, null), lookup(program, 0));
    try testing.expectEqual(@as(?Row, null), lookup(program, 2));
    // Every pc from a row up to the next belongs to that row.
    try testing.expectEqual(@as(u32, 10), lookup(program, 3).?.node_id);
    try testing.expectEqual(@as(u32, 10), lookup(program, 7).?.node_id);
    try testing.expectEqual(@as(u32, 11), lookup(program, 8).?.node_id);
    // Past the last row, which is the pc a `leave` sits at.
    try testing.expectEqual(@as(u32, 11), lookup(program, 900).?.node_id);
}

test "an empty program has no node for anything" {
    try testing.expectEqual(@as(?Row, null), lookup(&.{}, 0));
    try testing.expectEqual(@as(?Row, null), lookup(&.{}, 42));
}

test "a truncated program stops instead of running off the end" {
    const mem = testing.allocator;
    var enc: Encoder = .{};
    defer enc.deinit(mem);
    try enc.row(mem, .{ .pc = 0, .node_id = 1 });
    try enc.row(mem, .{ .pc = 400, .node_id = 90000 });

    for (0..enc.bytes.items.len) |cut| {
        const prefix = enc.bytes.items[0..cut];
        var it: Iterator = .{ .program = prefix };
        var rows: usize = 0;
        while (it.next()) |_| {
            rows += 1;
            try testing.expect(rows <= 2);
        }
        _ = lookup(prefix, 1000);
    }
}
