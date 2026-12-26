//! The mutator side of the MMTk tracing contract: the three C functions the
//! `mmtk-zruby` Rust staticlib calls back into during a collection
//! (`zruby_scan_roots`, `zruby_scan_object`, `zruby_object_size`), plus the
//! registry the VM uses to expose its register file, value stack and handle
//! stack as the root set.
//!
//! Compiled and linked only under `-Dgc=mmtk` (nothing imports it otherwise, so
//! its `export`s don't enter the default binary). These are the exact same VM
//! hooks the in-Zig collector consumes — `forEachReference`, `sizeOf`, and
//! `VM.forEachRoot` — routed across the C ABI instead of called directly.
//!
//! Every address that leaves this file holds a reference, because nothing on the
//! MMTk side checks. `SimpleSlot::load` is `ObjectReference::from_raw_address`,
//! which rejects only null and `debug_assert`s alignment; there is no VO bit and
//! no heap-bounds test. So a fixnum handed over here is an `ObjectReference` at
//! address 15. The filtering is `Value.isHeapObject`, on this side, always.

const object = @import("../object.zig");
const Heap = @import("../heap.zig").Heap;
const Value = @import("../value.zig").Value;

/// A C-ABI callback (provided by the Rust side) that records one slot, given the
/// address of the word holding a verbatim object reference. Matches Rust's
/// `ZRubyVisitSlot = extern "C" fn(*mut c_void, usize)`.
pub const CVisit = *const fn (visit_ctx: *anyopaque, slot_addr: usize) callconv(.c) void;

/// Enumerates one VM's precise roots, invoking `visit` for each. A plain (non-C)
/// Zig fn pointer: it's called in-process by `zruby_scan_roots`, with the `ctx` it
/// was registered with.
pub const RootWalker = *const fn (ctx: *anyopaque, major: bool, visit_ctx: *anyopaque, visit: CVisit) void;

pub const AfterCollect = *const fn (ctx: *anyopaque, major: bool) void;

pub const RootSource = struct {
    ctx: *anyopaque,
    walk: RootWalker,
    after_collect: ?AfterCollect = null,
};

/// One per live VM. MMTk is one heap for the whole OS process, so every VM still
/// running has to be a root of every collection, whichever one triggered it.
var sources: [16]?RootSource = @splat(null);

/// Add a VM's roots for every collection until `removeRootSource`, mutator and
/// permanent alike (the class graph and the constants have to survive a collection
/// with nothing executing). Answers the slot to remove it by.
pub fn addRootSource(source: RootSource) usize {
    for (&sources, 0..) |*s, i| {
        if (s.* != null) continue;
        s.* = source;
        return i;
    }
    @panic("more live VMs than root slots");
}

pub fn removeRootSource(slot: usize) void {
    sources[slot] = null;
}

// ---- C ABI exported to the Rust binding (resolved at final link) ----

/// Enumerate every root slot: each registered source walks all of its Ractors.
/// Called by MMTk's `scan_vm_specific_roots` on the GC worker thread, once per
/// collection, with every Ractor parked. If no root source is registered (e.g. a
/// GC forced with nothing executing), there are no roots and everything is
/// reclaimable.
export fn zruby_scan_roots(major: bool, visit_ctx: *anyopaque, visit: CVisit) callconv(.c) void {
    // The handle stack is not a separate root source any more: it lives on each
    // thread's `ExecutionContext`, which `VM.forEachRoot` (the registered walker)
    // scans alongside the register file and value stack.
    for (sources) |s| if (s) |src| src.walk(src.ctx, major, visit_ctx, visit);
}

/// Run post-collection cleanup (C-handle sweep on major GCs and `by_value`
/// re-keying after relocation) once tracing and finalization have completed,
/// while every Ractor is still parked.
export fn zruby_after_collect(major: bool) callconv(.c) void {
    for (sources) |s| if (s) |src| if (src.after_collect) |hook| hook(src.ctx, major);
}

