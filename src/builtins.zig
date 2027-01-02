const std = @import("std");
const function_mod = @import("frontend/function.zig");
const vm_interp = @import("backends/vm/interpreter.zig");
const VM = vm_interp.VM;
const Process = @import("process.zig").Process;
const Value = @import("value.zig").Value;
const RException = @import("exception.zig").RException;
const RString = @import("string.zig").RString;
const WeakList = @import("weak_list.zig").WeakList;
const RClass = @import("class.zig").RClass;
const Runtime = @import("runtime.zig").Runtime;
const RMethod = @import("method.zig").RMethod;
const RISeq = @import("iseq.zig").RISeq;
const Ref = @import("handle.zig").Ref;
const RMethodDef = @import("method.zig").RMethodDef;
const RMethodObj = @import("method.zig").RMethodObj;
const RtError = @import("runtime.zig").Error;
const encoding = @import("encoding.zig");
pub const primitive = @import("primitive.zig");
const Function = function_mod.Function;
const lir = @import("backends/vm/lir.zig");
pub const EncodedISeq = vm_interp.EncodedISeq;

/// One builtin feature: a name for failure reports and the embedded source.
pub const Feature = struct {
    name: []const u8,
    file: []const u8,
    source: []const u8,
};

/// Load order is meaningful — a later file may reopen classes or call methods
/// an earlier one defined — so this is an ordered list, not a directory scan.
/// CRuby's `rb_call_builtin_inits` is the same hand-maintained list.
pub const eager_features = [_]Feature{
    .{ .name = "object", .file = "<internal:object>", .source = @embedFile("builtin/object.rb") },
    .{ .name = "class", .file = "<internal:class>", .source = @embedFile("builtin/class.rb") },
    .{ .name = "module", .file = "<internal:module>", .source = @embedFile("builtin/module.rb") },
    .{ .name = "exception", .file = "<internal:exception>", .source = @embedFile("builtin/exception.rb") },
    .{ .name = "numeric", .file = "<internal:numeric>", .source = @embedFile("builtin/numeric.rb") },
    .{ .name = "string", .file = "<internal:string>", .source = @embedFile("builtin/string.rb") },
    .{ .name = "symbol", .file = "<internal:symbol>", .source = @embedFile("builtin/symbol.rb") },
    .{ .name = "method", .file = "<internal:method>", .source = @embedFile("builtin/method.rb") },
    .{ .name = "binding", .file = "<internal:binding>", .source = @embedFile("builtin/binding.rb") },
    .{ .name = "nilclass", .file = "<internal:nilclass>", .source = @embedFile("builtin/nilclass.rb") },
    .{ .name = "array", .file = "<internal:array>", .source = @embedFile("builtin/array.rb") },
    .{ .name = "frozencore", .file = "<internal:frozencore>", .source = @embedFile("builtin/frozencore.rb") },
    .{ .name = "hash", .file = "<internal:hash>", .source = @embedFile("builtin/hash.rb") },
    .{ .name = "set", .file = "<internal:set>", .source = @embedFile("builtin/set.rb") },
    .{ .name = "enumerable", .file = "<internal:enumerable>", .source = @embedFile("builtin/enumerable.rb") },
    .{ .name = "env", .file = "<internal:env>", .source = @embedFile("builtin/env.rb") },
    .{ .name = "comparable", .file = "<internal:comparable>", .source = @embedFile("builtin/comparable.rb") },
    .{ .name = "rational", .file = "<internal:rational>", .source = @embedFile("builtin/rational.rb") },
    .{ .name = "complex", .file = "<internal:complex>", .source = @embedFile("builtin/complex.rb") },
    .{ .name = "range", .file = "<internal:range>", .source = @embedFile("builtin/range.rb") },
    .{ .name = "io", .file = "<internal:io>", .source = @embedFile("builtin/io.rb") },
    .{ .name = "file", .file = "<internal:file>", .source = @embedFile("builtin/file.rb") },
    .{ .name = "argf", .file = "<internal:argf>", .source = @embedFile("builtin/argf.rb") },
    .{ .name = "dir", .file = "<internal:dir>", .source = @embedFile("builtin/dir.rb") },
    .{ .name = "require", .file = "<internal:require>", .source = @embedFile("builtin/require.rb") },
    .{ .name = "ruby_vm/instruction_sequence", .file = "<internal:ruby_vm>", .source = @embedFile("builtin/ruby_vm/instruction_sequence.rb") },
    .{ .name = "thread", .file = "<internal:thread>", .source = @embedFile("builtin/thread.rb") },
    .{ .name = "fiber", .file = "<internal:fiber>", .source = @embedFile("builtin/fiber.rb") },
    .{ .name = "enumerator", .file = "<internal:enumerator>", .source = @embedFile("builtin/enumerator.rb") },
    .{ .name = "signal", .file = "<internal:signal>", .source = @embedFile("builtin/signal.rb") },
    .{ .name = "process", .file = "<internal:process>", .source = @embedFile("builtin/process.rb") },
    .{ .name = "time", .file = "<internal:time>", .source = @embedFile("builtin/time.rb") },
    .{ .name = "regexp", .file = "<internal:regexp>", .source = @embedFile("builtin/regexp.rb") },
    .{ .name = "converter", .file = "<internal:converter>", .source = @embedFile("builtin/converter.rb") },
    .{ .name = "struct", .file = "<internal:struct>", .source = @embedFile("builtin/struct.rb") },
    .{ .name = "data", .file = "<internal:data>", .source = @embedFile("builtin/data.rb") },
    .{ .name = "gc", .file = "<internal:gc>", .source = @embedFile("builtin/gc.rb") },
    .{ .name = "ractor", .file = "<internal:ractor>", .source = @embedFile("builtin/ractor.rb") },
    .{ .name = "math", .file = "<internal:math>", .source = @embedFile("builtin/math.rb") },
    .{ .name = "random", .file = "<internal:random>", .source = @embedFile("builtin/random.rb") },
    .{ .name = "trace_point", .file = "<internal:trace_point>", .source = @embedFile("builtin/trace_point.rb") },
};

/// Builtins precompiled into the embedded archive and loaded on demand via
/// `autoload` or `require`. Each `file` must be unique.
pub const lazy_features = [_]Feature{
    .{ .name = "pathname", .file = "<internal:pathname>", .source = @embedFile("builtin/pathname.rb") },
    .{ .name = "socket", .file = "<internal:socket>", .source = @embedFile("builtin/socket.rb") },
    .{ .name = "fcntl", .file = "<internal:fcntl>", .source = @embedFile("builtin/fcntl.rb") },
    .{ .name = "io_buffer", .file = "<internal:io_buffer>", .source = @embedFile("builtin/io_buffer.rb") },
    .{ .name = "coverage", .file = "<internal:coverage>", .source = @embedFile("builtin/coverage.rb") },
    .{ .name = "marshal", .file = "<internal:marshal>", .source = @embedFile("builtin/marshal.rb") },
    .{ .name = "zruby/profiler", .file = "<internal:zruby/profiler>", .source = @embedFile("builtin/zruby/profiler.rb") },
    .{ .name = "zruby/json", .file = "<internal:zruby/json>", .source = @embedFile("builtin/zruby/json.rb") },
    .{ .name = "zruby/zlib", .file = "<internal:zruby/zlib>", .source = @embedFile("builtin/zruby/zlib.rb") },
    .{ .name = "zruby/openssl", .file = "<internal:zruby/openssl>", .source = @embedFile("builtin/zruby/openssl.rb") },
    .{ .name = "zruby/prism", .file = "<internal:zruby/prism>", .source = @embedFile("builtin/zruby/prism.rb") },
    .{ .name = "zruby/io_console", .file = "<internal:zruby/io_console>", .source = @embedFile("builtin/zruby/io_console.rb") },
    .{ .name = "zruby/etc", .file = "<internal:zruby/etc>", .source = @embedFile("builtin/zruby/etc.rb") },
    .{ .name = "zruby/pty", .file = "<internal:zruby/pty>", .source = @embedFile("builtin/zruby/pty.rb") },
    .{ .name = "zruby/syslog", .file = "<internal:zruby/syslog>", .source = @embedFile("builtin/zruby/syslog.rb") },
    .{ .name = "zruby/psych", .file = "<internal:zruby/psych>", .source = @embedFile("builtin/zruby/psych.rb") },
    .{ .name = "zruby/mkmf", .file = "<internal:zruby/mkmf>", .source = @embedFile("builtin/zruby/mkmf.rb") },
    .{ .name = "zruby/types", .file = "<internal:zruby/types>", .source = @embedFile("builtin/zruby/types.rb") },
};

/// Loaded only where the primitives behind it exist. See `primitive.test_builtins`.
pub const test_features = [_]Feature{
    .{ .name = "ruby_vm/shape", .file = "<internal:ruby_vm>", .source = @embedFile("builtin/ruby_vm/shape.rb") },
    .{ .name = "ruby_vm/test_support", .file = "<internal:ruby_vm>", .source = @embedFile("builtin/ruby_vm/test_support.rb") },
    .{ .name = "objspace", .file = "<internal:objspace>", .source = @embedFile("builtin/objspace.rb") },
};

pub const core_features = eager_features ++ lazy_features;
pub const all_eager_features = eager_features ++ test_features;
pub const all_features = core_features ++ test_features;

pub const features = core_features ++ if (primitive.test_builtins) test_features else [_]Feature{};

pub const CompiledSplit = struct {
    eager: []const EncodedISeq,
    lazy: []const EncodedISeq,
};

/// Compile eager and lazy builtins together so lazy features still inline core
/// methods, without letting eager features inline lazy ones or letting one lazy
/// feature depend on another unloaded lazy feature.
pub fn compileSplitFeatures(
    alloc: std.mem.Allocator,
    eager_list: []const Feature,
    lazy_list: []const Feature,
    prims: []const primitive.Builtin,
) !CompiledSplit {
    var scratch_arena = std.heap.ArenaAllocator.init(alloc);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();

    var eager_funcs: std.ArrayList(*Function) = .empty;
    var eager_map: Function.ClassTable = .empty;

    for (eager_list) |feature| {
        const func = try function_mod.compileBuiltinScopeWithPrimitives(scratch, feature.file, feature.source, prims);
        try func.gatherMethods(scratch, &eager_map);
        try eager_funcs.append(scratch, func);
    }

    var eit = eager_map.iterator();
    while (eit.next()) |class| {
        var methods = class.value_ptr.*.valueIterator();
        while (methods.next()) |method| {
            try method.*.tryInline(&eager_map, class.key_ptr.*);
        }
    }

    const eager_encoded = try alloc.alloc(EncodedISeq, eager_funcs.items.len);
    for (eager_funcs.items, eager_encoded) |func, *slot| {
        slot.* = try vm_interp.compileISeq(alloc, func, lir.num_regs);
    }

    const lazy_encoded = try alloc.alloc(EncodedISeq, lazy_list.len);
    for (lazy_list, lazy_encoded) |feature, *slot| {
        const func = try function_mod.compileBuiltinScopeWithPrimitives(scratch, feature.file, feature.source, prims);
        var own_map: Function.ClassTable = .empty;
        try func.gatherMethods(scratch, &own_map);

        var combined: Function.ClassTable = try eager_map.clone(scratch);
        var oit = own_map.iterator();
        while (oit.next()) |entry| {
            const gop = try combined.getOrPut(scratch, entry.key_ptr.*);
            if (!gop.found_existing) {
                gop.value_ptr.* = entry.value_ptr.*;
            } else {
                const merged = try scratch.create(Function.FunctionTable);
                merged.* = try gop.value_ptr.*.clone(scratch);
                var mit = entry.value_ptr.*.iterator();
                while (mit.next()) |m| try merged.put(scratch, m.key_ptr.*, m.value_ptr.*);
                gop.value_ptr.* = merged;
            }
        }

        var it = own_map.iterator();
        while (it.next()) |class| {
            var methods = class.value_ptr.*.valueIterator();
            while (methods.next()) |method| {
                try method.*.tryInline(&combined, class.key_ptr.*);
            }
        }

        slot.* = try vm_interp.compileISeq(alloc, func, lir.num_regs);
    }

    return .{ .eager = eager_encoded, .lazy = lazy_encoded };
}

/// Compile a non-builtin Ruby file (stdlib or gem) into a `Runtime`-free `EncodedISeq`.
/// Pass `prims` only when the embedded file needs the `Primitive` escape hatch.
pub fn compileUserFile(
    alloc: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
    prims: ?[]const primitive.Builtin,
) !EncodedISeq {
    var scratch_arena = std.heap.ArenaAllocator.init(alloc);
    defer scratch_arena.deinit();
    const func = if (prims) |p|
        try function_mod.compileUserScopeWithPrimitives(scratch_arena.allocator(), path, source, p)
    else
        try function_mod.compileScope(scratch_arena.allocator(), path, source);
    return try vm_interp.compileISeq(alloc, func, lir.num_regs);
}

/// Compile builtin features into `Runtime`-free `EncodedISeq`s in `alloc`.
pub fn compileFeatures(alloc: std.mem.Allocator, feat_list: []const Feature, prims: []const primitive.Builtin) ![]const EncodedISeq {
    const split = try compileSplitFeatures(alloc, feat_list, &.{}, prims);
    return split.eager;
}

pub fn compile(alloc: std.mem.Allocator) ![]const EncodedISeq {
    return compileFeatures(alloc, &features, &primitive.table);
}

pub fn loadEncoded(alloc: std.mem.Allocator, vm: *VM, encoded: []const EncodedISeq) !void {
    const scope = vm.rt.newScope();
    defer scope.release();
    const iseqs = try alloc.alloc(Ref, encoded.len);
    defer alloc.free(iseqs);

    for (encoded, iseqs) |enc, *iseq| {
        iseq.* = scope.holdRef(try vm_interp.loadISeq(alloc, vm.rt, enc));
        // The value of a builtin file's last expression means nothing.
        _ = try vm.eval(iseq.get());
    }

    // Only now does every method a `callstatic` can name exist, and no program has run
    // yet to define its own.
    for (iseqs) |iseq| vm_interp.link(vm.rt, iseq.get().cast(RISeq));
}

pub const iseq_binary = @import("iseq_binary.zig");
pub const lz4 = @import("lz4.zig");

pub fn load(vm: *VM, precompiled_bytes: []const u8) !void {
    // Nothing allocated here outlives the load, so it all goes at once. The page
    // allocator rather than the caller's: a checking one would find nothing to
    // report under an arena, and only pay for stack traces.
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var scope = vm.rt.newScope();
    defer scope.release();
    const iseqs = try iseq_binary.load(alloc, vm.rt, &scope, precompiled_bytes);
    for (iseqs) |iseq| _ = try vm.eval(iseq.get());
    for (iseqs) |iseq| vm_interp.link(vm.rt, iseq.get().cast(RISeq));
}

const testing = std.testing;

test "builtins load and their methods dispatch" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Integer#abs, defined in Ruby in builtin/numeric.rb.
    const abs = try vm.evalString(mem,
        \\x = 0 - 5
        \\x.abs
    );
    try testing.expectEqual(5, abs.toInt());

    // NilClass#to_i and the Object#nil? / NilClass#nil? pair from nilclass.rb.
    const to_i = try vm.evalString(mem,
        \\x = nil
        \\x.to_i
    );
    try testing.expectEqual(0, to_i.toInt());

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "x = nil\nx.nil?"));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "5.nil?"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "0.zero?"));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "3.zero?"));
    try testing.expectEqual(8, (try vm.evalString(mem, "7.succ")).toInt());
}

test "a builtin's call into a builtin class runs the builtin, whatever the program defines" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    vm.setRelaxed();

    // `String#[]=` reads `length` as an Integer it can add to an index.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\class S < String
        \\  def length = 2**70
        \\end
        \\s = S.new
        \\s << "abc"
        \\s[-1] = "z"
        \\s == "abz"
    ));

    // `merge!` iterates whatever its private helper hands back as a Hash.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\class H < Hash
        \\  def coerce_to_hash(o) = [1]
        \\end
        \\h = H.new
        \\h.merge!({a: 1})
        \\h[:a] == 1
    ));

    // Range has no lattice atom, so this is bound by the class `cover?` is written in.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\class Range
        \\  def exclude_end? = true
        \\end
        \\(1..3).cover?(3)
    ));

    // `Object#inspect` concatenates what `String#+` gives it.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\class String
        \\  def +(o) = :x
        \\end
        \\Object.new.inspect.start_with?("#<Object:0x")
    ));
}

test "a builtin's Primitive.send reaches what the program defined, like CRuby's rb_funcall" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\$log = []
        \\r, w = IO.pipe
        \\def w.write(s) = ($log << s)
        \\w.puts "hi"
        \\w.print "x"
        \\w.printf("%d", 5)
        \\$log == ["hi", "\n", "x", "5"]
    ));

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\class N < Numeric
        \\  def *(o) = 42
        \\end
        \\class Foo
        \\  def ==(o) = true
        \\end
        \\N.new.abs2 == 42 && !(Foo.new != 1)
    ));
}

test "the program's own calls still reach its overrides and patches" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    vm.setRelaxed();

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\class S < String
        \\  def length = 99
        \\end
        \\class Array
        \\  def size = :patched
        \\end
        \\S.new.length == 99 && [1].size == :patched
    ));
}

test "a builtin method can't be redefined unless ZRUBY_RELAXED is set" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    for ([_][]const u8{
        "class Integer; def <(o) = true; end",
        "module Kernel; def frozen? = false; end",
        "class String; def length = 0; end",
        "def ! = true",
        "module Kernel; def puts(x) = nil; end",
        "class Array; alias_method :size, :first; end",
        "module M; def is_a?(c) = true; end; String.include(M)",
    }) |src| {
        _ = try vm.expectRaises(mem, vm.eRuntimeError(), src);
    }
}

test "Kernel#require, require_relative, and load can be redefined without ZRUBY_RELAXED" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\module Kernel
        \\  alias_method :orig_require, :require
        \\  def require(path) = :patched_require
        \\  def require_relative(path) = :patched_rr
        \\  def load(path) = :patched_load
        \\end
        \\[require("a"), require_relative("b"), load("c")] == [:patched_require, :patched_rr, :patched_load]
    ));
}

test "a sealed builtin still takes new methods, and a user subclass still overrides" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\def shout(s) = s.shout
        \\class String
        \\  def shout = upcase + "!"
        \\end
        \\class S < String
        \\  def length = 99
        \\end
        \\module M; def extra = 1; end
        \\String.include(M)
        \\o = Object.new
        \\def o.to_s = "o"
        \\a = []
        \\def a.first = 42
        \\shout("hi") == "HI!" && S.new.length == 99 && "x".extra == 1 && o.to_s == "o" && (1 < 2) == true && a.first == 42
    ));
}

test "a method defined in an included module is checked against what it would shadow" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const got = try vm.evalString(mem,
        \\def try_it
        \\  yield
        \\  :allowed
        \\rescue => e
        \\  e.message
        \\end
        \\class A
        \\  # @final
        \\  #: () -> Integer
        \\  def fin = 1
        \\end
        \\module M; end
        \\module N; include M; end
        \\class B < A; include N; end
        \\module Q; end
        \\String.include(Q)
        \\[
        \\  try_it { module M; def fin = 2; end },
        \\  try_it { module Q; def is_a?(c) = true; end },
        \\  try_it { module Q; def shout = 1; end },
        \\].inspect
    );
    try testing.expectEqualStrings(
        "[\"can't override final method A#fin in B through M\", \"can't shadow builtin method Kernel#is_a? in String through Q\", :allowed]",
        got.cast(RString).slice(),
    );
}

test "including a module's final method checks what already defines it below" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const got = try vm.evalString(mem,
        \\def try_it
        \\  yield
        \\  :allowed
        \\rescue => e
        \\  e.message
        \\end
        \\module M
        \\  # @final
        \\  #: () -> Integer
        \\  def fin = 1
        \\end
        \\class X; include M; end
        \\class Y < X; end
        \\[
        \\  try_it { class Z; def fin = 3; end; class Z; include M; end },
        \\  try_it { module R; def fin = 3; include M; end },
        \\  try_it { class W; end; class W2 < W; def fin = 3; end; class W; include M; end },
        \\  try_it { class X; include M; end },
        \\  try_it { class Y; include M; end },
        \\].inspect
    );
    try testing.expectEqualStrings(
        "[\"can't override final method M#fin in Z\", \"can't override final method M#fin in R\", \"can't override final method M#fin in W2\", :allowed, :allowed]",
        got.cast(RString).slice(),
    );
}

test "a final method can't be defined above something that overrides it" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const got = try vm.evalString(mem,
        \\class AboveP; end
        \\class AboveR < AboveP
        \\  def n = 2
        \\end
        \\err = begin
        \\  class AboveP
        \\    # @final
        \\    def n = 1
        \\  end
        \\rescue RuntimeError => e
        \\  e.message
        \\end
        \\class AboveP
        \\  # @final
        \\  def m = 1
        \\end
        \\[err, AboveR.new.n, AboveP.new.m].inspect
    );
    try testing.expectEqualStrings("[\"can't override final method AboveP#n in AboveR\", 2, 1]", got.cast(RString).slice());
}

