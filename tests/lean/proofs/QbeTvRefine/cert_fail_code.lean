import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0
import PionProofs.QbeTvRefine.L0_wf
import PionProofs.QbeTvRefine.L0a
import PionProofs.QbeTvRefine.L0b
import PionProofs.QbeTvRefine.L1
import PionProofs.QbeTvRefine.check_avail
import PionProofs.QbeTvRefine.replay_pair
import Px.QbeTv.M3
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
theorem _root_.Px.qbe_tv.cert_fail_code.ref {H : Heap} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} {F_cert : Locs} {cert : _root_.qbe_tv.Cert} {cert' : _} (h_src : H.rep F_src src src') (h_tgt : H.rep F_tgt tgt tgt') (h_cert : H.rep F_cert cert cert')  :
    Refines Γ H (_root_.qbe_tv.cert_fail_code src tgt cert) (Px.qbe_tv.cert_fail_code src' tgt' cert') (Ok .none .none H) := by
  unfold _root_.qbe_tv.cert_fail_code Px.qbe_tv.cert_fail_code; prefine
end QbeTvRef
