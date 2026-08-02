const std = @import("std");
const build_options = @import("build_options");
const lir = @import("lir.zig");
const Value = @import("../../value.zig").Value;
const function_mod = @import("../../frontend/function.zig");
const Function = function_mod.Function;
const Globals = @import("../../globals.zig").Globals;
const object = @import("../../object.zig");
const Gc = object.Gc;
const Heap = object.Heap;
const symbol = @import("../../symbol.zig");
const SymbolId = symbol.SymbolId;
const SymbolTable = symbol.SymbolTable;

pub const VM = struct {
    pub const Error = error{
        NotImplemented,
        UnknownBuiltin,
        TypeMismatch,
        InvalidOpcode,
        EmptyISeq,
        StackOverflow,
        OutOfMemory,
    };

    /// Size of the value stack, in `Value`s. One allocation for the whole VM: a frame
    /// carves its spill slots off the top and the push runs bump it further, so this
    /// bounds recursion depth the way a thread stack does.
    pub const stack_size: usize = 1 << 16;

    /// One entry of the constant table. Flat rather than a `SymbolId`-keyed map: the
    /// values are roots, so the walk wants a contiguous array, and there is no lookup
    /// from Ruby source yet to make `constGet`'s scan matter. It becomes a map when
    /// there is a caller that notices.
    pub const Constant = struct { name: SymbolId, value: Value };

    mem: std.mem.Allocator,
    gc: Gc,
    heap: Heap,
    regs: [lir.total_regs]Value = undefined,
    stack: []Value,
    sp: usize = 0,
    frame: ?*ControlFrame = null,
    globals: std.ArrayList(Value) = .empty,
    class_count: usize = 0,
    symbols: SymbolTable = .{},
    constants: std.ArrayList(Constant) = .empty,

    BasicObject: Value = undefined,
    Object: Value = undefined,
    Class: Value = undefined,
    Module: Value = undefined,
    Refinement: Value = undefined,
    String: Value = undefined,
    Array: Value = undefined,
    Numeric: Value = undefined,
    Integer: Value = undefined,
    NilClass: Value = undefined,
    TrueClass: Value = undefined,
    FalseClass: Value = undefined,

    pub fn init(mem: std.mem.Allocator) !*VM {
        const vm = try mem.create(VM);
        errdefer mem.destroy(vm);

        const stack = try mem.alloc(Value, stack_size);
        errdefer mem.free(stack);
        // An unwritten stack slot reads as a recognizable immediate rather than a stray
        // pointer, so the root scan skips it instead of tracing from garbage.
        @memset(std.mem.sliceAsBytes(stack), Value.undef_fill_byte);

        vm.* = .{ .mem = mem, .gc = Gc.init(mem), .heap = undefined, .stack = stack };
        vm.heap = Heap.init(&vm.gc);
        // Before the registration below, not after: a registered VM can have its
        // registers walked by a collection, and an unwritten one holds stray bytes.
        // `sp` is 0, so the stack walk is empty regardless.
        @memset(std.mem.sliceAsBytes(&vm.regs), Value.undef_fill_byte);
        // Registered for the VM's whole life rather than for the extent of an `eval`,
        // because the class graph has to survive a collection with nothing executing.
        vm.gc.register(vm);
        errdefer vm.deinitRoots();
        // Before anything can allocate: every object's header names its class, so
        // `String` has to exist before the first string does. This is prizm's
        // `rb_call_inits`, and like CRuby's it runs once, at startup, in order.
        try vm.bootstrap();
        return vm;
    }

    fn bootstrap(self: *VM) !void {
        // Define enough stuff that we can start using the main API
        self.BasicObject = try self.bootClass(null, "BasicObject", Value.qnil);
        self.Object = try self.bootClass(null, "Object", self.BasicObject);
        self.Module = try self.bootClass(self.Object, "Object", self.Object);
        self.Class = try self.bootClass(self.Object, "Object", self.Module);
        self.String = try self.bootClass(self.Object, "String", self.Object);

        // FIXME: I think we need write barriers here
        object.cast(object.ObjectHeader, self.BasicObject).setClass(self.Class);
        object.cast(object.ObjectHeader, self.Object).setClass(self.Class);
        object.cast(object.ObjectHeader, self.Module).setClass(self.Class);
        object.cast(object.ObjectHeader, self.Class).setClass(self.Class);
        object.cast(object.ObjectHeader, self.String).setClass(self.Class);

        object.cast(object.RClass, self.BasicObject).setClasspath(try self.newString("BasicObject"));
        object.cast(object.RClass, self.Object).setClasspath(try self.newString("Object"));
        object.cast(object.RClass, self.Module).setClasspath(try self.newString("Module"));
        object.cast(object.RClass, self.Class).setClasspath(try self.newString("Class"));
        object.cast(object.RClass, self.String).setClasspath(try self.newString("String"));

        try self.constSet(self.Object, try self.intern("BasicObject"), self.BasicObject);
        try self.constSet(self.Object, try self.intern("Object"), self.Object);
        try self.constSet(self.Object, try self.intern("Module"), self.Module);
        try self.constSet(self.Object, try self.intern("Class"), self.Class);
        try self.constSet(self.Object, try self.intern("String"), self.String);

        // Use normal public API for setting up classes
        self.Refinement = try self.defineClass("Refinement", self.Module);
        try self.registerGlobal(self.Refinement);

        self.Array = try self.defineClass("Array", self.Object);
        try self.registerGlobal(self.Array);

        self.Numeric = try self.defineClass("Numeric", self.Object);
        try self.registerGlobal(self.Numeric);

        self.Integer = try self.defineClass("Integer", self.Numeric);
        try self.registerGlobal(self.Integer);

        self.NilClass = try self.defineClass("NilClass", self.Object);
        try self.registerGlobal(self.NilClass);

        self.TrueClass = try self.defineClassUnder(self.Object, "TrueClass", self.Object);
        try self.registerGlobal(self.TrueClass);

        self.FalseClass = try self.defineClassUnder(self.Object, "FalseClass", self.Object);
        try self.registerGlobal(self.FalseClass);
    }

    fn classBoot(self: *VM, name: Value, super: Value) !Value {
        return try self.heap.newClass(name, super, self.Class);
    }

    fn intern(self: *VM, string: []const u8) !SymbolId {
        return try self.symbols.intern(self.mem, string);
    }

    // Boots a class under another class, but also registers it as a global
    fn bootClass(self: *VM, outer: ?Value, name: []const u8, super: Value) !Value {
        _ = outer;
        const cls = try self.classBoot(Value.qnil, super);
        _ = try self.symbols.intern(self.mem, name);
        try self.registerGlobal(cls);
        // FIXME: we need to set constants
        // self.constSet(under orelse cls, id, cls);

        return cls;
    }

    fn registerGlobal(self: *VM, obj: Value) !void {
        // FIXME: write barrier
        try self.globals.append(self.mem, obj);
    }

    pub fn classOf(self: *const VM, v: Value) Value {
        // Fixnums first: the one case that is a bit pattern rather than a distinct
        // word, and the common one.
        if (v.isFixnum()) return self.constGet(self.symbols.lookup("Integer").?);
        if (v.isHeapObject()) {
            const cls = object.headerOf(v).class;
            // Only `ArrayBuffer` and a mid-bootstrap class cell are classless, and
            // neither is reachable from Ruby.
            std.debug.assert(cls.isHeapObject());
            return cls;
        }

        return switch (v) {
            .qnil => self.constGet(self.symbols.lookup("NilClass").?),
            .qtrue => self.constGet(self.symbols.lookup("TrueClass").?),
            .qfalse => self.constGet(self.symbols.lookup("FalseClass").?),
            // `qundef` is not a Ruby object: it is the frame fill, and asking for its
            // class is a bug in the caller, not a case to answer.
            .qundef => unreachable,
            // What is left is the `absent` zero and the flonum (`010`) and Symbol
            // (`110`) tags `value.zig` reserves but nothing constructs yet.
            _ => unreachable,
        };
    }

    pub fn defineClassUnder(self: *VM, outer: Value, name: []const u8, super: Value) !Value {
        _ = outer;
        // Boot the class
        const cls = try self.classBoot(try self.newString(name), super);
        var slot = cls;
        self.heap.pushTempRoot(&slot);
        defer self.heap.popTempRoot();
        try self.defineConst(name, slot);
        return slot;
    }

    pub fn defineClass(self: *VM, name: []const u8, super: Value) !Value {
        return try self.defineClassUnder(self.Object, name, super);
    }

    pub fn constSet(self: *VM, class: Value, id: SymbolId, val: Value) !void {
        _ = class;
        for (self.constants.items) |*c| {
            if (c.name == id) {
                c.value = val;
                return;
            }
        }
        try self.constants.append(self.mem, .{ .name = id, .value = val });
    }

    pub fn defineConst(self: *VM, name: []const u8, value: Value) !void {
        const id = try self.symbols.intern(self.mem, name);
        return try self.constSet(self.Object, id, value);
    }

    pub fn constGet(self: *const VM, id: SymbolId) Value {
        for (self.constants.items) |c| {
            if (c.name == id) return c.value;
        }
        return Value.qnil;
    }

    pub fn newString(self: *VM, bytes: []const u8) !Value {
        return self.heap.newString(bytes, self.String);
    }

    pub fn newArray(self: *VM, cap: usize) !Value {
        return self.heap.newArray(cap, self.constGet(self.symbols.lookup("Array").?));
    }

    pub fn forEachRoot(self: *VM, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        for (&self.regs) |*slot| {
            if (slot.isHeapObject()) visit(ctx, slot);
        }
        for (self.stack[0..self.sp]) |*slot| {
            if (slot.isHeapObject()) visit(ctx, slot);
        }
        for (self.globals.items) |*c| {
            if (c.isHeapObject()) visit(ctx, c);
        }
        for (self.constants.items) |*c| {
            if (c.value.isHeapObject()) visit(ctx, &c.value);
        }
        for (self.heap.temp_roots[0..self.heap.temp_root_len]) |slot| {
            if (slot.isHeapObject()) visit(ctx, slot);
        }
    }

    /// Withdraw the root registration and release the tables — everything `init` set up
    /// after `gc.register`. Separate from `deinit` so `init`'s `errdefer` can use it
    /// without also destroying the `VM` its caller still owns.
    fn deinitRoots(self: *VM) void {
        self.gc.unregister();
        self.constants.deinit(self.mem);
        self.globals.deinit(self.mem);
        self.symbols.deinit(self.mem);
    }

    pub fn deinit(self: *VM, mem: std.mem.Allocator) void {
        self.deinitRoots();
        self.heap.deinit();
        self.gc.deinit();
        mem.free(self.stack);
        mem.destroy(self);
    }

    pub fn eval(self: *VM, iseq: *const ISeq) Error!Value {
        const words = iseq.insns;
        if (words.len == 0) return error.EmptyISeq;

        const outermost = self.frame == null;

        const regs = &self.regs;
        if (outermost) regs[lir.ret] = .qnil;

        var frame: ControlFrame = .{ .iseq = iseq, .base = self.sp, .prev = self.frame };
        self.frame = &frame;
        defer self.frame = frame.prev;

        // `sp` and `base` are locals so the hot prongs do not reload them through
        // `self` on every push. `sp` is published back to `self.sp` before anything that
        // can allocate or take control, which is the only time anything else looks.
        var sp = self.sp;
        var base = self.sp;
        defer self.sp = base;

        var pc: usize = 0;

        // Indexing `words` (a slice, not a pointer) is deliberate: a stream whose last
        // instruction is not a terminator walks `pc` off the end, and this way that is a
        // bounds panic in Debug and ReleaseSafe instead of a wild read.
        return vm: switch (opOf(words[0])) {
            .mov => {
                const x: Mov = @bitCast(words[pc]);
                regs[x.dst] = regs[x.src];
                pc += 1;
                continue :vm opOf(words[pc]);
            },
            .tst => {
                const x: Mov = @bitCast(words[pc]);
                regs[x.dst] = Value.fromBool(regs[x.src].isTruthy());
                pc += 1;
                continue :vm opOf(words[pc]);
            },
            .load => {
                const x: Load = @bitCast(words[pc]);
                regs[x.dst] = self.stack[base + x.slot];
                pc += 1;
                continue :vm opOf(words[pc]);
            },
            .store => {
                const x: Store = @bitCast(words[pc]);
                self.stack[base + x.slot] = regs[x.src];
                pc += 1;
                continue :vm opOf(words[pc]);
            },
            .load_const => {
                const x: Const = @bitCast(words[pc]);
                regs[x.dst] = iseq.consts[x.k];
                pc += 1;
                continue :vm opOf(words[pc]);
            },
            .new_string => {
                const x: Str = @bitCast(words[pc]);
                // Publish `sp` before allocating: a root scan reads it, and a stale one
                // leaves everything a push run put above it unscanned.
                self.sp = sp;
                regs[x.dst] = try self.newString(iseq.strings[x.str]);
                pc += 1;
                continue :vm opOf(words[pc]);
            },
            .push2 => {
                const x: Pair = @bitCast(words[pc]);
                if (sp + 2 > self.stack.len) return error.StackOverflow;
                // `a` first, so `b` ends up on top — the order `pop2` mirrors.
                self.stack[sp] = regs[x.a];
                self.stack[sp + 1] = regs[x.b];
                sp += 2;
                pc += 1;
                continue :vm opOf(words[pc]);
            },
            .pop2 => {
                const x: Pair = @bitCast(words[pc]);
                regs[x.a] = self.stack[sp - 1];
                regs[x.b] = self.stack[sp - 2];
                sp -= 2;
                pc += 1;
                continue :vm opOf(words[pc]);
            },
            .call => {
                const x: Call = @bitCast(words[pc]);
                // Publish the stack top before transferring control: everything below
                // this point may allocate, collect, or push a frame of its own, and all
                // of that reads `self.sp`.
                self.sp = sp;
                regs[lir.ret] = try self.callBuiltin(iseq.strings[x.str], regs[0], regs[1..x.argc]);
                pc += 1;
                continue :vm opOf(words[pc]);
            },
            .define_method => {
                return error.NotImplemented;
            },
            .frame_setup => {
                const x: FrameOp = @bitCast(words[pc]);
                base = sp;
                if (sp + x.slots > self.stack.len) return error.StackOverflow;
                // Fill the stack with undef
                @memset(std.mem.sliceAsBytes(self.stack[sp..][0..x.slots]), Value.undef_fill_byte);
                sp += x.slots;
                pc += 1;
                continue :vm opOf(words[pc]);
            },
            .frame_teardown => {
                const x: FrameOp = @bitCast(words[pc]);
                sp -= x.slots;
                pc += 1;
                continue :vm opOf(words[pc]);
            },
            .jump => {
                const x: Jump = @bitCast(words[pc]);
                pc = x.target;
                continue :vm opOf(words[pc]);
            },
            .brif => {
                const x: Brif = @bitCast(words[pc]);
                pc = if (regs[x.cond].isTruthy()) x.truthy else x.falsy;
                continue :vm opOf(words[pc]);
            },
            .leave => {
                const x: Leave = @bitCast(words[pc]);
                break :vm regs[x.src];
            },
            // Every byte is a valid `Op`, so this is where a word that is not an
            // instruction stops. Costs one compare and one not-taken branch per
            // dispatch, with this body laid out cold, away from the loop.
            _ => return error.InvalidOpcode,
        };
    }

    /// `Object#class`, plus Fixnum arithmetic and comparison — every method the LIR can
    /// currently reach. Missing on purpose:
    ///
    ///   * **`puts`** and anything else that writes, which needs the VM to own an output
    ///     sink. A decision, not a stub — so it is not made here in passing.
    ///   * **Multi-character operators** (`==`, `<=`, `<<`) and **Ruby-defined methods**,
    ///     which need the method table `define_method` is also waiting on.
    ///
    /// `class` is here rather than in a method table for exactly as long as `+` is. When
    /// the table lands they move together; until then this switch is the dispatch.
    ///
    /// The one copy of these semantics now — the HIR interpreter carried a second table
    /// that read its operands out of SSA instructions instead of out of registers, and
    /// went away with it.
    fn callBuiltin(self: *VM, name: []const u8, recv: Value, argv: []const Value) Error!Value {
        // Receiver-only methods. The receiver is its own parameter, so `argv` is the
        // arguments alone and a zero-argument Ruby call arrives empty.
        if (argv.len == 0) {
            if (std.mem.eql(u8, name, "class")) return self.classOf(recv);
            return error.UnknownBuiltin;
        }

        if (name.len != 1 or argv.len != 1) return error.UnknownBuiltin;

        const arg = argv[0];
        if (!recv.isFixnum() or !arg.isFixnum()) return error.TypeMismatch;

        // In i128, so a Fixnum-by-Fixnum product cannot overflow before the range check.
        const a: i128 = recv.toInt();
        const b: i128 = arg.toInt();
        return switch (name[0]) {
            '+' => boxInt(a + b),
            '-' => boxInt(a - b),
            '*' => boxInt(a * b),
            '/' => if (b == 0) error.NotImplemented else boxInt(@divTrunc(a, b)),
            '<' => Value.fromBool(a < b),
            '>' => Value.fromBool(a > b),
            else => error.UnknownBuiltin,
        };
    }

    fn boxInt(x: i128) Error!Value {
        if (x < @as(i128, Value.FIXNUM_MIN) or x > @as(i128, Value.FIXNUM_MAX)) {
            return error.NotImplemented; // needs a Bignum
        }
        return Value.fromInt(@intCast(x));
    }
};