test "a class tagged @final can't be inherited from, and its methods are final" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const got = try vm.evalString(mem,
        \\def try_it
        \\  yield
        \\rescue RuntimeError => e
        \\  e.message.sub(/ in #<.*/, "")
        \\end
        \\class Sealed
        \\  def before = 0
        \\end
        \\# @final
        \\class Sealed
        \\  def n = 1
        \\  # @frozen
        \\  def cold = 1
        \\  attr_reader :read
        \\  define_method(:made) { 1 }
        \\  alias_method :other, :n
        \\end
        \\class Sealed
        \\  def later = 2
        \\end
        \\Sealed.class_eval { def evaled = 3 }
        \\class Parent; end
        \\class Child < Parent; end
        \\[
        \\  try_it { class Sub < Sealed; end },
        \\  try_it { Class.new(Sealed) },
        \\  try_it { class Sealed; def n = 3; end },
        \\  try_it { o = Sealed.new; def o.n = 3 },
        \\  try_it { o = Sealed.new; def o.later = 4 },
        \\  try_it {
        \\    # @final
        \\    class Parent; end
        \\  },
        \\  Sealed.new.n,
        \\  %i[before cold read made other evaled].map { |n| try_it { o = Sealed.new; o.define_singleton_method(n) { 9 }; :open } }.all? { |m| m.to_s.start_with?("can't override final method Sealed#") },
        \\].inspect
    );
    try testing.expectEqualStrings("[\"Sealed was declared as final and cannot be inherited\", " ++
        "\"Sealed was declared as final and cannot be inherited\", \"can't redefine final method Sealed#n\", " ++
        "\"can't override final method Sealed#n\", \"can't override final method Sealed#later\", " ++
        "\"Parent was declared as final but Child inherits from it\", 1, true]", got.cast(RString).slice());
}

test "singleton classes and already-included modules are checked for final methods" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const got = try vm.evalString(mem,
        \\def try_it
        \\  yield
        \\  :allowed
        \\rescue => e
        \\  e.message
        \\end
        \\module M
        \\  # @final
        \\  #: () -> Integer
        \\  def fin = 1
        \\end
        \\module Shadow
        \\  def fin = 2
        \\end
        \\class A; end
        \\a = A.new
        \\def a.fin = 3
        \\class B; end
        \\class B2 < B
        \\  def self.fin = 4
        \\end
        \\module Mid1; end
        \\class C
        \\  include Mid1
        \\  def fin = 5
        \\end
        \\class D
        \\  # @final
        \\  #: () -> Integer
        \\  def fin = 6
        \\end
        \\module Mid2; end
        \\class E < D
        \\  include Mid2
        \\end
        \\module Mid3; end
        \\class F
        \\  include Mid3
        \\end
        \\[
        \\  try_it { A.include M },
        \\  try_it { B.singleton_class.include M },
        \\  try_it { Mid1.include M },
        \\  try_it { Mid2.include Shadow },
        \\  try_it { Mid3.include M },
        \\  F.new.fin,
        \\].inspect
    );
    const s = got.cast(RString).slice();
    try testing.expectStringStartsWith(s, "[\"can't override final method M#fin in #<Class:#<A:0x");
    try testing.expectStringEndsWith(s, ">>\", \"can't override final method M#fin in #<Class:B2>\", \"can't override final method M#fin in C\", \"can't override final method D#fin in E through Shadow\", :allowed, 1]");
}

test "a call on self binds only to a final method every receiver there finds" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const got = try vm.evalString(mem,
        \\def plain = 1
        \\def via_plain = plain
        \\a = via_plain
        \\def plain = 2
        \\class C
        \\  def g = fin
        \\end
        \\class D < C
        \\  # @final
        \\  #: () -> Integer
        \\  def fin = 1
        \\end
        \\class A
        \\  # @final
        \\  #: () -> Integer
        \\  def anc = 7
        \\end
        \\class B < A
        \\  def call_anc = anc
        \\end
        \\def early = later
        \\r = begin; early; rescue NameError; :missing; end
        \\# @final
        \\#: () -> Integer
        \\def later = 5
        \\class M
        \\  def method_missing(name, *args) = name
        \\  def go = nope
        \\end
        \\[a, via_plain, D.new.g, (begin; C.new.g; rescue NameError; :undefined; end),
        \\ B.new.call_anc, B.new.call_anc, r, early, early, M.new.go].inspect
    );
    try testing.expectEqualStrings("[1, 2, 1, :undefined, 7, 7, :missing, 5, 5, :nope]", got.cast(RString).slice());
}

test "a call site only skips argument binding for a callee whose parameters are exactly its arguments" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Both sites name `Object#one`, so they share one bound pair: the second has to
    // check the callee against its own arguments, not ride the first one's.
    const got = try vm.evalString(mem,
        \\# @final
        \\#: (Integer) -> Integer
        \\def one(a) = a
        \\def both(flag) = flag ? one(1) : one(1, 2)
        \\# @final
        \\#: (?Integer) -> Integer
        \\def opt(a = 5) = a
        \\def call_opt = opt
        \\[both(true), both(true), (begin; both(false); rescue ArgumentError => e; e.class; end), both(true),
        \\ call_opt, call_opt, "abc".length].inspect
    );
    try testing.expectEqualStrings("[1, 1, ArgumentError, 1, 5, 5, 3]", got.cast(RString).slice());
}

test "a module forgets an includer once it dies" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.evalString(mem,
        \\module Mixin; end
        \\i = 0
        \\while i < 50
        \\  class << Object.new; include Mixin; end
        \\  i += 1
        \\end
        \\Keep = Object.new
        \\class << Keep; include Mixin; end
        \\nil
    );
    vm.runtime().collectNow();

    const mixin = vm.constGet(try vm.intern("Mixin")).?;
    const keep = vm.constGet(try vm.intern("Keep")).?;
    var live: usize = 0;
    var kept = false;
    for (mixin.cast(RClass).weakList("includers").cast(WeakList).slots()) |ic| {
        if (!ic.isHeapObject()) continue;
        live += 1;
        if (ic.cast(RClass).attached == vm.runtime().classOf(keep)) kept = true;
    }
    try testing.expect(kept);
    try testing.expect(live <= 2);
}

test "@frozen stops redefinition, and @final overriding too" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const got = try vm.evalString(mem,
        \\class A
        \\  # @final
        \\  #: () -> Integer
        \\  def fin = 1
        \\
        \\  # @frozen
        \\  # @rbs () -> Integer
        \\  def fro = 2
        \\end
        \\class B < A
        \\  def fro = 20
        \\end
        \\module M; def fin = 5; end
        \\def try_it
        \\  yield
        \\  :allowed
        \\rescue => e
        \\  e.message
        \\end
        \\[
        \\  B.new.fro,
        \\  try_it { class B; def fin = 10; end },
        \\  try_it { class A; def fin = 10; end },
        \\  try_it { class A; def fro = 10; end },
        \\  try_it { class A; alias_method :fro, :fin; end },
        \\  try_it { class C < B; private :fin; end; class D < C; def fin = 1; end },
        \\  try_it { B.include(M) },
        \\].inspect
    );
    try testing.expectEqualStrings("[20, \"can't override final method A#fin in B\", \"can't redefine final method A#fin\", \"can't redefine frozen method A#fro\", \"can't redefine frozen method A#fro\", \"can't override final method A#fin in D\", \"can't override final method A#fin in B through M\"]", got.cast(RString).slice());

    const open = try Process.init(mem);
    defer open.deinit(mem);
    open.setRelaxed();
    try testing.expectEqual(Value.fromInt(10), try open.evalString(mem,
        \\class A
        \\  # @final
        \\  #: () -> Integer
        \\  def fin = 1
        \\end
        \\class A; def fin = 10; end
        \\A.new.fin
    ));
}

test "@frozen and @final work on alias, leaving the original method's lock unchanged" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Rational#quo and Complex#quo are frozen aliases of unlocked `/`.
    const got = try vm.evalString(mem,
        \\def try_it
        \\  yield
        \\  :allowed
        \\rescue => e
        \\  e.message
        \\end
        \\[
        \\  Rational.instance_method(:quo) == Rational.instance_method(:/),
        \\  Complex.instance_method(:quo) == Complex.instance_method(:/),
        \\  try_it { class Rational; def quo(o) = 1; end },
        \\  try_it { class Complex; def quo(o) = 1; end },
        \\  try_it { class Rational; def /(o) = 1; end },
        \\  try_it { class Complex; def /(o) = 1; end },
        \\].inspect
    );
    try testing.expectEqualStrings("[true, true, \"can't redefine frozen method Rational#quo\", \"can't redefine frozen method Complex#quo\", :allowed, :allowed]", got.cast(RString).slice());

    const open = try Process.init(mem);
    defer open.deinit(mem);
    open.setRelaxed();
    try testing.expectEqual(Value.fromInt(99), try open.evalString(mem,
        \\class A
        \\  def orig = 1
        \\  # @final
        \\  alias fin orig
        \\end
        \\class A; def fin = 99; end
        \\A.new.fin
    ));
}

test "a top-level builtin class constant can't be reassigned, but can be shadowed in a namespace" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const got = try vm.evalString(mem,
        \\def try_it
        \\  yield
        \\  :allowed
        \\rescue => e
        \\  e.message
        \\end
        \\[
        \\  try_it { String = 1 },
        \\  try_it { ::Integer = 1 },
        \\  try_it { Object::Kernel = 1 },
        \\  try_it { module M; String = 1; end },
        \\  try_it { Fresh = 1 },
        \\].inspect
    );
    try testing.expectEqualStrings("[\"can't reassign builtin constant String (set ZRUBY_RELAXED=1 to allow)\", \"can't reassign builtin constant Integer (set ZRUBY_RELAXED=1 to allow)\", \"can't reassign builtin constant Kernel (set ZRUBY_RELAXED=1 to allow)\", :allowed, :allowed]", got.cast(RString).slice());

    const open = try Process.init(mem);
    defer open.deinit(mem);
    open.setRelaxed();
    try testing.expectEqual(Value.fromInt(1), try open.evalString(mem, "String = 1; String"));
}

test "retagging visibility installs a delegating entry and leaves the parent's alone" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `private :foo` in `B` gives `B` its own entry — private, with no body of its own,
    // delegating up to `A`'s def — and leaves `A`'s entry public and intact. So `A#foo`
    // stays callable, `B#foo` is private (raises when called with a receiver), and `B`
    // still runs the inherited body when reached past the visibility check.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\class A
        \\  def foo
        \\    1
        \\  end
        \\end
        \\class B < A
        \\  private :foo
        \\end
        \\a_public = A.new.foo == 1
        \\b_private = begin; B.new.foo; false; rescue NoMethodError; true; end
        \\b_runs_inherited = B.new.send(:foo) == 1
        \\a_public && b_private && b_runs_inherited
    ));
}

test "a bound method calls, and reports its name, owner, receiver, and arity" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.evalString(mem,
        \\class A
        \\  def foo x
        \\    x + 1
        \\  end
        \\end
        \\class B < A
        \\end
        \\module M
        \\  def hi
        \\    7
        \\  end
        \\end
        \\class D
        \\  include M
        \\end
    );

    try testing.expectEqual(3, (try vm.evalString(mem, "A.new.method(:foo).call(2)")).toInt());
    try testing.expectEqual(1, (try vm.evalString(mem, "A.new.method(:foo).arity")).toInt());
    try testing.expectEqualStrings("foo", (try vm.evalString(mem, "A.new.method(:foo).name.to_s")).cast(RString).slice());
    try testing.expectEqualStrings("A", (try vm.evalString(mem, "A.new.method(:foo).owner.name")).cast(RString).slice());

    // `owner` is where the entry lives, not what it was bound through.
    try testing.expectEqualStrings("B", (try vm.evalString(mem, "B.new.method(:foo).receiver.class.name")).cast(RString).slice());
    try testing.expectEqualStrings("A", (try vm.evalString(mem, "B.new.method(:foo).owner.name")).cast(RString).slice());
    try testing.expectEqualStrings("M", (try vm.evalString(mem, "D.new.method(:hi).owner.name")).cast(RString).slice());
    try testing.expectEqual(7, (try vm.evalString(mem, "D.new.method(:hi).call")).toInt());

    // A native, then a variadic one.
    try testing.expectEqual(2, (try vm.evalString(mem, "[1, 2].method(:length).call")).toInt());
    try testing.expectEqual(0, (try vm.evalString(mem, "[1, 2].method(:length).arity")).toInt());
    try testing.expectEqual(-1, (try vm.evalString(mem, "A.method(:new).arity")).toInt());
    try testing.expectEqualStrings("A", (try vm.evalString(mem, "A.method(:new).call.class.name")).cast(RString).slice());
}

test "a bound method for a retagged entry runs the inherited body" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.evalString(mem,
        \\class A
        \\  def foo
        \\    1
        \\  end
        \\end
        \\class C < A
        \\  private :foo
        \\end
    );

    // `private :foo` in `C` is a delegating entry onto `A`'s def. Binding follows it,
    // so the Method runs the inherited body (`1`) — CRuby binds and calls a private
    // method through `Method` without complaint — while its owner is where the lookup
    // landed, `C`.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\m = C.new.method(:foo)
        \\m.call == 1 && m.arity == 0 && m.owner.name == "C"
    ));
}

test "a bound method keeps the body it was bound to when the class is reopened" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // CRuby binds the entry, and a redefinition installs a fresh one, so every one of
    // these keeps answering 1 — including the delegating case, which is why `method`
    // resolves `.zsuper` at bind time rather than on each call.
    const sum = try vm.evalString(mem,
        \\class A
        \\  def foo
        \\    1
        \\  end
        \\end
        \\class B < A
        \\end
        \\class C < A
        \\  private :foo
        \\end
        \\ma = A.new.method(:foo)
        \\mb = B.new.method(:foo)
        \\mc = C.new.method(:foo)
        \\class A
        \\  def foo
        \\    2
        \\  end
        \\end
        \\ma.call + mb.call + mc.call
    );
    try testing.expectEqual(3, sum.toInt());
    // The redefinition did land; it is only the bound entries that predate it.
    try testing.expectEqual(2, (try vm.evalString(mem, "A.new.foo")).toInt());
}

test "Method#inspect names the receiver's class, and the body's owner when it differs" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.evalString(mem,
        \\class A
        \\  def foo x
        \\    x
        \\  end
        \\end
        \\class B < A
        \\end
        \\class C < A
        \\  private :foo
        \\end
        \\module M
        \\  def hi = 1
        \\end
        \\class D
        \\  include M
        \\end
    );

    try testing.expectEqualStrings("#<Method: A#foo(x) -e:2>", (try vm.evalString(mem, "A.new.method(:foo).inspect")).cast(RString).slice());
    try testing.expectEqualStrings("#<Method: B(A)#foo(x) -e:2>", (try vm.evalString(mem, "B.new.method(:foo).inspect")).cast(RString).slice());
    // The paren is the *resolved* owner, so a retagged entry still points at `A`.
    try testing.expectEqualStrings("#<Method: C(A)#foo(x) -e:2>", (try vm.evalString(mem, "C.new.method(:foo).inspect")).cast(RString).slice());
    try testing.expectEqualStrings("#<Method: D(M)#hi() -e:12>", (try vm.evalString(mem, "D.new.method(:hi).inspect")).cast(RString).slice());
    try testing.expectEqualStrings("#<Method: Array#length()>", (try vm.evalString(mem, "[].method(:length).inspect")).cast(RString).slice());
}

test "a bound method keeps its receiver, class, owner and body alive across collections" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\class A
        \\  def initialize; @n = 41; end
        \\  def bump; @n + 1; end
        \\end
        \\class B < A; end
        \\m = B.new.method(:bump)
        \\x = 0
        \\while x < 20; x = x + 1; end
        \\m.call == 42 && m.to_s == "#<Method: B(A)#bump() -e:3>" && m.owner.equal?(A)
    ));
}

test "Object#method raises for a name nothing defines, and Method has no allocator" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.evalString(mem, "class A\nend\n");
    const no_method = try vm.expectRaises(mem, vm.eNameError(), "A.new.method(:nope)");
    try testing.expectEqualStrings("undefined method 'nope' for class 'A'", no_method.getMessage().?.slice());
    // CRuby says `undefined method 'new' for class Method`; prizm reports every
    // undefined allocator this way, `Integer.new` included.
    const no_alloc = try vm.expectRaises(mem, vm.eTypeError(), "Method.new");
    try testing.expectEqualStrings("allocator undefined for Method", no_alloc.getMessage().?.slice());
}

test "alias installs a second entry over the original's body" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `alias bar foo` is a second entry, in the same class, running the original's body
    // — so `bar` and `foo` both answer `1`, and `bar` reports its own name with `A` as
    // its owner.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\class A
        \\  def foo
        \\    1
        \\  end
        \\  alias bar foo
        \\end
        \\m = A.new.method(:bar)
        \\A.new.bar == 1 && A.new.foo == 1 && m.name == :bar && m.owner.name == "A"
    ));
}

test "an alias keeps the body it was made from when the original is redefined" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.evalString(mem,
        \\class A
        \\  def foo
        \\    1
        \\  end
        \\  alias bar foo
        \\end
        \\class A
        \\  def foo
        \\    2
        \\  end
        \\end
    );

    // Every redefinition installs a fresh entry, so the alias still names its own def.
    try testing.expectEqual(2, (try vm.evalString(mem, "A.new.foo")).toInt());
    try testing.expectEqual(1, (try vm.evalString(mem, "A.new.bar")).toInt());
}

test "an alias chain flattens onto one def, and an alias of an inherited method lands on the subclass" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Aliasing an alias shares the one body — `b2` runs the original's `3` with nothing
    // to unwrap. An alias of an inherited method installs its entry in the aliasing
    // subclass: `C#bar` runs and its owner is `C`, while the parent `A` never gains the
    // name.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\class A
        \\  def foo
        \\    3
        \\  end
        \\  alias b1 foo
        \\  alias b2 b1
        \\end
        \\class C < A
        \\  alias bar foo
        \\end
        \\A.new.b2 == 3 &&
        \\  C.new.bar == 3 &&
        \\  C.new.method(:bar).owner.name == "C" &&
        \\  (begin; A.new.bar; false; rescue NoMethodError; true; end)
    ));
}

test "an alias of a private method is private, and the last delegating entry decides" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Aliasing a private method makes the alias private too: `bar` raises when called
    // with a receiver, but runs the body when reached past the visibility check.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\class A
        \\  def foo
        \\    1
        \\  end
        \\  private :foo
        \\  alias bar foo
        \\end
        \\(begin; A.new.bar; false; rescue NoMethodError; true; end) && A.new.send(:bar) == 1
    ));

    // The last delegating entry up the chain decides: `Q`'s `private` sits above `R`'s
    // `public`, so `D`'s alias comes out private even though `foo` itself is public
    // there (via `R`). `A` above cannot show this — its `private` mutated in place, so
    // there is no delegating entry at all.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\class P
        \\  def foo
        \\    1
        \\  end
        \\end
        \\class Q < P
        \\  private :foo
        \\end
        \\class R < Q
        \\  public :foo
        \\end
        \\class D < R
        \\  alias bar foo
        \\end
        \\D.new.foo == 1 &&
        \\  (begin; D.new.bar; false; rescue NoMethodError; true; end) &&
        \\  D.new.send(:bar) == 1
    ));
}

test "an alias written in a module is owned by the module and found by every includer" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The alias entry lives in the module, so every class that includes it finds the
    // name, and a bound method reports the module as its owner.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\module M
        \\  def hi
        \\    5
        \\  end
        \\  alias hello hi
        \\end
        \\class A
        \\  include M
        \\end
        \\class B
        \\  include M
        \\end
        \\A.new.hello == 5 && B.new.hello == 5 && A.new.method(:hello).owner.name == "M"
    ));
}

test "alias raises for a name nothing defines and for a frozen class" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.evalString(mem, "class A\n  def foo\n    1\n  end\nend\n");
    const bad_alias = try vm.expectRaises(mem, vm.eNameError(), "class A\n  alias bar nope\nend\n");
    try testing.expectEqualStrings("undefined method 'nope' for class 'A'", bad_alias.getMessage().?.slice());

    _ = try vm.evalString(mem, "A.freeze");
    const frozen = try vm.expectRaises(mem, vm.eFrozenError(), "class A\n  alias bar foo\nend\n");
    try testing.expectEqualStrings("can't modify frozen Class: A", frozen.getMessage().?.slice());
}

test "an aliased body stays alive after the original name is redefined" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Under `-Dgc-stress` (CI) everything `aliasMethod` was handed moves
    // underneath it; afterwards the alias entry is all that names the first `foo`'s def,
    // so a dropped or dangling def shows up as `bar` returning the wrong body.
    _ = try vm.evalString(mem,
        \\class A
        \\  def foo
        \\    4
        \\  end
        \\  alias bar foo
        \\end
        \\class A
        \\  def foo
        \\    9
        \\  end
        \\end
    );
    try testing.expectEqual(9, (try vm.evalString(mem, "A.new.foo")).toInt());
    try testing.expectEqual(4, (try vm.evalString(mem, "A.new.bar")).toInt());
}

