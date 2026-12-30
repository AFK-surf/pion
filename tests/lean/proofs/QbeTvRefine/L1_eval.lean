import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0_canon
import PionProofs.QbeTvRefine.L0_canon0a
import PionProofs.QbeTvRefine.L0_canon0b
import PionProofs.QbeTvRefine.L0a
import PionProofs.QbeTvRefine.apply_facts
import PionProofs.QbeTvRefine.t_eval
import Px.QbeTv.M2
import Px.QbeTv.M3
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
theorem _root_.Px.qbe_tv.eq_under.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.Fact)} {fs' : _} {x : Aeneas.Std.I32} {y : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_fs : H.rep F_fs fs fs') (d0 : F_vg.Disj F_fs) :
    Refines Γ H (_root_.qbe_tv.eq_under vg fs x y) (Px.qbe_tv.eq_under vg' fs' x y) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.eq_under Px.qbe_tv.eq_under; prefine
theorem _root_.Px.qbe_tv.t_atom.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_ts : Locs} {ts : _root_.qbe_tv.TgtState} {ts' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} {F_ti : Locs} {ti : _root_.qbe_tv.FnInfo} {ti' : _} {cls : _root_.qbe_tv.Cls} {a : _root_.qbe_tv.Atom} (h_vg : H.rep F_vg vg vg') (h_ts : H.rep F_ts ts ts') (h_tgt : H.rep F_tgt tgt tgt') (h_ti : H.rep F_ti ti ti') (d0 : F_vg.Disj F_ts) (d1 : F_vg.Disj F_tgt) (d2 : F_vg.Disj F_ti) (d3 : F_ts.Disj F_tgt) (d4 : F_ts.Disj F_ti) :
    Refines Γ H (_root_.qbe_tv.t_atom vg ts tgt ti cls a) (Px.qbe_tv.t_atom vg' ts' tgt' ti' cls a) (Ok (F_vg.or F_ts) (F_vg.or F_ts) H) := by
  unfold _root_.qbe_tv.t_atom Px.qbe_tv.t_atom; prefine
theorem _root_.Px.qbe_tv.tgt_inst_is_effect.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_ts : Locs} {ts : _root_.qbe_tv.TgtState} {ts' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} {F_ti : Locs} {ti : _root_.qbe_tv.FnInfo} {ti' : _} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} (h_vg : H.rep F_vg vg vg') (h_ts : H.rep F_ts ts ts') (h_tgt : H.rep F_tgt tgt tgt') (h_ti : H.rep F_ti ti ti') (h_inst : H.rep F_inst inst inst') (d0 : F_vg.Disj F_ts) (d1 : F_vg.Disj F_tgt) (d2 : F_vg.Disj F_ti) (d3 : F_vg.Disj F_inst) (d4 : F_ts.Disj F_tgt) (d5 : F_ts.Disj F_ti) (d6 : F_ts.Disj F_inst) :
    Refines Γ H (_root_.qbe_tv.tgt_inst_is_effect vg ts tgt ti inst) (Px.qbe_tv.tgt_inst_is_effect vg' ts' tgt' ti' inst') (Ok (F_vg.or F_ts) (F_vg.or F_ts) H) := by
  unfold _root_.qbe_tv.tgt_inst_is_effect Px.qbe_tv.tgt_inst_is_effect; prefine
theorem _root_.Px.qbe_tv.src_view.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.Fact)} {fs' : _} {b : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_svid : H.rep F_svid svid svid') (h_fs : H.rep F_fs fs fs') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_svid) (d2 : F_vg.Disj F_fs) :
    Refines Γ H (_root_.qbe_tv.src_view vg f svid fs b) (Px.qbe_tv.src_view vg' f' svid' fs' b) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.src_view Px.qbe_tv.src_view; prefine
theorem _root_.Px.qbe_tv.tgt_view.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_ts : Locs} {ts : _root_.qbe_tv.TgtState} {ts' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_ti : Locs} {ti : _root_.qbe_tv.FnInfo} {ti' : _} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.Fact)} {fs' : _} {b : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_ts : H.rep F_ts ts ts') (h_f : H.rep F_f f f') (h_ti : H.rep F_ti ti ti') (h_fs : H.rep F_fs fs fs') (d0 : F_vg.Disj F_ts) (d1 : F_vg.Disj F_f) (d2 : F_vg.Disj F_ti) (d3 : F_vg.Disj F_fs) (d4 : F_ts.Disj F_f) (d5 : F_ts.Disj F_ti) (d6 : F_ts.Disj F_fs) :
    Refines Γ H (_root_.qbe_tv.tgt_view vg ts f ti fs b) (Px.qbe_tv.tgt_view vg' ts' f' ti' fs' b) (Ok (F_vg.or F_ts) (F_vg.or F_ts) H) := by
  unfold _root_.qbe_tv.tgt_view Px.qbe_tv.tgt_view; prefine
theorem _root_.Px.qbe_tv.obs_eq.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_ts : Locs} {ts : _root_.qbe_tv.TgtState} {ts' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} {F_ti : Locs} {ti : _root_.qbe_tv.FnInfo} {ti' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.Fact)} {fs' : _} {cls : _root_.qbe_tv.Cls} {sa : _root_.qbe_tv.Atom} {ta : _root_.qbe_tv.Atom} (h_vg : H.rep F_vg vg vg') (h_ts : H.rep F_ts ts ts') (h_tgt : H.rep F_tgt tgt tgt') (h_ti : H.rep F_ti ti ti') (h_svid : H.rep F_svid svid svid') (h_fs : H.rep F_fs fs fs') (d0 : F_vg.Disj F_ts) (d1 : F_vg.Disj F_tgt) (d2 : F_vg.Disj F_ti) (d3 : F_vg.Disj F_svid) (d4 : F_vg.Disj F_fs) (d5 : F_ts.Disj F_tgt) (d6 : F_ts.Disj F_ti) (d7 : F_ts.Disj F_svid) (d8 : F_ts.Disj F_fs) :
    Refines Γ H (_root_.qbe_tv.obs_eq vg ts tgt ti svid fs cls sa ta) (Px.qbe_tv.obs_eq vg' ts' tgt' ti' svid' fs' cls sa ta) (Ok (F_vg.or F_ts) (F_vg.or F_ts) H) := by
  unfold _root_.qbe_tv.obs_eq Px.qbe_tv.obs_eq; prefine
end QbeTvRef
