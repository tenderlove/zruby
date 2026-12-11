const std = @import("std");
const builtin = @import("builtin");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RString = @import("string.zig").RString;
const Compiler = @import("frontend/compiler.zig").Compiler;
const RISeq = @import("iseq.zig").RISeq;
const RArray = @import("array.zig").RArray;
const io = @import("io.zig");
const encoding = @import("encoding.zig");

/// `Primitive.rb_load_file(path)`
pub fn builtinLoadFile(rt: *Runtime, path_arg: Value) Error!Value {
    if (!path_arg.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(path_arg)});
    }

    // Copied out before anything allocates: compiling moves the heap, and both the
    // path and the source outlive that.
    var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path_in = path_arg.cast(RString).slice();
    if (path_in.len >= pathbuf.len) return rt.raiseWith(rt.eLoadError, "path too long");
    @memcpy(pathbuf[0..path_in.len], path_in);
    pathbuf[path_in.len] = 0;
    const path = pathbuf[0..path_in.len];
    const path_z: [*:0]const u8 = @ptrCast(&pathbuf);

    if (namesDylibFile(path)) {
        return loadCExt(rt, path_z, path);
    }

    const src = try readFile(rt, path_z, path);
    defer rt.mem.free(src);

    const scope = rt.newScope();
    defer scope.release();
    // Held across `newFrameEntry`, which allocates.
    const iseq = scope.holdRef(Compiler.compileStringWithLabel(rt.mem, rt, src, path, "<top (required)>") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.RubyException => return error.RubyException,
        else => return rt.raisef(rt.eScriptError, "cannot compile {s} ({t})", .{ path, err }),
    });
    if (std.Io.Dir.cwd().realPathFileAlloc(rt.io, path, rt.mem)) |real| {
        defer rt.mem.free(real);
        const abs_id = try rt.intern(real);
        iseq.get().cast(RISeq).setAbsolutePathTree(abs_id);
    } else |_| {}
    _ = try runTopLevel(rt, iseq.get());
    return .qtrue;
}

/// A compiled program run the way `load` runs a file: `main` as self, top-level cref.
fn runTopLevel(rt: *Runtime, iseq: Value) Error!Value {
    const method = try rt.newFrameEntry(iseq, rt.top_cref);
    return rt.vm.callISeqMethod(method, rt.top_self, &.{});
}

/// `Primitive.rb_iseq_compile(src, path)`: `src` compiled as a top-level program.
pub fn builtinIseqCompile(rt: *Runtime, src: Value, path: Value) Error!Value {
    if (!src.isString()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(src)});
    if (!path.isString()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(path)});

    // Copied out: compiling moves the heap.
    const code = try rt.mem.dupe(u8, src.cast(RString).slice());
    defer rt.mem.free(code);
    const name = try rt.mem.dupe(u8, path.cast(RString).slice());
    defer rt.mem.free(name);

    return Compiler.compileStringNamed(rt.mem, rt, code, name) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.RubyException => return error.RubyException,
        else => return rt.raisef(rt.eScriptError, "cannot compile {s} ({t})", .{ name, err }),
    };
}

/// `Primitive.rb_iseq_eval(iseq)`
pub fn builtinIseqEval(rt: *Runtime, iseq: Value) Error!Value {
    return runTopLevel(rt, iseq);
}

// FIXME: I think we can implement this in Ruby eventually
pub fn builtinExpandRelative(rt: *Runtime, feature_arg: Value) Error!Value {
    if (!feature_arg.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(feature_arg)});
    }
    const vm = rt.vm;
    const iseq = vm.callerIseq() orelse
        return rt.raiseWith(rt.eLoadError, "cannot infer basepath of caller file");

    // Absolutize the calling file so the join below starts with '/' (pathish),
    // letting `require`'s resolver canonicalize the `..` away. realpath succeeds
    // because the caller file is, by definition, one we are executing.
    var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
    const caller = rt.shared.symbols.nameOf(iseq.origin_path);
    if (caller.len >= pathbuf.len) return rt.raiseWith(rt.eLoadError, "path too long");
    @memcpy(pathbuf[0..caller.len], caller);
    pathbuf[caller.len] = 0;

    var real: [std.fs.max_path_bytes]u8 = undefined;
    const resolved = std.c.realpath(@ptrCast(&pathbuf), &real) orelse
        return rt.raiseWith(rt.eLoadError, "cannot infer basepath of caller file");
    const dir = std.fs.path.dirname(std.mem.span(resolved)) orelse "/";

    const feature = feature_arg.cast(RString).slice();
    var joined: [std.fs.max_path_bytes]u8 = undefined;
    if (dir.len + 1 + feature.len >= joined.len) return rt.raiseWith(rt.eLoadError, "path too long");
    @memcpy(joined[0..dir.len], dir);
    joined[dir.len] = '/';
    @memcpy(joined[dir.len + 1 ..][0..feature.len], feature);
    return try rt.newString(joined[0 .. dir.len + 1 + feature.len]);
}

