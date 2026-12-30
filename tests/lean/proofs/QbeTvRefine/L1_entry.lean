import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0_canon
import PionProofs.QbeTvRefine.L0a
import PionProofs.QbeTvRefine.apply_facts
import Px.QbeTv.M2
import Px.QbeTv.M3
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
theorem _root_.Px.qbe_tv.phi_entry_fact.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {F_es : Locs} {es : (Pion.Array _root_.qbe_tv.Fact)} {es' : _} {sp : Aeneas.Std.I32} {sh : Aeneas.Std.I32} {v : Aeneas.Std.I32} {zero : Bool} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_vids : H.rep F_vids vids vids') (h_es : H.rep F_es es es') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_vids) (d2 : F_vg.Disj F_es) :
    Refines Γ H (_root_.qbe_tv.phi_entry_fact vg f vids es sp sh v zero) (Px.qbe_tv.phi_entry_fact vg' f' vids' es' sp sh v zero) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.phi_entry_fact Px.qbe_tv.phi_entry_fact; prefine
theorem _root_.Px.qbe_tv.add_phi_fact.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_cand : Locs} {cand : (Pion.Array _root_.qbe_tv.Fact)} {cand' : _} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {F_es : Locs} {es : (Pion.Array _root_.qbe_tv.Fact)} {es' : _} {sp : Aeneas.Std.I32} {sh : Aeneas.Std.I32} {v : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_cand : H.rep F_cand cand cand') (h_src : H.rep F_src src src') (h_svid : H.rep F_svid svid svid') (h_es : H.rep F_es es es') (d0 : F_vg.Disj F_cand) (d1 : F_vg.Disj F_src) (d2 : F_vg.Disj F_svid) (d3 : F_vg.Disj F_es) (d4 : F_cand.Disj F_src) (d5 : F_cand.Disj F_svid) (d6 : F_cand.Disj F_es) :
    Refines Γ H (_root_.qbe_tv.add_phi_fact vg cand src svid es sp sh v) (Px.qbe_tv.add_phi_fact vg' cand' src' svid' es' sp sh v) (Ok (F_vg.or F_cand) (F_vg.or F_cand) H) := by
  unfold _root_.qbe_tv.add_phi_fact Px.qbe_tv.add_phi_fact; prefine
end QbeTvRef