test "undef and undef_method stop lookup even when a superclass defines the method" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\def top_foo = 10
        \\undef :top_foo
        \\class A
        \\  def foo = 1
        \\  def bar = 2
        \\  def baz = 3
        \\  def qux = 4
        \\  alias kept foo
        \\end
        \\class B < A
        \\  undef foo, :"ba#{'r'}"
        \\  undef_method :baz, "qux"
        \\end
        \\b = B.new
        \\top_gone = begin; top_foo; false; rescue NameError; true; end
        \\a_ok = A.new.foo == 1 && A.new.bar == 2 && A.new.baz == 3 && A.new.qux == 4
        \\b_foo = begin; b.foo; false; rescue NoMethodError; true; end
        \\b_bar = begin; b.bar; false; rescue NoMethodError; true; end
        \\b_baz = begin; b.baz; false; rescue NoMethodError; true; end
        \\b_qux = begin; b.qux; false; rescue NoMethodError; true; end
        \\top_gone && a_ok && b_foo && b_bar && b_baz && b_qux && b.kept == 1 && !b.respond_to?(:foo) && defined?(b.foo).nil?
    ));

    const bad_undef = try vm.expectRaises(mem, vm.eNameError(), "class B\n  undef foo\nend\n");
    try testing.expectEqualStrings("undefined method 'foo' for class 'B'", bad_undef.getMessage().?.slice());

    _ = try vm.evalString(mem, "A.freeze");
    const frozen = try vm.expectRaises(mem, vm.eFrozenError(), "class A\n  undef foo\nend\n");
    try testing.expectEqualStrings("can't modify frozen Class: A", frozen.getMessage().?.slice());
}

test "global variable operator, and/or, and multi-write targets" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\$g_op = 10
        \\r1 = ($g_op += 5)
        \\$g_and = nil
        \\r2 = ($g_and &&= 99)
        \\$g_and2 = 3
        \\r3 = ($g_and2 &&= 7)
        \\$g_or = nil
        \\r4 = ($g_or ||= 11)
        \\r5 = ($g_or ||= 22)
        \\$g_a, $g_b = 4, 8
        \\r1 == 15 && $g_op == 15 && r2.nil? && $g_and.nil? && r3 == 7 && $g_and2 == 7 &&
        \\  r4 == 11 && r5 == 11 && $g_or == 11 && $g_a == 4 && $g_b == 8
    ));
}

test "global variable aliases resolve to canonical names for read, write, and defined?" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\$VERBOSE = nil
        \\v_alias = [$-v.nil?, $-w.nil?]
        \\$-v = :v2
        \\v_write = $VERBOSE == true
        \\
        \\$DEBUG = :d1
        \\d_alias = $-d == :d1
        \\$-d = :d2
        \\d_write = $DEBUG == :d2
        \\
        \\$0 = "prog1"
        \\p_alias = $PROGRAM_NAME == "prog1"
        \\$PROGRAM_NAME = "prog2"
        \\p_write = $0 == "prog2"
        \\
        \\$> = $stdout
        \\out_alias = $>.equal?($stdout)
        \\
        \\v_alias.all? && v_write && d_alias && d_write && p_alias && p_write && out_alias &&
        \\  defined?($-v) == "global-variable" && defined?($PROGRAM_NAME) == "global-variable"
    ));
}

test "special globals check what they're assigned the way Ruby's setters do" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqualStrings(
        \\[[TypeError, "value of $-0 must be String"], [TypeError, "value of $; must be String or Regexp"], [TypeError, "$> must have write method, Integer given"], [NameError, "$$ is a read-only variable"], [NameError, "$: is a read-only variable"], [ArgumentError, "$! not set"], [TypeError, "no implicit conversion of Integer into String"], true, ["conv", true], ["a:1"], [Ractor::IsolationError, "can not access global variable $0 from non-main Ractor"], [NameError, "$-a is a read-only variable"]]
    , (try vm.evalString(mem,
        \\o = Object.new
        \\def o.to_str = "conv"
        \\out = [-> { $-0 = 1 }, -> { $; = 1 }, -> { $> = 1 }, -> { $$ = 1 }, -> { $: = [] }, -> { $@ = [] }, -> { $PROGRAM_NAME = 1 }].map do |f|
        \\  f.call
        \\rescue => e
        \\  [e.class, e.message]
        \\end
        \\$VERBOSE = 1
        \\out << $VERBOSE
        \\$VERBOSE = false
        \\$0 = o
        \\out << [$0, $0.frozen?]
        \\begin
        \\  raise "x"
        \\rescue
        \\  $@ = ["a:1"]
        \\  out << $!.backtrace
        \\end
        \\out << Ractor.new { begin; $0 = "x"; rescue => e; [e.class, e.message]; end }.value
        \\out << Ractor.new { begin; $-a = 1; rescue => e; [e.class, e.message]; end }.value
        \\out.inspect
    )).cast(RString).slice());
}

test "top-level constant path definitions, writes, and target assignments" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\class Enclosing
        \\  class ::TopLevelClass
        \\    def self.name_check = "TopLevelClass"
        \\  end
        \\  module ::TopLevelModule
        \\    def self.name_check = "TopLevelModule"
        \\  end
        \\  ::TopLevelConst = "top_const"
        \\  ::TopA, ::TopB = 101, 202
        \\end
        \\TopLevelClass.name_check == "TopLevelClass" &&
        \\  TopLevelModule.name_check == "TopLevelModule" &&
        \\  TopLevelConst == "top_const" &&
        \\  TopA == 101 && TopB == 202
    ));
}

test "compound writes: index &&=, ivar &&=, and constant operator/and/or writes" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\# index and-write
        \\ary = [false, 10]
        \\r_idx1 = (ary[0] &&= true)
        \\r_idx2 = (ary[1] &&= 20)
        \\
        \\# ivar and-write
        \\class IvarTester
        \\  attr_accessor :a, :b
        \\  def test
        \\    @a = false
        \\    r1 = (@a &&= 99)
        \\    @b = 5
        \\    r2 = (@b &&= 15)
        \\    [r1, @a, r2, @b]
        \\  end
        \\end
        \\ivar_res = IvarTester.new.test
        \\
        \\# constant operator, and, or writes
        \\FOO = 10
        \\r_c_op = (FOO += 5)
        \\BAR = 3
        \\r_c_and = (BAR &&= 9)
        \\BAZ ||= 77
        \\r_c_or = (BAZ ||= 88)
        \\
        \\# constant path writes
        \\class PathMod; end
        \\PathMod::P1 ||= 100
        \\r_p_or = (PathMod::P1 ||= 200)
        \\r_p_op = (PathMod::P1 += 50)
        \\r_p_and = (PathMod::P1 &&= 300)
        \\
        \\r_idx1 == false && ary[0] == false && r_idx2 == 20 && ary[1] == 20 &&
        \\  ivar_res[0] == false && ivar_res[1] == false && ivar_res[2] == 15 && ivar_res[3] == 15 &&
        \\  r_c_op == 15 && FOO == 15 && r_c_and == 9 && BAR == 9 && BAZ == 77 && r_c_or == 77 &&
        \\  r_p_or == 100 && r_p_op == 150 && r_p_and == 300 && PathMod::P1 == 300
    ));
}

test "Array#each survives redefinition of the methods it used to depend on" {
    const mem = testing.allocator;

    for ([_][]const u8{
        "class Integer\n  def succ\n    self + 2\n  end\nend\n",
        "class Integer\n  def ==(o)\n    true\n  end\nend\n",
        "class Object\n  def !\n    false\n  end\nend\n",
    }) |patch| {
        const vm = try Process.init(mem);
        defer vm.deinit(mem);
        vm.setRelaxed();

        const src = try std.mem.concat(mem, u8, &.{
            patch,
            "sum = 0\n[1, 2, 3].each { |x| sum = sum + x }\nsum\n",
        });
        defer mem.free(src);

        try testing.expectEqual(6, (try vm.evalString(mem, src)).toInt());
    }
}

test "an escaped literal in the prelude survives the parse tree it came from" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `String#inspect` is `"\"" + self + "\""`, and that `"\""` is the only escaped
    // literal in the whole prelude. Escaped literals are the case where prism hands
    // over a buffer *it* owns (`PM_STRING_OWNED`) rather than a view into the source,
    // so they are the only ones that can dangle.
    //
    // They did. `compileScopeInner` destroys the parse tree when it returns the CFG,
    // and `loadFeature` calls `encode` afterwards — so the bytes were copied out of
    // freed memory and the quotes came back as whatever was there. Under the Zig
    // collector that was usually zero and looked like a display quirk; under MMTk,
    // whose recycled lines are not zeroed, it was visibly a different byte each run.
    // The HIR now owns its literal bytes (`Compiler.compileStringNode`).
    const inspected = try vm.evalString(mem, "\"hi\".inspect");
    try testing.expectEqualStrings("\"hi\"", inspected.cast(RString).slice());

    // The unescaped prelude literals, for contrast: these were always fine, because
    // they point into the `@embedFile` source, which outlives everything. Asserting
    // both halves keeps the test honest about what actually broke.
    const obj = try vm.evalString(mem, "Object.new.inspect");
    try testing.expect(std.mem.startsWith(u8, obj.cast(RString).slice(), "#<Object:0x"));
    try testing.expect(std.mem.endsWith(u8, obj.cast(RString).slice(), ">"));

    // An escaped literal reaching the prelude's *symbol* path has the same hazard and
    // the same fix; nothing in the prelude spells one yet, so this covers the path
    // from user code, where it also has to keep working.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, ":\"a\\tb\" == :\"a\\tb\""));
}

test "the Primitive escape hatch backs a builtin, but is inert in user code" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `Object#inspect` (builtin/object.rb) reaches native code through
    // `Primitive.obj_address`, so a working result proves the whole vertical:
    // compile-time resolution, `invokebuiltin`, and the native call.
    const inspected = try vm.evalString(mem, "Object.new.inspect");
    try testing.expect(std.mem.startsWith(u8, inspected.cast(RString).slice(), "#<Object:0x"));

    // The same call in user code has no table installed, so `Primitive` is an
    // ordinary (undefined) constant — a NameError, exactly as in CRuby.
    try testing.expectError(error.RubyException, vm.evalString(mem, "Primitive.address_of(self)"));
}

test "$stdout is an IO and puts/write reach it through the object model" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(0, (try vm.evalString(mem, "$stdout.write(\"\")")).toInt());
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "$stdout.class == IO"));
}

test "File writes, reads back, and is an IO through the class graph" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A real file (never fd 1: raw bytes on the test runner's stdout deadlock the
    // build). Pid-unique so concurrent `zig build test` processes do not collide.
    const path = try std.fmt.allocPrintSentinel(mem, "/tmp/zruby_filetest_{d}.txt", .{std.c.getpid()}, 0);
    defer mem.free(path);
    defer _ = std.c.unlink(path.ptr);

    // Write through the block form, then read the whole thing back. That `f.write`
    // and `f.read` resolve at all is the inheritance check: they are defined on IO,
    // and File < IO shares the `.io` layout — so a File instance is a working IO.
    const write_then_read = try std.fmt.allocPrint(mem,
        \\File.open("{s}", "w") {{ |f| f.write("hi\nbye\n") }}
        \\File.read("{s}")
    , .{ path, path });
    defer mem.free(write_then_read);
    const contents = try vm.evalString(mem, write_then_read);
    try testing.expectEqualStrings("hi\nbye\n", contents.cast(RString).slice());

    // The block form closes on the way out, however the block leaves.
    const block_closes = try std.fmt.allocPrint(mem,
        \\saved = nil
        \\File.open("{s}") {{ |f| saved = f }}
        \\saved.closed?
    , .{path});
    defer mem.free(block_closes);
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, block_closes));

    // Explicit close is idempotent, and reading a closed file raises IOError.
    const closed_raises = try std.fmt.allocPrint(mem,
        \\f = File.open("{s}")
        \\f.close
        \\f.close
        \\begin
        \\  f.read
        \\  false
        \\rescue IOError
        \\  true
        \\end
    , .{path});
    defer mem.free(closed_raises);
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, closed_raises));
}

test "IO.pipe returns a connected pair of IOs" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Both ends are plain IOs (not Files) and the bytes make it across. Written and
    // closed before the read, because a read on a still-open empty pipe would block
    // the whole process — see the thread test below.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ios = IO.pipe
        \\ios.length == 2 && ios[0].class == IO && ios[1].class == IO
    ));

    const round_trip = try vm.evalString(mem,
        \\ios = IO.pipe
        \\ios[1].write("hi\nbye\n")
        \\ios[1].close
        \\ios[0].read
    );
    try testing.expectEqualStrings("hi\nbye\n", round_trip.cast(RString).slice());

    // Reading a closed end raises, like any other IO.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ios = IO.pipe
        \\ios[0].close
        \\ios[1].close
        \\begin
        \\  ios[0].read
        \\  false
        \\rescue IOError
        \\  true
        \\end
    ));
}

test "IO.pipe's block form returns the block's value and closes both ends" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem,
        \\IO.pipe { |r, w| w.write("in block"); w.close; r.read }
    );
    try testing.expectEqualStrings("in block", result.cast(RString).slice());

    // Both ends are closed on the way out, however the block leaves — including the
    // one the block already closed itself (close is idempotent).
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\$saved = nil
        \\IO.pipe { |r, w| $saved = [r, w] }
        \\$saved[0].closed? && $saved[1].closed?
    ));

    // An exception still closes them.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\$saved = nil
        \\begin
        \\  IO.pipe { |r, w| $saved = [r, w]; raise ArgumentError, "boom" }
        \\rescue ArgumentError
        \\end
        \\$saved[0].closed? && $saved[1].closed?
    ));
}

test "a read with no writer yet parks on the reactor instead of stalling the process" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The pipe rides a global because thread bodies cannot capture enclosing locals yet.
    //
    // Note where the `join` is: *after* the read. Main reaches `read` before the writer
    // thread has ever been scheduled, so the pipe is empty and the fd is not ready. With
    // a blocking chokepoint this deadlocked the whole process — nothing could preempt
    // main to run the writer. It passes now only because the read parks on the reactor,
    // the scheduler picks the writer, and readiness hands control back.
    const got = try vm.evalString(mem,
        \\$ios = IO.pipe
        \\t = Thread.new do
        \\  $ios[1].write("from thread")
        \\  $ios[1].close
        \\end
        \\data = $ios[0].read
        \\t.join
        \\data
    );
    try testing.expectEqualStrings("from thread", got.cast(RString).slice());
}

test "a parked reader resumes as the writer dribbles, and sees EOF on close" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The log pins down the interleaving rather than just the bytes: main announces the
    // read and then disappears until EOF, while the writer gets all three turns in
    // between. That ordering is only possible if `read` really suspended the thread.
    const log = try vm.evalString(mem,
        \\$ios = IO.pipe
        \\$log = []
        \\t = Thread.new do
        \\  i = 0
        \\  while i < 3
        \\    $log << "write"
        \\    $ios[1].write("chunk ")
        \\    Thread.pass
        \\    i = i + 1
        \\  end
        \\  $ios[1].close
        \\end
        \\$log << "reading"
        \\$data = $ios[0].read
        \\$log << "read done"
        \\t.join
        \\$log.inspect + " " + $data
    );
    try testing.expectEqualStrings(
        "[\"reading\", \"write\", \"write\", \"write\", \"read done\"] chunk chunk chunk ",
        log.cast(RString).slice(),
    );
}

test "an exception in flight survives a park inside its ensure block" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A parks *inside an ensure*, mid-unwind, with its exception in flight, and B
    // raises and handles its own while A is suspended. A must still rescue its own.
    const log = try vm.evalString(mem,
        \\$p = IO.pipe
        \\$log = []
        \\a = Thread.new do
        \\  begin
        \\    begin
        \\      raise ArgumentError, "from A"
        \\    ensure
        \\      $log << "A parks"
        \\      $p[0].read
        \\    end
        \\  rescue => e
        \\    $log << "A rescued " + e.message
        \\  end
        \\end
        \\b = Thread.new do
        \\  begin
        \\    raise RuntimeError, "from B"
        \\  rescue => e
        \\    $log << "B rescued " + e.message
        \\  end
        \\  $p[1].write("go")
        \\  $p[1].close
        \\end
        \\a.join
        \\b.join
        \\$log.inspect
    );
    try testing.expectEqualStrings(
        "[\"A parks\", \"B rescued from B\", \"A rescued from A\"]",
        log.cast(RString).slice(),
    );
}

test "each thread and fiber sees its own $!" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const log = try vm.evalString(mem,
        \\log = []
        \\q = Queue.new
        \\r = Queue.new
        \\t = Thread.new do
        \\  begin
        \\    raise "thread"
        \\  rescue
        \\    q << 1
        \\    r.pop
        \\    log << $!.message
        \\  end
        \\end
        \\q.pop
        \\log << $!.inspect
        \\f = Fiber.new do
        \\  begin
        \\    raise "fiber"
        \\  rescue
        \\    Fiber.yield
        \\    log << $!.message
        \\  end
        \\end
        \\begin
        \\  raise "main"
        \\rescue
        \\  r << 1
        \\  t.join
        \\  f.resume
        \\  log << $!.message
        \\  f.resume
        \\  log << $!.message
        \\end
        \\log.inspect
    );
    try testing.expectEqualStrings(
        "[\"nil\", \"thread\", \"main\", \"fiber\", \"main\"]",
        log.cast(RString).slice(),
    );
}

test "a writer parks when the pipe buffer fills and finishes as the reader drains" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // 256KB through a buffer that holds 64KB: the write cannot complete in one syscall,
    // so the writer parks on `EVFILT_WRITE` several times and only drains because the
    // reader is running in between. Byte-exactness is also the moving-GC check — the
    // payload is far too big to embed, and `builtinIoWrite` re-derives its slice after
    // every park precisely so a collection during one cannot leave it writing from a
    // stale address.
    const ok = try vm.evalString(mem,
        \\$big = "abcdefgh"
        \\i = 0
        \\while i < 15
        \\  $big = $big + $big
        \\  i = i + 1
        \\end
        \\$ios = IO.pipe
        \\t = Thread.new do
        \\  $ios[1].write($big)
        \\  $ios[1].close
        \\end
        \\got = $ios[0].read
        \\t.join
        \\got.length == 262144 && got == $big
    );
    try testing.expectEqual(Value.qtrue, ok);
}

test "dropped pipes are reclaimed by the fd finalizer" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // 400 pipes = 800 descriptors, well past a typical 256 soft limit, and none are
    // closed by hand. Getting through proves the `autoclose` finalizer plus the
    // `EMFILE`/`ENFILE` retry in `builtinIoPipe` actually recycle descriptors — the
    // same `rb_gc_for_fd` trick `File.open` uses, which fd pressure alone would never
    // trigger since it is invisible to a memory-driven collector.
    const n = try vm.evalString(mem,
        \\i = 0
        \\while i < 400
        \\  IO.pipe
        \\  i = i + 1
        \\end
        \\i
    );
    try testing.expectEqual(400, n.toInt());
}

test "puts and print use a String argument as-is, without calling to_s" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    vm.setRelaxed();

    // Pid-unique, and never fd 1: raw bytes on the test runner's stdout deadlock the
    // build. `$stdout` is a plain global, so redirecting it captures what `puts` writes.
    const path = try std.fmt.allocPrintSentinel(mem, "/tmp/zruby_putstest_{d}.txt", .{std.c.getpid()}, 0);
    defer mem.free(path);
    defer _ = std.c.unlink(path.ptr);

    // CRuby's `rb_io_puts` tests `RB_TYPE_P(argv[i], T_STRING)` and writes the argument
    // itself, so a redefined `String#to_s` never runs; `print` short-circuits the same
    // way through `rb_obj_as_string`. Non-Strings still dispatch, which is what the
    // Integer line checks.
    const src = try std.fmt.allocPrint(mem,
        \\class String
        \\  def to_s
        \\    "hahaha"
        \\  end
        \\end
        \\f = File.open("{s}", "w")
        \\$stdout = f
        \\puts "kept"
        \\print "also"
        \\puts 7
        \\f.close
        \\File.read("{s}")
    , .{ path, path });
    defer mem.free(src);

    const contents = try vm.evalString(mem, src);
    try testing.expectEqualStrings("kept\nalso7\n", contents.cast(RString).slice());
}

test "puts writes an Array one element per line" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const path = try std.fmt.allocPrintSentinel(mem, "/tmp/zruby_putsary_{d}.txt", .{std.c.getpid()}, 0);
    defer mem.free(path);
    defer _ = std.c.unlink(path.ptr);

    const src = try std.fmt.allocPrint(mem,
        \\f = File.open("{s}", "w")
        \\f.puts [1, [2, [nil, "x\n"]], :a]
        \\f.puts []
        \\a = [3]
        \\a << a
        \\f.puts a
        \\o = Object.new
        \\def o.to_ary = [7, 8]
        \\f.puts o
        \\f.close
        \\File.read("{s}")
    , .{ path, path });
    defer mem.free(src);

    const contents = try vm.evalString(mem, src);
    try testing.expectEqualStrings("1\n2\n\nx\na\n3\n[...]\n7\n8\n", contents.cast(RString).slice());
}