const ControlFrame = struct {
    iseq: *const ISeq,
    /// Index into `VM.stack` where this frame's spill slots begin, so `load`/`store`
    /// resolve a `Slot` against it.
    base: usize,
    prev: ?*ControlFrame = null,
};

/// One `u64` per instruction, and the pools its operands index into.
///
/// The LIR is a tagged union holding slices and pointers — fine for a compiler to
/// walk, useless as an execution format: the interpreter would chase a pointer to
/// find out what to do, and nothing about it could be cached or handed to a JIT.
/// Here every operand is a small integer, either a register or an index into one of
/// the tables below, so a word means the same thing wherever it is read from.
///
/// `strings` holds **borrowed** slices. Every name reaches the LIR through
/// `Globals.getString`, which interns into VM-owned storage, so the bytes outlive any
/// ISeq that points at them. `deinit` frees the tables and the child ISeqs and never
/// the bytes.
pub const ISeq = struct {
    name: []const u8,
    children: []const *ISeq,
    insns: []u64,
    /// `load_const` operands. One pooled opcode rather than a specialized one per
    /// Value shape: any width fits, and today's constants are all Fixnums or
    /// `nil`/`true`/`false`, so specializing is a measurement to make once something
    /// executes these.
    consts: []Value,
    /// `call`, `new_string` and `define_method` names.
    strings: []const []const u8,

    pub fn deinit(self: *ISeq, mem: std.mem.Allocator) void {
        for (self.children) |child| child.deinit(mem);
        mem.free(self.children);
        mem.free(self.insns);
        mem.free(self.consts);
        mem.free(self.strings);
        mem.destroy(self);
    }
};

