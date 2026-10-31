const std = @import("std");
const coroutine = @import("coroutine.zig");
const interp = @import("backends/vm/interpreter.zig");
const VM = interp.VM;
const ExecutionContext = interp.ExecutionContext;
const Value = @import("value.zig").Value;

/// A coroutine and the Ruby execution state that runs on it: its own C stack, value
/// stack and `ExecutionContext`. Every thread has a root one; Ruby `Fiber`s add more.
pub const FiberState = struct {
    ec: ExecutionContext,
    value_stack: []Value,
    cstack: coroutine.MappedStack,
    context: coroutine.Context = .{},

    pub const Sizes = struct {
        /// In `Value`s.
        value_stack: usize = VM.stack_size,
        cstack_bytes: usize = coroutine.default_stack_bytes,
    };

    /// Initialized in place: `context` must not move once `entry` is set up on it.
    pub fn init(self: *FiberState, mem: std.mem.Allocator, sizes: Sizes, entry: coroutine.EntryFn) !void {
        const value_stack = try mem.alloc(Value, sizes.value_stack);
        errdefer mem.free(value_stack);
        @memset(std.mem.sliceAsBytes(value_stack), Value.undef_fill_byte);

        const cstack = try coroutine.MappedStack.map(sizes.cstack_bytes);
        errdefer cstack.unmap();

        self.* = .{
            .ec = .{ .stack = value_stack },
            .value_stack = value_stack,
            .cstack = cstack,
        };
        @memset(std.mem.sliceAsBytes(&self.ec.regs), Value.undef_fill_byte);
        coroutine.initialize(&self.context, entry, cstack.usable);
    }

    pub fn deinit(self: *FiberState, mem: std.mem.Allocator) void {
        mem.free(self.value_stack);
        self.cstack.unmap();
        self.ec.deinit(mem);
    }
};
