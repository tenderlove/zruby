//! A `Context` is a saved machine context. Every callee-saved register is
//! spilled onto the stack by `transfer`. Two contexts hand control back and
//! forth: `transfer(current, target)` spills the running context onto its own
//! stack, records `sp` into `current`, loads `target`'s `sp`, reloads its
//! callee-saved registers, and `ret`s to wherever `target` last left off.
//!
//! The `transfer` assembly, the `Context` layout, and
//! `initialize`/`initializeMain` are a direct port of Samuel Williams' arm64
//! coroutine (the one CRuby vendors in `coroutine/arm64/`)

const std = @import("std");
const builtin = @import("builtin");

comptime {
    if (builtin.cpu.arch != .aarch64)
        @compileError("coroutine context switch is only implemented for aarch64; see docs/green-threads-io.md");
}

/// A saved execution context. `stack_pointer` must be the first field: the
/// assembly stores/loads `sp` at offset 0
pub const Context = extern struct {
    stack_pointer: ?[*]usize = null,
    argument: ?*anyopaque = null,
};

/// A coroutine's entry point.  It receives the context it was transferred
/// *from* and its own context.
pub const EntryFn = *const fn (from: *Context, self: *Context) callconv(.c) noreturn;

/// Bytes of callee-saved state `transfer` spills per switch: d8–d15, x19–x28,
/// x29(fp), x30(lr) — twenty 8-byte slots. Matches the `sub sp, sp, #0xa0`
/// below.
const frame_bytes: usize = 0xa0;
const frame_slots: usize = frame_bytes / 8; // 20

/// Byte offset of the saved x30 (link register) within the frame — the slot
/// the first `transfer` into a fresh context returns through. x29/x30 are the
/// last pair, at 0x90.
const lr_offset: usize = 0x98;

extern fn zruby_coroutine_transfer(current: *Context, target: *Context) callconv(.c) void;

