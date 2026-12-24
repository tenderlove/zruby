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
const sig = @import("signature");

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
    comment: std.array_hash_map.Auto(i32, []const u8) = .empty,
    scopes: std.ArrayList(Scope) = .empty,
    defs: std.AutoHashMapUnmanaged(i32, Def) = .empty,
    untyped_depth: u32 = 0,
    /// Inside `class << self`.
    singleton_depth: u32 = 0,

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
                const outer = self.singleton_depth;
                self.singleton_depth = 0;
                defer self.singleton_depth = outer;
                return self.scoped(node, path, self.slice(constant_path.*.location), if (is_class) "class" else "module");
            },
            pm.PM_SINGLETON_CLASS_NODE => {
                const expr = @as(*const pm.pm_singleton_class_node_t, @ptrCast(@alignCast(node))).expression;
                // The top level's `class << self` is `main`'s, and `class << ENV` is the
                // singleton of the object a constant holds. Both are named as the
                // runtime names them. A global's name loses its `$`, which RBS can't parse.
                const named: ?[]const u8 = switch (expr.*.type) {
                    pm.PM_SELF_NODE => if (path.len == 0) "main" else null,
                    pm.PM_CONSTANT_READ_NODE, pm.PM_CONSTANT_PATH_NODE => self.slice(expr.*.location),
                    pm.PM_GLOBAL_VARIABLE_READ_NODE => self.slice(expr.*.location)[1..],
                    else => {
                        self.untyped_depth += 1;
                        defer self.untyped_depth -= 1;
                        return self.children(node, path);
                    },
                };
                self.singleton_depth += 1;
                defer self.singleton_depth -= 1;
                if (named) |n| return self.scoped(node, path, n, "class");
                return self.children(node, path);
            },
            // `Class.new do ... end` is a class RBS can't name either, unless the block
            // starts by naming it with `set_temporary_name`.
            pm.PM_CALL_NODE => {
                const call: *const pm.pm_call_node_t = @ptrCast(@alignCast(node));
                const recv = call.receiver;
                const constant = pm.pm_parser_constant(self.parser, call.name);
                const method = pm.pm_constant_start(constant)[0..pm.pm_constant_length(constant)];
                if (call.block != null and call.block.*.type == pm.PM_BLOCK_NODE and recv != null and
                    recv.*.type == pm.PM_CONSTANT_READ_NODE and std.mem.eql(u8, method, "new"))
                {
                    const name = self.slice(recv.*.location);
                    if (std.mem.eql(u8, name, "Class") or std.mem.eql(u8, name, "Module")) {
                        if (self.temporaryName(@ptrCast(@alignCast(call.block)))) |temp| {
                            return self.scoped(node, &.{}, temp, if (std.mem.eql(u8, name, "Class")) "class" else "module");
                        }
                        self.untyped_depth += 1;
                        defer self.untyped_depth -= 1;
                        return self.children(node, path);
                    }
                }
            },
            pm.PM_DEF_NODE => {
                const def: *const pm.pm_def_node_t = @ptrCast(@alignCast(node));
                const at = self.line(node.location.start);
                const constant = pm.pm_parser_constant(self.parser, def.name);
                const bare = pm.pm_constant_start(constant)[0..pm.pm_constant_length(constant)];
                // `def self.foo` and a `def` in `class << self` are written `self.foo`,
                // which RBS parses as a singleton method.
                const name = if (def.receiver == null and self.singleton_depth == 0) bare else try std.mem.concat(self.gpa, u8, &.{ "self.", bare });
                try self.defs.put(self.gpa, at, .{ .scope = self.scopeAt(at), .name = name, .untyped = self.untyped_depth > 0 });
            },
            else => {},
        }
        return self.children(node, path);
    }

    fn scoped(self: *Builtin, node: *const pm.pm_node_t, path: []const []const u8, name: []const u8, kind: []const u8) !void {
        const inner = try std.mem.concat(self.gpa, []const u8, &.{ path, &.{name} });
        try self.scopes.append(self.gpa, .{
            .name = try std.mem.join(self.gpa, "::", inner),
            .kind = kind,
            .first = self.line(node.location.start),
            .last = self.line(node.location.start + node.location.length),
        });
        return self.children(node, inner);
    }

    /// `"NAME"` when a block's first statement is `set_temporary_name "NAME"`.
    fn temporaryName(self: *const Builtin, block: *const pm.pm_block_node_t) ?[]const u8 {
        const body = block.body orelse return null;
        if (body.*.type != pm.PM_STATEMENTS_NODE) return null;
        const stmts = @as(*const pm.pm_statements_node_t, @ptrCast(@alignCast(body))).body;
        if (stmts.size == 0 or stmts.nodes[0].*.type != pm.PM_CALL_NODE) return null;
        const call: *const pm.pm_call_node_t = @ptrCast(@alignCast(stmts.nodes[0]));
        const constant = pm.pm_parser_constant(self.parser, call.name);
        if (call.receiver != null or !std.mem.eql(u8, pm.pm_constant_start(constant)[0..pm.pm_constant_length(constant)], "set_temporary_name")) return null;
        const args = call.arguments orelse return null;
        if (args.*.arguments.size != 1 or args.*.arguments.nodes[0].*.type != pm.PM_STRING_NODE) return null;
        const str: *const pm.pm_string_node_t = @ptrCast(@alignCast(args.*.arguments.nodes[0]));
        return self.slice(str.content_loc);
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
    scopes: std.array_hash_map.String(struct { kind: []const u8, lines: std.ArrayList(Line) }) = .empty,
    /// A scope RBS can't name, like `main` or `ARGF.class`, by the name it is
    /// rendered under.
    renames: std.array_hash_map.String([]const u8) = .empty,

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
            var name = e.key_ptr.*;
            if (!rbsName(name)) {
                const stand_in = try std.fmt.allocPrint(self.gpa, "ZRubyScope{d}", .{self.renames.count()});
                try self.renames.put(self.gpa, stand_in, name);
                name = stand_in;
            }
            try out.print(self.gpa, "{s} {s}\n", .{ e.value_ptr.kind, name });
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

/// A class name RBS can parse: capitalized constants joined with `::`.
fn rbsName(name: []const u8) bool {
    var it = std.mem.splitSequence(u8, name, "::");
    while (it.next()) |part| {
        if (part.len == 0 or !std.ascii.isUpper(part[0])) return false;
        for (part) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return false;
    }
    return true;
}

const Signature = sig.Signature;

const Walk = struct {
    gpa: Allocator,
    source: [:0]const u8,
    parser: *rbs.rbs_parser_t,
    renames: *const std.array_hash_map.String([]const u8),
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

    /// Every method overload the document declares, plus the ones dropped and why. A
    /// drop is never silent: it lands in the artifact as a comment, so an annotation
    /// that does nothing is visible without reading this program.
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
            const joined = try std.mem.join(self.gpa, "::", inner);
            const name = self.renames.get(joined) orelse joined;
            try self.declarations(members, inner);

            var ms = nodes(members);
            while (ms.next()) |member| {
                if (member.type != rbs.RBS_AST_MEMBERS_METHOD_DEFINITION) continue;
                const def = as(rbs.rbs_ast_members_method_definition_t, member);
                // The symbol, not the source: a name RBS can't spell bare, like `()`,
                // is quoted in backticks.
                const sym = rbs.rbs_constant_pool_id_to_constant(&self.parser.constant_pool, def.name.*.constant_id);
                const method = sym.*.start[0..sym.*.length];

                const reader: sig.Reader = .{ .gpa = self.gpa, .source = self.source, .parser = self.parser };
                // `def self?.foo` is a module function, with an instance method too.
                const kinds: []const bool = switch (def.kind) {
                    rbs.RBS_METHOD_DEFINITION_KIND_INSTANCE => &.{false},
                    rbs.RBS_METHOD_DEFINITION_KIND_SINGLETON => &.{true},
                    else => &.{ false, true },
                };
                for (kinds) |singleton| {
                    var os = nodes(def.overloads);
                    while (os.next()) |o| {
                        const overload = as(rbs.rbs_ast_members_method_definition_overload_t, o);
                        const method_type = as(rbs.rbs_method_type_t, overload.method_type);
                        if (method_type.type.*.type != rbs.RBS_TYPES_FUNCTION) {
                            fail("{s}#{s}: a builtin's parameters have to be written out, not `(?)`", .{ name, method });
                        }
                        var found = reader.signature(name, method, method_type) catch |err| switch (err) {
                            error.BadFrozen => fail("{s}#{s}: frozen takes one type", .{ name, method }),
                            else => |e| return e,
                        };
                        found.singleton = singleton;
                        try self.found.append(self.gpa, found);
                    }
                }
            }
        }
    }
};

