//! Style rules: rewrites of the tree into code that means the same.

const std = @import("std");
const c = @import("prism_c");
const prism = @import("../frontend/prism.zig");
const tree = @import("tree.zig");
const Rules = @import("rules.zig").Rules;
const Node = tree.Node;
const Token = tree.Token;
const Tree = tree.Tree;
const lines = @import("lines.zig");

pub fn run(t: *Tree, rules: Rules) !void {
    try walk(t, rules, t.root);
    if (rules.semicolons) semicolons(t);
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
            try commandParens(t, operand);
        }
    }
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
            if (rules.tlo_parens) statementCallBare(t, node);
            if (rules.call_without_parens) callWithoutParens(t, node);
            if (rules.colon_call) colonCall(t, node);
        },
        c.PM_STRING_NODE, c.PM_INTERPOLATED_STRING_NODE => {
            if (rules.percent_q) percentQ(t, node);
            if (rules.double_quotes and node.kind == c.PM_STRING_NODE) try doubleQuotes(t, node);
        },
        c.PM_HASH_NODE, c.PM_KEYWORD_HASH_NODE => if (rules.hash_labels) try hashLabels(t, node, rules.no_mixed_keys),
        c.PM_LAMBDA_NODE => if (rules.lambda_parens) try lambdaParens(t, node),
        else => {},
    }
    if (rules.percent_delimiters) percentDelimiters(t, node);
    if (rules.trailing_commas) trailingComma(t, node);
    if (rules.redundant_return) switch (node.kind) {
        c.PM_DEF_NODE => if (node.child(as(c.pm_def_node_t, node).body)) |b| try tail(t, b, rules.return_arrays),
        c.PM_LAMBDA_NODE => if (node.child(as(c.pm_lambda_node_t, node).body)) |b| try tail(t, b, rules.return_arrays),
        else => {},
    };
    switch (node.kind) {
        c.PM_IF_NODE, c.PM_UNLESS_NODE, c.PM_WHILE_NODE, c.PM_UNTIL_NODE => {
            if (rules.condition_parens) conditionParens(t, node);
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
fn doubleQuotes(t: *Tree, node: *Node) !void {
    const n = as(c.pm_string_node_t, node);
    // Tokens, not source: `%q` may have become `'` already.
    const open = t.atLoc(n.opening_loc) orelse return;
    const close = t.atLoc(n.closing_loc) orelse return;
    const open_text = open.text;
    const close_text = close.text;
    if (!std.mem.eql(u8, open_text, "'")) return;
    if (!std.mem.eql(u8, close_text, "'") and !std.mem.eql(u8, close_text, "':")) return;
    if (interpolated(node)) return;
    const raw = text(t, n.content_loc);
    if (std.mem.indexOfScalar(u8, raw, '\n') != null or std.mem.indexOfScalar(u8, raw, '"') != null) return;
    for ([_][]const u8{ "#{", "#@", "#$" }) |x| if (std.mem.indexOf(u8, raw, x) != null) return;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, raw, i, '\\')) |b| {
        if (b + 1 >= raw.len or raw[b + 1] != '\'') return;
        i = b + 2;
    }
    open.text = "\"";
    close.text = if (close_text.len == 2) "\":" else "\"";
    if (raw.len > 0) {
        const content = t.atLoc(n.content_loc) orelse return;
        content.text = try std.mem.replaceOwned(u8, t.arena, content.text, "\\'", "'");
    }
}

/// `%q(a)` → `'a'`, `%Q(a)` → `"a"`, the other quote when the content holds
/// one; not when it holds both or a backslash.
fn percentQ(t: *Tree, node: *Node) void {
    const open_loc, const close_loc = if (node.kind == c.PM_STRING_NODE)
        .{ as(c.pm_string_node_t, node).opening_loc, as(c.pm_string_node_t, node).closing_loc }
    else
        .{ as(c.pm_interpolated_string_node_t, node).opening_loc, as(c.pm_interpolated_string_node_t, node).closing_loc };
    const open_text = text(t, open_loc);
    if (open_text.len != 3 or open_text[0] != '%' or (open_text[1] != 'q' and open_text[1] != 'Q')) return;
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

fn labelable(name: []const u8) bool {
    if (name.len == 0) return false;
    const first = name[0];
    if (!(std.ascii.isAlphabetic(first) or first == '_' or first >= 0x80)) return false;
    for (name[1..], 1..) |ch, i| {
        if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch >= 0x80) continue;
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
            if (open.len == 0 or sym.closing_loc.length == 2) return true;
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

/// Whether `node` is a statement: in a body, not inside `#{}` or `( )`.
fn isStatement(node: *const Node) bool {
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
            if (std.mem.eql(u8, text(t, bn.opening_loc), "{")) return;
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
                while (std.mem.indexOfScalarPos(u8, x.text, i, '\\')) |b| : (i = b + 2) {
                    if (b + 1 < x.text.len and (x.text[b + 1] == old or x.text[b + 1] == old_close)) return;
                }
            },
            else => {},
        }
    }
    const new_open = std.fmt.allocPrint(t.arena, "{s}{c}", .{ ot[0 .. ot.len - 1], want[0] }) catch return;
    const new_close = std.fmt.allocPrint(t.arena, "{c}{s}", .{ want[1], close.text[1..] }) catch return;
    open.text = new_open;
    close.text = new_close;
}

