//! `zruby fmt`: Standard's Ruby style (github.com/standardrb/standard), or Rails's.
//!
//! The source becomes a tree (`tree.zig`) that keeps every token and the
//! whitespace before it. Style rules rewrite the tree, each rewrite one that means
//! the same program; layout rules decide the whitespace between tokens; then the
//! tree prints back to source. Printing a tree and parsing the result gives the
//! same tree, which the tests check.

const std = @import("std");
const tree = @import("tree.zig");
const printer = @import("print.zig");
const style = @import("style.zig");
const breaks = @import("breaks.zig");
const layout = @import("layout.zig");
const Rules = @import("rules.zig").Rules;

pub const Options = struct {
    style: Style = .standard,
    /// Aaron's style: parentheses go wherever Ruby lets them.
    tlo: bool = false,
};

pub const Style = enum {
    /// github.com/standardrb/standard
    standard,
    /// rubocop-rails-omakase, the style Rails apps use.
    rails,
    /// Rails's own `.rubocop.yml`, for working on the framework.
    rails_core,
};

pub const Error = error{ SyntaxError, OutOfMemory, ConflictingOptions, RewriteBroke, RewriteChanged };

/// `src` formatted, owned by the caller.
pub fn format(gpa: std.mem.Allocator, src: []const u8, options: Options) Error![]u8 {
    // Both Rails styles require the `def` parentheses `--tlo` removes.
    if (options.tlo and options.style != .standard) return error.ConflictingOptions;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var t = try tree.build(arena, src);
    defer t.deinit();
    var out: std.ArrayList(u8) = .empty;
    try rewrite(arena, &t, options, null);
    try printer.print(arena, &t, &out);
    return gpa.dupe(u8, out.items);
}

/// Print a rewrite that doesn't parse, when chasing a broken rule.
const debug_rewrites = false;

/// With `check`, a round's rebuild must parse back to the tree the round left,
/// what rules marked rewritten aside; the first difference lands in `check`.
fn rewrite(arena: std.mem.Allocator, t: *tree.Tree, options: Options, check: ?*?[2]*const tree.Node) !void {
    const rules = Rules.of(options);
    // Rules that rebuild structure, or break lines other rules look at, ask
    // for a rebuild: the tree is rebuilt from its print and the rules run
    // again, until none asks.
    var rounds: usize = 0;
    while (true) {
        try style.run(t, rules);
        try breaks.run(t, rules);
        if (!t.rebuild or rounds == 8) break;
        rounds += 1;
        t.settle();
        var out: std.ArrayList(u8) = .empty;
        try printer.print(arena, t, &out);
        // A rule's rewrite that doesn't parse is a formatter bug.
        const next = tree.build(arena, out.items) catch |err| switch (err) {
            error.SyntaxError => {
                if (debug_rewrites) std.debug.print("{s}\n", .{out.items});
                return error.RewriteBroke;
            },
            else => return err,
        };
        if (check) |d| if (tree.firstDifference(t.root, next.root)) |diff| {
            d.* = diff;
            return error.RewriteChanged;
        };
        t.deinit();
        t.* = next;
    }
    t.settle();
    try layout.run(t, rules);
}

