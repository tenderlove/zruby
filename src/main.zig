const std = @import("std");
const prism = @import("frontend/prism.zig");
const Compiler = @import("frontend/compiler.zig").Compiler;
const g = @import("globals.zig");
const function_mod = @import("frontend/function.zig");
const IonGraph = @import("printers/iongraph.zig").IonGraph;
const ascii_printer = @import("printers/ascii.zig");
const live_ranges_printer = @import("printers/live_ranges.zig");
const allocation_printer = @import("printers/allocation.zig");
const Function = function_mod.Function;
const Scope = @import("frontend/scope.zig").Scope;
const Allocator = std.mem.Allocator;
const clap = @import("clap");
const vm_interp = @import("backends/vm/interpreter.zig");
const builtins = @import("builtins.zig");
const RString = @import("string.zig").RString;
const RClass = @import("class.zig").RClass;
const RArray = @import("array.zig").RArray;
const object = @import("object.zig");
const RException = @import("exception.zig").RException;
const Value = @import("value.zig").Value;
const Runtime = @import("runtime.zig").Runtime;
const build_options = @import("build_options");

const SubCommands = enum {
    run,
    compile,
};

const main_parsers = .{
    .command = clap.parsers.enumeration(SubCommands),
};

const main_params = clap.parseParamsComptime(
    \\-h, --help Display this help and exit
    \\<command>
    \\
);

const MainArgs = clap.ResultEx(clap.Help, &main_params, main_parsers);

pub fn main(init: std.process.Init) !void {
    // Under MMTk, stand the collector up once at process start so the first
    // allocation is already served from its heap. (Allocation also self-inits
    // lazily, but doing it here keeps startup cost off the hot path.) Pruned at
    // comptime under the default Zig backend.
    if (build_options.gc_backend == .mmtk) @import("gc/mmtk_ffi.zig").ensureInit();

    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();

    var iter = try init.minimal.args.iterateAllocator(init.gpa);
    defer iter.deinit();

    _ = iter.next();

    // const allocator = arena.allocator();

    var diag = clap.Diagnostic{};
    var res = clap.parseEx(clap.Help, &main_params, main_parsers, &iter, .{
        .diagnostic = &diag,
        .allocator = init.gpa,
        .terminating_positional = 0,
    }) catch |err| {
        try diag.reportToFile(init.io, .stderr(), err);
        return err;
    };
    defer res.deinit();

    if (res.args.help != 0)
        return clap.helpToFile(init.io, .stderr(), clap.Help, &main_params, .{});

    const command = res.positionals[0] orelse return error.MissingCommand;
    switch (command) {
        .run => try runMain(init.io, init.gpa, &iter),
        .compile => try runCompile(init.io, init.gpa, &iter),
    }
}

const CfgFormat = enum { iongraph, ascii };

fn runCompile(io: std.Io, gpa: std.mem.Allocator, iter: *std.process.Args.Iterator) !void {
    const params = comptime clap.parseParamsComptime(
        \\-h, --help  Display this help and exit.
        \\--ir        Show the IR
        \\--live-ranges  Show the CFG with live-range columns
        \\--regalloc <NUM>  Allocate NUM registers and show the assignments
        \\--cfg <FORMAT>  Show the CFG in the given format (iongraph or ascii)
        \\--dump-iseq  Encode to a VM ISeq and disassemble the words
        \\<str>       Ruby file to compile
        \\
    );

    const compile_parsers = .{
        .str = clap.parsers.string,
        .FORMAT = clap.parsers.enumeration(CfgFormat),
        .NUM = clap.parsers.int(usize, 10),
    };

    var diag = clap.Diagnostic{};
    var res = clap.parseEx(clap.Help, &params, compile_parsers, iter, .{ .diagnostic = &diag, .allocator = gpa }) catch |err| {
        try diag.reportToFile(io, .stderr(), err);
        return err;
    };
    defer res.deinit();

    if (res.args.help != 0)
        return clap.helpToFile(io, .stderr(), clap.Help, &params, .{});

    const path = res.positionals[0] orelse return error.MissingFile;
    const src = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited);
    defer gpa.free(src);

    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();

    // Parse the file
    const parser = try prism.Prism.newParserCtx(arena.allocator());
    parser.init(src, src.len, null);
    defer parser.deinit();

    const root_node = parser.parse();
    defer parser.nodeDestroy(root_node);

    var scope_node = try prism.pmNewScopeNode(root_node);

    const globals = try g.Globals.init(gpa);
    defer globals.deinit(gpa);

    // Compile the parse tree
    const cc = try Compiler.init(gpa, globals, parser);
    defer cc.deinit(gpa);

    const cfg = try cc.compile(&scope_node);
    defer cfg.deinit();

    if (res.args.ir != 0) {
        var buf: [4096]u8 = undefined;
        var fw = std.Io.File.stdout().writerStreaming(io, &buf);
        const w = &fw.interface;
        try ascii_printer.print(cfg, w);
        try w.flush();
    }

    if (res.args.@"live-ranges" != 0) {
        var buf: [4096]u8 = undefined;
        var fw = std.Io.File.stdout().writerStreaming(io, &buf);
        const w = &fw.interface;
        try live_ranges_printer.print(cfg, gpa, w);
        try w.flush();
    }

    if (res.args.regalloc) |num_regs| {
        var buf: [4096]u8 = undefined;
        var fw = std.Io.File.stdout().writerStreaming(io, &buf);
        const w = &fw.interface;
        try allocation_printer.print(cfg, gpa, num_regs, w);
        try w.flush();
    }

    if (res.args.@"dump-iseq" != 0) {
        var buf: [4096]u8 = undefined;
        var fw = std.Io.File.stdout().writerStreaming(io, &buf);
        const w = &fw.interface;
        try vm_interp.dump(gpa, cfg, w);
        try w.flush();
    }

    if (res.args.cfg) |format| {
        var buf: [4096]u8 = undefined;
        var fw = std.Io.File.stdout().writerStreaming(io, &buf);
        const w = &fw.interface;
        switch (format) {
            .iongraph => try IonGraph.print(cfg, gpa, w),
            .ascii => try ascii_printer.print(cfg, w),
        }
        try w.flush();
    }

    return;
}

