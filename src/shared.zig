const std = @import("std");
const Value = @import("value.zig").Value;
const symbol = @import("symbol.zig");
const ShapeTree = @import("shape.zig").ShapeTree;
const HandlePool = @import("capi/handle_pool.zig").HandlePool;
const bridge = @import("capi/bridge.zig");
const signal = @import("signal.zig");
const Profiler = @import("profiler.zig").Profiler;
const Gc = @import("gc.zig").Gc;
const Barrier = @import("barrier.zig").Barrier;
const Runtime = @import("runtime.zig").Runtime;
const VM = @import("backends/vm/interpreter.zig").VM;
const RactorState = @import("ractor.zig").State;
const embedded = @import("embedded.zig");

pub const Shared = struct {
    gc: *Gc,
    barrier: Barrier = .{},
    /// Every live Ractor's `Runtime`, the main one first. Changed under `barrier.mutex`.
    ractors: std.ArrayList(*Runtime) = .empty,
    /// Ractors that terminated, kept until teardown: finalizers can still hand their
    /// fiber stacks back. Under `barrier.mutex`, with room for every Ractor made.
    finished: std.ArrayList(*Runtime) = .empty,
    /// Every Ractor ever made. Under `barrier.mutex`.
    ractor_states: std.ArrayList(*RactorState) = .empty,
    main_ractor: ?*RactorState = null,

    symbols: symbol.SymbolTable = .{ .preset = &symbol.builtin_preset },
    sym_fast: symbol.SymbolFastLut = .{},
    shapes: ShapeTree,
    // A `WeakList` of the classes used in the shape tree.
    bound_type_classes: Value = Value.absent,
    /// The `FstringTable`, made on first intern.
    fstrings: Value = Value.absent,
    /// Held to add to `fstrings`. Readers take no lock.
    fstring_lock: std.Io.Mutex = .init,

    /// The process-wide active profiler, if any (only one profiler may run at a
    /// time because `sampler.gc_log` and signal delivery are process-global).
    /// Hot paths read `rt.profiler` instead so unprofiled Ractors never touch it.
    profiler: std.atomic.Value(?*Profiler) = .init(null),

    /// A copy of the environment captured at boot and exposed through `ENV`.
    environ_map: std.process.Environ.Map = undefined,
    environ_initialized: bool = false,
    coverage: @import("coverage.zig").Coverage = .{},
    /// Guards `environ_map`, which any Ractor may read or change. Take it with
    /// `Runtime.lockEnv`.
    env_lock: std.Io.Mutex = .init,

    /// `Regexp.timeout` in nanoseconds, 0 for none. Only main writes it.
    regexp_timeout_ns: std.atomic.Value(u64) = .init(0),

    /// Encoders the transcoders rebuilt on first use.
    transcoders: @import("transcode.zig").Context = .{},

    default_external_encoding: Value = Value.absent,
    default_internal_encoding: Value = Value.qnil,

    end_procs: Value = Value.qnil,
    trap_handlers: Value = Value.qnil,
    signals: signal.State = .{},
    /// Held to change `trap_handlers` or `signals`, which any Ractor may `trap`.
    /// Main reads them without it. Take it with `Runtime.lockTraps`.
    trap_lock: std.Io.Mutex = .init,

    global_variables: Value = Value.absent,
    /// Built-in and `alias $new $old` global aliases: `IdTable` mapping `new_id -> Value.fromSymbolId(target_id)`.
    global_aliases: Value = Value.absent,

    next_object_id: std.atomic.Value(u64) = .init(1),
    next_type_id: std.atomic.Value(u32) = .init(1),
    /// Held to change a superclass chain or a `subclasses`/`includers` list: an
    /// include can splice into classes other Ractors own. Readers take no lock.
    hierarchy: @import("barrier.zig").RecursiveLock = .{},
    /// The main Ractor is 0.
    next_ractor_id: std.atomic.Value(u32) = .init(1),

    c_handles: HandlePool,
    lazy_builtins: embedded.Archive = .{},
    embedded: embedded.Archive = .{},
    /// Original builtin methods and constants saved when user code shadows them,
    /// as `[owner, sym, original]` triples in immutable `ArrayBuffer`s. Lets lazy
    /// builtins link to the same builtins as eager ones.
    shadowed_builtin_methods: Value = Value.qnil,
    shadowed_builtin_consts: Value = Value.qnil,
    lib_prefix: ?[]u8 = null,

    /// Takes ownership of `gc`.
    pub fn init(mem: std.mem.Allocator, gc: *Gc) !*Shared {
        const self = try mem.create(Shared);
        errdefer mem.destroy(self);
        self.* = .{
            .gc = gc,
            .shapes = try ShapeTree.init(),
            .c_handles = HandlePool.init(mem),
        };
        return self;
    }

    /// Atomic: `Encoding.default_external=` may run on any Ractor.
    pub fn defaultExternal(self: *const Shared) Value {
        return @atomicLoad(Value, &self.default_external_encoding, .acquire);
    }

    pub fn setDefaultExternal(self: *Shared, enc: Value) void {
        @atomicStore(Value, &self.default_external_encoding, enc, .release);
    }

    pub fn defaultInternal(self: *const Shared) Value {
        return @atomicLoad(Value, &self.default_internal_encoding, .acquire);
    }

    pub fn setDefaultInternal(self: *Shared, enc: Value) void {
        @atomicStore(Value, &self.default_internal_encoding, enc, .release);
    }

    /// Visits every `Value` field as a slot.
    pub fn forEachValueField(self: *Shared, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        const info = @typeInfo(Shared).@"struct";
        inline for (info.field_names, info.field_types) |name, FieldType| {
            if (FieldType == Value) {
                const slot = &@field(self, name);
                if (slot.isHeapObject()) visit(ctx, slot);
            }
        }
    }

    /// The GC's root source: every Ractor's threads and fields, then this struct's.
    pub fn forEachRoot(self: *Shared, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        self.forEachRootWithKind(true, ctx, visit);
    }

    pub fn forEachRootWithKind(self: *Shared, major: bool, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        const is_compact_forward = comptime blk: {
            const T = @TypeOf(ctx);
            break :blk @typeInfo(T) == .pointer and @hasField(std.meta.Child(T), "forwards");
        };

        if (!is_compact_forward) {
            bridge.setMarkPool(&self.c_handles);
            // Only clear C-handle marks and rescan C stacks on a full-heap (major)
            // collection: on a nursery collection, mature `RData` cells are not
            // rescanned, and every active handle already carries `FLAG_MARKED`.
            if (major) {
                self.c_handles.clearMarks();
                for (self.ractors.items) |rt| {
                    var it = rt.scheduler.iterator();
                    while (it.next()) |t| VM.scanThreadCStack(rt, t);
                }
            }
        }

        for (self.ractors.items) |rt| {
            var it = rt.scheduler.iterator();
            while (it.next()) |t| t.scanRoots(ctx, visit);
            rt.forEachRoot(ctx, visit);
        }
        self.forEachValueField(ctx, visit);
        self.symbols.forEachRoot(ctx, visit);
        self.sym_fast.forEachRoot(ctx, visit);
        self.coverage.forEachRoot(ctx, visit);
        self.c_handles.forEachRoot(ctx, visit, if (is_compact_forward) null else self.gc);
    }

    pub fn afterCollect(self: *Shared, _: bool) void {
        self.c_handles.afterCollect();
    }

    /// With `parent`, `rt` copies it first, here where no collection can be moving it.
    pub fn addRactor(self: *Shared, rt: *Runtime, parent: ?*Runtime) !void {
        self.barrier.mutex.lockUncancelable(rt.io);
        defer self.barrier.mutex.unlock(rt.io);
        while (self.barrier.stopped) self.barrier.cond.waitUncancelable(rt.io, &self.barrier.mutex);
        try self.ractors.ensureUnusedCapacity(rt.mem, 1);
        if (parent) |p| rt.inherit(p);
        self.ractors.appendAssumeCapacity(rt);
        rt.parked = .running;
        self.barrier.running += 1;
        rt.heap.bindMutator();
    }

    pub fn removeRactor(self: *Shared, rt: *Runtime) void {
        self.barrier.mutex.lockUncancelable(rt.io);
        defer self.barrier.mutex.unlock(rt.io);
        if (rt.parked == .running) {
            self.barrier.waitOutStop(rt);
        } else {
            while (self.barrier.stopped) self.barrier.cond.waitUncancelable(rt.io, &self.barrier.mutex);
        }
        if (rt.heap.mutator != null) self.gc.destroyMutator(rt.heap);
        for (self.ractors.items, 0..) |r, i| {
            if (r == rt) {
                _ = self.ractors.orderedRemove(i);
                break;
            }
        }
        if (rt.parked == .running) {
            rt.parked = .scheduler;
            self.barrier.running -= 1;
        }
        self.barrier.cond.broadcast(rt.io);
    }

    pub fn addRactorState(self: *Shared, rt: *Runtime, state: *RactorState) !void {
        self.barrier.mutex.lockUncancelable(rt.io);
        defer self.barrier.mutex.unlock(rt.io);
        try self.finished.ensureTotalCapacity(rt.mem, self.ractor_states.items.len + 1);
        try self.ractor_states.append(rt.mem, state);
    }

    /// `rt`'s Ractor terminated: wait out any active stop-the-world pause, destroy
    /// its mutator outside the pause, unlink it from `ractors`, and move it to
    /// `finished`. `caller` is the running Ractor calling this (`rt` on normal
    /// exit, or its parent on thread-spawn failure). `rt` must not touch the heap
    /// after.
    pub fn retireRactor(self: *Shared, caller: *Runtime, rt: *Runtime) void {
        self.barrier.mutex.lockUncancelable(caller.io);
        defer self.barrier.mutex.unlock(caller.io);
        std.debug.assert(caller.parked == .running);
        self.barrier.waitOutStop(caller);
        if (rt.heap.mutator != null) self.gc.destroyMutator(rt.heap);
        for (self.ractors.items, 0..) |r, i| {
            if (r == rt) {
                _ = self.ractors.orderedRemove(i);
                break;
            }
        }
        if (rt.parked == .running) {
            rt.parked = .scheduler;
            self.barrier.running -= 1;
        }
        self.finished.appendAssumeCapacity(rt);
        self.barrier.cond.broadcast(caller.io);
    }

    fn isLiveRactor(self: *const Shared, rt: *const Runtime) bool {
        for (self.ractors.items) |r| {
            if (r == rt) return true;
        }
        return false;
    }

    /// Terminate the Ractors still running and wait for them, with `main` parked so
    /// they can collect on the way out.
    fn joinRactors(self: *Shared, main: *Runtime) void {
        const park = main.parked == .running;
        if (park) self.barrier.park(main, .{ .fiber = @frameAddress() });
        defer if (park) self.barrier.unpark(main);
        var i: usize = 0;
        while (true) : (i += 1) {
            const state = blk: {
                self.barrier.mutex.lockUncancelable(main.io);
                defer self.barrier.mutex.unlock(main.io);
                if (i == self.ractor_states.items.len) return;
                break :blk self.ractor_states.items[i];
            };
            if (state.thread) |t| {
                state.rt.requestTerminate();
                while (true) {
                    const timed_out = blk: {
                        self.barrier.mutex.lockUncancelable(main.io);
                        defer self.barrier.mutex.unlock(main.io);
                        if (!self.isLiveRactor(state.rt)) break;
                        self.barrier.cond.waitTimeout(main.io, &self.barrier.mutex, .{
                            .duration = .{ .raw = .fromMilliseconds(20), .clock = .awake },
                        }) catch |err| switch (err) {
                            error.Timeout => break :blk true,
                            error.Canceled => break :blk false,
                        };
                        break :blk false;
                    };
                    if (timed_out) state.rt.requestTerminate();
                }
                t.join();
            }
        }
    }

    /// Tears down every Ractor along with the heap.
    pub fn deinit(self: *Shared, mem: std.mem.Allocator) void {
        if (self.ractors.items.len > 0) self.joinRactors(self.ractors.items[0]);
        if (self.profiler.load(.acquire)) |p| {
            p.stop();
            if (p.owner == .ruby) p.deinit();
        }
        for (self.ractors.items) |rt| signal.release(rt);
        bridge.detachShared(self);
        self.c_handles.deinit();
        self.gc.unregister();
        // Finalizers hand fiber stacks back to their Ractor's pool, so the Ractors
        // outlive this.
        self.gc.reclaimAll(if (self.ractors.items.len > 0) self.ractors.items[0].heap else null);
        for (self.ractors.items) |rt| rt.deinit();
        for (self.finished.items) |rt| rt.deinit();
        // The Zig collector runs its remaining finalizers here, and a fiber's reaches
        // its Ractor's pool, so the `Runtime`s are freed after.
        self.gc.deinit(mem);
        for (self.ractors.items) |rt| rt.destroy();
        for (self.finished.items) |rt| rt.destroy();
        self.ractors.deinit(mem);
        self.finished.deinit(mem);
        for (self.ractor_states.items) |state| state.destroy(mem);
        self.ractor_states.deinit(mem);
        if (self.environ_initialized) self.environ_map.deinit();
        if (self.lib_prefix) |d| mem.free(d);
        self.coverage.deinit(mem);
        self.transcoders.deinit(mem);
        self.sym_fast.deinit(mem);
        self.symbols.deinit(mem);
        self.shapes.deinit(mem);
        mem.destroy(self);
    }
};

