//! Style rules that rebuild structure. Each changes tokens and sets
//! `Tree.rebuild`, and the tree is rebuilt from its print before layout.

const std = @import("std");
const c = @import("prism_c");
const tree = @import("tree.zig");
const style = @import("style.zig");
const Rules = @import("rules.zig").Rules;
const Token = tree.Token;
const Tree = tree.Tree;
const Node = tree.Node;

fn as(comptime T: type, node: *const Node) *const T {
    return @ptrCast(@alignCast(node.pm.?));
}

pub fn visit(t: *Tree, rules: Rules, node: *Node) !void {
    switch (node.kind) {
        c.PM_ALIAS_METHOD_NODE => if (rules.alias_method) try aliasMethod(t, node),
        c.PM_RESCUE_MODIFIER_NODE => if (rules.rescue_modifier) try rescueModifier(t, node),
        c.PM_IF_NODE, c.PM_UNLESS_NODE, c.PM_CASE_NODE => {
            if (rules.small_rewrites and node.kind != c.PM_CASE_NODE) multilineThen(t, node);
            if (rules.small_rewrites and node.kind == c.PM_CASE_NODE) try emptyCaseCondition(t, node);
            if (rules.small_rewrites and node.kind != c.PM_CASE_NODE) try oneLineConditional(t, node);
            if (rules.small_rewrites and node.kind == c.PM_UNLESS_NODE and !node.rewritten) try unlessElse(t, node);
            if (rules.small_rewrites and node.kind == c.PM_IF_NODE) try nestedTernary(t, node);
            if (rules.multiline_modifier and node.kind != c.PM_CASE_NODE) try multilineModifier(t, node);
            if (rules.conditional_assignment) try conditionalAssignment(t, node);
            if (rules.small_rewrites and node.kind == c.PM_IF_NODE) try redundantConditional(t, node);
            if (rules.small_rewrites and node.kind != c.PM_CASE_NODE and !node.rewritten) try ifWithSemicolon(t, node);
            if (rules.small_rewrites and node.kind != c.PM_CASE_NODE) {
                try modifierOfModifier(t, node);
                try redundantCondition(t, node);
                try orAssignment(t, node);
                try conditionCalls(t, node);
                literalCondition(t, node);
            }
        },
        c.PM_WHEN_NODE => {
            if (rules.when_then) whenThen(t, node);
            if (rules.small_rewrites) try conditionCalls(t, node);
        },
        c.PM_WHILE_NODE, c.PM_UNTIL_NODE => if (rules.small_rewrites) {
            negatedLoop(t, node);
            loopDo(t, node);
            deadLoop(t, node);
        },
        c.PM_ELSE_NODE => {
            if (rules.if_inside_else) try ifInsideElse(t, node);
            if (rules.empty_else) emptyElse(t, node);
        },
        c.PM_LOCAL_VARIABLE_WRITE_NODE, c.PM_INSTANCE_VARIABLE_WRITE_NODE, c.PM_CLASS_VARIABLE_WRITE_NODE, c.PM_GLOBAL_VARIABLE_WRITE_NODE => {
            if (rules.small_rewrites and node.kind == c.PM_LOCAL_VARIABLE_WRITE_NODE) uselessAssignment(t, node);
            if (rules.redundant_begin) try assignedBegin(t, node);
            if (rules.self_assignment) try selfAssignment(t, node);
            if (rules.small_rewrites) try orAssignment(t, node);
        },
        c.PM_EMBEDDED_STATEMENTS_NODE => {
            if (rules.small_rewrites) try interpolatedToS(t, node);
            if (rules.interpolation_literals) try interpolation(t, node);
        },
        c.PM_EMBEDDED_VARIABLE_NODE => if (rules.interpolation_literals) try embeddedVariable(t, node),
        c.PM_LAMBDA_NODE => {
            if (rules.nil_lambda) nilLambda(t, node);
            if (rules.small_rewrites) emptyLambdaParameter(t, node);
        },
        c.PM_DEF_NODE => {
            if (rules.redundant_begin) redundantBegin(t, node);
            if (rules.small_rewrites) {
                colonDef(t, node);
                try trivialAccessor(t, node);
                classMethodReceiver(t, node);
                try redundantAssignment(t, node);
                operatorParameter(t, node);
                try keywordOrder(t, node);
            }
        },
        c.PM_CONSTANT_READ_NODE => if (rules.small_rewrites) deprecatedConstant(t, node),
        c.PM_BEGIN_NODE => if (rules.redundant_begin) standaloneBegin(t, node),
        c.PM_RESCUE_NODE => if (rules.small_rewrites) {
            rescueStandardError(t, node);
            unusedRescueVariable(t, node);
        },
        c.PM_LOCAL_VARIABLE_OPERATOR_WRITE_NODE => if (rules.small_rewrites) unusedOperatorWrite(t, node),
        c.PM_LOCAL_VARIABLE_OR_WRITE_NODE, c.PM_INSTANCE_VARIABLE_OR_WRITE_NODE, c.PM_CLASS_VARIABLE_OR_WRITE_NODE, c.PM_GLOBAL_VARIABLE_OR_WRITE_NODE, c.PM_LOCAL_VARIABLE_AND_WRITE_NODE, c.PM_INSTANCE_VARIABLE_AND_WRITE_NODE, c.PM_INDEX_OR_WRITE_NODE, c.PM_CALL_OR_WRITE_NODE => if (rules.redundant_begin) {
            try assignedBegin(t, node);
            try multilineMemoization(t, node);
        },
        c.PM_INTERPOLATED_REGULAR_EXPRESSION_NODE => if (rules.small_rewrites) constantRegexp(t, node),
        c.PM_CALL_NODE => {
            if (rules.mixin_grouping) try mixinGrouping(t, node);
            if (rules.redundant_require) redundantRequire(t, node);
            if (rules.small_rewrites) try eachWithObject(t, node);
        },
        c.PM_SPLAT_NODE => if (rules.small_rewrites) try redundantSplat(t, node),
        c.PM_BLOCK_NODE => {
            if (rules.it_parameter) itParameter(t, node);
            if (rules.nil_lambda) nilLambda(t, node);
            if (rules.redundant_begin) redundantBegin(t, node);
            if (rules.small_rewrites) {
                singleLineBraces(t, node);
                voidTail(t, node);
            }
        },
        else => {},
    }
}

/// A symbol for a method name: `:a`, or `:"a b"` when it needs quotes.
fn symbol(t: *Tree, name: []const u8) ![]const u8 {
    // Prism's query leaves out the unary operator names.
    const unary = std.mem.eql(u8, name, "+@") or std.mem.eql(u8, name, "-@") or std.mem.eql(u8, name, "!@") or std.mem.eql(u8, name, "~@");
    const plain = unary or (name.len > 0 and c.pm_string_query_method_name(name.ptr, name.len, "UTF-8", "UTF-8".len, null, 0) == c.PM_STRING_QUERY_TRUE);
    if (plain) return std.mem.concat(t.arena, u8, &.{ ":", name });
    return std.mem.concat(t.arena, u8, &.{ ":\"", name, "\"" });
}

/// `alias a b` → `alias_method :a, :b`.
fn aliasMethod(t: *Tree, node: *Node) !void {
    // Not in a method, nor `instance_eval do alias a b end`.
    var up = node.parent;
    while (up) |u| : (up = u.parent) switch (u.kind) {
        c.PM_DEF_NODE => return,
        c.PM_BLOCK_NODE => if (u.parent) |call| if (call.kind == c.PM_CALL_NODE and std.mem.eql(u8, call.value, "instance_eval")) return,
        else => {},
    };
    if (node.children.items.len != 2) return;
    for (node.children.items) |ch| if (ch.kind != c.PM_SYMBOL_NODE) return;
    const new = try symbol(t, node.children.items[0].value);
    const old = try symbol(t, node.children.items[1].value);
    _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ "alias_method ", new, ", ", old }));
}

/// `x rescue y` → `begin` / `x` / `rescue` / `y` / `end`.
fn rescueModifier(t: *Tree, node: *Node) !void {
    if (node.children.items.len != 2) return;
    const expr = try t.textOf(node.children.items[0]) orelse return;
    const resc = try t.textOf(node.children.items[1]) orelse return;
    _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ "begin\n", expr, "\nrescue\n", resc, "\nend" }));
}

/// The branches of an `if`/`unless`/`case` (or a ternary), when every one is
/// there: the statements nodes, or null when a branch is missing.
fn branches(node: *Node, out: *std.ArrayList(*Node), arena: std.mem.Allocator) !bool {
    switch (node.kind) {
        c.PM_IF_NODE => {
            const n = as(c.pm_if_node_t, node);
            try out.append(arena, node.child(n.statements) orelse return false);
            const sub = node.child(n.subsequent) orelse return false;
            if (sub.kind == c.PM_IF_NODE) return branches(sub, out, arena);
            try out.append(arena, sub.child(as(c.pm_else_node_t, sub).statements) orelse return false);
            return true;
        },
        c.PM_UNLESS_NODE => {
            const n = as(c.pm_unless_node_t, node);
            try out.append(arena, node.child(n.statements) orelse return false);
            const e = node.child(n.else_clause) orelse return false;
            try out.append(arena, e.child(as(c.pm_else_node_t, e).statements) orelse return false);
            return true;
        },
        c.PM_CASE_NODE => {
            const n = as(c.pm_case_node_t, node);
            for (node.children.items) |ch| {
                if (ch.kind != c.PM_WHEN_NODE) continue;
                try out.append(arena, ch.child(as(c.pm_when_node_t, ch).statements) orelse return false);
            }
            const e = node.child(n.else_clause) orelse return false;
            try out.append(arena, e.child(as(c.pm_else_node_t, e).statements) orelse return false);
            return true;
        },
        else => return false,
    }
}

/// What an assignment-like statement assigns: a write's value, `a[k] = v`'s
/// or `a.b = v`'s `v`, `a << v`'s `v`.
fn assignedValue(w: *const Node) ?*Node {
    if (isSimpleWrite(w.kind)) return w.children.items[w.children.items.len - 1];
    switch (w.kind) {
        c.PM_INDEX_OR_WRITE_NODE, c.PM_INDEX_AND_WRITE_NODE, c.PM_INDEX_OPERATOR_WRITE_NODE, c.PM_CALL_OR_WRITE_NODE, c.PM_CALL_AND_WRITE_NODE, c.PM_CALL_OPERATOR_WRITE_NODE => return w.children.items[w.children.items.len - 1],
        else => {},
    }
    if (w.kind != c.PM_CALL_NODE) return null;
    const call = as(c.pm_call_node_t, w);
    const setter = call.equal_loc.length != 0;
    const ops = [_][]const u8{ "<<", "==", "!=", "===", "<=>", "<", ">", "<=", ">=", "=~" };
    const binary = call.call_operator_loc.length == 0 and call.opening_loc.length == 0 and for (ops) |o| {
        if (std.mem.eql(u8, o, w.value)) break true;
    } else false;
    if (!setter and !binary) return null;
    if (call.block != null) return null;
    const args = w.child(call.arguments) orelse return null;
    if (args.children.items.len == 0) return null;
    return args.children.items[args.children.items.len - 1];
}

fn isSimpleWrite(kind: c.pm_node_type_t) bool {
    return switch (kind) {
        c.PM_LOCAL_VARIABLE_WRITE_NODE,
        c.PM_INSTANCE_VARIABLE_WRITE_NODE,
        c.PM_CLASS_VARIABLE_WRITE_NODE,
        c.PM_GLOBAL_VARIABLE_WRITE_NODE,
        c.PM_CONSTANT_WRITE_NODE,
        c.PM_LOCAL_VARIABLE_OPERATOR_WRITE_NODE,
        c.PM_INSTANCE_VARIABLE_OPERATOR_WRITE_NODE,
        c.PM_LOCAL_VARIABLE_OR_WRITE_NODE,
        c.PM_INSTANCE_VARIABLE_OR_WRITE_NODE,
        c.PM_LOCAL_VARIABLE_AND_WRITE_NODE,
        c.PM_INSTANCE_VARIABLE_AND_WRITE_NODE,
        => true,
        else => false,
    };
}

/// `if a then x = 1 else x = 2 end` → `x = if a then 1 else 2 end`, when
/// every branch is one assignment to the same variable with the same operator.
fn conditionalAssignment(t: *Tree, node: *Node) !void {
    if (node.kind == c.PM_IF_NODE) {
        // An `elsif` is part of the `if` above it.
        if (node.firstLive()) |kw| if (std.mem.eql(u8, kw.text, "elsif")) return;
    }
    if (node.kind == c.PM_UNLESS_NODE and as(c.pm_unless_node_t, node).end_keyword_loc.length == 0) return;
    var list: std.ArrayList(*Node) = .empty;
    if (!try branches(node, &list, t.arena)) return;
    if (list.items.len < 2) return;
    var lhs: ?[]const u8 = null;
    var ops: std.ArrayList(*Token) = .empty;
    for (list.items) |st| {
        if (st.children.items.len != 1) return;
        const w = st.children.items[0];
        if (w.kind != list.items[0].children.items[0].kind) return;
        const value = assignedValue(w) orelse return;
        const vfirst = value.firstLive() orelse return;
        const op = vfirst.previous() orelse return;
        const first = w.firstLive() orelse return;
        // The target and operator on one line.
        if (!first.sameLine(vfirst)) return;
        var text: std.ArrayList(u8) = .empty;
        var x: ?*Token = first;
        while (x) |y| : (x = y.next) {
            if (!y.deleted) {
                if (y != first) try text.appendSlice(t.arena, y.gap);
                try text.appendSlice(t.arena, y.text);
            }
            if (y == op) break;
        }
        if (lhs) |l| {
            if (!std.mem.eql(u8, l, text.items)) return;
        } else lhs = text.items;
        try ops.append(t.arena, op);
    }
    // Drop each branch's target and operator; put one before the condition.
    for (list.items, ops.items) |st, op| {
        const w = st.children.items[0];
        const first = w.firstLive() orelse continue;
        const gap = first.gap;
        var x: ?*Token = first;
        while (x) |y| : (x = y.next) {
            const done = y == op;
            if (!y.deleted) y.remove();
            if (done) break;
        }
        const value = assignedValue(w) orelse continue;
        if (value.firstLive()) |vf| vf.gap = gap;
    }
    const head = node.firstLive() orelse return;
    // A ternary after an operator other than `=` needs parentheses.
    const lhs_text = lhs.?;
    const ternary = node.kind == c.PM_IF_NODE and as(c.pm_if_node_t, node).if_keyword_loc.length == 0;
    const wrap = (ternary and !std.mem.endsWith(u8, lhs_text, "=")) or (ternary and (std.mem.endsWith(u8, lhs_text, "==") or std.mem.endsWith(u8, lhs_text, "<=") or std.mem.endsWith(u8, lhs_text, ">=") or std.mem.endsWith(u8, lhs_text, "!=")));
    _ = try t.insertBefore(head, c.PM_TOKEN_IDENTIFIER, if (wrap) try std.mem.concat(t.arena, u8, &.{ lhs_text, " (" }) else lhs_text, head.gap);
    head.gap = if (wrap) "" else " ";
    if (wrap) {
        const tail = node.lastLive() orelse return;
        _ = try t.insertAfter(tail, c.PM_TOKEN_PARENTHESIS_RIGHT, ")", "");
    }
    t.changed(node);
}

