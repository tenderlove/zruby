//! Spaces around operators. One space each side, unless the extra spaces line
//! the operator, or the value after it, up with a neighbouring line.

const std = @import("std");
const c = @import("prism_c");
const tree = @import("tree.zig");
const spacing = @import("spacing.zig");
const Lines = @import("lines.zig").Lines;
const Token = tree.Token;
const Tree = tree.Tree;
const Node = tree.Node;

const Kind = enum {
    /// A variable or constant assignment: these align with each other.
    assign,
    op,
    /// `**`
    tight,
    /// A pair's `=>`: any space after it is fine.
    pair,
};

const Op = struct { tok: *Token, kind: Kind };

const Ctx = struct {
    t: *Tree,
    lines: *const Lines,
    ops: std.ArrayList(Op) = .empty,
    /// Per line: the first operator and the first assignment on it.
    first_op: []?Op = &.{},
    first_assign: []?*Token = &.{},
};

pub fn run(t: *Tree, lines: *const Lines) !void {
    var ctx: Ctx = .{ .t = t, .lines = lines };
    try collect(&ctx, t.root);
    std.mem.sort(Op, ctx.ops.items, {}, struct {
        fn lt(_: void, a: Op, b: Op) bool {
            return a.tok.pos < b.tok.pos;
        }
    }.lt);
    ctx.first_op = try t.arena.alloc(?Op, lines.count());
    ctx.first_assign = try t.arena.alloc(?*Token, lines.count());
    @memset(ctx.first_op, null);
    @memset(ctx.first_assign, null);
    for (ctx.ops.items) |op| {
        const l = lines.lineOf(op.tok);
        if (ctx.first_op[l] == null) ctx.first_op[l] = op;
        if (op.kind == .assign and ctx.first_assign[l] == null) ctx.first_assign[l] = op.tok;
    }
    for (ctx.ops.items) |op| try apply(&ctx, op);
}

fn add(ctx: *Ctx, loc: c.pm_location_t, kind: Kind) !void {
    const tok = ctx.t.atLoc(loc) orelse return;
    try ctx.ops.append(ctx.t.arena, .{ .tok = tok, .kind = kind });
}

fn as(comptime T: type, node: *const Node) *const T {
    return @ptrCast(@alignCast(node.pm.?));
}

