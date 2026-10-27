const std = @import("std");
const c = @import("prism_c");
const tree = @import("tree.zig");
const Rules = @import("rules.zig").Rules;
const Token = tree.Token;
const Tree = tree.Tree;
const Node = tree.Node;

pub fn run(t: *Tree, rules: Rules) !void {
    try walk(t, rules, t.root);
    if (rules.blank_standard) leadingBlankLines(t);
    if (rules.single_blank_lines) singleBlankLines(t);
    if (rules.blank_after_magic) try afterMagic(t);
}

fn as(comptime T: type, node: *const Node) *const T {
    return @ptrCast(@alignCast(node.pm.?));
}

/// The last token of a body's opening line, and its closing token.
const Body = struct { header: *Token, close: *Token };

fn body(t: *const Tree, node: *const Node) ?Body {
    const header: ?*Token, const close: ?*Token = switch (node.kind) {
        c.PM_CLASS_NODE => blk: {
            const n = as(c.pm_class_node_t, node);
            const last = if (n.superclass) |s| s.*.location else n.constant_path.*.location;
            break :blk .{ lastIn(t, last), t.atLoc(n.end_keyword_loc) };
        },
        c.PM_MODULE_NODE => blk: {
            const n = as(c.pm_module_node_t, node);
            break :blk .{ lastIn(t, n.constant_path.*.location), t.atLoc(n.end_keyword_loc) };
        },
        c.PM_SINGLETON_CLASS_NODE => blk: {
            const n = as(c.pm_singleton_class_node_t, node);
            break :blk .{ lastIn(t, n.expression.*.location), t.atLoc(n.end_keyword_loc) };
        },
        c.PM_DEF_NODE => blk: {
            const n = as(c.pm_def_node_t, node);
            if (n.equal_loc.length != 0) return null;
            const h = if (n.rparen_loc.length != 0) t.atLoc(n.rparen_loc) else if (n.parameters) |p| lastIn(t, p.*.base.location) else t.atLoc(n.name_loc);
            break :blk .{ h, t.atLoc(n.end_keyword_loc) };
        },
        c.PM_BLOCK_NODE => blk: {
            const n = as(c.pm_block_node_t, node);
            const h = if (n.parameters) |p| (if (p.*.type == c.PM_BLOCK_PARAMETERS_NODE) lastIn(t, p.*.location) else null) orelse t.atLoc(n.opening_loc) else t.atLoc(n.opening_loc);
            break :blk .{ h, t.atLoc(n.closing_loc) };
        },
        c.PM_LAMBDA_NODE => blk: {
            const n = as(c.pm_lambda_node_t, node);
            break :blk .{ t.atLoc(n.opening_loc), t.atLoc(n.closing_loc) };
        },
        else => return null,
    };
    return .{ .header = header orelse return null, .close = close orelse return null };
}

/// The last source token inside a location.
fn lastIn(t: *const Tree, loc: c.pm_location_t) ?*Token {
    const end = loc.start + loc.length;
    var tok = t.at(loc.start) orelse return null;
    while (tok.next) |n| {
        if (n.pos >= end) break;
        tok = n;
    }
    return tok;
}

fn walk(t: *Tree, rules: Rules, node: *Node) !void {
    for (node.children.items) |child| try walk(t, rules, child);
    if (node.pm == null) return;
    if (rules.blank_around_bodies) {
        if (body(t, node)) |b| aroundBody(b);
    }
    if (rules.blank_around_modifiers != .off and node.kind == c.PM_CALL_NODE) try aroundModifier(t, node, rules.blank_around_modifiers == .around);
    if (rules.blank_between_defs and node.kind == c.PM_STATEMENTS_NODE) try betweenDefs(t, node);
    if (rules.blank_standard) switch (node.kind) {
        c.PM_BEGIN_NODE => {
            const n = as(c.pm_begin_node_t, node);
            if (t.atLoc(n.begin_keyword_loc)) |open| if (t.atLoc(n.end_keyword_loc)) |close| aroundBody(.{ .header = open, .close = close });
            if (n.else_clause) |e| aroundKeyword(t.atLoc(e.*.else_keyword_loc));
            if (n.ensure_clause) |e| aroundKeyword(t.atLoc(e.*.ensure_keyword_loc));
        },
        c.PM_RESCUE_NODE => aroundKeyword(t.atLoc(as(c.pm_rescue_node_t, node).keyword_loc)),
        c.PM_CALL_NODE => insideArguments(t, node),
        c.PM_STATEMENTS_NODE => try afterInclusions(t, node),
        else => {},
    };
}

