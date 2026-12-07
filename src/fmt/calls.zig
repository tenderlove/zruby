//! Style rules about calls: the same call spelled the way Standard wants.
//! Rewrites that change the tree set `Tree.rebuild`.

const std = @import("std");
const c = @import("prism_c");
const tree = @import("tree.zig");
const Rules = @import("rules.zig").Rules;
const Token = tree.Token;
const Tree = tree.Tree;
const Node = tree.Node;

fn as(comptime T: type, node: *const Node) *const T {
    return @ptrCast(@alignCast(node.pm.?));
}

pub fn visit(t: *Tree, rules: Rules, node: *Node) !void {
    if (node.kind == c.PM_SUPER_NODE) {
        if (rules.super_arguments and try superArguments(t, node)) return;
        // `--tlo` takes a statement's parentheses away.
        if (rules.super_parens and !(rules.tlo_parens and @import("style.zig").isStatement(node))) try superParens(t, node);
        return;
    }
    if (node.kind != c.PM_CALL_NODE) return;
    if (rules.empty_literal) try emptyLiteral(t, node);
    if (rules.small_calls) {
        stderrPuts(t, node);
        classCheck(t, node);
        try redundantException(t, node);
        try arrayJoin(t, node);
        try bigDecimal(t, node);
        timeNow(t, node);
        try evalLocation(t, node);
        try compareWithBlock(t, node);
        try stringReplacement(t, node);
        try fileReadWrite(t, node);
        literalSize(t, node);
    }
    if (rules.small_rewrites) {
        try ambiguousRegexp(t, node);
        try nilComparison(t, node);
        groupedExpression(t, node);
        try memberExistence(t, node);
        fileExtension(t, node);
        try randomOffset(t, node);
        attr(t, node);
        try notKeyword(t, node);
        redundantWithIndex(t, node);
        redundantConversion(t, node);
        try dirEmpty(t, node);
        try unpackFirst(t, node);
        try nonNilCheck(t, node);
        try callerRange(t, node);
        try dirConstant(t, node);
        redundantFreeze(t, node);
        printCoercion(t, node);
        try bindCall(t, node);
        try monotonicTime(t, node);
        reverseEach(t, node);
        try reverseFirst(t, node);
        try nestedDirname(t, node);
        try flatMap(t, node);
        try defaultParser(t, node);
        try stringNew(t, node);
        try openssl(t, node);
        try nestedParenthesizedCalls(t, node);
    }
    if (rules.proc_literal) procLiteral(t, node);
    if (rules.interpolation_unfreeze) interpolationUnfreeze(t, node);
    if (rules.symbol_arguments) try symbolArguments(t, node);
    if (rules.string_arguments) try stringArguments(t, node);
    if (rules.lambda_call) try lambdaCall(t, node);
    if (rules.symbol_conversion) try toSym(t, node);
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Whether `node` is `Proc` or `::Proc`.
fn isProc(node: *const Node) bool {
    return switch (node.kind) {
        c.PM_CONSTANT_READ_NODE => eql(node.value, "Proc"),
        c.PM_CONSTANT_PATH_NODE => eql(node.value, "Proc") and node.children.items.len == 0,
        else => false,
    };
}

/// `Proc.new { }` → `proc { }`.
fn procLiteral(t: *Tree, node: *Node) void {
    const call = as(c.pm_call_node_t, node);
    if (!eql(node.value, "new") or call.arguments != null) return;
    const block = call.block orelse return;
    if (block.*.type != c.PM_BLOCK_NODE) return;
    const recv = node.child(call.receiver) orelse return;
    if (!isProc(recv)) return;
    const name = t.atLoc(call.message_loc) orelse return;
    const dot = t.atLoc(call.call_operator_loc) orelse return;
    const first = recv.firstLive() orelse return;
    var x: ?*Token = first;
    while (x) |y| : (x = y.next) {
        const done = y == dot;
        if (!y.deleted) {
            if (y == first) name.gap = y.gap;
            y.remove();
        }
        if (done) break;
    }
    name.text = "proc";
    t.changed(node);
}

/// `+"#{x}"` → `"#{x}"`: interpolated strings aren't frozen.
fn interpolationUnfreeze(t: *Tree, node: *Node) void {
    const call = as(c.pm_call_node_t, node);
    if (eql(node.value, "dup") and call.arguments == null and call.block == null and call.opening_loc.length == 0) {
        const recv = node.child(call.receiver) orelse return;
        if (recv.kind != c.PM_INTERPOLATED_STRING_NODE) return;
        const dot = t.atLoc(call.call_operator_loc) orelse return;
        if (!eql(dot.text, ".")) return;
        dot.remove();
        (t.atLoc(call.message_loc) orelse return).remove();
        t.changed(node);
        return;
    }
    if (!eql(node.value, "+@") or call.arguments != null) return;
    const recv = node.child(call.receiver) orelse return;
    if (recv.kind != c.PM_INTERPOLATED_STRING_NODE) return;
    const plus = t.atLoc(call.message_loc) orelse return;
    if (plus.pos > recv.start) return;
    const first = recv.firstLive() orelse return;
    first.gap = plus.gap;
    plus.remove();
    t.changed(node);
}

/// Methods that take a method, variable or constant name.
const name_methods = [_][]const u8{
    "alias_method",            "attr_accessor",             "attr_reader",             "attr_writer",                "class_variable_defined?",
    "const_set",               "define_method",             "instance_method",         "method_defined?",            "private_class_method?",
    "private_method_defined?", "protected_method_defined?", "public_class_method",     "public_instance_method",     "public_method_defined?",
    "remove_class_variable",   "remove_method",             "undef_method",            "class_variable_get",         "class_variable_set",
    "deprecate_constant",      "module_function",           "private",                 "protected",                  "public",
    "remove_const",            "ruby2_keywords",            "define_singleton_method", "instance_variable_defined?", "instance_variable_get",
    "instance_variable_set",   "method",                    "public_method",           "public_send",                "remove_instance_variable",
    "respond_to?",             "send",                      "singleton_method",        "__send__",
};

fn takesName(name: []const u8) bool {
    for (name_methods) |m| if (eql(m, name)) return true;
    return false;
}

/// Whether `s` reads as a symbol without quotes.
pub fn plainSymbol(s: []const u8) bool {
    if (s.len == 0) return false;
    const yes = c.PM_STRING_QUERY_TRUE;
    if (c.pm_string_query_method_name(s.ptr, s.len, "UTF-8", "UTF-8".len, null, 0) == yes) return true;
    // `$!`, `$0`, `$~`: the special globals.
    if (s.len == 2 and s[0] == '$' and std.mem.indexOfScalar(u8, "!@~=/\\,;.<>_0*$?:\"&`'+", s[1]) != null) return true;
    if (s.len >= 2 and s[0] == '$' and std.ascii.isDigit(s[1])) {
        for (s[1..]) |ch| if (!std.ascii.isDigit(ch)) return false;
        return s[1] != '0';
    }
    if (s[0] == '@' or s[0] == '$') {
        const rest = std.mem.trimStart(u8, s, "@$");
        return (rest.len > 0 and c.pm_string_query_local(rest.ptr, rest.len, "UTF-8", "UTF-8".len, null, 0) == yes) or
            (rest.len > 0 and c.pm_string_query_constant(rest.ptr, rest.len, "UTF-8", "UTF-8".len, null, 0) == yes);
    }
    return false;
}

/// `send("foo")` → `send(:foo)`.
fn symbolArguments(t: *Tree, node: *Node) !void {
    if (!takesName(node.value)) return;
    const call = as(c.pm_call_node_t, node);
    const args = node.child(call.arguments) orelse return;
    // The first argument names the method; for the attr_* family, each does,
    // and those go only without a receiver.
    const all = std.mem.startsWith(u8, node.value, "attr_") or eql(node.value, "alias_method") or eql(node.value, "private") or eql(node.value, "protected") or eql(node.value, "public") or eql(node.value, "module_function");
    if (all and call.receiver != null) return;
    for (args.children.items, 0..) |arg, i| {
        if (i > 0 and !all) break;
        if (arg.kind != c.PM_STRING_NODE) continue;
        const s = as(c.pm_string_node_t, arg);
        const open = t.atLoc(s.opening_loc) orelse continue;
        if (!eql(open.text, "\"") and !eql(open.text, "'")) continue;
        const value = arg.value;
        if (plainSymbol(value)) {
            _ = t.rewrite(arg, try std.mem.concat(t.arena, u8, &.{ ":", value }));
        } else if (value.len > 0 and std.mem.indexOfAny(u8, value, " \t\n\"\\#") == null) {
            _ = t.rewrite(arg, try std.mem.concat(t.arena, u8, &.{ ":\"", value, "\"" }));
        }
    }
}

/// Methods whose regexp argument may be a string.
const string_methods = [_][]const u8{ "byteindex", "byterindex", "gsub", "gsub!", "partition", "rpartition", "scan", "split", "start_with?", "sub", "sub!", "end_with?" };

/// `split(/,/)` → `split(",")` when the regexp matches only its own text.
fn stringArguments(t: *Tree, node: *Node) !void {
    var found = false;
    for (string_methods) |m| if (eql(m, node.value)) {
        found = true;
    };
    if (!found) return;
    const call = as(c.pm_call_node_t, node);
    if (call.receiver == null) return;
    const args = node.child(call.arguments) orelse return;
    if (args.children.items.len == 0) return;
    const arg = args.children.items[0];
    if (arg.kind != c.PM_REGULAR_EXPRESSION_NODE) return;
    const re = as(c.pm_regular_expression_node_t, arg);
    const open = t.atLoc(re.opening_loc) orelse return;
    const close = t.atLoc(re.closing_loc) orelse return;
    if (!eql(open.text, "/") or !eql(close.text, "/")) return;
    const content = t.src[re.content_loc.start..][0..re.content_loc.length];
    var out: std.ArrayList(u8) = .empty;
    // The characters themselves, for single quotes; null after a `\n`.
    var plain: ?std.ArrayList(u8) = .empty;
    try out.append(t.arena, '"');
    var i: usize = 0;
    while (i < content.len) : (i += 1) {
        const ch = content[i];
        if (ch == '\\') {
            // An escaped punctuation character is itself, and `\n`, `\t`…
            // mean the same in a string; anything else is a class.
            if (i + 1 >= content.len) return;
            const e = content[i + 1];
            if (std.mem.indexOfScalar(u8, "ntrfvae", e) != null) {
                try out.appendSlice(t.arena, content[i .. i + 2]);
                plain = null;
                i += 1;
                continue;
            }
            if (std.ascii.isAlphanumeric(e) or e == ' ') return;
            i += 1;
            if (e == '"' or e == '\\' or e == '#') try out.append(t.arena, '\\');
            try out.append(t.arena, e);
            if (plain) |*p| try p.append(t.arena, e);
            continue;
        }
        if (std.mem.indexOfScalar(u8, ".*+?()[]{}|^$", ch) != null) return;
        if (ch == '"' or ch == '#') try out.append(t.arena, '\\');
        try out.append(t.arena, ch);
        if (plain) |*p| try p.append(t.arena, ch);
    }
    // `split(" ")` splits on runs of whitespace, unlike `split(/ /)`.
    if (eql(node.value, "split") and eql(content, " ")) return;
    // `split(//)`: every character.
    if (content.len == 0) {
        if (!eql(node.value, "split")) return;
        _ = t.rewrite(arg, "\"\"");
        return;
    }
    try out.append(t.arena, '"');
    // `/a "b"/` → `'a "b"'`, as the quotes rule would have it.
    if (plain) |p| if (std.mem.indexOfScalar(u8, p.items, '"') != null and std.mem.indexOfAny(u8, p.items, "\\'") == null) {
        _ = t.rewrite(arg, try std.mem.concat(t.arena, u8, &.{ "'", p.items, "'" }));
        return;
    };
    _ = t.rewrite(arg, out.items);
}

/// `x.()` → `x.call`, `x.(1)` → `x.call(1)`.
fn lambdaCall(t: *Tree, node: *Node) !void {
    const call = as(c.pm_call_node_t, node);
    if (call.message_loc.length != 0 or !eql(node.value, "call")) return;
    const dot = t.atLoc(call.call_operator_loc) orelse return;
    const open = t.atLoc(call.opening_loc) orelse return;
    const close = t.atLoc(call.closing_loc) orelse return;
    _ = try t.insertAfter(dot, c.PM_TOKEN_IDENTIFIER, "call", "");
    if (call.arguments == null and call.block == null) {
        open.remove();
        close.remove();
    }
    t.changed(node);
}

/// The def a `super` belongs to, unless a block comes between.
fn enclosingDef(node: *const Node) ?*const Node {
    var up = node.parent;
    while (up) |u| : (up = u.parent) {
        switch (u.kind) {
            c.PM_DEF_NODE => return u,
            c.PM_BLOCK_NODE, c.PM_LAMBDA_NODE, c.PM_CLASS_NODE, c.PM_MODULE_NODE, c.PM_SINGLETON_CLASS_NODE => return null,
            else => {},
        }
    }
    return null;
}

/// Whether `arg` reads the local `name`.
fn reads(arg: *const Node, name: []const u8) bool {
    return arg.kind == c.PM_LOCAL_VARIABLE_READ_NODE and eql(arg.value, name);
}

/// `def foo(a, b) super(a, b)` → `super`: the same arguments the method got.
fn superArguments(t: *Tree, node: *Node) !bool {
    const def = enclosingDef(node) orelse return false;
    const d = as(c.pm_def_node_t, def);
    const n = as(c.pm_super_node_t, node);
    var args: []*Node = &.{};
    if (node.child(n.arguments)) |a| args = a.children.items;
    var i: usize = 0;
    var block_param: ?[]const u8 = null;
    if (d.parameters) |pp| {
        const ps = def.child(pp) orelse return false;
        const p = as(c.pm_parameters_node_t, ps);
        var kw_hash: ?*Node = null;
        for (ps.children.items) |param| {
            const pm = param.pm orelse return false;
            if (p.block == @as(?*c.pm_node_t, @constCast(pm))) {
                block_param = if (param.value.len > 0) param.value else "";
                continue;
            }
            switch (param.kind) {
                c.PM_REQUIRED_PARAMETER_NODE, c.PM_OPTIONAL_PARAMETER_NODE => {
                    if (i >= args.len or !reads(args[i], param.value)) return false;
                    i += 1;
                },
                c.PM_REST_PARAMETER_NODE => {
                    if (i >= args.len or args[i].kind != c.PM_SPLAT_NODE) return false;
                    const sp = args[i].children.items;
                    if (param.value.len == 0) {
                        if (sp.len != 0) return false;
                    } else if (sp.len != 1 or !reads(sp[0], param.value)) return false;
                    i += 1;
                },
                c.PM_FORWARDING_PARAMETER_NODE => {
                    if (i >= args.len or args[i].kind != c.PM_FORWARDING_ARGUMENTS_NODE) return false;
                    i += 1;
                },
                c.PM_REQUIRED_KEYWORD_PARAMETER_NODE, c.PM_OPTIONAL_KEYWORD_PARAMETER_NODE, c.PM_KEYWORD_REST_PARAMETER_NODE => {
                    // Keywords come as one hash after the positionals.
                    if (kw_hash == null) {
                        if (i >= args.len or args[i].kind != c.PM_KEYWORD_HASH_NODE) return false;
                        kw_hash = args[i];
                        i += 1;
                    }
                },
                else => return false,
            }
        }
        if (kw_hash) |h| {
            var j: usize = 0;
            for (ps.children.items) |param| {
                switch (param.kind) {
                    c.PM_REQUIRED_KEYWORD_PARAMETER_NODE, c.PM_OPTIONAL_KEYWORD_PARAMETER_NODE => {
                        if (j >= h.children.items.len) return false;
                        const pair = h.children.items[j];
                        if (pair.kind != c.PM_ASSOC_NODE or pair.children.items.len != 2) return false;
                        const key = pair.children.items[0];
                        const name = std.mem.trimEnd(u8, param.value, ":");
                        if (key.kind != c.PM_SYMBOL_NODE or !eql(key.value, name)) return false;
                        const value = pair.children.items[1];
                        if (!reads(value, name) and !(value.kind == c.PM_IMPLICIT_NODE)) return false;
                        j += 1;
                    },
                    c.PM_KEYWORD_REST_PARAMETER_NODE => {
                        if (j >= h.children.items.len) return false;
                        const sp = h.children.items[j];
                        if (sp.kind != c.PM_ASSOC_SPLAT_NODE) return false;
                        if (param.value.len == 0) {
                            if (sp.children.items.len != 0) return false;
                        } else if (sp.children.items.len != 1 or !reads(sp.children.items[0], param.value)) return false;
                        j += 1;
                    },
                    else => {},
                }
            }
            if (j != h.children.items.len) return false;
        }
    }
    if (i != args.len) return false;
    // With a block parameter, RuboCop wants `&b` passed to call it redundant.
    if (block_param != null and n.block == null) return false;
    var tail: []const u8 = "";
    if (node.child(n.block)) |b| {
        if (b.kind == c.PM_BLOCK_ARGUMENT_NODE) {
            // `&blk` passing the method's own block.
            const bp = block_param orelse return false;
            const inner = b.children.items;
            if (bp.len == 0) {
                if (inner.len != 0) return false;
            } else if (inner.len != 1 or !reads(inner[0], bp)) return false;
        } else {
            tail = try std.mem.concat(t.arena, u8, &.{ " ", try t.textOf(b) orelse return false });
        }
    }
    return t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ "super", tail }));
}

