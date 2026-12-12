const std = @import("std");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RString = @import("string.zig").RString;
const RArray = @import("array.zig").RArray;
const errno = @import("errno.zig");
const io = @import("io.zig");

pub const FNM_NOESCAPE = 0x01;
pub const FNM_PATHNAME = 0x02;
pub const FNM_DOTMATCH = 0x04;
pub const FNM_CASEFOLD = 0x08;

pub fn builtinDirMkdir(rt: *Runtime, path_arg: Value, mode_arg: Value) Error!Value {
    if (!mode_arg.isFixnum()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(mode_arg)});
    var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try io.cPath(rt, path_arg, &pathbuf);
    const mode: std.c.mode_t = @truncate(@as(u64, @bitCast(mode_arg.toInt())));
    const rc = std.c.mkdir(@ptrCast(&pathbuf), mode);
    if (rc != 0) return errno.raise(rt, std.c.errno(rc), "mkdir", path);
    return Value.fromInt(0);
}

pub fn builtinDirRmdir(rt: *Runtime, path_arg: Value) Error!Value {
    var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try io.cPath(rt, path_arg, &pathbuf);
    const rc = std.c.rmdir(@ptrCast(&pathbuf));
    if (rc != 0) return errno.raise(rt, std.c.errno(rc), "rmdir", path);
    return Value.fromInt(0);
}

pub fn builtinDirChdir(rt: *Runtime, path_arg: Value) Error!Value {
    var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try io.cPath(rt, path_arg, &pathbuf);
    const rc = std.c.chdir(@ptrCast(&pathbuf));
    if (rc != 0) return errno.raise(rt, std.c.errno(rc), "chdir", path);
    return Value.fromInt(0);
}

pub fn builtinDirEntries(rt: *Runtime, path_arg: Value, quiet: Value) Error!Value {
    if (!path_arg.isString()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(path_arg)});

    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| rt.mem.free(n);
        names.deinit(rt.mem);
    }
    try names.append(rt.mem, try rt.mem.dupe(u8, "."));
    try names.append(rt.mem, try rt.mem.dupe(u8, ".."));

    {
        const path = path_arg.cast(RString).slice();
        var dir = std.Io.Dir.cwd().openDir(rt.io, path, .{ .iterate = true }) catch |err| {
            if (quiet.isTruthy()) return Value.qnil;
            return errno.raise(rt, openErrno(err), "dir_initialize", path);
        };
        defer dir.close(rt.io);
        var it = dir.iterate();
        while (it.next(rt.io) catch |err| {
            if (quiet.isTruthy()) return Value.qnil;
            return errno.raise(rt, switch (err) {
                error.AccessDenied => .ACCES,
                error.PermissionDenied => .PERM,
                error.SystemResources => .NOMEM,
                else => .IO,
            }, "dir_initialize", path);
        }) |entry| {
            try names.append(rt.mem, try rt.mem.dupe(u8, entry.name));
        }
    }

    std.mem.sort([]u8, names.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);

    const scope = rt.newScope();
    defer scope.release();
    const out = scope.holdRef(try RArray.init(rt, names.items.len, rt.cArray));
    for (names.items) |n| {
        const str = try rt.newString(n);
        try out.get().cast(RArray).push(rt, str);
    }
    return out.get();
}

fn openErrno(err: std.Io.Dir.OpenError) std.c.E {
    return switch (err) {
        error.FileNotFound => .NOENT,
        error.NotDir => .NOTDIR,
        error.AccessDenied => .ACCES,
        error.PermissionDenied => .PERM,
        error.SymLinkLoop => .LOOP,
        error.ProcessFdQuotaExceeded => .MFILE,
        error.SystemFdQuotaExceeded => .NFILE,
        error.NameTooLong => .NAMETOOLONG,
        error.NoDevice => .NODEV,
        error.SystemResources => .NOMEM,
        else => .IO,
    };
}

/// `Primitive.rb_file_fnmatch(pattern, path, flags)`. Braces are the caller's to expand.
pub fn builtinFileFnmatch(rt: *Runtime, pattern: Value, path: Value, flags: Value) Error!Value {
    if (!pattern.isString()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(pattern)});
    if (!path.isString()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(path)});
    if (!flags.isFixnum()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(flags)});
    const f: u32 = @truncate(@as(u64, @bitCast(flags.toInt())));
    return Value.fromBool(fnmatch(pattern.cast(RString).slice(), path.cast(RString).slice(), f));
}

