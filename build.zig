const std = @import("std");

/// Run a git command at configure time and return its trimmed output, or
/// "unknown" if git is missing, errors, or this is not a checkout (e.g. a source
/// tarball). Best-effort by design: version metadata must never break the build.
fn gitLine(b: *std.Build, argv: []const []const u8) []const u8 {
    return switch (b.runFallible(argv, .{ .stderr_behavior = .ignore })) {
        .success => |out| std.mem.trim(u8, out, " \t\r\n"),
        else => "unknown",
    };
}

/// The generated headers ZRuby needs. `prism.c` includes both.
const prism_generated_headers = [_][]const u8{
    "include/prism/ast.h",
    "include/prism/diagnostic.h",
};

const prism_generated_sources = [_][]const u8{
    "src/diagnostic.c",
    "src/node.c",
    "src/prettyprint.c",
    "src/serialize.c",
    "src/token_type.c",
};

fn prismGeneratedTree(b: *std.Build) std.Build.LazyPath {
    const wf = b.addWriteFiles();

    for (prism_generated_headers ++ prism_generated_sources) |name| {
        const run = b.addSystemCommand(&.{"ruby"});
        run.addFileArg(b.path("prism/templates/template.rb"));
        run.addArg(name);
        const rendered = run.addOutputFileArg(std.fs.path.basename(name));
        run.addFileInput(b.path("prism/config.yml"));
        run.addFileInput(b.path(b.fmt("prism/templates/{s}.erb", .{name})));

        _ = wf.addCopyFile(rendered, name);
    }

    return wf.getDirectory();
}

fn addPrismGenerated(b: *std.Build, mod: *std.Build.Module, tree: std.Build.LazyPath) void {
    mod.addIncludePath(tree.path(b, "include"));
    for (prism_generated_sources) |name| {
        mod.addCSourceFile(.{ .file = tree.path(b, name) });
    }
}

fn isPrismGenerated(name: []const u8) bool {
    for (prism_generated_sources) |gen| {
        if (std.mem.eql(u8, std.fs.path.basename(gen), name)) return true;
    }
    return false;
}

pub fn addPrismSource(b: *std.Build, mod: *std.Build.Module, prism_path: []const u8) void {
    const io = b.graph.io;
    var iter_dir = std.Io.Dir.cwd().openDir(
        io,
        prism_path,
        .{ .iterate = true },
    ) catch return;

    defer {
        iter_dir.close(io);
    }
    var it = iter_dir.iterate();
    while (it.next(io) catch return) |file| {
        if (file.kind == .directory) {
            const dirname = std.fs.path.join(b.allocator, &.{ prism_path, file.name }) catch return;
            addPrismSource(b, mod, dirname);
        }

        if (file.kind != .file) {
            continue;
        }

        if (isPrismGenerated(file.name)) {
            continue;
        }

        const fname = std.fs.path.join(b.allocator, &.{ prism_path, file.name }) catch return;

        mod.addCSourceFile(.{ .file = .{ .cwd_relative = fname } });
    }
}

/// The vendored Onigmo sources: every `.c` sitting directly in `onigmo/` and
/// `onigmo/enc/`. Scanned rather than listed, so re-vendoring is a copy and no
/// build edit; `onigmo/PATCHES.md` is the record of what was copied. The scan
/// stops at one level and filters on the extension because
/// `onigmo/enc/unicode/17.0.0/` holds two generated headers and no sources.
///
/// Every `enc/*.c` CRuby ships is vendored except `encdb.c` (its own registry,
/// and the only one that calls `rb_*`) and `mktable.c` (a generator, not a
/// library). That is what lets the Zig side hand case mapping and character
/// walking to the vtables rather than keeping a second copy of the Unicode
/// tables.
///
/// `-fno-sanitize=undefined` is not optional. `PLATFORM_GET_INC` (regint.h:333)
/// reads the compiled bytecode's operands through unaligned pointer casts, which
/// is how CRuby builds it on every platform with `UNALIGNED_WORD_ACCESS`.
pub fn addOnigmoSource(b: *std.Build, mod: *std.Build.Module) void {
    mod.addIncludePath(b.path("onigmo"));
    mod.addIncludePath(b.path("onigmo/enc/unicode/17.0.0"));
    addOnigmoDir(b, mod, "onigmo");
    addOnigmoDir(b, mod, "onigmo/enc");
}

