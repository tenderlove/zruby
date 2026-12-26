//! C ABI exposed to the Zig side. Signatures are tailored for Zig (plain
//! integers and pointers) rather than MMTk's `VMThread`-typed helpers.
#![allow(clippy::not_unsafe_ptr_arg_deref)]


use mmtk::memory_manager;
use mmtk::util::alloc::AllocatorInfo;
use mmtk::util::options::GCTriggerSelector;
use mmtk::util::opaque_pointer::*;
use mmtk::util::{Address, ObjectReference};
use mmtk::AllocationSemantics;
use mmtk::MMTKBuilder;

use mmtk::Mutator;

use crate::{mmtk_instance, ZRubySlot, ZRubyVM, MUTATORS, SINGLETON};

fn mutator<'a>(m: *mut Mutator<ZRubyVM>) -> &'a mut Mutator<ZRubyVM> {
    unsafe { &mut *m }
}

/// Initialize MMTk with the StickyImmix plan and a fixed heap, and spawn the GC
/// worker thread. Mutators are bound per Ractor with `mmtk_zruby_bind_mutator`. Idempotency is the caller's
/// responsibility (the Zig side guards this with a once-flag); calling twice
/// panics via `SINGLETON`.
#[no_mangle]
pub extern "C" fn mmtk_zruby_init(heap_size: usize) {
    let mut builder = MMTKBuilder::new();
    // StickyImmix: generational, moving, and — the reason it replaced GenCopy —
    // **pinnable**.
    //
    //   * Generational, so `mmtk_zruby_write_barrier` stays load-bearing. A nursery
    //     collection traces only the nursery, so an old->young reference is
    //     reachable *only* through the remembered set the barrier feeds. Nothing
    //     weaker can tell a correct barrier from a no-op.
    //   * Pinnable. MMTk implements object pinning in `ImmixSpace` alone;
    //     `CopySpace::pin_object` returns `false`, so GenCopy's nursery and
    //     SemiSpace mature region could never honour a pin. StickyImmix allocates
    //     young *and* old into one `ImmixSpace`, so both are pinnable. A C
    //     extension holding a raw pointer across a collection needs this, and the
    //     capability lands before the ABI that depends on it
    //     (`docs/extensions.md`).
    //
    // What this gives up is motion pressure: Immix relocates opportunistically and
    // mostly leaves objects alone, where GenCopy copied every survivor. A plan that
    // does not move cannot distinguish a binding that writes through slot addresses
    // from one that hands back copies — so that job now belongs entirely to the Zig
    // collector under `-Dgc-stress`, which relocates every survivor at
    // every allocation and is more hostile than any MMTk plan. The two collectors
    // divide the labour: MMTk consumes the barriers and the pins, the Zig collector
    // proves motion correctness.
    assert!(
        builder.set_option("plan", "StickyImmix"),
        "failed to set plan=StickyImmix"
    );
    // The nursery is left at MMTk's default (`ProportionalBounded { min: 0.25,
    // max: 1.0 }` of the heap) — measured, not assumed: pinning it to a small absolute
    // `Bounded:1MiB,4MiB` moves the suite's runtime by under 3%.
    // One GC worker thread for now.
    assert!(
        builder.set_option("threads", "1"),
        "failed to set threads=1"
    );
    // `GC.start`, and the collection that empties the heap behind a finished
    // `Process`, have to reach mature garbage too.
    assert!(
        builder.set_option("full_heap_system_gc", "true"),
        "failed to set full_heap_system_gc=true"
    );
    builder
        .options
        .gc_trigger
        .set(GCTriggerSelector::DynamicHeapSize(heap_size, heap_size * 16));

    let mmtk = memory_manager::mmtk_init::<ZRubyVM>(&builder);
    SINGLETON
        .set(mmtk)
        .unwrap_or_else(|_| panic!("MMTk already initialized"));

    // Spawns the GC worker threads via `Collection::spawn_gc_thread`.
    memory_manager::initialize_collection(mmtk_instance(), VMThread::UNINITIALIZED);
}

