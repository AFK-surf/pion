import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0
import PionProofs.QbeTvRefine.L1
import PionProofs.QbeTvRefine.L3
import PionProofs.QbeTvRefine.phi_select
import PionProofs.QbeTvRefine.apply_facts
import PionProofs.QbeTvRefine.src_vids
import PionProofs.QbeTvRefine.check_avail
import PionProofs.QbeTvRefine.compute_facts
import PionProofs.QbeTvRefine.tgt_state_new
import PionProofs.QbeTvRefine.t_eval
import PionProofs.QbeTvRefine.match_effect
import PionProofs.QbeTvRefine.enqueue_pair
import PionProofs.QbeTvRefine.enqueue
import PionProofs.QbeTvRefine.absorb_tgt_phis
import PionProofs.QbeTvRefine.term_compare
import PionProofs.QbeTvRefine.walk_one
import PionProofs.QbeTvRefine.phi_arm_checks
import PionProofs.QbeTvRefine.check_end
import PionProofs.QbeTvRefine.replay_pair
import PionProofs.QbeTvRefine.cert_fail_code
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.codes]
theorem _root_.Px.qbe_tv.verify_cert.ref {H : Heap} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} {F_cert : Locs} {cert : _root_.qbe_tv.Cert} {cert' : _} (h_src : H.rep F_src src src') (h_tgt : H.rep F_tgt tgt tgt') (h_cert : H.rep F_cert cert cert')  :
    Refines Γ H (_root_.qbe_tv.verify_cert src tgt cert) (Px.qbe_tv.verify_cert src' tgt' cert') (Ok .none .none H) := by
  unfold _root_.qbe_tv.verify_cert Px.qbe_tv.verify_cert; prefine
end QbeTvRef