/// `when x; y` → `when x then y`.
fn whenThen(t: *Tree, node: *Node) void {
    _ = t;
    const n = as(c.pm_when_node_t, node);
    if (n.conditions.size == 0) return;
    const last_cond = node.child(n.conditions.nodes[n.conditions.size - 1]) orelse return;
    const semi = (last_cond.lastLive() orelse return).after() orelse return;
    // `when x then` with the body below: the `then` goes, a comment after
    // it staying. Not when the conditions span lines.
    if (semi.kind == c.PM_TOKEN_KEYWORD_THEN) {
        const first_cond = node.child(n.conditions.nodes[0]) orelse return;
        if (!(first_cond.firstLive() orelse return).sameLine(semi)) return;
        var next = semi.after() orelse return;
        if (next.kind == c.PM_TOKEN_COMMENT) {
            next.gap = semi.gap;
            next = next.after() orelse return;
        }
        if (next.isNewline()) semi.remove();
        return;
    }
    if (semi.kind != c.PM_TOKEN_SEMICOLON) return;
    // Only when the body follows on the same line.
    const body = semi.after() orelse return;
    if (body.isLineEnd()) return;
    semi.text = "then";
    semi.kind = c.PM_TOKEN_KEYWORD_THEN;
    semi.gap = " ";
}

/// `{ _1 * 2 }` → `{ it * 2 }`.
fn itParameter(t: *Tree, node: *Node) void {
    const n = as(c.pm_block_node_t, node);
    const params = n.parameters orelse return;
    if (params.*.type != c.PM_NUMBERED_PARAMETERS_NODE) return;
    if (@as(*const c.pm_numbered_parameters_node_t, @ptrCast(@alignCast(params))).maximum != 1) return;
    if (node.child(n.body)) |body| renameReads(body);
    t.changed(node);
}

fn renameReads(node: *Node) void {
    // A nested block's `_1` is its own.
    if (node.kind == c.PM_BLOCK_NODE) return;
    if (node.kind == c.PM_LOCAL_VARIABLE_READ_NODE and std.mem.eql(u8, node.value, "_1")) {
        if (node.firstLive()) |tok| tok.text = "it";
    }
    for (node.children.items) |ch| renameReads(ch);
}

/// `foo(\n  a\n) if x` → `if x` / `foo(…)` / `end`.
fn multilineModifier(t: *Tree, node: *Node) !void {
    const kw_loc, const pred, const st = if (node.kind == c.PM_IF_NODE)
        .{ as(c.pm_if_node_t, node).if_keyword_loc, as(c.pm_if_node_t, node).predicate, as(c.pm_if_node_t, node).statements }
    else
        .{ as(c.pm_unless_node_t, node).unless_keyword_loc, as(c.pm_unless_node_t, node).predicate, as(c.pm_unless_node_t, node).statements };
    if (kw_loc.length == 0) return;
    const body = node.child(st) orelse return;
    // Modifier form: the body comes first.
    if (body.start > kw_loc.start) return;
    const first = body.firstLive() orelse return;
    const last = body.lastLive() orelse return;
    // A block call is as many lines as its block, to RuboCop.
    if (body.children.items.len == 1) {
        const only = body.children.items[0];
        if (only.kind == c.PM_CALL_NODE) if (only.child(as(c.pm_call_node_t, only).block)) |b| if (b.kind == c.PM_BLOCK_NODE) {
            const bo = t.atLoc(as(c.pm_block_node_t, b).opening_loc) orelse return;
            const bc = t.atLoc(as(c.pm_block_node_t, b).closing_loc) orelse return;
            if (bo.sameLine(bc)) return;
        };
    }
    const p = node.child(pred) orelse return;
    const cond = try t.textOf(p) orelse return;
    const code = try t.textOf(body) orelse return heredocModifier(t, node, kw_loc, p, first, last);
    // `\` continuations count too.
    if (first.sameLine(last) and std.mem.indexOfScalar(u8, code, '\n') == null) return;
    const kw = t.src[kw_loc.start..][0..kw_loc.length];
    // The body goes two in, later lines with it.
    const line_start = if (std.mem.lastIndexOfScalar(u8, t.src[0..body.start], '\n')) |i| i + 1 else 0;
    const indent = try t.arena.alloc(u8, body.start - line_start + 2);
    @memset(indent, ' ');
    const moved = try t.textIndented(body, 2) orelse return;
    _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ kw, " ", cond, "\n", indent, moved, "\nend" }));
}

/// A multi-line modifier whose body holds heredocs that close before it
/// ends: the keyword and condition move up and an `end` goes after it.
fn heredocModifier(t: *Tree, node: *Node, kw_loc: c.pm_location_t, pred: *Node, first: *Token, last: *Token) !void {
    for (t.heredocs) |h| {
        if (h.start >= node.start and h.start < node.end and h.body_end > last.pos) return;
    }
    const kw = t.atLoc(kw_loc) orelse return;
    const cond_last = pred.lastLive() orelse return;
    var moving: std.ArrayList(*Token) = .empty;
    var y: ?*Token = kw;
    while (y) |z| : (y = z.next) {
        if (!z.deleted) try moving.append(t.arena, z);
        if (z == cond_last) break;
    }
    for (moving.items) |z| t.moveBefore(z, first);
    kw.gap = first.gap;
    first.gap = "";
    _ = try t.insertBefore(first, c.PM_TOKEN_NEWLINE, "\n", "");
    _ = try t.insertAfter(last, c.PM_TOKEN_KEYWORD_END, "end", "\n");
    t.changed(node);
}

fn isStatement(node: *const Node) bool {
    const p = node.parent orelse return false;
    return p.kind == c.PM_STATEMENTS_NODE;
}

/// `include A, B` → `include B` / `include A`: one per line, in the order
/// Ruby applies them.
fn mixinGrouping(t: *Tree, node: *Node) !void {
    const call = as(c.pm_call_node_t, node);
    if (call.receiver != null or call.block != null or !isStatement(node)) return;
    const name = node.value;
    if (!std.mem.eql(u8, name, "include") and !std.mem.eql(u8, name, "extend") and !std.mem.eql(u8, name, "prepend")) return;
    const args = node.child(call.arguments) orelse return;
    if (args.children.items.len < 2) return;
    var out: std.ArrayList(u8) = .empty;
    var i = args.children.items.len;
    while (i > 0) {
        i -= 1;
        const a = args.children.items[i];
        if (a.kind != c.PM_CONSTANT_READ_NODE and a.kind != c.PM_CONSTANT_PATH_NODE) return;
        if (out.items.len > 0) try out.append(t.arena, '\n');
        try out.appendSlice(t.arena, name);
        try out.append(t.arena, ' ');
        try out.appendSlice(t.arena, try t.textOf(a) orelse return);
    }
    _ = t.rewrite(node, out.items);
}

/// Libraries Ruby loads itself, as of the Ruby we format for.
const builtin_libraries = [_][]const u8{ "enumerator", "thread", "rational", "complex", "ruby2_keywords", "fiber", "set", "pathname" };

/// `require "set"` and the like go.
fn redundantRequire(t: *Tree, node: *Node) void {
    const call = as(c.pm_call_node_t, node);
    if (call.receiver != null or !std.mem.eql(u8, node.value, "require")) return;
    // `defined?(::Set) or require "set"` goes whole.
    // `require "set" unless defined?(Set)` goes whole too.
    const stmt = if (isStatement(node)) blk: {
        const body = node.parent orelse break :blk node;
        const cond = body.parent orelse break :blk node;
        const modifier = switch (cond.kind) {
            c.PM_IF_NODE => as(c.pm_if_node_t, cond).end_keyword_loc.length == 0 and as(c.pm_if_node_t, cond).if_keyword_loc.length != 0,
            c.PM_UNLESS_NODE => as(c.pm_unless_node_t, cond).end_keyword_loc.length == 0,
            else => false,
        };
        break :blk if (modifier and body.children.items.len == 1 and isStatement(cond)) cond else node;
    } else blk: {
        const p = node.parent orelse return;
        if ((p.kind != c.PM_OR_NODE and p.kind != c.PM_AND_NODE) or p.children.items[1] != node or !isStatement(p)) return;
        break :blk p;
    };
    const args = node.child(call.arguments) orelse return;
    if (args.children.items.len != 1 or args.children.items[0].kind != c.PM_STRING_NODE) return;
    const lib = args.children.items[0].value;
    for (builtin_libraries) |b| {
        if (!std.mem.eql(u8, b, lib)) continue;
        const first = stmt.firstLive() orelse return;
        const last = stmt.lastLive() orelse return;
        // The statement and the line it leaves.
        var x: ?*Token = first;
        while (x) |y| : (x = y.next) {
            const done = y == last;
            if (!y.deleted) y.remove();
            if (done) break;
        }
        if (last.after()) |nl| if (nl.isNewline() and first.startsLine()) nl.remove();
        t.changed(stmt);
        return;
    }
}

/// `else` / `if b … end` / `end` → `elsif b … end`.
fn ifInsideElse(t: *Tree, node: *Node) !void {
    const parent = node.parent orelse return;
    if (parent.kind != c.PM_IF_NODE) return;
    const kw = t.atLoc(as(c.pm_else_node_t, node).else_keyword_loc) orelse return;
    if (!std.mem.eql(u8, kw.text, "else")) return;
    const st = node.child(as(c.pm_else_node_t, node).statements) orelse return;
    if (st.children.items.len != 1) return;
    const inner = st.children.items[0];
    if (inner.kind != c.PM_IF_NODE) return;
    const n = as(c.pm_if_node_t, inner);
    const if_kw = t.atLoc(n.if_keyword_loc) orelse return;
    if (!std.mem.eql(u8, if_kw.text, "if")) return;
    // An `else` inside was rewritten, sharing this `end`.
    if (tree.touched(node)) return;
    if (n.end_keyword_loc.length == 0) {
        // `x if y` alone in the `else` → `elsif y` / `x`.
        const pred = inner.child(n.predicate) orelse return;
        const cond = try t.textOf(pred) orelse return;
        const els_end = t.atLoc(as(c.pm_else_node_t, node).end_keyword_loc) orelse return;
        if (!els_end.startsLine()) return;
        const stmts = inner.child(n.statements) orelse return;
        // Comments above the statement stay where they are; others count.
        var comments: usize = 0;
        var any_comment = false;
        const body_first = stmts.firstLive() orelse return;
        var x2 = kw.after();
        var below = false;
        while (x2) |y| : (x2 = y.after()) {
            if (y == els_end) break;
            if (y == body_first) below = true;
            if (y.kind == c.PM_TOKEN_COMMENT) {
                any_comment = true;
                if (below) comments += 1;
            }
        }
        const text_body = if (!any_comment) try t.textOf(stmts) else null;
        const body = text_body orelse {
            // A heredoc in the body, or comments: move the condition up token
            // by token; a comment after it stays on the body's line.
            const next = kw.after() orelse return;
            if (!next.isNewline()) return;
            const first = pred.firstLive() orelse return;
            const last = pred.lastLive() orelse return;
            const body_last = stmts.lastLive() orelse return;
            const note = last.after();
            if (comments > 0) {
                const cm = note orelse return;
                // Only the one comment ending the condition's line.
                if (comments != 1 or cm.kind != c.PM_TOKEN_COMMENT or !last.sameLine(cm)) return;
            }
            var moving: std.ArrayList(*Token) = .empty;
            var y: ?*Token = first;
            while (y) |z| : (y = z.next) {
                if (!z.deleted) try moving.append(t.arena, z);
                if (z == last) break;
            }
            for (moving.items) |z| t.moveBefore(z, next);
            first.gap = " ";
            kw.text = "elsif";
            if_kw.remove();
            if (comments > 0) {
                const cm = note.?;
                const nl = body_last.after() orelse return;
                if (nl != cm) {
                    t.moveBefore(cm, nl);
                    cm.gap = " ";
                    if (cm.after()) |n2| if (n2.isNewline()) n2.remove();
                }
            }
            t.changed(node);
            return;
        };
        _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ "elsif ", cond, "\n", body, "\nend" }));
        return;
    }
    const end = t.atLoc(n.end_keyword_loc) orelse return;
    // Nothing but the `if` between `else` and it, and nothing after its `end`.
    var x = kw.after();
    while (x) |y| : (x = y.after()) {
        if (y == if_kw) break;
        if (!y.isNewline()) return;
    }
    const after_end = end.after() orelse return;
    if (!after_end.isNewline()) return;
    x = kw.after();
    while (x) |y| : (x = y.after()) {
        if (y == if_kw) break;
        y.remove();
    }
    kw.text = "elsif";
    if_kw.remove();
    if (if_kw.after()) |cond| cond.gap = " ";
    end.remove();
    after_end.remove();
    t.changed(node);
}

fn readKind(write: c.pm_node_type_t) c.pm_node_type_t {
    return switch (write) {
        c.PM_LOCAL_VARIABLE_WRITE_NODE => c.PM_LOCAL_VARIABLE_READ_NODE,
        c.PM_INSTANCE_VARIABLE_WRITE_NODE => c.PM_INSTANCE_VARIABLE_READ_NODE,
        c.PM_CLASS_VARIABLE_WRITE_NODE => c.PM_CLASS_VARIABLE_READ_NODE,
        else => c.PM_GLOBAL_VARIABLE_READ_NODE,
    };
}

