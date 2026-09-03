const std = @import("std");
const table = @import("table.zig");
const onig = @import("onig.zig");
const coderange = @import("coderange.zig");
const CodeRange = coderange.CodeRange;
const Index = table.Index;

pub const Walker = struct {
    enc: *const onig.c.OnigEncodingType,
    min_len: u8,
    single: bool,
    fixed: bool,
    ascii_compatible: bool,

    pub fn init(idx: Index, cr: CodeRange) Walker {
        // A replica has no tables of its own, so `encodingFor` hands back its
        // base's vtable — however deep the chain.
        const enc = onig.encodingFor(idx).?;
        return .{
            .enc = enc,
            .min_len = @intCast(enc.min_enc_len),
            .single = cr == .seven_bit or enc.max_enc_len == 1,
            .fixed = enc.min_enc_len == enc.max_enc_len,
            // Onigmo has no notion of a dummy encoding, so this one stays with
            // zruby's registry.
            .ascii_compatible = table.entries[@backingInt(idx)].asciiCompatible(),
        };
    }

    /// Bytes in the character at the head of `bytes`, which must be non-empty.
    /// Never zero, and an invalid byte counts as one character, so a walk over
    /// a broken string still terminates and still has a length.
    pub fn charLen(self: Walker, bytes: []const u8) usize {
        if (self.single) return 1;
        return switch (onig.preciseLen(self.enc, bytes)) {
            .char => |n| n,
            else => @min(self.min_len, bytes.len),
        };
    }

    /// How many characters `bytes` holds.
    pub fn count(self: Walker, bytes: []const u8) usize {
        if (self.single) return bytes.len;
        // A trailing partial unit still counts as a character.
        if (self.fixed) return (bytes.len + self.min_len - 1) / self.min_len;

        var i: usize = 0;
        var n: usize = 0;
        while (i < bytes.len) {
            if (self.ascii_compatible and bytes[i] < 0x80) {
                const j = coderange.searchNonAscii(bytes[i..]) orelse return n + (bytes.len - i);
                i += j;
                n += j;
            }
            i += self.charLen(bytes[i..]);
            n += 1;
        }
        return n;
    }

    /// Byte offset where character `n` starts, or `bytes.len` when there are
    /// fewer than `n` characters.
    pub fn offsetOf(self: Walker, bytes: []const u8, n: usize) usize {
        if (self.single) return @min(n, bytes.len);
        if (self.fixed) return @min(n *| self.min_len, bytes.len);

        var i: usize = 0;
        var left = n;
        while (left > 0 and i < bytes.len) {
            if (self.ascii_compatible and bytes[i] < 0x80) {
                // At most `left` characters are still wanted, so the search can
                // stop there rather than at the end of the string.
                const limit = @min(bytes.len, i + left);
                const j = coderange.searchNonAscii(bytes[i..limit]) orelse return limit;
                i += j;
                left -= j;
                if (left == 0) return i;
            }
            i += self.charLen(bytes[i..]);
            left -= 1;
        }
        return i;
    }
};

const testing = std.testing;

fn walk(idx: Index, cr: CodeRange) Walker {
    return Walker.init(idx, cr);
}

test "a 7-bit string is one byte per character" {
    const w = walk(.utf_8, .seven_bit);
    try testing.expectEqual(@as(usize, 5), w.count("hello"));
    try testing.expectEqual(@as(usize, 3), w.offsetOf("hello", 3));
    try testing.expectEqual(@as(usize, 5), w.offsetOf("hello", 99));
}

test "a multi-byte string counts characters, not bytes" {
    const w = walk(.utf_8, .valid);
    // "aé漢" — one, two and three bytes.
    const s = "a\xc3\xa9\xe6\xbc\xa2";
    try testing.expectEqual(@as(usize, 6), s.len);
    try testing.expectEqual(@as(usize, 3), w.count(s));
    try testing.expectEqual(@as(usize, 0), w.offsetOf(s, 0));
    try testing.expectEqual(@as(usize, 1), w.offsetOf(s, 1));
    try testing.expectEqual(@as(usize, 3), w.offsetOf(s, 2));
    try testing.expectEqual(@as(usize, 6), w.offsetOf(s, 3));
    try testing.expectEqual(@as(usize, 6), w.offsetOf(s, 4));
}

test "the ASCII shortcut lands on the same offsets as a character walk" {
    const w = walk(.utf_8, .valid);
    // Long enough that the word-at-a-time search runs, with a multi-byte
    // character on either side of it.
    const s = "\xc3\xa9" ++ "abcdefghijklmnopqrstuvwxyz" ++ "\xc3\xa9" ++ "tail";
    try testing.expectEqual(@as(usize, 32), w.count(s));
    var off: usize = 0;
    for (0..w.count(s)) |i| {
        try testing.expectEqual(off, w.offsetOf(s, i));
        off += w.charLen(s[off..]);
    }
    try testing.expectEqual(s.len, off);
}

test "a broken string counts each bad byte as a character" {
    const w = walk(.utf_8, .broken);
    // A stray continuation byte, then a truncated two-byte character.
    try testing.expectEqual(@as(usize, 3), w.count("a\x80\xc3"));
    try testing.expectEqual(@as(usize, 1), w.offsetOf("a\x80\xc3", 1));
    try testing.expectEqual(@as(usize, 2), w.offsetOf("a\x80\xc3", 2));
}

test "a fixed-width encoding is arithmetic, and rounds a partial unit up" {
    const w = walk(.utf_32be, .valid);
    try testing.expectEqual(@as(usize, 2), w.count("\x00\x00\x00a\x00\x00\x00b"));
    try testing.expectEqual(@as(usize, 4), w.offsetOf("\x00\x00\x00a\x00\x00\x00b", 1));
    // Three bytes is still one character, the way `String#length` reports it.
    try testing.expectEqual(@as(usize, 1), w.count("\x00\x00\x00"));

    // UTF-16 is not fixed width: a surrogate pair is one character of four bytes.
    const u = walk(.utf_16be, .valid);
    try testing.expectEqual(@as(usize, 1), u.count("\xd8\x00\xdc\x00"));
    try testing.expectEqual(@as(usize, 2), u.count("\x00a\x00b"));
}

test "a dummy encoding is single-byte, however wide its base looks" {
    const w = walk(.iso_2022_jp, .valid);
    try testing.expectEqual(@as(usize, 5), w.count("\x1b$B$\""));
}
