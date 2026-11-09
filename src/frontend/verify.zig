const std = @import("std");
const ir = @import("ir.zig");
const Insn = ir.InstructionListNode;
const BasicBlock = @import("basic_block.zig").BasicBlock;
const Function = @import("function.zig").Function;
const BitSet = std.DynamicBitSetUnmanaged;

pub const Error = error{ UninitializedEnvSlot, OutOfMemory };

/// What a failed check found, for the caller to report.
pub const Diagnostic = struct {
    block: u64 = 0,
    insn: u64 = 0,
    slot: u16 = 0,
    by_closure: bool = false,
};

pub fn envDefinitelyAssigned(mem: std.mem.Allocator, rpo: []const *BasicBlock, diag: *Diagnostic) Error!void {
    if (rpo.len == 0) return;

    var own: OwnEnv = .{ .mem = mem };
    defer own.memo.deinit(mem);

    const nslots = try slotCount(rpo, &own);
    if (nslots == 0) return;

    const in = try mem.alloc(BitSet, rpo.len);
    defer mem.free(in);
    const out = try mem.alloc(BitSet, rpo.len);
    defer mem.free(out);
    var built: usize = 0;
    defer for (in[0..built], out[0..built]) |*a, *b| {
        a.deinit(mem);
        b.deinit(mem);
    };
    for (in, out, 0..) |*a, *b, i| {
        // Optimistic start for a must-analysis: everything assigned, then narrowed.
        a.* = try BitSet.initFull(mem, nslots);
        b.* = BitSet.initFull(mem, nslots) catch |e| {
            a.deinit(mem);
            return e;
        };
        built = i + 1;
    }
    in[0].unsetAll();

    var scratch = try BitSet.initEmpty(mem, nslots);
    defer scratch.deinit(mem);

    var changed = true;
    while (changed) {
        changed = false;
        for (rpo, 0..) |bb, i| {
            if (i != 0) {
                scratch.setAll();
                var any = false;
                for (rpo, 0..) |from, j| {
                    for (from.allSuccessors()) |edge| {
                        if (edge.block != bb) continue;
                        any = true;
                        // A raise can leave a protected block before any of its stores.
                        scratch.setIntersection(if (edge.kind == .exception_handler) in[j] else out[j]);
                    }
                }
                if (any and !scratch.eql(in[i])) {
                    in[i].unsetAll();
                    in[i].setUnion(scratch);
                    changed = true;
                }
            }

            scratch.unsetAll();
            scratch.setUnion(in[i]);
            var it = bb.instructionIter(.{});
            while (it.next()) |insn| {
                if (insn.alias != null) continue;
                switch (insn.data) {
                    .setlocal => |x| if (try own.is(x.ep)) scratch.set(x.offset),
                    else => {},
                }
            }
            if (!scratch.eql(out[i])) {
                out[i].unsetAll();
                out[i].setUnion(scratch);
                changed = true;
            }
        }
    }

    var needs = try BitSet.initEmpty(mem, nslots);
    defer needs.deinit(mem);
    for (rpo, 0..) |bb, i| {
        scratch.unsetAll();
        scratch.setUnion(in[i]);
        var it = bb.instructionIter(.{});
        while (it.next()) |insn| {
            if (insn.alias != null) continue;
            switch (insn.data) {
                .setlocal => |x| if (try own.is(x.ep)) scratch.set(x.offset),
                .getlocal => |x| if (try own.is(x.ep) and !scratch.isSet(x.offset)) {
                    diag.* = .{ .block = bb.name, .insn = insn.id, .slot = x.offset };
                    return error.UninitializedEnvSlot;
                },
                // A lambda's env escaped before it was made, and stores after this
                // still land in the escaped env, so what it needs is due here.
                .makeblock => |m| if (isEscaped(m.ep) and try own.is(m.ep)) {
                    try checkClosure(mem, m.func, &scratch, &needs, bb, insn, diag);
                },
                else => {},
            }
            // A block over the live frame only runs once it is passed, and the spill
            // that feeds it sits between the two.
            if (blockOperand(insn)) |blk| {
                const made = blk.resolve();
                if (made.data == .makeblock and !isEscaped(made.data.makeblock.ep) and try own.is(made.data.makeblock.ep)) {
                    try checkClosure(mem, made.data.makeblock.func, &scratch, &needs, bb, insn, diag);
                }
            }
        }
    }
}

fn checkClosure(mem: std.mem.Allocator, func: *Function, assigned: *const BitSet, needs: *BitSet, bb: *BasicBlock, insn: *Insn, diag: *Diagnostic) Error!void {
    needs.unsetAll();
    try outerReads(mem, func, 1, needs);
    var it = needs.iterator(.{});
    while (it.next()) |slot| {
        if (assigned.isSet(slot)) continue;
        diag.* = .{ .block = bb.name, .insn = insn.id, .slot = @intCast(slot), .by_closure = true };
        return error.UninitializedEnvSlot;
    }
}