/// `x = x + 1` → `x += 1`, `x = x || y` → `x ||= y`.
fn selfAssignment(t: *Tree, node: *Node) !void {
    if (node.children.items.len != 1) return;
    const value = node.children.items[0];
    const read = readKind(node.kind);
    const op: []const u8, const lhs: *const Node, const rhs: *Node = switch (value.kind) {
        c.PM_CALL_NODE => blk: {
            const call = as(c.pm_call_node_t, value);
            if (call.call_operator_loc.length != 0 or call.opening_loc.length != 0 or call.block != null) return;
            const ops = [_][]const u8{ "+", "-", "*", "/", "**", "%", "^", "<<", ">>", "|", "&" };
            const found = for (ops) |o| {
                if (std.mem.eql(u8, o, value.value)) break true;
            } else false;
            if (!found) return;
            const args = value.child(call.arguments) orelse return;
            if (args.children.items.len != 1) return;
            break :blk .{ value.value, value.child(call.receiver) orelse return, args.children.items[0] };
        },
        c.PM_OR_NODE, c.PM_AND_NODE => blk: {
            const loc = if (value.kind == c.PM_OR_NODE) as(c.pm_or_node_t, value).operator_loc else as(c.pm_and_node_t, value).operator_loc;
            const text = t.src[loc.start..][0..loc.length];
            if (!std.mem.eql(u8, text, "||") and !std.mem.eql(u8, text, "&&")) return;
            break :blk .{ text, value.children.items[0], value.children.items[1] };
        },
        else => return,
    };
    if (lhs.kind != read or !std.mem.eql(u8, lhs.value, node.value)) return;
    const r = try t.textOf(rhs) orelse return;
    _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ node.value, " ", op, "= ", r }));
}

/// `"#@x"` → `"#{@x}"`.
fn embeddedVariable(t: *Tree, node: *Node) !void {
    const hash = node.firstLive() orelse return;
    const v = node.lastLive() orelse return;
    if (hash == v) return;
    hash.text = "#{";
    _ = try t.insertAfter(v, c.PM_TOKEN_EMBEXPR_END, "}", "");
    t.changed(node);
}

/// Inside `#{}`: `a ? "x" : ""` → `"x" if a`, and a literal that can be
/// written as the text itself (`#{1}` → `1`).
fn interpolation(t: *Tree, node: *Node) !void {
    // A comment inside `#{}` would go with it.
    var scan = node.first;
    while (scan) |y| : (scan = y.next) {
        if (!y.deleted and y.kind == c.PM_TOKEN_COMMENT) return;
        if (y == node.last) break;
    }
    const st = if (node.children.items.len == 1) node.children.items[0] else return;
    if (st.kind != c.PM_STATEMENTS_NODE or st.children.items.len != 1) return;
    const inner = st.children.items[0];
    const owner = node.parent orelse return;
    // Strings and symbols; a regexp's or command's text means more.
    switch (owner.kind) {
        c.PM_INTERPOLATED_STRING_NODE, c.PM_INTERPOLATED_SYMBOL_NODE => {},
        else => return,
    }
    if (inner.kind == c.PM_IF_NODE and as(c.pm_if_node_t, inner).if_keyword_loc.length == 0) {
        // A ternary with an empty string or `nil` on one side.
        const n = as(c.pm_if_node_t, inner);
        const yes = inner.child(n.statements) orelse return;
        const els = inner.child(n.subsequent) orelse return;
        const no = els.child(as(c.pm_else_node_t, els).statements) orelse return;
        if (yes.children.items.len != 1 or no.children.items.len != 1) return;
        const a = yes.children.items[0];
        const b = no.children.items[0];
        const pred = try t.textOf(inner.child(n.predicate) orelse return) orelse return;
        const empty = struct {
            fn f(x: *const Node) bool {
                return (x.kind == c.PM_STRING_NODE and x.value.len == 0) or x.kind == c.PM_NIL_NODE;
            }
        }.f;
        const text = if (empty(b))
            try std.mem.concat(t.arena, u8, &.{ try t.textOf(a) orelse return, " if ", pred })
        else if (empty(a))
            try std.mem.concat(t.arena, u8, &.{ try t.textOf(b) orelse return, " unless ", pred })
        else
            return;
        _ = t.rewrite(inner, text);
        return;
    }
    // Written as `to_s` would: containers as the old `inspect` (`{:a=>1}`).
    var buf: std.ArrayList(u8) = .empty;
    if (!try literalText(t, inner, true, &buf)) return;
    const quoted = if (owner.firstLive()) |o| std.mem.eql(u8, o.text, "\"") else false;
    var lit_out: std.ArrayList(u8) = .empty;
    for (buf.items) |ch| {
        if (ch == '\\' or ch == '#' or ch == '\n' or !std.ascii.isPrint(ch)) return;
        if (ch == '"') {
            if (!quoted) return;
            try lit_out.append(t.arena, '\\');
        }
        try lit_out.append(t.arena, ch);
    }
    const lit = lit_out.items;
    // A heredoc line ending in `#{" "}` keeps it: written out, it'd be
    // trailing whitespace.
    if (lit.len > 0 and std.mem.trim(u8, lit, " \t").len == 0 and owner.body_end != 0) {
        const last = node.lastLive() orelse return;
        if (last.after()) |n| if (n.text.len == 0 or n.text[0] == '\n' or n.kind == c.PM_TOKEN_HEREDOC_END) return;
    }
    if (lit.len == 0) {
        // `#{nil}`: nothing at all.
        const first = node.firstLive() orelse return;
        const last = node.lastLive() orelse return;
        var x: ?*Token = first;
        while (x) |y| : (x = y.next) {
            const done = y == last;
            if (!y.deleted) y.remove();
            if (done) break;
        }
        t.changed(node);
        return;
    }
    _ = t.rewrite(node, lit);
}

/// `-> { nil }`, `proc { nil }` → `-> {}`, `proc {}`.
fn nilLambda(t: *Tree, node: *Node) void {
    if (node.kind == c.PM_BLOCK_NODE) {
        const call = node.parent orelse return;
        if (call.kind != c.PM_CALL_NODE) return;
        const name = call.value;
        if (!std.mem.eql(u8, name, "lambda") and !std.mem.eql(u8, name, "proc") and !std.mem.eql(u8, name, "new")) return;
        if (std.mem.eql(u8, name, "new")) {
            const recv = call.child(as(c.pm_call_node_t, call).receiver) orelse return;
            if (!std.mem.eql(u8, recv.value, "Proc")) return;
        } else if (as(c.pm_call_node_t, call).receiver != null) return;
    }
    const body_pm = if (node.kind == c.PM_BLOCK_NODE) as(c.pm_block_node_t, node).body else as(c.pm_lambda_node_t, node).body;
    const body = node.child(body_pm) orelse return;
    if (body.kind != c.PM_STATEMENTS_NODE or body.children.items.len != 1 or body.children.items[0].kind != c.PM_NIL_NODE) return;
    const nil = body.children.items[0].firstLive() orelse return;
    nil.remove();
    t.changed(node);
}

/// An empty `else`, or one holding only `nil`, goes.
fn emptyElse(t: *Tree, node: *Node) void {
    const parent = node.parent orelse return;
    switch (parent.kind) {
        c.PM_IF_NODE, c.PM_UNLESS_NODE, c.PM_CASE_NODE => {},
        else => return,
    }
    const n = as(c.pm_else_node_t, node);
    const kw = t.atLoc(n.else_keyword_loc) orelse return;
    if (!std.mem.eql(u8, kw.text, "else")) return;
    if (node.child(n.statements)) |st| {
        if (st.children.items.len != 1 or st.children.items[0].kind != c.PM_NIL_NODE) return;
    }
    const end = t.atLoc(n.end_keyword_loc) orelse return;
    // An `elsif` chain holding a comment keeps its `else`, as RuboCop has it.
    if (parent.kind == c.PM_IF_NODE) if (parent.parent) |pp| if (pp.kind == c.PM_IF_NODE) {
        var first_elsif = parent;
        while (first_elsif.parent) |up| {
            if (up.kind != c.PM_IF_NODE or up.parent == null or up.parent.?.kind != c.PM_IF_NODE) break;
            first_elsif = up;
        }
        var y: ?*Token = first_elsif.first;
        while (y) |z| : (y = z.next) {
            if (z == kw) break;
            if (!z.deleted and z.kind == c.PM_TOKEN_COMMENT) return;
        }
    };
    // Not when a comment sits in it.
    var x = kw.after();
    while (x) |y| : (x = y.after()) {
        if (y == end) break;
        if (y.kind == c.PM_TOKEN_COMMENT) return;
    }
    end.gap = kw.gap;
    x = kw;
    while (x) |y| : (x = y.next) {
        if (y == end) break;
        if (!y.deleted) y.remove();
    }
    t.changed(node);
}

/// A `begin … end` that is a whole def or `do` block body goes: they rescue
/// on their own.
fn redundantBegin(t: *Tree, node: *Node) void {
    const body_pm = if (node.kind == c.PM_DEF_NODE) as(c.pm_def_node_t, node).body else blk: {
        const b = as(c.pm_block_node_t, node);
        const open = t.atLoc(b.opening_loc) orelse return;
        if (!std.mem.eql(u8, open.text, "do")) return;
        break :blk b.body;
    };
    const body = node.child(body_pm) orelse return;
    if (body.kind != c.PM_STATEMENTS_NODE or body.children.items.len != 1) return;
    const begin = body.children.items[0];
    if (begin.kind != c.PM_BEGIN_NODE) return;
    const n = as(c.pm_begin_node_t, begin);
    const kw = t.atLoc(n.begin_keyword_loc) orelse return;
    const end = t.atLoc(n.end_keyword_loc) orelse return;
    // `begin` and `end` on lines of their own.
    if (!kw.startsLine() or !end.startsLine()) return;
    const kw_nl = kw.after() orelse return;
    const end_nl = end.after() orelse return;
    if (!kw_nl.isNewline() or !end_nl.isNewline()) return;
    if (kw_nl.after()) |f| f.gap = kw.gap;
    kw.remove();
    kw_nl.remove();
    end.remove();
    end_nl.remove();
    t.changed(node);
}

/// A `begin` / `end` that only groups statements goes: a body's only
/// statement, or one holding a single statement. Its lines stay, blank.
fn standaloneBegin(t: *Tree, node: *Node) void {
    const n = as(c.pm_begin_node_t, node);
    if (n.rescue_clause != null or n.else_clause != null or n.ensure_clause != null) return;
    const kw = t.atLoc(n.begin_keyword_loc) orelse return;
    const end = t.atLoc(n.end_keyword_loc) orelse return;
    const inner = node.child(n.statements) orelse return;
    const st = node.parent orelse return;
    if (st.kind != c.PM_STATEMENTS_NODE) return;
    const owner = st.parent orelse return;
    switch (owner.kind) {
        c.PM_PARENTHESES_NODE, c.PM_EMBEDDED_STATEMENTS_NODE, c.PM_BEGIN_NODE => return,
        // `begin … end while x` runs its body first.
        c.PM_WHILE_NODE, c.PM_UNTIL_NODE => if (owner.flags & c.PM_LOOP_FLAGS_BEGIN_MODIFIER != 0) return,
        c.PM_ELSE_NODE => if (owner.parent) |p| if (p.kind == c.PM_IF_NODE and as(c.pm_if_node_t, p).if_keyword_loc.length == 0) return,
        c.PM_IF_NODE, c.PM_UNLESS_NODE => if (owner.kind == c.PM_IF_NODE and as(c.pm_if_node_t, owner).if_keyword_loc.length == 0) {
            return;
        } else if (style.modifierForm(owner)) {
            // `begin` / `q` / `end if x`: the multi-line modifier's to fix.
            return;
        },
        else => {},
    }
    if (st.children.items.len != 1 and inner.children.items.len != 1) return;
    // `begin a; end` → `a`.
    if (!kw.startsLine()) return;
    const end_nl = end.after() orelse return;
    if (!(end_nl.isNewline() or end_nl.startsLine())) return;
    // `begin; a; end`: the `;` goes with it.
    if (kw.after()) |semi| if (semi.kind == c.PM_TOKEN_SEMICOLON) semi.remove();
    kw.remove();
    end.remove();
    t.changed(st);
}

/// The operators whose one parameter Standard names `other`.
const binary_operators = [_][]const u8{ "+", "-", "*", "/", "%", "**", "==", "!=", "<", ">", "<=", ">=", "<=>", "!~", ">>", "&", "|", "^", "eql?", "equal?" };

/// `def ==(o)` → `def ==(other)`, and its uses.
fn operatorParameter(t: *Tree, node: *Node) void {
    if (as(c.pm_def_node_t, node).receiver != null) return;
    const op = for (binary_operators) |o| {
        if (std.mem.eql(u8, o, node.value)) break true;
    } else false;
    if (!op) return;
    const d = as(c.pm_def_node_t, node);
    const ps = node.child(d.parameters) orelse return;
    if (ps.children.items.len != 1 or ps.children.items[0].kind != c.PM_REQUIRED_PARAMETER_NODE) return;
    const param = ps.children.items[0];
    const name = param.value;
    if (std.mem.eql(u8, name, "other")) return;
    if (style.isLocal(t, param, c.pm_parser_constant_find(t.parser(), "other", 5))) return;
    const body = node.child(d.body);
    if (body) |b| if (usesName(b, "other")) return;
    (param.firstLive() orelse return).text = "other";
    if (body) |b| renameLocal(b, name);
    t.changed(node);
}

fn usesName(node: *const Node, name: []const u8) bool {
    if (std.mem.eql(u8, node.value, name)) return true;
    for (node.children.items) |ch| if (usesName(ch, name)) return true;
    return false;
}

fn renameLocal(node: *Node, name: []const u8) void {
    if (node.kind == c.PM_DEF_NODE) return;
    switch (node.kind) {
        c.PM_LOCAL_VARIABLE_READ_NODE, c.PM_LOCAL_VARIABLE_WRITE_NODE, c.PM_LOCAL_VARIABLE_TARGET_NODE, c.PM_LOCAL_VARIABLE_OPERATOR_WRITE_NODE, c.PM_LOCAL_VARIABLE_OR_WRITE_NODE, c.PM_LOCAL_VARIABLE_AND_WRITE_NODE => {
            if (std.mem.eql(u8, node.value, name) or std.mem.startsWith(u8, node.value, name)) {
                if (node.firstLive()) |tok| if (std.mem.eql(u8, tok.text, name)) {
                    tok.text = "other";
                };
            }
        },
        else => {},
    }
    for (node.children.items) |ch| renameLocal(ch, name);
}

