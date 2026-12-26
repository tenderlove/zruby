//! Decides which lines `Coverage` counts, and which statement counts each one.
//!
//! Prism flags the statements that start a line. CRuby attaches the flag to the first
//! instruction it emits for the statement, and counts the line that instruction is on, so:
//!
//!   x =
//!     foo   # counts this line, where the first value is made
//!
//! Two statements that share a first instruction, such as a `begin` and the first
//! statement in it, count once. A statement that is only a value nobody uses, such as a
//! bare `x`, emits nothing and isn't counted.
//!
//! This walks the whole tree rather than being part of the compiler, which skips code that
//! can't be reached. CRuby reports those lines as never run.

const std = @import("std");
const c = @import("prism_c");
const prism = @import("prism.zig");

const condition = @import("condition.zig");
const as = condition.as;
const opt = condition.opt;
const nodesOf = condition.nodesOf;
const hasFlag = condition.hasFlag;
const isPure = condition.isPure;
const onlyValue = condition.onlyValue;

const Node = condition.Node;

pub const Lines = struct {
    /// The line each counting statement counts, by Prism `node_id`.
    by_node: std.array_hash_map.Auto(u32, i32) = .empty,

    pub fn deinit(self: *Lines, mem: std.mem.Allocator) void {
        self.by_node.deinit(mem);
    }
};

pub fn find(mem: std.mem.Allocator, parser: *const c.pm_parser_t, root: *const Node) error{OutOfMemory}!Lines {
    var walker: Walker = .{ .mem = mem, .parser = parser, .condition = .init(parser) };
    defer walker.owners.deinit(mem);
    errdefer walker.lines.deinit(mem);
    var last_line: i32 = 0;
    walker.visit(root, false, &last_line);
    if (walker.oom) return error.OutOfMemory;
    return walker.lines;
}

/// `x = x`, which CRuby leaves out.
fn isSelfAssignment(node: *const Node) bool {
    if (node.type != c.PM_LOCAL_VARIABLE_WRITE_NODE) return false;
    const write = as(c.pm_local_variable_write_node_t, node);
    const value: *const Node = write.value;
    if (value.type != c.PM_LOCAL_VARIABLE_READ_NODE) return false;
    const read = as(c.pm_local_variable_read_node_t, value);
    return read.name == write.name and read.depth == write.depth;
}

fn isNilValue(node: *const Node) bool {
    return node.type == c.PM_NIL_NODE or isNilValue(onlyValue(node) orelse return false);
}