test "block_given? is a real method, so redefinition shadows it" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    vm.setRelaxed();

    // Own VM: this pollutes Object's method table on purpose.
    const shadowed = try vm.evalString(mem,
        \\def block_given?
        \\  42
        \\end
        \\def m
        \\  block_given?
        \\end
        \\m { }
    );
    try testing.expectEqual(42, shadowed.toInt());
}

test "Integer#times is a Ruby-implemented iterator" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // No local capture yet, so the block can't accumulate into a local —
    // observe via the return value (`times` returns self) and via a constant,
    // which a block *can* write: it goes through the block's captured cref,
    // not the local scope. Reading it back in a second snippet also proves the
    // write landed on Object and not somewhere transient.
    const n = try vm.evalString(mem, "3.times { |i| LAST = i }");
    try testing.expectEqual(3, n.toInt());
    try testing.expectEqual(2, (try vm.evalString(mem, "LAST")).toInt());

    // Blockless: an Enumerator over the same count.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "5.times.is_a?(Enumerator)"));
    try testing.expectEqual(5, (try vm.evalString(mem, "5.times.size")).toInt());
}

test "a module defined in Ruby can be included, and its methods dispatch" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\module Foo
        \\  def bar
        \\    42
        \\  end
        \\end
        \\class Baz
        \\  include Foo
        \\end
        \\Baz.new.bar
    );
    try testing.expectEqual(42, v.toInt());

    // `hash` and `class` still answer now that `Kernel` owns them rather than
    // `Object`, and reach a Ruby-defined class through the same ancestry walk.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "x = Baz.new\nx.hash == x.hash"));
    // Both held: the hash comes from the address, and a dead first one can hand its
    // address straight to the second.
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "a = Baz.new\nb = Baz.new\na.hash == b.hash"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "Baz.new.class == Baz"));

    // `include A, B` applies its arguments in reverse, so `A` ends up nearest and
    // wins. Here rather than in a Zig test because the argument list has to be in
    // slots the collector rewrites, and the VM's register file is exactly that.
    const which = try vm.evalString(mem,
        \\module A
        \\  def which
        \\    1
        \\  end
        \\end
        \\module B
        \\  def which
        \\    2
        \\  end
        \\end
        \\class Both
        \\  include A, B
        \\end
        \\Both.new.which
    );
    try testing.expectEqual(1, which.toInt());
}

test "symbol literals are interned immediates that carry their name" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A symbol is an immediate carrying its name.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, ":greeting.is_a?(Symbol) && :greeting.to_s == \"greeting\""));

    // Two occurrences of `:foo` in separate compilations land on one object, which is
    // what makes `==`/`equal?`/`hash` work with no symbol-specific code behind them.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, ":greeting.equal?(:greeting)"));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, ":greeting.equal?(:other)"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, ":foo == :foo"));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, ":foo == :bar"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, ":foo.hash == :foo.hash"));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, ":foo.hash == :bar.hash"));

    // A name that is not an identifier still reaches the pool verbatim: the parser
    // hands over the unescaped bytes, and nothing downstream re-lexes them.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, ":\"two words\".to_s == \"two words\""));

    // The escaped form, where prism hands over a buffer it allocated rather than a
    // slice of the source — so the name has to be copied out before the tree is freed.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, ":\"a\\tb\".to_s == \"a\\tb\""));

    // `Symbol` is a real class, reachable by name, and a symbol reports it.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, ":foo.class.equal?(Symbol)"));

    // Through a local and through a call, so the value crosses the register allocator
    // and a frame boundary rather than going straight to `leave`.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\def echo(x)
        \\  x
        \\end
        \\y = :greeting
        \\echo(y).equal?(:greeting)
    ));
}

test "a literal reaches the runtime as UTF-8 whatever the magic comment names" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(
        mem,
        "# encoding: iso-8859-1\ns = \"caf\xe9\"\ns.encoding.name == \"UTF-8\" && s == \"caf\\u00e9\"",
    ));

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\# encoding: iso-8859-1
        \\"\u00e9".encoding.name == "UTF-8"
    ));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\# encoding: us-ascii
        \\"\xff".encoding.name == "ASCII-8BIT"
    ));

    // `__ENCODING__` is the same shared object `Encoding.find` hands back.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\# encoding: koi8-r
        \\__ENCODING__.equal?(Encoding.find("UTF-8"))
    ));
}

test "a symbol's string is UTF-8 when its name is ASCII" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const s = try vm.evalString(mem, ":abc.to_s");
    try testing.expectEqual(encoding.Enc.utf_8, s.encodingIndex());
    try testing.expectEqualStrings("abc", s.cast(RString).slice());

    const i = try vm.evalString(mem, ":abc.inspect");
    try testing.expectEqual(encoding.Enc.utf_8, i.encodingIndex());
    try testing.expectEqualStrings(":abc", i.cast(RString).slice());
}

test "case mapping keeps the receiver's encoding and leaves it alone" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const up = try vm.evalString(mem, "\"\\xe9abc\".b.upcase");
    try testing.expectEqual(encoding.Enc.ascii_8bit, up.encodingIndex());
    try testing.expectEqualStrings("\xe9ABC", up.cast(RString).slice());

    // A frozen literal that maps to itself still has to come back as a new
    // mutable String, not the literal.
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem,
        \\s = "ABC"
        \\s.upcase.equal?(s)
    ));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "\"ABC\".upcase.frozen?"));

    const raised = try vm.evalString(mem,
        \\begin
        \\  "\xe3\x81".upcase
        \\rescue ArgumentError => e
        \\  e.message
        \\end
    );
    try testing.expectEqualStrings("input string invalid", raised.cast(RString).slice());
}

test "raise builds an exception, leaves it in errinfo, and stops the program" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A string message.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\begin; raise "boom"; rescue => e; e.class.equal?(RuntimeError) && e.message == "boom"; end
    ));

    // A bare raise with nothing in flight: a RuntimeError with an empty message.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\begin; raise; rescue => e; e.class.equal?(RuntimeError) && e.message == ""; end
    ));

    // A class reached as an ordinary constant — what makes the tree `bootstrap` loads
    // load-bearing rather than decorative.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\begin; raise TypeError, "nope"; rescue => e; e.class.equal?(TypeError) && e.message == "nope"; end
    ));

    // A Ruby-defined subclass inherits `Exception`'s allocator through the superclass
    // walk in `allocFuncFor`, so `raise MyError` needs no registration.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\begin
        \\  class MyError < StandardError; end
        \\  raise MyError, "mine"
        \\rescue => e
        \\  e.class.equal?(MyError) && e.message == "mine"
        \\end
    ));

    // Raising something that is not a class is a TypeError, not a cell with a fixnum
    // class word — `newException` checks instead of trusting.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\begin; raise 42, "x"; rescue => e; e.class.equal?(TypeError) && e.message == "exception class/object expected"; end
    ));

    // An exception is an ordinary object, and `message` falls back to the class name
    // when there is none — so a bare `raise TypeError` still prints something.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\TypeError.new.class.equal?(TypeError) && TypeError.new.message == "TypeError"
    ));
}

test "an unrescued raise unwinds out of nested frames and leaves the VM usable" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A raise two Ruby frames deep (`outer` -> `inner` -> raise), unrescued,
    // propagates all the way out of `eval`. What matters is that it arrives carrying
    // its message and leaves the VM clean enough to run the next program.
    const deep = try vm.expectRaises(mem, vm.eRuntimeError(),
        \\def inner
        \\  raise "deep"
        \\end
        \\def outer
        \\  inner
        \\end
        \\outer
    );
    try testing.expectEqualStrings("deep", deep.getMessage().?.slice());

    try testing.expectEqual(3, (try vm.evalString(mem, "1 + 2")).toInt());
}

/// The message of an exception as bytes, or null when it has none. A helper rather
/// than `Exception#message` because that method answers the class name for an unset
/// message, which is the one distinction these tests are checking.
fn messageOf(exc: Value) ?[]const u8 {
    const msg = exc.cast(RException).message;
    if (!msg.isHeapObject()) return null;
    return msg.cast(RString).slice();
}

test "a symbol shares the pool with the method and constant names around it" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.evalString(mem, "nil");

    // `String` was interned during bootstrap, so the literal has to find that id
    // rather than mint a second one — otherwise a later `send`-style lookup would
    // miss on a symbol that prints identically to the name it is meant to match.
    const before = vm.symbolCount();
    const sym = try vm.evalString(mem, ":String");
    try testing.expectEqual(before, vm.symbolCount());
    try testing.expectEqual(vm.intern("String"), sym.toSymbolId());
}

test "rescue catches a raise and the begin yields the handler's value" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The value of the whole `begin` comes from whichever arm ran, so this is the
    // join phi as much as it is the unwind.
    try testing.expectEqual(2, (try vm.evalString(mem,
        \\begin
        \\  raise "boom"
        \\  1
        \\rescue
        \\  2
        \\end
    )).toInt());

    // No raise: the body's value, and the pad never runs.
    try testing.expectEqual(1, (try vm.evalString(mem,
        \\begin
        \\  1
        \\rescue
        \\  2
        \\end
    )).toInt());

    // A raise a frame down still lands here: the catch table is per frame and the
    // unwind walks out until one covers the pc.
    try testing.expectEqual(42, (try vm.evalString(mem,
        \\def f
        \\  raise "boom"
        \\end
        \\begin
        \\  f
        \\rescue
        \\  42
        \\end
    )).toInt());

    // Nothing here is protected, so the raise still leaves `eval` — a catch table
    // that over-covers would swallow this.
    const escaped = try vm.expectRaises(mem, vm.eRuntimeError(),
        \\begin
        \\  1
        \\rescue
        \\  2
        \\end
        \\raise "escaped"
    );
    try testing.expectEqualStrings("escaped", escaped.getMessage().?.slice());
}

test "a landing pad reads the last assignment made inside the region" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The pad has no predecessors, so this value cannot arrive through a phi. It
    // comes from the env area, written through at the assignment.
    try testing.expectEqual(2, (try vm.evalString(mem,
        \\x = 1
        \\begin
        \\  x = 2
        \\  raise "boom"
        \\  x = 3
        \\rescue
        \\  x
        \\end
    )).toInt());

    // Assigned before the region and not inside it: the pad still sees it.
    try testing.expectEqual(7, (try vm.evalString(mem,
        \\x = 7
        \\begin
        \\  raise "boom"
        \\rescue
        \\  x
        \\end
    )).toInt());

    // First assigned inside the region, raise before the assignment: nil, not the
    // `qundef` fill `frame_setup` leaves in an untouched slot.
    try testing.expectEqual(Value.qnil, try vm.evalString(mem,
        \\begin
        \\  raise "boom"
        \\  y = 5
        \\rescue
        \\  y
        \\end
    ));

    // Assignments in both arms, read after the join: an ordinary phi over the two
    // paths, on top of the env traffic.
    try testing.expectEqual(3, (try vm.evalString(mem,
        \\a = 1
        \\begin
        \\  a = 2
        \\  raise "boom"
        \\rescue
        \\  a = 3
        \\end
        \\a
    )).toInt());

    // A branch inside the region: every block the body makes is protected, not
    // just the first one.
    try testing.expectEqual(7, (try vm.evalString(mem,
        \\begin
        \\  if true
        \\    raise "boom"
        \\  else
        \\    1
        \\  end
        \\rescue
        \\  7
        \\end
    )).toInt());
}

test "rescue nests, and a rescue body is protected only by the outer handler" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The innermost enclosing handler wins.
    try testing.expectEqual(1, (try vm.evalString(mem,
        \\begin
        \\  begin
        \\    raise "boom"
        \\  rescue
        \\    1
        \\  end
        \\rescue
        \\  2
        \\end
    )).toInt());

    // A raise after the inner `end` is outside the inner region.
    try testing.expectEqual(2, (try vm.evalString(mem,
        \\begin
        \\  begin
        \\    3
        \\  rescue
        \\    1
        \\  end
        \\  raise "boom"
        \\rescue
        \\  2
        \\end
    )).toInt());

    // A raise in the handler is not caught by its own `rescue` — the pad carries
    // the enclosing handler, which here is none.
    const outer = try vm.expectRaises(mem, vm.eRuntimeError(),
        \\begin
        \\  raise "inner"
        \\rescue
        \\  raise "outer"
        \\end
    );
    try testing.expectEqualStrings("outer", outer.getMessage().?.slice());

    // A method that catches its own raise leaves nothing behind for its caller.
    try testing.expectEqual(2, (try vm.evalString(mem,
        \\def g
        \\  begin
        \\    raise "a"
        \\  rescue
        \\    1
        \\  end
        \\end
        \\begin
        \\  g
        \\  raise "b"
        \\rescue
        \\  2
        \\end
    )).toInt());
}

test "an unused begin still compiles and still catches" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Nothing reads the value, so DCE takes the join phi and both arms with it.
    // `get_exception` has to survive that — it clears `errinfo` — and the pad has
    // to stay a block the CFG cleanup will not splice away.
    try testing.expectEqual(99, (try vm.evalString(mem,
        \\begin
        \\  raise "boom"
        \\rescue
        \\  1
        \\end
        \\99
    )).toInt());

    // An empty body and an empty handler: both arms are a bare jump before
    // cleanup, which is the shape that finds an off-by-one in block splicing.
    try testing.expectEqual(Value.qnil, try vm.evalString(mem,
        \\begin
        \\rescue
        \\end
    ));

    try testing.expectEqual(7, (try vm.evalString(mem,
        \\begin
        \\rescue
        \\  5
        \\end
        \\7
    )).toInt());
}

test "is_a? and kind_of? answer for the whole ancestry" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The receiver's own class, then each link up the superclass chain.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "5.is_a?(Integer)"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "5.is_a?(Numeric)"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "5.is_a?(Object)"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "5.is_a?(BasicObject)"));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "5.is_a?(String)"));

    // A module in the chain, not a class: `Object` includes `Kernel`, so the walk
    // has to see through the iclass standing for it.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "5.is_a?(Kernel)"));

    // The same function under both names, so neither is the poor relation.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "5.kind_of?(Numeric)"));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "5.kind_of?(String)"));

    // Immediates and heap objects alike, since `classOf` reaches them differently.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "nil.is_a?(NilClass)"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "true.is_a?(TrueClass)"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, ":a.is_a?(Symbol)"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "\"x\".is_a?(String)"));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "nil.is_a?(Integer)"));

    // A class is an instance too: `Class` is a `Module`.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "Integer.is_a?(Class)"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "Integer.is_a?(Module)"));

    // Not a class or module: TypeError once stage 6 makes these real raises.
    const not_class = try vm.expectRaises(mem, vm.eTypeError(), "5.is_a?(3)");
    try testing.expectEqualStrings("class or module required", not_class.getMessage().?.slice());
    _ = try vm.expectRaises(mem, vm.eTypeError(), "5.is_a?(nil)");
}

test "is_a? follows user-defined classes and includes" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\class A; end
        \\class B < A; end
        \\B.new.is_a?(A)
    ));

    // Ancestry is one-way: a parent is not an instance of its child.
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem,
        \\class A; end
        \\class B < A; end
        \\A.new.is_a?(B)
    ));

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\module M; end
        \\class C
        \\  include M
        \\end
        \\C.new.is_a?(M)
    ));

    // An uninvolved module answers false, so the walk is not just "is a module".
    // Fresh names: one VM serves every snippet here, and `class C` would reopen
    // the C above rather than declare a new one.
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem,
        \\module N; end
        \\class E; end
        \\E.new.is_a?(N)
    ));

    // Inherited through the superclass, one link past where the include happened.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\class F < C; end
        \\F.new.is_a?(M)
    ));
}

test "Module#=== asks about the argument's ancestry" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "Integer === 5"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "Numeric === 5"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "Object === 5"));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "String === 5"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "String === \"x\""));

    // A module, reached through the iclass `include` spliced in.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "Kernel === 5"));

    // Receiver and argument are not interchangeable: `Integer` is an instance of
    // `Class`, and `String` is not an instance of `Integer`.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "Class === Integer"));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "Integer === String"));

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\class P; end
        \\class Q < P; end
        \\P === Q.new
    ));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem,
        \\Q === P.new
    ));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\module R; end
        \\class S
        \\  include R
        \\end
        \\R === S.new
    ));

    // The exception hierarchy, which is what a `rescue` filter will match on.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "StandardError === RuntimeError.new"));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "TypeError === RuntimeError.new"));
}

test "Module#=== does not go through the argument's is_a?" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    vm.setRelaxed();

    // Own VM: this redefines `is_a?` on a class, and the point is what that does
    // *not* affect. `===` walks the ancestry itself, so a `rescue` filter cannot be
    // steered by a method the raised object happens to define.
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem,
        \\class T
        \\  def is_a?(x)
        \\    false
        \\  end
        \\end
        \\T.new.is_a?(T)
    ));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "T === T.new"));

    // And the other direction: `is_a?` claiming everything does not widen `===`.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\class U
        \\  def is_a?(x)
        \\    true
        \\  end
        \\end
        \\U.new.is_a?(String)
    ));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "String === U.new"));
}

test "Object#=== is ==, and Module#=== still wins where both apply" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "5 === 5"));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "5 === 6"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "nil === nil"));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "nil === false"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, ":a === :a"));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, ":a === :b"));

    // Whatever `==` answers, `===` answers — so `String#==` becoming a content
    // comparison carried `===` along with it, with nothing here to change.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "\"a\" === \"a\""));
    try testing.expectEqual(
        try vm.evalString(mem, "\"a\" == \"a\""),
        try vm.evalString(mem, "\"a\" === \"a\""),
    );

    // `Module` is nearer than `Object` on a class's ancestry, so a class receiver
    // asks about ancestry and everything else asks about equality.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "Integer === 5"));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "Integer === Integer"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "Class === Integer"));

    // The reason this one is Ruby and `Module#===` is Zig: it dispatches `==`, and
    // a native method cannot reach a Ruby-defined one.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\class X
        \\  def ==(o)
        \\    true
        \\  end
        \\end
        \\X.new === 7
    ));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem,
        \\class Y
        \\  def ==(o)
        \\    false
        \\  end
        \\end
        \\Y.new === Y.new
    ));

    // Identity comes first, so an object is `===` itself however its `==` votes.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\y = Y.new
        \\y === y
    ));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem,
        \\y = Y.new
        \\y == y
    ));
}

test "equal? is identity and ignores ==" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\x = "a"
        \\x.equal?(x)
    ));
    // Two heap objects with equal contents are still two objects.
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "\"a\".equal?(\"a\".dup)"));

    // Immediates are the same word, so identity holds without any allocation.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "5.equal?(5)"));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "5.equal?(6)"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "nil.equal?(nil)"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, ":a.equal?(:a)"));

    // Redefining `==` does not move it: `equal?` is the one that stays identity.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\class Z
        \\  def ==(o)
        \\    false
        \\  end
        \\end
        \\z = Z.new
        \\z.equal?(z)
    ));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "Z.new.equal?(Z.new)"));
}

test "String#hash is over the bytes, not the address" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Two distinct objects — `equal?` says so — with one hash between them. Identity
    // hashing cannot produce this, which is the whole point of the change.
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "\"abc\".equal?(\"abc\".dup)"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "\"abc\".hash == \"abc\".dup.hash"));

    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "\"abc\".hash == \"abd\".hash"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "\"\".hash == \"\".hash"));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "\"\".hash == \"a\".hash"));

    // `Integer`, so the u64 came through `hashToFixnum` rather than out a side door.
    // Read after the eval, not as an argument beside it: a compaction in there moves
    // the class, and the comparison would be against its old address.
    const hash_class = try vm.evalString(mem, "\"abc\".hash.class");
    try testing.expectEqual(vm.cInteger(), hash_class);

    // Allocations between the two strings, so under `-Dgc-stress` both
    // have moved by the time they are hashed. Bytes do not care where they landed.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\a = "abc"
        \\filler = "some other string"
        \\more = "and another"
        \\b = "abc"
        \\a.hash == b.hash
    ));
}

test "String equality is by content, and only against a String" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "\"abc\".eql?(\"abc\")"));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "\"abc\".eql?(\"abd\")"));
    // A prefix is not a match: the length is compared, not just the shared bytes.
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "\"abc\".eql?(\"ab\")"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "\"\".eql?(\"\")"));

    // Anything that is not a String is false rather than an error.
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "\"abc\".eql?(:abc)"));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "\"abc\".eql?(1)"));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "\"abc\".eql?(nil)"));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "\"abc\".eql?(String)"));

    // `==` is the same comparison, where it used to be `Object#==`'s identity.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "\"abc\" == \"abc\""));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "\"abc\" == \"abd\""));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "\"abc\" == 1"));

    // Content equality and equal hashes agree, since both read the same bytes — the
    // contract a `Hash` will lean on.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\a = "hello"
        \\b = "hello"
        \\a.eql?(b)
    ));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\a = "hello"
        \\b = "hello"
        \\a.hash == b.hash
    ));
}

