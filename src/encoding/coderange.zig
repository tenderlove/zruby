const std = @import("std");
const Enc = @import("enc.zig").Enc;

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

pub fn scan(bytes: []const u8, enc: Enc) CodeRange {
    const i = searchNonAscii(bytes) orelse return .seven_bit;
    return switch (enc) {
        .ascii_8bit => .valid,
        .utf_8 => if (std.unicode.utf8ValidateSlice(bytes[i..])) .valid else .broken,
    };
}

const testing = std.testing;

test "searchNonAscii finds the first high byte across the word boundary" {
    try testing.expectEqual(null, searchNonAscii(""));
    try testing.expectEqual(null, searchNonAscii("plain ascii, rather a lot of it"));
    try testing.expectEqual(0, searchNonAscii("\x80abc"));
    // Past the first whole word, so the word loop has to break and hand off.
    try testing.expectEqual(20, searchNonAscii("aaaaaaaaaaaaaaaaaaaa\xffbbbb"));
    // In the tail the word loop never reaches.
    try testing.expectEqual(2, searchNonAscii("ab\xc3"));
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

test "binary takes any byte and is 7-bit only without a high one" {
    try testing.expectEqual(CodeRange.seven_bit, scan("", .ascii_8bit));
    try testing.expectEqual(CodeRange.seven_bit, scan("ab", .ascii_8bit));
    try testing.expectEqual(CodeRange.valid, scan("ab\xff", .ascii_8bit));
}

test "a UTF-8 scan validates past a long ASCII prefix" {
    try testing.expectEqual(CodeRange.valid, scan("aaaaaaaaaaaaaaaaaaaa\xc3\xa9bbbb\xe6\xbc\xa2", .utf_8));
    try testing.expectEqual(CodeRange.broken, scan("aaaaaaaaaaaaaaaaaaaa\xc3\xa9bbbb\xe6\xbc", .utf_8));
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
