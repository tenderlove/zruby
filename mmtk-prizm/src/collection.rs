use crate::{
    block_until_gc_done, global_mutator, mark_as_gc_worker, mmtk_instance, prizm_finalize_object,
    signal_gc_done, PrizmVM,
};
use mmtk::memory_manager;
use mmtk::util::opaque_pointer::*;
use mmtk::vm::Collection;
use mmtk::vm::GCThreadContext;
use mmtk::Mutator;

pub struct VMCollection {}

// Documentation: https://docs.mmtk.io/api/mmtk/vm/collection/trait.Collection.html
//
// prizm is single-mutator. A collection is always triggered synchronously by the
// mutator (in MMTk's alloc slow path, or by an explicit request), which then
// parks in `block_for_gc`. The single GC worker thread runs the collection and
// unparks the mutator via `resume_mutators`. See the handshake in `lib.rs`.
impl Collection<PrizmVM> for VMCollection {
    fn stop_all_mutators<F>(_tls: VMWorkerThread, mut mutator_visitor: F)
    where
        F: FnMut(&'static mut Mutator<PrizmVM>),
    {
        // The one mutator is already stopped (parked in `block_for_gc`). Hand it
        // to MMTk so its stack — prizm's registered VM roots — can be scanned.
        mutator_visitor(global_mutator());
    }

    fn resume_mutators(_tls: VMWorkerThread) {
        // Run VM finalizers before unparking. Every object MMTk hands back here
        // was found unreachable this cycle and then resurrected by the finalizer
        // processor, so its cell is intact and readable — and it dies for real at
        // the next collection.
        //
        // This is the right thread and the right moment for two reasons. The
        // mutator is still parked, so a `free` cannot race it; and the collection
        // is over, so `prizm_finalize_object` runs against post-forwarding
        // addresses. Doing it on the mutator instead would mean polling, and
        // polling means either a check on every allocation or a leak that lasts
        // until the next one.
        //
        // A finalizer must not allocate. Nothing in `object.finalize` does: the
        // only arm with a body hands a raw pointer to the extension's `free`.
        while let Some(object) =
            memory_manager::get_finalized_object::<PrizmVM>(mmtk_instance())
        {
            unsafe { prizm_finalize_object(object.to_raw_address().as_usize()) };
        }
        signal_gc_done();
    }

    fn block_for_gc(_tls: VMMutatorThread) {
        block_until_gc_done();
    }

    fn spawn_gc_thread(_tls: VMThread, ctx: GCThreadContext<PrizmVM>) {
        match ctx {
            GCThreadContext::Worker(worker) => {
                std::thread::spawn(move || {
                    // Before any GC work runs, so `is_mutator` can tell this thread from
                    // the mutator. The TLS below cannot: it is the same uninitialized
                    // opaque pointer the mutator carries.
                    mark_as_gc_worker();
                    // GC worker threads have their own dummy TLS; prizm never
                    // dereferences it. `run` blocks, processing GC work until
                    // the process exits.
                    let tls = VMWorkerThread(VMThread(OpaquePointer::UNINITIALIZED));
                    memory_manager::start_worker(mmtk_instance(), tls, worker);
                });
            }
        }
    }
}
