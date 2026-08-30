const std = @import("std");
const table = @import("table.zig");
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

pub const Decode = union(enum) {
    len: u8,
    broken,
    unsupported,
};

fn decoderFor(idx: Index) Index {
    var i = idx;
    while (table.entries[@backingInt(i)].kind != .real) {
        i = table.entries[@backingInt(i)].base orelse return i;
    }
    return i;
}

fn decode(bytes: []const u8, dec: Index) Decode {
    return switch (dec) {
        .us_ascii => if (bytes[0] & 0x80 != 0) .broken else .{ .len = 1 },
        .utf_8 => utf8(bytes),
        else => if (table.entries[@backingInt(dec)].max_len == 1)
            .{ .len = 1 }
        else
            .unsupported,
    };
}

fn utf8(bytes: []const u8) Decode {
    const b = bytes[0];
    if (b < 0x80) return .{ .len = 1 };
    // `.{ length, second-byte low, second-byte high }`
    const spec: [3]u8 = switch (b) {
        0xc2...0xdf => .{ 2, 0x80, 0xbf },
        0xe0 => .{ 3, 0xa0, 0xbf },
        0xed => .{ 3, 0x80, 0x9f },
        0xe1...0xec, 0xee, 0xef => .{ 3, 0x80, 0xbf },
        0xf0 => .{ 4, 0x90, 0xbf },
        0xf4 => .{ 4, 0x80, 0x8f },
        0xf1...0xf3 => .{ 4, 0x80, 0xbf },
        else => return .broken,
    };
    if (bytes.len < spec[0]) return .broken;
    if (bytes[1] < spec[1] or bytes[1] > spec[2]) return .broken;
    for (bytes[2..spec[0]]) |c| if (c & 0xc0 != 0x80) return .broken;
    return .{ .len = spec[0] };
}

pub fn scan(bytes: []const u8, idx: Index) ?CodeRange {
    const e = &table.entries[@backingInt(idx)];
    const dec = decoderFor(idx);

    // Single-byte and never broken: only 7-bit vs valid is left, which is one
    // pass of `searchNonAscii` with no per-character work.
    if (dec != .us_ascii and table.entries[@backingInt(dec)].max_len == 1) {
        // A dummy encoding is single-byte but not ASCII-compatible, so CRuby's
        // scan takes its non-compatible branch and can never answer 7-bit.
        if (!e.asciiCompatible()) return .valid;
        return if (searchNonAscii(bytes) == null) .seven_bit else .valid;
    }

    if (e.asciiCompatible()) {
        var i = searchNonAscii(bytes) orelse return .seven_bit;
        while (true) {
            switch (decode(bytes[i..], dec)) {
                .broken => return .broken,
                .unsupported => return null,
                .len => |n| i += n,
            }
            if (i == bytes.len) break;
            const j = searchNonAscii(bytes[i..]) orelse break;
            i += j;
        }
        return .valid;
    }

    var i: usize = 0;
    while (i < bytes.len) {
        switch (decode(bytes[i..], dec)) {
            .broken => return .broken,
            .unsupported => return null,
            .len => |n| i += n,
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
    try testing.expectEqual(CodeRange.seven_bit, scan("hello", .utf_8).?);
    try testing.expectEqual(CodeRange.valid, scan("caf\xc3\xa9", .utf_8).?);
    try testing.expectEqual(CodeRange.valid, scan("\xf4\x8f\xbf\xbf", .utf_8).?); // U+10FFFF
    try testing.expectEqual(CodeRange.broken, scan("\xc0\xaf", .utf_8).?); // overlong '/'
    try testing.expectEqual(CodeRange.broken, scan("\xe0\x80\xaf", .utf_8).?); // overlong
    try testing.expectEqual(CodeRange.broken, scan("\xed\xa0\x80", .utf_8).?); // U+D800 surrogate
    try testing.expectEqual(CodeRange.broken, scan("\xf4\x90\x80\x80", .utf_8).?); // > U+10FFFF
    try testing.expectEqual(CodeRange.broken, scan("\xc3", .utf_8).?); // truncated
    try testing.expectEqual(CodeRange.broken, scan("\x80", .utf_8).?); // stray continuation
    try testing.expectEqual(CodeRange.broken, scan("caf\xc3", .utf_8).?); // truncated at the end
}

test "the empty string is 7-bit in every ASCII-compatible encoding" {
    for (table.entries, 0..) |e, i| {
        const idx: Index = @fromBackingInt(@as(u8, @intCast(i)));
        const cr = scan("", idx) orelse return error.EmptyStringDidNotScan;
        try testing.expectEqual(if (e.asciiCompatible()) CodeRange.seven_bit else CodeRange.valid, cr);
    }
}

test "US-ASCII is the one single-byte encoding a high byte can break" {
    try testing.expectEqual(CodeRange.seven_bit, scan("abc", .us_ascii).?);
    try testing.expectEqual(CodeRange.broken, scan("ab\xff", .us_ascii).?);
    // ASCII-8BIT and the rest of the single-byte encodings take any byte.
    try testing.expectEqual(CodeRange.valid, scan("ab\xff", .ascii_8bit).?);
    try testing.expectEqual(CodeRange.valid, scan("ab\xff", .iso_8859_1).?);
    try testing.expectEqual(CodeRange.seven_bit, scan("ab", .iso_8859_1).?);
}

test "a dummy encoding is always valid and never 7-bit" {
    try testing.expectEqual(CodeRange.valid, scan("abc", .iso_2022_jp).?);
    try testing.expectEqual(CodeRange.valid, scan("", .iso_2022_jp).?);
}

test "a replica decodes as its base, however deep the chain" {
    // UTF8-MAC -> UTF-8, so it validates rather than passing bytes through.
    try testing.expectEqual(CodeRange.valid, scan("caf\xc3\xa9", .utf8_mac).?);
    try testing.expectEqual(CodeRange.broken, scan("\xed\xa0\x80", .utf8_mac).?);
    // GB12345 -> GB2312 -> EUC-KR, two links, and EUC-KR has no decoder yet.
    try testing.expectEqual(Index.euc_kr, decoderFor(.gb12345));
    // CP852 -> IBM852 -> ASCII-8BIT, which does.
    try testing.expectEqual(Index.ascii_8bit, decoderFor(.cp852));
    try testing.expectEqual(CodeRange.valid, scan("\xff", .cp852).?);
}

test "an unimplemented decoder is only reached once a high byte is" {
    // Pure ASCII answers in every encoding, so `==` and `hash` never hit the wall.
    try testing.expectEqual(CodeRange.seven_bit, scan("abc", .euc_jp).?);
    try testing.expectEqual(@as(?CodeRange, null), scan("ab\xa4\xa2", .euc_jp));
    // Not ASCII-compatible, so there is no fast path to answer from.
    try testing.expectEqual(@as(?CodeRange, null), scan("ab", .utf_16be));
}

test "mix matches ENC_CODERANGE_AND" {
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
