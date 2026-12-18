//! DWARF representation of Ruby programs

const std = @import("std");

pub const Row = struct {
    pc: u32,
    /// 1-based by default (may be negative for `eval` with a negative starting line),
    /// matching `source.LineColumn`.
    line: i32,
    /// 0-based byte column.
    column: u32,
};

pub const opcode_base = 5;
pub const line_base = -4;
pub const line_range = 12;
pub const max_pc_advance = (255 - opcode_base) / line_range;

pub const Op = enum(u8) {
    advance_pc = 1,
    advance_line = 2,
    set_column = 3,
    copy = 4,
    _,
};

/// Builds a program from rows in ascending pc order.
pub const Encoder = struct {
    bytes: std.ArrayList(u8) = .empty,

    // The state a decoder starts from, mirrored here so each row can be written as
    // the difference from the one before it.
    pc: u32 = 0,
    line: i32 = 1,
    column: u32 = 0,

    pub fn deinit(self: *Encoder, mem: std.mem.Allocator) void {
        self.bytes.deinit(mem);
    }

    /// Append `row`. Rows must be ascending by pc and a pc may only appear once:
    /// a program is read forward, so a row that moved backwards would be
    /// unreachable rather than wrong-looking.
    pub fn row(self: *Encoder, mem: std.mem.Allocator, r: Row) !void {
        std.debug.assert(r.pc >= self.pc);
        std.debug.assert(self.bytes.items.len == 0 or r.pc > self.pc);

        if (r.column != self.column) {
            try self.bytes.append(mem, @backingInt(Op.set_column));
            try self.uleb(mem, r.column);
            self.column = r.column;
        }

        const pc_delta = r.pc - self.pc;
        const line_delta = @as(i64, r.line) - @as(i64, self.line);

        // A special opcode folds both deltas into a single byte, so what decides the
        // packing is whether the folded value fits one — `max_pc_advance` bounds the pc
        // term on its own, but a line delta sitting on top of a near-maximal pc term can
        // still carry the sum past 255. Checking the composed byte keeps the pairs that
        // do fit (a large pc advance with a small line delta) on the one-byte path.
        const special: ?u8 = if (line_delta >= line_base and line_delta < line_base + line_range)
            std.math.cast(u8, (line_delta - line_base) + @as(i64, line_range) * pc_delta + opcode_base)
        else
            null;

        if (special) |op| {
            try self.bytes.append(mem, op);
        } else {
            if (pc_delta != 0) {
                try self.bytes.append(mem, @backingInt(Op.advance_pc));
                try self.uleb(mem, pc_delta);
            }
            if (line_delta != 0) {
                try self.bytes.append(mem, @backingInt(Op.advance_line));
                try self.sleb(mem, line_delta);
            }
            try self.bytes.append(mem, @backingInt(Op.copy));
        }

        self.pc = r.pc;
        self.line = r.line;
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

    fn sleb(self: *Encoder, mem: std.mem.Allocator, value: i64) !void {
        var v = value;
        while (true) {
            const byte: u8 = @intCast(v & 0x7f);
            // Arithmetic shift, so the sign bit keeps filling in from the left and
            // the loop ends on -1 for negatives the way it ends on 0 for positives.
            v >>= 7;
            const done = (v == 0 and byte & 0x40 == 0) or (v == -1 and byte & 0x40 != 0);
            try self.bytes.append(mem, if (done) byte else byte | 0x80);
            if (done) return;
        }
    }
};

/// Replays a program, yielding one `Row` per emitted row.
pub const Iterator = struct {
    program: []const u8,
    at: usize = 0,

    pc: u32 = 0,
    line: i32 = 1,
    column: u32 = 0,

    pub fn next(self: *Iterator) ?Row {
        while (self.at < self.program.len) {
            const byte = self.program[self.at];
            self.at += 1;

            if (byte >= opcode_base) {
                const adjusted: u32 = byte - opcode_base;
                self.line = applyLine(self.line, line_base + @as(i64, adjusted % line_range));
                self.pc += adjusted / line_range;
                return .{ .pc = self.pc, .line = self.line, .column = self.column };
            }

            switch (@as(Op, @fromBackingInt(@intCast(byte)))) {
                .advance_pc => self.pc += self.uleb() orelse return null,
                .advance_line => self.line = applyLine(self.line, self.sleb() orelse return null),
                .set_column => self.column = self.uleb() orelse return null,
                .copy => return .{ .pc = self.pc, .line = self.line, .column = self.column },
                // Zero, or an opcode from a newer encoder. Either way there is no way
                // to know how many operand bytes to skip, so this is where it stops.
                else => return null,
            }
        }
        return null;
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

    fn sleb(self: *Iterator) ?i64 {
        var result: i64 = 0;
        var shift: u6 = 0;
        while (self.at < self.program.len) {
            const byte = self.program[self.at];
            self.at += 1;
            result |= @as(i64, byte & 0x7f) << shift;
            shift = std.math.add(u6, shift, 7) catch return null;
            if (byte & 0x80 == 0) {
                // Sign-extend from the last byte's bit 6.
                if (byte & 0x40 != 0 and shift < 63) result |= @as(i64, -1) << shift;
                return result;
            }
        }
        return null;
    }

    /// Line deltas are relative and a malformed program could push past `i32`
    /// bounds; clamping keeps a nonsense position from becoming a nonsense `@intCast`.
    fn applyLine(line: i32, delta: i64) i32 {
        const next_line = @as(i64, line) + delta;
        if (next_line < std.math.minInt(i32)) return std.math.minInt(i32);
        if (next_line > std.math.maxInt(i32)) return std.math.maxInt(i32);
        return @intCast(next_line);
    }
};

/// The position of `pc`: the last row at or before it, or null when the program has
/// no row that early.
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

/// Encode `rows`, then read them back. Returns the program so a test can also make a
/// claim about its size.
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
    try testing.expectEqual(null, it.next());

    return enc.bytes.toOwnedSlice(mem);
}

test "a program round-trips its rows" {
    const rows = [_]Row{
        .{ .pc = 0, .line = 1, .column = 0 },
        .{ .pc = 2, .line = 1, .column = 4 },
        .{ .pc = 5, .line = 2, .column = 0 },
        .{ .pc = 6, .line = 3, .column = 11 },
        // Backwards: a loop condition is emitted after the body it guards.
        .{ .pc = 9, .line = 2, .column = 2 },
    };
    const program = try roundTrip(&rows);
    defer testing.allocator.free(program);
}

test "a row that only moves a little costs one byte" {
    // Same column throughout and small deltas, which is the common case inside one
    // expression: this is where the encoding earns its keep against fixed-size rows.
    const rows = [_]Row{
        .{ .pc = 0, .line = 1, .column = 0 },
        .{ .pc = 1, .line = 2, .column = 0 },
        .{ .pc = 3, .line = 3, .column = 0 },
        .{ .pc = 4, .line = 2, .column = 0 },
        .{ .pc = 20, .line = 9, .column = 0 },
    };
    const program = try roundTrip(&rows);
    defer testing.allocator.free(program);
    try testing.expectEqual(rows.len, program.len);
}

test "a row that moves too far to pack falls back to explicit advances" {
    const rows = [_]Row{
        .{ .pc = 0, .line = 1, .column = 0 },
        // Past `max_pc_advance` and past `line_range`, so neither delta fits.
        .{ .pc = 500, .line = 400, .column = 0 },
        // Only the line is out of range.
        .{ .pc = 501, .line = 1, .column = 0 },
    };
    const program = try roundTrip(&rows);
    defer testing.allocator.free(program);
    try testing.expect(program.len > rows.len);
}

test "a pc advance at the limit packs or spills according to its line delta" {
    // `max_pc_advance` is the largest pc term a special opcode can hold, but the line
    // delta is folded into the same byte: at the limit only the smallest line delta
    // leaves room. Both rows have to round-trip, and the one that cannot pack has to
    // fall back rather than wrap the byte.
    const rows = [_]Row{
        .{ .pc = 0, .line = 100, .column = 0 },
        // Line delta `line_base`, the cheapest: this is the pair that still fits.
        .{ .pc = max_pc_advance, .line = 100 + line_base, .column = 0 },
        // The largest in-range line delta on top of the same pc advance overflows the
        // byte, so this one takes the explicit advances.
        .{ .pc = 2 * max_pc_advance, .line = 100 + line_base + (line_range - 1), .column = 0 },
    };
    const program = try roundTrip(&rows);
    defer testing.allocator.free(program);

    // Measured per row, since what is being claimed is which row spilled, not the size
    // of the program as a whole.
    const mem = testing.allocator;
    var enc: Encoder = .{};
    defer enc.deinit(mem);
    var prev: usize = 0;
    var costs: [rows.len]usize = undefined;
    for (rows, 0..) |r, i| {
        try enc.row(mem, r);
        costs[i] = enc.bytes.items.len - prev;
        prev = enc.bytes.items.len;
    }
    // The limit advance with the cheapest line delta still packs into one byte...
    try testing.expectEqual(1, costs[1]);
    // ...and the same advance with the largest in-range line delta does not.
    try testing.expectEqual(5, costs[2]);
}

test "a column is carried until something changes it" {
    const rows = [_]Row{
        .{ .pc = 0, .line = 1, .column = 7 },
        .{ .pc = 1, .line = 2, .column = 7 },
        .{ .pc = 2, .line = 3, .column = 200 },
        .{ .pc = 3, .line = 4, .column = 0 },
    };
    const program = try roundTrip(&rows);
    defer testing.allocator.free(program);

    // Four rows at one special byte each, plus a `set_column` and its ULEB for each
    // of the three columns that differ from the one before — and 200 is the one that
    // needs two ULEB bytes.
    try testing.expectEqual(4 + (1 + 1) + (1 + 2) + (1 + 1), program.len);
}

test "lookup answers for a pc between rows and refuses one before the first" {
    const mem = testing.allocator;
    var enc: Encoder = .{};
    defer enc.deinit(mem);
    // Deliberately starting at pc 3, which leaves 0..2 unattributed.
    try enc.row(mem, .{ .pc = 3, .line = 10, .column = 0 });
    try enc.row(mem, .{ .pc = 8, .line = 11, .column = 5 });
    const program = enc.bytes.items;

    try testing.expectEqual(null, lookup(program, 0));
    try testing.expectEqual(null, lookup(program, 2));
    // Every pc from a row up to the next one belongs to that row: this is what makes
    // the coverage total without a row per pc.
    try testing.expectEqual(10, lookup(program, 3).?.line);
    try testing.expectEqual(10, lookup(program, 7).?.line);
    try testing.expectEqual(11, lookup(program, 8).?.line);
    try testing.expectEqual(5, lookup(program, 8).?.column);
    // Past the last row, which is the pc a `leave` sits at.
    try testing.expectEqual(11, lookup(program, 900).?.line);
}

test "an empty program has no position for anything" {
    try testing.expectEqual(null, lookup(&.{}, 0));
    try testing.expectEqual(null, lookup(&.{}, 42));
}

test "a truncated program stops instead of running off the end" {
    const mem = testing.allocator;
    var enc: Encoder = .{};
    defer enc.deinit(mem);
    try enc.row(mem, .{ .pc = 0, .line = 1, .column = 0 });
    try enc.row(mem, .{ .pc = 400, .line = 900, .column = 3 });

    // Every prefix has to terminate, and none may report a row past what it holds.
    // Cumulative deltas are the risk this encoding takes on: a decoder that walked
    // off a short program would read the next region as opcodes.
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

test "an unknown opcode ends the program rather than being skipped" {
    // Zero is not an opcode, and a future encoder's opcode would arrive with an
    // operand count this decoder cannot know.
    const program = [_]u8{ opcode_base, 0, opcode_base };
    var it: Iterator = .{ .program = &program };
    try testing.expect(it.next() != null);
    try testing.expectEqual(null, it.next());
}
