//! How literals are spelled: escapes, symbol quotes, number prefixes, `%`
//! forms. Each keeps the literal's value.

const std = @import("std");
const c = @import("prism_c");
const tree = @import("tree.zig");
const Rules = @import("rules.zig").Rules;
const Token = tree.Token;
const Tree = tree.Tree;
const Node = tree.Node;

fn as(comptime T: type, node: *const Node) *const T {
    return @ptrCast(@alignCast(node.pm.?));
}

pub fn visit(t: *Tree, rules: Rules, node: *Node) !void {
    switch (node.kind) {
        c.PM_STRING_NODE, c.PM_INTERPOLATED_STRING_NODE, c.PM_X_STRING_NODE, c.PM_INTERPOLATED_X_STRING_NODE => {
            if (rules.small_rewrites) {
                try characterLiteral(t, node);
                commandLiteral(t, node);
                currentDirectory(t, node);
            }
            if (node.body_end != 0) {
                if (rules.redundant_escapes) try heredocEscapes(t, node);
                if (rules.heredoc_delimiters) try heredocDelimiter(t, node);
                return;
            }
            if (node.kind == c.PM_X_STRING_NODE or node.kind == c.PM_INTERPOLATED_X_STRING_NODE) return;
            if (rules.redundant_escapes) try redundantEscapes(t, node);
            if (rules.bare_percent) try barePercent(t, node);
        },
        c.PM_SYMBOL_NODE => {
            if (rules.quoted_symbols) try quotedSymbol(t, node);
            if (rules.symbol_conversion) symbolConversion(t, node);
        },
        c.PM_INTEGER_NODE => if (rules.octal_prefix) try octalPrefix(t, node),
        c.PM_REGULAR_EXPRESSION_NODE, c.PM_INTERPOLATED_REGULAR_EXPRESSION_NODE => if (rules.small_rewrites) try regexpCharacterClass(t, node),
        else => {},
    }
}

/// A double-quoted string's delimiters, `"…"` or `%(…)`/`%Q(…)`, and the
/// characters an escape must keep: the delimiters.
const Quoting = struct { open: *Token, close: *Token, keep: [2]u8 };

fn doubleQuoted(t: *const Tree, node: *const Node) ?Quoting {
    const open_loc, const close_loc = if (node.kind == c.PM_STRING_NODE)
        .{ as(c.pm_string_node_t, node).opening_loc, as(c.pm_string_node_t, node).closing_loc }
    else
        .{ as(c.pm_interpolated_string_node_t, node).opening_loc, as(c.pm_interpolated_string_node_t, node).closing_loc };
    const open = t.atLoc(open_loc) orelse return null;
    const close = t.atLoc(close_loc) orelse return null;
    if (std.mem.eql(u8, open.text, "\"")) return .{ .open = open, .close = close, .keep = .{ '"', '"' } };
    const percent = (open.text.len == 2 and open.text[0] == '%' and !std.ascii.isAlphanumeric(open.text[1])) or
        (open.text.len == 3 and std.mem.startsWith(u8, open.text, "%Q"));
    if (!percent) return null;
    return .{ .open = open, .close = close, .keep = .{ open.text[open.text.len - 1], close.text[0] } };
}

/// Whether `\x` means something in a double-quoted string other than `x`.
fn meaningful(ch: u8, next: ?u8, keep: [2]u8) bool {
    if (ch == keep[0] or ch == keep[1]) return true;
    return switch (ch) {
        '\\', 'a', 'b', 'e', 'f', 'n', 'r', 's', 't', 'v', 'x', 'u', 'c', 'C', 'M', '0'...'7', '\n', '\r' => true,
        // `\#` keeps `#{`, `#@` and `#$` from interpolating.
        '#' => next != null and (next.? == '{' or next.? == '@' or next.? == '$'),
        else => !std.ascii.isPrint(ch) or ch >= 0x80,
    };
}

