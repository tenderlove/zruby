//! Finds the branches `Coverage` counts: each `if`, `unless`, `while`, `until`, `case` and
//! `&.`, with the arms it can take.
//!
//! The result numbers them in the order CRuby compiles them, which isn't always the order
//! they are written in: an `ensure` comes before the code it follows, and the body of a
//! class before its superclass. This visits them in that order. Like the lines, they
//! include code that can't be reached, which our compiler skips.

const std = @import("std");
const c = @import("prism_c");
const prism = @import("prism.zig");
const condition = @import("condition.zig");
const as = condition.as;
const opt = condition.opt;
const nodesOf = condition.nodesOf;
const hasFlag = condition.hasFlag;

const Node = condition.Node;

/// Lines count from 1 and columns from 0, in bytes.
pub const Location = struct {
    first_line: i32,
    first_column: u32,
    last_line: i32,
    last_column: u32,

    pub fn of(parser: *const c.pm_parser_t, node: *const Node) Location {
        return between(parser, node.location.start, node.location.start + node.location.length);
    }

    fn between(parser: *const c.pm_parser_t, start: u32, end: u32) Location {
        const first = prism.lineColumnAt(parser, start);
        const last = prism.lineColumnAt(parser, end);
        return .{ .first_line = first.line, .first_column = first.column, .last_line = last.line, .last_column = last.column };
    }
};

/// `name` is what the result calls it, such as `then`.
pub const Arm = struct { name: []const u8, location: Location };

/// Something that branches. The compiler counts an arm by its index in `arms`.
pub const Site = struct {
    node_id: u32,
    name: []const u8,
    location: Location,
    arms: []const Arm,
};

/// Everything returned is in `arena`.
pub fn find(arena: std.mem.Allocator, parser: *const c.pm_parser_t, root: *const Node) error{OutOfMemory}![]const Site {
    var walker: Walker = .{ .arena = arena, .parser = parser, .condition = .init(parser) };
    walker.visit(root, true);
    if (walker.oom) return error.OutOfMemory;
    return walker.sites.items;
}

