//! A method's RBS signature. `tool/gentypes` reads the builtins' into the
//! `rbs_signatures` table at build time; a user method's `#:` lines are read when
//! something asks for them.
//!
//! Types are RBS's, not lattice atoms: `src/frontend/type_lattice.zig` decides which
//! ones it can use.

const std = @import("std");
const c = @import("rbs_c");

const Allocator = std.mem.Allocator;

/// One overload.
pub const Signature = struct {
    /// Fully qualified Ruby class or module the method is defined on.
    class: []const u8,
    method: []const u8,
    /// `def self.method`, on the class's singleton.
    singleton: bool = false,
    /// Positional parameters the overload requires.
    min_arity: u8,
    /// Most positionals it accepts, or null for `*rest` or `(?)`.
    max_arity: ?u8,
    params: Params = .{},
    block: ?Block = null,
    returns: Leaves,
    /// The method's own type variables, `[T] (T) -> T`'s `T`.
    type_params: []const []const u8 = &.{},

    pub fn key(self: Signature) Key {
        return .{ .class = self.class, .method = self.method, .singleton = self.singleton };
    }
};

/// Which method a row is for. The builtin table is sorted by key, so a method's
/// overloads sit together in the order they were written.
pub const Key = struct {
    class: []const u8,
    method: []const u8,
    singleton: bool,

    pub fn order(a: Key, b: Key) std.math.Order {
        const by_class = std.mem.order(u8, a.class, b.class);
        if (by_class != .eq) return by_class;
        if (a.singleton != b.singleton) return if (b.singleton) .lt else .gt;
        return std.mem.order(u8, a.method, b.method);
    }

    pub fn lessThan(_: void, a: Signature, b: Signature) bool {
        return order(a.key(), b.key()) == .lt;
    }
};

pub const Params = struct {
    /// `(?)`, which says nothing about the parameters.
    untyped: bool = false,
    required: []const Param = &.{},
    optional: []const Param = &.{},
    rest: ?Param = null,
    trailing: []const Param = &.{},
    required_keywords: []const Keyword = &.{},
    optional_keywords: []const Keyword = &.{},
    rest_keywords: ?Param = null,
};

pub const Param = struct {
    /// `(Integer count)`'s `count`, which RBS leaves optional.
    name: ?[]const u8 = null,
    type: Leaves,
};

pub const Keyword = struct {
    name: []const u8,
    type: Leaves,
};

pub const Block = struct {
    required: bool,
    params: Params = .{},
    returns: Leaves,
};

/// A type's union members.
pub const Leaves = []const Leaf;

/// A class instance type, or any other type as its text.
pub const Leaf = struct {
    name: []const u8,
    /// Type arguments as text, except a symbol literal, which is its value after a
    /// colon however it was quoted.
    args: []const []const u8 = &.{},
    /// Inside `frozen[...]`, ZRuby's alias for a type whose values are frozen.
    frozen: bool = false,
};

pub const Error = error{ OutOfMemory, BadFrozen };

