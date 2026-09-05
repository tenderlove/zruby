const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

/// The implementation name
pub const engine = "zruby";

/// ZRuby's own version, from build.zig.zon.
pub const version = build_options.zruby_version;

/// The short commit the build was cut from, or "unknown" outside a git checkout.
pub const revision = build_options.git_rev;

pub const platform = arch_name ++ "-" ++ os_name;

const arch_name = switch (builtin.cpu.arch) {
    .aarch64 => "arm64",
    .x86_64 => "x86_64",
    else => @tagName(builtin.cpu.arch),
};

const os_name = switch (builtin.os.tag) {
    .macos => "darwin",
    .linux => "linux",
    else => @tagName(builtin.os.tag),
};

/// The Zig toolchain this binary was built with.
pub const zig_version = builtin.zig_version_string;

/// The full one-line banner, matching CRuby's `ruby -v` / `RUBY_DESCRIPTION`
/// shape: `<engine> <version> (<date> <branch> <rev>) [<platform>]`, with the
/// building Zig version appended (ZRuby-specific, no CRuby counterpart).
pub const description = std.fmt.comptimePrint(
    "{s} {s} ({s} {s} {s}) [{s}] +zig {s}",
    .{ engine, version, build_options.git_date, build_options.git_branch, revision, platform, zig_version },
);
