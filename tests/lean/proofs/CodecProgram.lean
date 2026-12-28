import PionProofs.CodecRefine
import PionProofs.CodecProofs
open PionLean.Sem Aeneas Aeneas.Std
/-! What the proofs about the model say about the program: `codec`. -/
namespace PionProofs.CodecP
open codec
variable {Γ : Ctx} {H : Heap}

theorem optSame {H : Heap} {F : Locs} {a b : Option U64} (h : Rep.rel H F a b) : a = b := by
  cases a <;> cases b <;> first | rfl | exact h.elim | exact congrArg some h

/-- Encoding a valid descriptor succeeds and decoding gives it back. -/
theorem pack_unpack_program {d : Desc} (hd : Desc.valid d) :
    Triple Γ (Px.codec.pack d) H fun r H' => Heap.To .none H H' ∧
      ∃ raw, r = some raw ∧ Triple Γ (Px.codec.unpack raw) H' fun d' H'' => Heap.To .none H' H'' ∧ d' = d := by
  obtain ⟨raw, hp, hu⟩ := pack_unpack_roundtrip d hd
  refine Triple.mono (Px.codec.pack.ref.same optSame) ?_
  rintro b H' ⟨ht, hb⟩
  obtain rfl : some raw = b := Refines.okInj (hp.symm.trans hb)
  refine ⟨ht, raw, rfl, Triple.mono Px.codec.unpack.ref.same ?_⟩
  rintro d' H'' ⟨ht', hd'⟩
  exact ⟨ht', Refines.okInj (hd'.symm.trans hu)⟩

/-- A descriptor with any out-of-range field is rejected. -/
theorem pack_rejects_invalid_program {d : Desc} (hd : ¬ Desc.valid d) :
    Triple Γ (Px.codec.pack d) H fun r H' => Heap.To .none H H' ∧ r = none := by
  refine Triple.mono (Px.codec.pack.ref.same optSame) ?_
  rintro b H' ⟨ht, hb⟩
  exact ⟨ht, Refines.okInj (hb.symm.trans (pack_rejects_invalid d hd))⟩

/-- `restrict_rights` intersects the rights with `mask` and keeps every other field. -/
theorem restrict_rights_program {raw mask : U64} :
    Triple Γ (Px.codec.restrict_rights raw mask) H fun raw' H' => Heap.To .none H H' ∧
      ∃ d d', unpack raw = .ok d ∧ unpack raw' = .ok d' ∧ d'.tag = d.tag ∧ d'.badge = d.badge ∧ d'.pfn = d.pfn ∧
        d'.rights.bv = d.rights.bv &&& mask.bv ∧ d'.rights.val ≤ d.rights.val := by
  obtain ⟨raw', d, d', hr, h⟩ := restrict_rights_preserves_other_fields raw mask
  refine Triple.mono Px.codec.restrict_rights.ref.same ?_
  rintro b H' ⟨ht, hb⟩
  obtain rfl : raw' = b := Refines.okInj (hr.symm.trans hb)
  exact ⟨ht, d, d', h⟩
end PionProofs.CodecP
