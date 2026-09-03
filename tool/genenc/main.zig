//! Generates `src/encoding/table.zig` from `tool/genenc/encodings.txt`.
//!
//! Not part of the default build: run it with `zig build gen-encodings` and
//! commit the result.
//!
//! This is the registry half only — names, aliases, indices, byte lengths.
//! Character data (widths, ctype, case, transcoding) comes from the UCD and
//! MAPPINGS files and is not read here yet.

const std = @import("std");

const Kind = enum { real, replica, dummy };

const Enc = struct {
    name: []const u8,
    kind: Kind,
    base: ?u8 = null,
    min_len: u8 = 0,
    max_len: u8 = 0,
    /// Enum member name, mangled from `name`.
    ident: []const u8 = "",
};

const Alias = struct { name: []const u8, target: u8 };

const Gen = struct {
    gpa: std.mem.Allocator,
    encs: std.ArrayList(Enc) = .empty,
    aliases: std.ArrayList(Alias) = .empty,
    /// Every name, lowercased, to its index — catches duplicates across both
    /// lists, the way `encdb.h.tmpl` does.
    seen: std.StringHashMapUnmanaged(u8) = .empty,
    err_line: usize = 0,

    fn fail(self: *Gen, comptime fmt: []const u8, args: anytype) error{BadInput} {
        std.debug.print("encodings.txt:{d}: " ++ fmt ++ "\n", .{self.err_line} ++ args);
        return error.BadInput;
    }

    /// Register a name (encoding or alias) and reject a case-insensitive
    /// duplicate. Ruby's lookup is case-insensitive, so `Big5` and `BIG5`
    /// would collide at runtime rather than here.
    fn claim(self: *Gen, name: []const u8, idx: u8) !void {
        const key = try std.ascii.allocLowerString(self.gpa, name);
        const g = try self.seen.getOrPut(self.gpa, key);
        if (g.found_existing) return self.fail("name '{s}' already registered", .{name});
        g.value_ptr.* = idx;
    }

    fn lookup(self: *Gen, name: []const u8) !u8 {
        var buf: [128]u8 = undefined;
        if (name.len > buf.len) return self.fail("name too long: '{s}'", .{name});
        const key = std.ascii.lowerString(buf[0..name.len], name);
        return self.seen.get(key) orelse
            self.fail("'{s}' is not declared yet — declare it before referring to it", .{name});
    }

    fn parse(self: *Gen, src: []const u8) !void {
        var lines = std.mem.splitScalar(u8, src, '\n');
        var lineno: usize = 0;
        while (lines.next()) |raw| {
            lineno += 1;
            self.err_line = lineno;
            const line = std.mem.trim(u8, sliceBefore(raw, '#'), " \t\r");
            if (line.len == 0) continue;

            var it = std.mem.tokenizeAny(u8, line, " \t");
            const directive = it.next().?;
            const name = it.next() orelse return self.fail("'{s}' needs a name", .{directive});
            const idx: u8 = @intCast(self.encs.items.len);

            if (std.mem.eql(u8, directive, "define")) {
                const mn = try self.num(it.next(), "min_len");
                const mx = try self.num(it.next(), "max_len");
                if (mn == 0 or mn > mx) return self.fail("bad lengths {d}..{d}", .{ mn, mx });
                try self.claim(name, idx);
                try self.encs.append(self.gpa, .{ .name = name, .kind = .real, .min_len = mn, .max_len = mx });
            } else if (std.mem.eql(u8, directive, "replicate")) {
                const base = try self.lookup(it.next() orelse return self.fail("replicate needs a base", .{}));
                const b = self.encs.items[base];
                try self.claim(name, idx);
                try self.encs.append(self.gpa, .{
                    .name = name,
                    // Replicating a dummy gives another dummy, so `ISO-2022-JP-2`
                    // is one too. Inductive: a replica of a replica of a dummy
                    // already reads `.dummy` here.
                    .kind = if (b.kind == .dummy) .dummy else .replica,
                    .base = base,
                    .min_len = b.min_len,
                    .max_len = b.max_len,
                });
            } else if (std.mem.eql(u8, directive, "dummy")) {
                // A dummy replicates ASCII-8BIT, so it is always 1..1 and
                // never ASCII-compatible.
                const base = try self.lookup("ASCII-8BIT");
                try self.claim(name, idx);
                try self.encs.append(self.gpa, .{
                    .name = name,
                    .kind = .dummy,
                    .base = base,
                    .min_len = 1,
                    .max_len = 1,
                });
            } else if (std.mem.eql(u8, directive, "set_base")) {
                // Lineage only: the encoding keeps its own tables.
                const target = try self.lookup(name);
                const base = try self.lookup(it.next() orelse return self.fail("set_base needs a base", .{}));
                if (self.encs.items[target].base != null) return self.fail("'{s}' already has a base", .{name});
                self.encs.items[target].base = base;
            } else if (std.mem.eql(u8, directive, "alias")) {
                const target = try self.lookup(it.next() orelse return self.fail("alias needs a target", .{}));
                try self.claim(name, target);
                try self.aliases.append(self.gpa, .{ .name = name, .target = target });
            } else {
                return self.fail("unknown directive '{s}'", .{directive});
            }
            if (it.next()) |extra| return self.fail("unexpected '{s}'", .{extra});
        }
    }

    fn num(self: *Gen, tok: ?[]const u8, what: []const u8) !u8 {
        const t = tok orelse return self.fail("missing {s}", .{what});
        return std.fmt.parseInt(u8, t, 10) catch self.fail("{s} is not a number: '{s}'", .{ what, t });
    }

    /// Zig identifier for an encoding name: lowercase, runs of non-alphanumerics
    /// to one `_`. Collisions are a hard error rather than something to
    /// disambiguate silently.
    fn assignIdents(self: *Gen) !void {
        var taken: std.StringHashMapUnmanaged(void) = .empty;
        for (self.encs.items) |*e| {
            var buf: std.ArrayList(u8) = .empty;
            var prev_us = true; // leading separators are dropped
            for (e.name) |c| {
                if (std.ascii.isAlphanumeric(c)) {
                    try buf.append(self.gpa, std.ascii.toLower(c));
                    prev_us = false;
                } else if (!prev_us) {
                    try buf.append(self.gpa, '_');
                    prev_us = true;
                }
            }
            while (buf.items.len > 0 and buf.items[buf.items.len - 1] == '_') _ = buf.pop();
            if (buf.items.len == 0 or std.ascii.isDigit(buf.items[0]))
                try buf.insert(self.gpa, 0, '_');
            e.ident = buf.items;
            if ((try taken.getOrPut(self.gpa, e.ident)).found_existing) {
                std.debug.print("identifier collision: '{s}' from '{s}'\n", .{ e.ident, e.name });
                return error.BadInput;
            }
        }
    }
};