/// The tests' check, for running over a corpus: formatting `src` prints a tree
/// whose reparse is the same tree. Null when it holds, else what differs.
pub fn verify(gpa: std.mem.Allocator, src: []const u8, options: Options) Error!?[]u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var t = try tree.build(arena, src);
    defer t.deinit();
    const comments = try commentsOf(arena, &t);
    var changed: ?[2]*const tree.Node = null;
    rewrite(arena, &t, options, &changed) catch |err| switch (err) {
        error.RewriteBroke => return try gpa.dupe(u8, "a rule rewrote the code into something that doesn't parse"),
        error.RewriteChanged => return try differ(gpa, "a round's rewrites changed the tree", changed.?),
        else => return err,
    };
    var out: std.ArrayList(u8) = .empty;
    try printer.print(arena, &t, &out);
    var again = tree.build(arena, out.items) catch |err| switch (err) {
        error.SyntaxError => return try gpa.dupe(u8, "the output doesn't parse"),
        else => return err,
    };
    defer again.deinit();
    // Every comment with something to say survives, wherever it moved.
    var left = try commentsOf(arena, &again);
    for (comments) |cm| {
        const i = for (left, 0..) |x, i| {
            if (std.mem.eql(u8, x, cm)) break i;
        } else return try std.fmt.allocPrint(gpa, "a comment went missing: {s}", .{cm});
        left[i] = "";
    }
    const d = tree.firstDifference(t.root, again.root) orelse return null;
    return try differ(gpa, "trees differ", d);
}

/// The text of each comment, its `#` and spacing aside; empty ones are left
/// out, a rule removing those.
fn commentsOf(arena: std.mem.Allocator, t: *const tree.Tree) ![][]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var tok = t.head;
    while (tok) |x| : (tok = x.next) {
        if (x.deleted or x.kind != @import("prism_c").PM_TOKEN_COMMENT) continue;
        const text = std.mem.trim(u8, std.mem.trimStart(u8, x.text, "#"), " \t\r\n");
        // A rule takes `# encoding: utf-8` away, from a `-*-` line too.
        if (std.ascii.findIgnoreCase(text, "coding") != null and std.ascii.findIgnoreCase(text, "utf-8") != null and (text.len < 40 or std.mem.startsWith(u8, text, "-*-"))) continue;
        if (text.len > 0) try list.append(arena, text);
    }
    return list.items;
}

fn differ(gpa: std.mem.Allocator, what: []const u8, d: [2]*const tree.Node) ![]u8 {
    return try std.fmt.allocPrint(gpa, "{s} at offset {d}: kind {d} flags {x} \"{s}\" {d} children vs kind {d} flags {x} \"{s}\" {d} children", .{
        what,
        d[0].start,
        d[0].kind,
        d[0].flags,
        d[0].value,
        d[0].children.items.len,
        d[1].kind,
        d[1].flags,
        d[1].value,
        d[1].children.items.len,
    });
}

// --- Tests ----------------------------------------------------------------------

const testing = std.testing;
const core: Options = .{ .style = .rails_core };
const omakase: Options = .{ .style = .rails };

/// Printing `src`'s tree gives `src` back, and parsing that gives the same tree.
fn expectRoundTrip(src: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t = try tree.build(arena, src);
    defer t.deinit();
    var out: std.ArrayList(u8) = .empty;
    try printer.print(arena, &t, &out);
    try testing.expectEqualStrings(src, out.items);
    var again = try tree.build(arena, out.items);
    defer again.deinit();
    try testing.expect(tree.same(t.root, again.root));
}

test "a tree prints back to its source" {
    try expectRoundTrip("a = 1 # c\n\n\n# own\nb = <<~E\n  x #{y}\nE\n=begin\ndoc\n=end\nc \\\n  2\n");
    try expectRoundTrip("foo(<<~A, <<~B, x)\n  a\nA\n  b\nB\nbar\n__END__\ndata  \n");
    try expectRoundTrip("class Foo < Bar\n  def baz(a, b = 1, *c, d:, &e)\n    [1, 2].map { |x| x * 2 }\n  end\nend\n");
    try expectRoundTrip("");
    try expectRoundTrip("x");
}

test "a syntax error is reported" {
    try testing.expectError(error.SyntaxError, format(testing.allocator, "def (", .{}));
}