/// Every `.c` directly in `dir`, in name order so the link inputs do not
/// shuffle between configures.
fn addOnigmoDir(b: *std.Build, mod: *std.Build.Module, dir: []const u8) void {
    const io = b.graph.io;
    var d = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch |err|
        std.debug.panic("cannot read {s}: {t}", .{ dir, err });
    defer d.close(io);

    var names: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (it.next(io) catch |err|
        std.debug.panic("cannot walk {s}: {t}", .{ dir, err })) |e|
    {
        if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".c")) continue;
        names.append(b.allocator, b.dupe(e.name)) catch @panic("OOM");
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, c: []const u8) bool {
            return std.mem.lessThan(u8, a, c);
        }
    }.lessThan);

    for (names.items) |name| {
        mod.addCSourceFile(.{
            .file = b.path(b.pathJoin(&.{ dir, name })),
            .flags = &onigmo_cflags,
        });
    }
}

/// The builtins' RBS annotations, parsed into the return-type table the type
/// lattice keys its calls on. See `tool/gentypes/main.rb`.
///
/// On the default step, unlike `gen-encodings` below: the annotations sit next
/// to the methods they describe, so nobody should have to remember to
/// regenerate. The cost is that `zig build` needs `ruby` with the `prism` and
/// `rbs` default gems — the same `ruby` the Prism templates already need.
fn rbsSignatures(b: *std.Build) std.Build.LazyPath {
    const run = b.addSystemCommand(&.{"ruby"});
    run.addFileArg(b.path("tool/gentypes/main.rb"));
    const out = run.addOutputFileArg("rbs_signatures.zig");
    // `addFileArg` is both the argument and the cache dependency, so editing an
    // annotation reruns this.
    for (builtinRubySources(b)) |rel| run.addFileArg(b.path(rel));
    return out;
}

/// Every builtin `.rb`, as build-root-relative paths in name order so the
/// generator's inputs do not shuffle between configures. Scanned rather than
/// listed because `src/builtins.zig` already keeps the one list that has to be
/// ordered by hand, and a signature is a fact about a method whatever order it
/// loads in.
fn builtinRubySources(b: *std.Build) []const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    collectRubySources(b, &names, "src/builtin");
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, c: []const u8) bool {
            return std.mem.lessThan(u8, a, c);
        }
    }.lessThan);
    return names.items;
}

fn collectRubySources(b: *std.Build, out: *std.ArrayList([]const u8), rel: []const u8) void {
    const io = b.graph.io;
    // Resolved against the build root, not the cwd: a cwd-relative scan finds
    // nothing from a subdirectory, and finds it silently. See `addPrismSource`.
    const abs = b.root.joinString(b.allocator, rel) catch @panic("OOM");
    var dir = std.Io.Dir.cwd().openDir(io, abs, .{ .iterate = true }) catch |err|
        std.debug.panic("cannot read {s}: {t}", .{ rel, err });
    defer dir.close(io);

    var it = dir.iterate();
    while (it.next(io) catch |err|
        std.debug.panic("cannot walk {s}: {t}", .{ rel, err })) |e|
    {
        const child = b.pathJoin(&.{ rel, e.name });
        switch (e.kind) {
            .directory => collectRubySources(b, out, child),
            .file => if (std.mem.endsWith(u8, e.name, ".rb")) {
                out.append(b.allocator, child) catch @panic("OOM");
            },
            else => {},
        }
    }
}

/// Both escapes are mandatory, for the C and for translate-c alike: without them
/// `onigmo.h` defines a bare `UChar` macro and typedefs `regex_t`, either of
/// which collides once the header comes into Zig.
const onigmo_defines = [_][]const u8{
    "ONIG_ESCAPE_UCHAR_COLLISION",
    "ONIG_ESCAPE_REGEX_T_COLLISION",
    // `regint.h` turns this on for the C, and it adds a field to `OnigRegion`.
    // translate-c only reads `onigmo.h`, so without it here the Zig-side struct
    // is a pointer short and `onig_region_init` writes past the end of it.
    "USE_CAPTURE_HISTORY",
};

