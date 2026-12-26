const std = @import("std");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const RArray = @import("array.zig").RArray;
const ArrayBuffer = @import("array.zig").ArrayBuffer;
const hash = @import("hash.zig");
const RStruct = @import("struct.zig").RStruct;
const RRange = @import("range.zig").RRange;
const RException = @import("exception.zig").RException;
const RMatchData = @import("regexp.zig").RMatchData;
const RRegexp = @import("regexp.zig").RRegexp;
const RMethod = @import("method.zig").RMethod;
const RBlock = @import("method.zig").RBlock;
const RMethodObj = @import("method.zig").RMethodObj;
const RISeq = @import("iseq.zig").RISeq;
const symbol = @import("symbol.zig");
const SymbolId = symbol.SymbolId;
const RString = @import("string.zig").RString;
const RClass = @import("class.zig").RClass;
const handle = @import("handle.zig");
const ObjectHeader = object.ObjectHeader;
const Scheduler = @import("scheduler.zig").Scheduler;
const ThreadState = @import("thread.zig").ThreadState;
const line_program = @import("line_program.zig");
const method_mod = @import("method.zig");
const interpreter = @import("backends/vm/interpreter.zig");

pub fn initialize(rt: *Runtime) !void {
    rt.cRactor = try rt.defineClass("Ractor", rt.cObject);
    try rt.undefAllocFunc(rt.cRactor);
    rt.eRactorError = try rt.defineClassUnder(rt.cRactor, "Error", rt.eRuntimeError);
    rt.eRactorIsolationError = try rt.defineClassUnder(rt.cRactor, "IsolationError", rt.eRactorError);
    rt.cRactorPort = try rt.defineClassUnder(rt.cRactor, "Port", rt.cObject);
    try rt.undefAllocFunc(rt.cRactorPort);

    const state = try rt.mem.create(State);
    state.* = .{ .rt = rt };
    try rt.shared.addRactorState(rt, state);
    rt.shared.main_ractor = state;
    rt.ractor_obj = try RRactor.init(rt, state);
    const port = try RPort.init(rt, rt.ractor_obj, 0);
    rt.heap.writeRef(rt.ractor_obj, &rt.ractor_obj.cast(RRactor).port, port);
    const requests = try RPort.init(rt, rt.ractor_obj, std.math.maxInt(u32));
    rt.heap.writeRef(rt.ractor_obj, &rt.ractor_obj.cast(RRactor).requests, requests);
}

/// A Ractor's native half, which outlives its time in the barrier: what it ended
/// with and who waits for it. `Shared` frees it.
pub const State = struct {
    rt: *Runtime,
    thread: ?std.Thread = null,
    mutex: std.Io.Mutex = .init,
    // The rest are under `mutex`.
    terminated: bool = false,
    taken: bool = false,
    waiters: std.ArrayList(Waiter) = .empty,
    /// What the block escaped with, if it did.
    escaped: ?anyerror = null,
    /// Only the Ractor itself takes these; its default port is 0.
    next_port_id: u32 = 1,
    /// Set once it has told its monitors it terminated; `monitor` sends it itself after.
    monitors_done: bool = false,

    const Waiter = struct { sched: *Scheduler, key: u64 };

    pub fn destroy(self: *State, mem: std.mem.Allocator) void {
        self.waiters.deinit(mem);
        mem.destroy(self);
    }
};

pub const RRactor = struct {
    header: ObjectHeader,
    state: *State,
    name: Value = Value.qnil,
    /// `"file:line"` of the block, nil for the main Ractor.
    location: Value = Value.qnil,
    /// The block, with the Ractor as `self`, and its arguments; nil once it ran.
    body: Value = Value.qnil,
    args: Value = Value.qnil,
    /// The block's value or the exception it raised, until taken.
    value: Value = Value.qnil,
    /// Its default port.
    port: Value = Value.qnil,
    /// Main only: where other Ractors send the `require`s and autoloads it runs.
    requests: Value = Value.qnil,
    /// The ports to tell when it terminates, as `[port, next]` Arrays linked under
    /// `state.mutex`.
    monitors: Value = Value.qnil,
    object_id: Value = Value.absent,

    fn init(rt: *Runtime, state: *State) !Value {
        const words = try rt.heap.allocCell(@sizeOf(RRactor));
        const r: *RRactor = @ptrCast(words.ptr);
        r.* = .{ .header = .{ .bits = .{ .layout = .ractor }, .class = rt.cRactor }, .state = state };
        const v = Value.fromHeapPtr(r);
        object.markShareable(v);
        return v;
    }
};

/// What every receiver parks on in its own scheduler, whichever of its ports it
/// waits for, so `select` can wait on several. The top bit keeps it apart from the
/// scheduler's own keys.
const port_wait_key: u64 = 1 << 63;

/// Messages queue as `[msg, next]` Arrays, linked under `mutex` so no sender
/// allocates while holding it. Closed once closed or its owner has terminated.
pub const RPort = struct {
    header: ObjectHeader,
    owner: Value,
    head: Value = Value.qnil,
    tail: Value = Value.qnil,
    id: u32,
    closed: bool = false,
    mutex: std.Io.Mutex = .init,
    object_id: Value = Value.absent,

    fn init(rt: *Runtime, owner: Value, id: u32) !Value {
        const scope = rt.newScope();
        defer scope.release();
        const o = scope.holdRef(owner);
        const words = try rt.heap.allocCell(@sizeOf(RPort));
        const p: *RPort = @ptrCast(words.ptr);
        p.* = .{
            .header = .{ .bits = .{ .layout = .port }, .class = rt.cRactorPort },
            .owner = o.get(),
            .id = id,
        };
        const v = Value.fromHeapPtr(p);
        v.freeze(rt);
        object.markShareable(v);
        return v;
    }

    fn ownerState(self: *const RPort) *State {
        return self.owner.cast(RRactor).state;
    }

    /// The next `[msg, next]` node, false when closed and empty, null when empty.
    fn take(pv: Value, rt: *Runtime) ?Value {
        const p = pv.cast(RPort);
        p.mutex.lockUncancelable(rt.io);
        defer p.mutex.unlock(rt.io);
        const node = p.head;
        if (node.isHeapObject()) {
            rt.heap.writeRef(pv, &p.head, node.cast(RArray).slice()[1]);
            if (p.head.isNil()) p.tail = Value.qnil;
            node.cast(RArray).slice()[1] = Value.qnil;
            return node;
        }
        return if (p.closed) Value.qfalse else null;
    }

    fn checkOwner(pv: Value, rt: *Runtime) Error!void {
        if (pv.cast(RPort).owner != rt.ractor_obj) {
            return rt.raiseWith(rt.eRactorError, "only allowed from the creator Ractor of this port");
        }
    }
};

/// Queue `obj`, which the caller copied already. False when the port is closed.
fn send(rt: *Runtime, port: Value, obj: Value) Error!bool {
    const scope = rt.newScope();
    defer scope.release();
    const held = scope.holdRef(port);
    const msg = scope.holdRef(obj);
    const node = try RArray.init(rt, 2, rt.cArray);
    node.cast(RArray).pushPresized(rt.heap, msg.get());
    node.cast(RArray).pushPresized(rt.heap, Value.qnil);

    const pv = held.get();
    const p = pv.cast(RPort);
    p.mutex.lockUncancelable(rt.io);
    defer p.mutex.unlock(rt.io);
    const state = p.ownerState();
    state.mutex.lockUncancelable(rt.io);
    defer state.mutex.unlock(rt.io);
    if (p.closed or state.terminated) return false;
    if (p.tail.isHeapObject()) {
        p.tail.cast(RArray).buf.cast(ArrayBuffer).put(rt.heap, 1, node);
    } else {
        rt.heap.writeRef(pv, &p.head, node);
    }
    rt.heap.writeRef(pv, &p.tail, node);
    if (state.rt == rt) {
        _ = rt.scheduler.wakeKey(port_wait_key, std.math.maxInt(usize));
    } else {
        state.rt.scheduler.postRemoteWake(port_wait_key);
    }
    return true;
}

const Ports = union(enum) {
    one: handle.Ref,
    many: handle.Local(RArray),

    fn slice(self: *const Ports) []const Value {
        return switch (self.*) {
            .one => |h| h.slotPtr()[0..1],
            .many => |h| h.ptr().slice(),
        };
    }
};

/// Park until one of `ports`, all the current Ractor's, has a message or is
/// closed. Returns its index and what `take` got, or null once `timeout_ns` passes.
fn waitPorts(rt: *Runtime, ports: Ports, timeout_ns: Value) Error!?struct { usize, Value } {
    for (ports.slice()) |pv| try RPort.checkOwner(pv, rt);
    var deadline: ?u64 = null;
    if (timeout_ns.isFixnum()) {
        const ns: u64 = @intCast(timeout_ns.toInt());
        deadline = if (ns == 0) 0 else Scheduler.monotonicNs() +| ns;
    }
    while (true) {
        try rt.checkThreadInterrupt(true);
        rt.scheduler.enableRemoteWake() catch return error.OutOfMemory;
        for (ports.slice(), 0..) |pv, i| {
            if (RPort.take(pv, rt)) |got| return .{ i, got };
        }
        if (deadline) |d| if (d == 0 or Scheduler.monotonicNs() >= d) return null;
        rt.scheduler.parkRemote(port_wait_key, deadline);
        try rt.checkInterruptsBlocking();
    }
}

/// `Primitive.rb_ractor_port_new`: a port the current Ractor receives on.
pub fn primitivePortNew(rt: *Runtime) Error!Value {
    const state = rt.ractor_obj.cast(RRactor).state;
    const id = state.next_port_id;
    state.next_port_id += 1;
    return RPort.init(rt, rt.ractor_obj, id);
}

/// `Primitive.rb_ractor_default_port(r)`
pub fn primitiveDefaultPort(_: *Runtime, r: Value) Error!Value {
    return r.cast(RRactor).port;
}

/// `Primitive.rb_ractor_port_info(port)`: `[owner, id, closed]`.
pub fn primitivePortInfo(rt: *Runtime, port: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const held = scope.holdRef(port);
    const closed = blk: {
        const p = port.cast(RPort);
        p.mutex.lockUncancelable(rt.io);
        defer p.mutex.unlock(rt.io);
        const state = p.ownerState();
        state.mutex.lockUncancelable(rt.io);
        defer state.mutex.unlock(rt.io);
        break :blk p.closed or state.terminated;
    };
    const out = try RArray.init(rt, 3, rt.cArray);
    const p = held.get().cast(RPort);
    out.cast(RArray).pushPresized(rt.heap, p.owner);
    out.cast(RArray).pushPresized(rt.heap, Value.fromInt(p.id));
    out.cast(RArray).pushPresized(rt.heap, Value.fromBool(closed));
    return out;
}

/// `Primitive.rb_ractor_port_send(port, obj)`: queue `obj`, which the caller copied
/// already. False when the port is closed.
pub fn primitivePortSend(rt: *Runtime, port: Value, obj: Value) Error!Value {
    return Value.fromBool(try send(rt, port, obj));
}

