use crate::{
    block_until_gc_done, global_mutator, mark_as_gc_worker, mmtk_instance, zruby_finalize_object,
    zruby_gc_begin, zruby_gc_end,
    signal_gc_done, ZRubyVM, TOTAL_GC_TIME_NS,
};
use std::sync::atomic::Ordering;
use std::time::Instant;
use mmtk::memory_manager;
use mmtk::util::opaque_pointer::*;
use mmtk::vm::Collection;
use mmtk::vm::GCThreadContext;
use mmtk::Mutator;

pub struct VMCollection {}

// Documentation: https://docs.mmtk.io/api/mmtk/vm/collection/trait.Collection.html
//
// ZRuby is single-mutator. A collection is always triggered synchronously by the
// mutator (in MMTk's alloc slow path, or by an explicit request), which then
// parks in `block_for_gc`. The single GC worker thread runs the collection and
// unparks the mutator via `resume_mutators`. See the handshake in `lib.rs`.
impl Collection<ZRubyVM> for VMCollection {
    fn stop_all_mutators<F>(_tls: VMWorkerThread, mut mutator_visitor: F)
    where
        F: FnMut(&'static mut Mutator<ZRubyVM>),
    {
        // Before the first root is read: a profiler sample walking the mutator's
        // stack from another thread must finish first, and none may start after.
        unsafe { zruby_gc_begin() };
        // The one mutator is already stopped (parked in `block_for_gc`). Hand it
        // to MMTk so its stack — ZRuby's registered VM roots — can be scanned.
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
        // is over, so `zruby_finalize_object` runs against post-forwarding
        // addresses. Doing it on the mutator instead would mean polling, and
        // polling means either a check on every allocation or a leak that lasts
        // until the next one.
        //
        // A finalizer must not allocate. Nothing in `object.finalize` does: the
        // only arm with a body hands a raw pointer to the extension's `free`.
        while let Some(object) =
            memory_manager::get_finalized_object::<ZRubyVM>(mmtk_instance())
        {
            unsafe { zruby_finalize_object(object.to_raw_address().as_usize()) };
        }
        unsafe { zruby_gc_end() };
        signal_gc_done();
    }

    fn block_for_gc(_tls: VMMutatorThread) {
        // The whole stop-the-world span, from the mutator's side: both triggers —
        // MMTk's alloc slow path and an explicit `handle_user_collection_request`
        // (`mmtk_zruby_gc`) — park here, so this is every collection. See
        // `TOTAL_GC_TIME_NS` for why the binding times it instead of MMTk.
        let started = Instant::now();
        block_until_gc_done();
        TOTAL_GC_TIME_NS.fetch_add(started.elapsed().as_nanos() as u64, Ordering::Relaxed);
    }

    fn spawn_gc_thread(_tls: VMThread, ctx: GCThreadContext<ZRubyVM>) {
        match ctx {
            GCThreadContext::Worker(worker) => {
                std::thread::spawn(move || {
                    // Before any GC work runs, so `is_mutator` can tell this thread from
                    // the mutator. The TLS below cannot: it is the same uninitialized
                    // opaque pointer the mutator carries.
                    mark_as_gc_worker();
                    // GC worker threads have their own dummy TLS; ZRuby never
                    // dereferences it. `run` blocks, processing GC work until
                    // the process exits.
                    let tls = VMWorkerThread(VMThread(OpaquePointer::UNINITIALIZED));
                    memory_manager::start_worker(mmtk_instance(), tls, worker);
                });
            }
        }
    }
}