/// `rescue StandardError` → `rescue`.
fn rescueStandardError(t: *Tree, node: *Node) void {
    const n = as(c.pm_rescue_node_t, node);
    if (n.exceptions.size != 1) return;
    const ex = node.child(n.exceptions.nodes[0]) orelse return;
    // `StandardError` or `::StandardError`.
    const name_loc = switch (ex.kind) {
        c.PM_CONSTANT_READ_NODE => ex.pm.?.location,
        c.PM_CONSTANT_PATH_NODE => if (as(c.pm_constant_path_node_t, ex).parent == null) as(c.pm_constant_path_node_t, ex).name_loc else return,
        else => return,
    };
    if (!std.mem.eql(u8, t.src[name_loc.start..][0..name_loc.length], "StandardError")) return;
    const last = ex.lastLive() orelse return;
    if (last.after()) |next| if (next.kind == c.PM_TOKEN_EQUAL_GREATER) {
        next.gap = " ";
    };
    for (ex.tokens.items) |tok| if (!tok.deleted) tok.remove();
    t.changed(node);
}

/// `/#{FOO}/` → `/#{FOO}/o`: only constants inside.
fn constantRegexp(t: *Tree, node: *Node) void {
    // `X = /#{Y}/` is evaluated once anyway, inside an array or not.
    var up = node.parent;
    while (up) |p| : (up = p.parent) {
        if (p.kind == c.PM_CONSTANT_WRITE_NODE or p.kind == c.PM_CONSTANT_PATH_WRITE_NODE) return;
        if (p.kind == c.PM_DEF_NODE or p.kind == c.PM_BLOCK_NODE) break;
    }
    for (node.children.items) |part| {
        switch (part.kind) {
            c.PM_STRING_NODE => {},
            c.PM_EMBEDDED_STATEMENTS_NODE => {
                const st = if (part.children.items.len == 1) part.children.items[0] else return;
                if (st.children.items.len != 1) return;
                if (!constantText(st.children.items[0])) return;
            },
            else => return,
        }
    }
    const close = t.atLoc(as(c.pm_interpolated_regular_expression_node_t, node).closing_loc) orelse return;
    if (std.mem.indexOfScalar(u8, close.text, 'o') != null) return;
    if (std.mem.indexOfScalar(u8, t.src[node.start..node.end], '\n') != null) return;
    close.text = std.mem.concat(t.arena, u8, &.{ close.text, "o" }) catch return;
    t.changed(node);
}

fn isConstant(node: *const Node) bool {
    return node.kind == c.PM_CONSTANT_READ_NODE or node.kind == c.PM_CONSTANT_PATH_NODE;
}

/// A constant, or `Regexp.escape` of one.
fn constantText(node: *const Node) bool {
    if (isConstant(node)) return true;
    if (node.kind != c.PM_CALL_NODE or !std.mem.eql(u8, node.value, "escape")) return false;
    const call = as(c.pm_call_node_t, node);
    const r = node.child(call.receiver) orelse return false;
    if (r.kind != c.PM_CONSTANT_READ_NODE or !std.mem.eql(u8, r.value, "Regexp") or call.block != null) return false;
    const args = node.child(call.arguments) orelse return false;
    return args.children.items.len == 1 and isConstant(args.children.items[0]);
}

/// `-> () { }` → `-> { }`.
fn emptyLambdaParameter(t: *Tree, node: *Node) void {
    const params = node.child(as(c.pm_lambda_node_t, node).parameters) orelse return;
    if (params.kind != c.PM_BLOCK_PARAMETERS_NODE or params.children.items.len != 0) return;
    const first = params.firstLive() orelse return;
    const last = params.lastLive() orelse return;
    var x: ?*Token = first;
    while (x) |y| : (x = y.next) {
        const done = y == last;
        if (!y.deleted) y.remove();
        if (done) break;
    }
    t.changed(node);
}

/// `unless a … else … end` → `if a` with the branches swapped.
fn unlessElse(t: *Tree, node: *Node) !void {
    const n = as(c.pm_unless_node_t, node);
    if (n.end_keyword_loc.length == 0) return;
    const els = node.child(n.else_clause) orelse return;
    if (t.holdsHeredoc(node)) return;
    const pred = node.child(n.predicate) orelse return;
    const cond = try t.textOf(pred) orelse return;
    const else_kw = t.atLoc(as(c.pm_else_node_t, els).else_keyword_loc) orelse return;
    const end_kw = t.atLoc(n.end_keyword_loc) orelse return;
    // Comments in a branch go with it.
    var head = pred.lastLive() orelse return;
    if (head.after()) |then| if (then.kind == c.PM_TOKEN_KEYWORD_THEN) {
        head = then;
    };
    // `unless a # note`: the note goes with the branch, onto `else`.
    var note: []const u8 = "";
    if (head.after()) |cm| if (cm.kind == c.PM_TOKEN_COMMENT and head.sameLine(cm)) {
        note = try std.mem.concat(t.arena, u8, &.{ cm.gap, cm.text });
        head = cm;
    };
    const yes = try t.textBetween(head, else_kw);
    const no = try t.textBetween(else_kw, end_kw);
    _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ "if ", cond, "\n", no, "\nelse", note, "\n", yes, "\nend" }));
}

/// The code of a ternary branch, without the parentheses around a whole one.
fn branchText(t: *Tree, st: *const Node) !?[]const u8 {
    if (st.children.items.len == 1) {
        const only = st.children.items[0];
        if (only.kind == c.PM_PARENTHESES_NODE and only.children.items.len == 1 and only.children.items[0].children.items.len == 1)
            return t.textOf(only.children.items[0].children.items[0]);
    }
    return t.textOf(st);
}

fn isTernary(node: *const Node) bool {
    return node.kind == c.PM_IF_NODE and as(c.pm_if_node_t, node).if_keyword_loc.length == 0;
}

fn holdsTernary(node: *const Node) bool {
    if (isTernary(node)) return true;
    if (node.kind == c.PM_PARENTHESES_NODE or node.kind == c.PM_STATEMENTS_NODE) {
        for (node.children.items) |ch| if (holdsTernary(ch)) return true;
    }
    return false;
}

/// `a ? (b ? 1 : 2) : 3` → `if a` / `b ? 1 : 2` / `else` / `3` / `end`.
fn nestedTernary(t: *Tree, node: *Node) !void {
    if (!isTernary(node)) return;
    if (node.parent) |p| if (isTernary(p) or (p.parent != null and isTernary(p.parent.?))) return;
    const n = as(c.pm_if_node_t, node);
    const yes = node.child(n.statements) orelse return;
    const els = node.child(n.subsequent) orelse return;
    const no = els.child(as(c.pm_else_node_t, els).statements) orelse return;
    if (!holdsTernary(yes) and !holdsTernary(no)) return;
    const cond = try t.textOf(node.child(n.predicate) orelse return) orelse return;
    // RuboCop drops the parentheses of the `?` branch only.
    const a = try branchText(t, yes) orelse return;
    const b = try t.textOf(no) orelse return;
    _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ "if ", cond, "\n", a, "\nelse\n", b, "\nend" }));
}

/// A one-line `do … end` block → `{ … }`, when braces bind to the same call.
fn singleLineBraces(t: *Tree, node: *Node) void {
    const b = as(c.pm_block_node_t, node);
    const open = t.atLoc(b.opening_loc) orelse return;
    const close = t.atLoc(b.closing_loc) orelse return;
    if (!std.mem.eql(u8, open.text, "do") or !open.sameLine(close)) return;
    const call = node.parent orelse return;
    if (call.kind == c.PM_CALL_NODE) {
        const cc = as(c.pm_call_node_t, call);
        // `foo a do … end` binds to `foo`; `foo a { … }` would bind to `a`.
        if (cc.arguments != null) {
            const paren = t.atLoc(cc.opening_loc) orelse return;
            if (paren.deleted) return;
        }
    } else if (call.kind != c.PM_SUPER_NODE and call.kind != c.PM_FORWARDING_SUPER_NODE) return;
    open.text = "{";
    close.text = "}";
    t.rebuild = true;
}

/// A literal as the text interpolating it gives: `1`, `sym`, `str` at the
/// top; `:sym`, `"str"`, `[…]` and `{k=>v}` inside a container.
fn literalText(t: *Tree, node: *const Node, top: bool, out: *std.ArrayList(u8)) !bool {
    const a = t.arena;
    switch (node.kind) {
        c.PM_INTEGER_NODE => {
            // `0xff` interpolates as `255`.
            const text = try t.textOf(node) orelse return false;
            var digits: std.ArrayList(u8) = .empty;
            for (text) |ch| if (ch != '_') try digits.append(a, ch);
            const d = digits.items;
            const neg = d.len > 0 and d[0] == '-';
            const body = d[@intFromBool(neg)..];
            const v = if (body.len > 1 and body[0] == '0' and std.ascii.isDigit(body[1]))
                std.fmt.parseInt(i128, body[1..], 8) catch return false
            else
                std.fmt.parseInt(i128, body, 0) catch return false;
            try out.print(a, "{d}", .{if (neg) -v else v});
        },
        c.PM_FLOAT_NODE => {
            // Only what prints as written: `1.5`, not `1.50` or `1e3`.
            const text = try t.textOf(node) orelse return false;
            const dot = std.mem.indexOfScalar(u8, text, '.') orelse return false;
            for (text, 0..) |ch, i| if (!std.ascii.isDigit(ch) and i != dot and !(i == 0 and ch == '-')) return false;
            if (text[text.len - 1] == '0' and text.len - dot > 2) return false;
            try out.appendSlice(a, text);
        },
        c.PM_TRUE_NODE => try out.appendSlice(a, "true"),
        c.PM_FALSE_NODE => try out.appendSlice(a, "false"),
        c.PM_NIL_NODE => if (!top) try out.appendSlice(a, "nil"),
        c.PM_SYMBOL_NODE => {
            if (!@import("calls.zig").plainSymbol(node.value)) return false;
            if (!top) try out.append(a, ':');
            try out.appendSlice(a, node.value);
        },
        c.PM_STRING_NODE => {
            if (!top) try out.append(a, '"');
            try out.appendSlice(a, node.value);
            if (!top) try out.append(a, '"');
        },
        c.PM_ARRAY_NODE => {
            try out.append(a, '[');
            for (node.children.items, 0..) |el, i| {
                if (i > 0) try out.appendSlice(a, ", ");
                if (!try literalText(t, el, false, out)) return false;
            }
            try out.append(a, ']');
        },
        c.PM_HASH_NODE => {
            try out.append(a, '{');
            for (node.children.items, 0..) |pair, i| {
                if (pair.kind != c.PM_ASSOC_NODE or pair.children.items.len != 2) return false;
                if (i > 0) try out.appendSlice(a, ", ");
                if (!try literalText(t, pair.children.items[0], false, out)) return false;
                try out.appendSlice(a, "=>");
                if (!try literalText(t, pair.children.items[1], false, out)) return false;
            }
            try out.append(a, '}');
        },
        else => return false,
    }
    return true;
}

/// `case` / `when a, b` … with no subject → `if a || b` / `elsif` ….
fn emptyCaseCondition(t: *Tree, node: *Node) !void {
    const n = as(c.pm_case_node_t, node);
    if (n.predicate != null) return;
    // `case … end.to_s` stays, and so does one with a `return` in it.
    if (node.parent) |p| if (p.kind == c.PM_CALL_NODE) return;
    if (hasKind(node, c.PM_RETURN_NODE)) return;
    const end = t.atLoc(n.end_keyword_loc) orelse return;
    if (!end.startsLine()) return;
    if (t.holdsHeredoc(node)) return;
    const case_kw = t.atLoc(n.case_keyword_loc) orelse return;
    const els = node.child(n.else_clause);
    const else_kw = if (els) |e| t.atLoc(as(c.pm_else_node_t, e).else_keyword_loc) orelse return else null;
    var whens: std.ArrayList(*Node) = .empty;
    const a = t.arena;
    for (node.children.items) |w| if (w.kind == c.PM_WHEN_NODE) try whens.append(a, w);
    if (whens.items.len == 0) return;
    // A comment between `case` and its first `when` has nowhere to go.
    if ((try t.textBetween(case_kw, whens.items[0].firstLive() orelse return)).len > 0) return;
    var out: std.ArrayList(u8) = .empty;
    for (whens.items, 0..) |w, wi| {
        const wn = as(c.pm_when_node_t, w);
        try out.appendSlice(a, if (wi == 0) "if " else "\nelsif ");
        var head: *Token = undefined;
        for (wn.conditions.nodes[0..wn.conditions.size], 0..) |cond_pm, i| {
            const cond = w.child(cond_pm) orelse return;
            if (cond.kind == c.PM_SPLAT_NODE) return;
            if (i > 0) try out.appendSlice(a, " || ");
            try out.appendSlice(a, try t.textOf(cond) orelse return);
            head = cond.lastLive() orelse return;
        }
        if (head.after()) |then| if (then.kind == c.PM_TOKEN_KEYWORD_THEN) {
            head = then;
        };
        // The body, comments and all, up to what follows it.
        const next = if (wi + 1 < whens.items.len) whens.items[wi + 1].firstLive() orelse return else else_kw orelse end;
        const body = try t.textBetween(head, next);
        if (body.len > 0) {
            try out.append(a, '\n');
            try out.appendSlice(a, body);
        }
        // A blank line before the next branch stays.
        if (std.mem.indexOf(u8, next.gap, "\n\n") != null or (if (next.previous()) |pv| pv.isBlank() else false)) try out.append(a, '\n');
    }
    if (else_kw) |kw| {
        try out.appendSlice(a, "\nelse");
        const body = try t.textBetween(kw, end);
        if (body.len > 0) {
            try out.append(a, '\n');
            try out.appendSlice(a, body);
        }
    }
    try out.appendSlice(a, "\nend");
    _ = t.rewrite(node, out.items);
}

/// Required keyword parameters before optional ones.
fn keywordOrder(t: *Tree, node: *Node) !void {
    const d = as(c.pm_def_node_t, node);
    const ps = node.child(d.parameters) orelse return;
    // RuboCop leaves them when a comment ends the line.
    if (ps.lastLive()) |last| {
        var tok = last.after();
        while (tok) |x| : (tok = x.after()) {
            if (x.kind == c.PM_TOKEN_COMMENT) return;
            if (x.isNewline()) break;
        }
    }
    var kws: std.ArrayList(*Node) = .empty;
    for (ps.children.items) |p| switch (p.kind) {
        c.PM_REQUIRED_KEYWORD_PARAMETER_NODE, c.PM_OPTIONAL_KEYWORD_PARAMETER_NODE => try kws.append(t.arena, p),
        else => {},
    };
    var seen_optional = false;
    var misplaced = false;
    for (kws.items) |k| {
        if (k.kind == c.PM_OPTIONAL_KEYWORD_PARAMETER_NODE) seen_optional = true else if (seen_optional) misplaced = true;
    }
    if (!misplaced) return;
    var texts: std.ArrayList([]const u8) = .empty;
    for ([_]c.pm_node_type_t{ c.PM_REQUIRED_KEYWORD_PARAMETER_NODE, c.PM_OPTIONAL_KEYWORD_PARAMETER_NODE }) |kind| {
        for (kws.items) |k| if (k.kind == kind) try texts.append(t.arena, try t.textOf(k) orelse return);
    }
    for (kws.items, texts.items) |k, text| _ = t.rewrite(k, text);
}

