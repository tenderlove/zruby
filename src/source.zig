const std = @import("std");

pub const FileId = enum(u32) { _ };

pub const OriginId = enum(u32) {
    none = std.math.maxInt(u32),
    _,

    pub fn isNone(self: OriginId) bool {
        return self == .none;
    }
};

pub const LineColumn = struct {
    line: i32,
    column: u32,
};

pub const SourceFile = struct {
    path: []const u8,
    src: []const u8,
    newlines: []const u32,
    first_line: i32 = 1,

    pub fn lineColumn(self: SourceFile, offset: u32) LineColumn {
        const before = std.sort.lowerBound(u32, self.newlines, offset, orderOffset);
        const line_start: u32 = if (before == 0) 0 else self.newlines[before - 1] + 1;
        const line: i32 = @intCast(std.math.clamp(@as(i64, self.first_line) + @as(i64, @intCast(before)), std.math.minInt(i32), std.math.maxInt(i32)));
        return .{ .line = line, .column = offset - line_start };
    }

    /// The text of `line` (1-based by default, or offset from `first_line`),
    /// without its terminator. Empty for a line outside the file.
    pub fn lineText(self: SourceFile, line: i32) []const u8 {
        const diff = @as(i64, line) - @as(i64, self.first_line);
        if (diff < 0 or diff > self.newlines.len) return "";
        const rel_line: usize = @intCast(diff + 1);
        const start: u32 = if (rel_line == 1) 0 else self.newlines[rel_line - 2] + 1;
        const end: u32 = if (rel_line - 1 < self.newlines.len)
            self.newlines[rel_line - 1]
        else
            @intCast(self.src.len);
        return self.src[start..end];
    }

    fn orderOffset(context: u32, item: u32) std.math.Order {
        return std.math.order(context, item);
    }

    pub fn deinit(self: *SourceFile, mem: std.mem.Allocator) void {
        mem.free(self.path);
        mem.free(self.src);
        mem.free(self.newlines);
    }
};

/// Every file that has been compiled, indexed by `FileId`.
pub const SourceMap = struct {
    files: std.ArrayList(SourceFile) = .empty,

    pub fn addPath(self: *SourceMap, mem: std.mem.Allocator, path: []const u8) !FileId {
        return try self.addFile(mem, path, "");
    }

    /// Register `path` and `src`, copying both. Returns the id to put in an `Origin`.
    pub fn addFile(self: *SourceMap, mem: std.mem.Allocator, path: []const u8, src: []const u8) !FileId {
        return self.addFileWithLine(mem, path, src, 1);
    }

    pub fn addFileWithLine(self: *SourceMap, mem: std.mem.Allocator, path: []const u8, src: []const u8, first_line: i32) !FileId {
        var newlines: std.ArrayList(u32) = .empty;
        errdefer newlines.deinit(mem);
        for (src, 0..) |byte, i| {
            if (byte == '\n') try newlines.append(mem, @intCast(i));
        }

        const path_copy = try mem.dupe(u8, path);
        errdefer mem.free(path_copy);
        const src_copy = try mem.dupe(u8, src);
        errdefer mem.free(src_copy);

        const id: FileId = @fromBackingInt(@intCast(self.files.items.len));
        try self.files.append(mem, .{
            .path = path_copy,
            .src = src_copy,
            .newlines = try newlines.toOwnedSlice(mem),
            .first_line = first_line,
        });
        return id;
    }

    pub fn file(self: *const SourceMap, id: FileId) *const SourceFile {
        return &self.files.items[@backingInt(id)];
    }

    pub fn deinit(self: *SourceMap, mem: std.mem.Allocator) void {
        for (self.files.items) |*f| f.deinit(mem);
        self.files.deinit(mem);
    }
};

/// A source range, plus the call site it was inlined from.
pub const Origin = struct {
    file: FileId,
    pos: Position,
    caller: OriginId = .none,
    node_id: u32 = 0,

    pub const Position = union(enum) {
        span: struct { start: u32, end: u32 },
        resolved: LineColumn,
    };
};

