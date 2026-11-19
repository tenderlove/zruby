//! The bridge between zruby's encoding registry and Onigmo's `OnigEncodingType`
//! vtables. `rb_encoding` *is* `OnigEncodingType`, so the vendored `enc/*.c` are
//! the character tables for the whole runtime, not just for the regexp engine:
//! `String#upcase` and friends go through the `case_map` slot here.
const std = @import("std");
const table = @import("table.zig");

pub const c = @import("onigmo_c");

pub const Index = table.Index;

/// One `extern const` per vendored `enc/*.c`, minus the ones CRuby never
/// reaches: a file that defines more than one encoding only registers the
/// first, and its encdb emits `ENC_SET_BASE` for the rest, so `Big5-HKSCS`,
/// `Big5-UAO` and `EUC-CN` run on `Big5` and `EUC-KR`. Referencing a vtable we
/// do not compile is a link error, so this list and `addOnigmoSource` move
/// together.
pub extern const OnigEncodingASCII: c.OnigEncodingType;
pub extern const OnigEncodingUTF_8: c.OnigEncodingType;
pub extern const OnigEncodingUS_ASCII: c.OnigEncodingType;
pub extern const OnigEncodingBIG5: c.OnigEncodingType;
pub extern const OnigEncodingCESU_8: c.OnigEncodingType;
pub extern const OnigEncodingCP949: c.OnigEncodingType;
pub extern const OnigEncodingEmacs_Mule: c.OnigEncodingType;
pub extern const OnigEncodingEUC_JP: c.OnigEncodingType;
pub extern const OnigEncodingEUC_KR: c.OnigEncodingType;
pub extern const OnigEncodingEUC_TW: c.OnigEncodingType;
pub extern const OnigEncodingGB18030: c.OnigEncodingType;
pub extern const OnigEncodingGBK: c.OnigEncodingType;
pub extern const OnigEncodingISO_8859_1: c.OnigEncodingType;
pub extern const OnigEncodingISO_8859_2: c.OnigEncodingType;
pub extern const OnigEncodingISO_8859_3: c.OnigEncodingType;
pub extern const OnigEncodingISO_8859_4: c.OnigEncodingType;
pub extern const OnigEncodingISO_8859_5: c.OnigEncodingType;
pub extern const OnigEncodingISO_8859_6: c.OnigEncodingType;
pub extern const OnigEncodingISO_8859_7: c.OnigEncodingType;
pub extern const OnigEncodingISO_8859_8: c.OnigEncodingType;
pub extern const OnigEncodingISO_8859_9: c.OnigEncodingType;
pub extern const OnigEncodingISO_8859_10: c.OnigEncodingType;
pub extern const OnigEncodingISO_8859_11: c.OnigEncodingType;
pub extern const OnigEncodingISO_8859_13: c.OnigEncodingType;
pub extern const OnigEncodingISO_8859_14: c.OnigEncodingType;
pub extern const OnigEncodingISO_8859_15: c.OnigEncodingType;
pub extern const OnigEncodingISO_8859_16: c.OnigEncodingType;
pub extern const OnigEncodingKOI8_R: c.OnigEncodingType;
pub extern const OnigEncodingKOI8_U: c.OnigEncodingType;
pub extern const OnigEncodingShift_JIS: c.OnigEncodingType;
pub extern const OnigEncodingUTF_16BE: c.OnigEncodingType;
pub extern const OnigEncodingUTF_16LE: c.OnigEncodingType;
pub extern const OnigEncodingUTF_32BE: c.OnigEncodingType;
pub extern const OnigEncodingUTF_32LE: c.OnigEncodingType;
pub extern const OnigEncodingWindows_31J: c.OnigEncodingType;
pub extern const OnigEncodingWindows_1250: c.OnigEncodingType;
pub extern const OnigEncodingWindows_1251: c.OnigEncodingType;
pub extern const OnigEncodingWindows_1252: c.OnigEncodingType;
pub extern const OnigEncodingWindows_1253: c.OnigEncodingType;
pub extern const OnigEncodingWindows_1254: c.OnigEncodingType;
pub extern const OnigEncodingWindows_1257: c.OnigEncodingType;

