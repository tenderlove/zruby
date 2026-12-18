const std = @import("std");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const SymbolId = @import("symbol.zig").SymbolId;
const RString = @import("string.zig").RString;
const RArray = @import("array.zig").RArray;
const object = @import("object.zig");
const RObject = object.RObject;
const RISeq = @import("iseq.zig").RISeq;
const method_mod = @import("method.zig");
const RBlock = method_mod.RBlock;
const RCRef = method_mod.RCRef;
const Compiler = @import("frontend/compiler.zig").Compiler;
const EvalScope = Compiler.EvalScope;

/// A `Binding` is a plain object whose fields are ivars without an `@`, so Ruby
/// can't reach them. `code` and `env` are the innermost scope it sees: the frame
/// it was made in, or the last `eval` through it that defined locals.
const Field = enum { self, cref, block, code, env, file, line };

fn field(rt: *Runtime, b: Value, f: Field) Error!Value {
    return b.readIvarInternal(rt, try rt.intern(@tagName(f)));
}

fn setField(rt: *Runtime, b: Value, f: Field, v: Value) Error!void {
    const scope = rt.newScope();
    defer scope.release();
    const hb = scope.holdRef(b);
    const hv = scope.holdRef(v);
    const id = try rt.intern(@tagName(f));
    try hb.get().writeIvarUnchecked(rt, id, hv.get());
}

fn newBinding(rt: *Runtime, self_v: Value, cref: Value, block: Value, code: Value, env: Value, file: Value, line: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const vals = [_]handle_t{
        scope.holdRef(self_v),
        scope.holdRef(cref),
        scope.holdRef(block),
        scope.holdRef(code),
        scope.holdRef(env),
        scope.holdRef(file),
        scope.holdRef(line),
    };
    const b = scope.holdRef(try RObject.init(rt, rt.cBinding));
    inline for (comptime std.enums.values(Field), 0..) |f, i| try setField(rt, b.get(), f, vals[i].get());
    return b.get();
}

const handle_t = @import("handle.zig").Ref;

pub fn initialize(rt: *Runtime) !void {
    rt.cBinding = try rt.defineClass("Binding", rt.cObject);
    try rt.undefAllocFunc(rt.cBinding);
    const main_file = Value.fromSymbolId(try rt.intern("<main>"));
    _ = try rt.defineConst("TOPLEVEL_BINDING", try newBinding(rt, rt.top_self, rt.top_cref, .qnil, .qnil, .qnil, main_file, Value.fromInt(0)));
}

pub fn frameBinding(rt: *Runtime, self_v: Value, fp: usize, line: i64) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const recv = scope.holdRef(self_v);
    const cf = try rt.vm.frameAt(fp);
    const code = scope.holdRef(cf.code);
    const env = scope.holdRef(cf.env);
    const block = scope.holdRef(cf.block);
    try rt.vm.escapeChain(code.get());
    if (block.get().isLayout(.block)) block.set(try rt.vm.reifyBlock(block.get()));
    const iseq = method_mod.codeIseq(code.get()).cast(RISeq);
    const file = if (iseq.origin_len == 0)
        Value.qnil
    else
        Value.fromSymbolId(iseq.origin_path);
    return newBinding(rt, recv.get(), method_mod.codeCref(code.get()), block.get(), code.get(), env.get(), file, Value.fromInt(line));
}

/// `Primitive.rb_binding_extend(binding)`, which an `eval` through a binding calls
/// first when it defines locals: its frame becomes the binding's innermost scope,
/// so the next `eval` sees them.
pub fn primitiveBindingExtend(rt: *Runtime, b: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const held = scope.holdRef(b);
    const cf = try rt.vm.callerFrame(true) orelse return .qnil;
    const code = scope.holdRef(cf.code);
    const env = scope.holdRef(cf.env);
    try setField(rt, held.get(), .code, code.get());
    try setField(rt, held.get(), .env, env.get());
    return .qnil;
}

pub fn primitiveBindingAlloc(rt: *Runtime) Error!Value {
    return RObject.init(rt, rt.cBinding);
}