/// `"a\'b\-c"` → `"a'b-c"`.
fn redundantEscapes(t: *Tree, node: *Node) !void {
    const q = doubleQuoted(t, node) orelse return;
    var depth: usize = 0;
    var tok = q.open.after();
    while (tok) |x| : (tok = x.after()) {
        if (x == q.close) break;
        // Not inside `#{}`: that's code, with literals of its own.
        switch (x.kind) {
            c.PM_TOKEN_EMBEXPR_BEGIN => depth += 1,
            c.PM_TOKEN_EMBEXPR_END => depth -|= 1,
            else => {},
        }
        if (depth > 0) continue;
        if (x.kind != c.PM_TOKEN_STRING_CONTENT or std.mem.indexOfScalar(u8, x.text, '\\') == null) continue;
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        var changed = false;
        const s = x.text;
        while (i < s.len) : (i += 1) {
            if (s[i] == '\\' and i + 1 < s.len) {
                const next: ?u8 = if (i + 2 < s.len) s[i + 2] else null;
                if (!meaningful(s[i + 1], next, q.keep)) {
                    changed = true;
                    try out.append(t.arena, s[i + 1]);
                } else {
                    try out.appendSlice(t.arena, s[i .. i + 2]);
                }
                i += 1;
                continue;
            }
            try out.append(t.arena, s[i]);
        }
        if (changed) x.text = out.items;
    }
}

/// `%Q(…)` → `%(…)`.
fn barePercent(t: *Tree, node: *Node) !void {
    const open_loc = if (node.kind == c.PM_STRING_NODE) as(c.pm_string_node_t, node).opening_loc else as(c.pm_interpolated_string_node_t, node).opening_loc;
    const open = t.atLoc(open_loc) orelse return;
    if (open.text.len != 3 or !std.mem.startsWith(u8, open.text, "%Q")) return;
    open.text = try std.mem.concat(t.arena, u8, &.{ "%", open.text[2..] });
}

/// `:'a'` → `:"a"`, `'a': 1` → `"a": 1`, when no escape changes.
fn quotedSymbol(t: *Tree, node: *Node) !void {
    const n = as(c.pm_symbol_node_t, node);
    const open = t.atLoc(n.opening_loc) orelse return;
    const close = t.atLoc(n.closing_loc) orelse return;
    const content = t.src[n.content_loc.start..][0..n.content_loc.length];
    if (std.mem.indexOfAny(u8, content, "\"\\#") != null) return;
    if (std.mem.eql(u8, open.text, ":'") and std.mem.eql(u8, close.text, "'")) {
        open.text = ":\"";
        close.text = "\"";
    } else if (std.mem.eql(u8, open.text, "'") and std.mem.eql(u8, close.text, "':")) {
        open.text = "\"";
        close.text = "\":";
    }
}

/// `0755` → `0o755`, `0O755` → `0o755`.
fn octalPrefix(t: *Tree, node: *Node) !void {
    const tok = node.firstLive() orelse return;
    const s = tok.text;
    if (s.len < 2 or s[0] != '0') return;
    if (s[1] == 'O') {
        tok.text = try std.mem.concat(t.arena, u8, &.{ "0o", s[2..] });
    } else if (std.ascii.isDigit(s[1]) or s[1] == '_') {
        tok.text = try std.mem.concat(t.arena, u8, &.{ "0o", s[1..] });
    }
}

/// `:"foo"` → `:foo`, `"foo": 1` → `foo: 1`, when the quotes add nothing.
fn symbolConversion(t: *Tree, node: *Node) void {
    const n = as(c.pm_symbol_node_t, node);
    const open = t.atLoc(n.opening_loc) orelse return;
    const close = t.atLoc(n.closing_loc) orelse return;
    const name = node.value;
    if (name.len == 0 or name.len != n.content_loc.length) return;
    if (std.mem.eql(u8, open.text, ":\"") or std.mem.eql(u8, open.text, ":'")) {
        if (!std.mem.eql(u8, close.text, open.text[1..])) return;
        if (std.mem.endsWith(u8, name, "=") or !@import("calls.zig").plainSymbol(name)) return;
        open.text = ":";
        close.remove();
    } else if ((std.mem.eql(u8, open.text, "\"") or std.mem.eql(u8, open.text, "'")) and close.text.len == 2) {
        if (!labelable(name)) return;
        if (open.after()) |content| content.gap = open.gap;
        open.remove();
        close.text = ":";
    } else return;
    t.changed(node);
}

/// Whether `name` can be written `name:`.
fn labelable(name: []const u8) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name, 0..) |ch, i| {
        if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch >= 0x80) continue;
        if ((ch == '?' or ch == '!') and i == name.len - 1) continue;
        return false;
    }
    return true;
}

