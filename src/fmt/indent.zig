//! Indentation. Every line gets a shift: a placed line (a body statement, an
//! `end`, an `else`, a closing `)`) gets the one that puts it where it goes, and
//! the rest move with the node holding them, so a statement's continuation
//! lines keep their shape. Literal lines (heredoc bodies, later lines of
//! multi-line strings, `=begin`, `__END__` data) are never touched.

const std = @import("std");
const c = @import("prism_c");
const tree = @import("tree.zig");
const lines_ = @import("lines.zig");
const blanklines = @import("blanklines.zig");
const Rules = @import("rules.zig").Rules;
const Lines = lines_.Lines;
const Token = tree.Token;
const Tree = tree.Tree;
const Node = tree.Node;

const Ctx = struct {
    t: *Tree,
    rules: Rules,
    lines: *const Lines,
    /// Per line: the token that starts it now, the width of its indentation,
    /// and how far it moves.
    start: []?*Token,
    width: []i32,
    shift: []?i32,
    heredocs: std.ArrayList(struct { tok: *Token, col: i32 }) = .empty,

    fn lineOf(self: *const Ctx, tok: *const Token) usize {
        return self.lines.lineOf(tok);
    }

    /// Whether the token is the first on its line and the line is code.
    fn startsLine(self: *const Ctx, tok: *const Token) bool {
        const l = self.lineOf(tok);
        return self.start[l] == tok and self.lines.kind(l) == .code;
    }

    /// Its column in the source as it stands.
    fn col(self: *const Ctx, tok: *const Token) i32 {
        const l = self.lineOf(tok);
        const s = self.start[l] orelse return @intCast(self.lines.column(tok));
        if (s == tok) return self.width[l];
        if (tok.col < s.col) return @intCast(self.lines.column(tok));
        return self.width[l] + @as(i32, @intCast(tok.col - s.col));
    }

    /// Its column once its line has moved, `s` being the move when it hasn't
    /// been decided yet.
    fn newCol(self: *const Ctx, tok: *const Token, s: i32) i32 {
        return self.col(tok) + (self.shift[self.lineOf(tok)] orelse s);
    }

    /// The new indentation of the line holding `tok`.
    fn lineIndent(self: *const Ctx, tok: *const Token, s: i32) i32 {
        const l = self.lineOf(tok);
        return self.width[l] + (self.shift[l] orelse s);
    }

    /// Put a token that starts its line in column `target`.
    fn place(self: *Ctx, tok: ?*Token, target: i32) void {
        const x = tok orelse return;
        if (!self.startsLine(x)) return;
        const l = self.lineOf(x);
        if (self.shift[l] != null) return;
        self.shift[l] = target - self.width[l];
    }

    /// The move that puts `node` in column `target`, or `s` when it doesn't start
    /// its line.
    fn shiftFor(self: *const Ctx, node: *const Node, target: i32, s: i32) i32 {
        const f = firstLive(node) orelse return s;
        if (!self.startsLine(f)) return s;
        const l = self.lineOf(f);
        if (self.shift[l]) |already| return already;
        return target - self.width[l];
    }
};

fn as(comptime T: type, node: *const Node) *const T {
    return @ptrCast(@alignCast(node.pm.?));
}

fn firstLive(node: *const Node) ?*Token {
    return node.firstLive();
}

/// The separator before a `%w` element or `]` that starts a line: it holds the
/// line's indentation.
fn wordsBreak(tok: *const Token) ?*Token {
    const p = tok.previous() orelse return null;
    if (p.kind != c.PM_TOKEN_WORDS_SEP or std.mem.indexOfScalar(u8, p.text, '\n') == null) return null;
    return p;
}

pub fn run(t: *Tree, rules: Rules, lines: *const Lines) !void {
    const n = lines.count();
    var ctx: Ctx = .{
        .t = t,
        .rules = rules,
        .lines = lines,
        .start = try t.arena.alloc(?*Token, n),
        .width = try t.arena.alloc(i32, n),
        .shift = try t.arena.alloc(?i32, n),
    };
    @memset(ctx.start, null);
    @memset(ctx.width, 0);
    @memset(ctx.shift, null);
    var tok = t.head;
    while (tok) |x| : (tok = x.next) {
        if (x.deleted) continue;
        const words = wordsBreak(x);
        const at_start = x.startsLine() or std.mem.indexOfScalar(u8, x.gap, '\n') != null or words != null;
        if (!at_start) continue;
        if (x.isNewline()) continue;
        const l = lines.lineOf(x);
        if (ctx.start[l] != null) continue;
        ctx.start[l] = x;
        ctx.width[l] = @intCast(lines_.indentWidth(if (words) |w| w.text else x.gap));
    }
    try visit(&ctx, t.root, 0, null);
    if (rules.indent_comments) comments(&ctx);
    try apply(&ctx);
}

/// Each line takes the move of the node whose token starts it, unless a rule
/// placed it already.
fn claim(ctx: *Ctx, node: *const Node, s: i32) void {
    for (node.tokens.items) |tok| {
        if (tok.deleted) continue;
        const l = ctx.lineOf(tok);
        if (ctx.start[l] != tok) continue;
        if (ctx.shift[l] == null) ctx.shift[l] = s;
    }
}

fn visitChildren(ctx: *Ctx, node: *const Node, s: i32) error{OutOfMemory}!void {
    for (node.children.items) |child| try visit(ctx, child, s, null);
}

/// Visit `node`, placing its opening line at `target` (when it starts its
/// line) and shifting all of its lines by that move.
fn visitPlaced(ctx: *Ctx, node: *const Node, target: i32, s: i32) error{OutOfMemory}!void {
    try visit(ctx, node, ctx.shiftFor(node, target, s), null);
}

/// Visit a body: `stmts` (a statements or begin node) indented from `base`.
fn visitBody(ctx: *Ctx, node: ?*const Node, s: i32, base: ?i32) !void {
    const b = node orelse return;
    try visit(ctx, b, s, base);
}

fn childOf(node: *const Node, pm: ?*const anyopaque) ?*Node {
    return node.child(pm);
}