fn sliceBefore(s: []const u8, c: u8) []const u8 {
    return if (std.mem.indexOfScalar(u8, s, c)) |i| s[0..i] else s;
}

/// The rule Ruby uses to name `Encoding` constants. One name can produce two
/// constants — `Shift_JIS` also defines `SHIFT_JIS` — so results are appended.
///
/// Faithful to the original including its quirks: a name starting with a digit
/// gets no constant at all, and the all-uppercase variant is derived from the
/// *mangled* name, not the original.
fn encodingConsts(gpa: std.mem.Allocator, name: []const u8, out: *std.ArrayList([]const u8)) !void {
    const NAMELEN_MAX = 63;
    if (name.len == 0 or std.ascii.isDigit(name[0])) return;

    var haslower = false;
    var hasupper = false;
    var valid = false;
    var i: usize = 0;

    if (std.ascii.isUpper(name[0])) {
        hasupper = true;
        i = 1;
        while (i < name.len and (std.ascii.isAlphanumeric(name[i]) or name[i] == '_')) : (i += 1) {
            if (std.ascii.isLower(name[i])) haslower = true;
        }
    }
    if (i == name.len) {
        if (i > NAMELEN_MAX) return;
        valid = true;
        try out.append(gpa, name); // verbatim
    }
    if (valid and !haslower) return;

    if (i > NAMELEN_MAX) return;
    if (!haslower or !hasupper) {
        // Scan on until both cases have been seen (or the name runs out).
        while (true) {
            if (i < name.len) {
                if (std.ascii.isLower(name[i])) haslower = true;
                if (std.ascii.isUpper(name[i])) hasupper = true;
            }
            i += 1;
            if (i >= name.len or (haslower and hasupper)) break;
        }
        if (i > name.len) i = name.len;
    }
    if (name.len + 1 > NAMELEN_MAX + 1) return;

    const buf = try gpa.dupe(u8, name);
    if (!valid) {
        if (std.ascii.isLower(buf[0])) buf[0] = std.ascii.toUpper(buf[0]);
        for (buf) |*c| if (!std.ascii.isAlphanumeric(c.*)) {
            c.* = '_';
        };
        if (hasupper) try out.append(gpa, buf);
    }
    if (haslower) {
        const up = try gpa.dupe(u8, buf);
        for (up) |*c| c.* = std.ascii.toUpper(c.*);
        try out.append(gpa, up);
    }
}