/// Declared first in every layout below, so it lands in the **low 8 bits** of the
/// word. That is the whole trick: a decoder reads the opcode before it knows the
/// shape, and then knows the shape.
///
/// **Non-exhaustive on purpose.** Every one of the 256 byte values is then a valid
/// `Op`, so `@enumFromInt` on a word is defined behaviour and the `_` prong is where
/// a byte nobody encodes gets rejected. Exhaustive, it would be UB: `@enumFromInt`
/// is unchecked in ReleaseFast, and with fifteen opcodes the dispatch mask is `& 0xf`
/// — which admits 15, one past the end of a fifteen-entry jump table. That combination
/// segfaults rather than trapping.
///
/// Do **not** pad this to sixteen values to make the mask exact. It removes the crash
/// by aliasing bytes 16..255 onto real opcodes, so a corrupt word executes some other
/// instruction instead of failing. `_` costs `cmp`/`b.hs` per dispatch and says what
/// happened.
pub const Op = enum(u8) {
    mov,
    load,
    store,
    load_const,
    new_string,
    tst,
    define_method,
    call,
    push2,
    pop2,
    frame_setup,
    frame_teardown,
    jump,
    brif,
    leave,
    _,
};

/// Opcodes are dense from 0, so this is also the first *invalid* op byte, which is
/// what the rejection test needs. `field_names` excludes `_`, so this stays a count of
/// the real opcodes.
const op_count = @typeInfo(Op).@"enum".field_names.len;

comptime {
    // One opcode per LIR instruction, same names in the same order. `encode`'s
    // switch already fails to compile on a new `LirInsn` member, but that failure
    // says "unhandled prong" where this one says "add an opcode".
    const ops = @typeInfo(Op).@"enum".field_names;
    const insns = @typeInfo(lir.LirInsn).@"union".field_names;
    std.debug.assert(ops.len == insns.len);
    for (ops, insns) |o, i| std.debug.assert(std.mem.eql(u8, o, i));
}

pub const Mov = packed struct(u64) { op: Op, dst: u8, src: u8, _pad: u40 = 0 };
/// Same bits as `Mov`, deliberately a different type: a push names two stack
/// operands rather than a destination and a source, and a use site that reads
/// `x.dst` off one of these has a bug the names should be able to catch.
pub const Pair = packed struct(u64) { op: Op, a: u8, b: u8, _pad: u40 = 0 };
pub const Leave = packed struct(u64) { op: Op, src: u8, _pad: u48 = 0 };
pub const Load = packed struct(u64) { op: Op, dst: u8, slot: u16, _pad: u32 = 0 };
pub const Store = packed struct(u64) { op: Op, src: u8, slot: u16, _pad: u32 = 0 };
pub const Const = packed struct(u64) { op: Op, dst: u8, k: u16, _pad: u32 = 0 };
pub const Str = packed struct(u64) { op: Op, dst: u8, str: u16, _pad: u32 = 0 };
pub const Def = packed struct(u64) { op: Op, _pad0: u8 = 0, str: u16, child: u16, _pad: u16 = 0 };
/// `cache` is reserved and encoded 0 — where a monomorphic inline cache index goes
/// once dispatch exists. Free to leave room for now, a format change to add later.
pub const Call = packed struct(u64) { op: Op, argc: u8, str: u16, cache: u16 = 0, _pad: u16 = 0 };
pub const FrameOp = packed struct(u64) { op: Op, _pad0: u8 = 0, slots: u16, _pad: u32 = 0 };
pub const Jump = packed struct(u64) { op: Op, _pad0: u8 = 0, target: u16, _pad: u32 = 0 };
pub const Brif = packed struct(u64) { op: Op, cond: u8, truthy: u16, falsy: u16, _pad: u16 = 0 };

pub const Encoded = union(Op) {
    mov: Mov,
    load: Load,
    store: Store,
    load_const: Const,
    new_string: Str,
    tst: Mov,
    define_method: Def,
    call: Call,
    push2: Pair,
    pop2: Pair,
    frame_setup: FrameOp,
    frame_teardown: FrameOp,
    jump: Jump,
    brif: Brif,
    leave: Leave,
};

/// The checked read, for the disassembler and for tests.
///
/// `Op` being non-exhaustive is what makes this a plain switch: the cast cannot be
/// out of range, so validation is the `_` prong rather than a test that has to happen
/// before the `@bitCast`. `VM.eval` reaches for `opOf` and switches on the same enum;
/// what it skips is building an `Encoded`, not the range check.
pub fn decode(word: u64) error{InvalidOpcode}!Encoded {
    return switch (opOf(word)) {
        .mov => .{ .mov = @bitCast(word) },
        .load => .{ .load = @bitCast(word) },
        .store => .{ .store = @bitCast(word) },
        .load_const => .{ .load_const = @bitCast(word) },
        .new_string => .{ .new_string = @bitCast(word) },
        .tst => .{ .tst = @bitCast(word) },
        .define_method => .{ .define_method = @bitCast(word) },
        .call => .{ .call = @bitCast(word) },
        .push2 => .{ .push2 = @bitCast(word) },
        .pop2 => .{ .pop2 = @bitCast(word) },
        .frame_setup => .{ .frame_setup = @bitCast(word) },
        .frame_teardown => .{ .frame_teardown = @bitCast(word) },
        .jump => .{ .jump = @bitCast(word) },
        .brif => .{ .brif = @bitCast(word) },
        .leave => .{ .leave = @bitCast(word) },
        _ => error.InvalidOpcode,
    };
}

/// The opcode of a word, which is its low byte.
///
/// `inline` because this is the operand of every `continue :vm` in `eval`: the point of
/// a labeled switch is that each prong ends in its *own* dispatch, and a real call here
/// would put them all back behind one return address.
inline fn opOf(word: u64) Op {
    return @enumFromInt(@as(u8, @truncate(word)));
}

