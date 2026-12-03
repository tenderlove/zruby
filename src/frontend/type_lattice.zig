const std = @import("std");
const ir = @import("ir.zig");
const Insn = ir.InstructionListNode;
const BasicBlock = @import("basic_block.zig").BasicBlock;
const object = @import("../object.zig");
const Layout = object.Layout;
const Value = @import("../value.zig").Value;
const rbs = @import("rbs_signatures");
const primitive = @import("../primitive.zig");
const DominatorTree = @import("dominators.zig").DominatorTree;

/// `Atom` and `TypeSet` live in `object.zig`, beside the `Layout` they
/// generalize: `ir.zig` carries a `TypeSet` in a `guardtype` and the
/// interpreter checks one against `Value.atomOf`, so the runtime needs them too.
pub const Atom = object.Atom;
pub const TypeSet = object.TypeSet;
const Atoms = object.Atoms;

/// The `Atom` a runtime `Layout` maps to, or `null` when the lattice has no
/// element for it. Only heap layouts the lattice can prove or refute appear here.
fn atomForLayout(layout: Layout) ?Atom {
    return switch (layout) {
        .bignum => .bignum,
        .string => .string,
        .array => .array,
        .hash => .hash,
        .class => .class,
        .module => .module,
        .object => .object,
        .exception => .exception,
        .data => .data,
        .io => .io,
        .cref => .cref,
        .block => .block,
        else => null,
    };
}

pub const ReturnRule = struct {
    /// The class a static call binds to, which is the only kind of call a rule types.
    class: []const u8,
    name: []const u8,
    /// Arguments the overload requires, and the most it accepts — null for a
    /// `*rest` parameter.
    min_arity: u8,
    max_arity: ?u8,
    /// What each positional parameter accepts, ⊤ where the lattice can't say.
    required: []const TypeSet = &.{},
    optional: []const TypeSet = &.{},
    rest: TypeSet = .top,
    trailing: []const TypeSet = &.{},
    result: TypeSet,

    fn accepts(self: ReturnRule, argc: usize) bool {
        if (argc < self.min_arity) return false;
        if (self.max_arity) |max| if (argc > max) return false;
        return true;
    }

    /// The parameter argument `i` of `argc` binds to.
    fn param(self: ReturnRule, argc: usize, i: usize) TypeSet {
        const lead = self.required.len;
        const tail = self.trailing.len;
        if (i < lead) return self.required[i];
        if (i + tail >= argc) {
            const at = i + tail - argc;
            return if (at < tail) self.trailing[at] else .top;
        }
        const opt = i - lead;
        return if (opt < self.optional.len) self.optional[opt] else self.rest;
    }
};

/// The most arguments `get` reads the types of. Past it an argument is ⊤.
const max_typed_args = 8;

pub const ReturnTable = struct {
    /// Sorted by name, so each name's overloads are one run.
    rules: []const ReturnRule,
    /// Where each name's run of `rules` starts and ends.
    by_name: std.StaticStringMap(Run),

    const Run = struct { start: u32, end: u32 };

    pub fn init(comptime unsorted: []const ReturnRule) ReturnTable {
        const sorted, const runs = comptime blk: {
            @setEvalBranchQuota(1_000_000);
            var rules = unsorted[0..unsorted.len].*;
            std.mem.sort(ReturnRule, &rules, {}, struct {
                fn lessThan(_: void, a: ReturnRule, b: ReturnRule) bool {
                    return std.mem.lessThan(u8, a.name, b.name);
                }
            }.lessThan);
            var kvs: [rules.len]struct { []const u8, Run } = undefined;
            var n: usize = 0;
            var start: usize = 0;
            for (rules, 0..) |r, i| {
                if (i + 1 == rules.len or !std.mem.eql(u8, rules[i + 1].name, r.name)) {
                    kvs[n] = .{ r.name, .{ .start = start, .end = i + 1 } };
                    n += 1;
                    start = i + 1;
                }
            }
            break :blk .{ rules, kvs[0..n].* };
        };
        return .{ .rules = &sorted, .by_name = .initComptime(runs) };
    }

    fn named(self: ReturnTable, name: []const u8) []const ReturnRule {
        const run = self.by_name.get(name) orelse return &.{};
        return self.rules[run.start..run.end];
    }

    /// What a call passing `argc` arguments returns, from the overloads it can
    /// reach. `args` are the types of the first of them; the rest are ⊤.
    ///
    /// Taking the first match would be unsound: `Array#*` is `(Integer) -> Array |
    /// (String) -> String`, two rules at one arity. The overloads whose parameters
    /// overlap the arguments are met, but only when together they cover every
    /// argument's atoms. Otherwise an argument can run a path no annotation names
    /// (a `coerce`, an implicit conversion), and every overload at the arity is met.
    pub fn get(self: ReturnTable, class: []const u8, name: []const u8, argc: usize, args: []const TypeSet) ?TypeSet {
        std.debug.assert(args.len <= argc);
        const typed = args[0..@min(args.len, max_typed_args)];
        var all: ?TypeSet = null;
        var picked: ?TypeSet = null;
        var covered: [max_typed_args]Atoms = @splat(.empty);
        for (self.named(name)) |r| {
            if (!std.mem.eql(u8, r.class, class)) continue;
            if (!r.accepts(argc)) continue;
            all = (all orelse TypeSet.bottom).meet(r.result);

            const overlaps = for (typed, 0..) |arg, i| {
                const p = r.param(argc, i);
                if (!arg.isBottom() and arg.atoms.intersectWith(p.atoms).count() == 0) break false;
            } else true;
            if (!overlaps) continue;
            picked = (picked orelse TypeSet.bottom).meet(r.result);
            for (typed, 0..) |_, i| covered[i] = covered[i].unionWith(r.param(argc, i).atoms);
        }
        const narrowed = picked orelse return all;
        for (typed, 0..) |arg, i| {
            if (!arg.atoms.subsetOf(covered[i])) return all;
        }
        return narrowed;
    }

    pub fn hasName(self: ReturnTable, name: []const u8) bool {
        return self.by_name.has(name);
    }
};

/// Every atom an instance of the class `name` can be. None of these classes can be
/// subclassed into something the lattice would miss.
pub fn typeSetForClassName(name: []const u8) ?TypeSet {
    return class_atoms.get(name);
}

