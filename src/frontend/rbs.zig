const std = @import("std");
const c = @import("rbs_c");
const object = @import("../object.zig");
const TypeSet = object.TypeSet;
const Atom = object.Atom;

pub const Check = struct {
    atoms: TypeSet = .bottom,
    /// A class or module path as written: `Foo`, `A::B`, `::C`.
    class: ?[]const u8 = null,
};

pub const Param = struct {
    name: []const u8,
    check: Check,
};

pub const Lock = enum(u2) { none, frozen, final };

pub const Annotations = struct {
    params: []const Param = &.{},
    ret: ?Check = null,
    lock: Lock = .none,
    warnings: []const []const u8 = &.{},
};

/// The parameter names a method type's positionals and keywords line up against.
pub const Shape = struct {
    requireds: []const []const u8,
    optionals: []const []const u8,
    posts: []const []const u8,
    keywords: []const []const u8,
};

pub const Error = error{OutOfMemory};

/// `comments` are the method's leading comments with their `#`.
pub fn read(arena: std.mem.Allocator, comments: []const []const u8, shape: Shape) Error!Annotations {
    var params: std.ArrayList(Param) = .empty;
    var warnings: std.ArrayList([]const u8) = .empty;
    var ret: ?Check = null;
    var lock: Lock = .none;
    var method_types: usize = 0;

    for (comments) |text| {
        const body = if (text.len > 0 and text[0] == '#') text[1..] else continue;
        const trimmed = std.mem.trimStart(u8, body, " \t");
        if (tagLock(trimmed)) |tagged| {
            if (@intFromEnum(tagged) > @intFromEnum(lock)) lock = tagged;
            continue;
        }
        // Prose stays prose: only a line that starts like an annotation is parsed, and
        // one that does is held to the grammar.
        if (!std.mem.startsWith(u8, body, ":") and !isRbsAnnotation(trimmed)) continue;
        if (std.mem.startsWith(u8, trimmed, "@rbs!") or std.mem.startsWith(u8, trimmed, "@rbs self:")) continue;

        const src = try arena.dupeSentinel(u8, body, 0);
        const parser = c.rbs_parser_new(c.rbs_string_new(src.ptr, src.ptr + src.len), c.RBS_ENCODING_UTF_8_ENTRY, 0, @intCast(src.len)) orelse {
            try warnings.append(arena, "the RBS parser would not start");
            continue;
        };
        defer c.rbs_parser_free(parser);

        var annotation: ?*c.rbs_ast_ruby_annotations_t = null;
        _ = c.rbs_parse_inline_leading_annotation(parser, @ptrCast(&annotation));
        if (parser.*.@"error") |err| {
            try warnings.append(arena, try std.fmt.allocPrint(arena, "bad RBS annotation `{s}`: {s}", .{ strip(body), std.mem.span(err.*.message) }));
            continue;
        }

        const node: *c.rbs_node_t = @ptrCast(annotation orelse continue);
        const r: Reader = .{ .arena = arena, .src = src, .warnings = &warnings };
        switch (node.type) {
            c.RBS_AST_RUBY_ANNOTATIONS_COLON_METHOD_TYPE_ANNOTATION => {
                method_types += 1;
                const a = as(c.rbs_ast_ruby_annotations_colon_method_type_annotation_t, node);
                if (method_types == 1) try r.methodType(a.method_type, shape, &params, &ret);
            },
            c.RBS_AST_RUBY_ANNOTATIONS_PARAM_TYPE_ANNOTATION => {
                const a = as(c.rbs_ast_ruby_annotations_param_type_annotation_t, node);
                const name = r.text(a.name_location);
                if (!declares(shape, name)) {
                    try warnings.append(arena, try std.fmt.allocPrint(arena, "`@rbs {s}:` names no parameter of this method", .{name}));
                    continue;
                }
                if (try r.check(a.param_type)) |ck| try params.append(arena, .{ .name = name, .check = ck });
            },
            c.RBS_AST_RUBY_ANNOTATIONS_RETURN_TYPE_ANNOTATION => {
                const a = as(c.rbs_ast_ruby_annotations_return_type_annotation_t, node);
                ret = try r.check(a.return_type);
            },
            else => {},
        }
    }

    // Overloads are alternatives, and which one a call matched is not known at entry.
    if (method_types > 1) {
        params.clearRetainingCapacity();
        ret = null;
    }
    return .{ .params = params.items, .ret = ret, .lock = lock, .warnings = warnings.items };
}

