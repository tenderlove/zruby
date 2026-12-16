//! The RTL interpreter: a register machine (`regs`) over a value stack (`stack`).
//!
//! # Frame layout
//!
//!   low index
//!       |
//!       |   the stack grows this way (`sp` increases)
//!       v
//!
//!                     +-------------------------------------+
//!         fp + 0 ---> | prev_fp   caller's fp, or qnil      |  \
//!              fp + 1 | ret_pc    the call that got here    |  |  frame_header_len = 6
//!              fp + 2 | method    the entry running here    |  |  VM-owned; no Slot
//!              fp + 3 | block     block passed in, or qnil  |  |  can address it
//!              fp + 4 | env       the frame's locals        |  |
//!              fp + 5 | self      the frame's receiver      |  /
//!                     +=====================================+
//!       base + 0 ---> | env[0]                              |  \
//!            base + 1 | env[1]                              |  |  env area: slots
//!                 ... | ...                                 |  |  [0, env_size), reached
//!                     |                                     |  /  by ldrlocal/strlocal
//!                     +-------------------------------------+
//!  base+env_size ---> | spill slot 0                        |  \
//!                     | spill slot 1                        |  |  register spills: slots
//!                 ... | ...                                 |  |  [env_size, N), reached
//!                     |                                     |  /  by ldrslot/strslot
//!                     +=====================================+
//!                     | survivor 0                          |  \
//!                     | survivor 1                          |  |  saved by pushregs before
//!                 ... | ...                                 |  |  a call, popped as it returns;
//!                     |                                     |  /  also the GC root set.
//!                     +- - - - - - - - - - - - - - - - - - -+
//!                     | overflow arg   (callee back = 2..)  |  \  a call's args past the
//!                 ... | ...                                 |  |  register window, pushed
//!                     | overflow arg   (callee back = 2)    |  |  below the callee's fp with
//!                     | overflow count (callee back = 1)    |  |  the count on top. The
//!                     |                                     |  |  callee reads them via
//!                     |                                     |  /  ldrarg, drops them (and
//!                     |                                     |     the count) via dropargs.
//!             sp ---> +-------------------------------------+
//!                     | (a callee's fp lands here)          |
//!                     +-------------------------------------+
//!
//! `base` is **derived, never stored**: `base = fp + frame_header_len`. That holds
//! because `pushframe` is unconditionally the entry block's first instruction, so
//! a frame's slots always begin immediately above its header. `pushframe slots=N`
//! fills `N` words with `qundef` and bumps `sp` by `N`, where `N` is
//! `env_size + spill_count`. The fill is what makes a reserved-but-unwritten slot
//! safe for the GC to scan: `qundef` is never a heap pointer.
//!
//! A callee's header lands directly above the caller's push run, and `leave` sets
//! `sp = fp`, which drops the callee's slots and header together before restoring
//! `fp`, `pc` and `base` from the header it is about to discard.
//!
//! # Two ways to address one frame
//!
//! | instruction             | resolves to                  | reaches         |
//! |-------------------------|------------------------------|-----------------|
//! | `ldrslot`/`strslot [n]` | `stack[base + n]`            | spills          |
//! | `ldrep` depth 0         | `base`, as a fixnum in a reg | -               |
//! | `ldrep` depth 1         | creator frame's `base`       | -               |
//! | `ldrlocal`/`strlocal`   | `stack[ep + offset]`         | env area        |
//! | `pushregs`/`popregs`    | `stack[sp..]`                | above the slots |
//! | `ldrcref`               | `stack[fp + frame_method]`   | the header      |
//!
//! Both land in the same frame and **only one of them carries the env bias**:
//! `Layout.env_base` in `lir.zig` adds `env_size` to every spill slot, while
//! `ldrlocal`/`strlocal` offsets index the env from its own base and are unbiased.
//! An `ldrslot` that forgot the bias reads a captured local; an `ldrlocal` that
//! gained one reads a spill. Neither traps — both quietly produce a wrong value.
//!
//! Two things the picture leaves out. The registers are *not* on the stack: `regs`
//! is a separate array, which is why the GC scans it alongside `stack[0..sp]` and
//! why the push run has to double as the root set across a call. And nothing reuses
//! a spill slot — one interval, one slot, for the life of the frame — so that
//! region grows with the number of spilled intervals rather than with peak spill
//! pressure.

const std = @import("std");
const lir = @import("lir.zig");
const ir = @import("../../frontend/ir.zig");
const encoding = @import("../../encoding.zig");
const regexp = @import("../../regexp.zig");
const fstring = @import("../../fstring.zig");
const RRegexp = regexp.RRegexp;
const Value = @import("../../value.zig").Value;
const function_mod = @import("../../frontend/function.zig");
const Function = function_mod.Function;
const Arity = function_mod.Arity;
const RString = @import("../../string.zig").RString;
const RBignum = @import("../../bignum.zig").RBignum;
const RFloat = @import("../../numeric.zig").RFloat;
const numeric = @import("../../numeric.zig").RNumeric;
const compareReal = numeric.compare;
const RClass = @import("../../class.zig").RClass;
const RIvarType = @import("../../class.zig").RIvarType;
const RHash = @import("../../hash.zig").RHash;
const RArray = @import("../../array.zig").RArray;
const RException = @import("../../exception.zig").RException;
const ArrayBuffer = @import("../../array.zig").ArrayBuffer;
const RISeq = @import("../../iseq.zig").RISeq;
const CatchEntry = @import("../../iseq.zig").CatchEntry;
const CallInfo = @import("../../iseq.zig").CallInfo;
const RCallInfo = @import("../../iseq.zig").RCallInfo;
const Origins = @import("../../iseq.zig").Origins;
const Meta = @import("../../iseq.zig").Meta;
const line_program = @import("../../line_program.zig");
const node_program = @import("../../node_program.zig");
const source = @import("../../source.zig");
const lift = @import("lift.zig");
const build_options = @import("build_options");
const RMethod = @import("../../method.zig").RMethod;
const RMethodDef = @import("../../method.zig").RMethodDef;
const RCRef = @import("../../method.zig").RCRef;
const RBlock = @import("../../method.zig").RBlock;
const method_mod = @import("../../method.zig");
const eval_mod = @import("../../eval.zig");
const struct_mod = @import("../../struct.zig");
const object = @import("../../object.zig");
const compar = @import("../../compar.zig");
const FieldLayout = @import("../../shape.zig").FieldLayout;
const shape_mod = @import("../../shape.zig");
const runtime_mod = @import("../../runtime.zig");
const Runtime = @import("../../runtime.zig").Runtime;
const NativeFn = @import("../../runtime.zig").NativeFn;
const primitive = @import("../../primitive.zig");
const RtError = @import("../../runtime.zig").Error;
const Heap = @import("../../heap.zig").Heap;
const symbol = @import("../../symbol.zig");
const SymbolId = symbol.SymbolId;
const SymbolTable = symbol.SymbolTable;
const Compiler = @import("../../frontend/compiler.zig").Compiler;
const handle = @import("../../handle.zig");
const bridge = @import("../../capi/bridge.zig");
const HandleSlot = @import("../../capi/handle_pool.zig").HandleSlot;

pub const StackBlock = struct {
    /// Identical prefix to heap `RBlock` and 16-byte aligned so
    /// `Value.fromStackBlock(&sb.block)` tags bit 2 (`0x04`) and `raw & ~0x04`
    /// recovers `*RBlock` branchlessly for both heap and stack blocks.
    block: RBlock align(16),
    /// Creator frame's `fp`. Entries with `owner_fp >= sp` belong to returned
    /// or unwound frames and are trimmed automatically.
    owner_fp: usize,
    /// Cached heap `RBlock` once materialized via `materializeBlock`/`reifyBlock`,
    /// or `.qnil`.
    reified: Value,

    comptime {
        std.debug.assert(@offsetOf(StackBlock, "block") == 0);
        std.debug.assert(@alignOf(StackBlock) >= 16);
    }
};

pub const BlockChunk = struct {
    prev: ?*BlockChunk = null,
    next: ?*BlockChunk = null,
    slots: [chunk_cap]StackBlock align(16) = undefined,

    pub const chunk_cap = 32;
};

/// Per-`ExecutionContext` linked-chunk stack of non-escaping `StackBlock`s.
/// Chunk addresses never move while live, so tagged pointers (`Value.fromStackBlock`)
/// remain stable across nested calls, fibers, and `SIGPROF` sampling.
pub const BlockStack = struct {
    head: ?*BlockChunk = null,
    cur: ?*BlockChunk = null,
    cur_len: usize = 0,
    /// `top.owner_fp + 1` when non-empty, or `0` when empty. Lets frame returns
    /// skip trimming in one comparison without touching chunk memory.
    top_fp_plus1: usize = 0,

    pub fn deinit(self: *BlockStack, mem: std.mem.Allocator) void {
        var chunk = self.head;
        while (chunk) |c| {
            const next = c.next;
            mem.destroy(c);
            chunk = next;
        }
        self.* = .{};
    }

    pub fn reset(self: *BlockStack) void {
        self.cur = self.head;
        self.cur_len = 0;
        self.top_fp_plus1 = 0;
    }

    inline fn updateTopFp(self: *BlockStack) void {
        if (self.cur) |c| {
            if (self.cur_len > 0) {
                self.top_fp_plus1 = c.slots[self.cur_len - 1].owner_fp + 1;
                return;
            }
            std.debug.assert(c.prev == null);
        }
        self.top_fp_plus1 = 0;
    }

    pub noinline fn trim(self: *BlockStack, min_fp: usize) void {
        if (self.top_fp_plus1 <= min_fp) return;
        var c = self.cur orelse return;
        while (true) {
            while (self.cur_len > 0 and c.slots[self.cur_len - 1].owner_fp >= min_fp) {
                self.cur_len -= 1;
            }
            if (self.cur_len > 0) break;
            if (c.prev) |p| {
                c = p;
                self.cur = p;
                self.cur_len = BlockChunk.chunk_cap;
            } else {
                break;
            }
        }
        self.updateTopFp();
    }

    pub fn alloc(self: *BlockStack, mem: std.mem.Allocator, owner_fp: usize, iseq: Value) !*StackBlock {
        if (self.top_fp_plus1 > owner_fp + 1) {
            self.trim(owner_fp + 1);
        }
        if (self.top_fp_plus1 == owner_fp + 1) {
            var c = self.cur.?;
            var i = self.cur_len;
            search: while (true) {
                while (i > 0) {
                    i -= 1;
                    const slot = &c.slots[i];
                    if (slot.owner_fp < owner_fp) break :search;
                    if (slot.block.iseq == iseq) return slot;
                }
                if (c.prev) |p| {
                    if (p.slots[BlockChunk.chunk_cap - 1].owner_fp == owner_fp) {
                        c = p;
                        i = BlockChunk.chunk_cap;
                        continue;
                    }
                }
                break;
            }
        }
        var c = self.cur orelse blk: {
            const fresh = try mem.create(BlockChunk);
            fresh.* = .{};
            self.head = fresh;
            self.cur = fresh;
            self.cur_len = 0;
            break :blk fresh;
        };
        if (self.cur_len == BlockChunk.chunk_cap) {
            const next = c.next orelse blk: {
                const fresh = try mem.create(BlockChunk);
                fresh.* = .{ .prev = c };
                c.next = fresh;
                break :blk fresh;
            };
            c = next;
            self.cur = next;
            self.cur_len = 0;
        }
        const slot = &c.slots[self.cur_len];
        self.cur_len += 1;
        self.top_fp_plus1 = owner_fp + 1;
        return slot;
    }

    pub fn syncReifiedCref(self: *BlockStack, reified: Value, new_cref: Value) void {
        const cur = self.cur orelse return;
        var chunk = self.head;
        while (chunk) |c| {
            const n = if (c == cur) self.cur_len else BlockChunk.chunk_cap;
            for (c.slots[0..n]) |*sb| {
                if (sb.reified == reified) sb.block.cref = new_cref;
            }
            if (c == cur) break;
            chunk = c.next;
        }
    }

    pub fn syncReifiedLambda(self: *BlockStack, reified: Value) void {
        const cur = self.cur orelse return;
        var chunk = self.head;
        while (chunk) |c| {
            const n = if (c == cur) self.cur_len else BlockChunk.chunk_cap;
            for (c.slots[0..n]) |*sb| {
                if (sb.reified == reified) sb.block.markLambda();
            }
            if (c == cur) break;
            chunk = c.next;
        }
    }

    pub fn scanRoots(self: *BlockStack, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        const cur = self.cur orelse return;
        var chunk = self.head;
        while (chunk) |c| {
            const n = if (c == cur) self.cur_len else BlockChunk.chunk_cap;
            for (c.slots[0..n]) |*sb| {
                inline for (.{
                    &sb.block.header.class,
                    &sb.block.fields,
                    &sb.block.iseq,
                    &sb.block.cref,
                    &sb.block.self,
                    &sb.block.block,
                    &sb.block.ep,
                    &sb.block.home,
                    &sb.reified,
                }) |slot| {
                    if (slot.isHeapObject()) visit(ctx, slot);
                }
            }
            if (c == cur) break;
            chunk = c.next;
        }
    }
};

pub const ExecutionContext = struct {
    regs: [lir.total_regs]Value = undefined,
    stack: []Value,
    sp: usize = 0,
    fp: ?usize = null,
    c_call_frame: ?*bridge.CCallFrame = null,
    c_jmp_buf: ?*anyopaque = null,
    // FIXME: we're publishing the PC here so that the profiler can get
    // access to it.  I'd like to move it to a register eventually, and I
    // think we can do that via ASM tricks
    pc: usize = no_pc,
    /// The lowest address this context's C stack may reach, or 0 when unknown.
    cstack_limit: usize = 0,
    pending_call_info: Value = Value.absent,
    pending_rest: Value = Value.absent,
    passed_block: Value = .qnil,
    /// When the miss `const_missing` is being called for was a private constant
    /// reached from outside, the module that defines it, which the default one names.
    private_const_ref: Value = .qnil,
    handle_stack: HandleStack = .{},
    block_stack: BlockStack = .{},
    recursion_guard: std.ArrayList(RecursionEntry) = .empty,
    /// `$~` for the frames that have set it, by frame pointer, lowest first. Only an
    /// entry whose frame has `FrameCall.flags.has_svar` is live: an entry above the
    /// stack top, or under a frame that never set the bit, belongs to a frame that
    /// is gone.
    svars: std.ArrayList(Svar) = .empty,
    catch_tags: std.ArrayList(CatchTag) = .empty,
    /// The exception in flight, or nil.
    errinfo: Value = .qnil,
    skip_backtrace_frame: bool = false,

    pub const CatchTag = struct { tag: Value, fp: usize };

    pub const handle_cap: u32 = 256;
    /// `pc` until a loop that publishes it runs: a loop that doesn't leaves the last
    /// one's, which would name the wrong line.
    pub const no_pc = std.math.maxInt(usize);

    /// One method `mid` (a Symbol) running on `obj`, or on the pair `obj` and `pair`
    /// for a comparison; `pair` is nil when there is none.
    pub const RecursionEntry = struct {
        mid: Value,
        obj: Value,
        pair: Value,

        fn matches(self: RecursionEntry, mid: Value, obj: Value, pair: Value) bool {
            return self.mid.raw() == mid.raw() and self.obj.raw() == obj.raw() and self.pair.raw() == pair.raw();
        }
    };

    /// Enter `mid` on `obj` (and `pair`), or false when that is already under way.
    pub fn recursionPush(self: *ExecutionContext, mem: std.mem.Allocator, mid: Value, obj: Value, pair: Value) !bool {
        for (self.recursion_guard.items) |e| {
            if (e.matches(mid, obj, pair)) return false;
        }
        try self.recursion_guard.append(mem, .{ .mid = mid, .obj = obj, .pair = pair });
        return true;
    }

    /// Leave what the matching `recursionPush` entered. Out of order is a builtin
    /// pairing its push and pop wrongly.
    pub fn recursionPop(self: *ExecutionContext, mid: Value, obj: Value, pair: Value) void {
        const top = self.recursion_guard.pop() orelse unreachable;
        std.debug.assert(top.matches(mid, obj, pair));
    }

    pub const Svar = struct { fp: usize, backref: Value };

    pub fn deinit(self: *ExecutionContext, mem: std.mem.Allocator) void {
        self.block_stack.deinit(mem);
        self.recursion_guard.deinit(mem);
        self.svars.deinit(mem);
        self.catch_tags.deinit(mem);
    }

    /// Visit every slot holding a `Value`: registers, the live value stack, pending
    /// rest/block, held handles, `$~`, recursion guards and catch tags.
    pub fn scanRoots(self: *ExecutionContext, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        for (&self.regs) |*slot| {
            if (slot.isHeapObject()) visit(ctx, slot);
        }
        for (self.stack[0..self.sp]) |*slot| {
            if (slot.isHeapObject()) visit(ctx, slot);
        }
        if (self.pending_rest.isHeapObject()) visit(ctx, &self.pending_rest);
        // Live for the duration of a native call that inspects its passed block.
        if (self.passed_block.isHeapObject()) visit(ctx, &self.passed_block);
        if (self.private_const_ref.isHeapObject()) visit(ctx, &self.private_const_ref);
        if (self.errinfo.isHeapObject()) visit(ctx, &self.errinfo);
        const hs = &self.handle_stack;
        for (hs.handles[0..hs.len]) |*slot| {
            if (slot.isHeapObject()) visit(ctx, slot);
        }
        self.block_stack.trim(self.sp);
        self.block_stack.scanRoots(ctx, visit);
        self.trimSvars();
        for (self.svars.items) |*e| {
            if (e.backref.isHeapObject()) visit(ctx, &e.backref);
        }
        for (self.recursion_guard.items) |*e| {
            inline for (.{ &e.obj, &e.pair }) |slot| {
                if (slot.isHeapObject()) visit(ctx, slot);
            }
        }
        for (self.catch_tags.items) |*e| {
            if (e.tag.isHeapObject()) visit(ctx, &e.tag);
        }
    }

    /// Drop the entries of frames that have returned.
    pub fn trimSvars(self: *ExecutionContext) void {
        while (self.svars.items.len > 0 and self.svars.items[self.svars.items.len - 1].fp >= self.sp) {
            _ = self.svars.pop();
        }
    }

    pub const HandleStack = struct {
        handles: [handle_cap]Value = undefined,
        len: u32 = 0,
    };

    pub fn pushHandle(self: *ExecutionContext, v: Value) u32 {
        const stack = self.handleStack();
        std.debug.assert(stack.len < handle_cap);
        const index = stack.len;
        stack.handles[index] = v;
        stack.len = index + 1;
        return index;
    }

    pub fn scope(self: *ExecutionContext) handle.Scope {
        return .{ .ec = self, .mark = self.handleStack().len };
    }

    /// The stack `scope`/`Local` operate on: this context's own, inline handle stack.
    pub inline fn handleStack(self: *ExecutionContext) *HandleStack {
        return &self.handle_stack;
    }

    pub fn recordStack(self: *const ExecutionContext, out: []StackFrame) StackRecord {
        var fp = self.fp orelse return .{ .len = 0, .status = .complete };
        var pc: ?usize = if (self.pc == no_pc) null else self.pc;
        var n: usize = 0;
        while (true) {
            if (fp + frame_header_len > self.stack.len) return .{ .len = n, .status = .corrupt };
            const code = self.stack[fp + frame_method];
            const kind = frameKind(code) orelse return .{ .len = n, .status = .corrupt };
            if (n == out.len) return .{ .len = n, .status = .truncated };
            out[n] = .{ .code = code, .pc = if (kind == .ruby) pc else null };
            n += 1;

            const prev = self.stack[fp + frame_prev_fp];
            if (!prev.isFixnum()) return .{ .len = n, .status = .complete };
            // Callers sit strictly below their callees, which is also what bounds the walk.
            const caller = prev.toInt();
            if (caller < 0 or caller >= fp) return .{ .len = n, .status = .corrupt };
            const ret = FrameCall.fromValue(self.stack[fp + frame_ret_pc]).pc;
            pc = if (ret == 0) null else ret - 1;
            fp = @intCast(caller);
        }
    }
};

pub const StackFrame = struct {
    code: Value,
    pc: ?usize,
};

pub const StackRecord = struct {
    len: usize,
    status: enum { complete, truncated, corrupt },
};

pub const FrameKind = enum { ruby, native };

pub const FrameInfo = struct {
    name: SymbolId,
    path: ?SymbolId,
    line: ?u32,
};

pub fn frameInfo(f: StackFrame) FrameInfo {
    if (frameKind(f.code) == .native) {
        return .{ .name = f.code.cast(RMethod).name, .path = null, .line = null };
    }
    const iseq = method_mod.codeIseq(f.code).cast(RISeq);
    const pos = if (f.pc) |pc| iseq.positionAt(pc) else null;
    return .{
        .name = iseq.name,
        .path = iseq.origin_path,
        .line = if (pos) |p| p.line else null,
    };
}

/// The whole of `ec`'s stack, resolved, innermost first. For the thread that owns
/// `ec` (or one parked behind it): the result holds no heap references, so the caller
/// may allocate while it uses it. Caller frees with `mem`.
pub fn resolveStack(mem: std.mem.Allocator, ec: *const ExecutionContext) ![]FrameInfo {
    var cap: usize = 64;
    while (true) : (cap *= 2) {
        const frames = try mem.alloc(StackFrame, cap);
        defer mem.free(frames);
        const rec = ec.recordStack(frames);
        if (rec.status == .truncated) continue;
        const out = try mem.alloc(FrameInfo, rec.len);
        for (frames[0..rec.len], out) |f, *info| info.* = frameInfo(f);
        return out;
    }
}

pub const BacktraceFrame = struct {
    path: ?SymbolId,
    line: ?u32,
    label: []const u8,
    base_label: []const u8,
};

/// Resolve `ec`'s stack frames into heap-free strings in `alloc` (an arena) so the
/// caller can allocate Ruby objects afterwards while walking the frames.
pub fn resolveBacktrace(alloc: std.mem.Allocator, ec: *const ExecutionContext, syms: *const @import("../../symbol.zig").SymbolTable) error{OutOfMemory}![]BacktraceFrame {
    var cap: usize = 64;
    while (true) : (cap *= 2) {
        const frames = try alloc.alloc(StackFrame, cap);
        const rec = ec.recordStack(frames);
        if (rec.status == .truncated) continue;
        const out = try alloc.alloc(BacktraceFrame, rec.len);
        var label_buf: std.Io.Writer.Allocating = .init(alloc);
        for (frames[0..rec.len], out) |f, *dst| {
            label_buf.clearRetainingCapacity();
            if (frameKind(f.code) == .native) {
                const m = f.code.cast(RMethod);
                const def = m.body();
                const base_id = if (def.original_id != RMethod.no_name) def.original_id else m.name;
                const base = syms.nameOf(base_id);
                RException.writeQualifiedName(&label_buf.writer, base, m.backtraceOwner()) catch return error.OutOfMemory;
                dst.* = .{
                    .path = null,
                    .line = null,
                    .label = try alloc.dupe(u8, label_buf.written()),
                    .base_label = try alloc.dupe(u8, base),
                };
            } else {
                const iseq = method_mod.codeIseq(f.code).cast(RISeq);
                const pos = if (f.pc) |pc| iseq.positionAt(pc) else null;
                const owner = method_mod.codeBacktraceOwner(f.code);
                RException.writeIseqLabel(&label_buf.writer, syms, iseq, owner) catch return error.OutOfMemory;
                dst.* = .{
                    .path = iseq.origin_path,
                    .line = if (pos) |p| p.line else null,
                    .label = try alloc.dupe(u8, label_buf.written()),
                    .base_label = try alloc.dupe(u8, RException.iseqBaseLabel(syms, iseq)),
                };
            }
        }
        return out;
    }
}

/// What runs in a frame whose `frame_method` slot holds `code`; null for anything a
/// frame cannot hold.
pub fn frameKind(code: Value) ?FrameKind {
    if (code.isStackBlock()) return .ruby;
    if (!code.isHeapObject()) return null;
    return switch (code.header().bits.layout) {
        .block => .ruby,
        .method => switch (code.cast(RMethod).body().kind) {
            .iseq, .bmethod => .ruby,
            .native, .cext => .native,
            else => null,
        },
        else => null,
    };
}

pub const VM = struct {
    pub const Error = error{
        NotImplemented,
        InvalidOpcode,
        EmptyISeq,
        OutOfMemory,
        RubyException,
    };

    /// Size of the value stack, in `Value`s. One allocation for the whole VM: a frame
    /// carves its spill slots off the top and the push runs bump it further, so this
    /// bounds recursion depth the way a thread stack does.
    pub const stack_size: usize = 1 << 16;

    /// C stack a re-entry must find free: past one `runLoop` frame and the natives
    /// between it and the next re-entry. Debug's `runLoop` frame alone is over 200 KiB.
    pub const cstack_headroom: usize = if (@import("builtin").mode == .debug) 512 * 1024 else 128 * 1024;

    rt: *Runtime,
    ec: *ExecutionContext,

    pub fn initWithEnviron(mem: std.mem.Allocator, rt: *Runtime) !*VM {
        const vm = try mem.create(VM);
        errdefer mem.destroy(vm);

        const ts = try rt.makeMainThread(mem, vm);

        vm.* = .{ .rt = rt, .ec = ts.ec() };

        return vm;
    }

    pub fn evalStringWithPath(self: *VM, allocator: std.mem.Allocator, path: []const u8, code: []const u8) !Value {
        const iseq = try Compiler.compileStringWithPath(allocator, self.rt, path, code);
        return try self.eval(iseq);
    }

    pub fn evalString(self: *VM, allocator: std.mem.Allocator, code: []const u8) !Value {
        const iseq = try Compiler.compileString(allocator, self.rt, code);
        return try self.eval(iseq);
    }

    pub fn evalFile(self: *VM, allocator: std.mem.Allocator, io: std.IO, path: []const u8) !Value {
        const iseq = try Compiler.compileFile(allocator, self.rt, io, path);
        return try self.eval(iseq);
    }

    fn forEachFiberCStackWord(
        fiber: *const @import("../../fiber.zig").FiberState,
        live_sp: ?usize,
        ctx: anytype,
        comptime onWord: fn (@TypeOf(ctx), usize) void,
    ) void {
        var maybe_frame = fiber.ec.c_call_frame;
        if (maybe_frame == null) return;

        const current_sp: usize = live_sp orelse
            if (fiber.context.stack_pointer) |sp| @intFromPtr(sp) else return;

        var cur_bottom = current_sp & ~@as(usize, 7);
        while (maybe_frame) |frame| {
            if (cur_bottom < frame.entry_sp) {
                var ptr = cur_bottom;
                while (ptr < frame.entry_sp) : (ptr += @sizeOf(usize)) {
                    onWord(ctx, @as(*const usize, @ptrFromInt(ptr)).*);
                }
            }
            cur_bottom = frame.entry_sp;
            maybe_frame = frame.prev;
        }
    }

    fn scanFiberCStack(rt: *Runtime, fiber: *const @import("../../fiber.zig").FiberState, live_sp: ?usize) void {
        if (fiber.ec.c_call_frame == null or rt.shared.c_handles.active_count == 0) return;
        forEachFiberCStackWord(fiber, live_sp, &rt.shared.c_handles, @import("../../capi/handle_pool.zig").HandlePool.markHandleValueUnlocked);
    }

    /// Scan a suspended non-running Fiber's C stack during `RFiber.forEachReference`.
    /// Because `HandlePool.forEachRoot` has already run, discovered handles must be
    /// both marked and visited immediately.
    pub fn scanSuspendedFiberCStack(
        fiber: *const @import("../../fiber.zig").FiberState,
        ctx: anytype,
        comptime visit: fn (@TypeOf(ctx), *Value) void,
    ) void {
        const pool = &fiber.rt.shared.c_handles;
        if (fiber.ec.c_call_frame == null or pool.active_count == 0) return;
        const Scan = struct {
            pool: *@import("../../capi/handle_pool.zig").HandlePool,
            inner: @TypeOf(ctx),
            fn onWord(self: *@This(), word: usize) void {
                self.pool.visitHandleValue(word, self.inner, visit);
            }
        };
        var scan = Scan{ .pool = pool, .inner = ctx };
        forEachFiberCStackWord(fiber, null, &scan, Scan.onWord);
    }

    /// A running Ractor is the one collecting, so its stack is this thread's; a
    /// parked one recorded where it stopped.
    pub fn scanThreadCStack(rt: *Runtime, t: *const @import("../../thread.zig").ThreadState) void {
        const sp: ?usize = switch (rt.parked) {
            .running => bridge.readSp(),
            .fiber => |sp| sp,
            .scheduler => null,
        };
        const live_sp = if (t == rt.scheduler.current) sp else null;
        scanFiberCStack(rt, t.root_fiber, if (t.fiber == t.root_fiber) live_sp else null);
        if (t.fiber != t.root_fiber) {
            scanFiberCStack(rt, t.fiber, live_sp);
        }
    }

    pub fn forEachRoot(self: *VM, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        self.rt.shared.forEachRoot(ctx, visit);
    }

    pub fn afterCollect(self: *VM, major: bool) void {
        self.rt.shared.afterCollect(major);
    }

    /// Return the landing area for an exception.
    ///
    /// Makes it's way up the stack looking for a frame that has a handler for
    /// the exception being raised.
    fn unwind(self: *VM, from_fp: usize, from_pc: usize, entry_sp: usize) ?Unwound {
        const throw_to = self.throwTarget();
        var fp = from_fp;
        var pc = from_pc;
        while (true) {
            const iseq = method_mod.codeIseq(self.ec.stack[fp + frame_method]).cast(RISeq);
            if (iseq.handlerFor(pc)) |handler_pc| return .{ .pad = .{ .fp = fp, .pc = handler_pc } };
            if (throw_to == fp) return .{ .leave = fp };

            // Checked before `prev_fp` is read, so the outermost frame's `qnil`
            // sentinel is never decoded as an offset — the same order `leave` uses.
            if (fp == entry_sp) return null;

            pc = self.frameCall(fp).pc - 1;
            fp = @intCast(self.ec.stack[fp + frame_prev_fp].toInt());
        }
    }

    /// Resolve an env handle to the env that is live *now*.
    ///
    /// A handle can go stale: `%ep` is resolved once at frame entry and cached in a
    /// register, and a block records its creator's base at `mkblock` — both before an
    /// escape that may come later. Since an escape publishes the copy in the frame's
    /// `frame_env` slot, reading through that slot turns a stale stack base into the
    /// live heap env. A frame that never escaped stores its own base there, so this is
    /// the identity for it and no caller needs to know which case it is in.
    pub inline fn liveEnv(self: *VM, ep: Value) Value {
        if (!ep.isFixnum()) return ep;
        return self.ec.stack[@as(usize, @intCast(ep.toInt())) - frame_header_len + frame_env];
    }

    fn escapeFrame(self: *VM, frame_fp: usize) !Value {
        const existing = self.ec.stack[frame_fp + frame_env];
        if (existing.isHeapObject()) return existing;

        // Materialize any stack blocks in the frame header before copying to
        // the heap `ArrayBuffer`, so no heap object ever holds a StackBlock.
        if (self.ec.stack[frame_fp + frame_method].isStackBlock()) {
            const reified = try self.materializeBlock(self.ec.stack[frame_fp + frame_method]);
            self.ec.stack[frame_fp + frame_method] = reified;
        }
        if (self.ec.stack[frame_fp + frame_block].isStackBlock()) {
            const reified = try self.materializeBlock(self.ec.stack[frame_fp + frame_block]);
            self.ec.stack[frame_fp + frame_block] = reified;
        }
        if (self.ec.stack[frame_fp + frame_env].isHeapObject()) {
            return self.ec.stack[frame_fp + frame_env];
        }

        const len: usize = frame_header_len + @as(usize, frameSlots(self.ec.stack[frame_fp + frame_method]));
        const buf = try ArrayBuffer.init(self.rt, len);
        buf.cast(ArrayBuffer).len = len;

        const slots = buf.cast(ArrayBuffer).slice();
        for (0..len) |i| {
            const val = self.ec.stack[frame_fp + i];
            // Spill slots past `env_size` are only read from `ec.stack` by
            // `ldrslot`, never from the heap `ArrayBuffer`. Omit any
            // `StackBlock` in a spill slot (e.g. `.fwd_block` across a rescue)
            // so no heap object ever holds a `StackBlock` pointer.
            if (val.isStackBlock()) {
                std.debug.assert(i >= frame_header_len);
                self.rt.heap.writeRef(buf, &slots[i], Value.qnil);
            } else {
                self.rt.heap.writeRef(buf, &slots[i], val);
            }
        }
        // The copy's own env handle named the stack base it was copied from; point it at
        // itself so the copy is self-consistent if anything resolves depth 0 through it.
        self.rt.heap.writeRef(buf, &slots[frame_env], buf);
        // Redirect the live frame onto the copy.
        self.ec.stack[frame_fp + frame_env] = buf;
        return buf;
    }

    fn liveEnvBase(self: *VM, env: Value, from_fp: usize) ?usize {
        var f = from_fp;
        while (true) {
            if (self.ec.stack[f + frame_env] == env) return f + frame_header_len;
            const prev = self.ec.stack[f + frame_prev_fp];
            if (prev.isNil()) return null;
            f = @intCast(prev.toInt());
        }
    }

    /// A proc's `return` to the top level can't go through a lambda made at the top
    /// level too: `lambda { class A; $proc.call; end }.call` raises.
    fn topLevelReturnBlocked(self: *VM, from_fp: usize, target: usize) bool {
        const home = self.ec.stack[target + frame_method];
        if (!home.isLayout(.method) or method_mod.codeIseq(home).cast(RISeq).is_method) return false;
        var f = from_fp;
        while (f > target) {
            const running = self.ec.stack[f + frame_method];
            if (running.isBlock() and running.blockPtr(RBlock).isLambda() and
                self.homeFrame(running, from_fp) == target) return true;
            f = @intCast(self.ec.stack[f + frame_prev_fp].toInt());
        }
        return false;
    }

    /// The frame whose `$~` code running at `fp` sees: its outermost still-live
    /// lexically enclosing frame (normally its method, or an escaped outer block
    /// that is still running on this stack).
    fn svarFrame(self: *VM, fp: usize) usize {
        var cur_fp = fp;
        var code = self.ec.stack[fp + frame_method];
        while (code.isBlock()) {
            const ep = code.blockPtr(RBlock).ep;
            const base = if (ep.isFixnum()) @as(usize, @intCast(ep.toInt())) else self.liveEnvBase(ep, cur_fp) orelse break;
            cur_fp = base - frame_header_len;
            code = self.ec.stack[cur_fp + frame_method];
        }
        return cur_fp;
    }

    fn svarEntry(self: *VM, home: usize) ?*ExecutionContext.Svar {
        self.ec.trimSvars();
        if (!self.frameCall(home).flags.has_svar) return null;
        var i = self.ec.svars.items.len;
        while (i > 0) {
            i -= 1;
            const e = &self.ec.svars.items[i];
            if (e.fp == home) return e;
            if (e.fp < home) break;
        }
        return null;
    }

    /// The user frame a backref read or write is for: a builtin written in Ruby, like
    /// `start_with?`, sets its caller's `$~`, as the C one does in CRuby.
    fn svarCaller(self: *VM) ?usize {
        var fp = self.rubyFrameAt(self.ec.fp orelse return null) orelse return null;
        while (method_mod.codeIseq(self.ec.stack[fp + frame_method]).cast(RISeq).trusted) {
            const prev = self.ec.stack[fp + frame_prev_fp];
            if (prev.isNil()) return null;
            fp = self.rubyFrameAt(@intCast(prev.toInt())) orelse return null;
        }
        return fp;
    }

    pub fn backref(self: *VM) Value {
        const fp = self.svarCaller() orelse return .qnil;
        const e = self.svarEntry(self.svarFrame(fp)) orelse return .qnil;
        return e.backref;
    }

    pub fn setBackref(self: *VM, m: Value) !void {
        const fp = self.svarCaller() orelse return;
        const home = self.svarFrame(fp);
        if (self.svarEntry(home)) |e| {
            e.backref = m;
            return;
        }
        if (m.isNil()) return;
        // Live frames between `home` and the top keep their entries; one already at
        // `home` is a returned frame's.
        const svars = &self.ec.svars;
        var i = svars.items.len;
        while (i > 0 and svars.items[i - 1].fp > home) : (i -= 1) {}
        if (i > 0 and svars.items[i - 1].fp == home) {
            svars.items[i - 1].backref = m;
        } else {
            try svars.insert(self.rt.mem, i, .{ .fp = home, .backref = m });
        }
        var call = self.frameCall(home);
        call.flags.has_svar = true;
        self.ec.stack[home + frame_ret_pc] = call.toValue();
    }

    /// The frame a block's outermost level runs in, if it is still running.
    fn homeFrame(self: *VM, blk: Value, from_fp: usize) ?usize {
        var code = blk;
        while (code.isBlock()) {
            const ep = code.blockPtr(RBlock).ep;
            const base = if (ep.isFixnum()) @as(usize, @intCast(ep.toInt())) else self.liveEnvBase(ep, from_fp) orelse return null;
            code = self.ec.stack[base - frame_header_len + frame_method];
            if (!code.isBlock()) return base - frame_header_len;
        }
        return null;
    }

    inline fn codeIsBlock(code: Value) bool {
        std.debug.assert(code.isBlock() or code.isLayout(.method));
        return (code.raw() & Value.STACK_BLOCK_TAG) != 0 or code.header().bits.layout == .block;
    }

    /// The block `yield` means in the frame at `fp`.
    fn yieldBlock(self: *VM, fp: usize) Value {
        const code = self.ec.stack[fp + frame_method];
        if (codeIsBlock(code)) return code.blockPtr(RBlock).block;
        if (self.frameCall(fp).flags.bmethod) return code.cast(RMethod).body().block;
        return self.ec.stack[fp + frame_block];
    }

    fn isBmethod(code: Value) bool {
        return code.isLayout(.method) and code.cast(RMethod).body().kind == .bmethod;
    }

    /// `instance_exec` and `Proc.new` run a copy of the block they were passed.
    fn sameBlock(self: *VM, passed: Value, running: Value) bool {
        if (passed == running) return true;
        if (!passed.isBlock() or !running.isBlock()) return false;
        const a = passed.blockPtr(RBlock);
        const b = running.blockPtr(RBlock);
        return a.iseq == b.iseq and self.liveEnv(a.ep) == self.liveEnv(b.ep);
    }

    fn breakTarget(self: *VM, from_fp: usize, blk: Value) ?usize {
        const ep = method_mod.codeEp(blk);
        const creator_base = if (ep.isFixnum()) @as(usize, @intCast(ep.toInt())) else self.liveEnvBase(ep, from_fp) orelse return null;
        const creator = creator_base - frame_header_len;
        var f = from_fp;
        while (true) {
            const prev = self.ec.stack[f + frame_prev_fp];
            if (!prev.isFixnum()) return null;
            const p: usize = @intCast(prev.toInt());
            // The block is gone from the frame that took it once that call returned,
            // even if the slots have been reused since.
            if (p == creator) return if (self.sameBlock(self.ec.stack[f + frame_block], blk)) f else null;
            if (p < creator) return null;
            f = p;
        }
    }

    /// Whether leaving straight from `from_fp` to `target_fp` would jump past a
    /// handler, or past this `eval` entirely, so the leave has to go through
    /// `throwLeave`.
    ///
    /// A `rescue` counts: an `ensure` around one is reached only through the rescue
    /// pad's re-raise, since the catch table doesn't nest. `target_fp` below
    /// `entry_sp` means the target sits outside the loop this leave is running in,
    /// reached through a native method that re-entered the VM.
    fn crossesHandler(self: *VM, from_fp: usize, from_pc: usize, target_fp: usize, entry_sp: usize) bool {
        if (target_fp < entry_sp) return true;

        var fp = from_fp;
        var pc = from_pc;
        while (fp != target_fp) {
            if (method_mod.codeIseq(self.ec.stack[fp + frame_method]).cast(RISeq).handlerFor(pc) != null) return true;
            if (fp == entry_sp) return true;
            pc = self.frameCall(fp).pc - 1;
            fp = @intCast(self.ec.stack[fp + frame_prev_fp].toInt());
        }
        // The target frame's own handlers: a plain return emits the `ensure` bodies
        // it skips at the return site, but only the ones in its own scope.
        return method_mod.codeIseq(self.ec.stack[fp + frame_method]).cast(RISeq).handlerFor(pc) != null;
    }

    /// Put a leave from `target` with `result` in flight as a `ThrowData`, CRuby's
    /// `THROW_DATA`. No `rescue` matches one, so every pad on the way re-raises it,
    /// and `unwind` finishes the leave at `target`.
    ///
    /// `message` holds the value, `path` the target, `backtrace` the `errinfo` to put
    /// back once it lands.
    pub fn throwLeave(self: *VM, target: usize, result: Value) Error {
        const exc = RException.init(self.rt, self.rt.cThrowData, result) catch |err| return err;
        const t = exc.cast(RException);
        t.path = Value.fromInt(@intCast(target));
        t.backtrace = self.ec.errinfo;
        self.ec.errinfo = exc;
        return error.RubyException;
    }

    fn throwTarget(self: *VM) ?usize {
        const exc = self.ec.errinfo;
        if (!exc.isHeapObject() or exc.classOf() != self.rt.cThrowData) return null;
        return @intCast(exc.cast(RException).path.toInt());
    }

    /// The landed throw's value.
    fn finishThrow(self: *VM) Value {
        const t = self.ec.errinfo.cast(RException);
        self.ec.errinfo = t.backtrace;
        return t.message;
    }

    /// `run`, finishing a throw that targets its entry frame: the value is the caller's.
    fn runToEntry(self: *VM, entry_sp: usize) Error!Value {
        return self.run(entry_sp) catch |err| {
            if (err == error.RubyException) if (self.throwTarget()) |t| if (t == entry_sp) return self.finishThrow();
            return err;
        };
    }

    const Cursor = struct {
        fp: *usize,
        pc: *usize,
        base: *usize,
        sp: *usize,
        v: *Views,
    };

    /// An error reported from inside the dispatch loop. A Ruby exception moves the loop
    /// to whichever landing pad claims it; anything else, and an exception no pad in
    /// this `eval` claims, is passed on to the caller.
    inline fn intoHandler(self: *VM, err: Error, at: Cursor, entry_sp: usize) Error!void {
        if (err != error.RubyException) return err;
        if (self.throwTarget() == null) self.captureBacktrace(at.fp.*, at.pc.*, .qnil) catch {};
        const landing = switch (self.unwind(at.fp.*, at.pc.*, entry_sp) orelse return error.RubyException) {
            .pad => |pad| pad,
            .leave => |done| {
                if (done == entry_sp) return error.RubyException;
                self.leaveFrame(done, self.finishThrow(), at);
                return;
            },
        };
        at.fp.* = landing.fp;
        at.pc.* = landing.pc;
        at.base.* = landing.fp + frame_header_len;
        // Everything the frame pushed above its slots is gone — the pop that would
        // have balanced it is on the normal path, which is the path not taken. The slots
        // themselves stay, and are where every value the pad reads lives.
        at.sp.* = at.base.* + frameSlots(self.ec.stack[landing.fp + frame_method]);
        self.ec.sp = at.sp.*;
        if (self.ec.block_stack.top_fp_plus1 > self.ec.sp) self.ec.block_stack.trim(self.ec.sp);
        self.ec.fp = landing.fp;
        at.v.method = &self.ec.stack[landing.fp + frame_method];
        at.v.reload();
    }

    /// Push a Ruby frame at `at.sp.*` and switch the dispatch loop's cursor into it.
    inline fn enterFrame(self: *VM, comptime is_block: bool, fc: FrameCall, method: Value, blk: Value, at: Cursor) RtError!void {
        const sp = at.sp.*;
        if (sp + frame_header_len > self.ec.stack.len) {
            self.ec.sp = sp;
            return self.overflow();
        }
        self.ec.stack[sp + frame_prev_fp] = Value.fromInt(@intCast(at.fp.*));
        self.ec.stack[sp + frame_ret_pc] = fc.toValue();
        self.ec.stack[sp + frame_method] = method;
        self.ec.stack[sp + frame_block] = blk;
        self.ec.stack[sp + frame_env] = Value.fromInt(@intCast(sp + frame_header_len));
        self.ec.stack[sp + frame_self] = if (is_block) method.blockPtr(RBlock).self else self.ec.regs[lir.arg(0)];
        at.fp.* = sp;
        at.sp.* = sp + frame_header_len;
        at.base.* = sp + frame_header_len;
        self.ec.sp = at.sp.*;
        self.ec.fp = sp;
        at.v.method = &self.ec.stack[sp + frame_method];
        at.v.reload();
        at.pc.* = 0;
    }

    /// `leave`'s steps for a frame other than the running one: resume its caller after
    /// the call that pushed it, with `result` as that call's value.
    inline fn leaveFrame(self: *VM, done: usize, result: Value, at: Cursor) void {
        if (self.ec.block_stack.top_fp_plus1 > done) self.ec.block_stack.trim(done);
        const fp: usize = @intCast(self.ec.stack[done + frame_prev_fp].toInt());
        const fc = self.frameCall(done);
        at.fp.* = fp;
        at.pc.* = fc.pc;
        at.base.* = fp + frame_header_len;
        at.sp.* = done;
        self.ec.fp = fp;
        self.ec.regs[lir.ret] = result;
        at.v.method = &self.ec.stack[fp + frame_method];
        at.v.reload();
        if (!fc.flags.caller_has_dropargs and fc.callee_overflow > 0) {
            at.sp.* -= @as(usize, fc.callee_overflow) + 1;
        }
        returnSaved(self.ec.stack, at.sp, &self.ec.regs, savedBefore(at.v, at.pc.*));
        self.ec.sp = at.sp.*;
    }

    /// Fatal, so the method's caller can't rescue its way past a broken contract.
    /// The `TypeError` it carries has the backtrace, which says where.
    /// `raiseDeclaredMismatch`, or `raiseBoundTypeMismatch` when the check also took
    /// type argument `arg`, made fatal.
    fn declaredMismatch(self: *VM, val: Value, atoms: object.TypeSet.Bits, class: ?Value, arg: ?shape_mod.BoundType, fp: usize, pc: usize) Error {
        const err = if (arg) |a| shape_mod.raiseBoundTypeMismatch(self.rt, val, atoms, class, a) else self.rt.raiseDeclaredMismatch(val, atoms, class);
        if (err != error.RubyException) return err;
        self.captureBacktrace(fp, pc, .qnil) catch {};
        return self.rt.raiseFatal();
    }

    /// A fatal error's carrier has a backtrace of its own, so this fills in the
    /// exception it carries, as one raised from a native method has none yet.
    fn captureBacktrace(self: *VM, fp0: usize, pc0: usize, extra_v: Value) !void {
        const skip = self.ec.skip_backtrace_frame;
        self.ec.skip_backtrace_frame = false;
        const target = self.rt.unwrapFatal(self.ec.errinfo);
        if (!self.rt.isExceptionInstance(target)) return;
        if (!target.cast(RException).backtrace.isNil()) return;

        const scope = self.rt.newScope();
        defer scope.release();
        const extra = scope.holdRef(extra_v);

        var start_fp = fp0;
        var start_pc = pc0;
        if (skip) {
            const prev = self.ec.stack[start_fp + frame_prev_fp];
            const ret = self.frameCall(start_fp).pc;
            if (prev.isFixnum() and ret != 0) {
                start_fp = @intCast(prev.toInt());
                start_pc = ret - 1;
            }
        }

        // Count frames
        var count: usize = if (extra.get().isHeapObject()) 1 else 0;
        var f = start_fp;
        while (true) {
            count += 1;
            const prev = self.ec.stack[f + frame_prev_fp];
            if (!prev.isFixnum()) break;
            // Same stop as the fill loop below: a native/entry boundary (`ret_pc` 0)
            // ends the trace, so the two walks agree on the frame count.
            if (self.frameCall(f).pc == 0) break;
            f = @intCast(prev.toInt());
        }

        // We're recording iseq + pc + node id + owner, so frame_stride * count.
        const buf = try ArrayBuffer.init(self.rt, RException.frame_stride * count);
        buf.cast(ArrayBuffer).len = RException.frame_stride * count;
        const slots = buf.cast(ArrayBuffer).slice();

        // Then fill in the backtrace
        var i: usize = 0;
        if (extra.get().isHeapObject()) {
            const code = self.ec.stack[start_fp + frame_method];
            const iseq = method_mod.codeIseq(code);
            const node_id: u32 = if (iseq.isHeapObject())
                iseq.cast(RISeq).nodeAt(start_pc) orelse 0
            else
                0;
            self.rt.heap.writeRef(buf, &slots[0], iseq);
            self.rt.heap.writeRef(buf, &slots[1], Value.fromInt(@intCast(start_pc)));
            self.rt.heap.writeRef(buf, &slots[2], Value.fromInt(@intCast(node_id)));
            self.rt.heap.writeRef(buf, &slots[3], extra.get());
            i += RException.frame_stride;
        }
        f = start_fp;
        var pc = start_pc;
        while (true) {
            const code = self.ec.stack[f + frame_method];
            const iseq = method_mod.codeIseq(code);
            const owner = method_mod.codeBacktraceOwner(code);
            const node_id: u32 = if (iseq.isHeapObject())
                iseq.cast(RISeq).nodeAt(pc) orelse 0
            else
                0;
            self.rt.heap.writeRef(buf, &slots[i], iseq);
            self.rt.heap.writeRef(buf, &slots[i + 1], Value.fromInt(@intCast(pc)));
            self.rt.heap.writeRef(buf, &slots[i + 2], Value.fromInt(@intCast(node_id)));
            self.rt.heap.writeRef(buf, &slots[i + 3], owner);
            i += RException.frame_stride;
            const prev = self.ec.stack[f + frame_prev_fp];
            if (!prev.isFixnum()) break;
            const ret: usize = self.frameCall(f).pc;
            if (ret == 0) break;
            pc = ret - 1;
            f = @intCast(prev.toInt());
        }

        // The alloc above may have moved the exception; re-read it, and store through
        // the barrier since it is not a fresh cell.
        const exc = self.rt.unwrapFatal(self.ec.errinfo);
        self.rt.heap.writeRef(exc, &exc.cast(RException).backtrace, buf);
        self.rt.heap.writeRef(exc, &exc.cast(RException).backtrace_locations, buf);
    }

    noinline fn backEdge(self: *VM, sp: usize, fp: usize) RtError!void {
        self.ec.sp = sp;
        self.ec.fp = fp;
        return self.rt.checkInterrupts();
    }

    /// `SystemStackError`
    inline fn overflow(self: *VM) RtError {
        return self.rt.raiseWith(self.rt.eSystemStackError, "stack level too deep");
    }

    fn declaredKeyword(callee_kw: []const Value, name: SymbolId) ?usize {
        for (callee_kw, 0..) |n, j| {
            if (n.toSymbolId() == name) return j;
        }
        return null;
    }

    inline fn bit(j: usize) u64 {
        return @as(u64, 1) << @intCast(j);
    }

    fn declaredKeywordValue(callee_kw: []const Value, key: Value) ?usize {
        for (callee_kw, 0..) |n, j| {
            if (n == key) return j;
        }
        return null;
    }

    fn declaredKeywordId(decl: []const SymbolId, key: Value) ?usize {
        if (!key.isSymbol()) return null;
        return std.mem.indexOfScalar(SymbolId, decl, key.toSymbolId());
    }

    fn checkMissingKeywords(self: *VM, ar: Arity, decl: []const SymbolId, found: u64) RtError!void {
        var missing: std.ArrayList(SymbolId) = .empty;
        defer missing.deinit(self.rt.mem);
        for (decl, 0..) |n, j| {
            if (found & bit(j) == 0 and ar.kwRequiredAt(j)) try missing.append(self.rt.mem, n);
        }
        if (missing.items.len > 0) return self.rt.raiseMissingKeywords(missing.items);
    }

    /// Calling convention state at a call boundary.
    ///
    /// Arguments live in `regs[arg(1)..arg(max_args - 1)]`, and any past that sit on
    /// the stack starting at `base_sp` (`stack[base_sp + (slot - max_args)]`), with
    /// the overflow count pushed as a fixnum on top at `stack[base_sp + overflow]`.
    /// Indexing forward from `base_sp` instead of backward from `sp` keeps slot
    /// lookups invariant when `given` or `sp` changes during splat expansion, `...`
    /// forwarding, `send` shifting, or keyword binding.
    const CallConv = struct {
        vm: *VM,
        /// Stack index where overflow arguments begin (`sp` before any caller overflow).
        base_sp: usize,
        /// Current stack top (`base_sp`, or `base_sp + overflow + 1` when spilled).
        sp: usize,
        /// Number of arguments currently staged (receiver in `arg(0)` excluded).
        given: u16,
        /// Whether the `*rest` Array has already been built into `ec.pending_rest`.
        rest_prebuilt: bool = false,

        const window = lir.max_args - 1;

        inline fn init(vm: *VM, sp: usize, given: u16) CallConv {
            const over = overflowFor(given);
            return .{
                .vm = vm,
                .base_sp = if (over > 0) sp - (over + 1) else sp,
                .sp = sp,
                .given = given,
            };
        }

        inline fn overflowFor(arg_slots: usize) usize {
            return if (arg_slots > window) arg_slots - window else 0;
        }

        /// `gather_rest` indexes the caller's overflow run by the given count, so a
        /// `*rest` callee must find it as the caller pushed it.
        inline fn restOwnsRun(self: CallConv, ar: Arity) bool {
            return ar.has_rest and !ar.forwards and overflowFor(self.given) > 0;
        }

        /// Words `leave` pops under the frame when the call site has no `dropargs`.
        inline fn calleeOverflow(self: CallConv) u8 {
            return if (self.sp > self.base_sp) @intCast(@min(self.sp - self.base_sp - 1, 255)) else 0;
        }

        /// Read 0-indexed argument `i` (`0` is `arg(1)`).
        inline fn get(self: CallConv, i: usize) Value {
            return if (i < window)
                self.vm.ec.regs[lir.arg(@intCast(1 + i))]
            else
                self.vm.ec.stack[self.base_sp + (i - window)];
        }

        /// Write 0-indexed argument `i` (`0` is `arg(1)`). Caller has ensured stack capacity
        /// via `setCalleeSlots` when `i >= window`.
        inline fn set(self: CallConv, i: usize, val: Value) void {
            if (i < window) {
                self.vm.ec.regs[lir.arg(@intCast(1 + i))] = val;
            } else {
                self.vm.ec.stack[self.base_sp + (i - window)] = val;
            }
        }

        /// Fill 0-indexed argument slots `[from, to)` with `val`.
        inline fn fill(self: CallConv, from: usize, to: usize, val: Value) void {
            const reg_end = @min(to, window);
            var i = from;
            while (i < reg_end) : (i += 1) {
                self.vm.ec.regs[lir.arg(@intCast(1 + i))] = val;
            }
            var s: usize = @max(window, from);
            while (s < to) : (s += 1) {
                self.vm.ec.stack[self.base_sp + (s - window)] = val;
            }
        }

        /// Ensure stack room for `callee_slots` argument slots (excluding receiver),
        /// write the callee overflow count if it spills, and update `sp`.
        inline fn setCalleeSlots(self: *CallConv, callee_slots: usize) RtError!void {
            const callee_over = overflowFor(callee_slots);
            if (callee_over > 0) {
                if (self.base_sp + callee_over + 1 > self.vm.ec.stack.len) {
                    return error.RubyException;
                }
                self.vm.ec.stack[self.base_sp + callee_over] = Value.fromInt(@intCast(callee_over));
                self.sp = self.base_sp + callee_over + 1;
            }
        }

        /// Reserve a zero-count overflow slot for a dynamic `dropargs` when a splat or
        /// `...` forward consumed its tail straight into `pending_rest`.
        inline fn pushZeroOverflow(self: *CallConv) RtError!void {
            if (self.sp + 1 > self.vm.ec.stack.len) return self.vm.overflow();
            self.vm.ec.stack[self.sp] = Value.fromInt(0);
            self.sp += 1;
            self.base_sp = self.sp;
            self.vm.ec.sp = self.sp;
        }

        /// Forward this frame's incoming arguments (`bar(...)`) past its leading requireds.
        fn forwardFromFrame(self: *CallConv, fp: usize, target: Value, missing: ?SymbolId) RtError!void {
            const vm = self.vm;
            const fwd_method = vm.ec.stack[fp + frame_method];
            std.debug.assert(fwd_method.header().bits.layout == .method);
            const first: usize = @as(usize, @intCast(fwd_method.cast(RMethod).body().arity().required)) + 1;
            const s = first - 1;
            const fwd_argc: usize = vm.frameCall(fp).argc;
            const fwd_count = fwd_argc - first;
            const def = target.cast(RMethod).body();
            const a = def.arity();

            const Fwd = struct {
                vm: *VM,
                fp: usize,
                argc: usize,
                first: usize,
                fn at(src: @This(), i: usize) Value {
                    const p = src.first + i;
                    return if (p < lir.max_args)
                        src.vm.ec.regs[lir.arg(@intCast(1 + i))]
                    else
                        src.vm.ec.stack[src.fp - (src.argc - p + 1)];
                }
            };

            if ((def.kind == .iseq or def.kind == .bmethod) and a.has_rest and !a.forwards and missing == null and !hasKeywordTail(a)) {
                const lead: usize = a.required;
                const post: usize = a.post;
                if (lead >= lir.max_args) {
                    return vm.rt.raisef(vm.rt.eNotImplementedError, "more than {d} required parameters before a splat is not supported yet", .{window});
                }
                if (fwd_count < lead + post) {
                    return vm.rt.raiseArityAtLeast(fwd_count, lead + post);
                }
                try self.bindOptionalTailFrom(a, fwd_count, Fwd{ .vm = vm, .fp = fp, .argc = fwd_argc, .first = first });
                self.given = @intCast(fwd_count);
                try self.pushZeroOverflow();
            } else {
                var pushed: usize = 0;
                var p: usize = lir.max_args;
                while (p < fwd_argc) : (p += 1) {
                    const val = vm.ec.stack[fp - (fwd_argc - p + 1)];
                    const dst = p - s;
                    if (dst < lir.max_args) {
                        vm.ec.regs[lir.arg(@intCast(dst))] = val;
                    } else {
                        if (self.sp + 1 > vm.ec.stack.len) return vm.overflow();
                        vm.ec.stack[self.sp] = val;
                        self.sp += 1;
                        pushed += 1;
                    }
                }
                if (self.sp + 1 > vm.ec.stack.len) return vm.overflow();
                vm.ec.stack[self.sp] = Value.fromInt(@intCast(pushed));
                self.sp += 1;
                vm.ec.sp = self.sp;
                self.given = @intCast(fwd_count);
            }
        }

        /// Expand a call-site splat (`foo(*args)`), or pre-gather it directly into
        /// `pending_rest` when the callee takes `*rest`.
        fn expandSplat(self: *CallConv, info: CallInfo, target: Value, missing: ?SymbolId) RtError!void {
            const vm = self.vm;
            const splat_slot: usize = info.argc - 1;
            const def = target.cast(RMethod).body();
            const a = def.arity();
            const kw_at_end = info.flags.has_kw or info.flags.has_kwsplat;

            if ((def.kind == .iseq or def.kind == .bmethod) and a.has_rest and !a.forwards and !kw_at_end and missing == null) {
                const lead: usize = a.required;
                const post: usize = a.post;
                if (lead >= lir.max_args) {
                    return vm.rt.raisef(vm.rt.eNotImplementedError, "more than {d} required parameters before a splat is not supported yet", .{window});
                }
                const prefix = splat_slot - 1;
                const scope = vm.rt.newScope();
                defer scope.release();
                const held = scope.hold(RArray, vm.ec.regs[splat_slot]);
                const total = prefix + held.ptr().len();
                if (total < lead + post) {
                    return vm.rt.raiseArityAtLeast(total, lead + post);
                }
                const Src = struct {
                    vm: *VM,
                    prefix: usize,
                    splat: @TypeOf(held),
                    fn at(src: @This(), i: usize) Value {
                        return if (i < src.prefix)
                            src.vm.ec.regs[lir.arg(@intCast(1 + i))]
                        else
                            src.splat.ptr().get(@intCast(i - src.prefix)) catch unreachable;
                    }
                };
                try self.bindOptionalTailFrom(a, total, Src{ .vm = vm, .prefix = prefix, .splat = held });
                self.given = @intCast(total);
                try self.pushZeroOverflow();
            } else {
                const arr = vm.ec.regs[splat_slot].cast(RArray);
                const n = arr.len();
                const reg_win = @min(n, lir.max_args - splat_slot);
                for (0..reg_win) |ix| vm.ec.regs[splat_slot + ix] = arr.get(@intCast(ix)) catch unreachable;

                const over = n - reg_win;
                if (self.sp + over + 1 > vm.ec.stack.len or splat_slot + n > FrameCall.max_argc) {
                    return vm.overflow();
                }
                self.base_sp = self.sp;
                for (reg_win..n) |ix| {
                    vm.ec.stack[self.sp] = arr.get(@intCast(ix)) catch unreachable;
                    self.sp += 1;
                }
                vm.ec.stack[self.sp] = Value.fromInt(@intCast(over));
                self.sp += 1;
                vm.ec.sp = self.sp;
                self.given = @intCast(splat_slot - 1 + n);
            }
        }

        /// Drop the leading method-name argument for `send`/`__send__`/`public_send`
        /// and shift all remaining arguments left by one slot.
        fn shiftForSend(self: *CallConv) void {
            var j: usize = 0;
            while (j + 1 < self.given) : (j += 1) {
                self.set(j, self.get(j + 1));
            }
            self.given -= 1;
            if (self.sp > self.base_sp) {
                const over = overflowFor(self.given);
                self.vm.ec.stack[self.base_sp + over] = Value.fromInt(@intCast(over));
                self.sp = self.base_sp + over + 1;
                self.vm.ec.sp = self.sp;
            }
        }

        /// Prepend the missing method's symbol in front of the arguments for `method_missing`.
        fn unshiftMethodMissing(self: *CallConv, fp: usize, name: SymbolId, info: CallInfo, def: *const RMethodDef) RtError!void {
            if (self.given + 1 <= window) {
                var i: usize = self.given;
                while (i >= 1) : (i -= 1) self.set(i, self.get(i - 1));
                self.set(0, Value.fromSymbolId(name));
                self.given += 1;
                return;
            }
            const vm = self.vm;
            const mm = def.arity();
            const kw_flags = if (info.flags.has_forward) CallInfo.fromValue(vm.forwardedCall(fp)).flags else info.flags;
            const has_kw = kw_flags.has_kw or kw_flags.has_kwsplat;
            if ((def.kind == .iseq or def.kind == .bmethod) and mm.has_rest and !mm.forwards and !has_kw) {
                if (!mm.acceptsPositional(self.given + 1)) {
                    return vm.rt.raiseArityFor(mm, self.given + 1);
                }
                const Src = struct {
                    cc: CallConv,
                    name: SymbolId,
                    fn at(src: @This(), i: usize) Value {
                        if (i == 0) return Value.fromSymbolId(src.name);
                        return src.cc.get(i - 1);
                    }
                };
                try self.bindOptionalTailFrom(mm, self.given + 1, Src{ .cc = self.*, .name = name });
                self.given += 1;
            } else {
                return vm.rt.raiseWith(vm.rt.eNotImplementedError, "method_missing past the argument-register window without a rest to take the arguments");
            }
        }

        /// Bind `total` positional arguments from `src.at(i)` for a callee with an
        /// optional tail (`optional > 0` with `*rest` or `post`).
        fn bindOptionalTailFrom(self: *CallConv, ar: Arity, total: usize, src: anytype) RtError!void {
            const vm = self.vm;
            const lead: usize = ar.required;
            const post: usize = ar.post;
            std.debug.assert(total >= lead + post);
            const head = lead + @min(total - lead - post, ar.optional);
            const opt_end = lead + ar.optional;
            std.debug.assert(opt_end <= window);

            if (ar.has_rest) {
                const scope = vm.rt.newScope();
                defer scope.release();
                const rest = scope.hold(RArray, try RArray.init(vm.rt, total - head, vm.rt.cArray));
                for (head..total) |i| try rest.ptr().push(vm.rt, src.at(i));
                vm.ec.pending_rest = rest.get();
                self.rest_prebuilt = true;
            }

            var staged: [lir.max_args]Value = undefined;
            for (0..head) |i| staged[i] = src.at(i);
            var posts: [lir.max_args]Value = undefined;
            if (!ar.has_rest) {
                std.debug.assert(opt_end + post <= window);
                for (0..post) |j| posts[j] = src.at(total - post + j);
            }

            for (0..head) |i| self.set(i, staged[i]);
            self.fill(head, opt_end, Value.absent);
            if (!ar.has_rest) {
                for (0..post) |j| self.set(opt_end + j, posts[j]);
            }
        }

        /// Bind positional arguments already staged in `self`.
        fn bindOptionalTail(self: *CallConv, ar: Arity, positional: usize) RtError!void {
            const Src = struct {
                cc: CallConv,
                fn at(src: @This(), i: usize) Value {
                    return src.cc.get(i);
                }
            };
            return self.bindOptionalTailFrom(ar, positional, Src{ .cc = self.* });
        }

        /// Fill unpassed optional positional slots with `absent`, and reserve callee
        /// overflow space when the callee declares more parameters than fit in registers.
        fn fillAbsentParams(self: *CallConv, ar: Arity, positional: usize) RtError!void {
            const opt_end: usize = ar.required + ar.optional;
            const reg_end = @min(opt_end, window);
            var i: usize = positional;
            while (i < reg_end) : (i += 1) {
                self.vm.ec.regs[lir.arg(@intCast(1 + i))] = Value.absent;
            }

            const callee_slots = ar.argc() - 1;
            if (callee_slots > window and !self.restOwnsRun(ar)) {
                try self.setCalleeSlots(callee_slots);
                var s: usize = @max(window, positional);
                while (s < opt_end) : (s += 1) {
                    self.vm.ec.stack[self.base_sp + (s - window)] = Value.absent;
                }
            }

            if (std.debug.runtime_safety) {
                const declared = @min(@as(usize, ar.argc()), lir.max_args);
                var k: usize = 1;
                while (k < declared) : (k += 1) std.debug.assert(self.vm.ec.regs[lir.arg(@intCast(k))] != Value.qundef);
            }
        }

        /// Convert keyword arguments at the end of the call into a single positional `Hash`
        /// argument for a callee that declares no keywords.
        fn keywordsToHash(self: *CallConv, site: Value, splat: bool) RtError!void {
            const vm = self.vm;

            if (splat) {
                const last = self.given - 1;
                const src = self.get(last);
                if (!src.isHash()) {
                    return vm.rt.raiseWith(vm.rt.eNotImplementedError, "`**` on a non-Hash is not supported yet");
                }
                if (src.cast(RHash).size() == 0) {
                    self.given -= 1;
                    if (self.sp > self.base_sp) {
                        const over = overflowFor(self.given);
                        self.vm.ec.stack[self.base_sp + over] = Value.fromInt(@intCast(over));
                        self.sp = self.base_sp + over + 1;
                        self.vm.ec.sp = self.sp;
                    }
                    return;
                }
                self.set(last, try RHash.copy(vm.rt, src, vm.rt.cHash));
                return;
            }

            const site_names = CallInfo.kwNamesOf(site);
            const n = site_names.len;
            var stack_names: [64]SymbolId = undefined;
            const heap_names = if (n > stack_names.len) try vm.rt.mem.alloc(SymbolId, n) else null;
            defer if (heap_names) |hn| vm.rt.mem.free(hn);
            const names = if (heap_names) |hn| hn else stack_names[0..n];
            @memcpy(names, site_names);

            const first: usize = self.given - n;
            const scope = vm.rt.newScope();
            defer scope.release();
            const h = scope.hold(RHash, try RHash.init(vm.rt, n, vm.rt.cHash));
            for (names, first..) |name, idx| {
                try h.ptr().put(vm.rt, Value.fromSymbolId(name), self.get(idx));
            }
            self.set(first, h.get());
            self.given = @intCast(first + 1);
            if (self.sp > self.base_sp) {
                const over = overflowFor(self.given);
                self.vm.ec.stack[self.base_sp + over] = Value.fromInt(@intCast(over));
                self.sp = self.base_sp + over + 1;
                self.vm.ec.sp = self.sp;
            }
        }

        /// Reconcile a call's named keywords with the callee's declared ones.
        fn bindKeywords(
            self: *CallConv,
            ar: Arity,
            positional: usize,
            caller_kw: []const SymbolId,
            callee_kw: []const Value,
        ) RtError!void {
            const vm = self.vm;
            const first: usize = ar.required + ar.optional;
            std.debug.assert(positional <= first);

            const caller_over = overflowFor(self.given);
            const callee_slots = ar.argc() - 1;
            const callee_over = overflowFor(callee_slots);

            // Fast path: keyword lists match 1-for-1 and no optional positional was omitted.
            if (positional == first and caller_kw.len == callee_kw.len and caller_over == callee_over) {
                var same = true;
                for (caller_kw, callee_kw) |a, b| {
                    if (a != b.toSymbolId()) {
                        same = false;
                        break;
                    }
                }
                if (same) return;
            }

            var matched: u64 = 0;
            var slot_of: [64]u16 = undefined;
            for (caller_kw, 0..) |name, k| {
                const j = declaredKeyword(callee_kw, name) orelse {
                    var unknown: std.ArrayList(SymbolId) = .empty;
                    defer unknown.deinit(vm.rt.mem);
                    for (caller_kw) |n| {
                        if (declaredKeyword(callee_kw, n) == null) try unknown.append(vm.rt.mem, n);
                    }
                    return vm.rt.raiseUnknownKeywords(unknown.items);
                };
                if (j < slot_of.len) slot_of[j] = @intCast(k);
                if (j < 64) matched |= bit(j);
            }

            var missing: std.ArrayList(SymbolId) = .empty;
            defer missing.deinit(vm.rt.mem);
            for (callee_kw, 0..) |n, j| {
                if (!ar.kwRequiredAt(j)) continue;
                if (std.mem.indexOfScalar(SymbolId, caller_kw, n.toSymbolId()) == null) {
                    try missing.append(vm.rt.mem, n.toSymbolId());
                }
            }
            if (missing.items.len > 0) return vm.rt.raiseMissingKeywords(missing.items);

            var final_values: [64]Value = undefined;
            for (0..callee_kw.len) |j| {
                final_values[j] = if (j < 64 and (matched & bit(j) != 0))
                    self.get(positional + slot_of[j])
                else
                    Value.absent;
            }

            try self.setCalleeSlots(callee_slots);
            self.fill(positional, first, Value.absent);
            for (0..callee_kw.len) |j| {
                self.set(first + j, final_values[j]);
            }
        }

        /// Reconcile a `**hash` keyword splat with a callee that has no keyword/rest tail.
        fn bindKeywordHash(
            self: *CallConv,
            ar: Arity,
            callee_kw: []const Value,
        ) RtError!void {
            const vm = self.vm;
            const hash = self.get(self.given - 1);
            if (!hash.isHash()) {
                return vm.rt.raiseWith(vm.rt.eNotImplementedError, "`**` on a non-Hash is not supported yet");
            }
            const h = hash.cast(RHash);

            if (callee_kw.len == 0) {
                if (h.size() == 0) return;
                return vm.rt.raiseWith(vm.rt.eNotImplementedError, "`**` into a method declaring no keywords is not supported yet");
            }

            const first: usize = ar.required + ar.optional;

            var vals: [64]Value = undefined;
            var found: u64 = 0;
            var n_found: usize = 0;
            var it = h.iterator();
            while (it.next() catch unreachable) |pair| {
                const j = declaredKeywordValue(callee_kw, pair.key) orelse continue;
                if (found & bit(j) == 0) n_found += 1;
                found |= bit(j);
                if (j < vals.len) vals[j] = pair.value;
            }

            var missing: std.ArrayList(SymbolId) = .empty;
            defer missing.deinit(vm.rt.mem);
            for (callee_kw, 0..) |n, j| {
                if (found & bit(j) == 0 and ar.kwRequiredAt(j)) try missing.append(vm.rt.mem, n.toSymbolId());
            }
            if (missing.items.len > 0) return vm.rt.raiseMissingKeywords(missing.items);

            if (n_found != h.size()) {
                var unknown: std.ArrayList(SymbolId) = .empty;
                defer unknown.deinit(vm.rt.mem);
                var extra = h.iterator();
                while (extra.next() catch unreachable) |pair| {
                    if (declaredKeywordValue(callee_kw, pair.key) != null) continue;
                    if (!pair.key.isSymbol()) {
                        return vm.rt.raiseWith(vm.rt.eNotImplementedError, "a non-Symbol key in `**` is not supported yet");
                    }
                    try unknown.append(vm.rt.mem, pair.key.toSymbolId());
                }
                return vm.rt.raiseUnknownKeywords(unknown.items);
            }

            const callee_slots = ar.argc() - 1;
            try self.setCalleeSlots(callee_slots);
            self.fill(self.given - 1, first, Value.absent);
            for (callee_kw, 0..) |_, j| {
                self.set(first + j, if (found & bit(j) != 0) vals[j] else Value.absent);
            }
        }

        /// Reconcile keywords for a callee with `**kw_rest`, or keywords alongside `*rest`/`post`.
        fn bindKeywordTail(
            self: *CallConv,
            ar: Arity,
            callee_kw: []const Value,
            site: ?Value,
            splat: bool,
        ) RtError!void {
            const vm = self.vm;
            var decl_buf: [64]SymbolId = undefined;
            for (callee_kw, 0..) |n, j| decl_buf[j] = n.toSymbolId();
            const decl = decl_buf[0..callee_kw.len];

            const scope = vm.rt.newScope();
            defer scope.release();
            const held_site = scope.holdRef(site orelse Value.qnil);
            const kw_count: usize = if (splat) 1 else if (site) |s| CallInfo.kwNamesOf(s).len else 0;
            const positional = self.given - kw_count;

            var vals: [64]handle.Ref = undefined;
            var found: u64 = 0;
            var swept = scope.holdRef(Value.qnil);

            if (splat) {
                const src = self.get(self.given - 1);
                if (!src.isHash()) {
                    return vm.rt.raiseWith(vm.rt.eNotImplementedError, "`**` on a non-Hash is not supported yet");
                }
                const h = scope.hold(RHash, src);
                var n_found: usize = 0;
                var it = h.ptr().iterator();
                while (it.next() catch unreachable) |pair| {
                    const j = declaredKeywordId(decl, pair.key) orelse continue;
                    if (found & bit(j) == 0) n_found += 1;
                    found |= bit(j);
                    vals[j] = scope.holdRef(pair.value);
                }
                try vm.checkMissingKeywords(ar, decl, found);
                if (n_found != h.ptr().size() and !ar.kw_rest) {
                    var unknown: std.ArrayList(SymbolId) = .empty;
                    defer unknown.deinit(vm.rt.mem);
                    var extra = h.ptr().iterator();
                    while (extra.next() catch unreachable) |pair| {
                        if (declaredKeywordId(decl, pair.key) != null) continue;
                        if (!pair.key.isSymbol()) {
                            return vm.rt.raiseWith(vm.rt.eNotImplementedError, "a non-Symbol key in `**` is not supported yet");
                        }
                        try unknown.append(vm.rt.mem, pair.key.toSymbolId());
                    }
                    return vm.rt.raiseUnknownKeywords(unknown.items);
                }
                if (ar.kw_rest) {
                    swept = scope.holdRef(try RHash.copy(vm.rt, h.get(), vm.rt.cHash));
                    for (decl, 0..) |name, j| {
                        if (found & bit(j) != 0) _ = try swept.get().cast(RHash).delete(vm.rt, Value.fromSymbolId(name));
                    }
                }
            } else {
                const names_len = if (site) |s| CallInfo.kwNamesOf(s).len else 0;
                var leftover: usize = 0;
                for (0..names_len) |k| {
                    const name = CallInfo.kwNamesOf(held_site.get())[k];
                    const value = self.get(positional + k);
                    const j = std.mem.indexOfScalar(SymbolId, decl, name) orelse {
                        leftover += 1;
                        continue;
                    };
                    found |= bit(j);
                    vals[j] = scope.holdRef(value);
                }
                try vm.checkMissingKeywords(ar, decl, found);
                if (leftover > 0 and !ar.kw_rest) {
                    var unknown: std.ArrayList(SymbolId) = .empty;
                    defer unknown.deinit(vm.rt.mem);
                    for (CallInfo.kwNamesOf(held_site.get())) |n| {
                        if (std.mem.indexOfScalar(SymbolId, decl, n) == null) try unknown.append(vm.rt.mem, n);
                    }
                    return vm.rt.raiseUnknownKeywords(unknown.items);
                }
                if (ar.kw_rest) {
                    swept = scope.holdRef(try RHash.init(vm.rt, leftover, vm.rt.cHash));
                    for (0..names_len) |k| {
                        const name = CallInfo.kwNamesOf(held_site.get())[k];
                        if (std.mem.indexOfScalar(SymbolId, decl, name) != null) continue;
                        const value = self.get(positional + k);
                        try swept.get().cast(RHash).put(vm.rt, Value.fromSymbolId(name), value);
                    }
                }
            }

            const tail = ar.has_rest or hasOptionalTail(ar);
            if (!self.rest_prebuilt and tail) {
                try self.bindOptionalTail(ar, positional);
            }

            const callee_slots = ar.argc() - 1;
            const first: usize = ar.required + ar.optional + (if (ar.has_rest) 0 else ar.post);

            try self.setCalleeSlots(callee_slots);
            for (0..decl.len) |j| {
                self.set(first + j, if (found & bit(j) != 0) vals[j].get() else Value.absent);
            }
            if (ar.kw_rest) {
                self.set(first + decl.len, swept.get());
            }
            if (!self.rest_prebuilt and !tail) {
                try self.fillAbsentParams(ar, positional);
            }
            self.rest_prebuilt = self.rest_prebuilt or ar.has_rest;
        }

        /// Reconcile keywords, arity, and optional/rest parameters for a resolved call target.
        /// Holds `target_inout` across any allocation and reloads `v`.
        fn bindForCallee(
            self: *CallConv,
            fp: usize,
            info: CallInfo,
            site_val: Value,
            target_inout: *Value,
            def_inout: **RMethodDef,
            v: *Views,
        ) RtError!void {
            const vm = self.vm;
            const def = def_inout.*;
            const ar = def.arity();
            const callee_kw: []Value = if (def.kind == .iseq or def.kind == .bmethod) def.iseq().cast(RISeq).kwNameSlice() else &.{};

            var kw_site: ?Value = if (!ar.forwards and (info.flags.has_kw or info.flags.has_kwsplat or
                info.flags.has_forward or callee_kw.len > 0))
                (if (info.flags.has_forward) vm.forwardedCall(fp) else site_val)
            else
                null;
            var kw_splat = if (kw_site) |s| CallInfo.fromValue(s).flags.has_kwsplat else false;
            const kw_tail = (def.kind == .iseq or def.kind == .bmethod) and hasKeywordTail(ar);
            const block_kw_splat = def.kind == .block_call and kw_splat and blk_kw: {
                const bar = method_mod.codeIseq(vm.ec.regs[lir.arg(0)]).cast(RISeq).arity;
                break :blk_kw hasKeywordTail(bar) or bar.keywords() > 0;
            };

            if (kw_site != null and callee_kw.len == 0 and !kw_tail and !block_kw_splat and
                (kw_splat or CallInfo.kwNamesOf(kw_site.?).len > 0))
            {
                vm.ec.sp = self.sp;
                const scope = vm.rt.newScope();
                defer scope.release();
                const held_target = scope.holdRef(target_inout.*);
                const converted = self.keywordsToHash(kw_site.?, kw_splat);
                target_inout.* = held_target.get();
                def_inout.* = target_inout.cast(RMethod).body();
                v.reload();
                try converted;
                kw_site = null;
                kw_splat = false;
            }

            const kw_named = kw_site != null and !kw_splat and (info.flags.has_kw or callee_kw.len > 0 or kw_tail);
            const kw_count: usize = if (kw_splat) 1 else if (kw_named) CallInfo.kwNamesOf(kw_site.?).len else 0;

            if (kw_splat and !kw_tail and !block_kw_splat) {
                vm.ec.sp = self.sp;
                try self.bindKeywordHash(ar, callee_kw);
            }

            if (!ar.acceptsPositional(self.given - kw_count)) {
                vm.ec.sp = self.sp;
                return vm.rt.raiseArityFor(ar, self.given - kw_count);
            }

            if (kw_named and !kw_tail) {
                vm.ec.sp = self.sp;
                try self.bindKeywords(ar, self.given - kw_count, CallInfo.kwNamesOf(kw_site.?), callee_kw);
            }

            if (kw_tail) {
                vm.ec.sp = self.sp;
                const scope = vm.rt.newScope();
                defer scope.release();
                const held_target = scope.holdRef(target_inout.*);
                const bound = self.bindKeywordTail(ar, callee_kw, if (kw_named or kw_splat) kw_site else null, kw_splat);
                target_inout.* = held_target.get();
                def_inout.* = target_inout.cast(RMethod).body();
                v.reload();
                try bound;
            } else if ((def_inout.*.kind == .iseq or def_inout.*.kind == .bmethod) and hasOptionalTail(ar)) {
                if (!self.rest_prebuilt) {
                    std.debug.assert(kw_count == 0);
                    vm.ec.sp = self.sp;
                    const scope = vm.rt.newScope();
                    defer scope.release();
                    const held_target = scope.holdRef(target_inout.*);
                    const bound = self.bindOptionalTail(ar, self.given);
                    target_inout.* = held_target.get();
                    def_inout.* = target_inout.cast(RMethod).body();
                    v.reload();
                    try bound;
                }
            } else if ((def_inout.*.kind == .iseq or def_inout.*.kind == .bmethod) and !kw_named and !kw_splat) {
                if (ar.optional > 0 or ar.argc() > lir.max_args) {
                    try self.fillAbsentParams(ar, self.given);
                }
            }
        }
    };

    /// Bind a block's arguments, already in `arg(1)..`: a lambda's as strictly as a
    /// method's, a proc's the forgiving way, one Array spread over its parameters and
    /// any missing ones nil. Shared by `yield` and `Proc#call`. It may allocate, so
    /// the caller reloads its views after.
    fn bindBlockArgs(self: *VM, base_sp: usize, sp: usize, blk: Value, lambda: bool, given_in: usize, kwsplat: bool) RtError!CallConv {
        const regs = &self.ec.regs;
        const iseq = method_mod.codeIseq(blk).cast(RISeq);
        const ar = iseq.arity;
        var cc: CallConv = .{ .vm = self, .base_sp = base_sp, .sp = sp, .given = @intCast(given_in) };
        if (hasKeywordTail(ar)) {
            if (lambda) {
                const kw_count: usize = if (kwsplat) 1 else 0;
                const pos = if (cc.given >= kw_count) cc.given - kw_count else 0;
                if (!ar.acceptsPositional(pos)) return self.rt.raiseArityFor(ar, pos);
            }
            const scope = self.rt.newScope();
            defer scope.release();
            const held = scope.holdRef(blk);
            if (!lambda) try self.adjustProcPositionals(&cc, ar, kwsplat, !kwsplat);
            const callee_kw = method_mod.codeIseq(held.get()).cast(RISeq).kwNameSlice();
            try cc.bindKeywordTail(ar, callee_kw, null, kwsplat);
            return cc;
        }
        if (ar.keywords() > 0) {
            const callee_kw = iseq.kwNameSlice();
            const kw: ?Value = if (kwsplat and cc.given > 0) cc.get(cc.given - 1) else null;
            var pos: usize = cc.given - @intFromBool(kw != null);
            if (lambda) {
                if (!ar.acceptsPositional(pos)) return self.rt.raiseArityFor(ar, pos);
            } else {
                const slots: usize = ar.argc() - 1;
                if (slots > CallConv.window) try cc.setCalleeSlots(slots);
                const max: usize = ar.required + ar.optional;
                if (kw == null and pos == 1) {
                    if (blockAutosplatLen(ar, regs[lir.arg(1)])) |n| {
                        // Nothing here allocates, so the Array in `arg(1)` stays good.
                        const arr = regs[lir.arg(1)].cast(RArray);
                        pos = @min(n, max);
                        for (0..pos) |i| cc.set(i, arr.slice()[i]);
                    }
                }
                pos = @min(pos, max);
                if (pos < ar.required) {
                    cc.fill(pos, ar.required, .qnil);
                    pos = ar.required;
                }
            }
            if (kw) |hash| {
                cc.set(pos, hash);
                cc.given = @intCast(pos + 1);
                try cc.bindKeywordHash(ar, callee_kw);
            } else {
                cc.given = @intCast(pos);
                try cc.bindKeywords(ar, pos, &.{}, callee_kw);
            }
            return cc;
        }
        if (ar.optional > 0) {
            if (lambda) {
                if (!ar.acceptsPositional(cc.given)) return self.rt.raiseArityFor(ar, cc.given);
            } else {
                try self.adjustProcPositionals(&cc, ar, false, !kwsplat);
            }
            if (!cc.rest_prebuilt) {
                if (hasOptionalTail(ar)) try cc.bindOptionalTail(ar, cc.given) else try cc.fillAbsentParams(ar, cc.given);
            }
            return cc;
        }
        if (ar.packs) {
            if (cc.given == 1) {
                regs[lir.arg(2)] = Value.fromInt(1);
                cc.given = 2;
                return cc;
            }
            self.ec.sp = sp;
            const packed_value = try self.packArgs(regs[lir.arg(1)..][0..cc.given]);
            regs[lir.arg(1)] = packed_value;
            regs[lir.arg(2)] = Value.fromInt(@intCast(cc.given));
            cc.given = 2;
            return cc;
        }
        if (lambda) {
            if (!ar.acceptsPositional(cc.given)) return self.rt.raiseArityFor(ar, cc.given);
        } else if (cc.given == 1 and !(kwsplat and ar.has_rest)) {
            // A call that passes keywords, even none, keeps an Array whole for a rest.
            if (blockAutosplatLen(ar, regs[lir.arg(1)])) |n| {
                if (n + 1 <= lir.max_args or !ar.has_rest) {
                    // A rest-less block discards what it has no parameter for.
                    const slots: usize = ar.argc() - 1;
                    const m = if (n + 1 <= lir.max_args) n else @min(n, slots);
                    if (slots > CallConv.window) try cc.setCalleeSlots(slots);
                    // The Array itself lives in `arg(1)`, the first slot written;
                    // nothing here allocates, so the pointer stays good.
                    const arr = regs[lir.arg(1)].cast(RArray);
                    for (0..m) |i| cc.set(i, arr.slice()[i]);
                    cc.given = @intCast(m);
                } else {
                    // Too wide to spread, but the tail has a rest to go into: build
                    // that Array here and let `gather_rest` claim it out of
                    // `pending_rest`, the hand-off a splat call makes to a variadic
                    // callee. Nothing spills, so the yield site needs no cleanup.
                    const lead: usize = ar.required;
                    if (lead >= lir.max_args or n + 1 > FrameCall.max_argc) {
                        return self.overflow();
                    }
                    self.ec.sp = sp;
                    const scope = self.rt.newScope();
                    defer scope.release();
                    const held = scope.hold(RArray, regs[lir.arg(1)]);
                    // Posts ride on the end; the prologue pops them back off.
                    const rest = scope.hold(RArray, try RArray.init(self.rt, n - lead, self.rt.cArray));
                    for (lead..n) |i| try rest.ptr().push(self.rt, held.ptr().get(@intCast(i)) catch unreachable);
                    // After the allocating walk, so a collection cannot catch the
                    // window half-claiming the Array's elements.
                    for (0..lead) |i| regs[lir.arg(@intCast(i + 1))] = held.ptr().get(@intCast(i)) catch unreachable;

                    self.ec.pending_rest = rest.get();
                    cc.rest_prebuilt = true;
                    cc.given = @intCast(n);
                }
            }
        }

        const callee_slots = ar.argc() - 1;
        if (callee_slots > CallConv.window and !cc.restOwnsRun(ar)) try cc.setCalleeSlots(callee_slots);
        cc.fill(cc.given, ar.required, .qnil);
        return cc;
    }

    /// A proc's forgiving positionals ahead of keyword binding: one Array spread over
    /// the parameters, missing ones nil, and extras dropped when no rest takes them.
    /// A trailing keyword Hash stays last.
    fn adjustProcPositionals(self: *VM, cc: *CallConv, ar: Arity, kwsplat: bool, autosplat: bool) RtError!void {
        const regs = &self.ec.regs;
        const window = CallConv.window;
        const kw: ?Value = if (kwsplat and cc.given > 0) cc.get(cc.given - 1) else null;
        var pos: usize = cc.given - @intFromBool(kw != null);
        const min: usize = ar.minPositional();
        if (!ar.has_rest) {
            const slots: usize = ar.argc() - 1;
            if (slots > window) try cc.setCalleeSlots(slots);
        } else if (min + 1 > window) {
            return self.rt.raiseWith(self.rt.eNotImplementedError, "a block with keywords and more positionals than the argument registers hold");
        }

        if (autosplat and pos == 1) {
            if (blockAutosplatLen(ar, regs[lir.arg(1)])) |n| {
                if (ar.has_rest and n > window) {
                    if (n + 1 > FrameCall.max_argc) return self.overflow();
                    const opt_end: usize = ar.required + ar.optional;
                    if (opt_end > window or n < min) {
                        return self.rt.raiseWith(self.rt.eNotImplementedError, "a block with keywords and more positionals than the argument registers hold");
                    }
                    const lead: usize = ar.required + @min(n - min, ar.optional);
                    const scope = self.rt.newScope();
                    defer scope.release();
                    const held = scope.hold(RArray, regs[lir.arg(1)]);
                    // Posts ride on the end; the prologue pops them back off.
                    const rest = scope.hold(RArray, try RArray.init(self.rt, n - lead, self.rt.cArray));
                    for (lead..n) |i| try rest.ptr().push(self.rt, held.ptr().get(@intCast(i)) catch unreachable);
                    for (0..lead) |i| regs[lir.arg(@intCast(i + 1))] = held.ptr().get(@intCast(i)) catch unreachable;
                    cc.fill(lead, opt_end, Value.absent);
                    self.ec.pending_rest = rest.get();
                    cc.rest_prebuilt = true;
                    cc.given = @intCast(n);
                    return;
                }
                // Nothing here allocates, so the Array in `arg(1)` stays good.
                const arr = regs[lir.arg(1)].cast(RArray);
                pos = if (ar.maxPositional()) |max| @min(n, max) else n;
                for (0..pos) |i| cc.set(i, arr.slice()[i]);
            }
        }

        if (ar.maxPositional()) |max| pos = @min(pos, max);
        if (pos < min) {
            cc.fill(pos, min, .qnil);
            pos = min;
        }
        if (kw) |hash| cc.set(pos, hash);
        cc.given = @intCast(pos + @intFromBool(kw != null));
    }

    /// A packing block's value: the one argument, nil for none, or an Array of several.
    /// `args` must be rooted: it is read after the Array is allocated.
    fn packArgs(self: *VM, args: []const Value) RtError!Value {
        return switch (args.len) {
            0 => .qnil,
            1 => args[0],
            else => {
                const scope = self.rt.newScope();
                defer scope.release();
                const out = scope.hold(RArray, try RArray.init(self.rt, args.len, self.rt.cArray));
                for (args) |a| out.ptr().pushPresized(self.rt.heap, a);
                return out.get();
            },
        };
    }

    fn blockAutosplatLen(ar: Arity, only: Value) ?usize {
        if (!only.isLayout(.array)) return null;
        const wants_many = ar.minPositional() > 0 or ar.optional > 1;
        const ambiguous = ar.required == 1 and ar.optional == 0 and
            ar.post == 0 and !ar.has_rest and ar.keywords() == 0;
        if (!wants_many or ambiguous) return null;
        // One positional beside keywords keeps the Array whole.
        if ((ar.keywords() > 0 or ar.kw_rest) and ar.maxPositional() == 1) return null;
        return only.cast(RArray).len();
    }

    fn hasOptionalTail(ar: Arity) bool {
        return ar.optional > 0 and ((ar.has_rest and !ar.forwards) or ar.post > 0);
    }

    fn hasKeywordTail(ar: Arity) bool {
        return ar.kw_rest or (ar.keywords() > 0 and ((ar.has_rest and !ar.forwards) or ar.post > 0));
    }

    pub fn eval(self: *VM, iseq_val: Value) Error!Value {
        if (iseq_val.cast(RISeq).insn_len == 0) return error.EmptyISeq;

        self.ec.errinfo = .qnil;

        const entry_sp = self.ec.sp;
        const entry_fp = self.ec.fp;
        defer {
            if (self.ec.block_stack.top_fp_plus1 > entry_sp) self.ec.block_stack.trim(entry_sp);
            self.ec.sp = entry_sp;
            self.ec.fp = entry_fp;
        }

        if (entry_sp + frame_header_len > self.ec.stack.len) return self.overflow();

        if (entry_fp == null) self.ec.regs[lir.arg(0)] = self.rt.top_self;

        // Allocate a top method to fill in the stack.  CREF lookups will use this
        const top_method = try self.rt.newFrameEntry(iseq_val, self.rt.top_cref);

        self.ec.stack[entry_sp + frame_prev_fp] =
            if (entry_fp) |prev| Value.fromInt(@intCast(prev)) else .qnil;
        self.ec.stack[entry_sp + frame_ret_pc] = (FrameCall{}).toValue();
        self.ec.stack[entry_sp + frame_method] = top_method;
        self.ec.stack[entry_sp + frame_block] = .qnil;
        self.ec.stack[entry_sp + frame_env] = Value.fromInt(@intCast(entry_sp + frame_header_len));
        self.ec.stack[entry_sp + frame_self] = self.ec.regs[lir.arg(0)];

        self.ec.sp = entry_sp + frame_header_len;
        self.ec.fp = entry_sp;

        return self.runToEntry(entry_sp);
    }

    /// The block passed to the native method currently running, or `qnil`
    pub fn block(self: *VM) Value {
        return self.ec.passed_block;
    }

    pub fn cextBlock(self: *VM) Value {
        const fp = self.ec.fp orelse return .qnil;
        return self.ec.stack[fp + frame_block];
    }

    pub fn cextMethod(self: *VM) Value {
        const fp = self.ec.fp orelse return .qnil;
        return self.ec.stack[fp + frame_method];
    }

    pub fn cextSelf(self: *VM) Value {
        const fp = self.ec.fp orelse return .qnil;
        return self.ec.stack[fp + frame_self];
    }

    pub fn callCExtMethodWithBlock(self: *VM, method: Value, def: *RMethodDef, recv: Value, args: []const Value, blk: Value) RtError!Value {
        const entry_sp = self.ec.sp;
        const entry_fp = self.ec.fp;
        const entry_blk = self.ec.passed_block;
        if (entry_sp + frame_header_len + args.len + 1 > self.ec.stack.len) return self.overflow();
        defer {
            self.ec.sp = entry_sp;
            self.ec.fp = entry_fp;
            self.ec.passed_block = entry_blk;
        }
        self.ec.stack[entry_sp + frame_prev_fp] = if (entry_fp) |prev| Value.fromInt(@intCast(prev)) else .qnil;
        self.ec.stack[entry_sp + frame_ret_pc] = (FrameCall{ .argc = @intCast(args.len + 1) }).toValue();
        self.ec.stack[entry_sp + frame_method] = method;
        self.ec.stack[entry_sp + frame_block] = blk;
        self.ec.stack[entry_sp + frame_env] = Value.fromInt(@intCast(entry_sp + frame_header_len));
        self.ec.stack[entry_sp + frame_self] = recv;
        const nbase = entry_sp + frame_header_len;
        for (args, 0..) |a, i| {
            self.ec.stack[nbase + i] = a;
        }
        self.ec.fp = entry_sp;
        self.ec.sp = nbase + args.len;
        self.ec.passed_block = blk;
        return bridge.callCExt(self, def, recv, self.ec.stack[nbase .. nbase + args.len]);
    }

    /// True if `fp`'s pushed method is a native — the frames `callerCref`/`callerIseq`
    /// walk past. Block and iseq-method frames are real Ruby frames and stop the walk.
    fn nativeFrame(self: *VM, fp: usize) bool {
        const m = self.ec.stack[fp + frame_method];
        if (!m.isHeapObject() or m.header().bits.layout != .method) return false;
        const kind = m.cast(RMethod).body().kind;
        return kind == .native or kind == .cext;
    }

    /// The nearest frame at or above `from` that runs Ruby code (an iseq method or a
    /// block), skipping native frames. Null once the walk runs off the stack.
    pub fn rubyFrameAt(self: *VM, from: usize) ?usize {
        var fp = from;
        while (self.nativeFrame(fp)) {
            const prev = self.ec.stack[fp + frame_prev_fp];
            if (prev.isNil()) return null;
            fp = @intCast(prev.toInt());
        }
        return fp;
    }

    /// The block handed to the nearest Ruby method frame: what a primitive called
    /// from a builtin sees as "my block".
    pub fn methodBlock(self: *VM) Value {
        const method_fp = self.rubyFrameAt(self.ec.fp orelse return .qnil) orelse return .qnil;
        return self.ec.stack[method_fp + frame_block];
    }

    /// If `blk` is a `StackBlock` that was already materialized onto the heap,
    /// return its cached heap `RBlock`; otherwise return `blk` unchanged.
    pub fn resolveBlock(_: *const VM, blk: Value) Value {
        if (blk.isStackBlock()) {
            const sb = blk.blockPtr(StackBlock);
            if (sb.reified.isLayout(.block)) return sb.reified;
        }
        return blk;
    }

    /// Materialize a `StackBlock` as a heap `RBlock` and escape its envs (without
    /// setting `proc = 1`, so `lambda` still treats it as a literal block until
    /// `reifyBlock` runs). Already-heap `RBlock`s pass through unchanged.
    pub fn materializeBlock(self: *VM, blk_in: Value) RtError!Value {
        if (!blk_in.isStackBlock()) return blk_in;
        const sb = blk_in.blockPtr(StackBlock);
        if (sb.reified.isLayout(.block)) return sb.reified;

        if (sb.block.block.isStackBlock()) {
            @branchHint(.unlikely);
            sb.block.block = try self.materializeBlock(sb.block.block);
        }
        // `sb.block` fields are GC-rooted by `BlockStack.scanRoots` and `sb`'s
        // chunk address never moves, so allocating directly avoids a temporary
        // handle scope and copies the pre-built `RBlock` header and fields in one go.
        const words = try self.rt.heap.allocCell(@sizeOf(RBlock));
        const b: *RBlock = @ptrCast(words.ptr);
        b.* = sb.block;
        sb.reified = Value.fromHeapPtr(b);
        errdefer sb.reified = .qnil;

        const ep = sb.block.ep;
        const needs_escape = (!ep.isNil() and (!ep.isHeapObject() or ep.cast(ArrayBuffer).slice()[frame_method].isBlock())) or
            sb.block.block.isBlock();
        if (needs_escape) {
            try self.escapeBlockEnvs(sb.reified);
            // Keep the StackBlock's `ep` in sync with the escaped heap env so
            // `sameBlock` and `breakTarget` see the live env through either handle.
            sb.block.ep = sb.reified.cast(RBlock).ep;
        }
        return sb.reified;
    }

    /// A block becoming a value, which it is the first moment it can outlive the
    /// frame that created it, so its env moves off the stack. A fixnum `ep` is that
    /// frame's stack base; an escaped (heap) or env-less (nil) one has nothing to do.
    pub fn reifyBlock(self: *VM, blk_in: Value) RtError!Value {
        if (blk_in.isStackBlock()) {
            const blk = try self.materializeBlock(blk_in);
            blk.cast(RBlock).markProc();
            return blk;
        }
        const scope = self.rt.newScope();
        defer scope.release();
        const blk = scope.holdRef(blk_in);
        try self.escapeBlockEnvs(blk.get());
        blk.get().cast(RBlock).markProc();
        return blk.get();
    }

    noinline fn makeStackBlockSlow(
        self: *VM,
        fp: usize,
        iseq_val: Value,
        cref: Value,
        self_v: Value,
        ep: Value,
    ) RtError!Value {
        const sb = try self.ec.block_stack.alloc(self.rt.mem, fp, iseq_val);
        var fc = self.frameCall(fp);
        if (!fc.flags.has_stack_block) {
            fc.flags.has_stack_block = true;
            self.ec.stack[fp + frame_ret_pc] = fc.toValue();
        }
        const maker = self.ec.stack[fp + frame_method];
        const home = if (maker.isLayout(.method)) maker else if (maker.isBlock()) maker.blockPtr(RBlock).home else Value.qnil;
        sb.* = .{
            .block = .{
                .header = .{
                    .bits = .{
                        .layout = .block,
                        .payload = .{ .block = .{ .lambda = @intFromBool(iseq_val.cast(RISeq).arity.lambda) } },
                    },
                    .class = self.rt.cProc,
                },
                .iseq = iseq_val,
                .cref = cref,
                .self = self_v,
                .block = self.yieldBlock(fp),
                .ep = ep,
                .home = home,
            },
            .owner_fp = fp,
            .reified = .qnil,
        };
        return Value.fromStackBlock(&sb.block);
    }

    noinline fn makeHeapBlock(self: *VM, fp: usize, x: MakeBlock) RtError!Value {
        const cap0 = self.yieldBlock(fp);
        if (cap0.isStackBlock()) {
            @branchHint(.unlikely);
            _ = try self.materializeBlock(cap0);
        }
        // All operands live in GC-rooted `ec.regs`, `ec.stack`, `BlockStack`,
        // or `rt.cProc`, so we can allocate directly without a temporary HandleScope
        // and re-read everything fresh after `allocCell`.
        const words = try self.rt.heap.allocCell(@sizeOf(RBlock));
        const maker = self.ec.stack[fp + frame_method];
        const iseq_val = method_mod.codeIseq(maker).cast(RISeq).childSlice()[x.child];
        const cap_blk = self.resolveBlock(self.yieldBlock(fp));
        std.debug.assert(!cap_blk.isStackBlock());
        const ep = self.liveEnv(self.ec.regs[x.ep]);
        const home = if (maker.isLayout(.method)) maker else if (maker.isBlock()) maker.blockPtr(RBlock).home else Value.qnil;
        const b: *RBlock = @ptrCast(words.ptr);
        b.* = .{
            .header = .{
                .bits = .{
                    .layout = .block,
                    .payload = .{ .block = .{ .lambda = @intFromBool(iseq_val.cast(RISeq).arity.lambda) } },
                },
                .class = self.rt.cProc,
            },
            .iseq = iseq_val,
            .cref = self.ec.regs[x.cref],
            .self = self.ec.regs[x.self],
            .block = cap_blk,
            .ep = ep,
            .home = home,
        };
        return Value.fromHeapPtr(b);
    }

    /// A block that outlives its frame takes every env it reaches with it: the outer
    /// levels it reads through, and the creator's block a `yield` inside it calls.
    fn escapeBlockEnvs(self: *VM, blk_in: Value) RtError!void {
        const scope = self.rt.newScope();
        defer scope.release();
        const blk = scope.holdRef(blk_in);
        try self.escapeChain(blk.get());
        while (blk.get().isLayout(.block)) {
            const yielded = blk.get().cast(RBlock).block;
            if (yielded.isStackBlock()) {
                const mat = try self.materializeBlock(yielded);
                self.rt.heap.writeRef(blk.get(), &blk.get().cast(RBlock).block, mat);
            } else if (yielded.isLayout(.block)) {
                try self.escapeBlockEnvs(yielded);
            }
            const next = self.outerLevel(blk.get()) orelse return;
            blk.set(next.code);
        }
    }

    pub fn callerIseq(self: *VM) ?*RISeq {
        // From a native, `self.ec.fp` is the native's own frame. The Ruby method that
        // invoked it is the nearest Ruby frame; this reports *that method's* caller — the
        // frame (and file) it was called from — which is what `require_relative`/`__dir__`
        // want.
        const method_fp = self.rubyFrameAt(self.ec.fp orelse return null) orelse return null;
        const prev = self.ec.stack[method_fp + frame_prev_fp];
        if (prev.isNil()) return null;
        const caller_fp = self.rubyFrameAt(@intCast(prev.toInt())) orelse return null;
        return method_mod.codeIseq(self.ec.stack[caller_fp + frame_method]).cast(RISeq);
    }

    pub fn callerMethodName(self: *VM, callee: bool) Value {
        const method_fp = self.rubyFrameAt(self.ec.fp orelse return .qnil) orelse return .qnil;
        const prev = self.ec.stack[method_fp + frame_prev_fp];
        if (prev.isNil()) return .qnil;
        const caller_fp = self.rubyFrameAt(@intCast(prev.toInt())) orelse return .qnil;
        var running = self.ec.stack[caller_fp + frame_method];
        if (running.isBlock()) running = running.blockPtr(RBlock).home;
        if (!running.isLayout(.method)) return .qnil;
        const m = running.cast(RMethod);
        const id = if (callee) m.name else m.body().original_id;
        return if (id == RMethod.no_name) .qnil else Value.fromSymbolId(id);
    }

    pub const CallerFrame = struct {
        code: Value,
        block: Value,
        env: Value,
        line: ?u32,
        site: ?CallInfo = null,
    };

    /// The frame that called the Ruby method a primitive runs in: what `eval` and
    /// `binding` run over. `escape` moves its env to the heap first, for a caller
    /// that keeps it past the frame.
    pub fn callerFrame(self: *VM, escape: bool) !?CallerFrame {
        const method_fp = self.rubyFrameAt(self.ec.fp orelse return null) orelse return null;
        const prev = self.ec.stack[method_fp + frame_prev_fp];
        if (prev.isNil()) return null;
        const fp = self.rubyFrameAt(@intCast(prev.toInt())) orelse return null;
        // Escaping allocates, which can move what the frame names, so the frame's
        // other words are read after it.
        const env = if (escape) try self.escapeFrame(fp) else self.ec.stack[fp + frame_env];
        const code = self.ec.stack[fp + frame_method];
        const ret_pc = self.frameCall(method_fp).pc;
        const iseq = method_mod.codeIseq(code).cast(RISeq);
        const pos = if (ret_pc == 0) null else iseq.positionAt(ret_pc - 1);
        const site: ?CallInfo = if (ret_pc == 0) null else switch (opOf(iseq.insns()[ret_pc - 1])) {
            .call, .callstatic, .callfinal => CallInfo.fromValue(iseq.callInfoSlice()[@as(Call, @bitCast(iseq.insns()[ret_pc - 1])).ci]),
            else => null,
        };
        return .{
            .code = code,
            .block = self.yieldBlock(fp),
            .env = env,
            .line = if (pos) |p| p.line else null,
            .site = site,
        };
    }

    /// The Ruby frame at `fp`, its env moved to the heap.
    pub fn frameAt(self: *VM, fp: usize) !CallerFrame {
        const env = try self.escapeFrame(fp);
        return .{
            .code = self.ec.stack[fp + frame_method],
            .block = self.yieldBlock(fp),
            .env = env,
            .line = null,
        };
    }

    pub const Level = struct { code: Value, env: Value };

    /// One level out from `code`: the env it captured and the code running in the
    /// frame that env belongs to. Null when it captured none.
    pub fn outerLevel(self: *VM, code: Value) ?Level {
        const ep = method_mod.codeEp(code);
        if (!ep.isFixnum() and !ep.isHeapObject()) return null;
        const env = self.liveEnv(ep);
        return .{ .code = self.envSlots(env)[frame_method], .env = env };
    }

    /// An env's frame words, header first: the stack frame, or its heap copy.
    fn envSlots(self: *VM, env_in: Value) []Value {
        const env = self.liveEnv(env_in);
        if (env.isHeapObject()) return env.cast(ArrayBuffer).slice();
        const fp = @as(usize, @intCast(env.toInt())) - frame_header_len;
        return self.ec.stack[fp..];
    }

    pub fn envGet(self: *VM, env: Value, offset: usize) Value {
        return self.envSlots(env)[frame_header_len + offset];
    }

    pub fn envSet(self: *VM, env_in: Value, offset: usize, value: Value) void {
        const env = self.liveEnv(env_in);
        if (env.isHeapObject()) {
            const slots = env.cast(ArrayBuffer).slice();
            self.rt.heap.writeRef(env, &slots[frame_header_len + offset], value);
        } else {
            self.ec.stack[@as(usize, @intCast(env.toInt())) + offset] = value;
        }
    }

    /// Move the env of every block out from `code_in` to the heap, as a binding over
    /// them must outlive their frames.
    pub fn escapeChain(self: *VM, code_in: Value) RtError!void {
        const scope = self.rt.newScope();
        defer scope.release();
        const code = scope.holdRef(code_in);
        while (code.get().isBlock()) {
            const ep = code.get().blockPtr(RBlock).ep;
            if (ep.isFixnum()) {
                const buf = try self.escapeFrame(@as(usize, @intCast(ep.toInt())) - frame_header_len);
                if (code.get().isStackBlock()) {
                    code.get().blockPtr(RBlock).ep = buf;
                } else {
                    self.rt.heap.writeRef(code.get(), &code.get().cast(RBlock).ep, buf);
                }
            } else if (!ep.isHeapObject()) return;
            const next = self.outerLevel(code.get()) orelse return;
            code.set(next.code);
        }
    }

    // Get the CallInfo at frame `fp`.
    fn incomingCallInfo(self: *VM, fp: usize) Value {
        const ret_pc: usize = self.frameCall(fp).pc;
        if (ret_pc == 0) return self.ec.pending_call_info;
        // A block frame carries an `RBlock` here, and the `invokeblock` that pushed it
        // names no call site, so there is no `Call` word to decode at `ret_pc - 1`.
        // Synthesize one from the header: the width that landed, forwarding nothing.
        if (self.ec.stack[fp + frame_method].isBlock()) {
            return (CallInfo{
                .name = @fromBackingInt(@intCast(0)),
                .argc = @intCast(self.frameCall(fp).argc),
                .flags = .{},
            }).toValue();
        }
        const caller_fp: usize = @intCast(self.ec.stack[fp + frame_prev_fp].toInt());
        const caller_iseq = method_mod.codeIseq(self.ec.stack[caller_fp + frame_method]).cast(RISeq);
        const call: Call = @bitCast(caller_iseq.insns()[ret_pc - 1]);
        return caller_iseq.callInfoSlice()[call.ci];
    }

    /// Frame `fp`'s header word: the call that pushed it.
    inline fn frameCall(self: *VM, fp: usize) FrameCall {
        return FrameCall.fromValue(self.ec.stack[fp + frame_ret_pc]);
    }

    /// Whose keyword names a forwarded call reconciles against: a `...` site names
    /// none of its own. Names only — the width comes from each frame's own header.
    fn forwardedCall(self: *VM, fp: usize) Value {
        var f = fp;
        var info = self.incomingCallInfo(f);
        while (CallInfo.fromValue(info).flags.has_forward) {
            f = @intCast(self.ec.stack[f + frame_prev_fp].toInt());
            info = self.incomingCallInfo(f);
        }
        return info;
    }

    /// The dispatch loop, shared by `eval` and `callISeqMethod`. Callers push the
    /// entry frame and publish `self.ec.sp`/`self.ec.fp`; this runs until a `leave`
    /// unwinds back to `entry_sp`.
    ///
    /// Two of them: only a profiled run publishes its pc, which a store on every
    /// dispatch makes too dear to leave in. A loop whose kind no longer matches the
    /// profiler hands its place back here at its next back edge, to carry on in the
    /// other.
    fn run(self: *VM, entry_sp: usize) Error!Value {
        var pc: usize = 0;
        while (true) {
            const result = if (self.rt.profiler != null) self.runLoop(true, entry_sp, pc) else self.runLoop(false, entry_sp, pc);
            return result catch |err| switch (err) {
                error.Respecialize => {
                    pc = self.ec.pc;
                    continue;
                },
                else => |e| e,
            };
        }
    }

    /// `run`'s loop from `start_pc` in the frame at `self.ec.fp`.
    fn runLoop(self: *VM, comptime publish: bool, entry_sp: usize, start_pc: usize) (Error || error{Respecialize})!Value {
        @setEvalBranchQuota(8000);
        const regs = &self.ec.regs;
        var fp = self.ec.fp.?;
        var sp = self.ec.sp;
        var base = fp + frame_header_len;
        var v = Views.init(self.rt.heap, &self.ec.stack[fp + frame_method], &self.ec.pc);
        var pc: usize = start_pc;
        const cursor: Cursor = .{ .fp = &fp, .pc = &pc, .base = &base, .sp = &sp, .v = &v };

        return vm: switch (v.step(publish, pc)) {
            .alen => {
                const x: Mov = @bitCast(v.words[pc]);
                const ary = regs[x.src];
                std.debug.assert(ary.isArray());

                regs[x.dst] = try RArray.arrayLength(self.rt, ary);
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .alias => {
                const x: Alias = @bitCast(v.words[pc]);
                self.ec.sp = sp;
                const scope = self.rt.newScope();
                defer scope.release();

                const cr = scope.holdRef(regs[x.cref]);
                const new_v = scope.holdRef(regs[x.new_name]);
                const old_v = scope.holdRef(regs[x.old_name]);

                std.debug.assert(new_v.get().isSymbol());
                std.debug.assert(old_v.get().isSymbol());

                // Through `intoHandler`: a frozen class or an undefined original
                // raises, and a raise that skips the rescue table is uncatchable.
                const alias_target = cr.get().cast(RCRef).definitionTarget(self.rt) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };
                self.rt.aliasMethodWithLock(alias_target, new_v.get().toSymbolId(), old_v.get().toSymbolId(), x.lock) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };
                v.reload();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .aset => {
                const x: Aset = @bitCast(v.words[pc]);
                std.debug.assert(regs[x.recv].isArray());
                // Storing past the end grows the array, which allocates: publish `sp`,
                // and hold the array and value across it (they may move).
                self.ec.sp = sp;
                const scope = self.rt.newScope();
                defer scope.release();
                const a = scope.hold(RArray, regs[x.recv]);
                const val = scope.holdRef(regs[x.value]);
                _ = try a.ptr().put(self.rt, regs[x.key], val.get());
                v.reload();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .hset => {
                const x: Aset = @bitCast(v.words[pc]);
                std.debug.assert(regs[x.recv].isHash());
                // Setting a key can grow the table, which allocates: the same holds
                // as `aset`, the way `Hash#[]=` does.
                self.ec.sp = sp;
                const scope = self.rt.newScope();
                defer scope.release();
                const h = scope.hold(RHash, regs[x.recv]);
                const val = scope.holdRef(regs[x.value]);
                try h.ptr().put(self.rt, regs[x.key], val.get());
                v.reload();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .hget => {
                const x: Hget = @bitCast(v.words[pc]);
                std.debug.assert(regs[x.recv].isHash());
                self.ec.sp = sp;
                self.ec.fp = fp;
                const result = RHash.aref(self.rt, regs[x.recv], regs[x.key]) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };
                regs[lir.ret] = result;
                returnSaved(self.ec.stack, &sp, regs, x.saved);
                v.reload();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .cget => {
                const x: Index = @bitCast(v.words[pc]);
                const recv = regs[x.recv];
                const key = regs[x.key];
                const frame_cref = method_mod.codeCref(self.ec.stack[fp + frame_method]);
                const mv = self.rt.findMethodWithCref(recv, CallInfo.fromValue(v.iseq.callInfoSlice()[x.ci]).name, frame_cref);
                self.ec.sp = sp;
                self.ec.fp = fp;
                const got = if (Runtime.isNativeEntry(mv, RArray.arrayAref))
                    RArray.arrayGet(self.rt, recv, key)
                else if (Runtime.isNativeEntry(mv, RHash.aref))
                    RHash.aref(self.rt, recv, key)
                else {
                    regs[lir.arg(0)] = recv;
                    regs[lir.arg(1)] = key;
                    continue :vm .call;
                };
                regs[lir.ret] = got catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };
                returnSaved(self.ec.stack, &sp, regs, x.saved);
                v.reload();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .cset => {
                const x: Index = @bitCast(v.words[pc]);
                const recv = regs[x.recv];
                const key = regs[x.key];
                const value = regs[x.value];
                const frame_cref = method_mod.codeCref(self.ec.stack[fp + frame_method]);
                const mv = self.rt.findMethodWithCref(recv, CallInfo.fromValue(v.iseq.callInfoSlice()[x.ci]).name, frame_cref);
                self.ec.sp = sp;
                self.ec.fp = fp;
                const got = if (Runtime.isNativeEntry(mv, RArray.arraySet))
                    RArray.arraySet(self.rt, recv, key, value)
                else if (Runtime.isNativeEntry(mv, RHash.hashAset))
                    RHash.hashAset(self.rt, recv, key, value)
                else {
                    regs[lir.arg(0)] = recv;
                    regs[lir.arg(1)] = key;
                    regs[lir.arg(2)] = value;
                    continue :vm .call;
                };
                regs[lir.ret] = got catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };
                returnSaved(self.ec.stack, &sp, regs, x.saved);
                v.reload();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .aget => {
                const x: Aget = @bitCast(v.words[pc]);
                const ary = regs[x.recv];
                std.debug.assert(ary.isArray());

                regs[x.dst] = ary.cast(RArray).get(regs[x.key].toInt()) catch |err| {
                    self.ec.sp = sp;
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .mov => {
                const x: Mov = @bitCast(v.words[pc]);
                regs[x.dst] = regs[x.src];
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .tst => {
                const x: Mov = @bitCast(v.words[pc]);
                regs[x.dst] = Value.fromBool(regs[x.src].isTruthy());
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .eql => {
                const x: Eql = @bitCast(v.words[pc]);
                regs[x.dst] = Value.fromBool(regs[x.lhs] == regs[x.rhs]);
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .gte => {
                const x: Eql = @bitCast(v.words[pc]);
                const lhs = regs[x.lhs];
                const rhs = regs[x.rhs];
                if (lhs.isFixnum() and rhs.isFixnum()) {
                    regs[x.dst] = Value.fromBool(lhs.toInt() >= rhs.toInt());
                } else {
                    self.ec.sp = sp;
                    const order = try compareReal(self.rt, lhs, rhs);
                    v.reload();
                    regs[x.dst] = Value.fromBool(if (order) |o| o != .lt else false);
                }
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .gt => {
                const x: Eql = @bitCast(v.words[pc]);
                const lhs = regs[x.lhs];
                const rhs = regs[x.rhs];
                if (lhs.isFixnum() and rhs.isFixnum()) {
                    regs[x.dst] = Value.fromBool(lhs.toInt() > rhs.toInt());
                } else {
                    self.ec.sp = sp;
                    const order = try compareReal(self.rt, lhs, rhs);
                    v.reload();
                    regs[x.dst] = Value.fromBool(if (order) |o| o == .gt else false);
                }
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .lte => {
                const x: Eql = @bitCast(v.words[pc]);
                const lhs = regs[x.lhs];
                const rhs = regs[x.rhs];
                if (lhs.isFixnum() and rhs.isFixnum()) {
                    regs[x.dst] = Value.fromBool(lhs.toInt() <= rhs.toInt());
                } else {
                    self.ec.sp = sp;
                    const order = try compareReal(self.rt, lhs, rhs);
                    v.reload();
                    regs[x.dst] = Value.fromBool(if (order) |o| o != .gt else false);
                }
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .lt => {
                const x: Eql = @bitCast(v.words[pc]);
                const lhs = regs[x.lhs];
                const rhs = regs[x.rhs];
                if (lhs.isFixnum() and rhs.isFixnum()) {
                    regs[x.dst] = Value.fromBool(lhs.toInt() < rhs.toInt());
                } else {
                    self.ec.sp = sp;
                    const order = try compareReal(self.rt, lhs, rhs);
                    v.reload();
                    regs[x.dst] = Value.fromBool(if (order) |o| o == .lt else false);
                }
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .not => {
                const x: Mov = @bitCast(v.words[pc]);
                regs[x.dst] = Value.fromBool(!regs[x.src].isTruthy());
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .intern => {
                const x: Mov = @bitCast(v.words[pc]);
                const src = regs[x.src];
                std.debug.assert(src.isString());
                regs[x.dst] = (try self.rt.intern(src.cast(RString).slice())).toValue();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .allocate => {
                const x: Mov = @bitCast(v.words[pc]);
                const src = regs[x.src];
                std.debug.assert(src.isClass());
                const cls = src.cast(RClass);
                const alloc = cls.allocFunc();
                if (alloc == &object.RObject.objectAlloc) {
                    const room = @max(@as(u8, @intCast(cls.sizeEstimate())), object.RObject.min_capacity);
                    if (self.rt.heap.tryFastAllocCell(object.RObject.cellSize(room))) |words| {
                        regs[x.dst] = object.RObject.initCell(words, room, src);
                        v.syncAlloc();
                        pc += 1;
                        continue :vm v.step(publish, pc);
                    }
                }
                self.ec.sp = sp;
                self.ec.fp = fp;
                regs[x.dst] = alloc(self.rt, src) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };
                v.reload();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .istype => {
                const x: IsType = @bitCast(v.words[pc]);
                const src = regs[x.src];
                regs[x.dst] = Value.fromBool(object.TypeSet.atomIn(src, x.types) or
                    (x.class != IsType.no_class and self.rt.isKindOf(src, regs[x.class])));
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .bindtype => {
                const x: BindType = @bitCast(v.words[pc]);
                self.ec.sp = sp;
                const class = if (x.class == BindType.no_class) null else regs[x.class];
                shape_mod.bindType(self.rt, regs[x.obj], class, x.atoms, x.index, x.count) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };
                v.reload();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .isbuiltin => {
                const x: IsBuiltin = @bitCast(v.words[pc]);
                const owner = switch (x.owner) {
                    .Class => self.rt.cClass,
                };
                const found = self.rt.findMethod(regs[x.recv], v.iseq.symbolIds()[x.sym]);
                regs[x.dst] = Value.fromBool(if (found) |m| m.cast(RMethod).builtin and m.cast(RMethod).owner == owner else false);
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .checktype => {
                const x: CheckType = @bitCast(v.words[pc]);
                const src = regs[x.src];
                // A value whose layout has no atom is in no set, so it misses.
                if (!object.TypeSet.atomIn(src, x.types)) {
                    self.ec.sp = sp;
                    // An Integer that is not a Fixnum is right in kind and wrong in size.
                    const err = if (src.isBignum())
                        self.rt.raiseWith(self.rt.eRangeError, "bignum too big to convert into 'long'")
                    else
                        self.rt.raisef(self.rt.eTypeError, "no implicit conversion of {s} into {s}", .{
                            object.TypeSet.conversionName(self.rt, src),
                            coerceTargetName(x.types),
                        });
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                }
                regs[x.dst] = src;
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .checkcmp => {
                const x: CheckCmp = @bitCast(v.words[pc]);
                const src = regs[x.src];
                if (src.isNil()) {
                    self.ec.sp = sp;
                    try self.intoHandler(compar.cmperr(self.rt, regs[x.lhs], regs[x.rhs]), cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                }
                regs[x.dst] = src;
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .checkdecl => {
                const x: CheckDecl = @bitCast(v.words[pc]);
                const src = regs[x.src];
                const class = if (x.class == CheckDecl.no_class) null else regs[x.class];
                const bound_type = if (x.bound_type == CheckDecl.no_class) null else regs[x.bound_type];
                // An unbound object's parameter takes anything.
                const unbound = bound_type != null and bound_type.?.isNil();
                const arg = if (bound_type != null and !unbound) shape_mod.boundTypeFromValue(bound_type.?) else null;
                if (!unbound and !self.rt.fitsDeclared(src, x.types, class) and !(arg != null and shape_mod.fitsBoundType(self.rt, src, arg.?))) {
                    self.ec.sp = sp;
                    try self.intoHandler(self.declaredMismatch(src, x.types, class, arg, fp, pc), cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                }
                regs[x.dst] = src;
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            inline .add, .sub, .mul, .div => |op| {
                const x: Eql = @bitCast(v.words[pc]);
                const lhs = regs[x.lhs];
                const rhs = regs[x.rhs];
                std.debug.assert(lhs.isInteger() and rhs.isInteger());
                if (lhs.isFixnum() and rhs.isFixnum()) {
                    const a: i128 = lhs.toInt();
                    const b: i128 = rhs.toInt();
                    const n: ?i128 = switch (op) {
                        .add => a + b,
                        .sub => a - b,
                        .mul => a * b,
                        .div => if (b == 0) null else @divFloor(a, b),
                        else => comptime unreachable,
                    };
                    if (n) |int| if (int >= Value.FIXNUM_MIN and int <= Value.FIXNUM_MAX) {
                        regs[x.dst] = Value.fromInt(@intCast(int));
                        pc += 1;
                        continue :vm v.step(publish, pc);
                    };
                }
                // A Bignum on either side or out, or a zero divisor: the native's way.
                self.ec.sp = sp;
                self.ec.fp = fp;
                const native = switch (op) {
                    .add => numeric.intPlus,
                    .sub => numeric.intMinus,
                    .mul => numeric.intMul,
                    .div => numeric.intDiv,
                    else => comptime unreachable,
                };
                const result = native(self.rt, lhs, rhs) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };
                regs[x.dst] = result;
                v.reload();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .fixsign => {
                const x: Mov = @bitCast(v.words[pc]);
                const src = regs[x.src];
                std.debug.assert(src.isFixnum());
                regs[x.dst] = Value.fromInt(std.math.sign(src.toInt()));
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .satadd => {
                const x: SatAdd = @bitCast(v.words[pc]);
                const src = regs[x.src];
                std.debug.assert(src.isFixnum());
                const sum = src.toInt() + @as(i64, x.imm);
                regs[x.dst] = Value.fromInt(std.math.clamp(sum, Value.FIXNUM_MIN, Value.FIXNUM_MAX));
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .newhash => {
                const x: NewHash = @bitCast(v.words[pc]);
                // Allocates, so publish `sp` first and reload the cached views
                // after. `size` is the literal's pair count, used to pre-size the table.
                self.ec.sp = sp;
                const cap: usize = @intCast(regs[x.size].toInt());
                regs[x.dst] = try self.rt.newHash(cap);
                v.reload();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .newarray => {
                const x: NewArray = @bitCast(v.words[pc]);
                // Allocates, so publish `sp` first and reload the cached views
                // after. `size` is the literal's pair count, used to pre-size the table.
                self.ec.sp = sp;
                const cap: usize = @intCast(regs[x.size].toInt());
                regs[x.dst] = try self.rt.newArray(cap);
                v.reload();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .newrange => {
                const x: NewRange = @bitCast(v.words[pc]);
                // Operands read before the allocation, which can move the heap.
                self.ec.sp = sp;
                const begin = regs[x.begin];
                const end = regs[x.end];
                regs[x.dst] = try self.rt.newRange(begin, end, x.exclude != 0);
                v.reload();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .ldrslot => {
                const x: Load = @bitCast(v.words[pc]);
                regs[x.dst] = self.ec.stack[base + x.slot];
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .strslot => {
                const x: Store = @bitCast(v.words[pc]);
                self.ec.stack[base + x.slot] = regs[x.src];
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .ldrcref => {
                const x: CrefLoad = @bitCast(v.words[pc]);
                regs[x.dst] = method_mod.codeCref(self.ec.stack[fp + frame_method]);
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .ldrself => {
                const x: CrefLoad = @bitCast(v.words[pc]);
                regs[x.dst] = self.ec.stack[fp + frame_self];
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .ldrfrozencore => {
                const x: CrefLoad = @bitCast(v.words[pc]);
                regs[x.dst] = self.rt.frozen_core;
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .ldrrootcbase => {
                const x: CrefLoad = @bitCast(v.words[pc]);
                regs[x.dst] = self.rt.cObject;
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .ldrblock => {
                const x: BlockLoad = @bitCast(v.words[pc]);
                regs[x.dst] = if (x.maybe_bmethod == 1) self.yieldBlock(fp) else self.ec.stack[fp + frame_block];
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .ldrimm => {
                const x: Const = @bitCast(v.words[pc]);
                regs[x.dst] = v.iseq.constSlice()[x.k];
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .ldri => {
                const x: LoadImm = @bitCast(v.words[pc]);
                regs[x.dst] = x.value();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .dup => {
                const x: Dup = @bitCast(v.words[pc]);
                self.ec.sp = sp;
                regs[x.dst] = switch (x.layout) {
                    .string => try self.rt.dupString(regs[x.src]),
                    .array => try self.rt.dupArray(regs[x.src]),
                    else => unreachable,
                };
                v.reload();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .toregexp => {
                const x: ToRegexp = @bitCast(v.words[pc]);
                self.ec.sp = sp;
                // Through `intoHandler`: a pattern Onigmo rejects is a `RegexpError`
                // a `rescue` around the literal can catch.
                const enc: ?encoding.Enc = if (x.enc == 0) null else @enumFromInt(x.enc - 1);
                regs[x.dst] = buildRegexp(self.rt, regs[x.src], x.options, enc) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };
                v.reload();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .getbackref => {
                const x: GetBackref = @bitCast(v.words[pc]);
                self.ec.sp = sp;
                // Allocates the substring, so the views are stale afterwards.
                regs[x.dst] = try regexp.readBackref(self.rt, x.which);
                v.reload();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .anytostring => {
                const x: AnyToString = @bitCast(v.words[pc]);
                if (regs[x.str].isString()) {
                    regs[x.dst] = regs[x.str];
                } else {
                    // Allocates, so `sp` is published and the views re-derived. No
                    // handler: the fallback cannot raise, only run out of memory.
                    self.ec.sp = sp;
                    regs[x.dst] = try RString.anyToS(self.rt, regs[x.recv]);
                    v.reload();
                }
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .concatstring => {
                const x: ConcatString = @bitCast(v.words[pc]);
                self.ec.sp = sp;
                regs[x.dst] = try RString.concat(self.rt, regs[x.lhs], regs[x.rhs]);
                v.reload();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .ldrsym => {
                const x: Sym = @bitCast(v.words[pc]);
                regs[x.dst] = Value.fromSymbolId(v.iseq.symbolIds()[x.sym]);
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .ldrconst => {
                const x: GetConstant = @bitCast(v.words[pc]);
                self.ec.sp = sp;
                regs[x.dst] = self.rt.constLookup(regs[x.owner], v.iseq.symbolIds()[x.sym], pc) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };
                v.reload();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .strconst => {
                const x: SetConstant = @bitCast(v.words[pc]);
                self.ec.sp = sp;
                self.rt.constAssign(regs[x.owner], v.iseq.symbolIds()[x.sym], regs[x.src]) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };
                v.reload();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .ldrcbase => {
                const x: CbaseGet = @bitCast(v.words[pc]);
                regs[x.dst] = regs[x.cref].cast(RCRef).lexical().crefClass();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .defined => {
                const x: Defined = @bitCast(v.words[pc]);
                self.ec.sp = sp;
                regs[x.dst] = definedValue(self.rt, x.kind, regs[x.on], regs[x.caller], v.iseq.symbolIds()[x.sym]) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };
                v.reload();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .pushregs => {
                const x: RegMask = @bitCast(v.words[pc]);
                if (sp + @popCount(x.mask) > self.ec.stack.len) {
                    self.ec.sp = sp;
                    try self.intoHandler(self.overflow(), cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                }
                var m = x.mask;
                while (m != 0) : (m &= m - 1) {
                    self.ec.stack[sp] = regs[@ctz(m)];
                    sp += 1;
                }
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .popregs => {
                const x: RegMask = @bitCast(v.words[pc]);
                restoreRegs(self.ec.stack, &sp, regs, x.mask);
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .invokebuiltin => {
                const x: InvokeBuiltin = @bitCast(v.words[pc]);
                self.ec.sp = sp;
                self.ec.fp = fp;
                const result = primitive.table[x.index].func(self.rt, regs[0..x.argc]) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };
                regs[lir.ret] = result;
                returnSaved(self.ec.stack, &sp, regs, x.saved);
                v.reload();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .call, .callstatic, .callfinal => {
                const x: Call = @bitCast(v.words[pc]);
                const site_val = v.iseq.callInfoSlice()[x.ci];
                var info = CallInfo.fromValue(site_val);
                // Unlinked slots still hold a Symbol while builtins load.
                var frame_cref = method_mod.codeCref(self.ec.stack[fp + frame_method]);
                const has_refs = frame_cref.isCref() and frame_cref.cast(RCRef).has_refinements;
                const static_target: ?Value = if (!has_refs and (x.op == .callstatic or x.op == .callfinal)) blk: {
                    // `.callstatic` pairs are linked once before publication and never shared
                    // with `.callfinal`, so only `.callfinal` needs an acquire load.
                    const cached = if (x.op == .callfinal)
                        @atomicLoad(Value, &v.iseq.constSlice()[x.k + 1], .acquire)
                    else
                        v.iseq.constSlice()[x.k + 1];
                    break :blk if (!cached.isSymbol()) cached else null;
                } else null;
                self.ec.sp = sp;
                // `cget` and `cset` arrive here with an `Index` word.
                if (x.recv_self and x.op != .cget and x.op != .cset) regs[0] = self.ec.stack[fp + frame_self];

                if (x.simple) if (static_target) |target| {
                    const simple_def = target.cast(RMethod).body();
                    if (simple_def.leaf.kind != .none) {
                        regs[lir.ret] = switch (simple_def.leaf.kind) {
                            .constant => simple_def.leaf_val,
                            .self_ => regs[0],
                            .param => regs[simple_def.leaf.param],
                            .none => unreachable,
                        };
                        returnSaved(self.ec.stack, &sp, regs, x.saved);
                        pc += 1;
                        continue :vm v.step(publish, pc);
                    }
                    self.enterFrame(false, .{ .pc = @intCast(pc + 1), .argc = info.argc }, target, .qnil, cursor) catch |err| {
                        try self.intoHandler(err, cursor, entry_sp);
                        continue :vm v.step(publish, pc);
                    };
                    continue :vm v.step(publish, pc);
                };

                var missing: ?SymbolId = null;

                var mv = if (static_target) |m| static: {
                    if (m.isNil()) {
                        const err = self.rt.raiseNoMethod(regs[0], info.name);
                        try self.intoHandler(err, cursor, entry_sp);
                        continue :vm v.step(publish, pc);
                    }
                    break :static m;
                } else if (info.flags.is_super) sup: {
                    var running = self.ec.stack[fp + frame_method];
                    if (running.isBlock()) running = running.blockPtr(RBlock).home;
                    if (!running.isLayout(.method)) {
                        const err = self.rt.raiseSuperOutsideMethod();
                        try self.intoHandler(err, cursor, entry_sp);
                        continue :vm v.step(publish, pc);
                    }

                    const recv_class = self.rt.classOf(regs[0]);
                    const start = self.rt.superStartInChain(recv_class, running) orelse {
                        const err = self.rt.raiseSuperOutsideMethod();
                        try self.intoHandler(err, cursor, entry_sp);
                        continue :vm v.step(publish, pc);
                    };
                    // Look up the original definition name in case the method was aliased.
                    const rm = running.cast(RMethod);
                    const id = rm.body().original_id;
                    const found = if (self.rt.findInstanceMethodWithCref(start, id, frame_cref, rm.def)) |entry|
                        if (entry.cast(RMethod).body().kind == .zsuper)
                            self.rt.resolveZSuper(recv_class, entry)
                        else
                            entry
                    else
                        null;
                    break :sup found orelse mm: {
                        if (id != .method_missing) {
                            if (self.rt.findMethodMissing(regs[0])) |m| {
                                missing = id;
                                break :mm m;
                            }
                        }
                        const err = self.rt.raiseNoSuperMethod(regs[0], id);
                        try self.intoHandler(err, cursor, entry_sp);
                        continue :vm v.step(publish, pc);
                    };
                } else self.rt.findMethodWithCref(regs[0], info.name, frame_cref) orelse mm: {
                    missing = info.name;
                    break :mm self.rt.findMethodMissing(regs[0]) orelse {
                        const err = self.rt.raiseNoMethod(regs[0], info.name);
                        try self.intoHandler(err, cursor, entry_sp);
                        continue :vm v.step(publish, pc);
                    };
                };

                // Check visibility before resolving zsuper or checking arity.
                if (static_target == null and missing == null and !info.flags.self_call) hidden: {
                    const found = mv.cast(RMethod);
                    switch (found.visibility) {
                        .public => break :hidden,
                        .private => {},
                        .protected => if (self.rt.isKindOf(self.ec.stack[fp + frame_self], found.owner)) break :hidden,
                    }
                    if (self.rt.findMethodMissing(regs[0])) |m| {
                        missing = info.name;
                        mv = m;
                        break :hidden;
                    }
                    const err = self.rt.raiseHiddenMethod(regs[0], info.name, found.visibility);
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                }

                // `target` is not rooted until pushed in a frame; paths that allocate reload it.
                var target = mv;
                var def = target.cast(RMethod).body();
                if (static_target == null and def.kind == .zsuper) {
                    target = self.rt.resolveZSuper(self.rt.classOf(regs[0]), mv) orelse {
                        const err = self.rt.raiseNoMethod(regs[0], info.name);
                        try self.intoHandler(err, cursor, entry_sp);
                        continue :vm v.step(publish, pc);
                    };
                    def = target.cast(RMethod).body();
                }
                if (x.op == .callfinal and static_target == null and missing == null and !has_refs) bindFinal(self.rt, &v, x, info.argc - 1, target);

                if (def.leaf.kind != .none and missing == null and info.argc <= lir.max_args and
                    !info.flags.has_forward and !info.flags.has_splat and !info.flags.has_kw and !info.flags.has_kwsplat)
                {
                    const given: usize = info.argc - 1;
                    if (given >= def.leaf_min and given <= def.leaf_max) {
                        regs[lir.ret] = switch (def.leaf.kind) {
                            .constant => def.leaf_val,
                            .self_ => regs[0],
                            .param => regs[def.leaf.param],
                            .none => unreachable,
                        };
                        returnSaved(self.ec.stack, &sp, regs, x.saved);
                        pc += 1;
                        continue :vm v.step(publish, pc);
                    }
                }

                if (def.kind == .native and missing == null and info.argc <= lir.max_args and
                    !info.flags.has_forward and !info.flags.has_splat and !info.flags.has_kw and !info.flags.has_kwsplat)
                {
                    const given: usize = info.argc - 1;
                    const arity_ok = if (def._arity >= 0)
                        given == @as(usize, @intCast(def._arity))
                    else
                        given >= @as(usize, @intCast(-def._arity - 1));
                    if (arity_ok) {
                        if (sp + frame_header_len > self.ec.stack.len) {
                            self.ec.sp = sp;
                            try self.intoHandler(self.overflow(), cursor, entry_sp);
                            continue :vm v.step(publish, pc);
                        }
                        self.ec.stack[sp + frame_prev_fp] = Value.fromInt(@intCast(fp));
                        self.ec.stack[sp + frame_ret_pc] = (FrameCall{ .pc = @intCast(pc + 1), .argc = info.argc }).toValue();
                        self.ec.stack[sp + frame_method] = target;
                        self.ec.stack[sp + frame_block] = if (info.flags.has_block) regs[lir.blk_transfer] else .qnil;
                        self.ec.stack[sp + frame_env] = Value.fromInt(@intCast(sp + frame_header_len));
                        self.ec.stack[sp + frame_self] = regs[lir.arg(0)];
                        const nfp = sp;
                        self.ec.fp = nfp;
                        self.ec.sp = nfp + frame_header_len;
                        self.ec.passed_block = self.ec.stack[nfp + frame_block];

                        const func: NativeFn = @ptrFromInt(def.func());
                        const result = func(self.rt, regs[0], regs[1..info.argc]) catch |err| {
                            self.ec.fp = fp;
                            self.ec.sp = sp;
                            try self.intoHandler(err, cursor, entry_sp);
                            continue :vm v.step(publish, pc);
                        };
                        self.ec.fp = fp;
                        self.ec.sp = sp;
                        regs[lir.ret] = result;
                        returnSaved(self.ec.stack, &sp, regs, x.saved);
                        v.reload();
                        pc += 1;
                        continue :vm v.step(publish, pc);
                    }
                }

                if (def.kind == .block_call and missing == null and info.argc <= lir.max_args and
                    !info.flags.has_forward and !info.flags.has_splat and !info.flags.has_kw and !info.flags.has_kwsplat)
                {
                    const blk = regs[lir.arg(0)];
                    const b = blk.cast(RBlock);
                    const iseq = b.iseq.cast(RISeq);
                    const given: usize = info.argc - 1;
                    if (isSimpleBlockCall(iseq.arity, b.isLambda(), given)) {
                        if (iseq.leaf.kind != .none) {
                            regs[lir.ret] = leafBlockValue(iseq, b, regs);
                            returnSaved(self.ec.stack, &sp, regs, x.saved);
                            pc += 1;
                            continue :vm v.step(publish, pc);
                        }
                        const passed_blk = if (info.flags.has_block) regs[lir.blk_transfer] else .qnil;
                        self.enterFrame(true, .{ .pc = @intCast(pc + 1), .argc = info.argc }, blk, passed_blk, cursor) catch |err| {
                            try self.intoHandler(err, cursor, entry_sp);
                            continue :vm v.step(publish, pc);
                        };
                        regs[lir.arg(0)] = b.self;
                        continue :vm v.step(publish, pc);
                    }
                }

                var cc = CallConv.init(self, sp, info.argc - 1);

                if (info.flags.has_forward) {
                    const scope = self.rt.newScope();
                    defer scope.release();
                    const held_target = scope.holdRef(target);
                    const res = cc.forwardFromFrame(fp, target, missing);
                    target = held_target.get();
                    def = target.cast(RMethod).body();
                    v.reload();
                    sp = cc.sp;
                    res catch |err| {
                        try self.intoHandler(err, cursor, entry_sp);
                        continue :vm v.step(publish, pc);
                    };
                } else if (info.flags.has_splat) {
                    const scope = self.rt.newScope();
                    defer scope.release();
                    const held_target = scope.holdRef(target);
                    const res = cc.expandSplat(info, target, missing);
                    target = held_target.get();
                    def = target.cast(RMethod).body();
                    v.reload();
                    sp = cc.sp;
                    res catch |err| {
                        try self.intoHandler(err, cursor, entry_sp);
                        continue :vm v.step(publish, pc);
                    };
                }

                while (def.kind == .send or def.kind == .public_send or def.kind == .method_call) {
                    if (def.kind == .method_call) {
                        const bound = regs[0].cast(RMethodObj);
                        target = bound.entry;
                        regs[0] = bound.recv;
                        def = target.cast(RMethod).body();
                        if (def.kind == .missing) {
                            const missing_id = target.cast(RMethod).name;
                            missing = missing_id;
                            target = self.rt.findMethodMissing(regs[0]) orelse {
                                self.ec.sp = cc.sp;
                                const err = self.rt.raiseNoMethod(regs[0], missing_id);
                                try self.intoHandler(err, cursor, entry_sp);
                                continue :vm v.step(publish, pc);
                            };
                            def = target.cast(RMethod).body();
                        }
                        continue;
                    }
                    const public_only = def.kind == .public_send;
                    if (cc.given == 0) {
                        self.ec.sp = cc.sp;
                        const scope = self.rt.newScope();
                        defer scope.release();
                        const held_target = scope.holdRef(target);
                        const err = self.rt.raiseArityAtLeast(0, 1);
                        if (public_only and err == error.RubyException) {
                            self.captureBacktrace(fp, pc, held_target.get()) catch {};
                        }
                        try self.intoHandler(err, cursor, entry_sp);
                        continue :vm v.step(publish, pc);
                    }
                    self.ec.sp = cc.sp;
                    const target_id = blk: {
                        const scope = self.rt.newScope();
                        defer scope.release();
                        const held_target = scope.holdRef(target);
                        break :blk self.rt.nameArgToId(cc.get(0)) catch |err| {
                            if (public_only and err == error.RubyException) {
                                self.captureBacktrace(fp, pc, held_target.get()) catch {};
                            }
                            try self.intoHandler(err, cursor, entry_sp);
                            continue :vm v.step(publish, pc);
                        };
                    };
                    v.reload();
                    info = CallInfo.fromValue(v.iseq.callInfoSlice()[x.ci]);
                    frame_cref = method_mod.codeCref(self.ec.stack[fp + frame_method]);
                    cc.shiftForSend();
                    const entry = self.rt.findMethodWithCref(regs[0], target_id, frame_cref) orelse mm: {
                        missing = target_id;
                        break :mm self.rt.findMethodMissing(regs[0]) orelse {
                            self.ec.sp = cc.sp;
                            const err = self.rt.raiseNoMethod(regs[0], target_id);
                            try self.intoHandler(err, cursor, entry_sp);
                            continue :vm v.step(publish, pc);
                        };
                    };
                    var resolved = entry;
                    if (missing == null and public_only and entry.cast(RMethod).visibility != .public) hidden: {
                        if (self.rt.findMethodMissing(regs[0])) |m| {
                            missing = target_id;
                            resolved = m;
                            break :hidden;
                        }
                        self.ec.sp = cc.sp;
                        const err = self.rt.raiseHiddenMethod(regs[0], target_id, entry.cast(RMethod).visibility);
                        try self.intoHandler(err, cursor, entry_sp);
                        continue :vm v.step(publish, pc);
                    }
                    target = self.rt.resolveZSuper(self.rt.classOf(regs[0]), resolved) orelse {
                        self.ec.sp = cc.sp;
                        const err = self.rt.raiseNoMethod(regs[0], target_id);
                        try self.intoHandler(err, cursor, entry_sp);
                        continue :vm v.step(publish, pc);
                    };
                    def = target.cast(RMethod).body();
                }

                if (missing) |name| {
                    self.ec.sp = cc.sp;
                    const scope = self.rt.newScope();
                    defer scope.release();
                    const held_target = scope.holdRef(target);
                    const res = cc.unshiftMethodMissing(fp, name, info, def);
                    target = held_target.get();
                    def = target.cast(RMethod).body();
                    v.reload();
                    res catch |err| {
                        try self.intoHandler(err, cursor, entry_sp);
                        continue :vm v.step(publish, pc);
                    };
                }

                if (def.kind == .bmethod) def.checkRactor(self.rt) catch |err| {
                    self.ec.sp = cc.sp;
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };

                cc.bindForCallee(fp, info, v.iseq.callInfoSlice()[x.ci], &target, &def, &v) catch |err| {
                    sp = cc.sp;
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };
                sp = cc.sp;
                const given = cc.given;
                const rest_prebuilt = cc.rest_prebuilt;

                switch (def.kind) {
                    .native => {
                        const g: usize = @intCast(given);
                        const spilled = g + 1 > lir.max_args;
                        const need = frame_header_len + if (spilled) g else 0;
                        if (sp + need > self.ec.stack.len) {
                            self.ec.sp = sp;
                            try self.intoHandler(self.overflow(), cursor, entry_sp);
                            continue :vm v.step(publish, pc);
                        }
                        self.ec.stack[sp + frame_prev_fp] = Value.fromInt(@intCast(fp));
                        self.ec.stack[sp + frame_ret_pc] = (FrameCall{ .pc = @intCast(pc + 1), .argc = given + 1 }).toValue();
                        self.ec.stack[sp + frame_method] = target;
                        self.ec.stack[sp + frame_block] = if (info.flags.has_block) regs[lir.blk_transfer] else .qnil;
                        self.ec.stack[sp + frame_env] = Value.fromInt(@intCast(sp + frame_header_len));
                        self.ec.stack[sp + frame_self] = regs[lir.arg(0)];
                        const nfp = sp;
                        self.ec.fp = nfp;
                        self.ec.passed_block = self.ec.stack[nfp + frame_block];

                        // Pass `regs` directly when args fit in the window; otherwise gather
                        // them onto the GC-scanned stack so allocations inside the native
                        // cannot invalidate the slice.
                        const native_args = if (!spilled) na: {
                            self.ec.sp = nfp + frame_header_len;
                            break :na regs[1 .. g + 1];
                        } else na: {
                            const nbase = nfp + frame_header_len;
                            var i: usize = 0;
                            while (i < g) : (i += 1) {
                                self.ec.stack[nbase + i] = cc.get(i);
                            }
                            self.ec.sp = nbase + g;
                            break :na self.ec.stack[nbase .. nbase + g];
                        };

                        const func: NativeFn = @ptrFromInt(def.func());
                        const result = func(self.rt, regs[0], native_args) catch |err| {
                            self.ec.fp = fp;
                            self.ec.sp = sp;
                            try self.intoHandler(err, cursor, entry_sp);
                            continue :vm v.step(publish, pc);
                        };
                        self.ec.fp = fp;
                        self.ec.sp = sp;
                        regs[lir.ret] = result;
                        returnSaved(self.ec.stack, &sp, regs, x.saved);
                        v.reload();
                        pc += 1;
                        continue :vm v.step(publish, pc);
                    },
                    .cext => {
                        const g: usize = @intCast(given);
                        const spilled = g + 1 > lir.max_args;
                        const need = frame_header_len + if (spilled) g else 0;
                        if (sp + need > self.ec.stack.len) {
                            self.ec.sp = sp;
                            try self.intoHandler(self.overflow(), cursor, entry_sp);
                            continue :vm v.step(publish, pc);
                        }
                        self.ec.stack[sp + frame_prev_fp] = Value.fromInt(@intCast(fp));
                        self.ec.stack[sp + frame_ret_pc] = (FrameCall{ .pc = @intCast(pc + 1), .argc = given + 1 }).toValue();
                        self.ec.stack[sp + frame_method] = target;
                        self.ec.stack[sp + frame_block] = if (info.flags.has_block) regs[lir.blk_transfer] else .qnil;
                        self.ec.stack[sp + frame_env] = Value.fromInt(@intCast(sp + frame_header_len));
                        self.ec.stack[sp + frame_self] = regs[lir.arg(0)];
                        const nfp = sp;
                        self.ec.fp = nfp;
                        self.ec.passed_block = self.ec.stack[nfp + frame_block];

                        const cext_args = if (!spilled) na: {
                            self.ec.sp = nfp + frame_header_len;
                            break :na regs[1 .. g + 1];
                        } else na: {
                            const nbase = nfp + frame_header_len;
                            var i: usize = 0;
                            while (i < g) : (i += 1) {
                                self.ec.stack[nbase + i] = cc.get(i);
                            }
                            self.ec.sp = nbase + g;
                            break :na self.ec.stack[nbase .. nbase + g];
                        };

                        const result = bridge.callCExt(self, def, regs[0], cext_args) catch |err| {
                            self.ec.fp = fp;
                            self.ec.sp = sp;
                            try self.intoHandler(err, cursor, entry_sp);
                            continue :vm v.step(publish, pc);
                        };
                        self.ec.fp = fp;
                        self.ec.sp = sp;
                        regs[lir.ret] = result;
                        returnSaved(self.ec.stack, &sp, regs, x.saved);
                        v.reload();
                        pc += 1;
                        continue :vm v.step(publish, pc);
                    },
                    // No frame is pushed, so `fp` is still the *calling* method's
                    // frame — exactly the frame the question asks about. A block
                    // frame carries its creator's block in this slot, so asking
                    // from inside a block answers about the enclosing method,
                    // the same routing `yield` gets. Nothing allocates; no reload.
                    .block_given => {
                        regs[lir.ret] = Value.fromBool(self.yieldBlock(fp).isTruthy());
                        returnSaved(self.ec.stack, &sp, regs, x.saved);
                        pc += 1;
                        continue :vm v.step(publish, pc);
                    },
                    .block_call => {
                        self.ec.sp = sp;
                        const b_lambda = regs[lir.arg(0)].cast(RBlock).isLambda();
                        const kw_info = if (info.flags.has_forward) CallInfo.fromValue(self.forwardedCall(fp)) else info;
                        const kwsplat = kw_info.flags.has_kw or kw_info.flags.has_kwsplat;
                        const bound = self.bindBlockArgs(cc.base_sp, sp, regs[lir.arg(0)], b_lambda, given, kwsplat) catch |err| {
                            try self.intoHandler(err, cursor, entry_sp);
                            continue :vm v.step(publish, pc);
                        };
                        v.reload();
                        sp = bound.sp;
                        const blk = regs[lir.arg(0)];
                        const b = blk.cast(RBlock);
                        const passed_blk = if (info.flags.has_block) regs[lir.blk_transfer] else .qnil;
                        const fc: FrameCall = .{
                            .pc = @intCast(pc + 1),
                            .argc = bound.given + 1,
                            .flags = .{
                                .rest_prebuilt = bound.rest_prebuilt,
                                .caller_has_dropargs = info.argc > lir.max_args or info.flags.has_splat,
                            },
                            .callee_overflow = bound.calleeOverflow(),
                        };
                        self.enterFrame(true, fc, blk, passed_blk, cursor) catch |err| {
                            try self.intoHandler(err, cursor, entry_sp);
                            continue :vm v.step(publish, pc);
                        };
                        regs[lir.arg(0)] = b.self;
                        continue :vm v.step(publish, pc);
                    },
                    .iseq, .bmethod => {
                        const is_bm = def.kind == .bmethod;
                        const caller_has_dropargs = info.argc > lir.max_args or info.flags.has_splat;
                        const callee_argc = def.arity().argc();
                        // Nothing to pop when binding left the slots unreserved, as a
                        // prebuilt `*rest` does.
                        const callee_overflow = if (callee_argc > lir.max_args and cc.sp > cc.base_sp) callee_argc - lir.max_args else 0;
                        const passed_blk = if (info.flags.has_block) regs[lir.blk_transfer] else .qnil;
                        const fc: FrameCall = .{
                            .pc = @intCast(pc + 1),
                            .argc = given + 1,
                            .flags = .{
                                .rest_prebuilt = rest_prebuilt,
                                .caller_has_dropargs = caller_has_dropargs,
                                .bmethod = is_bm,
                            },
                            .callee_overflow = @intCast(@min(callee_overflow, 255)),
                        };
                        self.enterFrame(false, fc, target, passed_blk, cursor) catch |err| {
                            try self.intoHandler(err, cursor, entry_sp);
                            continue :vm v.step(publish, pc);
                        };
                        continue :vm v.step(publish, pc);
                    },
                    .binding => {
                        self.ec.sp = sp;
                        self.ec.fp = fp;
                        const iseq = method_mod.codeIseq(self.ec.stack[fp + frame_method]).cast(RISeq);
                        const self_call = info.name == .binding and info.flags.self_call and iseq.locals_escape;
                        const kernel_call = info.name == .binding and regs[lir.arg(0)] == self.rt.mKernel and iseq.locals_escape;
                        const self_v = if (kernel_call) self.ec.stack[fp + frame_self] else regs[lir.arg(0)];
                        const made = if (self_call or kernel_call) eval_mod.frameBinding(self.rt, self_v, fp) else self.rt.raiseLocalsEscape("binding");
                        const result = made catch |err| {
                            try self.intoHandler(err, cursor, entry_sp);
                            continue :vm v.step(publish, pc);
                        };
                        v.reload();
                        regs[lir.ret] = result;
                        returnSaved(self.ec.stack, &sp, regs, x.saved);
                        pc += 1;
                        continue :vm v.step(publish, pc);
                    },
                    .ivar_get => {
                        const recv = regs[lir.arg(0)];
                        const val = recv.readIvarInternal(self.rt, def.ivar());
                        regs[lir.ret] = if (!self.rt.ivarReadNeedsCheck(recv, val)) val else blk: {
                            self.ec.sp = sp;
                            break :blk self.rt.checkIvarRead(recv, def.ivar(), val) catch |err| {
                                try self.intoHandler(err, cursor, entry_sp);
                                continue :vm v.step(publish, pc);
                            };
                        };
                        returnSaved(self.ec.stack, &sp, regs, x.saved);
                        pc += 1;
                        continue :vm v.step(publish, pc);
                    },
                    .ivar_set => {
                        const name = def.ivar();
                        self.ec.sp = sp;
                        regs[lir.arg(0)].writeIvar(self.rt, name, regs[lir.arg(1)]) catch |err| {
                            try self.intoHandler(err, cursor, entry_sp);
                            continue :vm v.step(publish, pc);
                        };
                        v.reload();
                        regs[lir.ret] = regs[lir.arg(1)];
                        returnSaved(self.ec.stack, &sp, regs, x.saved);
                        pc += 1;
                        continue :vm v.step(publish, pc);
                    },
                    .struct_aref => {
                        self.ec.sp = sp;
                        regs[lir.ret] = struct_mod.aref(self.rt, regs[lir.arg(0)], def.structIndex()) catch |err| {
                            try self.intoHandler(err, cursor, entry_sp);
                            continue :vm v.step(publish, pc);
                        };
                        returnSaved(self.ec.stack, &sp, regs, x.saved);
                        pc += 1;
                        continue :vm v.step(publish, pc);
                    },
                    .struct_aset => {
                        self.ec.sp = sp;
                        regs[lir.ret] = struct_mod.aset(self.rt, regs[lir.arg(0)], def.structIndex(), regs[lir.arg(1)]) catch |err| {
                            try self.intoHandler(err, cursor, entry_sp);
                            continue :vm v.step(publish, pc);
                        };
                        v.reload();
                        returnSaved(self.ec.stack, &sp, regs, x.saved);
                        pc += 1;
                        continue :vm v.step(publish, pc);
                    },
                    .zsuper => unreachable,
                    .send, .public_send, .method_call, .missing => unreachable,
                }
            },
            .defmethod => {
                const x: Def = @bitCast(v.words[pc]);
                self.ec.sp = sp;
                // Every operand is read out before the call, because the call allocates
                // the method cells and can grow the method table: `v.iseq.childSlice()` would be
                // stale on the way in, and `defineISeqMethod` holds what it is handed.
                // Through `intoHandler`, not a bare `try`: defining on a frozen class
                // raises, and a raise that skips the rescue table is uncatchable.
                const cref = method_mod.codeCref(self.ec.stack[fp + frame_method]);
                self.rt.defineISeqMethod(cref, v.iseq.symbolIds()[x.sym], v.iseq.childSlice()[x.child]) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };
                v.reload();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .defsmethod => {
                const x: DefS = @bitCast(v.words[pc]);
                self.ec.sp = sp;
                // Defines on `recv`'s singleton class; `cref` is the method body's
                // lexical scope. Both read before the allocating call.
                self.rt.defineSingletonISeqMethod(regs[x.recv], v.iseq.symbolIds()[x.sym], regs[x.cref], v.iseq.childSlice()[x.child]) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };
                v.reload();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .defmodule => {
                const x: DefModule = @bitCast(v.words[pc]);
                self.ec.sp = sp;

                const mv = self.rt.defineModuleISeq(
                    regs[x.cbase],
                    v.iseq.symbolIds()[x.sym],
                    regs[x.cref],
                    v.iseq.childSlice()[x.child],
                ) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };

                self.enterFrame(false, .{ .pc = @intCast(pc + 1) }, mv, .qnil, cursor) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };
                // Nothing allocates between `defineModuleISeq` returning and this
                // read, so the by-value `mv` is still good.
                regs[lir.arg(0)] = method_mod.codeCref(mv).cast(RCRef).crefClass();
                self.ec.stack[fp + frame_self] = regs[lir.arg(0)];
                continue :vm v.step(publish, pc);
            },
            .defclass => {
                const x: DefClass = @bitCast(v.words[pc]);
                self.ec.sp = sp;

                const mv = self.rt.defineClassISeq(
                    regs[x.cbase],
                    v.iseq.symbolIds()[x.sym],
                    regs[x.super],
                    regs[x.cref],
                    v.iseq.childSlice()[x.child],
                ) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };

                self.enterFrame(false, .{ .pc = @intCast(pc + 1) }, mv, .qnil, cursor) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };
                // Nothing allocates between `defineClassISeq` returning and this
                // read, so the by-value `mv` is still good.
                regs[lir.arg(0)] = method_mod.codeCref(mv).cast(RCRef).crefClass();
                self.ec.stack[fp + frame_self] = regs[lir.arg(0)];
                continue :vm v.step(publish, pc);
            },
            .defsclass => {
                const x: DefSClass = @bitCast(v.words[pc]);
                self.ec.sp = sp;

                const mv = self.rt.defineSingletonClassISeq(
                    regs[x.recv],
                    regs[x.cref],
                    v.iseq.childSlice()[x.child],
                ) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };

                self.enterFrame(false, .{ .pc = @intCast(pc + 1) }, mv, .qnil, cursor) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };
                regs[lir.arg(0)] = method_mod.codeCref(mv).cast(RCRef).crefClass();
                self.ec.stack[fp + frame_self] = regs[lir.arg(0)];
                continue :vm v.step(publish, pc);
            },
            .makeblock => {
                const x: MakeBlock = @bitCast(v.words[pc]);
                if (x.escaped == 0) {
                    const iseq_val = v.iseq.childSlice()[x.child];
                    const bs = &self.ec.block_stack;
                    if (bs.top_fp_plus1 == fp + 1) {
                        std.debug.assert(bs.cur != null and bs.cur_len > 0);
                        const top = &bs.cur.?.slots[bs.cur_len - 1];
                        if (top.block.iseq == iseq_val) {
                            std.debug.assert(!iseq_val.cast(RISeq).arity.lambda);
                            top.block.header.bits.payload = .{ .block = .{} };
                            top.block.cref = regs[x.cref];
                            top.block.self = regs[x.self];
                            top.block.block = self.yieldBlock(fp);
                            top.block.ep = regs[x.ep];
                            top.reified = .qnil;
                            regs[x.dst] = Value.fromStackBlock(&top.block);
                            pc += 1;
                            continue :vm v.step(publish, pc);
                        }
                    }
                    regs[x.dst] = try self.makeStackBlockSlow(fp, iseq_val, regs[x.cref], regs[x.self], regs[x.ep]);
                    pc += 1;
                    continue :vm v.step(publish, pc);
                }
                self.ec.sp = sp;
                regs[x.dst] = try self.makeHeapBlock(fp, x);
                v.reload();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .escape_env => {
                const x: EscapeEnv = @bitCast(v.words[pc]);
                self.ec.sp = sp;
                const buf = try self.escapeFrame(fp);
                v.reload();
                regs[x.dst] = buf;
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .escape_block => {
                const x: EscapeEnv = @bitCast(v.words[pc]);
                // Binding a block to a `&b` parameter reifies it as a value, which is
                // the first moment it can outlive the frame that created it — so this
                // is where a stack block materializes on the heap and its env moves
                // off the stack. `yield` and `block_given?` read the block slot
                // without coming through here, so `each { }` stays allocation-free.
                regs[x.dst] = regs[x.cur];
                if (regs[x.cur].isBlock()) {
                    self.ec.sp = sp;
                    regs[x.dst] = try self.reifyBlock(regs[x.cur]);
                    v.reload();
                }
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .checkblock => {
                const x: Mov = @bitCast(v.words[pc]);
                const bv = regs[x.src];
                // `yield` with no block. The qnil is the same one `block_given?`
                // tests, arriving here through `ldrblock`.
                if (bv.raw() <= Value.qnil.raw()) {
                    @branchHint(.unlikely);
                    self.ec.sp = sp;
                    const err = self.rt.raiseWith(self.rt.eLocalJumpError, "no block given (yield)");
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                }
                std.debug.assert(bv.isBlock());
                regs[x.dst] = bv;
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .ldrblockself => {
                const x: Mov = @bitCast(v.words[pc]);
                regs[x.dst] = regs[x.src].blockPtr(RBlock).self;
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .invokeblock => {
                const x: InvokeBlock = @bitCast(v.words[pc]);
                self.ec.sp = sp;

                const blk0 = regs[lir.blk_transfer];
                const b0 = blk0.blockPtr(RBlock);
                const iseq0 = b0.iseq.cast(RISeq);
                const bar = iseq0.arity;
                const lambda = b0.isLambda();

                var given: usize = x.argc - 1;
                if (x.splat == 0 and x.kwsplat == 0 and x.argc <= lir.max_args and
                    (x.pair == 0 or (!lambda and bar.takesPairApart())) and
                    isSimpleBlockCall(bar, lambda, given))
                {
                    if (iseq0.leaf.kind != .none) {
                        regs[lir.ret] = leafBlockValue(iseq0, b0, regs);
                        returnSaved(self.ec.stack, &sp, regs, x.saved);
                        pc += 1;
                        continue :vm v.step(publish, pc);
                    }
                    self.enterFrame(true, .{ .pc = @intCast(pc + 1), .argc = x.argc }, blk0, .qnil, cursor) catch |err| {
                        try self.intoHandler(err, cursor, entry_sp);
                        continue :vm v.step(publish, pc);
                    };
                    continue :vm v.step(publish, pc);
                }

                if (x.splat == 1) {
                    // The compiler hands over a fresh Array, so its elements can be
                    // spread over the slot it sat in and the ones after.
                    const lead = given - 1;
                    const items = regs[lir.arg(@intCast(given))].cast(RArray).slice();
                    if (lead + items.len + 1 > lir.max_args) {
                        try self.intoHandler(self.rt.raisef(self.rt.eNotImplementedError, "a `yield` splat wider than {d} arguments is not supported yet", .{lir.max_args - 1}), cursor, entry_sp);
                        continue :vm v.step(publish, pc);
                    }
                    var staged: [lir.max_args]Value = undefined;
                    for (items, 0..) |item, i| staged[i] = item;
                    for (staged[0..items.len], 0..) |item, i| regs[lir.arg(@intCast(lead + i + 1))] = item;
                    given = lead + items.len;
                }

                const kw_callee = hasKeywordTail(bar) or bar.keywords() > 0;
                if (x.kwsplat == 1 and given > 0) {
                    const last_val = regs[lir.arg(@intCast(given))];
                    if (!last_val.isHash()) {
                        try self.intoHandler(self.rt.raiseWith(self.rt.eNotImplementedError, "`**` on a non-Hash is not supported yet"), cursor, entry_sp);
                        continue :vm v.step(publish, pc);
                    }
                    if (!kw_callee and last_val.cast(RHash).size() == 0) {
                        given -= 1;
                    }
                }

                // A lambda takes the pair packed, CRuby's `rb_block_pair_yield_optimizable`
                // refusing it, so a two-parameter lambda raises rather than splitting it.
                if (x.pair == 1 and (lambda or bar.packs or !bar.takesPairApart())) {
                    std.debug.assert(given == 2);
                    const scope = self.rt.newScope();
                    defer scope.release();
                    const key = scope.holdRef(regs[lir.arg(1)]);
                    const value = scope.holdRef(regs[lir.arg(2)]);
                    const assoc = scope.hold(RArray, try RArray.init(self.rt, 2, self.rt.cArray));
                    assoc.ptr().pushPresized(self.rt.heap, key.get());
                    assoc.ptr().pushPresized(self.rt.heap, value.get());
                    regs[lir.arg(1)] = assoc.get();
                    given = 1;
                    v.reload();
                }

                self.ec.sp = sp;
                const bound = self.bindBlockArgs(sp, sp, regs[lir.blk_transfer], lambda, given, x.kwsplat == 1) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };
                v.reload();
                sp = bound.sp;

                // Entered like an iseq call. The frame's method slot carries the
                // RBlock itself (Views, ldrcref, and yieldBlock read through it),
                // and `yield` passes no block to the block.
                const blk = regs[lir.blk_transfer];
                const fc: FrameCall = .{
                    .pc = @intCast(pc + 1),
                    .argc = bound.given + 1,
                    .flags = .{ .rest_prebuilt = bound.rest_prebuilt },
                    .callee_overflow = bound.calleeOverflow(),
                };
                self.enterFrame(true, fc, blk, .qnil, cursor) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };
                continue :vm v.step(publish, pc);
            },
            .pushframe => {
                const x: FrameOp = @bitCast(v.words[pc]);
                // `base` is `fp + frame_header_len`, set when // the frame was pushed.
                if (sp + x.slots > self.ec.stack.len) {
                    self.ec.sp = sp;
                    try self.intoHandler(self.overflow(), cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                }
                // Fill the stack with undef
                if (x.slots != 0) @memset(std.mem.sliceAsBytes(self.ec.stack[sp..][0..x.slots]), Value.undef_fill_byte);
                sp += x.slots;
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .popframe => {
                const x: FrameOp = @bitCast(v.words[pc]);
                sp -= x.slots;
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .jump => {
                const x: Jump = @bitCast(v.words[pc]);
                if (x.target <= pc) {
                    if (self.rt.interruptPending()) {
                        self.backEdge(sp, fp) catch |err| {
                            try self.intoHandler(err, cursor, entry_sp);
                            continue :vm v.step(publish, pc);
                        };
                        v.reload();
                    }
                    // A profiler came or went: carry on in the loop that matches.
                    if ((self.rt.profiler != null) != publish) {
                        self.ec.sp = sp;
                        self.ec.fp = fp;
                        self.ec.pc = x.target;
                        return error.Respecialize;
                    }
                }
                pc = x.target;
                continue :vm v.step(publish, pc);
            },
            .brif => {
                const x: Brif = @bitCast(v.words[pc]);
                const to = if (regs[x.cond].isTruthy()) x.truthy else x.falsy;
                if (to <= pc) {
                    if (self.rt.interruptPending()) {
                        self.backEdge(sp, fp) catch |err| {
                            try self.intoHandler(err, cursor, entry_sp);
                            continue :vm v.step(publish, pc);
                        };
                        v.reload();
                    }
                    if ((self.rt.profiler != null) != publish) {
                        self.ec.sp = sp;
                        self.ec.fp = fp;
                        self.ec.pc = to;
                        return error.Respecialize;
                    }
                }
                pc = to;
                continue :vm v.step(publish, pc);
            },
            .brcmp, .brcmpi => unreachable,
            inline .brlt, .brlte, .brgt, .brgte, .brlti, .brltei, .brgti, .brgtei => |op| {
                const imm_form = comptime std.mem.endsWith(u8, @tagName(op), "i");
                const lhs, const rhs, const truthy, const falsy = if (imm_form) blk: {
                    const x: BrCmpImm = @bitCast(v.words[pc]);
                    break :blk .{ regs[x.lhs], Value.fromInt(x.imm), x.truthy, x.falsy };
                } else blk: {
                    const x: BrCmp = @bitCast(v.words[pc]);
                    break :blk .{ regs[x.lhs], regs[x.rhs], x.truthy, x.falsy };
                };
                const kind = comptime @tagName(op)[2..if (imm_form) @tagName(op).len - 1 else @tagName(op).len];
                const taken = if (lhs.isFixnum() and rhs.isFixnum()) cmp: {
                    const a = lhs.toInt();
                    const b = rhs.toInt();
                    break :cmp if (comptime std.mem.eql(u8, kind, "lt")) a < b else if (comptime std.mem.eql(u8, kind, "lte")) a <= b else if (comptime std.mem.eql(u8, kind, "gt")) a > b else a >= b;
                } else cmp: {
                    self.ec.sp = sp;
                    const order = try compareReal(self.rt, lhs, rhs);
                    v.reload();
                    const o = order orelse break :cmp false;
                    break :cmp if (comptime std.mem.eql(u8, kind, "lt")) o == .lt else if (comptime std.mem.eql(u8, kind, "lte")) o != .gt else if (comptime std.mem.eql(u8, kind, "gt")) o == .gt else o != .lt;
                };
                const to: usize = if (taken) truthy else falsy;
                if (to <= pc) {
                    if (self.rt.interruptPending()) {
                        self.backEdge(sp, fp) catch |err| {
                            try self.intoHandler(err, cursor, entry_sp);
                            continue :vm v.step(publish, pc);
                        };
                        v.reload();
                    }
                    if ((self.rt.profiler != null) != publish) {
                        self.ec.sp = sp;
                        self.ec.fp = fp;
                        self.ec.pc = to;
                        return error.Respecialize;
                    }
                }
                pc = to;
                continue :vm v.step(publish, pc);
            },
            inline .addi, .subi => |op| {
                const x: ArithImm = @bitCast(v.words[pc]);
                const src = regs[x.src];
                std.debug.assert(src.isInteger());
                if (src.isFixnum()) {
                    const a: i64 = src.toInt();
                    const n = if (op == .addi) a + x.imm else a - x.imm;
                    if (Value.fixnumFits(n)) {
                        regs[x.dst] = Value.fromInt(n);
                        pc += 1;
                        continue :vm v.step(publish, pc);
                    }
                }
                self.ec.sp = sp;
                self.ec.fp = fp;
                const native = if (op == .addi) numeric.intPlus else numeric.intMinus;
                const result = native(self.rt, src, Value.fromInt(x.imm)) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };
                regs[x.dst] = result;
                v.reload();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .leave => {
                const x: Leave = @bitCast(v.words[pc]);
                const result = regs[x.src];
                sp = fp;

                // Back to where this `eval` came in: the value is the caller's, not a
                // frame's. Checked before reading `prev_fp`, so the outermost frame's
                // `qnil` sentinel is never decoded as an offset.
                if (fp == entry_sp) break :vm result;

                const done = fp;
                const fc = self.frameCall(done);
                if (fc.flags.has_stack_block) {
                    @branchHint(.unlikely);
                    self.ec.block_stack.trim(done);
                }
                std.debug.assert(self.ec.block_stack.top_fp_plus1 <= done);
                fp = @intCast(self.ec.stack[done + frame_prev_fp].toInt());
                pc = fc.pc;
                base = fp + frame_header_len;
                self.ec.fp = fp;
                regs[lir.ret] = result;
                v.method = &self.ec.stack[fp + frame_method];
                v.reload();
                if (!fc.flags.caller_has_dropargs and fc.callee_overflow > 0) {
                    sp -= @as(usize, fc.callee_overflow) + 1;
                }
                returnSaved(self.ec.stack, &sp, regs, savedBefore(&v, pc));
                continue :vm v.step(publish, pc);
            },
            .throw => {
                const x: Throw = @bitCast(v.words[pc]);
                const result = regs[x.src];
                // The `popframe` before a throw dropped this frame's slots, but a
                // throw that crosses a handler can land on a pad in this same frame,
                // and landing puts those slots back in scope. Keep them rooted until
                // then: building the throw, or the `LocalJumpError` raised instead,
                // allocates, and a collection that skipped them would leave them
                // naming cells it has since moved.
                sp = @max(sp, base + frameSlots(self.ec.stack[fp + frame_method]));
                self.ec.sp = sp;

                const target = if (x.is_break) blk: {
                    const running = self.ec.stack[fp + frame_method];
                    // A `define_method` body or a lambda: `break` is its `return`.
                    if (running.isLayout(.method) or running.blockPtr(RBlock).isLambda()) break :blk fp;
                    break :blk self.breakTarget(fp, running) orelse {
                        try self.intoHandler(self.rt.raiseWith(self.rt.eLocalJumpError, "break from proc-closure"), cursor, entry_sp);
                        continue :vm v.step(publish, pc);
                    };
                } else blk: {
                    // `return` from inside a block: walk out to the frame that created
                    // it, the same chain `.ldrep` follows, and leave from there.
                    // `env` is the live stack base of the frame running `running`, or
                    // null once the walk has passed through a block whose frame is gone.
                    var env: ?usize = base;
                    var running = self.ec.stack[fp + frame_method];
                    var out_levels = x.depth;
                    while (out_levels > 0) : (out_levels -= 1) {
                        // A `define_method` body is compiled as a block but runs in a
                        // method frame, so the lexical depth baked in here counts
                        // frames this invocation never pushed. The return stops on
                        // that frame — which is the method it returns from, the same
                        // frame CRuby's `TAG_RETURN` throw lands on.
                        if (running.isLayout(.method)) break;
                        // A block run as a lambda keeps its own `return`, whatever the
                        // compiler counted: CRuby's `VM_FRAME_FLAG_LAMBDA` stop.
                        if (running.blockPtr(RBlock).isLambda()) break;
                        const ep = method_mod.codeEp(running);
                        if (ep.isFixnum()) {
                            env = @intCast(ep.toInt());
                            running = self.ec.stack[env.? - frame_header_len + frame_method];
                        } else if (self.liveEnvBase(ep, fp)) |b| {
                            // A block turned into a value has its env on the heap; the
                            // frame still running it points there too.
                            env = b;
                            running = self.ec.stack[b - frame_header_len + frame_method];
                        } else {
                            // That block has returned, but its env is a copy of its
                            // whole frame, so the walk goes on from the code it ran:
                            // `proc { proc { return } }.call.call` still leaves the
                            // method.
                            env = null;
                            running = ep.cast(ArrayBuffer).slice()[frame_method];
                        }
                    }
                    break :blk (env orelse {
                        // The method that made it has already returned.
                        try self.intoHandler(self.rt.raiseWith(self.rt.eLocalJumpError, "unexpected return"), cursor, entry_sp);
                        continue :vm v.step(publish, pc);
                    }) - frame_header_len;
                };

                if (!x.is_break and self.topLevelReturnBlocked(fp, target)) {
                    try self.intoHandler(self.rt.raiseWith(self.rt.eLocalJumpError, "unexpected return"), cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                }

                if (self.crossesHandler(fp, pc, target, entry_sp)) {
                    try self.intoHandler(self.throwLeave(target, result), cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                }
                if (target == entry_sp) break :vm result;
                self.leaveFrame(target, result, cursor);
                continue :vm v.step(publish, pc);
            },
            .ldrep => {
                const x: GetEp = @bitCast(v.words[pc]);
                // Depth 0 is this frame's own env handle, read from the header rather
                // than recomputed from `base`. That indirection is the whole point: an
                // escape rewrites the slot, so a frame that is *still running* follows
                // its env onto the heap instead of going on writing dead stack slots.
                var env = self.ec.stack[fp + frame_env];
                var out_levels = x.depth;
                while (out_levels > 0) : (out_levels -= 1) {
                    // One level out: the creating frame's env, as the block recorded it.
                    const outer = if (env.isHeapObject())
                        // Escaped: the copy keeps the frame layout, so the outer env is
                        // the ep of whatever `frame_method` holds, same as on the stack.
                        method_mod.codeEp(env.cast(ArrayBuffer).slice()[frame_method])
                    else
                        method_mod.codeEp(self.ec.stack[@as(usize, @intCast(env.toInt())) - frame_header_len + frame_method]);

                    // `outer` is what the block captured at creation. If that was a
                    // stack base and the frame has escaped since, its `frame_env` now
                    // names the heap copy; if it hasn't, the slot reads back as the same
                    // base. Forwarding through it unconditionally covers both, so a
                    // block made before its frame escaped still finds the live env.
                    env = self.liveEnv(outer);
                }
                regs[x.dst] = env;
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .ldrlocal => {
                const x: GetLocal = @bitCast(v.words[pc]);
                // `ep` is the env handle `ldrep` resolved: a stack base, or an escaped
                // frame copy whose env area starts past the mirrored header. Resolved
                // again here because the handle in the register may predate an escape.
                const ep = self.liveEnv(regs[x.ep]);
                regs[x.dst] = if (ep.isHeapObject())
                    ep.cast(ArrayBuffer).slice()[frame_header_len + x.offset]
                else
                    self.ec.stack[@as(usize, @intCast(ep.toInt())) + x.offset];
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .strlocal => {
                const x: SetLocal = @bitCast(v.words[pc]);
                const ep = self.liveEnv(regs[x.ep]);
                if (ep.isHeapObject()) {
                    const slots = ep.cast(ArrayBuffer).slice();
                    self.rt.heap.writeRef(ep, &slots[frame_header_len + x.offset], regs[x.src]);
                } else {
                    self.ec.stack[@as(usize, @intCast(ep.toInt())) + x.offset] = regs[x.src];
                }
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .ldrexc => {
                const x: GetException = @bitCast(v.words[pc]);
                // A peek: `errinfo` stays set for as long as the handler runs, which
                // is what makes a bare `raise` in there re-raise. `strexc` on the
                // handler's way out puts back whatever was in flight before.
                regs[x.dst] = self.ec.errinfo;
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .strexc => {
                const x: SetException = @bitCast(v.words[pc]);
                self.ec.errinfo = regs[x.src];
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .ldrglobal, .ldrrglobal => |op| {
                const x: GetGlobal = @bitCast(v.words[pc]);
                const sym = v.iseq.symbolIds()[x.sym];
                if (op == .ldrglobal and self.rt.ractor_id != 0) {
                    self.ec.sp = sp;
                    try self.intoHandler(self.rt.raiseGlobalAccess(sym), cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                }
                if (self.rt.globalAliasTarget(sym)) |target| if (target != sym) {
                    self.ec.sp = sp;
                    if (!publish) self.ec.pc = pc;
                    const val = self.rt.rubyGlobalGetAliased(target);
                    if (!publish) self.ec.pc = ExecutionContext.no_pc;
                    regs[x.dst] = val catch |err| {
                        try self.intoHandler(err, cursor, entry_sp);
                        continue :vm v.step(publish, pc);
                    };
                    v.reload();
                    pc += 1;
                    continue :vm v.step(publish, pc);
                };
                regs[x.dst] = self.rt.globalGetRaw(sym);
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .strglobal => {
                const x: SetGlobal = @bitCast(v.words[pc]);
                self.ec.sp = sp;
                if (!publish) self.ec.pc = pc;
                const wrote = self.rt.rubyGlobalSet(v.iseq.symbolIds()[x.sym], regs[x.src]);
                if (!publish) self.ec.pc = ExecutionContext.no_pc;
                wrote catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };
                v.reload();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .strivar => {
                const x: SetIvar = @bitCast(v.words[pc]);
                self.ec.sp = sp;
                // The write can warn, which reports this line.
                if (!publish) self.ec.pc = pc;
                const wrote = regs[x.recv].writeIvar(self.rt, v.iseq.symbolIds()[x.sym], regs[x.src]);
                if (!publish) self.ec.pc = ExecutionContext.no_pc;
                wrote catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };
                v.reload();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .ldrivar => {
                const x: GetIvar = @bitCast(v.words[pc]);
                // No `sp` publish and no reload: the read cannot allocate, so nothing
                // can move under it, and an unset name is nil rather than raising. Only
                // another Ractor's class can raise, which publishes `sp` first.
                const recv = regs[x.recv];
                const name = v.iseq.symbolIds()[x.sym];
                const val = recv.readIvarInternal(self.rt, name);
                regs[x.dst] = if (!self.rt.ivarReadNeedsCheck(recv, val)) val else blk: {
                    self.ec.sp = sp;
                    break :blk self.rt.checkIvarRead(recv, name, val) catch |err| {
                        try self.intoHandler(err, cursor, entry_sp);
                        continue :vm v.step(publish, pc);
                    };
                };
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .ldrboundtype, .ldrselfboundtype => {
                const x: BoundTypeLoad = @bitCast(v.words[pc]);
                const recv = if (x.op == .ldrselfboundtype) self.ec.stack[fp + frame_self] else regs[x.recv];
                regs[x.dst] = shape_mod.boundTypeOf(self.rt, recv, x.index);
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .strselfivar => {
                const x: SetGlobal = @bitCast(v.words[pc]);
                self.ec.sp = sp;
                if (!publish) self.ec.pc = pc;
                const wrote = self.ec.stack[fp + frame_self].writeIvar(self.rt, v.iseq.symbolIds()[x.sym], regs[x.src]);
                if (!publish) self.ec.pc = ExecutionContext.no_pc;
                wrote catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };
                v.reload();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .ldrselfivar => {
                const x: GetGlobal = @bitCast(v.words[pc]);
                const recv = self.ec.stack[fp + frame_self];
                const name = v.iseq.symbolIds()[x.sym];
                const val = recv.readIvarInternal(self.rt, name);
                regs[x.dst] = if (!self.rt.ivarReadNeedsCheck(recv, val)) val else blk: {
                    self.ec.sp = sp;
                    break :blk self.rt.checkIvarRead(recv, name, val) catch |err| {
                        try self.intoHandler(err, cursor, entry_sp);
                        continue :vm v.step(publish, pc);
                    };
                };
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .strclsivar => {
                const x: SetIvar = @bitCast(v.words[pc]);
                const recv = regs[x.recv];
                std.debug.assert(recv.isClass() or recv.isModule());

                self.ec.sp = sp;
                recv.cvarSet(self.rt, v.iseq.symbolIds()[x.sym], regs[x.src]) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };
                v.reload();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .ldrclsivar => {
                const x: GetIvar = @bitCast(v.words[pc]);
                const recv = regs[x.recv];
                std.debug.assert(recv.isClass() or recv.isModule());

                self.ec.sp = sp;
                regs[x.dst] = recv.cvarGet(self.rt, v.iseq.symbolIds()[x.sym]) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                };
                v.reload();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .pusharg => {
                const x: PushArg = @bitCast(v.words[pc]);
                if (sp + 1 > self.ec.stack.len) {
                    self.ec.sp = sp;
                    try self.intoHandler(self.overflow(), cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                }
                self.ec.stack[sp] = regs[x.src];
                sp += 1;
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .pushcount => {
                const x: PushCount = @bitCast(v.words[pc]);
                if (sp + 1 > self.ec.stack.len) {
                    self.ec.sp = sp;
                    try self.intoHandler(self.overflow(), cursor, entry_sp);
                    continue :vm v.step(publish, pc);
                }
                // A fixnum on top of the overflow args; `dropargs` reads it back.
                self.ec.stack[sp] = Value.fromInt(x.count);
                sp += 1;
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            // Read an incoming argument the caller spilled just below this frame's `fp`.
            .ldrarg => {
                const x: LoadIncoming = @bitCast(v.words[pc]);
                regs[x.dst] = self.ec.stack[fp - x.back];
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .ldrlayout => {
                const x: ParamLayout = @bitCast(v.words[pc]);
                regs[x.dst] = self.incomingCallInfo(fp);
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .paramgiven => {
                const x: ParamGiven = @bitCast(v.words[pc]);
                regs[x.dst] = Value.fromBool(regs[x.src] != Value.absent);
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            // Build the `*rest` Array from the incoming arguments at `[first, argc)`.
            // Those in the register window are read out of `arg(first..)`; any past it
            // sit below `fp` where the caller pushed them, the same slots `ldrarg`
            // reads. `push` roots each value across its own growth, and the array is held
            // across the loop, so a collection here is safe.
            .gather_rest => {
                const x: GatherRest = @bitCast(v.words[pc]);
                const fc = self.frameCall(fp);
                // A splat or `...` forward already built the rest Array and left it in
                // `pending_rest`; the header says whether that actually happened.
                if (fc.flags.rest_prebuilt) {
                    regs[x.dst] = self.ec.pending_rest;
                    self.ec.pending_rest = Value.absent;
                    pc += 1;
                    continue :vm v.step(publish, pc);
                }
                // The width that landed, not the one the site (`x.layout`) was written
                // with: a `send` shifts down one, a splat expands.
                const argc: usize = fc.argc;
                self.ec.sp = sp;

                const n = if (argc > x.first) argc - x.first else 0;
                const scope = self.rt.newScope();
                defer scope.release();
                const arr = scope.holdRef(try RArray.init(self.rt, n, self.rt.cArray));
                var i: usize = x.first;
                while (i < argc) : (i += 1) {
                    const val = if (i < lir.max_args)
                        regs[lir.arg(@intCast(i))]
                    else
                        // `+ 1` skips the overflow count slot sitting at `fp - 1`.
                        self.ec.stack[fp - (argc - i + 1)];
                    try arr.get().cast(RArray).push(self.rt, val);
                }
                regs[x.dst] = arr.get();
                v.reload();
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            .dropargs => {
                // The call pushed its overflow args with the count on top (a
                // fixnum). Drop the count slot and the args it counts. Reading
                // the count back is what lets a splat's runtime arg count work.
                const count: usize = @intCast(self.ec.stack[sp - 1].toInt());
                sp -= count + 1;
                pc += 1;
                continue :vm v.step(publish, pc);
            },
            // Every byte is a valid `Op`, so this is where a word that is not an
            // instruction stops. Costs one compare and one not-taken branch per
            // dispatch, with this body laid out cold, away from the loop.
            _ => return error.InvalidOpcode,
        };
    }

    pub fn callISeqMethod(self: *VM, method: Value, recv: Value, args: []const Value) RtError!Value {
        return self.callISeqMethodWithBlock(method, recv, args, .qnil);
    }

    /// Invoke a block/`Proc` from native code
    pub fn callBlock(self: *VM, blk: Value, args: []const Value) RtError!Value {
        const b = blk.blockPtr(RBlock);
        return self.callISeqMethodWithBlock(blk, b.self, args, .qnil);
    }

    pub fn callISeqMethodWithBlock(self: *VM, method: Value, recv: Value, args: []const Value, blk: Value) RtError!Value {
        if (args.len > 1 and method.isBlock() and method_mod.codeIseq(method).cast(RISeq).arity.packs) {
            const scope = self.rt.newScope();
            defer scope.release();
            const m = scope.holdRef(method);
            const r = scope.holdRef(recv);
            const b = scope.holdRef(blk);
            const v = scope.holdRef(try self.packArgs(args));
            return self.enterISeq(m.get(), r.get(), &.{ v.get(), Value.fromInt(@intCast(args.len)) }, b.get());
        }
        return self.enterISeq(method, recv, args, blk);
    }

    /// A packing block arrives here with its `(value, argc)` pair already made when it
    /// was passed several values, since making it allocates.
    fn enterISeq(self: *VM, method: Value, recv: Value, args: []const Value, blk: Value) RtError!Value {
        if (method.isLayout(.method)) {
            const def = method.cast(RMethod).body();
            if (def.kind == .bmethod) try def.checkRactor(self.rt);
        }
        // `arg(0)` is the receiver, so args get one slot fewer. This re-entrant entry
        // stages straight into the register window and does not spill, so it caps at
        // `max_args`. A Ruby call never reaches here — those go through the interpreter's
        // Call opcode, which spills a wide call to the stack — so only a native caller
        // can arrive over-wide, and this turns that into a raise rather than an
        // out-of-bounds write.
        if (args.len + 1 > lir.max_args) {
            return self.rt.raiseWith(self.rt.eArgumentError, "too many arguments for a re-entrant call");
        }

        const iseq = method_mod.codeIseq(method).cast(RISeq);
        const bm = isBmethod(method);
        const ar = iseq.arity;
        const callee_argc = ar.argc();
        const callee_overflow = if (callee_argc > lir.max_args) callee_argc - lir.max_args else 0;

        if (@frameAddress() < self.ec.cstack_limit +| cstack_headroom) return self.overflow();

        // The saved register file sits at `entry_sp`; the frame goes above it (with room
        // for any overflow parameters the callee expects).
        const base_sp = self.ec.sp + lir.total_regs;
        const frame_at = base_sp + (if (callee_overflow > 0) callee_overflow + 1 else 0);
        if (frame_at + frame_header_len > self.ec.stack.len) return self.overflow();

        // Read out before the file is touched: `args` may alias `self.ec.regs`, and
        // one argument's register can be another's destination.
        var staged: [lir.max_args]Value = undefined;
        staged[0] = recv;
        for (args, 0..) |a, i| staged[i + 1] = a;

        const is_block = method.isBlock();
        const is_lambda = is_block and method.blockPtr(RBlock).isLambda();
        var given = args.len;
        if (is_block and ar.packs) {
            if (args.len <= 1) {
                staged[1] = if (args.len == 1) args[0] else .qnil;
                staged[2] = Value.fromInt(@intCast(args.len));
            }
            given = 2;
        } else if (is_block and !is_lambda) {
            if (given == 1) {
                if (blockAutosplatLen(ar, staged[1])) |n| {
                    if (n + 1 > lir.max_args) {
                        return self.rt.raisef(self.rt.eNotImplementedError, "a block auto-splat wider than {d} arguments is not supported yet", .{lir.max_args - 1});
                    }
                    for (staged[1].cast(RArray).slice(), 0..) |elem, i| staged[i + 1] = elem;
                    given = n;
                }
            }
            // With optionals the posts need their nils too, and a rest-less proc
            // drops what it has no parameter for.
            const wanted: usize = if (ar.optional > 0) ar.minPositional() else ar.required;
            const fill_to = @min(wanted, lir.max_args - 1);
            while (given < fill_to) : (given += 1) staged[given + 1] = .qnil;
            if (ar.optional > 0 or ar.keywords() > 0 or ar.kw_rest) {
                if (ar.maxPositional()) |max| given = @min(given, max);
            }
        }

        const entry_sp = self.ec.sp;
        const entry_fp = self.ec.fp;
        defer {
            if (self.ec.block_stack.top_fp_plus1 > entry_sp) self.ec.block_stack.trim(entry_sp);
            @memcpy(&self.ec.regs, self.ec.stack[entry_sp..][0..lir.total_regs]);
            self.ec.sp = entry_sp;
            self.ec.fp = entry_fp;
        }
        @memcpy(self.ec.stack[entry_sp..][0..lir.total_regs], &self.ec.regs);

        for (staged[0 .. given + 1], 0..) |val, i| {
            self.ec.regs[lir.arg(@intCast(i))] = val;
        }

        self.ec.stack[frame_at + frame_prev_fp] = if (entry_fp) |prev| Value.fromInt(@intCast(prev)) else .qnil;
        // The width after binding, not the one the caller passed: `gather_rest`
        // reads this to build a `*rest` Array.
        self.ec.stack[frame_at + frame_ret_pc] = (FrameCall{
            .argc = @intCast(given + 1),
            .flags = .{ .caller_has_dropargs = false, .bmethod = bm },
            .callee_overflow = @intCast(@min(callee_overflow, 255)),
        }).toValue();
        self.ec.stack[frame_at + frame_method] = method;
        self.ec.stack[frame_at + frame_block] = blk;
        self.ec.stack[frame_at + frame_env] = Value.fromInt(@intCast(frame_at + frame_header_len));
        self.ec.stack[frame_at + frame_self] = if (is_block) method.blockPtr(RBlock).self else staged[0];

        self.ec.pending_call_info = (CallInfo{
            .name = @fromBackingInt(@intCast(0)),
            .argc = @intCast(given + 1),
            .flags = .{},
        }).toValue();

        self.ec.fp = frame_at;
        // Published before `run` so the saved file and the header are both inside
        // the region `forEachRoot` scans.
        self.ec.sp = frame_at + frame_header_len;

        var cc = CallConv{
            .vm = self,
            .base_sp = base_sp,
            .sp = base_sp,
            .given = @intCast(given),
        };
        const callee_kw = iseq.kwNameSlice();
        const kw_tail = hasKeywordTail(ar);
        if (kw_tail) {
            if ((!is_block or is_lambda) and !ar.acceptsPositional(given)) return self.rt.raiseArityFor(ar, given);
            try cc.bindKeywordTail(ar, callee_kw, null, false);
        } else if (hasOptionalTail(ar)) {
            if ((!is_block or is_lambda) and !ar.acceptsPositional(given)) return self.rt.raiseArityFor(ar, given);
            try cc.bindOptionalTail(ar, given);
        } else if (callee_kw.len > 0) {
            if (is_lambda and !ar.acceptsPositional(given)) return self.rt.raiseArityFor(ar, given);
            try cc.bindKeywords(ar, given, &.{}, callee_kw);
            if (is_block and !is_lambda) cc.fill(CallConv.window, ar.required, .qnil);
        } else {
            if (is_lambda and !ar.acceptsPositional(given)) return self.rt.raiseArityFor(ar, given);
            try cc.fillAbsentParams(ar, given);
            if (is_block and !is_lambda) cc.fill(CallConv.window, ar.required, .qnil);
        }
        if (cc.rest_prebuilt) {
            self.ec.stack[frame_at + frame_ret_pc] = (FrameCall{
                .argc = @intCast(given + 1),
                .flags = .{ .rest_prebuilt = true, .caller_has_dropargs = false, .bmethod = bm },
                .callee_overflow = @intCast(@min(callee_overflow, 255)),
            }).toValue();
        }

        return self.runToEntry(frame_at) catch |err| switch (err) {
            error.RubyException => error.RubyException,
            error.OutOfMemory => error.OutOfMemory,
            error.NotImplemented => error.NotImplemented,
            // Encoder bugs, unreachable for validated code. Mapped rather than
            // leaking the VM's error set into the runtime's.
            error.InvalidOpcode, error.EmptyISeq => error.NotImplemented,
        };
    }

    /// The cref of the frame that made the currently-running native call — the
    /// lexical scope `private`/`public`/`protected` mutate when called bare. Valid
    /// only from inside a native method: `self.ec.fp` is the native's own frame, so
    /// this walks up to the Ruby frame that invoked it.
    pub fn callerCref(self: *VM) Value {
        const caller_fp = self.rubyFrameAt(self.ec.fp.?).?;
        return method_mod.codeCref(self.ec.stack[caller_fp + frame_method]);
    }

    pub fn callerScopeCref(self: *VM) ?Value {
        const method_fp = self.rubyFrameAt(self.ec.fp orelse return null) orelse return null;
        const prev = self.ec.stack[method_fp + frame_prev_fp];
        if (prev.isNil()) return null;
        const caller_fp = self.rubyFrameAt(@intCast(prev.toInt())) orelse return null;
        return method_mod.codeCref(self.ec.stack[caller_fp + frame_method]);
    }
};

/// ```
/// stack[fp + 0]  prev_fp   fixnum, or qnil on the outermost frame
/// stack[fp + 1]  ret_pc    fixnum: the call that pushed this frame (`FrameCall`)
/// stack[fp + 2]  method    RMethod: the entry for the running code
/// stack[fp + 3]  block     the block this invocation was passed, or qnil
/// stack[fp + 4]  `base`: the frame's first slot, which is `env[0]` when the
///                frame has an env area and spill slot 0 when it does not
/// ```
///
/// What sits above `base` is the diagram at the top of this file.
/// Undo a `pushregs`: `stack[sp - n..]` holds the registers in `mask`, lowest first.
inline fn restoreRegs(stack: []const Value, sp: *usize, regs: *[lir.total_regs]Value, mask: u16) void {
    sp.* -= @popCount(mask);
    var at = sp.*;
    var m = mask;
    while (m != 0) : (m &= m - 1) {
        regs[@ctz(m)] = stack[at];
        at += 1;
    }
}

/// A call's return undoing the `pushregs` before it. When `ret` is among the
/// saved registers, the result moves to `ret_scratch` first.
inline fn returnSaved(stack: []const Value, sp: *usize, regs: *[lir.total_regs]Value, saved: u16) void {
    if (saved == 0) return;
    if (saved & (1 << lir.ret) != 0) regs[lir.ret_scratch] = regs[lir.ret];
    restoreRegs(stack, sp, regs, saved);
}

/// What the frame-pushing op just before `pc` saved. Class bodies have no room in
/// their word for it; a `popregs` after them restores theirs.
inline fn savedBefore(v: *const Views, pc: usize) u16 {
    comptime std.debug.assert(@bitOffsetOf(Call, "saved") == 48 and @bitOffsetOf(InvokeBlock, "saved") == 48 and
        @bitOffsetOf(Index, "saved") == 48 and @bitOffsetOf(Index, "ci") == @bitOffsetOf(Call, "ci"));
    return switch (v.opAt(pc - 1)) {
        .call, .callstatic, .callfinal, .invokeblock, .cget, .cset => @truncate(v.words[pc - 1] >> 48),
        else => 0,
    };
}

/// The `ret_pc` header word: the call that pushed the frame, not just where to resume.
/// The one place a callee can always find it — a non-spilling call leaves no word below
/// `fp`, and `leave` restores `sp` to `fp`, so none can be grown for it.
const FrameCall = bitpack struct(u64) {
    /// Where the caller resumes, plus one: `0` means no bytecode caller (a frame
    /// entered from a native, or the top of an `eval`), the test every frame walk
    /// stops on. A native's own frame records it too, for a walk that starts at the
    /// native (a profiler sample, a parked thread); the walks that stop on `0` reach
    /// the re-entry frame above a native first and never read it.
    pc: u32 = 0,
    /// The width that actually arrived, receiver included; a splat, `...` or `send`
    /// all diverge from the site's static `argc`. Zero when the frame has no params.
    argc: u16 = 0,
    flags: Flags = .{},
    callee_overflow: u8 = 0,

    const Flags = bitpack struct(u8) {
        /// The `*rest` Array was built at the call boundary and left in
        /// `ec.pending_rest`. What the dispatch did, not what the site says.
        rest_prebuilt: bool = false,
        /// This frame has an entry in `ec.svars`.
        has_svar: bool = false,
        /// This frame owns at least one `StackBlock` on `ec.block_stack`.
        has_stack_block: bool = false,
        caller_has_dropargs: bool = false,
        /// A `define_method` body: `yield` and `block_given?` mean the block it
        /// closed over, kept on its def, not the one passed to the call.
        bmethod: bool = false,
        _pad: u3 = 0,
    };

    /// The widest call `argc` can hold; the splat expansion checks it and raises the
    /// stack-overflow error rather than truncating.
    const max_argc: usize = std.math.maxInt(u16);

    /// A fixnum, so the conservative stack scan reads an integer, not a pointer.
    inline fn toValue(self: FrameCall) Value {
        return Value.fromInt(@intCast(@as(u64, @bitCast(self))));
    }

    inline fn fromValue(v: Value) FrameCall {
        return @bitCast(@as(u64, @intCast(v.toInt())));
    }
};

const frame_prev_fp = 0;
pub const frame_ret_pc = 1;
pub const frame_method = 2;
const frame_block = 3;
pub const frame_env = 4;
const frame_self = 5;
pub const frame_header_len = 6;

/// Where an unwind resumes. `sp` and `base` follow from `fp`, so they are not here.
const Landing = struct { fp: usize, pc: usize };
const Unwound = union(enum) { pad: Landing, leave: usize };

/// A frame's slot count, read back from the `pushframe` its entry block opens with,
/// which is what makes the top of a frame recoverable without a second header word.
/// A function with no slots emits none.
fn frameSlots(method: Value) u16 {
    const words = method_mod.codeIseq(method).cast(RISeq).insns();
    const first: FrameOp = @bitCast(words[0]);
    return if (first.op == .pushframe) first.slots else 0;
}

/// The dispatch loop's cached view of the ISeq cell it is executing: the word stream
/// and the four pools its operands index into, derived once instead of re-chased
/// through the frame on every instruction.
///
/// Use this to reload pointers on instructions that allocate
const Views = struct {
    const check = std.debug.runtime_safety;

    heap: *const Heap,
    method: *const Value,

    words: []const u64,
    /// The running sequence, for the pools a few instructions read. Only `words` is
    /// kept as a slice: every instruction reads it, and `reload` runs on every call
    /// and return.
    iseq: *RISeq,
    /// `heap.allocation_count` as of the last `reload`, for `opAt`'s check.
    allocation_count: if (check) u64 else void,
    published_pc: *usize,

    fn init(heap: *const Heap, method: *const Value, published_pc: *usize) Views {
        var v: Views = undefined;
        v.heap = heap;
        v.method = method;
        v.published_pc = published_pc;
        v.reload();
        return v;
    }

    fn reload(v: *Views) void {
        v.iseq = method_mod.codeIseq(v.method.*).cast(RISeq);
        v.words = v.iseq.insns();
        if (check) v.allocation_count = v.heap.allocation_count;
    }

    /// Record a bump-pointer allocation that cannot collect and therefore cannot move `v.iseq`.
    inline fn syncAlloc(v: *Views) void {
        if (check) v.allocation_count = v.heap.allocation_count;
    }

    inline fn opAt(v: *const Views, pc: usize) Op {
        if (check) std.debug.assert(v.allocation_count == v.heap.allocation_count);
        return opOf(v.words[pc]);
    }

    inline fn step(v: *const Views, comptime publish: bool, pc: usize) Op {
        if (publish) @atomicStore(usize, v.published_pc, pc, .monotonic);
        return v.opAt(pc);
    }
};

/// One `u64` per instruction. The pools those words index into live in the
/// `RISeq` cell they are encoded next to.
///
/// The LIR is a tagged union holding slices and pointers — fine for a compiler to
/// walk, useless as an execution format: the interpreter would chase a pointer to
/// find out what to do, and nothing about it could be cached or handed to a JIT.
/// Here every operand is a small integer, either a register or an index into one of
/// those pools, so a word means the same thing wherever it is read from.
///
/// Declared first in every layout below, so it lands in the **low 8 bits** of the
/// word. That is the whole trick: a decoder reads the opcode before it knows the
/// shape, and then knows the shape.
///
/// **Non-exhaustive on purpose.** Every one of the 256 byte values is then a valid
/// `Op`, so `@enumFromInt` on a word is defined behaviour and the `_` prong is where
/// a byte nobody encodes gets rejected. Exhaustive, it would be UB: `@enumFromInt`
/// is unchecked in ReleaseFast, and with seventeen opcodes the dispatch mask is
/// `& 0x1f` — which admits 17..31, past the end of a seventeen-entry jump table. That
/// combination segfaults rather than trapping.
///
/// Do **not** pad this to a power of two to make the mask exact. It removes the crash
/// by aliasing the leftover bytes onto real opcodes, so a corrupt word executes some
/// other instruction instead of failing. `_` costs `cmp`/`b.hs` per dispatch and says
/// what happened.
pub const Op = opEnum: {
    // Generate all of the op codes from LIR instructions.  Same name / order
    // `callstatic` and `callfinal` are a LIR `call` with a `static` or `final` class,
    // `ldri` an `ldrimm` small enough to carry, and the `br<cmp>` ops a `brcmp` or
    // `brcmpi` by comparison, so none has a LIR insn of its own.
    const names = @typeInfo(lir.LirInsn).@"union".field_names ++ .{
        "callstatic", "callfinal", "ldri",
        "brlt",       "brlte",     "brgt",
        "brgte",      "brlti",     "brltei",
        "brgti",      "brgtei",
    };
    var nm: [names.len][]const u8 = undefined;
    var values: [names.len]u8 = undefined;
    for (names, 0..) |n, i| {
        nm[i] = n;
        values[i] = @intCast(i);
    }
    break :opEnum @Enum(u8, .nonexhaustive, &nm, &values);
};

fn definedValue(rt: *Runtime, kind: ir.DefinedKind, on: Value, caller: Value, id: SymbolId) !Value {
    const present = switch (kind) {
        // Mirror `get_constant`'s lookup (see `Runtime.constLookup`): a bare constant
        // arrives with `on` = the cref and walks the lexical scope + ancestors, while a
        // `::` path arrives with `on` = the class/module and walks from there. Unlike
        // `constLookup`, a non-class `::` receiver is just "not defined" here, not a raise.
        .constant => if (on.isCref())
            rt.crefConstDefined(on, id)
        else
            (on.isClass() or on.isModule()) and rt.scopedConstDefined(on, id),
        .ivar => on.ivarDefined(rt, id),
        .gvar => blk: {
            try rt.checkGlobalAccess(id);
            try rt.checkGlobalAccess(rt.resolveGlobalAlias(id));
            break :blk rt.globalDefined(id);
        },
        .cvar => on.cvarDefined(rt, id),
        .func => if (rt.findMethod(on, id)) |m| rt.resolveZSuper(rt.classOf(on), m) != null else false,
        .method => if (rt.findMethod(on, id)) |m|
            if (rt.resolveZSuper(rt.classOf(on), m) == null) false else switch (m.cast(RMethod).visibility) {
                .public => true,
                .private => false,
                .protected => rt.isKindOf(caller, m.cast(RMethod).owner),
            }
        else
            false,
    };
    if (!present) return Value.qnil;
    return rt.newFrozenString(switch (kind) {
        .constant => "constant",
        .ivar => "instance-variable",
        .gvar => "global-variable",
        .cvar => "class variable",
        .func, .method => "method",
    });
}

/// `/#{...}/` at run time. The source is copied and frozen because the `Regexp`
/// keeps it, and the register holds whatever `concatstring` just built.
fn buildRegexp(rt: *Runtime, joined: Value, options: regexp.Options, enc: ?encoding.Enc) RtError!Value {
    const scope = rt.newScope();
    defer scope.release();
    const held = scope.holdRef(joined);
    var opts = options;
    var src = held.get();
    const is_seven_bit = encoding.coderange.searchNonAscii(src.cast(RString).slice()) == null;
    if (enc) |target_idx| {
        if (src.encodingIndex() != target_idx) {
            if (!is_seven_bit) {
                return rt.raiseWith(rt.eRegexpError, "encoding mismatch in interpolated regexp");
            }
            src = try rt.newStringIn(src.cast(RString).slice(), target_idx);
        }
    } else if (opts.encoding_none) {
        if (is_seven_bit) {
            if (src.encodingIndex() != .ascii_8bit) {
                src = try rt.newStringIn(src.cast(RString).slice(), .ascii_8bit);
            }
        } else if (src.encodingIndex() != .ascii_8bit) {
            return rt.raiseWith(rt.eRegexpError, "ASCII-8BIT regexp with non-ASCII pattern");
        }
        opts.fixed_encoding = false;
    }
    return RRegexp.init(rt, try rt.dupFrozenString(src), opts);
}

/// Opcodes are dense from 0, so this is also the first *invalid* op byte, which is
/// what the rejection test needs. `field_names` excludes `_`, so this stays a count of
/// the real opcodes.
const op_count = @typeInfo(Op).@"enum".field_names.len;

pub const Mov = bitpack struct(u64) { op: Op, dst: u8, src: u8, _pad: u40 = 0 };
pub const CheckType = bitpack struct(u64) { op: Op, dst: u8, src: u8, types: object.TypeSet.Bits, _pad: @Int(.unsigned, 40 - @bitSizeOf(object.TypeSet.Bits)) = 0 };
pub const CheckCmp = bitpack struct(u64) { op: Op, dst: u8, src: u8, lhs: u8, rhs: u8, _pad: u24 = 0 };
/// `class` is `no_class` when only atoms are accepted.
pub const CheckDecl = bitpack struct(u64) {
    op: Op,
    dst: u8,
    src: u8,
    class: u8,
    bound_type: u8 = no_class,
    types: object.TypeSet.Bits,
    _pad: @Int(.unsigned, 64 - 8 * 5 - @bitSizeOf(object.TypeSet.Bits)) = 0,

    pub const no_class: u8 = 0xff;
};
pub const IsType = CheckDecl;
pub const BoundTypeLoad = bitpack struct(u64) { op: Op, dst: u8, recv: u8, index: u8, _pad: u32 = 0 };
pub const BindType = bitpack struct(u64) {
    op: Op,
    obj: u8,
    class: u8,
    atoms: object.TypeSet.Bits,
    index: u8,
    count: u8,
    _pad: @Int(.unsigned, 64 - 8 * 5 - @bitSizeOf(object.TypeSet.Bits)) = 0,

    pub const no_class: u8 = 0xff;
};
pub const IsBuiltin = bitpack struct(u64) { op: Op, dst: u8, recv: u8, sym: u16, owner: ir.BuiltinOwner, _pad: u16 = 0 };

/// Whether `v` has one of the atoms in `bits`. Deliberately `noinline`: `run` is one huge
/// function whose Debug stack frame is already huge, and every local inlined into it
/// shrinks how deep native-to-Ruby re-entry can nest on a fixed C stack.
/// A human name for a `coerce_to` target set, for its `TypeError` message. Only
/// the sets the `coerce_to` primitive can name reach here; anything else is the
/// compiler emitting a target it never should.
fn coerceTargetName(bits: object.TypeSet.Bits) []const u8 {
    const set = object.TypeSet.fromBits(bits);
    if (set.isOnly(.fixnum)) return "Integer";
    return "the expected type";
}
pub const Dup = bitpack struct(u64) { op: Op, dst: u8, src: u8, layout: object.Layout, _pad: u32 = 0 };
pub const SatAdd = bitpack struct(u64) { op: Op, dst: u8, src: u8, imm: i16, _pad: u24 = 0 };
/// Same bits as `Mov`, deliberately a different type: a push names two stack
/// operands rather than a destination and a source, and a use site that reads
/// `x.dst` off one of these has a bug the names should be able to catch.
pub const RegMask = bitpack struct(u64) { op: Op, _pad: u40 = 0, mask: u16 };
pub const Leave = bitpack struct(u64) { op: Op, src: u8, _pad: u48 = 0 };
/// `ir.ThrowKind` flattened: `depth` is the `return`'s, unused for a `break`.
pub const Throw = bitpack struct(u64) { op: Op, src: u8, depth: u16 = 0, is_break: bool = false, _pad: u31 = 0 };
pub const Load = bitpack struct(u64) { op: Op, dst: u8, slot: u16, _pad: u32 = 0 };
pub const Store = bitpack struct(u64) { op: Op, src: u8, slot: u16, _pad: u32 = 0 };
pub const CrefLoad = bitpack struct(u64) { op: Op, dst: u8, _pad: u48 = 0 };
pub const BlockLoad = bitpack struct(u64) { op: Op, dst: u8, maybe_bmethod: u1 = 0, _pad: u47 = 0 };
pub const Const = bitpack struct(u64) { op: Op, dst: u8, k: u16, _pad: u32 = 0 };
/// An immediate whose word fits in the instruction, so loading it touches no pool.
pub const LoadImm = bitpack struct(u64) {
    op: Op,
    dst: u8,
    raw: i48,

    fn of(v: Value) ?i48 {
        const word: i64 = @bitCast(v.raw());
        return std.math.cast(i48, word);
    }

    fn value(x: LoadImm) Value {
        return Value.fromRaw(@bitCast(@as(i64, x.raw)));
    }
};
/// Three registers: `str` is the `to_s` result being checked, `recv` the object it
/// came from, needed only for the fallback.
pub const AnyToString = bitpack struct(u64) { op: Op, dst: u8, recv: u8, str: u8, _pad: u32 = 0 };
pub const ConcatString = bitpack struct(u64) { op: Op, dst: u8, lhs: u8, rhs: u8, _pad: u32 = 0 };
pub const Eql = bitpack struct(u64) { op: Op, dst: u8, lhs: u8, rhs: u8, _pad: u32 = 0 };
pub const GetBackref = bitpack struct(u64) { op: Op, dst: u8, which: regexp.Backref, _pad: u32 = 0 };

pub const ToRegexp = bitpack struct(u64) { op: Op, dst: u8, src: u8, options: regexp.Options, enc: u8 = 0, _pad: u24 = 0 };
/// Same widths as `Str` and deliberately a different type: `sym` indexes the *symbol*
/// pool, and a site that fed one of these to the literal pool would be a bug.
pub const Sym = bitpack struct(u64) { op: Op, dst: u8, sym: u16, _pad: u32 = 0 };
pub const GetGlobal = bitpack struct(u64) { op: Op, dst: u8, sym: u16, _pad: u32 = 0 };
pub const SetGlobal = bitpack struct(u64) { op: Op, src: u8, sym: u16, _pad: u32 = 0 };
pub const GetConstant = bitpack struct(u64) { op: Op, dst: u8, owner: u8, sym: u16, _pad: u24 = 0 };
pub const Defined = bitpack struct(u64) { op: Op, dst: u8, on: u8, sym: u16, kind: ir.DefinedKind, caller: u8, _pad: u8 = 0 };
/// Same three operand widths as `GetConstant` and deliberately a different type: the
/// register here is read, not written, and a site that reads `x.dst` off one of these
/// is a bug the names should catch.
pub const SetConstant = bitpack struct(u64) { op: Op, owner: u8, src: u8, sym: u16, _pad: u24 = 0 };
pub const CbaseGet = bitpack struct(u64) { op: Op, dst: u8, cref: u8, _pad: u40 = 0 };
/// `sym`, here and in `Call`, indexes the ISeq's symbol pool: a method name is an id,
/// resolved once at encode time rather than looked up per call.
pub const Def = bitpack struct(u64) { op: Op, _pad0: u8 = 0, sym: u16, child: u16, _pad: u16 = 0 };
pub const DefS = bitpack struct(u64) { op: Op, recv: u8, cref: u8, sym: u16, child: u16, _pad: u8 = 0 };
pub const ParamLayout = bitpack struct(u64) { op: Op, dst: u8, _pad: u48 = 0 };
pub const ParamGiven = bitpack struct(u64) { op: Op, dst: u8, src: u8, _pad: u40 = 0 };
pub const GatherRest = bitpack struct(u64) { op: Op, dst: u8, layout: u8, first: u16, _pad: u24 = 0 };
pub const DefModule = bitpack struct(u64) { op: Op, cbase: u8, cref: u8, sym: u16, child: u16, _pad: u8 = 0 };
pub const DefClass = bitpack struct(u64) { op: Op, cbase: u8, cref: u8, super: u8, sym: u16, child: u16 };
pub const DefSClass = bitpack struct(u64) { op: Op, recv: u8, cref: u8, child: u16, _pad: u24 = 0 };
pub const MakeBlock = bitpack struct(u64) { op: Op, dst: u8, self: u8, cref: u8, ep: u8, child: u16, escaped: u1 = 0, _pad: u7 = 0 };
pub const EscapeEnv = bitpack struct(u64) { op: Op, dst: u8, cur: u8, _pad: u40 = 0 };
// `saved` is always the top 16 bits, where `leave` finds it: see `savedAt`.
pub const InvokeBlock = bitpack struct(u64) { op: Op, argc: u8, pair: u1, splat: u1 = 0, kwsplat: u1 = 0, _pad: u29 = 0, saved: u16 = 0 };
/// `k` is only read by `callstatic`: the `consts` index of its class, with the
/// bound method in the slot after it.
pub const Call = bitpack struct(u64) {
    op: Op,
    ci: u16,
    k: u16 = 0,
    simple: bool = false,
    /// The receiver is the frame's `self`, not yet in its register.
    recv_self: bool = false,
    _pad: u6 = 0,
    saved: u16 = 0,
};
pub const FrameOp = bitpack struct(u64) { op: Op, _pad0: u8 = 0, slots: u16, _pad: u32 = 0 };
pub const Jump = bitpack struct(u64) { op: Op, _pad0: u8 = 0, target: u32, _pad: u16 = 0 };
pub const Brif = bitpack struct(u64) { op: Op, cond: u8, truthy: u24, falsy: u24 };
pub const BrCmp = bitpack struct(u64) { op: Op, lhs: u8, rhs: u8, truthy: u20, falsy: u20 };
pub const BrCmpImm = bitpack struct(u64) { op: Op, lhs: u8, imm: i8, truthy: u20, falsy: u20 };
pub const ArithImm = bitpack struct(u64) { op: Op, dst: u8, src: u8, imm: i16, _pad: u24 = 0 };
pub const GetEp = bitpack struct(u64) { op: Op, dst: u8, depth: u16, _pad: u32 = 0 };
pub const GetLocal = bitpack struct(u64) { op: Op, dst: u8, ep: u8, offset: u16, _pad: u24 = 0 };
pub const SetLocal = bitpack struct(u64) { op: Op, ep: u8, src: u8, offset: u16, _pad: u24 = 0 };
pub const GetException = bitpack struct(u64) { op: Op, dst: u8, _pad: u48 = 0 };
pub const SetException = bitpack struct(u64) { op: Op, src: u8, _pad: u48 = 0 };
pub const NewHash = bitpack struct(u64) { op: Op, dst: u8, size: u8, _pad: u40 = 0 };
pub const NewArray = bitpack struct(u64) { op: Op, dst: u8, size: u8, _pad: u40 = 0 };
pub const NewRange = bitpack struct(u64) { op: Op, dst: u8, begin: u8, end: u8, exclude: u1, _pad: u31 = 0 };
pub const Aset = bitpack struct(u64) { op: Op, recv: u8, key: u8, value: u8, _pad: u32 = 0 };
pub const Aget = bitpack struct(u64) { op: Op, dst: u8, recv: u8, key: u8, _pad: u32 = 0 };
/// Answers in `ret`, the way a call does.
pub const Hget = bitpack struct(u64) { op: Op, recv: u8, key: u8, _pad: u24 = 0, saved: u16 = 0 };
/// `cget`/`cset`. `ci` and `saved` sit where `Call` has them, so the fallback runs
/// the `call` handler on this same word.
pub const Index = bitpack struct(u64) { op: Op, ci: u16, recv: u8, key: u8, value: u8 = 0, saved: u16 = 0 };
pub const SetIvar = bitpack struct(u64) { op: Op, recv: u8, src: u8, sym: u16, _pad: u24 = 0 };
/// `sym` indexes the symbol pool, the same as `SetIvar`: `Value.readIvarInternal` looks the
/// name up in the shape tree.
pub const GetIvar = bitpack struct(u64) { op: Op, dst: u8, recv: u8, sym: u16, _pad: u24 = 0 };
/// `index` selects the native fn from `primitive.table`; `argc` counts `self`.
/// No symbol-pool entry — the index is the resolution.
pub const InvokeBuiltin = bitpack struct(u64) { op: Op, argc: u8, index: u16, _pad: u16 = 0, saved: u16 = 0 };
pub const PushArg = bitpack struct(u64) { op: Op, src: u8, _pad: u48 = 0 };
pub const PushCount = bitpack struct(u64) { op: Op, _pad0: u8 = 0, count: u16, _pad: u32 = 0 };
pub const LoadIncoming = bitpack struct(u64) { op: Op, dst: u8, back: u16, _pad: u32 = 0 };
pub const DropArgs = bitpack struct(u64) { op: Op, dynamic: bool, _pad0: u7 = 0, count: u16, _pad: u32 = 0 };
pub const Alias = bitpack struct(u64) { op: Op, cref: u8, new_name: u8, old_name: u8, lock: function_mod.Lock = .none, _pad: u24 = 0 };

pub const Encoded = union(Op) {
    alen: Mov,
    mov: Mov,
    ldrslot: Load,
    strslot: Store,
    ldrcref: CrefLoad,
    ldrself: CrefLoad,
    ldrfrozencore: CrefLoad,
    ldrrootcbase: CrefLoad,
    ldrblock: BlockLoad,
    ldrimm: Const,
    dup: Dup,
    toregexp: ToRegexp,
    getbackref: GetBackref,
    anytostring: AnyToString,
    concatstring: ConcatString,
    ldrsym: Sym,
    ldrconst: GetConstant,
    defined: Defined,
    strconst: SetConstant,
    ldrcbase: CbaseGet,
    tst: Mov,
    gte: Eql,
    gt: Eql,
    lte: Eql,
    lt: Eql,
    not: Mov,
    intern: Mov,
    allocate: Mov,
    eql: Eql,
    istype: IsType,
    isbuiltin: IsBuiltin,
    bindtype: BindType,
    checktype: CheckType,
    checkcmp: CheckCmp,
    checkdecl: CheckDecl,
    add: Eql,
    sub: Eql,
    mul: Eql,
    div: Eql,
    satadd: SatAdd,
    addi: ArithImm,
    subi: ArithImm,
    fixsign: Mov,
    defmethod: Def,
    defsmethod: DefS,
    defmodule: DefModule,
    defclass: DefClass,
    defsclass: DefSClass,
    makeblock: MakeBlock,
    escape_env: EscapeEnv,
    escape_block: EscapeEnv,
    checkblock: Mov,
    ldrblockself: Mov,
    invokeblock: InvokeBlock,
    call: Call,
    pushregs: RegMask,
    popregs: RegMask,
    pushframe: FrameOp,
    popframe: FrameOp,
    jump: Jump,
    brif: Brif,
    brcmp: BrCmp,
    brcmpi: BrCmpImm,
    leave: Leave,
    throw: Throw,
    ldrep: GetEp,
    ldrlocal: GetLocal,
    strlocal: SetLocal,
    ldrexc: GetException,
    strexc: SetException,
    newhash: NewHash,
    newarray: NewArray,
    newrange: NewRange,
    aset: Aset,
    aget: Aget,
    hset: Aset,
    hget: Hget,
    cset: Index,
    cget: Index,
    alias: Alias,
    strivar: SetIvar,
    ldrivar: GetIvar,
    ldrboundtype: BoundTypeLoad,
    ldrselfboundtype: BoundTypeLoad,
    strselfivar: SetGlobal,
    ldrselfivar: GetGlobal,
    strclsivar: SetIvar,
    ldrclsivar: GetIvar,
    invokebuiltin: InvokeBuiltin,
    strglobal: SetGlobal,
    ldrglobal: GetGlobal,
    ldrrglobal: GetGlobal,
    pusharg: PushArg,
    pushcount: PushCount,
    ldrarg: LoadIncoming,
    dropargs: DropArgs,
    ldrlayout: ParamLayout,
    paramgiven: ParamGiven,
    gather_rest: GatherRest,
    callstatic: Call,
    callfinal: Call,
    ldri: LoadImm,
    brlt: BrCmp,
    brlte: BrCmp,
    brgt: BrCmp,
    brgte: BrCmp,
    brlti: BrCmpImm,
    brltei: BrCmpImm,
    brgti: BrCmpImm,
    brgtei: BrCmpImm,
};

/// The checked read, for the disassembler and for tests.
///
/// `Op` being non-exhaustive is what makes this a plain switch: the cast cannot be
/// out of range, so validation is the `_` prong rather than a test that has to happen
/// before the `@bitCast`. `VM.eval` reaches for `opOf` and switches on the same enum;
/// what it skips is building an `Encoded`, not the range check.
pub fn decode(word: u64) error{InvalidOpcode}!Encoded {
    return switch (opOf(word)) {
        .alen => .{ .alen = @bitCast(word) },
        .mov => .{ .mov = @bitCast(word) },
        .ldrslot => .{ .ldrslot = @bitCast(word) },
        .strslot => .{ .strslot = @bitCast(word) },
        .ldrcref => .{ .ldrcref = @bitCast(word) },
        .ldrself => .{ .ldrself = @bitCast(word) },
        .ldrfrozencore => .{ .ldrfrozencore = @bitCast(word) },
        .ldrrootcbase => .{ .ldrrootcbase = @bitCast(word) },
        .ldrblock => .{ .ldrblock = @bitCast(word) },
        .ldrimm => .{ .ldrimm = @bitCast(word) },
        .dup => .{ .dup = @bitCast(word) },
        .toregexp => .{ .toregexp = @bitCast(word) },
        .getbackref => .{ .getbackref = @bitCast(word) },
        .anytostring => .{ .anytostring = @bitCast(word) },
        .concatstring => .{ .concatstring = @bitCast(word) },
        .ldrsym => .{ .ldrsym = @bitCast(word) },
        .ldrconst => .{ .ldrconst = @bitCast(word) },
        .defined => .{ .defined = @bitCast(word) },
        .strconst => .{ .strconst = @bitCast(word) },
        .ldrcbase => .{ .ldrcbase = @bitCast(word) },
        .tst => .{ .tst = @bitCast(word) },
        .eql => .{ .eql = @bitCast(word) },
        .gte => .{ .gte = @bitCast(word) },
        .gt => .{ .gt = @bitCast(word) },
        .lte => .{ .lte = @bitCast(word) },
        .lt => .{ .lt = @bitCast(word) },
        .not => .{ .not = @bitCast(word) },
        .intern => .{ .intern = @bitCast(word) },
        .allocate => .{ .allocate = @bitCast(word) },
        .istype => .{ .istype = @bitCast(word) },
        .isbuiltin => .{ .isbuiltin = @bitCast(word) },
        .bindtype => .{ .bindtype = @bitCast(word) },
        .checktype => .{ .checktype = @bitCast(word) },
        .checkcmp => .{ .checkcmp = @bitCast(word) },
        .checkdecl => .{ .checkdecl = @bitCast(word) },
        .ldrboundtype => .{ .ldrboundtype = @bitCast(word) },
        .ldrselfboundtype => .{ .ldrselfboundtype = @bitCast(word) },
        .add => .{ .add = @bitCast(word) },
        .sub => .{ .sub = @bitCast(word) },
        .mul => .{ .mul = @bitCast(word) },
        .div => .{ .div = @bitCast(word) },
        .satadd => .{ .satadd = @bitCast(word) },
        .fixsign => .{ .fixsign = @bitCast(word) },
        .defmethod => .{ .defmethod = @bitCast(word) },
        .defsmethod => .{ .defsmethod = @bitCast(word) },
        .defmodule => .{ .defmodule = @bitCast(word) },
        .defclass => .{ .defclass = @bitCast(word) },
        .defsclass => .{ .defsclass = @bitCast(word) },
        .makeblock => .{ .makeblock = @bitCast(word) },
        .escape_env => .{ .escape_env = @bitCast(word) },
        .escape_block => .{ .escape_block = @bitCast(word) },
        .checkblock => .{ .checkblock = @bitCast(word) },
        .ldrblockself => .{ .ldrblockself = @bitCast(word) },
        .invokeblock => .{ .invokeblock = @bitCast(word) },
        .call => .{ .call = @bitCast(word) },
        .pushregs => .{ .pushregs = @bitCast(word) },
        .popregs => .{ .popregs = @bitCast(word) },
        .pushframe => .{ .pushframe = @bitCast(word) },
        .popframe => .{ .popframe = @bitCast(word) },
        .jump => .{ .jump = @bitCast(word) },
        .brif => .{ .brif = @bitCast(word) },
        .brcmp => .{ .brcmp = @bitCast(word) },
        .brcmpi => .{ .brcmpi = @bitCast(word) },
        .brlt => .{ .brlt = @bitCast(word) },
        .brlte => .{ .brlte = @bitCast(word) },
        .brgt => .{ .brgt = @bitCast(word) },
        .brgte => .{ .brgte = @bitCast(word) },
        .brlti => .{ .brlti = @bitCast(word) },
        .brltei => .{ .brltei = @bitCast(word) },
        .brgti => .{ .brgti = @bitCast(word) },
        .brgtei => .{ .brgtei = @bitCast(word) },
        .addi => .{ .addi = @bitCast(word) },
        .subi => .{ .subi = @bitCast(word) },
        .leave => .{ .leave = @bitCast(word) },
        .throw => .{ .throw = @bitCast(word) },
        .ldrep => .{ .ldrep = @bitCast(word) },
        .ldrlocal => .{ .ldrlocal = @bitCast(word) },
        .strlocal => .{ .strlocal = @bitCast(word) },
        .ldrexc => .{ .ldrexc = @bitCast(word) },
        .strexc => .{ .strexc = @bitCast(word) },
        .newhash => .{ .newhash = @bitCast(word) },
        .newarray => .{ .newarray = @bitCast(word) },
        .newrange => .{ .newrange = @bitCast(word) },
        .aset => .{ .aset = @bitCast(word) },
        .aget => .{ .aget = @bitCast(word) },
        .hset => .{ .hset = @bitCast(word) },
        .hget => .{ .hget = @bitCast(word) },
        .cset => .{ .cset = @bitCast(word) },
        .cget => .{ .cget = @bitCast(word) },
        .alias => .{ .alias = @bitCast(word) },
        .strivar => .{ .strivar = @bitCast(word) },
        .ldrivar => .{ .ldrivar = @bitCast(word) },
        .strselfivar => .{ .strselfivar = @bitCast(word) },
        .ldrselfivar => .{ .ldrselfivar = @bitCast(word) },
        .strclsivar => .{ .strclsivar = @bitCast(word) },
        .ldrclsivar => .{ .ldrclsivar = @bitCast(word) },
        .invokebuiltin => .{ .invokebuiltin = @bitCast(word) },
        .strglobal => .{ .strglobal = @bitCast(word) },
        .ldrglobal => .{ .ldrglobal = @bitCast(word) },
        .ldrrglobal => .{ .ldrrglobal = @bitCast(word) },
        .pusharg => .{ .pusharg = @bitCast(word) },
        .pushcount => .{ .pushcount = @bitCast(word) },
        .ldrarg => .{ .ldrarg = @bitCast(word) },
        .dropargs => .{ .dropargs = @bitCast(word) },
        .ldrlayout => .{ .ldrlayout = @bitCast(word) },
        .paramgiven => .{ .paramgiven = @bitCast(word) },
        .gather_rest => .{ .gather_rest = @bitCast(word) },
        .callstatic => .{ .callstatic = @bitCast(word) },
        .callfinal => .{ .callfinal = @bitCast(word) },
        .ldri => .{ .ldri = @bitCast(word) },
        _ => error.InvalidOpcode,
    };
}

/// The opcode of a word, which is its low byte.
///
/// `inline` because this is the operand of every `continue :vm` in `eval`: the point of
/// a labeled switch is that each prong ends in its *own* dispatch, and a real call here
/// would put them all back behind one return address.
inline fn opOf(word: u64) Op {
    return @fromBackingInt(@intCast(@as(u8, @truncate(word))));
}

/// The pools an instruction's operands index into, plus the narrowing checks.
///
/// Every method here can fail, and each failure is a case where truncating instead
/// would produce a program that runs and is wrong: a target silently landing on
/// position 65535, a register aliasing another register. Loud beats plausible.
/// These stay **off-heap and reference-free**, and `encode`'s publish phase turns them
/// into cells at the very end. That is deliberate: a `Value` sitting in one of these
/// lists is a heap reference the collector cannot see, so it would not survive the next
/// allocation. `consts` therefore stores a *description* of each entry — an immediate,
/// or the borrowed bytes of a string literal — and publishing is where the strings
/// become cells.
/// A call site: the call's name, argument count, and flags, plus the sorted
/// keyword names for a keyword site.
pub const CallInfoEntry = struct {
    name: []const u8,
    argc: u16,
    flags: CallInfo.Flags,
    kw_names: []const []const u8 = &.{},
};

fn callInfoEntryEql(a: CallInfoEntry, b: CallInfoEntry) bool {
    if (a.argc != b.argc or @as(u8, @bitCast(a.flags)) != @as(u8, @bitCast(b.flags))) return false;
    if (!std.mem.eql(u8, a.name, b.name) or a.kw_names.len != b.kw_names.len) return false;
    for (a.kw_names, b.kw_names) |x, y| {
        if (!std.mem.eql(u8, x, y)) return false;
    }
    return true;
}

const Pools = struct {
    mem: std.mem.Allocator,
    pairs: std.ArrayList(Pair) = .empty,
    consts: std.ArrayList(lir.Immediate) = .empty,
    /// Where each `constIndex` value sits in `consts`.
    const_index: std.HashMapUnmanaged(lir.Immediate, u16, lir.Immediate.HashContext, std.hash_map.default_max_load_percentage) = .empty,
    symbols: std.ArrayList([]const u8) = .empty,
    call_infos: std.ArrayList(CallInfoEntry) = .empty,

    const Pair = struct { class: []const u8, name: []const u8, simple: ?u8, final: bool, k: u16 };

    fn init(mem: std.mem.Allocator) Pools {
        return .{ .mem = mem };
    }

    fn deinit(self: *Pools) void {
        self.pairs.deinit(self.mem);
        self.consts.deinit(self.mem);
        self.const_index.deinit(self.mem);
        self.symbols.deinit(self.mem);
        self.call_infos.deinit(self.mem);
    }

    /// Append-if-absent. Dedup matters: the swap fixture loads `0` three times.
    fn constIndex(self: *Pools, val: lir.Immediate) !u16 {
        std.debug.assert(val != .imm or !val.imm.isHeapObject());
        const slot = try self.const_index.getOrPut(self.mem, val);
        if (slot.found_existing) return slot.value_ptr.*;
        errdefer self.const_index.removeByPtr(slot.key_ptr);
        if (self.consts.items.len == std.math.maxInt(u16)) return error.TooManyConstants;
        try self.consts.append(self.mem, val);
        slot.value_ptr.* = @intCast(self.consts.items.len - 1);
        return slot.value_ptr.*;
    }

    /// A bound site's class and method, as two adjacent entries so the method's slot can
    /// be filled in on its own once it is defined.
    fn staticIndex(self: *Pools, class: []const u8, name: []const u8, simple: ?u8, final: bool) !u16 {
        for (self.pairs.items) |pair| {
            if (pair.final == final and pair.simple == simple and std.mem.eql(u8, pair.class, class) and std.mem.eql(u8, pair.name, name)) return pair.k;
        }
        if (self.consts.items.len + 2 > std.math.maxInt(u16)) return error.TooManyConstants;
        const k: u16 = @intCast(self.consts.items.len);
        try self.consts.append(self.mem, .{ .class = class });
        try self.consts.append(self.mem, .{ .method = name });
        try self.pairs.append(self.mem, .{ .class = class, .name = name, .simple = simple, .final = final, .k = k });
        return k;
    }

    fn isSimpleCall(x: anytype) bool {
        if (x.has_block or x.super or x.has_splat or x.has_forward or x.has_kwsplat or
            x.kw_names.len != 0 or x.argc > lir.max_args) return false;
        return x.simple;
    }

    fn symbolIndex(self: *Pools, name: []const u8) !u16 {
        for (self.symbols.items, 0..) |s, i| {
            if (std.mem.eql(u8, s, name)) return @intCast(i);
        }
        if (self.symbols.items.len == std.math.maxInt(u16)) return error.TooManySymbols;
        try self.symbols.append(self.mem, name);
        return @intCast(self.symbols.items.len - 1);
    }

    /// Pack the call's static metadata into one `CallInfoEntry` and return its index.
    /// One entry per site, never shared: the index is the site's identity.
    fn callInfoIndex(self: *Pools, call: @FieldType(lir.LirInsn, "call")) !u16 {
        const kw_names = call.kw_names;
        const flags: CallInfo.Flags = .{
            .has_block = call.has_block,
            .self_call = call.self_call,
            .is_super = call.super,
            .has_splat = call.has_splat,
            .has_forward = call.has_forward,
            .has_kwsplat = call.has_kwsplat,
            .dispatch = call.dispatch,
            .has_kw = kw_names.len > 0,
        };
        if (self.call_infos.items.len == std.math.maxInt(u16)) return error.TooManyCallInfos;
        try self.call_infos.append(self.mem, .{
            .name = call.name,
            .argc = call.argc,
            .flags = flags,
            .kw_names = kw_names,
        });
        return @intCast(self.call_infos.items.len - 1);
    }

    /// `lir.Reg` is a `u16`, but only `0..total_regs-1` exist — the eight allocatable
    /// registers and the four scratch ones above them.
    fn reg(_: *Pools, r: lir.Reg) !u8 {
        if (r >= lir.total_regs) return error.RegisterOutOfRange;
        return @intCast(r);
    }

    /// A LIR target is already a word index, because the lowering emits one
    /// instruction per LIR instruction — that is what Part A bought by splitting the
    /// push runs in the LIR rather than here. No position map, no branch fixup pass.
    fn target(_: *Pools, comptime T: type, t: lir.Target) !T {
        if (t == lir.unresolved) return error.InvalidTarget;
        return std.math.cast(T, t) orelse error.TargetOutOfRange;
    }

    fn encodeInsn(p: *Pools, insn: lir.LirInsn) !u64 {
        return switch (insn) {
            .alen => |x| @bitCast(Mov{ .op = .alen, .dst = try p.reg(x.dst), .src = try p.reg(x.src) }),
            .mov => |x| @bitCast(Mov{ .op = .mov, .dst = try p.reg(x.dst), .src = try p.reg(x.src) }),
            .tst => |x| @bitCast(Mov{ .op = .tst, .dst = try p.reg(x.dst), .src = try p.reg(x.src) }),
            .not => |x| @bitCast(Mov{ .op = .not, .dst = try p.reg(x.dst), .src = try p.reg(x.src) }),
            .intern => |x| @bitCast(Mov{ .op = .intern, .dst = try p.reg(x.dst), .src = try p.reg(x.src) }),
            .allocate => |x| @bitCast(Mov{ .op = .allocate, .dst = try p.reg(x.dst), .src = try p.reg(x.src) }),
            .eql => |x| @bitCast(Eql{
                .op = .eql,
                .dst = try p.reg(x.dst),
                .lhs = try p.reg(x.lhs),
                .rhs = try p.reg(x.rhs),
            }),
            .gte => |x| @bitCast(Eql{
                .op = .gte,
                .dst = try p.reg(x.dst),
                .lhs = try p.reg(x.lhs),
                .rhs = try p.reg(x.rhs),
            }),
            .gt => |x| @bitCast(Eql{
                .op = .gt,
                .dst = try p.reg(x.dst),
                .lhs = try p.reg(x.lhs),
                .rhs = try p.reg(x.rhs),
            }),
            .lte => |x| @bitCast(Eql{
                .op = .lte,
                .dst = try p.reg(x.dst),
                .lhs = try p.reg(x.lhs),
                .rhs = try p.reg(x.rhs),
            }),
            .lt => |x| @bitCast(Eql{
                .op = .lt,
                .dst = try p.reg(x.dst),
                .lhs = try p.reg(x.lhs),
                .rhs = try p.reg(x.rhs),
            }),
            .bindtype => |x| @bitCast(BindType{
                .op = .bindtype,
                .obj = try p.reg(x.obj),
                .class = if (x.class) |k| try p.reg(k) else BindType.no_class,
                .atoms = x.atoms.toBits(),
                .index = x.index,
                .count = x.count,
            }),
            .isbuiltin => |x| @bitCast(IsBuiltin{
                .op = .isbuiltin,
                .dst = try p.reg(x.dst),
                .recv = try p.reg(x.recv),
                .sym = try p.symbolIndex(x.name),
                .owner = x.owner,
            }),
            .istype => |x| @bitCast(IsType{
                .op = .istype,
                .dst = try p.reg(x.dst),
                .src = try p.reg(x.src),
                .class = if (x.class) |k| try p.reg(k) else IsType.no_class,
                .types = x.types.toBits(),
            }),
            .checktype => |x| @bitCast(CheckType{ .op = .checktype, .dst = try p.reg(x.dst), .src = try p.reg(x.src), .types = x.types.toBits() }),
            .checkcmp => |x| @bitCast(CheckCmp{
                .op = .checkcmp,
                .dst = try p.reg(x.dst),
                .src = try p.reg(x.src),
                .lhs = try p.reg(x.lhs),
                .rhs = try p.reg(x.rhs),
            }),
            .checkdecl => |x| @bitCast(CheckDecl{
                .op = .checkdecl,
                .dst = try p.reg(x.dst),
                .src = try p.reg(x.src),
                .class = if (x.class) |k| try p.reg(k) else CheckDecl.no_class,
                .bound_type = if (x.bound_type) |t| try p.reg(t) else CheckDecl.no_class,
                .types = x.types.toBits(),
            }),
            .ldrboundtype => |x| @bitCast(BoundTypeLoad{
                .op = .ldrboundtype,
                .dst = try p.reg(x.dst),
                .recv = try p.reg(x.recv),
                .index = x.index,
            }),
            // The self forms share their word with the receiver forms, `recv` unused.
            .ldrselfboundtype => |x| @bitCast(BoundTypeLoad{
                .op = .ldrselfboundtype,
                .dst = try p.reg(x.dst),
                .recv = 0,
                .index = x.index,
            }),
            .fixsign => |x| @bitCast(Mov{ .op = .fixsign, .dst = try p.reg(x.dst), .src = try p.reg(x.src) }),
            inline .add, .sub, .mul, .div => |x, tag| @bitCast(Eql{
                .op = @field(Op, @tagName(tag)),
                .dst = try p.reg(x.dst),
                .lhs = try p.reg(x.lhs),
                .rhs = try p.reg(x.rhs),
            }),
            .satadd => |x| @bitCast(SatAdd{
                .op = .satadd,
                .dst = try p.reg(x.dst),
                .src = try p.reg(x.src),
                .imm = x.imm,
            }),
            .ldrslot => |x| @bitCast(Load{ .op = .ldrslot, .dst = try p.reg(x.dst), .slot = x.slot }),
            .strslot => |x| @bitCast(Store{ .op = .strslot, .src = try p.reg(x.src), .slot = x.slot }),
            .ldrcref => |x| @bitCast(CrefLoad{ .op = .ldrcref, .dst = try p.reg(x.dst) }),
            .ldrself => |x| @bitCast(CrefLoad{ .op = .ldrself, .dst = try p.reg(x.dst) }),
            .ldrfrozencore => |x| @bitCast(CrefLoad{ .op = .ldrfrozencore, .dst = try p.reg(x.dst) }),
            .ldrrootcbase => |x| @bitCast(CrefLoad{ .op = .ldrrootcbase, .dst = try p.reg(x.dst) }),
            .ldrblock => |x| @bitCast(BlockLoad{ .op = .ldrblock, .dst = try p.reg(x.dst), .maybe_bmethod = @intFromBool(x.maybe_bmethod) }),
            .ldrimm => |x| if (x.val == .imm and LoadImm.of(x.val.imm) != null) @bitCast(LoadImm{
                .op = .ldri,
                .dst = try p.reg(x.dst),
                .raw = LoadImm.of(x.val.imm).?,
            }) else @bitCast(Const{
                .op = .ldrimm,
                .dst = try p.reg(x.dst),
                .k = try p.constIndex(x.val),
            }),
            .anytostring => |x| @bitCast(AnyToString{
                .op = .anytostring,
                .dst = try p.reg(x.dst),
                .recv = try p.reg(x.recv),
                .str = try p.reg(x.str),
            }),
            .concatstring => |x| @bitCast(ConcatString{
                .op = .concatstring,
                .dst = try p.reg(x.dst),
                .lhs = try p.reg(x.lhs),
                .rhs = try p.reg(x.rhs),
            }),
            .dup => |x| @bitCast(Dup{ .op = .dup, .dst = try p.reg(x.dst), .src = try p.reg(x.src), .layout = x.layout }),
            .toregexp => |x| @bitCast(ToRegexp{ .op = .toregexp, .dst = try p.reg(x.dst), .src = try p.reg(x.src), .options = x.options, .enc = if (x.enc) |e| @as(u8, @intFromEnum(e)) + 1 else 0 }),
            .getbackref => |x| @bitCast(GetBackref{ .op = .getbackref, .dst = try p.reg(x.dst), .which = x.which }),
            .ldrsym => |x| @bitCast(Sym{
                .op = .ldrsym,
                .dst = try p.reg(x.dst),
                .sym = try p.symbolIndex(x.name),
            }),
            .ldrglobal => |x| @bitCast(GetGlobal{
                .op = .ldrglobal,
                .dst = try p.reg(x.dst),
                .sym = try p.symbolIndex(x.name),
            }),
            .ldrrglobal => |x| @bitCast(GetGlobal{
                .op = .ldrrglobal,
                .dst = try p.reg(x.dst),
                .sym = try p.symbolIndex(x.name),
            }),
            .strivar => |x| @bitCast(SetIvar{
                .op = .strivar,
                .recv = try p.reg(x.recv),
                .src = try p.reg(x.src),
                .sym = try p.symbolIndex(x.name),
            }),
            .ldrivar => |x| @bitCast(GetIvar{
                .op = .ldrivar,
                .dst = try p.reg(x.dst),
                .recv = try p.reg(x.recv),
                .sym = try p.symbolIndex(x.name),
            }),
            .strselfivar => |x| @bitCast(SetGlobal{
                .op = .strselfivar,
                .src = try p.reg(x.src),
                .sym = try p.symbolIndex(x.name),
            }),
            .ldrselfivar => |x| @bitCast(GetGlobal{
                .op = .ldrselfivar,
                .dst = try p.reg(x.dst),
                .sym = try p.symbolIndex(x.name),
            }),
            .strclsivar => |x| @bitCast(SetIvar{
                .op = .strclsivar,
                .recv = try p.reg(x.recv),
                .src = try p.reg(x.src),
                .sym = try p.symbolIndex(x.name),
            }),
            .ldrclsivar => |x| @bitCast(GetIvar{
                .op = .ldrclsivar,
                .dst = try p.reg(x.dst),
                .recv = try p.reg(x.recv),
                .sym = try p.symbolIndex(x.name),
            }),
            .strglobal => |x| @bitCast(SetGlobal{
                .op = .strglobal,
                .src = try p.reg(x.src),
                .sym = try p.symbolIndex(x.name),
            }),
            .ldrconst => |x| @bitCast(GetConstant{
                .op = .ldrconst,
                .dst = try p.reg(x.dst),
                .owner = try p.reg(x.owner),
                .sym = try p.symbolIndex(x.name),
            }),
            .defined => |x| @bitCast(Defined{
                .op = .defined,
                .dst = try p.reg(x.dst),
                .on = try p.reg(x.on),
                .caller = try p.reg(x.caller),
                .sym = try p.symbolIndex(x.what),
                .kind = x.kind,
            }),
            .strconst => |x| @bitCast(SetConstant{
                .op = .strconst,
                .owner = try p.reg(x.owner),
                .src = try p.reg(x.src),
                .sym = try p.symbolIndex(x.name),
            }),
            .ldrcbase => |x| @bitCast(CbaseGet{
                .op = .ldrcbase,
                .dst = try p.reg(x.dst),
                .cref = try p.reg(x.cref),
            }),
            .defmethod => |x| @bitCast(Def{
                .op = .defmethod,
                .sym = try p.symbolIndex(x.name),
                .child = x.child,
            }),
            .defsmethod => |x| @bitCast(DefS{
                .op = .defsmethod,
                .recv = try p.reg(x.recv),
                .cref = try p.reg(x.cref),
                .sym = try p.symbolIndex(x.name),
                .child = x.child,
            }),
            .defclass => |x| @bitCast(DefClass{
                .op = .defclass,
                .cbase = try p.reg(x.cbase),
                .cref = try p.reg(x.cref),
                .super = try p.reg(x.super),
                .sym = try p.symbolIndex(x.name),
                .child = x.child,
            }),
            .defsclass => |x| @bitCast(DefSClass{
                .op = .defsclass,
                .recv = try p.reg(x.recv),
                .cref = try p.reg(x.cref),
                .child = x.child,
            }),
            .defmodule => |x| @bitCast(DefModule{
                .op = .defmodule,
                .cbase = try p.reg(x.cbase),
                .cref = try p.reg(x.cref),
                .sym = try p.symbolIndex(x.name),
                .child = x.child,
            }),
            .makeblock => |x| @bitCast(MakeBlock{
                .op = .makeblock,
                .dst = try p.reg(x.dst),
                .self = try p.reg(x.self),
                .cref = try p.reg(x.cref),
                .ep = try p.reg(x.ep),
                .child = x.child,
                .escaped = @intFromBool(x.escaped),
            }),
            .escape_block => |x| @bitCast(EscapeEnv{
                .op = .escape_block,
                .dst = try p.reg(x.dst),
                .cur = try p.reg(x.cur),
            }),
            .escape_env => |x| @bitCast(EscapeEnv{
                .op = .escape_env,
                .dst = try p.reg(x.dst),
                .cur = try p.reg(x.cur),
            }),
            .checkblock => |x| @bitCast(Mov{
                .op = .checkblock,
                .dst = try p.reg(x.dst),
                .src = try p.reg(x.src),
            }),
            .ldrblockself => |x| @bitCast(Mov{
                .op = .ldrblockself,
                .dst = try p.reg(x.dst),
                .src = try p.reg(x.src),
            }),
            .invokeblock => |x| @bitCast(InvokeBlock{
                .op = .invokeblock,
                .pair = @intFromBool(x.pair),
                .splat = @intFromBool(x.splat),
                .kwsplat = @intFromBool(x.kwsplat),
                .argc = x.argc,
                .saved = x.saved,
            }),
            .call => |x| @bitCast(Call{
                .op = if (x.static != null) .callstatic else if (x.final != null) .callfinal else .call,
                .ci = try p.callInfoIndex(x),
                .k = if (x.static orelse x.final) |class| try p.staticIndex(class, x.name, if (Pools.isSimpleCall(x)) x.argc else null, x.static == null) else 0,
                .simple = Pools.isSimpleCall(x),
                .recv_self = x.recv_self,
                .saved = x.saved,
            }),
            .ldrlayout => |x| @bitCast(ParamLayout{ .op = .ldrlayout, .dst = try p.reg(x.dst) }),
            .paramgiven => |x| @bitCast(ParamGiven{
                .op = .paramgiven,
                .dst = try p.reg(x.dst),
                .src = try p.reg(x.src),
            }),
            .gather_rest => |x| @bitCast(GatherRest{
                .op = .gather_rest,
                .dst = try p.reg(x.dst),
                .layout = try p.reg(x.layout),
                .first = x.first,
            }),
            .pushregs => |x| @bitCast(RegMask{ .op = .pushregs, .mask = x.mask }),
            .popregs => |x| @bitCast(RegMask{ .op = .popregs, .mask = x.mask }),
            // `preserved` is empty because nothing is callee-saved: every register is
            // caller-saved and each call site pushes exactly what spans it, so there is
            // nothing left for a prologue to preserve. Rather
            // than carry a permanently-zero register mask in the word, error if it ever
            // stops being empty. A vestigial field nobody sets is how a format grows a
            // hole; an error is how the next person finds out the convention changed.
            .pushframe => |x| if (x.preserved.len > 0)
                error.PreservedRegistersUnsupported
            else
                @bitCast(FrameOp{ .op = .pushframe, .slots = x.slots }),
            .popframe => |x| if (x.preserved.len > 0)
                error.PreservedRegistersUnsupported
            else
                @bitCast(FrameOp{ .op = .popframe, .slots = x.slots }),
            .jump => |x| @bitCast(Jump{ .op = .jump, .target = try p.target(u32, x.target) }),
            .brif => |x| @bitCast(Brif{
                .op = .brif,
                .cond = try p.reg(x.cond),
                .truthy = try p.target(u24, x.truthy),
                .falsy = try p.target(u24, x.falsy),
            }),
            .brcmp => |x| @bitCast(BrCmp{
                .op = switch (x.kind) {
                    .lt => .brlt,
                    .lte => .brlte,
                    .gt => .brgt,
                    .gte => .brgte,
                },
                .lhs = try p.reg(x.lhs),
                .rhs = try p.reg(x.rhs),
                .truthy = try p.target(u20, x.truthy),
                .falsy = try p.target(u20, x.falsy),
            }),
            .brcmpi => |x| @bitCast(BrCmpImm{
                .op = switch (x.kind) {
                    .lt => .brlti,
                    .lte => .brltei,
                    .gt => .brgti,
                    .gte => .brgtei,
                },
                .lhs = try p.reg(x.lhs),
                .imm = x.imm,
                .truthy = try p.target(u20, x.truthy),
                .falsy = try p.target(u20, x.falsy),
            }),
            inline .addi, .subi => |x, tag| @bitCast(ArithImm{
                .op = @field(Op, @tagName(tag)),
                .dst = try p.reg(x.dst),
                .src = try p.reg(x.src),
                .imm = x.imm,
            }),
            .leave => |x| @bitCast(Leave{ .op = .leave, .src = try p.reg(x.src) }),
            .throw => |x| @bitCast(switch (x.kind) {
                .@"return" => |depth| Throw{ .op = .throw, .src = try p.reg(x.src), .depth = depth },
                .@"break" => Throw{ .op = .throw, .src = try p.reg(x.src), .is_break = true },
            }),
            .ldrep => |x| @bitCast(GetEp{ .op = .ldrep, .dst = try p.reg(x.dst), .depth = x.depth }),
            .ldrlocal => |x| @bitCast(GetLocal{
                .op = .ldrlocal,
                .dst = try p.reg(x.dst),
                .ep = try p.reg(x.ep),
                .offset = x.offset,
            }),
            .strlocal => |x| @bitCast(SetLocal{
                .op = .strlocal,
                .ep = try p.reg(x.ep),
                .src = try p.reg(x.src),
                .offset = x.offset,
            }),
            .ldrexc => |x| @bitCast(GetException{
                .op = .ldrexc,
                .dst = try p.reg(x.dst),
            }),
            .strexc => |x| @bitCast(SetException{
                .op = .strexc,
                .src = try p.reg(x.src),
            }),
            .newhash => |x| @bitCast(NewHash{
                .op = .newhash,
                .dst = try p.reg(x.dst),
                .size = try p.reg(x.size),
            }),
            .newarray => |x| @bitCast(NewArray{
                .op = .newarray,
                .dst = try p.reg(x.dst),
                .size = try p.reg(x.size),
            }),
            .newrange => |x| @bitCast(NewRange{
                .op = .newrange,
                .dst = try p.reg(x.dst),
                .begin = try p.reg(x.begin),
                .end = try p.reg(x.end),
                .exclude = @intFromBool(x.exclude),
            }),
            .aset => |x| @bitCast(Aset{
                .op = .aset,
                .recv = try p.reg(x.recv),
                .key = try p.reg(x.key),
                .value = try p.reg(x.value),
            }),
            .aget => |x| @bitCast(Aget{
                .op = .aget,
                .dst = try p.reg(x.dst),
                .recv = try p.reg(x.recv),
                .key = try p.reg(x.key),
            }),
            .hset => |x| @bitCast(Aset{
                .op = .hset,
                .recv = try p.reg(x.recv),
                .key = try p.reg(x.key),
                .value = try p.reg(x.value),
            }),
            .hget => |x| @bitCast(Hget{
                .op = .hget,
                .recv = try p.reg(x.recv),
                .key = try p.reg(x.key),
                .saved = x.saved,
            }),
            .cset => |x| @bitCast(Index{
                .op = .cset,
                .ci = try p.callInfoIndex(.{ .name = "[]=", .argc = 3, .self_call = false }),
                .recv = try p.reg(x.recv),
                .key = try p.reg(x.key),
                .value = try p.reg(x.value),
                .saved = x.saved,
            }),
            .cget => |x| @bitCast(Index{
                .op = .cget,
                .ci = try p.callInfoIndex(.{ .name = "[]", .argc = 2, .self_call = false }),
                .recv = try p.reg(x.recv),
                .key = try p.reg(x.key),
                .saved = x.saved,
            }),
            .alias => |x| @bitCast(Alias{
                .op = .alias,
                .cref = try p.reg(x.cref),
                .new_name = try p.reg(x.new_name),
                .old_name = try p.reg(x.old_name),
                .lock = x.lock,
            }),
            .invokebuiltin => |x| @bitCast(InvokeBuiltin{
                .op = .invokebuiltin,
                .argc = x.argc,
                .index = x.index,
                .saved = x.saved,
            }),
            .pusharg => |x| @bitCast(PushArg{ .op = .pusharg, .src = try p.reg(x.src) }),
            .pushcount => |x| @bitCast(PushCount{ .op = .pushcount, .count = x.count }),
            .ldrarg => |x| @bitCast(LoadIncoming{
                .op = .ldrarg,
                .dst = try p.reg(x.dst),
                .back = x.back,
            }),
            .dropargs => |x| @bitCast(DropArgs{ .op = .dropargs, .count = x.count, .dynamic = x.dynamic }),
        };
    }
};

// Save the target iseq for this call.  Only used for "final" calls.
fn bindFinal(rt: *Runtime, v: *Views, x: Call, given: usize, target: Value) void {
    const k = x.k;
    const entry = target.cast(RMethod);
    if (entry.lock != .final) return;
    // A simple site's pair is its own, and only takes a callee its arguments fit as they lie.
    if (x.simple and !takesExactly(target, given)) return;
    const slot = v.iseq.constSlice()[k];
    const class = if (slot.isSymbol()) rt.lookupConstant(rt.id2name(slot.toSymbolId())) orelse return else slot;
    // Every receiver here is a kind of `class`, so a final method `class` already
    // inherits is the one every one of them finds.
    if (!Runtime.chainHas(class, entry.owner)) return;
    // `consts` is shared across Ractors running this ISeq; publish with release
    // ordering to pair with the acquire load on `.callfinal` dispatch.
    rt.heap.publishRef(v.iseq.consts, &v.iseq.constSlice()[k + 1], target);
}

inline fn isSimpleBlockCall(ar: Arity, lambda: bool, given: usize) bool {
    if (ar.optional != 0 or ar.post != 0 or ar.has_rest or ar.kw_rest or
        ar.keywords() != 0 or ar.packs or ar.forwards) return false;
    return if (lambda) given == ar.required else given >= ar.required;
}

inline fn leafBlockValue(iseq: *RISeq, b: *const RBlock, regs: []const Value) Value {
    return switch (iseq.leaf.kind) {
        .imm => iseq.leaf_val,
        .const0 => iseq.constSlice()[0],
        .sym0 => Value.fromSymbolId(iseq.symbolIds()[0]),
        .self_ => b.self,
        .param => regs[iseq.leaf.param],
        .none => unreachable,
    };
}

/// A Ruby method whose parameters are exactly `given` required positionals, so a call
/// passing that many has nothing to bind.
pub fn takesExactly(method: Value, given: usize) bool {
    if (!method.isHeapObject() or method.cast(RMethod).body().kind != .iseq) return false;
    const a = method.cast(RMethod).body().arity();
    return a.required == given and a.post == 0 and a.optional == 0 and !a.has_rest and
        !a.forwards and a.keywords() == 0 and !a.kw_rest;
}

fn canBeSimple(info: CallInfo) bool {
    return !info.flags.has_block and !info.flags.is_super and !info.flags.has_splat and
        !info.flags.has_forward and !info.flags.has_kwsplat and !info.flags.has_kw and
        info.argc <= lir.max_args;
}

/// Bind each `callstatic` in `iseq` and the sequences nested in it to the method its
/// class defines now. The words are the relocation table: a `callstatic`'s `k` names a
/// pair of slots holding the class's path and the method's name, as Symbols, until this
/// replaces them with the class and the method. Unbound, a site dispatches as a plain
/// `call`; bound to `nil`, the class had no such method and the site raises
/// NoMethodError. Allocates nothing.
pub fn link(rt: *Runtime, iseq: *RISeq) void {
    const consts = iseq.constSlice();
    const cis = iseq.callInfoSlice();
    for (iseq.insns()) |*word| {
        if (opOf(word.*) != .callstatic) continue;
        var x: Call = @bitCast(word.*);
        const class_slot = &consts[x.k];
        const method_slot = &consts[x.k + 1];
        if (method_slot.isSymbol()) {
            if (class_slot.isSymbol()) rt.heap.writeRef(iseq.consts, class_slot, rt.resolveConstant(rt.id2name(class_slot.toSymbolId())));
            const class = class_slot.*;
            const found = rt.findInstanceMethod(class, method_slot.toSymbolId()) orelse Value.qnil;
            const method = if (found.isNil()) found else rt.resolveZSuper(class, found) orelse Value.qnil;
            if (!iseq.trusted and (method.isNil() or !method.cast(RMethod).builtin)) continue;
            rt.heap.writeRef(iseq.consts, method_slot, method);
        }
        if (!iseq.trusted) {
            const info = CallInfo.fromValue(cis[x.ci]);
            if (canBeSimple(info) and takesExactly(method_slot.*, info.argc - 1)) {
                x.simple = true;
                word.* = @bitCast(x);
            }
        }
    }
    for (iseq.childSlice()) |child| link(rt, child.cast(RISeq));
}

/// A compiled instruction sequence before it is materialized on a `Runtime`:
/// encoded 64-bit instruction words, catch and line tables, and un-interned
/// symbol/constant/call-info pools.
pub const EncodedISeq = struct {
    name: []const u8,
    words: []const u64,
    consts: []const lir.Immediate = &.{},
    children: []const EncodedISeq = &.{},
    symbols: []const []const u8 = &.{},
    catches: []const CatchEntry = &.{},
    call_infos: []const CallInfoEntry = &.{},
    kw_names: []const []const u8 = &.{},
    locals: []const []const u8 = &.{},
    locals_in_env: bool = false,
    outer_vars: []const []const u8 = &.{},
    outer_writes: []const []const u8 = &.{},
    reassigned: []const []const u8 = &.{},
    origins: Origins = .{},
    meta: Meta = .{},
};

fn internAll(rt: *Runtime, mem: std.mem.Allocator, names: []const []const u8) ![]SymbolId {
    const ids = try mem.alloc(SymbolId, names.len);
    errdefer mem.free(ids);
    for (names, ids) |name, *slot| slot.* = try rt.intern(name);
    return ids;
}

fn dupeStrings(alloc: std.mem.Allocator, list: []const []const u8) ![]const []const u8 {
    if (list.len == 0) return &.{};
    const out = try alloc.alloc([]const u8, list.len);
    for (list, out) |s, *slot| slot.* = try alloc.dupe(u8, s);
    return out;
}

fn dupeImmediate(alloc: std.mem.Allocator, imm: lir.Immediate) !lir.Immediate {
    return switch (imm) {
        .imm, .float, .encoding => imm,
        .str => |x| .{ .str = .{ .bytes = try alloc.dupe(u8, x.bytes), .enc = x.enc } },
        .big => |x| .{ .big = .{ .digits = try alloc.dupe(u64, x.digits), .negative = x.negative } },
        .regexp => |x| .{ .regexp = .{ .bytes = try alloc.dupe(u8, x.bytes), .enc = x.enc, .options = x.options } },
        .class => |s| .{ .class = try alloc.dupe(u8, s) },
        .method => |s| .{ .method = try alloc.dupe(u8, s) },
    };
}

/// Lower `func` and every function nested in it into a `Runtime`-free `EncodedISeq`.
/// All slices in the returned tree are allocated from `alloc` (intended to be an arena)
/// and outlive `func`.
pub fn compileISeq(alloc: std.mem.Allocator, func: *Function, regs: usize) !EncodedISeq {
    const children = if (func.children.len == 0)
        &[_]EncodedISeq{}
    else blk: {
        const list = try alloc.alloc(EncodedISeq, func.children.len);
        for (func.children, list) |child, *slot| {
            slot.* = try compileISeq(alloc, child, regs);
        }
        break :blk list;
    };

    var scratch_arena: std.heap.ArenaAllocator = .init(alloc);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();
    const compiled = try lir.compileWithRegs(scratch, func, regs);

    const leaf = func.leafBody();
    return encodeAssembly(alloc, .{
        .name = func.getName(),
        .insns = compiled.insns,
        .catches = compiled.catches,
        .origin_ids = compiled.origins,
        .origin_table = func.origins,
        .kw_names = func.kw_names,
        .locals = func.locals,
        .locals_in_env = func.locals_in_env,
        .outer_vars = func.outer_vars,
        .outer_writes = func.outer_writes,
        .reassigned = func.reassigned,
        .children = children,
        .meta = .{
            .arity = func.arity,
            .trusted = func.trusted,
            .sealed = func.sealed,
            .lock = func.lock,
            .self_types = func.self_types,
            .locals_escape = func.locals_escape,
            .is_method = func.is_method,
            .qualify_owner = func.qualify_owner,
            .block_level = func.block_level,
            .leaf = leaf.leaf,
            .leaf_val = leaf.val,
        },
    });
}

/// Encode an `Assembly` into a self-contained, `Runtime`-free `EncodedISeq` in `alloc`.
pub fn encodeAssembly(alloc: std.mem.Allocator, spec: Assembly) !EncodedISeq {
    const insns = spec.insns;

    var origins: OriginBuilder = .{ .mem = alloc, .table = spec.origin_table };
    for (spec.origin_ids, 0..) |origin, pc| {
        try origins.record(@intCast(pc), origin);
    }

    var pools = Pools.init(alloc);
    defer pools.deinit();

    const words = try alloc.alloc(u64, insns.len);
    for (insns, words) |insn, *slot| slot.* = try pools.encodeInsn(insn);

    const consts = if (pools.consts.items.len == 0) &[_]lir.Immediate{} else blk: {
        const out = try alloc.alloc(lir.Immediate, pools.consts.items.len);
        for (pools.consts.items, out) |c, *slot| slot.* = try dupeImmediate(alloc, c);
        break :blk out;
    };

    const call_infos = if (pools.call_infos.items.len == 0) &[_]CallInfoEntry{} else blk: {
        const out = try alloc.alloc(CallInfoEntry, pools.call_infos.items.len);
        for (pools.call_infos.items, out) |ci, *slot| slot.* = .{
            .name = try alloc.dupe(u8, ci.name),
            .argc = ci.argc,
            .flags = ci.flags,
            .kw_names = try dupeStrings(alloc, ci.kw_names),
        };
        break :blk out;
    };

    const reg = origins.regions();
    const owned_origins: Origins = .{
        .path = if (reg.path.len == 0) "" else try alloc.dupe(u8, reg.path),
        .program = reg.program,
        .node_program = reg.node_program,
    };

    return .{
        .name = try alloc.dupe(u8, spec.name),
        .words = words,
        .consts = consts,
        .children = spec.children,
        .symbols = try dupeStrings(alloc, pools.symbols.items),
        .catches = if (spec.catches.len == 0) &.{} else try alloc.dupe(CatchEntry, spec.catches),
        .call_infos = call_infos,
        .kw_names = try dupeStrings(alloc, spec.kw_names),
        .locals = try dupeStrings(alloc, spec.locals),
        .locals_in_env = spec.locals_in_env,
        .outer_vars = try dupeStrings(alloc, spec.outer_vars),
        .outer_writes = try dupeStrings(alloc, spec.outer_writes),
        .reassigned = try dupeStrings(alloc, spec.reassigned),
        .origins = owned_origins,
        .meta = spec.meta,
    };
}

/// Materialize an `EncodedISeq` and its children into heap `RISeq` cells on `rt`.
pub fn loadISeq(mem: std.mem.Allocator, rt: *Runtime, encoded: EncodedISeq) !Value {
    return loadISeqWithRegs(mem, rt, encoded, lir.num_regs);
}

pub fn loadISeqWithRegs(mem: std.mem.Allocator, rt: *Runtime, encoded: EncodedISeq, regs: usize) !Value {
    const iseq = try loadISeqOnce(mem, rt, encoded);
    if (!build_options.lift_round_trip) return iseq;
    return try roundTrip(mem, rt, iseq, regs);
}

fn loadISeqOnce(mem: std.mem.Allocator, rt: *Runtime, encoded: EncodedISeq) !Value {
    const scope = rt.newScope();
    defer scope.release();

    const children_ref = scope.holdRef(if (encoded.children.len == 0)
        Value.absent
    else
        try ArrayBuffer.init(rt, encoded.children.len));
    for (encoded.children) |child| {
        const child_iseq = try loadISeqOnce(mem, rt, child);
        children_ref.get().cast(ArrayBuffer).push(rt.heap, child_iseq);
    }

    // A string literal becomes its `RString` only once there is a rooted buffer to put
    // it in, so a fresh string is never left unrooted across the following allocation.
    // Interned: `ldrimm` hands out the pool's own object, so nothing may mutate it, and
    // the same literal in two sequences is one object.
    const consts_ref = scope.holdRef(if (encoded.consts.len == 0)
        Value.absent
    else
        try ArrayBuffer.init(rt, encoded.consts.len));
    for (encoded.consts) |k| {
        const val = switch (k) {
            .imm => |v| v,
            .str => |x| try fstring.internBytes(rt, x.bytes, x.enc),
            .big => |x| try RBignum.fromDigits(rt, x.digits, x.negative),
            .float => |d| try RFloat.init(rt, d),
            .encoding => |e| encoding.REncoding.of(rt, e),
            // Compiled here, once: a literal is the same `Regexp` object on
            // every evaluation, and a pattern Onigmo rejects raises now.
            .regexp => |x| try RRegexp.init(rt, try rt.newFrozenStringIn(x.bytes, x.enc), x.options),
            .class => |name| Value.fromSymbolId(try rt.intern(name)),
            .method => |name| Value.fromSymbolId(try rt.intern(name)),
        };
        consts_ref.get().cast(ArrayBuffer).push(rt.heap, val);
    }

    // A plain site packs into an immediate; a keyword site's names don't fit one, so it
    // gets a heap `RCallInfo` allocated here (into the rooted buffer) the way `consts`
    // allocates its `RString`s. The buffer is preallocated to the exact length, so each
    // `push` is a pure store — no allocation can move `RCallInfo` between build and push.
    // Sites with the same keyword call share one `RCallInfo`.
    const call_infos_ref = scope.holdRef(if (encoded.call_infos.len == 0)
        Value.absent
    else
        try ArrayBuffer.init(rt, encoded.call_infos.len));
    for (encoded.call_infos, 0..) |entry, i| {
        const info: CallInfo = .{
            .name = try rt.intern(entry.name),
            .argc = entry.argc,
            .flags = entry.flags,
        };
        const val = if (entry.kw_names.len == 0)
            info.toValue()
        else blk: {
            for (encoded.call_infos[0..i], 0..) |earlier, j| {
                if (earlier.kw_names.len != 0 and callInfoEntryEql(earlier, entry))
                    break :blk call_infos_ref.get().cast(ArrayBuffer).get(j);
            }
            const kw_ids = try mem.alloc(SymbolId, entry.kw_names.len);
            defer mem.free(kw_ids);
            for (entry.kw_names, kw_ids) |n, *slot| slot.* = try rt.intern(n);
            break :blk try RCallInfo.init(rt.heap, info, kw_ids);
        };
        call_infos_ref.get().cast(ArrayBuffer).push(rt.heap, val);
    }

    // The callee side of keywords: this method's own declared keyword names, sorted, as
    // a pool of symbol `Value`s the boundary reads to match a caller's keywords.
    const kw_names_ref = scope.holdRef(if (encoded.kw_names.len == 0)
        Value.absent
    else
        try ArrayBuffer.init(rt, encoded.kw_names.len));
    for (encoded.kw_names) |n| {
        kw_names_ref.get().cast(ArrayBuffer).push(rt.heap, Value.fromSymbolId(try rt.intern(n)));
    }

    const sym_ids = try mem.alloc(SymbolId, encoded.symbols.len);
    defer mem.free(sym_ids);
    for (encoded.symbols, sym_ids) |name, *slot| slot.* = try rt.intern(name);

    // Interned into the sequence's own inline table, not into the symbol pool: the
    // pool is indexed by instruction operands, and nothing names a local — the table
    // is there to be read back, by a lift or a debugger.
    const local_ids = try mem.alloc(SymbolId, encoded.locals.len);
    defer mem.free(local_ids);
    for (encoded.locals, local_ids) |name, *slot| slot.* = try rt.intern(name);
    const outer_ids = try internAll(rt, mem, encoded.outer_vars);
    defer mem.free(outer_ids);
    const outer_write_ids = try internAll(rt, mem, encoded.outer_writes);
    defer mem.free(outer_write_ids);
    const reassigned_ids = try internAll(rt, mem, encoded.reassigned);
    defer mem.free(reassigned_ids);

    const name_id = try rt.intern(encoded.name);

    return RISeq.init(
        rt,
        name_id,
        encoded.words,
        consts_ref.get(),
        children_ref.get(),
        sym_ids,
        encoded.catches,
        call_infos_ref.get(),
        kw_names_ref.get(),
        encoded.origins,
        .{
            .arity = encoded.meta.arity,
            .trusted = encoded.meta.trusted,
            .sealed = encoded.meta.sealed,
            .lock = encoded.meta.lock,
            .self_types = encoded.meta.self_types,
            .locals = local_ids,
            .outer_vars = outer_ids,
            .outer_writes = outer_write_ids,
            .reassigned = reassigned_ids,
            .locals_in_env = encoded.locals_in_env,
            .locals_escape = encoded.meta.locals_escape,
            .is_method = encoded.meta.is_method,
            .qualify_owner = encoded.meta.qualify_owner,
            .block_level = encoded.meta.block_level,
            .leaf = encoded.meta.leaf,
            .leaf_val = encoded.meta.leaf_val,
        },
        rt.cISeq,
    );
}

/// Lower `func` and every function nested in it, and encode the result as an
/// `RISeq`. Returns the sequence as a `Value`; the caller must root it before
/// its next allocation (`eval` does that by putting it in a control frame).
///
/// `mem` is scratch only — the pools and the word list. Every heap cell is allocated in
/// the publish phase at the bottom, which is what keeps the rooting rules confined to
/// one readable stretch instead of spread across the encoder.
pub fn encode(mem: std.mem.Allocator, rt: *Runtime, func: *Function) !Value {
    return encodeWithRegs(mem, rt, func, lir.num_regs);
}

/// `encode` with the allocatable register file shrunk, for tests that want a
/// program the allocator had to spill. See `lir.compileWithRegs`; the count is
/// passed down to nested functions too, so a method body spills on the same terms
/// as its caller.
pub fn encodeWithRegs(mem: std.mem.Allocator, rt: *Runtime, func: *Function, regs: usize) !Value {
    const iseq = try encodeOnce(mem, rt, func, regs);
    if (!build_options.lift_round_trip) return iseq;
    return try roundTrip(mem, rt, iseq, regs);
}

fn roundTrip(mem: std.mem.Allocator, rt: *Runtime, iseq: Value, regs: usize) !Value {
    const scope = rt.newScope();
    defer scope.release();
    const held = scope.holdRef(iseq);

    const func = try lift.lift(mem, rt, held.get().cast(RISeq));
    defer func.deinit();

    return try encodeOnce(mem, rt, func, regs);
}

fn encodeOnce(mem: std.mem.Allocator, rt: *Runtime, func: *Function, regs: usize) !Value {
    var arena: std.heap.ArenaAllocator = .init(mem);
    defer arena.deinit();
    const scratch = arena.allocator();
    const encoded = try compileISeq(scratch, func, regs);
    return loadISeqOnce(scratch, rt, encoded);
}

/// Everything an `RISeq` needs that is not the instructions themselves.
pub const Assembly = struct {
    name: []const u8,
    insns: []const lir.LirInsn,
    catches: []const CatchEntry = &.{},
    origin_ids: []const source.OriginId = &.{},
    origin_table: ?*source.OriginTable = null,
    kw_names: []const []const u8 = &.{},
    /// Locals in declaration order, which is env-slot order.
    locals: []const []const u8 = &.{},
    locals_in_env: bool = false,
    outer_vars: []const []const u8 = &.{},
    outer_writes: []const []const u8 = &.{},
    reassigned: []const []const u8 = &.{},
    children: []const EncodedISeq = &.{},
    meta: Meta = .{},
};

/// Encode a lowered sequence into an `RISeq`: one word per instruction, plus the
/// pools their operands index into and the literals those pools name.
///
/// Split from `encodeWithRegs` so the ISeq format can be exercised without a
/// `Function` to produce it — a handwritten table of instructions goes in and comes
/// back out through `toLir`, which is what holds the decoder to reading every field
/// the encoder wrote.
pub fn assemble(mem: std.mem.Allocator, rt: *Runtime, spec: Assembly) !Value {
    var arena: std.heap.ArenaAllocator = .init(mem);
    defer arena.deinit();
    const scratch = arena.allocator();
    const encoded = try encodeAssembly(scratch, spec);
    return loadISeqOnce(scratch, rt, encoded);
}

// Build the program for reconstructing file and line information froma pc
const OriginBuilder = struct {
    mem: std.mem.Allocator,
    table: ?*const source.OriginTable,

    program: line_program.Encoder = .{},
    nodes: node_program.Encoder = .{}, // Prism Node IDs
    /// The file the rows so far are lines in, or null before the first row.
    path: ?[]const u8 = null,
    last: ?source.LineColumn = null,
    last_node: ?u32 = null,

    pub fn deinit(self: *OriginBuilder) void {
        self.program.deinit(self.mem);
        self.nodes.deinit(self.mem);
    }

    /// Record that `pc` came from `origin`. Pcs must arrive in order.
    pub fn record(self: *OriginBuilder, pc: u32, origin: source.OriginId) !void {
        const table = self.table orelse return;
        const loc = table.locate(origin) orelse return;

        if (self.path) |already| {
            // One file per sequence is what lets the path live on the `RISeq` instead of
            // in every row.
            if (!std.mem.eql(u8, already, loc.path)) return error.OriginPathMismatch;
        } else self.path = loc.path;

        if (self.last_node == null or self.last_node.? != loc.origin.node_id) {
            self.last_node = loc.origin.node_id;
            try self.nodes.row(self.mem, .{ .pc = pc, .node_id = loc.origin.node_id });
        }

        if (self.last) |prev| {
            if (prev.line == loc.pos.line and prev.column == loc.pos.column) return;
        }
        self.last = loc.pos;
        try self.program.row(self.mem, .{
            .pc = pc,
            .line = loc.pos.line,
            .column = loc.pos.column,
        });
    }

    pub fn regions(self: *const OriginBuilder) Origins {
        return .{
            .path = self.path orelse "",
            .program = self.program.bytes.items,
            .node_program = self.nodes.bytes.items,
        };
    }
};

/// One encoded instruction back as a `LirInsn`, pools resolved.
///
/// This exists so `dump` can hand words to `lir.printFunction` instead of carrying a
/// second copy of the formatter. `defmethod`'s child index rides straight through:
/// the LIR now carries the same index the ISeq stores, so nothing here has to resolve
/// it back to a `*Function` — the disassembler never touches the frontend tree.
///
/// **Everything the word and its pools carry has to come back out here.** A field this
/// drops is invisible to a dump diff — the printer never prints what the decoder never
/// produced — and silently wrong to anything that reads an instruction back for a
/// reason other than printing it. `"every instruction survives a trip through the
/// ISeq"` is the test that holds this to it.
///
/// `mem` is only for the few fields that decode to a slice (a call's keyword names);
/// it should be an arena, since nothing here tracks what it hands out.
pub fn toLir(mem: std.mem.Allocator, rt: *Runtime, iseq: *RISeq, word: u64) !lir.LirInsn {
    return switch (try decode(word)) {
        .alen => |x| .{ .alen = .{ .dst = x.dst, .src = x.src } },
        .mov => |x| .{ .mov = .{ .dst = x.dst, .src = x.src } },
        .ldrslot => |x| .{ .ldrslot = .{ .dst = x.dst, .slot = x.slot } },
        .strslot => |x| .{ .strslot = .{ .slot = x.slot, .src = x.src } },
        .ldrcref => |x| .{ .ldrcref = .{ .dst = x.dst } },
        .ldrself => |x| .{ .ldrself = .{ .dst = x.dst } },
        .ldrfrozencore => |x| .{ .ldrfrozencore = .{ .dst = x.dst } },
        .ldrrootcbase => |x| .{ .ldrrootcbase = .{ .dst = x.dst } },
        .ldrblock => |x| .{ .ldrblock = .{ .dst = x.dst, .maybe_bmethod = x.maybe_bmethod == 1 } },
        .ldrimm => |x| .{ .ldrimm = .{ .dst = x.dst, .val = try immediateAt(iseq, x.k) } },
        .ldri => |x| .{ .ldrimm = .{ .dst = x.dst, .val = .{ .imm = x.value() } } },
        .dup => |x| .{ .dup = .{ .dst = x.dst, .src = x.src, .layout = x.layout } },
        .toregexp => |x| .{ .toregexp = .{ .dst = x.dst, .src = x.src, .options = x.options, .enc = if (x.enc == 0) null else @enumFromInt(x.enc - 1) } },
        .getbackref => |x| .{ .getbackref = .{ .dst = x.dst, .which = x.which } },
        .anytostring => |x| .{ .anytostring = .{ .dst = x.dst, .recv = x.recv, .str = x.str } },
        .concatstring => |x| .{ .concatstring = .{ .dst = x.dst, .lhs = x.lhs, .rhs = x.rhs } },
        .ldrsym => |x| .{ .ldrsym = .{ .dst = x.dst, .name = try symbolAt(rt, iseq, x.sym) } },
        .ldrconst => |x| .{ .ldrconst = .{
            .dst = x.dst,
            .owner = x.owner,
            .name = try symbolAt(rt, iseq, x.sym),
        } },
        .defined => |x| .{ .defined = .{
            .dst = x.dst,
            .on = x.on,
            .caller = x.caller,
            .what = try symbolAt(rt, iseq, x.sym),
            .kind = x.kind,
        } },
        .strconst => |x| .{ .strconst = .{
            .owner = x.owner,
            .name = try symbolAt(rt, iseq, x.sym),
            .src = x.src,
        } },
        .tst => |x| .{ .tst = .{ .dst = x.dst, .src = x.src } },
        .eql => |x| .{ .eql = .{ .dst = x.dst, .lhs = x.lhs, .rhs = x.rhs } },
        .gte => |x| .{ .gte = .{ .dst = x.dst, .lhs = x.lhs, .rhs = x.rhs } },
        .gt => |x| .{ .gt = .{ .dst = x.dst, .lhs = x.lhs, .rhs = x.rhs } },
        .lte => |x| .{ .lte = .{ .dst = x.dst, .lhs = x.lhs, .rhs = x.rhs } },
        .lt => |x| .{ .lt = .{ .dst = x.dst, .lhs = x.lhs, .rhs = x.rhs } },
        .not => |x| .{ .not = .{ .dst = x.dst, .src = x.src } },
        .intern => |x| .{ .intern = .{ .dst = x.dst, .src = x.src } },
        .allocate => |x| .{ .allocate = .{ .dst = x.dst, .src = x.src } },
        .istype => |x| .{ .istype = .{
            .dst = x.dst,
            .src = x.src,
            .class = if (x.class == IsType.no_class) null else x.class,
            .types = .fromBits(x.types),
        } },
        .bindtype => |x| .{ .bindtype = .{
            .obj = x.obj,
            .class = if (x.class == BindType.no_class) null else x.class,
            .atoms = .fromBits(x.atoms),
            .index = x.index,
            .count = x.count,
        } },
        .isbuiltin => |x| .{ .isbuiltin = .{
            .dst = x.dst,
            .recv = x.recv,
            .name = try symbolAt(rt, iseq, x.sym),
            .owner = x.owner,
        } },
        .checktype => |x| .{ .checktype = .{ .dst = x.dst, .src = x.src, .types = .fromBits(x.types) } },
        .checkcmp => |x| .{ .checkcmp = .{ .dst = x.dst, .src = x.src, .lhs = x.lhs, .rhs = x.rhs } },
        .checkdecl => |x| .{ .checkdecl = .{
            .dst = x.dst,
            .src = x.src,
            .class = if (x.class == CheckDecl.no_class) null else x.class,
            .bound_type = if (x.bound_type == CheckDecl.no_class) null else x.bound_type,
            .types = .fromBits(x.types),
        } },
        .ldrboundtype => |x| .{ .ldrboundtype = .{ .dst = x.dst, .recv = x.recv, .index = x.index } },
        .ldrselfboundtype => |x| .{ .ldrselfboundtype = .{ .dst = x.dst, .index = x.index } },
        .fixsign => |x| .{ .fixsign = .{ .dst = x.dst, .src = x.src } },
        inline .add, .sub, .mul, .div => |x, tag| @unionInit(lir.LirInsn, @tagName(tag), .{ .dst = x.dst, .lhs = x.lhs, .rhs = x.rhs }),
        .satadd => |x| .{ .satadd = .{ .dst = x.dst, .src = x.src, .imm = x.imm } },
        .ldrcbase => |x| .{ .ldrcbase = .{ .dst = x.dst, .cref = x.cref } },
        .defmethod => |x| .{ .defmethod = .{
            .name = try symbolAt(rt, iseq, x.sym),
            .child = x.child,
        } },
        .defsmethod => |x| .{ .defsmethod = .{
            .recv = x.recv,
            .cref = x.cref,
            .name = try symbolAt(rt, iseq, x.sym),
            .child = x.child,
        } },
        .defclass => |x| .{ .defclass = .{
            .cbase = x.cbase,
            .cref = x.cref,
            .super = x.super,
            .name = try symbolAt(rt, iseq, x.sym),
            .child = x.child,
        } },
        .defsclass => |x| .{ .defsclass = .{
            .recv = x.recv,
            .cref = x.cref,
            .child = x.child,
        } },
        .defmodule => |x| .{ .defmodule = .{
            .cbase = x.cbase,
            .cref = x.cref,
            .name = try symbolAt(rt, iseq, x.sym),
            .child = x.child,
        } },
        .makeblock => |x| .{ .makeblock = .{
            .dst = x.dst,
            .self = x.self,
            .cref = x.cref,
            .ep = x.ep,
            .child = x.child,
            .escaped = x.escaped == 1,
        } },
        .escape_env => |x| .{ .escape_env = .{ .dst = x.dst, .cur = x.cur } },
        .escape_block => |x| .{ .escape_block = .{ .dst = x.dst, .cur = x.cur } },
        .checkblock => |x| .{ .checkblock = .{ .dst = x.dst, .src = x.src } },
        .ldrblockself => |x| .{ .ldrblockself = .{ .dst = x.dst, .src = x.src } },
        .invokeblock => |x| .{ .invokeblock = .{ .argc = x.argc, .pair = x.pair == 1, .splat = x.splat == 1, .kwsplat = x.kwsplat == 1, .saved = x.saved } },
        .call, .callstatic, .callfinal => |x| blk: {
            const site = try callInfoValueAt(iseq, x.ci);
            const info = CallInfo.fromValue(site);
            // Interning is what makes the names themselves borrowable: `id2name`
            // hands back the symbol table's copy, so only the outer slice is ours.
            const kw_ids = CallInfo.kwNamesOf(site);
            const kw_names = try mem.alloc([]const u8, kw_ids.len);
            for (kw_ids, kw_names) |id, *slot| slot.* = rt.id2name(id);
            break :blk .{ .call = .{
                .name = rt.id2name(info.name),
                .argc = @intCast(info.argc),
                .has_block = info.flags.has_block,
                .self_call = info.flags.self_call,
                .super = info.flags.is_super,
                .has_splat = info.flags.has_splat,
                .has_forward = info.flags.has_forward,
                .has_kwsplat = info.flags.has_kwsplat,
                .dispatch = info.flags.dispatch,
                .kw_names = kw_names,
                .saved = x.saved,
                .static = if (x.op == .callstatic) staticClassName(rt, iseq.constSlice()[x.k]) else null,
                .final = if (x.op == .callfinal) staticClassName(rt, iseq.constSlice()[x.k]) else null,
                .simple = x.simple,
                .recv_self = x.recv_self,
            } };
        },
        .pushregs => |x| .{ .pushregs = .{ .mask = x.mask } },
        .popregs => |x| .{ .popregs = .{ .mask = x.mask } },
        .pushframe => |x| .{ .pushframe = .{ .slots = x.slots, .preserved = &.{} } },
        .popframe => |x| .{ .popframe = .{ .slots = x.slots, .preserved = &.{} } },
        .jump => |x| .{ .jump = .{ .target = x.target } },
        .brif => |x| .{ .brif = .{ .cond = x.cond, .truthy = x.truthy, .falsy = x.falsy } },
        // Never encoded: the encoder picks one of the `br<cmp>` ops.
        .brcmp, .brcmpi => return error.InvalidOpcode,
        inline .brlt, .brlte, .brgt, .brgte => |x, tag| .{ .brcmp = .{
            .kind = @field(lir.CmpKind, @tagName(tag)[2..]),
            .lhs = x.lhs,
            .rhs = x.rhs,
            .truthy = x.truthy,
            .falsy = x.falsy,
        } },
        inline .brlti, .brltei, .brgti, .brgtei => |x, tag| .{ .brcmpi = .{
            .kind = @field(lir.CmpKind, @tagName(tag)[2 .. @tagName(tag).len - 1]),
            .lhs = x.lhs,
            .imm = x.imm,
            .truthy = x.truthy,
            .falsy = x.falsy,
        } },
        inline .addi, .subi => |x, tag| @unionInit(lir.LirInsn, @tagName(tag), .{ .dst = x.dst, .src = x.src, .imm = x.imm }),
        .leave => |x| .{ .leave = .{ .src = x.src } },
        .throw => |x| .{ .throw = .{ .src = x.src, .kind = if (x.is_break) .@"break" else .{ .@"return" = x.depth } } },
        .ldrep => |x| .{ .ldrep = .{ .dst = x.dst, .depth = x.depth } },
        .ldrlocal => |x| .{ .ldrlocal = .{ .dst = x.dst, .ep = x.ep, .offset = x.offset } },
        .newhash => |x| .{ .newhash = .{ .dst = x.dst, .size = x.size } },
        .newarray => |x| .{ .newarray = .{ .dst = x.dst, .size = x.size } },
        .newrange => |x| .{ .newrange = .{ .dst = x.dst, .begin = x.begin, .end = x.end, .exclude = x.exclude != 0 } },
        .aset => |x| .{ .aset = .{ .recv = x.recv, .key = x.key, .value = x.value } },
        .aget => |x| .{ .aget = .{ .dst = x.dst, .recv = x.recv, .key = x.key } },
        .hset => |x| .{ .hset = .{ .recv = x.recv, .key = x.key, .value = x.value } },
        .hget => |x| .{ .hget = .{ .recv = x.recv, .key = x.key, .saved = x.saved } },
        .cset => |x| .{ .cset = .{ .recv = x.recv, .key = x.key, .value = x.value, .saved = x.saved } },
        .cget => |x| .{ .cget = .{ .recv = x.recv, .key = x.key, .saved = x.saved } },
        .alias => |x| .{ .alias = .{ .cref = x.cref, .new_name = x.new_name, .old_name = x.old_name, .lock = x.lock } },
        .strivar => |x| .{ .strivar = .{
            .recv = x.recv,
            .name = try symbolAt(rt, iseq, x.sym),
            .src = x.src,
        } },
        .ldrivar => |x| .{ .ldrivar = .{
            .dst = x.dst,
            .recv = x.recv,
            .name = try symbolAt(rt, iseq, x.sym),
        } },
        .strselfivar => |x| .{ .strselfivar = .{ .name = try symbolAt(rt, iseq, x.sym), .src = x.src } },
        .ldrselfivar => |x| .{ .ldrselfivar = .{ .dst = x.dst, .name = try symbolAt(rt, iseq, x.sym) } },
        .strclsivar => |x| .{ .strclsivar = .{
            .recv = x.recv,
            .name = try symbolAt(rt, iseq, x.sym),
            .src = x.src,
        } },
        .ldrclsivar => |x| .{ .ldrclsivar = .{
            .dst = x.dst,
            .recv = x.recv,
            .name = try symbolAt(rt, iseq, x.sym),
        } },
        .invokebuiltin => |x| .{ .invokebuiltin = .{ .index = x.index, .argc = x.argc, .saved = x.saved } },
        .strlocal => |x| .{ .strlocal = .{ .ep = x.ep, .offset = x.offset, .src = x.src } },
        .ldrexc => |x| .{ .ldrexc = .{ .dst = x.dst } },
        .strexc => |x| .{ .strexc = .{ .src = x.src } },
        .ldrglobal => |x| .{ .ldrglobal = .{ .dst = x.dst, .name = try symbolAt(rt, iseq, x.sym) } },
        .ldrrglobal => |x| .{ .ldrrglobal = .{ .dst = x.dst, .name = try symbolAt(rt, iseq, x.sym) } },
        .strglobal => |x| .{ .strglobal = .{ .name = try symbolAt(rt, iseq, x.sym), .src = x.src } },
        .pusharg => |x| .{ .pusharg = .{ .src = x.src } },
        .pushcount => |x| .{ .pushcount = .{ .count = x.count } },
        .ldrarg => |x| .{ .ldrarg = .{ .dst = x.dst, .back = x.back } },
        .dropargs => |x| .{ .dropargs = .{ .count = x.count, .dynamic = x.dynamic } },
        .ldrlayout => |x| .{ .ldrlayout = .{ .dst = x.dst } },
        .paramgiven => |x| .{ .paramgiven = .{ .dst = x.dst, .src = x.src } },
        .gather_rest => |x| .{ .gather_rest = .{ .dst = x.dst, .first = x.first, .layout = x.layout } },
    };
}

fn constAt(iseq: *RISeq, k: u16) !Value {
    const pool = iseq.constSlice();
    if (k >= pool.len) return error.ConstIndexOutOfRange;
    return pool[k];
}

fn immediateAt(iseq: *RISeq, k: u16) !lir.Immediate {
    const val = try constAt(iseq, k);
    if (!val.isHeapObject()) return .{ .imm = val };
    return switch (val.header().bits.layout) {
        .string => .{ .str = .{ .bytes = val.cast(RString).slice(), .enc = val.encodingIndex() } },
        .bignum => .{ .big = .{ .digits = val.cast(RBignum).digits(), .negative = val.cast(RBignum).isNegative() } },
        .float => .{ .float = val.cast(RFloat).value },
        .regexp => blk: {
            const re = val.cast(RRegexp);
            break :blk .{ .regexp = .{ .bytes = re.src.cast(RString).slice(), .enc = re.src.encodingIndex(), .options = re.options() } };
        },
        // Encodings are the only `RData` a pool ever holds.
        .data => .{ .encoding = encoding.REncoding.indexOf(val).? },
        else => |l| std.debug.panic("immediateAt: no reconstruction for pooled {s}", .{@tagName(l)}),
    };
}

fn symbolAt(rt: *Runtime, iseq: *RISeq, i: u16) ![]const u8 {
    const pool = iseq.symbolIds();
    if (i >= pool.len) return error.StringIndexOutOfRange;
    return rt.id2name(pool[i]);
}

fn callInfoAt(iseq: *RISeq, i: u16) !CallInfo {
    return CallInfo.fromValue(try callInfoValueAt(iseq, i));
}

/// A `callstatic`'s class slot, linked or not, as the path the compiler gave it.
fn staticClassName(rt: *Runtime, slot: Value) []const u8 {
    if (slot.isSymbol()) return rt.id2name(slot.toSymbolId());
    return slot.cast(RClass).class2name(&.{});
}

fn callInfoValueAt(iseq: *RISeq, i: u16) !Value {
    const pool = iseq.callInfoSlice();
    if (i >= pool.len) return error.CallInfoIndexOutOfRange;
    return pool[i];
}

/// Disassemble `func`'s encoded form, **byte-identical to `lir.dump`**.
///
/// Identical because it is the same formatter: the words are decoded back into
/// `LirInsn` and printed by `lir.printFunction`. That identity used to be asserted by
/// three tests comparing the two dumps as text, which was worth having while nothing
/// executed an ISeq — a diff naming a mangled field was the best signal available. Now
/// `eval` runs the words, so the encoding is checked by what the program computes, and
/// this is a debugging view (`zruby compile --lir`) rather than a test oracle.
///
/// The one divergence is failure. `lir.dump` prints `<error: ...>` in place of a body
/// and carries on, because a function that will not lower is a fact about the input
/// and the rest of the file is still worth seeing. An encoder error is a bug in *this*
/// file, so it propagates instead — writing it into the text is how you ship a corrupt
/// ISeq and read it back as a successful dump.
///
/// An ISeq now holds Ruby objects (its literals are `RString`s) and interned ids, so
/// encoding one needs a runtime — where this used to need only an allocator. `zruby
/// compile` has no VM, so one is stood up here and torn down on the way out; that keeps
/// the cost inside the one caller that pays it rather than in `main`.
pub fn dump(mem: std.mem.Allocator, rt: *Runtime, iseq: Value, w: *std.Io.Writer) !void {
    try dumpISeq(mem, rt, iseq, false, w);
}

/// `dump` plus each instruction's source position, read back out of the encoded
/// sequence rather than out of the compile — so what it prints is exactly what a
/// backtrace would have to work with.
pub fn dumpOrigins(mem: std.mem.Allocator, rt: *Runtime, iseq: Value, w: *std.Io.Writer) !void {
    try dumpISeq(mem, rt, iseq, true, w);
}

fn dumpISeq(
    mem: std.mem.Allocator,
    rt: *Runtime,
    iseq_val: Value,
    origins: bool,
    w: *std.Io.Writer,
) !void {
    const allocs = rt.heap.allocation_count;
    const iseq = iseq_val.cast(RISeq);

    // `toLir` allocates for the decoded fields that are slices and tracks none of it,
    // so it gets an arena that lasts exactly as long as the instructions it decoded.
    var decoded = std.heap.ArenaAllocator.init(mem);
    defer decoded.deinit();

    const insns = try decoded.allocator().alloc(lir.LirInsn, iseq.insn_len);
    for (iseq.insns(), insns) |word, *slot| slot.* = try toLir(decoded.allocator(), rt, iseq, word);

    const positions: ?[]const ?lir.Position = if (origins) try readPositions(mem, rt, iseq) else null;
    defer if (positions) |p| mem.free(p);

    try lir.printFunctionWith(mem, rt.id2name(iseq.name), insns, positions, w);

    // Each child ISeq in turn, in the order `encode` built them — the same order a
    // `defmethod`'s child index counts in. `held` is re-read every iteration because a
    // child's recursion may allocate and move the buffer `childSlice` borrows from.
    var i: usize = 0;
    while (i < iseq.childSlice().len) : (i += 1) {
        try dumpISeq(mem, rt, iseq.childSlice()[i], origins, w);
    }

    // We expect no GC allocations in this function
    std.debug.assert(allocs == rt.heap.allocation_count);
}

fn readPositions(mem: std.mem.Allocator, rt: *Runtime, iseq: *RISeq) ![]const ?lir.Position {
    const out = try mem.alloc(?lir.Position, iseq.insn_len);
    @memset(out, null);
    if (iseq.origin_len == 0) return out;

    // Filled forward from each row to the next, because that is what a row means: the
    // dump shows the position of every pc, not only of the pcs that got a row.
    const path = rt.id2name(iseq.origin_path);
    var it: line_program.Iterator = .{ .program = iseq.originProgram() };
    var row = it.next();
    while (row) |r| {
        const next = it.next();
        const end = if (next) |n| @min(@as(usize, n.pc), out.len) else out.len;
        var pc: usize = @min(@as(usize, r.pc), out.len);
        while (pc < end) : (pc += 1) {
            out[pc] = .{ .path = path, .line = r.line, .column = r.column };
        }
        row = next;
    }
    return out;
}

const testing = std.testing;
const Process = @import("../../process.zig").Process;
const Gc = @import("../../gc.zig").Gc;
const RMethodObj = @import("../../method.zig").RMethodObj;

test "every opcode round-trips its own fields" {
    const mem = testing.allocator;

    // Against expected field values rather than against `toLir`, deliberately. A test
    // that only asserts the encoder and the decoder agree passes when both are wrong
    // the same way — dropping a field from both sides is exactly the mistake, and it
    // is invisible to a round-trip.
    //
    // What this does *not* need to check is that every opcode is handled: `encodeInsn`
    // and `decode` switch without an `else`, and the comptime check above pairs the two
    // name lists, so a new instruction on either side is a compile error. Exhaustiveness
    // covers the set of cases; only a table like this covers the body of one.
    const cases = [_]struct { insn: lir.LirInsn, want: Encoded }{
        .{
            .insn = .{ .mov = .{ .dst = 3, .src = lir.ret_scratch } },
            .want = .{ .mov = .{ .op = .mov, .dst = 3, .src = @intCast(lir.ret_scratch) } },
        },
        .{
            .insn = .{ .tst = .{ .dst = 2, .src = 7 } },
            .want = .{ .tst = .{ .op = .tst, .dst = 2, .src = 7 } },
        },
        .{
            .insn = .{ .eql = .{ .dst = 2, .lhs = 7, .rhs = 9 } },
            .want = .{ .eql = .{ .op = .eql, .dst = 2, .lhs = 7, .rhs = 9 } },
        },
        .{
            .insn = .{ .paramgiven = .{ .dst = 4, .src = 6 } },
            .want = .{ .paramgiven = .{ .op = .paramgiven, .dst = 4, .src = 6 } },
        },
        .{
            .insn = .{ .ldrslot = .{ .dst = 1, .slot = 300 } },
            .want = .{ .ldrslot = .{ .op = .ldrslot, .dst = 1, .slot = 300 } },
        },
        .{
            .insn = .{ .strslot = .{ .slot = 301, .src = 4 } },
            .want = .{ .strslot = .{ .op = .strslot, .src = 4, .slot = 301 } },
        },
        .{
            .insn = .{ .ldrcref = .{ .dst = 2 } },
            .want = .{ .ldrcref = .{ .op = .ldrcref, .dst = 2 } },
        },
        .{
            .insn = .{ .ldrself = .{ .dst = 6 } },
            .want = .{ .ldrself = .{ .op = .ldrself, .dst = 6 } },
        },
        .{
            .insn = .{ .strselfivar = .{ .name = "sym", .src = 4 } },
            .want = .{ .strselfivar = .{ .op = .strselfivar, .src = 4, .sym = 0 } },
        },
        .{
            .insn = .{ .ldrselfivar = .{ .dst = 3, .name = "sym" } },
            .want = .{ .ldrselfivar = .{ .op = .ldrselfivar, .dst = 3, .sym = 0 } },
        },
        .{
            .insn = .{ .ldrimm = .{ .dst = 5, .val = .{ .imm = .qtrue } } },
            .want = .{ .ldri = .{ .op = .ldri, .dst = 5, .raw = LoadImm.of(.qtrue).? } },
        },
        .{
            // Too wide to carry, so it goes to the pool.
            .insn = .{ .ldrimm = .{ .dst = 5, .val = .{ .imm = Value.fromInt(1 << 50) } } },
            .want = .{ .ldrimm = .{ .op = .ldrimm, .dst = 5, .k = 0 } },
        },
        .{
            .insn = .{ .dup = .{ .dst = 6, .src = 7, .layout = .string } },
            .want = .{ .dup = .{ .op = .dup, .dst = 6, .src = 7, .layout = .string } },
        },
        .{
            // Distinct dst and size registers so a field copied from the wrong one shows.
            .insn = .{ .newhash = .{ .dst = 3, .size = 4 } },
            .want = .{ .newhash = .{ .op = .newhash, .dst = 3, .size = 4 } },
        },
        .{
            // Three distinct registers so a field read off the wrong one shows.
            .insn = .{ .aset = .{ .recv = 2, .key = 5, .value = 7 } },
            .want = .{ .aset = .{ .op = .aset, .recv = 2, .key = 5, .value = 7 } },
        },
        .{
            // Symbol 0, not 1: names and literals are separate pools, so `"hi"` above
            // does not shift this index.
            .insn = .{ .ldrsym = .{ .dst = 7, .name = "sym" } },
            .want = .{ .ldrsym = .{ .op = .ldrsym, .dst = 7, .sym = 0 } },
        },
        .{
            // A call carries only its call-info index; the name is interned into the
            // call-info table, not the symbol pool, so it does not shift `:sym` or
            // `Object`.
            .insn = .{ .call = .{ .name = "puts", .argc = 2 } },
            .want = .{ .call = .{ .op = .call, .ci = 0 } },
        },
        .{
            // Symbol 1: shares the name pool with `:sym` above (but not with `"puts"`,
            // which lives in the call-info table), so this case has to stay *after*
            // `:sym` or its hardcoded index moves.
            .insn = .{ .ldrconst = .{ .dst = 7, .owner = 2, .name = "Object" } },
            .want = .{ .ldrconst = .{ .op = .ldrconst, .dst = 7, .owner = 2, .sym = 1 } },
        },
        .{
            // Symbol 1 again, deduped against the case above: two spellings of the same
            // name cannot reach the pool as separate entries. Distinct `cref` and `src`
            // so a field copied from the wrong one is visible.
            .insn = .{ .strconst = .{ .owner = 2, .name = "Object", .src = 9 } },
            .want = .{ .strconst = .{ .op = .strconst, .owner = 2, .src = 9, .sym = 1 } },
        },
        .{
            .insn = .{ .pushregs = .{ .mask = 0b1011 } },
            .want = .{ .pushregs = .{ .op = .pushregs, .mask = 0b1011 } },
        },
        .{
            .insn = .{ .popregs = .{ .mask = 0b1011 } },
            .want = .{ .popregs = .{ .op = .popregs, .mask = 0b1011 } },
        },
        .{
            .insn = .{ .pushframe = .{ .slots = 9, .preserved = &.{} } },
            .want = .{ .pushframe = .{ .op = .pushframe, .slots = 9 } },
        },
        .{
            .insn = .{ .popframe = .{ .slots = 9, .preserved = &.{} } },
            .want = .{ .popframe = .{ .op = .popframe, .slots = 9 } },
        },
        .{
            .insn = .{ .jump = .{ .target = 40000 } },
            .want = .{ .jump = .{ .op = .jump, .target = 40000 } },
        },
        .{
            // Distinct targets and a distinct condition register, so a field copied
            // from the wrong one shows up.
            .insn = .{ .brif = .{ .cond = 3, .truthy = 11, .falsy = 22 } },
            .want = .{ .brif = .{ .op = .brif, .cond = 3, .truthy = 11, .falsy = 22 } },
        },
        .{
            .insn = .{ .leave = .{ .src = 5 } },
            .want = .{ .leave = .{ .op = .leave, .src = 5 } },
        },
        .{
            // A block's `return`: the depth has to survive encoding, or the value goes
            // to the block's caller instead of the method that owns it.
            .insn = .{ .throw = .{ .src = 5, .kind = .{ .@"return" = 2 } } },
            .want = .{ .throw = .{ .op = .throw, .src = 5, .depth = 2 } },
        },
        .{
            .insn = .{ .throw = .{ .src = 5, .kind = .@"break" } },
            .want = .{ .throw = .{ .op = .throw, .src = 5, .is_break = true } },
        },
        .{
            .insn = .{ .ldrexc = .{ .dst = 8 } },
            .want = .{ .ldrexc = .{ .op = .ldrexc, .dst = 8 } },
        },
        .{
            .insn = .{ .strexc = .{ .src = 3 } },
            .want = .{ .strexc = .{ .op = .strexc, .src = 3 } },
        },
    };

    var pools = Pools.init(mem);
    defer pools.deinit();

    for (cases) |c| {
        const word = try pools.encodeInsn(c.insn);
        try testing.expectEqual(c.want, try decode(word));

        // The one claim the layouts make about *bits* rather than fields: the opcode
        // is in the low 8. Everything downstream reads it before it knows the shape,
        // so a layout that put `op` anywhere else would decode every word as
        // whatever its first operand happens to be.
        try testing.expectEqual(
            @as(u64, @backingInt(@as(Op, c.want))),
            word & 0xff,
        );
    }
}

/// Structural equality over a `LirInsn`, field by field, so a field added to an
/// instruction is compared without this having to be told about it.
///
/// Mirrors `parcopy.order`: recurse through structs and slices, and let a type that
/// defines its own `eql` answer for itself (`Immediate`, `TypeSet`).
fn sameInsn(comptime T: type, a: T, b: T) bool {
    switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum" => if (@hasDecl(T, "eql")) return a.eql(b),
        else => {},
    }
    return switch (@typeInfo(T)) {
        .pointer => |p| blk: {
            comptime std.debug.assert(p.size == .slice);
            if (a.len != b.len) break :blk false;
            for (a, b) |x, y| {
                if (!sameInsn(p.child, x, y)) break :blk false;
            }
            break :blk true;
        },
        .optional => |o| if (a) |x| (if (b) |y| sameInsn(o.child, x, y) else false) else b == null,
        .@"struct" => |info| blk: {
            inline for (info.field_names, info.field_types) |name, Field| {
                if (!sameInsn(Field, @field(a, name), @field(b, name))) break :blk false;
            }
            break :blk true;
        },
        .@"union" => blk: {
            if (std.meta.activeTag(a) != std.meta.activeTag(b)) break :blk false;
            switch (a) {
                inline else => |payload, tag| break :blk sameInsn(
                    @TypeOf(payload),
                    payload,
                    @field(b, @tagName(tag)),
                ),
            }
        },
        else => a == b,
    };
}

test "an ISeq carries what its Function knows and its words do not" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A literal block, which is what gives the frame an env area at all — two locals
    // stored into it around the call, so `env_size` is 2 rather than 0.
    const cfg = try function_mod.compileScope(mem, "test",
        \\ def twice
        \\   yield
        \\   yield
        \\ end
        \\ sum = 0
        \\ acc = 5
        \\ twice { sum = sum + 1 }
        \\ sum + acc
    );
    defer cfg.deinit();
    try testing.expect(cfg.envSize() > 0);

    const scope = vm.runtime().newScope();
    defer scope.release();
    const iseq = scope.holdRef(try encode(mem, vm.runtime(), cfg)).get().cast(RISeq);

    // None of this leaves a trace in the words. A local nothing ever loads emits no
    // `ldrlocal`, so neither the table nor its size is recoverable; `trusted` only
    // changes how well the code optimizes. A reader rebuilding a `Function` from a
    // sequence needs all of it, and would get a plausible wrong answer rather than an
    // error for any of them.
    try testing.expectEqual(cfg.envSize(), iseq.envSize());
    try testing.expectEqual(cfg.trusted, iseq.trusted);
    try testing.expectEqual(cfg.arity, iseq.arity);

    // Declaration order is env-slot order, so the names have to come back in it.
    try testing.expectEqual(cfg.locals.len, iseq.local_len);
    try testing.expect(cfg.locals.len > 0);
    for (cfg.locals, iseq.localIds()) |want, got| {
        try testing.expectEqualStrings(want, vm.id2name(got));
    }
}

test "a builtin's ISeq says it was trusted" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const cfg = try function_mod.compileBuiltinScope(mem, "<test>", "def fun; 1; end");
    defer cfg.deinit();
    try testing.expect(cfg.trusted);

    const scope = vm.runtime().newScope();
    defer scope.release();
    const iseq = scope.holdRef(try encode(mem, vm.runtime(), cfg)).get().cast(RISeq);
    try testing.expect(iseq.trusted);

    // The method the file defines, not the file's own toplevel: `trusted` has to
    // reach the children too, since those are the ones a lift would inline.
    try testing.expect(iseq.childSlice().len > 0);
    try testing.expect(iseq.childSlice()[0].cast(RISeq).trusted);
}

test "every instruction survives a trip through the ISeq" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    const rt = vm.runtime();

    // Each case is an instruction with *every* field set to something distinguishable
    // — no zeros, no defaults — so a field the encoder or `toLir` forgets comes back
    // wrong rather than coincidentally right.
    //
    // This is not the same claim as `"every opcode round-trips its own fields"`.
    // That one pins the encoding *layout*, against literal `Encoded` structs, and is
    // deliberately not a round trip. This one pins the encoding's *losslessness*: an
    // instruction goes all the way into an `RISeq` and comes back out through the
    // pools, which is the property anything that reads a sequence for a reason other
    // than printing it depends on. A field that neither side carries — `dropargs`'s
    // `dynamic` was one — is invisible to a dump diff and fails here.
    const types: object.TypeSet = .initMany(&.{ .fixnum, .string });

    const cases = [_]lir.LirInsn{
        .{ .alen = .{ .dst = 1, .src = 2 } },
        .{ .mov = .{ .dst = 1, .src = 2 } },
        .{ .ldrslot = .{ .dst = 1, .slot = 7 } },
        .{ .strslot = .{ .slot = 7, .src = 2 } },
        .{ .ldrcref = .{ .dst = 3 } },
        .{ .ldrself = .{ .dst = 4 } },
        .{ .ldrfrozencore = .{ .dst = 3 } },
        .{ .ldrrootcbase = .{ .dst = 3 } },
        .{ .ldrblock = .{ .dst = 3 } },
        .{ .ldrblock = .{ .dst = 3, .maybe_bmethod = true } },
        .{ .ldrimm = .{ .dst = 4, .val = .{ .imm = Value.fromInt(42) } } },
        .{ .ldrimm = .{ .dst = 4, .val = .{ .str = .{ .bytes = "hello", .enc = .utf_8 } } } },
        .{ .ldrimm = .{ .dst = 4, .val = .{ .encoding = encoding.Index.utf_8 } } },
        .{ .ldrimm = .{ .dst = 4, .val = .{ .regexp = .{
            .bytes = "a+b",
            .enc = encoding.Enc.utf_8,
            .options = .{ .ignorecase = true },
        } } } },
        .{ .dup = .{ .dst = 1, .src = 2, .layout = .array } },
        .{ .toregexp = .{ .dst = 1, .src = 2, .options = .{ .extended = true } } },
        .{ .getbackref = .{ .dst = 1, .which = .{ .kind = .group, .n = 3 } } },
        .{ .anytostring = .{ .dst = 1, .recv = 2, .str = 3 } },
        .{ .concatstring = .{ .dst = 1, .lhs = 2, .rhs = 3 } },
        .{ .ldrsym = .{ .dst = 1, .name = "sym_name" } },
        .{ .ldrconst = .{ .dst = 1, .owner = 2, .name = "Const" } },
        .{ .defined = .{ .dst = 1, .on = 2, .caller = 3, .what = "Thing", .kind = .cvar } },
        .{ .strconst = .{ .owner = 1, .name = "Other", .src = 2 } },
        .{ .ldrcbase = .{ .dst = 1, .cref = 2 } },
        .{ .tst = .{ .dst = 1, .src = 2 } },
        .{ .gte = .{ .dst = 1, .lhs = 2, .rhs = 3 } },
        .{ .gt = .{ .dst = 1, .lhs = 2, .rhs = 3 } },
        .{ .lte = .{ .dst = 1, .lhs = 2, .rhs = 3 } },
        .{ .lt = .{ .dst = 1, .lhs = 2, .rhs = 3 } },
        .{ .not = .{ .dst = 1, .src = 2 } },
        .{ .intern = .{ .dst = 1, .src = 2 } },
        .{ .allocate = .{ .dst = 1, .src = 2 } },
        .{ .eql = .{ .dst = 1, .lhs = 2, .rhs = 3 } },
        .{ .istype = .{ .dst = 1, .src = 2, .types = types } },
        .{ .istype = .{ .dst = 1, .src = 2, .class = 3, .types = types } },
        .{ .isbuiltin = .{ .dst = 1, .recv = 2, .name = "new", .owner = .Class } },
        .{ .bindtype = .{ .obj = 1, .atoms = types, .index = 0, .count = 2 } },
        .{ .bindtype = .{ .obj = 1, .class = 3, .atoms = types, .index = 1, .count = 2 } },
        .{ .checktype = .{ .dst = 1, .src = 2, .types = types } },
        .{ .checkcmp = .{ .dst = 1, .src = 2, .lhs = 3, .rhs = 4 } },
        .{ .checkdecl = .{ .dst = 1, .src = 2, .class = 3, .types = types } },
        .{ .checkdecl = .{ .dst = 1, .src = 2, .class = null, .types = types } },
        .{ .checkdecl = .{ .dst = 1, .src = 2, .class = 3, .bound_type = 4, .types = types } },
        .{ .ldrboundtype = .{ .dst = 1, .recv = 2, .index = 3 } },
        .{ .ldrselfboundtype = .{ .dst = 1, .index = 3 } },
        .{ .fixsign = .{ .dst = 1, .src = 2 } },
        .{ .add = .{ .dst = 1, .lhs = 2, .rhs = 3 } },
        .{ .sub = .{ .dst = 1, .lhs = 2, .rhs = 3 } },
        .{ .mul = .{ .dst = 1, .lhs = 2, .rhs = 3 } },
        .{ .div = .{ .dst = 1, .lhs = 2, .rhs = 3 } },
        .{ .satadd = .{ .dst = 1, .src = 2, .imm = -9 } },
        .{ .addi = .{ .dst = 1, .src = 2, .imm = 3 } },
        .{ .subi = .{ .dst = 1, .src = 2, .imm = -3 } },
        .{ .brcmp = .{ .kind = .lte, .lhs = 1, .rhs = 2, .truthy = 0, .falsy = 0 } },
        .{ .brcmpi = .{ .kind = .gt, .lhs = 1, .imm = -7, .truthy = 0, .falsy = 0 } },
        .{ .defmethod = .{ .name = "meth", .child = 5 } },
        .{ .defsmethod = .{ .recv = 1, .cref = 2, .name = "smeth", .child = 5 } },
        .{ .defmodule = .{ .cbase = 1, .cref = 2, .name = "Mod", .child = 5 } },
        .{ .defclass = .{ .cbase = 1, .cref = 2, .super = 3, .name = "Cls", .child = 5 } },
        .{ .defsclass = .{ .recv = 1, .cref = 2, .child = 5 } },
        .{ .makeblock = .{ .dst = 1, .self = 2, .cref = 3, .ep = 4, .child = 5 } },
        .{ .escape_env = .{ .dst = 1, .cur = 2 } },
        .{ .escape_block = .{ .dst = 1, .cur = 2 } },
        .{ .checkblock = .{ .dst = 1, .src = 2 } },
        .{ .ldrblockself = .{ .dst = 1, .src = 2 } },
        .{ .invokeblock = .{ .argc = 3, .pair = true } },
        .{ .call = .{ .name = "plain", .argc = 2 } },
        // Every call flag on at once, and a keyword site, which is the one shape whose
        // metadata does not fit an immediate `CallInfo` and lands on a heap one.
        .{ .call = .{
            .name = "kwcall",
            .argc = 4,
            .has_block = true,
            .self_call = false,
            .super = true,
            .has_splat = true,
            .has_forward = true,
            .has_kwsplat = true,
            .kw_names = &.{ "alpha", "beta" },
            .saved = 0x8001,
            .recv_self = true,
        } },
        .{ .invokeblock = .{ .argc = 3, .pair = true, .saved = 0x8001 } },
        .{ .invokebuiltin = .{ .index = 4, .argc = 2, .saved = 0x8001 } },
        .{ .hget = .{ .recv = 1, .key = 2, .saved = 0x8001 } },
        .{ .cget = .{ .recv = 1, .key = 2, .saved = 0x8001 } },
        .{ .cset = .{ .recv = 1, .key = 2, .value = 3, .saved = 0x8001 } },
        .{ .pushregs = .{ .mask = 0x8001 } },
        .{ .popregs = .{ .mask = 0x8001 } },
        .{ .pushframe = .{ .slots = 9, .preserved = &.{} } },
        .{ .popframe = .{ .slots = 9, .preserved = &.{} } },
        .{ .jump = .{ .target = 3 } },
        .{ .brif = .{ .cond = 1, .truthy = 2, .falsy = 3 } },
        .{ .leave = .{ .src = 1 } },
        .{ .throw = .{ .src = 1, .kind = .{ .@"return" = 2 } } },
        .{ .throw = .{ .src = 1, .kind = .@"break" } },
        .{ .ldrep = .{ .dst = 1, .depth = 2 } },
        .{ .ldrlocal = .{ .dst = 1, .ep = 2, .offset = 3 } },
        .{ .strlocal = .{ .ep = 1, .offset = 2, .src = 3 } },
        .{ .ldrexc = .{ .dst = 1 } },
        .{ .strexc = .{ .src = 1 } },
        .{ .newhash = .{ .dst = 1, .size = 2 } },
        .{ .newarray = .{ .dst = 1, .size = 2 } },
        .{ .newrange = .{ .dst = 1, .begin = 2, .end = 3, .exclude = true } },
        .{ .aset = .{ .recv = 1, .key = 2, .value = 3 } },
        .{ .aget = .{ .dst = 1, .recv = 2, .key = 3 } },
        .{ .hset = .{ .recv = 1, .key = 2, .value = 3 } },
        .{ .hget = .{ .recv = 1, .key = 2 } },
        .{ .alias = .{ .cref = 1, .new_name = 2, .old_name = 3 } },
        .{ .alias = .{ .cref = 1, .new_name = 2, .old_name = 3, .lock = .frozen } },
        .{ .alias = .{ .cref = 1, .new_name = 2, .old_name = 3, .lock = .final } },
        .{ .strivar = .{ .recv = 1, .name = "@ivar", .src = 2 } },
        .{ .ldrivar = .{ .dst = 1, .recv = 2, .name = "@ivar" } },
        .{ .strselfivar = .{ .name = "@ivar", .src = 2 } },
        .{ .ldrselfivar = .{ .dst = 1, .name = "@ivar" } },
        .{ .strclsivar = .{ .recv = 1, .name = "@@ivar", .src = 2 } },
        .{ .ldrclsivar = .{ .dst = 1, .recv = 2, .name = "@@ivar" } },
        .{ .invokebuiltin = .{ .index = 3, .argc = 2 } },
        .{ .strglobal = .{ .name = "$gvar", .src = 1 } },
        .{ .ldrglobal = .{ .dst = 1, .name = "$gvar" } },
        .{ .ldrrglobal = .{ .dst = 1, .name = "$stdout" } },
        .{ .pusharg = .{ .src = 1 } },
        .{ .pushcount = .{ .count = 4 } },
        .{ .ldrarg = .{ .dst = 1, .back = 2 } },
        .{ .dropargs = .{ .count = 4, .dynamic = false } },
        // The splat form. Only the flag distinguishes it, and the VM ignores both
        // fields — it reads the real count off the stack — so nothing at run time
        // would notice this going missing.
        .{ .dropargs = .{ .count = 0, .dynamic = true } },
        .{ .ldrlayout = .{ .dst = 1 } },
        .{ .paramgiven = .{ .dst = 1, .src = 2 } },
        .{ .gather_rest = .{ .dst = 1, .first = 2, .layout = 3 } },
    };

    // Coverage, not just correctness: an instruction added to the LIR with no case
    // here would otherwise be silently untested by the one test whose whole job is to
    // say the format loses nothing.
    const names = @typeInfo(std.meta.Tag(lir.LirInsn)).@"enum".field_names;
    var seen: [names.len]bool = @splat(false);
    for (cases) |c| seen[@backingInt(std.meta.activeTag(c))] = true;
    for (seen, names) |covered, name| {
        if (!covered) {
            std.debug.print("no round-trip case for LIR instruction '{s}'\n", .{name});
            return error.InstructionNotCovered;
        }
    }

    const scope = rt.newScope();
    defer scope.release();

    const held = scope.holdRef(try assemble(mem, rt, .{ .name = "round_trip", .insns = &cases }));

    var decoded = std.heap.ArenaAllocator.init(mem);
    defer decoded.deinit();

    const iseq = held.get().cast(RISeq);
    try testing.expectEqual(cases.len, iseq.insn_len);
    for (iseq.insns(), cases) |word, want| {
        const got = try toLir(decoded.allocator(), rt, iseq, word);
        if (!sameInsn(lir.LirInsn, want, got)) {
            std.debug.print(
                "round trip lost a field of {s}:\n  want {any}\n  got  {any}\n",
                .{ @tagName(want), want, got },
            );
            return error.InstructionChangedInTheISeq;
        }
    }
}

test "the widest layout occupies the bits it claims to" {
    const mem = testing.allocator;

    var pools = Pools.init(mem);
    defer pools.deinit();

    // Against a literal word, which is the only thing that pins the *layout*. Every
    // other test in this file goes through `Brif` in both directions, so reordering
    // its fields would round-trip and print identically — symmetric wrongness that
    // only raw bits can see. `brif` because it is the widest: three operands filling
    // the word, so a field at the wrong offset moves a value somewhere visible here.
    //
    // The field offsets are pinned by the shifts below; the opcode byte is computed,
    // not hardcoded, so inserting an opcode above `brif` no longer shifts this
    // literal. `Op.brif`'s value is just `LirInsn`'s field order and nothing persists
    // it across runs, so there is nothing to pin there — only the offsets matter, and
    // a field (including `op`) at the wrong offset still fails here.
    //
    //   falsy 22 ───────────┐        truthy 11 ─┐   cond 3 ─┐  ┌─ op .brif
    const want: u64 = (@as(u64, 22) << 40) | (11 << 16) | (3 << 8) | @backingInt(Op.brif);
    const word = try pools.encodeInsn(.{
        .brif = .{ .cond = 3, .truthy = 11, .falsy = 22 },
    });
    try testing.expectEqual(want, word);
}

test "a sequence past 65535 instructions branches and rescues across it" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `i` lives in the env because of the rescue, so each `+=` is several
    // instructions: the `if`'s falsy target and the catch row both land past a u16.
    var src: std.Io.Writer.Allocating = .init(mem);
    defer src.deinit();
    try src.writer.writeAll("i = Integer(\"0\")\nbegin\n  if i == 0\n");
    for (0..20_000) |_| try src.writer.writeAll("    i += 1\n");
    try src.writer.writeAll("  end\n  raise \"x\"\nrescue\n  i.inspect\nend\n");

    const v = try vm.evalString(mem, src.written());
    try testing.expectEqualStrings("20000", v.cast(RString).slice());
}

test "defmethod encodes a child index and a pooled name" {
    const mem = testing.allocator;

    var pools = Pools.init(mem);
    defer pools.deinit();

    // A nonzero index (`lir` resolves the child before this point), so a layout that
    // dropped the child bits would decode 0 and fail.
    const word = try pools.encodeInsn(.{
        .defmethod = .{ .name = "bar", .child = 1 },
    });
    const def = (try decode(word)).defmethod;
    try testing.expectEqual(1, def.child);
    try testing.expectEqualStrings("bar", pools.symbols.items[def.sym]);
}

test "defclass encodes a child index and a pooled name" {
    const mem = testing.allocator;

    var pools = Pools.init(mem);
    defer pools.deinit();

    // A nonzero index (`lir` resolves the child before this point), so a layout that
    // dropped the child bits would decode 0 and fail.
    const word = try pools.encodeInsn(.{
        .defclass = .{ .cbase = 3, .cref = 5, .super = 7, .name = "Bar", .child = 1 },
    });
    const dc = (try decode(word)).defclass;
    try testing.expectEqual(1, dc.child);
    try testing.expectEqualStrings("Bar", pools.symbols.items[dc.sym]);
    // The three register operands sharing the word with `sym` and `child`.
    try testing.expectEqual(3, dc.cbase);
    try testing.expectEqual(5, dc.cref);
    try testing.expectEqual(7, dc.super);
}

test "defmodule encodes a child index and a pooled name" {
    const mem = testing.allocator;

    var pools = Pools.init(mem);
    defer pools.deinit();

    // A nonzero index (`lir` resolves the child before this point), so a layout that
    // dropped the child bits would decode 0 and fail.
    const word = try pools.encodeInsn(.{
        .defmodule = .{ .cbase = 3, .cref = 5, .name = "Bar", .child = 1 },
    });
    const dm = (try decode(word)).defmodule;
    try testing.expectEqual(1, dm.child);
    try testing.expectEqualStrings("Bar", pools.symbols.items[dm.sym]);
    // `DefModule` has no `super`, so `sym` and `child` sit where `defclass` puts
    // `super` and `sym`. Decoding through the wrong struct reads these as garbage.
    try testing.expectEqual(3, dm.cbase);
    try testing.expectEqual(5, dm.cref);
}

test "makeblock encodes a child index, three registers, and an arity" {
    const mem = testing.allocator;

    var pools = Pools.init(mem);
    defer pools.deinit();

    // A nonzero index (`lir` resolves the child before this point), so a layout that
    // dropped the child bits would decode 0 and fail.
    const word = try pools.encodeInsn(.{
        .makeblock = .{ .dst = 2, .self = 3, .cref = 4, .ep = 5, .child = 1 },
    });
    const mb = (try decode(word)).makeblock;
    try testing.expectEqual(1, mb.child);
    try testing.expectEqual(2, mb.dst);
    try testing.expectEqual(3, mb.self);
    try testing.expectEqual(4, mb.cref);
    try testing.expectEqual(5, mb.ep);
}

test "call round-trips its has_block bit" {
    const mem = testing.allocator;

    var pools = Pools.init(mem);
    defer pools.deinit();

    const with = (try decode(try pools.encodeInsn(.{
        .call = .{ .name = "each", .argc = 1, .has_block = true },
    }))).call;
    try testing.expect(pools.call_infos.items[with.ci].flags.has_block);

    const without = (try decode(try pools.encodeInsn(.{
        .call = .{ .name = "each", .argc = 1 },
    }))).call;
    try testing.expect(!pools.call_infos.items[without.ci].flags.has_block);
}

test "call round-trips its is_super bit" {
    const mem = testing.allocator;

    var pools = Pools.init(mem);
    defer pools.deinit();

    const sup = (try decode(try pools.encodeInsn(.{
        .call = .{ .name = "foo", .argc = 1, .self_call = true, .super = true },
    }))).call;
    try testing.expect(pools.call_infos.items[sup.ci].flags.is_super);

    const plain = (try decode(try pools.encodeInsn(.{
        .call = .{ .name = "foo", .argc = 1, .self_call = true },
    }))).call;
    try testing.expect(!pools.call_infos.items[plain.ci].flags.is_super);

    // And it survives the packed-immediate trip, which is how a call site's flags reach
    // the interpreter: `callInfoSlice()` holds `Value`s, not `CallInfo`s. `toLir`'s read
    // back out is covered end to end by the `--lir` dump once the compiler emits `super`.
    const sup_entry = pools.call_infos.items[sup.ci];
    const sup_info: CallInfo = .{ .name = @fromBackingInt(1), .argc = sup_entry.argc, .flags = sup_entry.flags };
    const packed_back = CallInfo.fromValue(sup_info.toValue());
    try testing.expect(packed_back.flags.is_super);
    try testing.expectEqual(sup_info, packed_back);
}

test "the pools dedup" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const iseq = (try vm.evalString(mem,
        \\ def fun
        \\ puts 0
        \\ puts 0
        \\ puts 0
        \\ end
        \\ method(:fun)
    )).cast(RMethodObj).entry.cast(RMethod).body().iseq().cast(RISeq);

    try testing.expect(iseq.insn_len > 6);
    // Call infos are the exception: each site has its own.
    try testing.expectEqual(3, iseq.callInfoSlice().len);
    for (iseq.callInfoSlice()) |ci| try testing.expectEqualStrings("puts", vm.id2name(CallInfo.fromValue(ci).name));

    var zeros: usize = 0;
    for (iseq.insns()) |word| {
        if ((try decode(word)) == .ldri) zeros += 1;
    }
    try testing.expectEqual(3, zeros);
    // The `0`s ride in their words, so the pool is the one `callfinal` pair
    // (`Object`, `puts`) the three sites share.
    try testing.expectEqual(2, iseq.constSlice().len);
    var pairs: usize = 0;
    for (iseq.insns()) |word| {
        if ((try decode(word)) == .callfinal) {
            pairs += 1;
            try testing.expectEqual(0, (try decode(word)).callfinal.k);
            try testing.expectEqual(pairs - 1, (try decode(word)).callfinal.ci);
        }
    }
    try testing.expectEqual(3, pairs);

    // Nothing in this program names a child sequence, so that pool is not merely empty —
    // it was never allocated. An ISeq that defines no methods costs no cell for them.
    try testing.expectEqual(Value.absent, iseq.children);
}

test "call sites with the same keywords share one call info object" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const iseq = (try vm.evalString(mem,
        \\ def kw a:, b:; end
        \\ def fun
        \\ kw a: 1, b: 2
        \\ kw a: 3, b: 4
        \\ kw b: 5, a: 6
        \\ puts 0
        \\ end
        \\ method(:fun)
    )).cast(RMethodObj).entry.cast(RMethod).body().iseq().cast(RISeq);

    const cis = iseq.callInfoSlice();
    try testing.expectEqual(4, cis.len);
    try testing.expect(cis[0].isHeapObject());
    try testing.expectEqual(cis[0], cis[1]);
    try testing.expectEqual(cis[0], cis[2]);
    try testing.expect(!cis[3].isHeapObject());
}

test "the encoder rejects what it cannot narrow" {
    const mem = testing.allocator;

    // Hand-built, because `lir.compile` cannot produce any of these — which is
    // exactly why they are worth a test. Each one truncated instead of rejected is a
    // program that runs and is wrong.
    const cases = [_]struct { insn: lir.LirInsn, want: anyerror }{
        // An unresolved label. `maxInt(u32)` fits a `jump` target, a plausible-looking
        // position `lir.verify` would then have accepted for any function that long.
        .{ .insn = .{ .jump = .{ .target = lir.unresolved } }, .want = error.InvalidTarget },
        // Branch targets are narrower than `lir.Target`, and not all the same width.
        .{ .insn = .{ .brif = .{ .cond = 0, .truthy = 1, .falsy = 1 << 24 } }, .want = error.TargetOutOfRange },
        .{ .insn = .{ .brcmp = .{ .kind = .lt, .lhs = 0, .rhs = 1, .truthy = 1 << 20, .falsy = 1 } }, .want = error.TargetOutOfRange },
        .{ .insn = .{ .brcmpi = .{ .kind = .lt, .lhs = 0, .imm = 1, .truthy = 1, .falsy = 1 << 20 } }, .want = error.TargetOutOfRange },
        // One past the top scratch register. `total_regs` is the bound rather than
        // `maxInt(u8)`: a register the file does not have is already a bug, and
        // catching it here is cheaper than at 256.
        .{ .insn = .{ .mov = .{ .dst = lir.total_regs, .src = 0 } }, .want = error.RegisterOutOfRange },
        .{ .insn = .{ .leave = .{ .src = 500 } }, .want = error.RegisterOutOfRange },
        .{
            .insn = .{ .pushframe = .{ .slots = 0, .preserved = &.{3} } },
            .want = error.PreservedRegistersUnsupported,
        },
        .{
            .insn = .{ .popframe = .{ .slots = 0, .preserved = &.{3} } },
            .want = error.PreservedRegistersUnsupported,
        },
    };

    var pools = Pools.init(mem);
    defer pools.deinit();

    for (cases) |c| try testing.expectError(c.want, pools.encodeInsn(c.insn));
}

test "compileISeq encodes a program without a Runtime and loadISeq runs it on independent processes" {
    const mem = testing.allocator;

    const cfg = try function_mod.compileSealedScope(mem, "(precompiled)",
        \\ class Greeter
        \\   def initialize(prefix)
        \\     @prefix = prefix
        \\   end
        \\   def greet(name, suffix: "!")
        \\     "#{@prefix}, #{name}#{suffix}"
        \\   end
        \\ end
        \\ [Greeter.new("hi").greet("world", suffix: "?"), "abc".length].inspect
    );
    defer cfg.deinit();

    var arena: std.heap.ArenaAllocator = .init(mem);
    defer arena.deinit();
    const encoded = try compileISeq(arena.allocator(), cfg, lir.num_regs);

    for (0..2) |_| {
        const vm = try Process.init(mem);
        defer vm.deinit(mem);
        const rt = vm.runtime();
        const scope = rt.newScope();
        defer scope.release();

        const iseq = scope.holdRef(try loadISeq(mem, rt, encoded));
        link(rt, iseq.get().cast(RISeq));
        const got = try vm.eval(iseq.get());
        try testing.expectEqualStrings("[\"hi, world?\", 3]", got.cast(RString).slice());
    }
}

test "decode rejects a word that is not an instruction" {
    // Not a defensive nicety: `@bitCast`ing an out-of-range tag into `Encoded` is
    // undefined behaviour, so the check has to happen before the cast and this is
    // what pins that it does.
    try testing.expectError(error.InvalidOpcode, decode(0xffff_ffff_ffff_ffff));
    try testing.expectError(error.InvalidOpcode, decode(op_count));
    // And the last valid opcode is valid, so the boundary above is the right one.
    // Keyed off the generated enum rather than a hardcoded name so adding an opcode
    // moves the boundary without touching this.
    try testing.expectEqual(@as(Op, @fromBackingInt(@intCast(op_count - 1))), @as(Op, try decode(op_count - 1)));
}

test "an encoded sequence reports the line of each call it contains" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const iseq = (try vm.evalStringWithPath(mem, "(test)",
        \\ def fun(x)
        \\ y = x + 2
        \\ puts y
        \\ end
        \\ method(:fun)
    )).cast(RMethodObj).entry.cast(RMethod).body().iseq().cast(RISeq);

    // Walk the words rather than the LIR: the point is that the *encoded* form can
    // answer for a pc, with nothing from the compile still alive.
    var lines: std.ArrayList(u32) = .empty;
    defer lines.deinit(mem);
    for (iseq.insns(), 0..) |word, pc| {
        switch (try decode(word)) {
            .call, .callfinal => {},
            else => continue,
        }
        const pos = iseq.positionAt(pc).?;
        try lines.append(mem, pos.line);
        try testing.expectEqualStrings("(test)", vm.id2name(pos.path));
    }

    // `x + 2` on line 2, `puts y` on line 3, in that order.
    try testing.expectEqualSlices(u32, &.{ 2, 3 }, lines.items);
}

test "an encoded sequence has a position for every one of its pcs" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const iseq = (try vm.evalString(mem,
        \\ def fun
        \\   a = 1
        \\   b = 2
        \\   if a > b
        \\     puts a
        \\   else
        \\     puts b
        \\   end
        \\ end
        \\ method(:fun)
    )).cast(RMethodObj).entry.cast(RMethod).body().iseq().cast(RISeq);

    for (0..iseq.insn_len) |pc| {
        const pos = iseq.positionAt(pc) orelse {
            std.debug.print("no position for pc {d}\n", .{pc});
            return error.MissingPosition;
        };
        try testing.expect(pos.line >= 1 and pos.line <= 7);
    }

    try testing.expect(iseq.origin_len < iseq.insn_len * @sizeOf(u64));
}

test "consecutive pcs from one expression cost one row" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `a[0] = 3` lowers to an `aset` and the register traffic around it, so several
    // consecutive pcs come from the same expression.
    const iseq = (try vm.evalString(mem,
        \\ def fun
        \\ a = [1, 2]
        \\ a[0] = 3
        \\ end
        \\ method(:fun)
    )).cast(RMethodObj).entry.cast(RMethod).body().iseq().cast(RISeq);

    var rows: usize = 0;
    var it: line_program.Iterator = .{ .program = iseq.originProgram() };
    var prev: ?line_program.Row = null;
    while (it.next()) |row| {
        rows += 1;
        if (prev) |p| {
            // Ascending, and never two rows for one pc: a row is a change, and the
            // pcs are offered to the builder in order.
            try testing.expect(row.pc > p.pc);
            // Never two rows carrying the same position either — that is the repeat
            // the builder exists to drop.
            try testing.expect(row.line != p.line or row.column != p.column);
        }
        prev = row;
    }

    // Fewer rows than pcs, and the first one is at pc 0 so nothing is unattributed.
    try testing.expect(rows > 0);
    try testing.expect(rows < iseq.insn_len);
    try testing.expectEqual(0, if (line_program.lookup(iseq.originProgram(), 0)) |r| r.pc else null);
}

fn evalSource(mem: std.mem.Allocator, src: []const u8) !Value {
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    return try vm.evalString(mem, src);
}

test "eval returns the value a leave carries" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The whole pipeline for the smallest program there is: pushframe, one ldrimm,
    // popframe, leave.
    try testing.expectEqual(Value.fromInt(2), try vm.evalString(mem, "2"));
}

test "eval dispatches a call and gets the result back in ret" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Each of these is a `pushregs`, an argument parallel copy, a call, and the rescue of
    // the result out of `ret` — the sequence `emitCall` builds.
    try testing.expectEqual(Value.fromInt(3), try vm.evalString(mem, "1 + 2"));
    try testing.expectEqual(Value.fromInt(6), try vm.evalString(mem, "2 * 3"));
    try testing.expectEqual(Value.fromInt(-1), try vm.evalString(mem, "2 - 3"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "1 < 2"));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "1 > 2"));

    // Two call sites in sequence, so the first result has to survive the second's push
    // run. (Written through a local because the compiler has no parenthesized
    // expressions yet, not because the nesting matters here.)
    try testing.expectEqual(Value.fromInt(9), try vm.evalString(mem,
        \\ a = 1 + 2
        \\ a * 3
    ));
}

test "a call restores the registers its pushregs saved, whichever way it returns" {
    // Survivors across an ISeq callee, a native, a yield, a non-local `return`, a
    // rescued raise, attribute methods, `Proc#call`, and a wide call whose restore
    // waits for `dropargs`.
    try expectStringEval(testing.allocator,
        \\ def id(x)
        \\   x
        \\ end
        \\
        \\ def twice
        \\   yield(1) + yield(2)
        \\ end
        \\
        \\ def find
        \\   [1, 2, 3].each { |x| return x * 10 if x == 2 }
        \\   0
        \\ end
        \\
        \\ def boom
        \\   raise "x"
        \\ end
        \\
        \\ def wide(a, b, c, d, e, f, g, h, i)
        \\   i
        \\ end
        \\
        \\ def bg(a)
        \\   b = a + 1
        \\   c = block_given?
        \\   [a, b, c]
        \\ end
        \\
        \\ def mk(&blk)
        \\   blk
        \\ end
        \\
        \\ class Pt
        \\   attr_accessor :x
        \\ end
        \\
        \\ def run(a, b, c)
        \\   r1 = id(11)
        \\   r2 = [1, 2].size
        \\   r3 = twice { |v| v + 100 }
        \\   r4 = find
        \\   r5 = begin
        \\     boom
        \\   rescue
        \\     13
        \\   end
        \\   r6 = wide(1, 2, 3, 4, 5, 6, 7, 8, 17)
        \\   r7 = bg(19)
        \\   pt = Pt.new
        \\   r8 = (pt.x = 23)
        \\   r9 = pt.x
        \\   pr = mk { |v| v + 1 }
        \\   r10 = pr.call(29)
        \\   [a, b, c, r1, r2, r3, r4, r5, r6, r7, r8, r9, r10].inspect
        \\ end
        \\
        \\ run(3, 5, 7)
    , "[3, 5, 7, 11, 2, 203, 20, 13, 17, [19, 20, false], 23, 23, 30]");
}

test "cget and cset take the Array and Hash fast paths and dispatch everything else" {
    // A custom `[]=` whose answer is dropped, op-assign, a rescued raise, a private
    // `[]`, the frozen check, a subclass override, and a survivor across all of it.
    try expectStringEval(testing.allocator,
        \\ class Box
        \\   def initialize
        \\     @h = {}
        \\   end
        \\
        \\   def [](k)
        \\     raise ArgumentError, "no" if k == :bad
        \\     @h[k] || 0
        \\   end
        \\
        \\   def []=(k, v)
        \\     @h[k] = v
        \\     :ignored
        \\   end
        \\ end
        \\
        \\ class Shy
        \\   private def [](k)
        \\     k
        \\   end
        \\ end
        \\
        \\ class Picky < Array
        \\   def [](i)
        \\     :mine
        \\   end
        \\ end
        \\
        \\ def run
        \\   a = [1, 2, 3]
        \\   h = { x: 1 }
        \\   b = Box.new
        \\   s = 7
        \\   a[0] = 10
        \\   h[:y] = 2
        \\   r = (b[:z] = 5)
        \\   h[:x] += 1
        \\   h[:w] ||= 4
        \\   b[:z] += 1
        \\   caught = begin
        \\     b[:bad]
        \\   rescue ArgumentError
        \\     :caught
        \\   end
        \\   shy = begin
        \\     Shy.new[1]
        \\   rescue NoMethodError
        \\     :nomethod
        \\   end
        \\   frozen = begin
        \\     [1].freeze[0] = 2
        \\   rescue FrozenError
        \\     :frozen
        \\   end
        \\   [a[0], a[2], h[:x], h[:y], h[:w], b[:z], r, caught, shy, frozen, Picky.new[0], s]
        \\ end
        \\
        \\ run.inspect
    , "[10, 3, 2, 2, 4, 6, 5, :caught, :nomethod, :frozen, :mine, 7]");
}

test "cget and cset respect a redefined Array#[] after their first run" {
    try expectStringEvalAllowingRedef(testing.allocator,
        \\ def get(a, k) = a[k]
        \\ def put(a, k, v) = (a[k] = v)
        \\ x = [1, 2]
        \\ r1 = get(x, 0)
        \\ put(x, 1, 9)
        \\ class Array
        \\   def [](i) = :redefined
        \\   def []=(i, v)
        \\     :ignored
        \\   end
        \\ end
        \\ r2 = get(x, 0)
        \\ r3 = put(x, 0, 5)
        \\ "#{r1} #{r2} #{r3} #{x.first}"
    , "1 redefined 5 1");
}

test "eval defines a Ruby method and calls it" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.fromInt(42), try vm.evalString(mem,
        \\ def foo
        \\   42
        \\ end
        \\ foo
    ));

    try testing.expectEqual(Value.fromInt(3), try vm.evalString(mem,
        \\ def foo(a)
        \\   a + 1
        \\ end
        \\ foo(2)
    ));

    try testing.expectEqual(Value.fromInt(9), try vm.evalString(mem,
        \\ def add3(a, b, cc)
        \\   d = a + b
        \\   d + cc
        \\ end
        \\ add3(2, 3, 4)
    ));
}

test "a def evaluates to the name it defined" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The Symbol is what makes `private def foo` and `alias_method :bar, def foo` work:
    // the visibility call receives the name the `def` just installed.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ (def foo; end) == :foo
    ));

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ (def self.bar; end) == :bar
    ));

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ class C
        \\   private def hidden; 1; end
        \\ end
        \\ begin
        \\   C.new.hidden
        \\   false
        \\ rescue NoMethodError
        \\   C.new.send(:hidden) == 1
        \\ end
    ));
}

test "a method body reads the cref it was defined in" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.fromInt(5), try vm.evalString(mem,
        \\ X = 5
        \\ def foo
        \\   X
        \\ end
        \\ foo
    ));

    try testing.expectEqual(Value.fromInt(7), try vm.evalString(mem,
        \\ def outer
        \\   def inner
        \\     7
        \\   end
        \\ end
        \\ outer
        \\ inner
    ));
}

test "a method's def and bytecode survive collections after the defining program returned" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.evalString(mem, "class C\n  def foo\n    \"x\"\n  end\nend\n");

    const result = try vm.evalString(mem, "C.new.foo");
    try testing.expectEqualStrings("x", result.cast(RString).slice());
}

test "eval unwinds nested frames and restores the caller's state" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.fromInt(120), try vm.evalString(mem,
        \\ def fact(n)
        \\   if n < 2
        \\     1
        \\   else
        \\     n * fact(n - 1)
        \\   end
        \\ end
        \\ fact(5)
    ));

    // Two calls in sequence rather than nested: the second must start from the same
    // frame depth the first returned to.
    try testing.expectEqual(Value.fromInt(30), try vm.evalString(mem,
        \\ def dbl(x)
        \\   x + x
        \\ end
        \\ a = dbl(5)
        \\ b = dbl(10)
        \\ a + b
    ));
}

test "eval bounds recursion instead of running off the end" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Unbounded recursion has to *raise*. Before frames were an explicit array this
    // was native `eval` recursion, where the failure mode is the process stack, which
    // is to say a segfault with no error to report.
    try expectRaise(testing.allocator, vm,
        \\ def foo
        \\   foo
        \\ end
        \\ foo
    , vm.eSystemStackError(), "stack level too deep");
}

test "eval checks a Ruby method's arity at the call site" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The arity travels from the `def`'s parameter list through the encoded word to
    // the def, and `argc` counts the receiver where `arity` does not — an
    // off-by-one either way turns one of these two into a pass.
    try expectRaise(mem, vm,
        \\ def one(a)
        \\   a
        \\ end
        \\ one(1, 2)
    , vm.eArgumentError(), "wrong number of arguments (given 2, expected 1)");
    try expectRaise(mem, vm,
        \\ def two(a, b)
        \\   a + b
        \\ end
        \\ two(1)
    , vm.eArgumentError(), "wrong number of arguments (given 1, expected 2)");
    // And the arity that is right still runs, so the check is not simply rejecting.
    try testing.expectEqual(Value.fromInt(1), try vm.evalString(mem,
        \\ one(1)
    ));
}

test "a return out of a block with a rescue clause keeps the block's slots rooted" {
    const mem = testing.allocator;

    // The `return` throws through the block's own pad, which re-raises it. Building
    // the throw allocates after `popframe` has dropped the block's slots, and landing
    // on the pad brings them back; under `-Dgc-stress` a slot the collection skipped
    // was left naming a moved cell, and the next collection (here, the `**kwargs`
    // Hash `raise` binds) traced it.
    try testing.expectEqual(Value.fromInt(1), try evalSource(mem,
        \\ def f
        \\   [1].each do |c|
        \\     return c
        \\   rescue LoadError
        \\   end
        \\ end
        \\ def g(a, k: a.to_s) = k
        \\ f
        \\ g(1)
        \\ f
    ));
    // A heap value live in the block's slots across the `return`.
    try testing.expectEqual(Value.fromInt(5), try evalSource(mem,
        \\ def f
        \\   [[1, 2]].each do |pair|
        \\     x = pair.map { it + 1 }
        \\     return x.sum
        \\   rescue LoadError
        \\   end
        \\ end
        \\ f
        \\ f
    ));
}

test "an explicit return is the value of the call, wherever it sits" {
    const mem = testing.allocator;

    // A `return` on the way out of the scope is the case that used to trip the compiler:
    // it terminates the block, and `compileScopeNode` then appended its own `leave` to
    // the same block. Both `leave`s were emitted; the second hit `pushInsn`'s assert.
    try testing.expectEqual(Value.fromInt(7), try evalSource(mem,
        \\ def m
        \\   return 7
        \\ end
        \\ m
    ));
    try testing.expectEqual(Value.qnil, try evalSource(mem,
        \\ def m
        \\   return
        \\ end
        \\ m
    ));
    // Same shape at the top level, which is a scope like any other.
    try testing.expectEqual(Value.fromInt(7), try evalSource(mem, "return 7"));

    // Statements after the `return` are unreachable and are not compiled at all, so
    // nothing is emitted past the terminator.
    try testing.expectEqual(Value.fromInt(7), try evalSource(mem,
        \\ def m
        \\   return 7
        \\   8
        \\ end
        \\ m
    ));

    // A `return` that is *not* on the way out already worked, because the merge block
    // after the `if` is a fresh one. Both arms, so the early return is real and the
    // fall-through still reaches the trailing `leave`.
    const conditional =
        \\ def m(x)
        \\   if x
        \\     return 1
        \\   end
        \\   2
        \\ end
        \\ m(
    ;
    try testing.expectEqual(Value.fromInt(1), try evalSource(mem, conditional ++ "true)"));
    try testing.expectEqual(Value.fromInt(2), try evalSource(mem, conditional ++ "false)"));

    // Out of a loop, which is the reason to write one.
    try testing.expectEqual(Value.fromInt(3), try evalSource(mem,
        \\ def m
        \\   i = 0
        \\   while i < 5
        \\     if i == 3
        \\       return i
        \\     end
        \\     i = i + 1
        \\   end
        \\   99
        \\ end
        \\ m
    ));
}

test "eval restores saved registers in the order they were pushed" {
    // A restore that walks the mask in the wrong order swaps two registers, so it takes
    // a fixture with three properties at once:
    //
    //   * a call site with **two distinct survivors**;
    //   * the survivors holding **different values**, so a swap is observable at all;
    //   * a **non-commutative** operator consuming them afterwards, because `t + u` gives
    //     the same answer as `u + t` and would hide the swap even so.
    //
    // Here `t` and `u` are both live across the `5 + 6` call, and `t - u` is what reads
    // them back. Correct: 3 - 9 + 11 = 5. Operands swapped: 9 - 3 + 11 = 17.
    try testing.expectEqual(Value.fromInt(5), try evalSource(testing.allocator,
        \\ t = 1 + 2
        \\ u = 10 - 1
        \\ w = 5 + 6
        \\ v = t - u
        \\ v + w
    ));
}

test "eval runs a loop to termination" {
    // The test the encoding was built for. It needs, all agreeing at once: `brif` and
    // `jump` targets landing on the right word (which is only true because one LIR
    // instruction is one word), `tst` producing something `brif` reads the same way, and a
    // push run that survives ten trips around the back edge.
    //
    // It also covers the `ret`/`arg(0)` collision behaviorally. The counter here lives in
    // `r0`, which is both the receiver of `i > 0` and the register the result comes back
    // in, so the lowering has to rescue the result through `ret_scratch` *before* the pops
    // restore the counter over it. Get that order wrong and the comparison result is the
    // counter: the loop reads 10 as its condition forever. The text-comparison tests could
    // only have said the dump changed.
    try testing.expectEqual(Value.fromInt(0), try evalSource(testing.allocator,
        \\ i = 10
        \\ while i > 0
        \\   i = i - 1
        \\ end
        \\ i
    ));
}

test "eval runs until loops" {
    const mem = testing.allocator;

    // `until` is `while` with the `cond` targets swapped, so the interesting
    // part is that the body runs on the *false* edge and the exit on the true
    // one. A counter climbing to a fixed bound pins both.
    try testing.expectEqual(Value.fromInt(10), try evalSource(mem,
        \\ i = 0
        \\ until i == 10
        \\   i = i + 1
        \\ end
        \\ i
    ));

    // The modifier form parses to the same node with no begin flag.
    try testing.expectEqual(Value.fromInt(6), try evalSource(mem,
        \\ i = 0
        \\ i = i + 1 until i == 6
        \\ i
    ));

    // A predicate that is already true still runs a `begin`/`end until` body
    // once, because the flag moves the test to the bottom of the loop.
    try testing.expectEqual(Value.fromInt(1), try evalSource(mem,
        \\ n = 0
        \\ begin
        \\   n = n + 1
        \\ end until true
        \\ n
    ));

    // `break` with a value flows out through the exit phi, and a loop that
    // never breaks is nil.
    try testing.expectEqual(Value.fromInt(103), try evalSource(mem,
        \\ i = 0
        \\ until false
        \\   i = i + 1
        \\   break i + 100 if i == 3
        \\ end
    ));
    try testing.expectEqual(Value.qnil, try evalSource(mem,
        \\ i = 0
        \\ until i == 2
        \\   i = i + 1
        \\ end
    ));
}

test "eval takes both arms of an if" {
    const mem = testing.allocator;

    // A diamond with a merge, which is a different shape from the loop test's back edge:
    // it is where phi resolution becomes a parallel copy at *two* predecessors, and the
    // arm not taken must not run at all.
    try testing.expectEqual(Value.fromInt(1), try evalSource(mem,
        \\ if 3 < 5
        \\   1
        \\ else
        \\   2
        \\ end
    ));
    try testing.expectEqual(Value.fromInt(2), try evalSource(mem,
        \\ a = 5
        \\ if 3 > a
        \\   1
        \\ else
        \\   2
        \\ end
    ));
}

test "case/when dispatches on the first matching arm" {
    const mem = testing.allocator;

    // Source order decides, and a `when` past the match is never reached.
    try testing.expectEqual(Value.fromInt(10), try evalSource(mem,
        \\ case 1
        \\ when 1 then 10
        \\ when 1 then 20
        \\ end
    ));
    // Nothing matched, so the `else` body is the value...
    try testing.expectEqual(Value.fromInt(30), try evalSource(mem,
        \\ case 9
        \\ when 1 then 10
        \\ else 30
        \\ end
    ));
    // ...and with no `else`, nil is.
    try testing.expectEqual(Value.qnil, try evalSource(mem,
        \\ case 9
        \\ when 1 then 10
        \\ end
    ));
}

test "case/when calls === on the when value, not on the predicate" {
    const mem = testing.allocator;

    // `Integer === 1` is true; `1 === Integer` is false. An implementation that
    // swapped the two would fall through to the `else` here, and would still pass
    // every test whose condition is a plain literal.
    try testing.expectEqual(Value.fromInt(10), try evalSource(mem,
        \\ case 1
        \\ when Integer then 10
        \\ else 20
        \\ end
    ));
}

test "one case/when arm can be reached from several conditions" {
    const mem = testing.allocator;

    // `when 1, 2, 3` branches to one arm from three blocks, so the arm cannot be
    // sealed until the whole chain is emitted. Sealing it early loses predecessors
    // and the phi for `y` comes out short.
    try testing.expectEqual(Value.fromInt(2), try evalSource(mem,
        \\ y = case 2
        \\     when 1, 2, 3 then 2
        \\     else 7
        \\     end
        \\ y
    ));
    try testing.expectEqual(Value.fromInt(7), try evalSource(mem,
        \\ case 4
        \\ when 1, 2, 3 then 2
        \\ else 7
        \\ end
    ));
}

test "a case/when condition past the matching arm is never evaluated" {
    const mem = testing.allocator;

    // Each `when` value is compiled into its own test block, so reaching it at all
    // takes a failed test before it. Hoisting them into the entry block would give
    // the same answers and the wrong side effects — which is what `$n` catches.
    try testing.expectEqual(Value.fromInt(0), try evalSource(mem,
        \\ $n = 0
        \\ def bump
        \\   $n = $n + 1
        \\   9
        \\ end
        \\ case 1
        \\ when 1 then 10
        \\ when bump then 20
        \\ end
        \\ $n
    ));
    // The same program with a predicate that forces the second test through.
    try testing.expectEqual(Value.fromInt(1), try evalSource(mem,
        \\ $n = 0
        \\ def bump
        \\   $n = $n + 1
        \\   9
        \\ end
        \\ case 9
        \\ when 1 then 10
        \\ when bump then 20
        \\ end
        \\ $n
    ));
}

test "a safe-navigation call skips its arguments and answers nil on a nil receiver" {
    const mem = testing.allocator;

    try testing.expectEqual(Value.qnil, try evalSource(mem, "x = nil; x&.to_s"));
    try testing.expectEqual(Value.fromInt(2), try evalSource(mem, "\"ab\"&.length"));
    // Only nil skips; `false` still receives the call.
    try testing.expectEqual(Value.qtrue, try evalSource(mem, "false&.!"));
    // `$n` shows whether the argument ran.
    try testing.expectEqual(Value.fromInt(0), try evalSource(mem,
        \\ $n = 0
        \\ def bump = ($n = $n + 1)
        \\ nil&.foo(bump)
        \\ $n
    ));
    try testing.expectEqual(Value.fromInt(1), try evalSource(mem,
        \\ $n = 0
        \\ def bump = ($n = $n + 1)
        \\ 3&.+(bump)
        \\ $n
    ));
}

test "an attribute ||=, &&= and op= read once and write back through the setter" {
    const mem = testing.allocator;
    const prelude =
        \\ class C
        \\   attr_reader :v
        \\   def initialize(v) = (@v = v)
        \\   def v=(x)
        \\     @v = x
        \\     :ignored
        \\   end
        \\ end
        \\ $n = 0
        \\ def bump = ($n = $n + 1)
        \\
    ;
    // The value is the right-hand side, not what `v=` answers; a set `v` skips it.
    try testing.expectEqual(Value.fromInt(5), try evalSource(mem, prelude ++ "o = C.new(nil); o.v ||= 5; o.v"));
    try testing.expectEqual(Value.fromInt(5), try evalSource(mem, prelude ++ "C.new(nil).v ||= 5"));
    try testing.expectEqual(Value.fromInt(0), try evalSource(mem, prelude ++ "C.new(1).v ||= bump; $n"));
    try testing.expectEqual(Value.fromInt(7), try evalSource(mem, prelude ++ "o = C.new(1); o.v &&= 7; o.v"));
    try testing.expectEqual(Value.qfalse, try evalSource(mem, prelude ++ "o = C.new(false); o.v &&= 7; o.v"));
    try testing.expectEqual(Value.fromInt(3), try evalSource(mem, prelude ++ "o = C.new(1); o.v += 2; o.v"));
    // `&.` on nil skips the read, the right-hand side and the write.
    try testing.expectEqual(Value.qnil, try evalSource(mem, prelude ++ "n = nil; n&.v += bump"));
    try testing.expectEqual(Value.fromInt(0), try evalSource(mem, prelude ++ "n = nil; n&.v ||= bump; $n"));
    try testing.expectEqual(Value.fromInt(4), try evalSource(mem, prelude ++ "o = C.new(3); o&.v += 1; o.v"));
}

test "a predicate-less case tests each condition's own truthiness" {
    const mem = testing.allocator;

    // Prism hands this over as a CaseNode with a null predicate, and there is no
    // `===` send in it at all.
    try testing.expectEqual(Value.fromInt(20), try evalSource(mem,
        \\ n = 5
        \\ case
        \\ when n > 9 then 10
        \\ when n > 1 then 20
        \\ else 30
        \\ end
    ));
    try testing.expectEqual(Value.fromInt(30), try evalSource(mem,
        \\ n = 0
        \\ case
        \\ when n > 9 then 10
        \\ when n > 1 then 20
        \\ else 30
        \\ end
    ));
}

test "a splatted when condition matches any of its elements" {
    const mem = testing.allocator;

    try testing.expectEqual(Value.fromInt(20), try evalSource(mem,
        \\ ary = [1, 2]
        \\ case 2
        \\ when :x, *[] then 10
        \\ when :y, *ary then 20
        \\ else 30
        \\ end
    ));
    try testing.expectEqual(Value.fromInt(10), try evalSource(mem,
        \\ case 5
        \\ when *(1..10) then 10
        \\ else 30
        \\ end
    ));
    try testing.expectEqual(Value.fromInt(20), try evalSource(mem,
        \\ case
        \\ when *[nil, false] then 10
        \\ when false, *[nil, 1] then 20
        \\ else 30
        \\ end
    ));
}

test "a case/when arm that returns contributes no phi operand" {
    const mem = testing.allocator;

    // The arm fills its own block with a leave, so it reaches the merge by no path.
    // Counting it anyway gives the merge more phi operands than it has predecessors.
    try testing.expectEqual(Value.fromInt(1), try evalSource(mem,
        \\ def f(x)
        \\   y = case x
        \\       when 1 then return 1
        \\       else 2
        \\       end
        \\   y + 10
        \\ end
        \\ f(1)
    ));
    try testing.expectEqual(Value.fromInt(12), try evalSource(mem,
        \\ def f(x)
        \\   y = case x
        \\       when 1 then return 1
        \\       else 2
        \\       end
        \\   y + 10
        \\ end
        \\ f(9)
    ));

    // Every arm returns, so the merge is unreachable and gets dropped.
    try testing.expectEqual(Value.fromInt(5), try evalSource(mem,
        \\ def f(x)
        \\   case x
        \\   when 1 then return 5
        \\   else return 6
        \\   end
        \\ end
        \\ f(1)
    ));
}

test "a splat in an array literal widens it at runtime" {
    const mem = testing.allocator;

    // An element before the splat stores at a constant index. The splat's own
    // elements, and anything after it, can only be appended: past a splat the
    // length is no longer something the compiler knows.
    try testing.expectEqual(Value.fromInt(5), try evalSource(mem,
        \\ a = [1, 2]
        \\ [0, *a, 3, 4].length
    ));
    try testing.expectEqual(Value.fromInt(2), try evalSource(mem,
        \\ a = [1, 2]
        \\ [0, *a, 3][2]
    ));
    try testing.expectEqual(Value.fromInt(3), try evalSource(mem,
        \\ a = [1, 2]
        \\ [0, *a, 3][3]
    ));
    // Several splats in one literal, one of them contributing nothing.
    try testing.expectEqual(Value.fromInt(4), try evalSource(mem,
        \\ a = [1, 2]
        \\ [*a, *[], *a].length
    ));
}

test "an array literal does not alias its splat source" {
    const mem = testing.allocator;

    // The concat reads the source array, so the source has to be a copy nothing
    // else holds. Appending to the literal afterwards must not reach `a`.
    try testing.expectEqual(Value.fromInt(2), try evalSource(mem,
        \\ a = [1, 2]
        \\ b = [0, *a]
        \\ b << 9
        \\ a.length
    ));
}

test "multiple assignment can have a splat target" {
    const mem = testing.allocator;

    // Where the middle section starts and stops is a run-time question: the front
    // targets count up from 0, the trailing ones back from the end, and what is left
    // between them is the splat's.
    try testing.expectEqual(Value.fromInt(23), try evalSource(mem,
        \\ a, *b = [1, 2, 3]
        \\ b[0] * 10 + b[1]
    ));
    try testing.expectEqual(Value.fromInt(0), try evalSource(mem,
        \\ a, *b = [1]
        \\ b.length
    ));
    // The two sections meeting leaves the middle empty, and a trailing target that
    // the front already consumed comes out nil rather than repeating an element.
    try testing.expectEqual(Value.qnil, try evalSource(mem,
        \\ a, *b, c = [1]
        \\ c
    ));
    try testing.expectEqual(Value.fromInt(2), try evalSource(mem,
        \\ a, *b, c = [1, 2]
        \\ c
    ));
    try testing.expectEqual(Value.fromInt(4), try evalSource(mem,
        \\ a, *b, c = [1, 2, 3, 4]
        \\ c
    ));
    // No front targets at all, which leaves the list of them null rather than empty.
    try testing.expectEqual(Value.fromInt(1), try evalSource(mem,
        \\ *b, c = [1, 2]
        \\ b.length
    ));
    // A parameter list spells a splat target the same way, so it distributes the same.
    try testing.expectEqual(Value.fromInt(2), try evalSource(mem,
        \\ def f
        \\   yield [1, 2, 3]
        \\ end
        \\ f { |(a, *b)| b.length }
    ));
}

test "a plain yield of two values never packs them" {
    const mem = testing.allocator;

    // The pair flag `Primitive.yield_pair` sets is per yield site, and this is the
    // reason it has to be: an ordinary `yield a, b` hands a one-parameter block the
    // first value and drops the second. Only a site that says it is yielding a pair
    // may build an Array instead, which is what `Hash#each` does — see
    // `test "`Hash#each` packs the pair unless the block wants both halves"`.
    try testing.expectEqual(Value.fromInt(1), try evalSource(mem,
        \\ def f
        \\   yield 1, 2
        \\ end
        \\ f { |x| x }
    ));
    // The block that does bind both still gets them, packed or not.
    try testing.expectEqual(Value.fromInt(12), try evalSource(mem,
        \\ def f
        \\   yield 1, 2
        \\ end
        \\ f { |a, b| a * 10 + b }
    ));
}

test "yield spreads a splat over the block's parameters" {
    const mem = testing.allocator;
    try testing.expectEqual(Value.fromInt(1), try evalSource(mem,
        \\ def f(*a) = yield(*a)
        \\ f(1, 2) { |x| x }
    ));
    try testing.expectEqual(Value.fromInt(1234), try evalSource(mem,
        \\ def f = yield(1, *[2, 3], 4)
        \\ f(&->(a, b, c, d) { a * 1000 + b * 100 + c * 10 + d })
    ));
    // `nil` splats to nothing, anything else to itself.
    try testing.expectEqual(Value.fromInt(1), try evalSource(mem,
        \\ def f(x) = yield(*x)
        \\ f(nil) { |*a| a.length } * 10 + f(5) { |*a| a.length }
    ));
}

test "yield spreads a splat and keywords together" {
    const mem = testing.allocator;
    try testing.expectEqual(Value.fromInt(3), try evalSource(mem,
        \\ def f(*a, **kw) = yield(*a, **kw)
        \\ f(1, 2) { |x, y| x + y }
    ));
    try testing.expectEqual(Value.fromInt(6), try evalSource(mem,
        \\ def f(*a, **kw) = yield(*a, **kw)
        \\ f(1, 2, a: 3) { |x, y, h| x + y + h[:a] }
    ));
    try testing.expectEqual(Value.fromInt(1), try evalSource(mem,
        \\ def f(a, **kw) = yield(a, **kw)
        \\ f(2) { |*args| args.length }
    ));
}

test "break leaves a block run by instance_eval and class bodies" {
    const mem = testing.allocator;

    try testing.expectEqual(Value.fromInt(5), try evalSource(mem,
        \\ instance_eval { break 5 }
    ));
    try testing.expectEqual(Value.fromInt(3), try evalSource(mem,
        \\ 1.instance_exec(2) { |v| break v + self }
    ));
    try testing.expectEqual(Value.fromInt(21), try evalSource(mem,
        \\ Class.new { break 21 }
    ));
    try testing.expectEqual(Value.fromInt(24), try evalSource(mem,
        \\ Object.class_eval { break 24 }
    ));
    try testing.expectEqual(Value.fromInt(9), try evalSource(mem,
        \\ instance_eval { instance_eval { break 8 } + 1 }
    ));
}

test "a block binds parameters past the register window" {
    const mem = testing.allocator;

    try testing.expectEqual(Value.fromInt(1), try evalSource(mem,
        \\ pr = proc { |a, b, c, d, e, f, g, h| h.nil? ? 1 : 0 }
        \\ pr.call(1, 2, 3)
    ));
    try testing.expectEqual(Value.fromInt(8), try evalSource(mem,
        \\ pr = proc { |a, b, c, d, e, f, g, h| h }
        \\ pr.call(1, 2, 3, 4, 5, 6, 7, 8, 9)
    ));
    try testing.expectEqual(Value.fromInt(89), try evalSource(mem,
        \\ pr = proc { |a, b, c, d, e, f, g, h, i| h * 10 + i }
        \\ pr.call([1, 2, 3, 4, 5, 6, 7, 8, 9, 10])
    ));
    try testing.expectEqual(Value.fromInt(102031), try evalSource(mem,
        \\ def y7
        \\   yield 1, 2, 3, 4, 5, 6, 7
        \\ end
        \\ def go
        \\   x = 10
        \\   y = 20
        \\   z = 30
        \\   r = y7 { |a, b, c, d, e, f, g, h, i| h.nil? && i.nil? ? 1 : 0 }
        \\   x * 10000 + y * 100 + z + r
        \\ end
        \\ go
    ));
    try testing.expectEqual(Value.fromInt(102031), try evalSource(mem,
        \\ def go
        \\   x = 10
        \\   y = 20
        \\   z = 30
        \\   pr = proc { |a, b, c, d, e, f, g, h, i| h.nil? && i.nil? ? 1 : 0 }
        \\   r = pr.call(*[1, 2])
        \\   x * 10000 + y * 100 + z + r
        \\ end
        \\ go
    ));
    try testing.expectEqual(Value.fromInt(1), try evalSource(mem,
        \\ instance_exec(1, 2) { |a, b, c, d, e, f, g, h, i| h.nil? && i.nil? ? 1 : 0 }
    ));
}

test "send passes arguments past the register window" {
    const mem = testing.allocator;

    try testing.expectEqual(Value.fromInt(123456789), try evalSource(mem,
        \\ def r *a
        \\   a.join.to_i
        \\ end
        \\ send(:r, 1, 2, 3, 4, 5, 6, 7, 8, 9)
    ));
    try testing.expectEqual(Value.fromInt(10203088), try evalSource(mem,
        \\ def r *a
        \\   a.sum
        \\ end
        \\ def go
        \\   x = 10
        \\   y = 20
        \\   z = 30
        \\   s = send(:r, 1, 2, 3, 4, 5, 6, 7, 8) + send(:send, :r, 1, 2, 3, 4, 5, 6, 7, 8, 9) + send(:r, 1, 2, 3, 4, 5, 6, 7)
        \\   x * 1000000 + y * 10000 + z * 100 + (s - 21)
        \\ end
        \\ go
    ));
    try testing.expectEqual(Value.fromInt(9080), try evalSource(mem,
        \\ def kwo a, b, c, d, e, f, g, h, k: 1, l: 2
        \\   k * 100 + l
        \\ end
        \\ send(:kwo, 1, 2, 3, 4, 5, 6, 7, 8, k: 90, l: 80)
    ));
}

test "a short splat into a method with stack parameters keeps the caller's locals" {
    const mem = testing.allocator;

    try testing.expectEqual(Value.fromInt(102039), try evalSource(mem,
        \\ def m a, b = 2, c = 3, d = 4, e = 5, f = 6, g = 7, h = 8, i = 9
        \\   i
        \\ end
        \\ def go args
        \\   x = 10
        \\   y = 20
        \\   z = 30
        \\   r = m(*args)
        \\   x * 10000 + y * 100 + z + r
        \\ end
        \\ go([1])
    ));
    try testing.expectEqual(Value.fromInt(1029), try evalSource(mem,
        \\ def m a, b = 2, c = 3, d = 4, e = 5, f = 6, g = 7, h = 8, i = 9
        \\   i
        \\ end
        \\ def fw(...)
        \\   m(...)
        \\ end
        \\ def go args
        \\   x = 10
        \\   y = 20
        \\   r = fw(*args)
        \\   x * 100 + y + r
        \\ end
        \\ go([1])
    ));
}

test "a call can pass a splat and keywords together" {
    const mem = testing.allocator;

    // The keyword values stage at the end of the splat Array, because that Array is
    // what the boundary expands into the argument slots. The callee still reads them
    // as keywords, and in its own slot order rather than the order written.
    try testing.expectEqual(Value.fromInt(3), try evalSource(mem,
        \\ def f(x, a:)
        \\   x + a
        \\ end
        \\ f(*[1], a: 2)
    ));
    try testing.expectEqual(Value.fromInt(3), try evalSource(mem,
        \\ def f(x, a:)
        \\   x + a
        \\ end
        \\ h = { a: 2 }
        \\ f(*[1], **h)
    ));
    // Two keywords, written out of slot order, with a positional before the splat.
    try testing.expectEqual(Value.fromInt(1234), try evalSource(mem,
        \\ def f(x, y, b:, a:)
        \\   x * 1000 + y * 100 + a * 10 + b
        \\ end
        \\ f(1, *[2], b: 4, a: 3)
    ));
    // An unfilled keyword still falls back to its default.
    try testing.expectEqual(Value.fromInt(7), try evalSource(mem,
        \\ def f(x, a: 6)
        \\   x + a
        \\ end
        \\ f(*[1], a: 6)
    ));
}

test "a destructuring parameter takes one argument apart" {
    const mem = testing.allocator;

    // The parentheses mean multiple assignment; the parameters beside them keep
    // their own argument slots.
    try testing.expectEqual(Value.fromInt(123), try evalSource(mem,
        \\ def f
        \\   yield [1, 2], 3
        \\ end
        \\ f { |(a, b), c| a * 100 + b * 10 + c }
    ));
    // Nested, and on a method rather than a block.
    try testing.expectEqual(Value.fromInt(123), try evalSource(mem,
        \\ def f((a, (b, c)))
        \\   a * 100 + b * 10 + c
        \\ end
        \\ f([1, [2, 3]])
    ));
}

test "a destructuring parameter pads and coerces" {
    const mem = testing.allocator;

    // Too few elements leaves the remaining names nil...
    try testing.expectEqual(Value.qnil, try evalSource(mem,
        \\ def f
        \\   yield [1]
        \\ end
        \\ f { |(a, b)| b }
    ));
    // ...and a value that is no kind of Array stands in for a one-element one.
    try testing.expectEqual(Value.fromInt(7), try evalSource(mem,
        \\ def f
        \\   yield 7
        \\ end
        \\ f { |(a, b)| a }
    ));
}

test "a float literal no flonum can hold is boxed into the constant pool" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Out of the flonum band at both ends, and the zero only a sign tells apart. Each
    // is one pooled object, so the method returns the same Float every time.
    const v = try vm.evalString(mem,
        \\def big = 1e300
        \\[big, 1e-320, -0.0, 0.0, big.equal?(big), (-0.0).frozen?].inspect
    );
    try testing.expectEqualStrings("[1.0e+300, 1.0e-320, -0.0, 0.0, true, true]", v.cast(RString).slice());
}

test "eval produces an immediate flonum for a float literal" {
    const mem = testing.allocator;

    const v = try evalSource(mem, "3.14");
    try testing.expect(v.isFlonum());
    try testing.expectEqual(3.14, v.flonumToDouble());

    // A negative literal and a whole-valued one both round-trip.
    try testing.expectEqual(-2.5, (try evalSource(mem, "-2.5")).flonumToDouble());
    try testing.expectEqual(1.0, (try evalSource(mem, "1.0")).flonumToDouble());
}

test "eval does float arithmetic with fixnum coercion" {
    const mem = testing.allocator;

    // Float op Float, and Float op Integer / Integer op Float all yield a Float.
    try testing.expectEqual(3.5, (try evalSource(mem, "1.5 + 2.0")).flonumToDouble());
    try testing.expectEqual(6.0, (try evalSource(mem, "2.0 * 3.0")).flonumToDouble());
    try testing.expectEqual(3.5, (try evalSource(mem, "1 + 2.5")).flonumToDouble());
    try testing.expectEqual(2.0, (try evalSource(mem, "3.0 - 1")).flonumToDouble());
    try testing.expectEqual(2.5, (try evalSource(mem, "10.0 / 4.0")).flonumToDouble());

    // Comparisons across the two types return booleans.
    try testing.expectEqual(Value.qtrue, try evalSource(mem, "1.5 < 2"));
    try testing.expectEqual(Value.qfalse, try evalSource(mem, "3.0 > 5"));
}

test "Math.sqrt is the hardware square root, through Float#**" {
    const mem = testing.allocator;

    // Bit-exact, not approximate: `std.math.pow` answers an exponent of 0.5 with
    // `@sqrt`, so these are the same values CRuby prints.
    try testing.expectEqual(3.0, (try evalSource(mem, "Math.sqrt(9)")).flonumToDouble());
    try testing.expectEqual(1.4142135623730951, (try evalSource(mem, "Math.sqrt(2)")).flonumToDouble());
    try testing.expectEqual(1.5, (try evalSource(mem, "Math.sqrt(2.25)")).flonumToDouble());
    try testing.expectEqual(0.0, (try evalSource(mem, "Math.sqrt(0)")).flonumToDouble());

    // An Integer argument comes back a Float, as it does in CRuby.
    try testing.expectEqual(Value.qtrue, try evalSource(mem, "Math.sqrt(4).is_a?(Float)"));
}

test "Math.sqrt raises Math::DomainError below zero" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ def t
        \\   yield
        \\ rescue Math::DomainError => e
        \\   e.message
        \\ end
        \\ [t { Math.sqrt(-1) }, t { Math.sqrt(-1.5) }]
    )).cast(RArray);

    // CRuby's own wording, and a StandardError so a bare `rescue` catches it.
    try testing.expectEqualStrings("Numerical argument is out of domain - sqrt", (try out.get(0)).cast(RString).slice());
    try testing.expectEqualStrings("Numerical argument is out of domain - sqrt", (try out.get(1)).cast(RString).slice());
    try testing.expectEqual(Value.qtrue, try evalSource(mem, "Math::DomainError.ancestors.include?(StandardError)"));
}

test "Float#** raises to a power, promoting an Integer exponent" {
    const mem = testing.allocator;

    try testing.expectEqual(8.0, (try evalSource(mem, "2.0 ** 3")).flonumToDouble());
    try testing.expectEqual(2.25, (try evalSource(mem, "1.5 ** 2")).flonumToDouble());
    try testing.expectEqual(0.5, (try evalSource(mem, "2.0 ** -1")).flonumToDouble());
    try testing.expectEqual(1.0, (try evalSource(mem, "0.0 ** 0")).flonumToDouble());

    // A fractional exponent is the point of doing this in floating point.
    try testing.expectEqual(3.0, (try evalSource(mem, "9.0 ** 0.5")).flonumToDouble());
    try testing.expectEqual(0.25, (try evalSource(mem, "2.0 ** -2.0")).flonumToDouble());
}

test "Integer#** stays exact, and promotes a Float exponent" {
    const mem = testing.allocator;

    // Parenthesized: `-2 ** 2` is `-(2 ** 2)` in Ruby, and unary minus on a
    // non-literal wants `Integer#-@`, which does not exist yet.
    try testing.expectEqual(Value.fromInt(8), try evalSource(mem, "2 ** 3"));
    try testing.expectEqual(Value.fromInt(-8), try evalSource(mem, "(-2) ** 3"));
    try testing.expectEqual(Value.fromInt(4), try evalSource(mem, "(-2) ** 2"));
    try testing.expectEqual(Value.fromInt(1), try evalSource(mem, "7 ** 0"));
    try testing.expectEqual(Value.fromInt(1), try evalSource(mem, "0 ** 0"));
    try testing.expectEqual(Value.fromInt(0), try evalSource(mem, "0 ** 5"));
    try testing.expectEqual(Value.fromInt(1000000000000000000), try evalSource(mem, "10 ** 18"));

    // A base of 1 or -1 answers without walking the exponent, which is what keeps
    // a huge one from spinning.
    try testing.expectEqual(Value.fromInt(1), try evalSource(mem, "1 ** (1 << 40)"));
    try testing.expectEqual(Value.fromInt(1), try evalSource(mem, "(-1) ** (1 << 40)"));
    try testing.expectEqual(Value.fromInt(-1), try evalSource(mem, "(-1) ** ((1 << 40) + 1)"));

    // A Float exponent promotes the whole operation, as the other operators do.
    try testing.expectEqual(3.0, (try evalSource(mem, "9 ** 0.5")).flonumToDouble());
}

test "** refuses an argument it cannot coerce" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    vm.setRelaxed();

    const out = (try vm.evalString(mem,
        \\ def t
        \\   yield
        \\ rescue TypeError => e
        \\   e.message
        \\ end
        \\ [t { 1.5 ** "x" }, t { 2 ** nil }]
    )).cast(RArray);

    try testing.expectEqualStrings("String can't be coerced into Float", (try out.get(0)).cast(RString).slice());
    try testing.expectEqualStrings("nil can't be coerced into Integer", (try out.get(1)).cast(RString).slice());
}

/// The message of the `TypeError` a failed declared-type check raised, which arrives
/// as a fatal error.
fn declFailure(vm: *Process, mem: std.mem.Allocator, src: []const u8) ![]const u8 {
    const rt = vm.runtime();
    try testing.expectError(error.RubyException, vm.evalString(mem, src));
    try testing.expect(rt.ec().errinfo.classOf() == rt.cFatal);
    const exc = rt.unwrapFatal(rt.ec().errinfo);
    try testing.expect(exc.classOf() == rt.eTypeError);
    return exc.cast(RException).message.cast(RString).slice();
}

test "a method's RBS annotations are checked on entry and on return" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.evalString(mem,
        \\ class Foo
        \\   #: (Integer, ?String?, key: Bar) -> Integer
        \\   def go(x, y = nil, key:) = x + 1
        \\
        \\   # @rbs return: String
        \\   def ret(x)
        \\     [1].each { return x } if x == 0
        \\     return x if x == 1
        \\     x.to_s
        \\   end
        \\ end
        \\ class Bar; end
    );
    try testing.expectEqual(Value.fromInt(2), try vm.evalString(mem, "Foo.new.go(1, key: Bar.new)"));
    try testing.expectEqualStrings("2", (try vm.evalString(mem, "Foo.new.ret(2)")).cast(RString).slice());

    const cases = [_][2][]const u8{
        .{ "Foo.new.go('1', key: Bar.new)", "expected Integer, got String" },
        .{ "Foo.new.go(1, 2, key: Bar.new)", "expected String | nil, got Integer" },
        // `Bar` is looked up when the check runs, so it can be defined after the method.
        .{ "Foo.new.go(1, key: 3)", "expected Bar, got Integer" },
        .{ "Foo.new.ret(1)", "expected String, got Integer" },
        // A block's `return` leaves the method too.
        .{ "Foo.new.ret(0)", "expected String, got Integer" },
    };
    for (cases) |case| try testing.expectEqualStrings(case[1], try declFailure(vm, mem, case[0]));
}

test "overloaded RBS annotations check the overload the call's shape picks" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.evalString(mem,
        \\ class A; end
        \\ class B; end
        \\ class Sub < A; end
        \\ class Foo
        \\   #: () -> Integer
        \\   #: (Integer) -> Array[Integer]
        \\   def first n = nil
        \\     n ? [n] : 1
        \\   end
        \\
        \\   #: (Integer) -> Integer
        \\   #: (String) -> String
        \\   def same x
        \\     x
        \\   end
        \\
        \\   #: (Integer) -> Integer
        \\   #: (String) -> String
        \\   def lies x
        \\     x.is_a?(Integer) ? x.to_s : x.size
        \\   end
        \\
        \\   #: (A) -> Symbol
        \\   #: (B) -> String
        \\   def cls x
        \\     x.is_a?(A) ? :a : "b"
        \\   end
        \\
        \\   #: (Integer, Integer) -> Integer
        \\   #: (String, String) -> String
        \\   def pair a, b
        \\     a
        \\   end
        \\
        \\   #: (Integer) -> Integer
        \\   #: (Integer, key: String) -> String
        \\   def kw a, key: nil
        \\     key ? a.to_s : a
        \\   end
        \\
        \\   #: () -> Integer
        \\   #: (Integer) -> String
        \\   def blk n = nil
        \\     [1].each { return(n ? n.to_s.to_sym : 1) }
        \\   end
        \\ end
    );
    try testing.expectEqualStrings("[1, [2], 3, \"s\", 1, :a, \"b\", 1, \"a\", 1, \"1\"]", (try vm.evalString(mem,
        \\ f = Foo.new
        \\ [f.first, f.first(2), f.same(3), f.same('s'), f.blk, f.cls(Sub.new), f.cls(B.new), f.pair(1, 2), f.pair('a', 'b'), f.kw(1), f.kw(1, key: 'k')].inspect
    )).cast(RString).slice());

    const cases = [_][2][]const u8{
        .{ "Foo.new.first('2')", "expected Integer, got String" },
        .{ "Foo.new.same(:x)", "expected Integer | String, got Symbol" },
        // Each overload's own return type, for the overload the argument picked.
        .{ "Foo.new.lies(1)", "expected Integer, got String" },
        .{ "Foo.new.lies('s')", "expected String, got Integer" },
        .{ "Foo.new.cls(1)", "expected A, got Integer" },
        // Each argument passes some overload, but no one overload takes both.
        .{ "Foo.new.pair(1, 'b')", "expected Integer, got String" },
        .{ "Foo.new.kw(1, key: 2)", "expected String, got Integer" },
        // A block returning from its method checks the overload the call picked.
        .{ "Foo.new.blk(1)", "expected String, got Symbol" },
    };
    for (cases) |case| try testing.expectEqualStrings(case[1], try declFailure(vm, mem, case[0]));
}

test "a write to a declared ivar is checked by the store, wherever it is written from" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.evalString(mem,
        \\ class StoreAcct; end
        \\ class StoreSavings < StoreAcct; end
        \\ module StoreNamed
        \\   #: String
        \\   attr_accessor :name
        \\ end
        \\ class StoreParent
        \\   include StoreNamed
        \\   #: Integer
        \\   attr_accessor :age
        \\   #: StoreAcct?
        \\   attr_accessor :acct
        \\ end
        \\ class StoreKid < StoreParent
        \\   def age! v
        \\     @age = v
        \\   end
        \\   def acct! v
        \\     @acct = v
        \\   end
        \\ end
        \\ class StoreLate; end
        \\ $early = StoreLate.new
        \\ class StoreLate
        \\   #: Integer
        \\   attr_accessor :n
        \\ end
    );
    try testing.expectEqualStrings("[3, 4, true, nil, \"x\", :unchecked]", (try vm.evalString(mem,
        \\ k = StoreKid.new
        \\ k.age! 3
        \\ first = k.age
        \\ k.age! 4
        \\ k.acct! StoreSavings.new
        \\ had = k.acct.is_a?(StoreAcct)
        \\ k.acct! nil
        \\ k.name = "x"
        \\ # Allocated before the declaration, so its shape doesn't carry it.
        \\ $early.n = :unchecked
        \\ [first, k.age, had, k.acct, k.name, $early.n].inspect
    )).cast(RString).slice());

    const cases = [_][2][]const u8{
        .{ "StoreKid.new.age! '3'", "expected Integer, got String" },
        .{ "k = StoreKid.new; k.age! 1; k.age! nil", "expected Integer, got nil" },
        .{ "StoreKid.new.acct! 5", "expected StoreAcct | nil, got Integer" },
        .{ "StoreKid.new.name = :x", "expected String, got Symbol" },
        .{ "StoreKid.new.instance_variable_set :@age, 'x'", "expected Integer, got String" },
        .{ "StoreLate.new.n = :x", "expected Integer, got Symbol" },
    };
    for (cases) |case| try testing.expectEqualStrings(case[1], try declFailure(vm, mem, case[0]));
}

test "each overload compiles a body that knows its own types" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    const rt = vm.runtime();

    // The `()` copy has `n = nil`, so it always returns `[nil]`.
    try testing.expectError(error.RubyException, vm.evalString(mem,
        \\ #: () -> Integer
        \\ #: (Integer) -> Array[Integer]
        \\ def swapped n = nil
        \\   n ? 1 : [n]
        \\ end
    ));
    try testing.expect(rt.ec().errinfo.classOf() == rt.eTypeError);
    try testing.expect(std.mem.endsWith(u8, rt.ec().errinfo.cast(RException).message.cast(RString).slice(), "expected Integer, got Array"));

    // Every copy shares a flip-flop's state slot, which each call starts off.
    try testing.expectEqualStrings("[[1, 2], [3, 4], [\"a\", \"b\"]]", (try vm.evalString(mem,
        \\ #: (Integer) -> Array[Integer]
        \\ #: (String) -> Array[String]
        \\ def ff x
        \\   r = []
        \\   [x, x.succ, x.succ.succ].each { |e| r << e if (e == x)..(e == x.succ) }
        \\   r
        \\ end
        \\ [ff(1), ff(3), ff('a')].inspect
    )).cast(RString).slice());
}

test "a failed declared-type check can't be rescued, but every ensure runs" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const message = try declFailure(vm, mem,
        \\ #: (Integer) -> Integer
        \\ def f(x) = x
        \\ $log = []
        \\ begin
        \\   begin
        \\     f("no")
        \\   rescue TypeError, Exception, Object
        \\     $log << :rescued
        \\   ensure
        \\     $log << :inner
        \\   end
        \\ rescue
        \\   $log << :rescued
        \\ ensure
        \\   $log << :outer
        \\ end
    );
    try testing.expectEqualStrings("expected Integer, got String", message);
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "$log == [:inner, :outer]"));

    // `rescue Object` still takes an ordinary exception, and still lets a leave through.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ def h = begin; [1].each { return :ret }; rescue Object; :bad; end
        \\ (begin; raise "x"; rescue Object => e; e.class; end) == RuntimeError && h == :ret
    ));
}

test "an annotation's class names resolve the way the method body's would" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ module A
        \\   class B; end
        \\   class C
        \\     #: (B, ::A::B) -> Symbol
        \\     def m(x, y) = :ok
        \\   end
        \\ end
        \\ A::C.new.m(A::B.new, A::B.new) == :ok
    ));
}

test "simple block calls handle procs, lambdas, autosplat, yield, and leaf blocks" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\# frozen_string_literal: true
        \\class Host
        \\  def make_self_proc = proc { self }
        \\  def run_yield
        \\    [yield, yield(1), yield(1, 2)]
        \\  end
        \\end
        \\h = Host.new
        \\p0 = proc {}
        \\p_int = proc { 42 }
        \\p_str = proc { "ok" }
        \\p_self = h.make_self_proc
        \\p1 = proc { |x| x }
        \\p2 = proc { |a, b| [a, b] }
        \\p_blk = proc { |&b| b.call }
        \\l1 = ->(x) { x }
        \\l2 = ->(a, b) { a + b }
        \\bad_l1 = begin; l1.call; rescue ArgumentError; :arg; end
        \\bad_l2 = begin; l2.call(1, 2, 3); rescue ArgumentError; :arg; end
        \\sum = 0
        \\{ a: 1, b: 2 }.each { |k, v| sum += v }
        \\pairs = []
        \\{ a: 1, b: 2 }.each { |pair| pairs << pair }
        \\p0.call.nil? && p0.call(1, 2).nil? &&
        \\  p_int.call == 42 && p_str.call == "ok" && p_self.call.equal?(h) &&
        \\  p1.call(7) == 7 && p1.call([1, 2]) == [1, 2] && p1.call.nil? && p1.call(8, 9) == 8 &&
        \\  p2.call(1, 2) == [1, 2] && p2.call(1, 2, 3) == [1, 2] &&
        \\  p2.call(1) == [1, nil] && p2.call([3, 4]) == [3, 4] &&
        \\  p_blk.call { :hi } == :hi &&
        \\  l1.call(5) == 5 && l2.call(2, 3) == 5 &&
        \\  bad_l1 == :arg && bad_l2 == :arg &&
        \\  h.run_yield { |x| x } == [nil, 1, 1] &&
        \\  h.run_yield { :c } == [:c, :c, :c] &&
        \\  sum == 3 && pairs == [[:a, 1], [:b, 2]]
    ));
}

test "leaf methods return constants, self, or params without entering a frame and still check arity and side effects" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\# frozen_string_literal: true
        \\class Leaf
        \\  def f0; end
        \\  def f2 a, b; end
        \\  def fopt a = 1; end
        \\  def frest *a; end
        \\  def fmix a, *r, b; end
        \\  def fside a = ($leaf_side = true); end
        \\  #: (Integer) -> void
        \\  def ftyped a; end
        \\  def f_true; true; end
        \\  def f_false; false; end
        \\  def f_int; 42; end
        \\  def f_flt; 1.5; end
        \\  def f_hflt; 1.0e300; end
        \\  def f_sym; :ok; end
        \\  def f_str; "frozen"; end
        \\  def f_self; self; end
        \\  def f_id x; x; end
        \\  def f_snd a, b, *r; b; end
        \\end
        \\n = Leaf.new
        \\$leaf_side = false
        \\n.fside
        \\GC.start
        \\bad0 = begin; n.f0(1); rescue ArgumentError; :arg; end
        \\bad2_lo = begin; n.f2(1); rescue ArgumentError; :arg; end
        \\bad2_hi = begin; n.f2(1, 2, 3); rescue ArgumentError; :arg; end
        \\badopt = begin; n.fopt(1, 2); rescue ArgumentError; :arg; end
        \\badmix = begin; n.fmix(1); rescue ArgumentError; :arg; end
        \\badkw = begin; n.f0(k: 1); rescue ArgumentError; :arg; end
        \\badinit = begin; Object.new(1); rescue ArgumentError; :arg; end
        \\n.f0.nil? && n.f2(1, 2).nil? && n.f2(*[1, 2]).nil? &&
        \\  n.fopt.nil? && n.fopt(1).nil? && n.fopt(k: 1).nil? &&
        \\  n.frest.nil? && n.frest(1, 2, 3).nil? &&
        \\  n.fmix(1, 2).nil? && n.fmix(1, 2, 3, 4).nil? &&
        \\  n.ftyped(1).nil? && $leaf_side &&
        \\  n.f_true == true && n.f_false == false &&
        \\  n.f_int == 42 && n.f_flt == 1.5 && n.f_hflt == 1.0e300 &&
        \\  n.f_sym == :ok && n.f_str == "frozen" && n.f_str.frozen? &&
        \\  n.f_self.equal?(n) && n.f_id(99) == 99 && n.f_snd(1, :two, 3, 4) == :two &&
        \\  bad0 == :arg && bad2_lo == :arg && bad2_hi == :arg &&
        \\  badopt == :arg && badmix == :arg && badkw == :arg &&
        \\  badinit == :arg &&
        \\  BasicObject.private_instance_methods(false).include?(:initialize) &&
        \\  BasicObject.instance_method(:initialize).arity == 0
    ));

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\# frozen_string_literal: false
        \\class Leaf
        \\  def f_mstr; "mutable"; end
        \\end
        \\n = Leaf.new
        \\a = n.f_mstr
        \\b = n.f_mstr
        \\!a.frozen? && !a.equal?(b)
    ));

    const rt = vm.runtime();
    const init_m = rt.findInstanceMethod(rt.cBasicObject, .initialize).?;
    try testing.expectEqual(RMethodDef.LeafKind.constant, init_m.cast(RMethod).body().leaf.kind);
    const leaf_c = rt.lookupConstant("Leaf").?;
    try testing.expectEqual(RMethodDef.LeafKind.constant, rt.findInstanceMethod(leaf_c, try rt.intern("f0")).?.cast(RMethod).body().leaf.kind);
    try testing.expectEqual(RMethodDef.LeafKind.constant, rt.findInstanceMethod(leaf_c, try rt.intern("f2")).?.cast(RMethod).body().leaf.kind);
    try testing.expectEqual(RMethodDef.LeafKind.constant, rt.findInstanceMethod(leaf_c, try rt.intern("fopt")).?.cast(RMethod).body().leaf.kind);
    try testing.expectEqual(RMethodDef.LeafKind.constant, rt.findInstanceMethod(leaf_c, try rt.intern("frest")).?.cast(RMethod).body().leaf.kind);
    try testing.expectEqual(RMethodDef.LeafKind.constant, rt.findInstanceMethod(leaf_c, try rt.intern("f_true")).?.cast(RMethod).body().leaf.kind);
    try testing.expectEqual(RMethodDef.LeafKind.constant, rt.findInstanceMethod(leaf_c, try rt.intern("f_false")).?.cast(RMethod).body().leaf.kind);
    try testing.expectEqual(RMethodDef.LeafKind.constant, rt.findInstanceMethod(leaf_c, try rt.intern("f_int")).?.cast(RMethod).body().leaf.kind);
    try testing.expectEqual(RMethodDef.LeafKind.constant, rt.findInstanceMethod(leaf_c, try rt.intern("f_flt")).?.cast(RMethod).body().leaf.kind);
    try testing.expectEqual(RMethodDef.LeafKind.constant, rt.findInstanceMethod(leaf_c, try rt.intern("f_hflt")).?.cast(RMethod).body().leaf.kind);
    try testing.expectEqual(RMethodDef.LeafKind.constant, rt.findInstanceMethod(leaf_c, try rt.intern("f_sym")).?.cast(RMethod).body().leaf.kind);
    try testing.expectEqual(RMethodDef.LeafKind.constant, rt.findInstanceMethod(leaf_c, try rt.intern("f_str")).?.cast(RMethod).body().leaf.kind);
    try testing.expectEqual(RMethodDef.LeafKind.self_, rt.findInstanceMethod(leaf_c, try rt.intern("f_self")).?.cast(RMethod).body().leaf.kind);
    try testing.expectEqual(RMethodDef.LeafKind.param, rt.findInstanceMethod(leaf_c, try rt.intern("f_id")).?.cast(RMethod).body().leaf.kind);
    try testing.expectEqual(RMethodDef.LeafKind.param, rt.findInstanceMethod(leaf_c, try rt.intern("f_snd")).?.cast(RMethod).body().leaf.kind);
    try testing.expectEqual(RMethodDef.LeafKind.none, rt.findInstanceMethod(leaf_c, try rt.intern("f_mstr")).?.cast(RMethod).body().leaf.kind);
    try testing.expectEqual(RMethodDef.LeafKind.none, rt.findInstanceMethod(leaf_c, try rt.intern("fmix")).?.cast(RMethod).body().leaf.kind);
    try testing.expectEqual(RMethodDef.LeafKind.none, rt.findInstanceMethod(leaf_c, try rt.intern("fside")).?.cast(RMethod).body().leaf.kind);
    try testing.expectEqual(RMethodDef.LeafKind.none, rt.findInstanceMethod(leaf_c, try rt.intern("ftyped")).?.cast(RMethod).body().leaf.kind);
}

test "new skips Class#new only when it is the builtin one" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\class Foo
        \\  attr_reader :args
        \\  def initialize(*a, k: 0, &b) = @args = [a, k, b&.call]
        \\end
        \\class Single
        \\  private_class_method :new
        \\  def self.make = new
        \\end
        \\class Custom
        \\  def self.new(*) = :custom
        \\end
        \\private_new = begin; Single.new; rescue NoMethodError; :private; end
        \\Foo.new(1, *[2], k: 3) { 4 }.args == [[1, 2], 3, 4] &&
        \\  Foo.new(1, *[2], k: 3).args == [[1, 2], 3, nil] &&
        \\  Class.new { def initialize = yield }.new { break 42 } == 42 &&
        \\  Single.make.class == Single && private_new == :private &&
        \\  Custom.new(1) == :custom && Struct.new(:x).new(5).x == 5 &&
        \\  Class.new(Foo).new.args == [[], 0, nil]
    ));
}

test "new binds the type arguments a #: names before initialize runs" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\#: [K, V]
        \\class Pair
        \\  #: (K, V) -> void
        \\  def initialize(key, value)
        \\    @key = key
        \\    @value = value
        \\  end
        \\end
        \\class Account; end
        \\
        \\def args_of(obj)
        \\  args = []
        \\  n = RubyVM::Shape.find_by_id(RubyVM::Shape.of(obj).bound_types)
        \\  while n&.bound_type
        \\    args.unshift(n.bound_type)
        \\    n = n.parent
        \\  end
        \\  args
        \\end
        \\
        \\pair = Pair.new(:id, Account.new) #: Pair[Symbol, Account?]
        \\class Holder
        \\  def initialize
        \\    @pair = Pair.new(:k, nil) #: Pair[Symbol, Account?]
        \\  end
        \\  attr_reader :pair
        \\end
        \\PAIR = Pair.new(:a, nil) #: Pair[Symbol, Account?]
        \\other = Pair.new(1, 2) #: Pair[Integer, untyped]
        \\shape = RubyVM::Shape.of(pair)
        \\GC.start
        \\[args_of(pair), RubyVM::Shape.of(pair).field_count,
        \\ [pair.dup, Holder.new.pair, PAIR].map { |o| RubyVM::Shape.of(o).bound_types == shape.bound_types },
        \\ RubyVM::Shape.of(other).bound_types == shape.bound_types,
        \\ RubyVM::Shape.of(Pair.new(1, 2)).bound_types].inspect
    );
    try testing.expectEqualStrings("[[[:symbol], [Account, :nil]], 2, [true, true, true], false, nil]", out.cast(RString).slice());

    const count = try vm.expectRaises(mem, vm.eTypeError(), "x = Pair.new(1, 2) #: Pair[Integer]");
    try testing.expectEqualStrings("wrong number of type arguments for Pair (given 1, expected 2)", count.getMessage().?.slice());
    const plain = try vm.expectRaises(mem, vm.eTypeError(), "class Plain; end; x = Plain.new #: Plain[Integer]");
    try testing.expectEqualStrings("Plain takes no type arguments", plain.getMessage().?.slice());
    const many = try vm.expectRaises(mem, vm.eTypeError(), "#: [A, B, C, D, E, F, G, H, I, J, K, L, M, N, O, P, Q]\nclass Many; end");
    try testing.expectEqualStrings("Many has 17 type parameters, and the most a class can have is 16", many.getMessage().?.slice());
    const own = try vm.expectRaises(mem, vm.eTypeError(), "class Own; def self.new(*) = :own; end; x = Own.new #: Own[Integer]");
    try testing.expectEqualStrings("can't bind type arguments: Own defines its own `new`", own.getMessage().?.slice());
    const other = try vm.expectRaises(mem, vm.eTypeError(), "x = Pair.new(1, 2) #: Account[Integer, String]");
    try testing.expect(std.mem.endsWith(u8, other.getMessage().?.slice(), "`#: Account[...]` names a class other than `Pair`"));
}

test "an Array bound with a type argument checks what is stored in it" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqualStrings("[[5, 4, 6], [\"a\"], [nil, 1, nil], [1, \"s\"], [1, \"s\", :t]]", (try vm.evalString(mem,
        \\$ints = [] #: Array[Integer]
        \\$ints << 123
        \\$ints.push 4, 6
        \\$ints[0] = 5
        \\$strs = Array.new #: Array[String]
        \\$strs << "a"
        \\$nilable = [nil, 1] #: Array[Integer?]
        \\$nilable << nil
        \\$any = [] #: Array[untyped]
        \\$any << 1 << "s"
        \\$plain = [1, "s"]
        \\$plain << :t
        \\class Stack < Array; end
        \\$stack = Stack.new #: Stack[Integer]
        \\[$ints, $strs, $nilable, $any, $plain].inspect
    )).cast(RString).slice());

    const bad = [_][]const u8{
        "$ints << 'x'",
        "$ints.push 1, 'x'",
        "$ints[1] = 'x'",
        "$ints.dup << 'x'",
        "$ints.clone << 'x'",
        "$stack << 'x'",
        "[1, 'x'] #: Array[Integer]",
        "[*$plain] #: Array[Integer]",
        "[0, *$plain] #: Array[Integer]",
    };
    for (bad) |src| try testing.expectEqualStrings("expected Integer, got String", try declFailure(vm, mem, src));
    try testing.expectEqualStrings("expected String, got Integer", try declFailure(vm, mem, "$strs << 1"));
    try testing.expectEqualStrings("expected Integer | nil, got String", try declFailure(vm, mem, "$nilable << 'x'"));

    // A splat makes a new Array, whatever it was given.
    try testing.expectEqualStrings("[Array, Array, Stack]", (try vm.evalString(mem, "[[*$stack].class, [*$ints].class, $stack.dup.class].inspect")).cast(RString).slice());
    try testing.expectEqualStrings("[\"a\", 1]", (try vm.evalString(mem, "[*$strs, 1].inspect")).cast(RString).slice());
}

test "a Hash bound with type arguments checks the keys and values stored in it" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqualStrings("[{a: 2, b: 3, c: 4}, {\"x\" => 1}, 0, {a: 2, b: 3, c: 4}, {1 => \"x\", nil => 2.0}]", (try vm.evalString(mem,
        \\$h = {} #: Hash[Symbol, Integer]
        \\$h[:a] = 1
        \\$h.store :b, 2
        \\$h.merge!(c: 3)
        \\$h.transform_values! { |v| v + 1 }
        \\$counts = Hash.new(0) #: Hash[String, Integer]
        \\$counts["x"] += 1
        \\$plain = { 1 => "x" }
        \\$plain[nil] = 2.0
        \\$lit = { a: 1, **$h } #: Hash[Symbol, Integer]
        \\[$h, $counts, $counts["nope"], $lit, $plain].inspect
    )).cast(RString).slice());

    const bad_key = [_][]const u8{
        "$h['s'] = 1",
        "$h.update('s' => 1)",
        "$h.dup.replace('s' => 1)",
        "{ 's' => 1 } #: Hash[Symbol, Integer]",
    };
    for (bad_key) |src| try testing.expectEqualStrings("expected Symbol, got String", try declFailure(vm, mem, src));
    try testing.expectEqualStrings("expected Symbol, got Integer", try declFailure(vm, mem, "{ **$plain } #: Hash[Symbol, Integer]"));
    try testing.expectEqualStrings("expected String, got Symbol", try declFailure(vm, mem, "$counts[:s] += 1"));

    const bad_value = [_][]const u8{
        "$h[:s] = 'v'",
        "$h.store :s, 'v'",
        "$h.merge!(s: 'v')",
        "$h.transform_values!(&:to_s)",
        "$h.dup[:s] = 'v'",
        "$h.clone[:s] = 'v'",
        "$h.dup.replace(s: 'v')",
        "{ s: 'v' } #: Hash[Symbol, Integer]",
        "Hash.new('v') #: Hash[Symbol, Integer]",
        "$h.dup.default = 'v'",
        "d = Hash.new #: Hash[Symbol, Integer]\nd.default_proc = proc { |hash, k| hash[k] = 'v' }\nd[:q]",
    };
    for (bad_value) |src| try testing.expectEqualStrings("expected Integer, got String", try declFailure(vm, mem, src));

    // A merge that doesn't fit returns an unbound Hash; one that fits stays bound.
    try testing.expectEqualStrings("{a: 2, b: 3, c: 4, s: \"v\", 1 => 2}", (try vm.evalString(mem, "m = $h.merge(s: 'v'); m[1] = 2; m.inspect")).cast(RString).slice());
    try testing.expectEqualStrings("expected Integer, got String", try declFailure(vm, mem, "$h.merge(s: 1)[:t] = 'v'"));

    const e = try vm.expectRaises(mem, vm.eTypeError(), "$h.instance_variable_set :@x, 1");
    try testing.expectEqualStrings("can't set instance variables on Hash bound with type arguments", e.getMessage().?.slice());

    // Keyword arguments gather into a new Hash, which nothing binds.
    try testing.expectEqualStrings("{a: \"x\", 1 => 2}", (try vm.evalString(mem, "def kw(**o) = o\no = kw(a: 'x'); o[1] = 2; o.inspect")).cast(RString).slice());
}

test "an Array bound with a type argument checks every way of storing into it" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqualStrings("[[4, 5], [1, nil, nil, 2], [\"s\", 2.0, 1, nil, :a]]", (try vm.evalString(mem,
        \\def ints
        \\  x = [1, 2, 3] #: Array[Integer]
        \\  x
        \\end
        \\x = ints
        \\x.unshift 0
        \\x.insert 2, 9
        \\x.concat [7]
        \\x.fill 5, 0, 1
        \\x[1, 2] = [8, 8, 8]
        \\x.map! { |v| v + 1 }
        \\x.replace [5, 4]
        \\x.sort!
        \\n = [1] #: Array[Integer?]
        \\n[3] = 2
        \\plain = [1]
        \\plain.unshift "s"
        \\plain[3, 0] = [:a]
        \\plain.insert 1, 2.0
        \\[x, n, plain].inspect
    )).cast(RString).slice());

    const bad = [_][]const u8{
        "ints.unshift 's'",
        "ints.prepend 0, 's'",
        "ints.insert 1, 's'",
        "ints.concat ['s']",
        "ints.replace ['s']",
        "ints.fill 's'",
        "ints.fill { 's' }",
        "ints[0, 1] = ['s']",
        "ints[0, 1] = 's'",
        "ints.map!(&:to_s)",
    };
    for (bad) |src| try testing.expectEqualStrings("expected Integer, got String", try declFailure(vm, mem, src));

    // Storing past the end pads with nil, which has to fit too.
    try testing.expectEqualStrings("expected Integer, got nil", try declFailure(vm, mem, "ints[9] = 1"));
    try testing.expectEqualStrings("expected Integer, got nil", try declFailure(vm, mem, "ints[9, 0] = [1]"));
}

test "an Array bound with a type argument takes no instance variables" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.evalString(mem,
        \\class Noted < Array
        \\  def note = @note = 1
        \\end
    );
    const e1 = try vm.expectRaises(mem, vm.eTypeError(),
        \\a = [] #: Array[Integer]
        \\a.instance_variable_set :@x, 1
    );
    try testing.expectEqualStrings("can't set instance variables on Array bound with type arguments", e1.getMessage().?.slice());
    const e2 = try vm.expectRaises(mem, vm.eTypeError(),
        \\n = Noted.new #: Noted[Integer]
        \\n.note
    );
    try testing.expectEqualStrings("can't set instance variables on Noted bound with type arguments", e2.getMessage().?.slice());
    try testing.expectEqual(Value.fromInt(1), try vm.evalString(mem, "Noted.new.note"));
}

test "a `#:` after a `new` binds type arguments wherever the call is written" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.evalString(mem,
        \\#: [E]
        \\class Bin
        \\  attr_accessor :other
        \\  #: (E) -> void
        \\  def put(v) = @v = v
        \\
        \\  @@shared = Bin.new #: Bin[Integer]
        \\  def self.shared = @@shared
        \\  def self.made
        \\    return Bin.new #: Bin[Integer]
        \\  end
        \\  def self.last = Bin.new #: Bin[Integer]
        \\end
        \\def pass(v) = v
        \\$global = Bin.new #: Bin[Integer]
        \\$memo = nil
        \\$memo ||= Bin.new #: Bin[Integer]
        \\local = nil
        \\local ||= Bin.new #: Bin[Integer]
        \\$local = local
        \\$holder = Bin.new
        \\$holder.other = Bin.new #: Bin[Integer]
        \\$hash = {}
        \\$hash[:k] = Bin.new #: Bin[Integer]
        \\$arg = pass Bin.new #: Bin[Integer]
        \\$unbound = pass(Bin.new) #: Bin[Integer]
    );
    const bound = [_][]const u8{ "$global", "$memo", "$local", "Bin.shared", "Bin.made", "Bin.last", "$holder.other", "$hash[:k]", "$arg" };
    for (bound) |recv| {
        const src = try std.fmt.allocPrint(mem, "{s}.put 1; {s}.put 'x'", .{ recv, recv });
        defer mem.free(src);
        try testing.expectEqualStrings("expected Integer, got String", try declFailure(vm, mem, src));
    }
    // The comment follows `pass(...)`, not the `new`.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "$unbound.put 'x'; true"));
}

test "a bound object's type arguments check its parameters, returns and ivars" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\#: [K, V]
        \\class Pair
        \\  #: K
        \\  attr_accessor :key
        \\
        \\  #: (K, V?) -> void
        \\  def initialize(key, value)
        \\    @key = key
        \\    @value = value #: V?
        \\  end
        \\
        \\  #: (V) -> void
        \\  def value=(v)
        \\    @value = v
        \\  end
        \\
        \\  #: () -> V
        \\  def bogus = 42
        \\end
        \\class Account; end
        \\class Savings < Account; end
        \\
        \\PAIR = Pair.new(:id, nil) #: Pair[Symbol, Account]
        \\GC.start
        \\PAIR.value = Savings.new
        \\ANY = Pair.new("x", 1)
        \\ANY.value = "s"
        \\ANY.key = 3
        \\SORTED = Pair.new(:id, nil) #: Pair[Symbol, Comparable]
        \\SORTED.value = 1
        \\ANY.bogus == 42
    ));
    try testing.expectEqualStrings("expected Account, got String", try declFailure(vm, mem, "PAIR.value = 'nope'"));
    try testing.expectEqualStrings("expected Symbol, got String", try declFailure(vm, mem, "x = Pair.new('id', nil) #: Pair[Symbol, Account]"));
    try testing.expectEqualStrings("expected Symbol, got Integer", try declFailure(vm, mem, "PAIR.key = 1"));
    try testing.expectEqualStrings("expected Account | nil, got Integer", try declFailure(vm, mem, "PAIR.instance_variable_set(:@value, 3)"));
    try testing.expectEqualStrings("expected Account, got Integer", try declFailure(vm, mem, "PAIR.bogus"));
    try testing.expectEqualStrings("expected Comparable, got Array", try declFailure(vm, mem, "SORTED.value = []"));
}

test "subclasses share their parent's type parameters, and bindings meet bounds and fixed types" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\#: [E]
        \\class Box
        \\  #: (E) -> void
        \\  def initialize(v) = @v = v
        \\  #: (E) -> void
        \\  def put(v) = @v = v
        \\end
        \\class SubBox < Box; end
        \\#: [E, F]
        \\class Wide < Box
        \\  #: (E, F) -> void
        \\  def initialize(v, f)
        \\    super(v)
        \\    @f = f #: F
        \\  end
        \\end
        \\#: [N < Numeric]
        \\class Num
        \\  #: (N) -> void
        \\  def initialize(n) = @n = n
        \\end
        \\#: [T > Integer]
        \\class Holder
        \\  #: (T) -> void
        \\  def initialize(t) = @t = t
        \\end
        \\#: [K, V = Integer]
        \\class Counted
        \\  #: (K, V) -> void
        \\  def initialize(k, v)
        \\    @k = k
        \\    @v = v
        \\  end
        \\  #: (V) -> void
        \\  def bump(v) = @v = v
        \\end
        \\
        \\SUB = SubBox.new(1) #: SubBox[Integer]
        \\WIDE = Wide.new(1, :a) #: Wide[Integer, Symbol]
        \\FLOAT = Num.new(1.5) #: Num[Float]
        \\WIDER = Holder.new(1) #: Holder[Numeric]
        \\SHORT = Counted.new(:a, 1) #: Counted[Symbol]
        \\FULL = Counted.new(:a, 2) #: Counted[Symbol, Integer]
        \\LOOSE = Counted.new("anything", 3)
        \\GC.start
        \\SUB.put(2)
        \\WIDE.put(3)
        \\SHORT.bump(5)
        \\true
    ));
    try testing.expectEqualStrings("expected Integer, got String", try declFailure(vm, mem, "SUB.put('x')"));
    try testing.expectEqualStrings("expected Integer, got String", try declFailure(vm, mem, "WIDE.put('x')"));
    try testing.expectEqualStrings("expected Integer, got String", try declFailure(vm, mem, "LOOSE.bump('s')"));

    const cases = [_]struct { src: []const u8, message: []const u8 }{
        .{ .src = "#: [F]\nclass Bad < Box; end", .message = "Bad's type parameters [F] don't start with Box's [E]" },
        .{ .src = "x = Num.new('s') #: Num[String]", .message = "Num's N must be < Numeric, not String" },
        .{ .src = "x = Holder.new(1) #: Holder[String]", .message = "Holder's T must be > Integer, not String" },
        .{ .src = "x = Counted.new(:a, 1) #: Counted[Symbol, String]", .message = "Counted's V is fixed to Integer, not String" },
        .{ .src = "x = Counted.new(:a, 1) #: Counted[Symbol, Integer, Integer]", .message = "wrong number of type arguments for Counted (given 3, expected 1..2)" },
    };
    for (cases) |case| {
        const e = try vm.expectRaises(mem, vm.eTypeError(), case.src);
        try testing.expectEqualStrings(case.message, e.getMessage().?.slice());
    }
}

test "an unbound generic object's type parameters take anything" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\#: [E, F]
        \\class Box
        \\  #: E
        \\  attr_accessor :value
        \\
        \\  #: (E, F) -> void
        \\  def initialize(value, other)
        \\    @value = value
        \\    @other = other #: F
        \\  end
        \\
        \\  #: () -> E?
        \\  def get = @value
        \\end
        \\
        \\#: [E, F]
        \\class Box; end
        \\
        \\b = Box.new("s", :sym)
        \\b.value = 1
        \\b.get == 1
    ));

    const e = try vm.expectRaises(mem, vm.eTypeError(),
        \\#: [F]
        \\class Box; end
    );
    try testing.expectEqualStrings("Box already has type parameters [E, F], not [F]", e.getMessage().?.slice());
}

test "a declared type failing in an attr_writer points at the caller" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqualStrings("expected String, got Integer", try declFailure(vm, mem,
        \\class Person
        \\  #: String
        \\  attr_accessor :name
        \\end
        \\
        \\Person.new.name = 123
    ));
    const rt = vm.runtime();
    const frames = rt.unwrapFatal(rt.ec().errinfo).cast(RException).backtrace.cast(ArrayBuffer).slice();
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try RException.writeFrame(&w, &rt.shared.symbols, frames[0], frames[1], frames[3]);
    try testing.expect(std.mem.endsWith(u8, w.buffered(), ":6:in '<main>'"));
}

test "declared instance variable types are checked on writes and across GC" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ module M
        \\   class Bar; end
        \\ end
        \\ class Foo
        \\   #: String?
        \\   attr_reader :s
        \\
        \\   def initialize(n, b)
        \\     @n = n #: Integer
        \\     @b = b #: M::Bar
        \\   end
        \\
        \\   def bump
        \\     @n += 1
        \\   end
        \\
        \\   def set_s(v)
        \\     @s ||= v
        \\   end
        \\
        \\   def set_s_and(v)
        \\     @s &&= v
        \\   end
        \\
        \\   def bad_n(x)
        \\     @n = x
        \\   end
        \\
        \\   def bad_b(x)
        \\     @b = x
        \\   end
        \\
        \\   def read_n
        \\     @n
        \\   end
        \\
        \\   def read_s
        \\     @s
        \\   end
        \\ end
        \\ class SubFoo < Foo; end
        \\
        \\ f = Foo.new(1, M::Bar.new)
        \\ f.read_s.nil? && f.bump == 2 && f.set_s("hi") == "hi" && f.set_s_and("bye") == "bye"
    ));

    try testing.expectEqualStrings("expected Integer, got String", try declFailure(vm, mem, "Foo.new('no', M::Bar.new)"));
    try testing.expectEqualStrings("expected Integer, got nil", try declFailure(vm, mem, "Foo.allocate.read_n"));
    try testing.expectEqualStrings("expected Integer, got String", try declFailure(vm, mem, "Foo.new(1, M::Bar.new).bad_n('no')"));
    try testing.expectEqualStrings("expected M::Bar, got Integer", try declFailure(vm, mem, "Foo.new(1, M::Bar.new).bad_b(42)"));

    // Runtime enforcement via instance_variable_set, subclasses, and surviving GC.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "GC.start; Foo.new(1, M::Bar.new).instance_variable_set(:@n, 99) == 99"));
    try testing.expectEqualStrings("expected Integer, got String", try declFailure(vm, mem, "Foo.new(1, M::Bar.new).instance_variable_set(:@n, 'bad')"));
    try testing.expectEqualStrings("expected Integer, got String", try declFailure(vm, mem, "SubFoo.new(1, M::Bar.new).instance_variable_set(:@n, 'bad')"));
    try testing.expectEqualStrings("expected M::Bar, got String", try declFailure(vm, mem, "SubFoo.new(1, M::Bar.new).instance_variable_set(:@b, 'bad')"));
}

test "ZRuby::Types is absent unless debug_types is enabled, and RMethodType survives GC" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    if (!build_options.debug_types) {
        try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "!defined?(ZRuby::Types)"));
    }

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ class MT
        \\   # @final
        \\   #: (Integer) -> String
        \\   def go(n) = n.to_s
        \\ end
        \\ GC.start
        \\ MT.new.go(1) == "1"
    ));
}

test "ZRuby::Types.of introspects ivar and method types in debug builds" {
    if (!build_options.debug_types) return error.SkipZigTest;

    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ module M
        \\   class Bar; end
        \\ end
        \\ class Foo
        \\   #: Integer
        \\   attr_writer :n
        \\   #: String?
        \\   attr_writer :s
        \\   #: M::Bar
        \\   attr_writer :b
        \\
        \\   # @final
        \\   #: (Integer, ?String) -> M::Bar
        \\   def go(n, s = "x")
        \\     @n = n
        \\     @s = s
        \\     @b = M::Bar.new
        \\   end
        \\
        \\   def untyped_m
        \\   end
        \\ end
        \\ GC.start
        \\ info = ZRuby::Types.of(Foo)
        \\ info[:ivars] == { :@n => "Integer", :@s => "String | nil", :@b => "M::Bar" } &&
        \\   info[:methods] == { :go => "@final (n: Integer, s: String) -> M::Bar" } &&
        \\   ZRuby::Types.of(Foo.instance_method(:go)) == "@final (n: Integer, s: String) -> M::Bar" &&
        \\   ZRuby::Types.of(Foo.new.method(:go)) == "@final (n: Integer, s: String) -> M::Bar" &&
        \\   ZRuby::Types.of(Foo.instance_method(:untyped_m)).nil?
    ));
}

test "ZRuby::Types.of reports each alias's own lock" {
    if (!build_options.debug_types) return error.SkipZigTest;

    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ class A
        \\   # @final
        \\   #: (Integer) -> Integer
        \\   def fin(n) = n
        \\
        \\   alias copy_fin fin
        \\
        \\   #: (Integer) -> Integer
        \\   def typed(n) = n
        \\
        \\   # @frozen
        \\   alias fro_typed typed
        \\
        \\   def untyped = 1
        \\
        \\   # @frozen
        \\   alias fro_untyped untyped
        \\
        \\   # @final
        \\   def untyped_fin = 2
        \\
        \\   alias copy_untyped_fin untyped_fin
        \\ end
        \\ ZRuby::Types.of(A.instance_method(:fin)) == "@final (n: Integer) -> Integer" &&
        \\   ZRuby::Types.of(A.instance_method(:copy_fin)) == "(n: Integer) -> Integer" &&
        \\   ZRuby::Types.of(A.instance_method(:fro_typed)) == "@frozen (n: Integer) -> Integer" &&
        \\   ZRuby::Types.of(A.instance_method(:fro_untyped)) == "@frozen () -> untyped" &&
        \\   ZRuby::Types.of(A.instance_method(:copy_untyped_fin)).nil? &&
        \\   ZRuby::Types.of(A)[:methods] == {
        \\     fin: "@final (n: Integer) -> Integer",
        \\     copy_fin: "(n: Integer) -> Integer",
        \\     typed: "(n: Integer) -> Integer",
        \\     fro_typed: "@frozen (n: Integer) -> Integer",
        \\     fro_untyped: "@frozen () -> untyped",
        \\     untyped_fin: "@final () -> untyped",
        \\   }
    ));
}

test "ZRuby::Types.of an instance returns what its type parameters are bound to" {
    if (!build_options.debug_types) return error.SkipZigTest;

    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\ #: [A, B, C = String]
        \\ class Triple
        \\   def initialize a, b
        \\     @a = a
        \\     @b = b
        \\   end
        \\ end
        \\ class Account; end
        \\ bound = Triple.new(:id, Account.new) #: Triple[Symbol, Account?]
        \\ mixed = Triple.new(1, 2) #: Triple[Account | Integer, untyped]
        \\ GC.start
        \\ [bound, mixed, Triple.new(1, 2), Object.new, 1].map { |o| ZRuby::Types.of(o)[:bound_types] }.inspect
    );
    try testing.expectEqualStrings(
        \\[{A: "Symbol", B: "Account | nil", C: "String"}, {A: "Account | Integer", B: "untyped", C: "String"}, {A: nil, B: nil, C: "String"}, {}, {}]
    , out.cast(RString).slice());
}

test "an ivar assigned from a typed parameter in initialize takes the parameter's type" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const e = try vm.expectRaises(mem, vm.eTypeError(),
        \\ class FromParam
        \\   #: (String) -> void
        \\   def initialize a
        \\     @a = a
        \\     @a = 123
        \\   end
        \\ end
    );
    try testing.expect(std.mem.indexOf(u8, e.getMessage().?.slice(), "expected String, got Integer") != null);

    _ = try vm.evalString(mem,
        \\ #: [A]
        \\ class Held
        \\   #: (A) -> void
        \\   def initialize a
        \\     @a = a
        \\     @a = 123
        \\   end
        \\ end
        \\ class Kw
        \\   #: (?Integer, name: String, ?age: Integer?) -> void
        \\   def initialize n = 1, name:, age: nil
        \\     @n = n
        \\     @name = name
        \\     @age = age
        \\   end
        \\   def n= v
        \\     @n = v
        \\   end
        \\   def name= v
        \\     @name = v
        \\   end
        \\   def age= v
        \\     @age = v
        \\   end
        \\ end
        \\ class KwChild < Kw
        \\   def rename v
        \\     @name = v
        \\   end
        \\ end
        \\ $kw = KwChild.new name: "a"
    );
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "Held.new(1) #: Held[Integer]\ntrue"));
    try testing.expectEqualStrings("expected String, got Integer", try declFailure(vm, mem, "Held.new('x') #: Held[String]"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "$kw.n = 2; $kw.name = 'b'; $kw.age = 3; $kw.age = nil; true"));
    try testing.expectEqualStrings("expected Integer, got String", try declFailure(vm, mem, "$kw.n = 'x'"));
    try testing.expectEqualStrings("expected String, got Symbol", try declFailure(vm, mem, "$kw.name = :x"));
    try testing.expectEqualStrings("expected Integer | nil, got String", try declFailure(vm, mem, "$kw.age = 'x'"));
    try testing.expectEqualStrings("expected String, got Integer", try declFailure(vm, mem, "$kw.rename 1"));
}

test "an ivar takes no type from a parameter unless the write is plain, first and undeclared" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ class Declared
        \\   #: String | Integer
        \\   attr_accessor :a
        \\   #: (String) -> void
        \\   def initialize a
        \\     @a = a
        \\   end
        \\ end
        \\ class Reassigned
        \\   attr_writer :a
        \\   #: (String) -> void
        \\   def initialize a
        \\     a = a.to_sym
        \\     @a = a
        \\   end
        \\ end
        \\ class Nested
        \\   attr_writer :a
        \\   #: (String) -> void
        \\   def initialize a
        \\     @a = a if a
        \\   end
        \\ end
        \\ class Later
        \\   attr_writer :a
        \\   #: (String) -> void
        \\   def initialize a
        \\     @a = nil
        \\     @a = a
        \\   end
        \\ end
        \\ class Overloaded
        \\   attr_writer :a
        \\   #: (String) -> void
        \\   #: (Integer) -> void
        \\   def initialize a
        \\     @a = a
        \\   end
        \\ end
        \\ class Unsigned
        \\   attr_writer :a
        \\   def initialize a
        \\     @a = a
        \\   end
        \\ end
        \\ class Elsewhere
        \\   attr_writer :a
        \\   #: (String) -> void
        \\   def setup a
        \\     @a = a
        \\   end
        \\ end
        \\ [Declared, Reassigned, Nested, Later, Overloaded, Unsigned].each { |c| c.new("x").a = 1 }
        \\ e = Elsewhere.new; e.setup "x"; e.a = 1
        \\ true
    ));
}

test "compile-time type checking rejects static type errors before running" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const e1 = try vm.expectRaises(mem, vm.eTypeError(),
        \\ class Foo
        \\   #: Integer
        \\   attr_reader :n
        \\   def bump
        \\     @n += "hello"
        \\   end
        \\ end
    );
    try testing.expect(std.mem.indexOf(u8, e1.getMessage().?.slice(), "no overload of Integer#+ accepts (String)") != null);

    const e2 = try vm.expectRaises(mem, vm.eTypeError(),
        \\ class Foo
        \\   #: Integer
        \\   attr_reader :n
        \\   def bad
        \\     @n = "hello"
        \\   end
        \\ end
    );
    try testing.expect(std.mem.indexOf(u8, e2.getMessage().?.slice(), "expected Integer, got String") != null);

    const e3 = try vm.expectRaises(mem, vm.eTypeError(),
        \\ #: () -> Integer
        \\ def bad_ret
        \\   "hello"
        \\ end
    );
    try testing.expect(std.mem.indexOf(u8, e3.getMessage().?.slice(), "expected Integer, got String") != null);

    const e4 = try vm.expectRaises(mem, vm.eTypeError(),
        \\ class Twice
        \\   #: Integer
        \\   attr_reader :n
        \\   def initialize
        \\     @n = "s" #: String
        \\   end
        \\ end
    );
    try testing.expect(std.mem.indexOf(u8, e4.getMessage().?.slice(), ":5: `@n` already has a different type, declared on line 2") != null);
}

test "Float#>= compares against Floats and Integers" {
    const mem = testing.allocator;

    try testing.expectEqual(Value.qtrue, try evalSource(mem, "2.0 >= 2.0"));
    try testing.expectEqual(Value.qtrue, try evalSource(mem, "2.5 >= 2.0"));
    try testing.expectEqual(Value.qfalse, try evalSource(mem, "1.5 >= 2.5"));
    try testing.expectEqual(Value.qtrue, try evalSource(mem, "-0.5 >= -1.5"));

    // A Fixnum argument is taken as a double, so an exactly-equal one holds —
    // which `>` alone plus an identity check could not answer.
    try testing.expectEqual(Value.qtrue, try evalSource(mem, "2.0 >= 2"));
    try testing.expectEqual(Value.qtrue, try evalSource(mem, "2.5 >= 2"));
    try testing.expectEqual(Value.qfalse, try evalSource(mem, "2.0 >= 3"));
}

test "Float#>= refuses an argument it cannot coerce" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    vm.setRelaxed();

    const out = (try vm.evalString(mem,
        \\ def t
        \\   yield
        \\ rescue ArgumentError => e
        \\   e.message
        \\ end
        \\ [t { 1.5 >= "x" }, t { 1.5 >= nil }]
    )).cast(RArray);

    // A comparison's failure, as CRuby's `rb_num_coerce_relop` words it.
    try testing.expectEqualStrings("comparison of Float with String failed: coercion was not possible", (try out.get(0)).cast(RString).slice());
    try testing.expectEqualStrings("comparison of Float with nil failed: coercion was not possible", (try out.get(1)).cast(RString).slice());
}

test "Integer#to_f widens to a Float" {
    const mem = testing.allocator;

    try testing.expectEqual(3.0, (try evalSource(mem, "3.to_f")).flonumToDouble());
    try testing.expectEqual(-3.0, (try evalSource(mem, "(-3).to_f")).flonumToDouble());
    try testing.expectEqual(0.0, (try evalSource(mem, "0.to_f")).flonumToDouble());

    // The result is a Float, so it promotes the arithmetic around it...
    try testing.expectEqual(3.5, (try evalSource(mem, "3.to_f + 0.5")).flonumToDouble());
    try testing.expectEqual(0.5, (try evalSource(mem, "1.to_f / 2")).flonumToDouble());

    // ...and the widest Fixnum still lands inside the immediate flonum band.
    const wide = try evalSource(mem, "(1 << 61).to_f");
    try testing.expect(wide.isFlonum());
    try testing.expectEqual(2305843009213693952.0, wide.flonumToDouble());
}

test "Float#to_i truncates toward zero" {
    const mem = testing.allocator;

    try testing.expectEqual(Value.fromInt(3), try evalSource(mem, "3.7.to_i"));
    try testing.expectEqual(Value.fromInt(-3), try evalSource(mem, "-3.7.to_i"));
    try testing.expectEqual(Value.fromInt(0), try evalSource(mem, "0.9.to_i"));
    try testing.expectEqual(Value.fromInt(0), try evalSource(mem, "-0.9.to_i"));
    try testing.expectEqual(Value.fromInt(5), try evalSource(mem, "5.0.to_i"));

    // The result is an Integer, so it answers integer methods.
    try testing.expectEqual(Value.fromInt(4), try evalSource(mem, "3.7.to_i + 1"));
}

test "eval honors negative integer literals and floor division" {
    const mem = testing.allocator;

    try testing.expectEqual(Value.fromInt(-7), try evalSource(mem, "-7"));
    try testing.expectEqual(Value.fromInt(-12), try evalSource(mem, "-3 * 4"));
    // Ruby integer division floors toward negative infinity.
    try testing.expectEqual(Value.fromInt(-4), try evalSource(mem, "-7 / 2"));
    try testing.expectEqual(Value.fromInt(3), try evalSource(mem, "7 / 2"));
}

test "Integer#| ors the bits" {
    const mem = testing.allocator;

    try testing.expectEqual(Value.fromInt(15), try evalSource(mem, "0b1010 | 0b0101"));
    try testing.expectEqual(Value.fromInt(5), try evalSource(mem, "5 | 0"));
    try testing.expectEqual(Value.fromInt(-1), try evalSource(mem, "(-1) | 7"));
    // The shape a UUID builds with: mask, then set the version bits.
    try testing.expectEqual(Value.fromInt(16948), try evalSource(mem, "(0x1234 & 0x0fff) | 0x4000"));
}

test "Integer#<< shifts the other way for a negative width" {
    const mem = testing.allocator;

    try testing.expectEqual(Value.fromInt(8), try evalSource(mem, "1 << 3"));
    try testing.expectEqual(Value.fromInt(-8), try evalSource(mem, "-1 << 3"));
    try testing.expectEqual(Value.fromInt(5), try evalSource(mem, "5 << 0"));

    // CRuby's `rb_fix_lshift` hands a negative width straight to `fix_rshift`,
    // which floors, so `-9 >> 2` is -3 rather than -2.
    try testing.expectEqual(Value.fromInt(0), try evalSource(mem, "1 << -1"));
    try testing.expectEqual(Value.fromInt(2), try evalSource(mem, "8 << -2"));
    try testing.expectEqual(Value.fromInt(-3), try evalSource(mem, "-9 << -2"));

    // Past the width of a Fixnum a right shift is all sign bit.
    try testing.expectEqual(Value.fromInt(0), try evalSource(mem, "8 << -100"));
    try testing.expectEqual(Value.fromInt(-1), try evalSource(mem, "-8 << -100"));

    // Zero shifts to zero at any width, including ones no result could hold.
    try testing.expectEqual(Value.fromInt(0), try evalSource(mem, "0 << 100"));
    try testing.expectEqual(Value.fromInt(0), try evalSource(mem, "0 << -100"));

    // A Float width truncates toward zero, the way `rb_to_int` does.
    try testing.expectEqual(Value.fromInt(2), try evalSource(mem, "1 << 1.9"));
    try testing.expectEqual(Value.fromInt(4), try evalSource(mem, "8 << -1.9"));
}

test "Integer#<< refuses a width it cannot convert" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    vm.setRelaxed();

    const out = (try vm.evalString(mem,
        \\ def t
        \\   yield
        \\ rescue TypeError => e
        \\   e.message
        \\ end
        \\ [t { 1 << nil }, t { 1 << true }, t { 1 << "3" }, t { 0 << nil }]
    )).cast(RArray);

    // `nil`, `true` and `false` are named by value here, not by class — and the
    // width is converted before the receiver is looked at, so `0 <<` raises too.
    try testing.expectEqualStrings("no implicit conversion of nil into Integer", (try out.get(0)).cast(RString).slice());
    try testing.expectEqualStrings("no implicit conversion of true into Integer", (try out.get(1)).cast(RString).slice());
    try testing.expectEqualStrings("no implicit conversion of String into Integer", (try out.get(2)).cast(RString).slice());
    try testing.expectEqualStrings("no implicit conversion of nil into Integer", (try out.get(3)).cast(RString).slice());
}

test "eval groups with parentheses" {
    const mem = testing.allocator;

    // Grouping overrides precedence: without the parens this is 2*3 + 4 = 10.
    try testing.expectEqual(Value.fromInt(14), try evalSource(mem,
        \\ 2 * (3 + 4)
    ));
    // An empty `()` is nil.
    try testing.expectEqual(Value.qnil, try evalSource(mem,
        \\ ()
    ));
}

test "eval takes both arms of an unless" {
    const mem = testing.allocator;

    // Falsey predicate runs the body...
    try testing.expectEqual(Value.fromInt(1), try evalSource(mem,
        \\ unless 3 > 5
        \\   1
        \\ else
        \\   2
        \\ end
    ));
    // ...truthy runs the else clause.
    try testing.expectEqual(Value.fromInt(2), try evalSource(mem,
        \\ unless 3 < 5
        \\   1
        \\ else
        \\   2
        \\ end
    ));
    // Modifier form with no else: a truthy condition skips the assignment.
    try testing.expectEqual(Value.fromInt(5), try evalSource(mem,
        \\ x = 5
        \\ x = 99 unless 1 < 2
        \\ x
    ));
}

test "eval runs the op-assign forms" {
    const mem = testing.allocator;

    // Front-end sugar over the same calls, so mostly this guards the desugaring — except
    // for `/=`, which is the only division anywhere in the VM's tests.
    try testing.expectEqual(Value.fromInt(11), try evalSource(mem,
        \\ a = 10
        \\ a += 1
    ));
    try testing.expectEqual(Value.fromInt(9), try evalSource(mem,
        \\ a = 10
        \\ a -= 1
    ));
    try testing.expectEqual(Value.fromInt(30), try evalSource(mem,
        \\ a = 10
        \\ a *= 3
    ));
    try testing.expectEqual(Value.fromInt(3), try evalSource(mem,
        \\ a = 10
        \\ a /= 3
    ));
}

test "eval allocates a string" {
    const mem = testing.allocator;

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem, "'hello'");
    try testing.expect(result.isHeapObject());
    try testing.expectEqualStrings("hello", result.cast(RString).slice());
}

test "unread getconst can error, it's not eliminated by DCE" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try expectRaise(mem, vm, "Foo; 1", vm.eNameError(), "uninitialized constant Foo");
}

test "we can read the Object constant" {
    const mem = testing.allocator;

    // Inline rather than through `evalSource`, because the result is a cell owned by
    // this VM's `Gc` and reading it after `deinit` is a use-after-free.
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem, "Object");
    try testing.expect(result.isHeapObject());
    try testing.expectEqual(vm.cObject(), result);
}

test "we can set a constant and get a constant" {
    const mem = testing.allocator;

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem, "Foo = 1; Foo");
    try testing.expectEqual(Value.fromInt(1), result);
}

test "a constant path resolves through the module it names, not the lexical scope" {
    const mem = testing.allocator;

    // `A::B` starts its lookup at whatever the left-hand side evaluates to, so the
    // nesting the reference is *written* in must not matter. `C` here would shadow
    // `A::C` under a cref walk.
    try testing.expectEqual(Value.fromInt(1), try evalSource(mem,
        \\ module A
        \\   C = 1
        \\ end
        \\ C = 2
        \\ A::C
    ));

    // Ancestors of the named class count, so an inherited constant resolves.
    try testing.expectEqual(Value.fromInt(5), try evalSource(mem,
        \\ class P
        \\   X = 5
        \\ end
        \\ class Q < P
        \\ end
        \\ Q::X
    ));

    // The parent is an arbitrary expression, not just a constant read.
    try testing.expectEqual(Value.fromInt(9), try evalSource(mem,
        \\ class Z
        \\   Y = 9
        \\   def get
        \\     self.class::Y
        \\   end
        \\ end
        \\ Z.new.get
    ));

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    _ = try vm.expectRaises(mem, vm.eNameError(), "module A\nend\nA::Nope");
    _ = try vm.expectRaises(mem, vm.eTypeError(), "5::Nope");
}

test "a constant path write binds on the module it names, not the lexical scope" {
    const mem = testing.allocator;

    // The mirror of the read case: `M::X = v` targets whatever the left-hand side
    // evaluates to, so the top-level `X` must be left alone. Reading back `X` rather
    // than `M::X` is the part that fails if the write goes through the cref.
    try testing.expectEqual(Value.fromInt(1), try evalSource(mem,
        \\ X = 1
        \\ module M
        \\ end
        \\ M::X = 2
        \\ X
    ));
    try testing.expectEqual(Value.fromInt(2), try evalSource(mem,
        \\ X = 1
        \\ module M
        \\ end
        \\ M::X = 2
        \\ M::X
    ));

    // A write rebinds on the module itself, so an existing constant there is replaced
    // rather than shadowed somewhere else.
    try testing.expectEqual(Value.fromInt(4), try evalSource(mem,
        \\ module M
        \\   X = 3
        \\ end
        \\ M::X = 4
        \\ M::X
    ));

    // Left to right: the path's parent runs before the value.
    try testing.expectEqual(Value.fromInt(12), try evalSource(mem,
        \\ module M
        \\ end
        \\ $log = 0
        \\ def recv
        \\   $log = 1
        \\   M
        \\ end
        \\ def val
        \\   $log = $log + 10
        \\   1
        \\ end
        \\ recv::Z = val
        \\ $log + 1
    ));

    // A non-module target is a TypeError, and it goes through the handler rather than
    // unwinding out of the interpreter — so `rescue` can see it.
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    _ = try vm.expectRaises(mem, vm.eTypeError(), "5::Nope = 1");

    try testing.expectEqual(Value.fromInt(7), try evalSource(mem,
        \\ begin
        \\   5::Nope = 1
        \\ rescue TypeError
        \\   7
        \\ end
    ));
}

// `defineClassUnder` searched `outer`'s constant table but bound through
// `defineConst`, which always binds on `Object` — so the only nested native class
// there is, `RubyVM::InstructionSequence`, was reachable as top-level
// `::InstructionSequence` and not reachable by its own path at all. Nothing caught
// it until a constant path could be compiled.
test "a nested native class binds under its outer module, not Object" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const nested = try vm.evalString(mem, "RubyVM::InstructionSequence");
    try testing.expect(nested.isClass());

    _ = try vm.expectRaises(mem, vm.eNameError(), "InstructionSequence");
}

test "a constant store survives the collection its own table growth can trigger" {
    const mem = testing.allocator;

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem,
        \\ A = "a"
        \\ B = "b"
        \\ C = "c"
        \\ D = "d"
        \\ E = "e"
        \\ F = "f"
        \\ A
    );

    const bound = vm.constGet(try vm.intern("A")).?;
    try testing.expectEqual(bound, result);
    try testing.expectEqualStrings("a", bound.cast(RString).slice());
}

test "the executing frame is the only thing rooting its ISeq" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem,
        \\ "survivor"
    );
    try testing.expectEqualStrings("survivor", result.cast(RString).slice());
}

test "dup hands out a copy, not the frozen literal in the ISeq's own pool" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Under `frozen_string_literal: false` a string literal evaluates to a fresh mutable
    // String every time control reaches it, so two occurrences of the same literal are
    // distinct objects even though the pool dedups them to a single entry (see "the pools dedup").
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem,
        \\# frozen_string_literal: false
        \\ a = "hello"
        \\ b = "hello"
        \\ a.equal?(b)
    ));

    // Each materialization is mutable and carries the class, so it is a genuine copy and not
    // the pool's own cell handed straight back.
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem,
        \\# frozen_string_literal: false
        \\ "hello".frozen?
    ));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ "hello".class == String
    ));

    // The pool's own entry is frozen, which is what makes handing it out fail loud rather
    // than silent: a `dup` that returned it would raise on the first `x << "..."` instead
    // of quietly editing the program. Inspecting the compiled ISeq's constant pool is fair
    // game — that is a returned value, not Process's internals.
    const iseq = try vm.compileString(mem,
        \\ "hello"
    );
    try testing.expect(iseq.cast(RISeq).constSlice()[0].isFrozen());
}

test "the root scan reports exactly the heap slots in the register file and the live stack" {
    const mem = testing.allocator;

    const proc = try Process.init(mem);
    defer proc.deinit(mem);

    const vm = proc.getVm();

    const result = try vm.evalString(mem,
        \\ "rooted"
    );

    const Scan = struct {
        visited: usize = 0,
        /// Slots handed out that hold no heap object — every one is a cell address the
        /// collector would try to trace from an immediate.
        immediates: usize = 0,
        target: Value = .qundef,
        target_hits: usize = 0,
        /// A slot that must *not* be visited.
        forbidden: ?*Value = null,
        forbidden_hits: usize = 0,

        fn visit(self: *@This(), slot: *Value) void {
            // A `*Value` and not a `Value`, so a moving collector could rewrite in place.
            self.visited += 1;
            if (!slot.isHeapObject()) self.immediates += 1;
            if (slot.* == self.target) self.target_hits += 1;
            if (self.forbidden) |f| {
                if (slot == f) self.forbidden_hits += 1;
            }
        }
    };

    // What a real compiled program leaves behind is a root: the string is still in the
    // register the `leave` read it out of, and `eval` does not clear the file on the way
    // out. This half is what the registration in `eval` publishes to MMTk.
    {
        var scan: Scan = .{ .target = result };
        vm.forEachRoot(&scan, Scan.visit);
        try testing.expect(scan.target_hits >= 1);
        try testing.expectEqual(0, scan.immediates);
    }

    // For an *exact* count the test has to own the file, because which registers the
    // allocator happens to leave a value in is its business, not this test's. So: three
    // heap objects planted, one of them above `sp` — the slot a scan that walked the
    // whole stack rather than its live prefix would hand over. Everything else is the
    // mix that must be skipped: a fixnum, `nil`, `true`, `false`, and the `qundef` fill
    // that every untouched slot still holds.
    @memset(std.mem.sliceAsBytes(&vm.ec.regs), Value.undef_fill_byte);
    vm.ec.sp = 0;

    // The permanent roots are in this walk too, and how many of them there are is the
    // VM's business rather than this test's — so count them with an empty mutator root
    // set and assert the *delta* below. Exactly two per bootstrap class, though: the
    // `classes` entry and the constant `bootstrap` bound to it.
    var base: Scan = .{};
    vm.forEachRoot(&base, Scan.visit);
    try testing.expectEqual(0, base.immediates);

    vm.ec.regs[lir.ret] = try vm.rt.newString("live in a register");
    vm.ec.regs[1] = Value.fromInt(7);
    vm.ec.regs[2] = .qnil;
    vm.ec.regs[3] = .qtrue;
    vm.ec.regs[lir.total_regs - 1] = .qfalse;

    vm.ec.stack[0] = try vm.rt.newString("live on the stack");
    vm.ec.stack[1] = Value.fromInt(9);
    vm.ec.stack[2] = try vm.rt.newString("above the stack pointer");
    vm.ec.sp = 2;

    var scan: Scan = .{ .forbidden = &vm.ec.stack[2] };
    vm.forEachRoot(&scan, Scan.visit);

    // Two more, and which two: the register and the live stack slot. `found >= 1` — what
    // this asserted before — held just as well with every immediate visited and the slot
    // above `sp` reported as a root.
    try testing.expectEqual(base.visited + 2, scan.visited);
    try testing.expectEqual(0, scan.immediates);
    try testing.expectEqual(0, scan.forbidden_hits);
}

test "eval reports a method it cannot dispatch" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    vm.setRelaxed();

    // `main` is the receiver, since a bare call at the top level is a call on `self`.
    try expectRaise(mem, vm, "no_such_method 1", vm.eNoMethodError(), "undefined method 'no_such_method' for main");
    // A defined operator on operands it does not accept. Via a local because the
    // compiler cannot pass a literal `nil` or `true` as an argument yet.
    try expectRaise(mem, vm,
        \\ x = true
        \\ 1 + x
    , vm.eTypeError(), "true can't be coerced into Integer");
}

test "a message names a singleton class after what it is attached to" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try expectRaise(mem, vm,
        \\ module M
        \\   class << self
        \\     self.nope
        \\   end
        \\ end
    , vm.eNoMethodError(), "undefined method 'nope' for class #<Class:M>");
}

test "a raise lands on a handler in the frame that raised" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A bare `raise` is a RuntimeError. That the handler reaches its class at all means
    // it bound the exception *object*, not some leftover register.
    const result = try vm.evalString(mem,
        \\ begin
        \\   raise
        \\ rescue => e
        \\   e.class.name
        \\ end
    );
    try testing.expectEqualStrings("RuntimeError", result.cast(RString).slice());
}

test "a raise crosses frames to the nearest enclosing handler" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The raise happens two frames deep, in `inner`, and the only handler is at the top.
    // Reaching it means the unwind crossed `inner` and `mid` — neither of which rescues —
    // rather than turning around inside one of them.
    const result = try vm.evalString(mem,
        \\ def inner; raise; end
        \\ def mid; inner; end
        \\ begin
        \\   mid
        \\ rescue => e
        \\   e.class.name
        \\ end
    );
    try testing.expectEqualStrings("RuntimeError", result.cast(RString).slice());
}

test "a handler resumes above the frame's slots, not on top of them" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The landing site rebuilds `sp` from the frame's `pushframe`, and nothing in the control
    // flow notices if it rebuilds it one slot too low — the teardown and the `leave` both put
    // it back either way. What notices is the first push run in the handler: were `sp` a slot
    // too low, the argument push for `[1, 2].length` would land on the slot holding `x` and
    // clobber it. The string read out afterwards is the value stored before the raise, so it
    // survives across a frame whose registers the unwind left as garbage.
    const result = try vm.evalString(mem,
        \\ x = "spilled"
        \\ begin
        \\   raise
        \\ rescue
        \\   [1, 2].length
        \\ end
        \\ x
    );
    try testing.expectEqualStrings("spilled", result.cast(RString).slice());
}

test "a raise the table does not cover leaves eval" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A table that exists but covers the wrong range: the `begin`/`rescue` builds one over its
    // own body, but the final `raise` sits outside it. The empty-table case is the one every
    // other program in the suite already runs; this is the one that separates a real range
    // check from "a row is present, so use it". `expectRaises` also checks the exception is
    // still in flight on the way out, which is what lets the caller report it.
    _ = try vm.expectRaises(mem, vm.eRuntimeError(),
        \\ begin
        \\   1
        \\ rescue
        \\   2
        \\ end
        \\ raise
    );
}

test "a captured backtrace records a resolvable node id per frame" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `a` raises, `b` calls it, top level calls `b`: three Ruby frames whose trace
    // is captured before the unwind reaches the top.
    const err = try vm.expectRaises(mem, vm.eRuntimeError(),
        \\def a; raise "boom"; end
        \\def b; a; end
        \\b
    );

    const bt = err.backtrace;
    try testing.expect(bt.isHeapObject());
    const slots = bt.cast(ArrayBuffer).slice();

    // (iseq, pc, node_id, owner) 4-tuples, innermost first, one per Ruby frame.
    try testing.expectEqual(0, slots.len % RException.frame_stride);
    try testing.expect(slots.len >= RException.frame_stride * 3);

    // The snapshot's node id must be exactly what the iseq resolves for that pc now:
    // it is derived from iseq+pc, not independent state that could drift.
    var i: usize = 0;
    while (i < slots.len) : (i += RException.frame_stride) {
        const iseq = slots[i].cast(RISeq);
        const pc: usize = @intCast(slots[i + 1].toInt());
        const node_id: u32 = @intCast(slots[i + 2].toInt());
        try testing.expectEqual(iseq.nodeAt(pc) orelse 0, node_id);
    }

    // The frame that actually raised knows its node — a real Prism id, not the 0
    // sentinel — so a reparse has a node to locate for a column-accurate diagram.
    try testing.expect(@as(u32, @intCast(slots[2].toInt())) != 0);
}

/// Turn every call site named `name`, at any nesting depth, into a `super` site.
/// The compiler cannot emit one yet, and this exercises the interpreter's arm without
/// waiting for it: `super` reads its target from the frame's entry, so the site's name
/// stops mattering the moment the flag is set. Returns how many it flipped.
///
/// Allocates nothing, so no handle is needed for the recursion.
fn flipToSuper(iseq: *RISeq, name: SymbolId) usize {
    var flipped: usize = 0;
    for (iseq.callInfoSlice()) |*slot| {
        var info = CallInfo.fromValue(slot.*);
        if (info.name != name) continue;
        info.flags.is_super = true;
        slot.* = info.toValue();
        flipped += 1;
    }
    for (iseq.childSlice()) |child| flipped += flipToSuper(child.cast(RISeq), name);
    return flipped;
}

test "a super call site resumes above the running entry's owner" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const iseq = (try vm.compileString(mem,
        \\ class A
        \\   def foo
        \\     10
        \\   end
        \\ end
        \\ class B < A
        \\   def foo
        \\     placeholder
        \\   end
        \\ end
        \\ B.new.foo
    )).cast(RISeq);

    // Without the flip this raises NoMethodError for `placeholder`, so a flip that
    // silently found nothing cannot pass.
    try testing.expectEqual(1, flipToSuper(iseq, try vm.intern("placeholder")));
    try testing.expectEqual(Value.fromInt(10), try vm.eval(iseq.toValue()));
}

test "one module's super site resumes differently for two includers" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const iseq = (try vm.compileString(mem,
        \\ module M
        \\   def foo
        \\     placeholder
        \\   end
        \\ end
        \\ class A
        \\   def foo
        \\     1
        \\   end
        \\ end
        \\ class B
        \\   def foo
        \\     2
        \\   end
        \\ end
        \\ class C < A
        \\   include M
        \\ end
        \\ class D < B
        \\   include M
        \\ end
        \\ C.new.foo + D.new.foo * 10
    )).cast(RISeq);

    try testing.expectEqual(1, flipToSuper(iseq, try vm.intern("placeholder")));

    // One entry cell in `M`'s table, reached from two chains, resuming at `A` for one
    // receiver and `B` for the other. 1 + 2*10. Anything that derived the resume point
    // from the entry alone would answer the same class twice.
    try testing.expectEqual(Value.fromInt(21), try vm.eval(iseq.toValue()));
}

test "a super call site forwards the arguments at its own site" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const iseq = (try vm.compileString(mem,
        \\ class A
        \\   def foo x
        \\     x + 1
        \\   end
        \\ end
        \\ class B < A
        \\   def foo x
        \\     placeholder(x * 10)
        \\   end
        \\ end
        \\ B.new.foo 2
    )).cast(RISeq);

    try testing.expectEqual(1, flipToSuper(iseq, try vm.intern("placeholder")));

    // The arity check runs against `A#foo`'s def, so a `super` whose argc did not
    // survive the flag would raise ArgumentError rather than return 21.
    try testing.expectEqual(Value.fromInt(21), try vm.eval(iseq.toValue()));
}

test "a bare super passes a rest parameter back apart" {
    const mem = testing.allocator;

    // What the locals hold at the `super`, posts included, the way an explicit
    // `super(x, *a, z)` would pass them — and the block goes along.
    try expectStringEval(mem,
        \\class A
        \\  def m(*a) = a
        \\  def q(x, *a, z) = [x, a, z]
        \\  def b(*a) = yield(a)
        \\end
        \\class B < A
        \\  def m(*a) = super
        \\  def q(x, *a, z) = super
        \\  def b(*a) = super
        \\end
        \\class C < A
        \\  def m(*a)
        \\    a = [9, 8]
        \\    super
        \\  end
        \\end
        \\[B.new.m, B.new.m(1, 2), B.new.q(1, 2), B.new.q(1, 2, 3, 4), B.new.b(1, 2) { |v| v.size }, C.new.m(1)].inspect
    , "[[], [1, 2], [1, [], 2], [1, [2, 3], 4], 2, [9, 8]]");
}

test "a super call site reaches a private method above it" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const iseq = (try vm.compileString(mem,
        \\ class A
        \\   def foo
        \\     7
        \\   end
        \\   private :foo
        \\ end
        \\ class B < A
        \\   def foo
        \\     placeholder
        \\   end
        \\ end
        \\ B.new.foo
    )).cast(RISeq);

    try testing.expectEqual(1, flipToSuper(iseq, try vm.intern("placeholder")));

    // `private` plus `super` is the ordinary way to wrap an inherited private method,
    // so the visibility check must not apply here. It is skipped because a `super`
    // site is a self call, not because the arm tests the flag a second time.
    try testing.expectEqual(Value.fromInt(7), try vm.eval(iseq.toValue()));
}

test "a super call site with no method above it raises NoMethodError" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const iseq = (try vm.compileString(mem,
        \\ class A
        \\   def foo
        \\     placeholder
        \\   end
        \\ end
        \\ A.new.foo
    )).cast(RISeq);

    try testing.expectEqual(1, flipToSuper(iseq, try vm.intern("placeholder")));

    // Named for `foo`, the running entry's name — not `placeholder`, the site's.
    const ex = try vm.expectISeqRaises(vm.eNoMethodError(), iseq.toValue());
    try testing.expectEqualStrings("super: no superclass method 'foo' for an instance of A", ex.getMessageSlice().?);
}

test "a super call site in a class body raises NoMethodError" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const iseq = (try vm.compileString(mem,
        \\ class A
        \\   placeholder
        \\ end
    )).cast(RISeq);

    try testing.expectEqual(1, flipToSuper(iseq, try vm.intern("placeholder")));

    const ex = try vm.expectISeqRaises(vm.eNoMethodError(), iseq.toValue());
    try testing.expectEqualStrings("super called outside of method", ex.getMessageSlice().?);
}

test "super compiles and resumes in the superclass" {
    const mem = testing.allocator;

    try testing.expectEqual(Value.fromInt(15), try evalSource(mem,
        \\ class A
        \\   def foo
        \\     10
        \\   end
        \\ end
        \\ class B < A
        \\   def foo
        \\     super + 5
        \\   end
        \\ end
        \\ B.new.foo
    ));

    // `super(args)`, whose arguments are the site's own and in the site's order.
    try testing.expectEqual(Value.fromInt(103), try evalSource(mem,
        \\ class A
        \\   def foo(x, y)
        \\     x + y
        \\   end
        \\ end
        \\ class B < A
        \\   def foo(x, y)
        \\     super(y, x) + 100
        \\   end
        \\ end
        \\ B.new.foo(1, 2)
    ));

    // Bare `super` forwards this frame's parameters by re-reading the locals they were
    // bound to, so the prologue is untouched and no fresh `getparam` is emitted.
    try testing.expectEqual(Value.fromInt(34), try evalSource(mem,
        \\ class A
        \\   def foo(x, y)
        \\     x * 10 + y
        \\   end
        \\ end
        \\ class B < A
        \\   def foo(x, y)
        \\     super
        \\   end
        \\ end
        \\ B.new.foo(3, 4)
    ));

    // `super()` forwards nothing, which is the whole difference from bare `super`.
    try testing.expectEqual(Value.fromInt(8), try evalSource(mem,
        \\ class A
        \\   def foo
        \\     7
        \\   end
        \\ end
        \\ class B < A
        \\   def foo(x)
        \\     super() + x
        \\   end
        \\ end
        \\ B.new.foo(1)
    ));
}

test "super from a module method resumes below the includer's iclass" {
    const mem = testing.allocator;

    try testing.expectEqual(Value.fromInt(11), try evalSource(mem,
        \\ module M
        \\   def foo
        \\     super + 1
        \\   end
        \\ end
        \\ class A
        \\   def foo
        \\     10
        \\   end
        \\ end
        \\ class C < A
        \\   include M
        \\ end
        \\ C.new.foo
    ));

    // Two iclasses deep: `Inner#foo` resumes at `Base`, which is nowhere in `Inner`'s
    // own chain, so the resume point can only come from the receiver's.
    try testing.expectEqual(Value.fromInt(101), try evalSource(mem,
        \\ module Inner
        \\   def foo
        \\     super + 1
        \\   end
        \\ end
        \\ module Outer
        \\   include Inner
        \\ end
        \\ class Base
        \\   def foo
        \\     100
        \\   end
        \\ end
        \\ class C < Base
        \\   include Outer
        \\ end
        \\ C.new.foo
    ));
}

test "one module's super resumes differently for each includer" {
    // The load-bearing case for the whole design: `M#foo` is one entry, one def, one
    // call site, and it has to resume at `A` for one receiver and `B` for the other.
    // A super cache keyed on the frame entry's pointer would answer one of these wrong.
    try testing.expectEqual(Value.fromInt(42), try evalSource(testing.allocator,
        \\ module M
        \\   def foo
        \\     super * 2
        \\   end
        \\ end
        \\ class A
        \\   def foo
        \\     1
        \\   end
        \\ end
        \\ class B
        \\   def foo
        \\     2
        \\   end
        \\ end
        \\ class C < A
        \\   include M
        \\ end
        \\ class D < B
        \\   include M
        \\ end
        \\ C.new.foo + D.new.foo * 10
    ));
}

test "super reaches a private method and a singleton method" {
    const mem = testing.allocator;

    // `private` plus `super` is the point of skipping the visibility check: the site is
    // a self call, so the existing guard already lets it through.
    try testing.expectEqual(Value.fromInt(6), try evalSource(mem,
        \\ class A
        \\   def foo
        \\     5
        \\   end
        \\   private :foo
        \\ end
        \\ class B < A
        \\   def foo
        \\     super + 1
        \\   end
        \\ end
        \\ B.new.foo
    ));

    // A singleton method's owner is the metaclass, whose `super` is the parent's
    // metaclass — one field read, no chain walk.
    try testing.expectEqual(Value.fromInt(4), try evalSource(mem,
        \\ class A
        \\   def self.foo
        \\     3
        \\   end
        \\ end
        \\ class B < A
        \\   def self.foo
        \\     super + 1
        \\   end
        \\ end
        \\ B.foo
    ));
}

test "next inside a block ends that call of the block" {
    const mem = testing.allocator;

    const each3 =
        \\ def each3
        \\   i = 0
        \\   t = 0
        \\   while i < 3
        \\     t += yield(i)
        \\     i += 1
        \\   end
        \\   t
        \\ end
        \\
    ;

    // `next` is the block's own `leave`: the yielding method keeps looping, and the
    // value is what that one yield answered. 0 + 100 + 2.
    try testing.expectEqual(Value.fromInt(102), try evalSource(mem, each3 ++
        \\ each3 { |x| next 100 if x == 1; x }
    ));

    try testing.expectEqual(Value.fromInt(6), try evalSource(mem, each3 ++
        \\ each3 { |x| next x + 1 }
    ));

    // A bare `next` answers nil, same as a block that ends on nil.
    try testing.expectEqual(Value.qnil, try evalSource(mem,
        \\ def one; yield 5; end
        \\ one { next }
    ));

    // A `while` inside the block keeps its own `next`: 1 + 3 + 4, skipping 2.
    try testing.expectEqual(Value.fromInt(8), try evalSource(mem,
        \\ def one; yield 5; end
        \\ one { |x| y = 0; c = 0; while y < 4; y += 1; next if y == 2; c += y; end; c }
    ));

    // Two blocks deep, the inner `next` ends only the inner one.
    try testing.expectEqual(Value.fromInt(7), try evalSource(mem,
        \\ def one; yield 5; end
        \\ one { |x| one { |y| next 7 } }
    ));

    // `next` leaves the block; the `return` beside it still leaves the method.
    try testing.expectEqual(Value.fromInt(1), try evalSource(mem,
        \\ def one; yield 5; end
        \\ def f
        \\   one { |x| next 9 if x == 5; return 2 }
        \\   1
        \\ end
        \\ f
    ));

    // A lambda is a block that returns from itself, so `next` and its end agree.
    try testing.expectEqual(Value.fromInt(2), try evalSource(mem,
        \\ ->(x) { next x + 1 }.call(1)
    ));

    // Crossing a `rescue` puts back the exception that region's normal exit would.
    try testing.expectEqual(Value.fromInt(4), try evalSource(mem,
        \\ def one; yield 5; end
        \\ one { |x| begin; next 4; rescue; 0; end }
    ));
}

test "a method defined at the top level is private" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const got = try vm.evalString(mem,
        \\ def top a
        \\   a
        \\ end
        \\ o = Object.new
        \\ def o.sing
        \\   6
        \\ end
        \\ Object.send(:define_method, :dm) { 8 }
        \\ [
        \\   top(1), self.top(2), send(:top, 3),
        \\   (o.top(4) rescue $!.class),
        \\   (public_send(:top, 5) rescue $!.class),
        \\   o.sing, o.dm,
        \\   respond_to?(:top), respond_to?(:top, true),
        \\ ].inspect
    );
    try testing.expectEqualStrings("[1, 2, 3, NoMethodError, NoMethodError, 6, 8, false, true]", got.cast(RString).slice());
}

test "ivars of self are reached from methods, blocks and singleton methods" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const got = try vm.evalString(mem,
        \\ class P
        \\   @count = 0
        \\   class << self
        \\     attr_reader :count
        \\     def bump = @count += 1
        \\   end
        \\
        \\   def initialize a, b
        \\     @a = a
        \\     @b = b
        \\   end
        \\
        \\   def sum = @a + @b
        \\
        \\   def swap
        \\     @a, @b = @b, @a
        \\     self
        \\   end
        \\
        \\   def each_add
        \\     [1, 2].map { |v| @a + v }
        \\   end
        \\
        \\   def unset = @nope
        \\
        \\   def copy_from other
        \\     @a = other.sum
        \\     other.swap
        \\     [@a, @b]
        \\   end
        \\ end
        \\ P.bump
        \\ P.bump
        \\ p0 = P.new(1, 2)
        \\ frozen = begin
        \\   P.new(1, 2).freeze.swap
        \\ rescue => e
        \\   e.class
        \\ end
        \\ [p0.sum, p0.swap.each_add, p0.unset, P.new(5, 6).copy_from(p0), P.count, frozen].inspect
    );
    try testing.expectEqualStrings("[3, [3, 4], nil, [3, 6], 2, FrozenError]", got.cast(RString).slice());
}

test "self reaches calls, blocks and class bodies without being passed" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const got = try vm.evalString(mem,
        \\ class C
        \\   def id = 7
        \\
        \\   def a x
        \\     id + x
        \\   end
        \\
        \\   def b
        \\     [1, 2].map { |v| id + v }
        \\   end
        \\
        \\   def c
        \\     x = other
        \\     y = id
        \\     [x, y, self.class]
        \\   end
        \\
        \\   def other = 3
        \\
        \\   def d
        \\     other
        \\     self
        \\   end
        \\
        \\   def e x
        \\     x.id + id
        \\   end
        \\
        \\   class << self
        \\     def k = name
        \\   end
        \\   K = k
        \\ end
        \\ c = C.new
        \\ [c.a(1), c.b, c.c, c.d.equal?(c), c.e(C.new), C::K].inspect
    );
    try testing.expectEqualStrings("[8, [8, 9], [3, 7, C], true, 14, \"C\"]", got.cast(RString).slice());
}

test "a protected method is reachable only from an instance of its owner" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const got = try vm.evalString(mem,
        \\ class Account
        \\   def initialize n
        \\     @n = n
        \\   end
        \\
        \\   def peek other
        \\     other.balance
        \\   end
        \\
        \\   def peek_in_block other
        \\     [other].map { |o| o.balance }
        \\   end
        \\
        \\   def peek_public other
        \\     other.public_send :balance
        \\   rescue NoMethodError => e
        \\     e.message
        \\   end
        \\
        \\   protected def balance
        \\     @n
        \\   end
        \\ end
        \\
        \\ class Savings < Account
        \\ end
        \\
        \\ class Stranger
        \\   def peek other
        \\     other.balance
        \\   rescue NoMethodError => e
        \\     e.message
        \\   end
        \\ end
        \\
        \\ class Ghost
        \\   def method_missing name
        \\     [:missing, name]
        \\   end
        \\
        \\   protected def hidden
        \\     :hidden
        \\   end
        \\ end
        \\
        \\ a = Account.new 1
        \\ s = Savings.new 2
        \\ outside = begin
        \\   a.balance
        \\ rescue NoMethodError => e
        \\   e.message
        \\ end
        \\ [
        \\   a.peek(s),
        \\   s.peek(a),
        \\   a.peek_in_block(s),
        \\   a.peek_public(s),
        \\   Stranger.new.peek(a),
        \\   outside,
        \\   a.send(:balance),
        \\   a.instance_eval { balance },
        \\   Ghost.new.hidden,
        \\ ].inspect
    );
    try testing.expectEqualStrings(
        "[2, 1, [2], \"protected method 'balance' called for an instance of Savings\", " ++
            "\"protected method 'balance' called for an instance of Account\", " ++
            "\"protected method 'balance' called for an instance of Account\", " ++
            "1, 1, [:missing, :hidden]]",
        got.cast(RString).slice(),
    );
}

test "a class body calling a protected method is checked against the class" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const got = try vm.evalString(mem,
        \\ class Account
        \\   def peek_from_singleton
        \\     class << self
        \\       Account.new.balance
        \\     rescue NoMethodError => e
        \\       e.message
        \\     end
        \\   end
        \\
        \\   protected def balance
        \\     1
        \\   end
        \\ end
        \\
        \\ in_body = class Account
        \\   Account.new.balance
        \\ rescue NoMethodError => e
        \\   e.message
        \\ end
        \\ [Account.new.peek_from_singleton, in_body].inspect
    );
    try testing.expectEqualStrings(
        "[\"protected method 'balance' called for an instance of Account\", " ++
            "\"protected method 'balance' called for an instance of Account\"]",
        got.cast(RString).slice(),
    );
}

test "a rest with post parameters gathers arguments passed on the stack" {
    const mem = testing.allocator;

    try testing.expectEqual(Value.fromInt(1789), try evalSource(mem,
        \\ def q a, b, c, d, e, f, g, *r, z
        \\   a * 1000 + g * 100 + r[0] * 10 + z
        \\ end
        \\ q(1, 2, 3, 4, 5, 6, 7, 8, 9)
    ));
    try testing.expectEqual(Value.fromInt(5670), try evalSource(mem,
        \\ def q a, b, c, d, e, *r, x, y, z
        \\   e * 1000 + r[0] * 100 + r[1] * 10 + x - 8 + z - 10
        \\ end
        \\ q(1, 2, 3, 4, 5, 6, 7, 8, 9, 10)
    ));
}

test "an optional tail leaves the caller's locals alone" {
    const mem = testing.allocator;

    try testing.expectEqual(Value.fromInt(10206), try evalSource(mem,
        \\ def q a, b, c, d, e, f = 60, g = 70, *r, z
        \\   z
        \\ end
        \\ def go
        \\   x = 10
        \\   y = 20
        \\   x * 1000 + y * 10 + q(1, 2, 3, 4, 5, 6)
        \\ end
        \\ go
    ));
}

test "a rest after more parameters than the argument registers hold is refused" {
    const mem = testing.allocator;

    try testing.expectError(error.NotImplementedError, evalSource(mem, "def q a, b, c, d, e, f, g, h, *r; r; end"));
    try testing.expectError(error.NotImplementedError, evalSource(mem, "def q(a, b, c, d, e, f, g, h, ...) = p(...)"));
    try testing.expectError(error.NotImplementedError, evalSource(mem, "proc { |a, b, c, d, e, f, g, h, *r| r }"));
    try testing.expectEqual(Value.fromInt(8), try evalSource(mem, "def q a, b, c, d, e, f, g, *r; r[0]; end; q(1, 2, 3, 4, 5, 6, 7, 8)"));
}

test "a method declaring more than 64 keywords is refused" {
    const mem = testing.allocator;

    const params = comptime blk: {
        @setEvalBranchQuota(100_000);
        var s: []const u8 = "k0: 0";
        for (1..65) |i| s = s ++ std.fmt.comptimePrint(", k{d}: {d}", .{ i, i });
        break :blk s;
    };
    try testing.expectError(error.NotImplementedError, evalSource(mem, "def t(" ++ params ++ ") = k64"));
    try testing.expectEqual(Value.fromInt(7), try evalSource(mem, "def t(" ++ params[0 .. params.len - ", k64: 64".len] ++ ") = k63\nt(k63: 7)"));
}

test "a block `next` this compiler cannot place yet is refused" {
    const mem = testing.allocator;

    // `next a, b` has to build the Array the block answers.
    try testing.expectError(error.NotImplementedError, evalSource(mem, "def one; yield 1; end; one { |x| next 1, 2 }"));
}

test "code Prism or the compiler rejects raises SyntaxError before any of it runs" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    for ([_][]const u8{
        // Ruby's "Invalid next": no block and no loop to end.
        "$ran = 1; next",
        "$ran = 1; p(return 1)",
    }) |src| _ = try vm.expectRaises(mem, vm.eSyntaxError(), src);
    try testing.expectEqual(Value.qnil, try vm.evalString(mem, "$ran"));

    // Prism leaves `yield` in a class body to the compiler when parsing an `eval`,
    // and the error waits until the `eval` runs.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ begin
        \\   eval "class Object; def ye; class << self; yield; end; end; end"
        \\ rescue SyntaxError => e
        \\   /Invalid yield/.match?(e.message)
        \\ end
    ));
}

test "return inside a block returns from the method that created it" {
    const mem = testing.allocator;

    // The block's own `leave` would hand 11 to `each` and let the method run on to
    // `3`. The value belongs to `f`.
    try testing.expectEqual(Value.fromInt(11), try evalSource(mem,
        \\ def f
        \\   [1, 2, 3].each { |x| return x + 10 }
        \\   3
        \\ end
        \\ f
    ));

    // No return taken: `each` finishes and the method's own value stands.
    try testing.expectEqual(Value.fromInt(3), try evalSource(mem,
        \\ def f
        \\   [1, 2, 3].each { |x| x }
        \\   3
        \\ end
        \\ f
    ));
}

test "return inside a nested block still returns from the enclosing method" {
    const mem = testing.allocator;

    // Two blocks deep, and the value reads a local from each level — so the frame the
    // return lands on is the same one the locals resolve against.
    try testing.expectEqual(Value.fromInt(3), try evalSource(mem,
        \\ def f
        \\   [1].each { |x| [2].each { |y| return x + y } }
        \\   9
        \\ end
        \\ f
    ));
}

test "return inside a proc made by a proc that has already returned still leaves the method" {
    const mem = testing.allocator;

    // The outer proc's frame is gone by the time the inner one runs, so the walk out
    // to the method goes through its heap env.
    try testing.expectEqual(Value.fromInt(3), try evalSource(mem,
        \\ def f
        \\   x = 1
        \\   pr = proc { x += 1; proc { x += 1; return x } }.call
        \\   pr.call
        \\   9
        \\ end
        \\ f
    ));

    // Only while the method itself is still running; a lambda in the chain is where
    // the return stops, and a returned lambda has nowhere to go.
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    const out = try vm.evalString(mem,
        \\ def gone = proc { proc { return :never } }
        \\ def lam
        \\   l = lambda { proc { return :x } }.call
        \\   l.call
        \\ end
        \\ [gone, :lam].map { |m| m == :lam ? lam : m.call.call rescue [$!.class, $!.message] }.inspect
    );
    try testing.expectEqualStrings("[[LocalJumpError, \"unexpected return\"], [LocalJumpError, \"unexpected return\"]]", out.cast(RString).slice());
}

test "a return from a block unwinds every frame between it and its method" {
    const mem = testing.allocator;

    // `g`'s return crosses `each`'s frame on the way out, and `f` sees `g`'s value —
    // not the block's, and not `8`.
    try testing.expectEqual(Value.fromInt(8), try evalSource(mem,
        \\ def g
        \\   [1].each { |x| return 7 }
        \\   8
        \\ end
        \\ def f
        \\   g + 1
        \\ end
        \\ f
    ));

    // Reached through `yield` rather than a block parameter: `h` never gets to double
    // anything, because the return leaves `f` outright.
    try testing.expectEqual(Value.fromInt(3), try evalSource(mem,
        \\ def h
        \\   y = yield
        \\   y * 2
        \\ end
        \\ def f
        \\   h { return 3 }
        \\   9
        \\ end
        \\ f
    ));
}

test "a return from a block passes a rescue and runs the ensure bodies it crosses" {
    const mem = testing.allocator;

    try testing.expectEqual(Value.fromInt(7), try evalSource(mem,
        \\ def g
        \\   begin
        \\     [1].each { |x| return 7 }
        \\   rescue StandardError
        \\     0
        \\   end
        \\ end
        \\ g
    ));

    // One `ensure` in the method that yielded, one in the method returned from.
    try testing.expectEqual(Value.fromInt(327), try evalSource(mem,
        \\ $n = 0
        \\ def iter
        \\   yield
        \\ ensure
        \\   $n = $n + 300
        \\ end
        \\ def g
        \\   begin
        \\     iter { return 7 }
        \\   ensure
        \\     $n = $n + 20
        \\   end
        \\ end
        \\ g + $n
    ));
}

test "a jump nested in an expression leaves the rest of it dead" {
    const mem = testing.allocator;

    try testing.expectEqual(Value.fromInt(3), try evalSource(mem,
        \\ c = 3
        \\ while true
        \\   c = c - 1
        \\   next if c > 0
        \\   "#{break}"
        \\ end
        \\ def f; "#{return 3}"; end
        \\ f + c
    ));
    try testing.expectEqual(Value.fromInt(10), try evalSource(mem,
        \\ def f(c); y = 10; z = (c ? (return y) : 4); z + 1; end
        \\ f(true)
    ));
    // Both arms return, so nothing reaches what follows the `if`, which still reads `c`.
    try testing.expectEqual(Value.fromInt(3), try evalSource(mem,
        \\ def f(c); if c then return 1 else return 2 end; c; end
        \\ f(true) + f(false)
    ));
}

test "break from a block leaves the method it was passed to" {
    const mem = testing.allocator;

    try testing.expectEqual(Value.fromInt(5), try evalSource(mem,
        \\ def one; yield 1; 99; end
        \\ one { |x| break x + 4 }
    ));

    // Through a `rescue Exception`, which must not take it, and the `ensure` around it.
    try testing.expectEqual(Value.fromInt(35), try evalSource(mem,
        \\ $n = 0
        \\ def one
        \\   begin
        \\     yield
        \\   rescue Exception
        \\     $n = 1000
        \\   ensure
        \\     $n = $n + 30
        \\   end
        \\   99
        \\ end
        \\ one { break 5 } + $n
    ));

    // The call that took the block has returned.
    try testing.expectEqual(Value.fromInt(42), try evalSource(mem,
        \\ pr = proc { break 3 }
        \\ begin
        \\   pr.call
        \\ rescue LocalJumpError
        \\   42
        \\ end
    ));

    // A lambda's `break` is its `return`.
    try testing.expectEqual(Value.fromInt(8), try evalSource(mem,
        \\ -> { break 7; 0 }.call + 1
    ));
}

test "catch and throw transfers control and value" {
    const mem = testing.allocator;

    try testing.expectEqual(Value.fromInt(42), try evalSource(mem,
        \\ catch(:foo) { throw :foo, 42 }
    ));

    try testing.expectEqual(Value.qnil, try evalSource(mem,
        \\ catch(:foo) { throw :foo }
    ));

    try testing.expectEqual(Value.fromInt(7), try evalSource(mem,
        \\ catch(:foo) { 7 }
    ));

    try testing.expectEqual(Value.fromInt(100), try evalSource(mem,
        \\ catch do |t|
        \\   throw t, 100
        \\ end
    ));

    try testing.expectEqual(Value.fromInt(35), try evalSource(mem,
        \\ $n = 0
        \\ res = catch(:foo) do
        \\   begin
        \\     throw :foo, 5
        \\   rescue Exception
        \\     $n = 1000
        \\   ensure
        \\     $n = 30
        \\   end
        \\ end
        \\ res + $n
    ));

    try testing.expectEqual(Value.fromInt(99), try evalSource(mem,
        \\ catch(:a) do
        \\   catch(:b) do
        \\     throw :a, 99
        \\   end
        \\   0
        \\ end
    ));

    try testing.expectEqual(Value.fromInt(123), try evalSource(mem,
        \\ begin
        \\   throw :not_caught, 123
        \\ rescue UncaughtThrowError => e
        \\   e.tag == :not_caught && e.value == 123 ? e.value : 0
        \\ end
    ));
}

test "super forwards a literal block and an implicit one" {
    const mem = testing.allocator;

    try testing.expectEqual(Value.fromInt(31), try evalSource(mem,
        \\ class A
        \\   def foo
        \\     yield(3) + 1
        \\   end
        \\ end
        \\ class B < A
        \\   def foo
        \\     super { |x| x * 10 }
        \\   end
        \\ end
        \\ B.new.foo
    ));

    // No block written at the site, so the frame's own block travels on — CRuby
    // forwards through `super` and `super(args)` alike.
    try testing.expectEqual(Value.fromInt(301), try evalSource(mem,
        \\ class A
        \\   def foo
        \\     yield(3) + 1
        \\   end
        \\ end
        \\ class B < A
        \\   def foo
        \\     super
        \\   end
        \\ end
        \\ B.new.foo { |x| x * 100 }
    ));
}

test "super from an aliased body runs the definition once" {
    const mem = testing.allocator;

    // The alias entry's owner is `D`, where the alias is written; the definition is in
    // `M`. Resuming past `D` would re-find `M#foo` and double the `+ 10`.
    try testing.expectEqual(Value.fromInt(11), try evalSource(mem,
        \\ class Base
        \\   def foo
        \\     1
        \\   end
        \\ end
        \\ module M
        \\   def foo
        \\     super + 10
        \\   end
        \\ end
        \\ class D < Base
        \\   include M
        \\   alias bar foo
        \\ end
        \\ D.new.bar
    ));

    // Same shape without a module: the alias in `D` names a definition in `Base`.
    try testing.expectEqual(Value.fromInt(11), try evalSource(mem,
        \\ class Top
        \\   def foo
        \\     1
        \\   end
        \\ end
        \\ class Base < Top
        \\   def foo
        \\     super + 10
        \\   end
        \\ end
        \\ class D < Base
        \\   alias bar foo
        \\ end
        \\ D.new.bar
    ));
}

test "super raises when there is no method above it and no method at all" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const ex = try vm.expectRaises(mem, vm.eNoMethodError(),
        \\ class A
        \\   def foo
        \\     super
        \\   end
        \\ end
        \\ A.new.foo
    );
    try testing.expectEqualStrings("super: no superclass method 'foo' for an instance of A", ex.getMessageSlice().?);

    // A class body's frame entry carries `RMethod.no_name`, so the compiler needs no
    // check of its own here.
    const ex2 = try vm.expectRaises(mem, vm.eNoMethodError(),
        \\ class A
        \\   super
        \\ end
    );
    try testing.expectEqualStrings("super called outside of method", ex2.getMessageSlice().?);
}

test "super with wide argument forwarding and keywords into method_missing raises NotImplementedError" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const ex = try vm.expectRaises(mem, vm.eNotImplementedError(),
        \\ class A
        \\   def method_missing(name, *args, **kw) = [name, args, kw]
        \\   def fwd(...) = super
        \\ end
        \\ A.new.fwd(1, 2, 3, 4, 5, 6, 7, k: 8)
    );
    try testing.expectEqualStrings("method_missing past the argument-register window without a rest to take the arguments", ex.getMessageSlice().?);
}

test "eval balances the value stack across a frame" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem,
        \\ a = 1
        \\ b = 2
        \\ a + b + a
    );

    try testing.expectEqual(Value.fromInt(4), result);
}

/// Run `src` and expect it to raise `class_field`'s class with `message`. Its own VM,
/// held open past the eval: `evalSource` frees the heap the exception lives in before a
/// test could read it.
fn expectRaise(
    mem: std.mem.Allocator,
    vm: *Process,
    src: []const u8,
    class: Value,
    message: []const u8,
) !void {
    const ex = try vm.expectRaises(mem, class, src);
    try testing.expectEqualStrings(message, ex.getMessageSlice().?);
}

test "private in a subclass retags only the subclass's own slot" {
    const mem = testing.allocator;

    // The bug the split exists for: `private :foo` in `B` used to write `A`'s cell,
    // so `A.new.foo` started raising.
    try testing.expectEqual(Value.fromInt(1), try evalSource(mem,
        \\ class A
        \\   def foo
        \\     1
        \\   end
        \\ end
        \\ class B < A
        \\   private :foo
        \\ end
        \\ A.new.foo
    ));

    {
        const vm = try Process.init(mem);
        defer vm.deinit(mem);

        // Still private through `B`, and still callable — via a wrapper, since there is
        // no `send`.
        try expectRaise(
            mem,
            vm,
            "class A\n def foo\n 1\n end\nend\nclass B < A\n private :foo\nend\nB.new.foo",
            vm.eNoMethodError(),
            "private method 'foo' called for an instance of B",
        );
    }

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.fromInt(1), try vm.evalString(mem,
        \\ class A
        \\   def foo
        \\     1
        \\   end
        \\ end
        \\ class B < A
        \\   private :foo
        \\   def wrap
        \\     foo
        \\   end
        \\ end
        \\ B.new.wrap
    ));

    // Worse before the fix: a module's cell is shared, so `D` privatized `C` too.
    try testing.expectEqual(Value.fromInt(7), try vm.evalString(mem,
        \\ module M
        \\   def hello
        \\     7
        \\   end
        \\ end
        \\ class C
        \\   include M
        \\ end
        \\ class D
        \\   include M
        \\   private :hello
        \\ end
        \\ C.new.hello
    ));
}

test "a delegating entry re-resolves rather than snapshotting the body" {
    const mem = testing.allocator;

    // Why it cannot be a copy: reopening `A` after `B` retagged has to show through.
    try testing.expectEqual(Value.fromInt(2), try evalSource(mem,
        \\ class A
        \\   def foo
        \\     1
        \\   end
        \\ end
        \\ class B < A
        \\   private :foo
        \\   def wrap
        \\     foo
        \\   end
        \\ end
        \\ class A
        \\   def foo
        \\     2
        \\   end
        \\ end
        \\ B.new.wrap
    ));

    // Two hops: `C`'s delegating entry resolves past `B`'s empty table to `A`.
    try testing.expectEqual(Value.fromInt(1), try evalSource(mem,
        \\ class A
        \\   def foo
        \\     1
        \\   end
        \\ end
        \\ class B < A
        \\ end
        \\ class C < B
        \\   private :foo
        \\   def wrap
        \\     foo
        \\   end
        \\ end
        \\ C.new.wrap
    ));

    try testing.expectEqual(Value.fromInt(4), try evalSource(mem,
        \\ class A
        \\   def foo
        \\     1
        \\   end
        \\ end
        \\ class B < A
        \\   private :foo
        \\ end
        \\ class C < B
        \\   def foo
        \\     4
        \\   end
        \\ end
        \\ C.new.foo
    ));
}

test "retagging visibility is idempotent and reversible" {
    const mem = testing.allocator;

    // `private` twice must not stack a second entry, and `public` after it must
    // reach the one already there.
    try testing.expectEqual(Value.fromInt(1), try evalSource(mem,
        \\ class A
        \\   def foo
        \\     1
        \\   end
        \\ end
        \\ class B < A
        \\   private :foo
        \\   private :foo
        \\   public :foo
        \\ end
        \\ B.new.foo
    ));
}

test "visibility is checked before arity" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Both wrong at once; CRuby answers NoMethodError.
    try expectRaise(
        mem,
        vm,
        "class A\n def foo(a)\n a\n end\n private :foo\nend\nA.new.foo(1, 2)",
        vm.eNoMethodError(),
        "private method 'foo' called for an instance of A",
    );
}

test "a *rest parameter gathers the trailing arguments into an Array" {
    const mem = testing.allocator;
    const cases = [_]struct { src: []const u8, want: i64 }{
        // Bare rest: every argument is gathered.
        .{ .src = "def f(*r); r.length; end; f(1, 2, 3)", .want = 3 },
        .{ .src = "def f(*r); r[0]; end; f(99)", .want = 99 },
        // A leading required takes the first argument; the rest gathers the tail.
        .{ .src = "def f(a, *r); r.length; end; f(10, 20, 30, 40)", .want = 3 },
        .{ .src = "def f(a, *r); r[1]; end; f(10, 20, 30, 40)", .want = 30 },
        // No trailing arguments: the rest is an empty (but real) Array.
        .{ .src = "def f(a, *r); r.length; end; f(1)", .want = 0 },
        // More arguments than the register window (max_args = 8): the overflow is read
        // back off the stack, so the count still comes out right.
        .{ .src = "def f(*r); r.length; end; f(1,2,3,4,5,6,7,8,9,10,11,12)", .want = 12 },
        .{ .src = "def f(a, *r); r[8]; end; f(0,1,2,3,4,5,6,7,8,9,10)", .want = 9 },
    };
    for (cases) |c| {
        const vm = try Process.init(mem);
        defer vm.deinit(mem);
        const result = try vm.evalString(mem, c.src);
        try testing.expectEqual(Value.fromInt(c.want), result);
    }
}

test "a splat call into a wide fixed method spills to the stack with a dynamic dropargs" {
    const mem = testing.allocator;
    const cases = [_]struct { src: []const u8, want: i64 }{
        // Splat into a fixed method whose arity exceeds the register window: the VM
        // expands the Array into the arg registers, spills the rest to the stack with
        // a runtime count, and the caller's dynamic `dropargs` reads that count back.
        .{ .src = "def w(a,b,c,d,e,f,g,h,i); a + i; end; w(*[1,2,3,4,5,6,7,8,9])", .want = 10 },
        .{ .src = "def w(a,b,c,d,e,f,g,h,i,j); a + j; end; w(1, *[2,3,4,5,6,7,8,9,10])", .want = 11 },
        // The stack args land in the right slots, not just the endpoints.
        .{ .src = "def w(a,b,c,d,e,f,g,h,i,j); h + i + j; end; w(*[1,2,3,4,5,6,7,8,9,10])", .want = 27 },
    };
    for (cases) |c| {
        const vm = try Process.init(mem);
        defer vm.deinit(mem);
        const result = try vm.evalString(mem, c.src);
        try testing.expectEqual(Value.fromInt(c.want), result);
    }
}

test "a *rest with trailing posts binds the posts off the end" {
    const mem = testing.allocator;
    const cases = [_]struct { src: []const u8, want: i64 }{
        // `def f(a, *b, c)`: a leads, c is the post, b is the middle.
        .{ .src = "def f(a, *b, c); a; end; f(1, 2, 3, 4)", .want = 1 },
        .{ .src = "def f(a, *b, c); c; end; f(1, 2, 3, 4)", .want = 4 },
        .{ .src = "def f(a, *b, c); b.length; end; f(1, 2, 3, 4)", .want = 2 },
        .{ .src = "def f(a, *b, c); b[0]; end; f(1, 2, 3, 4)", .want = 2 },
        // Just enough for the requireds — empty rest between them.
        .{ .src = "def f(a, *b, c); b.length; end; f(1, 2)", .want = 0 },
        .{ .src = "def f(a, *b, c); c; end; f(1, 2)", .want = 2 },
        // Two posts, bound in order off the end.
        .{ .src = "def f(a, *b, c, d); c + d; end; f(1, 2, 3, 4, 5)", .want = 9 },
        .{ .src = "def f(a, *b, c, d); b.length; end; f(1, 2, 3, 4, 5)", .want = 2 },
        // No leading required: just rest + post.
        .{ .src = "def f(*b, c); c; end; f(1, 2, 3)", .want = 3 },
        .{ .src = "def f(*b, c); b.length; end; f(1, 2, 3)", .want = 2 },
        // Splat callers hit the array-consuming path — same bindings.
        .{ .src = "def f(a, *b, c); c; end; f(*[1,2,3,4])", .want = 4 },
        .{ .src = "def f(a, *b, c); b.length; end; f(*[1,2,3,4])", .want = 2 },
        .{ .src = "def f(a, *b, c); a; end; f(*[10,20])", .want = 10 },
        .{ .src = "def f(a, *b, c, d); d; end; f(*[1,2,3,4,5])", .want = 5 },
        .{ .src = "def f(a, *b, c); c; end; f(1, *[2,3,4])", .want = 4 },
        // Splat wide enough to overflow, into a rest+post method: still just the Array.
        .{ .src = "def f(a, *b, c); b.length; end; f(*[1,2,3,4,5,6,7,8,9,10,11,12])", .want = 10 },
    };
    for (cases) |c| {
        const vm = try Process.init(mem);
        defer vm.deinit(mem);
        const result = try vm.evalString(mem, c.src);
        try testing.expectEqual(Value.fromInt(c.want), result);
    }
    // Fewer arguments than lead + post is an ArgumentError.
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    try testing.expectError(error.RubyException, vm.evalString(mem, "def f(a, *b, c); c; end; f(1)"));
}

test "a splat call into a *rest method consumes the Array" {
    const mem = testing.allocator;
    const cases = [_]struct { src: []const u8, want: i64 }{
        // Bare rest, splat is the whole rest.
        .{ .src = "def f(*r); r.length; end; f(*[1,2,3])", .want = 3 },
        .{ .src = "def f(*r); r[0]; end; f(*[10,20])", .want = 10 },
        .{ .src = "def f(*r); r.length; end; f(*[])", .want = 0 },
        // The splat fills the positional lead, the tail becomes the rest.
        .{ .src = "def f(a, *r); a; end; f(*[10,20,30])", .want = 10 },
        .{ .src = "def f(a, *r); r.length; end; f(*[10,20,30])", .want = 2 },
        // Two leading requireds, all filled from the splat.
        .{ .src = "def f(a, b, *r); a + b; end; f(*[1,2,3,4])", .want = 3 },
        .{ .src = "def f(a, b, *r); r.length; end; f(*[1,2,3,4])", .want = 2 },
        .{ .src = "def f(a, b, *r); b; end; f(*[10,20,30])", .want = 20 },
        // Exactly enough to fill the leads, empty rest.
        .{ .src = "def f(a, b, *r); r.length; end; f(*[1,2])", .want = 0 },
        // A positional prefix plus a splat: leads from the prefix, rest = prefix tail ++ splat.
        .{ .src = "def f(a, b, *r); r[0]; end; f(1, 2, *[3,4,5])", .want = 3 },
        .{ .src = "def f(a, b, *r); r.length; end; f(1, 2, *[3,4,5])", .want = 3 },
        // Prefix fills a, splat fills b and the rest.
        .{ .src = "def f(a, b, *r); b + r.length; end; f(1, *[2,3,4])", .want = 4 },
        .{ .src = "def f(a, b, *r); r[1]; end; f(1, *[2,3,4,5])", .want = 4 },
        // Prefix longer than the leads: the extra prefix args land in the rest, ahead of the splat.
        .{ .src = "def f(a, *r); r[0]; end; f(1, 2, 3, *[4,5])", .want = 2 },
        // Splat wider than the register window still just becomes the Array — no spill.
        .{ .src = "def f(*r); r.length; end; f(*[1,2,3,4,5,6,7,8,9,10,11,12])", .want = 12 },
        .{ .src = "def f(a, b, *r); r[7]; end; f(*[1,2,3,4,5,6,7,8,9,10,11,12])", .want = 10 },
    };
    for (cases) |c| {
        const vm = try Process.init(mem);
        defer vm.deinit(mem);
        const result = try vm.evalString(mem, c.src);
        try testing.expectEqual(Value.fromInt(c.want), result);
    }
}

test "a *rest method still rejects too few arguments" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    _ = try vm.expectRaises(mem, vm.eArgumentError(), "def f(a, b, *r); r; end; f(1)");
}

test "required keyword arguments bind by name regardless of call order" {
    const mem = testing.allocator;

    // Call order matches declaration order: the fast path, no reordering.
    try testing.expectEqual(Value.fromInt(3), try evalSource(mem,
        \\ def foo(a:, b:)
        \\   a + b
        \\ end
        \\ foo(a: 1, b: 2)
    ));
    // Call order reversed from declaration: both sides sort by name, so the values
    // still land on the right parameters. `a - b` catches a swap the sum would hide.
    try testing.expectEqual(Value.fromInt(8), try evalSource(mem,
        \\ def foo(a:, b:)
        \\   a - b
        \\ end
        \\ foo(b: 2, a: 10)
    ));
    // Positional arguments before keywords: the keyword slots sit after the positionals.
    try testing.expectEqual(Value.fromInt(6), try evalSource(mem,
        \\ def foo(x, a:, b:)
        \\   x + a + b
        \\ end
        \\ foo(1, b: 2, a: 3)
    ));
}

test "keyword arguments raise on a missing or unknown keyword" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // An unknown keyword the callee never declared.
    const ex = try vm.expectRaises(mem, vm.eArgumentError(),
        \\ def foo(a:, b:)
        \\   a + b
        \\ end
        \\ foo(a: 1, c: 2)
    );
    try testing.expectEqualStrings("unknown keyword: :c", ex.getMessageSlice().?);

    // A required keyword left out entirely.
    const ex2 = try vm.expectRaises(mem, vm.eArgumentError(),
        \\ foo(a: 1)
    );
    try testing.expectEqualStrings("missing keyword: :b", ex2.getMessageSlice().?);

    // Every offender is named, and the word agrees in number.
    const ex3 = try vm.expectRaises(mem, vm.eArgumentError(), " foo");
    try testing.expectEqualStrings("missing keywords: :a, :b", ex3.getMessageSlice().?);
}

test "an optional keyword takes its default when the call leaves it out" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const def = "def foo(a: 1); a; end; ";
    try testing.expectEqual(Value.fromInt(1), try vm.evalString(mem, def ++ "foo"));
    try testing.expectEqual(Value.fromInt(2), try vm.evalString(mem, def ++ "foo(a: 2)"));
    // An explicit nil is a supplied argument, not an absent one: the slot holds `nil`,
    // which is not `absent`, so it never reads as "left out".
    try testing.expectEqual(Value.qnil, try vm.evalString(mem, def ++ "foo(a: nil)"));

    // A required and an optional keyword share the window, sorted across both.
    try testing.expectEqual(Value.fromInt(3), try vm.evalString(mem, "def bar(a:, b: 2); a - b; end; bar(a: 5)"));
    // Positionals come first, keywords after them.
    try testing.expectEqual(Value.fromInt(6), try vm.evalString(mem, "def baz(x, a: 1); x + a; end; baz(5)"));
    try testing.expectEqual(Value.fromInt(7), try vm.evalString(mem, "def qux(x, a: 1); x + a; end; qux(5, a: 2)"));
}

test "a keyword the call omits slides the later ones onto their own slots" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The callee reads fixed, sorted slots, so a caller that skips a keyword leaves
    // every later value one slot low until dispatch aligns them. Each digit is one
    // parameter, so a slide shows up as the wrong digit rather than the wrong sum.
    const def = "def foo(a: 1, b: 2, c: 3); a * 100 + b * 10 + c; end; ";
    try testing.expectEqual(Value.fromInt(123), try vm.evalString(mem, def ++ "foo"));
    try testing.expectEqual(Value.fromInt(129), try vm.evalString(mem, def ++ "foo(c: 9)"));
    try testing.expectEqual(Value.fromInt(183), try vm.evalString(mem, def ++ "foo(b: 8)"));
    try testing.expectEqual(Value.fromInt(189), try vm.evalString(mem, def ++ "foo(c: 9, b: 8)"));
    try testing.expectEqual(Value.fromInt(789), try vm.evalString(mem, def ++ "foo(c: 9, a: 7, b: 8)"));
    // `send` shifts its arguments down a slot but carries the caller's keyword names
    // through untouched, so the alignment still has what it needs.
    try testing.expectEqual(Value.fromInt(183), try vm.evalString(mem, def ++ "send(:foo, b: 8)"));
}

test "keywords slide past an optional positional the call leaves out" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The callee reads its keywords after every positional it declares, but the
    // caller writes them right after the ones it passed. Digits, so a value one slot
    // off shows up as the wrong digit.
    const def = "def foo(a, b = 2, c: 3, d: 4); a * 1000 + b * 100 + c * 10 + d; end; ";
    try testing.expectEqual(Value.fromInt(1234), try vm.evalString(mem, def ++ "foo(1)"));
    try testing.expectEqual(Value.fromInt(1934), try vm.evalString(mem, def ++ "foo(1, 9)"));
    try testing.expectEqual(Value.fromInt(1284), try vm.evalString(mem, def ++ "foo(1, c: 8)"));
    try testing.expectEqual(Value.fromInt(1238), try vm.evalString(mem, def ++ "foo(1, d: 8)"));
    try testing.expectEqual(Value.fromInt(1276), try vm.evalString(mem, def ++ "foo(1, d: 6, c: 7)"));
    try testing.expectEqual(Value.fromInt(1976), try vm.evalString(mem, def ++ "foo(1, 9, d: 6, c: 7)"));
    try testing.expectEqual(Value.fromInt(1276), try vm.evalString(mem, def ++ "foo(1, **{ c: 7, d: 6 })"));
    try testing.expectEqual(Value.fromInt(1276), try vm.evalString(mem, def ++ "send(:foo, 1, c: 7, d: 6)"));
    try testing.expectEqual(Value.fromInt(1276), try vm.evalString(mem, def ++ "def fwd(...); foo(...); end; fwd(1, c: 7, d: 6)"));

    // Every name matches, so only the positional gap moves them.
    const req = "def bar(a, b = 2, c:, d:); a * 1000 + b * 100 + c * 10 + d; end; ";
    try testing.expectEqual(Value.fromInt(1276), try vm.evalString(mem, req ++ "bar(1, c: 7, d: 6)"));
    try testing.expectEqual(Value.fromInt(1976), try vm.evalString(mem, req ++ "bar(1, 9, c: 7, d: 6)"));

    // Positional defaults run before the keyword ones and can be read by them.
    try testing.expectEqual(Value.fromInt(55), try vm.evalString(mem, "def baz(a = 5, b: a * 10); a + b; end; baz"));

    // Through `new`, which reaches `initialize` from Ruby.
    try testing.expectEqual(Value.fromInt(1284), try vm.evalString(mem,
        \\class Foo
        \\  def initialize(a, b = 2, c: 3, d: 4); @v = a * 1000 + b * 100 + c * 10 + d; end
        \\  def v; @v; end
        \\end
        \\Foo.new(1, c: 8).v
    ));
}

test "a bare super forwards optional positionals and keywords to their own slots" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.fromInt(1284), try vm.evalString(mem,
        \\class P
        \\  def foo(a, b = 2, c: 3, d: 4); a * 1000 + b * 100 + c * 10 + d; end
        \\end
        \\class C < P
        \\  def foo(a, b = 2, c: 3, d: 4); super; end
        \\end
        \\C.new.foo(1, c: 8)
    ));
}

test "too many positionals is an arity error before any keyword moves" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const ex = try vm.expectRaises(mem, vm.eArgumentError(), "def foo(a, b = 2, c: 3); end; foo(1, 2, 3, c: 4)");
    try testing.expectEqualStrings("wrong number of arguments (given 3, expected 1..2)", ex.getMessageSlice().?);

    const ex2 = try vm.expectRaises(mem, vm.eArgumentError(), "def foo(a, b = 2, c: 3); end; foo(1, e: 4)");
    try testing.expectEqualStrings("unknown keyword: :e", ex2.getMessageSlice().?);

    const ex3 = try vm.expectRaises(mem, vm.eArgumentError(), "def foo(a, b = 2, c:); end; foo(1)");
    try testing.expectEqualStrings("missing keyword: :c", ex3.getMessageSlice().?);
}

test "optional keyword defaults run in source order, not slot order" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Slots are sorted by name, but Ruby evaluates the defaults left to right as
    // written: `b` has to be bound before `a`'s default reads it.
    const def = "def foo(b: 1, a: b + 1); a * 100 + b; end; ";
    try testing.expectEqual(Value.fromInt(201), try vm.evalString(mem, def ++ "foo"));
    try testing.expectEqual(Value.fromInt(1110), try vm.evalString(mem, def ++ "foo(b: 10)"));

    // The default is skipped entirely when the call supplies the keyword.
    try testing.expectEqual(Value.fromInt(1), try vm.evalString(mem,
        \\$n = 0
        \\def foo(a: ($n = $n + 1)); a; end
        \\foo(a: 5)
        \\foo
        \\$n
    ));

    // Matches CRuby: the local is nil for the whole scope before its default runs.
    try testing.expectEqual(Value.qnil, try vm.evalString(mem, "def foo(a: a); a; end; foo"));
}

test "an unknown keyword is an error even when every declared one is optional" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const ex = try vm.expectRaises(mem, vm.eArgumentError(), "def foo(a: 1); end; foo(c: 1)");
    try testing.expectEqualStrings("unknown keyword: :c", ex.getMessageSlice().?);

    // Keywords are bound by name, so they are not part of the positional count: the
    // extra positional here is the error, not the keyword.
    const ex2 = try vm.expectRaises(mem, vm.eArgumentError(), "def foo(x, a: 1); end; foo(1, 2)");
    try testing.expectEqualStrings("wrong number of arguments (given 2, expected 1)", ex2.getMessageSlice().?);
}

test "a `**` call takes its keyword names from the Hash's keys" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `foo(**h)` names no keywords at the site, so the callee's declared ones are
    // matched against the Hash's keys at the boundary. Digits again, so a value in the
    // wrong slot shows.
    const defs =
        \\def foo(a: 1, b: 2, c: 3); a * 100 + b * 10 + c; end
        \\def fwd(...); foo(...); end
        \\def lead(x, a: 1, b: 2); x * 1000 + a * 100 + b * 10; end
        \\class K
        \\  def initialize(a: 1, b: 2); @v = a * 10 + b; end
        \\  def v; @v; end
        \\end
        \\
    ;
    for ([_]struct { src: []const u8, want: i64 }{
        .{ .src = defs ++ "foo(**{a: 4, b: 5, c: 6})", .want = 456 },
        .{ .src = defs ++ "h = {a: 4, b: 5, c: 6}; foo(**h)", .want = 456 },
        // Matched by name, so the Hash's order is its own business.
        .{ .src = defs ++ "foo(**{c: 6, a: 4})", .want = 426 },
        // An empty `**` supplies nothing and every default stands.
        .{ .src = defs ++ "foo(**{})", .want = 123 },
        // Positionals keep their slots ahead of the keyword ones.
        .{ .src = defs ++ "lead(7, **{b: 5})", .want = 7150 },
        // Through a `...` forward, whose site names no keywords either: the `**` flag
        // rides in the frame's incoming call, the same place the names come from.
        .{ .src = defs ++ "fwd(**{a: 7, c: 9})", .want = 729 },
        // `Class#new` is one of those forwards.
        .{ .src = defs ++ "K.new(**{a: 3, b: 4}).v", .want = 34 },
        // And through `send`, which shifts every argument down one first.
        .{ .src = defs ++ "send(:foo, **{b: 5})", .want = 153 },
    }) |c| {
        try testing.expectEqual(Value.fromInt(c.want), try vm.evalString(mem, c.src));
    }
}

test "a `**` call raises for a missing or unknown keyword" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const defs = "def foo(a:, b:); a + b; end; ";
    for ([_]struct { src: []const u8, want: []const u8 }{
        .{ .src = defs ++ "foo(**{a: 1})", .want = "missing keyword: :b" },
        .{ .src = defs ++ "foo(**{})", .want = "missing keywords: :a, :b" },
        .{ .src = defs ++ "foo(**{a: 1, b: 2, c: 3})", .want = "unknown keyword: :c" },
        // Missing before unknown, which is the order CRuby reports them in.
        .{ .src = defs ++ "foo(**{a: 1, c: 3})", .want = "missing keyword: :b" },
    }) |c| {
        const ex = try vm.expectRaises(mem, vm.eArgumentError(), c.src);
        try testing.expectEqualStrings(c.want, ex.getMessageSlice().?);
    }
}

test "a mixed `**` call merges its keywords at the site" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    vm.setRelaxed();

    // `foo(a: 1, **h)` and `foo(**h, **g)` build one Hash at the call site, so the
    // callee sees the shape a lone `**h` gives it.
    const defs =
        \\def foo(a: 1, b: 2, c: 3); a * 100 + b * 10 + c; end
        \\def fwd(...); foo(...); end
        \\def lead(x, a: 1, b: 2); x * 1000 + a * 100 + b * 10; end
        \\
    ;
    for ([_]struct { src: []const u8, want: i64 }{
        .{ .src = defs ++ "h = {b: 5}; foo(a: 4, **h)", .want = 453 },
        .{ .src = defs ++ "foo(**{a: 4}, **{b: 5, c: 6})", .want = 456 },
        // Written order decides, so the later key wins whichever side it came from.
        .{ .src = defs ++ "foo(**{a: 4}, a: 7)", .want = 723 },
        .{ .src = defs ++ "foo(a: 7, **{a: 4})", .want = 423 },
        .{ .src = defs ++ "foo(**{a: 4}, **{a: 7})", .want = 723 },
        // An empty side contributes nothing.
        .{ .src = defs ++ "foo(**{}, b: 5)", .want = 153 },
        .{ .src = defs ++ "lead(7, a: 4, **{b: 5})", .want = 7450 },
        .{ .src = defs ++ "fwd(a: 4, **{c: 6})", .want = 426 },
    }) |c| {
        try testing.expectEqual(Value.fromInt(c.want), try vm.evalString(mem, c.src));
    }

    // Both the literal writes and the merge are primitives, so redefining what a
    // Ruby-level merge would call cannot change what the call passes.
    const patched =
        \\class Hash
        \\  def []=(k, v); raise "patched"; end
        \\  def each; raise "patched"; end
        \\  def merge(o); raise "patched"; end
        \\end
        \\
    ;
    try testing.expectEqual(Value.fromInt(456), try vm.evalString(mem, defs ++ patched ++ "foo(a: 4, **{b: 5, c: 6})"));
}

test "the `**` shapes the calling convention cannot place yet are rejected" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Refused at the boundary, where the callee is known.
    for ([_][]const u8{
        "def foo(a:); a; end; foo(**5)",
        "def foo(a:, b:); end; foo(a: 1, **5)",
    }) |src| {
        _ = try vm.expectRaises(mem, vm.eTypeError(), src);
    }
    for ([_][]const u8{
        "def foo(a: 1); a; end; foo(**{'x' => 1})",
        "def foo(a:, b:); end; foo(a: 1, **{'x' => 2})",
    }) |src| {
        _ = try vm.expectRaises(mem, vm.eNotImplementedError(), src);
    }
}

test "non-Symbol keys to a method that declares no keywords arrive as one positional Hash" {
    const mem = testing.allocator;

    try expectStringEval(mem,
        \\def m(x, h) = h
        \\[m(7, 7 => 1, 8 => 7)[7], m(7, 7 => 1, 8 => 7).size, m(7, "a" => 1, b: 2).keys].inspect
    , "[1, 2, [\"a\", :b]]");

    // The `**` copy keeps each key's stored hash, so it runs no Ruby to rehash, and a
    // key whose `hash` is Ruby code still goes in through it at the call site.
    try expectStringEval(mem,
        \\class K; def hash = 1; def eql?(o) = true; end
        \\def m(h) = h
        \\h = {"x" => 1}
        \\[m(**h)["x"], m(**h).equal?(h), m(K.new => 1, K.new => 2).size].inspect
    , "[1, false, 1]");
}

test "a miss calls method_missing with the name in front of the arguments" {
    const mem = testing.allocator;

    try expectStringEval(mem,
        \\class C; def method_missing(m, *a, &b) = [m, a, b ? b.call : nil]; private def secret = 1; end
        \\c = C.new
        \\[c.x, c.x(1, 2) { 3 }, c.x(*[4, 5]), c.send(:y, 6), c.public_send(:secret), c.secret].inspect
    , "[[:x, [], nil], [:x, [1, 2], 3], [:x, [4, 5], nil], [:y, [6], nil], [:secret, [], nil], [:secret, [], nil]]");

    // Too wide to shift up a register: the rest takes the arguments where they lie.
    try expectStringEval(mem,
        \\class C; def method_missing(m, *a) = [m, a.size, a[-1]]; end
        \\[C.new.x(1, 2, 3, 4, 5, 6, 7), C.new.x(*(1..12).to_a)].inspect
    , "[[:x, 7, 7], [:x, 12, 12]]");
}

test "a miss with no method_missing of its own still raises NoMethodError" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    for ([_][]const u8{
        "class C; end; C.new.nope",
        "class C; def method_missing(m, *a) = super; end; C.new.nope",
        "class C; private def secret = 1; end; C.new.secret",
    }) |src| {
        _ = try vm.expectRaises(mem, vm.eNoMethodError(), src);
    }
}

test "keywords to a method that declares none arrive as one positional Hash" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // mspec's `complain(complaint = nil, options = nil)` is called this way.
    const def = "def foo(a = nil, b = nil); [a, b]; end; ";
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, def ++ "a, b = foo(1, v: 2); a == 1 && b.keys == [:v] && b[:v] == 2"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, def ++ "a, b = foo(v: 2); a.keys == [:v] && a[:v] == 2 && b.nil?"));
    // The Hash takes one slot, so the arity check counts it once.
    const ex = try vm.expectRaises(mem, vm.eArgumentError(), def ++ "foo(1, 2, v: 3)");
    try testing.expectEqualStrings("wrong number of arguments (given 3, expected 0..2)", ex.getMessageSlice().?);

    // Reordered keywords still land under their own names.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, def ++ "h = foo(1, b: 1, a: 2)[1]; h[:a] == 2 && h[:b] == 1"));

    // `**h` passes a copy, and an empty one is no argument at all.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, def ++ "h = { v: 1 }; x = foo(1, **h)[1]; x.keys == [:v] && x[:v] == 1 && !x.equal?(h)"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, def ++ "foo(1, **{}) == [1, nil]"));

    // A rest collects it, and a `...` forward converts at the method it reaches.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "def r(*a); a; end; a = r(1, q: 2); a.size == 2 && a[0] == 1 && a[1][:q] == 2"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, def ++ "def fwd(...); foo(...); end; a, b = fwd(1, k: 2); a == 1 && b.keys == [:k] && b[:k] == 2"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, def ++ "a, b = send(:foo, 1, k: 2); a == 1 && b.keys == [:k] && b[:k] == 2"));
}

test "a bare super forwards an optional keyword's current value" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The override's own default reaches `A#foo`, rather than `A#foo` falling back to
    // its own — a bare `super` forwards what the locals hold.
    const defs =
        \\class A; def foo(a: 1); a; end; end
        \\class B < A; def foo(a: 9); super; end; end
        \\
    ;
    try testing.expectEqual(Value.fromInt(9), try vm.evalString(mem, defs ++ "B.new.foo"));
    try testing.expectEqual(Value.fromInt(3), try vm.evalString(mem, defs ++ "B.new.foo(a: 3)"));
}

test "keyword parameters report CRuby's arity" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // All the keywords count as the one hash CRuby counts them as, and a method that
    // demands none of them reports the negated form.
    try testing.expectEqual(Value.fromInt(1), try vm.evalString(mem, "def foo(a:, b:); end; method(:foo).arity"));
    try testing.expectEqual(Value.fromInt(1), try vm.evalString(mem, "def foo(a:, b: 1); end; method(:foo).arity"));
    try testing.expectEqual(Value.fromInt(-1), try vm.evalString(mem, "def foo(a: 1); end; method(:foo).arity"));
    try testing.expectEqual(Value.fromInt(-2), try vm.evalString(mem, "def foo(x, a: 1); end; method(:foo).arity"));
}

test "keywords past the argument-register window slide across registers and stack slots" {
    const mem = testing.allocator;

    try expectStringEval(mem,
        \\def foo a, b, c, d = 1, e:, f:, g:, h:
        \\  [a, b, c, d, e, f, g, h]
        \\end
        \\foo(10, 20, 30, e: 5, f: 6, g: 7, h: 8).inspect
    , "[10, 20, 30, 1, 5, 6, 7, 8]");

    try expectStringEval(mem,
        \\def foo a, b, c, d = 1, e:, f:, g:, h:
        \\  [a, b, c, d, e, f, g, h]
        \\end
        \\foo(10, 20, 30, 40, e: 5, f: 6, g: 7, h: 8).inspect
    , "[10, 20, 30, 40, 5, 6, 7, 8]");

    try expectStringEval(mem,
        \\def install src, dest, mode: nil, owner: nil, group: nil, preserve: nil, noop: nil, verbose: nil
        \\  [src, dest, mode, owner, group, preserve, noop, verbose]
        \\end
        \\[
        \\  install("s", "d"),
        \\  install("s", "d", verbose: true),
        \\  install("s", "d", mode: 420, verbose: true),
        \\  install("s", "d", **{mode: 420, verbose: true}),
        \\  install("s", "d", mode: 420, owner: "root", group: "wheel", preserve: true, noop: false, verbose: true)
        \\].inspect
    , "[[\"s\", \"d\", nil, nil, nil, nil, nil, nil], [\"s\", \"d\", nil, nil, nil, nil, nil, true], [\"s\", \"d\", 420, nil, nil, nil, nil, true], [\"s\", \"d\", 420, nil, nil, nil, nil, true], [\"s\", \"d\", 420, \"root\", \"wheel\", true, false, true]]");

    try expectStringEval(mem,
        \\def foo a, *r, b:, c:, d:, e:, f:, g:, h:
        \\  [a, r, b, c, d, e, f, g, h]
        \\end
        \\foo(1, 2, 3, b: 10, c: 20, d: 30, e: 40, f: 50, g: 60, h: 70).inspect
    , "[1, [2, 3], 10, 20, 30, 40, 50, 60, 70]");
}

test "optional positionals past the argument-register window slide across registers and stack slots" {
    const mem = testing.allocator;

    try expectStringEval(mem,
        \\def foo a = 1, b = 2, c = 3, d = 4, e = 5, f = 6, g = 7, h = 8
        \\  [a, b, c, d, e, f, g, h]
        \\end
        \\[
        \\  foo(),
        \\  foo(10),
        \\  foo(10, 20, 30, 40, 50, 60, 70),
        \\  foo(10, 20, 30, 40, 50, 60, 70, 80)
        \\].inspect
    , "[[1, 2, 3, 4, 5, 6, 7, 8], [10, 2, 3, 4, 5, 6, 7, 8], [10, 20, 30, 40, 50, 60, 70, 8], [10, 20, 30, 40, 50, 60, 70, 80]]");

    try expectStringEval(mem,
        \\def foo a = 1, b = 2, c = 3, d = 4, e = 5, f = 6, g = 7, h = 8, i = 9, j = 10
        \\  [a, b, c, d, e, f, g, h, i, j]
        \\end
        \\[
        \\  foo(),
        \\  foo(10, 20, 30, 40, 50, 60, 70),
        \\  foo(10, 20, 30, 40, 50, 60, 70, 80),
        \\  foo(10, 20, 30, 40, 50, 60, 70, 80, 90),
        \\  foo(10, 20, 30, 40, 50, 60, 70, 80, 90, 100)
        \\].inspect
    , "[[1, 2, 3, 4, 5, 6, 7, 8, 9, 10], [10, 20, 30, 40, 50, 60, 70, 8, 9, 10], [10, 20, 30, 40, 50, 60, 70, 80, 9, 10], [10, 20, 30, 40, 50, 60, 70, 80, 90, 10], [10, 20, 30, 40, 50, 60, 70, 80, 90, 100]]");

    try expectStringEval(mem,
        \\def foo req1, req2, a = 1, b = 2, c = 3, d = 4, e = 5, f = 6, g = 7, h = 8
        \\  [req1, req2, a, b, c, d, e, f, g, h]
        \\end
        \\[
        \\  foo("r1", "r2"),
        \\  foo("r1", "r2", 10, 20, 30, 40, 50),
        \\  foo("r1", "r2", 10, 20, 30, 40, 50, 60),
        \\  foo("r1", "r2", 10, 20, 30, 40, 50, 60, 70, 80)
        \\].inspect
    , "[[\"r1\", \"r2\", 1, 2, 3, 4, 5, 6, 7, 8], [\"r1\", \"r2\", 10, 20, 30, 40, 50, 6, 7, 8], [\"r1\", \"r2\", 10, 20, 30, 40, 50, 60, 7, 8], [\"r1\", \"r2\", 10, 20, 30, 40, 50, 60, 70, 80]]");

    try expectStringEval(mem,
        \\def foo a = 1, b = 2, c = 3, d = 4, e = 5, f = 6, g = 7, h = 8, kw: 99
        \\  [a, b, c, d, e, f, g, h, kw]
        \\end
        \\[
        \\  foo(),
        \\  foo(kw: 42),
        \\  foo(10, kw: 42),
        \\  foo(10, 20, 30, 40, 50, 60, 70, kw: 42),
        \\  foo(10, 20, 30, 40, 50, 60, 70, 80, kw: 42)
        \\].inspect
    , "[[1, 2, 3, 4, 5, 6, 7, 8, 99], [1, 2, 3, 4, 5, 6, 7, 8, 42], [10, 2, 3, 4, 5, 6, 7, 8, 42], [10, 20, 30, 40, 50, 60, 70, 8, 42], [10, 20, 30, 40, 50, 60, 70, 80, 42]]");
}

test "a `**` parameter sweeps up the keywords the method does not declare" {
    const mem = testing.allocator;

    try expectStringEval(mem,
        \\def m(a, b = 2, *r, z, k: 1, **kw) = [a, b, r, z, k, kw.to_a]
        \\[m(1, 9), m(1, 2, 3, 4, 5, k: 6, j: 7), m(1, 2, **{"s" => 3, k: 4})].inspect
    , "[[1, 2, [], 9, 1, []], [1, 2, [3, 4], 5, 6, [[:j, 7]]], [1, 2, [], 2, 4, [[\"s\", 3]]]]");

    // Through a splat, a forward, a wide call, and a bare `super`, which hands the
    // swept keywords on ahead of the declared ones.
    try expectStringEval(mem,
        \\def m(*a, **kw) = [a.size, kw.to_a]
        \\def f(...) = m(...)
        \\class P; def s(*a, **kw) = [a, kw.to_a]; end
        \\class C < P; def s(x, *r, k: 1, **kw) = super; end
        \\[m(*[1, 2], k: 3), f(1, k: 2), m(*(1..10).to_a, k: 1), C.new.s(1, 2, k: 3, j: 4)].inspect
    , "[[2, [[:k, 3]]], [1, [[:k, 2]]], [10, [[:k, 1]]], [[1, 2], [[:j, 4], [:k, 3]]]]");

    // A `**` parameter never makes the keywords positional, and a method declaring
    // keywords past a rest still rejects the ones it does not know.
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    for ([_][]const u8{
        "def m(**kw) = kw; m(1)",
        "def m(*a, k: 1) = a; m(1, j: 2)",
        "def m(a, k:, **kw) = a; m(1, j: 2)",
    }) |src| {
        _ = try vm.expectRaises(mem, vm.eArgumentError(), src);
    }
}

test "keywords ride through a `...` forward onto the callee's own slots" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The forwarding site names no keywords itself, so the names come from the
    // frame's own incoming call. Digits again, so a misplaced value is visible.
    const defs =
        \\def foo(a: 1, b: 2, c: 3); a * 100 + b * 10 + c; end
        \\def fwd(...); foo(...); end
        \\def twice(...); fwd(...); end
        \\
    ;
    try testing.expectEqual(Value.fromInt(123), try vm.evalString(mem, defs ++ "fwd"));
    try testing.expectEqual(Value.fromInt(183), try vm.evalString(mem, defs ++ "fwd(b: 8)"));
    try testing.expectEqual(Value.fromInt(987), try vm.evalString(mem, defs ++ "fwd(c: 7, a: 9, b: 8)"));
    // Two hops: each forward's names are recovered by walking out of them all.
    try testing.expectEqual(Value.fromInt(183), try vm.evalString(mem, defs ++ "twice(b: 8)"));

    // Required keywords and positionals travel the same way.
    try testing.expectEqual(Value.fromInt(6), try vm.evalString(mem,
        \\def req(a:, b:); a - b; end
        \\def fwd(...); req(...); end
        \\fwd(b: 4, a: 10)
    ));
    try testing.expectEqual(Value.fromInt(15), try vm.evalString(mem,
        \\def pos(x, y, a: 1); (x + y) * a; end
        \\def fwd(...); pos(...); end
        \\fwd(1, 2, a: 5)
    ));

    // `Class#new` is `def new(...)`, so this is the case that made keyword
    // `initialize` unreachable.
    try testing.expectEqual(Value.fromInt(15), try vm.evalString(mem,
        \\class Point
        \\  def initialize(x: 1, y: 2); @x = x; @y = y; end
        \\  def key; @x * 10 + @y; end
        \\end
        \\Point.new(y: 5).key
    ));

    // The errors are the callee's, reported as CRuby words them.
    const ex = try vm.expectRaises(mem, vm.eArgumentError(),
        \\def foo(a:, b: 1); end
        \\def fwd(...); foo(...); end
        \\fwd
    );
    try testing.expectEqualStrings("missing keyword: :a", ex.getMessageSlice().?);

    const ex2 = try vm.expectRaises(mem, vm.eArgumentError(),
        \\def foo(a: 1); end
        \\def fwd(...); foo(...); end
        \\fwd(c: 1)
    );
    try testing.expectEqualStrings("unknown keyword: :c", ex2.getMessageSlice().?);
}

test "a forward with a leading argument passes the keywords on by name" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `foo(0, ...)` reifies the tail into an Array and splats it, with the keywords
    // split back out into a `**` Hash on its end.
    try @import("../../array.zig").expectInts(&.{ 0, 5 }, try vm.evalString(mem,
        \\def foo(x, a: 1); [x, a]; end
        \\def fwd(...); foo(0, ...); end
        \\fwd(a: 5)
    ));
}

test "an initialize full of ivar writes leaves them on the instance" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Five names, which the capacity estimate reads off `initialize` — so this stays
    // embedded, and the growth path is exercised by the spill test below instead.
    const result = (try vm.evalString(mem,
        \\ class Foo
        \\   def initialize a, b
        \\     @a = a
        \\     @b = b
        \\     @c = a + b
        \\     @d = 4
        \\     @e = 5
        \\   end
        \\   def read; [@a, @b, @c, @d, @e]; end
        \\ end
        \\ Foo.new(1, 2).read
    )).cast(RArray);

    const want = [_]i64{ 1, 2, 3, 4, 5 };
    for (0..5, want) |n, w| {
        try testing.expectEqual(Value.fromInt(w), result.get(@intCast(n)));
    }
}

test "an estimated object is wide enough that its ivars never spill" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem,
        \\ class Foo
        \\   def initialize
        \\     @a = 1
        \\     @b = 2
        \\     @c = 3
        \\     @d = 4
        \\     @e = 5
        \\   end
        \\ end
        \\ Foo.new
    );

    try testing.expectEqual(5, result.cast(object.RObject).capacity());
    try testing.expectEqual(FieldLayout.embedded, result.cast(object.RObject).shape().layout);
}

test "a getiv reads back what a setiv wrote, embedded and spilled alike" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `Foo` is estimated at two slots, so `@c` spills — and the reader has to find all
    // three through whichever layout the object ended up in.
    const result = try vm.evalString(mem,
        \\ class Foo
        \\   def initialize
        \\     @a = 1
        \\     @b = 2
        \\   end
        \\   def grow
        \\     @c = 3
        \\   end
        \\   def all
        \\     @a + @b + @c
        \\   end
        \\ end
        \\ f = Foo.new
        \\ f.grow
        \\ f.all
    );

    try testing.expectEqual(Value.fromInt(6), result);
}

test "a getiv on an unset name answers nil rather than raising" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Two receivers with nothing in common: an object that has field storage but not
    // this name, and top-level `self`, which is nil and has no storage at all. The
    // read cannot raise for either — the shape-tree miss is what answers.
    try testing.expectEqual(Value.qnil, try vm.evalString(mem,
        \\ class Foo
        \\   def initialize
        \\     @a = 1
        \\   end
        \\   def nope
        \\     @nope
        \\   end
        \\ end
        \\ Foo.new.nope
    ));

    try testing.expectEqual(Value.qnil, try vm.evalString(mem, "@never_set"));
}

test "a setiv on a receiver without field storage raises out of the interpreter" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A fixnum is a bit pattern with nowhere to put an ivar, so the interpreter has to
    // surface that rather than storing into the void. It arrives as `FrozenError`,
    // because an immediate is frozen and that is the answer CRuby gives here too.
    // Reached through a method on `Integer` because top-level `self` is `main`, which
    // does have storage.
    _ = try vm.expectRaises(mem, vm.eFrozenError(),
        \\class Integer
        \\  def stash; @a = 1; end
        \\end
        \\5.stash
    );
}

test "a frozen class raises FrozenError from def, where a rescue can catch it" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The raise has to reach the rescue table. A bare `try` out of the opcode would
    // leave the VM entirely, and no `rescue` in the program could ever see it.
    const caught = try vm.evalString(mem,
        \\class Sealed
        \\end
        \\Sealed.freeze
        \\begin
        \\  class Sealed
        \\    def late; 1; end
        \\  end
        \\  "reached the body"
        \\rescue FrozenError => e
        \\  e.message
        \\end
    );
    try testing.expectEqualStrings("can't modify frozen Class: Sealed", caught.cast(RString).slice());
}

test "a frozen object raises FrozenError from a singleton def" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const caught = try vm.evalString(mem,
        \\o = Object.new
        \\o.freeze
        \\begin
        \\  def o.solo; 1; end
        \\  "reached the body"
        \\rescue FrozenError => e
        \\  e.message
        \\end
    );
    try testing.expectEqualStrings("can't modify frozen Object", caught.cast(RString).slice());
}

test "top-level self is main, a plain Object that prints as main" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const got = try vm.evalString(mem,
        \\ self.class == Object && self.to_s == "main" && self.inspect == "main"
    );
    try testing.expectEqual(Value.qtrue, got);
}

test "a top-level ivar lands on main rather than nowhere" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // With `self` nil there was nothing to store into and `@x` read back nil forever.
    // `main` has field storage like any other object, so the top level does too.
    try testing.expectEqual(Value.fromInt(7), try vm.evalString(mem,
        \\@x = 7
        \\@x
    ));
}

test "Object.new makes an instance of the class it was sent to" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem, "Object.new.class == Object");

    try testing.expectEqual(Value.qtrue, result);
}

test "the arity check for new lands on initialize, not on new" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `Class#new` is arity -1 and takes anything; `BasicObject#initialize` is arity 0
    // and takes nothing. Ruby's split, and the reason `new` needs no varargs machinery
    // of its own: the forwarding is unconditional and the initializer does the
    // rejecting, which is exactly what a user-defined `initialize` will do later.
    _ = try vm.expectRaises(mem, vm.eArgumentError(), "Object.new(1)");
}

test "new stamps the receiver's class, not the class the allocator was registered on" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const res = vm.evalString(mem, "class Foo; end; Foo.new.class == Foo");
    try testing.expectEqual(Value.qtrue, res);
}

test "a class with no allocator refuses rather than inheriting one" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Undefining has to beat inheriting: everything descends from `BasicObject`, which
    // *does* have an allocator, so a class that merely left the slot empty would hand
    // `Integer.new` a plain object. `Module` is here too: its `new` builds a real
    // module cell, but minting a non-module cell that claims `Module` as its class
    // would make `isModule` disagree with a value's own header.
    for ([_][]const u8{ "Integer.new", "NilClass.allocate", "Module.allocate" }) |src| {
        const name = src[0..std.mem.indexOfScalar(u8, src, '.').?];
        var msg: [64]u8 = undefined;
        const ex = try vm.expectRaises(mem, vm.eTypeError(), src);
        try testing.expectEqualStrings(try std.fmt.bufPrint(&msg, "allocator undefined for {s}", .{name}), ex.getMessageSlice().?);
    }
}

test "a parameter survives a constant reference earlier in the same body" {
    const mem = testing.allocator;

    try testing.expectEqual(Value.fromInt(9), try evalSource(mem,
        \\def f(n)
        \\  Object
        \\  n + 2
        \\end
        \\f(7)
    ));

    // Recursion as well, where self is live across the constant reference too — which
    // is what makes the allocator pick a *different* register to clobber.
    try testing.expectEqual(Value.fromInt(55), try evalSource(mem,
        \\def fib(n)
        \\  Object
        \\  if n < 2
        \\    n
        \\  else
        \\    fib(n-2) + fib(n-1)
        \\  end
        \\end
        \\fib(10)
    ));
}

test "a spilled program computes what the unspilled one does" {
    const mem = testing.allocator;

    // Spilling is a property of the allocator's *inputs*, not of the program: the same
    // source that fits in eight registers has to give the same answer in one. So rather
    // than assert on any particular spill decision, run each fixture at every register
    // count from one up to the default and require one answer throughout. Every count in
    // between is a different set of spill choices — different intervals evicted,
    // different slots, different reload placement — and any one of them getting a
    // different answer is a lowering bug the eight-register path would never show.
    //
    // The shapes here are chosen for the parts of the lowering that spilling touches:
    // a straight line (store at def, reload at use), a loop and a diamond (parallel
    // copies with memory endpoints), calls (survivor push runs and a spilled result),
    // blocks (spill slots biased past the env area), and a class body.
    const cases = [_]struct { src: []const u8, want: Value }{
        .{ .src =
        \\ a = 1
        \\ b = 2
        \\ c = a + b
        \\ d = c + a
        \\ e = d + b
        \\ a + b + c + d + e
        , .want = Value.fromInt(1 + 2 + 3 + 4 + 6) },

        .{ .src =
        \\ i = 10
        \\ acc = 0
        \\ while i > 0
        \\   acc = acc + i
        \\   i = i - 1
        \\ end
        \\ acc
        , .want = Value.fromInt(55) },

        // Two locals swapping around the back edge, which is the parallel copy that
        // actually needs its cycle broken — and at one register both endpoints are in
        // memory.
        .{ .src =
        \\ x = 1
        \\ y = 2
        \\ n = 5
        \\ while n > 0
        \\   t = x
        \\   x = y
        \\   y = t
        \\   n = n - 1
        \\ end
        \\ x * 10 + y
        , .want = Value.fromInt(21) },

        .{ .src =
        \\ a = 3
        \\ b = 4
        \\ if a < b
        \\   c = a + b
        \\ else
        \\   c = a - b
        \\ end
        \\ c * 2
        , .want = Value.fromInt(14) },

        .{ .src =
        \\ a = 1
        \\ a += 2
        \\ a -= 1
        \\ a *= 5
        \\ a
        , .want = Value.fromInt(10) },

        .{ .src =
        \\ def three a, b, c
        \\   a + b + c
        \\ end
        \\ x = 1
        \\ y = 2
        \\ z = 3
        \\ three x, y, z
        , .want = Value.fromInt(6) },

        // A block: the frame has an env area, so a spill slot landing on slot zero would
        // overwrite the local the block reads through its `ep`.
        .{ .src =
        \\ def twice
        \\   yield
        \\   yield
        \\ end
        \\ sum = 0
        \\ acc = 5
        \\ twice { sum = sum + 1 }
        \\ sum + acc
        , .want = Value.fromInt(7) },

        .{ .src =
        \\ class Foo
        \\   def bar a
        \\     a + 1
        \\   end
        \\ end
        \\ f = Foo.new
        \\ n = 41
        \\ f.bar n
        , .want = Value.fromInt(42) },

        // The block's `self` is the *creator's*, not the yielding frame's: `three`
        // resolves on the Foo, while the frame running the `yield` is a Helper.
        .{ .src =
        \\ class Helper
        \\   def each
        \\     yield
        \\   end
        \\ end
        \\ class Foo
        \\   def three
        \\     3
        \\   end
        \\   def run
        \\     h = Helper.new
        \\     n = 0
        \\     h.each { n = three }
        \\     n
        \\   end
        \\ end
        \\ Foo.new.run
        , .want = Value.fromInt(3) },
    };

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    for (cases) |f| {
        const got = try vm.evalString(mem, f.src);
        try testing.expectEqual(f.want, got);
    }
}

test "we can use interpolated strings" {
    const mem = testing.allocator;

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem, "bar = \"hello\"; \"foo #{bar} baz\"");
    try testing.expectEqualStrings("foo hello baz", result.cast(RString).slice());
}

test "interpolation stringifies every part, whatever position it is in" {
    const mem = testing.allocator;

    // Leading and trailing interpolation: the fold has to stringify the first part
    // too, not just the ones it concatenates onto an accumulator.
    try expectStringEval(mem, "x = 1; \"#{x} trailing\"", "1 trailing");
    try expectStringEval(mem, "x = 1; \"leading #{x}\"", "leading 1");
    try expectStringEval(mem, "x = 1; \"#{x}\"", "1");
    try expectStringEval(mem, "a = 1; b = 2; \"#{a}#{b}\"", "12");

    // Non-String parts go through `to_s`, and an interpolation is a full
    // expression, not just a variable read.
    try expectStringEval(mem, "\"n = #{1 + 2}\"", "n = 3");
    try expectStringEval(mem, "\"#{nil}|#{:sym}\"", "|sym");
}

test "interpolation survives a to_s that does not return a String" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `anytostring`'s reason to exist: `to_s` is user-definable, so the value it
    // hands back may not be a String. CRuby falls back to the `#<Name:0xADDR>`
    // form rather than raising, and so do we.
    const result = try vm.evalString(mem,
        \\ class Bad
        \\   def to_s
        \\     5
        \\   end
        \\ end
        \\ "v = #{Bad.new}"
    );
    const text = result.cast(RString).slice();
    try testing.expect(std.mem.startsWith(u8, text, "v = #<Bad:0x"));
    try testing.expect(std.mem.endsWith(u8, text, ">"));
}

test "the frozen_string_literal comment reaches the objects a program hands out" {
    const mem = testing.allocator;

    // End to end: prism reads the comment, the compiler picks the emission shape, and
    // publishing decides whether the pool's `RString` is the one the program sees.
    try expectStringEval(mem, "# frozen_string_literal: true\n\"x\".frozen?.to_s", "true");
    try expectStringEval(mem, "\"x\".frozen?.to_s", "true");
    try expectStringEval(mem, "# frozen_string_literal: false\n\"x\".frozen?.to_s", "false");

    // Interned, so two frozen occurrences are one object, in one sequence or two.
    try expectStringEval(mem, "# frozen_string_literal: true\n\"x\".equal?(\"x\").to_s", "true");
    try expectStringEval(mem, "# frozen_string_literal: true\ndef m = \"x\"\nm.equal?(\"x\").to_s", "true");
    try expectStringEval(mem, "# frozen_string_literal: false\n\"x\".equal?(\"x\").to_s", "false");
    try expectStringEval(mem, "# frozen_string_literal: false\n\"x\".freeze.equal?(\"x\".freeze).to_s", "true");

    // Adjacent literals follow the comment because they are joined into one literal;
    // an interpolation never does, because it always allocates.
    try expectStringEval(mem, "# frozen_string_literal: true\nx = \"a\" \"b\"\nx.frozen?.to_s", "true");
    try expectStringEval(mem, "# frozen_string_literal: false\nx = \"a\" \"b\"\nx.frozen?.to_s", "false");
    try expectStringEval(mem, "# frozen_string_literal: true\n\"n=#{1 + 1}\".frozen?.to_s", "false");
    try expectStringEval(mem, "# frozen_string_literal: true\ns = \"q\"\n\"#{s}\".equal?(s).to_s", "false");
}

test "respond_to? reflects whether a method resolves on the receiver" {
    const mem = testing.allocator;

    // A method that exists, one that does not, and a String name rather than a Symbol.
    try expectStringEval(mem, "1.respond_to?(:+).to_s", "true");
    try expectStringEval(mem, "1.respond_to?(:no_such_method).to_s", "false");
    try expectStringEval(mem, "1.respond_to?(\"+\").to_s", "true");

    // Inherited (Kernel) and self-defined methods both resolve.
    try expectStringEval(mem, "\"x\".respond_to?(:frozen?).to_s", "true");
    try expectStringEval(mem, "class C; def foo; end; end\nC.new.respond_to?(:foo).to_s", "true");
    try expectStringEval(mem, "class C; def foo; end; end\nC.new.respond_to?(:bar).to_s", "false");
}

test "File.dirname strips the last path component" {
    const mem = testing.allocator;
    try expectStringEval(mem, "File.dirname(\"/a/b/c.rb\")", "/a/b");
    try expectStringEval(mem, "File.dirname(\"foo.rb\")", ".");
    try expectStringEval(mem, "File.dirname(\"/x\")", "/");
    try expectStringEval(mem, "File.dirname(\"a/b\")", "a");
}

test "multiple assignment distributes a static right-hand side" {
    const mem = testing.allocator;
    try expectStringEval(mem, "a, b = 1, 2\n\"#{a} #{b}\"", "1 2");
    // The whole RHS is evaluated before any target is written, so this swaps.
    try expectStringEval(mem, "a, b = 1, 2\na, b = b, a\n\"#{a} #{b}\"", "2 1");
    // Fewer values than targets pads with nil; more values are discarded.
    try expectStringEval(mem, "a, b, c = 1, 2\nc.inspect", "nil");
    try expectStringEval(mem, "a, b = 1, 2, 3\n\"#{a} #{b}\"", "1 2");
    // The expression's value is the RHS array.
    try expectStringEval(mem, "x = (a, b = 7, 8)\nx.length.to_s", "2");
}

test "multiple assignment writes index targets with []=" {
    const mem = testing.allocator;

    // Both sections are written, static RHS and dynamic RHS alike.
    try expectStringEval(mem, "a = [0, 0, 0]\na[0], a[1] = 1, 2\na.inspect", "[1, 2, 0]");
    try expectStringEval(mem, "a = [0, 0, 0]\nb = [8, 9]\na[0], a[2] = b\na.inspect", "[8, 0, 9]");

    // The indexes are arbitrary expressions, and `[]=` is a real send, so any
    // receiver that defines it works.
    try expectStringEval(mem, "a = [1, 2, 3]\ni = 0\nr = 2\na[i], a[r] = a[r], a[i]\na.inspect", "[3, 2, 1]");
    try expectStringEval(mem, "h = {}\nh[:x], h[:y] = 1, 2\n\"#{h[:x]} #{h[:y]}\"", "1 2");

    // Index targets mix with the other sections: a splat target between them,
    // and a nested destructure holding one.
    try expectStringEval(mem, "a = [0, 0, 0, 0]\na[0], *r, a[3] = 1, 2, 3, 4\n\"#{a.inspect} #{r.inspect}\"", "[1, 0, 0, 4] [2, 3]");
    try expectStringEval(mem, "a = [0, 0]\nx, (a[0], a[1]) = 1, [2, 3]\n\"#{x} #{a.inspect}\"", "1 [2, 3]");

    // Past the end of the RHS an index target stores nil, like a name would.
    try expectStringEval(mem, "a = [0, 0]\na[0], a[1] = [5]\na.inspect", "[5, nil]");
}

test "multiple assignment evaluates index receivers and indexes before the RHS" {
    const mem = testing.allocator;

    // Ruby's order is every target's receiver and indexes left to right, then
    // the right-hand side, then the stores.
    const src =
        \\class T
        \\  def []=(i, v)
        \\    $log << "set#{i}"
        \\  end
        \\end
        \\$log = []
        \\def recv
        \\  $log << "recv"
        \\  T.new
        \\end
        \\def idx(n)
        \\  $log << "idx#{n}"
        \\  n
        \\end
        \\def val(n)
        \\  $log << "val#{n}"
        \\  n
        \\end
        \\recv[idx(1)], recv[idx(2)] = val(1), val(2)
        \\$log.join(" ")
    ;
    try expectStringEval(mem, src, "recv idx1 recv idx2 val1 val2 set1 set2");
}

test "a regexp literal is one shared object; an interpolated one is fresh each time" {
    const mem = testing.allocator;

    // Compiled once when the constant pool is materialized, so every evaluation
    // hands back the same `Regexp` — which is what makes `/x/` cheap in a loop.
    try expectStringEval(mem, "def f\n  /a(b)c/\nend\nf.equal?(f).to_s", "true");

    // `/#{...}/` compiles its pattern on every evaluation, so it cannot be.
    try expectStringEval(mem, "x = \"a\"\ndef f(x)\n  /#{x}/\nend\nf(x).equal?(f(x)).to_s", "false");
}

test "the backref globals read the last match" {
    const mem = testing.allocator;

    // `$~` is a plain global; the rest are `getbackref`, which reads it.
    try expectStringEval(mem, "\"hello world\" =~ /(\\w+)\\s(\\w+)/\n$2", "world");
    try expectStringEval(mem, "\"hello\" =~ /e(l+)/\n$&", "ell");
    try expectStringEval(mem, "\"hello\" =~ /e(l+)/\n$`", "h");
    try expectStringEval(mem, "\"hello\" =~ /e(l+)/\n$'", "o");
    try expectStringEval(mem, "\"hello\" =~ /e(l+)/\n$+", "ll");
    // No match at all, and a group that did not take part, are both nil.
    try expectStringEval(mem, "\"hello\" =~ /q/\n$1.inspect", "nil");
    try expectStringEval(mem, "\"a\" =~ /(a)(z)?/\n$2.inspect", "nil");
    // Numbers past the last group read as nil rather than raising.
    try expectStringEval(mem, "\"a\" =~ /(a)/\n$9.inspect", "nil");
}

test "an interpolated regexp matches, and reports a bad pattern as RegexpError" {
    const mem = testing.allocator;

    try expectStringEval(mem, "x = \"b\"\n/a#{x}c/.match?(\"xabcx\").to_s", "true");
    try expectStringEval(mem, "x = \"b\"\n/a#{x}c/.source", "abc");
    // Adjacent literals with nothing to interpolate still fold to one literal.
    try expectStringEval(mem, "/a#{\"b\"}c/.source", "abc");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    _ = try vm.expectRaises(mem, vm.eRegexpError(), "x = \"(\"\n/#{x}/");
}

test "interpolating a String does not consult to_s, whatever the program redefined" {
    const mem = testing.allocator;

    // The whole point: `String#to_s` is redefined and never runs, because CRuby's
    // `objtostring` opens with `TYPE(recv) == T_STRING` and returns the receiver without
    // a method lookup.
    const redefined = "class String\n  def to_s\n    \"hahaha\"\n  end\nend\n";
    try expectStringEvalAllowingRedef(mem, redefined ++ "x = \"foo\"\n\"hello #{x} world\"", "hello foo world");

    // The type test is on the object's layout, so a singleton `to_s` is skipped too —
    // there is no method lookup for it to be found by.
    try expectStringEvalAllowingRedef(mem,
        \\s = +"plain"
        \\def s.to_s
        \\  "singleton"
        \\end
        \\"a#{s}b"
    , "aplainb");

    // The guard must not over-apply. Every other type dispatches as before: CRuby's
    // remaining `objtostring` arms are guarded by "is `to_s` still the built-in", so
    // they never disagree with a plain dispatch.
    try expectStringEvalAllowingRedef(mem, "class Symbol\n  def to_s\n    \"SYM\"\n  end\nend\n\"a#{:q}b\"", "aSYMb");
    try expectStringEvalAllowingRedef(mem, "class NilClass\n  def to_s\n    \"NIL\"\n  end\nend\n\"a#{nil}b\"", "aNILb");

    // A String still comes back as a fresh mutable copy — the phi hands `val` itself to
    // the tail, so the `dup` after the fold is what keeps `"#{s}"` from being `s`.
    try expectStringEvalAllowingRedef(mem, redefined ++ "s = \"q\"\n\"#{s}\".equal?(s).to_s", "false");
    try expectStringEvalAllowingRedef(mem, "# frozen_string_literal: true\n" ++ redefined ++ "s = \"q\"\n\"#{s}\".frozen?.to_s", "false");
}

test "a frozen literal is the object in the ISeq's pool, and a mutable one is not" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const list = (try vm.evalString(mem,
        \\# frozen_string_literal: true
        \\ def fun
        \\   "pooled"
        \\ end
        \\ [method(:fun), fun]
    )).cast(RArray);

    const iseq = (try list.get(0)).cast(RMethodObj).entry.cast(RMethod).body().iseq().cast(RISeq);
    const result = try list.get(1);

    // `ldrimm` reads the pool, so the value the program returns *is* the pool entry —
    // which is what makes freezing it at publish load-bearing rather than cosmetic.
    const pooled = iseq.constSlice()[0];
    try testing.expectEqual(pooled, result);
    try testing.expect(result.isFrozen());
    try testing.expectEqualStrings("pooled", result.cast(RString).slice());
}

test "we can expand arrays" {
    const mem = testing.allocator;

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem, "a = [1, 2, 3]; b, c, d = a; b + c + d");
    try testing.expectEqual(Value.fromInt(6), result);
}

test "constant target node" {
    const mem = testing.allocator;

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem, "A, B = 1, 2; A + B");
    try testing.expectEqual(Value.fromInt(3), result);
}

test "array target" {
    const mem = testing.allocator;

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem, "foo = []; foo[0] ||= 123; foo[0]");
    try testing.expectEqual(Value.fromInt(123), result);
}

test "array with splat" {
    const mem = testing.allocator;

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem, "foo = [1,2].freeze; bar = [*foo]; bar << 3; bar[0] + bar[1] + bar[2]");
    try testing.expectEqual(Value.fromInt(6), result);
}

test "a splat of a non-Array does not alias the Array its to_a returned" {
    const mem = testing.allocator;

    // The test above covers the Array arm, which dups. This is the other arm:
    // `coerce_to_a` hands `to_a`'s result straight back, and an object is free to
    // return an Array it keeps, so the dup has to happen here too. Without it the
    // literal *is* the source — CRuby's `splatarray true` copies for the same reason.
    try expectStringEval(mem,
        \\SRC = [1, 2]
        \\o = Object.new
        \\def o.to_a; SRC; end
        \\lit = [*o]
        \\lit << 9
        \\"#{lit.inspect} #{SRC.inspect} #{lit.equal?(SRC)}"
    , "[1, 2, 9] [1, 2] false");

    // Same source, reached instead through the args that trail a splat, which the
    // compiler folds on with `Primitive.rb_builtin_ary_push`.
    try expectStringEval(mem,
        \\SRC = [1, 2]
        \\o = Object.new
        \\def o.to_a; SRC; end
        \\def foo(*a); a; end
        \\"#{foo(0, *o, 9).inspect} #{SRC.inspect}"
    , "[0, 1, 2, 9] [1, 2]");

    // And a frozen source, which that fold used to mutate in place without raising.
    try expectStringEval(mem,
        \\SRC = [1, 2].freeze
        \\o = Object.new
        \\def o.to_a; SRC; end
        \\def foo(*a); a; end
        \\"#{foo(0, *o, 9).inspect} #{SRC.inspect}"
    , "[0, 1, 2, 9] [1, 2]");
}

test "a monkeypatched Array#<< cannot reach the splat fold" {
    const mem = testing.allocator;

    // `Array#<<` and `Primitive.rb_builtin_ary_push` are one function, but only the
    // method arrives through dispatch: the primitive is resolved at compile time, so
    // redefining `<<` cannot change what a splat call appends with.
    try expectStringEvalAllowingRedef(mem,
        \\class Array
        \\  def <<(x); raise "nope"; end
        \\end
        \\def foo(*a); a; end
        \\foo(0, *[1, 2], 9).inspect
    , "[0, 1, 2, 9]");
}

test "index operator write node" {
    const mem = testing.allocator;

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem, "foo = [1]; foo[0] += 123; foo[0]");
    try testing.expectEqual(Value.fromInt(124), result);
}

test "constant defined" {
    const mem = testing.allocator;

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `YJIT` is not a constant under `RubyVM`, so this is `nil` (not `false`):
    // `defined?` yields the type-name string or `nil`, never a boolean.
    const result = try vm.evalString(mem, "defined?(RubyVM::YJIT)");
    try testing.expectEqual(Value.qnil, result);

    try testing.expectEqual(Value.qnil, try vm.evalString(mem, "defined?(::Date)"));
    try testing.expectEqual(Value.qnil, try vm.evalString(mem, "defined?(::Date::Foo)"));
    try testing.expectEqualStrings("constant", (try vm.evalString(mem, "defined?(::Object)")).cast(RString).slice());
}

test "lambda is a callable Proc closing over its frame" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Created, stored, and called; `call`/`[]` both dispatch to the block body.
    try testing.expectEqual(Value.fromInt(4), try vm.evalString(mem, "f = ->(x) { x + 1 }; f.call(3)"));
    try testing.expectEqual(Value.fromInt(10), try vm.evalString(mem, "f = ->(x) { x * 2 }; f[5]"));

    // Captures a local from the enclosing frame.
    try testing.expectEqual(Value.fromInt(15), try vm.evalString(mem, "n = 10; f = ->(x) { x + n }; f.call(5)"));

    // A lambda is a Proc.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "(->{}).is_a?(Proc)"));
}

test "an optional parameter takes the caller's value when the call supplies one" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.fromInt(3), try vm.evalString(mem, "def foo(a, b = 1); a + b; end; foo(1, 2)"));
    try testing.expectEqual(Value.fromInt(2), try vm.evalString(mem, "def foo(a, b = 1); a + b; end; foo(1)"));
}

test "each missing optional runs its own default, in declaration order" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A default sees the parameters to its left, and sees an earlier optional's merged
    // value rather than its raw argument slot: `c` is `7 + 1` when only `a` is passed.
    const def = "def foo(a, b = 1, c = a + b); a * 100 + b * 10 + c; end; ";
    try testing.expectEqual(Value.fromInt(718), try vm.evalString(mem, def ++ "foo(7)"));
    try testing.expectEqual(Value.fromInt(729), try vm.evalString(mem, def ++ "foo(7, 2)"));
    try testing.expectEqual(Value.fromInt(723), try vm.evalString(mem, def ++ "foo(7, 2, 3)"));
}

test "an optional's default is not evaluated when the call supplies the argument" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The default has a side effect, so the count says whether it ran.
    try testing.expectEqual(Value.fromInt(1), try vm.evalString(mem,
        \\$n = 0
        \\def foo(a = ($n = $n + 1)); a; end
        \\foo(5)
        \\foo
        \\$n
    ));
}

test "an optional parameter reads nil before its own default runs" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Matches CRuby: the local is declared for the whole scope, so `b` in `b`'s own
    // default is the nil-filled local, not the unfilled argument slot.
    try testing.expectEqual(Value.qnil, try vm.evalString(mem, "def foo(b = b); b; end; foo"));
}

test "an optional's accepted argument count is a range" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectError(error.RubyException, vm.evalString(mem, "def foo(a, b = 1); end; foo"));
    try testing.expectError(error.RubyException, vm.evalString(mem, "def foo(a, b = 1); end; foo(1, 2, 3)"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\def foo(a, b = 1); end
        \\begin; foo(1, 2, 3); rescue ArgumentError => e
        \\  e.message == "wrong number of arguments (given 3, expected 1..2)"
        \\end
    ));
    // CRuby's signed convention: a range reports the lower bound as `-(min + 1)`.
    try testing.expectEqual(Value.fromInt(-2), try vm.evalString(mem, "def foo(a, b = 1); end; method(:foo).arity"));
}

test "a default expression may open a block, which closes over an earlier parameter" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The chain is emitted after the frame's env handle is established, which is what
    // lets a default contain a block at all.
    const def = "def foo(a, b = (n = 0; [1, 2].each { |x| n = n + x * a }; n)); b; end; ";
    try testing.expectEqual(Value.fromInt(9), try vm.evalString(mem, def ++ "foo(3)"));
    try testing.expectEqual(Value.fromInt(100), try vm.evalString(mem, def ++ "foo(3, 100)"));
}

test "a bare super forwards an optional's current value" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `b` forwards whatever it holds, so the override's own default reaches `A#foo`.
    const defs =
        \\class A; def foo(a, b = 1); a * 10 + b; end; end
        \\class B < A; def foo(a, b = 9); super; end; end
        \\
    ;
    try testing.expectEqual(Value.fromInt(19), try vm.evalString(mem, defs ++ "B.new.foo(1)"));
    try testing.expectEqual(Value.fromInt(12), try vm.evalString(mem, defs ++ "B.new.foo(1, 2)"));
}

test "an optional binds from the count that landed, not the one the site was written with" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A splat expands, `...` forwards a different width and `send` shifts its args
    // down, so the site's `CallInfo.argc` describes none of them. Each path fills
    // `absent` into the slots it left alone, and the default runs off that. Digits, so
    // a value bound to the wrong slot is visible.
    const def = "def foo(a, b = 1); a * 10 + b; end; ";
    const opt = "def foo(a: 1, b: 2); a * 10 + b; end; ";
    const fwd = "def bar(...); foo(...); end; ";
    for ([_]struct { src: []const u8, want: i64 }{
        .{ .src = def ++ "foo(*[1, 2])", .want = 12 },
        .{ .src = def ++ "foo(*[1])", .want = 11 },
        .{ .src = def ++ "send(:foo, 1)", .want = 11 },
        .{ .src = def ++ "send(:foo, 1, 2)", .want = 12 },
        .{ .src = def ++ fwd ++ "bar(1)", .want = 11 },
        .{ .src = def ++ fwd ++ "bar(1, 2)", .want = 12 },
        .{ .src = opt ++ fwd ++ "bar", .want = 12 },
        .{ .src = opt ++ fwd ++ "bar(b: 9)", .want = 19 },
        // The re-entrant path stages args itself, so it keeps the contract itself.
        .{ .src = def ++ "method(:foo).call(1)", .want = 11 },
        // A wide call followed by a narrow one: the slot the wide call filled has to
        // read absent the second time round, or the default is skipped.
        .{ .src = def ++ "r = 0; [[1, 2], [1]].each { |a| r = r * 100 + foo(*a) }; r", .want = 1211 },
    }) |case| {
        try testing.expectEqual(Value.fromInt(case.want), try vm.evalString(mem, case.src));
    }
}

test "a rest parameter gathers the width that landed, not the one the site was written with" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `*rest` reads past its declared slots, so it needs the width that landed rather
    // than the site's. Folded to digits, so the count and the order both show.
    const fold = "n = 0; r.each { |x| n = n * 10 + x }; n";
    const r0 = "def r0(*r); " ++ fold ++ "; end; ";
    const r1 = "def r1(a, *r); a * 1000 + (" ++ fold ++ "); end; ";
    const r2 = "def r2(a, *r, z); a * 10000 + (" ++ fold ++ ") * 10 + z; end; ";
    for ([_]struct { src: []const u8, want: i64 }{
        .{ .src = r0 ++ "r0(1, 2, 3)", .want = 123 },
        .{ .src = r0 ++ "send(:r0, 1, 2, 3)", .want = 123 },
        .{ .src = r0 ++ "send(:send, :r0, 1, 2, 3)", .want = 123 },
        .{ .src = r0 ++ "send(:r0)", .want = 0 },
        // A splat builds the Array at the boundary, but a splat into `send` resolves a
        // different callee and builds nothing — which is what the header flag is for.
        .{ .src = r0 ++ "r0(*[1, 2, 3])", .want = 123 },
        .{ .src = r0 ++ "send(:r0, *[1, 2, 3])", .want = 123 },
        .{ .src = r0 ++ "send(:r0, *[])", .want = 0 },
        // Wide enough to spill, so the gather reads the tail from the overflow slots.
        .{ .src = r0 ++ "r0(1, 2, 3, 4, 5, 6, 7, 8)", .want = 12345678 },
        .{ .src = r0 ++ "send(:r0, 1, 2, 3, 4, 5, 6, 7, 8)", .want = 12345678 },
        .{ .src = r0 ++ "send(:r0, *[1, 2, 3, 4, 5, 6, 7, 8])", .want = 12345678 },
        // A lead parameter, and a post the prologue pops back off the gathered Array.
        .{ .src = r1 ++ "r1(9, 1, 2)", .want = 9012 },
        .{ .src = r1 ++ "send(:r1, 9, 1, 2)", .want = 9012 },
        .{ .src = r1 ++ "send(:r1, 9)", .want = 9000 },
        .{ .src = r2 ++ "r2(9, 1, 2, 8)", .want = 90128 },
        .{ .src = r2 ++ "send(:r2, 9, 1, 2, 8)", .want = 90128 },
        .{ .src = r2 ++ "send(:r2, 9, 8)", .want = 90008 },
        // `...` forwards its own width, which each hop records for the next.
        .{ .src = r0 ++ "def b(...); r0(...); end; b(1, 2, 3)", .want = 123 },
        .{ .src = r0 ++ "def b(a, ...); r0(...); end; b(9, 1, 2)", .want = 12 },
        .{ .src = r0 ++ "def b(...); r0(...); end; def c(...); b(...); end; c(1, 2, 3)", .want = 123 },
        // A `send` into a forwarding method: the shift is at the boundary, the forward
        // much later in the body, so the width has to survive the whole frame.
        .{ .src = r0 ++ "def b(...); r0(...); end; send(:b, 1, 2, 3)", .want = 123 },
        .{ .src = r0 ++ "def b(a, ...); r0(...); end; send(:b, 9, 1, 2)", .want = 12 },
        .{ .src = r0 ++ "def b(...); r0(...); end; def c(...); b(...); end; send(:c, 1, 2, 3)", .want = 123 },
        .{ .src = r0 ++ "def b(...); r0(...); end; send(:b, *[1, 2, 3])", .want = 123 },
        .{ .src = r0 ++ "def b(...); r0(...); end; send(:b, 1, 2, 3, 4, 5, 6, 7, 8)", .want = 12345678 },
        // A splat into a `...` callee has to land in the slots its forwarding site
        // reads, not in an Array nothing will take.
        .{ .src = r0 ++ "def b(...); r0(...); end; b(1, *[2, 3])", .want = 123 },
        .{ .src = r0 ++ "def b(...); r0(...); end; b(*[1, 2, 3])", .want = 123 },
        .{ .src = r0 ++ "def b(...); r0(...); end; b(*[1, 2, 3, 4, 5, 6, 7, 8])", .want = 12345678 },
        .{ .src = r0 ++ "def b(a, ...); r0(...); end; b(9, *[1, 2])", .want = 12 },
        .{ .src = r0 ++ "def b(...); r0(...); end; send(:b, 1, *[2, 3])", .want = 123 },
    }) |case| {
        try testing.expectEqual(Value.fromInt(case.want), try vm.evalString(mem, case.src));
    }
}

test "a block binds a lone Array by auto-splat" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // CRuby's `arg_setup_block`: a lone Array spreads into a block that wants more
    // than one value. Folded to digits, so what bound and how much of it both show.
    const y = "def y; yield [1, 2]; end; ";
    const y2 = "def y2; yield 7; end; ";
    const y9 = "def y9; yield [1, 2, 3, 4, 5, 6, 7, 8, 9]; end; ";
    // 200 elements, built rather than written out.
    const wide = "a = []; i = 0; until i >= 200; a << i.succ; i = i.succ; end; def w(a); yield a; end; ";
    for ([_]struct { src: []const u8, want: i64 }{
        // Two parameters want more than one value, so the pair comes apart.
        .{ .src = y ++ "y { |a, b| a * 10 + b }", .want = 12 },
        // Bare `|a|` is CRuby's `ambiguous_param0`, and takes the Array whole.
        .{ .src = y ++ "y { |a| a.length }", .want = 2 },
        // `|*a|` wants no value in particular, so it gathers the one it was handed.
        .{ .src = y ++ "y { |*a| a.length }", .want = 1 },
        // A rest behind a required parameter does want more than one, so this splats
        // and the rest gathers from the post-splat width in the frame header.
        .{ .src = y ++ "y { |a, *r| a * 10 + r.length }", .want = 11 },
        // Wider than the Array: the parameters past its end bind nil.
        .{ .src = y ++ "y { |a, b, c| a * 100 + b * 10 + (c.nil? ? 9 : 0) }", .want = 129 },
        // Not an Array, so nothing spreads — a block stays lenient about width.
        .{ .src = y2 ++ "y2 { |a, b| a * 10 + (b.nil? ? 9 : 0) }", .want = 79 },
        .{ .src = y2 ++ "y2 { |*a| a.length }", .want = 1 },
        .{ .src = y2 ++ "y2 { |a, *r| a * 10 + r.length }", .want = 70 },
        // Wider than the register window: the tail goes straight into the `*rest`
        // Array rather than through the window, so the width is not capped by it.
        .{ .src = y9 ++ "y9 { |a, *r| a * 100 + r.length * 10 + r[r.length - 1] }", .want = 189 },
        .{ .src = y9 ++ "y9 { |a, *r, z| a * 100 + r.length * 10 + z }", .want = 179 },
        // No rest to hold the tail, so the parameters take what they take and the
        // rest is discarded, which is what CRuby does.
        .{ .src = y9 ++ "y9 { |a, b| a * 10 + b }", .want = 12 },
        .{ .src = y9 ++ "y9 { |a| a.length }", .want = 9 },
        .{ .src = y9 ++ "y9 { |*a| a.length }", .want = 1 },
        // Far past the window, to show nothing about it bounds the splat.
        .{ .src = wide ++ "w(a) { |x, *r| x * 1000 + r.length }", .want = 1199 },
    }) |case| {
        try testing.expectEqual(Value.fromInt(case.want), try vm.evalString(mem, case.src));
    }
}

test "a yield survives a collection that relocates the block" {
    if (@import("build_options").gc_backend != .zig) return error.SkipZigTest;

    const mem = testing.allocator;
    const gc = try Gc.init(mem);
    const vm = try Process.initWithGc(mem, gc);
    defer vm.deinit(mem);
    gc.gc_stress = true;

    const y9 = "def y9; yield [1, 2, 3, 4, 5, 6, 7, 8, 9]; end; ";
    for ([_]struct { src: []const u8, want: i64 }{
        .{ .src = "n = 0; { 1 => 2, 3 => 4 }.each { |pair| n = n + pair[0] }; n", .want = 4 },
        .{ .src = y9 ++ "y9 { |a, *r| a * 100 + r.length * 10 + r[r.length - 1] }", .want = 189 },
    }) |case| {
        try testing.expectEqual(Value.fromInt(case.want), try vm.evalString(mem, case.src));
    }
}

test "a splat through `Class#new` reaches the constructor expanded" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `Class#new` is `def new(...)`, so every `new` is a forwarding call. The rest has
    // to hold the expanded arguments, not the Array they came in.
    const k =
        \\class K
        \\  def initialize(a, *r); n = 0; r.each { |x| n = n * 10 + x }; @v = a * 1000 + n; end
        \\  def v; @v; end
        \\end
        \\
    ;
    for ([_]struct { src: []const u8, want: i64 }{
        .{ .src = k ++ "K.new(1, 2, 3).v", .want = 1023 },
        .{ .src = k ++ "K.new(1, *[2, 3]).v", .want = 1023 },
        .{ .src = k ++ "K.new(*[1, 2, 3]).v", .want = 1023 },
        .{ .src = k ++ "K.new(*[1]).v", .want = 1000 },
        // Wide enough to spill below the frame on the way through `new`.
        .{ .src = k ++ "K.new(*[1, 2, 3, 4, 5, 6, 7, 8]).v", .want = 2346678 },
    }) |case| {
        try testing.expectEqual(Value.fromInt(case.want), try vm.evalString(mem, case.src));
    }
}

test "a forwarded call counts the arguments that landed, not the ones written" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A forwarding site is written with the whole register window, so the count a
    // nested forward has to work from is the one its own caller passed.
    try testing.expectEqual(Value.fromInt(12), try vm.evalString(mem,
        \\def foo(a, b); a * 10 + b; end
        \\def one(...); foo(...); end
        \\def two(...); one(...); end
        \\two(1, 2)
    ));
    // The requireds a forwarding method keeps for itself shift what it passes on.
    try testing.expectEqual(Value.fromInt(23), try vm.evalString(mem,
        \\def foo(a, b); a * 10 + b; end
        \\def lead(x, ...); foo(...); end
        \\def two(...); lead(...); end
        \\two(1, 2, 3)
    ));
    // A `send` shifts every argument down one before the frame is pushed, so the width
    // the forward works from is the frame's own.
    try testing.expectEqual(Value.fromInt(12), try vm.evalString(mem,
        \\def foo(a, b); a * 10 + b; end
        \\def one(...); foo(...); end
        \\def two(...); one(...); end
        \\send(:two, 1, 2)
    ));
}

test "optionals fill left to right between the requireds, the posts and a rest" {
    const mem = testing.allocator;

    try expectStringEval(mem,
        \\def m(a, b, o1 = :o1, o2 = :o2, *r, y, z) = [a, b, o1, o2, r, y, z]
        \\[m(1, 2, 3, 4), m(1, 2, 3, 4, 5), m(1, 2, 3, 4, 5, 6), m(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11)].inspect
    , "[[1, 2, :o1, :o2, [], 3, 4], [1, 2, 3, :o2, [], 4, 5], [1, 2, 3, 4, [], 5, 6], [1, 2, 3, 4, [5, 6, 7, 8, 9], 10, 11]]");

    // No rest: the posts still come off the end, ahead of the optionals.
    try expectStringEval(mem,
        \\def m(a, o1 = :o1, o2 = :o2, z) = [a, o1, o2, z]
        \\[m(1, 2), m(1, 2, 3), m(1, 2, 3, 4)].inspect
    , "[[1, :o1, :o2, 2], [1, 2, :o2, 3], [1, 2, 3, 4]]");
}

test "an optional tail binds the same through a splat, a forward and super" {
    const mem = testing.allocator;

    try expectStringEval(mem,
        \\def m(a, o = :o, *r, z) = [a, o, r, z]
        \\def f(...) = m(...)
        \\[m(*[1, 2]), m(1, *[2, 3, 4]), f(1, 2), f(1, 2, 3, 4, 5, 6, 7, 8, 9, 10)].inspect
    , "[[1, :o, [], 2], [1, 2, [3], 4], [1, :o, [], 2], [1, 2, [3, 4, 5, 6, 7, 8, 9], 10]]");

    // A bare `super` passes each optional as its local holds it, defaults included,
    // and a rest-less method's posts after them.
    try expectStringEval(mem,
        \\class P; def m(*args) = args; end
        \\class A < P; def m(a, o = :o, *r, z) = super; end
        \\class B < P; def m(a, o = :o, z) = super; end
        \\[A.new.m(1, 2), A.new.m(1, 2, 3, 4), B.new.m(1, 2)].inspect
    , "[[1, :o, 2], [1, 2, 3, 4], [1, :o, 2]]");
}

test "an optional tail still checks the positional count" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    for ([_][]const u8{
        "def m(a, o = 1, *r, z) = z; m(1)",
        "def m(a, o = 1, z) = z; m(1, 2, 3, 4)",
    }) |src| {
        try testing.expectError(error.RubyException, vm.evalString(mem, src));
    }
}

test "lambda enforces its arity" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectError(error.RubyException, vm.evalString(mem, "f = ->(x, y) { x + y }; f.call(1)"));
}

test "yield to a lambda checks its arity and never auto-splats" {
    const mem = testing.allocator;

    // A lone Array stays whole for a lambda, where a block with two parameters
    // would take it apart; the plain block keeps doing that.
    try expectStringEval(mem,
        \\def y; yield [1, 2]; end
        \\[y(&->(a) { a }), y(&->(a, *r) { [a, r] }), y { |a, b| [a, b] }].inspect
    , "[[1, 2], [[1, 2], []], [1, 2]]");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    const cases = [_]struct { src: []const u8, msg: []const u8 }{
        .{ .src = "def y; yield [1, 2]; end; y(&->(a, b) { a })", .msg = "wrong number of arguments (given 1, expected 2)" },
        .{ .src = "def y0; yield; end; y0(&->(a) { a })", .msg = "wrong number of arguments (given 0, expected 1)" },
        .{ .src = "def y2; yield 1, 2; end; y2(&->(a) { a })", .msg = "wrong number of arguments (given 2, expected 1)" },
    };
    for (cases) |c| {
        const ex = try vm.expectRaises(mem, vm.eArgumentError(), c.src);
        try testing.expectEqualStrings(c.msg, ex.getMessage().?.slice());
    }
}

test "a Symbol block argument sends itself to each element" {
    const mem = testing.allocator;

    try expectStringEval(mem,
        \\[["1", "2"].map(&:to_i), [1, 2].map(&:to_s), [[1, 2], [3]].map(&:size)].inspect
    , "[[1, 2], [\"1\", \"2\"], [2, 1]]");
    // A lambda taking the receiver and a rest, cached per symbol.
    try expectStringEval(mem,
        \\pr = :upcase.to_proc
        \\[pr.call("a"), pr.arity, :upcase.to_proc.equal?(pr)].inspect
    , "[\"A\", -2, true]");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    const ex = try vm.expectRaises(mem, vm.vm.rt.eNoMethodError,
        \\class E; private def sec = 1; end
        \\[E.new].map(&:sec)
    );
    try testing.expectEqualStrings("private method 'sec' called for an instance of E", ex.getMessage().?.slice());
    _ = try vm.expectRaises(mem, vm.eArgumentError(), ":to_s.to_proc.call");
}

test "a block argument goes through to_proc unless it is a Proc or nil" {
    const mem = testing.allocator;

    try expectStringEval(mem,
        \\class C
        \\  def to_proc = ->(x) { x * 10 }
        \\end
        \\def m(&b) = b
        \\l = ->(x) { x + 1 }
        \\[[1, 2].map(&C.new), m(&nil), m(&l).equal?(l)].inspect
    , "[[10, 20], nil, true]");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    const no_to_proc = try vm.expectRaises(mem, vm.eTypeError(), "[1].map(&1)");
    try testing.expectEqualStrings("no implicit conversion of Integer into Proc", no_to_proc.getMessage().?.slice());
    const bad = try vm.expectRaises(mem, vm.eTypeError(),
        \\class D; def to_proc = 5; end
        \\[1].map(&D.new)
    );
    try testing.expectEqualStrings("can't convert D into Proc (D#to_proc gives Integer)", bad.getMessage().?.slice());
}

test "public_send keeps the visibility check that send skips" {
    const mem = testing.allocator;

    try expectStringEval(mem,
        \\class E; private def sec = 1; end
        \\[1.public_send(:+, 2), E.new.send(:sec)].inspect
    , "[3, 1]");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    const ex = try vm.expectRaises(mem, vm.vm.rt.eNoMethodError,
        \\class E; private def sec = 1; end
        \\E.new.public_send(:sec)
    );
    try testing.expectEqualStrings("private method 'sec' called for an instance of E", ex.getMessage().?.slice());
}

test "return in a lambda returns from the lambda, not the enclosing method" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `return` leaves the lambda with the value; the caller keeps going.
    try testing.expectEqual(Value.fromInt(42), try vm.evalString(mem, "d = ->(x){ return x * 2 }; d.call(21)"));

    // Crucially, it does NOT unwind the enclosing method — `m` still returns 2.
    try testing.expectEqual(Value.fromInt(2), try vm.evalString(mem, "def m; f = ->{ return 1 }; f.call; 2; end; m"));

    // A block nested in a lambda returns from the lambda (one level out), not the method.
    try testing.expectEqual(Value.fromInt(7), try vm.evalString(mem,
        \\ def m; f = ->{ [1].each { return 7 }; 88 }; f.call; end
        \\ m
    ));
}

test "a lambda and its enclosing scope share captured locals" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The lambda's writes to `counter` are visible to the outer scope and vice
    // versa — one shared cell, not a snapshot. This is the sharing the escape copy
    // would break without env-residence + the `%ep` redirect.
    try testing.expectEqual(Value.fromInt(2), try vm.evalString(mem,
        \\ counter = 0
        \\ inc = ->{ counter += 1 }
        \\ inc.call
        \\ inc.call
        \\ counter
    ));

    // Two lambdas over one local see each other's writes.
    try testing.expectEqual(Value.fromInt(2), try vm.evalString(mem,
        \\ c = 0
        \\ inc = ->{ c += 1 }
        \\ get = ->{ c }
        \\ inc.call
        \\ inc.call
        \\ get.call
    ));

    // A reassignment after capture is seen by the lambda.
    try testing.expectEqual(Value.fromInt(100), try vm.evalString(mem,
        \\ n = 41
        \\ f = ->{ n }
        \\ n = 100
        \\ f.call
    ));
}

test "a lambda outlives the frame it closed over" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `make` returns after building the lambda, so its stack env is gone by the time
    // `f.call` runs — the captured `n` must have escaped to the heap. Allocating in
    // between would clobber the old stack slots if it hadn't.
    try testing.expectEqual(Value.fromInt(42), try vm.evalString(mem,
        \\ def make; n = 41; ->{ n + 1 }; end
        \\ f = make
        \\ 50.times { |i| [i, i] }
        \\ f.call
    ));

    // The escaped env is still writable and re-callable.
    try testing.expectEqual(Value.fromInt(111), try vm.evalString(mem,
        \\ def adder(n); ->(x){ x + n }; end
        \\ a = adder(100)
        \\ a.call(5)
        \\ a.call(11)
    ));
}

test "lambda gathers a rest parameter from the re-entrant argument count" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The `*rest` count is only known from `pending_call_info` on a native re-entry.
    try testing.expectEqual(Value.fromInt(12), try vm.evalString(mem, "f = ->(a, *b) { a + b.length }; f.call(10, 1, 2)"));
    // A rest lambda still enforces its required lower bound.
    try testing.expectError(error.RubyException, vm.evalString(mem, "f = ->(a, *b) { a }; f.call"));
}

test "flip-flop selects an inclusive run and persists state across block invocations" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // On at i==4, off after i==7, so it sums 4+5+6+7. That the state survives the
    // ten separate block calls (rather than re-firing each time cond_l is true) is
    // the whole point — it lives in the escaping env slot.
    const result = try vm.evalString(mem, "s = 0; 10.times { |i| s += i if (i == 4)..(i == 7) }; s");
    try testing.expectEqual(Value.fromInt(22), result);
}

test "flip-flop two-dot vs three-dot differ when start and end coincide" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `..` re-tests the end side the same pass it turns on, so a single-element
    // range is on for exactly one pass (i==3).
    const two_dot = try vm.evalString(mem, "c = 0; 6.times { |i| c += 1 if (i == 3)..(i == 3) }; c");
    try testing.expectEqual(Value.fromInt(1), two_dot);

    // `...` waits a pass before re-testing, so it never turns off (i==3,4,5).
    const three_dot = try vm.evalString(mem, "c = 0; 6.times { |i| c += 1 if (i == 3)...(i == 3) }; c");
    try testing.expectEqual(Value.fromInt(3), three_dot);
}

test "flip-flop in a bare loop persists across iterations of its own frame" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Depth 0: the state has no block to escape into, so it lives in this frame's
    // env and is seeded once at frame entry — not re-seeded each loop pass, which
    // would reset it. Sums 4+5+6+7.
    const result = try vm.evalString(mem, "s = 0; i = 0; while i < 10; s += i if (i == 4)..(i == 7); i += 1; end; s");
    try testing.expectEqual(Value.fromInt(22), result);
}

test "two flip-flops in one scope keep independent state" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Per-occurrence slots: the two ranges must not share a state cell, or the
    // `or` would smear them together. Fires on 4,5 then 7,8 → sum 24.
    const result = try vm.evalString(mem, "s = 0; 10.times { |i| s += i if (i == 4)...(i == 5) or (i == 7)...(i == 8) }; s");
    try testing.expectEqual(Value.fromInt(24), result);
}

test "a flip-flop in an eval keeps its state in the eval's own frame" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem,
        \\out = []
        \\src = "proc { |i| out << i if (i == 4)..(i == 7) }"
        \\a = eval src
        \\b = eval src
        \\6.times(&a)
        \\6.times(&b)
        \\eval "3.times { |i| out << i if (i == 1)..(i == 1) }", binding
        \\out.inspect
    );
    try testing.expectEqualStrings("[4, 5, 4, 5, 1]", result.cast(RString).slice());
}

test "local variable ||=" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem, "def foo(x); x ||= 123; end; foo(nil)");
    try testing.expectEqual(Value.fromInt(123), result);
}

test "instance variable ||=" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // An unset slot reads nil, so no `defined?` guard is needed — which is why
    // CRuby's `compile_op_log` skips one for an ivar too.
    const out = (try vm.evalString(mem,
        \\ class C
        \\   def initialize(v); @v = v; end
        \\   def v; @v ||= "set"; end
        \\   def unset; @missing ||= "fresh"; end
        \\ end
        \\ [C.new(nil).v, C.new(false).v, C.new(1).v, C.new(1).unset]
    )).cast(RArray);

    try testing.expectEqualStrings("set", (try out.get(0)).cast(RString).slice());
    try testing.expectEqualStrings("set", (try out.get(1)).cast(RString).slice());
    try testing.expectEqual(Value.fromInt(1), try out.get(2));
    try testing.expectEqualStrings("fresh", (try out.get(3)).cast(RString).slice());
}

test "an instance variable ||= evaluates its right side once, and only when it has to" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The memo case: the body runs on the first call and never again. `hits`
    // counts it, so a re-run or a skipped store would both show up.
    const out = (try vm.evalString(mem,
        \\ class C
        \\   def initialize; @hits = 0; end
        \\   def memo
        \\     @memo ||= begin
        \\       @hits = @hits + 1
        \\       "computed"
        \\     end
        \\   end
        \\   def hits; @hits; end
        \\ end
        \\ c = C.new
        \\ first = c.memo
        \\ [first, c.memo, c.hits]
    )).cast(RArray);

    try testing.expectEqualStrings("computed", (try out.get(0)).cast(RString).slice());
    try testing.expectEqualStrings("computed", (try out.get(1)).cast(RString).slice());
    try testing.expectEqual(Value.fromInt(1), try out.get(2));
}

test "local variable &&=" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem, "def foo(x); x &&= 123; x; end; foo(456)");
    try testing.expectEqual(Value.fromInt(123), result);
}

test "multiple assignment coerces non-arrays via FrozenCore#__coerce_to_ary" {
    const mem = testing.allocator;

    // Scalars wrapped into 1-element array, targets beyond length get nil
    try expectStringEval(mem, "x = 1; a, b = x; \"#{a} #{b.nil?}\"", "1 true");
    try expectStringEval(mem, "x = \"hi\"; a, b = x; \"#{a} #{b.nil?}\"", "hi true");

    // Custom object with to_ary returning an Array
    try expectStringEval(mem, "class C; def to_ary; [10, 20]; end; end; a, b = C.new; \"#{a} #{b}\"", "10 20");

    // Custom object with to_ary returning nil falls back to wrapping
    try expectStringEval(mem, "class C; def to_ary; nil; end; end; a, b = C.new; \"#{a.class} #{b.nil?}\"", "C true");

    // Custom object with to_ary returning a non-Array raises TypeError
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    try testing.expectError(error.RubyException, vm.evalString(mem, "class C; def to_ary; 123; end; end; a, b = C.new"));
}

test "eql answers raw identity, and no Ruby method can move it" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Immediates: the same bits are the same object.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "RubyVM::TestSupport.eql(5, 5)"));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "RubyVM::TestSupport.eql(5, 6)"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "RubyVM::TestSupport.eql(:a, :a)"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "RubyVM::TestSupport.eql(nil, nil)"));
    // Distinct immediates that are all falsy — a truthiness test would say they match.
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "RubyVM::TestSupport.eql(nil, false)"));

    // Heap objects compare by pointer, not by contents, which is where this parts ways
    // from `String#eql?`.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "s = \"a\"; RubyVM::TestSupport.eql(s, s)"));
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem, "RubyVM::TestSupport.eql(\"a\", \"a\".dup)"));

    // Nothing dispatches, so redefining every method that means equality cannot reach it.
    try testing.expectEqual(Value.qfalse, try vm.evalString(mem,
        \\class Z
        \\  def ==(o); true; end
        \\  def eql?(o); true; end
        \\  def equal?(o); true; end
        \\end
        \\RubyVM::TestSupport.eql(Z.new, Z.new)
    ));
}

test "callBlock invokes a Proc from native code" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A Proc that closes over a local, returned to native code as a value. Nothing
    // allocates between here and the call, so the unrooted `proc` local cannot move.
    const proc = try vm.evalString(mem, "x = 40; ->(y) { x + y }");
    // The path `dispatch` now routes `Proc#call` through.
    const result = try vm.funcall(proc, try vm.intern("call"), &.{Value.fromInt(2)});
    try testing.expectEqual(42, result.toInt());
}

test "global variable ||=" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const val = try vm.evalString(mem, "$foo ||= 123");
    try testing.expectEqual(123, val.toInt());

    const val2 = try vm.evalString(mem, "$foo ||= 456");
    try testing.expectEqual(123, val2.toInt());
}

test "redo in loops, blocks, for, and ensure" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ # while: redo skips the condition check
        \\ cond_runs = 0
        \\ body_runs = 0
        \\ while (cond_runs += 1) <= 1
        \\   body_runs += 1
        \\   redo if body_runs < 3
        \\ end
        \\
        \\ # block: redo preserves modified parameter and runs ensure
        \\ blk_log = []
        \\ [1].each do |x|
        \\   begin
        \\     blk_log << x
        \\     if x == 1
        \\       x = 99
        \\       redo
        \\     end
        \\   ensure
        \\     blk_log << :ens
        \\   end
        \\ end
        \\
        \\ # for loop: redo restarts body with current index variable value
        \\ for_log = []
        \\ for y in [10]
        \\   for_log << y
        \\   if y == 10
        \\     y = 20
        \\     redo
        \\   end
        \\ end
        \\
        \\ # lambda: redo restarts lambda body
        \\ lam = ->(n) do
        \\   if n < 5
        \\     n += 2
        \\     redo
        \\   end
        \\   n
        \\ end
        \\
        \\ [cond_runs, body_runs, blk_log.inspect, for_log.inspect, lam.call(1)]
    )).cast(RArray);

    try testing.expectEqual(Value.fromInt(2), try out.get(0));
    try testing.expectEqual(Value.fromInt(3), try out.get(1));
    try testing.expectEqualStrings("[1, :ens, 99, :ens]", (try out.get(2)).cast(RString).slice());
    try testing.expectEqualStrings("[10, 20]", (try out.get(3)).cast(RString).slice());
    try testing.expectEqual(Value.fromInt(5), try out.get(4));
}

fn expectStringEval(mem: std.mem.Allocator, src: []const u8, want: []const u8) !void {
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    const result = try vm.evalString(mem, src);
    try testing.expectEqualStrings(want, result.cast(RString).slice());
}

fn expectStringEvalAllowingRedef(mem: std.mem.Allocator, src: []const u8, want: []const u8) !void {
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    vm.setRelaxed();
    const result = try vm.evalString(mem, src);
    try testing.expectEqualStrings(want, result.cast(RString).slice());
}

test "break and next inside a class body" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.fromInt(42), try vm.evalString(mem, "res = while true; class A; break 42; end; end; res"));
    try testing.expectEqual(Value.fromInt(3), try vm.evalString(mem, "x = 0; while x < 3; x += 1; class A; next; end; end; x"));
    try testing.expectEqual(Value.fromInt(42), try vm.evalString(mem, "1.times { class A; break 42; end }"));
    try testing.expectEqualStrings("[42, 42]", (try vm.evalString(mem, "[1, 2].map { class A; next 42; end }.inspect")).cast(RString).slice());
    try testing.expectEqual(Value.fromInt(42), try vm.evalString(mem, "while true; class A; module M; break 42; end; end; end"));
    try testing.expectEqualStrings("[:ens, 42]", (try vm.evalString(mem, "$log = []; res = while true; class A; begin; break 42; ensure; $log << :ens; end; end; end; $log << res; $log.inspect")).cast(RString).slice());
}

test "callfinal publishes bound target safely across concurrent Ractors" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const scope = vm.newScope();
    defer scope.release();
    const iseq_ref = scope.holdRef((try vm.evalString(mem,
        \\class FinalRace
        \\  # @final
        \\  def inc(x)
        \\    x + 1
        \\  end
        \\
        \\  def run(n)
        \\    sum = 0
        \\    i = 0
        \\    while i < n
        \\      sum += inc(i)
        \\      i += 1
        \\    end
        \\    sum
        \\  end
        \\end
        \\FinalRace.instance_method(:run)
    )).cast(RMethodObj).entry.cast(RMethod).body().iseq());

    // Find the `callfinal` slot and verify it starts unbound (holding the method Symbol).
    var final_k: ?u16 = null;
    for (iseq_ref.get().cast(RISeq).insns()) |word| {
        switch (try decode(word)) {
            .callfinal => |c| {
                final_k = c.k;
                break;
            },
            else => {},
        }
    }
    const k = final_k orelse return error.TestUnexpectedResult;
    try testing.expect(iseq_ref.get().cast(RISeq).constSlice()[k + 1].isSymbol());

    const res = try vm.evalString(mem,
        \\rs = 4.times.map do
        \\  Ractor.new { FinalRace.new.run(100) }
        \\end
        \\rs.map(&:value).inspect
    );
    try testing.expectEqualStrings("[5050, 5050, 5050, 5050]", res.cast(RString).slice());

    // After concurrent execution, the slot is bound to the target RMethod.
    const bound = @atomicLoad(Value, &iseq_ref.get().cast(RISeq).constSlice()[k + 1], .acquire);
    try testing.expect(bound.isLayout(.method));
}

test "callstatic and callfinal do not share a consts slot pair" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const scope = vm.newScope();
    defer scope.release();
    const iseq_ref = scope.holdRef((try vm.evalString(mem,
        \\class String
        \\  # @final
        \\  def zruby_test_final_pair
        \\    1
        \\  end
        \\
        \\  def zruby_test_both_sites
        \\    "abc".zruby_test_final_pair + zruby_test_final_pair
        \\  end
        \\end
        \\String.instance_method(:zruby_test_both_sites)
    )).cast(RMethodObj).entry.cast(RMethod).body().iseq());

    var static_k: ?u16 = null;
    var final_k: ?u16 = null;
    for (iseq_ref.get().cast(RISeq).insns()) |word| {
        switch (try decode(word)) {
            .callstatic => |c| {
                const name = vm.id2name(CallInfo.fromValue(iseq_ref.get().cast(RISeq).callInfoSlice()[c.ci]).name);
                if (std.mem.eql(u8, name, "zruby_test_final_pair")) static_k = c.k;
            },
            .callfinal => |c| {
                const name = vm.id2name(CallInfo.fromValue(iseq_ref.get().cast(RISeq).callInfoSlice()[c.ci]).name);
                if (std.mem.eql(u8, name, "zruby_test_final_pair")) final_k = c.k;
            },
            else => {},
        }
    }
    try testing.expect(static_k != null);
    try testing.expect(final_k != null);
    // On main, Pools.staticIndex ignored `final` and aliased both sites to the same `k`.
    try testing.expect(static_k.? != final_k.?);

    try testing.expectEqual(Value.fromInt(2), try vm.evalString(mem, "\"x\".zruby_test_both_sites"));
}

test "stack_block: non-escaping blocks perform zero heap allocations" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const scope = vm.newScope();
    defer scope.release();
    const obj = scope.holdRef(try vm.evalString(mem,
        \\class ZeroAllocBlocks
        \\  def initialize
        \\    @arr = [1, 2, 3, 4, 5]
        \\  end
        \\
        \\  def call_once
        \\    yield 1
        \\  end
        \\
        \\  def yield_loop(n)
        \\    i = 0
        \\    s = 0
        \\    while i < n
        \\      s += call_once { |x| x + i }
        \\      i += 1
        \\    end
        \\    s
        \\  end
        \\
        \\  def nested_loop(n)
        \\    i = 0
        \\    s = 0
        \\    while i < n
        \\      s += call_once { |x| call_once { |y| x + y + i } }
        \\      i += 1
        \\    end
        \\    s
        \\  end
        \\
        \\  def each_break(n)
        \\    i = 0
        \\    s = 0
        \\    while i < n
        \\      @arr.each do |x|
        \\        s += x
        \\        break if x == 3
        \\      end
        \\      i += 1
        \\    end
        \\    s
        \\  end
        \\
        \\  def for_loop(n)
        \\    i = 0
        \\    s = 0
        \\    while i < n
        \\      for x in @arr
        \\        s += x
        \\      end
        \\      i += 1
        \\    end
        \\    s
        \\  end
        \\end
        \\ZeroAllocBlocks.new
    ));

    // Warm up method caches.
    _ = try vm.vm.rt.callRuby(obj.get(), "yield_loop", &.{Value.fromInt(2)});
    _ = try vm.vm.rt.callRuby(obj.get(), "nested_loop", &.{Value.fromInt(2)});
    _ = try vm.vm.rt.callRuby(obj.get(), "each_break", &.{Value.fromInt(2)});
    _ = try vm.vm.rt.callRuby(obj.get(), "for_loop", &.{Value.fromInt(2)});

    const before = vm.vm.rt.heap.allocation_count;
    try testing.expectEqual(Value.fromInt(5050), try vm.vm.rt.callRuby(obj.get(), "yield_loop", &.{Value.fromInt(100)}));
    try testing.expectEqual(Value.fromInt(5150), try vm.vm.rt.callRuby(obj.get(), "nested_loop", &.{Value.fromInt(100)}));
    try testing.expectEqual(Value.fromInt(600), try vm.vm.rt.callRuby(obj.get(), "each_break", &.{Value.fromInt(100)}));
    try testing.expectEqual(Value.fromInt(1500), try vm.vm.rt.callRuby(obj.get(), "for_loop", &.{Value.fromInt(100)}));
    const after = vm.vm.rt.heap.allocation_count;

    try testing.expectEqual(before, after);
    try testing.expectEqual(@as(usize, 0), vm.vm.ec.block_stack.top_fp_plus1);
}

test "stack_block: materialize lazily on escape and preserve Proc/lambda semantics" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\def take_block(&b)
        \\  b
        \\end
        \\
        \\def same_reified(...)
        \\  a = take_block(...)
        \\  b = take_block(...)
        \\  [a.equal?(b), a.call]
        \\end
        \\
        \\def escape_frame_then_lambda(...)
        \\  x = 10
        \\  f = -> { x }
        \\  [f.call, lambda(...).call]
        \\end
        \\
        \\def reify_then_lambda(...)
        \\  _ = take_block(...)
        \\  lambda(...)
        \\rescue ArgumentError
        \\  :arg_error
        \\end
        \\
        \\def lambda_captures_yield
        \\  -> { yield }
        \\end
        \\
        \\def escape_outer_stack_block
        \\  x = 10
        \\  1.times do
        \\    y = 20
        \\    return proc { x + y }
        \\  end
        \\end
        \\
        \\def nested_binding_locals
        \\  x = 7
        \\  1.times do
        \\    y = 8
        \\    1.times do
        \\      z = 9
        \\      b = binding
        \\      return [
        \\        b.local_variable_get(:x),
        \\        b.local_variable_get(:y),
        \\        b.local_variable_get(:z),
        \\        eval("x + y + z", b),
        \\      ]
        \\    end
        \\  end
        \\end
        \\
        \\p1 = take_block { 99 }
        \\p2 = lambda_captures_yield { 42 }
        \\p3 = escape_outer_stack_block
        \\GC.start
        \\[
        \\  p1.call,
        \\  same_reified { 5 }.inspect,
        \\  escape_frame_then_lambda { 42 }.inspect,
        \\  reify_then_lambda { 42 },
        \\  p2.call,
        \\  p3.call,
        \\  nested_binding_locals.inspect,
        \\]
    )).cast(RArray);

    try testing.expectEqual(Value.fromInt(99), try out.get(0));
    try testing.expectEqualStrings("[true, 5]", (try out.get(1)).cast(RString).slice());
    try testing.expectEqualStrings("[10, 42]", (try out.get(2)).cast(RString).slice());
    try testing.expectEqual(Value.fromSymbolId(try vm.intern("arg_error")), try out.get(3));
    try testing.expectEqual(Value.fromInt(42), try out.get(4));
    try testing.expectEqual(Value.fromInt(30), try out.get(5));
    try testing.expectEqualStrings("[7, 8, 9, 24]", (try out.get(6)).cast(RString).slice());
    try testing.expectEqual(@as(usize, 0), vm.vm.ec.block_stack.top_fp_plus1);
}

test "stack_block: deep recursion, unwinds, fibers, refinements, and GC" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\def call_blk
        \\  yield
        \\end
        \\
        \\# Exceeds BlockChunk.chunk_cap (32) to exercise multi-chunk allocation & trimming.
        \\def deep_blocks(n, acc)
        \\  if n == 0
        \\    GC.start
        \\    acc
        \\  else
        \\    call_blk { deep_blocks(n - 1, acc + n) }
        \\  end
        \\end
        \\
        \\# Break after escapeFrame + GC inside block (sameBlock across stack/heap views).
        \\def break_after_escape
        \\  x = 1
        \\  call_blk do
        \\    f = -> { x }
        \\    GC.start
        \\    break f.call + 41
        \\  end
        \\end
        \\
        \\# Exception unwind trims nested stack blocks cleanly.
        \\def unwind_nested
        \\  log = []
        \\  begin
        \\    call_blk do
        \\      call_blk do
        \\        raise "boom"
        \\      ensure
        \\        log << :inner
        \\      end
        \\    ensure
        \\      log << :outer
        \\    end
        \\  rescue RuntimeError => e
        \\    log << e.message
        \\  end
        \\  log.inspect
        \\end
        \\
        \\# Fiber yielding from inside nested stack blocks across GC.
        \\fib = Fiber.new do
        \\  call_blk do
        \\    call_blk do
        \\      a = Fiber.yield(:first)
        \\      GC.start
        \\      a + 10
        \\    end
        \\  end
        \\end
        \\f1 = fib.resume
        \\GC.start
        \\f2 = fib.resume(32)
        \\
        \\# Concurrent Ractors executing non-escaping block loops.
        \\r_res = 2.times.map do
        \\  Ractor.new do
        \\    s = 0
        \\    i = 0
        \\    while i < 50
        \\      s += 1.times { |x| break x + i }
        \\      i += 1
        \\    end
        \\    s
        \\  end
        \\end.map(&:value).inspect
        \\
        \\[deep_blocks(45, 0), break_after_escape, unwind_nested, f1, f2, r_res]
    )).cast(RArray);

    try testing.expectEqual(Value.fromInt(1035), try out.get(0));
    try testing.expectEqual(Value.fromInt(42), try out.get(1));
    try testing.expectEqualStrings("[:inner, :outer, \"boom\"]", (try out.get(2)).cast(RString).slice());
    try testing.expectEqual(Value.fromSymbolId(try vm.intern("first")), try out.get(3));
    try testing.expectEqual(Value.fromInt(42), try out.get(4));
    try testing.expectEqualStrings("[1225, 1225]", (try out.get(5)).cast(RString).slice());
    try testing.expectEqual(@as(usize, 0), vm.vm.ec.block_stack.top_fp_plus1);
}

test "stack_block: edge cases (spill slots, eval GC, loop reuse, for-in)" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\# 1. Forwarding `...` block spilled across begin/rescue when escapeFrame runs.
        \\def fwd_callee
        \\  yield
        \\end
        \\def fwd_rescue(...)
        \\  x = 1
        \\  f = nil
        \\  begin
        \\    f = -> { x }
        \\    raise "boom"
        \\  rescue
        \\    f.call + fwd_callee(...)
        \\  end
        \\end
        \\r1 = fwd_rescue { 41 }
        \\
        \\# 2. Dynamic eval inside a method with a StackBlock and escaped env (moving-GC stress).
        \\def eval_with_stack_block
        \\  x = 10
        \\  f = -> { x }
        \\  s = "x + yield + f.call"
        \\  eval(s)
        \\end
        \\r2 = eval_with_stack_block { 22 }
        \\
        \\# 3. Loop reusing the same (owner_fp, iseq) slot across escaping iterations.
        \\def take_b(&b); b; end
        \\procs = []
        \\i = 0
        \\while i < 3
        \\  k = i
        \\  procs << take_b { k }
        \\  i += 1
        \\end
        \\r3 = [!procs[0].equal?(procs[1]), !procs[1].equal?(procs[2]), procs.map(&:call)]
        \\
        \\# 4. `for` loop with break, redo, return, and an escaping closure.
        \\def for_edges
        \\  closures = []
        \\  redone = false
        \\  sum = 0
        \\  for x in [1, 2, 3, 4]
        \\    if x == 2 && !redone
        \\      redone = true
        \\      sum += 10
        \\      redo
        \\    end
        \\    closures << proc { x }
        \\    sum += x
        \\    break if x == 3
        \\  end
        \\  [sum, closures.map(&:call)]
        \\end
        \\def for_return
        \\  for x in [10, 20, 30]
        \\    return x + 1 if x == 20
        \\  end
        \\end
        \\r4 = [for_edges, for_return]
        \\
        \\# 5. `lambda(...)` marks both `sb.reified` and backing `StackBlock` as lambda,
        \\#    and fast-path loop reuse resets `header.bits.payload` on subsequent iterations.
        \\def lam_then_yield_arity(...)
        \\  _ = lambda(...)
        \\  yield(1, 2)
        \\rescue ArgumentError
        \\  :arg_error
        \\end
        \\def lam_then_yield_return(...)
        \\  _ = lambda(...)
        \\  yield
        \\  :after_yield
        \\end
        \\def call_lam_return
        \\  lam_then_yield_return { return :from_block }
        \\  :after_call
        \\end
        \\def yield_two_args
        \\  yield(1, 2)
        \\end
        \\def lam_escape_then_fwd(...)
        \\  _ = lambda(...)
        \\  x = 1
        \\  _ = -> { x }
        \\  yield_two_args(...)
        \\rescue ArgumentError
        \\  :arg_error
        \\end
        \\def maybe_lam(make, ...)
        \\  lambda(...) if make
        \\  yield(1, 2)
        \\rescue ArgumentError
        \\  :arg_error
        \\end
        \\loop_lam = []
        \\j = 0
        \\while j < 2
        \\  loop_lam << maybe_lam(j == 0) { |x| x }
        \\  j += 1
        \\end
        \\r5 = [
        \\  lam_then_yield_arity { |x| x },
        \\  call_lam_return,
        \\  lam_escape_then_fwd { |x| x },
        \\  loop_lam,
        \\]
        \\
        \\[r1, r2, r3.inspect, r4.inspect, r5.inspect]
    )).cast(RArray);

    try testing.expectEqual(Value.fromInt(42), try out.get(0));
    try testing.expectEqual(Value.fromInt(42), try out.get(1));
    try testing.expectEqualStrings("[true, true, [2, 2, 2]]", (try out.get(2)).cast(RString).slice());
    try testing.expectEqualStrings("[[16, [3, 3, 3]], 21]", (try out.get(3)).cast(RString).slice());
    try testing.expectEqualStrings("[:arg_error, :after_call, :arg_error, [:arg_error, 1]]", (try out.get(4)).cast(RString).slice());
    try testing.expectEqual(@as(usize, 0), vm.vm.ec.block_stack.top_fp_plus1);
}

test "stack_block: Module#refine and using inside stack blocks" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\def call_blk
        \\  yield
        \\end
        \\def cap_and_yield(&b)
        \\  yield
        \\end
        \\module StackBlockRef
        \\  refine Integer do
        \\    def zruby_sb_plus; self + 100; end
        \\    def zruby_sb_sync; self + 41; end
        \\  end
        \\end
        \\
        \\r1 = call_blk do
        \\  eval("using StackBlockRef; 5.zruby_sb_plus")
        \\end
        \\
        \\# `using` inside a `&b` + `yield` stack block that later triggers escapeFrame.
        \\r2 = cap_and_yield do
        \\  using StackBlockRef
        \\  x = 1
        \\  f = -> { x }
        \\  f.call.zruby_sb_sync
        \\end
        \\
        \\# `escapeFrame` BEFORE `using` across two yields: 2nd yield still sees refinement.
        \\def yield_twice
        \\  [yield(true), yield(false)]
        \\end
        \\x = 1
        \\r3 = yield_twice do |first|
        \\  f = -> { x }
        \\  using StackBlockRef if first
        \\  f.call.zruby_sb_sync
        \\end
        \\
        \\[r1, r2, r3.inspect]
    )).cast(RArray);

    try testing.expectEqual(Value.fromInt(105), try out.get(0));
    try testing.expectEqual(Value.fromInt(42), try out.get(1));
    try testing.expectEqualStrings("[42, 42]", (try out.get(2)).cast(RString).slice());
    try testing.expectEqual(@as(usize, 0), vm.vm.ec.block_stack.top_fp_plus1);
}