/// `super a` → `super(a)`.
fn superParens(t: *Tree, node: *Node) !void {
    const n = as(c.pm_super_node_t, node);
    if (n.lparen_loc.length != 0) return;
    const args = node.child(n.arguments) orelse return;
    try wrapArguments(t, node, args);
}

/// `foo a, b` → `foo(a, b)`: the parentheses belong to the call.
/// `foo /a/` → `foo(/a/)`: the `/` reads as division to a human.
fn ambiguousRegexp(t: *Tree, node: *Node) !void {
    const call = as(c.pm_call_node_t, node);
    if (call.opening_loc.length != 0 or call.message_loc.length == 0) return;
    const name = node.value;
    if (name.len == 0 or !(std.ascii.isAlphabetic(name[0]) or name[0] == '_') or call.equal_loc.length != 0) return;
    const args = node.child(call.arguments) orelse return;
    const first = args.firstLive() orelse return;
    if (first.kind != c.PM_TOKEN_REGEXP_BEGIN or !eql(first.text, "/")) return;
    // Another rule gave it parentheses this round.
    if (first.previous()) |p| if (p.kind == c.PM_TOKEN_PARENTHESIS_LEFT) return;
    const msg = t.atLoc(call.message_loc) orelse return;
    if (!msg.sameLine(first)) return;
    try wrapArguments(t, node, args);
    t.changed(node);
}

