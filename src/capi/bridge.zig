const std = @import("std");
const runtime = @import("../runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("../value.zig").Value;
const object = @import("../object.zig");
const ObjectHeader = object.ObjectHeader;
const RString = @import("../string.zig").RString;
const RRange = @import("../range.zig").RRange;
const lir = @import("../backends/vm/lir.zig");
const RArray = @import("../array.zig").RArray;
const hash_mod = @import("../hash.zig");
const RHash = hash_mod.RHash;
const RClass = @import("../class.zig").RClass;
const RNumeric = @import("../numeric.zig").RNumeric;
const RFloat = @import("../numeric.zig").RFloat;
const RException = @import("../exception.zig").RException;
const RMethod = @import("../method.zig").RMethod;
const RMethodObj = @import("../method.zig").RMethodObj;
const RMethodDef = @import("../method.zig").RMethodDef;
const RBlock = @import("../method.zig").RBlock;
const data_mod = @import("../data.zig");
const RData = data_mod.RData;
const CRbDataType = data_mod.CRbDataType;
const bignum = @import("../bignum.zig");
const RBignum = bignum.RBignum;
const encoding = @import("../encoding.zig");
const REncoding = encoding.REncoding;
const onig = encoding.onig;
const errno_mod = @import("../errno.zig");
const VM = @import("../backends/vm/interpreter.zig").VM;
const hp = @import("handle_pool.zig");
const HandlePool = hp.HandlePool;
const Gc = @import("../gc.zig").Gc;
const HandleSlot = hp.HandleSlot;
const io_mod = @import("../io.zig");
const RIO = io_mod.RIO;
const blocking_mod = @import("../blocking.zig");
const SymbolId = @import("../symbol.zig").SymbolId;

pub const CCallFrame = struct {
    prev: ?*CCallFrame = null,
    entry_sp: usize,
};

pub inline fn readSp() usize {
    return @frameAddress();
}

/// The runtime of the Ruby code that called into C on this thread.
threadlocal var active_rt: ?*Runtime = null;

/// What `rb_gc_mark` uses when marking runs on a thread that never called
/// into C, such as an MMTk GC worker. Refreshed whenever a `Shared` begins
/// root scanning and cleared before `Shared.deinit` frees its `HandlePool`.
var mark_pool: std.atomic.Value(?*HandlePool) = .init(null);

/// Enabled lazily during a collection only if a C `dmark` callback calls
/// `toCValueWhileMarking`, so normal collections skip per-object hash lookups.
pub var track_moves: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

pub fn setMarkPool(pool: ?*HandlePool) void {
    mark_pool.store(pool, .release);
}

pub fn objectMoved(from: usize, to: usize) void {
    if (mark_pool.load(.acquire)) |pool| pool.objectMoved(from, to);
}

pub fn detachShared(shared: *@import("../shared.zig").Shared) void {
    if (active_rt) |rt| {
        if (rt.shared == shared) active_rt = null;
    }
    _ = mark_pool.cmpxchgStrong(&shared.c_handles, null, .acq_rel, .monotonic);
}

pub fn getActiveRuntime() *Runtime {
    return active_rt orelse @panic("C-API function called outside of active ZRuby runtime");
}

pub fn setActiveRuntime(rt: ?*Runtime) void {
    active_rt = rt;
}

pub fn setCurrentRuntime(rt: ?*Runtime) void {
    active_rt = rt;
}

pub fn detachRuntime(rt: *Runtime) void {
    if (active_rt == rt) active_rt = null;
}

pub export fn zruby_current_jmp_slot() callconv(.c) ?*?*anyopaque {
    const rt = active_rt orelse return null;
    return &rt.ec().c_jmp_buf;
}

/// The handle stack's depth where a jump point is set. A raise that longjmps back
/// to it skips the `defer scope.release()` of every Zig frame in between, so the
/// landing cuts the stack back to here with `zruby_handle_reset`.
pub export fn zruby_handle_mark() callconv(.c) u32 {
    const rt = active_rt orelse return 0;
    return rt.ec().handleStack().len;
}

pub export fn zruby_handle_reset(mark: u32) callconv(.c) void {
    const rt = active_rt orelse return;
    const stack = rt.ec().handleStack();
    if (stack.len > mark) stack.len = mark;
}

extern fn zruby_call_c_func(
    func_ptr: *const anyopaque,
    arity: c_int,
    argc: c_int,
    recv: usize,
    argv: ?[*]const usize,
    out_val: *usize,
) c_int;

extern fn zruby_call_block_func(
    func_ptr: *const anyopaque,
    yielded: usize,
    data2: usize,
    argc: c_int,
    argv: ?[*]const usize,
    blockarg: usize,
    out_val: *usize,
) c_int;

extern fn zruby_raise_jump() noreturn;

fn raiseErr(rt: *Runtime, err: Error) noreturn {
    if (err == error.OutOfMemory) {
        const msg = rt.newString("Out of memory") catch Value.qnil;
        rt.ec().errinfo = RException.init(rt, rt.eRuntimeError, msg) catch Value.qnil;
    } else if (err == error.NotImplemented) {
        const msg = rt.newString("not implemented") catch Value.qnil;
        rt.ec().errinfo = RException.init(rt, rt.eNotImplementedError, msg) catch Value.qnil;
    }
    zruby_raise_jump();
}

inline fn unwrap(rt: *Runtime, res: Error!Value) Value {
    return res catch |err| raiseErr(rt, err);
}

inline fn unwrapVoid(rt: *Runtime, res: Error!void) void {
    res catch |err| raiseErr(rt, err);
}

inline fn unwrapOpt(rt: *Runtime, res: anytype) @typeInfo(@TypeOf(res)).error_union.payload {
    return res catch |err| raiseErr(rt, err);
}

inline fn unwrapSym(rt: *Runtime, res: anytype) SymbolId {
    return res catch |err| raiseErr(rt, err);
}

inline fn toVal(rt: *Runtime, c_val: usize) Value {
    return rt.shared.c_handles.toValue(c_val);
}

/// `toVal` for functions that only look at the object, so they work on a thread with
/// no runtime, like an MMTk worker running a `dmark`. A `dmark` can also find objects
/// that already moved, so this follows them.
fn readVal(c_val: usize) Value {
    const val = handlePool().toValue(c_val);
    return if (current_mark_visit != null and val.isHeapObject()) Gc.forwarded(val) else val;
}

/// `val.realClassOf()` for a `val` from `readVal`.
fn readRealClass(val: Value) Value {
    if (current_mark_visit == null) return val.realClassOf();
    var cls = Gc.forwarded(val.classOf());
    while (cls.isFakeClass()) cls = Gc.forwarded(cls.cast(RClass).getSuper());
    return cls;
}

fn handlePool() *HandlePool {
    if (active_rt) |rt| return &rt.shared.c_handles;
    return mark_pool.load(.acquire) orelse @panic("C-API function called outside of active ZRuby runtime");
}

inline fn toC(rt: *Runtime, val: Value) usize {
    return rt.shared.c_handles.toCValue(rt, val) catch raiseErr(rt, error.OutOfMemory);
}

inline fn toGlobalC(rt: *Runtime, val: Value) usize {
    return rt.shared.c_handles.toGlobalCValue(rt, val) catch raiseErr(rt, error.OutOfMemory);
}

inline fn markDirtyStrings(rt: *Runtime) usize {
    return rt.ec().c_dirty_strings.items.len;
}

inline fn flushDirtyStringsSince(rt: *Runtime, mark: usize) void {
    rt.shared.c_handles.flushDirtySince(&rt.ec().c_dirty_strings, mark);
}

inline fn syncStringRead(rt: *Runtime, c_val: usize) void {
    if (rt.ec().c_dirty_strings.items.len != 0) {
        rt.shared.c_handles.syncStringPtr(c_val, null);
    }
}

inline fn syncAllDirtyStrings(rt: *Runtime) void {
    const dirty = rt.ec().c_dirty_strings.items;
    if (dirty.len != 0) rt.shared.c_handles.syncDirty(dirty);
}

// Exported global variables for C extensions
pub export var rb_cBasicObject: usize = 0;
pub export var rb_cObject: usize = 0;
pub export var rb_cModule: usize = 0;
pub export var rb_cClass: usize = 0;
pub export var rb_cArray: usize = 0;
pub export var rb_cHash: usize = 0;
pub export var rb_cString: usize = 0;
pub export var rb_cSymbol: usize = 0;
pub export var rb_cInteger: usize = 0;
pub export var rb_cFloat: usize = 0;
pub export var rb_cNumeric: usize = 0;
pub export var rb_cNilClass: usize = 0;
pub export var rb_cTrueClass: usize = 0;
pub export var rb_cFalseClass: usize = 0;
pub export var rb_cProc: usize = 0;
pub export var rb_cRegexp: usize = 0;
pub export var rb_cRange: usize = 0;
pub export var rb_cStruct: usize = 0;
pub export var rb_cIO: usize = 0;
pub export var rb_cFile: usize = 0;
pub export var rb_stdin: usize = 0;
pub export var rb_stdout: usize = 0;
pub export var rb_stderr: usize = 0;
pub export var rb_cTime: usize = 0;
pub export var rb_cRational: usize = 0;
pub export var rb_cComplex: usize = 0;
pub export var rb_cRandom: usize = 0;
pub export var rb_cEncoding: usize = 0;

pub export var rb_mKernel: usize = 0;
pub export var rb_mComparable: usize = 0;
pub export var rb_mEnumerable: usize = 0;
pub export var rb_mErrno: usize = 0;
pub export var rb_mWaitReadable: usize = 0;
pub export var rb_mWaitWritable: usize = 0;
pub export var ruby_verbose: usize = hp.c_qfalse;

pub export var rb_eException: usize = 0;
pub export var rb_eStandardError: usize = 0;
pub export var rb_eRuntimeError: usize = 0;
pub export var rb_eTypeError: usize = 0;
pub export var rb_eArgError: usize = 0;
pub export var rb_eIndexError: usize = 0;
pub export var rb_eKeyError: usize = 0;
pub export var rb_eRangeError: usize = 0;
pub export var rb_eFloatDomainError: usize = 0;
pub export var rb_eNameError: usize = 0;
pub export var rb_eNoMethodError: usize = 0;
pub export var rb_eNotImpError: usize = 0;
pub export var rb_eFrozenError: usize = 0;
pub export var rb_eZeroDivError: usize = 0;
pub export var rb_eIOError: usize = 0;
pub export var rb_eEOFError: usize = 0;
pub export var rb_eSystemCallError: usize = 0;
pub export var rb_eEncodingError: usize = 0;
pub export var rb_eEncCompatError: usize = 0;
pub export var rb_eNoMemError: usize = 0;
pub export var rb_eSysStackError: usize = 0;

pub export var rb_rs: usize = Value.qnil.raw();
pub export var rb_default_rs: usize = Value.qnil.raw();
pub export var rb_output_rs: usize = Value.qnil.raw();
pub export var rb_output_fs: usize = Value.qnil.raw();

pub fn initGlobals(rt: *Runtime) !void {
    setActiveRuntime(rt);
    setMarkPool(&rt.shared.c_handles);

    const makeGlobal = struct {
        fn call(r: *Runtime, v: Value) !usize {
            if (!v.isHeapObject()) return hp.immediateToC(v);
            const idx = try r.shared.c_handles.acquireIndex(r, v);
            const slot = r.shared.c_handles.slotAt(idx);
            slot.slot_flags |= hp.FLAG_GLOBAL | hp.FLAG_MARKED;
            return HandlePool.encodeHandle(idx);
        }
    }.call;

    const topConst = struct {
        fn get(r: *Runtime, name: []const u8, fallback: Value) Value {
            const id = r.intern(name) catch return fallback;
            return r.cObject.cast(RClass).constGet(id) orelse fallback;
        }
    }.get;

    rb_cBasicObject = try makeGlobal(rt, rt.cBasicObject);
    rb_cObject = try makeGlobal(rt, rt.cObject);
    rb_cModule = try makeGlobal(rt, rt.cModule);
    rb_cClass = try makeGlobal(rt, rt.cClass);
    rb_cArray = try makeGlobal(rt, rt.cArray);
    rb_cHash = try makeGlobal(rt, rt.cHash);
    rb_cString = try makeGlobal(rt, rt.cString);
    rb_cSymbol = try makeGlobal(rt, rt.cSymbol);
    rb_cInteger = try makeGlobal(rt, rt.cInteger);
    rb_cFloat = try makeGlobal(rt, rt.cFloat);
    rb_cNumeric = try makeGlobal(rt, rt.cNumeric);
    rb_cNilClass = try makeGlobal(rt, rt.cNilClass);
    rb_cTrueClass = try makeGlobal(rt, rt.cTrueClass);
    rb_cFalseClass = try makeGlobal(rt, rt.cFalseClass);
    rb_cProc = try makeGlobal(rt, rt.cProc);
    rb_cRegexp = try makeGlobal(rt, rt.cRegexp);
    rb_cRange = try makeGlobal(rt, rt.cRange);
    rb_cStruct = try makeGlobal(rt, topConst(rt, "Struct", rt.cObject));
    rb_cIO = try makeGlobal(rt, rt.cIO);
    rb_cFile = try makeGlobal(rt, topConst(rt, "File", rt.cIO));
    rb_stdin = try makeGlobal(rt, topConst(rt, "STDIN", Value.qnil));
    rb_stdout = try makeGlobal(rt, topConst(rt, "STDOUT", Value.qnil));
    rb_stderr = try makeGlobal(rt, topConst(rt, "STDERR", Value.qnil));
    rb_cTime = try makeGlobal(rt, topConst(rt, "Time", rt.cObject));
    rb_cEncoding = try makeGlobal(rt, rt.cEncoding);

    rb_mKernel = try makeGlobal(rt, rt.mKernel);
    rb_mComparable = try makeGlobal(rt, topConst(rt, "Comparable", rt.mKernel));
    rb_mEnumerable = try makeGlobal(rt, topConst(rt, "Enumerable", rt.mKernel));
    rb_mErrno = try makeGlobal(rt, rt.mErrno);
    const id_wr = try rt.intern("WaitReadable");
    rb_mWaitReadable = try makeGlobal(rt, rt.cIO.cast(RClass).constGet(id_wr) orelse rt.mKernel);
    const id_ww = try rt.intern("WaitWritable");
    rb_mWaitWritable = try makeGlobal(rt, rt.cIO.cast(RClass).constGet(id_ww) orelse rt.mKernel);

    rb_eException = try makeGlobal(rt, rt.cException);
    rb_eStandardError = try makeGlobal(rt, rt.eStandardError);
    rb_eRuntimeError = try makeGlobal(rt, rt.eRuntimeError);
    rb_eTypeError = try makeGlobal(rt, rt.eTypeError);
    rb_eArgError = try makeGlobal(rt, rt.eArgumentError);
    rb_eIndexError = try makeGlobal(rt, rt.eIndexError);
    rb_eKeyError = try makeGlobal(rt, topConst(rt, "KeyError", rt.eIndexError));
    rb_eRangeError = try makeGlobal(rt, rt.eRangeError);
    rb_eFloatDomainError = try makeGlobal(rt, rt.eFloatDomainError);
    rb_cRational = try makeGlobal(rt, rt.cRational);
    rb_cComplex = try makeGlobal(rt, rt.cComplex);
    rb_cRandom = try makeGlobal(rt, rt.cRandom);
    rb_eNameError = try makeGlobal(rt, rt.eNameError);
    rb_eNoMethodError = try makeGlobal(rt, rt.eNoMethodError);
    rb_eNotImpError = try makeGlobal(rt, rt.eNotImplementedError);
    rb_eFrozenError = try makeGlobal(rt, rt.eFrozenError);
    rb_eZeroDivError = try makeGlobal(rt, rt.eZeroDivisionError);
    rb_eIOError = try makeGlobal(rt, rt.eIOError);
    rb_eEOFError = try makeGlobal(rt, topConst(rt, "EOFError", rt.eIOError));
    rb_eSystemCallError = try makeGlobal(rt, rt.eSystemCallError);
    rb_eEncodingError = try makeGlobal(rt, rt.eEncodingError);
    rb_eEncCompatError = try makeGlobal(rt, rt.eCompatibilityError);
    rb_eNoMemError = try makeGlobal(rt, topConst(rt, "NoMemoryError", rt.cException));
    rb_eSysStackError = try makeGlobal(rt, rt.eSystemStackError);

    const scope = rt.newScope();
    defer scope.release();
    const def_rs = scope.holdRef(try rt.newFrozenString("\n"));
    rb_default_rs = try makeGlobal(rt, def_rs.get());
    const cur_rs = rt.globalGet(.@"$/");
    if (cur_rs.isNil()) {
        try rt.globalSet(.@"$/", def_rs.get());
        rb_rs = rb_default_rs;
    } else {
        rb_rs = try makeGlobal(rt, cur_rs);
    }
    rb_output_rs = Value.qnil.raw();
    rb_output_fs = Value.qnil.raw();
}

pub fn onGlobalSet(rt: *Runtime, id: SymbolId, val: Value) void {
    const slot: *usize = switch (id) {
        .@"$/" => &rb_rs,
        else => return,
    };
    if (!val.isHeapObject()) {
        slot.* = val.raw();
    } else if (rt.shared.c_handles.acquireGlobalIndex(rt, val)) |idx| {
        slot.* = HandlePool.encodeHandle(idx);
    } else |_| {}
}

pub fn callCExt(vm: *VM, def: *RMethodDef, recv: Value, args: []const Value) Error!Value {
    const rt = vm.rt;
    const prev_rt = active_rt;
    setActiveRuntime(rt);
    defer setActiveRuntime(prev_rt);

    const c_recv = try rt.shared.c_handles.toCValue(rt, recv);

    var c_frame = CCallFrame{
        .prev = vm.ec.c_call_frame,
        .entry_sp = readSp(),
    };
    vm.ec.c_call_frame = &c_frame;
    defer vm.ec.c_call_frame = c_frame.prev;
    const dirty_mark = markDirtyStrings(rt);
    defer flushDirtyStringsSince(rt, dirty_mark);

    var c_args_buf: [16]usize = undefined;
    var c_args_heap: ?[]usize = null;
    defer if (c_args_heap) |h| rt.mem.free(h);

    const c_args: []usize = if (args.len <= 16)
        c_args_buf[0..args.len]
    else blk: {
        const h = try rt.mem.alloc(usize, args.len);
        c_args_heap = h;
        break :blk h;
    };

    for (args, 0..) |arg, i| {
        c_args[i] = try rt.shared.c_handles.toCValue(rt, arg);
    }

    var actual_argc: c_int = @intCast(args.len);
    var actual_argv: ?[*]const usize = if (c_args.len > 0) c_args.ptr else null;
    var single_arg_buf: [1]usize = undefined;

    // The Array below can move `def`.
    const func = def.code.func;
    const arity = def._arity;
    if (arity == -2) {
        const ary = try RArray.init(rt, args.len, rt.cArray);
        for (args) |arg| {
            try ary.cast(RArray).push(rt, arg);
        }
        single_arg_buf[0] = try rt.shared.c_handles.toCValue(rt, ary);
        actual_argc = 1;
        actual_argv = &single_arg_buf;
    }

    var out_c_val: usize = 0;
    const raised = zruby_call_c_func(
        @ptrFromInt(func),
        arity,
        actual_argc,
        c_recv,
        actual_argv,
        &out_c_val,
    );

    if (raised != 0) {
        return error.RubyException;
    }

    return rt.shared.c_handles.toValue(out_c_val);
}

// ============================================================================
// Memory Allocation
// ============================================================================

pub export fn ruby_xmalloc(size: usize) callconv(.c) ?*anyopaque {
    const actual = if (size == 0) 1 else size;
    return std.c.malloc(actual) orelse {
        const rt = getActiveRuntime();
        raiseErr(rt, error.OutOfMemory);
    };
}

pub export fn ruby_xmalloc2(n: usize, size: usize) callconv(.c) ?*anyopaque {
    const total = std.math.mul(usize, n, size) catch {
        const rt = getActiveRuntime();
        raiseErr(rt, rt.raiseWith(rt.eArgumentError, "malloc: possible integer overflow"));
    };
    return ruby_xmalloc(total);
}

pub export fn ruby_xcalloc(n: usize, size: usize) callconv(.c) ?*anyopaque {
    const total = std.math.mul(usize, n, size) catch {
        const rt = getActiveRuntime();
        raiseErr(rt, rt.raiseWith(rt.eArgumentError, "calloc: possible integer overflow"));
    };
    const actual = if (total == 0) 1 else total;
    const ptr = ruby_xmalloc(actual);
    if (ptr) |p| {
        @memset(@as([*]u8, @ptrCast(p))[0..actual], 0);
    }
    return ptr;
}

pub export fn ruby_xrealloc(ptr: ?*anyopaque, new_size: usize) callconv(.c) ?*anyopaque {
    if (ptr == null) return ruby_xmalloc(new_size);
    const actual = if (new_size == 0) 1 else new_size;
    return std.c.realloc(ptr, actual) orelse {
        const rt = getActiveRuntime();
        raiseErr(rt, error.OutOfMemory);
    };
}

pub export fn ruby_xrealloc2(ptr: ?*anyopaque, n: usize, size: usize) callconv(.c) ?*anyopaque {
    const total = std.math.mul(usize, n, size) catch {
        const rt = getActiveRuntime();
        raiseErr(rt, rt.raiseWith(rt.eArgumentError, "realloc: possible integer overflow"));
    };
    return ruby_xrealloc(ptr, total);
}

pub export fn ruby_xfree(ptr: ?*anyopaque) callconv(.c) void {
    if (ptr) |p| std.c.free(p);
}

// ============================================================================
// TypedData & User Flags & Write Barriers
// ============================================================================

const legacy_data_type_noop: CRbDataType = .{
    .wrap_struct_name = "Data",
    .function = .{ .dmark = null, .dfree = null, .dsize = null, .dcompact = null },
    .parent = null,
    .data = null,
    .flags = 0,
};

const legacy_data_type_xfree: CRbDataType = .{
    .wrap_struct_name = "Data",
    .function = .{ .dmark = null, .dfree = &ruby_xfree, .dsize = null, .dcompact = null },
    .parent = null,
    .data = null,
    .flags = 0,
};

pub export fn rb_data_object_wrap(
    c_klass: usize,
    datap: ?*anyopaque,
    dmark: ?*const fn (?*anyopaque) callconv(.c) void,
    dfree: ?*const fn (?*anyopaque) callconv(.c) void,
) callconv(.c) usize {
    const rt = getActiveRuntime();
    const klass = if (c_klass == 0) rt.cObject else toVal(rt, c_klass);
    const dtype: *const CRbDataType = if (dmark == null and dfree == null)
        &legacy_data_type_noop
    else if (dmark == null and @intFromPtr(dfree) == std.math.maxInt(usize))
        &legacy_data_type_xfree
    else blk: {
        const dt = std.heap.c_allocator.create(CRbDataType) catch |err| raiseErr(rt, err);
        dt.* = .{
            .wrap_struct_name = "Data",
            .function = .{
                .dmark = dmark,
                .dfree = dfree,
                .dsize = null,
                .dcompact = null,
            },
            .parent = null,
            .data = null,
            .flags = 0,
        };
        break :blk dt;
    };
    const v = RData.initCExt(rt, klass, dtype, datap) catch |err| raiseErr(rt, err);
    return toC(rt, v);
}

pub export fn rb_data_typed_object_wrap(c_klass: usize, datap: ?*anyopaque, c_type: ?*const CRbDataType) callconv(.c) usize {
    const rt = getActiveRuntime();
    const klass = if (c_klass == 0) rt.cObject else toVal(rt, c_klass);
    const dtype = c_type orelse @panic("rb_data_typed_object_wrap: NULL data_type");
    const v = RData.initCExt(rt, klass, dtype, datap) catch |err| raiseErr(rt, err);
    return toC(rt, v);
}

pub export fn rb_data_typed_object_zalloc(c_klass: usize, size: usize, c_type: ?*const CRbDataType) callconv(.c) usize {
    const ptr = ruby_xcalloc(1, size);
    return rb_data_typed_object_wrap(c_klass, ptr, c_type);
}

pub export fn rb_typeddata_inherited_p(child: ?*const CRbDataType, parent: ?*const CRbDataType) callconv(.c) c_int {
    var cur = child;
    while (cur) |c| : (cur = c.parent) {
        if (c == parent) return 1;
    }
    return 0;
}

pub export fn rb_typeddata_is_kind_of(c_obj: usize, data_type: ?*const CRbDataType) callconv(.c) c_int {
    const obj = readVal(c_obj);
    if (!obj.isData()) return 0;
    const d = obj.cast(RData);
    if (!d.isCExt()) return 0;
    return rb_typeddata_inherited_p(d.cDataType(), data_type);
}

pub export fn rb_check_typeddata(c_obj: usize, data_type: ?*const CRbDataType) callconv(.c) ?*anyopaque {
    const obj = readVal(c_obj);
    const expected = if (data_type) |dt| std.mem.span(dt.wrap_struct_name) else "Data";
    if (!obj.isData()) {
        const rt = getActiveRuntime();
        raiseErr(rt, rt.raisef(rt.eTypeError, "wrong argument type {s} (expected {s})", .{ rt.nameOfClassOf(obj), expected }));
    }
    const d = obj.cast(RData);
    if (!d.isCExt() or rb_typeddata_inherited_p(d.cDataType(), data_type) == 0) {
        const rt = getActiveRuntime();
        const actual = if (d.isCExt()) std.mem.span(d.cDataType().wrap_struct_name) else rt.nameOfClassOf(obj);
        raiseErr(rt, rt.raisef(rt.eTypeError, "wrong argument type {s} (expected {s})", .{ actual, expected }));
    }
    return d.data;
}

pub export fn rb_data_object_ptr_ref(c_obj: usize) callconv(.c) *?*anyopaque {
    const obj = readVal(c_obj);
    if (!obj.isData()) {
        const rt = getActiveRuntime();
        raiseErr(rt, rt.raisef(rt.eTypeError, "wrong argument type {s} (expected Data)", .{rt.nameOfClassOf(obj)}));
    }
    return &obj.cast(RData).data;
}

pub export fn rb_fl_test_raw(c_obj: usize, flags: usize) callconv(.c) usize {
    const obj = readVal(c_obj);
    if (!obj.isHeapObject()) return 0;
    const hdr = obj.header();
    const shifted = flags >> 12;
    const cur: usize = switch (hdr.bits.layout) {
        .data => hdr.bits.payload.data.user_flags,
        .string => hdr.bits.payload.string.user_flags,
        else => 0,
    };
    return (cur & shifted) << 12;
}

pub export fn rb_fl_set_raw(c_obj: usize, flags: usize) callconv(.c) void {
    const rt = getActiveRuntime();
    const obj = toVal(rt, c_obj);
    if (!obj.isHeapObject()) return;
    const hdr = obj.header();
    const shifted = flags >> 12;
    switch (hdr.bits.layout) {
        .data => hdr.bits.payload.data.user_flags |= @truncate(shifted),
        .string => hdr.bits.payload.string.user_flags |= @truncate(shifted),
        else => {},
    }
}

pub export fn rb_fl_unset_raw(c_obj: usize, flags: usize) callconv(.c) void {
    const rt = getActiveRuntime();
    const obj = toVal(rt, c_obj);
    if (!obj.isHeapObject()) return;
    const hdr = obj.header();
    const shifted = flags >> 12;
    switch (hdr.bits.layout) {
        .data => hdr.bits.payload.data.user_flags &= ~@as(u15, @truncate(shifted)),
        .string => hdr.bits.payload.string.user_flags &= ~@as(u5, @truncate(shifted)),
        else => {},
    }
}

pub export fn rb_obj_frozen_p(c_obj: usize) callconv(.c) c_int {
    return if (readVal(c_obj).isFrozen()) 1 else 0;
}

pub export fn rb_str_freeze(c_str: usize) callconv(.c) usize {
    return rb_obj_freeze(c_str);
}

pub export fn rb_obj_freeze(c_obj: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    rt.shared.c_handles.flushStringPtr(c_obj, null);
    unwrapVoid(rt, object.freeze(rt, toVal(rt, c_obj)));
    return c_obj;
}

pub export fn rb_check_frozen(c_obj: usize) callconv(.c) void {
    const v = readVal(c_obj);
    if (!v.isFrozen()) return;
    const rt = getActiveRuntime();
    raiseErr(rt, rt.raiseFrozen(v));
}

pub export fn rb_error_frozen_object(c_obj: usize) callconv(.c) void {
    rb_check_frozen(c_obj);
}

pub export fn rb_error_frozen(what: [*:0]const u8) callconv(.c) void {
    const rt = getActiveRuntime();
    raiseErr(rt, rt.raisef(rt.eFrozenError, "can't modify frozen {s}", .{std.mem.span(what)}));
}

pub export fn rb_obj_write(c_a: usize, slot: *usize, c_b: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    slot.* = c_b;
    rt.shared.c_handles.markHandleValue(c_b);
    return c_a;
}

pub export fn rb_obj_written(c_a: usize, _: usize, c_b: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    rt.shared.c_handles.markHandleValue(c_b);
    return c_a;
}

threadlocal var current_mark_ctx: ?*anyopaque = null;
threadlocal var current_mark_visit: ?*const fn (*anyopaque, *Value) void = null;

pub fn runCExtMark(
    dmark: *const fn (?*anyopaque) callconv(.c) void,
    payload: *anyopaque,
    ctx: *anyopaque,
    visit: *const fn (*anyopaque, *Value) void,
) void {
    const prev_ctx = current_mark_ctx;
    const prev_visit = current_mark_visit;
    current_mark_ctx = ctx;
    current_mark_visit = visit;
    defer {
        current_mark_ctx = prev_ctx;
        current_mark_visit = prev_visit;
    }
    dmark(payload);
}

/// Set while an extension's mark function runs outside a collection (a Ractor
/// shareability walk), when another Ractor may be using the handle pool.
threadlocal var marking_outside_gc: bool = false;

/// Runs `walk` with `rb_gc_mark` locking the handle pool around its own work. The
/// lock is never held across the extension's code, which may call back into the C
/// API (`rb_ary_entry`) and take it itself.
pub fn markingOutsideGc(walk: anytype) void {
    const prev = marking_outside_gc;
    marking_outside_gc = true;
    defer marking_outside_gc = prev;
    walk.run();
}

pub export fn rb_gc_mark(c_val: usize) callconv(.c) void {
    const pool = if (active_rt) |rt| &rt.shared.c_handles else mark_pool.load(.acquire) orelse return;
    if (marking_outside_gc) {
        pool.lockForMarking();
        defer pool.unlockForMarking();
        pool.markAndVisitHandle(c_val, current_mark_ctx, current_mark_visit);
        return;
    }
    pool.markAndVisitHandle(c_val, current_mark_ctx, current_mark_visit);
}

pub export fn rb_gc_mark_movable(c_val: usize) callconv(.c) void {
    rb_gc_mark(c_val);
}

pub export fn rb_gc_location(c_val: usize) callconv(.c) usize {
    return c_val;
}

pub export fn rb_gc_register_address(addr: *usize) callconv(.c) void {
    const rt = getActiveRuntime();
    rt.shared.c_handles.registerAddress(addr) catch raiseErr(rt, error.OutOfMemory);
}

pub export fn rb_global_variable(addr: *usize) callconv(.c) void {
    rb_gc_register_address(addr);
}

pub export fn rb_gc_unregister_address(addr: *usize) callconv(.c) void {
    const rt = getActiveRuntime();
    rt.shared.c_handles.unregisterAddress(addr);
}

pub export fn rb_gc_register_mark_object(c_val: usize) callconv(.c) void {
    const rt = getActiveRuntime();
    rt.shared.c_handles.markGlobalValue(c_val);
}

// ============================================================================
// Class, Module, Method, and Constant API
// ============================================================================

fn cextAllocAdapter(rt: *Runtime, klass: Value) Error!Value {
    const func = klass.cast(RClass).cextAllocFunc() orelse
        return rt.raisef(rt.eTypeError, "allocator undefined for {s}", .{rt.nameOfClassOf(klass)});
    const prev_rt = active_rt;
    setActiveRuntime(rt);
    defer setActiveRuntime(prev_rt);
    var c_frame = CCallFrame{
        .prev = rt.ec().c_call_frame,
        .entry_sp = readSp(),
    };
    rt.ec().c_call_frame = &c_frame;
    defer rt.ec().c_call_frame = c_frame.prev;
    const dirty_mark = markDirtyStrings(rt);
    defer flushDirtyStringsSince(rt, dirty_mark);

    const c_klass = try rt.shared.c_handles.toCValue(rt, klass);
    var out_c_val: usize = 0;
    const raised = zruby_call_c_func(@ptrCast(func), 0, 0, c_klass, null, &out_c_val);
    if (raised != 0) return error.RubyException;
    return rt.shared.c_handles.toValue(out_c_val);
}

pub fn callCInit(init_fn: *const fn () callconv(.c) void) Error!void {
    const rt = active_rt;
    var c_frame: CCallFrame = undefined;
    if (rt) |r| {
        c_frame = .{
            .prev = r.ec().c_call_frame,
            .entry_sp = readSp(),
        };
        r.ec().c_call_frame = &c_frame;
    }
    defer if (rt) |r| {
        r.ec().c_call_frame = c_frame.prev;
    };
    const dirty_mark = if (rt) |r| markDirtyStrings(r) else null;
    defer if (rt) |r| flushDirtyStringsSince(r, dirty_mark.?);
    const trampoline = struct {
        fn run(fn_addr: usize) callconv(.c) usize {
            const f: *const fn () callconv(.c) void = @ptrFromInt(fn_addr);
            f();
            return Value.qnil.raw();
        }
    }.run;
    var out_c_val: usize = 0;
    const raised = zruby_call_c_func(@ptrCast(&trampoline), 0, 0, @intFromPtr(init_fn), null, &out_c_val);
    if (raised != 0) return error.RubyException;
}

pub export fn rb_define_alloc_func(c_klass: usize, func: ?*const fn (usize) callconv(.c) usize) callconv(.c) void {
    const rt = getActiveRuntime();
    const klass = toVal(rt, c_klass);
    if (!klass.isClass()) return;
    rt.defineCextAllocFunc(klass, cextAllocAdapter, func);
}

pub export fn rb_undef_alloc_func(c_klass: usize) callconv(.c) void {
    const rt = getActiveRuntime();
    const klass = toVal(rt, c_klass);
    if (!klass.isClass()) return;
    unwrapVoid(rt, rt.undefAllocFunc(klass));
}

pub export fn rb_define_module(name: [*:0]const u8) callconv(.c) usize {
    const rt = getActiveRuntime();
    const mod = unwrap(rt, rt.defineModule(std.mem.span(name)));
    return toGlobalC(rt, mod);
}

pub export fn rb_define_module_under(c_outer: usize, name: [*:0]const u8) callconv(.c) usize {
    const rt = getActiveRuntime();
    const outer = toVal(rt, c_outer);
    const mod = unwrap(rt, rt.defineModuleUnder(outer, std.mem.span(name)));
    return toGlobalC(rt, mod);
}

pub export fn rb_define_module_id_under(c_outer: usize, id: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const outer = toVal(rt, c_outer);
    const sym_id = cIdToSymId(rt, id);
    const name = rt.shared.symbols.nameOf(sym_id);
    const mod = unwrap(rt, rt.defineModuleUnder(outer, name));
    return toGlobalC(rt, mod);
}

pub export fn rb_define_class(name: [*:0]const u8, c_super: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const super = if (c_super == 0) rt.cObject else toVal(rt, c_super);
    const cls = unwrap(rt, rt.defineClass(std.mem.span(name), super));
    return toGlobalC(rt, cls);
}

pub export fn rb_define_class_under(c_outer: usize, name: [*:0]const u8, c_super: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const outer = toVal(rt, c_outer);
    const super = if (c_super == 0) rt.cObject else toVal(rt, c_super);
    const cls = unwrap(rt, rt.defineClassUnder(outer, std.mem.span(name), super));
    return toGlobalC(rt, cls);
}

pub export fn rb_define_class_id_under(c_outer: usize, id: usize, c_super: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const outer = toVal(rt, c_outer);
    const super = if (c_super == 0) rt.cObject else toVal(rt, c_super);
    const sym_id = cIdToSymId(rt, id);
    const name = rt.shared.symbols.nameOf(sym_id);
    const cls = unwrap(rt, rt.defineClassUnder(outer, name, super));
    return toGlobalC(rt, cls);
}

pub export fn rb_include_module(c_klass: usize, c_mod: usize) callconv(.c) void {
    const rt = getActiveRuntime();
    const klass = toVal(rt, c_klass);
    const mod = toVal(rt, c_mod);
    unwrapVoid(rt, rt.includeModule(klass, mod));
}

pub export fn rb_prepend_module(c_klass: usize, c_mod: usize) callconv(.c) void {
    const rt = getActiveRuntime();
    const klass = toVal(rt, c_klass);
    const mod = toVal(rt, c_mod);
    _ = unwrap(rt, rt.callRuby(klass, "prepend", &.{mod}));
}

pub export fn rb_extend_object(c_obj: usize, c_mod: usize) callconv(.c) void {
    const rt = getActiveRuntime();
    const obj = toVal(rt, c_obj);
    const mod = toVal(rt, c_mod);
    const sclass = unwrap(rt, rt.singletonClassOf(obj));
    unwrapVoid(rt, rt.includeModule(sclass, mod));
}

pub export fn rb_define_method(c_klass: usize, name: [*:0]const u8, func: ?*const anyopaque, argc: c_int) callconv(.c) void {
    const rt = getActiveRuntime();
    const klass = toVal(rt, c_klass);
    unwrapVoid(rt, rt.defineCExtMethod(klass, std.mem.span(name), @intFromPtr(func), argc, .public));
}

pub export fn rb_define_method_id(c_klass: usize, mid: usize, func: ?*const anyopaque, argc: c_int) callconv(.c) void {
    const rt = getActiveRuntime();
    const klass = toVal(rt, c_klass);
    const sym_id = cIdToSymId(rt, mid);
    unwrapVoid(rt, rt.checkCExtArity(argc));
    unwrapVoid(rt, rt.defineEntry(klass, sym_id, .{ .cext = .{ .func = @intFromPtr(func), .arity = argc } }, .public));
}

pub export fn rb_define_private_method(c_klass: usize, name: [*:0]const u8, func: ?*const anyopaque, argc: c_int) callconv(.c) void {
    const rt = getActiveRuntime();
    const klass = toVal(rt, c_klass);
    unwrapVoid(rt, rt.defineCExtMethod(klass, std.mem.span(name), @intFromPtr(func), argc, .private));
}

pub export fn rb_define_protected_method(c_klass: usize, name: [*:0]const u8, func: ?*const anyopaque, argc: c_int) callconv(.c) void {
    const rt = getActiveRuntime();
    const klass = toVal(rt, c_klass);
    unwrapVoid(rt, rt.defineCExtMethod(klass, std.mem.span(name), @intFromPtr(func), argc, .protected));
}

pub export fn rb_define_singleton_method(c_obj: usize, name: [*:0]const u8, func: ?*const anyopaque, argc: c_int) callconv(.c) void {
    const rt = getActiveRuntime();
    const obj = toVal(rt, c_obj);
    const sclass = unwrap(rt, rt.singletonClassOf(obj));
    unwrapVoid(rt, rt.defineCExtMethod(sclass, std.mem.span(name), @intFromPtr(func), argc, .public));
}

pub export fn rb_define_module_function(c_mod: usize, name: [*:0]const u8, func: ?*const anyopaque, argc: c_int) callconv(.c) void {
    const rt = getActiveRuntime();
    const mod = toVal(rt, c_mod);
    unwrapVoid(rt, rt.defineCExtMethod(mod, std.mem.span(name), @intFromPtr(func), argc, .private));
    rb_define_singleton_method(c_mod, name, func, argc);
}

pub export fn rb_define_global_function(name: [*:0]const u8, func: ?*const anyopaque, argc: c_int) callconv(.c) void {
    rb_define_module_function(rb_mKernel, name, func, argc);
}

pub export fn rb_alias(c_klass: usize, new_name: usize, old_name: usize) callconv(.c) void {
    const rt = getActiveRuntime();
    const klass = toVal(rt, c_klass);
    const new_id = cIdToSymId(rt, new_name);
    const old_id = cIdToSymId(rt, old_name);
    unwrapVoid(rt, rt.aliasMethod(klass, new_id, old_id));
}

pub export fn rb_define_alias(c_klass: usize, new_name: [*:0]const u8, old_name: [*:0]const u8) callconv(.c) void {
    rb_alias(c_klass, rb_intern(new_name), rb_intern(old_name));
}

pub export fn rb_undef(c_klass: usize, id: usize) callconv(.c) void {
    const rt = getActiveRuntime();
    const klass = toVal(rt, c_klass);
    const sym_id = cIdToSymId(rt, id);
    unwrapVoid(rt, rt.undefMethod(klass, sym_id));
}

pub export fn rb_undef_method(c_klass: usize, name: [*:0]const u8) callconv(.c) void {
    rb_undef(c_klass, rb_intern(name));
}

pub export fn rb_define_attr(c_klass: usize, name: [*:0]const u8, read: c_int, write: c_int) callconv(.c) void {
    const rt = getActiveRuntime();
    const scope = rt.newScope();
    defer scope.release();
    const klass = scope.holdRef(toVal(rt, c_klass));
    const sym_id = rt.intern(std.mem.span(name)) catch |err| raiseErr(rt, err);
    if (read != 0) _ = unwrap(rt, rt.callRuby(klass.get(), "attr_reader", &.{rt.id2sym(sym_id)}));
    if (write != 0) _ = unwrap(rt, rt.callRuby(klass.get(), "attr_writer", &.{rt.id2sym(sym_id)}));
}

pub export fn rb_define_const(c_klass: usize, name: [*:0]const u8, c_val: usize) callconv(.c) void {
    const rt = getActiveRuntime();
    const klass = if (c_klass == 0) rt.cObject else toVal(rt, c_klass);
    const val = toVal(rt, c_val);
    const scope = rt.newScope();
    defer scope.release();
    const held_k = scope.holdRef(klass);
    const held_v = scope.holdRef(val);
    const sym_id = rt.intern(std.mem.span(name)) catch |err| raiseErr(rt, err);
    unwrapVoid(rt, rt.constSet(held_k.get(), sym_id, held_v.get()));
    unwrapVoid(rt, rt.constAdded(held_k.get(), sym_id, .call));
}

pub export fn rb_define_global_const(name: [*:0]const u8, c_val: usize) callconv(.c) void {
    rb_define_const(rb_cObject, name, c_val);
}

pub export fn rb_const_get(c_klass: usize, id: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const klass = toVal(rt, c_klass);
    const sym_id = cIdToSymId(rt, id);
    if (rt.scopedConstGet(klass, sym_id)) |hit| {
        if (hit.value != Value.absent and !hit.deprecated) return toC(rt, hit.value);
    }
    const sym = rt.id2sym(sym_id);
    return toC(rt, unwrap(rt, rt.callRuby(klass, "const_get", &.{sym})));
}

pub export fn rb_const_get_at(c_klass: usize, id: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const klass = toVal(rt, c_klass);
    const sym_id = cIdToSymId(rt, id);
    if (klass.cast(RClass).constLookupEntry(sym_id)) |entry| {
        if (entry.value != Value.absent and !entry.deprecated) return toC(rt, entry.value);
    }
    const sym = rt.id2sym(sym_id);
    return toC(rt, unwrap(rt, rt.callRuby(klass, "const_get", &.{ sym, Value.qfalse })));
}

pub export fn rb_const_set(c_klass: usize, id: usize, c_val: usize) callconv(.c) void {
    const rt = getActiveRuntime();
    const klass = toVal(rt, c_klass);
    const val = toVal(rt, c_val);
    const sym_id = cIdToSymId(rt, id);
    const scope = rt.newScope();
    defer scope.release();
    const held_k = scope.holdRef(klass);
    unwrapVoid(rt, rt.constSet(held_k.get(), sym_id, val));
    unwrapVoid(rt, rt.constAdded(held_k.get(), sym_id, .call));
}

pub export fn rb_const_defined(c_klass: usize, id: usize) callconv(.c) c_int {
    const rt = getActiveRuntime();
    const klass = toVal(rt, c_klass);
    const sym_id = cIdToSymId(rt, id);
    return if (rt.scopedConstGet(klass, sym_id) != null) 1 else 0;
}

pub export fn rb_const_defined_at(c_klass: usize, id: usize) callconv(.c) c_int {
    const rt = getActiveRuntime();
    const klass = toVal(rt, c_klass);
    const sym_id = cIdToSymId(rt, id);
    return if (klass.cast(RClass).constDefined(sym_id)) 1 else 0;
}

// ============================================================================
// Argument & Keyword Scanning
// ============================================================================

pub export fn rb_error_arity(argc: c_int, min: c_int, max: c_int) callconv(.c) void {
    const rt = getActiveRuntime();
    const given: usize = if (argc < 0) 0 else @intCast(argc);
    const umin: usize = if (min < 0) 0 else @intCast(min);
    if (max < 0) {
        raiseErr(rt, rt.raiseArityAtLeast(given, umin));
    } else if (max == min) {
        raiseErr(rt, rt.raiseArity(given, min));
    } else {
        raiseErr(rt, rt.raiseArityRange(given, umin, @intCast(max)));
    }
}

pub export fn rb_check_arity(argc: c_int, min: c_int, max: c_int) callconv(.c) c_int {
    if (argc < min or (max >= 0 and argc > max)) {
        rb_error_arity(argc, min, max);
    }
    return argc;
}

pub export fn zruby_scan_args(
    _: c_int,
    argc_in: c_int,
    argv: ?[*]const usize,
    fmt: [*:0]const u8,
    vars: [*]?*usize,
) callconv(.c) c_int {
    const rt = getActiveRuntime();
    var argc: usize = if (argc_in <= 0) 0 else @intCast(argc_in);
    const fmt_slice = std.mem.span(fmt);
    var p: usize = 0;

    var n_lead: usize = 0;
    var n_opt: usize = 0;
    var f_var = false;
    var n_trail: usize = 0;
    var f_hash = false;
    var f_block = false;

    if (p < fmt_slice.len and std.ascii.isDigit(fmt_slice[p])) {
        n_lead = fmt_slice[p] - '0';
        p += 1;
    }
    if (p < fmt_slice.len and std.ascii.isDigit(fmt_slice[p])) {
        n_opt = fmt_slice[p] - '0';
        p += 1;
    }
    if (p < fmt_slice.len and fmt_slice[p] == '*') {
        f_var = true;
        p += 1;
    }
    if (p < fmt_slice.len and std.ascii.isDigit(fmt_slice[p])) {
        n_trail = fmt_slice[p] - '0';
        p += 1;
    }
    if (p < fmt_slice.len and fmt_slice[p] == ':') {
        f_hash = true;
        p += 1;
    }
    if (p < fmt_slice.len and fmt_slice[p] == '&') {
        f_block = true;
        p += 1;
    }

    const n_mand = n_lead + n_trail;
    var kw_hash: usize = Value.qnil.raw();

    if (f_hash and argc > n_mand) {
        const last_c = argv.?[argc - 1];
        const last_v = toVal(rt, last_c);
        if (last_v.isHash()) {
            kw_hash = last_c;
            argc -= 1;
        } else if (last_v.isNil() and !f_var and argc == n_mand + n_opt + 1) {
            kw_hash = Value.qnil.raw();
            argc -= 1;
        } else if (argc > n_mand + n_opt) {
            const id_to_hash = rt.intern("to_hash") catch |err| raiseErr(rt, err);
            if (rt.findMethod(last_v, id_to_hash) != null) {
                const converted = unwrap(rt, rt.dispatch(id_to_hash, last_v, &.{}));
                if (converted.isHash()) {
                    kw_hash = toC(rt, converted);
                    argc -= 1;
                }
            }
        }
    }

    if (argc < n_mand) {
        rb_error_arity(@intCast(argc), @intCast(n_mand), if (f_var) -1 else @intCast(n_mand + n_opt));
    }
    if (!f_var and argc > n_mand + n_opt) {
        rb_error_arity(@intCast(argc), @intCast(n_mand), @intCast(n_mand + n_opt));
    }

    var var_idx: usize = 0;
    var arg_idx: usize = 0;
    const n_avail_opt = if (argc > n_mand) @min(n_opt, argc - n_mand) else 0;

    for (0..n_lead) |_| {
        if (vars[var_idx]) |out| out.* = argv.?[arg_idx];
        arg_idx += 1;
        var_idx += 1;
    }
    for (0..n_opt) |i| {
        if (i < n_avail_opt) {
            if (vars[var_idx]) |out| out.* = argv.?[arg_idx];
            arg_idx += 1;
        } else {
            if (vars[var_idx]) |out| out.* = Value.qnil.raw();
        }
        var_idx += 1;
    }
    if (f_var) {
        const n_var = argc - n_mand - n_avail_opt;
        if (vars[var_idx]) |out| {
            out.* = rb_ary_new_from_values(@intCast(n_var), if (n_var > 0) argv.? + arg_idx else null);
        }
        arg_idx += n_var;
        var_idx += 1;
    }
    for (0..n_trail) |_| {
        if (vars[var_idx]) |out| out.* = argv.?[arg_idx];
        arg_idx += 1;
        var_idx += 1;
    }
    if (f_hash) {
        if (vars[var_idx]) |out| out.* = kw_hash;
        var_idx += 1;
    }
    if (f_block) {
        if (vars[var_idx]) |out| {
            out.* = if (rb_block_given_p() != 0) rb_block_proc() else Value.qnil.raw();
        }
        var_idx += 1;
    }

    return @intCast(argc);
}

pub export fn rb_get_kwargs(
    c_keyword_hash: usize,
    table: [*c]const usize,
    required_in: c_int,
    optional_in: c_int,
    values: ?[*]usize,
) callconv(.c) c_int {
    const rt = getActiveRuntime();
    const required: usize = if (required_in <= 0) 0 else @intCast(required_in);
    const rest_allowed = optional_in < 0;
    const optional: usize = if (optional_in < 0) @intCast(-optional_in - 1) else @intCast(optional_in);
    const total = required + optional;

    if (c_keyword_hash == Value.qnil.raw() or toVal(rt, c_keyword_hash).isNil()) {
        if (required > 0) {
            var missing: std.ArrayList(SymbolId) = .empty;
            defer missing.deinit(rt.mem);
            for (0..required) |i| {
                missing.append(rt.mem, cIdToSymId(rt, table[i])) catch {};
            }
            raiseErr(rt, rt.raiseMissingKeywords(missing.items));
        }
        if (values) |vals| {
            for (0..total) |i| vals[i] = Value.qundef.raw();
        }
        return 0;
    }

    const hash_val = toVal(rt, c_keyword_hash);
    if (!hash_val.isHash()) {
        raiseErr(rt, rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Hash", .{rt.nameOfClassOf(hash_val)}));
    }
    const h = hash_val.cast(RHash);

    var missing: std.ArrayList(SymbolId) = .empty;
    defer missing.deinit(rt.mem);
    var extracted: c_int = 0;

    for (0..total) |i| {
        const sym_id = cIdToSymId(rt, table[i]);
        const key = rt.id2sym(sym_id);
        if (h.get(rt, key) catch |err| raiseErr(rt, err)) |found_val| {
            if (values) |vals| vals[i] = toC(rt, found_val);
            extracted += 1;
            if (rest_allowed) {
                _ = h.delete(rt, key) catch {};
            }
        } else {
            if (i < required) {
                missing.append(rt.mem, sym_id) catch {};
            }
            if (values) |vals| vals[i] = Value.qundef.raw();
        }
    }

    if (missing.items.len > 0) {
        raiseErr(rt, rt.raiseMissingKeywords(missing.items));
    }

    if (!rest_allowed and @as(usize, @intCast(extracted)) < h.size()) {
        var unknown: std.ArrayList(SymbolId) = .empty;
        defer unknown.deinit(rt.mem);
        var it = h.iterator();
        outer: while (it.next() catch null) |pair| {
            if (pair.key.trySymbolId()) |k_id| {
                for (0..total) |i| {
                    if (cIdToSymId(rt, table[i]) == k_id) continue :outer;
                }
                unknown.append(rt.mem, k_id) catch {};
            } else {
                const str = unwrap(rt, rt.callRuby(pair.key, "inspect", &.{}));
                raiseErr(rt, rt.raisef(rt.eArgumentError, "unknown keyword: {s}", .{str.cast(RString).slice()}));
            }
        }
        if (unknown.items.len > 0) {
            raiseErr(rt, rt.raiseUnknownKeywords(unknown.items));
        }
    }

    return extracted;
}

pub export fn rb_keyword_given_p() callconv(.c) c_int {
    return @intFromBool(getActiveRuntime().vm.cextKeywords());
}

// ============================================================================
// Method Dispatch & Control Flow
// ============================================================================

fn stageCArgs(rt: *Runtime, c_args: []const usize) Error![]Value {
    const args = try rt.stageArgs(c_args.len);
    for (args, c_args) |*arg, c_arg| arg.* = toVal(rt, c_arg);
    return args;
}

/// Calls `recv.id(*c_args, &blk)` for C.
fn dispatchCArgs(rt: *Runtime, id: SymbolId, recv: Value, c_args: []const usize, blk: Value) Error!Value {
    const sp = rt.ec().sp;
    defer rt.ec().sp = sp;
    return rt.dispatchWithBlock(id, recv, try stageCArgs(rt, c_args), blk);
}

fn callBlockCArgs(rt: *Runtime, blk: Value, c_args: []const usize) Error!Value {
    const sp = rt.ec().sp;
    defer rt.ec().sp = sp;
    return rt.vm.callBlock(blk, try stageCArgs(rt, c_args));
}

fn callBlockArray(rt: *Runtime, blk: Value, ary: Value) Error!Value {
    const sp = rt.ec().sp;
    defer rt.ec().sp = sp;
    return rt.vm.callBlock(blk, try rt.stageArray(ary));
}

fn callSuperCArgs(rt: *Runtime, entry: Value, id: SymbolId, recv: Value, c_args: []const usize, blk: Value) Error!Value {
    const sp = rt.ec().sp;
    defer rt.ec().sp = sp;
    return rt.dispatchEntryWithBlock(entry, id, recv, try stageCArgs(rt, c_args), blk);
}

/// What `super` does when there is no method above the running one.
fn superMissing(rt: *Runtime, id: SymbolId, c_args: []const usize, kw_splat: c_int) Error!Value {
    if (passesKeywords(rt, c_args, kw_splat)) {
        if (rt.findMethodMissing(rt.vm.cextSelf())) |m| if (!Runtime.isDefaultMethodMissing(m.cast(RMethod).body())) {
            const full = try rt.mem.alloc(usize, c_args.len + 1);
            defer rt.mem.free(full);
            full[0] = toC(rt, rt.id2sym(id));
            @memcpy(full[1..], c_args);
            rt.ec().miss = .{ .kind = .super };
            return sendWithKeywords(rt, rt.vm.cextSelf(), .method_missing, full, rt.vm.cextBlock());
        };
    }
    const sp = rt.ec().sp;
    defer rt.ec().sp = sp;
    return rt.callMissing(.{ .kind = .super }, id, rt.vm.cextSelf(), try stageCArgs(rt, c_args), rt.vm.cextBlock());
}

/// `obj.to_enum(meth, *c_args)`
fn toEnumCArgs(rt: *Runtime, obj: Value, meth: Value, c_args: []const usize) Error!Value {
    const to_enum = try rt.intern("to_enum");
    const sp = rt.ec().sp;
    defer rt.ec().sp = sp;
    const args = try rt.stageArgs(c_args.len + 1);
    args[0] = meth;
    for (args[1..], c_args) |*arg, c_arg| arg.* = toVal(rt, c_arg);
    return rt.dispatch(to_enum, obj, args);
}

fn cArgs(argc: c_int, argv: ?[*]const usize) []const usize {
    if (argc <= 0) return &.{};
    return argv.?[0..@intCast(argc)];
}

pub export fn zruby_funcallv(c_recv: usize, mid: usize, argc: c_int, argv: ?[*]const usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, dispatchCArgs(rt, cIdToSymId(rt, mid), toVal(rt, c_recv), cArgs(argc, argv), .qnil)));
}