/// `Fixnum` → `Integer`, `NIL` → `nil` …, unless the file defines it.
fn deprecatedConstant(t: *Tree, node: *Node) void {
    const map = [_][2][]const u8{ .{ "NIL", "nil" }, .{ "TRUE", "true" }, .{ "FALSE", "false" }, .{ "Fixnum", "Integer" }, .{ "Bignum", "Integer" } };
    const new = for (map) |m| {
        if (std.mem.eql(u8, m[0], node.value)) break m[1];
    } else return;
    // A class's own name, `class Bignum`, or a part of `A::Bignum`.
    if (node.parent) |p| switch (p.kind) {
        c.PM_CLASS_NODE, c.PM_MODULE_NODE, c.PM_CONSTANT_PATH_NODE, c.PM_CONSTANT_PATH_WRITE_NODE => return,
        else => {},
    };
    // A file's own `NIL = …` isn't the old constant.
    const def = std.mem.concat(t.arena, u8, &.{ node.value, " =" }) catch return;
    if (std.mem.indexOf(u8, t.src, def) != null) return;
    _ = t.rewrite(node, new);
}

/// `while !x` → `until x`, `until !x` → `while x`.
fn negatedLoop(t: *Tree, node: *Node) void {
    const kw_loc, const pred = if (node.kind == c.PM_WHILE_NODE)
        .{ as(c.pm_while_node_t, node).while_keyword_loc, as(c.pm_while_node_t, node).predicate }
    else
        .{ as(c.pm_until_node_t, node).until_keyword_loc, as(c.pm_until_node_t, node).predicate };
    const kw = t.atLoc(kw_loc) orelse return;
    const p = node.child(pred) orelse return;
    if (p.kind != c.PM_CALL_NODE or !std.mem.eql(u8, p.value, "!")) return;
    const bang = p.firstLive() orelse return;
    if (!std.mem.eql(u8, bang.text, "!")) return;
    if (bang.after()) |n| n.gap = bang.gap;
    bang.remove();
    kw.text = if (node.kind == c.PM_WHILE_NODE) "until" else "while";
    t.changed(node);
}

/// `if x then` at a line's end: the `then` goes.
fn multilineThen(t: *Tree, node: *Node) void {
    const loc = if (node.kind == c.PM_IF_NODE) as(c.pm_if_node_t, node).then_keyword_loc else as(c.pm_unless_node_t, node).then_keyword_loc;
    const then = t.atLoc(loc) orelse return;
    if (!std.mem.eql(u8, then.text, "then")) return;
    var n = then.after() orelse return;
    // `then # note`: the note stays.
    if (n.kind == c.PM_TOKEN_COMMENT) {
        n.gap = then.gap;
        n = n.after() orelse return;
    }
    if (!n.isNewline()) return;
    then.remove();
}

/// A method ending `x = expr` / `x` → `expr`.
fn redundantAssignment(t: *Tree, node: *Node) !void {
    const body = node.child(as(c.pm_def_node_t, node).body) orelse return;
    // With `rescue` the body is a `begin`: its main statements, no `else` or `ensure`.
    if (body.kind == c.PM_BEGIN_NODE) {
        const b = as(c.pm_begin_node_t, body);
        if (b.begin_keyword_loc.length != 0 or b.else_clause != null or b.ensure_clause != null) return;
        if (body.child(@ptrCast(b.statements))) |st| try returnedAssignment(t, st);
        return;
    }
    try returnedAssignment(t, body);
}

/// The value a method returns from `body`: its last statement, through the
/// branches of a conditional there.
fn returnedAssignment(t: *Tree, body: *Node) error{OutOfMemory}!void {
    if (body.kind != c.PM_STATEMENTS_NODE) return;
    const items = body.children.items;
    if (items.len == 0) return;
    const tail = items[items.len - 1];
    switch (tail.kind) {
        // A body with `rescue`: its main part, without an `else`.
        c.PM_BEGIN_NODE => {
            const b = as(c.pm_begin_node_t, tail);
            if (items.len != 1 or b.begin_keyword_loc.length != 0 or b.else_clause != null or b.ensure_clause != null) return;
            if (tail.child(@ptrCast(b.statements))) |st| try returnedAssignment(t, st);
            return;
        },
        c.PM_IF_NODE, c.PM_UNLESS_NODE, c.PM_CASE_NODE, c.PM_ELSE_NODE, c.PM_WHEN_NODE => {
            const modifier = switch (tail.kind) {
                c.PM_IF_NODE => as(c.pm_if_node_t, tail).end_keyword_loc.length == 0 and as(c.pm_if_node_t, tail).subsequent == null,
                c.PM_UNLESS_NODE => as(c.pm_unless_node_t, tail).end_keyword_loc.length == 0,
                else => false,
            };
            if (!modifier and !isTernary(tail)) for (tail.children.items) |ch| try branchTail(t, ch);
            return;
        },
        else => {},
    }
    if (items.len < 2) return;
    const write = items[items.len - 2];
    const read = items[items.len - 1];
    if (write.kind != c.PM_LOCAL_VARIABLE_WRITE_NODE or read.kind != c.PM_LOCAL_VARIABLE_READ_NODE) return;
    if (!std.mem.eql(u8, write.value, read.value)) return;
    const value = write.children.items[0];
    // A block parameter of the same name inside: RuboCop leaves it.
    if (shadows(value, write.value)) return;
    // The value takes the assignment's place; the read goes, line and all.
    const first = write.firstLive() orelse return;
    const vfirst = value.firstLive() orelse return;
    vfirst.gap = first.gap;
    var x: ?*Token = first;
    while (x) |y| : (x = y.next) {
        if (y == vfirst) break;
        if (!y.deleted) y.remove();
    }
    const r = read.firstLive() orelse return;
    if (r.startsLine()) if (r.previous()) |nl| if (nl.isNewline()) nl.remove();
    r.remove();
    t.changed(body);
}

fn branchTail(t: *Tree, node: *Node) error{OutOfMemory}!void {
    switch (node.kind) {
        c.PM_STATEMENTS_NODE => try returnedAssignment(t, node),
        c.PM_IF_NODE, c.PM_UNLESS_NODE, c.PM_ELSE_NODE, c.PM_WHEN_NODE => for (node.children.items) |ch| try branchTail(t, ch),
        else => {},
    }
}

/// `while x do` / … / `end` → no `do`.
fn loopDo(t: *Tree, node: *Node) void {
    const loc = if (node.kind == c.PM_WHILE_NODE) as(c.pm_while_node_t, node).do_keyword_loc else as(c.pm_until_node_t, node).do_keyword_loc;
    const do_kw = t.atLoc(loc) orelse return;
    const n = do_kw.after() orelse return;
    if (!n.isNewline()) return;
    do_kw.remove();
    t.rebuild = true;
}

/// In a `tap` block, a last line that only names a value does nothing.
fn voidTail(t: *Tree, node: *Node) void {
    const call = node.parent orelse return;
    if (call.kind != c.PM_CALL_NODE or !std.mem.eql(u8, call.value, "tap")) return;
    const body = node.child(as(c.pm_block_node_t, node).body) orelse return;
    if (body.kind != c.PM_STATEMENTS_NODE or body.children.items.len < 2) return;
    const last = body.children.items[body.children.items.len - 1];
    switch (last.kind) {
        c.PM_LOCAL_VARIABLE_READ_NODE, c.PM_INSTANCE_VARIABLE_READ_NODE, c.PM_SELF_NODE, c.PM_NIL_NODE, c.PM_TRUE_NODE, c.PM_FALSE_NODE => {},
        else => return,
    }
    const tok = last.firstLive() orelse return;
    if (!tok.startsLine()) return;
    if (tok.previous()) |nl| if (nl.isNewline()) nl.remove();
    tok.remove();
    t.changed(node);
}

fn onlyStatement(node: *const Node, stmts: ?*c.pm_statements_node_t) ?*Node {
    const st = node.child(@ptrCast(stmts orelse return null)) orelse return null;
    if (st.children.items.len != 1) return null;
    return st.children.items[0];
}

fn ifParts(node: *const Node) ?struct { then: *Node, otherwise: *Node } {
    const n = as(c.pm_if_node_t, node);
    const els = node.child(n.subsequent) orelse return null;
    if (els.kind != c.PM_ELSE_NODE) return null;
    return .{
        .then = onlyStatement(node, n.statements) orelse return null,
        .otherwise = onlyStatement(els, as(c.pm_else_node_t, els).statements) orelse return null,
    };
}

/// A branch's text where `||` can take it: a command gets parentheses.
fn operandText(t: *Tree, node: *Node) !?[]const u8 {
    switch (node.kind) {
        c.PM_IF_NODE, c.PM_UNLESS_NODE, c.PM_CASE_NODE, c.PM_WHILE_NODE, c.PM_UNTIL_NODE => return null,
        else => {},
    }
    if (node.kind == c.PM_AND_NODE or node.kind == c.PM_OR_NODE) {
        const op = t.atLoc(if (node.kind == c.PM_AND_NODE) as(c.pm_and_node_t, node).operator_loc else as(c.pm_or_node_t, node).operator_loc) orelse return null;
        if (std.ascii.isAlphabetic(op.text[0])) return null;
    }
    if (node.kind == c.PM_CALL_NODE) {
        const call = as(c.pm_call_node_t, node);
        // `--tlo` may have just taken its parentheses.
        const bare = if (t.atLoc(call.opening_loc)) |o| o.deleted else true;
        if (bare and call.arguments != null and call.message_loc.length != 0 and call.block == null) {
            const name = node.value;
            if (std.ascii.isAlphabetic(name[0]) or name[0] == '_') {
                const msg = t.atLoc(call.message_loc) orelse return null;
                // `raise A,\n "b"` → `raise(A, "b")`, on one line.
                var parts: std.ArrayList([]const u8) = .empty;
                for ((node.child(call.arguments) orelse return null).children.items) |arg| try parts.append(t.arena, try t.textOf(arg) orelse return null);
                const head = t.src[node.start .. msg.pos + msg.text.len];
                return try std.mem.concat(t.arena, u8, &.{ head, "(", try std.mem.join(t.arena, ", ", parts.items), ")" });
            }
        }
    }
    return try t.textOf(node);
}

/// `a ? a : b` → `a || b`.
fn redundantCondition(t: *Tree, node: *Node) !void {
    if (node.kind != c.PM_IF_NODE) return;
    if (node.parent) |p| if (p.kind == c.PM_IF_NODE) return;
    const parts = ifParts(node) orelse return;
    var pred = node.child(as(c.pm_if_node_t, node).predicate) orelse return;
    // `(a?) ? true : b`: the ternary rule may have just unwrapped it.
    if (pred.kind == c.PM_PARENTHESES_NODE and pred.children.items.len == 1 and pred.children.items[0].children.items.len == 1)
        pred = pred.children.items[0].children.items[0];
    // `@a = @a ? @a : b` is `@a ||= b`.
    if (node.parent) |w| if (variableWrite(w) != null and variableRead(pred) and std.mem.eql(u8, w.value, pred.value)) return;
    const a = try t.textOf(pred) orelse return;
    if (a.len == 0) return;
    const b = try t.textOf(parts.then) orelse return;
    // `a? ? true : b` → `a? || b`, a predicate's answer being a boolean.
    const predicate = parts.then.kind == c.PM_TRUE_NODE and pred.kind == c.PM_CALL_NODE and
        pred.value.len > 1 and pred.value[pred.value.len - 1] == '?' and std.ascii.isAlphanumeric(pred.value[0]) and
        as(c.pm_call_node_t, pred).block == null;
    if (!predicate and !std.mem.eql(u8, a, b)) return;
    const other = try operandText(t, parts.otherwise) orelse return;
    const parens = if (node.parent) |p| p.kind == c.PM_ARGUMENTS_NODE else false;
    const out = if (parens) try std.mem.concat(t.arena, u8, &.{ "(", a, " || ", other, ")" }) else try std.mem.concat(t.arena, u8, &.{ a, " || ", other });
    _ = t.rewrite(node, out);
}

fn variableRead(node: *const Node) bool {
    return switch (node.kind) {
        c.PM_LOCAL_VARIABLE_READ_NODE, c.PM_INSTANCE_VARIABLE_READ_NODE, c.PM_CLASS_VARIABLE_READ_NODE, c.PM_GLOBAL_VARIABLE_READ_NODE => true,
        else => false,
    };
}

fn variableWrite(node: *const Node) ?*Node {
    return switch (node.kind) {
        c.PM_LOCAL_VARIABLE_WRITE_NODE => node.child(as(c.pm_local_variable_write_node_t, node).value),
        c.PM_INSTANCE_VARIABLE_WRITE_NODE => node.child(as(c.pm_instance_variable_write_node_t, node).value),
        c.PM_CLASS_VARIABLE_WRITE_NODE => node.child(as(c.pm_class_variable_write_node_t, node).value),
        c.PM_GLOBAL_VARIABLE_WRITE_NODE => node.child(as(c.pm_global_variable_write_node_t, node).value),
        else => null,
    };
}

/// `@a = b unless @a` and `@a = @a ? @a : b` → `@a ||= b`.
fn orAssignment(t: *Tree, node: *Node) !void {
    const value: *Node, const target: []const u8 = if (node.kind == c.PM_UNLESS_NODE) blk: {
        const n = as(c.pm_unless_node_t, node);
        if (n.else_clause != null) return;
        const pred = node.child(n.predicate) orelse return;
        if (!variableRead(pred)) return;
        const w = onlyStatement(node, n.statements) orelse return;
        const v = variableWrite(w) orelse return;
        if (!std.mem.eql(u8, w.value, pred.value) or readKind(w.kind) != pred.kind) return;
        break :blk .{ v, pred.value };
    } else if (variableWrite(node)) |v| blk: {
        if (!isTernary(v) and v.kind != c.PM_IF_NODE) return;
        const parts = ifParts(v) orelse return;
        const pred = v.child(as(c.pm_if_node_t, v).predicate) orelse return;
        if (!variableRead(pred) or readKind(node.kind) != pred.kind or !std.mem.eql(u8, pred.value, node.value)) return;
        if (parts.then.kind != pred.kind or !std.mem.eql(u8, parts.then.value, node.value)) return;
        break :blk .{ parts.otherwise, node.value };
    } else return;
    const text = try t.textOf(value) orelse return;
    if (text.len == 0) return;
    _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ target, " ||= ", text }));
}

