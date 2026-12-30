import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0_canon
import PionProofs.QbeTvRefine.L0_canon0a
import PionProofs.QbeTvRefine.L0_canon0b
import PionProofs.QbeTvRefine.L0_edge
import PionProofs.QbeTvRefine.L0_eval
import PionProofs.QbeTvRefine.L0_walk
import PionProofs.QbeTvRefine.L0_wf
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
theorem _root_.Px.qbe_tv.is_edge.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {p : Aeneas.Std.I32} {s : Aeneas.Std.I32} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.is_edge f p s) (Px.qbe_tv.is_edge f' p s) (Ok .none .none H) := by
  unfold _root_.qbe_tv.is_edge Px.qbe_tv.is_edge; prefine
theorem _root_.Px.qbe_tv.build_info.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.build_info f) (Px.qbe_tv.build_info f') (Ok .none .none H) := by
  unfold _root_.qbe_tv.build_info Px.qbe_tv.build_info; prefine
theorem _root_.Px.qbe_tv.operands_known.ref {H : Heap} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} (h_vids : H.rep F_vids vids vids') (h_inst : H.rep F_inst inst inst')  :
    Refines Γ H (_root_.qbe_tv.operands_known vids inst) (Px.qbe_tv.operands_known vids' inst') (Ok .none .none H) := by
  unfold _root_.qbe_tv.operands_known Px.qbe_tv.operands_known; prefine