pub fn wrapArguments(t: *Tree, call: *Node, args: *const Node) !void {
    const first = args.firstLive() orelse return;
    const last = args.lastLive() orelse return;
    const open = try t.insertBefore(first, c.PM_TOKEN_PARENTHESIS_LEFT, "(", "");
    open.node = call;
    first.gap = "";
    const close = try t.insertAfter(last, c.PM_TOKEN_PARENTHESIS_RIGHT, ")", "");
    close.node = call;
    if (call.last == args.last) call.rebind(call.first, call.last, call.first, close);
}

/// `Hash.new` → `{}`, `Array.new` → `[]`, `String.new` → `""` (not when
/// string literals are frozen).
fn emptyLiteral(t: *Tree, node: *Node) !void {
    const call = as(c.pm_call_node_t, node);
    if (!eql(node.value, "new") or call.arguments != null or call.block != null or call.opening_loc.length != 0) return;
    const recv = node.child(call.receiver) orelse return;
    const name = switch (recv.kind) {
        c.PM_CONSTANT_READ_NODE => recv.value,
        c.PM_CONSTANT_PATH_NODE => if (recv.children.items.len == 0) recv.value else return,
        else => return,
    };
    const lit: []const u8 = if (eql(name, "Hash")) "{}" else if (eql(name, "Array")) "[]" else if (eql(name, "String")) blk: {
        const head = t.src[0..@min(t.src.len, 2000)];
        if (std.mem.indexOf(u8, head, "frozen_string_literal: true") != null or std.mem.indexOf(u8, head, "frozen-string-literal: true") != null) return;
        break :blk "\"\"";
    } else return;
    if (!t.rewrite(node, lit)) return;
    // `foo {}, x` would read `{}` as a block: the call takes parentheses.
    if (!eql(lit, "{}")) return;
    const args = node.parent orelse return;
    if (args.kind != c.PM_ARGUMENTS_NODE or args.children.items[0] != node) return;
    const owner = args.parent orelse return;
    if (owner.kind != c.PM_CALL_NODE or as(c.pm_call_node_t, owner).opening_loc.length != 0) return;
    try wrapArguments(t, owner, args);
}

/// `$stderr.puts x` → `warn x`.
fn stderrPuts(t: *Tree, node: *Node) void {
    const call = as(c.pm_call_node_t, node);
    if (!eql(node.value, "puts") or call.arguments == null or call.block != null) return;
    const recv = node.child(call.receiver) orelse return;
    const ok = (recv.kind == c.PM_GLOBAL_VARIABLE_READ_NODE and eql(recv.value, "$stderr")) or
        (recv.kind == c.PM_CONSTANT_READ_NODE and eql(recv.value, "STDERR"));
    if (!ok) return;
    const name = t.atLoc(call.message_loc) orelse return;
    const first = recv.firstLive() orelse return;
    name.gap = first.gap;
    var x: ?*Token = first;
    while (x) |y| : (x = y.next) {
        if (y == name) break;
        if (!y.deleted) y.remove();
    }
    name.text = "warn";
    t.changed(node);
}

/// `kind_of?` → `is_a?`.
fn classCheck(t: *Tree, node: *Node) void {
    if (!eql(node.value, "kind_of?")) return;
    const name = t.atLoc(as(c.pm_call_node_t, node).message_loc) orelse return;
    name.text = "is_a?";
    t.changed(node);
}

/// `raise RuntimeError, "m"` and `raise RuntimeError.new("m")` → `raise "m"`.
fn redundantException(t: *Tree, node: *Node) !void {
    const call = as(c.pm_call_node_t, node);
    if (call.receiver != null or !(eql(node.value, "raise") or eql(node.value, "fail"))) return;
    const args = node.child(call.arguments) orelse return;
    const a = args.children.items;
    const message: *Node = if (a.len == 2 and isRuntimeError(a[0])) a[1] else if (a.len == 1 and a[0].kind == c.PM_CALL_NODE and eql(a[0].value, "new")) blk: {
        const nc = as(c.pm_call_node_t, a[0]);
        const r = a[0].child(nc.receiver) orelse return;
        if (!isRuntimeError(r)) return;
        const na = a[0].child(nc.arguments) orelse return;
        if (na.children.items.len != 1 or nc.block != null) return;
        break :blk na.children.items[0];
    } else return;
    // `raise RuntimeError, <<~E`: the class and its comma go.
    if (t.holdsHeredoc(message)) {
        if (a.len != 2 or (message.kind != c.PM_STRING_NODE and message.kind != c.PM_INTERPOLATED_STRING_NODE)) return;
        const cls = a[0].firstLive() orelse return;
        const comma = cls.after() orelse return;
        if (comma.kind != c.PM_TOKEN_COMMA) return;
        const first = message.firstLive() orelse return;
        first.gap = cls.gap;
        cls.remove();
        comma.remove();
        t.changed(node);
        return;
    }
    var msg = try t.textOf(message) orelse return;
    // A message that isn't a string literal becomes one.
    if (message.kind != c.PM_STRING_NODE and message.kind != c.PM_INTERPOLATED_STRING_NODE) {
        if (!primary(message)) return;
        msg = try std.mem.concat(t.arena, u8, &.{ msg, ".to_s" });
    }
    const open: []const u8 = if (call.opening_loc.length != 0) "(" else " ";
    const close: []const u8 = if (call.opening_loc.length != 0) ")" else "";
    _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ node.value, open, msg, close }));
}

fn isRuntimeError(node: *const Node) bool {
    return (node.kind == c.PM_CONSTANT_READ_NODE or (node.kind == c.PM_CONSTANT_PATH_NODE and node.children.items.len == 0)) and eql(node.value, "RuntimeError");
}

/// `[a, b] * ","` → `[a, b].join(",")`.
fn arrayJoin(t: *Tree, node: *Node) !void {
    const call = as(c.pm_call_node_t, node);
    if (!eql(node.value, "*") or call.call_operator_loc.length != 0) return;
    const recv = node.child(call.receiver) orelse return;
    if (recv.kind != c.PM_ARRAY_NODE) return;
    const args = node.child(call.arguments) orelse return;
    if (args.children.items.len != 1 or args.children.items[0].kind != c.PM_STRING_NODE) return;
    const a = try t.textOf(recv) orelse return;
    const sep = try t.textOf(args.children.items[0]) orelse return;
    _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ a, ".join(", sep, ")" }));
}

/// `BigDecimal(1.5)` and `1.5.to_d` → `BigDecimal("1.5")`.
fn bigDecimal(t: *Tree, node: *Node) !void {
    const call = as(c.pm_call_node_t, node);
    if (eql(node.value, "to_d") and call.arguments == null and call.block == null) {
        const f = node.child(call.receiver) orelse return;
        if (f.kind != c.PM_FLOAT_NODE) return;
        _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ "BigDecimal(\"", f.value, "\")" }));
        return;
    }
    if (!eql(node.value, "BigDecimal") or call.receiver != null) return;
    const args = node.child(call.arguments) orelse return;
    if (args.children.items.len == 0) return;
    const f = args.children.items[0];
    if (f.kind == c.PM_FLOAT_NODE) {
        _ = t.rewrite(f, try std.mem.concat(t.arena, u8, &.{ "\"", f.value, "\"" }));
    } else if (f.kind == c.PM_STRING_NODE) {
        // `BigDecimal("1")` → `BigDecimal(1)`: integers are exact either way.
        const v = f.value;
        // Not negative ones: RuboCop leaves `"-1"`.
        const digits = v;
        if (digits.len == 0 or digits.len > 15) return;
        for (digits) |ch| if (!std.ascii.isDigit(ch)) return;
        _ = t.rewrite(f, v);
    }
}

fn constNamed(node: ?*const Node, name: []const u8) bool {
    const n = node orelse return false;
    return (n.kind == c.PM_CONSTANT_READ_NODE or (n.kind == c.PM_CONSTANT_PATH_NODE and n.children.items.len == 0)) and eql(n.value, name);
}

/// `Time.new` → `Time.now`.
fn timeNow(t: *Tree, node: *Node) void {
    const call = as(c.pm_call_node_t, node);
    if (!eql(node.value, "new") or call.arguments != null or call.block != null) return;
    if (!constNamed(node.child(call.receiver), "Time")) return;
    const name = t.atLoc(call.message_loc) orelse return;
    name.text = "now";
    t.changed(node);
}

/// `class_eval "code"` → `class_eval "code", __FILE__, __LINE__`, and the
/// same for `instance_eval` and `module_eval`, `__LINE__ + 1` for a heredoc.
fn evalLocation(t: *Tree, node: *Node) !void {
    if (!eql(node.value, "class_eval") and !eql(node.value, "module_eval") and !eql(node.value, "instance_eval")) return;
    const call = as(c.pm_call_node_t, node);
    if (call.block != null) return;
    const args = node.child(call.arguments) orelse return;
    const a = args.children.items;
    if (a.len != 1 and a.len != 3) return;
    switch (a[0].kind) {
        c.PM_STRING_NODE, c.PM_INTERPOLATED_STRING_NODE => {},
        else => return,
    }
    // The line the code starts on, from where `__LINE__` sits: after the
    // heredoc opener, or at the string's end.
    const line: []const u8 = if (a[0].body_end != 0) "__LINE__ + 1" else blk: {
        const back = std.mem.count(u8, t.src[a[0].start..a[0].end], "\n");
        if (back == 0) break :blk "__LINE__";
        break :blk try std.fmt.allocPrint(t.arena, "__LINE__ - {d}", .{back});
    };
    if (a.len == 1) {
        const last = a[0].lastLive() orelse return;
        const comma = try t.insertAfter(last, c.PM_TOKEN_COMMA, ",", "");
        const file = try t.insertAfter(comma, c.PM_TOKEN_KEYWORD___FILE__, "__FILE__", " ");
        const comma2 = try t.insertAfter(file, c.PM_TOKEN_COMMA, ",", "");
        _ = try t.insertAfter(comma2, c.PM_TOKEN_KEYWORD___LINE__, line, " ");
        t.changed(node);
        return;
    }
    const file_text = try t.textOf(a[1]) orelse return;
    const line_text = try t.textOf(a[2]) orelse return;
    // `ln` computed before: RuboCop leaves a line held in a variable.
    if (a[2].kind == c.PM_LOCAL_VARIABLE_READ_NODE or a[2].kind == c.PM_INSTANCE_VARIABLE_READ_NODE) return;
    if (!eql(file_text, "__FILE__")) _ = t.rewrite(a[1], "__FILE__");
    if (!eql(line_text, line)) _ = t.rewrite(a[2], line);
}

