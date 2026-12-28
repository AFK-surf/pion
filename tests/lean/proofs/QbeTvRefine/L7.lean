import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0
import PionProofs.QbeTvRefine.L1
import PionProofs.QbeTvRefine.L3
import PionProofs.QbeTvRefine.L4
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
import PionProofs.QbeTvRefine.walk
import PionProofs.QbeTvRefine.phi_arm_checks
import PionProofs.QbeTvRefine.walk_attempt
import PionProofs.QbeTvRefine.build_cert_diag
import PionProofs.QbeTvRefine.check_end
import PionProofs.QbeTvRefine.replay_pair
import PionProofs.QbeTvRefine.cert_fail_code
import PionProofs.QbeTvRefine.debug_walk_trace
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.codes]
theorem _root_.Px.qbe_tv.build_cert.ref {H : Heap} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} (h_src : H.rep F_src src src') (h_tgt : H.rep F_tgt tgt tgt')  :
    Refines Γ H (_root_.qbe_tv.build_cert src tgt) (Px.qbe_tv.build_cert src' tgt') (Ok .none .none H) := by
  unfold _root_.qbe_tv.build_cert Px.qbe_tv.build_cert; prefine
theorem _root_.Px.qbe_tv.validate_fn_diag.ref {H : Heap} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} (h_src : H.rep F_src src src') (h_tgt : H.rep F_tgt tgt tgt')  :
    Refines Γ H (_root_.qbe_tv.validate_fn_diag src tgt) (Px.qbe_tv.validate_fn_diag src' tgt') (Ok .none .none H) := by
  unfold _root_.qbe_tv.validate_fn_diag Px.qbe_tv.validate_fn_diag; prefine
theorem _root_.Px.qbe_tv.validate_fn.ref {H : Heap} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} (h_src : H.rep F_src src src') (h_tgt : H.rep F_tgt tgt tgt')  :
    Refines Γ H (_root_.qbe_tv.validate_fn src tgt) (Px.qbe_tv.validate_fn src' tgt') (Ok .none .none H) := by
  unfold _root_.qbe_tv.validate_fn Px.qbe_tv.validate_fn; prefine
end QbeTvRef