const Cursor = struct {
    s: []const u8,
    i: usize = 0,

    fn at(self: Cursor, off: usize) u8 {
        const j = self.i + off;
        return if (j < self.s.len) self.s[j] else 0;
    }

    fn atEnd(self: Cursor) bool {
        return self.i >= self.s.len;
    }

    /// The byte length of the UTF-8 character here, or 1 for an invalid lead byte.
    fn charLen(self: Cursor) usize {
        if (self.atEnd()) return 0;
        const n = std.unicode.utf8ByteSequenceLength(self.s[self.i]) catch return 1;
        return @min(n, self.s.len - self.i);
    }

    fn codepoint(self: Cursor) u32 {
        const n = self.charLen();
        if (n == 0) return 0;
        return std.unicode.utf8Decode(self.s[self.i..][0..n]) catch self.s[self.i];
    }

    fn advance(self: *Cursor) void {
        self.i += self.charLen();
    }
};

fn upper(c: u32, nocase: bool) u32 {
    return if (nocase and c < 128) std.ascii.toUpper(@intCast(c)) else c;
}

/// Matches `[...]` at `p` (just past the `[`) against the character at `s`, returning
/// the pattern position past the `]`, or null on no match or an unclosed bracket.
fn bracket(p_in: Cursor, s: Cursor, flags: u32) ?usize {
    const nocase = flags & FNM_CASEFOLD != 0;
    const escape = flags & FNM_NOESCAPE == 0;
    var p = p_in;
    var ok = false;
    var not = false;
    if (p.atEnd()) return null;
    if (p.at(0) == '!' or p.at(0) == '^') {
        not = true;
        p.i += 1;
    }
    const subject = s.s[s.i..][0..s.charLen()];
    const c1 = upper(s.codepoint(), nocase);
    while (p.at(0) != ']') {
        var t1 = p;
        if (escape and t1.at(0) == '\\') t1.i += 1;
        if (t1.atEnd()) return null;
        const r1 = t1.charLen();
        p.i = t1.i + r1;
        if (p.atEnd()) return null;
        if (p.at(0) == '-' and p.at(1) != ']') {
            var t2 = p;
            t2.i += 1;
            if (escape and t2.at(0) == '\\') t2.i += 1;
            if (t2.atEnd()) return null;
            p.i = t2.i + t2.charLen();
            if (ok) continue;
            if (std.mem.eql(u8, t1.s[t1.i..][0..r1], subject) or std.mem.eql(u8, t2.s[t2.i..][0..t2.charLen()], subject)) {
                ok = true;
                continue;
            }
            if (c1 < upper(t1.codepoint(), nocase)) continue;
            if (c1 > upper(t2.codepoint(), nocase)) continue;
        } else {
            if (ok) continue;
            if (std.mem.eql(u8, t1.s[t1.i..][0..r1], subject)) {
                ok = true;
                continue;
            }
            if (!nocase or c1 != upper(t1.codepoint(), true)) continue;
        }
        ok = true;
    }
    return if (ok == not) null else p.i + 1;
}

