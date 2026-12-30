import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0
import PionProofs.QbeTvRefine.L0_canon0b
import PionProofs.QbeTvRefine.L0_edge
import PionProofs.QbeTvRefine.L0a
import Px.QbeTv.M3
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
theorem _root_.Px.qbe_tv.compute_facts.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_info : Locs} {info : _root_.qbe_tv.FnInfo} {info' : _} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_info : H.rep F_info info info') (h_vids : H.rep F_vids vids vids') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_info) (d2 : F_vg.Disj F_vids) :
    Refines Γ H (_root_.qbe_tv.compute_facts vg f info vids) (Px.qbe_tv.compute_facts vg' f' info' vids') (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.compute_facts Px.qbe_tv.compute_facts; prefine
end QbeTvRef