const Walker = struct {
    mem: std.mem.Allocator,
    parser: *const c.pm_parser_t,
    lines: Lines = .{},
    /// Which statement counts, by the node its first instruction comes from.
    owners: std.AutoHashMapUnmanaged(*const Node, u32) = .empty,
    /// Prism's visitor can't return an error.
    oom: bool = false,
    /// Whether this is in a condition that CRuby removes, which counts no lines but those of
    /// the blocks and lambdas in it.
    never_runs: bool = false,
    condition: condition.Condition,

    fn lineOf(self: *Walker, node: *const Node) i32 {
        return prism.lineAt(self.parser, node.location.start);
    }

    /// `last_line` is the line last counted in the enclosing method, block or class body,
    /// which counts a line once however many statements start on it.
    fn visit(self: *Walker, node: *const Node, unused: bool, last_line: *i32) void {
        if (hasFlag(node, c.PM_NODE_FLAG_NEWLINE)) self.count(node, unused, last_line);

        switch (node.type) {
            c.PM_STATEMENTS_NODE => {
                const body = nodesOf(&as(c.pm_statements_node_t, node).body);
                for (body, 1..) |s, i| self.visit(s, unused or i < body.len, last_line);
            },
            c.PM_PARENTHESES_NODE => self.visitOpt(as(c.pm_parentheses_node_t, node).body, unused, last_line),
            c.PM_BEGIN_NODE => {
                const n = as(c.pm_begin_node_t, node);
                self.visitOpt(n.statements, unused or n.else_clause != null, last_line);
                self.visitOpt(n.rescue_clause, unused, last_line);
                self.visitOpt(n.else_clause, unused, last_line);
                self.visitOpt(n.ensure_clause, true, last_line);
            },
            c.PM_RESCUE_NODE => {
                const n = as(c.pm_rescue_node_t, node);
                var own: i32 = 0;
                for (nodesOf(&n.exceptions)) |e| self.visit(e, false, &own);
                self.visitOpt(n.reference, false, &own);
                self.visitOpt(n.statements, false, &own);
                self.visitOpt(n.subsequent, false, last_line);
            },
            c.PM_ENSURE_NODE => {
                var own: i32 = 0;
                self.visitOpt(as(c.pm_ensure_node_t, node).statements, true, &own);
            },
            c.PM_IF_NODE => {
                const n = as(c.pm_if_node_t, node);
                self.visitPredicate(n.predicate, null, last_line);
                self.visitBranches(node, n.predicate, opt(n.statements), opt(n.subsequent), unused, last_line);
            },
            c.PM_UNLESS_NODE => {
                const n = as(c.pm_unless_node_t, node);
                self.visitPredicate(n.predicate, null, last_line);
                self.visitBranches(node, n.predicate, opt(n.else_clause), opt(n.statements), unused, last_line);
            },
            c.PM_ELSE_NODE => self.visitOpt(as(c.pm_else_node_t, node).statements, unused, last_line),
            c.PM_WHILE_NODE => {
                const n = as(c.pm_while_node_t, node);
                self.visitOpt(n.statements, true, last_line);
                self.visitPredicate(n.predicate, false, last_line);
            },
            c.PM_UNTIL_NODE => {
                const n = as(c.pm_until_node_t, node);
                self.visitOpt(n.statements, true, last_line);
                self.visitPredicate(n.predicate, true, last_line);
            },
            c.PM_CASE_NODE => {
                const n = as(c.pm_case_node_t, node);
                self.visitOpt(n.predicate, false, last_line);
                for (nodesOf(&n.conditions)) |w| self.visit(w, unused, last_line);
                self.visitOpt(n.else_clause, unused, last_line);
            },
            c.PM_WHEN_NODE => {
                const n = as(c.pm_when_node_t, node);
                for (nodesOf(&n.conditions)) |cond| self.visit(cond, false, last_line);
                self.visitOpt(n.statements, unused, last_line);
            },
            c.PM_CASE_MATCH_NODE => {
                const n = as(c.pm_case_match_node_t, node);
                self.visitOpt(n.predicate, false, last_line);
                for (nodesOf(&n.conditions)) |w| self.visit(w, unused, last_line);
                self.visitOpt(n.else_clause, unused, last_line);
            },
            c.PM_IN_NODE => {
                const n = as(c.pm_in_node_t, node);
                self.visitPattern(n.pattern, last_line);
                self.visitOpt(n.statements, unused, last_line);
            },
            // Each has instructions of its own, so it counts from the start.
            c.PM_DEF_NODE,
            c.PM_CLASS_NODE,
            c.PM_MODULE_NODE,
            c.PM_SINGLETON_CLASS_NODE,
            c.PM_BLOCK_NODE,
            c.PM_LAMBDA_NODE,
            c.PM_POST_EXECUTION_NODE,
            => {
                const never_runs = self.never_runs;
                defer self.never_runs = never_runs;
                self.never_runs = false;
                var own: i32 = 0;
                self.visitChildren(node, &own);
            },
            c.PM_INTERPOLATED_REGULAR_EXPRESSION_NODE => {
                var own: i32 = 0;
                self.visitChildren(node, if (hasFlag(node, c.PM_REGULAR_EXPRESSION_FLAGS_ONCE)) &own else last_line);
            },
            c.PM_FOR_NODE => {
                const n = as(c.pm_for_node_t, node);
                self.visit(n.collection, false, last_line);
                var own: i32 = 0;
                self.visit(n.index, false, &own);
                self.visitOpt(n.statements, false, &own);
            },
            else => self.visitChildren(node, last_line),
        }
    }

    /// What can run so far in the predicate of a loop.
    const Loop = struct {
        has_code: bool = false,
        has_exit: bool = false,
        is_skipped: bool = false,
    };

    /// Whether each outcome of a condition leaves the loop.
    const Exits = struct { if_true: bool, if_false: bool };

    /// `exit` is the value that ends a loop, or null for an `if` or `unless`.
    fn visitPredicate(self: *Walker, node: *const Node, exit: ?bool, last_line: *i32) void {
        if (hasFlag(node, c.PM_NODE_FLAG_NEWLINE) and self.condition.constantTruth(node) == null)
            self.countFirst(node, self.firstOfPredicate(node, node), last_line);
        var loop: Loop = .{};
        self.visitCondition(
            node,
            if (exit == null) null else &loop,
            .{ .if_true = exit == true, .if_false = exit == false },
            last_line,
        );
    }

    /// CRuby leaves out what's in a lambda that is tested directly, but not in one that is
    /// in parentheses or a condition that never runs.
    ///
    /// It removes the right side of a condition that the left side always ends. In a loop,
    /// it can only tell where to stop if code before that can already leave the loop.
    fn visitCondition(self: *Walker, node: *const Node, loop: ?*Loop, exits: Exits, last_line: *i32) void {
        const left: *const Node, const right: *const Node, const ends = switch (node.type) {
            c.PM_AND_NODE => .{ as(c.pm_and_node_t, node).left, as(c.pm_and_node_t, node).right, false },
            c.PM_OR_NODE => .{ as(c.pm_or_node_t, node).left, as(c.pm_or_node_t, node).right, true },
            else => {
                const has_code = self.condition.constantTruth(node) == null;
                const truth = self.condition.testedTruth(node);
                if (has_code) self.visit(node, false, last_line);
                if (loop) |l| if (!l.is_skipped) {
                    if (has_code) l.has_code = true;
                    if ((truth != false and exits.if_true) or (truth != true and exits.if_false)) l.has_exit = true;
                };
                return;
            },
        };
        self.visitCondition(left, loop, .{
            .if_true = ends and exits.if_true,
            .if_false = !ends and exits.if_false,
        }, last_line);
        const never_runs = self.never_runs;
        defer self.never_runs = never_runs;
        const is_skipped = if (loop) |l| l.is_skipped else false;
        defer if (loop) |l| {
            l.is_skipped = is_skipped;
        };
        if (self.condition.staticTruth(left) == ends) {
            if (loop) |l| l.is_skipped = true;
            if (if (loop) |l| l.has_code and l.has_exit else true) self.never_runs = true;
        }
        self.visitCondition(right, loop, exits, last_line);
    }

    /// CRuby compiles a branch if anything in the predicate jumps to it, even something that
    /// it then removes along with the branch. The one for a true predicate comes first.
    fn visitBranches(self: *Walker, node: *const Node, predicate: *const Node, if_true: ?*const Node, if_false: ?*const Node, unused: bool, last_line: *i32) void {
        for ([_]?*const Node{ if_true, if_false }, [_]bool{ true, false }) |branch, truth| {
            if (!self.condition.jumpsTo(predicate, truth)) continue;
            const never_runs = self.never_runs;
            defer self.never_runs = never_runs;
            if (self.condition.staticTruth(predicate) == !truth) self.never_runs = true;
            if (branch) |b| {
                self.visit(b, unused, last_line);
            } else if (self.condition.constantTruth(predicate) == truth) self.moveMissingValue(node, last_line.*);
        }
    }

    /// CRuby makes the nil for a missing branch on the line that it compiled last.
    fn moveMissingValue(self: *Walker, node: *const Node, line: i32) void {
        const owner = self.owners.get(node) orelse return;
        if (self.lines.by_node.getPtr(owner)) |counted| counted.* = line;
    }

    /// Only the values in a pattern are evaluated, so a guard counts through one or not
    /// at all.
    fn visitPattern(self: *Walker, node: *const Node, last_line: *i32) void {
        const pattern, const guard: *const Node = switch (node.type) {
            c.PM_IF_NODE => .{ as(c.pm_if_node_t, node).statements, as(c.pm_if_node_t, node).predicate },
            c.PM_UNLESS_NODE => .{ as(c.pm_unless_node_t, node).statements, as(c.pm_unless_node_t, node).predicate },
            c.PM_ARRAY_PATTERN_NODE,
            c.PM_FIND_PATTERN_NODE,
            c.PM_HASH_PATTERN_NODE,
            c.PM_CAPTURE_PATTERN_NODE,
            c.PM_ALTERNATION_PATTERN_NODE,
            c.PM_LOCAL_VARIABLE_TARGET_NODE,
            c.PM_PARENTHESES_NODE,
            => return self.visitChildren(node, last_line),
            else => return self.visit(node, false, last_line),
        };
        for (nodesOf(&pattern.*.body)) |p| self.visitPattern(p, last_line);
        self.visit(guard, false, last_line);
    }

    fn visitOpt(self: *Walker, ptr: anytype, unused: bool, last_line: *i32) void {
        if (opt(ptr)) |node| self.visit(node, unused, last_line);
    }

    fn visitChildren(self: *Walker, node: *const Node, last_line: *i32) void {
        const Frame = struct {
            walker: *Walker,
            last_line: *i32,

            fn child(n: [*c]const Node, data: ?*anyopaque) callconv(.c) c_uint {
                const frame: *@This() = @ptrCast(@alignCast(data.?));
                frame.walker.visit(n, false, frame.last_line);
                return 0;
            }
        };
        var frame: Frame = .{ .walker = self, .last_line = last_line };
        _ = c.pm_visit_child_nodes(node, Frame.child, &frame);
    }

    fn count(self: *Walker, node: *const Node, unused: bool, last_line: *i32) void {
        // Its body runs first, elsewhere, and doesn't count the line again.
        if (node.type == c.PM_PRE_EXECUTION_NODE) {
            last_line.* = self.lineOf(node);
            return;
        }
        self.countFirst(node, self.firstEvaluated(node, unused) orelse return, last_line);
    }

    fn countFirst(self: *Walker, node: *const Node, first: *const Node, last_line: *i32) void {
        const line = self.lineOf(node);
        if (last_line.* == line) return;
        last_line.* = line;
        if (self.never_runs) return;
        self.countFrom(node, first) catch {
            self.oom = true;
        };
    }

    /// The innermost of the statements that start with `first` counts, as a loop can run
    /// it more often than the ones around it.
    fn countFrom(self: *Walker, node: *const Node, first: *const Node) !void {
        const owner = try self.owners.getOrPut(self.mem, first);
        if (owner.found_existing) _ = self.lines.by_node.swapRemove(owner.value_ptr.*);
        owner.value_ptr.* = node.node_id;
        try self.lines.by_node.put(self.mem, node.node_id, self.lineOf(first));
    }

    fn firstOf(self: *const Walker, node: ?*const Node, otherwise: *const Node) *const Node {
        return if (node) |n| self.firstEvaluated(n, false) orelse otherwise else otherwise;
    }

    /// In a predicate, CRuby makes nothing for the constant that starts `1 && x` or `(nil) || x`.
    fn firstOfPredicate(self: *const Walker, node: *const Node, otherwise: *const Node) *const Node {
        const left: *const Node, const right: *const Node, const skipped = switch (node.type) {
            c.PM_AND_NODE => .{ as(c.pm_and_node_t, node).left, as(c.pm_and_node_t, node).right, true },
            c.PM_OR_NODE => .{ as(c.pm_or_node_t, node).left, as(c.pm_or_node_t, node).right, false },
            else => return self.firstEvaluated(node, condition.isDiscarded(node)) orelse otherwise,
        };
        const is_skipped = self.condition.constantTruth(left) == skipped or (!skipped and isNilValue(left));
        return self.firstOfPredicate(if (is_skipped) right else left, otherwise);
    }

    fn firstOfList(self: *const Walker, list: *const c.pm_node_list_t, otherwise: *const Node) *const Node {
        const nodes = nodesOf(list);
        return if (nodes.len == 0) otherwise else self.firstOf(nodes[0], otherwise);
    }

    fn firstArgument(self: *const Walker, arguments: ?*const Node, otherwise: *const Node) *const Node {
        const args = arguments orelse return otherwise;
        return self.firstOfList(&as(c.pm_arguments_node_t, args).arguments, otherwise);
    }

    /// The node CRuby's first instruction for `node` comes from, or null if there is none.
    fn firstEvaluated(self: *const Walker, node: *const Node, unused: bool) ?*const Node {
        if (unused and (isPure(node) or isSelfAssignment(node))) return null;
        switch (node.type) {
            c.PM_STATEMENTS_NODE => {
                const body = nodesOf(&as(c.pm_statements_node_t, node).body);
                for (body, 1..) |s, i| {
                    if (self.firstEvaluated(s, unused or i < body.len)) |first| return first;
                }
                return null;
            },
            c.PM_PARENTHESES_NODE => {
                const body = opt(as(c.pm_parentheses_node_t, node).body) orelse return node;
                return self.firstEvaluated(body, unused);
            },
            c.PM_EMBEDDED_STATEMENTS_NODE => return self.firstOf(opt(as(c.pm_embedded_statements_node_t, node).statements), node),
            c.PM_BEGIN_NODE => {
                const begin = as(c.pm_begin_node_t, node);
                if (opt(begin.statements)) |s| if (self.firstEvaluated(s, unused or begin.else_clause != null)) |first| return first;
                return opt(begin.rescue_clause) orelse node;
            },
            c.PM_IF_NODE => {
                const n = as(c.pm_if_node_t, node);
                const truth = self.condition.constantTruth(n.predicate) orelse return self.firstOfPredicate(n.predicate, node);
                const branch = if (truth) opt(n.statements) else opt(n.subsequent);
                return self.firstEvaluated(branch orelse return if (unused) null else node, unused);
            },
            c.PM_UNLESS_NODE => {
                const n = as(c.pm_unless_node_t, node);
                const truth = self.condition.constantTruth(n.predicate) orelse return self.firstOfPredicate(n.predicate, node);
                const branch = if (truth) opt(n.else_clause) else opt(n.statements);
                return self.firstEvaluated(branch orelse return if (unused) null else node, unused);
            },
            c.PM_ELSE_NODE => return self.firstEvaluated(opt(as(c.pm_else_node_t, node).statements) orelse return if (unused) null else node, unused),
            c.PM_FOR_NODE => return self.firstOf(as(c.pm_for_node_t, node).collection, node),
            c.PM_CASE_NODE => {
                const n = as(c.pm_case_node_t, node);
                if (opt(n.predicate)) |predicate| return self.firstOf(predicate, node);
                const whens = nodesOf(&n.conditions);
                return if (whens.len == 0) node else self.firstOfList(&as(c.pm_when_node_t, whens[0]).conditions, node);
            },
            c.PM_AND_NODE => return self.firstOf(as(c.pm_and_node_t, node).left, node),
            c.PM_OR_NODE => {
                const n = as(c.pm_or_node_t, node);
                return self.firstOf(if (self.condition.constantTruth(n.left) == false) n.right else n.left, node);
            },
            c.PM_RESCUE_MODIFIER_NODE => return self.firstOf(as(c.pm_rescue_modifier_node_t, node).expression, node),
            c.PM_SPLAT_NODE => return self.firstOf(opt(as(c.pm_splat_node_t, node).expression), node),
            c.PM_IMPLICIT_NODE => return self.firstOf(as(c.pm_implicit_node_t, node).value, node),
            c.PM_SHAREABLE_CONSTANT_NODE => return self.firstOf(as(c.pm_shareable_constant_node_t, node).write, node),
            c.PM_SINGLETON_CLASS_NODE => return self.firstOf(as(c.pm_singleton_class_node_t, node).expression, node),

            c.PM_LOCAL_VARIABLE_WRITE_NODE => return self.firstOf(as(c.pm_local_variable_write_node_t, node).value, node),
            c.PM_INSTANCE_VARIABLE_WRITE_NODE => return self.firstOf(as(c.pm_instance_variable_write_node_t, node).value, node),
            c.PM_CLASS_VARIABLE_WRITE_NODE => return self.firstOf(as(c.pm_class_variable_write_node_t, node).value, node),
            c.PM_GLOBAL_VARIABLE_WRITE_NODE => return self.firstOf(as(c.pm_global_variable_write_node_t, node).value, node),
            c.PM_CONSTANT_WRITE_NODE => return self.firstOf(as(c.pm_constant_write_node_t, node).value, node),
            c.PM_CONSTANT_PATH_WRITE_NODE => return self.constantParent(as(c.pm_constant_path_write_node_t, node).target, node),
            c.PM_CONSTANT_PATH_OR_WRITE_NODE => return self.constantParent(as(c.pm_constant_path_or_write_node_t, node).target, node),
            c.PM_CONSTANT_PATH_AND_WRITE_NODE => return self.constantParent(as(c.pm_constant_path_and_write_node_t, node).target, node),
            c.PM_CONSTANT_PATH_OPERATOR_WRITE_NODE => return self.constantParent(as(c.pm_constant_path_operator_write_node_t, node).target, node),
            c.PM_MULTI_WRITE_NODE => {
                const n = as(c.pm_multi_write_node_t, node);
                for (nodesOf(&n.lefts)) |target| if (self.targetReceiver(target)) |receiver| return self.firstOf(receiver, node);
                if (opt(n.rest)) |rest| if (self.targetReceiver(rest)) |receiver| return self.firstOf(receiver, node);
                for (nodesOf(&n.rights)) |target| if (self.targetReceiver(target)) |receiver| return self.firstOf(receiver, node);
                return self.firstOf(n.value, node);
            },

            c.PM_CALL_NODE => {
                const receiver = opt(as(c.pm_call_node_t, node).receiver) orelse return node;
                // `[1, 2].include?(x)` makes no Array.
                if (receiver.type == c.PM_ARRAY_NODE and self.isConstant(receiver)) {
                    if (self.includeArgument(as(c.pm_call_node_t, node))) |argument| return self.firstOf(argument, node);
                }
                return self.firstOf(receiver, node);
            },
            c.PM_MATCH_WRITE_NODE => return self.firstOf(opt(as(c.pm_match_write_node_t, node).call), node),
            c.PM_CALL_OR_WRITE_NODE => return self.firstOf(opt(as(c.pm_call_or_write_node_t, node).receiver), node),
            c.PM_CALL_AND_WRITE_NODE => return self.firstOf(opt(as(c.pm_call_and_write_node_t, node).receiver), node),
            c.PM_CALL_OPERATOR_WRITE_NODE => return self.firstOf(opt(as(c.pm_call_operator_write_node_t, node).receiver), node),
            c.PM_INDEX_OR_WRITE_NODE => return self.firstOf(opt(as(c.pm_index_or_write_node_t, node).receiver), node),
            c.PM_INDEX_AND_WRITE_NODE => return self.firstOf(opt(as(c.pm_index_and_write_node_t, node).receiver), node),
            c.PM_INDEX_OPERATOR_WRITE_NODE => return self.firstOf(opt(as(c.pm_index_operator_write_node_t, node).receiver), node),
            c.PM_CONSTANT_PATH_NODE => return self.firstOf(opt(as(c.pm_constant_path_node_t, node).parent), node),
            c.PM_YIELD_NODE => return self.firstArgument(opt(as(c.pm_yield_node_t, node).arguments), node),
            c.PM_RETURN_NODE => return self.firstArgument(opt(as(c.pm_return_node_t, node).arguments), node),
            c.PM_BREAK_NODE => return self.firstArgument(opt(as(c.pm_break_node_t, node).arguments), node),
            c.PM_NEXT_NODE => return self.firstArgument(opt(as(c.pm_next_node_t, node).arguments), node),

            c.PM_ARRAY_NODE => {
                if (self.isConstant(node)) return node;
                const elements = nodesOf(&as(c.pm_array_node_t, node).elements);
                // Unused, it isn't built, and only its elements run.
                if (unused and !hasFlag(node, c.PM_ARRAY_NODE_FLAGS_CONTAINS_SPLAT)) {
                    for (elements) |e| if (self.firstEvaluated(e, true)) |first| return first;
                    return null;
                }
                return if (elements.len == 0) node else self.firstOf(elements[0], node);
            },
            c.PM_HASH_NODE => return self.firstOfPairs(&as(c.pm_hash_node_t, node).elements, node),
            c.PM_KEYWORD_HASH_NODE => return self.firstOfPairs(&as(c.pm_keyword_hash_node_t, node).elements, node),
            c.PM_RANGE_NODE => return if (self.isConstant(node)) node else self.firstOf(opt(as(c.pm_range_node_t, node).left), node),
            c.PM_INTERPOLATED_STRING_NODE => return self.firstOfParts(node),
            c.PM_INTERPOLATED_SYMBOL_NODE => {
                const parts = nodesOf(&as(c.pm_interpolated_symbol_node_t, node).parts);
                // `:"#{x}"` is made straight from `x`.
                return if (parts.len == 1) self.firstOf(parts[0], node) else node;
            },
            c.PM_INTERPOLATED_REGULAR_EXPRESSION_NODE => {
                if (hasFlag(node, c.PM_REGULAR_EXPRESSION_FLAGS_ONCE)) return node;
                const parts = nodesOf(&as(c.pm_interpolated_regular_expression_node_t, node).parts);
                if (parts.len == 0 or parts[0].type == c.PM_STRING_NODE) return node;
                return if (parts.len == 1) parts[0] else self.firstOf(parts[0], node);
            },
            else => return node,
        }
    }

    /// A leading run of constant pairs is made in one go, on the line the Hash starts.
    fn firstOfPairs(self: *const Walker, pairs: *const c.pm_node_list_t, node: *const Node) *const Node {
        const elements = nodesOf(pairs);
        if (elements.len == 0 or elements[0].type != c.PM_ASSOC_NODE or self.isConstant(elements[0])) return node;
        return self.firstOf(as(c.pm_assoc_node_t, elements[0]).key, node);
    }

    /// Text at the start of a string is on the line the string starts, even in a heredoc,
    /// where it is written below that.
    fn firstOfParts(self: *const Walker, node: *const Node) *const Node {
        if (self.isConstant(node)) return node;
        var string = node;
        while (true) {
            const parts = nodesOf(&as(c.pm_interpolated_string_node_t, string).parts);
            if (parts.len == 0 or parts[0].type == c.PM_STRING_NODE) return node;
            if (parts[0].type != c.PM_INTERPOLATED_STRING_NODE) return parts[0];
            string = parts[0];
        }
    }

    fn includeArgument(self: *const Walker, call: *const c.pm_call_node_t) ?*const Node {
        if (!std.mem.eql(u8, prism.constant(self.parser, call.name), "include?") or call.block != null) return null;
        const arguments = nodesOf(&as(c.pm_arguments_node_t, opt(call.arguments) orelse return null).arguments);
        if (arguments.len != 1) return null;
        return switch (arguments[0].type) {
            c.PM_SPLAT_NODE, c.PM_KEYWORD_HASH_NODE => null,
            else => arguments[0],
        };
    }

    /// Whether CRuby makes `node` when it compiles, not when it runs.
    fn isConstant(self: *const Walker, node: *const Node) bool {
        if (!hasFlag(node, c.PM_NODE_FLAG_STATIC_LITERAL)) return false;
        if (self.condition.frozen_strings) return true;
        return switch (node.type) {
            c.PM_STRING_NODE, c.PM_INTERPOLATED_STRING_NODE => false,
            c.PM_ARRAY_NODE => self.allConstant(&as(c.pm_array_node_t, node).elements),
            c.PM_HASH_NODE => self.allConstant(&as(c.pm_hash_node_t, node).elements),
            // A String key is always frozen.
            c.PM_ASSOC_NODE => (as(c.pm_assoc_node_t, node).key.*.type == c.PM_STRING_NODE or self.isConstant(as(c.pm_assoc_node_t, node).key)) and
                self.isConstant(as(c.pm_assoc_node_t, node).value),
            else => true,
        };
    }

    fn allConstant(self: *const Walker, nodes: *const c.pm_node_list_t) bool {
        for (nodesOf(nodes)) |node| if (!self.isConstant(node)) return false;
        return true;
    }

    fn constantParent(self: *const Walker, target: *const c.pm_constant_path_node_t, node: *const Node) *const Node {
        return self.firstOf(opt(target.parent), node);
    }

    /// What a target in a multiple assignment evaluates before the values.
    fn targetReceiver(self: *const Walker, target: *const Node) ?*const Node {
        return switch (target.type) {
            c.PM_CALL_TARGET_NODE => as(c.pm_call_target_node_t, target).receiver,
            c.PM_INDEX_TARGET_NODE => as(c.pm_index_target_node_t, target).receiver,
            c.PM_CONSTANT_PATH_TARGET_NODE => opt(as(c.pm_constant_path_target_node_t, target).parent),
            c.PM_SPLAT_NODE => self.targetReceiver(opt(as(c.pm_splat_node_t, target).expression) orelse return null),
            else => null,
        };
    }
};
