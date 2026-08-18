const std = @import("std");
const function_mod = @import("../frontend/function.zig");
const Function = function_mod.Function;
const BasicBlock = @import("../frontend/basic_block.zig").BasicBlock;
const ir = @import("../frontend/ir.zig");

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
    try printOne(cfg, w);

    for (cfg.children) |child| {
        try w.print("\n", .{});
        try print(child, w);
    }
}

fn printOne(cfg: *Function, w: *std.Io.Writer) !void {
    try w.print("function %{s}() {{\n", .{cfg.getName()});

    for (cfg.blocks, 0..) |bb, i| {
        if (i > 0) try w.print("\n", .{});
        try printBlock(bb, w);
    }

    try w.print("}}\n", .{});
}

fn printBlock(bb: *BasicBlock, w: *std.Io.Writer) !void {
    try w.print("block{d}:\n", .{bb.name});
    var iter = bb.instructionIter(.{});
    while (iter.next()) |insn| {
        if (insn.alias != null) continue; // dead trivial phi, forwarded elsewhere
        try w.print("    ", .{});
        try printInsn(insn, w);
        try w.print("\n", .{});
    }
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
        .loadsym => |i| {
            try printOpnd(insn, w);
            try w.print(" = symconst :{s}", .{i.name});
        },
        .loadnil => {
            try printOpnd(insn, w);
            try w.print(" = nil", .{});
        },
        .loadcref => {
            try printOpnd(insn, w);
            try w.print(" = cref", .{});
        },
        .loadblock => {
            try printOpnd(insn, w);
            try w.print(" = block", .{});
        },
        .getexception => {
            try printOpnd(insn, w);
            try w.print(" = getexc", .{});
        },
        .loadtrue => {
            try printOpnd(insn, w);
            try w.print(" = true", .{});
        },
        .loadfalse => {
            try printOpnd(insn, w);
            try w.print(" = false", .{});
        },
        .getparam => |i| {
            try printOpnd(insn, w);
            try w.print(" = param {d}", .{i.index});
        },
        .get_constant => |i| {
            try printOpnd(insn, w);
            try w.print(" = getconst ", .{});
            try printOpnd(i.cref, w);
            try w.print(", %{s}", .{i.name});
        },
        .get_cbase => |i| {
            try printOpnd(insn, w);
            try w.print(" = get_cbase ", .{});
            try printOpnd(i.cref, w);
        },
        // No `vN =` prefix: this defines nothing, so naming a destination would
        // advertise a value the backend never allocates a register for.
        .set_constant => |i| {
            try w.print("setconst ", .{});
            try printOpnd(i.cref, w);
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
            try w.print(" = def_method ", .{});
            try printOpnd(i.recv, w);
            try w.print(", %{s}, ", .{i.name});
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
        .invokeblock => |i| {
            try printOpnd(insn, w);
            try w.print(" = invkblock ", .{});
            try printOpnd(i.block, w);
            for (i.params.items) |p| {
                try w.print(", ", .{});
                try printOpnd(p, w);
            }
        },
        .invokebuiltin => |i| {
            try printOpnd(insn, w);
            try w.print(" = invokebuiltin %{s}", .{i.name});
            for (i.params.items) |p| {
                try w.print(", ", .{});
                try printOpnd(p, w);
            }
        },
        .tst => |i| {
            try printOpnd(insn, w);
            try w.print(" = tst ", .{});
            try printOpnd(i.in, w);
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
        .new_hash => |i| {
            try printOpnd(insn, w);
            try w.print(" = new_hash ", .{});
            try printOpnd(i.size, w);
        },
        .aset => |i| {
            try w.print("aset ", .{});
            try printOpnd(i.recv, w);
            try w.print(", ", .{});
            try printOpnd(i.key, w);
            try w.print(", ", .{});
            try printOpnd(i.value, w);
        },
        .phi => |i| {
            try printOpnd(insn, w);
            try w.print(" = phi", .{});
            for (i.params.items, 0..) |p, idx| {
                if (idx == 0) try w.print(" ", .{}) else try w.print(", ", .{});
                try printOpnd(p, w);
            }
        },
    }
}
