//! MMTk binding for the ZRuby interpreter — Milestone 4 (GenCopy).
//!
//! This crate implements MMTk's `VMBinding` for ZRuby's object model and exposes
//! a small C ABI (`mmtk_zruby_*`, see `api.rs`) that the Zig side calls. The plan
//! is `GenCopy`: MMTk bump-allocates into a nursery, and collects at
//! stop-the-world pauses it decides on itself, in the allocation slow path,
//! **copying every survivor** — nursery survivors into a SemiSpace mature region,
//! and that region into its other half when a full-heap collection is needed. ZRuby
//! has no safepoint of its own; the mutator learns about a collection only by being
//! parked in `block_for_gc`.
//!
//! Moving is one point of the choice. Every hook on both sides of the ABI deals
//! in slot *addresses* rather than values, so that a copying plan can write
//! through them — and a non-moving plan cannot tell a binding that gets this
//! right from one that hands back copies. ZRuby's in-Zig collector is a
//! semi-space copier for the same reason.
//!
//! Generational is the other. Most collections trace only the nursery, so a reference
//! from a promoted object into a young one survives only if the write barrier
//! (`mmtk_zruby_write_barrier`) recorded it. That makes ZRuby's `Heap.writeRef` seam
//! load-bearing where every previous plan left it decorative — and it is why the Zig
//! collector grew `-Dgc-verify-barriers`, which asserts that every live reference edge
//! went through that seam. The two collectors divide the labour: MMTk consumes the
//! barriers, the Zig collector proves they are complete.
//!
//! The tracing hooks call *back* into Zig through three C functions the Zig side
//! exports (`zruby_scan_roots`, `zruby_scan_object`, `zruby_object_size`) — the
//! same VM contract the in-Zig collector uses (`VM.forEachRoot`,
//! `forEachReference`, `sizeOf`). MMTk's generic `SlotVisitor`/`RootsWorkFactory`
//! are bridged across the C ABI with monomorphized trampolines (`scanning.rs`).
//!
//! Object-model fit: ZRuby stores heap references *verbatim* (8-byte aligned, low
//! bits clear) and keeps its GC mark/forwarding bits in MMTk side metadata, so the
//! stock `SimpleSlot` and a side-metadata `ObjectModel` map onto ZRuby directly.

use std::cell::Cell;
use std::ffi::c_void;
use std::sync::atomic::{AtomicPtr, AtomicU64, Ordering};
use std::sync::{Condvar, Mutex, OnceLock};

use mmtk::vm::VMBinding;
use mmtk::{Mutator, MMTK};

pub mod active_plan;
pub mod api;
pub mod collection;
pub mod object_model;
pub mod reference_glue;
pub mod scanning;

/// ZRuby heap references carry no tag bits, so MMTk's stock slot — which loads
/// and stores the word verbatim — is exactly right. We only ever hand MMTk slots
/// that already hold a heap object, so `load`'s null check is the only guard
/// needed.
pub type ZRubySlot = mmtk::vm::slot::SimpleSlot;

#[derive(Default)]
pub struct ZRubyVM;

// Documentation: https://docs.mmtk.io/api/mmtk/vm/trait.VMBinding.html
impl VMBinding for ZRubyVM {
    type VMObjectModel = object_model::VMObjectModel;
    type VMScanning = scanning::VMScanning;
    type VMCollection = collection::VMCollection;
    type VMActivePlan = active_plan::VMActivePlan;
    type VMReferenceGlue = reference_glue::VMReferenceGlue;
    type VMSlot = ZRubySlot;
    type VMMemorySlice = mmtk::vm::slot::UnimplementedMemorySlice;

    /// Allowed maximum alignment in bytes.
    const MAX_ALIGNMENT: usize = 1 << 6;
}

/// The single MMTk instance. MMTk assumes exactly one instance per process; the
/// Zig side guards `mmtk_zruby_init` so this is set once.
pub(crate) static SINGLETON: OnceLock<Box<MMTK<ZRubyVM>>> = OnceLock::new();

/// The single bound mutator. ZRuby is single-threaded today, so one global
/// mutator suffices; `alloc` borrows it mutably (safe under that assumption).
pub(crate) static MUTATOR: AtomicPtr<Mutator<ZRubyVM>> = AtomicPtr::new(std::ptr::null_mut());

pub(crate) fn mmtk_instance() -> &'static MMTK<ZRubyVM> {
    SINGLETON.get().expect("MMTk not initialized")
}

/// Borrow the single global mutator mutably. Sound under ZRuby's single-mutator
/// model: the mutator thread is parked in `block_for_gc` whenever a GC worker
/// touches it, so there is never concurrent access.
pub(crate) fn global_mutator() -> &'static mut Mutator<ZRubyVM> {
    let ptr = MUTATOR.load(std::sync::atomic::Ordering::SeqCst);
    assert!(!ptr.is_null(), "mutator not bound");
    unsafe { &mut *ptr }
}

// ---- which thread am I? ----

thread_local! {
    /// Set once, for the lifetime of a GC worker thread, by `spawn_gc_thread`.
    ///
    /// `VMActivePlan::is_mutator` needs this and cannot get it from the `VMThread` it
    /// is handed: ZRuby never uses MMTk's TLS to find roots (the Zig side publishes
    /// them globally), so both the mutator and every worker carry
    /// `OpaquePointer::UNINITIALIZED` and are indistinguishable by value.
    static IS_GC_WORKER: Cell<bool> = const { Cell::new(false) };
}

/// Mark the calling thread as a GC worker. Called at the top of the worker thread
/// body, before `start_worker`, so the flag is set before any GC work can allocate.
pub(crate) fn mark_as_gc_worker() {
    IS_GC_WORKER.set(true);
}

