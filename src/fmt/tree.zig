//! The tree the formatter rewrites: Prism's, made mutable. Each node keeps its
//! kind, flags and the value a leaf holds, its children, and the tokens that are
//! its own (inside it, but in none of its children). Every token also keeps the
//! text that came before it in the source, its gap: spaces, tabs and line
//! continuations. Newlines and comments are tokens.

const std = @import("std");
const c = @import("prism_c");
const prism = @import("../frontend/prism.zig");

pub const Token = struct {
    kind: c.pm_token_type_t,
    text: []const u8,
    gap: []const u8,
    /// Where the token sat in the source. One a rule adds takes its neighbour's.
    pos: u32,
    /// Line and character column in the live token stream, set by `Lines.init`.
    line: u32 = 0,
    col: u32 = 0,
    deleted: bool = false,
    /// The deepest node holding it.
    node: *Node = undefined,
    /// Print order.
    prev: ?*Token = null,
    next: ?*Token = null,

    fn before(_: void, a: *const Token, b: *const Token) bool {
        return a.pos < b.pos;
    }

    /// The next token printed.
    pub fn after(self: *const Token) ?*Token {
        var t = self.next;
        while (t) |x| : (t = x.next) if (!x.deleted) return x;
        return null;
    }

    /// The token printed before this one.
    pub fn previous(self: *const Token) ?*Token {
        var t = self.prev;
        while (t) |x| : (t = x.prev) if (!x.deleted) return x;
        return null;
    }

    /// Whether the text ends a line: newlines, comments, heredoc lines.
    pub fn endsLine(self: *const Token) bool {
        return self.text.len > 0 and self.text[self.text.len - 1] == '\n';
    }

    /// Whether it begins a line, so its gap is indentation.
    pub fn startsLine(self: *const Token) bool {
        const p = self.previous() orelse return true;
        return p.endsLine();
    }

    pub fn isNewline(self: *const Token) bool {
        return self.kind == c.PM_TOKEN_NEWLINE or self.kind == c.PM_TOKEN_IGNORED_NEWLINE;
    }

    /// Whether it is a line holding nothing.
    pub fn isBlank(self: *const Token) bool {
        return !self.deleted and self.isNewline() and self.startsLine();
    }

    /// Whether nothing but the line's end follows: a newline, a comment, docs.
    pub fn isLineEnd(self: *const Token) bool {
        return switch (self.kind) {
            c.PM_TOKEN_NEWLINE, c.PM_TOKEN_NEWLINE_TERMINATOR, c.PM_TOKEN_IGNORED_NEWLINE, c.PM_TOKEN_COMMENT, c.PM_TOKEN_EMBDOC_BEGIN, c.PM_TOKEN___END__ => true,
            else => false,
        };
    }

    /// Whether a rule may change its gap: not indentation, not a `\`
    /// continuation.
    pub fn hasFreeGap(self: *const Token) bool {
        return !self.startsLine() and std.mem.indexOfScalar(u8, self.gap, '\\') == null;
    }

    /// The token that ends its line.
    pub fn lineEnd(self: *Token) *Token {
        var t = self;
        while (!t.endsLine()) t = t.after() orelse return t;
        return t;
    }

    /// Whether no line ends between it and `other`, a later token.
    pub fn sameLine(self: *const Token, other: *const Token) bool {
        var t: ?*const Token = self;
        while (t) |x| : (t = x.next) {
            if (x == other) return true;
            if (!x.deleted and x.endsLine()) return false;
        }
        return false;
    }

    /// For a newline that ends an own-line comment, the comment.
    pub fn ownLineComment(self: *const Token) ?*Token {
        if (!self.isNewline()) return null;
        const cm = self.previous() orelse return null;
        if (cm.kind != c.PM_TOKEN_COMMENT or !cm.startsLine()) return null;
        return cm;
    }

    /// Delete it in layout, after `Tree.settle`: its gap goes with it.
    pub fn remove(self: *Token) void {
        self.deleted = true;
        self.gap = "";
    }

    pub fn is(self: *const Token, kind: c.pm_token_type_t) bool {
        return self.kind == kind;
    }

    /// The C lexer splits some kinds by context that Ruby's `Prism.lex` merges.
    pub fn isOpenBrace(self: *const Token) bool {
        return switch (self.kind) {
            c.PM_TOKEN_BRACE_LEFT, c.PM_TOKEN_BRACE_LEFT_HASH, c.PM_TOKEN_BRACE_LEFT_ARGUMENT => true,
            else => false,
        };
    }

    pub fn isOpenParen(self: *const Token) bool {
        return switch (self.kind) {
            c.PM_TOKEN_PARENTHESIS_LEFT, c.PM_TOKEN_PARENTHESIS_LEFT_GROUPING, c.PM_TOKEN_PARENTHESIS_LEFT_PARENTHESES => true,
            else => false,
        };
    }

    pub fn isOpenBracket(self: *const Token) bool {
        return switch (self.kind) {
            c.PM_TOKEN_BRACKET_LEFT, c.PM_TOKEN_BRACKET_LEFT_ARRAY => true,
            else => false,
        };
    }
};

