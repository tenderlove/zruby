const std = @import("std");
pub const Value = @import("../../value.zig").Value;
const function_mod = @import("../../frontend/function.zig");
const Function = function_mod.Function;
const Interval = function_mod.Interval;
const BasicBlock = @import("../../frontend/basic_block.zig").BasicBlock;
const ir = @import("../../frontend/ir.zig");
const Insn = ir.InstructionListNode;
const parcopy = @import("../../utils/parcopy.zig");
const regalloc = @import("../regalloc.zig");
const Globals = @import("../../globals.zig").Globals;
const CatchEntry = @import("../../iseq.zig").CatchEntry;

pub const Reg = u16;

pub const Slot = u16;

pub const num_regs: Reg = 16;
pub const reload_a: Reg = num_regs;
pub const reload_b: Reg = num_regs + 1;
pub const reload_c: Reg = num_regs + 2;
pub const parcopy_spare: Reg = num_regs + 3;
/// The argument parcopy is finished by the time this is needed, so it could
/// share `parcopy_spare` — but only for that reason, so it gets its own.
pub const ret_scratch: Reg = num_regs + 4;
/// Where a call site stages the block it passes.
pub const blk_transfer: Reg = num_regs + 5;

/// Size of the whole register file: the allocatable set plus the six scratch
/// registers above it. One named size, so a consumer that has to bound a register
/// (an encoder narrowing `Reg` to a byte, a shadow stack in `verify`) has something
/// to bound it *by* instead of repeating `num_regs + 6`.
pub const total_regs: Reg = num_regs + 6;

comptime {
    std.debug.assert(blk_transfer == total_regs - 1);
}

const reload_regs = [_]Reg{ reload_a, reload_b, reload_c };

/// Arguments arrive in the bottom of the allocatable file and the result comes
/// back in `arg(0)`, as on arm64. Being *inside* the allocatable set is what
/// makes a copy an identity whenever the allocator already put the value where
/// the convention wants it — and it is why `getparam` cannot exist: an
/// instruction that reads "argument N" has no way to say that registers
/// `0..argc-1` are spoken for before the first definition.
pub const max_args: u8 = 8; // including the receiver
pub const ret: Reg = 0;

pub fn arg(index: u8) Reg {
    std.debug.assert(index < max_args);
    return index;
}

comptime {
    std.debug.assert(max_args <= num_regs);
}

pub const Target = u32;

pub const unresolved: Target = std.math.maxInt(Target);

pub const Frame = struct {
    slots: Slot,
    preserved: []const Reg,
};

pub const LirInsn = union(enum) {
    mov: struct { dst: Reg, src: Reg },
    load: struct { dst: Reg, slot: Slot },
    store: struct { slot: Slot, src: Reg },
    load_cref: struct { dst: Reg },
    load_block: struct { dst: Reg },

    load_const: struct { dst: Reg, val: Value },
    new_string: struct { dst: Reg, val: []const u8 },
    load_symbol: struct { dst: Reg, name: []const u8 },
    get_constant: struct { dst: Reg, cref: Reg, name: []const u8 },
    set_constant: struct { cref: Reg, name: []const u8, src: Reg },
    get_cbase: struct { dst: Reg, cref: Reg },
    tst: struct { dst: Reg, src: Reg },
    define_method: struct { cref: Reg, name: []const u8, func: *Function, arity: u8 },
    definesmethod: struct { recv: Reg, cref: Reg, name: []const u8, func: *Function, arity: u8 },
    define_module: struct { cbase: Reg, cref: Reg, name: []const u8, func: *Function },
    define_class: struct { cbase: Reg, cref: Reg, super: Reg, name: []const u8, func: *Function },

    make_block: struct { dst: Reg, self: Reg, cref: Reg, blk: Reg, arity: u8, func: *Function },
    invoke_block: struct { argc: u8 },

    /// Receiver in `arg(0)`, arguments in `arg(1)`..`arg(argc-1)`, result in
    /// `ret` — all moved into place by `mov`s the lowering emits, so nothing
    /// here names a register. `argc` counts the receiver. When `has_block`, the
    /// block value was staged in `blk_transfer` by the same copies; the callee's
    /// frame push moves it into the frame's block slot.
    call: struct { name: []const u8, argc: u8, has_block: bool = false },

    /// Push 2 regs on the stack
    push2: struct { a: Reg, b: Reg },
    /// Pop 2 values from the stack and write them to a and b
    pop2: struct { a: Reg, b: Reg },

    frame_setup: Frame,
    frame_teardown: Frame,

    jump: struct { target: Target },
    brif: struct { cond: Reg, truthy: Target, falsy: Target },
    /// Emit `frame_teardown` immediately before each of these rather than
    /// folding it in: one function can return from several places, and an
    /// explicit teardown per return is what makes a missing one visible.
    leave: struct { src: Reg },

    /// Get the ep at `depth` and write it to `dst`.
    /// `depth == 0` is this frame's own env
    /// base; `depth > 0` follows the block's `RBlock.ep` chain.
    get_ep: struct { dst: Reg, depth: u16 },

    /// Load/store a local at `ep[offset]`, where `ep` came from `get_ep`. See
    /// `Function.env_size`.
    getlocal: struct { dst: Reg, ep: Reg, offset: u16 },
    setlocal: struct { ep: Reg, offset: u16, src: Reg },
    get_exception: struct { dst: Reg },
    new_hash: struct { dst: Reg, size: Reg },
    new_array: struct { dst: Reg, size: Reg },
    aset: struct { recv: Reg, key: Reg, value: Reg },
    invoke_builtin: struct { index: u16, argc: u8 },
    set_global: struct { name: []const u8, src: Reg },
    get_global: struct { dst: Reg, name: []const u8 },
    push_arg: struct { src: Reg },
    load_incoming: struct { dst: Reg, back: u16 },
    drop_args: struct { count: u16 },
};

/// Allocate registers for `func` and lower it to a flat LIR.
pub fn compile(mem: std.mem.Allocator, func: *Function) !Compiled {
    return compileWithRegs(mem, func, num_regs);
}

pub fn compileWithRegs(mem: std.mem.Allocator, func: *Function, regs: usize) !Compiled {
    std.debug.assert(regs > 0 and regs <= num_regs);

    var info = try func.analyze(mem);
    defer info.deinit();

    const intervals = try func.buildIntervals(mem, &info);
    defer {
        for (intervals) |*iv| iv.deinit(mem);
        mem.free(intervals);
    }

    detachOverflowParams(intervals, func);
    try hintCallingConvention(intervals, func);
    markHandlerLiveIn(intervals, func, &info);
    const spills = try regalloc.linearScan(mem, intervals, regs);
    try verifyHandlerLiveIn(intervals, func, &info);
    return resolveSSA(mem, func, intervals, spills);
}

pub const Compiled = struct {
    insns: []LirInsn,
    catches: []const CatchEntry,
};

/// An unwind restores no registers, so every value a landing pad reads has to be
/// in memory.
fn markHandlerLiveIn(intervals: []Interval, func: *Function, info: *const Function.FunctionInfo) void {
    for (func.blocks) |b| {
        const pad = b.handler orelse continue;
        var it = info.liveIn(pad).iterator(.{});
        while (it.next()) |id| intervals[id].must_spill = true;
    }
}

fn verifyHandlerLiveIn(intervals: []const Interval, func: *Function, info: *const Function.FunctionInfo) !void {
    for (func.blocks) |b| {
        const pad = b.handler orelse continue;
        var it = info.liveIn(pad).iterator(.{});
        while (it.next()) |id| {
            if (intervals[id].spill_slot == null) return error.HandlerLiveInNotSpilled;
        }
    }
}

/// Where the allocator left a value: in a register, in a frame slot, or it's
/// incoming stack slot (below FP).
const Home = union(enum) {
    reg: Reg,
    slot: Slot,
    incoming: u16,

    pub fn order(a: Home, b: Home) std.math.Order {
        const tags = std.math.order(@intFromEnum(a), @intFromEnum(b));
        if (tags != .eq) return tags;
        return switch (a) {
            .reg => |x| std.math.order(x, b.reg),
            .slot => |x| std.math.order(x, b.slot),
            .incoming => |x| std.math.order(x, b.incoming),
        };
    }
};

/// The allocation result as the lowering reads it.
///
/// We need this in order to calculate the spill slot since they will be above
/// any env slots we needed to allocate.
const Layout = struct {
    intervals: []Interval,
    env_base: Slot,
    argc: u16,

    fn homeOf(self: Layout, insn: *Insn) Home {
        const target = insn.resolve();
        // An overflow parameter has no allocated home: it stays in its incoming slot
        // and is loaded at each use. `back = argc - index` (the last argument is at
        // `fp - 1`), the same offset `load_incoming` reads.
        if (target.data == .getparam) {
            const idx = target.data.getparam.index;
            if (idx >= max_args) return .{ .incoming = @intCast(@as(usize, self.argc) - idx) };
        }
        const iv = self.intervals[target.id];
        if (iv.assigned) |reg| return .{ .reg = @intCast(reg) };
        return .{ .slot = self.env_base + @as(Slot, @intCast(iv.spill_slot.?)) };
    }
};

// This figures out what reload reg to use
const Site = struct {
    mem: std.mem.Allocator,
    out: *std.ArrayList(LirInsn),
    layout: Layout,

    /// Which value each scratch register is holding, `reload_regs` order.
    held: [reload_regs.len]ir.InstructionId = undefined,
    len: usize = 0,

    /// Where a spilled result has to be stored once the instruction has computed
    /// it. Set by `write`, emitted by `flush`.
    pending: ?Slot = null,

    // Get the register to read `op` from.  This could end up loading the
    // value from memory in the case that it's been spilled or is an incoming
    // overflow parameter
    fn read(self: *Site, op: *Insn) !Reg {
        const target = op.resolve();
        const home = self.layout.homeOf(target);
        switch (home) {
            .reg => |r| return r,
            .slot, .incoming => {},
        }
        for (self.held[0..self.len], reload_regs[0..self.len]) |id, reg| {
            if (id == target.id) return reg;
        }
        // One more spilled operand than there are scratch registers. Adding a
        // scratch is the fix — see `reload_regs` — and failing here is what makes
        // the day that happens obvious rather than silent.
        if (self.len == reload_regs.len) return error.OutOfReloadRegisters;
        const reg = reload_regs[self.len];
        self.held[self.len] = target.id;
        self.len += 1;
        switch (home) {
            .slot => |slot| try self.out.append(self.mem, .{ .load = .{ .dst = reg, .slot = slot } }),
            .incoming => |back| try self.out.append(self.mem, .{ .load_incoming = .{ .dst = reg, .back = back } }),
            .reg => unreachable,
        }
        return reg;
    }

    /// The register `insn`'s result is written to.
    ///
    /// Any instruction that writes to a slot is considered a "spill" and we'll
    /// need to load / store it.
    fn write(self: *Site, insn: *Insn) Reg {
        return switch (self.layout.homeOf(insn)) {
            .reg => |r| r,
            .slot => |s| blk: {
                self.pending = s;
                break :blk reload_a;
            },
            .incoming => unreachable,
        };
    }

    /// Store a spilled result, immediately after the instruction that computed it.
    fn flush(self: *Site) !void {
        const slot = self.pending orelse return;
        try self.out.append(self.mem, .{ .store = .{ .slot = slot, .src = reload_a } });
    }
};

/// Remove live intervals from overflow parameters.  We want overflow
/// parameters to get re-materialized as loads, so we're going to clear their
/// live ranges.  Then linear scan won't try to assign regs.
fn detachOverflowParams(intervals: []Interval, func: *Function) void {
    var it = func.head.instructionIter(.{});
    while (it.next()) |insn| {
        if (insn.alias != null) continue;
        switch (insn.data) {
            .getparam => |x| if (x.index >= max_args) {
                intervals[insn.id].ranges.clearRetainingCapacity();
                intervals[insn.id].uses.clearRetainingCapacity();
            },
            .phi => {},
            else => break,
        }
    }
}