fn predicateSlot(node: *const Node) ?*Node {
    return switch (node.kind) {
        c.PM_IF_NODE => node.child(as(c.pm_if_node_t, node).predicate),
        c.PM_UNLESS_NODE => node.child(as(c.pm_unless_node_t, node).predicate),
        else => null,
    };
}

/// Calls in a condition: `a&.empty?` → `a && a.empty?`, and `x =~ /re/` →
/// `/re/.match?(x)` when nothing reads the match.
fn conditionCalls(t: *Tree, node: *Node) !void {
    if (node.kind == c.PM_WHEN_NODE) {
        const case = node.parent orelse return;
        if (case.kind != c.PM_CASE_NODE or as(c.pm_case_node_t, case).predicate != null) return;
        for (node.children.items) |cond| if (cond != node.child(@ptrCast(as(c.pm_when_node_t, node).statements))) try regexpMatch(t, cond);
        return;
    }
    const pred = predicateSlot(node) orelse return;
    if (node.kind == c.PM_IF_NODE or node.kind == c.PM_UNLESS_NODE) try emptySafeNavigation(t, pred);
    try regexpMatch(t, pred);
}

fn emptySafeNavigation(t: *Tree, pred: *Node) !void {
    if (pred.kind != c.PM_CALL_NODE or !std.mem.eql(u8, pred.value, "empty?")) return;
    const call = as(c.pm_call_node_t, pred);
    if (call.arguments != null or call.block != null) return;
    const op = t.atLoc(call.call_operator_loc) orelse return;
    if (!std.mem.eql(u8, op.text, "&.")) return;
    const r = pred.child(call.receiver) orelse return;
    if (!@import("calls.zig").primary(r)) return;
    const text = try t.textOf(r) orelse return;
    _ = t.rewrite(pred, try std.mem.concat(t.arena, u8, &.{ text, " && ", text, ".empty?" }));
}

/// Whether code after `node` may read its match, before another match
/// replaces it.
fn readsMatch(t: *const Tree, node: *const Node) bool {
    // A modifier's body comes before its condition.
    if (node.parent) |owner| if (owner.start < node.start) {
        const before = t.src[owner.start..node.start];
        if (std.mem.indexOf(u8, before, "last_match") != null or dollarMatch(before)) return true;
    };
    var scope = node;
    while (scope.parent) |p| : (scope = p) {
        if (p.kind == c.PM_DEF_NODE) {
            scope = p;
            break;
        }
    }
    var src = t.src[node.end..scope.end];
    for ([_][]const u8{ "=~", "!~", ".match(", ".match " }) |next| {
        if (std.mem.indexOf(u8, src, next)) |at| src = src[0..at];
    }
    return std.mem.indexOf(u8, src, "last_match") != null or dollarMatch(src);
}

fn dollarMatch(src: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, src, i, '$')) |at| : (i = at + 1) {
        if (at + 1 < src.len and std.mem.indexOfScalar(u8, "~&'`+123456789", src[at + 1]) != null) return true;
    }
    return false;
}

fn regexpMatch(t: *Tree, cond: *Node) !void {
    var pred = cond;
    // Parentheses the ternary rule added; the author's only around a match
    // with a literal side.
    if (pred.kind == c.PM_PARENTHESES_NODE) {
        const body = pred.child(as(c.pm_parentheses_node_t, pred).body) orelse return;
        if (body.kind != c.PM_STATEMENTS_NODE or body.children.items.len != 1) return;
        pred = body.children.items[0];
        if (t.src[cond.start] == '(') {
            if (pred.kind != c.PM_CALL_NODE or (!std.mem.eql(u8, pred.value, "=~") and !std.mem.eql(u8, pred.value, "!~"))) return;
            const lhs = pred.child(as(c.pm_call_node_t, pred).receiver) orelse return;
            if (lhs.kind != c.PM_REGULAR_EXPRESSION_NODE and lhs.kind != c.PM_INTERPOLATED_REGULAR_EXPRESSION_NODE) return;
        }
    }
    if (pred.kind != c.PM_CALL_NODE) return;
    const call = as(c.pm_call_node_t, pred);
    if (call.block != null) return;
    const name = pred.value;
    const a = t.arena;
    if (std.mem.eql(u8, name, "match")) {
        if (call.receiver == null or call.arguments == null) return;
        const args = pred.child(call.arguments) orelse return;
        if (args.children.items.len != 1) return;
        const lit = struct {
            fn f(n: *const Node) bool {
                return switch (n.kind) {
                    c.PM_REGULAR_EXPRESSION_NODE, c.PM_INTERPOLATED_REGULAR_EXPRESSION_NODE, c.PM_STRING_NODE, c.PM_INTERPOLATED_STRING_NODE => true,
                    else => false,
                };
            }
        }.f;
        if (!lit(args.children.items[0]) and !lit(pred.child(call.receiver) orelse return)) return;
        // The match is read: `=~` sets it without making a MatchData.
        if (readsMatch(t, pred)) {
            const r = try t.textOf(pred.child(call.receiver) orelse return) orelse return;
            const x = try t.textOf(args.children.items[0]) orelse return;
            if (!@import("calls.zig").primary(args.children.items[0])) return;
            _ = t.rewrite(pred, try std.mem.concat(a, u8, &.{ r, " =~ ", x }));
            return;
        }
        const msg = t.atLoc(call.message_loc) orelse return;
        msg.text = "match?";
        t.changed(pred);
        return;
    }
    const negated = std.mem.eql(u8, name, "!~");
    if (!negated and !std.mem.eql(u8, name, "=~")) return;
    if (call.call_operator_loc.length != 0) return;
    const lhs = pred.child(call.receiver) orelse return;
    const args = pred.child(call.arguments) orelse return;
    if (args.children.items.len != 1) return;
    const rhs = args.children.items[0];
    if (!negated and readsMatch(t, pred)) return;
    const literal = struct {
        fn f(n: *const Node) bool {
            return n.kind == c.PM_REGULAR_EXPRESSION_NODE or n.kind == c.PM_INTERPOLATED_REGULAR_EXPRESSION_NODE or n.kind == c.PM_STRING_NODE or n.kind == c.PM_INTERPOLATED_STRING_NODE;
        }
    }.f;
    const calls = @import("calls.zig");
    const isConst = struct {
        fn f(n: *const Node) bool {
            return n.kind == c.PM_CONSTANT_READ_NODE or n.kind == c.PM_CONSTANT_PATH_NODE;
        }
    }.f;
    // `key =~ PATTERN` → `PATTERN.match?(key)`.
    const re, const subject, const dot: []const u8 = if (literal(rhs)) .{ rhs, lhs, "." } else if (literal(lhs)) .{ lhs, rhs, "." } else if (isConst(rhs) and !isConst(lhs)) .{ rhs, lhs, "." } else .{ rhs, lhs, "&." };
    // A constant subject stays the receiver: `RUBY_PLATFORM.match?(/x/)`.
    const constant = subject.kind == c.PM_CONSTANT_READ_NODE or subject.kind == c.PM_CONSTANT_PATH_NODE;
    const recv = if (std.mem.eql(u8, dot, ".") and !constant) re else subject;
    const arg = if (std.mem.eql(u8, dot, ".") and !constant) subject else re;
    // A constant is never nil: no `&.` on it.
    const call_dot: []const u8 = if (constant) "." else dot;
    if (!calls.primary(recv)) return;
    const rt = try t.textOf(recv) orelse return;
    const at = try t.textOf(arg) orelse return;
    _ = t.rewrite(pred, try std.mem.concat(a, u8, &.{ if (negated) "!" else "", rt, call_dot, "match?(", at, ")" }));
}

/// Whether a literal condition is always true (1) or always false (0).
fn literalTruth(node: *const Node) ?bool {
    return switch (node.kind) {
        c.PM_TRUE_NODE, c.PM_INTEGER_NODE, c.PM_FLOAT_NODE, c.PM_RATIONAL_NODE, c.PM_IMAGINARY_NODE, c.PM_STRING_NODE, c.PM_SYMBOL_NODE => true,
        c.PM_ARRAY_NODE, c.PM_HASH_NODE => if (node.children.items.len == 0) true else null,
        c.PM_FALSE_NODE, c.PM_NIL_NODE => false,
        else => null,
    };
}

/// `x if true` → `x`; `x if false` goes; `if 1` / `a` / `else` / `b` / `end`
/// → `a`.
fn literalCondition(t: *Tree, node: *Node) void {
    if (node.kind != c.PM_IF_NODE and node.kind != c.PM_UNLESS_NODE) return;
    const unless = node.kind == c.PM_UNLESS_NODE;
    // An `elsif`'s turn comes with its `if`.
    if (node.parent) |p| if (p.kind == c.PM_IF_NODE and !unless and as(c.pm_if_node_t, p).subsequent == @as(?*c.pm_node_t, @ptrCast(@constCast(node.pm)))) return;
    const pred = predicateSlot(node) orelse return;
    const truth = literalTruth(pred) orelse return;
    const stmts_pm = if (unless) as(c.pm_unless_node_t, node).statements else as(c.pm_if_node_t, node).statements;
    const sub_pm: ?*c.pm_node_t = if (unless) @ptrCast(as(c.pm_unless_node_t, node).else_clause) else as(c.pm_if_node_t, node).subsequent;
    // Comments would go with the branch that goes.
    var x = node.first;
    while (x) |tok| : (x = tok.next) {
        if (!tok.deleted and tok.kind == c.PM_TOKEN_COMMENT) return;
        if (tok == node.last) break;
    }
    const statement = style.isStatement(node);
    if (truth != unless) {
        const body = node.child(@ptrCast(stmts_pm orelse return)) orelse return;
        // `x = if true` / `a` / `b` / `end` would assign `a`.
        if (!statement and body.children.items.len != 1) return;
        const text = (t.textOf(body) catch return) orelse return;
        _ = t.rewrite(node, text);
        return;
    }
    const sub = node.child(sub_pm) orelse {
        if (statement) _ = t.rewrite(node, "");
        return;
    };
    if (sub.kind == c.PM_IF_NODE) {
        // `if false` / `a` / `elsif b` … → `if b` ….
        const text = (t.textOf(sub) catch return) orelse return;
        if (!std.mem.startsWith(u8, text, "elsif")) return;
        _ = t.rewrite(node, std.mem.concat(t.arena, u8, &.{ "if", text[5..] }) catch return);
        return;
    }
    const body = sub.child(@ptrCast(as(c.pm_else_node_t, sub).statements)) orelse {
        if (statement) _ = t.rewrite(node, "");
        return;
    };
    if (!statement and body.children.items.len != 1) return;
    const text = (t.textOf(body) catch return) orelse return;
    _ = t.rewrite(node, text);
}

fn assigns(node: *const Node, name: []const u8) bool {
    switch (node.kind) {
        c.PM_LOCAL_VARIABLE_WRITE_NODE, c.PM_LOCAL_VARIABLE_TARGET_NODE, c.PM_LOCAL_VARIABLE_OPERATOR_WRITE_NODE, c.PM_LOCAL_VARIABLE_OR_WRITE_NODE, c.PM_LOCAL_VARIABLE_AND_WRITE_NODE => if (std.mem.eql(u8, node.value, name)) return true,
        else => {},
    }
    for (node.children.items) |ch| if (assigns(ch, name)) return true;
    return false;
}

/// `inject([]) { |memo, x| …; memo }` → `each_with_object([]) { |x, memo| … }`.
fn eachWithObject(t: *Tree, node: *Node) !void {
    const call = as(c.pm_call_node_t, node);
    if (!std.mem.eql(u8, node.value, "inject") and !std.mem.eql(u8, node.value, "reduce")) return;
    const args = node.child(call.arguments) orelse return;
    if (args.children.items.len != 1) return;
    switch (args.children.items[0].kind) {
        c.PM_INTEGER_NODE, c.PM_FLOAT_NODE, c.PM_RATIONAL_NODE, c.PM_IMAGINARY_NODE, c.PM_STRING_NODE, c.PM_SYMBOL_NODE, c.PM_NIL_NODE, c.PM_TRUE_NODE, c.PM_FALSE_NODE => return,
        else => {},
    }
    const block = node.child(call.block) orelse return;
    if (block.kind != c.PM_BLOCK_NODE) return;
    const bp = block.child(as(c.pm_block_node_t, block).parameters) orelse return;
    if (bp.kind != c.PM_BLOCK_PARAMETERS_NODE) return;
    const params = bp.child(as(c.pm_block_parameters_node_t, bp).parameters) orelse return;
    const ps = as(c.pm_parameters_node_t, params);
    if (ps.requireds.size != 2 or ps.optionals.size != 0 or ps.rest != null or ps.posts.size != 0 or ps.keywords.size != 0 or ps.keyword_rest != null or ps.block != null) return;
    const memo = params.children.items[0];
    if (memo.kind != c.PM_REQUIRED_PARAMETER_NODE) return;
    const body = block.child(as(c.pm_block_node_t, block).body) orelse return;
    if (body.kind != c.PM_STATEMENTS_NODE or body.children.items.len < 2) return;
    const last = body.children.items[body.children.items.len - 1];
    if (last.kind != c.PM_LOCAL_VARIABLE_READ_NODE or !std.mem.eql(u8, last.value, memo.value)) return;
    if (assigns(body, memo.value)) return;
    const other = try t.textOf(params.children.items[1]) orelse return;
    const msg = t.atLoc(call.message_loc) orelse return;
    const tok = last.firstLive() orelse return;
    if (tok.previous()) |prev| {
        if (prev.isNewline()) prev.remove();
        // `a; memo }`: RuboCop leaves the `;`, and its line break follows.
        if (prev.kind == c.PM_TOKEN_SEMICOLON) {
            prev.text = "\n";
            prev.kind = c.PM_TOKEN_NEWLINE;
        }
    }
    tok.remove();
    msg.text = "each_with_object";
    t.changed(node);
    _ = t.rewrite(params, try std.mem.concat(t.arena, u8, &.{ other, ", ", memo.value }));
}

fn holdsComment(node: *const Node) bool {
    var tok = node.first;
    while (tok) |x| : (tok = x.next) {
        if (!x.deleted and x.kind == c.PM_TOKEN_COMMENT) return true;
        if (x == node.last) break;
    }
    return false;
}

