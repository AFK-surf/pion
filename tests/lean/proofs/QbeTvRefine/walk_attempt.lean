import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0
import PionProofs.QbeTvRefine.L1
import PionProofs.QbeTvRefine.L3
import PionProofs.QbeTvRefine.L4
import PionProofs.QbeTvRefine.check_avail
import PionProofs.QbeTvRefine.walk
import PionProofs.QbeTvRefine.phi_arm_checks
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.codes]
theorem _root_.Px.qbe_tv.walk_attempt.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_ts : Locs} {ts : _root_.qbe_tv.TgtState} {ts' : _} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_si : Locs} {si : _root_.qbe_tv.FnInfo} {si' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {F_slive : Locs} {slive : (Pion.Array Bool)} {slive' : _} {F_facts : Locs} {facts : (Pion.Array _root_.qbe_tv.Fact)} {facts' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} {F_ti : Locs} {ti : _root_.qbe_tv.FnInfo} {ti' : _} {F_tavail : Locs} {tavail : (Pion.Array Bool)} {tavail' : _} (h_vg : H.rep F_vg vg vg') (h_ts : H.rep F_ts ts ts') (h_src : H.rep F_src src src') (h_si : H.rep F_si si si') (h_svid : H.rep F_svid svid svid') (h_slive : H.rep F_slive slive slive') (h_facts : H.rep F_facts facts facts') (h_tgt : H.rep F_tgt tgt tgt') (h_ti : H.rep F_ti ti ti') (h_tavail : H.rep F_tavail tavail tavail') (d0 : F_vg.Disj F_ts) (d1 : F_vg.Disj F_src) (d2 : F_vg.Disj F_si) (d3 : F_vg.Disj F_svid) (d4 : F_vg.Disj F_slive) (d5 : F_vg.Disj F_facts) (d6 : F_vg.Disj F_tgt) (d7 : F_vg.Disj F_ti) (d8 : F_vg.Disj F_tavail) (d9 : F_ts.Disj F_src) (d10 : F_ts.Disj F_si) (d11 : F_ts.Disj F_svid) (d12 : F_ts.Disj F_slive) (d13 : F_ts.Disj F_facts) (d14 : F_ts.Disj F_tgt) (d15 : F_ts.Disj F_ti) (d16 : F_ts.Disj F_tavail) :
    Refines Γ H (_root_.qbe_tv.walk_attempt vg ts src si svid slive facts tgt ti tavail) (Px.qbe_tv.walk_attempt vg' ts' src' si' svid' slive' facts' tgt' ti' tavail') (Ok (F_vg.or F_ts) (F_vg.or F_ts) H) := by
  unfold _root_.qbe_tv.walk_attempt Px.qbe_tv.walk_attempt; prefine
end QbeTvRef
