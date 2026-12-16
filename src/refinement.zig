const std = @import("std");
const Value = @import("value.zig").Value;
const RClass = @import("class.zig").RClass;
const RArray = @import("array.zig").RArray;
const RString = @import("string.zig").RString;
const RISeq = @import("iseq.zig").RISeq;
const IdTable = @import("id_table.zig").IdTable;
const IdentityHash = @import("hash.zig").IdentityHash;
const method_mod = @import("method.zig");
const RMethod = method_mod.RMethod;
const RCRef = method_mod.RCRef;
const RBlock = method_mod.RBlock;
const SymbolId = @import("symbol.zig").SymbolId;

const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;

pub fn initialize(rt: *Runtime) !void {
    const scope = rt.newScope();
    defer scope.release();

    try rt.undefAllocFunc(rt.cRefinement);
    try rt.defineFrozenMethod(rt.cRefinement, "target", refTarget);
    try rt.defineFrozenMethod(rt.cRefinement, "include", refInclude);
    try rt.defineFrozenMethod(rt.cRefinement, "prepend", refPrepend);
    try rt.defineFrozenMethod(rt.cRefinement, "import_methods", refImportMethods);
    try rt.defineFrozenMethod(rt.cRefinement, "to_s", refToS);
    try rt.defineFrozenMethod(rt.cRefinement, "inspect", refToS);

    try rt.defineFrozenMethod(rt.cModule, "refine", modRefine);
    try rt.definePrivateFrozenMethod(rt.cModule, "using", modUsing);
    try rt.defineFrozenMethod(rt.cModule, "refinements", modRefinements);
    try rt.defineSingletonMethod(rt.cModule, "used_refinements", modUsedRefinements);

    try rt.defineFrozenMethod(rt.cProc, "refined", procRefined);

    const meta = scope.holdRef(try rt.singletonClassOf(rt.top_self));
    try rt.definePrivateFrozenMethod(meta.get(), "using", mainUsing);
}

fn ensureClassOrModule(rt: *Runtime, obj: Value) Error!void {
    if (!obj.isClass() and !obj.isModule()) {
        return rt.raisef(rt.eTypeError, "wrong argument type {s} (expected Class or Module)", .{rt.nameOfClassOf(obj)});
    }
}

fn ensureModule(rt: *Runtime, obj: Value) Error!void {
    if (!obj.isModule()) {
        return rt.raisef(rt.eTypeError, "wrong argument type {s} (expected Module)", .{rt.nameOfClassOf(obj)});
    }
}

fn refTarget(_: *Runtime, self: Value) Error!Value {
    const target = self.cast(RClass).refined_class;
    return if (target.isHeapObject()) target else Value.qnil;
}

fn refInclude(rt: *Runtime, _: Value, _: []const Value) Error!Value {
    return rt.raiseWith(rt.eTypeError, "Refinement#include has been removed");
}

fn refPrepend(rt: *Runtime, _: Value, _: []const Value) Error!Value {
    return rt.raiseWith(rt.eTypeError, "Refinement#prepend has been removed");
}

fn refToS(rt: *Runtime, self: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const ref = scope.hold(RClass, self);
    const inspect_id = try rt.intern("inspect");
    const target_s = scope.holdRef(try rt.funcall(ref.ptr().refined_class, inspect_id, &.{}));
    const def_at_s = scope.holdRef(try rt.funcall(ref.ptr().defined_at, inspect_id, &.{}));

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(rt.mem);
    try buf.appendSlice(rt.mem, "#<refinement:");
    try buf.appendSlice(rt.mem, target_s.get().cast(RString).slice());
    try buf.append(rt.mem, '@');
    try buf.appendSlice(rt.mem, def_at_s.get().cast(RString).slice());
    try buf.append(rt.mem, '>');
    return rt.newString(buf.items);
}