fn visit(ctx: *Ctx, node: *const Node, s: i32, base: ?i32) error{OutOfMemory}!void {
    if (node.pm == null and node.kind != c.PM_STATEMENTS_NODE) return visitDefault(ctx, node, s);
    const t = ctx.t;
    const r = ctx.rules;
    switch (node.kind) {
        c.PM_STATEMENTS_NODE => if (base) |b| {
            claim(ctx, node, s);
            return statements(ctx, node, s, b);
        } else if (node.parent != null and node.parent.?.kind == c.PM_PARENTHESES_NODE and r.indent_bodies) {
            // `(a\n b)`: statements line up with the first.
            claim(ctx, node, s);
            const f = firstLive(node) orelse return;
            return statements(ctx, node, s, ctx.newCol(f, s) - 2);
        } else if (node.parent != null and node.parent.?.kind == c.PM_PROGRAM_NODE and r.indent_bodies) {
            // Top-level statements line up with the first.
            claim(ctx, node, s);
            const f = firstLive(node) orelse return;
            return statements(ctx, node, s, if (r.initial_indentation) -2 else ctx.newCol(f, s) - 2);
        },
        c.PM_CLASS_NODE, c.PM_MODULE_NODE, c.PM_SINGLETON_CLASS_NODE => {
            const kw, const end, const body = switch (node.kind) {
                c.PM_CLASS_NODE => .{ as(c.pm_class_node_t, node).class_keyword_loc, as(c.pm_class_node_t, node).end_keyword_loc, as(c.pm_class_node_t, node).body },
                c.PM_MODULE_NODE => .{ as(c.pm_module_node_t, node).module_keyword_loc, as(c.pm_module_node_t, node).end_keyword_loc, as(c.pm_module_node_t, node).body },
                else => .{ as(c.pm_singleton_class_node_t, node).class_keyword_loc, as(c.pm_singleton_class_node_t, node).end_keyword_loc, as(c.pm_singleton_class_node_t, node).body },
            };
            const kcol = ctx.newCol(t.atLoc(kw).?, s);
            if (r.indent_end) ctx.place(t.atLoc(end), kcol);
            claim(ctx, node, s);
            for (node.children.items) |ch| {
                try visit(ctx, ch, s, if (ch.slot == body) kcol else null);
            }
            return;
        },
        c.PM_DEF_NODE => {
            const d = as(c.pm_def_node_t, node);
            if (r.fixed_continuations) {
                ctx.place(t.atLoc(d.rparen_loc), ctx.lineIndent(t.atLoc(d.def_keyword_loc).?, s));
            } else if (r.indent_parens) {
                var elems: std.ArrayList(*const Node) = .empty;
                if (childOf(node, d.parameters)) |ps| try elements(t.arena, ps, &elems);
                closingParen(ctx, t.atLoc(d.lparen_loc), t.atLoc(d.rparen_loc), elems.items, s);
            }
            if (d.end_keyword_loc.length == 0) return visitDefault(ctx, node, s);
            const start = ctx.lineIndent(t.atLoc(d.def_keyword_loc).?, s);
            const end = t.atLoc(d.end_keyword_loc);
            if (r.indent_def_block_end) ctx.place(end, start);
            claim(ctx, node, s);
            const b = if (end) |e| ctx.newCol(e, s) else start;
            for (node.children.items) |ch| {
                if (r.fixed_continuations and ch.slot == @as(?*const c.pm_node_t, @ptrCast(d.parameters))) {
                    try visitElements(ctx, ch, start + 2, s);
                    continue;
                }
                try visit(ctx, ch, s, if (ch.slot == d.body) b else null);
            }
            return;
        },
        c.PM_BLOCK_NODE, c.PM_LAMBDA_NODE => {
            const open_loc, const close_loc, const body = if (node.kind == c.PM_BLOCK_NODE)
                .{ as(c.pm_block_node_t, node).opening_loc, as(c.pm_block_node_t, node).closing_loc, as(c.pm_block_node_t, node).body }
            else
                .{ as(c.pm_lambda_node_t, node).opening_loc, as(c.pm_lambda_node_t, node).closing_loc, as(c.pm_lambda_node_t, node).body };
            const open = t.atLoc(open_loc) orelse return visitDefault(ctx, node, s);
            const close = t.atLoc(close_loc) orelse return visitDefault(ctx, node, s);
            var b: ?i32 = null;
            if (ctx.startsLine(close)) {
                const expr_tok = firstLive(expressionOf(ctx, node)) orelse open;
                const expr = ctx.newCol(expr_tok, s);
                const opens = ctx.lineIndent(open, s);
                const now = ctx.newCol(close, s);
                // A `.call do` line carries its block when it moves; mid-line,
                // `end` goes to the line's start.
                const chained = if (ctx.start[ctx.lineOf(open)]) |f| f.kind == c.PM_TOKEN_DOT or f.kind == c.PM_TOKEN_AMPERSAND_DOT else false;
                const target = if ((chained and ctx.col(close) == ctx.width[ctx.lineOf(open)]) or (ctx.lineOf(expr_tok) == ctx.lineOf(open) and now != expr))
                    opens
                else if (now == expr or now == opens) now else expr;
                if (r.indent_def_block_end) ctx.place(close, target);
                b = ctx.newCol(close, s);
            }
            claim(ctx, node, s);
            for (node.children.items) |ch| {
                try visit(ctx, ch, s, if (ch.slot == body) b else null);
            }
            return;
        },
        c.PM_IF_NODE, c.PM_UNLESS_NODE => return conditional(ctx, node, s),
        c.PM_SUPER_NODE, c.PM_YIELD_NODE => if (r.fixed_continuations) return alignedKeys(ctx, node, s),
        c.PM_ELSE_NODE => {
            const kw = t.atLoc(as(c.pm_else_node_t, node).else_keyword_loc) orelse return visitDefault(ctx, node, s);
            if (!std.mem.eql(u8, kw.text, "else")) return visitDefault(ctx, node, s);
            claim(ctx, node, s);
            const st = as(c.pm_else_node_t, node).statements;
            for (node.children.items) |ch| {
                try visit(ctx, ch, s, if (ch.slot == @as(?*const c.pm_node_t, @ptrCast(st))) ctx.newCol(kw, s) else null);
            }
            return;
        },
        c.PM_WHILE_NODE, c.PM_UNTIL_NODE, c.PM_FOR_NODE => {
            const kw_loc, const end_loc, const st = switch (node.kind) {
                c.PM_WHILE_NODE => .{ as(c.pm_while_node_t, node).while_keyword_loc, as(c.pm_while_node_t, node).end_keyword_loc, as(c.pm_while_node_t, node).statements },
                c.PM_UNTIL_NODE => .{ as(c.pm_until_node_t, node).until_keyword_loc, as(c.pm_until_node_t, node).end_keyword_loc, as(c.pm_until_node_t, node).statements },
                else => .{ as(c.pm_for_node_t, node).for_keyword_loc, as(c.pm_for_node_t, node).end_keyword_loc, as(c.pm_for_node_t, node).statements },
            };
            const end = t.atLoc(end_loc) orelse return visitDefault(ctx, node, s);
            if (end_loc.start < kw_loc.start) return visitDefault(ctx, node, s); // begin … end while x
            const b = endTarget(ctx, node, t.atLoc(kw_loc).?, end, s);
            claim(ctx, node, s);
            for (node.children.items) |ch| {
                try visit(ctx, ch, s, if (ch.slot == @as(?*const c.pm_node_t, @ptrCast(st))) b else null);
            }
            return;
        },
        c.PM_CASE_NODE, c.PM_CASE_MATCH_NODE => return caseNode(ctx, node, s),
        c.PM_WHEN_NODE, c.PM_IN_NODE => {
            const kw_loc, const st = if (node.kind == c.PM_WHEN_NODE)
                .{ as(c.pm_when_node_t, node).when_keyword_loc, as(c.pm_when_node_t, node).statements }
            else
                .{ as(c.pm_in_node_t, node).in_keyword_loc, as(c.pm_in_node_t, node).statements };
            const kw = t.atLoc(kw_loc).?;
            claim(ctx, node, s);
            for (node.children.items) |ch| {
                try visit(ctx, ch, s, if (ch.slot == @as(?*const c.pm_node_t, @ptrCast(st))) ctx.newCol(kw, s) else null);
            }
            return;
        },
        c.PM_BEGIN_NODE => {
            const n = as(c.pm_begin_node_t, node);
            var b = base;
            if (n.begin_keyword_loc.length != 0) {
                if (t.atLoc(n.end_keyword_loc)) |e| {
                    b = if (ctx.startsLine(e)) ctx.newCol(e, s) else ctx.newCol(t.atLoc(n.begin_keyword_loc).?, s);
                }
            }
            if (r.rescue_alignment) return alignedRescue(ctx, node, s, base);
            // In a `begin`, `rescue` and `ensure` move with the body before
            // them, `else` lines up with `begin`, and nothing moves the `end`.
            var clauses = s;
            if (n.begin_keyword_loc.length != 0) {
                if (t.atLoc(n.end_keyword_loc)) |e| ctx.place(e, ctx.newCol(e, s));
            }
            if (n.begin_keyword_loc.length != 0 and r.indent_bodies and b != null) {
                if (childOf(node, n.statements)) |st| {
                    if (st.children.items.len > 0) clauses = ctx.shiftFor(st.children.items[0], b.? + 2, s);
                }
                if (r.indent_else) {
                    if (n.else_clause) |ec| ctx.place(t.atLoc(ec.*.else_keyword_loc), ctx.newCol(t.atLoc(n.begin_keyword_loc).?, s));
                }
            }
            claim(ctx, node, s);
            for (node.children.items) |ch| {
                if (ch.slot == @as(?*const c.pm_node_t, @ptrCast(n.statements))) {
                    try visit(ctx, ch, s, b);
                } else if (ch.kind == c.PM_RESCUE_NODE or ch.kind == c.PM_ENSURE_NODE) {
                    try visit(ctx, ch, clauses, null);
                } else {
                    try visit(ctx, ch, s, null);
                }
            }
            return;
        },
        c.PM_RESCUE_NODE => {
            const n = as(c.pm_rescue_node_t, node);
            const kw = t.atLoc(n.keyword_loc).?;
            claim(ctx, node, s);
            const exceptions = if (n.exceptions.size == 0) &[_]*c.pm_node_t{} else n.exceptions.nodes[0..n.exceptions.size];
            for (node.children.items) |ch| {
                // `rescue A,` / `B`: two in from `rescue`.
                const exception = for (exceptions) |e| {
                    if (ch.slot == @as(?*const c.pm_node_t, @ptrCast(e)) or ch.pm == @as(?*const c.pm_node_t, @ptrCast(e))) break true;
                } else false;
                if (r.fixed_continuations and exception) {
                    try visitPlaced(ctx, ch, ctx.newCol(kw, s) + 2, s);
                    continue;
                }
                try visit(ctx, ch, s, if (ch.slot == @as(?*const c.pm_node_t, @ptrCast(n.statements))) ctx.newCol(kw, s) else null);
            }
            return;
        },
        c.PM_ENSURE_NODE => {
            const n = as(c.pm_ensure_node_t, node);
            const kw = t.atLoc(n.ensure_keyword_loc).?;
            claim(ctx, node, s);
            for (node.children.items) |ch| {
                try visit(ctx, ch, s, if (ch.slot == @as(?*const c.pm_node_t, @ptrCast(n.statements))) ctx.newCol(kw, s) else null);
            }
            return;
        },
        c.PM_CALL_NODE => if (r.fixed_continuations) {
            return continuedCall(ctx, node, s);
        } else if (r.indent_parens) {
            const n = as(c.pm_call_node_t, node);
            if (n.opening_loc.length != 0 and std.mem.eql(u8, prismText(t, n.opening_loc), "(")) {
                var elems: std.ArrayList(*const Node) = .empty;
                if (childOf(node, n.arguments)) |args| try elements(t.arena, args, &elems);
                closingParen(ctx, t.atLoc(n.opening_loc), t.atLoc(n.closing_loc), elems.items, s);
            }
        },
        c.PM_ARRAY_NODE, c.PM_HASH_NODE => if (r.fixed_continuations) return continuedList(ctx, node, s),
        c.PM_AND_NODE, c.PM_OR_NODE => if (r.fixed_continuations) return continuedOperation(ctx, node, s),
        c.PM_STRING_NODE, c.PM_INTERPOLATED_STRING_NODE, c.PM_X_STRING_NODE, c.PM_INTERPOLATED_X_STRING_NODE => if (r.indent_heredoc and node.body_end != 0) {
            const open = node.first orelse return visitDefault(ctx, node, s);
            if (std.mem.startsWith(u8, open.text, "<<~") or std.mem.startsWith(u8, open.text, "<<-")) {
                if (lastHeredocEnd(node)) |e| try ctx.heredocs.append(t.arena, .{ .tok = e, .col = ctx.lineIndent(open, s) });
            }
        },
        else => if (r.fixed_continuations and isWrite(node.kind)) return continuedWrite(ctx, node, s),
    }
    return visitDefault(ctx, node, s);
}

