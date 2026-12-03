const std = @import("std");
const encoding = @import("../encoding.zig");
const regexp = @import("../regexp.zig");
const Function = @import("function.zig").Function;
const BasicBlock = @import("basic_block.zig").BasicBlock;
const Insn = @import("ir.zig").InstructionListNode;
const effect = @import("effect.zig");
const primitive = @import("../primitive.zig");
const source = @import("../source.zig");
const Layout = @import("../object.zig").Layout;
const TypeSet = @import("../object.zig").TypeSet;
const type_lattice = @import("type_lattice.zig");
pub const Effect = effect.Effect;
pub const OriginId = source.OriginId;

pub const InstructionList = std.DoublyLinkedList;

/// Dispatch metadata for a `call` instruction. Built once at the call site and
/// handed to the constructor — never patched in after the fact.
pub const CallFlags = struct {
    /// The call's receiver is `self` (implicit receiver or an explicit
    /// `self.foo`), so it may reach a private method.
    self_call: bool = true,
    /// A `super` call.
    super: bool = false,
    /// The final argument is a splat Array unpacked at the boundary.
    has_splat: bool = false,
    has_forward: bool = false,
    has_kwsplat: bool = false,
    /// Names of the trailing keyword arguments, in call order.
    kw_names: []const []const u8 = &.{},
    static: ?[]const u8 = null,
    final: ?[]const u8 = null,
    simple: bool = false,
    /// `Primitive.send`: a builtin asking for whatever the receiver's class defines,
    /// like CRuby's `rb_funcall`, so it is never made `static`.
    dispatch: bool = false,
};

/// A builtin class an `isbuiltin` can name, each one a field on `Runtime`.
pub const BuiltinOwner = enum(u8) {
    Class,
};

pub const DefinedKind = enum(u8) {
    constant,
    ivar,
    func,
    method,
    gvar,
    cvar,
};

pub const InstructionName = enum {
    alen,
    alias,
    aset,
    aget,
    hset,
    hget,
    cset,
    cget,
    call,
    callself,
    defined,
    define_method,
    definesmethod,
    define_module,
    define_class,
    define_sclass,
    eql,
    makeblock,
    escape_env,
    escape_block,
    checkblock,
    blockself,
    invokeblock,
    invokebuiltin,
    add,
    sub,
    mul,
    div,
    saturating_add,
    fixsign,
    getparam,
    param_layout,
    param_given,
    gather_rest,
    get_ep,
    getlocal,
    setlocal,
    get_global,
    set_global,
    getiv,
    setiv,
    getselfiv,
    setselfiv,
    getclassiv,
    getivtype,
    getselfivtype,
    getboundtype,
    getselfboundtype,
    setclassiv,
    cond,
    jump,
    leave,
    throw,
    get_constant,
    set_constant,
    get_cbase,
    loadi,
    loadfloat,
    loadstr,
    loadbig,
    loadencoding,
    loadregexp,
    toregexp,
    getbackref,
    dup,
    anytostring,
    concatstring,
    loadsym,
    loadnil,
    loadtrue,
    loadfalse,
    loadcref,
    loadself,
    loadfrozencore,
    loadrootcbase,
    loadblock,
    block_given,
    new_hash,
    new_array,
    newrange,
    getexception,
    setexception,
    phi,
    tst,
    istype,
    isbuiltin,
    bindtype,
    guardtype,
    demote,
    checktype,
    checkcmp,
    checkdecl,
    checkivar,
    checkselfivar,
    gte,
    gt,
    lte,
    lt,
    not,
    intern,
    allocate,
};

/// Forward iterator over an instruction's value inputs. Up to three fixed
/// operands (`head` — a call's receiver, a cond's condition, a leave/tst input
/// — then `head2`, then `head3`) are yielded first, then any variadic operands
/// (`rest` — call args or phi params). Instructions with no value inputs yield
/// nothing.
///
/// Fixed slots rather than a `rest` slice, because `rest` has to point at
/// storage that outlives the iterator and `inputIter` takes its instruction by
/// value: `call` and `phi` get away with it only because an `ArrayList`'s items
/// live on the heap. A fixed group with nowhere to borrow from — `set_constant`'s
/// owner and value, `define_class`'s cbase/cref/superclass — needs slots of its own.
pub const InputIter = struct {
    head: ?*Insn = null,
    head2: ?*Insn = null,
    head3: ?*Insn = null,
    rest: []const *Insn = &[_]*Insn{},
    idx: usize = 0,

    fn setFixed(self: *InputIter, comptime i: usize, insn: *Insn) void {
        switch (i) {
            0 => self.head = insn,
            1 => self.head2 = insn,
            2 => self.head3 = insn,
            else => @compileError("instruction has more than 3 fixed operands; widen InputIter"),
        }
    }

    pub fn next(self: *InputIter) ?*Insn {
        if (self.head) |h| {
            self.head = null;
            return h;
        }
        if (self.head2) |h| {
            self.head2 = null;
            return h;
        }
        if (self.head3) |h| {
            self.head3 = null;
            return h;
        }
        if (self.idx < self.rest.len) {
            defer self.idx += 1;
            return self.rest[self.idx];
        }
        return null;
    }
};

