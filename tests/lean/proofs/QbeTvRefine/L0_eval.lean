import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0_canon
import PionProofs.QbeTvRefine.L0_canon0b
import PionProofs.QbeTvRefine.L0a
import Px.QbeTv.M2
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
theorem _root_.Px.qbe_tv.eval_inst.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} {b : Aeneas.Std.I32} {i : Aeneas.Std.I32} {leaf_effects : Bool} (h_vg : H.rep F_vg vg vg') (h_vids : H.rep F_vids vids vids') (h_inst : H.rep F_inst inst inst') (d0 : F_vg.Disj F_vids) (d1 : F_vg.Disj F_inst) :
    Refines Γ H (_root_.qbe_tv.eval_inst vg vids inst b i leaf_effects) (Px.qbe_tv.eval_inst vg' vids' inst' b i leaf_effects) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.eval_inst Px.qbe_tv.eval_inst; prefine
theorem _root_.Px.qbe_tv.pending_operand.ref {H : Heap} {F_tv : Locs} {tv : (Pion.Array Aeneas.Std.I32)} {tv' : _} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} (h_tv : H.rep F_tv tv tv') (h_inst : H.rep F_inst inst inst')  :
    Refines Γ H (_root_.qbe_tv.pending_operand tv inst) (Px.qbe_tv.pending_operand tv' inst') (Ok .none .none H) := by
  unfold _root_.qbe_tv.pending_operand Px.qbe_tv.pending_operand; prefine
end QbeTvRef
