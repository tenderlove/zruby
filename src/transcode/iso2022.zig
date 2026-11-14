const t = @import("../transcode.zig");
const trees = @import("transcode_data").trees;

pub const file = "iso2022";

const G0_ASCII = 0;
const G0_JISX0208_1978 = 1;
const G0_JISX0208_1983 = 2;
const G0_JISX0201_KATAKANA = 3;

/// Leading bytes stateless-ISO-2022-JP borrows from Emacs-Mule.
const LEAD_1978 = 0o220;
const LEAD_1983 = 0o222;

pub fn init(st: *t.State) void {
    st.bytes[0] = G0_ASCII;
    st.bytes[1] = 0;
    st.bytes[2] = 0;
}

/// Writes the escape sequence switching G0 to `new` and returns its length.
fn putState(st: *t.State, o: []u8, old: u8, new: u8) usize {
    if (old == new) return 0;
    o[0] = 0x1b;
    o[1..3].* = switch (new) {
        G0_ASCII => "(B".*,
        G0_JISX0201_KATAKANA => "(I".*,
        G0_JISX0208_1978 => "$@".*,
        else => "$B".*,
    };
    st.bytes[0] = new;
    return 3;
}

fn siDecoder(st: *t.State, s: []const u8) t.Word {
    if (st.bytes[0] == G0_ASCII) return t.NOMAP;
    if (0x21 <= s[0] and s[0] <= 0x7e) return trees.iso2022jp_decoder_jisx0208_rest;
    return t.INVALID;
}

pub fn soDecoder(st: *t.State, s: []const u8, o: []u8) usize {
    if (s[0] == 0x1b) {
        const last = s[s.len - 1];
        if (s[1] == '(') {
            if (last == 'B' or last == 'J') st.bytes[0] = G0_ASCII;
        } else switch (last) {
            '@' => st.bytes[0] = G0_JISX0208_1978,
            'B' => st.bytes[0] = G0_JISX0208_1983,
            else => {},
        }
        return 0;
    }
    o[0] = if (st.bytes[0] == G0_JISX0208_1978) LEAD_1978 else LEAD_1983;
    o[1] = s[0] | 0x80;
    o[2] = s[1] | 0x80;
    return 3;
}

pub fn soEncoder(st: *t.State, s: []const u8, o: []u8) usize {
    const new: u8 = if (s.len == 1) G0_ASCII else if (s[0] == LEAD_1978) G0_JISX0208_1978 else G0_JISX0208_1983;
    var n = putState(st, o, st.bytes[0], new);
    if (s.len == 1) {
        o[n] = s[0] & 0x7f;
        return n + 1;
    }
    o[n] = s[1] & 0x7f;
    o[n + 1] = s[2] & 0x7f;
    n += 2;
    return n;
}

pub fn resetSize(st: *t.State) usize {
    return if (st.bytes[0] != G0_ASCII) 3 else 0;
}

pub fn finishEncoder(st: *t.State, o: []u8) usize {
    if (st.bytes[0] == G0_ASCII) return 0;
    return putState(st, o, st.bytes[0], G0_ASCII);
}

fn soStatelessToEucjp(_: *t.State, s: []const u8, o: []u8) usize {
    o[0] = s[1];
    o[1] = s[2];
    return 2;
}

fn soEucjpToStateless(_: *t.State, s: []const u8, o: []u8) usize {
    o[0] = LEAD_1983;
    o[1] = s[0];
    o[2] = s[1];
    return 3;
}

fn siCp50221Decoder(st: *t.State, s: []const u8) t.Word {
    switch (st.bytes[0]) {
        G0_ASCII => return if (0xA1 <= s[0] and s[0] <= 0xDF) t.FUNso else t.NOMAP,
        G0_JISX0201_KATAKANA => {
            const c = s[0] & 0x7F;
            if (0x21 <= c and c <= 0x5f) return t.FUNso;
        },
        G0_JISX0208_1978 => {
            if ((0x21 <= s[0] and s[0] <= 0x28) or (0x30 <= s[0] and s[0] <= 0x74))
                return trees.iso2022jp_decoder_jisx0208_rest;
        },
        G0_JISX0208_1983 => {
            if ((0x21 <= s[0] and s[0] <= 0x28) or s[0] == 0x2D or
                (0x30 <= s[0] and s[0] <= 0x74) or (0x79 <= s[0] and s[0] <= 0x7C))
                return trees.iso2022jp_decoder_jisx0208_rest;
        },
        else => {},
    }
    return t.INVALID;
}

