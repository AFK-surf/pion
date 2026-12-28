import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0
import PionProofs.QbeTvRefine.L1
import PionProofs.QbeTvRefine.check_end
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.codes]
theorem _root_.Px.qbe_tv.replay_pair.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_si : Locs} {si : _root_.qbe_tv.FnInfo} {si' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} {F_ti : Locs} {ti : _root_.qbe_tv.FnInfo} {ti' : _} {F_cert : Locs} {cert : _root_.qbe_tv.Cert} {cert' : _} {F_p : Locs} {p : _root_.qbe_tv.PairCert} {p' : _} (h_vg : H.rep F_vg vg vg') (h_src : H.rep F_src src src') (h_si : H.rep F_si si si') (h_tgt : H.rep F_tgt tgt tgt') (h_ti : H.rep F_ti ti ti') (h_cert : H.rep F_cert cert cert') (h_p : H.rep F_p p p') (d0 : F_vg.Disj F_src) (d1 : F_vg.Disj F_si) (d2 : F_vg.Disj F_tgt) (d3 : F_vg.Disj F_ti) (d4 : F_vg.Disj F_cert) (d5 : F_vg.Disj F_p) :
    Refines Γ H (_root_.qbe_tv.replay_pair vg src si tgt ti cert p) (Px.qbe_tv.replay_pair vg' src' si' tgt' ti' cert' p') (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.replay_pair Px.qbe_tv.replay_pair; prefine
end QbeTvRef