const testing = std.testing;
const RString = @import("string.zig").RString;

test "a second Ractor's runtime shares classes but not threads" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);

    _ = try proc.evalString(mem,
        \\class Greeter
        \\  def hi = "hi"
        \\end
        \\MAIN_THREAD = Thread.current
        \\MAIN_THREAD_ID = Thread.current.object_id
    );
    const main = proc.runtime();
    const rt2 = try Runtime.initRactor(main);
    // Both run on this OS thread, so each parks while the other runs.
    main.shared.barrier.park(main, .{ .fiber = @frameAddress() });
    main.shared.barrier.unpark(rt2);
    const out = try rt2.vm.evalString(mem,
        \\GC.start
        \\[Greeter.new.hi, MAIN_THREAD_ID == Thread.current.object_id, Thread.current.equal?(Thread.main),
        \\ (MAIN_THREAD rescue $!.class)].inspect
    );
    const got = try mem.dupe(u8, out.cast(RString).slice());
    defer mem.free(got);
    main.shared.barrier.park(rt2, .scheduler);
    main.shared.barrier.unpark(main);
    try testing.expectEqualStrings("[\"hi\", false, true, Ractor::IsolationError]", got);

    const back = try proc.evalString(mem, "GC.start; [Greeter.new.hi, MAIN_THREAD.equal?(Thread.current)].inspect");
    try testing.expectEqualStrings("[\"hi\", true]", back.cast(RString).slice());
}