fn hintCallingConvention(intervals: []Interval, func: *Function) !void {
    const b = func.head;
    std.debug.assert(b.entry);

    var it = b.instructionIter(.{});
    while (it.next()) |insn| {
        if (insn.alias != null) continue;
        const x = switch (insn.data) {
            .getparam => |x| x,
            .phi => continue,
            else => break,
        };
        if (x.index >= max_args) continue;
        // Dead parameters are dropped by DCE and have no interval to hint; the
        // ones left are not necessarily `arg(0), arg(1), ...` in order, which is
        // the same reason `entryCopies` has to be a parallel copy.
        intervals[insn.id].hint = arg(@intCast(x.index));
    }
}

fn resolveSSA(mem: std.mem.Allocator, func: *Function, intervals: []Interval, spill_slots: u64) !Compiled {
    for (intervals) |*iv| {
        if (iv.assigned) |reg| std.debug.assert(reg < num_regs);
    }

    const arena = func.arena.allocator();

    var out: std.ArrayList(LirInsn) = .empty;
    errdefer out.deinit(mem);

    // Target ids 0..blocks.len-1 are HIR blocks — `simplify` renumbered
    // names to match RPO index. Ids past that are critical-edge stubs.
    var positions: std.ArrayList(Target) = .empty;
    defer positions.deinit(mem);
    try positions.appendNTimes(mem, unresolved, func.blocks.len);

    const layout: Layout = .{ .intervals = intervals, .env_base = func.env_size, .argc = func.arity.argc() };
    const frame: Frame = .{
        .slots = std.math.cast(Slot, @as(u64, func.env_size) + spill_slots) orelse
            return error.FrameTooLarge,
        // Nothing is callee-saved, so a prologue has nothing to preserve: the
        // survivors of each call are pushed at the call site instead.
        .preserved = &.{},
    };

    // Placement is decided before emitting anything, because the critical
    // case has to redirect a terminator that gets emitted mid-walk.
    const tail = try mem.alloc(?[]Move, func.blocks.len);
    defer mem.free(tail);
    @memset(tail, null);
    // Unreachable as things stand: a successor with one predecessor has
    // one-argument phis, which are trivial, and trivial phis are already
    // forwarded to `alias` and skipped below — so the edge has no copies to
    // place. Kept because the case reappears the moment something else
    // introduces a phi that removal doesn't reach, and silently mishandling
    // it would be worse than carrying three lines.
    const head = try mem.alloc(?[]Move, func.blocks.len);
    defer mem.free(head);
    @memset(head, null);

    try verifyParamPrologue(func);

    const Stub = struct { from: u64, to: u64, id: Target, copies: []Move };
    var stubs: std.ArrayList(Stub) = .empty;
    defer stubs.deinit(mem);

    for (func.blocks) |s| {
        // `simplify` renumbers names to RPO index, so a name past the end
        // means the caller skipped it and `positions` would be indexed out
        // of range below.
        if (s.name >= func.blocks.len) return error.BlockNamesNotNormalized;

        var phis = s.phiIter();
        const has_phi = phis.next() != null;
        if (!has_phi) continue;

        for (s.predecessors.items, 0..) |p, pi| {
            const copies = try edgeCopies(arena, layout, s, pi);
            if (copies.len == 0) continue;

            if (countSuccessors(p) == 1) {
                tail[p.name] = copies;
            } else if (s.predecessors.items.len == 1) {
                head[s.name] = copies;
            } else {
                const id: Target = @intCast(positions.items.len);
                try positions.append(mem, unresolved);
                try stubs.append(mem, .{ .from = p.name, .to = s.name, .id = id, .copies = copies });
            }
        }
    }

    // Where each block ended, so a protected block's pc range is known once the
    // walk is done. Its start is `positions.items[b.name]`.
    const ends = try mem.alloc(usize, func.blocks.len);
    defer mem.free(ends);

    for (func.blocks) |b| {
        positions.items[b.name] = @intCast(out.items.len);

        if (b.entry) {
            try out.append(mem, .{ .frame_setup = frame });
            // Copy entry (register) parameters in to their assign regs.
            try emitParallel(mem, arena, &out, try entryCopies(arena, layout, b));
        }
        if (head[b.name]) |copies| try emitParallel(mem, arena, &out, copies);

        var it = b.instructionIter(.{});
        while (it.next()) |insn| {
            if (insn.alias != null) continue;
            // Fresh per instruction: a reload is live for exactly the instruction
            // that asked for it, and nothing between two instructions preserves a
            // scratch register.
            var site: Site = .{ .mem = mem, .out = &out, .layout = layout };
            switch (insn.data) {
                // Both are deconstructed into parallel copies rather than
                // instructions: phis into the edge copies placed above,
                // parameters into the entry copies.
                .phi, .getparam => {},

                .aset => |x| try out.append(mem, .{ .aset = .{
                    .recv = try site.read(x.recv),
                    .key = try site.read(x.key),
                    .value = try site.read(x.value),
                } }),
                .loadi => |x| try out.append(mem, .{ .load_const = .{
                    .dst = site.write(insn),
                    .val = try fixnum(x.val),
                } }),
                .loadfloat => |x| try out.append(mem, .{ .load_const = .{
                    .dst = site.write(insn),
                    .val = try flonum(x.val),
                } }),
                .loadnil => try out.append(mem, .{ .load_const = .{
                    .dst = site.write(insn),
                    .val = .qnil,
                } }),
                .loadcref => try out.append(mem, .{ .load_cref = .{
                    .dst = site.write(insn),
                } }),
                .loadblock => try out.append(mem, .{ .load_block = .{
                    .dst = site.write(insn),
                } }),
                .new_hash => |x| try out.append(mem, .{ .new_hash = .{
                    .dst = site.write(insn),
                    .size = try site.read(x.size),
                } }),
                .new_array => |x| try out.append(mem, .{ .new_array = .{
                    .dst = site.write(insn),
                    .size = try site.read(x.size),
                } }),
                .getexception => try out.append(mem, .{ .get_exception = .{
                    .dst = site.write(insn),
                } }),
                .loadtrue => try out.append(mem, .{ .load_const = .{
                    .dst = site.write(insn),
                    .val = .qtrue,
                } }),
                .loadfalse => try out.append(mem, .{ .load_const = .{
                    .dst = site.write(insn),
                    .val = .qfalse,
                } }),
                .loadstr => |x| try out.append(mem, .{ .new_string = .{
                    .dst = site.write(insn),
                    .val = x.val,
                } }),
                .loadsym => |x| try out.append(mem, .{ .load_symbol = .{
                    .dst = site.write(insn),
                    .name = x.name,
                } }),
                .get_constant => |x| try out.append(mem, .{ .get_constant = .{
                    .dst = site.write(insn),
                    .cref = try site.read(x.cref),
                    .name = x.name,
                } }),
                .set_constant => |x| try out.append(mem, .{ .set_constant = .{
                    .cref = try site.read(x.cref),
                    .name = x.name,
                    .src = try site.read(x.value),
                } }),
                .get_cbase => |x| try out.append(mem, .{ .get_cbase = .{
                    .dst = site.write(insn),
                    .cref = try site.read(x.cref),
                } }),
                .get_global => |x| try out.append(mem, .{ .get_global = .{
                    .dst = site.write(insn),
                    .name = x.name,
                } }),
                .set_global => |x| try out.append(mem, .{ .set_global = .{
                    .src = try site.read(x.value),
                    .name = x.name,
                } }),
                .tst => |x| try out.append(mem, .{ .tst = .{
                    .dst = site.write(insn),
                    .src = try site.read(x.in),
                } }),
                .define_method => |x| try out.append(mem, .{ .define_method = .{
                    .cref = try site.read(x.cref),
                    .name = x.name,
                    .func = x.func,
                    .arity = x.arity,
                } }),
                .definesmethod => |x| try out.append(mem, .{ .definesmethod = .{
                    .recv = try site.read(x.recv),
                    .cref = try site.read(x.cref),
                    .name = x.name,
                    .func = x.func,
                    .arity = x.arity,
                } }),
                .define_class => |x| try emitDefineClass(mem, arena, &out, &site, insn, x),
                .define_module => |x| try emitDefineModule(mem, arena, &out, &site, insn, x),
                .makeblock => |x| try out.append(mem, .{ .make_block = .{
                    .dst = site.write(insn),
                    .self = try site.read(x.self),
                    .cref = try site.read(x.cref),
                    .blk = try site.read(x.block),
                    .arity = x.arity,
                    .func = x.func,
                } }),
                .invokeblock => |x| try emitInvokeBlock(mem, arena, &out, layout, insn, x),
                .invokebuiltin => |x| try emitInvokeBuiltin(mem, arena, &out, layout, insn, x),
                .call => |x| try emitCall(mem, arena, &out, layout, insn, x),

                .get_ep => |x| try out.append(mem, .{ .get_ep = .{
                    .dst = site.write(insn),
                    .depth = x.depth,
                } }),
                .getlocal => |x| try out.append(mem, .{ .getlocal = .{
                    .dst = site.write(insn),
                    .ep = try site.read(x.ep),
                    .offset = x.offset,
                } }),
                .setlocal => |x| try out.append(mem, .{ .setlocal = .{
                    .ep = try site.read(x.ep),
                    .offset = x.offset,
                    .src = try site.read(x.value),
                } }),

                .leave => |x| {
                    // The reload, if there is one, lands before the teardown and
                    // so reads the slot while the frame still owns it.
                    const src = try site.read(x.in);
                    try out.append(mem, .{ .frame_teardown = frame });
                    try out.append(mem, .{ .leave = .{ .src = src } });
                },

                // Terminators: copies for a single-successor edge go here,
                // immediately before the branch. Targets are block names
                // until the fixup below, except where a stub intercepts.
                .jump => |x| {
                    if (tail[b.name]) |copies| try emitParallel(mem, arena, &out, copies);
                    try out.append(mem, .{ .jump = .{
                        .target = stubOrBlock(stubs.items, b.name, x.target.name),
                    } });
                },
                .cond => |x| try out.append(mem, .{ .brif = .{
                    .cond = try site.read(x.condition),
                    .truthy = stubOrBlock(stubs.items, b.name, x.truthy.name),
                    .falsy = stubOrBlock(stubs.items, b.name, x.falsy.name),
                } }),
            }
            try site.flush();
        }

        ends[b.name] = out.items.len;
    }

    // Stubs last, so nothing falls into them.
    for (stubs.items) |stub| {
        positions.items[stub.id] = @intCast(out.items.len);
        try emitParallel(mem, arena, &out, stub.copies);
        try out.append(mem, .{ .jump = .{ .target = @intCast(stub.to) } });
    }

    // Rewrite every target from a block/stub id to an instruction position.
    for (out.items) |*insn| {
        switch (insn.*) {
            .jump => |*x| x.target = positions.items[x.target],
            .brif => |*x| {
                x.truthy = positions.items[x.truthy];
                x.falsy = positions.items[x.falsy];
            },
            else => {},
        }
    }

    // One row per run of consecutive blocks sharing a handler. Blocks are
    // emitted in `func.blocks` order, so a run is contiguous in pc.
    var catches: std.ArrayList(CatchEntry) = .empty;
    for (func.blocks) |b| {
        const pad = b.handler orelse continue;
        const start = positions.items[b.name];
        const end = ends[b.name];
        if (start == end) continue;

        const handler_pc = std.math.cast(u16, positions.items[pad.name]) orelse
            return error.TargetOutOfRange;
        if (catches.items.len > 0) {
            const last = &catches.items[catches.items.len - 1];
            if (last.end_pc == start and last.handler_pc == handler_pc) {
                last.end_pc = std.math.cast(u16, end) orelse return error.TargetOutOfRange;
                continue;
            }
        }
        try catches.append(arena, .{
            .start_pc = std.math.cast(u16, start) orelse return error.TargetOutOfRange,
            .end_pc = std.math.cast(u16, end) orelse return error.TargetOutOfRange,
            .handler_pc = handler_pc,
        });
    }

    const insns = try out.toOwnedSlice(mem);
    errdefer mem.free(insns);
    try verify(insns);
    return .{ .insns = insns, .catches = catches.items };
}

/// A stub id if this edge was split, otherwise the successor's block name.
fn stubOrBlock(stubs: anytype, from: u64, to: u64) Target {
    for (stubs) |stub| {
        if (stub.from == from and stub.to == to) return stub.id;
    }
    return @intCast(to);
}

