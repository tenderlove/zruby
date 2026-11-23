const table = @import("table.zig");

/// The encoding a String, Symbol or Regexp carries. Every other entry in
/// `table` is only a name.
pub const Enc = enum(u8) {
    ascii_8bit = 0,
    utf_8 = 1,

    pub fn of(idx: table.Index) ?Enc {
        return switch (idx) {
            .ascii_8bit => .ascii_8bit,
            .utf_8 => .utf_8,
            else => null,
        };
    }

    pub fn index(self: Enc) table.Index {
        return switch (self) {
            .ascii_8bit => .ascii_8bit,
            .utf_8 => .utf_8,
        };
    }

    pub fn name(self: Enc) []const u8 {
        return switch (self) {
            .ascii_8bit => "ASCII-8BIT",
            .utf_8 => "UTF-8",
        };
    }

    pub fn inspectName(self: Enc) []const u8 {
        return switch (self) {
            .ascii_8bit => "BINARY (ASCII-8BIT)",
            .utf_8 => "UTF-8",
        };
    }
};
