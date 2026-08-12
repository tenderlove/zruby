const std = @import("std");
const function_mod = @import("frontend/function.zig");
const Globals = @import("globals.zig").Globals;
const vm_interp = @import("backends/vm/interpreter.zig");
const VM = vm_interp.VM;
const Value = @import("value.zig").Value;

/// One builtin feature: a name for failure reports and the embedded source.
const Feature = struct {
    name: []const u8,
    source: []const u8,
};

/// Load order is meaningful — a later file may reopen classes or call methods
/// an earlier one defined — so this is an ordered list, not a directory scan.
/// CRuby's `rb_call_builtin_inits` is the same hand-maintained list.
const features = [_]Feature{
    .{ .name = "object", .source = @embedFile("builtin/object.rb") },
    .{ .name = "numeric", .source = @embedFile("builtin/numeric.rb") },
    .{ .name = "nilclass", .source = @embedFile("builtin/nilclass.rb") },
};

/// Compile and evaluate every builtin feature, in order. Called once per VM,
/// after `Runtime.bootstrap` (the class graph and native methods must exist)
/// and before any user code.
///
/// A failure here is a broken prizm binary, not a problem with anyone's
/// program — the sources are compiled in — so the feature name goes to stderr
/// before the error propagates, and the caller need not translate it.
pub fn load(gpa: std.mem.Allocator, vm: *VM) !void {
    for (features) |feature| {
        loadFeature(gpa, vm, feature) catch |err| {
            std.debug.print("prizm: builtin '{s}' failed to load: {t}\n", .{ feature.name, err });
            return err;
        };
    }
}

fn loadFeature(gpa: std.mem.Allocator, vm: *VM, feature: Feature) !void {
    // The parse tree and HIR die together the moment the ISeq exists; the ISeq
    // itself is a GC-managed object in the VM's heap, rooted by `eval`'s frame.
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();

    const globals = try Globals.init(gpa);
    defer globals.deinit(gpa);

    const cfg = try function_mod.compileScope(arena.allocator(), globals, feature.source);
    defer cfg.deinit();

    const iseq = try vm_interp.encode(gpa, vm.rt, cfg);
    // The value of a builtin file's last expression means nothing.
    _ = try vm.eval(iseq);
}

const testing = std.testing;

/// The test-side mirror of `runMain`'s stretch from source to value: compile a
/// snippet against a VM that already has the builtins loaded, and evaluate it.
fn evalSnippet(vm: *VM, code: []const u8) !Value {
    const mem = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();

    const globals = try Globals.init(mem);
    defer globals.deinit(mem);

    const cfg = try function_mod.compileScope(arena.allocator(), globals, code);
    defer cfg.deinit();

    const iseq = try vm_interp.encode(mem, vm.rt, cfg);
    return try vm.eval(iseq);
}

test "builtins load and their methods dispatch" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);
    try load(mem, vm);

    // Integer#abs, defined in Ruby in builtin/numeric.rb.
    const abs = try evalSnippet(vm,
        \\x = 0 - 5
        \\x.abs
    );
    try testing.expectEqual(@as(i64, 5), abs.toInt());

    // NilClass#to_i and the Object#nil? / NilClass#nil? pair from nilclass.rb.
    const to_i = try evalSnippet(vm,
        \\x = nil
        \\x.to_i
    );
    try testing.expectEqual(@as(i64, 0), to_i.toInt());

    try testing.expectEqual(Value.qtrue, try evalSnippet(vm, "x = nil\nx.nil?"));
    try testing.expectEqual(Value.qfalse, try evalSnippet(vm, "5.nil?"));
    try testing.expectEqual(Value.qtrue, try evalSnippet(vm, "0.zero?"));
    try testing.expectEqual(Value.qfalse, try evalSnippet(vm, "3.zero?"));
    try testing.expectEqual(@as(i64, 8), (try evalSnippet(vm, "7.succ")).toInt());
}

test "block_given? is a real method, so redefinition shadows it" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Own VM: this pollutes Object's method table on purpose.
    const shadowed = try evalSnippet(vm,
        \\def block_given?
        \\  42
        \\end
        \\def m
        \\  block_given?
        \\end
        \\m { }
    );
    try testing.expectEqual(@as(i64, 42), shadowed.toInt());
}

