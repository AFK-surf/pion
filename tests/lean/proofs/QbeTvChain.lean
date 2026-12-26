/-
Facts carried along a replayed pair (`tools/qbe_tv/src/validate.pion`): `chain_enter` (the
facts known after the source enters its next block), `edge_cf_set` (the facts known on an edge
leaving a pair), and `entry_ok` (the facts a pair claims at its entry: carried facts that do not
depend on its head, or facts about a phi of its head whose argument on the edge is a constant,
`phi_entry_fact`).
-/
import PionProofs.QbeTvReplay
open Aeneas Aeneas.Std Result Pion

set_option maxRecDepth 100000
set_option maxHeartbeats 4000000

namespace PionProofs.QbeTvP

open qbe_tv

theorem push_val' {α : Type} (a : Pion.Array α) (x : α) : (Pion.Array.push a x).val = a.val ++ [x] := rfl

/-- `push_all src out`: the facts of `out`, then those of `src`. -/
theorem push_all_spec {src out r : Pion.Array Fact} (h : push_all src out = ok r) :
    ∀ fa ∈ r.val, fa ∈ out.val ∨ fa ∈ src.val := by
  unfold push_all at h
  obtain ⟨n, hn, h⟩ := bind_eq_ok h
  obtain ⟨hn1, hn2⟩ := arr_length_ok hn
  obtain ⟨y, hy, h⟩ := bind_eq_ok h
  obtain ⟨i1, o1⟩ := y
  cases ok_inj' h
  unfold push_all_loop0 at hy
  refine loop_ok_inv (fun (p : Std.I32 × Pion.Array Fact) => push_all_loop0.body n src p.1 p.2)
    (fun p => ∀ fa ∈ p.2.val, fa ∈ out.val ∨ fa ∈ src.val)
    (fun p => ∀ fa ∈ p.2.val, fa ∈ out.val ∨ fa ∈ src.val)
    ?_ _ _ hy (fun fa hfa => Or.inl (by simpa using hfa))
  rintro ⟨i, o⟩ c hio hc
  simp only at hio hc
  unfold push_all_loop0.body at hc
  split at hc
  · obtain ⟨fa, hfa, hc⟩ := bind_eq_ok hc
    obtain ⟨_, hfl, hfv⟩ := arr_get_ok hfa
    rw [← ok_inj' hc]
    intro fb hfb
    simp only [push_val', List.mem_append, List.mem_singleton] at hfb
    rcases hfb with hfb | rfl
    · exact hio fb hfb
    · right; rw [← hfv]; exact List.getElem_mem _
  · rw [← ok_inj' hc]; exact hio

/-- `push_indep m src out`: the facts of `out`, then those of `src` that `m` marks `false`. -/
theorem push_indep_spec {m : Pion.Array Bool} {src out r : Pion.Array Fact} (h : push_indep m src out = ok r) :
    ∀ fa ∈ r.val, fa ∈ out.val ∨ (fa ∈ src.val ∧ 0 ≤ fa.vid.val ∧ fa.vid.val.toNat < m.val.length ∧
      m.val[fa.vid.val.toNat]? = some false) := by
  unfold push_indep at h
  obtain ⟨n, hn, h⟩ := bind_eq_ok h
  obtain ⟨y, hy, h⟩ := bind_eq_ok h
  obtain ⟨i1, o1⟩ := y
  cases ok_inj' h
  unfold push_indep_loop0 at hy
  refine loop_ok_inv (fun (p : Std.I32 × Pion.Array Fact) => push_indep_loop0.body n src m p.1 p.2)
    (fun p => ∀ fa ∈ p.2.val, fa ∈ out.val ∨ (fa ∈ src.val ∧ 0 ≤ fa.vid.val ∧
      fa.vid.val.toNat < m.val.length ∧ m.val[fa.vid.val.toNat]? = some false))
    (fun p => ∀ fa ∈ p.2.val, fa ∈ out.val ∨ (fa ∈ src.val ∧ 0 ≤ fa.vid.val ∧
      fa.vid.val.toNat < m.val.length ∧ m.val[fa.vid.val.toNat]? = some false))
    ?_ _ _ hy (fun fa hfa => Or.inl (by simpa using hfa))
  rintro ⟨i, o⟩ c hio hc
  simp only at hio hc
  unfold push_indep_loop0.body at hc
  split at hc
  · obtain ⟨fa, hfa, hc⟩ := bind_eq_ok hc
    obtain ⟨_, hfl, hfv⟩ := arr_get_ok hfa
    have hfm : fa ∈ src.val := by rw [← hfv]; exact List.getElem_mem _
    obtain ⟨t4, ht4, hc⟩ := bind_eq_ok hc
    obtain ⟨t6, ht6, hc⟩ := bind_eq_ok hc
    obtain ⟨o2, ho2, hc⟩ := bind_eq_ok hc
    rw [← ok_inj' hc]
    split at ho2
    · rename_i h6
      cases ok_inj' ho2
      -- the fact passed the test
      have hok : 0 ≤ fa.vid.val ∧ fa.vid.val.toNat < m.val.length ∧ m.val[fa.vid.val.toNat]? = some false := by
        split at ht6
        · rename_i h4
          obtain ⟨t5, ht5, ht6⟩ := bind_eq_ok ht6
          cases ok_inj' ht6
          obtain ⟨h0, hml, hmv⟩ := arr_get_ok ht5
          split at ht4
          · rename_i hge
            obtain ⟨nm, hnm, ht4⟩ := bind_eq_ok ht4
            obtain ⟨hnm1, -⟩ := arr_length_ok hnm
            cases ok_inj' ht4
            refine ⟨h0, hml, ?_⟩
            rw [List.getElem?_eq_getElem hml, hmv]
            simpa using h6
          · cases ok_inj' ht4; exact absurd h4 (by simp)
        · cases ok_inj' ht6; exact absurd h6 (by simp)
      intro fb hfb
      simp only [push_val', List.mem_append, List.mem_singleton] at hfb
      rcases hfb with hfb | rfl
      · exact hio fb hfb
      · exact Or.inr ⟨hfm, hok⟩
    · cases ok_inj' ho2; exact hio
  · rw [← ok_inj' hc]; exact hio

/-- A fact that holds and whose node does not depend on `sj` still holds after `sj` is entered. -/
theorem factOK_indep {g G : ValGraph} (hp : vg_extends g G) {sj : Std.I32} {env env' : SymEnv}
    {fa : Fact} (hv : Valid g fa.vid) (hi : Indep g sj fa.vid.val.toNat) (he : AgreeExcept sj env env')
    (h : FactOK G env fa) : FactOK G env' fa := by
  obtain ⟨hvG, h1, h2⟩ := h
  have e : evI G env' fa.vid = evI G env fa.vid := by
    rw [extends_evI hp env' hv, extends_evI hp env hv]; exact hi env env' he
  exact ⟨hvG, fun hz => by rw [e]; exact h1 hz, fun hz => by rw [e]; exact h2 hz⟩

/-- `chain_enter`: the facts known after the source, with the facts `cf` holding, leaves `sc`
for `sj` (by an edge when `edge`) and enters `sj`. -/
theorem chain_enter_sound {vg : ValGraph} {f : Func} {vids : Pion.Array Std.I32}
    {facts cf : Pion.Array Fact} {sc sj : Std.I32} {edge : Bool} {q : Pion.Array Fact × ValGraph}
    (h : chain_enter vg f vids facts cf sc sj edge = ok q) (hd : ValGraphDAG vg) (hv : VidsOK vg vids.val) :
    vg_extends vg q.2 ∧ ValGraphDAG q.2 ∧
      ∀ G, vg_extends q.2 G → ∀ {W : Type} (o : WorldOracle W) (regs : Nat → BitVec 64) (env env' : SymEnv),
        FactsHold G env cf.val →
        (edge = true → ∃ B, 0 ≤ sc.val ∧ f.blocks.val[sc.val.toNat]? = some B ∧
          CondAgree vg env vids.val o regs B.term ∧ EdgeTaken o regs B.term sj) →
        AgreeExcept sj env env' →
        (∀ fb ∈ facts.val, fb.blk = sj → FactOK G env' fb) →
        FactsHold G env' q.1.val := by
  unfold chain_enter at h
  obtain ⟨q1, hq1, h⟩ := bind_eq_ok h
  obtain ⟨ef, vg1⟩ := q1
  try simp only [uncurry_apply_pair] at h
  have hE : vg_extends vg vg1 ∧ ValGraphDAG vg1 ∧
      ∀ {W : Type} (o : WorldOracle W) (regs : Nat → BitVec 64) (env : SymEnv),
        (edge = true → ∃ B, 0 ≤ sc.val ∧ f.blocks.val[sc.val.toNat]? = some B ∧
          CondAgree vg env vids.val o regs B.term ∧ EdgeTaken o regs B.term sj) →
        FactsHold vg1 env ef.val := by
    split at hq1
    · rename_i he
      obtain ⟨q2, hq2, hq1⟩ := bind_eq_ok hq1
      obtain ⟨ef2, vg2⟩ := q2
      try simp only [uncurry_apply_pair] at hq1
      have := ok_inj' hq1
      simp only [Prod.mk.injEq] at this
      obtain ⟨rfl, rfl⟩ := this
      obtain ⟨e2, d2, -, hef⟩ := edge_facts_sound hq2 hd hv
      refine ⟨e2, d2, fun o regs env hed => ?_⟩
      obtain ⟨B, hb0, hB, hca, het⟩ := hed he
      exact hef B hb0 hB o regs env hca het
    · have := ok_inj' hq1
      simp only [Prod.mk.injEq] at this
      obtain ⟨rfl, rfl⟩ := this
      exact ⟨vg_extends_refl _, hd, fun _ _ _ _ fa hfa => by simp [Pion.Array.ofList] at hfa⟩
  obtain ⟨e1, d1, hef⟩ := hE
  obtain ⟨m, hm, h⟩ := bind_eq_ok h
  obtain ⟨hml, hmi⟩ := blk_mentions_table_sound hm
  obtain ⟨o1, ho1, h⟩ := bind_eq_ok h
  obtain ⟨o2, ho2, h⟩ := bind_eq_ok h
  obtain ⟨fsj, hfsj, h⟩ := bind_eq_ok h
  obtain ⟨o3, ho3, h⟩ := bind_eq_ok h
  have e := ok_inj' h
  subst e
  have h1 := push_indep_spec ho1
  have h2 := push_indep_spec ho2
  have h3 := push_all_spec ho3
  refine ⟨e1, d1, fun G hG W o regs env env' hcf hed he hfs fa hfa => ?_⟩
  have hind : ∀ fb : Fact, 0 ≤ fb.vid.val → fb.vid.val.toNat < m.val.length →
      m.val[fb.vid.val.toNat]? = some false → Valid vg1 fb.vid ∧ Indep vg1 sj fb.vid.val.toNat :=
    fun fb h0 hl hf => ⟨⟨h0, by omega⟩, hmi _ hf⟩
  rcases h3 fa hfa with hfa | hfa
  · rcases h2 fa hfa with hfa | ⟨hfa, h0, hl, hf⟩
    · rcases h1 fa hfa with hfa | ⟨hfa, h0, hl, hf⟩
      · simp [Pion.Array.ofList] at hfa
      · obtain ⟨hv1, hi⟩ := hind fa h0 hl hf
        exact factOK_indep hG hv1 hi he (hcf fa hfa)
    · obtain ⟨hv1, hi⟩ := hind fa h0 hl hf
      exact factOK_indep hG hv1 hi he (factOK_extends hG (hef o regs env hed fa hfa))
  · obtain ⟨hm1, hm2⟩ := mem_facts_of hfsj hfa
    exact hfs fa hm1 hm2

/-- `edge_cf_set`: the facts holding on the edge `sp -> sh` left with the facts `cf`, the edge's
own facts, and the fact the target's branch gives (`tcv`, when valid). -/
theorem edge_cf_set_sound {vg : ValGraph} {f : Func} {vids : Pion.Array Std.I32} {cf : Pion.Array Fact}
    {sp sh tcv : Std.I32} {tz : Bool} {q : Pion.Array Fact × ValGraph}
    (h : edge_cf_set vg f vids cf sp sh tcv tz = ok q) (hd : ValGraphDAG vg) (hv : VidsOK vg vids.val) :
    vg_extends vg q.2 ∧ ValGraphDAG q.2 ∧
      ∀ G, vg_extends q.2 G → ∀ {W : Type} (o : WorldOracle W) (regs : Nat → BitVec 64) (env : SymEnv)
        (B : Block), 0 ≤ sp.val → f.blocks.val[sp.val.toNat]? = some B →
        CondAgree vg env vids.val o regs B.term → EdgeTaken o regs B.term sh →
        FactsHold G env cf.val →
        (Valid q.2 tcv → FactOK G env ⟨sh, tcv, tz⟩) →
        FactsHold G env q.1.val := by
  unfold edge_cf_set at h
  obtain ⟨q1, hq1, h⟩ := bind_eq_ok h
  obtain ⟨ef, vg1⟩ := q1
  try simp only [uncurry_apply_pair] at h
  obtain ⟨e1, d1, -, hef⟩ := edge_facts_sound hq1 hd hv
  dsimp only at e1 d1 hef
  obtain ⟨o1, ho1, h⟩ := bind_eq_ok h
  have h1 := push_all_spec ho1
  obtain ⟨t, ht, h⟩ := bind_eq_ok h
  obtain ⟨ht1, -⟩ := vg_valid_ok ht
  split at h
  · rename_i htt
    cases ok_inj' h
    refine ⟨e1, d1, fun G hG W o regs env B hsp hB hca het hcf htf fa hfa => ?_⟩
    simp only [push_val', List.mem_append, List.mem_singleton] at hfa
    rcases hfa with hfa | rfl
    · rcases h1 fa hfa with hfa | hfa
      · exact hcf fa hfa
      · exact factOK_extends hG (hef B hsp hB o regs env hca het fa hfa)
    · exact htf (ht1.1 htt)
  · cases ok_inj' h
    refine ⟨e1, d1, fun G hG W o regs env B hsp hB hca het hcf htf fa hfa => ?_⟩
    rcases h1 fa hfa with hfa | hfa
    · exact hcf fa hfa
    · exact factOK_extends hG (hef B hsp hB o regs env hca het fa hfa)

theorem maskC_leaf {c pc : Cls} (h : c = pc ∨ (c = .W ∧ pc = .L)) (x : BitVec 64) :
    maskC c (maskC pc x) = maskC c x := by
  rcases h with rfl | ⟨rfl, rfl⟩
  · exact maskC_idem _ _
  · rfl

theorem atomVal_leaf {c pc : Cls} (h : c = pc ∨ (c = .W ∧ pc = .L)) {W : Type} (o : WorldOracle W)
    (regs : Nat → BitVec 64) (a : Atom) : maskC c (atomVal o regs pc a) = atomVal o regs c a :=
  maskC_leaf h _

/-- What `phi_leaf_of vg f sh v = k` (`k ≥ 0`) says: `v` reads phi `k` of `sh` at the class
`phi_leaf_cls` gives (its own class, or `w` for the low half of an `L` phi). -/
theorem phi_leaf_of_sound {vg : ValGraph} {f : Func} {sh v k : Std.I32}
    (h : phi_leaf_of vg f sh v = ok k) (hk : 0 ≤ k.val) (hd : ValGraphDAG vg) :
    ∃ Bsh P c, 0 ≤ sh.val ∧ f.blocks.val[sh.val.toNat]? = some Bsh ∧ Bsh.phis.val[k.val.toNat]? = some P ∧
      Valid vg v ∧ phi_leaf_cls vg v = ok c ∧ (c = P.cls ∨ (c = .W ∧ P.cls = .L)) ∧
      ∀ env, evI vg env v = maskC c (env.phiVal P.cls sh k) := by
  have hneg : ((-1)#i32 : Std.I32) = k → False := by intro e; rw [← e] at hk; simp at hk
  unfold phi_leaf_of at h
  obtain ⟨t0, ht0, h⟩ := bind_eq_ok h
  obtain ⟨hv1, -⟩ := vg_valid_ok ht0
  cases t0 with
  | false => simp only [Bool.not_false, ↓reduceIte] at h; exact (hneg (ok_inj' h)).elim
  | true =>
  have hv := hv1.1 rfl
  simp only [Bool.not_true, Bool.false_eq_true, ↓reduceIte] at h
  obtain ⟨nd, hnd, h⟩ := bind_eq_ok h
  have hn := nodes_get_ok hnd
  cases nd with
  | SPhi c b kk =>
    have hpc : phi_leaf_cls vg v = ok c := by
      unfold phi_leaf_cls
      simp only [ht0, bind_ok, Bool.not_true, Bool.false_eq_true, ↓reduceIte, hnd]
    obtain ⟨t5, ht5, h⟩ := bind_eq_ok h
    cases t5 with
    | false => simp only [Bool.false_eq_true, ↓reduceIte] at h; exact (hneg (ok_inj' h)).elim
    | true =>
    simp only [↓reduceIte] at h
    obtain ⟨B6, hB6, h⟩ := bind_eq_ok h
    obtain ⟨P, hP, h⟩ := bind_eq_ok h
    try simp only at h
    have e := ok_inj' h
    by_cases hcc : (P.cls == c) = true
    · rw [if_pos hcc] at e
      subst e
      have hbs : b = sh := by
        split at ht5
        · rename_i hc5
          simp only [Bool.and_eq_true, beq_iff_eq] at hc5
          exact hc5.1
        · cases ok_inj' ht5
      subst hbs
      obtain ⟨hb0, hBl, hBv⟩ := arr_get_ok hB6
      obtain ⟨-, hPl, hPv⟩ := arr_get_ok hP
      have hceq : P.cls = c := by simpa using hcc
      refine ⟨B6, P, c, hb0, by rw [List.getElem?_eq_getElem hBl, hBv],
        by rw [List.getElem?_eq_getElem hPl, hPv], hv, hpc, Or.inl hceq.symm, fun env => ?_⟩
      rw [evI_node hd env hn, hceq]
      rfl
    · rw [if_neg hcc] at e; exact (hneg e).elim
  | SUn c op p =>
    cases c <;> cases op <;> (try exact (hneg (ok_inj' h)).elim)
    have hpc : phi_leaf_cls vg v = ok .W := by
      unfold phi_leaf_cls
      simp only [ht0, bind_ok, Bool.not_true, Bool.false_eq_true, ↓reduceIte, hnd]
    obtain ⟨t9, ht9, h⟩ := bind_eq_ok h
    obtain ⟨hp1, -⟩ := vg_valid_ok ht9
    cases t9 with
    | false => simp only [Bool.false_eq_true, ↓reduceIte] at h; exact (hneg (ok_inj' h)).elim
    | true =>
    simp only [↓reduceIte] at h
    obtain ⟨nd2, hnd2, h⟩ := bind_eq_ok h
    have hn2 := nodes_get_ok hnd2
    cases nd2 with
    | SPhi c2 b1 k1 =>
      cases c2
      · exact (hneg (ok_inj' h)).elim
      obtain ⟨t14, ht14, h⟩ := bind_eq_ok h
      cases t14 with
      | false => simp only [Bool.false_eq_true, ↓reduceIte] at h; exact (hneg (ok_inj' h)).elim
      | true =>
      simp only [↓reduceIte] at h
      obtain ⟨B6, hB6, h⟩ := bind_eq_ok h
      obtain ⟨P, hP, h⟩ := bind_eq_ok h
      try simp only at h
      have e := ok_inj' h
      by_cases hcc : (P.cls == Cls.L) = true
      · rw [if_pos hcc] at e
        subst e
        have hbs : b1 = sh := by
          split at ht14
          · rename_i hc5
            simp only [Bool.and_eq_true, beq_iff_eq] at hc5
            exact hc5.1
          · cases ok_inj' ht14
        subst hbs
        obtain ⟨hb0, hBl, hBv⟩ := arr_get_ok hB6
        obtain ⟨-, hPl, hPv⟩ := arr_get_ok hP
        have hceq : P.cls = .L := by simpa using hcc
        refine ⟨B6, P, .W, hb0, by rw [List.getElem?_eq_getElem hBl, hBv],
          by rw [List.getElem?_eq_getElem hPl, hPv], hv, hpc, Or.inr ⟨rfl, hceq⟩, fun env => ?_⟩
        rw [evI_node hd env hn, hceq]
        show evalUn .W .Copy (evI vg env p) = _
        rw [evI_node hd env hn2]
        rfl
      · rw [if_neg hcc] at e; exact (hneg e).elim
    | _ => exact (hneg (ok_inj' h)).elim
  | _ => exact (hneg (ok_inj' h)).elim

/-- The phis of `sh`, entered by the edge `sp -> sh` (registers `regs` at the end of `sp`, the
environment `env` before and `env'` after): each takes its argument on the edge. -/
def PhiEntry (G : ValGraph) (f : Func) (vids : List Std.I32) {W : Type} (o : WorldOracle W)
    (regs : Nat → BitVec 64) (env env' : SymEnv) (sp sh : Std.I32) : Prop :=
  ∀ Bsh, f.blocks.val[sh.val.toNat]? = some Bsh → ∀ (k : Std.I32) P, 0 ≤ k.val →
    Bsh.phis.val[k.val.toNat]? = some P → ∃ a, phiArg P sp.val = some a ∧ AtomAgree G env vids o regs a ∧
      env'.phiVal P.cls sh k = atomVal o regs P.cls a

/-- `phi_entry_fact`: `v`, a phi leaf of `sh`, is zero (`zero`) or not right after the edge
`sp -> sh`, its argument there being a constant under the facts `es` of the edge. -/
theorem phi_entry_fact_sound {vg : ValGraph} {f : Func} {vids : Pion.Array Std.I32} {es : Pion.Array Fact}
    {sp sh v : Std.I32} {zero : Bool} {q : Bool × ValGraph}
    (h : phi_entry_fact vg f vids es sp sh v zero = ok q) (ht : q.1 = true) (hd : ValGraphDAG vg)
    (hvs : VidsOK vg vids.val) :
    vg_extends vg q.2 ∧ ValGraphDAG q.2 ∧ Valid vg v ∧
      ∀ G, vg_extends q.2 G → ∀ {W : Type} (o : WorldOracle W) (regs : Nat → BitVec 64) (env env' : SymEnv),
        FactsHold G env es.val → PhiEntry G f vids.val o regs env env' sp sh →
        (zero = true → evI vg env' v = 0) ∧ (zero = false → evI vg env' v ≠ 0) := by
  obtain ⟨qb, qg⟩ := q
  simp only at ht
  subst ht
  unfold phi_entry_fact at h
  obtain ⟨k, hk, h⟩ := bind_eq_ok h
  by_cases hk0 : k < 0#i32
  · rw [if_pos hk0] at h; cases ok_inj' h
  rw [if_neg hk0] at h
  have hk0' : 0 ≤ k.val := by simp only [i32_lt_iff, i32_zero_val, not_lt] at hk0; exact hk0
  obtain ⟨Bsh, P, c, hsh0, hBsh, hP, hvv, hpc, hcP, hev⟩ := phi_leaf_of_sound hk hk0' hd
  obtain ⟨c', hc', h⟩ := bind_eq_ok h
  rw [hpc] at hc'; cases ok_inj' hc'
  obtain ⟨ai, hai, h⟩ := bind_eq_ok h
  obtain ⟨t7, ht7, h⟩ := bind_eq_ok h
  cases t7 with
  | true => simp only [↓reduceIte] at h; cases ok_inj' h
  | false =>
  simp only [Bool.false_eq_true, ↓reduceIte] at h
  have hain : ¬ ai < 0#i32 := by
    intro hlt; rw [if_pos hlt] at ht7; cases ok_inj' ht7
  rw [if_neg hain] at ht7
  obtain ⟨B', P', -, hB', -, hP', hcase⟩ := phi_arm_index_spec hai
  rw [hBsh] at hB'; cases hB'
  rw [hP] at hP'; cases hP'
  obtain ⟨-, hail, haip, haif⟩ : 0 ≤ ai.val ∧ ∃ hr : ai.val.toNat < P.arms.val.length,
      P.arms.val[ai.val.toNat].pred = sp ∧
      ∀ j < ai.val.toNat, ∀ hj : j < P.arms.val.length, P.arms.val[j].pred ≠ sp := by
    rcases hcase with hc1 | ⟨hm, -⟩
    · exact hc1
    · have : ¬ ai < 0#i32 := hain; simp at this; omega
  have hphiarg : phiArg P sp.val = some P.arms.val[ai.val.toNat].value :=
    phiArg_idx hail (by rw [haip]) (fun j hj hjl e => haif j hj hjl (i32_ext e))
  have hBg : ∀ {B2 : Block}, Pion.Array.get f.blocks sh = ok B2 → B2 = Bsh := by
    intro B2 hB2
    obtain ⟨-, hl, hv⟩ := arr_get_ok hB2
    rw [List.getElem?_eq_getElem hl, hv] at hBsh; exact Option.some.inj hBsh
  have hPg : ∀ {P2 : Phi}, Pion.Array.get Bsh.phis k = ok P2 → P2 = P := by
    intro P2 hP2
    obtain ⟨-, hl, hv⟩ := arr_get_ok hP2
    rw [List.getElem?_eq_getElem hl, hv] at hP; exact Option.some.inj hP
  have hAg : ∀ {A : PhiArm}, Pion.Array.get P.arms ai = ok A → A = P.arms.val[ai.val.toNat] := by
    intro A hA
    obtain ⟨-, hl, hv⟩ := arr_get_ok hA
    exact hv.symm
  -- the argument is known
  obtain ⟨B3, hB3, ht7⟩ := bind_eq_ok ht7
  cases hBg hB3
  obtain ⟨P4, hP4, ht7⟩ := bind_eq_ok ht7
  cases hPg hP4
  obtain ⟨A5, hA5, ht7⟩ := bind_eq_ok ht7
  cases hAg hA5
  obtain ⟨t6, ht6, ht7⟩ := bind_eq_ok ht7
  have ht6' : t6 = true := by
    have := ok_inj' ht7; revert this; cases t6 <;> simp
  subst ht6'
  have hkn := atom_known_true ht6
  -- the argument's value under the edge's facts
  obtain ⟨B8, hB8, h⟩ := bind_eq_ok h
  cases hBg hB8
  obtain ⟨P9, hP9, h⟩ := bind_eq_ok h
  cases hPg hP9
  obtain ⟨A10, hA10, h⟩ := bind_eq_ok h
  cases hAg hA10
  obtain ⟨q11, hq11, h⟩ := bind_eq_ok h
  obtain ⟨av, vg1⟩ := q11
  try simp only [uncurry_apply_pair] at h
  obtain ⟨q12, hq12, h⟩ := bind_eq_ok h
  obtain ⟨cv, vg2⟩ := q12
  try simp only [uncurry_apply_pair] at h
  obtain ⟨oc, hoc, h⟩ := bind_eq_ok h
  obtain ⟨e1, d1, hu⟩ := atom_use_sound hq11 hd hvs
  dsimp only at e1 d1 hu
  have hav0 : 0 ≤ av.val := atom_use_valid hq11 hd hvs hkn
  obtain ⟨hav, -, -, -⟩ := hu hav0
  obtain ⟨e2, d2, ha2, -⟩ := apply_facts_sound hq12 d1
  dsimp only at e2 d2 ha2
  obtain ⟨hcv, hcvv⟩ := ha2 hav
  cases oc with
  | none => simp only at h; cases ok_inj' h
  | some x =>
  simp only at h
  have e := ok_inj' h
  simp only [Prod.mk.injEq] at e
  obtain ⟨hz, rfl⟩ := e
  obtain ⟨hx, -⟩ := vg_const_some hoc
  refine ⟨vg_extends_trans e1 e2, d2, hvv, fun G hG W o regs env env' hfs hpe => ?_⟩
  obtain ⟨a, ha, hag, hphi⟩ := hpe Bsh hBsh k P hk0' hP
  rw [hphiarg] at ha
  cases ha
  -- the leaf's value right after the edge is the constant `x`
  have h1 : evI vg1 env av = atomVal o regs c P.arms.val[ai.val.toNat].value :=
    atom_use_val hq11 hd hvs hav0 (atomAgree_down (vg_extends_trans e1 (vg_extends_trans e2 hG)) hag)
  have h2 : evI vg2 env cv = evI vg1 env av := hcvv G env hG hfs
  have h3 : evI vg2 env cv = x.bv := constOf_evI d2 env hx
  have hval : evI vg env' v = x.bv := by
    rw [hev env', hphi, atomVal_leaf hcP, ← h1, ← h2, h3]
  rw [hval]
  simp only [beq_iff_eq] at hz
  constructor
  · intro hz1
    rw [hz1] at hz
    rw [beq_iff_eq] at hz
    rw [hz]; rfl
  · intro hz0 hx0
    rw [hz0] at hz
    have : x = 0#u64 := u64_ext (by rw [hx0]; rfl)
    rw [this] at hz
    simp at hz

/-- `entry_ok`: the facts a pair claims at its head `sh` hold once the edge `sp -> sh` is taken,
with the facts `es` holding on the edge. -/
theorem entry_ok_sound {vg : ValGraph} {f : Func} {vids : Pion.Array Std.I32} {es entry : Pion.Array Fact}
    {sp sh : Std.I32} {q : Bool × ValGraph}
    (h : entry_ok vg f vids es entry sp sh = ok q) (ht : q.1 = true) (hd : ValGraphDAG vg)
    (hvs : VidsOK vg vids.val) :
    vg_extends vg q.2 ∧ ValGraphDAG q.2 ∧
      ∀ G, vg_extends q.2 G → ∀ {W : Type} (o : WorldOracle W) (regs : Nat → BitVec 64) (env env' : SymEnv),
        FactsHold G env es.val → AgreeExcept sh env env' → PhiEntry G f vids.val o regs env env' sp sh →
        FactsHold G env' entry.val := by
  obtain ⟨qb, qg⟩ := q
  simp only at ht
  subst ht
  unfold entry_ok at h
  obtain ⟨n, hn, h⟩ := bind_eq_ok h
  obtain ⟨hn1, hn2⟩ := arr_length_ok hn
  by_cases hn0 : n = 0#i32
  · rw [if_pos hn0] at h
    cases ok_inj' h
    refine ⟨vg_extends_refl _, hd, fun G _ W o regs env env' _ _ _ fa hfa => ?_⟩
    have h0 : ((0#i32 : Std.I32).val) = (entry.val.length : Int) := by rw [← hn1, hn0]
    have : entry.val.length = 0 := by rw [i32_zero_val] at h0; omega
    rw [List.eq_nil_of_length_eq_zero this] at hfa; cases hfa
  rw [if_neg hn0] at h
  obtain ⟨m, hm, h⟩ := bind_eq_ok h
  obtain ⟨hml, hmi⟩ := blk_mentions_table_sound hm
  obtain ⟨n2, hn2', h⟩ := bind_eq_ok h
  obtain ⟨hn21, -⟩ := arr_length_ok hn2'
  obtain ⟨s, hs, h⟩ := bind_eq_ok h
  unfold entry_ok_loop0 at hs
  let Good : ValGraph → Fact → Prop := fun g fa => ∀ G, vg_extends g G → ∀ {W : Type} (o : WorldOracle W)
    (regs : Nat → BitVec 64) (env env' : SymEnv), FactsHold G env es.val → AgreeExcept sh env env' →
    PhiEntry G f vids.val o regs env env' sp sh → FactOK G env' fa
  have good_mono : ∀ g g' fa, vg_extends g g' → Good g fa → Good g' fa :=
    fun g g' fa e hg G hG => hg G (vg_extends_trans e hG)
  have key := loop_ok_inv (fun (x : Std.I32 × ValGraph) =>
      match x with | (j, g) => entry_ok_loop0.body n2 entry m es f vids sp sh j g)
    (fun x => 0 ≤ x.1.val ∧ vg_extends vg x.2 ∧ ValGraphDAG x.2 ∧
      ∀ j (hj : j < entry.val.length), j < x.1.val.toNat → Good x.2 entry.val[j])
    (fun r => match r with
      | .inl e => e.1 = false
      | .inr y => vg_extends vg y.2 ∧ ValGraphDAG y.2 ∧ ∀ fa ∈ entry.val, Good y.2 fa)
    ?_ _ _ hs ⟨by simp, vg_extends_refl _, hd, fun j _ hj => by simp at hj⟩
  · cases s with
    | inl e =>
      simp only at h
      rw [show e = (true, qg) from ok_inj' h] at key
      cases key
    | inr y =>
      obtain ⟨j1, vg2⟩ := y
      simp only at h
      have e4 := ok_inj' h
      simp only [Prod.mk.injEq] at e4
      obtain ⟨a1, a2, a3⟩ := key
      rw [← e4.2]
      exact ⟨a1, a2, fun G hG W o regs env env' hfs hag hpe fa hfa => a3 fa hfa G hG o regs env env' hfs hag hpe⟩
  rintro ⟨jI, vgj⟩ c ⟨hj0, hej, hdj, hall⟩ hc
  try dsimp only at hj0 hej hdj hall hc
  unfold entry_ok_loop0.body at hc
  by_cases hlt : jI < n2
  · rw [if_pos hlt] at hc
    have hlt' : jI.val < entry.val.length := by simpa [i32_lt_iff, hn21] using hlt
    have hjs := i32_succ_val' hlt' hn2
    obtain ⟨fa, hfa, hc⟩ := bind_eq_ok hc
    obtain ⟨_, hfal, hfav⟩ := arr_get_ok hfa
    obtain ⟨t4, ht4, hc⟩ := bind_eq_ok hc
    obtain ⟨t6, ht6, hc⟩ := bind_eq_ok hc
    obtain ⟨car, hcar, hc⟩ := bind_eq_ok hc
    obtain ⟨q11, hq11, hc⟩ := bind_eq_ok hc
    obtain ⟨t11, vg1⟩ := q11
    try simp only [uncurry_apply_pair] at hc
    -- this fact is good
    have hgood : t11 = false → vg_extends vgj vg1 ∧ ValGraphDAG vg1 ∧ Good vg1 fa := by
      intro ht11
      cases car with
      | true =>
        simp only [Bool.not_true, Bool.false_eq_true, ↓reduceIte] at hq11
        have e := ok_inj' hq11
        simp only [Prod.mk.injEq] at e
        obtain ⟨-, rfl⟩ := e
        -- carried: an edge fact that does not depend on `sh`
        have h6 : t6 = true := by
          split at hcar
          · rename_i h6; exact h6
          · cases ok_inj' hcar
        rw [if_pos h6] at hcar
        obtain ⟨t7, ht7, hcar⟩ := bind_eq_ok hcar
        have ht7' : t7 = true := by rw [ok_inj' hcar]
        subst ht7'
        obtain ⟨fb, hfb, hfbv, hfbz⟩ := (fact_in_spec ht7).1 rfl
        have hind : 0 ≤ fa.vid.val ∧ fa.vid.val.toNat < m.val.length ∧ m.val[fa.vid.val.toNat]? = some false := by
          split at ht6
          · rename_i h4
            obtain ⟨t5, ht5, ht6⟩ := bind_eq_ok ht6
            obtain ⟨h0, hml', hmv⟩ := arr_get_ok ht5
            refine ⟨h0, hml', ?_⟩
            rw [List.getElem?_eq_getElem hml', hmv]
            have := ok_inj' ht6
            rw [h6] at this
            simpa using this
          · cases ok_inj' ht6; cases h6
        obtain ⟨h0, hl, hf⟩ := hind
        have hvv : Valid vg fa.vid := ⟨h0, by omega⟩
        have hI := hmi _ hf
        refine ⟨vg_extends_refl _, hdj, fun G hG W o regs env env' hfs hag hpe => ?_⟩
        have hok : FactOK G env fa := by
          have := hfs fb hfb
          rw [hfbv, hfbz] at this
          exact this
        exact factOK_indep (vg_extends_trans hej hG) hvv hI hag hok
      | false =>
        simp only [Bool.not_false, ↓reduceIte] at hq11
        obtain ⟨q10, hq10, hq11⟩ := bind_eq_ok hq11
        obtain ⟨t10, vg10⟩ := q10
        try simp only [uncurry_apply_pair] at hq11
        have e := ok_inj' hq11
        simp only [Prod.mk.injEq] at e
        obtain ⟨et, rfl⟩ := e
        have ht10 : t10 = true := by rw [ht11] at et; revert et; cases t10 <;> simp
        subst ht10
        obtain ⟨e10, d10, hvv, hsem⟩ := phi_entry_fact_sound hq10 rfl hdj (vidsOK_extends hej hvs)
        dsimp only at e10 d10 hsem
        refine ⟨e10, d10, fun G hG W o regs env env' hfs hag hpe => ?_⟩
        obtain ⟨hz, hnz⟩ := hsem G hG o regs env env' hfs hpe
        have E : vg_extends vgj G := vg_extends_trans e10 hG
        refine ⟨extends_valid E hvv, fun h1 => ?_, fun h1 => ?_⟩
        · rw [extends_evI E env' hvv]; exact hz h1
        · rw [extends_evI E env' hvv]; exact hnz h1
    cases t11 with
    | true => simp only [↓reduceIte] at hc; rw [← ok_inj' hc]
    | false =>
      simp only [Bool.false_eq_true, ↓reduceIte] at hc
      rw [← ok_inj' hc]
      obtain ⟨e1, d1, g1⟩ := hgood rfl
      refine ⟨by rw [hjs]; omega, vg_extends_trans hej e1, d1, fun j hj hji => ?_⟩
      have hji' : j < jI.val.toNat + 1 := by rw [hjs] at hji; omega
      by_cases hjj : j = jI.val.toNat
      · subst hjj
        have : entry.val[jI.val.toNat] = fa := hfav
        rw [this]; exact g1
      · exact good_mono _ _ _ e1 (hall j hj (by omega))
  · rw [if_neg hlt] at hc
    have hge : entry.val.length ≤ jI.val := by simpa [i32_lt_iff, hn21] using hlt
    rw [← ok_inj' hc]
    refine ⟨hej, hdj, fun fa hfa => ?_⟩
    obtain ⟨j, hj, rfl⟩ := List.getElem_of_mem hfa
    exact hall j hj (by omega)

end PionProofs.QbeTvP