/// `sort { |a, b| a.x <=> b.x }` → `sort_by(&:x)`, and `min`/`max`.
fn compareWithBlock(t: *Tree, node: *Node) !void {
    const name = node.value;
    if (!eql(name, "sort") and !eql(name, "sort!") and !eql(name, "min") and !eql(name, "max") and !eql(name, "minmax")) return;
    const call = as(c.pm_call_node_t, node);
    if (call.arguments != null or call.receiver == null) return;
    const block = node.child(call.block) orelse return;
    if (block.kind != c.PM_BLOCK_NODE) return;
    const b = as(c.pm_block_node_t, block);
    const bp = block.child(b.parameters) orelse return;
    const pa: []const u8, const pb: []const u8 = if (bp.kind == c.PM_NUMBERED_PARAMETERS_NODE) blk: {
        if (as(c.pm_numbered_parameters_node_t, bp).maximum != 2) return;
        break :blk .{ "_1", "_2" };
    } else blk: {
        if (bp.kind != c.PM_BLOCK_PARAMETERS_NODE or bp.children.items.len != 1) return;
        const ps = bp.children.items[0];
        if (ps.children.items.len != 2 or ps.children.items[0].kind != c.PM_REQUIRED_PARAMETER_NODE or ps.children.items[1].kind != c.PM_REQUIRED_PARAMETER_NODE) return;
        break :blk .{ ps.children.items[0].value, ps.children.items[1].value };
    };
    const body = block.child(b.body) orelse return;
    if (body.kind != c.PM_STATEMENTS_NODE or body.children.items.len != 1) return;
    const cmp = body.children.items[0];
    if (cmp.kind != c.PM_CALL_NODE or !eql(cmp.value, "<=>")) return;
    const cc = as(c.pm_call_node_t, cmp);
    const left = cmp.child(cc.receiver) orelse return;
    const args = cmp.child(cc.arguments) orelse return;
    if (args.children.items.len != 1) return;
    const right = args.children.items[0];
    // `sort { |a, b| b <=> a }` → `sort.reverse`, `a <=> b` → `sort`.
    if (eql(name, "sort") and reads(right, if (reads(left, pa)) pb else pa) and (reads(left, pa) or reads(left, pb))) {
        const recv = try t.textOf(node.child(call.receiver) orelse return) orelse return;
        const dot = (t.atLoc(call.call_operator_loc) orelse return).text;
        // `a&.sort.reverse` would call `reverse` on nil.
        const reverse = if (!reads(left, pb)) "sort" else if (eql(dot, ".")) "sort.reverse" else return;
        _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ recv, dot, reverse }));
        return;
    }
    // `a[0] <=> b[0]` → `sort_by { |a| a[0] }`.
    if (left.kind == c.PM_CALL_NODE and right.kind == c.PM_CALL_NODE and eql(left.value, "[]") and eql(right.value, "[]")) {
        const lc = as(c.pm_call_node_t, left);
        const rc = as(c.pm_call_node_t, right);
        if (!reads(left.child(lc.receiver) orelse return, pa) or !reads(right.child(rc.receiver) orelse return, pb)) return;
        const li = try t.textOf(left.child(lc.arguments) orelse return) orelse return;
        const ri = try t.textOf(right.child(rc.arguments) orelse return) orelse return;
        if (!eql(li, ri)) return;
        const recv = try t.textOf(node.child(call.receiver) orelse return) orelse return;
        const bang = name[name.len - 1] == '!';
        const base = name[0 .. name.len - @intFromBool(bang)];
        _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ recv, ".", base, if (bang) "_by! { |" else "_by { |", pa, "| ", pa, "[", li, "] }" }));
        return;
    }
    for ([_]*const Node{ left, right }, [_][]const u8{ pa, pb }) |side, param| {
        if (side.kind != c.PM_CALL_NODE) return;
        const sc = as(c.pm_call_node_t, side);
        if (sc.arguments != null or sc.block != null or sc.call_operator_loc.length == 0) return;
        const r = side.child(sc.receiver) orelse return;
        if (!reads(r, param)) return;
    }
    if (!eql(left.value, right.value) or !plainSymbol(left.value)) return;
    const recv = try t.textOf(node.child(call.receiver) orelse return) orelse return;
    const bang = name[name.len - 1] == '!';
    const base = name[0 .. name.len - @intFromBool(bang)];
    _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ recv, ".", base, if (bang) "_by!(&:" else "_by(&:", left.value, ")" }));
}

/// `gsub("a", "b")` → `tr("a", "b")`, `gsub("a", "")` → `delete("a")`.
fn stringReplacement(t: *Tree, node: *Node) !void {
    const bang = eql(node.value, "gsub!");
    if (!eql(node.value, "gsub") and !bang) return;
    const call = as(c.pm_call_node_t, node);
    if (call.block != null or call.receiver == null) return;
    const args = node.child(call.arguments) orelse return;
    if (args.children.items.len != 2) return;
    const from = args.children.items[0];
    const to = args.children.items[1];
    if (from.kind != c.PM_STRING_NODE or to.kind != c.PM_STRING_NODE) return;
    const chars = struct {
        fn f(v: []const u8) usize {
            return std.unicode.utf8CountCodepoints(v) catch 99;
        }
    }.f;
    if (chars(from.value) != 1 or chars(to.value) > 1) return;
    if (tree.touched(node)) return;
    const msg = t.atLoc(call.message_loc) orelse return;
    if (to.value.len == 0) {
        // `gsub("a", "")` → `delete("a")`.
        const comma = (from.lastLive() orelse return).after() orelse return;
        if (comma.kind != c.PM_TOKEN_COMMA) return;
        comma.remove();
        for (to.tokens.items) |x| if (!x.deleted) x.remove();
        msg.text = if (bang) "delete!" else "delete";
    } else msg.text = if (bang) "tr!" else "tr";
    t.changed(node);
}

/// The mode argument of `File.open`: null for none, else its text.
fn fileOpen(t: *Tree, node: *const Node) ?struct { path: *Node, mode: ?[]const u8 } {
    if (node.kind != c.PM_CALL_NODE or !eql(node.value, "open")) return null;
    const call = as(c.pm_call_node_t, node);
    if (!constNamed(node.child(call.receiver), "File")) return null;
    const args = node.child(call.arguments) orelse return null;
    const a = args.children.items;
    if (a.len == 1) return .{ .path = a[0], .mode = null };
    if (a.len == 2 and a[1].kind == c.PM_STRING_NODE) return .{ .path = a[0], .mode = a[1].value };
    _ = t;
    return null;
}

/// `File.open(f).read` and `File.open(f) { |io| io.read }` → `File.read(f)`,
/// `File.open(f, "w") { |io| io.write(x) }` → `File.write(f, x)`; `b` modes
/// to `binread`/`binwrite`.
fn fileReadWrite(t: *Tree, node: *Node) !void {
    const call = as(c.pm_call_node_t, node);
    // `File.open(f, &:read)`
    if (eql(node.value, "open")) if (node.child(call.block)) |b| if (b.kind == c.PM_BLOCK_ARGUMENT_NODE and b.children.items.len == 1) {
        const sym = b.children.items[0];
        if (sym.kind == c.PM_SYMBOL_NODE and eql(sym.value, "read")) {
            const args = node.child(call.arguments) orelse return;
            if (!constNamed(node.child(call.receiver), "File") or args.children.items.len != 1) return;
            const path = try t.textOf(args.children.items[0]) orelse return;
            _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ "File.read(", path, ")" }));
            return;
        }
    };
    // `File.open(f).read`
    if (eql(node.value, "read") and call.arguments == null and call.block == null) {
        const open = node.child(call.receiver) orelse return;
        const o = fileOpen(t, open) orelse return;
        if (as(c.pm_call_node_t, open).block != null) return;
        const mode = o.mode orelse "r";
        const m: []const u8 = if (eql(mode, "r")) "read" else if (eql(mode, "rb")) "binread" else return;
        const path = try t.textOf(o.path) orelse return;
        _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ "File.", m, "(", path, ")" }));
        return;
    }
    const o = fileOpen(t, node) orelse return;
    const block = node.child(call.block) orelse return;
    if (block.kind != c.PM_BLOCK_NODE) return;
    const b = as(c.pm_block_node_t, block);
    const bp = block.child(b.parameters) orelse return;
    if (bp.kind != c.PM_BLOCK_PARAMETERS_NODE or bp.children.items.len != 1) return;
    const ps = bp.children.items[0];
    if (ps.children.items.len != 1 or ps.children.items[0].kind != c.PM_REQUIRED_PARAMETER_NODE) return;
    const io = ps.children.items[0].value;
    const body = block.child(b.body) orelse return;
    if (body.kind != c.PM_STATEMENTS_NODE or body.children.items.len != 1) return;
    const inner = body.children.items[0];
    if (inner.kind != c.PM_CALL_NODE) return;
    const ic = as(c.pm_call_node_t, inner);
    if (!reads(inner.child(ic.receiver) orelse return, io)) return;
    const path = try t.textOf(o.path) orelse return;
    const mode = o.mode orelse "r";
    if (eql(inner.value, "read") and ic.arguments == null) {
        const m: []const u8 = if (eql(mode, "r")) "read" else if (eql(mode, "rb")) "binread" else return;
        _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ "File.", m, "(", path, ")" }));
    } else if (eql(inner.value, "write")) {
        const wa = inner.child(ic.arguments) orelse return;
        if (wa.children.items.len != 1) return;
        const m: []const u8 = if (eql(mode, "w")) "write" else if (eql(mode, "wb")) "binwrite" else return;
        const data = try t.textOf(wa.children.items[0]) orelse return heredocWrite(t, node, o.path, wa.children.items[0], block, m);
        _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ "File.", m, "(", path, ", ", data, ")" }));
    }
}