/// `Primitive.rb_file_dirname(path)` — `File.dirname`, a pure string operation.
pub fn builtinFileDirname(rt: *Runtime, path_arg: Value) Error!Value {
    if (!path_arg.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(path_arg)});
    }
    // `dir` slices into the argument, so copy it out before `newString` can move
    // the heap. A directory part over the path limit is not a real path.
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_arg.cast(RString).slice();
    const dir = std.fs.path.dirname(path) orelse if (path.len > 0 and path[0] == '/') "/" else ".";
    if (dir.len >= buf.len) return rt.raiseWith(rt.eArgumentError, "path too long");
    @memcpy(buf[0..dir.len], dir);
    return try rt.newString(buf[0..dir.len]);
}

/// `Primitive.rb_file_basename(path, suffix)`
pub fn builtinFileBasename(rt: *Runtime, path_arg: Value, suffix_arg: Value) Error!Value {
    if (!path_arg.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(path_arg)});
    }
    const path = path_arg.cast(RString).slice();
    if (path.len == 0) return try rt.newString("");
    var all_slashes = true;
    for (path) |c| {
        if (c != '/') {
            all_slashes = false;
            break;
        }
    }
    if (all_slashes) return try rt.newString("/");

    var base = std.fs.path.basename(path);
    if (!suffix_arg.isNil()) {
        if (!suffix_arg.isString()) {
            return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(suffix_arg)});
        }
        const suffix = suffix_arg.cast(RString).slice();
        if (std.mem.eql(u8, suffix, ".*")) {
            if (std.mem.lastIndexOfScalar(u8, base, '.')) |dot| {
                if (dot > 0) base = base[0..dot];
            }
        } else if (std.mem.endsWith(u8, base, suffix) and !std.mem.eql(u8, base, suffix)) {
            base = base[0 .. base.len - suffix.len];
        }
    }
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (base.len >= buf.len) return rt.raiseWith(rt.eArgumentError, "path too long");
    @memcpy(buf[0..base.len], base);
    return try rt.newString(buf[0..base.len]);
}

/// `expand_home` false is `File.absolute_path`, which leaves `~` alone.
pub fn builtinFileExpandPath(rt: *Runtime, path_arg: Value, dir_arg: Value, expand_home: Value) Error!Value {
    if (!path_arg.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(path_arg)});
    }

    // A relative path joins `dir`, so the two encodings have to agree.
    const path_in = path_arg.cast(RString).slice();
    const relative = path_in.len == 0 or path_in[0] != '/';
    const enc = if (relative and dir_arg.isString()) try encoding.check(rt, dir_arg, path_arg) else path_arg.encodingIndex();

    // Copy the path out before any allocation below can move the heap. `check`
    // only allocates to raise, so `path_in` is still good.
    var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
    if (path_in.len >= pathbuf.len) return rt.raiseWith(rt.eArgumentError, "path too long");
    @memcpy(pathbuf[0..path_in.len], path_in);
    var path: []const u8 = pathbuf[0..path_in.len];

    // `~` / `~/...` expand to the current user's home. `~user` isn't supported.
    var homebuf: [std.fs.max_path_bytes]u8 = undefined;
    if (expand_home.isTruthy() and path.len >= 1 and path[0] == '~' and (path.len == 1 or path[1] == '/')) {
        const home = std.mem.span(std.c.getenv("HOME") orelse
            return rt.raiseWith(rt.eArgumentError, "couldn't find HOME environment -- expanding `~'"));
        const rest = path[1..];
        if (home.len + rest.len >= homebuf.len) return rt.raiseWith(rt.eArgumentError, "path too long");
        @memcpy(homebuf[0..home.len], home);
        @memcpy(homebuf[home.len..][0..rest.len], rest);
        path = homebuf[0 .. home.len + rest.len];
    }

    // The base for a relative path: `dir` when it is a String, else the cwd (which
    // `std.fs.path.resolve` supplies for an all-relative set).
    var dirbuf: [std.fs.max_path_bytes]u8 = undefined;
    var dir: ?[]const u8 = null;
    if (dir_arg.isString()) {
        const d = dir_arg.cast(RString).slice();
        if (d.len >= dirbuf.len) return rt.raiseWith(rt.eArgumentError, "path too long");
        @memcpy(dirbuf[0..d.len], d);
        dir = dirbuf[0..d.len];
    }

    // The base for a relative `path`: `dir` if given, otherwise the cwd. `resolve`
    // makes the whole thing absolute; an absolute `path` just ignores the base.
    var cwdbuf: [std.fs.max_path_bytes]u8 = undefined;
    const base: []const u8 = dir orelse io.cwd(&cwdbuf) orelse
        return rt.raiseWith(rt.eArgumentError, "cannot determine current directory");

    var resbuf: [std.fs.max_path_bytes * 2]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&resbuf);
    const abs = std.fs.path.resolve(fba.allocator(), &.{ base, path }) catch
        return rt.raiseWith(rt.eArgumentError, "path too long");
    return try rt.newStringIn(abs, enc);
}

