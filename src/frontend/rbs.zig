const std = @import("std");
const c = @import("rbs_c");
const object = @import("../object.zig");
const TypeSet = object.TypeSet;
const Atom = object.Atom;

pub const Check = struct {
    atoms: TypeSet = .bottom,
    /// A class or module path as written: `Foo`, `A::B`, `::C`.
    class: ?[]const u8 = null,
    /// The enclosing class's type parameter, by position, which `self` binds. With
    /// one, `atoms` and `class` are only what the check takes besides it, so
    /// nothing may read them as all it takes.
    param: ?u8 = null,
};

pub const Param = struct {
    name: []const u8,
    check: Check,
};

pub const Lock = enum(u8) { none, frozen, final };

pub const Annotations = struct {
    params: []const Param = &.{},
    /// With overloads, what every one of them could return.
    ret: ?Check = null,
    /// With overloads, one entry per call shape the method accepts.
    shapes: []const ShapeCheck = &.{},
    lock: Lock = .none,
    warnings: []const []const u8 = &.{},
    /// The builtins named without `::`, which `def` checks resolve to the builtin.
    builtin_names: []const []const u8 = &.{},
};

pub const IvarDecl = struct {
    name: []const u8,
    check: Check,
    line: i32 = 0,
    builtin_names: []const []const u8 = &.{},
};

pub const IvarWarning = struct {
    line: i32,
    message: []const u8,
};

pub const IvarAnnotations = struct {
    decls: []const IvarDecl = &.{},
    warnings: []const IvarWarning = &.{},
    /// An ivar declared twice with different types, which stops the read.
    conflict: ?IvarWarning = null,
};

/// A `#: Type` comment giving ivar `name` its type: one above `attr_reader :x`, or
/// one after `@x = ...` in `initialize`.
pub const IvarComment = struct {
    name: []const u8,
    text: []const u8,
    line: i32,
};

/// The parameter names a method type's positionals and keywords line up against.
pub const Shape = struct {
    requireds: []const []const u8,
    optionals: []const []const u8,
    posts: []const []const u8,
    keywords: []const []const u8,
    /// The ones among `keywords` with a default.
    optional_keywords: []const []const u8 = &.{},
    /// A `*rest`, `**rest` or `...`: overloads aren't checked against these.
    variadic: bool = false,
    /// The enclosing class's type parameters, which name types, not constants.
    type_params: []const []const u8 = &.{},
};

/// A call that filled the first `given` optional positionals, and the optional
/// keywords whose bits are set in `kw_given` (in `Shape.optional_keywords` order).
/// `params` and `ret` are what any overload accepting the call says; `overloads`, when
/// there's more than one, are those overloads in order, for the call to pick the first
/// its arguments pass.
pub const ShapeCheck = struct {
    given: usize,
    kw_given: u64,
    params: []const Param,
    ret: ?Check,
    overloads: []const Choice = &.{},

    pub fn sameChecks(a: ShapeCheck, b: ShapeCheck) bool {
        if (!(Choice{ .params = a.params, .ret = a.ret }).same(.{ .params = b.params, .ret = b.ret })) return false;
        if (a.overloads.len != b.overloads.len) return false;
        for (a.overloads, b.overloads) |x, y| if (!x.same(y)) return false;
        return true;
    }
};

pub const Choice = struct {
    params: []const Param,
    ret: ?Check,

    fn same(a: Choice, b: Choice) bool {
        if (!sameCheck(a.ret, b.ret)) return false;
        return sameParams(a.params, b.params);
    }
};

fn sameParams(a: []const Param, b: []const Param) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!std.mem.eql(u8, x.name, y.name) or !sameCheck(x.check, y.check)) return false;
    }
    return true;
}

pub fn sameCheck(a: ?Check, b: ?Check) bool {
    const x = a orelse return b == null;
    const y = b orelse return false;
    if (!x.atoms.eql(y.atoms) or x.param != y.param) return false;
    const xc = x.class orelse return y.class == null;
    const yc = y.class orelse return false;
    return std.mem.eql(u8, xc, yc);
}

/// What passes either check, or null when one check can't say it.
fn unionCheck(a: Check, b: Check) ?Check {
    if (a.param != b.param) return null;
    const class = if (a.class) |x| (if (b.class) |y| (if (std.mem.eql(u8, x, y)) x else return null) else x) else b.class;
    return .{ .atoms = a.atoms.meet(b.atoms), .class = class, .param = a.param };
}

