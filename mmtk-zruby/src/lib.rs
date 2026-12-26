//! MMTk binding for the ZRuby interpreter — Milestone 4 (GenCopy).
//!
//! This crate implements MMTk's `VMBinding` for ZRuby's object model and exposes
//! a small C ABI (`mmtk_zruby_*`, see `api.rs`) that the Zig side calls. MMTk
//! collects at stop-the-world pauses it decides on itself, in the allocation slow
//! path. Each Ractor has its own mutator; the first to block for a collection stops
//! the others through ZRuby's `Barrier` (`zruby_block_for_gc`).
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
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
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

/// Every bound mutator, one per Ractor, as `*mut Mutator` addresses. Changed only
/// outside a pause: a Ractor binds after joining the Ractor list and destroys at
/// teardown.
pub(crate) static MUTATORS: Mutex<Vec<usize>> = Mutex::new(Vec::new());

pub(crate) fn mmtk_instance() -> &'static MMTK<ZRubyVM> {
    SINGLETON.get().expect("MMTk not initialized")
}

/// Every bound mutator. Sound to hand out mutably: the worker only calls this with
/// the world stopped, and a running Ractor only touches its own.
pub(crate) fn all_mutators() -> Vec<&'static mut Mutator<ZRubyVM>> {
    MUTATORS
        .lock()
        .unwrap()
        .iter()
        .map(|&m| unsafe { &mut *(m as *mut Mutator<ZRubyVM>) })
        .collect()
}

// ---- which thread am I? ----

thread_local! {
    /// Set once, for the lifetime of a GC worker thread, by `spawn_gc_thread`.
    ///
    /// `VMActivePlan::is_mutator` needs this and cannot get it from the `VMThread` it
    /// is handed: workers carry `OpaquePointer::UNINITIALIZED`, and so do the
    /// `VMThread`s MMTk builds for itself.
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
// A mutator triggers GC in MMTk's alloc slow path or with an explicit
// `handle_user_collection_request`. MMTk hands the request to a worker and calls
// `block_for_gc` on that mutator, so the worker can reach `stop_all_mutators`
// before the world has stopped. The Ractor that leads the stop (see
// `zruby_block_for_gc`) sets `WORLD_STOPPED` once every Ractor is parked and waits
// for it to clear; the worker waits for it to be set before scanning, and clears
// it in `resume_mutators`.
pub(crate) static WORLD_STOPPED: Mutex<bool> = Mutex::new(false);
pub(crate) static GC_CVAR: Condvar = Condvar::new();

/// Weak slots found by `scan_object` this collection, on any worker, for
/// `process_weak_refs` to clear or repoint once tracing is done.
pub(crate) static WEAK_SLOTS: Mutex<Vec<usize>> = Mutex::new(Vec::new());

/// Every object registered for finalization and not yet finalized. See
/// `mmtk_zruby_register_finalizer`.
pub(crate) static FINALIZABLE: Mutex<Vec<usize>> = Mutex::new(Vec::new());

/// On the leading Ractor, with every Ractor parked: let the worker collect, and
/// return once it has.
pub(crate) fn world_stopped_until_gc_done() {
    let mut stopped = WORLD_STOPPED.lock().unwrap();
    *stopped = true;
    GC_CVAR.notify_all();
    while *stopped {
        stopped = GC_CVAR.wait(stopped).unwrap();
    }
}

/// Wait on a GC worker until every Ractor has parked.
pub(crate) fn wait_for_world_stopped() {
    let mut stopped = WORLD_STOPPED.lock().unwrap();
    while !*stopped {
        stopped = GC_CVAR.wait(stopped).unwrap();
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
pub(crate) static GC_COUNT: AtomicU64 = AtomicU64::new(0);

/// Nanoseconds spent collecting, for `mmtk_zruby_total_gc_time_ns`.
pub(crate) fn total_gc_time_ns() -> u64 {
    TOTAL_GC_TIME_NS.load(Ordering::Relaxed)
}

pub(crate) static GC_DISABLED: AtomicBool = AtomicBool::new(false);

pub(crate) fn gc_count() -> u64 {
    GC_COUNT.load(Ordering::Relaxed)
}

/// Signal the leading Ractor that the collection has finished.
pub(crate) fn signal_gc_done() {
    let mut stopped = WORLD_STOPPED.lock().unwrap();
    *stopped = false;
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
    /// Enumerate every root of every Ractor and the shared ones, calling `visit`
    /// with the address of each reference-holding slot. Immediates are filtered out
    /// in Zig. `major` is true when the collection covers the whole heap.
    pub(crate) fn zruby_scan_roots(major: bool, visit_ctx: *mut c_void, visit: ZRubyVisitSlot);
    /// Post-collection hook run from `process_weak_refs` once all tracing and
    /// relocation are complete, while all mutators remain parked.
    pub(crate) fn zruby_after_collect(major: bool);
    /// MMTk's `block_for_gc`, for the mutator whose TLS is `tls` (its `Heap`): stop
    /// every Ractor, or join a stop already under way, and return once the
    /// collection is over.
    pub(crate) fn zruby_block_for_gc(tls: usize);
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
    /// The object at `from` was copied to `to`.
    pub(crate) fn zruby_object_moved(from: usize, to: usize);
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
