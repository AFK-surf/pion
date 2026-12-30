import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0_canon
import PionProofs.QbeTvRefine.L1_eval
import PionProofs.QbeTvRefine.enqueue
import Px.QbeTv.M3
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
theorem _root_.Px.qbe_tv.term_compare.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_ts : Locs} {ts : _root_.qbe_tv.TgtState} {ts' : _} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {F_facts : Locs} {facts : (Pion.Array _root_.qbe_tv.Fact)} {facts' : _} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.Fact)} {fs' : _} {sv : _root_.qbe_tv.TView} {tv : _root_.qbe_tv.TView} {sc : Aeneas.Std.I32} {tc : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_ts : H.rep F_ts ts ts') (h_src : H.rep F_src src src') (h_svid : H.rep F_svid svid svid') (h_facts : H.rep F_facts facts facts') (h_fs : H.rep F_fs fs fs') (d0 : F_vg.Disj F_ts) (d1 : F_vg.Disj F_src) (d2 : F_vg.Disj F_svid) (d3 : F_vg.Disj F_facts) (d4 : F_vg.Disj F_fs) (d5 : F_ts.Disj F_src) (d6 : F_ts.Disj F_svid) (d7 : F_ts.Disj F_facts) (d8 : F_ts.Disj F_fs) :
    Refines Γ H (_root_.qbe_tv.term_compare vg ts src svid facts fs sv tv sc tc) (Px.qbe_tv.term_compare vg' ts' src' svid' facts' fs' sv tv sc tc) (Ok (F_vg.or F_ts) (F_vg.or F_ts) H) := by
  unfold _root_.qbe_tv.term_compare Px.qbe_tv.term_compare; prefine
end QbeTvRef
