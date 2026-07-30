//! MMTk binding for the `prizm` Ruby interpreter — Milestone 2 (MarkSweep).
//!
//! This crate implements MMTk's `VMBinding` for prizm's object model and exposes
//! a small C ABI (`mmtk_prizm_*`, see `api.rs`) that the Zig side calls. The plan
//! is `MarkSweep` (non-moving, matching prizm's in-Zig collector oracle): MMTk
//! bump/free-list allocates, and collects at stop-the-world pauses it decides on
//! itself, in the allocation slow path. prizm has no safepoint of its own; the
//! mutator learns about a collection only by being parked in `block_for_gc`.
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
}
