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
//!              fp + 1 | ret_pc    where the caller resumes  |  |  frame_header_len = 4
//!              fp + 2 | method    the entry running here    |  |  VM-owned; no Slot
//!              fp + 3 | block     block passed in, or qnil  |  /  can address it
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
//!                     | survivor 1                          |  |  saved by push2 before
//!                 ... | ...                                 |  |  a call, popped after;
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
//! | `push2`/`pop2`          | `stack[sp]`, `stack[sp+1]`   | above the slots |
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
const RRegexp = regexp.RRegexp;
const Value = @import("../../value.zig").Value;
const function_mod = @import("../../frontend/function.zig");
const Function = function_mod.Function;
const RString = @import("../../string.zig").RString;
const RClass = @import("../../class.zig").RClass;
const RHash = @import("../../hash.zig").RHash;
const RArray = @import("../../array.zig").RArray;
const RException = @import("../../exception.zig").RException;
const ArrayBuffer = @import("../../array.zig").ArrayBuffer;
const RISeq = @import("../../iseq.zig").RISeq;
const CatchEntry = @import("../../iseq.zig").CatchEntry;
const CallInfo = @import("../../iseq.zig").CallInfo;
const RCallInfo = @import("../../iseq.zig").RCallInfo;
const Origins = @import("../../iseq.zig").Origins;
const line_program = @import("../../line_program.zig");
const node_program = @import("../../node_program.zig");
const source = @import("../../source.zig");
const RMethod = @import("../../method.zig").RMethod;
const RMethodDef = @import("../../method.zig").RMethodDef;
const RCRef = @import("../../method.zig").RCRef;
const RBlock = @import("../../method.zig").RBlock;
const method_mod = @import("../../method.zig");
const object = @import("../../object.zig");
const FieldLayout = @import("../../shape.zig").FieldLayout;
const Gc = @import("../../gc.zig").Gc;
const runtime_mod = @import("../../runtime.zig");
const Runtime = @import("../../runtime.zig").Runtime;
const NativeFn = @import("../../runtime.zig").NativeFn;
const primitive = @import("../../primitive.zig");
const RtError = @import("../../runtime.zig").Error;
const Heap = @import("../../heap.zig").Heap;
const SymbolId = @import("../../symbol.zig").SymbolId;
const builtins = @import("../../builtins.zig");
const Compiler = @import("../../frontend/compiler.zig").Compiler;