pub const ThrowKind = union(enum) {
    /// From the frame this many lexical scopes out.
    @"return": u16,
    /// From the frame the block was passed to.
    @"break",
};

pub const Arith = struct {
    lhs: *Insn,
    rhs: *Insn,
};

pub const Instruction = union(InstructionName) {
    alen: struct {
        ary: *Insn,
    },
    alias: struct {
        cref: *Insn,
        new_name: *Insn,
        old_name: *Insn,
    },
    /// Direct `recv[key] = value` on an Array — no method dispatch. `recv` must be
    /// an Array and `key` a Fixnum. `Array#[]=` semantics: a store past the end grows it.
    aset: struct {
        recv: *Insn,
        key: *Insn,
        value: *Insn,
    },
    /// Direct `recv[key]` element read — no method dispatch. Sound only when
    /// `recv` is known to be an Array (guard with `istype` first). `Array#[]`
    /// semantics: nil for an in-bounds miss / past the end.
    aget: struct {
        recv: *Insn,
        key: *Insn,
    },
    /// Direct `recv[key] = value` on a Hash — no method dispatch. `key` must be one
    /// whose `hash`/`eql?` runs no Ruby (see `heap_ssa.isSafeHashKey`).
    hset: struct {
        recv: *Insn,
        key: *Insn,
        value: *Insn,
    },
    /// `Hash#[]` on a known Hash, without dispatching `[]` itself. The key's
    /// `hash`/`eql?` may still run Ruby, so this is a call as far as effects go.
    hget: struct {
        recv: *Insn,
        key: *Insn,
    },
    cset: struct {
        recv: *Insn,
        key: *Insn,
        value: *Insn,
    },
    cget: struct {
        recv: *Insn,
        key: *Insn,
    },
    call: struct {
        recv: *Insn,
        name: []const u8,
        params: []*Insn,
        block: ?*Insn = null,
        flags: CallFlags = .{},
    },

    /// A call on the frame's `self`, which it reads for itself.
    callself: struct {
        name: []const u8,
        params: []*Insn,
        block: ?*Insn = null,
        flags: CallFlags = .{},
    },

    defined: struct {
        // The thing definedness is tested *on* — the pre-evaluated receiver or
        // constant-path parent. `what` is the statically-known name we look for on
        // it (always a compile-time symbol in Ruby; never a runtime value).
        on: *Insn,
        caller: *Insn,
        what: []const u8,
        kind: DefinedKind,
    },

    /// Installs into the running frame's cref, so it takes no operands.
    define_method: struct {
        name: []const u8,
        func: *Function,
    },

    definesmethod: struct {
        recv: *Insn,
        name: []const u8,
        cref: *Insn,
        func: *Function,
    },

    define_module: struct {
        cbase: *Insn,
        name: []const u8,
        cref: *Insn,
        func: *Function,
    },

    define_class: struct {
        cbase: *Insn,
        name: []const u8,
        cref: *Insn,
        /// `nil` means Object. Always an operand rather than an optional so the
        /// encoded word has one shape.
        superclass: *Insn,
        func: *Function,
    },

    define_sclass: struct {
        recv: *Insn,
        cref: *Insn,
        func: *Function,
    },

    eql: struct {
        lhs: *Insn,
        rhs: *Insn,
    },

    /// Materialize an RBlock: the compiled body plus the three values its
    /// invocation re-establishes. `block` is the *creator's* block (a
    /// `loadblock`), captured so `yield` inside the block reaches the
    /// enclosing method's block.
    makeblock: struct {
        self: *Insn,
        cref: *Insn,
        ep: *Insn, // The env this block captures
        func: *Function,
    },

    escape_env: struct {
        cur: *Insn,
    },

    escape_block: struct {
        block: *Insn,
    },

    checkblock: struct {
        block: *Insn,
    },

    blockself: struct {
        block: *Insn,
    },

    invokeblock: struct {
        block: *Insn,
        self: *Insn,
        params: []*Insn,
        pair: bool = false,
        splat: bool = false,
        kwsplat: bool = false,
    },

    invokebuiltin: struct {
        index: u16,
        name: []const u8,
        params: []*Insn,
    },

    /// Integer arithmetic on two Integers, Fixnum or Bignum; the answer is a Bignum
    /// once it no longer fits. `div` floors, and raises `ZeroDivisionError`.
    add: Arith,
    sub: Arith,
    mul: Arith,
    div: Arith,

    /// A Fixnum plus a constant, clamped to the Fixnum range rather than promoted,
    /// so the result is still a Fixnum. For counters a builtin knows stay small.
    saturating_add: struct {
        src: *Insn,
        imm: i16,
    },

    /// The sign of a Fixnum: -1, 0 or 1. `in` must already be known to be one.
    fixsign: struct {
        in: *Insn,
    },

    getparam: struct {
        index: usize,
    },

    param_layout: struct {},

    /// Did the call fill this parameter's slot? `raw` is the slot's `getparam`: every
    /// producer writes `absent` into a declared slot nothing arrived for, so the test is
    /// the whole question. An explicit `nil` is a supplied argument and reads as given.
    param_given: struct {
        raw: *Insn,
    },

    gather_rest: struct {
        layout: *Insn,
        first: u16,
        slots: []*Insn,
    },

    get_ep: struct {
        depth: u16,
    },

    getlocal: struct {
        ep: *Insn,
        offset: u16,
    },

    setlocal: struct {
        ep: *Insn,
        offset: u16,
        value: *Insn,
    },

    get_global: struct {
        name: []const u8,
    },

    set_global: struct {
        name: []const u8,
        value: *Insn,
    },

    getiv: struct {
        recv: *Insn,
        name: []const u8,
    },

    setiv: struct {
        recv: *Insn,
        name: []const u8,
        value: *Insn,
    },

    /// An ivar of the frame's `self`.
    getselfiv: struct {
        name: []const u8,
    },

    setselfiv: struct {
        name: []const u8,
        value: *Insn,
    },

    getclassiv: struct {
        recv: *Insn,
        name: []const u8,
    },

    /// The declared type of `recv`'s ivar `name`, nil when it has none.
    getivtype: struct {
        recv: *Insn,
        name: []const u8,
    },

    /// `getivtype` on the frame's `self`.
    getselfivtype: struct {
        name: []const u8,
    },

    /// The type argument `recv` was bound with at position `index`, nil when it
    /// wasn't bound. Only `checkdecl` and `checkivar` read it.
    getboundtype: struct {
        recv: *Insn,
        index: u8,
    },

    /// `getboundtype` on the frame's `self`.
    getselfboundtype: struct {
        index: u8,
    },

    setclassiv: struct {
        recv: *Insn,
        name: []const u8,
        value: *Insn,
    },

    cond: struct {
        condition: *Insn,
        truthy: *BasicBlock,
        falsy: *BasicBlock,
    },

    jump: struct {
        target: *BasicBlock,
    },

    leave: struct {
        in: *Insn,
    },

    /// A `leave` from some frame other than this one.
    throw: struct {
        in: *Insn,
        kind: ThrowKind,
    },

    get_constant: struct {
        owner: *Insn,
        name: []const u8,

        pub fn builtinTypes(self: @This(), trusted: bool) ?TypeSet {
            if (!trusted and self.owner.resolve().data != .loadrootcbase) return null;
            return type_lattice.typeSetForClassName(self.name);
        }
    },

    set_constant: struct {
        owner: *Insn,
        name: []const u8,
        value: *Insn,
    },

    get_cbase: struct {
        cref: *Insn,
    },

    loadi: struct {
        val: u64,
    },

    loadfloat: struct {
        val: f64,
    },

    /// The frozen literal itself, straight out of the ISeq's constant pool. Does
    /// not allocate; `dup` is what makes a mutable copy. `enc` is the source
    /// file's encoding, or what a `FORCED_*_ENCODING` flag made of it.
    loadstr: struct {
        val: []const u8,
        enc: encoding.Enc,
    },

    loadbig: struct {
        digits: []const u64,
        negative: bool,
    },

    /// `__ENCODING__`. The shared `Encoding` object, which the runtime already
    /// keeps rooted, so it costs a constant pool slot and no allocation.
    loadencoding: struct {
        enc: encoding.Index,
    },

    /// A regexp literal. Compiled by Onigmo once, when the ISeq's constant pool
    /// is materialized, and shared from there — the same object every time the
    /// literal is evaluated, as in CRuby.
    loadregexp: struct {
        val: []const u8,
        enc: encoding.Enc,
        options: regexp.Options,
    },

    /// `/#{x}/` — build a `Regexp` from a String computed at run time. Unlike
    /// `loadregexp` this compiles the pattern on every evaluation, and can raise
    /// `RegexpError` when the interpolated text is not a valid pattern.
    toregexp: struct {
        val: *Insn,
        options: regexp.Options,
        enc: ?encoding.Enc = null,
    },

    /// `$1`, `$&`, `` $` ``, `$'`, `$+` — a piece of the last match. Reads `$~`,
    /// so it is not a constant even though it takes no operand.
    getbackref: struct {
        which: regexp.Backref,
    },

    dup: struct {
        in: *Insn,
        layout: Layout,
    },

    anytostring: struct {
        recv: *Insn,
        str: *Insn,
    },

    concatstring: struct {
        lhs: *Insn,
        rhs: *Insn,
    },

    loadsym: struct {
        name: []const u8,
    },

    loadnil: struct {},

    loadtrue: struct {},

    loadfalse: struct {},

    loadcref: struct {},
    /// `self`, read from the frame header.
    loadself: struct {},

    loadfrozencore: struct {},

    loadrootcbase: struct {},

    /// The block `yield` means. `maybe_bmethod`: compiled in a block body, which a
    /// `define_method` may be running, so the frame has to be asked.
    loadblock: struct { maybe_bmethod: bool = false },

    block_given: struct {},

    new_hash: struct {
        size: *Insn,
    },

    new_array: struct {
        size: *Insn,
    },

    /// `begin..end` (or `begin...end` when `exclude`). Runtime construction, for
    /// when a bound is dynamic; constant-bound ranges could later be a pooled
    /// literal load instead.
    newrange: struct {
        begin: *Insn,
        end: *Insn,
        exclude: bool,
    },

    getexception: struct {},

    setexception: struct {
        in: *Insn,
    },

    phi: struct {
        // The one genuinely dynamic operand list: Braun SSA appends phi operands
        // incrementally as predecessors are discovered/sealed, so this stays an
        // ArrayList while the call family carries plain slices.
        params: std.ArrayList(*Insn),
    },

    tst: struct {
        in: *Insn,
    },

    /// Whether `in` has one of `types`' atoms or is a kind of `class`: `checkdecl`'s
    /// test, without the raise.
    istype: struct {
        in: *Insn,
        types: TypeSet,
        class: ?*Insn = null,
    },

    /// Whether `recv.name` dispatches to the builtin method `owner` defines.
    isbuiltin: struct {
        recv: *Insn,
        name: []const u8,
        owner: BuiltinOwner,
    },

    /// Type argument `index` of `count` for a fresh `obj`, `Box.new #: Box[...]`:
    /// moves its shape one argument down the bound-type edges.
    bindtype: struct {
        obj: *Insn,
        class: ?*Insn = null,
        atoms: TypeSet,
        index: u8,
        count: u8,
    },

    /// Asserts `in` is one of `types`'s atoms. A builtin method's `self` guard also
    /// names the class `in` is an instance of, which nothing checks: only that
    /// class's methods are ever run on it.
    guardtype: struct {
        in: *Insn,
        types: TypeSet,
    },

    demote: struct {
        in: *Insn,
    },

    /// A `guardtype` that raises instead of asserting: `TypeError: no implicit
    /// conversion of X into Y` on a miss — `Primitive.coerce_to`.
    checktype: struct {
        in: *Insn,
        types: TypeSet,
    },

    /// `in` unless it is nil, which raises `ArgumentError: comparison of lhs with rhs
    /// failed` — `Primitive.rb_ensure_cmp`, CRuby's `ensure_cmp`.
    checkcmp: struct {
        in: *Insn,
        lhs: *Insn,
        rhs: *Insn,
    },

    /// A declared type, checked: `in` when it has one of `types`' atoms or is a kind
    /// of `class`, and a fatal `TypeError` naming both types otherwise.
    checkdecl: struct {
        in: *Insn,
        types: TypeSet,
        class: ?*Insn = null,
        /// A `getboundtype`, which also passes, or passes anything when nil.
        bound_type: ?*Insn = null,
    },

    /// `checkdecl` against a `getivtype`, which passes anything when nil. `recv`
    /// is whose type arguments a declared type parameter reads.
    checkivar: struct {
        in: *Insn,
        ivtype: *Insn,
        recv: *Insn,
    },

    /// `checkivar` on the frame's `self`.
    checkselfivar: struct {
        in: *Insn,
        ivtype: *Insn,
    },

    gte: struct {
        lhs: *Insn,
        rhs: *Insn,
    },

    gt: struct {
        lhs: *Insn,
        rhs: *Insn,
    },

    lte: struct {
        lhs: *Insn,
        rhs: *Insn,
    },

    lt: struct {
        lhs: *Insn,
        rhs: *Insn,
    },

    not: struct {
        in: *Insn,
    },

    intern: struct {
        recv: *Insn,
    },

    /// Allocate an instance of `class` (already proven a Class by `isbuiltin`).
    allocate: struct {
        class: *Insn,
    },

    pub fn inputIter(self: *const Instruction) InputIter {
        var iter: InputIter = .{};
        switch (self.*) {
            inline else => |payload| {
                const info = @typeInfo(@TypeOf(payload)).@"struct";
                comptime var fixed: usize = 0;
                inline for (info.field_names, info.field_types) |name, F| {
                    if (F == *Insn) {
                        iter.setFixed(fixed, @field(payload, name));
                        fixed += 1;
                    } else if (F == ?*Insn) {
                        // Reserve the slot at comptime regardless; fill it only when
                        // the optional operand is actually present (a blockless call).
                        if (@field(payload, name)) |p| iter.setFixed(fixed, p);
                        fixed += 1;
                    } else if (F == []*Insn) {
                        iter.rest = @field(payload, name);
                    } else if (F == std.ArrayList(*Insn)) {
                        iter.rest = @field(payload, name).items;
                    }
                }
            },
        }
        return iter;
    }

    /// Rewrite every value operand in place through `f`.
    ///
    /// We need this for resolving all operands (rewriting forwarded phis).
    pub fn mapOperands(self: *Instruction, ctx: anytype, comptime f: fn (@TypeOf(ctx), *Insn) *Insn) void {
        switch (self.*) {
            inline else => |*payload| {
                const info = @typeInfo(@TypeOf(payload.*)).@"struct";
                inline for (info.field_names, info.field_types) |name, F| {
                    if (F == *Insn) {
                        const slot = &@field(payload, name);
                        slot.* = f(ctx, slot.*);
                    } else if (F == ?*Insn) {
                        if (@field(payload, name)) |p| @field(payload, name) = f(ctx, p);
                    } else if (F == []*Insn) {
                        for (@field(payload, name)) |*p| p.* = f(ctx, p.*);
                    } else if (F == std.ArrayList(*Insn)) {
                        for (@field(payload, name).items) |*p| p.* = f(ctx, p.*);
                    }
                }
            },
        }
    }

    /// display name for printers
    pub fn mnemonic(self: *const Instruction) []const u8 {
        return switch (self.*) {
            .loadi => "iconst",
            .loadfloat => "fconst",
            .loadstr => "sconst",
            .loadbig => "bconst",
            .dup => "dup",
            .loadencoding => "encconst",
            .loadregexp => "reconst",
            .toregexp => "toregexp",
            .getbackref => "getbackref",
            .anytostring => "anytostring",
            .concatstring => "concatstring",
            .loadsym => "symconst",
            .loadnil => "nil",
            .loadtrue => "true",
            .loadfalse => "false",
            .loadcref => "cref",
            .loadself => "self",
            .loadfrozencore => "frozencore",
            .loadrootcbase => "rootcbase",
            .loadblock => "block",
            .block_given => "block_given",
            .getexception => "getexc",
            .setexception => "setexc",
            .getparam => "param",
            .get_constant => "getconst",
            .set_constant => "setconst",
            .get_global => "getglobal",
            .set_global => "setglobal",
            .define_method => "def_method",
            .definesmethod => "def_smethod",
            .define_class => "def_class",
            .define_sclass => "def_sclass",
            .define_module => "def_module",
            .makeblock => "mkblock",
            .checkblock => "ckblock",
            .blockself => "blkself",
            .invokeblock => "invkblock",
            .cond => "brif",
            .leave => "return",
            else => @tagName(self.*),
        };
    }

    pub fn effectsOf(self: *const Instruction) Effect {
        return switch (self.*) {
            // Pure: no reads or writes of any heap.
            .eql,
            .loadi,
            .loadfloat,
            .loadsym,
            .loadnil,
            .loadtrue,
            .loadfalse,
            .loadcref,
            .loadfrozencore,
            .loadrootcbase,
            .loadblock,
            .block_given,
            .blockself,
            .getparam,
            // Recovers the caller's `CallInfo` from immutable frame/ISeq state — a pure
            // read, so an unused one is dead. `param_given` reads an argument slot,
            // which nothing writes after the frame is entered, so it is pure too.
            .param_layout,
            .param_given,
            .get_ep,
            .phi,
            .tst,
            .gte,
            .gt,
            .lte,
            .lt,
            .not,
            .guardtype,
            .demote,
            .fixsign,
            .loadstr,
            .loadbig,
            .loadencoding,
            .loadregexp,
            => .Empty,

            .add, .sub, .mul => Effect.writeOnly(.Allocator),
            .div => Effect.writeOnly(effect.AbstractHeap.Allocator.unionWith(.Raise)),
            .saturating_add => .Empty,

            // Fresh allocations: `Allocator` only, so an unused one is dead. `gather_rest`
            // reads only incoming argument registers (not the heap) and allocates the
            // rest Array.
            .intern, .dup, .makeblock, .new_hash, .new_array, .newrange, .gather_rest, .concatstring, .anytostring => Effect.writeOnly(.Allocator),

            // Both lift a frame's env onto the heap: they allocate, and they write
            // locals (of an *outer* frame, in `escape_block`'s case), so neither is
            // dead when its result is unused.
            .escape_env, .escape_block => Effect.readWrite(.Locals, effect.AbstractHeap.Allocator),

            // Allocates, and raises `RegexpError` on a pattern Onigmo rejects.
            // Allocates the substring, and reads the `$~` global.
            .getbackref => Effect.readWrite(.Heap, effect.AbstractHeap.Allocator),
            .toregexp => Effect.readWrite(.Empty, effect.AbstractHeap.Allocator.unionWith(.Control)),

            // Env frame slots.
            .getlocal => Effect.readOnly(.Locals),
            .setlocal => Effect.writeOnly(.Locals),
            // Both raise from a non-main Ractor for a global it may not touch, but
            // reading a Ractor-local one never raises. Writing one can (`$/ = 1`).
            .get_global => |x| if (@import("../ractor.zig").isLocalGlobal(x.name)) Effect.readOnly(.Heap) else Effect.readWrite(.Heap, .Raise),
            .loadself => Effect.readOnly(.Self),
            .set_global => Effect.writeOnly(effect.AbstractHeap.Heap.unionWith(.Raise)),

            // Constant table. `get_constant` can raise NameError, so it writes
            // `Raise` (which is what keeps it critical); `get_cbase` cannot.
            .get_constant => Effect.readWrite(.Constant, .Raise),
            .set_constant => Effect.writeOnly(.Constant),
            .get_cbase => Effect.readOnly(.Constant),

            .defined => |x| switch (x.kind) {
                .constant => Effect.readOnly(.Constant),
                .ivar, .func, .method, .cvar => Effect.readOnly(.Heap),
                // Raises from a non-main Ractor, like a read.
                .gvar => Effect.readWrite(.Heap, .Raise),
            },

            .aset, .hset, .setiv, .setselfiv, .setclassiv => Effect.promote(.Heap),
            .getiv, .getselfiv => Effect.readOnly(.Heap),
            .getclassiv => Effect.readOnly(.Heap),
            .getivtype => Effect.readOnly(.Heap),
            .getboundtype, .getselfboundtype, .getselfivtype => Effect.readOnly(.Heap),
            .aget => Effect.readOnly(.Heap),
            .alen => Effect.readOnly(.Heap),

            // Reads and writes `errinfo` (the fiction of a write keeps a dead one
            // from being dropped, matching the pre-split behavior).
            .getexception => Effect.promote(.Errinfo),
            // Writes `errinfo`
            .setexception => Effect.writeOnly(.Errinfo),

            // Terminators transfer control but never unwind.
            .jump, .cond, .leave => Effect.writeOnly(.Branch),
            .throw => Effect.writeOnly(effect.AbstractHeap.Branch.unionWith(.Raise)),

            // Raises `LocalJumpError`, which is what keeps it critical.
            .checkblock => Effect.writeOnly(.Raise),

            // Raises on a miss, which is what keeps a check whose result goes unused
            // from being dropped. Building the message calls no Ruby.
            .checktype, .checkcmp => Effect.writeOnly(.Raise),
            // The same, and `kind_of?` reads the class's ancestry.
            .checkdecl => .{ .read = .{ .b = effect.bits.Heap }, .write = .{ .b = effect.bits.Raise } },
            // The same, and the declared class is a constant path looked up at the check.
            .checkivar, .checkselfivar => .{ .read = .{ .b = effect.bits.Heap | effect.bits.Constant }, .write = .{ .b = effect.bits.Raise } },
            .istype => |x| if (x.class == null) .Empty else Effect.readOnly(.Heap),
            .isbuiltin => Effect.readOnly(.Heap),
            // Changes the object's shape, and raises on a count the class doesn't declare.
            .bindtype => .{ .read = .{ .b = effect.bits.Heap }, .write = .{ .b = effect.bits.Heap | effect.bits.Raise | effect.bits.Allocator } },

            // Defining a method allocates the entry and can `Raise` — FrozenError
            // on a frozen class, and the `method_added` hook is arbitrary Ruby, so
            // it can also touch `Constant`/`Heap`. What it *cannot* reach is this
            // frame's `Locals` (no binding leak, TracePoint aside), so a getlocal
            // may forward across it; and it does not `Branch`.
            .define_method => .{
                .read = .{ .b = effect.bits.Constant | effect.bits.Heap },
                .write = .{ .b = effect.bits.Allocator | effect.bits.Raise | effect.bits.Constant | effect.bits.Heap | effect.bits.Reenter },
            },

            // A leaf primitive is assumed to touch everything a call can, except
            // that it never runs Ruby and so leaves the register file alone.
            .allocate => .{
                .read = .Any,
                .write = effect.AbstractHeap.Any.exclude(.Reenter),
            },
            .invokebuiltin => |x| if (primitive.all_table[x.index].reenters) .Any else .{
                .read = .Any,
                .write = effect.AbstractHeap.Any.exclude(.Reenter),
            },

            // Arbitrary user code: assume it touches everything.
            .call,
            .callself,
            .invokeblock,
            .hget,
            .cset,
            .cget,
            .definesmethod,
            .define_class,
            .define_sclass,
            .define_module,
            .alias,
            => .Any,
        };
    }

    pub fn isJump(self: *const Instruction) bool {
        return switch (self.*) {
            .jump, .cond => true,
            else => false,
        };
    }

    pub fn isReturn(self: *const Instruction) bool {
        return switch (self.*) {
            .leave, .throw => true,
            else => false,
        };
    }

    /// The method a `call` or `callself` names.
    pub fn callName(self: *const Instruction) ?[]const u8 {
        return switch (self.*) {
            inline .call, .callself => |x| x.name,
            else => null,
        };
    }

    pub fn isCall(self: *const Instruction) bool {
        return switch (self.*) {
            .call, .callself => true,
            else => false,
        };
    }

    /// Registers an instruction overwrites besides its own result. `args` is a leaf
    /// call: the first `n` argument registers, which it stages, and the return one.
    pub const Clobbers = union(enum) { none, all, args: u8 };

    pub fn clobbers(self: *const Instruction) Clobbers {
        if (self.effectsOf().write.overlaps(.Reenter)) return .all;
        return switch (self.*) {
            .invokebuiltin => |x| .{ .args = @intCast(x.params.len) },
            else => .none,
        };
    }

    /// Do we need to save live regs across this instruction?
    pub fn clobbersRegisters(self: *const Instruction) bool {
        return self.clobbers() != .none;
    }

    /// `lt`, `lte`, `gt` or `gte`.
    pub fn isComparison(self: *const Instruction) bool {
        return switch (self.*) {
            .lt, .lte, .gt, .gte => true,
            else => false,
        };
    }

    pub fn isPhi(self: *const Instruction) bool {
        return switch (self.*) {
            .phi => true,
            else => false,
        };
    }

    pub fn deinit(self: *Instruction, alloc: std.mem.Allocator) void {
        switch (self.*) {
            // `.call`/`.invokeblock`/`.invokebuiltin` param slices and
            // `.gather_rest` slots live in the function arena (bulk-freed with the
            // rest of the IR), so nothing frees them here. `.phi` params are a
            // growing ArrayList on `alloc`, so they still deinit individually.
            .phi => |*x| x.params.deinit(alloc),
            else => {},
        }
    }
};