/// Runs `code` on `rt` from this OS thread, with `from` parked meanwhile.
fn evalAs(mem: std.mem.Allocator, from: *Runtime, rt: *Runtime, code: []const u8) ![]u8 {
    from.shared.barrier.park(from, .{ .fiber = @frameAddress() });
    defer from.shared.barrier.unpark(from);
    rt.shared.barrier.unpark(rt);
    defer rt.shared.barrier.park(rt, .scheduler);
    const out = try rt.vm.evalString(mem, code);
    return mem.dupe(u8, out.cast(RString).slice());
}

test "only the Ractor that made a class changes its methods and constants" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    _ = try proc.evalString(mem, "class Greeter; end");

    const rt2 = try Runtime.initRactor(proc.runtime());
    const got = try evalAs(mem, proc.runtime(), rt2,
        \\mine = Class.new
        \\mine.define_method(:hi) { :hi }
        \\mine.const_set(:K, 1)
        \\[(Greeter.define_method(:x) { } rescue $!.message), (Greeter.const_set(:K, 1) rescue $!.message),
        \\ (Greeter.send(:remove_const, :K) rescue $!.message), (begin; def top_level = 1; rescue => e; e.message; end),
        \\ mine.new.hi, mine::K].inspect
    );
    defer mem.free(got);
    try testing.expectEqualStrings(
        "[\"can not modify Greeter because it is created by another Ractor\", " ++
            "\"can not set constants of classes/modules created by another Ractor\", " ++
            "\"can not set constants of classes/modules created by another Ractor\", " ++
            "\"can not modify Object because it is created by another Ractor\", :hi, 1]",
        got,
    );
}