/// `Primitive.rb_find_feature(feature, exact)` — canonical absolute path, or nil.
/// `exact` looks for the name as given, with no `.rb` tried: what `load` wants.
///
/// A feature with a directory part resolves against the cwd; a bare one is looked up
/// in `$LOAD_PATH`. A feature naming a `.rb` file is looked for under that name; any
/// other gets `.rb` appended. A candidate the file system cannot load is skipped.
pub fn builtinFindFeature(rt: *Runtime, feature_arg: Value, exact_arg: Value) Error!Value {
    if (!feature_arg.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(feature_arg)});
    }

    // Copied out first: resolving allocates the result string, which can move this.
    var featbuf: [std.fs.max_path_bytes]u8 = undefined;
    const feature_in = feature_arg.cast(RString).slice();
    if (feature_in.len >= featbuf.len) return .qnil;
    @memcpy(featbuf[0..feature_in.len], feature_in);
    const feature = featbuf[0..feature_in.len];

    const named_direct = exact_arg.isTruthy() or namesRubyFile(feature) or namesDylibFile(feature);
    if (isPathish(feature)) return resolve(rt, feature, named_direct);

    const scope = rt.newScope();
    defer scope.release();
    const load_path = scope.holdRef(rt.globalGet(try rt.intern("$LOAD_PATH")));
    if (!load_path.get().isArray()) return .qnil;

    var i: usize = 0;
    while (i < load_path.get().cast(RArray).len()) : (i += 1) {
        const entry = try load_path.get().cast(RArray).get(@intCast(i));
        if (!entry.isString()) continue;

        // Joined into a buffer, not a Ruby String: allocating here would move the array.
        var joined: [std.fs.max_path_bytes]u8 = undefined;
        const dir = entry.cast(RString).slice();
        if (dir.len + 1 + feature.len >= joined.len) continue;
        @memcpy(joined[0..dir.len], dir);
        joined[dir.len] = '/';
        @memcpy(joined[dir.len + 1 ..][0..feature.len], feature);

        const found = try resolve(rt, joined[0 .. dir.len + 1 + feature.len], named_direct);
        if (!found.isNil()) return found;
    }
    return .qnil;
}

fn namesRubyFile(feature: []const u8) bool {
    const base = feature[if (std.mem.lastIndexOfScalar(u8, feature, '/')) |i| i + 1 else 0..];
    return std.mem.endsWith(u8, base, ".rb");
}

fn namesDylibFile(feature: []const u8) bool {
    const base = feature[if (std.mem.lastIndexOfScalar(u8, feature, '/')) |i| i + 1 else 0..];
    return std.mem.endsWith(u8, base, ".bundle") or
        std.mem.endsWith(u8, base, ".so") or
        std.mem.endsWith(u8, base, ".dylib");
}

fn loadCExt(rt: *Runtime, path_z: [*:0]const u8, path: []const u8) Error!Value {
    var lib = std.DynLib.openZ(path_z) catch |err| {
        return rt.raisef(rt.eLoadError, "cannot load {s}: {s}", .{ path, @errorName(err) });
    };

    const filename = std.fs.path.basename(path);
    const stem = if (std.mem.lastIndexOfScalar(u8, filename, '.')) |dot|
        filename[0..dot]
    else
        filename;

    const init_sym = rt.mem.allocSentinel(u8, stem.len + 5, 0) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer rt.mem.free(init_sym);
    _ = std.fmt.bufPrint(init_sym, "Init_{s}", .{stem}) catch
        return rt.raiseWith(rt.eLoadError, "extension name too long");

    const InitFn = *const fn () callconv(.c) void;
    const init_fn = lib.lookup(InitFn, init_sym) orelse {
        return rt.raisef(rt.eLoadError, "cannot find {s} in {s}", .{ init_sym, path });
    };

    const bridge = @import("capi/bridge.zig");
    bridge.setCurrentRuntime(rt);

    var c_frame = bridge.CCallFrame{
        .prev = rt.vm.ec.c_call_frame,
        .entry_sp = bridge.readSp(),
    };
    rt.vm.ec.c_call_frame = &c_frame;
    defer rt.vm.ec.c_call_frame = c_frame.prev;

    try bridge.callCInit(init_fn);
    return .qtrue;
}