fn refImportMethods(rt: *Runtime, self: Value, args: []const Value) Error!Value {
    try rt.checkClassOwner(self);
    if (self.isFrozen()) return rt.raiseFrozen(self);
    const scope = rt.newScope();
    defer scope.release();
    const ref = scope.holdRef(self);

    for (args) |arg| {
        try ensureModule(rt, arg);
    }

    const caller_cref = scope.hold(RCRef, rt.currentCref());

    for (args) |arg| {
        const arg_scope = rt.newScope();
        defer arg_scope.release();
        const mod = arg_scope.hold(RClass, arg);
        if (mod.ptr().getSuper() != .qnil) {
            var buf: [128]u8 = undefined;
            const mod_name = mod.ptr().class2name(&buf);
            const msg = try std.fmt.allocPrint(
                rt.mem,
                "{s} has ancestors, but Refinement#import_methods doesn't import their methods",
                .{mod_name},
            );
            defer rt.mem.free(msg);
            try rt.warn(null, null, msg);
        }
        const mt = mod.ptr().methodTable();
        if (!mt.isHeapObject()) continue;

        const mt_tbl = mt.cast(IdTable);
        var ids: std.ArrayList(SymbolId) = .empty;
        defer ids.deinit(rt.mem);
        try ids.ensureTotalCapacity(rt.mem, mt_tbl.len);
        var mt_it = mt_tbl.iterator();
        while (mt_it.next()) |slot| {
            if (slot.value.* != .qundef) ids.appendAssumeCapacity(slot.key);
        }

        for (ids.items) |id| {
            const item_scope = rt.newScope();
            defer item_scope.release();
            const mt_now = mod.ptr().methodTable();
            if (!mt_now.isHeapObject()) break;
            const mv = mt_now.cast(IdTable).get(id) orelse continue;
            if (mv == .qundef) continue;

            const m_held = item_scope.hold(RMethod, mv);
            if (m_held.ptr().body().kind != .iseq) {
                var buf: [128]u8 = undefined;
                const mod_name = mod.ptr().class2name(&buf);
                return rt.raisef(
                    rt.eArgumentError,
                    "Can't import method which is not defined with Ruby code: {s}#{s}",
                    .{ mod_name, rt.id2name(id) },
                );
            }
            const new_cref = item_scope.hold(RCRef, try RCRef.duplicate(rt, m_held.ptr().body().cref));
            const cc = caller_cref.ptr();
            rt.heap.writeRef(new_cref.get(), &new_cref.ptr().refinements, cc.refinements);
            new_cref.ptr().has_refinements = cc.has_refinements;
            const m = m_held.ptr();
            try rt.defineEntry(ref.get(), id, .{ .iseq = .{
                .iseq = m.body().iseq(),
                .cref = new_cref.get(),
            } }, m.visibility);
        }
    }
    return ref.get();
}

fn addActivatedRefinement(rt: *Runtime, activated: Value, target: Value, ref_mod: Value) !void {
    const scope = rt.newScope();
    defer scope.release();
    const act = scope.holdRef(activated);
    const tgt = scope.holdRef(target);
    const ref = scope.holdRef(ref_mod);

    const prev = act.get().cast(IdentityHash).get(tgt.get()) orelse Value.absent;
    var c = prev;
    while (c.isHeapObject() and c.isIClass()) : (c = c.cast(RClass).getSuper()) {
        if (c.resolveIClass() == ref.get()) return;
    }

    const iclass = try RClass.initRefinementIClass(rt, ref.get(), prev, tgt.get());
    try act.get().cast(IdentityHash).put(rt, tgt.get(), iclass);
}