// Out here so the comptime sort runs once, not once per RBS row `annotated_rules`
// looks up.
const class_atoms = std.StaticStringMap(TypeSet).initComptime(.{
    .{ "Integer", TypeSet.initMany(&.{ .fixnum, .bignum }) },
    .{ "Float", TypeSet.initMany(&.{ .flonum, .heap_float }) },
    .{ "Symbol", TypeSet.initOne(.symbol) },
    .{ "NilClass", TypeSet.initOne(.nil) },
    .{ "TrueClass", TypeSet.initOne(.true_) },
    .{ "FalseClass", TypeSet.initOne(.false_) },
    .{ "String", TypeSet.initOne(.string) },
    .{ "Array", TypeSet.initOne(.array) },
    .{ "Hash", TypeSet.initOne(.hash) },
});

pub fn typeSetForRbsName(name: []const u8) ?TypeSet {
    // `bool` is not one class, and RBS writes `nil` for NilClass's one instance.
    if (std.mem.eql(u8, name, "bool")) return .initMany(&.{ .true_, .false_ });
    if (std.mem.eql(u8, name, "nil")) return .initOne(.nil);
    if (std.mem.eql(u8, name, "true")) return .initOne(.true_);
    if (std.mem.eql(u8, name, "false")) return .initOne(.false_);
    // Not RBS: zruby's own name for an Integer that cannot be a bignum, for the
    // builtins that can promise one (a length, a hash, a `<=>`).
    if (std.mem.eql(u8, name, "fix")) return .initOne(.fixnum);
    // Plain objects as far as the lattice can tell, so a result only. Keyed as a
    // receiver, `.object` would hand their rules to every object.
    if (std.mem.eql(u8, name, "Rational") or std.mem.eql(u8, name, "Complex") or std.mem.eql(u8, name, "Enumerator")) return .initOne(.object);
    return typeSetForClassName(name);
}

/// The rules the builtins' RBS annotations describe, dropping the rows the
/// lattice has no element for. Dropped here and not in the generator, so that
/// `rbs_signatures` stays a faithful record of what was actually annotated.
const annotated_rules = rules: {
    @setEvalBranchQuota(500_000);
    var buf: [rbs.signatures.len]ReturnRule = undefined;
    var len: usize = 0;

    for (rbs.signatures) |sig| {
        var result: TypeSet = .bottom;
        for (sig.returns) |name| {
            result = result.meet(typeSetForRbsName(name) orelse break);
        } else {
            const required = paramSets(sig.required);
            const optional = paramSets(sig.optional);
            const trailing = paramSets(sig.trailing);
            buf[len] = .{
                .class = sig.class,
                .name = sig.method,
                .min_arity = sig.min_arity,
                .max_arity = sig.max_arity,
                .required = &required,
                .optional = &optional,
                .rest = if (sig.rest) |rest| paramSet(rest) else .top,
                .trailing = &trailing,
                .result = result,
            };
            len += 1;
        }
    }

    break :rules buf[0..len].*;
};

/// What a parameter accepts. A name the lattice has no element for accepts
/// anything, which only ever keeps an overload in.
fn paramSet(leaves: rbs.Leaves) TypeSet {
    var set: TypeSet = .bottom;
    for (leaves) |name| set = set.meet(typeSetForRbsName(name) orelse return .top);
    return set;
}

fn paramSets(comptime params: []const rbs.Leaves) [params.len]TypeSet {
    var out: [params.len]TypeSet = undefined;
    for (params, &out) |p, *o| o.* = paramSet(p);
    return out;
}

pub const builtin_return_types: ReturnTable = .init(&annotated_rules);

pub const Binding = struct {
    trusted: bool = false,
    sealed: bool = false,
    /// What the function's `self` is known to be: the receiver type of a `callself`.
    self: TypeSet = .top,
};

/// `call` is a `call` or a `callself` payload.
pub fn recvType(call: anytype, types: []const TypeSet, self_type: TypeSet) TypeSet {
    return if (@hasField(@TypeOf(call), "recv")) types[call.recv.resolve().id] else self_type;
}

/// A call's receiver as a value, loading `self` ahead of `site` for a `callself`.
fn recvValue(arena: std.mem.Allocator, block: *BasicBlock, site: *Insn, call: anytype, self_type: TypeSet) !*Insn {
    if (@hasField(@TypeOf(call), "recv")) return call.recv;
    const loaded = try arena.create(Insn);
    loaded.* = .{ .node = .{}, .id = 0, .data = .{ .loadself = .{} }, .origin = site.origin };
    block.insns.insertBefore(&site.node, &loaded.node);
    if (self_type.eql(.top)) return loaded;
    const guard = try arena.create(Insn);
    guard.* = .{ .node = .{}, .id = 0, .data = .{ .guardtype = .{ .in = loaded, .types = self_type } }, .origin = site.origin };
    block.insns.insertBefore(&site.node, &guard.node);
    return guard;
}

fn bindsTo(call: anytype, recv: TypeSet, bind: Binding) ?[]const u8 {
    if (call.flags.static) |class| return class;
    if (call.flags.super or call.flags.dispatch or call.flags.final != null) return null;
    const class = (if (bind.trusted) recv.className() else recv.exactClassName()) orelse return null;
    if (bind.trusted or bind.sealed or std.mem.eql(u8, class, frozen_core)) return class;
    return null;
}

fn staticCallType(insn: *Insn, types: []const TypeSet, returns: ReturnTable, bind: Binding) ?TypeSet {
    return switch (insn.data) {
        inline .call, .callself => |call| callType(call, types, returns, bind),
        else => null,
    };
}

fn callType(call: anytype, types: []const TypeSet, returns: ReturnTable, bind: Binding) ?TypeSet {
    // A block is not part of the key, so a call that passes one is left to the
    // `.call` arm rather than answered from a rule that says nothing about it.
    if (call.block != null) return null;
    if (!returns.hasName(call.name)) return null;

    const recv = recvType(call, types, bind.self);
    if (recv.isBottom()) return .bottom;
    // A dispatched call runs whatever the program defined last, which the rule knows
    // nothing about.
    const class = bindsTo(call, recv, bind) orelse return .top;
    // The rules are positional-only, and these don't say how many positionals arrive.
    if (call.flags.has_splat or call.flags.has_forward or call.flags.has_kwsplat or call.flags.kw_names.len != 0) return .top;
    var args: [max_typed_args]TypeSet = undefined;
    const n = @min(call.params.len, max_typed_args);
    for (call.params[0..n], args[0..n]) |p, *a| a.* = types[p.resolve().id];
    return returns.get(class, call.name, call.params.len, args[0..n]) orelse .top;
}