test "a rescue clause matches on the exception's class" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The exact class, and each ancestor above it.
    try testing.expectEqual(1, (try vm.evalString(mem,
        \\begin
        \\  raise "x"
        \\rescue RuntimeError
        \\  1
        \\end
    )).toInt());
    try testing.expectEqual(1, (try vm.evalString(mem,
        \\begin
        \\  raise "x"
        \\rescue StandardError
        \\  1
        \\end
    )).toInt());
    try testing.expectEqual(1, (try vm.evalString(mem,
        \\begin
        \\  raise "x"
        \\rescue Exception
        \\  1
        \\end
    )).toInt());

    // A sibling class does not match, so the raise carries on out.
    try testing.expectError(error.RubyException, vm.evalString(mem,
        \\begin
        \\  raise "x"
        \\rescue TypeError
        \\  1
        \\end
    ));

    // Several classes in one clause: any of them is enough.
    try testing.expectEqual(1, (try vm.evalString(mem,
        \\begin
        \\  raise "x"
        \\rescue TypeError, RuntimeError
        \\  1
        \\end
    )).toInt());
    try testing.expectError(error.RubyException, vm.evalString(mem,
        \\begin
        \\  raise "x"
        \\rescue TypeError, ArgumentError
        \\  1
        \\end
    ));

    // A user-defined class, matched exactly and through its superclass.
    try testing.expectEqual(1, (try vm.evalString(mem,
        \\class AppError < StandardError; end
        \\begin
        \\  raise AppError
        \\rescue AppError
        \\  1
        \\end
    )).toInt());
    try testing.expectEqual(2, (try vm.evalString(mem,
        \\begin
        \\  raise AppError
        \\rescue StandardError
        \\  2
        \\end
    )).toInt());
    // ...and a sibling of it does not catch it.
    try testing.expectError(error.RubyException, vm.evalString(mem,
        \\class OtherError < StandardError; end
        \\begin
        \\  raise AppError
        \\rescue OtherError
        \\  1
        \\end
    ));
}

test "a bare rescue is rescue StandardError" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(1, (try vm.evalString(mem,
        \\begin
        \\  raise "x"
        \\rescue
        \\  1
        \\end
    )).toInt());

    // `SystemStackError` hangs off `Exception`, not `StandardError`, so a bare
    // clause has to let it past — this is the whole reason the bare case is a
    // `StandardError` test rather than an unconditional jump.
    _ = try vm.expectRaises(mem, vm.eSystemStackError(),
        \\begin
        \\  raise SystemStackError
        \\rescue
        \\  1
        \\end
    );

    try testing.expectEqual(1, (try vm.evalString(mem,
        \\begin
        \\  raise SystemStackError
        \\rescue Exception
        \\  1
        \\end
    )).toInt());
}

test "rescue clauses are tried in source order" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The second clause runs only because the first one declined.
    try testing.expectEqual(2, (try vm.evalString(mem,
        \\begin
        \\  raise "x"
        \\rescue TypeError
        \\  1
        \\rescue RuntimeError
        \\  2
        \\end
    )).toInt());

    // Both clauses could match; the earlier one wins.
    try testing.expectEqual(1, (try vm.evalString(mem,
        \\begin
        \\  raise "x"
        \\rescue RuntimeError
        \\  1
        \\rescue StandardError
        \\  2
        \\end
    )).toInt());
    try testing.expectEqual(2, (try vm.evalString(mem,
        \\begin
        \\  raise "x"
        \\rescue StandardError
        \\  2
        \\rescue RuntimeError
        \\  1
        \\end
    )).toInt());

    // Three that all decline.
    try testing.expectError(error.RubyException, vm.evalString(mem,
        \\begin
        \\  raise "x"
        \\rescue TypeError
        \\  1
        \\rescue ArgumentError
        \\  2
        \\rescue NameError
        \\  3
        \\end
    ));
}

test "rescue => e binds the exception that was caught" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqualStrings("boom", messageOf(try vm.evalString(mem,
        \\begin
        \\  raise "boom"
        \\rescue => e
        \\  e
        \\end
    )).?);
    try testing.expectEqualStrings("boom", messageOf(try vm.evalString(mem,
        \\begin
        \\  raise "boom"
        \\rescue RuntimeError => e
        \\  e
        \\end
    )).?);

    // Each clause binds its own, and only the one that ran.
    try testing.expectEqualStrings("second", messageOf(try vm.evalString(mem,
        \\begin
        \\  raise TypeError, "second"
        \\rescue ArgumentError => a
        \\  a
        \\rescue TypeError => b
        \\  b
        \\end
    )).?);

    // An ordinary local afterwards, not something scoped to the clause.
    try testing.expectEqualStrings("boom", messageOf(try vm.evalString(mem,
        \\begin
        \\  raise "boom"
        \\rescue => e
        \\  1
        \\end
        \\e
    )).?);

    // Never assigned when nothing raises.
    try testing.expectEqual(Value.qnil, try vm.evalString(mem,
        \\begin
        \\  1
        \\rescue => e
        \\  2
        \\end
        \\e
    ));
}

test "an exception no clause claims is re-raised unchanged" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Out through a `begin` that declined, into one that does not.
    try testing.expectEqual(2, (try vm.evalString(mem,
        \\begin
        \\  begin
        \\    raise "x"
        \\  rescue TypeError
        \\    1
        \\  end
        \\rescue RuntimeError
        \\  2
        \\end
    )).toInt());

    // Class and message survive the round trip, so it is the same exception
    // travelling on rather than a fresh one wrapping it: only a `rescue TypeError`
    // catches it, and the message it carries is the one it was raised with.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\begin
        \\  begin
        \\    raise TypeError, "keep me"
        \\  rescue ArgumentError
        \\    1
        \\  end
        \\rescue TypeError => e
        \\  e.message == "keep me"
        \\end
    ));

    // And out of the program entirely, still itself.
    const escaped = try vm.expectRaises(mem, vm.eTypeError(),
        \\begin
        \\  raise TypeError, "escaped"
        \\rescue ArgumentError
        \\  1
        \\end
    );
    try testing.expectEqualStrings("escaped", escaped.getMessage().?.slice());

    // A declining `begin` one frame down.
    try testing.expectEqual(5, (try vm.evalString(mem,
        \\def f
        \\  begin
        \\    raise "x"
        \\  rescue TypeError
        \\    1
        \\  end
        \\end
        \\begin
        \\  f
        \\rescue RuntimeError
        \\  5
        \\end
    )).toInt());
}

test "a rescue whose body cannot raise still compiles" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Nothing in the body can raise, so cleanup empties the protected block. It
    // must not then splice that block away: the pad is reachable only through the
    // handler edge, and blocks that survive still hold operands defined in it.
    try testing.expectEqual(Value.qnil, try vm.evalString(mem,
        \\begin
        \\  1
        \\rescue
        \\  y = 5
        \\end
        \\y
    ));
    try testing.expectEqual(Value.qnil, try vm.evalString(mem,
        \\begin
        \\  1
        \\rescue => e
        \\  2
        \\end
        \\e
    ));

    // The begin's own value still comes from the body.
    try testing.expectEqual(1, (try vm.evalString(mem,
        \\begin
        \\  1
        \\rescue
        \\  2
        \\end
    )).toInt());

    // Same shape one level in, where the outer region protects the inner one.
    try testing.expectEqual(Value.qnil, try vm.evalString(mem,
        \\begin
        \\  begin
        \\    1
        \\  rescue
        \\    w = 5
        \\  end
        \\rescue
        \\  2
        \\end
        \\w
    ));
}

test "ensure runs on the way out and contributes no value" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The `begin` is worth what the body is worth; the ensure body is evaluated
    // for its effect and then dropped.
    try testing.expectEqual(1, (try vm.evalString(mem,
        \\begin
        \\  1
        \\ensure
        \\  2
        \\end
    )).toInt());

    // Run it did, though.
    try testing.expectEqual(9, (try vm.evalString(mem,
        \\x = 0
        \\begin
        \\  1
        \\ensure
        \\  x = 9
        \\end
        \\x
    )).toInt());
}

test "an ensure after a nested loop or a flip-flop compiles" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The finished construct's temporary is undefined on the paths that skipped it,
    // so the ensure's landing pad must not try to carry it.
    try testing.expectEqual(5, (try vm.evalString(mem,
        \\def f(p)
        \\  r = while p
        \\    x = while p; break 5; end
        \\    break x
        \\  end
        \\  begin
        \\    r
        \\  ensure
        \\  end
        \\end
        \\f(true)
    )).toInt());

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\def g(a)
        \\  if a
        \\    v = ((a == 1)..(a == 2)) ? true : false
        \\  end
        \\  begin
        \\    v
        \\  ensure
        \\  end
        \\end
        \\g(1)
    ));
}

test "ensure runs on the throw path, then the exception carries on" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Class and message both come through, so it is the same exception being
    // handed on and not a new one raised by the pad.
    try testing.expectEqualStrings("keep me", messageOf(try vm.evalString(mem,
        \\begin
        \\  begin
        \\    raise TypeError, "keep me"
        \\  ensure
        \\    1
        \\  end
        \\rescue TypeError => e
        \\  e
        \\end
    )).?);

    // The ensure body ran before the outer handler saw anything.
    try testing.expectEqual(9, (try vm.evalString(mem,
        \\x = 0
        \\begin
        \\  begin
        \\    raise "boom"
        \\  ensure
        \\    x = 9
        \\  end
        \\rescue
        \\  x
        \\end
    )).toInt());

    // Nothing rescues, so it leaves the program — after the ensure body.
    try testing.expectError(error.RubyException, vm.evalString(mem,
        \\begin
        \\  raise "escapes"
        \\ensure
        \\  1
        \\end
    ));
}

test "ensure and rescue on one begin: the ensure covers the clauses too" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Rescued path: the clause supplies the value, the ensure still runs.
    try testing.expectEqual(2, (try vm.evalString(mem,
        \\begin
        \\  raise "boom"
        \\rescue
        \\  2
        \\ensure
        \\  9
        \\end
    )).toInt());
    try testing.expectEqual(9, (try vm.evalString(mem,
        \\x = 0
        \\begin
        \\  raise "boom"
        \\rescue
        \\  2
        \\ensure
        \\  x = 9
        \\end
        \\x
    )).toInt());

    // A raise from inside the rescue arm is inside the ensure's region.
    try testing.expectEqualStrings("two", messageOf(try vm.evalString(mem,
        \\begin
        \\  begin
        \\    raise "one"
        \\  rescue
        \\    raise "two"
        \\  ensure
        \\    x = 9
        \\  end
        \\rescue => e
        \\  e
        \\end
    )).?);
    try testing.expectEqual(9, (try vm.evalString(mem,
        \\x = 0
        \\begin
        \\  begin
        \\    raise "one"
        \\  rescue
        \\    raise "two"
        \\  ensure
        \\    x = 9
        \\  end
        \\rescue
        \\  x
        \\end
    )).toInt());
}

test "begin/rescue/else: else runs, and supplies the value, only when nothing raised" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Nothing raised: the else clause runs and its value is the begin's, not the body's.
    try testing.expectEqual(2, (try vm.evalString(mem,
        \\begin
        \\  1
        \\rescue
        \\  3
        \\else
        \\  2
        \\end
    )).toInt());

    // Raised: the else clause is skipped entirely and the arm supplies the value.
    try testing.expectEqual(3, (try vm.evalString(mem,
        \\x = 0
        \\y = begin
        \\  raise "boom"
        \\rescue
        \\  3
        \\else
        \\  x = 9
        \\end
        \\x + y
    )).toInt());

    // The body's locals are in scope in the else clause.
    try testing.expectEqual(42, (try vm.evalString(mem,
        \\begin
        \\  a = 40
        \\rescue
        \\  0
        \\else
        \\  a + 2
        \\end
    )).toInt());

    // An empty else clause is still the value: nil.
    try testing.expect((try vm.evalString(mem,
        \\begin
        \\  7
        \\rescue
        \\  0
        \\else
        \\end
    )).isNil());
}

test "begin/rescue/else: the else clause is outside its own begin's handler" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A raise from the else clause skips the clauses beside it and goes outward.
    try testing.expectEqualStrings("from else", messageOf(try vm.evalString(mem,
        \\begin
        \\  begin
        \\    1
        \\  rescue
        \\    "wrong"
        \\  else
        \\    raise "from else"
        \\  end
        \\rescue => e
        \\  e
        \\end
    )).?);

    // An enclosing ensure does cover it, though, and the raise survives it.
    try testing.expectEqual(9, (try vm.evalString(mem,
        \\x = 0
        \\begin
        \\  begin
        \\    1
        \\  rescue
        \\    "wrong"
        \\  else
        \\    raise "from else"
        \\  ensure
        \\    x = 9
        \\  end
        \\rescue
        \\  x
        \\end
    )).toInt());

    // Normal path through an else inside an ensure: else's value, ensure still runs.
    try testing.expectEqual(2, (try vm.evalString(mem,
        \\begin
        \\  1
        \\rescue
        \\  3
        \\else
        \\  2
        \\ensure
        \\  9
        \\end
    )).toInt());
}

test "begin/rescue/else: retry re-enters the body, and else sees the settled state" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The body runs three times; the else clause runs once, after the last one.
    try testing.expectEqual(3, (try vm.evalString(mem,
        \\n = 0
        \\begin
        \\  n = n + 1
        \\  raise "again" if n < 3
        \\  :body
        \\rescue
        \\  retry
        \\else
        \\  n
        \\end
    )).toInt());
}

test "ensure nests, innermost first, and a raising ensure wins" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // 1 then +10: the inner ensure runs before the outer one sees the exception.
    try testing.expectEqual(11, (try vm.evalString(mem,
        \\a = 0
        \\begin
        \\  begin
        \\    begin
        \\      raise "boom"
        \\    ensure
        \\      a = 1
        \\    end
        \\  ensure
        \\    a = a + 10
        \\  end
        \\rescue
        \\  a
        \\end
    )).toInt());

    // `getexception` clears errinfo before the body runs, so a raise in the
    // ensure replaces the one in flight rather than being lost behind it.
    try testing.expectEqualStrings("from ensure", messageOf(try vm.evalString(mem,
        \\begin
        \\  begin
        \\    raise "original"
        \\  ensure
        \\    raise "from ensure"
        \\  end
        \\rescue => e
        \\  e
        \\end
    )).?);
}

test "a jump out of an ensure region runs the bodies it skips on the way" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `leave` walks out of the frame without passing the pad, so the body is
    // emitted at the return site instead.
    try testing.expectEqual(3, (try vm.evalString(mem,
        \\def m(a)
        \\  begin
        \\    return 1
        \\  ensure
        \\    a.push 2
        \\  end
        \\end
        \\a = []
        \\a.push m(a)
        \\a[0] + a[1]
    )).toInt());

    // The value is read before the body runs, so an assignment in there is too late
    // to change what was returned.
    try testing.expectEqual(1, (try vm.evalString(mem,
        \\def m
        \\  x = 1
        \\  begin
        \\    return x
        \\  ensure
        \\    x = 99
        \\  end
        \\end
        \\m
    )).toInt());

    // Innermost region first, and each body only once.
    try testing.expectEqual(12, (try vm.evalString(mem,
        \\def m(a)
        \\  begin
        \\    begin
        \\      return 0
        \\    ensure
        \\      a.push 1
        \\    end
        \\  ensure
        \\    a.push 2
        \\  end
        \\end
        \\a = []
        \\m(a)
        \\a[0] * 10 + a[1]
    )).toInt());

    // A `return` in the body itself wins, and the outer bodies still run.
    try testing.expectEqual(2, (try vm.evalString(mem,
        \\def m
        \\  begin
        \\    return 1
        \\  ensure
        \\    return 2
        \\  end
        \\end
        \\m
    )).toInt());

    // Same for a jump to a loop that opened outside the region.
    try testing.expectEqual(3, (try vm.evalString(mem,
        \\i = 0
        \\while i < 3
        \\  begin
        \\    break
        \\  ensure
        \\    i = i + 3
        \\  end
        \\end
        \\i
    )).toInt());
    try testing.expectEqual(11, (try vm.evalString(mem,
        \\i = 0
        \\while i < 3
        \\  i = i + 1
        \\  begin
        \\    next
        \\  ensure
        \\    i = i + 10
        \\  end
        \\end
        \\i
    )).toInt());

    // The inlined body is no longer covered by the pad the exit just left, so a
    // raise from it goes outward instead of re-entering the body a second time.
    try testing.expectEqualStrings("boom", messageOf(try vm.evalString(mem,
        \\def m(a)
        \\  begin
        \\    return 1
        \\  ensure
        \\    a.push 1
        \\    raise "boom"
        \\  end
        \\end
        \\a = []
        \\begin
        \\  m(a)
        \\rescue => e
        \\  a.size == 1 ? e : "ran the body #{a.size} times"
        \\end
    )).?);

    // That raise is the enclosing `rescue`'s to catch, not the region's own.
    try testing.expectEqualStrings("boom", (try vm.evalString(mem,
        \\def m
        \\  begin
        \\    begin
        \\      return 1
        \\    ensure
        \\      raise "boom"
        \\    end
        \\  rescue => e
        \\    e.message
        \\  end
        \\end
        \\m
    )).cast(RString).slice());

    // A block's `next` is a `leave` too, so it owes the bodies just the same.
    try testing.expectEqual(21, (try vm.evalString(mem,
        \\a = []
        \\[1, 2].each do |x|
        \\  begin
        \\    next
        \\  ensure
        \\    a.push x
        \\  end
        \\end
        \\a[1] * 10 + a[0]
    )).toInt());

    // A loop wholly inside the region still compiles: the jump stays put.
    try testing.expectEqual(2, (try vm.evalString(mem,
        \\begin
        \\  i = 0
        \\  while i < 3
        \\    i = i + 1
        \\    if i == 2
        \\      break
        \\    end
        \\  end
        \\  i
        \\ensure
        \\  9
        \\end
    )).toInt());
}

/// The message a snippet's `rescue` arm produced. The arm names one exception class, so
/// a wrong class does not match and the exception escapes as `error.RubyException` —
/// which is why these cases assert only the message and still pin the class.
fn rescuedMessage(vm: anytype, code: []const u8) ![]const u8 {
    return (try vm.evalString(testing.allocator, code)).cast(RString).slice();
}

test "a failure the VM used to report as a Zig error is a rescuable exception" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    vm.setRelaxed();

    // Top-level `self` is `main`, and CRuby names an object that has a singleton by
    // itself rather than by its class — so not "an instance of Object".
    try testing.expectEqualStrings("NameError: undefined local variable or method 'nope' for main", try rescuedMessage(vm,
        \\begin
        \\  nope
        \\rescue Exception => e
        \\  "#{e.class}: #{e.message}"
        \\end
    ));

    try testing.expectEqualStrings("undefined method 'nope' for an instance of Integer", try rescuedMessage(vm,
        \\begin
        \\  5.nope
        \\rescue NoMethodError => e
        \\  e.message
        \\end
    ));

    // A class and a module are named by what they are, not by their own class, which is
    // `Class` and `Module` for every one of them and so says nothing.
    try testing.expectEqualStrings("undefined method 'nope' for class Integer", try rescuedMessage(vm,
        \\begin
        \\  Integer.nope
        \\rescue NoMethodError => e
        \\  e.message
        \\end
    ));

    try testing.expectEqualStrings("undefined method 'nope' for module Named", try rescuedMessage(vm,
        \\module Named
        \\end
        \\begin
        \\  Named.nope
        \\rescue NoMethodError => e
        \\  e.message
        \\end
    ));

    try testing.expectEqualStrings("uninitialized constant Missing", try rescuedMessage(vm,
        \\begin
        \\  Missing
        \\rescue NameError => e
        \\  e.message
        \\end
    ));

    // NoMethodError is a NameError, so the wider clause claims it too.
    try testing.expectEqualStrings("undefined method 'gone' for main", try rescuedMessage(vm,
        \\begin
        \\  gone()
        \\rescue NameError => e
        \\  e.message
        \\end
    ));

    try testing.expectEqualStrings("wrong number of arguments (given 2, expected 1)", try rescuedMessage(vm,
        \\def one(a)
        \\  a
        \\end
        \\begin
        \\  one(1, 2)
        \\rescue ArgumentError => e
        \\  e.message
        \\end
    ));

    try testing.expectEqualStrings("no block given (yield)", try rescuedMessage(vm,
        \\def needs_block
        \\  yield
        \\end
        \\begin
        \\  needs_block
        \\rescue LocalJumpError => e
        \\  e.message
        \\end
    ));

    // Via a local: the compiler cannot pass a literal `true` as an argument yet.
    try testing.expectEqualStrings("true can't be coerced into Integer", try rescuedMessage(vm,
        \\begin
        \\  x = true
        \\  1 + x
        \\rescue TypeError => e
        \\  e.message
        \\end
    ));

    try testing.expectEqualStrings("allocator undefined for Integer", try rescuedMessage(vm,
        \\begin
        \\  Integer.new
        \\rescue TypeError => e
        \\  e.message
        \\end
    ));
}

