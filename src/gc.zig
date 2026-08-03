const build_options = @import("build_options");

const backend = build_options.gc_backend;

pub const Gc = if (backend == .zig)
    @import("gc/dummy.zig").Gc
else
    @import("gc/mmtk.zig").Gc;