pub const InstructionId = usize;

pub const InstructionListNode = struct {
    node: std.DoublyLinkedList.Node,
    id: InstructionId,
    data: Instruction,
    // Forwarding alias
    alias: ?*InstructionListNode = null,

    origin: OriginId = .none,

    /// The value behind any type guards: a guard narrows what is known about an object
    /// without making it a different one.
    pub fn object(self: *InstructionListNode) *InstructionListNode {
        var cur = self.resolve();
        while (true) {
            cur = switch (cur.data) {
                .guardtype => |g| g.in.resolve(),
                .demote => |d| d.in.resolve(),
                else => return cur,
            };
        }
    }

    pub fn resolve(self: *InstructionListNode) *InstructionListNode {
        var cur = self;
        while (cur.alias) |a| cur = a;
        var walker = self;
        while (walker.alias) |a| {
            walker.alias = cur;
            walker = a;
        }
        return cur;
    }

    pub fn outId(self: *const InstructionListNode) ?InstructionId {
        return if (self.data.isJump() or self.data.isReturn())
            null
        else
            self.id;
    }

    pub fn isPhi(self: *const InstructionListNode) bool {
        return self.data.isPhi();
    }

    pub fn isComparison(self: *const InstructionListNode) bool {
        return self.data.isComparison();
    }

    pub fn isCond(self: *const InstructionListNode) bool {
        return self.data == .cond;
    }

    pub fn isJump(self: *const InstructionListNode) bool {
        return self.data == .jump;
    }

    pub fn isCritical(self: *const InstructionListNode) bool {
        return self.data.effectsOf().writesObservable();
    }
};