fn runMain(io: std.Io, gpa: std.mem.Allocator, iter: *std.process.Args.Iterator) !void {
    const params = comptime clap.parseParamsComptime(
        \\-h, --help  Display this help and exit.
        \\<str>       Ruby file to run
        \\
    );

    var diag = clap.Diagnostic{};
    var res = clap.parseEx(clap.Help, &params, clap.parsers.default, iter, .{ .diagnostic = &diag, .allocator = gpa }) catch |err| {
        try diag.reportToFile(io, .stderr(), err);
        return err;
    };
    defer res.deinit();

    if (res.args.help != 0)
        return clap.helpToFile(io, .stderr(), clap.Help, &params, .{});

    const path = res.positionals[0] orelse return error.MissingFile;

    // The source text, parse tree and HIR all die together the moment the ISeq exists,
    // so they go in an arena. The ISeq does not: it is a GC-managed object in the VM's
    // own heap, reclaimed with it.
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();

    const globals = try g.Globals.init(gpa);
    defer globals.deinit(gpa);

    const cfg = try compileFile(io, arena.allocator(), path, globals);
    defer cfg.deinit();

    // The VM comes first now: an ISeq is allocated in its heap and its literals are
    // Ruby Strings, so there is nothing to encode into until the runtime is booted.
    const vm = try vm_interp.VM.init(gpa);
    defer vm.deinit(gpa);

    // The Ruby-implemented part of the core library, before any user code runs.
    try builtins.load(gpa, vm);

    // No handle needed between here and `eval`: nothing allocates in between, and
    // `eval`'s first act is to put the sequence in a control frame, which is what roots
    // it for the rest of the run.
    const iseq = try vm_interp.encode(gpa, vm.rt, cfg);

    const result = vm.eval(iseq) catch |err| {
        var ebuf: [512]u8 = undefined;
        var efw = std.Io.File.stderr().writerStreaming(io, &ebuf);
        const ew = &efw.interface;
        // An uncaught exception is the program running correctly and raising, not
        // prizm failing to run it, so it gets Ruby's report rather than "cannot run".
        if (err == error.RubyException) {
            try showUncaught(ew, vm.rt, path);
        } else {
            try ew.print("prizm: cannot run {s}: {s}\n", .{ path, whyEvalStopped(err) });
        }
        try ew.flush();
        // Exit rather than return the error: propagating it out of `main` prints a Zig
        // stack trace through the VM's dispatch loop, which describes prizm's internals
        // to someone who asked about their Ruby program. The status is still nonzero.
        std.process.exit(1);
    };

    // `writerStreaming`, not `writer`: the latter prefers *positional* writes, which for a
    // stdout redirected to a regular file means writing at offset 0 and ignoring the file
    // offset the shell set up — two prizm runs appending to one file overwrite each other.
    var buf: [4096]u8 = undefined;
    var fw = std.Io.File.stdout().writerStreaming(io, &buf);
    const w = &fw.interface;
    // Before `vm.deinit`, which takes the collector and every cell in it down with it —
    // a heap result is a pointer into that heap and printing it afterwards reads freed
    // memory. `puts` has no output sink yet, so this value is the entire output of a run.
    try showResult(w, vm.rt, result);
    try w.flush();
}

