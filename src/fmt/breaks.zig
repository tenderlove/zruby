//! Rules that add or remove line breaks. They run before layout, so the lines
//! they make are placed by the indentation rule like any other.

const std = @import("std");
const c = @import("prism_c");
const tree = @import("tree.zig");
const Rules = @import("rules.zig").Rules;
const Token = tree.Token;
const Tree = tree.Tree;
const Node = tree.Node;

pub fn run(t: *Tree, rules: Rules) !void {
    if (rules.split_semicolons) try splitSemicolons(t, t.root);
    if (rules.expanded_methods) try expandMethods(t, t.root);
    if (!rules.line_breaks) return;
    emptyComments(t);
    try walk(t, t.root);
}

/// `a; b` → two lines.
fn splitSemicolons(t: *Tree, node: *Node) !void {
    if (node.rewritten) return;
    for (node.children.items) |ch| try splitSemicolons(t, ch);
    if (node.kind != c.PM_STATEMENTS_NODE) return;
    const items = node.children.items;
    if (items.len < 2) return;
    // `begin a; b end` on one line stays.
    if (node.parent) |b| if (b.kind == c.PM_BEGIN_NODE) {
        const n = as(c.pm_begin_node_t, b);
        if (t.atLoc(n.begin_keyword_loc)) |kw| if (t.atLoc(n.end_keyword_loc)) |end| if (kw.sameLine(end)) return;
    };
    var split = false;
    for (items[0 .. items.len - 1], items[1..]) |a, b| {
        const last = a.lastLive() orelse continue;
        const semi = last.after() orelse continue;
        if (semi.kind != c.PM_TOKEN_SEMICOLON) continue;
        const next = semi.after() orelse continue;
        if (b.firstLive() != next) continue;
        try breakBefore(t, next);
        split = true;
    }
    // A one-line def opens up too: `def a; b; c end` → three lines and `end`.
    const def = node.parent orelse return;
    // `if a then b; c end`: `end` on a line of its own.
    if (split) {
        const end_loc: ?c.pm_location_t = switch (def.kind) {
            c.PM_IF_NODE => as(c.pm_if_node_t, def).end_keyword_loc,
            c.PM_UNLESS_NODE => as(c.pm_unless_node_t, def).end_keyword_loc,
            c.PM_WHILE_NODE => as(c.pm_while_node_t, def).end_keyword_loc,
            c.PM_UNTIL_NODE => as(c.pm_until_node_t, def).end_keyword_loc,
            else => null,
        };
        if (end_loc) |loc| if (t.atLoc(loc)) |end| if (!end.startsLine()) try breakBefore(t, end);
    }
    if (!split or def.kind != c.PM_DEF_NODE) return;
    const d = as(c.pm_def_node_t, def);
    if (items[0].firstLive()) |first| if (!first.startsLine()) try breakBefore(t, first);
    if (t.atLoc(d.end_keyword_loc)) |end| if (!end.startsLine()) try breakBefore(t, end);
}

/// `def a; 1; end` and `def a; end` over several lines: the body on its own
/// lines, `end` on its own. Endless defs stay.
fn expandMethods(t: *Tree, node: *Node) !void {
    if (node.rewritten) return;
    for (node.children.items) |ch| try expandMethods(t, ch);
    if (node.kind != c.PM_DEF_NODE or node.pm == null) return;
    const d = as(c.pm_def_node_t, node);
    const end = t.atLoc(d.end_keyword_loc) orelse return;
    const kw = t.atLoc(d.def_keyword_loc) orelse return;
    if (!kw.sameLine(end)) return;
    if (node.child(d.body)) |body| {
        if (body.kind != c.PM_STATEMENTS_NODE) return; // a body with `rescue`
        if (body.children.items[0].firstLive()) |first| if (!first.startsLine()) try breakBefore(t, first);
    }
    if (!end.startsLine()) {
        try breakBefore(t, end);
        // `def a; end # note`: the note goes above the def.
        const after = end.after() orelse return;
        if (after.kind != c.PM_TOKEN_COMMENT) return;
        const first = node.firstLive() orelse return;
        if (!first.startsLine()) return;
        t.moveBefore(after, first);
        after.gap = first.gap;
        _ = try t.insertBefore(first, c.PM_TOKEN_NEWLINE, "\n", "");
    }
}