/// Each element that starts a line in column `target`; a keyword hash's pairs
/// count as elements.
fn visitElements(ctx: *Ctx, list: *const Node, target: i32, s: i32) !void {
    claim(ctx, list, s);
    // With `&block` after it, a keyword hash is one argument, left as it is.
    const block_pass = if (list.parent) |p| p.kind == c.PM_CALL_NODE and if (as(c.pm_call_node_t, p).block) |b| b.*.type == c.PM_BLOCK_ARGUMENT_NODE else false else false;
    for (list.children.items) |ch| {
        if (ch.kind == c.PM_KEYWORD_HASH_NODE and !block_pass) {
            claim(ctx, ch, s);
            for (ch.children.items) |pair| try visitPlaced(ctx, pair, target, s);
        } else {
            try visitPlaced(ctx, ch, target, s);
        }
    }
}

/// A call's arguments two in from the line it opens on, a chained call's dot
/// two in from the line the chain starts on, and an operand two in from the
/// line the operation starts on.
fn continuedCall(ctx: *Ctx, node: *const Node, s: i32) !void {
    const t = ctx.t;
    const n = as(c.pm_call_node_t, node);
    const start = node.firstLive() orelse return visitDefault(ctx, node, s);
    if (t.atLoc(n.call_operator_loc)) |dot| ctx.place(dot, ctx.lineIndent(start, s) + 2);
    if (isOperation(node)) {
        claim(ctx, node, s);
        const lhs = node.children.items[0];
        try visit(ctx, lhs, s, null);
        const rhs = node.children.items[1];
        claim(ctx, rhs, s);
        const target = operandIndent(ctx, node, start, s);
        for (rhs.children.items) |arg| {
            if (target) |tg| try visitPlaced(ctx, arg, tg, s) else try visit(ctx, arg, s, null);
        }
        return;
    }
    // Where the arguments open: the `(`, or the method name.
    const opener = t.atLoc(n.opening_loc) orelse t.atLoc(n.message_loc) orelse start;
    const base = ctx.lineIndent(opener, s);
    if (t.atLoc(n.closing_loc)) |close| {
        if (std.mem.eql(u8, close.text, ")")) ctx.place(close, base);
    }
    claim(ctx, node, s);
    for (node.children.items) |ch| {
        if (ch.slot == @as(?*const c.pm_node_t, @ptrCast(n.arguments))) {
            try visitElements(ctx, ch, base + 2, s);
        } else {
            try visit(ctx, ch, s, null);
        }
    }
}

