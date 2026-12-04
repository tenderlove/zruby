//! Generates the type lattice's return-type table from the RBS annotations in the
//! builtin Ruby sources.
//!
//!   gentypes OUT.zig src/builtin/foo.rb ...
//!
//! Part of the default build; `build.zig` scans `src/builtin` for the inputs and
//! hands the output to `src/frontend/type_lattice.zig` as the `rbs_signatures`
//! module. Nothing here is committed.
//!
//! Two annotation forms are read, both rbs-inline's:
//!
//!   #: () -> Integer          directly above a `def`, one line per overload
//!   # @rbs!                   a block of raw RBS members, for methods that are
//!   #   def length: () -> Integer   defined in Zig and have no Ruby `def`
//!
//! Prism decides which class a `def` is in and which comments sit above it, and
//! the RBS parser decides what a method type means. Neither judgement is one to
//! re-litigate with a line scanner — a signature silently attached to the wrong
//! class is an unsound optimizer table.
//!
//! This emits the *parsed RBS facts*, not lattice atoms. Mapping a Ruby class
//! name to a type atom is `type_lattice.zig`'s business, because which classes
//! can be keyed at all is a property of the lattice.

const std = @import("std");
const pm = @import("prism_c");
const rbs = @import("rbs_c");

const Allocator = std.mem.Allocator;

/// A class or module body, and the lines it spans.
const Scope = struct {
    name: []const u8,
    kind: []const u8,
    first: i32,
    last: i32,
};

/// One line of generated RBS, and the builtin source line it came from.
const Line = struct {
    text: []const u8,
    origin: ?[]const u8,
};

const Def = struct {
    scope: ?Scope,
    name: []const u8,
    /// Inside `class << obj` for an `obj` that isn't a class, which RBS can't name.
    untyped: bool = false,
};

const Members = struct {
    scope: ?Scope,
    lines: std.ArrayList(Line) = .empty,
};

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print(fmt ++ "\n", args);
    std.process.exit(1);
}

/// Ruby's `String#strip`.
fn strip(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n\x0b\x0c\x00");
}

