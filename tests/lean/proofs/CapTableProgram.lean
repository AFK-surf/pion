import PionProofs.CapTableRefine
import PionProofs.CapTableProofs
open PionLean.Sem Aeneas Aeneas.Std
/-! What the proofs about the model say about the program: `captable` on its real tables. -/
namespace PionProofs.CapTableP
open captable
variable {Γ : Ctx} {H : Heap} {F : Locs} {t : CapTable} {a : Addr}

/-- The program's result as the model has it. -/
def toRes {α β : Type} : α ⊕ β → Pion.Res α β
  | .inl x => .Ok x
  | .inr e => .Err e

/-- The call leaves a table in the caller's variable that the model's `P` holds of; no cell but those of the old table changes. -/
def Leaves (H : Heap) (F : Locs) (P : CapTable → Prop) (b : Addr) (H' : Heap) : Prop :=
  Heap.To F H H' ∧ ∃ t' F', H'.rep F' t' b ∧ H.From F F' ∧ P t'

theorem leaves {r : Result (Pion.Res Unit I32 × CapTable)} {m : PionM ((Unit ⊕ I32) × Addr)}
    {P : Pion.Res Unit I32 → CapTable → Prop} (h : Refines Γ H r m (Ok F F H)) (hs : r ⦃ x => P x.1 x.2 ⦄) :
    Triple Γ m H fun b H' => Leaves H F (P (toRes b.1)) b.2 H' := by
  refine Triple.mono (h.spec hs) ?_
  rintro ⟨b, b'⟩ H' ⟨⟨x, t'⟩, hp, ht, F', hr, hf⟩
  obtain ⟨n, h0, h1⟩ := hr.rel
  have e : toRes b = x := by
    cases b <;> cases x <;> first | exact h0.elim | exact (congrArg _ h0).symm | rfl
  exact ⟨ht, t', _, ⟨h1, fun l hl => hr.dom l hl.1⟩, fun l hl => hf l hl.1, e ▸ hp⟩

theorem create_program {cap : I32} : Triple Γ (Px.captable.CapTable.create cap) H fun b H' =>
    Leaves H .none (fun t => CapTableInv t ∧ t.count.val = 0) b H' := by
  refine Triple.mono (Px.captable.CapTable.create.ref.spec (create_inv cap)) ?_
  rintro b H' ⟨t, hp, ht, F', hr, hf⟩
  exact ⟨ht, t, F', hr, hf, hp⟩

/-- `OpPost`: the invariant holds, success stored `c` in the slot and changed no other, failure left the table as it was. -/
theorem insert_program {slot : I32} {c : Cap} (h : H.rep F t a) (hI : CapTableInv t) :
    Triple Γ (Px.captable.CapTable.insert a slot c) H fun r H' =>
      Leaves H F (fun t' => OpPost t t' (toRes r.1) (Applied t t' slot.val.toNat c)) r.2 H' :=
  leaves (P := fun r t' => OpPost t t' r (Applied t t' slot.val.toNat c))
    (Px.captable.CapTable.insert.ref h) (insert_master t slot c hI)

theorem copy_cap_program {src dst : I32} (h : H.rep F t a) (hI : CapTableInv t) :
    Triple Γ (Px.captable.CapTable.copy_cap a src dst) H fun r H' =>
      Leaves H F (fun t' => OpPost t t' (toRes r.1) (∃ c, t.slots.val[src.val.toNat]? = some c ∧ isNull c = false ∧
        Applied t t' dst.val.toNat c)) r.2 H' :=
  leaves (P := fun r t' => OpPost t t' r (∃ c, t.slots.val[src.val.toNat]? = some c ∧ isNull c = false ∧ Applied t t' dst.val.toNat c))
    (Px.captable.CapTable.copy_cap.ref h) (copy_master t src dst hI)

/-- `MintA`: a minted endpoint never has a right its source lacks. -/
theorem mint_program {src dst : I32} {nb : U64} {aS aR : Bool} (h : H.rep F t a) (hI : CapTableInv t) :
    Triple Γ (Px.captable.CapTable.mint a src dst nb aS aR) H fun r H' =>
      Leaves H F (fun t' => OpPost t t' (toRes r.1) (MintA t t' src dst nb aS aR)) r.2 H' :=
  leaves (P := fun r t' => OpPost t t' r (MintA t t' src dst nb aS aR))
    (Px.captable.CapTable.mint.ref h) (mint_master t src dst nb aS aR hI)

theorem delete_program {slot : I32} (h : H.rep F t a) (hI : CapTableInv t) :
    Triple Γ (Px.captable.CapTable.delete a slot) H fun r H' =>
      Leaves H F (fun t' => OpPost t t' (toRes r.1) (Applied t t' slot.val.toNat .Null)) r.2 H' :=
  leaves (P := fun r t' => OpPost t t' r (Applied t t' slot.val.toNat .Null))
    (Px.captable.CapTable.delete.ref h) (delete_master t slot hI)

/-- After `revoke_badge` no endpoint carries `badge`, every other slot is unchanged, and the result is the number of
capabilities removed. -/
theorem revoke_badge_program {badge : U64} (h : H.rep F t a) (hI : CapTableInv t) :
    Triple Γ (Px.captable.CapTable.revoke_badge a badge) H fun r H' =>
      Leaves H F (fun t' => CapTableInv t' ∧ t'.slots.val.length = t.slots.val.length ∧
        r.1.val + countNonNull t'.slots.val = countNonNull t.slots.val ∧
        (∀ (q : Nat) (s rcv : Bool), t'.slots.val[q]? ≠ some (.Endpoint badge s rcv)) ∧
        (∀ (q : Nat) (c : Cap), t.slots.val[q]? = some c → hasBadge c badge = false → t'.slots.val[q]? = some c)) r.2 H' := by
  refine Triple.mono (Px.captable.CapTable.revoke_badge.ref h) ?_
  rintro ⟨b, b'⟩ H' ⟨⟨x, t'⟩, e, ht, F', hr, hf⟩
  have p1 := revoke_badge_preserves_inv t badge hI
  have p2 := revoke_badge_complete t badge hI
  rw [e] at p1 p2
  obtain ⟨n, h0, h1⟩ := hr.rel
  obtain rfl : x = b := h0
  exact ⟨ht, t', _, ⟨h1, fun l hl => hr.dom l hl.1⟩, fun l hl => hf l hl.1, by simpa using p1, by simpa using p2⟩
end PionProofs.CapTableP