fn transfer(insn: *Insn, types: []const TypeSet, returns: ReturnTable, bind: Binding) TypeSet {
    if (staticCallType(insn, types, returns, bind)) |t| return t;
    return switch (insn.data) {
        .alen, .loadi, .fixsign => .initOne(.fixnum),
        .loadbig => .initOne(.bignum),
        .add, .sub, .mul, .div => .initMany(&.{ .fixnum, .bignum }),
        .saturating_add => .initOne(.fixnum),
        .loadfloat => |x| .initOne(if (Value.flonumFromDouble(x.val) != null) .flonum else .heap_float),
        .loadstr, .concatstring => TypeSet.initOne(.string).withExactClass("String"),
        // `anytostring` is `rb_obj_as_string_result`: a String or nothing, and `to_s`
        // can hand back a subclass's instance.
        .anytostring => .initOne(.string),
        .loadsym => .initOne(.symbol),
        .loadregexp, .toregexp => TypeSet.top.withExactClass("Regexp"),
        .loadencoding, .getbackref => .top,
        .loadnil => .initOne(.nil),
        .loadtrue => .initOne(.true_),
        .loadfalse => .initOne(.false_),
        // Both go through `Value.fromBool`.
        .not, .lt, .lte, .gt, .gte, .tst, .eql, .istype, .isbuiltin, .param_given, .block_given => .initMany(&.{ .true_, .false_ }),
        .defined => .initMany(&.{ .string, .nil }),
        .new_array, .gather_rest => TypeSet.initOne(.array).withExactClass("Array"),
        .new_hash => TypeSet.initOne(.hash).withExactClass("Hash"),
        .intern => .initOne(.symbol),
        .makeblock => .initOne(.block),
        .escape_env => .top,
        .escape_block => |x| types[x.block.resolve().id],
        .loadcref => .initOne(.cref),
        .loadfrozencore => TypeSet.initOne(.object).withExactClass(frozen_core),
        .newrange => TypeSet.top.withExactClass("Range"),
        .loadrootcbase => .initOne(.class),
        // The interpreter dispatches on this same table.
        .invokebuiltin => |x| primitive.all_table[x.index].returns,

        .phi => |p| {
            var set: TypeSet = .bottom;
            for (p.params.items) |param| set = set.meet(types[param.resolve().id]);
            return set;
        },

        // The copy has its source's class.
        .dup => |x| {
            const in = types[x.in.resolve().id];
            const atom = atomForLayout(x.layout) orelse return in;
            const out: TypeSet = .initOne(atom);
            return if (in.exactClassName()) |name| out.withExactClass(name) else out;
        },

        .guardtype => |x| return types[x.in.resolve().id].intersect(x.types),
        .demote => |x| {
            const in = types[x.in.resolve().id];
            if (in.exactClassName()) |name| return in.withClass(name);
            return in;
        },
        .checktype => |x| return types[x.in.resolve().id].intersect(x.types),
        .checkcmp => |x| return types[x.in.resolve().id].without(.initOne(.nil)),
        // A kind of a class can have any layout, so only a check without one narrows.
        .checkdecl => |x| {
            const in = types[x.in.resolve().id];
            return if (x.class == null and x.bound_type == null) in.intersect(x.types) else in;
        },
        .checkivar => |x| return types[x.in.resolve().id],
        .checkselfivar => |x| return types[x.in.resolve().id],

        // `loadblock` reads the frame's block slot, which is nil when the caller
        // passed no block. `param_layout` is not a Ruby value at all — it is a
        // packed CallInfo, and nothing asks it for a type.
        .loadblock,
        .param_layout,
        .allocate,
        .aset,
        .aget,
        .hset,
        .hget,
        .cset,
        .cget,
        .call,
        .callself,
        .define_method,
        .definesmethod,
        .define_module,
        .define_class,
        .define_sclass,
        .checkblock,
        .bindtype,
        .blockself,
        .invokeblock,
        .getparam,
        .loadself,
        .get_ep,
        .getlocal,
        .setlocal,
        .get_global,
        .set_global,
        .getiv,
        .setiv,
        .getselfiv,
        .setselfiv,
        .getclassiv,
        .setclassiv,
        .getivtype,
        .getselfivtype,
        .getboundtype,
        .getselfboundtype,
        .cond,
        .jump,
        .leave,
        .throw,
        .get_constant,
        .set_constant,
        .get_cbase,
        .getexception,
        .setexception,
        .alias,
        => .top,
    };
}

const frozen_core = "RubyVM::FrozenCore";

const source = @import("../source.zig");

pub const TypeError = struct {
    origin: source.OriginId,
    message: []const u8,
};

/// Checks a simplified CFG for statically impossible `checkdecl`s and statically
/// bound calls whose arguments match no RBS overload. Caller frees `message`.
pub fn checkTypes(mem: std.mem.Allocator, rpo: []const *BasicBlock, types: []const TypeSet, returns: ReturnTable, bind: Binding) !?TypeError {
    for (rpo) |bb| {
        var it = bb.instructionIter(.{});
        while (it.next()) |insn| {
            switch (insn.data) {
                .checkdecl => |x| if (x.class == null and x.bound_type == null) {
                    const in = types[x.in.resolve().id];
                    if (!in.isBottom() and in.intersect(x.types).isBottom()) {
                        var exp_buf: [256]u8 = undefined;
                        var got_buf: [256]u8 = undefined;
                        const exp = TypeSet.declaredNameWithPath(&exp_buf, x.types.toBits(), null);
                        const got = formatTypeSet(&got_buf, in);
                        return .{
                            .origin = insn.origin,
                            .message = try std.fmt.allocPrint(mem, "expected {s}, got {s}", .{ exp, got }),
                        };
                    }
                },
                inline .call, .callself => |x| {
                    if (x.flags.super or x.flags.dispatch or x.flags.has_splat or x.flags.has_forward or x.flags.has_kwsplat or x.flags.kw_names.len > 0) continue;
                    const recv = recvType(x, types, bind.self);
                    const class = bindsTo(x, recv, bind) orelse continue;

                    var has_class_rule = false;
                    var has_arity_match = false;
                    const argc = x.params.len;
                    const typed_len = @min(argc, max_typed_args);
                    var matched = false;
                    for (returns.named(x.name)) |r| {
                        if (!std.mem.eql(u8, r.class, class)) continue;
                        has_class_rule = true;
                        if (!r.accepts(argc)) continue;
                        has_arity_match = true;
                        const ok = for (0..typed_len) |i| {
                            const arg = types[x.params[i].resolve().id];
                            if (arg.isBottom() or arg.atoms.contains(.object)) continue;
                            if (arg.atoms.intersectWith(r.param(argc, i).atoms).count() == 0) break false;
                        } else true;
                        if (ok) {
                            matched = true;
                            break;
                        }
                    }
                    if (!has_class_rule or matched) continue;
                    if (!has_arity_match) {
                        return .{
                            .origin = insn.origin,
                            .message = try std.fmt.allocPrint(mem, "wrong number of arguments for {s}#{s} (given {d})", .{ class, x.name, argc }),
                        };
                    }
                    var args_buf: [256]u8 = undefined;
                    const args_str = formatArgTypes(&args_buf, x.params[0..typed_len], types);
                    return .{
                        .origin = insn.origin,
                        .message = try std.fmt.allocPrint(mem, "no overload of {s}#{s} accepts ({s})", .{ class, x.name, args_str }),
                    };
                },
                else => {},
            }
        }
    }
    return null;
}

