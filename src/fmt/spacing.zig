//! Spacing rules: the gaps between tokens on a line.

const std = @import("std");
const c = @import("prism_c");
const tree = @import("tree.zig");
const Rules = @import("rules.zig").Rules;
const Token = tree.Token;
const Tree = tree.Tree;
const Node = tree.Node;
const Lines = @import("lines.zig").Lines;
const operators = @import("operators.zig");

pub fn run(t: *Tree, rules: Rules, lines: *const Lines) !void {
    var tok = t.head;
    while (tok) |x| : (tok = x.next) {
        if (x.deleted) continue;
        switch (x.kind) {
            c.PM_TOKEN_COMMA => if (rules.space_comma) comma(x),
            c.PM_TOKEN_LABEL, c.PM_TOKEN_LABEL_END => if (rules.space_comma) label(x),
            c.PM_TOKEN_SEMICOLON => {
                if (rules.space_semicolon) spaceAfter(x);
                if (rules.tight_spacing) noSpace(x);
            },
            c.PM_TOKEN_EMBEXPR_BEGIN => if (rules.tight_spacing) interpolation(x),
            c.PM_TOKEN_COMMENT => if (rules.space_comment) try comment(t, x, rules.rbs_comments),
            c.PM_TOKEN_PARENTHESIS_LEFT,
            c.PM_TOKEN_PARENTHESIS_LEFT_GROUPING,
            c.PM_TOKEN_PARENTHESIS_LEFT_PARENTHESES,
            => if (rules.space_parens) noSpaceAfter(x),
            c.PM_TOKEN_PARENTHESIS_RIGHT => if (rules.space_parens) noSpace(x),
            else => if (rules.space_keyword and isKeyword(x.kind)) keyword(x),
        }
    }
    try walk(t, rules, lines, t.root);
    if (rules.tight_spacing) continuations(t);
}

/// `x +\` → `x + \`: one space before a line continuation.
fn continuations(t: *Tree) void {
    var tok = t.head;
    while (tok) |x| : (tok = x.next) {
        if (x.deleted) continue;
        const i = std.mem.indexOfScalar(u8, x.gap, '\\') orelse continue;
        const p = x.previous() orelse continue;
        if (p.endsLine()) continue;
        if (i == 1 and x.gap[0] == ' ') continue;
        x.gap = std.mem.concat(t.arena, u8, &.{ " ", x.gap[i..] }) catch return;
    }
}

/// `#{ x }` → `#{x}` on one line.
fn interpolation(open: *Token) void {
    var depth: usize = 0;
    var tok = open.after();
    var close: ?*Token = null;
    while (tok) |x| : (tok = x.after()) {
        if (x.kind == c.PM_TOKEN_EMBEXPR_BEGIN) depth += 1;
        if (x.kind == c.PM_TOKEN_EMBEXPR_END) {
            if (depth == 0) {
                close = x;
                break;
            }
            depth -= 1;
        }
    }
    const cl = close orelse return;
    if (!open.sameLine(cl)) return;
    noSpaceAfter(open);
    noSpace(cl);
}

/// More than one space between tokens becomes one; indentation and the space
/// before a trailing comment stay.
pub fn extraSpacing(t: *Tree) !void {
    var keep: std.AutoHashMapUnmanaged(*Token, void) = .empty;
    try unalignedPairs(t, t.root, &keep);
    var tok = t.head;
    while (tok) |x| : (tok = x.next) {
        if (x.deleted or x.gap.len < 2 or x.kind == c.PM_TOKEN_COMMENT) continue;
        if (!x.hasFreeGap() or x.isLineEnd()) continue;
        if (keep.contains(x)) continue;
        x.gap = " ";
    }
}