test "only the Ractor that made a class sets its ivars and class variables, or changes its ancestors" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    _ = try proc.evalString(mem, "class Greeter; @g = :g; def hi = :hi; end");

    const rt2 = try Runtime.initRactor(proc.runtime());
    const got = try evalAs(mem, proc.runtime(), rt2,
        \\sub = Class.new(Greeter) { @s = :s; class_variable_set(:@@v, 1); include Comparable }
        \\[(Greeter.instance_variable_set(:@a, 1) rescue $!.message), (Greeter.class_variable_set(:@@v, 1) rescue $!.message),
        \\ (Greeter.remove_instance_variable(:@g) rescue $!.message),
        \\ (Greeter.include(Enumerable) rescue $!.message), (Greeter.prepend(Enumerable) rescue $!.message),
        \\ (Greeter.send(:private, :hi) rescue $!.message), (Greeter.dup rescue $!.message),
        \\ Greeter.instance_variable_get(:@g), sub.instance_variable_get(:@s), sub.class_variable_get(:@@v),
        \\ sub.ancestors.include?(Comparable), sub.new.hi].inspect
    );
    defer mem.free(got);
    try testing.expectEqualStrings(
        "[\"can not set instance variables of classes/modules created by another Ractor (@a from Greeter)\", " ++
            "\"can not set class variable @@v of Greeter, which was created by another Ractor\", " ++
            "\"can not set instance variables of classes/modules created by another Ractor (@g from Greeter)\", " ++
            "\"can not modify Greeter because it is created by another Ractor\", " ++
            "\"can not modify Greeter because it is created by another Ractor\", " ++
            "\"can not modify Greeter because it is created by another Ractor\", " ++
            "\"can not copy a class/module created by another Ractor\", :g, :s, 1, true, :hi]",
        got,
    );
}

