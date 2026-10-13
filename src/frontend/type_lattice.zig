const std = @import("std");
const ir = @import("ir.zig");
const Insn = ir.InstructionListNode;
const BasicBlock = @import("basic_block.zig").BasicBlock;
const object = @import("../object.zig");
const Layout = object.Layout;
const rbs = @import("rbs_signatures");
const primitive = @import("../primitive.zig");
const DominatorTree = @import("dominators.zig").DominatorTree;

/// `Atom` and `TypeSet` live in `object.zig`, beside the `Layout` they
/// generalize: `ir.zig` carries a `TypeSet` in a `guardtype` and the
/// interpreter checks one against `Value.atomOf`, so the runtime needs them too.
pub const Atom = object.Atom;
pub const TypeSet = object.TypeSet;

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
    recv: Atom,
    name: []const u8,
    /// Arguments the overload requires, and the most it accepts — null for a
    /// `*rest` parameter.
    min_arity: u8,
    max_arity: ?u8,
    result: TypeSet,
};

pub const ReturnTable = struct {
    rules: []const ReturnRule,

    /// Every rule a call passing `argc` arguments could reach, met together.
    /// Answering with the first match would be unsound: `Array#*` is
    /// `(Integer) -> Array | (String) -> String`, two rules at the same arity,
    /// and which one runs turns on an argument type this table does not record.
    pub fn get(self: ReturnTable, recv: Atom, name: []const u8, argc: usize) ?TypeSet {
        var result: ?TypeSet = null;
        for (self.rules) |r| {
            if (r.recv != recv or !std.mem.eql(u8, r.name, name)) continue;
            if (argc < r.min_arity) continue;
            if (r.max_arity) |max| if (argc > max) continue;
            result = (result orelse TypeSet.bottom).meet(r.result);
        }
        return result;
    }

    pub fn hasName(self: ReturnTable, name: []const u8) bool {
        for (self.rules) |r| {
            if (std.mem.eql(u8, r.name, name)) return true;
        }
        return false;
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
    .{ "Float", TypeSet.initOne(.flonum) },
    .{ "Symbol", TypeSet.initOne(.symbol) },
    .{ "NilClass", TypeSet.initOne(.nil) },
    .{ "TrueClass", TypeSet.initOne(.true_) },
    .{ "FalseClass", TypeSet.initOne(.false_) },
    .{ "String", TypeSet.initOne(.string) },
    .{ "Array", TypeSet.initOne(.array) },
    .{ "Hash", TypeSet.initOne(.hash) },
});

pub fn classNameForAtom(atom: Atom) ?[]const u8 {
    return switch (atom) {
        .fixnum, .bignum => "Integer",
        .flonum => "Float",
        .symbol => "Symbol",
        .nil => "NilClass",
        .true_ => "TrueClass",
        .false_ => "FalseClass",
        .string => "String",
        .array => "Array",
        .hash => "Hash",
        else => null,
    };
}

pub fn typeSetForRbsName(name: []const u8) ?TypeSet {
    // `bool` is not one class, and RBS writes `nil` for NilClass's one instance.
    if (std.mem.eql(u8, name, "bool")) return .initMany(&.{ .true_, .false_ });
    if (std.mem.eql(u8, name, "nil")) return .initOne(.nil);
    // Not RBS: zruby's own name for an Integer that cannot be a bignum, for the
    // builtins that can promise one (a length, a hash, a `<=>`).
    if (std.mem.eql(u8, name, "fix")) return .initOne(.fixnum);
    // Plain objects as far as the lattice can tell, so a result only. Keyed as a
    // receiver, `.object` would hand their rules to every object.
    if (std.mem.eql(u8, name, "Rational") or std.mem.eql(u8, name, "Complex")) return .initOne(.object);
    return typeSetForClassName(name);
}