const writes = .{
    .{ c.PM_CALL_AND_WRITE_NODE, c.pm_call_and_write_node_t, "operator_loc", true },
    .{ c.PM_CALL_OPERATOR_WRITE_NODE, c.pm_call_operator_write_node_t, "binary_operator_loc", true },
    .{ c.PM_CALL_OR_WRITE_NODE, c.pm_call_or_write_node_t, "operator_loc", true },
    .{ c.PM_CLASS_VARIABLE_AND_WRITE_NODE, c.pm_class_variable_and_write_node_t, "operator_loc", true },
    .{ c.PM_CLASS_VARIABLE_OPERATOR_WRITE_NODE, c.pm_class_variable_operator_write_node_t, "binary_operator_loc", true },
    .{ c.PM_CLASS_VARIABLE_OR_WRITE_NODE, c.pm_class_variable_or_write_node_t, "operator_loc", true },
    .{ c.PM_CLASS_VARIABLE_WRITE_NODE, c.pm_class_variable_write_node_t, "operator_loc", true },
    .{ c.PM_CONSTANT_AND_WRITE_NODE, c.pm_constant_and_write_node_t, "operator_loc", true },
    .{ c.PM_CONSTANT_OPERATOR_WRITE_NODE, c.pm_constant_operator_write_node_t, "binary_operator_loc", true },
    .{ c.PM_CONSTANT_OR_WRITE_NODE, c.pm_constant_or_write_node_t, "operator_loc", true },
    .{ c.PM_CONSTANT_PATH_AND_WRITE_NODE, c.pm_constant_path_and_write_node_t, "operator_loc", true },
    .{ c.PM_CONSTANT_PATH_OPERATOR_WRITE_NODE, c.pm_constant_path_operator_write_node_t, "binary_operator_loc", true },
    .{ c.PM_CONSTANT_PATH_OR_WRITE_NODE, c.pm_constant_path_or_write_node_t, "operator_loc", true },
    .{ c.PM_CONSTANT_PATH_WRITE_NODE, c.pm_constant_path_write_node_t, "operator_loc", true },
    .{ c.PM_CONSTANT_WRITE_NODE, c.pm_constant_write_node_t, "operator_loc", true },
    .{ c.PM_GLOBAL_VARIABLE_AND_WRITE_NODE, c.pm_global_variable_and_write_node_t, "operator_loc", true },
    .{ c.PM_GLOBAL_VARIABLE_OPERATOR_WRITE_NODE, c.pm_global_variable_operator_write_node_t, "binary_operator_loc", true },
    .{ c.PM_GLOBAL_VARIABLE_OR_WRITE_NODE, c.pm_global_variable_or_write_node_t, "operator_loc", true },
    .{ c.PM_GLOBAL_VARIABLE_WRITE_NODE, c.pm_global_variable_write_node_t, "operator_loc", true },
    .{ c.PM_INDEX_AND_WRITE_NODE, c.pm_index_and_write_node_t, "operator_loc", true },
    .{ c.PM_INDEX_OPERATOR_WRITE_NODE, c.pm_index_operator_write_node_t, "binary_operator_loc", true },
    .{ c.PM_INDEX_OR_WRITE_NODE, c.pm_index_or_write_node_t, "operator_loc", true },
    .{ c.PM_INSTANCE_VARIABLE_AND_WRITE_NODE, c.pm_instance_variable_and_write_node_t, "operator_loc", true },
    .{ c.PM_INSTANCE_VARIABLE_OPERATOR_WRITE_NODE, c.pm_instance_variable_operator_write_node_t, "binary_operator_loc", true },
    .{ c.PM_INSTANCE_VARIABLE_OR_WRITE_NODE, c.pm_instance_variable_or_write_node_t, "operator_loc", true },
    .{ c.PM_INSTANCE_VARIABLE_WRITE_NODE, c.pm_instance_variable_write_node_t, "operator_loc", true },
    .{ c.PM_LOCAL_VARIABLE_AND_WRITE_NODE, c.pm_local_variable_and_write_node_t, "operator_loc", true },
    .{ c.PM_LOCAL_VARIABLE_OPERATOR_WRITE_NODE, c.pm_local_variable_operator_write_node_t, "binary_operator_loc", true },
    .{ c.PM_LOCAL_VARIABLE_OR_WRITE_NODE, c.pm_local_variable_or_write_node_t, "operator_loc", true },
    .{ c.PM_LOCAL_VARIABLE_WRITE_NODE, c.pm_local_variable_write_node_t, "operator_loc", true },
    .{ c.PM_MULTI_WRITE_NODE, c.pm_multi_write_node_t, "operator_loc", true },
};

