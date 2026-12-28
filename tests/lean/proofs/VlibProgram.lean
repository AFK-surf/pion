import PionProofs.VlibRefine
import PionProofs.Smoke
/-! What the proof about the model says about the program: `vlib.safe_div`. -/
open PionLean.Sem Aeneas Aeneas.Std
namespace PionProofs.VlibP
open PionProofs

variable {Γ : Ctx} [Γ.HasCode Px.vlib.codes] {H : Heap}

theorem divOk32 {a b : I32} (hb : b.val ≠ 0) (hov : ¬ (a.val = -2147483648 ∧ b.val = -1)) : DivOk a b := by
  refine ⟨fun h => hb ?_, fun ⟨h, h'⟩ => hov ⟨?_, ?_⟩⟩
  · have h : b.bv = (0 : BitVec 32) := h
    exact (congrArg BitVec.toInt h).trans (by decide)
  · have h : a.bv = BitVec.intMin 32 := h
    exact (congrArg BitVec.toInt h).trans (by decide)
  · have h' : b.bv = BitVec.allOnes 32 := h'
    exact (congrArg BitVec.toInt h').trans (by decide)

/-- But for a zero divisor and the overflow, which have no meaning in the program, it returns the quotient or
does not return. -/
theorem safe_div_program {a b : I32} (hb : b.val ≠ 0) (hov : ¬ (a.val = -2147483648 ∧ b.val = -1)) :
    Triple Γ (Px.vlib.safe_div a b) H fun r H' => Heap.To .none H H' ∧ r.val = Int.tdiv a.val b.val := by
  refine Triple.mono (Px.vlib.safe_div.ref (divOk32 hb hov)).same ?_
  rintro r H' ⟨ht, hr⟩
  have hs := safe_div_spec a b hb hov
  rw [hr] at hs
  exact ⟨ht, by simpa using hs⟩
end PionProofs.VlibP