/// The rules the builtins' RBS annotations describe, dropping the rows the
/// lattice has no element for. Dropped here and not in the generator, so that
/// `rbs_signatures` stays a faithful record of what was actually annotated.
const annotated_rules = rules: {
    @setEvalBranchQuota(100_000);
    // A class of more than one atom gets a rule for each.
    var buf: [rbs.signatures.len * @typeInfo(Atom).@"enum".field_names.len]ReturnRule = undefined;
    var len: usize = 0;

    for (rbs.signatures) |sig| {
        const recvs = typeSetForClassName(sig.class) orelse continue;

        var result: TypeSet = .bottom;
        for (sig.returns) |name| {
            result = result.meet(typeSetForRbsName(name) orelse break);
        } else {
            var it = recvs.atoms.iterator();
            while (it.next()) |recv| {
                buf[len] = .{
                    .recv = recv,
                    .name = sig.method,
                    .min_arity = sig.min_arity,
                    .max_arity = sig.max_arity,
                    .result = result,
                };
                len += 1;
            }
        }
    }

    break :rules buf[0..len].*;
};

pub const builtin_return_types: ReturnTable = .{ .rules = &annotated_rules };

fn trustedCallType(insn: *Insn, types: []const TypeSet, returns: ReturnTable) ?TypeSet {
    const call = switch (insn.data) {
        .call => |c| c,
        else => return null,
    };
    // A block is not part of the key, so a call that passes one is left to the
    // `.call` arm rather than answered from a rule that says nothing about it.
    if (call.block != null) return null;
    if (!returns.hasName(call.name)) return null;

    const recv = types[call.recv.resolve().id];
    if (recv.isBottom()) return .bottom;
    // A dispatched call runs whatever the program defined last, which the rule knows
    // nothing about.
    if (call.flags.static == null) return .top;
    var result: TypeSet = .bottom;
    var it = recv.atoms.iterator();
    while (it.next()) |a| result = result.meet(returns.get(a, call.name, call.params.len) orelse return .top);
    return result;
}

/// The one builtin class every atom in `set` belongs to, if there is one.
fn atomClass(set: TypeSet) ?[]const u8 {
    if (set.isBottom()) return null;
    var name: ?[]const u8 = null;
    var it = set.atoms.iterator();
    while (it.next()) |a| {
        const class = classNameForAtom(a) orelse return null;
        if (name) |n| if (!std.mem.eql(u8, n, class)) return null;
        name = class;
    }
    return name;
}