/// The env slots `func` reads `depth` frames out, including through its own closures.
pub fn outerReads(mem: std.mem.Allocator, func: *Function, depth: u16, into: *BitSet) Error!void {
    for (func.blocks) |bb| {
        var it = bb.instructionIter(.{});
        while (it.next()) |insn| {
            if (insn.alias != null) continue;
            switch (insn.data) {
                .getlocal => |x| {
                    const ep = x.ep.resolve();
                    if (ep.data == .get_ep and ep.data.get_ep.depth == depth and x.offset < into.bit_length) into.set(x.offset);
                },
                .makeblock => |m| try outerReads(mem, m.func, depth + 1, into),
                else => {},
            }
        }
    }
}

pub fn isEscaped(ep: *Insn) bool {
    return ep.resolve().data == .escape_env;
}

/// The block an instruction passes to a callee, for those that pass one.
pub fn blockOperand(insn: *Insn) ?*Insn {
    switch (insn.data) {
        inline else => |x| {
            const T = @TypeOf(x);
            if (@typeInfo(T) != .@"struct") return null;
            if (@hasField(T, "block") and @FieldType(T, "block") == ?*Insn) return x.block;
            return null;
        },
    }
}

/// Whether a value is this frame's own env: `get_ep 0`, the env it escaped to, or a
/// phi of those.
pub const OwnEnv = struct {
    mem: std.mem.Allocator,
    memo: std.AutoHashMapUnmanaged(*Insn, bool) = .empty,

    pub fn is(self: *OwnEnv, value: *Insn) error{OutOfMemory}!bool {
        const v = value.resolve();
        if (self.memo.get(v)) |known| return known;
        const answer = switch (v.data) {
            .get_ep => |e| e.depth == 0,
            .escape_env => |e| try self.is(e.cur),
            .phi => |p| blk: {
                // Optimistic for a loop's phi, which can reach itself.
                try self.memo.put(self.mem, v, true);
                for (p.params.items) |param| {
                    if (!try self.is(param)) break :blk false;
                }
                break :blk true;
            },
            else => false,
        };
        try self.memo.put(self.mem, v, answer);
        return answer;
    }
};

fn maxOuterRead(func: *Function, depth: u16) usize {
    var n: usize = 0;
    for (func.blocks) |bb| {
        var it = bb.instructionIter(.{});
        while (it.next()) |insn| {
            if (insn.alias != null) continue;
            switch (insn.data) {
                .getlocal => |x| {
                    const ep = x.ep.resolve();
                    if (ep.data == .get_ep and ep.data.get_ep.depth == depth) n = @max(n, x.offset + 1);
                },
                .makeblock => |m| n = @max(n, maxOuterRead(m.func, depth + 1)),
                else => {},
            }
        }
    }
    return n;
}

fn slotCount(rpo: []const *BasicBlock, own: *OwnEnv) Error!usize {
    var n: usize = 0;
    for (rpo) |bb| {
        var it = bb.instructionIter(.{});
        while (it.next()) |insn| {
            if (insn.alias != null) continue;
            switch (insn.data) {
                .getlocal => |x| if (try own.is(x.ep)) {
                    n = @max(n, x.offset + 1);
                },
                .setlocal => |x| if (try own.is(x.ep)) {
                    n = @max(n, x.offset + 1);
                },
                .makeblock => |m| n = @max(n, maxOuterRead(m.func, 1)),
                else => {},
            }
        }
    }
    return n;
}

const testing = std.testing;
const Scope = @import("scope.zig").Scope;

fn check(scope: *Scope, diag: *Diagnostic) Error!void {
    const rpo = try scope.reversePostOrder();
    defer rpo.deinit(testing.allocator);
    return envDefinitelyAssigned(testing.allocator, rpo.numbered.blocks, diag);
}

/// `if param; slot 0 = 1 [else; slot 0 = 2]; end; read slot 0`
fn diamond(store_in_else: bool) !*Scope {
    const scope = try Scope.init(testing.allocator, 0, "test", null, &.{});
    errdefer scope.deinit();
    const ep = try scope.pushGetEp(0);
    const flag = try scope.pushGetParam(1);
    const then_b = try scope.newBlock();
    const else_b = try scope.newBlock();
    const exit_b = try scope.newBlock();
    try scope.pushCond(flag, then_b, else_b);
    try scope.sealBlock(scope.currentBlock());

    scope.setCurrentBlock(then_b);
    try scope.pushSetLocal(ep, 0, try scope.pushLoadi(1));
    try scope.pushJump(exit_b);
    try scope.sealBlock(then_b);

    scope.setCurrentBlock(else_b);
    if (store_in_else) try scope.pushSetLocal(ep, 0, try scope.pushLoadi(2));
    try scope.pushJump(exit_b);
    try scope.sealBlock(else_b);

    scope.setCurrentBlock(exit_b);
    _ = try scope.pushLeave(try scope.pushGetLocal(ep, 0));
    try scope.sealBlock(exit_b);
    return scope;
}