/// A hash over several lines whose first pair shares its line with what
/// comes before: RuboCop can't line its keys up, and leaves the spacing
/// inside the pairs after the first.
fn unalignedPairs(t: *Tree, node: *Node, keep: *std.AutoHashMapUnmanaged(*Token, void)) !void {
    for (node.children.items) |ch| try unalignedPairs(t, ch, keep);
    if (node.kind != c.PM_HASH_NODE and node.kind != c.PM_KEYWORD_HASH_NODE) return;
    // Arguments only; RuboCop lines other hashes up.
    if (node.kind == c.PM_HASH_NODE) if (node.parent) |p| if (p.kind != c.PM_ARGUMENTS_NODE) return;
    const items = node.children.items;
    if (items.len < 2) return;
    const first = items[0].firstLive() orelse return;
    if (first.startsLine()) return;
    const last = items[items.len - 1].firstLive() orelse return;
    if (first.sameLine(last)) return;
    for (items[1..], 1..) |pair, i| {
        if (pair.kind != c.PM_ASSOC_NODE or pair.children.items.len != 2) continue;
        const key_last = pair.children.items[0].lastLive() orelse continue;
        const value_first = pair.children.items[1].firstLive() orelse continue;
        // A `=>` keeps its spaces only lined up with a neighbour's.
        if (rocket(pair)) |op| {
            const near = [_]?*const Node{ items[i - 1], if (i + 1 < items.len) items[i + 1] else null };
            // Only lines that move together stay aligned: not the first.
            const aligned = for (near) |n| {
                const nn = n orelse continue;
                if (nn == items[0]) continue;
                const o = rocket(nn) orelse continue;
                if (o.line != op.line and o.col == op.col) break true;
            } else false;
            if (!aligned) continue;
        }
        var y = key_last.next;
        while (y) |z| : (y = z.next) {
            if (!z.deleted) try keep.put(t.arena, z, {});
            if (z == value_first) break;
        }
    }
}

fn walk(t: *Tree, rules: Rules, lines: *const Lines, node: *Node) !void {
    for (node.children.items) |child| try walk(t, rules, lines, child);
    // A node a rule made has no Prism fields to read.
    if (node.pm == null) return;
    switch (node.kind) {
        c.PM_CALL_NODE => {
            if (rules.space_first_arg) firstArg(node, lines);
            if (rules.space_arrays) referenceBrackets(t, node);
        },
        c.PM_ARRAY_NODE => if (rules.space_arrays) {
            const a: *const c.pm_array_node_t = @ptrCast(@alignCast(node.pm.?));
            arrayBrackets(t, a.opening_loc, a.closing_loc, rules.array_inside == .space);
            percentArray(t, a.opening_loc, a.closing_loc);
        },
        c.PM_ARRAY_PATTERN_NODE => if (rules.space_arrays) {
            const a: *const c.pm_array_pattern_node_t = @ptrCast(@alignCast(node.pm.?));
            arrayBrackets(t, a.opening_loc, a.closing_loc, rules.array_inside == .space);
        },
        c.PM_BLOCK_NODE => if (rules.space_braces) blockBraces(t, node, rules.empty_block),
        c.PM_LAMBDA_NODE => {
            if (rules.space_braces) blockBraces(t, node, rules.empty_block);
            if (rules.space_arrays) lambdaArrow(node);
        },
        c.PM_HASH_NODE, c.PM_HASH_PATTERN_NODE => if (rules.space_braces) hashBraces(node, rules.hash_inside == .space),
        c.PM_BLOCK_PARAMETERS_NODE => if (rules.block_params) blockParams(t, node),
        c.PM_OPTIONAL_PARAMETER_NODE => if (rules.space_default) defaultEquals(t, node),
        else => {},
    }
    if (rules.tight_spacing) tight(t, node);
}