fn transfer(insn: *Insn, types: []const TypeSet, trusted: bool, returns: ReturnTable) TypeSet {
    if (trusted) {
        if (trustedCallType(insn, types, returns)) |t| return t;
    }
    return switch (insn.data) {
        .alen, .loadi, .fixsign => .initOne(.fixnum),
        .loadbig => .initOne(.bignum),
        .fixnum_add => .initMany(&.{ .fixnum, .bignum }),
        .fixnum_add_imm => |x| if (x.saturate) .initOne(.fixnum) else .initMany(&.{ .fixnum, .bignum }),
        .loadfloat => .initOne(.flonum),
        // `anytostring` is `rb_obj_as_string_result`: a String or nothing.
        .loadstr, .anytostring, .concatstring => .initOne(.string),
        .loadsym => .initOne(.symbol),
        .loadencoding, .loadregexp, .toregexp, .getbackref => .top,
        .loadnil => .initOne(.nil),
        .loadtrue => .initOne(.true_),
        .loadfalse => .initOne(.false_),
        // Both go through `Value.fromBool`.
        .not, .lt, .lte, .gt, .gte, .tst, .eql, .istype, .param_given, .block_given => .initMany(&.{ .true_, .false_ }),
        .defined => .initMany(&.{ .string, .nil }),
        .new_array, .gather_rest => .initOne(.array),
        .new_hash => .initOne(.hash),
        .intern => .initOne(.symbol),
        .makeblock => .initOne(.block),
        .escape_env => .top,
        .escape_block => |x| types[x.block.resolve().id],
        .loadcref => .initOne(.cref),
        .loadfrozencore => .initOne(.object),
        .loadrootcbase => .initOne(.class),
        // The interpreter dispatches on this same table.
        .invokebuiltin => |x| primitive.table[x.index].returns,

        .phi => |p| {
            var set: TypeSet = .bottom;
            for (p.params.items) |param| set = set.meet(types[param.resolve().id]);
            return set;
        },

        .dup => |x| {
            const atom = atomForLayout(x.layout) orelse return types[x.in.resolve().id];
            return .initOne(atom);
        },

        .guardtype => |x| return types[x.in.resolve().id].intersect(x.types),
        .checktype => |x| {
            const in = types[x.in.resolve().id];
            return if (x.negate) in.without(x.types) else in.intersect(x.types);
        },

        // `loadblock` reads the frame's block slot, which is nil when the caller
        // passed no block. `param_layout` is not a Ruby value at all — it is a
        // packed CallInfo, and nothing asks it for a type.
        .loadblock,
        .param_layout,
        .newrange,
        .aset,
        .aget,
        .hset,
        .hget,
        .cset,
        .cget,
        .call,
        .define_method,
        .definesmethod,
        .define_module,
        .define_class,
        .define_sclass,
        .checkblock,
        .blockself,
        .invokeblock,
        .getparam,
        .get_ep,
        .getlocal,
        .setlocal,
        .get_global,
        .set_global,
        .getiv,
        .setiv,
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

/// The class a value is an instance of, by name: a subclass's instance counts, since a
/// builtin binds to the class it was written against. Apart from `TypeSet`, which is
/// about representation and has no atom for most classes.
pub const ClassFact = union(enum) {
    bottom,
    class: []const u8,
    top,

    pub fn join(a: ClassFact, b: ClassFact) ClassFact {
        return switch (a) {
            .bottom => b,
            .top => .top,
            .class => |x| switch (b) {
                .bottom => a,
                .top => .top,
                .class => |y| if (std.mem.eql(u8, x, y)) a else .top,
            },
        };
    }

    pub fn eql(a: ClassFact, b: ClassFact) bool {
        return switch (a) {
            .class => |x| b == .class and std.mem.eql(u8, x, b.class),
            else => std.meta.activeTag(a) == std.meta.activeTag(b),
        };
    }

    pub fn name(self: ClassFact) ?[]const u8 {
        return if (self == .class) self.class else null;
    }
};

fn classTransfer(insn: *Insn, types: []const TypeSet, classes: []const ClassFact) ClassFact {
    if (types[insn.id].isBottom()) return .bottom;
    if (atomClass(types[insn.id])) |name| return .{ .class = name };
    return switch (insn.data) {
        .guardtype => |x| if (x.class) |name| .{ .class = name } else classes[x.in.resolve().id],
        .checktype => |x| classes[x.in.resolve().id],
        .newrange => .{ .class = "Range" },
        .phi => |p| {
            var fact: ClassFact = .bottom;
            for (p.params.items) |param| fact = fact.join(classes[param.resolve().id]);
            return fact;
        },
        else => .top,
    };
}

/// `types` is `analyze`'s finished answer, which some classes are read off.
pub fn analyzeClasses(mem: std.mem.Allocator, rpo: []const *BasicBlock, types: []const TypeSet) ![]ClassFact {
    const classes = try mem.alloc(ClassFact, types.len);
    @memset(classes, .bottom);

    var changed = true;
    while (changed) {
        changed = false;
        for (rpo) |block| {
            var it = block.instructionIter(.{});
            while (it.next()) |insn| {
                const next = classTransfer(insn, types, classes);
                if (!next.eql(classes[insn.id])) {
                    classes[insn.id] = next;
                    changed = true;
                }
            }
        }
    }

    return classes;
}

pub fn analyze(mem: std.mem.Allocator, rpo: []const *BasicBlock, insn_count: u64, trusted: bool, returns: ReturnTable) ![]TypeSet {
    const types = try mem.alloc(TypeSet, insn_count);
    @memset(types, .bottom);

    var changed = true;
    while (changed) {
        changed = false;
        for (rpo) |block| {
            var it = block.instructionIter(.{});
            while (it.next()) |insn| {
                const next = transfer(insn, types, trusted, returns);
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
fn foldIndex(types: []const TypeSet, recv: *Insn, key: *Insn) ?ir.Instruction {
    const recv_type = types[recv.resolve().id];
    if (recv_type.isOnly(.array) and types[key.resolve().id].isOnly(.fixnum)) {
        return .{ .aget = .{ .recv = recv, .key = key } };
    }
    if (recv_type.isOnly(.hash)) return .{ .hget = .{ .recv = recv, .key = key } };
    return null;
}

const CallFold = enum { length, equal, index, succ, add, gte, gt, lte, lt, is_a, block_given };

const call_folds = std.StaticStringMap(CallFold).initComptime(.{
    .{ "length", .length },
    .{ "equal?", .equal },
    .{ "[]", .index },
    .{ "succ", .succ },
    .{ "+", .add },
    .{ ">=", .gte },
    .{ ">", .gt },
    .{ "<=", .lte },
    .{ "<", .lt },
    .{ "is_a?", .is_a },
    .{ "kind_of?", .is_a },
    .{ "block_given?", .block_given },
});

/// A value a `cond` found truthy can't be nil or false where only that branch reaches.
/// Guard it at the top of the branch and point the uses the branch dominates at the guard.
/// Only guards that pick up a use are made, so a second run over the same graph finds nothing.
pub fn narrowBranches(arena: std.mem.Allocator, rpo: []const *BasicBlock, types: []const TypeSet, dom: *const DominatorTree) !usize {
    var narrowed: usize = 0;
    for (rpo) |bb| {
        const term = bb.finishInsn() orelse continue;
        if (term.data != .cond) continue;
        const c = term.data.cond;
        const branch = c.truthy;
        if (branch == c.falsy or branch.predecessors.items.len != 1) continue;

        const cond_in = c.condition.resolve();
        const value = if (cond_in.data == .tst) cond_in.data.tst.in.resolve() else cond_in;
        const set = types[value.id];
        const narrow = set.withoutFalsy();
        // `top` would guard nearly everything for nothing a fold can use.
        if (set.eql(.top) or narrow.eql(set) or narrow.isBottom()) continue;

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
        if (guard != null) narrowed += 1;
    }
    return narrowed;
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

pub fn fold(rpo: []const *BasicBlock, types: []const TypeSet, classes: []const ClassFact, trusted: bool) usize {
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
                    } else if (overlap.isBottom()) {
                        insn.data = .{ .loadfalse = .{} };
                    } else continue;
                    folded += 1;
                },
                // A block that can't be nil can't raise, and the pure guard leaves it dead with its `makeblock`.
                .checkblock => |x| if (types[x.block.resolve().id].isOnly(.block)) {
                    insn.data = .{ .guardtype = .{ .in = x.block, .types = .initOne(.block) } };
                    folded += 1;
                },
                .tst => |x| {
                    const set = types[x.in.resolve().id];
                    if (set.definitelyTruthy()) {
                        insn.data = .{ .loadtrue = .{} };
                    } else if (set.definitelyFalsy()) {
                        insn.data = .{ .loadfalse = .{} };
                    } else continue;
                    folded += 1;
                },
                .cget => |x| if (trusted) {
                    if (foldIndex(types, x.recv, x.key)) |data| {
                        insn.data = data;
                        folded += 1;
                    }
                },
                .call => |call| {
                    // Only do call folding on trusted code (code that ignores monkey patches)
                    if (!trusted) continue;
                    // A builtin's own call into a builtin class, like CRuby's C calling
                    // `str_strlen` rather than dispatching `length`.
                    if (call.flags.static == null and !call.flags.super and !call.flags.dispatch) {
                        if (classes[call.recv.resolve().id].name()) |class| {
                            insn.data.call.flags.static = class;
                            folded += 1;
                        }
                    }
                    if (call.block != null) continue;
                    const kind = call_folds.get(call.name) orelse continue;

                    // Each rewrite overwrites the `.call` with an op that doesn't own a
                    // params slice; the discarded slice lives in the function arena, so
                    // it is reclaimed at teardown and nothing has to free it here.
                    switch (kind) {
                        .length => if (call.params.len == 0 and
                            types[call.recv.resolve().id].isOnly(.array))
                        {
                            insn.data = .{ .alen = .{ .ary = call.recv } };
                            folded += 1;
                        },
                        .equal => if (call.params.len == 1) {
                            insn.data = .{ .eql = .{ .lhs = call.recv, .rhs = call.params[0] } };
                            folded += 1;
                        },
                        .index => if (call.params.len == 1) {
                            if (foldIndex(types, call.recv, call.params[0])) |data| {
                                insn.data = data;
                                folded += 1;
                            }
                        },
                        .succ => if (call.params.len == 0 and
                            types[call.recv.resolve().id].isOnly(.fixnum))
                        {
                            insn.data = .{ .fixnum_add_imm = .{ .src = call.recv, .imm = 1 } };
                            folded += 1;
                        },
                        .add => if (call.params.len == 1) {
                            const lhs = types[call.recv.resolve().id];
                            const rhs = types[call.params[0].resolve().id];
                            if (lhs.isOnly(.string) and rhs.isOnly(.string)) {
                                insn.data = .{ .concatstring = .{ .lhs = call.recv, .rhs = call.params[0] } };
                                folded += 1;
                            } else if (lhs.isOnly(.fixnum) and rhs.isOnly(.fixnum)) {
                                insn.data = .{ .fixnum_add = .{ .lhs = call.recv, .rhs = call.params[0] } };
                                folded += 1;
                            }
                        },
                        .gte => if (call.params.len == 1 and
                            types[call.recv.resolve().id].isOnly(.fixnum) and
                            types[call.params[0].resolve().id].isOnly(.fixnum))
                        {
                            insn.data = .{ .gte = .{ .lhs = call.recv, .rhs = call.params[0] } };
                            folded += 1;
                        },
                        .gt => if (call.params.len == 1 and
                            types[call.recv.resolve().id].isOnly(.fixnum) and
                            types[call.params[0].resolve().id].isOnly(.fixnum))
                        {
                            insn.data = .{ .gt = .{ .lhs = call.recv, .rhs = call.params[0] } };
                            folded += 1;
                        },
                        .lte => if (call.params.len == 1 and
                            types[call.recv.resolve().id].isOnly(.fixnum) and
                            types[call.params[0].resolve().id].isOnly(.fixnum))
                        {
                            insn.data = .{ .lte = .{ .lhs = call.recv, .rhs = call.params[0] } };
                            folded += 1;
                        },
                        .lt => if (call.params.len == 1 and
                            types[call.recv.resolve().id].isOnly(.fixnum) and
                            types[call.params[0].resolve().id].isOnly(.fixnum))
                        {
                            insn.data = .{ .lt = .{ .lhs = call.recv, .rhs = call.params[0] } };
                            folded += 1;
                        },
                        .is_a => if (call.params.len == 1) {
                            const arg = call.params[0].resolve();
                            if (arg.data == .get_constant) {
                                if (typeSetForClassName(arg.data.get_constant.name)) |set| {
                                    insn.data = .{ .istype = .{ .in = call.recv, .types = set } };
                                    folded += 1;
                                }
                            }
                        },
                        .block_given => if (call.params.len == 0) {
                            insn.data = .{ .block_given = .{} };
                            folded += 1;
                        },
                    }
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
    // `@rbs!` comment in `src/builtin`, through `tool/gentypes/main.rb`. An empty
    // table would mean the generator ran and found nothing, which is a broken
    // build rather than a lattice with no opinions.
    const table = builtin_return_types;
    try std.testing.expect(table.rules.len > 0);

    // `Integer#succ` and `#pred` are `#:` lines above Ruby methods in
    // `numeric.rb`, and answer either kind of Integer, whichever kind asks.
    // `Array#length` and `String#length` are `@rbs!` members, because both are
    // defined in Zig and have no `def` to sit above, and promise a `fix`.
    const integer: TypeSet = .initMany(&.{ .fixnum, .bignum });
    try std.testing.expect(table.get(.fixnum, "succ", 0).?.eql(integer));
    try std.testing.expect(table.get(.bignum, "succ", 0).?.eql(integer));
    try std.testing.expect(table.get(.fixnum, "pred", 0).?.eql(integer));
    try std.testing.expect(table.get(.array, "length", 0).?.isOnly(.fixnum));
    try std.testing.expect(table.get(.string, "length", 0).?.isOnly(.fixnum));

    // `-> bool` is two atoms, so it proves neither `true` nor `false` — and is
    // still enough to decide truthiness, which is the question folds ask.
    const predicate = table.get(.fixnum, "zero?", 0).?;
    try std.testing.expect(predicate.eql(.initMany(&.{ .true_, .false_ })));
    try std.testing.expect(!predicate.definitelyTruthy());

    // `Integer#+` is overloads at one arity — `(Integer) -> Integer`,
    // `(Float) -> Float`, and Rational and Complex through `coerce` — and the
    // last two are only ever results, so they are plain objects.
    try std.testing.expect(table.get(.fixnum, "+", 1).?.eql(.initMany(&.{ .fixnum, .bignum, .flonum, .object })));
}

test "a rule answers only at the arity it was annotated at" {
    // `String#length` is `() -> Integer`. A one-argument `length` is a different
    // method, and a table that answered for it would be guessing.
    try std.testing.expect(builtin_return_types.get(.string, "length", 0) != null);
    try std.testing.expect(builtin_return_types.get(.string, "length", 1) == null);
}

test "the table answers with every overload a call could reach" {
    // Why `get` meets instead of taking the first match. `Array#*` is
    // `(Integer) -> Array | (String) -> String`: two rules at one arity, and
    // nothing the table records says which one a given call runs.
    const table: ReturnTable = .{
        .rules = &.{
            .{ .recv = .array, .name = "*", .min_arity = 1, .max_arity = 1, .result = .initOne(.array) },
            .{ .recv = .array, .name = "*", .min_arity = 1, .max_arity = 1, .result = .initOne(.string) },
            // A `*rest` overload: no upper bound, so no arity can miss it.
            .{ .recv = .array, .name = "pack", .min_arity = 0, .max_arity = null, .result = .initOne(.string) },
        },
    };

    try std.testing.expect(table.get(.array, "*", 1).?.eql(.initMany(&.{ .array, .string })));
    try std.testing.expect(table.get(.array, "*", 0) == null);
    try std.testing.expect(table.get(.array, "pack", 7).?.isOnly(.string));
    // The receiver is part of the key, not just the name.
    try std.testing.expect(table.get(.string, "*", 1) == null);
}

test "an annotation the lattice has no element for is dropped, not widened" {
    // `Object#nil?` is annotated in `nilclass.rb` and deliberately absent from
    // the table: every plain object is `.object`, so the rule would also claim a
    // subclass that overrode the method.
    try std.testing.expect(typeSetForClassName("Object") == null);
    try std.testing.expect(builtin_return_types.get(.object, "nil?", 0) == null);

    // The same goes for a return type with no atom. Dropping leaves the call at
    // ⊤, which is where `transfer`'s `.call` arm already had it.
    try std.testing.expect(typeSetForRbsName("untyped") == null);
    try std.testing.expect(typeSetForRbsName("self") == null);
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
    for ([_][]const u8{ "Float", "Symbol", "NilClass", "TrueClass", "FalseClass" }) |name| {
        const set = typeSetForRbsName(name) orelse return error.ImmediateNotNameable;
        try std.testing.expect(!set.isBottom());
        const atom = set.singleAtom() orelse return error.NotOneAtom;
        try std.testing.expect(atomForLayout(.object) != atom);
    }

    // And the heap classes still resolve, through the same one map.
    try std.testing.expect(typeSetForRbsName("Array").?.isOnly(.array));

    // `Integer` is an immediate and a heap layout at once, which a set-keyed
    // guard holds without changing shape.
    try std.testing.expect(typeSetForRbsName("Integer").?.eql(.initMany(&.{ .fixnum, .bignum })));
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