/// Bind a mutator for one Ractor. `tls` is its `Heap`, which `zruby_block_for_gc`
/// gets back. Must not be called during a pause.
#[no_mangle]
pub extern "C" fn mmtk_zruby_bind_mutator(tls: usize) -> *mut Mutator<ZRubyVM> {
    let tls = VMMutatorThread(VMThread(OpaquePointer::from_address(unsafe { Address::from_usize(tls) })));
    let m = Box::into_raw(memory_manager::bind_mutator(mmtk_instance(), tls));
    MUTATORS.lock().unwrap().push(m as usize);
    m
}

#[no_mangle]
pub extern "C" fn mmtk_zruby_destroy_mutator(m: *mut Mutator<ZRubyVM>) {
    MUTATORS.lock().unwrap().retain(|&x| x != m as usize);
    memory_manager::destroy_mutator(mutator(m));
    drop(unsafe { Box::from_raw(m) });
}

/// Called by the Ractor leading a stop once every Ractor is parked: the worker
/// collects, and this returns when it is done.
#[no_mangle]
pub extern "C" fn mmtk_zruby_collect_stopped() {
    crate::world_stopped_until_gc_done();
}

/// Byte offset from `*mut Mutator<ZRubyVM>` to its `BumpPointer` for default
/// allocations, or `usize::MAX` if no bump-pointer fast path applies.
/// The Zig fast path skips `post_alloc`, which is a no-op for `ImmixSpace` while
/// `mmtk`'s `vo_bit` feature is disabled.
#[no_mangle]
pub extern "C" fn mmtk_zruby_bump_pointer_offset() -> usize {
    let selector = memory_manager::get_allocator_mapping(
        mmtk_instance(),
        AllocationSemantics::Default,
    );
    match AllocatorInfo::new::<ZRubyVM>(selector) {
        AllocatorInfo::BumpPointer {
            bump_pointer_offset,
        } => bump_pointer_offset,
        _ => usize::MAX,
    }
}

/// Largest allocation (in bytes) the default allocator handles before routing to LOS.
#[no_mangle]
pub extern "C" fn mmtk_zruby_max_non_los_bytes() -> usize {
    mmtk_instance()
        .get_plan()
        .constraints()
        .max_non_los_default_alloc_bytes
}