fn dummyNode(id: usize) InstructionListNode {
    return .{ .node = .{}, .id = id, .data = .{ .loadnil = .{} } };
}

test "inputIter: call yields recv then params in order" {
    const alloc = std.testing.allocator;

    var recv = dummyNode(0);
    var arg0 = dummyNode(1);
    var arg1 = dummyNode(2);

    var params: std.ArrayList(*Insn) = .empty;
    defer params.deinit(alloc);
    try params.append(alloc, &arg0);
    try params.append(alloc, &arg1);

    const insn: Instruction = .{ .call = .{ .recv = &recv, .name = "+", .params = params.items } };

    var it = insn.inputIter();
    try std.testing.expectEqual(&recv, it.next().?);
    try std.testing.expectEqual(&arg0, it.next().?);
    try std.testing.expectEqual(&arg1, it.next().?);
    try std.testing.expectEqual(null, it.next());
}

test "inputIter: single-operand instructions yield exactly that operand" {
    var op = dummyNode(0);

    const insns = [_]Instruction{
        .{ .cond = .{ .condition = &op, .truthy = undefined, .falsy = undefined } },
        .{ .leave = .{ .in = &op } },
        .{ .tst = .{ .in = &op } },
    };

    for (insns) |insn| {
        var it = insn.inputIter();
        try std.testing.expectEqual(&op, it.next().?);
        try std.testing.expectEqual(null, it.next());
    }
}