test "a heredoc's body belongs to its string, not the call around it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var t = try tree.build(arena_state.allocator(), "foo(<<~A, x)\n  body\nA\n");
    defer t.deinit();
    // program > statements > call > arguments > string
    const call = t.root.children.items[0].children.items[0];
    const args = call.children.items[0];
    const str = args.children.items[0];
    const c = @import("prism_c");
    try testing.expectEqual(@as(c.pm_node_type_t, c.PM_STRING_NODE), str.kind);
    var texts: std.ArrayList(u8) = .empty;
    for (str.tokens.items) |tok| try texts.appendSlice(arena_state.allocator(), tok.text);
    try testing.expectEqualStrings("<<~A  body\nA\n", texts.items);
}

test "nodes reach their Prism node's comments" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src = "x = 1 # note\n";
    var t = try tree.build(arena, src);
    defer t.deinit();
    // program > statements > assignment, which owns the comment after it.
    const assign = t.root.children.items[0].children.items[0];
    var found: std.ArrayList(@import("prism_c").pm_location_t) = .empty;
    try t.comments(assign, &found);
    try testing.expectEqual(@as(usize, 1), found.items.len);
    try testing.expectEqualStrings("# note", src[found.items[0].start..][0..found.items[0].length]);
}

/// Formatting `src` gives `want`, and the output parses back to the tree the
/// rules made.
fn expectFormat(options: Options, src: []const u8, want: []const u8) !void {
    const got = try format(testing.allocator, src, options);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
    if (try verify(testing.allocator, src, options)) |msg| {
        defer testing.allocator.free(msg);
        std.debug.print("verify: {s}\n", .{msg});
        return error.TestUnexpectedResult;
    }
}

test "trailing whitespace goes, except in literals" {
    try expectFormat(.{}, "x = 1   \n  \n# c  \nfoo <<~E  \n  a  \nE\n=begin\nd  \n=end\np(x)\n", "x = 1\n\n# c\nfoo <<~E\n  a  \nE\n# d\np(x)\n");
    try expectFormat(.{}, "y = \"a  \nb\"\np(y)\n", "y = \"a  \nb\"\np(y)\n");
    try expectFormat(.{}, "x\n__END__\nd  \n\n", "x\n__END__\nd  \n\n");
}

test "one newline ends the file" {
    try expectFormat(.{}, "x", "x\n");
    try expectFormat(.{}, "x # c", "x # c\n");
    try expectFormat(.{}, "x\n\n\n", "x\n");
    try expectFormat(.{}, "x\n  \n", "x\n");
    try expectFormat(.{}, "", "");
    try expectFormat(.{}, "foo <<~E\n  a\nE\n\n", "foo <<~E\n  a\nE\n");
}

test "empty parentheses go from defs and calls" {
    try expectFormat(.{}, "def foo()\nend\n", "def foo\nend\n");
    try expectFormat(omakase, "def foo() = 1\ndef bar(); end\ndef baz() end\n", "def foo = 1\ndef bar; end\ndef baz() end\n");
    try expectFormat(.{}, "foo()\nx.bar()\n", "foo\nx.bar\n");
    try expectFormat(.{}, "foo = 1\nfoo()\nFoo()\nx.()\np(foo)\n", "foo = 1\nfoo()\nFoo()\nx.call\np(foo)\n");
    try expectFormat(.{ .style = .rails }, "foo()\n", "foo()\n");
}

test "spacing around commas, colons, semicolons, comments and keywords" {
    try expectFormat(core, "foo(a ,b)\nh = { a:1 }\nx = 1;y\n#c\nx = 1#d\n", "# frozen_string_literal: true\n\nfoo(a, b)\nh = { a: 1 }\nx = 1; y\n# c\nx = 1 # d\n");
    try expectFormat(core, "#!/usr/bin/env ruby\n# frozen_string_literal: true\n#++\n###\nx\n", "#!/usr/bin/env ruby\n# frozen_string_literal: true\n\n#++\n###\nx\n");
    try expectFormat(omakase, "if(x)then y end\nx=1if y\nfoo do|x|end\nloop { break(1) }\n", "if (x) then y end\nx=1 if y\nfoo do |x|end\nloop { break(1) }\n");
}

