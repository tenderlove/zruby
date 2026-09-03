const std = @import("std");
const table = @import("table.zig");
const onig = @import("onig.zig");
const Index = table.Index;

pub const CodeRange = enum(u2) {
    unknown = 0,
    seven_bit = 1,
    valid = 2,
    broken = 3,
};

pub fn mix(a: CodeRange, b: CodeRange) CodeRange {
    if (a == .seven_bit) return b;
    if (a != .valid) return .unknown;
    if (b == .seven_bit) return .valid;
    return b;
}

const word = @sizeOf(usize);
const high_bits: usize = @bitCast(@as([word]u8, @splat(0x80)));

/// Index of the first byte with the high bit set
pub fn searchNonAscii(bytes: []const u8) ?usize {
    var i: usize = 0;
    while (i + word <= bytes.len) : (i += word) {
        if (@as(usize, @bitCast(bytes[i..][0..word].*)) & high_bits != 0) break;
    }
    while (i < bytes.len) : (i += 1) {
        if (bytes[i] & 0x80 != 0) return i;
    }
    return null;
}

pub fn scan(bytes: []const u8, idx: Index) CodeRange {
    const e = &table.entries[@backingInt(idx)];
    const enc = onig.encodingFor(idx).?;

    // Single-byte and never broken: only 7-bit vs valid is left, which is one
    // pass of `searchNonAscii` with no per-character work. US-ASCII is the one
    // single-byte encoding that rejects a byte.
    if (enc.max_enc_len == 1 and enc != &onig.OnigEncodingUS_ASCII) {
        // A dummy encoding is single-byte but not ASCII-compatible, so it
        // takes the other branch and can never answer 7-bit.
        if (!e.asciiCompatible()) return .valid;
        return if (searchNonAscii(bytes) == null) .seven_bit else .valid;
    }

    if (e.asciiCompatible()) {
        var i = searchNonAscii(bytes) orelse return .seven_bit;
        while (true) {
            switch (onig.preciseLen(enc, bytes[i..])) {
                .char => |n| i += n,
                // Invalid, or a character the string ends in the middle of.
                else => return .broken,
            }
            if (i == bytes.len) break;
            const j = searchNonAscii(bytes[i..]) orelse break;
            i += j;
        }
        return .valid;
    }

    var i: usize = 0;
    while (i < bytes.len) {
        switch (onig.preciseLen(enc, bytes[i..])) {
            .char => |n| i += n,
            else => return .broken,
        }
    }
    return .valid;
}

const testing = std.testing;

test "searchNonAscii finds the first high byte across the word boundary" {
    try testing.expectEqual(@as(?usize, null), searchNonAscii(""));
    try testing.expectEqual(@as(?usize, null), searchNonAscii("plain ascii, rather a lot of it"));
    try testing.expectEqual(@as(?usize, 0), searchNonAscii("\x80abc"));
    // Past the first whole word, so the word loop has to break and hand off.
    try testing.expectEqual(@as(?usize, 20), searchNonAscii("aaaaaaaaaaaaaaaaaaaa\xffbbbb"));
    // In the tail the word loop never reaches.
    try testing.expectEqual(@as(?usize, 2), searchNonAscii("ab\xc3"));
}

test "UTF-8 rejects what Table 3-7 rejects" {
    try testing.expectEqual(CodeRange.seven_bit, scan("hello", .utf_8));
    try testing.expectEqual(CodeRange.valid, scan("caf\xc3\xa9", .utf_8));
    try testing.expectEqual(CodeRange.valid, scan("\xf4\x8f\xbf\xbf", .utf_8)); // U+10FFFF
    try testing.expectEqual(CodeRange.broken, scan("\xc0\xaf", .utf_8)); // overlong '/'
    try testing.expectEqual(CodeRange.broken, scan("\xe0\x80\xaf", .utf_8)); // overlong
    try testing.expectEqual(CodeRange.broken, scan("\xed\xa0\x80", .utf_8)); // U+D800 surrogate
    try testing.expectEqual(CodeRange.broken, scan("\xf4\x90\x80\x80", .utf_8)); // > U+10FFFF
    try testing.expectEqual(CodeRange.broken, scan("\xc3", .utf_8)); // truncated
    try testing.expectEqual(CodeRange.broken, scan("\x80", .utf_8)); // stray continuation
    try testing.expectEqual(CodeRange.broken, scan("caf\xc3", .utf_8)); // truncated at the end
}

