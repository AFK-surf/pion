import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0_canon
import PionProofs.QbeTvRefine.L0_canon0a
import PionProofs.QbeTvRefine.L0_canon0b
import PionProofs.QbeTvRefine.L0_helpers
import Px.QbeTv.M2
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
theorem _root_.Px.qbe_tv.term_nsucc.ref {H : Heap} {t : _root_.qbe_tv.Term}   :
    Refines Γ H (_root_.qbe_tv.term_nsucc t) (Px.qbe_tv.term_nsucc t) (Ok .none .none H) := by
  unfold _root_.qbe_tv.term_nsucc Px.qbe_tv.term_nsucc; prefine
theorem _root_.Px.qbe_tv.term_succ.ref {H : Heap} {t : _root_.qbe_tv.Term} {k : Aeneas.Std.I32}   :
    Refines Γ H (_root_.qbe_tv.term_succ t k) (Px.qbe_tv.term_succ t k) (Ok .none .none H) := by
  unfold _root_.qbe_tv.term_succ Px.qbe_tv.term_succ; prefine
theorem _root_.Px.qbe_tv.contains_int.ref {H : Heap} {F_xs : Locs} {xs : (Pion.Array Aeneas.Std.I32)} {xs' : _} {x : Aeneas.Std.I32} (h_xs : H.rep F_xs xs xs')  :
    Refines Γ H (_root_.qbe_tv.contains_int xs x) (Px.qbe_tv.contains_int xs' x) (Ok .none .none H) := by
  unfold Px.qbe_tv.contains_int Rt.Array.contains
  refine Refines.loadP h_xs fun hl => ?_
  rw [contains_int_eq_any hl]
  exact Refines.ret (Ok.plain Heap.To.refl rfl)
theorem _root_.Px.qbe_tv.iota.ref {H : Heap} {n : Aeneas.Std.I32}   :
    Refines Γ H (_root_.qbe_tv.iota n) (Px.qbe_tv.iota n) (Ok .none .none H) := by
  unfold _root_.qbe_tv.iota Px.qbe_tv.iota; prefine
theorem _root_.Px.qbe_tv.atom_use.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {cls : _root_.qbe_tv.Cls} {a : _root_.qbe_tv.Atom} (h_vg : H.rep F_vg vg vg') (h_vids : H.rep F_vids vids vids') (d0 : F_vg.Disj F_vids) :
    Refines Γ H (_root_.qbe_tv.atom_use vg vids cls a) (Px.qbe_tv.atom_use vg' vids' cls a) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.atom_use Px.qbe_tv.atom_use; prefine
theorem _root_.Px.qbe_tv.bin_safe.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {cls : _root_.qbe_tv.Cls} {op : _root_.qbe_tv.BinOp} {av : Aeneas.Std.I32} {bv : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.bin_safe vg cls op av bv) (Px.qbe_tv.bin_safe vg' cls op av bv) (Ok .none .none H) := by
  unfold _root_.qbe_tv.bin_safe Px.qbe_tv.bin_safe; prefine
theorem _root_.Px.qbe_tv.atom_known.ref {H : Heap} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {a : _root_.qbe_tv.Atom} (h_vids : H.rep F_vids vids vids')  :
    Refines Γ H (_root_.qbe_tv.atom_known vids a) (Px.qbe_tv.atom_known vids' a) (Ok .none .none H) := by
  unfold _root_.qbe_tv.atom_known Px.qbe_tv.atom_known; prefine
theorem _root_.Px.qbe_tv.phi_arm_index.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {b : Aeneas.Std.I32} {k : Aeneas.Std.I32} {pred : Aeneas.Std.I32} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.phi_arm_index f b k pred) (Px.qbe_tv.phi_arm_index f' b k pred) (Ok .none .none H) := by
  unfold _root_.qbe_tv.phi_arm_index Px.qbe_tv.phi_arm_index; prefine
theorem _root_.Px.qbe_tv.is_self_arm.ref {H : Heap} {a : _root_.qbe_tv.Atom} {d : Aeneas.Std.I32}   :
    Refines Γ H (_root_.qbe_tv.is_self_arm a d) (Px.qbe_tv.is_self_arm a d) (Ok .none .none H) := by
  unfold _root_.qbe_tv.is_self_arm Px.qbe_tv.is_self_arm; prefine
theorem _root_.Px.qbe_tv.fact_in.ref {H : Heap} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.Fact)} {fs' : _} {vid : Aeneas.Std.I32} {zero : Bool} (h_fs : H.rep F_fs fs fs')  :
    Refines Γ H (_root_.qbe_tv.fact_in fs vid zero) (Px.qbe_tv.fact_in fs' vid zero) (Ok .none .none H) := by
  unfold _root_.qbe_tv.fact_in Px.qbe_tv.fact_in; prefine
theorem _root_.Px.qbe_tv.facts_of.ref {H : Heap} {F_facts : Locs} {facts : (Pion.Array _root_.qbe_tv.Fact)} {facts' : _} {b : Aeneas.Std.I32} (h_facts : H.rep F_facts facts facts')  :
    Refines Γ H (_root_.qbe_tv.facts_of facts b) (Px.qbe_tv.facts_of facts' b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.facts_of Px.qbe_tv.facts_of; prefine
theorem _root_.Px.qbe_tv.is_cmp_node.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {v : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.is_cmp_node vg v) (Px.qbe_tv.is_cmp_node vg' v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.is_cmp_node Px.qbe_tv.is_cmp_node; prefine
theorem _root_.Px.qbe_tv.idom_meet.ref {H : Heap} {F_idom : Locs} {idom : (Pion.Array Aeneas.Std.I32)} {idom' : _} {F_num : Locs} {num : (Pion.Array Aeneas.Std.I32)} {num' : _} {a : Aeneas.Std.I32} {b : Aeneas.Std.I32} (h_idom : H.rep F_idom idom idom') (h_num : H.rep F_num num num')  :
    Refines Γ H (_root_.qbe_tv.idom_meet idom num a b) (Px.qbe_tv.idom_meet idom' num' a b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.idom_meet Px.qbe_tv.idom_meet; prefine
theorem _root_.Px.qbe_tv.avail_atom.ref {H : Heap} {F_cur : Locs} {cur : (Pion.Array Bool)} {cur' : _} {a : _root_.qbe_tv.Atom} (h_cur : H.rep F_cur cur cur')  :
    Refines Γ H (_root_.qbe_tv.avail_atom cur a) (Px.qbe_tv.avail_atom cur' a) (Ok .none .none H) := by
  unfold _root_.qbe_tv.avail_atom Px.qbe_tv.avail_atom; prefine
theorem _root_.Px.qbe_tv.mark_atom.ref {H : Heap} {F_live : Locs} {live : (Pion.Array Bool)} {live' : _} {a : _root_.qbe_tv.Atom} (h_live : H.rep F_live live live')  :
    Refines Γ H (_root_.qbe_tv.mark_atom live a) (Px.qbe_tv.mark_atom live' a) (Ok F_live F_live H) := by
  unfold _root_.qbe_tv.mark_atom Px.qbe_tv.mark_atom; prefine
theorem _root_.Px.qbe_tv.src_effect_elidable.ref {H : Heap} {F_live : Locs} {live : (Pion.Array Bool)} {live' : _} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} (h_live : H.rep F_live live live') (h_inst : H.rep F_inst inst inst')  :
    Refines Γ H (_root_.qbe_tv.src_effect_elidable live inst) (Px.qbe_tv.src_effect_elidable live' inst') (Ok .none .none H) := by
  unfold _root_.qbe_tv.src_effect_elidable Px.qbe_tv.src_effect_elidable; prefine
private theorem push_all_loop0_eq {n : Aeneas.Std.I32} {src out : Pion.Array _root_.qbe_tv.Fact}
    (hn : Pion.Array.length src = Aeneas.Std.Result.ok n) :
    _root_.qbe_tv.push_all_loop0 n src 0#i32 out = Aeneas.Std.Result.ok (n, Pion.Array.extend out src) := by
  unfold _root_.qbe_tv.push_all_loop0 _root_.qbe_tv.push_all_loop0.body
  exact push_loop_eq_extend hn
theorem _root_.Px.qbe_tv.push_all.ref {H : Heap} {F_src : Locs} {src : (Pion.Array _root_.qbe_tv.Fact)} {src' : _} {F_out : Locs} {out : (Pion.Array _root_.qbe_tv.Fact)} {out' : _} (h_src : H.rep F_src src src') (h_out : H.rep F_out out out')  :
    Refines Γ H (_root_.qbe_tv.push_all src out) (Px.qbe_tv.push_all src' out') (Ok .none .none H) := by
  unfold _root_.qbe_tv.push_all Px.qbe_tv.push_all
  obtain ⟨n, hn⟩ := len_ok_of_rep h_src
  simp only [hn, Aeneas.Std.bind_ok, push_all_loop0_eq hn]
  prefine
theorem _root_.Px.qbe_tv.push_indep.ref {H : Heap} {F_m : Locs} {m : (Pion.Array Bool)} {m' : _} {F_src : Locs} {src : (Pion.Array _root_.qbe_tv.Fact)} {src' : _} {F_out : Locs} {out : (Pion.Array _root_.qbe_tv.Fact)} {out' : _} (h_m : H.rep F_m m m') (h_src : H.rep F_src src src') (h_out : H.rep F_out out out')  :
    Refines Γ H (_root_.qbe_tv.push_indep m src out) (Px.qbe_tv.push_indep m' src' out') (Ok .none .none H) := by
  unfold _root_.qbe_tv.push_indep Px.qbe_tv.push_indep; prefine
theorem _root_.Px.qbe_tv.phi_leaf_of.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {sh : Aeneas.Std.I32} {v : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.phi_leaf_of vg f sh v) (Px.qbe_tv.phi_leaf_of vg' f' sh v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.phi_leaf_of Px.qbe_tv.phi_leaf_of; prefine
theorem _root_.Px.qbe_tv.phi_leaf_cls.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {v : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.phi_leaf_cls vg v) (Px.qbe_tv.phi_leaf_cls vg' v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.phi_leaf_cls Px.qbe_tv.phi_leaf_cls; prefine
theorem _root_.Px.qbe_tv.facts_cap.ref {H : Heap}    :
    Refines Γ H (_root_.qbe_tv.facts_cap ) (Px.qbe_tv.facts_cap ) (Ok .none .none H) := by
  unfold _root_.qbe_tv.facts_cap Px.qbe_tv.facts_cap; prefine
theorem _root_.Px.qbe_tv.pending_atom.ref {H : Heap} {F_tv : Locs} {tv : (Pion.Array Aeneas.Std.I32)} {tv' : _} {a : _root_.qbe_tv.Atom} (h_tv : H.rep F_tv tv tv')  :
    Refines Γ H (_root_.qbe_tv.pending_atom tv a) (Px.qbe_tv.pending_atom tv' a) (Ok .none .none H) := by
  unfold _root_.qbe_tv.pending_atom Px.qbe_tv.pending_atom; prefine
end QbeTvRef
