//! Shows a profile in the Firefox Profiler the way samply does: serve it from a local
//! HTTP server that allows cross-origin reads, and point the browser at
//! `profiler.firefox.com/from-url/<that url>`. Serves until the process is interrupted.
const std = @import("std");
const builtin = @import("builtin");

pub fn serve(io: std.Io, gpa: std.mem.Allocator, json: []const u8) !void {
    const loopback = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try loopback.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);

    const local = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/profile.json", .{server.socket.address.getPort()});
    defer gpa.free(local);
    var page: std.ArrayList(u8) = .empty;
    defer page.deinit(gpa);
    try page.appendSlice(gpa, "https://profiler.firefox.com/from-url/");
    try percentEncode(&page, gpa, local);
    try page.append(gpa, '/');

    var ebuf: [1024]u8 = undefined;
    var err_out = std.Io.File.stderr().writerStreaming(io, &ebuf);
    const stderr = &err_out.interface;
    try stderr.print("serving the profile at {s}\nopening {s}\npress Ctrl-C to stop\n", .{ local, page.items });
    try stderr.flush();

    const opener: []const u8 = if (builtin.os.tag == .macos) "open" else "xdg-open";
    var browser: ?std.process.Child = std.process.spawn(io, .{ .argv = &.{ opener, page.items } }) catch |err| blk: {
        try stderr.print("could not run {s} ({s}); open the link yourself\n", .{ opener, @errorName(err) });
        try stderr.flush();
        break :blk null;
    };
    if (browser) |*child| _ = child.wait(io) catch {};

    // The program may have trapped INT; Ctrl-C should end this, not run its handler.
    std.posix.sigaction(.INT, &.{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    }, null);

    while (true) {
        var stream = server.accept(io) catch |err| switch (err) {
            error.Canceled => return,
            else => continue,
        };
        defer stream.close(io);
        var rbuf: [8192]u8 = undefined;
        var wbuf: [8192]u8 = undefined;
        var reader = stream.reader(io, &rbuf);
        var writer = stream.writer(io, &wbuf);
        var http = std.http.Server.init(&reader.interface, &writer.interface);
        var request = http.receiveHead() catch continue;
        answer(&request, json) catch {};
    }
}

const cors: std.http.Header = .{ .name = "access-control-allow-origin", .value = "*" };

fn answer(request: *std.http.Server.Request, json: []const u8) !void {
    if (request.head.method == .OPTIONS) {
        return request.respond("", .{ .status = .no_content, .keep_alive = false, .extra_headers = &.{
            cors,
            .{ .name = "access-control-allow-methods", .value = "GET, HEAD, OPTIONS" },
            .{ .name = "access-control-allow-headers", .value = "*" },
        } });
    }
    if (!std.mem.eql(u8, request.head.target, "/profile.json")) {
        return request.respond("not found\n", .{ .status = .not_found, .keep_alive = false, .extra_headers = &.{cors} });
    }
    return request.respond(json, .{ .keep_alive = false, .extra_headers = &.{
        cors,
        .{ .name = "content-type", .value = "application/json" },
    } });
}

fn percentEncode(out: *std.ArrayList(u8), gpa: std.mem.Allocator, s: []const u8) !void {
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~') {
            try out.append(gpa, c);
        } else {
            var hex: [3]u8 = undefined;
            try out.appendSlice(gpa, try std.fmt.bufPrint(&hex, "%{X:0>2}", .{c}));
        }
    }
}

test "the profiler page URL carries the local URL percent-encoded" {
    const gpa = std.testing.allocator;
    var page: std.ArrayList(u8) = .empty;
    defer page.deinit(gpa);
    try percentEncode(&page, gpa, "http://127.0.0.1:3000/profile.json");
    try std.testing.expectEqualStrings("http%3A%2F%2F127.0.0.1%3A3000%2Fprofile.json", page.items);
}
