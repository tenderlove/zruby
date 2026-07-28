const std = @import("std");
pub const Value = @import("../../value.zig").Value;
const function_mod = @import("../../function.zig");
const Function = function_mod.Function;
const Interval = function_mod.Interval;
const BasicBlock = @import("../../basic_block.zig").BasicBlock;
const ir = @import("../../ir.zig");
const Insn = ir.InstructionListNode;
const parcopy = @import("../../parcopy.zig");
const regalloc = @import("../../regalloc.zig");
const Globals = @import("../../globals.zig").Globals;

pub const Reg = u16;

const RegCopy = parcopy.RegisterCopy(Reg);

pub const Slot = u16;

pub const num_regs: Reg = 8;
pub const reload_a: Reg = num_regs;
pub const reload_b: Reg = num_regs + 1;
pub const parcopy_spare: Reg = num_regs + 2;
/// The argument parcopy is finished by the time this is needed, so it could
/// share `parcopy_spare` — but only for that reason, so it gets its own.
pub const ret_scratch: Reg = num_regs + 3;

/// Arguments arrive in the bottom of the allocatable file and the result comes
/// back in `arg(0)`, as on arm64. Being *inside* the allocatable set is what
/// makes a copy an identity whenever the allocator already put the value where
/// the convention wants it — and it is why `getparam` cannot exist: an
/// instruction that reads "argument N" has no way to say that registers
/// `0..argc-1` are spoken for before the first definition.
pub const max_args: u8 = 4; // including the receiver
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
    mov:   struct { dst: Reg, src: Reg },
    load:  struct { dst: Reg, slot: Slot },
    store: struct { slot: Slot, src: Reg },

    load_const:    struct { dst: Reg, val: Value },
    new_string:    struct { dst: Reg, val: []const u8 },
    tst:           struct { dst: Reg, src: Reg },
    define_method: struct { name: []const u8, func: *Function },

    /// Receiver in `arg(0)`, arguments in `arg(1)`..`arg(argc-1)`, result in
    /// `ret` — all moved into place by `mov`s the lowering emits, so nothing
    /// here names a register. `argc` counts the receiver.
    call: struct { name: []const u8, argc: u8 },

    /// Registers holding values that span the following call. Nothing preserves
    /// anything across a call in this VM (docs/register-model.md §2, option 4),
    /// so each call site saves exactly what it needs — and `save.regs` is
    /// therefore also the set of GC roots at that safepoint.
    save:    struct { regs: []const Reg },
    restore: struct { regs: []const Reg },

    frame_setup:    Frame,
    frame_teardown: Frame,

    jump:  struct { target: Target },
    brif:  struct { cond: Reg, truthy: Target, falsy: Target },
    /// Emit `frame_teardown` immediately before each of these rather than
    /// folding it in: one function can return from several places, and an
    /// explicit teardown per return is what makes a missing one visible.
    leave: struct { src: Reg },
};

/// Allocate registers for `func` and lower it to a flat LIR.
///
/// Allocation happens here rather than in the caller because the two numbers it
/// needs — how many registers there are and which one `parcopy` may scribble on
/// — are both facts about this backend's register file. A JIT backend answers
/// them differently and so runs its own `linearScan`; `regalloc.zig` is what the
/// two share, not the answers.
pub fn compile(mem: std.mem.Allocator, func: *Function) ![]LirInsn {
    var info = try func.analyze(mem);
    defer info.deinit();

    const intervals = try func.buildIntervals(mem, &info);
    defer {
        for (intervals) |*iv| iv.deinit(mem);
        mem.free(intervals);
    }

    try regalloc.linearScan(mem, intervals, num_regs);
    return resolveSSA(mem, func, intervals);
}

