const std = @import("std");
const ir = @import("ir.zig");
const Scope = @import("scope.zig").Scope;
const CFG = @import("cfg.zig").CFG;
const BasicBlock = @import("basic_block.zig").BasicBlock;
const Insn = ir.InstructionListNode;
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const Heap = object.Heap;
const build_options = @import("build_options");

const Gc = object.Gc;

pub const Interpreter = struct {
    /// A runtime value is a single tagged word. See `value.zig`.
    pub const RuntimeValue = Value;

    pub const Error = error{
        NotImplemented,
        UnknownBuiltin,
        TypeMismatch,
        OutOfMemory,
    };

    pub const Frame = struct {
        alloc: std.mem.Allocator,
        env: []Value,
        current: *BasicBlock,
        prev: ?*BasicBlock = null,

        pub fn init(alloc: std.mem.Allocator, c: *CFG) !Frame {
            const cap = maxInsnId(c) + 1;
            const env = try alloc.alloc(Value, cap);
            // Fill every slot with `qundef` in a single memset — an unwritten
            // slot then reads as a recognizable immediate we can assert on,
            // never as a stray heap pointer.
            @memset(std.mem.sliceAsBytes(env), Value.undef_fill_byte);
            return .{ .alloc = alloc, .env = env, .current = c.head };
        }

        pub fn deinit(self: *Frame) void {
            self.alloc.free(self.env);
        }

        /// Enumerate this frame's GC roots: every env slot holding a live heap
        /// object. This is the VM side of MMTk root scanning — a collector
        /// calls it at a safepoint to seed tracing. It uses the same single
        /// `isHeapObject` test as object scanning, so immediates and the
        /// `qundef`/`absent` sentinels are skipped for free, and it hands out
        /// `*Value` so a moving collector can rewrite the slot in place.
        ///
        /// Only the top-level frame exists today. Once method calls add a frame
        /// chain, the interpreter will walk every live frame; `Globals` joins
        /// the root set when it can hold `Value`s (symbol / constant tables).
        pub fn forEachRoot(
            self: *Frame,
            ctx: anytype,
            comptime visit: fn (@TypeOf(ctx), *Value) void,
        ) void {
            for (self.env) |*slot| {
                if (slot.isHeapObject()) visit(ctx, slot);
            }
        }
    };

    fn safepoint(heap: *Heap, frame: *Frame) void {
        const gc = heap.gc;
        // Under MMTk `gc_requested` is never armed (MMTk collects at allocation,
        // not at a safepoint), so this returns immediately and the body below is
        // dead — the safepoint is effectively Zig-only.
        if (!gc.gc_requested) return;
        const stats = gc.collect(heap, frame); // `frame` is the (only) root source today
        gc.afterCollect(stats.live);
    }

    /// Run a CFG to completion. Returns the value passed to the `.leave`
    /// that terminated execution. For now `self` is nil and there are no
    /// other parameters — enough for top-level expression tests.
    ///
    /// `heap` allocates any runtime objects the program creates, and its `Gc`
    /// collects the dead ones. The returned value lives in `heap`, so the caller
    /// keeps `heap` (and the `Gc` behind it) alive for as long as it inspects
    /// that value.
    pub fn run(alloc: std.mem.Allocator, heap: *Heap, c: *CFG) Error!Value {
        var frame = try Frame.init(alloc, c);
        defer frame.deinit();

        // Publish this run's roots to the collector for the run's lifetime: the
        // frame env and the heap's temp-root scope. Under MMTk a GC triggered
        // inside `mmtk.alloc` scans them on its worker thread; under the Zig
        // backend this is a no-op (collection is driven from the safepoint).
        heap.gc.register(&frame, heap);
        defer heap.gc.unregister();

        dispatch: while (true) {
            safepoint(heap, &frame);
            var it = frame.current.instructionIter(.{});
            while (it.next()) |insn| {
                // Aliased phis are dead — nothing points at them post-resolve.
                if (insn.alias != null) continue;

                switch (insn.data) {
                    .loadi => |x| {
                        // Literals wider than a Fixnum need a Bignum (a heap
                        // object), which the object model doesn't cover yet.
                        if (x.val > @as(u64, @intCast(Value.FIXNUM_MAX))) return Error.NotImplemented;
                        frame.env[insn.id] = Value.fromInt(@intCast(x.val));
                    },
                    .loadnil => frame.env[insn.id] = .qnil,
                    .loadtrue => frame.env[insn.id] = .qtrue,
                    .loadfalse => frame.env[insn.id] = .qfalse,
                    .loadstr => |x| frame.env[insn.id] = try heap.newString(x.val),
                    .getparam => |x| {
                        // Only self (index 0) is supported yet, and we're
                        // always the top-level frame so it's nil.
                        if (x.index != 0) return Error.NotImplemented;
                        frame.env[insn.id] = .qnil;
                    },
                    .tst => |x| {
                        frame.env[insn.id] = Value.fromBool(frame.env[x.in.id].isTruthy());
                    },
                    .phi => |x| {
                        const idx = predIndex(frame.current, frame.prev.?);
                        frame.env[insn.id] = frame.env[x.params.items[idx].id];
                    },
                    .call => |x| {
                        frame.env[insn.id] = try callBuiltin(&frame, x.recv, x.name, x.params.items);
                    },
                    .define_method => return Error.NotImplemented,
                    .jump => |x| {
                        frame.prev = frame.current;
                        frame.current = x.target;
                        continue :dispatch;
                    },
                    .cond => |x| {
                        const took_true = frame.env[x.condition.id].isTruthy();
                        frame.prev = frame.current;
                        frame.current = if (took_true) x.truthy else x.falsy;
                        continue :dispatch;
                    },
                    .leave => |x| return frame.env[x.in.id],
                }
            }
            // A well-formed block always terminates via jump/cond/leave —
            // that dispatches (continue) or returns. Falling out of the
            // inner loop means we walked past a missing terminator.
            unreachable;
        }
    }

    fn maxInsnId(c: *CFG) usize {
        var max: usize = 0;
        for (c.blocks) |b| {
            var it = b.instructionIter(.{});
            while (it.next()) |i| max = @max(max, i.id);
        }
        return max;
    }

    fn predIndex(block: *BasicBlock, prev: *BasicBlock) usize {
        for (block.predecessors.items, 0..) |p, i| {
            if (p == prev) return i;
        }
        unreachable;
    }

    fn callBuiltin(frame: *Frame, recv: *Insn, name: []const u8, params: []const *Insn) Error!Value {
        const r = frame.env[recv.id];
        // Single-char binary ops: + - * / < >.
        // Multi-char ops (== <= >= != <<) come later.
        if (name.len == 1 and params.len == 1) {
            const arg = frame.env[params[0].id];
            if (!r.isFixnum() or !arg.isFixnum()) return Error.TypeMismatch;
            // Compute in i128 so a Fixnum*Fixnum product can't overflow before
            // the range check; results outside Fixnum range need a Bignum.
            const a: i128 = r.toInt();
            const b: i128 = arg.toInt();
            return switch (name[0]) {
                '+' => boxInt(a + b),
                '-' => boxInt(a - b),
                '*' => boxInt(a * b),
                '/' => if (b == 0) Error.NotImplemented else boxInt(@divTrunc(a, b)),
                '<' => Value.fromBool(a < b),
                '>' => Value.fromBool(a > b),
                else => Error.UnknownBuiltin,
            };
        }
        return Error.UnknownBuiltin;
    }

    fn boxInt(x: i128) Error!Value {
        if (x < @as(i128, Value.FIXNUM_MIN) or x > @as(i128, Value.FIXNUM_MAX)) {
            return Error.NotImplemented; // needs Bignum
        }
        return Value.fromInt(@intCast(x));
    }
};