/// The spaces Standard removes: `def foo (a)`, `! x`, `a . b`, `A:: B`,
/// `%w( a )`, `1 .. 2`.
fn tight(t: *Tree, node: *Node) void {
    switch (node.kind) {
        c.PM_DEF_NODE => {
            const d: *const c.pm_def_node_t = @ptrCast(@alignCast(node.pm.?));
            if (t.atLoc(d.lparen_loc)) |open| noSpace(open);
        },
        c.PM_CALL_NODE => {
            const call: *const c.pm_call_node_t = @ptrCast(@alignCast(node.pm.?));
            if (std.mem.eql(u8, node.value, "!") and call.message_loc.length == 1 and call.receiver != null) {
                if (t.atLoc(call.message_loc)) |bang| noSpaceAfter(bang);
            }
            const op = t.atLoc(call.call_operator_loc) orelse return;
            if (!std.mem.eql(u8, op.text, "::")) noSpace(op);
            noSpaceAfter(op);
        },
        c.PM_CONSTANT_PATH_NODE => {
            const cp: *const c.pm_constant_path_node_t = @ptrCast(@alignCast(node.pm.?));
            if (t.atLoc(cp.delimiter_loc)) |op| noSpaceAfter(op);
        },
        c.PM_RANGE_NODE, c.PM_FLIP_FLOP_NODE => {
            const r: *const c.pm_range_node_t = @ptrCast(@alignCast(node.pm.?));
            const op = t.atLoc(r.operator_loc) orelse return;
            if (r.left != null) noSpace(op);
            if (r.right != null) noSpaceAfter(op);
        },
        c.PM_ARRAY_NODE => {
            const a: *const c.pm_array_node_t = @ptrCast(@alignCast(node.pm.?));
            const open = t.atLoc(a.opening_loc) orelse return;
            const close = t.atLoc(a.closing_loc) orelse return;
            if (open.text.len < 3 or open.text[0] != '%') return;
            // Over several lines the edges keep their space.
            if (std.mem.indexOfScalar(u8, t.src[node.start..node.end], '\n') != null) return;
            // The separators at the edges, when they're only spaces.
            for ([_]?*Token{ open.after(), close.previous() }) |sep| {
                const x = sep orelse continue;
                if (x == close or x.kind != c.PM_TOKEN_WORDS_SEP) continue;
                if (std.mem.indexOfAny(u8, x.text, "\n\\") != null) continue;
                x.deleted = true;
            }
        },
        else => {},
    }
}

/// At least one space before `tok`.
pub fn space(tok: *Token) void {
    if (tok.gap.len == 0 and tok.hasFreeGap()) tok.gap = " ";
}

/// No space before `tok`.
pub fn noSpace(tok: *Token) void {
    if (tok.hasFreeGap()) tok.gap = "";
}

/// At least one space after `tok`, unless the line ends.
fn spaceAfter(tok: *Token) void {
    const n = tok.after() orelse return;
    if (!n.isLineEnd()) space(n);
}

/// No space after `tok`, unless the line ends.
fn noSpaceAfter(tok: *Token) void {
    const n = tok.after() orelse return;
    if (!n.isLineEnd()) noSpace(n);
}

fn closes(tok: *const Token) bool {
    return switch (tok.kind) {
        c.PM_TOKEN_PARENTHESIS_RIGHT, c.PM_TOKEN_BRACKET_RIGHT, c.PM_TOKEN_BRACE_RIGHT, c.PM_TOKEN_PIPE => true,
        else => false,
    };
}

/// `a ,b` → `a, b`.
fn comma(tok: *Token) void {
    noSpace(tok);
    const n = tok.after() orelse return;
    if (!n.isLineEnd() and !closes(n)) space(n);
}

/// `a:1` → `a: 1`.
fn label(tok: *Token) void {
    if (!std.mem.endsWith(u8, tok.text, ":")) return;
    const n = tok.after() orelse return;
    if (n.isLineEnd() or closes(n) or n.kind == c.PM_TOKEN_COMMA) return;
    space(n);
}

/// `x#c` → `x # c`, `#c` → `# c`.
fn comment(t: *Tree, tok: *Token, rbs: bool) !void {
    if (!tok.startsLine()) space(tok);
    const text = tok.text;
    if (text.len < 2 or text[0] != '#') return;
    if (rbs and (text[1] == ':' or text[1] == '|')) return;
    switch (text[1]) {
        ' ', '\t', '\n', '\r', '#', '=' => return,
        '!' => if (tok.pos == 0) return,
        '+', '-' => if (text.len >= 3 and text[2] == text[1]) {
            const rest = std.mem.trimEnd(u8, text[3..], "\r\n");
            if (rest.len == 0) return;
        },
        else => {},
    }
    tok.text = try std.mem.concat(t.arena, u8, &.{ "# ", text[1..] });
}

