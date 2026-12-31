import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0_canon0a
import PionProofs.QbeTvRefine.L0_helpers
import PionProofs.QbeTvRefine.L0_canon0b
import PionProofs.QbeTvRefine.L0_wf
import Px.QbeTv.M4
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
theorem _root_.Px.qbe_tv.load_facts_cap.ref {H : Heap}    :
    Refines Γ H (_root_.qbe_tv.load_facts_cap ) (Px.qbe_tv.load_facts_cap ) (Ok .none .none H) := by
  unfold _root_.qbe_tv.load_facts_cap Px.qbe_tv.load_facts_cap; prefine
theorem _root_.Px.qbe_tv.cls_bytes.ref {H : Heap} {c : _root_.qbe_tv.Cls}   :
    Refines Γ H (_root_.qbe_tv.cls_bytes c) (Px.qbe_tv.cls_bytes c) (Ok .none .none H) := by
  unfold _root_.qbe_tv.cls_bytes Px.qbe_tv.cls_bytes; prefine
theorem _root_.Px.qbe_tv.width_bytes.ref {H : Heap} {w : _root_.qbe_tv.MemWidth}   :
    Refines Γ H (_root_.qbe_tv.width_bytes w) (Px.qbe_tv.width_bytes w) (Ok .none .none H) := by
  unfold _root_.qbe_tv.width_bytes Px.qbe_tv.width_bytes; prefine
theorem _root_.Px.qbe_tv.store_read_cls.ref {H : Heap} {w : _root_.qbe_tv.MemWidth}   :
    Refines Γ H (_root_.qbe_tv.store_read_cls w) (Px.qbe_tv.store_read_cls w) (Ok .none .none H) := by
  unfold _root_.qbe_tv.store_read_cls Px.qbe_tv.store_read_cls; prefine
theorem _root_.Px.qbe_tv.sb_mentions.ref {H : Heap} {b : _root_.qbe_tv.SByte} {d : Aeneas.Std.I32}   :
    Refines Γ H (_root_.qbe_tv.sb_mentions b d) (Px.qbe_tv.sb_mentions b d) (Ok .none .none H) := by
  unfold _root_.qbe_tv.sb_mentions Px.qbe_tv.sb_mentions; prefine
