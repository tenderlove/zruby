const std = @import("std");
const encoding = @import("../encoding.zig");
const function_mod = @import("../frontend/function.zig");
const Function = function_mod.Function;
const BasicBlock = @import("../frontend/basic_block.zig").BasicBlock;
const ir = @import("../frontend/ir.zig");
const source = @import("../source.zig");
const memory_ssa = @import("../frontend/memory_ssa.zig");
const MemoryAccess = memory_ssa.MemoryAccess;
const effect = @import("../frontend/effect.zig");
const AbstractHeap = effect.AbstractHeap;
const type_lattice = @import("../frontend/type_lattice.zig");
const TypeSet = type_lattice.TypeSet;

/// Dumps a CFG in Cranelift-ish `.clif` shape:
///
///     function %name() {
///     block0:
///         v0 = iconst 5
///         v1 = call v0, %+, v0
///         return v1
///     }
///
/// Values are `v<id>` where id is the instruction's push-time id. Terminators
/// use `jump` / `brif` / `return`.
/// Children follow the root, depth-first. A `def` compiles to a whole separate
/// `Function` hanging off `cfg.children`, and printing only the root shows you the
/// `def_method` that creates it but not the body it creates — which is usually the
/// part you opened the dump to read. Same order `vm_interp.dumpISeq` walks in, so
/// `--hir` and `--lir` list functions alike.
pub fn print(cfg: *Function, w: *std.Io.Writer) !void {
    try printTree(cfg, null, .{}, w);
}

/// `print` plus a `; path:line:column` column per instruction, from the
/// function's origin table. Off by default: the coordinates are noise when you
/// are reading the IR itself, and every existing dump would grow a column.
pub fn printOrigins(cfg: *Function, w: *std.Io.Writer) !void {
    try printTree(cfg, null, .{ .origins = true }, w);
}

/// The `--hir` entry point: honors every modifier. `--memory-ssa` needs an
/// allocator to index the memory phis (which hang off no instruction), so this
/// takes one; with that modifier off it allocates nothing and matches `print`.
pub fn printHir(cfg: *Function, gpa: std.mem.Allocator, opts: Options, w: *std.Io.Writer) !void {
    if (!opts.memory_ssa and !opts.types) return printTree(cfg, null, opts, w);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try printTree(cfg, arena.allocator(), opts, w);
}

pub const Options = struct {
    origins: bool = false,
    /// Annotate each instruction with its MemorySSA access, in the style of
    /// LLVM's `-print-memoryssa`. See `printAccess` for the notation.
    memory_ssa: bool = false,
    /// Annotate each value with what the type lattice proves about it.
    types: bool = false,
};

/// Memory phis are keyed to no instruction — they sit at a block's header — so
/// they are indexed by block. Empty (and never consulted) when `--memory-ssa`
/// is off, in which case `a` is null.
const PhiIndex = std.AutoHashMapUnmanaged(*BasicBlock, std.ArrayList(*MemoryAccess));

fn printTree(cfg: *Function, a: ?std.mem.Allocator, opts: Options, w: *std.Io.Writer) !void {
    // Built per function for its current CFG.
    var mssa: ?memory_ssa.MemorySsa = null;
    defer if (mssa) |*m| m.deinit();
    var phis: PhiIndex = .empty;
    if (opts.memory_ssa) {
        mssa = try memory_ssa.build(a.?, .number(cfg.blocks), idLimit(cfg));
        phis = try collectPhis(&mssa.?.table, a.?);
    }
    const types = if (opts.types) try type_lattice.analyze(a.?, cfg.blocks, idLimit(cfg), type_lattice.builtin_return_types, .{ .trusted = cfg.trusted, .sealed = cfg.sealed }) else null;

    try printOne(cfg, if (mssa) |*m| m else null, &phis, types, opts, w);

    for (cfg.children) |child| {
        try w.print("\n", .{});
        try printTree(child, a, opts, w);
    }
}