/// One move of a parallel copy, with endpoints that may be registers or slots.
const Move = struct {
    src: Home,
    dst: Home,

    // Returns true if it's an identity move. Same notion of "same place" that
    // `parcopy` will use, because it is literally the ordering `parcopy` is given.
    fn isIdentity(m: Move) bool {
        return Home.order(m.src, m.dst) == .eq;
    }
};

const HomeCopy = parcopy.RegisterCopy(Home);

fn emitParallel(
    mem: std.mem.Allocator,
    arena: std.mem.Allocator,
    out: *std.ArrayList(LirInsn),
    moves: []const Move,
) !void {
    if (moves.len == 0) return;

    var parallel: std.ArrayList(HomeCopy) = .empty;
    defer parallel.deinit(arena);
    for (moves) |m| {
        try parallel.append(arena, .{ .source = m.src, .destination = m.dst });
    }

    const spare: Home = .{ .reg = parcopy_spare };
    for (try parcopy.sequentializeRegister(Home, arena, parallel.items, spare)) |c| {
        try emitMove(mem, out, c.source, c.destination);
    }
}

/// One already-sequentialized move, as whichever of the four instructions its two
/// endpoints call for.
fn emitMove(mem: std.mem.Allocator, out: *std.ArrayList(LirInsn), src: Home, dst: Home) !void {
    switch (dst) {
        .reg => |d| switch (src) {
            .reg => |s| try out.append(mem, .{ .mov = .{ .dst = d, .src = s } }),
            .slot => |s| try out.append(mem, .{ .load = .{ .dst = d, .slot = s } }),
            .incoming => |back| try out.append(mem, .{ .load_incoming = .{ .dst = d, .back = back } }),
        },
        .slot => |d| switch (src) {
            .reg => |s| try out.append(mem, .{ .store = .{ .slot = d, .src = s } }),
            // Memory to memory has to touch a register on the way, and `reload_a`
            // is free here for the same reason it is free at an instruction: no
            // reload outlives the thing that asked for it, and a parallel copy is
            // never emitted between a reload and its reader.
            .slot => |s| {
                try out.append(mem, .{ .load = .{ .dst = reload_a, .slot = s } });
                try out.append(mem, .{ .store = .{ .slot = d, .src = reload_a } });
            },
            .incoming => |back| {
                try out.append(mem, .{ .load_incoming = .{ .dst = reload_a, .back = back } });
                try out.append(mem, .{ .store = .{ .slot = d, .src = reload_a } });
            },
        },
        // A parallel copy never targets an incoming slot: overflow parameters are
        // read-only sources, never destinations.
        .incoming => unreachable,
    }
}

/// The parallel copy implied by `s`'s phis on the edge from predecessor `pi`, with
/// identity moves dropped. Empty when every move was an identity, which is what
/// keeps a no-op edge from earning a stub.
fn edgeCopies(
    arena: std.mem.Allocator,
    layout: Layout,
    s: *BasicBlock,
    pi: usize,
) ![]Move {
    var parallel: std.ArrayList(Move) = .empty;
    errdefer parallel.deinit(arena);

    var phis = s.phiIter();
    while (phis.next()) |phi| {
        if (phi.alias != null) continue;
        const move: Move = .{
            .src = layout.homeOf(phi.data.phi.params.items[pi]),
            .dst = layout.homeOf(phi),
        };
        if (!move.isIdentity()) try parallel.append(arena, move);
    }
    return parallel.toOwnedSlice(arena);
}

// Ensure getparams are in the prologue
fn verifyParamPrologue(func: *Function) !void {
    for (func.blocks) |b| {
        // Only the entry block has a prologue at all; a `getparam` anywhere else is
        // wrong no matter what precedes it.
        var in_prologue = b.entry;
        var it = b.instructionIter(.{});
        while (it.next()) |insn| {
            if (insn.alias != null) continue;
            switch (insn.data) {
                .getparam => if (!in_prologue) return error.ParamsNotInEntryPrologue,
                // Phis emit no code of their own — they become edge copies placed
                // before this block — so one does not end the run.
                .phi => {},
                else => in_prologue = false,
            }
        }
    }
}

fn entryCopies(arena: std.mem.Allocator, layout: Layout, entry: *BasicBlock) ![]Move {
    var parallel: std.ArrayList(Move) = .empty;
    errdefer parallel.deinit(arena);

    var it = entry.instructionIter(.{});
    while (it.next()) |insn| {
        if (insn.alias != null) continue;
        // Parameters are only meaningful while they are still contiguous with
        // entry, so stop at the first instruction that is not one.
        const x = switch (insn.data) {
            .getparam => |x| x,
            .phi => continue,
            else => break,
        };
        if (x.index >= max_args) continue;
        const move: Move = .{
            .src = .{ .reg = arg(@intCast(x.index)) },
            .dst = layout.homeOf(insn),
        };
        if (!move.isIdentity()) try parallel.append(arena, move);
    }
    return parallel.toOwnedSlice(arena);
}

/// The call sequence: save what spans the call, move the receiver and arguments
/// into the argument registers, call, then get the result out (`emitResultTail`).
fn emitInvokeBuiltin(
    mem: std.mem.Allocator,
    arena: std.mem.Allocator,
    out: *std.ArrayList(LirInsn),
    layout: Layout,
    insn: *Insn,
    ib: @FieldType(ir.Instruction, "invokebuiltin"),
) !void {
    const pos = insn.resolve().id;

    const argc = ib.params.items.len; // no implicit receiver
    if (argc > max_args) return error.TooManyArguments;

    const saved = try survivors(arena, layout.intervals, pos);
    try emitPushRun(mem, out, saved);

    var parallel: std.ArrayList(Move) = .empty;
    defer parallel.deinit(arena);
    for (ib.params.items, 0..) |param, i| {
        try appendMove(arena, &parallel, layout.homeOf(param), .{ .reg = arg(@intCast(i)) });
    }
    try emitParallel(mem, arena, out, parallel.items);

    try out.append(mem, .{ .invoke_builtin = .{
        .index = ib.index,
        .argc = @intCast(argc),
    } });

    try emitResultTail(mem, out, layout, insn, saved);
}

fn emitCall(
    mem: std.mem.Allocator,
    arena: std.mem.Allocator,
    out: *std.ArrayList(LirInsn),
    layout: Layout,
    insn: *Insn,
    call: @FieldType(ir.Instruction, "call"),
) !void {
    const pos = insn.resolve().id;

    const argc = call.params.items.len + 1; // +1 for the receiver

    const saved = try survivors(arena, layout.intervals, pos);
    try emitPushRun(mem, out, saved);

    // Arguments past the register window spill to the stack, pushed after the
    // survivors so they land just below the callee's `fp` (see `load_incoming`).
    // Param `i` takes argument register `arg(i + 1)`, so it overflows once
    // `i + 1 >= max_args`. Pushed in index order, the last one ends up topmost —
    // the `back == 1` slot the callee reads first. Emitted before the argument
    // parcopy so a value still sitting in an argument register is read intact.
    const reg_params = @min(call.params.items.len, max_args - 1);
    for (call.params.items[reg_params..]) |param| {
        switch (layout.homeOf(param)) {
            .reg => |r| try out.append(mem, .{ .push_arg = .{ .src = r } }),
            .slot => |s| {
                try out.append(mem, .{ .load = .{ .dst = reload_a, .slot = s } });
                try out.append(mem, .{ .push_arg = .{ .src = reload_a } });
            },
            .incoming => |back| {
                try out.append(mem, .{ .load_incoming = .{ .dst = reload_a, .back = back } });
                try out.append(mem, .{ .push_arg = .{ .src = reload_a } });
            },
        }
    }

    // Read every operand's home *before* emitting any copy: they are all sources
    // of one parallel copy, so an argument still in an argument register reads as
    // its original home. A spilled one needs no scratch — `emitParallel` loads it
    // straight into the argument register it is wanted in, which is why a call can
    // have more spilled operands than there are reload registers.
    var parallel: std.ArrayList(Move) = .empty;
    defer parallel.deinit(arena);
    try appendMove(arena, &parallel, layout.homeOf(call.recv), .{ .reg = arg(0) });
    for (call.params.items[0..reg_params], 0..) |param, i| {
        try appendMove(arena, &parallel, layout.homeOf(param), .{ .reg = arg(@intCast(i + 1)) });
    }
    // The block rides the same parallel copy into its staging register: its
    // allocated register may be an `arg(..)` the copies above overwrite, and
    // one copy with all the sources read up front is what makes that safe.
    if (call.block) |blk| {
        try appendMove(arena, &parallel, layout.homeOf(blk), .{ .reg = blk_transfer });
    }
    try emitParallel(mem, arena, out, parallel.items);

    try out.append(mem, .{ .call = .{
        .name = call.name,
        .argc = @intCast(argc),
        .has_block = call.block != null,
    } });

    // Caller-cleanup: drop the overflow arguments now that the call has returned
    const overflow = call.params.items.len - reg_params;
    if (overflow > 0) try out.append(mem, .{ .drop_args = .{ .count = @intCast(overflow) } });

    try emitResultTail(mem, out, layout, insn, saved);
}

/// Append a move unless it is a no-op. `parcopy` rejects a copy from a register to
/// itself, and a slot-to-slot no-op would emit a pointless load/store pair.
fn appendMove(arena: std.mem.Allocator, list: *std.ArrayList(Move), src: Home, dst: Home) !void {
    const move: Move = .{ .src = src, .dst = dst };
    if (!move.isIdentity()) try list.append(arena, move);
}

fn emitDefineModule(
    mem: std.mem.Allocator,
    arena: std.mem.Allocator,
    out: *std.ArrayList(LirInsn),
    site: *Site,
    insn: *Insn,
    dc: @FieldType(ir.Instruction, "define_module"),
) !void {
    const pos = insn.resolve().id;

    const cbase = try site.read(dc.cbase);
    const cref = try site.read(dc.cref);

    const saved = try survivors(arena, site.layout.intervals, pos);
    try emitPushRun(mem, out, saved);

    try out.append(mem, .{ .define_module = .{
        .cbase = cbase,
        .cref = cref,
        .name = dc.name,
        .func = dc.func,
    } });

    try emitResultTail(mem, out, site.layout, insn, saved);
}

/// The class body is entered like a callee, so the site is bracketed like a call
/// site: survivors saved before, result rescued from `ret` after.
fn emitDefineClass(
    mem: std.mem.Allocator,
    arena: std.mem.Allocator,
    out: *std.ArrayList(LirInsn),
    site: *Site,
    insn: *Insn,
    dc: @FieldType(ir.Instruction, "define_class"),
) !void {
    const pos = insn.resolve().id;

    // Reloads before the push run, not after: the run saves allocatable registers
    // only, so nothing it pushes can be a scratch, and nothing between the loads
    // and the instruction touches one. All three operands can be spilled at once,
    // which is what fixes the size of `reload_regs`.
    const cbase = try site.read(dc.cbase);
    const cref = try site.read(dc.cref);
    const super = try site.read(dc.superclass);

    const saved = try survivors(arena, site.layout.intervals, pos);
    try emitPushRun(mem, out, saved);

    try out.append(mem, .{ .define_class = .{
        .cbase = cbase,
        .cref = cref,
        .super = super,
        .name = dc.name,
        .func = dc.func,
    } });

    // Not `site.write`: the result arrives in `ret` after the body returns rather
    // than being written by the instruction, so `emitResultTail` owns getting it
    // home and `site.flush` must find nothing pending.
    try emitResultTail(mem, out, site.layout, insn, saved);
}

/// A block invocation is bracketed like a call site: survivors saved, result
/// rescued from `ret`.
fn emitInvokeBlock(
    mem: std.mem.Allocator,
    arena: std.mem.Allocator,
    out: *std.ArrayList(LirInsn),
    layout: Layout,
    insn: *Insn,
    ib: @FieldType(ir.Instruction, "invokeblock"),
) !void {
    const pos = insn.resolve().id;

    const argc = ib.params.items.len + 1; // +1 for the self slot
    if (argc > max_args) return error.TooManyArguments;

    const saved = try survivors(arena, layout.intervals, pos);
    try emitPushRun(mem, out, saved);

    var parallel: std.ArrayList(Move) = .empty;
    defer parallel.deinit(arena);
    for (ib.params.items, 0..) |param, i| {
        try appendMove(arena, &parallel, layout.homeOf(param), .{ .reg = arg(@intCast(i + 1)) });
    }
    try appendMove(arena, &parallel, layout.homeOf(ib.block), .{ .reg = blk_transfer });
    try emitParallel(mem, arena, out, parallel.items);

    try out.append(mem, .{ .invoke_block = .{ .argc = @intCast(argc) } });

    try emitResultTail(mem, out, layout, insn, saved);
}