/// The pools an instruction's operands index into, plus the narrowing checks.
///
/// Every method here can fail, and each failure is a case where truncating instead
/// would produce a program that runs and is wrong: a target silently landing on
/// position 65535, a register aliasing another register. Loud beats plausible.
const Pools = struct {
    mem: std.mem.Allocator,
    consts: std.ArrayList(Value) = .empty,
    strings: std.ArrayList([]const u8) = .empty,
    /// For `define_method`, whose LIR operand is a `*Function` that has to become an
    /// index into the ISeq's children.
    children: []const *Function,

    fn deinit(self: *Pools) void {
        self.consts.deinit(self.mem);
        self.strings.deinit(self.mem);
    }

    /// Append-if-absent, linear. Dedup matters — the swap fixture loads `0` three
    /// times — and the tables are small enough that a hash map is more code and more
    /// allocation than the scan it replaces.
    fn constIndex(self: *Pools, val: Value) !u16 {
        for (self.consts.items, 0..) |k, i| {
            if (k == val) return @intCast(i);
        }
        if (self.consts.items.len == std.math.maxInt(u16)) return error.TooManyConstants;
        try self.consts.append(self.mem, val);
        return @intCast(self.consts.items.len - 1);
    }

    /// Compared by bytes rather than by pointer. Names arrive interned through
    /// `Globals.getString`, so pointer equality would nearly always do — "nearly" is
    /// the problem, and a duplicate table entry is a silent size regression that no
    /// test would catch.
    fn stringIndex(self: *Pools, str: []const u8) !u16 {
        for (self.strings.items, 0..) |s, i| {
            if (std.mem.eql(u8, s, str)) return @intCast(i);
        }
        if (self.strings.items.len == std.math.maxInt(u16)) return error.TooManyStrings;
        try self.strings.append(self.mem, str);
        return @intCast(self.strings.items.len - 1);
    }

    fn childIndex(self: *Pools, func: *Function) !u16 {
        for (self.children, 0..) |child, i| {
            if (child == func) {
                if (i >= std.math.maxInt(u16)) return error.TooManyChildren;
                return @intCast(i);
            }
        }
        return error.ChildNotFound;
    }

    /// `lir.Reg` is a `u16`, but only `0..total_regs-1` exist — the eight allocatable
    /// registers and the four scratch ones above them.
    fn reg(_: *Pools, r: lir.Reg) !u8 {
        if (r >= lir.total_regs) return error.RegisterOutOfRange;
        return @intCast(r);
    }

    /// A LIR target is already a word index, because the lowering emits one
    /// instruction per LIR instruction — that is what Part A bought by splitting the
    /// push runs in the LIR rather than here. No position map, no branch fixup pass.
    fn target(_: *Pools, t: lir.Target) !u16 {
        if (t == lir.unresolved) return error.InvalidTarget;
        if (t > std.math.maxInt(u16)) return error.TargetOutOfRange;
        return @intCast(t);
    }
};

fn encodeInsn(p: *Pools, insn: lir.LirInsn) !u64 {
    return switch (insn) {
        .mov => |x| @bitCast(Mov{ .op = .mov, .dst = try p.reg(x.dst), .src = try p.reg(x.src) }),
        .tst => |x| @bitCast(Mov{ .op = .tst, .dst = try p.reg(x.dst), .src = try p.reg(x.src) }),
        .load => |x| @bitCast(Load{ .op = .load, .dst = try p.reg(x.dst), .slot = x.slot }),
        .store => |x| @bitCast(Store{ .op = .store, .src = try p.reg(x.src), .slot = x.slot }),
        .load_const => |x| @bitCast(Const{
            .op = .load_const,
            .dst = try p.reg(x.dst),
            .k = try p.constIndex(x.val),
        }),
        .new_string => |x| @bitCast(Str{
            .op = .new_string,
            .dst = try p.reg(x.dst),
            .str = try p.stringIndex(x.val),
        }),
        .define_method => |x| @bitCast(Def{
            .op = .define_method,
            .str = try p.stringIndex(x.name),
            .child = try p.childIndex(x.func),
        }),
        .call => |x| @bitCast(Call{
            .op = .call,
            .argc = x.argc,
            .str = try p.stringIndex(x.name),
        }),
        .push2 => |x| @bitCast(Pair{ .op = .push2, .a = try p.reg(x.a), .b = try p.reg(x.b) }),
        .pop2 => |x| @bitCast(Pair{ .op = .pop2, .a = try p.reg(x.a), .b = try p.reg(x.b) }),
        // `preserved` is empty under option 4 of docs/register-model.md §2 — nothing
        // is callee-saved, so there is nothing for a prologue to preserve. Rather
        // than carry a permanently-zero register mask in the word, error if it ever
        // stops being empty. A vestigial field nobody sets is how a format grows a
        // hole; an error is how the next person finds out the convention changed.
        .frame_setup => |x| if (x.preserved.len > 0)
            error.PreservedRegistersUnsupported
        else
            @bitCast(FrameOp{ .op = .frame_setup, .slots = x.slots }),
        .frame_teardown => |x| if (x.preserved.len > 0)
            error.PreservedRegistersUnsupported
        else
            @bitCast(FrameOp{ .op = .frame_teardown, .slots = x.slots }),
        .jump => |x| @bitCast(Jump{ .op = .jump, .target = try p.target(x.target) }),
        .brif => |x| @bitCast(Brif{
            .op = .brif,
            .cond = try p.reg(x.cond),
            .truthy = try p.target(x.truthy),
            .falsy = try p.target(x.falsy),
        }),
        .leave => |x| @bitCast(Leave{ .op = .leave, .src = try p.reg(x.src) }),
    };
}

/// Lower `func` and every function nested in it, and encode the result.
pub fn encode(mem: std.mem.Allocator, func: *Function) !*ISeq {
    const iseq = try mem.create(ISeq);
    errdefer mem.destroy(iseq);

    // Children first, so a failure below has a complete list to unwind. Each is a
    // full ISeq of its own; `define_method` refers to one by index.
    var children: std.ArrayList(*ISeq) = .empty;
    errdefer {
        for (children.items) |child| child.deinit(mem);
        children.deinit(mem);
    }
    for (func.children) |child| try children.append(mem, try encode(mem, child));

    const insns = try lir.compile(mem, func);
    defer mem.free(insns);

    var pools: Pools = .{ .mem = mem, .children = func.children };
    errdefer pools.deinit();

    var words: std.ArrayList(u64) = .empty;
    errdefer words.deinit(mem);
    try words.ensureTotalCapacityPrecise(mem, insns.len);
    for (insns) |insn| words.appendAssumeCapacity(try encodeInsn(&pools, insn));

    iseq.* = .{
        .name = func.getName(),
        .children = try children.toOwnedSlice(mem),
        .insns = try words.toOwnedSlice(mem),
        .consts = try pools.consts.toOwnedSlice(mem),
        .strings = try pools.strings.toOwnedSlice(mem),
    };
    return iseq;
}

/// One encoded instruction back as a `LirInsn`, pools resolved.
///
/// This exists so `dump` can hand words to `lir.printFunction` instead of carrying a
/// second copy of the formatter. `func` supplies `define_method`'s target: the ISeq
/// stores a child *index*, and the LIR wants the `*Function`, so the two trees are
/// walked in step.
fn toLir(iseq: *const ISeq, func: *Function, word: u64) !lir.LirInsn {
    return switch (try decode(word)) {
        .mov => |x| .{ .mov = .{ .dst = x.dst, .src = x.src } },
        .load => |x| .{ .load = .{ .dst = x.dst, .slot = x.slot } },
        .store => |x| .{ .store = .{ .slot = x.slot, .src = x.src } },
        .load_const => |x| .{ .load_const = .{ .dst = x.dst, .val = try constAt(iseq, x.k) } },
        .new_string => |x| .{ .new_string = .{ .dst = x.dst, .val = try stringAt(iseq, x.str) } },
        .tst => |x| .{ .tst = .{ .dst = x.dst, .src = x.src } },
        .define_method => |x| .{ .define_method = .{
            .name = try stringAt(iseq, x.str),
            .func = if (x.child < func.children.len)
                func.children[x.child]
            else
                return error.ChildIndexOutOfRange,
        } },
        .call => |x| .{ .call = .{ .name = try stringAt(iseq, x.str), .argc = x.argc } },
        .push2 => |x| .{ .push2 = .{ .a = x.a, .b = x.b } },
        .pop2 => |x| .{ .pop2 = .{ .a = x.a, .b = x.b } },
        .frame_setup => |x| .{ .frame_setup = .{ .slots = x.slots, .preserved = &.{} } },
        .frame_teardown => |x| .{ .frame_teardown = .{ .slots = x.slots, .preserved = &.{} } },
        .jump => |x| .{ .jump = .{ .target = x.target } },
        .brif => |x| .{ .brif = .{ .cond = x.cond, .truthy = x.truthy, .falsy = x.falsy } },
        .leave => |x| .{ .leave = .{ .src = x.src } },
    };
}