/// Interned `Origin`s for one compilation.
pub const OriginTable = struct {
    sources: SourceMap = .{},

    origins: std.ArrayList(Origin) = .empty,
    interned: std.AutoHashMapUnmanaged(Origin, OriginId) = .empty,

    pub fn deinit(self: *OriginTable, mem: std.mem.Allocator) void {
        self.sources.deinit(mem);
        self.origins.deinit(mem);
        self.interned.deinit(mem);
    }

    /// The id for `origin`, reusing an existing row when one matches.
    pub fn intern(self: *OriginTable, mem: std.mem.Allocator, origin: Origin) !OriginId {
        const slot = try self.interned.getOrPut(mem, origin);
        if (!slot.found_existing) {
            const id: OriginId = @fromBackingInt(@intCast(self.origins.items.len));
            errdefer _ = self.interned.remove(origin);
            try self.origins.append(mem, origin);
            slot.value_ptr.* = id;
        }
        return slot.value_ptr.*;
    }

    pub fn get(self: *const OriginTable, id: OriginId) ?Origin {
        if (id.isNone()) return null;
        return self.origins.items[@backingInt(id)];
    }

    /// `path:line:column` for `id`, or null for `.none`.
    pub fn locate(self: *const OriginTable, id: OriginId) ?Location {
        const origin = self.get(id) orelse return null;
        const f = self.sources.file(origin.file);
        return .{
            .path = f.path,
            .pos = switch (origin.pos) {
                .span => |x| f.lineColumn(x.start),
                .resolved => |pos| pos,
            },
            .origin = origin,
        };
    }

    /// The source text the origin covers, for printers that want to show the
    /// expression rather than its coordinates. Empty for `.none`.
    /// Empty for `.none`, and for a resolved position — there is no text behind one.
    pub fn snippet(self: *const OriginTable, id: OriginId) []const u8 {
        const origin = self.get(id) orelse return "";
        const span = switch (origin.pos) {
            .span => |x| x,
            .resolved => return "",
        };
        return self.sources.file(origin.file).src[span.start..span.end];
    }
};

/// A resolved origin, ready to print.
pub const Location = struct {
    path: []const u8,
    pos: LineColumn,
    origin: Origin,

    /// `path:line:column`, the form a backtrace and a compiler dump both want.
    pub fn format(self: Location, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{s}:{d}:{d}", .{ self.path, self.pos.line, self.pos.column });
    }
};

const testing = std.testing;

test "lineColumn maps offsets to 1-based lines and 0-based byte columns" {
    var map: SourceMap = .{};
    defer map.deinit(testing.allocator);

    //          0123 456789
    const src = "ab\ncde\n\nf";
    const id = try map.addFile(testing.allocator, "t.rb", src);
    const f = map.file(id);

    // Offset 0 is the very start: line 1, column 0. The first line's last byte
    // is still line 1, and the newline itself belongs to the line it ends.
    try testing.expectEqual(LineColumn{ .line = 1, .column = 0 }, f.lineColumn(0));
    try testing.expectEqual(LineColumn{ .line = 1, .column = 1 }, f.lineColumn(1));
    try testing.expectEqual(LineColumn{ .line = 1, .column = 2 }, f.lineColumn(2));

    // First byte after a newline starts the next line at column 0 — the case an
    // off-by-one in `line_start` gets wrong while every other offset still passes.
    try testing.expectEqual(LineColumn{ .line = 2, .column = 0 }, f.lineColumn(3));
    try testing.expectEqual(LineColumn{ .line = 2, .column = 2 }, f.lineColumn(5));

    // An empty line, then the last byte of the file with no trailing newline.
    try testing.expectEqual(LineColumn{ .line = 3, .column = 0 }, f.lineColumn(7));
    try testing.expectEqual(LineColumn{ .line = 4, .column = 0 }, f.lineColumn(8));
}

test "lineText returns a line without its terminator" {
    var map: SourceMap = .{};
    defer map.deinit(testing.allocator);

    const id = try map.addFile(testing.allocator, "t.rb", "ab\ncde\n\nf");
    const f = map.file(id);

    try testing.expectEqualStrings("ab", f.lineText(1));
    try testing.expectEqualStrings("cde", f.lineText(2));
    // The empty line, and the unterminated last line.
    try testing.expectEqualStrings("", f.lineText(3));
    try testing.expectEqualStrings("f", f.lineText(4));
    // Out of range rather than out of bounds.
    try testing.expectEqualStrings("", f.lineText(0));
    try testing.expectEqualStrings("", f.lineText(5));
}

