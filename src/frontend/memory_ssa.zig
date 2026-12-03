const std = @import("std");
const ir = @import("ir.zig");
const Insn = ir.InstructionListNode;
const BasicBlock = @import("basic_block.zig").BasicBlock;
const Numbered = @import("basic_block.zig").Numbered;
const effect = @import("effect.zig");
const DominatorTree = @import("dominators.zig").DominatorTree;
const AbstractHeap = effect.AbstractHeap;
const TrackedHeap = effect.TrackedHeap;

/// Each instruction's memory access, by `insn.id`.
pub const Table = []?*MemoryAccess;

/// A function's MemorySSA: the table and every access it reaches, freed together.
pub const MemorySsa = struct {
    arena: std.heap.ArenaAllocator,
    table: Table,

    pub fn deinit(self: *MemorySsa) void {
        self.arena.deinit();
    }

    pub fn accessFor(self: *const MemorySsa, insn: *Insn) ?*MemoryAccess {
        const acc = self.table[insn.id] orelse return null;
        return acc.resolve();
    }
};

pub const MemoryAccessKind = enum {
    live_on_entry,
    def,
    use,
    phi,
};

/// Build MemorySSA over a finished CFG with Braun et al.'s algorithm: record
/// effects in RPO, seal a block once all its predecessors are filled.
/// `rpo[0]` is the entry block, and `insn_count` bounds the instruction ids.
pub fn build(gpa: std.mem.Allocator, order: Numbered, insn_count: u64) !MemorySsa {
    var result_arena = std.heap.ArenaAllocator.init(gpa);
    errdefer result_arena.deinit();
    const arena = result_arena.allocator();

    var b: Builder = try .init(gpa, arena, order);
    defer b.deinit();
    b.memory_table = try arena.alloc(?*MemoryAccess, insn_count);
    @memset(b.memory_table, null);

    for (order.blocks) |block| {
        var it = block.instructionIter(.{});
        while (it.next()) |insn| {
            if (insn.alias != null) continue; // forwarded or dead, no effect left
            try b.recordEffect(arena, block, insn);
        }
        b.filled.set(b.slot(block));
        // A loop header seals only once its latch is filled.
        for (block.successors()) |s| {
            const succ = s orelse continue;
            if (!b.sealed.isSet(b.slot(succ)) and b.allPredsFilled(succ)) try b.sealBlock(arena, succ);
        }
    }
    return .{ .arena = result_arena, .table = b.takeTable() };
}

