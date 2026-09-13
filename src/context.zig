const std = @import("std");
const VM = @import("backends/vm/interpreter.zig").VM;
const Value = @import("value.zig").Value;
const testing = std.testing;
const RException = @import("exception.zig").RException;
const symbol = @import("symbol.zig");
const SymbolId = symbol.SymbolId;
const Scope = @import("handle.zig").Scope;
const runtime = @import("runtime.zig");
const EnsureFn = runtime.EnsureFn;
const RescueFn = runtime.RescueFn;
const Runtime = runtime.Runtime;
const RtError = runtime.Error;
const Compiler = @import("frontend/compiler.zig").Compiler;
const Function = @import("frontend/function.zig").Function;

pub const Context = struct {
    vm: *VM,

    pub fn init(mem: std.mem.Allocator) !*Context {
        if (!@import("builtin").is_test) @compileError("use initWithEnviron outside tests");
        const self = try mem.create(Context);
        errdefer mem.destroy(self);
        self.* = .{ .vm = try VM.init(mem) };
        return self;
    }

    pub fn initWithEnviron(mem: std.mem.Allocator, environ: std.process.Environ) !*Context {
        const self = try mem.create(Context);
        errdefer mem.destroy(self);
        self.* = .{ .vm = try VM.initWithEnviron(mem, environ) };
        return self;
    }

    pub fn deinit(self: *Context, mem: std.mem.Allocator) void {
        self.vm.deinit(mem);
        mem.destroy(self);
    }

    pub fn eArgumentError(self: *Context) Value {
        return self.vm.rt.eArgumentError;
    }

    pub fn cInteger(self: *Context) Value {
        return self.vm.rt.cInteger;
    }

    pub fn cObject(self: *Context) Value {
        return self.vm.rt.cObject;
    }

    pub fn mKernel(self: *Context) Value {
        return self.vm.rt.mKernel;
    }

    pub fn cModule(self: *Context) Value {
        return self.vm.rt.cModule;
    }

    pub fn cRefinement(self: *Context) Value {
        return self.vm.rt.cRefinement;
    }

    pub fn cArray(self: *Context) Value {
        return self.vm.rt.cArray;
    }

    pub fn cNumeric(self: *Context) Value {
        return self.vm.rt.cNumeric;
    }

    pub fn cNilClass(self: *Context) Value {
        return self.vm.rt.cNilClass;
    }

    pub fn cTrueClass(self: *Context) Value {
        return self.vm.rt.cTrueClass;
    }

    pub fn cFalseClass(self: *Context) Value {
        return self.vm.rt.cFalseClass;
    }

    pub fn cClass(self: *Context) Value {
        return self.vm.rt.cClass;
    }

    pub fn cBasicObject(self: *Context) Value {
        return self.vm.rt.cBasicObject;
    }

    pub fn cString(self: *Context) Value {
        return self.vm.rt.cString;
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

    pub fn eSystemStackError(self: *Context) Value {
        return self.vm.rt.eSystemStackError;
    }

    pub fn eFrozenError(self: *Context) Value {
        return self.vm.rt.eFrozenError;
    }

    pub fn eRuntimeError(self: *Context) Value {
        return self.vm.rt.eRuntimeError;
    }

    pub fn eNoMethodError(self: *Context) Value {
        return self.vm.rt.eNoMethodError;
    }

    pub fn eNotImplementedError(self: *Context) Value {
        return self.vm.rt.eNotImplementedError;
    }

    pub fn cHash(self: *Context) Value {
        return self.vm.rt.cHash;
    }

    pub fn constGet(self: *Context, id: SymbolId) ?Value {
        return self.vm.rt.constGet(id);
    }

    pub fn compileString(self: *Context, mem: std.mem.Allocator, code: []const u8) !Value {
        return try Compiler.compileString(mem, self.vm.rt, code);
    }

    pub fn compileFile(self: *Context, mem: std.mem.Allocator, io: std.Io, path: []const u8) !Value {
        return try Compiler.compileFile(mem, self.vm.rt, io, path);
    }

    pub fn eval(self: *Context, iseq: Value) !Value {
        return try self.vm.eval(iseq);
    }

    pub fn setEnv(self: *Context, name: []const u8, value: []const u8) !void {
        try self.vm.rt.environ_map.put(name, value);
    }

    pub fn globalGet(self: *Context, name: []const u8) !Value {
        return self.vm.rt.globalGet(try self.vm.rt.intern(name));
    }

    pub fn globalSet(self: *Context, name: SymbolId, value: Value) !void {
        return self.vm.rt.globalSet(name, value);
    }

    pub fn pushIncludePath(self: *Context, spec: []const u8) !void {
        return self.vm.rt.pushIncludePath(spec);
    }

    pub fn evalString(self: *Context, allocator: std.mem.Allocator, code: []const u8) !Value {
        return try self.vm.evalString(allocator, code);
    }

    pub fn evalStringWithPath(self: *Context, allocator: std.mem.Allocator, path: []const u8, code: []const u8) !Value {
        return try self.vm.evalStringWithPath(allocator, path, code);
    }

    pub fn newHash(self: *Context, cap: usize) !Value {
        return try self.vm.rt.newHash(cap);
    }

    pub fn newString(self: *Context, bytes: []const u8) !Value {
        return try self.vm.rt.newString(bytes);
    }

    pub fn intern(self: *Context, string: []const u8) !SymbolId {
        return try self.vm.rt.intern(string);
    }

    pub fn defineMethod(self: *Context, class: Value, name: []const u8, comptime f: anytype) !void {
        return try self.vm.rt.defineMethod(class, name, f);
    }

    pub fn scope(self: *Context) Scope {
        return self.vm.rt.heap.scope();
    }

    pub fn symbolCount(self: *Context) usize {
        return self.vm.rt.symbolCount();
    }

    pub fn id2name(self: *Context, id: SymbolId) []const u8 {
        return self.vm.rt.id2name(id);
    }

    pub fn funcall(self: *Context, recv: Value, id: SymbolId, args: []const Value) !Value {
        return try self.vm.rt.funcall(recv, id, args);
    }

    pub fn ensure(self: *Context, b_proc: EnsureFn, data1: Value, e_proc: EnsureFn, data2: Value) !Value {
        return try self.vm.rt.ensure(b_proc, data1, e_proc, data2);
    }

    pub fn rescueISeq(self: *Context, iseq: Value, e_proc: RescueFn, data2: Value) !Value {
        return self.vm.eval(iseq) catch |err| {
            if (err != error.RubyException) return err;
            const exception = self.vm.rt.errinfo;
            self.vm.rt.errinfo = Value.qnil;
            return e_proc(self.vm.rt, exception, data2);
        };
    }

    pub fn expectISeqRaises(self: *Context, class: Value, code: Value) !*RException {
        try testing.expect(class.isHeapObject());
        try testing.expectError(error.RubyException, self.vm.eval(code));
        try testing.expectEqual(class, self.vm.rt.classOf(self.vm.rt.errinfo));
        return self.vm.rt.errinfo.cast(RException);
    }

    pub fn expectRaises(self: *Context, mem: std.mem.Allocator, class: Value, code: []const u8) !*RException {
        try testing.expect(class.isHeapObject());
        try testing.expectError(error.RubyException, self.vm.evalString(mem, code));
        try testing.expectEqual(class, self.vm.rt.classOf(self.vm.rt.errinfo));
        return self.vm.rt.errinfo.cast(RException);
    }

    pub fn expectEnsure(self: *Context, b_proc: EnsureFn, data1: Value, class: Value) !*RException {
        const E = struct {
            ran: bool = false,
            fn cleanup(_: *Runtime, data: Value) RtError!Value {
                const x: *@This() = @ptrFromInt(data.raw());
                x.ran = true;
                return Value.qnil;
            }
        };

        var e: E = .{};
        try testing.expectError(error.RubyException, self.ensure(b_proc, data1, E.cleanup, Value.fromRaw(@intFromPtr(&e))));
        try testing.expectEqual(class, self.vm.rt.classOf(self.vm.rt.errinfo));
        return self.vm.rt.errinfo.cast(RException);
    }
};