/// The annotations in one builtin `.rb`, as RBS member lines grouped by the class
/// they belong to.
const Builtin = struct {
    gpa: Allocator,
    path: []const u8,
    parser: *pm.pm_parser_t,
    src: [:0]const u8,
    /// Comment text with the leading `#` removed, by line. Trailing comments are
    /// dropped: they belong to the code on their line, and letting one join the
    /// run above a `def` would attach a signature across a statement.
    comment: std.AutoArrayHashMapUnmanaged(i32, []const u8) = .empty,
    scopes: std.ArrayList(Scope) = .empty,
    defs: std.AutoHashMapUnmanaged(i32, Def) = .empty,
    untyped_depth: u32 = 0,

    fn init(gpa: Allocator, path: []const u8, src: [:0]const u8) !Builtin {
        const arena = pm.pm_arena_new() orelse return error.OutOfMemory;
        const parser = pm.pm_parser_new(arena, src.ptr, src.len, null) orelse return error.OutOfMemory;
        const root = pm.pm_parse(parser);

        if (pm.pm_parser_errors_size(parser) != 0) {
            var msg: std.ArrayList(u8) = .empty;
            var it = pm.pm_parser_errors_first(parser);
            while (it) |d| : (it = pm.pm_diagnostic_next(d)) {
                if (msg.items.len != 0) try msg.appendSlice(gpa, "; ");
                try msg.appendSlice(gpa, std.mem.span(pm.pm_diagnostic_message(d)));
            }
            fail("{s}: {s}", .{ path, msg.items });
        }

        var self: Builtin = .{ .gpa = gpa, .path = path, .parser = parser, .src = src };

        var it = pm.pm_parser_comments_first(parser);
        while (it) |cm| : (it = pm.pm_comment_next(cm)) {
            const loc = pm.pm_comment_location(cm);
            if (self.trailing(loc.start)) continue;
            const text = self.slice(loc);
            try self.comment.put(gpa, self.line(loc.start), if (text.len > 0 and text[0] == '#') text[1..] else text);
        }

        try self.collect(root, &.{});
        return self;
    }

    /// Prism's `Comment#trailing?`: code before it on its own line.
    fn trailing(self: *const Builtin, start: u32) bool {
        var i: usize = start;
        while (i > 0 and self.src[i - 1] != '\n') : (i -= 1) {}
        return strip(self.src[i..start]).len != 0;
    }

    fn line(self: *const Builtin, at: u32) i32 {
        return pm.pm_line_offset_list_line_column(pm.pm_parser_line_offsets(self.parser), at, pm.pm_parser_start_line(self.parser)).line;
    }

    fn slice(self: *const Builtin, loc: pm.pm_location_t) []const u8 {
        return self.src[loc.start..][0..loc.length];
    }

    const Visit = struct {
        self: *Builtin,
        path: []const []const u8,
        err: ?anyerror = null,

        fn each(node: [*c]const pm.pm_node_t, data: ?*anyopaque) callconv(.c) pm.pm_visit_result_t {
            const v: *Visit = @ptrCast(@alignCast(data));
            if (v.err == null) v.self.collect(node, v.path) catch |e| {
                v.err = e;
            };
            return pm.PM_VISIT_SKIP;
        }
    };

    fn children(self: *Builtin, node: *const pm.pm_node_t, path: []const []const u8) !void {
        var v: Visit = .{ .self = self, .path = path };
        _ = pm.pm_visit_child_nodes(node, Visit.each, &v);
        if (v.err) |e| return e;
    }

    fn collect(self: *Builtin, node: *const pm.pm_node_t, path: []const []const u8) anyerror!void {
        switch (node.type) {
            pm.PM_CLASS_NODE, pm.PM_MODULE_NODE => {
                const is_class = node.type == pm.PM_CLASS_NODE;
                const constant_path = if (is_class)
                    @as(*const pm.pm_class_node_t, @ptrCast(@alignCast(node))).constant_path
                else
                    @as(*const pm.pm_module_node_t, @ptrCast(@alignCast(node))).constant_path;
                const name = self.slice(constant_path.*.location);
                const inner = try std.mem.concat(self.gpa, []const u8, &.{ path, &.{name} });
                try self.scopes.append(self.gpa, .{
                    .name = try std.mem.join(self.gpa, "::", inner),
                    .kind = if (is_class) "class" else "module",
                    .first = self.line(node.location.start),
                    .last = self.line(node.location.start + node.location.length),
                });
                return self.children(node, inner);
            },
            pm.PM_SINGLETON_CLASS_NODE => {
                const sclass: *const pm.pm_singleton_class_node_t = @ptrCast(@alignCast(node));
                if (sclass.expression.*.type != pm.PM_SELF_NODE) {
                    self.untyped_depth += 1;
                    defer self.untyped_depth -= 1;
                    return self.children(node, path);
                }
            },
            pm.PM_DEF_NODE => {
                const def: *const pm.pm_def_node_t = @ptrCast(@alignCast(node));
                const at = self.line(node.location.start);
                const constant = pm.pm_parser_constant(self.parser, def.name);
                const bare = pm.pm_constant_start(constant)[0..pm.pm_constant_length(constant)];
                // `def self.foo` is recorded as written so the RBS parser reports it as
                // a singleton and the emit step can say why it dropped it.
                const name = if (def.receiver == null) bare else try std.mem.concat(self.gpa, u8, &.{ "self.", bare });
                try self.defs.put(self.gpa, at, .{ .scope = self.scopeAt(at), .name = name, .untyped = self.untyped_depth > 0 });
            },
            else => {},
        }
        return self.children(node, path);
    }

    /// The innermost class or module body containing `at`. Scopes nest, so the
    /// deepest match is the one that starts last.
    fn scopeAt(self: *const Builtin, at: i32) ?Scope {
        var best: ?Scope = null;
        for (self.scopes.items) |s| {
            if (at < s.first or at > s.last) continue;
            if (best == null or s.first > best.?.first) best = s;
        }
        return best;
    }

    fn origin(self: *const Builtin, at: i32) ![]const u8 {
        return std.fmt.allocPrint(self.gpa, "{s}:{d}", .{ self.path, at });
    }

    /// Comments on consecutive lines, as runs.
    fn commentRuns(self: *Builtin) ![]const []const i32 {
        const keys = try self.gpa.dupe(i32, self.comment.keys());
        std.mem.sort(i32, keys, {}, std.sort.asc(i32));
        var runs: std.ArrayList([]const i32) = .empty;
        var from: usize = 0;
        for (keys, 0..) |k, i| {
            if (i + 1 == keys.len or keys[i + 1] != k + 1) {
                try runs.append(self.gpa, keys[from .. i + 1]);
                from = i + 1;
            }
        }
        return runs.items;
    }

    /// The member lines grouped by scope, in source order. A null scope is a raw
    /// block written outside any class, which goes to the document's top level.
    fn members(self: *Builtin) ![]Members {
        var out: std.ArrayList(Members) = .empty;
        for (try self.commentRuns()) |run| {
            var raw: ?usize = null;
            for (run, 0..) |l, i| {
                if (std.mem.startsWith(u8, strip(self.comment.get(l).?), "@rbs!")) {
                    raw = i;
                    break;
                }
            }
            const found = if (raw) |at| try self.rawBlock(run, at) else try self.signature(run);
            const got = found orelse continue;
            const group = for (out.items) |*m| {
                if (sameScope(m.scope, got.scope)) break m;
            } else blk: {
                try out.append(self.gpa, .{ .scope = got.scope });
                break :blk &out.items[out.items.len - 1];
            };
            try group.lines.appendSlice(self.gpa, got.lines.items);
        }
        return out.items;
    }

    /// Everything after `@rbs!` in the run is RBS as written, belonging to whatever
    /// class encloses the block.
    fn rawBlock(self: *Builtin, run: []const i32, at: usize) !?Members {
        if (at + 1 == run.len) return null;
        var m: Members = .{ .scope = self.scopeAt(run[at]) };
        for (run[at + 1 ..]) |l| try m.lines.append(self.gpa, .{ .text = strip(self.comment.get(l).?), .origin = try self.origin(l) });
        return m;
    }

    /// A run holding `#:` lines describes the `def` on the line after the run. More
    /// than one is RBS overloads, which continue with `|`.
    fn signature(self: *Builtin, run: []const i32) !?Members {
        var types: std.ArrayList(i32) = .empty;
        for (run) |l| if (std.mem.startsWith(u8, strip(self.comment.get(l).?), ":")) try types.append(self.gpa, l);
        if (types.items.len == 0) return null;

        const target = self.defs.get(run[run.len - 1] + 1) orelse {
            // `#: [Elem]` above a `class` declares its type parameters.
            for (types.items) |l| {
                const ty = strip(strip(self.comment.get(l).?)[1..]);
                if (!std.mem.startsWith(u8, ty, "[") or !std.mem.endsWith(u8, ty, "]")) break;
            } else return null;
            fail("{s}: `#:` does not sit directly above a `def`", .{try self.origin(types.items[0])});
        };
        if (target.untyped) return null;

        var m: Members = .{ .scope = target.scope };
        for (types.items, 0..) |l, i| {
            const ty = strip(strip(self.comment.get(l).?)[1..]);
            const head = if (i == 0)
                try std.fmt.allocPrint(self.gpa, "def {s}: ", .{target.name})
            else
                try std.fmt.allocPrint(self.gpa, "{[pad]s: >[width]}| ", .{ .pad = "", .width = "def ".len + target.name.len });
            try m.lines.append(self.gpa, .{ .text = try std.mem.concat(self.gpa, u8, &.{ head, ty }), .origin = try self.origin(l) });
        }
        return m;
    }
};

