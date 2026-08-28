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

pub fn addPrismSource(b: *std.Build,
    mod: *std.Build.Module,
    prism_path: []const u8) void
{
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
            const dirname = std.fs.path.join(b.allocator, &.{
                prism_path,
                file.name
            }) catch return;
            addPrismSource(b, mod, dirname);
        }

        if (file.kind != .file) {
            continue;
        }

        const fname = std.fs.path.join(b.allocator, &.{
            prism_path,
            file.name
        }) catch return;

        mod.addCSourceFile(.{ .file = .{ .cwd_relative = fname } });
    }
}

// Although this function looks imperative, note that its job is to
// declaratively construct a build graph that will be executed by an external
// runner.
pub fn build(b: *std.Build) void {
    // Prism generates several C sources (node.c, serialize.c, diagnostic.c,
    // token_type.c, prettyprint.c) and headers via `rake templates`. These must
    // exist before addPrismSource() scans prism/src below, since that scan runs
    // at configure time. If they are missing, they are silently skipped and the
    // link fails with undefined pm_* symbols. Generate them synchronously here,
    // before the scan, so a clean checkout builds on the first invocation.
    //
    // Both paths below are built from `b.root` rather than resolved against the process
    // working directory, so that `zig build` works from a subdirectory (`mmtk-zruby/`,
    // say). It previously did not: this cwd died with a bare `failed to spawn rake
    // templates: FileNotFound`, and the scan below failed worse — see there.
    switch (b.runFallible(&.{ "rake", "templates" }, .{
        .cwd = .{ .path = b.root.joinString(b.allocator, "prism") catch @panic("OOM") },
    })) {
        .success => {},
        .spawn_failed => |err| std.debug.panic("failed to spawn `rake templates`: {t}", .{err}),
        .bad_exit_code => |code| std.debug.panic("`rake templates` exited with code {d}", .{code}),
        .crashed => @panic("`rake templates` crashed"),
    }

    // `addPrismSource` scans with `Io.Dir.cwd().openDir(...) catch return`, so a
    // cwd-relative path finds nothing at all from a subdirectory — and finds it
    // *silently*, because that `catch return` is indistinguishable from an empty
    // directory. The result was a link failure with undefined `pm_*` symbols pointing
    // nowhere near the cause, and a cache entry recording "no C sources" that broke the
    // next build from the root too.
    const prism_src = b.root.joinString(b.allocator, "prism/src") catch @panic("OOM");

    const rake = b.addSystemCommand(&.{"rake"});
    rake.setCwd(b.path("prism"));
    rake.addArg("templates");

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
        },
    });

    const translate_prism = b.addTranslateC(.{
        .root_source_file = b.path("prism/include/prism.h"),
        .target = target,
        .optimize = optimize,
    });
    translate_prism.addIncludePath(b.path("prism/include"));
    translate_prism.step.dependOn(&rake.step);
    const prism_c = translate_prism.addModule("prism_c");

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "zigtest", .module = mod },
            .{ .name = "prism_c", .module = prism_c },
            .{ .name = "build_options", .module = build_options_mod },
        },
    });
    exe_mod.addIncludePath(b.path("prism/include"));
    addPrismSource(b, exe_mod, prism_src);

    const exe = b.addExecutable(.{
        .name = "zruby",
        .root_module = exe_mod,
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
            .{ .name = "build_options", .module = build_options_mod },
        },
    });
    exe_test_mod.addIncludePath(b.path("prism/include"));
    addPrismSource(b, exe_test_mod, prism_src);

    const exe_unit_tests = b.addTest(.{
        .root_module = exe_test_mod,
        .filters = test_filters,
    });

    exe_unit_tests.step.dependOn(&rake.step);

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
    // rather than regenerating it. See `docs/encodings.md`.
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
