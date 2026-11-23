const std = @import("std");
const c = @import("prism_c");
const encoding = @import("../encoding.zig");
const transcode = @import("../transcode.zig");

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
            const cast: *const c.pm_def_node_t = @ptrCast(@alignCast(node));
            scope.*.parameters = @ptrCast(cast.*.parameters);
            scope.*.body = cast.*.body;
            scope.*.locals = cast.*.locals;
        },
        c.PM_PROGRAM_NODE => {
            const cast: *const c.pm_program_node_t = @ptrCast(@alignCast(node));
            scope.*.body = @ptrCast(cast.*.statements);
            scope.*.locals = cast.*.locals;
        },
        c.PM_CLASS_NODE => {
            const cast: *const c.pm_class_node_t = @ptrCast(@alignCast(node));
            scope.*.parameters = null;
            scope.*.body = cast.*.body;
            scope.*.locals = cast.*.locals;
        },
        c.PM_MODULE_NODE => {
            const cast: *const c.pm_module_node_t = @ptrCast(@alignCast(node));
            scope.*.parameters = null;
            scope.*.body = cast.*.body;
            scope.*.locals = cast.*.locals;
        },
        c.PM_SINGLETON_CLASS_NODE => {
            const cast: *const c.pm_singleton_class_node_t = @ptrCast(@alignCast(node));
            scope.*.parameters = null;
            scope.*.body = cast.*.body;
            scope.*.locals = cast.*.locals;
        },
        c.PM_BLOCK_NODE => {
            const cast: *const c.pm_block_node_t = @ptrCast(@alignCast(node));
            scope.*.parameters = cast.*.parameters;
            scope.*.body = cast.*.body;
            scope.*.locals = cast.*.locals;
        },
        c.PM_LAMBDA_NODE => {
            const cast: *const c.pm_lambda_node_t = @ptrCast(@alignCast(node));
            scope.*.parameters = cast.*.parameters;
            scope.*.body = cast.*.body;
            scope.*.locals = cast.*.locals;
        },
        // A `for` body is a block with no locals of its own: Prism puts them all
        // in the enclosing scope.
        c.PM_FOR_NODE => {
            const cast: *const c.pm_for_node_t = @ptrCast(@alignCast(node));
            scope.*.parameters = null;
            scope.*.body = @ptrCast(cast.*.statements);
        },
        c.PM_POST_EXECUTION_NODE => {
            const cast: *const c.pm_post_execution_node_t = @ptrCast(@alignCast(node));
            scope.*.parameters = null;
            scope.*.body = @ptrCast(cast.*.statements);
        },
        else => {
            std.debug.print("unknown type {s}\n", .{c.pm_node_type(node.*.type)});
            return error.NotImplementedError;
        },
    }
}

/// Parse options. Every string handed in has to outlive the parse.
pub const Options = struct {
    raw: *c.pm_options_t,

    pub fn init() !Options {
        return .{ .raw = c.pm_options_new() orelse return error.OutOfMemory };
    }

    pub fn deinit(self: Options) void {
        c.pm_options_free(self.raw);
    }

    pub fn line(self: Options, n: i32) void {
        c.pm_options_line_set(self.raw, n);
    }

    pub fn frozenStringLiteral(self: Options, frozen: bool) void {
        c.pm_options_frozen_string_literal_set(self.raw, frozen);
    }

    /// Give every comment an owning node, which `pm_node_comment` then reports.
    pub fn attachComments(self: Options, attach: bool) void {
        c.pm_options_attach_comments_set(self.raw, attach);
    }

    /// Read the source as UTF-8 whatever its magic comment says.
    pub fn lockUtf8(self: Options) void {
        c.pm_options_encoding_set(self.raw, "UTF-8");
        c.pm_options_encoding_locked_set(self.raw, true);
    }

    /// The name syntax errors are reported under.
    pub fn filepath(self: Options, path: [:0]const u8) void {
        c.pm_options_filepath_set(self.raw, path.ptr);
    }

    /// Room for `count` enclosing scopes, outermost first.
    pub fn scopes(self: Options, count: usize) !void {
        if (!c.pm_options_scopes_init(self.raw, count)) return error.OutOfMemory;
    }

    pub fn scope(self: Options, index: usize, locals: []const []const u8) void {
        const ps = c.pm_options_scope_mut(self.raw, index);
        c.pm_options_scope_init(ps, locals.len);
        for (locals, 0..) |name, j| c.pm_string_init(c.pm_options_scope_local_mut(ps, j), name.ptr, name.len);
    }
};

