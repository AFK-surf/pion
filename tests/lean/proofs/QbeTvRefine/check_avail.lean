import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0
import PionProofs.QbeTvRefine.L0_canon0b
import PionProofs.QbeTvRefine.L0_wf
import PionProofs.QbeTvRefine.L0a
import Px.QbeTv.M2
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
theorem _root_.Px.qbe_tv.check_avail.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_info : Locs} {info : _root_.qbe_tv.FnInfo} {info' : _} {F_av : Locs} {av : (Pion.Array Bool)} {av' : _} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {F_bm_t : Locs} {bm_t : (Pion.Array Aeneas.Std.I32)} {bm_t' : _} {F_bm_s : Locs} {bm_s : (Pion.Array Aeneas.Std.I32)} {bm_s' : _} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_info : H.rep F_info info info') (h_av : H.rep F_av av av') (h_vids : H.rep F_vids vids vids') (h_bm_t : H.rep F_bm_t bm_t bm_t') (h_bm_s : H.rep F_bm_s bm_s bm_s')  :
    Refines Γ H (_root_.qbe_tv.check_avail vg f info av vids bm_t bm_s) (Px.qbe_tv.check_avail vg' f' info' av' vids' bm_t' bm_s') (Ok .none .none H) := by
  unfold _root_.qbe_tv.check_avail Px.qbe_tv.check_avail; prefine
end QbeTvRef
