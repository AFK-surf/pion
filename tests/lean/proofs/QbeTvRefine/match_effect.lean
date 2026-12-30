import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0_canon
import PionProofs.QbeTvRefine.L0a
import PionProofs.QbeTvRefine.L0b
import PionProofs.QbeTvRefine.L1_eval
import Px.QbeTv.M3
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
theorem _root_.Px.qbe_tv.match_effect.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_ts : Locs} {ts : _root_.qbe_tv.TgtState} {ts' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} {F_ti : Locs} {ti : _root_.qbe_tv.FnInfo} {ti' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.Fact)} {fs' : _} {F_sinst : Locs} {sinst : _root_.qbe_tv.Inst} {sinst' : _} {F_tinst : Locs} {tinst : _root_.qbe_tv.Inst} {tinst' : _} (h_vg : H.rep F_vg vg vg') (h_ts : H.rep F_ts ts ts') (h_tgt : H.rep F_tgt tgt tgt') (h_ti : H.rep F_ti ti ti') (h_svid : H.rep F_svid svid svid') (h_fs : H.rep F_fs fs fs') (h_sinst : H.rep F_sinst sinst sinst') (h_tinst : H.rep F_tinst tinst tinst') (d0 : F_vg.Disj F_ts) (d1 : F_vg.Disj F_tgt) (d2 : F_vg.Disj F_ti) (d3 : F_vg.Disj F_svid) (d4 : F_vg.Disj F_fs) (d5 : F_vg.Disj F_sinst) (d6 : F_vg.Disj F_tinst) (d7 : F_ts.Disj F_tgt) (d8 : F_ts.Disj F_ti) (d9 : F_ts.Disj F_svid) (d10 : F_ts.Disj F_fs) (d11 : F_ts.Disj F_sinst) (d12 : F_ts.Disj F_tinst) :
    Refines Γ H (_root_.qbe_tv.match_effect vg ts tgt ti svid fs sinst tinst) (Px.qbe_tv.match_effect vg' ts' tgt' ti' svid' fs' sinst' tinst') (Ok (F_vg.or F_ts) (F_vg.or F_ts) H) := by
  unfold _root_.qbe_tv.match_effect Px.qbe_tv.match_effect; prefine
end QbeTvRef