const Builder = struct {
    /// Owns the scratch maps; everything that outlives `build` goes in its arena.
    gpa: std.mem.Allocator,

    order: Numbered,
    next_mem_id: usize = 0,
    entry_mem: [TrackedHeap.count]*MemoryAccess = undefined,
    // The rest are indexed by `slot`.
    currentMem: [TrackedHeap.count][]?*MemoryAccess = @splat(&.{}),
    incomplete_mem_phis: [][TrackedHeap.count]?*MemoryAccess = &.{},
    memory_table: Table = &.{},
    sealed: std.DynamicBitSetUnmanaged = .{},
    filled: std.DynamicBitSetUnmanaged = .{},

    fn init(gpa: std.mem.Allocator, arena: std.mem.Allocator, order: Numbered) !Builder {
        var self: Builder = .{ .gpa = gpa, .order = order };
        errdefer self.deinit();

        const n = order.len();
        self.sealed = try .initEmpty(gpa, n);
        self.filled = try .initEmpty(gpa, n);
        inline for (0..TrackedHeap.count) |i| {
            self.currentMem[i] = try gpa.alloc(?*MemoryAccess, n);
            @memset(self.currentMem[i], null);
        }
        self.incomplete_mem_phis = try gpa.alloc([TrackedHeap.count]?*MemoryAccess, n);
        @memset(self.incomplete_mem_phis, @splat(null));

        // The entry and exception handlers have no predecessors to wait for.
        for (order.blocks, 0..) |block, i| {
            if (block.entry or block.predecessors.items.len == 0) self.sealed.set(i);
        }

        const entry_block = order.blocks[0];
        inline for (0..TrackedHeap.count) |i| {
            const leaf: TrackedHeap = @fromBackingInt(@intCast(i));
            const entry_access = try self.createMemoryAccess(arena, .live_on_entry, leaf.asHeap(), entry_block, null, null);
            self.entry_mem[i] = entry_access;
            self.currentMem[i][0] = entry_access;
        }
        return self;
    }

    /// Frees the scratch tables. The table lives in the result arena.
    fn deinit(self: *Builder) void {
        self.gpa.free(self.incomplete_mem_phis);
        inline for (0..TrackedHeap.count) |i| self.gpa.free(self.currentMem[i]);
        self.sealed.deinit(self.gpa);
        self.filled.deinit(self.gpa);
    }

    /// Every block reached here is in `order`: the walk starts there, and a
    /// reachable block's predecessors are reachable.
    fn slot(self: *const Builder, block: *const BasicBlock) usize {
        return self.order.indexOf(block) orelse unreachable;
    }

    fn takeTable(self: *Builder) Table {
        if (std.debug.runtime_safety) {
            for (self.incomplete_mem_phis) |phis| for (phis) |p| std.debug.assert(p == null);
        }
        return self.memory_table;
    }

    fn allPredsFilled(self: *const Builder, block: *BasicBlock) bool {
        for (block.predecessors.items) |pred| {
            if (!self.filled.isSet(self.slot(pred))) return false;
        }
        return true;
    }

    fn createMemoryAccess(self: *Builder, mem: std.mem.Allocator, kind: MemoryAccessKind, heap: AbstractHeap, block: *BasicBlock, insn: ?*Insn, incoming: ?*MemoryAccess) !*MemoryAccess {
        const access = try mem.create(MemoryAccess);
        access.* = .{
            .id = self.next_mem_id,
            .kind = kind,
            .heap = heap,
            .block = block,
            .insn = insn,
            .incoming = incoming,
            .phi_inputs = .empty,
        };
        self.next_mem_id += 1;
        return access;
    }

    fn record(self: *Builder, insn: *Insn, access: *MemoryAccess) void {
        std.debug.assert(self.memory_table[insn.id] == null);
        self.memory_table[insn.id] = access;
    }

    /// Record `insn`'s memory effect as the next thing that happens in `block`.
    fn recordEffect(self: *Builder, mem: std.mem.Allocator, block: *BasicBlock, insn: *Insn) !void {
        const eff = insn.data.effectsOf();
        const tracked = AbstractHeap.Memory.unionWith(.Self);
        const writes = eff.write.intersect(tracked);
        const reads = eff.read.intersect(tracked);

        if (!writes.isEmpty()) {
            const access = try self.createMemoryAccess(mem, .def, writes, block, insn, null);
            inline for (0..TrackedHeap.count) |i| {
                const leaf: TrackedHeap = @fromBackingInt(@intCast(i));
                if (writes.overlaps(leaf.asHeap())) {
                    const prev = try self.readMemory(mem, leaf, block);
                    // The first written leaf supplies the clobbered predecessor;
                    // the rest simply take on this def as their new version.
                    if (access.incoming == null) access.incoming = prev;
                    try self.writeMemory(leaf, block, access);
                }
            }
            self.record(insn, access);
        } else if (!reads.isEmpty()) {
            inline for (0..TrackedHeap.count) |i| {
                const leaf: TrackedHeap = @fromBackingInt(@intCast(i));
                if (reads.overlaps(leaf.asHeap())) {
                    const cur = try self.readMemory(mem, leaf, block);
                    const access = try self.createMemoryAccess(mem, .use, reads, block, insn, cur);
                    self.record(insn, access);
                    return; // one access per instruction
                }
            }
        }
    }

    /// Fill in the phis read while `block` was open.
    fn sealBlock(self: *Builder, mem: std.mem.Allocator, block: *BasicBlock) !void {
        const at = self.slot(block);
        self.sealed.set(at);
        const pending = self.incomplete_mem_phis[at];
        self.incomplete_mem_phis[at] = @splat(null);
        inline for (0..TrackedHeap.count) |i| {
            if (pending[i]) |phi| {
                const leaf: TrackedHeap = @fromBackingInt(@intCast(i));
                _ = try self.addMemoryPhiOperands(mem, leaf, block, phi);
            }
        }
    }

    fn newMemoryPhi(self: *Builder, mem: std.mem.Allocator, leaf: TrackedHeap, block: *BasicBlock) !*MemoryAccess {
        return try self.createMemoryAccess(mem, .phi, leaf.asHeap(), block, null, null);
    }

    fn writeMemory(self: *Builder, leaf: TrackedHeap, block: *BasicBlock, access: *MemoryAccess) !void {
        self.currentMem[@backingInt(leaf)][self.slot(block)] = access;
    }

    // An explicit error set: an inferred one cannot close over its own recursion.
    fn readMemory(self: *Builder, mem: std.mem.Allocator, leaf: TrackedHeap, block: *BasicBlock) !*MemoryAccess {
        if (self.currentMem[@backingInt(leaf)][self.slot(block)]) |v| {
            return v.resolve();
        }
        return try self.readMemoryRecursive(mem, leaf, block);
    }

    fn readMemoryRecursive(self: *Builder, mem: std.mem.Allocator, leaf: TrackedHeap, block: *BasicBlock) error{OutOfMemory}!*MemoryAccess {
        var val: *MemoryAccess = undefined;

        if (!self.sealed.isSet(self.slot(block))) {
            val = try self.newMemoryPhi(mem, leaf, block);
            self.incomplete_mem_phis[self.slot(block)][@backingInt(leaf)] = val;
        } else if (block.predecessors.items.len == 1) {
            val = try self.readMemory(mem, leaf, block.predecessors.items[0]);
        } else if (block.predecessors.items.len == 0) {
            // No CFG predecessors and not the entry block means an exception
            // handler: `predecessors` only records jump/cond edges, so control
            // arrives here from an unmodeled point inside the protected region and
            // the memory state is whatever that region left. An opaque def (no
            // instruction) says exactly that, and keeps the version distinct from
            // every version on the normal path — reusing `entry_mem` would claim
            // the handler sees function-entry memory, which is a lie a forwarding
            // pass would act on.
            val = if (block.entry)
                self.entry_mem[@backingInt(leaf)]
            else
                try self.createMemoryAccess(mem, .def, leaf.asHeap(), block, null, self.entry_mem[@backingInt(leaf)]);
        } else {
            val = try self.newMemoryPhi(mem, leaf, block);
            try self.writeMemory(leaf, block, val);
            val = try self.addMemoryPhiOperands(mem, leaf, block, val);
        }

        try self.writeMemory(leaf, block, val);
        return val;
    }

    fn addMemoryPhiOperands(self: *Builder, mem: std.mem.Allocator, leaf: TrackedHeap, block: *BasicBlock, phi: *MemoryAccess) !*MemoryAccess {
        for (block.predecessors.items) |pred| {
            const operand = try self.readMemory(mem, leaf, pred);
            try phi.phi_inputs.append(mem, operand.resolve());
        }
        return try tryRemoveTrivialMemoryPhi(phi);
    }

    fn tryRemoveTrivialMemoryPhi(phi: *MemoryAccess) !*MemoryAccess {
        var same: ?*MemoryAccess = null;
        for (phi.phi_inputs.items) |raw_op| {
            const op = raw_op.resolve();
            if (op == same or op == phi) continue;
            if (same != null) return phi;
            same = op;
        }
        const target = same orelse return phi;
        if (target != phi) phi.alias = target;
        return target;
    }
};