test "inputIter: set_constant yields its owner then its value" {
    var owner = dummyNode(0);
    var value = dummyNode(1);

    const insn: Instruction = .{ .set_constant = .{
        .owner = &owner,
        .name = "Foo",
        .value = &value,
    } };

    var it = insn.inputIter();
    try std.testing.expectEqual(&owner, it.next().?);
    try std.testing.expectEqual(&value, it.next().?);
    try std.testing.expectEqual(null, it.next());
}

test "inputIter: define_method yields nothing" {
    const insn: Instruction = .{ .define_method = .{
        .name = "foo",
        .func = undefined,
    } };

    // The interpreter reads the frame's cref itself, so no register is held live
    // across the definition.
    var it = insn.inputIter();
    try std.testing.expectEqual(null, it.next());
}

test "inputIter: define_class yields cbase, cref, then superclass" {
    var cbase = dummyNode(0);
    var cref = dummyNode(1);
    var superclass = dummyNode(2);

    const insn: Instruction = .{ .define_class = .{
        .cbase = &cbase,
        .name = "Foo",
        .cref = &cref,
        .superclass = &superclass,
        .func = undefined,
    } };

    // All three are real operands the register allocator has to keep live to
    // the definition.
    var it = insn.inputIter();
    try std.testing.expectEqual(&cbase, it.next().?);
    try std.testing.expectEqual(&cref, it.next().?);
    try std.testing.expectEqual(&superclass, it.next().?);
    try std.testing.expectEqual(null, it.next());
}