/// The encodings that have a vtable of their own. A replica or a dummy is not
/// here; `encodingFor` walks it to its base, which is what `ENC_REPLICATE` does
/// on the C side.
fn ownVtable(idx: Index) ?*const c.OnigEncodingType {
    return switch (idx) {
        .ascii_8bit => &OnigEncodingASCII,
        .utf_8 => &OnigEncodingUTF_8,
        .us_ascii => &OnigEncodingUS_ASCII,
        .big5 => &OnigEncodingBIG5,
        .cesu_8 => &OnigEncodingCESU_8,
        .cp949 => &OnigEncodingCP949,
        .emacs_mule => &OnigEncodingEmacs_Mule,
        .euc_jp => &OnigEncodingEUC_JP,
        .euc_kr => &OnigEncodingEUC_KR,
        .euc_tw => &OnigEncodingEUC_TW,
        .gb18030 => &OnigEncodingGB18030,
        .gbk => &OnigEncodingGBK,
        .iso_8859_1 => &OnigEncodingISO_8859_1,
        .iso_8859_2 => &OnigEncodingISO_8859_2,
        .iso_8859_3 => &OnigEncodingISO_8859_3,
        .iso_8859_4 => &OnigEncodingISO_8859_4,
        .iso_8859_5 => &OnigEncodingISO_8859_5,
        .iso_8859_6 => &OnigEncodingISO_8859_6,
        .iso_8859_7 => &OnigEncodingISO_8859_7,
        .iso_8859_8 => &OnigEncodingISO_8859_8,
        .iso_8859_9 => &OnigEncodingISO_8859_9,
        .iso_8859_10 => &OnigEncodingISO_8859_10,
        .iso_8859_11 => &OnigEncodingISO_8859_11,
        .iso_8859_13 => &OnigEncodingISO_8859_13,
        .iso_8859_14 => &OnigEncodingISO_8859_14,
        .iso_8859_15 => &OnigEncodingISO_8859_15,
        .iso_8859_16 => &OnigEncodingISO_8859_16,
        .koi8_r => &OnigEncodingKOI8_R,
        .koi8_u => &OnigEncodingKOI8_U,
        .shift_jis => &OnigEncodingShift_JIS,
        .utf_16be => &OnigEncodingUTF_16BE,
        .utf_16le => &OnigEncodingUTF_16LE,
        .utf_32be => &OnigEncodingUTF_32BE,
        .utf_32le => &OnigEncodingUTF_32LE,
        .windows_31j => &OnigEncodingWindows_31J,
        .windows_1250 => &OnigEncodingWindows_1250,
        .windows_1251 => &OnigEncodingWindows_1251,
        .windows_1252 => &OnigEncodingWindows_1252,
        .windows_1253 => &OnigEncodingWindows_1253,
        .windows_1254 => &OnigEncodingWindows_1254,
        .windows_1257 => &OnigEncodingWindows_1257,
        else => null,
    };
}

/// The Onigmo vtable for `idx`, following the replica chain. Every registered
/// encoding resolves — a stateful one like ISO-2022-JP is a dummy whose chain
/// ends at ASCII-8BIT — so the only null is an out-of-range index, and callers
/// that got their index from a live `Value` unwrap it. `regexp.zig` holds the
/// registry to that with a test over all of it.
pub fn encodingFor(idx: Index) ?*const c.OnigEncodingType {
    var cur = idx;
    // Bounded by the registry size: a base chain cannot be longer than that
    // without a cycle, and a cycle would be a bug in the generated table.
    for (0..table.entries.len) |_| {
        if (@backingInt(cur) >= table.entries.len) return null;
        if (ownVtable(cur)) |v| return v;
        cur = table.entries[@backingInt(cur)].base orelse return null;
    }
    return null;
}

var initialized = false;

/// Register the encodings with Onigmo. Every `Runtime` calls this at bootstrap;
/// Onigmo's state is process-wide, so only the first call does the work. There
/// is deliberately no teardown — `onig_end` would pull the property tables out
/// from under any other live `Runtime`, and the leak is a few kilobytes at exit.
pub fn init() void {
    if (initialized) return;
    initialized = true;
    // Only the ASCII-compatible defaults need registering: `onig_initialize`
    // just records them for `onig_new`'s default encoding, and every other
    // vtable is reached through `encodingFor`.
    var encs = [_]c.OnigEncoding{
        @constCast(&OnigEncodingUTF_8),
        @constCast(&OnigEncodingASCII),
        @constCast(&OnigEncodingUS_ASCII),
    };
    if (c.onig_initialize(&encs, encs.len) != 0) @panic("onig_initialize failed");
}

