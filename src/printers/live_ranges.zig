const std = @import("std");
const function_mod = @import("../frontend/function.zig");
const Function = function_mod.Function;
const Interval = function_mod.Interval;
const BasicBlock = @import("../frontend/basic_block.zig").BasicBlock;
const ir = @import("../frontend/ir.zig");
const ascii = @import("ascii.zig");

/// Dumps the ascii CFG (right) with a live-range grid down the left margin.
/// One column per SSA value that is live somewhere; one row per printed line
/// (block headers and instructions). In a column:
///
///     ^  the value's live range starts on this line
///     #  the value is live across this line
///     v  the value's live range ends on this line
///        (blank when the value is dead / inside a lifetime hole)
///
/// Columns open left-to-right in the order values first become live, so a
/// column's `^` sits on the line that defines it (`vN = ...` on the right).
/// Children follow the root, depth-first — see `ascii.print`. Intervals are per
/// function, so each one gets its own grid rather than a shared numbering.
pub fn print(cfg: *Function, mem: std.mem.Allocator, w: *std.Io.Writer) !void {
    try w.print("function %{s}()\n", .{cfg.getName()});
    try printOne(cfg, mem, w);

    for (cfg.children) |child| {
        try w.print("\n", .{});
        try print(child, mem, w);
    }
}

fn printOne(cfg: *Function, mem: std.mem.Allocator, w: *std.Io.Writer) !void {
    var info = try cfg.analyze(mem);
    defer info.deinit();
    const intervals = try cfg.buildIntervals(mem, &info);
    defer {
        for (intervals) |*iv| iv.deinit(mem);
        mem.free(intervals);
    }

    var rows = try buildRows(cfg, mem);
    defer rows.deinit(mem);

    // Columns = intervals that are live somewhere, ordered by where they open.
    var cols: std.ArrayList(usize) = .empty;
    defer cols.deinit(mem);
    for (intervals, 0..) |iv, i| {
        if (iv.ranges.items.len > 0) try cols.append(mem, i);
    }
    std.mem.sort(usize, cols.items, intervals, colLessThan);

    // Chart: each live value with its raw ranges, in id order. The {from, to}
    // numbers are instruction positions — the same numbers shown as `iN` in the
    // disasm below.
    try w.print("live intervals:\n", .{});
    for (intervals) |iv| {
        if (iv.ranges.items.len == 0) continue;
        try w.print("  v{d}:", .{iv.instruction_id});
        for (iv.ranges.items, 0..) |r, k| {
            try w.print("{s} {{{d}, {d}}}", .{ if (k == 0) "" else ",", r.from, r.to });
        }
        try w.print("\n", .{});
    }
    try w.print("\n", .{});

    try w.print("live ranges: ┌ start  │ live  └ end\n\n", .{});

    // Width of the `iN` instruction-number column in the disasm.
    const num_w = 1 + idLen(cfg.insn_count);

    // Column width fits the widest value id; each column carries the id on top.
    var col_w: usize = 1;
    for (cols.items) |ci| {
        const d = idLen(intervals[ci].instruction_id);
        if (d > col_w) col_w = d;
    }

    // Header row: value ids on top of each column.
    for (cols.items) |ci| {
        var buf: [24]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{d}", .{intervals[ci].instruction_id}) catch unreachable;
        try writeRightJustified(w, s, col_w);
        try w.print(" ", .{});
    }
    try w.print("|\n", .{});

    // Width of the blank grid margin used on non-instruction lines (function
    // header, block labels, closing brace). Each column renders as col_w + 1.
    const grid_w = cols.items.len * (col_w + 1);
    // `iN` field width; block labels and `function`/`}` sit just past it, and
    // instruction bodies are indented a further 4 spaces (matching --hir).
    const label_indent = num_w + 1;

    // function %name() {
    try writeSpaces(w, grid_w);
    try w.print("| ", .{});
    try writeSpaces(w, label_indent);
    try w.print("function %{s}() {{\n", .{cfg.getName()});

    for (rows.items, 0..) |row, ri| {
        for (cols.items) |ci| {
            const iv = intervals[ci];
            const marker: []const u8 = blk: {
                if (!covers(iv, row.pos)) break :blk " ";
                const prev_live = ri > 0 and covers(iv, rows.items[ri - 1].pos);
                const next_live = ri + 1 < rows.items.len and covers(iv, rows.items[ri + 1].pos);
                break :blk if (!prev_live) "┌" else if (!next_live) "└" else "│";
            };
            // Right-justify the marker within the column so bars line up under
            // the last digit of the id, then a single-space column separator.
            try writeSpaces(w, col_w - 1);
            try w.print("{s} ", .{marker});
        }
        try w.print("| ", .{});
        switch (row.ref) {
            .header => |bb| {
                // Blank the `iN` field; block labels sit at the label indent.
                try writeSpaces(w, label_indent);
                try w.print("block{d}:", .{bb.name});
            },
            .insn => |insn| {
                // `iN` in the margin, then a 4-space indent so instruction
                // bodies nest under their block label (matching --hir).
                var buf: [24]u8 = undefined;
                const s = std.fmt.bufPrint(&buf, "i{d}", .{insn.id}) catch unreachable;
                try w.print("{s}", .{s});
                try writeSpaces(w, label_indent - s.len);
                try w.print("    ", .{});
                try ascii.printInsn(insn, w);
            },
        }
        try w.print("\n", .{});
    }

    // }
    try writeSpaces(w, grid_w);
    try w.print("| ", .{});
    try writeSpaces(w, label_indent);
    try w.print("}}\n", .{});
}