/// `Primitive.rb_ractor_port_receive(port, timeout_ns)`: the next message's
/// `[msg, next]` node, nil once the timeout passes, or false when the port is closed
/// and empty. A timeout of 0 only takes what is already there.
pub fn primitivePortReceive(rt: *Runtime, port: Value, timeout_ns: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const got = (try waitPorts(rt, .{ .one = scope.holdRef(port) }, timeout_ns)) orelse return Value.qnil;
    return got[1];
}

/// `Primitive.rb_ractor_select(ports, timeout_ns)`: `[port, msg]` from the first of
/// `ports` with a message, nil once the timeout passes, or false when one is closed.
pub fn primitiveSelect(rt: *Runtime, ports: Value, timeout_ns: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const held = scope.hold(RArray, ports);
    const i, const node = (try waitPorts(rt, .{ .many = held }, timeout_ns)) orelse return Value.qnil;
    if (node == Value.qfalse) return node;
    // The node becomes the pair.
    const buf = node.cast(RArray).buf.cast(ArrayBuffer);
    buf.put(rt.heap, 1, buf.get(0));
    buf.put(rt.heap, 0, held.ptr().slice()[i]);
    return node;
}

/// `Primitive.rb_ractor_monitor(r, port)`: nil once `port` is on `r`'s list, or
/// `:exited`/`:aborted` when `r` has terminated already, for the caller to send.
pub fn primitiveMonitor(rt: *Runtime, r: Value, port: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const hr = scope.holdRef(r);
    const hp = scope.holdRef(port);
    const node = try RArray.init(rt, 2, rt.cArray);
    node.cast(RArray).pushPresized(rt.heap, hp.get());
    node.cast(RArray).pushPresized(rt.heap, Value.qnil);
    const rv = hr.get();
    const state = rv.cast(RRactor).state;
    const aborted = blk: {
        state.mutex.lockUncancelable(rt.io);
        defer state.mutex.unlock(rt.io);
        if (!state.monitors_done) {
            node.cast(RArray).buf.cast(ArrayBuffer).put(rt.heap, 1, rv.cast(RRactor).monitors);
            rt.heap.writeRef(rv, &rv.cast(RRactor).monitors, node);
            return Value.qnil;
        }
        break :blk state.escaped != null;
    };
    return Value.fromSymbolId(try rt.intern(if (aborted) "aborted" else "exited"));
}

/// `Primitive.rb_ractor_unmonitor(r, port)`
pub fn primitiveUnmonitor(rt: *Runtime, r: Value, port: Value) Error!Value {
    const state = r.cast(RRactor).state;
    state.mutex.lockUncancelable(rt.io);
    defer state.mutex.unlock(rt.io);
    var prev = Value.qnil;
    var node = r.cast(RRactor).monitors;
    while (node.isHeapObject()) {
        const next = node.cast(RArray).slice()[1];
        if (node.cast(RArray).slice()[0] == port) {
            if (prev.isNil()) {
                rt.heap.writeRef(r, &r.cast(RRactor).monitors, next);
            } else {
                prev.cast(RArray).buf.cast(ArrayBuffer).put(rt.heap, 1, next);
            }
        } else {
            prev = node;
        }
        node = next;
    }
    return r;
}

/// Send `[ractor, :exited]` or `[ractor, :aborted]` to every monitor, while this
/// Ractor can still allocate.
fn notifyMonitors(rt: *Runtime) Error!void {
    const self_val = rt.ractor_obj;
    const state = self_val.cast(RRactor).state;
    const scope = rt.newScope();
    defer scope.release();
    const node = scope.holdRef(blk: {
        state.mutex.lockUncancelable(rt.io);
        defer state.mutex.unlock(rt.io);
        state.monitors_done = true;
        const head = self_val.cast(RRactor).monitors;
        self_val.cast(RRactor).monitors = Value.qnil;
        break :blk head;
    });
    if (!node.get().isHeapObject()) return;
    const how = Value.fromSymbolId(try rt.intern(if (state.escaped == null) "exited" else "aborted"));
    while (node.get().isHeapObject()) {
        const msg = try RArray.init(rt, 2, rt.cArray);
        msg.cast(RArray).pushPresized(rt.heap, rt.ractor_obj);
        msg.cast(RArray).pushPresized(rt.heap, how);
        _ = try send(rt, node.get().cast(RArray).slice()[0], msg);
        node.set(node.get().cast(RArray).slice()[1]);
    }
}

/// `Primitive.rb_ractor_port_close(port)`: wakes its receivers, which find it closed
/// once they have taken what is queued.
pub fn primitivePortClose(rt: *Runtime, port: Value) Error!Value {
    const p = port.cast(RPort);
    if (p.owner != rt.ractor_obj) {
        return rt.raiseWith(rt.eRactorError, "closing port by other ractors is not allowed");
    }
    {
        p.mutex.lockUncancelable(rt.io);
        defer p.mutex.unlock(rt.io);
        p.closed = true;
    }
    _ = rt.scheduler.wakeKey(port_wait_key, std.math.maxInt(usize));
    return port;
}

/// `Primitive.rb_ractor_request(msg)`: queue the shareable `msg` for the main
/// Ractor, whose main thread takes it at its next interrupt check.
pub fn primitiveRequest(rt: *Runtime, msg: Value) Error!Value {
    const main = rt.shared.main_ractor.?.rt;
    _ = try send(rt, main.ractor_obj.cast(RRactor).requests, msg);
    main.requestService();
    return Value.qnil;
}

/// `Primitive.rb_ractor_take_requests`: what other Ractors have queued for main.
pub fn primitiveTakeRequests(rt: *Runtime) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const out = scope.hold(RArray, try RArray.init(rt, 0, rt.cArray));
    while (RPort.take(rt.ractor_obj.cast(RRactor).requests, rt)) |node| {
        if (!node.isHeapObject()) break;
        try out.ptr().push(rt, node.cast(RArray).slice()[0]);
    }
    return out.get();
}

/// `Primitive.rb_ractor_new(block, args, name)`: start `block` on a new Ractor with
/// `args`, which are shareable.
/// `isolate` is false for a Symbol or Method proc, which runs as it is.
pub fn primitiveNew(rt: *Runtime, body: Value, args: Value, name: Value, isolate: Value) Error!Value {
    if (isolate.isTruthy()) try checkIsolated(rt, body);
    // Before there's another Ractor to wake main: a signal one of them traps.
    if (rt.ractor_id == 0) rt.scheduler.enableRemoteWake() catch return error.OutOfMemory;
    const scope = rt.newScope();
    defer scope.release();
    const b = scope.holdRef(body);
    const a = scope.holdRef(args);
    const n = scope.holdRef(name);
    const loc = scope.holdRef(try blockLocation(rt, b.get()));

    const state = try rt.mem.create(State);
    state.* = .{ .rt = undefined };
    rt.shared.addRactorState(rt, state) catch |e| {
        rt.mem.destroy(state);
        return e;
    };
    const r = scope.holdRef(try RRactor.init(rt, state));
    const port = try RPort.init(rt, r.get(), 0);
    rt.heap.writeRef(r.get(), &r.get().cast(RRactor).port, port);
    rt.heap.writeRef(r.get(), &r.get().cast(RRactor).name, n.get());
    rt.heap.writeRef(r.get(), &r.get().cast(RRactor).location, loc.get());
    rt.heap.writeRef(r.get(), &r.get().cast(RRactor).args, a.get());

    const run = try rebind(rt, b.get(), r.get(), isolate.isTruthy());
    rt.heap.writeRef(r.get(), &r.get().cast(RRactor).body, run);

    const child = Runtime.initRactor(rt) catch return error.OutOfMemory;
    child.ractor_obj = r.get();
    state.rt = child;
    state.thread = std.Thread.spawn(.{}, ractorMain, .{child}) catch {
        rt.shared.retireRactor(rt, child);
        return rt.raiseWith(rt.eRactorError, "can not create a thread for the Ractor");
    };
    return r.get();
}

/// A copy of `blk` running with `self_v`. An isolated copy keeps nothing of the
/// frames it was made in but its lexical scope and method.
fn rebind(rt: *Runtime, blk: Value, self_v: Value, isolate: bool) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const b = scope.holdRef(blk);
    const s = scope.holdRef(self_v);
    const src = b.get().cast(RBlock);
    const outer_block = if (isolate) Value.qnil else src.block;
    const ep = if (isolate) Value.qnil else src.ep;
    const run = try RBlock.init(rt, src.header.class, src.iseq, src.cref, s.get(), outer_block, ep);
    run.cast(RBlock).header.bits.payload = b.get().cast(RBlock).header.bits.payload;
    rt.heap.writeRef(run, &run.cast(RBlock).home, b.get().cast(RBlock).home);
    return run;
}

/// `Primitive.rb_proc_isolate(proc)`: a copy of `proc` that reaches nothing
/// outside itself, with a nil `self`.
pub fn primitiveProcIsolate(rt: *Runtime, blk: Value) Error!Value {
    try checkIsolated(rt, blk);
    return rebind(rt, blk, Value.qnil, true);
}

/// `Primitive.rb_proc_rebind(proc, self)`: a copy of `proc` with `self` swapped.
pub fn primitiveProcRebind(rt: *Runtime, blk: Value, self_v: Value) Error!Value {
    return rebind(rt, blk, self_v, false);
}

/// Raises unless the block's code reaches nothing outside itself: no outer local,
/// no `yield` to the method's block, and no instance variables of its own.
fn checkIsolated(rt: *Runtime, blk: Value) Error!void {
    const iseq = blk.cast(RBlock).iseq.cast(RISeq);
    try raiseOuterAccess(rt, iseq.outerIds(), usesYield(iseq), "isolate a Proc");
    if (hasInstanceVars(rt, blk)) {
        return rt.raiseWith(rt.eRactorIsolationError, "can not isolate a Proc because it has instance variables");
    }
}

fn hasInstanceVars(rt: *const Runtime, v: Value) bool {
    const h = v.header();
    if (h.shape().layout == .none) return false;
    if (h.shape().complex) {
        var entries = h.complexTable().iterator();
        while (entries.next()) |e| {
            if (e.key.kind() == .instance and e.value.* != Value.qundef) return true;
        }
        return false;
    }
    var it = rt.shared.shapes.fields(h.shape().id);
    while (it.next()) |f| {
        if (f.name.kind() == .instance and h.fieldsBase()[f.slot] != Value.qundef) return true;
    }
    return false;
}

fn usesYield(iseq: *RISeq) bool {
    for (iseq.outerIds()) |id| if (id == .yield) return true;
    return false;
}

/// Raises if `ids` names any outer local, or `yields`.
fn raiseOuterAccess(rt: *Runtime, ids: []const SymbolId, yields: bool, what: []const u8) Error!void {
    var names: std.ArrayList(SymbolId) = .empty;
    defer names.deinit(rt.mem);
    for (ids) |id| if (id != .yield) try names.append(rt.mem, id);
    if (names.items.len == 0) {
        if (yields) return rt.raisef(rt.eRactorIsolationError, "can not {s} because it uses 'yield'.", .{what});
        return;
    }
    std.mem.sortUnstable(SymbolId, names.items, {}, struct {
        fn lt(_: void, a: SymbolId, b: SymbolId) bool {
            return @backingInt(a) < @backingInt(b);
        }
    }.lt);
    var msg: std.Io.Writer.Allocating = .init(rt.mem);
    defer msg.deinit();
    const w = &msg.writer;
    w.print("can not {s} because it accesses outer variables (", .{what}) catch return error.OutOfMemory;
    for (names.items, 0..) |id, i| {
        if (i > 0) w.writeAll(", ") catch return error.OutOfMemory;
        w.writeAll(rt.id2name(id)) catch return error.OutOfMemory;
    }
    w.writeAll(if (yields) ") and uses 'yield'." else ").") catch return error.OutOfMemory;
    return rt.raiseWith(rt.eRactorIsolationError, msg.written());
}

