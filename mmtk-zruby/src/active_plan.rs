use crate::{global_mutator, is_gc_worker, ZRubyVM};
use mmtk::util::opaque_pointer::*;
use mmtk::vm::ActivePlan;
use mmtk::Mutator;

pub struct VMActivePlan {}

// Documentation: https://docs.mmtk.io/api/mmtk/vm/active_plan/trait.ActivePlan.html
//
// ZRuby has exactly one mutator today, held in the global `MUTATOR`. Every method
// here reports that single mutator. When a real thread model arrives, these grow
// into a mutator registry.
impl ActivePlan<ZRubyVM> for VMActivePlan {
    fn number_of_mutators() -> usize {
        1
    }

    fn is_mutator(_tls: VMThread) -> bool {
        !is_gc_worker()
    }

    fn mutator(_tls: VMMutatorThread) -> &'static mut Mutator<ZRubyVM> {
        global_mutator()
    }

    fn mutators<'a>() -> Box<dyn Iterator<Item = &'a mut Mutator<ZRubyVM>> + 'a> {
        Box::new(std::iter::once(global_mutator()))
    }
}
