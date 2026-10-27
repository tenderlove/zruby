//! Heredoc bodies: indented two past the line their opener is on. Runs after
//! indentation, which may have moved that line.

const std = @import("std");
const c = @import("prism_c");
const tree = @import("tree.zig");
const lines = @import("lines.zig");
const Tree = tree.Tree;
const Node = tree.Node;

pub fn run(t: *Tree) !void {
    for (t.heredocs) |h| try heredoc(t, h);
}

/// A heredoc body indented two past its opener's line: `<<~` bodies move
/// there, since `<<~` strips the common indentation anyway; flush-left
/// `<<-`/`<<` bodies become `<<~` ones. A `<<-` body already indented stays,
/// since `<<~` would strip its indentation too.
fn heredoc(t: *Tree, node: *Node) !void {
    if (node.body_end == 0) return;
    const open = node.firstLive() orelse return;
    if (!std.mem.startsWith(u8, open.text, "<<")) return;
    const squiggly = std.mem.startsWith(u8, open.text, "<<~");
    // From the start of the body's first line to the terminator's line.
    const start: u32 = if (std.mem.lastIndexOfScalar(u8, t.src[0..node.body_start], '\n')) |i| @intCast(i + 1) else 0;
    const all = t.src[start..node.body_end];
    const end: u32 = start + @as(u32, @intCast((std.mem.lastIndexOfScalar(u8, all[0 .. all.len - 1], '\n') orelse return) + 1));
    const body = t.src[start..end];
    // `\` ends a line only where the heredoc interpolates, not in `<<'X'`.
    const literal = std.mem.indexOfScalar(u8, open.text, '\'') != null;
    if (std.mem.indexOfScalar(u8, body, '\t') != null or (!literal and std.mem.indexOf(u8, body, "\\\n") != null)) return;
    var min: usize = std.math.maxInt(usize);
    var it = std.mem.splitScalar(u8, body[0 .. body.len - 1], '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const ind = line.len - std.mem.trimStart(u8, line, " ").len;
        if (ind == line.len) return; // whitespace-only: `<<~` would strip it
        min = @min(min, ind);
    }
    if (min == std.math.maxInt(usize)) return;
    // The opener's line as indentation left it.
    var first = open;
    while (!first.startsLine()) first = first.previous() orelse break;
    const want = lines.indentWidth(first.gap) + 2;
    if (min == want) return;
    if (!squiggly and (min != 0 or min > want)) return;
    const shift: isize = @as(isize, @intCast(want)) - @as(isize, @intCast(min));
    if (!squiggly) {
        open.text = try std.mem.concat(t.arena, u8, &.{ "<<~", open.text[if (open.text[2] == '-') 3 else 2..] });
        // Indentation passed it by as a `<<` terminator; line it up now.
        for (node.tokens.items) |x| {
            if (x.kind != c.PM_TOKEN_HEREDOC_END) continue;
            const ind = try t.arena.alloc(u8, want - 2);
            @memset(ind, ' ');
            x.text = try std.mem.concat(t.arena, u8, &.{ ind, std.mem.trimStart(u8, x.text, " ") });
        }
    }
    // Pad every non-empty line, in whichever gap or text it starts.
    var tok = t.from(start);
    while (tok) |x| : (tok = x.next) {
        if (x.pos >= end) break;
        if (x.deleted) continue;
        x.gap = try shiftLines(t, x.gap, x.pos - @as(u32, @intCast(x.gap.len)), start, end, shift, !squiggly);
        x.text = try shiftLines(t, x.text, x.pos, start, end, shift, !squiggly);
    }
}

/// `s`, which sits at `pos` in the source, with each non-empty line that
/// starts in `[start, end)` moved right by `shift` spaces, or left; empty
/// lines too with `pad_empty`, as RuboCop pads them converting to `<<~`.
fn shiftLines(t: *Tree, s: []const u8, pos: u32, start: u32, end: u32, shift: isize, pad_empty: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var changed = false;
    var skip: usize = 0;
    for (s, 0..) |ch, i| {
        const at = pos + @as(u32, @intCast(i));
        const line_start = at == start or (at > start and t.src[at - 1] == '\n');
        if (at >= start and at < end and line_start and (ch != '\n' or (pad_empty and shift > 0))) {
            changed = true;
            if (shift > 0) {
                try out.appendNTimes(t.arena, ' ', @intCast(shift));
            } else {
                skip = @intCast(-shift);
            }
        }
        if (skip > 0 and ch == ' ') {
            skip -= 1;
            continue;
        }
        skip = 0;
        try out.append(t.arena, ch);
    }
    return if (changed) out.items else s;
}