pub export fn zruby_funcallv_kw(c_recv: usize, mid: usize, argc: c_int, argv: ?[*]const usize, kw_splat: c_int) callconv(.c) usize {
    const rt = getActiveRuntime();
    const c_args = cArgs(argc, argv);
    if (!passesKeywords(rt, c_args, kw_splat)) return zruby_funcallv(c_recv, mid, argc, argv);
    return toC(rt, unwrap(rt, sendWithKeywords(rt, toVal(rt, c_recv), cIdToSymId(rt, mid), c_args, .qnil)));
}

/// `recv.mid(*c_args[0...-1], **c_args[-1])`. Keywords exist only at a Ruby call
/// site, so this goes through `ZRuby.__send_kw`.
fn sendWithKeywords(rt: *Runtime, recv_arg: Value, id: SymbolId, c_args: []const usize, blk_arg: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const recv = scope.holdRef(recv_arg);
    const blk = scope.holdRef(blk_arg);
    const positional = scope.holdRef(try positionalCArgs(rt, c_args));
    const kw = scope.holdRef(toVal(rt, c_args[c_args.len - 1]));
    const send_kw_id = try rt.intern("__send_kw");
    const zruby = rt.lookupConstant("ZRuby") orelse return rt.raiseWith(rt.eRuntimeError, "ZRuby module missing");
    return rt.dispatchWithBlock(send_kw_id, zruby, &.{ recv.get(), rt.id2sym(id), positional.get(), kw.get() }, blk.get());
}

/// `callSuperCArgs`, with the last of `c_args` as keywords.
fn callSuperWithKeywords(rt: *Runtime, entry_arg: Value, recv_arg: Value, c_args: []const usize, blk_arg: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const entry = scope.holdRef(entry_arg);
    const recv = scope.holdRef(recv_arg);
    const blk = scope.holdRef(blk_arg);
    const resolved = scope.holdRef(rt.resolveZSuper(rt.classOf(recv.get()), entry.get()) orelse
        return superMissing(rt, entry.get().cast(RMethod).name, c_args, 1));
    const owner = resolved.get().cast(RMethod).owner;
    const method = scope.holdRef(try RMethodObj.init(rt, rt.cMethod, recv.get(), rt.realClassOf(recv.get()), owner, resolved.get()));
    const positional = scope.holdRef(try positionalCArgs(rt, c_args));
    const kw = scope.holdRef(toVal(rt, c_args[c_args.len - 1]));
    const call_kw_id = try rt.intern("__call_kw");
    const zruby = rt.lookupConstant("ZRuby") orelse return rt.raiseWith(rt.eRuntimeError, "ZRuby module missing");
    return rt.dispatchWithBlock(call_kw_id, zruby, &.{ method.get(), positional.get(), kw.get() }, blk.get());
}

/// An Array of all but the last of `c_args`, which is the keywords.
fn positionalCArgs(rt: *Runtime, c_args: []const usize) Error!Value {
    const positional = try RArray.init(rt, c_args.len - 1, rt.cArray);
    for (c_args[0 .. c_args.len - 1]) |a| positional.cast(RArray).pushPresized(rt.heap, toVal(rt, a));
    return positional;
}

/// Whether a call with `kw_splat` passes its last argument as keywords.
fn passesKeywords(rt: *Runtime, c_args: []const usize, kw_splat: c_int) bool {
    return kw_splat != 0 and c_args.len > 0 and toVal(rt, c_args[c_args.len - 1]).isHash();
}

pub export fn rb_check_funcall(c_recv: usize, mid: usize, argc: c_int, argv: ?[*]const usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const recv = toVal(rt, c_recv);
    const sym_id = cIdToSymId(rt, mid);
    if (rt.findMethod(recv, sym_id) == null) return Value.qundef.raw();
    return zruby_funcallv(c_recv, mid, argc, argv);
}

pub export fn rb_call_super(argc: c_int, argv: ?[*]const usize) callconv(.c) usize {
    return rb_call_super_kw(argc, argv, 0);
}

pub export fn rb_call_super_kw(argc: c_int, argv: ?[*]const usize, kw_splat: c_int) callconv(.c) usize {
    const rt = getActiveRuntime();
    const cur_method = rt.vm.cextMethod();
    if (!cur_method.isHeapObject() or cur_method.header().bits.layout != .method) {
        raiseErr(rt, rt.raiseSuperOutsideMethod());
    }
    const recv = rt.vm.cextSelf();
    const name = cur_method.cast(RMethod).name;
    const start = rt.superStartInChain(rt.classOf(recv), cur_method) orelse return toC(rt, unwrap(rt, superMissing(rt, name, cArgs(argc, argv), kw_splat)));
    const found = rt.findInstanceMethod(start, name) orelse return toC(rt, unwrap(rt, superMissing(rt, name, cArgs(argc, argv), kw_splat)));
    const super_entry = unwrap(rt, rt.superCallee(rt.classOf(recv), start, found));

    // `superCallee` may allocate, so self and the block are read from the frame after it.
    const c_args = cArgs(argc, argv);
    if (passesKeywords(rt, c_args, kw_splat)) {
        return toC(rt, unwrap(rt, callSuperWithKeywords(rt, super_entry, rt.vm.cextSelf(), c_args, rt.vm.cextBlock())));
    }
    return toC(rt, unwrap(rt, callSuperCArgs(rt, super_entry, name, rt.vm.cextSelf(), c_args, rt.vm.cextBlock())));
}

