const t = @import("../transcode.zig");
const trees = @import("transcode_data").trees;

pub const file = "escape";

/// Whether the opening quote is still to come.
fn init(st: *t.State) void {
    st.bytes[0] = 0;
}

fn quoteSo(st: *t.State, s: []const u8, o: []u8) usize {
    var n: usize = 0;
    if (st.bytes[0] == 0) {
        st.bytes[0] = 1;
        o[n] = '"';
        n += 1;
    }
    o[n] = s[0];
    return n + 1;
}

fn quoteFinish(st: *t.State, o: []u8) usize {
    var n: usize = 0;
    if (st.bytes[0] == 0) {
        o[n] = '"';
        n += 1;
    }
    o[n] = '"';
    st.bytes[0] = 0;
    return n + 1;
}

pub const transcoders = [_]t.Transcoder{
    .{ .src = "", .dst = "xml_attr_quote", .root = trees.escape_xml_attr_quote, .max_input = 1, .max_output = 7, .compat = .encoder, .state_init = init, .state_fini = init, .func_so = quoteSo, .finish = quoteFinish },
};