fn checkBinding(rt: *Runtime, b: Value) Error!void {
    if (!b.isHeapObject() or rt.realClassOf(b) != rt.cBinding)
        return rt.raisef(rt.eTypeError, "wrong argument type {s} (expected binding)", .{rt.nameOfClassOf(b)});
}

/// The scopes `code` sits in, outermost first, as the compiler wants them.
fn scopeChain(rt: *Runtime, alloc: std.mem.Allocator, code_in: Value) Error!std.ArrayList(EvalScope) {
    var outer: std.ArrayList(EvalScope) = .empty;
    var at: ?Value = code_in;
    // Nothing below allocates on the object heap, so `at` stays put.
    while (at) |c| {
        const iseq = method_mod.codeIseq(c).cast(RISeq);
        var names: std.ArrayList([]const u8) = .empty;
        for (iseq.localIds()) |id| {
            const name = rt.id2name(id);
            if (!Compiler.isNumberedParam(name)) try names.append(alloc, name);
        }
        const is_block = c.isLayout(.block);
        try outer.append(alloc, .{
            .locals = names.items,
            .kind = if (is_block)
                (if (c.cast(RBlock).isLambda()) .lambda else .block)
            else if (iseq.is_method) .method else .other,
            .name = try alloc.dupe(u8, rt.id2name(iseq.name)),
            .qualify_owner = iseq.qualify_owner,
            .block_level = iseq.block_level,
        });
        at = if (is_block) (if (rt.vm.outerLevel(c)) |l| l.code else null) else null;
    }
    std.mem.reverse(EvalScope, outer.items);
    return outer;
}

/// `Primitive.rb_eval_compile(self, src, binding, file, line)`: `src` compiled as
/// a block over `binding`, or else over the frame that called `Kernel#eval`, for
/// `Kernel#eval` to call. A block over a binding takes the binding as its argument.
pub fn primitiveEvalCompile(rt: *Runtime, self_v: Value, src: Value, binding: Value, file: Value, line: Value) Error!Value {
    return evalBlock(rt, self_v, src, binding, file, line, .none);
}

/// `Primitive.rb_eval_under(obj, src, file, line, module_eval)`: `src` compiled
/// over the frame that called `instance_eval` or `module_eval`, with `obj` as self
/// and `def`s landing on its singleton class, or on `obj` itself for `module_eval`.
pub fn primitiveEvalUnder(rt: *Runtime, obj: Value, src: Value, file: Value, line: Value, module_eval: Value) Error!Value {
    return evalBlock(rt, obj, src, .qnil, file, line, if (module_eval.isTruthy()) .module else .instance);
}

const Under = enum {
    none,
    instance,
    module,

    /// Whether a call site of `site` reaches the eval this is.
    fn calledAs(under: Under, site: SymbolId) bool {
        return switch (under) {
            .none => site == .eval,
            .instance => site == .instance_eval,
            .module => site == .module_eval or site == .class_eval,
        };
    }

    fn name(under: Under) []const u8 {
        return switch (under) {
            .none => "eval",
            .instance => "instance_eval",
            .module => "module_eval",
        };
    }
};

