//! Hand-encoded ISeqs for tests that need a program the compiler will not produce.
//!
//! Only `AllocLoop` lives here so far, and it exists because of DCE. A test that wants
//! the interpreter to *make garbage* needs a loop body whose allocation nothing reads —
//! which is precisely what the HIR simplify pass deletes. `s = "filler"` inside a loop
//! with `s` never read emits no `dup` at all (`--hir` on such a program shows no
//! `sconst`), so a Ruby fixture would give you a loop that allocates nothing and a test
//! that passes without a single collection.
//!
//! Two tests need it, one per GC backend, and sharing it is load-bearing rather than tidy.
//! Only the Zig-backend test can see how many cells were allocated (`Gc.cellCount`; MMTk
//! exposes no such thing), so it is the only thing standing between the MMTk test and
//! passing vacuously — stop this loop allocating and the MMTk test still finds its
//! survivor intact, because nothing collected. Verified by making word 5 a `mov`: the
//! default build fails on the cell count, `-Dgc=mmtk` stays green. Which is why these
//! words live here and not in the file compiled under one backend only.

const Value = @import("../../value.zig").Value;
const ArrayBuffer = @import("../../array.zig").ArrayBuffer;
const RISeq = @import("../../iseq.zig").RISeq;
const CallInfo = @import("../../iseq.zig").CallInfo;
const Runtime = @import("../../runtime.zig").Runtime;
const interpreter = @import("interpreter.zig");
const lir = @import("lir.zig");
const encoding = @import("../../encoding.zig");
const RRegexp = @import("../../regexp.zig").RRegexp;

