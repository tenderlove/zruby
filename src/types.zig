//! `ZRuby::Types`'s primitives. They return declared types as Arrays of Strings,
//! which `src/builtin/zruby/types.rb` turns into classes.
//!
//! A type is `[[name, args, frozen], ...]`, one entry per union member, where each
//! of `args` is a type in turn.

const std = @import("std");
const signature = @import("signature");
const Runtime = @import("runtime.zig").Runtime;
const Error = @import("runtime.zig").Error;
const Value = @import("value.zig").Value;
const RArray = @import("array.zig").RArray;
const RString = @import("string.zig").RString;
const RClass = @import("class.zig").RClass;
const RIvarType = @import("class.zig").RIvarType;
const IdTable = @import("id_table.zig").IdTable;
const method_mod = @import("method.zig");
const RMethod = method_mod.RMethod;
const RMethodDef = method_mod.RMethodDef;
const RMethodType = method_mod.RMethodType;
const RMethodObj = method_mod.RMethodObj;
const object = @import("object.zig");
const shape = @import("shape.zig");

const Allocator = std.mem.Allocator;

fn newArray(rt: *Runtime, cap: usize) Error!Value {
    return RArray.init(rt, cap, rt.cArray);
}

/// `arr` is a held ref, read after `v` is made: making it can move the array.
fn push(rt: *Runtime, arr: anytype, v: Value) Error!void {
    try arr.get().cast(RArray).push(rt, v);
}

fn parse(gpa: Allocator, text: []const u8) Error!?signature.Leaves {
    return signature.parseType(gpa, try gpa.dupeSentinel(u8, text, 0)) catch |err| switch (err) {
        error.BadFrozen => null,
        error.OutOfMemory => error.OutOfMemory,
    };
}

fn typeValue(rt: *Runtime, gpa: Allocator, leaves: signature.Leaves) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const out = scope.holdRef(try newArray(rt, leaves.len));
    for (leaves) |leaf| {
        const entry = scope.holdRef(try newArray(rt, 3));
        try push(rt, entry, try rt.newString(leaf.name));
        const args = scope.holdRef(try newArray(rt, leaf.args.len));
        for (leaf.args) |arg| {
            const parsed = if (arg.len != 0 and arg[0] == ':') null else try parse(gpa, arg);
            try push(rt, args, try typeValue(rt, gpa, parsed orelse &.{.{ .name = arg }}));
        }
        try push(rt, entry, args.get());
        try push(rt, entry, Value.fromBool(leaf.frozen));
        try push(rt, out, entry.get());
    }
    return out.get();
}

/// A declaration's formatted type, as a type.
fn typeValueOfText(rt: *Runtime, gpa: Allocator, text: []const u8) Error!Value {
    const leaves = try parse(gpa, text);
    return typeValue(rt, gpa, leaves orelse &.{.{ .name = text }});
}

fn paramValue(rt: *Runtime, gpa: Allocator, kind: []const u8, name: ?[]const u8, ty: signature.Leaves) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const out = scope.holdRef(try newArray(rt, 3));
    try push(rt, out, Value.fromSymbolId(try rt.intern(kind)));
    try push(rt, out, if (name) |n| Value.fromSymbolId(try rt.intern(n)) else Value.qnil);
    try push(rt, out, try typeValue(rt, gpa, ty));
    return out.get();
}

/// `[[kind, name, type], ...]` in `Method#parameters`' order and kinds, or nil for `(?)`.
fn paramsValue(rt: *Runtime, gpa: Allocator, params: signature.Params) Error!Value {
    if (params.untyped) return Value.qnil;
    const scope = rt.newScope();
    defer scope.release();
    const out = scope.holdRef(try newArray(rt, 0));
    for (params.required) |p| try push(rt, out, try paramValue(rt, gpa, "req", p.name, p.type));
    for (params.optional) |p| try push(rt, out, try paramValue(rt, gpa, "opt", p.name, p.type));
    if (params.rest) |p| try push(rt, out, try paramValue(rt, gpa, "rest", p.name, p.type));
    for (params.trailing) |p| try push(rt, out, try paramValue(rt, gpa, "req", p.name, p.type));
    for (params.required_keywords) |k| try push(rt, out, try paramValue(rt, gpa, "keyreq", k.name, k.type));
    for (params.optional_keywords) |k| try push(rt, out, try paramValue(rt, gpa, "key", k.name, k.type));
    if (params.rest_keywords) |p| try push(rt, out, try paramValue(rt, gpa, "keyrest", p.name, p.type));
    return out.get();
}

