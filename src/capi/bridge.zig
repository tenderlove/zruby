const std = @import("std");
const runtime = @import("../runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("../value.zig").Value;
const object = @import("../object.zig");
const ObjectHeader = object.ObjectHeader;
const RString = @import("../string.zig").RString;
const RArray = @import("../array.zig").RArray;
const hash_mod = @import("../hash.zig");
const RHash = hash_mod.RHash;
const RClass = @import("../class.zig").RClass;
const RNumeric = @import("../numeric.zig").RNumeric;
const RFloat = @import("../numeric.zig").RFloat;
const RException = @import("../exception.zig").RException;
const RMethod = @import("../method.zig").RMethod;
const RMethodDef = @import("../method.zig").RMethodDef;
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

pub fn setMarkPool(pool: ?*HandlePool) void {
    mark_pool.store(pool, .release);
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

extern fn zruby_call_c_func(
    func_ptr: *const anyopaque,
    arity: c_int,
    argc: c_int,
    recv: usize,
    argv: ?[*]const usize,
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

inline fn toVal(rt: *Runtime, c_val: usize) Value {
    return rt.shared.c_handles.toValue(c_val);
}

inline fn toC(rt: *Runtime, val: Value) usize {
    std.debug.assert(!val.isStackBlock());
    return rt.shared.c_handles.toCValue(rt, val) catch raiseErr(rt, error.OutOfMemory);
}

inline fn toGlobalC(rt: *Runtime, val: Value) usize {
    std.debug.assert(!val.isStackBlock());
    return rt.shared.c_handles.toGlobalCValue(rt, val) catch raiseErr(rt, error.OutOfMemory);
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
pub export var rb_cTime: usize = 0;
pub export var rb_cEncoding: usize = 0;

pub export var rb_mKernel: usize = 0;
pub export var rb_mComparable: usize = 0;
pub export var rb_mEnumerable: usize = 0;
pub export var rb_mErrno: usize = 0;
pub export var rb_mWaitReadable: usize = 0;
pub export var rb_mWaitWritable: usize = 0;
pub export var ruby_verbose: usize = Value.qfalse.raw();

pub export var rb_eException: usize = 0;
pub export var rb_eStandardError: usize = 0;
pub export var rb_eRuntimeError: usize = 0;
pub export var rb_eTypeError: usize = 0;
pub export var rb_eArgError: usize = 0;
pub export var rb_eIndexError: usize = 0;
pub export var rb_eKeyError: usize = 0;
pub export var rb_eRangeError: usize = 0;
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

pub export var rb_rs: usize = Value.qnil.raw();
pub export var rb_default_rs: usize = Value.qnil.raw();
pub export var rb_output_rs: usize = Value.qnil.raw();
pub export var rb_output_fs: usize = Value.qnil.raw();

pub fn initGlobals(rt: *Runtime) !void {
    setActiveRuntime(rt);
    setMarkPool(&rt.shared.c_handles);

    const makeGlobal = struct {
        fn call(r: *Runtime, v: Value) !usize {
            if (!v.isHeapObject()) return v.raw();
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
    rb_cTime = try makeGlobal(rt, topConst(rt, "Time", rt.cObject));
    rb_cEncoding = try makeGlobal(rt, rt.cEncoding);

    rb_mKernel = try makeGlobal(rt, rt.mKernel);
    rb_mComparable = try makeGlobal(rt, topConst(rt, "Comparable", rt.mKernel));
    rb_mEnumerable = try makeGlobal(rt, topConst(rt, "Enumerable", rt.mKernel));
    rb_mErrno = try makeGlobal(rt, rt.mErrno);
    rb_mWaitReadable = try makeGlobal(rt, rt.cIO.cast(RClass).constGet(try rt.intern("WaitReadable")) orelse rt.mKernel);
    rb_mWaitWritable = try makeGlobal(rt, rt.cIO.cast(RClass).constGet(try rt.intern("WaitWritable")) orelse rt.mKernel);

    rb_eException = try makeGlobal(rt, rt.cException);
    rb_eStandardError = try makeGlobal(rt, rt.eStandardError);
    rb_eRuntimeError = try makeGlobal(rt, rt.eRuntimeError);
    rb_eTypeError = try makeGlobal(rt, rt.eTypeError);
    rb_eArgError = try makeGlobal(rt, rt.eArgumentError);
    rb_eIndexError = try makeGlobal(rt, rt.eIndexError);
    rb_eKeyError = try makeGlobal(rt, topConst(rt, "KeyError", rt.eIndexError));
    rb_eRangeError = try makeGlobal(rt, rt.eRangeError);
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
        .@"$\\" => &rb_output_rs,
        .@"$," => &rb_output_fs,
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
    defer rt.shared.c_handles.syncStringPtrs();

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

    if (def._arity == -2) {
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
        @ptrFromInt(def.code.func),
        def._arity,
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
    const rt = getActiveRuntime();
    const obj = toVal(rt, c_obj);
    if (!obj.isData()) return 0;
    const d = obj.cast(RData);
    if (!d.isCExt()) return 0;
    return rb_typeddata_inherited_p(d.cDataType(), data_type);
}

pub export fn rb_check_typeddata(c_obj: usize, data_type: ?*const CRbDataType) callconv(.c) ?*anyopaque {
    const rt = getActiveRuntime();
    const obj = toVal(rt, c_obj);
    const expected = if (data_type) |dt| std.mem.span(dt.wrap_struct_name) else "Data";
    if (!obj.isData()) {
        raiseErr(rt, rt.raisef(rt.eTypeError, "wrong argument type {s} (expected {s})", .{ rt.nameOfClassOf(obj), expected }));
    }
    const d = obj.cast(RData);
    if (!d.isCExt() or rb_typeddata_inherited_p(d.cDataType(), data_type) == 0) {
        const actual = if (d.isCExt()) std.mem.span(d.cDataType().wrap_struct_name) else rt.nameOfClassOf(obj);
        raiseErr(rt, rt.raisef(rt.eTypeError, "wrong argument type {s} (expected {s})", .{ actual, expected }));
    }
    return d.data;
}

pub export fn rb_data_object_ptr_ref(c_obj: usize) callconv(.c) *?*anyopaque {
    const rt = getActiveRuntime();
    const obj = toVal(rt, c_obj);
    if (!obj.isData()) {
        raiseErr(rt, rt.raisef(rt.eTypeError, "wrong argument type {s} (expected Data)", .{rt.nameOfClassOf(obj)}));
    }
    return &obj.cast(RData).data;
}

pub export fn rb_fl_test_raw(c_obj: usize, flags: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const obj = toVal(rt, c_obj);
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
    const rt = getActiveRuntime();
    return if (toVal(rt, c_obj).isFrozen()) 1 else 0;
}

pub export fn rb_obj_freeze(c_obj: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    unwrapVoid(rt, object.freeze(rt, toVal(rt, c_obj)));
    return c_obj;
}

pub export fn rb_check_frozen(c_obj: usize) callconv(.c) void {
    const rt = getActiveRuntime();
    const v = toVal(rt, c_obj);
    if (v.isFrozen()) raiseErr(rt, rt.raiseFrozen(v));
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

pub export fn rb_gc_mark(c_val: usize) callconv(.c) void {
    const pool = if (active_rt) |rt| &rt.shared.c_handles else mark_pool.load(.acquire) orelse return;
    const slot = pool.getSlot(c_val) orelse return;
    slot.slot_flags |= hp.FLAG_MARKED;
    if (current_mark_visit) |visit| {
        if (slot.value.isHeapObject()) {
            visit(current_mark_ctx.?, &slot.value);
        }
    }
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

    const c_klass = try rt.shared.c_handles.toCValue(rt, klass);
    var out_c_val: usize = 0;
    const raised = zruby_call_c_func(@ptrCast(func), 0, 0, c_klass, null, &out_c_val);
    if (raised != 0) return error.RubyException;
    return rt.shared.c_handles.toValue(out_c_val);
}

pub fn callCInit(init_fn: *const fn () callconv(.c) void) Error!void {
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
    const klass = toVal(rt, c_klass);
    const sym = Value.fromSymbolId(rt.intern(std.mem.span(name)) catch |err| raiseErr(rt, err));
    if (read != 0) _ = unwrap(rt, rt.callRuby(klass, "attr_reader", &.{sym}));
    if (write != 0) _ = unwrap(rt, rt.callRuby(klass, "attr_writer", &.{sym}));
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
    const sym = Value.fromSymbolId(sym_id);
    return toC(rt, unwrap(rt, rt.callRuby(klass, "const_get", &.{sym})));
}

pub export fn rb_const_get_at(c_klass: usize, id: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const klass = toVal(rt, c_klass);
    const sym_id = cIdToSymId(rt, id);
    if (klass.cast(RClass).constLookupEntry(sym_id)) |entry| {
        if (entry.value != Value.absent and !entry.deprecated) return toC(rt, entry.value);
    }
    const sym = Value.fromSymbolId(sym_id);
    return toC(rt, unwrap(rt, rt.callRuby(klass, "const_get", &.{ sym, Value.qfalse })));
}

pub export fn rb_const_set(c_klass: usize, id: usize, c_val: usize) callconv(.c) void {
    const rt = getActiveRuntime();
    const klass = toVal(rt, c_klass);
    const val = toVal(rt, c_val);
    const sym_id = cIdToSymId(rt, id);
    unwrapVoid(rt, rt.constSet(klass, sym_id, val));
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
        const key = Value.fromSymbolId(sym_id);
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
            if (pair.key.isSymbol()) {
                const k_id = pair.key.toSymbolId();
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
    return 0;
}

// ============================================================================
// Method Dispatch & Control Flow
// ============================================================================

pub export fn zruby_funcallv(c_recv: usize, mid: usize, argc: c_int, argv: ?[*]const usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const recv = toVal(rt, c_recv);
    const sym_id = cIdToSymId(rt, mid);

    const uargc: usize = if (argc <= 0) 0 else @intCast(argc);
    var args_buf: [16]Value = undefined;
    var args_heap: ?[]Value = null;
    defer if (args_heap) |h| rt.mem.free(h);

    const args: []Value = if (uargc <= 16)
        args_buf[0..uargc]
    else blk: {
        const h = rt.mem.alloc(Value, uargc) catch raiseErr(rt, error.OutOfMemory);
        args_heap = h;
        break :blk h;
    };

    if (argv) |a| {
        for (0..uargc) |i| {
            args[i] = toVal(rt, a[i]);
        }
    }

    const res = unwrap(rt, rt.funcall(recv, sym_id, args));
    return toC(rt, res);
}

pub export fn zruby_funcallv_kw(c_recv: usize, mid: usize, argc: c_int, argv: ?[*]const usize, _: c_int) callconv(.c) usize {
    return zruby_funcallv(c_recv, mid, argc, argv);
}

pub export fn rb_check_funcall(c_recv: usize, mid: usize, argc: c_int, argv: ?[*]const usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const recv = toVal(rt, c_recv);
    const sym_id = cIdToSymId(rt, mid);
    if (rt.findMethod(recv, sym_id) == null) return Value.qundef.raw();
    return zruby_funcallv(c_recv, mid, argc, argv);
}

pub export fn rb_call_super(argc: c_int, argv: ?[*]const usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const cur_method = rt.vm.cextMethod();
    if (!cur_method.isHeapObject() or cur_method.header().bits.layout != .method) {
        raiseErr(rt, rt.raiseSuperOutsideMethod());
    }
    const recv = rt.vm.cextSelf();
    const blk = rt.vm.cextBlock();
    const m = cur_method.cast(RMethod);
    const start = rt.superStartInChain(rt.classOf(recv), cur_method) orelse raiseErr(rt, rt.raiseNoSuperMethod(recv, m.name));
    const super_entry = rt.findInstanceMethod(start, m.name) orelse raiseErr(rt, rt.raiseNoSuperMethod(recv, m.name));

    const uargc: usize = if (argc <= 0) 0 else @intCast(argc);
    var args_buf: [16]Value = undefined;
    for (0..uargc) |i| {
        args_buf[i] = toVal(rt, argv.?[i]);
    }
    const res = unwrap(rt, rt.dispatchEntryWithBlock(super_entry, m.name, recv, args_buf[0..uargc], blk));
    return toC(rt, res);
}

pub export fn rb_call_super_kw(argc: c_int, argv: ?[*]const usize, _: c_int) callconv(.c) usize {
    return rb_call_super(argc, argv);
}

pub export fn rb_class_new_instance(argc: c_int, argv: ?[*]const usize, c_klass: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const klass = toVal(rt, c_klass);
    const scope = rt.newScope();
    defer scope.release();
    const held_cls = scope.holdRef(klass);
    const obj = scope.holdRef(unwrap(rt, RClass.classAllocate(rt, held_cls.get())));

    const uargc: usize = if (argc <= 0) 0 else @intCast(argc);
    var args_buf: [16]Value = undefined;
    if (argv) |a| {
        for (0..uargc) |i| args_buf[i] = toVal(rt, a[i]);
    }
    const blk = rt.vm.cextBlock();
    _ = unwrap(rt, rt.dispatchWithBlock(.initialize, obj.get(), args_buf[0..uargc], blk));
    return toC(rt, obj.get());
}

pub export fn rb_class_new_instance_kw(argc: c_int, argv: ?[*]const usize, c_klass: usize, _: c_int) callconv(.c) usize {
    return rb_class_new_instance(argc, argv, c_klass);
}

pub export fn rb_obj_alloc(c_klass: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const klass = toVal(rt, c_klass);
    const obj = unwrap(rt, RClass.classAllocate(rt, klass));
    return toC(rt, obj);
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
    const un: usize = if (n <= 0) 0 else @intCast(n);
    var args_buf: [16]Value = undefined;
    if (argv) |a| {
        for (0..un) |i| args_buf[i] = toVal(rt, a[i]);
    }
    const res = unwrap(rt, rt.vm.callBlock(blk, args_buf[0..un]));
    return toC(rt, res);
}

pub export fn rb_yield_splat(c_values: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const blk = rt.vm.cextBlock();
    if (blk.isNil() or blk == Value.absent) {
        raiseErr(rt, rt.raiseWith(rt.eLocalJumpError, "no block given (yield)"));
    }
    const ary = toVal(rt, c_values);
    if (!ary.isArray()) return rb_yield(c_values);
    const res = unwrap(rt, rt.vm.callBlock(blk, ary.cast(RArray).slice()));
    return toC(rt, res);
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
    const obj = toVal(rt, c_obj);
    const meth = toVal(rt, c_meth);
    const uargc: usize = if (argc <= 0) 0 else @intCast(argc);
    var args_buf: [17]Value = undefined;
    args_buf[0] = meth;
    if (argv) |a| {
        for (0..uargc) |i| args_buf[i + 1] = toVal(rt, a[i]);
    }
    const res = unwrap(rt, rt.callRuby(obj, "to_enum", args_buf[0 .. uargc + 1]));
    return toC(rt, res);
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
    const str = toVal(rt, c_str);
    return toC(rt, unwrap(rt, rt.dupString(str)));
}

pub export fn rb_str_subseq(c_str: usize, beg_in: c_long, len_in: c_long) callconv(.c) usize {
    const rt = getActiveRuntime();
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
    unwrapVoid(rt, RString.modify(rt, toVal(rt, c_str)));
}

pub export fn rb_str_modify_expand(c_str: usize, expand: c_long) callconv(.c) void {
    const rt = getActiveRuntime();
    if (expand < 0) raiseErr(rt, rt.raiseWith(rt.eArgumentError, "negative expanding string size"));
    unwrapVoid(rt, RString.modifyExpand(rt, toVal(rt, c_str), @intCast(expand)));
}

pub export fn rb_str_resize(c_str: usize, len: c_long) callconv(.c) usize {
    const rt = getActiveRuntime();
    if (len < 0) raiseErr(rt, rt.raiseWith(rt.eArgumentError, "negative string size (or size too big)"));
    unwrapVoid(rt, RString.resize(rt, toVal(rt, c_str), @intCast(len)));
    return c_str;
}

pub export fn rb_str_set_len(c_str: usize, len: c_long) callconv(.c) void {
    const rt = getActiveRuntime();
    if (len < 0) raiseErr(rt, rt.raiseWith(rt.eArgumentError, "negative string size (or size too big)"));
    const ulen: usize = @intCast(len);
    const val = toVal(rt, c_str);
    rt.shared.c_handles.flushStringPtr(c_str, val, ulen);
    unwrapVoid(rt, RString.setLen(rt, val, ulen));
}

pub export fn rb_str_capacity(c_str: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const rstr = toVal(rt, c_str).cast(RString);
    if (rstr.isEvacuated()) {
        const ext_v: Value = @fromBackingInt(@intCast(rstr.len));
        return ext_v.cast(RString).capa;
    }
    return rstr.capa;
}

pub export fn rb_str_equal(c_str1: usize, c_str2: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_str1), "==", &.{toVal(rt, c_str2)})));
}

pub export fn rb_str_cmp(c_str1: usize, c_str2: usize) callconv(.c) c_int {
    const rt = getActiveRuntime();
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

pub export fn rb_str_locktmp(_: usize) callconv(.c) void {}
pub export fn rb_str_unlocktmp(_: usize) callconv(.c) void {}

pub export fn rb_rstring_ptr(c_val: usize) callconv(.c) ?[*]u8 {
    const rt = getActiveRuntime();
    const val = toVal(rt, c_val);
    if (!val.isString()) return null;
    return rt.shared.c_handles.rstringPtr(c_val, val) catch raiseErr(rt, error.OutOfMemory);
}

pub export fn rb_rstring_len(c_val: usize) callconv(.c) c_long {
    const rt = getActiveRuntime();
    const val = toVal(rt, c_val);
    if (!val.isString()) return 0;
    return @intCast(val.cast(RString).byteLen());
}

pub export fn rb_string_value(ptr: *usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const val = toVal(rt, ptr.*);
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
    const val = toVal(rt, c_val);
    const slice = val.cast(RString).slice();
    if (std.mem.indexOfScalar(u8, slice, 0) != null) {
        raiseErr(rt, rt.raiseWith(rt.eArgumentError, "string contains null byte"));
    }
    const cstr = (rt.shared.c_handles.setSlotCStr(c_val, slice) catch raiseErr(rt, error.OutOfMemory)) orelse return null;
    return @constCast(cstr);
}

pub export fn rb_String(c_val: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const val = toVal(rt, c_val);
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
    const rt = getActiveRuntime();
    const val = toVal(rt, c_val);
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
            else => @intCast(hp.RUBY_T_OBJECT),
        };
    }
    return @intCast(hp.RUBY_T_NONE);
}

pub export fn rb_check_type(c_val: usize, expected_type: c_int) callconv(.c) void {
    const rt = getActiveRuntime();
    if (rb_type(c_val) != expected_type) {
        const val = toVal(rt, c_val);
        raiseErr(rt, rt.raisef(rt.eTypeError, "wrong argument type {s}", .{rt.nameOfClassOf(val)}));
    }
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

inline fn cBool(b: bool) usize {
    return if (b) Value.qtrue.raw() else 0;
}

pub export fn rb_obj_is_kind_of(c_obj: usize, c_klass: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    return cBool(rt.isKindOf(toVal(rt, c_obj), toVal(rt, c_klass)));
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
    rt.checkGlobalAccess(id) catch |err| raiseErr(rt, err);
    unwrapVoid(rt, rt.globalSet(id, held.get()));
    return c_val;
}

pub export fn rb_lastline_get() callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, rt.globalGet(.@"$_"));
}

pub export fn rb_lastline_set(c_val: usize) callconv(.c) void {
    const rt = getActiveRuntime();
    const val = toVal(rt, c_val);
    const scope = rt.newScope();
    defer scope.release();
    const held = scope.holdRef(val);
    unwrapVoid(rt, rt.globalSet(.@"$_", held.get()));
}

pub export fn rb_backref_get() callconv(.c) usize {
    const rt = getActiveRuntime();
    return toC(rt, rt.backref());
}

pub export fn rb_backref_set(c_val: usize) callconv(.c) void {
    const rt = getActiveRuntime();
    _ = unwrap(rt, rt.setBackref(toVal(rt, c_val)));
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

pub export fn rb_intern2(name: [*]const u8, len: c_long) callconv(.c) usize {
    const rt = getActiveRuntime();
    const sym_id = rt.intern(name[0..@intCast(len)]) catch |err| raiseErr(rt, err);
    return symIdToCId(rt, sym_id);
}

pub export fn rb_intern_str(c_str: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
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
    return rb_id2str(rb_sym2id(c_sym));
}

pub export fn rb_id2sym(id: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const sym_id = cIdToSymId(rt, id);
    return Value.fromSymbolId(sym_id).raw();
}

pub export fn rb_sym2id(c_sym: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const val = Value.fromRaw(c_sym);
    if (val.isSymbol()) return symIdToCId(rt, val.toSymbolId());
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
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_str), "to_i", &.{Value.fromInt(if (base == 0) 10 else base)})));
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
    const rt = getActiveRuntime();
    const ary = toVal(rt, c_ary);
    const val = ary.cast(RArray).get(offset) catch Value.qnil;
    return toC(rt, val);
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
    toVal(rt, c_ary).cast(RArray).clear();
    return c_ary;
}