const frame_ret_pc = interpreter.frame_ret_pc;
const frame_method = interpreter.frame_method;
const frame_env = interpreter.frame_env;
const frame_header_len = interpreter.frame_header_len;

/// `Primitive.rb_proc_make_shareable(proc)`: let `proc` run in any Ractor. It gets
/// envs of its own holding only the outer locals it reads, each of which must
/// never be reassigned and hold a shareable value. Returns nil when done, `[:self]`
/// when its self isn't shareable, or `[:unshareable, value, name]`.
pub fn primitiveProcMakeShareable(rt: *Runtime, blk_v: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const blk = scope.holdRef(blk_v);
    if (!isShareable(rt, blk.get().cast(RBlock).self)) return tagged(rt, "self", Value.qnil, null);
    const iseq = blk.get().cast(RBlock).iseq.cast(RISeq);
    try raiseOuterAccess(rt, iseq.outerWriteIds(), usesYield(iseq), "make a Proc shareable");
    try rt.vm.escapeChain(blk.get());

    // The envs out from the proc, each with the code whose frame it was. A method
    // frame's code ends the chain.
    var envs: std.ArrayList(handle.Ref) = .empty;
    defer envs.deinit(rt.mem);
    var ep = blk.get().cast(RBlock).ep;
    while (ep.isHeapObject()) {
        try envs.append(rt.mem, scope.holdRef(ep));
        const code = ep.cast(ArrayBuffer).slice()[frame_method];
        if (!code.isLayout(.block)) break;
        ep = code.cast(RBlock).ep;
    }

    const Read = struct { level: usize, slot: usize };
    var reads: std.ArrayList(Read) = .empty;
    defer reads.deinit(rt.mem);
    outer: for (iseq.outerIds()) |id| {
        if (id == .yield) continue;
        for (envs.items, 0..) |e, level| {
            const owner = method_mod.codeIseq(e.get().cast(ArrayBuffer).slice()[frame_method]).cast(RISeq);
            const slot = std.mem.indexOfScalar(SymbolId, owner.localIds(), id) orelse continue;
            if (std.mem.indexOfScalar(SymbolId, owner.reassignedIds(), id) != null) {
                return rt.raisef(rt.eRactorIsolationError, "cannot make a shareable Proc because the outer variable '{s}' may be reassigned.", .{rt.id2name(id)});
            }
            const v = e.get().cast(ArrayBuffer).slice()[frame_header_len + slot];
            if (!isShareable(rt, v)) return tagged(rt, "unshareable", v, id);
            try reads.append(rt.mem, .{ .level = level, .slot = slot });
            continue :outer;
        }
        // Past a `define_method` body, whose def holds the next env.
        return rt.raiseWith(rt.eRuntimeError, "not supported yet");
    }

    // Outermost first: each copy's code points at the copy outside it.
    var next = scope.holdRef(Value.qnil);
    var level = envs.items.len;
    while (level > 0) {
        level -= 1;
        const len = envs.items[level].get().cast(ArrayBuffer).len;
        const copy = scope.holdRef(try ArrayBuffer.init(rt, len));
        const src = envs.items[level].get().cast(ArrayBuffer).slice();
        const code = src[frame_method];
        const code_copy = scope.holdRef(if (code.isLayout(.block)) try rebindEnv(rt, code, next.get()) else code);
        const buf = copy.get().cast(ArrayBuffer);
        for (0..len) |_| buf.push(rt.heap, Value.qnil);
        const fresh = envs.items[level].get().cast(ArrayBuffer).slice();
        rt.heap.writeRef(copy.get(), &buf.slice()[frame_ret_pc], fresh[frame_ret_pc]);
        rt.heap.writeRef(copy.get(), &buf.slice()[frame_method], code_copy.get());
        rt.heap.writeRef(copy.get(), &buf.slice()[frame_env], copy.get());
        for (reads.items) |r| {
            if (r.level != level) continue;
            rt.heap.writeRef(copy.get(), &buf.slice()[frame_header_len + r.slot], fresh[frame_header_len + r.slot]);
        }
        next.set(copy.get());
    }

    try object.freeze(rt, blk.get());
    const b = blk.get().cast(RBlock);
    rt.heap.writeRef(blk.get(), &b.ep, next.get());
    b.block = Value.qnil;
    b.markIsolated();
    return Value.qnil;
}

/// A copy of the block `code` that only anchors an env chain: nil self and
/// block, and `ep` for its outer env.
fn rebindEnv(rt: *Runtime, code: Value, ep: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const c = scope.holdRef(code);
    const e = scope.holdRef(ep);
    const run = try rebind(rt, c.get(), Value.qnil, true);
    rt.heap.writeRef(run, &run.cast(RBlock).ep, e.get());
    return run;
}

fn tagged(rt: *Runtime, tag: []const u8, v: Value, name: ?SymbolId) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const held = scope.holdRef(v);
    const sym = Value.fromSymbolId(try rt.intern(tag));
    const n = scope.holdRef(if (name) |id| try rt.newString(rt.id2name(id)) else Value.qnil);
    const out = try RArray.init(rt, 3, rt.cArray);
    out.cast(RArray).pushPresized(rt.heap, sym);
    out.cast(RArray).pushPresized(rt.heap, held.get());
    out.cast(RArray).pushPresized(rt.heap, n.get());
    return out;
}

fn blockLocation(rt: *Runtime, blk: Value) Error!Value {
    const iseq = blk.cast(RBlock).iseq.cast(RISeq);
    if (iseq.origin_len == 0 or iseq.origin_path == @as(SymbolId, @fromBackingInt(0))) return Value.qnil;
    var it: line_program.Iterator = .{ .program = iseq.originProgram() };
    const row = it.next() orelse return Value.qnil;
    const text = try std.fmt.allocPrint(rt.mem, "{s}:{d}", .{ rt.shared.symbols.nameOf(iseq.origin_path), row.line });
    defer rt.mem.free(text);
    return rt.newString(text);
}

fn ractorMain(rt: *Runtime) void {
    rt.shared.barrier.unpark(rt);
    rt.adoptThread();
    // So `requestTerminate` can get it out of a wait.
    rt.scheduler.enableRemoteWake() catch {};
    finish(rt, runBody(rt));
}

fn runBody(rt: *Runtime) Error!Value {
    const r = rt.ractor_obj.cast(RRactor);
    // `callISeqMethodWithBlock` copies the arguments out before it allocates.
    return rt.vm.callISeqMethodWithBlock(r.body, rt.ractor_obj, r.args.cast(RArray).slice(), r.body.cast(RBlock).block);
}

/// Record the outcome, leave the barrier, then wake the waiters.
fn finish(rt: *Runtime, outcome: Error!Value) void {
    const self_val = rt.ractor_obj;
    const r = self_val.cast(RRactor);
    const state = r.state;
    if (outcome) |v| {
        rt.heap.writeRef(self_val, &r.value, v);
    } else |e| {
        state.escaped = e;
        if (e == error.RubyException) rt.heap.writeRef(self_val, &r.value, rt.ec().errinfo);
    }
    terminateThreads(rt);
    if (rt.profiler) |p| {
        p.stop();
        if (p.owner == .ruby) p.deinit();
    }
    notifyMonitors(rt) catch {};
    const ractor = rt.ractor_obj.cast(RRactor);
    ractor.body = Value.qnil;
    ractor.args = Value.qnil;
    rt.shared.retireRactor(rt, rt);

    // No longer in the barrier, so nothing below may touch the heap.
    state.mutex.lockUncancelable(rt.io);
    state.terminated = true;
    var waiters = state.waiters;
    state.waiters = .empty;
    state.mutex.unlock(rt.io);
    defer waiters.deinit(rt.mem);
    for (waiters.items) |w| w.sched.postRemoteWake(w.key);
}

fn terminateThreads(rt: *Runtime) void {
    const main = rt.scheduler.main;
    main.uninterruptible = true;
    defer main.uninterruptible = false;
    _ = rt.callRuby(main.rthread, "release_mutexes", &.{}) catch {};
    while (rt.scheduler.len > 1) {
        var target: ?*ThreadState = null;
        var it = rt.scheduler.iterator();
        while (it.next()) |ts| {
            if (ts == main or ts.status == .finished) continue;
            if (target == null) target = ts;
            if (!ts.kill_sent) {
                ts.kill_sent = true;
                rt.queueInterrupt(ts, Runtime.kill_token) catch {};
                rt.scheduler.interruptThread(ts);
            }
        }
        const t = target orelse break;
        rt.scheduler.waitFor(t, null);
        if (t.status != .finished) break;
    }
}

/// `Primitive.rb_ractor_wait(r)`: park until `r` has terminated.
pub fn primitiveWait(rt: *Runtime, r: Value) Error!Value {
    const state = r.cast(RRactor).state;
    while (true) {
        try rt.checkThreadInterrupt(true);
        rt.scheduler.enableRemoteWake() catch return error.OutOfMemory;
        const key = rt.scheduler.newWaitKey();
        {
            state.mutex.lockUncancelable(rt.io);
            defer state.mutex.unlock(rt.io);
            if (state.terminated) return Value.qnil;
            try state.waiters.append(rt.mem, .{ .sched = &rt.scheduler, .key = key });
        }
        rt.scheduler.parkRemote(key, null);
        {
            state.mutex.lockUncancelable(rt.io);
            defer state.mutex.unlock(rt.io);
            for (state.waiters.items, 0..) |w, i| {
                if (w.sched == &rt.scheduler and w.key == key) {
                    _ = state.waiters.swapRemove(i);
                    break;
                }
            }
        }
        try rt.checkInterruptsBlocking();
    }
}

/// `Primitive.rb_ractor_take(r, only_error)`, once `r` has terminated: `[:ok, value]`,
/// `[:error, exception]`, or `[:taken, nil]` when another call got it first. With
/// `only_error`, a value is left for `#value` and this returns nil.
pub fn primitiveTake(rt: *Runtime, r: Value, only_error: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const held = scope.holdRef(r);
    const state = r.cast(RRactor).state;
    const Taken = enum { ok, @"error", taken };
    const outcome: Taken = blk: {
        state.mutex.lockUncancelable(rt.io);
        defer state.mutex.unlock(rt.io);
        std.debug.assert(state.terminated);
        if (only_error.isTruthy() and state.escaped == null) return Value.qnil;
        if (state.taken) break :blk .taken;
        state.taken = true;
        break :blk if (state.escaped == null) .ok else .@"error";
    };
    if (outcome == .@"error" and state.escaped.? != error.RubyException) return @errorCast(state.escaped.?);
    const sym = Value.fromSymbolId(try rt.intern(@tagName(outcome)));
    const pair = try RArray.init(rt, 2, rt.cArray);
    pair.cast(RArray).pushPresized(rt.heap, sym);
    pair.cast(RArray).pushPresized(rt.heap, if (outcome == .taken) Value.qnil else held.get().cast(RRactor).value);
    held.get().cast(RRactor).value = Value.qnil;
    return pair;
}

