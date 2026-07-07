const std = @import("std");
const ir = @import("ir.zig");
const Scope = @import("scope.zig").Scope;
const CFG = @import("cfg.zig").CFG;
const BasicBlock = @import("basic_block.zig").BasicBlock;
const Insn = ir.InstructionListNode;
const Value = @import("value.zig").Value;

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
    };

    /// Run a CFG to completion. Returns the value passed to the `.leave`
    /// that terminated execution. For now `self` is nil and there are no
    /// other parameters — enough for top-level expression tests.
    pub fn run(alloc: std.mem.Allocator, c: *CFG) Error!Value {
        var frame = try Frame.init(alloc, c);
        defer frame.deinit();

        dispatch: while (true) {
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
                    // Strings are the first heap object type; they need the
                    // object model (and eventually MMTk) before they can be
                    // represented as a `Value`. See the GC roadmap.
                    .loadstr => return Error.NotImplemented,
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

// ---- tests ----

const Globals = @import("globals.zig").Globals;
const compileString = @import("compiler.zig").compileString;

fn evalString(alloc: std.mem.Allocator, code: []const u8) !Value {
    const globals = try Globals.init(alloc);
    defer globals.deinit(alloc);
    const c = try compileString(alloc, globals, code);
    defer c.deinit();
    return try Interpreter.run(alloc, c);
}

fn evalInt(alloc: std.mem.Allocator, code: []const u8) !i64 {
    return (try evalString(alloc, code)).toInt();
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
    try std.testing.expectEqual(Value.qtrue, try evalString(std.testing.allocator, "3 < 5"));
    try std.testing.expectEqual(Value.qfalse, try evalString(std.testing.allocator, "9 < 5"));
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
