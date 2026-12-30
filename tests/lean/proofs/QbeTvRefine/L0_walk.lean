import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0_canon
import PionProofs.QbeTvRefine.L0a
import PionProofs.QbeTvRefine.L0b
import Px.QbeTv.M2
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
theorem _root_.Px.qbe_tv.fact_subset.ref {H : Heap} {F_a : Locs} {a : (Pion.Array _root_.qbe_tv.Fact)} {a' : _} {F_b : Locs} {b : (Pion.Array _root_.qbe_tv.Fact)} {b' : _} (h_a : H.rep F_a a a') (h_b : H.rep F_b b b')  :
    Refines Γ H (_root_.qbe_tv.fact_subset a b) (Px.qbe_tv.fact_subset a' b') (Ok .none .none H) := by
  unfold _root_.qbe_tv.fact_subset Px.qbe_tv.fact_subset; prefine
theorem _root_.Px.qbe_tv.map_head_phis.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_ts : Locs} {ts : _root_.qbe_tv.TgtState} {ts' : _} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_si : Locs} {si : _root_.qbe_tv.FnInfo} {si' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} {sb : Aeneas.Std.I32} {tb : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_ts : H.rep F_ts ts ts') (h_src : H.rep F_src src src') (h_si : H.rep F_si si si') (h_svid : H.rep F_svid svid svid') (h_tgt : H.rep F_tgt tgt tgt') (d0 : F_vg.Disj F_ts) (d1 : F_vg.Disj F_src) (d2 : F_vg.Disj F_si) (d3 : F_vg.Disj F_svid) (d4 : F_vg.Disj F_tgt) (d5 : F_ts.Disj F_src) (d6 : F_ts.Disj F_si) (d7 : F_ts.Disj F_svid) (d8 : F_ts.Disj F_tgt) :
    Refines Γ H (_root_.qbe_tv.map_head_phis vg ts src si svid tgt sb tb) (Px.qbe_tv.map_head_phis vg' ts' src' si' svid' tgt' sb tb) (Ok (F_vg.or F_ts) (F_vg.or F_ts) H) := by
  unfold _root_.qbe_tv.map_head_phis Px.qbe_tv.map_head_phis; prefine
theorem _root_.Px.qbe_tv.is_phi_of_blk.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {b : Aeneas.Std.I32} {a : _root_.qbe_tv.Atom} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.is_phi_of_blk f b a) (Px.qbe_tv.is_phi_of_blk f' b a) (Ok .none .none H) := by
  unfold _root_.qbe_tv.is_phi_of_blk Px.qbe_tv.is_phi_of_blk; prefine
end QbeTvRef