test "another Ractor reaches only its own copies of the Ractor-local globals" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    _ = try proc.evalString(mem, "$g = 1; $VERBOSE = true");

    const rt2 = try Runtime.initRactor(proc.runtime());
    const got = try evalAs(mem, proc.runtime(), rt2,
        \\[($g rescue $!.message), (($g = 2) rescue $!.message), $VERBOSE, ($VERBOSE = nil; $VERBOSE),
        \\ $stdout.fileno, (STDOUT rescue $!.class), $$ == Process.pid].inspect
    );
    defer mem.free(got);
    try testing.expectEqualStrings(
        "[\"can not access global variable $g from non-main Ractor\", " ++
            "\"can not access global variable $g from non-main Ractor\", true, nil, 1, Ractor::IsolationError, true]",
        got,
    );
    const main_view = try proc.evalString(mem, "[$g, $VERBOSE].inspect");
    try testing.expectEqualStrings("[1, true]", main_view.cast(RString).slice());
}

test "any Ractor gets a class's object_id, and only its owner freezes it" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    _ = try proc.evalString(mem, "class Greeter; end; $id = Greeter.object_id");

    const rt2 = try Runtime.initRactor(proc.runtime());
    const got = try evalAs(mem, proc.runtime(), rt2,
        \\c = Class.new
        \\[Greeter.object_id, (Greeter.freeze rescue $!.message), c.object_id == c.object_id, c.freeze.frozen?].inspect
    );
    defer mem.free(got);
    const want = try proc.evalString(mem,
        \\[$id, "can not modify Greeter because it is created by another Ractor", true, true].inspect
    );
    try testing.expectEqualStrings(want.cast(RString).slice(), got);
}

test "another Ractor reads a class's constants and class variables only when they are shareable" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    _ = try proc.evalString(mem,
        \\class Greeter
        \\  LIST = ["hi"]
        \\  FROZEN = ["hi".freeze].freeze
        \\  SHALLOW = [+"hi"].freeze
        \\  MADE = Ractor.make_shareable([{a: "hi"}])
        \\  @@names = ["x"]
        \\  @@count = 1
        \\  def self.names = @@names
        \\  def self.count = @@count
        \\end
    );

    const rt2 = try Runtime.initRactor(proc.runtime());
    const got = try evalAs(mem, proc.runtime(), rt2,
        \\mine = Class.new { const_set(:LIST, ["mine"]) }
        \\[(Greeter::LIST rescue [$!.class, $!.message]), Greeter::FROZEN, (Greeter::SHALLOW rescue $!.class),
        \\ Greeter::MADE, (Greeter.const_get(:LIST) rescue $!.class), mine::LIST,
        \\ (Greeter.names rescue [$!.class, $!.message]), Greeter.count,
        \\ (Greeter.freeze rescue $!.class)].inspect
    );
    defer mem.free(got);
    try testing.expectEqualStrings(
        "[[Ractor::IsolationError, \"can not access non-shareable objects in constant Greeter::LIST of a class/module created by another Ractor.\"], " ++
            "[\"hi\"], Ractor::IsolationError, [{a: \"hi\"}], Ractor::IsolationError, [\"mine\"], " ++
            "[Ractor::IsolationError, \"can not read non-shareable class variable @@names of Greeter, which was created by another Ractor\"], 1, " ++
            "Ractor::IsolationError]",
        got,
    );
}

const TableWriter = struct {
    rt: *Runtime,
    work: @import("handle.zig").Ref,
    class: @import("handle.zig").Ref,
    call: @import("symbol.zig").SymbolId,
    done: std.atomic.Value(bool) = .init(false),
    result: anyerror!Value = Value.qnil,

    fn run(self: *TableWriter) void {
        const b = &self.rt.shared.barrier;
        b.unpark(self.rt);
        defer b.park(self.rt, .scheduler);
        defer self.done.store(true, .release);
        self.rt.adoptThread();
        self.result = self.rt.dispatch(self.call, self.work.get(), &.{ self.class.get(), Value.fromInt(600) });
    }
};