theorem _root_.Px.qbe_tv.rev_postorder.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {nb : Aeneas.Std.I32} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.rev_postorder f nb) (Px.qbe_tv.rev_postorder f' nb) (Ok .none .none H) := by
  unfold _root_.qbe_tv.rev_postorder Px.qbe_tv.rev_postorder; prefine
theorem _root_.Px.qbe_tv.compute_idom.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {nb : Aeneas.Std.I32} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.compute_idom f nb) (Px.qbe_tv.compute_idom f' nb) (Ok .none .none H) := by
  unfold _root_.qbe_tv.compute_idom Px.qbe_tv.compute_idom; prefine
theorem _root_.Px.qbe_tv.compute_avail.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_info : Locs} {info : _root_.qbe_tv.FnInfo} {info' : _} (h_f : H.rep F_f f f') (h_info : H.rep F_info info info')  :
    Refines Γ H (_root_.qbe_tv.compute_avail f info) (Px.qbe_tv.compute_avail f' info') (Ok .none .none H) := by
  unfold _root_.qbe_tv.compute_avail Px.qbe_tv.compute_avail; prefine
theorem _root_.Px.qbe_tv.avail_inst_ops.ref {H : Heap} {F_cur : Locs} {cur : (Pion.Array Bool)} {cur' : _} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} (h_cur : H.rep F_cur cur cur') (h_inst : H.rep F_inst inst inst')  :
    Refines Γ H (_root_.qbe_tv.avail_inst_ops cur inst) (Px.qbe_tv.avail_inst_ops cur' inst') (Ok .none .none H) := by
  unfold _root_.qbe_tv.avail_inst_ops Px.qbe_tv.avail_inst_ops; prefine
theorem _root_.Px.qbe_tv.avail_term_ops.ref {H : Heap} {F_cur : Locs} {cur : (Pion.Array Bool)} {cur' : _} {t : _root_.qbe_tv.Term} (h_cur : H.rep F_cur cur cur')  :
    Refines Γ H (_root_.qbe_tv.avail_term_ops cur t) (Px.qbe_tv.avail_term_ops cur' t) (Ok .none .none H) := by
  unfold _root_.qbe_tv.avail_term_ops Px.qbe_tv.avail_term_ops; prefine
theorem _root_.Px.qbe_tv.mark_inst_ops.ref {H : Heap} {F_live : Locs} {live : (Pion.Array Bool)} {live' : _} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} (h_live : H.rep F_live live live') (h_inst : H.rep F_inst inst inst') (d0 : F_live.Disj F_inst) :
    Refines Γ H (_root_.qbe_tv.mark_inst_ops live inst) (Px.qbe_tv.mark_inst_ops live' inst') (Ok F_live F_live H) := by
  unfold _root_.qbe_tv.mark_inst_ops Px.qbe_tv.mark_inst_ops; prefine
theorem _root_.Px.qbe_tv.src_live.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_info : Locs} {info : _root_.qbe_tv.FnInfo} {info' : _} (h_f : H.rep F_f f f') (h_info : H.rep F_info info info')  :
    Refines Γ H (_root_.qbe_tv.src_live f info) (Px.qbe_tv.src_live f' info') (Ok .none .none H) := by
  unfold _root_.qbe_tv.src_live Px.qbe_tv.src_live; prefine
theorem _root_.Px.qbe_tv.fact_in_blk.ref {H : Heap} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.Fact)} {fs' : _} {b : Aeneas.Std.I32} {vid : Aeneas.Std.I32} {zero : Bool} (h_fs : H.rep F_fs fs fs')  :
    Refines Γ H (_root_.qbe_tv.fact_in_blk fs b vid zero) (Px.qbe_tv.fact_in_blk fs' b vid zero) (Ok .none .none H) := by
  unfold _root_.qbe_tv.fact_in_blk Px.qbe_tv.fact_in_blk; prefine
theorem _root_.Px.qbe_tv.fact_intersect.ref {H : Heap} {F_a : Locs} {a : (Pion.Array _root_.qbe_tv.Fact)} {a' : _} {F_b : Locs} {b : (Pion.Array _root_.qbe_tv.Fact)} {b' : _} (h_a : H.rep F_a a a') (h_b : H.rep F_b b b')  :
    Refines Γ H (_root_.qbe_tv.fact_intersect a b) (Px.qbe_tv.fact_intersect a' b') (Ok .none .none H) := by
  unfold _root_.qbe_tv.fact_intersect Px.qbe_tv.fact_intersect; prefine
theorem _root_.Px.qbe_tv.fact_same_set.ref {H : Heap} {F_a : Locs} {a : (Pion.Array _root_.qbe_tv.Fact)} {a' : _} {F_b : Locs} {b : (Pion.Array _root_.qbe_tv.Fact)} {b' : _} (h_a : H.rep F_a a a') (h_b : H.rep F_b b b')  :
    Refines Γ H (_root_.qbe_tv.fact_same_set a b) (Px.qbe_tv.fact_same_set a' b') (Ok .none .none H) := by
  unfold _root_.qbe_tv.fact_same_set Px.qbe_tv.fact_same_set; prefine
theorem _root_.Px.qbe_tv.edge_set_of.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {F_pf : Locs} {pf : (Pion.Array _root_.qbe_tv.Fact)} {pf' : _} {p : Aeneas.Std.I32} {s : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_vids : H.rep F_vids vids vids') (h_pf : H.rep F_pf pf pf') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_vids) (d2 : F_vg.Disj F_pf) :
    Refines Γ H (_root_.qbe_tv.edge_set_of vg f vids pf p s) (Px.qbe_tv.edge_set_of vg' f' vids' pf' p s) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.edge_set_of Px.qbe_tv.edge_set_of; prefine
theorem _root_.Px.qbe_tv.check_facts.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_info : Locs} {info : _root_.qbe_tv.FnInfo} {info' : _} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {F_facts : Locs} {facts : (Pion.Array _root_.qbe_tv.Fact)} {facts' : _} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_info : H.rep F_info info info') (h_vids : H.rep F_vids vids vids') (h_facts : H.rep F_facts facts facts') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_info) (d2 : F_vg.Disj F_vids) (d3 : F_vg.Disj F_facts) :
    Refines Γ H (_root_.qbe_tv.check_facts vg f info vids facts) (Px.qbe_tv.check_facts vg' f' info' vids' facts') (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.check_facts Px.qbe_tv.check_facts; prefine
theorem _root_.Px.qbe_tv.tgt_effect_c.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_tvid : Locs} {tvid : (Pion.Array Aeneas.Std.I32)} {tvid' : _} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} (h_vg : H.rep F_vg vg vg') (h_tvid : H.rep F_tvid tvid tvid') (h_inst : H.rep F_inst inst inst') (d0 : F_vg.Disj F_tvid) (d1 : F_vg.Disj F_inst) :
    Refines Γ H (_root_.qbe_tv.tgt_effect_c vg tvid inst) (Px.qbe_tv.tgt_effect_c vg' tvid' inst') (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.tgt_effect_c Px.qbe_tv.tgt_effect_c; prefine
theorem _root_.Px.qbe_tv.check_tgt_defs.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_info : Locs} {info : _root_.qbe_tv.FnInfo} {info' : _} {F_tvid : Locs} {tvid : (Pion.Array Aeneas.Std.I32)} {tvid' : _} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_info : H.rep F_info info info') (h_tvid : H.rep F_tvid tvid tvid') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_info) (d2 : F_vg.Disj F_tvid) :
    Refines Γ H (_root_.qbe_tv.check_tgt_defs vg f info tvid) (Px.qbe_tv.check_tgt_defs vg' f' info' tvid') (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.check_tgt_defs Px.qbe_tv.check_tgt_defs; prefine
theorem _root_.Px.qbe_tv.skip_src_pure.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {b : Aeneas.Std.I32} {x0 : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_svid : H.rep F_svid svid svid')  :
    Refines Γ H (_root_.qbe_tv.skip_src_pure vg f svid b x0) (Px.qbe_tv.skip_src_pure vg' f' svid' b x0) (Ok .none .none H) := by
  unfold _root_.qbe_tv.skip_src_pure Px.qbe_tv.skip_src_pure; prefine
theorem _root_.Px.qbe_tv.tgt_pure_c.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_tvid : Locs} {tvid : (Pion.Array Aeneas.Std.I32)} {tvid' : _} {b : Aeneas.Std.I32} {i : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_tvid : H.rep F_tvid tvid tvid') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_tvid) :
    Refines Γ H (_root_.qbe_tv.tgt_pure_c vg f tvid b i) (Px.qbe_tv.tgt_pure_c vg' f' tvid' b i) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.tgt_pure_c Px.qbe_tv.tgt_pure_c; prefine
theorem _root_.Px.qbe_tv.head_ok.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} {F_tvid : Locs} {tvid : (Pion.Array Aeneas.Std.I32)} {tvid' : _} {sb : Aeneas.Std.I32} {tb : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_src : H.rep F_src src src') (h_svid : H.rep F_svid svid svid') (h_tgt : H.rep F_tgt tgt tgt') (h_tvid : H.rep F_tvid tvid tvid')  :
    Refines Γ H (_root_.qbe_tv.head_ok vg src svid tgt tvid sb tb) (Px.qbe_tv.head_ok vg' src' svid' tgt' tvid' sb tb) (Ok .none F_vg H) := by
  unfold _root_.qbe_tv.head_ok Px.qbe_tv.head_ok; prefine
theorem _root_.Px.qbe_tv.absorb_ok.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} {F_tvid : Locs} {tvid : (Pion.Array Aeneas.Std.I32)} {tvid' : _} {m : Aeneas.Std.I32} {pred : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_tgt : H.rep F_tgt tgt tgt') (h_tvid : H.rep F_tvid tvid tvid') (d0 : F_vg.Disj F_tgt) (d1 : F_vg.Disj F_tvid) :
    Refines Γ H (_root_.qbe_tv.absorb_ok vg tgt tvid m pred) (Px.qbe_tv.absorb_ok vg' tgt' tvid' m pred) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.absorb_ok Px.qbe_tv.absorb_ok; prefine
end QbeTvRef
