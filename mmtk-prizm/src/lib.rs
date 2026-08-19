//! MMTk binding for the `prizm` Ruby interpreter — Milestone 4 (GenCopy).
//!
//! This crate implements MMTk's `VMBinding` for prizm's object model and exposes
//! a small C ABI (`mmtk_prizm_*`, see `api.rs`) that the Zig side calls. The plan
//! is `GenCopy`: MMTk bump-allocates into a nursery, and collects at
//! stop-the-world pauses it decides on itself, in the allocation slow path,
//! **copying every survivor** — nursery survivors into a SemiSpace mature region,
//! and that region into its other half when a full-heap collection is needed. prizm
//! has no safepoint of its own; the mutator learns about a collection only by being
//! parked in `block_for_gc`.
//!
//! Moving is one point of the choice. Every hook on both sides of the ABI deals
//! in slot *addresses* rather than values, so that a copying plan can write
//! through them — and a non-moving plan cannot tell a binding that gets this
//! right from one that hands back copies. prizm's in-Zig collector has a
//! relocate-everything mode (`-Dgc-compact`) for the same reason.
//!
//! Generational is the other. Most collections trace only the nursery, so a reference
//! from a promoted object into a young one survives only if the write barrier
//! (`mmtk_prizm_write_barrier`) recorded it. That makes prizm's `Heap.writeRef` seam
//! load-bearing where every previous plan left it decorative — and it is why the Zig
//! collector grew `-Dgc-verify-barriers`, which asserts that every live reference edge
//! went through that seam. The two collectors divide the labour: MMTk consumes the
//! barriers, the Zig collector proves they are complete.
//!
//! The tracing hooks call *back* into Zig through three C functions the Zig side
//! exports (`prizm_scan_roots`, `prizm_scan_object`, `prizm_object_size`) — the
//! same VM contract the in-Zig collector uses (`VM.forEachRoot`,
//! `forEachReference`, `sizeOf`). MMTk's generic `SlotVisitor`/`RootsWorkFactory`
//! are bridged across the C ABI with monomorphized trampolines (`scanning.rs`).
//!
//! Object-model fit: prizm stores heap references *verbatim* (8-byte aligned, low
//! bits clear) and keeps its GC mark/forwarding bits in MMTk side metadata, so the
//! stock `SimpleSlot` and a side-metadata `ObjectModel` map onto prizm directly.

use std::cell::Cell;
use std::ffi::c_void;
use std::sync::atomic::AtomicPtr;
use std::sync::{Condvar, Mutex, OnceLock};

use mmtk::vm::VMBinding;
use mmtk::{Mutator, MMTK};

pub mod active_plan;
pub mod api;
pub mod collection;
pub mod object_model;
pub mod reference_glue;
pub mod scanning;

/// prizm heap references carry no tag bits, so MMTk's stock slot — which loads
/// and stores the word verbatim — is exactly right. We only ever hand MMTk slots
/// that already hold a heap object, so `load`'s null check is the only guard
/// needed.
pub type PrizmSlot = mmtk::vm::slot::SimpleSlot;

#[derive(Default)]
pub struct PrizmVM;

// Documentation: https://docs.mmtk.io/api/mmtk/vm/trait.VMBinding.html
impl VMBinding for PrizmVM {
    type VMObjectModel = object_model::VMObjectModel;
    type VMScanning = scanning::VMScanning;
    type VMCollection = collection::VMCollection;
    type VMActivePlan = active_plan::VMActivePlan;
    type VMReferenceGlue = reference_glue::VMReferenceGlue;
    type VMSlot = PrizmSlot;
    type VMMemorySlice = mmtk::vm::slot::UnimplementedMemorySlice;

    /// Allowed maximum alignment in bytes.
    const MAX_ALIGNMENT: usize = 1 << 6;
}

/// The single MMTk instance. MMTk assumes exactly one instance per process; the
/// Zig side guards `mmtk_prizm_init` so this is set once.
pub(crate) static SINGLETON: OnceLock<Box<MMTK<PrizmVM>>> = OnceLock::new();

/// The single bound mutator. prizm is single-threaded today, so one global
/// mutator suffices; `alloc` borrows it mutably (safe under that assumption).
pub(crate) static MUTATOR: AtomicPtr<Mutator<PrizmVM>> = AtomicPtr::new(std::ptr::null_mut());