/// `[1, 2].count` → `[1, 2].size`, and for hash literals.
fn literalSize(t: *Tree, node: *Node) void {
    const call = as(c.pm_call_node_t, node);
    if (!eql(node.value, "count") or call.arguments != null or call.block != null) return;
    const recv = node.child(call.receiver) orelse return;
    const sized = recv.kind == c.PM_ARRAY_NODE or recv.kind == c.PM_HASH_NODE or
        (recv.kind == c.PM_CALL_NODE and (eql(recv.value, "to_a") or eql(recv.value, "to_h")) and
            as(c.pm_call_node_t, recv).arguments == null and as(c.pm_call_node_t, recv).block == null);
    if (!sized) return;
    const name = t.atLoc(call.message_loc) orelse return;
    name.text = "size";
    t.changed(node);
}

/// `x == nil` → `x.nil?`.
fn nilComparison(t: *Tree, node: *Node) !void {
    const call = as(c.pm_call_node_t, node);
    if (!eql(node.value, "==") or call.call_operator_loc.length != 0) return;
    const args = node.child(call.arguments) orelse return;
    if (args.children.items.len != 1 or args.children.items[0].kind != c.PM_NIL_NODE) return;
    const r = node.child(call.receiver) orelse return;
    if (!primary(r)) return;
    const recv = try t.textOf(r) orelse return;
    _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ recv, ".nil?" }));
}

/// Whether a method called on `node`'s text binds to all of it.
pub fn primary(node: *const Node) bool {
    return switch (node.kind) {
        c.PM_LOCAL_VARIABLE_READ_NODE,
        c.PM_INSTANCE_VARIABLE_READ_NODE,
        c.PM_CLASS_VARIABLE_READ_NODE,
        c.PM_GLOBAL_VARIABLE_READ_NODE,
        c.PM_CONSTANT_READ_NODE,
        c.PM_CONSTANT_PATH_NODE,
        c.PM_SELF_NODE,
        c.PM_NIL_NODE,
        c.PM_TRUE_NODE,
        c.PM_FALSE_NODE,
        c.PM_INTEGER_NODE,
        c.PM_FLOAT_NODE,
        c.PM_STRING_NODE,
        c.PM_INTERPOLATED_STRING_NODE,
        c.PM_SYMBOL_NODE,
        c.PM_ARRAY_NODE,
        c.PM_HASH_NODE,
        c.PM_PARENTHESES_NODE,
        c.PM_REGULAR_EXPRESSION_NODE,
        c.PM_INTERPOLATED_REGULAR_EXPRESSION_NODE,
        c.PM_BACK_REFERENCE_READ_NODE,
        c.PM_NUMBERED_REFERENCE_READ_NODE,
        c.PM_IT_LOCAL_VARIABLE_READ_NODE,
        => true,
        c.PM_CALL_NODE => {
            const call = as(c.pm_call_node_t, node);
            const name = node.value;
            if (name.len == 0) return false;
            if (call.block) |b| if (b.*.type == c.PM_BLOCK_NODE and as(c.pm_block_node_t, node.child(b) orelse return false).opening_loc.length == 2) return false;
            if (eql(name, "[]")) return true;
            if (!(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) return false;
            return call.arguments == null or call.opening_loc.length != 0;
        },
        else => false,
    };
}

/// `foo (x)` → `foo(x)`: the space made `(x)` a grouped first argument.
fn groupedExpression(t: *Tree, node: *Node) void {
    const call = as(c.pm_call_node_t, node);
    if (call.opening_loc.length != 0 or call.message_loc.length == 0 or call.block != null) return;
    // Named methods only: `a / (b)` is an operator.
    const name = node.value;
    if (name.len == 0 or !(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) return;
    const args = node.child(call.arguments) orelse return;
    if (args.children.items.len != 1 or args.children.items[0].kind != c.PM_PARENTHESES_NODE) return;
    const open = args.children.items[0].firstLive() orelse return;
    const message = t.atLoc(call.message_loc) orelse return;
    if (open.previous() != message or !std.mem.eql(u8, open.gap, " ")) return;
    open.gap = "";
    t.changed(node);
}

/// `"#{a}b".to_sym` → `:"#{a}b"`, `"ab".to_sym` → `:ab`.
fn toSym(t: *Tree, node: *Node) !void {
    const call = as(c.pm_call_node_t, node);
    if ((!eql(node.value, "to_sym") and !eql(node.value, "intern")) or call.arguments != null or call.block != null) return;
    const recv = node.child(call.receiver) orelse return;
    if (recv.kind != c.PM_STRING_NODE and recv.kind != c.PM_INTERPOLATED_STRING_NODE) return;
    // `"a" "b"`, adjacent strings, have no quotes of their own: one symbol
    // takes all their insides.
    if (recv.kind == c.PM_INTERPOLATED_STRING_NODE and as(c.pm_interpolated_string_node_t, recv).opening_loc.length == 0) {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(t.arena, ":\"");
        for (recv.children.items) |part| {
            const text = try t.textOf(part) orelse return;
            if (text.len < 2 or text[0] != '"' or text[text.len - 1] != '"') return;
            try out.appendSlice(t.arena, text[1 .. text.len - 1]);
        }
        try out.append(t.arena, '"');
        _ = t.rewrite(node, out.items);
        return;
    }
    const open = recv.firstLive() orelse return;
    if (!eql(open.text, "\"")) return;
    if (recv.kind == c.PM_STRING_NODE and plainSymbol(recv.value) and !std.mem.endsWith(u8, recv.value, "=")) {
        _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ ":", recv.value }));
        return;
    }
    const text = try t.textOf(recv) orelse return;
    _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ ":", text }));
}

/// `instance_methods.include?(:x)` → `method_defined?(:x)`, and the
/// `public`/`private`/`protected` and `(false)` forms.
fn memberExistence(t: *Tree, node: *Node) !void {
    const call = as(c.pm_call_node_t, node);
    if (!eql(node.value, "include?") and !eql(node.value, "member?")) return;
    const args = node.child(call.arguments) orelse return;
    if (args.children.items.len != 1 or call.block != null) return;
    const list = node.child(call.receiver) orelse return;
    if (list.kind != c.PM_CALL_NODE) return;
    const lc = as(c.pm_call_node_t, list);
    const query: []const u8 = if (eql(list.value, "instance_methods")) "method_defined?" else if (eql(list.value, "public_instance_methods")) "public_method_defined?" else if (eql(list.value, "private_instance_methods")) "private_method_defined?" else if (eql(list.value, "protected_instance_methods")) "protected_method_defined?" else return;
    if (lc.block != null) return;
    var inherit: []const u8 = "";
    if (list.child(lc.arguments)) |la| {
        if (la.children.items.len != 1) return;
        inherit = try std.mem.concat(t.arena, u8, &.{ ", ", try t.textOf(la.children.items[0]) orelse return });
    }
    const name = try t.textOf(args.children.items[0]) orelse return;
    const recv: []const u8 = if (list.child(lc.receiver)) |r| try std.mem.concat(t.arena, u8, &.{ try t.textOf(r) orelse return, (t.atLoc(lc.call_operator_loc) orelse return).text }) else "";
    _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ recv, query, "(", name, inherit, ")" }));
}