pub export fn rb_rarray_len(c_ary: usize) callconv(.c) c_long {
    const rt = getActiveRuntime();
    const ary = toVal(rt, c_ary);
    if (!ary.isArray()) return 0;
    return @intCast(ary.cast(RArray).len());
}

pub export fn rb_rarray_const_ptr(c_ary: usize) callconv(.c) ?[*]const usize {
    const rt = getActiveRuntime();
    const ary = toVal(rt, c_ary);
    if (!ary.isArray()) return null;
    const items = ary.cast(RArray).slice();
    const byte_len = items.len * @sizeOf(usize);
    const buf = rt.shared.c_handles.allocator.alloc(u8, byte_len + 1) catch return null;
    const out: [*]usize = @ptrCast(@alignCast(buf.ptr));
    for (items, 0..) |v, i| {
        out[i] = toC(rt, v);
    }
    buf[byte_len] = 0;
    if (!rt.shared.c_handles.attachOwnedBuf(c_ary, buf, byte_len)) {
        rt.shared.c_handles.allocator.free(buf);
        return null;
    }
    return out;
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
        const k = toVal(rt, ptr[i]);
        const v = toVal(rt, ptr[i + 1]);
        _ = unwrap(rt, RHash.hashAset(rt, h.get(), k, v));
    }
}