/// A check being widened over several overloads: nothing yet, a check, or a type no
/// check can test, which no later overload can narrow back.
const Merge = union(enum) {
    none,
    check: Check,
    unchecked,

    fn add(self: *Merge, ck: ?Check) void {
        const next = ck orelse {
            self.* = .unchecked;
            return;
        };
        self.* = switch (self.*) {
            .none => .{ .check = next },
            .check => |cur| if (unionCheck(cur, next)) |u| .{ .check = u } else .unchecked,
            .unchecked => .unchecked,
        };
    }

    fn get(self: Merge) ?Check {
        return switch (self) {
            .check => |ck| ck,
            .none, .unchecked => null,
        };
    }
};

const KwCheck = struct { name: []const u8, check: ?Check };

/// One of several `#:` lines. A null check is a type that can't be tested.
const Overload = struct {
    /// `(?) -> T`, which takes anything.
    any: bool = false,
    req: []const ?Check = &.{},
    opt: []const ?Check = &.{},
    rest: ?Rest = null,
    trail: []const ?Check = &.{},
    req_kw: []const KwCheck = &.{},
    opt_kw: []const KwCheck = &.{},
    kw_rest: ?Rest = null,
    ret: ?Check = null,

    const Rest = struct { check: ?Check };

    fn kw(list: []const KwCheck, name: []const u8) ?KwCheck {
        for (list) |k| if (std.mem.eql(u8, k.name, name)) return k;
        return null;
    }

    fn accepts(self: Overload, n: usize, shape: Shape, kw_given: u64) bool {
        if (self.any) return true;
        const fixed = self.req.len + self.trail.len;
        if (n < fixed or (self.rest == null and n > fixed + self.opt.len)) return false;
        for (shape.keywords) |name| {
            const given = keywordGiven(shape, name, kw_given);
            const listed = kw(self.req_kw, name) != null;
            if (given and !listed and kw(self.opt_kw, name) == null and self.kw_rest == null) return false;
            if (!given and listed) return false;
        }
        return true;
    }

    /// The type the caller's `i`th of `n` positionals has to be.
    fn positional(self: Overload, i: usize, n: usize) ?Check {
        if (self.any) return null;
        if (i < self.req.len) return self.req[i];
        if (i >= n - self.trail.len) return self.trail[i - (n - self.trail.len)];
        const j = i - self.req.len;
        if (j < self.opt.len) return self.opt[j];
        return self.rest.?.check;
    }

    fn keyword(self: Overload, name: []const u8) ?Check {
        if (self.any) return null;
        if (kw(self.req_kw, name) orelse kw(self.opt_kw, name)) |k| return k.check;
        return self.kw_rest.?.check;
    }
};

fn keywordGiven(shape: Shape, name: []const u8, kw_given: u64) bool {
    for (shape.optional_keywords, 0..) |o, i| {
        if (std.mem.eql(u8, o, name)) return kw_given & (@as(u64, 1) << @intCast(i)) != 0;
    }
    return true;
}

/// The checks for each call shape `shape` accepts, or none (with a warning) when a
/// shape is one no overload accepts.
fn shapeChecks(arena: std.mem.Allocator, overloads: []const Overload, shape: Shape, warnings: *std.ArrayList([]const u8)) Error![]const ShapeCheck {
    if (shape.variadic) return &.{};
    // Every combination of optional keywords is a shape of its own.
    const max_optional_keywords = 6;
    if (shape.optional_keywords.len > max_optional_keywords) {
        try warnings.append(arena, try std.fmt.allocPrint(arena, "overloads are not checked on a method with more than {d} optional keywords", .{max_optional_keywords}));
        return &.{};
    }
    for (overloads) |o| for ([_][]const KwCheck{ o.req_kw, o.opt_kw }) |list| for (list) |k| {
        if (!declares(.{ .requireds = &.{}, .optionals = &.{}, .posts = &.{}, .keywords = shape.keywords }, k.name)) {
            try warnings.append(arena, try std.fmt.allocPrint(arena, "the method type has a keyword `{s}` the method does not", .{k.name}));
            return &.{};
        }
    };

    const r = shape.requireds.len;
    const p = shape.posts.len;
    var out: std.ArrayList(ShapeCheck) = .empty;
    const slots = try arena.alloc(Merge, r + shape.optionals.len + p + shape.keywords.len);
    for (0..shape.optionals.len + 1) |given| {
        const n = r + given + p;
        for (0..@as(u64, 1) << @intCast(shape.optional_keywords.len)) |kw_given| {
            @memset(slots, .none);
            var ret: Merge = .none;
            var choices: std.ArrayList(Choice) = .empty;
            // Each overload's own checks, kept apart, with the same slots reused.
            const own = try arena.alloc(Merge, slots.len);
            for (overloads) |o| {
                if (!o.accepts(n, shape, kw_given)) continue;
                @memset(own, .none);
                for (0..n) |i| own[i].add(o.positional(i, n));
                for (shape.keywords, n..) |name, i| {
                    if (keywordGiven(shape, name, kw_given)) own[i].add(o.keyword(name));
                }
                for (own, slots) |x, *slot| if (x != .none) slot.add(x.get());
                ret.add(o.ret);

                const params = try slotParams(arena, shape, n, given, own);
                // An overload taking what an earlier one takes only widens its return.
                for (choices.items) |*ch| {
                    if (!sameParams(ch.params, params)) continue;
                    var widened: Merge = if (ch.ret) |prev| .{ .check = prev } else .unchecked;
                    widened.add(o.ret);
                    ch.ret = widened.get();
                    break;
                } else try choices.append(arena, .{ .params = params, .ret = o.ret });
            }
            if (choices.items.len == 0) {
                try warnings.append(arena, try noOverloadMessage(arena, shape, n, kw_given));
                return &.{};
            }

            try out.append(arena, .{
                .given = given,
                .kw_given = kw_given,
                .params = try slotParams(arena, shape, n, given, slots),
                .ret = ret.get(),
                .overloads = if (choices.items.len > 1) choices.items else &.{},
            });
        }
    }
    return out.items;
}