fn resolve(rt: *Runtime, candidate: []const u8, named_direct: bool) Error!Value {
    // Named outright, so there is no second candidate to fall back to
    // (except `.so` -> `.bundle` on macOS, matching CRuby).
    if (named_direct) {
        if (try canonicalize(rt, candidate)) |c| return c;
        if (builtin.os.tag == .macos and std.mem.endsWith(u8, candidate, ".so")) {
            var with_bundle: [std.fs.max_path_bytes]u8 = undefined;
            const stem_len = candidate.len - 3;
            if (stem_len + ".bundle".len < with_bundle.len) {
                @memcpy(with_bundle[0..stem_len], candidate[0..stem_len]);
                @memcpy(with_bundle[stem_len..][0..".bundle".len], ".bundle");
                if (try canonicalize(rt, with_bundle[0 .. stem_len + ".bundle".len])) |c| return c;
            }
        }
        return .qnil;
    }

    var with_ext: [std.fs.max_path_bytes]u8 = undefined;

    // 1. Try .rb
    if (candidate.len + 3 < with_ext.len) {
        @memcpy(with_ext[0..candidate.len], candidate);
        @memcpy(with_ext[candidate.len..][0..3], ".rb");
        if (try canonicalize(rt, with_ext[0 .. candidate.len + 3])) |c| return c;
    }

    // 2. Try platform dlext (.bundle on macOS, .so on Linux)
    const dlext = switch (builtin.os.tag) {
        .macos => ".bundle",
        else => ".so",
    };
    if (candidate.len + dlext.len < with_ext.len) {
        @memcpy(with_ext[0..candidate.len], candidate);
        @memcpy(with_ext[candidate.len..][0..dlext.len], dlext);
        if (try canonicalize(rt, with_ext[0 .. candidate.len + dlext.len])) |c| return c;
    }

    // 3. Fallback for .so on macOS
    if (builtin.os.tag == .macos and candidate.len + 3 < with_ext.len) {
        @memcpy(with_ext[0..candidate.len], candidate);
        @memcpy(with_ext[candidate.len..][0..3], ".so");
        if (try canonicalize(rt, with_ext[0 .. candidate.len + 3])) |c| return c;
    }

    return .qnil;
}

/// The canonical form of a path `require` may load, or null. Both halves matter: a
/// name that resolves but cannot be loaded — a directory, or a file this process
/// cannot open — is not a hit, and the search moves on to the next candidate.
fn canonicalize(rt: *Runtime, path: []const u8) Error!?Value {
    var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len >= pathbuf.len) return null;
    @memcpy(pathbuf[0..path.len], path);
    pathbuf[path.len] = 0;
    if (!loadable(@ptrCast(&pathbuf))) return null;

    var out: [std.fs.max_path_bytes]u8 = undefined;
    const resolved = std.c.realpath(@ptrCast(&pathbuf), &out) orelse return null;
    return try rt.newString(std.mem.span(resolved));
}

/// CRuby's `rb_file_load_ok`: open the candidate and keep it only if it is a regular
/// file, a FIFO or a character device. `O_NONBLOCK` because opening an empty FIFO
/// otherwise waits for a writer.
fn loadable(path_z: [*:0]const u8) bool {
    const fd = std.c.open(path_z, .{ .ACCMODE = .RDONLY, .NONBLOCK = true }, @as(c_uint, 0));
    if (fd < 0) return false;
    defer _ = std.c.close(fd);

    const mode = fstatMode(fd) orelse return false;
    return std.c.S.ISREG(mode) or std.c.S.ISFIFO(mode) or std.c.S.ISCHR(mode);
}

/// `fstat`'s `st_mode` for an open fd, or null on error. Zig's `std.c.fstat` is
/// `void` on Linux (glibc inlines `fstat` over `__fxstat`, so there is no symbol
/// to bind), and `std.posix`/`std.fs.File` no longer expose a libc-free fd-stat
/// outside the `Io` object model. So branch: `std.c.fstat` on Darwin/BSD, the
/// `statx` syscall (the only fd-stat `std.os.linux` wraps) on Linux.
fn fstatMode(fd: c_int) ?std.c.mode_t {
    switch (builtin.os.tag) {
        .linux => {
            const linux = std.os.linux;
            var stx: linux.Statx = undefined;
            const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &stx);
            if (linux.errno(rc) != .SUCCESS) return null;
            return stx.mode;
        },
        else => {
            var st: std.c.Stat = undefined;
            if (std.c.fstat(fd, &st) < 0) return null;
            return st.mode;
        },
    }
}

/// A path to resolve against the cwd rather than search for. `~` is not expanded yet.
fn isPathish(feature: []const u8) bool {
    return std.mem.startsWith(u8, feature, "/") or
        std.mem.startsWith(u8, feature, "./") or
        std.mem.startsWith(u8, feature, "../");
}

fn readFile(rt: *Runtime, path_z: [*:0]const u8, path: []const u8) Error![]u8 {
    const fd = std.c.open(path_z, .{ .ACCMODE = .RDONLY }, @as(c_uint, 0));
    if (fd < 0) {
        // CRuby's wording, and the reason `LoadError` sits under `ScriptError`.
        return rt.raisef(rt.eLoadError, "cannot load such file -- {s}", .{path});
    }
    defer _ = std.c.close(fd);

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(rt.mem);

    var chunk: [8192]u8 = undefined;
    while (true) {
        const n = std.c.read(fd, &chunk, chunk.len);
        if (n < 0) return rt.raisef(rt.eLoadError, "cannot read {s}", .{path});
        if (n == 0) break;
        try buf.appendSlice(rt.mem, chunk[0..@intCast(n)]);
    }
    return buf.toOwnedSlice(rt.mem);
}