pub fn isKeyword(kind: c.pm_token_type_t) bool {
    return switch (kind) {
        c.PM_TOKEN_KEYWORD_ALIAS,
        c.PM_TOKEN_KEYWORD_AND,
        c.PM_TOKEN_KEYWORD_BEGIN,
        c.PM_TOKEN_KEYWORD_BEGIN_UPCASE,
        c.PM_TOKEN_KEYWORD_BREAK,
        c.PM_TOKEN_KEYWORD_CASE,
        c.PM_TOKEN_KEYWORD_CLASS,
        c.PM_TOKEN_KEYWORD_DEF,
        c.PM_TOKEN_KEYWORD_DEFINED,
        c.PM_TOKEN_KEYWORD_DO,
        c.PM_TOKEN_KEYWORD_DO_BLOCK,
        c.PM_TOKEN_KEYWORD_DO_LAMBDA,
        c.PM_TOKEN_KEYWORD_DO_LOOP,
        c.PM_TOKEN_KEYWORD_ELSE,
        c.PM_TOKEN_KEYWORD_ELSIF,
        c.PM_TOKEN_KEYWORD_END,
        c.PM_TOKEN_KEYWORD_END_UPCASE,
        c.PM_TOKEN_KEYWORD_ENSURE,
        c.PM_TOKEN_KEYWORD_FOR,
        c.PM_TOKEN_KEYWORD_IF,
        c.PM_TOKEN_KEYWORD_IF_MODIFIER,
        c.PM_TOKEN_KEYWORD_IN,
        c.PM_TOKEN_KEYWORD_MODULE,
        c.PM_TOKEN_KEYWORD_NEXT,
        c.PM_TOKEN_KEYWORD_NOT,
        c.PM_TOKEN_KEYWORD_OR,
        c.PM_TOKEN_KEYWORD_REDO,
        c.PM_TOKEN_KEYWORD_RESCUE,
        c.PM_TOKEN_KEYWORD_RESCUE_MODIFIER,
        c.PM_TOKEN_KEYWORD_RETRY,
        c.PM_TOKEN_KEYWORD_RETURN,
        c.PM_TOKEN_KEYWORD_SUPER,
        c.PM_TOKEN_KEYWORD_THEN,
        c.PM_TOKEN_KEYWORD_UNDEF,
        c.PM_TOKEN_KEYWORD_UNLESS,
        c.PM_TOKEN_KEYWORD_UNLESS_MODIFIER,
        c.PM_TOKEN_KEYWORD_UNTIL,
        c.PM_TOKEN_KEYWORD_UNTIL_MODIFIER,
        c.PM_TOKEN_KEYWORD_WHEN,
        c.PM_TOKEN_KEYWORD_WHILE,
        c.PM_TOKEN_KEYWORD_WHILE_MODIFIER,
        c.PM_TOKEN_KEYWORD_YIELD,
        => true,
        else => false,
    };
}

/// A keyword after these is a name: `:if`, `x.class`, `def end`.
fn namesKeyword(tok: *const Token) bool {
    return switch (tok.kind) {
        c.PM_TOKEN_SYMBOL_BEGIN, c.PM_TOKEN_DOT, c.PM_TOKEN_AMPERSAND_DOT, c.PM_TOKEN_KEYWORD_DEF, c.PM_TOKEN_COLON_COLON => true,
        else => false,
    };
}

/// A space on each side of a keyword: `if(x)` → `if (x)`, `1if` → `1 if`.
fn keyword(tok: *Token) void {
    const prev = tok.previous();
    if (prev) |p| {
        if (namesKeyword(p)) return;
        if (!p.endsLine() and p.text.len > 0 and std.mem.indexOfScalar(u8, "(|{[;,*=!&+-~<>%^/?:", p.text[p.text.len - 1]) == null) space(tok);
    }
    if (tok.kind == c.PM_TOKEN_KEYWORD_THEN) return;
    const n = tok.after() orelse return;
    if (n.isLineEnd() or n.text.len == 0) return;
    if (std.mem.indexOfScalar(u8, ";,#\\)}].", n.text[0]) != null) return;
    if (n.kind == c.PM_TOKEN_AMPERSAND_DOT) return;
    switch (n.kind) {
        c.PM_TOKEN_PARENTHESIS_LEFT, c.PM_TOKEN_PARENTHESIS_LEFT_PARENTHESES, c.PM_TOKEN_PARENTHESIS_LEFT_GROUPING => switch (tok.kind) {
            // `begin … end while(x)` stays as RuboCop leaves it.
            c.PM_TOKEN_KEYWORD_WHILE_MODIFIER, c.PM_TOKEN_KEYWORD_UNTIL_MODIFIER => if (tok.node.flags & c.PM_LOOP_FLAGS_BEGIN_MODIFIER != 0) return,
            c.PM_TOKEN_KEYWORD_BREAK,
            c.PM_TOKEN_KEYWORD_DEFINED,
            c.PM_TOKEN_KEYWORD_NEXT,
            c.PM_TOKEN_KEYWORD_NOT,
            c.PM_TOKEN_KEYWORD_RESCUE,
            c.PM_TOKEN_KEYWORD_SUPER,
            c.PM_TOKEN_KEYWORD_YIELD,
            => return,
            else => {},
        },
        c.PM_TOKEN_BRACKET_LEFT, c.PM_TOKEN_BRACKET_LEFT_ARRAY, c.PM_TOKEN_BRACKET_LEFT_RIGHT => switch (tok.kind) {
            c.PM_TOKEN_KEYWORD_SUPER, c.PM_TOKEN_KEYWORD_YIELD => return,
            else => {},
        },
        c.PM_TOKEN_COLON_COLON => if (tok.kind == c.PM_TOKEN_KEYWORD_SUPER) return,
        else => {},
    }
    space(n);
}