/// No comma after the last argument, element or pair.
fn trailingComma(t: *Tree, node: *Node) void {
    const close_loc: c.pm_location_t = switch (node.kind) {
        c.PM_CALL_NODE => blk: {
            const call = as(c.pm_call_node_t, node);
            if (call.arguments == null or !std.mem.eql(u8, text(t, call.opening_loc), "(")) return;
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
    for (args.children.items) |a| if (a.kind == c.PM_SPLAT_NODE or a.kind == c.PM_KEYWORD_HASH_NODE) return;
    const kw = ret.firstLive() orelse return;
    const first = args.firstLive() orelse return;
    const last = args.lastLive() orelse return;
    const array = try t.arena.create(Node);
    array.* = .{ .slot = ret.slot, .kind = c.PM_ARRAY_NODE, .flags = 0, .start = args.start, .end = args.end, .parent = ret.parent };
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

/// `a; b` on one line → two lines, `b` under `a`. Runs after spacing, which
/// can move `a`.
pub fn splitSemicolons(t: *Tree, node: *Node) !void {
    for (node.children.items) |ch| try splitSemicolons(t, ch);
    if (node.kind != c.PM_STATEMENTS_NODE) return;
    const items = node.children.items;
    if (items.len < 2) return;
    const first = items[0].firstLive() orelse return;
    var col: usize = 0;
    var x: ?*const Token = first;
    while (x) |y| {
        if (!y.deleted) {
            if (y != first) col += lines.chars(y.text);
            const g = y.gap;
            const from = if (std.mem.lastIndexOfScalar(u8, g, '\n')) |i| i + 1 else 0;
            const at_start = from > 0 or y.prev == null or (y.prev.?.endsLine() and !y.prev.?.deleted);
            // Indentation tabs count two, as the indentation rule makes them.
            for (g[from..]) |ch| col += if (at_start and ch == '\t') 2 else if (ch & 0xC0 != 0x80) 1 else 0;
            if (at_start) break;
        }
        const p = y.prev orelse break;
        if (!p.deleted and p.endsLine()) break;
        x = p;
    }
    const indent = try t.arena.alloc(u8, col);
    @memset(indent, ' ');
    for (items[0 .. items.len - 1], items[1..]) |a, b| {
        const last = a.lastLive() orelse continue;
        const semi = last.after() orelse continue;
        if (semi.kind != c.PM_TOKEN_SEMICOLON) continue;
        const next = semi.after() orelse continue;
        if (b.firstLive() != next) continue;
        semi.text = "\n";
        semi.kind = c.PM_TOKEN_NEWLINE;
        semi.gap = "";
        next.gap = indent;
    }
}

/// `if (x)` → `if x`.
fn conditionParens(t: *Tree, node: *Node) void {
    const pred: *const c.pm_node_t, const kw_loc = switch (node.kind) {
        c.PM_IF_NODE => .{ as(c.pm_if_node_t, node).predicate, as(c.pm_if_node_t, node).if_keyword_loc },
        c.PM_UNLESS_NODE => .{ as(c.pm_unless_node_t, node).predicate, as(c.pm_unless_node_t, node).unless_keyword_loc },
        c.PM_WHILE_NODE => .{ as(c.pm_while_node_t, node).predicate, as(c.pm_while_node_t, node).while_keyword_loc },
        else => .{ as(c.pm_until_node_t, node).predicate, as(c.pm_until_node_t, node).until_keyword_loc },
    };
    if (kw_loc.length == 0) return;
    const parens = node.child(pred) orelse return;
    if (parens.kind != c.PM_PARENTHESES_NODE or parens.children.items.len != 1) return;
    const stmts = parens.children.items[0];
    if (stmts.kind != c.PM_STATEMENTS_NODE or stmts.children.items.len != 1) return;
    const inner = stmts.children.items[0];
    if (isAssignment(inner.kind) or inner.kind == c.PM_RESCUE_MODIFIER_NODE or hasDoBlock(inner)) return;
    const open = parens.firstLive() orelse return;
    // `if(x)` stays: the parentheses touch the keyword.
    if (open.gap.len == 0) return;
    t.replace(parens, inner);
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
    if (call.arguments != null or call.block != null) return;
    if (call.message_loc.length == 0) return; // foo.()
    const open = t.atLoc(call.opening_loc) orelse return;
    const close = t.atLoc(call.closing_loc) orelse return;
    if (!std.mem.eql(u8, open.text, "(")) return;
    const name = node.value;
    if (name.len == 0 or std.ascii.isUpper(name[0])) return;
    if (call.receiver == null and isLocal(t, node, call.name)) return;
    // `foo.bar ()`'s parentheses could hold an argument.
    deletePair(open, close);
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