fn isOperation(node: *const Node) bool {
    const n = as(c.pm_call_node_t, node);
    if (n.receiver == null or n.call_operator_loc.length != 0 or n.opening_loc.length != 0) return false;
    const args = n.arguments orelse return false;
    if (args.*.arguments.size != 1 or node.children.items.len != 2) return false;
    const name = node.value;
    return name.len > 0 and !std.ascii.isAlphabetic(name[0]) and name[0] != '_' and name[0] != '[' and name[0] != '!';
}

/// How far in an operand that starts a line goes: two, or four in a
/// condition or a `return`'s value, which the keyword's own line would
/// otherwise hide.
fn operandIndent(ctx: *const Ctx, node: *const Node, start: *const Token, s: i32) ?i32 {
    var top = node;
    while (top.parent) |p| : (top = p) {
        switch (p.kind) {
            c.PM_AND_NODE, c.PM_OR_NODE => continue,
            c.PM_CALL_NODE => if (isOperation(p)) continue,
            c.PM_ARGUMENTS_NODE => if (p.parent) |pp| if (pp.kind == c.PM_CALL_NODE and isOperation(pp)) continue,
            else => {},
        }
        break;
    }
    // `[a +\n b]`: an array element's operator operands line up; `||`
    // and `&&` still go two in.
    if (top.parent) |p| if (p.kind == c.PM_ARRAY_NODE and top.kind == c.PM_CALL_NODE) return null;
    // RuboCop leaves operations in parentheses alone, a call's too.
    if (top.parent) |p| if (p.kind == c.PM_STATEMENTS_NODE) if (p.parent) |pp| if (pp.kind == c.PM_PARENTHESES_NODE) return null;
    if (top.parent) |p| if (p.kind == c.PM_ARGUMENTS_NODE) if (p.parent) |pp| if (pp.kind == c.PM_CALL_NODE and as(c.pm_call_node_t, pp).opening_loc.length != 0 and std.mem.eql(u8, ctx.t.src[as(c.pm_call_node_t, pp).opening_loc.start..][0..1], "(")) return null;
    // In a keyword's condition, four; a modifier's is on the body's line.
    var cond = top;
    while (cond.parent) |p| : (cond = p) if (!isWrite(p.kind)) break;
    const keyword_cond = if (cond.parent) |p| switch (p.kind) {
        c.PM_IF_NODE, c.PM_UNLESS_NODE, c.PM_WHILE_NODE, c.PM_UNTIL_NODE => p.children.items.len > 0 and p.children.items[0] == cond and keywordFirst(p),
        else => false,
    } else false;
    if (keyword_cond) return ctx.lineIndent(start, s) + 4;
    const by: i32 = if (top.parent) |p| switch (p.kind) {
        c.PM_IF_NODE, c.PM_UNLESS_NODE, c.PM_WHILE_NODE, c.PM_UNTIL_NODE => 2,
        c.PM_ARGUMENTS_NODE => if (p.parent) |pp| switch (pp.kind) {
            c.PM_RETURN_NODE, c.PM_NEXT_NODE, c.PM_BREAK_NODE => 4,
            else => 2,
        } else 2,
        else => 2,
    } else 2;
    // An assigned operation indents from the assignment's line.
    var from = start;
    if (top.parent) |p| if (isWrite(p.kind)) if (p.firstLive()) |f| {
        from = f;
    };
    // `a[k] = …` and `a.b = …` too.
    if (top.parent) |p| if (p.kind == c.PM_ARGUMENTS_NODE) if (p.parent) |w| if (w.kind == c.PM_CALL_NODE and as(c.pm_call_node_t, w).equal_loc.length != 0) if (w.firstLive()) |f| {
        from = f;
    };
    return ctx.lineIndent(from, s) + by;
}