/// `Primitive.rb_ractor_thread_group(group)`: this Ractor's default thread group,
/// which becomes `group` if it has none yet. Nil when neither.
pub fn primitiveThreadGroup(rt: *Runtime, group: Value) Error!Value {
    if (!rt.thread_group.isHeapObject() and group.isHeapObject()) rt.thread_group = group;
    return if (rt.thread_group.isHeapObject()) rt.thread_group else Value.qnil;
}

/// `Primitive.rb_ractor_locals(init)`: this Ractor's local storage, which becomes
/// `init` if it has none yet. Nil when neither.
pub fn primitiveLocals(rt: *Runtime, init: Value) Error!Value {
    if (!rt.ractor_locals.isHeapObject() and init.isHeapObject()) rt.ractor_locals = init;
    return if (rt.ractor_locals.isHeapObject()) rt.ractor_locals else Value.qnil;
}

/// `Primitive.rb_ractor_current`
pub fn primitiveCurrent(rt: *Runtime) Error!Value {
    return rt.ractor_obj;
}

/// `Primitive.rb_ractor_main`
pub fn primitiveMain(rt: *Runtime) Error!Value {
    return rt.shared.main_ractor.?.rt.ractor_obj;
}

/// `Primitive.rb_ractor_count`: the Ractors still running.
pub fn primitiveCount(rt: *Runtime) Error!Value {
    const b = &rt.shared.barrier;
    b.mutex.lockUncancelable(rt.io);
    defer b.mutex.unlock(rt.io);
    return Value.fromInt(@intCast(rt.shared.ractors.items.len));
}

/// `Primitive.rb_ractor_info(r)`: `[id, name, location, terminated]`.
pub fn primitiveInfo(rt: *Runtime, r: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const held = scope.holdRef(r);
    const state = r.cast(RRactor).state;
    const terminated = blk: {
        state.mutex.lockUncancelable(rt.io);
        defer state.mutex.unlock(rt.io);
        break :blk state.terminated;
    };
    const out = try RArray.init(rt, 4, rt.cArray);
    const ractor = held.get().cast(RRactor);
    out.cast(RArray).pushPresized(rt.heap, Value.fromInt(@as(i64, state.rt.ractor_id) + 1));
    out.cast(RArray).pushPresized(rt.heap, ractor.name);
    out.cast(RArray).pushPresized(rt.heap, ractor.location);
    out.cast(RArray).pushPresized(rt.heap, Value.fromBool(terminated));
    return out;
}

/// Can `v` be reached from more than one Ractor? Deep-frozen graphs are, and are
/// marked on the way out so the next ask is one bit test.
/// The globals a non-main Ractor may touch. Each has its own value per Ractor.
pub fn isLocalGlobal(id: SymbolId) bool {
    return switch (id) {
        .@"$stdin",
        .@"$stdout",
        .@"$>",
        .@"$stderr",
        .@"$VERBOSE",
        .@"$-v",
        .@"$-w",
        .@"$DEBUG",
        .@"$-d",
        .@"$.",
        .@"$/",
        .@"$-0",
        .@"$-i",
        .@"$-p",
        .@"$-l",
        .@"$-a",
        .@"$$",
        .@"$?",
        .@"$~",
        .@"$&",
        .@"$`",
        .@"$'",
        .@"$+",
        .@"$!",
        .@"$@",
        .@"$-W",
        => true,
        else => false,
    };
}

pub fn isLocalGlobalNamed(name: []const u8) bool {
    const id = symbol.builtin_preset.ids.get(name) orelse return false;
    return isLocalGlobal(id);
}

pub fn isShareable(rt: *Runtime, v: Value) bool {
    if (!v.isHeapObject() or object.isMarkedShareable(v)) return true;
    return switch (walk(rt, v, .check) catch return false) {
        .done => true,
        .unshareable, .needs_freeze, .proc => false,
    };
}

const Mode = enum { check, make };

const Outcome = union(enum) {
    done,
    unshareable: Value,
    /// Not frozen, and only Ruby can freeze it: its class has a `freeze` of its own,
    /// or freezing has to allocate room for `object_id`.
    needs_freeze: Value,
    /// A Proc, which `Primitive.rb_proc_make_shareable` has to isolate first.
    proc: Value,
};

/// Never allocates on the heap, so no collection can move what it holds.
fn walk(rt: *Runtime, root: Value, mode: Mode) !Outcome {
    var stack: std.ArrayList(Value) = .empty;
    defer stack.deinit(rt.mem);
    var seen: std.AutoHashMapUnmanaged(Value, void) = .empty;
    defer seen.deinit(rt.mem);

    try stack.append(rt.mem, root);
    while (stack.pop()) |v| {
        if (!v.isHeapObject() or object.isMarkedShareable(v)) continue;
        switch (kind(rt, v)) {
            .always => continue,
            .never => return .{ .unshareable = v },
            .proc => if (!v.cast(RBlock).isIsolated()) return if (mode == .make) .{ .proc = v } else .{ .unshareable = v },
            // As in CRuby, a Method's receiver must already be shareable; it is
            // never frozen here. The method entry needs no check: one defined with
            // an unshareable Proc raises when called from another Ractor.
            .method => if (!isShareable(rt, v.cast(RMethodObj).recv)) return .{ .unshareable = v },
            .frozen => {},
        }
        if ((try seen.getOrPut(rt.mem, v)).found_existing) continue;
        if (!v.isFrozen()) switch (mode) {
            .check => return .{ .unshareable = v },
            .make => {
                if (!hasPlainFreeze(rt, v) or !object.hasObjectIdRoom(rt, v)) return .{ .needs_freeze = v };
                v.freeze(rt);
            },
        };
        try pushChildren(rt, v, &stack, .share);
    }

    var it = seen.keyIterator();
    while (it.next()) |v| object.markShareable(v.*);
    return .done;
}

const Kind = enum { always, never, frozen, proc, method };

fn kind(rt: *Runtime, v: Value) Kind {
    return switch (v.header().bits.layout) {
        .class, .module, .iclass, .ractor, .port => .always,
        .block => .proc,
        // A WeakMap changes even when frozen: collection drops entries whose key or
        // value died.
        .io, .data, .thread, .fiber, .weak_map => .never,
        // Never a Ruby-visible object, so never reached from one by `pushChildren`.
        .array_buffer, .id_table, .st_hash, .fields, .weak_list, .fstring_table, .weak_map_table, .method, .method_def, .iseq, .call_info, .ivar_cache_table, .cref, .ivar_type, .method_type => .never,
        .object => if (rt.realClassOf(v) == rt.cBinding) .never else .frozen,
        .bound_method => .method,
        .string, .array, .hash, .set, .exception, .range, .regexp, .match_data, .bignum, .float, .struct_ => .frozen,
    };
}

/// Freezing it natively is what its `freeze` would do.
fn hasPlainFreeze(rt: *Runtime, v: Value) bool {
    const m = rt.findMethod(v, .freeze) orelse return false;
    return m.cast(RMethod).owner == rt.mKernel;
}

/// `.copy` leaves out an exception's raw backtrace, which the copy shares.
fn pushChildren(rt: *Runtime, v: Value, stack: *std.ArrayList(Value), comptime purpose: enum { share, copy }) !void {
    const h = v.header();
    switch (h.shape().layout) {
        .none => {},
        .side_table => {
            var it = h.complexTable().iterator();
            while (it.next()) |e| try stack.append(rt.mem, e.value.*);
        },
        .embedded, .spilled => {
            const n = rt.shared.shapes.at(h.shape().id).fieldCount();
            try stack.appendSlice(rt.mem, h.fieldsBase()[0..n]);
        },
    }
    switch (h.bits.layout) {
        .array => try stack.appendSlice(rt.mem, v.cast(RArray).slice()),
        .hash => {
            const t = v.cast(hash.RHash);
            try stack.append(rt.mem, t.ifnone);
            var it = t.iterator();
            while (it.next() catch unreachable) |pair| try stack.appendSlice(rt.mem, &.{ pair.key, pair.value });
        },
        .set => {
            var it = v.cast(hash.RSet).iterator();
            while (it.next() catch unreachable) |pair| try stack.append(rt.mem, pair.key);
        },
        .struct_ => try stack.appendSlice(rt.mem, v.cast(RStruct).values()),
        .range => try stack.appendSlice(rt.mem, &.{ v.cast(RRange).begin, v.cast(RRange).end }),
        .exception => {
            const e = v.cast(RException);
            try stack.appendSlice(rt.mem, &.{ e.message, e.path });
            if (e.cause.isHeapObject()) try stack.append(rt.mem, e.cause);
            if (e.backtrace.isArray()) {
                try stack.append(rt.mem, e.backtrace);
            } else if (purpose == .share and e.backtrace.isHeapObject()) {
                try stack.appendSlice(rt.mem, e.backtrace.cast(ArrayBuffer).slice());
            }
            if (e.backtrace_locations.isArray()) {
                try stack.append(rt.mem, e.backtrace_locations);
            } else if (purpose == .share and e.backtrace_locations.isHeapObject()) {
                try stack.appendSlice(rt.mem, e.backtrace_locations.cast(ArrayBuffer).slice());
            }
        },
        .match_data => try stack.appendSlice(rt.mem, &.{ v.cast(RMatchData).str, v.cast(RMatchData).regexp }),
        else => {},
    }
}

/// `Primitive.rb_ractor_shareable_p(obj)`
pub fn primitiveShareableP(rt: *Runtime, v: Value) Error!Value {
    return Value.fromBool(isShareable(rt, v));
}

/// `Primitive.rb_ractor_make_shareable(obj)`: freeze and mark everything `obj`
/// reaches. Returns nil when done, or `[:freeze, o]` for an object whose own
/// `freeze` the caller must run before asking again, or `[:unshareable, o]`.
pub fn primitiveMakeShareable(rt: *Runtime, v: Value) Error!Value {
    const out = walk(rt, v, .make) catch return error.OutOfMemory;
    const tag, const o = switch (out) {
        .done => return Value.qnil,
        .needs_freeze => |o| .{ "freeze", o },
        .unshareable => |o| .{ "unshareable", o },
        .proc => |o| .{ "proc", o },
    };
    const scope = rt.newScope();
    defer scope.release();
    const held = scope.holdRef(o);
    const sym = Value.fromSymbolId(try rt.intern(tag));
    const pair = try RArray.init(rt, 2, rt.cArray);
    pair.cast(RArray).pushPresized(rt.heap, sym);
    pair.cast(RArray).pushPresized(rt.heap, held.get());
    return pair;
}