pub export fn rb_class_new_instance(argc: c_int, argv: ?[*]const usize, c_klass: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const scope = rt.newScope();
    defer scope.release();
    const obj = scope.holdRef(unwrap(rt, RClass.classAllocate(rt, toVal(rt, c_klass))));
    _ = unwrap(rt, dispatchCArgs(rt, .initialize, obj.get(), cArgs(argc, argv), rt.vm.cextBlock()));
    return toC(rt, obj.get());
}

pub export fn rb_class_new_instance_kw(argc: c_int, argv: ?[*]const usize, c_klass: usize, kw_splat: c_int) callconv(.c) usize {
    const rt = getActiveRuntime();
    const c_args = cArgs(argc, argv);
    if (!passesKeywords(rt, c_args, kw_splat)) return rb_class_new_instance(argc, argv, c_klass);
    const scope = rt.newScope();
    defer scope.release();
    const obj = scope.holdRef(unwrap(rt, RClass.classAllocate(rt, toVal(rt, c_klass))));
    _ = unwrap(rt, sendWithKeywords(rt, obj.get(), .initialize, c_args, rt.vm.cextBlock()));
    return toC(rt, obj.get());
}

pub export fn rb_obj_alloc(c_klass: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const klass = toVal(rt, c_klass);
    const obj = unwrap(rt, RClass.classAllocate(rt, klass));
    return toC(rt, obj);
}

pub export fn rb_need_block() callconv(.c) void {
    const rt = getActiveRuntime();
    if (rb_block_given_p() == 0) raiseErr(rt, rt.raiseWith(rt.eLocalJumpError, "no block given"));
}

pub export fn rb_memerror() callconv(.c) noreturn {
    const rt = getActiveRuntime();
    raiseErr(rt, rt.raiseWith(toVal(rt, rb_eNoMemError), "failed to allocate memory"));
}

pub export fn rb_str_split(c_str: usize, sep: [*:0]const u8) callconv(.c) usize {
    const rt = getActiveRuntime();
    const scope = rt.newScope();
    defer scope.release();
    const str = scope.holdRef(toVal(rt, c_str));
    const sep_v = scope.holdRef(unwrap(rt, rt.newString(std.mem.span(sep))));
    return toC(rt, unwrap(rt, rt.callRuby(str.get(), "split", &.{sep_v.get()})));
}

/// `rb_range_values`: a Range's ends, or 0 for anything else.
pub export fn rb_range_values(c_range: usize, begp: *usize, endp: *usize, exclp: *c_int) callconv(.c) c_int {
    const rt = getActiveRuntime();
    const scope = rt.newScope();
    defer scope.release();
    const range = scope.holdRef(toVal(rt, c_range));
    if (!range.get().isHeapObject() or range.get().header().bits.layout != .range) return 0;
    begp.* = toC(rt, range.get().cast(RRange).begin);
    endp.* = toC(rt, range.get().cast(RRange).end);
    exclp.* = @intFromBool(range.get().cast(RRange).exclude_end);
    return 1;
}

/// `rb_range_beg_len`, after CRuby's: the start and length `range` picks out of
/// `len` items. Qfalse for a non-Range; for one out of bounds, Qnil when `err` is
/// 0 and a RangeError otherwise. `err` 0 or 2 also clamps the end to `len`.
pub export fn rb_range_beg_len(c_range: usize, begp: *c_long, lenp: *c_long, len: c_long, err: c_int) callconv(.c) usize {
    const rt = getActiveRuntime();
    var b: usize = 0;
    var e: usize = 0;
    var excl: c_int = 0;
    if (rb_range_values(c_range, &b, &e, &excl) == 0) return hp.c_qfalse;
    const b_nil = toVal(rt, b).isNil();
    const e_nil = toVal(rt, e).isNil();
    var beg: c_long = if (b_nil) 0 else rb_num2long(b);
    var end: c_long = if (e_nil) -1 else rb_num2long(e);
    if (e_nil) excl = 0;
    const orig_beg = beg;
    const orig_end = end;
    out_of_range: {
        if (beg < 0) {
            beg += len;
            if (beg < 0) break :out_of_range;
        }
        if (end < 0) end += len;
        if (excl == 0) end +|= 1;
        if (err == 0 or err == 2) {
            if (beg > len) break :out_of_range;
            if (end > len) end = len;
        }
        begp.* = beg;
        lenp.* = @max(end - beg, 0);
        return Value.qtrue.raw();
    }
    if (err != 0) raiseErr(rt, rt.raisef(rt.eRangeError, "{d}..{s}{d} out of range", .{ orig_beg, if (excl != 0) "." else "", orig_end }));
    return Value.qnil.raw();
}

pub export fn rb_block_given_p() callconv(.c) c_int {
    const rt = getActiveRuntime();
    const blk = rt.vm.cextBlock();
    return if (!blk.isNil() and blk != Value.absent) 1 else 0;
}

pub export fn rb_block_proc() callconv(.c) usize {
    const rt = getActiveRuntime();
    const blk = rt.vm.cextBlock();
    if (blk.isNil() or blk == Value.absent) {
        raiseErr(rt, rt.raiseWith(rt.eArgumentError, "tried to create Proc object without a block"));
    }
    const reified = unwrap(rt, rt.vm.reifyBlock(blk));
    return toC(rt, reified);
}

pub export fn rb_yield(c_val: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const blk = rt.vm.cextBlock();
    if (blk.isNil() or blk == Value.absent) {
        raiseErr(rt, rt.raiseWith(rt.eLocalJumpError, "no block given (yield)"));
    }
    const arg = toVal(rt, c_val);
    const res = unwrap(rt, rt.vm.callBlock(blk, &.{arg}));
    return toC(rt, res);
}

pub export fn rb_yield_values2(n: c_int, argv: ?[*]const usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const blk = rt.vm.cextBlock();
    if (blk.isNil() or blk == Value.absent) {
        raiseErr(rt, rt.raiseWith(rt.eLocalJumpError, "no block given (yield)"));
    }
    return toC(rt, unwrap(rt, callBlockCArgs(rt, blk, cArgs(n, argv))));
}

pub export fn rb_yield_splat(c_values: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const blk = rt.vm.cextBlock();
    if (blk.isNil() or blk == Value.absent) {
        raiseErr(rt, rt.raiseWith(rt.eLocalJumpError, "no block given (yield)"));
    }
    const ary = toVal(rt, c_values);
    if (!ary.isArray()) return rb_yield(c_values);
    return toC(rt, unwrap(rt, callBlockArray(rt, blk, ary)));
}

pub export fn rb_ensure(
    b_proc: *const anyopaque,
    data1: usize,
    e_proc: *const anyopaque,
    data2: usize,
) callconv(.c) usize {
    const rt = getActiveRuntime();
    var body_out: usize = Value.qnil.raw();
    const body_raised = zruby_call_c_func(b_proc, 0, 0, data1, null, &body_out);
    if (body_raised == 0) {
        var ensure_out: usize = Value.qnil.raw();
        if (zruby_call_c_func(e_proc, 0, 0, data2, null, &ensure_out) != 0) {
            zruby_raise_jump();
        }
        return body_out;
    } else {
        const scope = rt.newScope();
        defer scope.release();
        const saved = scope.holdRef(rt.ec().errinfo);
        var ensure_out: usize = Value.qnil.raw();
        if (zruby_call_c_func(e_proc, 0, 0, data2, null, &ensure_out) != 0) {
            zruby_raise_jump();
        }
        rt.ec().errinfo = saved.get();
        zruby_raise_jump();
    }
}

pub export fn rb_rescue(
    b_proc: *const anyopaque,
    data1: usize,
    r_proc: ?*const anyopaque,
    data2: usize,
) callconv(.c) usize {
    const rt = getActiveRuntime();
    var body_out: usize = Value.qnil.raw();
    if (zruby_call_c_func(b_proc, 0, 0, data1, null, &body_out) == 0) {
        return body_out;
    }
    if (!rt.isKindOf(rt.ec().errinfo, rt.eStandardError)) {
        zruby_raise_jump();
    }
    const exc_c = toC(rt, rt.ec().errinfo);
    rt.ec().errinfo = Value.qnil;
    if (r_proc) |rp| {
        const args = [1]usize{exc_c};
        var rescue_out: usize = Value.qnil.raw();
        if (zruby_call_c_func(rp, 1, 1, data2, &args, &rescue_out) != 0) {
            zruby_raise_jump();
        }
        return rescue_out;
    }
    return Value.qnil.raw();
}

pub export fn rb_rescue2(
    b_proc: *const anyopaque,
    data1: usize,
    r_proc: ?*const anyopaque,
    data2: usize,
) callconv(.c) usize {
    return rb_rescue(b_proc, data1, r_proc, data2);
}

pub export fn rb_protect(proc_fn: *const anyopaque, data: usize, pstate: ?*c_int) callconv(.c) usize {
    var out: usize = Value.qnil.raw();
    const raised = zruby_call_c_func(proc_fn, 0, 0, data, null, &out);
    if (pstate) |ps| ps.* = if (raised != 0) 1 else 0;
    return if (raised != 0) Value.qnil.raw() else out;
}

pub export fn rb_jump_tag(state: c_int) callconv(.c) void {
    if (state != 0) zruby_raise_jump();
}

pub export fn rb_frame_this_func() callconv(.c) usize {
    const rt = getActiveRuntime();
    const m = rt.vm.cextMethod();
    if (m.isHeapObject() and m.header().bits.layout == .method) {
        return @backingInt(m.cast(RMethod).name);
    }
    return 0;
}

pub export fn rb_enumeratorize_with_size(
    c_obj: usize,
    c_meth: usize,
    argc: c_int,
    argv: ?[*]const usize,
    _: ?*const anyopaque,
) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, toEnumCArgs(rt, toVal(rt, c_obj), toVal(rt, c_meth), cArgs(argc, argv))));
}

// ============================================================================
// Strings
// ============================================================================

pub export fn rb_str_new(ptr: ?[*]const u8, len: c_long) callconv(.c) usize {
    const rt = getActiveRuntime();
    if (len < 0) raiseErr(rt, rt.raiseWith(rt.eArgumentError, "negative string size (or size too big)"));
    const ulen: usize = @intCast(len);
    const str = if (ptr) |p|
        unwrap(rt, rt.newStringIn(p[0..ulen], .ascii_8bit))
    else blk: {
        const s = unwrap(rt, RString.initSizedBuffer(rt, ulen, rt.cString));
        s.setEncodingIndex(.ascii_8bit);
        @memset(s.cast(RString).mutablePtr()[0..ulen], 0);
        s.cast(RString).len = ulen;
        break :blk s;
    };
    return toC(rt, str);
}

pub export fn rb_str_new_cstr(ptr: [*:0]const u8) callconv(.c) usize {
    const rt = getActiveRuntime();
    const str = unwrap(rt, rt.newStringIn(std.mem.span(ptr), .ascii_8bit));
    return toC(rt, str);
}

pub export fn rb_str_new_static(ptr: [*]const u8, len: c_long) callconv(.c) usize {
    return rb_str_new(ptr, len);
}

pub export fn rb_usascii_str_new(ptr: ?[*]const u8, len: c_long) callconv(.c) usize {
    const rt = getActiveRuntime();
    if (len < 0) raiseErr(rt, rt.raiseWith(rt.eArgumentError, "negative string size (or size too big)"));
    const ulen: usize = @intCast(len);
    const str = if (ptr) |p|
        unwrap(rt, rt.newStringIn(p[0..ulen], .utf_8))
    else blk: {
        const s = unwrap(rt, RString.initSizedBuffer(rt, ulen, rt.cString));
        s.setEncodingIndex(.utf_8);
        @memset(s.cast(RString).mutablePtr()[0..ulen], 0);
        s.cast(RString).len = ulen;
        break :blk s;
    };
    return toC(rt, str);
}

pub export fn rb_usascii_str_new_cstr(ptr: [*:0]const u8) callconv(.c) usize {
    const rt = getActiveRuntime();
    const str = unwrap(rt, rt.newStringIn(std.mem.span(ptr), .utf_8));
    return toC(rt, str);
}

pub export fn rb_utf8_str_new(ptr: ?[*]const u8, len: c_long) callconv(.c) usize {
    const rt = getActiveRuntime();
    if (len < 0) raiseErr(rt, rt.raiseWith(rt.eArgumentError, "negative string size (or size too big)"));
    const ulen: usize = @intCast(len);
    const str = if (ptr) |p|
        unwrap(rt, rt.newStringIn(p[0..ulen], .utf_8))
    else blk: {
        const s = unwrap(rt, RString.initSizedBuffer(rt, ulen, rt.cString));
        s.setEncodingIndex(.utf_8);
        @memset(s.cast(RString).mutablePtr()[0..ulen], 0);
        s.cast(RString).len = ulen;
        break :blk s;
    };
    return toC(rt, str);
}

pub export fn rb_utf8_str_new_cstr(ptr: [*:0]const u8) callconv(.c) usize {
    const rt = getActiveRuntime();
    const str = unwrap(rt, rt.newStringIn(std.mem.span(ptr), .utf_8));
    return toC(rt, str);
}

pub export fn rb_filesystem_str_new_cstr(ptr: [*:0]const u8) callconv(.c) usize {
    return rb_utf8_str_new_cstr(ptr);
}

pub export fn rb_str_buf_new(capa: c_long) callconv(.c) usize {
    const rt = getActiveRuntime();
    const ucap: usize = if (capa <= 0) 0 else @intCast(capa);
    const str = unwrap(rt, RString.initSizedBuffer(rt, ucap, rt.cString));
    str.setEncodingIndex(.ascii_8bit);
    return toC(rt, str);
}

pub export fn rb_str_buf_new_cstr(ptr: [*:0]const u8) callconv(.c) usize {
    return rb_str_new_cstr(ptr);
}

pub export fn rb_str_cat(c_str: usize, ptr: [*]const u8, len: c_long) callconv(.c) usize {
    const rt = getActiveRuntime();
    if (len < 0) raiseErr(rt, rt.raiseWith(rt.eArgumentError, "negative string size (or size too big)"));
    rt.shared.c_handles.flushStringPtr(c_str, null);
    const str_val = toVal(rt, c_str);
    unwrapVoid(rt, RString.appendRaw(rt, str_val, ptr[0..@intCast(len)]));
    return c_str;
}

pub export fn rb_str_cat_cstr(c_str: usize, ptr: [*:0]const u8) callconv(.c) usize {
    const slice = std.mem.span(ptr);
    return rb_str_cat(c_str, slice.ptr, @intCast(slice.len));
}

pub export fn rb_str_buf_cat(c_str: usize, ptr: [*]const u8, len: c_long) callconv(.c) usize {
    return rb_str_cat(c_str, ptr, len);
}

pub export fn rb_str_buf_cat2(c_str: usize, ptr: [*:0]const u8) callconv(.c) usize {
    return rb_str_cat_cstr(c_str, ptr);
}

pub export fn rb_str_buf_cat_ascii(c_str: usize, ptr: [*:0]const u8) callconv(.c) usize {
    return rb_str_cat_cstr(c_str, ptr);
}

pub export fn rb_str_append(c_str: usize, c_str2: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    rt.shared.c_handles.flushStringPtr(c_str, null);
    syncStringRead(rt, c_str2);
    const str = toVal(rt, c_str);
    const str2 = toVal(rt, c_str2);
    _ = unwrap(rt, RString.concatBang(rt, str, str2));
    return c_str;
}

pub export fn rb_str_buf_append(c_str: usize, c_str2: usize) callconv(.c) usize {
    return rb_str_append(c_str, c_str2);
}

pub export fn rb_str_concat(c_str: usize, c_other: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const str = toVal(rt, c_str);
    const other = toVal(rt, c_other);
    _ = unwrap(rt, rt.callRuby(str, "<<", &.{other}));
    return c_str;
}

pub export fn rb_str_plus(c_str1: usize, c_str2: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const s1 = toVal(rt, c_str1);
    const s2 = toVal(rt, c_str2);
    return toC(rt, unwrap(rt, rt.callRuby(s1, "+", &.{s2})));
}

pub export fn rb_str_dup(c_str: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    syncStringRead(rt, c_str);
    const str = toVal(rt, c_str);
    return toC(rt, unwrap(rt, rt.dupString(str)));
}

pub export fn rb_str_subseq(c_str: usize, beg_in: c_long, len_in: c_long) callconv(.c) usize {
    const rt = getActiveRuntime();
    syncStringRead(rt, c_str);
    const str = toVal(rt, c_str);
    if (beg_in < 0 or len_in < 0) return Value.qnil.raw();
    const bytes = str.cast(RString).slice();
    const beg: usize = @intCast(beg_in);
    if (beg > bytes.len) return Value.qnil.raw();
    const len: usize = @min(@as(usize, @intCast(len_in)), bytes.len - beg);

    const scope = rt.newScope();
    defer scope.release();
    const held = scope.hold(RString, str);
    const enc = str.encodingIndex();
    const sub = unwrap(rt, RString.initSizedBuffer(rt, len, rt.cString));
    const src = held.ptr().slice()[beg .. beg + len];
    const dst = sub.cast(RString).mutablePtr();
    @memcpy(dst[0..len], src);
    sub.cast(RString).len = len;
    sub.setEncodingIndex(enc);
    if (held.get().cachedCoderange() == .seven_bit) {
        sub.setCoderange(.seven_bit);
    }
    return toC(rt, sub);
}

pub export fn rb_str_substr(c_str: usize, beg_in: c_long, len_in: c_long) callconv(.c) usize {
    const rt = getActiveRuntime();
    if (len_in < 0) return Value.qnil.raw();
    syncStringRead(rt, c_str);
    const str = toVal(rt, c_str);
    const w = encoding.chars.Walker.init(str.encodingIndex(), str.coderange());
    const bytes = str.cast(RString).slice();
    const total: i64 = @intCast(w.count(bytes));
    var beg: i64 = beg_in;
    if (beg < 0) beg += total;
    if (beg < 0 or beg > total) return Value.qnil.raw();
    const byte_off = w.offsetOf(bytes, @intCast(beg));
    const byte_len = w.offsetOf(bytes[byte_off..], @intCast(len_in));
    return rb_str_subseq(c_str, @intCast(byte_off), @intCast(byte_len));
}

pub export fn rb_str_modify(c_str: usize) callconv(.c) void {
    const rt = getActiveRuntime();
    rt.shared.c_handles.flushStringPtr(c_str, null);
    unwrapVoid(rt, RString.modify(rt, toVal(rt, c_str)));
}

pub export fn rb_str_modify_expand(c_str: usize, expand: c_long) callconv(.c) void {
    const rt = getActiveRuntime();
    if (expand < 0) raiseErr(rt, rt.raiseWith(rt.eArgumentError, "negative expanding string size"));
    rt.shared.c_handles.flushStringPtr(c_str, null);
    unwrapVoid(rt, RString.modifyExpand(rt, toVal(rt, c_str), @intCast(expand)));
}

pub export fn rb_str_resize(c_str: usize, len: c_long) callconv(.c) usize {
    const rt = getActiveRuntime();
    if (len < 0) raiseErr(rt, rt.raiseWith(rt.eArgumentError, "negative string size (or size too big)"));
    rt.shared.c_handles.flushStringPtr(c_str, null);
    unwrapVoid(rt, RString.resize(rt, toVal(rt, c_str), @intCast(len)));
    return c_str;
}

pub export fn rb_str_set_len(c_str: usize, len: c_long) callconv(.c) void {
    const rt = getActiveRuntime();
    if (len < 0) raiseErr(rt, rt.raiseWith(rt.eArgumentError, "negative string size (or size too big)"));
    const ulen: usize = @intCast(len);
    const val = toVal(rt, c_str);
    if (!val.isString()) {
        raiseErr(rt, rt.raisef(rt.eTypeError, "wrong argument type {s} (expected String)", .{rt.nameOfClassOf(val)}));
    }
    if (val.isFrozen()) raiseErr(rt, rt.raiseFrozen(val));
    if (ulen > val.cast(RString).capacity()) {
        raiseErr(rt, rt.raiseWith(rt.eArgumentError, "string size too big"));
    }
    rt.shared.c_handles.syncStringPtr(c_str, ulen);
    unwrapVoid(rt, RString.setLen(rt, val, ulen));
}

pub export fn rb_str_capacity(c_str: usize) callconv(.c) usize {
    return readVal(c_str).cast(RString).capacity();
}

pub export fn rb_str_equal(c_str1: usize, c_str2: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_str1), "==", &.{toVal(rt, c_str2)})));
}

pub export fn rb_str_cmp(c_str1: usize, c_str2: usize) callconv(.c) c_int {
    const rt = getActiveRuntime();
    syncStringRead(rt, c_str1);
    syncStringRead(rt, c_str2);
    const s1 = toVal(rt, c_str1).cast(RString).slice();
    const s2 = toVal(rt, c_str2).cast(RString).slice();
    return switch (std.mem.order(u8, s1, s2)) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}

pub export fn rb_str_intern(c_str: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const str = toVal(rt, c_str);
    return toC(rt, unwrap(rt, rt.callRuby(str, "to_sym", &.{})));
}

pub export fn rb_str_locktmp(c_str: usize) callconv(.c) void {
    const rt = getActiveRuntime();
    unwrapVoid(rt, RString.lock(rt, toVal(rt, c_str)));
}
pub export fn rb_str_unlocktmp(c_str: usize) callconv(.c) void {
    const rt = getActiveRuntime();
    unwrapVoid(rt, RString.unlock(rt, toVal(rt, c_str)));
}

pub export fn rb_rstring_ptr(c_val: usize) callconv(.c) ?[*]u8 {
    const rt = getActiveRuntime();
    const val = toVal(rt, c_val);
    if (!val.isString()) return null;
    return rt.shared.c_handles.rstringPtr(rt, c_val, val) catch raiseErr(rt, error.OutOfMemory);
}

pub export fn rb_rstring_len(c_val: usize) callconv(.c) c_long {
    const val = readVal(c_val);
    if (!val.isString()) return 0;
    return @intCast(val.cast(RString).byteLen());
}

pub export fn rb_string_value(ptr: *usize) callconv(.c) usize {
    const val = readVal(ptr.*);
    if (val.isString()) return ptr.*;
    const converted = rb_convert_type(ptr.*, @intCast(hp.RUBY_T_STRING), "String", "to_str");
    ptr.* = converted;
    return converted;
}

pub export fn rb_string_value_ptr(ptr: *usize) callconv(.c) ?[*]u8 {
    const c_val = rb_string_value(ptr);
    return rb_rstring_ptr(c_val);
}

pub export fn rb_string_value_cstr(ptr: *usize) callconv(.c) ?[*:0]u8 {
    const rt = getActiveRuntime();
    const c_val = rb_string_value(ptr);
    syncStringRead(rt, c_val);
    const val = toVal(rt, c_val);
    const slice = val.cast(RString).slice();
    if (std.mem.indexOfScalar(u8, slice, 0) != null) {
        raiseErr(rt, rt.raiseWith(rt.eArgumentError, "string contains null byte"));
    }
    const cstr = (rt.shared.c_handles.stringValueCStr(c_val, val) catch raiseErr(rt, error.OutOfMemory)) orelse return null;
    return @constCast(cstr);
}

pub export fn rb_String(c_val: usize) callconv(.c) usize {
    const val = readVal(c_val);
    if (val.isString()) return c_val;
    return rb_convert_type(c_val, @intCast(hp.RUBY_T_STRING), "String", "to_s");
}

pub export fn rb_obj_as_string(c_obj: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const obj = toVal(rt, c_obj);
    if (obj.isString()) return c_obj;
    const res = unwrap(rt, rt.callRuby(obj, "to_s", &.{}));
    if (!res.isString()) {
        return toC(rt, unwrap(rt, rt.newString("#<Object>")));
    }
    return toC(rt, res);
}

pub export fn rb_inspect(c_obj: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const obj = toVal(rt, c_obj);
    const res = unwrap(rt, rt.callRuby(obj, "inspect", &.{}));
    return rb_obj_as_string(toC(rt, res));
}

pub export fn rb_check_string_type(c_val: usize) callconv(.c) usize {
    return rb_check_convert_type(c_val, @intCast(hp.RUBY_T_STRING), "String", "to_str");
}

pub export fn rb_convert_type(c_val: usize, t: c_int, tname: [*:0]const u8, method: [*:0]const u8) callconv(.c) usize {
    const rt = getActiveRuntime();
    if (rb_type(c_val) == t) return c_val;
    const val = toVal(rt, c_val);
    const mname = std.mem.span(method);
    const tn = std.mem.span(tname);
    const id = rt.intern(mname) catch |err| raiseErr(rt, err);
    if (rt.findMethod(val, id) == null) {
        const cname = if (val.isNil()) "nil" else if (val == Value.qtrue) "true" else if (val == Value.qfalse) "false" else rt.nameOfClassOf(val);
        raiseErr(rt, rt.raisef(rt.eTypeError, "no implicit conversion of {s} into {s}", .{ cname, tn }));
    }
    const res = unwrap(rt, rt.dispatch(id, val, &.{}));
    const res_c = toC(rt, res);
    if (rb_type(res_c) != t) {
        const cname = rt.nameOfClassOf(val);
        raiseErr(rt, rt.raisef(rt.eTypeError, "can't convert {s} into {s} ({s}#{s} gives {s})", .{
            cname,
            tn,
            cname,
            mname,
            rt.nameOfClassOf(res),
        }));
    }
    return res_c;
}

pub export fn rb_check_convert_type(c_val: usize, t: c_int, tname: [*:0]const u8, method: [*:0]const u8) callconv(.c) usize {
    const rt = getActiveRuntime();
    if (rb_type(c_val) == t) return c_val;
    const val = toVal(rt, c_val);
    if (val.isNil()) return Value.qnil.raw();
    const mname = std.mem.span(method);
    const tn = std.mem.span(tname);
    const id = rt.intern(mname) catch |err| raiseErr(rt, err);
    if (rt.findMethod(val, id) == null) return Value.qnil.raw();
    const res = unwrap(rt, rt.dispatch(id, val, &.{}));
    if (res.isNil()) return Value.qnil.raw();
    const res_c = toC(rt, res);
    if (rb_type(res_c) != t) {
        const cname = rt.nameOfClassOf(val);
        raiseErr(rt, rt.raisef(rt.eTypeError, "can't convert {s} into {s} ({s}#{s} gives {s})", .{
            cname,
            tn,
            cname,
            mname,
            rt.nameOfClassOf(res),
        }));
    }
    return res_c;
}

// ============================================================================
// Type Inspection, Object & Ivars
// ============================================================================

pub export fn rb_type(c_val: usize) callconv(.c) c_int {
    const val = readVal(c_val);
    if (val.isFixnum()) return @intCast(hp.RUBY_T_FIXNUM);
    if (val.isFlonum()) return @intCast(hp.RUBY_T_FLOAT);
    if (val.isSymbol()) return @intCast(hp.RUBY_T_SYMBOL);
    if (val == .qnil) return @intCast(hp.RUBY_T_NIL);
    if (val == .qtrue) return @intCast(hp.RUBY_T_TRUE);
    if (val == .qfalse) return @intCast(hp.RUBY_T_FALSE);
    if (val == .qundef) return @intCast(hp.RUBY_T_UNDEF);
    if (val.isHeapObject()) {
        return switch (val.header().bits.layout) {
            .string => @intCast(hp.RUBY_T_STRING),
            .array => @intCast(hp.RUBY_T_ARRAY),
            .hash => @intCast(hp.RUBY_T_HASH),
            .class => @intCast(hp.RUBY_T_CLASS),
            .module => @intCast(hp.RUBY_T_MODULE),
            .float => @intCast(hp.RUBY_T_FLOAT),
            .bignum => @intCast(hp.RUBY_T_BIGNUM),
            .regexp => @intCast(hp.RUBY_T_REGEXP),
            .match_data => @intCast(hp.RUBY_T_MATCH),
            .struct_ => @intCast(hp.RUBY_T_STRUCT),
            .io => @intCast(hp.RUBY_T_FILE),
            .data => @intCast(hp.RUBY_T_DATA),
            // Plain objects here, but extensions test for them by type.
            .object => if (readRealClass(val) == readVal(rb_cRational))
                @intCast(hp.RUBY_T_RATIONAL)
            else if (readRealClass(val) == readVal(rb_cComplex))
                @intCast(hp.RUBY_T_COMPLEX)
            else
                @intCast(hp.RUBY_T_OBJECT),
            else => @intCast(hp.RUBY_T_OBJECT),
        };
    }
    return @intCast(hp.RUBY_T_NONE);
}

pub export fn rb_check_type(c_val: usize, expected_type: c_int) callconv(.c) void {
    if (rb_type(c_val) == expected_type) return;
    const rt = getActiveRuntime();
    raiseErr(rt, rt.raisef(rt.eTypeError, "wrong argument type {s}", .{rt.nameOfClassOf(readVal(c_val))}));
}

pub export fn rb_unexpected_type(c_val: usize, expected_type: c_int) callconv(.c) void {
    rb_check_type(c_val, expected_type);
}

pub export fn rb_obj_class(c_val: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const val = toVal(rt, c_val);
    return toC(rt, rt.realClassOf(val));
}

pub export fn rb_obj_classname(c_val: usize) callconv(.c) [*:0]const u8 {
    return rb_class2name(rb_obj_class(c_val));
}

pub export fn rb_class2name(c_klass: usize) callconv(.c) [*:0]const u8 {
    const rt = getActiveRuntime();
    const klass = toVal(rt, c_klass);
    var buf: [128]u8 = undefined;
    const name = klass.cast(RClass).class2name(&buf);
    return (rt.shared.c_handles.setSlotCStr(c_klass, name) catch "Object") orelse "Object";
}

/// Qtrue or Qfalse. ZRuby's Qfalse isn't 0, so C code comparing with Qfalse
/// needs the real one.
inline fn cBool(b: bool) usize {
    return if (b) Value.qtrue.raw() else hp.c_qfalse;
}

pub export fn rb_obj_is_kind_of(c_obj: usize, c_klass: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    return cBool(rt.isKindOf(toVal(rt, c_obj), toVal(rt, c_klass)));
}

/// Whether `obj` is a Proc object, by its layout as CRuby checks its data type.
pub export fn rb_obj_is_proc(c_obj: usize) callconv(.c) usize {
    return cBool(readVal(c_obj).isLayout(.block));
}

