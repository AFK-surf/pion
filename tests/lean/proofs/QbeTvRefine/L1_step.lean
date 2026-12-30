import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0_canon
import PionProofs.QbeTvRefine.L0_phi
import PionProofs.QbeTvRefine.L0a
import PionProofs.QbeTvRefine.L1_eval
import Px.QbeTv.M3
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
theorem _root_.Px.qbe_tv.dead_load_shadowed.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {F_slive : Locs} {slive : (Pion.Array Bool)} {slive' : _} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.Fact)} {fs' : _} {b : Aeneas.Std.I32} {x : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_src : H.rep F_src src src') (h_svid : H.rep F_svid svid svid') (h_slive : H.rep F_slive slive slive') (h_fs : H.rep F_fs fs fs') (d0 : F_vg.Disj F_src) (d1 : F_vg.Disj F_svid) (d2 : F_vg.Disj F_slive) (d3 : F_vg.Disj F_fs) :
    Refines Γ H (_root_.qbe_tv.dead_load_shadowed vg src svid slive fs b x) (Px.qbe_tv.dead_load_shadowed vg' src' svid' slive' fs' b x) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.dead_load_shadowed Px.qbe_tv.dead_load_shadowed; prefine
theorem _root_.Px.qbe_tv.prefer_src_join.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {F_facts : Locs} {facts : (Pion.Array _root_.qbe_tv.Fact)} {facts' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.Fact)} {fs' : _} {sv : _root_.qbe_tv.TView} {tv : _root_.qbe_tv.TView} {r : Aeneas.Std.I32} {tc : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_src : H.rep F_src src src') (h_svid : H.rep F_svid svid svid') (h_facts : H.rep F_facts facts facts') (h_tgt : H.rep F_tgt tgt tgt') (h_fs : H.rep F_fs fs fs') (d0 : F_vg.Disj F_src) (d1 : F_vg.Disj F_svid) (d2 : F_vg.Disj F_facts) (d3 : F_vg.Disj F_tgt) (d4 : F_vg.Disj F_fs) :
    Refines Γ H (_root_.qbe_tv.prefer_src_join vg src svid facts tgt fs sv tv r tc) (Px.qbe_tv.prefer_src_join vg' src' svid' facts' tgt' fs' sv tv r tc) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.prefer_src_join Px.qbe_tv.prefer_src_join; prefine
end QbeTvRef