/// Whether a conditional starts with its keyword, not its body.
fn keywordFirst(node: *const Node) bool {
    const f = node.firstLive() orelse return false;
    return switch (f.kind) {
        c.PM_TOKEN_KEYWORD_IF, c.PM_TOKEN_KEYWORD_UNLESS, c.PM_TOKEN_KEYWORD_WHILE, c.PM_TOKEN_KEYWORD_UNTIL, c.PM_TOKEN_KEYWORD_ELSIF => true,
        else => false,
    };
}

fn continuedOperation(ctx: *Ctx, node: *const Node, s: i32) !void {
    const start = node.firstLive() orelse return visitDefault(ctx, node, s);
    claim(ctx, node, s);
    if (node.children.items.len != 2) return visitChildren(ctx, node, s);
    try visit(ctx, node.children.items[0], s, null);
    if (operandIndent(ctx, node, start, s)) |tg| {
        try visitPlaced(ctx, node.children.items[1], tg, s);
    } else {
        try visit(ctx, node.children.items[1], s, null);
    }
}

/// Array elements two in from the `[` line; hash keys two in when the first
/// starts a line, and the rest under the first.
fn continuedList(ctx: *Ctx, node: *const Node, s: i32) !void {
    const open = node.firstLive() orelse return visitDefault(ctx, node, s);
    const percent = node.kind == c.PM_ARRAY_NODE and open.text.len > 2 and open.text[0] == '%';
    if (!std.mem.eql(u8, open.text, "[") and !open.isOpenBrace() and !percent) return visitDefault(ctx, node, s);
    const base = ctx.lineIndent(open, s) + 2;
    if (node.lastLive()) |close| ctx.place(close, base - 2);
    if (node.kind == c.PM_ARRAY_NODE) return visitElements(ctx, node, base, s);
    claim(ctx, node, s);
    const items = node.children.items;
    if (items.len == 0) return;
    try visitPlaced(ctx, items[0], base, s);
    const key = items[0].firstLive() orelse return visitChildren(ctx, node, s);
    // A hash argument opening mid-line with its first key on the `{` line
    // keeps the rest where they are.
    const argument = !ctx.startsLine(open) and if (node.parent) |p| p.kind == c.PM_ARGUMENTS_NODE else false;
    if (argument and !ctx.startsLine(key)) {
        for (items[1..]) |ch| try visit(ctx, ch, s, null);
        return;
    }
    const col = ctx.newCol(key, s);
    for (items[1..]) |ch| try visitPlaced(ctx, ch, col, s);
}

/// `yield a: 1,\n b: 2` and `super(…)`: keys under the first.
fn alignedKeys(ctx: *Ctx, node: *const Node, s: i32) !void {
    claim(ctx, node, s);
    for (node.children.items) |ch| {
        if (ch.kind != c.PM_ARGUMENTS_NODE) {
            try visit(ctx, ch, s, null);
            continue;
        }
        claim(ctx, ch, s);
        for (ch.children.items) |arg| {
            if (arg.kind != c.PM_KEYWORD_HASH_NODE or arg.children.items.len < 2) {
                try visit(ctx, arg, s, null);
                continue;
            }
            claim(ctx, arg, s);
            const key = arg.children.items[0].firstLive() orelse continue;
            try visit(ctx, arg.children.items[0], s, null);
            const col = ctx.newCol(key, s);
            for (arg.children.items[1..]) |pair| try visitPlaced(ctx, pair, col, s);
        }
    }
}

/// A value on the line after its `=`, two in.
fn continuedWrite(ctx: *Ctx, node: *const Node, s: i32) !void {
    const start = node.firstLive() orelse return visitDefault(ctx, node, s);
    claim(ctx, node, s);
    const items = node.children.items;
    if (items.len == 0) return;
    for (items[0 .. items.len - 1]) |ch| try visit(ctx, ch, s, null);
    try visitPlaced(ctx, items[items.len - 1], ctx.lineIndent(start, s) + 2, s);
}

/// Standard's `begin`: `rescue`, `ensure`, `else` and `end` under the start of
/// the line `begin` is on; a `def` or block body's clauses under its `end`.
fn alignedRescue(ctx: *Ctx, node: *const Node, s: i32, base: ?i32) !void {
    const t = ctx.t;
    const n = as(c.pm_begin_node_t, node);
    const target: ?i32 = if (t.atLoc(n.begin_keyword_loc)) |kw| ctx.lineIndent(kw, s) else base;
    if (target) |col| {
        if (n.begin_keyword_loc.length != 0) ctx.place(t.atLoc(n.end_keyword_loc), col);
        var resc: ?*const c.pm_rescue_node_t = n.rescue_clause;
        while (resc) |rc| : (resc = rc.subsequent) ctx.place(t.atLoc(rc.keyword_loc), col);
        if (n.else_clause) |ec| ctx.place(t.atLoc(ec.*.else_keyword_loc), col);
        if (n.ensure_clause) |en| ctx.place(t.atLoc(en.*.ensure_keyword_loc), col);
    }
    claim(ctx, node, s);
    for (node.children.items) |ch| {
        try visit(ctx, ch, s, if (ch.slot == @as(?*const c.pm_node_t, @ptrCast(n.statements))) target else null);
    }
}

fn visitDefault(ctx: *Ctx, node: *const Node, s: i32) !void {
    claim(ctx, node, s);
    try visitChildren(ctx, node, s);
}

fn prismText(t: *const Tree, loc: c.pm_location_t) []const u8 {
    return t.src[loc.start..][0..loc.length];
}