/// One past the largest instruction id, which is how long `analyze`'s answer must be.
/// Read off the instructions rather than renumbered, so the `vN`s stay the ones printed.
fn idLimit(cfg: *Function) u64 {
    var limit: u64 = 0;
    for (cfg.blocks) |bb| {
        var it = bb.instructionIter(.{});
        while (it.next()) |insn| limit = @max(limit, insn.id + 1);
    }
    return limit;
}

fn printOne(cfg: *Function, mssa: ?*const memory_ssa.MemorySsa, phis: *const PhiIndex, types: ?[]const TypeSet, opts: Options, w: *std.Io.Writer) !void {
    try w.print("function %{s}() {{\n", .{cfg.getName()});

    for (cfg.blocks, 0..) |bb, i| {
        if (i > 0) try w.print("\n", .{});
        try printBlock(cfg, bb, mssa, phis, types, opts, w);
    }

    try w.print("}}\n", .{});
}

/// Column the origin comment starts at. Instructions wider than this get one
/// space before the comment rather than a wrapped line.
const origin_column = 48;

fn printBlock(cfg: *Function, bb: *BasicBlock, mssa: ?*const memory_ssa.MemorySsa, phis: *const PhiIndex, types: ?[]const TypeSet, opts: Options, w: *std.Io.Writer) !void {
    const origins = cfg.origins;
    try w.print("block{d}:\n", .{bb.name});

    // A block's memory phis lead its body, above the first instruction — they
    // are the memory versions flowing in from the predecessors.
    if (opts.memory_ssa) {
        if (phis.get(bb)) |list| {
            for (list.items) |phi| {
                try w.print("; ", .{});
                try printAccess(phi, w);
                try w.print("\n", .{});
            }
        }
    }

    var iter = bb.instructionIter(.{});
    while (iter.next()) |insn| {
        if (insn.alias != null) continue; // dead trivial phi, forwarded elsewhere

        // The instruction's own access rides above it, LLVM-style, so it reads
        // cleanly alongside an `--origins` column on the instruction line.
        if (mssa) |m| {
            if (m.accessFor(insn)) |acc| {
                try w.print("; ", .{});
                try printAccess(acc, w);
                try w.print("\n", .{});
            }
        }

        try w.print("    ", .{});

        if (opts.origins or types != null) {
            // Rendered into a buffer first because the comments are aligned, and the
            // width is not known until the instruction has been printed.
            var buf: [512]u8 = undefined;
            var line = std.Io.Writer.fixed(&buf);
            printInsn(insn, &line) catch {
                // Too long to align. Print it plain and skip the comments rather
                // than truncate the instruction.
                try printInsn(insn, w);
                try w.print("\n", .{});
                continue;
            };
            var width = line.end;
            if (types) |t| if (definesValue(insn, line.buffered())) {
                try line.splatByteAll(' ', (origin_column -| line.end) + 1);
                line.print("; {f}", .{t[insn.id]}) catch {};
                width = line.end;
            };
            try w.writeAll(line.buffered());
            if (opts.origins) {
                try w.splatByteAll(' ', (if (width > origin_column) 2 else origin_column - width + 1));
                try printOrigin(insn.origin, origins, w);
            }
        } else {
            try printInsn(insn, w);
        }

        try w.print("\n", .{});
    }
}

/// Whether `printInsn` gave `insn` a `vN =`: the stores and terminators define nothing.
fn definesValue(insn: *ir.InstructionListNode, text: []const u8) bool {
    var buf: [32]u8 = undefined;
    const def = std.fmt.bufPrint(&buf, "v{d} = ", .{insn.id}) catch return false;
    return std.mem.startsWith(u8, text, def);
}

/// `; path:line:column`, or `; -` for an instruction with no source position.
fn printOrigin(id: source.OriginId, origins: ?*const source.OriginTable, w: *std.Io.Writer) !void {
    const table = origins orelse return w.print("; -", .{});
    const loc = table.locate(id) orelse return w.print("; -", .{});
    try w.print("; {f}", .{loc});
}

// -------------------------------------------------------------------------
// MemorySSA annotations (`--memory-ssa`)
// -------------------------------------------------------------------------