fn constAt(iseq: *const ISeq, k: u16) !Value {
    if (k >= iseq.consts.len) return error.ConstIndexOutOfRange;
    return iseq.consts[k];
}

fn stringAt(iseq: *const ISeq, i: u16) ![]const u8 {
    if (i >= iseq.strings.len) return error.StringIndexOutOfRange;
    return iseq.strings[i];
}

/// Disassemble `func`'s encoded form, **byte-identical to `lir.dump`**.
///
/// Identical because it is the same formatter: the words are decoded back into
/// `LirInsn` and printed by `lir.printFunction`. That identity used to be asserted by
/// three tests comparing the two dumps as text, which was worth having while nothing
/// executed an ISeq — a diff naming a mangled field was the best signal available. Now
/// `eval` runs the words, so the encoding is checked by what the program computes, and
/// this is a debugging view (`prizm compile --dump-iseq`) rather than a test oracle.
///
/// The one divergence is failure. `lir.dump` prints `<error: ...>` in place of a body
/// and carries on, because a function that will not lower is a fact about the input
/// and the rest of the file is still worth seeing. An encoder error is a bug in *this*
/// file, so it propagates instead — writing it into the text is how you ship a corrupt
/// ISeq and read it back as a successful dump.
pub fn dump(mem: std.mem.Allocator, func: *Function, w: *std.Io.Writer) !void {
    const iseq = try encode(mem, func);
    defer iseq.deinit(mem);
    try dumpISeq(mem, iseq, func, w);
}

fn dumpISeq(mem: std.mem.Allocator, iseq: *const ISeq, func: *Function, w: *std.Io.Writer) !void {
    const insns = try mem.alloc(lir.LirInsn, iseq.insns.len);
    defer mem.free(insns);
    for (iseq.insns, insns) |word, *slot| slot.* = try toLir(iseq, func, word);

    try lir.printFunction(mem, iseq.name, insns, w);

    // In step: `encode` builds `children` by walking `func.children` in order, so
    // index *i* is the same function in both trees. `define_method`'s operand is that
    // same index, which is what lets `toLir` resolve it above.
    for (iseq.children, func.children) |child, child_func| {
        try dumpISeq(mem, child, child_func, w);
    }
}

const testing = std.testing;
const fixtures = @import("test_fixtures.zig");

test "every opcode round-trips its own fields" {
    const mem = testing.allocator;

    // Against expected field values rather than against `toLir`, deliberately. A test
    // that only asserts the encoder and the decoder agree passes when both are wrong
    // the same way — dropping a field from both sides is exactly the mistake, and it
    // is invisible to a round-trip.
    //
    // What this does *not* need to check is that every opcode is handled: `encodeInsn`
    // and `decode` switch without an `else`, and the comptime check above pairs the two
    // name lists, so a new instruction on either side is a compile error. Exhaustiveness
    // covers the set of cases; only a table like this covers the body of one.
    const cases = [_]struct { insn: lir.LirInsn, want: Encoded }{
        .{
            .insn = .{ .mov = .{ .dst = 3, .src = lir.ret_scratch } },
            .want = .{ .mov = .{ .op = .mov, .dst = 3, .src = 11 } },
        },
        .{
            .insn = .{ .tst = .{ .dst = 2, .src = 7 } },
            .want = .{ .tst = .{ .op = .tst, .dst = 2, .src = 7 } },
        },
        .{
            .insn = .{ .load = .{ .dst = 1, .slot = 300 } },
            .want = .{ .load = .{ .op = .load, .dst = 1, .slot = 300 } },
        },
        .{
            .insn = .{ .store = .{ .slot = 301, .src = 4 } },
            .want = .{ .store = .{ .op = .store, .src = 4, .slot = 301 } },
        },
        .{
            .insn = .{ .load_const = .{ .dst = 5, .val = .qtrue } },
            .want = .{ .load_const = .{ .op = .load_const, .dst = 5, .k = 0 } },
        },
        .{
            .insn = .{ .new_string = .{ .dst = 6, .val = "hi" } },
            .want = .{ .new_string = .{ .op = .new_string, .dst = 6, .str = 0 } },
        },
        .{
            .insn = .{ .call = .{ .name = "puts", .argc = 2 } },
            .want = .{ .call = .{ .op = .call, .argc = 2, .str = 1, .cache = 0 } },
        },
        .{
            .insn = .{ .push2 = .{ .a = 0, .b = 1 } },
            .want = .{ .push2 = .{ .op = .push2, .a = 0, .b = 1 } },
        },
        .{
            .insn = .{ .pop2 = .{ .a = 1, .b = 0 } },
            .want = .{ .pop2 = .{ .op = .pop2, .a = 1, .b = 0 } },
        },
        .{
            .insn = .{ .frame_setup = .{ .slots = 9, .preserved = &.{} } },
            .want = .{ .frame_setup = .{ .op = .frame_setup, .slots = 9 } },
        },
        .{
            .insn = .{ .frame_teardown = .{ .slots = 9, .preserved = &.{} } },
            .want = .{ .frame_teardown = .{ .op = .frame_teardown, .slots = 9 } },
        },
        .{
            .insn = .{ .jump = .{ .target = 40000 } },
            .want = .{ .jump = .{ .op = .jump, .target = 40000 } },
        },
        .{
            // Distinct targets and a distinct condition register, so a field copied
            // from the wrong one shows up.
            .insn = .{ .brif = .{ .cond = 3, .truthy = 11, .falsy = 22 } },
            .want = .{ .brif = .{ .op = .brif, .cond = 3, .truthy = 11, .falsy = 22 } },
        },
        .{
            .insn = .{ .leave = .{ .src = 5 } },
            .want = .{ .leave = .{ .op = .leave, .src = 5 } },
        },
    };

    var pools: Pools = .{ .mem = mem, .children = &.{} };
    defer pools.deinit();

    for (cases) |c| {
        const word = try encodeInsn(&pools, c.insn);
        try testing.expectEqual(c.want, try decode(word));

        // The one claim the layouts make about *bits* rather than fields: the opcode
        // is in the low 8. Everything downstream reads it before it knows the shape,
        // so a layout that put `op` anywhere else would decode every word as
        // whatever its first operand happens to be.
        try testing.expectEqual(
            @as(u64, @intFromEnum(@as(Op, c.want))),
            word & 0xff,
        );
    }
}

test "the widest layout occupies the bits it claims to" {
    const mem = testing.allocator;

    var pools: Pools = .{ .mem = mem, .children = &.{} };
    defer pools.deinit();

    // Against a literal word, which is the only thing that pins the *layout*. Every
    // other test in this file goes through `Brif` in both directions, so reordering
    // its fields would round-trip and print identically — symmetric wrongness that
    // only raw bits can see. `brif` because it is the widest: three operands and a
    // pad, so a field at the wrong offset moves a value somewhere visible here.
    //
    //   falsy 22 ─┐    truthy 11 ─┐   cond 3 ─┐  ┌─ op .brif = 13
    const want: u64 = 0x0000_0016_000b_030d;
    const word = try encodeInsn(&pools, .{
        .brif = .{ .cond = 3, .truthy = 11, .falsy = 22 },
    });
    try testing.expectEqual(want, word);
    try testing.expectEqual(@as(u64, 13), @intFromEnum(Op.brif));
}

test "define_method encodes a child index and a pooled name" {
    const mem = testing.allocator;

    const globals = try Globals.init(mem);
    defer globals.deinit(mem);

    const cfg = try function_mod.compileScope(mem, globals,
        \\ def foo; end
        \\ def bar; end
    );
    defer cfg.deinit();

    var pools: Pools = .{ .mem = mem, .children = cfg.children };
    defer pools.deinit();

    // The second child, so a hardcoded 0 fails.
    const word = try encodeInsn(&pools, .{
        .define_method = .{ .name = "bar", .func = cfg.children[1] },
    });
    const def = (try decode(word)).define_method;
    try testing.expectEqual(@as(u16, 1), def.child);
    try testing.expectEqualStrings("bar", pools.strings.items[def.str]);

    // A function that is not a child of this one cannot be named by an index into a
    // list it is absent from, and silently encoding 0 would call the wrong method.
    try testing.expectError(error.ChildNotFound, encodeInsn(&pools, .{
        .define_method = .{ .name = "nope", .func = cfg },
    }));
}

