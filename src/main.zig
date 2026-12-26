const std = @import("std");
const prism = @import("frontend/prism.zig");
const Compiler = @import("frontend/compiler.zig").Compiler;
const VM = @import("backends/vm/interpreter.zig").VM;
const Process = @import("process.zig").Process;
const function_mod = @import("frontend/function.zig");
const IonGraph = @import("printers/iongraph.zig").IonGraph;
const ascii_printer = @import("printers/ascii.zig");
const live_ranges_printer = @import("printers/live_ranges.zig");
const allocation_printer = @import("printers/allocation.zig");
const Function = function_mod.Function;
const Allocator = std.mem.Allocator;
const clap = @import("clap");
const vm_interp = @import("backends/vm/interpreter.zig");
const builtins = @import("builtins.zig");
const RString = @import("string.zig").RString;
const RClass = @import("class.zig").RClass;
const object = @import("object.zig");
const RException = @import("exception.zig").RException;
const RISeq = @import("iseq.zig").RISeq;
const ArrayBuffer = @import("array.zig").ArrayBuffer;
const RArray = @import("array.zig").RArray;
const Value = @import("value.zig").Value;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const version = @import("version.zig");
const build_options = @import("build_options");
const load = @import("load.zig");
const symbol = @import("symbol.zig");
const Gc = @import("gc.zig").Gc;
const signal = @import("signal.zig");
const SymbolTable = symbol.SymbolTable;
const Profiler = @import("profiler.zig").Profiler;
const profile_server = @import("utils/profile_server.zig");
const fmt = @import("fmt/fmt.zig");

const SubCommands = enum {
    run,
    profile,
    compile,
    fmt,
    install,
    add,
    exec,
};

const main_parsers = .{
    .command = clap.parsers.enumeration(SubCommands),
};

/// Only a Debug build boots exactly what the tests boot (`primitive.test_builtins`),
/// so only its dump is the list `src/builtin_symbols.txt` should hold.
const dump_symbols = @import("builtin").mode == .debug;

const main_params = clap.parseParamsComptime(
    \\-h, --help    Display this help and exit
    \\-v, --version Print the version and exit
    \\
++ (if (dump_symbols) "--dump-symbols Boot, then print every interned symbol, one per line\n" else "") ++
    \\<command>
    \\
);

const MainArgs = clap.ResultEx(clap.Help, &main_params, main_parsers);

pub fn main(init: std.process.Init) !void {
    Gc.ensureInit();

    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();

    var iter = try init.minimal.args.iterateAllocator(init.gpa);
    defer iter.deinit();

    _ = iter.next();

    var peek = iter;
    if (peek.next()) |first| {
        const is_subcommand = std.meta.stringToEnum(SubCommands, first) != null;
        const is_top_flag = std.mem.eql(u8, first, "-h") or
            std.mem.eql(u8, first, "--help") or
            std.mem.eql(u8, first, "--version") or
            (dump_symbols and std.mem.eql(u8, first, "--dump-symbols")) or
            ((std.mem.eql(u8, first, "-v") or std.mem.eql(u8, first, "-vv")) and peek.next() == null);
        if (!is_subcommand and !is_top_flag) {
            return runMain(init.io, init.gpa, init.minimal.environ, &iter, null, false);
        }
    }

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

    // `zruby -v` / `zruby --version`: print the banner and exit. At the top level
    // there is no program to run (those live under `run`), so this matches both
    // `ruby --version` and `ruby -v` with no script. To print the banner *and* run
    // with `$VERBOSE` on, `run` takes its own `-v` (see `runMain`). The same string
    // is `RUBY_DESCRIPTION` in-language.
    if (res.args.version != 0) {
        // Like `ruby -v`, a bad `RUBYOPT` is an error even here.
        var rubyopt = try RubyOpt.parseOrExit(init.io, init.gpa, init.minimal.environ, false);
        rubyopt.deinit(init.gpa);
        return printVersion(init.io, res.args.version >= 2);
    }

    if (comptime dump_symbols) {
        if (res.args.@"dump-symbols" != 0)
            return dumpSymbols(init.io, init.gpa, init.minimal.environ);
    }

    const command = res.positionals[0] orelse return error.MissingCommand;
    switch (command) {
        .run => try runMain(init.io, init.gpa, init.minimal.environ, &iter, null, false),
        .profile => try runMain(init.io, init.gpa, init.minimal.environ, &iter, null, true),
        .compile => try runCompile(init.io, init.gpa, init.minimal.environ, &iter),
        .fmt => try runFmt(init.io, init.gpa, &iter),
        .install, .add, .exec => try runMain(init.io, init.gpa, init.minimal.environ, &iter, @tagName(command), false),
    }
}