test "a class or module definition that cannot stand raises TypeError" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Raised from `defineClassISeq`, which the dispatch loop calls directly rather than
    // through a native — so this is the path that only reaches a pad because the loop
    // hands its own errors to the catch tables.
    try testing.expectEqualStrings(
        "superclass must be an instance of Class (given an instance of Integer)",
        try rescuedMessage(vm,
            \\begin
            \\  class Bad < 5
            \\  end
            \\rescue TypeError => e
            \\  e.message
            \\end
        ),
    );

    try testing.expectEqualStrings("Taken is not a class\n-e:1: previous definition of Taken was here", try rescuedMessage(vm,
        \\Taken = 5
        \\begin
        \\  class Taken
        \\  end
        \\rescue TypeError => e
        \\  e.message
        \\end
    ));

    try testing.expectEqualStrings("Held is not a module\n-e:1: previous definition of Held was here", try rescuedMessage(vm,
        \\Held = 5
        \\begin
        \\  module Held
        \\  end
        \\rescue TypeError => e
        \\  e.message
        \\end
    ));

    try testing.expectEqualStrings("wrong argument type Integer (expected Module)", try rescuedMessage(vm,
        \\begin
        \\  class Includer
        \\    include 5
        \\  end
        \\rescue TypeError => e
        \\  e.message
        \\end
    ));
}

test "running out of value stack raises SystemStackError, which a bare rescue misses" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqualStrings("stack level too deep", try rescuedMessage(vm,
        \\def deep
        \\  deep
        \\end
        \\begin
        \\  deep
        \\rescue SystemStackError => e
        \\  e.message
        \\end
    ));

    // Under `Exception`, not `StandardError`, so a clause naming `StandardError` does
    // not claim it and it keeps going.
    _ = try vm.expectRaises(mem, vm.eSystemStackError(),
        \\def deeper
        \\  deeper
        \\end
        \\begin
        \\  deeper
        \\rescue StandardError => e
        \\  e.message
        \\end
    );
}

test "dispatch calls a Ruby-defined (iseq) method via reentrancy" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.evalString(mem,
        \\class Foo
        \\  def bar
        \\    42
        \\  end
        \\end
    );

    const id_bar = try vm.intern("bar");
    const scope = vm.scope();
    defer scope.release();
    const foo = scope.holdRef(try vm.evalString(mem, "Foo.new"));
    const result = try vm.funcall(foo.get(), id_bar, &.{});
    try testing.expectEqual(42, result.toInt());
}

test "callRuby dispatches to a Ruby-defined method by name" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.evalString(mem,
        \\class Key
        \\  def hash
        \\    100
        \\  end
        \\end
    );

    const scope = vm.scope();
    defer scope.release();
    const key = scope.holdRef(try vm.evalString(mem, "Key.new"));
    const result = try vm.funcall(key.get(), try vm.intern("hash"), &.{});
    try testing.expectEqual(100, result.toInt());
}

test "reentrancy: iseq method called from native can call native methods and use locals" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.evalString(mem,
        \\class Calculator
        \\  def compute(n)
        \\    x = n * 2
        \\    x + 30
        \\  end
        \\end
    );

    const id_compute = try vm.intern("compute");
    const scope = vm.scope();
    defer scope.release();
    const calc = scope.holdRef(try vm.evalString(mem, "Calculator.new"));
    const result = try vm.funcall(calc.get(), id_compute, &.{Value.fromInt(6)});
    try testing.expectEqual(42, result.toInt());
}

test "reentrancy: ensure runs its cleanup and re-raises the body's exception to the caller" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.evalString(mem,
        \\class Raiser
        \\  def boom
        \\    raise "from iseq"
        \\  end
        \\end
    );

    const scope = vm.scope();
    defer scope.release();
    const raiser = scope.holdRef(try vm.evalString(mem, "Raiser.new"));

    const E = struct {
        fn body(rt: *Runtime, recv: Value) RtError!Value {
            return rt.dispatch(try rt.intern("boom"), recv, &.{});
        }
    };

    const ex = try vm.expectEnsure(E.body, raiser.get(), vm.eRuntimeError());
    try testing.expectEqualStrings("from iseq", ex.getMessage().?.slice());
}

/// The native half of the argument-clobber test below. Calls `churn` on its first
/// argument — Ruby code, so `run` writes the register file that the `.native` arm
/// carved this very `args` slice out of — then reports whether its own arguments
/// came back intact.
fn reentryArgProbe(rt: *Runtime, _: Value, args: []const Value) RtError!Value {
    const before_a = args[0];
    const before_b = args[1];
    _ = try rt.callRuby(before_a, "churn", &.{});
    const kept = args[0].raw() == before_a.raw() and args[1].raw() == before_b.raw();
    return Value.fromBool(kept);
}

test "re-entry leaves the calling native method's arguments alone" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Enough locals that the callee is sure to want the low registers `args`
    // occupies — a callee needing none of them would pass by luck.
    _ = try vm.evalString(mem,
        \\class Churn
        \\  def churn
        \\    a = 1
        \\    b = 2
        \\    c = a + b
        \\    c + 4
        \\  end
        \\end
    );

    const scope = vm.scope();
    defer scope.release();
    const cls = scope.holdRef(try vm.evalString(mem, "Churn"));
    try vm.defineMethod(cls.get(), "probe", reentryArgProbe);

    // A heap receiver in `args[0]`: a fixnum would survive a stale read, a
    // forwarded pointer would not.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "Churn.new.probe(Churn.new, 99)"));
}

/// Native half of the depth test: calls straight back into Ruby, so each level
/// costs Zig frames the value stack never sees.
fn reentryRecurse(rt: *Runtime, _: Value, x: Value) RtError!Value {
    return rt.callRuby(x, "go", &.{x});
}

test "re-entry past the depth limit raises SystemStackError instead of exhausting the C stack" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.evalString(mem,
        \\class Deep
        \\  def go(x)
        \\    hop(x)
        \\  end
        \\end
    );

    const scope = vm.scope();
    defer scope.release();
    const cls = scope.holdRef(try vm.evalString(mem, "Deep"));
    try vm.defineMethod(cls.get(), "hop", reentryRecurse);

    // Ruby -> native -> Ruby, unbounded. Without the depth limit this segfaults
    // around 900 levels; `stack_size` would have allowed some 8000, so the value
    // stack never gets the chance to report it.
    try testing.expectEqualStrings("stack level too deep", try rescuedMessage(vm,
        \\d = Deep.new
        \\begin
        \\  d.go(d)
        \\rescue SystemStackError => e
        \\  e.message
        \\end
    ));

    try testing.expectEqual(Value.fromInt(3), try vm.evalString(mem, "1 + 2"));
}

test "a native method receives its spilled arguments intact" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `send` is a native method that forwards its trailing arguments. Calling it with
    // enough of them to spill past the register window (`:seven` + 7 here, one past the
    // receiver + 7 the window holds) used to clobber the last forwarded argument: native
    // dispatch read the args straight out of the registers and ignored the spill, so the
    // 7th came back as the 6th. Every element has to arrive intact.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\class C
        \\  def seven(a, b, c, d, e, f, g)
        \\    [a, b, c, d, e, f, g]
        \\  end
        \\end
        \\r = C.new.send(:seven, 1, 2, 3, 4, 5, 6, 7)
        \\r[0] == 1 && r[1] == 2 && r[2] == 3 && r[3] == 4 && r[4] == 5 && r[5] == 6 && r[6] == 7
    ));
}

test "a method call wider than the register window spills arguments to the stack" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `max_args` is 8 (receiver + 7), so eight parameters is one past the window:
    // `h` arrives on the stack. Ten is three past it. Distinct values catch a
    // mis-indexed reload — each answer only comes out right if every argument lands
    // in the parameter it was passed for.
    try testing.expectEqual(Value.fromInt(36), try vm.evalString(mem,
        \\class Wide
        \\  def eight(a, b, c, d, e, f, g, h)
        \\    a + b + c + d + e + f + g + h
        \\  end
        \\end
        \\Wide.new.eight(1, 2, 3, 4, 5, 6, 7, 8)
    ));

    // Ten parameters — three overflow — and not in sorted order, so a slot read off
    // by one would still be caught.
    try testing.expectEqual(Value.fromInt(1000), try vm.evalString(mem,
        \\class Wider
        \\  def ten(a, b, c, d, e, f, g, h, i, j)
        \\    a + b + c + d + e + f + g + h + i + j
        \\  end
        \\end
        \\Wider.new.ten(1, 2, 4, 8, 16, 32, 64, 128, 256, 489)
    ));

    // An overflow parameter that *escapes* to the env. The param is rematerialized,
    // not prologue-materialized, so these check it still reaches the env: `seedEnv`/
    // `spillLocals` read the `getparam` (the backend loads it from its incoming slot
    // there) and store it to the env for the exception edge / the block to read back.

    // Read in a rescue *handler*: the handler is on the exception edge, so `h` comes
    // from the env, not the SSA value.
    try testing.expectEqual(Value.fromInt(8), try vm.evalString(mem,
        \\class Rescued
        \\  def eight(a, b, c, d, e, f, g, h)
        \\    begin
        \\      raise "boom"
        \\    rescue
        \\      h
        \\    end
        \\  end
        \\end
        \\Rescued.new.eight(1, 2, 3, 4, 5, 6, 7, 8)
    ));

    // Control: same block capture but a *register* param, to isolate whether the
    // overflow param is what breaks.
    try testing.expectEqual(Value.fromInt(6), try vm.evalString(mem,
        \\class Ctrl
        \\  def two(a, b)
        \\    r = 0
        \\    3.times do |i|
        \\      r = r + b
        \\    end
        \\    r
        \\  end
        \\end
        \\Ctrl.new.two(1, 2)
    ));

    // Captured by a block: the block reads `h` at depth 1 through the env chain, so
    // `spillLocals` must have written the overflow param's value there.
    try testing.expectEqual(Value.fromInt(24), try vm.evalString(mem,
        \\class Captured
        \\  def eight(a, b, c, d, e, f, g, h)
        \\    r = 0
        \\    3.times do |i|
        \\      r = r + h
        \\    end
        \\    r
        \\  end
        \\end
        \\Captured.new.eight(1, 2, 3, 4, 5, 6, 7, 8)
    ));

    // Heap-object arguments through the overflow slots, with `String#+` allocating
    // mid-call while they are live on the stack — so the spilled region has to be a
    // GC root, not just scratch.
    const scope = vm.scope();
    defer scope.release();
    const joined = scope.holdRef(try vm.evalString(mem,
        \\class Joiner
        \\  def eight(a, b, c, d, e, f, g, h)
        \\    a + b + c + d + e + f + g + h
        \\  end
        \\end
        \\Joiner.new.eight("1", "2", "3", "4", "5", "6", "7", "8")
    ));
    try testing.expectEqualStrings("12345678", joined.get().cast(RString).slice());
}

// --- `Hash` keys, from Ruby source ---

test "Hash: strings with the same bytes are one key" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The bug that motivated all of this: `a` and `b` are two objects, so an
    // identity-keyed table filed them separately.
    try testing.expectEqual(Value.fromInt(1), try vm.evalString(mem,
        \\h = Hash.new
        \\a = "abc"
        \\b = "abc"
        \\h[a] = 1
        \\h[b]
    ));

    try testing.expectEqual(Value.fromInt(1), try vm.evalString(mem,
        \\h = Hash.new
        \\h["abc"] = 1
        \\h["abc"] = 2
        \\h.size
    ));
}

test "Hash: a Ruby class's own hash and eql? decide what one key is" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.evalString(mem,
        \\class Same
        \\  def hash
        \\    7
        \\  end
        \\  def eql?(other)
        \\    true
        \\  end
        \\end
        \\class Colliding
        \\  def hash
        \\    7
        \\  end
        \\end
    );

    // Two instances agree on both hooks, so they are one key and the second store
    // rebinds the first entry.
    try testing.expectEqual(Value.fromInt(1), try vm.evalString(mem,
        \\h = Hash.new
        \\h[Same.new] = 1
        \\h[Same.new] = 2
        \\h.size
    ));
    try testing.expectEqual(Value.fromInt(2), try vm.evalString(mem,
        \\h = Hash.new
        \\h[Same.new] = 1
        \\h[Same.new] = 2
        \\h[Same.new]
    ));

    // Same bin, no `eql?` override: `Kernel#eql?` is identity, so these are two keys
    // sharing a probe chain — the collision path, and the reason `Kernel#eql?` has to
    // exist at all.
    try testing.expectEqual(Value.fromInt(2), try vm.evalString(mem,
        \\h = Hash.new
        \\h[Colliding.new] = 1
        \\h[Colliding.new] = 2
        \\h.size
    ));
    try testing.expectEqual(Value.fromInt(1), try vm.evalString(mem,
        \\h = Hash.new
        \\k = Colliding.new
        \\h[k] = 1
        \\h[Colliding.new] = 2
        \\h[k]
    ));
}

test "Hash: String's hash shortcut goes on the layout and eql? on the exact class" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A `String` subclass's `hash` override is ignored — hashing goes on the layout, so
    // `Loud.new("abc")` still lands in the plain string's bin and hits. Its `eql?`
    // override *is* honored — comparison goes on the exact class — so `Picky.new("abc")`
    // misses even in that same bin. CRuby's asymmetry.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\class Loud < String
        \\  def hash
        \\    999
        \\  end
        \\end
        \\class Picky < String
        \\  def eql?(other)
        \\    false
        \\  end
        \\end
        \\h = {}
        \\h["abc"] = 1
        \\h[Loud.new("abc")] == 1 && h[Picky.new("abc")].nil?
    ));
}

test "Hash: a hash method may return a bignum" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\class Wide
        \\  attr_reader :n
        \\  def initialize(n) = @n = n
        \\  def hash = (2**64 + n)
        \\  def eql?(other) = n == other.n
        \\end
        \\h = { Wide.new(1) => :a }
        \\h[Wide.new(1)] == :a && h[Wide.new(2)].nil? && [Wide.new(3), Wide.new(3)].uniq.size == 1
    ));
}

test "Hash: a raising or non-Integer hash surfaces as an exception at the call site" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.evalString(mem,
        \\class Boom
        \\  def hash
        \\    raise ArgumentError, "boom"
        \\  end
        \\end
        \\class Wrong
        \\  def hash
        \\    "nope"
        \\  end
        \\end
    );

    try testing.expectEqualStrings("boom", try rescuedMessage(vm,
        \\h = Hash.new
        \\begin
        \\  h[Boom.new] = 1
        \\rescue ArgumentError => e
        \\  e.message
        \\end
    ));

    try testing.expectEqualStrings("hash must return an Integer, got String", try rescuedMessage(vm,
        \\h = Hash.new
        \\begin
        \\  h[Wrong.new] = 1
        \\rescue TypeError => e
        \\  e.message
        \\end
    ));
}

test "Hash: an eql? that stores into the same hash restarts the probe" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `Anchor` and `Meddler` share bin 7, so looking up a `Meddler` compares against
    // the anchor's entry. That compare fills `H` past a rebuild — the table is replaced
    // and every bin index the walk was holding stops meaning anything.
    //
    // `eql?` answers false the first time and true after, so the anchor's entry is a
    // *hit* on the restarted walk. Resuming the old walk instead would step off the
    // anchor's bin into the rebuilt table and find nothing.
    _ = try vm.evalString(mem,
        \\H = Hash.new
        \\CALLS = Hash.new(0)
        \\class Anchor
        \\  def hash
        \\    7
        \\  end
        \\end
        \\class Meddler
        \\  def hash
        \\    7
        \\  end
        \\  def eql?(other)
        \\    n = CALLS[:n]
        \\    CALLS[:n] = n + 1
        \\    if n == 0
        \\      i = 0
        \\      while i < 40
        \\        H[i] = i
        \\        i = i + 1
        \\      end
        \\      false
        \\    else
        \\      true
        \\    end
        \\  end
        \\end
        \\H[Anchor.new] = 1
    );

    try testing.expectEqual(Value.fromInt(1), try vm.evalString(mem, "H[Meddler.new]"));

    // The compare ran twice: once before the rebuild, once on the restarted walk.
    try testing.expectEqual(Value.fromInt(2), try vm.evalString(mem, "CALLS[:n]"));

    // The anchor's entry and everything `eql?` inserted came through the rebuild.
    try testing.expectEqual(Value.fromInt(41), try vm.evalString(mem, "H.size"));
    try testing.expectEqual(Value.fromInt(39), try vm.evalString(mem, "H[39]"));
}

test "coerce_to :str converts implicitly, the way CRuby's String arguments do" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    vm.setRelaxed();

    const v = try vm.evalString(mem,
        \\def t
        \\  yield
        \\rescue => e
        \\  [e.class, e.message]
        \\end
        \\s = Object.new
        \\def s.to_str = "-"
        \\bad = Object.new
        \\def bad.to_str = 5
        \\path = Object.new
        \\def path.to_path = "pp"
        \\[[1, 2].join(s), [1, 2].join(nil), [1, 2].join(","), t { [1, 2].join(1) }, t { [1, 2].join(bad) }, t { [1].join(:x) },
        \\ "abc-".chomp(s), "abc".chomp(nil), t { "abc".chomp(1) }, t { "abc".chomp(bad) }, t { "abc".chomp(true) },
        \\ File.join("a", path), File.join("a", s), t { File.join("a", nil) }, t { File.join("a", 1) }, t { File.join("a", bad) },
        \\ t { Array.new(nil) }, t { Array.new("x") }].inspect
    );
    try testing.expectEqualStrings(
        \\["1-2", "12", "1,2", [TypeError, "no implicit conversion of Integer into String"], [TypeError, "can't convert Object into String (Object#to_str gives Integer)"], [TypeError, "no implicit conversion of Symbol into String"], "abc", "abc", [TypeError, "no implicit conversion of Integer into String"], [TypeError, "can't convert Object into String (Object#to_str gives Integer)"], [TypeError, "no implicit conversion of true into String"], "a/pp", "a/-", [TypeError, "no implicit conversion of nil into String"], [TypeError, "no implicit conversion of Integer into String"], [TypeError, "can't convert Object into String (Object#to_str gives Integer)"], [TypeError, "no implicit conversion of nil into Integer"], [TypeError, "no implicit conversion of String into Integer"]]
    , v.cast(RString).slice());
}

test "STDIN, STDOUT and STDERR are the objects the matching globals start as" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\STDIN.equal?($stdin) && STDOUT.equal?($stdout) && STDERR.equal?($stderr) && STDIN.is_a?(IO)
    ));
}

test "Warning.warn and warn route through Warning.warn and can be intercepted" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\$w = []
        \\def Warning.warn msg, category: nil
        \\  $w << msg
        \\end
        \\warn "first", "second"
        \\$w == ["first\nsecond\n"]
    ));

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\$w.clear
        \\$VERBOSE = nil
        \\warn "silent"
        \\$w.empty?
    ));
}

test "RBS annotation warnings route through Warning.warn" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\$w = []
        \\def Warning.warn msg, category: nil
        \\  $w << msg
        \\end
        \\code = "class WarnTest\n#: (Integer, Integer) -> void\ndef f x; end\nend"
        \\eval code
        \\$w.size == 1 && $w[0].start_with?("(eval at ") && $w[0].include?("the method type has 2 required positionals and the method 1")
    ));
}

test "RBS annotations aren't checked when ZRUBY_RELAXED is set" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    vm.setRelaxed();

    const v = try vm.evalString(mem,
        \\class Unchecked
        \\  #: Integer
        \\  attr_accessor :n
        \\
        \\  #: (Integer) -> String
        \\  #: (String) -> Integer
        \\  def f x
        \\    @n = x
        \\  end
        \\end
        \\u = Unchecked.new
        \\u.n = "s"
        \\u.instance_variable_set(:@n, 1.5)
        \\u.f(:sym).inspect
    );
    try testing.expectEqualStrings(":sym", v.cast(RString).slice());
}

test "RBS annotations don't warn or clash when ZRUBY_RELAXED is set" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    vm.setRelaxed();

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\$w = []
        \\def Warning.warn msg, category: nil
        \\  $w << msg
        \\end
        \\eval "class RelaxedAttrs\n#: Array[{ () -> void }]\nattr_reader :callbacks\nend"
        \\eval "h = Hash.new { |hash, k| hash[k] = [] } #: Hash[Integer, Array[untyped]]"
        \\eval "class RelaxedClash\n#: Integer\nattr_reader :n\n#: String\nattr_writer :n\nend"
        \\$w.empty?
    ));
}

test "a bare builtin type means the builtin, and a shadowing constant is fatal" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\class Qualified
        \\  class Integer; end
        \\  #: (::Integer) -> ::Integer
        \\  def top(x) = x
        \\  #: (Qualified::Integer) -> nil
        \\  def nested(x) = nil
        \\end
        \\q = Qualified.new
        \\[q.top(1), q.nested(Qualified::Integer.new)].inspect
    );
    try testing.expectEqualStrings("[1, nil]", v.cast(RString).slice());

    const cases = [_][]const u8{
        \\class ShadowedParam
        \\  class Integer; end
        \\  #: (Integer) -> nil
        \\  def f(x) = nil
        \\end
        ,
        \\class ShadowedIvar
        \\  #: String
        \\  attr_reader :s
        \\  class String; end
        \\end
        ,
    };
    for (cases) |body| {
        var buf: [512]u8 = undefined;
        const src = try std.fmt.bufPrint(&buf,
            \\$state = []
            \\begin
            \\{s}
            \\rescue Exception
            \\  $state << :rescued
            \\ensure
            \\  $state << :ensured
            \\end
        , .{body});
        try testing.expectError(error.RubyException, vm.evalString(mem, src));
        const state = try vm.evalString(mem, "$state.inspect");
        try testing.expectEqualStrings("[:ensured]", state.cast(RString).slice());
    }
    const defined = try vm.evalString(mem, "ShadowedParam.method_defined?(:f).inspect");
    try testing.expectEqualStrings("false", defined.cast(RString).slice());
}