fn evalBlock(rt: *Runtime, self_v: Value, src: Value, binding: Value, file: Value, line: Value, under: Under) Error!Value {
    if (!src.isString()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(src)});
    if (!binding.isNil()) try checkBinding(rt, binding);
    if (!file.isNil() and !file.isString()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(file)});
    if (!line.isNil() and !line.isFixnum()) {
        if (line.isBignum()) return rt.raiseWith(rt.eRangeError, "bignum too big to convert into 'int'");
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(line)});
    }

    const scope = rt.newScope();
    defer scope.release();

    var arena = std.heap.ArenaAllocator.init(rt.mem);
    defer arena.deinit();
    const alloc = arena.allocator();

    // Copied out: compiling moves the heap.
    const code = try alloc.dupe(u8, src.cast(RString).slice());

    const caller = try rt.vm.callerFrame(false);
    const has_file = !file.isNil();
    const path = if (has_file)
        try alloc.dupe(u8, file.cast(RString).slice())
    else if (caller) |cf|
        try std.fmt.allocPrint(alloc, "(eval at {s}:{d})", .{ rt.id2name(method_mod.codeIseq(cf.code).cast(RISeq).origin_path), cf.line orelse 0 })
    else
        "(eval)";
    const first_line: i32 = if (line.isNil()) 1 else std.math.cast(i32, line.toInt()) orelse
        return rt.raiseWith(rt.eRangeError, "integer too big to convert into 'int'");

    const recv = scope.holdRef(if (binding.isNil()) self_v else try field(rt, binding, .self));
    const cref = scope.holdRef(if (!binding.isNil()) try field(rt, binding, .cref) else if (caller) |cf| method_mod.codeCref(cf.code) else rt.top_cref);
    const blk = scope.holdRef(if (!binding.isNil()) try field(rt, binding, .block) else if (caller) |cf| cf.block else Value.qnil);
    // Locals are only where the caller was compiled to put them, at a call site of
    // the eval. Anything else (an alias, `send`, a Method) can't have them.
    if (binding.isNil()) if (caller) |cf| {
        const direct = method_mod.codeIseq(cf.code).cast(RISeq).locals_escape and
            if (cf.site) |s| under.calledAs(s.name) else false;
        if (!direct) return rt.raiseLocalsEscape(under.name());
    };
    const outer_code = scope.holdRef(if (!binding.isNil())
        try field(rt, binding, .code)
    else if (caller) |cf| cf.code else Value.qnil);
    const env = scope.holdRef(if (!binding.isNil())
        try field(rt, binding, .env)
    else if (outer_code.get().isNil()) Value.qnil else caller.?.env);

    switch (under) {
        .none => {},
        .instance => cref.set(try RCRef.forInstance(rt, recv.get(), cref.get())),
        .module => cref.set(try RCRef.init(rt, recv.get(), cref.get(), .public)),
    }

    const outer = if (outer_code.get().isNil()) std.ArrayList(EvalScope).empty else try scopeChain(rt, alloc, outer_code.get());

    const iseq = scope.holdRef(Compiler.compileEval(rt.mem, rt, code, path, first_line, outer.items, !binding.isNil()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.RubyException => return error.RubyException,
        else => return rt.raisef(rt.eScriptError, "cannot compile eval ({t})", .{err}),
    });
    if (!has_file) iseq.get().cast(RISeq).setAbsolutePathTree(@fromBackingInt(0));

    const b = scope.holdRef(try RBlock.init(rt, rt.cProc, iseq.get(), cref.get(), recv.get(), blk.get(), env.get()));
    const home = if (outer_code.get().isLayout(.method))
        outer_code.get()
    else if (outer_code.get().isLayout(.block))
        outer_code.get().cast(RBlock).home
    else
        Value.qnil;
    if (!home.isNil()) rt.heap.writeRef(b.get(), &b.get().cast(RBlock).home, home);
    return b.get();
}

/// Where `name` lives in what `binding` sees: an env and the slot in it.
const Slot = struct { env: Value, offset: usize };

fn findLocal(rt: *Runtime, b: Value, name: SymbolId) Error!?Slot {
    var code = try field(rt, b, .code);
    var env = try field(rt, b, .env);
    while (!code.isNil()) {
        const iseq = method_mod.codeIseq(code).cast(RISeq);
        for (iseq.localIds(), 0..) |id, i| if (id == name) return .{ .env = env, .offset = i };
        if (!code.isLayout(.block)) return null;
        const next = rt.vm.outerLevel(code) orelse return null;
        code = next.code;
        env = next.env;
    }
    return null;
}

