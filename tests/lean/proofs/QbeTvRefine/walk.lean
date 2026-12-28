import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0
import PionProofs.QbeTvRefine.L1
import PionProofs.QbeTvRefine.L3
import PionProofs.QbeTvRefine.L4
import PionProofs.QbeTvRefine.enqueue_pair
import PionProofs.QbeTvRefine.walk_one
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.codes]
theorem _root_.Px.qbe_tv.walk.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_ts : Locs} {ts : _root_.qbe_tv.TgtState} {ts' : _} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_si : Locs} {si : _root_.qbe_tv.FnInfo} {si' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {F_slive : Locs} {slive : (Pion.Array Bool)} {slive' : _} {F_facts : Locs} {facts : (Pion.Array _root_.qbe_tv.Fact)} {facts' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} {F_ti : Locs} {ti : _root_.qbe_tv.FnInfo} {ti' : _} (h_vg : H.rep F_vg vg vg') (h_ts : H.rep F_ts ts ts') (h_src : H.rep F_src src src') (h_si : H.rep F_si si si') (h_svid : H.rep F_svid svid svid') (h_slive : H.rep F_slive slive slive') (h_facts : H.rep F_facts facts facts') (h_tgt : H.rep F_tgt tgt tgt') (h_ti : H.rep F_ti ti ti') (d0 : F_vg.Disj F_ts) (d1 : F_vg.Disj F_src) (d2 : F_vg.Disj F_si) (d3 : F_vg.Disj F_svid) (d4 : F_vg.Disj F_slive) (d5 : F_vg.Disj F_facts) (d6 : F_vg.Disj F_tgt) (d7 : F_vg.Disj F_ti) (d8 : F_ts.Disj F_src) (d9 : F_ts.Disj F_si) (d10 : F_ts.Disj F_svid) (d11 : F_ts.Disj F_slive) (d12 : F_ts.Disj F_facts) (d13 : F_ts.Disj F_tgt) (d14 : F_ts.Disj F_ti) :
    Refines Γ H (_root_.qbe_tv.walk vg ts src si svid slive facts tgt ti) (Px.qbe_tv.walk vg' ts' src' si' svid' slive' facts' tgt' ti') (Ok (F_vg.or F_ts) (F_vg.or F_ts) H) := by
  unfold _root_.qbe_tv.walk Px.qbe_tv.walk; prefine
end QbeTvRef
