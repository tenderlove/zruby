const std = @import("std");
const function_mod = @import("../frontend/function.zig");
const Function = function_mod.Function;
const BasicBlock = @import("../frontend/basic_block.zig").BasicBlock;
const ir = @import("../frontend/ir.zig");

// ion.json schema, version 1. Mirrors mozilla-spidermonkey/iongraph's
// src/iongraph.ts — when that schema bumps, diff against this file.
// Upstream: https://github.com/mozilla-spidermonkey/iongraph/blob/main/src/iongraph.ts
//
// Field notes not in the TS:
//   * `ptr` is a stable identity across passes — same block/instruction
//     across passes must carry the same ptr. `id` is per-pass display.
//   * `memInputs` shape is untyped upstream ("TODO"); empty slice is safe.
//   * `type` is renamed to `@"type"` since it's a Zig keyword. Zig's JSON
//     serializer emits it without the `@""` sigil.
const IonJSON = struct {
    version: u32 = 1,
    functions: []const Func,
};

const Func = struct {
    name: []const u8,
    passes: []const Pass,
};

const Pass = struct {
    name: []const u8,
    mir: struct { blocks: []const MIRBlock },
    lir: struct { blocks: []const LIRBlock } = .{ .blocks = &.{} },
};

const MIRBlock = struct {
    ptr: u64,
    id: u32,
    loopDepth: u32,
    attributes: []const []const u8,
    predecessors: []const u32,
    successors: []const u32,
    instructions: []const MIRInstruction,
};

const MIRInstruction = struct {
    ptr: u64,
    id: u32,
    opcode: []const u8,
    attributes: []const []const u8,
    inputs: []const u32,
    uses: []const u32,
    memInputs: []const struct {} = &.{},
    type: []const u8,
};

const LIRBlock = struct {
    ptr: u64,
    id: u32,
    instructions: []const LIRInstruction,
};

const LIRInstruction = struct {
    ptr: u64,
    id: u32,
    mirPtr: ?u64,
    opcode: []const u8,
    defs: []const u32,
};

/// The graph after each pass that changed it, which `--cfg iongraph` shows one pass
/// at a time. Owned by the `Function` it describes.
pub const PassLog = struct {
    arena: std.heap.ArenaAllocator,
    passes: std.ArrayList(Pass) = .empty,

    pub fn create(mem: std.mem.Allocator) !*PassLog {
        const log = try mem.create(PassLog);
        log.* = .{ .arena = .init(mem) };
        return log;
    }

    pub fn destroy(log: *PassLog, mem: std.mem.Allocator) void {
        log.arena.deinit();
        mem.destroy(log);
    }

    /// `blocks` in reverse postorder, entry first.
    pub fn record(log: *PassLog, comptime fmt: []const u8, args: anytype, blocks: []const *BasicBlock) error{OutOfMemory}!void {
        const a = log.arena.allocator();
        // The opcodes are written into growing buffers, which fail only for memory.
        const mir = IonGraph.buildMIRBlocks(blocks, a) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            else => |e| return e,
        };
        try log.passes.append(a, .{ .name = try std.fmt.allocPrint(a, fmt, args), .mir = .{ .blocks = mir } });
    }
};

