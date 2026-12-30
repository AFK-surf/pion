import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0_walk
import Px.QbeTv.M2
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
theorem _root_.Px.qbe_tv.enqueue_pair.ref {H : Heap} {F_ts : Locs} {ts : _root_.qbe_tv.TgtState} {ts' : _} {sh : Aeneas.Std.I32} {th : Aeneas.Std.I32} {F_cand : Locs} {cand : (Pion.Array _root_.qbe_tv.Fact)} {cand' : _} (h_ts : H.rep F_ts ts ts') (h_cand : H.rep F_cand cand cand') (d0 : F_ts.Disj F_cand) :
    Refines Γ H (_root_.qbe_tv.enqueue_pair ts sh th cand) (Px.qbe_tv.enqueue_pair ts' sh th cand') (Ok F_ts F_ts H) := by
  unfold _root_.qbe_tv.enqueue_pair Px.qbe_tv.enqueue_pair; prefine
end QbeTvRef
