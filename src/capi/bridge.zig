const std = @import("std");
const builtin = @import("builtin");
const Value = @import("../value.zig").Value;
const SymbolId = @import("../symbol.zig").SymbolId;
const runtime = @import("../runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const RMethodDef = @import("../method.zig").RMethodDef;
const RMethod = @import("../class.zig").RMethod;
const RClass = @import("../class.zig").RClass;
const RString = @import("../string.zig").RString;
const RArray = @import("../array.zig").RArray;
const RHash = @import("../hash.zig").RHash;
const RBignum = @import("../bignum.zig").RBignum;
const VM = @import("../backends/vm/interpreter.zig").VM;
const handle_pool = @import("handle_pool.zig");
const HandlePool = handle_pool.HandlePool;
const HandleSlot = handle_pool.HandleSlot;
const FLAG_GLOBAL = handle_pool.FLAG_GLOBAL;

threadlocal var current_runtime: ?*Runtime = null;

pub fn setCurrentRuntime(rt: *Runtime) void {
    current_runtime = rt;
}

pub fn getCurrentRuntime() *Runtime {
    return current_runtime orelse @panic("no current Ruby runtime in C extension call");
}

pub inline fn readSp() usize {
    if (builtin.cpu.arch == .aarch64) {
        var sp: usize = undefined;
        asm volatile ("mov %[sp], sp" : [sp] "=r" (sp));
        return sp;
    } else if (builtin.cpu.arch == .x86_64) {
        var sp: usize = undefined;
        asm volatile ("movq %%rsp, %[sp]" : [sp] "=r" (sp));
        return sp;
    } else {
        @compileError("unsupported arch");
    }
}

pub const CCallFrame = struct {
    prev: ?*CCallFrame = null,
    entry_sp: usize,
};

extern fn zruby_call_c_func(
    func_ptr: *const anyopaque,
    arity: c_int,
    argc: c_int,
    recv: usize,
    argv: [*]const usize,
    out_val: *usize,
) callconv(.c) c_int;

// ---- CRuby Globals ----
pub export var rb_cObject: usize = 0;
pub export var rb_cArray: usize = 0;
pub export var rb_cHash: usize = 0;
pub export var rb_cString: usize = 0;
pub export var rb_cInteger: usize = 0;
pub export var rb_cNumeric: usize = 0;
pub export var rb_cFloat: usize = 0;
pub export var rb_cSymbol: usize = 0;
pub export var rb_cTrueClass: usize = 0;
pub export var rb_cFalseClass: usize = 0;
pub export var rb_cNilClass: usize = 0;
pub export var rb_cClass: usize = 0;
pub export var rb_cModule: usize = 0;
pub export var rb_mKernel: usize = 0;

pub export var rb_eException: usize = 0;
pub export var rb_eStandardError: usize = 0;
pub export var rb_eRuntimeError: usize = 0;
pub export var rb_eTypeError: usize = 0;
pub export var rb_eArgError: usize = 0;
pub export var rb_eIndexError: usize = 0;
pub export var rb_eRangeError: usize = 0;
pub export var rb_eNameError: usize = 0;
pub export var rb_eNoMethodError: usize = 0;
pub export var rb_eLoadError: usize = 0;
pub export var rb_eIOError: usize = 0;

fn initGlobalSlot(rt: *Runtime, target: *usize, val: Value) !void {
    const slot = try rt.c_handles.acquire(rt, val);
    slot.slot_flags |= FLAG_GLOBAL;
    target.* = @intFromPtr(slot);
}

pub fn initGlobals(rt: *Runtime) !void {
    setCurrentRuntime(rt);
    try initGlobalSlot(rt, &rb_cObject, rt.cObject);
    try initGlobalSlot(rt, &rb_cArray, rt.cArray);
    try initGlobalSlot(rt, &rb_cHash, rt.cHash);
    try initGlobalSlot(rt, &rb_cString, rt.cString);
    try initGlobalSlot(rt, &rb_cInteger, rt.cInteger);
    try initGlobalSlot(rt, &rb_cNumeric, rt.cNumeric);
    try initGlobalSlot(rt, &rb_cFloat, rt.cFloat);
    try initGlobalSlot(rt, &rb_cSymbol, rt.cSymbol);
    try initGlobalSlot(rt, &rb_cTrueClass, rt.cTrueClass);
    try initGlobalSlot(rt, &rb_cFalseClass, rt.cFalseClass);
    try initGlobalSlot(rt, &rb_cNilClass, rt.cNilClass);
    try initGlobalSlot(rt, &rb_cClass, rt.cClass);
    try initGlobalSlot(rt, &rb_cModule, rt.cModule);
    try initGlobalSlot(rt, &rb_mKernel, rt.mKernel);

    try initGlobalSlot(rt, &rb_eException, rt.cException);
    try initGlobalSlot(rt, &rb_eStandardError, rt.eStandardError);
    try initGlobalSlot(rt, &rb_eRuntimeError, rt.eRuntimeError);
    try initGlobalSlot(rt, &rb_eTypeError, rt.eTypeError);
    try initGlobalSlot(rt, &rb_eArgError, rt.eArgumentError);
    try initGlobalSlot(rt, &rb_eIndexError, rt.eIndexError);
    try initGlobalSlot(rt, &rb_eRangeError, rt.eRangeError);
    try initGlobalSlot(rt, &rb_eNameError, rt.eNameError);
    try initGlobalSlot(rt, &rb_eNoMethodError, rt.eNoMethodError);
    try initGlobalSlot(rt, &rb_eLoadError, rt.eLoadError);
    try initGlobalSlot(rt, &rb_eIOError, rt.eIOError);

    forceExport();
}

extern fn rb_raise(exc: usize, fmt: [*]const u8, ...) noreturn;
extern fn rb_exc_raise(exc: usize) noreturn;
extern fn rb_funcall(recv: usize, mid: usize, argc: c_int, ...) usize;
extern fn rb_funcallv(recv: usize, mid: usize, argc: c_int, argv: [*]const usize) usize;
extern fn rb_funcallv_public(recv: usize, mid: usize, argc: c_int, argv: [*]const usize) usize;
extern fn rb_warn(fmt: [*]const u8, ...) void;
extern fn rb_warning(fmt: [*]const u8, ...) void;

pub fn forceExport() void {
    _ = &rb_raise;
    _ = &rb_exc_raise;
    _ = &rb_funcall;
    _ = &rb_funcallv;
    _ = &rb_funcallv_public;
    _ = &rb_warn;
    _ = &rb_warning;

    _ = &rb_string_value_cstr;
    _ = &rb_string_value;
    _ = &rb_string_value_ptr;
    _ = &rb_str_new;
    _ = &rb_str_new_cstr;
    _ = &rb_str_cat;
    _ = &rb_str_cat_cstr;
    _ = &rb_type;
    _ = &rb_unexpected_type;
    _ = &rb_check_type;
    _ = &rb_intern2;
    _ = &rb_intern;
    _ = &rb_id2name;
    _ = &rb_id2sym;
    _ = &rb_sym2id;
    _ = &rb_define_module_id_under;
    _ = &rb_define_module_under;
    _ = &rb_define_module;
    _ = &rb_define_class_id_under;
    _ = &rb_define_class_under;
    _ = &rb_define_class;
    _ = &rb_define_method;
    _ = &rb_define_singleton_method;
    _ = &rb_define_module_function;
    _ = &rb_define_global_function;
    _ = &rb_define_const;
    _ = &rb_gc_mark;
    _ = &rb_gc_register_address;
    _ = &rb_gc_unregister_address;
    _ = &rb_gc_register_mark_object;
    _ = &rb_int2big;
    _ = &rb_int2inum;
    _ = &rb_num2long;
    _ = &rb_num2ulong;
    _ = &rb_num2int;
    _ = &rb_num2uint;
    _ = &rb_ary_new;
    _ = &rb_ary_new_capa;
    _ = &rb_ary_push;
    _ = &rb_ary_entry;
    _ = &rb_hash_new;
    _ = &rb_hash_aref;
    _ = &rb_hash_aset;
    _ = &ruby_abi_version;
    _ = &zruby_set_exception;
    _ = &zruby_funcallv;
}

// ---- Exception handling ----
pub export fn zruby_set_exception(c_exc: usize, msg: ?[*:0]const u8) void {
    const rt = getCurrentRuntime();
    const exc_val = rt.c_handles.toValue(c_exc);
    const scope = rt.newScope();
    defer scope.release();

    const exc_cls = if (exc_val.isClass()) exc_val else rt.eRuntimeError;
    const msg_str = if (msg) |m|
        scope.holdRef(rt.newString(std.mem.span(m)) catch return)
    else
        scope.holdRef(rt.newString("") catch return);

    const exc_obj = rt.newException(exc_cls, msg_str.get()) catch return;
    rt.errinfo = exc_obj;
}

// ---- Method Callbacks ----
pub export fn zruby_funcallv(c_recv: usize, c_mid: usize, argc: c_int, c_argv: [*]const usize) usize {
    const rt = getCurrentRuntime();
    const recv = rt.c_handles.toValue(c_recv);
    const mid_sym: SymbolId = @enumFromInt(c_mid);

    var args_buf: [16]Value = undefined;
    const count: usize = if (argc < 0) 0 else @intCast(argc);
    const args = if (count <= 16) args_buf[0..count] else rt.mem.alloc(Value, count) catch @panic("OOM");
    defer if (count > 16) rt.mem.free(args);

    for (0..count) |i| {
        args[i] = rt.c_handles.toValue(c_argv[i]);
    }

    const res = rt.funcall(recv, mid_sym, args) catch {
        @panic("unhandled exception in rb_funcall");
    };

    return rt.c_handles.toCValue(rt, res) catch @panic("OOM");
}

pub export fn ruby_abi_version() callconv(.c) c_ulong {
    return 6;
}

// ---- String Operations ----
pub export fn rb_string_value_cstr(ptr: *usize) [*:0]const u8 {
    const rt = getCurrentRuntime();
    var val = rt.c_handles.toValue(ptr.*);
    if (!val.isString()) {
        val = rt.funcall(val, rt.intern("to_s") catch @panic("intern failed"), &.{}) catch @panic("to_s failed");
    }

    const slice = val.cast(RString).slice();
    const slot = rt.c_handles.acquire(rt, val) catch @panic("OOM");
    ptr.* = @intFromPtr(slot);

    // Provide a guaranteed null-terminated buffer for C code
    if (slot.slot_flags & handle_pool.FLAG_OWN_BUF != 0 and slot.ptr != 0) {
        rt.mem.free(@as([*]u8, @ptrFromInt(slot.ptr))[0 .. slot.len + 1]);
        slot.slot_flags &= ~handle_pool.FLAG_OWN_BUF;
    }
    const buf = rt.mem.alloc(u8, slice.len + 1) catch @panic("OOM");
    @memcpy(buf[0..slice.len], slice);
    buf[slice.len] = 0;
    slot.ptr = @intFromPtr(buf.ptr);
    slot.len = slice.len;
    slot.slot_flags |= handle_pool.FLAG_OWN_BUF;

    return @ptrCast(buf.ptr);
}

pub export fn rb_string_value(ptr: *usize) usize {
    _ = rb_string_value_cstr(ptr);
    return ptr.*;
}

pub export fn rb_string_value_ptr(ptr: *usize) [*]const u8 {
    return @ptrCast(rb_string_value_cstr(ptr));
}

pub export fn rb_str_new(ptr: ?[*]const u8, len: c_long) usize {
    const rt = getCurrentRuntime();
    const l: usize = if (len < 0) 0 else @intCast(len);
    const bytes: []const u8 = if (ptr) |p| p[0..l] else "";
    const scope = rt.newScope();
    defer scope.release();
    const str = scope.holdRef(rt.newString(bytes) catch @panic("OOM"));
    return rt.c_handles.toCValue(rt, str.get()) catch @panic("OOM");
}

pub export fn rb_str_new_static(ptr: [*]const u8, len: c_long) usize {
    return rb_str_new(ptr, len);
}

pub export fn rb_str_new_cstr(ptr: [*:0]const u8) usize {
    const span = std.mem.span(ptr);
    return rb_str_new(span.ptr, @intCast(span.len));
}

pub export fn rb_str_cat(c_str: usize, ptr: [*]const u8, len: c_long) usize {
    const rt = getCurrentRuntime();
    const l: usize = if (len < 0) 0 else @intCast(len);
    if (l == 0) return c_str;

    var stack_buf: [256]u8 = undefined;
    const safe_bytes: []const u8 = if (l <= 256) blk: {
        @memcpy(stack_buf[0..l], ptr[0..l]);
        break :blk stack_buf[0..l];
    } else try_alloc: {
        const hbuf = rt.mem.alloc(u8, l) catch break :try_alloc ptr[0..l];
        @memcpy(hbuf, ptr[0..l]);
        break :try_alloc hbuf;
    };
    defer if (safe_bytes.ptr != &stack_buf and safe_bytes.ptr != ptr) rt.mem.free(safe_bytes);

    const scope = rt.newScope();
    defer scope.release();
    const held = scope.holdRef(rt.c_handles.toValue(c_str));
    RString.appendRaw(rt, held.get(), safe_bytes) catch @panic("appendRaw failed");
    if (rt.c_handles.isHandleSlot(c_str)) {
        const slot: *HandleSlot = @ptrFromInt(c_str);
        rt.c_handles.updateSlot(rt, slot, held.get());
    }
    return c_str;
}

pub export fn rb_str_cat_cstr(c_str: usize, ptr: [*:0]const u8) usize {
    const span = std.mem.span(ptr);
    return rb_str_cat(c_str, span.ptr, @intCast(span.len));
}

pub export fn rb_type(c_val: usize) c_int {
    const rt = getCurrentRuntime();
    const val = rt.c_handles.toValue(c_val);
    if (val.isNil()) return @intCast(handle_pool.RUBY_T_NIL);
    if (val.isFixnum()) return @intCast(handle_pool.RUBY_T_FIXNUM);
    if (val.isString()) return @intCast(handle_pool.RUBY_T_STRING);
    if (val.isArray()) return @intCast(handle_pool.RUBY_T_ARRAY);
    if (val.isHash()) return @intCast(handle_pool.RUBY_T_HASH);
    if (val.isClass()) return @intCast(handle_pool.RUBY_T_CLASS);
    if (val.isModule()) return @intCast(handle_pool.RUBY_T_MODULE);
    if (val.isFloat()) return @intCast(handle_pool.RUBY_T_FLOAT);
    if (val.isSymbol()) return @intCast(handle_pool.RUBY_T_SYMBOL);
    return @intCast(handle_pool.RUBY_T_OBJECT);
}

pub export fn rb_unexpected_type(v: usize, t: c_int) noreturn {
    _ = v;
    _ = t;
    const rt = getCurrentRuntime();
    const exc = rt.newException(rt.eTypeError, rt.newString("wrong argument type") catch @panic("OOM")) catch @panic("OOM");
    rt.errinfo = exc;
    const bridge_c = struct {
        extern fn rb_exc_raise(exc: usize) noreturn;
    };
    bridge_c.rb_exc_raise(rt.c_handles.toCValue(rt, exc) catch @panic("OOM"));
}

pub export fn rb_check_type(v: usize, t: c_int) void {
    const obj_type = rb_type(v);
    if (obj_type != t) {
        rb_unexpected_type(v, t);
    }
}

pub export fn rb_assert_failure(file: [*:0]const u8, line: c_int, name: [*:0]const u8, expr: [*:0]const u8) noreturn {
    _ = file;
    _ = line;
    _ = name;
    _ = expr;
    @panic("Ruby C API assert failure");
}

pub export fn rb_out_of_long(val: c_long) noreturn {
    _ = val;
    @panic("integer out of range for long");
}

// ---- Symbols / Identifiers ----
pub export fn rb_intern2(name: [*]const u8, len: c_long) usize {
    const rt = getCurrentRuntime();
    const l: usize = if (len < 0) 0 else @intCast(len);
    const id = rt.intern(name[0..l]) catch @panic("OOM");
    return @intFromEnum(id);
}

pub export fn rb_intern(name: [*:0]const u8) usize {
    const span = std.mem.span(name);
    return rb_intern2(span.ptr, @intCast(span.len));
}

pub export fn rb_id2name(id: usize) ?[*:0]const u8 {
    const rt = getCurrentRuntime();
    const sym_id: SymbolId = @enumFromInt(id);
    const name = rt.symbols.nameOf(sym_id);
    const buf = rt.mem.alloc(u8, name.len + 1) catch @panic("OOM");
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    return @ptrCast(buf.ptr);
}

pub export fn rb_id2sym(id: usize) usize {
    return (id << Value.SPECIAL_SHIFT) | Value.SYMBOL_TAG;
}

pub export fn rb_sym2id(sym: usize) usize {
    return sym >> Value.SPECIAL_SHIFT;
}

// ---- Module / Class Definitions ----
pub export fn rb_define_module_id_under(c_outer: usize, c_id: usize) usize {
    const rt = getCurrentRuntime();
    const outer = rt.c_handles.toValue(c_outer);
    const sym_id: SymbolId = @enumFromInt(c_id);
    const name = rt.symbols.nameOf(sym_id);

    const mod = rt.defineModuleUnder(outer, name) catch @panic("defineModuleUnder failed");
    return rt.c_handles.toCValue(rt, mod) catch @panic("OOM");
}

pub export fn rb_define_module_under(c_outer: usize, name: [*:0]const u8) usize {
    const rt = getCurrentRuntime();
    const name_slice = std.mem.span(name);
    const id = rt.intern(name_slice) catch @panic("OOM");
    return rb_define_module_id_under(c_outer, @intFromEnum(id));
}

pub export fn rb_define_module(name: [*:0]const u8) usize {
    return rb_define_module_under(rb_cObject, name);
}

pub export fn rb_define_class_id_under(c_outer: usize, c_id: usize, c_super: usize) usize {
    const rt = getCurrentRuntime();
    const outer = rt.c_handles.toValue(c_outer);
    const super = if (c_super == 0) rt.cObject else rt.c_handles.toValue(c_super);
    const sym_id: SymbolId = @enumFromInt(c_id);
    const name = rt.symbols.nameOf(sym_id);

    const cls = rt.defineClassUnder(outer, name, super) catch @panic("defineClassUnder failed");
    return rt.c_handles.toCValue(rt, cls) catch @panic("OOM");
}

pub export fn rb_define_class_under(c_outer: usize, name: [*:0]const u8, c_super: usize) usize {
    const rt = getCurrentRuntime();
    const name_slice = std.mem.span(name);
    const id = rt.intern(name_slice) catch @panic("OOM");
    return rb_define_class_id_under(c_outer, @intFromEnum(id), c_super);
}

pub export fn rb_define_class(name: [*:0]const u8, c_super: usize) usize {
    return rb_define_class_under(rb_cObject, name, c_super);
}

// ---- Method Definitions ----
pub export fn rb_define_method(c_klass: usize, name: [*:0]const u8, func: *const anyopaque, arity: c_int) void {
    const rt = getCurrentRuntime();
    const scope = rt.newScope();
    defer scope.release();
    const klass = scope.holdRef(rt.c_handles.toValue(c_klass));
    const name_slice = std.mem.span(name);
    rt.defineCExtMethod(klass.get(), name_slice, @intFromPtr(func), arity, .public) catch @panic("defineMethod failed");
}

pub export fn rb_define_singleton_method(c_obj: usize, name: [*:0]const u8, func: *const anyopaque, arity: c_int) void {
    const rt = getCurrentRuntime();
    const scope = rt.newScope();
    defer scope.release();
    const obj = scope.holdRef(rt.c_handles.toValue(c_obj));
    const name_slice = std.mem.span(name);
    const meta = scope.holdRef(rt.singletonClassOf(obj.get()) catch @panic("singletonClassOf failed"));
    rt.defineCExtMethod(meta.get(), name_slice, @intFromPtr(func), arity, .public) catch @panic("defineSingletonMethod failed");
}

pub export fn rb_define_module_function(c_mod: usize, name: [*:0]const u8, func: *const anyopaque, arity: c_int) void {
    const rt = getCurrentRuntime();
    const scope = rt.newScope();
    defer scope.release();
    const mod = scope.holdRef(rt.c_handles.toValue(c_mod));
    const name_slice = std.mem.span(name);

    rt.defineCExtMethod(mod.get(), name_slice, @intFromPtr(func), arity, .private) catch @panic("defineMethod failed");

    const meta = scope.holdRef(rt.singletonClassOf(mod.get()) catch @panic("singletonClassOf failed"));
    rt.defineCExtMethod(meta.get(), name_slice, @intFromPtr(func), arity, .public) catch @panic("defineMethod failed");
}

pub export fn rb_define_global_function(name: [*:0]const u8, func: *const anyopaque, arity: c_int) void {
    const rt = getCurrentRuntime();
    const name_slice = std.mem.span(name);
    rt.defineCExtMethod(rt.mKernel, name_slice, @intFromPtr(func), arity, .private) catch @panic("defineMethod failed");
}

pub export fn rb_define_const(c_mod: usize, name: [*:0]const u8, c_val: usize) void {
    const rt = getCurrentRuntime();
    const mod = rt.c_handles.toValue(c_mod);
    const val = rt.c_handles.toValue(c_val);
    const name_slice = std.mem.span(name);
    const id = rt.intern(name_slice) catch @panic("OOM");
    rt.constSet(mod, id, val) catch @panic("constSet failed");
}

// ---- GC Functions ----
pub export fn rb_gc_mark(c_val: usize) void {
    const rt = getCurrentRuntime();
    if (rt.c_handles.isHandleSlot(c_val)) {
        const slot: *HandleSlot = @ptrFromInt(c_val);
        rt.c_handles.markHandle(slot);
    }
}

pub export fn rb_gc_register_address(addr: *usize) void {
    const rt = getCurrentRuntime();
    const c_val = addr.*;
    if (rt.c_handles.isHandleSlot(c_val)) {
        const slot: *HandleSlot = @ptrFromInt(c_val);
        slot.slot_flags |= FLAG_GLOBAL;
    }
}

pub export fn rb_gc_unregister_address(addr: *usize) void {
    const rt = getCurrentRuntime();
    const c_val = addr.*;
    if (rt.c_handles.isHandleSlot(c_val)) {
        const slot: *HandleSlot = @ptrFromInt(c_val);
        slot.slot_flags &= ~FLAG_GLOBAL;
    }
}

pub export fn rb_gc_register_mark_object(c_val: usize) void {
    rb_gc_mark(c_val);
    const rt = getCurrentRuntime();
    if (rt.c_handles.isHandleSlot(c_val)) {
        const slot: *HandleSlot = @ptrFromInt(c_val);
        slot.slot_flags |= FLAG_GLOBAL;
    }
}

// ---- Numerics ----
pub export fn rb_int2big(val: c_long) usize {
    const rt = getCurrentRuntime();
    const v = RBignum.fromI128(rt, val) catch @panic("OOM");
    return rt.c_handles.toCValue(rt, v) catch @panic("OOM");
}

pub export fn rb_int2inum(val: c_long) usize {
    if (Value.fromIntChecked(val)) |fix| {
        return @intFromEnum(fix);
    }
    return rb_int2big(val);
}

pub export fn rb_num2long(c_val: usize) c_long {
    const rt = getCurrentRuntime();
    const val = rt.c_handles.toValue(c_val);
    if (val.isFixnum()) return @intCast(val.toInt());
    return 0;
}

pub export fn rb_num2ulong(c_val: usize) c_ulong {
    return @bitCast(rb_num2long(c_val));
}

pub export fn rb_num2int(c_val: usize) c_int {
    return @intCast(rb_num2long(c_val));
}

pub export fn rb_num2uint(c_val: usize) c_uint {
    return @intCast(rb_num2ulong(c_val));
}

// ---- Arrays ----
pub export fn rb_ary_new() usize {
    return rb_ary_new_capa(0);
}

pub export fn rb_ary_new_capa(capa: c_long) usize {
    const rt = getCurrentRuntime();
    const cap: usize = if (capa < 0) 0 else @intCast(capa);
    const ary = rt.newArray(cap) catch @panic("OOM");
    return rt.c_handles.toCValue(rt, ary) catch @panic("OOM");
}

pub export fn rb_ary_push(c_ary: usize, c_item: usize) usize {
    const rt = getCurrentRuntime();
    const ary = rt.c_handles.toValue(c_ary);
    const item = rt.c_handles.toValue(c_item);
    ary.cast(RArray).push(rt, item) catch @panic("OOM");
    return c_ary;
}

pub export fn rb_ary_entry(c_ary: usize, offset: c_long) usize {
    const rt = getCurrentRuntime();
    const ary = rt.c_handles.toValue(c_ary);
    const val = ary.cast(RArray).get(offset) catch Value.qnil;
    return rt.c_handles.toCValue(rt, val) catch @panic("OOM");
}

// ---- Hashes ----
pub export fn rb_hash_new() usize {
    const rt = getCurrentRuntime();
    const h = rt.newHash(0) catch @panic("OOM");
    return rt.c_handles.toCValue(rt, h) catch @panic("OOM");
}

pub export fn rb_hash_aref(c_hash: usize, c_key: usize) usize {
    const rt = getCurrentRuntime();
    const hash = rt.c_handles.toValue(c_hash);
    const key = rt.c_handles.toValue(c_key);
    const val = RHash.aref(rt, hash, key) catch Value.qnil;
    return rt.c_handles.toCValue(rt, val) catch @panic("OOM");
}

pub export fn rb_hash_aset(c_hash: usize, c_key: usize, c_val: usize) usize {
    const rt = getCurrentRuntime();
    const hash = rt.c_handles.toValue(c_hash);
    const key = rt.c_handles.toValue(c_key);
    const val = rt.c_handles.toValue(c_val);
    _ = RHash.hashAset(rt, hash, key, val) catch @panic("OOM");
    return c_val;
}

// ---- Interpreter Call Bridge ----
pub fn callCExt(vm: *VM, def: *const RMethodDef, recv: Value, args: []const Value) !Value {
    const rt = vm.rt;
    setCurrentRuntime(rt);

    const c_recv = try rt.c_handles.toCValue(rt, recv);

    var c_args_buf: [16]usize = undefined;
    const c_args = if (args.len <= 16) c_args_buf[0..args.len] else try rt.mem.alloc(usize, args.len);
    defer if (args.len > 16) rt.mem.free(c_args);

    for (args, 0..) |arg, i| {
        c_args[i] = try rt.c_handles.toCValue(rt, arg);
    }

    var c_frame = CCallFrame{
        .prev = vm.ec.c_call_frame,
        .entry_sp = readSp(),
    };
    vm.ec.c_call_frame = &c_frame;
    defer vm.ec.c_call_frame = c_frame.prev;

    var out_val: usize = 0;
    const arity = def._arity;
    var call_argv: [*]const usize = c_args.ptr;
    const call_argc: c_int = @intCast(args.len);

    var ary_buf: [1]usize = undefined;
    if (arity == -2) {
        const ary = try rt.newArray(args.len);
        for (args) |arg| {
            try ary.cast(RArray).push(rt, arg);
        }
        ary_buf[0] = try rt.c_handles.toCValue(rt, ary);
        call_argv = &ary_buf;
    }

    const status = zruby_call_c_func(
        @ptrFromInt(def.code.func),
        arity,
        call_argc,
        c_recv,
        call_argv,
        &out_val,
    );

    if (status != 0) {
        return error.RubyException;
    }

    return rt.c_handles.toValue(out_val);
}
