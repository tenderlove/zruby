use std::ffi::c_void;

use crate::{prizm_scan_object, prizm_scan_roots, PrizmSlot, PrizmVM};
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
extern "C" fn visit_into_slot_visitor<SV: SlotVisitor<PrizmSlot>>(
    visit_ctx: *mut c_void,
    slot_addr: usize,
) {
    let sv = unsafe { &mut *(visit_ctx as *mut SV) };
    sv.visit_slot(PrizmSlot::from_address(unsafe { Address::from_usize(slot_addr) }));
}

/// Trampoline for root scanning: collect each slot into a `Vec<PrizmSlot>`.
extern "C" fn push_into_slot_vec(visit_ctx: *mut c_void, slot_addr: usize) {
    let slots = unsafe { &mut *(visit_ctx as *mut Vec<PrizmSlot>) };
    slots.push(PrizmSlot::from_address(unsafe { Address::from_usize(slot_addr) }));
}

// Documentation: https://docs.mmtk.io/api/mmtk/vm/scanning/trait.Scanning.html
impl Scanning<PrizmVM> for VMScanning {
    fn scan_roots_in_mutator_thread(
        _tls: VMWorkerThread,
        _mutator: &'static mut Mutator<PrizmVM>,
        mut factory: impl RootsWorkFactory<PrizmSlot>,
    ) {
        // prizm ignores the mutator's TLS: the VM registers itself globally, and
        // `prizm_scan_roots` enumerates its register file and the live prefix of
        // its value stack. Collect them, then hand MMTk one root work packet.
        let mut slots: Vec<PrizmSlot> = Vec::new();
        unsafe {
            prizm_scan_roots(&mut slots as *mut Vec<PrizmSlot> as *mut c_void, push_into_slot_vec);
        }
        factory.create_process_roots_work(slots);
    }

    fn scan_vm_specific_roots(_tls: VMWorkerThread, _factory: impl RootsWorkFactory<PrizmSlot>) {
        // No VM-global roots yet (the symbol/constant tables don't hold `Value`s
        // that MMTk manages). Added when `Globals` joins the root set.
    }

    fn scan_object<SV: SlotVisitor<PrizmSlot>>(
        _tls: VMWorkerThread,
        object: ObjectReference,
        slot_visitor: &mut SV,
    ) {
        unsafe {
            prizm_scan_object(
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

    fn prepare_for_roots_re_scanning() {
        // prizm returns the same root set on every round (the mutator is parked,
        // so its registers and stack don't change during a pause), so there is
        // nothing to reset.
    }
}