fn lastHeredocEnd(node: *const Node) ?*Token {
    for (node.tokens.items) |tok| {
        if (tok.kind == c.PM_TOKEN_HEREDOC_END) return tok;
    }
    return null;
}

/// The arguments or parameters of a call or def, a keyword hash's pairs
/// standing for it.
fn elements(arena: std.mem.Allocator, node: *const Node, out: *std.ArrayList(*const Node)) !void {
    for (node.children.items) |ch| {
        if (ch.kind == c.PM_KEYWORD_HASH_NODE) {
            for (ch.children.items) |pair| try out.append(arena, pair);
        } else {
            try out.append(arena, ch);
        }
    }
}

/// A `)` that starts its line.
fn closingParen(ctx: *Ctx, open_: ?*Token, close_: ?*Token, elems: []const *const Node, s: i32) void {
    const open = open_ orelse return;
    const close = close_ orelse return;
    if (!ctx.startsLine(close) or elems.len == 0) return;
    const first = firstLive(elems[0]) orelse return;
    if (ctx.lineOf(first) > ctx.lineOf(open)) {
        ctx.place(close, ctx.lineIndent(first, s) - 2);
        return;
    }
    const c0 = ctx.newCol(first, s);
    var same = true;
    for (elems[1..]) |e| {
        const f = firstLive(e) orelse continue;
        if (ctx.newCol(f, s) != c0) same = false;
    }
    if (same) ctx.place(close, ctx.newCol(open, s)) else ctx.place(close, ctx.lineIndent(first, s));
}

/// The expression a block is part of, what its `end` lines up with: up from
/// its call through what holds it on the same line.
fn expressionOf(ctx: *const Ctx, block: *const Node) *const Node {
    var n = if (block.kind == c.PM_BLOCK_NODE) block.parent orelse block else block;
    while (n.parent) |p| : (n = p) {
        switch (p.kind) {
            c.PM_CALL_NODE, c.PM_ARGUMENTS_NODE, c.PM_ASSOC_NODE, c.PM_KEYWORD_HASH_NODE, c.PM_HASH_NODE, c.PM_ARRAY_NODE, c.PM_OR_NODE, c.PM_AND_NODE, c.PM_SPLAT_NODE => {},
            else => if (!isWrite(p.kind)) return n,
        }
        const a = firstLive(p) orelse return n;
        const b = firstLive(n) orelse return n;
        if (ctx.lineOf(a) != ctx.lineOf(b)) return n;
    }
    return n;
}

/// Where an `if`/`while`/`case` `end` goes: under the keyword, or under the
/// start of the assignment or call it's the value of on the same line. Returns
/// the column bodies are measured from.
fn endTarget(ctx: *Ctx, node: *const Node, kw: *Token, end: *Token, s: i32) i32 {
    const kcol = ctx.newCol(kw, s);
    var target = kcol;
    if (anchorOf(node)) |a| {
        if (ctx.lineOf(a) == ctx.lineOf(kw) and (ctx.newCol(end, s) != kcol or ctx.rules.end_at_variable)) target = ctx.newCol(a, s);
    }
    if (!ctx.startsLine(end)) return kcol;
    if (ctx.rules.indent_end) ctx.place(end, target);
    return ctx.newCol(end, s);
}

fn isWrite(kind: c.pm_node_type_t) bool {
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
        => true,
        else => false,
    };
}

/// The first token of the assignment, or of the call taking it as its last
/// argument, that `node` is the value of, through a call chain.
fn anchorOf(node: *const Node) ?*Token {
    var n = node;
    while (n.parent) |p| {
        if (p.kind == c.PM_CALL_NODE and p.children.items.len > 0 and p.children.items[0] == n and as(c.pm_call_node_t, p).receiver != null) {
            n = p;
            continue;
        }
        break;
    }
    const p = n.parent orelse return null;
    if (isWrite(p.kind)) return firstLive(p);
    if (p.kind == c.PM_CALL_NODE and as(c.pm_call_node_t, p).equal_loc.length != 0) return firstLive(p);
    if (p.kind == c.PM_ARGUMENTS_NODE) {
        if (p.children.items[p.children.items.len - 1] != n) return null;
        const call = p.parent orelse return null;
        if (call.kind != c.PM_CALL_NODE) return null;
        return firstLive(call);
    }
    return null;
}

fn conditional(ctx: *Ctx, node: *const Node, s: i32) !void {
    const t = ctx.t;
    const kw_loc, const end_loc, const st, const sub = if (node.kind == c.PM_IF_NODE)
        .{ as(c.pm_if_node_t, node).if_keyword_loc, as(c.pm_if_node_t, node).end_keyword_loc, as(c.pm_if_node_t, node).statements, as(c.pm_if_node_t, node).subsequent }
    else
        .{ as(c.pm_unless_node_t, node).unless_keyword_loc, as(c.pm_unless_node_t, node).end_keyword_loc, as(c.pm_unless_node_t, node).statements, @as(?*c.pm_node_t, @ptrCast(as(c.pm_unless_node_t, node).else_clause)) };
    const kw = t.atLoc(kw_loc) orelse return visitDefault(ctx, node, s);
    // Modifier forms and ternaries have no `end` of their own.
    if (end_loc.length == 0 or end_loc.start < kw_loc.start) return visitDefault(ctx, node, s);
    var b: i32 = undefined;
    if (std.mem.eql(u8, kw.text, "elsif")) {
        b = ctx.newCol(kw, s);
    } else {
        const end = t.atLoc(end_loc).?;
        b = endTarget(ctx, node, kw, end, s);
        // `else` and `elsif` line up with the `end`.
        if (ctx.rules.indent_else) {
            var next = sub;
            while (next) |x| {
                if (x.*.type == c.PM_IF_NODE) {
                    const e: *const c.pm_if_node_t = @ptrCast(@alignCast(x));
                    ctx.place(t.atLoc(e.if_keyword_loc), b);
                    next = e.subsequent;
                } else {
                    const e: *const c.pm_else_node_t = @ptrCast(@alignCast(x));
                    ctx.place(t.atLoc(e.else_keyword_loc), b);
                    next = null;
                }
            }
        }
    }
    claim(ctx, node, s);
    for (node.children.items) |ch| {
        try visit(ctx, ch, s, if (ch.slot == @as(?*const c.pm_node_t, @ptrCast(st))) b else null);
    }
}

