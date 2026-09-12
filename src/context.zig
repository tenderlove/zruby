const std = @import("std");
const VM = @import("backends/vm/interpreter.zig").VM;
const Value = @import("value.zig").Value;
const testing = std.testing;
const RException = @import("exception.zig").RException;

pub const Context = struct {
    vm: *VM,

    pub fn init(mem: std.mem.Allocator) !*Context {
        const self = try mem.create(Context);
        errdefer mem.destroy(self);
        self.* = .{ .vm = try VM.init(mem) };
        return self;
    }

    pub fn deinit(self: *Context, mem: std.mem.Allocator) void {
        self.vm.deinit(mem);
        mem.destroy(self);
    }

    pub fn eArgumentError(self: *Context) Value {
        return self.vm.rt.eArgumentError;
    }

    pub fn eCompatibilityError(self: *Context) Value {
        return self.vm.rt.eCompatibilityError;
    }

    pub fn eRegexpError(self: *Context) Value {
        return self.vm.rt.eRegexpError;
    }

    pub fn eTypeError(self: *Context) Value {
        return self.vm.rt.eTypeError;
    }

    pub fn eNameError(self: *Context) Value {
        return self.vm.rt.eNameError;
    }

    pub fn eFrozenError(self: *Context) Value {
        return self.vm.rt.eFrozenError;
    }

    pub fn eRuntimeError(self: *Context) Value {
        return self.vm.rt.eRuntimeError;
    }

    pub fn cHash(self: *Context) Value {
        return self.vm.rt.cHash;
    }

    pub fn setEnv(self: *Context, name: []const u8, value: []const u8) !void {
        try self.vm.rt.environ_map.put(name, value);
    }

    pub fn globalGet(self: *Context, name: []const u8) !Value {
        return self.vm.rt.globalGet(try self.vm.rt.intern(name));
    }

    pub fn pushIncludePath(self: *Context, spec: []const u8) !void {
        return self.vm.rt.pushIncludePath(spec);
    }

    pub fn evalString(self: *Context, allocator: std.mem.Allocator, code: []const u8) !Value {
        return try self.vm.evalString(allocator, code);
    }

    pub fn newHash(self: *Context, cap: usize) !Value {
        return try self.vm.rt.newHash(cap);
    }

    pub fn expectRaises(self: *Context, mem: std.mem.Allocator, class: Value, code: []const u8) !*RException {
        try testing.expect(class.isHeapObject());
        try testing.expectError(error.RubyException, self.vm.evalString(mem, code));
        try testing.expectEqual(class, self.vm.rt.classOf(self.vm.rt.errinfo));
        return self.vm.rt.errinfo.cast(RException);
    }
};