test "Integer#times is a Ruby-implemented iterator" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);
    try load(mem, vm);

    // No local capture yet, so the block can't accumulate into a local —
    // observe via the return value (`times` returns self) and via a constant,
    // which a block *can* write: it goes through the block's captured cref,
    // not the local scope. Reading it back in a second snippet also proves the
    // write landed on Object and not somewhere transient.
    const n = try evalSnippet(vm, "3.times { |i| LAST = i }");
    try testing.expectEqual(3, n.toInt());
    try testing.expectEqual(2, (try evalSnippet(vm, "LAST")).toInt());

    // Blockless: the `block_given?` guard makes it a no-op rather than a
    // NoBlockGiven error.
    try testing.expectEqual(5, (try evalSnippet(vm, "5.times")).toInt());
}

test "a module defined in Ruby can be included, and its methods dispatch" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);
    try load(mem, vm);

    const v = try evalSnippet(vm,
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
    try testing.expectEqual(@as(i64, 42), v.toInt());

    // `hash` and `class` still answer now that `Kernel` owns them rather than
    // `Object`, and reach a Ruby-defined class through the same ancestry walk.
    try testing.expectEqual(Value.qtrue, try evalSnippet(vm, "x = Baz.new\nx.hash == x.hash"));
    try testing.expectEqual(Value.qfalse, try evalSnippet(vm, "Baz.new.hash == Baz.new.hash"));
    try testing.expectEqual(Value.qtrue, try evalSnippet(vm, "Baz.new.class == Baz"));

    // `include A, B` applies its arguments in reverse, so `A` ends up nearest and
    // wins. Here rather than in a Zig test because the argument list has to be in
    // slots the collector rewrites, and the VM's register file is exactly that.
    const which = try evalSnippet(vm,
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
    try testing.expectEqual(@as(i64, 1), which.toInt());
}

test "symbol literals are interned immediates that carry their name" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);
    try load(mem, vm);

    const sym = try evalSnippet(vm, ":greeting");
    try testing.expect(sym.isSymbol());
    try testing.expectEqualStrings("greeting", vm.rt.symbols.nameOf(sym.toSymbolId()));

    // The word itself, not just the name: two occurrences of `:foo` in separate
    // compilations must land on one id, which is what makes `==` and `hash` work
    // with no symbol-specific code behind them.
    try testing.expectEqual(sym, try evalSnippet(vm, ":greeting"));
    try testing.expect(sym != try evalSnippet(vm, ":other"));

    try testing.expectEqual(Value.qtrue, try evalSnippet(vm, ":foo == :foo"));
    try testing.expectEqual(Value.qfalse, try evalSnippet(vm, ":foo == :bar"));
    try testing.expectEqual(Value.qtrue, try evalSnippet(vm, ":foo.hash == :foo.hash"));
    try testing.expectEqual(Value.qfalse, try evalSnippet(vm, ":foo.hash == :bar.hash"));

    // A name that is not an identifier still reaches the pool verbatim: the parser
    // hands over the unescaped bytes, and nothing downstream re-lexes them.
    const quoted = try evalSnippet(vm, ":\"two words\"");
    try testing.expectEqualStrings("two words", vm.rt.symbols.nameOf(quoted.toSymbolId()));

    // The escaped form, where the bytes prism hands over are a buffer it allocated
    // rather than a slice of the source — so it is also the case where the name has
    // to be copied out before the parse tree is destroyed.
    const escaped = try evalSnippet(vm, ":\"a\\tb\"");
    try testing.expectEqualStrings("a\tb", vm.rt.symbols.nameOf(escaped.toSymbolId()));

    // `Symbol` is a real class, reachable by name, and a symbol reports it.
    try testing.expectEqual(Value.qtrue, try evalSnippet(vm, ":foo.class == Symbol"));
    try testing.expectEqual(vm.rt.cSymbol, vm.rt.classOf(sym));

    // Through a local and through a call, so the value crosses the register
    // allocator and a frame boundary rather than going straight to `leave`.
    try testing.expectEqual(sym, try evalSnippet(vm,
        \\def echo(x)
        \\  x
        \\end
        \\y = :greeting
        \\echo(y)
    ));
}

test "a symbol shares the pool with the method and constant names around it" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);
    try load(mem, vm);

    // `String` was interned during bootstrap, so the literal has to find that id
    // rather than mint a second one — otherwise a later `send`-style lookup would
    // miss on a symbol that prints identically to the name it is meant to match.
    const before = vm.rt.symbols.count();
    const sym = try evalSnippet(vm, ":String");
    try testing.expectEqual(before, vm.rt.symbols.count());
    try testing.expectEqual(vm.rt.symbols.lookup("String").?, sym.toSymbolId());
}