test "inputIter: phi yields every param" {
    const alloc = std.testing.allocator;

    var a = dummyNode(0);
    var b = dummyNode(1);

    var params: std.ArrayList(*Insn) = .empty;
    defer params.deinit(alloc);
    try params.append(alloc, &a);
    try params.append(alloc, &b);

    const insn: Instruction = .{ .phi = .{ .params = params } };

    var it = insn.inputIter();
    try std.testing.expectEqual(&a, it.next().?);
    try std.testing.expectEqual(&b, it.next().?);
    try std.testing.expectEqual(null, it.next());
}

test "inputIter: empty phi and empty call params yield only the head" {
    // A phi with no params (operandless — mid-construction shape) yields nothing.
    const phi: Instruction = .{ .phi = .{ .params = .empty } };
    var pit = phi.inputIter();
    try std.testing.expectEqual(null, pit.next());

    // A call with no args still yields its receiver.
    var recv = dummyNode(0);
    const call: Instruction = .{ .call = .{ .recv = &recv, .name = "foo", .params = &.{} } };
    var cit = call.inputIter();
    try std.testing.expectEqual(&recv, cit.next().?);
    try std.testing.expectEqual(null, cit.next());
}

test "effectsOf: def_method spares Locals but stays critical and may raise" {
    const insn: Instruction = .{ .define_method = .{
        .name = "m",
        .func = undefined,
    } };
    const eff = insn.effectsOf();

    // Still observable — the method table mutation must survive DCE.
    try std.testing.expect(eff.writesObservable());
    // The refinement: a `method_added` hook can raise and can touch constants and
    // the object heap, but it cannot reach this frame's locals and does not branch.
    try std.testing.expect(eff.write.overlaps(.Raise));
    try std.testing.expect(eff.write.overlaps(.Heap));
    try std.testing.expect(eff.write.overlaps(.Constant));
    try std.testing.expect(!eff.write.overlaps(.Locals));
    try std.testing.expect(!eff.write.overlaps(.Branch));
    try std.testing.expect(!eff.read.overlaps(.Locals));
}