pub const IonGraph = struct {
    const BlockSet = std.AutoHashMapUnmanaged(*BasicBlock, void);
    const DepthMap = std.AutoHashMapUnmanaged(*BasicBlock, u32);

    const LoopInfo = struct {
        // Blocks that jump back to a loop header (their successor is the header).
        backedges: BlockSet,
        // Blocks that are the target of at least one back-edge.
        headers: BlockSet,
        // Loop nesting depth for every block (0 outside any loop).
        depth: DepthMap,
    };

    // DFS from entry, marking blocks whose successor is currently on the
    // DFS stack (== a back-edge in classical graph-theory sense). Also
    // records each back-edge's target as a loop header.
    fn analyzeLoops(head: *BasicBlock, a: std.mem.Allocator) !LoopInfo {
        var info: LoopInfo = .{ .backedges = .empty, .headers = .empty, .depth = .empty };
        var visited: BlockSet = .empty;
        defer visited.deinit(a);
        var on_stack: BlockSet = .empty;
        defer on_stack.deinit(a);
        try dfsBackedges(head, a, &visited, &on_stack, &info);

        // Compute per-block loop depth: for each back-edge B→H, every block
        // reachable backward from B through preds (stopping at H) is in H's
        // loop body. Increment depth for each such block (including H).
        // Nested loops layer naturally: an inner loop's body ⊆ its outer.
        var it = info.backedges.keyIterator();
        while (it.next()) |be| {
            const b = be.*;
            // Successor of a back-edge block is its header. Ours always has
            // exactly one successor, but be defensive.
            const succs = b.successors();
            const header = succs[0] orelse succs[1].?;

            var body: BlockSet = .empty;
            defer body.deinit(a);
            var stack: std.ArrayList(*BasicBlock) = .empty;
            defer stack.deinit(a);

            try body.put(a, header, {});
            try body.put(a, b, {});
            try stack.append(a, b);

            while (stack.pop()) |cur| {
                for (cur.predecessors.items) |p| {
                    if (body.contains(p)) continue;
                    try body.put(a, p, {});
                    try stack.append(a, p);
                }
            }

            var body_it = body.keyIterator();
            while (body_it.next()) |member| {
                const entry = try info.depth.getOrPut(a, member.*);
                if (!entry.found_existing) entry.value_ptr.* = 0;
                entry.value_ptr.* += 1;
            }
        }

        return info;
    }

    fn dfsBackedges(
        block: *BasicBlock,
        a: std.mem.Allocator,
        visited: *BlockSet,
        on_stack: *BlockSet,
        info: *LoopInfo,
    ) !void {
        try visited.put(a, block, {});
        try on_stack.put(a, block, {});
        for (block.successors()) |maybe| {
            const succ = maybe orelse continue;
            if (on_stack.contains(succ)) {
                try info.backedges.put(a, block, {});
                try info.headers.put(a, succ, {});
            } else if (!visited.contains(succ)) {
                try dfsBackedges(succ, a, visited, on_stack, info);
            }
        }
        _ = on_stack.remove(block);
    }

    const Ids = std.AutoHashMapUnmanaged(*const ir.InstructionListNode, u32);

    fn buildMIRBlocks(blocks: []const *BasicBlock, a: std.mem.Allocator) ![]MIRBlock {
        var info = try analyzeLoops(blocks[0], a);
        defer {
            info.backedges.deinit(a);
            info.headers.deinit(a);
            info.depth.deinit(a);
        }

        var members: BlockSet = .empty;
        for (blocks) |bb| try members.put(a, bb, {});

        // An instruction's own id, unless a pass added it since the last numbering
        // and it still shares one: those get ids past the rest.
        var max_id: u32 = 0;
        var count: usize = 0;
        for (blocks) |bb| {
            var it = bb.instructionIter(.{});
            while (it.next()) |insn| {
                max_id = @max(max_id, @as(u32, @intCast(insn.id)));
                count += 1;
            }
        }
        var ids: Ids = .empty;
        var taken: std.AutoHashMapUnmanaged(u32, void) = .empty;
        var next_id = max_id + 1;
        for (blocks) |bb| {
            var it = bb.instructionIter(.{});
            while (it.next()) |insn| {
                const id: u32 = @intCast(insn.id);
                const gop = try taken.getOrPut(a, id);
                const display = if (gop.found_existing) blk: {
                    next_id += 1;
                    break :blk next_id - 1;
                } else id;
                try ids.put(a, insn, display);
            }
        }

        const n_slots = next_id;
        const inputs = try a.alloc(std.ArrayList(u32), n_slots);
        for (inputs) |*x| x.* = .empty;
        const uses = try a.alloc(std.ArrayList(u32), n_slots);
        for (uses) |*x| x.* = .empty;

        for (blocks) |bb| {
            var it = bb.instructionIter(.{});
            while (it.next()) |insn| {
                const mine = ids.get(insn).?;
                // Same operand set and order as `inputIter`, which is exactly what the
                // edge list wants.
                var ops = insn.data.inputIter();
                while (ops.next()) |op| {
                    const theirs = ids.get(op.resolve()) orelse continue;
                    try inputs[mine].append(a, theirs);
                    try uses[theirs].append(a, mine);
                }
            }
        }

        const out = try a.alloc(MIRBlock, blocks.len);
        for (blocks, 0..) |block, i| {
            out[i] = try buildMIRBlock(block, .{
                .is_backedge = info.backedges.contains(block),
                .is_header = info.headers.contains(block),
                .loop_depth = info.depth.get(block) orelse 0,
            }, &members, &ids, inputs, uses, a);
        }
        return out;
    }

    const BlockKind = struct {
        is_backedge: bool,
        is_header: bool,
        loop_depth: u32,
    };

    fn buildMIRBlock(
        block: *BasicBlock,
        kind: BlockKind,
        members: *const BlockSet,
        ids: *const Ids,
        inputs: []std.ArrayList(u32),
        uses: []std.ArrayList(u32),
        a: std.mem.Allocator,
    ) !MIRBlock {
        // predecessors — map each pred's stable name to u32. Before the first sweep
        // a block can still list an unreachable one.
        var pred_list: std.ArrayList(u32) = .empty;
        for (block.predecessors.items) |p| if (members.contains(p)) try pred_list.append(a, @intCast(p.name));
        const preds = pred_list.items;

        // successors — taken/jump target first, not-taken second. iongraph
        // relies on positional order for edge labeling.
        var succ_buf: [2]u32 = undefined;
        var n_succ: usize = 0;
        for (block.successors()) |maybe| {
            const s = maybe orelse continue;
            succ_buf[n_succ] = @intCast(s.name);
            n_succ += 1;
        }
        const succs = try a.dupe(u32, succ_buf[0..n_succ]);

        // attributes — mark entry, loop headers, and back-edge blocks.
        // "loopheader" drives iongraph's per-loop tracking; "backedge"
        // stops its layering recursion at the loop's latch.
        var attr_list: std.ArrayList([]const u8) = .empty;
        if (block.entry) try attr_list.append(a, "root");
        if (kind.is_header) try attr_list.append(a, "loopheader");
        if (kind.is_backedge) try attr_list.append(a, "backedge");
        const attrs = try attr_list.toOwnedSlice(a);

        return .{
            .ptr = @intFromPtr(block),
            .id = @intCast(block.name),
            .loopDepth = kind.loop_depth,
            .attributes = attrs,
            .predecessors = preds,
            .successors = succs,
            .instructions = try buildMIRInsns(block, ids, inputs, uses, a),
        };
    }

    fn buildMIRInsns(
        block: *BasicBlock,
        ids: *const Ids,
        inputs: []std.ArrayList(u32),
        uses: []std.ArrayList(u32),
        a: std.mem.Allocator,
    ) ![]MIRInstruction {
        var list: std.ArrayList(MIRInstruction) = .empty;
        var it = block.instructionIter(.{});
        while (it.next()) |node| {
            const id = ids.get(node).?;
            try list.append(a, .{
                .ptr = @intFromPtr(node),
                .id = id,
                .opcode = try formatOpcode(node.data, ids, a),
                .attributes = &.{},
                .inputs = inputs[id].items,
                .uses = uses[id].items,
                .type = "None",
            });
        }
        return list.toOwnedSlice(a);
    }

    /// Display mnemonic for an instruction — used both as the leading verb
    /// on its own row AND when other instructions reference it as an input
    /// (via `<mnemonic>#<id>`, which iongraph recognizes as a clickable
    /// use marker per Graph.ts's split on `/([A-Za-z0-9_]+)#(\d+)/`). Shared with
    /// the ascii printer so the two never disagree on a name.
    fn mnemonic(insn: ir.Instruction) []const u8 {
        return insn.mnemonic();
    }

    /// Renders `<mnemonic>#<id>` for an SSA operand reference. Matches the
    /// convention Ion's own dumps use (e.g. `Add#12` refers to the Add
    /// instruction with id 12).
    fn writeRef(w: *std.Io.Writer, ids: *const Ids, insn: *ir.InstructionListNode) !void {
        const target = insn.resolve();
        try w.print("{s}#{d}", .{ mnemonic(target.data), ids.get(target) orelse @as(u32, @intCast(target.id)) });
    }

    /// Renders the opcode + operand references into a display string.
    fn formatOpcode(insn: ir.Instruction, ids: *const Ids, a: std.mem.Allocator) ![]const u8 {
        var buf: std.Io.Writer.Allocating = .init(a);
        const w = &buf.writer;
        try w.print("{s}", .{mnemonic(insn)});
        switch (insn) {
            .loadi => |i| try w.print(" {d}", .{i.val}),
            .loadfloat => |i| try w.print(" {d}", .{i.val}),
            .loadstr => |i| try w.print(" \"{s}\"", .{i.val}),
            .loadbig => |i| {
                try w.print(" {s}0x", .{if (i.negative) "-" else ""});
                var d = i.digits.len;
                while (d > 0) : (d -= 1) try w.print("{x:0>16}", .{i.digits[d - 1]});
            },
            .loadsym => |i| try w.print(" :{s}", .{i.name}),
            .getparam => |i| try w.print(" {d}", .{i.index}),
            .param_given => |i| {
                try w.print(" ", .{});
                try writeRef(w, ids, i.raw);
            },
            .get_constant => |i| {
                try w.print(" ", .{});
                try writeRef(w, ids, i.owner);
                try w.print(", %{s}", .{i.name});
            },
            .anytostring => |i| {
                try w.print(" ", .{});
                try writeRef(w, ids, i.recv);
                try w.print(", ", .{});
                try writeRef(w, ids, i.str);
            },
            .concatstring => |i| {
                try w.print(" ", .{});
                try writeRef(w, ids, i.lhs);
                try w.print(", ", .{});
                try writeRef(w, ids, i.rhs);
            },
            .eql => |i| {
                try w.print(" ", .{});
                try writeRef(w, ids, i.lhs);
                try w.print(", ", .{});
                try writeRef(w, ids, i.rhs);
            },
            .set_constant => |i| {
                try w.print(" ", .{});
                try writeRef(w, ids, i.owner);
                try w.print(", %{s}, ", .{i.name});
                try writeRef(w, ids, i.value);
            },

            inline .call, .callself => |i, tag| {
                try w.print(" ", .{});
                if (tag == .call) {
                    try writeRef(w, ids, i.recv);
                    try w.print(", ", .{});
                }
                if (i.flags.static) |class| try w.print("%{s}#{s}", .{ class, i.name }) else if (i.flags.final) |class| try w.print("%{s}#{s} final", .{ class, i.name }) else try w.print("%{s}", .{i.name});
                for (i.params) |p| {
                    try w.print(", ", .{});
                    try writeRef(w, ids, p);
                }
                if (i.block) |b| {
                    try w.print(", &", .{});
                    try writeRef(w, ids, b);
                }
            },

            .define_method => |i| try w.print(" %{s}", .{i.name}),
            .definesmethod => |i| try w.print(" %{s}", .{i.name}),
            .define_class => |i| try w.print(" %{s}", .{i.name}),
            .define_module => |i| try w.print(" %{s}", .{i.name}),
            .invokebuiltin => |i| {
                try w.print(" %{s}", .{i.name});
                for (i.params) |p| {
                    try w.print(", ", .{});
                    try writeRef(w, ids, p);
                }
            },
            .saturating_add => |i| {
                try w.print(" ", .{});
                try writeRef(w, ids, i.src);
                try w.print(", {d}", .{i.imm});
            },
            .jump => |i| try w.print(" block{d}", .{i.target.name}),
            .cond => |i| {
                try w.print(" ", .{});
                try writeRef(w, ids, i.condition);
                try w.print(", block{d}, block{d}", .{ i.truthy.name, i.falsy.name });
            },
            .get_ep => |i| try w.print(" depth={d}", .{i.depth}),
            .getlocal => |i| {
                try w.print(" ", .{});
                try writeRef(w, ids, i.ep);
                try w.print(", {d}", .{i.offset});
            },
            .setlocal => |i| {
                try w.print(" ", .{});
                try writeRef(w, ids, i.ep);
                try w.print(", {d}, ", .{i.offset});
                try writeRef(w, ids, i.value);
            },
            .get_global => |i| try w.print(" {s}", .{i.name}),
            .set_global => |i| {
                try w.print(" {s}, ", .{i.name});
                try writeRef(w, ids, i.value);
            },
            // Operand-only instructions render as their value inputs in order,
            // reflected off `inputIter` — same `<mnemonic>#<id>` refs, no per-op arm.
            else => {
                var it = insn.inputIter();
                var first = true;
                while (it.next()) |op| {
                    try w.print("{s}", .{if (first) " " else ", "});
                    first = false;
                    try writeRef(w, ids, op);
                }
            },
        }
        return buf.written();
    }

    /// Children are collected into the one document rather than printed after it, the
    /// way the text printers do it: two JSON values back to back are not a JSON
    /// document, and `functions` is already an array because the viewer expects a whole
    /// compilation per file. Order is root then depth-first, matching `ascii.print`.
    pub fn print(cfg: *Function, mem: std.mem.Allocator, w: *std.Io.Writer) !void {
        var arena = std.heap.ArenaAllocator.init(mem);
        defer arena.deinit();

        const a = arena.allocator();

        var funcs: std.ArrayList(Func) = .empty;
        try collectFunctions(cfg, a, &funcs);

        const doc = IonJSON{ .functions = funcs.items };

        try std.json.Stringify.value(doc, .{ .whitespace = .indent_2 }, w);
        try w.writeByte('\n');
    }

    fn collectFunctions(cfg: *Function, a: std.mem.Allocator, out: *std.ArrayList(Func)) !void {
        try out.append(a, .{
            .name = cfg.name,
            .passes = if (cfg.pass_log) |log| log.passes.items else try a.dupe(Pass, &.{.{
                .name = "CFG built",
                .mir = .{ .blocks = try buildMIRBlocks(cfg.blocks, a) },
            }}),
        });

        for (cfg.children) |child| try collectFunctions(child, a, out);
    }
};

test "a compile that records passes keeps the graph after each pass that changed it" {
    const Compiler = @import("../frontend/compiler.zig").Compiler;
    const mem = std.testing.allocator;
    const cfg = try Compiler.compileCFG(mem,
        \\ def f x
        \\   1 ? x : 2
        \\ end
    , "t.rb", .{ .record_passes = true });
    defer cfg.deinit();

    const passes = cfg.children[0].pass_log.?.passes.items;
    try std.testing.expectEqualStrings("built", passes[0].name);
    try std.testing.expectEqualStrings("0: fold types", passes[3].name);
    try std.testing.expectEqualStrings("0: clean", passes[4].name);
    // The fold leaves the dead arm for the clean to drop.
    try std.testing.expect(passes[4].mir.blocks.len < passes[3].mir.blocks.len);
    try std.testing.expect(cfg.pass_log != null);
}
