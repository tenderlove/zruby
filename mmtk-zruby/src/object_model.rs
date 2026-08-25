use crate::{
    zruby_install_identity_hash, zruby_object_size, zruby_object_size_when_copied, ZRubyVM,
};
use mmtk::util::copy::{CopySemantics, GCWorkerCopyContext};
use mmtk::util::{Address, ObjectReference};
use mmtk::vm::*;

pub struct VMObjectModel {}

/// ZRuby nominates the allocation start itself as the object reference, so the
/// ref-to-start and ref-to-header offsets are both zero.
pub const OBJECT_REF_OFFSET: usize = 0;
pub const OBJECT_HEADER_OFFSET: usize = 0;

// Documentation: https://docs.mmtk.io/api/mmtk/vm/object_model/trait.ObjectModel.html
//
// All GC metadata lives in side metadata (not the object header) — which matches
// ZRuby's design intent: `ObjectHeader` stays pure VM state with no reserved
// collector bits.
impl ObjectModel<ZRubyVM> for VMObjectModel {
    const GLOBAL_LOG_BIT_SPEC: VMGlobalLogBitSpec = VMGlobalLogBitSpec::side_first();

    // The forwarding pointer overlays `ObjectHeader.class` — the *second* word
    // (bit offset 64), not the first. `in_header(0)` would land on `bits`, whose
    // low byte is the `layout` tag, and that byte is the one thing a from-space
    // object still has to be able to answer for: `get_current_size` reads it back
    // through `zruby_object_size` to size the cell. Overlaying `class` instead
    // leaves the tag readable for the whole forwarding operation.
    //
    // Safe because a from-space object's class is dead information by the time
    // anything is written: `object_forwarding::forward_object` runs `copy` first —
    // which memcpy's the original `class` into the new cell — and only then stores
    // the pointer into the old header. Nothing reads a forwarded object's `class`
    // afterwards; the trace reads the forwarding pointer and scans the new cell.
    //
    // Note this is the one place the "no collector bits in ZRuby's header" claim
    // in `object.zig` bends, and it does not bend far: the word is only a
    // forwarding pointer while the object is in from-space and already unreachable
    // by the mutator. Side metadata is not an option for this particular spec —
    // it is a full word per object, so its side table would need a 1:1 shadow of
    // the address space, and MMTk aborts trying to reserve it. Every *other* spec
    // below is genuinely on the side.
    const LOCAL_FORWARDING_POINTER_SPEC: VMLocalForwardingPointerSpec =
        VMLocalForwardingPointerSpec::in_header(64);
    const LOCAL_FORWARDING_BITS_SPEC: VMLocalForwardingBitsSpec =
        VMLocalForwardingBitsSpec::side_first();
    const LOCAL_MARK_BIT_SPEC: VMLocalMarkBitSpec =
        VMLocalMarkBitSpec::side_after(Self::LOCAL_FORWARDING_BITS_SPEC.as_spec());
    const LOCAL_LOS_MARK_NURSERY_SPEC: VMLocalLOSMarkNurserySpec =
        VMLocalLOSMarkNurserySpec::side_after(Self::LOCAL_MARK_BIT_SPEC.as_spec());

    /// The pinning bit — "this object must not be relocated". On the side, like
    /// everything but the forwarding pointer, and last in the chain so adding it
    /// did not renumber the others.
    ///
    /// Only `ImmixSpace` honours it. `CopySpace::pin_object` returns `false`, which
    /// is why the plan is StickyImmix rather than GenCopy: a copying nursery cannot
    /// promise not to move something. See `docs/extensions.md`.
    const LOCAL_PINNING_BIT_SPEC: VMLocalPinningBitSpec =
        VMLocalPinningBitSpec::side_after(Self::LOCAL_LOS_MARK_NURSERY_SPEC.as_spec());

    const OBJECT_REF_OFFSET_LOWER_BOUND: isize = OBJECT_REF_OFFSET as isize;