fn caseNode(ctx: *Ctx, node: *const Node, s: i32) !void {
    const t = ctx.t;
    const kw_loc, const end_loc, const conds, const else_ = if (node.kind == c.PM_CASE_NODE)
        .{ as(c.pm_case_node_t, node).case_keyword_loc, as(c.pm_case_node_t, node).end_keyword_loc, as(c.pm_case_node_t, node).conditions, as(c.pm_case_node_t, node).else_clause }
    else
        .{ as(c.pm_case_match_node_t, node).case_keyword_loc, as(c.pm_case_match_node_t, node).end_keyword_loc, as(c.pm_case_match_node_t, node).conditions, as(c.pm_case_match_node_t, node).else_clause };
    const kw = t.atLoc(kw_loc).?;
    const end = t.atLoc(end_loc) orelse return visitDefault(ctx, node, s);
    const b = endTarget(ctx, node, kw, end, s);
    var last_when: ?*Token = null;
    for (conds.nodes[0..conds.size]) |w| {
        const loc = if (w.*.type == c.PM_WHEN_NODE) @as(*const c.pm_when_node_t, @ptrCast(@alignCast(w))).when_keyword_loc else @as(*const c.pm_in_node_t, @ptrCast(@alignCast(w))).in_keyword_loc;
        const tok = t.atLoc(loc) orelse continue;
        if (ctx.rules.indent_when) ctx.place(tok, b);
        last_when = tok;
    }
    if (else_) |e| {
        if (ctx.rules.indent_else) {
            if (last_when) |lw| ctx.place(t.atLoc(e.*.else_keyword_loc), ctx.newCol(lw, s));
        }
    }
    claim(ctx, node, s);
    try visitChildren(ctx, node, s);
}

/// A body's statements: the first at `base` + 2, the rest lined up with it.
/// Access modifiers split class and block bodies into sections; after
/// `private` and `protected` a section is indented under the modifier.
fn statements(ctx: *Ctx, node: *const Node, s: i32, base: i32) !void {
    const owner = node.parent;
    const sections = ctx.rules.modifier_sections and if (owner) |o| switch (o.kind) {
        c.PM_CLASS_NODE, c.PM_MODULE_NODE, c.PM_SINGLETON_CLASS_NODE, c.PM_BLOCK_NODE => true,
        else => false,
    } else false;
    const in_if = ctx.rules.modifier_sections and if (owner) |o| switch (o.kind) {
        c.PM_IF_NODE, c.PM_UNLESS_NODE, c.PM_ELSE_NODE => true,
        else => false,
    } else false;
    var target: ?i32 = if (ctx.rules.indent_bodies) base + 2 else null;
    const deeper = if (!sections and !in_if) modifierLead(ctx, node) else 0;
    var first = true;
    for (node.children.items) |ch| {
        const f = firstLive(ch);
        if (f == null or !ctx.startsLine(f.?)) {
            try visit(ctx, ch, s, null);
            // `when a then b` / `c`, `if a then b` / `c`: `c` under `b`.
            if (first and f != null and target != null and owner != null and (owner.?.kind == c.PM_WHEN_NODE or owner.?.kind == c.PM_IF_NODE or owner.?.kind == c.PM_UNLESS_NODE)) {
                target = ctx.newCol(f.?, s);
                first = false;
            }
            continue;
        }
        if (deeper > 0) if (target) |tg| {
            const bare = ch.kind == c.PM_CALL_NODE and blanklines.isModifier(ch);
            try visitPlaced(ctx, ch, if (bare) tg else tg + deeper, s);
            continue;
        };
        const modifier = (sections or in_if) and ch.kind == c.PM_CALL_NODE and blanklines.isModifier(ch) and f.?.lineEnd() == f.?.after();
        if (modifier) {
            if (first and target != null) {
                try visit(ctx, ch, ctx.shiftFor(ch, target.?, s), null);
            } else {
                try visit(ctx, ch, s, null);
            }
            first = false;
            const mcol = ctx.newCol(f.?, s);
            // `module_function` sections stay at the modifier.
            const by: i32 = if (std.mem.eql(u8, ch.value, "module_function")) 0 else 2;
            target = if (!ctx.rules.indent_bodies or in_if) null else mcol + by;
            continue;
        }
        first = false;
        if (target) |tg| {
            try visitPlaced(ctx, ch, tg, s);
        } else {
            try visit(ctx, ch, s, null);
            // An unplaced section lines up with its first member.
            if (ctx.rules.indent_bodies) target = ctx.newCol(f.?, s);
        }
    }
}

/// How far a block body that opens with `private` has the rest indented past
/// it, all at one column; RuboCop leaves such a body as it is.
fn modifierLead(ctx: *Ctx, node: *const Node) i32 {
    // Only in `Class.new do`, `Module.new {` and the like; elsewhere it
    // gets lined up.
    const owner = node.parent orelse return 0;
    if (owner.kind != c.PM_BLOCK_NODE) return 0;
    const call = owner.parent orelse return 0;
    if (call.kind != c.PM_CALL_NODE or !std.mem.eql(u8, call.value, "new")) return 0;
    const recv = call.child(as(c.pm_call_node_t, call).receiver) orelse return 0;
    if (recv.kind != c.PM_CONSTANT_READ_NODE) return 0;
    if (!std.mem.eql(u8, recv.value, "Class") and !std.mem.eql(u8, recv.value, "Module") and !std.mem.eql(u8, recv.value, "Struct")) return 0;
    const items = node.children.items;
    if (items.len < 2) return 0;
    if (items[0].kind != c.PM_CALL_NODE or !blanklines.isModifier(items[0])) return 0;
    const m = firstLive(items[0]) orelse return 0;
    var col: ?u32 = null;
    for (items[1..]) |ch| {
        if (ch.kind == c.PM_CALL_NODE and blanklines.isModifier(ch)) {
            const x = firstLive(ch) orelse return 0;
            if (x.col != m.col) return 0;
            continue;
        }
        const f = firstLive(ch) orelse return 0;
        if (!ctx.startsLine(f)) return 0;
        if (col) |cc| if (cc != f.col) return 0;
        col = f.col;
    }
    const cc = col orelse return 0;
    return if (cc > m.col) @intCast(cc - m.col) else 0;
}