/// `String#upcase`, `#downcase`, `#capitalize`, `#swapcase`, and case folding.
pub const Op = enum { upcase, downcase, capitalize, swapcase, downcase_fold };

pub const Error = error{
    /// The string is not valid in its encoding. Ruby raises
    /// `ArgumentError: input string invalid`.
    InvalidByteSequence,
    /// No vtable for this encoding, which `encoding.isValid` should have caught.
    UnknownEncoding,
    OutOfMemory,
};

// `onigmo.h:114-127`. translate-c drops these, so they are spelled out here.
const case_upcase: c.OnigCaseFoldType = 1 << 13;
const case_downcase: c.OnigCaseFoldType = 1 << 14;
const case_titlecase: c.OnigCaseFoldType = 1 << 15;
const case_fold: c.OnigCaseFoldType = 1 << 19;

/// Extra room per pass, so a one-character tail that expands still fits.
/// CRuby's `CASE_MAPPING_ADDITIONAL_LENGTH` (`string.c:8389`).
const additional_length = 20;

/// Case-map `bytes` in `idx` into `out`, and say whether the result differs.
/// `out` is appended to, not cleared. This is `rb_str_casemap` (`string.c:8421`):
/// the vtable consumes as much of the input as fits the buffer we hand it and
/// says how far it got, so a short buffer means another pass, not an error.
pub fn caseMap(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    bytes: []const u8,
    idx: Index,
    op: Op,
) Error!bool {
    if (bytes.len == 0) return false;
    const enc = encodingFor(idx) orelse return error.UnknownEncoding;
    const map = enc.case_map orelse return error.UnknownEncoding;

    // Carried across passes: the vtable clears TITLECASE once it has written the
    // first character, which is how `capitalize` downcases the rest.
    var flags: c.OnigCaseFoldType = switch (op) {
        .upcase => case_upcase,
        .downcase => case_downcase,
        .capitalize => case_upcase | case_titlecase,
        .swapcase => case_upcase | case_downcase,
        .downcase_fold => case_downcase | case_fold,
    };

    const start = out.items.len;
    var p: [*]const u8 = bytes.ptr;
    const end: [*]const u8 = bytes.ptr + bytes.len;
    var pass: usize = 0;
    while (@intFromPtr(p) < @intFromPtr(end)) {
        pass += 1;
        const left = @intFromPtr(end) - @intFromPtr(p);
        // Same growth as CRuby: multiply by the pass number so a string that
        // expands a lot converges in a couple of passes instead of many.
        const capa = left * pass + additional_length;
        const at = out.items.len;
        try out.resize(gpa, at + capa);
        const written = map(
            &flags,
            @ptrCast(&p),
            end,
            out.items.ptr + at,
            out.items.ptr + at + capa,
            enc,
        );
        if (written < 0) {
            out.shrinkRetainingCapacity(start);
            return error.InvalidByteSequence;
        }
        out.shrinkRetainingCapacity(at + @as(usize, @intCast(written)));
    }
    return !std.mem.eql(u8, out.items[start..], bytes);
}

pub const MbcLen = union(enum) {
    /// A whole character, this many bytes wide.
    char: u8,
    /// A character that is fine so far but wants this many more bytes.
    needmore: u8,
    invalid,
};

/// Bytes in the character at the head of `bytes`, which must be non-empty.
/// This is the vtable's `precise_mbc_enc_len`, whose sign-packed return value
/// the `ONIGENC_MBCLEN_*` macros (`onigmo.h:346-355`) take apart.
pub fn preciseLen(enc: *const c.OnigEncodingType, bytes: []const u8) MbcLen {
    std.debug.assert(bytes.len > 0);
    const r = enc.precise_mbc_enc_len.?(bytes.ptr, bytes.ptr + bytes.len, enc);
    if (r > 0) return .{ .char = @intCast(r) };
    if (r == -1) return .invalid;
    return .{ .needmore = @intCast(-1 - r) };
}

pub fn mbcToCode(bytes: []const u8, idx: Index) Error!u32 {
    std.debug.assert(bytes.len > 0);
    if (table.entries[@intFromEnum(idx)].kind == .dummy) return bytes[0];
    const enc = encodingFor(idx) orelse return error.UnknownEncoding;
    switch (preciseLen(enc, bytes)) {
        .char => {},
        .needmore, .invalid => return error.InvalidByteSequence,
    }
    const fn_ptr = enc.mbc_to_code orelse return bytes[0];
    return fn_ptr(bytes.ptr, bytes.ptr + bytes.len, enc);
}