/// The checked ones among `slots`: a call's `n` positionals, then the method's keywords.
fn slotParams(arena: std.mem.Allocator, shape: Shape, n: usize, given: usize, slots: []const Merge) Error![]const Param {
    const r = shape.requireds.len;
    var params: std.ArrayList(Param) = .empty;
    for (0..n) |i| if (slots[i].get()) |ck| {
        const name = if (i < r) shape.requireds[i] else if (i < r + given) shape.optionals[i - r] else shape.posts[i - r - given];
        try params.append(arena, .{ .name = name, .check = ck });
    };
    for (shape.keywords, n..) |name, i| if (slots[i].get()) |ck| try params.append(arena, .{ .name = name, .check = ck });
    return params.items;
}

fn noOverloadMessage(arena: std.mem.Allocator, shape: Shape, n: usize, kw_given: u64) Error![]const u8 {
    var w: std.Io.Writer.Allocating = .init(arena);
    w.writer.print("no method type accepts {d} positional argument{s}", .{ n, if (n == 1) "" else "s" }) catch return error.OutOfMemory;
    var first = true;
    for (shape.keywords) |name| {
        if (!keywordGiven(shape, name, kw_given)) continue;
        w.writer.print("{s}{s}:", .{ if (first) " and " else ", ", name }) catch return error.OutOfMemory;
        first = false;
    }
    return w.written();
}

pub const Error = error{OutOfMemory};