pub const MemoryAccess = struct {
    id: usize,
    kind: MemoryAccessKind,
    heap: AbstractHeap,
    block: *BasicBlock,
    insn: ?*Insn = null,

    incoming: ?*MemoryAccess = null,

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

/// The object an ivar hangs off.
const IvarBase = union(enum) {
    self,
    object: *Insn,

    /// The frame's `self` however the instruction named it, or the value behind any guards.
    fn canonical(base: IvarBase) IvarBase {
        const obj = switch (base) {
            .self => return .self,
            .object => |o| o.object(),
        };
        return if (obj.data == .loadself) .self else .{ .object = obj };
    }
};

/// A location in memory a load can read or a store can write.
///
/// Two addresses that do not `mayAlias` are provably different storage
pub const Address = union(enum) {
    local: struct { ep: *Insn, offset: u16 },
    ivar: struct { base: IvarBase, name: []const u8 },
    global: struct { name: []const u8 },
    self,

    /// Whether these two might name the same storage. Note what is *not* provable:
    /// the same ivar name on two different SSA receivers may well be one object, so
    /// only differing names disprove aliasing.
    pub fn mayAlias(self: Address, other: Address) bool {
        return switch (self) {
            // Slot i and slot j are different slots whether or not the frames are.
            .local => |a| other == .local and a.offset == other.local.offset,
            .ivar => |a| other == .ivar and std.mem.eql(u8, a.name, other.ivar.name),
            .global => |a| other == .global and std.mem.eql(u8, a.name, other.global.name),
            .self => other == .self,
        };
    }

    /// The same slot, provably: same name or offset *and* the same SSA value for the
    /// object it hangs off. One SSA value is one runtime value, so this is identity.
    pub fn eql(self: Address, other: Address) bool {
        return switch (self) {
            .local => |a| other == .local and
                a.offset == other.local.offset and
                a.ep.resolve() == other.local.ep.resolve(),
            .ivar => |a| other == .ivar and
                std.meta.eql(a.base.canonical(), other.ivar.base.canonical()) and
                std.mem.eql(u8, a.name, other.ivar.name),
            .global => |a| other == .global and std.mem.eql(u8, a.name, other.global.name),
            .self => other == .self,
        };
    }

    fn hashInto(self: Address, h: *std.hash.Wyhash) void {
        h.update(std.mem.asBytes(&@backingInt(self)));
        switch (self) {
            .local => |a| {
                const ep = a.ep.resolve();
                h.update(std.mem.asBytes(&ep));
                h.update(std.mem.asBytes(&a.offset));
            },
            .ivar => |a| {
                switch (a.base.canonical()) {
                    .self => {},
                    .object => |obj| h.update(std.mem.asBytes(&obj)),
                }
                h.update(a.name);
            },
            .global => |a| h.update(a.name),
            .self => {},
        }
    }
};

/// The address this instruction reads, if it is a load we can reason about.
/// Unrecognized reads simply do not get optimized, so this needs no `else` guard.
fn loadAddress(insn: *Insn) ?Address {
    return switch (insn.data) {
        .getlocal => |x| .{ .local = .{ .ep = x.ep, .offset = x.offset } },
        .getiv => |x| .{ .ivar = .{ .base = .{ .object = x.recv }, .name = x.name } },
        .getselfiv => |x| .{ .ivar = .{ .base = .self, .name = x.name } },
        .get_global => |x| .{ .global = .{ .name = x.name } },
        .loadself => .self,
        else => null,
    };
}

/// What a store instruction writes.
const StoreTarget = union(enum) {
    slot: Address,
    element,
};

/// What this instruction stores, or null when it is not a store we model. The
/// arms are exhaustive on purpose: a new store-like opcode should force a
/// conscious classification here rather than silently read as "not a store".
fn storeTarget(insn: *Insn) ?StoreTarget {
    return switch (insn.data) {
        .setlocal => |x| .{ .slot = .{ .local = .{ .ep = x.ep, .offset = x.offset } } },
        .setiv => |x| .{ .slot = .{ .ivar = .{ .base = .{ .object = x.recv }, .name = x.name } } },
        .setselfiv => |x| .{ .slot = .{ .ivar = .{ .base = .self, .name = x.name } } },
        .setclassiv => |x| .{ .slot = .{ .ivar = .{ .base = .{ .object = x.recv }, .name = x.name } } },
        .set_global => |x| .{ .slot = .{ .global = .{ .name = x.name } } },
        .aset, .hset => .element,

        .alen,
        .aget,
        .hget,
        .cset,
        .cget,
        .defined,
        .call,
        .callself,
        .invokeblock,
        .invokebuiltin,
        .define_method,
        .definesmethod,
        .define_module,
        .define_class,
        .define_sclass,
        .set_constant,
        .get_constant,
        .getexception,
        .setexception,
        .makeblock,
        .escape_env,
        .escape_block,
        .checkblock,
        .blockself,
        .add,
        .sub,
        .mul,
        .div,
        .saturating_add,
        .getparam,
        .param_layout,
        .param_given,
        .gather_rest,
        .get_ep,
        .getlocal,
        .getiv,
        .getselfiv,
        .getclassiv,
        .get_global,
        .cond,
        .jump,
        .leave,
        .throw,
        .get_cbase,
        .loadi,
        .loadfloat,
        .loadstr,
        .loadbig,
        .dup,
        .loadencoding,
        .loadregexp,
        .toregexp,
        .getbackref,
        .anytostring,
        .concatstring,
        .loadsym,
        .loadnil,
        .loadtrue,
        .loadfalse,
        .loadcref,
        .loadself,
        .loadfrozencore,
        .loadrootcbase,
        .loadblock,
        .block_given,
        .new_hash,
        .new_array,
        .newrange,
        .phi,
        .tst,
        .eql,
        .istype,
        .isbuiltin,
        .bindtype,
        .guardtype,
        .demote,
        .checktype,
        .checkcmp,
        .checkdecl,
        .checkivar,
        .checkselfivar,
        .getivtype,
        .getselfivtype,
        .getboundtype,
        .getselfboundtype,
        .fixsign,
        .alias,
        .gte,
        .gt,
        .lte,
        .lt,
        .not,
        .intern,
        .allocate,
        => null,
    };
}

/// The value a store puts in memory. `aset` and `hset` are excluded: nothing loads an element,
/// and returning its value would forward a hash store to an ivar read.
fn storedValue(insn: *Insn) ?*Insn {
    return switch (insn.data) {
        .setlocal => |x| x.value,
        .setiv => |x| x.value,
        .setselfiv => |x| x.value,
        .set_global => |x| x.value,
        else => null,
    };
}

/// The value a load of `addr` is guaranteed to see, or null
fn forwardableStore(access: *MemoryAccess, addr: Address) ?*Insn {
    if (addr == .self) return null;
    var cur = (access.incoming orelse return null).resolve();

    while (cur.isDef()) {
        const insn = cur.insn orelse return null;
        switch (storeTarget(insn) orelse return null) {
            .slot => |written| {
                if (written.mayAlias(addr)) {
                    // The store we want, or one that might be and we cannot tell.
                    if (!written.eql(addr)) return null;
                    return storedValue(insn);
                }
            },
            // A pure element write is disjoint from any named load — step over it.
            .element => {},
        }

        cur = (cur.incoming orelse return null).resolve();
    }

    return null;
}

/// An earlier load of the same address at the same memory version.
const Available = struct {
    const Key = struct {
        version: usize,
        addr: Address,

        const Context = struct {
            pub fn hash(_: Context, key: Key) u64 {
                var h = std.hash.Wyhash.init(0);
                h.update(std.mem.asBytes(&key.version));
                key.addr.hashInto(&h);
                return h.final();
            }

            pub fn eql(_: Context, a: Key, b: Key) bool {
                return a.version == b.version and a.addr.eql(b.addr);
            }
        };
    };

    const Entry = struct { load: *Insn, block: *BasicBlock };

    const Map = std.HashMapUnmanaged(Key, Entry, Key.Context, std.hash_map.default_max_load_percentage);
};

pub const DSE = struct {
    const AddrSet = std.ArrayList(Address);

    fn containsEql(set: []const Address, a: Address) bool {
        for (set) |x| if (x.eql(a)) return true;
        return false;
    }

    fn transfer(mem: std.mem.Allocator, bb: *BasicBlock, seed: []const Address, commit: bool, removed: *usize) !AddrSet {
        var killed: AddrSet = .empty;

        try killed.appendSlice(mem, seed);
        var it = bb.instructionIter(.{ .direction = .reverse });
        while (it.next()) |insn| {
            if (insn.alias != null) continue;

            // .element is disjoint from .slot, so we can ignore it
            if (storeTarget(insn)) |target| switch (target) {
                .slot => |s_addr| {
                    var dead = false;
                    for (killed.items) |k| {
                        if (k.eql(s_addr)) {
                            dead = true;
                            break;
                        }
                    }
                    if (dead and commit) {
                        bb.removeInstruction(mem, insn);
                        removed.* += 1;
                    }
                    // Keep the killed set duplicate-free so `setEql` (length +
                    // membership) is a valid set comparison for the fixpoint.
                    if (!containsEql(killed.items, s_addr))
                        try killed.append(mem, s_addr);
                    continue;
                },
                .element => continue,
            };

            if (killed.items.len == 0) continue;

            // Loads will observe values, so we need to remove them from the
            // killed set.
            if (loadAddress(insn)) |l_addr| {
                var i = killed.items.len;
                while (i > 0) {
                    i -= 1;
                    if (killed.items[i].mayAlias(l_addr)) _ = killed.swapRemove(i);
                }
                continue;
            }

            // If the instruction impacts all memory, then bail
            const e = insn.data.effectsOf();
            if (e.read.overlaps(.Memory) or e.write.overlaps(.Memory)) {
                killed.clearRetainingCapacity();
            }
        }

        return killed;
    }

    // Get intersection of all killed variables from successor blocks
    fn killedOut(mem: std.mem.Allocator, bb: *BasicBlock, in_sets: []AddrSet) !AddrSet {
        var result: AddrSet = .empty;
        errdefer result.deinit(mem);

        var seeded = false;
        for (bb.allSuccessors()) |edge| {
            const succ = edge.block orelse continue;
            const succ_in = in_sets[succ.name];

            if (!seeded) {
                try result.appendSlice(mem, succ_in.items);
                seeded = true;
            } else {
                // Intersection: drop anything not also in this successor
                // Sucks bc n^2 loop, but hopefully small?
                var i = result.items.len;
                while (i > 0) {
                    i -= 1;
                    if (!containsEql(succ_in.items, result.items[i]))
                        _ = result.swapRemove(i);
                }
            }
        }

        return result;
    }

    fn setEql(l: []const Address, r: []const Address) bool {
        if (l.len != r.len) return false;
        for (l) |item| {
            if (!containsEql(r, item)) return false;
        }
        return true;
    }

    pub fn run(mem: std.mem.Allocator, rpo: []const *BasicBlock) !usize {
        var has_store = false;
        var max_block: u64 = 0;
        for (rpo) |bb| {
            max_block = @max(max_block, bb.name);
            if (!has_store) {
                var it = bb.instructionIter(.{});
                while (it.next()) |insn| {
                    if (insn.alias == null and if (storeTarget(insn)) |t| t == .slot else false) {
                        has_store = true;
                        break;
                    }
                }
            }
        }
        if (!has_store) return 0;

        const in_sets = try mem.alloc(AddrSet, max_block + 1);
        @memset(in_sets, .empty);
        defer {
            for (in_sets) |*s| s.deinit(mem);
            mem.free(in_sets);
        }

        var removed: usize = 0;
        var changed = true;

        while (changed) {
            changed = false;

            // We need to do backward analysis, so reverse RPO
            var bi = rpo.len;
            while (bi > 0) {
                bi -= 1;
                const bb = rpo[bi];
                var ignored: usize = 0;

                var out = try killedOut(mem, bb, in_sets);
                defer out.deinit(mem);

                var new_in = try transfer(mem, bb, out.items, false, &ignored);
                defer new_in.deinit(mem);

                // If the set changed, then changed is true and we keep going
                if (!setEql(new_in.items, in_sets[bb.name].items)) {
                    changed = true;
                    std.mem.swap(AddrSet, &in_sets[bb.name], &new_in);
                }
            }
        }

        // Now that we've hit fixpoint, commit any removals
        for (rpo) |bb| {
            var out = try killedOut(mem, bb, in_sets);
            defer out.deinit(mem);
            var top = try transfer(mem, bb, out.items, true, &removed);
            defer top.deinit(mem);
        }

        return removed;
    }
};

/// Whether any live instruction in `blocks` is a modeled load.
pub fn hasLoad(blocks: []const *BasicBlock) bool {
    for (blocks) |bb| {
        var it = bb.instructionIter(.{});
        while (it.next()) |insn| {
            if (insn.alias == null and loadAddress(insn) != null) return true;
        }
    }
    return false;
}

/// Forwarding pass over loads: `getlocal`, `getiv`, and `get_global`.
pub fn eliminateRedundantLoads(
    mem: std.mem.Allocator,
    blocks: []const *BasicBlock,
    memory_table: *const Table,
    dom: *const DominatorTree,
) !usize {
    var available: Available.Map = .empty;
    defer available.deinit(mem);

    var eliminated_count: usize = 0;

    for (blocks) |bb| {
        var it = bb.instructionIter(.{ .direction = .forward });
        while (it.next()) |insn| {
            if (insn.alias != null) continue;

            const addr = loadAddress(insn) orelse continue;
            const access = (memory_table.*[insn.id] orelse continue).resolve();

            if (forwardableStore(access, addr)) |value| {
                insn.alias = value.resolve();
                eliminated_count += 1;
                continue;
            }

            const version = (access.incoming orelse continue).resolve();
            const gop = try available.getOrPut(mem, .{ .version = version.id, .addr = addr });
            if (gop.found_existing) {
                if (dom.dominates(gop.value_ptr.block, bb)) {
                    insn.alias = gop.value_ptr.load.resolve();
                    eliminated_count += 1;
                    continue;
                }
                // Sibling arms of a branch: neither can serve the other, but this
                // one is the later of the two and so is no worse placed for what
                // comes next.
            }
            gop.value_ptr.* = .{ .load = insn, .block = bb };
        }
    }

    return eliminated_count;
}

// -------------------------------------------------------------------------
// Tests
// -------------------------------------------------------------------------

const Scope = @import("scope.zig").Scope;

fn testBuild(alloc: std.mem.Allocator, func: anytype) !MemorySsa {
    return build(alloc, .number(func.blocks), func.insn_count);
}

test "Scope: basic local variable store-load memory tracking" {
    const alloc = std.testing.allocator;

    const scope = try Scope.init(alloc, 0, "test", null, &.{});
    const ep = try scope.pushGetEp(0);
    const val1 = try scope.pushLoadi(42);
    try scope.pushSetLocal(ep, 0, val1);
    // A second `getep` may name the same frame, but not provably, so the load
    // is not forwarded and survives into the simplified CFG.
    const ep2 = try scope.pushGetEp(0);
    const read1 = try scope.pushGetLocal(ep2, 0);
    _ = try scope.pushLeave(read1);
    try scope.sealBlock(scope.currentBlock());

    const f = try scope.cfg(alloc);
    defer f.deinit();

    var mssa = try testBuild(alloc, f);
    defer mssa.deinit();

    const read_access = mssa.accessFor(read1);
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

    const scope = try Scope.init(alloc, 0, "test", null, &.{});
    const ep = try scope.pushGetEp(0);
    try scope.pushSetLocal(ep, 0, try scope.pushLoadi(1));
    const cond_val = try scope.pushGetGlobalVariable("$c");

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

    var mssa = try testBuild(alloc, f);
    defer mssa.deinit();

    const read_access = mssa.accessFor(read);
    try std.testing.expect(read_access != null);
    const phi = read_access.?.incoming.?.resolve();
    try std.testing.expectEqual(MemoryAccessKind.phi, phi.kind);
    try std.testing.expectEqual(2, phi.phi_inputs.items.len);
}

test "Scope: loop header phi captures pre-loop and back-edge memory versions" {
    const alloc = std.testing.allocator;

    const scope = try Scope.init(alloc, 0, "test", null, &.{});
    const ep = try scope.pushGetEp(0);
    try scope.pushSetLocal(ep, 0, try scope.pushLoadi(1));

    const b_header = try scope.newBlock();
    const b_body = try scope.newBlock();
    const b_exit = try scope.newBlock();

    try scope.pushJump(b_header);
    try scope.sealBlock(scope.currentBlock());

    // header
    scope.setCurrentBlock(b_header);
    const cond_val = try scope.pushGetGlobalVariable("$c");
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

    var mssa = try testBuild(alloc, f);
    defer mssa.deinit();

    const read_access = mssa.accessFor(exit_read);
    try std.testing.expect(read_access != null);
    const exit_mem = read_access.?.incoming.?.resolve();
    try std.testing.expectEqual(MemoryAccessKind.phi, exit_mem.kind);
    try std.testing.expectEqual(2, exit_mem.phi_inputs.items.len);
}

test "Scope: a call clobbers the env chain so loads do not forward across it" {
    const alloc = std.testing.allocator;

    const scope = try Scope.init(alloc, 0, "test", null, &.{});
    const ep = try scope.pushGetEp(0);
    const val = try scope.pushLoadi(1);
    try scope.pushSetLocal(ep, 0, val);

    // An opaque call (effect Any) clobbers Locals among other heaps.
    const recv = try scope.pushLoadi(0);
    _ = try scope.pushCall(recv, "foo", &.{});

    const read = try scope.pushGetLocal(ep, 0);
    _ = try scope.pushLeave(read);
    try scope.sealBlock(scope.currentBlock());

    const f = try scope.cfg(alloc);
    defer f.deinit();

    var mssa = try testBuild(alloc, f);
    defer mssa.deinit();

    // The load's reaching def is the call, not the setlocal, so the pipeline must
    // NOT forward it: the getlocal survives unaliased.
    try std.testing.expectEqual(read, read.resolve());

    const read_access = mssa.accessFor(read).?;
    const reaching = read_access.incoming.?.resolve();
    try std.testing.expectEqual(MemoryAccessKind.def, reaching.kind);
    try std.testing.expect(reaching.insn.?.data == .call);
}

test "forwarding: an ivar store reaches the load right after it" {
    const alloc = std.testing.allocator;

    const scope = try Scope.init(alloc, 0, "test", null, &.{});
    const recv = try scope.pushLoadi(0);
    const val = try scope.pushLoadi(99);
    _ = try scope.pushInstanceVariableWrite(recv, "@x", val);
    const read = try scope.pushInstanceVariableRead(recv, "@x");
    _ = try scope.pushLeave(read);
    try scope.sealBlock(scope.currentBlock());

    const f = try scope.cfg(alloc);
    defer f.deinit();

    try std.testing.expectEqual(val.resolve(), read.resolve());
}

test "forwarding: the walk steps over a store to a different ivar" {
    const alloc = std.testing.allocator;

    const scope = try Scope.init(alloc, 0, "test", null, &.{});
    const recv = try scope.pushLoadi(0);
    const val = try scope.pushLoadi(99);
    _ = try scope.pushInstanceVariableWrite(recv, "@x", val);

    // Same abstract heap leaf, so this is the load's reaching def — but `@y` and
    // `@x` are different slots, so the walk keeps going.
    const other = try scope.pushLoadi(1);
    _ = try scope.pushInstanceVariableWrite(recv, "@y", other);

    const read = try scope.pushInstanceVariableRead(recv, "@x");
    _ = try scope.pushLeave(read);
    try scope.sealBlock(scope.currentBlock());

    const f = try scope.cfg(alloc);
    defer f.deinit();

    try std.testing.expectEqual(val.resolve(), read.resolve());
}

test "forwarding: a call between the store and the load stops the walk" {
    const alloc = std.testing.allocator;

    const scope = try Scope.init(alloc, 0, "test", null, &.{});
    const recv = try scope.pushLoadi(0);
    const val = try scope.pushLoadi(99);
    _ = try scope.pushInstanceVariableWrite(recv, "@x", val);

    // Arbitrary user code: it could assign `@x` itself.
    _ = try scope.pushCall(recv, "foo", &.{});

    const read = try scope.pushInstanceVariableRead(recv, "@x");
    _ = try scope.pushLeave(read);
    try scope.sealBlock(scope.currentBlock());

    const f = try scope.cfg(alloc);
    defer f.deinit();

    try std.testing.expectEqual(read, read.resolve());
}

test "forwarding: the same ivar name on a different receiver value does not forward" {
    const alloc = std.testing.allocator;

    const scope = try Scope.init(alloc, 0, "test", null, &.{});
    const a = try scope.pushLoadi(0);
    const b = try scope.pushLoadi(1);
    const val = try scope.pushLoadi(99);
    _ = try scope.pushInstanceVariableWrite(a, "@x", val);

    // Two SSA values can hold one object, so `b.@x` may be the slot just written —
    // may, not must, which is exactly the case we cannot fold.
    const read = try scope.pushInstanceVariableRead(b, "@x");
    _ = try scope.pushLeave(read);
    try scope.sealBlock(scope.currentBlock());

    const f = try scope.cfg(alloc);
    defer f.deinit();

    try std.testing.expectEqual(read, read.resolve());
}

test "forwarding: a second load of the same ivar reuses the first" {
    const alloc = std.testing.allocator;

    const scope = try Scope.init(alloc, 0, "test", null, &.{});
    const recv = try scope.pushLoadi(0);
    const first = try scope.pushInstanceVariableRead(recv, "@x");
    const second = try scope.pushInstanceVariableRead(recv, "@x");
    _ = try scope.pushCall(first, "+", &.{});
    _ = try scope.pushLeave(second);
    try scope.sealBlock(scope.currentBlock());

    const f = try scope.cfg(alloc);
    defer f.deinit();

    // No store is involved, so there is no reaching def to hop to: this is the
    // available-loads table, keyed on the memory version the two share.
    try std.testing.expectEqual(first.resolve(), second.resolve());
}

test "forwarding: loads in opposite arms of a branch do not feed each other" {
    const alloc = std.testing.allocator;

    const scope = try Scope.init(alloc, 0, "test", null, &.{});
    const recv = try scope.pushLoadi(0);
    const cond_val = try scope.pushGetGlobalVariable("$c");

    const b_then = try scope.newBlock();
    const b_else = try scope.newBlock();
    const b_exit = try scope.newBlock();

    try scope.pushCond(cond_val, b_then, b_else);
    try scope.sealBlock(scope.currentBlock());

    scope.setCurrentBlock(b_then);
    const then_read = try scope.pushInstanceVariableRead(recv, "@x");
    _ = try scope.pushCall(then_read, "puts", &.{});
    try scope.pushJump(b_exit);
    try scope.sealBlock(b_then);

    scope.setCurrentBlock(b_else);
    const else_read = try scope.pushInstanceVariableRead(recv, "@x");
    _ = try scope.pushCall(else_read, "puts", &.{});
    try scope.pushJump(b_exit);
    try scope.sealBlock(b_else);

    scope.setCurrentBlock(b_exit);
    const nil = try scope.pushLoadNil();
    _ = try scope.pushLeave(nil);
    try scope.sealBlock(b_exit);

    const f = try scope.cfg(alloc);
    defer f.deinit();

    // Both read the same memory version, so the version key alone would match.
    // Neither arm dominates the other, which is what the dominator tree is for.
    try std.testing.expectEqual(then_read, then_read.resolve());
    try std.testing.expectEqual(else_read, else_read.resolve());
}

test "Scope: end-to-end Ruby compilation tracks memory effects across blocks" {
    const alloc = std.testing.allocator;
    const function_mod = @import("function.zig");

    const cfg = try function_mod.compileScope(alloc, "test",
        \\ begin
        \\   x = 10
        \\   y = x + 5
        \\ rescue
        \\   y = 99
        \\ end
        \\ y
    );
    defer cfg.deinit();

    var mssa = try build(alloc, .number(cfg.blocks), cfg.insn_count);
    defer mssa.deinit();
    var accesses: usize = 0;
    for (mssa.table) |a| accesses += @intFromBool(a != null);
    try std.testing.expect(accesses > 0);
}