/// A heredoc's delimiter: `<<~'EOS'` → `<<~EOS` when nothing in the body
/// would read differently, `<<~eos` → `<<~EOS`.
fn heredocDelimiter(t: *Tree, node: *Node) !void {
    const open = node.firstLive() orelse return;
    if (!std.mem.startsWith(u8, open.text, "<<")) return;
    var end: ?*Token = null;
    for (node.tokens.items) |x| if (x.kind == c.PM_TOKEN_HEREDOC_END) {
        end = x;
    };
    const term = end orelse return;
    const flavor_len: usize = if (open.text.len > 2 and (open.text[2] == '~' or open.text[2] == '-')) 3 else 2;
    var word = open.text[flavor_len..];
    var quote: ?u8 = null;
    if (word.len >= 2 and (word[0] == '\'' or word[0] == '"') and word[word.len - 1] == word[0]) {
        quote = word[0];
        word = word[1 .. word.len - 1];
    }
    for (word) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '_')) return;
    if (word.len == 0) return;
    var changed = false;
    if (quote) |q| {
        const body = t.src[node.body_start..node.body_end];
        const plain = if (q == '"') true else std.mem.indexOfScalar(u8, body, '\\') == null and
            std.mem.indexOf(u8, body, "#{") == null and std.mem.indexOf(u8, body, "#@") == null and std.mem.indexOf(u8, body, "#$") == null;
        if (plain) {
            quote = null;
            changed = true;
            t.rebuild = true;
        }
    }
    var upper: std.ArrayList(u8) = .empty;
    for (word) |ch| {
        if (std.ascii.isLower(ch)) changed = true;
        try upper.append(t.arena, std.ascii.toUpper(ch));
    }
    if (!changed) return;
    const q: []const u8 = if (quote) |x| &.{x} else "";
    open.text = try std.mem.concat(t.arena, u8, &.{ open.text[0..flavor_len], q, upper.items, q });
    const ind = term.text[0 .. term.text.len - std.mem.trimStart(u8, term.text, " \t").len];
    const nl: []const u8 = if (std.mem.endsWith(u8, term.text, "\n")) "\n" else "";
    term.text = try std.mem.concat(t.arena, u8, &.{ ind, upper.items, nl });
}

/// `?a` → `'a'`.
fn characterLiteral(t: *Tree, node: *Node) !void {
    if (node.kind != c.PM_STRING_NODE) return;
    const open = node.firstLive() orelse return;
    if (open.kind != c.PM_TOKEN_CHARACTER_LITERAL or open.text.len != 2) return;
    const ch = open.text[1];
    if (!std.ascii.isPrint(ch) or ch == '\\') return;
    _ = t.rewrite(node, if (ch == '\'') "\"'\"" else try std.mem.concat(t.arena, u8, &.{ "'", open.text[1..2], "'" }));
}

/// `%x(ls)` → `` `ls` `` on one line with no backticks in it.
fn commandLiteral(t: *Tree, node: *Node) void {
    if (node.kind != c.PM_X_STRING_NODE and node.kind != c.PM_INTERPOLATED_X_STRING_NODE) return;
    const open = node.firstLive() orelse return;
    const close = node.lastLive() orelse return;
    const content = t.src[open.pos + open.text.len .. close.pos];
    const multi = std.mem.indexOfScalar(u8, content, '\n') != null;
    if (std.mem.startsWith(u8, open.text, "%x") and !multi) {
        if (std.mem.indexOfScalar(u8, content, '`') != null) return;
        open.text = "`";
        close.text = "`";
    } else if (std.mem.eql(u8, open.text, "`") and multi) {
        // Over several lines: `%x()`, when the parentheses balance.
        var depth: isize = 0;
        for (content) |ch| {
            if (ch == '(') depth += 1;
            if (ch == ')') depth -= 1;
            if (depth < 0) return;
        }
        if (depth != 0 or std.mem.indexOf(u8, content, "\\`") != null) return;
        open.text = "%x(";
        close.text = ")";
    } else return;
    t.rebuild = true;
}

/// `require_relative "./foo"` → `require_relative "foo"`.
fn currentDirectory(t: *Tree, node: *Node) void {
    if (node.kind != c.PM_STRING_NODE) return;
    const args = node.parent orelse return;
    const call = args.parent orelse return;
    if (args.kind != c.PM_ARGUMENTS_NODE or call.kind != c.PM_CALL_NODE or !std.mem.eql(u8, call.value, "require_relative")) return;
    const content = t.atLoc(as(c.pm_string_node_t, node).content_loc) orelse return;
    if (!std.mem.startsWith(u8, content.text, "./")) return;
    content.text = content.text[2..];
    t.changed(node);
}

