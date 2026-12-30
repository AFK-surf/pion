import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0_canon0b
import PionProofs.QbeTvRefine.L0_edge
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
theorem _root_.Px.qbe_tv.chain_enter.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {F_facts : Locs} {facts : (Pion.Array _root_.qbe_tv.Fact)} {facts' : _} {F_cf : Locs} {cf : (Pion.Array _root_.qbe_tv.Fact)} {cf' : _} {sc : Aeneas.Std.I32} {sj : Aeneas.Std.I32} {edge : Bool} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_vids : H.rep F_vids vids vids') (h_facts : H.rep F_facts facts facts') (h_cf : H.rep F_cf cf cf') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_vids) (d2 : F_vg.Disj F_facts) (d3 : F_vg.Disj F_cf) :
    Refines Γ H (_root_.qbe_tv.chain_enter vg f vids facts cf sc sj edge) (Px.qbe_tv.chain_enter vg' f' vids' facts' cf' sc sj edge) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.chain_enter Px.qbe_tv.chain_enter; set_option prefine.weak true in prefine
theorem _root_.Px.qbe_tv.resolve_trivial.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {b0 : Aeneas.Std.I32} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.resolve_trivial f b0) (Px.qbe_tv.resolve_trivial f' b0) (Ok .none .none H) := by
  unfold _root_.qbe_tv.resolve_trivial Px.qbe_tv.resolve_trivial; prefine
theorem _root_.Px.qbe_tv.src_join.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {b : Aeneas.Std.I32} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.src_join f b) (Px.qbe_tv.src_join f' b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.src_join Px.qbe_tv.src_join; prefine
theorem _root_.Px.qbe_tv.src_join_ok.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {sc : Aeneas.Std.I32} {F_schain : Locs} {schain : (Pion.Array Aeneas.Std.I32)} {schain' : _} (h_vg : H.rep F_vg vg vg') (h_src : H.rep F_src src src') (h_svid : H.rep F_svid svid svid') (h_schain : H.rep F_schain schain schain')  :
    Refines Γ H (_root_.qbe_tv.src_join_ok vg src svid sc schain) (Px.qbe_tv.src_join_ok vg' src' svid' sc schain') (Ok .none .none H) := by
  unfold _root_.qbe_tv.src_join_ok Px.qbe_tv.src_join_ok; prefine
end QbeTvRef
