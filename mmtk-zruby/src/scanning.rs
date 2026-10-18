use std::ffi::c_void;

use crate::{
    mmtk_instance, zruby_clear_weak_slot, zruby_finalize_object, zruby_gc_traced, zruby_scan_object,
    zruby_scan_roots, ZRubySlot, ZRubyVM, FINALIZABLE, WEAK_SLOTS,
};
use mmtk::scheduler::GCWorker;
use mmtk::vm::ObjectTracerContext;
use mmtk::util::opaque_pointer::*;
use mmtk::util::{Address, ObjectReference};
use mmtk::vm::RootsWorkFactory;
use mmtk::vm::Scanning;
use mmtk::vm::SlotVisitor;
use mmtk::Mutator;

pub struct VMScanning {}

// A `SlotVisitor` is generic (`scan_object<SV>`), and a `RootsWorkFactory`
// collects a `Vec<Slot>` — neither can cross the C ABI directly. We bridge by
// handing Zig a monomorphized C trampoline plus an opaque pointer to the Rust
// receiver; Zig calls the trampoline once per slot with the slot's address.

/// Trampoline for object scanning: push each slot into the live `SlotVisitor`.
extern "C" fn visit_into_slot_visitor<SV: SlotVisitor<ZRubySlot>>(
    visit_ctx: *mut c_void,
    slot_addr: usize,
) {
    let sv = unsafe { &mut *(visit_ctx as *mut SV) };
    sv.visit_slot(ZRubySlot::from_address(unsafe { Address::from_usize(slot_addr) }));
}

/// Trampoline for root scanning: collect each slot into a `Vec<ZRubySlot>`.
extern "C" fn push_into_slot_vec(visit_ctx: *mut c_void, slot_addr: usize) {
    let slots = unsafe { &mut *(visit_ctx as *mut Vec<ZRubySlot>) };
    slots.push(ZRubySlot::from_address(unsafe { Address::from_usize(slot_addr) }));
}

// Documentation: https://docs.mmtk.io/api/mmtk/vm/scanning/trait.Scanning.html
impl Scanning<ZRubyVM> for VMScanning {
    fn scan_roots_in_mutator_thread(
        _tls: VMWorkerThread,
        _mutator: &'static mut Mutator<ZRubyVM>,
        mut factory: impl RootsWorkFactory<ZRubySlot>,
    ) {
        // ZRuby ignores the mutator's TLS: the VM registers itself globally, and
        // `zruby_scan_roots` enumerates its register file and the live prefix of
        // its value stack. Collect them, then hand MMTk one root work packet.
        let mut slots: Vec<ZRubySlot> = Vec::new();
        unsafe {
            zruby_scan_roots(&mut slots as *mut Vec<ZRubySlot> as *mut c_void, push_into_slot_vec);
        }
        factory.create_process_roots_work(slots);
    }

    fn scan_vm_specific_roots(_tls: VMWorkerThread, _factory: impl RootsWorkFactory<ZRubySlot>) {
        // No VM-global roots yet (the symbol/constant tables don't hold `Value`s
        // that MMTk manages). Added when `Globals` joins the root set.
    }

    fn scan_object<SV: SlotVisitor<ZRubySlot>>(
        _tls: VMWorkerThread,
        object: ObjectReference,
        slot_visitor: &mut SV,
    ) {
        unsafe {
            zruby_scan_object(
                object.to_raw_address().as_usize(),
                slot_visitor as *mut SV as *mut c_void,
                visit_into_slot_visitor::<SV>,
            );
        }
    }

    fn notify_initial_thread_scan_complete(_partial_scan: bool, _tls: VMWorkerThread) {}

    fn supports_return_barrier() -> bool {
        false
    }

    fn process_weak_refs(
        _worker: &mut GCWorker<ZRubyVM>,
        _tracer_context: impl ObjectTracerContext<ZRubyVM>,
    ) -> bool {
        // Nothing is retained, so the tracer is never touched and one round is
        // enough. A mature object a nursery collection didn't trace still counts
        // as reachable, and its weak slots were only recorded if the barrier made
        // the collection scan it.
        for slot in std::mem::take(&mut *WEAK_SLOTS.lock().unwrap()) {
            let target = unsafe { Address::from_usize(slot).load::<usize>() };
            let object = unsafe { ObjectReference::from_raw_address_unchecked(Address::from_usize(target)) };
            if !object.is_reachable() {
                unsafe { zruby_clear_weak_slot(slot) };
            } else if let Some(moved) = object.get_forwarded_object() {
                unsafe { Address::from_usize(slot).store(moved.to_raw_address().as_usize()) };
            }
        }

        // A dead object's cell is intact until the sweep, which is all a finalizer
        // reads; it must not touch other objects, or allocate. The mutator is
        // parked, so a `free` cannot race it.
        FINALIZABLE.lock().unwrap().retain_mut(|addr| {
            let object = unsafe { ObjectReference::from_raw_address_unchecked(Address::from_usize(*addr)) };
            if !object.is_reachable() {
                unsafe { zruby_finalize_object(*addr) };
                return false;
            }
            if let Some(moved) = object.get_forwarded_object() {
                *addr = moved.to_raw_address().as_usize();
            }
            true
        });

        // This runs once per collection, after every trace stage, so it is where the
        // profiler learns tracing is over, and whether this was a nursery collection,
        // which StickyImmix decides by then.
        let major = mmtk_instance()
            .get_plan()
            .generational()
            .map_or(true, |plan| !plan.is_current_gc_nursery());
        unsafe { zruby_gc_traced(major) };
        false
    }

    fn prepare_for_roots_re_scanning() {
        // ZRuby returns the same root set on every round (the mutator is parked,
        // so its registers and stack don't change during a pause), so there is
        // nothing to reset.
    }
}