/// `[params, block, returns, type_params]`, where `block` is nil or
/// `[required, params, returns]`.
fn signatureValue(rt: *Runtime, gpa: Allocator, sig: signature.Signature) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const out = scope.holdRef(try newArray(rt, 4));
    try push(rt, out, try paramsValue(rt, gpa, sig.params));
    if (sig.block) |b| {
        const block = scope.holdRef(try newArray(rt, 3));
        try push(rt, block, Value.fromBool(b.required));
        try push(rt, block, try paramsValue(rt, gpa, b.params));
        try push(rt, block, try typeValue(rt, gpa, b.returns));
        try push(rt, out, block.get());
    } else try push(rt, out, Value.qnil);
    try push(rt, out, try typeValue(rt, gpa, sig.returns));
    const type_params = scope.holdRef(try newArray(rt, sig.type_params.len));
    for (sig.type_params) |t| try push(rt, type_params, Value.fromSymbolId(try rt.intern(t)));
    try push(rt, out, type_params.get());
    return out.get();
}

/// `[scope, overloads, class_params]` for a Method or UnboundMethod: where the
/// types' names resolve, a cref or the builtin method's owner; `signatureValue` for
/// each overload in the order written; and the owner's type parameters.
pub fn primitiveSignatures(rt: *Runtime, method: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const m = scope.holdRef(method);
    var arena: std.heap.ArenaAllocator = .init(rt.mem);
    defer arena.deinit();
    const gpa = arena.allocator();

    const out = scope.holdRef(try newArray(rt, 2));
    const def = m.get().cast(RMethodObj).entry.cast(RMethod).def.cast(RMethodDef);
    const mt = def.method_type;
    try push(rt, out, if (mt.isHeapObject()) mt.cast(RMethodType).cref else m.get().cast(RMethodObj).owner);
    const sigs = try m.get().cast(RMethodObj).entry.cast(RMethod).def.cast(RMethodDef).signatures(gpa);
    const list = scope.holdRef(try newArray(rt, sigs.len));
    for (sigs) |sig| try push(rt, list, try signatureValue(rt, gpa, sig));
    try push(rt, out, list.get());
    const params = scope.holdRef(try newArray(rt, 0));
    if (RClass.typeParamsOwner(m.get().cast(RMethodObj).owner)) |owner| {
        for (0..owner.typeParamNames().len) |i| {
            const name = RClass.typeParamsOwner(m.get().cast(RMethodObj).owner).?.typeParamNames()[i];
            try push(rt, params, name);
        }
    }
    try push(rt, out, params.get());
    return out.get();
}