fn checkProc(rt: *Runtime, obj: Value) void {
    if (!obj.isLayout(.block)) {
        raiseErr(rt, rt.raisef(rt.eTypeError, "wrong argument type {s} (expected proc)", .{rt.nameOfClassOf(obj)}));
    }
}

/// The Proc's own arity, as Proc#arity computes it, without calling a method.
pub export fn rb_proc_arity(c_proc: usize) callconv(.c) c_int {
    const rt = getActiveRuntime();
    const proc = toVal(rt, c_proc);
    checkProc(rt, proc);
    const arity = unwrap(rt, RBlock.procArity(rt, proc));
    return @intCast(arity.toInt());
}

/// Calls the Proc with the elements of `args`, an Array, like `rb_apply`. It runs
/// the block directly, as Proc#call does, so nothing can redefine what it calls.
pub export fn rb_proc_call(c_proc: usize, c_args: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const scope = rt.newScope();
    defer scope.release();
    const proc = scope.holdRef(toVal(rt, c_proc));
    checkProc(rt, proc.get());
    const args_val = toVal(rt, c_args);
    if (!args_val.isArray()) raiseErr(rt, rt.raiseWith(rt.eTypeError, "rb_proc_call: args must be an Array"));
    return toC(rt, unwrap(rt, callBlockArray(rt, proc.get(), args_val)));
}

pub export fn rb_obj_is_instance_of(c_obj: usize, c_klass: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    return cBool(rt.realClassOf(toVal(rt, c_obj)) == toVal(rt, c_klass));
}

pub export fn rb_respond_to(c_obj: usize, id: usize) callconv(.c) c_int {
    const rt = getActiveRuntime();
    const obj = toVal(rt, c_obj);
    const sym_id = cIdToSymId(rt, id);
    return if (rt.findMethod(obj, sym_id) != null) 1 else 0;
}

pub export fn rb_obj_respond_to(c_obj: usize, id: usize, _: c_int) callconv(.c) c_int {
    return rb_respond_to(c_obj, id);
}

pub export fn rb_equal(c_obj1: usize, c_obj2: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const b = unwrapVoidOrBool(rt, rt.equal(toVal(rt, c_obj1), toVal(rt, c_obj2)));
    return cBool(b);
}

fn unwrapVoidOrBool(rt: *Runtime, res: Error!bool) bool {
    return res catch |err| raiseErr(rt, err);
}

pub export fn rb_ivar_get(c_obj: usize, id: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const obj = toVal(rt, c_obj);
    const sym_id = cIdToSymId(rt, id);
    return toC(rt, obj.readIvar(rt, sym_id) catch |err| raiseErr(rt, err));
}

pub export fn rb_attr_get(c_obj: usize, id: usize) callconv(.c) usize {
    return rb_ivar_get(c_obj, id);
}

pub export fn rb_ivar_set(c_obj: usize, id: usize, c_val: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const obj = toVal(rt, c_obj);
    const val = toVal(rt, c_val);
    const sym_id = cIdToSymId(rt, id);
    unwrapVoid(rt, obj.writeIvar(rt, sym_id, val));
    return c_val;
}

pub export fn rb_ivar_defined(c_obj: usize, id: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const obj = toVal(rt, c_obj);
    const sym_id = cIdToSymId(rt, id);
    return cBool(obj.ivarDefined(rt, sym_id));
}

pub export fn rb_gv_get(name: [*:0]const u8) callconv(.c) usize {
    const rt = getActiveRuntime();
    const n = std.mem.span(name);
    var buf: [128]u8 = undefined;
    const gname = if (n.len > 0 and n[0] == '$') n else (std.fmt.bufPrint(&buf, "${s}", .{n}) catch n);
    const id = rt.intern(gname) catch |err| raiseErr(rt, err);
    rt.checkGlobalAccess(id) catch |err| raiseErr(rt, err);
    return toC(rt, rt.globalGet(id));
}

pub export fn rb_gv_set(name: [*:0]const u8, c_val: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const n = std.mem.span(name);
    var buf: [128]u8 = undefined;
    const gname = if (n.len > 0 and n[0] == '$') n else (std.fmt.bufPrint(&buf, "${s}", .{n}) catch n);
    const val = toVal(rt, c_val);
    const scope = rt.newScope();
    defer scope.release();
    const held = scope.holdRef(val);
    const id = rt.intern(gname) catch |err| raiseErr(rt, err);
    const checked = unwrap(rt, rt.primitiveGvarCheck(rt.id2sym(id), held.get()));
    unwrapVoid(rt, rt.globalSet(id, checked));
    return c_val;
}

/// ZRuby has no `$_` outside `-n`/`-p`, and there it's a Ruby local C can't reach.
pub export fn rb_lastline_get() callconv(.c) usize {
    return Value.qnil.raw();
}

pub export fn rb_lastline_set(c_val: usize) callconv(.c) void {
    _ = c_val;
}

pub export fn rb_backref_get() callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, rt.backref());
}

pub export fn rb_backref_set(c_val: usize) callconv(.c) void {
    const rt = getActiveRuntime();
    _ = rt.setBackref(toVal(rt, c_val));
}

// ============================================================================
// Symbols & Numbers
// ============================================================================

const c_id_ascii_bias: usize = 0x4000_0000;

fn symIdToCId(rt: *Runtime, sym_id: SymbolId) usize {
    const slice = rt.shared.symbols.nameOf(sym_id);
    if (slice.len == 1 and slice[0] > 0x20 and slice[0] < 0x7f) {
        return slice[0];
    }
    return @as(usize, @backingInt(sym_id)) + c_id_ascii_bias;
}

fn cIdToSymId(rt: *Runtime, id: usize) SymbolId {
    if (id > 0 and id < 128) {
        const b = [1]u8{@intCast(id)};
        return rt.intern(&b) catch |err| raiseErr(rt, err);
    }
    if (id >= c_id_ascii_bias) {
        return @fromBackingInt(@intCast(id - c_id_ascii_bias));
    }
    return @fromBackingInt(@intCast(id));
}

pub export fn rb_intern(name: [*:0]const u8) callconv(.c) usize {
    const rt = getActiveRuntime();
    const sym_id = rt.intern(std.mem.span(name)) catch |err| raiseErr(rt, err);
    return symIdToCId(rt, sym_id);
}

/// Symbols are UTF-8 or binary, so the encoding adds nothing to the name.
pub export fn rb_intern3(name: [*]const u8, len: c_long, enc: ?*anyopaque) callconv(.c) usize {
    if (enc == null) return rb_intern2(name, len);
    const rt = getActiveRuntime();
    if (len < 0) raiseErr(rt, rt.raiseWith(rt.eArgumentError, "negative string size (or size too big)"));
    const sym_id = rt.internWithEncoding(name[0..@intCast(len)], strEncOf(enc)) catch |err| raiseErr(rt, err);
    return symIdToCId(rt, sym_id);
}

pub export fn rb_intern2(name: [*]const u8, len: c_long) callconv(.c) usize {
    const rt = getActiveRuntime();
    const sym_id = rt.intern(name[0..@intCast(len)]) catch |err| raiseErr(rt, err);
    return symIdToCId(rt, sym_id);
}

pub export fn rb_intern_str(c_str: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    syncStringRead(rt, c_str);
    const str = toVal(rt, c_str);
    const sym_id = rt.internWithEncoding(str.cast(RString).slice(), str.encodingIndex()) catch |err| raiseErr(rt, err);
    return symIdToCId(rt, sym_id);
}

pub export fn rb_id2name(id: usize) callconv(.c) ?[*:0]const u8 {
    const rt = getActiveRuntime();
    const sym_id = cIdToSymId(rt, id);
    const slice = rt.shared.symbols.nameOf(sym_id);
    return @ptrCast(slice.ptr);
}

pub export fn rb_id2str(id: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const sym_id = cIdToSymId(rt, id);
    return toC(rt, unwrap(rt, rt.symbolString(sym_id)));
}

pub export fn rb_sym2str(c_sym: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const val = toVal(rt, c_sym);
    if (val.isSymbol()) return toC(rt, unwrap(rt, rt.symString(val)));
    return rb_id2str(rb_sym2id(c_sym));
}

pub export fn rb_id2sym(id: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const sym_id = cIdToSymId(rt, id);
    return toC(rt, rt.id2sym(sym_id));
}

pub export fn rb_sym2id(c_sym: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const val = toVal(rt, c_sym);
    if (val.isSymbol()) {
        const id = rt.symToId(val) catch |err| raiseErr(rt, err);
        return symIdToCId(rt, id);
    }
    return 0;
}

pub export fn rb_int2big(n: isize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const big = RBignum.fromI128(rt, @intCast(n)) catch |err| raiseErr(rt, err);
    return toC(rt, big);
}

pub export fn rb_int2inum(n: isize) callconv(.c) usize {
    const i: i64 = @intCast(n);
    if (Value.fixnumFits(i)) return Value.fromInt(i).raw();
    return rb_int2big(n);
}

pub export fn rb_uint2inum(n: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    if (n <= @as(usize, @intCast(Value.FIXNUM_MAX))) {
        return Value.fromInt(@intCast(n)).raw();
    }
    const big = RBignum.fromI128(rt, @intCast(n)) catch |err| raiseErr(rt, err);
    return toC(rt, big);
}

pub export fn rb_ll2inum(n: c_longlong) callconv(.c) usize {
    const rt = getActiveRuntime();
    const i: i64 = @intCast(n);
    if (Value.fixnumFits(i)) return Value.fromInt(i).raw();
    const big = RBignum.fromI128(rt, i) catch |err| raiseErr(rt, err);
    return toC(rt, big);
}

pub export fn rb_ull2inum(n: c_ulonglong) callconv(.c) usize {
    return rb_uint2inum(@intCast(n));
}

fn coerceToInteger(rt: *Runtime, val: Value) Value {
    if (val.isFixnum() or val.isBignum()) return val;
    if (val.isFloat()) {
        const f = val.floatValue();
        if (std.math.isNan(f) or std.math.isInf(f)) {
            raiseErr(rt, rt.raiseWith(rt.eFloatDomainError, "float domain error"));
        }
        return unwrap(rt, bignum.fromF64(rt, f));
    }
    if (val.isNil()) raiseErr(rt, rt.raiseWith(rt.eTypeError, "no implicit conversion from nil to integer"));
    if (val == Value.qtrue) raiseErr(rt, rt.raiseWith(rt.eTypeError, "no implicit conversion of true into Integer"));
    if (val == Value.qfalse) raiseErr(rt, rt.raiseWith(rt.eTypeError, "no implicit conversion of false into Integer"));
    const id_to_int = rt.intern("to_int") catch |err| raiseErr(rt, err);
    if (rt.findMethod(val, id_to_int) == null) {
        raiseErr(rt, rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(val)}));
    }
    const res = unwrap(rt, rt.dispatch(id_to_int, val, &.{}));
    if (!res.isFixnum() and !res.isBignum()) {
        const cname = rt.nameOfClassOf(val);
        raiseErr(rt, rt.raisef(rt.eTypeError, "can't convert {s} into Integer ({s}#to_int gives {s})", .{ cname, cname, rt.nameOfClassOf(res) }));
    }
    return res;
}

fn bignumToI64(b: *RBignum) ?i64 {
    const ds = b.digits();
    var n = ds.len;
    while (n > 0 and ds[n - 1] == 0) n -= 1;
    if (n == 0) return 0;
    if (n > 1) return null;
    const mag = ds[0];
    if (b.isNegative()) {
        if (mag == 0x8000_0000_0000_0000) return std.math.minInt(i64);
        if (mag > 0x8000_0000_0000_0000) return null;
        return -@as(i64, @intCast(mag));
    } else {
        if (mag > @as(u64, @intCast(std.math.maxInt(i64)))) return null;
        return @intCast(mag);
    }
}

pub export fn rb_num2long(c_val: usize) callconv(.c) c_long {
    const rt = getActiveRuntime();
    const v = coerceToInteger(rt, toVal(rt, c_val));
    if (v.isFixnum()) return @intCast(v.toInt());
    if (v.isBignum()) {
        const i = bignumToI64(v.cast(RBignum)) orelse raiseErr(rt, rt.raiseWith(rt.eRangeError, "bignum too big to convert into 'long'"));
        return @intCast(i);
    }
    unreachable;
}

pub export fn rb_num2ulong(c_val: usize) callconv(.c) c_ulong {
    const rt = getActiveRuntime();
    const v = coerceToInteger(rt, toVal(rt, c_val));
    if (v.isFixnum()) return @bitCast(@as(c_long, @intCast(v.toInt())));
    if (v.isBignum()) {
        const b = v.cast(RBignum);
        if (b.isNegative()) {
            const i = bignumToI64(b) orelse raiseErr(rt, rt.raiseWith(rt.eRangeError, "bignum out of range of unsigned long"));
            return @bitCast(@as(c_long, @intCast(i)));
        }
        const ds = b.digits();
        var n = ds.len;
        while (n > 0 and ds[n - 1] == 0) n -= 1;
        if (n > 1) raiseErr(rt, rt.raiseWith(rt.eRangeError, "bignum too big to convert into 'unsigned long'"));
        return if (n == 0) 0 else @intCast(ds[0]);
    }
    unreachable;
}

pub export fn rb_num2int(c_val: usize) callconv(.c) c_int {
    const rt = getActiveRuntime();
    const n = rb_num2long(c_val);
    if (n < std.math.minInt(c_int) or n > std.math.maxInt(c_int)) {
        raiseErr(rt, rt.raisef(rt.eRangeError, "integer {d} too big to convert to 'int'", .{n}));
    }
    return @intCast(n);
}

pub export fn rb_num2uint(c_val: usize) callconv(.c) c_uint {
    return @truncate(rb_num2ulong(c_val));
}

pub export fn rb_num2ll(c_val: usize) callconv(.c) c_longlong {
    return @intCast(rb_num2long(c_val));
}

pub export fn rb_num2ull(c_val: usize) callconv(.c) c_ulonglong {
    return @intCast(rb_num2ulong(c_val));
}

pub export fn rb_num2dbl(c_val: usize) callconv(.c) f64 {
    const rt = getActiveRuntime();
    const val = toVal(rt, c_val);
    if (val.isFloat()) return val.floatValue();
    if (val.isFixnum()) return @floatFromInt(val.toInt());
    if (val.isBignum()) return bignum.toF64(val);
    const f = unwrap(rt, rt.callRuby(val, "to_f", &.{}));
    return f.floatValue();
}

pub export fn rb_num2chr(c_val: usize) callconv(.c) u8 {
    const rt = getActiveRuntime();
    syncStringRead(rt, c_val);
    const val = toVal(rt, c_val);
    if (val.isString() and val.cast(RString).byteLen() >= 1) {
        return val.cast(RString).slice()[0];
    }
    return @truncate(@as(u32, @bitCast(rb_num2int(c_val))));
}

pub export fn rb_float_new(d: f64) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, RNumeric.newFloat(rt, d)));
}

pub export fn rb_Integer(c_val: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, rt.callRuby(rt.mKernel, "Integer", &.{toVal(rt, c_val)})));
}

pub export fn rb_Float(c_val: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, rt.callRuby(rt.mKernel, "Float", &.{toVal(rt, c_val)})));
}

pub export fn rb_str2inum(c_str: usize, base: c_int) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_str), "to_i", &.{Value.fromInt(base)})));
}

pub export fn rb_cstr2inum(str: [*:0]const u8, base: c_int) callconv(.c) usize {
    return rb_str2inum(rb_str_new_cstr(str), base);
}

// ============================================================================
// Arrays & Hashes
// ============================================================================

pub export fn rb_ary_new() callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, RArray.init(rt, 0, rt.cArray)));
}

pub export fn rb_ary_new_capa(capa: c_long) callconv(.c) usize {
    const rt = getActiveRuntime();
    const ucap: usize = if (capa <= 0) 0 else @intCast(capa);
    return toC(rt, unwrap(rt, RArray.init(rt, ucap, rt.cArray)));
}

pub export fn rb_ary_new_from_values(n: c_long, elts: ?[*]const usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const un: usize = if (n <= 0) 0 else @intCast(n);
    const scope = rt.newScope();
    defer scope.release();
    const ary = scope.hold(RArray, unwrap(rt, RArray.init(rt, un, rt.cArray)));
    if (elts) |e| {
        for (0..un) |i| {
            unwrapVoid(rt, ary.ptr().push(rt, toVal(rt, e[i])));
        }
    }
    return toC(rt, ary.get());
}

pub export fn rb_ary_push(c_ary: usize, c_item: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const ary = toVal(rt, c_ary);
    const item = toVal(rt, c_item);
    unwrapVoid(rt, ary.cast(RArray).push(rt, item));
    return c_ary;
}

pub export fn rb_ary_pop(c_ary: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const ary = toVal(rt, c_ary);
    return toC(rt, ary.cast(RArray).pop());
}

pub export fn rb_ary_shift(c_ary: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const ary = toVal(rt, c_ary);
    return toC(rt, unwrap(rt, rt.callRuby(ary, "shift", &.{})));
}

pub export fn rb_ary_unshift(c_ary: usize, c_item: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const ary = toVal(rt, c_ary);
    _ = unwrap(rt, rt.callRuby(ary, "unshift", &.{toVal(rt, c_item)}));
    return c_ary;
}

pub export fn rb_ary_entry(c_ary: usize, offset: c_long) callconv(.c) usize {
    const val = readVal(c_ary).cast(RArray).get(offset) catch Value.qnil;
    if (current_mark_visit != null) {
        const c_val = handlePool().toCValueWhileMarking(val);
        rb_gc_mark(c_val); // A handle made here was not in the roots.
        return c_val;
    }
    return toC(getActiveRuntime(), val);
}

pub export fn rb_ary_store(c_ary: usize, idx: c_long, c_val: usize) callconv(.c) void {
    const rt = getActiveRuntime();
    const ary = toVal(rt, c_ary);
    const val = toVal(rt, c_val);
    _ = unwrap(rt, ary.cast(RArray).put(rt, Value.fromInt(idx), val));
}

pub export fn rb_ary_dup(c_ary: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, rt.dupArray(toVal(rt, c_ary))));
}

pub export fn rb_ary_join(c_ary: usize, c_sep: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const ary = toVal(rt, c_ary);
    const sep = toVal(rt, c_sep);
    return toC(rt, unwrap(rt, rt.callRuby(ary, "join", if (sep.isNil()) &.{} else &.{sep})));
}

pub export fn rb_ary_clear(c_ary: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    _ = unwrap(rt, RArray.builtinArySetLen(rt, toVal(rt, c_ary), Value.fromInt(0)));
    return c_ary;
}

pub export fn rb_rarray_len(c_ary: usize) callconv(.c) c_long {
    const ary = readVal(c_ary);
    if (!ary.isArray()) return 0;
    return @intCast(ary.cast(RArray).len());
}

pub export fn rb_rarray_const_ptr(c_ary: usize) callconv(.c) ?[*]const usize {
    const rt = getActiveRuntime();
    const ary = toVal(rt, c_ary);
    if (!ary.isArray()) return null;
    const items = ary.cast(RArray).slice();
    return rt.shared.c_handles.rarrayConstPtr(rt, c_ary, items, ary.isFrozen()) catch |err| raiseErr(rt, err);
}

pub export fn rb_Array(c_val: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const val = toVal(rt, c_val);
    if (val.isArray()) return c_val;
    return toC(rt, unwrap(rt, rt.callRuby(rt.mKernel, "Array", &.{val})));
}

pub export fn rb_check_array_type(c_val: usize) callconv(.c) usize {
    return rb_check_convert_type(c_val, @intCast(hp.RUBY_T_ARRAY), "Array", "to_ary");
}

pub export fn rb_hash_new() callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, RHash.init(rt, 0, rt.cHash)));
}

pub export fn rb_hash_new_capa(capa: c_long) callconv(.c) usize {
    const rt = getActiveRuntime();
    const cap: usize = if (capa > 0) @intCast(capa) else 0;
    return toC(rt, unwrap(rt, RHash.init(rt, cap, rt.cHash)));
}

pub export fn rb_hash_dup(c_hash: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const h = toVal(rt, c_hash);
    if (!h.isHash()) raiseErr(rt, rt.raisef(rt.eTypeError, "wrong argument type {s} (expected Hash)", .{rt.nameOfClassOf(h)}));
    return toC(rt, unwrap(rt, hash_mod.primHashDup(rt, h)));
}

pub export fn rb_hash_bulk_insert(argc: c_long, argv: ?[*]const usize, c_hash: usize) callconv(.c) void {
    const rt = getActiveRuntime();
    if (argc <= 0) return;
    if (@rem(argc, 2) != 0) raiseErr(rt, rt.raisef(rt.eArgumentError, "odd number of arguments for Hash", .{}));
    const ptr = argv orelse return;
    const scope = rt.newScope();
    defer scope.release();
    const h = scope.holdRef(toVal(rt, c_hash));
    const n: usize = @intCast(argc);
    var i: usize = 0;
    while (i < n) : (i += 2) {
        syncStringRead(rt, ptr[i]);
        syncStringRead(rt, ptr[i + 1]);
        const k = toVal(rt, ptr[i]);
        const v = toVal(rt, ptr[i + 1]);
        _ = unwrap(rt, RHash.hashAset(rt, h.get(), k, v));
    }
}

pub const RbHashUpdateFunc = *const fn (usize, usize, usize) callconv(.c) usize;

pub export fn rb_hash_update_by(c_hash1: usize, c_hash2: usize, func: ?RbHashUpdateFunc) callconv(.c) usize {
    const rt = getActiveRuntime();
    syncAllDirtyStrings(rt);
    const scope = rt.newScope();
    defer scope.release();
    const h1 = scope.holdRef(toVal(rt, c_hash1));
    const h2 = scope.holdRef(toVal(rt, c_hash2));
    if (!h1.get().isHash()) raiseErr(rt, rt.raisef(rt.eTypeError, "wrong argument type {s} (expected Hash)", .{rt.nameOfClassOf(h1.get())}));
    if (!h2.get().isHash()) raiseErr(rt, rt.raisef(rt.eTypeError, "wrong argument type {s} (expected Hash)", .{rt.nameOfClassOf(h2.get())}));

    const bound = h2.get().cast(RHash).entryBound();
    const rebuilds = h2.get().cast(RHash).rebuilds();
    var idx: usize = 0;
    while (true) {
        const at = h2.get().cast(RHash).nextLiveEntry(idx, bound, rebuilds) catch
            raiseErr(rt, RHash.raiseModified(rt));
        const pos = at orelse break;
        const pair = h2.get().cast(RHash).entryAt(pos) orelse break;
        const each = rt.newScope();
        defer each.release();
        const k = each.holdRef(pair.key);
        var val = pair.value;
        if (func) |cb| {
            const v_new = each.holdRef(val);
            const old_opt = h1.get().cast(RHash).get(rt, k.get()) catch |err| raiseErr(rt, err);
            if (old_opt) |old_v| {
                const c_k = toC(rt, k.get());
                const c_old = toC(rt, old_v);
                const c_new = toC(rt, v_new.get());
                val = toVal(rt, cb(c_k, c_old, c_new));
            } else {
                val = v_new.get();
            }
        }
        _ = unwrap(rt, RHash.hashAset(rt, h1.get(), k.get(), val));
        idx = pos + 1;
    }
    return toC(rt, h1.get());
}

pub export fn rb_hash_aref(c_hash: usize, c_key: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    syncStringRead(rt, c_key);
    const h = toVal(rt, c_hash);
    const k = toVal(rt, c_key);
    return toC(rt, unwrap(rt, RHash.aref(rt, h, k)));
}

pub export fn rb_hash_aset(c_hash: usize, c_key: usize, c_val: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    syncStringRead(rt, c_key);
    syncStringRead(rt, c_val);
    const h = toVal(rt, c_hash);
    const k = toVal(rt, c_key);
    const v = toVal(rt, c_val);
    return toC(rt, unwrap(rt, RHash.hashAset(rt, h, k, v)));
}

pub export fn rb_hash_delete(c_hash: usize, c_key: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    syncStringRead(rt, c_key);
    const h = toVal(rt, c_hash);
    const k = toVal(rt, c_key);
    const deleted = h.cast(RHash).delete(rt, k) catch |err| raiseErr(rt, err);
    return toC(rt, deleted orelse Value.qnil);
}

pub export fn rb_hash_lookup2(c_hash: usize, c_key: usize, c_def: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    syncStringRead(rt, c_key);
    const h = toVal(rt, c_hash);
    if (!h.isHash()) return c_def;
    const k = toVal(rt, c_key);
    const found = h.cast(RHash).get(rt, k) catch |err| raiseErr(rt, err);
    return if (found) |v| toC(rt, v) else c_def;
}

pub export fn rb_hash_lookup(c_hash: usize, c_key: usize) callconv(.c) usize {
    return rb_hash_lookup2(c_hash, c_key, Value.qnil.raw());
}

pub export fn rb_hash_size_num(c_hash: usize) callconv(.c) usize {
    const h = readVal(c_hash);
    if (!h.isHash()) return 0;
    return h.cast(RHash).size();
}

pub export fn rb_hash_set_ifnone(c_hash: usize, c_val: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const h = toVal(rt, c_hash);
    const val = toVal(rt, c_val);
    return toC(rt, unwrap(rt, hash_mod.primHashSetDefault(rt, h, val, Value.qfalse)));
}

// ============================================================================
// Exceptions & Warnings
// ============================================================================

pub export fn zruby_set_exception(c_exc: usize, msg: ?[*:0]const u8) callconv(.c) void {
    const rt = getActiveRuntime();
    const exc_or_class = toVal(rt, c_exc);
    const scope = rt.newScope();
    defer scope.release();
    const held_exc = scope.holdRef(exc_or_class);

    if (msg) |m| {
        const msg_val = rt.newString(std.mem.span(m)) catch return;
        const exc_obj = RException.init(rt, held_exc.get(), msg_val) catch return;
        rt.ec().errinfo = exc_obj;
    } else {
        if (held_exc.get().isClass()) {
            const msg_val = rt.newString("") catch return;
            const exc_obj = RException.init(rt, held_exc.get(), msg_val) catch return;
            rt.ec().errinfo = exc_obj;
        } else {
            rt.ec().errinfo = held_exc.get();
        }
    }
}

pub export fn rb_exc_new(c_etype: usize, ptr: [*]const u8, len: c_long) callconv(.c) usize {
    const rt = getActiveRuntime();
    const etype = toVal(rt, c_etype);
    const scope = rt.newScope();
    defer scope.release();
    const held_e = scope.holdRef(etype);
    const msg = unwrap(rt, rt.newString(ptr[0..@intCast(len)]));
    const exc = unwrap(rt, RException.init(rt, held_e.get(), msg));
    return toC(rt, exc);
}

pub export fn rb_exc_new_cstr(c_etype: usize, s: [*:0]const u8) callconv(.c) usize {
    const slice = std.mem.span(s);
    return rb_exc_new(c_etype, slice.ptr, @intCast(slice.len));
}

/// `rb_num_coerce_bin`: `y.coerce(x)`, then the operator on what that gives.
pub export fn rb_num_coerce_bin(c_x: usize, c_y: usize, func: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const x = toVal(rt, c_x);
    const y = toVal(rt, c_y);
    const pair = unwrapOpt(rt, RNumeric.coerce(rt, x, y)) orelse
        raiseErr(rt, rt.raisef(rt.eTypeError, "{s} can't be coerced into {s}", .{ rt.nameOfClassOf(y), rt.nameOfClassOf(x) }));
    return toC(rt, unwrap(rt, rt.funcall(pair[0], cIdToSymId(rt, func), &.{pair[1]})));
}

/// `rb_num_coerce_cmp`: nil when `y` can't coerce, where `bin` would raise.
pub export fn rb_num_coerce_cmp(c_x: usize, c_y: usize, func: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const pair = unwrapOpt(rt, RNumeric.coerce(rt, toVal(rt, c_x), toVal(rt, c_y))) orelse return Value.qnil.raw();
    return toC(rt, unwrap(rt, rt.funcall(pair[0], cIdToSymId(rt, func), &.{pair[1]})));
}

/// `rb_num_coerce_relop`: a comparison that must come out non-nil.
pub export fn rb_num_coerce_relop(c_x: usize, c_y: usize, func: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const x = toVal(rt, c_x);
    const y = toVal(rt, c_y);
    if (unwrapOpt(rt, RNumeric.coerce(rt, x, y))) |pair| {
        const res = unwrap(rt, rt.funcall(pair[0], cIdToSymId(rt, func), &.{pair[1]}));
        if (!res.isNil()) return toC(rt, res);
    }
    raiseErr(rt, rt.raisef(rt.eArgumentError, "comparison of {s} with {s} failed", .{ rt.nameOfClassOf(toVal(rt, c_x)), rt.nameOfClassOf(toVal(rt, c_y)) }));
}

/// `rb_to_int`: an Integer as it is, anything else through `to_int`.
pub export fn rb_to_int(c_val: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, RNumeric.toInteger(rt, toVal(rt, c_val))));
}

pub export fn rb_Rational(c_num: usize, c_den: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const id_rat = unwrapSym(rt, rt.intern("Rational"));
    return toC(rt, unwrap(rt, rt.funcall(rt.mKernel, id_rat, &.{ toVal(rt, c_num), toVal(rt, c_den) })));
}

pub export fn rb_rational_new(c_num: usize, c_den: usize) callconv(.c) usize {
    return rb_Rational(c_num, c_den);
}

pub export fn rb_rational_num(c_rat: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_rat), "numerator", &.{})));
}

pub export fn rb_rational_den(c_rat: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_rat), "denominator", &.{})));
}

/// `rb_class_name`: the class's path, or `#<Class:0x...>` for an anonymous one.
/// The class's own name, never a `to_s` or `name` it defines.
pub export fn rb_class_name(c_klass: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const klass = toVal(rt, c_klass).cast(RClass);
    // A named class's path is a heap String, which allocating a copy could move,
    // so it's duplicated as a Value; the other names are built in `buf`.
    if (klass.classpath.isHeapObject()) return toC(rt, unwrap(rt, rt.dupString(klass.classpath)));
    var buf: [256]u8 = undefined;
    return toC(rt, unwrap(rt, rt.newString(klass.class2name(&buf))));
}

pub export fn rb_class_path(c_klass: usize) callconv(.c) usize {
    return rb_class_name(c_klass);
}

pub export fn rb_big_cmp(c_x: usize, c_y: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const id_cmp = unwrapSym(rt, rt.intern("<=>"));
    return toC(rt, unwrap(rt, rt.funcall(toVal(rt, c_x), id_cmp, &.{toVal(rt, c_y)})));
}

