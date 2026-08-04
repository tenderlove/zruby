//! C ABI exposed to the Zig side. Signatures are tailored for Zig (plain
//! integers and pointers) rather than MMTk's `VMThread`-typed helpers.
#![allow(clippy::not_unsafe_ptr_arg_deref)]

use std::sync::atomic::Ordering;

use mmtk::memory_manager;
use mmtk::util::options::GCTriggerSelector;
use mmtk::util::opaque_pointer::*;
use mmtk::util::{Address, ObjectReference};
use mmtk::AllocationSemantics;
use mmtk::MMTKBuilder;

use crate::{global_mutator, mmtk_instance, PrizmSlot, PrizmVM, MUTATOR, SINGLETON};

/// The dummy TLS for prizm's single mutator. prizm does not use MMTk's TLS to
/// find roots (the Zig side registers the live frame globally), so an
/// uninitialized opaque pointer is sufficient.
fn mutator_tls() -> VMMutatorThread {
    VMMutatorThread(VMThread(OpaquePointer::UNINITIALIZED))
}

/// Initialize MMTk with the GenCopy plan and a fixed heap, bind the single
/// mutator, and spawn the GC worker thread. Idempotency is the caller's
/// responsibility (the Zig side guards this with a once-flag); calling twice
/// panics via `SINGLETON`.
#[no_mangle]
pub extern "C" fn mmtk_prizm_init(heap_size: usize) {
    let mut builder = MMTKBuilder::new();
    // GenCopy: a **generational** collector with a copying nursery and a SemiSpace
    // mature space. Two properties make it the right next step after SemiSpace:
    //
    //   * It is generational, so `mmtk_prizm_write_barrier` below stops being
    //     decorative. A nursery collection traces only the nursery, so an old->young
    //     reference is reachable *only* through the remembered set the barrier feeds.
    //     Nothing before this plan could tell a correct barrier from a no-op.
    //   * Everything still moves — nursery *and* mature — so it keeps the property
    //     that made SemiSpace the right oracle over Immix. A plan that mostly does
    //     not relocate cannot tell a binding that writes through slot addresses from
    //     one that hands back copies.
    //
    // GenImmix is the eventual production choice and, for the same reason, a weaker
    // test of this binding.
    assert!(
        builder.set_option("plan", "GenCopy"),
        "failed to set plan=GenCopy"
    );
    // The nursery is left at MMTk's default (`ProportionalBounded { min: 0.25,
    // max: 1.0 }` of the heap) — measured, not assumed: pinning it to a small absolute
    // `Bounded:1MiB,4MiB` moves the suite's runtime by under 3%.
    // One GC worker thread keeps the stop-the-world handshake single-threaded
    // and easy to reason about; prizm has one mutator, so more buys nothing yet.
    assert!(
        builder.set_option("threads", "1"),
        "failed to set threads=1"
    );
    builder
        .options
        .gc_trigger
        .set(GCTriggerSelector::FixedHeapSize(heap_size));

    let mmtk = memory_manager::mmtk_init::<PrizmVM>(&builder);
    SINGLETON
        .set(mmtk)
        .unwrap_or_else(|_| panic!("MMTk already initialized"));

    // Bind the mutator, then enable collection (spawns GC worker threads via
    // `Collection::spawn_gc_thread`). Order matters: the mutator must exist
    // before a collection can scan it.
    let mutator = memory_manager::bind_mutator(mmtk_instance(), mutator_tls());
    MUTATOR.store(Box::into_raw(mutator), Ordering::SeqCst);
    memory_manager::initialize_collection(mmtk_instance(), VMThread::UNINITIALIZED);
}

/// Allocate `size` bytes aligned to `align` and return the object start. The
/// object reference is the start address (OBJECT_REF_OFFSET = 0). The Zig side
/// writes the header and payload into the returned cell. MMTk's alloc slow path
/// may trigger a GC here (blocking until it completes) before returning.
#[no_mangle]
pub extern "C" fn mmtk_prizm_alloc(size: usize, align: usize) -> *mut u8 {
    let mutator = global_mutator();
    let addr = memory_manager::alloc::<PrizmVM>(mutator, size, align, 0, AllocationSemantics::Default);
    // Nominate the start as the object reference and record allocation metadata.
    let object = unsafe { ObjectReference::from_raw_address_unchecked(addr) };
    memory_manager::post_alloc::<PrizmVM>(mutator, object, size, AllocationSemantics::Default);
    addr.to_mut_ptr::<u8>()
}

/// The post-write barrier: record that `src`'s field at `slot` now holds `target`.
///
/// Called from Zig's `Heap.writeRef` *after* the store has landed. Under GenCopy this
/// is load-bearing rather than advisory: a nursery collection traces only the nursery,
/// so a reference from an already-promoted object into a young one is reachable only
/// through the remembered set this feeds. Miss the call and the young object is
/// collected — or moved without its referrer being updated — while `src` still names
/// it.
///
/// The fast path inside MMTk is a side-metadata log-bit load and a branch, so calling
/// this on every reference store (including nursery-to-nursery ones, which need no
/// remembering) costs little and keeps the Zig side free of plan-specific knowledge.
///
/// `target` is `0` for a non-reference: prizm's `Value` is a tagged word, and the Zig
/// side passes 0 for anything `isHeapObject()` rejects — an integer, `nil`, `true`.
/// MMTk wants `None` for those.
#[no_mangle]
pub extern "C" fn mmtk_prizm_write_barrier(src: usize, slot: usize, target: usize) {
    let mutator = global_mutator();
    let src = unsafe { ObjectReference::from_raw_address_unchecked(Address::from_usize(src)) };
    let slot = PrizmSlot::from_address(unsafe { Address::from_usize(slot) });
    let target = (target != 0).then(|| unsafe {
        ObjectReference::from_raw_address_unchecked(Address::from_usize(target))
    });
    memory_manager::object_reference_write_post::<PrizmVM>(mutator, src, slot, target);
}

/// Force a full collection now, blocking until it finishes. Nothing in prizm
/// calls this yet — MMTk collects on its own in the alloc slow path. This is the
/// hook a `GC.start` / `GC.stress` would land on.
#[no_mangle]
pub extern "C" fn mmtk_prizm_gc() {
    memory_manager::handle_user_collection_request::<PrizmVM>(mmtk_instance(), mutator_tls());
}

/// Bytes currently in use by live objects (page-granular). Lets tests observe
/// that a collection reclaimed unreachable objects.
#[no_mangle]
pub extern "C" fn mmtk_prizm_used_bytes() -> usize {
    memory_manager::used_bytes(mmtk_instance())
}