test "another Ractor finds a class's methods and constants while its owner changes them" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const main = proc.runtime();
    const IdTable = @import("id_table.zig").IdTable;
    const RClass = @import("class.zig").RClass;

    const scope = main.newScope();
    defer scope.release();
    // Every name is added, rebound, and removed again while the stable ones stay put,
    // and the tables grow past several capacities on the way. The `pre` names sit ahead
    // of the stable ones in their probe runs, so removing them must not cut a run.
    const work = scope.holdRef(try proc.evalString(mem,
        \\->(c, n) do
        \\  n.times do |i|
        \\    c.define_method(:"m#{i}") { i }
        \\    c.define_method(:"m#{i}") { -i }
        \\    c.const_set(:"K#{i}", i)
        \\    c.send(:remove_method, :"m#{i - 4}") if i >= 4
        \\    c.send(:remove_const, :"K#{i - 4}") if i >= 4
        \\    c.send(:remove_method, :"pre#{i}") if i < 200
        \\    c.send(:remove_const, :"P#{i}") if i < 200
        \\    GC.start if i % 50 == 0
        \\  end
        \\  true
        \\end
    ));
    const call = try main.intern("call");

    const rt2 = try Runtime.initRactor(main);
    const scope2 = rt2.newScope();
    defer scope2.release();
    main.shared.barrier.park(main, .{ .fiber = @frameAddress() });
    main.shared.barrier.unpark(rt2);
    const cls_val = try rt2.vm.evalString(mem,
        \\c = Class.new
        \\200.times { |i| c.define_method(:"pre#{i}") { i }; c.const_set(:"P#{i}", i) }
        \\16.times { |i| c.define_method(:"stable#{i}") { i }; c.const_set(:"S#{i}", i) }
        \\c
    );
    var writer: TableWriter = .{ .rt = rt2, .work = scope2.holdRef(work.get()), .class = scope2.holdRef(cls_val), .call = call };
    main.shared.barrier.park(rt2, .scheduler);
    main.shared.barrier.unpark(main);
    const cls = scope.holdRef(writer.class.get());

    var methods: [16]@import("symbol.zig").SymbolId = undefined;
    var consts: [16]@import("symbol.zig").SymbolId = undefined;
    var buf: [16]u8 = undefined;
    for (0..16) |i| {
        methods[i] = try main.intern(try std.fmt.bufPrint(&buf, "stable{d}", .{i}));
        consts[i] = try main.intern(try std.fmt.bufPrint(&buf, "S{d}", .{i}));
    }

    const thread = try std.Thread.spawn(.{}, TableWriter.run, .{&writer});
    var misses: usize = 0;
    var rounds: usize = 0;
    while (!writer.done.load(.acquire)) : (rounds += 1) {
        const c = cls.get().cast(RClass);
        for (methods, consts) |m, k| {
            if (c.methodTable().cast(IdTable).get(m) == null) misses += 1;
            if (c.constGet(k) == null) misses += 1;
        }
        main.shared.barrier.safepoint(main);
    }
    main.shared.barrier.park(main, .{ .fiber = @frameAddress() });
    thread.join();
    main.shared.barrier.unpark(main);

    try testing.expectEqual(Value.qtrue, try writer.result);
    try testing.expectEqual(0, misses);
    try testing.expect(rounds > 0);
}