pub const Prism = struct {
    arena: *c.pm_arena_t,
    parser: *c.pm_parser_t,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, src: []const u8, opts: ?Options) !*Prism {
        const self = try allocator.create(Prism);
        errdefer allocator.destroy(self);
        const arena = c.pm_arena_new() orelse return error.OutOfMemory;
        errdefer c.pm_arena_free(arena);
        const parser = c.pm_parser_new(arena, src.ptr, src.len, if (opts) |o| o.raw else null) orelse return error.OutOfMemory;
        self.* = .{ .arena = arena, .parser = parser, .allocator = allocator };
        return self;
    }

    pub fn parse(self: *Prism) *c.pm_node_t {
        return c.pm_parse(self.parser);
    }

    pub fn hasErrors(self: *const Prism) bool {
        return c.pm_parser_errors_size(self.parser) > 0;
    }

    pub fn encodingIndex(self: *Prism) encoding.Index {
        return encodingIndexOf(self.parser);
    }

    pub fn deinit(self: *Prism) void {
        c.pm_parser_free(self.parser);
        c.pm_arena_free(self.arena);
        self.allocator.destroy(self);
    }

    pub fn unwrapString(node: *const c.pm_string_node_t) []const u8 {
        return stringBytes(&node.unescaped);
    }

    pub fn unwrapSymbol(node: *const c.pm_symbol_node_t) []const u8 {
        return stringBytes(&node.unescaped);
    }
};

/// An empty literal such as `//` or `:""` has no source pointer at all.
fn stringBytes(str: *const c.pm_string_t) []const u8 {
    const src = c.pm_string_source(str) orelse return &.{};
    return src[0..c.pm_string_length(str)];
}

/// The whole source being parsed.
pub fn source(parser: *const c.pm_parser_t) []const u8 {
    const start = c.pm_parser_start(parser);
    return start[0 .. @intFromPtr(c.pm_parser_end(parser)) - @intFromPtr(start)];
}

/// The source text of a location.
pub fn text(parser: *const c.pm_parser_t, loc: c.pm_location_t) []const u8 {
    return source(parser)[loc.start..][0..loc.length];
}

pub fn locEnd(loc: c.pm_location_t) u32 {
    return loc.start + loc.length;
}

/// The line `offset` is on, counting from the parse's first line.
pub fn lineAt(parser: *const c.pm_parser_t, offset: u32) i32 {
    return c.pm_line_offset_list_line_column(c.pm_parser_line_offsets(parser), offset, c.pm_parser_start_line(parser)).line;
}

pub fn constant(parser: *const c.pm_parser_t, id: c.pm_constant_id_t) []const u8 {
    const cn = c.pm_parser_constant(parser, id);
    return c.pm_constant_start(cn)[0..c.pm_constant_length(cn)];
}

/// Prism's own syntax error report, the text CRuby puts in a SyntaxError.
pub fn errorsText(parser: *const c.pm_parser_t, allocator: std.mem.Allocator) ![]const u8 {
    const buf = c.pm_buffer_new() orelse return error.OutOfMemory;
    defer c.pm_buffer_free(buf);
    _ = c.pm_errors_format(parser, buf, c.PM_ERRORS_FORMAT_PLAIN);
    return try allocator.dupe(u8, c.pm_buffer_value(buf)[0..c.pm_buffer_length(buf)]);
}