fn modRefine(rt: *Runtime, self: Value, target_arg: Value) Error!Value {
    const raw_blk = rt.vm.ec.passed_block;
    if (!raw_blk.isBlock()) {
        return rt.raiseWith(rt.eArgumentError, "no block given");
    }
    try ensureClassOrModule(rt, target_arg);
    try rt.checkClassOwner(self);
    if (self.isFrozen()) return rt.raiseFrozen(self);

    const scope = rt.newScope();
    defer scope.release();
    const mod = scope.hold(RClass, self);
    const target = scope.holdRef(target_arg);
    const b = scope.holdRef(try rt.vm.materializeBlock(raw_blk));

    if (!mod.ptr().refinements.isHeapObject()) {
        const h = try IdentityHash.init(rt, 8, Value.absent);
        rt.heap.writeRef(mod.get(), &mod.ptr().refinements, h);
    }
    if (!mod.ptr().activated_refinements.isHeapObject()) {
        const h = try IdentityHash.init(rt, 8, Value.absent);
        rt.heap.writeRef(mod.get(), &mod.ptr().activated_refinements, h);
    }

    const existing = mod.ptr().refinements.cast(IdentityHash).get(target.get());
    const ref = scope.holdRef(if (existing) |r| r else blk_new: {
        const super = scope.holdRef(if (target.get().isModule())
            try RClass.initIClass(rt, target.get(), rt.cBasicObject)
        else
            target.get());
        const r = scope.holdRef(try RClass.initRefinement(rt, super.get(), target.get(), mod.get()));
        try mod.ptr().refinements.cast(IdentityHash).put(rt, target.get(), r.get());
        try addActivatedRefinement(rt, mod.ptr().activated_refinements, target.get(), r.get());
        break :blk_new r.get();
    });

    const new_cref = scope.holdRef(try RCRef.init(rt, ref.get(), b.get().cast(RBlock).cref, .public));
    new_cref.get().cast(RCRef).pushed_by_eval = true;
    rt.heap.writeRef(new_cref.get(), &new_cref.get().cast(RCRef).refinements, mod.ptr().activated_refinements);
    new_cref.get().cast(RCRef).has_refinements = true;

    const src = b.get().cast(RBlock);
    const run = scope.holdRef(try RBlock.init(rt, src.header.class, src.iseq, new_cref.get(), ref.get(), src.block, src.ep));
    run.get().cast(RBlock).header.bits.payload = b.get().cast(RBlock).header.bits.payload;
    rt.heap.writeRef(run.get(), &run.get().cast(RBlock).home, b.get().cast(RBlock).home);
    _ = try rt.vm.callISeqMethodWithBlock(run.get(), ref.get(), &.{}, run.get().cast(RBlock).block);
    return ref.get();
}

fn checkNotRefinedProcScope(rt: *Runtime, cref_v: Value, name: []const u8) Error!void {
    var c: ?*RCRef = if (cref_v.isCref()) cref_v.cast(RCRef) else null;
    while (c) |cr| : (c = cr.outer()) {
        if (cr.is_refined_proc) {
            return rt.raisef(rt.eRuntimeError, "{s} is not permitted in a proc with refinements", .{name});
        }
    }
}

fn usingRefinement(rt: *Runtime, cref_v: Value, target_v: Value, ref_v: Value) Error!void {
    const scope = rt.newScope();
    defer scope.release();
    const cref = scope.hold(RCRef, cref_v);
    const target = scope.holdRef(target_v);
    const ref = scope.holdRef(ref_v);

    if (!cref.ptr().refinements.isHeapObject()) {
        const h = try IdentityHash.init(rt, 8, Value.absent);
        rt.heap.writeRef(cref.get(), &cref.ptr().refinements, h);
    }

    const prev = cref.ptr().refinements.cast(IdentityHash).get(target.get()) orelse Value.absent;
    var p = prev;
    while (p.isHeapObject() and p.isIClass()) : (p = p.cast(RClass).getSuper()) {
        if (p.resolveIClass() == ref.get()) return;
    }

    const iclass = try RClass.initRefinementIClass(rt, ref.get(), prev, target.get());
    try cref.ptr().refinements.cast(IdentityHash).put(rt, target.get(), iclass);
    cref.ptr().has_refinements = true;
}

