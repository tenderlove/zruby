//! Per-allocation-site heaps (memory tokens)

const std = @import("std");
const ir = @import("ir.zig");
const Insn = ir.InstructionListNode;
const BasicBlock = @import("basic_block.zig").BasicBlock;

pub const HeapId = usize;

/// The shared heap for everything not pinned to a single allocation site
/// (params, call results, phis of allocations, and any escaped object).
pub const world: HeapId = 0;

/// Instructions that allocate a fresh, mutable container we can reason about.
/// (Strings/blocks also allocate but have no modeled stores to elide.)
pub fn isAllocationSite(insn: *Insn) bool {
    return insn.data == .new_hash;
}

/// A hash key whose insertion cannot run user code.
pub fn isSafeHashKey(insn: *Insn) bool {
    return switch (insn.data) {
        .loadi, .loadsym, .loadstr, .loadnil, .loadtrue, .loadfalse => true,
        else => false,
    };
}

pub const Analysis = struct {
    /// Allocation instruction => the private heap it owns.
    points_to: std.AutoHashMapUnmanaged(*Insn, HeapId) = .empty,
    /// Heaps that have escaped (been spilled to the outside). `world` is always
    /// considered escaped.
    escaped: std.AutoHashMapUnmanaged(HeapId, void) = .empty,

    pub fn deinit(self: *Analysis, mem: std.mem.Allocator) void {
        self.points_to.deinit(mem);
        self.escaped.deinit(mem);
    }

    /// Which heap the value refers to. Only allocation sites have a private
    /// heap; everything else is `world`.
    pub fn heapOf(self: *const Analysis, value: *Insn) HeapId {
        return self.points_to.get(value.resolve()) orelse world;
    }

    fn spill(self: *Analysis, mem: std.mem.Allocator, value: *Insn) !void {
        try self.escaped.put(mem, self.heapOf(value), {});
    }

    /// True if this store writes a private, un-escaped heap — so nothing can
    /// observe it and it may be removed.
    pub fn isDeadStore(self: *const Analysis, aset: *Insn) bool {
        const heap = self.heapOf(aset.data.aset.recv);
        return heap != world and !self.escaped.contains(heap);
    }
};

/// Assign a private heap to every allocation site, then propagate escapes.
pub fn analyze(mem: std.mem.Allocator, blocks: []const *BasicBlock) !Analysis {
    var a: Analysis = .{};
    errdefer a.deinit(mem);

    var next: HeapId = world + 1;
    for (blocks) |bb| {
        var it = bb.instructionIter(.{});
        while (it.next()) |insn| {
            if (isAllocationSite(insn)) {
                try a.points_to.put(mem, insn, next);
                next += 1;
            }
        }
    }

    for (blocks) |bb| {
        var it = bb.instructionIter(.{});
        while (it.next()) |insn| {
            switch (insn.data) {
                .aset => |x| {
                    // The key and value flow into the object, so they escape
                    // through it; the receiver escapes only if we cannot vouch
                    // for the key's hashing.
                    try a.spill(mem, x.key);
                    try a.spill(mem, x.value);
                    if (!isSafeHashKey(x.key.resolve())) try a.spill(mem, x.recv);
                },
                else => {
                    var ops = insn.data.inputIter();
                    while (ops.next()) |op| try a.spill(mem, op);
                },
            }
        }
    }

    return a;
}

/// Drop stores into private, un-escaped heaps: they are unobservable. Returns
/// the number removed; the caller's DCE then reclaims the orphaned allocations
/// and everything that only fed them.
pub fn eliminateDeadStores(mem: std.mem.Allocator, blocks: []const *BasicBlock) !usize {
    var analysis = try analyze(mem, blocks);
    defer analysis.deinit(mem);

    var removed: usize = 0;
    for (blocks) |bb| {
        var it = bb.instructionIter(.{});
        while (it.next()) |insn| {
            if (insn.data != .aset) continue;
            if (analysis.isDeadStore(insn)) {
                bb.removeInstruction(mem, insn);
                removed += 1;
            }
        }
    }

    return removed;
}

const function_mod = @import("function.zig");
const Globals = @import("../globals.zig").Globals;

fn countInsn(cfg: *function_mod.Function, name: ir.InstructionName) usize {
    var n: usize = 0;
    for (cfg.blocks) |bb| {
        var it = bb.instructionIter(.{});
        while (it.next()) |insn| {
            if (@as(ir.InstructionName, insn.data) == name) n += 1;
        }
    }
    return n;
}

test "a dead hash literal with literal keys is eliminated entirely" {
    const alloc = std.testing.allocator;
    const globals = try Globals.init(alloc);
    defer globals.deinit(alloc);

    const cfg = try function_mod.compileScope(alloc, globals,
        \\ {"foo" => 123}
        \\ nil
    );
    defer cfg.deinit();

    // The hash never escapes and is never read, so the store, the allocation and
    // the values that fed them are all gone.
    try std.testing.expectEqual(@as(usize, 0), countInsn(cfg, .aset));
    try std.testing.expectEqual(@as(usize, 0), countInsn(cfg, .new_hash));
}

test "an escaping hash keeps its store" {
    const alloc = std.testing.allocator;
    const globals = try Globals.init(alloc);
    defer globals.deinit(alloc);

    // The hash is the scope's result, so it flows out through `leave` — it must
    // survive.
    const cfg = try function_mod.compileScope(alloc, globals,
        \\ {"foo" => 123}
    );
    defer cfg.deinit();

    try std.testing.expectEqual(@as(usize, 1), countInsn(cfg, .new_hash));
    try std.testing.expectEqual(@as(usize, 1), countInsn(cfg, .aset));
}

test "per-site: a dead hash and an escaping hash in one scope are distinguished" {
    const alloc = std.testing.allocator;
    const globals = try Globals.init(alloc);
    defer globals.deinit(alloc);

    // First hash is discarded (dead); second is the scope result (escapes). Only
    // the second survives — the two allocations own distinct heaps.
    const cfg = try function_mod.compileScope(alloc, globals,
        \\ {"a" => 1}
        \\ {"b" => 2}
    );
    defer cfg.deinit();

    try std.testing.expectEqual(@as(usize, 1), countInsn(cfg, .new_hash));
    try std.testing.expectEqual(@as(usize, 1), countInsn(cfg, .aset));
}

test "a dead hash with a non-literal key is kept (key hash may run user code)" {
    const alloc = std.testing.allocator;
    const globals = try Globals.init(alloc);
    defer globals.deinit(alloc);

    // The key is a call result, not a literal, so inserting it might run a
    // user-defined `hash`/`eql?`. The store must survive.
    const cfg = try function_mod.compileScope(alloc, globals,
        \\ {1 + 2 => 123}
        \\ nil
    );
    defer cfg.deinit();

    try std.testing.expectEqual(@as(usize, 1), countInsn(cfg, .new_hash));
    try std.testing.expectEqual(@as(usize, 1), countInsn(cfg, .aset));
}