/// No blank lines first or last in a body.
fn aroundBody(b: Body) void {
    if (!b.close.startsLine()) return;
    var tok = b.header.lineEnd().after();
    while (tok) |x| : (tok = x.after()) {
        if (!x.isBlank()) break;
        x.remove();
    }
    var back = b.close.previous();
    while (back) |x| : (back = x.previous()) {
        if (!x.isBlank()) break;
        x.remove();
    }
}

pub fn isModifier(node: *const Node) bool {
    const call = as(c.pm_call_node_t, node);
    if (call.receiver != null or call.arguments != null or call.block != null or call.opening_loc.length != 0) return false;
    for ([_][]const u8{ "private", "protected", "public", "module_function" }) |name| {
        if (std.mem.eql(u8, node.value, name)) return true;
    }
    return false;
}

/// The node whose body holds an access modifier: a class, module, singleton
/// class or block, or an `if`/`unless`/`else` inside one.
fn container(stmt: *const Node) ?*Node {
    const stmts = stmt.parent orelse return null;
    if (stmts.kind != c.PM_STATEMENTS_NODE) return null;
    const owner = stmts.parent orelse return null;
    switch (owner.kind) {
        c.PM_CLASS_NODE, c.PM_MODULE_NODE, c.PM_SINGLETON_CLASS_NODE, c.PM_BLOCK_NODE => return owner,
        c.PM_IF_NODE, c.PM_UNLESS_NODE, c.PM_ELSE_NODE => {
            var up: *Node = owner;
            while (up.parent) |p| : (up = p) {
                switch (p.kind) {
                    c.PM_IF_NODE, c.PM_UNLESS_NODE, c.PM_ELSE_NODE => continue,
                    else => {},
                }
                if (container(up) != null) return owner;
                return null;
            }
            return null;
        },
        else => return null,
    }
}

/// Where an `if`/`unless`/`else` body opens.
fn opener(t: *const Tree, node: *const Node) ?*Token {
    switch (node.kind) {
        c.PM_IF_NODE => {
            const n = as(c.pm_if_node_t, node);
            if (n.then_keyword_loc.length != 0) return t.atLoc(n.then_keyword_loc);
            return lastIn(t, n.predicate.*.location);
        },
        c.PM_UNLESS_NODE => {
            const n = as(c.pm_unless_node_t, node);
            if (n.then_keyword_loc.length != 0) return t.atLoc(n.then_keyword_loc);
            return lastIn(t, n.predicate.*.location);
        },
        c.PM_ELSE_NODE => return t.atLoc(as(c.pm_else_node_t, node).else_keyword_loc),
        else => return (body(t, node) orelse return null).header,
    }
}