comptime {
    // Global assembly: one leaf function, no prologue/epilogue of its own. On mach-o the
    // C symbol `zruby_coroutine_transfer` is `_zruby_coroutine_transfer` at the asm level.
    asm (
        \\.text
        \\.p2align 2
        \\.globl _zruby_coroutine_transfer
        \\_zruby_coroutine_transfer:
        \\  sub sp, sp, #0xa0
        \\  stp d8,  d9,  [sp, #0x00]
        \\  stp d10, d11, [sp, #0x10]
        \\  stp d12, d13, [sp, #0x20]
        \\  stp d14, d15, [sp, #0x30]
        \\  stp x19, x20, [sp, #0x40]
        \\  stp x21, x22, [sp, #0x50]
        \\  stp x23, x24, [sp, #0x60]
        \\  stp x25, x26, [sp, #0x70]
        \\  stp x27, x28, [sp, #0x80]
        \\  stp x29, x30, [sp, #0x90]
        \\  mov x2, sp
        \\  str x2, [x0]        // current.stack_pointer = sp
        \\  ldr x3, [x1]        // sp = target.stack_pointer
        \\  mov sp, x3
        \\  ldp d8,  d9,  [sp, #0x00]
        \\  ldp d10, d11, [sp, #0x10]
        \\  ldp d12, d13, [sp, #0x20]
        \\  ldp d14, d15, [sp, #0x30]
        \\  ldp x19, x20, [sp, #0x40]
        \\  ldp x21, x22, [sp, #0x50]
        \\  ldp x23, x24, [sp, #0x60]
        \\  ldp x25, x26, [sp, #0x70]
        \\  ldp x27, x28, [sp, #0x80]
        \\  ldp x29, x30, [sp, #0x90]
        \\  add sp, sp, #0xa0
        \\  ret
    );
}

/// Prepare `ctx` for the *currently running* context (the main thread). It has
/// a real stack already; the first `transfer` away from it fills in
/// `stack_pointer`.
pub fn initializeMain(ctx: *Context) void {
    ctx.stack_pointer = null;
}

/// Prime `ctx` so the first `transfer` into it starts executing `start` on
/// `stack`.  `stack` is the coroutine's C stack; it grows down from the
/// (16-byte-aligned) top.
pub fn initialize(ctx: *Context, start: EntryFn, stack: []u8) void {
    std.debug.assert(stack.len >= frame_bytes + 16);

    // Stack grows down; force 16-byte alignment of the top, then carve a spill frame.
    const top = (@intFromPtr(stack.ptr) + stack.len) & ~@as(usize, 0xF);
    const sp: [*]usize = @ptrFromInt(top - frame_bytes);

    // Everything zero except the return address: the reloads in `transfer` restore
    // x19–x28/fp and the SIMD regs as 0, then `ret` jumps to `start`.
    @memset(sp[0..frame_slots], 0);
    sp[lr_offset / 8] = @intFromPtr(start);

    ctx.stack_pointer = sp;
}

/// Save the running context into `current`, switch to `target`, and resume it. Returns
/// (on `current`'s stack) when some other context transfers back.
pub inline fn transfer(current: *Context, target: *Context) void {
    zruby_coroutine_transfer(current, target);
}

/// Default per-coroutine stack. Generous because native → Ruby re-entry (`callISeqMethod`
/// recursing through `run`) rides this C stack, not just the value stack.
pub const default_stack_bytes: usize = 512 * 1024;

/// An `mmap`'d C stack with a one-page guard at its low end. The stack grows
/// down, so overflowing it runs `sp` into the guard and faults instead of
/// corrupting the mapping below.
pub const MappedStack = struct {
    /// The whole mapping (guard page + usable stack), for `munmap`.
    mapping: []align(std.heap.page_size_min) u8,
    /// The part above the guard page, for a coroutine to run on.
    usable: []u8,

    pub fn map(min_stack_bytes: usize) !MappedStack {
        const page = std.heap.pageSize();
        const usable = std.mem.alignForward(usize, @max(min_stack_bytes, page), page);
        const total = usable + page; // + one guard page at the low end

        const mapping = try std.posix.mmap(
            null,
            total,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
            -1,
            0,
        );
        errdefer std.posix.munmap(mapping);

        // Guard the lowest page. `mmap` hands back a page-aligned base, exactly what
        // `mprotect` requires.
        if (std.c.mprotect(@ptrCast(mapping.ptr), page, .{}) != 0) return error.GuardPageFailed;

        return .{ .mapping = mapping, .usable = mapping[page..] };
    }

    pub fn unmap(self: MappedStack) void {
        std.posix.munmap(self.mapping);
    }
};

const testing = std.testing;

test "transfer ping-pongs control between main and a coroutine, preserving each stack" {
    // The coroutine and its scheduler (main) rendezvous through these. The coroutine
    // records a step and yields; main resumes it; repeat. If the context switch loses the
    // coroutine's stack, its loop counter `i` would not survive a yield and the counts diverge.
    const Rendezvous = struct {
        var main_ctx: Context = .{};
        var co_ctx: Context = .{};
        var steps: usize = 0;

        fn entry(from: *Context, self: *Context) callconv(.c) noreturn {
            const scheduler = from; // whoever first transferred into us: main
            var i: usize = 0;
            while (i < 3) : (i += 1) {
                steps += 1;
                transfer(self, scheduler); // yield; resumes right here when scheduled again
            }
            // Nothing will resume us after main's third transfer, but the entry must not
            // return — park forever if it is.
            while (true) transfer(self, scheduler);
        }
    };

    const stack = try testing.allocator.alloc(u8, 64 * 1024);
    defer testing.allocator.free(stack);

    initializeMain(&Rendezvous.main_ctx);
    initialize(&Rendezvous.co_ctx, Rendezvous.entry, stack);

    var pings: usize = 0;
    var i: usize = 0;
    while (i < 3) : (i += 1) {
        transfer(&Rendezvous.main_ctx, &Rendezvous.co_ctx);
        pings += 1;
    }

    // Three round trips: the coroutine ran its body three times and control came back to
    // main each time. That only holds if both stacks were preserved across every switch.
    try testing.expectEqual(@as(usize, 3), Rendezvous.steps);
    try testing.expectEqual(@as(usize, 3), pings);
}

test "a coroutine's callee-saved registers survive a round trip" {
    // The context switch's whole job is preserving callee-saved state. Force values into
    // that state across a yield: sum 1..=10 with an accumulator the compiler must keep
    // live across the `transfer` call, so it lands in a callee-saved register (x19-x28)
    // that `transfer` is responsible for spilling and reloading.
    const Summer = struct {
        var main_ctx: Context = .{};
        var co_ctx: Context = .{};
        var result: usize = 0;

        fn entry(from: *Context, self: *Context) callconv(.c) noreturn {
            var acc: usize = 0;
            var n: usize = 1;
            while (n <= 10) : (n += 1) {
                acc += n;
                transfer(self, from); // yield mid-accumulation
            }
            result = acc;
            while (true) transfer(self, from);
        }
    };

    const stack = try testing.allocator.alloc(u8, 64 * 1024);
    defer testing.allocator.free(stack);

    initializeMain(&Summer.main_ctx);
    initialize(&Summer.co_ctx, Summer.entry, stack);

    // Ten yields to accumulate, one more to run past the loop and store the result.
    var i: usize = 0;
    while (i < 11) : (i += 1) transfer(&Summer.main_ctx, &Summer.co_ctx);

    try testing.expectEqual(@as(usize, 55), Summer.result);
}

test "a coroutine runs on an mmap'd, guard-paged stack" {
    // The two tests above run on a heap-allocated stack; this one drives the primitive on
    // a real `MappedStack` — the allocation the scheduler actually uses for each thread.
    const Counter = struct {
        var main_ctx: Context = .{};
        var co_ctx: Context = .{};
        var sum: usize = 0;

        fn entry(from: *Context, self: *Context) callconv(.c) noreturn {
            var i: usize = 0;
            while (i < 5) : (i += 1) {
                sum += i; // 0+1+2+3+4 = 10
                transfer(self, from);
            }
            while (true) transfer(self, from);
        }
    };

    const stack = try MappedStack.map(default_stack_bytes);
    defer stack.unmap();

    initializeMain(&Counter.main_ctx);
    initialize(&Counter.co_ctx, Counter.entry, stack.usable);
    var i: usize = 0;
    while (i < 5) : (i += 1) transfer(&Counter.main_ctx, &Counter.co_ctx);

    try testing.expectEqual(@as(usize, 10), Counter.sum);
}

test "a deep recursion runs on the coroutine's own large stack" {
    // Confirms the entry really executes on the coroutine's own (large) mapping: recurse
    // deeply enough that it would be conspicuous on a small stack, summing on the way back
    // so the compiler cannot fold the recursion away.
    const Recur = struct {
        var main_ctx: Context = .{};
        var co_ctx: Context = .{};
        var result: usize = 0;

        fn sum(n: usize) usize {
            if (n == 0) return 0;
            return n + sum(n - 1);
        }

        fn entry(from: *Context, self: *Context) callconv(.c) noreturn {
            result = sum(2000); // 2000*2001/2 = 2_001_000
            while (true) transfer(self, from);
        }
    };

    const stack = try MappedStack.map(default_stack_bytes);
    defer stack.unmap();

    initializeMain(&Recur.main_ctx);
    initialize(&Recur.co_ctx, Recur.entry, stack.usable);
    transfer(&Recur.main_ctx, &Recur.co_ctx);

    try testing.expectEqual(@as(usize, 2_001_000), Recur.result);
}