fn resolveSSA(mem: std.mem.Allocator, func: *Function, intervals: []Interval) ![]LirInsn {
    // The lowering writes `reload_a`/`reload_b`/`parcopy_spare`/`ret_scratch`
    // without asking whether anything is in them, which is only safe because
    // nothing allocated lives at or past `num_regs`. `compile` is the sole caller
    // and passes that same constant to `linearScan`, so this cannot fail without an
    // edit to this file — but the thing it prevents is a value quietly overwritten
    // on some block edge, and `parcopy`'s own spare check does not reliably catch
    // that (docs/register-model.md §3), so it is worth stating.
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

    const frame: Frame = .{
        .slots = slotCount(intervals),
        // Which registers a prologue preserves depends on the calling
        // convention, which docs/register-model.md §2 has not settled.
        .preserved = &.{},
    };

    // Placement is decided before emitting anything, because the critical
    // case has to redirect a terminator that gets emitted mid-walk.
    const tail = try mem.alloc(?[]RegCopy, func.blocks.len);
    defer mem.free(tail);
    @memset(tail, null);
    // Unreachable as things stand: a successor with one predecessor has
    // one-argument phis, which are trivial, and trivial phis are already
    // forwarded to `alias` and skipped below — so the edge has no copies to
    // place. Kept because the case reappears the moment something else
    // introduces a phi that removal doesn't reach, and silently mishandling
    // it would be worse than carrying three lines.
    const head = try mem.alloc(?[]RegCopy, func.blocks.len);
    defer mem.free(head);
    @memset(head, null);

    const Stub = struct { from: u64, to: u64, id: Target, copies: []RegCopy };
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
            const copies = try edgeCopies(arena, intervals, s, pi);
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

    for (func.blocks) |b| {
        positions.items[b.name] = @intCast(out.items.len);

        if (b.entry) {
            try out.append(mem, .{ .frame_setup = frame });
            // Directly after the setup and before anything else: the arguments
            // are sitting in `arg(0)..` and the first definition to be assigned
            // one of those registers destroys one. `Frame.preserved` is empty so
            // the setup itself cannot disturb them.
            try emitCopies(mem, &out, try entryCopies(arena, intervals, b));
        }
        if (head[b.name]) |copies| try emitCopies(mem, &out, copies);

        var it = b.instructionIter(.{});
        while (it.next()) |insn| {
            if (insn.alias != null) continue;
            switch (insn.data) {
                // Both are deconstructed into parallel copies rather than
                // instructions: phis into the edge copies placed above,
                // parameters into the entry copies.
                .phi, .getparam => {},

                .loadi => |x| try out.append(mem, .{ .load_const = .{
                    .dst = regOf(intervals, insn),
                    .val = try fixnum(x.val),
                } }),
                .loadnil => try out.append(mem, .{ .load_const = .{
                    .dst = regOf(intervals, insn),
                    .val = .qnil,
                } }),
                .loadtrue => try out.append(mem, .{ .load_const = .{
                    .dst = regOf(intervals, insn),
                    .val = .qtrue,
                } }),
                .loadfalse => try out.append(mem, .{ .load_const = .{
                    .dst = regOf(intervals, insn),
                    .val = .qfalse,
                } }),
                .loadstr => |x| try out.append(mem, .{ .new_string = .{
                    .dst = regOf(intervals, insn),
                    .val = x.val,
                } }),
                .tst => |x| try out.append(mem, .{ .tst = .{
                    .dst = regOf(intervals, insn),
                    .src = regOf(intervals, x.in),
                } }),
                .define_method => |x| try out.append(mem, .{ .define_method = .{
                    .name = x.name,
                    .func = x.func,
                } }),
                .call => |x| try emitCall(mem, arena, &out, intervals, insn, x),

                .leave => |x| {
                    const src = regOf(intervals, x.in);
                    try out.append(mem, .{ .frame_teardown = frame });
                    try out.append(mem, .{ .leave = .{ .src = src } });
                },

                // Terminators: copies for a single-successor edge go here,
                // immediately before the branch. Targets are block names
                // until the fixup below, except where a stub intercepts.
                .jump => |x| {
                    if (tail[b.name]) |copies| try emitCopies(mem, &out, copies);
                    try out.append(mem, .{ .jump = .{
                        .target = stubOrBlock(stubs.items, b.name, x.target.name),
                    } });
                },
                .cond => |x| try out.append(mem, .{ .brif = .{
                    .cond = regOf(intervals, x.condition),
                    .truthy = stubOrBlock(stubs.items, b.name, x.truthy.name),
                    .falsy = stubOrBlock(stubs.items, b.name, x.falsy.name),
                } }),
            }
        }
    }

    // Stubs last, so nothing falls into them.
    for (stubs.items) |stub| {
        positions.items[stub.id] = @intCast(out.items.len);
        try emitCopies(mem, &out, stub.copies);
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

    const insns = try out.toOwnedSlice(mem);
    errdefer mem.free(insns);
    try verify(insns);
    return insns;
}

/// A stub id if this edge was split, otherwise the successor's block name.
fn stubOrBlock(stubs: anytype, from: u64, to: u64) Target {
    for (stubs) |stub| {
        if (stub.from == from and stub.to == to) return stub.id;
    }
    return @intCast(to);
}

fn emitCopies(mem: std.mem.Allocator, out: *std.ArrayList(LirInsn), copies: []const RegCopy) !void {
    for (copies) |c| {
        try out.append(mem, .{ .mov = .{ .dst = c.destination, .src = c.source } });
    }
}

/// The parallel copy implied by `s`'s phis on the edge from predecessor
/// `pi`, with identity copies dropped and the rest sequentialized so they
/// can run one at a time. Empty when every copy was an identity, which is
/// what keeps a no-op edge from earning a stub.
fn edgeCopies(
    arena: std.mem.Allocator,
    intervals: []Interval,
    s: *BasicBlock,
    pi: usize,
) ![]RegCopy {
    var parallel: std.ArrayList(RegCopy) = .empty;
    defer parallel.deinit(arena);

    var phis = s.phiIter();
    while (phis.next()) |phi| {
        if (phi.alias != null) continue;
        const dst = regOf(intervals, phi);
        const src = regOf(intervals, phi.data.phi.params.items[pi]);
        try parallel.append(arena, .{ .source = src, .destination = dst });
    }
    return sequentialize(arena, parallel.items);
}

/// The mirror of a call site's argument copies, on the callee's side: move each
/// parameter out of the argument register it arrived in and into the register the
/// allocator gave it.
///
/// This has to be a parallel copy rather than a `getparam` per parameter. DCE
/// removes unused parameters, so the surviving ones are not `arg(0), arg(1), ...`
/// in order — `def foo a, b, c; c; end` leaves only index 3 (indices count the
/// receiver), which the allocator is free to place in register 0, on top of the
/// incoming receiver. A sequence of reads would take the wrong value; a
/// permutation cannot.
fn entryCopies(arena: std.mem.Allocator, intervals: []Interval, entry: *BasicBlock) ![]RegCopy {
    var parallel: std.ArrayList(RegCopy) = .empty;
    defer parallel.deinit(arena);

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
        if (x.index >= max_args) return error.TooManyArguments;
        try parallel.append(arena, .{
            .source = arg(@intCast(x.index)),
            .destination = regOf(intervals, insn),
        });
    }
    return sequentialize(arena, parallel.items);
}

