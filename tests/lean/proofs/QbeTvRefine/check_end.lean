import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0b
import PionProofs.QbeTvRefine.L1
import PionProofs.QbeTvRefine.L1_eval
import Px.QbeTv.M3
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
theorem _root_.Px.qbe_tv.check_end.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} {F_cert : Locs} {cert : _root_.qbe_tv.Cert} {cert' : _} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.Fact)} {fs' : _} {sc : Aeneas.Std.I32} {tc : Aeneas.Std.I32} {fin : _root_.qbe_tv.EndCert} (h_vg : H.rep F_vg vg vg') (h_src : H.rep F_src src src') (h_tgt : H.rep F_tgt tgt tgt') (h_cert : H.rep F_cert cert cert') (h_fs : H.rep F_fs fs fs') (d0 : F_vg.Disj F_src) (d1 : F_vg.Disj F_tgt) (d2 : F_vg.Disj F_cert) (d3 : F_vg.Disj F_fs) :
    Refines Γ H (_root_.qbe_tv.check_end vg src tgt cert fs sc tc fin) (Px.qbe_tv.check_end vg' src' tgt' cert' fs' sc tc fin) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.check_end Px.qbe_tv.check_end; prefine
end QbeTvRef