const as = sig.as;

fn zigString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |ch| switch (ch) {
        '\\' => try w.writeAll("\\\\"),
        '"' => try w.writeAll("\\\""),
        else => try w.writeByte(ch),
    };
    try w.writeByte('"');
}

/// `v` as a Zig literal, leaving out fields at their defaults.
fn literal(w: *std.Io.Writer, v: anytype) !void {
    const T = @TypeOf(v);
    if (T == []const u8) return zigString(w, v);
    switch (@typeInfo(T)) {
        .bool, .int => try w.print("{}", .{v}),
        .optional => if (v) |x| try literal(w, x) else try w.writeAll("null"),
        .pointer => {
            try w.writeAll("&.{");
            for (v, 0..) |x, i| {
                if (i != 0) try w.writeAll(", ");
                try literal(w, x);
            }
            try w.writeAll("}");
        },
        .@"struct" => |info| {
            try w.writeAll(".{");
            var first = true;
            inline for (info.field_names, info.field_types, info.field_attrs) |name, F, attrs| {
                const value = @field(v, name);
                const skip = if (attrs.defaultValue(F)) |d| isDefault(value, d) else false;
                if (!skip) {
                    try w.writeAll(if (first) " ." else ", .");
                    first = false;
                    try w.print("{s} = ", .{name});
                    try literal(w, value);
                }
            }
            try w.writeAll(if (first) "}" else " }");
        },
        else => @compileError("no literal for " ++ @typeName(T)),
    }
}