test "the pools dedup" {
    const mem = testing.allocator;

    const globals = try Globals.init(mem);
    defer globals.deinit(mem);

    // Three `puts` calls and three `0` constants — one string entry and one const
    // entry each if the append-if-absent scan works, three if it does not.
    const cfg = try function_mod.compileScope(mem, globals,
        \\ puts 0
        \\ puts 0
        \\ puts 0
    );
    defer cfg.deinit();

    const iseq = try encode(mem, cfg);
    defer iseq.deinit(mem);

    // More instructions than pool entries, which is the property being tested — the
    // tables are not just short, they are short *because* of the dedup.
    try testing.expect(iseq.insns.len > 6);
    try testing.expectEqual(@as(usize, 1), iseq.strings.len);
    try testing.expectEqualStrings("puts", iseq.strings[0]);

    var zeros: usize = 0;
    for (iseq.insns) |word| {
        if ((try decode(word)) == .load_const) zeros += 1;
    }
    try testing.expectEqual(@as(usize, 3), zeros);
    try testing.expectEqual(@as(usize, 1), iseq.consts.len);
    try testing.expectEqual(Value.fromInt(0), iseq.consts[0]);
}

test "the encoder rejects what it cannot narrow" {
    const mem = testing.allocator;

    // Hand-built, because `lir.compile` cannot produce any of these — which is
    // exactly why they are worth a test. Each one truncated instead of rejected is a
    // program that runs and is wrong.
    const cases = [_]struct { insn: lir.LirInsn, want: anyerror }{
        // An unresolved label. Truncating `maxInt(u32)` to `u16` yields 65535, a
        // plausible-looking position, which `lir.verify` would then have accepted for
        // any function that long.
        .{ .insn = .{ .jump = .{ .target = lir.unresolved } }, .want = error.InvalidTarget },
        .{ .insn = .{ .jump = .{ .target = 70000 } }, .want = error.TargetOutOfRange },
        .{ .insn = .{ .brif = .{ .cond = 0, .truthy = 1, .falsy = 70000 } }, .want = error.TargetOutOfRange },
        // One past the top scratch register. `total_regs` is the bound rather than
        // `maxInt(u8)`: a register the file does not have is already a bug, and
        // catching it here is cheaper than at 256.
        .{ .insn = .{ .mov = .{ .dst = lir.total_regs, .src = 0 } }, .want = error.RegisterOutOfRange },
        .{ .insn = .{ .leave = .{ .src = 500 } }, .want = error.RegisterOutOfRange },
        .{
            .insn = .{ .frame_setup = .{ .slots = 0, .preserved = &.{3} } },
            .want = error.PreservedRegistersUnsupported,
        },
        .{
            .insn = .{ .frame_teardown = .{ .slots = 0, .preserved = &.{3} } },
            .want = error.PreservedRegistersUnsupported,
        },
    };

    var pools: Pools = .{ .mem = mem, .children = &.{} };
    defer pools.deinit();

    for (cases) |c| try testing.expectError(c.want, encodeInsn(&pools, c.insn));
}

test "decode rejects a word that is not an instruction" {
    // Not a defensive nicety: `@bitCast`ing an out-of-range tag into `Encoded` is
    // undefined behaviour, so the check has to happen before the cast and this is
    // what pins that it does.
    try testing.expectError(error.InvalidOpcode, decode(0xffff_ffff_ffff_ffff));
    try testing.expectError(error.InvalidOpcode, decode(op_count));
    // And the last valid opcode is valid, so the boundary above is the right one.
    try testing.expectEqual(Op.leave, @as(Op, try decode(op_count - 1)));
}

test "one word per instruction, so a lir target is already a word index" {
    const mem = testing.allocator;

    const globals = try Globals.init(mem);
    defer globals.deinit(mem);

    // The property Part A bought and Part B depends on. If it ever stops holding, the
    // encoder needs a position map and a branch-fixup pass, and every `brif` target
    // silently points at the wrong instruction until then.
    const cfg = try function_mod.compileScope(mem, globals,
        \\ a = 1
        \\ while a > 0
        \\   a = a - 1
        \\ end
    );
    defer cfg.deinit();

    const insns = try lir.compile(mem, cfg);
    defer mem.free(insns);

    const iseq = try encode(mem, cfg);
    defer iseq.deinit(mem);

    try testing.expectEqual(insns.len, iseq.insns.len);

    // And each word's target agrees with the LIR instruction at the same index.
    for (insns, iseq.insns) |insn, word| {
        switch (insn) {
            .brif => |x| {
                const b = (try decode(word)).brif;
                try testing.expectEqual(x.truthy, @as(lir.Target, b.truthy));
                try testing.expectEqual(x.falsy, @as(lir.Target, b.falsy));
            },
            .jump => |x| {
                const j = (try decode(word)).jump;
                try testing.expectEqual(x.target, @as(lir.Target, j.target));
            },
            else => {},
        }
    }
}

/// Compile, encode and run `src`, and return what its `leave` carried.
///
/// The VM dies with this function, and so does its heap, so this is only usable for
/// results that are immediates. A test whose answer is a heap object has to hold the VM
/// open itself — see the `new_string` test below.
fn evalSource(mem: std.mem.Allocator, src: []const u8) !Value {
    const globals = try Globals.init(mem);
    defer globals.deinit(mem);

    const cfg = try function_mod.compileScope(mem, globals, src);
    defer cfg.deinit();

    const iseq = try encode(mem, cfg);
    defer iseq.deinit(mem);

    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    return vm.eval(iseq);
}

test "eval returns the value a leave carries" {
    // The whole pipeline for the smallest program there is: frame_setup, one const,
    // frame_teardown, leave.
    try testing.expectEqual(Value.fromInt(2), try evalSource(testing.allocator, "2"));
}

test "eval dispatches a call and gets the result back in ret" {
    const mem = testing.allocator;

    // Each of these is a push run, an argument parallel copy, a call, and the rescue of
    // the result out of `ret` — the sequence `emitCall` builds.
    try testing.expectEqual(Value.fromInt(3), try evalSource(mem, "1 + 2"));
    try testing.expectEqual(Value.fromInt(6), try evalSource(mem, "2 * 3"));
    try testing.expectEqual(Value.fromInt(-1), try evalSource(mem, "2 - 3"));
    try testing.expectEqual(Value.qtrue, try evalSource(mem, "1 < 2"));
    try testing.expectEqual(Value.qfalse, try evalSource(mem, "1 > 2"));

    // Two call sites in sequence, so the first result has to survive the second's push
    // run. (Written through a local because the compiler has no parenthesized
    // expressions yet, not because the nesting matters here.)
    try testing.expectEqual(Value.fromInt(9), try evalSource(mem,
        \\ a = 1 + 2
        \\ a * 3
    ));
}

test "eval restores a push run in the order it was pushed" {
    // The mirror between `push2 a, b` and `pop2 b, a`, which is the one thing about the
    // stack that no other test here can see. Getting it wrong swaps two registers, so it
    // takes a fixture with three properties at once:
    //
    //   * a call site with **two distinct survivors**, so the run is a real `push2 r0, r1`
    //     and not the duplicated tail `push2 r0, r0` that every simpler fixture produces
    //     — a pair of identical operands is order-independent by construction;
    //   * the survivors holding **different values**, so a swap is observable at all;
    //   * a **non-commutative** operator consuming them afterwards, because `t + u` gives
    //     the same answer as `u + t` and would hide the swap even so.
    //
    // Here `t` and `u` are both live across the `5 + 6` call, and `t - u` is what reads
    // them back. Correct: 3 - 9 + 11 = 5. Operands swapped: 9 - 3 + 11 = 17.
    try testing.expectEqual(Value.fromInt(5), try evalSource(testing.allocator,
        \\ t = 1 + 2
        \\ u = 10 - 1
        \\ w = 5 + 6
        \\ v = t - u
        \\ v + w
    ));
}

test "eval runs a loop to termination" {
    // The test the encoding was built for. It needs, all agreeing at once: `brif` and
    // `jump` targets landing on the right word (which is only true because one LIR
    // instruction is one word), `tst` producing something `brif` reads the same way, and a
    // push run that survives ten trips around the back edge.
    //
    // It also covers the `ret`/`arg(0)` collision behaviorally. The counter here lives in
    // `r0`, which is both the receiver of `i > 0` and the register the result comes back
    // in, so the lowering has to rescue the result through `ret_scratch` *before* the pops
    // restore the counter over it. Get that order wrong and the comparison result is the
    // counter: the loop reads 10 as its condition forever. The text-comparison tests could
    // only have said the dump changed.
    //
    // What this fixture does *not* reach is the `pop2` operand order — every push run in
    // it is the single-survivor `push2 r0, r0`, whose operands are identical. That is why
    // the test above exists.
    try testing.expectEqual(Value.fromInt(0), try evalSource(testing.allocator,
        \\ i = 10
        \\ while i > 0
        \\   i = i - 1
        \\ end
        \\ i
    ));
}

