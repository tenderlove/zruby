use crate::{all_mutators, is_gc_worker, ZRubyVM, MUTATORS};
use mmtk::util::opaque_pointer::*;
use mmtk::vm::ActivePlan;
use mmtk::Mutator;

pub struct VMActivePlan {}

// Documentation: https://docs.mmtk.io/api/mmtk/vm/active_plan/trait.ActivePlan.html
//
// One mutator per Ractor, kept in `MUTATORS`.
impl ActivePlan<ZRubyVM> for VMActivePlan {
    fn number_of_mutators() -> usize {
        MUTATORS.lock().unwrap().len()
    }

    fn is_mutator(_tls: VMThread) -> bool {
        !is_gc_worker()
    }

    fn mutator(tls: VMMutatorThread) -> &'static mut Mutator<ZRubyVM> {
        all_mutators()
            .into_iter()
            .find(|m| m.mutator_tls == tls)
            .expect("no mutator bound for this thread")
    }

    fn mutators<'a>() -> Box<dyn Iterator<Item = &'a mut Mutator<ZRubyVM>> + 'a> {
        Box::new(all_mutators().into_iter())
    }
}