/// `foo(bar :a)` → `foo(bar(:a))`.
fn nestedParenthesizedCalls(t: *Tree, node: *Node) !void {
    const call = as(c.pm_call_node_t, node);
    if (call.opening_loc.length == 0 or call.arguments == null) return;
    const open = t.atLoc(call.opening_loc) orelse return;
    if (!eql(open.text, "(") or open.deleted) return;
    const args = node.child(call.arguments) orelse return;
    for (args.children.items) |arg| {
        if (arg.kind != c.PM_CALL_NODE) continue;
        const ac = as(c.pm_call_node_t, arg);
        if (ac.opening_loc.length != 0 or ac.arguments == null or ac.message_loc.length == 0 or ac.equal_loc.length != 0) continue;
        const name = arg.value;
        if (name.len == 0 or !(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) continue;
        // RSpec's matchers read better bare.
        if (for (matchers) |m| {
            if (eql(m, name)) break true;
        } else false) continue;
        // One argument only: `foo(bar a, b)` would be ambiguous anyway.
        const inner = arg.child(ac.arguments) orelse continue;
        try wrapArguments(t, arg, inner);
        t.changed(node);
    }
}

const matchers = [_][]const u8{ "be", "be_a", "be_an", "be_between", "be_falsey", "be_kind_of", "be_instance_of", "be_truthy", "be_within", "eq", "eql", "end_with", "include", "match", "raise_error", "respond_to", "start_with" };

/// `require "x.rb"` → `require "x"`.
fn fileExtension(t: *Tree, node: *Node) void {
    const call = as(c.pm_call_node_t, node);
    if (call.receiver != null or (!eql(node.value, "require") and !eql(node.value, "require_relative"))) return;
    const args = node.child(call.arguments) orelse return;
    if (args.children.items.len != 1 or args.children.items[0].kind != c.PM_STRING_NODE) return;
    const content = t.atLoc(as(c.pm_string_node_t, args.children.items[0]).content_loc) orelse return;
    if (!std.mem.endsWith(u8, content.text, ".rb")) return;
    content.text = content.text[0 .. content.text.len - 3];
    t.changed(node);
}

fn intLiteral(node: *const Node) ?i64 {
    if (node.kind != c.PM_INTEGER_NODE) return null;
    return std.fmt.parseInt(i64, node.value, 10) catch null;
}

/// `rand(6) + 1` → `rand(1..6)`.
fn randomOffset(t: *Tree, node: *Node) !void {
    const call = as(c.pm_call_node_t, node);
    if ((!eql(node.value, "+") and !eql(node.value, "-")) or call.call_operator_loc.length != 0) return;
    const args = node.child(call.arguments) orelse return;
    if (args.children.items.len != 1) return;
    const lhs = node.child(call.receiver) orelse return;
    const rhs = args.children.items[0];
    const r, const k: i64 = if (isRand(lhs)) .{ lhs, (intLiteral(rhs) orelse return) * @as(i64, if (eql(node.value, "-")) -1 else 1) } else if (isRand(rhs) and eql(node.value, "+")) .{ rhs, intLiteral(lhs) orelse return } else return;
    const rc = as(c.pm_call_node_t, r);
    const n = intLiteral((r.child(rc.arguments) orelse return).children.items[0]) orelse return;
    const name = (try t.textOf(r) orelse return)[0..(std.mem.indexOfScalar(u8, try t.textOf(r) orelse return, '(') orelse return)];
    _ = t.rewrite(node, try std.fmt.allocPrint(t.arena, "{s}({d}..{d})", .{ name, k, k + n - 1 }));
}

fn isRand(node: *const Node) bool {
    if (node.kind != c.PM_CALL_NODE or !eql(node.value, "rand")) return false;
    const rc = as(c.pm_call_node_t, node);
    if (rc.opening_loc.length == 0 or rc.block != null) return false;
    const args = node.child(rc.arguments) orelse return false;
    return args.children.items.len == 1 and args.children.items[0].kind == c.PM_INTEGER_NODE;
}

/// `OpenSSL::Digest::SHA1.new` → `OpenSSL::Digest.new("SHA1")`,
/// `OpenSSL::Cipher::AES.new(128, :GCM)` → `OpenSSL::Cipher.new("aes-128-gcm")`.
fn openssl(t: *Tree, node: *Node) !void {
    const call = as(c.pm_call_node_t, node);
    if (!eql(node.value, "new") or call.block != null) return;
    const recv = node.child(call.receiver) orelse return;
    const path = try t.textOf(recv) orelse return;
    const a = t.arena;
    var args: []*Node = &.{};
    if (node.child(call.arguments)) |x| args = x.children.items;
    if (std.mem.startsWith(u8, path, "OpenSSL::Digest::") and args.len == 0) {
        const alg = path["OpenSSL::Digest::".len..];
        if (std.mem.indexOfScalar(u8, alg, ':') != null) return;
        _ = t.rewrite(node, try std.mem.concat(a, u8, &.{ "OpenSSL::Digest.new(\"", alg, "\")" }));
    } else if (std.mem.startsWith(u8, path, "OpenSSL::Cipher::")) {
        const cls = path["OpenSSL::Cipher::".len..];
        var name: std.ArrayList(u8) = .empty;
        for (cls) |ch| try name.append(a, std.ascii.toLower(ch));
        // `AES.new(128, :GCM)`, `AES128.new(:CBC)`.
        var parts: std.ArrayList([]const u8) = .empty;
        if (cls.len == 3) {
            if (args.len != 2 or args[0].kind != c.PM_INTEGER_NODE or args[1].kind != c.PM_SYMBOL_NODE) return;
            try parts.append(a, name.items);
            try parts.append(a, args[0].value);
        } else {
            if (args.len != 1 or args[0].kind != c.PM_SYMBOL_NODE) return;
            try parts.append(a, name.items[0..3]);
            try parts.append(a, name.items[3..]);
        }
        var mode: std.ArrayList(u8) = .empty;
        for (args[args.len - 1].value) |ch| try mode.append(a, std.ascii.toLower(ch));
        try parts.append(a, mode.items);
        const spec = try std.mem.join(a, "-", parts.items);
        _ = t.rewrite(node, try std.mem.concat(a, u8, &.{ "OpenSSL::Cipher.new(\"", spec, "\")" }));
    }
}

/// `attr :a` → `attr_reader :a`; `attr :a, true` → `attr_accessor :a`.
fn attr(t: *Tree, node: *Node) void {
    const call = as(c.pm_call_node_t, node);
    if (!eql(node.value, "attr") or call.receiver != null) return;
    // In a class or module body, not a block.
    const owner = if (node.parent) |st| st.parent else null;
    if (owner == null or (owner.?.kind != c.PM_CLASS_NODE and owner.?.kind != c.PM_MODULE_NODE and owner.?.kind != c.PM_SINGLETON_CLASS_NODE)) return;
    const args = node.child(call.arguments) orelse return;
    const items = args.children.items;
    if (items.len == 0) return;
    const msg = t.atLoc(call.message_loc) orelse return;
    const last = items[items.len - 1];
    const flag = last.kind == c.PM_TRUE_NODE or last.kind == c.PM_FALSE_NODE;
    if (flag and items.len != 2) return;
    msg.text = if (last.kind == c.PM_TRUE_NODE) "attr_accessor" else "attr_reader";
    if (flag) {
        const tok = last.firstLive() orelse return;
        if (tok.previous()) |comma| comma.remove();
        tok.remove();
    }
    t.changed(node);
}

/// `not x` → `!x`; `not a == b` → `a != b`.
fn notKeyword(t: *Tree, node: *Node) !void {
    const call = as(c.pm_call_node_t, node);
    if (!eql(node.value, "!")) return;
    const msg = t.atLoc(call.message_loc) orelse return;
    if (!eql(msg.text, "not")) return;
    const r = node.child(call.receiver) orelse return;
    const a = t.arena;
    if (call.opening_loc.length != 0) {
        msg.text = "!";
        if (msg.after()) |open| open.gap = "";
        t.changed(node);
        return;
    }
    if (r.kind == c.PM_CALL_NODE and (eql(r.value, "==") or eql(r.value, "!="))) {
        const rc = as(c.pm_call_node_t, r);
        const op = t.atLoc(rc.message_loc) orelse return;
        if (try t.textOf(r) == null) return;
        op.text = if (eql(r.value, "==")) "!=" else "==";
        msg.remove();
        if (r.firstLive()) |first| first.gap = msg.gap;
        t.changed(node);
        return;
    }
    const text = try t.textOf(r) orelse return;
    // A command, `not a.b c`, reads the same after `!`.
    const command = r.kind == c.PM_CALL_NODE and as(c.pm_call_node_t, r).opening_loc.length == 0 and as(c.pm_call_node_t, r).arguments != null and
        r.value.len > 0 and std.ascii.isAlphabetic(r.value[0]);
    _ = t.rewrite(node, if (primary(r) or command) try std.mem.concat(a, u8, &.{ "!", text }) else try std.mem.concat(a, u8, &.{ "!(", text, ")" }));
}

fn blockParamCount(t: *Tree, block: *Node) ?usize {
    const b = as(c.pm_block_node_t, block);
    const params = block.child(b.parameters) orelse return 0;
    switch (params.kind) {
        c.PM_NUMBERED_PARAMETERS_NODE => return as(c.pm_numbered_parameters_node_t, params).maximum,
        c.PM_IT_PARAMETERS_NODE => return 1,
        c.PM_BLOCK_PARAMETERS_NODE => {
            const inner = params.child(as(c.pm_block_parameters_node_t, params).parameters) orelse return 0;
            const ps = as(c.pm_parameters_node_t, inner);
            if (ps.optionals.size != 0 or ps.rest != null or ps.posts.size != 0 or ps.keywords.size != 0 or ps.keyword_rest != null or ps.block != null) return null;
            _ = t;
            return ps.requireds.size;
        },
        else => return null,
    }
}

/// `each_with_index { |x| }` → `each { |x| }`, the index unused.
fn redundantWithIndex(t: *Tree, node: *Node) void {
    const call = as(c.pm_call_node_t, node);
    if (call.arguments != null) return;
    const block = node.child(call.block) orelse return;
    if (block.kind != c.PM_BLOCK_NODE) return;
    if ((blockParamCount(t, block) orelse return) != 1) return;
    const msg = t.atLoc(call.message_loc) orelse return;
    if (eql(node.value, "each_with_index")) {
        msg.text = "each";
    } else if (eql(node.value, "with_index")) {
        const r = node.child(call.receiver) orelse return;
        if (r.kind != c.PM_CALL_NODE or as(c.pm_call_node_t, r).block != null) return;
        if (!eql(r.value, "each") and !eql(r.value, "each_with_object")) return;
        const dot = t.atLoc(call.call_operator_loc) orelse return;
        dot.remove();
        msg.remove();
    } else return;
    t.changed(node);
}

/// `"a".to_s` → `"a"`, and `x.to_s.to_s` → `x.to_s`.
fn redundantConversion(t: *Tree, node: *Node) void {
    const call = as(c.pm_call_node_t, node);
    if (call.arguments != null or call.block != null or call.opening_loc.length != 0) return;
    const r = node.child(call.receiver) orelse return;
    const dot = t.atLoc(call.call_operator_loc) orelse return;
    if (!eql(dot.text, ".")) return;
    const name = node.value;
    const kind: c.pm_node_type_t = if (eql(name, "to_s")) c.PM_STRING_NODE else if (eql(name, "to_sym")) c.PM_SYMBOL_NODE else if (eql(name, "to_i")) c.PM_INTEGER_NODE else if (eql(name, "to_f")) c.PM_FLOAT_NODE else if (eql(name, "to_a")) c.PM_ARRAY_NODE else if (eql(name, "to_h")) c.PM_HASH_NODE else return;
    const same = r.kind == kind or (kind == c.PM_STRING_NODE and r.kind == c.PM_INTERPOLATED_STRING_NODE) or
        (r.kind == c.PM_CALL_NODE and eql(r.value, name) and as(c.pm_call_node_t, r).arguments == null and as(c.pm_call_node_t, r).block == null);
    if (!same) return;
    if (r.kind == c.PM_STRING_NODE and t.holdsHeredoc(r)) return;
    const msg = t.atLoc(call.message_loc) orelse return;
    dot.remove();
    msg.remove();
    t.changed(node);
}

fn singleArg(node: *const Node) ?*Node {
    const call = as(c.pm_call_node_t, node);
    const args = node.child(call.arguments) orelse return null;
    if (args.children.items.len != 1) return null;
    return args.children.items[0];
}

fn plainCall(node: ?*const Node, name: []const u8) ?*Node {
    const n = node orelse return null;
    if (n.kind != c.PM_CALL_NODE or !eql(n.value, name)) return null;
    if (as(c.pm_call_node_t, n).block != null) return null;
    return @constCast(n);
}

/// `Dir.children(d).empty?` → `Dir.empty?(d)`.
fn dirEmpty(t: *Tree, node: *Node) !void {
    const call = as(c.pm_call_node_t, node);
    if (call.block != null) return;
    const inner = if (eql(node.value, "empty?") and call.arguments == null)
        plainCall(node.child(call.receiver), "children")
    else if (eql(node.value, "none?") and call.arguments == null)
        plainCall(node.child(call.receiver), "each_child")
    else if (eql(node.value, "==")) blk: {
        const two = singleArg(node) orelse return;
        if (two.kind != c.PM_INTEGER_NODE or !eql(two.value, "2")) return;
        const size = plainCall(node.child(call.receiver), "size") orelse return;
        break :blk plainCall(size.child(as(c.pm_call_node_t, size).receiver), "entries");
    } else return;
    const dir = inner orelse return;
    if (!constNamed(dir.child(as(c.pm_call_node_t, dir).receiver), "Dir")) return;
    const arg = singleArg(dir) orelse return;
    const text = try t.textOf(arg) orelse return;
    _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ "Dir.empty?(", text, ")" }));
}

