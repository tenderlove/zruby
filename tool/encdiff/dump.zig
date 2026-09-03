//! Dumps, per encoding and sequence length, how many byte sequences form
//! exactly one character, plus a hash of the accepted set. `oracle.rb` prints
//! the same thing from a real CRuby, so the two outputs diff.
//!
//!     zig build encdiff && ./zig-out/bin/encdiff 2>/tmp/zig.txt
//!     ruby tool/encdiff/oracle.rb >/tmp/ruby.txt      # about 90 seconds
//!     diff /tmp/ruby.txt /tmp/zig.txt
//!
//! It is a maintainer step, not part of `zig build`: it needs a CRuby on
//! `PATH`, and the Ruby side dominates the runtime. What it checks is no longer
//! the decoders — those are the vendored `enc/*.c` now — but the wiring:
//! whether `encodingFor` hands each `table.Index` the same vtable CRuby's
//! registry would. That is where the mistakes are, `Big5-HKSCS` being the one
//! that has already bitten.

const std = @import("std");
const onig = @import("enc");

/// Every encoding with a vtable of its own, by the name CRuby knows it by,
/// plus two single-byte ones to keep the trivial path honest.
const encs = [_]struct { onig.Index, []const u8 }{
    .{ .utf_8, "UTF-8" },           .{ .big5, "Big5" },
    .{ .big5_hkscs, "Big5-HKSCS" }, .{ .big5_uao, "Big5-UAO" },
    .{ .cesu_8, "CESU-8" },         .{ .cp949, "CP949" },
    .{ .emacs_mule, "Emacs-Mule" }, .{ .euc_jp, "EUC-JP" },
    .{ .euc_kr, "EUC-KR" },         .{ .euc_tw, "EUC-TW" },
    .{ .gb18030, "GB18030" },       .{ .gbk, "GBK" },
    .{ .shift_jis, "Shift_JIS" },   .{ .windows_31j, "Windows-31J" },
    .{ .utf_16be, "UTF-16BE" },     .{ .utf_16le, "UTF-16LE" },
    .{ .utf_32be, "UTF-32BE" },     .{ .utf_32le, "UTF-32LE" },
    .{ .us_ascii, "US-ASCII" },     .{ .ascii_8bit, "ASCII-8BIT" },
    .{ .iso_8859_1, "ISO-8859-1" },
};

// Every range endpoint that appears in any decoder, and one byte either side.
const alpha = [_]u8{
    0x00, 0x30, 0x39, 0x3f, 0x40, 0x41, 0x5a, 0x61, 0x7a, 0x7e, 0x7f,
    0x80, 0x81, 0x8e, 0x8f, 0x90, 0x99, 0x9c, 0x9f, 0xa0, 0xa1, 0xaf,
    0xb0, 0xbf, 0xc2, 0xdf, 0xe0, 0xed, 0xef, 0xf0, 0xf4, 0xfc, 0xfe,
    0xff,
};

/// One character exactly filling the slice.
fn one(bytes: []const u8, enc: *const onig.c.OnigEncodingType) bool {
    return switch (onig.preciseLen(enc, bytes)) {
        .char => |n| n == bytes.len,
        else => false,
    };
}

pub fn main() !void {
    for (encs) |e| {
        const idx, const name = e;
        const dec = onig.encodingFor(idx).?;
        var seq: [6]u8 = undefined;

        // Every one- and two-byte sequence.
        inline for (.{ 1, 2 }) |n| {
            var count: usize = 0;
            var h: u64 = 0xcbf29ce484222325;
            var i: usize = 0;
            while (i < (@as(usize, 1) << (8 * n))) : (i += 1) {
                for (0..n) |k| seq[k] = @truncate(i >> @intCast(8 * (n - 1 - k)));
                if (one(seq[0..n], dec)) {
                    count += 1;
                    for (seq[0..n]) |b| h = (h ^ b) *% 0x100000001b3;
                }
            }
            std.debug.print("{s} len{d} full {d} {x}\n", .{ name, n, count, h });
        }

        // Three and four bytes over the boundary alphabet.
        inline for (.{ 3, 4 }) |n| {
            var count: usize = 0;
            var h: u64 = 0xcbf29ce484222325;
            var i: usize = 0;
            const total = std.math.pow(usize, alpha.len, n);
            while (i < total) : (i += 1) {
                var r = i;
                for (0..n) |k| {
                    seq[n - 1 - k] = alpha[r % alpha.len];
                    r /= alpha.len;
                }
                if (one(seq[0..n], dec)) {
                    count += 1;
                    for (seq[0..n]) |b| h = (h ^ b) *% 0x100000001b3;
                }
            }
            std.debug.print("{s} len{d} alpha {d} {x}\n", .{ name, n, count, h });
        }

        // CESU-8's surrogate pair is the only six-byte character anywhere.
        {
            var count: usize = 0;
            var h: u64 = 0xcbf29ce484222325;
            for ([_]u8{ 0xec, 0xed, 0xee }) |b0| {
                for (alpha) |b1| for (alpha) |b2| {
                    for ([_]u8{ 0xec, 0xed, 0xee }) |b3| {
                        for (alpha) |b4| for (alpha) |b5| {
                            const s = [_]u8{ b0, b1, b2, b3, b4, b5 };
                            if (one(&s, dec)) {
                                count += 1;
                                for (s) |b| h = (h ^ b) *% 0x100000001b3;
                            }
                        };
                    }
                };
            }
            std.debug.print("{s} len6 pair {d} {x}\n", .{ name, count, h });
        }
    }
}