pub fn primitiveCopy(rt: *Runtime, obj: Value) Error!Value {
    if (!needsCopy(rt, obj)) return obj;
    const scope = rt.newScope();
    defer scope.release();
    const root = scope.holdRef(obj);

    const n = (collect(rt, root.get(), null) catch return error.OutOfMemory) orelse
        return rt.raisef(rt.eRactorError, "can not copy {s} object.", .{rt.nameOfClassOf(root.get())});
    const sources = scope.hold(ArrayBuffer, try ArrayBuffer.init(rt, n));
    _ = collect(rt, root.get(), sources.ptr()) catch return error.OutOfMemory;

    const copies = scope.hold(ArrayBuffer, try ArrayBuffer.init(rt, n));
    // The entries of each copied hash or set, inserted last; nil for the rest.
    const staged = scope.hold(ArrayBuffer, try ArrayBuffer.init(rt, n));
    for (0..n) |i| {
        try shallowCopy(rt, sources.ptr().slice()[i], copies, staged);
    }

    relink(rt, sources.ptr().slice(), copies.ptr().slice(), staged.ptr().slice()) catch return error.OutOfMemory;

    for (0..n) |i| {
        if (staged.ptr().slice()[i].isNil()) continue;
        const is_set = copies.ptr().slice()[i].header().bits.layout == .set;
        const step: usize = if (is_set) 1 else 2;
        var j: usize = 0;
        // Re-read every round: `put` can run Ruby, which can move all of these.
        while (j < staged.ptr().slice()[i].cast(ArrayBuffer).len) : (j += step) {
            const dst = copies.ptr().slice()[i];
            const entries = staged.ptr().slice()[i].cast(ArrayBuffer).slice();
            if (is_set) {
                try dst.cast(hash.RSet).put(rt, entries[j], {});
            } else {
                try dst.cast(hash.RHash).put(rt, entries[j], entries[j + 1]);
            }
        }
    }

    for (0..n) |i| {
        if (sources.ptr().slice()[i].isFrozen()) try object.freeze(rt, copies.ptr().slice()[i]);
    }
    return copies.ptr().slice()[0];
}

fn needsCopy(rt: *Runtime, v: Value) bool {
    if (!v.isHeapObject() or object.isMarkedShareable(v) or kind(rt, v) == .always) return false;
    return !(v.isFrozen() and isShareable(rt, v));
}

fn copyable(rt: *Runtime, v: Value) bool {
    return switch (v.header().bits.layout) {
        .object => rt.realClassOf(v) != rt.cBinding,
        .string, .array, .set, .struct_, .range, .exception, .regexp, .match_data => true,
        .hash => !v.cast(hash.RHash).has_default_proc,
        else => false,
    };
}

/// What `primitiveCopy` copies, root first, into `out` when there is one. Returns
/// how many, or null when one of them can't be copied. Never allocates on the
/// heap, and visits in the same order every time on the same graph.
fn collect(rt: *Runtime, root: Value, out: ?*ArrayBuffer) !?usize {
    var stack: std.ArrayList(Value) = .empty;
    defer stack.deinit(rt.mem);
    var seen: std.AutoHashMapUnmanaged(Value, void) = .empty;
    defer seen.deinit(rt.mem);

    var n: usize = 0;
    try stack.append(rt.mem, root);
    while (stack.pop()) |v| {
        if (!needsCopy(rt, v)) continue;
        if ((try seen.getOrPut(rt.mem, v)).found_existing) continue;
        if (!copyable(rt, v)) return null;
        if (out) |o| o.push(rt.heap, v);
        n += 1;
        try pushChildren(rt, v, &stack, .copy);
    }
    return n;
}

fn shallowCopy(rt: *Runtime, src_in: Value, copies: handle.Local(ArrayBuffer), staged: handle.Local(ArrayBuffer)) Error!void {
    const scope = rt.newScope();
    defer scope.release();
    const src = scope.holdRef(src_in);
    const cls = scope.holdRef(rt.realClassOf(src_in));
    const stage = scope.holdRef(Value.qnil);

    const copy = scope.holdRef(switch (src.get().header().bits.layout) {
        .string => try RString.initFrom(rt, src.get(), cls.get()),
        .array => blk: {
            const len = src.get().cast(RArray).len();
            const a = try RArray.init(rt, len, cls.get());
            for (src.get().cast(RArray).slice()) |e| a.cast(RArray).pushPresized(rt.heap, e);
            break :blk a;
        },
        .struct_ => blk: {
            const st = try RStruct.alloc(rt, cls.get());
            const from = src.get().cast(RStruct).values();
            for (st.cast(RStruct).values(), from) |*slot, e| rt.heap.writeRef(st, slot, e);
            break :blk st;
        },
        .range => blk: {
            const r = src.get().cast(RRange);
            break :blk try RRange.init(rt, cls.get(), r.begin, r.end, r.exclude_end);
        },
        .object, .exception => try RClass.classAllocate(rt, cls.get()),
        .regexp => try RRegexp.initFrom(rt, src.get(), cls.get()),
        .match_data => try RMatchData.initFrom(rt, src.get()),
        .hash => blk: {
            const size = src.get().cast(hash.RHash).size();
            stage.set(try ArrayBuffer.init(rt, size * 2 + 1));
            var it = src.get().cast(hash.RHash).iterator();
            while (it.next() catch unreachable) |pair| {
                stage.get().cast(ArrayBuffer).push(rt.heap, pair.key);
                stage.get().cast(ArrayBuffer).push(rt.heap, pair.value);
            }
            const h = try hash.RHash.init(rt, size, cls.get());
            h.cast(hash.RHash).by_identity = src.get().cast(hash.RHash).by_identity;
            rt.heap.writeRef(h, &h.cast(hash.RHash).ifnone, src.get().cast(hash.RHash).ifnone);
            break :blk h;
        },
        .set => blk: {
            const size = src.get().cast(hash.RSet).size();
            stage.set(try ArrayBuffer.init(rt, size + 1));
            var it = src.get().cast(hash.RSet).iterator();
            while (it.next() catch unreachable) |pair| stage.get().cast(ArrayBuffer).push(rt.heap, pair.key);
            const h = try hash.RSet.init(rt, size, cls.get());
            h.cast(hash.RSet).by_identity = src.get().cast(hash.RSet).by_identity;
            break :blk h;
        },
        else => unreachable,
    });
    // Ivars, and an exception's message and backtrace.
    _ = try object.objInitCopy(rt, copy.get(), src.get());
    copies.ptr().push(rt.heap, copy.get());
    staged.ptr().push(rt.heap, stage.get());
}

/// Points every reference in the copies, and in the staged entries, that names
/// a source at that source's copy. Never allocates on the heap.
fn relink(rt: *Runtime, sources: []const Value, copies: []const Value, staged: []const Value) !void {
    var index: std.AutoHashMapUnmanaged(Value, u32) = .empty;
    defer index.deinit(rt.mem);
    try index.ensureTotalCapacity(rt.mem, @intCast(sources.len));
    for (sources, 0..) |v, i| index.putAssumeCapacity(v, @intCast(i));

    const Relinker = struct {
        rt: *Runtime,
        index: *const std.AutoHashMapUnmanaged(Value, u32),
        copies: []const Value,

        fn slots(self: @This(), owner: Value, vs: []Value) void {
            for (vs) |*s| self.slot(owner, s);
        }

        fn slot(self: @This(), owner: Value, s: *Value) void {
            if (!s.isHeapObject()) return;
            const i = self.index.get(s.*) orelse return;
            self.rt.heap.writeRef(owner, s, self.copies[i]);
        }
    };
    const r: Relinker = .{ .rt = rt, .index = &index, .copies = copies };

    for (copies, staged) |c, st| {
        const h = c.header();
        switch (h.shape().layout) {
            .none => {},
            .side_table => {
                var it = h.complexTable().iterator();
                while (it.next()) |e| r.slot(h.fieldSlots()[0], e.value);
            },
            .embedded, .spilled => r.slots(h.fieldsOwner(), h.fieldsBase()[0..rt.shared.shapes.at(h.shape().id).fieldCount()]),
        }
        switch (h.bits.layout) {
            .array => r.slots(c.cast(RArray).buf, c.cast(RArray).slice()),
            .struct_ => r.slots(c, c.cast(RStruct).values()),
            .range => {
                r.slot(c, &c.cast(RRange).begin);
                r.slot(c, &c.cast(RRange).end);
            },
            .exception => {
                const e = c.cast(RException);
                r.slot(c, &e.message);
                r.slot(c, &e.path);
                if (e.cause.isHeapObject()) r.slot(c, &e.cause);
                if (e.backtrace.isArray()) r.slot(c, &e.backtrace);
                if (e.backtrace_locations.isArray()) r.slot(c, &e.backtrace_locations);
            },
            .hash => r.slot(c, &c.cast(hash.RHash).ifnone),
            .match_data => {
                r.slot(c, &c.cast(RMatchData).str);
                r.slot(c, &c.cast(RMatchData).regexp);
            },
            else => {},
        }
        if (!st.isNil()) r.slots(st, st.cast(ArrayBuffer).slice());
    }
}

const testing = std.testing;

test "make_shareable deep-freezes what an object reaches, and shareable? follows it" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\h = {a: [+"x", {b: +"y"}]}
        \\o = Object.new
        \\o.instance_variable_set(:@s, +"s")
        \\S = Struct.new(:a)
        \\st = S.new(+"q")
        \\before = [Ractor.shareable?(h), Ractor.shareable?(["a".freeze].freeze), Ractor.shareable?([+"a"].freeze)]
        \\made = [Ractor.make_shareable(h).equal?(h), Ractor.make_shareable(o), Ractor.make_shareable(st)]
        \\[before, h[:a][1][:b].frozen?, o.instance_variable_get(:@s).frozen?, st.a.frozen?,
        \\ Ractor.shareable?(h), Ractor.shareable?(o), Ractor.shareable?(1), Ractor.shareable?(String),
        \\ (Ractor.make_shareable(Thread.current) rescue $!.class), (Ractor.make_shareable([proc { }]) rescue $!.class)].inspect
    );
    try testing.expectEqualStrings(
        "[[false, true, false], true, true, true, true, true, true, true, Ractor::Error, Ractor::IsolationError]",
        out.cast(@import("string.zig").RString).slice(),
    );
}

test "make_shareable runs an object's own freeze, and refuses one that does not freeze" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\class Counted
        \\  attr_reader :calls
        \\  def initialize = @calls = []
        \\  def freeze
        \\    @calls << :freeze
        \\    super
        \\  end
        \\end
        \\class Stubborn
        \\  def freeze = self
        \\end
        \\c = Counted.new
        \\Ractor.make_shareable([c])
        \\[c.calls, c.frozen?, Ractor.shareable?(c), (Ractor.make_shareable(Stubborn.new) rescue [$!.class, $!.message])].inspect
    );
    try testing.expectEqualStrings(
        "[[:freeze], true, true, [Ractor::Error, \"#freeze does not freeze object correctly\"]]",
        out.cast(@import("string.zig").RString).slice(),
    );
}

test "make_shareable leaves room for object_id in what it freezes" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\h = {}
        \\h.instance_variable_set(:@a, 1)
        \\a = [1]
        \\a.instance_variable_set(:@a, 2)
        \\Ractor.make_shareable([h, a])
        \\[h.frozen?, a.frozen?, h.object_id == h.object_id, a.object_id == a.object_id,
        \\ h.instance_variable_get(:@a), a.instance_variable_get(:@a)].inspect
    );
    try testing.expectEqualStrings(
        "[true, true, true, true, 1, 2]",
        out.cast(@import("string.zig").RString).slice(),
    );
}