const testing = std.testing;
const Process = @import("process.zig").Process;

// This is just for managing temporary files for test.
const Fixture = struct {
    tmp: testing.TmpDir,
    dir: []const u8,

    fn init(mem: std.mem.Allocator) !Fixture {
        const tmp = testing.tmpDir(.{});
        const dir = try std.fmt.allocPrint(mem, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        errdefer mem.free(dir);
        return .{ .tmp = tmp, .dir = dir };
    }

    fn write(self: *Fixture, name: []const u8, body: []const u8) !void {
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = body });
    }

    fn mkdir(self: *Fixture, name: []const u8) !void {
        try self.tmp.dir.createDirPath(testing.io, name);
    }

    fn unreadable(self: *Fixture, name: []const u8) !void {
        const f = try self.tmp.dir.openFile(testing.io, name, .{});
        defer f.close(testing.io);
        try f.setPermissions(testing.io, @fromBackingInt(@intCast(0)));
    }

    /// A Ruby string literal naming `name` inside the fixture dir.
    fn pathLiteral(self: Fixture, mem: std.mem.Allocator, name: []const u8) ![]u8 {
        return std.fmt.allocPrint(mem, "\"{s}/{s}\"", .{ self.dir, name });
    }

    /// `program` with `{[dir]s}` filled in, prefixed by a `$LOAD_PATH` push.
    fn script(self: Fixture, mem: std.mem.Allocator, comptime program: []const u8) ![]u8 {
        return std.fmt.allocPrint(mem, "$LOAD_PATH << \"{[dir]s}\"\n" ++ program, .{ .dir = self.dir });
    }

    fn deinit(self: *Fixture, mem: std.mem.Allocator) void {
        mem.free(self.dir);
        self.tmp.cleanup();
    }
};

test "load runs a file's body, and its definitions outlive the load" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.write("lib.rb",
        \\class Greeter
        \\  def greet
        \\    7
        \\  end
        \\end
        \\$after_load = 42
        \\
    );

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const lib = try fx.pathLiteral(mem, "lib.rb");
    defer mem.free(lib);

    // The class body's ISeq is garbage once `load` returns; the method's is not,
    // because its `RMethod` holds it.
    const src = try std.mem.concat(mem, u8, &.{
        "load(", lib, ")\nGreeter.new.greet + $after_load\n",
    });
    defer mem.free(src);

    try testing.expectEqual(49, (try vm.evalString(mem, src)).toInt());
}

test "InstructionSequence.compile returns an ISeq that eval runs at the top level" {
    const mem = testing.allocator;

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\X = 1
        \\iseq = RubyVM::InstructionSequence.compile("def from_iseq = X + 1; [self.to_s, from_iseq]")
        \\[iseq.class, iseq.eval, RubyVM::InstructionSequence.compile("").eval].inspect
    );
    try testing.expectEqualStrings("[RubyVM::InstructionSequence, [\"main\", 2], nil]", out.cast(RString).slice());
}

test "the loading frame's locals survive the re-entry" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    // Enough work to spill and to allocate, so a load that failed to save the
    // register file would come back with the caller's locals clobbered.
    try fx.write("busy.rb",
        \\x = 0
        \\[1, 2, 3, 4, 5].each { |i| x = x + i }
        \\class Busy
        \\  def v
        \\    "s"
        \\  end
        \\end
        \\
    );

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const busy = try fx.pathLiteral(mem, "busy.rb");
    defer mem.free(busy);

    const src = try std.mem.concat(mem, u8, &.{
        "a = 1\nb = 2\nc = 3\nload(", busy, ")\na + b + c\n",
    });
    defer mem.free(src);

    try testing.expectEqual(6, (try vm.evalString(mem, src)).toInt());
}

test "an exception from a loaded file unwinds to the loading frame" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.write("boom.rb", "raise ArgumentError, \"boom\"\n");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const boom = try fx.pathLiteral(mem, "boom.rb");
    defer mem.free(boom);

    // Needs a current `self.fp` at the `.invokebuiltin` call: the loaded frame's
    // `prev_fp` is what `VM.unwind` walks back to this `rescue`.
    const src = try std.mem.concat(mem, u8, &.{
        "begin\n  load(", boom, ")\n  1\nrescue ArgumentError\n  2\nend\n",
    });
    defer mem.free(src);

    try testing.expectEqual(2, (try vm.evalString(mem, src)).toInt());
}

test "loading a missing file raises LoadError" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const caught = try vm.evalString(mem,
        \\begin
        \\  load("./no/such/file.rb")
        \\  1
        \\rescue LoadError
        \\  2
        \\end
    );
    try testing.expectEqual(2, caught.toInt());
}