fn localName(rt: *Runtime, name: Value) Error!SymbolId {
    const id = if (name.isSymbol())
        name.toSymbolId()
    else if (name.isString())
        try rt.intern(name.cast(RString).slice())
    else
        return rt.raisef(rt.eTypeError, "{s} is not a symbol nor a string", .{rt.nameOfClassOf(name)});
    const text = rt.id2name(id);
    if (Compiler.isNumberedParam(text))
        return rt.raisef(rt.eNameError, "numbered parameter '{s}' is not a local variable", .{text});
    const ok = text.len > 0 and (std.ascii.isLower(text[0]) or text[0] == '_' or text[0] >= 0x80) and
        for (text) |ch| {
            if (!(std.ascii.isAlphanumeric(ch) or ch == '_' or ch >= 0x80)) break false;
        } else true;
    if (!ok) return rt.raisef(rt.eNameError, "wrong local variable name '{s}' for binding", .{text});
    return id;
}

/// `Primitive.rb_binding_local_get(binding, name)`
pub fn primitiveLocalGet(rt: *Runtime, b: Value, name: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const held_b = scope.holdRef(b);
    const id = try localName(rt, name);
    const slot = try findLocal(rt, held_b.get(), id) orelse
        return rt.raisef(rt.eNameError, "local variable '{s}' is not defined for {s}", .{ rt.id2name(id), "binding" });
    const v = rt.vm.envGet(slot.env, slot.offset);
    return if (v == Value.qundef or v == Value.absent) .qnil else v;
}

/// `Primitive.rb_binding_local_set(binding, name, value)`: false when the binding
/// has no such local yet, for the caller to define it and try again.
pub fn primitiveLocalSet(rt: *Runtime, b: Value, name: Value, value: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const held_b = scope.holdRef(b);
    const held_v = scope.holdRef(value);
    const id = try localName(rt, name);
    const slot = try findLocal(rt, held_b.get(), id) orelse return .qfalse;
    rt.vm.envSet(slot.env, slot.offset, held_v.get());
    return .qtrue;
}

/// `Primitive.rb_binding_local_defined(binding, name)`
pub fn primitiveLocalDefined(rt: *Runtime, b: Value, name: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const held_b = scope.holdRef(b);
    const id = try localName(rt, name);
    return if (try findLocal(rt, held_b.get(), id) != null) .qtrue else .qfalse;
}

/// `Primitive.rb_binding_local_variables(binding)`: innermost scope first, or the
/// caller's frame when `binding` is `nil`.
pub fn primitiveLocalVariables(rt: *Runtime, b_in: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const b = scope.holdRef(b_in);
    const ary = scope.holdRef(try RArray.init(rt, 0, rt.cArray));
    const initial_code: Value = if (b.get().isNil()) blk: {
        const cf = try rt.vm.callerFrame(false) orelse return ary.get();
        break :blk cf.code;
    } else try field(rt, b.get(), .code);
    const code = scope.holdRef(initial_code);
    while (!code.get().isNil()) {
        const local_len = method_mod.codeIseq(code.get()).cast(RISeq).local_len;
        var i: usize = 0;
        while (i < local_len) : (i += 1) {
            const id = method_mod.codeIseq(code.get()).cast(RISeq).localIds()[i];
            const text = rt.id2name(id);
            // Hidden locals the compiler adds aren't Ruby's to see.
            if (text.len == 0 or !(std.ascii.isLower(text[0]) or text[0] == '_' or text[0] >= 0x80)) continue;
            if (Compiler.isNumberedParam(text)) continue;
            const sym = Value.fromSymbolId(id);
            var seen = false;
            for (ary.get().cast(RArray).slice()) |existing| {
                if (existing.raw() == sym.raw()) {
                    seen = true;
                    break;
                }
            }
            if (!seen) _ = try RArray.arrayPush(rt, ary.get(), sym);
        }
        if (!code.get().isLayout(.block)) break;
        const next = rt.vm.outerLevel(code.get()) orelse break;
        code.set(next.code);
    }
    return ary.get();
}

/// `Primitive.rb_binding_receiver(binding)`
pub fn primitiveReceiver(rt: *Runtime, b: Value) Error!Value {
    return field(rt, b, .self);
}