/// `s.unpack("H*")[0]` → `s.unpack1("H*")`.
fn unpackFirst(t: *Tree, node: *Node) !void {
    const call = as(c.pm_call_node_t, node);
    if (call.block != null) return;
    if (eql(node.value, "first")) {
        if (call.arguments != null) return;
    } else if (eql(node.value, "[]") or eql(node.value, "slice") or eql(node.value, "at")) {
        const i = singleArg(node) orelse return;
        if (i.kind != c.PM_INTEGER_NODE or !eql(i.value, "0")) return;
    } else return;
    const unpack = plainCall(node.child(call.receiver), "unpack") orelse return;
    const uc = as(c.pm_call_node_t, unpack);
    if (uc.opening_loc.length == 0) return;
    const recv = try t.textOf(unpack.child(uc.receiver) orelse return) orelse return;
    const fmt_ = try t.textOf(singleArg(unpack) orelse return) orelse return;
    const dot = locText(t, uc.call_operator_loc);
    _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ recv, dot, "unpack1(", fmt_, ")" }));
}

fn locText(t: *const Tree, loc: c.pm_location_t) []const u8 {
    return t.src[loc.start..][0..loc.length];
}

/// `x != nil` → `!x.nil?`.
fn nonNilCheck(t: *Tree, node: *Node) !void {
    const call = as(c.pm_call_node_t, node);
    if (!eql(node.value, "!=") or call.call_operator_loc.length != 0) return;
    const n = singleArg(node) orelse return;
    if (n.kind != c.PM_NIL_NODE) return;
    const r = node.child(call.receiver) orelse return;
    if (!primary(r)) return;
    // A predicate method's answer stays as it is.
    if (node.parent) |st| if (st.kind == c.PM_STATEMENTS_NODE and st.children.items[st.children.items.len - 1] == node) {
        if (st.parent) |def| if (def.kind == c.PM_DEF_NODE and def.value.len > 0 and def.value[def.value.len - 1] == '?') return;
    };
    const recv = try t.textOf(r) orelse return;
    _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ "!", recv, ".nil?" }));
}

/// `caller[0]` → `caller(1..1).first`.
fn callerRange(t: *Tree, node: *Node) !void {
    const call = as(c.pm_call_node_t, node);
    if (call.block != null) return;
    var n: i64 = 0;
    if (eql(node.value, "[]")) {
        n = intLiteral(singleArg(node) orelse return) orelse return;
    } else if (!eql(node.value, "first") or call.arguments != null) return;
    const r = node.child(call.receiver) orelse return;
    if (r.kind != c.PM_CALL_NODE or (!eql(r.value, "caller") and !eql(r.value, "caller_locations"))) return;
    const rc = as(c.pm_call_node_t, r);
    if (rc.receiver != null or rc.block != null) return;
    var m: i64 = 1;
    if (rc.arguments != null) m = intLiteral(singleArg(r) orelse return) orelse return;
    const k = m + n;
    _ = t.rewrite(node, try std.fmt.allocPrint(t.arena, "{s}({d}..{d}).first", .{ r.value, k, k }));
}

/// `File.expand_path(File.dirname(__FILE__))` → `__dir__`.
fn dirConstant(t: *Tree, node: *Node) !void {
    const call = as(c.pm_call_node_t, node);
    if (!constNamed(node.child(call.receiver), "File") or call.opening_loc.length == 0) return;
    const inner_name = if (eql(node.value, "expand_path")) "dirname" else if (eql(node.value, "dirname")) "realpath" else return;
    const inner = plainCall(singleArg(node), inner_name) orelse return;
    if (!constNamed(inner.child(as(c.pm_call_node_t, inner).receiver), "File")) return;
    const file = singleArg(inner) orelse return;
    if (file.kind != c.PM_SOURCE_FILE_NODE) return;
    _ = t.rewrite(node, "__dir__");
}

/// `File.open(p, "w") { |f| f.write(<<~X) }` → `File.write(p, <<~X)`, by
/// tokens: the heredoc's body stays where it is.
fn heredocWrite(t: *Tree, node: *Node, path: *Node, data: *Node, block: *Node, m: []const u8) !void {
    const call = as(c.pm_call_node_t, node);
    const path_last = path.lastLive() orelse return;
    const data_first = data.firstLive() orelse return;
    const data_last = data.lastLive() orelse return;
    const end = t.atLoc(as(c.pm_block_node_t, block).closing_loc) orelse return;
    if (!eql(end.text, "end")) return;
    const after = end.after();
    if (after) |a| if (!a.isNewline()) return;
    // Only heredocs the data opens, on its last line.
    var bodies: std.ArrayList(*const Node) = .empty;
    for (t.heredocs) |h| {
        if (h.start >= node.start and h.start < node.end) {
            if (h.start < data.start or h.start >= data.end or h.body_start < data_last.pos) return;
            try bodies.append(t.arena, h);
        }
    }
    const inBody = struct {
        fn f(list: []const *const Node, tok: *const Token) bool {
            for (list) |h| if (tok.pos >= h.body_start and tok.pos < h.body_end) return true;
            return false;
        }
    }.f;
    var y = path_last.next;
    while (y) |z| : (y = z.next) {
        if (z == data_first) break;
        if (!z.deleted and z.kind == c.PM_TOKEN_COMMENT) return;
    }
    y = data_last.next;
    while (y) |z| : (y = z.next) {
        if (!z.deleted and z.kind == c.PM_TOKEN_COMMENT and !inBody(bodies.items, z)) return;
        if (z == end) break;
    }
    const msg = t.atLoc(call.message_loc) orelse return;
    msg.text = m;
    y = path_last.next;
    while (y) |z| : (y = z.next) {
        if (z == data_first) break;
        if (!z.deleted) z.remove();
    }
    _ = try t.insertAfter(path_last, c.PM_TOKEN_COMMA, ",", "");
    data_first.gap = " ";
    var kept_newline = false;
    y = data_last.next;
    while (y) |z| : (y = z.next) {
        if (!z.deleted and !inBody(bodies.items, z)) {
            if (!kept_newline and z.isNewline()) {
                kept_newline = true;
            } else z.remove();
        }
        if (z == end) break;
    }
    if (after) |a| a.remove();
    // `--tlo` may have taken the parentheses already.
    const bare = if (t.atLoc(call.opening_loc)) |open| open.deleted else false;
    if (!bare) _ = try t.insertAfter(data_last, c.PM_TOKEN_PARENTHESIS_RIGHT, ")", "");
    if (call.opening_loc.length == 0) {
        _ = try t.insertAfter(msg, c.PM_TOKEN_PARENTHESIS_LEFT, "(", "");
        if (path.firstLive()) |pf| pf.gap = "";
    }
    t.changed(node);
}