pub const Node = struct {
    /// The Prism node this one came from, for its typed fields and comments; null
    /// for one a rule made.
    pm: ?*const c.pm_node_t = null,
    /// The Prism pointer this node occupies in its parent, kept across rewrites.
    slot: ?*const c.pm_node_t = null,
    kind: c.pm_node_type_t,
    flags: u32,
    /// What a leaf holds that its kind doesn't say: a name, a literal's value.
    value: []const u8 = "",
    start: u32,
    end: u32,
    /// A heredoc's body and terminator, which sit after the line it opens on.
    body_start: u32 = 0,
    body_end: u32 = 0,
    children: std.ArrayList(*Node) = .empty,
    tokens: std.ArrayList(*Token) = .empty,
    parent: ?*Node = null,
    /// Its first and last tokens, its children's included (a heredoc body's
    /// aside); null when it has none.
    first: ?*Token = null,
    last: ?*Token = null,

    fn holds(self: *const Node, offset: u32) bool {
        return (offset >= self.start and offset < self.end) or (offset >= self.body_start and offset < self.body_end);
    }

    /// The child occupying Prism field `pm`, even after a rule replaced or
    /// wrapped it.
    pub fn child(self: *const Node, pm: ?*const anyopaque) ?*Node {
        const p: *const c.pm_node_t = @ptrCast(@alignCast(pm orelse return null));
        for (self.children.items) |ch| {
            if (ch.slot == p or ch.pm == p) return ch;
        }
        return null;
    }

    /// Its first live token.
    pub fn firstLive(self: *const Node) ?*Token {
        var tok = self.first orelse return null;
        const end = self.last orelse return null;
        while (true) {
            if (!tok.deleted) return tok;
            if (tok == end) return null;
            tok = tok.next orelse return null;
        }
    }

    /// Its last live token.
    pub fn lastLive(self: *const Node) ?*Token {
        var tok = self.last orelse return null;
        const start = self.first orelse return null;
        while (true) {
            if (!tok.deleted) return tok;
            if (tok == start) return null;
            tok = tok.prev orelse return null;
        }
    }

    /// Update `first` and `last` on `self` and any ancestors that shared the
    /// old bounds.
    pub fn rebind(self: *Node, old_first: ?*Token, old_last: ?*Token, new_first: ?*Token, new_last: ?*Token) void {
        self.first = new_first;
        self.last = new_last;
        var up = self.parent;
        while (up) |u| : (up = u.parent) {
            if (u.first == old_first) u.first = new_first;
            if (u.last == old_last) u.last = new_last;
        }
    }
};

