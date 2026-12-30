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
theorem _root_.Px.qbe_tv.phis_same_args.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {b : Aeneas.Std.I32} {k1 : Aeneas.Std.I32} {k2 : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_vids : H.rep F_vids vids vids') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_vids) :
    Refines Γ H (_root_.qbe_tv.phis_same_args vg f vids b k1 k2) (Px.qbe_tv.phis_same_args vg' f' vids' b k1 k2) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.phis_same_args Px.qbe_tv.phis_same_args; prefine
theorem _root_.Px.qbe_tv.sole_pred.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {p : Aeneas.Std.I32} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.sole_pred f p) (Px.qbe_tv.sole_pred f' p) (Ok .none .none H) := by
  unfold _root_.qbe_tv.sole_pred Px.qbe_tv.sole_pred; prefine
theorem _root_.Px.qbe_tv.arm_branch.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {q : Aeneas.Std.I32} {b : Aeneas.Std.I32} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.arm_branch f q b) (Px.qbe_tv.arm_branch f' q b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.arm_branch Px.qbe_tv.arm_branch; prefine
theorem _root_.Px.qbe_tv.facts_contradict.ref {H : Heap} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.Fact)} {fs' : _} (h_fs : H.rep F_fs fs fs')  :
    Refines Γ H (_root_.qbe_tv.facts_contradict fs) (Px.qbe_tv.facts_contradict fs') (Ok .none .none H) := by
  unfold _root_.qbe_tv.facts_contradict Px.qbe_tv.facts_contradict; prefine
theorem _root_.Px.qbe_tv.phi_is_01.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {b : Aeneas.Std.I32} {k : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_vids : H.rep F_vids vids vids') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_vids) :
    Refines Γ H (_root_.qbe_tv.phi_is_01 vg f vids b k) (Px.qbe_tv.phi_is_01 vg' f' vids' b k) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.phi_is_01 Px.qbe_tv.phi_is_01; prefine
theorem _root_.Px.qbe_tv.empty_diamond.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {b : Aeneas.Std.I32} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.empty_diamond f b) (Px.qbe_tv.empty_diamond f' b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.empty_diamond Px.qbe_tv.empty_diamond; prefine
end QbeTvRef