const testing = std.testing;

/// The length of the one character filling `bytes`, or the reason there is none.
fn only(bytes: []const u8, idx: Index) MbcLen {
    return preciseLen(encodingFor(idx).?, bytes);
}

test "a truncated character asks for more; a bad byte never will" {
    try testing.expectEqual(MbcLen{ .needmore = 2 }, only("\xe3", .utf_8));
    try testing.expectEqual(MbcLen{ .needmore = 1 }, only("\xe3\x81", .utf_8));
    try testing.expectEqual(MbcLen{ .char = 3 }, only("\xe3\x81\x82", .utf_8));
    // 0xc0 starts nothing at all, so no number of following bytes helps.
    try testing.expectEqual(MbcLen.invalid, only("\xc0", .utf_8));
    // A lead byte that is fine but a trail byte that is not.
    try testing.expectEqual(MbcLen.invalid, only("\xe3\x41", .utf_8));
}

test "the EUC family: 0x8e and 0x8f are the widening prefixes" {
    try testing.expectEqual(MbcLen{ .char = 1 }, only("A", .euc_jp));
    try testing.expectEqual(MbcLen{ .char = 2 }, only("\xa4\xa2", .euc_jp));
    try testing.expectEqual(MbcLen{ .char = 2 }, only("\x8e\xb1", .euc_jp)); // half-width katakana
    try testing.expectEqual(MbcLen{ .char = 3 }, only("\x8f\xa1\xa1", .euc_jp)); // JIS X 0212
    try testing.expectEqual(MbcLen.invalid, only("\xa4\x20", .euc_jp));
    // EUC-KR has neither prefix, and EUC-TW spends 0x8e on a 4-byte plane.
    try testing.expectEqual(MbcLen.invalid, only("\x8e\xb1", .euc_kr));
    try testing.expectEqual(MbcLen{ .char = 4 }, only("\x8e\xa2\xa1\xa1", .euc_tw));
    try testing.expectEqual(MbcLen.invalid, only("\x8e\xb1\xa1\xa1", .euc_tw)); // plane past 0xb0
}

test "Shift_JIS keeps half-width katakana as single bytes" {
    try testing.expectEqual(MbcLen{ .char = 1 }, only("\xb1", .shift_jis));
    try testing.expectEqual(MbcLen{ .char = 2 }, only("\x82\xa0", .shift_jis));
    try testing.expectEqual(MbcLen.invalid, only("\x80", .shift_jis));
    try testing.expectEqual(MbcLen.invalid, only("\x82\x7f", .shift_jis)); // 0x7f is not a trail
    // Windows-31J has its own vtable, and MacJapanese replicates Shift_JIS.
    try testing.expectEqual(only("\x82\xa0", .shift_jis), only("\x82\xa0", .windows_31j));
    try testing.expectEqual(only("\x82\xa0", .shift_jis), only("\x82\xa0", .macjapanese));
}

test "GB18030 switches to four bytes on a digit in the second position" {
    try testing.expectEqual(MbcLen{ .char = 2 }, only("\xb0\xa1", .gb18030));
    try testing.expectEqual(MbcLen{ .char = 4 }, only("\x81\x30\x81\x30", .gb18030));
    try testing.expectEqual(MbcLen{ .needmore = 2 }, only("\x81\x30", .gb18030));
    try testing.expectEqual(MbcLen.invalid, only("\x81\x30\x81\x41", .gb18030));
    // GBK is the two-byte subset, and gives 0x80 to the euro sign on its own.
    try testing.expectEqual(MbcLen{ .char = 1 }, only("\x80", .gbk));
    try testing.expectEqual(MbcLen.invalid, only("\x81\x30\x81\x30", .gbk));
}

test "Big5-HKSCS and Big5-UAO decode as plain Big5" {
    try testing.expectEqual(MbcLen{ .char = 2 }, only("\xa1\x40", .big5));
    // 0x87 leads a character in the HKSCS standard, and `big5.c` has a table
    // for it, but only the first encoding a file defines is ever registered.
    try testing.expectEqual(MbcLen.invalid, only("\x87\x40", .big5_hkscs));
    try testing.expectEqual(MbcLen.invalid, only("\x87\x40", .big5_uao));
    try testing.expectEqual(MbcLen{ .char = 2 }, only("\xa1\x40", .cp951)); // -> Big5-HKSCS
}

