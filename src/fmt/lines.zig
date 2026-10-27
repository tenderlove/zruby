//! The live token stream's lines, for rules that look at neighbouring lines:
//! alignment, indentation, blank lines. Columns count characters in the live
//! tokens and gaps.

const std = @import("std");
const c = @import("prism_c");
const tree = @import("tree.zig");
const Token = tree.Token;
const Tree = tree.Tree;

pub const Kind = enum {
    blank,
    /// Only comments, `=begin` docs included.
    comment,
    /// Inside a heredoc body, a multi-line literal, or `__END__` data.
    literal,
    code,
};

pub const Lines = struct {
    toks: []*Token,
    /// The index in `toks` of the first token starting on each line.
    first: []u32,
    kinds: []Kind,

    pub fn init(arena: std.mem.Allocator, t: *const Tree) !Lines {
        var list: std.ArrayList(*Token) = .empty;
        var line: u32 = 0;
        var col: u32 = 0;
        var cur = t.head;
        while (cur) |tok| : (cur = tok.next) {
            if (tok.deleted) continue;
            for (tok.gap) |ch| {
                if (ch == '\n') {
                    line += 1;
                    col = 0;
                } else if (ch & 0xC0 != 0x80) {
                    col += 1;
                }
            }
            tok.line = line;
            tok.col = col;
            try list.append(arena, tok);
            for (tok.text) |ch| {
                if (ch == '\n') {
                    line += 1;
                    col = 0;
                } else if (ch & 0xC0 != 0x80) {
                    col += 1;
                }
            }
        }
        for (t.tail) |ch| {
            if (ch == '\n') line += 1;
        }
        const toks = list.items;
        const n: usize = line + 1;
        const first = try arena.alloc(u32, n + 1);
        const kinds = try arena.alloc(Kind, n);
        var self: Lines = .{ .toks = toks, .first = first, .kinds = kinds };
        var ti: usize = 0;
        for (0..n) |l| {
            while (ti < toks.len and toks[ti].line < l) ti += 1;
            first[l] = @intCast(ti);
        }
        first[n] = @intCast(toks.len);
        @memset(kinds, .blank);
        for (0..n) |l| {
            for (self.on(l)) |tok| switch (tok.kind) {
                c.PM_TOKEN_NEWLINE, c.PM_TOKEN_IGNORED_NEWLINE, c.PM_TOKEN_NEWLINE_TERMINATOR => {},
                c.PM_TOKEN_COMMENT, c.PM_TOKEN_EMBDOC_BEGIN, c.PM_TOKEN_EMBDOC_LINE, c.PM_TOKEN_EMBDOC_END => {
                    if (kinds[l] == .blank) kinds[l] = .comment;
                },
                else => kinds[l] = .code,
            };
        }
        // Lines a token runs onto, past its first, are literal; so are heredoc
        // bodies and what follows `__END__`.
        for (toks) |tok| {
            const nl = std.mem.indexOfScalar(u8, tok.text, '\n') orelse continue;
            if (tok.kind == c.PM_TOKEN___END__) {
                for (tok.line + 1..n) |l| kinds[l] = .literal;
                continue;
            }
            // A `%w` array's lines are code.
            if (tok.kind == c.PM_TOKEN_WORDS_SEP) continue;
            const ends_line = tok.text[tok.text.len - 1] == '\n';
            // A string's text running to a line's end leaves the next line's
            // indentation in the string too, its closer's included.
            const runs_on = ends_line and tok.kind == c.PM_TOKEN_STRING_CONTENT and
                if (tok.after()) |x| x.kind != c.PM_TOKEN_HEREDOC_END else false;
            if (nl + 1 >= tok.text.len and !runs_on) continue;
            var end_line: usize = tok.line;
            const body = tok.text[0 .. tok.text.len - @intFromBool(ends_line and !runs_on)];
            for (body) |ch| if (ch == '\n') {
                end_line += 1;
            };
            end_line = @min(end_line, n - 1);
            for (tok.line + 1..end_line + 1) |l| kinds[l] = .literal;
        }
        for (t.heredocs) |h| {
            var a: ?usize = null;
            var b: usize = 0;
            for (toks) |tok| {
                if (tok.pos >= h.body_start and tok.pos < h.body_end) {
                    if (a == null) a = tok.line;
                    var end_line: usize = tok.line;
                    const body = tok.text[0 .. tok.text.len - @intFromBool(tok.text.len > 0 and tok.text[tok.text.len - 1] == '\n')];
                    for (body) |ch| if (ch == '\n') {
                        end_line += 1;
                    };
                    b = @max(b, end_line);
                }
            }
            if (a) |start_line| {
                for (start_line..b + 1) |l| kinds[l] = .literal;
            }
        }
        return self;
    }

    pub fn count(self: *const Lines) usize {
        return self.kinds.len;
    }

    pub fn lineOf(_: *const Lines, tok: *const Token) usize {
        return tok.line;
    }

    /// The tokens that start on line `l`.
    pub fn on(self: *const Lines, l: usize) []*Token {
        return self.toks[self.first[l]..self.first[l + 1]];
    }

    /// The column of `tok`, in characters.
    pub fn column(_: *const Lines, tok: *const Token) u32 {
        return tok.col;
    }

    pub fn endColumn(_: *const Lines, tok: *const Token) u32 {
        return tok.col + chars(tok.text);
    }

    /// The column of the line's first token.
    pub fn indent(self: *const Lines, l: usize) u32 {
        const on_line = self.on(l);
        if (on_line.len == 0) return 0;
        return on_line[0].col;
    }

    pub fn kind(self: *const Lines, l: usize) Kind {
        return self.kinds[l];
    }
};

pub fn chars(text: []const u8) u32 {
    var n: u32 = 0;
    for (text) |ch| {
        if (ch & 0xC0 != 0x80) n += 1;
    }
    return n;
}

/// The part of a gap after its last newline.
pub fn indentation(gap: []const u8) []const u8 {
    const from = if (std.mem.lastIndexOfScalar(u8, gap, '\n')) |i| i + 1 else 0;
    return gap[from..];
}

/// Width of a gap's indentation, a tab counting two.
pub fn indentWidth(gap: []const u8) u32 {
    var w: u32 = 0;
    for (indentation(gap)) |ch| w += if (ch == '\t') 2 else 1;
    return w;
}