test "Ractors racing for a shareable object's first object_id all get the same one" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\class Pt; def initialize(x) = (@x = x); end
        \\kinds = { obj: -> { Pt.new(1) }, str: -> { +"s" }, ary: -> { [1] }, big: -> { 2**100 }, flt: -> { 1.0e300 }, cls: -> { Class.new }, port: -> { Ractor::Port.new }, ractor: -> { Ractor.current } }
        \\kinds.filter_map do |k, mk|
        \\  objs = Ractor.make_shareable(Array.new(500) { mk.() })
        \\  rs = 4.times.map { Ractor.new(objs) { |os| Ractor.receive; os.map(&:object_id) } }
        \\  rs.each { |r| r << :go }
        \\  ids = rs.map(&:value)
        \\  k unless ids.uniq.size == 1 && ids.first == objs.map(&:object_id)
        \\end.inspect
    );
    try testing.expectEqualStrings("[]", out.cast(@import("string.zig").RString).slice());
}

test "at_exit and fork are main-Ractor only" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\err = ->(&b) { Ractor.new(&b).value rescue $!.cause.message }
        \\[
        \\  err.() { at_exit { } }, err.() { at_exit }, err.() { fork { } }, err.() { Process.fork { } },
        \\].inspect
    );
    try testing.expectEqualStrings(
        "[\"can not call at_exit from non-main Ractors\", \"called without a block\", " ++
            "\"can not fork from non-main Ractors\", \"can not fork from non-main Ractors\"]",
        out.cast(@import("string.zig").RString).slice(),
    );
}

test "a method defined with an unshareable Proc runs only in the Ractor that defined it" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\class DmA
        \\  define_method(:f) { :a }
        \\  define_method(:to_s) { "A!" }
        \\end
        \\class DmB < DmA
        \\  def f = super
        \\end
        \\r = Ractor.new do
        \\  err = ->(&b) { b.() rescue $!.message }
        \\  [err.() { DmA.new.f }, err.() { DmB.new.f }, err.() { "#{DmA.new}" },
        \\   err.() { DmA.new.method(:f).call }, Class.new { define_method(:z) { :z } }.new.z]
        \\end
        \\(r.value + [DmB.new.f]).inspect
    );
    const msg = "\"defined with an un-shareable Proc in a different Ractor\"";
    try testing.expectEqualStrings(
        "[" ++ msg ++ ", " ++ msg ++ ", " ++ msg ++ ", " ++ msg ++ ", :z, :a]",
        out.cast(@import("string.zig").RString).slice(),
    );
}

test "make_shareable takes a Proc's outer locals along only when they're shareable and never reassigned" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\t = ->(&b) { b.() rescue $!.message.sub(/0x\h+/, "0x0") }
        \\a = 1
        \\s = +"str"
        \\r = 2
        \\r = 3
        \\w = 4
        \\[
        \\  t.() { pr = Ractor.make_shareable(nil.instance_eval { proc { proc { a + 1 } } }.call); [pr.call, Ractor.shareable?(pr), pr.frozen?] },
        \\  t.() { Ractor.make_shareable(nil.instance_eval { proc { s } }) },
        \\  t.() { Ractor.make_shareable(nil.instance_eval { proc { r } }) },
        \\  t.() { Ractor.make_shareable(nil.instance_eval { proc { w = 2 } }) },
        \\  t.() { Ractor.make_shareable(proc { 1 }).class },
        \\  t.() { Ractor.make_shareable(:upcase.to_proc).call("x") },
        \\  t.() { Ractor.new(Ractor.make_shareable(nil.instance_eval { ->(q) { q + a } })) { |f| f.(1) }.value },
        \\  Ractor.shareable?(nil.instance_eval { proc { 1 } }),
        \\].inspect
    );
    try testing.expectEqualStrings(
        "[[2, true, true], " ++
            "\"cannot make a shareable Proc because it can refer unshareable object \\\"str\\\" from variable 's'\", " ++
            "\"cannot make a shareable Proc because the outer variable 'r' may be reassigned.\", " ++
            "\"can not make a Proc shareable because it accesses outer variables (w).\", " ++
            "\"Proc's self is not shareable: #<Proc:0x0 -e:12>\", \"X\", 2, false]",
        out.cast(@import("string.zig").RString).slice(),
    );
}

test "shareable_proc and shareable_lambda copy the block with a shareable self" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\t = ->(&b) { b.() rescue [$!.class, $!.message] }
        \\a = 1
        \\b = []
        \\o = proc { a }
        \\pr = Ractor.shareable_proc { a + 1 }
        \\l = Ractor.shareable_lambda { |x| x * a }
        \\[
        \\  [Ractor.shareable?(pr), pr.lambda?, pr.call, self.frozen?],
        \\  [Ractor.shareable?(l), l.lambda?, l.call(3)],
        \\  Ractor.new(l) { |f| f.(4) }.value,
        \\  Ractor.shareable_proc(self: 5) { self + a }.call,
        \\  t.() { s = Ractor.shareable_proc(&o); [s.equal?(o), o.frozen?, s.call] },
        \\  Ractor.shareable_lambda(&o).lambda?,
        \\  t.() { Ractor.shareable_proc { b } },
        \\  t.() { Ractor.shareable_proc(self: []) { 1 } },
        \\  t.() { Ractor.shareable_lambda },
        \\].inspect
    );
    try testing.expectEqualStrings(
        "[[true, false, 2, false], [true, true, 3], 4, 6, [false, false, 1], false, " ++
            "[Ractor::IsolationError, \"cannot make a shareable Proc because it can refer unshareable object [] from variable 'b'\"], " ++
            "[Ractor::IsolationError, \"self should be shareable: []\"], " ++
            "[ArgumentError, \"tried to create Proc object without a block\"]]",
        out.cast(@import("string.zig").RString).slice(),
    );
}

test "a method defined with a shareable Proc runs in any Ractor" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\class DmS
        \\  v = 7
        \\  define_method(:f, Ractor.make_shareable(proc { v }))
        \\end
        \\Ractor.new { DmS.new.f }.value.inspect
    );
    try testing.expectEqualStrings("7", out.cast(@import("string.zig").RString).slice());
}

test "Ractor-local storage belongs to the current Ractor" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\Ractor[:a] = 1
        \\Ractor["s"] = 2
        \\other = Ractor.new { Ractor.receive }
        \\c = 0
        \\r = [
        \\  Ractor.main?, Ractor.new { Ractor.main? }.value,
        \\  Ractor[:a], Ractor.current["a"], Ractor[:s], Ractor[:nope], (Ractor[1] rescue $!.class),
        \\  Ractor.new { [Ractor[:a], (Ractor.current[:a] = 9), Ractor[:a]] }.value, Ractor[:a],
        \\  (other[:a] rescue $!.message),
        \\  5.times.map { Thread.new { Ractor.store_if_absent(:t) { c += 1; sleep 0.01; c } } }.map(&:value), c,
        \\  Ractor.store_if_absent(:a), (Ractor.store_if_absent(:nb) rescue $!.message),
        \\]
        \\other << 1
        \\other.join
        \\r.inspect
    );
    try testing.expectEqualStrings(
        "[true, false, 1, 1, 2, nil, TypeError, [nil, 9, 9], 1, \"Cannot get ractor local storage for non-current ractor\", [1, 1, 1, 1, 1], 1, 1, \"no block given\"]",
        out.cast(@import("string.zig").RString).slice(),
    );
}

test "Ractor.new runs its block on another Ractor, and value and join wait for it" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\r = Ractor.new(1, 2) { |a, b| a + b }
        \\me = Ractor.new { self }
        \\named = Ractor.new(name: "worker") { [Ractor.current.name, Ractor.current.equal?(Ractor.main)] }
        \\taken = begin; r.value; r.value; rescue Ractor::Error => e; e.message; end
        \\[r.join.equal?(r), taken, me.value.equal?(me), named.value, named.inspect.sub(/#\d+/, "#N"),
        \\ Ractor.current.equal?(Ractor.main), Ractor.main.inspect, Ractor.count, Ractor.shareable?(r),
        \\ Ractor.new { +"made here" }.value.frozen?, Ractor.new { Thread.new { :inner }.value }.value,
        \\ Ractor.new { Ractor.new { :nested }.value }.value].inspect
    );
    try testing.expectEqualStrings(
        "[true, \"The value was already taken\", true, [\"worker\", false], \"#<Ractor:#N worker -e:3 terminated>\", " ++
            "true, \"#<Ractor:#1 running>\", 1, true, false, :inner, :nested]",
        out.cast(RString).slice(),
    );
}

test "an exception in a Ractor comes back from value and join as a RemoteError" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\r = Ractor.new { raise ArgumentError, "bad" }
        \\a = begin; r.value; rescue Ractor::RemoteError => e; [e.message, e.ractor.equal?(r), e.cause.class, e.cause.message]; end
        \\b = begin; r.join; rescue Ractor::Error => e; e.message; end
        \\j = begin; Ractor.new { raise "j" }.join; rescue Ractor::RemoteError => e; e.cause.message; end
        \\d = begin; Ractor.new { def zz = 1 }.value; rescue Ractor::RemoteError => e; e.cause.class; end
        \\n = begin; Ractor.new(name: 1) { }; rescue TypeError => e; e.message; end
        \\[a, b, j, d, n, (Ractor.new rescue $!.message)].inspect
    );
    try testing.expectEqualStrings(
        "[[\"thrown by remote Ractor.\", true, ArgumentError, \"bad\"], \"The value was already taken\", \"j\", " ++
            "Ractor::IsolationError, \"no implicit conversion of Integer into String\", \"must be called with a block\"]",
        out.cast(RString).slice(),
    );
}

test "Ractor.new rejects a block that reaches outer locals or yields" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\def iso = yield.message rescue $!.message
        \\x = 1
        \\y = 2
        \\def y1 = Ractor.new { yield }
        \\def y2 = (w = 1; Ractor.new { [1].each { yield; w } })
        \\pr = proc { x }
        \\[
        \\  iso { Ractor.new { x } },
        \\  iso { Ractor.new { y = 3 } },
        \\  iso { Ractor.new { [1].map { y + x } } },
        \\  iso { Ractor.new(&pr) },
        \\  iso { y1 { } },
        \\  (y2 { } rescue $!.message),
        \\  Ractor.new { z = 1; [1].each { z += 1 }; z }.value,
        \\  Ractor.new { |a; b| b = 4 }.value,
        \\  Ractor.new(5, &:to_s).value,
        \\].inspect
    );
    try testing.expectEqualStrings(
        "[\"can not isolate a Proc because it accesses outer variables (x).\", " ++
            "\"can not isolate a Proc because it accesses outer variables (y).\", " ++
            "\"can not isolate a Proc because it accesses outer variables (x, y).\", " ++
            "\"can not isolate a Proc because it accesses outer variables (x).\", " ++
            "\"can not isolate a Proc because it uses 'yield'.\", " ++
            "\"can not isolate a Proc because it accesses outer variables (w) and uses 'yield'.\", " ++
            "2, 4, \"5\"]",
        out.cast(RString).slice(),
    );
}