/// `zruby fmt`: rewrite each file in place in Standard's style. With no
/// files, formats stdin to stdout.
fn runFmt(io: std.Io, gpa: std.mem.Allocator, iter: *std.process.Args.Iterator) !void {
    const params = comptime clap.parseParamsComptime(
        \\-h, --help   Display this help and exit.
        \\-n, --dry-run Print the formatted files instead of rewriting them.
        \\--check      Print the files that would change, and exit 1 if any would.
        \\--verify     Check the formatter itself: the output parses back to the tree
        \\             it printed. Prints each file where it doesn't.
        \\--tlo        Formatting only (none of Standard's code rewrites), and drop
        \\             the parentheses around def parameters and on calls in
        \\             statement position.
        \\--rails      Format in the style Rails apps use (rubocop-rails-omakase).
        \\--rails-core Format in the Rails framework's own style.
        \\<str>...     Ruby files or directories to format in place.
        \\
    );
    var diag = clap.Diagnostic{};
    var res = clap.parseEx(clap.Help, &params, .{ .str = clap.parsers.string }, iter, .{ .diagnostic = &diag, .allocator = gpa }) catch |err| {
        try diag.reportToFile(io, .stderr(), err);
        return err;
    };
    defer res.deinit();
    if (res.args.help != 0) return clap.helpToFile(io, .stderr(), clap.Help, &params, .{});

    const options: fmt.Options = .{
        .tlo = res.args.tlo != 0,
        .style = if (res.args.@"rails-core" != 0) .rails_core else if (res.args.rails != 0) .rails else .standard,
    };
    if (options.tlo and options.style != .standard) {
        var b: [128]u8 = undefined;
        var w = std.Io.File.stderr().writerStreaming(io, &b);
        try w.interface.writeAll("zruby fmt: --tlo and the Rails styles disagree about def parentheses; pick one\n");
        try w.interface.flush();
        std.process.exit(2);
    }
    var obuf: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &obuf);
    defer out.interface.flush() catch {};
    var ebuf: [512]u8 = undefined;
    var err_out = std.Io.File.stderr().writerStreaming(io, &ebuf);
    defer err_out.interface.flush() catch {};

    if (res.positionals[0].len == 0) {
        var ibuf: [4096]u8 = undefined;
        var in = std.Io.File.stdin().readerStreaming(io, &ibuf);
        const src = try in.interface.allocRemaining(gpa, .unlimited);
        defer gpa.free(src);
        const formatted = fmt.format(gpa, src, options) catch |err| switch (err) {
            error.SyntaxError, error.RewriteBroke => {
                try err_out.interface.writeAll(if (err == error.SyntaxError) "zruby fmt: <stdin>: syntax error\n" else "zruby fmt: <stdin>: a formatting rule broke the code (a zruby fmt bug)\n");
                try err_out.interface.flush();
                std.process.exit(1);
            },
            else => return err,
        };
        defer gpa.free(formatted);
        try out.interface.writeAll(formatted);
        return;
    }

    var files: std.ArrayList([]const u8) = .empty;
    defer {
        for (files.items) |p| gpa.free(p);
        files.deinit(gpa);
    }
    for (res.positionals[0]) |arg| try collectFmtFiles(io, gpa, arg, &files);

    var failed = false;
    var changed = false;
    for (files.items) |path| {
        const src = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited);
        defer gpa.free(src);
        if (res.args.verify != 0) {
            const problem = fmt.verify(gpa, src, options) catch |err| switch (err) {
                error.SyntaxError => continue,
                else => return err,
            };
            if (problem) |msg| {
                defer gpa.free(msg);
                try out.interface.print("{s}: {s}\n", .{ path, msg });
                changed = true;
            }
            continue;
        }
        const formatted = fmt.format(gpa, src, options) catch |err| switch (err) {
            error.SyntaxError => {
                try err_out.interface.print("zruby fmt: {s}: syntax error\n", .{path});
                failed = true;
                continue;
            },
            error.RewriteBroke => {
                try err_out.interface.print("zruby fmt: {s}: a formatting rule broke the code (a zruby fmt bug); left unchanged\n", .{path});
                failed = true;
                continue;
            },
            else => return err,
        };
        defer gpa.free(formatted);
        const differs = !std.mem.eql(u8, src, formatted);
        if (res.args.check != 0) {
            if (differs) try out.interface.print("{s}\n", .{path});
            changed = changed or differs;
        } else if (res.args.@"dry-run" != 0) {
            try out.interface.writeAll(formatted);
        } else if (differs) {
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = formatted });
        }
    }
    if (failed or changed) {
        try out.interface.flush();
        try err_out.interface.flush();
        std.process.exit(1);
    }
}