fn sequentialize(arena: std.mem.Allocator, parallel: []const RegCopy) ![]RegCopy {
    var real: std.ArrayList(RegCopy) = .empty;
    defer real.deinit(arena);

    // Remove identity copies
    for (parallel) |copy| {
        if (copy.source != copy.destination) try real.append(arena, copy);
    }
    if (real.items.len == 0) return &.{};

    return parcopy.sequentializeRegister(Reg, arena, real.items, parcopy_spare);
}

/// The register holding `insn`'s value. A plain lookup: `resolveSSA`'s precondition
/// has already established that every assignment is a `Reg` below `num_regs`.
fn regOf(intervals: []Interval, insn: *Insn) Reg {
    const iv = intervals[insn.resolve().id];
    // Reloading a spilled operand needs a scratch register outside the
    // allocatable set (docs/register-model.md §3), and nothing emits those yet.
    return @intCast(iv.assigned.?);
}

/// The call sequence: save what spans the call, move the receiver and arguments
/// into the argument registers, call, then get the result out.
///
/// The restore is what forces the shape of the tail. It can clobber `ret` — `ret`
/// is `arg(0)` is register 0, so a survivor may well live there — which is why
/// the result goes to `ret_scratch` first and only reaches its allocated register
/// once the restores are done.
fn emitCall(
    mem: std.mem.Allocator,
    arena: std.mem.Allocator,
    out: *std.ArrayList(LirInsn),
    intervals: []Interval,
    insn: *Insn,
    call: @FieldType(ir.Instruction, "call"),
) !void {
    const pos = insn.resolve().id;

    const argc = call.params.items.len + 1; // +1 for the receiver
    if (argc > max_args) return error.TooManyArguments;

    const saved = try survivors(arena, intervals, pos);
    if (saved.len > 0) try out.append(mem, .{ .save = .{ .regs = saved } });

    // Read every operand register *before* emitting any copy: they are all
    // sources of one parallel copy, so an argument still in an argument register
    // reads as its original home.
    var parallel: std.ArrayList(RegCopy) = .empty;
    defer parallel.deinit(arena);
    try parallel.append(arena, .{
        .source = regOf(intervals, call.recv),
        .destination = arg(0),
    });
    for (call.params.items, 0..) |param, i| {
        try parallel.append(arena, .{
            .source = regOf(intervals, param),
            .destination = arg(@intCast(i + 1)),
        });
    }
    try emitCopies(mem, out, try sequentialize(arena, parallel.items));

    try out.append(mem, .{ .call = .{ .name = call.name, .argc = @intCast(argc) } });

    if (!resultLive(intervals, pos)) {
        // Nothing reads the result, so there is nothing to rescue from `ret`
        // before the restores overwrite it.
        if (saved.len > 0) try out.append(mem, .{ .restore = .{ .regs = saved } });
        return;
    }

    const dst = regOf(intervals, insn);
    if (saved.len == 0) {
        if (dst != ret) try out.append(mem, .{ .mov = .{ .dst = dst, .src = ret } });
        return;
    }
    try out.append(mem, .{ .mov = .{ .dst = ret_scratch, .src = ret } });
    try out.append(mem, .{ .restore = .{ .regs = saved } });
    try out.append(mem, .{ .mov = .{ .dst = dst, .src = ret_scratch } });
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

fn slotCount(intervals: []Interval) Slot {
    var slots: u64 = 0;
    for (intervals) |iv| {
        if (iv.spill_slot) |slot| slots = @max(slots, slot + 1);
    }
    return @intCast(slots);
}

fn countSuccessors(b: *BasicBlock) usize {
    var n: usize = 0;
    for (b.successors()) |maybe| {
        if (maybe != null) n += 1;
    }
    return n;
}

fn fixnum(val: u64) !Value {
    const signed = std.math.cast(i64, val) orelse return error.IntegerTooWideForFixnum;
    return Value.fromIntChecked(signed) orelse error.IntegerTooWideForFixnum;
}

/// The two things a flat instruction list can get wrong silently:
///
/// - A branch target out of range. An unresolved label reads as `unresolved`,
///   so a lowering pass that drops a block — or splits an edge and never fixes
///   up the stub's target — fails here rather than in the VM.
/// - Frame instructions disagreeing on `slots`. This is what the redundant
///   count on the teardown is for: an imbalance is a corrupted stack pointer on
///   a real machine, not an error.
/// - A `restore` that does not undo its `save`. Same failure as the frame, one
///   level down: pop the wrong count and every later stack reference is off.
fn verify(insns: []const LirInsn) !void {
    var slots: ?Slot = null;
    var pending_save: ?[]const Reg = null;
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
            .save => |x| {
                if (pending_save != null) return error.NestedSave;
                pending_save = x.regs;
            },
            .restore => |x| {
                const saved = pending_save orelse return error.RestoreWithoutSave;
                if (!std.mem.eql(Reg, saved, x.regs)) return error.SaveRestoreMismatch;
                pending_save = null;
            },
            else => {},
        }
    }
    // A call site emits both or neither, and they never span a branch, so an
    // unmatched save at the end means lowering dropped the restore.
    if (pending_save != null) return error.SaveWithoutRestore;
}