test "require runs a feature once, then answers false" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.write("dep.rb", "$dep_runs = ($dep_runs || 0) + 1\n");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const src = try fx.script(mem,
        \\first = require("dep")
        \\again = require("dep")
        \\[first, again, $dep_runs]
    );
    defer mem.free(src);

    const out = try vm.evalString(mem, src);
    try testing.expectEqual(Value.qtrue, try out.cast(RArray).get(0));
    try testing.expectEqual(Value.qfalse, try out.cast(RArray).get(1));
    try testing.expectEqual(1, (try out.cast(RArray).get(2)).toInt());
}

test "one file reached by two names loads once" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.write("dep.rb", "$dep_runs = ($dep_runs || 0) + 1\n");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The bare feature, the same feature spelled with its suffix, and a
    // cwd-relative path: canonicalizing before the index lookup collapses all three.
    const src = try fx.script(mem,
        \\require("dep")
        \\require("dep.rb")
        \\require("./{[dir]s}/dep.rb")
        \\[$dep_runs, $LOADED_FEATURES.length]
    );
    defer mem.free(src);

    const out = try vm.evalString(mem, src);
    try testing.expectEqual(1, (try out.cast(RArray).get(0)).toInt());
    try testing.expectEqual(1, (try out.cast(RArray).get(1)).toInt());
}

test "a circular require answers false instead of looping" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.write("a.rb",
        \\$a_runs = ($a_runs || 0) + 1
        \\require "b"
        \\$a_done = true
        \\
    );
    try fx.write("b.rb",
        \\$b_saw_a = require("a")
        \\$b_saw_features = $LOADED_FEATURES.length
        \\
    );

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `a` goes into `LOADING` before its body runs, so `b`'s require of `a` sees it.
    const src = try fx.script(mem,
        \\require "a"
        \\[$a_runs, $b_saw_a, $a_done, $b_saw_features]
    );
    defer mem.free(src);

    const out = try vm.evalString(mem, src);
    try testing.expectEqual(1, (try out.cast(RArray).get(0)).toInt());
    try testing.expectEqual(Value.qfalse, try out.cast(RArray).get(1));
    try testing.expectEqual(Value.qtrue, try out.cast(RArray).get(2));
    // Nothing has finished loading yet, so neither file is in the array — the
    // in-progress marker lives in `LOADING`, as MRI's does in `loading_tbl`.
    try testing.expectEqual(0, (try out.cast(RArray).get(3)).toInt());
}

test "a require that raises is not remembered as loaded" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.write("flaky.rb",
        \\$flaky_runs = ($flaky_runs || 0) + 1
        \\raise ArgumentError, "flaky" if $flaky_runs == 1
        \\
    );

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const src = try fx.script(mem,
        \\begin
        \\  require "flaky"
        \\rescue ArgumentError
        \\  $rescued = true
        \\end
        \\[$rescued, require("flaky"), $flaky_runs, $LOADED_FEATURES.length]
    );
    defer mem.free(src);

    const out = try vm.evalString(mem, src);
    try testing.expectEqual(Value.qtrue, try out.cast(RArray).get(0));
    // The retry runs the body again and succeeds this time.
    try testing.expectEqual(Value.qtrue, try out.cast(RArray).get(1));
    try testing.expectEqual(2, (try out.cast(RArray).get(2)).toInt());
    // Only the successful load is recorded.
    try testing.expectEqual(1, (try out.cast(RArray).get(3)).toInt());
}

test "requiring a feature that is not on the load path raises LoadError" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const caught = try vm.evalString(mem,
        \\begin
        \\  require "no_such_feature"
        \\  1
        \\rescue LoadError
        \\  2
        \\end
    );
    try testing.expectEqual(2, caught.toInt());
}

test "a require candidate the file system cannot load is skipped" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    // A directory with the feature's name, sitting where the file would be looked for.
    try fx.mkdir("pkg/dep");
    try fx.write("pkg/dep.rb", "$from = :rb\n");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `pkg/dep` resolves as a name and opens as a directory. Answering it would both
    // load nothing and hide the file beside it.
    const src = try fx.script(mem,
        \\require "pkg/dep"
        \\$from
    );
    defer mem.free(src);
    try testing.expectEqual(try vm.evalString(mem, ":rb"), try vm.evalString(mem, src));
}

test "a directory earlier on the load path does not end the search" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.mkdir("dep");

    var fx2 = try Fixture.init(mem);
    defer fx2.deinit(mem);
    try fx2.write("dep.rb", "$from = :second\n");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const src = try std.fmt.allocPrint(mem,
        \\$LOAD_PATH << "{s}"
        \\$LOAD_PATH << "{s}"
        \\require "dep"
        \\$from
    , .{ fx.dir, fx2.dir });
    defer mem.free(src);
    try testing.expectEqual(try vm.evalString(mem, ":second"), try vm.evalString(mem, src));
}