/// `comments` are the method's leading comments with their `#`.
pub fn read(arena: std.mem.Allocator, comments: []const []const u8, shape: Shape) Error!Annotations {
    var params: std.ArrayList(Param) = .empty;
    var warnings: std.ArrayList([]const u8) = .empty;
    var ret: ?Check = null;
    var lock: Lock = .none;
    var method_types: usize = 0;
    var overloads: std.ArrayList(Overload) = .empty;
    // Held back until it's clear there's one method type: any one of several may
    // disagree with the method's shape.
    var first_warnings: std.ArrayList([]const u8) = .empty;
    var builtins: std.ArrayList([]const u8) = .empty;

    for (comments) |text| {
        const body = if (text.len > 0 and text[0] == '#') text[1..] else continue;
        const trimmed = std.mem.trimStart(u8, body, " \t");
        if (tagLock(trimmed)) |tagged| {
            if (@backingInt(tagged) > @backingInt(lock)) lock = tagged;
            continue;
        }
        // Prose stays prose: only a line that starts like an annotation is parsed, and
        // one that does is held to the grammar.
        if (!isColonAnnotation(text) and !isRbsAnnotation(trimmed)) continue;
        if (std.mem.startsWith(u8, trimmed, "@rbs!") or std.mem.startsWith(u8, trimmed, "@rbs self:")) continue;

        const src = try arena.dupeSentinel(u8, body, 0);
        const parser = newParser(src, shape.type_params) orelse {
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
        const r: Reader = .{ .arena = arena, .src = src, .warnings = &warnings, .type_params = shape.type_params, .builtins = &builtins };
        switch (node.type) {
            c.RBS_AST_RUBY_ANNOTATIONS_COLON_METHOD_TYPE_ANNOTATION => {
                method_types += 1;
                const a = as(c.rbs_ast_ruby_annotations_colon_method_type_annotation_t, node);
                if (method_types == 1) {
                    const first: Reader = .{ .arena = arena, .src = src, .warnings = &first_warnings, .type_params = shape.type_params, .builtins = &builtins };
                    try first.methodType(a.method_type, shape, &params, &ret);
                }
                // An overload is picked by testing its types, which a type
                // parameter can't be yet, so one reads as untyped there.
                const untyped_params: Reader = .{ .arena = arena, .src = src, .warnings = &warnings, .builtins = &builtins };
                try overloads.append(arena, try untyped_params.overload(a.method_type));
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

    // Overloads are told apart by the shape of the call, which entry knows.
    var shapes: []const ShapeCheck = &.{};
    if (method_types > 1) {
        params.clearRetainingCapacity();
        ret = null;
        shapes = try shapeChecks(arena, overloads.items, shape, &warnings);
        var all: Merge = .none;
        for (shapes) |sc| all.add(sc.ret);
        ret = all.get();
    } else try warnings.appendSlice(arena, first_warnings.items);
    return .{ .params = params.items, .ret = ret, .shapes = shapes, .lock = lock, .warnings = warnings.items, .builtin_names = builtins.items };
}

pub fn readIvars(arena: std.mem.Allocator, comments: []const IvarComment, type_params: []const []const u8) Error!IvarAnnotations {
    var decls: std.ArrayList(IvarDecl) = .empty;
    var warnings: std.ArrayList(IvarWarning) = .empty;

    for (comments) |cm| {
        if (!isColonAnnotation(cm.text)) continue;
        const body = cm.text[1..];

        const src = try arena.dupeSentinel(u8, body, 0);
        const parser = newParser(src, type_params) orelse {
            try warnings.append(arena, .{ .line = cm.line, .message = "the RBS parser would not start" });
            continue;
        };
        defer c.rbs_parser_free(parser);

        var annotation: ?*c.rbs_ast_ruby_annotations_t = null;
        _ = c.rbs_parse_inline_trailing_annotation(parser, @ptrCast(&annotation));
        if (parser.*.@"error") |err| {
            try warnings.append(arena, .{
                .line = cm.line,
                .message = try std.fmt.allocPrint(arena, "bad RBS annotation `{s}`: {s}", .{ strip(body), std.mem.span(err.*.message) }),
            });
            continue;
        }

        const node: *c.rbs_node_t = @ptrCast(annotation orelse continue);
        if (node.type != c.RBS_AST_RUBY_ANNOTATIONS_NODE_TYPE_ASSERTION) continue;

        var reader_warnings: std.ArrayList([]const u8) = .empty;
        var builtins: std.ArrayList([]const u8) = .empty;
        const r: Reader = .{ .arena = arena, .src = src, .warnings = &reader_warnings, .type_params = type_params, .builtins = &builtins };
        const ck = try r.check(as(c.rbs_ast_ruby_annotations_node_type_assertion_t, node).type);
        for (reader_warnings.items) |w| try warnings.append(arena, .{ .line = cm.line, .message = w });
        const new = ck orelse continue;

        for (decls.items) |d| {
            if (!std.mem.eql(u8, d.name, cm.name)) continue;
            if (!sameCheck(d.check, new)) return .{ .decls = decls.items, .warnings = warnings.items, .conflict = .{
                .line = cm.line,
                .message = try std.fmt.allocPrint(arena, "`{s}` already has a different type, declared on line {d}", .{ cm.name, d.line }),
            } };
            break;
        } else try decls.append(arena, .{ .name = cm.name, .check = new, .line = cm.line, .builtin_names = builtins.items });
    }

    return .{ .decls = decls.items, .warnings = warnings.items };
}

pub const TypeParams = struct {
    names: []const []const u8 = &.{},
    /// One per name, in the same order.
    constraints: []const TypeParamConstraints = &.{},
    warning: ?[]const u8 = null,
};

/// What a type parameter's argument must be: within `upper` (`E < Numeric`), take
/// in `lower` (`E > Integer`), or be `fixed` (`E = Integer`, as Sorbet reads it).
pub const TypeParamConstraints = struct {
    upper: ?Check = null,
    lower: ?Check = null,
    fixed: ?Check = null,

    pub fn any(self: TypeParamConstraints) bool {
        return self.upper != null or self.lower != null or self.fixed != null;
    }
};

/// `#: [E, out F < Numeric]` above a class: its type parameters' names, in order.
pub fn readTypeParams(arena: std.mem.Allocator, comments: []const []const u8) Error!TypeParams {
    for (comments) |text| {
        if (!isColonAnnotation(text)) continue;
        const body = text[2..];
        if (!std.mem.startsWith(u8, std.mem.trimStart(u8, body, " \t"), "[")) continue;

        const src = try arena.dupeSentinel(u8, body, 0);
        const parser = newParser(src, &.{}) orelse return .{ .warning = "the RBS parser would not start" };
        defer c.rbs_parser_free(parser);

        var list: ?*c.rbs_node_list_t = null;
        _ = c.rbs_parse_type_params(parser, true, @ptrCast(&list));
        if (parser.*.@"error") |err| {
            return .{ .warning = try std.fmt.allocPrint(arena, "bad RBS annotation `{s}`: {s}", .{ strip(text), std.mem.span(err.*.message) }) };
        }

        var warnings: std.ArrayList([]const u8) = .empty;
        // A bound naming a parameter can't be checked, so it reads as untyped.
        const r: Reader = .{ .arena = arena, .src = src, .warnings = &warnings };
        var names: std.ArrayList([]const u8) = .empty;
        var constraints: std.ArrayList(TypeParamConstraints) = .empty;
        var it = list.?.head;
        while (it) |n| : (it = n.*.next) {
            const p = as(c.rbs_ast_type_param_t, n.*.node);
            try names.append(arena, r.text(p.name_range));
            try constraints.append(arena, .{
                .upper = if (p.upper_bound) |b| try r.check(b) else null,
                .lower = if (p.lower_bound) |b| try r.check(b) else null,
                .fixed = if (p.default_type) |b| try r.check(b) else null,
            });
        }
        return .{
            .names = names.items,
            .constraints = constraints.items,
            .warning = if (warnings.items.len > 0) warnings.items[0] else null,
        };
    }
    return .{};
}

pub const TypeApplication = struct {
    /// The class as written: `Box`, `A::Box`.
    class: []const u8,
    /// One per type argument, null for one that can't be checked, like `untyped`.
    args: []const ?Check,
};

pub const TypeApplicationRead = struct {
    app: ?TypeApplication = null,
    warning: ?[]const u8 = null,
};

/// `#: Box[Integer, Foo?]` after `x = Box.new(...)`: the class and its type
/// arguments. Nothing for a type with no arguments, which binds nothing.
pub fn readTypeApplication(arena: std.mem.Allocator, text: []const u8, type_params: []const []const u8) Error!TypeApplicationRead {
    if (!isColonAnnotation(text)) return .{};
    const body = text[1..];
    const src = try arena.dupeSentinel(u8, body, 0);
    const parser = newParser(src, type_params) orelse return .{ .warning = "the RBS parser would not start" };
    defer c.rbs_parser_free(parser);

    var annotation: ?*c.rbs_ast_ruby_annotations_t = null;
    _ = c.rbs_parse_inline_trailing_annotation(parser, @ptrCast(&annotation));
    if (parser.*.@"error") |err| {
        return .{ .warning = try std.fmt.allocPrint(arena, "bad RBS annotation `{s}`: {s}", .{ strip(text), std.mem.span(err.*.message) }) };
    }
    const node: *c.rbs_node_t = @ptrCast(annotation orelse return .{});
    if (node.type != c.RBS_AST_RUBY_ANNOTATIONS_NODE_TYPE_ASSERTION) return .{};
    const ty = as(c.rbs_ast_ruby_annotations_node_type_assertion_t, node).type;
    if (ty.*.type != c.RBS_TYPES_CLASS_INSTANCE) return .{};
    const inst = as(c.rbs_types_class_instance_t, ty);
    if (inst.args.*.length == 0) return .{};

    var warnings: std.ArrayList([]const u8) = .empty;
    const r: Reader = .{ .arena = arena, .src = src, .warnings = &warnings };
    var args: std.ArrayList(?Check) = .empty;
    var it = inst.args.*.head;
    while (it) |n| : (it = n.*.next) try args.append(arena, try r.check(n.*.node));
    return .{
        .app = .{ .class = r.text(inst.name_range), .args = args.items },
        .warning = if (warnings.items.len > 0) warnings.items[0] else null,
    };
}

/// A parser over `src` that reads `type_params` as type variables.
fn newParser(src: [:0]const u8, type_params: []const []const u8) ?*c.rbs_parser_t {
    const parser = c.rbs_parser_new(c.rbs_string_new(src.ptr, src.ptr + src.len), c.RBS_ENCODING_UTF_8_ENTRY, 0, @intCast(src.len)) orelse return null;
    if (type_params.len == 0) return parser;
    c.rbs_parser_push_typevar_table(parser, true);
    for (type_params) |name| {
        const id = c.rbs_constant_pool_insert_shared(&parser.*.constant_pool, name.ptr, name.len);
        // The table on top is the empty one just pushed, which always takes an insert.
        std.debug.assert(c.rbs_parser_insert_typevar(parser, id));
    }
    return parser;
}

/// The tag a whole comment is, if it is one.
pub fn tagOf(comment: []const u8) ?Lock {
    if (comment.len == 0 or comment[0] != '#') return null;
    return tagLock(std.mem.trimStart(u8, comment[1..], " \t"));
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

pub fn isColonAnnotation(text: []const u8) bool {
    return std.mem.startsWith(u8, text, "#:") and !isRdocDirective(text[1..]);
}

// RDoc directives match `:[\w-]+:` not followed by `:`.
fn isRdocDirective(body: []const u8) bool {
    if (body.len < 3 or body[0] != ':') return false;
    var i: usize = 1;
    while (i < body.len and (std.ascii.isAlphanumeric(body[i]) or body[i] == '_' or body[i] == '-')) : (i += 1) {}
    if (i == 1 or i >= body.len or body[i] != ':') return false;
    return i + 1 == body.len or body[i + 1] != ':';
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
    /// The type variables a check may name, which read as untyped when empty.
    type_params: []const []const u8 = &.{},
    builtins: ?*std.ArrayList([]const u8) = null,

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

    fn overload(self: Reader, node: *c.rbs_node_t) Error!Overload {
        const method_type = as(c.rbs_method_type_t, node);
        if (method_type.type.*.type != c.RBS_TYPES_FUNCTION) return .{
            .any = true,
            .ret = try self.check(as(c.rbs_types_untyped_function_t, method_type.type).return_type),
        };
        const func = as(c.rbs_types_function_t, method_type.type);
        return .{
            .req = try self.positionals(func.required_positionals),
            .opt = try self.positionals(func.optional_positionals),
            .rest = try self.rest(func.rest_positionals),
            .trail = try self.positionals(func.trailing_positionals),
            .req_kw = try self.keywords(func.required_keywords),
            .opt_kw = try self.keywords(func.optional_keywords),
            .kw_rest = try self.rest(func.rest_keywords),
            .ret = try self.check(func.return_type),
        };
    }

    fn positionals(self: Reader, list: *c.rbs_node_list_t) Error![]const ?Check {
        const out = try self.arena.alloc(?Check, list.length);
        var it = list.head;
        var i: usize = 0;
        while (it) |n| : ({
            it = n.*.next;
            i += 1;
        }) out[i] = try self.check(as(c.rbs_types_function_param_t, n.*.node).type);
        return out;
    }

    fn rest(self: Reader, node: ?*c.rbs_node_t) Error!?Overload.Rest {
        const n = node orelse return null;
        return .{ .check = try self.check(as(c.rbs_types_function_param_t, n).type) };
    }

    fn keywords(self: Reader, hash: *c.rbs_hash_t) Error![]const KwCheck {
        var out: std.ArrayList(KwCheck) = .empty;
        var it = hash.head;
        while (it) |kv| : (it = kv.*.next) {
            try out.append(self.arena, .{
                .name = self.text(kv.*.key.*.location),
                .check = try self.check(as(c.rbs_types_function_param_t, kv.*.value).type),
            });
        }
        return out.items;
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
                const top_level = std.mem.startsWith(u8, name, "::");
                if (builtinAtoms(if (top_level) name[2..] else name)) |atoms| {
                    ck.atoms = ck.atoms.meet(atoms);
                    if (!top_level) if (self.builtins) |list| {
                        for (list.items) |seen| {
                            if (std.mem.eql(u8, seen, name)) break;
                        } else try list.append(self.arena, name);
                    };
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
            c.RBS_TYPES_VARIABLE => {
                const name = self.text(ty.location);
                const index = for (self.type_params, 0..) |p, i| {
                    if (std.mem.eql(u8, p, name)) break i;
                } else return false;
                // One parameter per check.
                if (ck.param != null and ck.param.? != index) return false;
                ck.param = @intCast(index);
            },
            else => return false,
        }
        return true;
    }
};

/// What a builtin's instances look like, for the classes a guard can check by atom
/// alone. A bare name means the builtin even where a lexical constant shadows it.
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

test "a builtin type checks by atom with or without ::, and a bare one is recorded" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = try readOne(arena.allocator(), &.{"#: (Integer, ::String, Integer?) -> ::Integer"}, .{
        .requireds = &.{ "x", "y", "z" },
        .optionals = &.{},
        .posts = &.{},
        .keywords = &.{},
    });

    try testing.expect(a.params[0].check.class == null);
    try testing.expect(a.params[1].check.atoms.isOnly(.string));
    try testing.expect(a.params[1].check.class == null);
    try testing.expect(a.ret.?.atoms.eql(.initMany(&.{ .fixnum, .bignum })));
    try testing.expectEqual(1, a.builtin_names.len);
    try testing.expectEqualStrings("Integer", a.builtin_names[0]);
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

test "overloads check each call shape against the overloads that accept it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const int: TypeSet = .initMany(&.{ .fixnum, .bignum });

    const by_count = try read(arena.allocator(), &.{ "#: () -> Integer", "#: (Integer) -> Array[Integer]" }, .{
        .requireds = &.{},
        .optionals = &.{"n"},
        .posts = &.{},
        .keywords = &.{},
    });
    try testing.expectEqual(0, by_count.warnings.len);
    try testing.expectEqual(2, by_count.shapes.len);
    try testing.expectEqual(0, by_count.shapes[0].params.len);
    try testing.expect(by_count.shapes[0].ret.?.atoms.eql(int));
    try testing.expectEqualStrings("n", by_count.shapes[1].params[0].name);
    try testing.expect(by_count.shapes[1].ret.?.atoms.isOnly(.array));
    try testing.expect(by_count.ret.?.atoms.eql(int.meet(.initOne(.array))));

    // Two overloads taking the same call: the call picks between them, in order.
    const by_type = try read(arena.allocator(), &.{ "#: (Integer) -> Integer", "#: (String) -> String", "#: (Integer) -> Symbol" }, .{
        .requireds = &.{"x"},
        .optionals = &.{},
        .posts = &.{},
        .keywords = &.{},
    });
    try testing.expectEqual(1, by_type.shapes.len);
    const sc = by_type.shapes[0];
    try testing.expect(sc.params[0].check.atoms.eql(int.meet(.initOne(.string))));
    try testing.expectEqual(2, sc.overloads.len);
    try testing.expect(sc.overloads[0].params[0].check.atoms.eql(int));
    // The third takes what the first does, so it only widens the first's return.
    try testing.expect(sc.overloads[0].ret.?.atoms.eql(int.meet(.initOne(.symbol))));
    try testing.expect(sc.overloads[1].params[0].check.atoms.isOnly(.string));

    const by_keyword = try read(arena.allocator(), &.{ "#: (Integer) -> Integer", "#: (Integer, key: String) -> String" }, .{
        .requireds = &.{"a"},
        .optionals = &.{},
        .posts = &.{},
        .keywords = &.{"key"},
        .optional_keywords = &.{"key"},
    });
    try testing.expectEqual(2, by_keyword.shapes.len);
    try testing.expectEqual(1, by_keyword.shapes[0].params.len);
    try testing.expect(by_keyword.shapes[0].ret.?.atoms.eql(int));
    try testing.expectEqual(1, by_keyword.shapes[1].kw_given);
    try testing.expectEqualStrings("key", by_keyword.shapes[1].params[1].name);
    try testing.expect(by_keyword.shapes[1].ret.?.atoms.isOnly(.string));
}

test "overloads that leave a call shape uncovered are ignored with a warning" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = try read(arena.allocator(), &.{ "#: (Integer) -> Integer", "#: (String) -> String" }, .{
        .requireds = &.{},
        .optionals = &.{"n"},
        .posts = &.{},
        .keywords = &.{},
    });
    try testing.expectEqual(0, a.shapes.len);
    try testing.expect(a.ret == null);
    try testing.expectEqual(1, a.warnings.len);
    try testing.expectEqualStrings("no method type accepts 0 positional arguments", a.warnings[0]);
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
    const a = try readOne(arena.allocator(), &.{
        "# :stopdoc:",
        "# :nodoc:",
        "# :startdoc:",
        "#:nodoc:",
        "#:nodoc: all",
        "#:nodoc: internal use only",
        "#:stopdoc:",
        "#:startdoc:",
        "#:call-seq:",
        "#:yield: +key+",
    }, shape);
    try testing.expectEqual(0, a.warnings.len);
    try testing.expectEqual(0, a.params.len);
    try testing.expect(a.ret == null);

    const ivars = try readIvars(arena.allocator(), &.{
        .{ .name = "@x", .text = "#:nodoc:", .line = 1 },
        .{ .name = "@y", .text = "#:nodoc: internal use only", .line = 2 },
    }, &.{});
    try testing.expectEqual(0, ivars.warnings.len);
    try testing.expectEqual(0, ivars.decls.len);

    const app = try readTypeApplication(arena.allocator(), "#:nodoc: internal use only", &.{});
    try testing.expect(app.app == null);
    try testing.expect(app.warning == null);

    // `::` after a name is not an RDoc directive, so a missing space still warns.
    const bad = try readTypeApplication(arena.allocator(), "#:Foo::Bar", &.{});
    try testing.expect(bad.app == null);
    try testing.expect(bad.warning != null);
}

test "type parameters are read from #: [...] above a class" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = try readTypeParams(arena.allocator(), &.{ "# A box.", "#: [unchecked out E < Numeric, F = Integer]" });
    try testing.expect(a.warning == null);
    try testing.expectEqual(2, a.names.len);
    try testing.expectEqualStrings("E", a.names[0]);
    try testing.expectEqualStrings("F", a.names[1]);
    try testing.expectEqualStrings("Numeric", a.constraints[0].upper.?.class.?);
    try testing.expect(a.constraints[0].lower == null and a.constraints[0].fixed == null);
    try testing.expect(a.constraints[1].fixed.?.atoms.eql(.initMany(&.{ .fixnum, .bignum })));
    try testing.expect(!(try readTypeParams(arena.allocator(), &.{"#: [T > Integer]"})).constraints[0].lower.?.atoms.isBottom());

    try testing.expectEqual(0, (try readTypeParams(arena.allocator(), &.{"#: Integer"})).names.len);
    try testing.expectEqualStrings("bad RBS annotation `#: [e]`: expected a token `tUIDENT`", (try readTypeParams(arena.allocator(), &.{"#: [e]"})).warning.?);
}

test "a type parameter is read as its position, beside what else the check takes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const shape: Shape = .{ .requireds = &.{"x"}, .optionals = &.{}, .posts = &.{}, .keywords = &.{}, .type_params = &.{ "K", "V" } };
    const a = try read(arena.allocator(), &.{"#: (V) -> V?"}, shape);
    try testing.expectEqual(0, a.warnings.len);
    try testing.expectEqual(1, a.params[0].check.param.?);
    try testing.expect(a.params[0].check.atoms.isBottom());
    try testing.expectEqual(1, a.ret.?.param.?);
    try testing.expect(a.ret.?.atoms.isOnly(.nil));

    // An overload is picked by testing its types, so there a parameter is untyped.
    const two = try read(arena.allocator(), &.{ "#: (V) -> V", "#: (Integer) -> V" }, shape);
    try testing.expect(two.ret == null);

    const ivars = try readIvars(arena.allocator(), &.{.{ .name = "@x", .text = "#: K", .line = 1 }}, &.{ "K", "V" });
    try testing.expectEqual(0, ivars.decls[0].check.param.?);
}

test "a type application is read from a #: after new" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = (try readTypeApplication(arena.allocator(), "#: A::Box[Integer, Foo?, untyped]", &.{})).app.?;
    try testing.expectEqualStrings("A::Box", a.class);
    try testing.expectEqual(3, a.args.len);
    try testing.expect(a.args[0].?.atoms.eql(.initMany(&.{ .fixnum, .bignum })));
    try testing.expectEqualStrings("Foo", a.args[1].?.class.?);
    try testing.expect(a.args[1].?.atoms.isOnly(.nil));
    try testing.expect(a.args[2] == null);

    try testing.expect((try readTypeApplication(arena.allocator(), "#: Box", &.{})).app == null);
    try testing.expect((try readTypeApplication(arena.allocator(), "# Box[Integer]", &.{})).app == null);
    try testing.expect((try readTypeApplication(arena.allocator(), "#: Box[", &.{})).warning != null);
}

