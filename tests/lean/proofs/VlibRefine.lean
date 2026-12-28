import PionLean.Refine
import Models.Vlib
import Px.Vlib
/-! `safe_div` of `tests/lean/algos/vlib` refines its model where the division has a meaning. -/
open PionLean.Sem Aeneas.Std

namespace VlibRef
variable {Γ : Ctx} [Γ.HasCode Px.vlib.codes]
theorem _root_.Px.vlib.safe_div.ref {H : Heap} {a : Aeneas.Std.I32} {b : Aeneas.Std.I32} (h : DivOk a b) :
    Refines Γ H (_root_.vlib.safe_div a b) (Px.vlib.safe_div a b) (Ok .none .none H) := by
  unfold _root_.vlib.safe_div Px.vlib.safe_div; prefine
end VlibRef
