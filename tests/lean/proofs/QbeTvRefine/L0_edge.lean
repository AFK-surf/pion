import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0_canon
import PionProofs.QbeTvRefine.L0_canon0a
import PionProofs.QbeTvRefine.L0a
import Px.QbeTv.M2
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
theorem _root_.Px.qbe_tv.edge_facts.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {p : Aeneas.Std.I32} {s : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_vids : H.rep F_vids vids vids') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_vids) :
    Refines Γ H (_root_.qbe_tv.edge_facts vg f vids p s) (Px.qbe_tv.edge_facts vg' f' vids' p s) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.edge_facts Px.qbe_tv.edge_facts; prefine
theorem _root_.Px.qbe_tv.edge_cf_set.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {F_cf : Locs} {cf : (Pion.Array _root_.qbe_tv.Fact)} {cf' : _} {sp : Aeneas.Std.I32} {sh : Aeneas.Std.I32} {tcv : Aeneas.Std.I32} {tz : Bool} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_vids : H.rep F_vids vids vids') (h_cf : H.rep F_cf cf cf') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_vids) (d2 : F_vg.Disj F_cf) :
    Refines Γ H (_root_.qbe_tv.edge_cf_set vg f vids cf sp sh tcv tz) (Px.qbe_tv.edge_cf_set vg' f' vids' cf' sp sh tcv tz) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.edge_cf_set Px.qbe_tv.edge_cf_set; prefine
end QbeTvRef
