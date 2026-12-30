import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L4
import PionProofs.QbeTvRefine.build_cert_diag
import PionProofs.QbeTvRefine.cert_fail_code
import Px.QbeTv.M3
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
theorem _root_.Px.qbe_tv.build_cert.ref {H : Heap} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} (h_src : H.rep F_src src src') (h_tgt : H.rep F_tgt tgt tgt')  :
    Refines Γ H (_root_.qbe_tv.build_cert src tgt) (Px.qbe_tv.build_cert src' tgt') (Ok .none .none H) := by
  unfold _root_.qbe_tv.build_cert Px.qbe_tv.build_cert; prefine
theorem _root_.Px.qbe_tv.validate_fn_diag.ref {H : Heap} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} (h_src : H.rep F_src src src') (h_tgt : H.rep F_tgt tgt tgt')  :
    Refines Γ H (_root_.qbe_tv.validate_fn_diag src tgt) (Px.qbe_tv.validate_fn_diag src' tgt') (Ok .none .none H) := by
  unfold _root_.qbe_tv.validate_fn_diag Px.qbe_tv.validate_fn_diag; prefine
theorem _root_.Px.qbe_tv.validate_fn.ref {H : Heap} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} (h_src : H.rep F_src src src') (h_tgt : H.rep F_tgt tgt tgt')  :
    Refines Γ H (_root_.qbe_tv.validate_fn src tgt) (Px.qbe_tv.validate_fn src' tgt') (Ok .none .none H) := by
  unfold _root_.qbe_tv.validate_fn Px.qbe_tv.validate_fn; prefine
end QbeTvRef