fn dropCall(t: *Tree, node: *Node) void {
    const call = as(c.pm_call_node_t, node);
    const dot = t.atLoc(call.call_operator_loc) orelse return;
    if (!eql(dot.text, ".")) return;
    dot.remove();
    (t.atLoc(call.message_loc) orelse return).remove();
    if (t.atLoc(call.opening_loc)) |o| o.remove();
    if (t.atLoc(call.closing_loc)) |cl| cl.remove();
    t.changed(node);
}

fn immutable(t: *const Tree, node: *const Node) bool {
    return switch (node.kind) {
        c.PM_INTEGER_NODE, c.PM_FLOAT_NODE, c.PM_RATIONAL_NODE, c.PM_IMAGINARY_NODE, c.PM_SYMBOL_NODE, c.PM_NIL_NODE, c.PM_TRUE_NODE, c.PM_FALSE_NODE => true,
        // Regexp literals are frozen.
        c.PM_REGULAR_EXPRESSION_NODE, c.PM_INTERPOLATED_REGULAR_EXPRESSION_NODE => true,
        // Ranges are frozen, whatever their ends.
        c.PM_RANGE_NODE => true,
        c.PM_PARENTHESES_NODE => blk: {
            const st = if (node.children.items.len == 1) node.children.items[0] else break :blk false;
            break :blk st.children.items.len == 1 and immutable(t, st.children.items[0]);
        },
        // Frozen already under the magic comment.
        c.PM_STRING_NODE => node.flags & c.PM_STRING_FLAGS_FROZEN != 0,
        else => false,
    };
}

/// `1.freeze`, `:a.freeze`, `"s".freeze` under the magic comment → no `freeze`.
fn redundantFreeze(t: *Tree, node: *Node) void {
    const call = as(c.pm_call_node_t, node);
    if (!eql(node.value, "freeze") or call.arguments != null or call.block != null) return;
    const r = node.child(call.receiver) orelse return;
    if (!immutable(t, r)) return;
    dropCall(t, node);
}

/// `puts x.to_s` → `puts x`.
fn printCoercion(t: *Tree, node: *Node) void {
    const call = as(c.pm_call_node_t, node);
    if (call.receiver != null or (!eql(node.value, "puts") and !eql(node.value, "print"))) return;
    const args = node.child(call.arguments) orelse return;
    for (args.children.items) |a| {
        if (a.kind != c.PM_CALL_NODE or !eql(a.value, "to_s")) continue;
        const ac = as(c.pm_call_node_t, a);
        if (ac.arguments != null or ac.block != null or ac.receiver == null) continue;
        dropCall(t, a);
    }
}

/// `m.bind(obj).call(x)` → `m.bind_call(obj, x)`.
fn bindCall(t: *Tree, node: *Node) !void {
    const call = as(c.pm_call_node_t, node);
    if (!eql(node.value, "call") or call.block != null) return;
    const bind = plainCall(node.child(call.receiver), "bind") orelse return;
    const bc = as(c.pm_call_node_t, bind);
    const obj = singleArg(bind) orelse return;
    const recv = try t.textOf(bind.child(bc.receiver) orelse return) orelse return;
    const o = try t.textOf(obj) orelse return;
    const rest = if (node.child(call.arguments)) |a| try t.textOf(a) orelse return else "";
    const sep: []const u8 = if (rest.len > 0) ", " else "";
    _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ recv, locText(t, bc.call_operator_loc), "bind_call(", o, sep, rest, ")" }));
}

/// `Concurrent.monotonic_time` → `Process.clock_gettime(Process::CLOCK_MONOTONIC)`.
fn monotonicTime(t: *Tree, node: *Node) !void {
    const call = as(c.pm_call_node_t, node);
    if (!eql(node.value, "monotonic_time") or call.block != null) return;
    if (!constNamed(node.child(call.receiver), "Concurrent")) return;
    var unit: []const u8 = "";
    if (node.child(call.arguments)) |args| {
        if (args.children.items.len != 1) return;
        unit = try std.mem.concat(t.arena, u8, &.{ ", ", try t.textOf(args.children.items[0]) orelse return });
    }
    _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ "Process.clock_gettime(Process::CLOCK_MONOTONIC", unit, ")" }));
}

/// `a.reverse.each` → `a.reverse_each`.
fn reverseEach(t: *Tree, node: *Node) void {
    const call = as(c.pm_call_node_t, node);
    if (!eql(node.value, "each") or call.arguments != null) return;
    const rev = plainCall(node.child(call.receiver), "reverse") orelse return;
    const rc = as(c.pm_call_node_t, rev);
    if (rc.arguments != null or rc.receiver == null) return;
    const dot = t.atLoc(call.call_operator_loc) orelse return;
    if (!eql(dot.text, ".")) return;
    const name = t.atLoc(rc.message_loc) orelse return;
    name.text = "reverse_each";
    dot.remove();
    (t.atLoc(call.message_loc) orelse return).remove();
    t.changed(node);
}

/// `a.map { … }.flatten(1)` → `a.flat_map { … }`.
fn flatMap(t: *Tree, node: *Node) !void {
    const call = as(c.pm_call_node_t, node);
    if (!eql(node.value, "flatten") or call.block != null) return;
    const one = singleArg(node) orelse return;
    if (one.kind != c.PM_INTEGER_NODE or !eql(one.value, "1")) return;
    const map = node.child(call.receiver) orelse return;
    if (map.kind != c.PM_CALL_NODE or (!eql(map.value, "map") and !eql(map.value, "collect"))) return;
    const mc = as(c.pm_call_node_t, map);
    const b = map.child(mc.block) orelse return;
    if (b.kind != c.PM_BLOCK_NODE or mc.arguments != null) return;
    const name = t.atLoc(mc.message_loc) orelse return;
    const dot = t.atLoc(call.call_operator_loc) orelse return;
    name.text = "flat_map";
    dot.remove();
    (t.atLoc(call.message_loc) orelse return).remove();
    if (t.atLoc(call.opening_loc)) |o| o.remove();
    one.firstLive().?.remove();
    if (t.atLoc(call.closing_loc)) |cl| cl.remove();
    t.changed(node);
}

/// `URI::Parser.new` → `URI::DEFAULT_PARSER`.
fn defaultParser(t: *Tree, node: *Node) !void {
    const call = as(c.pm_call_node_t, node);
    if (!eql(node.value, "new") or call.arguments != null or call.block != null) return;
    const r = node.child(call.receiver) orelse return;
    const text = try t.textOf(r) orelse return;
    if (!eql(text, "URI::Parser") and !eql(text, "::URI::Parser")) return;
    _ = t.rewrite(node, if (text[0] == ':') "::URI::DEFAULT_PARSER" else "URI::DEFAULT_PARSER");
}

/// `String.new "a#{b}"` → `"a#{b}"`: an interpolated string is new already.
fn stringNew(t: *Tree, node: *Node) !void {
    const call = as(c.pm_call_node_t, node);
    if (!eql(node.value, "new") or call.block != null) return;
    if (!constNamed(node.child(call.receiver), "String")) return;
    const arg = singleArg(node) orelse return;
    if (arg.kind != c.PM_INTERPOLATED_STRING_NODE) return;
    _ = t.rewrite(node, try t.textOf(arg) orelse return);
}

/// `a.reverse.first(2)` → `a.last(2).reverse`, `a.reverse.first` → `a.last`.
fn reverseFirst(t: *Tree, node: *Node) !void {
    const call = as(c.pm_call_node_t, node);
    if (!eql(node.value, "first") or call.block != null) return;
    const rev = plainCall(node.child(call.receiver), "reverse") orelse return;
    const rc = as(c.pm_call_node_t, rev);
    if (rc.arguments != null) return;
    const recv = try t.textOf(rev.child(rc.receiver) orelse return) orelse return;
    const dot = locText(t, rc.call_operator_loc);
    if (node.child(call.arguments)) |args| {
        const n = try t.textOf(args) orelse return;
        _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ recv, dot, "last(", n, ")", dot, "reverse" }));
    } else _ = t.rewrite(node, try std.mem.concat(t.arena, u8, &.{ recv, dot, "last" }));
}

/// `File.dirname(File.dirname(f))` → `File.dirname(f, 2)`.
fn nestedDirname(t: *Tree, node: *Node) !void {
    if (!eql(node.value, "dirname") or !constNamed(node.child(as(c.pm_call_node_t, node).receiver), "File")) return;
    // The outermost only.
    if (node.parent) |args| if (args.parent) |outer| if (outer.kind == c.PM_CALL_NODE and eql(outer.value, "dirname")) return;
    var levels: usize = 1;
    var inner = singleArg(node) orelse return;
    while (inner.kind == c.PM_CALL_NODE and eql(inner.value, "dirname") and constNamed(inner.child(as(c.pm_call_node_t, inner).receiver), "File")) {
        const ia = inner.child(as(c.pm_call_node_t, inner).arguments) orelse return;
        if (ia.children.items.len != 1) return;
        levels += 1;
        inner = ia.children.items[0];
    }
    if (levels < 2) return;
    const path = try t.textOf(inner) orelse return;
    _ = t.rewrite(node, try std.fmt.allocPrint(t.arena, "File.dirname({s}, {d})", .{ path, levels }));
}