fn soCp50221Decoder(st: *t.State, s: []const u8, o: []u8) usize {
    switch (s[0]) {
        0x1b => {
            const last = s[s.len - 1];
            if (s[1] == '(') switch (last) {
                'B', 'J' => st.bytes[0] = G0_ASCII,
                'I' => st.bytes[0] = G0_JISX0201_KATAKANA,
                else => {},
            } else switch (last) {
                '@' => st.bytes[0] = G0_JISX0208_1978,
                'B' => st.bytes[0] = G0_JISX0208_1983,
                else => {},
            }
            return 0;
        },
        0x0E => {
            st.bytes[0] = G0_JISX0201_KATAKANA;
            return 0;
        },
        0x0F => {
            st.bytes[0] = G0_ASCII;
            return 0;
        },
        else => {
            if (st.bytes[0] == G0_JISX0201_KATAKANA or (0xA1 <= s[0] and s[0] <= 0xDF and st.bytes[0] == G0_ASCII)) {
                o[0] = 0x8E;
                o[1] = s[0] | 0x80;
            } else {
                o[0] = s[0] | 0x80;
                o[1] = s[1] | 0x80;
            }
            return 2;
        },
    }
}

fn soCp5022xEncoder(st: *t.State, s0: []const u8, o: []u8) usize {
    var s = s0;
    var new: u8 = G0_JISX0208_1983;
    if (s.len == 1) {
        new = G0_ASCII;
    } else if (s[0] == 0x8E) {
        s = s[1..2];
        new = G0_JISX0201_KATAKANA;
    }
    var n = putState(st, o, st.bytes[0], new);
    o[n] = s[0] & 0x7f;
    n += 1;
    if (s.len != 1) {
        o[n] = s[1] & 0x7f;
        n += 1;
    }
    return n;
}

/// JIS X 0201 katakana (0xA1..0xDF) as JIS X 0208.
const tbl0208 = [_][2]u8{
    "\x21\x23".*, "\x21\x56".*, "\x21\x57".*, "\x21\x22".*, "\x21\x26".*, "\x25\x72".*, "\x25\x21".*, "\x25\x23".*,
    "\x25\x25".*, "\x25\x27".*, "\x25\x29".*, "\x25\x63".*, "\x25\x65".*, "\x25\x67".*, "\x25\x43".*, "\x21\x3C".*,
    "\x25\x22".*, "\x25\x24".*, "\x25\x26".*, "\x25\x28".*, "\x25\x2A".*, "\x25\x2B".*, "\x25\x2D".*, "\x25\x2F".*,
    "\x25\x31".*, "\x25\x33".*, "\x25\x35".*, "\x25\x37".*, "\x25\x39".*, "\x25\x3B".*, "\x25\x3D".*, "\x25\x3F".*,
    "\x25\x41".*, "\x25\x44".*, "\x25\x46".*, "\x25\x48".*, "\x25\x4A".*, "\x25\x4B".*, "\x25\x4C".*, "\x25\x4D".*,
    "\x25\x4E".*, "\x25\x4F".*, "\x25\x52".*, "\x25\x55".*, "\x25\x58".*, "\x25\x5B".*, "\x25\x5E".*, "\x25\x5F".*,
    "\x25\x60".*, "\x25\x61".*, "\x25\x62".*, "\x25\x64".*, "\x25\x66".*, "\x25\x68".*, "\x25\x69".*, "\x25\x6A".*,
    "\x25\x6B".*, "\x25\x6C".*, "\x25\x6D".*, "\x25\x6F".*, "\x25\x73".*, "\x21\x2B".*, "\x21\x2C".*,
};