/// A line break before `tok`, in place of a `;` or a space.
fn breakBefore(t: *Tree, tok: *Token) !void {
    if (tok.previous()) |p| if (p.kind == c.PM_TOKEN_SEMICOLON) p.remove();
    tok.gap = "";
    _ = try t.insertBefore(tok, c.PM_TOKEN_NEWLINE, "\n", "");
    t.rebuild = true;
}

fn as(comptime T: type, node: *const Node) *const T {
    return @ptrCast(@alignCast(node.pm.?));
}

fn walk(t: *Tree, node: *Node) !void {
    // Rewritten: it and what's in it wait for the rebuild.
    if (node.rewritten) return;
    for (node.children.items) |child| try walk(t, child);
    if (node.pm == null) return;
    switch (node.kind) {
        c.PM_IF_NODE, c.PM_UNLESS_NODE, c.PM_WHILE_NODE, c.PM_UNTIL_NODE => conditionPosition(t, node),
        c.PM_BLOCK_NODE, c.PM_LAMBDA_NODE => try blockLayout(t, node),
        c.PM_ELSE_NODE => {
            // `else x` over several lines: `x` on a line of its own.
            const kw = t.atLoc(as(c.pm_else_node_t, node).else_keyword_loc) orelse return;
            if (!std.mem.eql(u8, kw.text, "else")) return;
            // An `if`'s, not a `case`'s, and not after `then`.
            const owner = node.parent orelse return;
            const then_loc = switch (owner.kind) {
                c.PM_IF_NODE => as(c.pm_if_node_t, owner).then_keyword_loc,
                c.PM_UNLESS_NODE => as(c.pm_unless_node_t, owner).then_keyword_loc,
                else => return,
            };
            if (then_loc.length != 0) return;
            const st = node.child(as(c.pm_else_node_t, node).statements) orelse return;
            const first = st.firstLive() orelse return;
            const end = t.atLoc(as(c.pm_else_node_t, node).end_keyword_loc) orelse return;
            const after = kw.after() orelse return;
            if (after.kind == c.PM_TOKEN_COMMENT) return;
            if (kw.sameLine(first) and !kw.sameLine(end) and first.kind != c.PM_TOKEN_COMMENT) try breakBefore(t, first);
        },
        c.PM_BEGIN_NODE => {
            // `begin` over several lines ends on a line of its own.
            const n = as(c.pm_begin_node_t, node);
            const kw = t.atLoc(n.begin_keyword_loc) orelse return;
            const end = t.atLoc(n.end_keyword_loc) orelse return;
            if (!kw.sameLine(end) and !end.startsLine()) try breakBefore(t, end);
        },
        c.PM_ARRAY_NODE => {
            const n = as(c.pm_array_node_t, node);
            try braces(t, t.atLoc(n.opening_loc), t.atLoc(n.closing_loc), node);
        },
        c.PM_HASH_NODE => {
            const n = as(c.pm_hash_node_t, node);
            try braces(t, t.atLoc(n.opening_loc), t.atLoc(n.closing_loc), node);
        },
        c.PM_CALL_NODE => {
            const n = as(c.pm_call_node_t, node);
            if (node.child(n.arguments)) |args| try braces(t, t.atLoc(n.opening_loc), t.atLoc(n.closing_loc), args);
            try leadingDot(t, t.atLoc(n.call_operator_loc));
        },
        c.PM_DEF_NODE => {
            const n = as(c.pm_def_node_t, node);
            if (node.child(n.parameters)) |ps| try braces(t, t.atLoc(n.lparen_loc), t.atLoc(n.rparen_loc), ps);
        },
        else => {},
    }
}