fn collectFmtFiles(io: std.Io, gpa: std.mem.Allocator, arg: []const u8, out: *std.ArrayList([]const u8)) !void {
    const stat = try std.Io.Dir.cwd().statFile(io, arg, .{});
    if (stat.kind != .directory) {
        try out.append(gpa, try gpa.dupe(u8, arg));
        return;
    }
    var dir = try std.Io.Dir.cwd().openDir(io, arg, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walkSelectively(gpa);
    defer walker.deinit(io);
    const start = out.items.len;
    const prefix = std.mem.trimEnd(u8, arg, "/");
    const dot = std.mem.eql(u8, prefix, ".");
    while (try walker.next(io)) |entry| {
        switch (entry.kind) {
            .directory => {
                if (!skipFmtDir(entry.basename)) try walker.enter(io, entry);
            },
            .file => if (isRubyFile(entry.basename)) {
                const full = if (dot)
                    try gpa.dupe(u8, entry.path)
                else
                    try std.fmt.allocPrint(gpa, "{s}/{s}", .{ prefix, entry.path });
                try out.append(gpa, full);
            },
            else => {},
        }
    }
    std.mem.sort([]const u8, out.items[start..], {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
}

fn skipFmtDir(name: []const u8) bool {
    if (name.len == 0 or name[0] == '.') return true;
    for ([_][]const u8{ "vendor", "node_modules", "tmp", "zig-out", "zig-pkg" }) |skip| {
        if (std.mem.eql(u8, name, skip)) return true;
    }
    return false;
}

fn isRubyFile(name: []const u8) bool {
    for ([_][]const u8{ ".rb", ".rake", ".gemspec", ".ru" }) |ext| {
        if (std.mem.endsWith(u8, name, ext)) return true;
    }
    for ([_][]const u8{ "Gemfile", "Rakefile" }) |exact| {
        if (std.mem.eql(u8, name, exact)) return true;
    }
    return false;
}

const CfgFormat = enum { iongraph, ascii };

fn runCompile(io: std.Io, gpa: std.mem.Allocator, environ: std.process.Environ, iter: *std.process.Args.Iterator) !void {
    const params = comptime clap.parseParamsComptime(
        \\-h, --help        Display this help and exit.
        \\--parse           Print the Prism AST and exit, without compiling.
        \\--hir             Show the high-level IR (HIR).
        \\--memory-ssa      Annotate the HIR views (--hir / --cfg ascii) with their MemorySSA.
        \\--types           Annotate the HIR views (--hir / --cfg ascii) with each value's type.
        \\--live-ranges     Show the HIR CFG with live-range columns.
        \\--regalloc <NUM>  Allocate NUM registers and show the assignments.
        \\--cfg <FORMAT>    Show the HIR CFG in the given format (iongraph or ascii).
        \\--lir             Show the low-level IR (LIR), disassembled from the encoded ISeq.
        \\--origins         Add a source position column to the views above that carry one.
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

    // Just the parse tree: no VM, no compile, and any other view is ignored. So it
    // works on a program the compiler can't handle yet.
    if (res.args.parse != 0) return emit(io, prism.printAst, .{ gpa, src });

    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();

    const alloc = arena.allocator();

    // Each flag is one view of the same compiled function; they are independent,
    // so passing several prints several. `emit` owns the writer plumbing.
    //
    // `--origins` is a modifier rather than a view of its own: the positions belong
    // beside the instructions they came from, and a separate flag per view meant two
    // dumps that differed by one column. The two printers stay separate entry points
    // because `emit` takes its function at comptime.
    const origins = res.args.origins != 0;
    const memory_ssa = res.args.@"memory-ssa" != 0;
    const types = res.args.types != 0;

    // `--memory-ssa` and `--origins` are both modifiers of the HIR text views —
    // they annotate `--hir` / `--cfg ascii`, they are not views of their own.
    // MemorySSA in particular is keyed to HIR instructions and has no meaning
    // for the LIR, so a lone `--memory-ssa` (e.g. `--lir --memory-ssa`) is a
    // mistake worth flagging rather than silently dropping.
    const hir_text = res.args.hir != 0 or
        (if (res.args.cfg) |f| f == .ascii else false);
    if ((memory_ssa or types) and !hir_text) {
        var ebuf: [256]u8 = undefined;
        var efw = std.Io.File.stderr().writerStreaming(io, &ebuf);
        try efw.interface.print("zruby: --{s} annotates --hir (or --cfg ascii); pass one of those too\n", .{if (memory_ssa) "memory-ssa" else "types"});
        try efw.interface.flush();
        // Exit rather than return the error, matching the run path: propagating it
        // out of `main` would print a Zig stack trace over a plain usage mistake.
        std.process.exit(1);
    }

    const proc = try Process.initWithEnviron(alloc, io, environ);
    const ascii_opts = ascii_printer.Options{ .origins = origins, .memory_ssa = memory_ssa, .types = types };

    if (res.args.hir != 0 or res.args.@"live-ranges" != 0 or res.args.regalloc != 0) {
        const cfg = try compileCFGOrExit(io, proc, alloc, src, path, false);

        if (res.args.hir != 0) try emit(io, ascii_printer.printHir, .{ cfg, gpa, ascii_opts });
        if (res.args.@"live-ranges" != 0) try emit(io, live_ranges_printer.print, .{ cfg, gpa });
        if (res.args.regalloc) |num_regs| try emit(io, allocation_printer.print, .{ cfg, gpa, num_regs });
    }
    if (res.args.lir != 0) {
        const iseq = proc.compileStringWithPath(alloc, path, src) catch |err| switch (err) {
            error.RubyException => {
                const rt = proc.runtime();
                var out: std.Io.Writer.Allocating = .init(rt.mem);
                defer out.deinit();
                showUncaught(&out.writer, rt.ec().errinfo, &rt.shared.symbols, path) catch {};
                var ebuf: [512]u8 = undefined;
                var efw = std.Io.File.stderr().writerStreaming(io, &ebuf);
                efw.interface.writeAll(out.written()) catch {};
                efw.interface.flush() catch {};
                std.process.exit(1);
            },
            else => return err,
        };
        if (origins) {
            try emit(io, vm_interp.dumpOrigins, .{ gpa, proc.runtime(), iseq });
        } else {
            try emit(io, vm_interp.dump, .{ gpa, proc.runtime(), iseq });
        }
    }

    if (res.args.cfg) |format| {
        // iongraph steps through the passes; the ascii view is the finished graph.
        const cfg = try compileCFGOrExit(io, proc, alloc, src, path, format == .iongraph);
        switch (format) {
            .iongraph => try emit(io, IonGraph.print, .{ cfg, gpa }),
            // The same printer `--hir` uses, so it takes the same modifiers.
            .ascii => try emit(io, ascii_printer.printHir, .{ cfg, gpa, ascii_opts }),
        }
    }
}

fn compileCFGOrExit(io: std.Io, proc: *Process, alloc: std.mem.Allocator, src: []const u8, path: []const u8, record_passes: bool) !*Function {
    var message: ?[]const u8 = null;
    return proc.compileCFGReporting(alloc, src, path, &message, record_passes) catch |err| switch (err) {
        error.SyntaxError, error.TypeError, error.NotImplementedError => {
            var ebuf: [512]u8 = undefined;
            var efw = std.Io.File.stderr().writerStreaming(io, &ebuf);
            efw.interface.print("{s}\n", .{message orelse @errorName(err)}) catch {};
            efw.interface.flush() catch {};
            std.process.exit(1);
        },
        else => return err,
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

/// Print the one-line version banner (`RUBY_DESCRIPTION`) to stdout. Shared by the
/// top-level `--version` and `run`'s `-v`, which both emit exactly this line.
/// `zruby --dump-symbols > src/builtin_symbols.txt` rebuilds the names
/// `symbol.zig` compiles in.
fn dumpSymbols(io: std.Io, gpa: std.mem.Allocator, environ: std.process.Environ) !void {
    const proc = try Process.initWithEnviron(gpa, io, environ);
    defer proc.deinit(gpa);
    var buf: [4096]u8 = undefined;
    var fw = std.Io.File.stdout().writerStreaming(io, &buf);
    const w = &fw.interface;
    const symbols = &proc.runtime().shared.symbols;
    for (0..symbols.staticCount()) |i| {
        try w.writeAll(symbols.nameOf(symbols.staticIdAt(i)));
        try w.writeAll("\n");
    }
    try w.flush();
}

fn printVersion(io: std.Io, verbose: bool) !void {
    var buf: [256]u8 = undefined;
    var fw = std.Io.File.stdout().writerStreaming(io, &buf);
    const w = &fw.interface;
    try w.writeAll(if (verbose) version.verbose_description else version.description);
    try w.writeAll("\n");
    try w.flush();
}

fn applyFeatureList(rt: *Runtime, gems_enabled: *bool, list: []const u8, enabled: bool) void {
    var feat_it = std.mem.splitScalar(u8, list, ',');
    while (feat_it.next()) |feat| {
        if (std.mem.eql(u8, feat, "frozen-string-literal") or std.mem.eql(u8, feat, "frozen_string_literal")) {
            rt.frozen_string_literal = enabled;
        } else if (std.mem.eql(u8, feat, "gems") or std.mem.eql(u8, feat, "gem")) {
            gems_enabled.* = enabled;
        } else if (std.mem.eql(u8, feat, "all")) {
            rt.frozen_string_literal = enabled;
            gems_enabled.* = enabled;
        }
    }
}

fn takesSeparateValue(arg: []const u8, comptime profile: bool) bool {
    if (std.mem.startsWith(u8, arg, "--")) {
        if (std.mem.eql(u8, arg, "--eval") or
            std.mem.eql(u8, arg, "--enable") or
            std.mem.eql(u8, arg, "--disable")) return true;
        return profile and (std.mem.eql(u8, arg, "--out") or
            std.mem.eql(u8, arg, "--interval") or
            std.mem.eql(u8, arg, "--top"));
    }
    for (arg[1..], 1..) |ch, i| {
        if (!profile and ch == 'i') return false;
        const takes = switch (ch) {
            'e', 'r', 'I', 'W' => true,
            'o', 'i', 'n' => profile,
            else => false,
        };
        if (takes) return i == arg.len - 1;
    }
    return false;
}

/// The switches in `RUBYOPT`, which apply to every program as if they came before the
/// command line's: the command line's own `-w`/`-W`/`--enable`/`--disable` win over
/// them, and their `-I` directories and `-r` libraries come after the command line's.
const RubyOpt = struct {
    requires: std.ArrayList([]const u8) = .empty,
    includes: std.ArrayList([]const u8) = .empty,
    /// `--enable`/`--disable` feature lists, in order.
    features: std.ArrayList(struct { list: []const u8, enabled: bool }) = .empty,
    /// What the last `-v`/`-w`/`-W` set `$VERBOSE` to.
    verbose: ?Value = null,
    /// A `-v`: print the version banner.
    banner: bool = false,

    const ParseError = error{ InvalidSwitch, UnsupportedSwitch, OutOfMemory };

    /// Splits `text` on whitespace, the way CRuby does (there is no quoting), and
    /// reads the switches CRuby allows in `RUBYOPT`. On an error `bad` is the switch.
    fn parse(gpa: Allocator, text: []const u8, bad: *[]const u8) ParseError!RubyOpt {
        var opt: RubyOpt = .{};
        errdefer opt.deinit(gpa);
        var words = std.mem.tokenizeAny(u8, text, " \t\n\r\x0b\x0c");
        while (words.next()) |word| {
            bad.* = word;
            if (std.mem.startsWith(u8, word, "--")) {
                try opt.long(gpa, word, &words);
                continue;
            }
            // A word without its dash is read as switches anyway.
            const sw = if (word[0] == '-') word[1..] else word;
            var i: usize = 0;
            while (i < sw.len) : (i += 1) switch (sw[i]) {
                'r', 'I' => {
                    // The value is the rest of the word or, failing that, the next word.
                    // A trailing `-r` with nothing after it is ignored, as in CRuby.
                    const rest = sw[i + 1 ..];
                    const value = if (rest.len != 0) rest else words.next() orelse break;
                    try (if (sw[i] == 'r') &opt.requires else &opt.includes).append(gpa, value);
                    break;
                },
                'W' => {
                    const level = sw[i + 1 ..];
                    // `-W:category` sets a warning category, which ZRuby ignores.
                    if (level.len != 0 and level[0] == ':') break;
                    opt.verbose = if (level.len == 0 or std.mem.eql(u8, level, "2"))
                        Value.qtrue
                    else if (std.mem.eql(u8, level, "1"))
                        Value.qfalse
                    else if (std.mem.eql(u8, level, "0"))
                        Value.qnil
                    else
                        return error.InvalidSwitch;
                    break;
                },
                'w' => opt.verbose = Value.qtrue,
                'v' => {
                    opt.verbose = Value.qtrue;
                    opt.banner = true;
                },
                // Allowed in `RUBYOPT` by CRuby, but not options ZRuby has.
                'd', 'E', 'K', 'U' => {
                    bad.* = sw[i .. i + 1];
                    return error.UnsupportedSwitch;
                },
                else => {
                    bad.* = sw[i .. i + 1];
                    return error.InvalidSwitch;
                },
            };
        }
        return opt;
    }

    /// `RUBYOPT`'s switches, or with `off`, none. A bad switch ends the process, as
    /// in CRuby.
    fn parseOrExit(io: std.Io, gpa: Allocator, environ: std.process.Environ, off: bool) !RubyOpt {
        var bad: []const u8 = "";
        return parse(gpa, if (off) "" else environ.getPosix("RUBYOPT") orelse "", &bad) catch |err| {
            if (err == error.OutOfMemory) return err;
            var ebuf: [256]u8 = undefined;
            var efw = std.Io.File.stderr().writerStreaming(io, &ebuf);
            const what = if (err == error.UnsupportedSwitch) "unsupported" else "invalid";
            const dash = if (std.mem.startsWith(u8, bad, "-")) "" else "-";
            try efw.interface.print("zruby: {s} switch in RUBYOPT: {s}{s} (RuntimeError)\n", .{ what, dash, bad });
            try efw.interface.flush();
            std.process.exit(1);
        };
    }

    fn long(opt: *RubyOpt, gpa: Allocator, word: []const u8, words: anytype) ParseError!void {
        const arg = word[2..];
        if (std.mem.eql(u8, arg, "verbose")) {
            opt.verbose = Value.qtrue;
            return;
        }
        // JIT switches mean nothing to ZRuby, but they are common in a deployed
        // `RUBYOPT`, so they don't stop the program.
        inline for (.{ "yjit", "jit", "rjit", "zjit" }) |jit| {
            if (std.mem.startsWith(u8, arg, jit)) {
                const after = arg[jit.len..];
                if (after.len == 0 or after[0] == '-' or after[0] == '=') return;
            }
        }
        inline for (.{ .{ "enable", true }, .{ "disable", false } }) |pair| {
            const name = pair[0];
            if (std.mem.startsWith(u8, arg, name)) {
                const after = arg[name.len..];
                const list: ?[]const u8 = if (after.len == 0)
                    words.next() orelse return error.InvalidSwitch
                else if (after[0] == '=' or after[0] == '-')
                    after[1..]
                else
                    null;
                if (list) |l| return opt.features.append(gpa, .{ .list = l, .enabled = pair[1] });
            }
        }
        if (std.mem.eql(u8, arg, "debug") or std.mem.startsWith(u8, arg, "encoding") or
            std.mem.startsWith(u8, arg, "external-encoding") or std.mem.startsWith(u8, arg, "internal-encoding") or
            std.mem.startsWith(u8, arg, "backtrace-limit"))
            return error.UnsupportedSwitch;
        return error.InvalidSwitch;
    }

    fn deinit(opt: *RubyOpt, gpa: Allocator) void {
        opt.requires.deinit(gpa);
        opt.includes.deinit(gpa);
        opt.features.deinit(gpa);
    }
};

/// Whether the command line turns `RUBYOPT` off, with `--disable-rubyopt`,
/// `--disable=rubyopt` or `--disable-all`, before the program's name.
fn rubyoptDisabled(iter: std.process.Args.Iterator, comptime profile: bool) bool {
    var it = iter;
    var disabled = false;
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--") or arg.len <= 1 or arg[0] != '-') break;
        var enabled = true;
        var list: []const u8 = "";
        if (std.mem.startsWith(u8, arg, "--disable") or std.mem.startsWith(u8, arg, "--enable")) {
            enabled = std.mem.startsWith(u8, arg, "--enable");
            const after = arg[if (enabled) "--enable".len else "--disable".len..];
            if (after.len == 0) {
                list = it.next() orelse break;
            } else if (after[0] == '=' or after[0] == '-') {
                list = after[1..];
            }
        } else if (takesSeparateValue(arg, profile)) {
            _ = it.next();
        }
        var feats = std.mem.splitScalar(u8, list, ',');
        while (feats.next()) |feat| {
            if (std.mem.eql(u8, feat, "rubyopt") or std.mem.eql(u8, feat, "all")) disabled = !enabled;
        }
    }
    return disabled;
}

/// `run`, or with `profile` set, `profile`: the same program run under the sampling
/// profiler, which writes its samples out once the program and its `at_exit` handlers
/// are done. With `gem_command` set, the program is `ZRuby::CLI`, which gets that name
/// and every argument after it.
fn runMain(io: std.Io, gpa: std.mem.Allocator, environ: std.process.Environ, iter: *std.process.Args.Iterator, gem_command: ?[]const u8, comptime profile: bool) !void {
    const params = comptime clap.parseParamsComptime(
        \\-h, --help       Display this help and exit.
        \\-v, --verbose    Print the version banner and run with $VERBOSE set to true.
        \\-e, --eval <str>... Execute the given Ruby code instead of a file; may be repeated.
        \\-r <str>...      Require the library before executing your script; may be repeated.
        \\-I <str>...      Add directories to $LOAD_PATH; colon-delimited, may be repeated.
        \\-W <str>         Warning level, as in CRuby's -W0/-W1/-W2 ($VERBOSE nil/false/true). A -W:category is accepted and ignored.
        \\-w               Turn warnings on: $VERBOSE is true.
        \\-c, --check      Check syntax only: compile the program, print "Syntax OK", and exit.
        \\--enable-frozen-string-literal   String literals are frozen where no magic comment says.
        \\--disable-frozen-string-literal  String literals are mutable where no magic comment says.
        \\--enable <str>...                Enable comma-separated Ruby features (e.g. frozen-string-literal, gems).
        \\--disable <str>...               Disable comma-separated Ruby features (e.g. frozen-string-literal, gems).
        \\--disable-gems                   Do not load RubyGems.
        \\--enable-gems                    Load RubyGems on first use (default).
        \\--disable-gem                    Alias for --disable-gems.
        \\--enable-gem                     Alias for --enable-gems.
        \\--disable-all                    Disable all optional features.
        \\--enable-all                     Enable all optional features.
        \\--disable-rubyopt                Ignore the RUBYOPT environment variable.
        \\--enable-rubyopt                 Read switches from RUBYOPT (default).
        \\
    ++ (if (profile)
        \\-o, --out <str>  Write a Firefox Profiler profile here instead of printing a table.
        \\--open           Serve the profile to the Firefox Profiler and open it in your browser (Ctrl-C to stop).
        \\-i, --interval <usize> Microseconds between samples (default 1000).
        \\-n, --top <usize> Rows in the printed table (default 20).
        \\
    else
        \\-n               Run the program once for each line of input, as `while gets; ...; end`.
        \\-p               Like -n, and print each line ($_) after the program runs on it.
        \\
    ) ++
        \\<str>            Ruby file to run; omit it, or pass -, to read the program from stdin (not with -e).
        \\
    );

    // Strip Ruby's `-i[extension]` in-place edit flag before `clap` (which cannot
    // take an optional attached value), stopping at `--` or the first positional.
    // Handles both standalone (`-i`, `-i.bak`) and bundled (`-vi.bak`) short flags.
    const InplaceIter = struct {
        inner: *std.process.Args.Iterator,
        inplace: *?[]const u8,
        /// Leaves every argument for `ARGV`.
        no_flags: bool,
        done_flags: bool = false,
        skip_next: bool = false,
        buf: [32]u8 = undefined,

        pub fn next(self: *@This()) ?[:0]const u8 {
            if (self.no_flags) return null;
            while (self.inner.next()) |arg| {
                if (profile or self.done_flags) return arg;
                if (self.skip_next) {
                    self.skip_next = false;
                    return arg;
                }
                if (std.mem.eql(u8, arg, "--") or arg.len <= 1 or arg[0] != '-') {
                    self.done_flags = true;
                    return arg;
                }
                if (!std.mem.startsWith(u8, arg, "--")) {
                    for (arg[1..], 1..) |ch, idx| {
                        switch (ch) {
                            'i' => {
                                self.inplace.* = arg[idx + 1 ..];
                                if (idx == 1) break;
                                if (idx < self.buf.len) {
                                    @memcpy(self.buf[0..idx], arg[0..idx]);
                                    self.buf[idx] = 0;
                                    return self.buf[0..idx :0];
                                }
                                return arg;
                            },
                            'e', 'r', 'I', 'W' => {
                                if (idx + 1 == arg.len) self.skip_next = true;
                                return arg;
                            },
                            else => {},
                        }
                    } else {
                        return arg;
                    }
                    continue;
                }
                if (takesSeparateValue(arg, profile)) self.skip_next = true;
                return arg;
            }
            return null;
        }
    };

    const rubyopt_off = gem_command == null and rubyoptDisabled(iter.*, profile);
    var flag_iter = iter.*;
    var inplace: ?[]const u8 = null;
    var parse_iter = InplaceIter{ .inner = iter, .inplace = &inplace, .no_flags = gem_command != null };
    var diag = clap.Diagnostic{};
    // Parsing stops at the first positional, so a flag after the script name belongs
    // to the script and not to us — `zruby run foo.rb -v` is `ruby foo.rb -v`. What
    // is left sits in `iter`, and becomes `ARGV` below.
    var res = clap.parseEx(clap.Help, &params, clap.parsers.default, &parse_iter, .{
        .diagnostic = &diag,
        .allocator = gpa,
        .terminating_positional = 0,
    }) catch |err| {
        try diag.reportToFile(io, .stderr(), err);
        return err;
    };
    defer res.deinit();

    if (res.args.help != 0)
        return clap.helpToFile(io, .stderr(), clap.Help, &params, .{});

    // `-e` and a file path are mutually exclusive program sources; `-e` wins if
    // given (and Ruby allows several, joined by newlines).
    const eval = res.args.eval;
    const have_program = eval.len != 0 or res.positionals[0] != null;

    // Read before the bare `-v` below returns, so a bad `RUBYOPT` is an error even then.
    var rubyopt = try RubyOpt.parseOrExit(io, gpa, environ, rubyopt_off);
    defer rubyopt.deinit(gpa);

    // `-v` alone, like `ruby -v` with no script: print the banner and exit rather
    // than demanding a program (Ruby's `-v` ignores stdin). With a program it falls
    // through to run it below, verbosely. Done before requiring a source and before
    // standing up the VM, since neither is needed just to print the version.
    if (res.args.verbose != 0 and !have_program)
        return printVersion(io, res.args.verbose >= 2);

    // With no program named, or `-`, the program is stdin, as in Ruby.
    const from_stdin = gem_command == null and eval.len == 0 and (res.positionals[0] == null or std.mem.eql(u8, res.positionals[0].?, "-"));

    // Checked before the VM exists, so a typo is a usage error rather than a boot.
    // A bare `-W` would need a value clap cannot leave off, so only the attached
    // forms are accepted.
    const warn_level: ?Value = if (res.args.W) |level| blk: {
        if (level.len > 0 and level[0] == ':') break :blk null;
        if (std.mem.eql(u8, level, "0")) break :blk Value.qnil;
        if (std.mem.eql(u8, level, "1")) break :blk Value.qfalse;
        if (std.mem.eql(u8, level, "2")) break :blk Value.qtrue;
        var ebuf: [256]u8 = undefined;
        var efw = std.Io.File.stderr().writerStreaming(io, &ebuf);
        try efw.interface.print("zruby: invalid warning level -W{s} (expected -W0, -W1 or -W2)\n", .{level});
        try efw.interface.flush();
        std.process.exit(1);
    } else null;

    const command_line: Compiler.CommandLine = if (profile) .{ .eval = eval.len != 0 } else .{ .loop = res.args.n != 0, .print = res.args.p != 0, .eval = eval.len != 0 };

    // `label` stands in for the filename in error reports — "-e" for eval, matching
    // how `ruby -e` names its own frames.
    const label: []const u8 = if (gem_command != null) "zruby" else if (eval.len != 0) "-e" else if (from_stdin) "-" else res.positionals[0].?;

    // The source text, parse tree and HIR all die together the moment the ISeq exists,
    // so they go in an arena. The ISeq does not: it is a GC-managed object in the VM's
    // own heap, reclaimed with it.
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();

    const source: ?[]const u8 = if (gem_command != null)
        "require \"zruby/cli\"\nZRuby::CLI.start\n"
    else if (eval.len != 0)
        try std.mem.join(arena.allocator(), "\n", eval)
    else if (from_stdin) blk: {
        var ibuf: [4096]u8 = undefined;
        var in = std.Io.File.stdin().readerStreaming(io, &ibuf);
        break :blk try in.interface.allocRemaining(arena.allocator(), .unlimited);
    } else null;

    const vm = try Process.initWithEnviron(gpa, io, environ);
    defer vm.deinit(gpa);
    signal.installDefaults(vm.runtime());

    // Apply `--enable`/`--disable` flags in order so the last flag wins, `RUBYOPT`'s
    // before the command line's.
    var gems_enabled = true;
    for (rubyopt.features.items) |f| applyFeatureList(vm.runtime(), &gems_enabled, f.list, f.enabled);
    while (if (gem_command == null) flag_iter.next() else null) |arg| {
        if (std.mem.eql(u8, arg, "--") or arg.len <= 1 or arg[0] != '-') break;
        if (std.mem.eql(u8, arg, "--enable-frozen-string-literal")) {
            vm.runtime().frozen_string_literal = true;
        } else if (std.mem.eql(u8, arg, "--disable-frozen-string-literal")) {
            vm.runtime().frozen_string_literal = false;
        } else if (std.mem.eql(u8, arg, "--enable-gems") or std.mem.eql(u8, arg, "--enable-gem")) {
            gems_enabled = true;
        } else if (std.mem.eql(u8, arg, "--disable-gems") or std.mem.eql(u8, arg, "--disable-gem")) {
            gems_enabled = false;
        } else if (std.mem.eql(u8, arg, "--enable-all")) {
            vm.runtime().frozen_string_literal = true;
            gems_enabled = true;
        } else if (std.mem.eql(u8, arg, "--disable-all")) {
            vm.runtime().frozen_string_literal = false;
            gems_enabled = false;
        } else if (std.mem.startsWith(u8, arg, "--enable=")) {
            applyFeatureList(vm.runtime(), &gems_enabled, arg["--enable=".len..], true);
        } else if (std.mem.startsWith(u8, arg, "--disable=")) {
            applyFeatureList(vm.runtime(), &gems_enabled, arg["--disable=".len..], false);
        } else if (std.mem.eql(u8, arg, "--enable")) {
            if (flag_iter.next()) |list| applyFeatureList(vm.runtime(), &gems_enabled, list, true);
        } else if (std.mem.eql(u8, arg, "--disable")) {
            if (flag_iter.next()) |list| applyFeatureList(vm.runtime(), &gems_enabled, list, false);
        } else if (takesSeparateValue(arg, profile)) {
            _ = flag_iter.next();
        }
    }

    // In the order given, before the program can read `$LOAD_PATH` or require anything.
    for (res.args.I) |spec| try vm.pushIncludePath(spec);
    for (rubyopt.includes.items) |spec| try vm.pushIncludePath(spec);
    try vm.pushLibraryPath(io);

    // `ARGV` is everything past the program source. Under `-e` the program is the
    // option's own text, so the positional that stopped parsing is an argument too.
    if (eval.len != 0) {
        if (res.positionals[0]) |first| try vm.pushArgv(first);
    }
    if (gem_command) |name| try vm.pushArgv(name);
    while (iter.next()) |arg| try vm.pushArgv(arg);

    // `$0` is the script path as given, or "-e" (`$PROGRAM_NAME` aliases it at boot).
    {
        const scope = vm.newScope();
        defer scope.release();
        const name = scope.holdRef(try vm.runtime().newFrozenString(label));
        try vm.globalSet(try vm.intern("$0"), name.get());
        // `Process.argv0` keeps the original when `$0` is reassigned.
        const argv0 = try vm.intern("@argv0");
        const process = vm.runtime().constGet(try vm.intern("Process")).?;
        try process.writeIvar(vm.runtime(), argv0, name.get());
        if (inplace) |ext| {
            const ext_s = scope.holdRef(try vm.newString(ext));
            try vm.globalSet(.@"$-i", ext_s.get());
        }
    }

    // `-v` with a program, like `ruby -v file.rb`: print the banner first, then run
    // with `$VERBOSE` true (its boot default is false). Ordered before `eval` so the
    // banner precedes any output the program itself produces.
    if (res.args.verbose != 0 or rubyopt.banner) try printVersion(io, false);
    // The command line's own warning switches win over `RUBYOPT`'s.
    if (res.args.verbose != 0 or res.args.w != 0 or warn_level != null) {
        if (res.args.verbose != 0 or res.args.w != 0) try vm.globalSet(try vm.intern("$VERBOSE"), Value.qtrue);
        if (warn_level) |level| try vm.globalSet(try vm.intern("$VERBOSE"), level);
    } else if (rubyopt.verbose) |level| try vm.globalSet(try vm.intern("$VERBOSE"), level);
    try vm.globalSet(.@"$-p", Value.fromBool(command_line.print));

    const E = struct {
        io: std.Io,
        label: []const u8,
        rt: ?*Runtime = null,
        raised: bool = false,
        status: u8 = 0,
        reported: bool = false,
        /// Set by an uncaught `SignalException`: the process dies by it.
        signo: ?u8 = null,

        /// Only a plain `SignalException` (not `Interrupt`) dies without a message.
        fn signalled(self: *@This(), rt: *Runtime, err: Value) bool {
            const s = RException.signalNumber(rt, err) orelse return false;
            self.signo = s;
            return rt.classOf(err) == rt.eSignalException and s != @backingInt(std.c.SIG.SEGV);
        }

        fn print(self: *const @This(), rt: *Runtime, err: Value) void {
            var out: std.Io.Writer.Allocating = .init(rt.mem);
            defer out.deinit();
            showUncaught(&out.writer, err, &rt.shared.symbols, self.label) catch {};
            const text = out.written();

            if (self.writeRuby(rt, text)) return;
            var ebuf: [512]u8 = undefined;
            var efw = std.Io.File.stderr().writerStreaming(self.io, &ebuf);
            efw.interface.writeAll(text) catch {};
            efw.interface.flush() catch {};
        }

        fn writeRuby(_: *const @This(), rt: *Runtime, text: []const u8) bool {
            const scope = rt.newScope();
            defer scope.release();
            const saved = scope.holdRef(rt.ec().errinfo);
            defer rt.ec().errinfo = saved.get();
            const str = scope.holdRef(rt.newString(text) catch return false);
            const target = rt.globalGet(rt.intern("$stderr") catch return false);
            if (!target.isHeapObject()) return false;
            _ = rt.callRuby(target, "write", &.{str.get()}) catch return false;
            return true;
        }

        fn report(rt: *Runtime, raised: Value, this: Value) Error!Value {
            const self: *@This() = @ptrFromInt(this.raw());
            const err = rt.unwrapFatal(raised);
            self.reported = true;
            if (RException.systemExitStatus(rt, err)) |st| {
                self.status = st;
                return Value.qnil;
            }
            if (self.signalled(rt, err)) return Value.qnil;
            self.print(rt, err);
            self.status = 1;
            return Value.qnil;
        }

        fn capture(rt: *Runtime, raised: Value, this: Value) Error!Value {
            const self: *@This() = @ptrFromInt(this.raw());
            // A fatal error is reported as the exception it carries.
            const err = rt.unwrapFatal(raised);
            self.rt = rt;
            if (RException.systemExitStatus(rt, err)) |st| {
                self.status = st;
                return err;
            }
            if (self.signalled(rt, err)) return err;
            self.raised = true;
            self.status = 1;
            return err;
        }
    };

    var e: E = .{ .io = io, .label = label };
    const data = Value.fromRaw(@intFromPtr(&e));

    if (res.args.check != 0) {
        const compiled = if (source) |code|
            vm.compileMainString(gpa, code, label, command_line)
        else
            vm.compileMainFile(gpa, io, label, command_line);
        _ = compiled catch |err| switch (err) {
            error.RubyException => {
                const rt = vm.runtime();
                e.print(rt, rt.ec().errinfo);
                std.process.exit(1);
            },
            error.FileNotFound => {
                var ebuf: [512]u8 = undefined;
                var efw = std.Io.File.stderr().writerStreaming(io, &ebuf);
                efw.interface.print("zruby: No such file or directory -- {s} (LoadError)\n", .{label}) catch {};
                efw.interface.flush() catch {};
                std.process.exit(1);
            },
            else => |other| return other,
        };
        var obuf: [64]u8 = undefined;
        var ofw = std.Io.File.stdout().writerStreaming(io, &obuf);
        try ofw.interface.writeAll("Syntax OK\n");
        try ofw.interface.flush();
        return;
    }

    const profiler = if (profile) try Profiler.init(gpa, vm.vm.rt, vm.interpreter, .cli, .{
        .interval_ns = (res.args.interval orelse 1000) * std.time.ns_per_us,
    }) else {};
    defer if (profile) profiler.deinit();
    if (profile) try profiler.start();
    defer if (profile) profiler.stop();

    // `at_exit` handlers below run Ruby
    const scope = vm.newScope();
    defer scope.release();
    var failure = scope.holdRef(Value.qnil);
    if (gems_enabled) {
        const bundler_setup = vm.runtime().shared.environ_map.get("BUNDLER_SETUP");
        if (bundler_setup != null and bundler_setup.?.len > 0) {
            failure = scope.holdRef(try vm.requireRescue("rubygems", E.capture, data));
        } else {
            try vm.enableLazyGems();
        }
    }
    if (e.rt == null) {
        for (res.args.r) |lib| {
            failure = scope.holdRef(try vm.requireRescue(lib, E.capture, data));
            if (e.rt != null) break;
        }
    }
    if (e.rt == null) {
        for (rubyopt.requires.items) |lib| {
            failure = scope.holdRef(try vm.requireRescue(lib, E.capture, data));
            if (e.rt != null) break;
        }
    }
    if (e.rt == null) {
        const compiled = if (source) |code|
            vm.compileMainString(gpa, code, label, command_line)
        else
            vm.compileMainFile(gpa, io, label, command_line);
        if (compiled) |iseq| {
            const held_iseq = scope.holdRef(iseq);
            failure = scope.holdRef(try vm.rescueISeq(held_iseq.get(), E.capture, data));
        } else |err| switch (err) {
            error.RubyException => {
                const rt = vm.runtime();
                failure = scope.holdRef(try E.capture(rt, rt.ec().errinfo, data));
            },
            error.FileNotFound => {
                var ebuf: [512]u8 = undefined;
                var efw = std.Io.File.stderr().writerStreaming(io, &ebuf);
                efw.interface.print("zruby: No such file or directory -- {s} (LoadError)\n", .{label}) catch {};
                efw.interface.flush() catch {};
                std.process.exit(1);
            },
            else => |other| return other,
        }
    }

    // An `at_exit` handler sees what ended the program in `$!`.
    if (e.rt != null) vm.runtime().ec().errinfo = failure.get();
    const handlers_ok = vm.runEndProcs(E.report, data);

    if (profile) {
        profiler.stop();
        if (res.args.out) |path| try writeProfile(io, profiler, path);
        if (res.args.out == null and res.args.open == 0) try printTop(io, profiler, res.args.top orelse 20);
    }

    if (e.raised) e.print(e.rt.?, failure.get());
    if (!handlers_ok and !e.reported) e.status = 1;
    // Last, since it serves until Ctrl-C ends the process.
    if (profile and res.args.open != 0) try openProfile(io, gpa, profiler);
    if (e.signo) |s| signal.killSelf(s);
    if (e.status != 0) std.process.exit(e.status);
}

fn warnProfileGaps(profiler: *Profiler) void {
    if (profiler.failed) |err| {
        std.log.warn("profiler stopped early: {s}", .{@errorName(err)});
    }
    if (profiler.dropped_samples != 0) {
        std.log.warn("{d} samples dropped: the interpreter did not answer the signal in time", .{profiler.dropped_samples});
    }
    if (profiler.dropped_events != 0) {
        std.log.warn("{d} thread events dropped: out of memory", .{profiler.dropped_events});
    }
}

fn openProfile(io: std.Io, gpa: std.mem.Allocator, profiler: *Profiler) !void {
    warnProfileGaps(profiler);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try profiler.writeJson(&out.writer);
    try profile_server.serve(io, gpa, out.written());
}

/// The hot-methods table, on stderr so it stays out of the program's own output.
fn printTop(io: std.Io, profiler: *Profiler, rows: usize) !void {
    if (profiler.failed) |err| {
        std.log.warn("profiler stopped early: {s}", .{@errorName(err)});
    }
    var buf: [4096]u8 = undefined;
    var fw = std.Io.File.stderr().writerStreaming(io, &buf);
    try profiler.writeTop(&fw.interface, rows);
    try fw.interface.flush();
}

fn writeProfile(io: std.Io, profiler: *Profiler, path: []const u8) !void {
    warnProfileGaps(profiler);
    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var buf: [64 * 1024]u8 = undefined;
    var fw = file.writer(io, &buf);
    try profiler.writeJson(&fw.interface);
    try fw.interface.flush();

    var ebuf: [256]u8 = undefined;
    var efw = std.Io.File.stderr().writerStreaming(io, &ebuf);
    try efw.interface.print("profile written to {s}\n", .{path});
    try efw.interface.flush();
}

/// Report an exception that reached the top of the program: CRuby's
/// `path: message (Class)`, minus the line and frame a backtrace would supply.
///
/// Reads `rt.ec().errinfo`, which is where a raise leaves the object and where it stays
/// until something clears it. Defensive about the shape only because `errinfo` is a
/// plain field: nothing but a raise writes it, but nothing enforces that either.
/// Whether `msg` already starts with `path:<line>:`, as a compile error's does.
fn locatedIn(msg: []const u8, path: []const u8) bool {
    if (!std.mem.startsWith(u8, msg, path) or msg.len <= path.len or msg[path.len] != ':') return false;
    const rest = msg[path.len + 1 ..];
    const digits = std.mem.indexOfNone(u8, rest, "0123456789") orelse return false;
    return digits > 0 and rest[digits] == ':';
}

fn showUncaught(w: *std.Io.Writer, exc: Value, syms: *SymbolTable, path: []const u8) !void {
    var name_buf: [128]u8 = undefined;
    const name = exc.header().class.cast(RClass).class2name(&name_buf);
    const msg = exc.cast(RException).message;
    // CRuby form: the top frame prefixes the message line, the rest follow as
    // `from` lines. With no captured frames, fall back to the script path.
    const bt = exc.cast(RException).backtrace;
    // Already formatted, if the program asked for `backtrace` before it got here.
    const lines: []Value = if (bt.isArray()) bt.cast(RArray).slice() else &.{};
    const frames: []Value = if (bt.isHeapObject() and !bt.isArray()) bt.cast(ArrayBuffer).slice() else &.{};

    if (lines.len >= 1) {
        try w.print("{s}: ", .{lines[0].cast(RString).slice()});
    } else if (frames.len >= RException.frame_stride) {
        try RException.writeFrame(w, syms, frames[0], frames[1], frames[3]);
        try w.print(": ", .{});
    } else if (!(msg.isHeapObject() and locatedIn(msg.cast(RString).slice(), path))) {
        try w.print("{s}: ", .{path});
    }
    if (msg.isHeapObject() and msg.cast(RString).slice().len == 0) {
        // Only an empty RuntimeError gets a stock message; anything else shows its class.
        if (std.mem.eql(u8, name, "RuntimeError")) {
            try w.writeAll("unhandled exception\n");
        } else {
            try w.print("{s}\n", .{name});
        }
    } else if (msg.isHeapObject()) {
        try w.print("{s} ({s})\n", .{ msg.cast(RString).slice(), name });
    } else {
        try w.print("{s} ({s})\n", .{ name, name });
    }

    if (lines.len > 1) for (lines[1..]) |l| {
        try w.print("\tfrom {s}\n", .{l.cast(RString).slice()});
    };
    // Frames are (iseq, pc, node_id, owner) 4-tuples.
    var i: usize = RException.frame_stride;
    while (i + RException.frame_stride <= frames.len) : (i += RException.frame_stride) {
        try w.print("\tfrom ", .{});
        try RException.writeFrame(w, syms, frames[i], frames[i + 1], frames[i + 3]);
        try w.print("\n", .{});
    }
}

/// One backtrace frame, CRuby-style: `file:line:in 'name'`. `iseq_v`/`pc_v`/`node_v`
/// are a triple from the exception's captured snapshot; `node_v` is the Prism node id
/// the pc came from (0 for none), kept for a future column-accurate error diagram.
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

test {
    _ = @import("value.zig");
    _ = @import("object.zig");
    _ = @import("shared.zig");
    _ = @import("barrier.zig");
    _ = @import("ractor.zig");
    _ = @import("data.zig");
    _ = @import("string.zig");
    _ = @import("transcode.zig");
    _ = @import("econv.zig");
    _ = @import("bignum.zig");
    _ = @import("class.zig");
    _ = @import("id_table.zig");
    _ = @import("weak_list.zig");
    _ = @import("weak_map.zig");
    _ = @import("fstring.zig");
    _ = @import("array.zig");
    _ = @import("range.zig");
    _ = @import("method.zig");
    _ = @import("refinement.zig");
    _ = @import("iseq.zig");
    _ = @import("iseq_binary.zig");
    _ = @import("line_program.zig");
    _ = @import("node_program.zig");
    _ = @import("symbol.zig");
    _ = @import("hash.zig");
    _ = @import("struct.zig");
    _ = @import("stack_bounds.zig");
    _ = @import("errno.zig");
    _ = @import("dir.zig");
    _ = @import("blocking.zig");
    _ = @import("utils/profile_server.zig");
    _ = @import("utils/parcopy.zig");
    _ = @import("backends/regalloc.zig");
    _ = @import("backends/vm/lir.zig");
    _ = @import("backends/vm/lift.zig");
    _ = @import("backends/vm/interpreter.zig");
    _ = @import("builtins.zig");
    _ = @import("frontend/memory_ssa.zig");
    _ = @import("frontend/verify.zig");
    _ = @import("frontend/spill_captured.zig");
    _ = @import("frontend/heap_ssa.zig");
    _ = @import("frontend/type_lattice.zig");
    _ = @import("frontend/dominators.zig");
    _ = @import("printers/ascii.zig");
    _ = @import("printers/iongraph.zig");
    _ = @import("frontend/rbs.zig");
    _ = @import("sprintf.zig");
    _ = @import("io.zig");
    _ = @import("reactor.zig");
    _ = @import("io_console.zig");
    _ = @import("etc.zig");
    _ = @import("socket.zig");
    _ = @import("openssl.zig");
    _ = @import("syslog.zig");
    _ = @import("time.zig");
    _ = @import("compar.zig");
    _ = @import("coroutine.zig");
    _ = @import("fiber.zig");
    _ = @import("regexp.zig");
    _ = @import("marshal.zig");
    _ = @import("prism_backend.zig");
    _ = @import("utils/min_heap.zig");
    _ = @import("fmt/fmt.zig");
    _ = @import("capi/handle_pool.zig");
    _ = @import("capi/bridge.zig");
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