fn usingModuleRecursive(rt: *Runtime, cref_v: Value, mod_v: Value) Error!void {
    const scope = rt.newScope();
    defer scope.release();
    const cref = scope.holdRef(cref_v);
    const mod = scope.holdRef(mod_v);

    const super = mod.get().cast(RClass).getSuper();
    if (super.isHeapObject()) {
        try usingModuleRecursive(rt, cref.get(), super);
    }
    if (RClass.isPrependedHead(mod.get())) return;
    const real_mod = mod.get().resolveIClass();
    const refs = real_mod.cast(RClass).refinements;
    if (!refs.isHeapObject()) return;

    const held_refs = scope.hold(IdentityHash, refs);
    const bound = held_refs.ptr().entryBound();
    for (0..bound) |i| {
        const pair = held_refs.ptr().entryAt(i) orelse continue;
        try usingRefinement(rt, cref.get(), pair.key, pair.value);
    }
}

fn replaceCallerFrameCref(rt: *Runtime, caller_fp: usize, new_cref: Value) void {
    const code = rt.vm.ec.stack[caller_fp + 2]; // frame_method
    if (code.isLayout(.method)) {
        const def_v = code.cast(RMethod).def;
        rt.heap.writeRef(def_v, &code.cast(RMethod).body().cref, new_cref);
    } else if (code.isStackBlock()) {
        const sb = code.blockPtr(@import("backends/vm/interpreter.zig").StackBlock);
        sb.block.cref = new_cref;
        if (sb.reified.isLayout(.block)) {
            rt.heap.writeRef(sb.reified, &sb.reified.cast(RBlock).cref, new_cref);
        }
    } else if (code.isLayout(.block)) {
        rt.heap.writeRef(code, &code.cast(RBlock).cref, new_cref);
        rt.vm.ec.block_stack.syncReifiedCref(code, new_cref);
    }
}

fn modUsing(rt: *Runtime, self: Value, mod_arg: Value) Error!Value {
    const caller_fp = rt.vm.rubyFrameAt(rt.vm.ec.fp orelse return rt.raiseWith(rt.eRuntimeError, "Module#using is not permitted here")) orelse
        return rt.raiseWith(rt.eRuntimeError, "Module#using is not permitted here");
    const caller_code = rt.vm.ec.stack[caller_fp + 2]; // frame_method
    if (caller_code.isLayout(.method) and method_mod.codeIseq(caller_code).cast(RISeq).is_method) {
        return rt.raiseWith(rt.eRuntimeError, "Module#using is not permitted in methods");
    }
    const caller_self = rt.vm.ec.stack[caller_fp + 5]; // frame_self
    if (caller_self != self) {
        return rt.raiseWith(rt.eRuntimeError, "Module#using is not called on self");
    }
    const caller_cref = method_mod.codeCref(caller_code);
    try checkNotRefinedProcScope(rt, caller_cref, "Module#using");
    try ensureModule(rt, mod_arg);

    const scope = rt.newScope();
    defer scope.release();
    const recv = scope.holdRef(self);
    const mod = scope.holdRef(mod_arg);
    const new_cref = scope.holdRef(try RCRef.duplicate(rt, caller_cref));
    replaceCallerFrameCref(rt, caller_fp, new_cref.get());
    try usingModuleRecursive(rt, new_cref.get(), mod.get());
    return recv.get();
}

fn mainUsing(rt: *Runtime, self: Value, mod_arg: Value) Error!Value {
    const caller_fp = rt.vm.rubyFrameAt(rt.vm.ec.fp orelse return rt.raiseWith(rt.eRuntimeError, "main.using is not permitted here")) orelse
        return rt.raiseWith(rt.eRuntimeError, "main.using is not permitted here");
    const caller_code = rt.vm.ec.stack[caller_fp + 2]; // frame_method
    if (caller_code.isLayout(.method) and method_mod.codeIseq(caller_code).cast(RISeq).is_method) {
        return rt.raiseWith(rt.eRuntimeError, "main.using is not permitted in methods");
    }
    const caller_cref = method_mod.codeCref(caller_code);
    if (caller_cref.isCref() and caller_cref.cast(RCRef).crefClass() != rt.cObject) {
        return rt.raiseWith(rt.eRuntimeError, "main.using is not permitted in modules or classes");
    }
    try checkNotRefinedProcScope(rt, caller_cref, "main.using");
    try ensureModule(rt, mod_arg);

    const scope = rt.newScope();
    defer scope.release();
    const recv = scope.holdRef(self);
    const mod = scope.holdRef(mod_arg);
    const new_cref = scope.holdRef(try RCRef.duplicate(rt, caller_cref));
    replaceCallerFrameCref(rt, caller_fp, new_cref.get());
    try usingModuleRecursive(rt, new_cref.get(), mod.get());
    return recv.get();
}

