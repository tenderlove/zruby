//! Layout rules: the whitespace between tokens. Each sets token gaps; none
//! changes a token's meaning.

const std = @import("std");
const c = @import("prism_c");
const tree = @import("tree.zig");
const Rules = @import("rules.zig").Rules;
const Token = tree.Token;
const Tree = tree.Tree;

const spacing = @import("spacing.zig");
const operators = @import("operators.zig");
const blanklines = @import("blanklines.zig");
const indent = @import("indent.zig");
const Lines = @import("lines.zig").Lines;

pub fn run(t: *Tree, rules: Rules) !void {
    const lines = try Lines.init(t.arena, t);
    try spacing.run(t, rules, &lines);
    if (rules.space_operators) try operators.run(t, &lines);
    if (rules.extra_spacing) try spacing.extraSpacing(t);
    try blanklines.run(t, rules);
    // Spacing and blank lines moved tokens: indentation reads them afresh.
    const now = try Lines.init(t.arena, t);
    try indent.run(t, rules, &now);
    if (rules.squiggly_heredocs) try @import("heredocs.zig").run(t);
    if (rules.trailing_whitespace) try trailingWhitespace(t);
    if (rules.final_newline) try finalNewline(t);
}

/// Whether a gap holds a `\` line continuation, which no rule may touch.
pub fn continued(gap: []const u8) bool {
    return std.mem.indexOfScalar(u8, gap, '\\') != null;
}

fn trailingWhitespace(t: *Tree) !void {
    var tok = t.head;
    while (tok) |x| : (tok = x.next) {
        if (x.deleted) continue;
        switch (x.kind) {
            c.PM_TOKEN_NEWLINE, c.PM_TOKEN_IGNORED_NEWLINE => {
                if (!continued(x.gap)) x.gap = "";
            },
            c.PM_TOKEN_COMMENT, c.PM_TOKEN_EMBDOC_BEGIN, c.PM_TOKEN_EMBDOC_LINE, c.PM_TOKEN_EMBDOC_END => {
                x.text = try trimLine(t.arena, x.text);
            },
            else => {},
        }
    }
    if (!endsInData(t)) t.tail = std.mem.trimEnd(u8, t.tail, " \t");
}

/// A line's text without the spaces before its newline.
fn trimLine(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    const nl = std.mem.endsWith(u8, text, "\n");
    const body = std.mem.trimEnd(u8, text[0 .. text.len - @intFromBool(nl)], " \t");
    if (body.len + @intFromBool(nl) == text.len) return text;
    if (!nl) return body;
    return std.mem.concat(arena, u8, &.{ body, "\n" });
}

fn last(t: *const Tree) ?*Token {
    var tok = t.head orelse return null;
    while (tok.next) |n| tok = n;
    return if (tok.deleted) tok.previous() else tok;
}

fn endsInData(t: *const Tree) bool {
    const l = last(t) orelse return false;
    return l.kind == c.PM_TOKEN___END__;
}

/// One newline ends the file: no blank lines after the last line, and none
/// missing.
fn finalNewline(t: *Tree) !void {
    if (endsInData(t)) return;
    while (last(t)) |l| {
        if (!l.isBlank()) break;
        l.remove();
    }
    if (std.mem.trim(u8, t.tail, " \t\n").len == 0) {
        const l = last(t) orelse {
            t.tail = "";
            return;
        };
        t.tail = if (l.endsLine()) "" else "\n";
    }
}