const Walker = struct {
    arena: std.mem.Allocator,
    parser: *const c.pm_parser_t,
    condition: condition.Condition,
    sites: std.ArrayList(Site) = .empty,
    /// Prism's visitor can't return an error.
    oom: bool = false,

    /// `used` is whether anything takes the value of `node`.
    fn visit(self: *Walker, node: *const Node, used: bool) void {
        switch (node.type) {
            c.PM_STATEMENTS_NODE => {
                const body = nodesOf(&as(c.pm_statements_node_t, node).body);
                for (body, 1..) |s, i| self.visit(s, used and i == body.len);
            },
            c.PM_PARENTHESES_NODE => self.visitOpt(as(c.pm_parentheses_node_t, node).body, used),
            c.PM_IF_NODE => {
                const n = as(c.pm_if_node_t, node);
                const statements = opt(n.statements);
                const subsequent = opt(n.subsequent);
                self.visitConditional(node, n.predicate, statements, subsequent, used, .{
                    .{ .name = "then", .location = if (statements) |s| self.locationOf(s) else self.endOf(n.predicate) },
                    .{ .name = "else", .location = if (subsequent) |s| self.bodyOf(s) else self.locationOf(node) },
                });
            },
            c.PM_UNLESS_NODE => {
                const n = as(c.pm_unless_node_t, node);
                const statements = opt(n.statements);
                const else_clause = opt(n.else_clause);
                // Unlike an `if`, one with nothing in its `else` is counted as if it had none.
                const else_body = if (else_clause) |e| opt(as(c.pm_else_node_t, e).statements) else null;
                self.visitConditional(node, n.predicate, else_clause, statements, used, .{
                    .{ .name = "else", .location = self.locationOf(else_body orelse node) },
                    .{ .name = "then", .location = self.locationOf(statements orelse node) },
                });
            },
            c.PM_ELSE_NODE => self.visitOpt(as(c.pm_else_node_t, node).statements, used),
            c.PM_WHILE_NODE => {
                const n = as(c.pm_while_node_t, node);
                self.visitLoop(node, "while", n.predicate, opt(n.statements));
            },
            c.PM_UNTIL_NODE => {
                const n = as(c.pm_until_node_t, node);
                self.visitLoop(node, "until", n.predicate, opt(n.statements));
            },
            c.PM_CASE_NODE => {
                const n = as(c.pm_case_node_t, node);
                self.addCase(node, "when", &n.conditions, opt(n.else_clause));
                for (nodesOf(&n.conditions)) |clause| {
                    const when = as(c.pm_when_node_t, clause);
                    if (n.predicate == null) self.visitOpt(when.statements, used);
                    for (nodesOf(&when.conditions)) |test_node| {
                        if (n.predicate == null) self.visitPredicate(test_node) else self.visit(test_node, true);
                    }
                    if (n.predicate != null) self.visitOpt(when.statements, used);
                }
                self.visitOpt(n.predicate, true);
                self.visitOpt(n.else_clause, used);
            },
            c.PM_CASE_MATCH_NODE => {
                const n = as(c.pm_case_match_node_t, node);
                self.addCase(node, "in", &n.conditions, opt(n.else_clause));
                self.visitOpt(n.predicate, true);
                for (nodesOf(&n.conditions)) |clause| {
                    const in = as(c.pm_in_node_t, clause);
                    self.visitOpt(in.statements, used);
                    self.visitPattern(in.pattern);
                }
                self.visitOpt(n.else_clause, used);
            },
            c.PM_CALL_NODE => {
                const n = as(c.pm_call_node_t, node);
                self.visitOpt(n.receiver, true);
                self.visitCall(n);
            },
            c.PM_SUPER_NODE => {
                const n = as(c.pm_super_node_t, node);
                self.visitArguments(opt(n.arguments), opt(n.block));
            },
            c.PM_AND_NODE => {
                const n = as(c.pm_and_node_t, node);
                self.visit(n.left, true);
                self.visit(n.right, used);
            },
            c.PM_OR_NODE => {
                const n = as(c.pm_or_node_t, node);
                self.visit(n.left, true);
                self.visit(n.right, used);
            },
            // Nothing in one whose answer is dropped runs.
            c.PM_DEFINED_NODE => if (used) self.visitDefined(as(c.pm_defined_node_t, node).value),
            // One that nothing takes isn't made, and neither are the objects in it.
            c.PM_ARRAY_NODE => self.visitChildren(node, used or hasFlag(node, c.PM_ARRAY_NODE_FLAGS_CONTAINS_SPLAT)),
            c.PM_HASH_NODE,
            c.PM_ASSOC_NODE,
            c.PM_ASSOC_SPLAT_NODE,
            c.PM_IMPLICIT_NODE,
            c.PM_RANGE_NODE,
            => self.visitChildren(node, used),
            c.PM_BEGIN_NODE => {
                const n = as(c.pm_begin_node_t, node);
                self.visitOpt(n.ensure_clause, false);
                self.visitOpt(n.rescue_clause, true);
                self.visitOpt(n.statements, used and n.else_clause == null);
                self.visitOpt(n.else_clause, used);
            },
            c.PM_ENSURE_NODE => self.visitOpt(as(c.pm_ensure_node_t, node).statements, false),
            c.PM_RESCUE_MODIFIER_NODE => {
                const n = as(c.pm_rescue_modifier_node_t, node);
                self.visit(n.rescue_expression, true);
                self.visit(n.expression, true);
            },
            c.PM_DEF_NODE => {
                const n = as(c.pm_def_node_t, node);
                self.visitOpt(n.parameters, true);
                self.visitOpt(n.body, true);
                self.visitOpt(n.receiver, true);
            },
            c.PM_CLASS_NODE => {
                const n = as(c.pm_class_node_t, node);
                self.visitOpt(n.body, true);
                self.visit(n.constant_path, true);
                self.visitOpt(n.superclass, true);
            },
            c.PM_MODULE_NODE => {
                const n = as(c.pm_module_node_t, node);
                self.visitOpt(n.body, true);
                self.visit(n.constant_path, true);
            },
            c.PM_SINGLETON_CLASS_NODE => {
                const n = as(c.pm_singleton_class_node_t, node);
                self.visitOpt(n.body, true);
                self.visit(n.expression, true);
            },
            c.PM_FOR_NODE => {
                const n = as(c.pm_for_node_t, node);
                self.visit(n.collection, true);
                self.visit(n.index, true);
                self.visitOpt(n.statements, true);
            },
            else => self.visitChildren(node, true),
        }
    }

    /// An `if` that CRuby compiles just one side of doesn't branch.
    fn visitConditional(self: *Walker, node: *const Node, predicate: *const Node, if_true: ?*const Node, if_false: ?*const Node, used: bool, arms: [2]Arm) void {
        self.visitPredicate(predicate);
        const can_be_true = self.condition.jumpsTo(predicate, true);
        const can_be_false = self.condition.jumpsTo(predicate, false);
        const name = if (node.type == c.PM_IF_NODE) "if" else "unless";
        if (can_be_true and can_be_false) self.add(node, name, self.locationOf(node), &arms);
        if (can_be_true) self.visitOpt(if_true, used);
        if (can_be_false) self.visitOpt(if_false, used);
    }

    fn visitLoop(self: *Walker, node: *const Node, name: []const u8, predicate: *const Node, statements: ?*const Node) void {
        self.add(node, name, self.locationOf(node), &.{.{ .name = "body", .location = self.locationOf(statements orelse node) }});
        self.visitOpt(statements, false);
        self.visitPredicate(predicate);
    }

    /// CRuby leaves out what's in a constant that is tested directly, such as a lambda.
    fn visitPredicate(self: *Walker, node: *const Node) void {
        switch (node.type) {
            c.PM_AND_NODE => {
                const n = as(c.pm_and_node_t, node);
                self.visitPredicate(n.left);
                self.visitPredicate(n.right);
            },
            c.PM_OR_NODE => {
                const n = as(c.pm_or_node_t, node);
                self.visitPredicate(n.left);
                self.visitPredicate(n.right);
            },
            else => if (self.condition.constantTruth(node) == null) self.visit(node, !condition.isDiscarded(node)),
        }
    }

    /// The guard of a pattern is an `if` or `unless` that doesn't branch.
    fn visitPattern(self: *Walker, node: *const Node) void {
        switch (node.type) {
            c.PM_IF_NODE => {
                const n = as(c.pm_if_node_t, node);
                self.visitOpt(n.statements, true);
                self.visit(n.predicate, true);
            },
            c.PM_UNLESS_NODE => {
                const n = as(c.pm_unless_node_t, node);
                self.visitOpt(n.statements, true);
                self.visit(n.predicate, true);
            },
            else => self.visit(node, true),
        }
    }

    /// Everything about a call but its receiver.
    fn visitCall(self: *Walker, call: *const c.pm_call_node_t) void {
        if (hasFlag(&call.base, c.PM_CALL_NODE_FLAGS_SAFE_NAVIGATION)) {
            const location = self.locationOfCall(call);
            self.add(&call.base, "&.", location, &.{
                .{ .name = "then", .location = location },
                .{ .name = "else", .location = location },
            });
        }
        self.visitArguments(opt(call.arguments), opt(call.block));
    }

    /// `&block` comes before the other arguments, and a block that is written out after them.
    fn visitArguments(self: *Walker, arguments: ?*const Node, block: ?*const Node) void {
        const block_first = if (block) |b| b.type == c.PM_BLOCK_ARGUMENT_NODE else false;
        if (block_first) self.visitOpt(block, true);
        self.visitOpt(arguments, true);
        if (!block_first) self.visitOpt(block, true);
    }

    /// `defined?` runs the receivers of what it is given, after checking that they are
    /// defined, and nothing else.
    fn visitDefined(self: *Walker, node: *const Node) void {
        switch (node.type) {
            c.PM_CALL_NODE => {
                const n = as(c.pm_call_node_t, node);
                if (hasLiteralBlock(n)) return;
                if (opt(n.arguments)) |arguments| self.visitDefined(arguments);
                const receiver = opt(n.receiver) orelse return;
                self.visitDefined(receiver);
                if (receiver.type == c.PM_CALL_NODE and !hasLiteralBlock(as(c.pm_call_node_t, receiver))) {
                    // Checking it has run its own receiver.
                    self.visitCall(as(c.pm_call_node_t, receiver));
                } else self.visit(receiver, true);
            },
            c.PM_CONSTANT_PATH_NODE => {
                const parent = opt(as(c.pm_constant_path_node_t, node).parent) orelse return;
                self.visitDefined(parent);
                self.visit(parent, true);
            },
            c.PM_PARENTHESES_NODE, c.PM_BEGIN_NODE => {
                const body = condition.onlyBody(node) orelse return;
                if (body.type != c.PM_STATEMENTS_NODE) return;
                const statements = nodesOf(&as(c.pm_statements_node_t, body).body);
                if (statements.len == 1) self.visitDefined(statements[0]);
            },
            c.PM_ARGUMENTS_NODE,
            c.PM_ARRAY_NODE,
            c.PM_HASH_NODE,
            c.PM_KEYWORD_HASH_NODE,
            c.PM_ASSOC_NODE,
            c.PM_ASSOC_SPLAT_NODE,
            c.PM_IMPLICIT_NODE,
            c.PM_SPLAT_NODE,
            => self.eachChild(node, visitDefined),
            else => {},
        }
    }

    fn hasLiteralBlock(call: *const c.pm_call_node_t) bool {
        const block = opt(call.block) orelse return false;
        return block.type == c.PM_BLOCK_NODE;
    }

    fn visitOpt(self: *Walker, ptr: anytype, used: bool) void {
        if (opt(ptr)) |node| self.visit(node, used);
    }

    fn visitChildren(self: *Walker, node: *const Node, used: bool) void {
        self.eachChild(node, if (used) visitUsed else visitUnused);
    }

    fn visitUsed(self: *Walker, node: *const Node) void {
        self.visit(node, true);
    }

    fn visitUnused(self: *Walker, node: *const Node) void {
        self.visit(node, false);
    }

    fn eachChild(self: *Walker, node: *const Node, visitor: *const fn (*Walker, *const Node) void) void {
        const Frame = struct {
            walker: *Walker,
            visitor: *const fn (*Walker, *const Node) void,

            fn child(n: [*c]const Node, data: ?*anyopaque) callconv(.c) c_uint {
                const frame: *const @This() = @ptrCast(@alignCast(data.?));
                frame.visitor(frame.walker, n);
                return 0;
            }
        };
        var frame: Frame = .{ .walker = self, .visitor = visitor };
        _ = c.pm_visit_child_nodes(node, Frame.child, &frame);
    }

    /// `arm_name` is `when` or `in`. A `case` can always take none of them.
    fn addCase(self: *Walker, node: *const Node, arm_name: []const u8, conditions: *const c.pm_node_list_t, else_clause: ?*const Node) void {
        const clauses = nodesOf(conditions);
        const arms = self.arena.alloc(Arm, clauses.len + 1) catch {
            self.oom = true;
            return;
        };
        for (clauses, arms[0..clauses.len]) |clause, *arm| {
            const statements = switch (clause.type) {
                c.PM_WHEN_NODE => opt(as(c.pm_when_node_t, clause).statements),
                else => opt(as(c.pm_in_node_t, clause).statements),
            };
            arm.* = .{ .name = arm_name, .location = self.locationOf(statements orelse clause) };
        }
        arms[clauses.len] = .{ .name = "else", .location = if (else_clause) |e| self.bodyOf(e) else self.locationOf(node) };
        self.append(.{ .node_id = node.node_id, .name = "case", .location = self.locationOf(node), .arms = arms });
    }

    fn add(self: *Walker, node: *const Node, name: []const u8, location: Location, arms: []const Arm) void {
        const owned = self.arena.dupe(Arm, arms) catch {
            self.oom = true;
            return;
        };
        self.append(.{ .node_id = node.node_id, .name = name, .location = location, .arms = owned });
    }

    fn append(self: *Walker, site: Site) void {
        self.sites.append(self.arena, site) catch {
            self.oom = true;
        };
    }

    /// What's in an `else`, if anything is, or an `elsif`.
    fn bodyOf(self: *const Walker, node: *const Node) Location {
        if (node.type == c.PM_ELSE_NODE) if (opt(as(c.pm_else_node_t, node).statements)) |s| return self.locationOf(s);
        return self.locationOf(node);
    }

    fn locationOf(self: *const Walker, node: *const Node) Location {
        return self.between(node.location.start, node.location.start + node.location.length);
    }

    fn endOf(self: *const Walker, node: *const Node) Location {
        const end = node.location.start + node.location.length;
        return self.between(end, end);
    }

    /// A call up to its block.
    fn locationOfCall(self: *const Walker, call: *const c.pm_call_node_t) Location {
        var end = @max(
            call.message_loc.start + call.message_loc.length,
            call.closing_loc.start + call.closing_loc.length,
        );
        if (opt(call.arguments)) |a| end = @max(end, a.location.start + a.location.length);
        return self.between(call.base.location.start, end);
    }

    fn between(self: *const Walker, start: u32, end: u32) Location {
        return .between(self.parser, start, end);
    }
};