fn formatTypeSet(buf: []u8, set: TypeSet) []const u8 {
    if (set.className()) |name| return name;
    const s = TypeSet.declaredNameWithPath(buf, set.toBits(), null);
    return if (s.len > 0) s else "untyped";
}

fn formatArgTypes(buf: []u8, args: []const *Insn, types: []const TypeSet) []const u8 {
    var w = std.Io.Writer.fixed(buf);
    for (args, 0..) |a, i| {
        if (i > 0) w.writeAll(", ") catch {};
        var abuf: [128]u8 = undefined;
        w.writeAll(formatTypeSet(&abuf, types[a.resolve().id])) catch {};
    }
    return w.buffered();
}

pub fn analyze(mem: std.mem.Allocator, rpo: []const *BasicBlock, insn_count: u64, returns: ReturnTable, bind: Binding) ![]TypeSet {
    const types = try mem.alloc(TypeSet, insn_count);
    @memset(types, .bottom);

    var changed = true;
    while (changed) {
        changed = false;
        for (rpo) |block| {
            var it = block.instructionIter(.{});
            while (it.next()) |insn| {
                const next = transfer(insn, types, returns, bind);
                if (!next.eql(types[insn.id])) {
                    types[insn.id] = next;
                    changed = true;
                }
            }
        }
    }

    return types;
}

/// `recv[key]` without dispatching `[]`, when the types prove whose `[]` it is.
fn indexFold(recv: TypeSet, key: TypeSet) ?enum { aget, hget } {
    if (recv.isOnly(.array) and key.isOnly(.fixnum)) return .aget;
    if (recv.isOnly(.hash)) return .hget;
    return null;
}

fn indexInsn(op: @typeInfo(@typeInfo(@TypeOf(indexFold)).@"fn".return_type.?).optional.child, recv: *Insn, key: *Insn) ir.Instruction {
    return switch (op) {
        .aget => .{ .aget = .{ .recv = recv, .key = key } },
        .hget => .{ .hget = .{ .recv = recv, .key = key } },
    };
}

/// `Kernel#is_a?` and `Module#===` are final, so sealed code can fold a call to
/// either whatever the receiver's class.
fn foldsFinal(kind: CallFold, call: anytype, recv: TypeSet) bool {
    if (call.flags.super or call.flags.dispatch or call.flags.has_splat) return false;
    return switch (kind) {
        // A `BasicObject` has no `is_a?`, and has to raise.
        .is_a => !recv.isBottom() and !recv.contains(.object),
        // The receiver is the class `builtinTypes` finds, and `===` takes anything.
        .eqq => true,
        else => false,
    };
}

/// A Fixnum or Bignum, which the arithmetic instructions take.
fn isInteger(set: TypeSet) bool {
    const integers: object.Atoms = .initMany(&.{ .fixnum, .bignum });
    return !set.isBottom() and set.atoms.subsetOf(integers);
}

/// An Integer or a Float, which the comparison instructions take in any mix.
fn isReal(set: TypeSet) bool {
    const reals: object.Atoms = .initMany(&.{ .fixnum, .bignum, .flonum, .heap_float });
    return !set.isBottom() and set.atoms.subsetOf(reals);
}

const CallFold = enum { length, equal, index, succ, add, sub, mul, div, gte, gt, lte, lt, is_a, eqq, block_given };

const call_folds = std.StaticStringMap(CallFold).initComptime(.{
    .{ "length", .length },
    .{ "equal?", .equal },
    .{ "[]", .index },
    .{ "succ", .succ },
    .{ "+", .add },
    .{ "-", .sub },
    .{ "*", .mul },
    .{ "/", .div },
    .{ ">=", .gte },
    .{ ">", .gt },
    .{ "<=", .lte },
    .{ "<", .lt },
    .{ "is_a?", .is_a },
    .{ "kind_of?", .is_a },
    .{ "===", .eqq },
    .{ "block_given?", .block_given },
});

/// Aliases a `guardtype` to an identical one that dominates it, so a test of one
/// read narrows the others. Blocks arrive in RPO, so a dominator's guards are seen first.
pub fn dedupeGuards(mem: std.mem.Allocator, rpo: []const *BasicBlock, dom: *const DominatorTree) !usize {
    const Seen = struct { guard: *Insn, block: *BasicBlock };
    var seen: std.ArrayList(Seen) = .empty;
    defer seen.deinit(mem);

    var deduped: usize = 0;
    for (rpo) |bb| {
        var it = bb.instructionIter(.{});
        next: while (it.next()) |insn| {
            if (insn.alias != null or insn.data != .guardtype) continue;
            const g = insn.data.guardtype;
            for (seen.items) |s| {
                const d = s.guard.data.guardtype;

                // If the guard's `in` is different, or the types are different, continue
                if (d.in.resolve() != g.in.resolve() or !d.types.eql(g.types)) continue;

                // If it's not the same block, or this block doesn't dominate skip
                if (s.block != bb and !dom.dominates(s.block, bb)) continue;

                // Otherwise alias the insn to the "seen" one
                insn.alias = s.guard;
                deduped += 1;
                continue :next;
            }
            try seen.append(mem, .{ .guard = insn, .block = bb });
        }
    }
    return deduped;
}

pub fn narrowBranches(arena: std.mem.Allocator, rpo: []const *BasicBlock, types: []const TypeSet, dom: *const DominatorTree) !usize {
    var narrowed: usize = 0;
    for (rpo) |bb| {
        const term = bb.finishInsn() orelse continue;
        if (term.data != .cond) continue;
        const c = term.data.cond;
        const cond_in = c.condition.resolve();
        // An `if` tests through a `tst`, which a boolean passes through unchanged.
        const tested = if (cond_in.data == .tst) cond_in.data.tst.in.resolve() else cond_in;

        if (tested.data == .istype) {
            const t = tested.data.istype;
            const value = t.in.resolve();
            const set = types[value.id];
            // A kind of `class` passes too, whatever its atom.
            if (t.class == null) {
                if (try narrowEdge(arena, rpo, dom, c.truthy, c.falsy, value, set, set.intersect(t.types))) narrowed += 1;
            }
            // Everything but a few atoms is still nearly everything.
            if (!set.hasEveryAtom()) {
                if (try narrowEdge(arena, rpo, dom, c.falsy, c.truthy, value, set, set.without(t.types))) narrowed += 1;
            }
            continue;
        }

        const set = types[tested.id];
        // `top` would guard nearly everything for nothing a fold can use.
        if (set.hasEveryAtom()) continue;
        if (try narrowEdge(arena, rpo, dom, c.truthy, c.falsy, tested, set, set.withoutFalsy())) narrowed += 1;
        if (try narrowEdge(arena, rpo, dom, c.falsy, c.truthy, tested, set, set.onlyFalsy())) narrowed += 1;
    }
    return narrowed;
}

