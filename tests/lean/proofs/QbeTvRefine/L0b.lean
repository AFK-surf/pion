import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0_canon
import PionProofs.QbeTvRefine.L0_canon0a
import PionProofs.QbeTvRefine.L0_canon0b
import Px.QbeTv.M2
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
theorem _root_.Px.qbe_tv.src_inst_is_effect.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} {b : Aeneas.Std.I32} {i : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_svid : H.rep F_svid svid svid') (h_inst : H.rep F_inst inst inst')  :
    Refines Γ H (_root_.qbe_tv.src_inst_is_effect vg svid inst b i) (Px.qbe_tv.src_inst_is_effect vg' svid' inst' b i) (Ok .none .none H) := by
  unfold _root_.qbe_tv.src_inst_is_effect Px.qbe_tv.src_inst_is_effect; prefine
theorem _root_.Px.qbe_tv.blk_has_phi_leaf.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {b : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_svid : H.rep F_svid svid svid')  :
    Refines Γ H (_root_.qbe_tv.blk_has_phi_leaf vg f svid b) (Px.qbe_tv.blk_has_phi_leaf vg' f' svid' b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.blk_has_phi_leaf Px.qbe_tv.blk_has_phi_leaf; prefine
theorem _root_.Px.qbe_tv.is_trivial.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {b : Aeneas.Std.I32} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.is_trivial f b) (Px.qbe_tv.is_trivial f' b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.is_trivial Px.qbe_tv.is_trivial; prefine
theorem _root_.Px.qbe_tv.is_pure_jmp.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {b : Aeneas.Std.I32} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.is_pure_jmp f b) (Px.qbe_tv.is_pure_jmp f' b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.is_pure_jmp Px.qbe_tv.is_pure_jmp; prefine
theorem _root_.Px.qbe_tv.is_pure_branch.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {b : Aeneas.Std.I32} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.is_pure_branch f b) (Px.qbe_tv.is_pure_branch f' b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.is_pure_branch Px.qbe_tv.is_pure_branch; prefine
theorem _root_.Px.qbe_tv.phis_kept.ref {H : Heap} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_ti : Locs} {ti : _root_.qbe_tv.FnInfo} {ti' : _} {b : Aeneas.Std.I32} (h_src : H.rep F_src src src') (h_ti : H.rep F_ti ti ti')  :
    Refines Γ H (_root_.qbe_tv.phis_kept src ti b) (Px.qbe_tv.phis_kept src' ti' b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.phis_kept Px.qbe_tv.phis_kept; prefine
theorem _root_.Px.qbe_tv.view_jmp.ref {H : Heap} {v : _root_.qbe_tv.TView}   :
    Refines Γ H (_root_.qbe_tv.view_jmp v) (Px.qbe_tv.view_jmp v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.view_jmp Px.qbe_tv.view_jmp; prefine
theorem _root_.Px.qbe_tv.store_view.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {w : _root_.qbe_tv.MemWidth} {v : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.store_view vg w v) (Px.qbe_tv.store_view vg' w v) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.store_view Px.qbe_tv.store_view; prefine
theorem _root_.Px.qbe_tv.store_cls.ref {H : Heap} {w : _root_.qbe_tv.MemWidth}   :
    Refines Γ H (_root_.qbe_tv.store_cls w) (Px.qbe_tv.store_cls w) (Ok .none .none H) := by
  unfold _root_.qbe_tv.store_cls Px.qbe_tv.store_cls; prefine
theorem _root_.Px.qbe_tv.assign_tgt.ref {H : Heap} {F_ts : Locs} {ts : _root_.qbe_tv.TgtState} {ts' : _} {td : Aeneas.Std.I32} {v : Aeneas.Std.I32} (h_ts : H.rep F_ts ts ts')  :
    Refines Γ H (_root_.qbe_tv.assign_tgt ts td v) (Px.qbe_tv.assign_tgt ts' td v) (Ok F_ts F_ts H) := by
  unfold _root_.qbe_tv.assign_tgt Px.qbe_tv.assign_tgt; prefine
theorem _root_.Px.qbe_tv.find_phi.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {b : Aeneas.Std.I32} {d : Aeneas.Std.I32} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.find_phi f b d) (Px.qbe_tv.find_phi f' b d) (Ok .none .none H) := by
  unfold _root_.qbe_tv.find_phi Px.qbe_tv.find_phi; prefine
theorem _root_.Px.qbe_tv.bm_add.ref {H : Heap} {F_ts : Locs} {ts : _root_.qbe_tv.TgtState} {ts' : _} {tb : Aeneas.Std.I32} {sb : Aeneas.Std.I32} (h_ts : H.rep F_ts ts ts')  :
    Refines Γ H (_root_.qbe_tv.bm_add ts tb sb) (Px.qbe_tv.bm_add ts' tb sb) (Ok F_ts F_ts H) := by
  unfold _root_.qbe_tv.bm_add Px.qbe_tv.bm_add; prefine
theorem _root_.Px.qbe_tv.bm_sorted.ref {H : Heap} {F_ts : Locs} {ts : _root_.qbe_tv.TgtState} {ts' : _} {which : Aeneas.Std.I32} (h_ts : H.rep F_ts ts ts')  :
    Refines Γ H (_root_.qbe_tv.bm_sorted ts which) (Px.qbe_tv.bm_sorted ts' which) (Ok .none .none H) := by
  unfold _root_.qbe_tv.bm_sorted Px.qbe_tv.bm_sorted; prefine
theorem _root_.Px.qbe_tv.is_load.ref {H : Heap} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} (h_inst : H.rep F_inst inst inst')  :
    Refines Γ H (_root_.qbe_tv.is_load inst) (Px.qbe_tv.is_load inst') (Ok .none .none H) := by
  unfold _root_.qbe_tv.is_load Px.qbe_tv.is_load; prefine
theorem _root_.Px.qbe_tv.empty_hop.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {s : Aeneas.Std.I32} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.empty_hop f s) (Px.qbe_tv.empty_hop f' s) (Ok .none .none H) := by
  unfold _root_.qbe_tv.empty_hop Px.qbe_tv.empty_hop; prefine
theorem _root_.Px.qbe_tv.sel_hints.ref {H : Heap} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_si : Locs} {si : _root_.qbe_tv.FnInfo} {si' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} {F_ti : Locs} {ti : _root_.qbe_tv.FnInfo} {ti' : _} (h_src : H.rep F_src src src') (h_si : H.rep F_si si si') (h_tgt : H.rep F_tgt tgt tgt') (h_ti : H.rep F_ti ti ti')  :
    Refines Γ H (_root_.qbe_tv.sel_hints src si tgt ti) (Px.qbe_tv.sel_hints src' si' tgt' ti') (Ok .none .none H) := by
  unfold _root_.qbe_tv.sel_hints Px.qbe_tv.sel_hints; prefine
theorem _root_.Px.qbe_tv.check_vg_dag.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.check_vg_dag vg) (Px.qbe_tv.check_vg_dag vg') (Ok .none .none H) := by
  unfold _root_.qbe_tv.check_vg_dag Px.qbe_tv.check_vg_dag; prefine
theorem _root_.Px.qbe_tv.vids_ok.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {n : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_vids : H.rep F_vids vids vids')  :
    Refines Γ H (_root_.qbe_tv.vids_ok vg vids n) (Px.qbe_tv.vids_ok vg' vids' n) (Ok .none .none H) := by
  unfold _root_.qbe_tv.vids_ok Px.qbe_tv.vids_ok; prefine
theorem _root_.Px.qbe_tv.bm_has.ref {H : Heap} {F_cert : Locs} {cert : _root_.qbe_tv.Cert} {cert' : _} {tb : Aeneas.Std.I32} {sb : Aeneas.Std.I32} (h_cert : H.rep F_cert cert cert')  :
    Refines Γ H (_root_.qbe_tv.bm_has cert tb sb) (Px.qbe_tv.bm_has cert' tb sb) (Ok .none .none H) := by
  unfold _root_.qbe_tv.bm_has Px.qbe_tv.bm_has; prefine
theorem _root_.Px.qbe_tv.same_result.ref {H : Heap} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {F_tvid : Locs} {tvid : (Pion.Array Aeneas.Std.I32)} {tvid' : _} {sd : Aeneas.Std.I32} {td : Aeneas.Std.I32} (h_svid : H.rep F_svid svid svid') (h_tvid : H.rep F_tvid tvid tvid')  :
    Refines Γ H (_root_.qbe_tv.same_result svid tvid sd td) (Px.qbe_tv.same_result svid' tvid' sd td) (Ok .none .none H) := by
  unfold _root_.qbe_tv.same_result Px.qbe_tv.same_result; prefine
theorem _root_.Px.qbe_tv.src_skippable.ref {H : Heap} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} (h_inst : H.rep F_inst inst inst')  :
    Refines Γ H (_root_.qbe_tv.src_skippable inst) (Px.qbe_tv.src_skippable inst') (Ok .none .none H) := by
  unfold _root_.qbe_tv.src_skippable Px.qbe_tv.src_skippable; prefine
theorem _root_.Px.qbe_tv.src_enter_scope_ok.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} {F_tvid : Locs} {tvid : (Pion.Array Aeneas.Std.I32)} {tvid' : _} {tc : Aeneas.Std.I32} {sj : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_tgt : H.rep F_tgt tgt tgt') (h_tvid : H.rep F_tvid tvid tvid')  :
    Refines Γ H (_root_.qbe_tv.src_enter_scope_ok vg tgt tvid tc sj) (Px.qbe_tv.src_enter_scope_ok vg' tgt' tvid' tc sj) (Ok .none .none H) := by
  unfold _root_.qbe_tv.src_enter_scope_ok Px.qbe_tv.src_enter_scope_ok; prefine
theorem _root_.Px.qbe_tv.cmp_zero.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {c : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.cmp_zero vg c) (Px.qbe_tv.cmp_zero vg' c) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.cmp_zero Px.qbe_tv.cmp_zero; prefine
end QbeTvRef