test "another Ractor reads a class's ivars and ancestors while its owner changes them" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const main = proc.runtime();

    const scope = main.newScope();
    defer scope.release();
    // The ivars outgrow several field cells, the includes and a prepend splice into
    // the chain above the stable methods, and visibility changes replace their entries.
    const work = scope.holdRef(try proc.evalString(mem,
        \\->(c, n) do
        \\  (n / 2).times do |i|
        \\    if i < 200
        \\      c.instance_variable_set(:"@i#{i}", i)
        \\      c.instance_variable_set(:"@i#{i}", -i)
        \\    end
        \\    c.include(Module.new { define_method(:"x#{i}") { i } })
        \\    c.prepend(Module.new) if i == 10
        \\    Class.new(c) if i % 10 == 0
        \\    k = i % 16
        \\    c.send(:private, :"stable#{k}")
        \\    c.send(:public, :"stable#{k}")
        \\    GC.start if i % 50 == 0
        \\  end
        \\  true
        \\end
    ));
    const call = try main.intern("call");

    const rt2 = try Runtime.initRactor(main);
    const scope2 = rt2.newScope();
    defer scope2.release();
    main.shared.barrier.park(main, .{ .fiber = @frameAddress() });
    main.shared.barrier.unpark(rt2);
    const cls_val = try rt2.vm.evalString(mem,
        \\c = Class.new { include(Module.new { def from_module = 1 }) }
        \\16.times { |i| c.define_method(:"stable#{i}") { i }; c.instance_variable_set(:"@s#{i}", i) }
        \\c
    );
    var writer: TableWriter = .{ .rt = rt2, .work = scope2.holdRef(work.get()), .class = scope2.holdRef(cls_val), .call = call };
    main.shared.barrier.park(rt2, .scheduler);
    main.shared.barrier.unpark(main);
    const cls = scope.holdRef(writer.class.get());

    var methods: [17]@import("symbol.zig").SymbolId = undefined;
    var ivars: [16]@import("symbol.zig").SymbolId = undefined;
    var buf: [16]u8 = undefined;
    for (0..16) |i| {
        methods[i] = try main.intern(try std.fmt.bufPrint(&buf, "stable{d}", .{i}));
        ivars[i] = try main.intern(try std.fmt.bufPrint(&buf, "@s{d}", .{i}));
    }
    methods[16] = try main.intern("from_module");

    const first_id = scope.holdRef(Value.absent);
    const thread = try std.Thread.spawn(.{}, TableWriter.run, .{&writer});
    var misses: usize = 0;
    var rounds: usize = 0;
    while (!writer.done.load(.acquire)) : (rounds += 1) {
        for (methods) |m| {
            if (main.findInstanceMethod(cls.get(), m) == null) misses += 1;
        }
        for (ivars, 0..) |iv, i| {
            if (cls.get().readIvarInternal(main, iv) != Value.fromInt(@intCast(i))) misses += 1;
        }
        // Asked from a Ractor that doesn't own the class, so it mustn't touch the shape.
        const id = try @import("object.zig").RObject.objObjectId(main, cls.get());
        if (first_id.get() == Value.absent) first_id.set(id) else if (id != first_id.get()) misses += 1;
        main.shared.barrier.safepoint(main);
    }
    main.shared.barrier.park(main, .{ .fiber = @frameAddress() });
    thread.join();
    main.shared.barrier.unpark(main);

    try testing.expectEqual(Value.qtrue, try writer.result);
    try testing.expectEqual(0, misses);
    try testing.expect(rounds > 0);
}

test "two Ractors change ENV, transcode, and register finalizers at the same time" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const main = proc.runtime();

    const scope = main.newScope();
    defer scope.release();
    // Each pass on both Ractors races the other for ENV, for building the inverse
    // maps of encodings neither has used yet, and for the finalizer list.
    const work = scope.holdRef(try proc.evalString(mem,
        \\->(tag, n) do
        \\  encs = %w[ISO-8859-1 ISO-8859-2 ISO-8859-15 Windows-1250 Windows-1252 IBM437]
        \\  n.times do |i|
        \\    k = "ZR_#{tag}_#{i}"
        \\    ENV[k] = i.to_s
        \\    return "env #{k}" unless ENV[k] == i.to_s
        \\    ENV["ZR_#{tag}_#{i - 50}"] = nil if i >= 50
        \\    e = encs[i % encs.size]
        \\    return "enc #{e}" unless "café".encode(e).bytesize == 4
        \\    IO.pipe if i % 4 == 0
        \\    return "default" unless Encoding.default_external.is_a?(Encoding)
        \\    GC.start if i % 100 == 0
        \\  end
        \\  true
        \\end
    ));
    const call = try main.intern("call");
    const tag_a = scope.holdRef(try main.newString("A"));

    const rt2 = try Runtime.initRactor(main);
    const scope2 = rt2.newScope();
    defer scope2.release();
    main.shared.barrier.park(main, .{ .fiber = @frameAddress() });
    main.shared.barrier.unpark(rt2);
    const tag_b = try rt2.newString("B");
    var other: TableWriter = .{ .rt = rt2, .work = scope2.holdRef(work.get()), .class = scope2.holdRef(tag_b), .call = call };
    main.shared.barrier.park(rt2, .scheduler);
    main.shared.barrier.unpark(main);

    const thread = try std.Thread.spawn(.{}, TableWriter.run, .{&other});
    const mine = main.dispatch(call, work.get(), &.{ tag_a.get(), Value.fromInt(600) });
    main.shared.barrier.park(main, .{ .fiber = @frameAddress() });
    thread.join();
    main.shared.barrier.unpark(main);

    try testing.expectEqual(Value.qtrue, try mine);
    try testing.expectEqual(Value.qtrue, try other.result);
}