/// Guards `value` as `narrow` at the top of `branch`, if only the `cond` reaches it.
fn narrowEdge(arena: std.mem.Allocator, rpo: []const *BasicBlock, dom: *const DominatorTree, branch: *BasicBlock, other: *BasicBlock, value: *Insn, set: TypeSet, narrow: TypeSet) !bool {
    if (branch == other or branch.predecessors.items.len != 1) return false;
    if (narrow.eql(set) or narrow.isBottom()) return false;

    var guard: ?*Insn = null;
    for (rpo) |ub| {
        const dominated = dom.dominates(branch, ub);
        var it = ub.instructionIter(.{});
        while (it.next()) |insn| {
            if (insn.alias != null) continue;
            switch (insn.data) {
                // A phi reads its operand at the end of the predecessor it came through.
                .phi => |*p| for (p.params.items, ub.predecessors.items) |*param, pred| {
                    if (param.*.resolve() != value or !dom.dominates(branch, pred)) continue;
                    param.* = guard orelse try newGuard(arena, branch, value, narrow, &guard);
                },
                // Leaves an earlier run's guard on the value it guards.
                .guardtype => |g| if (g.in.resolve() == value) continue,
                else => {},
            }
            if (insn.data == .phi or !dominated) continue;
            var inputs = insn.data.inputIter();
            while (inputs.next()) |in| {
                if (in.resolve() != value) continue;
                const g = guard orelse try newGuard(arena, branch, value, narrow, &guard);
                insn.data.mapOperands(Swap{ .from = value, .to = g }, Swap.apply);
                break;
            }
        }
    }
    return guard != null;
}

const Swap = struct {
    from: *Insn,
    to: *Insn,

    fn apply(self: Swap, op: *Insn) *Insn {
        return if (op.resolve() == self.from) self.to else op;
    }
};

/// A `guardtype` on `value` at the top of `branch`, after any phis.
fn newGuard(arena: std.mem.Allocator, branch: *BasicBlock, value: *Insn, types: TypeSet, out: *?*Insn) !*Insn {
    const guard = try arena.create(Insn);
    guard.* = .{ .node = .{}, .id = 0, .data = .{ .guardtype = .{ .in = value, .types = types } }, .origin = value.origin };
    var it = branch.instructionIter(.{});
    while (it.next()) |insn| {
        if (insn.data == .phi) continue;
        branch.insns.insertBefore(&insn.node, &guard.node);
        break;
    }
    out.* = guard;
    return guard;
}

fn intConst(insn: *Insn) ?i64 {
    const r = insn.resolve();
    return if (r.data == .loadi) @bitCast(r.data.loadi.val) else null;
}

/// Null on overflow
fn foldArith(comptime op: ir.InstructionName, a: i64, b: i64) ?i64 {
    const r = switch (op) {
        .add => std.math.add(i64, a, b) catch return null,
        .sub => std.math.sub(i64, a, b) catch return null,
        .mul => std.math.mul(i64, a, b) catch return null,
        .div => if (b == 0) return null else @divFloor(a, b),
        else => comptime unreachable,
    };
    return if (Value.fixnumFits(r)) r else null;
}