/// Compile `func` and every function nested in it, and write the result as text.
///
/// This lives here rather than in `src/printers/` because it prints *this backend's*
/// instruction set. Zig's privacy is per-file, so a printer anywhere else would pin
/// `LirInsn`, `Frame`, and the four scratch-register constants public for as long as
/// the dump exists. Here they can go private, and when `compile` starts returning
/// bytecode this becomes a bytecode disassembler in place.
///
/// Nested functions are included, which the HIR printers do not do — a file whose
/// whole content is `def foo ... end` would otherwise dump a `define_method` and
/// nothing about the method.
pub fn dump(mem: std.mem.Allocator, func: *Function, w: *std.Io.Writer) !void {
    try w.print("function %{s}() {{\n", .{func.getName()});

    if (compile(mem, func)) |insns| {
        defer mem.free(insns);
        try printBody(mem, insns, w);
    } else |err| {
        // One function that will not lower should not hide the rest of the file,
        // and *which* one failed is most of what you want to know. The cost is
        // that a genuine OOM also arrives as printed text.
        try w.print("    <error: {t}>\n", .{err});
    }

    try w.print("}}\n\n", .{});

    for (func.children) |child| try dump(mem, child, w);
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
        .load_const => "const",
        .new_string => "string",
        .tst => "tst",
        .define_method => "def",
        .call => "call",
        .save => "save",
        .restore => "restore",
        .frame_setup => "frame_setup",
        .frame_teardown => "frame_teardown",
        .jump => "jump",
        .brif => "brif",
        .leave => "leave",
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
        .load_const => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeValue(x.val, w);
        },
        .new_string => |x| {
            try writeReg(x.dst, w);
            try w.print(", \"{s}\"", .{x.val});
        },
        .tst => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
        },
        .define_method => |x| try w.print("%{s}", .{x.name}),
        // No registers to name: the receiver and arguments are in `arg(0)..` by
        // the time this runs, put there by the `mov`s just above it.
        .call => |x| try w.print("\"{s}\", argc={d}", .{ x.name, x.argc }),
        // Two arms rather than one: unlike `frame_setup`/`frame_teardown`, which
        // share the named `Frame`, these are distinct anonymous struct types and a
        // shared capture group will not compile.
        .save => |x| try writeRegList(x.regs, w),
        .restore => |x| try writeRegList(x.regs, w),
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
    }
}