test "instance variable types are read from #: comments" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const parsed = try readIvars(arena.allocator(), &.{
        .{ .name = "@n", .text = "#: Integer", .line = 2 },
        .{ .name = "@name", .text = "#: String?", .line = 3 },
        .{ .name = "@node", .text = "#: A::B", .line = 4 },
        .{ .name = "@n", .text = "#: Integer", .line = 5 },
        .{ .name = "@prose", .text = "# just prose", .line = 6 },
    }, &.{});

    try testing.expectEqual(0, parsed.warnings.len);
    try testing.expectEqual(3, parsed.decls.len);
    try testing.expectEqualStrings("@n", parsed.decls[0].name);
    try testing.expect(parsed.decls[0].check.atoms.eql(.initMany(&.{ .fixnum, .bignum })));
    try testing.expectEqualStrings("@name", parsed.decls[1].name);
    try testing.expect(parsed.decls[1].check.atoms.eql(.initMany(&.{ .string, .nil })));
    try testing.expectEqualStrings("@node", parsed.decls[2].name);
    try testing.expectEqualStrings("A::B", parsed.decls[2].check.class.?);
}

test "an ivar given two different types is a conflict" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const parsed = try readIvars(arena.allocator(), &.{
        .{ .name = "@n", .text = "#: Integer", .line = 2 },
        .{ .name = "@n", .text = "#: String", .line = 7 },
    }, &.{});

    try testing.expectEqual(7, parsed.conflict.?.line);
    try testing.expectEqualStrings("`@n` already has a different type, declared on line 2", parsed.conflict.?.message);
}