/// `Primitive.rb_binding_source_location(binding)` -> `[file, line]`
pub fn primitiveSourceLocation(rt: *Runtime, b_in: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const b = scope.holdRef(b_in);
    const file_val = try field(rt, b.get(), .file);
    const line_val = try field(rt, b.get(), .line);
    // `file` is `nil` when the captured frame's ISeq had no origin program.
    const path = scope.holdRef(if (!file_val.isNil())
        try rt.newFrozenString(rt.id2name(file_val.toSymbolId()))
    else
        try rt.newFrozenString("<main>"));
    const ary = scope.hold(RArray, try RArray.init(rt, 2, rt.cArray));
    ary.ptr().pushPresized(rt.heap, path.get());
    ary.ptr().pushPresized(rt.heap, if (!line_val.isNil()) line_val else Value.fromInt(0));
    return ary.get();
}

fn implicitParamName(rt: *Runtime, name: Value) Error!SymbolId {
    const id = if (name.isSymbol())
        name.toSymbolId()
    else if (name.isString())
        try rt.intern(name.cast(RString).slice())
    else
        return rt.raisef(rt.eTypeError, "{s} is not a symbol nor a string", .{rt.nameOfClassOf(name)});
    const text = rt.id2name(id);
    if (id != .it and !Compiler.isNumberedParam(text))
        return rt.raisef(rt.eNameError, "'{s}' is not an implicit parameter", .{text});
    return id;
}

fn findImplicitLocal(rt: *Runtime, b: Value, name: SymbolId) Error!?Slot {
    const code = try field(rt, b, .code);
    const env = try field(rt, b, .env);
    if (code.isNil()) return null;
    const iseq = method_mod.codeIseq(code).cast(RISeq);
    const wanted: SymbolId = if (name == .it) .@"%it" else name;
    for (iseq.localIds(), 0..) |id, i| {
        if (id == wanted) return .{ .env = env, .offset = i };
    }
    return null;
}

pub fn primitiveImplicitParameters(rt: *Runtime, b_in: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const b = scope.holdRef(b_in);
    const ary = scope.holdRef(try RArray.init(rt, 0, rt.cArray));
    const code = scope.holdRef(try field(rt, b.get(), .code));
    if (code.get().isNil()) return ary.get();
    const local_len = method_mod.codeIseq(code.get()).cast(RISeq).local_len;
    var i: usize = 0;
    while (i < local_len) : (i += 1) {
        const id = method_mod.codeIseq(code.get()).cast(RISeq).localIds()[i];
        const shown: SymbolId = if (id == .@"%it")
            .it
        else if (Compiler.isNumberedParam(rt.id2name(id))) id else continue;
        _ = try RArray.arrayPush(rt, ary.get(), Value.fromSymbolId(shown));
    }
    return ary.get();
}

pub fn primitiveImplicitParameterGet(rt: *Runtime, b: Value, name: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const held_b = scope.holdRef(b);
    const id = try implicitParamName(rt, name);
    const slot = try findImplicitLocal(rt, held_b.get(), id) orelse
        return rt.raisef(rt.eNameError, "implicit parameter '{s}' is not defined for {s}", .{ rt.id2name(id), "binding" });
    const v = rt.vm.envGet(slot.env, slot.offset);
    return if (v == Value.qundef or v == Value.absent) .qnil else v;
}

pub fn primitiveImplicitParameterDefined(rt: *Runtime, b: Value, name: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const held_b = scope.holdRef(b);
    const id = try implicitParamName(rt, name);
    return if (try findImplicitLocal(rt, held_b.get(), id) != null) .qtrue else .qfalse;
}

test "instance_eval lazy singleton materialization roots def and const values across GC" {
    const testing = std.testing;
    const Process = @import("process.zig").Process;

    const vm = try Process.init(testing.allocator);
    defer vm.deinit(testing.allocator);

    const v = try vm.eval(try vm.compileString(testing.allocator,
        \\o = Object.new
        \\o.instance_eval("X = 'hello'; def greet; X; end")
        \\o2 = Object.new
        \\o2.instance_eval("class Inner; def self.tag; 'ok'; end; end")
        \\[o.greet, o2.singleton_class::Inner.tag].join(":")
    ));
    try testing.expectEqualStrings("hello:ok", v.cast(RString).slice());
}