/// One path component's worth of matching; under `FNM_PATHNAME` a `/` ends both.
fn matchSegment(p: *Cursor, s: *Cursor, flags: u32) bool {
    const period = flags & FNM_DOTMATCH == 0;
    const pathname = flags & FNM_PATHNAME != 0;
    const escape = flags & FNM_NOESCAPE == 0;
    const nocase = flags & FNM_CASEFOLD != 0;

    const isEnd = struct {
        fn f(c: Cursor, pn: bool) bool {
            return c.atEnd() or (pn and c.at(0) == '/');
        }
    }.f;
    const unescape = struct {
        fn f(c: Cursor, esc: bool) Cursor {
            var u = c;
            if (esc and u.at(0) == '\\') u.i += 1;
            return u;
        }
    }.f;

    var ptmp: ?usize = null;
    var stmp: ?usize = null;

    if (period and s.at(0) == '.' and unescape(p.*, escape).at(0) != '.') return false;

    while (true) {
        switch (p.at(0)) {
            '*' => {
                while (p.at(0) == '*') p.i += 1;
                if (isEnd(unescape(p.*, escape), pathname)) {
                    p.* = unescape(p.*, escape);
                    return true;
                }
                if (isEnd(s.*, pathname)) return false;
                ptmp = p.i;
                stmp = s.i;
                continue;
            },
            '?' => {
                if (isEnd(s.*, pathname)) return false;
                p.i += 1;
                s.advance();
                continue;
            },
            '[' => blk: {
                if (isEnd(s.*, pathname)) return false;
                var after = p.*;
                after.i += 1;
                if (bracket(after, s.*, flags)) |next| {
                    p.i = next;
                    s.advance();
                    continue;
                }
                break :blk;
            },
            else => {},
        }
        ordinary: {
            if (p.at(0) == '[') break :ordinary;
            p.* = unescape(p.*, escape);
            if (isEnd(s.*, pathname)) return isEnd(p.*, pathname);
            if (isEnd(p.*, pathname)) break :ordinary;
            const r = p.charLen();
            if (r <= s.s.len - s.i and std.mem.eql(u8, p.s[p.i..][0..r], s.s[s.i..][0..r])) {
                p.i += r;
                s.i += r;
                continue;
            }
            if (!nocase) break :ordinary;
            if (upper(p.codepoint(), true) != upper(s.codepoint(), true)) break :ordinary;
            p.i += r;
            s.advance();
            continue;
        }
        // Failed here: let the last `*` swallow one more character.
        if (ptmp != null and stmp != null) {
            p.i = ptmp.?;
            var st = Cursor{ .s = s.s, .i = stmp.? };
            st.advance();
            stmp = st.i;
            s.i = st.i;
            continue;
        }
        return false;
    }
}

pub fn fnmatch(pattern: []const u8, string: []const u8, flags: u32) bool {
    var p = Cursor{ .s = pattern };
    var s = Cursor{ .s = string };
    if (flags & FNM_PATHNAME == 0) return matchSegment(&p, &s, flags);

    const period = flags & FNM_DOTMATCH == 0;
    var ptmp: ?usize = null;
    var stmp: ?usize = null;
    while (true) {
        if (p.at(0) == '*' and p.at(1) == '*' and p.at(2) == '/') {
            while (p.at(0) == '*' and p.at(1) == '*' and p.at(2) == '/') p.i += 3;
            ptmp = p.i;
            stmp = s.i;
        }
        if (matchSegment(&p, &s, flags)) {
            while (!s.atEnd() and s.at(0) != '/') s.advance();
            if (!p.atEnd() and !s.atEnd()) {
                p.i += 1;
                s.i += 1;
                continue;
            }
            if (p.atEnd() and s.atEnd()) return true;
        }
        // Failed: let the last `**/` take one more directory.
        if (ptmp != null and stmp != null) {
            var st = Cursor{ .s = string, .i = stmp.? };
            if (!(period and st.at(0) == '.')) {
                while (!st.atEnd() and st.at(0) != '/') st.advance();
                if (!st.atEnd()) {
                    p.i = ptmp.?;
                    st.i += 1;
                    stmp = st.i;
                    s.i = st.i;
                    continue;
                }
            }
        }
        return false;
    }
}

const testing = std.testing;
const Process = @import("process.zig").Process;
const Scratch = @import("io.zig").Scratch;