    /// Relocate one object: reserve a cell in to-space, copy the bytes across
    /// verbatim, and hand back the new reference.
    ///
    /// A verbatim `copy_nonoverlapping` carries the payload because ZRuby's cells
    /// are self-contained and position-independent. A cell is a header plus either
    /// fixed `Value` fields or inline payload (a string's chars, an array buffer's
    /// slots, a const table's entries) addressed as `self + sizeof(Header)`, so
    /// nothing in a cell encodes its own address and there is no interior pointer to
    /// patch. The *references* the cell holds are patched later, by the plan's own
    /// trace, through the slots `zruby_scan_object` hands back.
    ///
    /// The one thing that is not verbatim is the identity hash. An object whose hash
    /// has been observed is still deriving it from its address, so the destination is
    /// reserved a word longer and the pre-move value is written into it here — this
    /// is the last point at which `from`'s address still means anything. See
    /// `object.identityHash` on the Zig side.
    ///
    /// Reading the from-object's header is safe throughout: the forwarding pointer
    /// overlays `class`, not `bits`, exactly so the layout tag and flags stay
    /// readable for the whole operation (see `LOCAL_FORWARDING_POINTER_SPEC` above).
    fn copy(
        from: ObjectReference,
        semantics: CopySemantics,
        copy_context: &mut GCWorkerCopyContext<ZRubyVM>,
    ) -> ObjectReference {
        let bytes = Self::get_current_size(from);
        let copy_bytes = Self::get_size_when_copied(from);
        let dst = copy_context.alloc_copy(
            from,
            copy_bytes,
            Self::get_align_when_copied(from),
            Self::get_align_offset_when_copied(from),
            semantics,
        );
        unsafe {
            std::ptr::copy_nonoverlapping::<u8>(
                from.to_raw_address().to_ptr(),
                dst.to_mut_ptr(),
                bytes,
            );
        }
        if copy_bytes != bytes {
            unsafe {
                zruby_install_identity_hash(
                    dst.as_usize(),
                    from.to_raw_address().as_usize(),
                );
            }
        }
        let to = Self::get_reference_when_copied_to(from, dst);
        copy_context.post_copy(to, copy_bytes, semantics);
        to
    }

    /// MarkCompact's path, and only MarkCompact's: it reserves the destination
    /// region up front and copies in a separate pass, where SemiSpace and Immix
    /// both go through `copy` above. Left unimplemented deliberately rather than
    /// by omission — implementing it would be dead code under every plan ZRuby
    /// runs, and a panic here is a clear signal that the plan changed.
    ///
    /// If ZRuby ever does run MarkCompact, this has to grow the destination the
    /// same way `copy` does and call `zruby_install_identity_hash`, or a hashed
    /// object silently changes its hash on relocation.
    fn copy_to(_from: ObjectReference, _to: ObjectReference, _region: Address) -> Address {
        unimplemented!("copy_to is MarkCompact-only; ZRuby runs SemiSpace")
    }

    // ZRuby's object cells are variable-length (inline string chars, inline
    // array slots), so the size lives in the VM, not in a constant. Delegates to
    // the Zig `sizeOf` over the C ABI.
    fn get_current_size(object: ObjectReference) -> usize {
        unsafe { zruby_object_size(object.to_raw_address().as_usize()) }
    }

    /// A word larger than `get_current_size` exactly when the move has to
    /// materialize a deferred identity hash — see `copy` above.
    fn get_size_when_copied(object: ObjectReference) -> usize {
        unsafe { zruby_object_size_when_copied(object.to_raw_address().as_usize()) }
    }

    /// Every ZRuby cell is a `[]u64` and holds `Value`s, so 8 everywhere — the same
    /// alignment `mmtk_zruby_alloc` is handed on the mutator path (`mmtk_ffi.alignment`).
    fn get_align_when_copied(_object: ObjectReference) -> usize {
        8
    }

    /// No offset: the object reference *is* the allocation start
    /// (`OBJECT_REF_OFFSET == 0`), so there is no header to align past.
    fn get_align_offset_when_copied(_object: ObjectReference) -> usize {
        0
    }

    fn get_reference_when_copied_to(_from: ObjectReference, to: Address) -> ObjectReference {
        // Same nomination rule as `mmtk_zruby_alloc`: the start is the reference.
        unsafe { ObjectReference::from_raw_address_unchecked(to) }
    }

    fn get_type_descriptor(_reference: ObjectReference) -> &'static [i8] {
        unimplemented!()
    }

    fn ref_to_object_start(object: ObjectReference) -> Address {
        object.to_raw_address().sub(OBJECT_REF_OFFSET)
    }

    fn ref_to_header(object: ObjectReference) -> Address {
        object.to_raw_address().sub(OBJECT_HEADER_OFFSET)
    }

    fn dump_object(_object: ObjectReference) {
        unimplemented!()
    }
}
