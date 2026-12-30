import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0_canon
import PionProofs.QbeTvRefine.L0_canon0a
import PionProofs.QbeTvRefine.L0_canon0b
import PionProofs.QbeTvRefine.L0_edge
import PionProofs.QbeTvRefine.L0_eval
import PionProofs.QbeTvRefine.L0_phi
import PionProofs.QbeTvRefine.L0_wf
import PionProofs.QbeTvRefine.L0a
import PionProofs.QbeTvRefine.L0b
import PionProofs.QbeTvRefine.L1_entry
import PionProofs.QbeTvRefine.L1_eval
import PionProofs.QbeTvRefine.apply_facts
import PionProofs.QbeTvRefine.phi_select
import Px.QbeTv.M2
import Px.QbeTv.M3
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
theorem _root_.Px.qbe_tv.edge_dead.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_info : Locs} {info : _root_.qbe_tv.FnInfo} {info' : _} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {F_facts : Locs} {facts : (Pion.Array _root_.qbe_tv.Fact)} {facts' : _} {p : Aeneas.Std.I32} {b : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_info : H.rep F_info info info') (h_vids : H.rep F_vids vids vids') (h_facts : H.rep F_facts facts facts') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_info) (d2 : F_vg.Disj F_vids) (d3 : F_vg.Disj F_facts) :
    Refines Γ H (_root_.qbe_tv.edge_dead vg f info vids facts p b) (Px.qbe_tv.edge_dead vg' f' info' vids' facts' p b) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.edge_dead Px.qbe_tv.edge_dead; prefine
theorem _root_.Px.qbe_tv.phi_fold.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_info : Locs} {info : _root_.qbe_tv.FnInfo} {info' : _} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {F_facts : Locs} {facts : (Pion.Array _root_.qbe_tv.Fact)} {facts' : _} {b : Aeneas.Std.I32} {k : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_info : H.rep F_info info info') (h_vids : H.rep F_vids vids vids') (h_facts : H.rep F_facts facts facts') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_info) (d2 : F_vg.Disj F_vids) (d3 : F_vg.Disj F_facts) :
    Refines Γ H (_root_.qbe_tv.phi_fold vg f info vids facts b k) (Px.qbe_tv.phi_fold vg' f' info' vids' facts' b k) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.phi_fold Px.qbe_tv.phi_fold; prefine
theorem _root_.Px.qbe_tv.phi_try.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_info : Locs} {info : _root_.qbe_tv.FnInfo} {info' : _} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {F_facts : Locs} {facts : (Pion.Array _root_.qbe_tv.Fact)} {facts' : _} {F_gen : Locs} {gen : (Pion.Array Bool)} {gen' : _} {b : Aeneas.Std.I32} {k : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_info : H.rep F_info info info') (h_vids : H.rep F_vids vids vids') (h_facts : H.rep F_facts facts facts') (h_gen : H.rep F_gen gen gen') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_info) (d2 : F_vg.Disj F_vids) (d3 : F_vg.Disj F_facts) (d4 : F_vg.Disj F_gen) :
    Refines Γ H (_root_.qbe_tv.phi_try vg f info vids facts gen b k) (Px.qbe_tv.phi_try vg' f' info' vids' facts' gen' b k) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.phi_try Px.qbe_tv.phi_try; prefine
theorem _root_.Px.qbe_tv.entry_ok.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {F_es : Locs} {es : (Pion.Array _root_.qbe_tv.Fact)} {es' : _} {F_entry : Locs} {entry : (Pion.Array _root_.qbe_tv.Fact)} {entry' : _} {sp : Aeneas.Std.I32} {sh : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_vids : H.rep F_vids vids vids') (h_es : H.rep F_es es es') (h_entry : H.rep F_entry entry entry') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_vids) (d2 : F_vg.Disj F_es) (d3 : F_vg.Disj F_entry) :
    Refines Γ H (_root_.qbe_tv.entry_ok vg f vids es entry sp sh) (Px.qbe_tv.entry_ok vg' f' vids' es' entry' sp sh) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.entry_ok Px.qbe_tv.entry_ok; prefine
theorem _root_.Px.qbe_tv.src_phi_def_ok.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_info : Locs} {info : _root_.qbe_tv.FnInfo} {info' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {F_facts : Locs} {facts : (Pion.Array _root_.qbe_tv.Fact)} {facts' : _} {b : Aeneas.Std.I32} {k : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_info : H.rep F_info info info') (h_svid : H.rep F_svid svid svid') (h_facts : H.rep F_facts facts facts') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_info) (d2 : F_vg.Disj F_svid) (d3 : F_vg.Disj F_facts) :
    Refines Γ H (_root_.qbe_tv.src_phi_def_ok vg f info svid facts b k) (Px.qbe_tv.src_phi_def_ok vg' f' info' svid' facts' b k) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.src_phi_def_ok Px.qbe_tv.src_phi_def_ok; prefine
theorem _root_.Px.qbe_tv.check_src_defs.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_info : Locs} {info : _root_.qbe_tv.FnInfo} {info' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {F_facts : Locs} {facts : (Pion.Array _root_.qbe_tv.Fact)} {facts' : _} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_info : H.rep F_info info info') (h_svid : H.rep F_svid svid svid') (h_facts : H.rep F_facts facts facts') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_info) (d2 : F_vg.Disj F_svid) (d3 : F_vg.Disj F_facts) :
    Refines Γ H (_root_.qbe_tv.check_src_defs vg f info svid facts) (Px.qbe_tv.check_src_defs vg' f' info' svid' facts') (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.check_src_defs Px.qbe_tv.check_src_defs; prefine
theorem _root_.Px.qbe_tv.tgt_view_c.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_tvid : Locs} {tvid : (Pion.Array Aeneas.Std.I32)} {tvid' : _} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.Fact)} {fs' : _} {b : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_tvid : H.rep F_tvid tvid tvid') (h_fs : H.rep F_fs fs fs') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_tvid) (d2 : F_vg.Disj F_fs) :
    Refines Γ H (_root_.qbe_tv.tgt_view_c vg f tvid fs b) (Px.qbe_tv.tgt_view_c vg' f' tvid' fs' b) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.tgt_view_c Px.qbe_tv.tgt_view_c; prefine
theorem _root_.Px.qbe_tv.obs_eq_c.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {F_tvid : Locs} {tvid : (Pion.Array Aeneas.Std.I32)} {tvid' : _} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.Fact)} {fs' : _} {cls : _root_.qbe_tv.Cls} {sa : _root_.qbe_tv.Atom} {ta : _root_.qbe_tv.Atom} (h_vg : H.rep F_vg vg vg') (h_svid : H.rep F_svid svid svid') (h_tvid : H.rep F_tvid tvid tvid') (h_fs : H.rep F_fs fs fs') (d0 : F_vg.Disj F_svid) (d1 : F_vg.Disj F_tvid) (d2 : F_vg.Disj F_fs) :
    Refines Γ H (_root_.qbe_tv.obs_eq_c vg svid tvid fs cls sa ta) (Px.qbe_tv.obs_eq_c vg' svid' tvid' fs' cls sa ta) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.obs_eq_c Px.qbe_tv.obs_eq_c; prefine
theorem _root_.Px.qbe_tv.match_effect_c.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {F_tvid : Locs} {tvid : (Pion.Array Aeneas.Std.I32)} {tvid' : _} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.Fact)} {fs' : _} {F_sinst : Locs} {sinst : _root_.qbe_tv.Inst} {sinst' : _} {F_tinst : Locs} {tinst : _root_.qbe_tv.Inst} {tinst' : _} (h_vg : H.rep F_vg vg vg') (h_svid : H.rep F_svid svid svid') (h_tvid : H.rep F_tvid tvid tvid') (h_fs : H.rep F_fs fs fs') (h_sinst : H.rep F_sinst sinst sinst') (h_tinst : H.rep F_tinst tinst tinst') (d0 : F_vg.Disj F_svid) (d1 : F_vg.Disj F_tvid) (d2 : F_vg.Disj F_fs) (d3 : F_vg.Disj F_sinst) (d4 : F_vg.Disj F_tinst) :
    Refines Γ H (_root_.qbe_tv.match_effect_c vg svid tvid fs sinst tinst) (Px.qbe_tv.match_effect_c vg' svid' tvid' fs' sinst' tinst') (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.match_effect_c Px.qbe_tv.match_effect_c; prefine
theorem _root_.Px.qbe_tv.edge_ok.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.Fact)} {fs' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} {F_tvid : Locs} {tvid : (Pion.Array Aeneas.Std.I32)} {tvid' : _} {sp : Aeneas.Std.I32} {tp : Aeneas.Std.I32} {sh : Aeneas.Std.I32} {th : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_src : H.rep F_src src src') (h_svid : H.rep F_svid svid svid') (h_fs : H.rep F_fs fs fs') (h_tgt : H.rep F_tgt tgt tgt') (h_tvid : H.rep F_tvid tvid tvid') (d0 : F_vg.Disj F_src) (d1 : F_vg.Disj F_svid) (d2 : F_vg.Disj F_fs) (d3 : F_vg.Disj F_tgt) (d4 : F_vg.Disj F_tvid) :
    Refines Γ H (_root_.qbe_tv.edge_ok vg src svid fs tgt tvid sp tp sh th) (Px.qbe_tv.edge_ok vg' src' svid' fs' tgt' tvid' sp tp sh th) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.edge_ok Px.qbe_tv.edge_ok; prefine
theorem _root_.Px.qbe_tv.next_ok.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} {F_cert : Locs} {cert : _root_.qbe_tv.Cert} {cert' : _} {F_cf : Locs} {cf : (Pion.Array _root_.qbe_tv.Fact)} {cf' : _} {tcv : Aeneas.Std.I32} {tz : Bool} {i : Aeneas.Std.I32} {sp : Aeneas.Std.I32} {tp : Aeneas.Std.I32} {sh : Aeneas.Std.I32} {th : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_src : H.rep F_src src src') (h_svid : H.rep F_svid svid svid') (h_tgt : H.rep F_tgt tgt tgt') (h_cert : H.rep F_cert cert cert') (h_cf : H.rep F_cf cf cf') (d0 : F_vg.Disj F_src) (d1 : F_vg.Disj F_svid) (d2 : F_vg.Disj F_tgt) (d3 : F_vg.Disj F_cert) (d4 : F_vg.Disj F_cf) :
    Refines Γ H (_root_.qbe_tv.next_ok vg src svid tgt cert cf tcv tz i sp tp sh th) (Px.qbe_tv.next_ok vg' src' svid' tgt' cert' cf' tcv tz i sp tp sh th) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.next_ok Px.qbe_tv.next_ok; prefine
end QbeTvRef