/// The `{` and `}` of a brace block or lambda: a space before `{`; inside, a
/// space after `{` and before `}` on one line; `{}` → `{ }`.
fn blockBraces(t: *Tree, node: *Node, empty: []const u8) void {
    const open_loc, const close_loc = if (node.kind == c.PM_BLOCK_NODE)
        .{ @as(*const c.pm_block_node_t, @ptrCast(@alignCast(node.pm.?))).opening_loc, @as(*const c.pm_block_node_t, @ptrCast(@alignCast(node.pm.?))).closing_loc }
    else
        .{ @as(*const c.pm_lambda_node_t, @ptrCast(@alignCast(node.pm.?))).opening_loc, @as(*const c.pm_lambda_node_t, @ptrCast(@alignCast(node.pm.?))).closing_loc };
    const o = t.atLoc(open_loc) orelse return;
    const cl = t.atLoc(close_loc) orelse return;
    if (!std.mem.eql(u8, o.text, "{")) return;
    space(o);
    // `{|x|` / `}` with nothing in it but comments stays as it is.
    const body = if (node.kind == c.PM_BLOCK_NODE)
        @as(*const c.pm_block_node_t, @ptrCast(@alignCast(node.pm.?))).body
    else
        @as(*const c.pm_lambda_node_t, @ptrCast(@alignCast(node.pm.?))).body;
    if (body == null and !o.sameLine(cl)) return;
    insideSpace(o, cl, empty, false);
}

/// A hash's braces: `{a: 1}` → `{ a: 1 }`, `{ }` → `{}`.
fn hashBraces(node: *Node, spaced: bool) void {
    const o = node.firstLive() orelse return;
    const cl = node.lastLive() orelse return;
    if (!o.isOpenBrace() or cl.kind != c.PM_TOKEN_BRACE_RIGHT) return;
    if (spaced) insideSpace(o, cl, "", true) else noSpaceInside(o, cl);
}

/// No space inside a pair of brackets on one line.
fn noSpaceInside(open: *Token, close: *Token) void {
    const first = open.after() orelse return;
    if (!first.isLineEnd()) noSpace(first);
    noSpace(close);
}

/// `{ | a | }` → `{ |a| }`, and a space after the closing `|`.
fn blockParams(t: *Tree, node: *Node) void {
    const bp: *const c.pm_block_parameters_node_t = @ptrCast(@alignCast(node.pm.?));
    const open = t.atLoc(bp.opening_loc) orelse return;
    const close = t.atLoc(bp.closing_loc) orelse return;
    if (!std.mem.eql(u8, open.text, "|")) return;
    const first = open.after() orelse return;
    if (first != close) {
        if (!first.isLineEnd()) noSpace(first);
        noSpace(close);
    }
    const n = close.after() orelse return;
    if (!n.isLineEnd() and n.kind != c.PM_TOKEN_BRACE_RIGHT) space(n);
}

/// Spaces inside a pair of brackets on one line, `empty` between an empty pair
/// (a block's `{  }` is kept).
fn insideSpace(open: *Token, close: *Token, empty: []const u8, multiline: bool) void {
    const first = open.after() orelse return;
    if (first == close) {
        if (close.hasFreeGap() and (empty.len == 0 or close.gap.len == 0)) close.gap = empty;
        return;
    }
    if (!first.isLineEnd()) space(first);
    if (multiline or open.sameLine(close)) space(close);
}

