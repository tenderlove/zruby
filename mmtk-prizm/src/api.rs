//! C ABI exposed to the Zig side. Signatures are tailored for Zig (plain
//! integers and pointers) rather than MMTk's `VMThread`-typed helpers.
#![allow(clippy::not_unsafe_ptr_arg_deref)]

use std::sync::atomic::Ordering;

use mmtk::memory_manager;
use mmtk::util::options::GCTriggerSelector;
use mmtk::util::opaque_pointer::*;
use mmtk::util::ObjectReference;
use mmtk::AllocationSemantics;
use mmtk::MMTKBuilder;

use crate::{global_mutator, mmtk_instance, PrizmVM, MUTATOR, SINGLETON};

/// The dummy TLS for prizm's single mutator. prizm does not use MMTk's TLS to
/// find roots (the Zig side registers the live frame globally), so an
/// uninitialized opaque pointer is sufficient.
fn mutator_tls() -> VMMutatorThread {
    VMMutatorThread(VMThread(OpaquePointer::UNINITIALIZED))
}

/// Initialize MMTk with the MarkSweep plan and a fixed heap, bind the single
/// mutator, and spawn the GC worker thread. Idempotency is the caller's
/// responsibility (the Zig side guards this with a once-flag); calling twice
/// panics via `SINGLETON`.
#[no_mangle]
pub extern "C" fn mmtk_prizm_init(heap_size: usize) {
    let mut builder = MMTKBuilder::new();
    // MarkSweep: non-moving tracing collector, matching prizm's in-Zig oracle.
    assert!(
        builder.set_option("plan", "MarkSweep"),
        "failed to set plan=MarkSweep"
    );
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
