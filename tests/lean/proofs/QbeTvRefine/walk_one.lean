import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0_chain
import PionProofs.QbeTvRefine.L0_helpers
import PionProofs.QbeTvRefine.L0_walk
import PionProofs.QbeTvRefine.L0a
import PionProofs.QbeTvRefine.L0b
import PionProofs.QbeTvRefine.L1_eval
import PionProofs.QbeTvRefine.L3
import PionProofs.QbeTvRefine.absorb_tgt_phis
import Px.QbeTv.M3
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
private theorem walk_one_loop0_eq {n : Aeneas.Std.I32} {entry : Pion.Array _root_.qbe_tv.Fact} {ts : _root_.qbe_tv.TgtState}
    (hn : Pion.Array.length entry = Aeneas.Std.Result.ok n) :
    _root_.qbe_tv.walk_one_loop0 n entry 0#i32 ts =
      Aeneas.Std.Result.ok (n, { ts with cur_cf := Pion.Array.extend ts.cur_cf entry }) := by
  unfold _root_.qbe_tv.walk_one_loop0 _root_.qbe_tv.walk_one_loop0.body
  exact push_loop_state_eq_extend (σ := _root_.qbe_tv.TgtState) (fun s => s.cur_cf) (fun s a => { s with cur_cf := a })
    (fun _ _ => rfl) (fun _ _ _ => rfl) (fun s => by cases s; rfl) hn
private theorem walk_one_ext_eq {vg : _root_.qbe_tv.ValGraph} {ts : _root_.qbe_tv.TgtState} {src : _root_.qbe_tv.Func}
    {si : _root_.qbe_tv.FnInfo} {svid : Pion.Array Aeneas.Std.I32} {slive : Pion.Array Bool}
    {facts : Pion.Array _root_.qbe_tv.Fact} {tgt : _root_.qbe_tv.Func} {ti : _root_.qbe_tv.FnInfo}
    {sb tb : Aeneas.Std.I32} {entry : Pion.Array _root_.qbe_tv.Fact}
    {n5 : Aeneas.Std.I32} (hn5 : Pion.Array.length entry = Aeneas.Std.Result.ok n5) :
    _root_.qbe_tv.walk_one vg ts src si svid slive facts tgt ti sb tb entry = (do
      let ts1 := { ts with trace := (Pion.Array.push ts.trace (Pion.I32.add (Pion.I32.add 9000000#i32 (Pion.I32.mul sb 1000#i32)) tb)) }
      let (__t_2, vg1, ts2) ← _root_.qbe_tv.map_head_phis vg ts1 src si svid tgt sb tb
      match __t_2 with
      | .some e =>
        Aeneas.Std.Result.ok ((Option.some e : (Option _root_.qbe_tv.TvFail)), vg1, ts2)
      | .none =>
        let ts3 ← _root_.qbe_tv.bm_add ts2 tb sb
        let ts4 := { ts3 with cur_steps := (Pion.Array.ofList [] : (Pion.Array _root_.qbe_tv.Step)) }
        let __t_4 ← _root_.qbe_tv.facts_of facts sb
        let ts5 := { ts4 with cur_cf := __t_4 }
        let ts6 := { ts5 with cur_cf := Pion.Array.extend ts5.cur_cf entry }
        let sc := sb
        let sx := 0#i32
        let tc := tb
        let tx := 0#i32
        let schain := (Pion.Array.ofList [sb] : (Pion.Array Aeneas.Std.I32))
        let tchain := (Pion.Array.ofList [tb] : (Pion.Array Aeneas.Std.I32))
        let fuel := (Pion.I32.add (Pion.I32.mul 2#i32 (Pion.I32.add (Pion.I32.add (Pion.I32.add si.ninst ti.ninst) si.nb) ti.nb)) 16#i32)
        let __s ← _root_.qbe_tv.walk_one_loop1 src svid tgt ti si slive facts sb tb entry fuel sc sx vg1 tc tx ts6 schain tchain
        match __s with
        | .inl __r => Aeneas.Std.Result.ok __r
        | .inr (fuel1, sc1, sx1, vg2, tc1, tx1, ts7, schain1, tchain1) =>
          Aeneas.Std.Result.ok ((Option.some (_root_.qbe_tv.TvFail.WorkLimit sb) : (Option _root_.qbe_tv.TvFail)), vg2, ts7)) := by
  unfold _root_.qbe_tv.walk_one
  simp only [hn5, Aeneas.Std.bind_ok, walk_one_loop0_eq hn5]
  rfl
theorem _root_.Px.qbe_tv.walk_one.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_ts : Locs} {ts : _root_.qbe_tv.TgtState} {ts' : _} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_si : Locs} {si : _root_.qbe_tv.FnInfo} {si' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {F_slive : Locs} {slive : (Pion.Array Bool)} {slive' : _} {F_facts : Locs} {facts : (Pion.Array _root_.qbe_tv.Fact)} {facts' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} {F_ti : Locs} {ti : _root_.qbe_tv.FnInfo} {ti' : _} {sb : Aeneas.Std.I32} {tb : Aeneas.Std.I32} {F_entry : Locs} {entry : (Pion.Array _root_.qbe_tv.Fact)} {entry' : _} (h_vg : H.rep F_vg vg vg') (h_ts : H.rep F_ts ts ts') (h_src : H.rep F_src src src') (h_si : H.rep F_si si si') (h_svid : H.rep F_svid svid svid') (h_slive : H.rep F_slive slive slive') (h_facts : H.rep F_facts facts facts') (h_tgt : H.rep F_tgt tgt tgt') (h_ti : H.rep F_ti ti ti') (h_entry : H.rep F_entry entry entry') (d0 : F_vg.Disj F_ts) (d1 : F_vg.Disj F_src) (d2 : F_vg.Disj F_si) (d3 : F_vg.Disj F_svid) (d4 : F_vg.Disj F_slive) (d5 : F_vg.Disj F_facts) (d6 : F_vg.Disj F_tgt) (d7 : F_vg.Disj F_ti) (d8 : F_vg.Disj F_entry) (d9 : F_ts.Disj F_src) (d10 : F_ts.Disj F_si) (d11 : F_ts.Disj F_svid) (d12 : F_ts.Disj F_slive) (d13 : F_ts.Disj F_facts) (d14 : F_ts.Disj F_tgt) (d15 : F_ts.Disj F_ti) (d16 : F_ts.Disj F_entry) :
    Refines Γ H (_root_.qbe_tv.walk_one vg ts src si svid slive facts tgt ti sb tb entry) (Px.qbe_tv.walk_one vg' ts' src' si' svid' slive' facts' tgt' ti' sb tb entry') (Ok (F_vg.or F_ts) (F_vg.or F_ts) H) := by
  obtain ⟨n5, hn5⟩ := len_ok_of_rep h_entry
  rw [walk_one_ext_eq hn5]
  clear n5 hn5
  unfold Px.qbe_tv.walk_one
  prefine
end QbeTvRef