/// Report an exception that reached the top of the program: CRuby's
/// `path: message (Class)`, minus the line and frame a backtrace would supply.
///
/// Reads `rt.errinfo`, which is where a raise leaves the object and where it stays
/// until something clears it. Defensive about the shape only because `errinfo` is a
/// plain field: nothing but a raise writes it, but nothing enforces that either.
fn showUncaught(w: *std.Io.Writer, rt: *const Runtime, path: []const u8) !void {
    const exc = rt.errinfo;
    if (!rt.isExceptionInstance(exc)) {
        return w.print("prizm: cannot run {s}: it raised, but left no exception behind\n", .{path});
    }
    const name = object.headerOf(exc).class.cast(RClass).class2name();
    const msg = exc.cast(RException).message;
    if (msg.isHeapObject()) {
        return w.print("{s}: {s} ({s})\n", .{ path, msg.cast(RString).slice(), name });
    }
    return w.print("{s}: {s} ({s})\n", .{ path, name, name });
}

/// One sentence per way `VM.eval` can give up, so hitting a limit of the VM reads as a
/// limit and not as a Zig stack trace. Exhaustive on purpose: a new `VM.Error` case
/// should not compile until it has a sentence here.
fn whyEvalStopped(err: vm_interp.VM.Error) []const u8 {
    return switch (err) {
        error.UnknownBuiltin => "it calls a method no class along the receiver's ancestry defines — `puts` and every multi-character operator are still missing",
        error.WrongNumberOfArguments => "it calls a method with the wrong number of arguments",
        error.NotImplemented => "it needs something the VM does not have yet: a Ruby-defined method, a Bignum, or division by zero",
        error.TypeMismatch => "it applies a Fixnum operator to something that is not a Fixnum, or calls `new` on a class with no allocator",
        error.InvalidOpcode => "it encoded to a word that is not an instruction — a compiler bug, not a problem with the program",
        error.EmptyISeq => "it compiled to no instructions at all",
        error.StackOverflow => "it nested too deeply — out of value stack",
        error.NameError => "it reads a constant nothing has defined",
        error.NotAClass => "it opens a class body on a constant that is not a class, or under something that is not a class or module",
        error.NotAModule => "it opens a module body on a constant that is not a module",
        error.SuperClassMismatch => "it reopens a class with an explicit superclass different from the one it already has",
        error.SuperClassMustBeAClass => "it names a superclass expression that is not a class",
        error.NoBlockGiven => "it yields in a method that was called without a block",
        error.OutOfMemory => "the process ran out of memory",
        error.RubyException => "it raised an exception nothing rescued",
    };
}

/// Write the value a program evaluated to, on a line of its own.
fn showResult(w: *std.Io.Writer, rt: *const Runtime, value: Value) !void {
    try showValue(w, rt, value);
    try w.writeAll("\n");
}

