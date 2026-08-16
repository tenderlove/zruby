const std = @import("std");
const ir = @import("ir.zig");
const Insn = ir.InstructionListNode;
const BasicBlock = @import("basic_block.zig").BasicBlock;
const Function = @import("function.zig").Function;
const effect = @import("effect.zig");
const AbstractHeap = effect.AbstractHeap;

/// Maps an instruction to the memory access it produces. Owned by the `Scope`
/// during construction, then handed to the `Function`.
pub const Table = std.AutoHashMapUnmanaged(*Insn, *MemoryAccess);

pub const MemoryAccessKind = enum {
    /// Root memory state at function entry
    live_on_entry,
    /// An instruction that modifies memory / produces a new memory version
    def,
    /// An instruction that reads memory / consumes an existing memory version
    use,
    /// A join point merging memory versions from predecessor basic blocks
    phi,
};

pub const MemoryAccess = struct {
    id: usize,
    kind: MemoryAccessKind,
    /// The abstract heap this access reads or writes. For a `def` this is the
    /// instruction's (tracked) write heap and may span several leaves; for a
    /// `use` it is the read heap; for a `phi` it is the single leaf being
    /// merged.
    heap: AbstractHeap,
    block: *BasicBlock,
    insn: ?*Insn = null,

    /// Dependency link:
    /// - For `use`: points to the `def`, `phi`, or `live_on_entry` it reads from
    /// - For `def`: points to the previous memory version it clobbers (in the
    ///   first leaf of its write heap; the remaining leaves are updated in place)
    incoming: ?*MemoryAccess = null,

    /// For `phi`: predecessor memory versions in predecessor order
    phi_inputs: std.ArrayList(*MemoryAccess) = .empty,

    /// Forwarding alias (if a phi is simplified to a single version)
    alias: ?*MemoryAccess = null,

    pub fn resolve(self: *MemoryAccess) *MemoryAccess {
        var cur = self;
        while (cur.alias) |a| cur = a;
        var walker = self;
        while (walker.alias) |a| {
            walker.alias = cur;
            walker = a;
        }
        return cur;
    }

    pub fn isDef(self: *const MemoryAccess) bool {
        return self.kind == .def or self.kind == .live_on_entry;
    }

    pub fn isUse(self: *const MemoryAccess) bool {
        return self.kind == .use;
    }

    pub fn isPhi(self: *const MemoryAccess) bool {
        return self.kind == .phi;
    }
};

/// Forwarding pass that eliminates redundant `getlocal` instructions when an
/// earlier `setlocal` or `getlocal` loaded the same slot in the same memory
/// state. It only rewires `insn.alias`; the caller is responsible for
/// re-resolving operands (`Scope.resolveAllOperands`) and sweeping the now-dead
/// loads (DCE). Returns the number of loads forwarded.
pub fn eliminateRedundantLoads(blocks: []const *BasicBlock, memory_table: *const Table) usize {
    var eliminated_count: usize = 0;

    for (blocks) |bb| {
        var it = bb.instructionIter(.{ .direction = .forward });
        while (it.next()) |insn| {
            if (insn.alias != null) continue;

            switch (insn.data) {
                .getlocal => |get| {
                    const raw = memory_table.get(insn) orelse continue;
                    const access = raw.resolve();
                    const reaching_def = (access.incoming orelse continue).resolve();

                    if (reaching_def.insn) |def_insn| {
                        switch (def_insn.data) {
                            .setlocal => |set| {
                                // If setlocal wrote to the exact same ep & offset:
                                if (set.offset == get.offset and set.ep.resolve() == get.ep.resolve()) {
                                    insn.alias = set.value.resolve();
                                    eliminated_count += 1;
                                }
                            },
                            .getlocal => |earlier_get| {
                                // If an earlier getlocal read the same ep & offset from the same memory version:
                                if (earlier_get.offset == get.offset and earlier_get.ep.resolve() == get.ep.resolve()) {
                                    insn.alias = def_insn.resolve();
                                    eliminated_count += 1;
                                }
                            },
                            else => {},
                        }
                    }
                },
                else => {},
            }
        }
    }

    return eliminated_count;
}

// -------------------------------------------------------------------------
// Tests
// -------------------------------------------------------------------------

test "Scope: basic local variable store-load memory tracking" {
    const alloc = std.testing.allocator;
    const Scope = @import("scope.zig").Scope;

    const scope = try Scope.init(alloc, 0, "test", null, &.{});
    const ep = try scope.pushGetEp(0);
    const val1 = try scope.pushLoadi(42);
    try scope.pushSetLocal(ep, 0, val1);
    const read1 = try scope.pushGetLocal(ep, 0);
    _ = try scope.pushLeave(read1);
    try scope.sealBlock(scope.currentBlock());

    const f = try scope.cfg(alloc);
    defer f.deinit();

    const read_access = f.getMemoryAccess(read1);
    try std.testing.expect(read_access != null);
    try std.testing.expectEqual(MemoryAccessKind.use, read_access.?.kind);
    try std.testing.expectEqual(AbstractHeap.Locals.b, read_access.?.heap.b);

    const def_access = read_access.?.incoming.?.resolve();
    try std.testing.expectEqual(MemoryAccessKind.def, def_access.kind);
    try std.testing.expect(def_access.heap.includes(.Locals));
    try std.testing.expect(def_access.insn != null);
    try std.testing.expect(def_access.insn.?.data == .setlocal);
}

