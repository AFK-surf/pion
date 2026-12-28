import PionProofs.AlgosRefine
import PionProofs.AlgosProofs
/-! What the proofs about the model say about the program: `algos` on its real arrays. -/
open PionLean.Sem Aeneas Aeneas.Std
namespace PionProofs.AlgosP
open PionProofs

variable {Γ : Ctx} [Γ.HasCode Px.algos.codes] {H : Heap} {F : Locs} {a : Addr}

/-- `xs` is what the array at `a` holds, and its cells are among `F`. -/
theorem binary_search_program {xs : Pion.Array I32} {target : I32} (h : H.rep F xs a) :
    Triple Γ (Px.algos.binary_search a target) H fun r H' => Heap.To .none H H' ∧
      match r with
      | some m => 0 ≤ m.val ∧ m.val < xs.val.length ∧ xs.val[m.val.toNat]? = some target
      | none => Sorted xs.val → ∀ k : Nat, xs.val[k]? ≠ some target := by
  have hl : xs.val.length ≤ 2147483647 := by
    obtain ⟨_, ys, _, h2, h3⟩ := h.rel
    rw [h2.length_eq]; exact h3.trans (by unfold Rt.maxLen; decide)
  refine Triple.mono ((Px.algos.binary_search.ref h).spec (binary_search_spec xs target hl)) ?_
  rintro r H' ⟨x, hp, hq⟩
  obtain ⟨_, hr, _⟩ := hq.res
  have e : x = r := by
    have h := hr.rel
    cases x <;> cases r <;> first | rfl | exact h.elim | exact congrArg some h
  subst e
  exact ⟨hq.heap, hp⟩

/-- The array that the call leaves in the caller's variable is the old one, sorted; no cell but those of the array changes. -/
theorem insertion_sort_program {xs : Pion.Array I32} (h : H.rep F xs a) :
    Triple Γ (Px.algos.insertion_sort a) H fun b H' => Heap.To F H H' ∧
      ∃ (xs' : Pion.Array I32) (F' : Locs), H'.rep F' xs' b ∧ H.From F F' ∧ xs'.val.length = xs.val.length ∧ Sorted xs'.val ∧ xs'.val.Perm xs.val := by
  have hl : xs.val.length ≤ 2147483647 := by
    obtain ⟨_, ys, _, h2, h3⟩ := h.rel
    rw [h2.length_eq]; exact h3.trans (by unfold Rt.maxLen; decide)
  refine Triple.mono ((Px.algos.insertion_sort.ref h).spec (insertion_sort_spec xs hl)) ?_
  rintro r H' ⟨x, hp, hq⟩
  obtain ⟨F', hr, hf⟩ := hq.res
  exact ⟨hq.heap, x, F', hr, hf, hp⟩
end PionProofs.AlgosP