pub export fn rb_big2str(c_val: usize, base: c_int) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_val), "to_s", &.{Value.fromInt(base)})));
}

/// `RBIGNUM_SIGN`: 1 for a positive bignum, 0 for a negative one.
pub export fn rb_big_sign(c_val: usize) callconv(.c) c_int {
    const v = readVal(c_val);
    if (!v.isBignum()) {
        const rt = getActiveRuntime();
        raiseErr(rt, rt.raisef(rt.eTypeError, "wrong argument type {s} (expected Bignum)", .{rt.nameOfClassOf(v)}));
    }
    return @intFromBool(!v.cast(RBignum).isNegative());
}

pub export fn rb_float_value(c_val: usize) callconv(.c) f64 {
    return readVal(c_val).floatValue();
}

pub export fn rb_num2short(c_val: usize) callconv(.c) c_short {
    const rt = getActiveRuntime();
    const n = rb_num2long(c_val);
    if (n < std.math.minInt(c_short) or n > std.math.maxInt(c_short))
        raiseErr(rt, rt.raisef(rt.eRangeError, "integer {d} too {s} to convert to 'short'", .{ n, if (n < 0) "small" else "big" }));
    return @intCast(n);
}

/// Like CRuby, a negative short wraps rather than raising.
pub export fn rb_num2ushort(c_val: usize) callconv(.c) c_ushort {
    const rt = getActiveRuntime();
    const n = rb_num2long(c_val);
    if (n < std.math.minInt(c_short) or n > std.math.maxInt(c_ushort))
        raiseErr(rt, rt.raisef(rt.eRangeError, "integer {d} too {s} to convert to 'unsigned short'", .{ n, if (n < 0) "small" else "big" }));
    return @truncate(@as(u64, @bitCast(n)));
}

/// `rb_must_asciicompat`: an Encoding::CompatibilityError for an ASCII-incompatible
/// string.
pub export fn rb_must_asciicompat(c_str: usize) callconv(.c) void {
    const rt = getActiveRuntime();
    const str = toVal(rt, c_str);
    const enc = unwrap(rt, rt.callRuby(str, "encoding", &.{}));
    if (unwrap(rt, rt.callRuby(enc, "ascii_compatible?", &.{})).isTruthy()) return;
    const name = unwrap(rt, rt.callRuby(enc, "to_s", &.{}));
    raiseErr(rt, rt.raisef(rt.eCompatibilityError, "ASCII incompatible encoding: {s}", .{name.cast(RString).slice()}));
}

pub export fn rb_exc_new_str(c_etype: usize, c_str: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const etype = toVal(rt, c_etype);
    const str = toVal(rt, c_str);
    const exc = unwrap(rt, RException.init(rt, etype, str));
    return toC(rt, exc);
}

pub export fn rb_syserr_fail(e: c_int, mesg: ?[*:0]const u8) callconv(.c) noreturn {
    const rt = getActiveRuntime();
    const err_enum: std.c.E = @fromBackingInt(@intCast(e));
    const detail = if (mesg) |m| std.mem.span(m) else null;
    raiseErr(rt, errno_mod.raise(rt, err_enum, detail, null));
}

pub export fn rb_syserr_fail_str(e: c_int, c_mesg: usize) callconv(.c) noreturn {
    const rt = getActiveRuntime();
    syncStringRead(rt, c_mesg);
    const err_enum: std.c.E = @fromBackingInt(@intCast(e));
    const m = toVal(rt, c_mesg);
    const detail = if (m.isString()) m.cast(RString).slice() else null;
    raiseErr(rt, errno_mod.raise(rt, err_enum, detail, null));
}

pub export fn rb_sys_fail(mesg: ?[*:0]const u8) callconv(.c) noreturn {
    rb_syserr_fail(std.c._errno().*, mesg);
}

pub export fn rb_sys_fail_str(c_mesg: usize) callconv(.c) noreturn {
    rb_syserr_fail_str(std.c._errno().*, c_mesg);
}

pub export fn rb_eof_error() callconv(.c) noreturn {
    const rt = getActiveRuntime();
    const eof_cls = toVal(rt, rb_eEOFError);
    raiseErr(rt, rt.raiseWith(eof_cls, "end of file reached"));
}

pub export fn rb_notimplement() callconv(.c) noreturn {
    const rt = getActiveRuntime();
    raiseErr(rt, rt.raiseWith(rt.eNotImplementedError, "not implemented"));
}

pub export fn rb_errinfo() callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, rt.ec().errinfo);
}

pub export fn rb_set_errinfo(c_err: usize) callconv(.c) void {
    const rt = getActiveRuntime();
    rt.ec().errinfo = toVal(rt, c_err);
}

pub export fn zruby_warn_cstr(msg: [*:0]const u8) callconv(.c) void {
    const rt = getActiveRuntime();
    rt.warn(null, null, std.mem.span(msg)) catch {};
}

pub export fn rb_assert_failure(_: [*:0]const u8, _: c_int, _: [*:0]const u8, _: [*:0]const u8) callconv(.c) void {
    @panic("Ruby C extension assertion failure");
}

pub export fn rb_out_of_long(_: isize) callconv(.c) void {
    const rt = getActiveRuntime();
    raiseErr(rt, rt.raiseWith(rt.eRangeError, "integer too big to convert into `long'"));
}

pub export fn ruby_abi_version() callconv(.c) c_ulonglong {
    return 0;
}

// ============================================================================
// Encoding C API (ruby/encoding.h)
// ============================================================================

inline fn encPtrOf(idx: encoding.Index) *const anyopaque {
    return @ptrCast(&encoding.index_cells[@backingInt(idx)]);
}

/// What a String given `enc_ptr` carries: a name-only encoding is binary.
inline fn strEncOf(enc_ptr: ?*const anyopaque) encoding.Enc {
    return encoding.Enc.of(encIdxOf(enc_ptr)) orelse .ascii_8bit;
}

inline fn oencOf(enc_ptr: ?*const anyopaque) *const onig.c.OnigEncodingType {
    return onig.encodingFor(strEncOf(enc_ptr));
}

inline fn encIdxOf(enc_ptr: ?*const anyopaque) encoding.Index {
    const p = enc_ptr orelse return .ascii_8bit;
    return @as(*const encoding.Index, @ptrCast(@alignCast(p))).*;
}

pub export fn rb_enc_coderange(c_obj: usize) callconv(.c) c_int {
    return rb_enc_str_coderange(c_obj);
}

pub export fn rb_enc_coderange_set(c_obj: usize, cr: c_int) callconv(.c) void {
    const rt = getActiveRuntime();
    const obj = toVal(rt, c_obj);
    if (!obj.isString()) return;
    obj.setCoderange(@fromBackingInt(@intCast(@as(u2, @truncate(@as(usize, @bitCast(@as(isize, cr))))))));
}

pub export fn rb_enc_coderange_clear(c_obj: usize) callconv(.c) void {
    const rt = getActiveRuntime();
    const obj = toVal(rt, c_obj);
    if (!obj.isString()) return;
    obj.setCoderange(.unknown);
}

pub export fn rb_enc_str_coderange(c_str: usize) callconv(.c) c_int {
    const rt = getActiveRuntime();
    syncStringRead(rt, c_str);
    const str = toVal(rt, c_str);
    if (!str.isString()) return 0;
    return @backingInt(str.coderange());
}

pub export fn rb_enc_str_asciionly_p(c_str: usize) callconv(.c) c_int {
    const rt = getActiveRuntime();
    syncStringRead(rt, c_str);
    const str = toVal(rt, c_str);
    if (!str.isString()) return 0;
    return if (str.asciiOnly()) 1 else 0;
}

pub export fn rb_enc_get(c_obj: usize) callconv(.c) *const anyopaque {
    const obj = readVal(c_obj);
    if (obj.isString()) return encPtrOf(obj.encodingIndex().index());
    if (obj.isSymbol()) return encPtrOf(getActiveRuntime().symEncoding(obj).index());
    if (REncoding.indexOf(obj)) |idx| return encPtrOf(idx);
    return encPtrOf(.ascii_8bit);
}

pub export fn rb_enc_from_index(idx: c_int) callconv(.c) ?*const anyopaque {
    if (idx < 0 or idx >= encoding.count) return null;
    return encPtrOf(@fromBackingInt(@intCast(idx)));
}

pub export fn rb_enc_to_index(enc: ?*const anyopaque) callconv(.c) c_int {
    if (enc == null) return 0;
    return @backingInt(encIdxOf(enc));
}

pub export fn rb_enc_find_index(name: [*:0]const u8) callconv(.c) c_int {
    const idx = encoding.fromName(std.mem.span(name)) orelse return -1;
    return @backingInt(idx);
}

pub export fn rb_enc_find(name: [*:0]const u8) callconv(.c) ?*const anyopaque {
    const idx = encoding.fromName(std.mem.span(name)) orelse return null;
    return encPtrOf(idx);
}

pub export fn rb_enc_from_encoding(enc: ?*const anyopaque) callconv(.c) usize {
    if (enc == null) return Value.qnil.raw();
    const rt = getActiveRuntime();
    return toC(rt, REncoding.of(rt, encIdxOf(enc)));
}

pub export fn rb_to_encoding(c_enc: usize) callconv(.c) *const anyopaque {
    const rt = getActiveRuntime();
    const idx = unwrapEncIndex(rt, REncoding.coerce(rt, toVal(rt, c_enc)));
    return encPtrOf(idx);
}

pub export fn rb_find_encoding(c_enc: usize) callconv(.c) ?*const anyopaque {
    const rt = getActiveRuntime();
    const v = toVal(rt, c_enc);
    if (v.isNil()) return null;
    const idx = unwrapEncIndex(rt, REncoding.coerce(rt, v));
    return encPtrOf(idx);
}

pub export fn rb_to_encoding_index(c_enc: usize) callconv(.c) c_int {
    const rt = getActiveRuntime();
    const v = toVal(rt, c_enc);
    if (v.isNil()) return -1;
    const idx = unwrapEncIndex(rt, REncoding.coerce(rt, v));
    return @backingInt(idx);
}

fn unwrapEncIndex(rt: *Runtime, res: Error!encoding.Index) encoding.Index {
    return res catch |err| raiseErr(rt, err);
}

/// `ENCODING_SET`: sets `obj`'s encoding index, raising for one that names no
/// encoding rather than leaving the old one.
pub export fn rb_enc_set_index(c_obj: usize, idx: c_int) callconv(.c) void {
    const rt = getActiveRuntime();
    const obj = toVal(rt, c_obj);
    if (obj.isFrozen()) raiseErr(rt, rt.raiseFrozen(obj));
    if (idx < 0 or idx >= encoding.count) raiseErr(rt, rt.raisef(rt.eEncodingError, "encoding index out of bound: {d}", .{idx}));
    if (!obj.isString()) raiseErr(rt, rt.raiseWith(rt.eArgumentError, "cannot set encoding on non-encoding capable object"));
    _ = rb_enc_associate_index(c_obj, idx);
}

pub export fn rb_enc_associate_index(c_obj: usize, idx: c_int) callconv(.c) usize {
    const rt = getActiveRuntime();
    const obj = toVal(rt, c_obj);
    if (obj.isFrozen()) raiseErr(rt, rt.raiseFrozen(obj));
    if (obj.isString() and idx >= 0 and idx < encoding.count) {
        const new_idx = encoding.Enc.of(@fromBackingInt(@intCast(idx))) orelse .ascii_8bit;
        if (obj.encodingIndex() != new_idx) {
            obj.setEncodingIndex(new_idx);
            obj.setCoderange(.unknown);
        }
    }
    return c_obj;
}

pub export fn rb_enc_associate(c_obj: usize, enc: ?*const anyopaque) callconv(.c) usize {
    return rb_enc_associate_index(c_obj, rb_enc_to_index(enc));
}

pub export fn rb_enc_copy(c_dst: usize, c_src: usize) callconv(.c) void {
    const src_enc = rb_enc_get(c_src);
    _ = rb_enc_associate(c_dst, src_enc);
}

pub export fn rb_enc_check(c_str1: usize, c_str2: usize) callconv(.c) *const anyopaque {
    const rt = getActiveRuntime();
    syncStringRead(rt, c_str1);
    syncStringRead(rt, c_str2);
    const enc = encoding.check(rt, toVal(rt, c_str1), toVal(rt, c_str2)) catch |err| raiseErr(rt, err);
    return encPtrOf(enc.index());
}

pub export fn rb_enc_compatible(c_str1: usize, c_str2: usize) callconv(.c) ?*const anyopaque {
    const rt = getActiveRuntime();
    syncStringRead(rt, c_str1);
    syncStringRead(rt, c_str2);
    const enc = encoding.compatible(toVal(rt, c_str1), toVal(rt, c_str2)) orelse return null;
    return encPtrOf(enc.index());
}

pub export fn rb_ascii8bit_encoding() callconv(.c) *const anyopaque {
    return encPtrOf(.ascii_8bit);
}

pub export fn rb_ascii8bit_encindex() callconv(.c) c_int {
    return @backingInt(encoding.Index.ascii_8bit);
}

pub export fn rb_utf8_encoding() callconv(.c) *const anyopaque {
    return encPtrOf(.utf_8);
}

pub export fn rb_utf8_encindex() callconv(.c) c_int {
    return @backingInt(encoding.Index.utf_8);
}

pub export fn rb_usascii_encoding() callconv(.c) *const anyopaque {
    return encPtrOf(.utf_8);
}

pub export fn rb_usascii_encindex() callconv(.c) c_int {
    return @backingInt(encoding.Index.utf_8);
}

pub export fn rb_locale_encoding() callconv(.c) *const anyopaque {
    return encPtrOf(.utf_8);
}

pub export fn rb_locale_encindex() callconv(.c) c_int {
    return @backingInt(encoding.Index.utf_8);
}

pub export fn rb_filesystem_encoding() callconv(.c) *const anyopaque {
    return encPtrOf(.utf_8);
}

pub export fn rb_filesystem_encindex() callconv(.c) c_int {
    return @backingInt(encoding.Index.utf_8);
}

pub export fn rb_default_external_encoding() callconv(.c) *const anyopaque {
    const rt = getActiveRuntime();
    if (REncoding.indexOf(rt.shared.defaultExternal())) |idx| return encPtrOf(idx);
    return encPtrOf(.utf_8);
}

pub export fn rb_default_internal_encoding() callconv(.c) ?*const anyopaque {
    const rt = getActiveRuntime();
    if (REncoding.indexOf(rt.shared.defaultInternal())) |idx| return encPtrOf(idx);
    return null;
}

pub export fn rb_enc_name(enc: ?*const anyopaque) callconv(.c) [*:0]const u8 {
    return @ptrCast(encoding.name(encIdxOf(enc)).ptr);
}

pub export fn rb_enc_mbminlen(enc: ?*const anyopaque) callconv(.c) c_int {
    const oenc = oencOf(enc);
    return oenc.min_enc_len;
}

pub export fn rb_enc_mbmaxlen(enc: ?*const anyopaque) callconv(.c) c_int {
    const oenc = oencOf(enc);
    return oenc.max_enc_len;
}

pub export fn rb_enc_dummy_p(enc: ?*const anyopaque) callconv(.c) c_int {
    return if (encoding.get(encIdxOf(enc)).kind == .dummy) 1 else 0;
}

pub export fn rb_enc_asciicompat(enc: ?*const anyopaque) callconv(.c) c_int {
    return if (encoding.get(encIdxOf(enc)).asciiCompatible()) 1 else 0;
}

pub export fn rb_enc_mbclen(p: [*]const u8, e: [*]const u8, enc: ?*const anyopaque) callconv(.c) c_int {
    if (@intFromPtr(p) >= @intFromPtr(e)) return 1;
    const oenc = oencOf(enc);
    const n = oenc.precise_mbc_enc_len.?(p, e, oenc);
    if (n > 0 and @intFromPtr(p) + @as(usize, @intCast(n)) <= @intFromPtr(e)) return n;
    const min = oenc.min_enc_len;
    const rem: c_int = @intCast(@intFromPtr(e) - @intFromPtr(p));
    return if (rem >= min) min else rem;
}

pub export fn rb_enc_precise_mbclen(p: [*]const u8, e: [*]const u8, enc: ?*const anyopaque) callconv(.c) c_int {
    if (@intFromPtr(p) >= @intFromPtr(e)) return -2; // ONIGENC_MBCLEN_NEEDMORE(1)
    const oenc = oencOf(enc);
    return oenc.precise_mbc_enc_len.?(p, e, oenc);
}

pub export fn rb_enc_code_to_mbclen(code: c_int, enc: ?*const anyopaque) callconv(.c) c_int {
    const oenc = oencOf(enc);
    const len = oenc.code_to_mbclen.?(@bitCast(code), oenc);
    return if (len <= 0) 0 else len;
}

pub export fn rb_enc_codelen(code: c_int, enc: ?*const anyopaque) callconv(.c) c_int {
    const rt = getActiveRuntime();
    const n = rb_enc_code_to_mbclen(code, enc);
    if (n == 0) {
        raiseErr(rt, rt.raisef(rt.eRangeError, "invalid codepoint 0x{x} in {s}", .{ @as(u32, @bitCast(code)), encoding.name(encIdxOf(enc)) }));
    }
    return n;
}

pub export fn rb_enc_mbcput(c: c_uint, buf: *anyopaque, enc: ?*const anyopaque) callconv(.c) c_int {
    const oenc = oencOf(enc);
    return oenc.code_to_mbc.?(c, @ptrCast(buf), oenc);
}

pub export fn rb_enc_codepoint_len(p: [*]const u8, e: [*]const u8, len_p: ?*c_int, enc: ?*const anyopaque) callconv(.c) c_uint {
    const rt = getActiveRuntime();
    const idx = encIdxOf(enc);
    const oenc = oencOf(enc);
    if (@intFromPtr(p) >= @intFromPtr(e)) raiseErr(rt, rt.raiseWith(rt.eArgumentError, "empty string"));
    const slice = p[0 .. @intFromPtr(e) - @intFromPtr(p)];
    switch (onig.preciseLen(oenc, slice)) {
        .char => |n| {
            if (len_p) |lp| lp.* = @intCast(n);
            return oenc.mbc_to_code.?(p, e, oenc);
        },
        else => raiseErr(rt, rt.raisef(rt.eArgumentError, "invalid byte sequence in {s}", .{encoding.name(idx)})),
    }
}

pub export fn rb_enc_left_char_head(s: [*]const u8, p: [*]const u8, e: [*]const u8, enc: ?*const anyopaque) callconv(.c) [*]u8 {
    if (@intFromPtr(p) <= @intFromPtr(s)) return @constCast(s);
    const oenc = oencOf(enc);
    return @constCast(oenc.left_adjust_char_head.?(s, p, e, oenc));
}

pub export fn rb_enc_prev_char(s: [*]const u8, p: [*]const u8, e: [*]const u8, enc: ?*const anyopaque) callconv(.c) ?[*]u8 {
    if (@intFromPtr(p) <= @intFromPtr(s)) return null;
    const oenc = oencOf(enc);
    return @constCast(oenc.left_adjust_char_head.?(s, p - 1, e, oenc));
}

pub export fn rb_enc_right_char_head(s: [*]const u8, p: [*]const u8, e: [*]const u8, enc: ?*const anyopaque) callconv(.c) [*]u8 {
    const head = rb_enc_left_char_head(s, p, e, enc);
    if (head == p) return head;
    const len: usize = @intCast(rb_enc_mbclen(head, e, enc));
    return head + len;
}

pub export fn rb_enc_uint_chr(code: c_uint, enc: ?*const anyopaque) callconv(.c) usize {
    const rt = getActiveRuntime();
    const idx = strEncOf(enc);
    const n = rb_enc_codelen(@bitCast(code), enc);
    var buf: [16]u8 = undefined;
    _ = rb_enc_mbcput(code, &buf, enc);
    return toC(rt, unwrap(rt, rt.newStringIn(buf[0..@intCast(n)], idx)));
}

pub export fn rb_enc_str_new(ptr: ?[*]const u8, len: c_long, enc: ?*const anyopaque) callconv(.c) usize {
    const rt = getActiveRuntime();
    if (len < 0) raiseErr(rt, rt.raiseWith(rt.eArgumentError, "negative string size (or size too big)"));
    const ulen: usize = @intCast(len);
    const idx = strEncOf(enc);
    const str = if (ptr) |p|
        unwrap(rt, rt.newStringIn(p[0..ulen], idx))
    else blk: {
        const s = unwrap(rt, RString.initSizedBuffer(rt, ulen, rt.cString));
        s.setEncodingIndex(idx);
        @memset(s.cast(RString).mutablePtr()[0..ulen], 0);
        s.cast(RString).len = ulen;
        break :blk s;
    };
    return toC(rt, str);
}

pub export fn rb_enc_str_new_cstr(ptr: [*:0]const u8, enc: ?*const anyopaque) callconv(.c) usize {
    const slice = std.mem.span(ptr);
    return rb_enc_str_new(slice.ptr, @intCast(slice.len), enc);
}

pub export fn rb_enc_interned_str(ptr: ?[*]const u8, len: c_long, enc: ?*const anyopaque) callconv(.c) usize {
    const rt = getActiveRuntime();
    if (len < 0) raiseErr(rt, rt.raiseWith(rt.eArgumentError, "negative string size (or size too big)"));
    const ulen: usize = @intCast(len);
    const idx = strEncOf(enc);
    const bytes = if (ptr) |p| p[0..ulen] else "";
    return toC(rt, unwrap(rt, rt.newFrozenStringIn(bytes, idx)));
}

pub export fn rb_enc_interned_str_cstr(ptr: [*:0]const u8, enc: ?*const anyopaque) callconv(.c) usize {
    const slice = std.mem.span(ptr);
    return rb_enc_interned_str(slice.ptr, @intCast(slice.len), enc);
}

pub export fn rb_interned_str(ptr: ?[*]const u8, len: c_long) callconv(.c) usize {
    return rb_enc_interned_str(ptr, len, rb_usascii_encoding());
}

pub export fn rb_interned_str_cstr(ptr: [*:0]const u8) callconv(.c) usize {
    return rb_enc_interned_str_cstr(ptr, rb_usascii_encoding());
}

pub export fn rb_external_str_new_with_enc(ptr: ?[*]const u8, len: c_long, eenc: ?*const anyopaque) callconv(.c) usize {
    return rb_enc_str_new(ptr, len, eenc);
}

pub export fn rb_enc_str_buf_cat(c_str: usize, ptr: [*]const u8, len: c_long, _: ?*const anyopaque) callconv(.c) usize {
    return rb_str_cat(c_str, ptr, len);
}

pub export fn rb_str_conv_enc(c_str: usize, from: ?*const anyopaque, to: ?*const anyopaque) callconv(.c) usize {
    if (to == null or from == to) return c_str;
    const rt = getActiveRuntime();
    const str = toVal(rt, c_str);
    const to_idx = encIdxOf(to);
    if (str.encodingIndex().index() == to_idx) return c_str;
    const enc_obj = REncoding.of(rt, to_idx);
    const converted = rt.callRuby(str, "encode", &.{enc_obj}) catch {
        rt.ec().errinfo = Value.qnil;
        return c_str;
    };
    return toC(rt, converted);
}

pub export fn rb_str_conv_enc_opts(c_str: usize, from: ?*const anyopaque, to: ?*const anyopaque, _: c_int, _: usize) callconv(.c) usize {
    return rb_str_conv_enc(c_str, from, to);
}

pub export fn rb_enc_is_ascii_word(s: [*]const u8, end: [*]const u8, enc: ?*const anyopaque) callconv(.c) c_int {
    if (@intFromPtr(s) >= @intFromPtr(end)) return 0;
    const oenc = oencOf(enc);
    const c = oenc.mbc_to_code.?(s, end, oenc);
    return if (c < 0x80 and (std.ascii.isAlphanumeric(@intCast(c)) or c == '_')) 1 else 0;
}

// ============================================================================
// IO C API (ruby/io.h)
// ============================================================================

pub const CRbIoEnc = extern struct {
    enc: ?*const anyopaque,
    enc2: ?*const anyopaque,
    ecflags: c_int,
    ecopts: usize,
};

const FMODE_READABLE: c_int = 0x00000001;
const FMODE_WRITABLE: c_int = 0x00000002;
const FMODE_READWRITE: c_int = 0x00000003;
const FMODE_BINMODE: c_int = 0x00000004;
const FMODE_APPEND: c_int = 0x00000040;
const FMODE_CREATE: c_int = 0x00000080;
const FMODE_TRUNC: c_int = 0x00000800;
const FMODE_TEXTMODE: c_int = 0x00001000;
const FMODE_SETENC_BY_BOM: c_int = 0x00100000;

pub export fn rb_io_modestr_fmode(modestr: [*:0]const u8) callconv(.c) c_int {
    const rt = getActiveRuntime();
    var fmode: c_int = 0;
    const s = std.mem.span(modestr);
    if (s.len == 0) raiseErr(rt, rt.raisef(rt.eArgumentError, "invalid access mode {s}", .{s}));
    var i: usize = 1;
    switch (s[0]) {
        'r' => fmode |= FMODE_READABLE,
        'w' => fmode |= FMODE_WRITABLE | FMODE_TRUNC | FMODE_CREATE,
        'a' => fmode |= FMODE_WRITABLE | FMODE_APPEND | FMODE_CREATE,
        else => raiseErr(rt, rt.raisef(rt.eArgumentError, "invalid access mode {s}", .{s})),
    }
    while (i < s.len and s[i] != ':') : (i += 1) {
        switch (s[i]) {
            'b' => fmode |= FMODE_BINMODE,
            't' => fmode |= FMODE_TEXTMODE,
            '+' => fmode |= FMODE_READWRITE,
            else => raiseErr(rt, rt.raisef(rt.eArgumentError, "invalid access mode {s}", .{s})),
        }
    }
    if ((fmode & FMODE_BINMODE) != 0 and (fmode & FMODE_TEXTMODE) != 0) {
        raiseErr(rt, rt.raisef(rt.eArgumentError, "invalid access mode {s}", .{s}));
    }
    return fmode;
}

pub export fn rb_io_fmode_oflags(fmode: c_int) callconv(.c) c_int {
    var oflags: c_int = 0;
    switch (fmode & FMODE_READWRITE) {
        FMODE_READABLE => oflags |= 0, // O_RDONLY
        FMODE_WRITABLE => oflags |= 1, // O_WRONLY
        FMODE_READWRITE => oflags |= 2, // O_RDWR
        else => {},
    }
    if ((fmode & FMODE_APPEND) != 0) oflags |= @intCast(@as(u32, @bitCast(std.c.O{ .APPEND = true })));
    if ((fmode & FMODE_TRUNC) != 0) oflags |= @intCast(@as(u32, @bitCast(std.c.O{ .TRUNC = true })));
    if ((fmode & FMODE_CREATE) != 0) oflags |= @intCast(@as(u32, @bitCast(std.c.O{ .CREAT = true })));
    return oflags;
}

pub export fn rb_io_modestr_oflags(modestr: [*:0]const u8) callconv(.c) c_int {
    return rb_io_fmode_oflags(rb_io_modestr_fmode(modestr));
}

pub export fn rb_io_oflags_fmode(oflags: c_int) callconv(.c) c_int {
    var fmode: c_int = 0;
    switch (oflags & 3) {
        0 => fmode |= FMODE_READABLE,
        1 => fmode |= FMODE_WRITABLE,
        2 => fmode |= FMODE_READWRITE,
        else => {},
    }
    const o_append: c_int = @intCast(@as(u32, @bitCast(std.c.O{ .APPEND = true })));
    const o_trunc: c_int = @intCast(@as(u32, @bitCast(std.c.O{ .TRUNC = true })));
    const o_creat: c_int = @intCast(@as(u32, @bitCast(std.c.O{ .CREAT = true })));
    if ((oflags & o_append) != 0) fmode |= FMODE_APPEND;
    if ((oflags & o_trunc) != 0) fmode |= FMODE_TRUNC;
    if ((oflags & o_creat) != 0) fmode |= FMODE_CREATE;
    return fmode;
}

fn parseModeEncoding(rt: *Runtime, enc_part: []const u8, fmode_p: *c_int, conv: *CRbIoEnc) void {
    var ext_str = enc_part;
    var int_str: ?[]const u8 = null;
    if (std.mem.indexOfScalar(u8, enc_part, ':')) |colon_pos| {
        ext_str = enc_part[0..colon_pos];
        int_str = enc_part[colon_pos + 1 ..];
    }
    if (std.ascii.startsWithIgnoreCase(ext_str, "BOM|")) {
        fmode_p.* |= FMODE_SETENC_BY_BOM;
        ext_str = ext_str[4..];
    }
    if (ext_str.len > 0) {
        const idx = encoding.fromName(ext_str) orelse
            raiseErr(rt, rt.raisef(rt.eArgumentError, "unknown encoding name - {s}", .{ext_str}));
        conv.enc = encPtrOf(idx);
    }
    if (int_str) |is| {
        if (is.len > 0 and !std.mem.eql(u8, is, "-")) {
            const idx = encoding.fromName(is) orelse
                raiseErr(rt, rt.raisef(rt.eArgumentError, "unknown encoding name - {s}", .{is}));
            conv.enc2 = encPtrOf(idx);
        }
    }
}