/// `/[a]/` → `/a/`: a class of one character.
fn regexpCharacterClass(t: *Tree, node: *Node) !void {
    const close = node.lastLive() orelse return;
    // In `/x` mode a bare space means nothing.
    const extended = std.mem.indexOfScalar(u8, close.text, 'x') != null;
    const open = node.firstLive() orelse return;
    // `%r{…}` needs its delimiters escaped inside.
    const delims: []const u8 = if (std.mem.startsWith(u8, open.text, "%r")) try std.mem.concat(t.arena, u8, &.{ open.text[2..], close.text[0..1] }) else "/";
    var tok = open.after();
    var depth: usize = 0;
    while (tok) |x| : (tok = x.after()) {
        if (x == close) break;
        switch (x.kind) {
            c.PM_TOKEN_EMBEXPR_BEGIN => depth += 1,
            c.PM_TOKEN_EMBEXPR_END => depth -|= 1,
            c.PM_TOKEN_STRING_CONTENT => if (depth == 0) try classesIn(t, x, extended, delims),
            else => {},
        }
    }
}

/// One-character classes and needless escapes in classes, in a regexp's text.
fn classesIn(t: *Tree, content: *Token, extended: bool, delims: []const u8) !void {
    const s = content.text;
    var out: std.ArrayList(u8) = .empty;
    var changed = false;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '\\' and i + 1 < s.len) {
            try out.appendSlice(t.arena, s[i .. i + 2]);
            i += 2;
            continue;
        }
        // `[\S]` → `\S`.
        if (s[i] == '[' and i + 3 < s.len and s[i + 1] == '\\' and s[i + 3] == ']' and s[i + 2] != 'b') {
            try out.appendSlice(t.arena, s[i + 1 .. i + 3]);
            changed = true;
            i += 4;
            continue;
        }
        // `[a]` → `a`, for a character that means itself outside a class.
        if (s[i] == '[' and i + 2 < s.len and s[i + 2] == ']' and s[i + 1] != '^') {
            const ch = s[i + 1];
            const meta = std.mem.indexOfScalar(u8, ".*+?()[]{}|^$\\/#", ch) != null;
            if (!meta and !(ch == ' ' and extended) and std.mem.indexOfScalar(u8, delims, ch) == null) {
                try out.append(t.arena, ch);
                changed = true;
                i += 3;
                continue;
            }
        }
        // A longer class: escapes it doesn't need go (`[^\(]` → `[^(]`).
        if (s[i] == '[') {
            try out.append(t.arena, '[');
            i += 1;
            var first = true;
            while (i < s.len and (s[i] != ']' or first)) : (first = false) {
                if (s[i] == '[') {
                    // A nested class or POSIX bracket: leave the rest alone.
                    const end = std.mem.indexOfScalarPos(u8, s, i, ']') orelse s.len - 1;
                    try out.appendSlice(t.arena, s[i .. end + 1]);
                    i = end + 1;
                    continue;
                }
                if (s[i] == '\\' and i + 1 < s.len) {
                    if (std.mem.indexOfScalar(u8, "().*+?{}|$", s[i + 1]) != null and std.mem.indexOfScalar(u8, delims, s[i + 1]) == null) {
                        try out.append(t.arena, s[i + 1]);
                        changed = true;
                    } else try out.appendSlice(t.arena, s[i .. i + 2]);
                    i += 2;
                    continue;
                }
                try out.append(t.arena, s[i]);
                i += 1;
            }
            if (i < s.len) {
                try out.append(t.arena, ']');
                i += 1;
            }
            continue;
        }
        try out.append(t.arena, s[i]);
        i += 1;
    }
    if (!changed) return;
    content.text = out.items;
    t.changed(content.node);
}

/// `\"` in a heredoc that interpolates is just `"`.
fn heredocEscapes(t: *Tree, node: *Node) !void {
    if (node.kind != c.PM_STRING_NODE and node.kind != c.PM_INTERPOLATED_STRING_NODE) return;
    const open = node.firstLive() orelse return;
    if (std.mem.indexOfScalar(u8, open.text, '\'') != null) return;
    var tok = t.from(node.body_start);
    while (tok) |x| : (tok = x.next) {
        if (x.pos >= node.body_end) break;
        if (x.deleted or x.kind != c.PM_TOKEN_STRING_CONTENT) continue;
        if (x.node != node and (x.node.parent != node or x.node.kind != c.PM_STRING_NODE)) continue;
        if (std.mem.indexOf(u8, x.text, "\\\"") == null) continue;
        // Escapes pair up: `\\"` is a backslash, then a quote.
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < x.text.len) : (i += 1) {
            if (x.text[i] == '\\' and i + 1 < x.text.len) {
                if (x.text[i + 1] != '"') try out.append(t.arena, '\\');
                try out.append(t.arena, x.text[i + 1]);
                i += 1;
            } else try out.append(t.arena, x.text[i]);
        }
        x.text = out.items;
        t.rebuild = true;
    }
}