/// Memory phis appear in no per-instruction table, so gather them by walking
/// the access graph out from every table entry (through `incoming` and phi
/// inputs) and bucket them by the block they head.
fn collectPhis(table: *const memory_ssa.Table, a: std.mem.Allocator) !PhiIndex {
    var seen: std.AutoHashMapUnmanaged(*MemoryAccess, void) = .empty;
    var work: std.ArrayList(*MemoryAccess) = .empty;

    for (table.*) |acc| if (acc) |x| try work.append(a, x);

    var phis: PhiIndex = .empty;
    while (work.pop()) |raw| {
        const acc = raw.resolve();
        if (try seen.fetchPut(a, acc, {}) != null) continue;

        if (acc.incoming) |in| try work.append(a, in);
        for (acc.phi_inputs.items) |in| try work.append(a, in);

        if (acc.isPhi()) {
            const gop = try phis.getOrPut(a, acc.block);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(a, acc);
        }
    }
    return phis;
}

/// Renders one memory access, LLVM `-print-memoryssa` style:
///   * `1 = liveOnEntry`               — the memory state on function entry
///   * `3 = MemoryDef(1) [Heap]`       — version 3 clobbers version 1 (on Heap)
///   * `MemoryUse(3) [Heap]`           — a load reading version 3
///   * `5 = MemoryPhi({block2,3},{block1,4}) [Heap]` — a merge of preds' versions
/// The `[...]` names the abstract-heap leaves the access touches.
fn printAccess(acc: *MemoryAccess, w: *std.Io.Writer) !void {
    switch (acc.kind) {
        .live_on_entry => try w.print("{d} = liveOnEntry", .{acc.id}),
        .def => {
            try w.print("{d} = MemoryDef(", .{acc.id});
            try printIncoming(acc.incoming, w);
            try w.print(") ", .{});
            try printHeap(acc.heap, w);
        },
        .use => {
            try w.print("MemoryUse(", .{});
            try printIncoming(acc.incoming, w);
            try w.print(") ", .{});
            try printHeap(acc.heap, w);
        },
        .phi => {
            try w.print("{d} = MemoryPhi(", .{acc.id});
            for (acc.phi_inputs.items, 0..) |in, i| {
                const r = in.resolve();
                if (i > 0) try w.print(",", .{});
                try w.print("{{block{d},{d}}}", .{ r.block.name, r.id });
            }
            try w.print(") ", .{});
            try printHeap(acc.heap, w);
        },
    }
}

fn printIncoming(incoming: ?*MemoryAccess, w: *std.Io.Writer) !void {
    const in = incoming orelse return w.print("?", .{});
    const r = in.resolve();
    if (r.kind == .live_on_entry) return w.print("liveOnEntry", .{});
    try w.print("{d}", .{r.id});
}

/// The abstract-heap leaves this access touches, e.g. `[Locals]` or
/// `[Locals|Heap]`.
fn printHeap(heap: AbstractHeap, w: *std.Io.Writer) !void {
    const leaves = [_]struct { h: AbstractHeap, name: []const u8 }{
        .{ .h = .Locals, .name = "Locals" },
        .{ .h = .Constant, .name = "Constant" },
        .{ .h = .Heap, .name = "Heap" },
        .{ .h = .Control, .name = "Control" },
        .{ .h = .Allocator, .name = "Allocator" },
    };
    try w.print("[", .{});
    var first = true;
    for (leaves) |leaf| {
        if (!heap.overlaps(leaf.h)) continue;
        if (!first) try w.print("|", .{});
        first = false;
        try w.print("{s}", .{leaf.name});
    }
    try w.print("]", .{});
}

fn printOpnd(insn: *ir.InstructionListNode, w: *std.Io.Writer) !void {
    try w.print("v{d}", .{insn.id});
}