fn collect(ctx: *Ctx, node: *Node) !void {
    for (node.children.items) |child| try collect(ctx, child);
    const pm = node.pm orelse return;
    switch (pm.type) {
        c.PM_CALL_NODE => {
            const call = as(c.pm_call_node_t, node);
            if (call.equal_loc.length != 0) try add(ctx, call.equal_loc, .op);
            if (call.receiver == null or call.call_operator_loc.length != 0 or call.opening_loc.length != 0) return;
            const args = call.arguments orelse return;
            if (args.*.arguments.size != 1 or !isOperator(node.value)) return;
            if (std.mem.eql(u8, node.value, "/") and args.*.arguments.nodes[0].*.type == c.PM_RATIONAL_NODE) return;
            try add(ctx, call.message_loc, if (std.mem.eql(u8, node.value, "**")) .tight else .op);
        },
        c.PM_AND_NODE => try add(ctx, symbolic(as(c.pm_and_node_t, node).operator_loc), .op),
        c.PM_OR_NODE => try add(ctx, symbolic(as(c.pm_or_node_t, node).operator_loc), .op),
        c.PM_ASSOC_NODE => try add(ctx, as(c.pm_assoc_node_t, node).operator_loc, .pair),
        c.PM_RESCUE_NODE => try add(ctx, as(c.pm_rescue_node_t, node).operator_loc, .op),
        c.PM_CAPTURE_PATTERN_NODE => try add(ctx, as(c.pm_capture_pattern_node_t, node).operator_loc, .op),
        c.PM_MATCH_REQUIRED_NODE => try add(ctx, as(c.pm_match_required_node_t, node).operator_loc, .op),
        c.PM_ALTERNATION_PATTERN_NODE => try add(ctx, as(c.pm_alternation_pattern_node_t, node).operator_loc, .op),
        c.PM_CLASS_NODE => try add(ctx, as(c.pm_class_node_t, node).inheritance_operator_loc, .op),
        c.PM_SINGLETON_CLASS_NODE => try add(ctx, as(c.pm_singleton_class_node_t, node).operator_loc, .op),
        c.PM_DEF_NODE => try add(ctx, as(c.pm_def_node_t, node).equal_loc, .op),
        c.PM_IF_NODE => {
            const n = as(c.pm_if_node_t, node);
            if (n.if_keyword_loc.length != 0) return;
            try add(ctx, n.then_keyword_loc, .op);
            const sub = n.subsequent orelse return;
            if (sub.*.type == c.PM_ELSE_NODE) try add(ctx, @as(*const c.pm_else_node_t, @ptrCast(@alignCast(sub))).else_keyword_loc, .op);
        },
        else => inline for (writes) |w| {
            if (pm.type == w[0]) {
                const n: *const w[1] = @ptrCast(@alignCast(pm));
                try add(ctx, @field(n, w[2]), if (w[3]) .assign else .op);
            }
        },
    }
}

/// `&&` and `||`, not `and` and `or`, which are keywords.
fn symbolic(loc: c.pm_location_t) c.pm_location_t {
    if (loc.length != 2) return .{ .start = loc.start, .length = 0 };
    return loc;
}