pub const Tree = struct {
    arena: std.mem.Allocator,
    src: []const u8,
    root: *Node,
    /// The first token printed, deleted or not.
    head: ?*Token,
    /// What follows the last token: nothing, usually.
    tail: []const u8,
    /// The source's tokens by position.
    by_pos: []*Token,
    /// The heredoc string nodes.
    heredocs: []const *Node,
    /// Kept alive so nodes can read their Prism nodes.
    prism: *prism.Prism,
    options: prism.Options,

    pub fn deinit(self: *Tree) void {
        self.prism.deinit();
        self.options.deinit();
    }

    pub fn parser(self: *const Tree) *const c.pm_parser_t {
        return self.prism.parser;
    }

    /// The comments Prism gave `node`: a trailing one on its line, or the
    /// own-line ones in a body it holds.
    pub fn comments(self: *const Tree, node: *const Node, out: *std.ArrayList(c.pm_location_t)) !void {
        const pm = node.pm orelse return;
        const n = c.pm_node_comments_size(self.prism.parser, pm);
        for (0..n) |i| {
            const cm = c.pm_node_comment(self.prism.parser, pm, @intCast(i)) orelse continue;
            try out.append(self.arena, c.pm_comment_location(cm));
        }
    }

    /// The source token starting at `offset`.
    pub fn at(self: *const Tree, offset: u32) ?*Token {
        const i = self.index(offset);
        if (i < self.by_pos.len and self.by_pos[i].pos == offset) return self.by_pos[i];
        return null;
    }

    /// The source token at `loc`, when the location is set.
    pub fn atLoc(self: *const Tree, loc: c.pm_location_t) ?*Token {
        if (loc.length == 0) return null;
        return self.at(loc.start);
    }

    /// The first source token at or after `offset`.
    fn index(self: *const Tree, offset: u32) usize {
        var lo: usize = 0;
        var hi: usize = self.by_pos.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (self.by_pos[mid].pos < offset) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    /// Every token, deleted ones included, in print order.
    pub fn tokens(self: *const Tree, out: *std.ArrayList(*Token)) !void {
        var t = self.head;
        while (t) |x| : (t = x.next) try out.append(self.arena, x);
    }

    /// After the rewrites: a deleted token's gap goes to the next token printed,
    /// when it had one, so `  return x` without the `return` keeps its
    /// indentation.
    pub fn settle(self: *Tree) void {
        var carried: ?[]const u8 = null;
        var tok = self.head;
        while (tok) |x| : (tok = x.next) {
            if (x.deleted) {
                if (carried == null and x.gap.len > 0) carried = x.gap;
                x.gap = "";
                continue;
            }
            if (carried) |g| x.gap = g;
            carried = null;
        }
    }

    // --- Rewrites. Each keeps the tree saying what printing it says. ---

    fn link(self: *Tree, tok: *Token, prev: ?*Token, next: ?*Token) void {
        tok.prev = prev;
        tok.next = next;
        if (prev) |p| p.next = tok else self.head = tok;
        if (next) |n| n.prev = tok;
    }

    fn token(self: *Tree, anchor: *Token, kind: c.pm_token_type_t, text_: []const u8, gap: []const u8) !*Token {
        const tok = try self.arena.create(Token);
        tok.* = .{ .kind = kind, .text = text_, .gap = gap, .pos = anchor.pos, .node = anchor.node };
        try anchor.node.tokens.append(self.arena, tok);
        return tok;
    }

    /// A new token printed right after `anchor`.
    pub fn insertAfter(self: *Tree, anchor: *Token, kind: c.pm_token_type_t, text_: []const u8, gap: []const u8) !*Token {
        const tok = try self.token(anchor, kind, text_, gap);
        self.link(tok, anchor, anchor.next);
        return tok;
    }

    /// A new token printed right before `anchor`.
    pub fn insertBefore(self: *Tree, anchor: *Token, kind: c.pm_token_type_t, text_: []const u8, gap: []const u8) !*Token {
        const tok = try self.token(anchor, kind, text_, gap);
        self.link(tok, anchor.prev, anchor);
        return tok;
    }

    /// Put `node` in its parent's place, `node` being one of its descendants.
    /// Every token of `parent` not in `node` is deleted.
    pub fn replace(self: *Tree, parent: *Node, node: *Node) void {
        _ = self;
        deleteExcept(parent, node);
        node.slot = parent.slot;
        node.parent = parent.parent;
        if (parent.parent) |pp| {
            for (pp.children.items) |*ch| {
                if (ch.* == parent) ch.* = node;
            }
        }
        node.rebind(parent.first, parent.last, node.first, node.last);
    }

    fn deleteExcept(node: *Node, keep: *Node) void {
        if (node == keep) return;
        for (node.tokens.items) |t| t.deleted = true;
        for (node.children.items) |ch| deleteExcept(ch, keep);
    }

    /// Wrap `node` in parentheses: `(`, a statements node, `node`, `)`.
    pub fn parenthesize(self: *Tree, node: *Node) !*Node {
        const old_first = node.first;
        const old_last = node.last;
        const first = node.firstLive() orelse old_first.?;
        const last = node.lastLive() orelse old_last.?;
        const parens = try self.arena.create(Node);
        const stmts = try self.arena.create(Node);
        parens.* = .{ .slot = node.slot, .kind = c.PM_PARENTHESES_NODE, .flags = 0, .start = node.start, .end = node.end, .parent = node.parent };
        stmts.* = .{ .kind = c.PM_STATEMENTS_NODE, .flags = 0, .start = node.start, .end = node.end, .parent = parens };
        if (node.parent) |pp| {
            for (pp.children.items) |*ch| {
                if (ch.* == node) ch.* = parens;
            }
        }
        node.parent = stmts;
        try stmts.children.append(self.arena, node);
        try parens.children.append(self.arena, stmts);
        stmts.first = first;
        stmts.last = last;
        const open = try self.token(first, c.PM_TOKEN_PARENTHESIS_LEFT, "(", first.gap);
        open.node = parens;
        self.link(open, first.prev, first);
        first.gap = "";
        const close = try self.token(last, c.PM_TOKEN_PARENTHESIS_RIGHT, ")", "");
        close.node = parens;
        self.link(close, last, last.next);
        // Tokens belong to the node they were appended to by `token`; move them.
        _ = first.node.tokens.pop();
        _ = last.node.tokens.pop();
        try parens.tokens.append(self.arena, open);
        try parens.tokens.append(self.arena, close);
        parens.rebind(old_first, old_last, open, close);
        return parens;
    }
};

pub const BuildError = error{ SyntaxError, OutOfMemory };

/// Parse `src` into a tree. The arena owns the tree and must outlive it; `src`
/// must too, since tokens point into it.
pub fn build(arena: std.mem.Allocator, src: []const u8) BuildError!Tree {
    const options = try prism.Options.init();
    errdefer options.deinit();
    options.attachComments(true);
    const p = try prism.Prism.init(arena, src, options);
    errdefer p.deinit();
    var sink: TokenSink = .{ .arena = arena, .base = src.ptr };
    c.pm_parser_lex_callback_set(p.parser, TokenSink.callback, &sink);
    const root_pm = p.parse();
    if (p.hasErrors()) return error.SyntaxError;
    if (sink.failed) return error.OutOfMemory;

    var b: Builder = .{ .arena = arena, .parser = p.parser };
    const root = try b.node(root_pm, null);
    if (b.failed) return error.OutOfMemory;
    const heredocs = b.heredocs.items;

    // Gaps come from source order; then each token goes to the deepest node
    // holding it.
    const toks = sink.sorted();
    var at_: u32 = 0;
    for (toks, 0..) |t, i| {
        t.gap = src[at_..t.pos];
        at_ = t.pos + @as(u32, @intCast(t.text.len));
        t.prev = if (i > 0) toks[i - 1] else null;
        t.next = if (i + 1 < toks.len) toks[i + 1] else null;
        try place(arena, root, heredocs, t);
    }
    var t: Tree = .{
        .arena = arena,
        .src = src,
        .root = root,
        .head = if (toks.len > 0) toks[0] else null,
        .tail = src[at_..],
        .by_pos = toks,
        .heredocs = heredocs,
        .prism = p,
        .options = options,
    };
    bound(&t, root);
    return t;
}

/// Set each node's first and last tokens: the first at or after its start, the
/// last before its end.
fn bound(t: *const Tree, node: *Node) void {
    const i = t.index(node.start);
    const j = t.index(node.end);
    if (i < j) {
        node.first = t.by_pos[i];
        node.last = t.by_pos[j - 1];
    }
    for (node.children.items) |ch| bound(t, ch);
}

/// To the deepest node holding the token. A heredoc's body lies outside every
/// ancestor of the heredoc, so a token in one starts from that heredoc (the
/// innermost, when one's body holds another's).
fn place(arena: std.mem.Allocator, root: *Node, heredocs: []const *Node, t: *Token) !void {
    var node = root;
    var span: u32 = std.math.maxInt(u32);
    for (heredocs) |h| {
        if (t.pos >= h.body_start and t.pos < h.body_end and h.body_end - h.body_start < span) {
            node = h;
            span = h.body_end - h.body_start;
        }
    }
    descend: while (true) {
        for (node.children.items) |child| {
            if (child.holds(t.pos)) {
                node = child;
                continue :descend;
            }
        }
        break;
    }
    t.node = node;
    try node.tokens.append(arena, t);
}

const TokenSink = struct {
    arena: std.mem.Allocator,
    base: [*]const u8,
    tokens: std.ArrayList(*Token) = .empty,
    failed: bool = false,

    fn callback(_: ?*c.pm_parser_t, token: [*c]c.pm_token_t, data: ?*anyopaque) callconv(.c) void {
        const self: *TokenSink = @ptrCast(@alignCast(data));
        const t = token.*;
        if (t.type == c.PM_TOKEN_EOF) return;
        const start: u32 = @intCast(@intFromPtr(t.start) - @intFromPtr(self.base));
        const end: u32 = @intCast(@intFromPtr(t.end) - @intFromPtr(self.base));
        if (end == start) return;
        const tok = self.arena.create(Token) catch {
            self.failed = true;
            return;
        };
        tok.* = .{ .kind = t.type, .text = self.base[start..end], .gap = "", .pos = start };
        self.tokens.append(self.arena, tok) catch {
            self.failed = true;
        };
    }

    /// In source order, without the copies a re-lex leaves.
    fn sorted(self: *TokenSink) []*Token {
        const all = self.tokens.items;
        std.mem.sort(*Token, all, {}, Token.before);
        var n: usize = 0;
        for (all) |t| {
            if (n > 0 and all[n - 1].pos + all[n - 1].text.len > t.pos) continue;
            all[n] = t;
            n += 1;
        }
        return all[0..n];
    }
};

const Builder = struct {
    arena: std.mem.Allocator,
    parser: *const c.pm_parser_t,
    failed: bool = false,
    heredocs: std.ArrayList(*Node) = .empty,

    fn node(self: *Builder, pm: *const c.pm_node_t, parent: ?*Node) !*Node {
        const n = try self.arena.create(Node);
        n.* = .{
            .pm = pm,
            .slot = pm,
            .kind = pm.type,
            .flags = pm.flags,
            .value = try value(self.arena, self.parser, pm),
            .start = pm.location.start,
            .end = prism.locEnd(pm.location),
            .parent = parent,
        };
        if (heredocBody(pm)) |body| {
            n.body_start = body[0];
            n.body_end = body[1];
            try self.heredocs.append(self.arena, n);
        }
        var frame: Frame = .{ .b = self, .parent = n };
        _ = c.pm_visit_child_nodes(pm, Frame.visit, &frame);
        if (frame.failed) return error.OutOfMemory;
        return n;
    }

    const Frame = struct {
        b: *Builder,
        parent: *Node,
        failed: bool = false,

        fn visit(child: ?*const c.pm_node_t, data: ?*anyopaque) callconv(.c) c.pm_visit_result_t {
            const f: *Frame = @ptrCast(@alignCast(data));
            const n = f.b.node(child.?, f.parent) catch {
                f.failed = true;
                return c.PM_VISIT_STOP;
            };
            f.parent.children.append(f.b.arena, n) catch {
                f.failed = true;
                return c.PM_VISIT_STOP;
            };
            return c.PM_VISIT_SKIP;
        }
    };
};

/// Where a heredoc's body runs, from its first line through its terminator.
fn heredocBody(pm: *const c.pm_node_t) ?[2]u32 {
    const open, const close, const content = switch (pm.type) {
        c.PM_STRING_NODE => blk: {
            const n: *const c.pm_string_node_t = @ptrCast(@alignCast(pm));
            break :blk .{ n.opening_loc, n.closing_loc, n.content_loc };
        },
        c.PM_X_STRING_NODE => blk: {
            const n: *const c.pm_x_string_node_t = @ptrCast(@alignCast(pm));
            break :blk .{ n.opening_loc, n.closing_loc, n.content_loc };
        },
        c.PM_INTERPOLATED_STRING_NODE => blk: {
            const n: *const c.pm_interpolated_string_node_t = @ptrCast(@alignCast(pm));
            const first = if (n.parts.size > 0) n.parts.nodes[0].*.location else n.closing_loc;
            break :blk .{ n.opening_loc, n.closing_loc, first };
        },
        c.PM_INTERPOLATED_X_STRING_NODE => blk: {
            const n: *const c.pm_interpolated_x_string_node_t = @ptrCast(@alignCast(pm));
            const first = if (n.parts.size > 0) n.parts.nodes[0].*.location else n.closing_loc;
            break :blk .{ n.opening_loc, n.closing_loc, first };
        },
        else => return null,
    };
    if (open.length < 2 or close.length == 0) return null;
    // Only heredocs: their opener is all their location covers.
    if (pm.location.start + pm.location.length > close.start) return null;
    const body_start = if (content.length != 0) content.start else close.start;
    return .{ @min(body_start, close.start), prism.locEnd(close) };
}

/// What a node holds that its kind and children don't say.
fn value(arena: std.mem.Allocator, parser: *const c.pm_parser_t, pm: *const c.pm_node_t) ![]const u8 {
    switch (pm.type) {
        c.PM_STRING_NODE => return prism.Prism.unwrapString(@ptrCast(@alignCast(pm))),
        c.PM_SYMBOL_NODE => return prism.Prism.unwrapSymbol(@ptrCast(@alignCast(pm))),
        c.PM_X_STRING_NODE => return stringOf(&@as(*const c.pm_x_string_node_t, @ptrCast(@alignCast(pm))).unescaped),
        c.PM_REGULAR_EXPRESSION_NODE => return stringOf(&@as(*const c.pm_regular_expression_node_t, @ptrCast(@alignCast(pm))).unescaped),
        c.PM_INTEGER_NODE,
        c.PM_FLOAT_NODE,
        c.PM_RATIONAL_NODE,
        c.PM_IMAGINARY_NODE,
        c.PM_NUMBERED_REFERENCE_READ_NODE,
        => return prism.text(parser, pm.location),
        else => {},
    }
    inline for (named) |entry| {
        if (pm.type == entry[0]) {
            const T = entry[1];
            const n: *const T = @ptrCast(@alignCast(pm));
            var parts: [3][]const u8 = undefined;
            var len: usize = 0;
            inline for (.{ "name", "read_name", "write_name", "binary_operator" }) |field| {
                if (@hasField(T, field)) {
                    const id = @field(n, field);
                    parts[len] = if (id == 0) "" else prism.constant(parser, id);
                    len += 1;
                }
            }
            if (len == 1) return parts[0];
            return std.mem.join(arena, " ", parts[0..len]);
        }
    }
    return "";
}

/// The nodes with names.
const named = .{
    .{ c.PM_BACK_REFERENCE_READ_NODE, c.pm_back_reference_read_node_t },
    .{ c.PM_BLOCK_LOCAL_VARIABLE_NODE, c.pm_block_local_variable_node_t },
    .{ c.PM_BLOCK_PARAMETER_NODE, c.pm_block_parameter_node_t },
    .{ c.PM_CALL_AND_WRITE_NODE, c.pm_call_and_write_node_t },
    .{ c.PM_CALL_NODE, c.pm_call_node_t },
    .{ c.PM_CALL_OPERATOR_WRITE_NODE, c.pm_call_operator_write_node_t },
    .{ c.PM_CALL_OR_WRITE_NODE, c.pm_call_or_write_node_t },
    .{ c.PM_CALL_TARGET_NODE, c.pm_call_target_node_t },
    .{ c.PM_CLASS_NODE, c.pm_class_node_t },
    .{ c.PM_CLASS_VARIABLE_AND_WRITE_NODE, c.pm_class_variable_and_write_node_t },
    .{ c.PM_CLASS_VARIABLE_OPERATOR_WRITE_NODE, c.pm_class_variable_operator_write_node_t },
    .{ c.PM_CLASS_VARIABLE_OR_WRITE_NODE, c.pm_class_variable_or_write_node_t },
    .{ c.PM_CLASS_VARIABLE_READ_NODE, c.pm_class_variable_read_node_t },
    .{ c.PM_CLASS_VARIABLE_TARGET_NODE, c.pm_class_variable_target_node_t },
    .{ c.PM_CLASS_VARIABLE_WRITE_NODE, c.pm_class_variable_write_node_t },
    .{ c.PM_CONSTANT_AND_WRITE_NODE, c.pm_constant_and_write_node_t },
    .{ c.PM_CONSTANT_OPERATOR_WRITE_NODE, c.pm_constant_operator_write_node_t },
    .{ c.PM_CONSTANT_OR_WRITE_NODE, c.pm_constant_or_write_node_t },
    .{ c.PM_CONSTANT_PATH_NODE, c.pm_constant_path_node_t },
    .{ c.PM_CONSTANT_PATH_OPERATOR_WRITE_NODE, c.pm_constant_path_operator_write_node_t },
    .{ c.PM_CONSTANT_PATH_TARGET_NODE, c.pm_constant_path_target_node_t },
    .{ c.PM_CONSTANT_READ_NODE, c.pm_constant_read_node_t },
    .{ c.PM_CONSTANT_TARGET_NODE, c.pm_constant_target_node_t },
    .{ c.PM_CONSTANT_WRITE_NODE, c.pm_constant_write_node_t },
    .{ c.PM_DEF_NODE, c.pm_def_node_t },
    .{ c.PM_GLOBAL_VARIABLE_AND_WRITE_NODE, c.pm_global_variable_and_write_node_t },
    .{ c.PM_GLOBAL_VARIABLE_OPERATOR_WRITE_NODE, c.pm_global_variable_operator_write_node_t },
    .{ c.PM_GLOBAL_VARIABLE_OR_WRITE_NODE, c.pm_global_variable_or_write_node_t },
    .{ c.PM_GLOBAL_VARIABLE_READ_NODE, c.pm_global_variable_read_node_t },
    .{ c.PM_GLOBAL_VARIABLE_TARGET_NODE, c.pm_global_variable_target_node_t },
    .{ c.PM_GLOBAL_VARIABLE_WRITE_NODE, c.pm_global_variable_write_node_t },
    .{ c.PM_INDEX_OPERATOR_WRITE_NODE, c.pm_index_operator_write_node_t },
    .{ c.PM_INSTANCE_VARIABLE_AND_WRITE_NODE, c.pm_instance_variable_and_write_node_t },
    .{ c.PM_INSTANCE_VARIABLE_OPERATOR_WRITE_NODE, c.pm_instance_variable_operator_write_node_t },
    .{ c.PM_INSTANCE_VARIABLE_OR_WRITE_NODE, c.pm_instance_variable_or_write_node_t },
    .{ c.PM_INSTANCE_VARIABLE_READ_NODE, c.pm_instance_variable_read_node_t },
    .{ c.PM_INSTANCE_VARIABLE_TARGET_NODE, c.pm_instance_variable_target_node_t },
    .{ c.PM_INSTANCE_VARIABLE_WRITE_NODE, c.pm_instance_variable_write_node_t },
    .{ c.PM_KEYWORD_REST_PARAMETER_NODE, c.pm_keyword_rest_parameter_node_t },
    .{ c.PM_LOCAL_VARIABLE_AND_WRITE_NODE, c.pm_local_variable_and_write_node_t },
    .{ c.PM_LOCAL_VARIABLE_OPERATOR_WRITE_NODE, c.pm_local_variable_operator_write_node_t },
    .{ c.PM_LOCAL_VARIABLE_OR_WRITE_NODE, c.pm_local_variable_or_write_node_t },
    .{ c.PM_LOCAL_VARIABLE_READ_NODE, c.pm_local_variable_read_node_t },
    .{ c.PM_LOCAL_VARIABLE_TARGET_NODE, c.pm_local_variable_target_node_t },
    .{ c.PM_LOCAL_VARIABLE_WRITE_NODE, c.pm_local_variable_write_node_t },
    .{ c.PM_MODULE_NODE, c.pm_module_node_t },
    .{ c.PM_OPTIONAL_KEYWORD_PARAMETER_NODE, c.pm_optional_keyword_parameter_node_t },
    .{ c.PM_OPTIONAL_PARAMETER_NODE, c.pm_optional_parameter_node_t },
    .{ c.PM_REQUIRED_KEYWORD_PARAMETER_NODE, c.pm_required_keyword_parameter_node_t },
    .{ c.PM_REQUIRED_PARAMETER_NODE, c.pm_required_parameter_node_t },
    .{ c.PM_REST_PARAMETER_NODE, c.pm_rest_parameter_node_t },
};

fn stringOf(str: *const c.pm_string_t) []const u8 {
    const ptr = c.pm_string_source(str) orelse return &.{};
    return ptr[0..c.pm_string_length(str)];
}

/// Flags that follow from layout or from the magic comment rather than from
/// what the code says.
fn ignoredFlags(kind: c.pm_node_type_t) u32 {
    const by_kind: u32 = switch (kind) {
        c.PM_CALL_NODE => c.PM_CALL_NODE_FLAGS_VARIABLE_CALL,
        c.PM_STRING_NODE => c.PM_STRING_FLAGS_FROZEN | c.PM_STRING_FLAGS_MUTABLE,
        c.PM_INTERPOLATED_STRING_NODE => c.PM_INTERPOLATED_STRING_NODE_FLAGS_FROZEN | c.PM_INTERPOLATED_STRING_NODE_FLAGS_MUTABLE,
        else => 0,
    };
    return by_kind | c.PM_NODE_FLAG_NEWLINE | c.PM_NODE_FLAG_STATIC_LITERAL;
}

/// Whether two trees say the same thing: kinds, flags and values, node for node.
/// The test-time check that printing a rewritten tree gives back that tree.
pub fn same(a: *const Node, b: *const Node) bool {
    if (a.kind != b.kind) return false;
    const mask = ~ignoredFlags(a.kind);
    if ((a.flags & mask) != (b.flags & mask)) return false;
    if (!std.mem.eql(u8, a.value, b.value)) return false;
    if (a.children.items.len != b.children.items.len) return false;
    for (a.children.items, b.children.items) |x, y| if (!same(x, y)) return false;
    return true;
}

/// Where two trees first differ, for a failing test to report.
pub fn firstDifference(a: *const Node, b: *const Node) ?[2]*const Node {
    if (a.kind != b.kind or !std.mem.eql(u8, a.value, b.value) or a.children.items.len != b.children.items.len) return .{ a, b };
    const mask = ~ignoredFlags(a.kind);
    if ((a.flags & mask) != (b.flags & mask)) return .{ a, b };
    for (a.children.items, b.children.items) |x, y| if (firstDifference(x, y)) |d| return d;
    return null;
}
