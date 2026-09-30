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
    return insn.data == .new_hash or insn.data == .new_array;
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
    pub fn isDeadStore(self: *const Analysis, store: *Insn) bool {
        const heap = self.heapOf(switch (store.data) {
            .aset => |x| x.recv,
            .hset => |x| x.recv,
            else => unreachable,
        });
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
                // The key and value flow into the object, so they escape through it.
                .aset => |x| {
                    try a.spill(mem, x.key);
                    try a.spill(mem, x.value);
                },
                .hset => |x| {
                    try a.spill(mem, x.key);
                    try a.spill(mem, x.value);
                    // Hashing a key we can't vouch for would hand it the receiver.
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
            if (insn.data != .aset and insn.data != .hset) continue;
            if (analysis.isDeadStore(insn)) {
                bb.removeInstruction(mem, insn);
                removed += 1;
            }
        }
    }

    return removed;
}

const function_mod = @import("function.zig");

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

    const cfg = try function_mod.compileScope(alloc, "test",
        \\ {"foo" => 123}
        \\ nil
    );
    defer cfg.deinit();

    // The hash never escapes and is never read, so the store, the allocation and
    // the values that fed them are all gone.
    try std.testing.expectEqual(0, countInsn(cfg, .hset));
    try std.testing.expectEqual(0, countInsn(cfg, .new_hash));
}

test "an escaping hash keeps its store" {
    const alloc = std.testing.allocator;

    // The hash is the scope's result, so it flows out through `leave` — it must
    // survive.
    const cfg = try function_mod.compileScope(alloc, "test",
        \\ {"foo" => 123}
    );
    defer cfg.deinit();

    try std.testing.expectEqual(1, countInsn(cfg, .new_hash));
    try std.testing.expectEqual(1, countInsn(cfg, .hset));
}

test "per-site: a dead hash and an escaping hash in one scope are distinguished" {
    const alloc = std.testing.allocator;

    // First hash is discarded (dead); second is the scope result (escapes). Only
    // the second survives — the two allocations own distinct heaps.
    const cfg = try function_mod.compileScope(alloc, "test",
        \\ {"a" => 1}
        \\ {"b" => 2}
    );
    defer cfg.deinit();

    try std.testing.expectEqual(1, countInsn(cfg, .new_hash));
    try std.testing.expectEqual(1, countInsn(cfg, .hset));
}

test "a hash with a non-literal key is built via an opaque call, not hset" {
    const alloc = std.testing.allocator;

    // The key is a call result, not a literal, so inserting it might run a
    // user-defined `hash`/`eql?`. The compiler emits `[]=` (an opaque call)
    // rather than a pure `hset`, so there is no dead store to eliminate — and
    // the hash escapes into the call, so the allocation survives too.
    const cfg = try function_mod.compileScope(alloc, "test",
        \\ {1 + 2 => 123}
        \\ nil
    );
    defer cfg.deinit();

    try std.testing.expectEqual(0, countInsn(cfg, .hset));
    try std.testing.expectEqual(1, countInsn(cfg, .new_hash));
}