fn isOperator(name: []const u8) bool {
    const names = [_][]const u8{ "+", "-", "*", "/", "%", "**", "==", "!=", "<", ">", "<=", ">=", "<=>", "===", "=~", "!~", "<<", ">>", "&", "|", "^" };
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn isComparison(text: []const u8) bool {
    const names = [_][]const u8{ "==", "!=", "<", ">", "<=", ">=", "<=>", "===", "=~", "!~" };
    for (names) |n| if (std.mem.eql(u8, n, text)) return true;
    return false;
}

fn apply(ctx: *Ctx, op: Op) !void {
    const tok = op.tok;
    if (tok.deleted) return;
    const n = tok.after() orelse return;
    if (n.kind == c.PM_TOKEN_COMMENT) return;
    if (op.kind == .tight) {
        spacing.noSpace(tok);
        if (!n.isLineEnd()) spacing.noSpace(n);
        return;
    }
    if (tok.hasFreeGap()) {
        if (tok.gap.len == 0) {
            tok.gap = " ";
        } else if (!std.mem.eql(u8, tok.gap, " ") and !alignedOperator(ctx, op)) {
            tok.gap = " ";
        }
    }
    if (n.isLineEnd()) return;
    if (n.gap.len > 0 and n.gap[0] == '\\') {
        n.gap = try std.mem.concat(ctx.t.arena, u8, &.{ " ", n.gap });
    } else if (n.hasFreeGap()) {
        if (n.gap.len == 0) {
            n.gap = " ";
        } else if (op.kind != .pair and !std.mem.eql(u8, n.gap, " ") and !alignedValue(ctx, n)) {
            n.gap = " ";
        }
    }
}

const Dir = enum { up, down };

fn step(l: usize, dir: Dir, count: usize) ?usize {
    return switch (dir) {
        .up => if (l == 0) null else l - 1,
        .down => if (l + 1 >= count) null else l + 1,
    };
}

/// The nearest line holding code.
fn codeLine(lines: *const Lines, from: usize, dir: Dir) ?usize {
    var l = from;
    while (step(l, dir, lines.count())) |next| {
        l = next;
        if (lines.kind(l) == .code) return l;
    }
    return null;
}

/// The nearest code line at the given indentation.
fn lineAtIndent(lines: *const Lines, from: usize, dir: Dir, indent: u32) ?usize {
    var l = from;
    while (step(l, dir, lines.count())) |next| {
        l = next;
        if (lines.kind(l) == .code and lines.indent(l) == indent) return l;
    }
    return null;
}

fn alignedOperator(ctx: *Ctx, op: Op) bool {
    if (op.kind == .assign) return alignedAssignment(ctx, op.tok);
    const lines = ctx.lines;
    const l = lines.lineOf(op.tok);
    for ([_]Dir{ .up, .down }) |dir| {
        if (codeLine(lines, l, dir)) |other| {
            if (operatorAt(lines, other, op.tok)) return true;
        }
    }
    for ([_]Dir{ .up, .down }) |dir| {
        if (lineAtIndent(lines, l, dir, lines.indent(l))) |other| {
            if (operatorAt(lines, other, op.tok)) return true;
        }
    }
    return false;
}

/// Whether line `l` has the same operator in the same column, or one ending
/// in `=` that ends where this one does.
fn operatorAt(lines: *const Lines, l: usize, tok: *const Token) bool {
    const col = lines.column(tok);
    const end = lines.endColumn(tok);
    for (lines.on(l)) |other| {
        if (lines.column(other) == col and std.mem.eql(u8, other.text, tok.text)) return true;
        if (other.text.len > 0 and other.text[other.text.len - 1] == '=' and lines.endColumn(other) == end and isOperatorToken(other)) return true;
    }
    return false;
}

fn isOperatorToken(tok: *const Token) bool {
    return switch (tok.kind) {
        c.PM_TOKEN_IDENTIFIER, c.PM_TOKEN_CONSTANT, c.PM_TOKEN_LABEL, c.PM_TOKEN_STRING_CONTENT, c.PM_TOKEN_METHOD_NAME => false,
        else => true,
    };
}

/// An assignment's padding stays when its `=` ends in the column the nearest
/// assignment above ends in, or the nearest below, or when none is below.
fn alignedAssignment(ctx: *Ctx, tok: *const Token) bool {
    const end = ctx.lines.endColumn(tok);
    if (nearestAssignment(ctx, tok, .up)) |other| {
        if (ctx.lines.endColumn(other) == end) return true;
    }
    const below = nearestAssignment(ctx, tok, .down) orelse return true;
    return ctx.lines.endColumn(below) == end;
}

fn nearestAssignment(ctx: *Ctx, tok: *const Token, dir: Dir) ?*Token {
    const lines = ctx.lines;
    const l0 = lines.lineOf(tok);
    const indent = lines.indent(l0);
    var l = l0;
    while (step(l, dir, lines.count())) |next| {
        l = next;
        switch (lines.kind(l)) {
            .blank => return null,
            .comment, .literal => continue,
            .code => {},
        }
        const ind = lines.indent(l);
        if (ind > indent) continue;
        if (ind < indent) return null;
        if (ctx.first_op[l]) |first| {
            if (isComparison(first.tok.text)) return null;
        }
        if (ctx.first_assign[l]) |a| return a;
    }
    return null;
}

/// Whether the value after an operator starts where something starts on a
/// neighbouring line.
pub fn alignedValue(ctx: *Ctx, tok: *const Token) bool {
    return alignedWithNeighbour(ctx.lines, tok);
}

pub fn alignedWithNeighbour(lines: *const Lines, tok: *const Token) bool {
    const l = lines.lineOf(tok);
    const col = lines.column(tok);
    for ([_]Dir{ .up, .down }) |dir| {
        const other = codeLine(lines, l, dir) orelse continue;
        for (lines.on(other)) |o| {
            if (lines.column(o) != col) continue;
            if (std.mem.eql(u8, o.text, tok.text)) return true;
            if (o.gap.len > 0 and o.gap[o.gap.len - 1] == ' ') return true;
        }
    }
    return false;
}
