import PionProofs.RegionCertRefine
import PionProofs.RegionCertProofs
open PionLean.Sem Aeneas Aeneas.Std
/-! What the proofs about the model say about the program: `region_cert_core`. -/
namespace PionProofs.RegionCert
open region_cert_core
variable {Γ : Ctx} {H : Heap}

/-- The verdict that `OutwardChecked` and `InwardChecked` speak of is the one the program gives. -/
theorem reg_link_store_program {ds ss dl sl dg sg su : Bool} :
    Triple Γ (Px.region_cert_core.reg_link_store ds ss dl sl dg sg su) H fun v H' => Heap.To .none H H' ∧
      reg_link_store ds ss dl sl dg sg su = .ok v := Px.region_cert_core.reg_link_store.ref.same

theorem reg_check_replace_with_leaf_program {keeps sharesNew fresh sharesRet : Bool} :
    Triple Γ (Px.region_cert_core.reg_check_replace_with_leaf keeps sharesNew fresh sharesRet) H fun v H' =>
      Heap.To .none H H' ∧ (v = 0#i32 →
        (keeps = true → sharesRet = false) ∧ (keeps = false → sharesNew = false ∧ fresh = true)) := by
  refine Triple.mono Px.region_cert_core.reg_check_replace_with_leaf.ref.same ?_
  rintro v H' ⟨ht, hv⟩
  exact ⟨ht, fun e => reg_replace_with_linear_conservation (hv.trans (e ▸ rfl))⟩
end PionProofs.RegionCert