/// Multi-line brackets close the way they open: on the last element's line
/// when the first element is on the opening line, else on a line of their
/// own.
fn braces(t: *Tree, open_: ?*Token, close_: ?*Token, list: *const Node) !void {
    const open = open_ orelse return;
    const close = close_ orelse return;
    if (open.text.len > 1 and open.text[0] == '%') return percentBraces(t, open, close);
    if (open.text.len != 1 or open.sameLine(close)) return;
    if (list.children.items.len == 0) return;
    const first = list.children.items[0].firstLive() orelse return;
    const last = list.children.items[list.children.items.len - 1].lastLive() orelse return;
    if (open.sameLine(first)) {
        if (!close.startsLine()) return;
        // Only line breaks between the last element and the closer.
        var x = last.after();
        while (x) |y| : (x = y.after()) {
            if (y == close) break;
            if (!y.isNewline()) return;
        }
        x = last.after();
        while (x) |y| : (x = y.after()) {
            if (y == close) break;
            y.remove();
        }
        close.gap = "";
        t.rebuild = true;
    } else if (!close.startsLine()) {
        try breakBefore(t, close);
    }
}

/// `%w[` arrays close the way they open: on the last word's line when the
/// first word is on the opening line.
fn percentBraces(t: *Tree, open: *Token, close: *Token) !void {
    const first_sep = open.after() orelse return;
    const last_sep = close.previous() orelse return;
    const opens_on_line = !(first_sep.kind == c.PM_TOKEN_WORDS_SEP and std.mem.indexOfScalar(u8, first_sep.text, '\n') != null);
    const closes_own_line = last_sep.kind == c.PM_TOKEN_WORDS_SEP and std.mem.indexOfScalar(u8, last_sep.text, '\n') != null;
    if (first_sep == close) return;
    if (opens_on_line and closes_own_line) {
        last_sep.remove();
        t.rebuild = true;
    } else if (!opens_on_line and !closes_own_line) {
        _ = try t.insertBefore(close, c.PM_TOKEN_WORDS_SEP, "\n", "");
        t.rebuild = true;
    }
}

/// `foo.\n  bar` → `foo\n  .bar`.
fn leadingDot(t: *Tree, dot_: ?*Token) !void {
    const dot = dot_ orelse return;
    if (!std.mem.eql(u8, dot.text, ".") and !std.mem.eql(u8, dot.text, "&.")) return;
    var nl = dot.after() orelse return;
    // `a.  # note` / `b` → `a  # note` / `.b`.
    if (nl.kind == c.PM_TOKEN_COMMENT) nl = nl.after() orelse return;
    if (!nl.isNewline()) return;
    var name = nl.after() orelse return;
    while (name.isNewline()) name = name.after() orelse return;
    if (name.kind == c.PM_TOKEN_COMMENT) return;
    t.moveBefore(dot, name);
    dot.gap = name.gap;
    name.gap = "";
    t.rebuild = true;
}

fn isEmptyComment(tok: *const Token) bool {
    return tok.kind == c.PM_TOKEN_COMMENT and std.mem.eql(u8, std.mem.trimEnd(u8, tok.text, " \t\r\n"), "#");
}

/// Whether the line holding `tok` is only a comment.
fn commentOnly(tok: ?*const Token) bool {
    const x = tok orelse return false;
    return x.kind == c.PM_TOKEN_COMMENT and x.startsLine();
}

/// A bare `#` goes, unless it's a margin or border in a block of comments.
fn emptyComments(t: *Tree) void {
    var tok = t.head;
    while (tok) |x| : (tok = x.next) {
        if (x.deleted or !isEmptyComment(x)) continue;
        if (!x.startsLine()) {
            x.remove();
            t.rebuild = true;
            continue;
        }
        const nl = x.after();
        var above = if (x.previous()) |p| p.ownLineComment() else null;
        // A magic comment above isn't a comment block's.
        if (above) |a| if (@import("blanklines.zig").isMagic(a.text)) {
            above = null;
        };
        const below = if (nl) |n| n.after() else null;
        if (above != null or commentOnly(below)) continue;
        x.remove();
        if (nl) |n| if (n.isNewline()) n.remove();
        t.rebuild = true;
    }
}