test "eliminateRedundantLoads: the pipeline forwards a store value to a later load" {
    const alloc = std.testing.allocator;
    const Scope = @import("scope.zig").Scope;

    const scope = try Scope.init(alloc, 0, "test", null, &.{});
    const ep = try scope.pushGetEp(0);
    const val = try scope.pushLoadi(99);
    try scope.pushSetLocal(ep, 0, val);
    const read = try scope.pushGetLocal(ep, 0);
    _ = try scope.pushLeave(read);
    try scope.sealBlock(scope.currentBlock());

    // `cfg` runs the simplify pipeline, which forwards the redundant load to the
    // stored value and then DCE-sweeps it — no explicit pass call needed.
    const f = try scope.cfg(alloc);
    defer f.deinit();

    try std.testing.expectEqual(val.resolve(), read.resolve());
}

test "Scope: memory phi constructed on-the-fly for diamond branches" {
    const alloc = std.testing.allocator;
    const Scope = @import("scope.zig").Scope;

    const scope = try Scope.init(alloc, 0, "test", null, &.{});
    const ep = try scope.pushGetEp(0);
    const cond_val = try scope.pushLoadTrue();

    const b_then = try scope.newBlock();
    const b_else = try scope.newBlock();
    const b_exit = try scope.newBlock();

    try scope.pushCond(cond_val, b_then, b_else);
    try scope.sealBlock(scope.currentBlock());

    // then writes slot 0
    scope.setCurrentBlock(b_then);
    const v1 = try scope.pushLoadi(100);
    try scope.pushSetLocal(ep, 0, v1);
    try scope.pushJump(b_exit);
    try scope.sealBlock(b_then);

    // else does not write
    scope.setCurrentBlock(b_else);
    try scope.pushJump(b_exit);
    try scope.sealBlock(b_else);

    // exit reads slot 0
    scope.setCurrentBlock(b_exit);
    const read = try scope.pushGetLocal(ep, 0);
    _ = try scope.pushLeave(read);
    try scope.sealBlock(b_exit);

    const f = try scope.cfg(alloc);
    defer f.deinit();

    const read_access = f.getMemoryAccess(read);
    try std.testing.expect(read_access != null);
    const phi = read_access.?.incoming.?.resolve();
    try std.testing.expectEqual(MemoryAccessKind.phi, phi.kind);
    try std.testing.expectEqual(@as(usize, 2), phi.phi_inputs.items.len);
}

test "Scope: loop header phi captures pre-loop and back-edge memory versions" {
    const alloc = std.testing.allocator;
    const Scope = @import("scope.zig").Scope;

    const scope = try Scope.init(alloc, 0, "test", null, &.{});
    const ep = try scope.pushGetEp(0);

    const b_header = try scope.newBlock();
    const b_body = try scope.newBlock();
    const b_exit = try scope.newBlock();

    try scope.pushJump(b_header);
    try scope.sealBlock(scope.currentBlock());

    // header
    scope.setCurrentBlock(b_header);
    const cond_val = try scope.pushLoadTrue();
    try scope.pushCond(cond_val, b_body, b_exit);

    // body
    scope.setCurrentBlock(b_body);
    const store_val = try scope.pushLoadi(77);
    try scope.pushSetLocal(ep, 0, store_val);
    try scope.pushJump(b_header);
    try scope.sealBlock(b_body);

    // seal header after all preds (entry + body) are known
    try scope.sealBlock(b_header);

    // exit reads slot 0
    scope.setCurrentBlock(b_exit);
    const exit_read = try scope.pushGetLocal(ep, 0);
    _ = try scope.pushLeave(exit_read);
    try scope.sealBlock(b_exit);

    const f = try scope.cfg(alloc);
    defer f.deinit();

    const read_access = f.getMemoryAccess(exit_read);
    try std.testing.expect(read_access != null);
    const exit_mem = read_access.?.incoming.?.resolve();
    try std.testing.expectEqual(MemoryAccessKind.phi, exit_mem.kind);
    try std.testing.expectEqual(@as(usize, 2), exit_mem.phi_inputs.items.len);
}

test "Scope: a call clobbers the env chain so loads do not forward across it" {
    const alloc = std.testing.allocator;
    const Scope = @import("scope.zig").Scope;

    const scope = try Scope.init(alloc, 0, "test", null, &.{});
    const ep = try scope.pushGetEp(0);
    const val = try scope.pushLoadi(1);
    try scope.pushSetLocal(ep, 0, val);

    // An opaque call (effect Any) clobbers Locals among other heaps.
    const recv = try scope.pushLoadi(0);
    _ = try scope.pushCall(recv, "foo", .empty);

    const read = try scope.pushGetLocal(ep, 0);
    _ = try scope.pushLeave(read);
    try scope.sealBlock(scope.currentBlock());

    const f = try scope.cfg(alloc);
    defer f.deinit();

    // The load's reaching def is the call, not the setlocal, so the pipeline must
    // NOT forward it: the getlocal survives unaliased.
    try std.testing.expectEqual(read, read.resolve());

    const read_access = f.getMemoryAccess(read).?;
    const reaching = read_access.incoming.?.resolve();
    try std.testing.expectEqual(MemoryAccessKind.def, reaching.kind);
    try std.testing.expect(reaching.insn.?.data == .call);
}

test "Scope: end-to-end Ruby compilation tracks memory effects across blocks" {
    const alloc = std.testing.allocator;
    const Globals = @import("../globals.zig").Globals;
    const function_mod = @import("function.zig");

    const globals = try Globals.init(alloc);
    defer globals.deinit(alloc);

    const cfg = try function_mod.compileScope(alloc, globals,
        \\ begin
        \\   x = 10
        \\   y = x + 5
        \\ rescue
        \\   y = 99
        \\ end
        \\ y
    );
    defer cfg.deinit();

    // Verify that memory table is populated with entries
    try std.testing.expect(cfg.memory_table.count() > 0);
}
