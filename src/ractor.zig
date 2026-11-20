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
const RMethod = @import("method.zig").RMethod;
const RBlock = @import("method.zig").RBlock;
const RISeq = @import("iseq.zig").RISeq;
const SymbolId = @import("symbol.zig").SymbolId;
const RString = @import("string.zig").RString;
const ObjectHeader = object.ObjectHeader;
const Scheduler = @import("scheduler.zig").Scheduler;
const line_program = @import("line_program.zig");

pub fn initialize(rt: *Runtime) !void {
    rt.cRactor = try rt.defineClass("Ractor", rt.cObject);
    try rt.undefAllocFunc(rt.cRactor);
    rt.eRactorError = try rt.defineClassUnder(rt.cRactor, "Error", rt.eRuntimeError);
    rt.eRactorIsolationError = try rt.defineClassUnder(rt.cRactor, "IsolationError", rt.eRactorError);

    const state = try rt.mem.create(State);
    state.* = .{ .rt = rt };
    try rt.shared.addRactorState(rt, state);
    rt.shared.main_ractor = state;
    rt.ractor_obj = try RRactor.init(rt, state);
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

    fn init(rt: *Runtime, state: *State) !Value {
        const words = try rt.heap.allocCell(@sizeOf(RRactor));
        const r: *RRactor = @ptrCast(words.ptr);
        r.* = .{ .header = .{ .bits = .{ .layout = .ractor }, .class = rt.cRactor }, .state = state };
        return Value.fromHeapPtr(r);
    }
};

/// `Primitive.rb_ractor_new(block, args, name)`: start `block` on a new Ractor with
/// `args`, which are shareable.
/// `isolate` is false for a Symbol or Method proc, which runs as it is.
pub fn primitiveNew(rt: *Runtime, body: Value, args: Value, name: Value, isolate: Value) Error!Value {
    if (isolate.isTruthy()) try checkIsolated(rt, body.cast(RBlock).iseq.cast(RISeq));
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
    rt.heap.writeRef(r.get(), &r.get().cast(RRactor).name, n.get());
    rt.heap.writeRef(r.get(), &r.get().cast(RRactor).location, loc.get());
    rt.heap.writeRef(r.get(), &r.get().cast(RRactor).args, a.get());

    // An isolated block keeps nothing of the frames it was made in but its
    // lexical scope and method.
    const src = b.get().cast(RBlock);
    const outer_block = if (isolate.isTruthy()) Value.qnil else src.block;
    const ep = if (isolate.isTruthy()) Value.qnil else src.ep;
    const run = scope.holdRef(try RBlock.init(rt, src.header.class, src.iseq, src.cref, r.get(), outer_block, ep));
    run.get().cast(RBlock).header.bits.payload = b.get().cast(RBlock).header.bits.payload;
    rt.heap.writeRef(run.get(), &run.get().cast(RBlock).home, b.get().cast(RBlock).home);
    rt.heap.writeRef(r.get(), &r.get().cast(RRactor).body, run.get());

    const child = Runtime.initRactor(rt) catch return error.OutOfMemory;
    child.ractor_obj = r.get();
    state.rt = child;
    state.thread = std.Thread.spawn(.{}, ractorMain, .{child}) catch {
        rt.shared.barrier.unpark(child);
        rt.shared.retireRactor(child);
        return rt.raiseWith(rt.eRactorError, "can not create a thread for the Ractor");
    };
    return r.get();
}