fn mnemonic(w: *std.Io.Writer, name: []const u8) !void {
    try w.print("{s}", .{name});
    try w.splatByteAll(' ', if (name.len >= mnemonic_width) 1 else mnemonic_width - name.len);
}

/// The scratch registers by name, everything else as `rN`. This is most of what
/// makes a dump readable: a sequentialized swap says nothing as `mov 10, r1` and
/// says everything as `mov spare, r1`.
fn writeReg(reg: Reg, w: *std.Io.Writer) !void {
    return switch (reg) {
        reload_a => w.print("reload_a", .{}),
        reload_b => w.print("reload_b", .{}),
        parcopy_spare => w.print("spare", .{}),
        ret_scratch => w.print("ret_tmp", .{}),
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

    const insns = try compile(allocator, cfg);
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

    const insns = try compile(allocator, cfg);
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

    const insns = try compile(allocator, cfg);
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

test "verify rejects a restore that disagrees with its save" {
    const insns = [_]LirInsn{
        .{ .save = .{ .regs = &.{ 0, 1 } } },
        .{ .call = .{ .name = "puts", .argc = 2 } },
        .{ .restore = .{ .regs = &.{ 0, 2 } } },
        .{ .leave = .{ .src = 0 } },
    };
    try std.testing.expectError(error.SaveRestoreMismatch, verify(&insns));
}

test "verify rejects a save nothing restores" {
    const insns = [_]LirInsn{
        .{ .save = .{ .regs = &.{0} } },
        .{ .call = .{ .name = "puts", .argc = 2 } },
        .{ .leave = .{ .src = 0 } },
    };
    try std.testing.expectError(error.SaveWithoutRestore, verify(&insns));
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

    const insns = try compile(allocator, cfg);
    defer allocator.free(insns);

    const save = insns[try indexOf(insns, .save)].save.regs;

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
    // there is exactly one save in the whole function.
    var saves: usize = 0;
    for (insns) |insn| if (insn == .save) {
        saves += 1;
    };
    try std.testing.expectEqual(1, saves);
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

test "compile copies each parameter from its own argument register" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    // `a` and `b` are unused, so DCE removes their `getparam`s and the surviving
    // one is the entry block's first definition — which the allocator therefore
    // assigns register 0. The incoming value is nowhere near register 0: indices
    // count the receiver, so `c` arrives in `arg(3)`. A lowering that read
    // `arg(0)` here, or read arguments in definition order, would return `self`.
    const outer_cfg = try function_mod.compileScope(allocator, globals,
        \\ def foo a, b, c
        \\   c
        \\ end
    );
    defer outer_cfg.deinit();
    const cfg = outer_cfg.children[0];

    const insns = try compile(allocator, cfg);
    defer allocator.free(insns);

    try std.testing.expectEqual(4, insns.len);
    try std.testing.expect(insns[1] == .mov);
    try std.testing.expectEqual(arg(3), insns[1].mov.src);
    try std.testing.expectEqual(insns[3].leave.src, insns[1].mov.dst);

    // Also the placement rule: the copy reads an argument register, so nothing
    // that might write one may precede it.
    try std.testing.expect(insns[0] == .frame_setup);
}

test "compile sequentializes an argument cycle through parcopy_spare" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    // The receiver and the argument arrive in each other's argument registers.
    // `a` is defined first so it gets register 0 and `b` gets register 1, then
    // the call wants `b` in `arg(0)` and `a` in `arg(1)` — a two-cycle, in
    // argument position rather than on a block edge.
    const outer_cfg = try function_mod.compileScope(allocator, globals,
        \\ def foo a, b
        \\   b.bar a
        \\ end
    );
    defer outer_cfg.deinit();
    const cfg = outer_cfg.children[0];

    const insns = try compile(allocator, cfg);
    defer allocator.free(insns);

    const c = try indexOf(insns, .call);
    try std.testing.expectEqualSlices(LirInsn, &.{
        .{ .mov = .{ .dst = parcopy_spare, .src = arg(0) } },
        .{ .mov = .{ .dst = arg(0), .src = arg(1) } },
        .{ .mov = .{ .dst = arg(1), .src = parcopy_spare } },
    }, insns[c - 3 .. c]);

    // This is the coupling `ret_scratch` exists to avoid: the argument parcopy
    // does use the spare, so a result move that shared it would be relying on
    // the copies being finished by the time the call returns.
    try std.testing.expect(parcopy_spare != ret_scratch);
}

test "compile handles two arguments reading one register" {
    const allocator = std.testing.allocator;

    const globals = try Globals.init(allocator);
    defer globals.deinit(allocator);

    // Two copies with the same source, which phi deconstruction never produces —
    // a block edge assigns each phi once. `a` is in register 0 and wanted in
    // `arg(1)` and `arg(2)`; `b` is in register 1 and wanted in `arg(0)`.
    const outer_cfg = try function_mod.compileScope(allocator, globals,
        \\ def foo a, b
        \\   b.bar a, a
        \\ end
    );
    defer outer_cfg.deinit();
    const cfg = outer_cfg.children[0];

    const insns = try compile(allocator, cfg);
    defer allocator.free(insns);

    const c = try indexOf(insns, .call);
    try std.testing.expectEqual(3, insns[c].call.argc);

    // No spare needed: `arg(2)` is not a source of anything, so writing it first
    // frees `a`'s register and turns the rest into a chain. Both readers of
    // register 0 still get `a` — the second reads it via `arg(2)`.
    try std.testing.expectEqualSlices(LirInsn, &.{
        .{ .mov = .{ .dst = arg(2), .src = arg(0) } },
        .{ .mov = .{ .dst = arg(0), .src = arg(1) } },
        .{ .mov = .{ .dst = arg(1), .src = arg(2) } },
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

    const insns = try compile(allocator, cfg);
    defer allocator.free(insns);

    const r = try indexOf(insns, .restore);
    try std.testing.expect(insns[r - 1] == .mov);
    try std.testing.expectEqual(ret, insns[r - 1].mov.src);
    try std.testing.expectEqual(ret_scratch, insns[r - 1].mov.dst);

    try std.testing.expect(insns[r + 1] == .mov);
    try std.testing.expectEqual(ret_scratch, insns[r + 1].mov.src);

    // And the register being restored really does collide with `ret`, so the
    // hazard is live in this fixture rather than hypothetical.
    try std.testing.expect(std.mem.indexOfScalar(Reg, insns[r].restore.regs, ret) != null);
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
    // reader needs — that the spare is outside the file (docs/register-model.md §3).
    try std.testing.expect(std.mem.indexOf(u8, text, "mov      spare, r1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "mov      ret_tmp, r0") != null);

    // A save list is a set, not a single operand.
    try std.testing.expect(std.mem.indexOf(u8, text, "save     {r0, r1, r2}") != null);

    // The `>` margin marker lands on the instruction a branch actually targets.
    // Derived from the LIR rather than hardcoded, so the assertion survives a
    // different block layout — the marker is what makes a loop header findable in
    // a flat list, so it is worth checking against the real target.
    const insns = try compile(allocator, cfg);
    defer allocator.free(insns);
    const target = insns[try indexOf(insns, .brif)].brif.truthy;

    var expected: [32]u8 = undefined;
    var ew = std.Io.Writer.fixed(&expected);
    try ew.print(">", .{});
    try ew.splatByteAll(' ', digits(insns.len) - digits(target) + 2);
    try ew.print("{d}   ", .{target});
    try std.testing.expect(std.mem.indexOf(u8, text, ew.buffered()) != null);
}