/// Restore the survivors and move the result out of `ret`.
fn emitResultTail(
    mem: std.mem.Allocator,
    out: *std.ArrayList(LirInsn),
    layout: Layout,
    insn: *Insn,
    saved: []const Reg,
) !void {
    const pos = insn.resolve().id;

    if (!resultLive(layout.intervals, pos)) {
        // Nothing reads the result, so there is nothing to rescue from `ret`
        // before the pops overwrite it.
        try emitPopRun(mem, out, saved);
        return;
    }

    switch (layout.homeOf(insn)) {
        .reg => |dst| {
            if (saved.len == 0) {
                if (dst != ret) try out.append(mem, .{ .mov = .{ .dst = dst, .src = ret } });
                return;
            }
            try out.append(mem, .{ .mov = .{ .dst = ret_scratch, .src = ret } });
            try emitPopRun(mem, out, saved);
            try out.append(mem, .{ .mov = .{ .dst = dst, .src = ret_scratch } });
        },
        // A spilled result needs no `ret_scratch` and no ordering care: the store
        // goes before the pops, and a pop run writes registers only, so nothing it
        // does can disturb a value already in memory.
        .slot => |slot| {
            try out.append(mem, .{ .store = .{ .slot = slot, .src = ret } });
            try emitPopRun(mem, out, saved);
        },
        .incoming => unreachable,
    }
}

fn emitPushRun(mem: std.mem.Allocator, out: *std.ArrayList(LirInsn), regs: []const Reg) !void {
    var i: usize = 0;
    while (i < regs.len) : (i += 2) {
        const a = regs[i];
        // The duplicate, for an odd tail.
        const b = if (i + 1 < regs.len) regs[i + 1] else a;
        try out.append(mem, .{ .push2 = .{ .a = a, .b = b } });
    }
}

fn emitPopRun(mem: std.mem.Allocator, out: *std.ArrayList(LirInsn), regs: []const Reg) !void {
    if (regs.len == 0) return;
    // Start at the last pair. `(len - 1) / 2 * 2` is the index of its first element,
    // which for an odd length is the tail that got duplicated.
    var i: usize = (regs.len - 1) / 2 * 2;
    while (true) {
        const a = regs[i];
        const b = if (i + 1 < regs.len) regs[i + 1] else a;
        // Reversed: `b` was pushed last, so it comes off first.
        try out.append(mem, .{ .pop2 = .{ .a = b, .b = a } });
        if (i == 0) break;
        i -= 2;
    }
}

/// Registers holding values that outlive the instruction at `pos`.
///
/// Strict on both sides, which is the whole content of the test: an interval
/// *defined* at `pos` does not survive it (`covers` is inclusive of `from`, so
/// the `start() < pos` conjunct is what excludes the call's own result), and one
/// whose last read is at `pos` does not either — range ends are exclusive, so
/// `covers` already handles that side.
///
/// Spilled intervals are absent on purpose rather than by oversight: a call
/// cannot disturb memory, so there is nothing to save.
fn survivors(arena: std.mem.Allocator, intervals: []Interval, pos: u64) ![]const Reg {
    var regs: std.ArrayList(Reg) = .empty;
    errdefer regs.deinit(arena);

    for (intervals) |*iv| {
        const reg = iv.assigned orelse continue;
        if (iv.ranges.items.len == 0) continue;
        if (!iv.covers(pos)) continue;
        if (iv.start() >= pos) continue;
        try regs.append(arena, @intCast(reg));
    }
    if (regs.items.len == 0) {
        regs.deinit(arena);
        return &.{};
    }
    // Restores run in reverse, so a deterministic order is what makes `verify`'s
    // list comparison meaningful.
    std.mem.sort(Reg, regs.items, {}, std.sort.asc(Reg));
    return regs.toOwnedSlice(arena);
}

/// Whether anything reads the value defined at `pos`. `Interval.setFrom` gives a
/// definition with no reads exactly the range `[pos, pos+1)`, so a result nobody
/// uses — `puts x` at statement level — is detectable without a new predicate,
/// and the move out of `ret` can be skipped.
fn resultLive(intervals: []Interval, pos: u64) bool {
    const iv = intervals[pos];
    if (iv.ranges.items.len == 0) return false;
    return !iv.endsBefore(pos + 1);
}

fn countSuccessors(b: *BasicBlock) usize {
    var n: usize = 0;
    for (b.successors()) |maybe| {
        if (maybe != null) n += 1;
    }
    return n;
}

fn fixnum(val: u64) !Value {
    const signed: i64 = @bitCast(val);
    return Value.fromIntChecked(signed) orelse error.IntegerTooWideForFixnum;
}

fn flonum(val: f64) !Value {
    return Value.flonumFromDouble(val) orelse error.FloatNotImmediate;
}

/// The two things a flat instruction list can get wrong silently:
///
/// - A branch target out of range. An unresolved label reads as `unresolved`,
///   so a lowering pass that drops a block — or splits an edge and never fixes
///   up the stub's target — fails here rather than in the VM.
/// - Frame instructions disagreeing on `slots`. This is what the redundant
///   count on the teardown is for: an imbalance is a corrupted stack pointer on
///   a real machine, not an error.
/// - A `pop2` that does not undo its `push2`. Same failure as the frame, one level
///   down: pop the wrong register and a live value is silently replaced by another.
/// - A `load` or `store` outside the slots the frame reserved. `base + slot` is not
///   bounds-checked by the VM, so an off-by-one in the env bias reads or writes
///   another frame's memory — silently, and only sometimes.
fn verify(insns: []const LirInsn) !void {
    var slots: ?Slot = null;

    // A shadow stack, so this checks LIFO discipline and not merely that two sets
    // match. Fixed rather than allocated, which is what keeps this function
    // allocator-free: a call site pushes at most `num_regs` registers (only
    // allocatable ones can be survivors) and the runs do not nest, so `total_regs`
    // is already slack. Overflow is an error rather than a wrapped write, because
    // the whole point of the buffer is to notice.
    var stack: [total_regs]Reg = undefined;
    var depth: usize = 0;

    var arg_depth: usize = 0;

    for (insns) |insn| {
        switch (insn) {
            .jump => |x| {
                if (x.target >= insns.len) return error.BadTarget;
            },
            .brif => |x| {
                if (x.truthy >= insns.len or x.falsy >= insns.len) return error.BadTarget;
            },
            // Capturing both prongs in one arm is legal only because `Frame` is
            // a single named type.
            .frame_setup, .frame_teardown => |f| {
                if (slots) |s| {
                    if (s != f.slots) return error.FrameSizeMismatch;
                } else slots = f.slots;
            },
            // The entry block's `frame_setup` is the first instruction emitted, so
            // a slot reference with no frame yet is a lowering that reordered
            // blocks rather than a frame this check cannot see.
            .load => |x| {
                if (x.slot >= (slots orelse return error.SlotBeforeFrame)) return error.SlotOutOfFrame;
            },
            .store => |x| {
                if (x.slot >= (slots orelse return error.SlotBeforeFrame)) return error.SlotOutOfFrame;
            },
            .push2 => |x| {
                if (arg_depth != 0) return error.ArgsSpanSurvivorRun;
                if (depth + 2 > stack.len) return error.PushStackOverflow;
                // `a` first, so `b` ends up on top. Storing them in that order is
                // what makes the check below sensitive to the operand reversal and
                // not just to the set.
                stack[depth] = x.a;
                stack[depth + 1] = x.b;
                depth += 2;
            },
            .pop2 => |x| {
                if (arg_depth != 0) return error.ArgsSpanSurvivorRun;
                if (depth < 2) return error.PopWithoutPush;
                // Reversed: `a` comes off the top, `b` from underneath it.
                if (stack[depth - 1] != x.a or stack[depth - 2] != x.b) {
                    return error.PopDisagreesWithPush;
                }
                depth -= 2;
            },
            .push_arg => arg_depth += 1,
            .drop_args => |x| {
                if (arg_depth < x.count) return error.DropWithoutPush;
                arg_depth -= x.count;
            },
            else => {},
        }
    }
    // A call site emits both runs or neither, and they never span a branch, so
    // anything left on the stack means lowering dropped a pop.
    //
    // This is where a dropped run gets caught when the mismatch check cannot see it:
    // two consecutive call sites saving *identical* register sets, with one site's
    // pops missing, pop the other site's registers without disagreeing. Same
    // detection, coarser location.
    if (depth != 0) return error.PushWithoutPop;
    if (arg_depth != 0) return error.PushWithoutPop;
}

/// Compile `func` and every function nested in it, and write the result as text.
///
/// **This is a test oracle, not a CLI dump.** The command line has `--lir`,
/// which prints the *encoded* form — the thing that will actually be executed — and
/// there is no reason to offer two flags whose output is identical by construction.
/// What survives here is the reference the identity is measured against: this reads
/// straight off the `LirInsn` union, `interpreter.dump` reads off `[]u64`, and
/// `"iseq dump is byte-identical to the lir dump"` says the encoding lost nothing.
/// Delete this and that test has nothing to compare to.
///
/// It also stays the place to print from when the encoder itself is what is suspect,
/// since it is the one text form that does not go through it.
///
/// This lives here rather than in `src/printers/` because it prints *this backend's*
/// instruction set. Zig's privacy is per-file, so a printer anywhere else would pin
/// `LirInsn`, `Frame`, and the four scratch-register constants public for as long as
/// the dump exists.
///
/// Nested functions are included, which the HIR printers do not do — a file whose
/// whole content is `def foo ... end` would otherwise dump a `define_method` and
/// nothing about the method.
pub fn dump(mem: std.mem.Allocator, func: *Function, w: *std.Io.Writer) !void {
    if (compile(mem, func)) |compiled| {
        defer mem.free(compiled.insns);
        try printFunction(mem, func.getName(), compiled.insns, w);
    } else |err| {
        // One function that will not lower should not hide the rest of the file,
        // and *which* one failed is most of what you want to know. The cost is
        // that a genuine OOM also arrives as printed text.
        try w.print("function %{s}() {{\n    <error: {t}>\n}}\n\n", .{ func.getName(), err });
    }

    for (func.children) |child| try dump(mem, child, w);
}

/// One already-lowered function as text, wrapper included.
///
/// Public for `interpreter.zig`, which disassembles the encoded form and has to
/// produce the same bytes. Sharing the formatter is what makes that identity
/// structural rather than something two copies of these format strings happen to
/// agree on until one of them is edited.
pub fn printFunction(
    mem: std.mem.Allocator,
    name: []const u8,
    insns: []const LirInsn,
    w: *std.Io.Writer,
) !void {
    try w.print("function %{s}() {{\n", .{name});
    try printBody(mem, insns, w);
    try w.print("}}\n\n", .{});
}

fn printBody(mem: std.mem.Allocator, insns: []const LirInsn, w: *std.Io.Writer) !void {
    // Which instructions something branches to. In a flat list this is the only
    // thing distinguishing a loop header or a critical-edge stub from an ordinary
    // run of instructions, so it gets a margin column of its own.
    const targeted = try mem.alloc(bool, insns.len);
    defer mem.free(targeted);
    @memset(targeted, false);
    for (insns) |insn| {
        switch (insn) {
            .jump => |x| targeted[x.target] = true,
            .brif => |x| {
                targeted[x.truthy] = true;
                targeted[x.falsy] = true;
            },
            else => {},
        }
    }

    const pos_width = digits(insns.len);
    for (insns, 0..) |insn, i| {
        try w.print("{s}", .{if (targeted[i]) ">" else " "});
        try w.splatByteAll(' ', pos_width - digits(i) + 2);
        try w.print("{d}   ", .{i});
        try printInsn(insn, w);
        try w.print("\n", .{});
    }
}

fn digits(n: usize) usize {
    var d: usize = 1;
    var v = n;
    while (v >= 10) : (v /= 10) d += 1;
    return d;
}