fn modRefinements(rt: *Runtime, self: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const refs = self.cast(RClass).refinements;
    if (!refs.isHeapObject()) return RArray.init(rt, 0, rt.cArray);

    const h = scope.hold(IdentityHash, refs);
    const out = scope.hold(RArray, try RArray.init(rt, h.ptr().size(), rt.cArray));
    const bound = h.ptr().entryBound();
    for (0..bound) |i| {
        const pair = h.ptr().entryAt(i) orelse continue;
        out.ptr().pushPresized(rt.heap, pair.value);
    }
    return out.get();
}

fn modUsedRefinements(rt: *Runtime, _: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const out = scope.hold(RArray, try RArray.init(rt, 0, rt.cArray));
    const cur = scope.hold(RCRef, rt.currentCref());
    const h = scope.hold(IdentityHash, Value.qnil);
    const ic = scope.hold(RClass, Value.qnil);

    while (cur.get().isCref()) {
        const refs = cur.ptr().refinements;
        if (refs.isHeapObject()) {
            h.set(refs);
            const bound = h.ptr().entryBound();
            for (0..bound) |i| {
                const pair = h.ptr().entryAt(i) orelse continue;
                ic.set(pair.value);
                while (ic.get().isIClass()) {
                    try out.ptr().push(rt, ic.get().resolveIClass());
                    ic.set(ic.ptr().getSuper());
                }
            }
        }
        cur.set(cur.ptr().next);
    }
    return out.get();
}

fn procRefined(rt: *Runtime, self: Value, args: []const Value) Error!Value {
    if (args.len == 0) return self;
    for (args) |arg| {
        try ensureModule(rt, arg);
    }
    const sym_id = try rt.intern("__symbol__");
    const meth_id = try rt.intern("__method__");
    if (!self.readIvarInternal(rt, sym_id).isNil() or !self.readIvarInternal(rt, meth_id).isNil()) {
        return rt.raiseWith(rt.eArgumentError, "Proc#refined is only supported for Ruby blocks");
    }

    const scope = rt.newScope();
    defer scope.release();
    const b = scope.holdRef(self);
    const new_cref = scope.holdRef(try RCRef.duplicate(rt, b.get().cast(RBlock).cref));
    new_cref.get().cast(RCRef).is_refined_proc = true;

    for (args) |arg| {
        try usingModuleRecursive(rt, new_cref.get(), arg);
    }

    const src = b.get().cast(RBlock);
    const copy = try RBlock.init(rt, rt.realClassOf(b.get()), src.iseq, new_cref.get(), src.self, src.block, src.ep);
    copy.cast(RBlock).header.bits.payload = b.get().cast(RBlock).header.bits.payload;
    rt.heap.writeRef(copy, &copy.cast(RBlock).home, b.get().cast(RBlock).home);
    return copy;
}

pub fn primitiveProcDup(rt: *Runtime, blk_v: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const b = scope.holdRef(blk_v);
    const src = b.get().cast(RBlock);
    const copy = try RBlock.init(rt, rt.realClassOf(b.get()), src.iseq, src.cref, src.self, src.block, src.ep);
    copy.cast(RBlock).header.bits.payload = b.get().cast(RBlock).header.bits.payload;
    rt.heap.writeRef(copy, &copy.cast(RBlock).home, b.get().cast(RBlock).home);
    return copy;
}

pub fn primitiveCrefHasRefinements(_: *Runtime, cref_v: Value) Error!Value {
    return Value.fromBool(cref_v.isCref() and cref_v.cast(RCRef).has_refinements);
}