test "Ractor.new copies unshareable arguments, keeping shared and cyclic references" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\class Foo; def initialize = (@a = "x"; @b = [1]); def ab = [@a, @b]; end
        \\class MyA < Array; end
        \\S = Struct.new(:x, :y)
        \\s = +"hi"
        \\cyc = [s, s]; cyc << cyc
        \\h = Hash.new(5); h[[1]] = s
        \\idh = {}.compare_by_identity; idh["k"] = 1
        \\fs = "f".freeze
        \\fa = [+"m"].freeze
        \\e = (raise "boom" rescue $!)
        \\err = ->(v) { Ractor.new(v) { |o| o } rescue $!.message }
        \\[
        \\  Ractor.new(s) { |o| [o, o.frozen?] }.value,
        \\  Ractor.new(cyc) { |o| [o[0].equal?(o[1]), o[2].equal?(o), o[0]] }.value,
        \\  Ractor.new(h) { |o| [o[[1]], o[:none]] }.value,
        \\  Ractor.new(idh) { |o| [o.compare_by_identity?, o.size] }.value,
        \\  Ractor.new(Foo.new) { |o| [o.class, o.ab] }.value,
        \\  Ractor.new(S.new(+"a", [2])) { |o| o.to_a }.value,
        \\  Ractor.new(MyA.new) { |o| o.class }.value,
        \\  Ractor.new(fa) { |o| [o.frozen?, o[0].frozen?] }.value,
        \\  Ractor.new(e) { |o| [o.message, o.backtrace.size > 0] }.value,
        \\  Ractor.new(fs) { |o| o }.value.equal?(fs),
        \\  Ractor.new(s) { |o| o }.value.equal?(s),
        \\  err.(proc { }),
        \\  err.([1, proc { }]),
        \\  err.(Hash.new { }),
        \\].inspect
    );
    try testing.expectEqualStrings(
        "[[\"hi\", false], [true, true, \"hi\"], [\"hi\", 5], [true, 1], [Foo, [\"x\", [1]]], [\"a\", [2]], MyA, " ++
            "[true, false], [\"boom\", true], true, false, \"can not copy Proc object.\", " ++
            "\"can not copy Array object.\", \"can not copy Hash object.\"]",
        out.cast(RString).slice(),
    );
}

test "a Regexp is frozen and shareable; a subclass instance and MatchData are copied" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\lit = /a(b)/
        \\x = 1
        \\interp = /a#{x}/
        \\made = Regexp.new("a(?<n>b)", Regexp::IGNORECASE, timeout: 2)
        \\md = "xAby".match(made)
        \\class MyRe < Regexp; end
        \\sub = MyRe.new("c", Regexp::EXTENDED, timeout: 3)
        \\sub.instance_variable_set(:@a, [1])
        \\submd = "abc".match(sub)
        \\[
        \\  [lit, interp, made].map { |r| [r.frozen?, Ractor.shareable?(r)] },
        \\  Ractor.new(lit) { |o| o }.value.equal?(lit),
        \\  Ractor.new(made) { |o| [o.source, o.options, o.timeout, o.frozen?, o.match?("AB")] }.value,
        \\  Ractor.new(made) { |o| o }.value.equal?(made),
        \\  Ractor.new(md) { |o| [o.pre_match, o[0], o[:n], o.post_match, o.regexp.source, o.begin(1)] }.value,
        \\  Ractor.new([made, md]) { |o| o[1].regexp.equal?(o[0]) }.value,
        \\  [sub.frozen?, Ractor.shareable?(sub)],
        \\  Ractor.new(sub) { |o| [o.class, o.source, o.options, o.timeout, o.frozen?, o.instance_variable_get(:@a)] }.value,
        \\  Ractor.new(sub) { |o| o }.value.equal?(sub),
        \\  Ractor.new([sub, submd]) { |o| [o[1].regexp.equal?(o[0]), o[1][0]] }.value,
        \\].inspect
    );
    try testing.expectEqualStrings(
        "[[[true, true], [true, true], [true, true]], true, [\"a(?<n>b)\", 1, 2.0, true, true], true, " ++
            "[\"x\", \"Ab\", \"b\", \"y\", \"a(?<n>b)\", 2], true, " ++
            "[false, false], [MyRe, \"c\", 2, 3.0, false, [1]], false, [true, \"c\"]]",
        out.cast(RString).slice(),
    );
}

test "ports deliver copies in order, and only their owner receives or closes them" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\port = Ractor::Port.new
        \\s = +"hi"
        \\fs = "f".freeze
        \\port << s << fs << [1, 2]
        \\got = [port.receive, port.receive, port.receive]
        \\rs = 3.times.map { |i| Ractor.new(port, i) { |pt, i| 5.times { |j| pt << [i, j] }; :sent } }
        \\many = 15.times.map { port.receive }
        \\r = Ractor.new { Ractor.receive.upcase }
        \\[
        \\  got, got[0].equal?(s), got[1].equal?(fs),
        \\  many.sort == 3.times.flat_map { |i| 5.times.map { |j| [i, j] } },
        \\  rs.map(&:value),
        \\  r.send(+"x").equal?(r), r.value,
        \\  Ractor.new(port) { |pt| pt.receive rescue $!.message }.value,
        \\  Ractor.new(port) { |pt| pt.close rescue $!.message }.value,
        \\  (port.send(proc { }) rescue $!.message),
        \\  Ractor.shareable?(port), port.frozen?,
        \\].inspect
    );
    try testing.expectEqualStrings(
        "[[\"hi\", \"f\", [1, 2]], false, true, true, [:sent, :sent, :sent], true, \"X\", " ++
            "\"only allowed from the creator Ractor of this port\", " ++
            "\"closing port by other ractors is not allowed\", \"can not copy Proc object.\", true, true]",
        out.cast(RString).slice(),
    );
}

test "a closed port takes no messages and gives up its queue before raising" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\port = Ractor::Port.new
        \\port << :a
        \\before = port.closed?
        \\port.close
        \\dead = Ractor.new { Ractor::Port.new }.value
        \\[
        \\  before, port.closed?, port.receive, (port.receive rescue $!.class),
        \\  (port << 1 rescue $!.message), port.close.equal?(port),
        \\  dead.closed?, (dead << 1 rescue $!.class),
        \\  Ractor.new { Ractor.current.close.equal?(Ractor.current.default_port) }.value,
        \\].inspect
    );
    try testing.expectEqualStrings(
        "[false, true, :a, Ractor::ClosedError, \"The port was already closed\", true, true, Ractor::ClosedError, true]",
        out.cast(RString).slice(),
    );
}

test "receive waits for a send or a close, or returns nil at its timeout" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\a = Ractor::Port.new
        \\Thread.new { sleep 0.01; a << nil }
        \\b = Ractor::Port.new
        \\Thread.new { sleep 0.01; b.close }
        \\r = Ractor.new { sleep 0.01; Ractor.main << :late; :ok }
        \\[
        \\  a.receive, (b.receive rescue $!.class), Ractor.receive, r.value,
        \\  Ractor::Port.new.receive(timeout: 0), Ractor.receive(timeout: 0.01),
        \\  (a.receive(timeout: -1) rescue $!.message),
        \\].inspect
    );
    try testing.expectEqualStrings(
        "[nil, Ractor::ClosedError, :late, :ok, nil, nil, \"time interval must not be negative\"]",
        out.cast(RString).slice(),
    );
}

test "monitor reports how a Ractor ended, and unmonitor stops it" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\port = Ractor::Port.new
        \\ok = Ractor.new { Ractor.receive }
        \\bad = Ractor.new { Ractor.receive; raise "x" }
        \\quiet = Ractor.new { Ractor.receive }
        \\regs = [ok.monitor(port), bad.monitor(port), quiet.monitor(port), quiet.unmonitor(port).equal?(quiet)]
        \\[ok, bad, quiet].each { |r| r << 1 }
        \\ok.join; quiet.join; (bad.join rescue nil)
        \\got = [port.receive, port.receive].sort_by { |r, _| r.equal?(ok) ? 0 : 1 }
        \\[
        \\  regs, got.map { |r, how| [r.equal?(ok) || r.equal?(bad), how] },
        \\  port.receive(timeout: 0), ok.monitor(port), port.receive[1],
        \\  (ok.monitor(1) rescue $!.class),
        \\].inspect
    );
    try testing.expectEqualStrings(
        "[[true, true, true, true], [[true, :exited], [true, :aborted]], nil, false, :exited, TypeError]",
        out.cast(RString).slice(),
    );
}

test "Ractor.select returns the first port with a message or Ractor that ended" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\a, b = Ractor::Port.new, Ractor::Port.new
        \\b << :two
        \\rs = 3.times.map { |i| Ractor.new(i) { |i| i * 10 } }
        \\vals = []
        \\until rs.empty?
        \\  r, v = Ractor.select(*rs)
        \\  rs.delete(r)
        \\  vals << v
        \\end
        \\c = Ractor::Port.new
        \\w = Ractor.new(c) { |pt| pt << :hey; :done }
        \\first = Ractor.select(c, w)
        \\closed = Ractor::Port.new
        \\closed.close
        \\[
        \\  Ractor.select(a, b) == [b, :two], vals.sort, first == [c, :hey], Ractor.select(w, a) == [w, :done],
        \\  Ractor.select(a, timeout: 0.01), Ractor.select(Ractor.new { Ractor.receive }, timeout: 0),
        \\  (Ractor.select(a, closed) rescue $!.class),
        \\  (Ractor.select(Ractor.new { raise "boom" }) rescue $!.cause.message),
        \\  (Ractor.select rescue $!.message), (Ractor.select(1) rescue $!.message),
        \\].inspect
    );
    try testing.expectEqualStrings(
        "[true, [0, 10, 20], true, true, nil, nil, Ractor::ClosedError, \"boom\", " ++
            "\"specify at least one Ractor::Port or Ractor\", \"should be Ractor::Port or Ractor\"]",
        out.cast(RString).slice(),
    );
}

test "another Ractor's class ivars and globals are readable only when shareable" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\class C
        \\  @iv = +"s"
        \\  @fz = "f".freeze
        \\  class << self; attr_reader :iv; end
        \\  def self.raw = @iv
        \\  def self.fz = @fz
        \\  def self.guarded = (begin; @iv; rescue => e; e.class; end)
        \\end
        \\module M; @m = [1]; def self.m = @m; end
        \\S = Struct.new(:a)
        \\$g = 1
        \\err = ->(&b) { Ractor.new(&b).value rescue $!.cause.message }
        \\[
        \\  err.() { C.raw }, err.() { C.iv }, err.() { C.instance_variable_get(:@iv) }, err.() { M.m },
        \\  Ractor.new { C.fz }.value, Ractor.new { C.guarded }.value, Ractor.new { S.new(1).a }.value,
        \\  Ractor.new { k = Class.new { @d = +"d"; def self.d = @d }; k.d }.value,
        \\  Ractor.new { defined?($g) rescue $!.class }.value, Ractor.new { defined?($stdout) }.value,
        \\  Ractor.new { begin; $g; :kept; rescue => e; e.class; end }.value, Ractor.new { $stdout; [$stdout.class, $/] }.value,
        \\  C.raw,
        \\].inspect
    );
    const msg = "can not get unshareable values from instance variables of classes/modules created by another Ractor";
    try testing.expectEqualStrings(
        "[\"" ++ msg ++ " (@iv from C)\", \"" ++ msg ++ " (@iv from C)\", \"" ++ msg ++ " (@iv from C)\", \"" ++
            msg ++ " (@m from M)\", \"f\", Ractor::IsolationError, 1, \"d\", Ractor::IsolationError, \"global-variable\", Ractor::IsolationError, [IO, \"\\n\"], \"s\"]",
        out.cast(RString).slice(),
    );
}