/// `if\n  x` → `if x`.
fn conditionPosition(t: *Tree, node: *Node) void {
    const kw_loc, const pred = switch (node.kind) {
        c.PM_IF_NODE => .{ as(c.pm_if_node_t, node).if_keyword_loc, as(c.pm_if_node_t, node).predicate },
        c.PM_UNLESS_NODE => .{ as(c.pm_unless_node_t, node).unless_keyword_loc, as(c.pm_unless_node_t, node).predicate },
        c.PM_WHILE_NODE => .{ as(c.pm_while_node_t, node).while_keyword_loc, as(c.pm_while_node_t, node).predicate },
        else => .{ as(c.pm_until_node_t, node).until_keyword_loc, as(c.pm_until_node_t, node).predicate },
    };
    const kw = t.atLoc(kw_loc) orelse return;
    // Modifier forms put the keyword after the body.
    if (node.start < kw_loc.start) return;
    const p = node.child(pred) orelse return;
    const first = p.firstLive() orelse return;
    if (kw.sameLine(first)) return;
    var x = kw.after();
    while (x) |y| : (x = y.after()) {
        if (y == first) break;
        if (!y.isNewline()) return;
    }
    x = kw.after();
    while (x) |y| : (x = y.after()) {
        if (y == first) break;
        y.remove();
    }
    first.gap = " ";
    t.rebuild = true;
}

/// A block over several lines has its body on a line of its own, and its
/// `end` or `}` too.
fn blockLayout(t: *Tree, node: *Node) !void {
    const open_loc, const close_loc, const params, const body = if (node.kind == c.PM_BLOCK_NODE)
        .{ as(c.pm_block_node_t, node).opening_loc, as(c.pm_block_node_t, node).closing_loc, as(c.pm_block_node_t, node).parameters, as(c.pm_block_node_t, node).body }
    else
        .{ as(c.pm_lambda_node_t, node).opening_loc, as(c.pm_lambda_node_t, node).closing_loc, as(c.pm_lambda_node_t, node).parameters, as(c.pm_lambda_node_t, node).body };
    const open = t.atLoc(open_loc) orelse return;
    const close = t.atLoc(close_loc) orelse return;
    if (open.sameLine(close)) return;
    // Where the body may start: after `do`/`{` and the block's parameters.
    var head = open;
    if (node.child(params)) |ps| {
        if (ps.lastLive()) |l| {
            if (l.pos > head.pos) head = l;
        }
    }
    if (!open.sameLine(head)) {
        // `{` / `|a|` on the next line: the parameters move up.
        const ps = node.child(params) orelse return;
        const first = ps.firstLive() orelse return;
        if (!first.isOpenParen() and first.kind != c.PM_TOKEN_PIPE) return;
        var tok = open.after();
        while (tok) |x| : (tok = x.after()) {
            if (x == first) break;
            if (!x.isNewline()) return;
        }
        tok = open.after();
        while (tok) |x| : (tok = x.after()) {
            if (x == first) break;
            x.remove();
        }
        first.gap = " ";
        t.rebuild = true;
        return;
    }
    if (node.child(body)) |b| {
        if (b.firstLive()) |f| {
            // An implicit `begin` (a body with `rescue`) starts at `do`.
            if (f.pos > head.pos and head.sameLine(f) and f != close and f.kind != c.PM_TOKEN_COMMENT) {
                // `{ a } # note` opening up: the note stays on the first line.
                const one_line = std.mem.indexOfScalar(u8, t.src[open.pos..close.pos], '\n') == null;
                const note = if (close.after()) |x| if (x.kind == c.PM_TOKEN_COMMENT and one_line and !std.mem.containsAtLeast(u8, x.gap, 1, "\n")) x else null else null;
                try breakBefore(t, f);
                if (note) |cm| if (f.previous()) |nl| {
                    t.moveBefore(cm, nl);
                    cm.gap = " ";
                };
            }
        }
    }
    if (!close.startsLine()) try breakBefore(t, close);
}