/// `errinfo` (currently on `Runtime`) and the handle-scope chain head (currently on
/// `Heap`) belong here
pub const ExecutionContext = struct {
    regs: [lir.total_regs]Value = undefined,
    stack: []Value,
    sp: usize = 0,
    fp: ?usize = null,
    reentry_depth: usize = 0,
    pending_call_info: Value = Value.absent,
    pending_rest: Value = Value.absent,
    passed_block: Value = .qnil,
    /// This thread's handle stack: the roots native code holds across allocations/parks.
    /// Per-thread so it survives a park without interleaving with other threads. The Heap
    /// points `active` here while this thread runs; `scanRoots` walks it every collection.
    handle_stack: Heap.HandleStack = .{},
};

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

    /// How deep native-to-Ruby re-entry may nest. Bounds the C stack, which
    /// `stack_size` does not.
    pub const max_reentry_depth: usize = 256;

    /// The object model and global state this interpreter runs against — the heap and
    /// collector, the class graph, the symbol and constant tables. Owned here (created
    /// in `init`, torn down in `deinit`) but conceptually separate: everything that is
    /// not register/stack/frame execution state lives on it. See `runtime.zig`.
    rt: *Runtime,
    /// The main thread's execution context
    main_ec: ExecutionContext,
    /// The execution context this VM is currently running against
    ec: *ExecutionContext,

    pub fn init(mem: std.mem.Allocator) !*VM {
        if (!@import("builtin").is_test) @compileError("use initWithEnviron outside tests");
        return initWithEnviron(mem, std.testing.environ);
    }

    pub fn initWithEnviron(mem: std.mem.Allocator, environ: std.process.Environ) !*VM {
        const vm = try mem.create(VM);
        errdefer mem.destroy(vm);

        const stack = try mem.alloc(Value, stack_size);
        errdefer mem.free(stack);
        // An unwritten stack slot reads as a recognizable immediate rather than a stray
        // pointer, so the root scan skips it instead of tracing from garbage.
        @memset(std.mem.sliceAsBytes(stack), Value.undef_fill_byte);

        // Construct the collector here and hand it to the runtime, which owns it from
        // then on. The seam a parameterized collector would use: a caller wanting a
        // stress-tuned `Gc` builds it and passes it through instead.
        const rt = try Runtime.init(mem, Gc.init(mem));
        // Unwinds a failed bootstrap: withdraws the registration below and frees the
        // heap, collector and tables.
        errdefer rt.deinit();

        vm.* = .{ .rt = rt, .main_ec = .{ .stack = stack }, .ec = undefined };
        vm.ec = &vm.main_ec;
        rt.heap.active = &vm.main_ec.handle_stack;
        // Before the registration below, not after: a registered VM can have its
        // registers walked by a collection, and an unwritten one holds stray bytes.
        // `sp` is 0, so the stack walk is empty regardless.
        @memset(std.mem.sliceAsBytes(&vm.main_ec.regs), Value.undef_fill_byte);
        // The main thread joins the scheduler (and thus the root set) before any
        // allocation can collect. Its `Thread` object is wired in during bootstrap.
        try rt.scheduler.setMain(mem, vm, &vm.main_ec);
        rt.gc.register(vm);
        try rt.bootstrap(environ);

        // Lets `dispatch` re-enter this VM, so native code can call `.iseq` methods.
        rt.vm = vm;

        try builtins.load(mem, vm);
        rt.booting = false;
        return vm;
    }

    pub fn evalString(self: *VM, allocator: std.mem.Allocator, code: []const u8) !Value {
        const iseq = try Compiler.compileString(allocator, self.rt, code);
        return try self.eval(iseq);
    }

    pub fn evalFile(self: *VM, allocator: std.mem.Allocator, io: std.IO, path: []const u8) !Value {
        const iseq = try Compiler.compileFile(allocator, self.rt, io, path);
        return try self.eval(iseq);
    }

    pub fn forEachRoot(self: *VM, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        for (self.rt.scheduler.threads.items) |t| t.scanRoots(ctx, visit);
        self.rt.forEachRoot(ctx, visit);
    }

    pub fn deinit(self: *VM, mem: std.mem.Allocator) void {
        // Withdraws the root registration and takes the heap, collector and tables down
        // with it — before the stack, since a heap result is a pointer into it.
        self.rt.deinit();
        mem.free(self.main_ec.stack);
        mem.destroy(self);
    }

    /// Return the landing area for an exception.
    ///
    /// Makes it's way up the stack looking for a frame that has a handler for
    /// the exception being raised.
    fn unwind(self: *VM, from_fp: usize, from_pc: usize, entry_sp: usize) ?Landing {
        var fp = from_fp;
        var pc = from_pc;
        while (true) {
            const iseq = method_mod.codeIseq(self.ec.stack[fp + frame_method]).cast(RISeq);
            if (iseq.handlerFor(pc)) |handler_pc| return .{ .fp = fp, .pc = handler_pc };

            // Checked before `prev_fp` is read, so the outermost frame's `qnil`
            // sentinel is never decoded as an offset — the same order `leave` uses.
            if (fp == entry_sp) return null;

            pc = @as(usize, @intCast(self.ec.stack[fp + frame_ret_pc].toInt())) - 1;
            fp = @intCast(self.ec.stack[fp + frame_prev_fp].toInt());
        }
    }

    /// Whether leaving straight from `from_fp` to `target_fp` would jump past an
    /// `ensure` body that has to run, or past this `eval` entirely.
    ///
    /// Skipping a `rescue` is fine: it has nothing to run on the way out. An `ensure`
    /// does, and running those needs CRuby's `throw`/`TAG_RETURN` machinery, so this
    /// refuses instead of silently skipping. `target_fp` below `entry_sp` means the
    /// creating frame sits outside the loop this return is running in, reached through
    /// a native method that re-entered the VM.
    fn mustEnsure(self: *VM, from_fp: usize, from_pc: usize, target_fp: usize, entry_sp: usize) ?Error {
        if (target_fp < entry_sp) return error.NotImplemented;

        var fp = from_fp;
        var pc = from_pc;
        while (fp != target_fp) {
            if (method_mod.codeIseq(self.ec.stack[fp + frame_method]).cast(RISeq).ensureCovers(pc)) {
                return self.rt.raisef(self.rt.eNotImplementedError, "return from a block past an ensure", .{});
            }
            if (fp == entry_sp) return error.NotImplemented; // never reached target
            pc = @as(usize, @intCast(self.ec.stack[fp + frame_ret_pc].toInt())) - 1;
            fp = @intCast(self.ec.stack[fp + frame_prev_fp].toInt());
        }
        // The target frame's own `ensure`, if any, is the one `compileReturnNode`
        // already refuses at compile time for a plain return; here the return crosses
        // into it from outside, so check it too.
        return if (method_mod.codeIseq(self.ec.stack[fp + frame_method]).cast(RISeq).ensureCovers(pc))
            self.rt.raisef(self.rt.eNotImplementedError, "return from a block past an ensure", .{})
        else
            null;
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
        self.captureBacktrace(at.fp.*, at.pc.*) catch {};
        const landing = self.unwind(at.fp.*, at.pc.*, entry_sp) orelse return error.RubyException;
        at.fp.* = landing.fp;
        at.pc.* = landing.pc;
        at.base.* = landing.fp + frame_header_len;
        // Everything the frame pushed above its slots is gone — the `pop2` that would
        // have balanced it is on the normal path, which is the path not taken. The slots
        // themselves stay, and are where every value the pad reads lives.
        at.sp.* = at.base.* + frameSlots(self.ec.stack[landing.fp + frame_method]);
        self.ec.sp = at.sp.*;
        self.ec.fp = landing.fp;
        at.v.method = &self.ec.stack[landing.fp + frame_method];
        at.v.reload();
    }

    fn captureBacktrace(self: *VM, fp0: usize, pc0: usize) !void {
        if (!self.rt.isExceptionInstance(self.rt.errinfo)) return;
        if (!self.rt.errinfo.cast(RException).backtrace.isNil()) return;

        // Count frames
        var count: usize = 0;
        var f = fp0;
        while (true) {
            count += 1;
            const prev = self.ec.stack[f + frame_prev_fp];
            if (!prev.isFixnum()) break;
            // Same stop as the fill loop below: a native/entry boundary (`ret_pc` 0)
            // ends the trace, so the two walks agree on the frame count.
            if (self.ec.stack[f + frame_ret_pc].toInt() == 0) break;
            f = @intCast(prev.toInt());
        }

        // We're recording iseq + pc + node id, so 3x frame count.
        const buf = try ArrayBuffer.init(&self.rt.heap, 3 * count);
        buf.cast(ArrayBuffer).len = 3 * count;
        const slots = buf.cast(ArrayBuffer).slice();

        // Then fill in the backtrace
        var i: usize = 0;
        f = fp0;
        var pc = pc0;
        while (true) {
            const iseq = method_mod.codeIseq(self.ec.stack[f + frame_method]);
            const node_id: u32 = if (iseq.isHeapObject())
                iseq.cast(RISeq).nodeAt(pc) orelse 0
            else
                0;
            self.rt.heap.writeRef(buf, &slots[i], iseq);
            self.rt.heap.writeRef(buf, &slots[i + 1], Value.fromInt(@intCast(pc)));
            self.rt.heap.writeRef(buf, &slots[i + 2], Value.fromInt(@intCast(node_id)));
            i += 3;
            const prev = self.ec.stack[f + frame_prev_fp];
            if (!prev.isFixnum()) break;
            const ret: usize = @intCast(self.ec.stack[f + frame_ret_pc].toInt());
            if (ret == 0) break;
            pc = ret - 1;
            f = @intCast(prev.toInt());
        }

        // The alloc above may have moved the exception; re-read it, and store through
        // the barrier since it is not a fresh cell.
        const exc = self.rt.errinfo;
        self.rt.heap.writeRef(exc, &exc.cast(RException).backtrace, buf);
    }

    /// `SystemStackError`
    inline fn overflow(self: *VM) RtError {
        return self.rt.raiseWith(self.rt.eSystemStackError, "stack level too deep");
    }

    pub fn eval(self: *VM, iseq_val: Value) Error!Value {
        if (iseq_val.cast(RISeq).insn_len == 0) return error.EmptyISeq;

        self.rt.errinfo = .qnil;

        const entry_sp = self.ec.sp;
        const entry_fp = self.ec.fp;
        defer {
            self.ec.sp = entry_sp;
            self.ec.fp = entry_fp;
        }

        if (entry_sp + frame_header_len > self.ec.stack.len) return self.overflow();

        if (entry_fp == null) self.ec.regs[lir.arg(0)] = self.rt.top_self;

        // Allocate a top method to fill in the stack.  CREF lookups will use this
        const top_method = try self.rt.newFrameEntry(iseq_val, self.rt.top_cref);

        self.ec.stack[entry_sp + frame_prev_fp] =
            if (entry_fp) |prev| Value.fromInt(@intCast(prev)) else .qnil;
        self.ec.stack[entry_sp + frame_ret_pc] = Value.fromInt(0);
        self.ec.stack[entry_sp + frame_method] = top_method;
        self.ec.stack[entry_sp + frame_block] = .qnil;

        self.ec.sp = entry_sp + frame_header_len;
        self.ec.fp = entry_sp;

        return self.run(entry_sp);
    }

    /// The block passed to the native method currently running, or `qnil`
    pub fn block(self: *VM) Value {
        return self.ec.passed_block;
    }

    /// True if `fp`'s pushed method is a native — the frames `callerCref`/`callerIseq`
    /// walk past. Block and iseq-method frames are real Ruby frames and stop the walk.
    fn nativeFrame(self: *VM, fp: usize) bool {
        const m = self.ec.stack[fp + frame_method];
        if (!m.isHeapObject() or m.header().bits.layout != .method) return false;
        return m.cast(RMethod).body().kind == .native;
    }

    /// The nearest frame at or above `from` that runs Ruby code (an iseq method or a
    /// block), skipping native frames. Null once the walk runs off the stack.
    fn rubyFrameAt(self: *VM, from: usize) ?usize {
        var fp = from;
        while (self.nativeFrame(fp)) {
            const prev = self.ec.stack[fp + frame_prev_fp];
            if (prev.isNil()) return null;
            fp = @intCast(prev.toInt());
        }
        return fp;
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

    // Get the CallInfo at frame `fp`.
    fn incomingCallInfo(self: *VM, fp: usize) Value {
        const ret_pc: usize = @intCast(self.ec.stack[fp + frame_ret_pc].toInt());
        if (ret_pc == 0) return self.ec.pending_call_info;
        const caller_fp: usize = @intCast(self.ec.stack[fp + frame_prev_fp].toInt());
        const caller_iseq = method_mod.codeIseq(self.ec.stack[caller_fp + frame_method]).cast(RISeq);
        const call: Call = @bitCast(caller_iseq.insns()[ret_pc - 1]);
        return caller_iseq.callInfoSlice()[call.ci];
    }

    /// The dispatch loop, shared by `eval` and `callISeqMethod`. Callers push the
    /// entry frame and publish `self.ec.sp`/`self.ec.fp`; this runs until a `leave`
    /// unwinds back to `entry_sp`.
    fn run(self: *VM, entry_sp: usize) Error!Value {
        const regs = &self.ec.regs;
        var fp = self.ec.fp.?;
        var sp = self.ec.sp;
        var base = fp + frame_header_len;
        var v = Views.init(&self.rt.heap, &self.ec.stack[fp + frame_method]);
        var pc: usize = 0;
        const cursor: Cursor = .{ .fp = &fp, .pc = &pc, .base = &base, .sp = &sp, .v = &v };

        return vm: switch (v.opAt(0)) {
            .alias => {
                const x: Alias = @bitCast(v.words[pc]);
                self.ec.sp = sp;
                const scope = self.rt.heap.scope();
                defer scope.release();

                const cr = scope.holdRef(regs[x.cref]);
                const new_v = scope.holdRef(regs[x.new_name]);
                const old_v = scope.holdRef(regs[x.old_name]);

                std.debug.assert(new_v.get().isSymbol());
                std.debug.assert(old_v.get().isSymbol());

                // Through `intoHandler`: a frozen class or an undefined original
                // raises, and a raise that skips the rescue table is uncatchable.
                self.rt.aliasMethod(cr.get().cast(RCRef).crefClass(), new_v.get().toSymbolId(), old_v.get().toSymbolId()) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.opAt(pc);
                };
                v.reload();
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .aset => {
                const x: Aset = @bitCast(v.words[pc]);
                // Setting a key can grow the table, which allocates: publish `sp`,
                // and hold the hash and value across it (they may move) the same way
                // `Hash#[]=` does. Void — no result register. Hashes only for now.
                self.ec.sp = sp;
                const scope = self.rt.heap.scope();
                defer scope.release();
                const obj = regs[x.recv];
                if (obj.isHash()) {
                    const h = scope.hold(RHash, regs[x.recv]);
                    const val = scope.holdRef(regs[x.value]);
                    try h.ptr().put(self.rt, regs[x.key], val.get());
                } else if (obj.isArray()) {
                    const h = scope.hold(RArray, regs[x.recv]);
                    const val = scope.holdRef(regs[x.value]);
                    _ = try h.ptr().put(&self.rt.heap, regs[x.key], val.get());
                } else {
                    return error.NotImplemented;
                }
                v.reload();
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .aref => {
                const x: Aref = @bitCast(v.words[pc]);
                const ary = regs[x.recv];
                std.debug.assert(ary.isArray());

                regs[x.dst] = ary.cast(RArray).get(regs[x.key].toInt()) catch |err| {
                    self.ec.sp = sp;
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.opAt(pc);
                };
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .mov => {
                const x: Mov = @bitCast(v.words[pc]);
                regs[x.dst] = regs[x.src];
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .tst => {
                const x: Mov = @bitCast(v.words[pc]);
                regs[x.dst] = Value.fromBool(regs[x.src].isTruthy());
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .islayout => {
                const x: IsLayout = @bitCast(v.words[pc]);
                regs[x.dst] = Value.fromBool(regs[x.src].isLayout(x.layout));
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .guardlayout => {
                const x: GuardLayout = @bitCast(v.words[pc]);
                std.debug.assert(regs[x.src].isLayout(x.layout));
                regs[x.dst] = regs[x.src];
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .fixaddi => {
                const x: FixnumAddImm = @bitCast(v.words[pc]);
                const src = regs[x.src];
                std.debug.assert(src.isFixnum());
                const sum = src.toInt() + @as(i64, x.imm);
                std.debug.assert(Value.fixnumFits(sum));
                regs[x.dst] = Value.fromInt(sum);
                pc += 1;
                continue :vm v.opAt(pc);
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
                continue :vm v.opAt(pc);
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
                continue :vm v.opAt(pc);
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
                continue :vm v.opAt(pc);
            },
            .ldrslot => {
                const x: Load = @bitCast(v.words[pc]);
                regs[x.dst] = self.ec.stack[base + x.slot];
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .strslot => {
                const x: Store = @bitCast(v.words[pc]);
                self.ec.stack[base + x.slot] = regs[x.src];
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .ldrcref => {
                const x: CrefLoad = @bitCast(v.words[pc]);
                regs[x.dst] = method_mod.codeCref(self.ec.stack[fp + frame_method]);
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .ldrfrozencore => {
                const x: CrefLoad = @bitCast(v.words[pc]);
                regs[x.dst] = self.rt.frozen_core;
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .ldrblock => {
                const x: BlockLoad = @bitCast(v.words[pc]);
                regs[x.dst] = self.ec.stack[fp + frame_block];
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .ldrimm => {
                const x: Const = @bitCast(v.words[pc]);
                regs[x.dst] = v.consts[x.k];
                pc += 1;
                continue :vm v.opAt(pc);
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
                continue :vm v.opAt(pc);
            },
            .toregexp => {
                const x: ToRegexp = @bitCast(v.words[pc]);
                self.ec.sp = sp;
                // Through `intoHandler`: a pattern Onigmo rejects is a `RegexpError`
                // a `rescue` around the literal can catch.
                regs[x.dst] = buildRegexp(self.rt, regs[x.src], x.options) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.opAt(pc);
                };
                v.reload();
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .getbackref => {
                const x: GetBackref = @bitCast(v.words[pc]);
                self.ec.sp = sp;
                // Allocates the substring, so the views are stale afterwards.
                regs[x.dst] = try regexp.readBackref(self.rt, x.which);
                v.reload();
                pc += 1;
                continue :vm v.opAt(pc);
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
                continue :vm v.opAt(pc);
            },
            .concatstring => {
                const x: ConcatString = @bitCast(v.words[pc]);
                self.ec.sp = sp;
                regs[x.dst] = try RString.concat(self.rt, regs[x.lhs], regs[x.rhs]);
                v.reload();
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .ldrsym => {
                const x: Sym = @bitCast(v.words[pc]);
                regs[x.dst] = Value.fromSymbolId(v.syms[x.sym]);
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .ldrconst => {
                const x: GetConstant = @bitCast(v.words[pc]);
                self.ec.sp = sp;
                regs[x.dst] = self.rt.constLookup(regs[x.owner], v.syms[x.sym]) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.opAt(pc);
                };
                v.reload();
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .strconst => {
                const x: SetConstant = @bitCast(v.words[pc]);
                self.ec.sp = sp;
                self.rt.constAssign(regs[x.owner], v.syms[x.sym], regs[x.src]) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.opAt(pc);
                };
                v.reload();
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .ldrcbase => {
                const x: CbaseGet = @bitCast(v.words[pc]);
                regs[x.dst] = regs[x.cref].cast(RCRef).crefClass();
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .defined => {
                const x: Defined = @bitCast(v.words[pc]);
                self.ec.sp = sp;
                regs[x.dst] = try definedValue(self.rt, x.kind, regs[x.on], v.syms[x.sym]);
                v.reload();
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .push2 => {
                const x: Pair = @bitCast(v.words[pc]);
                if (sp + 2 > self.ec.stack.len) {
                    self.ec.sp = sp;
                    try self.intoHandler(self.overflow(), cursor, entry_sp);
                    continue :vm v.opAt(pc);
                }
                // `a` first, so `b` ends up on top — the order `pop2` mirrors.
                self.ec.stack[sp] = regs[x.a];
                self.ec.stack[sp + 1] = regs[x.b];
                sp += 2;
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .pop2 => {
                const x: Pair = @bitCast(v.words[pc]);
                regs[x.a] = self.ec.stack[sp - 1];
                regs[x.b] = self.ec.stack[sp - 2];
                sp -= 2;
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .invokebuiltin => {
                const x: InvokeBuiltin = @bitCast(v.words[pc]);
                self.ec.sp = sp;
                self.ec.fp = fp;
                const result = primitive.table[x.index].func(self.rt, regs[0..x.argc]) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.opAt(pc);
                };
                regs[lir.ret] = result;
                v.reload();
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .call => {
                const x: Call = @bitCast(v.words[pc]);
                const info = CallInfo.fromValue(v.call_infos[x.ci]);
                // Publish the stack top before transferring control: everything below
                // this point may allocate, collect, or push a frame of its own, and all
                // of that reads `self.ec.sp`.
                self.ec.sp = sp;

                // `findMethod`, `superStart` and `findInstanceMethod` all allocate
                // nothing, so the entry and def pointers below are good until the first
                // allocating step of whichever arm runs.
                const mv = if (info.flags.is_super) sup: {
                    // The compiler rejects `super` in a block, so this slot is a method
                    // entry; a block frame's holds an `RBlock`, which has none to read.
                    const running = self.ec.stack[fp + frame_method];
                    std.debug.assert(running.header().bits.layout == .method);

                    const start = self.rt.superStart(regs[0], running) orelse {
                        const err = self.rt.raiseSuperOutsideMethod();
                        try self.intoHandler(err, cursor, entry_sp);
                        continue :vm v.opAt(pc);
                    };
                    // The name is the def's, not the call site's: an aliased method
                    // resumes under the name it was originally defined as.
                    const id = running.cast(RMethod).body().original_id;
                    break :sup self.rt.findInstanceMethod(start, id) orelse {
                        const err = self.rt.raiseNoSuperMethod(regs[0], id);
                        try self.intoHandler(err, cursor, entry_sp);
                        continue :vm v.opAt(pc);
                    };
                } else self.rt.findMethod(regs[0], info.name) orelse {
                    const err = self.rt.raiseNoMethod(regs[0], info.name);
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.opAt(pc);
                };
                // Before arity: a delegating entry has no arity of its own, and this
                // is the order that answers NoMethodError when both are wrong. A `super`
                // site is a self call, so this skips it — `super` may target a private
                // method, which is the whole point of `private` plus `super`.
                if (!info.flags.self_call and mv.cast(RMethod).visibility == .private) {
                    const err = self.rt.raisePrivateMethod(regs[0], info.name);
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.opAt(pc);
                }
                // `var`: the arg-gathering allocations below (a `*rest` callee's Array)
                // can compact the heap and relocate the `RMethod`/`RMethodDef` cells.
                // Neither `target` nor `def` is a GC root yet — the callee's method is
                // only rooted once stored in its frame — so those paths hold `target`
                // and reload both from the handle afterward.
                var target = self.rt.resolveZSuper(self.rt.classOf(regs[0]), mv) orelse {
                    const err = self.rt.raiseNoMethod(regs[0], info.name);
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.opAt(pc);
                };
                var def = target.cast(RMethod).body();

                var given = info.argc - 1;
                // `bar(...)`: forward this frame's args past its leading requireds
                // (`first = required + 1`), shifted down by `s` to the callee's slots.
                // The compiler already parallel-copied the register window; the VM
                // handles the stack-overflow tail (and a `*rest` callee's Array).
                if (info.flags.has_forward) {
                    const fwd_method = self.ec.stack[fp + frame_method];
                    std.debug.assert(fwd_method.header().bits.layout == .method);
                    const first: usize = @as(usize, @intCast(fwd_method.cast(RMethod).body().arity().required)) + 1;
                    const s = first - 1;
                    const fwd_argc: usize = CallInfo.fromValue(self.incomingCallInfo(fp)).argc;
                    const fwd_count = fwd_argc - first;
                    const a = def.arity();

                    // Forwarded arg `i`: register-window ones are at the callee's
                    // `arg(1 + i)` (compiler-placed); overflow sits below `fp` (the `+ 1`
                    // skips the count slot). Recomputed per read to survive a collection.
                    const Fwd = struct {
                        fn at(vm: *VM, frame: usize, argc: usize, base_first: usize, i: usize) Value {
                            const p = base_first + i;
                            return if (p < lir.max_args)
                                vm.ec.regs[lir.arg(@intCast(1 + i))]
                            else
                                vm.ec.stack[frame - (argc - p + 1)];
                        }
                    };

                    if (def.kind == .iseq and a.has_rest) {
                        // `*rest` callee: build its Array here from the forwarded args
                        // (like the splat array-consuming path).
                        const lead: usize = a.required;
                        const post: usize = a.post;
                        if (lead >= lir.max_args) {
                            self.ec.sp = sp;
                            const err = self.rt.raisef(self.rt.eNotImplementedError, "more than {d} required parameters before a splat is not supported yet", .{lir.max_args - 1});
                            try self.intoHandler(err, cursor, entry_sp);
                            continue :vm v.opAt(pc);
                        }
                        self.ec.sp = sp;
                        if (fwd_count < lead + post) {
                            const err = self.rt.raiseArityAtLeast(fwd_count, lead + post);
                            try self.intoHandler(err, cursor, entry_sp);
                            continue :vm v.opAt(pc);
                        }
                        const scope = self.rt.heap.scope();
                        defer scope.release();
                        // Building the Array can collect and move the callee's method;
                        // hold it and reload `def`/`target` before this block releases.
                        const held_target = scope.holdRef(target);
                        defer {
                            target = held_target.get();
                            def = target.cast(RMethod).body();
                        }
                        // Rest is everything from `lead` on; the callee's prologue pops
                        // the trailing `post` off the end.
                        const rest = scope.holdRef(try RArray.init(&self.rt.heap, fwd_count - lead, self.rt.cArray));
                        var i = lead;
                        while (i < fwd_count) : (i += 1) {
                            try rest.get().cast(RArray).push(&self.rt.heap, Fwd.at(self, fp, fwd_argc, first, i));
                        }
                        // Fill lead registers; only overflow→register cases need a move.
                        var k: usize = 0;
                        while (k < lead) : (k += 1) {
                            if (first + k >= lir.max_args) regs[lir.arg(@intCast(1 + k))] = Fwd.at(self, fp, fwd_argc, first, k);
                        }
                        self.ec.pending_rest = rest.get();
                        given = @intCast(fwd_count);
                        // Nothing spilled, but the dynamic `dropargs` still wants a slot.
                        if (sp + 1 > self.ec.stack.len) {
                            try self.intoHandler(self.overflow(), cursor, entry_sp);
                            continue :vm v.opAt(pc);
                        }
                        self.ec.stack[sp] = Value.fromInt(0);
                        sp += 1;
                        v.reload();
                    } else {
                        // Fixed / native callee: relocate the overflow tail into arg regs
                        // + stack. `given` drives arity; no runtime count is carried.
                        self.ec.sp = sp;
                        var pushed: usize = 0;
                        var p: usize = lir.max_args;
                        while (p < fwd_argc) : (p += 1) {
                            const val = self.ec.stack[fp - (fwd_argc - p + 1)];
                            const dst = p - s;
                            if (dst < lir.max_args) {
                                regs[lir.arg(@intCast(dst))] = val;
                            } else {
                                if (sp + 1 > self.ec.stack.len) {
                                    try self.intoHandler(self.overflow(), cursor, entry_sp);
                                    continue :vm v.opAt(pc);
                                }
                                self.ec.stack[sp] = val;
                                sp += 1;
                                pushed += 1;
                            }
                        }
                        if (sp + 1 > self.ec.stack.len) {
                            try self.intoHandler(self.overflow(), cursor, entry_sp);
                            continue :vm v.opAt(pc);
                        }
                        self.ec.stack[sp] = Value.fromInt(@intCast(pushed));
                        sp += 1;
                        given = @intCast(fwd_count);
                        v.reload();
                    }
                }
                // Caller has a splat: `foo(*args)`
                else if (info.flags.has_splat) {
                    // def foo(a, b, *c, d)
                    //            |   ^  <- splat_slot
                    //            argc?
                    const splat_slot: usize = info.argc - 1;
                    const a = def.arity();

                    // Callee has a rest: def foo(bar, *baz)
                    if (def.kind == .iseq and a.has_rest) {
                        // Array-consuming rest path: a `*rest` callee reads the tail as
                        // an Array, so rather than splatting the whole Array onto the
                        // stack and regathering it, build the rest (plus posts) Array
                        // directly and fill only the `required` lead slots. Never spills
                        // the (maybe huge) splat to the stack. The callee's prologue pops
                        // the trailing `post` args off the Array it gets back.
                        const lead: usize = a.required;
                        const post: usize = a.post;
                        if (lead >= lir.max_args) {
                            self.ec.sp = sp;
                            const err = self.rt.raisef(self.rt.eNotImplementedError, "more than {d} required parameters before a splat is not supported yet", .{lir.max_args - 1});
                            try self.intoHandler(err, cursor, entry_sp);
                            continue :vm v.opAt(pc);
                        }
                        // def foo(bar, *baz)
                        //         ^
                        const prefix = splat_slot - 1; // positional args before the splat
                        self.ec.sp = sp;
                        const scope = self.rt.heap.scope();
                        defer scope.release();
                        // Building the rest Array can collect and move the callee's
                        // method; hold it and reload `def`/`target` before release.
                        const held_target = scope.holdRef(target);
                        defer {
                            target = held_target.get();
                            def = target.cast(RMethod).body();
                        }
                        const held = scope.hold(RArray, regs[splat_slot]);
                        const total = prefix + held.ptr().len();
                        if (total < lead + post) {
                            const err = self.rt.raiseArityAtLeast(total, lead + post);
                            try self.intoHandler(err, cursor, entry_sp);
                            continue :vm v.opAt(pc);
                        }
                        // The rest is every argument from `lead` on: the leftover
                        // positional prefix (params lead+1..prefix), then the splat tail.
                        const rest = scope.holdRef(try RArray.init(&self.rt.heap, total - lead, self.rt.cArray));
                        var i = lead + 1;
                        while (i <= prefix) : (i += 1) try rest.get().cast(RArray).push(&self.rt.heap, regs[lir.arg(@intCast(i))]);
                        const splat_start: usize = if (lead > prefix) lead - prefix else 0;
                        var j = splat_start;
                        while (j < held.ptr().len()) : (j += 1) try rest.get().cast(RArray).push(&self.rt.heap, held.ptr().get(@intCast(j)) catch unreachable);
                        // Fill the positional lead slots the splat provides (lead > prefix).
                        // Clobbers the splat Array's register, but `held` keeps it alive.
                        var k = prefix;
                        while (k < lead) : (k += 1) regs[lir.arg(@intCast(k + 1))] = held.ptr().get(@intCast(k - prefix)) catch unreachable;

                        self.ec.pending_rest = rest.get();
                        // The generic arity check below wants the real total (≥ min).
                        given = @intCast(total);
                        // Nothing spilled, but the caller still emits a dynamic
                        // `dropargs`; give it a zero-count slot to drop.
                        if (sp + 1 > self.ec.stack.len) {
                            try self.intoHandler(self.overflow(), cursor, entry_sp);
                            continue :vm v.opAt(pc);
                        }
                        self.ec.stack[sp] = Value.fromInt(0);
                        sp += 1;
                        v.reload();
                    } else {
                        // Full expansion (fixed callee, or a variadic native): splice the
                        // Array into the arg registers; any beyond the window spill to the
                        // stack below the callee's fp, in argument order with the count on
                        // top — the same layout a static overflow uses, read via the same
                        // `ldrarg` and dropped by the caller's dynamic `dropargs`. The
                        // count is a fixnum, so the conservative GC scan skips it.
                        const arr = regs[splat_slot].cast(RArray);
                        const n = arr.len();
                        const window = @min(n, lir.max_args - splat_slot);
                        for (0..window) |ix| regs[splat_slot + ix] = arr.get(@intCast(ix)) catch unreachable;

                        const over = n - window;
                        if (sp + over + 1 > self.ec.stack.len) {
                            self.ec.sp = sp;
                            try self.intoHandler(self.overflow(), cursor, entry_sp);
                            continue :vm v.opAt(pc);
                        }
                        for (window..n) |ix| {
                            self.ec.stack[sp] = arr.get(@intCast(ix)) catch unreachable;
                            sp += 1;
                        }
                        self.ec.stack[sp] = Value.fromInt(@intCast(over));
                        sp += 1;

                        given = @intCast(splat_slot - 1 + n);
                    }
                }

                // `send`/`__send__`: pure delegation. The symbol at `arg(1)` names the
                // real method; drop it, shift the forwarded args down one slot, re-resolve,
                // and dispatch that — bypassing visibility, the way `send` does. A loop, so
                // `send(:send, :foo, ...)` unwraps in one place. Args are already
                // materialized (splat/forward handled above), so this is a straight re-pack:
                // window slots shift left, and a spilled arg already sits where the shorter
                // call wants it (`sp - (given - j)` for both old index `j+1` and new `j`),
                // so those writes are self-assignments.
                while (def.kind == .send) {
                    if (given == 0) {
                        self.ec.sp = sp;
                        const err = self.rt.raiseArityAtLeast(0, 1);
                        try self.intoHandler(err, cursor, entry_sp);
                        continue :vm v.opAt(pc);
                    }
                    const target_id = self.rt.nameArgToId(regs[lir.arg(1)]) catch |err| {
                        self.ec.sp = sp;
                        try self.intoHandler(err, cursor, entry_sp);
                        continue :vm v.opAt(pc);
                    };
                    var j: usize = 0;
                    while (j + 1 < given) : (j += 1) {
                        const src = if (j + 2 < lir.max_args) regs[j + 2] else self.ec.stack[sp - (given - j)];
                        if (j + 1 < lir.max_args) regs[j + 1] = src else self.ec.stack[sp - (given - j)] = src;
                    }
                    given -= 1;
                    const entry = self.rt.findMethod(regs[0], target_id) orelse {
                        self.ec.sp = sp;
                        const err = self.rt.raiseNoMethod(regs[0], target_id);
                        try self.intoHandler(err, cursor, entry_sp);
                        continue :vm v.opAt(pc);
                    };
                    target = self.rt.resolveZSuper(self.rt.classOf(regs[0]), entry) orelse {
                        self.ec.sp = sp;
                        const err = self.rt.raiseNoMethod(regs[0], target_id);
                        try self.intoHandler(err, cursor, entry_sp);
                        continue :vm v.opAt(pc);
                    };
                    def = target.cast(RMethod).body();
                }

                // Keyword arguments. The caller placed its values in sorted-by-name
                // argument slots and the callee reads them from the same sorted slots,
                // so this only confirms the two sorted name lists agree — then the
                // values are already in place and the generic arity check below counts
                // them like positionals. Stage 1: required keywords only, so a length
                // or name mismatch is an ArgumentError (missing or unknown keyword).
                const callee_kw: []Value = if (def.kind == .iseq) def.iseq().cast(RISeq).kwNameSlice() else &.{};
                if (info.flags.has_kw or callee_kw.len > 0) {
                    const caller_kw = CallInfo.kwNamesOf(v.call_infos[x.ci]);
                    var ok = caller_kw.len == callee_kw.len;
                    if (ok) {
                        for (caller_kw, callee_kw) |a, b| {
                            if (a != b.toSymbolId()) {
                                ok = false;
                                break;
                            }
                        }
                    }
                    if (!ok) {
                        self.ec.sp = sp;
                        const err = self.rt.raisef(self.rt.eArgumentError, "unexpected keyword arguments for {s}", .{self.rt.symbols.nameOf(info.name)});
                        try self.intoHandler(err, cursor, entry_sp);
                        continue :vm v.opAt(pc);
                    }
                }

                const arity = def.arity().dispatchArity();

                if (arity >= 0) {
                    if (@as(usize, @intCast(arity)) != given) {
                        const err = self.rt.raiseArity(given, arity);
                        try self.intoHandler(err, cursor, entry_sp);
                        continue :vm v.opAt(pc);
                    }
                } else {
                    const min: usize = @intCast(-arity - 1);
                    if (given < min) {
                        const err = self.rt.raiseArityAtLeast(given, min);
                        try self.intoHandler(err, cursor, entry_sp);
                        continue :vm v.opAt(pc);
                    }
                }

                switch (def.kind) {
                    .native => {
                        // A native gets a real frame, so it sits on the stack like any
                        // callee: a re-entrant call from inside it pushes above it, and
                        // `callerCref`/`callerIseq` reach the calling Ruby frame through
                        // `prev_fp`. `ret_pc == 0` marks it (there is no bytecode to
                        // resume).
                        const g: usize = @intCast(given);
                        // A spilled call needs its args gathered; a plain one does not, so
                        // it only needs the header.
                        const spilled = g + 1 > lir.max_args;
                        const need = frame_header_len + if (spilled) g else 0;
                        if (sp + need > self.ec.stack.len) {
                            self.ec.sp = sp;
                            try self.intoHandler(self.overflow(), cursor, entry_sp);
                            continue :vm v.opAt(pc);
                        }
                        self.ec.stack[sp + frame_prev_fp] = Value.fromInt(@intCast(fp));
                        self.ec.stack[sp + frame_ret_pc] = Value.fromInt(0);
                        self.ec.stack[sp + frame_method] = target;
                        self.ec.stack[sp + frame_block] = if (info.flags.has_block) regs[lir.blk_transfer] else .qnil;
                        const nfp = sp;
                        self.ec.fp = nfp;
                        self.ec.passed_block = self.ec.stack[nfp + frame_block];

                        // The native needs one contiguous, GC-scanned slice of its args.
                        // When they all fit the register window they already are that — a
                        // slice of `regs`, which the collector scans — so pass it as-is,
                        // no copy. Only a spilled call has its args split between the window
                        // and the caller's overflow below the frame; gather those onto the
                        // stack (also scanned), not a local buffer, because a native can
                        // collect while still reading its args (e.g. `sprintf`).
                        const native_args = if (!spilled) na: {
                            self.ec.sp = nfp + frame_header_len;
                            break :na regs[1 .. g + 1];
                        } else na: {
                            const nbase = nfp + frame_header_len;
                            var i: usize = 0;
                            while (i < g) : (i += 1) {
                                self.ec.stack[nbase + i] = if (i + 1 < lir.max_args)
                                    regs[i + 1]
                                else
                                    self.ec.stack[nfp - (g - i + 1)];
                            }
                            self.ec.sp = nbase + g;
                            break :na self.ec.stack[nbase .. nbase + g];
                        };

                        const func: NativeFn = @ptrFromInt(def.func());
                        const result = func(self.rt, regs[0], native_args) catch |err| {
                            self.ec.fp = fp;
                            self.ec.sp = sp;
                            try self.intoHandler(err, cursor, entry_sp);
                            continue :vm v.opAt(pc);
                        };
                        self.ec.fp = fp;
                        self.ec.sp = sp;
                        regs[lir.ret] = result;
                        v.reload();
                        pc += 1;
                        continue :vm v.opAt(pc);
                    },
                    // No frame is pushed, so `fp` is still the *calling* method's
                    // frame — exactly the frame the question asks about. A block
                    // frame carries its creator's block in this slot, so asking
                    // from inside a block answers about the enclosing method,
                    // the same routing `yield` gets. Nothing allocates; no reload.
                    .block_given => {
                        regs[lir.ret] = Value.fromBool(self.ec.stack[fp + frame_block].isTruthy());
                        pc += 1;
                        continue :vm v.opAt(pc);
                    },
                    .block_call => {
                        const blk = regs[lir.arg(0)];
                        const b = blk.cast(RBlock);
                        const bar = b.arity();
                        if (bar.has_rest) {
                            if (given < bar.required) {
                                const err = self.rt.raiseArityAtLeast(given, bar.required);
                                try self.intoHandler(err, cursor, entry_sp);
                                continue :vm v.opAt(pc);
                            }
                        } else if (given != bar.required) {
                            const err = self.rt.raiseArity(given, bar.required);
                            try self.intoHandler(err, cursor, entry_sp);
                            continue :vm v.opAt(pc);
                        }

                        if (sp + frame_header_len > self.ec.stack.len) {
                            self.ec.sp = sp;
                            try self.intoHandler(self.overflow(), cursor, entry_sp);
                            continue :vm v.opAt(pc);
                        }

                        regs[lir.arg(0)] = b.self;
                        self.ec.stack[sp + frame_prev_fp] = Value.fromInt(@intCast(fp));
                        self.ec.stack[sp + frame_ret_pc] = Value.fromInt(@intCast(pc + 1));
                        self.ec.stack[sp + frame_method] = blk;
                        self.ec.stack[sp + frame_block] = b.block;
                        fp = sp;
                        sp += frame_header_len;
                        base = fp + frame_header_len;
                        self.ec.sp = sp;
                        self.ec.fp = fp;
                        v.method = &self.ec.stack[fp + frame_method];
                        v.reload();
                        pc = 0;
                        continue :vm v.opAt(pc);
                    },
                    .iseq => {
                        if (sp + frame_header_len > self.ec.stack.len) {
                            self.ec.sp = sp;
                            try self.intoHandler(self.overflow(), cursor, entry_sp);
                            continue :vm v.opAt(pc);
                        }
                        self.ec.stack[sp + frame_prev_fp] = Value.fromInt(@intCast(fp));
                        self.ec.stack[sp + frame_ret_pc] = Value.fromInt(@intCast(pc + 1));
                        self.ec.stack[sp + frame_method] = target;
                        self.ec.stack[sp + frame_block] = if (info.flags.has_block) regs[lir.blk_transfer] else .qnil;
                        fp = sp;
                        sp += frame_header_len;
                        base = fp + frame_header_len;
                        self.ec.sp = sp;
                        self.ec.fp = fp;
                        v.method = &self.ec.stack[fp + frame_method];
                        v.reload();
                        pc = 0;
                        continue :vm v.opAt(pc);
                    },
                    .zsuper => unreachable, // `resolveZSuper` returns no such entry
                    .send => unreachable, // the `while (def.kind == .send)` loop above consumed it
                }
            },
            .defmethod => {
                const x: Def = @bitCast(v.words[pc]);
                self.ec.sp = sp;
                // Every operand is read out before the call, because the call allocates
                // the method cells and can grow the method table: `v.children` would be
                // stale on the way in, and `defineISeqMethod` holds what it is handed.
                // Through `intoHandler`, not a bare `try`: defining on a frozen class
                // raises, and a raise that skips the rescue table is uncatchable.
                self.rt.defineISeqMethod(regs[x.cref], v.syms[x.sym], v.children[x.child]) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.opAt(pc);
                };
                v.reload();
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .defsmethod => {
                const x: DefS = @bitCast(v.words[pc]);
                self.ec.sp = sp;
                // Defines on `recv`'s singleton class; `cref` is the method body's
                // lexical scope. Both read before the allocating call.
                self.rt.defineSingletonISeqMethod(regs[x.recv], v.syms[x.sym], regs[x.cref], v.children[x.child]) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.opAt(pc);
                };
                v.reload();
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .defmodule => {
                const x: DefModule = @bitCast(v.words[pc]);
                self.ec.sp = sp;

                const mv = self.rt.defineModuleISeq(
                    regs[x.cbase],
                    v.syms[x.sym],
                    regs[x.cref],
                    v.children[x.child],
                ) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.opAt(pc);
                };

                if (sp + frame_header_len > self.ec.stack.len) {
                    self.ec.sp = sp;
                    try self.intoHandler(self.overflow(), cursor, entry_sp);
                    continue :vm v.opAt(pc);
                }
                self.ec.stack[sp + frame_prev_fp] = Value.fromInt(@intCast(fp));
                self.ec.stack[sp + frame_ret_pc] = Value.fromInt(@intCast(pc + 1));
                self.ec.stack[sp + frame_method] = mv;
                // Class bodies take no block
                self.ec.stack[sp + frame_block] = .qnil;
                // Nothing allocates between `defineClassISeq` returning and this
                // read, so the by-value `mv` is still good.
                regs[lir.arg(0)] = method_mod.codeCref(mv).cast(RCRef).crefClass();
                fp = sp;
                sp += frame_header_len;
                base = fp + frame_header_len;
                self.ec.sp = sp;
                self.ec.fp = fp;
                v.method = &self.ec.stack[fp + frame_method];
                v.reload();
                pc = 0;
                continue :vm v.opAt(pc);
            },
            .defclass => {
                const x: DefClass = @bitCast(v.words[pc]);
                self.ec.sp = sp;

                const mv = self.rt.defineClassISeq(
                    regs[x.cbase],
                    v.syms[x.sym],
                    regs[x.super],
                    regs[x.cref],
                    v.children[x.child],
                ) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.opAt(pc);
                };

                if (sp + frame_header_len > self.ec.stack.len) {
                    self.ec.sp = sp;
                    try self.intoHandler(self.overflow(), cursor, entry_sp);
                    continue :vm v.opAt(pc);
                }
                self.ec.stack[sp + frame_prev_fp] = Value.fromInt(@intCast(fp));
                self.ec.stack[sp + frame_ret_pc] = Value.fromInt(@intCast(pc + 1));
                self.ec.stack[sp + frame_method] = mv;
                // Class bodies take no block
                self.ec.stack[sp + frame_block] = .qnil;
                // Nothing allocates between `defineClassISeq` returning and this
                // read, so the by-value `mv` is still good.
                regs[lir.arg(0)] = method_mod.codeCref(mv).cast(RCRef).crefClass();
                fp = sp;
                sp += frame_header_len;
                base = fp + frame_header_len;
                self.ec.sp = sp;
                self.ec.fp = fp;
                v.method = &self.ec.stack[fp + frame_method];
                v.reload();
                pc = 0;
                continue :vm v.opAt(pc);
            },
            .defsclass => {
                const x: DefSClass = @bitCast(v.words[pc]);
                self.ec.sp = sp;

                const mv = self.rt.defineSingletonClassISeq(
                    regs[x.recv],
                    regs[x.cref],
                    v.children[x.child],
                ) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.opAt(pc);
                };

                if (sp + frame_header_len > self.ec.stack.len) {
                    self.ec.sp = sp;
                    try self.intoHandler(self.overflow(), cursor, entry_sp);
                    continue :vm v.opAt(pc);
                }
                self.ec.stack[sp + frame_prev_fp] = Value.fromInt(@intCast(fp));
                self.ec.stack[sp + frame_ret_pc] = Value.fromInt(@intCast(pc + 1));
                self.ec.stack[sp + frame_method] = mv;
                // Singleton-class bodies take no block
                self.ec.stack[sp + frame_block] = .qnil;
                regs[lir.arg(0)] = method_mod.codeCref(mv).cast(RCRef).crefClass();
                fp = sp;
                sp += frame_header_len;
                base = fp + frame_header_len;
                self.ec.sp = sp;
                self.ec.fp = fp;
                v.method = &self.ec.stack[fp + frame_method];
                v.reload();
                pc = 0;
                continue :vm v.opAt(pc);
            },
            .makeblock => {
                const x: MakeBlock = @bitCast(v.words[pc]);
                self.ec.sp = sp;
                const captured_block = self.ec.stack[fp + frame_block];
                // Operands read out before the allocation, which can move anything
                // the registers point at and stale `v.children`.
                regs[x.dst] = try RBlock.init(
                    &self.rt.heap,
                    self.rt.cProc,
                    v.children[x.child],
                    regs[x.cref],
                    regs[x.self],
                    captured_block,
                    regs[x.ep],
                );
                v.reload();
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .escape_env => {
                const x: EscapeEnv = @bitCast(v.words[pc]);
                const cur = regs[x.cur];
                // Idempotent: an already-escaped env (a heap buffer) is returned as is,
                // so a second lambda in the frame shares the one env.
                if (cur.isHeapObject()) {
                    regs[x.dst] = cur;
                } else {
                    // Lift the frame onto the heap, keeping its layout so the chain
                    // walk still finds the outer env at `frame_method`. Copying the
                    // whole frame — `frameSlots` is env + spills — rather than just the
                    // env area saves storing an env size: closures only index env
                    // offsets, which are in range either way; the extra spill slots
                    // ride along dead.
                    self.ec.sp = sp;
                    const len: usize = frame_header_len + @as(usize, frameSlots(self.ec.stack[fp + frame_method]));
                    const buf = try ArrayBuffer.init(&self.rt.heap, len);
                    buf.cast(ArrayBuffer).len = len;
                    v.reload();
                    // The stack is a GC root, so its slots already reflect anything the
                    // alloc moved. Slot-by-slot through the write barrier, since the
                    // copied header/locals are references the collector must track.
                    const slots = buf.cast(ArrayBuffer).slice();
                    for (0..len) |i| self.rt.heap.writeRef(buf, &slots[i], self.ec.stack[fp + i]);
                    regs[x.dst] = buf;
                }
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .checkblock => {
                const x: Mov = @bitCast(v.words[pc]);
                const bv = regs[x.src];
                // `yield` with no block. The qnil is the same one `block_given?`
                // tests, arriving here through `ldrblock`.
                if (!bv.isHeapObject()) {
                    self.ec.sp = sp;
                    const err = self.rt.raiseWith(self.rt.eLocalJumpError, "no block given (yield)");
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.opAt(pc);
                }
                std.debug.assert(bv.header().bits.layout == .block);
                regs[x.dst] = bv;
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .ldrblockself => {
                const x: Mov = @bitCast(v.words[pc]);
                regs[x.dst] = regs[x.src].cast(RBlock).self;
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .invokeblock => {
                const x: InvokeBlock = @bitCast(v.words[pc]);
                self.ec.sp = sp;

                // Guarded by the `checkblock` the lowering puts ahead of every
                // invocation, so this is a block.
                const b = regs[lir.blk_transfer].cast(RBlock);

                const bar = b.arity();

                const given: usize = x.argc - 1;
                if (bar.has_rest) {
                    const err = self.rt.raiseWith(self.rt.eNotImplementedError, "yield to a block with a rest parameter is not implemented");
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.opAt(pc);
                }

                // Nil fill missing params
                const fill_to = @min(bar.required, lir.max_args - 1);
                var missing = given;
                while (missing < fill_to) : (missing += 1) regs[lir.arg(@intCast(missing + 1))] = .qnil;

                // Entered like an iseq call. The frame's method slot carries the
                // RBlock itself (Views and ldrcref read through `codeIseq`/
                // `codeCref`), and the frame's block slot carries the *creator's*
                // block, which is what `yield` inside the block body means.
                if (sp + frame_header_len > self.ec.stack.len) {
                    self.ec.sp = sp;
                    try self.intoHandler(self.overflow(), cursor, entry_sp);
                    continue :vm v.opAt(pc);
                }
                self.ec.stack[sp + frame_prev_fp] = Value.fromInt(@intCast(fp));
                self.ec.stack[sp + frame_ret_pc] = Value.fromInt(@intCast(pc + 1));
                self.ec.stack[sp + frame_method] = regs[lir.blk_transfer];
                self.ec.stack[sp + frame_block] = b.block;
                fp = sp;
                sp += frame_header_len;
                base = fp + frame_header_len;
                self.ec.sp = sp;
                self.ec.fp = fp;
                v.method = &self.ec.stack[fp + frame_method];
                v.reload();
                pc = 0;
                continue :vm v.opAt(pc);
            },
            .pushframe => {
                const x: FrameOp = @bitCast(v.words[pc]);
                // `base` is `fp + frame_header_len`, set when // the frame was pushed.
                if (sp + x.slots > self.ec.stack.len) {
                    self.ec.sp = sp;
                    try self.intoHandler(self.overflow(), cursor, entry_sp);
                    continue :vm v.opAt(pc);
                }
                // Fill the stack with undef
                @memset(std.mem.sliceAsBytes(self.ec.stack[sp..][0..x.slots]), Value.undef_fill_byte);
                sp += x.slots;
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .popframe => {
                const x: FrameOp = @bitCast(v.words[pc]);
                sp -= x.slots;
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .jump => {
                const x: Jump = @bitCast(v.words[pc]);
                pc = x.target;
                continue :vm v.opAt(pc);
            },
            .brif => {
                const x: Brif = @bitCast(v.words[pc]);
                pc = if (regs[x.cond].isTruthy()) x.truthy else x.falsy;
                continue :vm v.opAt(pc);
            },
            .leave => {
                const x: Leave = @bitCast(v.words[pc]);
                const result = regs[x.src];

                // `depth` 0 is this frame. Non-zero is `return` from inside a block:
                // walk out to the frame that created it, the same chain `.ldrep`
                // follows, and leave from there instead.
                const done = if (x.depth == 0) fp else blk: {
                    var env = base;
                    var out_levels = x.depth;
                    while (out_levels > 0) : (out_levels -= 1) {
                        const owner = env - frame_header_len;
                        env = @intCast(self.ec.stack[owner + frame_method].cast(RBlock).ep.toInt());
                    }
                    const target = env - frame_header_len;

                    self.ec.sp = sp;
                    if (self.mustEnsure(fp, pc, target, entry_sp)) |err| {
                        try self.intoHandler(err, cursor, entry_sp);
                        continue :vm v.opAt(pc);
                    }
                    break :blk target;
                };
                sp = done;

                // Back to where this `eval` came in: the value is the caller's, not a
                // frame's. Checked before reading `prev_fp`, so the outermost frame's
                // `qnil` sentinel is never decoded as an offset.
                if (done == entry_sp) break :vm result;

                fp = @intCast(self.ec.stack[done + frame_prev_fp].toInt());
                pc = @intCast(self.ec.stack[done + frame_ret_pc].toInt());
                base = fp + frame_header_len;
                regs[lir.ret] = result;
                v.method = &self.ec.stack[fp + frame_method];
                v.reload();
                continue :vm v.opAt(pc);
            },
            .ldrep => {
                const x: GetEp = @bitCast(v.words[pc]);
                // Depth 0 is this running frame — always its stack base. Deeper
                // levels hop the chain and may cross onto the heap (an escaped env
                // `ArrayBuffer`), which is why the walk below is polymorphic.
                var env = Value.fromInt(@intCast(base));
                var out_levels = x.depth;
                while (out_levels > 0) : (out_levels -= 1) {
                    if (env.isHeapObject()) {
                        // Escaped: the copy keeps the frame layout, so the outer env
                        // is the `RBlock.ep` at `frame_method`, same as on the stack.
                        env = env.cast(ArrayBuffer).slice()[frame_method].cast(RBlock).ep;
                    } else {
                        const owner: usize = @as(usize, @intCast(env.toInt())) - frame_header_len;
                        env = self.ec.stack[owner + frame_method].cast(RBlock).ep;
                    }
                }
                regs[x.dst] = env;
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .ldrlocal => {
                const x: GetLocal = @bitCast(v.words[pc]);
                // `ep` is the env handle `ldrep` resolved: a stack base, or an escaped
                // frame copy whose env area starts past the mirrored header.
                const ep = regs[x.ep];
                regs[x.dst] = if (ep.isHeapObject())
                    ep.cast(ArrayBuffer).slice()[frame_header_len + x.offset]
                else
                    self.ec.stack[@as(usize, @intCast(ep.toInt())) + x.offset];
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .strlocal => {
                const x: SetLocal = @bitCast(v.words[pc]);
                const ep = regs[x.ep];
                if (ep.isHeapObject()) {
                    const slots = ep.cast(ArrayBuffer).slice();
                    self.rt.heap.writeRef(ep, &slots[frame_header_len + x.offset], regs[x.src]);
                } else {
                    self.ec.stack[@as(usize, @intCast(ep.toInt())) + x.offset] = regs[x.src];
                }
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .ldrexc => {
                const x: GetException = @bitCast(v.words[pc]);
                // A peek: `errinfo` stays set for as long as the handler runs, which
                // is what makes a bare `raise` in there re-raise. `strexc` on the
                // handler's way out puts back whatever was in flight before.
                regs[x.dst] = self.rt.errinfo;
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .strexc => {
                const x: SetException = @bitCast(v.words[pc]);
                self.rt.errinfo = regs[x.src];
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .ldrglobal => {
                const x: GetGlobal = @bitCast(v.words[pc]);
                regs[x.dst] = self.rt.globalGet(v.syms[x.sym]);
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .strglobal => {
                const x: SetGlobal = @bitCast(v.words[pc]);
                self.ec.sp = sp;
                try self.rt.globalSet(v.syms[x.sym], regs[x.src]);
                v.reload();
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .strivar => {
                const x: SetIvar = @bitCast(v.words[pc]);
                self.ec.sp = sp;
                self.rt.ivarSet(regs[x.recv], v.syms[x.sym], regs[x.src]) catch |err| {
                    try self.intoHandler(err, cursor, entry_sp);
                    continue :vm v.opAt(pc);
                };
                v.reload();
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .ldrivar => {
                const x: GetIvar = @bitCast(v.words[pc]);
                // No `sp` publish and no reload: the read cannot allocate, so nothing
                // can move under it, and an unset name answers nil rather than raising.
                regs[x.dst] = self.rt.ivarGet(regs[x.recv], v.syms[x.sym]);
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .pusharg => {
                const x: PushArg = @bitCast(v.words[pc]);
                if (sp + 1 > self.ec.stack.len) {
                    self.ec.sp = sp;
                    try self.intoHandler(self.overflow(), cursor, entry_sp);
                    continue :vm v.opAt(pc);
                }
                self.ec.stack[sp] = regs[x.src];
                sp += 1;
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .pushcount => {
                const x: PushCount = @bitCast(v.words[pc]);
                if (sp + 1 > self.ec.stack.len) {
                    self.ec.sp = sp;
                    try self.intoHandler(self.overflow(), cursor, entry_sp);
                    continue :vm v.opAt(pc);
                }
                // A fixnum on top of the overflow args; `dropargs` reads it back.
                self.ec.stack[sp] = Value.fromInt(x.count);
                sp += 1;
                pc += 1;
                continue :vm v.opAt(pc);
            },
            // Read an incoming argument the caller spilled just below this frame's `fp`.
            .ldrarg => {
                const x: LoadIncoming = @bitCast(v.words[pc]);
                regs[x.dst] = self.ec.stack[fp - x.back];
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .ldrlayout => {
                const x: ParamLayout = @bitCast(v.words[pc]);
                regs[x.dst] = self.incomingCallInfo(fp);
                pc += 1;
                continue :vm v.opAt(pc);
            },
            // Build the `*rest` Array from the incoming arguments at `[first, argc)`.
            // Those in the register window are read out of `arg(first..)`; any past it
            // sit below `fp` where the caller pushed them, the same slots `ldrarg`
            // reads. `push` roots each value across its own growth, and the array is held
            // across the loop, so a collection here is safe.
            .gather_rest => {
                const x: GatherRest = @bitCast(v.words[pc]);
                const info = CallInfo.fromValue(regs[x.layout]);
                // A splat or `...` forward call already built the rest Array at the
                // boundary (array-consuming path) and left it in `pending_rest`; the
                // positional lead was filled into registers, so just take it.
                if (info.flags.has_splat) {
                    regs[x.dst] = self.ec.pending_rest;
                    self.ec.pending_rest = Value.absent;
                    pc += 1;
                    continue :vm v.opAt(pc);
                }
                const argc: usize = info.argc;
                self.ec.sp = sp;

                const n = if (argc > x.first) argc - x.first else 0;
                const scope = self.rt.heap.scope();
                defer scope.release();
                const arr = scope.holdRef(try RArray.init(&self.rt.heap, n, self.rt.cArray));
                var i: usize = x.first;
                while (i < argc) : (i += 1) {
                    const val = if (i < lir.max_args)
                        regs[lir.arg(@intCast(i))]
                    else
                        // `+ 1` skips the overflow count slot sitting at `fp - 1`.
                        self.ec.stack[fp - (argc - i + 1)];
                    try arr.get().cast(RArray).push(&self.rt.heap, val);
                }
                regs[x.dst] = arr.get();
                v.reload();
                pc += 1;
                continue :vm v.opAt(pc);
            },
            .dropargs => {
                // The call pushed its overflow args with the count on top (a
                // fixnum). Drop the count slot and the args it counts. Reading
                // the count back is what lets a splat's runtime arg count work.
                const count: usize = @intCast(self.ec.stack[sp - 1].toInt());
                sp -= count + 1;
                pc += 1;
                continue :vm v.opAt(pc);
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
        const b = blk.cast(RBlock);
        return self.callISeqMethodWithBlock(blk, b.self, args, b.block);
    }

    pub fn callISeqMethodWithBlock(self: *VM, method: Value, recv: Value, args: []const Value, blk: Value) RtError!Value {
        // `arg(0)` is the receiver, so args get one slot fewer. This re-entrant entry
        // stages straight into the register window and does not spill, so it caps at
        // `max_args`. A Ruby call never reaches here — those go through the interpreter's
        // Call opcode, which spills a wide call to the stack — so only a native caller
        // can arrive over-wide, and this turns that into a raise rather than an
        // out-of-bounds write.
        if (args.len + 1 > lir.max_args) {
            return self.rt.raiseWith(self.rt.eArgumentError, "too many arguments for a re-entrant call");
        }

        std.debug.assert(method_mod.codeIseq(method).cast(RISeq).insn_len > 0);

        if (self.ec.reentry_depth >= max_reentry_depth) return self.overflow();

        // The saved register file sits at `entry_sp`; the frame goes above it.
        const frame_at = self.ec.sp + lir.total_regs;
        if (frame_at + frame_header_len > self.ec.stack.len) return self.overflow();

        // Read out before the file is touched: `args` may alias `self.ec.regs`, and
        // one argument's register can be another's destination.
        var staged: [lir.max_args]Value = undefined;
        staged[0] = recv;
        for (args, 0..) |a, i| staged[i + 1] = a;

        const entry_sp = self.ec.sp;
        const entry_fp = self.ec.fp;
        self.ec.reentry_depth += 1;
        defer {
            self.ec.reentry_depth -= 1;
            @memcpy(&self.ec.regs, self.ec.stack[entry_sp..][0..lir.total_regs]);
            self.ec.sp = entry_sp;
            self.ec.fp = entry_fp;
        }
        @memcpy(self.ec.stack[entry_sp..][0..lir.total_regs], &self.ec.regs);

        for (staged[0 .. args.len + 1], 0..) |val, i| {
            self.ec.regs[lir.arg(@intCast(i))] = val;
        }

        self.ec.stack[frame_at + frame_prev_fp] = if (entry_fp) |prev| Value.fromInt(@intCast(prev)) else .qnil;
        self.ec.stack[frame_at + frame_ret_pc] = Value.fromInt(0);
        self.ec.stack[frame_at + frame_method] = method;
        self.ec.stack[frame_at + frame_block] = blk;

        self.ec.pending_call_info = (CallInfo{
            .name = @fromBackingInt(@intCast(0)),
            .argc = @intCast(args.len + 1),
            .flags = .{},
        }).toValue();

        self.ec.fp = frame_at;
        // Published before `run` so the saved file and the header are both inside
        // the region `forEachRoot` scans.
        self.ec.sp = frame_at + frame_header_len;

        return self.run(frame_at) catch |err| switch (err) {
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
};

/// ```
/// stack[fp + 0]  prev_fp   fixnum, or qnil on the outermost frame
/// stack[fp + 1]  ret_pc    fixnum: where the caller resumes
/// stack[fp + 2]  method    RMethod: the entry for the running code
/// stack[fp + 3]  block     the block this invocation was passed, or qnil
/// stack[fp + 4]  `base`: the frame's first slot, which is `env[0]` when the
///                frame has an env area and spill slot 0 when it does not
/// ```
///
/// What sits above `base` is the diagram at the top of this file.
const frame_prev_fp = 0;
const frame_ret_pc = 1;
const frame_method = 2;
const frame_block = 3;
pub const frame_header_len = 4;

/// Where an unwind resumes. `sp` and `base` follow from `fp`, so they are not here.
const Landing = struct { fp: usize, pc: usize };

/// A frame's slot count, read back from the `pushframe` its entry block opens
/// with. That instruction is unconditionally `insns[0]` — `lir` asserts it — which
/// is what makes the top of a frame recoverable without a second header word.
fn frameSlots(method: Value) u16 {
    const words = method_mod.codeIseq(method).cast(RISeq).insns();
    const first: FrameOp = @bitCast(words[0]);
    std.debug.assert(first.op == .pushframe);
    return first.slots;
}

/// The dispatch loop's cached view of the ISeq cell it is executing: the word stream
/// and the four pools its operands index into, derived once instead of re-chased
/// through the frame on every instruction.
///
/// Use this to reload pointers on instructions that allocate
const Views = struct {
    /// Debug and ReleaseSafe only. In ReleaseFast the assert is gone, `allocation_count`
    /// is a dead store, and this whole struct is the four slices it was before.
    const check = std.debug.runtime_safety;

    heap: *const Heap,
    /// The rooted slot to re-derive from — `stack[fp + frame_method]`, not the `Value`
    /// `eval` was handed, because that local is not a root and a collection rewrites
    /// only the stack's copy. A pointer into the stack is stable for the same reason a
    /// pointer into the old frame array was: one allocation in `VM.init`, never resized.
    ///
    /// Reassigned on a call and on a return, which is how one dispatch loop runs many
    /// frames: point at the new frame, `reload`, and every slice below is the callee's.
    method: *const Value,

    words: []const u64,
    consts: []Value,
    syms: []const SymbolId,
    call_infos: []const Value,
    /// The sequences this one defines methods from, in `func.children` order.
    children: []Value,
    /// `heap.allocation_count` as of the last `reload`.
    allocation_count: u64,

    fn init(heap: *const Heap, method: *const Value) Views {
        var v: Views = undefined;
        v.heap = heap;
        v.method = method;
        v.reload();
        return v;
    }

    fn reload(v: *Views) void {
        const iseq = method_mod.codeIseq(v.method.*).cast(RISeq);
        v.words = iseq.insns();
        v.consts = iseq.constSlice();
        v.syms = iseq.symbolIds();
        v.call_infos = iseq.callInfoSlice();
        v.children = iseq.childSlice();
        v.allocation_count = v.heap.allocation_count;
    }

    inline fn opAt(v: *const Views, pc: usize) Op {
        if (check) std.debug.assert(v.allocation_count == v.heap.allocation_count);
        return opOf(v.words[pc]);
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
    const names = @typeInfo(lir.LirInsn).@"union".field_names;
    var nm: [names.len][]const u8 = undefined;
    var values: [names.len]u8 = undefined;
    for (names, 0..) |n, i| {
        nm[i] = n;
        values[i] = @intCast(i);
    }
    break :opEnum @Enum(u8, .nonexhaustive, &nm, &values);
};

fn definedValue(rt: *Runtime, kind: ir.DefinedKind, on: Value, id: SymbolId) !Value {
    const present = switch (kind) {
        // Mirror `get_constant`'s lookup (see `Runtime.constLookup`): a bare constant
        // arrives with `on` = the cref and walks the lexical scope + ancestors, while a
        // `::` path arrives with `on` = the class/module and walks from there. Unlike
        // `constLookup`, a non-class `::` receiver is just "not defined" here, not a raise.
        .constant => if (on.isCref())
            rt.crefConstDefined(on, id)
        else
            (on.isClass() or on.isModule()) and rt.scopedConstDefined(on, id),
        else => unreachable,
    };
    if (!present) return Value.qnil;
    return rt.newFrozenString(switch (kind) {
        .constant => "constant",
        else => unreachable,
    });
}

/// `/#{...}/` at run time. The source is copied and frozen because the `Regexp`
/// keeps it, and the register holds whatever `concatstring` just built.
fn buildRegexp(rt: *Runtime, joined: Value, options: regexp.Options) RtError!Value {
    const scope = rt.heap.scope();
    defer scope.release();
    const held = scope.holdRef(joined);
    return RRegexp.init(rt, try rt.dupFrozenString(held.get()), options);
}

/// Opcodes are dense from 0, so this is also the first *invalid* op byte, which is
/// what the rejection test needs. `field_names` excludes `_`, so this stays a count of
/// the real opcodes.
const op_count = @typeInfo(Op).@"enum".field_names.len;

pub const Mov = packed struct(u64) { op: Op, dst: u8, src: u8, _pad: u40 = 0 };
pub const IsLayout = packed struct(u64) { op: Op, dst: u8, src: u8, layout: object.Layout, _pad: u32 = 0 };
pub const GuardLayout = packed struct(u64) { op: Op, dst: u8, src: u8, layout: object.Layout, _pad: u32 = 0 };
pub const Dup = packed struct(u64) { op: Op, dst: u8, src: u8, layout: object.Layout, _pad: u32 = 0 };
pub const FixnumAddImm = packed struct(u64) { op: Op, dst: u8, src: u8, imm: i16, _pad: u24 = 0 };
/// Same bits as `Mov`, deliberately a different type: a push names two stack
/// operands rather than a destination and a source, and a use site that reads
/// `x.dst` off one of these has a bug the names should be able to catch.
pub const Pair = packed struct(u64) { op: Op, a: u8, b: u8, _pad: u40 = 0 };
/// `depth` is how many lexical frames out to leave from; see `ir.Instruction.leave`.
pub const Leave = packed struct(u64) { op: Op, src: u8, depth: u16 = 0, _pad: u32 = 0 };
pub const Load = packed struct(u64) { op: Op, dst: u8, slot: u16, _pad: u32 = 0 };
pub const Store = packed struct(u64) { op: Op, src: u8, slot: u16, _pad: u32 = 0 };
pub const CrefLoad = packed struct(u64) { op: Op, dst: u8, _pad: u48 = 0 };
pub const BlockLoad = packed struct(u64) { op: Op, dst: u8, _pad: u48 = 0 };
pub const Const = packed struct(u64) { op: Op, dst: u8, k: u16, _pad: u32 = 0 };
/// Three registers: `str` is the `to_s` result being checked, `recv` the object it
/// came from, needed only for the fallback.
pub const AnyToString = packed struct(u64) { op: Op, dst: u8, recv: u8, str: u8, _pad: u32 = 0 };
pub const ConcatString = packed struct(u64) { op: Op, dst: u8, lhs: u8, rhs: u8, _pad: u32 = 0 };
pub const GetBackref = packed struct(u64) { op: Op, dst: u8, which: regexp.Backref, _pad: u32 = 0 };

pub const ToRegexp = packed struct(u64) { op: Op, dst: u8, src: u8, options: regexp.Options, _pad: u32 = 0 };
/// Same widths as `Str` and deliberately a different type: `sym` indexes the *symbol*
/// pool, and a site that fed one of these to the literal pool would be a bug.
pub const Sym = packed struct(u64) { op: Op, dst: u8, sym: u16, _pad: u32 = 0 };
pub const GetGlobal = packed struct(u64) { op: Op, dst: u8, sym: u16, _pad: u32 = 0 };
pub const SetGlobal = packed struct(u64) { op: Op, src: u8, sym: u16, _pad: u32 = 0 };
pub const GetConstant = packed struct(u64) { op: Op, dst: u8, owner: u8, sym: u16, _pad: u24 = 0 };
pub const Defined = packed struct(u64) { op: Op, dst: u8, on: u8, sym: u16, kind: ir.DefinedKind, _pad: u16 = 0 };
/// Same three operand widths as `GetConstant` and deliberately a different type: the
/// register here is read, not written, and a site that reads `x.dst` off one of these
/// is a bug the names should catch.
pub const SetConstant = packed struct(u64) { op: Op, owner: u8, src: u8, sym: u16, _pad: u24 = 0 };
pub const CbaseGet = packed struct(u64) { op: Op, dst: u8, cref: u8, _pad: u40 = 0 };
/// `sym`, here and in `Call`, indexes the ISeq's symbol pool: a method name is an id,
/// resolved once at encode time rather than looked up per call.
pub const Def = packed struct(u64) { op: Op, cref: u8, sym: u16, child: u16, _pad: u16 = 0 };
pub const DefS = packed struct(u64) { op: Op, recv: u8, cref: u8, sym: u16, child: u16, _pad: u8 = 0 };
pub const ParamLayout = packed struct(u64) { op: Op, dst: u8, _pad: u48 = 0 };
pub const GatherRest = packed struct(u64) { op: Op, dst: u8, layout: u8, first: u16, _pad: u24 = 0 };
pub const DefModule = packed struct(u64) { op: Op, cbase: u8, cref: u8, sym: u16, child: u16, _pad: u8 = 0 };
pub const DefClass = packed struct(u64) { op: Op, cbase: u8, cref: u8, super: u8, sym: u16, child: u16 };
pub const DefSClass = packed struct(u64) { op: Op, recv: u8, cref: u8, child: u16, _pad: u24 = 0 };
pub const MakeBlock = packed struct(u64) { op: Op, dst: u8, self: u8, cref: u8, ep: u8, child: u16, _pad: u8 = 0 };
pub const EscapeEnv = packed struct(u64) { op: Op, dst: u8, cur: u8, _pad: u40 = 0 };
pub const InvokeBlock = packed struct(u64) { op: Op, argc: u8, _pad: u48 = 0 };
pub const Call = packed struct(u64) { op: Op, ci: u16, _pad: u40 = 0 };
pub const FrameOp = packed struct(u64) { op: Op, _pad0: u8 = 0, slots: u16, _pad: u32 = 0 };
pub const Jump = packed struct(u64) { op: Op, _pad0: u8 = 0, target: u16, _pad: u32 = 0 };
pub const Brif = packed struct(u64) { op: Op, cond: u8, truthy: u16, falsy: u16, _pad: u16 = 0 };
pub const GetEp = packed struct(u64) { op: Op, dst: u8, depth: u16, _pad: u32 = 0 };
pub const GetLocal = packed struct(u64) { op: Op, dst: u8, ep: u8, offset: u16, _pad: u24 = 0 };
pub const SetLocal = packed struct(u64) { op: Op, ep: u8, src: u8, offset: u16, _pad: u24 = 0 };
pub const GetException = packed struct(u64) { op: Op, dst: u8, _pad: u48 = 0 };
pub const SetException = packed struct(u64) { op: Op, src: u8, _pad: u48 = 0 };
pub const NewHash = packed struct(u64) { op: Op, dst: u8, size: u8, _pad: u40 = 0 };
pub const NewArray = packed struct(u64) { op: Op, dst: u8, size: u8, _pad: u40 = 0 };
pub const NewRange = packed struct(u64) { op: Op, dst: u8, begin: u8, end: u8, exclude: u1, _pad: u31 = 0 };
pub const Aset = packed struct(u64) { op: Op, recv: u8, key: u8, value: u8, _pad: u32 = 0 };
pub const Aref = packed struct(u64) { op: Op, dst: u8, recv: u8, key: u8, _pad: u32 = 0 };
pub const SetIvar = packed struct(u64) { op: Op, recv: u8, src: u8, sym: u16, _pad: u24 = 0 };
/// `sym` indexes the symbol pool, the same as `SetIvar`: `Runtime.ivarGet` looks the
/// name up in the shape tree.
pub const GetIvar = packed struct(u64) { op: Op, dst: u8, recv: u8, sym: u16, _pad: u24 = 0 };
/// `index` selects the native fn from `primitive.table`; `argc` counts `self`.
/// No symbol-pool entry — the index is the resolution.
pub const InvokeBuiltin = packed struct(u64) { op: Op, argc: u8, index: u16, _pad: u32 = 0 };
pub const PushArg = packed struct(u64) { op: Op, src: u8, _pad: u48 = 0 };
pub const PushCount = packed struct(u64) { op: Op, _pad0: u8 = 0, count: u16, _pad: u32 = 0 };
pub const LoadIncoming = packed struct(u64) { op: Op, dst: u8, back: u16, _pad: u32 = 0 };
pub const DropArgs = packed struct(u64) { op: Op, _pad0: u8 = 0, count: u16, _pad: u32 = 0 };
pub const Alias = packed struct(u64) { op: Op, cref: u8, new_name: u8, old_name: u8, _pad: u32 = 0 };

pub const Encoded = union(Op) {
    mov: Mov,
    ldrslot: Load,
    strslot: Store,
    ldrcref: CrefLoad,
    ldrfrozencore: CrefLoad,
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
    islayout: IsLayout,
    guardlayout: GuardLayout,
    fixaddi: FixnumAddImm,
    defmethod: Def,
    defsmethod: DefS,
    defmodule: DefModule,
    defclass: DefClass,
    defsclass: DefSClass,
    makeblock: MakeBlock,
    escape_env: EscapeEnv,
    checkblock: Mov,
    ldrblockself: Mov,
    invokeblock: InvokeBlock,
    call: Call,
    push2: Pair,
    pop2: Pair,
    pushframe: FrameOp,
    popframe: FrameOp,
    jump: Jump,
    brif: Brif,
    leave: Leave,
    ldrep: GetEp,
    ldrlocal: GetLocal,
    strlocal: SetLocal,
    ldrexc: GetException,
    strexc: SetException,
    newhash: NewHash,
    newarray: NewArray,
    newrange: NewRange,
    aset: Aset,
    aref: Aref,
    alias: Alias,
    strivar: SetIvar,
    ldrivar: GetIvar,
    invokebuiltin: InvokeBuiltin,
    strglobal: SetGlobal,
    ldrglobal: GetGlobal,
    pusharg: PushArg,
    pushcount: PushCount,
    ldrarg: LoadIncoming,
    dropargs: DropArgs,
    ldrlayout: ParamLayout,
    gather_rest: GatherRest,
};

/// The checked read, for the disassembler and for tests.
///
/// `Op` being non-exhaustive is what makes this a plain switch: the cast cannot be
/// out of range, so validation is the `_` prong rather than a test that has to happen
/// before the `@bitCast`. `VM.eval` reaches for `opOf` and switches on the same enum;
/// what it skips is building an `Encoded`, not the range check.
pub fn decode(word: u64) error{InvalidOpcode}!Encoded {
    return switch (opOf(word)) {
        .mov => .{ .mov = @bitCast(word) },
        .ldrslot => .{ .ldrslot = @bitCast(word) },
        .strslot => .{ .strslot = @bitCast(word) },
        .ldrcref => .{ .ldrcref = @bitCast(word) },
        .ldrfrozencore => .{ .ldrfrozencore = @bitCast(word) },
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
        .islayout => .{ .islayout = @bitCast(word) },
        .guardlayout => .{ .guardlayout = @bitCast(word) },
        .fixaddi => .{ .fixaddi = @bitCast(word) },
        .defmethod => .{ .defmethod = @bitCast(word) },
        .defsmethod => .{ .defsmethod = @bitCast(word) },
        .defmodule => .{ .defmodule = @bitCast(word) },
        .defclass => .{ .defclass = @bitCast(word) },
        .defsclass => .{ .defsclass = @bitCast(word) },
        .makeblock => .{ .makeblock = @bitCast(word) },
        .escape_env => .{ .escape_env = @bitCast(word) },
        .checkblock => .{ .checkblock = @bitCast(word) },
        .ldrblockself => .{ .ldrblockself = @bitCast(word) },
        .invokeblock => .{ .invokeblock = @bitCast(word) },
        .call => .{ .call = @bitCast(word) },
        .push2 => .{ .push2 = @bitCast(word) },
        .pop2 => .{ .pop2 = @bitCast(word) },
        .pushframe => .{ .pushframe = @bitCast(word) },
        .popframe => .{ .popframe = @bitCast(word) },
        .jump => .{ .jump = @bitCast(word) },
        .brif => .{ .brif = @bitCast(word) },
        .leave => .{ .leave = @bitCast(word) },
        .ldrep => .{ .ldrep = @bitCast(word) },
        .ldrlocal => .{ .ldrlocal = @bitCast(word) },
        .strlocal => .{ .strlocal = @bitCast(word) },
        .ldrexc => .{ .ldrexc = @bitCast(word) },
        .strexc => .{ .strexc = @bitCast(word) },
        .newhash => .{ .newhash = @bitCast(word) },
        .newarray => .{ .newarray = @bitCast(word) },
        .newrange => .{ .newrange = @bitCast(word) },
        .aset => .{ .aset = @bitCast(word) },
        .aref => .{ .aref = @bitCast(word) },
        .alias => .{ .alias = @bitCast(word) },
        .strivar => .{ .strivar = @bitCast(word) },
        .ldrivar => .{ .ldrivar = @bitCast(word) },
        .invokebuiltin => .{ .invokebuiltin = @bitCast(word) },
        .strglobal => .{ .strglobal = @bitCast(word) },
        .ldrglobal => .{ .ldrglobal = @bitCast(word) },
        .pusharg => .{ .pusharg = @bitCast(word) },
        .pushcount => .{ .pushcount = @bitCast(word) },
        .ldrarg => .{ .ldrarg = @bitCast(word) },
        .dropargs => .{ .dropargs = @bitCast(word) },
        .ldrlayout => .{ .ldrlayout = @bitCast(word) },
        .gather_rest => .{ .gather_rest = @bitCast(word) },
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
/// A pooled call site: the packed fields plus, for a keyword site, the interned
/// sorted keyword names. `kw_names` is allocated from the pools' allocator and freed
/// with the pool; publish copies the names into a heap `RCallInfo`.
const CallInfoEntry = struct {
    info: CallInfo,
    kw_names: []const SymbolId = &.{},
};

const Pools = struct {
    mem: std.mem.Allocator,
    /// Interns method names, and supplies the heap and string class at publish time.
    /// A `*Runtime` and not an allocator because the symbol table's copies have to come
    /// from `rt.mem` — they outlive these pools, which is exactly what makes a
    /// `SymbolId` safe to store in an ISeq untraced. See `Runtime.intern`.
    rt: *Runtime,
    /// `ldrimm` operands. One pooled opcode rather than a specialized one per
    /// Value shape: any width fits, and the constants are immediates plus string
    /// literals, so specializing is a measurement to make once something executes these.
    consts: std.ArrayList(lir.Immediate) = .empty,
    /// `call` and `defmethod` names, interned.
    symbols: std.ArrayList(SymbolId) = .empty,
    /// One entry per distinct call site, addressed by a `call`'s `ci` field. A plain
    /// call packs into an immediate at publish time; a keyword site keeps its sorted
    /// keyword names here so publish can build a heap `RCallInfo`.
    call_infos: std.ArrayList(CallInfoEntry) = .empty,
    /// For `defmethod`, whose LIR operand is a `*Function` that has to become an
    /// index into the ISeq's children.
    children: []const *Function,

    fn deinit(self: *Pools) void {
        self.consts.deinit(self.mem);
        self.symbols.deinit(self.mem);
        for (self.call_infos.items) |entry| {
            if (entry.kw_names.len > 0) self.mem.free(entry.kw_names);
        }
        self.call_infos.deinit(self.mem);
    }

    /// Append-if-absent, linear. Dedup matters — the swap fixture loads `0` three
    /// times — and the tables are small enough that a hash map is more code and more
    /// allocation than the scan it replaces.
    fn constIndex(self: *Pools, val: lir.Immediate) !u16 {
        std.debug.assert(val != .imm or !val.imm.isHeapObject());
        for (self.consts.items, 0..) |k, i| {
            if (k.eql(val)) return @intCast(i);
        }
        if (self.consts.items.len == std.math.maxInt(u16)) return error.TooManyConstants;
        try self.consts.append(self.mem, val);
        return @intCast(self.consts.items.len - 1);
    }

    /// Deduped by id, not by bytes: interning already collapsed the names, so two
    /// spellings of the same method cannot reach this list as different entries.
    fn symbolIndex(self: *Pools, name: []const u8) !u16 {
        const id = try self.intern(name);
        for (self.symbols.items, 0..) |s, i| {
            if (s == id) return @intCast(i);
        }
        if (self.symbols.items.len == std.math.maxInt(u16)) return error.TooManySymbols;
        try self.symbols.append(self.mem, id);
        return @intCast(self.symbols.items.len - 1);
    }

    /// Intern the call's name, pack its static metadata into one `CallInfo`, and return
    /// its index — deduped by content, since two call sites that agree on name, argc, and
    /// flags can share one entry (and, later, one call cache).
    fn callInfoIndex(self: *Pools, name: []const u8, argc: u8, has_block: bool, self_call: bool, is_super: bool, has_splat: bool, has_forward: bool, kw_names: []const []const u8) !u16 {
        // Intern the keyword names into `SymbolId`s once; they are already sorted by the
        // compiler, so the boundary can compare them against the callee's list directly.
        const kw_ids: []const SymbolId = if (kw_names.len == 0) &.{} else blk: {
            const ids = try self.mem.alloc(SymbolId, kw_names.len);
            for (kw_names, ids) |n, *slot| slot.* = try self.intern(n);
            break :blk ids;
        };
        const info: CallInfo = .{
            .name = try self.intern(name),
            .argc = argc,
            .flags = .{ .has_block = has_block, .self_call = self_call, .is_super = is_super, .has_splat = has_splat, .has_forward = has_forward, .has_kw = kw_names.len > 0 },
        };
        for (self.call_infos.items, 0..) |entry, i| {
            if (@as(u56, @bitCast(entry.info)) == @as(u56, @bitCast(info)) and
                std.mem.eql(SymbolId, entry.kw_names, kw_ids))
            {
                if (kw_ids.len > 0) self.mem.free(kw_ids);
                return @intCast(i);
            }
        }
        if (self.call_infos.items.len == std.math.maxInt(u16)) return error.TooManyCallInfos;
        try self.call_infos.append(self.mem, .{ .info = info, .kw_names = kw_ids });
        return @intCast(self.call_infos.items.len - 1);
    }

    fn childIndex(self: *Pools, func: *Function) !u16 {
        for (self.children, 0..) |child, i| {
            if (child == func) {
                if (i >= std.math.maxInt(u16)) return error.TooManyChildren;
                return @intCast(i);
            }
        }
        return error.ChildNotFound;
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
    fn target(_: *Pools, t: lir.Target) !u16 {
        if (t == lir.unresolved) return error.InvalidTarget;
        if (t > std.math.maxInt(u16)) return error.TargetOutOfRange;
        return @intCast(t);
    }

    fn intern(self: *Pools, string: []const u8) !SymbolId {
        return self.rt.intern(string);
    }
};

fn encodeInsn(p: *Pools, insn: lir.LirInsn) !u64 {
    return switch (insn) {
        .mov => |x| @bitCast(Mov{ .op = .mov, .dst = try p.reg(x.dst), .src = try p.reg(x.src) }),
        .tst => |x| @bitCast(Mov{ .op = .tst, .dst = try p.reg(x.dst), .src = try p.reg(x.src) }),
        .islayout => |x| @bitCast(IsLayout{ .op = .islayout, .dst = try p.reg(x.dst), .src = try p.reg(x.src), .layout = x.layout }),
        .guardlayout => |x| @bitCast(GuardLayout{ .op = .guardlayout, .dst = try p.reg(x.dst), .src = try p.reg(x.src), .layout = x.layout }),
        .fixaddi => |x| @bitCast(FixnumAddImm{
            .op = .fixaddi,
            .dst = try p.reg(x.dst),
            .src = try p.reg(x.src),
            .imm = x.imm,
        }),
        .ldrslot => |x| @bitCast(Load{ .op = .ldrslot, .dst = try p.reg(x.dst), .slot = x.slot }),
        .strslot => |x| @bitCast(Store{ .op = .strslot, .src = try p.reg(x.src), .slot = x.slot }),
        .ldrcref => |x| @bitCast(CrefLoad{ .op = .ldrcref, .dst = try p.reg(x.dst) }),
        .ldrfrozencore => |x| @bitCast(CrefLoad{ .op = .ldrfrozencore, .dst = try p.reg(x.dst) }),
        .ldrblock => |x| @bitCast(BlockLoad{ .op = .ldrblock, .dst = try p.reg(x.dst) }),
        .ldrimm => |x| @bitCast(Const{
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
        .toregexp => |x| @bitCast(ToRegexp{ .op = .toregexp, .dst = try p.reg(x.dst), .src = try p.reg(x.src), .options = x.options }),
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
            .cref = try p.reg(x.cref),
            .sym = try p.symbolIndex(x.name),
            .child = try p.childIndex(x.func),
        }),
        .defsmethod => |x| @bitCast(DefS{
            .op = .defsmethod,
            .recv = try p.reg(x.recv),
            .cref = try p.reg(x.cref),
            .sym = try p.symbolIndex(x.name),
            .child = try p.childIndex(x.func),
        }),
        .defclass => |x| @bitCast(DefClass{
            .op = .defclass,
            .cbase = try p.reg(x.cbase),
            .cref = try p.reg(x.cref),
            .super = try p.reg(x.super),
            .sym = try p.symbolIndex(x.name),
            .child = try p.childIndex(x.func),
        }),
        .defsclass => |x| @bitCast(DefSClass{
            .op = .defsclass,
            .recv = try p.reg(x.recv),
            .cref = try p.reg(x.cref),
            .child = try p.childIndex(x.func),
        }),
        .defmodule => |x| @bitCast(DefModule{
            .op = .defmodule,
            .cbase = try p.reg(x.cbase),
            .cref = try p.reg(x.cref),
            .sym = try p.symbolIndex(x.name),
            .child = try p.childIndex(x.func),
        }),
        .makeblock => |x| @bitCast(MakeBlock{
            .op = .makeblock,
            .dst = try p.reg(x.dst),
            .self = try p.reg(x.self),
            .cref = try p.reg(x.cref),
            .ep = try p.reg(x.ep),
            .child = try p.childIndex(x.func),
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
            .argc = x.argc,
        }),
        .call => |x| @bitCast(Call{
            .op = .call,
            .ci = try p.callInfoIndex(x.name, x.argc, x.has_block, x.self_call, x.super, x.has_splat, x.has_forward, x.kw_names),
        }),
        .ldrlayout => |x| @bitCast(ParamLayout{ .op = .ldrlayout, .dst = try p.reg(x.dst) }),
        .gather_rest => |x| @bitCast(GatherRest{
            .op = .gather_rest,
            .dst = try p.reg(x.dst),
            .layout = try p.reg(x.layout),
            .first = x.first,
        }),
        .push2 => |x| @bitCast(Pair{ .op = .push2, .a = try p.reg(x.a), .b = try p.reg(x.b) }),
        .pop2 => |x| @bitCast(Pair{ .op = .pop2, .a = try p.reg(x.a), .b = try p.reg(x.b) }),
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
        .jump => |x| @bitCast(Jump{ .op = .jump, .target = try p.target(x.target) }),
        .brif => |x| @bitCast(Brif{
            .op = .brif,
            .cond = try p.reg(x.cond),
            .truthy = try p.target(x.truthy),
            .falsy = try p.target(x.falsy),
        }),
        .leave => |x| @bitCast(Leave{ .op = .leave, .src = try p.reg(x.src), .depth = x.depth }),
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
        .aref => |x| @bitCast(Aref{
            .op = .aref,
            .dst = try p.reg(x.dst),
            .recv = try p.reg(x.recv),
            .key = try p.reg(x.key),
        }),
        .alias => |x| @bitCast(Alias{
            .op = .alias,
            .cref = try p.reg(x.cref),
            .new_name = try p.reg(x.new_name),
            .old_name = try p.reg(x.old_name),
        }),
        .invokebuiltin => |x| @bitCast(InvokeBuiltin{
            .op = .invokebuiltin,
            .argc = x.argc,
            .index = x.index,
        }),
        .pusharg => |x| @bitCast(PushArg{ .op = .pusharg, .src = try p.reg(x.src) }),
        .pushcount => |x| @bitCast(PushCount{ .op = .pushcount, .count = x.count }),
        .ldrarg => |x| @bitCast(LoadIncoming{
            .op = .ldrarg,
            .dst = try p.reg(x.dst),
            .back = x.back,
        }),
        .dropargs => |x| @bitCast(DropArgs{ .op = .dropargs, .count = x.count }),
    };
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
    const scope = rt.heap.scope();
    defer scope.release();

    // Children first, and held for the rest of this call. Each recursion allocates, so a
    // finished child sitting in a Zig local would not survive its next sibling; pushing
    // into a buffer of known capacity costs one handle per level of *nesting* instead of
    // one per child, which is the reason `children` is its own cell rather than inline.
    const children_ref = scope.holdRef(if (func.children.len == 0)
        Value.absent
    else
        try ArrayBuffer.init(&rt.heap, func.children.len));
    for (func.children) |child| {
        const child_iseq = try encodeWithRegs(mem, rt, child, regs);
        // `.get()` re-derives the buffer, which the recursion above may have moved.
        children_ref.get().cast(ArrayBuffer).push(&rt.heap, child_iseq);
    }

    const compiled = try lir.compileWithRegs(mem, func, regs);
    const insns = compiled.insns;
    defer compiled.deinit(mem);

    var origins: OriginBuilder = .{ .mem = mem, .rt = rt, .table = func.origins };
    defer origins.deinit();

    for (compiled.origins, 0..) |origin, pc| {
        try origins.record(@intCast(pc), origin);
    }

    var pools: Pools = .{ .mem = mem, .rt = rt, .children = func.children };
    defer pools.deinit();

    var words: std.ArrayList(u64) = .empty;
    defer words.deinit(mem);
    try words.ensureTotalCapacityPrecise(mem, insns.len);
    // Interning is the only allocation in here and it comes from `rt.mem`, not the GC
    // heap, so nothing in this loop needs rooting.
    for (insns) |insn| words.appendAssumeCapacity(try encodeInsn(&pools, insn));

    // A string literal becomes its `RString` only once there is a rooted buffer to put
    // it in, so a fresh string is never left unrooted across the following allocation.
    // Frozen, and one cell per distinct literal: `ldrimm` hands out the pool's own
    // object, so nothing may mutate it.
    const consts_ref = scope.holdRef(if (pools.consts.items.len == 0)
        Value.absent
    else
        try ArrayBuffer.init(&rt.heap, pools.consts.items.len));
    for (pools.consts.items) |k| {
        const val = switch (k) {
            .imm => |v| v,
            .str => |x| try rt.newFrozenStringIn(x.bytes, x.enc),
            .encoding => |e| encoding.REncoding.of(rt, e),
            // Compiled here, once: a literal is the same `Regexp` object on
            // every evaluation, and a pattern Onigmo rejects raises now.
            .regexp => |x| try RRegexp.init(rt, try rt.newFrozenStringIn(x.bytes, x.enc), x.options),
        };
        consts_ref.get().cast(ArrayBuffer).push(&rt.heap, val);
    }

    // A plain site packs into an immediate; a keyword site's names don't fit one, so it
    // gets a heap `RCallInfo` allocated here (into the rooted buffer) the way `consts`
    // allocates its `RString`s. The buffer is preallocated to the exact length, so each
    // `push` is a pure store — no allocation can move `RCallInfo` between build and push.
    const call_infos_ref = scope.holdRef(if (pools.call_infos.items.len == 0)
        Value.absent
    else
        try ArrayBuffer.init(&rt.heap, pools.call_infos.items.len));
    for (pools.call_infos.items) |entry| {
        const val = if (entry.kw_names.len == 0)
            entry.info.toValue()
        else
            try RCallInfo.init(&rt.heap, entry.info, entry.kw_names);
        call_infos_ref.get().cast(ArrayBuffer).push(&rt.heap, val);
    }

    // The callee side of keywords: this method's own declared keyword names, sorted, as
    // a pool of symbol `Value`s the boundary reads to match a caller's keywords.
    const kw_names_ref = scope.holdRef(if (func.kw_names.len == 0)
        Value.absent
    else
        try ArrayBuffer.init(&rt.heap, func.kw_names.len));
    for (func.kw_names) |n| {
        kw_names_ref.get().cast(ArrayBuffer).push(&rt.heap, Value.fromSymbolId(try rt.intern(n)));
    }

    const iseq = try RISeq.init(
        &rt.heap,
        try rt.intern(func.getName()),
        words.items,
        consts_ref.get(),
        children_ref.get(),
        pools.symbols.items,
        compiled.catches,
        call_infos_ref.get(),
        kw_names_ref.get(),
        origins.regions(),
        func.arity,
        rt.cISeq,
    );
    return iseq;
}

/// Builds an `RISeq`'s line program: one row per pc whose source position differs from
/// the pc before it, which is what makes the program cover every pc while costing
/// roughly a byte per *expression* rather than per instruction.
///
/// The positions are resolved to `path:line:column` here, while the source text is
/// still alive. A pc whose origin is `.none` gets no row and so inherits the position
/// of the last pc that had one; there is nothing better to say about it, and the
/// instruction it belongs to came from somewhere.
const OriginBuilder = struct {
    mem: std.mem.Allocator,
    rt: *Runtime,
    table: ?*const source.OriginTable,

    program: line_program.Encoder = .{},
    nodes: node_program.Encoder = .{}, // Prism Node IDs
    /// The file the rows so far are lines in, or null before the first row.
    path: ?SymbolId = null,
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

        const path = try self.rt.intern(loc.path);
        if (self.path) |already| {
            // One file per sequence is what lets the path live on the `RISeq` instead of
            // in every row.
            if (already != path) return error.OriginPathMismatch;
        } else self.path = path;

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
            .path = self.path orelse @fromBackingInt(0),
            .program = self.program.bytes.items,
            .node_program = self.nodes.bytes.items,
        };
    }
};

/// One encoded instruction back as a `LirInsn`, pools resolved.
///
/// This exists so `dump` can hand words to `lir.printFunction` instead of carrying a
/// second copy of the formatter. `func` supplies `defmethod`'s target: the ISeq
/// stores a child *index*, and the LIR wants the `*Function`, so the two trees are
/// walked in step.
fn toLir(rt: *Runtime, iseq: *RISeq, func: *Function, word: u64) !lir.LirInsn {
    return switch (try decode(word)) {
        .mov => |x| .{ .mov = .{ .dst = x.dst, .src = x.src } },
        .ldrslot => |x| .{ .ldrslot = .{ .dst = x.dst, .slot = x.slot } },
        .strslot => |x| .{ .strslot = .{ .slot = x.slot, .src = x.src } },
        .ldrcref => |x| .{ .ldrcref = .{ .dst = x.dst } },
        .ldrfrozencore => |x| .{ .ldrfrozencore = .{ .dst = x.dst } },
        .ldrblock => |x| .{ .ldrblock = .{ .dst = x.dst } },
        .ldrimm => |x| .{ .ldrimm = .{ .dst = x.dst, .val = try immediateAt(iseq, x.k) } },
        .dup => |x| .{ .dup = .{ .dst = x.dst, .src = x.src, .layout = x.layout } },
        .toregexp => |x| .{ .toregexp = .{ .dst = x.dst, .src = x.src, .options = x.options } },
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
            .what = try symbolAt(rt, iseq, x.sym),
            .kind = x.kind,
        } },
        .strconst => |x| .{ .strconst = .{
            .owner = x.owner,
            .name = try symbolAt(rt, iseq, x.sym),
            .src = x.src,
        } },
        .tst => |x| .{ .tst = .{ .dst = x.dst, .src = x.src } },
        .islayout => |x| .{ .islayout = .{ .dst = x.dst, .src = x.src, .layout = x.layout } },
        .guardlayout => |x| .{ .guardlayout = .{ .dst = x.dst, .src = x.src, .layout = x.layout } },
        .fixaddi => |x| .{ .fixaddi = .{ .dst = x.dst, .src = x.src, .imm = x.imm } },
        .ldrcbase => |x| .{ .ldrcbase = .{ .dst = x.dst, .cref = x.cref } },
        .defmethod => |x| .{ .defmethod = .{
            .cref = x.cref,
            .name = try symbolAt(rt, iseq, x.sym),
            .func = if (x.child < func.children.len)
                func.children[x.child]
            else
                return error.ChildIndexOutOfRange,
        } },
        .defsmethod => |x| .{ .defsmethod = .{
            .recv = x.recv,
            .cref = x.cref,
            .name = try symbolAt(rt, iseq, x.sym),
            .func = if (x.child < func.children.len)
                func.children[x.child]
            else
                return error.ChildIndexOutOfRange,
        } },
        .defclass => |x| .{ .defclass = .{
            .cbase = x.cbase,
            .cref = x.cref,
            .super = x.super,
            .name = try symbolAt(rt, iseq, x.sym),
            .func = if (x.child < func.children.len)
                func.children[x.child]
            else
                return error.ChildIndexOutOfRange,
        } },
        .defsclass => |x| .{ .defsclass = .{
            .recv = x.recv,
            .cref = x.cref,
            .func = if (x.child < func.children.len)
                func.children[x.child]
            else
                return error.ChildIndexOutOfRange,
        } },
        .defmodule => |x| .{ .defmodule = .{
            .cbase = x.cbase,
            .cref = x.cref,
            .name = try symbolAt(rt, iseq, x.sym),
            .func = if (x.child < func.children.len)
                func.children[x.child]
            else
                return error.ChildIndexOutOfRange,
        } },
        .makeblock => |x| .{ .makeblock = .{
            .dst = x.dst,
            .self = x.self,
            .cref = x.cref,
            .ep = x.ep,
            .func = if (x.child < func.children.len)
                func.children[x.child]
            else
                return error.ChildIndexOutOfRange,
        } },
        .escape_env => |x| .{ .escape_env = .{ .dst = x.dst, .cur = x.cur } },
        .checkblock => |x| .{ .checkblock = .{ .dst = x.dst, .src = x.src } },
        .ldrblockself => |x| .{ .ldrblockself = .{ .dst = x.dst, .src = x.src } },
        .invokeblock => |x| .{ .invokeblock = .{ .argc = x.argc } },
        .call => |x| blk: {
            const info = try callInfoAt(iseq, x.ci);
            break :blk .{ .call = .{
                .name = rt.symbols.nameOf(info.name),
                .argc = @intCast(info.argc),
                .has_block = info.flags.has_block,
                .self_call = info.flags.self_call,
                .super = info.flags.is_super,
                .has_splat = info.flags.has_splat,
                .has_forward = info.flags.has_forward,
            } };
        },
        .push2 => |x| .{ .push2 = .{ .a = x.a, .b = x.b } },
        .pop2 => |x| .{ .pop2 = .{ .a = x.a, .b = x.b } },
        .pushframe => |x| .{ .pushframe = .{ .slots = x.slots, .preserved = &.{} } },
        .popframe => |x| .{ .popframe = .{ .slots = x.slots, .preserved = &.{} } },
        .jump => |x| .{ .jump = .{ .target = x.target } },
        .brif => |x| .{ .brif = .{ .cond = x.cond, .truthy = x.truthy, .falsy = x.falsy } },
        .leave => |x| .{ .leave = .{ .src = x.src, .depth = x.depth } },
        .ldrep => |x| .{ .ldrep = .{ .dst = x.dst, .depth = x.depth } },
        .ldrlocal => |x| .{ .ldrlocal = .{ .dst = x.dst, .ep = x.ep, .offset = x.offset } },
        .newhash => |x| .{ .newhash = .{ .dst = x.dst, .size = x.size } },
        .newarray => |x| .{ .newarray = .{ .dst = x.dst, .size = x.size } },
        .newrange => |x| .{ .newrange = .{ .dst = x.dst, .begin = x.begin, .end = x.end, .exclude = x.exclude != 0 } },
        .aset => |x| .{ .aset = .{ .recv = x.recv, .key = x.key, .value = x.value } },
        .aref => |x| .{ .aref = .{ .dst = x.dst, .recv = x.recv, .key = x.key } },
        .alias => |x| .{ .alias = .{ .cref = x.cref, .new_name = x.new_name, .old_name = x.old_name } },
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
        .invokebuiltin => |x| .{ .invokebuiltin = .{ .index = x.index, .argc = x.argc } },
        .strlocal => |x| .{ .strlocal = .{ .ep = x.ep, .offset = x.offset, .src = x.src } },
        .ldrexc => |x| .{ .ldrexc = .{ .dst = x.dst } },
        .strexc => |x| .{ .strexc = .{ .src = x.src } },
        .ldrglobal => |x| .{ .ldrglobal = .{ .dst = x.dst, .name = try symbolAt(rt, iseq, x.sym) } },
        .strglobal => |x| .{ .strglobal = .{ .name = try symbolAt(rt, iseq, x.sym), .src = x.src } },
        .pusharg => |x| .{ .pusharg = .{ .src = x.src } },
        .pushcount => |x| .{ .pushcount = .{ .count = x.count } },
        .ldrarg => |x| .{ .ldrarg = .{ .dst = x.dst, .back = x.back } },
        .dropargs => |x| .{ .dropargs = .{ .count = x.count } },
        .ldrlayout => |x| .{ .ldrlayout = .{ .dst = x.dst } },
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
    return rt.symbols.nameOf(pool[i]);
}

fn callInfoAt(iseq: *RISeq, i: u16) !CallInfo {
    const pool = iseq.callInfoSlice();
    if (i >= pool.len) return error.CallInfoIndexOutOfRange;
    return CallInfo.fromValue(pool[i]);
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
pub fn dump(mem: std.mem.Allocator, environ: std.process.Environ, func: *Function, w: *std.Io.Writer) !void {
    const rt = try Runtime.init(mem, Gc.init(mem));
    defer rt.deinit();
    // Registered as the root source before bootstrap allocates anything, exactly as
    // `VM.init` does it.
    rt.gc.register(rt);
    try rt.bootstrap(environ);

    // No handle here: `dumpISeq` takes the sequence by value and roots it itself, and
    // nothing allocates between `encode` returning and that happening.
    try dumpISeq(mem, rt, try encode(mem, rt, func), func, false, w);
}

/// `dump` plus each instruction's source position, read back out of the encoded
/// sequence rather than out of the compile — so what it prints is exactly what a
/// backtrace would have to work with.
pub fn dumpOrigins(mem: std.mem.Allocator, environ: std.process.Environ, func: *Function, w: *std.Io.Writer) !void {
    const rt = try Runtime.init(mem, Gc.init(mem));
    defer rt.deinit();
    rt.gc.register(rt);
    try rt.bootstrap(environ);
    try dumpISeq(mem, rt, try encode(mem, rt, func), func, true, w);
}

fn dumpISeq(
    mem: std.mem.Allocator,
    rt: *Runtime,
    iseq_val: Value,
    func: *Function,
    origins: bool,
    w: *std.Io.Writer,
) !void {
    // Rooted for the extent of this function, which is what the recursion below needs:
    // a child's `dumpISeq` may allocate, and after it returns the parent still has to
    // find child *i + 1*. A `Value` parameter cannot survive that — it is a copy the
    // collector never sees — so `held` is read through on both sides of the loop.
    //
    // One handle per level of nesting, the same bound `encode` has.
    const scope = rt.heap.scope();
    defer scope.release();
    const held = scope.hold(RISeq, iseq_val);

    const insns = try mem.alloc(lir.LirInsn, held.ptr().insn_len);
    defer mem.free(insns);
    // Nothing may allocate from the heap between here and `printFunction`: `toLir`
    // leaves borrowed literal bytes in `insns` (see `literalAt`), and a relocation would
    // leave every one of them pointing into a vacated cell.
    for (held.ptr().insns(), insns) |word, *slot| slot.* = try toLir(rt, held.ptr(), func, word);

    const positions: ?[]const ?lir.Position = if (origins) try readPositions(mem, rt, held.ptr()) else null;
    defer if (positions) |p| mem.free(p);

    try lir.printFunctionWith(mem, rt.symbols.nameOf(held.ptr().name), insns, positions, w);

    // In step: `encode` builds `children` by walking `func.children` in order, so
    // index *i* is the same function in both trees. `defmethod`'s operand is that
    // same index, which is what lets `toLir` resolve it above.
    for (func.children, 0..) |child_func, i| {
        try dumpISeq(mem, rt, held.ptr().childSlice()[i], child_func, origins, w);
    }
}

fn readPositions(mem: std.mem.Allocator, rt: *Runtime, iseq: *RISeq) ![]const ?lir.Position {
    const out = try mem.alloc(?lir.Position, iseq.insn_len);
    @memset(out, null);
    if (iseq.origin_len == 0) return out;

    // Filled forward from each row to the next, because that is what a row means: the
    // dump shows the position of every pc, not only of the pcs that got a row.
    const path = rt.symbols.nameOf(iseq.origin_path);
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
const fixtures = @import("test_fixtures.zig");

/// Publish hand-written words as an `RISeq`, for the tests whose programs the compiler
/// will not emit. Takes the pools the way a reader thinks of them — constants as
/// immediates or literal bytes, names as strings — and builds the same two cells
/// `encode` would: frozen `RString`s for the first, `SymbolId`s for the second.
///
/// The caller must root the result before its next allocation; passing it straight to
/// `VM.eval` does that, since the control frame is the root.
/// A call site as a reader thinks of it — name and shape — which `handEncode` interns
/// into a `CallInfo`. The `.call` words a test hand-writes carry the index into the
/// order these appear in.
const CallSpec = struct {
    name: []const u8,
    argc: u16,
    has_block: bool = false,
    self_call: bool = false,
};

fn handEncode(
    rt: *Runtime,
    name: []const u8,
    words: []const u64,
    consts: []const lir.Immediate,
    names: []const []const u8,
    catches: []const CatchEntry,
    calls: []const CallSpec,
) !Value {
    const scope = rt.heap.scope();
    defer scope.release();

    const k = scope.holdRef(if (consts.len == 0)
        Value.absent
    else
        try ArrayBuffer.init(&rt.heap, consts.len));
    for (consts) |c| {
        const val = switch (c) {
            .imm => |v| v,
            .str => |x| try rt.newFrozenStringIn(x.bytes, x.enc),
            .encoding => |e| encoding.REncoding.of(rt, e),
            // Compiled here, once: a literal is the same `Regexp` object on
            // every evaluation, and a pattern Onigmo rejects raises now.
            .regexp => |x| try RRegexp.init(rt, try rt.newFrozenStringIn(x.bytes, x.enc), x.options),
        };
        k.get().cast(ArrayBuffer).push(&rt.heap, val);
    }

    var ids: std.ArrayList(SymbolId) = .empty;
    defer ids.deinit(rt.mem);
    for (names) |n| try ids.append(rt.mem, try rt.intern(n));

    const ci = scope.holdRef(if (calls.len == 0)
        Value.absent
    else
        try ArrayBuffer.init(&rt.heap, calls.len));
    for (calls) |spec| {
        const info: CallInfo = .{
            .name = try rt.intern(spec.name),
            .argc = spec.argc,
            .flags = .{ .has_block = spec.has_block, .self_call = spec.self_call },
        };
        ci.get().cast(ArrayBuffer).push(&rt.heap, info.toValue());
    }

    return RISeq.init(
        &rt.heap,
        try rt.intern(name),
        words,
        k.get(),
        Value.absent,
        ids.items,
        catches,
        ci.get(),
        Value.absent,
        .{},
        .{},
        rt.cISeq,
    );
}

test "every opcode round-trips its own fields" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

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
            .insn = .{ .islayout = .{ .dst = 2, .src = 7, .layout = .string } },
            .want = .{ .islayout = .{ .op = .islayout, .dst = 2, .src = 7, .layout = .string } },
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
            .insn = .{ .ldrimm = .{ .dst = 5, .val = .{ .imm = .qtrue } } },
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
            .insn = .{ .push2 = .{ .a = 0, .b = 1 } },
            .want = .{ .push2 = .{ .op = .push2, .a = 0, .b = 1 } },
        },
        .{
            .insn = .{ .pop2 = .{ .a = 1, .b = 0 } },
            .want = .{ .pop2 = .{ .op = .pop2, .a = 1, .b = 0 } },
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
            .insn = .{ .leave = .{ .src = 5, .depth = 2 } },
            .want = .{ .leave = .{ .op = .leave, .src = 5, .depth = 2 } },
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

    var pools: Pools = .{ .mem = mem, .rt = vm.rt, .children = &.{} };
    defer pools.deinit();

    for (cases) |c| {
        const word = try encodeInsn(&pools, c.insn);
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

test "the widest layout occupies the bits it claims to" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    var pools: Pools = .{ .mem = mem, .rt = vm.rt, .children = &.{} };
    defer pools.deinit();

    // Against a literal word, which is the only thing that pins the *layout*. Every
    // other test in this file goes through `Brif` in both directions, so reordering
    // its fields would round-trip and print identically — symmetric wrongness that
    // only raw bits can see. `brif` because it is the widest: three operands and a
    // pad, so a field at the wrong offset moves a value somewhere visible here.
    //
    // The field offsets are pinned by the shifts below; the opcode byte is computed,
    // not hardcoded, so inserting an opcode above `brif` no longer shifts this
    // literal. `Op.brif`'s value is just `LirInsn`'s field order and nothing persists
    // it across runs, so there is nothing to pin there — only the offsets matter, and
    // a field (including `op`) at the wrong offset still fails here.
    //
    //   falsy 22 ───────────┐        truthy 11 ─┐   cond 3 ─┐  ┌─ op .brif
    const want: u64 = (@as(u64, 22) << 32) | (11 << 16) | (3 << 8) | @backingInt(Op.brif);
    const word = try encodeInsn(&pools, .{
        .brif = .{ .cond = 3, .truthy = 11, .falsy = 22 },
    });
    try testing.expectEqual(want, word);
}

test "defmethod encodes a child index and a pooled name" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const cfg = try function_mod.compileScope(mem,
        \\ def foo; end
        \\ def bar; end
    );
    defer cfg.deinit();

    var pools: Pools = .{ .mem = mem, .rt = vm.rt, .children = cfg.children };
    defer pools.deinit();

    // The second child, so a hardcoded 0 fails.
    const word = try encodeInsn(&pools, .{
        .defmethod = .{ .cref = 5, .name = "bar", .func = cfg.children[1] },
    });
    const def = (try decode(word)).defmethod;
    try testing.expectEqual(1, def.child);
    try testing.expectEqualStrings("bar", vm.rt.symbols.nameOf(pools.symbols.items[def.sym]));
    // The two operands sharing the word with `sym` and `child`: a layout that
    // overlapped them would still read the child index back correctly.
    try testing.expectEqual(5, def.cref);

    // A function that is not a child of this one cannot be named by an index into a
    // list it is absent from, and silently encoding 0 would call the wrong method.
    try testing.expectError(error.ChildNotFound, encodeInsn(&pools, .{
        .defmethod = .{ .cref = 0, .name = "nope", .func = cfg },
    }));
}

test "defclass encodes a child index and a pooled name" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const cfg = try function_mod.compileScope(mem,
        \\ def foo; end
        \\ class Bar; end
    );
    defer cfg.deinit();

    var pools: Pools = .{ .mem = mem, .rt = vm.rt, .children = cfg.children };
    defer pools.deinit();

    // The second child, so a hardcoded 0 fails.
    const word = try encodeInsn(&pools, .{
        .defclass = .{ .cbase = 3, .cref = 5, .super = 7, .name = "Bar", .func = cfg.children[1] },
    });
    const dc = (try decode(word)).defclass;
    try testing.expectEqual(1, dc.child);
    try testing.expectEqualStrings("Bar", vm.rt.symbols.nameOf(pools.symbols.items[dc.sym]));
    // The three register operands sharing the word with `sym` and `child`.
    try testing.expectEqual(3, dc.cbase);
    try testing.expectEqual(5, dc.cref);
    try testing.expectEqual(7, dc.super);
}

test "defmodule encodes a child index and a pooled name" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const cfg = try function_mod.compileScope(mem,
        \\ def foo; end
        \\ module Bar; end
    );
    defer cfg.deinit();

    var pools: Pools = .{ .mem = mem, .rt = vm.rt, .children = cfg.children };
    defer pools.deinit();

    // The second child, so a hardcoded 0 fails.
    const word = try encodeInsn(&pools, .{
        .defmodule = .{ .cbase = 3, .cref = 5, .name = "Bar", .func = cfg.children[1] },
    });
    const dm = (try decode(word)).defmodule;
    try testing.expectEqual(1, dm.child);
    try testing.expectEqualStrings("Bar", vm.rt.symbols.nameOf(pools.symbols.items[dm.sym]));
    // `DefModule` has no `super`, so `sym` and `child` sit where `defclass` puts
    // `super` and `sym`. Decoding through the wrong struct reads these as garbage.
    try testing.expectEqual(3, dm.cbase);
    try testing.expectEqual(5, dm.cref);
}

test "makeblock encodes a child index, three registers, and an arity" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const cfg = try function_mod.compileScope(mem,
        \\ def foo; end
        \\ def bar; end
    );
    defer cfg.deinit();

    var pools: Pools = .{ .mem = mem, .rt = vm.rt, .children = cfg.children };
    defer pools.deinit();

    // The second child, so a hardcoded 0 fails.
    const word = try encodeInsn(&pools, .{
        .makeblock = .{ .dst = 2, .self = 3, .cref = 4, .ep = 5, .func = cfg.children[1] },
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
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    var pools: Pools = .{ .mem = mem, .rt = vm.rt, .children = &.{} };
    defer pools.deinit();

    const with = (try decode(try encodeInsn(&pools, .{
        .call = .{ .name = "each", .argc = 1, .has_block = true },
    }))).call;
    try testing.expect(pools.call_infos.items[with.ci].info.flags.has_block);

    const without = (try decode(try encodeInsn(&pools, .{
        .call = .{ .name = "each", .argc = 1 },
    }))).call;
    try testing.expect(!pools.call_infos.items[without.ci].info.flags.has_block);

    // The flag is part of the call-info identity, so the two sites cannot share an entry.
    try testing.expect(with.ci != without.ci);
}

test "call round-trips its is_super bit, and the flag keys the call-info pool" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    var pools: Pools = .{ .mem = mem, .rt = vm.rt, .children = &.{} };
    defer pools.deinit();

    const sup = (try decode(try encodeInsn(&pools, .{
        .call = .{ .name = "foo", .argc = 1, .self_call = true, .super = true },
    }))).call;
    try testing.expect(pools.call_infos.items[sup.ci].info.flags.is_super);

    const plain = (try decode(try encodeInsn(&pools, .{
        .call = .{ .name = "foo", .argc = 1, .self_call = true },
    }))).call;
    try testing.expect(!pools.call_infos.items[plain.ci].info.flags.is_super);

    // Same name, same argc, same self_call: only the flag separates them, so the dedup
    // must not collapse a `super` site onto the ordinary call it shadows.
    try testing.expect(sup.ci != plain.ci);

    // And it survives the packed-immediate trip, which is how a call site's flags reach
    // the interpreter: `callInfoSlice()` holds `Value`s, not `CallInfo`s. `toLir`'s read
    // back out is covered end to end by the `--lir` dump once the compiler emits `super`.
    const packed_back = CallInfo.fromValue(pools.call_infos.items[sup.ci].info.toValue());
    try testing.expect(packed_back.flags.is_super);
    try testing.expectEqual(pools.call_infos.items[sup.ci].info, packed_back);
}

test "the pools dedup" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Three `puts` calls and three `0` constants — one call-info entry and one const
    // entry each if the append-if-absent scan works, three if it does not.
    const cfg = try function_mod.compileScope(mem,
        \\ puts 0
        \\ puts 0
        \\ puts 0
    );
    defer cfg.deinit();

    const scope = vm.rt.heap.scope();
    defer scope.release();
    const iseq = scope.hold(RISeq, try encode(mem, vm.rt, cfg));

    // More instructions than pool entries, which is the property being tested — the
    // tables are not just short, they are short *because* of the dedup.
    try testing.expect(iseq.ptr().insn_len > 6);
    try testing.expectEqual(1, iseq.ptr().callInfoSlice().len);
    try testing.expectEqualStrings("puts", vm.rt.symbols.nameOf(CallInfo.fromValue(iseq.ptr().callInfoSlice()[0]).name));

    var zeros: usize = 0;
    for (iseq.ptr().insns()) |word| {
        if ((try decode(word)) == .ldrimm) zeros += 1;
    }
    try testing.expectEqual(3, zeros);
    try testing.expectEqual(1, iseq.ptr().constSlice().len);
    try testing.expectEqual(Value.fromInt(0), iseq.ptr().constSlice()[0]);

    // Nothing in this program names a child sequence, so that pool is not merely empty —
    // it was never allocated. An ISeq that defines no methods costs no cell for them.
    try testing.expectEqual(Value.absent, iseq.ptr().children);
}

test "the encoder rejects what it cannot narrow" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Hand-built, because `lir.compile` cannot produce any of these — which is
    // exactly why they are worth a test. Each one truncated instead of rejected is a
    // program that runs and is wrong.
    const cases = [_]struct { insn: lir.LirInsn, want: anyerror }{
        // An unresolved label. Truncating `maxInt(u32)` to `u16` yields 65535, a
        // plausible-looking position, which `lir.verify` would then have accepted for
        // any function that long.
        .{ .insn = .{ .jump = .{ .target = lir.unresolved } }, .want = error.InvalidTarget },
        .{ .insn = .{ .jump = .{ .target = 70000 } }, .want = error.TargetOutOfRange },
        .{ .insn = .{ .brif = .{ .cond = 0, .truthy = 1, .falsy = 70000 } }, .want = error.TargetOutOfRange },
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

    var pools: Pools = .{ .mem = mem, .rt = vm.rt, .children = &.{} };
    defer pools.deinit();

    for (cases) |c| try testing.expectError(c.want, encodeInsn(&pools, c.insn));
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

test "one word per instruction, so a lir target is already a word index" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // The property Part A bought and Part B depends on. If it ever stops holding, the
    // encoder needs a position map and a branch-fixup pass, and every `brif` target
    // silently points at the wrong instruction until then.
    const cfg = try function_mod.compileScope(mem,
        \\ a = 1
        \\ while a > 0
        \\   a = a - 1
        \\ end
    );
    defer cfg.deinit();

    const compiled = try lir.compile(mem, cfg);
    defer compiled.deinit(mem);
    const insns = compiled.insns;

    const scope = vm.rt.heap.scope();
    defer scope.release();
    const iseq = scope.hold(RISeq, try encode(mem, vm.rt, cfg));

    try testing.expectEqual(insns.len, iseq.ptr().insn_len);

    // And each word's target agrees with the LIR instruction at the same index.
    for (insns, iseq.ptr().insns()) |insn, word| {
        switch (insn) {
            .brif => |x| {
                const b = (try decode(word)).brif;
                try testing.expectEqual(x.truthy, @as(lir.Target, b.truthy));
                try testing.expectEqual(x.falsy, @as(lir.Target, b.falsy));
            },
            .jump => |x| {
                const j = (try decode(word)).jump;
                try testing.expectEqual(x.target, @as(lir.Target, j.target));
            },
            else => {},
        }
    }
}

test "an encoded sequence reports the line of each call it contains" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const cfg = try function_mod.compileScope(mem,
        \\ x = 1
        \\ y = x + 2
        \\ puts y
    );
    defer cfg.deinit();

    const scope = vm.rt.heap.scope();
    defer scope.release();
    const iseq = scope.hold(RISeq, try encode(mem, vm.rt, cfg));

    // Walk the words rather than the LIR: the point is that the *encoded* form can
    // answer for a pc, with nothing from the compile still alive.
    var lines: std.ArrayList(u32) = .empty;
    defer lines.deinit(mem);
    for (iseq.ptr().insns(), 0..) |word, pc| {
        switch (try decode(word)) {
            .call => {},
            else => continue,
        }
        const pos = iseq.ptr().positionAt(pc).?;
        try lines.append(mem, pos.line);
        try testing.expectEqualStrings("(test)", vm.rt.symbols.nameOf(pos.path));
    }

    // `x + 2` on line 2, `puts y` on line 3, in that order.
    try testing.expectEqualSlices(u32, &.{ 2, 3 }, lines.items);
}

test "an encoded sequence has a position for every one of its pcs" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const cfg = try function_mod.compileScope(mem,
        \\ a = 1
        \\ b = 2
        \\ if a > b
        \\   puts a
        \\ else
        \\   puts b
        \\ end
    );
    defer cfg.deinit();

    const scope = vm.rt.heap.scope();
    defer scope.release();
    const iseq = scope.hold(RISeq, try encode(mem, vm.rt, cfg));

    // Total coverage is the whole point of the line program: there is no pc a
    // backtrace can land on that the sequence cannot answer for, including the ones
    // that only move registers around.
    for (0..iseq.ptr().insn_len) |pc| {
        const pos = iseq.ptr().positionAt(pc) orelse {
            std.debug.print("no position for pc {d}\n", .{pc});
            return error.MissingPosition;
        };
        // The fixture is seven lines and every line of it compiles to something.
        try testing.expect(pos.line >= 1 and pos.line <= 7);
    }

    // And it is cheaper than the words it describes, which is the reason for the
    // deltas: a fixed-size row per position would be several times this.
    try testing.expect(iseq.ptr().origin_len < iseq.ptr().insn_len * @sizeOf(u64));
}

test "consecutive pcs from one expression cost one row" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // `a[0] = 3` lowers to an `aset` and the register traffic around it, so several
    // consecutive pcs come from the same expression.
    const cfg = try function_mod.compileScope(mem,
        \\ a = [1, 2]
        \\ a[0] = 3
    );
    defer cfg.deinit();

    const scope = vm.rt.heap.scope();
    defer scope.release();
    const iseq = scope.hold(RISeq, try encode(mem, vm.rt, cfg));

    var rows: usize = 0;
    var it: line_program.Iterator = .{ .program = iseq.ptr().originProgram() };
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
    try testing.expect(rows < iseq.ptr().insn_len);
    try testing.expectEqual(@as(?u32, 0), if (line_program.lookup(iseq.ptr().originProgram(), 0)) |r| r.pc else null);
}

/// Compile, encode and run `src`, and return what its `leave` carried.
///
/// The VM dies with this function, and so does its heap, so this is only usable for
/// results that are immediates. A test whose answer is a heap object has to hold the VM
/// open itself — see the `newstr` test below.
fn evalSource(mem: std.mem.Allocator, src: []const u8) !Value {
    return evalSourceWithRegs(mem, src, lir.num_regs);
}

/// `evalSource` with the allocatable register file shrunk to `regs`, which is how a
/// fixture small enough to read is made to spill. See `lir.compileWithRegs`.
fn evalSourceWithRegs(mem: std.mem.Allocator, src: []const u8, regs: usize) !Value {
    const cfg = try function_mod.compileScope(mem, src);
    defer cfg.deinit();

    // The VM before the encode: the ISeq is allocated in its heap.
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    return vm.eval(try encodeWithRegs(mem, vm.rt, cfg, regs));
}

test "eval returns the value a leave carries" {
    // The whole pipeline for the smallest program there is: pushframe, one ldrimm,
    // popframe, leave.
    try testing.expectEqual(Value.fromInt(2), try evalSource(testing.allocator, "2"));
}

test "eval dispatches a call and gets the result back in ret" {
    const mem = testing.allocator;

    // Each of these is a push run, an argument parallel copy, a call, and the rescue of
    // the result out of `ret` — the sequence `emitCall` builds.
    try testing.expectEqual(Value.fromInt(3), try evalSource(mem, "1 + 2"));
    try testing.expectEqual(Value.fromInt(6), try evalSource(mem, "2 * 3"));
    try testing.expectEqual(Value.fromInt(-1), try evalSource(mem, "2 - 3"));
    try testing.expectEqual(Value.qtrue, try evalSource(mem, "1 < 2"));
    try testing.expectEqual(Value.qfalse, try evalSource(mem, "1 > 2"));

    // Two call sites in sequence, so the first result has to survive the second's push
    // run. (Written through a local because the compiler has no parenthesized
    // expressions yet, not because the nesting matters here.)
    try testing.expectEqual(Value.fromInt(9), try evalSource(mem,
        \\ a = 1 + 2
        \\ a * 3
    ));
}

test "eval defines a Ruby method and calls it" {
    const mem = testing.allocator;

    // The whole point of the change, at its smallest: `defmethod` installs the
    // child sequence on the class the `def`'s cref names, and `call` finds it there
    // and enters it. A top-level `def` reaching a top-level call is not obvious —
    // the receiver is `nil`, so the lookup starts at `NilClass` and only finds `foo`
    // by walking up to the `Object` the cref pointed at.
    try testing.expectEqual(Value.fromInt(42), try evalSource(mem,
        \\ def foo
        \\   42
        \\ end
        \\ foo
    ));

    // With an argument, which is the callee reading `getparam 1` out of the register
    // the caller's parallel copy put it in.
    try testing.expectEqual(Value.fromInt(3), try evalSource(mem,
        \\ def foo(a)
        \\   a + 1
        \\ end
        \\ foo(2)
    ));

    // Three parameters is the most the register model allows (`max_args` counts the
    // receiver), so this is the widest call that can exist.
    try testing.expectEqual(Value.fromInt(9), try evalSource(mem,
        \\ def add3(a, b, cc)
        \\   d = a + b
        \\   d + cc
        \\ end
        \\ add3(2, 3, 4)
    ));
}

test "eval returns nil from a def and keeps going" {
    // `defmethod` has no destination register, so a `def` cannot be the value of
    // the expression it is: it used to lower to `leave r0` reading a register nothing
    // wrote, which printed whatever `self` happened to leave there. Two statements,
    // because the interesting half is that the *first* one's value is discardable and
    // the second still runs.
    try testing.expectEqual(Value.qnil, try evalSource(testing.allocator,
        \\ def foo
        \\ end
    ));
}

test "a method body reads the cref it was defined in" {
    const mem = testing.allocator;

    // The reason the frame header holds a method entry rather than a bare ISeq. A
    // method's cref is captured on its `RMethodDef` at `def` time and reached through the
    // header by `ldrcref`; before that it came from `getparam 1`, which only a
    // top-level scope had, so this program did not fail at run time — it panicked in
    // `Scope.readVariable`, which has no fallback for a name nothing defined.
    try testing.expectEqual(Value.fromInt(5), try evalSource(mem,
        \\ X = 5
        \\ def foo
        \\   X
        \\ end
        \\ foo
    ));

    // A `def` inside a `def` reads `%cref` too — in the *enclosing* method's body, to
    // decide what to define the inner method on. Same panic before, and it is the case
    // that proves the header is per-frame: `outer`'s frame supplies the cref while
    // `outer` runs, not the top-level one that is no longer executing.
    try testing.expectEqual(Value.fromInt(7), try evalSource(mem,
        \\ def outer
        \\   def inner
        \\     7
        \\   end
        \\ end
        \\ outer
        \\ inner
    ));
}

test "a frame's method entry survives a collection inside its own body" {
    if (@import("build_options").gc_backend != .zig) return error.SkipZigTest;

    const mem = testing.allocator;

    // `"x"` is the point: `newstr` allocates, which under stress collects, which
    // relocates the callee's entry, its def, and the `RISeq` that def names — while that
    // sequence is mid-walk. Only the stack slot is repointed, so `Views.reload` has to
    // re-derive through it rather than through anything it cached. A version that
    // cached either hop reads a poisoned cell and stops at `error.InvalidOpcode`.
    const cfg = try function_mod.compileScope(mem,
        \\ def foo
        \\   "x"
        \\ end
        \\ foo
    );
    defer cfg.deinit();

    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const scope = vm.rt.heap.scope();
    defer scope.release();
    const iseq = scope.hold(RISeq, try encode(mem, vm.rt, cfg));

    // Stress goes on *after* the encode: relocating the ISeq tree as it is built is a
    // different test's job, and `eval` allocates before it has a frame to root from.
    vm.rt.gc.gc_stress = true;
    vm.rt.gc.gc_compact = true;

    const result = try vm.eval(iseq.get());
    try testing.expectEqualStrings("x", result.cast(RString).slice());
}

test "a method's def and bytecode survive collections after the defining program returned" {
    if (@import("build_options").gc_backend != .zig) return error.SkipZigTest;

    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Two separate programs, because the point is what the *first* one leaves behind:
    // its own ISeq tree is unreachable once it returns, so the only path to `foo`'s
    // bytecode is table -> entry -> def -> iseq. The split added a hop to that chain,
    // and a def whose `iseq` slot went untraced would be swept right here.
    _ = try vm.evalString(mem, "class C\n  def foo\n    \"x\"\n  end\nend\n");

    vm.rt.gc.gc_stress = true;
    vm.rt.gc.gc_compact = true;
    defer {
        vm.rt.gc.gc_stress = false;
        vm.rt.gc.gc_compact = false;
    }

    const result = try vm.evalString(mem, "C.new.foo");
    try testing.expectEqualStrings("x", result.cast(RString).slice());
}

test "eval unwinds nested frames and restores the caller's state" {
    const mem = testing.allocator;

    try testing.expectEqual(Value.fromInt(120), try evalSource(mem,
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
    try testing.expectEqual(Value.fromInt(30), try evalSource(mem,
        \\ def dbl(x)
        \\   x + x
        \\ end
        \\ a = dbl(5)
        \\ b = dbl(10)
        \\ a + b
    ));
}

test "eval leaves no frames or stack behind after a Ruby call" {
    const mem = testing.allocator;

    const cfg = try function_mod.compileScope(mem,
        \\ def foo(a)
        \\   a + 1
        \\ end
        \\ foo(2)
    );
    defer cfg.deinit();

    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    try testing.expectEqual(Value.fromInt(3), try vm.eval(try encode(mem, vm.rt, cfg)));
    try testing.expectEqual(0, vm.ec.sp);
    try testing.expectEqual(null, vm.ec.fp);
}

test "eval bounds recursion instead of running off the end" {
    // Unbounded recursion has to *raise*. Before frames were an explicit array this
    // was native `eval` recursion, where the failure mode is the process stack, which
    // is to say a segfault with no error to report.
    try expectRaise(testing.allocator,
        \\ def foo
        \\   foo
        \\ end
        \\ foo
    , "eSystemStackError", "stack level too deep");
}

test "eval checks a Ruby method's arity at the call site" {
    const mem = testing.allocator;

    // The arity travels from the `def`'s parameter list through the encoded word to
    // the def, and `argc` counts the receiver where `arity` does not — an
    // off-by-one either way turns one of these two into a pass.
    try expectRaise(mem,
        \\ def one(a)
        \\   a
        \\ end
        \\ one(1, 2)
    , "eArgumentError", "wrong number of arguments (given 2, expected 1)");
    try expectRaise(mem,
        \\ def two(a, b)
        \\   a + b
        \\ end
        \\ two(1)
    , "eArgumentError", "wrong number of arguments (given 1, expected 2)");
    // And the arity that is right still runs, so the check is not simply rejecting.
    try testing.expectEqual(Value.fromInt(1), try evalSource(mem,
        \\ def one(a)
        \\   a
        \\ end
        \\ one(1)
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

test "eval restores a push run in the order it was pushed" {
    // The mirror between `push2 a, b` and `pop2 b, a`, which is the one thing about the
    // stack that no other test here can see. Getting it wrong swaps two registers, so it
    // takes a fixture with three properties at once:
    //
    //   * a call site with **two distinct survivors**, so the run is a real `push2 r0, r1`
    //     and not the duplicated tail `push2 r0, r0` that every simpler fixture produces
    //     — a pair of identical operands is order-independent by construction;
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
    //
    // What this fixture does *not* reach is the `pop2` operand order — every push run in
    // it is the single-survivor `push2 r0, r0`, whose operands are identical. That is why
    // the test above exists.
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

test "eval honors negative integer literals and floor division" {
    const mem = testing.allocator;

    try testing.expectEqual(Value.fromInt(-7), try evalSource(mem, "-7"));
    try testing.expectEqual(Value.fromInt(-12), try evalSource(mem, "-3 * 4"));
    // Ruby integer division floors toward negative infinity.
    try testing.expectEqual(Value.fromInt(-4), try evalSource(mem, "-7 / 2"));
    try testing.expectEqual(Value.fromInt(3), try evalSource(mem, "7 / 2"));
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

    const cfg = try function_mod.compileScope(mem,
        \\ "hello"
    );
    defer cfg.deinit();

    // Inline rather than through `evalSource`, because the result is a cell owned by
    // this VM's `Gc` and reading it after `deinit` is a use-after-free.
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const result = try vm.eval(try encode(mem, vm.rt, cfg));
    try testing.expect(result.isHeapObject());
    try testing.expectEqualStrings("hello", result.cast(RString).slice());
}

test "unread getconst can error, it's not eliminated by DCE" {
    const mem = testing.allocator;

    try expectRaise(mem, "Foo; 1", "eNameError", "uninitialized constant Foo");
}

test "we can read the Object constant" {
    const mem = testing.allocator;

    const cfg = try function_mod.compileScope(mem,
        \\ Object
    );
    defer cfg.deinit();

    // Inline rather than through `evalSource`, because the result is a cell owned by
    // this VM's `Gc` and reading it after `deinit` is a use-after-free.
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const result = try vm.eval(try encode(mem, vm.rt, cfg));
    try testing.expect(result.isHeapObject());
    try testing.expectEqual(vm.rt.cObject, result);
}

test "we can set a constant and get a constant" {
    const mem = testing.allocator;

    const cfg = try function_mod.compileScope(mem,
        \\ Foo = 1
        \\ Foo
    );
    defer cfg.deinit();

    // Inline rather than through `evalSource`, because the result is a cell owned by
    // this VM's `Gc` and reading it after `deinit` is a use-after-free.
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const result = try vm.eval(try encode(mem, vm.rt, cfg));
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

    // Unbound name is a NameError; a non-module left-hand side is a TypeError. The
    // class matters as much as the fact of raising — a NameError for `5::Nope` would
    // mean the type check never ran.
    {
        const vm = try VM.init(mem);
        defer vm.deinit(mem);
        try testing.expectError(error.RubyException, evalInVM(vm, mem, "module A\nend\nA::Nope"));
        try testing.expectEqual(vm.rt.eNameError, vm.rt.classOf(vm.rt.errinfo));
    }
    {
        const vm = try VM.init(mem);
        defer vm.deinit(mem);
        try testing.expectError(error.RubyException, evalInVM(vm, mem, "5::Nope"));
        try testing.expectEqual(vm.rt.eTypeError, vm.rt.classOf(vm.rt.errinfo));
    }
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
    {
        const vm = try VM.init(mem);
        defer vm.deinit(mem);
        try testing.expectError(error.RubyException, evalInVM(vm, mem, "5::Nope = 1"));
        try testing.expectEqual(vm.rt.eTypeError, vm.rt.classOf(vm.rt.errinfo));
    }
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
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const nested = try vm.evalString(mem, "RubyVM::InstructionSequence");
    try testing.expect(nested.isClass());

    try testing.expectError(error.RubyException, vm.evalString(mem, "InstructionSequence"));
    try testing.expectEqual(vm.rt.eNameError, vm.rt.classOf(vm.rt.errinfo));
}

test "a constant store survives the collection its own table growth can trigger" {
    if (@import("build_options").gc_backend != .zig) return error.SkipZigTest;

    const mem = testing.allocator;

    // Strings rather than immediates, so the value being stored is itself movable, and
    // enough bindings to push `Object`'s table past a capacity boundary — `constSet`
    // allocates a fresh table and copies, mid-instruction. Under the stress settings
    // below every one of those allocations relocates the ISeq being executed, so a
    // `strconst` prong that skipped the four-view reload reads freed words on the
    // very next dispatch.
    const cfg = try function_mod.compileScope(mem,
        \\ A = "a"
        \\ B = "b"
        \\ C = "c"
        \\ D = "d"
        \\ E = "e"
        \\ F = "f"
        \\ A
    );
    defer cfg.deinit();

    const vm = try VM.init(mem);
    defer vm.deinit(mem);
    vm.rt.gc.gc_stress = true;
    vm.rt.gc.gc_compact = true;

    const result = try vm.eval(try encode(mem, vm.rt, cfg));
    // Read back through the constant table rather than off `result` alone: that is what
    // says the *stored* reference was fixed up, not just the register the load landed in.
    const bound = vm.rt.constGet(try vm.rt.intern("A")).?;
    try testing.expectEqual(bound, result);
    try testing.expectEqualStrings("a", bound.cast(RString).slice());
}

/// Two copies of one frozen literal, and nothing else:
///
/// ```
///   0  pushframe slots=0
///   1  ldrimm    r3, k0
///   2  dup       r1, r3, string
///   3  dup       r2, r3, string
///   4  popframe  slots=0
///   5  leave     r1
/// ```
///
/// Hand-encoded because the compiler will not emit it: two reads of one literal with both
/// results still live needs the same string written twice and both halves used, and
/// simplify would fold or delete most spellings of that.
fn twoStrings() [6]u64 {
    return .{
        @bitCast(FrameOp{ .op = .pushframe, .slots = 0 }),
        @bitCast(Const{ .op = .ldrimm, .dst = 3, .k = 0 }),
        @bitCast(Dup{ .op = .dup, .dst = 1, .src = 3, .layout = .string }),
        @bitCast(Dup{ .op = .dup, .dst = 2, .src = 3, .layout = .string }),
        @bitCast(FrameOp{ .op = .popframe, .slots = 0 }),
        @bitCast(Leave{ .op = .leave, .src = 1 }),
    };
}

test "the executing frame is the only thing rooting its ISeq" {
    if (@import("build_options").gc_backend != .zig) return error.SkipZigTest;

    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Every allocation below services a collection that relocates and poisons every
    // survivor — so the two `dup`s are two chances to lose the sequence being
    // executed.
    vm.rt.gc.gc_stress = true;
    vm.rt.gc.gc_compact = true;

    var insns = twoStrings();

    const iseq = try handEncode(vm.rt, "unrooted", &insns, &.{.{ .str = .{ .bytes = "survivor", .enc = .utf_8 } }}, &.{}, &.{}, &.{});
    const result = try vm.eval(iseq);

    try testing.expectEqualStrings("survivor", result.cast(RString).slice());
}

test "dup hands out a copy, not the frozen literal in the ISeq's own pool" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    var insns = twoStrings();

    // Held, because unlike the test above this one has to still name the ISeq afterwards
    // to look at its constant pool. Plain collector settings for the same reason: the
    // three addresses compared below have to stay put.
    const scope = vm.rt.heap.scope();
    defer scope.release();
    const iseq = scope.holdRef(try handEncode(vm.rt, "two_strings", &insns, &.{.{ .str = .{ .bytes = "hello", .enc = .utf_8 } }}, &.{}, &.{}, &.{}));

    _ = try vm.eval(iseq.get());

    // `eval` does not clear the register file on the way out, so both results are still
    // where the program left them.
    const first = vm.ec.regs[1];
    const second = vm.ec.regs[2];
    const pooled = iseq.get().cast(RISeq).constSlice()[0];

    // Without the magic comment a Ruby string literal evaluates to a fresh mutable String
    // every time control reaches it, so all three of these are distinct objects with equal
    // bytes. Handing back `pooled` would pass every other test in this file — and then
    // `x = "a"; x << "b"` would edit the program. The pool's own copy is frozen, which is
    // what makes that failure loud rather than silent.
    try testing.expect(pooled.isFrozen());
    try testing.expect(!first.isFrozen());
    try testing.expect(!second.isFrozen());
    try testing.expect(first.raw() != second.raw());
    try testing.expect(first.raw() != pooled.raw());
    try testing.expect(second.raw() != pooled.raw());
    for ([_]Value{ first, second, pooled }) |v| {
        try testing.expectEqualStrings("hello", v.cast(RString).slice());
    }

    // And a copy carries the class, so the dup is a String rather than a classless cell.
    try testing.expectEqual(vm.rt.cString, vm.rt.classOf(first));
}

test "the root scan reports exactly the heap slots in the register file and the live stack" {
    const mem = testing.allocator;

    const cfg = try function_mod.compileScope(mem,
        \\ "rooted"
    );
    defer cfg.deinit();

    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const result = try vm.eval(try encode(mem, vm.rt, cfg));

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

test "a frame entered over a used stack region exposes none of the previous frame's slots" {
    const mem = testing.allocator;

    // Hand-encoded because the compiler emits one frame per `eval`, and the hazard needs
    // two over the same addresses. A method table would produce this shape from Ruby; until
    // then these words are the only way to reach it.
    //
    //   0  pushframe slots=2
    //   1  ldrimm    r1, "left behind"
    //   2  strslot   slot0 <- r1
    //   3  ldrimm    r2, "also left behind"
    //   4  strslot   slot1 <- r2
    //   5  popframe  slots=2  ; sp drops; the two slots keep their contents
    //   6  pushframe slots=2  ; and this frame reserves the same two addresses
    //   7  ldrimm    r0, 0
    //   8  mov       r1, r0   ; drop the last register references, so the stale
    //   9  mov       r2, r0   ; stack slots would be the only ones left
    //  10  leave     r0
    var insns = [_]u64{
        @bitCast(FrameOp{ .op = .pushframe, .slots = 2 }),
        @bitCast(Const{ .op = .ldrimm, .dst = 1, .k = 1 }),
        @bitCast(Store{ .op = .strslot, .src = 1, .slot = 0 }),
        @bitCast(Const{ .op = .ldrimm, .dst = 2, .k = 2 }),
        @bitCast(Store{ .op = .strslot, .src = 2, .slot = 1 }),
        @bitCast(FrameOp{ .op = .popframe, .slots = 2 }),
        @bitCast(FrameOp{ .op = .pushframe, .slots = 2 }),
        @bitCast(Const{ .op = .ldrimm, .dst = 0, .k = 0 }),
        @bitCast(Mov{ .op = .mov, .dst = 1, .src = 0 }),
        @bitCast(Mov{ .op = .mov, .dst = 2, .src = 0 }),
        @bitCast(Leave{ .op = .leave, .src = 0 }),
    };

    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const iseq = try handEncode(
        vm.rt,
        "reused_frame",
        &insns,
        &.{
            .{ .imm = Value.fromInt(0) },
            .{ .str = .{ .bytes = "left behind", .enc = .utf_8 } },
            .{ .str = .{ .bytes = "also left behind", .enc = .utf_8 } },
        },
        &.{},
        &.{},
        &.{},
    );

    try testing.expectEqual(Value.fromInt(0), try vm.eval(iseq));

    // The second `pushframe` reserved slots 0 and 1 and the program never wrote them, so
    // they read as the fill and not as the strings the first frame stored there. Slot `n`
    // is `stack[frame_header_len + n]`: `eval` pushed this frame's header at 0.
    try testing.expectEqual(Value.qundef, vm.ec.stack[frame_header_len + 0]);
    try testing.expectEqual(Value.qundef, vm.ec.stack[frame_header_len + 1]);

    // Which is what keeps the contract with the collector. `sp` here is what a frame
    // publishes before it allocates — `dup`, `call` — and `stack[0..sp]` spans its slots
    // whether or not anything has stored to them yet, so anything left in them is a root.
    // Without the clear those are two addresses the collector is told hold references, and
    // a collection between the teardown and the setup would already have reclaimed both:
    // not over-retention but a dangling root, traced from freed memory.
    const Scan = struct {
        visited: usize = 0,
        fn visit(self: *@This(), _: *Value) void {
            self.visited += 1;
        }
    };
    @memset(std.mem.sliceAsBytes(&vm.ec.regs), Value.undef_fill_byte);
    vm.ec.sp = frame_header_len + 2;
    var scan: Scan = .{};
    vm.forEachRoot(&scan, Scan.visit);
}

test "eval reports a method it cannot dispatch" {
    const mem = testing.allocator;

    // `main` is the receiver, since a bare call at the top level is a call on `self`.
    try expectRaise(mem, "no_such_method 1", "eNoMethodError", "undefined method 'no_such_method' for main");
    // A defined operator on operands it does not accept. Via a local because the
    // compiler cannot pass a literal `nil` or `true` as an argument yet.
    try expectRaise(mem,
        \\ x = true
        \\ 1 + x
    , "eTypeError", "TrueClass can't be coerced into Integer");
}

test "eval rejects a word that is not an instruction" {
    // Reachable only by hand: the encoder cannot emit an invalid opcode. It matters
    // because `Op` is non-exhaustive precisely so this is an error rather than a jump
    // through whatever sits past the end of the dispatch table.
    var words = [_]u64{op_count};

    const vm = try VM.init(testing.allocator);
    defer vm.deinit(testing.allocator);

    const iseq = try handEncode(vm.rt, "hand-built", &words, &.{}, &.{}, &.{}, &.{});

    try testing.expectError(error.InvalidOpcode, vm.eval(iseq));
}

/// The body every unwind test raises from and catches in, as words.
///
/// ```
///   0  pushframe slots=1
///   1  call      <callee>, argc=1  ; the protected instruction
///   2  ldrimm    r0, 99            ; the normal path, which never runs
///   3  jump      6
///   4  ldrexc    r0                ; the landing pad
///   5  call      :message, argc=1  ; r0 = the exception's message; `ret` is r0
///   6  popframe  slots=1
///   7  leave     r0
/// ```
///
/// `callee_ci` and `message_ci` index the call-info table the test hands `handEncode`.
///
/// One slot so `frameSlots` has something to get wrong: with zero, an unwind that
/// forgot to add it would land on the right `sp` by accident.
fn protectedBody(callee_ci: u16, message_ci: u16) [8]u64 {
    return .{
        @bitCast(FrameOp{ .op = .pushframe, .slots = 1 }),
        @bitCast(Call{ .op = .call, .ci = callee_ci }),
        @bitCast(Const{ .op = .ldrimm, .dst = 0, .k = 0 }),
        @bitCast(Jump{ .op = .jump, .target = 6 }),
        @bitCast(GetException{ .op = .ldrexc, .dst = 0 }),
        @bitCast(Call{ .op = .call, .ci = message_ci }),
        @bitCast(FrameOp{ .op = .popframe, .slots = 1 }),
        @bitCast(Leave{ .op = .leave, .src = 0 }),
    };
}

/// A pass-through frame: calls `callee_ci` on the same receiver and returns its
/// value, with no catch table of its own. Two of these stacked is what makes an
/// unwind cross frames instead of turning around inside one.
fn forwardingBody(callee_ci: u16) [4]u64 {
    return .{
        @bitCast(FrameOp{ .op = .pushframe, .slots = 0 }),
        @bitCast(Call{ .op = .call, .ci = callee_ci }),
        @bitCast(FrameOp{ .op = .popframe, .slots = 0 }),
        @bitCast(Leave{ .op = .leave, .src = 0 }),
    };
}

test "a raise lands on a handler in the frame that raised" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Hand-encoded because the compiler cannot emit a catch table until stage 3.
    const words = protectedBody(0, 1);
    // The `call` at pc 1, and nothing else. `end_pc` exclusive, so this is one
    // instruction wide.
    const rows = [_]CatchEntry{.{ .start_pc = 1, .end_pc = 2, .handler_pc = 4 }};

    const iseq = try handEncode(
        vm.rt,
        "caught_here",
        &words,
        &.{.{ .imm = Value.fromInt(99) }},
        &.{},
        &rows,
        &.{ .{ .name = "raise", .argc = 1 }, .{ .name = "message", .argc = 1 } },
    );

    // A bare `raise` is a RuntimeError with no message, and `Exception#message`
    // answers the class name for one of those. That the pad got the *object* and not
    // some leftover register is the point: reaching `message` at all needs it.
    const result = try vm.eval(iseq);
    try testing.expectEqualStrings("RuntimeError", result.cast(RString).slice());

    // Still in flight: `ldrexc` is a peek, which is what lets a bare `raise` inside
    // the handler re-raise. Putting it back is the compiler's job, on the handler's
    // way out, and this hand-built pad has no `strexc`.
    try testing.expectEqual(vm.rt.eRuntimeError, vm.rt.classOf(vm.rt.errinfo));
}

test "a raise crosses frames to the nearest enclosing handler" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const scope = vm.rt.heap.scope();
    defer scope.release();

    // Three frames: the top one protects its call, and neither of the two below it
    // has a table. `defineISeqMethod` rather than a child ISeq, so the methods are
    // reachable by name from hand-written words.
    //
    // `raise` is on Kernel and these go on Object, so all three are reachable from
    // the `nil` receiver `eval` puts in `arg(0)`.
    const inner_words = forwardingBody(0);
    const inner = scope.holdRef(try handEncode(
        vm.rt,
        "inner",
        &inner_words,
        &.{},
        &.{},
        &.{},
        &.{.{ .name = "raise", .argc = 1 }},
    ));
    try vm.rt.defineISeqMethod(vm.rt.top_cref, try vm.rt.intern("inner"), inner.get());

    const mid_words = forwardingBody(0);
    const mid = scope.holdRef(try handEncode(
        vm.rt,
        "mid",
        &mid_words,
        &.{},
        &.{},
        &.{},
        &.{.{ .name = "inner", .argc = 1 }},
    ));
    try vm.rt.defineISeqMethod(vm.rt.top_cref, try vm.rt.intern("mid"), mid.get());

    const top_words = protectedBody(0, 1);
    const rows = [_]CatchEntry{.{ .start_pc = 1, .end_pc = 2, .handler_pc = 4 }};
    const top = scope.holdRef(try handEncode(
        vm.rt,
        "top",
        &top_words,
        &.{.{ .imm = Value.fromInt(99) }},
        &.{},
        &rows,
        &.{ .{ .name = "mid", .argc = 1 }, .{ .name = "message", .argc = 1 } },
    ));

    const result = try vm.eval(top.get());
    try testing.expectEqualStrings("RuntimeError", result.cast(RString).slice());
    try testing.expectEqual(vm.rt.eRuntimeError, vm.rt.classOf(vm.rt.errinfo));
}

test "a handler resumes above the frame's slots, not on top of them" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // The landing site rebuilds `sp` from the frame's `pushframe`, and nothing in
    // the control flow notices if it rebuilds it one slot too low — the teardown and
    // the `leave` both put it back either way. What notices is the first push run in
    // the handler: it would land on slot 0 instead of above it.
    //
    //   0  pushframe slots=1
    //   1  ldrimm    r1, "spilled"
    //   2  strslot   [0], r1         ; the value the pad reads, in memory across the raise
    //   3  call      :raise, argc=1  ; protected {3,4}
    //   4  ldrimm    r0, 99
    //   5  jump      10
    //   6  ldrexc    r0              ; the pad
    //   7  push2     r0, r0          ; a push run, which must sit *above* slot 0
    //   8  pop2      r0, r0
    //   9  ldrslot   r0, [0]
    //  10  popframe  slots=1
    //  11  leave     r0
    const words = [_]u64{
        @bitCast(FrameOp{ .op = .pushframe, .slots = 1 }),
        @bitCast(Const{ .op = .ldrimm, .dst = 1, .k = 1 }),
        @bitCast(Store{ .op = .strslot, .src = 1, .slot = 0 }),
        @bitCast(Call{ .op = .call, .ci = 0 }),
        @bitCast(Const{ .op = .ldrimm, .dst = 0, .k = 0 }),
        @bitCast(Jump{ .op = .jump, .target = 10 }),
        @bitCast(GetException{ .op = .ldrexc, .dst = 0 }),
        @bitCast(Pair{ .op = .push2, .a = 0, .b = 0 }),
        @bitCast(Pair{ .op = .pop2, .a = 0, .b = 0 }),
        @bitCast(Load{ .op = .ldrslot, .dst = 0, .slot = 0 }),
        @bitCast(FrameOp{ .op = .popframe, .slots = 1 }),
        @bitCast(Leave{ .op = .leave, .src = 0 }),
    };
    const rows = [_]CatchEntry{.{ .start_pc = 3, .end_pc = 4, .handler_pc = 6 }};

    const iseq = try handEncode(
        vm.rt,
        "pad_sp",
        &words,
        &.{ .{ .imm = Value.fromInt(99) }, .{ .str = .{ .bytes = "spilled", .enc = .utf_8 } } },
        &.{},
        &rows,
        &.{.{ .name = "raise", .argc = 1 }},
    );

    // The string, not the exception the push would have written over it. This is the
    // memory half of the design working end to end: a value stored before the raise,
    // read after it, in a frame whose registers the unwind left as garbage.
    const result = try vm.eval(iseq);
    try testing.expectEqualStrings("spilled", result.cast(RString).slice());
}

test "a raise the table does not cover leaves eval" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // A table that exists but covers the wrong range. The empty-table case is the
    // one every other program in the suite already runs; this is the one that
    // separates a real range check from "a row is present, so use it".
    const words = protectedBody(0, 1);
    const rows = [_]CatchEntry{.{ .start_pc = 3, .end_pc = 5, .handler_pc = 4 }};

    const iseq = try handEncode(
        vm.rt,
        "uncovered",
        &words,
        &.{.{ .imm = Value.fromInt(99) }},
        &.{},
        &rows,
        &.{ .{ .name = "raise", .argc = 1 }, .{ .name = "message", .argc = 1 } },
    );

    try testing.expectError(error.RubyException, vm.eval(iseq));
    // Still in flight on the way out, which is what lets the caller report it.
    try testing.expectEqual(vm.rt.eRuntimeError, vm.rt.classOf(vm.rt.errinfo));
}

test "a captured backtrace records a resolvable node id per frame" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // `a` raises, `b` calls it, top level calls `b`: three Ruby frames whose trace
    // is captured before the unwind reaches the top.
    try testing.expectError(error.RubyException, vm.evalString(mem,
        \\def a; raise "boom"; end
        \\def b; a; end
        \\b
    ));

    const bt = vm.rt.errinfo.cast(RException).backtrace;
    try testing.expect(bt.isHeapObject());
    const slots = bt.cast(ArrayBuffer).slice();

    // (iseq, pc, node_id) triples, innermost first, one per Ruby frame.
    try testing.expectEqual(@as(usize, 0), slots.len % 3);
    try testing.expect(slots.len >= 3 * 3);

    // The snapshot's node id must be exactly what the iseq resolves for that pc now:
    // it is derived from iseq+pc, not independent state that could drift.
    var i: usize = 0;
    while (i < slots.len) : (i += 3) {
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
fn flipToSuper(rt: *Runtime, iseq: *RISeq, name: SymbolId) usize {
    var flipped: usize = 0;
    for (iseq.callInfoSlice()) |*slot| {
        var info = CallInfo.fromValue(slot.*);
        if (info.name != name) continue;
        info.flags.is_super = true;
        slot.* = info.toValue();
        flipped += 1;
    }
    for (iseq.childSlice()) |child| flipped += flipToSuper(rt, child.cast(RISeq), name);
    return flipped;
}

test "a super call site resumes above the running entry's owner" {
    const mem = testing.allocator;
    const cfg = try function_mod.compileScope(mem,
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
    );
    defer cfg.deinit();

    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const scope = vm.rt.heap.scope();
    defer scope.release();
    const iseq = scope.hold(RISeq, try encode(mem, vm.rt, cfg));

    // Without the flip this raises NoMethodError for `placeholder`, so a flip that
    // silently found nothing cannot pass.
    try testing.expectEqual(1, flipToSuper(vm.rt, iseq.ptr(), try vm.rt.intern("placeholder")));
    try testing.expectEqual(Value.fromInt(10), try vm.eval(iseq.get()));
}

test "one module's super site resumes differently for two includers" {
    const mem = testing.allocator;
    const cfg = try function_mod.compileScope(mem,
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
    );
    defer cfg.deinit();

    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const scope = vm.rt.heap.scope();
    defer scope.release();
    const iseq = scope.hold(RISeq, try encode(mem, vm.rt, cfg));
    try testing.expectEqual(1, flipToSuper(vm.rt, iseq.ptr(), try vm.rt.intern("placeholder")));

    // One entry cell in `M`'s table, reached from two chains, resuming at `A` for one
    // receiver and `B` for the other. 1 + 2*10. Anything that derived the resume point
    // from the entry alone would answer the same class twice.
    try testing.expectEqual(Value.fromInt(21), try vm.eval(iseq.get()));
}

test "a super call site forwards the arguments at its own site" {
    const mem = testing.allocator;
    const cfg = try function_mod.compileScope(mem,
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
    );
    defer cfg.deinit();

    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const scope = vm.rt.heap.scope();
    defer scope.release();
    const iseq = scope.hold(RISeq, try encode(mem, vm.rt, cfg));
    try testing.expectEqual(1, flipToSuper(vm.rt, iseq.ptr(), try vm.rt.intern("placeholder")));

    // The arity check runs against `A#foo`'s def, so a `super` whose argc did not
    // survive the flag would raise ArgumentError rather than return 21.
    try testing.expectEqual(Value.fromInt(21), try vm.eval(iseq.get()));
}

test "a super call site reaches a private method above it" {
    const mem = testing.allocator;
    const cfg = try function_mod.compileScope(mem,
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
    );
    defer cfg.deinit();

    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const scope = vm.rt.heap.scope();
    defer scope.release();
    const iseq = scope.hold(RISeq, try encode(mem, vm.rt, cfg));
    try testing.expectEqual(1, flipToSuper(vm.rt, iseq.ptr(), try vm.rt.intern("placeholder")));

    // `private` plus `super` is the ordinary way to wrap an inherited private method,
    // so the visibility check must not apply here. It is skipped because a `super`
    // site is a self call, not because the arm tests the flag a second time.
    try testing.expectEqual(Value.fromInt(7), try vm.eval(iseq.get()));
}

test "a super call site with no method above it raises NoMethodError" {
    const mem = testing.allocator;
    const cfg = try function_mod.compileScope(mem,
        \\ class A
        \\   def foo
        \\     placeholder
        \\   end
        \\ end
        \\ A.new.foo
    );
    defer cfg.deinit();

    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const scope = vm.rt.heap.scope();
    defer scope.release();
    const iseq = scope.hold(RISeq, try encode(mem, vm.rt, cfg));
    try testing.expectEqual(1, flipToSuper(vm.rt, iseq.ptr(), try vm.rt.intern("placeholder")));

    // Named for `foo`, the running entry's name — not `placeholder`, the site's.
    try runtime_mod.expectRaised(
        vm.rt,
        &vm.rt.eNoMethodError,
        "super: no superclass method 'foo' for an instance of A",
        vm.eval(iseq.get()),
    );
}

test "a super call site in a class body raises NoMethodError" {
    const mem = testing.allocator;
    const cfg = try function_mod.compileScope(mem,
        \\ class A
        \\   placeholder
        \\ end
    );
    defer cfg.deinit();

    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const scope = vm.rt.heap.scope();
    defer scope.release();
    const iseq = scope.hold(RISeq, try encode(mem, vm.rt, cfg));
    try testing.expectEqual(1, flipToSuper(vm.rt, iseq.ptr(), try vm.rt.intern("placeholder")));

    // A class body's frame entry carries `RMethod.no_name`, which is what makes this
    // detectable without the compiler checking anything.
    try runtime_mod.expectRaised(
        vm.rt,
        &vm.rt.eNoMethodError,
        "super called outside of method",
        vm.eval(iseq.get()),
    );
}

/// Compile and run `src`, expecting `class` with `message`. Kept separate from
/// `evalSource` because the VM has to outlive the raise for `errinfo` to be readable.
fn expectSourceRaises(
    mem: std.mem.Allocator,
    src: []const u8,
    comptime field: []const u8,
    message: []const u8,
) !void {
    const cfg = try function_mod.compileScope(mem, src);
    defer cfg.deinit();

    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const class = &@field(vm.rt, field);
    try runtime_mod.expectRaised(vm.rt, class, message, vm.eval(try encode(mem, vm.rt, cfg)));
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

test "a return from a block may cross a rescue but not an ensure" {
    const mem = testing.allocator;

    // Crossing a `rescue` is safe: it has nothing to run on the way out.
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

    // An `ensure` body has to run, and running it needs machinery we do not have, so
    // this refuses rather than skipping it. The catch table's `kind` is what separates
    // this case from the one above.
    const vm = try VM.init(mem);
    defer vm.deinit(mem);
    try testing.expectError(error.RubyException, vm.evalString(mem,
        \\ def g
        \\   begin
        \\     [1].each { |x| return 7 }
        \\   ensure
        \\     0
        \\   end
        \\ end
        \\ g
    ));
    try testing.expectEqual(vm.rt.eNotImplementedError, vm.rt.classOf(vm.rt.errinfo));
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

    try expectSourceRaises(mem,
        \\ class A
        \\   def foo
        \\     super
        \\   end
        \\ end
        \\ A.new.foo
    , "eNoMethodError", "super: no superclass method 'foo' for an instance of A");

    // A class body's frame entry carries `RMethod.no_name`, so the compiler needs no
    // check of its own here.
    try expectSourceRaises(mem,
        \\ class A
        \\   super
        \\ end
    , "eNoMethodError", "super called outside of method");
}

test "super rejects the two forms the IR cannot express" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Bare `super` forwards by re-reading parameter locals, and there is no caller-side
    // splat in the IR to pass a rest Array back apart. `super(a, b)` still compiles.
    try testing.expectError(error.NotImplementedError, vm.evalString(mem,
        \\ class A
        \\   def foo(a, *rest)
        \\     a
        \\   end
        \\ end
        \\ class B < A
        \\   def foo(a, *rest)
        \\     super
        \\   end
        \\ end
        \\ B.new.foo(1, 2)
    ));

    // A block frame's method slot holds an `RBlock`, which carries no entry to resume
    // from.
    try testing.expectError(error.NotImplementedError, vm.evalString(mem,
        \\ class A
        \\   def foo
        \\     9
        \\   end
        \\ end
        \\ class B < A
        \\   def foo
        \\     [1].each { super }
        \\     0
        \\   end
        \\ end
        \\ B.new.foo
    ));
}

test "eval balances the value stack across a frame" {
    const mem = testing.allocator;

    // A body with push runs in it, so the stack is genuinely used and not merely never
    // touched.
    const cfg = try function_mod.compileScope(mem,
        \\ a = 1
        \\ b = 2
        \\ a + b + a
    );
    defer cfg.deinit();

    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const iseq = try encode(mem, vm.rt, cfg);

    try testing.expectEqual(Value.fromInt(4), try vm.eval(iseq));
    // Every push had its pop and the frame gave its slots back, so the next frame starts
    // where this one did. A leak here is unbounded: it is per call, not per program.
    try testing.expectEqual(0, vm.ec.sp);
    try testing.expectEqual(null, vm.ec.fp);
}

test "a register-only survivor crosses a relocating collection at every allocation" {
    if (@import("build_options").gc_backend != .zig) return error.SkipZigTest;

    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Both hostility levers, switched on after `VM.init` so bootstrap runs at the
    // ordinary cost and only the loop below is under them. Every `newstr` in the
    // loop now services a full collection that relocates every survivor.
    vm.rt.gc.gc_stress = true;
    vm.rt.gc.gc_compact = true;

    // Small on purpose: the trigger fires on *every* allocation, so the iteration
    // count buys nothing past the first few collections. What it has to cross is the
    // loop's two calls, where the survivor is a stack root rather than a register one.
    var fixture = fixtures.AllocLoop.init(64, "unreachable filler object");

    // Held so the test can still name the ISeq after `eval` has dropped its frame. The
    // handle is a root in its own right, so this does not weaken what the walks below
    // have to find.
    const scope = vm.rt.heap.scope();
    defer scope.release();
    const iseq = scope.holdRef(try fixture.build(vm.rt));
    const relocations_before = vm.rt.gc.relocations;

    const result = try vm.eval(iseq.get());

    // The ISeq is a cell like any other now, so it relocated too — which is the whole
    // reason `eval` re-derives `words`, `consts`, `lits` and `syms` from `frame.iseq`
    // after every allocating prong. Asserting the heap really moved keeps that from
    // being proved vacuously: with a non-relocating heap the reload could be missing
    // entirely and every claim below would still hold. A counter, not the ISeq's
    // address: across this many cycles a cell can be handed back an address it already
    // had, and under compaction every survivor moves, so a nonzero count covers it.
    try testing.expect(vm.rt.gc.relocations > relocations_before);

    // The survivor is named by nothing but `VM.forEachRoot`'s two walks — r4 between
    // the calls, and the value stack across them. Under compaction that is a stronger
    // claim than it was: the walks do not merely have to *find* the string, they have
    // to hand over the register and stack slots as addresses so the fix-up pass can
    // repoint them. A walk that copied the values out would leave `eval` returning a
    // freed, poisoned cell here.
    try testing.expectEqualStrings(
        fixtures.AllocLoop.survivor,
        result.cast(RString).slice(),
    );
}

/// Compile, run, and hand back the VM still standing so the caller can look at a heap
/// result. `evalSource` cannot serve here — it tears its VM down in a `defer` before
/// returning, which is fine for the fixnum it was written for and hands back a freed
/// cell for anything else.
fn evalInVM(vm: *VM, mem: std.mem.Allocator, src: []const u8) !Value {
    const cfg = try function_mod.compileScope(mem, src);
    defer cfg.deinit();

    return vm.eval(try encode(mem, vm.rt, cfg));
}

/// Run `src` and expect it to raise `class_field`'s class with `message`. Its own VM,
/// held open past the eval: `evalSource` frees the heap the exception lives in before a
/// test could read it.
fn expectRaise(
    mem: std.mem.Allocator,
    src: []const u8,
    comptime class_field: []const u8,
    message: []const u8,
) !void {
    const vm = try VM.init(mem);
    defer vm.deinit(mem);
    try testing.expectError(error.RubyException, evalInVM(vm, mem, src));
    const exc = vm.rt.errinfo;
    try testing.expectEqual(@field(vm.rt.*, class_field), vm.rt.classOf(exc));
    try testing.expectEqualStrings(message, exc.cast(RException).message.cast(RString).slice());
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

    // Still private through `B`, and still callable — via a wrapper, since there is
    // no `send`.
    try expectRaise(
        mem,
        "class A\n def foo\n 1\n end\nend\nclass B < A\n private :foo\nend\nB.new.foo",
        "eNoMethodError",
        "private method 'foo' called for an instance of B",
    );
    try testing.expectEqual(Value.fromInt(1), try evalSource(mem,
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
    try testing.expectEqual(Value.fromInt(7), try evalSource(mem,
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

    // Both wrong at once; CRuby answers NoMethodError.
    try expectRaise(
        mem,
        "class A\n def foo(a)\n a\n end\n private :foo\nend\nA.new.foo(1, 2)",
        "eNoMethodError",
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
        const vm = try VM.init(mem);
        defer vm.deinit(mem);
        const result = try evalInVM(vm, mem, c.src);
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
        const vm = try VM.init(mem);
        defer vm.deinit(mem);
        const result = try evalInVM(vm, mem, c.src);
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
        const vm = try VM.init(mem);
        defer vm.deinit(mem);
        const result = try evalInVM(vm, mem, c.src);
        try testing.expectEqual(Value.fromInt(c.want), result);
    }
    // Fewer arguments than lead + post is an ArgumentError.
    const vm = try VM.init(mem);
    defer vm.deinit(mem);
    try testing.expectError(error.RubyException, evalInVM(vm, mem, "def f(a, *b, c); c; end; f(1)"));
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
        const vm = try VM.init(mem);
        defer vm.deinit(mem);
        const result = try evalInVM(vm, mem, c.src);
        try testing.expectEqual(Value.fromInt(c.want), result);
    }
}

test "a *rest method still rejects too few arguments" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);
    // `def f(a, b, *r)` needs at least two arguments.
    try testing.expectError(error.RubyException, evalInVM(vm, mem, "def f(a, b, *r); r; end; f(1)"));
    try testing.expectEqual(vm.rt.eArgumentError, vm.rt.classOf(vm.rt.errinfo));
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
    // An unknown keyword the callee never declared.
    try expectRaise(mem,
        \\ def foo(a:, b:)
        \\   a + b
        \\ end
        \\ foo(a: 1, c: 2)
    , "eArgumentError", "unexpected keyword arguments for foo");
    // A required keyword left out entirely.
    try expectRaise(mem,
        \\ def foo(a:, b:)
        \\   a + b
        \\ end
        \\ foo(a: 1)
    , "eArgumentError", "unexpected keyword arguments for foo");
}

test "an initialize full of ivar writes leaves them on the instance" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Five names, which the capacity estimate reads off `initialize` — so this stays
    // embedded, and the growth path is exercised by the spill test below instead.
    const result = try evalInVM(vm, mem,
        \\ class Foo
        \\   def initialize a, b
        \\     @a = a
        \\     @b = b
        \\     @c = a + b
        \\     @d = 4
        \\     @e = 5
        \\   end
        \\ end
        \\ Foo.new 1, 2
    );

    // Read back through the runtime, because no HIR instruction reads an ivar yet.
    const names = [_][]const u8{ "@a", "@b", "@c", "@d", "@e" };
    const want = [_]i64{ 1, 2, 3, 4, 5 };
    for (names, want) |n, w| {
        try testing.expectEqual(Value.fromInt(w), vm.rt.ivarGet(result, try vm.rt.intern(n)));
    }

    // A name nobody assigned reads nil rather than whatever the growth left in the
    // slack slots of the last cell.
    try testing.expectEqual(Value.qnil, vm.rt.ivarGet(result, try vm.rt.intern("@f")));
}

test "the capacity estimate counts distinct ivars, not stores" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Six stores to one name. Sizing by instruction count would allocate six slots
    // for the one value that ends up there.
    const result = try evalInVM(vm, mem,
        \\ class Foo
        \\   def initialize x
        \\     @x = x
        \\     @x = x
        \\     @x = x
        \\     @x = x
        \\     @x = x
        \\     @x = x
        \\   end
        \\ end
        \\ Foo.new 7
    );

    try testing.expectEqual(@as(u8, 1), result.cast(object.RObject).capacity());
    try testing.expectEqual(FieldLayout.embedded, result.cast(object.RObject).shape().layout);
    try testing.expectEqual(Value.fromInt(7), vm.rt.ivarGet(result, try vm.rt.intern("@x")));
}

test "an estimated object is wide enough that its ivars never spill" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const result = try evalInVM(vm, mem,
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

    try testing.expectEqual(@as(u8, 5), result.cast(object.RObject).capacity());
    try testing.expectEqual(FieldLayout.embedded, result.cast(object.RObject).shape().layout);
}

test "the estimate walks the ancestors, not just the receiver's class" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // `Foo` defines no `initialize`, so reading only `Foo` would size this at the
    // minimum and spill on the very first store the inherited one makes.
    const result = try evalInVM(vm, mem,
        \\ class Base
        \\   def initialize
        \\     @a = 1
        \\     @b = 2
        \\     @c = 3
        \\   end
        \\ end
        \\ class Foo < Base
        \\ end
        \\ Foo.new
    );

    try testing.expectEqual(@as(u8, 3), result.cast(object.RObject).capacity());
    try testing.expectEqual(FieldLayout.embedded, result.cast(object.RObject).shape().layout);
    const names = [_][]const u8{ "@a", "@b", "@c" };
    const want = [_]i64{ 1, 2, 3 };
    for (names, want) |n, w| {
        try testing.expectEqual(Value.fromInt(w), vm.rt.ivarGet(result, try vm.rt.intern(n)));
    }
}

test "an included module's initialize counts toward the estimate" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // `include` grows the ancestor chain after `Foo` exists, so the estimate has to be
    // recomputed there and not only at `def`. Reading through the iclass is what finds
    // the module's table.
    const result = try evalInVM(vm, mem,
        \\ module M
        \\   def initialize
        \\     @a = 1
        \\     @b = 2
        \\     @c = 3
        \\   end
        \\ end
        \\ class Foo
        \\   include M
        \\ end
        \\ Foo.new
    );

    try testing.expectEqual(@as(u8, 3), result.cast(object.RObject).capacity());
    try testing.expectEqual(FieldLayout.embedded, result.cast(object.RObject).shape().layout);
    const names = [_][]const u8{ "@a", "@b", "@c" };
    const want = [_]i64{ 1, 2, 3 };
    for (names, want) |n, w| {
        try testing.expectEqual(Value.fromInt(w), vm.rt.ivarGet(result, try vm.rt.intern(n)));
    }
}

test "a subclass created before its parent's initialize keeps a stale estimate" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // The one case a cached estimate cannot catch: `Foo` is sized when it is created,
    // and nothing revisits it when `Base` is reopened — there is no subclass list to
    // walk down. Pinned because the cost has to stay a spill and not a wrong value.
    const result = try evalInVM(vm, mem,
        \\ class Base
        \\ end
        \\ class Foo < Base
        \\ end
        \\ class Base
        \\   def initialize
        \\     @a = 1
        \\     @b = 2
        \\   end
        \\ end
        \\ Foo.new
    );

    try testing.expectEqual(FieldLayout.spilled, result.cast(object.RObject).shape().layout);
    try testing.expectEqual(Value.fromInt(1), vm.rt.ivarGet(result, try vm.rt.intern("@a")));
    try testing.expectEqual(Value.fromInt(2), vm.rt.ivarGet(result, try vm.rt.intern("@b")));
}

test "an ivar the estimate did not see still spills, with the earlier ones intact" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // `initialize` names one ivar, so the object is one slot wide. The second write
    // happens in another method, which the estimate cannot see — this is the growth
    // path, run inside the interpreter with a live frame.
    const result = try evalInVM(vm, mem,
        \\ class Foo
        \\   def initialize
        \\     @a = 1
        \\   end
        \\   def more
        \\     @b = 2
        \\   end
        \\ end
        \\ f = Foo.new
        \\ f.more
        \\ f
    );

    try testing.expectEqual(FieldLayout.spilled, result.cast(object.RObject).shape().layout);
    try testing.expectEqual(Value.fromInt(1), vm.rt.ivarGet(result, try vm.rt.intern("@a")));
    try testing.expectEqual(Value.fromInt(2), vm.rt.ivarGet(result, try vm.rt.intern("@b")));
}

test "a getiv reads back what a setiv wrote, embedded and spilled alike" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // `Foo` is estimated at two slots, so `@c` spills — and the reader has to find all
    // three through whichever layout the object ended up in.
    const result = try evalInVM(vm, mem,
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
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Two receivers with nothing in common: an object that has field storage but not
    // this name, and top-level `self`, which is nil and has no storage at all. The
    // read cannot raise for either — the shape-tree miss is what answers.
    try testing.expectEqual(Value.qnil, try evalInVM(vm, mem,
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

    try testing.expectEqual(Value.qnil, try evalInVM(vm, mem, "@never_set"));
}

test "a setiv on a receiver without field storage raises out of the interpreter" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // A fixnum is a bit pattern with nowhere to put an ivar, so the interpreter has to
    // surface that rather than storing into the void. It arrives as `FrozenError`,
    // because an immediate is frozen and that is the answer CRuby gives here too.
    // Reached through a method on `Integer` because top-level `self` is `main`, which
    // does have storage.
    try testing.expectError(error.RubyException, evalInVM(vm, mem,
        \\class Integer
        \\  def stash; @a = 1; end
        \\end
        \\5.stash
    ));
    try testing.expectEqual(vm.rt.eFrozenError, vm.rt.classOf(vm.rt.errinfo));
}

test "a frozen class raises FrozenError from def, where a rescue can catch it" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // The raise has to reach the rescue table. A bare `try` out of the opcode would
    // leave the VM entirely, and no `rescue` in the program could ever see it.
    const caught = try evalInVM(vm, mem,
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
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const caught = try evalInVM(vm, mem,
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
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // CRuby's `Init_top_self`: an `Object` instance, not a distinguished kind of value,
    // so everything `Object` answers it answers too.
    //
    // The eval can move `main`. `rt.top_self` is a root and gets fixed up, so it has to
    // be read *after* rather than copied into the argument before.
    const got = try evalInVM(vm, mem, "self");
    try testing.expectEqual(vm.rt.top_self, got);
    try testing.expectEqual(vm.rt.cObject, vm.rt.realClassOf(vm.rt.top_self));
    try testing.expectEqual(object.Layout.object, vm.rt.top_self.header().bits.layout);

    // The singleton is the whole of what makes it special, and it is only there to
    // supply these two names.
    try testing.expectEqualStrings("main", (try evalInVM(vm, mem, "self.to_s")).cast(RString).slice());
    try testing.expectEqualStrings("main", (try evalInVM(vm, mem, "self.inspect")).cast(RString).slice());
}

test "main carries a singleton class, but reports Object as its class" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // `classOf` is where method lookup starts, so it must see the singleton holding
    // `to_s`; `Object#class` must not. The two answers differing is the point.
    const meta = vm.rt.classOf(vm.rt.top_self);
    try testing.expect(meta != vm.rt.cObject);
    try testing.expectEqual(vm.rt.top_self, meta.cast(RClass).attached);

    // Read after the eval, for the same reason as above — `cObject` moves too.
    const reported = try evalInVM(vm, mem, "self.class");
    try testing.expectEqual(vm.rt.cObject, reported);
    try testing.expectEqual(Value.qtrue, try evalInVM(vm, mem, "self.is_a?(Object)"));
}

test "a top-level ivar lands on main rather than nowhere" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // With `self` nil there was nothing to store into and `@x` read back nil forever.
    // `main` has field storage like any other object, so the top level does too.
    try testing.expectEqual(Value.fromInt(7), try evalInVM(vm, mem,
        \\@x = 7
        \\@x
    ));
}

test "Object.new makes an instance of the class it was sent to" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const result = try evalInVM(vm, mem, "Object.new");

    try testing.expectEqual(vm.rt.cObject, vm.rt.classOf(result));
    try testing.expectEqual(object.Layout.object, result.header().bits.layout);
}

test "the arity check for new lands on initialize, not on new" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // `Class#new` is arity -1 and takes anything; `BasicObject#initialize` is arity 0
    // and takes nothing. Ruby's split, and the reason `new` needs no varargs machinery
    // of its own: the forwarding is unconditional and the initializer does the
    // rejecting, which is exactly what a user-defined `initialize` will do later.
    try testing.expectError(error.RubyException, evalInVM(vm, mem, "Object.new(1)"));
    try testing.expectEqual(vm.rt.eArgumentError, vm.rt.classOf(vm.rt.errinfo));
}

test "new stamps the receiver's class, not the class the allocator was registered on" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Built in Zig because the compiler has no class-definition syntax yet.
    // `defineClass` binds the constant too, which is what makes `Foo` nameable from the
    // source below. `Foo` gets no allocator of its own, so this runs on `BasicObject`'s
    // — and if that allocator named a class rather than using the one it was handed,
    // every instance in the system would be an `Object`.
    const foo_id = try vm.rt.intern("Foo");
    _ = try vm.rt.defineClass("Foo", vm.rt.cObject);

    const result = try evalInVM(vm, mem, "Foo.new");

    // Re-read rather than comparing against what `defineClass` returned: the class is
    // rooted through the constant table, not through this frame, so a compacting
    // collection during the eval moves it and leaves a by-value copy pointing at the
    // vacated cell.
    const foo = vm.rt.constGet(foo_id).?;
    try testing.expectEqual(foo, vm.rt.classOf(result));
    try testing.expectEqual(object.Layout.object, result.header().bits.layout);
}

test "layout follows the inherited allocator while the class follows the receiver" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // The `String` subclass case the object model is built around: `MyString` inherits
    // `String`'s allocator, so the cell is a `.string` the collector sizes and scans as
    // one, while its class is `MyString`. A `new` that picked the layout itself instead
    // of asking the class would produce a cell whose class says `String` and whose
    // bytes are an `RObject` — corrupt on the first `slice()`.
    const my_string_id = try vm.rt.intern("MyString");
    _ = try vm.rt.defineClass("MyString", vm.rt.cString);

    const result = try evalInVM(vm, mem, "MyString.new");

    // Re-read for the same reason as the test above: rooted by the constant table, so
    // the local copy is stale the moment a collection relocates it.
    const my_string = vm.rt.constGet(my_string_id).?;
    try testing.expectEqual(my_string, vm.rt.classOf(result));
    try testing.expectEqual(object.Layout.string, result.header().bits.layout);
    try testing.expectEqualStrings("", result.cast(RString).slice());
}

test "a class with no allocator refuses rather than inheriting one" {
    const mem = testing.allocator;

    // Undefining has to beat inheriting: everything descends from `BasicObject`, which
    // *does* have an allocator, so a class that merely left the slot empty would hand
    // `Integer.new` a plain object. `Class` is here too — anonymous classes do not
    // exist, and minting a non-class cell that claims `Class` as its class is the one
    // outcome that would make `isClass` disagree with a value's own header.
    for ([_][]const u8{ "Integer", "NilClass", "Class", "Module" }) |name| {
        var buf: [64]u8 = undefined;
        const src = try std.fmt.bufPrint(&buf, "{s}.new", .{name});
        var msg: [64]u8 = undefined;
        try expectRaise(mem, src, "eTypeError", try std.fmt.bufPrint(&msg, "allocator undefined for {s}", .{name}));
    }
}

test "an instance survives a collection that moves it and its class" {
    // The two hostility levers are the Zig collector's; MMTk has no equivalent knobs.
    if (@import("build_options").gc_backend != .zig) return error.SkipZigTest;

    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    vm.rt.gc.gc_compact = true;
    vm.rt.gc.gc_stress = true;

    // Two allocations inside one `new` — the cell in `RObject.init` and whatever
    // `initialize` does — with a collection possible at each. The object is reachable
    // only from `classNew`'s frame in between, which is what its `holdRef` is for, and
    // the class is reachable only from that frame's argument, which is what
    // `RObject.init`'s is for. Drop either hold and the class read below is a dangling
    // pointer rather than a wrong answer.
    const result = try evalInVM(vm, mem, "Object.new");

    try testing.expectEqual(vm.rt.cObject, vm.rt.classOf(result));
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

    // One VM for the whole test, not one per iteration: `VM.init` compiles the entire
    // Ruby builtin library, and this loop runs ~150 iterations. Reusing it is safe here
    // — the fixtures use distinct method/class names, redefinition is idempotent, and
    // top-level locals are frame-scoped, so nothing leaks across iterations.
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    for (cases) |f| {
        var regs: usize = 1;
        while (regs <= lir.num_regs) : (regs += 1) {
            const cfg = try function_mod.compileScope(mem, f.src);
            defer cfg.deinit();
            const got = try vm.eval(try encodeWithRegs(mem, vm.rt, cfg, regs));
            testing.expectEqual(f.want, got) catch |err| {
                std.debug.print("with {d} register(s):\n{s}\n", .{ regs, f.src });
                return err;
            };
        }
    }
}

test "we can use interpolated strings" {
    const mem = testing.allocator;

    const vm = try VM.init(mem);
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
    const vm = try VM.init(mem);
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
    try expectStringEval(mem, "\"x\".frozen?.to_s", "false");
    try expectStringEval(mem, "# frozen_string_literal: false\n\"x\".frozen?.to_s", "false");

    // Deduped by bytes within one sequence, so two frozen occurrences are one object.
    // Across sequences they are not — the pool is per-ISeq, where CRuby's fstring table
    // is global — which is the one place this diverges from Ruby.
    try expectStringEval(mem, "# frozen_string_literal: true\n\"x\".equal?(\"x\").to_s", "true");
    try expectStringEval(mem, "\"x\".equal?(\"x\").to_s", "false");

    // Adjacent literals follow the comment because they are joined into one literal;
    // an interpolation never does, because it always allocates.
    try expectStringEval(mem, "# frozen_string_literal: true\nx = \"a\" \"b\"\nx.frozen?.to_s", "true");
    try expectStringEval(mem, "x = \"a\" \"b\"\nx.frozen?.to_s", "false");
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

    const vm = try VM.init(mem);
    defer vm.deinit(mem);
    try testing.expectError(error.RubyException, evalInVM(vm, mem, "x = \"(\"\n/#{x}/"));
    try testing.expectEqual(vm.rt.eRegexpError, vm.rt.errinfo.header().class);
}

test "interpolating a String does not consult to_s, whatever the program redefined" {
    const mem = testing.allocator;

    // The whole point: `String#to_s` is redefined and never runs, because CRuby's
    // `objtostring` opens with `TYPE(recv) == T_STRING` and returns the receiver without
    // a method lookup.
    const redefined = "class String\n  def to_s\n    \"hahaha\"\n  end\nend\n";
    try expectStringEval(mem, redefined ++ "x = \"foo\"\n\"hello #{x} world\"", "hello foo world");

    // The type test is on the object's layout, so a singleton `to_s` is skipped too —
    // there is no method lookup for it to be found by.
    try expectStringEval(mem,
        \\s = "plain"
        \\def s.to_s
        \\  "singleton"
        \\end
        \\"a#{s}b"
    , "aplainb");

    // The guard must not over-apply. Every other type dispatches as before: CRuby's
    // remaining `objtostring` arms are guarded by "is `to_s` still the built-in", so
    // they never disagree with a plain dispatch.
    try expectStringEval(mem, "class Symbol\n  def to_s\n    \"SYM\"\n  end\nend\n\"a#{:q}b\"", "aSYMb");
    try expectStringEval(mem, "class NilClass\n  def to_s\n    \"NIL\"\n  end\nend\n\"a#{nil}b\"", "aNILb");

    // A String still comes back as a fresh mutable copy — the phi hands `val` itself to
    // the tail, so the `dup` after the fold is what keeps `"#{s}"` from being `s`.
    try expectStringEval(mem, redefined ++ "s = \"q\"\n\"#{s}\".equal?(s).to_s", "false");
    try expectStringEval(mem, "# frozen_string_literal: true\n" ++ redefined ++ "s = \"q\"\n\"#{s}\".frozen?.to_s", "false");
}

test "a frozen literal is the object in the ISeq's pool, and a mutable one is not" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Held: the assertions below name the sequence after it has run, and `constSlice`
    // is a borrowed slice into its cell.
    const scope = vm.rt.heap.scope();
    defer scope.release();

    const cfg = try function_mod.compileScope(mem,
        \\# frozen_string_literal: true
        \\"pooled"
    );
    defer cfg.deinit();
    const iseq = scope.holdRef(try encode(mem, vm.rt, cfg));
    const result = try vm.eval(iseq.get());

    // `ldrimm` reads the pool, so the value the program returns *is* the pool entry —
    // which is what makes freezing it at publish load-bearing rather than cosmetic.
    const pooled = iseq.get().cast(RISeq).constSlice()[0];
    try testing.expectEqual(pooled.raw(), result.raw());
    try testing.expect(result.isFrozen());
    try testing.expectEqualStrings("pooled", result.cast(RString).slice());
    try testing.expectEqual(vm.rt.cString, vm.rt.classOf(result));
}

test "we can expand arrays" {
    const mem = testing.allocator;

    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem, "a = [1, 2, 3]; b, c, d = a; b + c + d");
    try testing.expectEqual(Value.fromInt(6), result);
}

test "FrozenCore is frozen and cannot be allocated" {
    const mem = testing.allocator;

    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    try testing.expect(vm.rt.frozen_core.isFrozen());
    try testing.expectEqual(vm.rt.cFrozenCore, vm.rt.classOf(vm.rt.frozen_core));

    try testing.expectError(error.RubyException, vm.evalString(mem, "RubyVM::FrozenCore.new"));
    try testing.expectError(error.RubyException, vm.evalString(mem, "RubyVM::FrozenCore.allocate"));
}

test "constant target node" {
    const mem = testing.allocator;

    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem, "A, B = 1, 2; A + B");
    try testing.expectEqual(Value.fromInt(3), result);
}

test "array target" {
    const mem = testing.allocator;

    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem, "foo = []; foo[0] ||= 123; foo[0]");
    try testing.expectEqual(Value.fromInt(123), result);
}

test "array with splat" {
    const mem = testing.allocator;

    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem, "foo = [1,2].freeze; bar = [*foo]; bar << 3; bar[0] + bar[1] + bar[2]");
    try testing.expectEqual(Value.fromInt(6), result);
}

test "index operator write node" {
    const mem = testing.allocator;

    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem, "foo = [1]; foo[0] += 123; foo[0]");
    try testing.expectEqual(Value.fromInt(124), result);
}

test "constant defined" {
    const mem = testing.allocator;

    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // `YJIT` is not a constant under `RubyVM`, so this is `nil` (not `false`):
    // `defined?` yields the type-name string or `nil`, never a boolean.
    const result = try vm.evalString(mem, "defined?(RubyVM::YJIT)");
    try testing.expectEqual(Value.qnil, result);
}

test "lambda is a callable Proc closing over its frame" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Created, stored, and called; `call`/`[]` both dispatch to the block body.
    try testing.expectEqual(Value.fromInt(4), try vm.evalString(mem, "f = ->(x) { x + 1 }; f.call(3)"));
    try testing.expectEqual(Value.fromInt(10), try vm.evalString(mem, "f = ->(x) { x * 2 }; f[5]"));

    // Captures a local from the enclosing frame.
    try testing.expectEqual(Value.fromInt(15), try vm.evalString(mem, "n = 10; f = ->(x) { x + n }; f.call(5)"));

    // A lambda is a Proc.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "(->{}).is_a?(Proc)"));
}

test "lambda enforces its arity" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    try testing.expectError(error.RubyException, vm.evalString(mem, "f = ->(x, y) { x + y }; f.call(1)"));
}

test "return in a lambda returns from the lambda, not the enclosing method" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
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
    const vm = try VM.init(mem);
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
    const vm = try VM.init(mem);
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
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // The `*rest` count is only known from `pending_call_info` on a native re-entry.
    try testing.expectEqual(Value.fromInt(12), try vm.evalString(mem, "f = ->(a, *b) { a + b.length }; f.call(10, 1, 2)"));
    // A rest lambda still enforces its required lower bound.
    try testing.expectError(error.RubyException, vm.evalString(mem, "f = ->(a, *b) { a }; f.call"));
}

test "flip-flop selects an inclusive run and persists state across block invocations" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // On at i==4, off after i==7, so it sums 4+5+6+7. That the state survives the
    // ten separate block calls (rather than re-firing each time cond_l is true) is
    // the whole point — it lives in the escaping env slot.
    const result = try vm.evalString(mem, "s = 0; 10.times { |i| s += i if (i == 4)..(i == 7) }; s");
    try testing.expectEqual(Value.fromInt(22), result);
}

test "flip-flop two-dot vs three-dot differ when start and end coincide" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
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
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Depth 0: the state has no block to escape into, so it lives in this frame's
    // env and is seeded once at frame entry — not re-seeded each loop pass, which
    // would reset it. Sums 4+5+6+7.
    const result = try vm.evalString(mem, "s = 0; i = 0; while i < 10; s += i if (i == 4)..(i == 7); i += 1; end; s");
    try testing.expectEqual(Value.fromInt(22), result);
}

test "two flip-flops in one scope keep independent state" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // Per-occurrence slots: the two ranges must not share a state cell, or the
    // `or` would smear them together. Fires on 4,5 then 7,8 → sum 24.
    const result = try vm.evalString(mem, "s = 0; 10.times { |i| s += i if (i == 4)...(i == 5) or (i == 7)...(i == 8) }; s");
    try testing.expectEqual(Value.fromInt(24), result);
}

test "local variable ||=" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    const result = try vm.evalString(mem, "def foo(x); x ||= 123; end; foo(nil)");
    try testing.expectEqual(Value.fromInt(123), result);
}

test "local variable &&=" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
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
    const vm = try VM.init(mem);
    defer vm.deinit(mem);
    try testing.expectError(error.RubyException, vm.evalString(mem, "class C; def to_ary; 123; end; end; a, b = C.new"));
}

test "callBlock invokes a Proc from native code" {
    const mem = testing.allocator;
    const vm = try VM.init(mem);
    defer vm.deinit(mem);

    // A Proc that closes over a local, returned to native code as a value. Nothing
    // allocates between here and the call, so the unrooted `proc` local cannot move.
    const proc = try vm.evalString(mem, "x = 40; ->(y) { x + y }");
    // The path `dispatch` now routes `Proc#call` through.
    const result = try vm.rt.dispatch(try vm.rt.intern("call"), proc, &.{Value.fromInt(2)});
    try testing.expectEqual(@as(i64, 42), result.toInt());
}

fn expectStringEval(mem: std.mem.Allocator, src: []const u8, want: []const u8) !void {
    const vm = try VM.init(mem);
    defer vm.deinit(mem);
    const result = try vm.evalString(mem, src);
    try testing.expectEqualStrings(want, result.cast(RString).slice());
}
