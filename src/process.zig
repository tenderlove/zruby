const std = @import("std");
const VM = @import("backends/vm/interpreter.zig").VM;
const ExecutionContext = @import("backends/vm/interpreter.zig").ExecutionContext;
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
const builtins = @import("builtins.zig");
const builtins_data = @import("builtins_data");
const embedded = @import("embedded.zig");
const Gc = @import("gc.zig").Gc;
const Heap = @import("heap.zig").Heap;
const Shared = @import("shared.zig").Shared;
const handle = @import("handle.zig");
const sampler = @import("sampler.zig");
const Preemption = @import("scheduler.zig").Preemption;
const build_options = @import("build_options");

pub const Process = struct {
    shared: *Shared,
    /// The main Ractor's VM.
    vm: *VM,
    interpreter: sampler.Target,

    pub const Options = struct {
        preemption: Preemption = .default,
        stress_boot: bool = false,
    };

    /// Tests get no preemption unless they ask, so thread interleaving stays
    /// cooperative and repeatable.
    pub const test_options: Options = .{ .preemption = .none };

    pub fn init(mem: std.mem.Allocator) !*Process {
        return initWithOptions(mem, test_options);
    }

    pub fn initWithOptions(mem: std.mem.Allocator, options: Options) !*Process {
        if (!@import("builtin").is_test) @compileError("use initWithEnviron outside tests");
        const gc = try Gc.init(mem);
        return initWithEnvironAndGc(mem, std.testing.io, std.testing.environ, gc, options);
    }

    pub fn initWithGc(mem: std.mem.Allocator, gc: *Gc) !*Process {
        if (!@import("builtin").is_test) @compileError("use initWithEnviron outside tests");
        return initWithEnvironAndGc(mem, std.testing.io, std.testing.environ, gc, test_options);
    }

    pub fn initWithEnviron(mem: std.mem.Allocator, io: std.Io, environ: std.process.Environ) !*Process {
        const gc = try Gc.init(mem);
        return initWithEnvironAndGc(mem, io, environ, gc, .{});
    }

    fn initWithEnvironAndGc(mem: std.mem.Allocator, io: std.Io, environ: std.process.Environ, gc: *Gc, options: Options) !*Process {
        const self = try mem.create(Process);
        errdefer mem.destroy(self);

        const shared = Shared.init(mem, gc) catch |err| {
            gc.deinit(mem);
            return err;
        };
        errdefer shared.deinit(mem);

        const rt = try Runtime.init(mem, shared, io, options.preemption);
        const vm = rt.vm;
        self.* = .{ .shared = shared, .vm = vm, .interpreter = sampler.Target.current() };

        try rt.bootstrap(environ);

        gc.register(shared);

        const primitive = @import("primitive.zig");
        const data = if (primitive.test_builtins) builtins_data.test_data else builtins_data.release_data;
        shared.lazy_builtins = if (primitive.test_builtins)
            embedded.fromGenerated(builtins_data.test_lazy_builtins_blob, &builtins_data.test_lazy_builtins_entries)
        else
            embedded.fromGenerated(builtins_data.release_lazy_builtins_blob, &builtins_data.release_lazy_builtins_entries);
        shared.embedded = if (primitive.test_builtins)
            embedded.fromGenerated(builtins_data.test_embedded_blob, &builtins_data.test_embedded_entries)
        else
            embedded.fromGenerated(builtins_data.release_embedded_blob, &builtins_data.release_embedded_entries);
        const quiet_boot = @hasField(Gc, "gc_stress") and !options.stress_boot;
        const gc_stress = if (quiet_boot) gc.gc_stress else false;
        if (quiet_boot) gc.gc_stress = false;
        try builtins.load(vm, data);
        if (quiet_boot) gc.gc_stress = gc_stress;
        vm.rt.booting = false;
        try vm.rt.checkBuiltinSignatures();
        try vm.rt.checkExactAncestors();
        try @import("capi/bridge.zig").initGlobals(rt);
        return self;
    }

    pub fn deinit(self: *Process, mem: std.mem.Allocator) void {
        self.shared.deinit(mem);
        mem.destroy(self);
    }

    pub fn captureStacks(self: *Process, buf: *sampler.StackBuffer) !sampler.Snapshot {
        return sampler.capture(&self.vm.rt.scheduler, self.interpreter, buf);
    }

    pub fn symbolName(self: *Process, id: SymbolId) []const u8 {
        return self.vm.rt.id2name(id);
    }

    pub fn getVm(self: *Process) *VM {
        return self.vm;
    }

    pub fn eArgumentError(self: *Process) Value {
        return self.vm.rt.eArgumentError;
    }

    pub fn cInteger(self: *Process) Value {
        return self.vm.rt.cInteger;
    }

    pub fn cObject(self: *Process) Value {
        return self.vm.rt.cObject;
    }

    pub fn mKernel(self: *Process) Value {
        return self.vm.rt.mKernel;
    }

    pub fn cModule(self: *Process) Value {
        return self.vm.rt.cModule;
    }

    pub fn cRefinement(self: *Process) Value {
        return self.vm.rt.cRefinement;
    }

    pub fn cArray(self: *Process) Value {
        return self.vm.rt.cArray;
    }

    pub fn cNumeric(self: *Process) Value {
        return self.vm.rt.cNumeric;
    }

    pub fn cNilClass(self: *Process) Value {
        return self.vm.rt.cNilClass;
    }

    pub fn cTrueClass(self: *Process) Value {
        return self.vm.rt.cTrueClass;
    }

    pub fn cFalseClass(self: *Process) Value {
        return self.vm.rt.cFalseClass;
    }

    pub fn cClass(self: *Process) Value {
        return self.vm.rt.cClass;
    }

    pub fn cBasicObject(self: *Process) Value {
        return self.vm.rt.cBasicObject;
    }

    pub fn cString(self: *Process) Value {
        return self.vm.rt.cString;
    }

    pub fn eCompatibilityError(self: *Process) Value {
        return self.vm.rt.eCompatibilityError;
    }

    pub fn eRegexpError(self: *Process) Value {
        return self.vm.rt.eRegexpError;
    }

    pub fn eSyntaxError(self: *Process) Value {
        return self.vm.rt.eSyntaxError;
    }

    pub fn eTypeError(self: *Process) Value {
        return self.vm.rt.eTypeError;
    }

    pub fn eNameError(self: *Process) Value {
        return self.vm.rt.eNameError;
    }

    pub fn eSystemStackError(self: *Process) Value {
        return self.vm.rt.eSystemStackError;
    }

    pub fn eFrozenError(self: *Process) Value {
        return self.vm.rt.eFrozenError;
    }

    pub fn eRuntimeError(self: *Process) Value {
        return self.vm.rt.eRuntimeError;
    }

    pub fn eNoMethodError(self: *Process) Value {
        return self.vm.rt.eNoMethodError;
    }

    pub fn eIOError(self: *Process) Value {
        return self.vm.rt.eIOError;
    }

    pub fn eNotImplementedError(self: *Process) Value {
        return self.vm.rt.eNotImplementedError;
    }

    pub fn cHash(self: *Process) Value {
        return self.vm.rt.cHash;
    }

    pub fn constGet(self: *Process, id: SymbolId) ?Value {
        return self.vm.rt.constGet(id);
    }

    pub fn compileCFG(self: *Process, mem: std.mem.Allocator, code: []const u8, path: []const u8) !*Function {
        return try Compiler.compileCFG(mem, code, path, .{ .sealed = !self.vm.rt.relaxed, .frozen_string_literal = self.vm.rt.frozen_string_literal });
    }

    /// With `record_passes`, each function keeps its graph after every pass.
    pub fn compileCFGReporting(self: *Process, mem: std.mem.Allocator, code: []const u8, path: []const u8, message: *?[]const u8, record_passes: bool) !*Function {
        return try Compiler.compileCFGReporting(mem, code, path, .{ .sealed = !self.vm.rt.relaxed, .frozen_string_literal = self.vm.rt.frozen_string_literal, .record_passes = record_passes }, message);
    }

    pub fn compileStringWithPath(self: *Process, mem: std.mem.Allocator, path: []const u8, code: []const u8) !Value {
        return try Compiler.compileStringWithPath(mem, self.vm.rt, path, code);
    }

    // Compile string to ISeq
    pub fn compileString(self: *Process, mem: std.mem.Allocator, code: []const u8) !Value {
        return try Compiler.compileString(mem, self.vm.rt, code);
    }

    /// The main program, under `-n`/`-p` when given.
    pub fn compileMainString(self: *Process, mem: std.mem.Allocator, code: []const u8, path: []const u8, command_line: Compiler.CommandLine) !Value {
        return try Compiler.compileMainString(mem, self.vm.rt, code, path, command_line);
    }

    pub fn compileMainFile(self: *Process, mem: std.mem.Allocator, io: std.Io, path: []const u8, command_line: Compiler.CommandLine) !Value {
        return try Compiler.compileMainFile(mem, self.vm.rt, io, path, command_line);
    }

    // Compile file to ISeq
    pub fn compileFile(self: *Process, mem: std.mem.Allocator, io: std.Io, path: []const u8) !Value {
        return try Compiler.compileFile(mem, self.vm.rt, io, path);
    }

    pub fn eval(self: *Process, iseq: Value) !Value {
        return try self.vm.eval(iseq);
    }

    /// `ZRUBY_RELAXED`, which is read during boot and so can't be set after it.
    pub fn setRelaxed(self: *Process) void {
        self.vm.rt.relaxed = true;
    }

    pub fn setEnv(self: *Process, name: []const u8, value: []const u8) !void {
        self.vm.rt.lockEnv();
        defer self.vm.rt.unlockEnv();
        try self.vm.rt.shared.environ_map.put(name, value);
    }

    pub fn globalGet(self: *Process, name: []const u8) !Value {
        return self.vm.rt.globalGet(try self.vm.rt.intern(name));
    }

    pub fn globalSet(self: *Process, name: SymbolId, value: Value) !void {
        return self.vm.rt.globalSet(name, value);
    }

    pub fn pushIncludePath(self: *Process, spec: []const u8) !void {
        return self.vm.rt.pushIncludePath(spec);
    }

    pub fn pushLibraryPath(self: *Process, io: std.Io) !void {
        return self.vm.rt.pushLibraryPath(io);
    }

    pub fn pushArgv(self: *Process, arg: []const u8) !void {
        return self.vm.rt.pushArgv(arg);
    }

    pub fn evalString(self: *Process, allocator: std.mem.Allocator, code: []const u8) !Value {
        return try self.vm.evalString(allocator, code);
    }

    pub fn evalStringWithPath(self: *Process, allocator: std.mem.Allocator, path: []const u8, code: []const u8) !Value {
        return try self.vm.evalStringWithPath(allocator, path, code);
    }

    pub fn newHash(self: *Process, cap: usize) !Value {
        return try self.vm.rt.newHash(cap);
    }

    pub fn newString(self: *Process, bytes: []const u8) !Value {
        return try self.vm.rt.newString(bytes);
    }

    pub fn newScope(self: *Process) handle.Scope {
        return self.vm.rt.newScope();
    }

    // TODO: nobody should use this...
    pub fn runtime(self: *Process) *Runtime {
        return self.vm.rt;
    }

    /// Test-support: the running thread's handle stack, for asserting on the
    /// scope/mark behavior that `Local`/`Scope` build on.
    pub fn handleStack(self: *Process) *ExecutionContext.HandleStack {
        return self.vm.ec.handleStack();
    }

    pub fn intern(self: *Process, string: []const u8) !SymbolId {
        return try self.vm.rt.intern(string);
    }

    pub fn defineMethod(self: *Process, class: Value, name: []const u8, comptime f: anytype) !void {
        return try self.vm.rt.defineMethod(class, name, f);
    }

    pub fn defineFrozenMethod(self: *Process, class: Value, name: []const u8, comptime f: anytype) !void {
        return try self.vm.rt.defineFrozenMethod(class, name, f);
    }

    pub fn scope(self: *Process) Scope {
        return self.vm.rt.newScope();
    }

    pub fn symbolCount(self: *Process) usize {
        return self.vm.rt.symbolCount();
    }

    pub fn id2name(self: *Process, id: SymbolId) []const u8 {
        return self.vm.rt.id2name(id);
    }

    pub fn funcall(self: *Process, recv: Value, id: SymbolId, args: []const Value) !Value {
        return try self.vm.rt.funcall(recv, id, args);
    }

    pub fn ensure(self: *Process, b_proc: EnsureFn, data1: Value, e_proc: EnsureFn, data2: Value) !Value {
        return try self.vm.rt.ensure(b_proc, data1, e_proc, data2);
    }

    pub fn runEndProcs(self: *Process, report: RescueFn, data: Value) bool {
        return self.vm.rt.runEndProcs(report, data);
    }

    pub fn rescueISeq(self: *Process, iseq: Value, e_proc: RescueFn, data2: Value) !Value {
        return self.vm.eval(iseq) catch |err| {
            if (err != error.RubyException) return err;
            const exception = self.vm.ec.errinfo;
            self.vm.ec.errinfo = Value.qnil;
            return e_proc(self.vm.rt, exception, data2);
        };
    }

    pub fn require(self: *Process, feature: []const u8) !Value {
        const hscope = self.newScope();
        defer hscope.release();
        const str = hscope.holdRef(try self.newString(feature));
        const req_id = try self.intern("require");
        return self.funcall(self.runtime().top_self, req_id, &.{str.get()});
    }

    pub fn requireRescue(self: *Process, feature: []const u8, e_proc: RescueFn, data2: Value) !Value {
        const hscope = self.newScope();
        defer hscope.release();
        const str = hscope.holdRef(try self.newString(feature));
        const req_id = try self.intern("require");
        return self.funcall(self.runtime().top_self, req_id, &.{str.get()}) catch |err| {
            if (err != error.RubyException) return err;
            const exception = self.vm.ec.errinfo;
            self.vm.ec.errinfo = Value.qnil;
            return e_proc(self.vm.rt, exception, data2);
        };
    }

    pub fn enableLazyGems(self: *Process) !void {
        return self.callFeatureLoader("enable_gems");
    }

    pub fn autoloadDidYouMean(self: *Process) !void {
        return self.callFeatureLoader("autoload_did_you_mean");
    }

    fn callFeatureLoader(self: *Process, name: []const u8) !void {
        const rt = self.runtime();
        const fl_id = try rt.intern("FeatureLoader");
        const fl = rt.mRubyVM.cast(@import("class.zig").RClass).constGet(fl_id).?;
        _ = try rt.callRuby(fl, name, &.{});
    }

    pub fn expectISeqRaises(self: *Process, class: Value, code: Value) !*RException {
        try testing.expect(class.isHeapObject());
        // Held across `eval`: a by-value copy would go stale if the program relocates the
        // class (compaction), leaving this comparing a pre-move address against the live one.
        const sc = self.vm.rt.newScope();
        defer sc.release();
        const cls = sc.holdRef(class);
        try testing.expectError(error.RubyException, self.vm.eval(code));
        try testing.expectEqual(cls.get(), self.vm.rt.classOf(self.vm.ec.errinfo));
        return self.vm.ec.errinfo.cast(RException);
    }

    pub fn expectRaises(self: *Process, mem: std.mem.Allocator, class: Value, code: []const u8) !*RException {
        try testing.expect(class.isHeapObject());
        // Held across `evalString`: see `expectISeqRaises`.
        const sc = self.vm.rt.newScope();
        defer sc.release();
        const cls = sc.holdRef(class);
        try testing.expectError(error.RubyException, self.vm.evalString(mem, code));
        try testing.expectEqual(cls.get(), self.vm.rt.classOf(self.vm.ec.errinfo));
        return self.vm.ec.errinfo.cast(RException);
    }

    pub fn expectEnsure(self: *Process, b_proc: EnsureFn, data1: Value, class: Value) !*RException {
        const E = struct {
            ran: bool = false,
            fn cleanup(_: *Runtime, data: Value) RtError!Value {
                const x: *@This() = @ptrFromInt(data.raw());
                x.ran = true;
                return Value.qnil;
            }
        };

        var e: E = .{};
        // Held across `ensure` (which runs Ruby): see `expectISeqRaises`.
        const sc = self.vm.rt.newScope();
        defer sc.release();
        const cls = sc.holdRef(class);
        try testing.expectError(error.RubyException, self.ensure(b_proc, data1, E.cleanup, Value.fromRaw(@intFromPtr(&e))));
        try testing.expectEqual(cls.get(), self.vm.rt.classOf(self.vm.ec.errinfo));
        return self.vm.ec.errinfo.cast(RException);
    }

    pub fn allocationCount(self: *Process) u64 {
        return self.vm.rt.heap.allocation_count;
    }
};

test "booting under gc-stress holds every allocation" {
    if (!build_options.gc_stress) return error.SkipZigTest;
    const mem = testing.allocator;
    const vm = try Process.initWithOptions(mem, .{ .preemption = .none, .stress_boot = true });
    defer vm.deinit(mem);
    try testing.expectEqual(Value.fromInt(3), try vm.evalString(mem, "1 + 2"));
}