/// `[*%w[a b], c]` → `["a", "b", c]`, `f(*[1, 2])` → `f(1, 2)`, `x = *[1]` → `x = [1]`.
fn redundantSplat(t: *Tree, node: *Node) !void {
    const expr = node.child(as(c.pm_splat_node_t, node).expression) orelse return;
    const parent = node.parent orelse return;
    const a = t.arena;
    const listed = switch (parent.kind) {
        c.PM_ARRAY_NODE => as(c.pm_array_node_t, parent).opening_loc.length != 0,
        c.PM_ARGUMENTS_NODE => if (parent.parent) |p| p.kind == c.PM_CALL_NODE else false,
        else => return,
    };
    if (holdsComment(expr)) return;
    if (!listed) {
        // `x = *[1, 2]`: an implicit array of one splat.
        if (parent.children.items.len != 1 or expr.kind != c.PM_ARRAY_NODE) return;
        const w = parent.parent orelse return;
        if (!style.isAssignment(w.kind)) return;
        _ = t.rewrite(parent, try t.textOf(expr) orelse return);
        return;
    }
    switch (expr.kind) {
        c.PM_ARRAY_NODE => {
            const open = t.atLoc(as(c.pm_array_node_t, expr).opening_loc) orelse return;
            if (expr.children.items.len == 0) return;
            var parts: std.ArrayList([]const u8) = .empty;
            for (expr.children.items) |el| {
                if (open.text[0] == '[') {
                    try parts.append(a, try t.textOf(el) orelse return);
                } else if (parent.kind == c.PM_ARGUMENTS_NODE) {
                    // `f(*%w[a b])` stays.
                    return;
                } else if (std.mem.startsWith(u8, open.text, "%w") and el.kind == c.PM_STRING_NODE) {
                    if (std.mem.indexOfAny(u8, el.value, "\"\\#") != null) return;
                    try parts.append(a, try std.mem.concat(a, u8, &.{ "\"", el.value, "\"" }));
                } else if (std.mem.startsWith(u8, open.text, "%i") and el.kind == c.PM_SYMBOL_NODE) {
                    if (!@import("calls.zig").plainSymbol(el.value)) return;
                    try parts.append(a, try std.mem.concat(a, u8, &.{ ":", el.value }));
                } else return;
            }
            _ = t.rewrite(node, try std.mem.join(a, ", ", parts.items));
        },
        c.PM_STRING_NODE, c.PM_INTEGER_NODE, c.PM_FLOAT_NODE, c.PM_SYMBOL_NODE => _ = t.rewrite(node, try t.textOf(expr) orelse return),
        else => {},
    }
}

/// `x while false` never runs.
fn deadLoop(t: *Tree, node: *Node) void {
    const w = node.kind == c.PM_WHILE_NODE;
    const closing = if (w) as(c.pm_while_node_t, node).end_keyword_loc else as(c.pm_until_node_t, node).end_keyword_loc;
    if (closing.length != 0 or node.flags & c.PM_LOOP_FLAGS_BEGIN_MODIFIER != 0) return;
    const pred = node.child(if (w) as(c.pm_while_node_t, node).predicate else as(c.pm_until_node_t, node).predicate) orelse return;
    if (pred.kind != (if (w) c.PM_FALSE_NODE else c.PM_TRUE_NODE)) return;
    if (!style.isStatement(node)) return;
    _ = t.rewrite(node, "");
}

fn onlyExpression(body: ?*Node) ?*Node {
    const b = body orelse return null;
    if (b.kind != c.PM_STATEMENTS_NODE) return b;
    if (b.children.items.len != 1) return null;
    return b.children.items[0];
}

/// `def a; @a; end` → `attr_reader :a`, `def a=(v); @a = v; end` →
/// `attr_writer :a`. Not `a?` or `self.a`.
fn trivialAccessor(t: *Tree, node: *Node) !void {
    const d = as(c.pm_def_node_t, node);
    if (d.receiver != null) return;
    // In a class, `class << self` or the file; not a module or block.
    var up = node.parent;
    while (up) |u| : (up = u.parent) switch (u.kind) {
        c.PM_STATEMENTS_NODE, c.PM_BEGIN_NODE => {},
        c.PM_CLASS_NODE, c.PM_SINGLETON_CLASS_NODE, c.PM_PROGRAM_NODE => break,
        else => return,
    };
    const name = node.value;
    if (name.len == 0 or !(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) return;
    const last = name[name.len - 1];
    if (last == '?' or last == '!') return;
    const expr = onlyExpression(node.child(d.body)) orelse return;
    const a = t.arena;
    // A comment ending the `def` line stays, after the accessor; any other
    // keeps the method.
    var note: []const u8 = "";
    var scan = node.first;
    const def_kw = node.firstLive() orelse return;
    while (scan) |y| : (scan = y.next) {
        if (!y.deleted and y.kind == c.PM_TOKEN_COMMENT) {
            if (note.len > 0 or !def_kw.sameLine(y)) return;
            note = try std.mem.concat(a, u8, &.{ " ", y.text });
        }
        if (y == node.last) break;
    }
    if (last == '=') {
        const base = name[0 .. name.len - 1];
        const ps = node.child(d.parameters) orelse return;
        if (ps.children.items.len != 1 or ps.children.items[0].kind != c.PM_REQUIRED_PARAMETER_NODE) return;
        if (expr.kind != c.PM_INSTANCE_VARIABLE_WRITE_NODE or expr.value.len < 2 or !std.mem.eql(u8, expr.value[1..], base)) return;
        const v = expr.children.items[0];
        if (v.kind != c.PM_LOCAL_VARIABLE_READ_NODE or !std.mem.eql(u8, v.value, ps.children.items[0].value)) return;
        _ = t.rewrite(node, try std.mem.concat(a, u8, &.{ "attr_writer :", base, note }));
        return;
    }
    if (d.parameters != null) return;
    if (expr.kind != c.PM_INSTANCE_VARIABLE_READ_NODE or expr.value.len < 2 or !std.mem.eql(u8, expr.value[1..], name)) return;
    _ = t.rewrite(node, try std.mem.concat(a, u8, &.{ "attr_reader :", name, note }));
}

/// `module M; def M.x; end; end` → `def self.x`.
fn classMethodReceiver(t: *Tree, node: *Node) void {
    const d = as(c.pm_def_node_t, node);
    const recv = node.child(d.receiver) orelse return;
    if (recv.kind != c.PM_CONSTANT_READ_NODE) return;
    var up = node.parent;
    while (up) |u| : (up = u.parent) {
        switch (u.kind) {
            c.PM_STATEMENTS_NODE => continue,
            c.PM_CLASS_NODE, c.PM_MODULE_NODE => {
                const path = u.children.items[0];
                if (path.kind != c.PM_CONSTANT_READ_NODE or !std.mem.eql(u8, path.value, recv.value)) return;
                const tok = recv.firstLive() orelse return;
                tok.text = "self";
                tok.kind = c.PM_TOKEN_KEYWORD_SELF;
                t.changed(node);
                return;
            },
            else => return,
        }
    }
}

/// The scope a local lives in: the def, lambda or file.
fn localScope(node: *const Node) *const Node {
    var up = node.parent;
    var last = node;
    while (up) |u| : (up = u.parent) {
        const body: ?*const c.pm_node_t = switch (u.kind) {
            c.PM_DEF_NODE => return u,
            c.PM_CLASS_NODE => as(c.pm_class_node_t, u).body,
            c.PM_MODULE_NODE => as(c.pm_module_node_t, u).body,
            c.PM_SINGLETON_CLASS_NODE => as(c.pm_singleton_class_node_t, u).body,
            else => null,
        };
        // `class << x = y`: the expression is the outer scope's.
        if (body) |b| if (u.child(b) == last) return u;
        last = u;
    }
    return last;
}

fn readsLocal(node: *const Node, name: []const u8) bool {
    switch (node.kind) {
        c.PM_LOCAL_VARIABLE_READ_NODE, c.PM_LOCAL_VARIABLE_OR_WRITE_NODE, c.PM_LOCAL_VARIABLE_AND_WRITE_NODE => if (std.mem.eql(u8, node.value, name)) return true,
        // Its value is the name and the operator: `n +`.
        c.PM_LOCAL_VARIABLE_OPERATOR_WRITE_NODE => if (std.mem.startsWith(u8, node.value, name) and node.value.len > name.len and node.value[name.len] == ' ') return true,
        // `binding` and `eval` see every local.
        c.PM_CALL_NODE => if (std.mem.eql(u8, node.value, "binding") or std.mem.eql(u8, node.value, "eval") or std.mem.eql(u8, node.value, "local_variables")) return true,
        c.PM_FORWARDING_SUPER_NODE => return true,
        else => {},
    }
    for (node.children.items) |ch| if (readsLocal(ch, name)) return true;
    return false;
}

/// Whether a `rescue` or `ensure` in `node` reads `name`: an exception can
/// reach one between two writes.
fn rescueReads(node: *const Node, name: []const u8) bool {
    if (node.kind == c.PM_RESCUE_NODE or node.kind == c.PM_ENSURE_NODE) return readsLocal(node, name);
    for (node.children.items) |ch| if (rescueReads(ch, name)) return true;
    return false;
}

/// Whether the write's value is lost before anyone reads it: no read in
/// its scope; the next statement writing it again; `a = a = x`.
fn uselessWrite(node: *const Node) bool {
    const name = node.value;
    const scope = localScope(node);
    if (!readsLocal(scope, name)) return true;
    const p = node.parent orelse return false;
    if (p.kind == c.PM_LOCAL_VARIABLE_WRITE_NODE and std.mem.eql(u8, p.value, name)) return true;
    if (p.kind != c.PM_STATEMENTS_NODE) return false;
    const items = p.children.items;
    const i = std.mem.indexOfScalar(*Node, items, @constCast(node)) orelse return false;
    if (i + 1 >= items.len) return false;
    const next = items[i + 1];
    if (next.kind != c.PM_LOCAL_VARIABLE_WRITE_NODE or !std.mem.eql(u8, next.value, name)) return false;
    if (readsLocal(next.children.items[0], name)) return false;
    return !rescueReads(scope, name);
}

/// `n = gets.to_i` with `n` never read → `gets.to_i`.
fn uselessAssignment(t: *Tree, node: *Node) void {
    const name = node.value;
    if (name.len == 0 or name[0] == '_') return;
    // Multiple assignment and the like.
    const p = node.parent orelse return;
    if (p.kind == c.PM_MULTI_WRITE_NODE) return;
    if (!uselessWrite(node)) return;
    const value = node.children.items[0];
    const first = node.firstLive() orelse return;
    const vfirst = value.firstLive() orelse return;
    vfirst.gap = first.gap;
    var x: ?*Token = first;
    while (x) |y| : (x = y.next) {
        if (y == vfirst) break;
        if (!y.deleted) y.remove();
    }
    t.changed(node);
}

/// `"#{x.to_s}"` → `"#{x}"`.
fn interpolatedToS(t: *Tree, node: *Node) !void {
    const st = if (node.children.items.len == 1) node.children.items[0] else return;
    if (st.kind != c.PM_STATEMENTS_NODE or st.children.items.len != 1) return;
    const call = st.children.items[0];
    if (call.kind != c.PM_CALL_NODE or !std.mem.eql(u8, call.value, "to_s")) return;
    const cc = as(c.pm_call_node_t, call);
    if (cc.arguments != null or cc.block != null) return;
    // `#{to_s}` → `#{self}`.
    if (cc.receiver == null) {
        if (cc.opening_loc.length != 0) return;
        _ = t.rewrite(call, "self");
        return;
    }
    const dot = t.atLoc(cc.call_operator_loc) orelse return;
    if (!std.mem.eql(u8, dot.text, ".")) return;
    if (call.child(cc.receiver) == null) return;
    dot.remove();
    (t.atLoc(cc.message_loc) orelse return).remove();
    if (t.atLoc(cc.opening_loc)) |o| o.remove();
    if (t.atLoc(cc.closing_loc)) |cl| cl.remove();
    t.changed(call);
}

/// `rescue E => e` with `e` never read → `rescue E`.
fn unusedRescueVariable(t: *Tree, node: *Node) void {
    const r = as(c.pm_rescue_node_t, node);
    const ref = node.child(r.reference) orelse return;
    if (ref.kind != c.PM_LOCAL_VARIABLE_TARGET_NODE or ref.value.len == 0 or ref.value[0] == '_') return;
    if (readsOutsideRescues(localScope(node), node, ref.value)) return;
    const arrow = t.atLoc(r.operator_loc) orelse return;
    const tok = ref.firstLive() orelse return;
    arrow.remove();
    tok.remove();
    t.changed(node);
}

/// A method's last statement `n += 1` → `n + 1`: the write is never read.
fn unusedOperatorWrite(t: *Tree, node: *Node) void {
    const st = node.parent orelse return;
    if (st.kind != c.PM_STATEMENTS_NODE or st.children.items[st.children.items.len - 1] != node) return;
    const def = st.parent orelse return;
    // A method's, or a block's on its own parameter: `|sum, x| sum += x`.
    if (def.kind == c.PM_BLOCK_NODE) {
        const bp = def.child(as(c.pm_block_node_t, def).parameters) orelse return;
        const name = node.value[0 .. std.mem.indexOfScalar(u8, node.value, ' ') orelse return];
        if (!writesParam(bp, name)) return;
    } else if (def.kind != c.PM_DEF_NODE) return;
    const op = t.atLoc(as(c.pm_local_variable_operator_write_node_t, node).binary_operator_loc) orelse return;
    if (op.text.len < 2 or op.text[op.text.len - 1] != '=') return;
    op.text = op.text[0 .. op.text.len - 1];
    t.changed(node);
}

const comparisons = [_][]const u8{ "==", "!=", "<", ">", "<=", ">=", "===", "eql?", "equal?" };

/// `a < b ? true : false` → `a < b`; `false : true` → `!(a < b)`.
fn redundantConditional(t: *Tree, node: *Node) !void {
    const parts = ifParts(node) orelse return;
    const pred = node.child(as(c.pm_if_node_t, node).predicate) orelse return;
    if (pred.kind != c.PM_CALL_NODE) return;
    const compare = for (comparisons) |o| {
        if (std.mem.eql(u8, o, pred.value)) break true;
    } else false;
    if (!compare) return;
    const yes = parts.then.kind;
    const no = parts.otherwise.kind;
    const flip = if (yes == c.PM_TRUE_NODE and no == c.PM_FALSE_NODE) false else if (yes == c.PM_FALSE_NODE and no == c.PM_TRUE_NODE) true else return;
    const text = try t.textOf(pred) orelse return;
    const value = if (flip) try std.mem.concat(t.arena, u8, &.{ "!(", text, ")" }) else text;
    // `elsif a < b` / `true` / `else` / `false` → `else` / `a < b`.
    const elsif = if (node.parent) |p| p.kind == c.PM_IF_NODE else false;
    if (!elsif) {
        _ = t.rewrite(node, value);
        return;
    }
    // An `elsif`'s tokens run through the `end` it shares.
    const last = node.lastLive() orelse return;
    const end: []const u8 = if (std.mem.eql(u8, last.text, "end")) "\nend" else "";
    _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ "else\n", value, end }));
}