test "Time is an instant: now, at, arithmetic and comparison" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\def t
        \\  yield
        \\rescue => e
        \\  [e.class, e.message]
        \\end
        \\a = Time.now
        \\b = Time.now
        \\x = Time.at(1_000_000_000)
        \\y = Time.at(1.5)
        \\[(b - a).is_a?(Float), a <= b, a.to_i > 1_700_000_000,
        \\ x.to_i, x.to_f, y.to_i, y.nsec, y.usec, (x + 1.5).to_f, (x - 10).to_i, x - Time.at(999_999_990), Time.at(x).to_i,
        \\ x == Time.at(1_000_000_000), x.eql?(Time.at(1_000_000_000)), x.hash == Time.at(1_000_000_000).hash, x <=> 1, x == 1,
        \\ t { x + x }, t { Time.at("1") }].inspect
    );
    try testing.expectEqualStrings(
        \\[true, true, true, 1000000000, 1000000000.0, 1, 500000000, 500000, 1000000001.5, 999999990, 10.0, 1000000000, true, true, true, nil, false, [TypeError, "time + time?"], [TypeError, "can't convert String into an exact number"]]
    , v.cast(RString).slice());
}

test "$! is the exception being handled, wherever it is read from" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Inside a handler, from a method it calls, in an `ensure` an exception is passing
    // through, the inner one of two nested handlers, and nothing outside one.
    const v = try vm.evalString(mem,
        \\def current = $!
        \\seen = []
        \\begin
        \\  raise "outer"
        \\rescue
        \\  seen << $!.message << current.message
        \\  begin
        \\    raise "inner"
        \\  rescue
        \\    seen << current.message
        \\  end
        \\  seen << current.message
        \\end
        \\begin
        \\  begin
        \\    raise "passing"
        \\  ensure
        \\    seen << current.message
        \\  end
        \\rescue
        \\end
        \\class NotAClass
        \\  def ===(o) = true
        \\end
        \\checked = begin
        \\  begin
        \\    raise "x"
        \\  rescue NotAClass.new
        \\  end
        \\rescue TypeError => e
        \\  e.message
        \\end
        \\[seen, $!, RuntimeError.new("boom").inspect, checked].inspect
    );
    try testing.expectEqualStrings(
        "[[\"outer\", \"outer\", \"inner\", \"outer\", \"passing\"], nil, \"#<RuntimeError: boom>\", \"class or module required for rescue clause\"]",
        v.cast(RString).slice(),
    );
}

test "tap yields the receiver and returns it, immediates included" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\seen = []
        \\r = :ok
        \\:ng.tap { |(r)| }
        \\[true.tap { |x| seen << x }, nil.tap { |x| seen << x }, [1].tap { |a| a << 2 },
        \\ false.tap { break :broke }, r, seen].inspect
    );
    try testing.expectEqualStrings("[true, nil, [1, 2], :broke, :ok, [true, nil]]", v.cast(RString).slice());
}

test "loop runs until a break, a return, or a StopIteration" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\def early = loop { return :returned }
        \\i = 0
        \\broke = loop { i += 1; break i * 10 if i == 3 }
        \\stopped = loop { raise StopIteration }
        \\[broke, early, stopped, StopIteration.superclass].inspect
    );
    try testing.expectEqualStrings("[30, :returned, nil, IndexError]", v.cast(RString).slice());
}

fn expectEvalString(expected: []const u8, code: []const u8) !void {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    const v = try vm.evalString(mem, code);
    try testing.expectEqualStrings(expected, v.cast(RString).slice());
}

test "a define_method body yields to the block it closed over; &b gets the one passed" {
    try expectEvalString(
        \\[[false, false, false, false, true, true], [true, :creator], [true, :creator], [false, 7], 1, 5, 10]
    ,
        \\class C
        \\  define_method(:foo) { block_given? }
        \\  define_method(:amp) { |&b| [block_given?, b&.call] }
        \\  define_method(:brk) { |&b| b.call; :after }
        \\end
        \\class D
        \\  def foo = D.module_eval { define_method(:m1) { block_given? } }
        \\  def bar = D.module_eval { define_method(:m2) { block_given? } }
        \\  def mk = D.define_method(:y) { [block_given?, (yield if block_given?)] }
        \\end
        \\D.new.foo
        \\D.new.bar {}
        \\D.new.mk { :creator }
        \\each2 = Class.new { define_method(:each2) { |&b| [1, 2].each { |x| b.call(x) } } }.new
        \\[
        \\  [C.new.foo, C.new.foo {}, D.new.m1, D.new.m1 {}, D.new.m2, D.new.m2 {}],
        \\  D.new.y, D.new.y { :passed }, C.new.amp { 7 },
        \\  proc { |&b| b.call }.call { 1 },
        \\  C.new.brk { break 5 },
        \\  each2.each2 { |x| break x * 10 },
        \\].inspect
    );
}

test "block and define_method support rest and keyword parameters" {
    try expectEvalString(
        \\[[[], {}], [[1, 2], {}], [[], {a: 1}], [[1, 2], {a: 1}], [[], {}], [[1, 2], {a: 1}], [[1, 2], {a: 1}]]
    ,
        \\class KwBlockTest
        \\  define_method(:m) { |*messages, **kw| [messages, kw] }
        \\end
        \\c = KwBlockTest.new
        \\pr = proc { |*messages, **kw| [messages, kw] }
        \\def yield_kw; yield 1, 2, a: 1; end
        \\[
        \\  c.m,
        \\  c.m(1, 2),
        \\  c.m(a: 1),
        \\  c.m(1, 2, a: 1),
        \\  pr.call,
        \\  pr.call(1, 2, a: 1),
        \\  yield_kw { |*messages, **kw| [messages, kw] },
        \\].inspect
    );
}

test "Proc#parameters reports a proc's positionals as optional unless asked as a lambda" {
    try expectEvalString(
        \\[[[:opt, :x], [:opt, :y]], [[:req, :x], [:req, :y]], [[:req, :x], [:req, :y]], [[:opt, :x]], [[:req, :a], [:rest, :r], [:keyreq, :k], [:keyrest, :kw], [:block, :b]], []]
    ,
        \\[
        \\  proc { |x, y| }.parameters,
        \\  lambda { |x, y| }.parameters,
        \\  proc { |x, y| }.parameters(lambda: true),
        \\  lambda { |x| }.parameters(lambda: false),
        \\  ->(a, *r, k:, **kw, &b) {}.parameters,
        \\  proc { }.parameters,
        \\].inspect
    );
}

test "a block binds optional keywords, defaulting the ones not passed" {
    try expectEvalString(
        \\[[1, 1], [1, 2], [1, 2, 3], [1, 0], "unknown keyword: :z", "wrong number of arguments (given 2, expected 1)", [13, 17], [1, 2]]
    ,
        \\def pass(*a, **k) = yield(*a, **k)
        \\l = lambda { |x, k: 1| [x, k] }
        \\errors = [-> { l.call(1, z: 2) }, -> { l.call(1, 2) }].map do |f|
        \\  begin
        \\    f.call
        \\  rescue ArgumentError => e
        \\    e.message
        \\  end
        \\end
        \\[
        \\  l.call(1),
        \\  l.call(1, k: 2),
        \\  pass(1, 2) { |a, b, k: (a + b)| [a, b, k] },
        \\  pass(j: 0) { |k: 1, j: (k + 1)| [k, j] },
        \\  *errors,
        \\  [[1, 2], [3, 4]].map { |a, b, k: 10| a + b + k },
        \\  [proc { |a, k: 1| }.arity, lambda { |a, k:| }.arity],
        \\].inspect
    );
}

test "a block binds optional positionals, defaulting the ones not passed" {
    try expectEvalString(
        \\[[1, 2, 4], [1, 5, 6], [1, 5, 2], [1, 2, [3], 4], [1, 5, [], 2], "wrong number of arguments (given 0, expected 1..3)", "wrong number of arguments (given 4, expected 1..3)", [-2, 1], [[:req, :a], [:opt, :b], [:opt, :c]], [1, 2, []]]
    ,
        \\l = lambda { |a, b = (a + 1), c = (b * 2)| [a, b, c] }
        \\errors = [-> { l.call }, -> { l.call(1, 2, 3, 4) }].map do |f|
        \\  begin
        \\    f.call
        \\  rescue ArgumentError => e
        \\    e.message
        \\  end
        \\end
        \\class Opt
        \\  define_method(:dm) { |a, b = 2, *r| [a, b, r] }
        \\end
        \\[
        \\  l.call(1),
        \\  l.call(1, 5, 6),
        \\  lambda { |a, b = 5, c| [a, b, c] }.call(1, 2),
        \\  lambda { |a, b = 5, *r, z| [a, b, r, z] }.call(1, 2, 3, 4),
        \\  lambda { |a, b = 5, *r, z| [a, b, r, z] }.call(1, 2),
        \\  *errors,
        \\  [l.arity, proc { |a, b = 1| }.arity],
        \\  l.parameters,
        \\  Opt.new.dm(1),
        \\].inspect
    );
}

test "a proc with optional positionals spreads one Array, pads with nil, and drops extras" {
    try expectEvalString(
        \\[[nil, 10], [1, 2], [1, 2], [1, 10], [nil, 5, nil], [1, 5, 2], [1, 2, [3]], [1, 5, [], nil], [[1, 2], [3, 9]], [1, 2], [1, 2]]
    ,
        \\x = 10
        \\pr = proc { |a, b = x| [a, b] }
        \\[
        \\  pr.call,
        \\  pr.call(1, 2, 3),
        \\  pr.call([1, 2, 3]),
        \\  pr.call([1]),
        \\  proc { |a, b = 5, c| [a, b, c] }.call,
        \\  proc { |a, b = 5, c| [a, b, c] }.call([1, 2]),
        \\  proc { |a, b = 5, *r| [a, b, r] }.call([1, 2, 3]),
        \\  proc { |a, b = 5, *r, z| [a, b, r, z] }.call(1),
        \\  [[1, 2], [3]].map { |a, b = 9| [a, b] },
        \\  Thread.new(1) { |a, b = 2| [a, b] }.value,
        \\  Fiber.new { |a, b = 2| [a, b] }.resume(1),
        \\].inspect
    );
}

test "a proc with keywords spreads one Array, pads with nil, and drops extras" {
    try expectEvalString(
        \\[[[1, 2], 1], [1, 2, 1], [[1, 2], nil, 2], [1, 4], [nil, 7], [1, [2], 1], [1, nil, [], 1, {z: 2}], [1, [], nil, 9]]
    ,
        \\[
        \\  proc { |a, k: 1| [a, k] }.call([1, 2]),
        \\  proc { |a, b, k: 1| [a, b, k] }.call([1, 2]),
        \\  proc { |a, b, k: 1| [a, b, k] }.call([1, 2], k: 2),
        \\  proc { |a, k: 1| [a, k] }.call(1, 2, 3, k: 4),
        \\  proc { |a, k: 1| [a, k] }.call(k: 7),
        \\  proc { |a, *r, k: 1| [a, r, k] }.call([1, 2]),
        \\  proc { |a, b, *r, k: 1, **kw| [a, b, r, k, kw] }.call(1, z: 2),
        \\  proc { |a, *r, z, k: 1| [a, r, z, k] }.call(1, k: 9),
        \\].inspect
    );
}

test "parameters names each parameter in declaration order and leaves hidden ones unnamed" {
    try expectEvalString(
        \\[[[:opt], [:opt, :c]], [[:opt, :a]], 1, [[:rest, :*], [:keyrest, :**], [:block, :&]], [[:req, :a], [:rest, :*], [:req, :b], [:keyreq, :z], [:key, :k]], [[:req], [:req, :c]], [[:opt, :_], [:opt, :_]], 1]
    ,
        \\def anon(*, **, &) = nil
        \\def mixed(a, *, b, z:, k: 1) = nil
        \\def apart((a, b), c) = nil
        \\[
        \\  proc { |(a, b), c| }.parameters,
        \\  proc { |a,| }.parameters,
        \\  proc { |a,| }.arity,
        \\  method(:anon).parameters,
        \\  method(:mixed).parameters,
        \\  method(:apart).parameters,
        \\  proc { |_, _| }.parameters,
        \\  proc { |_, _| _ }.call(1, 2),
        \\].inspect
    );
}

test "Method#call and Method#to_proc pass keywords and a block on to the method" {
    try expectEvalString(
        \\[[1, 2, [3], 4, 5], [1, 1, [], 2, nil], [1, 2, [], 9, nil], true, -2, [[:req, :a], [:opt, :b], [:rest, :r], [:key, :k], [:block, :blk]], [[[1, 2], 1, [], 2, nil]]]
    ,
        \\def m(a, b = 1, *r, k: 2, &blk) = [a, b, r, k, blk&.call]
        \\meth = method(:m)
        \\pr = meth.to_proc
        \\[
        \\  meth.call(1, 2, 3, k: 4) { 5 },
        \\  meth[1],
        \\  pr.call(1, 2, k: 9),
        \\  pr.lambda?,
        \\  pr.arity,
        \\  pr.parameters,
        \\  [[1, 2]].map(&meth),
        \\].inspect
    );
}

test "Proc#to_proc returns the receiver" {
    try expectEvalString(
        \\[true, true, [2]]
    ,
        \\pr = proc { |x| x + 1 }
        \\l = lambda { |x| x }
        \\[pr.to_proc.equal?(pr), l.to_proc.equal?(l), [1].map(&pr)].inspect
    );
}

test "a Symbol's proc reports one required parameter and a rest, both unnamed" {
    try expectEvalString(
        \\[[[:req], [:rest]], -2, true]
    ,
        \\pr = :upcase.to_proc
        \\[pr.parameters, pr.arity, pr.lambda?].inspect
    );
}

test "Proc#curry checks an explicit arity against a lambda's optional parameters" {
    try expectEvalString(
        \\[[1, 2], [1, 2], "wrong number of arguments (given 0, expected 1..2)", "wrong number of arguments (given 3, expected 1..2)", "wrong number of arguments (given 0, expected 1+)"]
    ,
        \\def two(a, b = 2) = [a, b]
        \\def many(a, *r) = [a, r]
        \\pr = method(:two).to_proc
        \\errors = [[pr, 0], [pr, 3], [method(:many).to_proc, 0]].map do |l, n|
        \\  begin
        \\    l.curry(n)
        \\  rescue ArgumentError => e
        \\    e.message
        \\  end
        \\end
        \\[pr.curry[1], pr.curry(2)[1][2], *errors].inspect
    );
}

test "Proc#curry returns lambdas that collect arguments until the arity is met" {
    try expectEvalString(
        \\[6, 6, 6, true, [1, 2], [1, [2, 3]], false, "wrong number of arguments (given 2, expected 3)", "wrong number of arguments (given 0, expected 1+)"]
    ,
        \\add = lambda { |x, y, z| x + y + z }
        \\rest = lambda { |x, *r| [x, r] }
        \\with_block = lambda { |x, y, &b| b }
        \\errors = [[add, 2], [rest, 0]].map do |l, n|
        \\  begin
        \\    l.curry(n)
        \\  rescue ArgumentError => e
        \\    e.message
        \\  end
        \\end
        \\[
        \\  add.curry[1][2][3],
        \\  add.curry[1, 2][3],
        \\  add.curry[1, 2, 3],
        \\  add.curry[1].lambda?,
        \\  proc { |x, y| [x, y] }.curry[1][2],
        \\  rest.curry(3)[1][2][3],
        \\  with_block.curry[1].call(2) {}.nil?,
        \\  *errors,
        \\].inspect
    );
}

test "rescue *list matches any class in the list" {
    try expectEvalString(
        \\[:ok, TypeError, :second, :bare, "class or module required for rescue clause", :single, :fallthrough]
    ,
        \\class X < RuntimeError; end
        \\x = [X]
        \\[
        \\  (begin; raise X; rescue *x; :ok; end),
        \\  (begin; raise TypeError; rescue ArgumentError, *[KeyError, TypeError] => e; e.class; end),
        \\  (begin; raise IOError; rescue *[KeyError]; :no; rescue IOError; :second; end),
        \\  (begin; raise "z"; rescue *[]; :no; rescue; :bare; end),
        \\  (begin; begin; raise "z"; rescue *[1]; :no; end; rescue TypeError => e; e.message; end),
        \\  (begin; raise X; rescue *X; :single; end),
        \\  (begin; raise X; rescue *nil; :no; rescue X; :fallthrough; end),
        \\].inspect
    );
}

test "an index with a splat reads and writes through op-assign and multiple assignment" {
    try expectEvalString(
        \\[[1], [true], [5, 60], [1], [:set, 2], [:and, nil], [[:get, [0, 1, 2]], [:set, [0, 1, 2, 6]], [:set, [1, 2, 8]]], [1, 2]]
    ,
        \\class R
        \\  def [] *a
        \\    (@log ||= []) << [:get, a]
        \\    1
        \\  end
        \\
        \\  def []= *a
        \\    (@log ||= []) << [:set, a]
        \\  end
        \\
        \\  attr_reader :log
        \\end
        \\a = [0]
        \\a[*a] += 1
        \\x, y = [], 0
        \\x[*y], = [true, false]
        \\idx = [1]
        \\b = [5, 6]
        \\b[*idx] *= 10
        \\c = [nil, 2]
        \\c[*[0]] ||= :set
        \\c[*[1]] ||= :nope
        \\d = [1, nil]
        \\d[*[0]] &&= :and
        \\d[*[1]] &&= :no
        \\r = R.new
        \\k = [1, 2]
        \\r[0, *k] += 5
        \\m, r[*k] = 9, 8
        \\[a, x, b, idx, c, d, r.log, k].inspect
    );
}

test "defined? on a literal checks its elements, and on $1 checks the match" {
    try expectEvalString(
        \\["expression", "expression", nil, nil, "expression", nil, nil, "global-variable", nil, "global-variable", nil, nil, [nil, "global-variable"]]
    ,
        \\def m = [defined?($1), (/(x)/ =~ "x"; defined?($1))]
        \\x = 1
        \\out = [defined?([[]]), defined?([1, x, *x]), defined?([1, nope]), defined?({a: nope}), defined?({a: 1, **x}), defined?({nope => 1}), defined?($1)]
        \\/(a)(b)?/ =~ "a"
        \\out.push(defined?($1), defined?($2), defined?($&), defined?($99))
        \\"zz" =~ /q/
        \\out.push(defined?($1), m)
        \\out.inspect
    );
}

test "defined?(yield) answers whether the method was passed a block" {
    try expectEvalString(
        \\[nil, "yield", [nil], ["yield"], nil]
    ,
        \\def a = defined?(yield)
        \\def b = [1].map { defined?(yield) }
        \\[a, a {}, b, b {}, defined?(yield)].inspect
    );
}

test "a regexp literal's named groups assign locals on =~, nil when it fails" {
    try expectEvalString(
        \\[0, "x", nil, nil, "12", "34", "y", "q", ["a", nil]]
    ,
        \\def m
        \\  /(?<w>.)(?<v>z)?/ =~ "ab"
        \\  [w, v]
        \\end
        \\a = :old
        \\b = nil
        \\[1].each { /(?<b>.)/ =~ "q" }
        \\[
        \\  /(?<x>x)/ =~ "x", x,
        \\  (/(?<a>q)/ =~ "x"), a,
        \\  (/(?<y>\d+)-(?<z>\d+)/ =~ "12-34"; y), z,
        \\  (/(?<d>x)(?<d>y)/ =~ "xy"; d),
        \\  b, m,
        \\].inspect
    );
}

test "a Hash literal merges `**` in order, and an Array literal drops an empty one" {
    try expectEvalString(
        \\[{a: 1, b: 2, c: 3}, {b: 9}, {b: 2}, {}, {"s" => 1}, {z: 1}, [], [1], [{b: 2}], [1, {a: 2, b: 2}], false, "no implicit conversion of Integer into Hash"]
    ,
        \\h = {b: 2}
        \\e = {}
        \\o = Object.new
        \\def o.to_hash = {z: 1}
        \\copy = [**h][0]
        \\[
        \\  {a: 1, **h, c: 3}, {**h, b: 9}, {b: 0, **h}, {**nil}, {**{"s" => 1}}, {**o},
        \\  [**e], [1, **e], [**h], [1, a: 2, **h], copy.equal?(h),
        \\  (begin; {**1}; rescue TypeError => x; x.message; end),
        \\].inspect
    );
}

test "a blockless iterator returns an Enumerator that sizes like its receiver" {
    try expectEvalString("[\"#<Enumerator: [1, 2, 3]:map>\", 3, 3, nil, 2, 0]",
        \\[[1, 2, 3].map.inspect, [1, 2, 3].each.size, 3.times.size, [1].find.size, [1, 2, 3].each_slice(2).size, -1.times.size].inspect
    );
}