test "fnmatch: wildcards, brackets, escapes, and a leading dot" {
    const cases = [_]struct { []const u8, []const u8, u32, bool }{
        .{ "*.c", "a.c", 0, true },
        .{ "*", ".x", 0, false },
        .{ "*", ".x", FNM_DOTMATCH, true },
        .{ ".*", ".x", 0, true },
        .{ "?x", ".x", 0, false },
        .{ "*", "a/b", 0, true },
        .{ "*", "a/b", FNM_PATHNAME, false },
        .{ "a?b", "a/b", FNM_PATHNAME, false },
        .{ "**/b", "a/x/b", FNM_PATHNAME, true },
        .{ "**/b", "b", FNM_PATHNAME, true },
        .{ "**/b", ".a/b", FNM_PATHNAME, false },
        .{ "*/b", "a/.b", FNM_PATHNAME, false },
        .{ "a*b*c", "aXbYbc", 0, true },
        .{ "[a-c]", "b", 0, true },
        .{ "[!a]", "b", 0, true },
        .{ "[^a]", "a", 0, false },
        .{ "[a-]", "-", 0, true },
        .{ "[]", "]", 0, false },
        .{ "A", "a", FNM_CASEFOLD, true },
        .{ "A", "a", 0, false },
        .{ "\\*", "*", 0, true },
        .{ "\\*", "\\*", FNM_NOESCAPE, true },
        .{ "?", "é", 0, true },
        .{ "é?", "éx", 0, true },
    };
    for (cases) |c| {
        testing.expectEqual(c[3], fnmatch(c[0], c[1], c[2])) catch |err| {
            std.debug.print("fnmatch({s}, {s}, {d})\n", .{ c[0], c[1], c[2] });
            return err;
        };
    }
}

test "File.fnmatch expands braces only under FNM_EXTGLOB" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\[File.fnmatch("{a,b}", "a"), File.fnmatch("{a,b}", "a", File::FNM_EXTGLOB),
        \\ File.fnmatch?("{a,b}{c,d}", "bd", File::FNM_EXTGLOB), File.fnmatch("*", "a/b", File::FNM_PATHNAME)].inspect
    );
    try testing.expectEqualStrings("[false, true, true, false]", v.cast(RString).slice());
}

test "NULL and the FNM flags live in File::Constants, so IO sees them too" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\[IO::NULL, IO::FNM_CASEFOLD, File.const_defined?(:NULL, false),
        \\ File::Constants.const_defined?(:FNM_SYSCASE, false)].inspect
    );
    try testing.expectEqualStrings("[\"/dev/null\", 8, false, true]", v.cast(RString).slice());
}

fn globTree(mem: std.mem.Allocator) !Scratch {
    var scratch = try Scratch.init(mem);
    errdefer scratch.deinit();
    for ([_][]const u8{ "sub/deep", "sub/.hdir", "other" }) |d| try scratch.makeDir(d);
    for ([_][]const u8{ "a.c", "b.c", "c.h", ".hid.c", "sub/d.c", "sub/e.h", "sub/deep/f.c", "sub/.hdir/g.c", "other/h.c", "x[1].c" }) |f| try scratch.write(f, "");
    try scratch.symlink("sub", "link");
    try scratch.symlink("nowhere", "dangle");
    return scratch;
}

fn expectGlob(vm: *Process, mem: std.mem.Allocator, scratch: Scratch, want: []const u8, comptime src: []const u8) !void {
    const base = try std.fmt.allocPrint(mem, "base = \"{s}\"\n", .{scratch.root});
    defer mem.free(base);
    const code = try std.mem.concat(mem, u8, &.{ base, src });
    defer mem.free(code);
    try testing.expectEqualStrings(want, (try vm.evalString(mem, code)).cast(RString).slice());
}

test "Dir.glob matches each component and returns the matches sorted" {
    const mem = testing.allocator;
    var scratch = try globTree(mem);
    defer scratch.deinit();
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try expectGlob(vm, mem, scratch,
        \\[["a.c", "b.c", "c.h", "dangle", "link", "other", "sub", "x[1].c"], ["a.c", "b.c", "x[1].c", "c.h"], ["sub/d.c", "sub/deep", "sub/e.h"], ["link/d.c", "other/h.c", "sub/d.c"], ["link/", "other/", "sub/"], ["x[1].c"], [], ["dangle"], ["sub/"]]
    ,
        \\[Dir.glob("*", base: base), Dir.glob("*.{c,h}", base: base), Dir.glob("sub/*", base: base),
        \\ Dir.glob("*/*.c", base: base), Dir.glob("*/", base: base), Dir.glob("x\\[1\\].c", base: base),
        \\ Dir.glob("x[1].c", base: base), Dir.glob("dangle", base: base), Dir.glob("sub/", base: base)].inspect
    );
}

