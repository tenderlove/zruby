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
        // A `for` body is a block with no locals of its own: Prism puts them all
        // in the enclosing scope.
        c.PM_FOR_NODE => {
            const cast: *const c.pm_for_node_t = @ptrCast(node);
            scope.*.parameters = null;
            scope.*.body = @ptrCast(cast.*.statements);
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
        // `:""` has no source pointer either.
        const src = c.pm_string_source(&node.unescaped) orelse return &.{};
        return src[0..(c.pm_string_length(&node.unescaped))];
    }
};

/// The encoding a parsed source was read in, settled by the time `parse`
/// returns. Prism names its encodings the way `Encoding.find` does, so the
/// registry answers without a second mapping to keep in step.
/// Parse `src` and write Prism's own pretty-printed tree for it, the text Ruby's
/// `Prism.parse(src).value.inspect` shows.
pub fn printAst(allocator: std.mem.Allocator, src: []const u8, w: *std.Io.Writer) !void {
    const p = try Prism.newParserCtx(allocator);
    defer p.deinit();
    p.init(src, src.len, null);
    const root = p.parse();
    defer p.nodeDestroy(root);

    var buf: c.pm_buffer_t = undefined;
    if (!c.pm_buffer_init(&buf)) return error.OutOfMemory;
    defer c.pm_buffer_free(&buf);
    c.pm_prettyprint(&buf, p.parser, root);
    try w.writeAll(c.pm_buffer_value(&buf)[0..c.pm_buffer_length(&buf)]);
}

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

/// The source text of a location (into the parser's buffer).
fn locText(loc: c.pm_location_t) []const u8 {
    const s: [*]const u8 = @ptrCast(loc.start);
    return s[0..(@intFromPtr(loc.end) - @intFromPtr(s))];
}

/// The first `def NAME` reachable from `node`, descending program/class/module
/// bodies. Enough to find a method in a builtin; not a general visitor.
fn findDefNamed(node: ?*const c.pm_node_t, name: []const u8) ?*const c.pm_def_node_t {
    const n = node orelse return null;
    switch (n.type) {
        c.PM_DEF_NODE => {
            const d: *const c.pm_def_node_t = @ptrCast(@alignCast(n));
            return if (std.mem.eql(u8, locText(d.name_loc), name)) d else null;
        },
        c.PM_PROGRAM_NODE => {
            const p: *const c.pm_program_node_t = @ptrCast(@alignCast(n));
            return findDefNamed(@ptrCast(p.statements), name);
        },
        c.PM_CLASS_NODE => {
            const cl: *const c.pm_class_node_t = @ptrCast(@alignCast(n));
            return findDefNamed(@ptrCast(cl.body), name);
        },
        c.PM_MODULE_NODE => {
            const m: *const c.pm_module_node_t = @ptrCast(@alignCast(n));
            return findDefNamed(@ptrCast(m.body), name);
        },
        c.PM_STATEMENTS_NODE => {
            const s: *const c.pm_statements_node_t = @ptrCast(@alignCast(n));
            var i: usize = 0;
            while (i < s.body.size) : (i += 1) {
                if (findDefNamed(@ptrCast(s.body.nodes[i]), name)) |d| return d;
            }
            return null;
        },
        else => return null,
    }
}

/// A comment prism collected while parsing. `text` (and the bounds) point into
/// the same source buffer as every node's `location`, so a comment can be joined
/// to a node by comparing offsets — see `precedingComment`.
pub const Comment = struct {
    text: []const u8, // includes the leading `#` (or the whole `=begin`..`=end`)
    start: [*]const u8,
    end: [*]const u8,
    kind: c.pm_comment_type_t, // PM_COMMENT_INLINE | PM_COMMENT_EMBDOC
};

/// The nearest comment ending at or before `offset`, whatever lies between.
fn commentEndingBefore(parser: *const c.pm_parser_t, offset: usize) ?Comment {
    var best: ?Comment = null;
    var it: ?*c.pm_list_node_t = parser.comment_list.head;
    while (it) |ln| : (it = ln.next) {
        const cm: *c.pm_comment_t = @ptrCast(ln); // the list node is the first field
        const end = @intFromPtr(cm.location.end);
        if (end <= offset and (best == null or end > @intFromPtr(best.?.end))) {
            const s: [*]const u8 = @ptrCast(cm.location.start);
            const e: [*]const u8 = @ptrCast(cm.location.end);
            best = .{ .text = s[0..(end - @intFromPtr(s))], .start = s, .end = e, .kind = cm.type };
        }
    }
    return best;
}

/// Whether `from` reaches `offset` through whitespace alone — what makes a
/// comment *leading* rather than just earlier in the file.
fn onlyBlankUntil(from: [*]const u8, offset: usize) bool {
    for (from[0..(offset - @intFromPtr(from))]) |ch| switch (ch) {
        ' ', '\t', '\r', '\n' => {},
        else => return false,
    };
    return true;
}

pub fn precedingComment(parser: *const c.pm_parser_t, node: *const c.pm_node_t) ?Comment {
    const node_start = @intFromPtr(node.location.start);
    const b = commentEndingBefore(parser, node_start) orelse return null;
    return if (onlyBlankUntil(b.end, node_start)) b else null;
}

/// The run of comments directly above a node, nearest first.
///
/// An rbs-inline annotation block is several lines whose order is up to whoever
/// wrote it — a `#:` method type, an `@rbs self:`, a sentence of prose — so a
/// reader that looks only at the line touching the `def` finds whichever one
/// happens to be last. That is how inserting a `#:` above `Array#each` silently
/// took away its `self` guard, and with it every fold that guard was buying.
pub const LeadingComments = struct {
    parser: *const c.pm_parser_t,
    at: usize,

    pub fn next(self: *LeadingComments) ?Comment {
        const cm = commentEndingBefore(self.parser, self.at) orelse return null;
        if (!onlyBlankUntil(cm.end, self.at)) return null;
        self.at = @intFromPtr(cm.start);
        return cm;
    }
};

pub fn leadingComments(parser: *const c.pm_parser_t, node: *const c.pm_node_t) LeadingComments {
    return .{ .parser = parser, .at = @intFromPtr(node.location.start) };
}

/// Pull the type out of an rbs-inline self annotation: `# @rbs self: <Type>`.
pub fn rbsSelfType(comment_text: []const u8) ?[]const u8 {
    if (comment_text.len == 0 or comment_text[0] != '#') return null;
    const body = std.mem.trim(u8, comment_text[1..], " \t");
    const marker = "@rbs self:";
    if (!std.mem.startsWith(u8, body, marker)) return null;
    return std.mem.trim(u8, body[marker.len..], " \t");
}

/// The one-call convenience the compiler wants: the `# @rbs self: <Type>` type
/// declared on `node`'s leading comment, or null. `node` is typically a def.
pub fn annotatedSelfType(parser: *const c.pm_parser_t, node: *const c.pm_node_t) ?[]const u8 {
    var it = leadingComments(parser, node);
    while (it.next()) |cm| {
        if (rbsSelfType(cm.text)) |t| return t;
    }
    return null;
}

test "extract the rbs-inline self type on Array#each" {
    const src = @embedFile("../builtin/array.rb");

    const parser = try Prism.newParserCtx(std.testing.allocator);
    defer parser.deinit();
    parser.init(src, src.len, null);
    const root = parser.parse();
    defer parser.nodeDestroy(root);

    const each = findDefNamed(root, "each") orelse return error.DefNotFound;

    const self_type = annotatedSelfType(parser.parser, &each.base) orelse return error.NoRbsSelf;
    try std.testing.expectEqualStrings("Array", self_type);
}