fn sameScope(a: ?Scope, b: ?Scope) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?.name, b.?.name) and std.mem.eql(u8, a.?.kind, b.?.kind) and
        a.?.first == b.?.first and a.?.last == b.?.last;
}

/// The RBS document assembled from every builtin, and the map back to the source
/// line each of its lines came from, so a parse error cites the annotation rather
/// than a synthetic buffer.
const Document = struct {
    gpa: Allocator,
    toplevel: std.ArrayList(Line) = .empty,
    scopes: std.StringArrayHashMapUnmanaged(struct { kind: []const u8, lines: std.ArrayList(Line) }) = .empty,

    fn add(self: *Document, builtin: *Builtin) !void {
        for (try builtin.members()) |m| {
            const scope = m.scope orelse {
                try self.toplevel.appendSlice(self.gpa, m.lines.items);
                continue;
            };
            const gop = try self.scopes.getOrPut(self.gpa, scope.name);
            if (!gop.found_existing) gop.value_ptr.* = .{ .kind = scope.kind, .lines = .empty };
            try gop.value_ptr.lines.appendSlice(self.gpa, m.lines.items);
        }
    }

    /// The source, and `origins[n]`, the builtin location of line n+1.
    fn render(self: *Document) !struct { [:0]const u8, []const ?[]const u8 } {
        var out: std.ArrayList(u8) = .empty;
        var origins: std.ArrayList(?[]const u8) = .empty;
        for (self.toplevel.items) |l| {
            try out.print(self.gpa, "{s}\n", .{l.text});
            try origins.append(self.gpa, l.origin);
        }
        var it = self.scopes.iterator();
        while (it.next()) |e| {
            try out.print(self.gpa, "{s} {s}\n", .{ e.value_ptr.kind, e.key_ptr.* });
            try origins.append(self.gpa, null);
            for (e.value_ptr.lines.items) |l| {
                try out.print(self.gpa, "  {s}\n", .{l.text});
                try origins.append(self.gpa, l.origin);
            }
            try out.appendSlice(self.gpa, "end\n");
            try origins.append(self.gpa, null);
        }
        return .{ try out.toOwnedSliceSentinel(self.gpa, 0), origins.items };
    }
};

