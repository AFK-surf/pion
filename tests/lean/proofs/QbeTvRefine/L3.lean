import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0
import PionProofs.QbeTvRefine.L1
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
import PionProofs.QbeTvRefine.phi_arm_checks
import PionProofs.QbeTvRefine.check_end
import PionProofs.QbeTvRefine.replay_pair
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.codes]
theorem _root_.Px.qbe_tv.next_jump.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_ts : Locs} {ts : _root_.qbe_tv.TgtState} {ts' : _} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_si : Locs} {si : _root_.qbe_tv.FnInfo} {si' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {F_facts : Locs} {facts : (Pion.Array _root_.qbe_tv.Fact)} {facts' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} {F_ti : Locs} {ti : _root_.qbe_tv.FnInfo} {ti' : _} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.Fact)} {fs' : _} {F_schain : Locs} {schain : (Pion.Array Aeneas.Std.I32)} {schain' : _} {F_tchain : Locs} {tchain : (Pion.Array Aeneas.Std.I32)} {tchain' : _} {sc : Aeneas.Std.I32} {tc : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_ts : H.rep F_ts ts ts') (h_src : H.rep F_src src src') (h_si : H.rep F_si si si') (h_svid : H.rep F_svid svid svid') (h_facts : H.rep F_facts facts facts') (h_tgt : H.rep F_tgt tgt tgt') (h_ti : H.rep F_ti ti ti') (h_fs : H.rep F_fs fs fs') (h_schain : H.rep F_schain schain schain') (h_tchain : H.rep F_tchain tchain tchain') (d0 : F_vg.Disj F_ts) (d1 : F_vg.Disj F_src) (d2 : F_vg.Disj F_si) (d3 : F_vg.Disj F_svid) (d4 : F_vg.Disj F_facts) (d5 : F_vg.Disj F_tgt) (d6 : F_vg.Disj F_ti) (d7 : F_vg.Disj F_fs) (d8 : F_vg.Disj F_schain) (d9 : F_vg.Disj F_tchain) (d10 : F_ts.Disj F_src) (d11 : F_ts.Disj F_si) (d12 : F_ts.Disj F_svid) (d13 : F_ts.Disj F_facts) (d14 : F_ts.Disj F_tgt) (d15 : F_ts.Disj F_ti) (d16 : F_ts.Disj F_fs) (d17 : F_ts.Disj F_schain) (d18 : F_ts.Disj F_tchain) :
    Refines Γ H (_root_.qbe_tv.next_jump vg ts src si svid facts tgt ti fs schain tchain sc tc) (Px.qbe_tv.next_jump vg' ts' src' si' svid' facts' tgt' ti' fs' schain' tchain' sc tc) (Ok (F_vg.or F_ts) (F_vg.or F_ts) H) := by
  unfold _root_.qbe_tv.next_jump Px.qbe_tv.next_jump; prefine
theorem _root_.Px.qbe_tv.next_step.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_ts : Locs} {ts : _root_.qbe_tv.TgtState} {ts' : _} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_si : Locs} {si : _root_.qbe_tv.FnInfo} {si' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {F_slive : Locs} {slive : (Pion.Array Bool)} {slive' : _} {F_facts : Locs} {facts : (Pion.Array _root_.qbe_tv.Fact)} {facts' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} {F_ti : Locs} {ti : _root_.qbe_tv.FnInfo} {ti' : _} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.Fact)} {fs' : _} {F_schain : Locs} {schain : (Pion.Array Aeneas.Std.I32)} {schain' : _} {F_tchain : Locs} {tchain : (Pion.Array Aeneas.Std.I32)} {tchain' : _} {sc : Aeneas.Std.I32} {sx : Aeneas.Std.I32} {tc : Aeneas.Std.I32} {tx : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_ts : H.rep F_ts ts ts') (h_src : H.rep F_src src src') (h_si : H.rep F_si si si') (h_svid : H.rep F_svid svid svid') (h_slive : H.rep F_slive slive slive') (h_facts : H.rep F_facts facts facts') (h_tgt : H.rep F_tgt tgt tgt') (h_ti : H.rep F_ti ti ti') (h_fs : H.rep F_fs fs fs') (h_schain : H.rep F_schain schain schain') (h_tchain : H.rep F_tchain tchain tchain') (d0 : F_vg.Disj F_ts) (d1 : F_vg.Disj F_src) (d2 : F_vg.Disj F_si) (d3 : F_vg.Disj F_svid) (d4 : F_vg.Disj F_slive) (d5 : F_vg.Disj F_facts) (d6 : F_vg.Disj F_tgt) (d7 : F_vg.Disj F_ti) (d8 : F_vg.Disj F_fs) (d9 : F_vg.Disj F_schain) (d10 : F_vg.Disj F_tchain) (d11 : F_ts.Disj F_src) (d12 : F_ts.Disj F_si) (d13 : F_ts.Disj F_svid) (d14 : F_ts.Disj F_slive) (d15 : F_ts.Disj F_facts) (d16 : F_ts.Disj F_tgt) (d17 : F_ts.Disj F_ti) (d18 : F_ts.Disj F_fs) (d19 : F_ts.Disj F_schain) (d20 : F_ts.Disj F_tchain) :
    Refines Γ H (_root_.qbe_tv.next_step vg ts src si svid slive facts tgt ti fs schain tchain sc sx tc tx) (Px.qbe_tv.next_step vg' ts' src' si' svid' slive' facts' tgt' ti' fs' schain' tchain' sc sx tc tx) (Ok (F_vg.or F_ts) (F_vg.or F_ts) H) := by
  unfold _root_.qbe_tv.next_step Px.qbe_tv.next_step; prefine
end QbeTvRef