pub fn primitiveBlockInheritRefinements(rt: *Runtime, blk_v: Value, cref_v: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const b = scope.holdRef(blk_v);
    const src_cref = scope.holdRef(cref_v);
    const new_cref = scope.holdRef(try RCRef.duplicate(rt, b.get().cast(RBlock).cref));
    if (src_cref.get().isCref() and src_cref.get().cast(RCRef).has_refinements) {
        try inheritRefinementsFromChain(rt, new_cref.get(), src_cref.get().cast(RCRef));
    }
    const src = b.get().cast(RBlock);
    const copy = try RBlock.init(rt, rt.realClassOf(b.get()), src.iseq, new_cref.get(), src.self, src.block, src.ep);
    copy.cast(RBlock).header.bits.payload = b.get().cast(RBlock).header.bits.payload;
    rt.heap.writeRef(copy, &copy.cast(RBlock).home, b.get().cast(RBlock).home);
    return copy;
}

fn inheritRefinementsFromChain(rt: *Runtime, dst_cref: Value, cr: *RCRef) Error!void {
    const scope = rt.newScope();
    defer scope.release();
    const dst = scope.holdRef(dst_cref);
    const held_cr = scope.holdRef(Value.fromHeapPtr(cr));
    if (cr.outer()) |outer_cr| {
        if (outer_cr.has_refinements) {
            try inheritRefinementsFromChain(rt, dst.get(), outer_cr);
        }
    }
    const refs = held_cr.get().cast(RCRef).refinements;
    if (!refs.isHeapObject()) return;
    const h = scope.hold(IdentityHash, refs);
    const bound = h.ptr().entryBound();
    for (0..bound) |i| {
        const pair = h.ptr().entryAt(i) orelse continue;
        try inheritRefinementIClassChain(rt, dst.get(), pair.key, pair.value);
    }
}

fn inheritRefinementIClassChain(rt: *Runtime, dst_cref: Value, target_v: Value, ic_v: Value) Error!void {
    if (!ic_v.isHeapObject() or !ic_v.isIClass()) return;
    const scope = rt.newScope();
    defer scope.release();
    const dst = scope.holdRef(dst_cref);
    const target = scope.holdRef(target_v);
    const ic = scope.holdRef(ic_v);
    try inheritRefinementIClassChain(rt, dst.get(), target.get(), ic.get().cast(RClass).getSuper());
    try usingRefinement(rt, dst.get(), target.get(), ic.get().resolveIClass());
}

pub fn primitiveRespondToWithCref(rt: *Runtime, recv: Value, name: Value, cref: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const r = scope.holdRef(recv);
    const c = scope.holdRef(cref);
    const id = try rt.nameArgToId(name);
    const found = rt.findMethodWithCref(r.get(), id, c.get()) orelse return Value.qfalse;
    var zsuper_visi: ?RMethod.Visibility = null;
    const resolved = rt.resolveZSuperVisi(rt.classOf(r.get()), found, &zsuper_visi) orelse return Value.qfalse;
    const visi = zsuper_visi orelse resolved.cast(RMethod).visibility;
    return Value.fromBool(visi == .public);
}

pub fn primitiveCallWithCref(rt: *Runtime, recv: Value, name: Value, cref: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const r = scope.holdRef(recv);
    const c = scope.holdRef(cref);
    const id = try rt.nameArgToId(name);
    const mv = rt.findMethodWithCref(r.get(), id, c.get()) orelse return rt.raiseNoMethod(r.get(), id);
    return rt.dispatchEntryWithBlock(mv, id, r.get(), &.{}, .qnil);
}

pub fn primitiveIsSymbolProc(rt: *Runtime, proc_v: Value) Error!Value {
    if (!proc_v.isLayout(.block)) return Value.qfalse;
    const sym_id = try rt.intern("__symbol__");
    return Value.fromBool(!proc_v.readIvarInternal(rt, sym_id).isNil());
}

const testing = std.testing;
const Process = @import("process.zig").Process;