/// `[[name, cref, type, param], ...]` for each ivar `obj`'s class or its ancestors
/// declare, `param` being the index of the type parameter it was declared as.
pub fn primitiveIvars(rt: *Runtime, obj: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    var arena: std.heap.ArenaAllocator = .init(rt.mem);
    defer arena.deinit();
    const gpa = arena.allocator();
    const tgt = scope.holdRef(obj);

    // Copied out first: nothing may allocate while a table is walked.
    var count: usize = 0;
    var c = rt.classOf(tgt.get());
    while (c.isHeapObject()) : (c = c.cast(RClass).getSuper()) {
        const tbl = c.resolveIClass().cast(RClass).ivar_types;
        if (!tbl.isHeapObject()) continue;
        var it = tbl.cast(IdTable).iterator();
        while (it.next()) |_| count += 2;
    }
    const held = scope.holdRef(try newArray(rt, count));
    c = rt.classOf(tgt.get());
    while (c.isHeapObject()) : (c = c.cast(RClass).getSuper()) {
        const tbl = c.resolveIClass().cast(RClass).ivar_types;
        if (!tbl.isHeapObject()) continue;
        var it = tbl.cast(IdTable).iterator();
        while (it.next()) |e| {
            held.get().cast(RArray).pushPresized(rt.heap, Value.fromSymbolId(e.key));
            held.get().cast(RArray).pushPresized(rt.heap, e.value.*);
        }
    }

    const out = scope.holdRef(try newArray(rt, count / 2));
    var i: usize = 0;
    while (i < held.get().cast(RArray).len()) : (i += 2) {
        const it_val = held.get().cast(RArray).slice()[i + 1];
        var buf: [512]u8 = undefined;
        const text = try gpa.dupe(u8, it_val.cast(RIvarType).format(&buf));
        const ty = scope.holdRef(try typeValueOfText(rt, gpa, text));
        const entry = scope.holdRef(try newArray(rt, 4));
        try push(rt, entry, held.get().cast(RArray).slice()[i]);
        try push(rt, entry, held.get().cast(RArray).slice()[i + 1].cast(RIvarType).cref);
        try push(rt, entry, ty.get());
        const param = held.get().cast(RArray).slice()[i + 1].cast(RIvarType).param;
        try push(rt, entry, if (param == RIvarType.no_param) Value.qnil else Value.fromInt(param));
        try push(rt, out, entry.get());
    }
    return out.get();
}

/// `[[param, type], ...]`: what each type parameter of `obj`'s class is bound to on
/// it, a nil type for one that isn't.
pub fn primitiveBoundTypes(rt: *Runtime, obj: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const tgt = scope.holdRef(obj);
    var arena: std.heap.ArenaAllocator = .init(rt.mem);
    defer arena.deinit();
    const gpa = arena.allocator();

    const out = scope.holdRef(try newArray(rt, 0));
    var i: u8 = 0;
    // The class is read again every time round: building the entry allocates.
    while (RClass.typeParamsOwner(rt.classOf(tgt.get()))) |owner| : (i += 1) {
        if (i >= owner.typeParamNames().len) break;
        const entry = scope.holdRef(try newArray(rt, 2));
        try push(rt, entry, RClass.typeParamsOwner(rt.classOf(tgt.get())).?.typeParamNames()[i]);
        const encoded = shape.boundTypeOf(rt, tgt.get(), i);
        var ty = Value.qnil;
        if (!encoded.isNil()) {
            const bt = shape.boundTypeFromValue(encoded);
            const class = if (bt.type_id) |id| shape.boundTypeClass(rt, id) else null;
            var buf: [512]u8 = undefined;
            const any = bt.type_id == null and bt.atoms == object.TypeSet.top.toBits();
            const text = try gpa.dupe(u8, if (any) "untyped" else object.TypeSet.declaredName(&buf, bt.atoms, class));
            ty = try typeValueOfText(rt, gpa, text);
        }
        try push(rt, entry, ty);
        try push(rt, out, entry.get());
    }
    return out.get();
}

/// The class or module `path` names from `from`, a cref or a class, or nil. Never
/// autoloads, and a private constant doesn't count.
pub fn primitiveConst(rt: *Runtime, from: Value, path_v: Value) Error!Value {
    const path = try rt.mem.dupe(u8, path_v.cast(RString).slice());
    defer rt.mem.free(path);
    const rooted = std.mem.startsWith(u8, path, "::");
    var names = std.mem.splitSequence(u8, if (rooted) path[2..] else path, "::");
    var owner = if (rooted) rt.cObject else from;
    var first = !rooted;
    while (names.next()) |name| {
        const id = rt.shared.symbols.lookup(name) orelse return Value.qnil;
        const hit = if (first and owner.isCref())
            rt.crefConstGet(owner, id)
        else if (owner.isClass() or owner.isModule())
            (if (first) rt.ancestorConstGet(owner, id) else rt.scopedConstGet(owner, id))
        else
            null;
        const h = hit orelse return Value.qnil;
        if (h.private or h.value == Value.absent) return Value.qnil;
        if (!h.value.isClass() and !h.value.isModule()) return Value.qnil;
        owner = h.value;
        first = false;
    }
    return owner;
}