/// Width of the mnemonic column. `frame_setup` and `frame_teardown` overrun it and
/// get a single space instead; every other mnemonic fits, so operands line up.
const mnemonic_width = 9;

fn printInsn(insn: LirInsn, w: *std.Io.Writer) !void {
    try mnemonic(w, switch (insn) {
        .mov => "mov",
        .load => "load",
        .store => "store",
        .load_cref => "getcref",
        .load_block => "getblock",
        .load_const => "const",
        .new_string => "string",
        .load_symbol => "symbol",
        .get_constant => "getconst",
        .set_constant => "setconst",
        .get_cbase => "getcbase",
        .tst => "tst",
        .define_method => "def",
        .definesmethod => "defs",
        .define_class => "defclass",
        .define_module => "defmodule",
        .make_block => "mkblock",
        .invoke_block => "invkblock",
        .call => "call",
        .push2 => "push2",
        .pop2 => "pop2",
        .frame_setup => "frame_setup",
        .frame_teardown => "frame_teardown",
        .jump => "jump",
        .brif => "brif",
        .leave => "leave",
        .get_ep => "get_ep",
        .getlocal => "getlocal",
        .setlocal => "setlocal",
        .get_exception => "getexc",
        .new_hash => "new_hash",
        .new_array => "new_array",
        .aset => "aset",
        .invoke_builtin => "invkbuiltin",
        .get_global => "getglobal",
        .set_global => "setglobal",
        .push_arg => "push_arg",
        .load_incoming => "load_incoming",
        .drop_args => "drop_args",
    });

    switch (insn) {
        .mov => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
        },
        .load => |x| {
            try writeReg(x.dst, w);
            try w.print(", [{d}]", .{x.slot});
        },
        .store => |x| {
            try w.print("[{d}], ", .{x.slot});
            try writeReg(x.src, w);
        },
        .load_cref => |x| try writeReg(x.dst, w),
        .load_block => |x| try writeReg(x.dst, w),
        .load_const => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeValue(x.val, w);
        },
        .new_string => |x| {
            try writeReg(x.dst, w);
            try w.print(", \"{s}\"", .{x.val});
        },
        .load_symbol => |x| {
            try writeReg(x.dst, w);
            try w.print(", :{s}", .{x.name});
        },
        .get_constant => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.cref, w);
            try w.print(", %{s}", .{x.name});
        },
        .set_constant => |x| {
            try writeReg(x.cref, w);
            try w.print(", %{s}, ", .{x.name});
            try writeReg(x.src, w);
        },
        .tst => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
        },
        .define_method => |x| {
            try writeReg(x.cref, w);
            try w.print(", %{s}, arity={d}", .{ x.name, x.arity });
        },
        .definesmethod => |x| {
            try writeReg(x.recv, w);
            try w.print(", ", .{});
            try writeReg(x.cref, w);
            try w.print(", %{s}, arity={d}", .{ x.name, x.arity });
        },
        .define_class => |x| {
            try writeReg(x.cbase, w);
            try w.print(", %{s}, ", .{x.name});
            try writeReg(x.cref, w);
            try w.print(", ", .{});
            try writeReg(x.super, w);
        },
        .define_module => |x| {
            try writeReg(x.cbase, w);
            try w.print(", %{s}, ", .{x.name});
            try writeReg(x.cref, w);
        },
        .get_cbase => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.cref, w);
        },
        .make_block => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.self, w);
            try w.print(", ", .{});
            try writeReg(x.cref, w);
            try w.print(", ", .{});
            try writeReg(x.blk, w);
            try w.print(", arity={d}", .{x.arity});
        },
        // Like `call`: the block is in `blk_transfer`, arguments in `arg(1)..`.
        .invoke_block => |x| try w.print("argc={d}", .{x.argc}),
        // No registers to name: the receiver and arguments are in `arg(0)..` by
        // the time this runs, put there by the `mov`s just above it (and the
        // block, when there is one, in `blk_transfer`).
        .call => |x| {
            try w.print("\"{s}\", argc={d}", .{ x.name, x.argc });
            if (x.has_block) try w.print(", block", .{});
        },
        .invoke_builtin => |x| try w.print("#{d}, argc={d}", .{ x.index, x.argc }),
        // Two arms rather than one: unlike `frame_setup`/`frame_teardown`, which
        // share the named `Frame`, these are distinct anonymous struct types and a
        // shared capture group will not compile.
        .push2 => |x| {
            try writeReg(x.a, w);
            try w.print(", ", .{});
            try writeReg(x.b, w);
        },
        .pop2 => |x| {
            try writeReg(x.a, w);
            try w.print(", ", .{});
            try writeReg(x.b, w);
        },
        .frame_setup, .frame_teardown => |f| {
            try w.print("slots={d}", .{f.slots});
            if (f.preserved.len > 0) {
                try w.print(", preserved=", .{});
                try writeRegList(f.preserved, w);
            }
        },
        .jump => |x| try w.print("@{d}", .{x.target}),
        .brif => |x| {
            try writeReg(x.cond, w);
            try w.print(", @{d}, @{d}", .{ x.truthy, x.falsy });
        },
        .leave => |x| try writeReg(x.src, w),
        .get_ep => |x| {
            try writeReg(x.dst, w);
            try w.print(", depth={d}", .{x.depth});
        },
        .getlocal => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.ep, w);
            try w.print(", [{d}]", .{x.offset});
        },
        .setlocal => |x| {
            try writeReg(x.ep, w);
            try w.print(", [{d}], ", .{x.offset});
            try writeReg(x.src, w);
        },
        .get_exception => |x| try writeReg(x.dst, w),
        .new_hash => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.size, w);
        },
        .new_array => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.size, w);
        },
        .get_global => |x| {
            try writeReg(x.dst, w);
            try w.print(" (\"{s}\")", .{ x.name });
        },
        .set_global => |x| {
            try writeReg(x.src, w);
            try w.print(" (\"{s}\")", .{ x.name });
        },
        .aset => |x| {
            try writeReg(x.recv, w);
            try w.print(", ", .{});
            try writeReg(x.key, w);
            try w.print(", ", .{});
            try writeReg(x.value, w);
        },
        .push_arg => |x| try writeReg(x.src, w),
        .load_incoming => |x| {
            try writeReg(x.dst, w);
            try w.print(", fp-{d}", .{x.back});
        },
        .drop_args => |x| try w.print("{d}", .{x.count}),
    }
}

fn mnemonic(w: *std.Io.Writer, name: []const u8) !void {
    try w.print("{s}", .{name});
    try w.splatByteAll(' ', if (name.len >= mnemonic_width) 1 else mnemonic_width - name.len);
}

/// The scratch registers by name, everything else as `rN`. This is most of what
/// makes a dump readable: a sequentialized swap says nothing as `mov 10, r1` and
/// says everything as `mov parcopy_spare, r1`.
///
/// Each name is spelled exactly like the constant it stands for, even though two of
/// them are long enough to be worth shortening. A register you cannot grep for is a
/// register you have to go and identify by arithmetic on `num_regs`, which is the
/// whole thing this function exists to spare you.
fn writeReg(reg: Reg, w: *std.Io.Writer) !void {
    return switch (reg) {
        reload_a => w.print("reload_a", .{}),
        reload_b => w.print("reload_b", .{}),
        reload_c => w.print("reload_c", .{}),
        parcopy_spare => w.print("parcopy_spare", .{}),
        ret_scratch => w.print("ret_scratch", .{}),
        blk_transfer => w.print("blk_transfer", .{}),
        else => w.print("r{d}", .{reg}),
    };
}

fn writeRegList(regs: []const Reg, w: *std.Io.Writer) !void {
    try w.print("{{", .{});
    for (regs, 0..) |reg, i| {
        if (i > 0) try w.print(", ", .{});
        try writeReg(reg, w);
    }
    try w.print("}}", .{});
}

fn writeValue(val: Value, w: *std.Io.Writer) !void {
    if (val.isFixnum()) return w.print("{d}", .{val.toInt()});
    return switch (val) {
        .qnil => w.print("nil", .{}),
        .qtrue => w.print("true", .{}),
        .qfalse => w.print("false", .{}),
        // `Value` is a non-exhaustive `enum(u64)`, so heap objects and anything
        // added later land here rather than failing to compile.
        else => w.print("0x{x}", .{val.raw()}),
    };
}

test "verify accepts resolved targets and a balanced frame" {
    const insns = [_]LirInsn{
        .{ .frame_setup = .{ .slots = 2, .preserved = &.{} } },
        .{ .brif = .{ .cond = 0, .truthy = 2, .falsy = 3 } },
        .{ .jump = .{ .target = 3 } },
        .{ .frame_teardown = .{ .slots = 2, .preserved = &.{} } },
        .{ .leave = .{ .src = 0 } },
    };
    try verify(&insns);
}

test "verify rejects a target lowering never resolved" {
    const insns = [_]LirInsn{
        .{ .jump = .{ .target = unresolved } },
        .{ .leave = .{ .src = 0 } },
    };
    try std.testing.expectError(error.BadTarget, verify(&insns));
}

test "verify rejects a teardown that disagrees with its setup" {
    const insns = [_]LirInsn{
        .{ .frame_setup = .{ .slots = 3, .preserved = &.{} } },
        .{ .frame_teardown = .{ .slots = 2, .preserved = &.{} } },
        .{ .leave = .{ .src = 0 } },
    };
    try std.testing.expectError(error.FrameSizeMismatch, verify(&insns));
}

test "compile lowers to a flat LIR with resolved targets" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    const outer_cfg = try function_mod.compileScope(allocator, globals,
        \\ def foo x
        \\   if x
        \\     1
        \\   else
        \\     2
        \\   end
        \\ end
    );
    defer outer_cfg.deinit();
    const cfg = outer_cfg.children[0];

    const insns = (try compile(allocator, cfg)).insns;
    defer allocator.free(insns);

    // `resolveSSA` runs `verify` itself, so reaching here already means every
    // target is in range. What's left to pin is that the frame is bracketed and
    // that no phi survived into the output.
    try std.testing.expect(insns.len > 0);
    try std.testing.expectEqual(LirInsn.frame_setup, @as(std.meta.Tag(LirInsn), insns[0]));

    var teardowns: usize = 0;
    var leaves: usize = 0;
    for (insns) |insn| {
        switch (insn) {
            .frame_teardown => teardowns += 1,
            .leave => leaves += 1,
            else => {},
        }
    }
    try std.testing.expectEqual(leaves, teardowns);
    try std.testing.expect(leaves > 0);
}

test "compile sequentializes a phi swap through parcopy_spare" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    // Swapping two loop variables is the smallest thing that makes the header's
    // phi copies a genuine permutation rather than a set of identities. The
    // assignments themselves lower to nothing — they are pure SSA renaming — so
    // every instruction in the body block below comes from deconstruction.
    const cfg = try function_mod.compileScope(allocator, globals,
        \\ a = 1
        \\ b = 2
        \\ while a > 0
        \\   t = a
        \\   a = b
        \\   b = t
        \\ end
        \\ puts b
    );
    defer cfg.deinit();

    const insns = (try compile(allocator, cfg)).insns;
    defer allocator.free(insns);

    var movs: usize = 0;
    var spare_uses: usize = 0;
    for (insns) |insn| {
        switch (insn) {
            .mov => |x| {
                movs += 1;
                // A two-register cycle cannot be sequentialized without a third
                // register, and it has to be one the allocator never handed out
                // or it would clobber a live value. Pinning the exact register
                // is the point: it is what makes the constant load-bearing
                // rather than something inferred per function.
                if (x.dst == parcopy_spare or x.src == parcopy_spare) spare_uses += 1;
            },
            else => {},
        }
    }
    // Two three-mov swaps, and only they touch the spare. Both edges into the
    // header are permutations, not just the back edge: the allocator gives
    // `a`/`b` one pair of registers and the header's phis the same pair crossed
    // over, so entry has to swap on the way in too. Correct-but-poor —
    // coalescing a phi with its arguments would erase all six, and nothing does
    // that yet.
    try std.testing.expectEqual(4, spare_uses);

    // The rest: two for the `a > 0` argument parcopy, two for getting its result
    // out of `ret` around the restore. `puts b` contributes none — its receiver
    // and argument already sit in the argument registers, so both copies are
    // identities. Counted to catch drift, since the number is only meaningful
    // alongside that accounting.
    try std.testing.expectEqual(10, movs);
}