/// Enumerate the reference slots held by `object_addr`, in the same order the
/// in-Zig collector traces them. Immediates are filtered out on the Zig side
/// (`forEachReference` only visits heap slots), so every address handed to MMTk
/// holds a real reference.
export fn zruby_scan_object(object_addr: usize, visit_ctx: *anyopaque, visit: CVisit) callconv(.c) void {
    const Bridge = struct {
        visit: CVisit,
        visit_ctx: *anyopaque,
        fn f(self: *@This(), slot: *Value) void {
            self.visit(self.visit_ctx, @intFromPtr(slot));
        }
    };
    var bridge = Bridge{ .visit = visit, .visit_ctx = visit_ctx };
    object.forEachReference(Value.fromRaw(object_addr), &bridge, Bridge.f);
    // Recorded for `process_weak_refs`, which runs once tracing is done. Scanning
    // sees the object where it will stay, so the slot addresses hold.
    const Weak = struct {
        fn f(_: void, slot: *Value) void {
            mmtk_zruby_record_weak_slot(@intFromPtr(slot));
        }
    };
    object.forEachWeakReference(Value.fromRaw(object_addr), {}, Weak.f);
}

extern fn mmtk_zruby_record_weak_slot(slot_addr: usize) void;

/// A weak slot whose object `process_weak_refs` found dead.
export fn zruby_clear_weak_slot(slot_addr: usize) callconv(.c) void {
    const slot: *Value = @ptrFromInt(slot_addr);
    slot.* = Value.qnil;
}

/// The size in bytes of the object cell at `object_addr` — MMTk's
/// `ObjectModel::get_current_size`, delegating to ZRuby's `sizeOf`.
export fn zruby_object_size(object_addr: usize) callconv(.c) usize {
    return object.sizeOf(Value.fromRaw(object_addr));
}

/// MMTk's `ObjectModel::get_size_when_copied`. Exceeds `zruby_object_size` by a word
/// exactly when relocating this object has to materialize a deferred identity hash —
/// see `object.identityHash`.
export fn zruby_object_size_when_copied(object_addr: usize) callconv(.c) usize {
    return object.sizeWhenCopied(Value.fromRaw(object_addr));
}

/// Pin the identity hash into the copy at `dst_addr` of the object that lived at
/// `from_addr`. Called from `VMObjectModel::copy` after the memcpy, and only when
/// `zruby_object_size_when_copied` asked for the extra word.
export fn zruby_install_identity_hash(dst_addr: usize, from_addr: usize) callconv(.c) void {
    object.installIdentityHash(Value.fromRaw(dst_addr), from_addr);
}

/// Called from `VMObjectModel::copy` once the object at `from_addr` is at `to_addr`.
export fn zruby_object_moved(from_addr: usize, to_addr: usize) callconv(.c) void {
    @import("../capi/bridge.zig").objectMoved(from_addr, to_addr);
}

/// Run `v`'s finalizer — `object.finalize`, i.e. a data object's `DataType.free`.
///
/// Called from the binding's `process_weak_refs` on the GC worker, once tracing
/// has found the object dead and while the mutator is still parked. That parking
/// is what makes it safe to run VM code here at all: nothing else is touching the
/// heap.
///
/// Nothing is swept yet, so the object's own cell is readable. Anything it points
/// to may be dead too, so a finalizer reads only its own fields.
export fn zruby_finalize_object(object_addr: usize) callconv(.c) void {
    object.finalize(Value.fromRaw(object_addr));
}

/// MMTk's `block_for_gc`, on the thread of the mutator whose TLS is `tls`: its
/// `Heap`. The first Ractor here stops the others, lets the worker collect, and
/// restarts them; any other parks until it has.
export fn zruby_block_for_gc(tls: usize) callconv(.c) void {
    const heap: *Heap = @ptrFromInt(tls);
    const rt = heap.rt;
    const barrier = &rt.shared.barrier;
    if (barrier.stopForGc(rt)) {
        barrier.park(rt, .{ .fiber = @frameAddress() });
        @import("mmtk_ffi.zig").collectStopped();
        barrier.restart(rt);
        barrier.unpark(rt);
    } else {
        barrier.safepoint(rt);
    }
}