test "the empty string is 7-bit in every ASCII-compatible encoding" {
    for (table.entries, 0..) |e, i| {
        const idx: Index = @fromBackingInt(@as(u8, @intCast(i)));
        try testing.expectEqual(
            if (e.asciiCompatible()) CodeRange.seven_bit else CodeRange.valid,
            scan("", idx),
        );
    }
}

test "US-ASCII is the one single-byte encoding a high byte can break" {
    try testing.expectEqual(CodeRange.seven_bit, scan("abc", .us_ascii));
    try testing.expectEqual(CodeRange.broken, scan("ab\xff", .us_ascii));
    // ASCII-8BIT and the rest of the single-byte encodings take any byte.
    try testing.expectEqual(CodeRange.valid, scan("ab\xff", .ascii_8bit));
    try testing.expectEqual(CodeRange.valid, scan("ab\xff", .iso_8859_1));
    try testing.expectEqual(CodeRange.seven_bit, scan("ab", .iso_8859_1));
}

test "a dummy encoding is always valid and never 7-bit" {
    try testing.expectEqual(CodeRange.valid, scan("abc", .iso_2022_jp));
    try testing.expectEqual(CodeRange.valid, scan("", .iso_2022_jp));
}

test "a replica decodes as its base, however deep the chain" {
    // UTF8-MAC -> UTF-8, so it validates rather than passing bytes through.
    try testing.expectEqual(CodeRange.valid, scan("caf\xc3\xa9", .utf8_mac));
    try testing.expectEqual(CodeRange.broken, scan("\xed\xa0\x80", .utf8_mac));
    // GB12345 -> GB2312 -> EUC-KR, two links.
    try testing.expectEqual(onig.encodingFor(.euc_kr), onig.encodingFor(.gb12345));
    try testing.expectEqual(CodeRange.valid, scan("\xb0\xa1", .gb12345));
    // CP852 -> IBM852 -> ASCII-8BIT.
    try testing.expectEqual(onig.encodingFor(.ascii_8bit), onig.encodingFor(.cp852));
    try testing.expectEqual(CodeRange.valid, scan("\xff", .cp852));
}

test "a multi-byte scan resumes the word-at-a-time search after each character" {
    // Pure ASCII answers from the fast path in every encoding.
    try testing.expectEqual(CodeRange.seven_bit, scan("abc", .euc_jp));
    try testing.expectEqual(CodeRange.valid, scan("ab\xa4\xa2cd\xa4\xa4", .euc_jp));
    try testing.expectEqual(CodeRange.broken, scan("ab\xa4\x20", .euc_jp));
    // Not ASCII-compatible, so every character goes through the decoder.
    try testing.expectEqual(CodeRange.valid, scan("\x00a", .utf_16be));
    try testing.expectEqual(CodeRange.broken, scan("abc", .utf_16be)); // an odd byte over
}

test "every encoding scans a high byte without tripping the decoder assert" {
    for (table.entries, 0..) |_, i| {
        const idx: Index = @fromBackingInt(@as(u8, @intCast(i)));
        _ = scan("\xff\xfe\xa1\xa1\x80\x40", idx);
    }
}

test "mix combines two ranges the way concatenation does" {
    try testing.expectEqual(CodeRange.seven_bit, mix(.seven_bit, .seven_bit));
    try testing.expectEqual(CodeRange.valid, mix(.seven_bit, .valid));
    try testing.expectEqual(CodeRange.valid, mix(.valid, .seven_bit));
    try testing.expectEqual(CodeRange.valid, mix(.valid, .valid));
    try testing.expectEqual(CodeRange.broken, mix(.valid, .broken));
    // A broken left operand forces a rescan: its trailing bytes plus the right
    // operand's leading ones may well form a character.
    try testing.expectEqual(CodeRange.unknown, mix(.broken, .seven_bit));
    try testing.expectEqual(CodeRange.unknown, mix(.unknown, .valid));
}