/// `arena` is the function's instruction arena, for the constants a fold adds.
pub fn fold(arena: std.mem.Allocator, rpo: []const *BasicBlock, types: []const TypeSet, bind: Binding) !usize {
    const trusted = bind.trusted;
    const sealed = bind.sealed;
    var folded: usize = 0;

    for (rpo) |block| {
        var it = block.instructionIter(.{});
        while (it.next()) |insn| {
            switch (insn.data) {
                .istype => |x| {
                    // Both directions are useful: `"#{1}"` proves an `istype .string`
                    // false and keeps its dispatch.
                    const set = types[x.in.resolve().id];
                    if (set.isBottom()) continue;
                    const overlap = set.intersect(x.types);
                    if (overlap.eql(set)) {
                        insn.data = .{ .loadtrue = .{} };
                    } else if (overlap.isBottom() and x.class == null) {
                        insn.data = .{ .loadfalse = .{} };
                    } else continue;
                    folded += 1;
                },
                // A value already known to be of the declared type can't fail the check,
                // and the pure guard keeps what it proves for the lattice.
                .checkdecl => |x| if (x.class == null) {
                    const in = types[x.in.resolve().id];
                    if (!in.isBottom() and in.atoms.subsetOf(x.types.atoms)) {
                        insn.data = .{ .guardtype = .{ .in = x.in, .types = x.types } };
                        folded += 1;
                    }
                },
                // A guard on a value already known to be that narrow proves nothing.
                .guardtype => |x| {
                    if (insn.alias != null) continue;
                    const in = types[x.in.resolve().id];
                    if (in.isBottom() or !in.intersect(x.types).eql(in)) continue;
                    insn.alias = x.in.resolve();
                    folded += 1;
                },
                // A block that can't be nil can't raise, and the pure guard leaves it dead with its `makeblock`.
                .checkblock => |x| if (types[x.block.resolve().id].isOnly(.block)) {
                    insn.data = .{ .guardtype = .{ .in = x.block, .types = .initOne(.block) } };
                    folded += 1;
                },
                .tst => |x| {
                    const set = types[x.in.resolve().id];
                    // Already `true` or `false`, which is all `tst` makes.
                    const bools: object.Atoms = .initMany(&.{ .true_, .false_ });
                    if (set.definitelyTruthy()) {
                        insn.data = .{ .loadtrue = .{} };
                    } else if (set.definitelyFalsy()) {
                        insn.data = .{ .loadfalse = .{} };
                    } else if (!set.isBottom() and set.atoms.subsetOf(bools)) {
                        insn.data = .{ .guardtype = .{ .in = x.in, .types = set } };
                    } else continue;
                    folded += 1;
                },
                .cget => |x| if (trusted or (sealed and types[x.recv.resolve().id].exactClassName() != null)) {
                    if (indexFold(types[x.recv.resolve().id], types[x.key.resolve().id])) |op| {
                        insn.data = indexInsn(op, x.recv, x.key);
                        folded += 1;
                    }
                },
                inline .call, .callself => |call, tag| {
                    const recv_type = recvType(call, types, bind.self);
                    const class = bindsTo(call, recv_type, bind);
                    if (call.flags.static == null) if (class) |name| {
                        @field(insn.data, @tagName(tag)).flags.static = name;
                        folded += 1;
                    };
                    if (call.block != null) continue;
                    const kind = call_folds.get(call.name) orelse continue;
                    if (!trusted and !(sealed and class != null) and !(sealed and foldsFinal(kind, call, recv_type))) continue;

                    // Each rewrite overwrites the call with an op that doesn't own a
                    // params slice; the discarded slice lives in the function arena, so
                    // it is reclaimed at teardown and nothing has to free it here.
                    switch (kind) {
                        .length => if (call.params.len == 0 and
                            recv_type.isOnly(.array))
                        {
                            insn.data = .{ .alen = .{ .ary = try recvValue(arena, block, insn, call, bind.self) } };
                            folded += 1;
                        },
                        .equal => if (call.params.len == 1) {
                            insn.data = .{ .eql = .{ .lhs = try recvValue(arena, block, insn, call, bind.self), .rhs = call.params[0] } };
                            folded += 1;
                        },
                        .index => if (call.params.len == 1) {
                            if (indexFold(recv_type, types[call.params[0].resolve().id])) |op| {
                                const recv = try recvValue(arena, block, insn, call, bind.self);
                                insn.data = indexInsn(op, recv, call.params[0]);
                                folded += 1;
                            }
                        },
                        .succ => if (call.params.len == 0 and isInteger(recv_type)) {
                            const one = try arena.create(Insn);
                            one.* = .{ .node = .{}, .id = 0, .data = .{ .loadi = .{ .val = 1 } }, .origin = insn.origin };
                            block.insns.insertBefore(&insn.node, &one.node);
                            insn.data = .{ .add = .{ .lhs = try recvValue(arena, block, insn, call, bind.self), .rhs = one } };
                            folded += 1;
                        },
                        .add => if (call.params.len == 1) {
                            const lhs = recv_type;
                            const rhs = types[call.params[0].resolve().id];
                            if (lhs.isOnly(.string) and rhs.isOnly(.string)) {
                                insn.data = .{ .concatstring = .{ .lhs = try recvValue(arena, block, insn, call, bind.self), .rhs = call.params[0] } };
                                folded += 1;
                            } else if (isInteger(lhs) and isInteger(rhs)) {
                                insn.data = .{ .add = .{ .lhs = try recvValue(arena, block, insn, call, bind.self), .rhs = call.params[0] } };
                                folded += 1;
                            }
                        },
                        inline .sub, .mul, .div => |op| if (call.params.len == 1 and
                            isInteger(recv_type) and
                            isInteger(types[call.params[0].resolve().id]))
                        {
                            insn.data = @unionInit(ir.Instruction, @tagName(op), .{ .lhs = try recvValue(arena, block, insn, call, bind.self), .rhs = call.params[0] });
                            folded += 1;
                        },
                        inline .gte, .gt, .lte, .lt => |op| if (call.params.len == 1 and
                            isReal(recv_type) and
                            isReal(types[call.params[0].resolve().id]))
                        {
                            insn.data = @unionInit(ir.Instruction, @tagName(op), .{ .lhs = try recvValue(arena, block, insn, call, bind.self), .rhs = call.params[0] });
                            folded += 1;
                        },
                        .is_a => if (call.params.len == 1) {
                            const arg = call.params[0].resolve();
                            if (arg.data == .get_constant) if (arg.data.get_constant.builtinTypes(trusted)) |set| {
                                insn.data = .{ .istype = .{ .in = try recvValue(arena, block, insn, call, bind.self), .types = set } };
                                folded += 1;
                            };
                        },
                        .eqq => if (call.params.len == 1) {
                            const recv = if (@hasField(@TypeOf(call), "recv")) call.recv.resolve() else continue;
                            if (recv.data == .get_constant) if (recv.data.get_constant.builtinTypes(trusted)) |set| {
                                insn.data = .{ .istype = .{ .in = call.params[0], .types = set } };
                                folded += 1;
                            };
                        },
                        .block_given => if (call.params.len == 0) {
                            insn.data = .{ .block_given = .{} };
                            folded += 1;
                        },
                    }
                },
                inline .add, .sub, .mul, .div => |x, tag| if (intConst(x.lhs)) |a| if (intConst(x.rhs)) |b| {
                    if (foldArith(tag, a, b)) |r| {
                        insn.data = .{ .loadi = .{ .val = @bitCast(r) } };
                        folded += 1;
                    }
                },
                inline .lt, .lte, .gt, .gte, .eql => |x, tag| if (intConst(x.lhs)) |a| if (intConst(x.rhs)) |b| {
                    const r = switch (tag) {
                        .lt => a < b,
                        .lte => a <= b,
                        .gt => a > b,
                        .gte => a >= b,
                        .eql => a == b,
                        else => comptime unreachable,
                    };
                    insn.data = if (r) .{ .loadtrue = .{} } else .{ .loadfalse = .{} };
                    folded += 1;
                },
                .cond => |c| {
                    // Identical targets are `cleanPass`'s job; this only handles a
                    // condition the lattice determined. Asking the lattice rather
                    // than looking for a `loadtrue` operand matters: a short-circuit
                    // `&&` hands `cond` a raw value with no `tst` in front of it.
                    if (c.truthy == c.falsy) continue;
                    const set = types[c.condition.resolve().id];
                    const taken, const dropped = if (set.definitelyTruthy())
                        .{ c.truthy, c.falsy }
                    else if (set.definitelyFalsy())
                        .{ c.falsy, c.truthy }
                    else
                        continue;

                    insn.data = .{ .jump = .{ .target = taken } };
                    dropped.removePredecessor(block);
                    folded += 1;
                },
                else => {},
            }
        }
    }

    return folded;
}

test "the lattice's meet is set union" {
    const a: TypeSet = .initOne(.string);
    const b: TypeSet = .initOne(.fixnum);
    const m = a.meet(b);

    try std.testing.expect(m.contains(.string));
    try std.testing.expect(m.contains(.fixnum));
    try std.testing.expect(m.eql(.initMany(&.{ .string, .fixnum })));

    // Idempotent, and ⊥ is the identity.
    try std.testing.expect(a.meet(a).eql(a));
    try std.testing.expect(a.meet(.bottom).eql(a));
    try std.testing.expect(a.meet(.top).eql(.top));
}

