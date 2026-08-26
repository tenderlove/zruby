const std = @import("std");
const function_mod = @import("../frontend/function.zig");
const Function = function_mod.Function;
const BasicBlock = @import("../frontend/basic_block.zig").BasicBlock;
const ir = @import("../frontend/ir.zig");
const source = @import("../source.zig");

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
    try printWith(cfg, .{}, w);
}

/// `print` plus a `; path:line:column` column per instruction, from the
/// function's origin table. Off by default: the coordinates are noise when you
/// are reading the IR itself, and every existing dump would grow a column.
pub fn printOrigins(cfg: *Function, w: *std.Io.Writer) !void {
    try printWith(cfg, .{ .origins = true }, w);
}

pub const Options = struct {
    origins: bool = false,
};

fn printWith(cfg: *Function, opts: Options, w: *std.Io.Writer) !void {
    try printOne(cfg, opts, w);

    for (cfg.children) |child| {
        try w.print("\n", .{});
        try printWith(child, opts, w);
    }
}

fn printOne(cfg: *Function, opts: Options, w: *std.Io.Writer) !void {
    try w.print("function %{s}() {{\n", .{cfg.getName()});

    for (cfg.blocks, 0..) |bb, i| {
        if (i > 0) try w.print("\n", .{});
        try printBlock(bb, cfg.origins, opts, w);
    }

    try w.print("}}\n", .{});
}

/// Column the origin comment starts at. Instructions wider than this get one
/// space before the comment rather than a wrapped line.
const origin_column = 48;

fn printBlock(bb: *BasicBlock, origins: ?*const source.OriginTable, opts: Options, w: *std.Io.Writer) !void {
    try w.print("block{d}:\n", .{bb.name});
    var iter = bb.instructionIter(.{});
    while (iter.next()) |insn| {
        if (insn.alias != null) continue; // dead trivial phi, forwarded elsewhere
        try w.print("    ", .{});

        if (opts.origins) {
            // Rendered into a buffer first because the comment is aligned, and the
            // width is not known until the instruction has been printed.
            var buf: [512]u8 = undefined;
            var line = std.Io.Writer.fixed(&buf);
            printInsn(insn, &line) catch {
                // Too long to align. Print it plain and skip the comment rather
                // than truncate the instruction.
                try printInsn(insn, w);
                try w.print("\n", .{});
                continue;
            };
            const text = line.buffered();
            try w.writeAll(text);
            try w.splatByteAll(' ', (origin_column -| text.len) + 1);
            try printOrigin(insn.origin, origins, w);
        } else {
            try printInsn(insn, w);
        }

        try w.print("\n", .{});
    }
}

/// `; path:line:column`, or `; -` for an instruction with no source position.
fn printOrigin(id: source.OriginId, origins: ?*const source.OriginTable, w: *std.Io.Writer) !void {
    const table = origins orelse return w.print("; -", .{});
    const loc = table.locate(id) orelse return w.print("; -", .{});
    try w.print("; {f}", .{loc});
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
        },
        .dupstr => |i| {
            try printOpnd(insn, w);
            try w.print(" = dupstr ", .{});
            try printOpnd(i.val, w);
        },
        .loadsym => |i| {
            try printOpnd(insn, w);
            try w.print(" = symconst :{s}", .{i.name});
        },
        .getparam => |i| {
            try printOpnd(insn, w);
            try w.print(" = param {d}", .{i.index});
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
        .set_constant => |i| {
            try w.print("setconst ", .{});
            try printOpnd(i.owner, w);
            try w.print(", %{s}, ", .{i.name});
            try printOpnd(i.value, w);
        },
        .call => |i| {
            try printOpnd(insn, w);
            try w.print(" = call ", .{});
            try printOpnd(i.recv, w);
            try w.print(", %{s}", .{i.name});
            for (i.params.items) |p| {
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
            try w.print(" = def_method %{s}, ", .{i.name});
            try printOpnd(i.cref, w);
            try w.print(", arity={d}", .{i.arity});
        },
        .definesmethod => |i| {
            try printOpnd(insn, w);
            try w.print(" = def_smethod ", .{});
            try printOpnd(i.recv, w);
            try w.print(", %{s}, ", .{i.name});
            try printOpnd(i.cref, w);
            try w.print(", arity={d}", .{i.arity});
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
            try printOpnd(i.block, w);
            try w.print(", arity={d}", .{i.arity});
        },
        .invokebuiltin => |i| {
            try printOpnd(insn, w);
            try w.print(" = invokebuiltin %{s}", .{i.name});
            for (i.params.items) |p| {
                try w.print(", ", .{});
                try printOpnd(p, w);
            }
        },
        .fixnum_add_imm => |i| {
            try printOpnd(insn, w);
            try w.print(" = fixadd ", .{});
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
        .setiv => |i| {
            try w.print("setiv ", .{});
            try printOpnd(i.recv, w);
            try w.print(", {s}, ", .{i.name});
            try printOpnd(i.value, w);
        },
        .aset => |i| {
            try w.print("aset ", .{});
            try printOpnd(i.recv, w);
            try w.print(", ", .{});
            try printOpnd(i.key, w);
            try w.print(", ", .{});
            try printOpnd(i.value, w);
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