test "a file with no newlines is one line" {
    var map: SourceMap = .{};
    defer map.deinit(testing.allocator);

    const id = try map.addFile(testing.allocator, "t.rb", "1 + 2");
    const f = map.file(id);
    try testing.expectEqual(LineColumn{ .line = 1, .column = 4 }, f.lineColumn(4));
    try testing.expectEqualStrings("1 + 2", f.lineText(1));
}

test "addFile owns its path and source" {
    var map: SourceMap = .{};
    defer map.deinit(testing.allocator);

    var path = "t.rb".*;
    var src = "1 + 2".*;
    const id = try map.addFile(testing.allocator, &path, &src);

    // The compile arena and the parse tree die before anything prints a backtrace,
    // so borrowing either would leave the map pointing at freed bytes. Scribbling
    // over the caller's buffers is what proves the copy happened.
    @memset(&path, 'x');
    @memset(&src, 'x');

    try testing.expectEqualStrings("t.rb", map.file(id).path);
    try testing.expectEqualStrings("1 + 2", map.file(id).src);
}

test "interning collapses instructions that share a source range" {
    var table: OriginTable = .{};
    defer table.deinit(testing.allocator);

    const file = try table.sources.addFile(testing.allocator, "t.rb", "1 + 2\nputs 3\n");

    const a = try table.intern(testing.allocator, .{ .file = file, .pos = .{ .span = .{ .start = 0, .end = 5 } } });
    const b = try table.intern(testing.allocator, .{ .file = file, .pos = .{ .span = .{ .start = 0, .end = 5 } } });
    const c = try table.intern(testing.allocator, .{ .file = file, .pos = .{ .span = .{ .start = 6, .end = 12 } } });

    // The whole point of the side table: the many instructions one expression
    // lowers to cost one row between them.
    try testing.expectEqual(a, b);
    try testing.expect(a != c);
    try testing.expectEqual(2, table.origins.items.len);

    // A different inline chain over the same range is a different origin, which is
    // what keeps `caller` usable as a key once inlining exists.
    const inlined = try table.intern(testing.allocator, .{ .file = file, .pos = .{ .span = .{ .start = 0, .end = 5 } }, .caller = c });
    try testing.expect(inlined != a);
    try testing.expectEqual(3, table.origins.items.len);
}

test "locate resolves an id to path, line and column" {
    var table: OriginTable = .{};
    defer table.deinit(testing.allocator);

    const file = try table.sources.addFile(testing.allocator, "t.rb", "1 + 2\nputs 3\n");
    const id = try table.intern(testing.allocator, .{ .file = file, .pos = .{ .span = .{ .start = 6, .end = 12 } } });

    const loc = table.locate(id).?;
    try testing.expectEqualStrings("t.rb", loc.path);
    try testing.expectEqual(LineColumn{ .line = 2, .column = 0 }, loc.pos);
    try testing.expectEqualStrings("puts 3", table.snippet(id));

    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("t.rb:2:0", try std.fmt.bufPrint(&buf, "{f}", .{loc}));
}

test "an instruction with no origin resolves to nothing" {
    var table: OriginTable = .{};
    defer table.deinit(testing.allocator);

    // Spills, parallel copies and patched-in jumps land here, and the reason
    // `OriginId` has a `.none` rather than defaulting to row 0 is that row 0 is a
    // real position that would then be reported for code that has none.
    try testing.expectEqual(null, table.get(.none));
    try testing.expectEqual(null, table.locate(.none));
    try testing.expectEqualStrings("", table.snippet(.none));
}

test "a resolved position locates without the source text" {
    var table: OriginTable = .{};
    defer table.deinit(testing.allocator);

    // What a lift has: the path and an already-resolved line and column, which is all
    // an ISeq stores. There is no text, so there is no snippet either.
    const file = try table.sources.addPath(testing.allocator, "t.rb");
    const id = try table.intern(testing.allocator, .{
        .file = file,
        .pos = .{ .resolved = .{ .line = 7, .column = 3 } },
    });

    const loc = table.locate(id).?;
    try testing.expectEqualStrings("t.rb", loc.path);
    try testing.expectEqual(LineColumn{ .line = 7, .column = 3 }, loc.pos);
    try testing.expectEqualStrings("", table.snippet(id));

    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("t.rb:7:3", try std.fmt.bufPrint(&buf, "{f}", .{loc}));
}