const SortedName = struct { lower: []const u8, name: []const u8, index: u8 };

fn byLower(_: void, a: SortedName, b: SortedName) bool {
    return std.mem.lessThan(u8, a.lower, b.lower);
}

fn emit(g: *Gen, w: *std.Io.Writer) !void {
    try w.print(
        \\//! Encoding registry. GENERATED by `zig build gen-encodings` — do not edit.
        \\//!
        \\//! Source: tool/genenc/encodings.txt
        \\//!
        \\//! Indices are assigned by declaration order and are baked into this file.
        \\//! 0, 1 and 2 match CRuby's; the rest deliberately do not — CRuby
        \\//! reserves 3..11 for a bootstrap ordering problem we do not have,
        \\//! and the numbering is not observable from Ruby.
        \\
        \\/// Every encoding, by index. Open: `@fromBackingInt` on an out-of-range
        \\/// value is caught by `encoding.get`, not by the type.
        \\pub const Index = enum(u8) {{
        \\
    , .{});
    for (g.encs.items, 0..) |e, i| try w.print("    {s} = {d},\n", .{ e.ident, i });
    try w.writeAll(
        \\    _,
        \\};
        \\
        \\pub const Kind = enum {
        \\    /// Has its own character tables.
        \\    real,
        \\    /// A distinct encoding that behaves as `base` and copies its data.
        \\    replica,
        \\    /// Nameable, but not usable as a String encoding, and never transcodes.
        \\    dummy,
        \\};
        \\
        \\pub const Entry = struct {
        \\    name: []const u8,
        \\    kind: Kind,
        \\    /// The encoding this one replicates, or whose lineage it records.
        \\    base: ?Index,
        \\    min_len: u8,
        \\    max_len: u8,
        \\
        \\    /// Derived rather than stored, as Ruby does it.
        \\    pub fn asciiCompatible(self: Entry) bool {
        \\        return self.min_len == 1 and self.kind != .dummy;
        \\    }
        \\};
        \\
        \\pub const entries = [_]Entry{
        \\
    );
    for (g.encs.items) |e| {
        try w.print("    .{{ .name = \"{s}\", .kind = .{t}, .base = ", .{ e.name, e.kind });
        if (e.base) |b| try w.print(".{s}", .{g.encs.items[b].ident}) else try w.writeAll("null");
        try w.print(", .min_len = {d}, .max_len = {d} }},\n", .{ e.min_len, e.max_len });
    }
    try w.writeAll(
        \\};
        \\
        \\pub const Name = struct { name: []const u8, index: Index };
        \\
        \\/// Every name an encoding answers to — its own and its aliases — sorted by
        \\/// the ASCII-lowercased name, because Ruby's lookup is case-insensitive.
        \\/// `encoding.fromName` binary-searches this.
        \\pub const names = [_]Name{
        \\
    );

    var sorted: std.ArrayList(SortedName) = .empty;
    for (g.encs.items, 0..) |e, i| try sorted.append(g.gpa, .{
        .lower = try std.ascii.allocLowerString(g.gpa, e.name),
        .name = e.name,
        .index = @intCast(i),
    });
    for (g.aliases.items) |a| try sorted.append(g.gpa, .{
        .lower = try std.ascii.allocLowerString(g.gpa, a.name),
        .name = a.name,
        .index = a.target,
    });
    std.mem.sort(SortedName, sorted.items, {}, byLower);
    for (sorted.items) |s|
        try w.print("    .{{ .name = \"{s}\", .index = .{s} }},\n", .{ s.name, g.encs.items[s.index].ident });

    try w.writeAll(
        \\};
        \\
        \\/// The alias names only, in declaration order — `Encoding.aliases` is a
        \\/// hash of exactly these, and `names` alone cannot tell an alias from an
        \\/// encoding's own name without comparing strings.
        \\pub const aliases = [_]Name{
        \\
    );
    for (g.aliases.items) |a|
        try w.print("    .{{ .name = \"{s}\", .index = .{s} }},\n", .{ a.name, g.encs.items[a.target].ident });

    try w.writeAll(
        \\};
        \\
        \\/// `Encoding::UTF_8` and friends. Ruby's naming rule gives one name two
        \\/// constants (`Shift_JIS`, `SHIFT_JIS`) and a name beginning with a
        \\/// digit none at all.
        \\pub const consts = [_]Name{
        \\
    );
    {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (sorted.items) |sn| {
            var cs: std.ArrayList([]const u8) = .empty;
            try encodingConsts(g.gpa, sn.name, &cs);
            for (cs.items) |c| {
                if ((try seen.getOrPut(g.gpa, c)).found_existing) continue;
                try w.print("    .{{ .name = \"{s}\", .index = .{s} }},\n", .{ c, g.encs.items[sn.index].ident });
            }
        }
    }

    try w.print(
        \\}};
        \\
        \\// Indices 0, 1 and 2 cannot move: `RString` tags new strings with them, and
        \\// they are the three CRuby fixes too.
        \\comptime {{
        \\    if (entries.len != {d}) @compileError("entry count changed");
        \\    if (!@import("std").mem.eql(u8, entries[0].name, "ASCII-8BIT")) @compileError("index 0 moved");
        \\    if (!@import("std").mem.eql(u8, entries[1].name, "UTF-8")) @compileError("index 1 moved");
        \\    if (!@import("std").mem.eql(u8, entries[2].name, "US-ASCII")) @compileError("index 2 moved");
        \\}}
        \\
    , .{g.encs.items.len});
}

pub fn main(init: std.process.Init) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    var it = try init.minimal.args.iterateAllocator(gpa);
    defer it.deinit();
    _ = it.next();
    const in_path = it.next() orelse return error.MissingInputPath;
    const out_path = it.next() orelse return error.MissingOutputPath;

    const io = init.io;
    const src = try std.Io.Dir.cwd().readFileAlloc(io, in_path, gpa, .unlimited);

    var g = Gen{ .gpa = gpa };
    try g.parse(src);
    try g.assignIdents();

    var buf: [64 * 1024]u8 = undefined;
    const file = try std.Io.Dir.cwd().createFile(io, out_path, .{});
    defer file.close(io);
    var fw = file.writerStreaming(io, &buf);
    try emit(&g, &fw.interface);
    try fw.interface.flush();
}