test "Ractors collect while others are being made" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\rs = 8.times.map do |i|
        \\  Ractor.new(i) do |n|
        \\    acc = []
        \\    300.times { |j| GC.start if j % 50 == 0; acc << "x#{j}" * 4 }
        \\    [n, acc.size]
        \\  end
        \\end
        \\here = 2000.times.map { |i| [i.to_s] }.size
        \\[rs.map(&:value), here, Ractor.count].inspect
    );
    try testing.expectEqualStrings(
        "[[[0, 300], [1, 300], [2, 300], [3, 300], [4, 300], [5, 300], [6, 300], [7, 300]], 2000, 1]",
        out.cast(RString).slice(),
    );
}

test "teardown terminates a Ractor that is still running, running its ensure" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    _ = try proc.evalString(mem,
        \\$r = Ractor.new { begin; sleep; ensure; Ractor.make_shareable(:ensured); end }
        \\Ractor.new($r) { |r| r.value }
    );
}

test "teardown re-signals a Ractor whose ensure block parks" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    _ = try proc.evalString(mem,
        \\$r = Ractor.new { begin; sleep; ensure; Ractor.receive; end }
    );
}

test "require and autoload from another Ractor run on a new thread of the main Ractor" {
    const mem = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", mem);
    defer mem.free(root);

    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const src = try std.fmt.allocPrint(mem,
        \\File.write("{0s}/lib_a.rb", "class LibA; def self.hi = :hi; end; $on_main = Ractor.main? && Thread.current != Thread.main")
        \\File.write("{0s}/lib_err.rb", "raise ArgumentError, 'boom'")
        \\File.write("{0s}/lib_auto.rb", "module AutoMod; VALUE = 42; end")
        \\$LOAD_PATH.unshift "{0s}"
        \\autoload :AutoMod, "{0s}/lib_auto.rb"
        \\r = Ractor.new do
        \\  out = [require("lib_a"), require("lib_a"), LibA.hi]
        \\  out << (begin; require "lib_err"; rescue => e; [e.class, e.message]; end)
        \\  out << (begin; require "nope"; rescue LoadError => e; [e.class, e.path]; end)
        \\  out << AutoMod::VALUE
        \\end
        \\(r.value << $on_main << Object.autoload?(:AutoMod)).inspect
    , .{root});
    defer mem.free(src);
    try testing.expectEqualStrings(
        "[true, false, :hi, [ArgumentError, \"boom\"], [LoadError, \"nope\"], 42, true, nil]",
        (try proc.evalString(mem, src)).cast(RString).slice(),
    );
}

test "a singleton class follows its attached module's owner, or main for a shareable object" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\module MainMod; end
        \\r = Ractor.new do
        \\  err = ->(&b) { b.() rescue [$!.class, $!.message.sub(/:0x\h+/, ":0x0")] }
        \\  own_mod = Module.new
        \\  def own_mod.ok = :own
        \\  [
        \\    err.() { def MainMod.x = 1 },
        \\    err.() { def Enumerable.x = 1 },
        \\    err.() { Ractor.main.define_singleton_method(:zzz) { :sub } },
        \\    err.() { Ractor.current.define_singleton_method(:zzz) { :sub } },
        \\    own_mod.ok,
        \\  ]
        \\end
        \\def MainMod.from_main = :main_mod
        \\Ractor.main.define_singleton_method(:zzz) { :main_ractor }
        \\[r.value, MainMod.from_main, Ractor.main.zzz].inspect
    );
    try testing.expectEqualStrings(
        "[[[Ractor::IsolationError, \"can not modify MainMod because it is created by another Ractor\"], " ++
            "[Ractor::IsolationError, \"can not modify Enumerable because it is created by another Ractor\"], " ++
            "[Ractor::IsolationError, \"can not modify #<Ractor:0x0> because it is created by another Ractor\"], " ++
            "[Ractor::IsolationError, \"can not modify #<Ractor:0x0> because it is created by another Ractor\"], :own], " ++
            ":main_mod, :main_ractor]",
        out.cast(RString).slice(),
    );
}

test "unfrozen shareable objects refuse instance variable writes from any Ractor" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\err = ->(&b) { b.() rescue [$!.class, $!.message] }
        \\[
        \\  err.() { ENV.instance_variable_set(:@a, 1) },
        \\  err.() { Ractor.main.instance_variable_set(:@a, 1) },
        \\  Ractor.new {
        \\    [
        \\      (ENV.instance_variable_set(:@a, [1]) rescue [$!.class, $!.message]),
        \\      (Ractor.current.instance_variable_set(:@a, 1) rescue [$!.class, $!.message]),
        \\    ]
        \\  }.value,
        \\  ENV.instance_variable_get(:@a),
        \\  Ractor.main.instance_variable_get(:@a),
        \\].inspect
    );
    try testing.expectEqualStrings(
        "[[Ractor::IsolationError, \"can't modify instance variables of a shareable Object\"], " ++
            "[Ractor::IsolationError, \"can't modify instance variables of a shareable Ractor\"], " ++
            "[[Ractor::IsolationError, \"can't modify instance variables of a shareable Object\"], " ++
            "[Ractor::IsolationError, \"can't modify instance variables of a shareable Ractor\"]], nil, nil]",
        out.cast(RString).slice(),
    );
}

test "make_shareable freezes a Proc's instance variables and reserves its object_id, while Ractor.new rejects a Proc with ivars" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\pr = nil.instance_eval { proc { 1 } }
        \\pr.instance_variable_set(:@a, [+"str"])
        \\Ractor.make_shareable(pr)
        \\
        \\bad = nil.instance_eval { proc { 1 } }
        \\bad.instance_variable_set(:@t, Thread.current)
        \\bad_err = (Ractor.make_shareable(bad) rescue $!.class)
        \\
        \\with_iv = proc { 1 }
        \\with_iv.instance_variable_set(:@x, 1)
        \\iso_err1 = (Ractor.new(&with_iv) rescue $!.message)
        \\with_iv.freeze
        \\iso_err2 = (Ractor.new(&with_iv) rescue $!.message)
        \\[
        \\  Ractor.shareable?(pr),
        \\  pr.instance_variable_get(:@a).frozen?,
        \\  pr.instance_variable_get(:@a).first.frozen?,
        \\  Ractor.shareable?(pr.instance_variable_get(:@a)),
        \\  pr.object_id == Ractor.new(pr) { |p| p.object_id }.value,
        \\  bad_err,
        \\  Ractor.shareable?(bad),
        \\  iso_err1,
        \\  iso_err2,
        \\].inspect
    );
    try testing.expectEqualStrings(
        "[true, true, true, true, true, Ractor::Error, false, " ++
            "\"can not isolate a Proc because it has instance variables\", " ++
            "\"can not isolate a Proc because it has instance variables\"]",
        out.cast(RString).slice(),
    );
}

test "refine and autoload require ownership of the receiver module" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\module MainMod; end
        \\Object.autoload(:AlreadyAutoloaded, "./legit.rb")
        \\r = Ractor.new do
        \\  err = ->(&b) { b.() rescue [$!.class, $!.message] }
        \\  own = Module.new
        \\  own.module_eval { refine(String) { def z = :refined } }
        \\  own.autoload(:OwnAuto, "./own.rb")
        \\  [
        \\    err.() { MainMod.module_eval { refine(String) { def z = 1 } } },
        \\    err.() { Object.autoload(:NewAuto, "./evil.rb") },
        \\    err.() { Object.autoload(:AlreadyAutoloaded, "./evil.rb") },
        \\    own.autoload?(:OwnAuto),
        \\  ]
        \\end
        \\[r.value, Object.autoload?(:AlreadyAutoloaded), MainMod.refinements].inspect
    );
    try testing.expectEqualStrings(
        "[[[Ractor::IsolationError, \"can not modify MainMod because it is created by another Ractor\"], " ++
            "[Ractor::IsolationError, \"can not modify Object because it is created by another Ractor\"], " ++
            "[Ractor::IsolationError, \"can not modify Object because it is created by another Ractor\"], " ++
            "\"./own.rb\"], \"./legit.rb\", []]",
        out.cast(RString).slice(),
    );
}

test "exiting a Ractor terminates its remaining threads, running their ensures" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\port = Ractor::Port.new
        \\t = Ractor.new(port) do |pt|
        \\  m = Thread::Mutex.new
        \\  m.lock
        \\  th = Thread.new do
        \\    begin
        \\      pt << :started
        \\      sleep
        \\    ensure
        \\      m.synchronize { pt << :ensured }
        \\    end
        \\  end
        \\  Thread.pass until th.stop?
        \\  th
        \\end.value
        \\[port.receive, port.receive, t.status, t.alive?, t.value, t.join.equal?(t), t.kill.equal?(t)].inspect
    );
    try testing.expectEqualStrings(
        "[:started, :ensured, false, false, nil, true, true]",
        out.cast(RString).slice(),
    );
}

test "Ractors racing coderange caching with object_id on shared strings do not clobber header bits" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\strs = Ractor.make_shareable(Array.new(1000) { |i| i.even? ? +"ascii_#{i}" : +"utf8_\u{3042}_#{i}" })
        \\r1 = Ractor.new(strs) { |ss| Ractor.receive; ss.map(&:ascii_only?) }
        \\r2 = Ractor.new(strs) { |ss| Ractor.receive; ss.map(&:object_id) }
        \\r3 = Ractor.new(strs) { |ss| Ractor.receive; ss.map(&:object_id) }
        \\[r1, r2, r3].each { |r| r << :go }
        \\a = r1.value
        \\ids1 = r2.value
        \\ids2 = r3.value
        \\[a == Array.new(1000) { |i| i.even? }, ids1 == ids2, ids1 == strs.map(&:object_id)].inspect
    );
    try testing.expectEqualStrings(
        "[true, true, true]",
        out.cast(RString).slice(),
    );
}

test "shared Regexps compile alt encoding lock-free without mutating across Ractors" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\res = Ractor.make_shareable(Array.new(100) { /[[:alpha:]]+/ })
        \\r1 = Ractor.new(res) { |arr| Ractor.receive; arr.map { |re| re.match?("123é") } }
        \\r2 = Ractor.new(res) { |arr| Ractor.receive; arr.map { |re| re.match?("123\xe9".b) } }
        \\r3 = Ractor.new(res) { |arr| Ractor.receive; arr.map { |re| re.match?("abc") } }
        \\[r1, r2, r3].each { |r| r << :go }
        \\[r1.value.all?, r2.value.none?, r3.value.all?].inspect
    );
    try testing.expectEqualStrings(
        "[true, true, true]",
        out.cast(RString).slice(),
    );
}