test "retireRactor waits out an active stop-the-world pause before destroying its mutator" {
    const gc_backend = @import("build_options").gc_backend;
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const main = proc.runtime();
    const shared = main.shared;

    try shared.finished.ensureUnusedCapacity(mem, 1);
    const rt2 = try Runtime.initRactor(main);

    const Retirer = struct {
        rt: *Runtime,
        ready: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            const s = self.rt.shared;
            s.barrier.unpark(self.rt);
            self.ready.store(true, .release);
            // Wait until `main` has entered `barrier.stop` and requested a safepoint.
            while (self.rt.interrupt.load(.acquire) == 0) std.Thread.yield() catch {};
            s.retireRactor(self.rt, self.rt);
        }
    };

    var worker: Retirer = .{ .rt = rt2 };
    const thread = try std.Thread.spawn(.{}, Retirer.run, .{&worker});
    var joined = false;
    defer if (!joined) {
        shared.barrier.park(main, .{ .fiber = @frameAddress() });
        thread.join();
        shared.barrier.unpark(main);
    };
    while (!worker.ready.load(.acquire)) std.Thread.yield() catch {};

    {
        shared.barrier.stop(main);
        defer shared.barrier.restart(main);
        // While the world is stopped, `rt2` must still be registered with its mutator intact.
        try testing.expect(shared.isLiveRactor(rt2));
        if (gc_backend == .mmtk) try testing.expect(rt2.heap.mutator != null);
        try testing.expectEqual(@as(usize, 0), shared.finished.items.len);
    }

    shared.barrier.park(main, .{ .fiber = @frameAddress() });
    thread.join();
    joined = true;
    shared.barrier.unpark(main);

    try testing.expect(!shared.isLiveRactor(rt2));
    try testing.expect(rt2.heap.mutator == null);
    try testing.expectEqual(@as(usize, 1), shared.finished.items.len);
}

test "retireRactor from parent waits out an active stop-the-world pause for unstarted child" {
    const gc_backend = @import("build_options").gc_backend;
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);
    const main = proc.runtime();
    const shared = main.shared;

    try shared.finished.ensureUnusedCapacity(mem, 1);
    const parent = try Runtime.initRactor(main);
    const child = try Runtime.initRactor(main);

    const ParentRetirer = struct {
        parent: *Runtime,
        child: *Runtime,
        ready: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            const s = self.parent.shared;
            s.barrier.unpark(self.parent);
            self.ready.store(true, .release);
            while (self.parent.interrupt.load(.acquire) == 0) std.Thread.yield() catch {};
            s.retireRactor(self.parent, self.child);
            s.barrier.park(self.parent, .scheduler);
        }
    };

    var worker: ParentRetirer = .{ .parent = parent, .child = child };
    const thread = try std.Thread.spawn(.{}, ParentRetirer.run, .{&worker});
    var joined = false;
    defer if (!joined) {
        shared.barrier.park(main, .{ .fiber = @frameAddress() });
        thread.join();
        shared.barrier.unpark(main);
    };
    while (!worker.ready.load(.acquire)) std.Thread.yield() catch {};

    {
        shared.barrier.stop(main);
        defer shared.barrier.restart(main);
        try testing.expect(shared.isLiveRactor(child));
        if (gc_backend == .mmtk) try testing.expect(child.heap.mutator != null);
        try testing.expectEqual(@as(usize, 0), shared.finished.items.len);
    }

    shared.barrier.park(main, .{ .fiber = @frameAddress() });
    thread.join();
    joined = true;
    shared.barrier.unpark(main);

    try testing.expect(shared.isLiveRactor(parent));
    try testing.expect(!shared.isLiveRactor(child));
    try testing.expect(child.heap.mutator == null);
    try testing.expectEqual(@as(usize, 1), shared.finished.items.len);
}

test "short-lived Ractors retiring concurrently with GC.start stay safe" {
    const mem = testing.allocator;
    const proc = try @import("process.zig").Process.init(mem);
    defer proc.deinit(mem);

    const res = try proc.evalString(mem,
        \\results = []
        \\4.times do |wave|
        \\  rs = 4.times.map do |i|
        \\    Ractor.new(wave * 4 + i) do |n|
        \\      a = []
        \\      20.times { |j| a << [n, j.to_s * 4] }
        \\      a.size + n
        \\    end
        \\  end
        \\  GC.start
        \\  GC.start
        \\  rs.each { |r| results << r.value }
        \\end
        \\results == (0...16).map { |n| 20 + n }
    );
    try testing.expectEqual(Value.qtrue, res);
}
