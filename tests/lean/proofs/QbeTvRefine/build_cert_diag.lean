import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0
import PionProofs.QbeTvRefine.L0_canon0a
import PionProofs.QbeTvRefine.L0_wf
import PionProofs.QbeTvRefine.L0a
import PionProofs.QbeTvRefine.L0b
import PionProofs.QbeTvRefine.check_avail
import PionProofs.QbeTvRefine.compute_facts
import PionProofs.QbeTvRefine.src_vids
import PionProofs.QbeTvRefine.tgt_state_new
import PionProofs.QbeTvRefine.walk_attempt
import Px.QbeTv.M3
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
theorem _root_.Px.qbe_tv.build_cert_diag.ref {H : Heap} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} (h_src : H.rep F_src src src') (h_tgt : H.rep F_tgt tgt tgt')  :
    Refines Γ H (_root_.qbe_tv.build_cert_diag src tgt) (Px.qbe_tv.build_cert_diag src' tgt') (Ok .none .none H) := by
  unfold _root_.qbe_tv.build_cert_diag Px.qbe_tv.build_cert_diag; prefine
end QbeTvRef
