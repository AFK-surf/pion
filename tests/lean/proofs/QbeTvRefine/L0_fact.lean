import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0_canon
import PionProofs.QbeTvRefine.L0_canon0a
import PionProofs.QbeTvRefine.L0a
import Px.QbeTv.M2
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
theorem _root_.Px.qbe_tv.fact_orig.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.Fact)} {fs' : _} {j : Aeneas.Std.I32} {r : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_fs : H.rep F_fs fs fs') (d0 : F_vg.Disj F_fs) :
    Refines Γ H (_root_.qbe_tv.fact_orig vg fs j r) (Px.qbe_tv.fact_orig vg' fs' j r) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.fact_orig Px.qbe_tv.fact_orig; prefine
theorem _root_.Px.qbe_tv.fact_post.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.Fact)} {fs' : _} {r : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_fs : H.rep F_fs fs fs') (d0 : F_vg.Disj F_fs) :
    Refines Γ H (_root_.qbe_tv.fact_post vg fs r) (Px.qbe_tv.fact_post vg' fs' r) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.fact_post Px.qbe_tv.fact_post; prefine
end QbeTvRef
