import PionLean.Refine.Nest
import Models.Algos
import Px.Algos
/-! The functions of `tests/lean/algos` that change an array inside another one in place. -/
open PionLean.Sem Aeneas.Std
set_option linter.unusedVariables false
set_option maxHeartbeats 4000000

namespace NestRef
variable {Γ : Ctx} [Γ.HasCode Px.algos.codes] {H : Heap} {F : Locs} {g : Pion.Array (Pion.Array I32)} {a : Addr}

theorem _root_.Px.algos.grid_set.ref {i j v : I32} (h : H.rep F g a) :
    Refines Γ H (_root_.algos.grid_set g i j v) (Px.algos.grid_set a i j v) (Ok F F H) := by
  unfold _root_.algos.grid_set Px.algos.grid_set; prefine

theorem _root_.Px.algos.grid_add_row.ref {v : I32} (h : H.rep F g a) :
    Refines Γ H (_root_.algos.grid_add_row g v) (Px.algos.grid_add_row a v) (Ok F F H) := by
  unfold _root_.algos.grid_add_row Px.algos.grid_add_row; prefine
end NestRef