const Globals = @import("globals.zig").Globals;
const compileString = @import("compiler.zig").compileString;

fn evalString(alloc: std.mem.Allocator, heap: *Heap, code: []const u8) !Value {
    const globals = try Globals.init(alloc);
    defer globals.deinit(alloc);
    const c = try compileString(alloc, globals, code);
    defer c.deinit();
    return try Interpreter.run(alloc, heap, c);
}

/// For results that are immediates (ints/bools), the heap holds nothing the
/// caller needs after the value is extracted, so it can be torn down here. The
/// `Gc` outlives the `Heap` (the heap points at it), so it's declared first and
/// torn down last.
fn evalInt(alloc: std.mem.Allocator, code: []const u8) !i64 {
    var gc = Gc.init(alloc);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();
    return (try evalString(alloc, &heap, code)).toInt();
}

fn evalValue(alloc: std.mem.Allocator, code: []const u8) !Value {
    var gc = Gc.init(alloc);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();
    return try evalString(alloc, &heap, code);
}

test "integer literal" {
    try std.testing.expectEqual(42, try evalInt(std.testing.allocator, "42"));
}

test "addition" {
    try std.testing.expectEqual(12, try evalInt(std.testing.allocator, "5 + 7"));
}

test "chained arithmetic" {
    try std.testing.expectEqual(20, try evalInt(std.testing.allocator, "3 * 8 - 4"));
}