/// Parse `src` and write Prism's own pretty-printed tree for it, the text Ruby's
/// `Prism.parse(src).value.inspect` shows.
pub fn printAst(allocator: std.mem.Allocator, src: []const u8, w: *std.Io.Writer) !void {
    const p = try Prism.init(allocator, src, null);
    defer p.deinit();
    const root = p.parse();

    const buf = c.pm_buffer_new() orelse return error.OutOfMemory;
    defer c.pm_buffer_free(buf);
    c.pm_prettyprint(buf, p.parser, root);
    try w.writeAll(c.pm_buffer_value(buf)[0..c.pm_buffer_length(buf)]);
}

/// The encoding a parsed source was read in, settled by the time `parse`
/// returns. Prism names its encodings the way `Encoding.find` does, so the
/// registry answers without a second mapping to keep in step.
pub fn encodingIndexOf(parser: *const c.pm_parser_t) encoding.Index {
    return encoding.fromName(std.mem.span(c.pm_parser_encoding_name(parser))) orelse .utf_8;
}

/// What a literal in a parsed source carries.
pub fn encOf(parser: *const c.pm_parser_t) encoding.Enc {
    return if (encodingIndexOf(parser) == .ascii_8bit) .ascii_8bit else .utf_8;
}

/// `code` converted to UTF-8 when its magic comment names anything but UTF-8
/// or binary, null when it parses as it is. Parse the result with
/// `Options.lockUtf8`, since the comment is still in it.
pub fn sourceAsUtf8(alloc: std.mem.Allocator, code: []const u8) error{ OutOfMemory, InvalidSourceEncoding }!?[]u8 {
    // The comment only counts on the first line, or the second after a shebang.
    var end: usize = 0;
    for (0..2) |_| {
        end = if (std.mem.indexOfScalarPos(u8, code, end, '\n')) |nl| nl + 1 else code.len;
    }
    const probe = try Prism.init(alloc, code[0..end], null);
    defer probe.deinit();
    _ = probe.parse();
    const idx = encodingIndexOf(probe.parser);
    if (idx == .utf_8 or idx == .ascii_8bit) return null;

    var ctx: transcode.Context = .{};
    defer ctx.deinit(alloc);
    return try transcode.allocateConvertedString(alloc, &ctx, encoding.name(idx), "UTF-8", code) orelse
        error.InvalidSourceEncoding;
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
    const parser = try Prism.init(std.testing.allocator, "", null);
    defer parser.deinit();
}