/// A blank line before an access modifier, unless it opens the body; none
/// after `private` and `protected`.
fn aroundModifier(t: *Tree, node: *Node, around: bool) !void {
    if (!isModifier(node)) return;
    const owner = container(node) orelse return;
    const tok = node.firstLive() orelse return;
    if (!tok.startsLine()) return;
    const end = tok.lineEnd();
    if (end != tok.after()) return;

    const open = opener(t, owner) orelse return;
    const header_end = open.lineEnd();
    var p = tok.previous();
    var need = true;
    if (p == null or p.? == header_end or p.?.isBlank()) need = false;
    // Comments that follow a blank line.
    var q = p;
    while (q) |x| {
        const cm = x.ownLineComment() orelse {
            if (q != p and x.isBlank()) need = false;
            break;
        };
        q = cm.previous();
    }
    if (need) {
        p = try t.insertBefore(tok, c.PM_TOKEN_IGNORED_NEWLINE, "\n", "");
    }
    if (around) {
        const n = end.after() orelse return;
        if (n.isBlank() or n.kind == c.PM_TOKEN_KEYWORD_END or n.kind == c.PM_TOKEN_BRACE_RIGHT) return;
        _ = try t.insertAfter(end, c.PM_TOKEN_IGNORED_NEWLINE, "\n", "");
        return;
    }
    if (!std.mem.eql(u8, node.value, "private") and !std.mem.eql(u8, node.value, "protected")) return;
    var after = end.after();
    while (after) |x| : (after = x.after()) {
        if (!x.isBlank()) break;
        x.remove();
    }
}

/// No blank lines before the first line.
fn leadingBlankLines(t: *Tree) void {
    var tok = t.head;
    while (tok) |x| : (tok = x.next) {
        if (x.deleted) continue;
        if (!x.isBlank()) break;
        x.remove();
    }
}

/// No blank lines just before or after a `rescue`, `ensure` or `else` line.
fn aroundKeyword(kw_: ?*Token) void {
    const kw = kw_ orelse return;
    if (!kw.startsLine()) return;
    var back = kw.previous();
    while (back) |x| : (back = x.previous()) {
        if (!x.isBlank()) break;
        x.remove();
    }
    var tok = kw.lineEnd().after();
    while (tok) |x| : (tok = x.after()) {
        if (!x.isBlank()) break;
        x.remove();
    }
}

/// No blank lines among a call's arguments, outside blocks within them.
fn insideArguments(t: *Tree, node: *Node) void {
    const call = as(c.pm_call_node_t, node);
    const args = node.child(call.arguments) orelse return;
    const open = t.atLoc(call.opening_loc) orelse return;
    const close = t.atLoc(call.closing_loc) orelse return;
    var tok = open.after();
    while (tok) |x| : (tok = x.after()) {
        if (x == close) break;
        if (!x.isBlank()) continue;
        // A blank line before a comment stays.
        if (x.after()) |n| if (n.kind == c.PM_TOKEN_COMMENT) continue;
        var up: ?*Node = x.node;
        const direct = while (up) |u| : (up = u.parent) {
            if (u == args or u == node) break true;
            switch (u.kind) {
                // Between a hash's pairs they stay.
                c.PM_BLOCK_NODE, c.PM_LAMBDA_NODE, c.PM_DEF_NODE, c.PM_CLASS_NODE, c.PM_MODULE_NODE, c.PM_BEGIN_NODE, c.PM_KEYWORD_HASH_NODE, c.PM_HASH_NODE => break false,
                else => {},
            }
        } else false;
        if (direct) x.remove();
    }
}

fn isInclusion(node: *const Node, receiver: bool) bool {
    if (node.kind != c.PM_CALL_NODE or node.pm == null) return false;
    const call = as(c.pm_call_node_t, node);
    if ((call.receiver != null and !receiver) or call.arguments == null or call.block != null) return false;
    for ([_][]const u8{ "include", "extend", "prepend" }) |name| {
        if (std.mem.eql(u8, node.value, name)) return true;
    }
    return false;
}

/// A blank line after a run of `include`, `extend` and `prepend` calls.
fn afterInclusions(t: *Tree, node: *Node) !void {
    const items = node.children.items;
    if (items.len < 2) return;
    for (items[0 .. items.len - 1], items[1..]) |a, b| {
        // `A.prepend(B)` next counts too.
        if (!isInclusion(a, false) or isInclusion(b, true)) continue;
        const last = a.lastLive() orelse continue;
        const end = last.lineEnd();
        const n = end.after() orelse continue;
        if (n.isBlank()) continue;
        const bf = b.firstLive() orelse continue;
        if (!bf.startsLine()) continue;
        _ = try t.insertAfter(end, c.PM_TOKEN_IGNORED_NEWLINE, "\n", "");
    }
}