test "spacing around operators keeps alignment" {
    try expectFormat(core, "x=y+z\na = b ** c\nfoo  = 1\nbar  = 2\nh = { \"a\" =>  1 }\n", "# frozen_string_literal: true\n\nx = y + z\na = b**c\nfoo  = 1\nbar  = 2\nh = { \"a\" =>  1 }\n");
    try expectFormat(core, "def a\n  foo  = 1\n  bar = 2\nend\n", "# frozen_string_literal: true\n\ndef a\n  foo = 1\n  bar = 2\nend\n");
}

test "spacing inside brackets, braces and parens" {
    try expectFormat(omakase, "x = [1, 2]\ny = [ ]\nh = {a: 1}\nfoo {|x| x}\nfoo {}\nfoo( a )\nl = -> (x) { x }\nh[ :k ]\nw = %w[a  b]\n", "x = [ 1, 2 ]\ny = []\nh = { a: 1 }\nfoo { |x| x }\nfoo { }\nfoo(a)\nl = ->(x) { x }\nh[:k]\nw = %w[a b]\n");
    try expectFormat(.{}, "x = [ 1, 2 ]\nh = { a: 1 }\nfoo { }\nfoo { | a | a}\np(x, h)\n", "x = [1, 2]\nh = {a: 1}\nfoo {}\nfoo { |a| a }\np(x, h)\n");
}

test "blank lines around bodies and access modifiers" {
    try expectFormat(core, "class A\n\n  def a; end\n  private\n\n  def b; end\n\nend\n", "# frozen_string_literal: true\n\nclass A\n  def a; end\n\n  private\n    def b; end\nend\n");
    try expectFormat(.{}, "class A\n  def a; end\n  private\n  def b; end\nend\nx = 1\n\n\n\ny = 2\np(x, y)\n", "class A\n  def a\n  end\n\n  private\n\n  def b\n  end\nend\nx = 1\n\ny = 2\np(x, y)\n");
}

test "indentation of bodies, ends and comments" {
    try expectFormat(core, "class A\n    def a\n   x\n      end\nend\n", "# frozen_string_literal: true\n\nclass A\n  def a\n    x\n  end\nend\n");
    try expectFormat(core, "x = if y\n      1\n    else\n      2\n    end\n", "# frozen_string_literal: true\n\nx = if y\n      1\n    else\n      2\n    end\n");
    try expectFormat(core, "foo do\n    # c\n  bar\n    end\n", "# frozen_string_literal: true\n\nfoo do\n  # c\n  bar\nend\n");
    try expectFormat(core, "foo(a,\n    b\n      )\n", "# frozen_string_literal: true\n\nfoo(a,\n    b\n   )\n");
    try expectFormat(omakase, "case x\n  when 1\n    y\nend\n", "case x\nwhen 1\n    y\nend\n");
    try expectFormat(core, "x = <<~E\n  a\n    E\n\tfoo\n", "# frozen_string_literal: true\n\nx = <<~E\n  a\nE\nfoo\n");
    try expectFormat(core, "\tdef a\n\t  1\n\t  end\n", "  # frozen_string_literal: true\n\n  def a\n    1\n  end\n");
}