const onigmo_cflags = [_][]const u8{
    "-DONIG_ESCAPE_UCHAR_COLLISION",
    "-DONIG_ESCAPE_REGEX_T_COLLISION",
    "-fno-sanitize=undefined",
};

// Although this function looks imperative, note that its job is to
// declaratively construct a build graph that will be executed by an external
// runner.
pub fn build(b: *std.Build) void {
    // Prism generates C sources and headers from `config.yml` through ERB. Every
    // consumer below takes them as a `LazyPath` into this step's output, so the
    // dependency is the graph's to order rather than something to get right by hand.
    // Missing, they link as undefined `pm_*`.
    const prism_gen = prismGeneratedTree(b);

    // `addPrismSource` scans with `Io.Dir.cwd().openDir(...) catch return`, so a
    // cwd-relative path finds nothing at all from a subdirectory — and finds it
    // *silently*, because that `catch return` is indistinguishable from an empty
    // directory. The result was a link failure with undefined `pm_*` symbols pointing
    // nowhere near the cause, and a cache entry recording "no C sources" that broke the
    // next build from the root too.
    const prism_src = b.root.joinString(b.allocator, "prism/src") catch @panic("OOM");

    // GC backend selection. The default is the in-Zig mark-sweep collector, so
    // the ordinary `zig build test` loop needs no Rust/cargo toolchain and the
    // Zig collector stays available as a differential oracle. `-Dgc=mmtk` swaps
    // in MMTk (via the mmtk-zruby staticlib) for the NoGC bring-up.
    const GcBackend = enum { zig, mmtk };
    const gc_backend = b.option(GcBackend, "gc", "Garbage collector backend: zig (default) or mmtk") orelse .zig;

    // The two hostility levers on the in-Zig collector, off by default so the
    // ordinary `zig build test` stays fast and stays a faithful non-moving
    // MarkSweep oracle. Together (`-Dgc-stress -Dgc-compact`) they relocate every
    // object at every allocation, which is what turns the whole suite into a
    // rooting-bug detector — far more hostile than any plan MMTk would run.
    // They set the *defaults* for `Gc.gc_stress`/`Gc.gc_compact`; a test that
    // asserts exact reclamation arithmetic overrides them on its own `Gc`.
    const gc_stress = b.option(bool, "gc-stress", "Arm a collection after every allocation (Zig collector)") orelse false;
    const gc_compact = b.option(bool, "gc-compact", "Relocate every surviving object on every collection (Zig collector)") orelse false;

    // Pair with `-Dgc-stress` to check after every allocation. See `Gc.sanctioned`.
    const gc_verify_barriers = b.option(bool, "gc-verify-barriers", "Assert no reference slot is overwritten without the write barrier (Zig collector)") orelse false;

    // Expose the choice to Zig source as `@import("build_options")`. Each of the
    // three source modules below imports this so `object.zig` (which collector
    // `object.Gc` is), `main.zig` and the VM (which tests run) can branch on it at
    // comptime.
    const build_opts = b.addOptions();
    build_opts.addOption(GcBackend, "gc_backend", gc_backend);
    build_opts.addOption(bool, "gc_stress", gc_stress);
    build_opts.addOption(bool, "gc_compact", gc_compact);
    build_opts.addOption(bool, "gc_verify_barriers", gc_verify_barriers);

    build_opts.addOption([]const u8, "zruby_version", @import("build.zig.zon").version);
    build_opts.addOption([]const u8, "git_rev", gitLine(b, &.{ "git", "rev-parse", "--short", "HEAD" }));
    build_opts.addOption([]const u8, "git_branch", gitLine(b, &.{ "git", "rev-parse", "--abbrev-ref", "HEAD" }));
    build_opts.addOption([]const u8, "git_date", gitLine(b, &.{ "git", "show", "-s", "--format=%cI", "HEAD" }));

    const build_options_mod = build_opts.createModule();

    // The lattice's return types, derived from the builtins' RBS annotations.
    // Imported by `src/frontend/type_lattice.zig`, so every module that reaches
    // the frontend needs it.
    const rbs_signatures_mod = b.createModule(.{ .root_source_file = rbsSignatures(b) });

    // Standard target options allows the person running `zig build` to choose
    // what target to build for. Here we do not override the defaults, which
    // means any target is allowed, and the default is native. Other options
    // for restricting supported target set are available.
    const target = b.standardTargetOptions(.{});

    // Standard optimization options allow the person running `zig build` to select
    // between Debug, ReleaseSafe, ReleaseFast, and ReleaseSmall. Here we do not
    // set a preferred release mode, allowing the user to decide how to optimize.
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("zigtest", .{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "build_options", .module = build_options_mod },
            .{ .name = "rbs_signatures", .module = rbs_signatures_mod },
        },
    });

    const translate_prism = b.addTranslateC(.{
        .root_source_file = b.path("prism/include/prism.h"),
        .target = target,
        .optimize = optimize,
    });
    translate_prism.addIncludePath(prism_gen.path(b, "include"));
    translate_prism.addIncludePath(b.path("prism/include"));
    // glibc's `_FORTIFY_SOURCE` inline wrappers (`open`/`openat` in `bits/fcntl2.h`) use
    // `__attribute__((__error__))`, which `translate-c` cannot lower — it eagerly
    // translates every reachable inline function, guards included. Fortify only adds
    // runtime arg-count checks, so turning it off for header translation is harmless.
    // A no-op on libcs that ship no fortify wrappers (e.g. macOS).
    translate_prism.defineCMacro("_FORTIFY_SOURCE", "0");
    const prism_c = translate_prism.addModule("prism_c");

    const translate_onigmo = b.addTranslateC(.{
        .root_source_file = b.path("onigmo/onigmo.h"),
        .target = target,
        .optimize = optimize,
    });
    translate_onigmo.defineCMacro("_FORTIFY_SOURCE", "0");
    for (onigmo_defines) |d| translate_onigmo.defineCMacro(d, null);
    const onigmo_c = translate_onigmo.addModule("onigmo_c");

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "zigtest", .module = mod },
            .{ .name = "prism_c", .module = prism_c },
            .{ .name = "onigmo_c", .module = onigmo_c },
            .{ .name = "build_options", .module = build_options_mod },
            .{ .name = "rbs_signatures", .module = rbs_signatures_mod },
        },
    });
    addPrismGenerated(b, exe_mod, prism_gen);
    exe_mod.addIncludePath(b.path("prism/include"));
    addPrismSource(b, exe_mod, prism_src);
    addOnigmoSource(b, exe_mod);

    const exe = b.addExecutable(.{
        .name = "zruby",
        .root_module = exe_mod,
        // src/coroutine.zig defines its context-switch routine as module-level
        // global assembly, which Zig's self-hosted x86_64 backend (the default
        // for x86_64 Debug builds) drops — link fails with an undefined
        // `zruby_coroutine_transfer`. The LLVM backend emits it. macOS/aarch64
        // already defaults to LLVM, so pinning it here just makes x86_64 match.
        .use_llvm = true,
    });

    // This declares intent for the executable to be installed into the
    // standard location when the user invokes the "install" step (the default
    // step when running `zig build`).
    b.installArtifact(exe);

    // This *creates* a Run step in the build graph, to be executed when another
    // step is evaluated that depends on it. The next line below will establish
    // such a dependency.
    const run_cmd = b.addRunArtifact(exe);

    // By making the run step depend on the install step, it will be run from the
    // installation directory rather than directly from within the cache directory.
    // This is not necessary, however, if the application depends on other installed
    // files, this ensures they will be present and in the expected location.
    run_cmd.step.dependOn(b.getInstallStep());

    // This allows the user to pass arguments to the application in the build
    // command itself, like this: `zig build run -- arg1 arg2 etc`
    run_cmd.addPassthruArgs();

    // This creates a build step. It will be visible in the `zig build --help` menu,
    // and can be selected like this: `zig build run`
    // This will evaluate the `run` step rather than the default, which is "install".
    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    // Creates a step for unit testing. This only builds the test executable
    // but does not run it.
    const test_filter = b.option([]const u8, "test-filter", "Only run tests whose name contains this substring");
    const test_filters: []const []const u8 = if (test_filter) |f| &.{f} else &.{};

    const exe_test_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "zigtest", .module = mod },
            .{ .name = "prism_c", .module = prism_c },
            .{ .name = "onigmo_c", .module = onigmo_c },
            .{ .name = "build_options", .module = build_options_mod },
            .{ .name = "rbs_signatures", .module = rbs_signatures_mod },
        },
    });
    addPrismGenerated(b, exe_test_mod, prism_gen);
    exe_test_mod.addIncludePath(b.path("prism/include"));
    addPrismSource(b, exe_test_mod, prism_src);
    addOnigmoSource(b, exe_test_mod);

    const exe_unit_tests = b.addTest(.{
        .root_module = exe_test_mod,
        .filters = test_filters,
        // See the exe above: coroutine.zig's global assembly needs the LLVM backend.
        .use_llvm = true,
    });

    const run_exe_unit_tests = b.addRunArtifact(exe_unit_tests);

    // Similar to creating the run step earlier, this exposes a `test` step to
    // the `zig build --help` menu, providing a way for the user to request
    // running the unit tests.
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_exe_unit_tests.step);

    const clap = b.dependency("clap", .{});
    exe.root_module.addImport("clap", clap.module("clap"));
    exe_test_mod.addImport("clap", clap.module("clap"));

    // Encoding tables. Deliberately not on the default step: the output is
    // committed, so an ordinary build never runs this, and CI checks the table
    // rather than regenerating it.
    const genenc = b.addExecutable(.{
        .name = "genenc",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tool/genenc/main.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const run_genenc = b.addRunArtifact(genenc);
    run_genenc.addFileArg(b.path("tool/genenc/encodings.txt"));
    const genenc_out = run_genenc.addOutputFileArg("table.zig");

    const write_enc = b.addUpdateSourceFiles();
    write_enc.addCopyFileToSource(genenc_out, "src/encoding/table.zig");

    const genenc_step = b.step("gen-encodings", "Regenerate src/encoding/table.zig");
    genenc_step.dependOn(&write_enc.step);

    // The encoding differential check. Also off the default step: running it
    // needs a CRuby on `PATH` for the other half. See `tool/encdiff/dump.zig`.
    const encdiff_enc = b.createModule(.{
        .root_source_file = b.path("src/encoding/onig.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "onigmo_c", .module = onigmo_c }},
    });
    const encdiff_mod = b.createModule(.{
        .root_source_file = b.path("tool/encdiff/dump.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "enc", .module = encdiff_enc }},
    });
    addOnigmoSource(b, encdiff_mod);
    const encdiff = b.addExecutable(.{ .name = "encdiff", .root_module = encdiff_mod });

    const encdiff_step = b.step("encdiff", "Build tool/encdiff (see its header comment)");
    encdiff_step.dependOn(&b.addInstallArtifact(encdiff, .{}).step);

    // Under `-Dgc=mmtk`, build the Rust binding staticlib and link it (plus the
    // macOS system libs MMTk pulls in) into both the executable and the test
    // binary. cargo runs synchronously here, before the link step is scheduled,
    // mirroring the `rake templates` pattern above — so the `.a` exists by the
    // time the linker needs it.
    if (gc_backend == .mmtk) {
        switch (b.runFallible(&.{ "cargo", "build", "--release" }, .{
            .cwd = .{ .path = b.pathResolve(&.{"mmtk-zruby"}) },
        })) {
            .success => {},
            .spawn_failed => |err| std.debug.panic("failed to spawn `cargo build`: {t}", .{err}),
            .bad_exit_code => |code| std.debug.panic("`cargo build` exited with code {d}", .{code}),
            .crashed => @panic("`cargo build` crashed"),
        }

        // Link inputs resolved empirically from `rustc --print native-static-libs`
        // (the toolchain spike). `-lSystem`/`-lc`/`-lm` come from `link_libc`.
        for ([_]*std.Build.Module{ exe_mod, exe_test_mod }) |m| {
            m.addObjectFile(b.path("mmtk-zruby/target/release/libmmtk_zruby.a"));
            m.linkSystemLibrary("objc", .{});
            m.linkSystemLibrary("iconv", .{});
            m.linkFramework("IOKit", .{});
            m.linkFramework("CoreFoundation", .{});
        }
    }
}
