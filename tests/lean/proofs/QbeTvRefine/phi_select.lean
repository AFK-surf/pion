import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0_canon
import PionProofs.QbeTvRefine.L0_phi
import PionProofs.QbeTvRefine.L0a
import Px.QbeTv.M2
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
theorem _root_.Px.qbe_tv.phi_select.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {b : Aeneas.Std.I32} {k : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_vids : H.rep F_vids vids vids') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_vids) :
    Refines Γ H (_root_.qbe_tv.phi_select vg f vids b k) (Px.qbe_tv.phi_select vg' f' vids' b k) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.phi_select Px.qbe_tv.phi_select; prefine
end QbeTvRef