/// At most one blank line in a row.
fn singleBlankLines(t: *Tree) void {
    var tok = t.head;
    while (tok) |x| : (tok = x.next) {
        if (!x.isBlank()) continue;
        const p = x.previous() orelse continue;
        if (p.isBlank()) x.remove();
    }
}

fn isDefLike(node: *const Node) bool {
    return switch (node.kind) {
        c.PM_DEF_NODE, c.PM_CLASS_NODE, c.PM_MODULE_NODE => true,
        else => false,
    };
}

fn oneLine(node: *const Node) bool {
    const f = node.firstLive() orelse return true;
    const l = node.lastLive() orelse return true;
    return f.sameLine(l);
}

/// A blank line between consecutive defs, classes and modules, unless both
/// fit on a line.
fn betweenDefs(t: *Tree, node: *Node) !void {
    const items = node.children.items;
    if (items.len < 2) return;
    for (items[0 .. items.len - 1], items[1..]) |a, b| {
        if (!isDefLike(a) or !isDefLike(b)) continue;
        if (oneLine(a) and oneLine(b)) continue;
        const last = a.lastLive() orelse continue;
        const end = last.lineEnd();
        const n = end.after() orelse continue;
        if (n.isBlank()) continue;
        const bf = b.firstLive() orelse continue;
        if (!bf.startsLine()) continue;
        // Comments above `b` belong to it: a blank line before them is enough.
        var q: ?*Token = bf.previous();
        var blank = false;
        while (q) |x| {
            if (x == end) break;
            if (x.isBlank()) blank = true;
            q = x.previous();
        }
        if (blank) continue;
        _ = try t.insertAfter(end, c.PM_TOKEN_IGNORED_NEWLINE, "\n", "");
    }
}

/// A blank line after the magic comments that open a file.
fn afterMagic(t: *Tree) !void {
    var last_magic: ?*Token = null;
    var tok = t.head;
    while (tok) |x| : (tok = x.next) {
        if (x.deleted or x.isNewline()) continue;
        // The comments before the code, `=begin` blocks included.
        if (x.kind == c.PM_TOKEN_EMBDOC_BEGIN or x.kind == c.PM_TOKEN_EMBDOC_LINE or x.kind == c.PM_TOKEN_EMBDOC_END) continue;
        if (x.kind != c.PM_TOKEN_COMMENT) break;
        if (isMagic(x.text)) last_magic = x;
    }
    const m = last_magic orelse return;
    const nl = m.after() orelse return;
    if (!nl.endsLine()) return;
    const n = nl.after() orelse return;
    if (n.isBlank()) return;
    _ = try t.insertAfter(nl, c.PM_TOKEN_IGNORED_NEWLINE, "\n", "");
}

pub fn isMagic(text: []const u8) bool {
    var body_ = std.mem.trim(u8, text, " \t\r\n");
    if (body_.len == 0 or body_[0] != '#') return false;
    body_ = std.mem.trim(u8, body_[1..], " \t");
    if (std.mem.startsWith(u8, body_, "-*-")) {
        return std.mem.indexOf(u8, body_, "coding") != null or std.mem.indexOf(u8, body_, "frozen") != null;
    }
    const colon = std.mem.indexOfScalar(u8, body_, ':') orelse return false;
    const key = std.mem.trim(u8, body_[0..colon], " \t");
    const keys = [_][]const u8{ "frozen_string_literal", "encoding", "coding", "warn_indent", "shareable_constant_value", "typed", "rbs_inline" };
    for (keys) |k| {
        if (key.len != k.len) continue;
        var same = true;
        for (key, k) |a, b| {
            const x = if (a == '-') '_' else std.ascii.toLower(a);
            if (x != b) same = false;
        }
        if (same) return true;
    }
    return false;
}