pub fn printInsn(insn: *ir.InstructionListNode, w: *std.Io.Writer) !void {
    switch (insn.data) {
        // Terminators — no def, just a verb.
        .jump => |i| try w.print("jump block{d}", .{i.target.name}),
        .cond => |i| {
            try w.print("brif ", .{});
            try printOpnd(i.condition, w);
            try w.print(", block{d}, block{d}", .{ i.truthy.name, i.falsy.name });
        },
        .leave => |i| {
            try w.print("return ", .{});
            try printOpnd(i.in, w);
        },
        .throw => |i| {
            switch (i.kind) {
                .@"return" => |depth| try w.print("throw return depth={d}, ", .{depth}),
                .@"break" => try w.print("throw break, ", .{}),
            }
            try printOpnd(i.in, w);
        },

        // Value-producing ops — `vN = ...`
        .loadi => |i| {
            try printOpnd(insn, w);
            try w.print(" = iconst {d}", .{i.val});
        },
        .loadfloat => |i| {
            try printOpnd(insn, w);
            try w.print(" = fconst {d}", .{i.val});
        },
        .loadstr => |i| {
            try printOpnd(insn, w);
            try w.print(" = sconst \"{s}\"", .{i.val});
            if (i.enc != .utf_8) try w.print(" ({s})", .{i.enc.name()});
        },
        .loadbig => |i| {
            try printOpnd(insn, w);
            try w.print(" = bconst {s}0x", .{if (i.negative) "-" else ""});
            var d = i.digits.len;
            while (d > 0) : (d -= 1) try w.print("{x:0>16}", .{i.digits[d - 1]});
        },
        .loadregexp => |i| {
            try printOpnd(insn, w);
            try w.print(" = reconst \"{s}\"", .{i.val});
            if (i.enc != .utf_8) try w.print(" ({s})", .{i.enc.name()});
        },
        .dup => |i| {
            try printOpnd(insn, w);
            try w.print(" = dup {s} ", .{@tagName(i.layout)});
            try printOpnd(i.in, w);
        },
        .loadsym => |i| {
            try printOpnd(insn, w);
            try w.print(" = symconst :{s}", .{i.name});
        },
        .getparam => |i| {
            try printOpnd(insn, w);
            try w.print(" = param {d}", .{i.index});
        },
        .param_given => |i| {
            try printOpnd(insn, w);
            try w.print(" = param_given ", .{});
            try printOpnd(i.raw, w);
        },
        .get_constant => |i| {
            try printOpnd(insn, w);
            try w.print(" = getconst ", .{});
            try printOpnd(i.owner, w);
            try w.print(", %{s}", .{i.name});
        },
        // No `vN =` prefix: this defines nothing, so naming a destination would
        // advertise a value the backend never allocates a register for.
        .anytostring => |i| {
            try printOpnd(insn, w);
            try w.print(" = anytostring ", .{});
            try printOpnd(i.recv, w);
            try w.print(", ", .{});
            try printOpnd(i.str, w);
        },
        .concatstring => |i| {
            try printOpnd(insn, w);
            try w.print(" = concatstring ", .{});
            try printOpnd(i.lhs, w);
            try w.print(", ", .{});
            try printOpnd(i.rhs, w);
        },
        .eql => |i| {
            try printOpnd(insn, w);
            try w.print(" = eql ", .{});
            try printOpnd(i.lhs, w);
            try w.print(", ", .{});
            try printOpnd(i.rhs, w);
        },
        .set_constant => |i| {
            try w.print("setconst ", .{});
            try printOpnd(i.owner, w);
            try w.print(", %{s}, ", .{i.name});
            try printOpnd(i.value, w);
        },
        inline .call, .callself => |i, tag| {
            try printOpnd(insn, w);
            try w.print(" = {s} ", .{@tagName(tag)});
            if (tag == .call) {
                try printOpnd(i.recv, w);
                try w.print(", ", .{});
            }
            if (i.flags.static) |class| try w.print("%{s}#{s}", .{ class, i.name }) else if (i.flags.final) |class| try w.print("%{s}#{s} final", .{ class, i.name }) else try w.print("%{s}", .{i.name});
            for (i.params) |p| {
                try w.print(", ", .{});
                try printOpnd(p, w);
            }
            if (i.block) |b| {
                try w.print(", &", .{});
                try printOpnd(b, w);
            }
        },
        .define_method => |i| {
            try printOpnd(insn, w);
            try w.print(" = def_method %{s}", .{i.name});
        },
        .definesmethod => |i| {
            try printOpnd(insn, w);
            try w.print(" = def_smethod ", .{});
            try printOpnd(i.recv, w);
            try w.print(", %{s}, ", .{i.name});
            try printOpnd(i.cref, w);
        },
        .define_class => |i| {
            try printOpnd(insn, w);
            try w.print(" = def_class ", .{});
            try printOpnd(i.cbase, w);
            try w.print(", %{s}, ", .{i.name});
            try printOpnd(i.cref, w);
            try w.print(", ", .{});
            try printOpnd(i.superclass, w);
        },
        .define_sclass => |i| {
            try printOpnd(insn, w);
            try w.print(" = def_sclass ", .{});
            try printOpnd(i.recv, w);
            try w.print(", ", .{});
            try printOpnd(i.cref, w);
        },
        .define_module => |i| {
            try printOpnd(insn, w);
            try w.print(" = def_module ", .{});
            try printOpnd(i.cbase, w);
            try w.print(", %{s}, ", .{i.name});
            try printOpnd(i.cref, w);
        },
        .makeblock => |i| {
            try printOpnd(insn, w);
            try w.print(" = mkblock ", .{});
            try printOpnd(i.self, w);
            try w.print(", ", .{});
            try printOpnd(i.cref, w);
            try w.print(", ", .{});
            try printOpnd(i.ep, w);
        },
        .escape_env => |i| {
            try printOpnd(insn, w);
            try w.print(" = escape_env ", .{});
            try printOpnd(i.cur, w);
        },
        .escape_block => |i| {
            try printOpnd(insn, w);
            try w.print(" = escape_block ", .{});
            try printOpnd(i.block, w);
        },
        .invokebuiltin => |i| {
            try printOpnd(insn, w);
            try w.print(" = invokebuiltin %{s}", .{i.name});
            for (i.params) |p| {
                try w.print(", ", .{});
                try printOpnd(p, w);
            }
        },
        .saturating_add => |i| {
            try printOpnd(insn, w);
            try w.print(" = saturating_add ", .{});
            try printOpnd(i.src, w);
            try w.print(", {d}", .{i.imm});
        },
        .get_ep => |i| {
            try printOpnd(insn, w);
            try w.print(" = get_ep depth={d}", .{i.depth});
        },
        .getlocal => |i| {
            try printOpnd(insn, w);
            try w.print(" = getlocal ", .{});
            try printOpnd(i.ep, w);
            try w.print(", {d}", .{i.offset});
        },
        .setlocal => |i| {
            try w.print("setlocal ", .{});
            try printOpnd(i.ep, w);
            try w.print(", {d}, ", .{i.offset});
            try printOpnd(i.value, w);
        },
        .get_global => |i| {
            try printOpnd(insn, w);
            try w.print(" = getglobal {s}", .{i.name});
        },
        .set_global => |i| {
            try w.print("setglobal {s}, ", .{i.name});
            try printOpnd(i.value, w);
        },
        .getiv => |i| {
            try printOpnd(insn, w);
            try w.print(" = getiv ", .{});
            try printOpnd(i.recv, w);
            try w.print(", {s}", .{i.name});
        },
        .getselfiv => |i| {
            try printOpnd(insn, w);
            try w.print(" = getselfiv {s}", .{i.name});
        },
        .setselfiv => |i| {
            try w.print("setselfiv {s}, ", .{i.name});
            try printOpnd(i.value, w);
        },
        .bindtype => |i| {
            try w.print("bindtype ", .{});
            try printOpnd(i.obj, w);
            if (i.class) |k| {
                try w.print(", ", .{});
                try printOpnd(k, w);
            }
            try w.print(", {f}, {d}/{d}", .{ i.atoms, i.index, i.count });
        },
        .isbuiltin => |i| {
            try printOpnd(insn, w);
            try w.print(" = isbuiltin ", .{});
            try printOpnd(i.recv, w);
            try w.print(", {s}, {t}", .{ i.name, i.owner });
        },
        .getivtype => |i| {
            try printOpnd(insn, w);
            try w.print(" = getivtype ", .{});
            try printOpnd(i.recv, w);
            try w.print(", {s}", .{i.name});
        },
        .checkivar => |i| {
            try printOpnd(insn, w);
            try w.print(" = checkivar ", .{});
            try printOpnd(i.in, w);
            try w.print(", ", .{});
            try printOpnd(i.ivtype, w);
            try w.print(", ", .{});
            try printOpnd(i.recv, w);
        },
        .getboundtype => |i| {
            try printOpnd(insn, w);
            try w.print(" = getboundtype ", .{});
            try printOpnd(i.recv, w);
            try w.print(", {d}", .{i.index});
        },
        .getselfboundtype => |i| {
            try printOpnd(insn, w);
            try w.print(" = getselfboundtype {d}", .{i.index});
        },
        .getselfivtype => |i| {
            try printOpnd(insn, w);
            try w.print(" = getselfivtype {s}", .{i.name});
        },
        .checkselfivar => |i| {
            try printOpnd(insn, w);
            try w.print(" = checkselfivar ", .{});
            try printOpnd(i.in, w);
            try w.print(", ", .{});
            try printOpnd(i.ivtype, w);
        },
        .setiv => |i| {
            try w.print("setiv ", .{});
            try printOpnd(i.recv, w);
            try w.print(", {s}, ", .{i.name});
            try printOpnd(i.value, w);
        },
        inline .aset, .hset => |i, tag| {
            try w.print("{s} ", .{@tagName(tag)});
            try printOpnd(i.recv, w);
            try w.print(", ", .{});
            try printOpnd(i.key, w);
            try w.print(", ", .{});
            try printOpnd(i.value, w);
        },
        inline .checkdecl, .istype => |i, tag| {
            try printOpnd(insn, w);
            try w.print(" = {s} ", .{@tagName(tag)});
            try printOpnd(i.in, w);
            if (i.class) |k| {
                try w.print(", ", .{});
                try printOpnd(k, w);
            }
            if (comptime tag == .checkdecl) if (i.bound_type) |t| {
                try w.print(", ", .{});
                try printOpnd(t, w);
            };
            try w.print(", {f}", .{i.types});
        },
        .guardtype => |i| {
            try printOpnd(insn, w);
            try w.print(" = guardtype ", .{});
            try printOpnd(i.in, w);
            switch (i.types.class) {
                .any => {},
                .inexact, .exact => |name| try w.print(", %{s}", .{name}),
            }
        },
        // Everything else is `vN = mnemonic` followed by its value operands in
        // order — reflected off `inputIter` so an operand-only instruction needs no
        // arm here. Ops that carry a name, an immediate, or omit the `vN =` (the
        // stores and terminators above) keep their own arm.
        else => {
            try printOpnd(insn, w);
            try w.print(" = {s}", .{insn.data.mnemonic()});
            var it = insn.data.inputIter();
            var first = true;
            while (it.next()) |op| {
                try w.print("{s}", .{if (first) " " else ", "});
                first = false;
                try printOpnd(op, w);
            }
        },
    }
}

test "--types puts each value's type in a column, and nothing on a store" {
    const mem = std.testing.allocator;
    const cfg = try function_mod.compileScope(mem, "<types:test>", "a = [1]; a[0] = 2; a");
    defer cfg.deinit();

    var out: std.Io.Writer.Allocating = .init(mem);
    defer out.deinit();
    try printHir(cfg, mem, .{ .types = true }, &out.writer);

    var saw_array = false;
    var lines = std.mem.splitScalar(u8, out.written(), '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "= new_array") != null) {
            try std.testing.expect(std.mem.endsWith(u8, line, "; {array} exactly Array"));
            saw_array = true;
        }
        if (std.mem.indexOf(u8, line, "aset ") != null) try std.testing.expect(std.mem.indexOf(u8, line, ";") == null);
    }
    try std.testing.expect(saw_array);
}
