//! The bridge between zruby's encoding registry and Onigmo's `OnigEncodingType`
//! vtables. `rb_encoding` *is* `OnigEncodingType`, so the vendored `enc/*.c` are
//! the character tables for the whole runtime, not just for the regexp engine:
//! `String#upcase` and friends go through the `case_map` slot here.
const std = @import("std");
const Enc = @import("enc.zig").Enc;

pub const c = @import("onigmo_c");

pub extern const OnigEncodingASCII: c.OnigEncodingType;
pub extern const OnigEncodingUTF_8: c.OnigEncodingType;

pub fn encodingFor(enc: Enc) *const c.OnigEncodingType {
    return switch (enc) {
        .ascii_8bit => &OnigEncodingASCII,
        .utf_8 => &OnigEncodingUTF_8,
    };
}

var initialized = false;

/// Register the encodings with Onigmo. Every `Runtime` calls this at bootstrap;
/// Onigmo's state is process-wide, so only the first call does the work. There
/// is deliberately no teardown — `onig_end` would pull the property tables out
/// from under any other live `Runtime`, and the leak is a few kilobytes at exit.
pub fn init() void {
    if (initialized) return;
    initialized = true;
    var encs = [_]c.OnigEncoding{
        @constCast(&OnigEncodingUTF_8),
        @constCast(&OnigEncodingASCII),
    };
    if (c.onig_initialize(&encs, encs.len) != 0) @panic("onig_initialize failed");
}

/// `String#upcase`, `#downcase`, `#capitalize`, `#swapcase`, and case folding.
pub const Op = enum { upcase, downcase, capitalize, swapcase, downcase_fold };

/// The language tailorings `String#upcase(:turkic, :lithuanian)` and friends take.
pub const Tailoring = struct { turkic: bool = false, lithuanian: bool = false };

pub const Error = error{
    /// The string is not valid in its encoding. Ruby raises
    /// `ArgumentError: input string invalid`.
    InvalidByteSequence,
    OutOfMemory,
};

// `onigmo.h:114-127`. translate-c drops these, so they are spelled out here.
const case_upcase: c.OnigCaseFoldType = 1 << 13;
const case_downcase: c.OnigCaseFoldType = 1 << 14;
const case_titlecase: c.OnigCaseFoldType = 1 << 15;
const case_fold: c.OnigCaseFoldType = 1 << 19;
const case_fold_turkish_azeri: c.OnigCaseFoldType = 1 << 20;
const case_fold_lithuanian: c.OnigCaseFoldType = 1 << 21;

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
    e: Enc,
    op: Op,
    tailoring: Tailoring,
) Error!bool {
    if (bytes.len == 0) return false;
    const enc = encodingFor(e);
    const map = enc.case_map.?;

    // Carried across passes: the vtable clears TITLECASE once it has written the
    // first character, which is how `capitalize` downcases the rest.
    var flags: c.OnigCaseFoldType = switch (op) {
        .upcase => case_upcase,
        .downcase => case_downcase,
        .capitalize => case_upcase | case_titlecase,
        .swapcase => case_upcase | case_downcase,
        .downcase_fold => case_downcase | case_fold,
    };
    if (tailoring.turkic) flags |= case_fold_turkish_azeri;
    if (tailoring.lithuanian) flags |= case_fold_lithuanian;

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

pub fn mbcToCode(bytes: []const u8, e: Enc) Error!u32 {
    std.debug.assert(bytes.len > 0);
    const enc = encodingFor(e);
    switch (preciseLen(enc, bytes)) {
        .char => {},
        .needmore, .invalid => return error.InvalidByteSequence,
    }
    const fn_ptr = enc.mbc_to_code orelse return bytes[0];
    return fn_ptr(bytes.ptr, bytes.ptr + bytes.len, enc);
}

const testing = std.testing;

/// The length of the one character filling `bytes`, or the reason there is none.
fn only(bytes: []const u8, e: Enc) MbcLen {
    return preciseLen(encodingFor(e), bytes);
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

test "binary takes every byte as one character" {
    try testing.expectEqual(MbcLen{ .char = 1 }, only("\xff", .ascii_8bit));
    try testing.expectEqual(MbcLen{ .char = 1 }, only("A", .ascii_8bit));
}
