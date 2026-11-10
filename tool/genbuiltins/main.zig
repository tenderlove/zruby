const std = @import("std");
const builtins = @import("builtins");
const iseq_binary = builtins.iseq_binary;
const primitive = builtins.primitive;

pub fn main(init: std.process.Init) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const io = init.io;

    var args = try init.minimal.args.iterateAllocator(scratch);
    defer args.deinit();

    _ = args.next(); // exe
    const out_dir_path = args.next() orelse {
        std.debug.print("Usage: genbuiltins <output_dir>\n", .{});
        return error.InvalidArgs;
    };

    // 1. Release bundle: core features, base primitives only
    const release_encoded = try builtins.compileFeatures(scratch, &builtins.core_features, &primitive.base_table);
    const release_hash = iseq_binary.computeTargetHashForTable(&primitive.base_table);
    const release_bytes = try iseq_binary.dumpWithTargetHash(scratch, release_encoded, release_hash);

    // 2. Test/Debug bundle: all features, all primitives
    const test_encoded = try builtins.compileFeatures(scratch, &builtins.all_features, &primitive.all_table);
    const test_hash = iseq_binary.computeTargetHashForTable(&primitive.all_table);
    const test_bytes = try iseq_binary.dumpWithTargetHash(scratch, test_encoded, test_hash);

    var out_dir = try std.Io.Dir.cwd().createDirPathOpen(io, out_dir_path, .{});
    defer out_dir.close(io);

    try out_dir.writeFile(io, .{ .sub_path = "builtins.bin", .data = release_bytes });
    try out_dir.writeFile(io, .{ .sub_path = "builtins_test.bin", .data = test_bytes });
    try out_dir.writeFile(io, .{
        .sub_path = "builtins_data.zig",
        .data =
        \\pub const release_data: []align(8) const u8 = @alignCast(@embedFile("builtins.bin"));
        \\pub const test_data: []align(8) const u8 = @alignCast(@embedFile("builtins_test.bin"));
        \\
        ,
    });
}