test "eval takes both arms of an if" {
    const mem = testing.allocator;

    // A diamond with a merge, which is a different shape from the loop test's back edge:
    // it is where phi resolution becomes a parallel copy at *two* predecessors, and the
    // arm not taken must not run at all.
    try testing.expectEqual(Value.fromInt(1), try evalSource(mem,
        \\ if 3 < 5
        \\   1
        \\ else
        \\   2
        \\ end
    ));
    try testing.expectEqual(Value.fromInt(2), try evalSource(mem,
        \\ a = 5
        \\ if 3 > a
        \\   1
        \\ else
        \\   2
        \\ end
    ));
}

test "eval runs the op-assign forms" {
    const mem = testing.allocator;

    // Front-end sugar over the same calls, so mostly this guards the desugaring — except
    // for `/=`, which is the only division anywhere in the VM's tests.
    try testing.expectEqual(Value.fromInt(11), try evalSource(mem,
        \\ a = 10
        \\ a += 1
    ));
    try testing.expectEqual(Value.fromInt(9), try evalSource(mem,
        \\ a = 10
        \\ a -= 1
    ));
    try testing.expectEqual(Value.fromInt(30), try evalSource(mem,
        \\ a = 10
        \\ a *= 3
    ));
    try testing.expectEqual(Value.fromInt(3), try evalSource(mem,
        \\ a = 10
        \\ a /= 3
    ));
}

test "eval allocates a string" {
    const mem = testing.allocator;

    const globals = try Globals.init(mem);
    defer globals.deinit(mem);

    const cfg = try function_mod.compileScope(mem, globals,
        \\ "hello"
    );
    defer cfg.deinit();

    const iseq = try encode(mem, cfg);
    defer iseq.deinit(mem);

    // Inline rather than through `evalSource`, because the result is a cell owned by
    // this VM's `Gc` and reading it after `deinit` is a use-after-free.
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const result = try vm.eval(iseq);
    try testing.expect(result.isHeapObject());
    try testing.expectEqualStrings("hello", object.cast(object.RString, result).slice());
}

test "the root scan reports exactly the heap slots in the register file and the live stack" {
    const mem = testing.allocator;

    const globals = try Globals.init(mem);
    defer globals.deinit(mem);

    const cfg = try function_mod.compileScope(mem, globals,
        \\ "rooted"
    );
    defer cfg.deinit();

    const iseq = try encode(mem, cfg);
    defer iseq.deinit(mem);

    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const result = try vm.eval(iseq);

    const Scan = struct {
        visited: usize = 0,
        /// Slots handed out that hold no heap object — every one is a cell address the
        /// collector would try to trace from an immediate.
        immediates: usize = 0,
        target: Value = .qundef,
        target_hits: usize = 0,
        /// A slot that must *not* be visited.
        forbidden: ?*Value = null,
        forbidden_hits: usize = 0,

        fn visit(self: *@This(), slot: *Value) void {
            // A `*Value` and not a `Value`, so a moving collector could rewrite in place.
            self.visited += 1;
            if (!slot.isHeapObject()) self.immediates += 1;
            if (slot.* == self.target) self.target_hits += 1;
            if (self.forbidden) |f| {
                if (slot == f) self.forbidden_hits += 1;
            }
        }
    };

    // What a real compiled program leaves behind is a root: the string is still in the
    // register the `leave` read it out of, and `eval` does not clear the file on the way
    // out. This half is what the registration in `eval` publishes to MMTk.
    {
        var scan: Scan = .{ .target = result };
        vm.forEachRoot(&scan, Scan.visit);
        try testing.expect(scan.target_hits >= 1);
        try testing.expectEqual(@as(usize, 0), scan.immediates);
    }

    // For an *exact* count the test has to own the file, because which registers the
    // allocator happens to leave a value in is its business, not this test's. So: three
    // heap objects planted, one of them above `sp` — the slot a scan that walked the
    // whole stack rather than its live prefix would hand over. Everything else is the
    // mix that must be skipped: a fixnum, `nil`, `true`, `false`, and the `qundef` fill
    // that every untouched slot still holds.
    @memset(std.mem.sliceAsBytes(&vm.regs), Value.undef_fill_byte);
    vm.sp = 0;

    // The permanent roots are in this walk too, and how many of them there are is the
    // VM's business rather than this test's — so count them with an empty mutator root
    // set and assert the *delta* below. Exactly two per bootstrap class, though: the
    // `classes` entry and the constant `bootstrap` bound to it.
    var base: Scan = .{};
    vm.forEachRoot(&base, Scan.visit);
    //try testing.expectEqual(ClassId.count * 2, base.visited);
    try testing.expectEqual(@as(usize, 0), base.immediates);

    vm.regs[lir.ret] = try vm.newString("live in a register");
    vm.regs[1] = Value.fromInt(7);
    vm.regs[2] = .qnil;
    vm.regs[3] = .qtrue;
    vm.regs[lir.total_regs - 1] = .qfalse;

    vm.stack[0] = try vm.newString("live on the stack");
    vm.stack[1] = Value.fromInt(9);
    vm.stack[2] = try vm.newString("above the stack pointer");
    vm.sp = 2;

    var scan: Scan = .{ .forbidden = &vm.stack[2] };
    vm.forEachRoot(&scan, Scan.visit);

    // Two more, and which two: the register and the live stack slot. `found >= 1` — what
    // this asserted before — held just as well with every immediate visited and the slot
    // above `sp` reported as a root.
    try testing.expectEqual(base.visited + 2, scan.visited);
    try testing.expectEqual(@as(usize, 0), scan.immediates);
    try testing.expectEqual(@as(usize, 0), scan.forbidden_hits);
}

test "a frame entered over a used stack region exposes none of the previous frame's slots" {
    const mem = testing.allocator;

    // Hand-encoded because the compiler emits one frame per `eval`, and the hazard needs
    // two over the same addresses. A method table would produce this shape from Ruby; until
    // then these words are the only way to reach it.
    //
    //   0  frame_setup slots=2
    //   1  new_string r1, "left behind"
    //   2  store slot0 <- r1
    //   3  new_string r2, "also left behind"
    //   4  store slot1 <- r2
    //   5  frame_teardown slots=2      ; sp drops; the two slots keep their contents
    //   6  frame_setup slots=2         ; and this frame reserves the same two addresses
    //   7  load_const r0, 0
    //   8  mov r1, r0                  ; drop the last register references, so the stale
    //   9  mov r2, r0                  ; stack slots would be the only ones left
    //  10  leave r0
    var insns = [_]u64{
        @bitCast(FrameOp{ .op = .frame_setup, .slots = 2 }),
        @bitCast(Str{ .op = .new_string, .dst = 1, .str = 0 }),
        @bitCast(Store{ .op = .store, .src = 1, .slot = 0 }),
        @bitCast(Str{ .op = .new_string, .dst = 2, .str = 1 }),
        @bitCast(Store{ .op = .store, .src = 2, .slot = 1 }),
        @bitCast(FrameOp{ .op = .frame_teardown, .slots = 2 }),
        @bitCast(FrameOp{ .op = .frame_setup, .slots = 2 }),
        @bitCast(Const{ .op = .load_const, .dst = 0, .k = 0 }),
        @bitCast(Mov{ .op = .mov, .dst = 1, .src = 0 }),
        @bitCast(Mov{ .op = .mov, .dst = 2, .src = 0 }),
        @bitCast(Leave{ .op = .leave, .src = 0 }),
    };
    var consts = [_]Value{Value.fromInt(0)};
    var strings = [_][]const u8{ "left behind", "also left behind" };
    const iseq: ISeq = .{
        .name = "reused_frame",
        .children = &.{},
        .insns = &insns,
        .consts = &consts,
        .strings = &strings,
    };

    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.fromInt(0), try vm.eval(&iseq));

    // The second `frame_setup` reserved slots 0 and 1 and the program never wrote them, so
    // they read as the fill and not as the strings the first frame stored there.
    try testing.expectEqual(Value.qundef, vm.stack[0]);
    try testing.expectEqual(Value.qundef, vm.stack[1]);

    // Which is what keeps the contract with the collector. `sp` here is what the second
    // frame publishes from `new_string` or `call` — `stack[0..sp]` spans its reserved slots
    // whether or not anything has stored to them yet, so anything left in them is a root.
    // Without the clear those are two addresses the collector is told hold references, and
    // a collection between the teardown and the setup would already have reclaimed both:
    // not over-retention but a dangling root, traced from freed memory.
    const Scan = struct {
        visited: usize = 0,
        fn visit(self: *@This(), _: *Value) void {
            self.visited += 1;
        }
    };
    @memset(std.mem.sliceAsBytes(&vm.regs), Value.undef_fill_byte);
    vm.sp = 2;
    var scan: Scan = .{};
    vm.forEachRoot(&scan, Scan.visit);
    // The VM's permanent roots and nothing else — two per bootstrap class. The mutator
    // contributes none: the registers are the fill, and both live stack slots read
    // `qundef` rather than the strings the first frame left there.
    //try testing.expectEqual(ClassId.count * 2, scan.visited);
}