/// Render one `Value`.
///
/// Not named `inspect` or `to_s`, and not reachable from Ruby: those are methods, they
/// belong to the object model, and they dispatch through a method table none of which
/// exists yet. This is a window on a `Value` for the person running `prizm run`, to be
/// replaced by the real thing rather than grown into it.
/// `rt` is here only for the symbol table: a symbol's word carries an id, and the name
/// it stands for lives off-heap in the runtime.
fn showValue(w: *std.Io.Writer, rt: *const Runtime, value: Value) !void {
    // Fixnums first: it is the one case that is a bit pattern rather than a distinct
    // word, and the common one.
    if (value.isFixnum()) return w.print("{d}", .{value.toInt()});
    if (value.isSymbol()) return w.print(":{s}", .{rt.symbols.nameOf(value.toSymbolId())});

    if (value.isHeapObject()) {
        switch (object.headerOf(value).bits.layout) {
            .string => return w.print("\"{s}\"", .{value.cast(RString).slice()}),
            // A class prints as its name, which is what `Class#to_s` does. Anonymous
            // classes (`Class.new`) have no name yet and nothing creates one.
            //.class => return w.writeAll(value.cast(RClass).name),
            .class => return w.writeAll(value.cast(RClass).class2name()),
            .module => return w.writeAll(value.cast(RClass).class2name()),
            // Never a result either: an iclass lives inside a superclass chain, and no
            // lookup hands one back. CRuby prints it the same way, for the same reason.
            .iclass => return w.print("#<IClass:{s}>", .{
                object.headerOf(value).class.cast(RClass).class2name(),
            }),
            .array => {
                try w.writeAll("[");
                for (value.cast(RArray).slice(), 0..) |elem, i| {
                    if (i > 0) try w.writeAll(", ");
                    try showValue(w, rt, elem);
                }
                return w.writeAll("]");
            },
            // `#<RuntimeError: boom>`, CRuby's `Exception#inspect` shape. The one
            // heap object here that a person is likely to see the *inside* of, since
            // an unhandled raise prints through this.
            .exception => {
                const exc = value.cast(RException);
                try w.print("#<{s}", .{object.headerOf(value).class.cast(RClass).class2name()});
                if (exc.message.isHeapObject()) {
                    try w.print(": {s}", .{exc.message.cast(RString).slice()});
                }
                return w.writeAll(">");
            },
            // Never a result: a buffer is an implementation detail of the array holding
            // it, and no `Value` the VM puts in a register points at one.
            .array_buffer => return w.writeAll("#<ArrayBuffer>"),
            .const_table => return w.writeAll("#<ConstTable>"),
            .hash => return w.writeAll("#<Hash>"),
            .st_hash => return w.writeAll("#<StHash>"),
            .method => return w.writeAll("#<Method>"),
            // The one layout whose interesting part is its class: every instance of
            // every ordinary class shares it, so `#<Object>` and `#<Foo>` are the same
            // arm. Real `inspect` adds an address and the ivars; there are no ivars yet.
            .object => return w.print("#<{s}>", .{object.headerOf(value).class.cast(RClass).class2name()}),
            // Never a result either: an ISeq is bytecode, reached from a control
            // frame or (later) a method table, never from a register.
            .iseq => return w.writeAll("#<ISeq>"),
            // A cref does sit in a register — `%cref` is an ordinary operand — but it
            // is never what an expression evaluates to, because no Ruby syntax names it.
            .cref => return w.writeAll("#<CRef>"),
            // A block *can* be a result (`def m(&b); b; end`); prints Proc-ish
            // until Proc exists.
            .block => return w.writeAll("#<Block>"),
        }
    }

    return switch (value) {
        .qnil => w.writeAll("nil"),
        .qtrue => w.writeAll("true"),
        .qfalse => w.writeAll("false"),
        // Both of these mean the VM left a slot unset and the `leave` read it anyway,
        // which is worth seeing as itself rather than printed as nil.
        .qundef => w.writeAll("(undef)"),
        else => if (value == Value.absent)
            w.writeAll("(absent)")
        else
            w.print("(unknown value 0x{x})", .{value.raw()}),
    };
}

fn compileFile(io: std.Io, alloc: std.mem.Allocator, path: []const u8, globals: *g.Globals) !*Function {
    const src = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .unlimited);

    // Parse the file
    const parser = try prism.Prism.newParserCtx(alloc);
    parser.init(src, src.len, null);
    defer parser.deinit();

    const root_node = parser.parse();
    defer parser.nodeDestroy(root_node);

    var scope_node = try prism.pmNewScopeNode(root_node);

    // Compile the parse tree
    const cc = try Compiler.init(alloc, globals, parser);
    defer cc.deinit(alloc);

    return try cc.compile(&scope_node);
}

test {
    _ = @import("value.zig");
    _ = @import("object.zig");
    _ = @import("string.zig");
    _ = @import("class.zig");
    _ = @import("array.zig");
    _ = @import("method.zig");
    _ = @import("iseq.zig");
    _ = @import("symbol.zig");
    _ = @import("hash.zig");
    _ = @import("utils/parcopy.zig");
    _ = @import("backends/regalloc.zig");
    _ = @import("backends/vm/lir.zig");
    _ = @import("backends/vm/interpreter.zig");
    _ = @import("builtins.zig");
    // The Zig collector's own tests assert reclamation against its sweep list and
    // cell count, neither of which MMTk has. `gc.zig` selects the backend, so under
    // `-Dgc=mmtk` the dummy collector is never referenced; this line pulls its tests
    // into the default (`.zig`) build, where they apply.
    if (build_options.gc_backend == .zig) _ = @import("gc/dummy.zig");
    // MMTk-specific tests (real SemiSpace reclamation) exist only under -Dgc=mmtk;
    // the import stays out of the default binary so it needs no Rust toolchain.
    if (build_options.gc_backend == .mmtk) _ = @import("gc/mmtk_test.zig");
    @import("std").testing.refAllDecls(@This());
}