test "a read of an env slot only one side of a branch stored is caught" {
    const scope = try diamond(false);
    defer scope.deinit();
    var diag: Diagnostic = .{};
    try testing.expectError(error.UninitializedEnvSlot, check(scope, &diag));
    try testing.expectEqual(@as(u16, 0), diag.slot);
    try testing.expect(!diag.by_closure);
}

test "a slot both sides of a branch store is assigned at the merge" {
    const scope = try diamond(true);
    defer scope.deinit();
    var diag: Diagnostic = .{};
    try check(scope, &diag);
}

test "a loop header cannot count on a store in the loop body" {
    const scope = try Scope.init(testing.allocator, 0, "test", null, &.{});
    defer scope.deinit();
    const ep = try scope.pushGetEp(0);
    const header = try scope.newBlock();
    const body = try scope.newBlock();
    const exit_b = try scope.newBlock();
    try scope.pushJump(header);
    try scope.sealBlock(scope.currentBlock());

    // The first time through, nothing has stored slot 0 yet.
    scope.setCurrentBlock(header);
    const read = try scope.pushGetLocal(ep, 0);
    try scope.pushCond(read, body, exit_b);

    scope.setCurrentBlock(body);
    try scope.pushSetLocal(ep, 0, try scope.pushLoadi(7));
    try scope.pushJump(header);
    try scope.sealBlock(body);
    try scope.sealBlock(header);

    scope.setCurrentBlock(exit_b);
    _ = try scope.pushLeave(try scope.pushLoadNil());
    try scope.sealBlock(exit_b);

    var diag: Diagnostic = .{};
    try testing.expectError(error.UninitializedEnvSlot, check(scope, &diag));
}

test "a landing pad cannot count on a store in the block it protects" {
    const scope = try Scope.init(testing.allocator, 0, "test", null, &.{});
    defer scope.deinit();
    const ep = try scope.pushGetEp(0);
    const protected = try scope.newBlock();
    const pad = try scope.newBlock();
    const exit_b = try scope.newBlock();
    try scope.pushJump(protected);
    try scope.sealBlock(scope.currentBlock());

    // A raise can leave `protected` before its store.
    scope.setCurrentBlock(protected);
    protected.handler = pad;
    _ = try scope.pushCall(try scope.pushLoadNil(), "may_raise", &.{});
    try scope.pushSetLocal(ep, 0, try scope.pushLoadi(1));
    try scope.pushJump(exit_b);
    try scope.sealBlock(protected);

    scope.setCurrentBlock(pad);
    _ = try scope.pushLeave(try scope.pushGetLocal(ep, 0));
    try scope.sealBlock(pad);

    scope.setCurrentBlock(exit_b);
    _ = try scope.pushLeave(try scope.pushLoadNil());
    try scope.sealBlock(exit_b);

    var diag: Diagnostic = .{};
    try testing.expectError(error.UninitializedEnvSlot, check(scope, &diag));
}

/// A block reading its creator's slot 0, passed to a call with the slot stored
/// first or not.
fn passBlock(store_first: bool) !*Scope {
    const child = try Scope.init(testing.allocator, 1, "block", null, &.{});
    const outer = try child.pushGetEp(1);
    _ = try child.pushLeave(try child.pushGetLocal(outer, 0));
    try child.sealBlock(child.currentBlock());
    const func = try child.cfg(testing.allocator);

    const scope = try Scope.init(testing.allocator, 0, "test", null, &.{});
    errdefer scope.deinit();
    const ep = try scope.pushGetEp(0);
    const nil = try scope.pushLoadNil();
    const blk = try scope.pushMakeBlock(nil, nil, ep, func);
    if (store_first) try scope.pushSetLocal(ep, 0, try scope.pushLoadi(1));
    _ = try scope.pushLeave(try scope.pushCallWithBlock(nil, "yo", &.{}, blk, .{}));
    try scope.sealBlock(scope.currentBlock());
    return scope;
}

test "a block is checked against the slots it reads where it is passed, not where it is made" {
    {
        const scope = try passBlock(false);
        defer scope.deinit();
        var diag: Diagnostic = .{};
        try testing.expectError(error.UninitializedEnvSlot, check(scope, &diag));
        try testing.expect(diag.by_closure);
    }
    {
        const scope = try passBlock(true);
        defer scope.deinit();
        var diag: Diagnostic = .{};
        try check(scope, &diag);
    }
}