/// Raises unless the block's code reaches nothing outside itself: no outer local
/// and no `yield` to the method's block.
fn checkIsolated(rt: *Runtime, iseq: *RISeq) Error!void {
    var names: std.ArrayList(SymbolId) = .empty;
    defer names.deinit(rt.mem);
    var yields = false;
    for (iseq.outerIds()) |id| {
        if (std.mem.eql(u8, rt.id2name(id), "yield")) yields = true else try names.append(rt.mem, id);
    }
    if (names.items.len == 0) {
        if (yields) return rt.raiseWith(rt.eRactorIsolationError, "can not isolate a Proc because it uses 'yield'.");
        return;
    }
    std.mem.sortUnstable(SymbolId, names.items, {}, struct {
        fn lt(_: void, a: SymbolId, b: SymbolId) bool {
            return @intFromEnum(a) < @intFromEnum(b);
        }
    }.lt);
    var msg: std.Io.Writer.Allocating = .init(rt.mem);
    defer msg.deinit();
    const w = &msg.writer;
    w.writeAll("can not isolate a Proc because it accesses outer variables (") catch return error.OutOfMemory;
    for (names.items, 0..) |id, i| {
        if (i > 0) w.writeAll(", ") catch return error.OutOfMemory;
        w.writeAll(rt.id2name(id)) catch return error.OutOfMemory;
    }
    w.writeAll(if (yields) ") and uses 'yield'." else ").") catch return error.OutOfMemory;
    return rt.raiseWith(rt.eRactorIsolationError, msg.written());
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
    r.body = Value.qnil;
    r.args = Value.qnil;
    rt.shared.retireRactor(rt);

    // No longer in the barrier, so nothing below may touch the heap.
    state.mutex.lockUncancelable(rt.io);
    state.terminated = true;
    var waiters = state.waiters;
    state.waiters = .empty;
    state.mutex.unlock(rt.io);
    defer waiters.deinit(rt.mem);
    for (waiters.items) |w| w.sched.postRemoteWake(w.key);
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
        rt.scheduler.parkRemote(key);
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
pub fn isShareable(rt: *Runtime, v: Value) bool {
    if (!v.isHeapObject() or object.isMarkedShareable(v)) return true;
    return switch (walk(rt, v, .check) catch return false) {
        .done => true,
        .unshareable, .needs_freeze => false,
    };
}

const Mode = enum { check, make };

const Outcome = union(enum) {
    done,
    unshareable: Value,
    /// Not frozen, and only Ruby can freeze it: its class has a `freeze` of its own,
    /// or freezing has to allocate room for `object_id`.
    needs_freeze: Value,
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
        switch (kind(v)) {
            .always => continue,
            .never => return .{ .unshareable = v },
            .frozen => {},
        }
        if ((try seen.getOrPut(rt.mem, v)).found_existing) continue;
        if (!v.isFrozen()) switch (mode) {
            .check => return .{ .unshareable = v },
            .make => {
                if (!hasPlainFreeze(rt, v) or !object.hasObjectIdRoom(rt, v)) return .{ .needs_freeze = v };
                v.freeze();
            },
        };
        try pushChildren(rt, v, &stack);
    }

    var it = seen.keyIterator();
    while (it.next()) |v| object.markShareable(v.*);
    return .done;
}

const Kind = enum { always, never, frozen };

fn kind(v: Value) Kind {
    return switch (v.header().bits.layout) {
        .class, .module, .iclass, .ractor => .always,
        // Procs need isolating first.
        .io, .data, .thread, .fiber, .bound_method, .block => .never,
        // Never a Ruby-visible object, so never reached from one by `pushChildren`.
        .array_buffer, .id_table, .st_hash, .fields, .weak_list, .method, .method_def, .iseq, .call_info, .cref, .ivar_type, .method_type => .never,
        .string, .array, .hash, .set, .object, .exception, .range, .regexp, .match_data, .bignum, .float, .struct_ => .frozen,
    };
}

/// Freezing it natively is what its `freeze` would do.
fn hasPlainFreeze(rt: *Runtime, v: Value) bool {
    const m = rt.findMethod(v, rt.id_freeze) orelse return false;
    return m.cast(RMethod).owner == rt.mKernel;
}

fn pushChildren(rt: *Runtime, v: Value, stack: *std.ArrayList(Value)) !void {
    const h = v.header();
    switch (h.shape().layout) {
        .none, .side_table => {},
        .embedded, .spilled => {
            const n = rt.shared.shapes.at(h.shape().id).field_count;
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
            if (e.backtrace.isHeapObject()) try stack.appendSlice(rt.mem, e.backtrace.cast(ArrayBuffer).slice());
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

const testing = std.testing;

test "make_shareable deep-freezes what an object reaches, and shareable? follows it" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const out = try proc.evalString(mem,
        \\h = {a: ["x", {b: "y"}]}
        \\o = Object.new
        \\o.instance_variable_set(:@s, "s")
        \\S = Struct.new(:a)
        \\st = S.new("q")
        \\before = [Ractor.shareable?(h), Ractor.shareable?(["a".freeze].freeze), Ractor.shareable?(["a"].freeze)]
        \\made = [Ractor.make_shareable(h).equal?(h), Ractor.make_shareable(o), Ractor.make_shareable(st)]
        \\[before, h[:a][1][:b].frozen?, o.instance_variable_get(:@s).frozen?, st.a.frozen?,
        \\ Ractor.shareable?(h), Ractor.shareable?(o), Ractor.shareable?(1), Ractor.shareable?(String),
        \\ (Ractor.make_shareable(Thread.current) rescue $!.class), (Ractor.make_shareable([proc { }]) rescue $!.class)].inspect
    );
    try testing.expectEqualStrings(
        "[[false, true, false], true, true, true, true, true, true, true, Ractor::Error, Ractor::Error]",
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
        \\ Ractor.new { "made here" }.value.frozen?, Ractor.new { Thread.new { :inner }.value }.value,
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