test "style rewrites" {
    try expectFormat(omakase, "x = 'a'\ny = 'it\\'s'\nz = 'a\"b'\nh = { :a => 1, :\"a-b\" => 2 }\nif (x)\n  y\nend\nFoo::bar\ndef foo a\nend\nx = 1;\n", "x = \"a\"\ny = \"it's\"\nz = 'a\"b'\nh = { a: 1, \"a-b\": 2 }\nif x\n  y\nend\nFoo.bar\ndef foo(a)\nend\nx = 1\n");
    try expectFormat(core, "if a or b and not c\nend\nif foo a and b\nend\np %q(a)\n", "# frozen_string_literal: true\n\nif (a || b) && (not c)\nend\nif foo(a) && b\nend\np \"a\"\n");
    try expectFormat(omakase, "a = %w(x y)\nr = %r(a/b)\nl = ->x { x }\nfoo(a, b,)\ndef f\n  if x\n    return 1\n  else\n    return 2\n  end\nend\n", "a = %w[x y]\nr = %r{a/b}\nl = ->(x) { x }\nfoo(a, b)\ndef f\n  if x\n    1\n  else\n    2\n  end\nend\n");
    try expectFormat(.{}, "h = {a: 1, \"b\" => 2}\nx = 1; y = 2\ndef f\n  return 1, 2\nend\np(h, x, y)\n", "h = {:a => 1, \"b\" => 2}\nx = 1\ny = 2\ndef f\n  [1, 2]\nend\np(h, x, y)\n");
}

test "--tlo drops the parentheses Ruby doesn't need" {
    try expectFormat(.{ .tlo = true }, "def foo(a, b = 1)\n  bar(a)\n  x = baz(a)\n  puts(-1)\n  Integer(x)\n  each(a) { }\nend\ndef q(*)\nend\n", "# frozen_string_literal: true\n\ndef foo a, b = 1\n  bar a\n  x = baz(a)\n  puts(-1)\n  Integer(x)\n  each(a) {}\nend\n\ndef q(*)\nend\n");
}

test "Standard: tight spacing and blank lines" {
    try expectFormat(.{}, "\n\n  def foo (a)\nend\ny = ! x\nz = a . b\nr = 1 .. 2\ns = \"#{ x }\"\nv = %w( a b )\nt = 1 +\\\n  2\np(y, z, r, s, v, t)\n", "def foo(a)\nend\ny = !x\nz = a.b\nr = 1..2\ns = \"#{x}\"\nv = %w[a b]\nt = 1 +\n  2\np(y, z, r, s, v, t)\n");
    try expectFormat(.{}, "begin\n\n  x\n\nrescue\n\n  y\nend\nfoo(\n  a,\n\n  b\n)\nclass A\n  include B\n  def x; end\nend\n", "begin\n  x\nrescue\n  y\nend\nfoo(\n  a,\n  b\n)\nclass A\n  include B\n\n  def x\n  end\nend\n");
}

test "Standard: line breaks" {
    try expectFormat(.{}, "#\nx = 1 #\nif\n  x\nthen y end\nfoo do |x| y\n  z end\np(x)\n", "x = 1\nif x\nthen y end\nfoo do |x|\n  y\n  z\nend\np(x)\n");
    try expectFormat(.{}, "def save; @id = 1; @post_id = 1 end\nfoo { @t = 1; render }\n", "def save\n  @id = 1\n  @post_id = 1\nend\nfoo {\n  @t = 1\n  render\n}\n");
    try expectFormat(.{}, "x = [1,\n  2\n]\ny = [\n  1,\n  2]\nq = foo.\n  bar\np(x, y, q)\n", "x = [1,\n  2]\ny = [\n  1,\n  2\n]\nq = foo\n  .bar\np(x, y, q)\n");
}

test "Standard: continuation lines" {
    try expectFormat(.{}, "foo(a,\n    b)\nx = [1,\n     2]\nh = {a: 1,\n  b: 2}\nq = foo\n      .bar\nr = a +\n      b\ns =\n      1\ndef n(a,\n      b)\nend\nif a &&\nb\n  1\nend\np(x, h, q, r, s)\n", "foo(a,\n  b)\nx = [1,\n  2]\nh = {a: 1,\n     b: 2}\nq = foo\n  .bar\nr = a +\n  b\ns =\n  1\ndef n(a,\n  b)\nend\nif a &&\n    b\n  1\nend\np(x, h, q, r, s)\n");
}