/// Allocate `size` bytes aligned to `align` and return the object start. The
/// object reference is the start address (OBJECT_REF_OFFSET = 0). The Zig side
/// writes the header and payload into the returned cell. MMTk's alloc slow path
/// may trigger a GC here (blocking until it completes) before returning.
#[no_mangle]
pub extern "C" fn mmtk_zruby_alloc(m: *mut Mutator<ZRubyVM>, size: usize, align: usize) -> *mut u8 {
    let mutator = mutator(m);
    // An object larger than the plan's max non-LOS size cannot fit in an Immix block, so
    // it must go to the large-object space. Without this the Immix allocator loops trying
    // to acquire a block big enough and overflows the C stack — the failure mode for a
    // deep backtrace or any other large allocation.
    let semantics = if size > mmtk_instance().get_plan().constraints().max_non_los_default_alloc_bytes {
        AllocationSemantics::Los
    } else {
        AllocationSemantics::Default
    };
    let addr = memory_manager::alloc::<ZRubyVM>(mutator, size, align, 0, semantics);
    // Nominate the start as the object reference and record allocation metadata.
    let object = unsafe { ObjectReference::from_raw_address_unchecked(addr) };
    memory_manager::post_alloc::<ZRubyVM>(mutator, object, size, semantics);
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
/// `target` is `0` for a non-reference: ZRuby's `Value` is a tagged word, and the Zig
/// side passes 0 for anything `isHeapObject()` rejects — an integer, `nil`, `true`.
/// MMTk wants `None` for those.
#[no_mangle]
pub extern "C" fn mmtk_zruby_write_barrier(m: *mut Mutator<ZRubyVM>, src: usize, slot: usize, target: usize) {
    let mutator = mutator(m);
    let src = unsafe { ObjectReference::from_raw_address_unchecked(Address::from_usize(src)) };
    let slot = ZRubySlot::from_address(unsafe { Address::from_usize(slot) });
    let target = (target != 0).then(|| unsafe {
        ObjectReference::from_raw_address_unchecked(Address::from_usize(target))
    });
    memory_manager::object_reference_write_post::<ZRubyVM>(mutator, src, slot, target);
}

/// Force a full collection now from mutator `m`, blocking until it finishes:
/// `GC.start`.
#[no_mangle]
pub extern "C" fn mmtk_zruby_gc(m: *mut Mutator<ZRubyVM>) {
    let tls = mutator(m).mutator_tls;
    mmtk_instance().handle_user_collection_request(tls, true, false);
}

/// Called from `zruby_scan_object` for each weak slot of the object being scanned.
#[no_mangle]
pub extern "C" fn mmtk_zruby_record_weak_slot(slot: usize) {
    crate::WEAK_SLOTS.lock().unwrap().push(slot);
}

/// Add `object` to the objects `process_weak_refs` finalizes once they die.
///
/// Called from the Zig side at construction, for an object that owns native state
/// (a data object with a `free`, a Regexp, an autoclosing IO). Not MMTk's
/// finalizer table: that resurrects the object and traces everything it reaches,
/// which can include dead objects whose referents an earlier collection already
/// reclaimed. Finalizing during the weak pass needs only the object's own cell,
/// which is still intact until the sweep.
#[no_mangle]
pub extern "C" fn mmtk_zruby_register_finalizer(object: usize) {
    crate::FINALIZABLE.lock().unwrap().push(object);
}

/// The address `object` moved to in this collection, or its own if it hasn't moved.
/// Only for the GC worker, while tracing.
#[no_mangle]
pub extern "C" fn mmtk_zruby_forwarded(object: usize) -> usize {
    let object = unsafe { ObjectReference::from_raw_address_unchecked(Address::from_usize(object)) };
    object.get_forwarded_object().map_or(object, |moved| moved).to_raw_address().as_usize()
}

/// Bytes currently in use by live objects (page-granular). Lets tests observe
/// that a collection reclaimed unreachable objects.
#[no_mangle]
pub extern "C" fn mmtk_zruby_used_bytes() -> usize {
    memory_manager::used_bytes(mmtk_instance())
}

/// Nanoseconds spent stopped for collection, ever — the counter behind
/// `GC.total_time`. Accumulated in `Collection::block_for_gc`, which every
/// collection passes through.
#[no_mangle]
pub extern "C" fn mmtk_zruby_total_gc_time_ns() -> u64 {
    crate::total_gc_time_ns()
}

#[no_mangle]
pub extern "C" fn mmtk_zruby_enable_gc() -> bool {
    crate::GC_DISABLED.swap(false, std::sync::atomic::Ordering::AcqRel)
}

#[no_mangle]
pub extern "C" fn mmtk_zruby_disable_gc() -> bool {
    crate::GC_DISABLED.swap(true, std::sync::atomic::Ordering::AcqRel)
}

#[no_mangle]
pub extern "C" fn mmtk_zruby_gc_count() -> u64 {
    crate::gc_count()
}

#[no_mangle]
pub extern "C" fn mmtk_zruby_before_fork() {
    mmtk_instance().prepare_to_fork();
    let handles = {
        let mut guard = crate::collection::GC_WORKER_JOIN_HANDLES.lock().unwrap();
        std::mem::take(&mut *guard)
    };
    for handle in handles {
        let _ = handle.join();
    }
}

#[no_mangle]
pub extern "C" fn mmtk_zruby_after_fork() {
    let tls = VMThread(OpaquePointer::UNINITIALIZED);
    mmtk_instance().after_fork(tls);
}
