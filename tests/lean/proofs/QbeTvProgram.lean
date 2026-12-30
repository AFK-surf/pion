import Px.QbeTv
import PionProofs.QbeTvRefine
import PionProofs.QbeTvProofs
import PionProofs.QbeTvLoadProofs
/-! What the proofs about the model say about the program: `qbe_tv` on its real functions. -/
open PionLean.Sem Aeneas Aeneas.Std
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.codes] {H : Heap} {S T : Locs} {src tgt : qbe_tv.Func}
  {s t : Pt.qbe_tv.Func}

namespace PionProofs.QbeTvP
/-- **End-to-end soundness of the translation validator**: if the program `validate_fn` accepts the functions that are at `s`
and `t`, every terminating run of the first is matched by a run of the second with the same outcome. -/
theorem validate_fn_program (hs : H.rep S src s) (ht : H.rep T tgt t) :
    Triple Γ (Px.qbe_tv.validate_fn s t) H fun b H' => Heap.To .none H H' ∧ (b = true →
      ∀ {W : Type} (oracle : WorldOracle W) (args : List (BitVec 64)) (w0 : W) (fuel : Nat) (res : TermOutcome W),
        evalFunc src oracle args w0 fuel = some res → ∃ fuel', evalFunc tgt oracle args w0 fuel' = some res) := by
  haveI : Γ.HasCode Px.qbe_tv.«codes 1» :=
    PionProofs.QbeTvP.hasCode_of_subset (ds := Px.qbe_tv.codes) (by
      intro c hc; simp [Px.qbe_tv.codes, hc])
  refine Triple.mono (Px.qbe_tv.validate_fn.ref hs ht).same ?_
  rintro b H' ⟨h, hb⟩
  exact ⟨h, fun e _ oracle args w0 fuel res => validate_fn_sound src tgt oracle args w0 fuel res (e ▸ hb)⟩
end PionProofs.QbeTvP

namespace PionProofs.QbeTvLoad
open PionProofs.QbeTvP
/-- **End-to-end soundness of `validate_load_fn`** for the program, over every oracle whose memory is coherent. -/
theorem validate_load_fn_program (hs : H.rep S src s) (ht : H.rep T tgt t) :
    Triple Γ (Px.qbe_tv.validate_load_fn s t) H fun b H' => Heap.To .none H H' ∧ (b = true →
      ∀ {W : Type} (oracle : WorldOracle W), MemCoherentOracle oracle →
        ∀ (args : List (BitVec 64)) (w0 : W) (fuel : Nat) (res : TermOutcome W),
        evalFunc src oracle args w0 fuel = some res → ∃ fuel', evalFunc tgt oracle args w0 fuel' = some res) := by
  haveI : Γ.HasCode Px.qbe_tv.«codes 1» :=
    PionProofs.QbeTvP.hasCode_of_subset (ds := Px.qbe_tv.codes) (by
      intro c hc; simp [Px.qbe_tv.codes, hc])
  refine Triple.mono (Px.qbe_tv.validate_load_fn.ref hs ht).same ?_
  rintro b H' ⟨h, hb⟩
  exact ⟨h, fun e _ oracle hm args w0 fuel res => validate_load_fn_sound src tgt oracle hm args w0 fuel res (e ▸ hb)⟩
end PionProofs.QbeTvLoad