test "compile splits a critical edge into a stub" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    // The swap above, plus a `next` *after* it, so the branch's taken edge runs
    // from a two-successor block to a two-predecessor header while carrying real
    // copies. There is nowhere to put them: before the `brif` they would also run
    // on the fall-through path, and the header's other predecessor needs
    // different copies. Only a stub works.
    const cfg = try function_mod.compileScope(allocator, globals,
        \\ a = 1
        \\ b = 2
        \\ while a > 0
        \\   t = a
        \\   a = b
        \\   b = t
        \\   next if a == 5
        \\   puts a
        \\ end
        \\ puts b
    );
    defer cfg.deinit();

    const insns = (try compile(allocator, cfg)).insns;
    defer allocator.free(insns);

    // Find the `brif` and follow its taken edge. It must land on copies rather
    // than directly on the header, and the block it lands in must end in a jump
    // — that is what a stub is.
    var brif_target: ?Target = null;
    for (insns) |insn| {
        if (insn == .brif) brif_target = insn.brif.truthy;
    }
    const stub = brif_target orelse return error.NoBrif;
    try std.testing.expect(insns[stub] == .mov);

    var i = stub;
    while (insns[i] == .mov) i += 1;
    try std.testing.expect(insns[i] == .jump);

    // Stubs are emitted after every real block, so control can never fall into
    // one. If this ever regresses, the block preceding the stub would run its
    // copies a second time.
    try std.testing.expect(stub > 0);
    try std.testing.expectEqual(insns.len, i + 1);
}

test "verify rejects a pop2 that disagrees with its push2" {
    const insns = [_]LirInsn{
        .{ .push2 = .{ .a = 0, .b = 1 } },
        .{ .call = .{ .name = "puts", .argc = 2 } },
        .{ .pop2 = .{ .a = 1, .b = 2 } },
        .{ .leave = .{ .src = 0 } },
    };
    try std.testing.expectError(error.PopDisagreesWithPush, verify(&insns));
}

test "verify rejects a pop2 that has the right registers in the wrong order" {
    // The same two registers, unswapped — which is exactly the mistake the operand
    // reversal invites, and the one a set comparison could not see.
    const insns = [_]LirInsn{
        .{ .push2 = .{ .a = 0, .b = 1 } },
        .{ .call = .{ .name = "puts", .argc = 2 } },
        .{ .pop2 = .{ .a = 0, .b = 1 } },
        .{ .leave = .{ .src = 0 } },
    };
    try std.testing.expectError(error.PopDisagreesWithPush, verify(&insns));
}

test "verify rejects a push2 nothing pops" {
    const insns = [_]LirInsn{
        .{ .push2 = .{ .a = 0, .b = 1 } },
        .{ .call = .{ .name = "puts", .argc = 2 } },
        .{ .leave = .{ .src = 0 } },
    };
    try std.testing.expectError(error.PushWithoutPop, verify(&insns));
}

test "verify rejects a pop2 with nothing pushed" {
    const insns = [_]LirInsn{
        .{ .call = .{ .name = "puts", .argc = 2 } },
        .{ .pop2 = .{ .a = 1, .b = 0 } },
        .{ .leave = .{ .src = 0 } },
    };
    try std.testing.expectError(error.PopWithoutPush, verify(&insns));
}

test "verify rejects an overflow arg push nothing drops" {
    const insns = [_]LirInsn{
        .{ .push_arg = .{ .src = 3 } },
        .{ .call = .{ .name = "wide", .argc = 9 } },
        .{ .leave = .{ .src = 0 } },
    };
    try std.testing.expectError(error.PushWithoutPop, verify(&insns));
}

test "verify rejects dropping more overflow args than were pushed" {
    const insns = [_]LirInsn{
        .{ .push_arg = .{ .src = 3 } },
        .{ .call = .{ .name = "wide", .argc = 9 } },
        .{ .drop_args = .{ .count = 2 } },
        .{ .leave = .{ .src = 0 } },
    };
    try std.testing.expectError(error.DropWithoutPush, verify(&insns));
}

test "verify rejects popping survivors while overflow args are still up" {
    const insns = [_]LirInsn{
        .{ .push2 = .{ .a = 0, .b = 1 } },
        .{ .push_arg = .{ .src = 2 } },
        .{ .call = .{ .name = "wide", .argc = 9 } },
        // Missing `drop_args` before the survivor pop.
        .{ .pop2 = .{ .a = 1, .b = 0 } },
        .{ .leave = .{ .src = 0 } },
    };
    try std.testing.expectError(error.ArgsSpanSurvivorRun, verify(&insns));
}

/// Position of the first instruction with the given tag, for tests that need to
/// anchor on a call rather than on an absolute index.
fn indexOf(insns: []const LirInsn, tag: std.meta.Tag(LirInsn)) !usize {
    for (insns, 0..) |insn, i| {
        if (@as(std.meta.Tag(LirInsn), insn) == tag) return i;
    }
    return error.TagNotFound;
}

fn dstOfConst(insns: []const LirInsn, val: Value) !Reg {
    for (insns) |insn| {
        switch (insn) {
            .load_const => |x| if (x.val == val) return x.dst,
            else => {},
        }
    }
    return error.ConstNotFound;
}

/// The registers a push run saves, in push order, with a duplicated odd tail
/// collapsed back to one — the survivor set, which is now spread across a run of
/// `push2`s rather than carried on a single instruction.
///
/// Collapsing is unambiguous because survivors are distinct: `a == b` can only be
/// the pad. A test that wants to see the pad itself should read the instructions.
fn pushRunRegs(mem: std.mem.Allocator, insns: []const LirInsn, start: usize) ![]Reg {
    var regs: std.ArrayList(Reg) = .empty;
    errdefer regs.deinit(mem);

    var i = start;
    while (i < insns.len and insns[i] == .push2) : (i += 1) {
        const x = insns[i].push2;
        try regs.append(mem, x.a);
        if (x.b != x.a) try regs.append(mem, x.b);
    }
    return regs.toOwnedSlice(mem);
}

test "compile saves exactly the registers a call site would destroy" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    // `x` is defined before the first call and read after it, so it spans the
    // call; the literal `2` is defined before the call and consumed *by* it, so
    // it does not. One fixture, both directions.
    const cfg = try function_mod.compileScope(allocator, globals,
        \\ x = 1
        \\ puts 2
        \\ puts x
    );
    defer cfg.deinit();

    const insns = (try compile(allocator, cfg)).insns;
    defer allocator.free(insns);

    const save = try pushRunRegs(allocator, insns, try indexOf(insns, .push2));
    defer allocator.free(save);

    // Nailed to the exact set rather than to `contains`, because the failures
    // worth catching here are both over-approximations. Register 0 is `self`,
    // live to the last call; register 1 is `x`. The literal `2`'s register is
    // absent because ranges end exclusively, so it does not `cover` the call it
    // dies at — and the call's own result register is absent because of the
    // `start() < pos` conjunct, without which every call would save the register
    // it is about to write.
    try std.testing.expectEqualSlices(Reg, &.{ 0, 1 }, save);

    try std.testing.expectEqual(save[1], try dstOfConst(insns, try fixnum(1)));
    try std.testing.expect(std.mem.indexOfScalar(Reg, save, try dstOfConst(insns, try fixnum(2))) == null);

    // The second call saves nothing: `x` and `self` are both dead after it, so
    // there is exactly one push *run* in the whole function. Runs rather than
    // instructions, because the count that means "one call site saved something"
    // is the number of runs — how many `push2`s a run takes is a function of the
    // survivor count.
    var runs: usize = 0;
    for (insns, 0..) |insn, i| {
        if (insn == .push2 and (i == 0 or insns[i - 1] != .push2)) runs += 1;
    }
    try std.testing.expectEqual(1, runs);
}

test "compile mirrors a push run with reversed pairs and reversed operands" {
    const allocator = std.testing.allocator;

    // Against the emission helpers directly, and asserting the whole sequence
    // rather than a property of it. There are two independent reversals here — the
    // chunk order and each chunk's operands — so getting one right while getting
    // the other wrong is the likely mistake, and only an exact sequence tells those
    // two failures apart.
    const cases = [_]struct {
        regs: []const Reg,
        push: []const LirInsn,
        pop: []const LirInsn,
    }{
        .{
            .regs = &.{ 0, 1, 3, 4 },
            .push = &.{
                .{ .push2 = .{ .a = 0, .b = 1 } },
                .{ .push2 = .{ .a = 3, .b = 4 } },
            },
            .pop = &.{
                .{ .pop2 = .{ .a = 4, .b = 3 } },
                .{ .pop2 = .{ .a = 1, .b = 0 } },
            },
        },
        // Odd, which is where the off-by-one lives. The tail duplicates its
        // register, and because both its operands are the same the operand reversal
        // leaves it looking untouched — the chunk reversal still has to move it.
        .{
            .regs = &.{ 0, 1, 2 },
            .push = &.{
                .{ .push2 = .{ .a = 0, .b = 1 } },
                .{ .push2 = .{ .a = 2, .b = 2 } },
            },
            .pop = &.{
                .{ .pop2 = .{ .a = 2, .b = 2 } },
                .{ .pop2 = .{ .a = 1, .b = 0 } },
            },
        },
        // A single survivor is still a pair. There is no lone push in the
        // instruction set, which is the property that keeps the stack depth even.
        .{
            .regs = &.{5},
            .push = &.{.{ .push2 = .{ .a = 5, .b = 5 } }},
            .pop = &.{.{ .pop2 = .{ .a = 5, .b = 5 } }},
        },
    };

    for (cases) |c| {
        var out: std.ArrayList(LirInsn) = .empty;
        defer out.deinit(allocator);

        try emitPushRun(allocator, &out, c.regs);
        try std.testing.expectEqualSlices(LirInsn, c.push, out.items);

        const pop_start = out.items.len;
        try emitPopRun(allocator, &out, c.regs);
        try std.testing.expectEqualSlices(LirInsn, c.pop, out.items[pop_start..]);

        // Then the same sequence through `verify`, which knows nothing about what
        // the pairs were supposed to be and only checks LIFO. Two checks that can
        // fail independently: the slices above could be wrong in the same way I
        // wrote them, but the shadow stack would still see an unbalanced run.
        try out.append(allocator, .{ .leave = .{ .src = 0 } });
        try verify(out.items);
    }
}

test "survivors excludes a spilled value, which a call cannot disturb" {
    const allocator = std.testing.allocator;

    // Hand-built rather than compiled from Ruby: a spilled value that is live
    // across a call is necessarily an operand of something, and `regOf` rejects
    // spilled operands outright, so the lowering cannot reach this predicate with
    // a real spill yet. Testing `survivors` directly is what is available.
    var intervals = [_]Interval{
        .{ .instruction_id = 0, .ranges = .empty },
        .{ .instruction_id = 1, .ranges = .empty },
        .{ .instruction_id = 2, .ranges = .empty },
    };
    defer {
        for (&intervals) |*iv| iv.deinit(allocator);
    }

    // Held a register and was then evicted, which is the shape `setSpillSlot`
    // leaves behind: `assigned` cleared for the interval's whole life.
    try intervals[0].addRange(allocator, 0, 20);
    intervals[0].assigned = 3;
    intervals[0].setSpillSlot(0);

    try intervals[1].addRange(allocator, 0, 20);
    intervals[1].assigned = 4;

    // Dies exactly at the call.
    try intervals[2].addRange(allocator, 0, 10);
    intervals[2].assigned = 5;

    const saved = try survivors(allocator, &intervals, 10);
    defer allocator.free(saved);
    try std.testing.expectEqualSlices(Reg, &.{4}, saved);
}

