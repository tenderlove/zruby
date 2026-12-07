//! Style rules: rewrites of the tree into code that means the same.

const std = @import("std");
const c = @import("prism_c");
const prism = @import("../frontend/prism.zig");
const tree = @import("tree.zig");
const Rules = @import("rules.zig").Rules;
const Node = tree.Node;
const Token = tree.Token;
const Tree = tree.Tree;

pub fn run(t: *Tree, rules: Rules) !void {
    try walk(t, rules, t.root);
    if (rules.semicolons) semicolons(t);
    if (rules.redundant_continuation) try continuations(t);
    if (rules.small_rewrites) {
        try @import("literals.zig").blockComments(t);
        @import("literals.zig").encodingComment(t);
    }
    if (rules.frozen_string_literal) try frozenStringLiteral(t);
}

/// `# frozen_string_literal: true` after a shebang and encoding comments, when
/// the leading comments don't say.
fn frozenStringLiteral(t: *Tree) !void {
    const head = t.head orelse return;
    var after: ?*Token = null;
    var tok: ?*Token = head;
    var placing = true;
    while (tok) |x| : (tok = x.next) {
        if (x.deleted) continue;
        if (x.isNewline()) {
            if (placing and after != null and x.previous() == after) after = x;
            continue;
        }
        if (x.kind != c.PM_TOKEN_COMMENT) break;
        if (std.mem.indexOf(u8, x.text, "frozen_string_literal:") != null or std.mem.indexOf(u8, x.text, "frozen-string-literal:") != null) return;
        const shebang = x.pos == 0 and std.mem.startsWith(u8, x.text, "#!");
        const encoding = std.mem.indexOf(u8, x.text, "coding:") != null or std.mem.indexOf(u8, x.text, "coding=") != null;
        if (placing and (shebang or encoding)) {
            after = x;
        } else {
            placing = false;
        }
    }
    const magic = "# frozen_string_literal: true";
    if (after) |a| {
        // After the newline that ends the comment.
        const nl = if (a.kind == c.PM_TOKEN_COMMENT) (a.after() orelse return) else a;
        const cm = try t.insertAfter(nl, c.PM_TOKEN_COMMENT, magic, "");
        _ = try t.insertAfter(cm, c.PM_TOKEN_NEWLINE, "\n", "");
    } else {
        const cm = try t.insertBefore(head, c.PM_TOKEN_COMMENT, magic, "");
        _ = try t.insertAfter(cm, c.PM_TOKEN_NEWLINE, "\n", "");
    }
}

fn predicateOf(node: *Node) ?*Node {
    const pred: ?*const c.pm_node_t = switch (node.kind) {
        c.PM_IF_NODE => as(c.pm_if_node_t, node).predicate,
        c.PM_UNLESS_NODE => as(c.pm_unless_node_t, node).predicate,
        c.PM_WHILE_NODE => as(c.pm_while_node_t, node).predicate,
        c.PM_UNTIL_NODE => as(c.pm_until_node_t, node).predicate,
        else => null,
    };
    return node.child(pred);
}

/// `and`/`or` → `&&`/`||` in a condition, with the parentheses the tighter
/// operators need.
fn andOr(t: *Tree, node: *Node) !void {
    switch (node.kind) {
        c.PM_AND_NODE, c.PM_OR_NODE => {},
        c.PM_PARENTHESES_NODE => {
            if (node.children.items.len == 1 and node.children.items[0].children.items.len == 1)
                try andOr(t, node.children.items[0].children.items[0]);
            return;
        },
        else => return,
    }
    for (node.children.items) |ch| try andOr(t, ch);
    const and_ = node.kind == c.PM_AND_NODE;
    const loc = if (and_) as(c.pm_and_node_t, node).operator_loc else as(c.pm_or_node_t, node).operator_loc;
    const op = t.atLoc(loc) orelse return;
    if (op.text.len == 2 and (op.text[0] == '&' or op.text[0] == '|')) return;
    op.text = if (and_) "&&" else "||";
    op.kind = if (and_) c.PM_TOKEN_AMPERSAND_AMPERSAND else c.PM_TOKEN_PIPE_PIPE;
    for (node.children.items) |operand| {
        if ((and_ and operand.kind == c.PM_OR_NODE) or isAssignment(operand.kind) or isNot(operand)) {
            _ = try t.parenthesize(operand);
        } else if (operand.kind == c.PM_CALL_NODE) {
            // `!a.b c` → `!a.b(c)`.
            if (std.mem.eql(u8, operand.value, "!") and operand.children.items.len == 1 and operand.children.items[0].kind == c.PM_CALL_NODE)
                try commandParens(t, operand.children.items[0]);
            try commandParens(t, operand);
        } else if (operand.kind == c.PM_DEFINED_NODE) {
            try definedParens(t, operand);
        }
    }
}

/// `defined? @a` → `defined?(@a)`, so a `&&` after it stays outside.
fn definedParens(t: *Tree, node: *Node) !void {
    const d = as(c.pm_defined_node_t, node);
    if (d.lparen_loc.length != 0) return;
    const kw = t.atLoc(d.keyword_loc) orelse return;
    const value = node.child(d.value) orelse return;
    const first = value.firstLive() orelse return;
    const last = value.lastLive() orelse return;
    const open = try t.insertAfter(kw, c.PM_TOKEN_PARENTHESIS_LEFT, "(", "");
    open.node = node;
    first.gap = "";
    const close = try t.insertAfter(last, c.PM_TOKEN_PARENTHESIS_RIGHT, ")", "");
    close.node = node;
}

fn isNot(node: *const Node) bool {
    if (node.kind != c.PM_CALL_NODE) return false;
    const call = as(c.pm_call_node_t, node);
    return call.message_loc.length == 3 and std.mem.eql(u8, node.value, "!");
}

