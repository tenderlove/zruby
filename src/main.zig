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
        \\-h, --help        Display this help and exit.
        \\--hir             Show the high-level IR (HIR).
        \\--live-ranges     Show the HIR CFG with live-range columns.
        \\--regalloc <NUM>  Allocate NUM registers and show the assignments.
        \\--cfg <FORMAT>    Show the HIR CFG in the given format (iongraph or ascii).
        \\--lir             Show the low-level IR (LIR), disassembled from the encoded ISeq.
        \\<str>             Ruby file to compile.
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

    // Each flag is one view of the same compiled function; they are independent,
    // so passing several prints several. `emit` owns the writer plumbing.
    if (res.args.hir != 0) try emit(io, ascii_printer.print, .{cfg});
    if (res.args.@"live-ranges" != 0) try emit(io, live_ranges_printer.print, .{ cfg, gpa });
    if (res.args.regalloc) |num_regs| try emit(io, allocation_printer.print, .{ cfg, gpa, num_regs });
    if (res.args.lir != 0) try emit(io, vm_interp.dump, .{ gpa, cfg });
    if (res.args.cfg) |format| switch (format) {
        .iongraph => try emit(io, IonGraph.print, .{ cfg, gpa }),
        .ascii => try emit(io, ascii_printer.print, .{cfg}),
    };
}

/// Run one printer against stdout: set up a buffered writer, call `print_fn`
/// with `args` followed by that writer, then flush. Every `compile` output flag
/// is one of these rather than five lines of identical writer plumbing. The
/// printers all take their `*std.Io.Writer` last, which is what lets this append
/// it uniformly.
fn emit(io: std.Io, comptime print_fn: anytype, args: anytype) !void {
    var buf: [4096]u8 = undefined;
    var fw = std.Io.File.stdout().writerStreaming(io, &buf);
    const w = &fw.interface;
    try @call(.auto, print_fn, args ++ .{w});
    try w.flush();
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
    showResult(w, vm.rt, result) catch |err| {
        // Rendering runs Ruby (`inspect`), which can itself raise; report that like
        // any other uncaught exception rather than as a prizm failure.
        if (err != error.RubyException) return err;
        var ebuf: [512]u8 = undefined;
        var efw = std.Io.File.stderr().writerStreaming(io, &ebuf);
        const ew = &efw.interface;
        try showUncaught(ew, vm.rt, path);
        try ew.flush();
        std.process.exit(1);
    };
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
        error.NotImplemented => "it needs something the VM does not have yet: a Ruby-defined method, a Bignum, or division by zero",
        error.InvalidOpcode => "it encoded to a word that is not an instruction — a compiler bug, not a problem with the program",
        error.EmptyISeq => "it compiled to no instructions at all",
        error.OutOfMemory => "the process ran out of memory",
        error.RubyException => "it raised an exception nothing rescued",
    };
}

/// Render the value a program evaluated to, on a line of its own — the way a REPL
/// does, by dispatching `inspect` through the object model and printing the String
/// it returns. (Superseded the old ad-hoc `showValue` window into a `Value`.)
fn showResult(w: *std.Io.Writer, rt: *Runtime, value: Value) !void {
    assertReturnable(value);
    const shown = try rt.callRuby(value, "inspect", &.{});
    // `inspect` is expected to hand back a String.
    std.debug.assert(object.isString(shown));
    try w.writeAll(shown.cast(RString).slice());
    try w.writeAll("\n");
}

/// The value a program evaluates to must be a real Ruby object — never one of the
/// VM's own internals: the `absent`/`qundef` sentinels, or a heap layout that only
/// exists inside the machinery (an iclass in a superclass chain, an array's backing
/// buffer, an ISeq, a CRef, …). No Ruby expression names any of these, so one
/// reaching here is a VM bug rather than something to render — hence the assert.
fn assertReturnable(value: Value) void {
    std.debug.assert(!value.isAbsent());
    std.debug.assert(value != Value.qundef);
    if (value.isHeapObject()) {
        std.debug.assert(switch (object.headerOf(value).bits.layout) {
            .string, .class, .module, .array, .exception, .hash, .object, .block => true,
            .iclass, .array_buffer, .const_table, .st_hash, .method, .iseq, .cref => false,
        });
    }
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
    _ = @import("frontend/memory_ssa.zig");
    _ = @import("frontend/heap_ssa.zig");
    _ = @import("sprintf.zig");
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