theorem _root_.Px.qbe_tv.sb_same.ref {H : Heap} {a : _root_.qbe_tv.SByte} {b : _root_.qbe_tv.SByte}   :
    Refines Γ H (_root_.qbe_tv.sb_same a b) (Px.qbe_tv.sb_same a b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.sb_same Px.qbe_tv.sb_same; prefine
theorem _root_.Px.qbe_tv.sb_fill.ref {H : Heap} {b : _root_.qbe_tv.SByte}   :
    Refines Γ H (_root_.qbe_tv.sb_fill b) (Px.qbe_tv.sb_fill b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.sb_fill Px.qbe_tv.sb_fill; prefine
theorem _root_.Px.qbe_tv.sb_and.ref {H : Heap} {a : _root_.qbe_tv.SByte} {b : _root_.qbe_tv.SByte}   :
    Refines Γ H (_root_.qbe_tv.sb_and a b) (Px.qbe_tv.sb_and a b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.sb_and Px.qbe_tv.sb_and; prefine
theorem _root_.Px.qbe_tv.sb_or.ref {H : Heap} {a : _root_.qbe_tv.SByte} {b : _root_.qbe_tv.SByte}   :
    Refines Γ H (_root_.qbe_tv.sb_or a b) (Px.qbe_tv.sb_or a b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.sb_or Px.qbe_tv.sb_or; prefine
theorem _root_.Px.qbe_tv.is_src.ref {H : Heap} {k : Aeneas.Std.I32} {t : Aeneas.Std.I32}   :
    Refines Γ H (_root_.qbe_tv.is_src k t) (Px.qbe_tv.is_src k t) (Ok .none .none H) := by
  unfold _root_.qbe_tv.is_src Px.qbe_tv.is_src; prefine
theorem _root_.Px.qbe_tv.find_fr.ref {H : Heap} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.LFact)} {fs' : _} {t : Aeneas.Std.I32} {j : Aeneas.Std.I32} (h_fs : H.rep F_fs fs fs')  :
    Refines Γ H (_root_.qbe_tv.find_fr fs t j) (Px.qbe_tv.find_fr fs' t j) (Ok .none .none H) := by
  unfold _root_.qbe_tv.find_fr Px.qbe_tv.find_fr; prefine
theorem _root_.Px.qbe_tv.find_mem.ref {H : Heap} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.LFact)} {fs' : _} {kind : Aeneas.Std.I32} {id : Aeneas.Std.I32} {off : Aeneas.Std.U64} (h_fs : H.rep F_fs fs fs')  :
    Refines Γ H (_root_.qbe_tv.find_mem fs kind id off) (Px.qbe_tv.find_mem fs' kind id off) (Ok .none .none H) := by
  unfold _root_.qbe_tv.find_mem Px.qbe_tv.find_mem; prefine
theorem _root_.Px.qbe_tv.resolve.ref {H : Heap} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.LFact)} {fs' : _} {a : _root_.qbe_tv.Atom} (h_fs : H.rep F_fs fs fs')  :
    Refines Γ H (_root_.qbe_tv.resolve fs a) (Px.qbe_tv.resolve fs' a) (Ok .none .none H) := by
  unfold _root_.qbe_tv.resolve Px.qbe_tv.resolve; prefine
theorem _root_.Px.qbe_tv.atom_byte.ref {H : Heap} {k : Aeneas.Std.I32} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.LFact)} {fs' : _} {c : _root_.qbe_tv.Cls} {a : _root_.qbe_tv.Atom} {j : Aeneas.Std.I32} (h_fs : H.rep F_fs fs fs')  :
    Refines Γ H (_root_.qbe_tv.atom_byte k fs c a j) (Px.qbe_tv.atom_byte k fs' c a j) (Ok .none .none H) := by
  unfold _root_.qbe_tv.atom_byte Px.qbe_tv.atom_byte; prefine
theorem _root_.Px.qbe_tv.un_byte.ref {H : Heap} {k : Aeneas.Std.I32} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.LFact)} {fs' : _} {c : _root_.qbe_tv.Cls} {op : _root_.qbe_tv.UnOp} {a : _root_.qbe_tv.Atom} {j : Aeneas.Std.I32} (h_fs : H.rep F_fs fs fs')  :
    Refines Γ H (_root_.qbe_tv.un_byte k fs c op a j) (Px.qbe_tv.un_byte k fs' c op a j) (Ok .none .none H) := by
  unfold _root_.qbe_tv.un_byte Px.qbe_tv.un_byte; prefine
theorem _root_.Px.qbe_tv.bin_byte.ref {H : Heap} {k : Aeneas.Std.I32} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.LFact)} {fs' : _} {c : _root_.qbe_tv.Cls} {op : _root_.qbe_tv.BinOp} {a : _root_.qbe_tv.Atom} {b : _root_.qbe_tv.Atom} {j : Aeneas.Std.I32} (h_fs : H.rep F_fs fs fs')  :
    Refines Γ H (_root_.qbe_tv.bin_byte k fs c op a b j) (Px.qbe_tv.bin_byte k fs' c op a b j) (Ok .none .none H) := by
  unfold _root_.qbe_tv.bin_byte Px.qbe_tv.bin_byte; prefine
theorem _root_.Px.qbe_tv.inst_byte.ref {H : Heap} {k : Aeneas.Std.I32} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.LFact)} {fs' : _} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} {j : Aeneas.Std.I32} (h_fs : H.rep F_fs fs fs') (h_inst : H.rep F_inst inst inst')  :
    Refines Γ H (_root_.qbe_tv.inst_byte k fs inst j) (Px.qbe_tv.inst_byte k fs' inst' j) (Ok .none .none H) := by
  unfold _root_.qbe_tv.inst_byte Px.qbe_tv.inst_byte; prefine
theorem _root_.Px.qbe_tv.load_byte.ref {H : Heap} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.LFact)} {fs' : _} {c : _root_.qbe_tv.Cls} {w : _root_.qbe_tv.MemWidth} {sg : Bool} {key : _root_.qbe_tv.LKey} {j : Aeneas.Std.I32} (h_fs : H.rep F_fs fs fs')  :
    Refines Γ H (_root_.qbe_tv.load_byte fs c w sg key j) (Px.qbe_tv.load_byte fs' c w sg key j) (Ok .none .none H) := by
  unfold _root_.qbe_tv.load_byte Px.qbe_tv.load_byte; prefine
theorem _root_.Px.qbe_tv.pure_def.ref {H : Heap} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} {d : Aeneas.Std.I32} (h_inst : H.rep F_inst inst inst')  :
    Refines Γ H (_root_.qbe_tv.pure_def inst d) (Px.qbe_tv.pure_def inst' d) (Ok .none .none H) := by
  unfold _root_.qbe_tv.pure_def Px.qbe_tv.pure_def; prefine
theorem _root_.Px.qbe_tv.pure_dst.ref {H : Heap} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} (h_inst : H.rep F_inst inst inst')  :
    Refines Γ H (_root_.qbe_tv.pure_dst inst) (Px.qbe_tv.pure_dst inst') (Ok .none .none H) := by
  unfold _root_.qbe_tv.pure_dst Px.qbe_tv.pure_dst; prefine
theorem _root_.Px.qbe_tv.keep_fact.ref {H : Heap} {f : _root_.qbe_tv.LFact} {mode : Aeneas.Std.I32} {d : Aeneas.Std.I32} {key : _root_.qbe_tv.LKey} {n : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.keep_fact f mode d key n) (Px.qbe_tv.keep_fact f mode d key n) (Ok .none .none H) := by
  unfold _root_.qbe_tv.keep_fact Px.qbe_tv.keep_fact
  simp only [keep_fact_mode_ne4]
  prefine
theorem _root_.Px.qbe_tv.filter_facts.ref {H : Heap} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.LFact)} {fs' : _} {mode : Aeneas.Std.I32} {d : Aeneas.Std.I32} {key : _root_.qbe_tv.LKey} {n : Aeneas.Std.U64} (h_fs : H.rep F_fs fs fs')  :
    Refines Γ H (_root_.qbe_tv.filter_facts fs mode d key n) (Px.qbe_tv.filter_facts fs' mode d key n) (Ok .none .none H) := by
  unfold _root_.qbe_tv.filter_facts Px.qbe_tv.filter_facts; prefine
theorem _root_.Px.qbe_tv.no_key.ref {H : Heap}    :
    Refines Γ H (_root_.qbe_tv.no_key ) (Px.qbe_tv.no_key ) (Ok .none .none H) := by
  unfold _root_.qbe_tv.no_key Px.qbe_tv.no_key; prefine
theorem _root_.Px.qbe_tv.add_fact.ref {H : Heap} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.LFact)} {fs' : _} {f : _root_.qbe_tv.LFact} (h_fs : H.rep F_fs fs fs')  :
    Refines Γ H (_root_.qbe_tv.add_fact fs f) (Px.qbe_tv.add_fact fs' f) (Ok F_fs F_fs H) := by
  unfold _root_.qbe_tv.add_fact Px.qbe_tv.add_fact; prefine
theorem _root_.Px.qbe_tv.src_atom_byte.ref {H : Heap} {c : _root_.qbe_tv.Cls} {a : _root_.qbe_tv.Atom} {j : Aeneas.Std.I32}   :
    Refines Γ H (_root_.qbe_tv.src_atom_byte c a j) (Px.qbe_tv.src_atom_byte c a j) (Ok .none .none H) := by
  unfold _root_.qbe_tv.src_atom_byte Px.qbe_tv.src_atom_byte; prefine
theorem _root_.Px.qbe_tv.add_mem_atom.ref {H : Heap} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.LFact)} {fs' : _} {key : _root_.qbe_tv.LKey} {n : Aeneas.Std.I32} {c : _root_.qbe_tv.Cls} {v : _root_.qbe_tv.Atom} (h_fs : H.rep F_fs fs fs')  :
    Refines Γ H (_root_.qbe_tv.add_mem_atom fs key n c v) (Px.qbe_tv.add_mem_atom fs' key n c v) (Ok F_fs F_fs H) := by
  unfold _root_.qbe_tv.add_mem_atom Px.qbe_tv.add_mem_atom; prefine
theorem _root_.Px.qbe_tv.step_src.ref {H : Heap} {k : Aeneas.Std.I32} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.LFact)} {fs' : _} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} (h_fs : H.rep F_fs fs fs') (h_inst : H.rep F_inst inst inst')  :
    Refines Γ H (_root_.qbe_tv.step_src k fs inst) (Px.qbe_tv.step_src k fs' inst') (Ok .none .none H) := by
  unfold _root_.qbe_tv.step_src Px.qbe_tv.step_src; prefine
theorem _root_.Px.qbe_tv.step_fresh.ref {H : Heap} {k : Aeneas.Std.I32} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.LFact)} {fs' : _} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} {d : Aeneas.Std.I32} (h_fs : H.rep F_fs fs fs') (h_inst : H.rep F_inst inst inst')  :
    Refines Γ H (_root_.qbe_tv.step_fresh k fs inst d) (Px.qbe_tv.step_fresh k fs' inst' d) (Ok .none .none H) := by
  unfold _root_.qbe_tv.step_fresh Px.qbe_tv.step_fresh; prefine
theorem _root_.Px.qbe_tv.load_replaced.ref {H : Heap} {k : Aeneas.Std.I32} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.LFact)} {fs' : _} {F_sinst : Locs} {sinst : _root_.qbe_tv.Inst} {sinst' : _} {F_tinst : Locs} {tinst : _root_.qbe_tv.Inst} {tinst' : _} (h_fs : H.rep F_fs fs fs') (h_sinst : H.rep F_sinst sinst sinst') (h_tinst : H.rep F_tinst tinst tinst')  :
    Refines Γ H (_root_.qbe_tv.load_replaced k fs sinst tinst) (Px.qbe_tv.load_replaced k fs' sinst' tinst') (Ok .none .none H) := by
  unfold _root_.qbe_tv.load_replaced Px.qbe_tv.load_replaced; prefine
theorem _root_.Px.qbe_tv.call_args_same.ref {H : Heap} {F_a : Locs} {a : (Pion.Array _root_.qbe_tv.CallArg)} {a' : _} {F_b : Locs} {b : (Pion.Array _root_.qbe_tv.CallArg)} {b' : _} (h_a : H.rep F_a a a') (h_b : H.rep F_b b b')  :
    Refines Γ H (_root_.qbe_tv.call_args_same a b) (Px.qbe_tv.call_args_same a' b') (Ok .none .none H) := by
  unfold _root_.qbe_tv.call_args_same Px.qbe_tv.call_args_same; prefine
theorem _root_.Px.qbe_tv.inst_same.ref {H : Heap} {F_a : Locs} {a : _root_.qbe_tv.Inst} {a' : _} {F_b : Locs} {b : _root_.qbe_tv.Inst} {b' : _} (h_a : H.rep F_a a a') (h_b : H.rep F_b b b')  :
    Refines Γ H (_root_.qbe_tv.inst_same a b) (Px.qbe_tv.inst_same a' b') (Ok .none .none H) := by
  unfold _root_.qbe_tv.inst_same Px.qbe_tv.inst_same; prefine
theorem _root_.Px.qbe_tv.term_same.ref {H : Heap} {a : _root_.qbe_tv.Term} {b : _root_.qbe_tv.Term}   :
    Refines Γ H (_root_.qbe_tv.term_same a b) (Px.qbe_tv.term_same a b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.term_same Px.qbe_tv.term_same; prefine
theorem _root_.Px.qbe_tv.phis_same.ref {H : Heap} {F_a : Locs} {a : (Pion.Array _root_.qbe_tv.Phi)} {a' : _} {F_b : Locs} {b : (Pion.Array _root_.qbe_tv.Phi)} {b' : _} (h_a : H.rep F_a a a') (h_b : H.rep F_b b b')  :
    Refines Γ H (_root_.qbe_tv.phis_same a b) (Px.qbe_tv.phis_same a' b') (Ok .none .none H) := by
  unfold _root_.qbe_tv.phis_same Px.qbe_tv.phis_same; prefine
theorem _root_.Px.qbe_tv.walk_block.ref {H : Heap} {k : Aeneas.Std.I32} {F_fs0 : Locs} {fs0 : (Pion.Array _root_.qbe_tv.LFact)} {fs0' : _} {F_si : Locs} {si : (Pion.Array _root_.qbe_tv.Inst)} {si' : _} {F_ti : Locs} {ti : (Pion.Array _root_.qbe_tv.Inst)} {ti' : _} (h_fs0 : H.rep F_fs0 fs0 fs0') (h_si : H.rep F_si si si') (h_ti : H.rep F_ti ti ti')  :
    Refines Γ H (_root_.qbe_tv.walk_block k fs0 si ti) (Px.qbe_tv.walk_block k fs0' si' ti') (Ok .none .none H) := by
  unfold _root_.qbe_tv.walk_block Px.qbe_tv.walk_block; prefine
theorem _root_.Px.qbe_tv.add_pred.ref {H : Heap} {F_up : Locs} {up : (Pion.Array Aeneas.Std.I32)} {up' : _} {s : Aeneas.Std.I32} {b : Aeneas.Std.I32} (h_up : H.rep F_up up up')  :
    Refines Γ H (_root_.qbe_tv.add_pred up s b) (Px.qbe_tv.add_pred up' s b) (Ok F_up F_up H) := by
  unfold _root_.qbe_tv.add_pred Px.qbe_tv.add_pred; prefine
theorem _root_.Px.qbe_tv.unique_preds.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.unique_preds f) (Px.qbe_tv.unique_preds f') (Ok .none .none H) := by
  unfold _root_.qbe_tv.unique_preds Px.qbe_tv.unique_preds; prefine
theorem _root_.Px.qbe_tv.enter_facts.ref {H : Heap} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.LFact)} {fs' : _} {F_phis : Locs} {phis : (Pion.Array _root_.qbe_tv.Phi)} {phis' : _} (h_fs : H.rep F_fs fs fs') (h_phis : H.rep F_phis phis phis')  :
    Refines Γ H (_root_.qbe_tv.enter_facts fs phis) (Px.qbe_tv.enter_facts fs' phis') (Ok .none .none H) := by
  unfold _root_.qbe_tv.enter_facts Px.qbe_tv.enter_facts; prefine
theorem _root_.Px.qbe_tv.validate_load_fn.ref {H : Heap} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} (h_src : H.rep F_src src src') (h_tgt : H.rep F_tgt tgt tgt')  :
    Refines Γ H (_root_.qbe_tv.validate_load_fn src tgt) (Px.qbe_tv.validate_load_fn src' tgt') (Ok .none .none H) := by
  unfold _root_.qbe_tv.validate_load_fn Px.qbe_tv.validate_load_fn; prefine
theorem _root_.Px.qbe_tv.load_fail_code.ref {H : Heap} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} (h_src : H.rep F_src src src') (h_tgt : H.rep F_tgt tgt tgt')  :
    Refines Γ H (_root_.qbe_tv.load_fail_code src tgt) (Px.qbe_tv.load_fail_code src' tgt') (Ok .none .none H) := by
  unfold _root_.qbe_tv.load_fail_code Px.qbe_tv.load_fail_code; prefine
end QbeTvRef