test "load searches $LOAD_PATH for a relative name as given, and a directory there does not end the search" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.mkdir("foo");

    var fx2 = try Fixture.init(mem);
    defer fx2.deinit(mem);
    try fx2.write("foo", "$ok = :ok\n");
    try fx2.write("foo.rb", "$ok = :wrong_file\n");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const src = try std.fmt.allocPrint(mem,
        \\$LOAD_PATH.replace(["{s}", "{s}"])
        \\load "foo"
        \\$ok
    , .{ fx.dir, fx2.dir });
    defer mem.free(src);
    try testing.expectEqual(try vm.evalString(mem, ":ok"), try vm.evalString(mem, src));
}

test "$: and $-I are $LOAD_PATH, and $\" is $LOADED_FEATURES" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\$: << "x"
        \\[$:.equal?($LOAD_PATH), $-I.equal?($LOAD_PATH), $".equal?($LOADED_FEATURES), $LOAD_PATH.last, defined?($:), defined?($")].inspect
    );
    try testing.expectEqualStrings(
        \\[true, true, true, "x", "global-variable", "global-variable"]
    , out.cast(RString).slice());
}

test "two threads requiring the same feature at once both see it loaded once" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.write("shared.rb",
        \\sleep 0.05
        \\$loads += 1
        \\module Shared; end
    );

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const prefix = try std.fmt.allocPrint(mem, "$LOAD_PATH << \"{s}\"\n", .{fx.dir});
    defer mem.free(prefix);
    const src = try std.mem.concat(mem, u8, &.{ prefix,
        \\$loads = 0
        \\vs = (1..2).map { Thread.start { require "shared"; Shared } }.map(&:value)
        \\[vs[0] == Shared, vs[1] == Shared, $loads].inspect
    });
    defer mem.free(src);
    const out = try vm.evalString(mem, src);
    try testing.expectEqualStrings("[true, true, 1]", out.cast(RString).slice());
}

test "an unreadable candidate is skipped too" {
    // Root opens it anyway, so there is nothing to observe.
    if (std.c.geteuid() == 0) return error.SkipZigTest;

    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.write("dep.rb", "$from = :unreadable\n");
    try fx.unreadable("dep.rb");

    var fx2 = try Fixture.init(mem);
    defer fx2.deinit(mem);
    try fx2.write("dep.rb", "$from = :second\n");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Whether a name resolves and whether this process can read it are different
    // questions, and `require` asks the second one.
    const src = try std.fmt.allocPrint(mem,
        \\$LOAD_PATH << "{s}"
        \\$LOAD_PATH << "{s}"
        \\require "dep"
        \\$from
    , .{ fx.dir, fx2.dir });
    defer mem.free(src);
    try testing.expectEqual(try vm.evalString(mem, ":second"), try vm.evalString(mem, src));
}

test "the feature's extension picks the file to look for" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.write("plain", "$from = :extensionless\n");
    try fx.write("conf.json", "$from = :bare\n");
    try fx.write("conf.json.rb", "$from = :json_rb\n");
    try fx.write("dep.rb", "$from = :rb\n");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Only `.rb` names a file outright. Every other feature — no extension, or one
    // Ruby does not know — is a name to append `.rb` to, so a file sitting under the
    // bare name is not what `require` answers.
    for ([_]struct { feature: []const u8, want: []const u8 }{
        .{ .feature = "dep", .want = ":rb" },
        .{ .feature = "dep.rb", .want = ":rb" },
        .{ .feature = "conf.json", .want = ":json_rb" },
    }) |c| {
        const src = try std.fmt.allocPrint(mem,
            \\$LOAD_PATH << "{s}"
            \\require "{s}"
            \\$from
        , .{ fx.dir, c.feature });
        defer mem.free(src);
        try testing.expectEqual(try vm.evalString(mem, c.want), try vm.evalString(mem, src));
    }

    // A file named `plain` is not a feature at all.
    const src = try fx.script(mem,
        \\begin
        \\  require "plain"
        \\rescue LoadError => e
        \\  e.message
        \\end
    );
    defer mem.free(src);
    const msg = try vm.evalString(mem, src);
    try testing.expectEqualStrings("cannot load such file -- plain", msg.cast(RString).slice());
}

test "$LOADED_FEATURES records a canonical absolute path" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.write("dep.rb", "1\n");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const src = try fx.script(mem,
        \\require "dep"
        \\$LOADED_FEATURES[0]
    );
    defer mem.free(src);

    const entry = try vm.evalString(mem, src);
    const path = entry.cast(RString).slice();
    try testing.expect(std.mem.startsWith(u8, path, "/"));
    try testing.expect(std.mem.endsWith(u8, path, "/dep.rb"));
}

test "deleting a $LOADED_FEATURES entry makes the next require re-run the file" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.write("dep.rb", "$dep_runs = ($dep_runs || 0) + 1\n");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The array is the authority, not a cache of one, so dropping the entry is
    // enough to make the feature loadable again — as in MRI.
    const src = try fx.script(mem,
        \\require "dep"
        \\$LOADED_FEATURES.delete($LOADED_FEATURES[0])
        \\again = require("dep")
        \\[again, $dep_runs, $LOADED_FEATURES.length]
    );
    defer mem.free(src);

    const out = try vm.evalString(mem, src);
    try testing.expectEqual(Value.qtrue, try out.cast(RArray).get(0));
    try testing.expectEqual(2, (try out.cast(RArray).get(1)).toInt());
    try testing.expectEqual(1, (try out.cast(RArray).get(2)).toInt());
}

