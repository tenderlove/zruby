use crate::{global_mutator, is_gc_worker, PrizmVM};
use mmtk::util::opaque_pointer::*;
use mmtk::vm::ActivePlan;
use mmtk::Mutator;

pub struct VMActivePlan {}

// Documentation: https://docs.mmtk.io/api/mmtk/vm/active_plan/trait.ActivePlan.html
//
// prizm has exactly one mutator today, held in the global `MUTATOR`. Every method
// here reports that single mutator. When a real thread model arrives, these grow
// into a mutator registry.
impl ActivePlan<PrizmVM> for VMActivePlan {
    fn number_of_mutators() -> usize {
        1
    }

    fn is_mutator(_tls: VMThread) -> bool {
        !is_gc_worker()
    }

    fn mutator(_tls: VMMutatorThread) -> &'static mut Mutator<PrizmVM> {
        global_mutator()
    }

    fn mutators<'a>() -> Box<dyn Iterator<Item = &'a mut Mutator<PrizmVM>> + 'a> {
        Box::new(std::iter::once(global_mutator()))
    }
}