pub const RbHashUpdateFunc = *const fn (usize, usize, usize) callconv(.c) usize;

pub export fn rb_hash_update_by(c_hash1: usize, c_hash2: usize, func: ?RbHashUpdateFunc) callconv(.c) usize {
    const rt = getActiveRuntime();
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
        const k = scope.holdRef(pair.key);
        var val = pair.value;
        if (func) |cb| {
            const v_new = scope.holdRef(val);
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
    const h = toVal(rt, c_hash);
    const k = toVal(rt, c_key);
    return toC(rt, unwrap(rt, RHash.aref(rt, h, k)));
}

pub export fn rb_hash_aset(c_hash: usize, c_key: usize, c_val: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const h = toVal(rt, c_hash);
    const k = toVal(rt, c_key);
    const v = toVal(rt, c_val);
    return toC(rt, unwrap(rt, RHash.hashAset(rt, h, k, v)));
}

pub export fn rb_hash_delete(c_hash: usize, c_key: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const h = toVal(rt, c_hash);
    const k = toVal(rt, c_key);
    const deleted = h.cast(RHash).delete(rt, k) catch |err| raiseErr(rt, err);
    return toC(rt, deleted orelse Value.qnil);
}

pub export fn rb_hash_lookup2(c_hash: usize, c_key: usize, c_def: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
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
    const rt = getActiveRuntime();
    const h = toVal(rt, c_hash);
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
    const str = toVal(rt, c_str);
    if (!str.isString()) return 0;
    return @backingInt(str.coderange());
}

pub export fn rb_enc_str_asciionly_p(c_str: usize) callconv(.c) c_int {
    const rt = getActiveRuntime();
    const str = toVal(rt, c_str);
    if (!str.isString()) return 0;
    return if (str.asciiOnly()) 1 else 0;
}

pub export fn rb_enc_get(c_obj: usize) callconv(.c) *const anyopaque {
    const rt = getActiveRuntime();
    const obj = toVal(rt, c_obj);
    if (obj.isString()) return encPtrOf(obj.encodingIndex().index());
    if (obj.isSymbol()) return encPtrOf(rt.symbolEncoding(obj.toSymbolId()).index());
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
    const enc = encoding.check(rt, toVal(rt, c_str1), toVal(rt, c_str2)) catch |err| raiseErr(rt, err);
    return encPtrOf(enc.index());
}

pub export fn rb_enc_compatible(c_str1: usize, c_str2: usize) callconv(.c) ?*const anyopaque {
    const rt = getActiveRuntime();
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
        const h = opthash.cast(RHash);
        const sym_mode = Value.fromSymbolId(rt.intern("mode") catch |err| raiseErr(rt, err));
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
        const h = opthash.cast(RHash);
        const sym_binmode = Value.fromSymbolId(rt.intern("binmode") catch |err| raiseErr(rt, err));
        const sym_textmode = Value.fromSymbolId(rt.intern("textmode") catch |err| raiseErr(rt, err));
        const sym_encoding = Value.fromSymbolId(rt.intern("encoding") catch |err| raiseErr(rt, err));
        const sym_ext = Value.fromSymbolId(rt.intern("external_encoding") catch |err| raiseErr(rt, err));
        const sym_int = Value.fromSymbolId(rt.intern("internal_encoding") catch |err| raiseErr(rt, err));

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
    const fs = rt.globalGet(.@"$,");
    const rs = rt.globalGet(.@"$\\");
    const held_fs = scope.holdRef(fs);
    const held_rs = scope.holdRef(rs);

    if (argc <= 0) {
        const last = rt.globalGet(.@"$_");
        _ = unwrap(rt, rt.dispatch(.write, held_out.get(), &.{last}));
    } else {
        const uargc: usize = @intCast(argc);
        for (0..uargc) |i| {
            if (i > 0 and !held_fs.get().isNil()) {
                _ = unwrap(rt, rt.dispatch(.write, held_out.get(), &.{held_fs.get()}));
            }
            _ = unwrap(rt, rt.dispatch(.write, held_out.get(), &.{toVal(rt, argv.?[i])}));
        }
    }
    if (!held_rs.get().isNil()) {
        _ = unwrap(rt, rt.dispatch(.write, held_out.get(), &.{held_rs.get()}));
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

    const uargc: usize = @intCast(argc);
    var args_buf: [16]Value = undefined;
    for (0..uargc) |i| args_buf[i] = toVal(rt, argv.?[i]);
    const formatted = unwrap(rt, rt.callRuby(rt.mKernel, "sprintf", args_buf[0..uargc]));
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
        if (!rio.autoclose) rt.heap.registerFinalizer(toVal(rt, c_io));
        const r2 = toVal(rt, c_io).cast(RIO);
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
    const scope = rt.newScope();
    defer scope.release();
    const obj = scope.holdRef(toVal(rt, c_obj));
    const n: usize = if (argc <= 0) 0 else @intCast(argc);
    var stack_buf: [16]Value = undefined;
    const args: []Value = if (n <= stack_buf.len)
        stack_buf[0..n]
    else
        rt.mem.alloc(Value, n) catch |err| raiseErr(rt, err);
    defer if (n > stack_buf.len) rt.mem.free(args);
    if (argv) |av| {
        for (0..n) |i| args[i] = toVal(rt, av[i]);
    }
    _ = unwrap(rt, rt.dispatch(.initialize, obj.get(), args));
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
    var cur = rt.cObject;
    var it = std.mem.splitSequence(u8, path, "::");
    while (it.next()) |seg| {
        if (seg.len == 0) continue;
        const id = rt.intern(seg) catch |err| raiseErr(rt, err);
        cur = cur.cast(RClass).constGet(id) orelse
            raiseErr(rt, rt.raisef(rt.eArgumentError, "undefined class/module {s}", .{path}));
    }
    return toC(rt, cur);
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
    const sym = Value.fromSymbolId(cIdToSymId(rt, id_val));
    if (read != 0) _ = unwrap(rt, rt.callRuby(klass.get(), "attr_reader", &.{sym}));
    if (write != 0) _ = unwrap(rt, rt.callRuby(klass.get(), "attr_writer", &.{sym}));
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

pub export fn rb_str_new4(c_str: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const v = toVal(rt, c_str);
    if (v.isString() and v.isFrozen()) return c_str;
    const scope = rt.newScope();
    defer scope.release();
    const dup = scope.holdRef(unwrap(rt, RString.initFrom(rt, v, rt.cString)));
    unwrapVoid(rt, object.freeze(rt, dup.get()));
    return toC(rt, dup.get());
}

pub export fn rb_str_drop_bytes(c_str: usize, len: c_long) callconv(.c) usize {
    if (len <= 0) return c_str;
    const rt = getActiveRuntime();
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
    var klass: Value = Value.absent;

    fn ensureClass(rt: *Runtime) Error!Value {
        if (klass != Value.absent) return klass;
        const c = try rt.defineClass("ZRubyCBlockTarget", rt.cObject);
        try rt.defineFrozenMethod(c, "call", callTrampoline);
        klass = c;
        return c;
    }

    fn callTrampoline(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        const pair = recv.cast(RArray).slice();
        const fn_bytes = pair[0].cast(RString).slice();
        const func_addr = std.mem.readInt(usize, fn_bytes[0..@sizeOf(usize)], .little);
        const proc: BlockCallFunc = @ptrFromInt(func_addr);
        const data2 = toC(rt, pair[1]);

        var c_args: [16]usize = undefined;
        const n = @min(args.len, c_args.len);
        for (0..n) |i| c_args[i] = toC(rt, args[i]);
        const yielded = if (n > 0) c_args[0] else Value.qnil.raw();
        const res = proc(yielded, data2, @intCast(n), if (n > 0) &c_args else null, Value.qnil.raw());
        return toVal(rt, res);
    }
};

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

    const recv = scope.holdRef(toVal(rt, c_obj));
    const uargc: usize = if (argc > 0) @intCast(argc) else 0;
    const zargs = rt.mem.alloc(Value, uargc) catch raiseErr(rt, error.OutOfMemory);
    defer rt.mem.free(zargs);
    for (0..uargc) |i| zargs[i] = toVal(rt, argv.?[i]);

    const blk = if (proc) |p| blk: {
        const cls = unwrap(rt, CBlockTarget.ensureClass(rt));
        var fn_buf: [@sizeOf(usize)]u8 = undefined;
        std.mem.writeInt(usize, &fn_buf, @intFromPtr(p), .little);
        const fn_str = scope.holdRef(unwrap(rt, rt.newString(&fn_buf)));
        const d2 = scope.holdRef(toVal(rt, data2));
        const pair = scope.holdRef(unwrap(rt, RArray.init(rt, 2, cls)));
        pair.get().cast(RArray).pushPresized(rt.heap, fn_str.get());
        pair.get().cast(RArray).pushPresized(rt.heap, d2.get());
        const m_obj = scope.holdRef(unwrap(rt, rt.callRuby(pair.get(), "method", &.{Value.fromSymbolId(unwrapIntern(rt, "call"))})));
        break :blk unwrap(rt, rt.callRuby(m_obj.get(), "to_proc", &.{}));
    } else rt.vm.cextBlock();

    const id: SymbolId = @enumFromInt(@as(u32, @intCast(mid)));
    return toC(rt, unwrap(rt, rt.dispatchWithBlock(id, recv.get(), zargs, blk)));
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
    const rt = getActiveRuntime();
    const v = toVal(rt, c_val);
    if (!v.isInteger()) raiseErr(rt, rt.raiseWith(rt.eTypeError, "expected Integer"));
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
    const sym = Value.fromSymbolId(cIdToSymId(rt, id));
    return toC(rt, unwrap(rt, rt.callRuby(toVal(rt, c_thr), "[]", &.{sym})));
}

pub export fn rb_thread_local_aset(c_thr: usize, id: usize, c_val: usize) callconv(.c) usize {
    const rt = getActiveRuntime();
    const sym = Value.fromSymbolId(cIdToSymId(rt, id));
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
            if (rb_obj_is_kind_of(c_str, c_cls) != Value.qtrue.raw()) return Value.qfalse.raw();
            if (rb_obj_is_kind_of(recv, rb_cObject) != Value.qtrue.raw()) return Value.qfalse.raw();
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

test "stack_block: C-API block helpers handle non-escaping stack blocks and lazy materialization" {
    const testing = std.testing;
    const Process = @import("../process.zig").Process;

    const Helper = struct {
        fn checkAndYield(recv: usize) callconv(.c) usize {
            _ = recv;
            if (rb_block_given_p() == 0) return Value.qfalse.raw();
            return rb_yield(Value.fromInt(21).raw());
        }

        fn captureProc(recv: usize) callconv(.c) usize {
            _ = recv;
            return rb_block_proc();
        }

        fn forwardSuper(recv: usize) callconv(.c) usize {
            _ = recv;
            return rb_call_super(0, null);
        }

        fn forwardBlockCall(recv: usize) callconv(.c) usize {
            const rt = getActiveRuntime();
            const mid: usize = @intFromEnum(rt.intern("c_sb_target") catch unreachable);
            return rb_block_call(recv, mid, 0, null, null, Value.qnil.raw());
        }
    };

    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    rb_define_method(rb_cObject, "c_sb_yield", @ptrCast(&Helper.checkAndYield), 0);
    rb_define_method(rb_cObject, "c_sb_proc", @ptrCast(&Helper.captureProc), 0);
    rb_define_method(rb_cObject, "c_sb_block_call", @ptrCast(&Helper.forwardBlockCall), 0);

    const script =
        \\class CapiSbBase
        \\  def c_sb_super
        \\    yield 40
        \\  end
        \\end
        \\class CapiSbSub < CapiSbBase
        \\  def c_sb_target
        \\    yield 99
        \\  end
        \\end
        \\CapiSbSub
    ;
    const sub_cls = try vm.evalString(mem, script);
    rb_define_method(toC(vm.vm.rt, sub_cls), "c_sb_super", @ptrCast(&Helper.forwardSuper), 0);

    const out = try vm.evalString(mem,
        \\sub = CapiSbSub.new
        \\a = sub.c_sb_yield
        \\b = sub.c_sb_yield { |x| x * 2 }
        \\p = sub.c_sb_proc { 77 }
        \\GC.start
        \\c = p.call
        \\d = sub.c_sb_super { |x| x + 2 }
        \\e = sub.c_sb_block_call { |x| x + 1 }
        \\[a, b, c, d, e].inspect
    );
    try testing.expectEqualStrings("[false, 42, 77, 42, 100]", out.cast(RString).slice());
}