test "Dir.glob's ** descends real directories only, and dotfiles only under FNM_DOTMATCH" {
    const mem = testing.allocator;
    var scratch = try globTree(mem);
    defer scratch.deinit();
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try expectGlob(vm, mem, scratch,
        \\[["a.c", "b.c", "other/h.c", "sub/d.c", "sub/deep/f.c", "x[1].c"], ["other/", "sub/", "sub/deep/"], [".", ".hid.c"], [".hid.c", "sub/.hdir"], [".hid.c", "a.c", "b.c", "other/h.c", "sub/.hdir/g.c", "sub/d.c", "sub/deep/f.c", "x[1].c"], ["sub/d.c", "sub/deep", "sub/e.h"]]
    ,
        \\[Dir.glob("**/*.c", base: base), Dir.glob("**/", base: base), Dir.glob(".*", base: base),
        \\ Dir.glob("**/.*", base: base), Dir.glob("**/*.c", File::FNM_DOTMATCH, base: base), Dir.glob("sub/**", base: base)].inspect
    );
}

test "Dir[] takes several patterns, and Dir.glob an Array of them or a block" {
    const mem = testing.allocator;
    var scratch = try globTree(mem);
    defer scratch.deinit();
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try expectGlob(vm, mem, scratch,
        \\[["c.h", "sub/e.h"], ["c.h", "sub/e.h"], nil, ["c.h"], [], "nul-separated glob pattern is deprecated"]
    ,
        \\seen = []
        \\r = Dir.glob("*.h", base: base) { |f| seen << f }
        \\[Dir["*.h", "sub/*.h", base: base], Dir.glob(["*.h", "sub/*.h"], base: base), r, seen, Dir.glob("{a", base: base),
        \\ (begin; Dir.glob("a\0b"); rescue ArgumentError => e; e.message; end)].inspect
    );
}

test "Dir.mkdir creates a directory and raises for one that exists" {
    const mem = testing.allocator;
    var scratch = try Scratch.init(mem);
    defer scratch.deinit();
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const src = try std.fmt.allocPrint(mem,
        \\base = "{s}"
        \\made = Dir.mkdir(File.join(base, "fresh"))
        \\again = begin; Dir.mkdir(File.join(base, "fresh")); rescue SystemCallError => e; e.class; end
        \\[made, Dir.exist?(File.join(base, "fresh")), again].inspect
    , .{scratch.root});
    defer mem.free(src);
    const out = try vm.evalString(mem, src);
    try testing.expectEqualStrings("[0, true, Errno::EEXIST]", out.cast(RString).slice());
}

test "Dir.entries and Dir.children read a directory, raising for one that isn't there" {
    const mem = testing.allocator;
    var scratch = try globTree(mem);
    defer scratch.deinit();
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try expectGlob(vm, mem, scratch,
        \\[[".", "..", ".hdir", "d.c", "deep", "e.h"], [".hdir", "d.c", "deep", "e.h"], Errno::ENOENT, true, false]
    ,
        \\sub = File.join(base, "sub")
        \\missing = begin; Dir.entries(File.join(base, "nope")); rescue SystemCallError => e; e.class; end
        \\[Dir.entries(sub), Dir.children(sub), missing, Dir.exist?(sub), Dir.exist?(File.join(base, "a.c"))].inspect
    );
}

test "Dir entry methods return names in the requested encoding" {
    const mem = testing.allocator;
    var scratch = try globTree(mem);
    defer scratch.deinit();
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try expectGlob(vm, mem, scratch,
        \\[[#<Encoding:BINARY (ASCII-8BIT)>], [#<Encoding:BINARY (ASCII-8BIT)>], [#<Encoding:BINARY (ASCII-8BIT)>], [#<Encoding:UTF-8>], TypeError]
    ,
        \\sub = File.join(base, "sub")
        \\bad = begin; Dir.children(sub, encoding: 1); rescue TypeError => e; e.class; end
        \\[Dir.children(sub, encoding: "binary"), Dir.each_child(sub, encoding: Encoding::BINARY).to_a,
        \\ Dir.new(sub, encoding: Encoding::BINARY).children, Dir.entries(sub, encoding: "utf-8")].map { |a| a.map(&:encoding).uniq }.push(bad).inspect
    );
}
