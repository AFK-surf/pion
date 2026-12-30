import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0
import PionProofs.QbeTvRefine.L0_canon
import PionProofs.QbeTvRefine.L0_eval
import PionProofs.QbeTvRefine.L0_wf
import PionProofs.QbeTvRefine.L1
import Px.QbeTv.M3
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
theorem _root_.Px.qbe_tv.src_vids.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_info : Locs} {info : _root_.qbe_tv.FnInfo} {info' : _} {F_facts : Locs} {facts : (Pion.Array _root_.qbe_tv.Fact)} {facts' : _} {F_gen : Locs} {gen : (Pion.Array Bool)} {gen' : _} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_info : H.rep F_info info info') (h_facts : H.rep F_facts facts facts') (h_gen : H.rep F_gen gen gen') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_info) (d2 : F_vg.Disj F_facts) (d3 : F_vg.Disj F_gen) :
    Refines Γ H (_root_.qbe_tv.src_vids vg f info facts gen) (Px.qbe_tv.src_vids vg' f' info' facts' gen') (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.src_vids Px.qbe_tv.src_vids; prefine
end QbeTvRef