test "-I splits on colons, drops empty segments, and require finds each directory" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.write("one.rb", "$one = 1\n");

    var fx2 = try Fixture.init(mem);
    defer fx2.deinit(mem);
    try fx2.write("two.rb", "$two = 2\n");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Doubled and trailing separators are the interesting part: Ruby drops them
    // rather than putting "" on the path.
    const spec = try std.fmt.allocPrint(mem, "{s}::{s}:", .{ fx.dir, fx2.dir });
    defer mem.free(spec);
    try vm.pushIncludePath(spec);

    const load_path = try vm.globalGet("$LOAD_PATH");
    try testing.expectEqual(2, load_path.cast(RArray).len());

    // The fixture dirs are relative, so this also pins that they were expanded —
    // which is what makes a `-I` entry survive the program changing directory.
    for (0..2) |i| {
        const entry = (try load_path.cast(RArray).get(@intCast(i))).cast(RString).slice();
        try testing.expect(std.fs.path.isAbsolute(entry));
    }

    try testing.expectEqual(3, (try vm.evalString(mem,
        \\require "one"
        \\require "two"
        \\$one + $two
    )).toInt());
}

test "-I keeps a ./ entry exactly as written, and only that" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `expand_include_path` short-circuits on a `./` prefix and normalizes nothing,
    // so the `..` stays in. Anything else resolves against the cwd.
    try vm.pushIncludePath("./a/../b:c/../d");

    const load_path = try vm.globalGet("$LOAD_PATH");
    try testing.expectEqual(2, load_path.cast(RArray).len());
    try testing.expectEqualStrings("./a/../b", (try load_path.cast(RArray).get(0)).cast(RString).slice());

    const resolved = (try load_path.cast(RArray).get(1)).cast(RString).slice();
    try testing.expect(std.fs.path.isAbsolute(resolved));
    try testing.expect(std.mem.endsWith(u8, resolved, "/d"));
}

test "Process.require and Process.requireRescue load features or capture exceptions" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.write("req_test.rb", "$req_val = 42\n");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    try vm.pushIncludePath(fx.dir);

    const res = try vm.require("req_test");
    try testing.expectEqual(Value.qtrue, res);

    const val = try vm.evalString(mem, "$req_val");
    try testing.expectEqual(42, val.toInt());

    const Rescue = struct {
        fn capture(rt: *Runtime, exc: Value, data: Value) Error!Value {
            _ = rt;
            _ = data;
            return exc;
        }
    };

    const exc = try vm.requireRescue("non_existent_file_abc", Rescue.capture, Value.qnil);
    try testing.expect(exc.isHeapObject());
}

test "required and loaded files label their top level as <top (required)>" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.write("req_bt.rb",
        \\$req_exc = begin; raise "boom"; rescue => e; e.backtrace.first; end
        \\$req_loc = caller_locations(0, 2).map { |l| [l.label, l.base_label] }
        \\[1].each { $req_blk = caller_locations(0, 1).first.label }
    );

    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    try vm.pushIncludePath(fx.dir);

    const out = try vm.evalString(mem,
        \\require "req_bt"
        \\r1 = [$req_exc.end_with?(":in '<top (required)>'"), $req_loc, $req_blk]
        \\load $LOADED_FEATURES.last
        \\r2 = [$req_exc.end_with?(":in '<top (required)>'"), $req_loc, $req_blk]
        \\[r1, r2].inspect
    );
    try testing.expectEqualStrings(
        \\[[true, [["<top (required)>", "<top (required)>"], ["Kernel#require", "require"]], "block in <top (required)>"], [true, [["<top (required)>", "<top (required)>"], ["Kernel#load", "load"]], "block in <top (required)>"]]
    , out.cast(RString).slice());
}

test "File.expand_path keeps the encoding of the path, or of dir for a relative one" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\bad = begin; File.expand_path("\u00e9".b, "/\u00e9"); rescue Encoding::CompatibilityError => e; e.message; end
        \\[File.absolute_path("a".b), File.expand_path("a", "/x".b), File.expand_path("a".b, "/x"), File.expand_path("/a".b, "/x")].map(&:encoding).push(bad).inspect
    );
    try testing.expectEqualStrings("[#<Encoding:BINARY (ASCII-8BIT)>, #<Encoding:BINARY (ASCII-8BIT)>, #<Encoding:UTF-8>, #<Encoding:BINARY (ASCII-8BIT)>, \"incompatible character encodings: UTF-8 and BINARY (ASCII-8BIT)\"]", v.cast(RString).slice());
}
