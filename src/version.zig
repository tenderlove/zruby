const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

/// The implementation name
pub const engine = "zruby";

/// ZRuby's own version, from build.zig.zon: `RUBY_ENGINE_VERSION`.
pub const version = build_options.zruby_version;

/// The Ruby release ZRuby implements: `RUBY_VERSION`.
pub const ruby_version = build_options.ruby_version;

/// `RUBY_PATCHLEVEL`. -1 marks a development build, as on CRuby's master.
pub const ruby_patchlevel = -1;

/// `RUBY_REVISION`: the full commit the build was cut from, or "unknown" outside a git checkout.
pub const revision = build_options.git_rev_full;

/// `RUBY_PLATFORM`, spelled as CRuby's configure would. See `rubyPlatform` in build.zig.
pub const platform = build_options.ruby_platform;

/// `RUBY_RELEASE_DATE`: the `YYYY-MM-DD` part of the git commit date.
pub const release_date = if (std.ascii.isDigit(build_options.git_date[0]))
    build_options.git_date[0..10]
else
    build_options.git_date;

/// `RUBY_COPYRIGHT`
pub const copyright = std.fmt.comptimePrint("{s} - Copyright (C) 2024-{s} Aaron Patterson", .{
    engine,
    if (std.ascii.isDigit(release_date[0])) release_date[0..4] else "2024",
});

/// The Zig toolchain this binary was built with.
pub const zig_version = builtin.zig_version_string;

/// The full one-line banner, matching CRuby's `ruby -v` / `RUBY_DESCRIPTION`
/// shape: `<engine> <version> (<date> <branch> <rev>) [<platform>]`, with the
/// building Zig version appended (ZRuby-specific, no CRuby counterpart).
pub const description = std.fmt.comptimePrint(
    "{s} {s} ({s} {s} {s}) [{s}] +zig {s}",
    .{ engine, version, build_options.git_date, build_options.git_branch, build_options.git_rev, platform, zig_version },
);
