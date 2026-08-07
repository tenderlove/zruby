const std = @import("std");
const function_mod = @import("../frontend/function.zig");
const Function = function_mod.Function;
const Interval = function_mod.Interval;
const regalloc = @import("../backends/regalloc.zig");
const ascii = @import("ascii.zig");
const live_ranges = @import("live_ranges.zig");

const Row = live_ranges.Row;
const buildRows = live_ranges.buildRows;
const idLen = live_ranges.idLen;
const writeSpaces = live_ranges.writeSpaces;
const writeRightJustified = live_ranges.writeRightJustified;

/// Runs `linearScan` over the function's intervals and dumps the result: a summary
/// of how much of the register file and stack got used, the per-value assignments,
/// then the ascii CFG with a **register-file grid** down the left margin — one
/// column per register, each cell naming the value that occupies it on that line.
///
/// The grid is the point. `--live-ranges` shows one column per *value*, which tells
/// you about pressure; this shows one column per *register*, which tells you what
/// the allocator did with it. Reuse of a register across a lifetime hole shows up as
/// two different ids in one column, and a genuine conflict shows up as `!`.
///
/// `num_regs` is the allocatable count, and it is worth sweeping. Large enough and
/// nothing spills, so you see pure packing; small enough and `ALLOCATEBLOCKEDREG`
/// runs and you see which values it decides to evict.
///
/// **This grid and `--live-ranges` disagree at range boundaries, on purpose.** An
/// operand read at position p has its range end at p *exclusive*, so that p's own
/// output can reuse the register — that is what lets `i46 v46 = call v26, ...` put
/// v46 in the register v26 just vacated. `--live-ranges` prints its `v` end marker
/// on p's row anyway, since for reading pressure off the page you want the marker on
/// the last line that mentions the value. This printer uses the allocator's own
/// exclusive test instead, because here the boundary is the interesting part: a
/// register really is free at p, and printing it as occupied would hide every reuse
/// and make `!` unreliable. The visible consequence is that the row for a value's
/// last use shows its register as already belonging to something else — e.g.
/// `i34 brif v32` leaves v32's column blank.
/// Children follow the root, depth-first — see `ascii.print`. Each function is
/// allocated separately, which is the point: `num_regs` is a per-function budget, so a
/// method body that spills while its caller does not is exactly what you want to see.
pub fn print(cfg: *Function, mem: std.mem.Allocator, num_regs: usize, w: *std.Io.Writer) !void {
    try w.print("function %{s}()\n", .{cfg.getName()});
    try printOne(cfg, mem, num_regs, w);

    for (cfg.children) |child| {
        try w.print("\n", .{});
        try print(child, mem, num_regs, w);
    }
}

fn printOne(cfg: *Function, mem: std.mem.Allocator, num_regs: usize, w: *std.Io.Writer) !void {
    var info = try cfg.analyze(mem);
    defer info.deinit();
    const intervals = try cfg.buildIntervals(mem, &info);
    defer {
        for (intervals) |*iv| iv.deinit(mem);
        mem.free(intervals);
    }

    try regalloc.linearScan(mem, intervals, num_regs);

    // Registers actually touched, which is what a prologue would have to preserve,
    // and the stack slots handed out. Both are numbers a function's metadata would
    // carry; see docs/register-model.md.
    var width: usize = 0;
    var slots: usize = 0;
    for (intervals) |iv| {
        if (iv.assigned) |reg| width = @max(width, reg + 1);
        if (iv.spill_slot) |slot| slots = @max(slots, slot + 1);
    }

    try w.print("allocation: {d} of {d} registers used, {d} spill slot(s)\n\n", .{ width, num_regs, slots });

    for (intervals) |iv| {
        if (iv.ranges.items.len == 0) continue;
        try w.print("  v{d} -> ", .{iv.instruction_id});
        if (iv.assigned) |reg| {
            try w.print("r{d}", .{reg});
        } else if (iv.spill_slot) |slot| {
            try w.print("stack[{d}]", .{slot});
        } else {
            // Neither a register nor a slot: the scan skipped it, which it only
            // does for intervals with no ranges. Reaching here is a bug.
            try w.print("?? UNASSIGNED", .{});
        }
        for (iv.ranges.items, 0..) |r, k| {
            try w.print("{s} {{{d}, {d}}}", .{ if (k == 0) "  " else ",", r.from, r.to });
        }
        if (iv.uses.items.len > 0) {
            try w.print("  uses:", .{});
            for (iv.uses.items) |u| try w.print(" {d}", .{u.pos});
        }
        try w.print("\n", .{});
    }

    if (width == 0) return; // nothing got a register; the grid would be empty
    try w.print("\nregister file: value in each register, ! if two values collide\n\n", .{});

    var rows = try buildRows(cfg, mem);
    defer rows.deinit(mem);

    // Width of the `iN` instruction-number column in the disasm.
    const num_w = 1 + idLen(cfg.insn_count);

    // Columns must fit both the widest value id and the widest `rN` header.
    var col_w = 1 + idLen(width - 1);
    for (intervals) |iv| {
        if (iv.assigned == null) continue;
        col_w = @max(col_w, idLen(iv.instruction_id));
    }

    // Header row: register names on top of each column.
    for (0..width) |r| {
        var buf: [24]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "r{d}", .{r}) catch unreachable;
        try writeRightJustified(w, s, col_w);
        try w.print(" ", .{});
    }
    try w.print("|\n", .{});

    const grid_w = width * (col_w + 1);
    const label_indent = num_w + 1;

    try writeSpaces(w, grid_w);
    try w.print("| ", .{});
    try writeSpaces(w, label_indent);
    try w.print("function %{s}() {{\n", .{cfg.getName()});

    for (rows.items) |row| {
        for (0..width) |r| {
            // `Interval.covers` is exclusive in `to`, matching what the allocator
            // itself used to decide these assignments. So a register passed from a
            // value dying at position p to a value defined at p reads as two ids in
            // consecutive rows, and anything printing `!` is a real conflict rather
            // than an off-by-one at a boundary.
            var occupant: ?u64 = null;
            var collision = false;
            for (intervals) |*iv| {
                if (iv.assigned != r) continue;
                if (!iv.covers(row.pos)) continue;
                if (occupant != null) collision = true;
                occupant = iv.instruction_id;
            }

            var buf: [24]u8 = undefined;
            const cell: []const u8 = if (collision)
                "!"
            else if (occupant) |id|
                std.fmt.bufPrint(&buf, "{d}", .{id}) catch unreachable
            else
                "";
            try writeRightJustified(w, cell, col_w);
            try w.print(" ", .{});
        }
        try w.print("| ", .{});
        switch (row.ref) {
            .header => |bb| {
                try writeSpaces(w, label_indent);
                try w.print("block{d}:", .{bb.name});
            },
            .insn => |insn| {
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

    try writeSpaces(w, grid_w);
    try w.print("| ", .{});
    try writeSpaces(w, label_indent);
    try w.print("}}\n", .{});
}
