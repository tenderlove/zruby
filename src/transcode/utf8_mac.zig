const std = @import("std");
const t = @import("../transcode.zig");
const data = @import("transcode_data");

pub const file = "utf8_mac";

fn hangulDecompose(_: *t.State, s: []const u8, o: []u8) usize {
    const cp = std.unicode.utf8Decode(s) catch unreachable;
    const i = cp - 0xAC00;
    var n: usize = std.unicode.utf8Encode(@intCast(0x1100 + i / 588), o) catch unreachable;
    n += std.unicode.utf8Encode(@intCast(0x1161 + (i % 588) / 28), o[n..]) catch unreachable;
    if (i % 28 != 0) n += std.unicode.utf8Encode(@intCast(0x11A7 + i % 28), o[n..]) catch unreachable;
    return n;
}

pub const table_funcs = [_]t.TableFuncs{
    .{ .name = "to_UTF8_MAC", .func_so = hangulDecompose },
};

/// Decoded bytes waiting to see whether the next character composes with
/// them: a ring buffer.
const Status = struct {
    buf: [16]u8,
    beg: u8,
    end: u8,

    fn empty(self: *const Status) bool {
        return self.beg == self.end;
    }

    fn size(self: *const Status) u8 {
        return (self.end -% self.beg +% 16) % 16;
    }

    fn push(self: *Status, s: []const u8) void {
        for (s) |c| {
            self.buf[self.end] = c;
            self.end = (self.end + 1) % 16;
        }
    }

    fn shift(self: *Status) u8 {
        const c = self.buf[self.beg];
        self.beg = (self.beg + 1) % 16;
        return c;
    }

    fn at(self: *const Status, pos: u8) u8 {
        return self.buf[(self.beg + pos) % 16];
    }

    fn outputChar(self: *Status, o: []u8) usize {
        var n: usize = 0;
        while (!self.empty()) {
            o[n] = self.shift();
            n += 1;
            if (self.buf[self.beg] & 0xC0 != 0x80) break;
        }
        return n;
    }

    fn outputAll(self: *Status, o: []u8) usize {
        var n: usize = 0;
        while (!self.empty()) {
            o[n] = self.shift();
            n += 1;
        }
        return n;
    }

    /// Replaces a buffered base + combining pair with its composition, or
    /// releases the first character when there is none.
    fn apply(self: *Status, o: []u8) usize {
        const sz = self.size();
        if (sz < 3 or (sz == 3 and self.at(0) >= 0xE0)) return 0;
        var info: t.Word = data.trees.from_utf8_mac_nfc2;
        var pos: u8 = 0;
        while (pos < sz) {
            info = t.lookupByte(info, self.at(pos));
            pos += 1;
            if (t.tagOf(info) != .child) break;
        }
        var composed: [4]u8 = undefined;
        const n: usize = switch (t.tagOf(info)) {
            .cp => std.unicode.utf8Encode(@intCast(t.payloadOf(info)), &composed) catch unreachable,
            .inline_bytes => blk: {
                const p = t.payloadOf(info);
                const len: usize = p & 0xF;
                for (0..len) |i| composed[i] = @truncate(p >> @intCast(4 + 8 * i));
                break :blk len;
            },
            else => return self.outputChar(o),
        };
        self.beg = 0;
        self.end = 0;
        self.push(composed[0..n]);
        return 0;
    }
};

fn initFromMac(st: *t.State) void {
    const sp = st.as(Status);
    sp.beg = 0;
    sp.end = 0;
}

fn finishFromMac(st: *t.State, o: []u8) usize {
    return st.as(Status).outputAll(o);
}

fn soFromMac(st: *t.State, s: []const u8, o: []u8) usize {
    const sp = st.as(Status);
    var n: usize = 0;
    switch (s.len) {
        1 => n = sp.outputAll(o),
        4 => {
            n = sp.outputAll(o);
            @memcpy(o[n..][0..4], s);
            return n + 4;
        },
        else => {},
    }
    sp.push(s);
    return n + sp.apply(o[n..]);
}

pub const transcoders = [_]t.Transcoder{
    .{ .src = "UTF8-MAC", .dst = "UTF-8", .root = data.trees.from_UTF8_MAC, .max_input = 4, .max_output = 10, .compat = .encoder, .state_init = initFromMac, .state_fini = initFromMac, .func_so = soFromMac, .finish = finishFromMac },
};
