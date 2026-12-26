//! What CRuby makes of a condition, which decides what `Coverage` can count in it.
//!
//! A condition that is a constant is never tested, so CRuby compiles just one side of an
//! `if` on it. The other side has no lines and the `if` has no branches.

const std = @import("std");
const c = @import("prism_c");
const prism = @import("prism.zig");

pub const Node = c.pm_node_t;

pub fn as(comptime T: type, node: *const Node) *const T {
    return @ptrCast(@alignCast(node));
}

pub fn opt(ptr: anytype) ?*const Node {
    return @ptrCast(@alignCast(ptr));
}

pub fn nodesOf(list: *const c.pm_node_list_t) []const *const Node {
    if (list.size == 0) return &.{};
    return @ptrCast(list.nodes[0..list.size]);
}

pub fn hasFlag(node: *const Node, flag: anytype) bool {
    return node.flags & @as(c.pm_node_flags_t, @intCast(flag)) != 0;
}

/// Emits nothing when its value is unused.
pub fn isPure(node: *const Node) bool {
    return switch (node.type) {
        c.PM_LOCAL_VARIABLE_READ_NODE,
        c.PM_IT_LOCAL_VARIABLE_READ_NODE,
        c.PM_INSTANCE_VARIABLE_READ_NODE,
        c.PM_CLASS_VARIABLE_READ_NODE,
        c.PM_SELF_NODE,
        c.PM_NIL_NODE,
        c.PM_TRUE_NODE,
        c.PM_FALSE_NODE,
        c.PM_INTEGER_NODE,
        c.PM_FLOAT_NODE,
        c.PM_RATIONAL_NODE,
        c.PM_IMAGINARY_NODE,
        c.PM_STRING_NODE,
        c.PM_SYMBOL_NODE,
        c.PM_REGULAR_EXPRESSION_NODE,
        c.PM_SOURCE_FILE_NODE,
        c.PM_SOURCE_LINE_NODE,
        c.PM_SOURCE_ENCODING_NODE,
        c.PM_DEFINED_NODE,
        => true,
        c.PM_ARRAY_NODE => for (nodesOf(&as(c.pm_array_node_t, node).elements)) |e| {
            if (!isPure(e)) break false;
        } else true,
        c.PM_HASH_NODE => hasFlag(node, c.PM_NODE_FLAG_STATIC_LITERAL),
        c.PM_INTERPOLATED_STRING_NODE => hasFlag(node, c.PM_INTERPOLATED_STRING_NODE_FLAGS_LITERAL_CONTENT),
        c.PM_PARENTHESES_NODE => if (opt(as(c.pm_parentheses_node_t, node).body)) |body| isPure(body) else true,
        c.PM_STATEMENTS_NODE => for (nodesOf(&as(c.pm_statements_node_t, node).body)) |s| {
            if (!isPure(s)) break false;
        } else true,
        else => false,
    };
}

fn asksForFrozenStrings(parser: *const c.pm_parser_t) bool {
    var comment = c.pm_parser_magic_comments_first(parser);
    while (comment) |m| : (comment = c.pm_magic_comment_next(m)) {
        const key = prism.text(parser, c.pm_magic_comment_key(m));
        if (key.len != "frozen_string_literal".len) continue;
        for (key, "frozen_string_literal") |a, b| {
            if (std.ascii.toLower(a) != b and !(a == '-' and b == '_')) break;
        } else return std.ascii.eqlIgnoreCase(prism.text(parser, c.pm_magic_comment_value(m)), "true");
    }
    return false;
}

/// What's in parentheses or in a `begin` with no other clauses.
pub fn onlyBody(node: *const Node) ?*const Node {
    if (node.type == c.PM_PARENTHESES_NODE) return opt(as(c.pm_parentheses_node_t, node).body);
    if (node.type != c.PM_BEGIN_NODE) return null;
    const n = as(c.pm_begin_node_t, node);
    if (n.rescue_clause != null or n.else_clause != null or n.ensure_clause != null) return null;
    return opt(n.statements);
}

/// The value of parentheses or a `begin` that does nothing else.
pub fn onlyValue(node: *const Node) ?*const Node {
    if (node.type != c.PM_STATEMENTS_NODE) return onlyBody(node);
    const body = nodesOf(&as(c.pm_statements_node_t, node).body);
    for (body[0 .. body.len - 1]) |s| if (!isPure(s)) return null;
    return body[body.len - 1];
}