/// One overload of one method: what a call site must look like, and what it
/// returns.
const Signature = struct {
    class: []const u8,
    method: []const u8,
    min_arity: usize,
    max_arity: ?usize,
    required: []const Leaves,
    optional: []const Leaves,
    rest: ?Leaves,
    trailing: []const Leaves,
    returns: Leaves,
};

/// A type's union members, as the names RBS spelled.
const Leaves = []const []const u8;

/// Walks the parsed document. Names and types are read back as the text RBS
/// parsed them from, which is the spelling the annotation used.
const Walk = struct {
    gpa: Allocator,
    source: [:0]const u8,
    found: std.ArrayList(Signature) = .empty,
    skipped: std.ArrayList([]const u8) = .empty,

    fn text(self: *const Walk, range: rbs.rbs_location_range) []const u8 {
        return self.source[@intCast(range.start_byte)..@intCast(range.end_byte)];
    }

    fn nodes(list: *const rbs.rbs_node_list_t) NodeIter {
        return .{ .at = list.head };
    }

    const NodeIter = struct {
        at: ?*rbs.rbs_node_list_node_t,

        fn next(self: *NodeIter) ?*rbs.rbs_node_t {
            const n = self.at orelse return null;
            self.at = n.next;
            return n.node;
        }
    };

    /// A union's members, flattened to the names RBS spelled. `Integer?` is
    /// `Integer | nil`, and both arrive here as two leaves.
    fn returnLeaves(self: *Walk, ty: *rbs.rbs_node_t, out: *std.ArrayList([]const u8)) !void {
        switch (ty.type) {
            rbs.RBS_TYPES_UNION => {
                var it = nodes(as(rbs.rbs_types_union_t, ty).types);
                while (it.next()) |t| try self.returnLeaves(t, out);
            },
            rbs.RBS_TYPES_OPTIONAL => {
                try self.returnLeaves(as(rbs.rbs_types_optional_t, ty).type, out);
                try out.append(self.gpa, "nil");
            },
            else => try out.append(self.gpa, self.text(ty.location)),
        }
    }

    fn param(self: *Walk, node: *rbs.rbs_node_t) !Leaves {
        var out: std.ArrayList([]const u8) = .empty;
        try self.returnLeaves(as(rbs.rbs_types_function_param_t, node).type, &out);
        return out.items;
    }

    fn params(self: *Walk, list: *const rbs.rbs_node_list_t) ![]const Leaves {
        var out: std.ArrayList(Leaves) = .empty;
        var it = nodes(list);
        while (it.next()) |n| try out.append(self.gpa, try self.param(n));
        return out.items;
    }

    /// Every instance-method overload the document declares, plus the ones dropped
    /// and why. A drop is never silent: it lands in the artifact as a comment, so an
    /// annotation that does nothing is visible without reading this program.
    fn declarations(self: *Walk, decls: *const rbs.rbs_node_list_t, path: []const []const u8) !void {
        var it = nodes(decls);
        while (it.next()) |decl| {
            const is_class = decl.type == rbs.RBS_AST_DECLARATIONS_CLASS;
            if (!is_class and decl.type != rbs.RBS_AST_DECLARATIONS_MODULE) continue;
            const decl_name, const members = if (is_class) blk: {
                const d = as(rbs.rbs_ast_declarations_class_t, decl);
                break :blk .{ self.text(d.name_range), d.members };
            } else blk: {
                const d = as(rbs.rbs_ast_declarations_module_t, decl);
                break :blk .{ self.text(d.name_range), d.members };
            };
            const inner = try std.mem.concat(self.gpa, []const u8, &.{ path, &.{decl_name} });
            const name = try std.mem.join(self.gpa, "::", inner);
            try self.declarations(members, inner);

            var ms = nodes(members);
            while (ms.next()) |member| {
                if (member.type != rbs.RBS_AST_MEMBERS_METHOD_DEFINITION) continue;
                const def = as(rbs.rbs_ast_members_method_definition_t, member);
                const method = self.text(def.name_range);

                // The lattice keys a rule on the receiver's layout atom, and every class
                // object in the heap shares one — so `Array.new` and `String.new` would
                // be the same key. A singleton rule cannot be tied back to its class.
                if (def.kind != rbs.RBS_METHOD_DEFINITION_KIND_INSTANCE) {
                    const kind = if (def.kind == rbs.RBS_METHOD_DEFINITION_KIND_SINGLETON) "singleton" else "singleton_instance";
                    try self.skipped.append(self.gpa, try std.fmt.allocPrint(self.gpa, "{s}.{s}: {s} method, and every class object shares one atom", .{ name, method, kind }));
                    continue;
                }

                var os = nodes(def.overloads);
                while (os.next()) |o| {
                    const overload = as(rbs.rbs_ast_members_method_definition_overload_t, o);
                    const method_type = as(rbs.rbs_method_type_t, overload.method_type);
                    if (method_type.type.*.type != rbs.RBS_TYPES_FUNCTION) {
                        fail("{s}#{s}: an untyped `(?)` parameter list says nothing about arity", .{ name, method });
                    }
                    const func = as(rbs.rbs_types_function_t, method_type.type);

                    // A call site is matched on how many positionals it passes, which says
                    // nothing about keywords.
                    if (func.required_keywords.*.length != 0 or func.optional_keywords.*.length != 0 or func.rest_keywords != null) {
                        try self.skipped.append(self.gpa, try std.fmt.allocPrint(self.gpa, "{s}#{s}: keyword parameters", .{ name, method }));
                        continue;
                    }

                    const min = func.required_positionals.*.length + func.trailing_positionals.*.length;
                    const max: ?usize = if (func.rest_positionals == null) min + func.optional_positionals.*.length else null;

                    var returns: std.ArrayList([]const u8) = .empty;
                    try self.returnLeaves(func.return_type, &returns);
                    try self.found.append(self.gpa, .{
                        .class = name,
                        .method = method,
                        .min_arity = min,
                        .max_arity = max,
                        .required = try self.params(func.required_positionals),
                        .optional = try self.params(func.optional_positionals),
                        .rest = if (func.rest_positionals) |rest| try self.param(rest) else null,
                        .trailing = try self.params(func.trailing_positionals),
                        .returns = returns.items,
                    });
                }
            }
        }
    }
};

