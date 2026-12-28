import PionProofs.BorrowCertRefine
import PionProofs.BorrowCertProofs
open PionLean.Sem Aeneas Aeneas.Std
/-! What the proofs about the model say about the program: `borrow_cert_core` on its real queries. -/
namespace PionProofs.BorrowCertP
open borrow_cert_core
variable {Γ : Ctx} {H : Heap} {F : Locs}

/-- A query that the program approves describes a safe borrow interval: every use is inside it, with the root alive and
nothing the borrow depends on disturbed by any step up to that point. -/
theorem borrow_cert_approves_program {q : BorrowCertQuery} {p : Pt.borrow_cert_core.BorrowCertQuery} (h : H.rep F q p) :
    Triple Γ (Px.borrow_cert_core.borrow_cert_approves p) H fun b H' => Heap.To .none H H' ∧ (b = true →
      BorrowSafe q ∧ ∀ u, UseAt q u →
        q.start_idx.val ≤ u ∧ u < q.end_excl.val ∧ RootAliveAt q.root u ∧ IntactUpTo q u) := by
  refine Triple.mono (Px.borrow_cert_core.borrow_cert_approves.ref h).same ?_
  rintro b H' ⟨ht, hb⟩
  exact ⟨ht, fun e => ⟨borrow_cert_approves_sound (e ▸ hb), borrow_cert_approves_use_valid (e ▸ hb)⟩⟩
end PionProofs.BorrowCertP
