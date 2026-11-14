const t = @import("../transcode.zig");
const trees = @import("transcode_data").trees;
const iso2022 = @import("iso2022.zig");

pub const file = "emoji_iso2022_kddi";

fn siDecoder(st: *t.State, s: []const u8) t.Word {
    if (st.bytes[0] == 0) return t.NOMAP;
    if (0x21 <= s[0] and s[0] <= 0x7e) return trees.iso2022jp_kddi_decoder_jisx0208_rest;
    return t.INVALID;
}

pub const transcoders = [_]t.Transcoder{
    .{ .src = "ISO-2022-JP-KDDI", .dst = "stateless-ISO-2022-JP-KDDI", .root = trees.iso2022jp_kddi_decoder, .max_input = 3, .max_output = 3, .compat = .decoder, .state_init = iso2022.init, .state_fini = iso2022.init, .func_si = siDecoder, .func_so = iso2022.soDecoder },
    .{ .src = "stateless-ISO-2022-JP-KDDI", .dst = "ISO-2022-JP-KDDI", .root = trees.iso2022jp_kddi_encoder, .max_input = 3, .max_output = 5, .compat = .encoder, .state_init = iso2022.init, .state_fini = iso2022.init, .func_so = iso2022.soEncoder, .finish = iso2022.finishEncoder, .resetsize = iso2022.resetSize, .resetstate = iso2022.finishEncoder },
};