test "Refinement#import_methods survives moving GC under gc_stress" {
    if (@import("build_options").gc_backend != .zig) return error.SkipZigTest;

    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const setup =
        \\def Warning.warn(*); end
        \\$anc = Module.new { def skipped = 999 }
        \\$src_mod1 = Module.new do
        \\  include $anc
        \\  def self.inspect = 42
        \\  def a = 1
        \\  def b = 2
        \\  private def secret = 16
        \\end
        \\$src_mod2 = Module.new do
        \\  def c = 4
        \\  def d = 8
        \\  def reveal = secret
        \\end
        \\$non_iseq = Module.new { attr_reader :x }
        \\$target = Class.new
    ;
    _ = try vm.evalString(mem, setup);

    const gc = vm.runtime().gc();
    {
        gc.gc_stress = true;
        defer gc.gc_stress = false;
        _ = try vm.evalString(mem, "$m = Module.new { refine($target) { import_methods $src_mod1, $src_mod2 } }");
        const raised = try vm.evalString(
            mem,
            "begin; Module.new { refine($target) { import_methods $non_iseq } }; false; rescue ArgumentError; true; end",
        );
        try testing.expectEqual(Value.qtrue, raised);
    }

    const verify =
        \\res = nil
        \\Module.new do
        \\  using $m
        \\  obj = $target.new
        \\  priv_ok = begin; obj.secret; false; rescue NoMethodError; true; end
        \\  res = (priv_ok ? 100 : 0) + obj.a + obj.b + obj.c + obj.d + obj.reveal
        \\end
        \\res
    ;
    try testing.expectEqual(Value.fromInt(131), try vm.evalString(mem, verify));
}

test "Refinement#import_methods uses O(1) handles for many methods and module args" {
    const ExecutionContext = @import("backends/vm/interpreter.zig").ExecutionContext;
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const count = ExecutionContext.handle_cap;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(mem);
    try buf.appendSlice(mem, "src_mod = Module.new do\n");
    for (0..count) |i| {
        try buf.print(mem, "  def m{d} = {d}\n", .{ i, i });
    }
    try buf.print(mem,
        \\end
        \\many_mods = Array.new({d}) {{ Module.new }}
        \\target = Class.new
        \\m = Module.new do
        \\  refine(target) do
        \\    import_methods src_mod
        \\    import_methods(*many_mods)
        \\  end
        \\end
        \\res = nil
        \\Module.new do
        \\  using m
        \\  obj = target.new
        \\  res = obj.m0 + obj.m{d}
        \\end
        \\res
    , .{ count, count - 1 });

    try testing.expectEqual(Value.fromInt(@intCast(count - 1)), try vm.evalString(mem, buf.items));
}

test "cref-aware primitives root recv and cref across nameArgToId under gc_stress" {
    if (@import("build_options").gc_backend != .zig) return error.SkipZigTest;

    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    const rt = vm.runtime();

    const scope = rt.newScope();
    defer scope.release();
    const target_cls = scope.holdRef(try vm.evalString(mem, "Class.new"));
    const new_id = try rt.intern("new");
    const recv = scope.holdRef(try rt.funcall(target_cls.get(), new_id, &.{}));
    const ref_mod = scope.holdRef(try vm.evalString(mem, "Module.new"));
    const ref = scope.holdRef(try RClass.initRefinement(rt, target_cls.get(), target_cls.get(), ref_mod.get()));
    const def_proc = scope.holdRef(try vm.evalString(mem, "->(r) { r.define_method(:ping) { 77 } }"));
    const call_id = try rt.intern("call");
    _ = try rt.funcall(def_proc.get(), call_id, &.{ref.get()});
    const cref = scope.holdRef(try RCRef.init(rt, rt.cObject, Value.qnil, .public));
    try usingRefinement(rt, cref.get(), target_cls.get(), ref.get());
    const name = scope.holdRef(try vm.evalString(mem, "n = Object.new; def n.to_str; [1, 2, 3].map(&:to_s); 'ping'; end; n"));
    const missing = scope.holdRef(try vm.evalString(mem, "n = Object.new; def n.to_str; [1, 2, 3].map(&:to_s); 'missing'; end; n"));

    rt.gc().gc_stress = true;
    defer rt.gc().gc_stress = false;
    try testing.expectEqual(Value.qtrue, try primitiveRespondToWithCref(rt, recv.get(), name.get(), cref.get()));
    try testing.expectEqual(Value.fromInt(77), try primitiveCallWithCref(rt, recv.get(), name.get(), cref.get()));
    try testing.expectEqual(Value.qfalse, try primitiveRespondToWithCref(rt, recv.get(), missing.get(), cref.get()));
    try testing.expectError(error.RubyException, primitiveCallWithCref(rt, recv.get(), missing.get(), cref.get()));
    try testing.expect(rt.ec().errinfo.isHeapObject());
    rt.ec().errinfo = Value.qnil;
}