/// `# @final` or `# @frozen`, a line of its own beside the method type, as Sorbet
/// writes its method modifiers.
fn tagLock(line: []const u8) ?Lock {
    const tags = [_]struct { []const u8, Lock }{ .{ "@final", .final }, .{ "@frozen", .frozen } };
    for (tags) |t| {
        if (!std.mem.startsWith(u8, line, t[0])) continue;
        const rest = line[t[0].len..];
        if (rest.len == 0 or rest[0] == ' ' or rest[0] == '\t' or rest[0] == '\r' or rest[0] == '\n') return t[1];
    }
    return null;
}

fn isRbsAnnotation(trimmed: []const u8) bool {
    if (!std.mem.startsWith(u8, trimmed, "@rbs")) return false;
    if (trimmed.len > 4 and (std.ascii.isAlphanumeric(trimmed[4]) or trimmed[4] == '_')) return false;
    return true;
}

fn strip(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

fn declares(shape: Shape, name: []const u8) bool {
    for ([_][]const []const u8{ shape.requireds, shape.optionals, shape.posts, shape.keywords }) |group| {
        for (group) |n| if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

/// An RBS node as the struct its `type` says it is.
fn as(comptime T: type, node: anytype) *T {
    return @ptrCast(@alignCast(node));
}

const Reader = struct {
    arena: std.mem.Allocator,
    src: [:0]const u8,
    warnings: *std.ArrayList([]const u8),

    fn text(self: Reader, range: c.rbs_location_range) []const u8 {
        return self.src[@intCast(range.start_byte)..@intCast(range.end_byte)];
    }

    fn methodType(self: Reader, node: *c.rbs_node_t, shape: Shape, params: *std.ArrayList(Param), ret: *?Check) Error!void {
        const method_type = as(c.rbs_method_type_t, node);
        // `(?) -> T` says nothing about the parameters.
        if (method_type.type.*.type != c.RBS_TYPES_FUNCTION) return;
        const func = as(c.rbs_types_function_t, method_type.type);

        const groups = [_]struct { list: *c.rbs_node_list_t, names: []const []const u8, what: []const u8 }{
            .{ .list = func.required_positionals, .names = shape.requireds, .what = "required" },
            .{ .list = func.optional_positionals, .names = shape.optionals, .what = "optional" },
            .{ .list = func.trailing_positionals, .names = shape.posts, .what = "trailing" },
        };
        for (groups) |g| {
            if (g.list.length != g.names.len) {
                try self.warnings.append(self.arena, try std.fmt.allocPrint(self.arena, "the method type has {d} {s} positionals and the method {d}", .{ g.list.length, g.what, g.names.len }));
                params.clearRetainingCapacity();
                return;
            }
            var it = g.list.head;
            var i: usize = 0;
            while (it) |n| : ({
                it = n.*.next;
                i += 1;
            }) {
                const p = as(c.rbs_types_function_param_t, n.*.node);
                if (try self.check(p.type)) |ck| try params.append(self.arena, .{ .name = g.names[i], .check = ck });
            }
        }

        for ([_]*c.rbs_hash_t{ func.required_keywords, func.optional_keywords }) |hash| {
            var it = hash.head;
            while (it) |kv| : (it = kv.*.next) {
                const name = self.text(kv.*.key.*.location);
                if (!declares(.{ .requireds = &.{}, .optionals = &.{}, .posts = &.{}, .keywords = shape.keywords }, name)) {
                    try self.warnings.append(self.arena, try std.fmt.allocPrint(self.arena, "the method type has a keyword `{s}` the method does not", .{name}));
                    params.clearRetainingCapacity();
                    return;
                }
                const p = as(c.rbs_types_function_param_t, kv.*.value);
                if (try self.check(p.type)) |ck| try params.append(self.arena, .{ .name = name, .check = ck });
            }
        }

        ret.* = try self.check(func.return_type);
    }

    /// The check for a type, or null when it can't be tested.
    fn check(self: Reader, ty: *c.rbs_node_t) Error!?Check {
        var ck: Check = .{};
        if (!try self.add(&ck, ty)) return null;
        return ck;
    }

    /// Adds what `ty` accepts to `ck`, or answers false when it can't be tested.
    fn add(self: Reader, ck: *Check, ty: *c.rbs_node_t) Error!bool {
        switch (ty.type) {
            c.RBS_TYPES_CLASS_INSTANCE => {
                const name = self.text(as(c.rbs_types_class_instance_t, ty).name_range);
                if (builtinAtoms(name)) |atoms| {
                    ck.atoms = ck.atoms.meet(atoms);
                    return true;
                }
                // One class operand per check.
                if (ck.class != null) return false;
                ck.class = name;
                return true;
            },
            c.RBS_TYPES_BASES_BOOL => ck.atoms = ck.atoms.meet(.initMany(&.{ .true_, .false_ })),
            c.RBS_TYPES_BASES_NIL => ck.atoms = ck.atoms.meet(.initOne(.nil)),
            c.RBS_TYPES_LITERAL => {
                const lit = self.text(ty.location);
                if (std.mem.eql(u8, lit, "true")) {
                    ck.atoms = ck.atoms.meet(.initOne(.true_));
                } else if (std.mem.eql(u8, lit, "false")) {
                    ck.atoms = ck.atoms.meet(.initOne(.false_));
                } else return false;
            },
            c.RBS_TYPES_TUPLE => ck.atoms = ck.atoms.meet(.initOne(.array)),
            c.RBS_TYPES_RECORD => ck.atoms = ck.atoms.meet(.initOne(.hash)),
            c.RBS_TYPES_OPTIONAL => {
                if (!try self.add(ck, as(c.rbs_types_optional_t, ty).type)) return false;
                ck.atoms = ck.atoms.meet(.initOne(.nil));
            },
            c.RBS_TYPES_UNION => {
                var it = as(c.rbs_types_union_t, ty).types.*.head;
                while (it) |n| : (it = n.*.next) {
                    if (!try self.add(ck, n.*.node)) return false;
                }
            },
            else => return false,
        }
        return true;
    }
};

/// What an unqualified builtin's instances look like, for the classes a guard can
/// check by atom alone.
fn builtinAtoms(name: []const u8) ?TypeSet {
    const table = [_]struct { []const u8, TypeSet }{
        .{ "Integer", .initMany(&.{ .fixnum, .bignum }) },
        .{ "Float", .initMany(&.{ .flonum, .heap_float }) },
        .{ "Symbol", .initOne(.symbol) },
        .{ "String", .initOne(.string) },
        .{ "Array", .initOne(.array) },
        .{ "Hash", .initOne(.hash) },
        .{ "NilClass", .initOne(.nil) },
        .{ "TrueClass", .initOne(.true_) },
        .{ "FalseClass", .initOne(.false_) },
    };
    for (table) |e| if (std.mem.eql(u8, e[0], name)) return e[1];
    return null;
}

const testing = std.testing;

fn readOne(arena: std.mem.Allocator, comments: []const []const u8, shape: Shape) !Annotations {
    return read(arena, comments, shape);
}

test "a method type checks positionals by place and keywords by name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = try readOne(arena.allocator(), &.{"#: (Integer, ?Foo?, key: bool) -> Array[untyped]"}, .{
        .requireds = &.{"x"},
        .optionals = &.{"y"},
        .posts = &.{},
        .keywords = &.{"key"},
    });

    try testing.expectEqual(3, a.params.len);
    try testing.expectEqualStrings("x", a.params[0].name);
    try testing.expect(a.params[0].check.atoms.eql(.initMany(&.{ .fixnum, .bignum })));
    try testing.expectEqualStrings("y", a.params[1].name);
    try testing.expectEqualStrings("Foo", a.params[1].check.class.?);
    try testing.expect(a.params[1].check.atoms.isOnly(.nil));
    try testing.expectEqualStrings("key", a.params[2].name);
    // `Array[untyped]` checks the Array, not what is in it.
    try testing.expect(a.ret.?.atoms.isOnly(.array));
}