test "CESU-8 spells an astral character as a six-byte surrogate pair" {
    // U+10000 as UTF-16 surrogates D800 DC00, each in three bytes.
    try testing.expectEqual(MbcLen{ .char = 6 }, only("\xed\xa0\x80\xed\xb0\x80", .cesu_8));
    try testing.expectEqual(MbcLen{ .needmore = 3 }, only("\xed\xa0\x80", .cesu_8));
    // The same bytes are a lone surrogate to UTF-8, which rejects them, and the
    // four-byte UTF-8 form is what CESU-8 has no room for.
    try testing.expectEqual(MbcLen.invalid, only("\xed\xa0\x80", .utf_8));
    try testing.expectEqual(MbcLen{ .char = 4 }, only("\xf0\x90\x80\x80", .utf_8));
    try testing.expectEqual(MbcLen.invalid, only("\xf0\x90\x80\x80", .cesu_8));
}

test "UTF-16 and UTF-32 reject lone surrogates from either end" {
    try testing.expectEqual(MbcLen{ .char = 2 }, only("\x00A", .utf_16be));
    try testing.expectEqual(MbcLen{ .char = 4 }, only("\xd8\x00\xdc\x00", .utf_16be));
    try testing.expectEqual(MbcLen{ .needmore = 2 }, only("\xd8\x00", .utf_16be));
    try testing.expectEqual(MbcLen.invalid, only("\xdc\x00\xd8\x00", .utf_16be)); // low first
    try testing.expectEqual(MbcLen.invalid, only("\xd8\x00\x00A", .utf_16be)); // no low half
    // Little-endian reads the same units from the other byte of each pair.
    try testing.expectEqual(MbcLen{ .char = 4 }, only("\x00\xd8\x00\xdc", .utf_16le));
    try testing.expectEqual(MbcLen.invalid, only("\x00\xdc\x00\xd8", .utf_16le));

    try testing.expectEqual(MbcLen{ .char = 4 }, only("\x00\x10\xff\xff", .utf_32be)); // U+10FFFF
    try testing.expectEqual(MbcLen.invalid, only("\x00\x11\x00\x00", .utf_32be));
    try testing.expectEqual(MbcLen.invalid, only("\x00\x00\xd8\x00", .utf_32be));
    try testing.expectEqual(MbcLen{ .char = 4 }, only("\xff\xff\x10\x00", .utf_32le));
}

test "Emacs-Mule takes its length from the lead byte alone" {
    try testing.expectEqual(MbcLen{ .char = 2 }, only("\x81\xa0", .emacs_mule));
    try testing.expectEqual(MbcLen{ .char = 3 }, only("\x92\xa0\xa0", .emacs_mule));
    try testing.expectEqual(MbcLen{ .char = 3 }, only("\x9a\xe0\xa0", .emacs_mule));
    try testing.expectEqual(MbcLen{ .char = 4 }, only("\x9c\xf0\xa0\xa0", .emacs_mule));
    try testing.expectEqual(MbcLen{ .char = 4 }, only("\x9d\xf5\xa0\xa0", .emacs_mule));
    try testing.expectEqual(MbcLen.invalid, only("\x9c\xf5\xa0\xa0", .emacs_mule)); // 0x9d's range
    // stateless-ISO-2022-JP replicates Emacs-Mule rather than the dummy ISO-2022-JP.
    try testing.expectEqual(MbcLen{ .char = 2 }, only("\x81\xa0", .stateless_iso_2022_jp));
}

test "every single-byte encoding takes every byte, except US-ASCII" {
    for (0..table.entries.len) |i| {
        const idx: Index = @fromBackingInt(@as(u8, @intCast(i)));
        const enc = encodingFor(idx).?;
        if (enc.max_enc_len != 1) continue;
        const want: MbcLen = if (enc == &OnigEncodingUS_ASCII) .invalid else .{ .char = 1 };
        try testing.expectEqual(want, preciseLen(enc, "\xff"));
        try testing.expectEqual(MbcLen{ .char = 1 }, preciseLen(enc, "A"));
    }
}