fn shiftAfterNewlines(arena: std.mem.Allocator, text: []const u8, sh: i32) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        try out.append(arena, text[i]);
        if (text[i] != '\n' or i + 1 >= text.len or text[i + 1] == '\n') continue;
        if (sh > 0) {
            try out.appendNTimes(arena, ' ', @intCast(sh));
        } else {
            var n: i32 = 0;
            while (n < -sh and i + 1 < text.len and text[i + 1] == ' ') : (n += 1) i += 1;
        }
    }
    return out.items;
}

fn isCloser(tok: *const Token) bool {
    return switch (tok.kind) {
        c.PM_TOKEN_KEYWORD_END, c.PM_TOKEN_PARENTHESIS_RIGHT, c.PM_TOKEN_BRACE_RIGHT, c.PM_TOKEN_BRACKET_RIGHT => true,
        else => false,
    };
}

fn isClause(tok: *const Token) bool {
    return switch (tok.kind) {
        c.PM_TOKEN_KEYWORD_ELSE, c.PM_TOKEN_KEYWORD_ELSIF, c.PM_TOKEN_KEYWORD_WHEN, c.PM_TOKEN_KEYWORD_IN, c.PM_TOKEN_KEYWORD_RESCUE, c.PM_TOKEN_KEYWORD_ENSURE => true,
        else => false,
    };
}

/// Own-line comments line up with the code after them.
fn comments(ctx: *Ctx) void {
    const lines = ctx.lines;
    for (0..lines.count()) |l| {
        if (lines.kind(l) != .comment) continue;
        const tok = ctx.start[l] orelse continue;
        if (tok.kind != c.PM_TOKEN_COMMENT) continue;
        var next = l + 1;
        while (next < lines.count() and (lines.kind(next) == .blank or lines.kind(next) == .comment)) next += 1;
        // The file's last lines: at the left edge.
        if (next >= lines.count()) {
            ctx.shift[l] = -ctx.width[l];
            continue;
        }
        if (lines.kind(next) != .code) continue;
        const code = ctx.start[next] orelse continue;
        const now = ctx.width[l] + (ctx.shift[l] orelse 0);
        var target = ctx.width[next] + (ctx.shift[next] orelse 0);
        if (isCloser(code)) target += 2;
        if (isClause(code) and (now == target or now == target + 2)) continue;
        ctx.shift[l] = target - ctx.width[l];
    }
}

fn apply(ctx: *Ctx) !void {
    const arena = ctx.t.arena;
    for (0..ctx.lines.count()) |l| {
        const kind = ctx.lines.kind(l);
        if (kind != .code and kind != .comment) continue;
        const tok = ctx.start[l] orelse continue;
        // `=begin` must stay at the left edge.
        if (tok.kind == c.PM_TOKEN_EMBDOC_BEGIN or tok.kind == c.PM_TOKEN_EMBDOC_LINE or tok.kind == c.PM_TOKEN_EMBDOC_END) continue;
        const sh = ctx.shift[l] orelse 0;
        const holder = if (wordsBreak(tok)) |sep| sep.text else tok.gap;
        const tabs = ctx.rules.tabs and std.mem.indexOfScalar(u8, lines_.indentation(holder), '\t') != null;
        if (sh == 0 and !tabs) continue;
        const w: usize = @intCast(@max(0, ctx.width[l] + sh));
        const spaces = try arena.alloc(u8, w);
        @memset(spaces, ' ');
        if (wordsBreak(tok)) |sep| {
            sep.text = try std.mem.concat(arena, u8, &.{ sep.text[0 .. sep.text.len - lines_.indentation(sep.text).len], spaces });
            continue;
        }
        const keep = tok.gap[0 .. tok.gap.len - lines_.indentation(tok.gap).len];
        tok.gap = try std.mem.concat(arena, u8, &.{ keep, spaces });
    }
    // Lines a rule split off a source line move with it.
    var tok = ctx.t.head;
    while (tok) |x| : (tok = x.next) {
        if (x.deleted or !x.startsLine()) continue;
        if (x.isNewline()) continue;
        const l = ctx.lineOf(x);
        if (ctx.start[l] == x or ctx.lines.kind(l) != .code) continue;
        const sh = ctx.shift[l] orelse continue;
        if (sh == 0) continue;
        const w: usize = @intCast(@max(0, @as(i32, @intCast(lines_.indentWidth(x.gap))) + sh));
        const spaces = try arena.alloc(u8, w);
        @memset(spaces, ' ');
        x.gap = spaces;
    }
    // A `/x` regexp's lines move with the line it opens on: their
    // indentation is the regexp's text, where it means nothing.
    tok = ctx.t.head;
    while (tok) |x| : (tok = x.next) {
        if (x.deleted or x.kind != c.PM_TOKEN_REGEXP_BEGIN) continue;
        const sh = ctx.shift[ctx.lineOf(x)] orelse continue;
        if (sh == 0) continue;
        var end = x.next;
        var depth: usize = 0;
        while (end) |e| : (end = e.next) {
            if (e.kind == c.PM_TOKEN_REGEXP_BEGIN) depth += 1;
            if (e.kind == c.PM_TOKEN_REGEXP_END) {
                if (depth == 0) break;
                depth -= 1;
            }
        }
        const close = end orelse continue;
        if (std.mem.indexOfScalar(u8, close.text, 'x') == null) continue;
        var y = x.next;
        while (y) |content| : (y = content.next) {
            if (content == close) break;
            if (content.deleted or content.kind != c.PM_TOKEN_STRING_CONTENT) continue;
            content.text = try shiftAfterNewlines(arena, content.text, sh);
        }
    }
    for (ctx.heredocs.items) |h| {
        const body = std.mem.trimStart(u8, h.tok.text, " \t");
        const w: usize = @intCast(@max(0, h.col));
        const spaces = try arena.alloc(u8, w);
        @memset(spaces, ' ');
        h.tok.text = try std.mem.concat(arena, u8, &.{ spaces, body });
    }
}