/// `@x ||= begin` / `f` / `end` → `@x ||= f`: one statement and nothing to
/// rescue.
fn assignedBegin(t: *Tree, node: *Node) !void {
    if (node.children.items.len == 0) return;
    const begin = node.children.items[node.children.items.len - 1];
    if (begin.kind != c.PM_BEGIN_NODE) return;
    const n = as(c.pm_begin_node_t, begin);
    if (n.begin_keyword_loc.length == 0 or n.rescue_clause != null or n.else_clause != null or n.ensure_clause != null) return;
    // `begin; f; end`: RuboCop's fix leaves a `;` ahead of the line, and
    // standardrb gives it up.
    if (t.atLoc(n.begin_keyword_loc)) |kw| if (kw.after()) |semi| if (semi.kind == c.PM_TOKEN_SEMICOLON) return;
    const st = begin.child(n.statements) orelse return;
    if (st.children.items.len != 1) return;
    const text = try t.textOf(st.children.items[0]) orelse return;
    _ = t.rewrite(begin, text);
}

/// Whether a ternary's condition or branch needs parentheses: what binds
/// looser than `?` and `:`, or would read on.
fn ternaryLoose(t: *const Tree, node: *const Node) bool {
    switch (node.kind) {
        c.PM_IF_NODE, c.PM_UNLESS_NODE, c.PM_RESCUE_MODIFIER_NODE, c.PM_MATCH_PREDICATE_NODE, c.PM_MATCH_REQUIRED_NODE => return true,
        c.PM_AND_NODE, c.PM_OR_NODE => {
            const op = t.atLoc(if (node.kind == c.PM_AND_NODE) as(c.pm_and_node_t, node).operator_loc else as(c.pm_or_node_t, node).operator_loc) orelse return true;
            return std.ascii.isAlphabetic(op.text[0]);
        },
        c.PM_CALL_NODE => {
            const call = as(c.pm_call_node_t, node);
            if (std.mem.eql(u8, node.value, "!") and call.message_loc.length == 3) return true;
            if (call.equal_loc.length != 0) return true;
            const name = node.value;
            return call.arguments != null and call.opening_loc.length == 0 and name.len > 0 and (std.ascii.isAlphabetic(name[0]) or name[0] == '_');
        },
        c.PM_YIELD_NODE => return as(c.pm_yield_node_t, node).arguments != null and as(c.pm_yield_node_t, node).lparen_loc.length == 0,
        c.PM_SUPER_NODE => return as(c.pm_super_node_t, node).arguments != null and as(c.pm_super_node_t, node).lparen_loc.length == 0,
        else => return style.isAssignment(node.kind),
    }
}

/// `if a then b else c end` on one line → `a ? b : c`; with an `elsif`, or
/// a conditional in a branch, on lines of its own.
fn oneLineConditional(t: *Tree, node: *Node) !void {
    const unless = node.kind == c.PM_UNLESS_NODE;
    const kw_loc, const end_loc, const pred_pm, const yes_pm, const sub_pm = if (unless) blk: {
        const n = as(c.pm_unless_node_t, node);
        break :blk .{ n.unless_keyword_loc, n.end_keyword_loc, n.predicate, n.statements, @as(?*c.pm_node_t, @ptrCast(n.else_clause)) };
    } else blk: {
        const n = as(c.pm_if_node_t, node);
        break :blk .{ n.if_keyword_loc, n.end_keyword_loc, n.predicate, n.statements, n.subsequent };
    };
    const kw = t.atLoc(kw_loc) orelse return;
    if (!std.mem.eql(u8, kw.text, if (unless) "unless" else "if")) return;
    const end = t.atLoc(end_loc) orelse return;
    if (!kw.sameLine(end)) return;
    // `if … end.to_s`: the call would take the last branch alone.
    if (node.parent) |p| if (p.kind == c.PM_CALL_NODE and p.children.items.len > 0 and p.children.items[0] == node) return;
    // The clauses: conditions and bodies, `else`'s condition null.
    var conds: std.ArrayList(?*Node) = .empty;
    var bodies: std.ArrayList(*Node) = .empty;
    try conds.append(t.arena, node.child(pred_pm) orelse return);
    try bodies.append(t.arena, onlyStatement(node, yes_pm) orelse return);
    var sub = node.child(sub_pm) orelse return;
    while (sub.kind == c.PM_IF_NODE) {
        const e = as(c.pm_if_node_t, sub);
        try conds.append(t.arena, sub.child(e.predicate) orelse return);
        try bodies.append(t.arena, onlyStatement(sub, e.statements) orelse return);
        sub = sub.child(e.subsequent) orelse return;
    }
    if (sub.kind != c.PM_ELSE_NODE) return;
    try conds.append(t.arena, null);
    try bodies.append(t.arena, onlyStatement(sub, as(c.pm_else_node_t, sub).statements) orelse return);
    var multiline = conds.items.len > 2;
    for (bodies.items) |b| switch (b.kind) {
        // `a ? return : b` is a void value to the parser gem.
        c.PM_RETURN_NODE, c.PM_BREAK_NODE, c.PM_NEXT_NODE, c.PM_REDO_NODE, c.PM_RETRY_NODE => return,
        c.PM_IF_NODE, c.PM_UNLESS_NODE => multiline = true,
        else => {},
    };
    if (multiline) {
        var out: std.ArrayList(u8) = .empty;
        for (conds.items, bodies.items, 0..) |cond, body, i| {
            if (cond) |x| {
                try out.appendSlice(t.arena, if (i == 0) (if (unless) "unless " else "if ") else "\nelsif ");
                try out.appendSlice(t.arena, try t.textOf(x) orelse return);
            } else try out.appendSlice(t.arena, "\nelse");
            try out.append(t.arena, '\n');
            try out.appendSlice(t.arena, try t.textOf(body) orelse return);
        }
        try out.appendSlice(t.arena, "\nend");
        _ = t.rewrite(node, out.items);
        return;
    }
    var parts: [3][]const u8 = undefined;
    const pred = conds.items[0].?;
    for ([_]*Node{ pred, bodies.items[@intFromBool(unless)], bodies.items[@intFromBool(!unless)] }, 0..) |part, i| {
        const text = try t.textOf(part) orelse return;
        if (std.mem.indexOfScalar(u8, text, '\n') != null) return;
        parts[i] = if (ternaryLoose(t, part)) try std.mem.concat(t.arena, u8, &.{ "(", text, ")" }) else text;
    }
    _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ parts[0], " ? ", parts[1], " : ", parts[2] }));
}

/// `a if b if c` → `if c` / `a if b` / `end`.
fn modifierOfModifier(t: *Tree, node: *Node) !void {
    if (!style.modifierForm(node)) return;
    const pred_pm, const st_pm, const kw = if (node.kind == c.PM_IF_NODE)
        .{ as(c.pm_if_node_t, node).predicate, as(c.pm_if_node_t, node).statements, "if " }
    else
        .{ as(c.pm_unless_node_t, node).predicate, as(c.pm_unless_node_t, node).statements, "unless " };
    const st = node.child(@ptrCast(st_pm)) orelse return;
    if (st.children.items.len != 1) return;
    const inner = st.children.items[0];
    if ((inner.kind != c.PM_IF_NODE and inner.kind != c.PM_UNLESS_NODE) or !style.modifierForm(inner)) return;
    const cond = try t.textOf(node.child(pred_pm) orelse return) orelse return;
    const body = try t.textOf(inner) orelse return;
    _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ kw, cond, "\n", body, "\nend" }));
}

/// `@x ||= (` / `a` / `b` / `)` → `@x ||= begin` / `a` / `b` / `end`.
fn multilineMemoization(t: *Tree, node: *Node) !void {
    if (node.rewritten or node.children.items.len == 0) return;
    if (node.kind == c.PM_LOCAL_VARIABLE_AND_WRITE_NODE or node.kind == c.PM_INSTANCE_VARIABLE_AND_WRITE_NODE) return;
    const parens = node.children.items[node.children.items.len - 1];
    if (parens.kind != c.PM_PARENTHESES_NODE or parens.children.items.len != 1) return;
    const open = parens.firstLive() orelse return;
    const close = parens.lastLive() orelse return;
    if (open.sameLine(close)) return;
    const first = open.after() orelse return;
    const last = close.previous() orelse return;
    open.text = "begin";
    open.kind = c.PM_TOKEN_KEYWORD_BEGIN;
    close.text = "end";
    close.kind = c.PM_TOKEN_KEYWORD_END;
    if (!first.isNewline() and !first.startsLine()) _ = try t.insertAfter(open, c.PM_TOKEN_NEWLINE, "\n", "");
    if (!close.startsLine() and !last.isNewline()) _ = try t.insertBefore(close, c.PM_TOKEN_NEWLINE, "\n", "");
    t.changed(node);
}

/// Whether `name` is read in `rescue` itself or anywhere but in the other
/// clauses that bind it too.
fn readsOutsideRescues(node: *const Node, rescue: *const Node, name: []const u8) bool {
    if (node.kind == c.PM_RESCUE_NODE and node != rescue) {
        const r = as(c.pm_rescue_node_t, node);
        if (node.child(r.reference)) |ref| if (std.mem.eql(u8, ref.value, name)) {
            // Its own binding; the chained clauses after it still count.
            if (node.child(r.subsequent)) |next| return readsOutsideRescues(next, rescue, name);
            return false;
        };
    }
    if (node == rescue) {
        const r = as(c.pm_rescue_node_t, node);
        if (node.child(@ptrCast(r.statements))) |st| if (readsLocal(st, name)) return true;
        if (node.child(r.subsequent)) |next| return readsOutsideRescues(next, rescue, name);
        return false;
    }
    switch (node.kind) {
        c.PM_LOCAL_VARIABLE_READ_NODE, c.PM_LOCAL_VARIABLE_OR_WRITE_NODE, c.PM_LOCAL_VARIABLE_AND_WRITE_NODE => if (std.mem.eql(u8, node.value, name)) return true,
        c.PM_LOCAL_VARIABLE_OPERATOR_WRITE_NODE => if (std.mem.startsWith(u8, node.value, name) and node.value.len > name.len and node.value[name.len] == ' ') return true,
        c.PM_CALL_NODE => if (std.mem.eql(u8, node.value, "binding") or std.mem.eql(u8, node.value, "eval") or std.mem.eql(u8, node.value, "local_variables")) return true,
        else => {},
    }
    for (node.children.items) |ch| if (readsOutsideRescues(ch, rescue, name)) return true;
    return false;
}

/// `if x; y end` → `x ? y : nil`, on one line. Not for `yield`, `return`
/// and the like, which a ternary can't hold bare.
fn ifWithSemicolon(t: *Tree, node: *Node) !void {
    const unless = node.kind == c.PM_UNLESS_NODE;
    const kw_loc, const end_loc, const pred_pm, const yes_pm, const sub_pm = if (unless) blk: {
        const n = as(c.pm_unless_node_t, node);
        break :blk .{ n.unless_keyword_loc, n.end_keyword_loc, n.predicate, n.statements, @as(?*c.pm_node_t, @ptrCast(n.else_clause)) };
    } else blk: {
        const n = as(c.pm_if_node_t, node);
        break :blk .{ n.if_keyword_loc, n.end_keyword_loc, n.predicate, n.statements, n.subsequent };
    };
    const kw = t.atLoc(kw_loc) orelse return;
    if (!std.mem.eql(u8, kw.text, if (unless) "unless" else "if")) return;
    const end = t.atLoc(end_loc) orelse return;
    if (!kw.sameLine(end) or t.holdsHeredoc(node)) return;
    const pred = node.child(pred_pm) orelse return;
    const semi = (pred.lastLive() orelse return).after() orelse return;
    if (semi.kind != c.PM_TOKEN_SEMICOLON) return;
    var yes: ?*Node = onlyStatement(node, yes_pm) orelse return;
    var no: ?*Node = null;
    if (node.child(sub_pm)) |e| {
        if (e.kind != c.PM_ELSE_NODE) return;
        no = onlyStatement(e, as(c.pm_else_node_t, e).statements) orelse return;
    }
    if (unless) std.mem.swap(?*Node, &yes, &no);
    for ([_]?*Node{ yes, no }) |b| if (b) |branch| switch (branch.kind) {
        c.PM_RETURN_NODE, c.PM_BREAK_NODE, c.PM_NEXT_NODE, c.PM_YIELD_NODE, c.PM_SUPER_NODE, c.PM_IF_NODE, c.PM_UNLESS_NODE => return,
        c.PM_CALL_NODE => if (style.isBinaryCall(branch)) return,
        else => {},
    };
    const cond = try t.textOf(pred) orelse return;
    const a = if (yes) |x| try operandText(t, x) orelse return else "nil";
    const b = if (no) |x| try operandText(t, x) orelse return else "nil";
    _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ cond, " ? ", a, " : ", b }));
}

/// `def self::a` → `def self.a`.
fn colonDef(t: *Tree, node: *Node) void {
    const op = t.atLoc(as(c.pm_def_node_t, node).operator_loc) orelse return;
    if (!std.mem.eql(u8, op.text, "::")) return;
    op.text = ".";
    op.kind = c.PM_TOKEN_DOT;
    t.rebuild = true;
}

fn shadows(node: *const Node, name: []const u8) bool {
    switch (node.kind) {
        c.PM_REQUIRED_PARAMETER_NODE, c.PM_OPTIONAL_PARAMETER_NODE, c.PM_BLOCK_LOCAL_VARIABLE_NODE => if (std.mem.eql(u8, node.value, name)) return true,
        else => {},
    }
    for (node.children.items) |ch| if (shadows(ch, name)) return true;
    return false;
}

fn writesParam(node: *const Node, name: []const u8) bool {
    if (node.kind == c.PM_REQUIRED_PARAMETER_NODE and std.mem.eql(u8, node.value, name)) return true;
    for (node.children.items) |ch| if (writesParam(ch, name)) return true;
    return false;
}

fn hasKind(node: *const Node, kind: c.pm_node_type_t) bool {
    if (node.kind == kind) return true;
    for (node.children.items) |ch| if (hasKind(ch, kind)) return true;
    return false;
}