test "a class is exact below inexact, and a merge keeps it only where both sides agree" {
    const exact = TypeSet.initOne(.array).withExactClass("Array");
    const inexact: TypeSet = .initOne(.array);

    // An Array's layout says Array, but a subclass's instance has it too.
    try std.testing.expectEqualStrings("Array", inexact.className().?);
    try std.testing.expect(inexact.exactClassName() == null);
    try std.testing.expectEqualStrings("Array", exact.exactClassName().?);

    try std.testing.expect(exact.meet(exact).eql(exact));
    try std.testing.expect(exact.meet(inexact).eql(inexact));
    // A guard can only add what it proves.
    try std.testing.expect(exact.intersect(inexact).eql(exact));
    try std.testing.expect(inexact.intersect(exact).eql(exact));

    const other = TypeSet.top.withExactClass("Range");
    try std.testing.expect(exact.meet(other).className() == null);
}

test "an atom of a class nothing can subclass is exact on its own" {
    const integer: TypeSet = .initMany(&.{ .fixnum, .bignum });
    try std.testing.expectEqualStrings("Integer", integer.exactClassName().?);
    // Saying it again adds nothing, so the two compare equal.
    try std.testing.expect(integer.withExactClass("Integer").eql(integer));
    // Atoms naming a different class win.
    try std.testing.expectEqualStrings("String", TypeSet.initOne(.string).withExactClass("Array").className().?);
}

test "the lattice's bottom answers no to every question" {
    // ⊥ at fixpoint means unreachable, not "both". Folding on it would rewrite
    // code the sweep is about to delete.
    const bottom: TypeSet = .bottom;
    try std.testing.expect(!bottom.isOnly(.string));
    try std.testing.expect(!bottom.cannotBe(.string));
    try std.testing.expect(!bottom.definitelyTruthy());
    try std.testing.expect(!bottom.definitelyFalsy());
}

test "the lattice's top answers no to every question" {
    const top: TypeSet = .top;
    try std.testing.expect(!top.isOnly(.string));
    try std.testing.expect(!top.cannotBe(.string));
    try std.testing.expect(!top.definitelyTruthy());
    try std.testing.expect(!top.definitelyFalsy());
}

test "truthiness falls out of the lattice's atoms" {
    // Nothing in the lattice says a String is truthy. It is truthy because it is
    // not nil and not false, which is exactly what the runtime checks.
    const str: TypeSet = .initOne(.string);
    try std.testing.expect(str.definitelyTruthy());
    try std.testing.expect(!str.definitelyFalsy());

    // 0 is truthy in Ruby, and the lattice gets that for free too.
    const zero: TypeSet = .initOne(.fixnum);
    try std.testing.expect(zero.definitelyTruthy());

    for ([_]Atom{ .nil, .false_ }) |atom| {
        const set: TypeSet = .initOne(atom);
        try std.testing.expect(set.definitelyFalsy());
        try std.testing.expect(!set.definitelyTruthy());
    }

    // `{nil, false}` is still decidable — both arms are falsy.
    const both: TypeSet = .initMany(&.{ .nil, .false_ });
    try std.testing.expect(both.definitelyFalsy());
    try std.testing.expect(!both.definitelyTruthy());

    // One falsy atom mixed with a truthy one is not.
    const mixed: TypeSet = .initMany(&.{ .nil, .string });
    try std.testing.expect(!mixed.definitelyFalsy());
    try std.testing.expect(!mixed.definitelyTruthy());
}

test "the lattice proves with isOnly and refutes with cannotBe" {
    const str: TypeSet = .initOne(.string);
    try std.testing.expect(str.isOnly(.string));
    try std.testing.expect(!str.cannotBe(.string));

    const num: TypeSet = .initOne(.fixnum);
    try std.testing.expect(!num.isOnly(.string));
    try std.testing.expect(num.cannotBe(.string));

    // A String-or-Symbol value proves neither.
    const either: TypeSet = .initMany(&.{ .string, .symbol });
    try std.testing.expect(!either.isOnly(.string));
    try std.testing.expect(!either.cannotBe(.string));
}

test "the return table is the builtins' RBS annotations" {
    // Not one rule below is written in this file. Each came from a `#:` or an
    // `@rbs!` comment in `src/builtin`, through `tool/gentypes/main.zig`. An empty
    // table would mean the generator ran and found nothing, which is a broken
    // build rather than a lattice with no opinions.
    const table = builtin_return_types;
    try std.testing.expect(table.rules.len > 0);

    // `Integer#succ` and `#pred` are `#:` lines above Ruby methods in
    // `numeric.rb`, and answer either kind of Integer.
    // `Array#length` and `String#length` are `@rbs!` members, because both are
    // defined in Zig and have no `def` to sit above, and promise a `fix`.
    const integer: TypeSet = .initMany(&.{ .fixnum, .bignum });
    try std.testing.expect(table.get("Integer", "succ", 0, &.{}).?.eql(integer));
    try std.testing.expect(table.get("Integer", "pred", 0, &.{}).?.eql(integer));
    try std.testing.expect(table.get("Array", "length", 0, &.{}).?.isOnly(.fixnum));
    try std.testing.expect(table.get("String", "length", 0, &.{}).?.isOnly(.fixnum));

    // `-> bool` is two atoms, so it proves neither `true` nor `false` — and is
    // still enough to decide truthiness, which is the question folds ask.
    const predicate = table.get("Integer", "zero?", 0, &.{}).?;
    try std.testing.expect(predicate.eql(.initMany(&.{ .true_, .false_ })));
    try std.testing.expect(!predicate.definitelyTruthy());

    // `Integer#+` is overloads at one arity — `(Integer) -> Integer`,
    // `(Float) -> Float`, and Rational and Complex through `coerce` — and the
    // last two are only ever results, so they are plain objects.
    try std.testing.expect(table.get("Integer", "+", 1, &.{}).?.eql(.initMany(&.{ .fixnum, .bignum, .flonum, .heap_float, .object })));
}

test "a rule answers only at the arity it was annotated at" {
    // `String#length` is `() -> Integer`. A one-argument `length` is a different
    // method, and a table that answered for it would be guessing.
    try std.testing.expect(builtin_return_types.get("String", "length", 0, &.{}) != null);
    try std.testing.expect(builtin_return_types.get("String", "length", 1, &.{}) == null);
}