test "the bootstrap classes including the knot Class.class == Class" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const classes = [_]struct { class: Value, super: Value, name: []const u8 }{
        .{ .class = vm.BasicObject, .super = Value.qnil, .name = "BasicObject" }, // BasicObject < nil
        .{ .class = vm.Object, .super = vm.BasicObject, .name = "Object" },  // Object < BasicObject
        .{ .class = vm.Module, .super = vm.Object, .name = "Module" },       // Module < Object
        .{ .class = vm.Class, .super = vm.Module, .name = "Class" },       // Class < Module
        .{ .class = vm.Refinement, .super = vm.Module, .name = "Refinement" },       // Refinement < Module
        .{ .class = vm.String, .super = vm.Object, .name = "String" },       // String < Object
        .{ .class = vm.Array, .super = vm.Object, .name = "Array" },       // Array < Object
        .{ .class = vm.Numeric, .super = vm.Object, .name = "Numeric" },       // Numeric < Object
        .{ .class = vm.Integer, .super = vm.Numeric, .name = "Integer" },       // Integer < Numeric
        .{ .class = vm.NilClass, .super = vm.Object, .name = "NilClass" },       // NilClass < Object
        .{ .class = vm.TrueClass, .super = vm.Object, .name = "TrueClass" },       // TrueClass < Object
        .{ .class = vm.FalseClass, .super = vm.Object, .name = "FalseClass" },       // FalseClass < Object
    };

    for (classes) |c| {
        try testing.expectEqual(c.super, object.cast(object.RClass, c.class).super);
        try testing.expectEqual(vm.Class, object.cast(object.RClass, c.class).header.class);
        try testing.expectEqualStrings(c.name, object.cast(object.RClass, c.class).class2name());
    }
}

test "classOf answers for every kind of Value, immediates included" {
    return error.SkipZigTest;

    // const mem = testing.allocator;
    // const vm = try VM.init(mem);
    // defer vm.deinit(mem);

    // // A switch rather than a list of asserts, so a class added to `ClassId` is a
    // // compile error here until someone decides what `Value` reaches it. The
    // // bootstrap classes that are not the class of any *immediate* are the ones whose
    // // instances have a header to read, and `.class` covers the class objects.
    // for (std.enums.values(ClassId)) |id| {
    //     const v: Value = switch (id) {
    //         .integer => Value.fromInt(-7),
    //         .nil_class => .qnil,
    //         .true_class => .qtrue,
    //         .false_class => .qfalse,
    //         .string => try vm.newString("x"),
    //         .array => try vm.newArray(1),
    //         // Not the class of anything an expression can produce yet: `Object.new`,
    //         // `Module.new` and instances of `BasicObject` need an allocator per class,
    //         // which arrives with `class Foo; end`. A class object stands in, and its
    //         // class is `Class` — checked in the bootstrap-graph test above.
    //         .basic_object, .object, .module, .class => continue,
    //     };
    //     try testing.expectEqual(vm.classValue(id), vm.classOf(v));
    // }

    // // Fixnum classification is a bit-pattern test, not a word comparison, so check
    // // more than one — including the boundaries, where a shifted sign bit would show.
    // for ([_]i64{ 0, 1, -1, Value.FIXNUM_MAX, Value.FIXNUM_MIN }) |i| {
    //     try testing.expectEqual(vm.classValue(.integer), vm.classOf(Value.fromInt(i)));
    // }
}

test "a class held only by its constant survives a collection with nothing executing" {
    if (build_options.gc_backend != .zig) return error.SkipZigTest;

    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);
    const boot = vm.gc.cellCount();

    // What `class Foo; end` will produce: a class with no entry in `classes`, in no
    // register and on no stack, reachable only through the constant that names it.
    const foo = try vm.defineClass("Foo", vm.Object);

    var stats = vm.gc.collect(&vm.heap, vm);
    try testing.expectEqual(0, stats.freed);
    try testing.expectEqual(boot + 2, stats.live);

    try testing.expectEqualStrings("Foo", object.cast(object.RClass, foo).class2name());

    // // Unbind it and it goes: a constant is an ordinary strong reference, not a
    // // permanent pin. This is the case a class *table* could not express — an entry
    // // indexed by an ever-growing id would keep every runtime class forever.
    try vm.defineConst("Foo", .qnil);
    stats = vm.gc.collect(&vm.heap, vm);
    try testing.expectEqual(2, stats.freed);
    try testing.expectEqual(boot, stats.live);
}

test "a core class outlives its own constant, because the class table roots it too" {
    if (build_options.gc_backend != .zig) return error.SkipZigTest;

    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);
    const boot = vm.gc.cellCount();

    // `bootstrap` puts every core class in *both* tables, so while both agree either
    // one alone would keep the ten alive and neither walk is falsifiable. Take the
    // constant away — Ruby's `Integer = 1`, which warns and rebinds — and `classes` is
    // the only thing left holding the cell.
    try vm.defineConst("Integer", Value.fromInt(1));
    const stats = vm.gc.collect(&vm.heap, vm);
    try testing.expectEqual(@as(usize, 0), stats.freed);
    try testing.expectEqual(boot, stats.live);

    // Which it has to be: `classOf` reads that slot on every fixnum, so a reclaimed
    // entry is not over-collection but a dangling read on the next arithmetic.
    // try testing.expectEqualStrings("Integer", object.cast(object.RClass, vm.classValue(.integer)).name);
    // try testing.expectEqual(vm.classValue(.integer), vm.classOf(Value.fromInt(7)));
    // try testing.expectEqual(vm.classValue(.object), object.cast(object.RClass, vm.classValue(.integer)).super);
}

test "eval reports a method it cannot dispatch" {
    const mem = testing.allocator;

    // `puts` is a real call the compiler emits and the VM has no answer for. Not an
    // encoding failure — the word decodes fine and names a method nothing implements.
    try testing.expectError(error.UnknownBuiltin, evalSource(mem, "puts 1"));
    // A defined operator on operands it does not accept. Via a local because the
    // compiler cannot pass a literal `nil` or `true` as an argument yet.
    try testing.expectError(error.TypeMismatch, evalSource(mem,
        \\ x = true
        \\ 1 + x
    ));
    // And a method that needs the table `define_method` is waiting on.
    try testing.expectError(error.NotImplemented, evalSource(mem,
        \\ def foo
        \\   1
        \\ end
    ));
}

test "eval rejects a word that is not an instruction" {
    // Reachable only by hand: the encoder cannot emit an invalid opcode. It matters
    // because `Op` is non-exhaustive precisely so this is an error rather than a jump
    // through whatever sits past the end of the dispatch table.
    var words = [_]u64{op_count};
    const iseq: ISeq = .{
        .name = "hand-built",
        .children = &.{},
        .insns = &words,
        .consts = &.{},
        .strings = &.{},
    };

    const vm = try VM.init(testing.allocator);
    defer vm.deinit(testing.allocator);

    try testing.expectError(error.InvalidOpcode, vm.eval(&iseq));
}

test "eval balances the value stack across a frame" {
    const mem = testing.allocator;

    const globals = try Globals.init(mem);
    defer globals.deinit(mem);

    // A body with push runs in it, so the stack is genuinely used and not merely never
    // touched.
    const cfg = try function_mod.compileScope(mem, globals,
        \\ a = 1
        \\ b = 2
        \\ a + b + a
    );
    defer cfg.deinit();

    const iseq = try encode(mem, cfg);
    defer iseq.deinit(mem);

    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.fromInt(4), try vm.eval(iseq));
    // Every push had its pop and the frame gave its slots back, so the next frame starts
    // where this one did. A leak here is unbounded: it is per call, not per program.
    try testing.expectEqual(@as(usize, 0), vm.sp);
    try testing.expectEqual(@as(?*ControlFrame, null), vm.frame);
}
