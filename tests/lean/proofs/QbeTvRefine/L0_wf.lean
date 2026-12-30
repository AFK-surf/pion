import PionProofs.QbeTvReps
import Px.QbeTv.M2
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
theorem _root_.Px.qbe_tv.temp_ok.ref {H : Heap} {nt : Aeneas.Std.I32} {t : Aeneas.Std.I32}   :
    Refines Γ H (_root_.qbe_tv.temp_ok nt t) (Px.qbe_tv.temp_ok nt t) (Ok .none .none H) := by
  unfold _root_.qbe_tv.temp_ok Px.qbe_tv.temp_ok; prefine
theorem _root_.Px.qbe_tv.dst_ok.ref {H : Heap} {nt : Aeneas.Std.I32} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} (h_inst : H.rep F_inst inst inst')  :
    Refines Γ H (_root_.qbe_tv.dst_ok nt inst) (Px.qbe_tv.dst_ok nt inst') (Ok .none .none H) := by
  unfold _root_.qbe_tv.dst_ok Px.qbe_tv.dst_ok; prefine
theorem _root_.Px.qbe_tv.dsts_ok.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.dsts_ok f) (Px.qbe_tv.dsts_ok f') (Ok .none .none H) := by
  unfold _root_.qbe_tv.dsts_ok Px.qbe_tv.dsts_ok; prefine
theorem _root_.Px.qbe_tv.atom_ok.ref {H : Heap} {nt : Aeneas.Std.I32} {a : _root_.qbe_tv.Atom}   :
    Refines Γ H (_root_.qbe_tv.atom_ok nt a) (Px.qbe_tv.atom_ok nt a) (Ok .none .none H) := by
  unfold _root_.qbe_tv.atom_ok Px.qbe_tv.atom_ok; prefine
theorem _root_.Px.qbe_tv.inst_atoms_ok.ref {H : Heap} {nt : Aeneas.Std.I32} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} (h_inst : H.rep F_inst inst inst')  :
    Refines Γ H (_root_.qbe_tv.inst_atoms_ok nt inst) (Px.qbe_tv.inst_atoms_ok nt inst') (Ok .none .none H) := by
  unfold _root_.qbe_tv.inst_atoms_ok Px.qbe_tv.inst_atoms_ok; prefine
theorem _root_.Px.qbe_tv.inst_dst.ref {H : Heap} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} (h_inst : H.rep F_inst inst inst')  :
    Refines Γ H (_root_.qbe_tv.inst_dst inst) (Px.qbe_tv.inst_dst inst') (Ok .none .none H) := by
  unfold _root_.qbe_tv.inst_dst Px.qbe_tv.inst_dst; prefine
theorem _root_.Px.qbe_tv.target_ok.ref {H : Heap} {nb : Aeneas.Std.I32} {s : Aeneas.Std.I32}   :
    Refines Γ H (_root_.qbe_tv.target_ok nb s) (Px.qbe_tv.target_ok nb s) (Ok .none .none H) := by
  unfold _root_.qbe_tv.target_ok Px.qbe_tv.target_ok; prefine
theorem _root_.Px.qbe_tv.wf_code.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.wf_code f) (Px.qbe_tv.wf_code f') (Ok .none .none H) := by
  unfold _root_.qbe_tv.wf_code Px.qbe_tv.wf_code; prefine
theorem _root_.Px.qbe_tv.wf_fn.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.wf_fn f) (Px.qbe_tv.wf_fn f') (Ok .none .none H) := by
  unfold _root_.qbe_tv.wf_fn Px.qbe_tv.wf_fn; prefine
end QbeTvRef