test "less-than" {
    try std.testing.expectEqual(Value.qtrue, try evalValue(std.testing.allocator, "3 < 5"));
    try std.testing.expectEqual(Value.qfalse, try evalValue(std.testing.allocator, "9 < 5"));
}

test "if true branch" {
    try std.testing.expectEqual(1, try evalInt(std.testing.allocator, "if 3 < 5 then 1 else 2 end"));
}

test "if false branch" {
    try std.testing.expectEqual(2, try evalInt(std.testing.allocator, "a = 5; if 3 > a then 1 else 2 end"));
}

test "increment" {
    try std.testing.expectEqual(6, try evalInt(std.testing.allocator, "a = 5; a += 1; a"));
}

test "decrement" {
    try std.testing.expectEqual(4, try evalInt(std.testing.allocator, "a = 5; a -= 1; a"));
}

test "mult" {
    try std.testing.expectEqual(10, try evalInt(std.testing.allocator, "a = 5; a *= 2; a"));
}

test "div" {
    try std.testing.expectEqual(2, try evalInt(std.testing.allocator, "a = 4; a /= 2; a"));
}

test "string literal allocates a heap object" {
    // The heap must outlive inspection of the returned value, so this test
    // owns it directly rather than going through `evalInt`.
    var gc = Gc.init(std.testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const v = try evalString(std.testing.allocator, &heap, "\"hello\"");
    try std.testing.expect(v.isHeapObject());

    const s: *object.RString = @ptrCast(@alignCast(v.asHeapPtr()));
    try std.testing.expectEqualStrings("hello", s.slice());
}

// A live set that dedups by object identity — used to accumulate reachable
// objects while tracing from roots.
const LiveSet = struct {
    list: std.ArrayList(Value) = .empty,
    alloc: std.mem.Allocator,

    fn addIfNew(self: *LiveSet, slot: *Value) void {
        for (self.list.items) |v| {
            if (v.raw() == slot.raw()) return;
        }
        self.list.append(self.alloc, slot.*) catch unreachable;
    }
};

test "root scanning finds heap objects in the env, skipping immediates" {
    var gc = Gc.init(std.testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    var env = [_]Value{
        Value.qundef, // unwritten slot
        Value.fromInt(7), // immediate
        try heap.newString("a root"), // heap object
        Value.qnil, // immediate
        try heap.newString("another root"), // heap object
    };
    // `current` is never read by root scanning, so a dummy is fine here.
    var bb: BasicBlock = undefined;
    var frame = Interpreter.Frame{
        .alloc = std.testing.allocator,
        .env = &env,
        .current = &bb,
    };

    var roots: usize = 0;
    frame.forEachRoot(&roots, struct {
        fn f(c: *usize, slot: *Value) void {
            std.debug.assert(slot.isHeapObject());
            c.* += 1;
        }
    }.f);
    try std.testing.expectEqual(2, roots);
}

test "tracing from roots reaches transitively-held objects" {
    var gc = Gc.init(std.testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    // An array (which will be a root) that holds a string. The string is
    // reachable ONLY through the array — exactly what tracing must discover.
    const arr_v = try heap.newArray(2);
    const arr = object.cast(object.RArray, arr_v);
    const inner = try heap.newString("held only by the array");
    arr.push(&heap, inner);
    arr.push(&heap, Value.fromInt(1)); // an immediate element, not a reference

    var env = [_]Value{arr_v};
    var bb: BasicBlock = undefined;
    var frame = Interpreter.Frame{
        .alloc = std.testing.allocator,
        .env = &env,
        .current = &bb,
    };

    var live = LiveSet{ .alloc = std.testing.allocator };
    defer live.list.deinit(std.testing.allocator);

    // Seed the worklist from roots, then expand it via object scanning. The
    // list doubles as the live set and the worklist (breadth-first).
    frame.forEachRoot(&live, LiveSet.addIfNew);
    var i: usize = 0;
    while (i < live.list.items.len) : (i += 1) {
        object.forEachReference(live.list.items[i], &live, LiveSet.addIfNew);
    }

    // The array, its element buffer, and the string held through that buffer
    // are all live — discovered in breadth-first order: array -> buffer -> inner.
    const buf = object.cast(object.RArray, arr_v).buf;
    try std.testing.expectEqual(3, live.list.items.len);
    try std.testing.expect(live.list.items[0] == arr_v);
    try std.testing.expect(live.list.items[1] == buf);
    try std.testing.expect(live.list.items[2] == inner);
}

test "a safepoint services a requested collection, rooting from the frame" {
    // The safepoint-driven collect + `cellCount` bookkeeping are the Zig
    // collector's; MMTk has no mutator safepoint (it collects at allocation) and
    // reports no cell count, so this path is Zig-only.
    if (build_options.gc_backend != .zig) return error.SkipZigTest;

    var gc = Gc.init(std.testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    const keep = try heap.newString("live root");
    _ = try heap.newString("garbage"); // reachable from nothing

    var env = [_]Value{ keep, Value.qnil };
    var bb: BasicBlock = undefined;
    var frame = Interpreter.Frame{
        .alloc = std.testing.allocator,
        .env = &env,
        .current = &bb,
    };

    // Nothing requested: the safepoint is a no-op — the garbage is untouched.
    // (`cellCount` is the collector's own bookkeeping, so read it off `gc`.)
    Interpreter.safepoint(&heap, &frame);
    try std.testing.expectEqual(2, gc.cellCount());

    // Arm a collection; the next safepoint runs it, reclaiming the unrooted
    // string and keeping the one the env still points at.
    heap.requestGc();
    Interpreter.safepoint(&heap, &frame);
    try std.testing.expect(!gc.gc_requested); // request was serviced
    try std.testing.expectEqual(1, gc.cellCount());
    try std.testing.expectEqualStrings("live root", object.cast(object.RString, keep).slice());
}

test "objects stay live across GCs that fire at loop safepoints" {
    var gc = Gc.init(std.testing.allocator);
    defer gc.deinit();
    var heap = Heap.init(&gc);
    defer heap.deinit();

    // `gc_stress` forces a collection at every safepoint — a Zig-collector lever
    // to maximize GC frequency. MMTk has no safepoint (it collects at
    // allocation) and no such field, so this is Zig-only; under MMTk the loop's
    // own allocation pressure is what would drive collection.
    if (build_options.gc_backend == .zig) gc.gc_stress = true;

    const v = try evalString(std.testing.allocator, &heap,
        \\keep = "survivor"
        \\i = 0
        \\while i < 20
        \\  scratch = "garbage"
        \\  i = i + 1
        \\end
        \\keep
    );

    // The live value crossed ~20 collections intact...
    try std.testing.expect(v.isHeapObject());
    try std.testing.expectEqualStrings("survivor", object.cast(object.RString, v).slice());
    // ...while the per-iteration garbage was reclaimed rather than accumulating.
    // `cellCount` is the Zig collector's own bookkeeping; MMTk tracks the heap
    // itself, so this reclamation check is Zig-backend-specific.
    if (build_options.gc_backend == .zig) {
        try std.testing.expect(gc.cellCount() < 5);
    }
}