test "refinement table walks survive moving GC under gc_stress" {
    if (@import("build_options").gc_backend != .zig) return error.SkipZigTest;

    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    vm.runtime().gc().gc_stress = true;

    const src =
        \\c1 = Class.new
        \\c2 = Class.new
        \\c3 = Class.new
        \\
        \\base = Module.new do
        \\  refine(c1) { def f = 1 }
        \\  refine(c2) { def f = 2 }
        \\  refine(c3) { def f = 4 }
        \\end
        \\
        \\extra = Module.new do
        \\  include base
        \\  refine(c1) { def f = 10 }
        \\  refine(c2) { def f = 20 }
        \\  refine(c3) { def f = 30 }
        \\end
        \\
        \\other = Module.new do
        \\  refine(c1) { def g = 100 }
        \\  refine(c2) { def g = 200 }
        \\end
        \\
        \\# Module#refinements (dereference elements, not just length)
        \\refs_ok = extra.refinements.map(&:target) == [c1, c2, c3]
        \\
        \\# Module#using (usingModuleRecursive) + Module.used_refinements (nested crefs & stacked iclass chains)
        \\# + Symbol#to_proc refinement inheritance (inheritRefinementsFromChain)
        \\res = nil
        \\Module.new do
        \\  using other
        \\  Module.new do
        \\    using extra
        \\    used = Module.used_refinements
        \\    used_targets_ok = used.map(&:target).all? { |t| t == c1 || t == c2 || t == c3 }
        \\    vals = [c1.new, c2.new, c3.new].map(&:f) + [c1.new, c2.new].map(&:g)
        \\    res = [refs_ok && used_targets_ok ? 1 : 0, used.length, used.uniq.length, vals.sum]
        \\  end
        \\end
        \\
        \\res[0] * 100000 + res[1] * 10000 + res[2] * 1000 + res[3]
    ;
    // refs_ok & used_targets_ok = 1, used.length = 8, used.uniq.length = 8
    // (2 from `other` + 3 from `base` + 3 from `extra`),
    // vals.sum = 10 + 20 + 30 + 100 + 200 = 360 -> 188360.
    try testing.expectEqual(Value.fromInt(188360), try vm.evalString(mem, src));
}

test "Module.used_refinements uses O(1) handles across deep cref chains" {
    const ExecutionContext = @import("backends/vm/interpreter.zig").ExecutionContext;
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    const rt = vm.runtime();

    const scope = rt.newScope();
    defer scope.release();
    const saved = scope.holdRef(rt.top_cref);
    defer rt.top_cref = saved.get();

    const depth = ExecutionContext.handle_cap;
    const head = scope.holdRef(Value.qnil);
    for (0..depth) |_| {
        const inner = rt.newScope();
        defer inner.release();
        const cref = inner.holdRef(try RCRef.init(rt, rt.cObject, head.get(), .public));
        const ref = inner.holdRef(try RClass.initRefinement(rt, rt.cObject, rt.cObject, rt.cObject));
        try usingRefinement(rt, cref.get(), rt.cObject, ref.get());
        head.set(cref.get());
    }

    rt.top_cref = head.get();
    const out = try modUsedRefinements(rt, rt.cModule);
    try testing.expectEqual(@as(usize, depth), out.cast(RArray).len());
}