/// A loop that keeps one string live in a register while allocating a fresh throwaway
/// string every iteration:
///
/// ```
///   keep = "survivor"          # r4, live across the whole loop
///   i = 0                      # r3
///   while i < iters
///     filler                    # r5, unreachable the moment the next one overwrites it
///     i = i + 1
///   end
///   keep
/// ```
///
/// Encoded the way the compiler would encode it — the calls save what spans them with a
/// real `push2`/`pop2` run rather than relying on `callBuiltin` happening to leave other
/// registers alone — so the survivor is a register root outside the calls and a stack root
/// during them, and both halves of `VM.forEachRoot` are exercised:
///
/// ```
///    0  pushframe slots=0
///    1  ldrimm    r4, "survivor"  ; the pool's frozen literal
///    2  dup       r4, r4, string  ; the mutable copy, in place
///    3  ldrimm    r3, 0
/// >  4  ldrimm    r5, filler      ; reloaded each iteration, which costs nothing and
/// >  5  dup       r5, r5, string  ; keeps r5 off the list the calls have to save
///    6  push2     r3, r4          ; save i and the survivor across the call
///    7  mov       r0, r3
///    8  ldrimm    r1, iters
///    9  call      "<", argc=2     ; result lands in ret (== r0)
///   10  mov       r2, r0          ; stash it before the pop overwrites r0
///   11  pop2      r4, r3          ; inverse of `push2 r3, r4`
///   12  brif      r2, @13, @21
///   13  push2     r3, r4          ; i = i + 1
///   14  mov       r0, r3
///   15  ldrimm    r1, 1
///   16  call      "+", argc=2
///   17  mov       r2, r0
///   18  pop2      r4, r3
///   19  mov       r3, r2
///   20  jump      @4
/// > 21  popframe  slots=0
///   22  leave     r4
/// ```
pub const AllocLoop = struct {
    /// What the program's `leave` returns, for the caller to assert against.
    pub const survivor = "survivor";

    insns: [23]u64,
    /// `ldrimm` operands, indexed by `Const.k`. The two string entries are bytes here
    /// and frozen `RString`s once `build` has put them in the heap.
    consts: [5]lir.Immediate,
    /// `call` targets, indexed by `Call.ci`. Names here, packed `CallInfo`s once `build`
    /// has interned them. `"<"` is call 0, `"+"` is call 1; both take one argument.
    calls: [2][]const u8,

    pub fn init(iters: i64, filler: []const u8) AllocLoop {
        return .{
            .insns = .{
                @bitCast(interpreter.FrameOp{ .op = .pushframe, .slots = 0 }),
                @bitCast(interpreter.Const{ .op = .ldrimm, .dst = 4, .k = 3 }),
                @bitCast(interpreter.Dup{ .op = .dup, .dst = 4, .src = 4, .layout = .string }),
                @bitCast(interpreter.Const{ .op = .ldrimm, .dst = 3, .k = 0 }),
                @bitCast(interpreter.Const{ .op = .ldrimm, .dst = 5, .k = 4 }),
                @bitCast(interpreter.Dup{ .op = .dup, .dst = 5, .src = 5, .layout = .string }),
                @bitCast(interpreter.Pair{ .op = .push2, .a = 3, .b = 4 }),
                @bitCast(interpreter.Mov{ .op = .mov, .dst = 0, .src = 3 }),
                @bitCast(interpreter.Const{ .op = .ldrimm, .dst = 1, .k = 1 }),
                @bitCast(interpreter.Call{ .op = .call, .ci = 0 }),
                @bitCast(interpreter.Mov{ .op = .mov, .dst = 2, .src = 0 }),
                @bitCast(interpreter.Pair{ .op = .pop2, .a = 4, .b = 3 }),
                @bitCast(interpreter.Brif{ .op = .brif, .cond = 2, .truthy = 13, .falsy = 21 }),
                @bitCast(interpreter.Pair{ .op = .push2, .a = 3, .b = 4 }),
                @bitCast(interpreter.Mov{ .op = .mov, .dst = 0, .src = 3 }),
                @bitCast(interpreter.Const{ .op = .ldrimm, .dst = 1, .k = 2 }),
                @bitCast(interpreter.Call{ .op = .call, .ci = 1 }),
                @bitCast(interpreter.Mov{ .op = .mov, .dst = 2, .src = 0 }),
                @bitCast(interpreter.Pair{ .op = .pop2, .a = 4, .b = 3 }),
                @bitCast(interpreter.Mov{ .op = .mov, .dst = 3, .src = 2 }),
                @bitCast(interpreter.Jump{ .op = .jump, .target = 4 }),
                @bitCast(interpreter.FrameOp{ .op = .popframe, .slots = 0 }),
                @bitCast(interpreter.Leave{ .op = .leave, .src = 4 }),
            },
            .consts = .{
                .{ .imm = Value.fromInt(0) },
                .{ .imm = Value.fromInt(iters) },
                .{ .imm = Value.fromInt(1) },
                .{ .str = .{ .bytes = survivor, .enc = .utf_8 } },
                .{ .str = .{ .bytes = filler, .enc = .utf_8 } },
            },
            .calls = .{ "<", "+" },
        };
    }

    /// Publish this fixture as a real `RISeq` in `rt`'s heap, the way `encode` would.
    /// The caller must root the result before its next allocation; `VM.eval` does that
    /// by putting it in a control frame.
    ///
    /// Takes `*AllocLoop` and not a copy because `RISeq.init` memcpys out of `insns`,
    /// which must therefore outlive the call.
    pub fn build(self: *AllocLoop, rt: *Runtime) !Value {
        const scope = rt.heap.scope();
        defer scope.release();

        // The string entries become their cells only once the buffer that will hold them
        // is rooted, the way `encode`'s publish phase does it.
        const consts = scope.holdRef(try ArrayBuffer.init(&rt.heap, self.consts.len));
        for (self.consts) |k| {
            const val = switch (k) {
                .imm => |v| v,
                .str => |x| try rt.newFrozenStringIn(x.bytes, x.enc),
                .encoding => |e| encoding.REncoding.of(rt, e),
                .regexp => |x| try RRegexp.init(rt, try rt.newFrozenStringIn(x.bytes, x.enc), x.options),
            };
            consts.get().cast(ArrayBuffer).push(&rt.heap, val);
        }

        // Both calls take one argument (argc counts the receiver, so 2), and neither
        // passes a block or targets `self`, so every flag is its default. Packed into
        // immediate `Value`s in a rooted buffer, the way `encode` builds this pool.
        const cis = scope.holdRef(try ArrayBuffer.init(&rt.heap, self.calls.len));
        for (self.calls) |name| {
            const info: CallInfo = .{ .name = try rt.intern(name), .argc = 2, .flags = .{} };
            cis.get().cast(ArrayBuffer).push(&rt.heap, info.toValue());
        }

        return RISeq.init(
            &rt.heap,
            try rt.intern("alloc_loop"),
            &self.insns,
            consts.get(),
            Value.absent,
            &.{},
            &.{},
            cis.get(),
            Value.absent,
            .{},
            .{},
            rt.cISeq,
        );
    }
};