pub const Row = struct {
    pos: u64,
    ref: union(enum) {
        header: *BasicBlock,
        insn: *ir.InstructionListNode,
    },
};

/// One row per printed line, in RPO print order (== strictly increasing position,
/// since numberInsns numbers blocks in cfg.blocks order). Shared with
/// `allocation.zig`, which lays out the same rows against a different grid.
pub fn buildRows(cfg: *Function, mem: std.mem.Allocator) !std.ArrayList(Row) {
    var rows: std.ArrayList(Row) = .empty;
    errdefer rows.deinit(mem);
    for (cfg.blocks) |bb| {
        try rows.append(mem, .{ .pos = bb.from, .ref = .{ .header = bb } });
        var it = bb.instructionIter(.{});
        while (it.next()) |insn| {
            if (insn.alias != null) continue; // dead trivial phi, forwarded elsewhere
            try rows.append(mem, .{ .pos = insn.id, .ref = .{ .insn = insn } });
        }
    }
    return rows;
}

/// Inclusive in `to`, unlike `Interval.covers`. That is a display choice: it puts
/// the `v` end marker on the line of the last use rather than a line above it.
/// `allocation.zig` deliberately uses the exclusive `Interval.covers` instead, so
/// that a register handed straight from a dying value to a new def reads as reuse
/// rather than as a conflict.
fn covers(iv: Interval, pos: u64) bool {
    for (iv.ranges.items) |r| {
        if (r.from <= pos and pos <= r.to) return true;
    }
    return false;
}

fn colLessThan(intervals: []Interval, a: usize, b: usize) bool {
    const fa = intervals[a].ranges.items[0].from;
    const fb = intervals[b].ranges.items[0].from;
    if (fa != fb) return fa < fb;
    return intervals[a].instruction_id < intervals[b].instruction_id;
}

pub fn idLen(n: u64) usize {
    var d: usize = 1;
    var v = n;
    while (v >= 10) : (v /= 10) d += 1;
    return d;
}

pub fn writeRightJustified(w: *std.Io.Writer, s: []const u8, width: usize) !void {
    try writeSpaces(w, width - s.len);
    try w.print("{s}", .{s});
}

pub fn writeSpaces(w: *std.Io.Writer, n: usize) !void {
    var i = n;
    while (i > 0) : (i -= 1) try w.print(" ", .{});
}