test "the table answers with every overload a call could reach" {
    // Why `get` meets instead of taking the first match. `Array#*` is
    // `(Integer) -> Array | (String) -> String`: two rules at one arity, and
    // nothing the table records says which one a given call runs.
    const table: ReturnTable = .init(&.{
        .{ .class = "Array", .name = "*", .min_arity = 1, .max_arity = 1, .result = .initOne(.array) },
        .{ .class = "Array", .name = "*", .min_arity = 1, .max_arity = 1, .result = .initOne(.string) },
        // A `*rest` overload: no upper bound, so no arity can miss it.
        .{ .class = "Array", .name = "pack", .min_arity = 0, .max_arity = null, .result = .initOne(.string) },
    });

    try std.testing.expect(table.get("Array", "*", 1, &.{}).?.eql(.initMany(&.{ .array, .string })));
    try std.testing.expect(table.get("Array", "*", 0, &.{}) == null);
    try std.testing.expect(table.get("Array", "pack", 7, &.{}).?.isOnly(.string));
    // The class is part of the key, not just the name.
    try std.testing.expect(table.get("String", "*", 1, &.{}) == null);
}

test "argument types pick the overloads a call can reach" {
    const fixnum: TypeSet = .initOne(.fixnum);
    const flonum: TypeSet = .initOne(.flonum);
    const integer: TypeSet = .initMany(&.{ .fixnum, .bignum });
    const float: TypeSet = .initMany(&.{ .flonum, .heap_float });
    const t = builtin_return_types;

    try std.testing.expect(t.get("Integer", "-", 1, &.{fixnum}).?.eql(integer));
    // A flonum in can still be a boxed Float out: `1 - 1e-320` falls off the band.
    try std.testing.expect(t.get("Integer", "-", 1, &.{flonum}).?.eql(float));
    try std.testing.expect(t.get("Integer", "-", 1, &.{TypeSet.initMany(&.{ .fixnum, .flonum })}).?.eql(.initMany(&.{ .fixnum, .bignum, .flonum, .heap_float })));
    // Nothing known, or nothing annotated matches: every overload, as `coerce` could
    // send it anywhere.
    const all: TypeSet = .initMany(&.{ .fixnum, .bignum, .flonum, .heap_float, .object });
    try std.testing.expect(t.get("Integer", "-", 1, &.{.top}).?.eql(all));
    try std.testing.expect(t.get("Integer", "-", 1, &.{TypeSet.initOne(.string)}).?.eql(all));
}

test "overloads narrow only when they cover the argument" {
    const table: ReturnTable = .init(&.{
        .{ .class = "Array", .name = "*", .min_arity = 1, .max_arity = 1, .required = &.{.initMany(&.{ .fixnum, .bignum })}, .result = .initOne(.array) },
        .{ .class = "Array", .name = "*", .min_arity = 1, .max_arity = 1, .required = &.{.initOne(.string)}, .result = .initOne(.string) },
    });
    try std.testing.expect(table.get("Array", "*", 1, &.{TypeSet.initOne(.fixnum)}).?.isOnly(.array));
    // The String overload overlaps, but an object could convert to either.
    try std.testing.expect(table.get("Array", "*", 1, &.{TypeSet.initMany(&.{ .string, .object })}).?.eql(.initMany(&.{ .array, .string })));
}

test "an argument binds to the parameter its position reaches" {
    // `(Integer, ?String, *Symbol, Array) -> nil`
    const rule: ReturnRule = .{
        .class = "C",
        .name = "m",
        .min_arity = 2,
        .max_arity = null,
        .required = &.{.initMany(&.{ .fixnum, .bignum })},
        .optional = &.{.initOne(.string)},
        .rest = .initOne(.symbol),
        .trailing = &.{.initOne(.array)},
        .result = .initOne(.nil),
    };
    try std.testing.expect(rule.param(2, 0).eql(.initMany(&.{ .fixnum, .bignum })));
    try std.testing.expect(rule.param(2, 1).isOnly(.array));
    try std.testing.expect(rule.param(3, 1).isOnly(.string));
    try std.testing.expect(rule.param(5, 2).isOnly(.symbol));
    try std.testing.expect(rule.param(5, 3).isOnly(.symbol));
    try std.testing.expect(rule.param(5, 4).isOnly(.array));
}

test "a return type the lattice has no element for is dropped, not widened" {
    // Dropping leaves the call at ⊤, which is where `transfer`'s `.call` arm
    // already had it.
    try std.testing.expect(typeSetForRbsName("untyped") == null);
    try std.testing.expect(typeSetForRbsName("self") == null);
}

test "a class with no atom of its own still has rules" {
    // Rules are keyed by the class a static call binds to, not by what its
    // instances look like, so FrozenCore's helpers are typed like Array's methods.
    try std.testing.expect(typeSetForClassName("RubyVM::FrozenCore") == null);
    try std.testing.expect(builtin_return_types.get("RubyVM::FrozenCore", "coerce_to_a", 1, &.{}).?.isOnly(.array));
}

test "a type guard narrows by intersection rather than overwriting" {
    const either: TypeSet = .initMany(&.{ .fixnum, .flonum });

    // What the guard proves, met with what was already known.
    try std.testing.expect(either.intersect(.initOne(.fixnum)).isOnly(.fixnum));
    try std.testing.expect(either.intersect(.top).eql(either));

    // A guard that contradicts a proven fact is unreachable, and says so. The
    // old `Layout`-keyed arm returned the guard's own atom here, which claimed a
    // value the lattice had already ruled out.
    try std.testing.expect(either.intersect(.initOne(.string)).isBottom());
    try std.testing.expect(TypeSet.bottom.intersect(.top).isBottom());
}

test "a type guard can name an immediate, which a Layout cannot" {
    // The point of keying the guard on `TypeSet`: `Layout` has no entry for any
    // of these, because none of them has an object header to read one out of.
    for ([_][]const u8{ "Symbol", "NilClass", "TrueClass", "FalseClass" }) |name| {
        const set = typeSetForRbsName(name) orelse return error.ImmediateNotNameable;
        try std.testing.expect(!set.isBottom());
        const atom = set.singleAtom() orelse return error.NotOneAtom;
        try std.testing.expect(atomForLayout(.object) != atom);
    }

    // And the heap classes still resolve, through the same one map.
    try std.testing.expect(typeSetForRbsName("Array").?.isOnly(.array));

    // `Integer` and `Float` are each an immediate and a heap layout at once, which a
    // set-keyed guard holds without changing shape.
    try std.testing.expect(typeSetForRbsName("Integer").?.eql(.initMany(&.{ .fixnum, .bignum })));
    try std.testing.expect(typeSetForRbsName("Float").?.eql(.initMany(&.{ .flonum, .heap_float })));
}

test "a set-keyed guard round-trips through an instruction word" {
    // `interpreter.GuardType` packs the set as a bit mask, so the encoding has
    // to survive every set the frontend can build, not just singletons.
    for ([_]TypeSet{
        .initOne(.fixnum),
        .initMany(&.{ .true_, .false_ }),
        .top,
        .bottom,
    }) |set| {
        try std.testing.expect(TypeSet.fromBits(set.toBits()).eql(set));
    }
}
