import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.codes]
theorem _root_.Px.qbe_tv.tgt_state_new.ref {H : Heap} {nt : Aeneas.Std.I32} {nbs : Aeneas.Std.I32} {nbt : Aeneas.Std.I32}   :
    Refines Γ H (_root_.qbe_tv.tgt_state_new nt nbs nbt) (Px.qbe_tv.tgt_state_new nt nbs nbt) (Ok .none .none H) := by
  unfold _root_.qbe_tv.tgt_state_new Px.qbe_tv.tgt_state_new; prefine
end QbeTvRef