test "compile leaves a parameter in the register it arrived in" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    // `a` and `b` are unused, so DCE removes their `getparam`s and the surviving one
    // is the entry block's first definition — which without a hint the allocator puts
    // in register 0, because that is the register with the widest free window at
    // entry. The incoming value is nowhere near register 0: indices count the
    // receiver, so `c` arrives in `arg(3)`.
    const outer_cfg = try function_mod.compileScope(allocator, globals,
        \\ def foo a, b, c
        \\   c
        \\ end
    );
    defer outer_cfg.deinit();
    const cfg = outer_cfg.children[0];

    const insns = (try compile(allocator, cfg)).insns;
    defer allocator.free(insns);

    // Three instructions, not four: `hintCallingConvention` asked for `arg(3)`, it was
    // free, and the entry copy this used to need collapsed to an identity.
    try std.testing.expectEqualSlices(LirInsn, &.{
        .{ .frame_setup = .{ .slots = 0, .preserved = &.{} } },
        .{ .frame_teardown = .{ .slots = 0, .preserved = &.{} } },
        .{ .leave = .{ .src = arg(3) } },
    }, insns);
}

test "entryCopies moves a parameter that did not get its argument register" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    const outer_cfg = try function_mod.compileScope(allocator, globals,
        \\ def foo a, b, c
        \\   c
        \\ end
    );
    defer outer_cfg.deinit();
    const cfg = outer_cfg.children[0];

    // `compile`'s pipeline with `hintCallingConvention` left out, which is the only
    // reason the copy below does not appear in a real build.
    //
    // The two halves are not interchangeable: the hint is the optimization and
    // `entryCopies` is the correctness backstop, and a hint is advisory by
    // construction — `tryAllocateFreeReg` drops it the moment the register is taken.
    // At entry nothing is ever active, so today every parameter gets its hint and
    // every entry copy is an identity; that leaves this the only thing exercising the
    // half that has to keep working when that stops being true.
    var info = try cfg.analyze(allocator);
    defer info.deinit();
    const intervals = try cfg.buildIntervals(allocator, &info);
    defer {
        for (intervals) |*iv| iv.deinit(allocator);
        allocator.free(intervals);
    }
    const spills = try regalloc.linearScan(allocator, intervals, num_regs);
    // This fixture fits comfortably in registers, so nothing spills.
    try std.testing.expectEqual(0, spills);

    // One copy, from `arg(3)` and not from `arg(0)`: a lowering that read the argument
    // registers in definition order rather than by index would move `self` here.
    const layout: Layout = .{ .intervals = intervals, .env_base = cfg.env_size, .argc = cfg.arity.argc() };
    const copies = try entryCopies(cfg.arena.allocator(), layout, cfg.head);
    try std.testing.expectEqualSlices(Move, &.{
        .{ .src = .{ .reg = arg(3) }, .dst = .{ .reg = 0 } },
    }, copies);
}

test "compile sequentializes an argument cycle through parcopy_spare" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    // Parameters keep the registers they arrive in, so `a` is in `arg(1)`, `b` in
    // `arg(2)` and `c` in `arg(3)`. Reversing the two arguments then crosses them:
    // the call wants `b` in `arg(1)` and `a` in `arg(2)`, a two-cycle in argument
    // position rather than on a block edge. (Passing them in order would only shift
    // each one down a register, which sequentializes into a chain and needs no spare.)
    const outer_cfg = try function_mod.compileScope(allocator, globals,
        \\ def foo a, b, c
        \\   c.bar b, a
        \\ end
    );
    defer outer_cfg.deinit();
    const cfg = outer_cfg.children[0];

    const insns = (try compile(allocator, cfg)).insns;
    defer allocator.free(insns);

    const c = try indexOf(insns, .call);
    try std.testing.expectEqualSlices(LirInsn, &.{
        // Not part of the cycle — `arg(0)` is nobody's source, so it is free to go
        // first and the swap below is what is left.
        .{ .mov = .{ .dst = arg(0), .src = arg(3) } },
        .{ .mov = .{ .dst = parcopy_spare, .src = arg(1) } },
        .{ .mov = .{ .dst = arg(1), .src = arg(2) } },
        .{ .mov = .{ .dst = arg(2), .src = parcopy_spare } },
    }, insns[c - 4 .. c]);

    // This is the coupling `ret_scratch` exists to avoid: the argument parcopy
    // does use the spare, so a result move that shared it would be relying on
    // the copies being finished by the time the call returns.
    try std.testing.expect(parcopy_spare != ret_scratch);
}

test "compile handles two arguments reading one register" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    // Two copies with the same source, which phi deconstruction never produces — a
    // block edge assigns each phi once. `b` is unused, so `c` stays in `arg(3)` and
    // is wanted in both `arg(1)` and `arg(2)`; `a` stays in `arg(1)` and is wanted
    // in `arg(0)`. Passing `c` twice rather than `a` twice is what keeps both reads
    // real: an argument passed in the slot it already occupies copies to itself, and
    // `sequentialize` drops that.
    const outer_cfg = try function_mod.compileScope(allocator, globals,
        \\ def foo a, b, c
        \\   a.bar c, c
        \\ end
    );
    defer outer_cfg.deinit();
    const cfg = outer_cfg.children[0];

    const insns = (try compile(allocator, cfg)).insns;
    defer allocator.free(insns);

    const c = try indexOf(insns, .call);
    try std.testing.expectEqual(3, insns[c].call.argc);

    // No spare needed: `arg(2)` is not a source of anything, so writing it first
    // frees nothing but costs nothing, and `arg(0) <- arg(1)` then clears `arg(1)`
    // to receive the second copy of `c`. Both readers of `arg(3)` still get `c`.
    try std.testing.expectEqualSlices(LirInsn, &.{
        .{ .mov = .{ .dst = arg(2), .src = arg(3) } },
        .{ .mov = .{ .dst = arg(0), .src = arg(1) } },
        .{ .mov = .{ .dst = arg(1), .src = arg(3) } },
    }, insns[c - 3 .. c]);
}

test "compile gets a call result out of ret before restoring over it" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    // A call with both survivors and a live result, which is what makes the
    // ordering matter: `x` spans the call, and `ret` is `arg(0)` is register 0,
    // so a survivor can be sitting in the very register the result comes back in.
    // Restoring first would overwrite the result with the saved value.
    const cfg = try function_mod.compileScope(allocator, globals,
        \\ x = 1
        \\ y = x.foo
        \\ puts x
        \\ puts y
    );
    defer cfg.deinit();

    const insns = (try compile(allocator, cfg)).insns;
    defer allocator.free(insns);

    // The first `pop2` of the run — the whole run has to come after the result
    // move, so its first instruction is the boundary to anchor on.
    const r = try indexOf(insns, .pop2);
    try std.testing.expect(insns[r - 1] == .mov);
    try std.testing.expectEqual(ret, insns[r - 1].mov.src);
    try std.testing.expectEqual(ret_scratch, insns[r - 1].mov.dst);

    // Past the end of the run, whatever its length, is where the result lands.
    var end = r;
    while (insns[end] == .pop2) end += 1;
    try std.testing.expect(insns[end] == .mov);
    try std.testing.expectEqual(ret_scratch, insns[end].mov.src);

    // And a register being restored really does collide with `ret`, so the
    // hazard is live in this fixture rather than hypothetical. Scanned across the
    // whole run: `ret` is the *first* survivor, so it comes off in the run's last
    // pop, not its first.
    const restored = try pushRunRegs(allocator, insns, try indexOf(insns, .push2));
    defer allocator.free(restored);
    try std.testing.expect(std.mem.indexOfScalar(Reg, restored, ret) != null);
}

test "dump renders scratch registers, register sets, and branch targets" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    // The swap fixture again, because it is the one that exercises all three
    // things at once: a sequentialized permutation (scratch register), a call
    // with survivors (register set), and a loop (a branch target that is not the
    // next instruction).
    const cfg = try function_mod.compileScope(allocator, globals,
        \\ a = 1
        \\ b = 2
        \\ while a > 0
        \\   t = a
        \\   a = b
        \\   b = t
        \\ end
        \\ puts b
    );
    defer cfg.deinit();

    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try dump(allocator, cfg, &w);
    const text = w.buffered();

    // Substrings rather than the whole dump: the allocator's choices have already
    // changed once, and a golden file would turn the next such change into a
    // failure here instead of where it belongs.

    // The scratch registers print by name. Without this they come out as `r10`,
    // which reads as an ordinary allocatable register and hides the one fact the
    // reader needs — that the spare is outside the allocatable register file.
    try std.testing.expect(std.mem.indexOf(u8, text, "mov      parcopy_spare, r1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "mov      ret_scratch, r0") != null);

    // Three survivors, so a pair and a duplicated tail. Both lines, because the
    // pad is the one operand form a reader is likely to mistake for a typo.
    try std.testing.expect(std.mem.indexOf(u8, text, "push2    r0, r1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "push2    r2, r2") != null);

    // The `>` margin marker lands on the instruction a branch actually targets.
    // Derived from the LIR rather than hardcoded, so the assertion survives a
    // different block layout — the marker is what makes a loop header findable in
    // a flat list, so it is worth checking against the real target.
    const insns = (try compile(allocator, cfg)).insns;
    defer allocator.free(insns);
    const target = insns[try indexOf(insns, .brif)].brif.truthy;

    var expected: [32]u8 = undefined;
    var ew = std.Io.Writer.fixed(&expected);
    try ew.print(">", .{});
    try ew.splatByteAll(' ', digits(insns.len) - digits(target) + 2);
    try ew.print("{d}   ", .{target});
    try std.testing.expect(std.mem.indexOf(u8, text, ew.buffered()) != null);
}

/// The slot each `store` writes and each `load` reads, in emission order, tagged
/// with which it was. Enough for the ordering questions the spill tests ask and
/// nothing more.
const SlotUse = struct { slot: Slot, kind: enum { load, store }, at: usize };

fn slotUses(mem: std.mem.Allocator, insns: []const LirInsn) ![]SlotUse {
    var uses: std.ArrayList(SlotUse) = .empty;
    errdefer uses.deinit(mem);
    for (insns, 0..) |insn, i| {
        switch (insn) {
            .load => |x| try uses.append(mem, .{ .slot = x.slot, .kind = .load, .at = i }),
            .store => |x| try uses.append(mem, .{ .slot = x.slot, .kind = .store, .at = i }),
            else => {},
        }
    }
    return uses.toOwnedSlice(mem);
}

test "a spilled value is stored where it is defined and reloaded where it is read" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    // Straight-line and phi-free, which is what makes "one store per slot" a
    // meaningful assertion: with no interval splitting an SSA value is defined
    // once, so a second store to the same slot is either a def-store emitted twice
    // or two intervals handed the same slot.
    const cfg = try function_mod.compileScope(allocator, globals,
        \\ a = 1
        \\ b = 2
        \\ c = a + b
        \\ puts a
        \\ puts b
        \\ puts c
    );
    defer cfg.deinit();

    const insns = (try compileWithRegs(allocator, cfg, 2)).insns;
    defer allocator.free(insns);

    const uses = try slotUses(allocator, insns);
    defer allocator.free(uses);

    // The fixture has to actually spill, or everything below passes vacuously.
    try std.testing.expect(uses.len > 0);

    var stores: usize = 0;
    for (uses) |u| {
        if (u.kind != .store) continue;
        stores += 1;
        for (uses) |other| {
            if (other.slot != u.slot or other.at == u.at) continue;
            // A second store to this slot.
            try std.testing.expect(other.kind == .load);
            // And every read of it comes after the write. The reverse is a value
            // read out of a slot nothing has filled yet, which reads back as
            // `qundef` and fails somewhere else entirely.
            try std.testing.expect(other.at > u.at);
        }
    }
    try std.testing.expect(stores > 0);

    // Every load is of a slot something stored: a load with no store is the same
    // bug seen from the other end, and the loop above cannot see it.
    for (uses) |u| {
        if (u.kind != .load) continue;
        var found = false;
        for (uses) |other| {
            if (other.kind == .store and other.slot == u.slot) found = true;
        }
        try std.testing.expect(found);
    }
}

test "a spilled call result reaches its slot before the restores overwrite ret" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    // `d` is defined by a call, spans two later calls, and at two registers it
    // spills — so its call site has both a live survivor set and a result that has
    // to go to memory. `ret` is `arg(0)` is register 0, so the pops are restoring
    // over the very register the result came back in.
    const cfg = try function_mod.compileScope(allocator, globals,
        \\ a = 1
        \\ b = 2
        \\ c = a + b
        \\ d = c + a
        \\ e = d + b
        \\ puts a
        \\ puts b
        \\ puts c
        \\ puts d
        \\ e + c
    );
    defer cfg.deinit();

    const insns = (try compileWithRegs(allocator, cfg, 2)).insns;
    defer allocator.free(insns);

    // A result store is a `store` from `ret` immediately after a `call`. Anchored
    // on the pattern rather than an index, so a different allocation does not turn
    // this into a failure about instruction numbering.
    var checked: usize = 0;
    for (insns, 0..) |insn, i| {
        if (insn != .call or i + 1 == insns.len) continue;
        const next = insns[i + 1];
        if (next != .store or next.store.src != ret) continue;
        checked += 1;
        // No `mov` out of `ret` first: a memory destination needs no rescue into
        // `ret_scratch`, because a pop run writes registers only.
        try std.testing.expect(insns[i + 1] == .store);
    }
    try std.testing.expect(checked > 0);

    // And at least one of those sites really is followed by a restore, which is
    // the ordering the test is named for. Without it the store could be after the
    // pops and nothing above would notice.
    var with_pops: usize = 0;
    for (insns, 0..) |insn, i| {
        if (insn != .call or i + 2 >= insns.len) continue;
        if (insns[i + 1] != .store or insns[i + 1].store.src != ret) continue;
        if (insns[i + 2] == .pop2) with_pops += 1;
    }
    try std.testing.expectEqual(1, with_pops);
}

test "spill slots start above the env area" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    // A literal block, which is what gives the frame an env area at all: the
    // compiler stores every local into it around the call so the block body can
    // reach them. Two locals, so `env_size` is 2 and a spill landing on slot 0 or 1
    // would silently corrupt one of them rather than fail.
    const cfg = try function_mod.compileScope(allocator, globals,
        \\ def twice
        \\   yield
        \\   yield
        \\ end
        \\ sum = 0
        \\ acc = 5
        \\ twice { sum = sum + 1 }
        \\ sum + acc
    );
    defer cfg.deinit();

    try std.testing.expect(cfg.env_size > 0);

    const insns = (try compileWithRegs(allocator, cfg, 2)).insns;
    defer allocator.free(insns);

    const uses = try slotUses(allocator, insns);
    defer allocator.free(uses);
    try std.testing.expect(uses.len > 0);

    var top: Slot = 0;
    for (uses) |u| {
        // The bias `Layout.env_base` applies. Off by one and this is the local the
        // block reads through `ep`.
        try std.testing.expect(u.slot >= cfg.env_size);
        top = @max(top, u.slot + 1);
    }

    // The frame is exactly the env area plus the spills, with nothing over-reserved
    // and — more to the point — nothing under-reserved. `verify` already rejects a
    // slot past the frame, so this pins the other direction.
    try std.testing.expectEqual(top, insns[0].frame_setup.slots);

    // The env area is still addressed the other way, through `get_ep` and an
    // offset, and those offsets are *not* biased: they index the env from its own
    // base. One layout, two addressings, and the bias belongs to exactly one.
    for (insns) |insn| {
        switch (insn) {
            .getlocal => |x| try std.testing.expect(x.offset < cfg.env_size),
            .setlocal => |x| try std.testing.expect(x.offset < cfg.env_size),
            else => {},
        }
    }
}