test "Standard: heredoc bodies" {
    try expectFormat(.{}, "def a\n  x = <<-E\nfoo\n  bar\nE\n  y = <<~E\n        z\n  E\n  w = <<-E\n    kept\n  E\n  p(x, y, w)\nend\n", "def a\n  x = <<~E\n    foo\n      bar\n  E\n  y = <<~E\n    z\n  E\n  w = <<-E\n    kept\n  E\n  p(x, y, w)\nend\n");
}

test "Standard: conditionals, begins and calls" {
    try expectFormat(.{}, "x = if a then b else c end\ny = unless a; b; else c; end\nz = if m.k? c then m[c] else c end\nw = if a then b elsif d then e else c end\np x, y, z, w\n", "x = a ? b : c\ny = a ? c : b\nz = m.k?(c) ? m[c] : c\nw = if a\n  b\nelsif d\n  e\nelse\n  c\nend\np x, y, z, w\n");
    try expectFormat(.{}, "def m\n  if false\n    a\n  else\n    b\n  end\n  x if y if z\n  if x\n    begin\n      y\n    end\n  end\nend\n", "def m\n  b\n  if z\n    x if y\n  end\n  if x\n\n    y\n\n  end\nend\n");
    try expectFormat(.{}, "def g\n  @g ||= (\n    a\n    b\n  )\nend\nWhen /^x$/ do\nend\na.sort { |x, y| y <=> x }\nb = (0..n).freeze\nc = ((@te)) - 1\nd = (-1) ** 2\np b, c, d\n", "def g\n  @g ||= begin\n    a\n    b\n  end\nend\nWhen(/^x$/) do\nend\na.sort.reverse\nb = (0..n)\nc = @te - 1\nd = (-1)**2\np b, c, d\n");
    // A comment between a call's parts keeps a rewrite from dropping it.
    try expectFormat(.{}, "x = a.last.  # note\n  gsub(\"a\", \"\")\nbegin\n  y\nrescue ::StandardError\nend\np x\n", "x = a.last  # note\n  .delete(\"a\")\nbegin\n  y\nrescue\nend\np x\n");
}

test "Standard: style rewrites" {
    // `split(" ")` splits on whitespace runs: `/ /` stays.
    try expectFormat(.{}, "a.split(/ /)\nb.split(/,/)\n", "a.split(/ /)\nb.split(\",\")\n");
    // RuboCop 1.91 made `routing (/re/i => :x)`, a syntax error; 1.92.1 agrees with us.
    try expectFormat(.{}, "routing (/^r@/i) => :replies\nfoo (a) => 1\nx.foo (-1) => 1, b: 2\n", "routing(/^r@/i => :replies)\nfoo a => 1\nx.foo(-1 => 1, :b => 2)\n");
    try expectFormat(.{}, "class A\n  def a; 1; end\n  alias f a\n  alias $new $old\nend\n", "class A\n  def a\n    1\n  end\n  alias_method :f, :a\n  alias $new $old\nend\n");
    try expectFormat(.{}, "x = \"#{'a'}\"\ny = \"a\\'b\\-c\"\nw = %Q(a)\nn = 0755\ns = :'foo'\np(x, y, w, n, s)\n", "x = \"a\"\ny = \"a'b-c\"\nw = %(a)\nn = 0o755\ns = :foo\np(x, y, w, n, s)\n");
    try expectFormat(.{}, "foo rescue nil\nt = a > b ? a : b\nt3 = (a) ? b : c\nif a\n  x = 1\nelse\n  x = 2\nend\np(t, t3, x)\n", "begin\n  foo\nrescue\n  nil\nend\nt = (a > b) ? a : b\nt3 = a ? b : c\nx = if a\n  1\nelse\n  2\nend\np(t, t3, x)\n");
    try expectFormat(.{}, "class B\n  def m\n    self.foo\n    self.bar = 1\n    self.class\n    self[1]\n  end\nend\n", "class B\n  def m\n    foo\n    self.bar = 1\n    self.class\n    self[1]\n  end\nend\n");
}