/// Whether the calling thread is a GC worker rather than the mutator.
pub(crate) fn is_gc_worker() -> bool {
    IS_GC_WORKER.get()
}

// ---- stop-the-world handshake ----
//
// ZRuby's mutator triggers GC synchronously, either in MMTk's alloc slow path or
// via an explicit `handle_user_collection_request`. MMTk hands the request to a
// worker and then calls `block_for_gc` on the mutator, so the worker can reach
// `stop_all_mutators` before the mutator has parked, and can even finish the
// whole collection first. The two rendezvous on `MUTATOR_PARKED`: the mutator
// sets it and waits for it to clear; the worker waits for it to be set before
// scanning, and clears it in `resume_mutators`.
pub(crate) static MUTATOR_PARKED: Mutex<bool> = Mutex::new(false);
pub(crate) static GC_CVAR: Condvar = Condvar::new();

/// Weak slots found by `scan_object` this collection, on any worker, for
/// `process_weak_refs` to clear or repoint once tracing is done.
pub(crate) static WEAK_SLOTS: Mutex<Vec<usize>> = Mutex::new(Vec::new());

/// Every object registered for finalization and not yet finalized. See
/// `mmtk_zruby_register_finalizer`.
pub(crate) static FINALIZABLE: Mutex<Vec<usize>> = Mutex::new(Vec::new());

/// Park the mutator until the in-progress collection finishes.
pub(crate) fn block_until_gc_done() {
    let mut parked = MUTATOR_PARKED.lock().unwrap();
    *parked = true;
    GC_CVAR.notify_all();
    while *parked {
        parked = GC_CVAR.wait(parked).unwrap();
    }
}

/// Wait on a GC worker until the mutator has parked in `block_for_gc`.
pub(crate) fn wait_for_mutator_parked() {
    let mut parked = MUTATOR_PARKED.lock().unwrap();
    while !*parked {
        parked = GC_CVAR.wait(parked).unwrap();
    }
}

/// Nanoseconds the mutator has spent parked in `block_for_gc`, ever — which is
/// the stop-the-world time `GC.total_time` reports.
///
/// Measured here, in the binding, rather than asked of MMTk. MMTk does keep a
/// `total_time` timer (`util::statistics::stats`), but it is private, it prints
/// in milliseconds through `print_stats` instead of returning a value, and its
/// counters only advance between `harness_begin`/`harness_end`. CRuby's own MMTk
/// binding reaches the same conclusion and times the same span with
/// `clock_gettime` in `gc/mmtk/mmtk.c`.
pub(crate) static TOTAL_GC_TIME_NS: AtomicU64 = AtomicU64::new(0);

/// Nanoseconds spent collecting, for `mmtk_zruby_total_gc_time_ns`.
pub(crate) fn total_gc_time_ns() -> u64 {
    TOTAL_GC_TIME_NS.load(Ordering::Relaxed)
}

/// Signal the parked mutator that the collection has finished.
pub(crate) fn signal_gc_done() {
    let mut parked = MUTATOR_PARKED.lock().unwrap();
    *parked = false;
    GC_CVAR.notify_all();
}

// ---- VM callbacks (implemented in Zig, resolved at final link) ----
//
// The staticlib leaves these undefined; the Zig executable it links into
// provides them (see `src/gc_roots.zig`). Each takes an opaque MMTk-side context
// and a monomorphized C trampoline to push into it.

/// A C-ABI callback that records one root/reference slot, identified by the
/// address of the word holding the (verbatim) object reference.
pub(crate) type ZRubyVisitSlot = extern "C" fn(visit_ctx: *mut c_void, slot_addr: usize);

extern "C" {
    /// Enumerate the mutator's precise roots (the VM's register file and the live
    /// prefix of its value stack), calling `visit` with the address of each
    /// reference-holding slot. Immediates are filtered out in Zig.
    pub(crate) fn zruby_scan_roots(visit_ctx: *mut c_void, visit: ZRubyVisitSlot);
    /// Enumerate the reference slots held by the object at `object`, calling
    /// `visit` with each slot's address (immediates are filtered out in Zig).
    pub(crate) fn zruby_scan_object(object: usize, visit_ctx: *mut c_void, visit: ZRubyVisitSlot);
    /// The size in bytes of the object cell at `object` (ZRuby's `sizeOf`).
    pub(crate) fn zruby_object_size(object: usize) -> usize;
    /// What `zruby_object_size` will report for `object` once it has been relocated.
    /// A word larger when the move owes it a materialized identity hash.
    pub(crate) fn zruby_object_size_when_copied(object: usize) -> usize;
    /// Write that identity hash into the copy at `dst` of the object that lived at
    /// `from`, and mark it stored. Only valid when the copy was allocated at
    /// `zruby_object_size_when_copied` bytes.
    pub(crate) fn zruby_install_identity_hash(dst: usize, from: usize);
    /// Run the VM-side finalizer for `object` (`object.finalize` in Zig — a data
    /// object's `DataType.free`). Called from `process_weak_refs` once tracing has
    /// found the object dead, before anything is swept.
    pub(crate) fn zruby_finalize_object(object: usize);
    /// Bracket a collection for the sampling profiler (`src/sampler.zig`): `begin`
    /// before anything is scanned or moved (it may briefly wait out a stack walk in
    /// progress), `end` once finalizers have run and the heap is the mutator's again.
    pub(crate) fn zruby_gc_begin();
    /// Tracing is done (called from `process_weak_refs`); `major` is whether the
    /// collection covered the whole heap rather than just the nursery.
    pub(crate) fn zruby_gc_traced(major: bool);
    pub(crate) fn zruby_gc_end();
    /// Overwrite the weak slot at `slot` with nil: its object died.
    pub(crate) fn zruby_clear_weak_slot(slot: usize);
}