/// `foo a` → `foo(a)`.
fn commandParens(t: *Tree, node: *Node) !void {
    const call = as(c.pm_call_node_t, node);
    if (call.opening_loc.length != 0 or call.message_loc.length == 0 or call.equal_loc.length != 0) return;
    const args_pm = call.arguments orelse return;
    const name = node.value;
    if (name.len == 0 or !(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) return;
    const args = node.child(args_pm) orelse return;
    const first = args.firstLive() orelse return;
    const last = args.lastLive() orelse return;
    const open = try t.insertBefore(first, c.PM_TOKEN_PARENTHESIS_LEFT, "(", "");
    open.node = node;
    first.gap = "";
    const close = try t.insertAfter(last, c.PM_TOKEN_PARENTHESIS_RIGHT, ")", "");
    close.node = node;
    if (node.last == args.last) node.rebind(node.first, node.last, node.first, close);
}

fn walk(t: *Tree, rules: Rules, node: *Node) !void {
    // Children first: a rule may replace this node.
    var i: usize = 0;
    while (i < node.children.items.len) : (i += 1) try walk(t, rules, node.children.items[i]);
    if (node.pm == null) return;
    switch (node.kind) {
        c.PM_DEF_NODE => {
            if (rules.def_without_parens) defWithoutParens(t, node);
            if (rules.tlo_parens) defParamsBare(t, node);
            if (rules.def_with_parens) try defWithParens(t, node);
        },
        c.PM_SUPER_NODE, c.PM_YIELD_NODE => if (rules.tlo_parens) statementCallBare(t, node),
        c.PM_CALL_NODE => {
            if (rules.redundant_self) try redundantSelf(t, node);
            if (rules.tlo_parens) statementCallBare(t, node);
            if (rules.call_without_parens) callWithoutParens(t, node);
            if (rules.colon_call) colonCall(t, node);
        },
        c.PM_STRING_NODE, c.PM_INTERPOLATED_STRING_NODE => {
            if (rules.percent_q) percentQ(t, node, rules.bare_percent);
            if (rules.double_quotes and node.kind == c.PM_STRING_NODE) try doubleQuotes(t, node, rules.quotes_in_interpolation);
        },
        c.PM_HASH_NODE, c.PM_KEYWORD_HASH_NODE => if (rules.hash_labels) try hashLabels(t, node, rules.no_mixed_keys),
        c.PM_LAMBDA_NODE => if (rules.lambda_parens) try lambdaParens(t, node),
        c.PM_PARENTHESES_NODE => if (rules.redundant_parens) redundantParens(t, node),
        else => {},
    }
    try @import("literals.zig").visit(t, rules, node);
    try @import("rewrites.zig").visit(t, rules, node);
    try @import("calls.zig").visit(t, rules, node);
    // Rewritten: its structure is stale until the rebuild.
    if (node.rewritten) return;
    if (rules.percent_delimiters) percentDelimiters(t, node);
    if (rules.trailing_commas) trailingComma(t, node);
    if (rules.redundant_return) switch (node.kind) {
        c.PM_DEF_NODE => if (node.child(as(c.pm_def_node_t, node).body)) |b| try tail(t, b, rules.return_arrays),
        c.PM_LAMBDA_NODE => if (node.child(as(c.pm_lambda_node_t, node).body)) |b| try tail(t, b, rules.return_arrays),
        else => {},
    };
    switch (node.kind) {
        c.PM_IF_NODE, c.PM_UNLESS_NODE, c.PM_WHILE_NODE, c.PM_UNTIL_NODE => {
            if (rules.ternary_parens and node.kind == c.PM_IF_NODE) try ternaryParens(t, node);
            if (rules.condition_parens) conditionParens(t, node, rules.extra_spacing);
            if (rules.and_or) if (predicateOf(node)) |p| try andOr(t, p);
        },
        else => {},
    }
}

fn text(t: *const Tree, loc: c.pm_location_t) []const u8 {
    return t.src[loc.start..][0..loc.length];
}

/// Whether `node` sits inside `#{}`.
fn interpolated(node: *const Node) bool {
    var up = node.parent;
    while (up) |u| : (up = u.parent) {
        if (u.kind == c.PM_EMBEDDED_STATEMENTS_NODE) return true;
    }
    return false;
}

/// `'a'` → `"a"`, unless that needs escapes: a `"`, `#{`, `#@`, `#$`, or any
/// backslash but `\'`, which becomes `'`.
fn doubleQuotes(t: *Tree, node: *Node, in_interpolation: bool) !void {
    const n = as(c.pm_string_node_t, node);
    // Tokens, not source: `%q` may have become `'` already.
    const open = t.atLoc(n.opening_loc) orelse return;
    const close = t.atLoc(n.closing_loc) orelse return;
    const open_text = open.text;
    const close_text = close.text;
    if (!std.mem.eql(u8, open_text, "'")) return;
    if (!std.mem.eql(u8, close_text, "'") and !std.mem.eql(u8, close_text, "':")) return;
    if (!in_interpolation and interpolated(node)) return;
    const raw = text(t, n.content_loc);
    if (std.mem.indexOfScalar(u8, raw, '\n') != null or std.mem.indexOfScalar(u8, raw, '"') != null) return;
    for ([_][]const u8{ "#{", "#@", "#$" }) |x| if (std.mem.indexOf(u8, raw, x) != null) return;
    // `\'` and `\\` mean the same in double quotes. RuboCop reads each
    // backslash on its own: `'a\\b'` stays for the `\b` it sees.
    for (raw, 0..) |ch, b| {
        if (ch != '\\') continue;
        if (b + 1 < raw.len and raw[b + 1] != '\'' and raw[b + 1] != '\\') return;
    }
    open.text = "\"";
    close.text = if (close_text.len == 2) "\":" else "\"";
    if (raw.len > 0) {
        const content = t.atLoc(n.content_loc) orelse return;
        var out: std.ArrayList(u8) = .empty;
        var j: usize = 0;
        while (j < content.text.len) : (j += 1) {
            if (content.text[j] == '\\' and j + 1 < content.text.len and content.text[j + 1] == '\'') {
                try out.append(t.arena, '\'');
                j += 1;
            } else if (content.text[j] == '\\' and j + 1 < content.text.len) {
                try out.appendSlice(t.arena, content.text[j .. j + 2]);
                j += 1;
            } else try out.append(t.arena, content.text[j]);
        }
        content.text = out.items;
    }
}

/// `%q(a)` → `'a'`, `%Q(a)` → `"a"`, the other quote when the content holds
/// one; not when it holds both or a backslash.
fn percentQ(t: *Tree, node: *Node, bare_percent: bool) void {
    const open_loc, const close_loc = if (node.kind == c.PM_STRING_NODE)
        .{ as(c.pm_string_node_t, node).opening_loc, as(c.pm_string_node_t, node).closing_loc }
    else
        .{ as(c.pm_interpolated_string_node_t, node).opening_loc, as(c.pm_interpolated_string_node_t, node).closing_loc };
    const open_text = text(t, open_loc);
    if (open_text.len != 3 or open_text[0] != '%' or (open_text[1] != 'q' and open_text[1] != 'Q')) return;
    // Standard makes `%Q(` a bare `%(` first.
    if (bare_percent and open_text[1] == 'Q') return;
    if (close_loc.length == 0) return;
    const raw = t.src[open_loc.start + open_loc.length .. close_loc.start];
    const single = std.mem.indexOfScalar(u8, raw, '\'') != null;
    const double = std.mem.indexOfScalar(u8, raw, '"') != null;
    if ((single and double) or std.mem.indexOfScalar(u8, raw, '\\') != null) return;
    const interpolates = std.mem.indexOf(u8, raw, "#{") != null or std.mem.indexOf(u8, raw, "#@") != null or std.mem.indexOf(u8, raw, "#$") != null;
    const quote: []const u8 = if (open_text[1] == 'q')
        (if (single) "\"" else "'")
    else if (double) blk: {
        if (interpolates) return;
        break :blk "'";
    } else "\"";
    // `'…'` must not turn `#{` into interpolation.
    if (quote[0] == '"' and open_text[1] == 'q' and interpolates) return;
    const open = t.atLoc(open_loc) orelse return;
    const close = t.atLoc(close_loc) orelse return;
    open.text = quote;
    close.text = quote;
}

/// Whether `:name` can be `name:`; RuboCop leaves `:なまえ` alone.
fn labelable(name: []const u8) bool {
    if (name.len == 0) return false;
    const first = name[0];
    if (!(std.ascii.isAlphabetic(first) or first == '_')) return false;
    for (name[1..], 1..) |ch, i| {
        if (std.ascii.isAlphanumeric(ch) or ch == '_') continue;
        if ((ch == '?' or ch == '!') and i == name.len - 1) continue;
        return false;
    }
    return true;
}

/// Whether a pair's key could be written as a label.
fn labelKey(t: *const Tree, el: *const Node) bool {
    const key = as(c.pm_assoc_node_t, el).key.?;
    switch (key.*.type) {
        c.PM_SYMBOL_NODE => {
            const sym: *const c.pm_symbol_node_t = @ptrCast(@alignCast(key));
            const open = text(t, sym.opening_loc);
            if (sym.closing_loc.length == 2) return true;
            if (open.len == 0) return labelable(text(t, sym.content_loc));
            if (std.mem.eql(u8, open, ":")) return labelable(text(t, sym.content_loc));
            return std.mem.eql(u8, open, ":\"") and sym.closing_loc.length == 1;
        },
        c.PM_INTERPOLATED_SYMBOL_NODE => return true,
        else => return false,
    }
}

/// `{ a: 1, "b" => 2 }` → `{ :a => 1, "b" => 2 }`: one key that can't be a
/// label puts them all in `=>` form.
fn rockets(t: *Tree, node: *Node) !void {
    for (node.children.items) |el| {
        if (el.kind != c.PM_ASSOC_NODE) continue;
        const pair = as(c.pm_assoc_node_t, el);
        if (pair.operator_loc.length != 0) continue;
        if (pair.value == null or pair.value.?.*.type == c.PM_IMPLICIT_NODE) return;
    }
    for (node.children.items) |el| {
        if (el.kind != c.PM_ASSOC_NODE) continue;
        const pair = as(c.pm_assoc_node_t, el);
        if (pair.operator_loc.length != 0) continue;
        const key = pair.key.?;
        const loc, const close_loc = switch (key.*.type) {
            c.PM_SYMBOL_NODE => .{ @as(*const c.pm_symbol_node_t, @ptrCast(@alignCast(key))).opening_loc, @as(*const c.pm_symbol_node_t, @ptrCast(@alignCast(key))).closing_loc },
            c.PM_INTERPOLATED_SYMBOL_NODE => .{ @as(*const c.pm_interpolated_symbol_node_t, @ptrCast(@alignCast(key))).opening_loc, @as(*const c.pm_interpolated_symbol_node_t, @ptrCast(@alignCast(key))).closing_loc },
            else => continue,
        };
        if (loc.length == 0) {
            // `a:` → `:a`, one token.
            if (key.*.type != c.PM_SYMBOL_NODE) continue;
            const label = t.atLoc(@as(*const c.pm_symbol_node_t, @ptrCast(@alignCast(key))).content_loc) orelse continue;
            label.text = try std.mem.concat(t.arena, u8, &.{ ":", label.text[0 .. label.text.len - 1] });
            _ = try t.insertAfter(label, c.PM_TOKEN_EQUAL_GREATER, "=>", " ");
        } else {
            const close = t.atLoc(close_loc) orelse continue;
            const open = t.atLoc(loc) orelse continue;
            open.text = try std.mem.concat(t.arena, u8, &.{ ":", open.text });
            close.text = close.text[0 .. close.text.len - 1];
            _ = try t.insertAfter(close, c.PM_TOKEN_EQUAL_GREATER, "=>", " ");
        }
    }
}

/// `{ :a => 1 }` → `{ a: 1 }`, when every key can be a label.
fn hashLabels(t: *Tree, node: *Node, no_mixed: bool) !void {
    var any = false;
    for (node.children.items) |el| {
        switch (el.kind) {
            c.PM_ASSOC_SPLAT_NODE => continue,
            c.PM_ASSOC_NODE => {},
            else => return,
        }
        if (no_mixed and !labelKey(t, el)) return rockets(t, node);
        const pair = as(c.pm_assoc_node_t, el);
        const key = pair.key.?;
        switch (key.*.type) {
            c.PM_SYMBOL_NODE => {
                const sym: *const c.pm_symbol_node_t = @ptrCast(@alignCast(key));
                const open = text(t, sym.opening_loc);
                if (std.mem.eql(u8, open, ":\"") or std.mem.eql(u8, open, ":'")) {
                    if (sym.closing_loc.length != 1) return;
                } else if (std.mem.eql(u8, open, ":")) {
                    if (!labelable(text(t, sym.content_loc))) return;
                } else if (open.len == 0 and sym.closing_loc.length == 1 and std.mem.eql(u8, text(t, sym.closing_loc), ":")) {
                    // already a label
                } else if (sym.closing_loc.length == 2) {
                    // "a": already a label
                } else return;
            },
            c.PM_INTERPOLATED_SYMBOL_NODE => {
                const sym: *const c.pm_interpolated_symbol_node_t = @ptrCast(@alignCast(key));
                const open = text(t, sym.opening_loc);
                if (!std.mem.eql(u8, open, ":\"") and open.len != 1) return;
            },
            else => return,
        }
        if (pair.operator_loc.length != 0) any = true;
    }
    if (!any) return;
    for (node.children.items) |el| {
        if (el.kind != c.PM_ASSOC_NODE) continue;
        const pair = as(c.pm_assoc_node_t, el);
        const arrow = t.atLoc(pair.operator_loc) orelse continue;
        const key = pair.key.?;
        if (key.*.type == c.PM_SYMBOL_NODE) {
            const sym: *const c.pm_symbol_node_t = @ptrCast(@alignCast(key));
            const open = t.atLoc(sym.opening_loc) orelse continue;
            if (std.mem.eql(u8, open.text, ":")) {
                const name = t.atLoc(sym.content_loc) orelse continue;
                open.deleted = true;
                name.text = try std.mem.concat(t.arena, u8, &.{ name.text, ":" });
                name.kind = c.PM_TOKEN_LABEL;
            } else {
                const close = t.atLoc(sym.closing_loc) orelse continue;
                open.text = open.text[1..];
                close.text = try std.mem.concat(t.arena, u8, &.{ close.text, ":" });
            }
        } else {
            const sym: *const c.pm_interpolated_symbol_node_t = @ptrCast(@alignCast(key));
            const open = t.atLoc(sym.opening_loc) orelse continue;
            const close = t.atLoc(sym.closing_loc) orelse continue;
            open.text = open.text[1..];
            close.text = try std.mem.concat(t.arena, u8, &.{ close.text, ":" });
        }
        arrow.deleted = true;
        // `:a=>:b` → `a: :b`, not `a::b`.
        if (arrow.after()) |v| if (v.gap.len == 0) {
            v.gap = " ";
        };
    }
}

/// `--tlo`: `def foo(a)` → `def foo a`, unless endless, `(...)` or over
/// several lines.
fn defParamsBare(t: *Tree, node: *Node) void {
    const def = as(c.pm_def_node_t, node);
    if (def.parameters == null or def.equal_loc.length != 0) return;
    const open = t.atLoc(def.lparen_loc) orelse return;
    const close = t.atLoc(def.rparen_loc) orelse return;
    if (!open.sameLine(close)) return;
    const params = node.child(def.parameters) orelse return;
    if (params.children.items.len == 1 and params.children.items[0].kind == c.PM_FORWARDING_PARAMETER_NODE) return;
    const first = open.after() orelse return;
    if (dangles(close)) return;
    // `def foo((a, b))` would read as one parenthesized parameter.
    if (first.isOpenParen()) return;
    // `def foo(a) a end` needs them.
    const n = close.after() orelse return;
    if (!isTerminator(n)) return;
    open.deleted = true;
    close.deleted = true;
    first.gap = " ";
    open.gap = "";
}

/// Whether what ends a parenthesized list needs the `)` to end it: an
/// anonymous `*`, `**`, `&` or `...`, an endless range, a `name:` shorthand.
fn dangles(close: *const Token) bool {
    const last = close.previous() orelse return true;
    for ([_][]const u8{ "*", "**", "&", "...", ".." }) |x| if (std.mem.eql(u8, last.text, x)) return true;
    return last.kind == c.PM_TOKEN_LABEL or last.kind == c.PM_TOKEN_LABEL_END;
}

/// The bare call whose first argument is a braceless hash starting with
/// `pair`.
fn keyedCall(pair: *const Node) ?struct { call: *Node, args: *Node } {
    const hash = pair.parent orelse return null;
    if (hash.kind != c.PM_KEYWORD_HASH_NODE or hash.children.items[0] != pair) return null;
    const args = hash.parent orelse return null;
    if (args.kind != c.PM_ARGUMENTS_NODE or args.children.items[0] != hash) return null;
    const call = args.parent orelse return null;
    if (call.kind != c.PM_CALL_NODE) return null;
    const n = as(c.pm_call_node_t, call);
    if (n.opening_loc.length != 0 or n.message_loc.length == 0) return null;
    return .{ .call = call, .args = args };
}

/// `x if y`, `x while y` and the like.
pub fn modifierForm(node: *const Node) bool {
    return switch (node.kind) {
        c.PM_IF_NODE => as(c.pm_if_node_t, node).end_keyword_loc.length == 0 and as(c.pm_if_node_t, node).if_keyword_loc.length != 0,
        c.PM_UNLESS_NODE => as(c.pm_unless_node_t, node).end_keyword_loc.length == 0,
        c.PM_WHILE_NODE => as(c.pm_while_node_t, node).end_keyword_loc.length == 0,
        c.PM_UNTIL_NODE => as(c.pm_until_node_t, node).end_keyword_loc.length == 0,
        else => false,
    };
}

/// Whether `node` is a statement: in a body, not inside `#{}` or `( )`.
pub fn isStatement(node: *const Node) bool {
    const stmts = node.parent orelse return false;
    if (stmts.kind != c.PM_STATEMENTS_NODE) return false;
    const owner = stmts.parent orelse return true;
    return switch (owner.kind) {
        c.PM_EMBEDDED_STATEMENTS_NODE, c.PM_PARENTHESES_NODE => false,
        // A ternary's branches.
        c.PM_IF_NODE => as(c.pm_if_node_t, owner).if_keyword_loc.length != 0,
        c.PM_ELSE_NODE => as(c.pm_else_node_t, owner).else_keyword_loc.length != 1,
        else => true,
    };
}

/// `--tlo`: `foo(a)` → `foo a` in statement position, unless a brace block
/// is attached, the name is capitalised, or the first argument starts with
/// something that would read differently after a space.
fn statementCallBare(t: *Tree, node: *Node) void {
    if (!isStatement(node)) return;
    const open_loc: c.pm_location_t, const close_loc: c.pm_location_t, const args: ?*c.pm_arguments_node_t, const block: ?*c.pm_node_t = switch (node.kind) {
        c.PM_CALL_NODE => blk: {
            const call = as(c.pm_call_node_t, node);
            if (call.message_loc.length == 0 or call.equal_loc.length != 0) return;
            const name = node.value;
            if (name.len == 0 or !(std.ascii.isLower(name[0]) or name[0] == '_' or name[0] >= 0x80)) return;
            break :blk .{ call.opening_loc, call.closing_loc, call.arguments, call.block };
        },
        c.PM_SUPER_NODE => blk: {
            const n = as(c.pm_super_node_t, node);
            break :blk .{ n.lparen_loc, n.rparen_loc, n.arguments, n.block };
        },
        else => blk: {
            const n = as(c.pm_yield_node_t, node);
            break :blk .{ n.lparen_loc, n.rparen_loc, n.arguments, null };
        },
    };
    if (args == null) return;
    if (block) |b| {
        if (b.*.type == c.PM_BLOCK_NODE) {
            const bn: *const c.pm_block_node_t = @ptrCast(@alignCast(b));
            // The token as it is now: a rule may have made it a brace.
            const open_tok = t.atLoc(bn.opening_loc) orelse return;
            if (std.mem.eql(u8, open_tok.text, "{")) return;
        } else return; // &blk
    }
    const open = t.atLoc(open_loc) orelse return;
    const close = t.atLoc(close_loc) orelse return;
    if (!std.mem.eql(u8, open.text, "(") or !open.sameLine(close)) return;
    const first = open.after() orelse return;
    if (first == close or first.text.len == 0) return;
    if (std.mem.indexOfScalar(u8, "([{-+*&/?.", first.text[0]) != null or std.mem.startsWith(u8, first.text, "::")) return;
    if (dangles(close)) return;
    open.deleted = true;
    close.deleted = true;
    open.gap = "";
    first.gap = " ";
}

/// `->x` → `->(x)`.
fn lambdaParens(t: *Tree, node: *Node) !void {
    const l = as(c.pm_lambda_node_t, node);
    const pm = l.parameters orelse return;
    if (pm.*.type != c.PM_BLOCK_PARAMETERS_NODE) return;
    const bp: *const c.pm_block_parameters_node_t = @ptrCast(@alignCast(pm));
    if (bp.opening_loc.length != 0) return;
    const params = node.child(pm) orelse return;
    const first = params.firstLive() orelse return;
    const last = params.lastLive() orelse return;
    const open = try t.insertBefore(first, c.PM_TOKEN_PARENTHESIS_LEFT, "(", first.gap);
    open.node = params;
    first.gap = "";
    const close = try t.insertAfter(last, c.PM_TOKEN_PARENTHESIS_RIGHT, ")", "");
    close.node = params;
    params.rebind(params.first, params.last, open, close);
}

/// `%w()` → `%w[]`, `%r()` → `%r{}`, and `()` for the rest, unless the
/// content holds the new delimiters or an escaped old one.
fn percentDelimiters(t: *Tree, node: *Node) void {
    const open_loc: c.pm_location_t, const close_loc: c.pm_location_t = switch (node.kind) {
        c.PM_ARRAY_NODE => .{ as(c.pm_array_node_t, node).opening_loc, as(c.pm_array_node_t, node).closing_loc },
        c.PM_STRING_NODE => .{ as(c.pm_string_node_t, node).opening_loc, as(c.pm_string_node_t, node).closing_loc },
        c.PM_INTERPOLATED_STRING_NODE => .{ as(c.pm_interpolated_string_node_t, node).opening_loc, as(c.pm_interpolated_string_node_t, node).closing_loc },
        c.PM_X_STRING_NODE => .{ as(c.pm_x_string_node_t, node).opening_loc, as(c.pm_x_string_node_t, node).closing_loc },
        c.PM_INTERPOLATED_X_STRING_NODE => .{ as(c.pm_interpolated_x_string_node_t, node).opening_loc, as(c.pm_interpolated_x_string_node_t, node).closing_loc },
        c.PM_REGULAR_EXPRESSION_NODE => .{ as(c.pm_regular_expression_node_t, node).opening_loc, as(c.pm_regular_expression_node_t, node).closing_loc },
        c.PM_INTERPOLATED_REGULAR_EXPRESSION_NODE => .{ as(c.pm_interpolated_regular_expression_node_t, node).opening_loc, as(c.pm_interpolated_regular_expression_node_t, node).closing_loc },
        c.PM_SYMBOL_NODE => .{ as(c.pm_symbol_node_t, node).opening_loc, as(c.pm_symbol_node_t, node).closing_loc },
        else => return,
    };
    const ot = text(t, open_loc);
    if (ot.len < 2 or ot[0] != '%' or close_loc.length == 0) return;
    const kind: u8 = if (ot.len == 2) 'Q' else ot[1];
    const want: [2]u8 = switch (kind) {
        'w', 'W', 'i', 'I' => .{ '[', ']' },
        'r' => .{ '{', '}' },
        'q', 'Q', 's', 'x' => .{ '(', ')' },
        else => return,
    };
    const old = ot[ot.len - 1];
    if (old == want[0]) return;
    const open = t.atLoc(open_loc) orelse return;
    const close = t.atLoc(close_loc) orelse return;
    const old_close = close.text[0];
    // The literal text, `#{}` aside.
    var depth: usize = 0;
    var tok = open.after();
    while (tok) |x| : (tok = x.after()) {
        if (x == close) break;
        switch (x.kind) {
            c.PM_TOKEN_EMBEXPR_BEGIN => depth += 1,
            c.PM_TOKEN_EMBEXPR_END => depth -|= 1,
            c.PM_TOKEN_STRING_CONTENT, c.PM_TOKEN_WORDS_SEP => if (depth == 0) {
                if (std.mem.indexOfAny(u8, x.text, &want) != null) return;
                var i: usize = 0;
                // In a regexp, `\(` is a regexp escape and stays one.
                if (kind != 'r') while (std.mem.indexOfScalarPos(u8, x.text, i, '\\')) |b| : (i = b + 2) {
                    if (b + 1 < x.text.len and (x.text[b + 1] == old or x.text[b + 1] == old_close)) return;
                };
            },
            else => {},
        }
    }
    const new_open = std.fmt.allocPrint(t.arena, "{s}{c}", .{ ot[0 .. ot.len - 1], want[0] }) catch return;
    const new_close = std.fmt.allocPrint(t.arena, "{c}{s}", .{ want[1], close.text[1..] }) catch return;
    open.text = new_open;
    close.text = new_close;
    // Other rules read the delimiters (`%Q(` → `%(`): another round.
    t.rebuild = true;
}

/// No comma after the last argument, element or pair.
fn trailingComma(t: *Tree, node: *Node) void {
    const close_loc: c.pm_location_t = switch (node.kind) {
        c.PM_CALL_NODE => blk: {
            const call = as(c.pm_call_node_t, node);
            const open = text(t, call.opening_loc);
            if (call.arguments == null or !(std.mem.eql(u8, open, "(") or std.mem.eql(u8, open, "["))) return;
            break :blk call.closing_loc;
        },
        c.PM_ARRAY_NODE => blk: {
            const a = as(c.pm_array_node_t, node);
            if (!std.mem.eql(u8, text(t, a.opening_loc), "[")) return;
            break :blk a.closing_loc;
        },
        c.PM_HASH_NODE => as(c.pm_hash_node_t, node).closing_loc,
        else => return,
    };
    const close = t.atLoc(close_loc) orelse return;
    var prev = close.previous();
    while (prev) |p| : (prev = p.previous()) {
        switch (p.kind) {
            c.PM_TOKEN_NEWLINE, c.PM_TOKEN_IGNORED_NEWLINE, c.PM_TOKEN_COMMENT => continue,
            c.PM_TOKEN_COMMA => p.deleted = true,
            else => {},
        }
        break;
    }
}

/// `return x` in tail position → `x`.
fn tail(t: *Tree, node: *Node, arrays: bool) error{OutOfMemory}!void {
    switch (node.kind) {
        c.PM_STATEMENTS_NODE => {
            const items = node.children.items;
            if (items.len > 0) try tail(t, items[items.len - 1], arrays);
        },
        c.PM_RETURN_NODE => {
            const args = if (node.children.items.len == 1) node.children.items[0] else return;
            if (args.kind != c.PM_ARGUMENTS_NODE) return;
            if (args.children.items.len > 1) {
                if (arrays) try returnArray(t, node, args);
                return;
            }
            if (args.children.items.len != 1) return;
            const value = args.children.items[0];
            if (value.kind == c.PM_SPLAT_NODE) return;
            t.replace(node, value);
        },
        c.PM_BEGIN_NODE => {
            // The body, or its `else` when there is one, and each `rescue`;
            // never the `ensure`.
            const b = as(c.pm_begin_node_t, node);
            if (node.child(b.else_clause)) |e| {
                try tail(t, e, arrays);
            } else if (node.child(b.statements)) |st| try tail(t, st, arrays);
            var rescue = node.child(b.rescue_clause);
            while (rescue) |r| {
                if (r.child(as(c.pm_rescue_node_t, r).statements)) |st| try tail(t, st, arrays);
                rescue = r.child(as(c.pm_rescue_node_t, r).subsequent);
            }
        },
        c.PM_IF_NODE, c.PM_UNLESS_NODE, c.PM_ELSE_NODE, c.PM_CASE_NODE, c.PM_CASE_MATCH_NODE, c.PM_WHEN_NODE, c.PM_IN_NODE => {
            // Each branch's last statement; the predicate and conditions aren't
            // in tail position.
            for (node.children.items, 0..) |ch, i| {
                switch (ch.kind) {
                    c.PM_STATEMENTS_NODE, c.PM_ELSE_NODE, c.PM_IF_NODE, c.PM_WHEN_NODE, c.PM_IN_NODE => {
                        if (i == 0 and (node.kind == c.PM_IF_NODE or node.kind == c.PM_UNLESS_NODE)) continue;
                        if (ch.kind == c.PM_IF_NODE and node.kind != c.PM_IF_NODE) continue;
                        try tail(t, ch, arrays);
                    },
                    else => {},
                }
            }
        },
        else => {},
    }
}

/// `return a, b` → `[a, b]`.
fn returnArray(t: *Tree, ret: *Node, args: *Node) !void {
    for (args.children.items) |a| if (a.kind == c.PM_KEYWORD_HASH_NODE) return;
    const kw = ret.firstLive() orelse return;
    const first = args.firstLive() orelse return;
    const last = args.lastLive() orelse return;
    const array = try t.arena.create(Node);
    var flags: u32 = 0;
    for (args.children.items) |a| if (a.kind == c.PM_SPLAT_NODE) {
        flags |= c.PM_ARRAY_NODE_FLAGS_CONTAINS_SPLAT;
    };
    array.* = .{ .slot = ret.slot, .kind = c.PM_ARRAY_NODE, .flags = flags, .start = args.start, .end = args.end, .parent = ret.parent };
    array.children = args.children;
    for (array.children.items) |ch| ch.parent = array;
    kw.deleted = true;
    const open = try t.insertBefore(first, c.PM_TOKEN_BRACKET_LEFT_ARRAY, "[", first.gap);
    first.gap = "";
    const close = try t.insertAfter(last, c.PM_TOKEN_BRACKET_RIGHT, "]", "");
    for ([_]*Token{ open, close }) |x| {
        _ = x.node.tokens.pop();
        x.node = array;
        try array.tokens.append(t.arena, x);
    }
    if (ret.parent) |p| {
        for (p.children.items) |*ch| if (ch.* == ret) {
            ch.* = array;
        };
    }
    array.rebind(ret.first, ret.last, open, close);
}

/// Whether `name` is a Ruby keyword, by Prism.
pub fn isKeyword(name: []const u8) bool {
    return c.pm_string_query_keyword(name.ptr, name.len, "UTF-8", "UTF-8".len, null, 0) == c.PM_STRING_QUERY_TRUE;
}

/// `self.foo` → `foo`, unless `foo` is a local, a keyword, a setter or an
/// operator.
const kernel_methods = [_][]const u8{
    "__callee__", "__dir__",         "__method__", "abort",            "at_exit",     "autoload",         "autoload?", "autoload_relative",
    "binding",    "block_given?",    "caller",     "caller_locations", "catch",       "eval",             "exec",      "exit",
    "exit!",      "fail",            "fork",       "format",           "gets",        "global_variables", "iterator?", "lambda",
    "load",       "local_variables", "loop",       "open",             "p",           "print",            "printf",    "proc",
    "putc",       "puts",            "raise",      "rand",             "readline",    "readlines",        "require",   "require_relative",
    "select",     "set_trace_func",  "sleep",      "spawn",            "sprintf",     "srand",            "syscall",   "system",
    "test",       "throw",           "trace_var",  "trap",             "untrace_var", "warn",
};

fn redundantSelf(t: *Tree, node: *Node) !void {
    const call = as(c.pm_call_node_t, node);
    const recv = call.receiver orelse return;
    if (recv.*.type != c.PM_SELF_NODE) return;
    const op = t.atLoc(call.call_operator_loc) orelse return;
    if (!std.mem.eql(u8, op.text, ".")) return;
    const name = node.value;
    if (name.len == 0 or !(std.ascii.isLower(name[0]) or name[0] == '_')) return;
    if (std.mem.endsWith(u8, name, "=") or call.equal_loc.length != 0 or isKeyword(name)) return;
    // `self.select`: Kernel has one too.
    for (kernel_methods) |k| if (std.mem.eql(u8, k, name)) return;
    // `self.foo = …`'s value or `foo +=`: the receiver is needed.
    if (node.parent) |p| switch (p.kind) {
        c.PM_CALL_OPERATOR_WRITE_NODE, c.PM_CALL_OR_WRITE_NODE, c.PM_CALL_AND_WRITE_NODE => return,
        else => {},
    };
    if (isLocal(t, node, call.name)) return;
    // A local of that name assigned earlier in the method, in a block too.
    var scope = node.parent;
    while (scope) |sc| : (scope = sc.parent) if (sc.kind == c.PM_DEF_NODE) break;
    if (scope) |sc| if (writesLocal(sc, name, node.start)) return;
    // By tokens: a heredoc argument stays where it is.
    const self_tok = node.child(recv).?.firstLive() orelse return;
    const msg = t.atLoc(call.message_loc) orelse return;
    msg.gap = self_tok.gap;
    self_tok.remove();
    op.remove();
    t.changed(node);
}

/// Whether a ternary's condition is an operator expression, which wants
/// parentheses: `a > b`, `a && b`, `!a`.
fn complexCondition(node: *const Node) bool {
    return switch (node.kind) {
        // RuboCop counts `$1` as complex.
        c.PM_AND_NODE, c.PM_OR_NODE, c.PM_NUMBERED_REFERENCE_READ_NODE => true,
        c.PM_CALL_NODE => blk: {
            const call = as(c.pm_call_node_t, node);
            if (call.call_operator_loc.length != 0 or call.opening_loc.length != 0) break :blk false;
            const name = node.value;
            break :blk name.len > 0 and !std.ascii.isAlphabetic(name[0]) and name[0] != '_' and name[0] != '[';
        },
        else => false,
    };
}

/// A ternary's condition in parentheses when complex, without when simple.
fn ternaryParens(t: *Tree, node: *Node) !void {
    const n = as(c.pm_if_node_t, node);
    if (n.if_keyword_loc.length != 0) return;
    const pred = node.child(n.predicate) orelse return;
    if (pred.kind == c.PM_PARENTHESES_NODE) {
        if (pred.children.items.len != 1 or pred.children.items[0].children.items.len != 1) return;
        const inner = pred.children.items[0].children.items[0];
        if (complexCondition(inner) or isAssignment(inner.kind)) return;
        // `(a.b c) ? x : y` → `a.b(c) ? x : y`.
        if (loose(inner)) {
            if (inner.kind != c.PM_CALL_NODE or isBinary(inner) or as(c.pm_call_node_t, inner).equal_loc.length != 0) return;
            const args = inner.child(as(c.pm_call_node_t, inner).arguments) orelse return;
            t.replace(pred, inner);
            try @import("calls.zig").wrapArguments(t, inner, args);
            t.changed(inner);
            return;
        }
        t.replace(pred, inner);
        return;
    }
    if (complexCondition(pred)) _ = try t.parenthesize(pred);
}

/// An expression parentheses can't go from without changing how it parses
/// next to its neighbours: an operator expression, a ternary, a range,
/// `and`/`or`/`not`, a command call (`foo a`).
fn loose(node: *const Node) bool {
    return switch (node.kind) {
        c.PM_IF_NODE, c.PM_UNLESS_NODE, c.PM_RANGE_NODE, c.PM_FLIP_FLOP_NODE, c.PM_MATCH_PREDICATE_NODE, c.PM_MATCH_REQUIRED_NODE, c.PM_RESCUE_MODIFIER_NODE => true,
        c.PM_AND_NODE, c.PM_OR_NODE => true,
        c.PM_CALL_NODE => blk: {
            const call = as(c.pm_call_node_t, node);
            if (std.mem.eql(u8, node.value, "!") and call.message_loc.length == 3) break :blk true; // not
            if (isBinary(node)) break :blk true;
            // An attribute or index write.
            if (call.equal_loc.length != 0) break :blk true;
            // A command: arguments without parentheses.
            break :blk call.arguments != null and call.opening_loc.length == 0 and
                node.value.len > 0 and (std.ascii.isAlphabetic(node.value[0]) or node.value[0] == '_');
        },
        // `yield a`, `super a`: commands too.
        c.PM_YIELD_NODE => as(c.pm_yield_node_t, node).arguments != null and as(c.pm_yield_node_t, node).lparen_loc.length == 0,
        c.PM_SUPER_NODE => as(c.pm_super_node_t, node).arguments != null and as(c.pm_super_node_t, node).lparen_loc.length == 0,
        else => isAssignment(node.kind) or node.kind == c.PM_MULTI_WRITE_NODE,
    };
}

/// `-a`, `!a`, `~a`.
fn unary(node: *const Node) bool {
    const call = as(c.pm_call_node_t, node);
    if (call.receiver == null or call.call_operator_loc.length != 0 or call.opening_loc.length != 0 or call.arguments != null) return false;
    const name = node.value;
    return name.len > 0 and !std.ascii.isAlphabetic(name[0]) and name[0] != '_';
}

pub fn isBinaryCall(node: *const Node) bool {
    return isBinary(node);
}

fn isBinary(node: *const Node) bool {
    const call = as(c.pm_call_node_t, node);
    if (call.receiver == null or call.call_operator_loc.length != 0 or call.opening_loc.length != 0 or call.arguments == null) return false;
    const name = node.value;
    return name.len > 0 and !std.ascii.isAlphabetic(name[0]) and name[0] != '_' and name[0] != '[';
}

/// Whether `node` is `&&`/`||`, which binds tighter than `and`/`or` and
/// assignment.
fn symbolicLogic(t: *const Tree, node: *const Node) bool {
    const loc = switch (node.kind) {
        c.PM_AND_NODE => as(c.pm_and_node_t, node).operator_loc,
        c.PM_OR_NODE => as(c.pm_or_node_t, node).operator_loc,
        else => return false,
    };
    const op = t.atLoc(loc) orelse return false;
    return std.mem.eql(u8, op.text, "&&") or std.mem.eql(u8, op.text, "||");
}

/// `x = (y)`, `foo((y))`, `(1.4).seconds`, `!(a.b)`, `return (y)`: the
/// parentheses go where they change nothing.
fn redundantParens(t: *Tree, node: *Node) void {
    if (node.children.items.len != 1) return;
    const stmts = node.children.items[0];
    if (stmts.kind != c.PM_STATEMENTS_NODE or stmts.children.items.len != 1) return;
    const inner = stmts.children.items[0];
    if (t.holdsHeredoc(inner)) return;
    const parent = node.parent orelse return;
    const open = node.firstLive() orelse return;
    const ok = switch (parent.kind) {
        // An assigned value.
        else => if (isAssignment(parent.kind) and parent.children.items[parent.children.items.len - 1] == node)
            inner.kind != c.PM_SINGLETON_CLASS_NODE and (!loose(inner) or symbolicLogic(t, inner) or inner.kind == c.PM_RESCUE_MODIFIER_NODE)
        else
            false,
        c.PM_ARGUMENTS_NODE => blk: {
            const owner = parent.parent orelse break :blk false;
            switch (owner.kind) {
                // `break(x)` stays.
                c.PM_RETURN_NODE, c.PM_NEXT_NODE, c.PM_BREAK_NODE => break :blk open.gap.len > 0 and !hasDoBlock(inner) and (!loose(inner) or symbolicLogic(t, inner)),
                // `super(a, (b || c))`, as in a call's parentheses.
                c.PM_SUPER_NODE => break :blk as(c.pm_super_node_t, owner).lparen_loc.length != 0 and
                    (!loose(inner) or (inner.kind == c.PM_CALL_NODE and isBinary(inner)) or inner.kind == c.PM_RANGE_NODE or symbolicLogic(t, inner)),
                c.PM_CALL_NODE => {},
                else => break :blk false,
            }
            const call = as(c.pm_call_node_t, owner);
            // `a[k] = (b)`, `a.b = (c)`: a setter's value keeps them, but
            // around what a `rescue` modifier became.
            if (call.equal_loc.length != 0 and parent.children.items[parent.children.items.len - 1] == node)
                break :blk inner.kind == c.PM_BEGIN_NODE or inner.kind == c.PM_RESCUE_MODIFIER_NODE;
            if (call.opening_loc.length != 0) {
                // In a call's parentheses: operators, ranges and assignments
                // too; `[(i + 1)]` keeps them.
                const index = std.mem.eql(u8, owner.value, "[]") or std.mem.eql(u8, owner.value, "[]=");
                break :blk !loose(inner) or (inner.kind == c.PM_CALL_NODE and isBinary(inner) and !index) or
                    inner.kind == c.PM_RANGE_NODE or symbolicLogic(t, inner) or
                    (isAssignment(inner.kind) and inner.kind != c.PM_MULTI_WRITE_NODE);
            }
            // `foo (b), c`: only what can't be read as more of the call, and
            // nothing starting like an operator (`foo +1` reads as `foo + 1`).
            const f = inner.firstLive() orelse break :blk false;
            if (f.text.len > 0 and std.mem.indexOfScalar(u8, "+-*&[:/?%<!~", f.text[0]) != null) {
                // `foo (+ x), y` stays.
                if (f.after()) |x| if (x.gap.len > 0) break :blk false;
                // `foo (-5), x` → `foo(-5, x)`: the call takes the parentheses.
                if (parent.children.items.len < 2 or parent.children.items[0] != node or loose(inner) or inner.kind == c.PM_HASH_NODE) break :blk false;
                if (open.previous()) |p| if (p.kind != c.PM_TOKEN_IDENTIFIER and p.kind != c.PM_TOKEN_METHOD_NAME) break :blk false;
                t.replace(node, inner);
                open.gap = "";
                @import("calls.zig").wrapArguments(t, owner, parent) catch {};
                return;
            }
            break :blk !loose(inner) and inner.kind != c.PM_HASH_NODE;
        },
        // `f a, k: (b.map do … end)`: bare, the `do` would go to `f`.
        c.PM_ASSOC_NODE => (!loose(inner) or symbolicLogic(t, inner)) and !hasDoBlock(inner),
        // `a && (!b)`, `a && (b.c)`, `a && (b && c)`; a comparison keeps them.
        c.PM_AND_NODE, c.PM_OR_NODE => blk: {
            if (!symbolicLogic(t, parent)) break :blk false;
            if (!loose(inner)) break :blk true;
            // The same `&&`, on one line; on the right that regroups
            // `a && (b && c)` as `(a && b) && c`, which means the same.
            // RuboCop does this for `&&` only.
            if (inner.kind != c.PM_AND_NODE or parent.kind != c.PM_AND_NODE or !symbolicLogic(t, inner)) break :blk false;
            const f = inner.firstLive() orelse break :blk false;
            const l = inner.lastLive() orelse break :blk false;
            if (!f.sameLine(l)) break :blk false;
            if (parent.children.items[0] != node) t.changed(parent);
            break :blk true;
        },
        // `*(a.b)`, `case (x)`.
        c.PM_SPLAT_NODE => !loose(inner),
        c.PM_CASE_NODE => parent.children.items[0] == node and !loose(inner),
        c.PM_ARRAY_NODE => !loose(inner) or symbolicLogic(t, inner),
        // A whole statement: `(a || b)` as a method's last line.
        c.PM_STATEMENTS_NODE => blk: {
            const owner = parent.parent orelse break :blk false;
            if (owner.kind == c.PM_PARENTHESES_NODE or owner.kind == c.PM_EMBEDDED_STATEMENTS_NODE) break :blk false;
            // A ternary's branches keep theirs.
            if (owner.kind == c.PM_IF_NODE and as(c.pm_if_node_t, owner).if_keyword_loc.length == 0) break :blk false;
            if (owner.kind == c.PM_ELSE_NODE) if (owner.parent) |p| if (p.kind == c.PM_IF_NODE and as(c.pm_if_node_t, p).if_keyword_loc.length == 0) break :blk false;
            const write = isAssignment(inner.kind) or (inner.kind == c.PM_CALL_NODE and as(c.pm_call_node_t, inner).equal_loc.length != 0);
            // `(a = b) if c` keeps them, and so do a `begin` body and an
            // endless def's.
            if (write) break :blk !modifierForm(owner) and owner.kind != c.PM_BEGIN_NODE and
                !(owner.kind == c.PM_DEF_NODE and as(c.pm_def_node_t, owner).equal_loc.length != 0);
            // A block's whole body: `{ |x| (x * 2) }`.
            if (owner.kind == c.PM_BLOCK_NODE and parent.children.items.len == 1 and inner.kind == c.PM_CALL_NODE and isBinary(inner)) break :blk true;
            break :blk !loose(inner) or symbolicLogic(t, inner);
        },
        c.PM_CALL_NODE => blk: {
            const call = as(c.pm_call_node_t, parent);
            // As a receiver: `(x).y`, `!(x)`, `-(x)`.
            if (parent.children.items.len == 0 or parent.children.items[0] != node or call.receiver == null) break :blk false;
            // `(a.b) + c`, `(@a) + c`: a binary operator's left side; `(-a)`
            // and `($1)` keep them, and `(self)`, which would let `+` be
            // private.
            if (isBinary(parent)) break :blk switch (inner.kind) {
                c.PM_NUMBERED_REFERENCE_READ_NODE, c.PM_BACK_REFERENCE_READ_NODE, c.PM_SELF_NODE => false,
                c.PM_CLASS_NODE, c.PM_SINGLETON_CLASS_NODE, c.PM_MODULE_NODE, c.PM_DEF_NODE, c.PM_CASE_NODE, c.PM_CASE_MATCH_NODE, c.PM_WHILE_NODE, c.PM_UNTIL_NODE, c.PM_FOR_NODE, c.PM_BEGIN_NODE => false,
                c.PM_CALL_NODE => !loose(inner) and !unary(inner),
                // `(-1) ** n`: `-1 ** n` is `-(1 ** n)`.
                c.PM_INTEGER_NODE, c.PM_FLOAT_NODE, c.PM_RATIONAL_NODE, c.PM_IMAGINARY_NODE => if (inner.firstLive()) |f| f.text[0] != '-' or !std.mem.eql(u8, parent.value, "**") else false,
                else => !loose(inner),
            };
            const index = std.mem.eql(u8, parent.value, "[]") or std.mem.eql(u8, parent.value, "[]=");
            if (call.call_operator_loc.length == 0 and !index and !std.mem.eql(u8, parent.value, "!") and !std.mem.eql(u8, parent.value, "-@")) break :blk false;
            if (std.mem.eql(u8, parent.value, "!") and call.message_loc.length == 3) break :blk false; // `not (x)`
            // `(+"x").y`: a unary operator binds looser than `.`.
            if (inner.kind == c.PM_CALL_NODE and as(c.pm_call_node_t, inner).arguments == null and as(c.pm_call_node_t, inner).call_operator_loc.length == 0 and
                inner.value.len > 0 and !std.ascii.isAlphabetic(inner.value[0]) and inner.value[0] != '_' and inner.value[0] != '[') break :blk false;
            // `(class << x; y; end)[0]`: a keyword's construct keeps them.
            switch (inner.kind) {
                c.PM_CLASS_NODE, c.PM_SINGLETON_CLASS_NODE, c.PM_MODULE_NODE, c.PM_DEF_NODE, c.PM_CASE_NODE, c.PM_CASE_MATCH_NODE, c.PM_WHILE_NODE, c.PM_UNTIL_NODE, c.PM_FOR_NODE => break :blk false,
                else => {},
            }
            break :blk !loose(inner) and inner.kind != c.PM_HASH_NODE and inner.kind != c.PM_RESCUE_MODIFIER_NODE;
        },
    };
    if (!ok) return;
    // `foo (/x/) => 1`: the first key of a braceless hash that is a bare
    // call's first argument. One that would read as an operator takes the
    // call's parentheses: `foo(/x/ => 1)`.
    if (parent.kind == c.PM_ASSOC_NODE and parent.children.items[0] == node and open.gap.len > 0) if (keyedCall(parent)) |kc| {
        const f = inner.firstLive() orelse return;
        t.replace(node, inner);
        f.gap = open.gap;
        open.gap = "";
        const operator = f.text.len > 0 and std.mem.indexOfScalar(u8, "+-*&[/?%<!~", f.text[0]) != null;
        if (operator) {
            @import("calls.zig").wrapArguments(t, kc.call, kc.args) catch return;
            t.rebuild = true;
        }
        return;
    };
    // `foo (x)` and `foo (x).y`: a grouped first argument, the space-before-
    // parenthesis rule's to fix, not this one's.
    if (open.gap.len > 0) if (open.previous()) |p| if (p.kind == c.PM_TOKEN_IDENTIFIER or p.kind == c.PM_TOKEN_METHOD_NAME) {
        if (parent.kind != c.PM_ARGUMENTS_NODE or parent.children.items.len == 1) return;
    };
    // `-(1)` would become a negative literal; keep a number's sign apart.
    if (open.gap.len == 0) if (open.previous()) |p| if (p.text.len == 1 and (p.text[0] == '-' or p.text[0] == '+') and inner.kind != c.PM_CALL_NODE) return;
    // `(` / `[] # note` / `)` → `[] # note`; other comments keep them.
    var note: ?*Token = null;
    const ifirst = inner.firstLive() orelse return;
    const ilast = inner.lastLive() orelse return;
    const close = node.lastLive() orelse return;
    var scan: ?*Token = open;
    var past = false;
    while (scan) |x| {
        if (x == ifirst) {
            scan = ilast.after();
            past = true;
            continue;
        }
        if (x.kind == c.PM_TOKEN_COMMENT) {
            if (!past or note != null or !ilast.sameLine(x)) return;
            // `(` / `a # note` / `).b` keeps them.
            if (close.after()) |y| if (!y.isNewline()) return;
            note = x;
        }
        if (x == close) break;
        scan = x.after();
    }
    t.replace(node, inner);
    if (note) |cm| cm.deleted = false;
    // `((a))`: the inner pair's turn comes after a rebuild.
    if (inner.kind == c.PM_PARENTHESES_NODE) t.rebuild = true;
    // `case(x)` → `case x`.
    if (parent.kind == c.PM_CASE_NODE and open.gap.len == 0) if (inner.firstLive()) |f| {
        f.gap = " ";
    };
}

/// `if (x)` → `if x`.
fn conditionParens(t: *Tree, node: *Node, touching: bool) void {
    const pred: *const c.pm_node_t, const kw_loc = switch (node.kind) {
        c.PM_IF_NODE => .{ as(c.pm_if_node_t, node).predicate, as(c.pm_if_node_t, node).if_keyword_loc },
        c.PM_UNLESS_NODE => .{ as(c.pm_unless_node_t, node).predicate, as(c.pm_unless_node_t, node).unless_keyword_loc },
        c.PM_WHILE_NODE => .{ as(c.pm_while_node_t, node).predicate, as(c.pm_while_node_t, node).while_keyword_loc },
        else => .{ as(c.pm_until_node_t, node).predicate, as(c.pm_until_node_t, node).until_keyword_loc },
    };
    if (kw_loc.length == 0) return;
    // `begin … end while(x)` keeps them.
    if (node.flags & c.PM_LOOP_FLAGS_BEGIN_MODIFIER != 0 and (node.kind == c.PM_WHILE_NODE or node.kind == c.PM_UNTIL_NODE)) return;
    const parens = node.child(pred) orelse return;
    if (parens.kind != c.PM_PARENTHESES_NODE or parens.children.items.len != 1) return;
    const stmts = parens.children.items[0];
    if (stmts.kind != c.PM_STATEMENTS_NODE or stmts.children.items.len != 1) return;
    const inner = stmts.children.items[0];
    // `/(?<a>.)/ =~ x` assigns too, but reads as a match.
    if ((isAssignment(inner.kind) and inner.kind != c.PM_MATCH_WRITE_NODE) or inner.kind == c.PM_RESCUE_MODIFIER_NODE or hasDoBlock(inner)) return;
    const open = parens.firstLive() orelse return;
    // `if(x)` stays in the Rails styles: the parentheses touch the keyword.
    // Standard spaces the keyword first, then they go.
    if (open.gap.len == 0 and !touching) return;
    t.replace(parens, inner);
    if (open.gap.len == 0) if (inner.firstLive()) |f| {
        f.gap = " ";
    };
}

fn hasDoBlock(node: *const Node) bool {
    if (node.kind == c.PM_BLOCK_NODE or node.kind == c.PM_LAMBDA_NODE) {
        if (node.firstLive()) |f| if (f.kind == c.PM_TOKEN_KEYWORD_DO or f.kind == c.PM_TOKEN_KEYWORD_DO_BLOCK or f.kind == c.PM_TOKEN_KEYWORD_DO_LAMBDA) return true;
        for (node.tokens.items) |tok| if (!tok.deleted and std.mem.startsWith(u8, tok.text, "do") and tok.text.len == 2) return true;
    }
    for (node.children.items) |ch| if (hasDoBlock(ch)) return true;
    return false;
}

pub fn isAssignment(kind: c.pm_node_type_t) bool {
    return switch (kind) {
        c.PM_LOCAL_VARIABLE_WRITE_NODE,
        c.PM_LOCAL_VARIABLE_OR_WRITE_NODE,
        c.PM_LOCAL_VARIABLE_AND_WRITE_NODE,
        c.PM_LOCAL_VARIABLE_OPERATOR_WRITE_NODE,
        c.PM_INSTANCE_VARIABLE_WRITE_NODE,
        c.PM_INSTANCE_VARIABLE_OR_WRITE_NODE,
        c.PM_INSTANCE_VARIABLE_AND_WRITE_NODE,
        c.PM_INSTANCE_VARIABLE_OPERATOR_WRITE_NODE,
        c.PM_CLASS_VARIABLE_WRITE_NODE,
        c.PM_CLASS_VARIABLE_OR_WRITE_NODE,
        c.PM_CLASS_VARIABLE_AND_WRITE_NODE,
        c.PM_CLASS_VARIABLE_OPERATOR_WRITE_NODE,
        c.PM_GLOBAL_VARIABLE_WRITE_NODE,
        c.PM_GLOBAL_VARIABLE_OR_WRITE_NODE,
        c.PM_GLOBAL_VARIABLE_AND_WRITE_NODE,
        c.PM_GLOBAL_VARIABLE_OPERATOR_WRITE_NODE,
        c.PM_CONSTANT_WRITE_NODE,
        c.PM_CONSTANT_OR_WRITE_NODE,
        c.PM_CONSTANT_AND_WRITE_NODE,
        c.PM_CONSTANT_OPERATOR_WRITE_NODE,
        c.PM_CONSTANT_PATH_WRITE_NODE,
        c.PM_CONSTANT_PATH_OR_WRITE_NODE,
        c.PM_CONSTANT_PATH_AND_WRITE_NODE,
        c.PM_CONSTANT_PATH_OPERATOR_WRITE_NODE,
        c.PM_MULTI_WRITE_NODE,
        c.PM_CALL_OR_WRITE_NODE,
        c.PM_CALL_AND_WRITE_NODE,
        c.PM_CALL_OPERATOR_WRITE_NODE,
        c.PM_INDEX_OR_WRITE_NODE,
        c.PM_INDEX_AND_WRITE_NODE,
        c.PM_INDEX_OPERATOR_WRITE_NODE,
        c.PM_MATCH_WRITE_NODE,
        => true,
        else => false,
    };
}

/// A `\\` that ends a line Ruby would continue anyway goes: after an operator,
/// a comma or an opening bracket, or before a leading `.`.
fn continuations(t: *Tree) !void {
    var tok = t.head;
    while (tok) |x| : (tok = x.next) {
        if (x.deleted) continue;
        const bs = std.mem.indexOfScalar(u8, x.gap, '\\') orelse continue;
        const p = x.previous() orelse continue;
        const before_ok = switch (p.kind) {
            c.PM_TOKEN_COMMA,
            c.PM_TOKEN_PARENTHESIS_LEFT,
            c.PM_TOKEN_BRACKET_LEFT_ARRAY,
            c.PM_TOKEN_BRACE_LEFT,
            c.PM_TOKEN_AMPERSAND_AMPERSAND,
            c.PM_TOKEN_PIPE_PIPE,
            c.PM_TOKEN_PLUS,
            c.PM_TOKEN_MINUS,
            c.PM_TOKEN_STAR,
            c.PM_TOKEN_SLASH,
            c.PM_TOKEN_EQUAL,
            c.PM_TOKEN_PIPE_PIPE_EQUAL,
            c.PM_TOKEN_AMPERSAND_AMPERSAND_EQUAL,
            c.PM_TOKEN_PLUS_EQUAL,
            c.PM_TOKEN_MINUS_EQUAL,
            c.PM_TOKEN_EQUAL_EQUAL,
            c.PM_TOKEN_EQUAL_GREATER,
            c.PM_TOKEN_LESS_LESS,
            c.PM_TOKEN_KEYWORD_AND,
            c.PM_TOKEN_KEYWORD_OR,
            => true,
            else => false,
        };
        // A leading `.`, or `&&`/`||`, which Ruby 4 reads as continuing the line.
        const after_ok = x.kind == c.PM_TOKEN_DOT or x.kind == c.PM_TOKEN_AMPERSAND_DOT or
            x.kind == c.PM_TOKEN_AMPERSAND_AMPERSAND or x.kind == c.PM_TOKEN_PIPE_PIPE;
        if (!before_ok and !after_ok) continue;
        // The `\\` and its newline become a newline token.
        const nl = std.mem.indexOfScalarPos(u8, x.gap, bs, '\n') orelse continue;
        _ = try t.insertBefore(x, c.PM_TOKEN_IGNORED_NEWLINE, "\n", x.gap[0..bs]);
        x.gap = x.gap[nl + 1 ..];
    }
}

/// A `;` that ends its line goes.
fn semicolons(t: *Tree) void {
    var tok = t.head;
    while (tok) |x| : (tok = x.next) {
        if (x.deleted or x.kind != c.PM_TOKEN_SEMICOLON) continue;
        const n = x.after() orelse {
            x.deleted = true;
            continue;
        };
        if (n.isNewline()) x.deleted = true;
    }
}

/// `Foo::bar` → `Foo.bar`.
fn colonCall(t: *Tree, node: *Node) void {
    const call = as(c.pm_call_node_t, node);
    if (call.receiver == null or call.message_loc.length == 0) return;
    const op = t.atLoc(call.call_operator_loc) orelse return;
    if (!std.mem.eql(u8, op.text, "::")) return;
    const name = text(t, call.message_loc);
    if (name.len == 0 or std.ascii.isUpper(name[0]) or !(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) return;
    // `Java::java`: JRuby's package syntax.
    const recv = node.child(call.receiver) orelse return;
    if (recv.kind == c.PM_CONSTANT_READ_NODE and std.mem.eql(u8, recv.value, "Java")) return;
    op.text = ".";
    op.kind = c.PM_TOKEN_DOT;
}

/// `def foo a` → `def foo(a)`.
fn defWithParens(t: *Tree, node: *Node) !void {
    const def = as(c.pm_def_node_t, node);
    if (def.lparen_loc.length != 0) return;
    const params = node.child(def.parameters) orelse return;
    const first = params.firstLive() orelse return;
    const last = params.lastLive() orelse return;
    const open = try t.insertBefore(first, c.PM_TOKEN_PARENTHESIS_LEFT, "(", "");
    open.node = node;
    first.gap = "";
    const close = try t.insertAfter(last, c.PM_TOKEN_PARENTHESIS_RIGHT, ")", "");
    close.node = node;
    if (node.last == params.last) node.rebind(node.first, node.last, node.first, close);
}

pub fn as(comptime T: type, node: *const Node) *const T {
    return @ptrCast(@alignCast(node.pm.?));
}

/// Remove a pair of tokens, keeping the code after them apart from the code
/// before.
fn deletePair(open: *Token, close: *Token) void {
    open.deleted = true;
    close.deleted = true;
    if (close.after()) |n| {
        if (n.gap.len == 0 and !isTerminator(n)) n.gap = " ";
    }
}

fn isTerminator(tok: *const Token) bool {
    return switch (tok.kind) {
        c.PM_TOKEN_NEWLINE, c.PM_TOKEN_IGNORED_NEWLINE, c.PM_TOKEN_SEMICOLON, c.PM_TOKEN_COMMENT => true,
        else => false,
    };
}

/// `def foo()` → `def foo`.
fn defWithoutParens(t: *Tree, node: *Node) void {
    const def = as(c.pm_def_node_t, node);
    if (def.parameters != null) return;
    const open = t.atLoc(def.lparen_loc) orelse return;
    const close = t.atLoc(def.rparen_loc) orelse return;
    // `def foo() end` needs them.
    const n = close.after() orelse return;
    if (!isTerminator(n) and n.kind != c.PM_TOKEN_EQUAL) return;
    deletePair(open, close);
}

/// `foo()` → `foo`, unless that would read a local or a constant.
fn callWithoutParens(t: *Tree, node: *Node) void {
    const call = as(c.pm_call_node_t, node);
    if (call.arguments != null) return;
    // `foo() { }` → `foo { }`; `foo(&b)` has an argument.
    if (call.block) |b| if (b.*.type != c.PM_BLOCK_NODE) return;
    if (call.message_loc.length == 0) return; // foo.()
    const open = t.atLoc(call.opening_loc) orelse return;
    const close = t.atLoc(call.closing_loc) orelse return;
    if (!std.mem.eql(u8, open.text, "(")) return;
    const name = node.value;
    if (name.len == 0 or std.ascii.isUpper(name[0])) return;
    if (call.receiver == null and isLocal(t, node, call.name)) return;
    // RuboCop leaves them when a comment ends the line.
    var tok = close.after();
    while (tok) |x| : (tok = x.after()) {
        if (x.kind == c.PM_TOKEN_COMMENT) return;
        if (x.isNewline()) break;
    }
    // `foo.bar ()`'s parentheses could hold an argument.
    deletePair(open, close);
}

/// Whether `name` is assigned in `node` before `before`.
fn writesLocal(node: *const Node, name: []const u8, before: u32) bool {
    switch (node.kind) {
        c.PM_LOCAL_VARIABLE_WRITE_NODE, c.PM_LOCAL_VARIABLE_TARGET_NODE, c.PM_REQUIRED_PARAMETER_NODE, c.PM_OPTIONAL_PARAMETER_NODE => if (std.mem.eql(u8, node.value, name) and node.start < before) return true,
        else => {},
    }
    for (node.children.items) |ch| if (writesLocal(ch, name, before)) return true;
    return false;
}

/// Whether a local of that name is in scope at `node`.
pub fn isLocal(t: *const Tree, node: *const Node, name: c.pm_constant_id_t) bool {
    _ = t;
    var up = node.parent;
    while (up) |u| : (up = u.parent) {
        const pm = u.pm orelse continue;
        const locals: c.pm_constant_id_list_t, const closed = switch (pm.type) {
            c.PM_DEF_NODE => .{ as(c.pm_def_node_t, u).locals, true },
            c.PM_CLASS_NODE => .{ as(c.pm_class_node_t, u).locals, true },
            c.PM_MODULE_NODE => .{ as(c.pm_module_node_t, u).locals, true },
            c.PM_SINGLETON_CLASS_NODE => .{ as(c.pm_singleton_class_node_t, u).locals, true },
            c.PM_PROGRAM_NODE => .{ as(c.pm_program_node_t, u).locals, true },
            c.PM_BLOCK_NODE => .{ as(c.pm_block_node_t, u).locals, false },
            c.PM_LAMBDA_NODE => .{ as(c.pm_lambda_node_t, u).locals, false },
            else => continue,
        };
        if (locals.size > 0) for (locals.ids[0..locals.size]) |id| if (id == name) return true;
        if (closed) return false;
    }
    return false;
}
