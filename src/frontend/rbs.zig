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
};

/// The parameter names a method type's positionals and keywords line up against.
pub const Shape = struct {
    requireds: []const []const u8,
    optionals: []const []const u8,
    posts: []const []const u8,
    keywords: []const []const u8,
};

pub const Error = error{ OutOfMemory, BadAnnotation };

/// `comments` are the method's leading comments with their `#`. On
/// `error.BadAnnotation`, `message` says why.
pub fn read(arena: std.mem.Allocator, comments: []const []const u8, shape: Shape, message: *[]const u8) Error!Annotations {
    var params: std.ArrayList(Param) = .empty;
    var ret: ?Check = null;
    var lock: Lock = .none;
    var method_types: usize = 0;

    for (comments) |text| {
        const body = if (text.len > 0 and text[0] == '#') text[1..] else continue;
        const trimmed = std.mem.trimStart(u8, body, " \t");
        // Prose stays prose: only a line that starts like an annotation is parsed, and
        // one that does is held to the grammar.
        if (!std.mem.startsWith(u8, trimmed, ":") and !std.mem.startsWith(u8, trimmed, "@rbs")) continue;
        if (std.mem.startsWith(u8, trimmed, "@rbs!") or std.mem.startsWith(u8, trimmed, "@rbs self:")) continue;

        const src = try arena.dupeSentinel(u8, body, 0);
        const parser = c.rbs_parser_new(c.rbs_string_new(src.ptr, src.ptr + src.len), c.RBS_ENCODING_UTF_8_ENTRY, 0, @intCast(src.len)) orelse
            return fail(arena, message, "the RBS parser would not start", .{});
        defer c.rbs_parser_free(parser);

        var annotation: ?*c.rbs_ast_ruby_annotations_t = null;
        _ = c.rbs_parse_inline_leading_annotation(parser, @ptrCast(&annotation));
        if (parser.*.@"error") |err| return fail(arena, message, "bad RBS annotation `{s}`: {s}", .{ strip(body), std.mem.span(err.*.message) });

        const node: *c.rbs_node_t = @ptrCast(annotation orelse continue);
        const r: Reader = .{ .arena = arena, .src = src };
        switch (node.type) {
            c.RBS_AST_RUBY_ANNOTATIONS_COLON_METHOD_TYPE_ANNOTATION => {
                method_types += 1;
                const a = as(c.rbs_ast_ruby_annotations_colon_method_type_annotation_t, node);
                lock = r.lockOf(a.annotations, lock);
                if (method_types == 1) try r.methodType(a.method_type, shape, &params, &ret, message);
            },
            c.RBS_AST_RUBY_ANNOTATIONS_METHOD_TYPES_ANNOTATION => {
                var it = as(c.rbs_ast_ruby_annotations_method_types_annotation_t, node).overloads.*.head;
                while (it) |n| : (it = n.*.next) {
                    lock = r.lockOf(as(c.rbs_ast_members_method_definition_overload_t, n.*.node).annotations, lock);
                }
            },
            c.RBS_AST_RUBY_ANNOTATIONS_PARAM_TYPE_ANNOTATION => {
                const a = as(c.rbs_ast_ruby_annotations_param_type_annotation_t, node);
                const name = r.text(a.name_location);
                if (!declares(shape, name)) return fail(arena, message, "`@rbs {s}:` names no parameter of this method", .{name});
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
    return .{ .params = params.items, .ret = ret, .lock = lock };
}

fn fail(arena: std.mem.Allocator, message: *[]const u8, comptime fmt: []const u8, args: anytype) Error {
    message.* = try std.fmt.allocPrint(arena, fmt, args);
    return error.BadAnnotation;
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

    fn text(self: Reader, range: c.rbs_location_range) []const u8 {
        return self.src[@intCast(range.start_byte)..@intCast(range.end_byte)];
    }

    fn methodType(self: Reader, node: *c.rbs_node_t, shape: Shape, params: *std.ArrayList(Param), ret: *?Check, message: *[]const u8) Error!void {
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
                return fail(self.arena, message, "the method type has {d} {s} positionals and the method {d}", .{ g.list.length, g.what, g.names.len });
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
                    return fail(self.arena, message, "the method type has a keyword `{s}` the method does not", .{name});
                }
                const p = as(c.rbs_types_function_param_t, kv.*.value);
                if (try self.check(p.type)) |ck| try params.append(self.arena, .{ .name = name, .check = ck });
            }
        }

        ret.* = try self.check(func.return_type);
    }

    /// `lock`, raised by any `%a{frozen}` or `%a{final}` in `annotations`. Other
    /// annotations are some other tool's.
    fn lockOf(_: Reader, annotations: *c.rbs_node_list_t, lock: Lock) Lock {
        var out = lock;
        var it = annotations.head;
        while (it) |n| : (it = n.*.next) {
            const s = as(c.rbs_ast_annotation_t, n.*.node).string;
            const name = s.start[0..@intCast(s.end - s.start)];
            const this: Lock = if (std.mem.eql(u8, name, "final")) .final else if (std.mem.eql(u8, name, "frozen")) .frozen else .none;
            if (@intFromEnum(this) > @intFromEnum(out)) out = this;
        }
        return out;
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
        .{ "Float", .initOne(.flonum) },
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
    var message: []const u8 = "";
    return read(arena, comments, shape, &message);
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

test "an annotation that disagrees with the method is an error" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var message: []const u8 = "";
    const shape: Shape = .{ .requireds = &.{"x"}, .optionals = &.{}, .posts = &.{}, .keywords = &.{} };
    try testing.expectError(error.BadAnnotation, read(arena.allocator(), &.{"#: (Integer, Integer) -> void"}, shape, &message));
    try testing.expectError(error.BadAnnotation, read(arena.allocator(), &.{"# @rbs z: Integer"}, shape, &message));
    try testing.expectError(error.BadAnnotation, read(arena.allocator(), &.{"#: (Integer -> void"}, shape, &message));
}

test "%a{frozen} and %a{final} lock a method, and other annotations are ignored" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const shape: Shape = .{ .requireds = &.{}, .optionals = &.{}, .posts = &.{}, .keywords = &.{} };

    try testing.expectEqual(Lock.none, (try readOne(arena.allocator(), &.{"#: %a{pure} () -> void"}, shape)).lock);
    try testing.expectEqual(Lock.frozen, (try readOne(arena.allocator(), &.{"#: %a{frozen} () -> void"}, shape)).lock);
    try testing.expectEqual(Lock.final, (try readOne(arena.allocator(), &.{"# @rbs %a{final} () -> void"}, shape)).lock);
    try testing.expectEqual(Lock.final, (try readOne(arena.allocator(), &.{"#: %a{final} %a{frozen} () -> void"}, shape)).lock);
}