test "parse something" {
    const parser = try Prism.init(std.testing.allocator, "5 + 7", null);
    defer parser.deinit();
    const root = parser.parse();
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

test "a source in a legacy encoding is converted to UTF-8 and parsed locked" {
    const mem = std.testing.allocator;
    const utf8 = (try sourceAsUtf8(mem, "#!ruby\n# encoding: iso-8859-1\nx = '\xe9'\n")).?;
    defer mem.free(utf8);
    try std.testing.expectEqualStrings("#!ruby\n# encoding: iso-8859-1\nx = '\xc3\xa9'\n", utf8);

    const opts = try Options.init();
    defer opts.deinit();
    opts.lockUtf8();
    const parser = try Prism.init(mem, utf8, opts);
    defer parser.deinit();
    _ = parser.parse();
    try std.testing.expectEqual(encoding.Index.utf_8, parser.encodingIndex());
}

test "a magic comment past the second line, or naming UTF-8 or binary, converts nothing" {
    const mem = std.testing.allocator;
    try std.testing.expectEqual(null, try sourceAsUtf8(mem, "x = 1\ny = 2\n# encoding: iso-8859-1\n"));
    try std.testing.expectEqual(null, try sourceAsUtf8(mem, "# encoding: utf-8\nx = 1\n"));
    try std.testing.expectEqual(null, try sourceAsUtf8(mem, "# encoding: us-ascii\nx = 1\n"));
    try std.testing.expectEqual(null, try sourceAsUtf8(mem, "# encoding: binary\nx = '\xff'\n"));
    try std.testing.expectEqual(null, try sourceAsUtf8(mem, ""));
}

test "a source that is not valid in the encoding it names is refused" {
    try std.testing.expectError(error.InvalidSourceEncoding, sourceAsUtf8(std.testing.allocator, "# encoding: shift_jis\nx = '\x82'\n"));
}

test "a source with no magic comment is UTF-8" {
    const parser = try Prism.init(std.testing.allocator, "x = 1\n", null);
    defer parser.deinit();
    _ = parser.parse();
    try std.testing.expectEqual(encoding.Index.utf_8, parser.encodingIndex());
}

/// The first `def NAME` reachable from `node`, descending program/class/module
/// bodies. Enough to find a method in a builtin; not a general visitor.
fn findDefNamed(parser: *const c.pm_parser_t, node: ?*const c.pm_node_t, name: []const u8) ?*const c.pm_def_node_t {
    const n = node orelse return null;
    switch (n.type) {
        c.PM_DEF_NODE => {
            const d: *const c.pm_def_node_t = @ptrCast(@alignCast(n));
            return if (std.mem.eql(u8, text(parser, d.name_loc), name)) d else null;
        },
        c.PM_PROGRAM_NODE => {
            const p: *const c.pm_program_node_t = @ptrCast(@alignCast(n));
            return findDefNamed(parser, @ptrCast(p.statements), name);
        },
        c.PM_CLASS_NODE => {
            const cl: *const c.pm_class_node_t = @ptrCast(@alignCast(n));
            return findDefNamed(parser, @ptrCast(cl.body), name);
        },
        c.PM_MODULE_NODE => {
            const m: *const c.pm_module_node_t = @ptrCast(@alignCast(n));
            return findDefNamed(parser, @ptrCast(m.body), name);
        },
        c.PM_STATEMENTS_NODE => {
            const s: *const c.pm_statements_node_t = @ptrCast(@alignCast(n));
            var i: usize = 0;
            while (i < s.body.size) : (i += 1) {
                if (findDefNamed(parser, @ptrCast(s.body.nodes[i]), name)) |d| return d;
            }
            return null;
        },
        c.PM_IF_NODE => {
            const if_node: *const c.pm_if_node_t = @ptrCast(@alignCast(n));
            return findDefNamed(parser, @ptrCast(if_node.statements), name);
        },
        else => return null,
    }
}

/// A comment prism collected while parsing. Its bounds are offsets into the same
/// source as every node's `location`, so a comment can be joined to a node by
/// comparing them — see `precedingComment`.
pub const Comment = struct {
    text: []const u8, // includes the leading `#` (or the whole `=begin`..`=end`)
    start: u32,
    end: u32,
    kind: c.pm_comment_type_t, // PM_COMMENT_INLINE | PM_COMMENT_EMBDOC
};

/// The nearest comment ending at or before `offset`, whatever lies between.
fn commentEndingBefore(parser: *const c.pm_parser_t, offset: u32) ?Comment {
    var best: ?Comment = null;
    var it = c.pm_parser_comments_first(parser);
    while (it) |cm| : (it = c.pm_comment_next(cm)) {
        const loc = c.pm_comment_location(cm);
        const end = locEnd(loc);
        if (end <= offset and (best == null or end > best.?.end)) {
            best = .{ .text = text(parser, loc), .start = loc.start, .end = end, .kind = c.pm_comment_type(cm) };
        }
    }
    return best;
}

/// Whether `from` reaches `offset` through whitespace alone — what makes a
/// comment *leading* rather than just earlier in the file.
fn onlyBlankUntil(parser: *const c.pm_parser_t, from: u32, offset: u32) bool {
    for (source(parser)[from..offset]) |ch| switch (ch) {
        ' ', '\t', '\r', '\n' => {},
        else => return false,
    };
    return true;
}

fn onlyBlankBeforeOnLine(parser: *const c.pm_parser_t, start: u32) bool {
    const src = source(parser);
    var i = start;
    while (i > 0) {
        i -= 1;
        switch (src[i]) {
            '\n', '\r' => return true,
            ' ', '\t' => {},
            else => return false,
        }
    }
    return true;
}

pub fn precedingComment(parser: *const c.pm_parser_t, node: *const c.pm_node_t) ?Comment {
    const node_start = node.location.start;
    const b = commentEndingBefore(parser, node_start) orelse return null;
    return if (onlyBlankUntil(parser, b.end, node_start)) b else null;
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
    at: u32,

    pub fn next(self: *LeadingComments) ?Comment {
        const cm = commentEndingBefore(self.parser, self.at) orelse return null;
        if (!onlyBlankUntil(self.parser, cm.end, self.at)) return null;
        if (!onlyBlankBeforeOnLine(self.parser, cm.start)) return null;
        self.at = cm.start;
        return cm;
    }
};

pub fn leadingComments(parser: *const c.pm_parser_t, node: *const c.pm_node_t) LeadingComments {
    return .{ .parser = parser, .at = node.location.start };
}

pub const Span = struct { start: u32, end: u32 };

/// Comments inside a class/module body, excluding comments inside nested
/// `class`, `module`, `singleton_class`, or `def` nodes.
pub fn classBodyComments(
    alloc: std.mem.Allocator,
    parser: *const c.pm_parser_t,
    body: ?*const c.pm_node_t,
    start: u32,
    end: u32,
) ![]Comment {
    var nested: std.ArrayList(Span) = .empty;
    defer nested.deinit(alloc);
    if (body) |b| try collectNestedScopeSpans(alloc, b, &nested);

    var out: std.ArrayList(Comment) = .empty;
    var it = c.pm_parser_comments_first(parser);
    while (it) |cm| : (it = c.pm_comment_next(cm)) {
        const loc = c.pm_comment_location(cm);
        const cm_end = locEnd(loc);
        if (loc.start < start or cm_end > end) continue;
        const in_nested = for (nested.items) |sp| {
            if (loc.start >= sp.start and cm_end <= sp.end) break true;
        } else false;
        if (in_nested) continue;
        try out.append(alloc, .{ .text = text(parser, loc), .start = loc.start, .end = cm_end, .kind = c.pm_comment_type(cm) });
    }
    return out.toOwnedSlice(alloc);
}

fn collectNestedScopeSpans(alloc: std.mem.Allocator, node: *const c.pm_node_t, out: *std.ArrayList(Span)) !void {
    switch (c.PM_NODE_TYPE(node)) {
        c.PM_CLASS_NODE, c.PM_MODULE_NODE, c.PM_SINGLETON_CLASS_NODE, c.PM_DEF_NODE => {
            try out.append(alloc, .{ .start = node.location.start, .end = locEnd(node.location) });
        },
        c.PM_STATEMENTS_NODE => {
            const stmts: *const c.pm_statements_node_t = @ptrCast(@alignCast(node));
            for (stmts.*.body.nodes[0..stmts.*.body.size]) |child| {
                try collectNestedScopeSpans(alloc, child, out);
            }
        },
        else => {},
    }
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

    const parser = try Prism.init(std.testing.allocator, src, null);
    defer parser.deinit();
    const root = parser.parse();

    const each = findDefNamed(parser.parser, root, "each") orelse return error.DefNotFound;

    const self_type = annotatedSelfType(parser.parser, &each.base) orelse return error.NoRbsSelf;
    try std.testing.expectEqualStrings("Array", self_type);
}

test "trailing comments on preceding lines are not leading comments" {
    const src =
        \\if foo # :nodoc:
        \\  def bar
        \\  end
        \\end
    ;
    const parser = try Prism.init(std.testing.allocator, src, null);
    defer parser.deinit();
    const root = parser.parse();

    const bar = findDefNamed(parser.parser, root, "bar") orelse return error.DefNotFound;
    var it = leadingComments(parser.parser, &bar.base);
    try std.testing.expect(it.next() == null);
}