test "per-parameter annotations, and what can't be checked" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = try readOne(arena.allocator(), &.{ "# @rbs x: _Each", "# @rbs y: A::B | Integer", "# @rbs return: untyped", "# just prose" }, .{
        .requireds = &.{ "x", "y" },
        .optionals = &.{},
        .posts = &.{},
        .keywords = &.{},
    });

    try testing.expectEqual(1, a.params.len);
    try testing.expectEqualStrings("y", a.params[0].name);
    try testing.expectEqualStrings("A::B", a.params[0].check.class.?);
    try testing.expect(a.ret == null);
}

test "an annotation that disagrees with the method or has a syntax error is ignored with a warning" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const shape: Shape = .{ .requireds = &.{"x"}, .optionals = &.{}, .posts = &.{}, .keywords = &.{} };
    const a1 = try read(arena.allocator(), &.{"#: (Integer, Integer) -> void"}, shape);
    try testing.expectEqual(0, a1.params.len);
    try testing.expectEqual(1, a1.warnings.len);
    try testing.expectEqualStrings("the method type has 2 required positionals and the method 1", a1.warnings[0]);

    const a2 = try read(arena.allocator(), &.{"# @rbs z: Integer"}, shape);
    try testing.expectEqual(0, a2.params.len);
    try testing.expectEqual(1, a2.warnings.len);
    try testing.expectEqualStrings("`@rbs z:` names no parameter of this method", a2.warnings[0]);

    const a3 = try read(arena.allocator(), &.{"#: (Integer -> void"}, shape);
    try testing.expectEqual(0, a3.params.len);
    try testing.expectEqual(1, a3.warnings.len);
    try testing.expectEqualStrings("bad RBS annotation `: (Integer -> void`: unexpected token for function parameter name", a3.warnings[0]);
}

