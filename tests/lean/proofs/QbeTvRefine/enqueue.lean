import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0_canon
import PionProofs.QbeTvRefine.L0_canon0b
import PionProofs.QbeTvRefine.L0_edge
import PionProofs.QbeTvRefine.L0a
import PionProofs.QbeTvRefine.L1_entry
import PionProofs.QbeTvRefine.enqueue_pair
import Px.QbeTv.M3
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
theorem _root_.Px.qbe_tv.enqueue.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_ts : Locs} {ts : _root_.qbe_tv.TgtState} {ts' : _} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {F_facts : Locs} {facts : (Pion.Array _root_.qbe_tv.Fact)} {facts' : _} {sp : Aeneas.Std.I32} {tp : Aeneas.Std.I32} {sh : Aeneas.Std.I32} {th : Aeneas.Std.I32} {tcv : Aeneas.Std.I32} {tz : Bool} (h_vg : H.rep F_vg vg vg') (h_ts : H.rep F_ts ts ts') (h_src : H.rep F_src src src') (h_svid : H.rep F_svid svid svid') (h_facts : H.rep F_facts facts facts') (d0 : F_vg.Disj F_ts) (d1 : F_vg.Disj F_src) (d2 : F_vg.Disj F_svid) (d3 : F_vg.Disj F_facts) (d4 : F_ts.Disj F_src) (d5 : F_ts.Disj F_svid) (d6 : F_ts.Disj F_facts) :
    Refines Γ H (_root_.qbe_tv.enqueue vg ts src svid facts sp tp sh th tcv tz) (Px.qbe_tv.enqueue vg' ts' src' svid' facts' sp tp sh th tcv tz) (Ok (F_vg.or F_ts) (F_vg.or F_ts) H) := by
  unfold _root_.qbe_tv.enqueue Px.qbe_tv.enqueue; prefine
end QbeTvRef