pub export fn rb_io_extract_modeenc(
    vmode_p: *usize,
    _: ?*usize,
    c_opthash: usize,
    oflags_p: *c_int,
    fmode_p: *c_int,
    convconfig_p: *CRbIoEnc,
) callconv(.c) void {
    const rt = getActiveRuntime();
    convconfig_p.* = .{
        .enc = null,
        .enc2 = null,
        .ecflags = 0,
        .ecopts = Value.qnil.raw(),
    };

    var vmode = toVal(rt, vmode_p.*);
    const opthash = toVal(rt, c_opthash);
    var has_enc_in_mode = false;

    if (opthash.isHash()) {
        syncAllDirtyStrings(rt);
        const h = opthash.cast(RHash);
        const sym_mode = rt.id2sym(rt.intern("mode") catch |err| raiseErr(rt, err));
        if (h.get(rt, sym_mode) catch |err| raiseErr(rt, err)) |opt_mode| {
            if (!vmode.isNil()) {
                raiseErr(rt, rt.raiseWith(rt.eArgumentError, "mode specified twice"));
            }
            vmode = opt_mode;
            vmode_p.* = toC(rt, opt_mode);
        }
    }

    var fmode: c_int = FMODE_READABLE;
    var oflags: c_int = 0;

    if (vmode.isNil()) {
        fmode = FMODE_READABLE;
        oflags = 0;
    } else if (vmode.isFixnum()) {
        oflags = @intCast(vmode.toInt());
        fmode = rb_io_oflags_fmode(oflags);
    } else {
        var mode_val = vmode;
        if (!mode_val.isString()) {
            const id_to_int = rt.intern("to_int") catch |err| raiseErr(rt, err);
            const id_to_str = rt.intern("to_str") catch |err| raiseErr(rt, err);
            if (rt.findMethod(mode_val, id_to_int) != null) {
                const iv = unwrap(rt, rt.dispatch(id_to_int, mode_val, &.{}));
                oflags = @intCast(iv.toInt());
                fmode = rb_io_oflags_fmode(oflags);
                mode_val = Value.qnil;
            } else if (rt.findMethod(mode_val, id_to_str) != null) {
                mode_val = unwrap(rt, rt.dispatch(id_to_str, mode_val, &.{}));
                if (!mode_val.isString()) raiseErr(rt, rt.raiseWith(rt.eTypeError, "no implicit conversion into String"));
            } else {
                raiseErr(rt, rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(mode_val)}));
            }
        }
        if (mode_val.isString()) {
            syncAllDirtyStrings(rt);
            const s = mode_val.cast(RString).slice();
            var cbuf: [128]u8 = undefined;
            if (s.len >= cbuf.len) raiseErr(rt, rt.raisef(rt.eArgumentError, "invalid access mode {s}", .{s}));
            @memcpy(cbuf[0..s.len], s);
            cbuf[s.len] = 0;
            fmode = rb_io_modestr_fmode(@ptrCast(&cbuf));
            oflags = rb_io_fmode_oflags(fmode);
            if ((fmode & FMODE_BINMODE) != 0) {
                convconfig_p.enc = encPtrOf(.ascii_8bit);
            }
            if (std.mem.indexOfScalar(u8, s, ':')) |colon_pos| {
                has_enc_in_mode = true;
                parseModeEncoding(rt, s[colon_pos + 1 ..], &fmode, convconfig_p);
            }
        }
    }

    if (opthash.isHash()) {
        syncAllDirtyStrings(rt);
        const h = opthash.cast(RHash);
        const sym_binmode = rt.id2sym(rt.intern("binmode") catch |err| raiseErr(rt, err));
        const sym_textmode = rt.id2sym(rt.intern("textmode") catch |err| raiseErr(rt, err));
        const sym_encoding = rt.id2sym(rt.intern("encoding") catch |err| raiseErr(rt, err));
        const sym_ext = rt.id2sym(rt.intern("external_encoding") catch |err| raiseErr(rt, err));
        const sym_int = rt.id2sym(rt.intern("internal_encoding") catch |err| raiseErr(rt, err));

        if (h.get(rt, sym_binmode) catch |err| raiseErr(rt, err)) |bm| {
            if (!bm.isNil() and bm != Value.qtrue and bm != Value.qfalse) {
                raiseErr(rt, rt.raisef(rt.eArgumentError, "unexpected value for binmode: {s}", .{rt.nameOfClassOf(bm)}));
            }
            if (bm.isTruthy()) {
                if ((fmode & FMODE_TEXTMODE) != 0) raiseErr(rt, rt.raiseWith(rt.eArgumentError, "both textmode and binmode specified"));
                fmode |= FMODE_BINMODE;
                if (convconfig_p.enc == null) convconfig_p.enc = encPtrOf(.ascii_8bit);
            }
        }
        if (h.get(rt, sym_textmode) catch |err| raiseErr(rt, err)) |tm| {
            if (!tm.isNil() and tm != Value.qtrue and tm != Value.qfalse) {
                raiseErr(rt, rt.raisef(rt.eArgumentError, "unexpected value for textmode: {s}", .{rt.nameOfClassOf(tm)}));
            }
            if (tm.isTruthy()) {
                if ((fmode & FMODE_BINMODE) != 0) raiseErr(rt, rt.raiseWith(rt.eArgumentError, "both textmode and binmode specified"));
                fmode |= FMODE_TEXTMODE;
            }
        }
        if (h.get(rt, sym_encoding) catch |err| raiseErr(rt, err)) |enc_v| {
            if (has_enc_in_mode) raiseErr(rt, rt.raiseWith(rt.eArgumentError, "encoding specified twice"));
            if (!enc_v.isNil()) {
                if (REncoding.indexOf(enc_v)) |idx| {
                    convconfig_p.enc = encPtrOf(idx);
                } else {
                    const str_c = rb_String(toC(rt, enc_v));
                    const s = toVal(rt, str_c).cast(RString).slice();
                    parseModeEncoding(rt, s, &fmode, convconfig_p);
                }
            }
        }
        if (h.get(rt, sym_ext) catch |err| raiseErr(rt, err)) |ext_v| {
            if (has_enc_in_mode) raiseErr(rt, rt.raiseWith(rt.eArgumentError, "encoding specified twice"));
            if (!ext_v.isNil()) {
                if (REncoding.indexOf(ext_v)) |idx| {
                    convconfig_p.enc = encPtrOf(idx);
                } else {
                    const str_c = rb_String(toC(rt, ext_v));
                    const s = toVal(rt, str_c).cast(RString).slice();
                    parseModeEncoding(rt, s, &fmode, convconfig_p);
                }
            }
        }
        if (h.get(rt, sym_int) catch |err| raiseErr(rt, err)) |int_v| {
            if (!int_v.isNil()) {
                if (REncoding.indexOf(int_v)) |idx| {
                    convconfig_p.enc2 = encPtrOf(idx);
                } else {
                    const str_c = rb_String(toC(rt, int_v));
                    const s = toVal(rt, str_c).cast(RString).slice();
                    if (!std.mem.eql(u8, s, "-")) {
                        const idx = encoding.fromName(s) orelse raiseErr(rt, rt.raisef(rt.eArgumentError, "unknown encoding name - {s}", .{s}));
                        convconfig_p.enc2 = encPtrOf(idx);
                    }
                }
            }
        }
    }

    oflags_p.* = oflags;
    fmode_p.* = fmode;
}

pub export fn rb_io_memsize(_: ?*const anyopaque) callconv(.c) usize {
    return 0;
}

pub export fn rb_io_write(c_io: usize, c_str: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_io), "write", &.{toVal(rt, c_str)})));
}

pub export fn rb_io_addstr(c_io: usize, c_str: usize) callconv(.c) usize {
    _ = rb_io_write(c_io, c_str);
    return c_io;
}

pub export fn rb_io_print(argc: c_int, argv: ?[*]const usize, c_out: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const out = toVal(rt, c_out);
    const scope = rt.newScope();
    defer scope.release();
    const held_out = scope.holdRef(out);

    const uargc: usize = @intCast(@max(argc, 0));
    for (0..uargc) |i| {
        _ = unwrap(rt, rt.dispatch(.write, held_out.get(), &.{toVal(rt, argv.?[i])}));
    }
    return Value.qnil.raw();
}

pub export fn rb_io_printf(argc: c_int, argv: ?[*]const usize, c_out: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    if (argc <= 0) return Value.qnil.raw();
    const out = toVal(rt, c_out);
    const scope = rt.newScope();
    defer scope.release();
    const held_out = scope.holdRef(out);

    const sprintf = unwrapIntern(rt, "sprintf");
    const formatted = unwrap(rt, dispatchCArgs(rt, sprintf, rt.mKernel, cArgs(argc, argv), .qnil));
    _ = unwrap(rt, rt.dispatch(.write, held_out.get(), &.{formatted}));
    return Value.qnil.raw();
}

fn ioPutsAry(rt: *Runtime, out: Value, ary: Value, seen: *std.ArrayList(Value)) Error!void {
    for (seen.items) |s| {
        if (s.raw() == ary.raw()) {
            const rec = try rt.newString("[...]\n");
            _ = try rt.dispatch(.write, out, &.{rec});
            return;
        }
    }
    try seen.append(rt.mem, ary);
    defer _ = seen.pop();

    const scope = rt.newScope();
    defer scope.release();
    const held_out = scope.holdRef(out);
    const held_ary = scope.hold(RArray, ary);
    var i: usize = 0;
    while (i < held_ary.ptr().len()) : (i += 1) {
        const elem = held_ary.ptr().get(@intCast(i)) catch break;
        try ioPutsOne(rt, held_out.get(), elem, seen);
    }
}

fn ioPutsOne(rt: *Runtime, out: Value, item: Value, seen: *std.ArrayList(Value)) Error!void {
    const scope = rt.newScope();
    defer scope.release();
    const held_out = scope.holdRef(out);
    const held_item = scope.holdRef(item);

    if (!held_item.get().isString()) {
        if (held_item.get().isArray()) {
            return ioPutsAry(rt, held_out.get(), held_item.get(), seen);
        }
        const id_to_ary = try rt.intern("to_ary");
        if (rt.findMethod(held_item.get(), id_to_ary) != null) {
            const converted = try rt.dispatch(id_to_ary, held_item.get(), &.{});
            if (converted.isArray()) {
                return ioPutsAry(rt, held_out.get(), converted, seen);
            }
        }
    }

    const line = scope.holdRef(if (held_item.get().isString())
        held_item.get()
    else blk: {
        const s = try rt.callRuby(held_item.get(), "to_s", &.{});
        break :blk if (s.isString()) s else try rt.newString("#<Object>");
    });
    _ = try rt.dispatch(.write, held_out.get(), &.{line.get()});
    const bytes = line.get().cast(RString).slice();
    if (bytes.len == 0 or bytes[bytes.len - 1] != '\n') {
        const nl = try rt.newString("\n");
        _ = try rt.dispatch(.write, held_out.get(), &.{nl});
    }
}

pub export fn rb_io_puts(argc: c_int, argv: ?[*]const usize, c_out: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const out = toVal(rt, c_out);
    const scope = rt.newScope();
    defer scope.release();
    const held_out = scope.holdRef(out);

    if (argc <= 0) {
        const nl = unwrap(rt, rt.newString("\n"));
        _ = unwrap(rt, rt.dispatch(.write, held_out.get(), &.{nl}));
        return Value.qnil.raw();
    }
    var seen: std.ArrayList(Value) = .empty;
    defer seen.deinit(rt.mem);
    const uargc: usize = @intCast(argc);
    for (0..uargc) |i| {
        unwrapVoid(rt, ioPutsOne(rt, held_out.get(), toVal(rt, argv.?[i]), &seen));
    }
    return Value.qnil.raw();
}

fn requireOpenIO(rt: *Runtime, c_io: usize) *RIO {
    const v = toVal(rt, c_io);
    if (!v.isIO()) raiseErr(rt, rt.raisef(rt.eTypeError, "wrong argument type {s} (expected IO)", .{rt.nameOfClassOf(v)}));
    const rio = v.cast(RIO);
    if (rio.fd < 0) raiseErr(rt, rt.raiseWith(rt.eIOError, "closed stream"));
    return rio;
}

pub export fn zruby_io_get_open_file(c_io: usize) callconv(.c) *RIO.CRbIoT {
    const rt = getActiveRuntime();
    const rio = requireOpenIO(rt, c_io);
    const fptr = rio.c_fptr orelse blk: {
        const p = std.heap.c_allocator.create(RIO.CRbIoT) catch raiseErr(rt, error.OutOfMemory);
        const v = toVal(rt, c_io);
        const r2 = v.cast(RIO);
        r2.ensureFinalizer(rt, v);
        r2.c_fptr = p;
        break :blk p;
    };
    const r = toVal(rt, c_io).cast(RIO);
    var mode: c_int = 0;
    if (r.readable) mode |= 0x1;
    if (r.writable) mode |= 0x2;
    if (r.append) mode |= 0x40;
    fptr.* = .{ .self = c_io, .fd = r.fd, .mode = mode };
    return fptr;
}

pub export fn rb_io_descriptor(c_io: usize) callconv(.c) c_int {
    const rt = getActiveRuntime();
    return requireOpenIO(rt, c_io).fd;
}

/// `io.path`
pub export fn rb_io_path(c_io: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_io), "path", &.{})));
}

/// `io.closed?`
pub export fn rb_io_closed_p(c_io: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_io), "closed?", &.{})));
}

/// `klass.for_fd(fd, mode)`, made sync for `FMODE_SYNC`. ZRuby's IO keeps no path
/// for a descriptor, and the timeout and encoding are ignored.
pub export fn rb_io_open_descriptor(c_klass: usize, fd: c_int, fmode: c_int, _: usize, _: usize, _: ?*anyopaque) callconv(.c) usize {
    const rt = getActiveRuntime();
    const scope = rt.newScope();
    defer scope.release();
    const append = fmode & 0x40 != 0;
    const mode: []const u8 = switch (fmode & 3) {
        1 => "r",
        2 => if (append) "a" else "w",
        else => if (append) "a+" else "r+",
    };
    const mode_str = scope.holdRef(unwrap(rt, rt.newString(mode)));
    const io = scope.holdRef(unwrap(rt, rt.callRuby(toVal(rt, c_klass), "for_fd", &.{ Value.fromInt(fd), mode_str.get() })));
    if (fmode & 8 != 0) _ = unwrap(rt, rt.callRuby(io.get(), "sync=", &.{Value.qtrue}));
    return toC(rt, io.get());
}

/// `io.close`
pub export fn rb_io_close(c_io: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_io), "close", &.{})));
}

/// `io.gets`
pub export fn rb_io_gets(c_io: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_io), "gets", &.{})));
}

/// ZRuby has no duplex IO, so an IO writes to itself.
pub export fn rb_io_get_write_io(c_io: usize) callconv(.c) usize {
    return c_io;
}

/// `io.getbyte`
pub export fn rb_io_getbyte(c_io: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_io), "getbyte", &.{})));
}

/// Whether bytes already read sit unconsumed in `fptr`'s IO: ZRuby buffers only `ungetc`.
pub export fn rb_io_read_pending(fptr: *RIO.CRbIoT) callconv(.c) c_int {
    const rt = getActiveRuntime();
    const rio = requireOpenIO(rt, fptr.self);
    return if (rio.pushback.isString() and rio.pushback.cast(RString).len > 0) 1 else 0;
}

pub export fn rb_io_check_readable(fptr: *RIO.CRbIoT) callconv(.c) void {
    const rt = getActiveRuntime();
    const rio = requireOpenIO(rt, fptr.self);
    if (!rio.readable) raiseErr(rt, rt.raiseWith(rt.eIOError, "not opened for reading"));
}

pub export fn rb_io_check_writable(fptr: *RIO.CRbIoT) callconv(.c) void {
    const rt = getActiveRuntime();
    const rio = requireOpenIO(rt, fptr.self);
    if (!rio.writable) raiseErr(rt, rt.raiseWith(rt.eIOError, "not opened for writing"));
}

pub export fn rb_io_set_nonblock(fptr: *RIO.CRbIoT) callconv(.c) void {
    const rt = getActiveRuntime();
    const rio = requireOpenIO(rt, fptr.self);
    io_mod.setNonblock(rio.fd) catch raiseErr(rt, rt.raiseWith(rt.eIOError, "fcntl(2) failed"));
}

var vm_thread_id: ?std.Thread.Id = null;

pub export fn rb_thread_call_without_gvl(
    func: *const fn (?*anyopaque) callconv(.c) ?*anyopaque,
    data1: ?*anyopaque,
    ubf: ?*const anyopaque,
    data2: ?*anyopaque,
) callconv(.c) ?*anyopaque {
    _ = ubf;
    _ = data2;
    const rt = getActiveRuntime();
    unwrapVoid(rt, rt.checkThreadInterrupt(false));

    const NoGvlJob = struct {
        job: blocking_mod.Job,
        func: *const fn (?*anyopaque) callconv(.c) ?*anyopaque,
        data1: ?*anyopaque,
        result: ?*anyopaque = null,

        fn run(j: *blocking_mod.Job) void {
            const self: *@This() = @fieldParentPtr("job", j);
            self.result = self.func(self.data1);
        }
    };

    const prev_tid = vm_thread_id;
    vm_thread_id = std.Thread.getCurrentId();
    defer vm_thread_id = prev_tid;

    var job: NoGvlJob = .{
        .job = .{ .run = NoGvlJob.run },
        .func = func,
        .data1 = data1,
    };
    rt.scheduler.runBlocking(&job.job);
    unwrapVoid(rt, rt.checkThreadInterrupt(false));
    return job.result;
}

pub export fn rb_thread_call_with_gvl(
    func: *const fn (?*anyopaque) callconv(.c) ?*anyopaque,
    data1: ?*anyopaque,
) callconv(.c) ?*anyopaque {
    // Only invoke directly when already on the VM thread; a worker thread inside
    // `rb_thread_call_without_gvl` cannot safely re-enter the VM/GC.
    if (vm_thread_id) |tid| {
        if (std.Thread.getCurrentId() != tid) return null;
    }
    return func(data1);
}

/// Pins the current Ruby thread to its native thread. Ruby threads are green
/// threads that all run on the VM's native thread, so it is always pinned.
pub export fn rb_thread_lock_native_thread() callconv(.c) bool {
    return true;
}

pub export fn rb_assoc_new(c_car: usize, c_cdr: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const scope = rt.newScope();
    defer scope.release();
    const car = scope.holdRef(toVal(rt, c_car));
    const cdr = scope.holdRef(toVal(rt, c_cdr));
    const ary = unwrap(rt, RArray.init(rt, 2, rt.cArray));
    ary.cast(RArray).pushPresized(rt.heap, car.get());
    ary.cast(RArray).pushPresized(rt.heap, cdr.get());
    return toC(rt, ary);
}

pub export fn rb_obj_dup(c_obj: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_obj), "dup", &.{})));
}

pub export fn rb_obj_clone(c_obj: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_obj), "clone", &.{})));
}

pub export fn rb_obj_call_init(c_obj: usize, argc: c_int, argv: ?[*]const usize) callconv(.c) void {
    const rt = getActiveRuntime();
    _ = unwrap(rt, dispatchCArgs(rt, .initialize, toVal(rt, c_obj), cArgs(argc, argv), .qnil));
}

/// `CLASS_OF` / `RBASIC_CLASS`: what CRuby's `klass` field holds. That is the
/// singleton class when there is one, and every class or module has one, which
/// is where `rb_define_singleton_method` and `rb_undef_method(CLASS_OF(k), ...)`
/// expect to land.
pub export fn rb_class_of(c_obj: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const obj = toVal(rt, c_obj);
    if (obj.isClass() or obj.isModule()) return toC(rt, unwrap(rt, rt.singletonClassOf(obj)));
    return toC(rt, rt.classOf(obj));
}

pub export fn rb_singleton_class(c_obj: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, rt.singletonClassOf(toVal(rt, c_obj))));
}

pub export fn rb_class_superclass(c_klass: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const v = toVal(rt, c_klass);
    if (!v.isClass()) return Value.qnil.raw();
    return toC(rt, v.cast(RClass).super);
}

pub export fn rb_path_to_class(c_path: usize) callconv(.c) usize {
    var path = c_path;
    const ptr = rb_string_value_cstr(&path);
    return rb_path2class(@ptrCast(ptr));
}

pub export fn rb_path2class(path_ptr: [*:0]const u8) callconv(.c) usize {
    const rt = getActiveRuntime();
    const path = std.mem.span(path_ptr);
    const scope = rt.newScope();
    defer scope.release();
    const cur = scope.holdRef(rt.cObject);
    var it = std.mem.splitSequence(u8, path, "::");
    while (it.next()) |seg| {
        if (seg.len == 0) continue;
        const id = rt.intern(seg) catch |err| raiseErr(rt, err);
        cur.set(unwrapOpt(rt, rt.ownConst(cur.get(), id)) orelse
            raiseErr(rt, rt.raisef(rt.eArgumentError, "undefined class/module {s}", .{path})));
        if (!cur.get().isClass() and !cur.get().isModule()) {
            raiseErr(rt, rt.raisef(rt.eTypeError, "{s} does not refer to class/module", .{path}));
        }
    }
    return toC(rt, cur.get());
}

pub export fn rb_require(fname_ptr: [*:0]const u8) callconv(.c) usize {
    const rt = getActiveRuntime();
    const s = unwrap(rt, rt.newString(std.mem.span(fname_ptr)));
    return toC(rt, unwrap(rt, rt.callRuby(rt.top_self, "require", &.{s})));
}

pub export fn rb_aref(c_obj: usize, c_key: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_obj), "[]", &.{toVal(rt, c_key)})));
}

pub export fn rb_iv_get(c_obj: usize, name_ptr: [*:0]const u8) callconv(.c) usize {
    return rb_ivar_get(c_obj, rb_intern(name_ptr));
}

pub export fn rb_iv_set(c_obj: usize, name_ptr: [*:0]const u8, c_val: usize) callconv(.c) usize {
    return rb_ivar_set(c_obj, rb_intern(name_ptr), c_val);
}

pub export fn rb_attr(c_klass: usize, id_val: usize, read: c_int, write: c_int, _: c_int) callconv(.c) void {
    const rt = getActiveRuntime();
    const scope = rt.newScope();
    defer scope.release();
    const klass = scope.holdRef(toVal(rt, c_klass));
    const sym_id = cIdToSymId(rt, id_val);
    if (read != 0) _ = unwrap(rt, rt.callRuby(klass.get(), "attr_reader", &.{rt.id2sym(sym_id)}));
    if (write != 0) _ = unwrap(rt, rt.callRuby(klass.get(), "attr_writer", &.{rt.id2sym(sym_id)}));
}

pub export fn rb_f_notimplement(_: c_int, _: ?[*]const usize, _: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    raiseErr(rt, rt.raiseWith(rt.eNotImplementedError, "not implemented"));
}

pub export fn rb_during_gc() callconv(.c) c_int {
    return 0;
}

pub export fn rb_out_of_int(num: c_long) callconv(.c) noreturn {
    const rt = getActiveRuntime();
    raiseErr(rt, rt.raisef(rt.eRangeError, "integer {d} too big to convert to 'int'", .{num}));
}

pub export fn rb_long2int(val: c_long) callconv(.c) c_int {
    return std.math.cast(c_int, val) orelse rb_out_of_int(val);
}

pub export fn rb_syserr_new(n: c_int, mesg: ?[*:0]const u8) callconv(.c) usize {
    const rt = getActiveRuntime();
    const msg = if (mesg) |m| unwrap(rt, rt.newString(std.mem.span(m))) else Value.qnil;
    return toC(rt, unwrap(rt, rt.callRuby(rt.eSystemCallError, "new", &.{ msg, Value.fromInt(n) })));
}

pub export fn rb_syserr_new_str(n: c_int, c_mesg: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    syncStringRead(rt, c_mesg);
    return toC(rt, unwrap(rt, rt.callRuby(rt.eSystemCallError, "new", &.{ toVal(rt, c_mesg), Value.fromInt(n) })));
}

/// The path that `obj` names, as a frozen String. `File.path` calls `to_path` and
/// refuses a null byte.
pub export fn rb_get_path(c_obj: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    syncStringRead(rt, c_obj);
    return rb_str_new_frozen(toC(rt, unwrap(rt, rt.callRuby(toVal(rt, rb_cFile), "path", &.{toVal(rt, c_obj)}))));
}

pub export fn rb_str_new_frozen(c_str: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    syncStringRead(rt, c_str);
    const v = toVal(rt, c_str);
    if (v.isString() and v.isFrozen()) return c_str;
    const scope = rt.newScope();
    defer scope.release();
    // Keeps the class of a String subclass, as CRuby's str_new_frozen does.
    const dup = scope.holdRef(unwrap(rt, RString.initFrom(rt, v, rt.realClassOf(v))));
    unwrapVoid(rt, object.freeze(rt, dup.get()));
    return toC(rt, dup.get());
}

pub export fn rb_str_drop_bytes(c_str: usize, len: c_long) callconv(.c) usize {
    if (len <= 0) return c_str;
    const rt = getActiveRuntime();
    rt.shared.c_handles.flushStringPtr(c_str, null);
    const v = toVal(rt, c_str);
    if (!v.isString()) raiseErr(rt, rt.raiseWith(rt.eTypeError, "expected String"));
    if (v.isFrozen()) raiseErr(rt, rt.raiseFrozen(v));
    const rs = v.cast(RString);
    const cur = rs.slice();
    const drop: usize = @min(@as(usize, @intCast(len)), cur.len);
    const rem = cur.len - drop;
    if (rem > 0) std.mem.copyForwards(u8, @constCast(cur[0..rem]), cur[drop..]);
    rb_str_set_len(c_str, @intCast(rem));
    return c_str;
}

const BlockCallFunc = *const fn (usize, usize, c_int, ?[*]const usize, usize) callconv(.c) usize;

const CBlockTarget = struct {
    fn ensureClass(rt: *Runtime) Error!Value {
        if (rt.lookupConstant("ZRubyCBlockTarget")) |existing| return existing;
        const scope = rt.newScope();
        defer scope.release();
        const c = scope.holdRef(try rt.defineClass("ZRubyCBlockTarget", rt.cObject));
        try rt.defineFrozenMethod(c.get(), "call", callTrampoline);
        return c.get();
    }

    fn callTrampoline(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        const dirty_mark = markDirtyStrings(rt);
        defer flushDirtyStringsSince(rt, dirty_mark);
        const pair = recv.cast(RArray).slice();
        const fn_bytes = pair[0].cast(RString).slice();
        const func_addr = std.mem.readInt(usize, fn_bytes[0..@sizeOf(usize)], .little);
        const proc: BlockCallFunc = @ptrFromInt(func_addr);
        const data2 = toC(rt, pair[1]);

        const n = args.len;
        var c_args_buf: [16]usize = undefined;
        const c_args = if (n <= c_args_buf.len) c_args_buf[0..n] else try rt.mem.alloc(usize, n);
        defer if (n > c_args_buf.len) rt.mem.free(c_args);
        for (c_args, args) |*c_arg, arg| c_arg.* = try rt.shared.c_handles.toCValue(rt, arg);
        const yielded = if (n > 0) c_args[0] else Value.qnil.raw();
        var res: usize = Value.qnil.raw();
        if (zruby_call_block_func(@ptrCast(proc), yielded, data2, @intCast(n), if (n > 0) c_args.ptr else null, Value.qnil.raw(), &res) != 0)
            return error.RubyException;
        return toVal(rt, res);
    }
};

/// The tag every `rb_block_call` catches, so `rb_iter_break` throws to the innermost.
const iter_break_tag = "__zruby_iter_break__";

/// `rb_block_call`, inside a `catch` that `rb_iter_break` can throw to.
pub export fn rb_block_call(
    c_obj: usize,
    mid: usize,
    argc: c_int,
    argv: ?[*]const usize,
    proc: ?BlockCallFunc,
    data2: usize,
) callconv(.c) usize {
    const rt = getActiveRuntime();
    const scope = rt.newScope();
    defer scope.release();
    const call = scope.holdRef(unwrap(rt, RArray.init(rt, 5, rt.cArray)));
    const args = scope.holdRef(unwrap(rt, RArray.init(rt, if (argc > 0) @intCast(argc) else 0, rt.cArray)));
    for (0..if (argc > 0) @as(usize, @intCast(argc)) else 0) |i| args.get().cast(RArray).pushPresized(rt.heap, toVal(rt, argv.?[i]));
    for ([_]Value{
        toVal(rt, c_obj),
        Value.fromInt(@intCast(mid)),
        args.get(),
        // Without a function, the block is this C method's, which inside the
        // `catch` below would be `catch`'s own.
        if (proc) |p| Value.fromInt(@intCast(@intFromPtr(p))) else rt.vm.cextBlock(),
        toVal(rt, data2),
    }) |v| call.get().cast(RArray).pushPresized(rt.heap, v);
    const catch_cid = symIdToCId(rt, unwrapIntern(rt, "catch"));
    const tag_id = unwrapIntern(rt, iter_break_tag);
    return blockCallRaw(toC(rt, rt.mKernel), catch_cid, 1, &.{toC(rt, rt.id2sym(tag_id))}, &blockCallInCatch, toC(rt, call.get()));
}

/// The body of `rb_block_call`'s `catch`: `call` is `[recv, mid, args, proc, data2]`,
/// where `proc` is the C function's address, or the block to pass when there's none.
fn blockCallInCatch(_: usize, c_call: usize, _: c_int, _: ?[*]const usize, _: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const scope = rt.newScope();
    defer scope.release();
    const call = scope.holdRef(toVal(rt, c_call));
    const parts = call.get().cast(RArray).slice();
    const blk = scope.holdRef(if (parts[3].isFixnum())
        cBlockFor(rt, @ptrFromInt(@as(usize, @intCast(parts[3].toInt()))), toC(rt, parts[4]))
    else
        parts[3]);
    const p = call.get().cast(RArray).slice();
    return toC(rt, unwrap(rt, rt.dispatchArray(cIdToSymId(rt, @intCast(p[1].toInt())), p[0], p[2], blk.get())));
}

/// `rb_iter_break_value`: leave the innermost `rb_block_call` with `val`.
pub export fn rb_iter_break_value(c_val: usize) callconv(.c) noreturn {
    const rt = getActiveRuntime();
    const tag_id = unwrapIntern(rt, iter_break_tag);
    const tag = rt.id2sym(tag_id);
    for (rt.vm.ec.catch_tags.items) |entry| {
        if (entry.tag == tag) {
            const throw_id = unwrapIntern(rt, "throw");
            _ = unwrap(rt, rt.funcall(rt.mKernel, throw_id, &.{ rt.id2sym(tag_id), toVal(rt, c_val) }));
            unreachable;
        }
    }
    raiseErr(rt, rt.raiseWith(rt.eLocalJumpError, "break from proc-closure"));
}

pub export fn rb_iter_break() callconv(.c) noreturn {
    rb_iter_break_value(Value.qnil.raw());
}

pub export fn rb_catch_obj(c_tag: usize, func: ?BlockCallFunc, data: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    return blockCallRaw(toC(rt, rt.mKernel), symIdToCId(rt, unwrapIntern(rt, "catch")), 1, &.{c_tag}, func, data);
}

pub export fn rb_catch(tag: [*:0]const u8, func: ?BlockCallFunc, data: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    return rb_catch_obj(toC(rt, rt.id2sym(unwrapIntern(rt, std.mem.span(tag)))), func, data);
}

pub export fn rb_throw_obj(c_tag: usize, c_val: usize) callconv(.c) noreturn {
    const rt = getActiveRuntime();
    _ = unwrap(rt, rt.funcall(rt.mKernel, unwrapIntern(rt, "throw"), &.{ toVal(rt, c_tag), toVal(rt, c_val) }));
    unreachable;
}

pub export fn rb_throw(tag: [*:0]const u8, c_val: usize) callconv(.c) noreturn {
    const rt = getActiveRuntime();
    rb_throw_obj(toC(rt, rt.id2sym(unwrapIntern(rt, std.mem.span(tag)))), c_val);
}

pub export fn rb_hash_clear(c_hash: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_hash), "clear", &.{})));
}