/// Whether CRuby drops the object that a predicate makes instead of testing it.
pub fn isDiscarded(node: *const Node) bool {
    return switch (node.type) {
        c.PM_ARRAY_NODE => !hasFlag(node, c.PM_ARRAY_NODE_FLAGS_CONTAINS_SPLAT),
        c.PM_INTERPOLATED_STRING_NODE => true,
        else => false,
    };
}

pub const Condition = struct {
    /// Whether the file asks for frozen strings, which can then be part of a constant.
    /// ZRuby freezes them either way, but what is counted should not depend on that.
    frozen_strings: bool,

    pub fn init(parser: *const c.pm_parser_t) Condition {
        return .{ .frozen_strings = asksForFrozenStrings(parser) };
    }

    /// Whether anything in a predicate goes on to the branch for `truth`. CRuby doesn't
    /// compile a branch that nothing jumps to.
    pub fn jumpsTo(self: *const Condition, predicate: *const Node, truth: bool) bool {
        const left: *const Node, const right: *const Node, const ends = switch (predicate.type) {
            c.PM_AND_NODE => .{ as(c.pm_and_node_t, predicate).left, as(c.pm_and_node_t, predicate).right, false },
            c.PM_OR_NODE => .{ as(c.pm_or_node_t, predicate).left, as(c.pm_or_node_t, predicate).right, true },
            else => return (self.testedTruth(predicate) orelse return true) == truth,
        };
        return self.jumpsTo(right, truth) or (truth == ends and self.jumpsTo(left, truth));
    }

    /// Which way a predicate that CRuby makes no instructions for goes, or null if it makes some.
    pub fn constantTruth(self: *const Condition, node: *const Node) ?bool {
        return switch (node.type) {
            c.PM_NIL_NODE => false,
            // Only tested directly: anywhere else, these make a new object.
            c.PM_STRING_NODE, c.PM_LAMBDA_NODE => true,
            c.PM_ARRAY_NODE => if (isPure(node)) true else null,
            // `"a" "b"`
            c.PM_INTERPOLATED_STRING_NODE => if (hasFlag(node, c.PM_INTERPOLATED_STRING_NODE_FLAGS_LITERAL_CONTENT)) true else null,
            c.PM_AND_NODE => {
                const n = as(c.pm_and_node_t, node);
                return if (self.constantTruth(n.left) orelse return null) self.constantTruth(n.right) else false;
            },
            c.PM_OR_NODE => {
                const n = as(c.pm_or_node_t, node);
                return if (self.constantTruth(n.left) orelse return null) true else self.constantTruth(n.right);
            },
            else => self.constantValueTruth(node),
        };
    }

    /// The same for a predicate that is compiled as a value, as in parentheses. CRuby tests
    /// `(nil)` when it runs, but not `(false)` or `(1)`.
    fn constantValueTruth(self: *const Condition, node: *const Node) ?bool {
        return switch (node.type) {
            c.PM_FALSE_NODE => false,
            c.PM_TRUE_NODE,
            c.PM_INTEGER_NODE,
            c.PM_FLOAT_NODE,
            c.PM_RATIONAL_NODE,
            c.PM_IMAGINARY_NODE,
            c.PM_SYMBOL_NODE,
            c.PM_SOURCE_LINE_NODE,
            c.PM_SOURCE_ENCODING_NODE,
            => true,
            c.PM_STRING_NODE => if (self.frozen_strings) true else null,
            else => self.constantValueTruth(onlyValue(node) orelse return null),
        };
    }

    /// Which way a predicate that CRuby doesn't test goes. It runs what's in an Array or a
    /// String, but doesn't make the object, which is always true.
    pub fn testedTruth(self: *const Condition, node: *const Node) ?bool {
        return self.constantTruth(node) orelse if (isDiscarded(node)) true else null;
    }

    /// Whether a predicate always goes one way, though its left side may still run.
    pub fn staticTruth(self: *const Condition, node: *const Node) ?bool {
        return self.testedTruth(node) orelse switch (node.type) {
            c.PM_AND_NODE => {
                const n = as(c.pm_and_node_t, node);
                const left = self.staticTruth(n.left);
                const right = self.staticTruth(n.right);
                return if (left == false or right == false) false else if (left == true) right else null;
            },
            c.PM_OR_NODE => {
                const n = as(c.pm_or_node_t, node);
                const left = self.staticTruth(n.left);
                const right = self.staticTruth(n.right);
                return if (left == true or right == true) true else if (left == false) right else null;
            },
            else => null,
        };
    }
};
