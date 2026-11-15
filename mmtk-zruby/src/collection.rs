use crate::{
    all_mutators, mark_as_gc_worker, mmtk_instance, zruby_block_for_gc, zruby_gc_begin,
    zruby_gc_end, signal_gc_done, wait_for_world_stopped, ZRubyVM, TOTAL_GC_TIME_NS,
};
use std::sync::atomic::Ordering;
use std::sync::Mutex;
use std::thread::JoinHandle;
use std::time::Instant;
use mmtk::memory_manager;
use mmtk::util::opaque_pointer::*;
use mmtk::vm::Collection;
use mmtk::vm::GCThreadContext;
use mmtk::Mutator;

pub(crate) static GC_WORKER_JOIN_HANDLES: Mutex<Vec<JoinHandle<()>>> = Mutex::new(Vec::new());

pub struct VMCollection {}

// Documentation: https://docs.mmtk.io/api/mmtk/vm/collection/trait.Collection.html
//
// A collection is always triggered synchronously by a mutator (in MMTk's alloc
// slow path, or by an explicit request), which then blocks in `block_for_gc` and
// stops every Ractor. The GC worker runs the collection and lets them go in
// `resume_mutators`. See the handshake in `lib.rs`.
impl Collection<ZRubyVM> for VMCollection {
    fn stop_all_mutators<F>(_tls: VMWorkerThread, mut mutator_visitor: F)
    where
        F: FnMut(&'static mut Mutator<ZRubyVM>),
    {
        wait_for_world_stopped();
        // Before the first root is read: a profiler sample walking the mutator's
        // stack from another thread must finish first, and none may start after.
        unsafe { zruby_gc_begin() };
        for m in all_mutators() {
            mutator_visitor(m);
        }
    }

    fn resume_mutators(_tls: VMWorkerThread) {
        // Finalizers already ran, in `process_weak_refs`.
        unsafe { zruby_gc_end() };
        signal_gc_done();
    }

    fn block_for_gc(tls: VMMutatorThread) {
        // The whole stop-the-world span, from the mutator's side: both triggers —
        // MMTk's alloc slow path and an explicit `handle_user_collection_request`
        // (`mmtk_zruby_gc`) — park here, so this is every collection. See
        // `TOTAL_GC_TIME_NS` for why the binding times it instead of MMTk.
        let started = Instant::now();
        unsafe { zruby_block_for_gc(tls.0 .0.to_address().as_usize()) };
        TOTAL_GC_TIME_NS.fetch_add(started.elapsed().as_nanos() as u64, Ordering::Relaxed);
    }

    fn spawn_gc_thread(_tls: VMThread, ctx: GCThreadContext<ZRubyVM>) {
        match ctx {
            GCThreadContext::Worker(worker) => {
                let handle = std::thread::spawn(move || {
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
                GC_WORKER_JOIN_HANDLES.lock().unwrap().push(handle);
            }
        }
    }
}