fn isDefault(v: anytype, d: @TypeOf(v)) bool {
    return switch (@typeInfo(@TypeOf(v))) {
        .pointer => v.len == 0 and d.len == 0,
        .optional => v == null and d == null,
        else => std.meta.eql(v, d),
    };
}

fn emit(w: *std.Io.Writer, walk: *const Walk) !void {
    try w.writeAll(
        \\//! The RBS annotations in `src/builtin/*.rb`, parsed. Generated by
        \\//! `tool/gentypes/main.zig` — edit the annotation, not this file.
        \\//!
        \\//! One row per overload, sorted by `signature.Key`.
        \\
        \\const Signature = @import("signature").Signature;
        \\
        \\pub const signatures = [_]Signature{
        \\
    );
    for (walk.found.items) |found| {
        try w.writeAll("    ");
        try literal(w, found);
        try w.writeAll(",\n");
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

    var walk: Walk = .{ .gpa = gpa, .source = source, .parser = parser, .renames = &doc.renames };
    try walk.declarations(signature.?.declarations, &.{});
    std.mem.sort(Signature, walk.found.items, {}, sig.Key.lessThan);

    var buf: [64 * 1024]u8 = undefined;
    const file = try std.Io.Dir.cwd().createFile(io, out_path, .{});
    defer file.close(io);
    var fw = file.writerStreaming(io, &buf);
    try emit(&fw.interface, &walk);
    try fw.interface.flush();
}
