const t = @import("../transcode.zig");
const trees = @import("transcode_data").trees;

pub const file = "newline";

const Universal = struct {
    just_after_cr: bool,
};

fn universalInit(st: *t.State) void {
    st.as(Universal).* = .{ .just_after_cr = false };
}

fn universalSo(st: *t.State, s: []const u8, o: []u8) usize {
    const u = st.as(Universal);
    if (s[0] == '\n') {
        o[0] = '\n';
        u.just_after_cr = false;
        return 1;
    }
    var len: usize = 0;
    if (u.just_after_cr) {
        o[0] = '\n';
        len = 1;
    }
    if (s[0] == '\r') {
        u.just_after_cr = true;
    } else {
        o[len] = s[0];
        len += 1;
        u.just_after_cr = false;
    }
    return len;
}

fn universalFinish(st: *t.State, o: []u8) usize {
    const u = st.as(Universal);
    defer u.just_after_cr = false;
    if (u.just_after_cr) {
        o[0] = '\n';
        return 1;
    }
    return 0;
}

pub const transcoders = [_]t.Transcoder{
    .{ .src = "", .dst = "universal_newline", .root = trees.universal_newline, .max_input = 1, .max_output = 2, .compat = .converter, .state_init = universalInit, .state_fini = universalInit, .func_so = universalSo, .finish = universalFinish },
    .{ .src = "", .dst = "crlf_newline", .root = trees.crlf_newline, .max_input = 1, .max_output = 2, .compat = .converter },
    .{ .src = "", .dst = "cr_newline", .root = trees.cr_newline, .max_input = 1, .max_output = 1, .compat = .converter },
    // Reads like universal_newline: CR and CRLF both become LF.
    .{ .src = "", .dst = "lf_newline", .root = trees.universal_newline, .max_input = 1, .max_output = 2, .compat = .converter, .state_init = universalInit, .state_fini = universalInit, .func_so = universalSo, .finish = universalFinish },
};
