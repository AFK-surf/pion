import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0
import PionProofs.QbeTvRefine.L0_chain
import PionProofs.QbeTvRefine.L0_helpers
import PionProofs.QbeTvRefine.L0a
import PionProofs.QbeTvRefine.L0b
import PionProofs.QbeTvRefine.L1
import PionProofs.QbeTvRefine.L1_eval
import PionProofs.QbeTvRefine.check_end
import Px.QbeTv.M3
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
theorem _root_.Px.qbe_tv.skip_tgt_pure.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_tvid : Locs} {tvid : (Pion.Array Aeneas.Std.I32)} {tvid' : _} {b : Aeneas.Std.I32} {x0 : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_tvid : H.rep F_tvid tvid tvid') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_tvid) :
    Refines Γ H (_root_.qbe_tv.skip_tgt_pure vg f tvid b x0) (Px.qbe_tv.skip_tgt_pure vg' f' tvid' b x0) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.skip_tgt_pure Px.qbe_tv.skip_tgt_pure; prefine
private theorem replay_pair_loop0_eq {n : Aeneas.Std.I32} {entry cf : Pion.Array _root_.qbe_tv.Fact}
    (hn : Pion.Array.length entry = Aeneas.Std.Result.ok n) :
    _root_.qbe_tv.replay_pair_loop0 n entry 0#i32 cf = Aeneas.Std.Result.ok (n, Pion.Array.extend cf entry) := by
  unfold _root_.qbe_tv.replay_pair_loop0 _root_.qbe_tv.replay_pair_loop0.body
  exact push_loop_eq_extend hn
private theorem replay_pair_ext_eq {vg : _root_.qbe_tv.ValGraph} {src : _root_.qbe_tv.Func} {si : _root_.qbe_tv.FnInfo}
    {tgt : _root_.qbe_tv.Func} {ti : _root_.qbe_tv.FnInfo} {cert : _root_.qbe_tv.Cert} {p : _root_.qbe_tv.PairCert}
    {n6 : Aeneas.Std.I32} (hn6 : Pion.Array.length p.entry = Aeneas.Std.Result.ok n6) :
    _root_.qbe_tv.replay_pair vg src si tgt ti cert p = (do
      let sb := p.sb
      let tb := p.tb
      if ((((Decidable.decide (sb < 0#i32)) || (Decidable.decide (sb >= si.nb))) || (Decidable.decide (tb < 0#i32))) || (Decidable.decide (tb >= ti.nb))) then
        Aeneas.Std.Result.ok (1#i32, vg)
      else
        let (__t_1, vg1) ← _root_.qbe_tv.head_ok vg src cert.svid tgt cert.tvid sb tb
        let __t_3 ← do
          if (!__t_1) then
            Aeneas.Std.Result.ok Bool.true
          else
            let __t_2 ← _root_.qbe_tv.bm_has cert tb sb
            Aeneas.Std.Result.ok (!__t_2)
        if __t_3 then
          Aeneas.Std.Result.ok (2#i32, vg1)
        else
          let sc := sb
          let sx := 0#i32
          let tc := tb
          let tx := 0#i32
          let schain := (Pion.Array.ofList [sb] : (Pion.Array Aeneas.Std.I32))
          let tchain := (Pion.Array.ofList [tb] : (Pion.Array Aeneas.Std.I32))
          let cf ← _root_.qbe_tv.facts_of cert.facts sb
          let cf1 := Pion.Array.extend cf p.entry
          let __t_7 := p.steps
          let __i_1 := 0#i32
          let __t_8 ← Pion.Array.length __t_7
          let __s ← _root_.qbe_tv.replay_pair_loop1 __t_8 __t_7 src cert tgt ti si __i_1 vg1 sc sx tc tx cf1 tchain schain
          match __s with
          | .inl __r => Aeneas.Std.Result.ok __r
          | .inr (__i_11, vg2, sc1, sx1, tc1, tx1, cf2, tchain1, schain1) =>
            let sx2 ← _root_.qbe_tv.skip_src_pure vg2 src cert.svid sc1 sx1
            let (tx2, vg3) ← _root_.qbe_tv.skip_tgt_pure vg2 tgt cert.tvid tc1 tx1
            let __t_59 ← Pion.Array.get src.blocks sc1
            let __t_60 ← Pion.Array.length __t_59.insts
            let __t_63 ← do
              if sx2 < __t_60 then
                Aeneas.Std.Result.ok Bool.true
              else
                let __t_61 ← Pion.Array.get tgt.blocks tc1
                let __t_62 ← Pion.Array.length __t_61.insts
                Aeneas.Std.Result.ok (Decidable.decide (tx2 < __t_62))
            if __t_63 then
              Aeneas.Std.Result.ok (15#i32, vg3)
            else
              let (__t_65, vg4) ← _root_.qbe_tv.check_end vg3 src tgt cert cf2 sc1 tc1 p.fin
              Aeneas.Std.Result.ok ((if __t_65 then 0#i32 else 16#i32), vg4)) := by
  unfold _root_.qbe_tv.replay_pair
  simp only [hn6, Aeneas.Std.bind_ok, replay_pair_loop0_eq hn6]
  rfl
theorem _root_.Px.qbe_tv.replay_pair.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_si : Locs} {si : _root_.qbe_tv.FnInfo} {si' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} {F_ti : Locs} {ti : _root_.qbe_tv.FnInfo} {ti' : _} {F_cert : Locs} {cert : _root_.qbe_tv.Cert} {cert' : _} {F_p : Locs} {p : _root_.qbe_tv.PairCert} {p' : _} (h_vg : H.rep F_vg vg vg') (h_src : H.rep F_src src src') (h_si : H.rep F_si si si') (h_tgt : H.rep F_tgt tgt tgt') (h_ti : H.rep F_ti ti ti') (h_cert : H.rep F_cert cert cert') (h_p : H.rep F_p p p') (d0 : F_vg.Disj F_src) (d1 : F_vg.Disj F_si) (d2 : F_vg.Disj F_tgt) (d3 : F_vg.Disj F_ti) (d4 : F_vg.Disj F_cert) (d5 : F_vg.Disj F_p) :
    Refines Γ H (_root_.qbe_tv.replay_pair vg src si tgt ti cert p) (Px.qbe_tv.replay_pair vg' src' si' tgt' ti' cert' p') (Ok F_vg F_vg H) := by
  obtain ⟨n6, hn6⟩ := len_ok_of_rep (Pt.qbe_tv.PairCert.entry.rep h_p)
  rw [replay_pair_ext_eq hn6]
  clear n6 hn6
  unfold Px.qbe_tv.replay_pair
  prefine
end QbeTvRef