pub export fn rb_reg_new_str(c_src: usize, opts: c_int) callconv(.c) usize {
    const rt = getActiveRuntime();
    const regexp = unwrap(rt, rt.callRuby(rt.cObject, "const_get", &.{rt.id2sym(unwrapIntern(rt, "Regexp"))}));
    return toC(rt, unwrap(rt, rt.callRuby(regexp, "new", &.{ toVal(rt, c_src), Value.fromInt(opts) })));
}

pub export fn rb_reg_new(src: [*]const u8, len: c_long, opts: c_int) callconv(.c) usize {
    const rt = getActiveRuntime();
    const str = unwrap(rt, rt.newString(src[0..@intCast(len)]));
    return rb_reg_new_str(toC(rt, str), opts);
}

/// `re =~ str`
pub export fn rb_reg_match(c_re: usize, c_str: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_re), "=~", &.{toVal(rt, c_str)})));
}

/// `match[nth]`, or nil without a match.
pub export fn rb_reg_nth_match(nth: c_int, c_match: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const match = toVal(rt, c_match);
    if (match.isNil()) return Value.qnil.raw();
    return toC(rt, unwrap(rt, rt.callRuby(match, "[]", &.{Value.fromInt(nth)})));
}

/// A MatchData is never reused out from under C, so there's nothing to mark.
pub export fn rb_match_busy(_: usize) callconv(.c) void {}

/// The sign of a `<=>` result as -1, 0 or 1, raising when `a` and `b` don't compare.
pub export fn rb_cmpint(c_val: usize, c_a: usize, c_b: usize) callconv(.c) c_int {
    const rt = getActiveRuntime();
    const res = unwrap(rt, @import("../compar.zig").builtinCmpint(rt, toVal(rt, c_val), toVal(rt, c_a), toVal(rt, c_b)));
    return @intCast(res.toInt());
}

/// `format(fmt, *argv)`
pub export fn rb_str_format(argc: c_int, argv: ?[*]const usize, c_fmt: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const scope = rt.newScope();
    defer scope.release();
    const n: usize = @intCast(argc);
    const args = scope.holdRef(unwrap(rt, RArray.init(rt, n + 1, rt.cArray)));
    unwrapVoid(rt, args.get().cast(RArray).push(rt, toVal(rt, c_fmt)));
    for (0..n) |i| unwrapVoid(rt, args.get().cast(RArray).push(rt, toVal(rt, argv.?[i])));
    return toC(rt, unwrap(rt, rt.callRuby(rt.mKernel, "format", args.get().cast(RArray).slice())));
}

/// `str.to_i(base)`, or `Integer(str, base)` when `badcheck` is set.
pub export fn rb_str_to_inum(c_str: usize, base: c_int, badcheck: c_int) callconv(.c) usize {
    const rt = getActiveRuntime();
    const str = toVal(rt, c_str);
    if (badcheck != 0)
        return toC(rt, unwrap(rt, rt.callRuby(rt.mKernel, "Integer", &.{ str, Value.fromInt(base) })));
    return toC(rt, unwrap(rt, rt.callRuby(str, "to_i", &.{Value.fromInt(base)})));
}

/// `obj.hash`
pub export fn rb_hash(c_obj: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_obj), "hash", &.{})));
}

pub export fn rb_ary_freeze(c_ary: usize) callconv(.c) usize {
    return rb_obj_freeze(c_ary);
}

/// `x ** y` for a non-negative `y`, which date's extension declares for itself.
pub export fn rb_int_positive_pow(x: c_long, y: c_ulong) callconv(.c) usize {
    const rt = getActiveRuntime();
    // Both as C values first: building one may allocate, and a C value survives that.
    const c_base = rb_int2inum(x);
    const c_exp = rb_uint2inum(y);
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_base), "**", &.{toVal(rt, c_exp)})));
}

pub export fn rb_hash_freeze(c_hash: usize) callconv(.c) usize {
    return rb_obj_freeze(c_hash);
}

pub export fn rb_big2ll(c_val: usize) callconv(.c) c_longlong {
    return rb_num2ll(c_val);
}

pub export fn rb_big2ull(c_val: usize) callconv(.c) c_ulonglong {
    return rb_num2ull(c_val);
}

/// `mod <= arg`, without dispatching a `<=` either may override: Qtrue when `mod`
/// is `arg` or inherits from it, Qfalse when `arg` inherits from `mod`, Qnil when
/// they are unrelated.
pub export fn rb_class_inherited_p(c_mod: usize, c_arg: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const mod = toVal(rt, c_mod);
    const arg = toVal(rt, c_arg);
    if (!arg.isClass() and !arg.isModule()) raiseErr(rt, rt.raiseWith(rt.eTypeError, "compared with non class/module"));
    if (mod == arg or rt.inheritsFrom(mod, arg)) return Value.qtrue.raw();
    if (rt.inheritsFrom(arg, mod)) return hp.c_qfalse;
    return Value.qnil.raw();
}

pub export fn rb_enc_str_asciicompat_p(c_str: usize) callconv(.c) c_int {
    return rb_enc_asciicompat(rb_enc_get(c_str));
}

/// `Marshal.load(port)`
pub export fn rb_marshal_load(c_port: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const marshal = unwrap(rt, rt.callRuby(rt.cObject, "const_get", &.{rt.id2sym(unwrapIntern(rt, "Marshal"))}));
    return toC(rt, unwrap(rt, rt.callRuby(marshal, "load", &.{toVal(rt, c_port)})));
}

/// `Marshal.dump(obj)`
pub export fn rb_marshal_dump(c_obj: usize, c_port: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const marshal = unwrap(rt, rt.callRuby(rt.cObject, "const_get", &.{rt.id2sym(unwrapIntern(rt, "Marshal"))}));
    const port = toVal(rt, c_port);
    const args: []const Value = if (port.isNil()) &.{toVal(rt, c_obj)} else &.{ toVal(rt, c_obj), port };
    return toC(rt, unwrap(rt, rt.callRuby(marshal, "dump", args)));
}

/// `proc.call(*argv, &passed_proc)`
pub export fn rb_proc_call_with_block(c_proc: usize, argc: c_int, argv: ?[*]const usize, c_passed: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const scope = rt.newScope();
    defer scope.release();
    const proc = scope.holdRef(toVal(rt, c_proc));
    checkProc(rt, proc.get());
    const blk = scope.holdRef(toVal(rt, c_passed));
    return toC(rt, unwrap(rt, dispatchCArgs(rt, unwrapIntern(rt, "call"), proc.get(), cArgs(argc, argv), blk.get())));
}

/// ZRuby has no hidden objects; the object stays as it is.
pub export fn rb_obj_hide(c_obj: usize) callconv(.c) usize {
    return c_obj;
}

pub export fn rb_obj_reveal(c_obj: usize, _: usize) callconv(.c) usize {
    return c_obj;
}

pub export fn rb_io_flush(c_io: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_io), "flush", &.{})));
}

pub export fn rb_str_new_shared(c_str: usize) callconv(.c) usize {
    return rb_str_dup(c_str);
}

/// A binary string of `len` unset bytes.
pub export fn rb_str_tmp_new(len: c_long) callconv(.c) usize {
    return rb_str_new(null, len);
}

/// `str.replace(other)`
pub export fn rb_str_replace(c_str: usize, c_other: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    syncStringRead(rt, c_other);
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_str), "replace", &.{toVal(rt, c_other)})));
}

/// `Float(str)`, or `str.to_f` without `badcheck`.
pub export fn rb_cstr_to_dbl(ptr: [*:0]const u8, badcheck: c_int) callconv(.c) f64 {
    const rt = getActiveRuntime();
    const str = unwrap(rt, rt.newString(std.mem.span(ptr)));
    const f = if (badcheck != 0)
        unwrap(rt, rt.callRuby(rt.mKernel, "Float", &.{str}))
    else
        unwrap(rt, rt.callRuby(str, "to_f", &.{}));
    return f.floatValue();
}

pub export fn rb_str_to_dbl(c_str: usize, badcheck: c_int) callconv(.c) f64 {
    const rt = getActiveRuntime();
    const str = toVal(rt, c_str);
    const f = if (badcheck != 0)
        unwrap(rt, rt.callRuby(rt.mKernel, "Float", &.{str}))
    else
        unwrap(rt, rt.callRuby(str, "to_f", &.{}));
    return f.floatValue();
}

/// The number of characters in `p...e`, a broken byte counting as one.
pub export fn rb_enc_strlen(p: [*]const u8, e: [*]const u8, enc: ?*const anyopaque) callconv(.c) c_long {
    var n: c_long = 0;
    var at = p;
    while (@intFromPtr(at) < @intFromPtr(e)) : (n += 1) at += @intCast(rb_enc_mbclen(at, e, enc));
    return n;
}

/// The VM checks its own stack depth, so C never has to.
pub export fn ruby_stack_check() callconv(.c) c_int {
    return 0;
}

pub export fn ruby_malloc_size_overflow(x: usize, y: usize) callconv(.c) noreturn {
    const rt = getActiveRuntime();
    raiseErr(rt, rt.raisef(rt.eArgumentError, "malloc: possible integer overflow ({d}*{d})", .{ x, y }));
}

/// `Struct.new(name, *members)` for `rb_struct_define`, which gathers the C
/// varargs; an anonymous class when `name` is null.
pub export fn zruby_struct_define(name: ?[*:0]const u8, argc: c_int, members: [*]const [*:0]const u8) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, defineStruct(rt, name, members[0..@intCast(argc)])));
}

fn defineStruct(rt: *Runtime, name: ?[*:0]const u8, members: []const [*:0]const u8) Error!Value {
    const sp = rt.ec().sp;
    defer rt.ec().sp = sp;
    const first: usize = @intFromBool(name != null);
    // On the VM stack, where the collector updates them: interning can allocate, and
    // a dynamic symbol can move.
    const args = try rt.stageArgs(first + members.len);
    @memset(args, .qnil);
    if (name) |n| args[0] = try rt.newString(std.mem.span(n));
    for (members, args[first..]) |m, *arg| arg.* = rt.id2sym(try rt.intern(std.mem.span(m)));
    return rt.callRuby(toVal(rt, rb_cStruct), "new", args);
}

/// How many members struct class `c_klass` has, which is how many values
/// `rb_struct_new` reads: from the class itself, not a `members` it may override.
pub export fn zruby_struct_size(c_klass: usize) callconv(.c) c_long {
    const rt = getActiveRuntime();
    const klass = toVal(rt, c_klass);
    const members = @import("../struct.zig").membersOf(rt, klass) orelse
        raiseErr(rt, rt.raisef(rt.eTypeError, "{s} is not a struct class", .{rt.nameOfClassOf(klass)}));
    return @intCast(members.cast(RArray).len());
}

/// An instance of `c_klass` for `rb_struct_new`, allocated and initialized as
/// `rb_class_new_instance` does, not through a `new` the class may override.
pub export fn zruby_struct_new(c_klass: usize, argc: c_int, argv: ?[*]const usize) callconv(.c) usize {
    return rb_class_new_instance(argc, argv, c_klass);
}

/// `st[idx]`
pub export fn rb_struct_aref(c_st: usize, c_idx: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const idx = toVal(rt, c_idx);
    if (idx.isFixnum()) return zruby_rstruct_get(c_st, @intCast(idx.toInt()));
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_st), "[]", &.{idx})));
}

/// `st[idx] = val`
pub export fn rb_struct_aset(c_st: usize, c_idx: usize, c_val: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const idx = toVal(rt, c_idx);
    if (idx.isFixnum()) return zruby_rstruct_set(c_st, @intCast(idx.toInt()), c_val);
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_st), "[]=", &.{ idx, toVal(rt, c_val) })));
}

/// The slot of struct `c_st` that `idx` names, counting from the end when negative.
fn structSlot(rt: *Runtime, st: Value, idx: c_long) usize {
    const struct_mod = @import("../struct.zig");
    if (!st.isLayout(.struct_)) raiseErr(rt, rt.raisef(rt.eTypeError, "{s} is not a struct", .{rt.nameOfClassOf(st)}));
    const n: c_long = @intCast(st.cast(struct_mod.RStruct).values().len);
    const at = if (idx < 0) idx + n else idx;
    if (at < 0 or at >= n) raiseErr(rt, rt.raisef(rt.eIndexError, "offset {d} too large for struct(size:{d})", .{ idx, n }));
    return @intCast(at);
}

/// `RSTRUCT_GET`: reads the slot itself, whatever `[]` a subclass defines.
pub export fn zruby_rstruct_get(c_st: usize, idx: c_long) callconv(.c) usize {
    const rt = getActiveRuntime();
    const st = toVal(rt, c_st);
    return toC(rt, unwrap(rt, @import("../struct.zig").aref(rt, st, structSlot(rt, st, idx))));
}

/// `RSTRUCT_SET`: writes the slot itself, whatever `[]=` a subclass defines.
pub export fn zruby_rstruct_set(c_st: usize, idx: c_long, c_val: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const st = toVal(rt, c_st);
    return toC(rt, unwrap(rt, @import("../struct.zig").aset(rt, st, structSlot(rt, st, idx), toVal(rt, c_val))));
}

/// The ID for a Symbol or String name if one already exists, else 0. A name that
/// isn't either is converted with `to_str`, and the String is written back to `namep`.
pub export fn rb_check_id(namep: *usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const name = toVal(rt, namep.*);
    if (name.isSymbol()) return symIdToCId(rt, rt.symToId(name) catch |err| raiseErr(rt, err));
    if (!name.isString()) {
        const str = rb_check_string_type(namep.*);
        if (toVal(rt, str).isNil()) raiseErr(rt, rt.raisef(rt.eTypeError, "{s} is not a symbol nor a string", .{rt.nameOfClassOf(name)}));
        namep.* = str;
    }
    syncStringRead(rt, namep.*);
    const id = rt.shared.symbols.lookup(toVal(rt, namep.*).cast(RString).slice()) orelse return 0;
    return symIdToCId(rt, id);
}

/// `mod.send(:remove_const, id)`
pub export fn rb_const_remove(c_mod: usize, id: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const sym = rt.id2sym(cIdToSymId(rt, id));
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_mod), "remove_const", &.{sym})));
}

/// `-str`: the frozen, deduplicated copy.
pub export fn rb_str_to_interned_str(c_str: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    syncStringRead(rt, c_str);
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_str), "-@", &.{})));
}

/// Truncates `ary` to `len` elements, or pads it with nil up to `len`.
pub export fn rb_ary_resize(c_ary: usize, len: c_long) callconv(.c) usize {
    const rt = getActiveRuntime();
    if (len < 0) raiseErr(rt, rt.raiseWith(rt.eArgumentError, "negative array size"));
    const ary = toVal(rt, c_ary);
    if (ary.isFrozen()) raiseErr(rt, rt.raiseFrozen(ary));
    const want: usize = @intCast(len);
    const cur = ary.cast(RArray).len();
    if (want < cur) {
        _ = unwrap(rt, RArray.builtinArySetLen(rt, ary, Value.fromInt(len)));
    } else {
        const scope = rt.newScope();
        defer scope.release();
        const held = scope.holdRef(ary);
        for (cur..want) |_| unwrapVoid(rt, held.get().cast(RArray).push(rt, Value.qnil));
    }
    return c_ary;
}

/// Copies `obj`'s instance variables onto `clone`.
pub export fn rb_copy_generic_ivar(c_clone: usize, c_obj: usize) callconv(.c) void {
    const rt = getActiveRuntime();
    const scope = rt.newScope();
    defer scope.release();
    const clone = scope.holdRef(toVal(rt, c_clone));
    const obj = scope.holdRef(toVal(rt, c_obj));
    const names = scope.holdRef(unwrap(rt, rt.callRuby(obj.get(), "instance_variables", &.{})));
    var i: usize = 0;
    while (i < names.get().cast(RArray).len()) : (i += 1) {
        const name = names.get().cast(RArray).slice()[i];
        const val = unwrap(rt, rt.callRuby(obj.get(), "instance_variable_get", &.{name}));
        _ = unwrap(rt, rt.callRuby(clone.get(), "instance_variable_set", &.{ name, val }));
    }
}

pub export fn rb_ary_includes(c_ary: usize, c_val: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_ary), "include?", &.{toVal(rt, c_val)})));
}

pub export fn rb_ary_subseq(c_ary: usize, beg: c_long, len: c_long) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_ary), "[]", &.{ Value.fromInt(beg), Value.fromInt(len) })));
}

fn blockCallRaw(
    c_obj: usize,
    mid: usize,
    argc: c_int,
    argv: ?[*]const usize,
    proc: ?BlockCallFunc,
    data2: usize,
) usize {
    const rt = getActiveRuntime();
    const scope = rt.newScope();
    defer scope.release();

    const recv = scope.holdRef(toVal(rt, c_obj));
    const blk = scope.holdRef(cBlockFor(rt, proc, data2));
    return toC(rt, unwrap(rt, dispatchCArgs(rt, cIdToSymId(rt, mid), recv.get(), cArgs(argc, argv), blk.get())));
}

/// The block a C `rb_block_call_func` stands for: a Proc over `CBlockTarget#call`,
/// or with no function, the block the current C method was given.
fn cBlockFor(rt: *Runtime, proc: ?BlockCallFunc, data2: usize) Value {
    const p = proc orelse return rt.vm.cextBlock();
    const scope = rt.newScope();
    defer scope.release();
    const cls = scope.holdRef(unwrap(rt, CBlockTarget.ensureClass(rt)));
    var fn_buf: [@sizeOf(usize)]u8 = undefined;
    std.mem.writeInt(usize, &fn_buf, @intFromPtr(p), .little);
    const fn_str = scope.holdRef(unwrap(rt, rt.newString(&fn_buf)));
    const d2 = scope.holdRef(toVal(rt, data2));
    const pair = scope.holdRef(unwrap(rt, RArray.init(rt, 2, cls.get())));
    pair.get().cast(RArray).pushPresized(rt.heap, fn_str.get());
    pair.get().cast(RArray).pushPresized(rt.heap, d2.get());
    const m_obj = scope.holdRef(unwrap(rt, rt.callRuby(pair.get(), "method", &.{rt.id2sym(unwrapIntern(rt, "call"))})));
    return unwrap(rt, rt.callRuby(m_obj.get(), "to_proc", &.{}));
}

fn unwrapIntern(rt: *Runtime, name: []const u8) SymbolId {
    return rt.intern(name) catch |err| raiseErr(rt, err);
}

fn intBitLen(v: Value, negative: *bool) usize {
    if (v.isFixnum()) {
        const n = v.toInt();
        negative.* = n < 0;
        const abs: u64 = @abs(n);
        return if (abs == 0) 0 else 64 - @clz(abs);
    }
    const big = v.cast(RBignum);
    negative.* = big.isNegative();
    const ds = big.digits();
    var i = ds.len;
    while (i > 0) {
        i -= 1;
        if (ds[i] != 0) return i * 64 + (64 - @clz(ds[i]));
    }
    return 0;
}

pub export fn rb_absint_size(c_val: usize, nlz_bits_ret: ?*c_int) callconv(.c) usize {
    const v = readVal(c_val);
    if (!v.isInteger()) {
        const rt = getActiveRuntime();
        raiseErr(rt, rt.raiseWith(rt.eTypeError, "expected Integer"));
    }
    var neg = false;
    const bits = intBitLen(v, &neg);
    if (nlz_bits_ret) |p| {
        p.* = if (bits == 0) 0 else @intCast((8 - (bits & 7)) & 7);
    }
    return (bits + 7) / 8;
}

pub export fn rb_integer_pack(
    c_val: usize,
    words_ptr: [*]u8,
    numwords: usize,
    wordsize: usize,
    nails: usize,
    flags: c_int,
) callconv(.c) c_int {
    _ = nails;
    const rt = getActiveRuntime();
    const v = toVal(rt, c_val);
    if (!v.isInteger()) raiseErr(rt, rt.raiseWith(rt.eTypeError, "expected Integer"));
    var neg = false;
    const bits = intBitLen(v, &neg);
    const total_bytes = numwords * wordsize;
    const out = words_ptr[0..total_bytes];
    @memset(out, 0);
    if (bits == 0) return 0;

    const needed = (bits + 7) / 8;
    const overflow = needed > total_bytes;
    const copy_bytes = @min(needed, total_bytes);
    const big_endian = (flags & 0x10) != 0; // INTEGER_PACK_MSBYTE_FIRST

    if (v.isFixnum()) {
        const abs: u64 = @abs(v.toInt());
        for (0..copy_bytes) |b| {
            const byte: u8 = @truncate(abs >> @intCast(b * 8));
            if (big_endian) {
                out[total_bytes - 1 - b] = byte;
            } else {
                out[b] = byte;
            }
        }
    } else {
        const ds = v.cast(RBignum).digits();
        for (0..copy_bytes) |b| {
            const limb = ds[b / 8];
            const byte: u8 = @truncate(limb >> @intCast((b % 8) * 8));
            if (big_endian) {
                out[total_bytes - 1 - b] = byte;
            } else {
                out[b] = byte;
            }
        }
    }
    if ((flags & 0x80) != 0 and neg) {
        var carry: u16 = 1;
        for (0..total_bytes) |b| {
            const idx = if (big_endian) total_bytes - 1 - b else b;
            const sum: u16 = @as(u16, ~out[idx]) + carry;
            out[idx] = @truncate(sum);
            carry = sum >> 8;
        }
    }
    const sign: c_int = if (neg) -1 else 1;
    return if (overflow) sign * 2 else sign;
}

pub export fn rb_cstr_to_inum(str_ptr: [*:0]const u8, base: c_int, badcheck: c_int) callconv(.c) usize {
    const rt = getActiveRuntime();
    const s = unwrap(rt, rt.newString(std.mem.span(str_ptr)));
    if (badcheck != 0) {
        return toC(rt, unwrap(rt, rt.callRuby(rt.top_self, "Integer", &.{ s, Value.fromInt(base) })));
    }
    return toC(rt, unwrap(rt, rt.callRuby(s, "to_i", &.{Value.fromInt(base)})));
}

pub export fn rb_memhash(ptr: ?[*]const u8, len: c_long) callconv(.c) usize {
    if (ptr == null or len <= 0) return 0;
    return @truncate(std.hash.Wyhash.hash(0, ptr.?[0..@intCast(len)]));
}

pub export fn rb_hash_start(h: usize) callconv(.c) usize {
    return object.hashStart(h);
}

pub export fn rb_hash_uint(h: usize, i: usize) callconv(.c) usize {
    return object.hashUint(h, i);
}

pub export fn rb_hash_uint32(h: usize, i: u32) callconv(.c) usize {
    return object.hashUint(h, i);
}

/// `hashUint` already leaves a well-mixed word behind, so there is no finalizer to run.
pub export fn rb_hash_end(h: usize) callconv(.c) usize {
    return h;
}

var ractor_local_slots: std.ArrayList(?*anyopaque) = .empty;

pub export fn rb_ractor_local_storage_ptr_newkey(_: ?*const anyopaque) callconv(.c) c_uint {
    const idx: c_uint = @intCast(ractor_local_slots.items.len);
    ractor_local_slots.append(std.heap.c_allocator, null) catch @panic("OOM");
    return idx;
}

pub export fn rb_ractor_local_storage_ptr(key: c_uint) callconv(.c) ?*anyopaque {
    if (key >= ractor_local_slots.items.len) return null;
    return ractor_local_slots.items[key];
}

pub export fn rb_ractor_local_storage_ptr_set(key: c_uint, ptr: ?*anyopaque) callconv(.c) void {
    if (key < ractor_local_slots.items.len) {
        ractor_local_slots.items[key] = ptr;
    }
}

pub export fn rb_ary_delete_at(c_ary: usize, pos: c_long) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_ary), "delete_at", &.{Value.fromInt(pos)})));
}

pub export fn rb_apply(c_recv: usize, mid: usize, c_args: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const scope = rt.newScope();
    defer scope.release();
    const recv = scope.holdRef(toVal(rt, c_recv));
    const args_val = toVal(rt, c_args);
    const slice: []const Value = if (args_val.isNil())
        &.{}
    else if (args_val.isArray())
        args_val.cast(RArray).slice()
    else
        raiseErr(rt, rt.raiseWith(rt.eTypeError, "rb_apply: args must be an Array"));
    const name = rt.id2name(cIdToSymId(rt, mid));
    return toC(rt, unwrap(rt, rt.callRuby(recv.get(), name, slice)));
}

pub export fn rb_hash_foreach(
    c_hash: usize,
    func: *const fn (usize, usize, usize) callconv(.c) c_int,
    farg: usize,
) callconv(.c) void {
    const rt = getActiveRuntime();
    const scope = rt.newScope();
    defer scope.release();
    const h = scope.holdRef(toVal(rt, c_hash));
    if (!h.get().isHash()) {
        raiseErr(rt, rt.raisef(rt.eTypeError, "wrong argument type {s} (expected Hash)", .{rt.nameOfClassOf(h.get())}));
    }
    const bound = h.get().cast(RHash).entryBound();
    const rebuilds = h.get().cast(RHash).rebuilds();
    var idx: usize = 0;
    while (true) {
        const at = h.get().cast(RHash).nextLiveEntry(idx, bound, rebuilds) catch
            raiseErr(rt, RHash.raiseModified(rt));
        const pos = at orelse break;
        const pair = h.get().cast(RHash).entryAt(pos) orelse break;
        const ret = func(toC(rt, pair.key), toC(rt, pair.value), farg);
        if (ret == 1) break; // ST_STOP
        idx = pos + 1;
    }
}

pub export fn rb_thread_current() callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, rt.callRuby(rt.cThread, "current", &.{})));
}

pub export fn rb_thread_local_aref(c_thr: usize, id: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const sym = rt.id2sym(cIdToSymId(rt, id));
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_thr), "[]", &.{sym})));
}

pub export fn rb_thread_local_aset(c_thr: usize, id: usize, c_val: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const sym = rt.id2sym(cIdToSymId(rt, id));
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_thr), "[]=", &.{ sym, toVal(rt, c_val) })));
}

pub export fn rb_str_encode(c_str: usize, c_to: usize, _: c_int, _: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_str), "encode", &.{toVal(rt, c_to)})));
}

pub export fn rb_str_export_to_enc(c_str: usize, enc: ?*const anyopaque) callconv(.c) usize {
    return rb_str_conv_enc(c_str, null, enc);
}

pub export fn rb_enc_get_index(c_obj: usize) callconv(.c) c_int {
    return rb_enc_to_index(rb_enc_get(c_obj));
}

test "C-API exceptions unwind the active fiber when interleaved fibers yield inside C" {
    const testing = std.testing;
    const Process = @import("../process.zig").Process;

    const Helper = struct {
        extern fn rb_exc_raise(c_exc: usize) callconv(.c) noreturn;

        fn yieldThenRaise(recv: usize) callconv(.c) usize {
            _ = rb_yield(recv);
            rb_exc_raise(rb_exc_new_cstr(rb_eRuntimeError, "from C"));
        }

        fn yieldThenReturn(recv: usize) callconv(.c) usize {
            return rb_yield(recv);
        }
    };

    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    rb_define_method(rb_cObject, "c_yield_then_raise", @ptrCast(&Helper.yieldThenRaise), 0);
    rb_define_method(rb_cObject, "c_yield_then_return", @ptrCast(&Helper.yieldThenReturn), 0);

    const script =
        \\module CapiInterleaveTest
        \\  def self.run
        \\    f1 = Fiber.new do
        \\      begin
        \\        c_yield_then_raise { Fiber.yield(:f1_in_c) }
        \\        :f1_no_raise
        \\      rescue RuntimeError => e
        \\        [:f1_rescued, e.message]
        \\      end
        \\    end
        \\    f2 = Fiber.new do
        \\      begin
        \\        c_yield_then_raise { Fiber.yield(:f2_in_c) }
        \\        :f2_no_raise
        \\      rescue RuntimeError => e
        \\        [:f2_rescued, e.message]
        \\      end
        \\    end
        \\    f3 = Fiber.new do
        \\      c_yield_then_return { Fiber.yield(:f3_in_c); :f3_ok }
        \\    end
        \\    a = f1.resume
        \\    b = f2.resume
        \\    c = f3.resume
        \\    # Exit f3 normally while f1 and f2 are still suspended inside C,
        \\    # then resume f1 and f2 to raise on their own stacks.
        \\    d = f3.resume
        \\    e = f1.resume
        \\    f = f2.resume
        \\    [a, b, c, d, e, f]
        \\  end
        \\end
        \\main_res = CapiInterleaveTest.run
        \\ractor_res = Ractor.new { CapiInterleaveTest.run }.value
        \\[main_res == ractor_res, main_res].inspect
    ;
    const res = try vm.evalString(mem, script);
    try testing.expectEqualStrings(
        "[true, [:f1_in_c, :f2_in_c, :f3_in_c, :f3_ok, [:f1_rescued, \"from C\"], [:f2_rescued, \"from C\"]]]",
        res.cast(RString).slice(),
    );
}

test "GC scans C stacks of suspended fibers and keeps their C handles alive" {
    const testing = std.testing;
    const Process = @import("../process.zig").Process;

    const Helper = struct {
        fn allocYieldRead(recv: usize) callconv(.c) usize {
            // Keep both a fresh handle (whose only root is this C stack), the shared
            // receiver `recv`, and a global handle (`rb_cString`) live across yield.
            const c_str = rb_str_new_cstr("kept_on_suspended_fiber_cstack");
            const c_cls = rb_cString;
            _ = rb_yield(Value.qnil.raw());
            if (rb_obj_is_kind_of(c_str, c_cls) != Value.qtrue.raw()) return hp.c_qfalse;
            if (rb_obj_is_kind_of(recv, rb_cObject) != Value.qtrue.raw()) return hp.c_qfalse;
            return rb_str_dup(c_str);
        }
    };

    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    rb_define_method(rb_cObject, "c_alloc_yield_read", @ptrCast(&Helper.allocYieldRead), 0);

    const res = try vm.evalString(mem,
        \\# Two concurrently suspended fibers sharing `self` (c_recv) and `rb_cString`
        \\# across repeated collections (also exercises `-Dgc-verify-barriers`).
        \\f1 = Fiber.new { c_alloc_yield_read { Fiber.yield(:f1_suspended) } }
        \\f2 = Fiber.new { c_alloc_yield_read { Fiber.yield(:f2_suspended) } }
        \\a = f1.resume
        \\b = f2.resume
        \\GC.start
        \\GC.start
        \\c = f1.resume
        \\d = f2.resume
        \\
        \\# Intermediate suspended fiber (outer -> C -> inner -> GC.start -> outer).
        \\inner = Fiber.new { GC.start; GC.start; :inner_done }
        \\outer = Fiber.new { c_alloc_yield_read { inner.resume } }
        \\e = outer.resume
        \\
        \\# Abandoned suspended fiber collects cleanly without crashing or leaking.
        \\abandoned = Fiber.new { c_alloc_yield_read { Fiber.yield(:bye) } }
        \\abandoned.resume
        \\abandoned = nil
        \\GC.start
        \\[a, b, c, d, e].inspect
    );
    try testing.expectEqualStrings(
        "[:f1_suspended, :f2_suspended, \"kept_on_suspended_fiber_cstack\", \"kept_on_suspended_fiber_cstack\", \"kept_on_suspended_fiber_cstack\"]",
        res.cast(RString).slice(),
    );
}