test "a spilled call argument is reloaded straight into its argument register" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    const cfg = try function_mod.compileScope(allocator, globals,
        \\ def seven a, b, c, d, e, f, g
        \\   a + b + c + d + e + f + g
        \\ end
        \\ s = 1
        \\ t = 2
        \\ u = 3
        \\ v = 4
        \\ w = 5
        \\ x = 6
        \\ y = 7
        \\ seven s, t, u, v, w, x, y
    );
    defer cfg.deinit();

    const insns = (try compileWithRegs(allocator, cfg, 1)).insns;
    defer allocator.free(insns);

    var call_at: ?usize = null;
    for (insns, 0..) |insn, i| {
        if (insn == .call and insn.call.argc == max_args) call_at = i;
    }
    const c = call_at orelse return error.NoWideCall;

    // Walk back over the run that stages the operands. Every one of them arrives in
    // the argument register it is wanted in, whether it came from a register (`mov`)
    // or from a slot (`load`) — no scratch in between. That is what keeps a call
    // site's operand count independent of `reload_regs.len`: this call has more spilled
    // operands (all but one of `max_args`) than there are reload registers.
    var staged: usize = 0;
    var loads: usize = 0;
    var i = c;
    while (i > 0) {
        i -= 1;
        const dst = switch (insns[i]) {
            .load => |x| blk: {
                loads += 1;
                break :blk x.dst;
            },
            .mov => |x| x.dst,
            else => break,
        };
        staged += 1;
        try std.testing.expect(dst < max_args);
    }
    try std.testing.expectEqual(max_args, staged);
    try std.testing.expectEqual(@as(usize, max_args - 1), loads);
}

test "Site hands out one scratch per distinct spilled operand and runs out loudly" {
    const allocator = std.testing.allocator;

    // Hand-built, because the widest instruction prizm emits reads three registers
    // and getting a Ruby fixture to spill all three at once is a matter of luck
    // with the allocator. The claim under test is about `Site`, so `Site` is what
    // it tests: three distinct spilled operands get three distinct scratches, a
    // repeat of one of them reuses its load, and a fourth is an error rather than
    // a silently clobbered reload.
    var intervals: [5]Interval = undefined;
    for (&intervals, 0..) |*iv, i| iv.* = Interval.empty(i);
    defer for (&intervals) |*iv| iv.deinit(allocator);

    var insns: [5]Insn = undefined;
    for (&insns, 0..) |*insn, i| {
        insn.* = .{ .node = .{}, .id = i, .data = .{ .loadnil = .{} } };
        try intervals[i].addRange(allocator, i, i + 1);
        intervals[i].setSpillSlot(i);
    }
    // One of them is in a register, so `read` is seen returning it untouched.
    intervals[4].spill_slot = null;
    intervals[4].assigned = 5;

    var out: std.ArrayList(LirInsn) = .empty;
    defer out.deinit(allocator);

    var site: Site = .{
        .mem = allocator,
        .out = &out,
        .layout = .{ .intervals = &intervals, .env_base = 10, .argc = 0 },
    };

    try std.testing.expectEqual(reload_a, try site.read(&insns[0]));
    try std.testing.expectEqual(reload_b, try site.read(&insns[1]));
    try std.testing.expectEqual(reload_c, try site.read(&insns[2]));
    // `acc * acc`: one load, two reads, and no scratch burned on the second.
    try std.testing.expectEqual(reload_b, try site.read(&insns[1]));
    // Already in a register, so nothing is emitted and nothing is consumed.
    try std.testing.expectEqual(5, try site.read(&insns[4]));
    try std.testing.expectError(error.OutOfReloadRegisters, site.read(&insns[3]));

    // Three loads, each from its interval's slot biased past the env area.
    try std.testing.expectEqualSlices(LirInsn, &.{
        .{ .load = .{ .dst = reload_a, .slot = 10 } },
        .{ .load = .{ .dst = reload_b, .slot = 11 } },
        .{ .load = .{ .dst = reload_c, .slot = 12 } },
    }, out.items);
}

test "a parallel copy that swaps a register with a slot goes through the spare" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    // Two locals trading places around a back edge. At three registers one of the
    // two phis is spilled and the other is not, so the back edge's parallel copy is
    // `slot <- reg` and `reg <- slot` over the *same* slot: a swap with one end in
    // memory.
    //
    // This is the case that makes a mixed parallel copy one permutation rather than
    // two orderable halves. Store-then-load with no spare reads back what it just
    // wrote and leaves both locals holding the same value, which is a wrong answer
    // and not a crash.
    const cfg = try function_mod.compileScope(allocator, globals,
        \\ x = 1
        \\ y = 2
        \\ n = 5
        \\ while n > 0
        \\   t = x
        \\   x = y
        \\   y = t
        \\   n = n - 1
        \\ end
        \\ x * 10 + y
    );
    defer cfg.deinit();

    const insns = (try compileWithRegs(allocator, cfg, 3)).insns;
    defer allocator.free(insns);

    // The swap, wherever the allocator put it: a slot whose old value is read out
    // before its new value lands, with `parcopy_spare` holding one of the two ends.
    // Which end depends on where the sequentializer chose to cut the cycle, and both
    // cuts are correct, so the test accepts either.
    var found = false;
    for (insns, 0..) |insn, i| {
        const store = switch (insn) {
            .store => |x| x,
            else => continue,
        };
        for (insns[0..i]) |earlier| {
            const load = switch (earlier) {
                .load => |x| x,
                else => continue,
            };
            if (load.slot != store.slot) continue;
            if (load.dst == parcopy_spare or store.src == parcopy_spare) found = true;
        }
    }
    try std.testing.expect(found);
}

/// `a = 1; if a; b = 2; else; b = 3; end; puts a; puts b` — four blocks: entry,
/// the two arms, and a join that reads `a`. The stage-3 tests below hang a
/// handler on the arms and look at what changes.
fn branchingScope(mem: std.mem.Allocator, globals: *Globals) !*Function {
    return function_mod.compileScope(mem, globals,
        \\ a = 1
        \\ if a
        \\   b = 2
        \\ else
        \\   b = 3
        \\ end
        \\ puts a
        \\ puts b
    );
}

test "a protected block gets a catch row, and neighbours sharing a handler share the row" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    {
        const cfg = try branchingScope(allocator, globals);
        defer cfg.deinit();
        // The other arm stands in for a landing pad: a block this one does not
        // reach normally, so the handler edge is the only way in. Nothing in the
        // frontend builds that yet, so the edge is hung on by hand.
        cfg.blocks[1].handler = cfg.blocks[2];

        const compiled = try compileWithRegs(allocator, cfg, num_regs);
        defer allocator.free(compiled.insns);

        try std.testing.expectEqual(@as(usize, 1), compiled.catches.len);
        const row = compiled.catches[0];
        try std.testing.expect(row.start_pc < row.end_pc);
        // The row covers the arm and stops at its terminator, exclusive end.
        try std.testing.expect(compiled.insns[row.end_pc - 1] == .jump);
        try std.testing.expect(compiled.insns[row.end_pc] != .jump);
        // And the second arm, which has no handler, is outside it.
        try std.testing.expect(row.end_pc <= row.handler_pc);
    }

    {
        const cfg = try branchingScope(allocator, globals);
        defer cfg.deinit();
        cfg.blocks[1].handler = cfg.blocks[3];
        cfg.blocks[2].handler = cfg.blocks[3];

        const compiled = try compileWithRegs(allocator, cfg, num_regs);
        defer allocator.free(compiled.insns);

        // Two blocks, one row: they are adjacent in pc and go to the same pad.
        try std.testing.expectEqual(@as(usize, 1), compiled.catches.len);
        try std.testing.expectEqual(compiled.catches[0].end_pc, compiled.catches[0].handler_pc);
    }
}

test "a value a landing pad reads is spilled even with registers to spare" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    {
        // Same program with no handler, to show the fixture has no reason of its
        // own to touch memory.
        const cfg = try branchingScope(allocator, globals);
        defer cfg.deinit();

        const compiled = try compileWithRegs(allocator, cfg, num_regs);
        defer allocator.free(compiled.insns);

        const uses = try slotUses(allocator, compiled.insns);
        defer allocator.free(uses);
        try std.testing.expectEqual(@as(usize, 0), uses.len);
    }

    const cfg = try branchingScope(allocator, globals);
    defer cfg.deinit();
    cfg.blocks[1].handler = cfg.blocks[2];

    const compiled = try compileWithRegs(allocator, cfg, num_regs);
    defer allocator.free(compiled.insns);

    const uses = try slotUses(allocator, compiled.insns);
    defer allocator.free(uses);

    // `a` is live into the pad, so it is in a slot: stored where it is defined and
    // reloaded in the pad, which is the only way an unwind can find it.
    const handler_pc = compiled.catches[0].handler_pc;
    var stored_before: usize = 0;
    var loaded_in_pad: usize = 0;
    for (uses) |u| {
        if (u.kind == .store and u.at < handler_pc) stored_before += 1;
        if (u.kind == .load and u.at >= handler_pc) loaded_in_pad += 1;
    }
    try std.testing.expect(stored_before > 0);
    try std.testing.expect(loaded_in_pad > 0);
}
