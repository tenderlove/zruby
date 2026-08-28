const std = @import("std");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RString = @import("string.zig").RString;
const Compiler = @import("frontend/compiler.zig").Compiler;

/// `Primitive.rb_load_file(path)`
pub fn builtinLoadFile(rt: *Runtime, args: []const Value) Error!Value {
    if (!args[0].isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(args[0])});
    }

    // Copied out before anything allocates: compiling moves the heap, and both the
    // path and the source outlive that.
    var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path_in = args[0].cast(RString).slice();
    if (path_in.len >= pathbuf.len) return rt.raiseWith(rt.eLoadError, "path too long");
    @memcpy(pathbuf[0..path_in.len], path_in);
    pathbuf[path_in.len] = 0;
    const path = pathbuf[0..path_in.len];
    const path_z: [*:0]const u8 = @ptrCast(&pathbuf);

    const src = try readFile(rt, path_z, path);
    defer rt.mem.free(src);

    const vm = rt.vm orelse return error.NotImplemented;

    const scope = rt.heap.scope();
    defer scope.release();
    // Held across `newFrameEntry`, which allocates.
    const iseq = scope.holdRef(Compiler.compileStringNamed(rt.mem, rt, src, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return rt.raisef(rt.eScriptError, "cannot compile {s} ({t})", .{ path, err }),
    });
    const method = scope.holdRef(try rt.newFrameEntry(iseq.get(), rt.top_cref));

    _ = try vm.callISeqMethod(method.get(), rt.top_self, &.{});
    return .qtrue;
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
const VM = @import("backends/vm/interpreter.zig").VM;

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

    /// A Ruby string literal naming `name` inside the fixture dir.
    fn pathLiteral(self: Fixture, mem: std.mem.Allocator, name: []const u8) ![]u8 {
        return std.fmt.allocPrint(mem, "\"{s}/{s}\"", .{ self.dir, name });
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

    const vm = try VM.init(mem);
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

    const vm = try VM.init(mem);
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

    const vm = try VM.init(mem);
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
    const vm = try VM.init(mem);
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