test "RSTRING_PTR sizes to capacity, stays coherent across mutations and Ruby callbacks, and updates coderange" {
    const testing = std.testing;
    const Process = @import("../process.zig").Process;

    const Helper = struct {
        fn bufNewAndSetLen(_: usize) callconv(.c) usize {
            const payload = "0123456789abcdefghijklmnopqrstuvwxyzABCD";
            const s = rb_str_buf_new(64);
            const p = rb_rstring_ptr(s) orelse return Value.qnil.raw();
            @memcpy(p[0..payload.len], payload);
            rb_str_set_len(s, payload.len);
            return s;
        }

        fn modifyExpandAndWrite(_: usize) callconv(.c) usize {
            const s = rb_str_buf_new(4);
            const p1 = rb_rstring_ptr(s) orelse return Value.qnil.raw();
            @memcpy(p1[0..4], "head");
            rb_str_set_len(s, 4);
            rb_str_modify_expand(s, 32);
            const p2 = rb_rstring_ptr(s) orelse return Value.qnil.raw();
            @memcpy(p2[4..12], "_tail123");
            rb_str_set_len(s, 12);
            return rb_str_drop_bytes(s, 5);
        }

        fn catAndReread(_: usize) callconv(.c) usize {
            const s = rb_str_new_cstr("foo");
            const p1 = rb_rstring_ptr(s) orelse return Value.qnil.raw();
            // Self-cat from RSTRING_PTR(s) must not UAF p1 or leave a stale cache.
            _ = rb_str_cat(s, p1, 3);
            _ = rb_str_cat_cstr(s, "bar");
            const p2 = rb_rstring_ptr(s) orelse return Value.qnil.raw();
            const len2: usize = @intCast(rb_rstring_len(s));
            if (len2 != 9 or !std.mem.eql(u8, p2[0..len2], "foofoobar")) return hp.c_qfalse;
            return s;
        }

        fn readThenRubyReplace(_: usize, c_str: usize) callconv(.c) usize {
            const p = rb_rstring_ptr(c_str) orelse return Value.qnil.raw();
            if (p[0] != 'h') return hp.c_qfalse;
            _ = rb_yield(c_str);
            const p2 = rb_rstring_ptr(c_str) orelse return Value.qnil.raw();
            const len2: usize = @intCast(rb_rstring_len(c_str));
            if (len2 != 5 or !std.mem.eql(u8, p2[0..len2], "world")) return hp.c_qfalse;
            return c_str;
        }

        fn mutateThenFreezeAndYield(_: usize, c_str: usize) callconv(.c) usize {
            const p = rb_rstring_ptr(c_str) orelse return Value.qnil.raw();
            p[0] = 'H';
            _ = rb_yield(c_str);
            const p2 = rb_rstring_ptr(c_str) orelse return Value.qnil.raw();
            p2[0] = 0xc3;
            p2[1] = 0xa9; // "é" in UTF-8, invalidating seven_bit coderange
            return rb_obj_freeze(c_str);
        }

        fn setLenOverflow(_: usize) callconv(.c) usize {
            const s = rb_str_buf_new(4);
            rb_str_set_len(s, 100);
            return s;
        }

        fn directConsumers(_: usize) callconv(.c) usize {
            // `rb_str_new(NULL, n)` + RSTRING_PTR write (no rb_str_set_len).
            const k = rb_utf8_str_new(null, 3);
            const kp = rb_rstring_ptr(k) orelse return Value.qnil.raw();
            @memcpy(kp[0..3], "key");

            const non_ascii = rb_utf8_str_new(null, 2);
            const np = rb_rstring_ptr(non_ascii) orelse return Value.qnil.raw();
            np[0] = 0xc3;
            np[1] = 0xa9; // "é"
            if (rb_enc_str_asciionly_p(non_ascii) != 0) return hp.c_qfalse;
            if (rb_enc_str_coderange(non_ascii) == 0) return hp.c_qfalse;

            const h = rb_hash_new();
            _ = rb_hash_aset(h, k, non_ascii);
            const got = rb_hash_aref(h, rb_str_new_cstr("key"));
            const id = rb_intern_str(k);
            const sym_eq = rb_intern("key") == id;
            if (!sym_eq) return hp.c_qfalse;
            return got;
        }

        fn frozenPtrStability(_: usize, c_str: usize) callconv(.c) usize {
            var s = c_str;
            const p1 = rb_rstring_ptr(s) orelse return hp.c_qfalse;
            const cstr = rb_string_value_cstr(&s) orelse return hp.c_qfalse;
            // Must reuse the same immutable buffer without freeing p1.
            if (@intFromPtr(p1) != @intFromPtr(cstr)) return hp.c_qfalse;
            return if (std.mem.eql(u8, std.mem.span(cstr), "frozen_val")) Value.qtrue.raw() else hp.c_qfalse;
        }

        fn allocDirty(_: usize) callconv(.c) usize {
            // Dirty strings inside a C allocator (non-callCExt entry point) around a nested Ruby call.
            const s1 = rb_str_new_cstr("abc");
            const p1 = rb_rstring_ptr(s1) orelse return Value.qnil.raw();
            p1[0] = 'X';
            _ = rb_str_equal(s1, rb_str_new_cstr("Xbc"));
            const s2 = rb_str_new_cstr("def");
            const p2 = rb_rstring_ptr(s2) orelse return Value.qnil.raw();
            p2[0] = 'Y';
            return s2;
        }

        fn nestedAllocFlush(_: usize, c_cls: usize) callconv(.c) usize {
            // Dirty 2 strings in this frame, then enter `cextAllocAdapter` -> `allocDirty`,
            // which runs Ruby and dirties `s2`. `cextAllocAdapter` exit must flush `s2`.
            const a1 = rb_str_new_cstr("one");
            const a2 = rb_str_new_cstr("two");
            const p1 = rb_rstring_ptr(a1) orelse return hp.c_qfalse;
            const p2 = rb_rstring_ptr(a2) orelse return hp.c_qfalse;
            p1[0] = '1';
            p2[0] = '2';
            const s2 = rb_obj_alloc(c_cls);
            // Verify `s2` was already flushed into the live RString on `cextAllocAdapter` exit
            // (do not call `syncStringRead` here — read live `RString.slice()` directly).
            const rt = getActiveRuntime();
            const live = toVal(rt, s2).cast(RString).slice();
            return if (std.mem.eql(u8, live, "Yef")) s2 else hp.c_qfalse;
        }

        fn blockDirty(yielded: usize, _: usize, _: c_int, _: ?[*]const usize, _: usize) callconv(.c) usize {
            const p = rb_rstring_ptr(yielded) orelse return Value.qnil.raw();
            p[0] = 'Z';
            return yielded;
        }

        fn runBlockCall(_: usize, c_ary: usize) callconv(.c) usize {
            return rb_block_call(c_ary, rb_intern("map"), 0, null, &blockDirty, Value.qnil.raw());
        }

        fn writeAcrossYield(_: usize, c_str: usize) callconv(.c) usize {
            const p = rb_rstring_ptr(c_str) orelse return Value.qnil.raw();
            p[0] = 'A';
            _ = rb_yield(Value.qnil.raw());
            p[1] = 'B';
            return c_str;
        }

        fn fillWithSetLen(_: usize) callconv(.c) usize {
            const s = rb_str_buf_new(16);
            const p = rb_rstring_ptr(s) orelse return Value.qnil.raw();
            @memcpy(p[0..2], "ab");
            rb_str_set_len(s, 2);
            @memcpy(p[2..4], "cd");
            rb_str_set_len(s, 4);
            return s;
        }

        fn ractorMutate(_: usize, c_str: usize) callconv(.c) usize {
            const p = rb_rstring_ptr(c_str) orelse return Value.qnil.raw();
            p[0] = 'R';
            return c_str;
        }
    };

    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    rb_define_method(rb_cObject, "c_buf_new_set_len", @ptrCast(&Helper.bufNewAndSetLen), 0);
    rb_define_method(rb_cObject, "c_modify_expand", @ptrCast(&Helper.modifyExpandAndWrite), 0);
    rb_define_method(rb_cObject, "c_cat_reread", @ptrCast(&Helper.catAndReread), 0);
    rb_define_method(rb_cObject, "c_read_then_replace", @ptrCast(&Helper.readThenRubyReplace), 1);
    rb_define_method(rb_cObject, "c_mutate_freeze", @ptrCast(&Helper.mutateThenFreezeAndYield), 1);
    rb_define_method(rb_cObject, "c_set_len_overflow", @ptrCast(&Helper.setLenOverflow), 0);
    rb_define_method(rb_cObject, "c_direct_consumers", @ptrCast(&Helper.directConsumers), 0);
    rb_define_method(rb_cObject, "c_frozen_ptr_stability", @ptrCast(&Helper.frozenPtrStability), 1);
    rb_define_method(rb_cObject, "c_nested_alloc_flush", @ptrCast(&Helper.nestedAllocFlush), 1);
    rb_define_method(rb_cObject, "c_write_across_yield", @ptrCast(&Helper.writeAcrossYield), 1);
    rb_define_method(rb_cObject, "c_fill_with_set_len", @ptrCast(&Helper.fillWithSetLen), 0);
    rb_define_method(rb_cObject, "c_run_block_call", @ptrCast(&Helper.runBlockCall), 1);
    rb_define_method(rb_cObject, "c_ractor_mutate", @ptrCast(&Helper.ractorMutate), 1);
    const alloc_cls = rb_define_class("ZRubyCAllocDirty", rb_cObject);
    rb_define_alloc_func(alloc_cls, &Helper.allocDirty);

    const res = try vm.evalString(mem,
        \\SHARED_FROZEN = "frozen_val".freeze
        \\a = c_buf_new_set_len
        \\b = c_modify_expand
        \\c = c_cat_reread
        \\d = +"hello"
        \\c_read_then_replace(d) { |s| s.replace("world") }
        \\e = +"hi!"
        \\seen = nil
        \\c_mutate_freeze(e) { |s| seen = s.dup }
        \\overflow_err = begin; c_set_len_overflow; :no_err; rescue ArgumentError; :arg_err; end
        \\f = c_direct_consumers
        \\frozen_ok = c_frozen_ptr_stability(SHARED_FROZEN)
        \\alloc_res = c_nested_alloc_flush(ZRubyCAllocDirty)
        \\blk_res = c_run_block_call([+"abc", +"def"])
        \\r1 = Ractor.new { [50.times.all? { c_frozen_ptr_stability(SHARED_FROZEN) }, c_ractor_mutate(+"aaa")] }
        \\r2 = Ractor.new { [50.times.all? { c_frozen_ptr_stability(SHARED_FROZEN) }, c_ractor_mutate(+"bbb")] }
        \\held = +"xyz"
        \\c_write_across_yield(held) { held.setbyte(2, 90) }
        \\filled = c_fill_with_set_len
        \\[a, b, c, d, seen, e, e.frozen?, e.ascii_only?, e.length, overflow_err, f, frozen_ok, alloc_res, blk_res, r1.value, r2.value, held, filled].inspect
    );
    try testing.expectEqualStrings(
        "[\"0123456789abcdefghijklmnopqrstuvwxyzABCD\", \"tail123\", \"foofoobar\", \"world\", \"Hi!\", \"é!\", true, false, 2, :arg_err, \"é\", true, \"Yef\", [\"Zbc\", \"Zef\"], [true, \"Raa\"], [true, \"Rbb\"], \"ABZ\", \"abcd\"]",
        res.cast(RString).slice(),
    );
}

test "RARRAY_CONST_PTR is aligned, roots element handles across GC, and stays coherent and Ractor-safe" {
    const testing = std.testing;
    const Process = @import("../process.zig").Process;

    const mem = testing.allocator;
    const proc = try Process.init(mem);
    defer proc.deinit(mem);
    const rt = proc.runtime();
    const vm = proc.vm;

    // 1. Non-arrays return null; empty arrays return a non-null 8-byte aligned pointer
    //    even when interleaved with 1-byte allocations that would misalign a []u8 alloc.
    try testing.expectEqual(@as(?[*]const usize, null), rb_rarray_const_ptr(Value.qnil.raw()));
    {
        const pad = try mem.alloc(u8, 1);
        defer mem.free(pad);
        const empty_ary = try RArray.init(rt, 0, rt.cArray);
        var empty_root = toC(rt, empty_ary);
        rb_gc_register_address(&empty_root);
        defer rb_gc_unregister_address(&empty_root);
        const empty_ptr = rb_rarray_const_ptr(empty_root) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(@as(usize, 0), @intFromPtr(empty_ptr) % @alignOf(usize));
    }

    // 2. Element handles stored inside the returned const VALUE * buffer survive moving GC
    //    even when only the array handle (not its element handles) is rooted.
    {
        var ary_root: usize = 0;
        rb_gc_register_address(&ary_root);
        defer rb_gc_unregister_address(&ary_root);

        {
            const scope = rt.newScope();
            defer scope.release();
            const a = scope.hold(RArray, try RArray.init(rt, 3, rt.cArray));
            const s0 = scope.holdRef(try rt.newString("alpha"));
            const s1 = scope.holdRef(try rt.newString("beta"));
            try a.ptr().push(rt, s0.get());
            try a.ptr().push(rt, s1.get());
            try a.ptr().push(rt, Value.fromInt(99));
            ary_root = toC(rt, a.get());
        }

        const p1 = rb_rarray_const_ptr(ary_root) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(@as(usize, 0), @intFromPtr(p1) % @alignOf(usize));
        try testing.expectEqual(@as(usize, Value.fromInt(99).raw()), p1[2]);

        // Repeated calls without mutation reuse the exact same buffer (no UAF on p1).
        const p2 = rb_rarray_const_ptr(ary_root) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(p1, p2);

        _ = try vm.evalString(mem, "GC.start; GC.start");

        // Element handles inside p1 must still be alive and relocated to the moved RStrings.
        try testing.expectEqualStrings("alpha", toVal(rt, p1[0]).cast(RString).slice());
        try testing.expectEqualStrings("beta", toVal(rt, p1[1]).cast(RString).slice());
        try testing.expectEqual(@as(usize, Value.fromInt(99).raw()), p1[2]);

        // In-place replacement updates the buffer in place without freeing p1.
        {
            const s_gamma = try rt.newString("gamma");
            const c_gamma = toC(rt, s_gamma);
            rb_ary_store(ary_root, 0, c_gamma);
        }
        const p3 = rb_rarray_const_ptr(ary_root) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(p1, p3);
        try testing.expectEqualStrings("gamma", toVal(rt, p3[0]).cast(RString).slice());

        // Mutate, then freeze: next RARRAY_CONST_PTR must reflect the post-mutation value
        // before locking in the frozen fast path.
        {
            const s_delta = try rt.newString("delta");
            const c_delta = toC(rt, s_delta);
            rb_ary_store(ary_root, 0, c_delta);
            _ = rb_obj_freeze(ary_root);
        }
        const p4 = rb_rarray_const_ptr(ary_root) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(p1, p4);
        try testing.expectEqualStrings("delta", toVal(rt, p4[0]).cast(RString).slice());
        const p5 = rb_rarray_const_ptr(ary_root) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(p4, p5);
    }

    // Collect after unregistering ary_root so any unreleased VALUE_BUF is caught by testing.allocator.
    _ = try vm.evalString(mem, "GC.start; GC.start");

    // 3. Nested arrays, cyclic arrays (a << a), resize, and clear.
    {
        var outer_root: usize = 0;
        var cyc_root: usize = 0;
        rb_gc_register_address(&outer_root);
        defer rb_gc_unregister_address(&outer_root);
        rb_gc_register_address(&cyc_root);
        defer rb_gc_unregister_address(&cyc_root);

        var inner_ptr: [*]const usize = undefined;
        var cyc_ptr: [*]const usize = undefined;
        {
            const scope = rt.newScope();
            defer scope.release();
            const leaf = scope.holdRef(try rt.newString("nested_leaf"));
            const inner = scope.hold(RArray, try RArray.init(rt, 1, rt.cArray));
            try inner.ptr().push(rt, leaf.get());
            const outer = scope.hold(RArray, try RArray.init(rt, 1, rt.cArray));
            try outer.ptr().push(rt, inner.get());

            const c_inner = toC(rt, inner.get());
            outer_root = toC(rt, outer.get());
            inner_ptr = rb_rarray_const_ptr(c_inner) orelse return error.TestUnexpectedResult;
            _ = rb_rarray_const_ptr(outer_root) orelse return error.TestUnexpectedResult;

            const cyc = scope.hold(RArray, try RArray.init(rt, 1, rt.cArray));
            try cyc.ptr().push(rt, cyc.get());
            cyc_root = toC(rt, cyc.get());
            cyc_ptr = rb_rarray_const_ptr(cyc_root) orelse return error.TestUnexpectedResult;
        }

        _ = try vm.evalString(mem, "GC.start; GC.start");

        // Transitive mark propagation kept both inner and leaf alive, and cyc did not loop.
        try testing.expectEqualStrings("nested_leaf", toVal(rt, inner_ptr[0]).cast(RString).slice());
        try testing.expectEqual(cyc_root, cyc_ptr[0]);

        // Resize (push) and clear.
        {
            const extra = try rt.newString("grown");
            _ = rb_ary_push(outer_root, toC(rt, extra));
        }
        const grown_ptr = rb_rarray_const_ptr(outer_root) orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings("grown", toVal(rt, grown_ptr[1]).cast(RString).slice());

        _ = rb_ary_clear(outer_root);
        const cleared_ptr = rb_rarray_const_ptr(outer_root) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(@as(usize, 0), @intFromPtr(cleared_ptr) % @alignOf(usize));
    }

    // 4. RData dmark -> rb_gc_mark(c_ary) must also mark & relocate nested, cyclic,
    //    and re-entrant RData -> VALUE_BUF -> RData -> VALUE_BUF graphs across repeated
    //    GCs (including multi-pass -Dgc-verify-barriers).
    {
        const Payload = struct {
            ary: usize,
            fn mark(ptr: ?*anyopaque) callconv(.c) void {
                const self: *@This() = @ptrCast(@alignCast(ptr.?));
                rb_gc_mark(self.ary);
            }
        };
        const dtype = CRbDataType{
            .wrap_struct_name = "RarrayConstPtrTestData",
            .function = .{ .dmark = Payload.mark },
        };

        var rdata_root: usize = 0;
        var rdata_b_handle: usize = 0;
        rb_gc_register_address(&rdata_root);
        defer rb_gc_unregister_address(&rdata_root);

        var payload = Payload{ .ary = 0 };
        var payload_b = Payload{ .ary = 0 };
        defer {
            if (rdata_root != 0) toVal(rt, rdata_root).cast(RData).data = null;
            if (rdata_b_handle != 0 and rt.shared.c_handles.isHandleSlot(rdata_b_handle)) {
                toVal(rt, rdata_b_handle).cast(RData).data = null;
            }
        }
        var inner_elem_ptr: [*]const usize = undefined;
        var grandchild_elem_ptr: [*]const usize = undefined;
        {
            var tmp_outer_root: usize = 0;
            var tmp_inner_root: usize = 0;
            var tmp_child_root: usize = 0;
            var tmp_grandchild_root: usize = 0;
            var tmp_rdata_b_root: usize = 0;
            rb_gc_register_address(&tmp_outer_root);
            defer rb_gc_unregister_address(&tmp_outer_root);
            rb_gc_register_address(&tmp_inner_root);
            defer rb_gc_unregister_address(&tmp_inner_root);
            rb_gc_register_address(&tmp_child_root);
            defer rb_gc_unregister_address(&tmp_child_root);
            rb_gc_register_address(&tmp_grandchild_root);
            defer rb_gc_unregister_address(&tmp_grandchild_root);
            rb_gc_register_address(&tmp_rdata_b_root);
            defer rb_gc_unregister_address(&tmp_rdata_b_root);

            const scope = rt.newScope();
            defer scope.release();

            // Inner RData -> child([grandchild([leaf2])]) to force re-entrant markAndVisitHandle
            // under -Dgc-verify-barriers when outer's VALUE_BUF visits rdata_b.
            const leaf2 = scope.holdRef(try rt.newString("via_reentrant_rdata"));
            const grandchild = scope.hold(RArray, try RArray.init(rt, 1, rt.cArray));
            try grandchild.ptr().push(rt, leaf2.get());
            const child = scope.hold(RArray, try RArray.init(rt, 1, rt.cArray));
            try child.ptr().push(rt, grandchild.get());
            tmp_grandchild_root = toC(rt, grandchild.get());
            tmp_child_root = toC(rt, child.get());
            grandchild_elem_ptr = rb_rarray_const_ptr(tmp_grandchild_root) orelse return error.TestUnexpectedResult;
            _ = rb_rarray_const_ptr(tmp_child_root) orelse return error.TestUnexpectedResult;
            payload_b.ary = tmp_child_root;
            tmp_rdata_b_root = rb_data_typed_object_wrap(0, &payload_b, &dtype);
            rdata_b_handle = tmp_rdata_b_root;

            const s = scope.holdRef(try rt.newString("via_rdata"));
            const inner = scope.hold(RArray, try RArray.init(rt, 2, rt.cArray));
            try inner.ptr().push(rt, s.get());
            try inner.ptr().push(rt, s.get()); // duplicate element (DAG)
            const outer = scope.hold(RArray, try RArray.init(rt, 3, rt.cArray));
            try outer.ptr().push(rt, inner.get());
            try outer.ptr().push(rt, toVal(rt, tmp_rdata_b_root));
            try outer.ptr().push(rt, outer.get()); // cycle

            tmp_inner_root = toC(rt, inner.get());
            tmp_outer_root = toC(rt, outer.get());
            inner_elem_ptr = rb_rarray_const_ptr(tmp_inner_root) orelse return error.TestUnexpectedResult;
            _ = rb_rarray_const_ptr(tmp_outer_root) orelse return error.TestUnexpectedResult;
            payload.ary = tmp_outer_root;
            rdata_root = rb_data_typed_object_wrap(0, &payload, &dtype);
        }

        // Only rdata_root is rooted now; outer, inner, rdata_b, child, grandchild, and
        // both leaves are kept alive solely through RData.dmark + VALUE_BUF traversal.
        _ = try vm.evalString(mem, "GC.start; GC.start");

        try testing.expectEqual(inner_elem_ptr[0], inner_elem_ptr[1]);
        try testing.expectEqualStrings("via_rdata", toVal(rt, inner_elem_ptr[0]).cast(RString).slice());
        try testing.expectEqualStrings("via_reentrant_rdata", toVal(rt, grandchild_elem_ptr[0]).cast(RString).slice());
    }

    // 5. Concurrent Ractors calling RARRAY_CONST_PTR on a shared frozen array see a
    //    stable, identical pointer with no UAF or data race.
    {
        const Helpers = struct {
            fn checkShared(_: usize, c_ary: usize) callconv(.c) usize {
                const first = rb_rarray_const_ptr(c_ary) orelse return hp.c_qfalse;
                if (@intFromPtr(first) % @alignOf(usize) != 0) return hp.c_qfalse;
                for (0..200) |_| {
                    const again = rb_rarray_const_ptr(c_ary) orelse return hp.c_qfalse;
                    if (again != first) return hp.c_qfalse;
                    if (rb_rstring_len(again[0]) != 2) return hp.c_qfalse;
                    if (rb_rstring_len(again[1]) != 2) return hp.c_qfalse;
                    if (rb_rstring_len(again[2]) != 2) return hp.c_qfalse;
                }
                return rb_uint2inum(@intFromPtr(first));
            }
        };

        const c_mod = rb_define_module("RarrayConstPtrRactorTest");
        rb_define_module_function(c_mod, "check_shared", @ptrCast(&Helpers.checkShared), 1);

        // Keep the shared array's handle slot alive across non-overlapping Ractor returns
        // under -Dgc-stress without pre-materializing FLAG_FROZEN_VALUE_BUF, so the
        // Ractors still race to materialize the buffer first.
        const shared_val = try vm.evalString(mem,
            \\module RarrayConstPtrRactorRunner
            \\  SHARED = Ractor.make_shareable(["r0", "r1", "r2"].freeze)
            \\  def self.run
            \\    r1 = Ractor.new { RarrayConstPtrRactorTest.check_shared(RarrayConstPtrRactorRunner::SHARED) }
            \\    r2 = Ractor.new { RarrayConstPtrRactorTest.check_shared(RarrayConstPtrRactorRunner::SHARED) }
            \\    p0 = RarrayConstPtrRactorTest.check_shared(SHARED)
            \\    p1 = r1.value
            \\    p2 = r2.value
            \\    p0 && p0 == p1 && p1 == p2
            \\  end
            \\end
            \\RarrayConstPtrRactorRunner::SHARED
        );
        var shared_root = toC(rt, shared_val);
        rb_gc_register_address(&shared_root);
        defer rb_gc_unregister_address(&shared_root);

        const res = try vm.evalString(mem, "RarrayConstPtrRactorRunner.run");
        try testing.expectEqual(Value.qtrue, res);
    }
}

test "rb_str_new_frozen, rb_obj_is_proc, rb_proc_arity and rb_proc_call" {
    const testing = std.testing;
    const Process = @import("../process.zig").Process;

    const Helper = struct {
        fn frozenCopy(recv: usize, str: usize) callconv(.c) usize {
            _ = recv;
            return rb_str_new_frozen(str);
        }

        fn isProc(recv: usize, obj: usize) callconv(.c) usize {
            _ = recv;
            return rb_obj_is_proc(obj);
        }

        fn procArity(recv: usize, proc: usize) callconv(.c) usize {
            _ = recv;
            return Value.fromInt(rb_proc_arity(proc)).raw();
        }

        fn procCall(recv: usize, proc: usize, args: usize) callconv(.c) usize {
            _ = recv;
            return rb_proc_call(proc, args);
        }

        fn notProcIsQfalse(recv: usize, obj: usize) callconv(.c) usize {
            _ = recv;
            return Value.fromBool(rb_obj_is_proc(obj) == hp.c_qfalse).raw();
        }
    };

    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    rb_define_method(rb_cObject, "c_frozen_copy", @ptrCast(&Helper.frozenCopy), 1);
    rb_define_method(rb_cObject, "c_is_proc", @ptrCast(&Helper.isProc), 1);
    rb_define_method(rb_cObject, "c_proc_arity", @ptrCast(&Helper.procArity), 1);
    rb_define_method(rb_cObject, "c_proc_call", @ptrCast(&Helper.procCall), 2);
    rb_define_method(rb_cObject, "c_not_proc_is_qfalse", @ptrCast(&Helper.notProcIsQfalse), 1);

    const res = try vm.evalString(mem,
        \\s = +"abc"
        \\copy = c_frozen_copy(s)
        \\frozen = "kept".freeze
        \\class MyStr < String; end
        \\sub_copy = c_frozen_copy(MyStr.new("sub"))
        \\errors = [-> { c_proc_call(-> {}, 1) }, -> { c_proc_call(method(:puts), []) }, -> { c_proc_arity(:x) }].map do |f|
        \\  f.call
        \\rescue TypeError => e
        \\  e.message
        \\end
        \\[
        \\  copy, copy.frozen?, copy.equal?(s), s.frozen?, c_frozen_copy(frozen).equal?(frozen),
        \\  sub_copy.class, sub_copy.frozen?,
        \\  c_is_proc(-> {}), c_is_proc(proc {}), c_is_proc(method(:puts)), c_is_proc(nil), c_not_proc_is_qfalse(nil),
        \\  c_proc_arity(->(a, b) {}), c_proc_arity(proc { |*a| }), c_proc_arity(->(a, b = 1) {}),
        \\  c_proc_call(->(a, b) { a + b }, [1, 2]), errors,
        \\].inspect
    );
    try testing.expectEqualStrings(
        "[\"abc\", true, false, false, true, MyStr, true, true, true, false, false, true, 2, -1, -2, 3, " ++
            "[\"rb_proc_call: args must be an Array\", \"wrong argument type Method (expected proc)\", \"wrong argument type Symbol (expected proc)\"]]",
        res.cast(RString).slice(),
    );
}

test "C methods with 6 to 15 parameters get every argument in its place" {
    const testing = std.testing;
    const Process = @import("../process.zig").Process;

    const Helper = struct {
        fn six(recv: usize, a: usize, b: usize, c: usize, d: usize, e: usize, f: usize) callconv(.c) usize {
            _ = recv;
            const args = [_]usize{ a, b, c, d, e, f };
            return rb_ary_new_from_values(args.len, &args);
        }

        fn fifteen(
            recv: usize,
            a1: usize,
            a2: usize,
            a3: usize,
            a4: usize,
            a5: usize,
            a6: usize,
            a7: usize,
            a8: usize,
            a9: usize,
            a10: usize,
            a11: usize,
            a12: usize,
            a13: usize,
            a14: usize,
            a15: usize,
        ) callconv(.c) usize {
            _ = recv;
            const args = [_]usize{ a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14, a15 };
            return rb_ary_new_from_values(args.len, &args);
        }

        fn defineSixteen(recv: usize) callconv(.c) usize {
            rb_define_method(rb_cObject, "c_sixteen", @ptrCast(&six), 16);
            return recv;
        }
    };

    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    rb_define_method(rb_cObject, "c_six", @ptrCast(&Helper.six), 6);
    rb_define_method(rb_cObject, "c_fifteen", @ptrCast(&Helper.fifteen), 15);
    rb_define_method(rb_cObject, "c_define_sixteen", @ptrCast(&Helper.defineSixteen), 0);

    const res = try vm.evalString(mem,
        \\six = c_six(1, "two", :three, 4.0, nil, [6])
        \\fifteen = c_fifteen(*(1..15).to_a)
        \\too_many = begin
        \\  c_define_sixteen
        \\  :defined
        \\rescue ArgumentError => e
        \\  e.message
        \\end
        \\[six, fifteen == (1..15).to_a, too_many, respond_to?(:c_sixteen)].inspect
    );
    try testing.expectEqualStrings(
        "[[1, \"two\", :three, 4.0, nil, [6]], true, \"arity out of range: 16 for -2..15\", false]",
        res.cast(RString).slice(),
    );
}
