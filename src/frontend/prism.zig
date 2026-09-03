const std = @import("std");
const c = @import("prism_c");
const encoding = @import("../encoding.zig");

pub const pm_scope_node_t = extern struct {
    base: c.pm_node_t,
    previous: ?*const pm_scope_node_t,
    ast_node: *const c.pm_node_t,
    parameters: ?*const c.pm_node_t,
    body: ?*const c.pm_node_t,
    locals: c.pm_constant_id_list_t,
};

fn scope_node_init(node: *const c.pm_node_t, scope: *pm_scope_node_t, prev: ?*pm_scope_node_t) !void {
    scope.*.previous = prev;

    switch (node.*.type) {
        c.PM_DEF_NODE => {
            const cast: *const c.pm_def_node_t = @ptrCast(node);
            scope.*.parameters = @ptrCast(cast.*.parameters);
            scope.*.body = cast.*.body;
            scope.*.locals = cast.*.locals;
        },
        c.PM_PROGRAM_NODE => {
            const cast: *const c.pm_program_node_t = @ptrCast(node);
            scope.*.body = @ptrCast(cast.*.statements);
            scope.*.locals = cast.*.locals;
        },
        c.PM_CLASS_NODE => {
            const cast: *const c.pm_class_node_t = @ptrCast(node);
            scope.*.parameters = null;
            scope.*.body = cast.*.body;
            scope.*.locals = cast.*.locals;
        },
        c.PM_MODULE_NODE => {
            const cast: *const c.pm_module_node_t = @ptrCast(node);
            scope.*.parameters = null;
            scope.*.body = cast.*.body;
            scope.*.locals = cast.*.locals;
        },
        c.PM_SINGLETON_CLASS_NODE => {
            const cast: *const c.pm_singleton_class_node_t = @ptrCast(node);
            scope.*.parameters = null;
            scope.*.body = cast.*.body;
            scope.*.locals = cast.*.locals;
        },
        c.PM_BLOCK_NODE => {
            const cast: *const c.pm_block_node_t = @ptrCast(node);
            scope.*.parameters = cast.*.parameters;
            scope.*.body = cast.*.body;
            scope.*.locals = cast.*.locals;
        },
        c.PM_LAMBDA_NODE => {
            const cast: *const c.pm_lambda_node_t = @ptrCast(node);
            scope.*.parameters = cast.*.parameters;
            scope.*.body = cast.*.body;
            scope.*.locals = cast.*.locals;
        },
        else => {
            std.debug.print("unknown type {s}\n", .{c.pm_node_type_to_str(node.*.type)});
            return error.NotImplementedError;
        },
    }
}

pub const Prism = struct {
    parser: *c.pm_parser_t,
    initialized: bool,
    allocator: std.mem.Allocator,

    pub fn newParserCtx(allocator: std.mem.Allocator) !*Prism {
        const self = try allocator.create(Prism);
        const parser = try allocator.create(c.pm_parser_t);
        self.* = .{
            .parser = parser,
            .initialized = false,
            .allocator = allocator,
        };
        return self;
    }

    pub fn init(self: *Prism, src: []const u8, file_size: usize, opts: ?*const c.pm_options_t) void {
        c.pm_parser_init(self.parser, src.ptr, file_size, opts);
        self.initialized = true;
    }

    pub fn parse(self: *Prism) *c.pm_node_t {
        return c.pm_parse(self.parser);
    }

    pub fn encodingIndex(self: *Prism) encoding.Index {
        return encodingIndexOf(self.parser);
    }

    pub fn deinit(self: *Prism) void {
        if (self.initialized) {
            c.pm_parser_free(self.parser);
        }
        self.allocator.destroy(self.parser);
        self.allocator.destroy(self);
    }

    pub fn nodeDestroy(self: *Prism, node: *c.pm_node_t) void {
        c.pm_node_destroy(self.parser, node);
    }

    pub fn unwrapString(node: *const c.pm_string_node_t) []const u8 {
        // An empty literal such as `//` has no source pointer at all.
        const src = c.pm_string_source(&node.unescaped) orelse return &.{};
        return src[0..(c.pm_string_length(&node.unescaped))];
    }

    pub fn unwrapSymbol(node: *const c.pm_symbol_node_t) []const u8 {
        return c.pm_string_source(&node.unescaped)[0..(c.pm_string_length(&node.unescaped))];
    }
};

/// The encoding a parsed source was read in, settled by the time `parse`
/// returns. Prism names its encodings the way `Encoding.find` does, so the
/// registry answers without a second mapping to keep in step.
pub fn encodingIndexOf(parser: *const c.pm_parser_t) encoding.Index {
    return encoding.fromName(std.mem.span(parser.encoding.*.name)) orelse .utf_8;
}

pub fn pmNewScopeNode(node: *const c.pm_node_t) !pm_scope_node_t {
    var scope_node: pm_scope_node_t = .{ .base = .{
        .type = c.PM_SCOPE_NODE,
    }, .previous = null, .ast_node = node, .parameters = null, .body = null, .locals = .{ .size = 0, .capacity = 0, .ids = null } };
    try scope_node_init(node, &scope_node, null);
    return scope_node;
}

test "parse nothing" {
    // Make sure there's no memory leak
    const parser = try Prism.newParserCtx(std.testing.allocator);
    defer parser.deinit();
}

test "parse something" {
    const parser = try Prism.newParserCtx(std.testing.allocator);
    defer parser.deinit();
    const code = "5 + 7";
    parser.init(code, code.len, null);
    const root = parser.parse();
    defer parser.nodeDestroy(root);
    try std.testing.expectEqual(root.type, c.PM_PROGRAM_NODE);
}

test "every encoding prism can parse in is one we know" {
    for (0..@as(usize, c.PM_ENCODING_MAXIMUM)) |i| {
        const name = std.mem.span(c.pm_encodings[i].name);
        std.testing.expect(encoding.fromName(name) != null) catch |e| {
            std.debug.print("prism encoding {d} '{s}' is not in the registry\n", .{ i, name });
            return e;
        };
    }
}

test "a magic comment sets the source encoding" {
    const parser = try Prism.newParserCtx(std.testing.allocator);
    defer parser.deinit();
    const code = "# encoding: iso-8859-1\nx = 1\n";
    parser.init(code, code.len, null);
    const root = parser.parse();
    defer parser.nodeDestroy(root);
    try std.testing.expectEqual(encoding.Index.iso_8859_1, parser.encodingIndex());
}

test "a source with no magic comment is UTF-8" {
    const parser = try Prism.newParserCtx(std.testing.allocator);
    defer parser.deinit();
    const code = "x = 1\n";
    parser.init(code, code.len, null);
    const root = parser.parse();
    defer parser.nodeDestroy(root);
    try std.testing.expectEqual(encoding.Index.utf_8, parser.encodingIndex());
}