/// An RBS node as the struct its `type` says it is.
fn as(comptime T: type, node: anytype) *T {
    return @ptrCast(@alignCast(node));
}

fn zigString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |ch| switch (ch) {
        '\\' => try w.writeAll("\\\\"),
        '"' => try w.writeAll("\\\""),
        else => try w.writeByte(ch),
    };
    try w.writeByte('"');
}

fn leaves(w: *std.Io.Writer, names: Leaves) !void {
    try w.writeAll("&.{");
    for (names, 0..) |n, i| {
        if (i != 0) try w.writeAll(", ");
        try zigString(w, n);
    }
    try w.writeAll("}");
}

fn leafLists(w: *std.Io.Writer, lists: []const Leaves) !void {
    try w.writeAll("&.{");
    for (lists, 0..) |l, i| {
        if (i != 0) try w.writeAll(", ");
        try leaves(w, l);
    }
    try w.writeAll("}");
}

fn emit(w: *std.Io.Writer, walk: *const Walk) !void {
    try w.writeAll(
        \\//! The RBS annotations in `src/builtin/*.rb`, parsed. Generated by
        \\//! `tool/gentypes/main.zig` — edit the annotation, not this file.
        \\//!
        \\//! One row per overload of an instance method on an annotated class. Types are
        \\//! the names RBS spelled, not lattice atoms: `src/frontend/type_lattice.zig`
        \\//! owns which Ruby classes and which types it can key on, and drops the rest.
        \\
        \\/// What a call must look like for an overload to apply, and what it returns.
        \\pub const Signature = struct {
        \\    /// Fully qualified Ruby class the method is defined on.
        \\    class: []const u8,
        \\    method: []const u8,
        \\    /// Positional parameters the overload requires.
        \\    min_arity: u8,
        \\    /// Most positionals it accepts, or null for `*rest`.
        \\    max_arity: ?u8,
        \\    /// Each positional parameter's union members, by kind.
        \\    required: []const Leaves,
        \\    optional: []const Leaves,
        \\    rest: ?Leaves,
        \\    trailing: []const Leaves,
        \\    /// The return type's union members.
        \\    returns: Leaves,
        \\};
        \\
        \\pub const Leaves = []const []const u8;
        \\
        \\pub const signatures = [_]Signature{
        \\
    );
    for (walk.found.items) |sig| {
        try w.writeAll("    .{ .class = ");
        try zigString(w, sig.class);
        try w.writeAll(", .method = ");
        try zigString(w, sig.method);
        try w.print(", .min_arity = {d}, .max_arity = ", .{sig.min_arity});
        if (sig.max_arity) |max| try w.print("{d}", .{max}) else try w.writeAll("null");
        try w.writeAll(", .required = ");
        try leafLists(w, sig.required);
        try w.writeAll(", .optional = ");
        try leafLists(w, sig.optional);
        try w.writeAll(", .rest = ");
        if (sig.rest) |rest| try leaves(w, rest) else try w.writeAll("null");
        try w.writeAll(", .trailing = ");
        try leafLists(w, sig.trailing);
        try w.writeAll(", .returns = ");
        try leaves(w, sig.returns);
        try w.writeAll(" },\n");
    }
    try w.writeAll("};\n");

    if (walk.skipped.items.len != 0) {
        try w.writeAll("\n// Annotations read but not emitted:\n");
        for (walk.skipped.items, 0..) |note, i| {
            const dup = for (walk.skipped.items[0..i]) |prev| {
                if (std.mem.eql(u8, prev, note)) break true;
            } else false;
            if (!dup) try w.print("//   {s}\n", .{note});
        }
    }
}

pub fn main(init: std.process.Init) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const io = init.io;

    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    _ = args.next();
    const out_path = args.next() orelse fail("usage: gentypes OUT.zig IN.rb...", .{});

    var doc: Document = .{ .gpa = gpa };
    while (args.next()) |path| {
        const src = try std.Io.Dir.cwd().readFileAllocOptions(io, path, gpa, .unlimited, .of(u8), 0);
        var builtin = try Builtin.init(gpa, try gpa.dupe(u8, path), src);
        try doc.add(&builtin);
    }
    const source, const origins = try doc.render();

    const parser = rbs.rbs_parser_new(rbs.rbs_string_new(source.ptr, source.ptr + source.len), rbs.RBS_ENCODING_UTF_8_ENTRY, 0, @intCast(source.len)) orelse
        fail("builtin annotations: the RBS parser would not start", .{});
    defer rbs.rbs_parser_free(parser);

    var signature: ?*rbs.rbs_signature_t = null;
    _ = rbs.rbs_parse_signature(parser, @ptrCast(&signature));
    if (parser.*.@"error") |err| {
        // RBS reports where it gave up, which can be a line the document generated
        // (a closing `end`) rather than an annotation. The nearest annotation at or
        // above it is the one to blame.
        const at: usize = @intCast(@max(err.*.token.range.start.byte_pos, 0));
        const line = std.mem.count(u8, source[0..@min(at, source.len)], "\n") + 1;
        var where: ?[]const u8 = null;
        for (origins[0..@min(line, origins.len)]) |o| if (o != null) {
            where = o;
        };
        const tok = err.*.token.range;
        const token = source[@intCast(@max(tok.start.byte_pos, 0))..@intCast(@max(tok.end.byte_pos, tok.start.byte_pos, 0))];
        fail("{s}: {s}, token=`{s}`", .{ where orelse "builtin annotations", std.mem.span(err.*.message), token });
    }

    var walk: Walk = .{ .gpa = gpa, .source = source };
    try walk.declarations(signature.?.declarations, &.{});

    var buf: [64 * 1024]u8 = undefined;
    const file = try std.Io.Dir.cwd().createFile(io, out_path, .{});
    defer file.close(io);
    var fw = file.writerStreaming(io, &buf);
    try emit(&fw.interface, &walk);
    try fw.interface.flush();
}
