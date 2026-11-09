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
    /// The heap each instruction refers to, by `insn.id`: an allocation site's
    /// own, `world` for everything else.
    points_to: []HeapId,
    /// Heaps that have escaped (been spilled to the outside). `world` is always
    /// considered escaped.
    escaped: std.DynamicBitSetUnmanaged,

    pub fn deinit(self: *Analysis, mem: std.mem.Allocator) void {
        mem.free(self.points_to);
        self.escaped.deinit(mem);
    }

    pub fn heapOf(self: *const Analysis, value: *Insn) HeapId {
        return self.points_to[value.resolve().id];
    }

    fn spill(self: *Analysis, value: *Insn) void {
        self.escaped.set(self.heapOf(value));
    }

    /// True if this store writes a private, un-escaped heap — so nothing can
    /// observe it and it may be removed.
    pub fn isDeadStore(self: *const Analysis, store: *Insn) bool {
        const heap = self.heapOf(switch (store.data) {
            .aset => |x| x.recv,
            .hset => |x| x.recv,
            else => unreachable,
        });
        return heap != world and !self.escaped.isSet(heap);
    }
};

/// Assign a private heap to every allocation site, then propagate escapes.
/// `insn_count` bounds the instruction ids.
pub fn analyze(mem: std.mem.Allocator, blocks: []const *BasicBlock, insn_count: u64) !Analysis {
    const points_to = try mem.alloc(HeapId, insn_count);
    errdefer mem.free(points_to);
    @memset(points_to, world);

    var next: HeapId = world + 1;
    for (blocks) |bb| {
        var it = bb.instructionIter(.{});
        while (it.next()) |insn| {
            if (isAllocationSite(insn)) {
                points_to[insn.id] = next;
                next += 1;
            }
        }
    }

    var a: Analysis = .{ .points_to = points_to, .escaped = try .initEmpty(mem, next) };

    for (blocks) |bb| {
        var it = bb.instructionIter(.{});
        while (it.next()) |insn| {
            switch (insn.data) {
                // The key and value flow into the object, so they escape through it.
                .aset => |x| {
                    a.spill(x.key);
                    a.spill(x.value);
                },
                .hset => |x| {
                    a.spill(x.key);
                    a.spill(x.value);
                    // Hashing a key we can't vouch for would hand it the receiver.
                    if (!isSafeHashKey(x.key.resolve())) a.spill(x.recv);
                },
                else => {
                    var ops = insn.data.inputIter();
                    while (ops.next()) |op| a.spill(op);
                },
            }
        }
    }

    return a;
}

/// Drop stores into private, un-escaped heaps: they are unobservable. Returns
/// the number removed; the caller's DCE then reclaims the orphaned allocations
/// and everything that only fed them.
pub fn eliminateDeadStores(mem: std.mem.Allocator, blocks: []const *BasicBlock, insn_count: u64) !usize {
    var has_alloc = false;
    var has_store = false;
    for (blocks) |bb| {
        var it = bb.instructionIter(.{});
        while (it.next()) |insn| {
            if (isAllocationSite(insn)) has_alloc = true;
            if (insn.data == .aset or insn.data == .hset) has_store = true;
            if (has_alloc and has_store) break;
        }
        if (has_alloc and has_store) break;
    }
    if (!has_alloc or !has_store) return 0;

    var analysis = try analyze(mem, blocks, insn_count);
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