/// `foo  1` → `foo 1`, unless the argument lines up with a neighbouring line.
fn firstArg(node: *Node, lines: *const Lines) void {
    const call: *const c.pm_call_node_t = @ptrCast(@alignCast(node.pm.?));
    if (call.opening_loc.length != 0 or call.message_loc.length == 0 or call.equal_loc.length != 0) return;
    const args = call.arguments orelse return;
    if (args.*.arguments.size == 0) return;
    const name = node.value;
    if (name.len == 0 or !(std.ascii.isAlphabetic(name[0]) or name[0] == '_' or name[0] >= 0x80)) return;
    if (std.mem.endsWith(u8, name, "=")) return;
    const arg = node.children.items[@intFromBool(call.receiver != null)].firstLive() orelse return;
    // `foo"x"`, `foo:a`, `foo 1`: a quote, colon or digit after the name.
    if (arg.gap.len == 0 and arg.text.len > 0 and std.mem.indexOfScalar(u8, "\"':0123456789", arg.text[0]) != null) {
        arg.gap = " ";
        return;
    }
    if (!arg.hasFreeGap() or std.mem.eql(u8, arg.gap, " ") or arg.gap.len == 0) return;
    if (operators.alignedWithNeighbour(lines, arg)) return;
    arg.gap = " ";
}

/// `[1, 2]` → `[ 1, 2 ]`, `[ ]` → `[]`.
fn arrayBrackets(t: *Tree, open_loc: c.pm_location_t, close_loc: c.pm_location_t, spaced: bool) void {
    const open = t.atLoc(open_loc) orelse return;
    const close = t.atLoc(close_loc) orelse return;
    if (!std.mem.eql(u8, open.text, "[")) return;
    const first = open.after() orelse return;
    if (first == close) {
        noSpace(close);
        return;
    }
    if (!spaced) return noSpaceInside(open, close);
    if (!first.isLineEnd()) space(first);
    space(close);
}

/// `%w[a  b]` → `%w[a b]`; the space at the edges and line breaks stay.
fn percentArray(t: *Tree, open_loc: c.pm_location_t, close_loc: c.pm_location_t) void {
    const open = t.atLoc(open_loc) orelse return;
    const close = t.atLoc(close_loc) orelse return;
    if (open.text.len < 2 or open.text[0] != '%') return;
    var tok = open.after();
    while (tok) |x| : (tok = x.after()) {
        if (x == close) break;
        if (x.kind != c.PM_TOKEN_WORDS_SEP) continue;
        if (x.previous() == open or x.after() == close) continue;
        if (std.mem.indexOfAny(u8, x.text, "\n\\") != null) continue;
        x.text = " ";
    }
}

/// `-> (x)` → `->(x)`, `-> x` → `->x`.
fn lambdaArrow(node: *Node) void {
    const l: *const c.pm_lambda_node_t = @ptrCast(@alignCast(node.pm.?));
    const ch = node.child(l.parameters) orelse return;
    const first = ch.firstLive() orelse return;
    noSpace(first);
}

/// `h[ :k ]` → `h[:k]` on one line.
fn referenceBrackets(t: *Tree, node: *Node) void {
    const call: *const c.pm_call_node_t = @ptrCast(@alignCast(node.pm.?));
    if (!std.mem.eql(u8, node.value, "[]") and !std.mem.eql(u8, node.value, "[]=")) return;
    const open = t.atLoc(call.opening_loc) orelse return;
    const close = t.atLoc(call.closing_loc) orelse return;
    if (!open.sameLine(close)) return;
    noSpaceAfter(open);
    noSpace(close);
}

/// `a=1` → `a = 1` in parameters.
fn defaultEquals(t: *Tree, node: *Node) void {
    const p: *const c.pm_optional_parameter_node_t = @ptrCast(@alignCast(node.pm.?));
    const eq = t.atLoc(p.operator_loc) orelse return;
    space(eq);
    if (eq.after()) |n| {
        if (!n.isLineEnd()) space(n);
    }
}

fn rocket(pair: *const Node) ?*Token {
    if (pair.kind != c.PM_ASSOC_NODE) return null;
    const key_last = pair.children.items[0].lastLive() orelse return null;
    const op = key_last.after() orelse return null;
    return if (op.kind == c.PM_TOKEN_EQUAL_GREATER) op else null;
}