test "@frozen and @final lines lock a method, and annotations don't" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const shape: Shape = .{ .requireds = &.{}, .optionals = &.{}, .posts = &.{}, .keywords = &.{} };

    try testing.expectEqual(Lock.none, (try readOne(arena.allocator(), &.{"#: %a{final} () -> void"}, shape)).lock);
    try testing.expectEqual(Lock.frozen, (try readOne(arena.allocator(), &.{ "# @frozen", "#: () -> void" }, shape)).lock);
    try testing.expectEqual(Lock.final, (try readOne(arena.allocator(), &.{ "# @final", "# @rbs () -> void" }, shape)).lock);
    try testing.expectEqual(Lock.final, (try readOne(arena.allocator(), &.{ "#  @final", "# @frozen", "#: () -> void" }, shape)).lock);
    // A tag word that merely starts the same is prose.
    try testing.expectEqual(Lock.none, (try readOne(arena.allocator(), &.{ "# @finality", "#: () -> void" }, shape)).lock);
}

test "rdoc directives are treated as prose" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const shape: Shape = .{ .requireds = &.{}, .optionals = &.{}, .posts = &.{}, .keywords = &.{} };
    const a = try readOne(arena.allocator(), &.{ "# :stopdoc:", "# :nodoc:", "# :startdoc:" }, shape);
    try testing.expectEqual(0, a.params.len);
    try testing.expect(a.ret == null);
}