pub(crate) fn mmtk_instance() -> &'static MMTK<PrizmVM> {
    SINGLETON.get().expect("MMTk not initialized")
}

/// Borrow the single global mutator mutably. Sound under prizm's single-mutator
/// model: the mutator thread is parked in `block_for_gc` whenever a GC worker
/// touches it, so there is never concurrent access.
pub(crate) fn global_mutator() -> &'static mut Mutator<PrizmVM> {
    let ptr = MUTATOR.load(std::sync::atomic::Ordering::SeqCst);
    assert!(!ptr.is_null(), "mutator not bound");
    unsafe { &mut *ptr }
}

// ---- which thread am I? ----

thread_local! {
    /// Set once, for the lifetime of a GC worker thread, by `spawn_gc_thread`.
    ///
    /// `VMActivePlan::is_mutator` needs this and cannot get it from the `VMThread` it
    /// is handed: prizm never uses MMTk's TLS to find roots (the Zig side publishes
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
// prizm's mutator triggers GC synchronously, either in MMTk's alloc slow path or
// via an explicit `handle_user_collection_request`. MMTk then
// calls `block_for_gc` on the mutator thread; the GC runs on a separate worker
// thread and calls `resume_mutators` when done. These two rendezvous through a
// monotonically increasing "completed collections" counter: the mutator records
// the count on entry and waits for it to advance. A counter (not a bool) is
// immune to the wake-before-wait race.
pub(crate) static GC_COMPLETED: Mutex<usize> = Mutex::new(0);
pub(crate) static GC_CVAR: Condvar = Condvar::new();

/// Park the mutator until the in-progress collection finishes.
pub(crate) fn block_until_gc_done() {
    let mut completed = GC_COMPLETED.lock().unwrap();
    let start = *completed;
    while *completed == start {
        completed = GC_CVAR.wait(completed).unwrap();
    }
}

/// Signal the parked mutator that the collection has finished.
pub(crate) fn signal_gc_done() {
    let mut completed = GC_COMPLETED.lock().unwrap();
    *completed += 1;
    GC_CVAR.notify_all();
}

// ---- VM callbacks (implemented in Zig, resolved at final link) ----
//
// The staticlib leaves these undefined; the Zig executable it links into
// provides them (see `src/gc_roots.zig`). Each takes an opaque MMTk-side context
// and a monomorphized C trampoline to push into it.

/// A C-ABI callback that records one root/reference slot, identified by the
/// address of the word holding the (verbatim) object reference.
pub(crate) type PrizmVisitSlot = extern "C" fn(visit_ctx: *mut c_void, slot_addr: usize);

extern "C" {
    /// Enumerate the mutator's precise roots (the VM's register file and the live
    /// prefix of its value stack), calling `visit` with the address of each
    /// reference-holding slot. Immediates are filtered out in Zig.
    pub(crate) fn prizm_scan_roots(visit_ctx: *mut c_void, visit: PrizmVisitSlot);
    /// Enumerate the reference slots held by the object at `object`, calling
    /// `visit` with each slot's address (immediates are filtered out in Zig).
    pub(crate) fn prizm_scan_object(object: usize, visit_ctx: *mut c_void, visit: PrizmVisitSlot);
    /// The size in bytes of the object cell at `object` (prizm's `sizeOf`).
    pub(crate) fn prizm_object_size(object: usize) -> usize;
    /// What `prizm_object_size` will report for `object` once it has been relocated.
    /// A word larger when the move owes it a materialized identity hash.
    pub(crate) fn prizm_object_size_when_copied(object: usize) -> usize;
    /// Write that identity hash into the copy at `dst` of the object that lived at
    /// `from`, and mark it stored. Only valid when the copy was allocated at
    /// `prizm_object_size_when_copied` bytes.
    pub(crate) fn prizm_install_identity_hash(dst: usize, from: usize);
    /// Run the VM-side finalizer for `object` (`object.finalize` in Zig — a data
    /// object's `DataType.free`). Called at the end of a collection, from
    /// `Collection::resume_mutators`, while the mutator is still parked.
    pub(crate) fn prizm_finalize_object(object: usize);
}
