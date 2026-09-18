const std = @import("std");
const ir = @import("ir.zig");
const Insn = ir.InstructionListNode;
const BasicBlock = @import("basic_block.zig").BasicBlock;
const Layout = @import("../object.zig").Layout;

pub const Atom = enum {
    fixnum,
    flonum,
    symbol,
    nil,
    true_,
    false_,
    string,
    array,
    hash,
    class,
    module,
    object,
    exception,
    data,
    io,
    cref,
    block,
};

/// The `Atom` a runtime `Layout` maps to, or `null` when the lattice has no
/// element for it. Only heap layouts the lattice can prove or refute appear here.
fn atomForLayout(layout: Layout) ?Atom {
    return switch (layout) {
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

const Atoms = std.EnumSet(Atom);

const falsy: Atoms = .initMany(&.{ .nil, .false_ });

/// An element of the lattice: every type a value might be at runtime.
pub const TypeSet = struct {
    atoms: Atoms,

    /// Nothing reaches this value.
    pub const bottom: TypeSet = .{ .atoms = .empty };

    /// Could be anything.
    pub const top: TypeSet = .{ .atoms = .full };

    pub fn initOne(atom: Atom) TypeSet {
        return .{ .atoms = .initOne(atom) };
    }

    pub fn initMany(atoms: []const Atom) TypeSet {
        return .{ .atoms = .initMany(atoms) };
    }

    pub fn meet(self: TypeSet, other: TypeSet) TypeSet {
        return .{ .atoms = self.atoms.unionWith(other.atoms) };
    }

    pub fn eql(self: TypeSet, other: TypeSet) bool {
        return self.atoms.eql(other.atoms);
    }

    pub fn contains(self: TypeSet, atom: Atom) bool {
        return self.atoms.contains(atom);
    }

    pub fn isBottom(self: TypeSet) bool {
        return self.atoms.count() == 0;
    }

    pub fn isOnly(self: TypeSet, atom: Atom) bool {
        return self.atoms.count() == 1 and self.contains(atom);
    }

    /// The single `Atom` this set contains, or null when it holds zero or more
    /// than one. Lets a caller key a table on a value's proven type.
    pub fn singleAtom(self: TypeSet) ?Atom {
        if (self.atoms.count() != 1) return null;
        var it = self.atoms.iterator();
        return it.next().?;
    }

    pub fn cannotBe(self: TypeSet, atom: Atom) bool {
        return !self.isBottom() and !self.contains(atom);
    }

    pub fn definitelyTruthy(self: TypeSet) bool {
        return !self.isBottom() and self.atoms.intersectWith(falsy).count() == 0;
    }

    pub fn definitelyFalsy(self: TypeSet) bool {
        return !self.isBottom() and self.atoms.subsetOf(falsy);
    }
};

/// A known result type for a `(receiver type, method)` pair. The declarative
/// stand-in for what an RBS `# @rbs () -> T` return annotation would later feed
/// in: hard-coded here for now, but `transfer` takes the table as a parameter so
/// the source can change without touching the analysis.
pub const ReturnRule = struct { recv: Atom, name: []const u8, result: Atom };

pub const ReturnTable = struct {
    rules: []const ReturnRule,

    pub fn get(self: ReturnTable, recv: Atom, name: []const u8) ?Atom {
        for (self.rules) |r| {
            if (r.recv == recv and std.mem.eql(u8, r.name, name)) return r.result;
        }
        return null;
    }

    pub fn hasName(self: ReturnTable, name: []const u8) bool {
        for (self.rules) |r| {
            if (std.mem.eql(u8, r.name, name)) return true;
        }
        return false;
    }
};

pub const builtin_return_types: ReturnTable = .{ .rules = &.{
    .{ .recv = .fixnum, .name = "succ", .result = .fixnum },
    .{ .recv = .fixnum, .name = "pred", .result = .fixnum },
    .{ .recv = .array, .name = "length", .result = .fixnum },
    .{ .recv = .string, .name = "length", .result = .fixnum },
} };

fn trustedCallType(insn: *Insn, types: []const TypeSet, returns: ReturnTable) ?TypeSet {
    const call = switch (insn.data) {
        .call => |c| c,
        else => return null,
    };
    if (call.block != null or call.params.len != 0) return null;
    if (!returns.hasName(call.name)) return null;

    const recv = types[call.recv.resolve().id];
    if (recv.isBottom()) return .bottom;
    if (recv.singleAtom()) |a| {
        if (returns.get(a, call.name)) |r| return .initOne(r);
    }
    return .top;
}

fn transfer(insn: *Insn, types: []const TypeSet, trusted: bool, returns: ReturnTable) TypeSet {
    if (trusted) {
        if (trustedCallType(insn, types, returns)) |t| return t;
    }
    return switch (insn.data) {
        // `loadi` lowers through `fixnum()`, and `fixaddi` asserts the sum still
        // fits — prizm has no bignum to fall out to.
        .alen, .loadi, .fixnum_add_imm => .initOne(.fixnum),
        .loadfloat => .initOne(.flonum),
        // `anytostring` is `rb_obj_as_string_result`: a String or nothing.
        .loadstr, .anytostring, .concatstring => .initOne(.string),
        .loadsym => .initOne(.symbol),
        .loadencoding, .loadregexp, .toregexp, .getbackref => .top,
        .loadnil => .initOne(.nil),
        .loadtrue => .initOne(.true_),
        .loadfalse => .initOne(.false_),
        // Both go through `Value.fromBool`.
        .tst, .eql, .islayout, .param_given => .initMany(&.{ .true_, .false_ }),
        .defined => .initMany(&.{ .string, .nil }),
        .new_array, .gather_rest => .initOne(.array),
        .new_hash => .initOne(.hash),
        .makeblock => .initOne(.block),
        .escape_env => .top,
        .loadcref => .initOne(.cref),
        .loadfrozencore => .initOne(.object),

        .phi => |p| {
            var set: TypeSet = .bottom;
            for (p.params.items) |param| set = set.meet(types[param.resolve().id]);
            return set;
        },

        inline .dup, .guardlayout => |x| {
            const atom = atomForLayout(x.layout) orelse return types[x.in.resolve().id];
            return .initOne(atom);
        },

        // `loadblock` reads the frame's block slot, which is nil when the caller
        // passed no block. `param_layout` is not a Ruby value at all — it is a
        // packed CallInfo, and nothing asks it for a type.
        .loadblock,
        .param_layout,
        .newrange,
        .aset,
        .aref,
        .call,
        .define_method,
        .definesmethod,
        .define_module,
        .define_class,
        .define_sclass,
        .checkblock,
        .blockself,
        .invokeblock,
        .invokebuiltin,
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
        .get_constant,
        .set_constant,
        .get_cbase,
        .getexception,
        .setexception,
        .alias,
        => .top,
    };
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

pub fn fold(rpo: []const *BasicBlock, types: []const TypeSet, trusted: bool) usize {
    var folded: usize = 0;

    for (rpo) |block| {
        var it = block.instructionIter(.{});
        while (it.next()) |insn| {
            switch (insn.data) {
                .islayout => |x| {
                    // The lattice reasons over `Atom`, not `Layout`; a layout with no
                    // corresponding atom (e.g. `.range`) is one the lattice can't decide,
                    // so leave the test in place.
                    const atom = atomForLayout(x.layout) orelse continue;
                    const set = types[x.in.resolve().id];
                    // Both directions are useful: `"#{1}"` proves an `islayout .string`
                    // false and keeps its dispatch.
                    if (set.isOnly(atom)) {
                        insn.data = .{ .loadtrue = .{} };
                    } else if (set.cannotBe(atom)) {
                        insn.data = .{ .loadfalse = .{} };
                    } else continue;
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
                .call => |call| {
                    // Only do call folding on trusted code (code that ignores monkey patches)
                    if (!trusted or call.block != null) continue;

                    if (call.params.len == 0 and
                        std.mem.eql(u8, call.name, "length") and
                        types[call.recv.resolve().id].isOnly(.array))
                    {
                        insn.data = .{ .alen = .{ .ary = call.recv } };
                        folded += 1;
                    }
                    else if (call.params.len == 1 and
                        std.mem.eql(u8, call.name, "==") and
                        types[call.recv.resolve().id].isOnly(.fixnum) and
                        types[call.params[0].resolve().id].isOnly(.fixnum))
                    {
                        insn.data = .{ .eql = .{ .lhs = call.recv, .rhs = call.params[0] } };
                        folded += 1;
                    }
                    else if (call.params.len == 1 and
                        std.mem.eql(u8, call.name, "[]") and
                        types[call.recv.resolve().id].isOnly(.array) and
                        types[call.params[0].resolve().id].isOnly(.fixnum))
                    {
                        insn.data = .{ .aref = .{ .recv = call.recv, .key = call.params[0] } };
                        folded += 1;
                    }
                    else if (call.params.len == 0 and
                        std.mem.eql(u8, call.name, "succ") and
                        types[call.recv.resolve().id].isOnly(.fixnum))
                    {
                        insn.data = .{ .fixnum_add_imm = .{ .src = call.recv, .imm = 1 } };
                        folded += 1;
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
