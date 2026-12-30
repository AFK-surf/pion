import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0_walk
import PionProofs.QbeTvRefine.L0a
import PionProofs.QbeTvRefine.L1_eval
import Px.QbeTv.M3
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
theorem _root_.Px.qbe_tv.absorb_tgt_phis.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_ts : Locs} {ts : _root_.qbe_tv.TgtState} {ts' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} {F_ti : Locs} {ti : _root_.qbe_tv.FnInfo} {ti' : _} {m : Aeneas.Std.I32} {pred : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_ts : H.rep F_ts ts ts') (h_tgt : H.rep F_tgt tgt tgt') (h_ti : H.rep F_ti ti ti') (d0 : F_vg.Disj F_ts) (d1 : F_vg.Disj F_tgt) (d2 : F_vg.Disj F_ti) (d3 : F_ts.Disj F_tgt) (d4 : F_ts.Disj F_ti) :
    Refines Γ H (_root_.qbe_tv.absorb_tgt_phis vg ts tgt ti m pred) (Px.qbe_tv.absorb_tgt_phis vg' ts' tgt' ti' m pred) (Ok (F_vg.or F_ts) (F_vg.or F_ts) H) := by
  unfold _root_.qbe_tv.absorb_tgt_phis Px.qbe_tv.absorb_tgt_phis; prefine
end QbeTvRef