test "effectsOf: only unwinding ops write Raise; terminators write Branch" {
    // A must-execute pass keys on Raise alone, so the split has to land each op on
    // the right leaf: a NameError-y constant load and checkblock unwind; a
    // terminator only transfers control.
    try std.testing.expect((Instruction{ .get_constant = .{ .owner = undefined, .name = "X" } }).effectsOf().write.overlaps(.Raise));
    try std.testing.expect((Instruction{ .checkblock = .{ .block = undefined } }).effectsOf().write.overlaps(.Raise));

    const leave = (Instruction{ .leave = .{ .in = undefined } }).effectsOf();
    try std.testing.expect(leave.write.overlaps(.Branch));
    try std.testing.expect(!leave.write.overlaps(.Raise));
}

test "inputIter: operandless instructions yield nothing" {
    const insns = [_]Instruction{
        .{ .jump = .{ .target = undefined } },
        .{ .getparam = .{ .index = 0 } },
        .{ .loadi = .{ .val = 7 } },
        .{ .loadstr = .{ .val = "x", .enc = .utf_8 } },
        .{ .loadnil = .{} },
        .{ .loadtrue = .{} },
        .{ .loadfalse = .{} },
        .{ .loadcref = .{} },
        .{ .loadfrozencore = .{} },
        .{ .loadrootcbase = .{} },
        .{ .loadblock = .{} },
        .{ .getexception = .{} },
    };

    for (insns) |insn| {
        var it = insn.inputIter();
        try std.testing.expectEqual(null, it.next());
    }
}

test "inputIter: a call with a block yields recv, block, then params" {
    const alloc = std.testing.allocator;

    var recv = dummyNode(0);
    var blk = dummyNode(1);
    var arg0 = dummyNode(2);

    var params: std.ArrayList(*Insn) = .empty;
    defer params.deinit(alloc);
    try params.append(alloc, &arg0);

    const insn: Instruction = .{ .call = .{ .recv = &recv, .name = "each", .params = params.items, .block = &blk } };

    // The block is a real operand the register allocator must keep live to the
    // call — the staging copy reads it there.
    var it = insn.inputIter();
    try std.testing.expectEqual(&recv, it.next().?);
    try std.testing.expectEqual(&blk, it.next().?);
    try std.testing.expectEqual(&arg0, it.next().?);
    try std.testing.expectEqual(null, it.next());
}