/// Reads parsed RBS into signatures. Names and types are the text RBS parsed them
/// from, which is the spelling the annotation used.
pub const Reader = struct {
    gpa: Allocator,
    source: []const u8,
    parser: *c.rbs_parser_t,

    pub fn signature(self: Reader, class: []const u8, method: []const u8, method_type: *c.rbs_method_type_t) Error!Signature {
        const block: ?Block = if (method_type.block) |b| blk: {
            const params, const returns = try self.function(b.*.type);
            break :blk .{ .required = b.*.required, .params = params, .returns = returns };
        } else null;
        const params, const returns = try self.function(method_type.type);
        var type_params: std.ArrayList([]const u8) = .empty;
        var it = method_type.type_params.*.head;
        while (it) |n| : (it = n.*.next) try type_params.append(self.gpa, self.text(as(c.rbs_ast_type_param_t, n.*.node).name_range));
        const min = params.required.len + params.trailing.len;
        const max: ?usize = if (params.untyped or params.rest != null) null else min + params.optional.len;
        return .{
            .class = class,
            .method = method,
            .min_arity = @intCast(if (params.untyped) 0 else min),
            .max_arity = if (max) |m| @intCast(m) else null,
            .params = params,
            .block = block,
            .returns = returns,
            .type_params = type_params.items,
        };
    }

    fn function(self: Reader, ty: *c.rbs_node_t) Error!struct { Params, Leaves } {
        if (ty.type != c.RBS_TYPES_FUNCTION) {
            return .{ .{ .untyped = true }, try self.leaves(as(c.rbs_types_untyped_function_t, ty).return_type) };
        }
        const func = as(c.rbs_types_function_t, ty);
        return .{ .{
            .required = try self.positionals(func.required_positionals),
            .optional = try self.positionals(func.optional_positionals),
            .rest = if (func.rest_positionals) |rest| try self.param(rest) else null,
            .trailing = try self.positionals(func.trailing_positionals),
            .required_keywords = try self.keywords(func.required_keywords),
            .optional_keywords = try self.keywords(func.optional_keywords),
            .rest_keywords = if (func.rest_keywords) |rest| try self.param(rest) else null,
        }, try self.leaves(func.return_type) };
    }

    fn text(self: Reader, range: c.rbs_location_range) []const u8 {
        return self.source[@intCast(range.start_byte)..@intCast(range.end_byte)];
    }

    pub fn leaves(self: Reader, ty: *c.rbs_node_t) Error!Leaves {
        var out: std.ArrayList(Leaf) = .empty;
        try self.addLeaves(ty, &out);
        return out.items;
    }

    /// A union's members, flattened. `Integer?` is `Integer | nil`, and both arrive
    /// here as two leaves.
    fn addLeaves(self: Reader, ty: *c.rbs_node_t, out: *std.ArrayList(Leaf)) Error!void {
        switch (ty.type) {
            c.RBS_TYPES_ALIAS => {
                const alias = as(c.rbs_types_alias_t, ty);
                if (!std.mem.eql(u8, self.text(alias.name_range), "frozen")) return out.append(self.gpa, .{ .name = self.text(ty.location) });
                if (alias.args.*.length != 1) return error.BadFrozen;
                const from = out.items.len;
                try self.addLeaves(alias.args.*.head.*.node, out);
                for (out.items[from..]) |*leaf| leaf.frozen = true;
            },
            c.RBS_TYPES_UNION => {
                var it = as(c.rbs_types_union_t, ty).types.*.head;
                while (it) |n| : (it = n.*.next) try self.addLeaves(n.*.node, out);
            },
            c.RBS_TYPES_OPTIONAL => {
                try self.addLeaves(as(c.rbs_types_optional_t, ty).type, out);
                try out.append(self.gpa, .{ .name = "nil" });
            },
            c.RBS_TYPES_CLASS_INSTANCE => {
                const inst = as(c.rbs_types_class_instance_t, ty);
                var args: std.ArrayList([]const u8) = .empty;
                var it = inst.args.*.head;
                while (it) |n| : (it = n.*.next) try args.append(self.gpa, try self.argText(n.*.node));
                try out.append(self.gpa, .{ .name = self.text(inst.name_range), .args = args.items });
            },
            else => try out.append(self.gpa, .{ .name = self.text(ty.location) }),
        }
    }

    fn argText(self: Reader, ty: *c.rbs_node_t) Error![]const u8 {
        if (ty.type == c.RBS_TYPES_LITERAL) {
            const lit = as(c.rbs_types_literal_t, ty).literal;
            if (lit.*.type == c.RBS_AST_SYMBOL) {
                const sym = c.rbs_constant_pool_id_to_constant(&self.parser.constant_pool, as(c.rbs_ast_symbol_t, lit).constant_id);
                return std.mem.concat(self.gpa, u8, &.{ ":", sym.*.start[0..sym.*.length] });
            }
        }
        return self.text(ty.location);
    }

    fn param(self: Reader, node: *c.rbs_node_t) Error!Param {
        const p = as(c.rbs_types_function_param_t, node);
        return .{ .name = if (p.name != null) self.text(p.name_range) else null, .type = try self.leaves(p.type) };
    }

    fn positionals(self: Reader, list: *const c.rbs_node_list_t) Error![]const Param {
        var out: std.ArrayList(Param) = .empty;
        var it = list.head;
        while (it) |n| : (it = n.*.next) try out.append(self.gpa, try self.param(n.*.node));
        return out.items;
    }

    fn keywords(self: Reader, hash: *const c.rbs_hash_t) Error![]const Keyword {
        var out: std.ArrayList(Keyword) = .empty;
        var it = hash.head;
        while (it) |kv| : (it = kv.*.next) {
            try out.append(self.gpa, .{ .name = self.text(kv.*.key.*.location), .type = (try self.param(kv.*.value)).type });
        }
        return out.items;
    }
};

/// One `#:` method type, or null when it doesn't parse.
pub fn parse(gpa: Allocator, class: []const u8, method: []const u8, text: [:0]const u8) Error!?Signature {
    const parser = c.rbs_parser_new(c.rbs_string_new(text.ptr, text.ptr + text.len), c.RBS_ENCODING_UTF_8_ENTRY, 0, @intCast(text.len)) orelse return null;
    defer c.rbs_parser_free(parser);
    var method_type: ?*c.rbs_method_type_t = null;
    if (!c.rbs_parse_method_type(parser, @ptrCast(&method_type), true, false) or parser.*.@"error" != null) return null;
    const r: Reader = .{ .gpa = gpa, .source = text, .parser = parser };
    return try r.signature(try gpa.dupe(u8, class), try gpa.dupe(u8, method), method_type orelse return null);
}

/// One type, as a type argument's text or a declaration's formatted type, or null
/// when it doesn't parse.
pub fn parseType(gpa: Allocator, text: [:0]const u8) Error!?Leaves {
    const parser = c.rbs_parser_new(c.rbs_string_new(text.ptr, text.ptr + text.len), c.RBS_ENCODING_UTF_8_ENTRY, 0, @intCast(text.len)) orelse return null;
    defer c.rbs_parser_free(parser);
    var ty: ?*c.rbs_node_t = null;
    if (!c.rbs_parse_type(parser, &ty, true, true, true) or parser.*.@"error" != null) return null;
    const r: Reader = .{ .gpa = gpa, .source = text, .parser = parser };
    return try r.leaves(ty orelse return null);
}

/// An RBS node as the struct its `type` says it is.
pub fn as(comptime T: type, node: anytype) *T {
    return @ptrCast(@alignCast(node));
}
