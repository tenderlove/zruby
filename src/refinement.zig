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

    const caller_cref = scope.holdRef(rt.currentCref());

    for (args) |arg| {
        const mod = scope.holdRef(arg);
        if (mod.get().cast(RClass).getSuper() != .qnil) {
            const name_val = try rt.funcall(mod.get(), try rt.intern("inspect"), &.{});
            const name_slice = name_val.cast(RString).slice();
            const msg = try std.fmt.allocPrint(
                rt.mem,
                "{s} has ancestors, but Refinement#import_methods doesn't import their methods",
                .{name_slice},
            );
            defer rt.mem.free(msg);
            try rt.warn(null, null, msg);
        }
        const mt = mod.get().cast(RClass).methodTable();
        if (!mt.isHeapObject()) continue;

        const tbl = mt.cast(IdTable);
        var entries: std.ArrayList(struct { id: SymbolId, entry: Value }) = .empty;
        defer entries.deinit(rt.mem);

        const Collect = struct {
            list: *@TypeOf(entries),
            mem: std.mem.Allocator,
            table: *IdTable,
            fn visit(ctx: *@This(), id: SymbolId) void {
                const mv = ctx.table.get(id) orelse return;
                if (mv == .qundef) return;
                ctx.list.append(ctx.mem, .{ .id = id, .entry = mv }) catch {};
            }
        };
        var collect = Collect{ .list = &entries, .mem = rt.mem, .table = tbl };
        tbl.forEachKey(&collect, Collect.visit);

        for (entries.items) |item| {
            const m = item.entry.cast(RMethod);
            const def = m.body();
            if (def.kind != .iseq) {
                var buf: [128]u8 = undefined;
                const mod_name = mod.get().cast(RClass).class2name(&buf);
                return rt.raisef(
                    rt.eArgumentError,
                    "Can't import method which is not defined with Ruby code: {s}#{s}",
                    .{ mod_name, rt.id2name(item.id) },
                );
            }
            const new_cref = scope.holdRef(try RCRef.duplicate(rt, def.cref));
            const cc = caller_cref.get().cast(RCRef);
            rt.heap.writeRef(new_cref.get(), &new_cref.get().cast(RCRef).refinements, cc.refinements);
            new_cref.get().cast(RCRef).has_refinements = cc.has_refinements;
            try rt.defineEntry(ref.get(), item.id, .{ .iseq = .{
                .iseq = def.iseq(),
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

    const iclass = try RClass.initIClass(rt, ref.get(), prev);
    iclass.cast(RClass).is_refinement = true;
    rt.heap.writeRef(iclass, &iclass.cast(RClass).refined_class, tgt.get());
    try act.get().cast(IdentityHash).put(rt, tgt.get(), iclass);
}

fn modRefine(rt: *Runtime, self: Value, target_arg: Value) Error!Value {
    const blk = rt.vm.ec.passed_block;
    if (!blk.isLayout(.block)) {
        return rt.raiseWith(rt.eArgumentError, "no block given");
    }
    try ensureClassOrModule(rt, target_arg);
    try rt.checkClassOwner(self);
    if (self.isFrozen()) return rt.raiseFrozen(self);

    const scope = rt.newScope();
    defer scope.release();
    const mod = scope.hold(RClass, self);
    const target = scope.holdRef(target_arg);
    const b = scope.holdRef(blk);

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
        const r = scope.holdRef(try RClass.initWithLayout(rt, .module, Value.qnil, super.get(), rt.cRefinement, Value.absent));
        r.get().cast(RClass).is_refinement = true;
        rt.heap.writeRef(r.get(), &r.get().cast(RClass).refined_class, target.get());
        rt.heap.writeRef(r.get(), &r.get().cast(RClass).defined_at, mod.get());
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

    const iclass = try RClass.initIClass(rt, ref.get(), prev);
    iclass.cast(RClass).is_refinement = true;
    rt.heap.writeRef(iclass, &iclass.cast(RClass).refined_class, target.get());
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

    const held_refs = scope.holdRef(refs);
    var it = held_refs.get().cast(IdentityHash).iterator();
    while (it.next() catch return) |pair| {
        try usingRefinement(rt, cref.get(), pair.key, pair.value);
    }
}

fn replaceCallerFrameCref(rt: *Runtime, caller_fp: usize, new_cref: Value) void {
    const code = rt.vm.ec.stack[caller_fp + 2]; // frame_method
    if (code.isLayout(.method)) {
        const def_v = code.cast(RMethod).def;
        rt.heap.writeRef(def_v, &code.cast(RMethod).body().cref, new_cref);
    } else if (code.isLayout(.block)) {
        rt.heap.writeRef(code, &code.cast(RBlock).cref, new_cref);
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

    const h = scope.holdRef(refs);
    const out = scope.holdRef(try RArray.init(rt, h.get().cast(IdentityHash).size(), rt.cArray));
    var it = h.get().cast(IdentityHash).iterator();
    while (it.next() catch return out.get()) |pair| {
        try out.get().cast(RArray).push(rt, pair.value);
    }
    return out.get();
}

fn modUsedRefinements(rt: *Runtime, _: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const out = scope.holdRef(try RArray.init(rt, 0, rt.cArray));

    var c: ?*RCRef = blk: {
        const cr = rt.currentCref();
        break :blk if (cr.isCref()) cr.cast(RCRef) else null;
    };
    while (c) |cr| : (c = cr.outer()) {
        if (!cr.refinements.isHeapObject()) continue;
        const h = scope.holdRef(cr.refinements);
        const held_c = scope.holdRef(Value.fromHeapPtr(cr));
        var it = h.get().cast(IdentityHash).iterator();
        while (it.next() catch break) |pair| {
            var ic = pair.value;
            while (ic.isHeapObject() and ic.isIClass()) : (ic = ic.cast(RClass).getSuper()) {
                try out.get().cast(RArray).push(rt, ic.resolveIClass());
            }
        }
        c = held_c.get().cast(RCRef);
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
    const h = scope.holdRef(refs);
    var it = h.get().cast(IdentityHash).iterator();
    while (it.next() catch return) |pair| {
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
    const id = try rt.nameArgToId(name);
    const found = rt.findMethodWithCref(recv, id, cref) orelse return Value.qfalse;
    var zsuper_visi: ?RMethod.Visibility = null;
    const resolved = rt.resolveZSuperVisi(rt.classOf(recv), found, &zsuper_visi) orelse return Value.qfalse;
    const visi = zsuper_visi orelse resolved.cast(RMethod).visibility;
    return Value.fromBool(visi == .public);
}

pub fn primitiveCallWithCref(rt: *Runtime, recv: Value, name: Value, cref: Value) Error!Value {
    const id = try rt.nameArgToId(name);
    const mv = rt.findMethodWithCref(recv, id, cref) orelse return rt.raiseNoMethod(recv, id);
    return rt.dispatchEntryWithBlock(mv, id, recv, &.{}, .qnil);
}

pub fn primitiveIsSymbolProc(rt: *Runtime, proc_v: Value) Error!Value {
    if (!proc_v.isLayout(.block)) return Value.qfalse;
    const sym_id = try rt.intern("__symbol__");
    return Value.fromBool(!proc_v.readIvarInternal(rt, sym_id).isNil());
}