/// CP50220 holds back a half-width katakana (bytes[2], with the state before
/// it in bytes[1]) until it knows whether a sound mark follows.
fn soCp50220Encoder(st: *t.State, s: []const u8, o: []u8) usize {
    const sp = &st.bytes;
    var n: usize = 0;
    if (sp[0] == G0_JISX0201_KATAKANA and sp[2] != 0) {
        const c = sp[2] & 0x7F;
        const p = tbl0208[c - 0x21];
        sp[2] = 0;
        n += putState(st, o[n..], sp[1], G0_JISX0208_1983);
        sp[0] = G0_JISX0208_1983;
        o[n] = p[0];
        n += 1;
        if (s.len == 2 and s[0] == 0x8E) {
            if (s[1] == 0xDE) {
                o[n] = p[1] + 1;
                return n + 1;
            } else if (s[1] == 0xDF and 0x4A <= c and c <= 0x4E) {
                o[n] = p[1] + 2;
                return n + 1;
            }
        }
        o[n] = p[1];
        n += 1;
    }

    if (s.len == 2 and s[0] == 0x8E) {
        if ((0xA1 <= s[1] and s[1] <= 0xB5) or (0xC5 <= s[1] and s[1] <= 0xC9) or (0xCF <= s[1] and s[1] <= 0xDF)) {
            const p = tbl0208[s[1] - 0xA1];
            n += putState(st, o[n..], sp[0], G0_JISX0208_1983);
            o[n] = p[0];
            o[n + 1] = p[1];
            return n + 2;
        }
        if (s[1] > 0xDF) {
            n += putState(st, o[n..], sp[0], G0_JISX0201_KATAKANA);
            o[n] = s[1] & 0x7F;
            sp[2] = 0;
            return n + 1;
        }
        sp[2] = s[1];
        sp[1] = sp[0];
        sp[0] = G0_JISX0201_KATAKANA;
        return n;
    }
    return n + soCp5022xEncoder(st, s, o[n..]);
}

fn finishCp50220Encoder(st: *t.State, o: []u8) usize {
    const sp = &st.bytes;
    if (sp[0] == G0_ASCII) return 0;
    var n: usize = 0;
    if (sp[0] == G0_JISX0201_KATAKANA and sp[2] != 0) {
        const p = tbl0208[(sp[2] & 0x7F) - 0x21];
        n += putState(st, o, sp[1], G0_JISX0208_1983);
        sp[0] = G0_JISX0208_1983;
        o[n] = p[0];
        o[n + 1] = p[1];
        n += 2;
    }
    return n + putState(st, o[n..], sp[0], G0_ASCII);
}

pub const transcoders = [_]t.Transcoder{
    .{ .src = "ISO-2022-JP", .dst = "stateless-ISO-2022-JP", .root = trees.iso2022jp_decoder, .max_input = 3, .max_output = 3, .compat = .decoder, .state_init = init, .state_fini = init, .func_si = siDecoder, .func_so = soDecoder },
    .{ .src = "stateless-ISO-2022-JP", .dst = "ISO-2022-JP", .root = trees.iso2022jp_encoder, .max_input = 3, .max_output = 5, .compat = .encoder, .state_init = init, .state_fini = init, .func_so = soEncoder, .finish = finishEncoder, .resetsize = resetSize, .resetstate = finishEncoder },
    .{ .src = "stateless-ISO-2022-JP", .dst = "EUC-JP", .root = trees.stateless_iso2022jp_to_eucjp, .max_input = 3, .max_output = 2, .compat = .converter, .func_so = soStatelessToEucjp },
    .{ .src = "EUC-JP", .dst = "stateless-ISO-2022-JP", .root = trees.eucjp_to_stateless_iso2022jp, .max_input = 3, .max_output = 3, .compat = .converter, .func_so = soEucjpToStateless },
    .{ .src = "CP50220", .dst = "cp51932", .root = trees.cp50221_decoder, .max_input = 3, .max_output = 3, .compat = .decoder, .state_init = init, .state_fini = init, .func_si = siCp50221Decoder, .func_so = soCp50221Decoder },
    .{ .src = "CP50221", .dst = "cp51932", .root = trees.cp50221_decoder, .max_input = 3, .max_output = 3, .compat = .decoder, .state_init = init, .state_fini = init, .func_si = siCp50221Decoder, .func_so = soCp50221Decoder },
    .{ .src = "CP51932", .dst = "CP50220", .root = trees.cp50221_encoder, .max_input = 3, .max_output = 9, .compat = .encoder, .state_init = init, .state_fini = init, .func_so = soCp50220Encoder, .finish = finishCp50220Encoder, .resetsize = resetSize, .resetstate = finishCp50220Encoder },
    .{ .src = "CP51932", .dst = "CP50221", .root = trees.cp50221_encoder, .max_input = 3, .max_output = 5, .compat = .encoder, .state_init = init, .state_fini = init, .func_so = soCp5022xEncoder, .finish = finishEncoder, .resetsize = resetSize, .resetstate = finishEncoder },
};