test "an Enumerator chains, so map.with_index maps and each_with_index.map indexes" {
    try expectEvalString("[[0, 2, 6], [[1, 0], [2, 1]], [[1, 1], [2, 2]], [2, 4], [[:a, 1, 0]]]",
        \\[
        \\  [1, 2, 3].map.with_index { |x, i| x * i },
        \\  [1, 2].each_with_index.map { |x, i| [x, i] },
        \\  [1, 2].each.with_index(1).to_a,
        \\  [1, 2].each.with_object([]) { |x, m| m << x * 2 },
        \\  {a: 1}.map.with_index { |(k, v), i| [k, v, i] },
        \\].inspect
    );
}

test "Enumerator#next walks the elements on a fiber and ends with StopIteration" {
    try expectEvalString("[1, 2, 2, :stop, \"iteration reached an end\", [1, 2], :stop, 1]",
        \\e = [1, 2].each
        \\out = [e.next, e.peek, e.next]
        \\out << (begin; e.peek; rescue StopIteration; :stop; end)
        \\begin; e.next; rescue StopIteration => x; out << x.message << x.result; end
        \\out << (begin; e.next; rescue StopIteration; :stop; end)
        \\e.rewind
        \\out << e.next
        \\out.inspect
    );
}

test "Enumerator.new runs its block with a Yielder, lazily for next and take" {
    try expectEvalString("[[0, 1, 1, 2, 3], 0, 1, [[1, 2], 3], [1, 2], 3]",
        \\fib = Enumerator.new do |y|
        \\  a, b = 0, 1
        \\  loop { y << a; a, b = b, a + b }
        \\end
        \\two = Enumerator.new { |y| y.yield 1, 2; y << 3 }
        \\[fib.take(5), fib.next, fib.next, two.to_a, two.next, Enumerator.new(3) { |y| }.size].inspect
    );
}

test "Enumerable passes several yielded values on, packed or spread as each method does" {
    try expectEvalString("[[[1, 2], 3], [[1, 2], [3, nil]], [1, 3], [[1, 2], 3], [[[1, 2], 0], [3, 1]], [1, 2], 1, [[[1, 2]], [3]]]",
        \\class Two
        \\  include Enumerable
        \\  def each
        \\    yield 1, 2
        \\    yield 3
        \\    self
        \\  end
        \\end
        \\t = Two.new
        \\[
        \\  t.to_a,
        \\  t.map { |a, b| [a, b] },
        \\  t.map { |x| x },
        \\  t.select { |a, b| true },
        \\  t.each_with_index.to_a,
        \\  t.find { |a, b| b == 2 },
        \\  t.count { |a, b| b == 2 },
        \\  t.partition { |a, b| b },
        \\].inspect
    );
}

test "String#to_sym and #intern return the Symbol of that name" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "\"ab\".to_sym.equal?(:ab) && \"a b\".intern == :\"a b\""));
}

test "Symbol#length and #size count characters; #to_sym is the Symbol itself" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem, "[:true.length, :abc.size, :\"h\u{e9}llo\".length, :abc.to_sym.equal?(:abc)].inspect");
    try testing.expectEqualStrings("[4, 3, 5, true]", v.cast(RString).slice());
}

test "GC.stress remembers the flag it was given" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\GC.stress = false
        \\before = GC.stress
        \\set = (GC.stress = true)
        \\during = GC.stress
        \\GC.stress = 1
        \\one = GC.stress
        \\GC.stress = nil
        \\[before, set, during, one, GC.stress].inspect
    );
    try testing.expectEqualStrings("[false, true, true, 1, false]", v.cast(RString).slice());
}

test "String#lines splits after each separator, into paragraphs on \"\", and not at all on nil" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\["a\nb\n".lines, "a\r\nb\nc".lines(chomp: true), "axxbxxc".lines("xx"),
        \\ "axxbxxc".lines("xx", chomp: true), "abc".lines(nil), "".lines,
        \\ "a\n\n\nb".lines(""), "a\n\n\nb\n".lines("", chomp: true), "\n\na\nb\n\n\nc".lines(""),
        \\ "a\r\n".lines("", chomp: true)].inspect
    );
    try testing.expectEqualStrings(
        \\[["a\n", "b\n"], ["a", "b", "c"], ["axx", "bxx", "c"], ["a", "b", "c"], ["abc"], [], ["a\n\n", "b"], ["a", "b\n"], ["\n\n", "a\nb\n\n", "c"], ["a\r\n"]]
    , v.cast(RString).slice());
}

test "String#strip, lstrip and rstrip drop NUL and ASCII whitespace, the bang forms in place or nil" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\s = +"  x  "
        \\t = +"  x  "
        \\u = +"  x  "
        \\f = "  a ".freeze
        \\err = begin; f.strip!; rescue FrozenError => e; e.class; end
        \\["\0 \t\n\v\f\r a \0\n".strip, "\0 a".lstrip, "a \0".rstrip, "  a ".lstrip, "  a ".rstrip,
        \\ "".strip, " \t".strip, "abc".strip, "a b".strip, "  héllo  ".strip,
        \\ (+"abc").strip!, (+"abc").lstrip!, (+"abc").rstrip!,
        \\ s.strip!, s, s.strip!, t.lstrip!, t, t.lstrip!, u.rstrip!, u, u.rstrip!,
        \\ f.strip, err].inspect
    );
    try testing.expectEqualStrings(
        \\["a", "a", "a", "a ", "  a", "", "", "abc", "a b", "héllo", nil, nil, nil, "x", "x", nil, "x  ", "x  ", nil, "  x", "  x", nil, "a", FrozenError]
    , v.cast(RString).slice());
}

test "String#each_line yields each line and returns the receiver" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\s = "h\u00e9llo\nw\u00f6rld"
        \\seen = []
        \\back = s.each_line { |l| seen << l }
        \\[back.equal?(s), seen, seen.all? { |l| l.encoding == s.encoding }].inspect
    );
    try testing.expectEqualStrings("[true, [\"h\u{e9}llo\\n\", \"w\u{f6}rld\"], true]", v.cast(RString).slice());
}

test "attr defines a reader, or an accessor in its old two-argument form" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\class A; attr :m; attr :n, true; end
        \\a = A.new
        \\a.n = 3
        \\err = begin; a.m(3); rescue ArgumentError => e; e.message; end
        \\[a.n, a.m, err].inspect
    );
    try testing.expectEqualStrings("[3, nil, \"wrong number of arguments (given 1, expected 0)\"]", v.cast(RString).slice());
}

test "super in a define_method body resumes above the class it was defined in" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\class A; def m = "A"; end
        \\class B < A; define_method(:m) { ["B", super()] }; end
        \\class C < B; end
        \\class D < A; define_method(:m) { super }; end
        \\class E
        \\  define_method(:foo) do
        \\    E.class_eval { remove_method(:foo) }
        \\    super()
        \\  end
        \\end
        \\implicit = begin; D.new.m; rescue RuntimeError => e; e.message; end
        \\removed = begin; E.new.foo; rescue NoMethodError => e; e.message; end
        \\[C.new.m, implicit, removed].inspect
    );
    try testing.expectEqualStrings(
        \\[["B", "A"], "implicit argument passing of super from method defined by define_method() is not supported. Specify all arguments explicitly.", "super: no superclass method 'foo' for an instance of E"]
    , v.cast(RString).slice());
}

test "super in a block resumes above the method the block was made in, even after it returns" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\class P; def f(a, b = 2, *r, k: 1, &blk) = [a, b, r, k, blk&.call]; end
        \\class Q < P
        \\  def f(a, b = 5, *r, k: 3, &blk)
        \\    a = :changed
        \\    [1].map { [2].map { super }.first }.first
        \\  end
        \\end
        \\class R < P
        \\  def f(a) = [1].map { |x| super(x, a) }.first
        \\end
        \\module Mx; def f(a) = ["Mx", super(a)]; end
        \\class S < P; include Mx; def f(a) = proc { super }; end
        \\outside = begin; proc { super() }.call; rescue NoMethodError => e; e.message; end
        \\[Q.new.f(1, 9, 8, k: 7) { :blk }, R.new.f(0), S.new.f(4).call, outside].inspect
    );
    try testing.expectEqualStrings(
        \\[[:changed, 9, [8], 7, :blk], [1, 0, [], 1, nil], ["Mx", [4, 2, [], 1, nil]], "super called outside of method"]
    , v.cast(RString).slice());
}

test "a bare super in a method that takes ... passes the arguments on as given" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\class Foo; def self.foo(x, y = 2, k: 0) = [x, y, k]; end
        \\class Bar < Foo; def self.foo(...) = super; end
        \\class Baz < Foo; def self.foo(x, ...) = super; end
        \\class A; def foo = yield("o"); end
        \\class B < A; def foo(...) = super { |x| yield(x + "k") }; end
        \\[Bar.foo(1, k: 3), Baz.foo(1, 5), B.new.foo { |x| x }].inspect
    );
    try testing.expectEqualStrings("[[1, 2, 3], [1, 5, 0], \"ok\"]", v.cast(RString).slice());
}

test "remove_method uncovers the inherited method, and needs one defined right there" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\class A; def hi = :a; end
        \\class B < A; def hi = :b; end
        \\class B; remove_method :hi; end
        \\uncovered = B.new.hi
        \\missing = begin; B.send(:remove_method, :hi); rescue NameError => e; e.message; end
        \\class M; 40.times { |i| define_method("m#{i}") { i } }; end
        \\40.times { |i| M.send(:remove_method, "m#{i}") if i % 3 == 0 }
        \\kept = (0...40).all? { |i| i % 3 == 0 ? !M.new.respond_to?("m#{i}") : M.new.send("m#{i}") == i }
        \\[uncovered, missing, kept].inspect
    );
    try testing.expectEqualStrings("[:a, \"method 'hi' not defined in B\", true]", v.cast(RString).slice());
}

test "... passes keywords on by name after leading or splatted arguments" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\def kb(*a, k: 0, &b) = [a, k, b&.call]
        \\def h(*a) = a
        \\def lead(...) = kb(1, ...)
        \\def after(...) = kb(*[1, 2], ...)
        \\def plain(...) = h(1, ...)
        \\[lead(2, k: 3) { :blk }, after(3, k: 4), plain(2, k: 3), plain(2, **{z: 1}), plain(*[7, 8])].inspect
    );
    try testing.expectEqualStrings(
        \\[[[1, 2], 3, :blk], [[1, 2, 3], 4, nil], [1, 2, {k: 3}], [1, 2, {z: 1}], [1, 7, 8]]
    , v.cast(RString).slice());
}

test "... and a bare super reach a method's arguments from inside its blocks" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\def kb(*a, k: 0, &b) = [a, k, b&.call]
        \\def early(...) = 1.times { return kb(...) }
        \\def later(...) = lambda { kb(...) }
        \\def deep(...) = proc { [1].map { kb(9, ...) } }.call.first
        \\def both(...); kb(...); [1].map { kb(...) }.first; end
        \\class Foo; def self.foo(x, y) = x + y; end
        \\class Bar < Foo; def self.y(&b) = b; def self.foo(...) = y { super("o", ...) }; end
        \\class Sup; def m(a, k: 0, &b) = [a, k, b&.call]; end
        \\class Sub < Sup; def m(...) = [1].map { super }.first; end
        \\[early(1, k: 2) { :e }, later(3).call, deep(k: 4), both(5), Bar.foo("k").call,
        \\ Sub.new.m(1, k: 2) { :s }].inspect
    );
    try testing.expectEqualStrings(
        \\[[[1], 2, :e], [[3], 0, nil], [[9], 4, nil], [[5], 0, nil], "ok", [1, 2, :s]]
    , v.cast(RString).slice());
}

test "an anonymous * gathers the rest, and a bare * or super passes it on" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\def h(*a, **k) = [a, k]
        \\def opt(*, kw: false) = kw
        \\def fw(*) = h(*)
        \\def lead(a, *) = h(a, *, 9)
        \\def post(*, z) = z
        \\class P; def f(*a) = a; end
        \\class Q < P; def f(*) = super; end
        \\class R < P; def f(x, *) = [1].map { super }.first; end
        \\[opt, opt(1, 2, kw: 3), fw(1, 2), fw, lead(1, 2, 3), post(1, 2, 3), Q.new.f(1, 2), R.new.f(1, 2, 3)].inspect
    );
    try testing.expectEqualStrings(
        \\[false, 3, [[1, 2], {}], [[], {}], [[1, 2, 3, 9], {}], 3, [1, 2], [1, 2, 3]]
    , v.cast(RString).slice());
}

test "a block's implicit or anonymous rest still splats, and posts can destructure" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\def y1 = yield([0])
        \\def y2 = yield([1, 2])
        \\def y3 = yield(1, 2, [3, 4])
        \\def y4 = yield([1, [2, 3], 4])
        \\[y1 { |*, v| v }, y2 { |a,| a }, y2 { |a| a }, proc { |a,| a }.call([5, 6]),
        \\ y3 { |a, *, (b, c)| [a, b, c] }, y3 { |a, *r, (b, *c)| [a, r, b, c] },
        \\ y4 { |(a, *), b,| [a, b] }, y4 { |*, ((b))| b }].inspect
    );
    try testing.expectEqualStrings(
        \\[0, 1, [1, 2], 5, [1, 3, 4], [1, [2], 3, [4]], [1, [2, 3]], 4]
    , v.cast(RString).slice());
}

test "an anonymous ** or & is passed on by a bare ** or &, and by a bare super" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\def h(*a, **k, &b) = [a, k, b&.call]
        \\def kw(**) = h(**)
        \\def mixed(x, **) = h(x, z: 0, **, q: 9)
        \\def bl(&) = h(&)
        \\def chain(&) = bl(&)
        \\def all(*, **, &) = h(*, **, &)
        \\class P; def f(*a, **k, &b) = [a, k, b&.call]; end
        \\class Q < P; def f(*, **, &) = super; end
        \\class R < P; def f(**) = [1].map { super }.first; end
        \\[kw(a: 1), kw, mixed(5, a: 1), bl { :b }, bl, chain { :c }, all(1, k: 3) { :all },
        \\ Q.new.f(1, k: 2) { :q }, R.new.f(k: 3)].inspect
    );
    try testing.expectEqualStrings(
        \\[[[], {a: 1}, nil], [[], {}, nil], [[5], {z: 0, a: 1, q: 9}, nil], [[], {}, :b], [[], {}, nil], [[], {}, :c], [[1], {k: 3}, :all], [[1], {k: 2}, :q], [[], {k: 3}, nil]]
    , v.cast(RString).slice());
}

test "case/in binds through nested patterns, tries each offset of a find pattern, and deconstructs the subject once" {
    try expectEvalString(
        \\[[:pair, 1, [2, 3]], [:find, 9, [0], [10]], [:named, "B", {z: 1}], :guarded, 1, true, false, 3, "[0]: [0] length mismatch (given 1, expected 0)", :b]
    ,
        \\def t(x)
        \\  case x
        \\  in [Integer => a, [*rest]] then [:pair, a, rest]
        \\  in [*pre, :x, y, *post] then [:find, y, pre, post]
        \\  in {name: String => n, **rest} then [:named, n, rest]
        \\  in Integer => n if n > 100 then :guarded
        \\  end
        \\end
        \\o = Object.new
        \\$calls = 0
        \\def o.deconstruct = ($calls += 1; [0, 1])
        \\picked = case o
        \\         in [1, 2] then 0
        \\         in [0, 1] then 1
        \\         end
        \\{a: {b: [3, 4]}} => {a: {b: [first, *]}}
        \\missing = begin; case [0]; in []; end; rescue NoMatchingPatternError => e; e.message; end
        \\key = begin; {a: 1} => {b:}; rescue NoMatchingPatternKeyError => e; e.key; end
        \\[t([1, [2, 3]]), t([0, :x, 9, 10]), t({name: "B", z: 1}), t(500), picked, ($calls == 1), (5 in String), first, missing, key].inspect
    );
}

test "Marshal dumps and loads a Struct with its members, links and instance variables" {
    try expectEvalString(
        \\["\x04\b[\aS:\x06P\a:\x06ai\x06:\x06b[\x06i\a@\x06", true, 9, [1, [2]], [:x], true, true, [true, 9], [true, false]]
    ,
        \\P = Struct.new(:a, :b)
        \\K = Struct.new(:x, keyword_init: true)
        \\p1 = P.new(1, [2])
        \\dumped = Marshal.dump([p1, p1])
        \\s = P.new(1, [2])
        \\s.instance_variable_set(:@iv, 9)
        \\back = Marshal.load(Marshal.dump([s, s, K.new(x: :x)]))
        \\renamed = Struct.new(:a, :c)
        \\Q = renamed
        \\bad = Marshal.dump(Q.new(1, 2)).sub("\x06Q", "\x06P")
        \\clash = (Marshal.load(bad) rescue $!.class)
        \\frozen = Marshal.load(Marshal.dump(s), freeze: true)
        \\D = Data.define(:a)
        \\data = Marshal.load(Marshal.dump(D.new(a: [1])))
        \\[dumped, back[0].equal?(back[1]), back[0].instance_variable_get(:@iv), back[0].to_a, back[2].to_a,
        \\ clash == TypeError, Marshal.load(Marshal.dump(P.new(1, 2)), freeze: true).frozen?,
        \\ [frozen.frozen?, frozen.instance_variable_get(:@iv)], [data.frozen?, data.a.frozen?]].inspect
    );
}

test "a parenthesized pattern groups, and an arm after the first can hold a begin/ensure" {
    try expectEvalString(
        \\[["!=", 2, [1], :none], [1, 5, :e], [2, 1]]
    ,
        \\def g(x)
        \\  case x
        \\  in {op: ("==" | "!=") => op} then op
        \\  in (1 | 2) => n then n
        \\  in [([_] | [_, _]) => inner] then inner
        \\  else :none
        \\  end
        \\end
        \\def f(x)
        \\  case x
        \\  in 1 then 1
        \\  in Integer
        \\    begin
        \\      raise "boom"
        \\    rescue
        \\      5
        \\    ensure
        \\      $ran = :e
        \\    end
        \\  end
        \\end
        \\o = Object.new
        \\$calls = 0
        \\def o.deconstruct = ($calls += 1; [1, 2])
        \\picked = case o
        \\         in ([0, _] | [9]) then :no
        \\         in ([1, y]) then y
        \\         end
        \\[[g({op: "!="}), g(2), g([[1]]), g(:x)], [f(1), f(2), $ran], [picked, $calls]].inspect
    );
}

test "String#scan with groups returns more matches than the handle stack holds" {
    try expectEvalString(
        \\[1000, ["a", "1"], [nil, "b"]]
    ,
        \\r = ("a1 " * 1000).scan(/(a)(\d)/)
        \\[r.size, r.last, "b".scan(/(a)?(b)/).first].inspect
    );
}

fn compileOverloadTest(arena: std.mem.Allocator, source: []const u8) ![]const EncodedISeq {
    return compileFeatures(arena, &.{.{ .name = "overload", .file = "<internal:overload>", .source = source }}, &primitive.table);
}

test "@overload rejects what it can't support at compile time" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{
        "def go(a, b = 1) = a",
        "def go(*a) = a",
        "def go(a:) = a",
        "def go(a, &nil) = a",
        "def go(...) = p(...)",
        "def self.go(a) = a",
        "def go(a) = super",
        "def go(a) = [a].each { super(a) }",
        "def go(a) = defined?(super)",
        "# @frozen\ndef go(a) = a",
    }) |def| {
        const source = try std.fmt.allocPrint(arena.allocator(), "class Array\n# @overload\n{s}\nend", .{def});
        try testing.expectError(error.SyntaxError, compileOverloadTest(arena.allocator(), source));
    }
}

test "@overload picks a body by argument count, and needs a method that accepts it" {
    const mem = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(mem);
    defer arena.deinit();
    const alloc = arena.allocator();
    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    try loadEncoded(alloc, proc.vm, try compileOverloadTest(alloc,
        \\class OverloadTest
        \\  def go(*a) = [:main, a.size]
        \\  # @overload
        \\  def go(a) = :one
        \\  # @overload
        \\  def go(a, b, &blk) = [:two, blk&.call]
        \\  alias also go
        \\end
    ));
    const v = try proc.evalString(mem,
        \\o = OverloadTest.new
        \\[o.go, o.go(1), o.go(1, 2) { 3 }, o.go(1, 2, 3), o.go(*[1]), o.also(1), o.send(:go, 1)].inspect
    );
    try testing.expectEqualStrings("[[:main, 0], :one, [:two, 3], [:main, 3], [:main, 1], :one, [:main, 1]]", v.cast(RString).slice());

    for ([_][]const u8{
        "# @overload\ndef missing(a) = a",
        "def fixed(a) = a\n# @overload\ndef fixed(a, b) = a",
        "def twice(*a) = a\n# @overload\ndef twice(a) = a\n# @overload\ndef twice(b) = b",
        "# @overload\ndef inspect() = 1",
        "module_function\ndef mod(*a) = a\n# @overload\ndef mod(a) = a",
    }, 0..) |body, i| {
        const source = try std.fmt.allocPrint(alloc, "module OverloadBad{d}\n{s}\nend", .{ i, body });
        try testing.expectError(error.RubyException, loadEncoded(alloc, proc.vm, try compileOverloadTest(alloc, source)));
    }
}
