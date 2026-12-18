/-
Soundness of the instruction-level rewrites of the QBE translation validator
(`tools/qbe_tv/src/canon.pion`): `vg_canon_bin_inst` (the zero extension a mask of the low
8 / 16 / 32 bits is, `vendor/qbe/fold.c` `bitopt`; a rotation written as two shifts,
`main.c` `fuse_rotate`) and `vg_canon_sel` (a select `sel0 c; sel1 t, e` as
`e + (t - e) * (c != 0)`, `ifopt.c` `ifconvert`) return nodes whose value is the exact result
of the instruction they canonicalise.
-/
import PionProofs.QbeTvCanon
open Aeneas Aeneas.Std Result Pion

set_option maxRecDepth 100000
set_option maxHeartbeats 4000000

namespace PionProofs.QbeTvP

open qbe_tv

/-! ## Instruction-level rewrites: `vg_canon_bin_inst` and `vg_canon_sel` -/

theorem maskC_or (c : Cls) (a b : BitVec 64) : maskC c (a ||| b) = maskC c a ||| maskC c b := by
  cases c
  · simp only [maskC, lo32_or, zx32_or]
  · rfl

theorem clsBitsN_w (c : Cls) : (match c with | .W => 32 | .L => 64 : Nat) = clsBitsN c := by
  cases c <;> rfl

/-- A word of class `c` has no bit at or above `clsBitsN c`. -/
theorem masked_high {c : Cls} {x : BitVec 64} (hx : maskC c x = x) {j : Nat} (hj : clsBitsN c ≤ j) :
    x.getLsbD j = false := by
  rw [← hx]
  cases c
  · simp only [clsBitsN] at hj
    simp [maskC, zx32, lo32, BitVec.getLsbD_setWidth]
    intro _; omega
  · simp only [clsBitsN] at hj
    exact BitVec.getLsbD_of_ge x j (by omega)

/-- `x >> s1` and `x << s2` (cut to the class) of a word of the class, with `s1 + s2` its
width, have no bit in common. -/
theorem rot_disj (c : Cls) {x : BitVec 64} (hx : maskC c x = x) {s1 s2 : Nat}
    (hs : s1 + s2 = clsBitsN c) : (x >>> s1) &&& maskC c (x <<< s2) = 0 := by
  apply BitVec.eq_of_getLsbD_eq
  intro i hi
  have h0 : (0 : BitVec 64).getLsbD i = false := by simp
  rw [BitVec.getLsbD_and, h0]
  by_cases hi2 : i < s2
  · have : (maskC c (x <<< s2)).getLsbD i = false := by
      cases c
      · simp [maskC, zx32, lo32, BitVec.getLsbD_setWidth, BitVec.getLsbD_shiftLeft, hi2]
      · simp [maskC, BitVec.getLsbD_shiftLeft, hi2]
    rw [this, Bool.and_false]
  · have : (x >>> s1).getLsbD i = false := by
      rw [BitVec.getLsbD_ushiftRight]
      exact masked_high hx (by omega)
    rw [this, Bool.false_and]

theorem xor_eq_or_of_disj {a b : BitVec 64} (h : a &&& b = 0) : a ^^^ b = a ||| b := by
  apply BitVec.eq_of_getLsbD_eq
  intro i hi
  have hb := congrArg (fun z => z.getLsbD i) h
  simp only [BitVec.getLsbD_and, BitVec.getLsbD_zero] at hb
  simp only [BitVec.getLsbD_xor, BitVec.getLsbD_or]
  revert hb
  cases a.getLsbD i <;> cases b.getLsbD i <;> simp

theorem shr_masked {c : Cls} {x : BitVec 64} (hx : maskC c x = x) (s : Nat) :
    maskC c (x >>> s) = x >>> s := by
  cases c
  · have hlt : x.toNat < 2 ^ 32 := by rw [← hx]; exact maskW_lt _
    exact maskW_of_lt _ (by rw [BitVec.toNat_ushiftRight]; exact Nat.lt_of_le_of_lt (Nat.shiftRight_le _ _) hlt)
  · rfl

/-- `or` / `xor` / `add` of `x >> s1` and `x << s2` (`s1 + s2` the width, both positive) is the
rotation `ror x, s1`. -/
theorem rot_identity (c : Cls) {op : BinOp} (hop : op = .Or ∨ op = .Xor ∨ op = .Add) {x : BitVec 64}
    (hx : maskC c x = x) {s1 s2 : Nat} (hs : s1 + s2 = clsBitsN c) :
    evalBin c op (x >>> s1) (maskC c (x <<< s2)) = some (maskC c ((x >>> s1) ||| (x <<< s2))) := by
  have hA := shr_masked hx s1
  have hB : maskC c (maskC c (x <<< s2)) = maskC c (x <<< s2) := maskC_idem _ _
  have hD := rot_disj c hx hs
  have hor : maskC c ((x >>> s1) ||| (x <<< s2)) = (x >>> s1) ||| maskC c (x <<< s2) := by
    rw [maskC_or, hA]
  rw [hor]
  rcases hop with rfl | rfl | rfl
  · simp only [evalBin, hA, hB]
  · simp only [evalBin, hA, hB, xor_eq_or_of_disj hD]
  · rw [evalBin_ring rfl, ← liftC_maskL, ← liftC_maskR, hA, hB]
    have hsum : (x >>> s1) + maskC c (x <<< s2) = (x >>> s1) ||| maskC c (x <<< s2) :=
      BitVec.add_eq_or_of_and_eq_zero _ _ hD
    have hm : maskC c ((x >>> s1) ||| maskC c (x <<< s2)) = (x >>> s1) ||| maskC c (x <<< s2) := by
      rw [maskC_or, hA, hB]
    cases c
    · simp only [liftC, ringOp]
      rw [← lo32_add, hsum]
      exact congrArg some hm
    · simp only [liftC, ringOp]
      exact congrArg some hsum

/-- `ror x, k` with a count `s` (`0 < s`, `shAmt c k = s`). -/
theorem ror_val (c : Cls) {x k : BitVec 64} {s : Nat} (hs : shAmt c k = s) (h0 : 0 < s) :
    evalBin c .Ror x k = some (maskC c ((maskC c x >>> s) ||| (maskC c x <<< (clsBitsN c - s)))) := by
  cases c <;> simp only [evalBin, hs, clsBitsN] <;> rw [if_neg (by omega)]

/-- What `shift_of vg cls op v = (x, s)` with `x ≥ 0` says: `v` is `cls op x, k` with `x` of
class `cls` and `k` a constant whose shift amount is `s`. -/
theorem shift_of_sound {vg : ValGraph} {cls : Cls} {op : BinOp} {v : Std.I32} {q : Std.I32 × Std.I32}
    (h : shift_of vg cls op v = ok q) (hq : 0 ≤ q.1.val) :
    ∃ k y, nodeAt vg v = some (.SBin cls op q.1 k) ∧ Valid vg q.1 ∧ clsOf vg q.1 = cls ∧
      constOf vg k = some y ∧ q.2.val = (shAmt cls y : Int) := by
  obtain ⟨q1, q2⟩ := q
  simp only at hq ⊢
  have hneg : ((-1)#i32 : Std.I32) = q1 → False := by
    intro e; subst e; simp at hq
  unfold shift_of at h
  obtain ⟨t0, ht0, h⟩ := bind_eq_ok h
  obtain ⟨hv1, hv2⟩ := vg_valid_ok ht0
  cases t0 with
  | false =>
    simp only [Bool.not_false, ↓reduceIte] at h
    have := ok_inj' h; simp only [Prod.mk.injEq] at this; exact (hneg this.1).elim
  | true =>
  have hv := hv1.1 rfl
  have hl := hv2 rfl
  simp only [Bool.not_true, Bool.false_eq_true, ↓reduceIte, nodes_get_eq hv, bind_ok] at h
  have hn := valid_nodeAt hv
  generalize vg.nodes.val[v.val.toNat]'hv.2 = nd at h hn
  cases nd with
  | SBin c o x k =>
    simp only at h
    simp only [vg_valid_eq hl, vg_cls_eq hl, vg_const_eq hl, bind_ok, shift_amount_spec] at h
    by_cases hall : c = cls ∧ o = op ∧ Valid vg x ∧ clsOf vg x = cls
    · obtain ⟨rfl, rfl, hvx, hcx⟩ := hall
      simp only [beq_self_eq_true, Bool.and_self, ↓reduceIte, decide_eq_true hvx, hcx, bind_ok] at h
      cases hk : constOf vg k with
      | none =>
        simp only [hk, Option.map_none] at h
        have := ok_inj' h; simp only [Prod.mk.injEq] at this; exact (hneg this.1).elim
      | some y =>
        simp only [hk, Option.map_some, bind_ok] at h
        have := ok_inj' h
        simp only [Prod.mk.injEq] at this
        obtain ⟨rfl, rfl⟩ := this
        exact ⟨k, y, hn, hvx, hcx, hk, saI_val c ⟨y⟩⟩
    · exfalso
      by_cases h1 : c = cls <;> by_cases h2 : o = op <;> by_cases h3 : Valid vg x <;>
        by_cases h4 : clsOf vg x = cls <;> simp_all
  | _ =>
    try simp only at h
    have := ok_inj' h; simp only [Prod.mk.injEq] at this; exact (hneg this.1).elim

theorem maskC_lt32 (c : Cls) (x : BitVec 64) (h : x.toNat < 2 ^ 32) : maskC c x = x := by
  cases c
  · exact maskW_of_lt x h
  · rfl

/-- What `rot_count vg cls r l = k` with `k ≥ 0` says: `r` is `shr x, k`, `l` is `shl x, k'`
(same `x` of class `cls`), with constant counts whose shift amounts are positive and sum to the
width. -/
theorem rot_count_sound {vg : ValGraph} {cls : Cls} {r l k : Std.I32}
    (h : rot_count vg cls r l = ok k) (hk : 0 ≤ k.val) :
    ∃ x kl y1 y2, nodeAt vg r = some (.SBin cls .Shr x k) ∧ nodeAt vg l = some (.SBin cls .Shl x kl) ∧
      Valid vg x ∧ clsOf vg x = cls ∧ constOf vg k = some y1 ∧ constOf vg kl = some y2 ∧
      0 < shAmt cls y1 ∧ 0 < shAmt cls y2 ∧ shAmt cls y1 + shAmt cls y2 = clsBitsN cls := by
  unfold rot_count at h
  obtain ⟨⟨xr, sr⟩, hq1, h⟩ := bind_eq_ok h
  obtain ⟨⟨xl, sl⟩, hq2, h⟩ := bind_eq_ok h
  have h' : (if ((decide (xr < 0#i32) || decide (xl < 0#i32)) || (xr != xl)) = true then ok (-1)#i32
      else do
        let __t_3 ← if (decide (sr ≤ 0#i32) || decide (sl ≤ 0#i32)) = true then ok true
          else do
            let __t_2 ← cls_bits cls
            ok (Pion.I32.add sr sl != __t_2)
        if __t_3 = true then ok (-1)#i32
        else do
          let __t_4 ← vg.nodes.get r
          match __t_4 with
          | SymNode.SBin _ _ _ k => ok k
          | _ => ok (-1)#i32) = ok k := h
  clear h
  have h := h'
  clear h'
  split at h
  · cases ok_inj' h; simp at hk
  rename_i hc
  simp only [Bool.or_eq_true, decide_eq_true_eq, bne_iff_ne, ne_eq, not_or, not_not, not_lt] at hc
  obtain ⟨⟨hxr, hxl⟩, hxe⟩ := hc
  subst hxe
  have hxr' : 0 ≤ xr.val := by simpa [i32_le_iff] using hxr
  obtain ⟨kr, y1, hnr, hvx, hcx, hk1, hs1⟩ := shift_of_sound hq1 hxr'
  obtain ⟨kl, y2, hnl, -, -, hk2, hs2⟩ := shift_of_sound hq2 hxr'
  simp only at hs1 hs2
  obtain ⟨t3, ht3, h⟩ := bind_eq_ok h
  split at h
  · cases ok_inj' h; simp at hk
  rename_i h3
  have h3' : t3 = false := by simpa using h3
  subst h3'
  have hsum : 0 < shAmt cls y1 ∧ 0 < shAmt cls y2 ∧ shAmt cls y1 + shAmt cls y2 = clsBitsN cls := by
    split at ht3
    · cases ok_inj' ht3
    rename_i hpos
    simp only [Bool.or_eq_true, decide_eq_true_eq, not_or, not_le] at hpos
    have hp1 : 0 < sr.val := by simpa [i32_lt_iff] using hpos.1
    have hp2 : 0 < sl.val := by simpa [i32_lt_iff] using hpos.2
    obtain ⟨t2, ht2, ht3⟩ := bind_eq_ok ht3
    rw [cls_bits_spec] at ht2
    cases ok_inj' ht2
    have hne0 := ok_inj' ht3
    have hne : Pion.I32.add sr sl = ⟨BitVec.ofNat 32 (clsBitsN cls)⟩ := by simpa using hne0
    have hl1 := shAmt_lt cls y1
    have hl2 := shAmt_lt cls y2
    have hadd := i32_add_val sr sl (by omega) (by omega)
    have hb : (⟨BitVec.ofNat 32 (clsBitsN cls)⟩ : Std.I32).val = clsBitsN cls := by
      cases cls <;> decide
    have this : (Pion.I32.add sr sl).val = (⟨BitVec.ofNat 32 (clsBitsN cls)⟩ : Std.I32).val := by rw [hne]
    rw [hadd, hb, hs1, hs2] at this
    refine ⟨by omega, by omega, by omega⟩
  obtain ⟨nd, hnd, h⟩ := bind_eq_ok h
  have hnd' := nodes_get_ok hnd
  rw [hnr] at hnd'
  cases hnd'
  simp only at h
  cases ok_inj' h
  exact ⟨xr, kl, y1, y2, hnr, hnl, hvx, hcx, hk1, hk2, hsum⟩

theorem mask_ext_op_spec {cls : Cls} {y : Std.U64} {e : UnOp} (h : mask_ext_op cls y = ok (some e)) :
    (e = .ExtUB ∧ y.bv = 255#64) ∨ (e = .ExtUH ∧ y.bv = 65535#64) ∨
      (e = .ExtUW ∧ y.bv = 4294967295#64 ∧ cls = .L) := by
  unfold mask_ext_op at h
  have h' := ok_inj' h
  split at h'
  · rename_i hy; cases h'; left; exact ⟨rfl, by rw [hy]; rfl⟩
  split at h'
  · rename_i hy; cases h'; right; left; exact ⟨rfl, by rw [hy]; rfl⟩
  split at h'
  · rename_i hy
    simp only [Bool.and_eq_true, beq_iff_eq] at hy
    cases h'; right; right; exact ⟨rfl, by rw [hy.1]; rfl, hy.2⟩
  · cases h'

theorem and_mask_ext {cls : Cls} {x : BitVec 64} (hx : maskC cls x = x) {e : UnOp} {k : Nat}
    (hk : extBits e = k) (hk32 : k ≤ 32) (hu : e = .ExtUB ∨ e = .ExtUH ∨ e = .ExtUW) :
    evalUn cls e (maskC .W x) = x &&& BitVec.ofNat 64 (2 ^ k - 1) := by
  rw [and_low]
  have hpos : 0 < extBits e := by rcases hu with rfl | rfl | rfl <;> simp [extBits]
  have hlow : evalUn cls e (maskC .W x) = evalUn cls e x :=
    evalUn_low cls e hpos (fun i hi => maskC_low .W x i (by omega))
  rw [hlow]
  rcases hu with rfl | rfl | rfl <;> simp only [extBits] at hk <;> subst hk <;> simp only [evalUn] <;>
    exact maskC_lt32 cls _ (Nat.lt_of_lt_of_le (extU_lt _ (by norm_num) _) (pow_mono (by norm_num)))

/-- The value of `shr x, k` / `shl x, k'` nodes. -/
theorem evI_shift_node {vg : ValGraph} (hd : ValGraphDAG vg) (env : SymEnv) {v x k : Std.I32} {cls : Cls}
    {op : BinOp} (hn : nodeAt vg v = some (.SBin cls op x k)) :
    evI vg env v = (evalBin cls op (evI vg env x) (evI vg env k)).getD 0 := by
  rw [evI_node hd env hn]; rfl

theorem rot_node_val {vg : ValGraph} (hd : ValGraphDAG vg) (env : SymEnv) {cls : Cls} {op : BinOp}
    (hop : op = .Or ∨ op = .Xor ∨ op = .Add) {r l x k kl : Std.I32} {y1 y2 : BitVec 64}
    (hnr : nodeAt vg r = some (.SBin cls .Shr x k)) (hnl : nodeAt vg l = some (.SBin cls .Shl x kl))
    (hvx : Valid vg x) (hcx : clsOf vg x = cls) (hk1 : constOf vg k = some y1) (hk2 : constOf vg kl = some y2)
    (h1 : 0 < shAmt cls y1) (hsum : shAmt cls y1 + shAmt cls y2 = clsBitsN cls) :
    evalBin cls op (evI vg env r) (evI vg env l) = evalBin cls .Ror (evI vg env x) (evI vg env k) := by
  have hX : maskC cls (evI vg env x) = evI vg env x := by
    have := evI_masked hd env hvx; rwa [hcx] at this
  have hr : evI vg env r = evI vg env x >>> shAmt cls y1 := by
    rw [evI_shift_node hd env hnr, constOf_evI hd env hk1]
    simp only [evalBin, Option.getD_some, hX]
  have hl : evI vg env l = maskC cls (evI vg env x <<< shAmt cls y2) := by
    rw [evI_shift_node hd env hnl, constOf_evI hd env hk2]
    simp only [evalBin, Option.getD_some, hX]
  have h2 : shAmt cls y2 = clsBitsN cls - shAmt cls y1 := by omega
  rw [hr, hl, rot_identity cls hop hX hsum, constOf_evI hd env hk1, ror_val cls rfl h1, hX, h2]

/-- `vg_canon_bin_inst vg cls op a b` is a node with the value of `cls op a, b` (whenever that
operation does not trap). -/
theorem vg_canon_bin_inst_sound {vg : ValGraph} {cls : Cls} {op : BinOp} {a b : Std.I32}
    {p : Std.I32 × ValGraph} (h : vg_canon_bin_inst vg cls op a b = ok p) (hd : ValGraphDAG vg)
    (ha : Valid vg a) (hb : Valid vg b) (hok : BinArgOK vg cls op a b) :
    vg_extends vg p.2 ∧ ValGraphDAG p.2 ∧ Valid p.2 p.1 ∧ clsOf p.2 p.1 = cls ∧
      ∀ env v, evalBin cls op (evI vg env a) (evI vg env b) = some v → evI p.2 env p.1 = v := by
  unfold vg_canon_bin_inst at h
  have hl : vg.nodes.val.length ≤ 2147483647 := by
    obtain ⟨t0, ht0, -⟩ := bind_eq_ok h
    obtain ⟨hv1, hv2⟩ := vg_valid_ok ht0
    exact hv2 (hv1.2 ha)
  simp only [vg_valid_eq hl, decide_eq_true ha, decide_eq_true hb, bind_ok, Bool.not_true,
    Bool.false_eq_true, ↓reduceIte, vg_cls_eq hl, vg_const_eq hl] at h
  obtain ⟨t4, ht4, h⟩ := bind_eq_ok h
  obtain ⟨s, hs, h⟩ := bind_eq_ok h
  -- the `and` mask branch, when it applies
  have hmask : ∀ q, s = .inl q → vg_extends vg q.2 ∧ ValGraphDAG q.2 ∧ Valid q.2 q.1 ∧
      clsOf q.2 q.1 = cls ∧ ∀ env v, evalBin cls op (evI vg env a) (evI vg env b) = some v →
        evI q.2 env q.1 = v := by
    rintro q rfl
    split at hs
    swap
    · exact (ok_inr_ne_inl hs).elim
    rename_i ht4t
    have hand : op = .And ∧ clsOf vg a = cls := by
      split at ht4
      · rename_i hop
        have e4 := ok_inj' ht4
        subst e4
        exact ⟨by simpa using hop, by simpa using ht4t⟩
      · cases ok_inj' ht4; exact absurd ht4t (by simp)
    obtain ⟨rfl, hca⟩ := hand
    cases hk : constOf vg b with
    | none => simp only [hk, Option.map_none] at hs; exact (ok_inr_ne_inl hs).elim
    | some y =>
      simp only [hk, Option.map_some] at hs
      obtain ⟨me, hme, hs⟩ := bind_eq_ok hs
      cases me with
      | none => simp only at hs; exact (ok_inr_ne_inl hs).elim
      | some e =>
        simp only at hs
        obtain ⟨q1, hq1, hs⟩ := bind_eq_ok hs
        obtain ⟨lo, vg1⟩ := q1
        try simp only [uncurry_apply_pair] at hs
        obtain ⟨q2, hq2, hs⟩ := bind_eq_ok hs
        obtain ⟨r, vg2⟩ := q2
        try simp only [uncurry_apply_pair] at hs
        have e5 := ok_inj' hs
        simp only [Sum.inl.injEq] at e5
        subst e5
        obtain ⟨e1, d1, vlo, clo, vallo⟩ := vg_use_sound hq1 hd ha
        have hspec := mask_ext_op_spec hme
        have hu : e = .ExtUB ∨ e = .ExtUH ∨ e = .ExtUW := by
          rcases hspec with ⟨h1, -⟩ | ⟨h1, -⟩ | ⟨h1, -⟩ <;> simp [h1]
        have hun : UnArgOK vg1 cls e lo := by
          refine ⟨fun he => ?_, fun hc he => ?_⟩
          · rcases hu with rfl | rfl | rfl <;> cases he
          · rcases hspec with ⟨rfl, -⟩ | ⟨rfl, -⟩ | ⟨rfl, -, hcl⟩
            · rcases he with he | he <;> cases he
            · rcases he with he | he <;> cases he
            · rw [hcl] at hc; cases hc
        obtain ⟨e2, d2, vr, cr, valr⟩ := vg_canon_un_sound vg1 cls e d1 lo (r, vg2) hq2 vlo hun
        refine ⟨vg_extends_trans e1 e2, d2, vr, cr, fun env v hv => ?_⟩
        have hx : maskC cls (evI vg env a) = evI vg env a := by
          have := evI_masked hd env ha; rwa [hca] at this
        have hv' : v = evI vg env a &&& maskC cls y := by
          rw [constOf_evI hd env hk] at hv
          simp only [evalBin, Option.some.injEq] at hv
          rw [← hv, hx]
        rw [valr env]
        dsimp only
        rw [vallo env, hv']
        rcases hspec with ⟨rfl, hy⟩ | ⟨rfl, hy⟩ | ⟨rfl, hy, rfl⟩
        · simp only [u64_mk_bv] at hy; subst hy
          rw [and_mask_ext hx rfl (by decide) hu]
          congr 1; cases cls <;> decide
        · simp only [u64_mk_bv] at hy; subst hy
          rw [and_mask_ext hx rfl (by decide) hu]
          congr 1; cases cls <;> decide
        · simp only [u64_mk_bv] at hy; subst hy
          rw [and_mask_ext hx rfl (by decide) hu]
          congr 1
  cases s with
  | inl q =>
    simp only at h
    rw [← ok_inj' h]
    exact hmask q rfl
  | inr vg3 =>
    simp only at h
    have hvg3 : vg3 = vg := by
      split at hs
      · cases hk : constOf vg b with
        | none => simp only [hk, Option.map_none] at hs; have := ok_inj' hs; simp at this; exact this.symm
        | some y =>
          simp only [hk, Option.map_some] at hs
          obtain ⟨me, hme, hs⟩ := bind_eq_ok hs
          cases me with
          | none => simp only at hs; have := ok_inj' hs; simp at this; exact this.symm
          | some e =>
            simp only at hs
            obtain ⟨q1, hq1, hs⟩ := bind_eq_ok hs
            obtain ⟨q2, hq2, hs⟩ := bind_eq_ok hs
            exact (ok_inl_ne_inr hs).elim
      · have := ok_inj' hs; simp at this; exact this.symm
    subst vg3
    obtain ⟨s1, hs1, h⟩ := bind_eq_ok h
    cases s1 with
    | inl q =>
      simp only at h
      cases ok_inj' h
      split at hs1
      swap
      · exact (ok_inr_ne_inl hs1).elim
      rename_i hop
      have hop' : op = .Or ∨ op = .Xor ∨ op = .Add := by
        simp only [Bool.or_eq_true, beq_iff_eq] at hop
        rcases hop with (h1 | h1) | h1 <;> simp [h1]
      obtain ⟨k1, hk1, hs1⟩ := bind_eq_ok hs1
      obtain ⟨k, hk, hs1⟩ := bind_eq_ok hs1
      split at hs1
      swap
      · exact (ok_inr_ne_inl hs1).elim
      rename_i hk0
      have hk0' : 0 ≤ k.val := by simpa [i32_le_iff] using hk0
      obtain ⟨nd, hnd, hs1⟩ := bind_eq_ok hs1
      obtain ⟨x, hx, hs1⟩ := bind_eq_ok hs1
      obtain ⟨q3, hq3, hs1⟩ := bind_eq_ok hs1
      obtain ⟨r, vg4⟩ := q3
      try simp only [uncurry_apply_pair] at hs1
      have e6 := ok_inj' hs1
      simp only [Sum.inl.injEq] at e6
      subst e6
      -- which operand is the right shift
      have hrot : ∃ rr ll kl y1 y2, (∀ env, evalBin cls op (evI vg env a) (evI vg env b) =
            evalBin cls op (evI vg env rr) (evI vg env ll)) ∧
          nodeAt vg rr = some (.SBin cls .Shr x k) ∧ nodeAt vg ll = some (.SBin cls .Shl x kl) ∧
          Valid vg x ∧ clsOf vg x = cls ∧ constOf vg k = some y1 ∧ constOf vg kl = some y2 ∧
          0 < shAmt cls y1 ∧ 0 < shAmt cls y2 ∧ shAmt cls y1 + shAmt cls y2 = clsBitsN cls := by
        split at hk
        · rename_i hk1p
          cases ok_inj' hk
          have hk1' : 0 ≤ k1.val := by simpa [i32_le_iff] using hk1p
          obtain ⟨x0, kl, y1, y2, hnr, hnl, hvx, hcx, hy1, hy2, hp1, hp2, hsum⟩ := rot_count_sound hk1 hk1'
          rw [if_pos hk1p] at hnd
          have hnd' := nodes_get_ok hnd
          rw [hnr] at hnd'
          cases hnd'
          simp only at hx
          cases ok_inj' hx
          exact ⟨a, b, kl, y1, y2, fun _ => rfl, hnr, hnl, hvx, hcx, hy1, hy2, hp1, hp2, hsum⟩
        · rename_i hk1n
          have hk' : rot_count vg cls b a = ok k := by
            obtain ⟨z, hz, e⟩ := bind_eq_ok hk; rw [hz, ok_inj' e]
          obtain ⟨x0, kl, y1, y2, hnr, hnl, hvx, hcx, hy1, hy2, hp1, hp2, hsum⟩ := rot_count_sound hk' hk0'
          rw [if_neg hk1n] at hnd
          have hnd' := nodes_get_ok hnd
          rw [hnr] at hnd'
          cases hnd'
          simp only at hx
          cases ok_inj' hx
          refine ⟨b, a, kl, y1, y2, fun env => ?_, hnr, hnl, hvx, hcx, hy1, hy2, hp1, hp2, hsum⟩
          have hc : isComm op = true := by rcases hop' with rfl | rfl | rfl <;> rfl
          exact evalBin_comm hc cls _ _
      obtain ⟨rr, ll, kl, y1, y2, hev, hnr, hnl, hvx, hcx, hy1, hy2, hp1, -, hsum⟩ := hrot
      have hvk : Valid vg k := constOf_valid hy1
      obtain ⟨e4, d4, vr, cr, valr⟩ := vg_canon_bin_sound hq3 hd hvx hvk (by
        simp only [BinArgOK, isCmp, isShift, Bool.false_eq_true, ↓reduceIte]; exact hcx)
      refine ⟨e4, d4, vr, cr, fun env v hv => valr env v ?_⟩
      rw [hev env, rot_node_val hd env hop' hnr hnl hvx hcx hy1 hy2 hp1 hsum] at hv
      exact hv
    | inr vg5 =>
      simp only at h
      have hvg5 : vg5 = vg := by
        split at hs1
        · obtain ⟨k1, hk1, hs1⟩ := bind_eq_ok hs1
          obtain ⟨k, hk, hs1⟩ := bind_eq_ok hs1
          split at hs1
          · obtain ⟨nd, hnd, hs1⟩ := bind_eq_ok hs1
            obtain ⟨x, hx, hs1⟩ := bind_eq_ok hs1
            obtain ⟨q3, hq3, hs1⟩ := bind_eq_ok hs1
            exact (ok_inl_ne_inr hs1).elim
          · have := ok_inj' hs1; simp at this; exact this.symm
        · have := ok_inj' hs1; simp at this; exact this.symm
      subst vg5
      exact vg_canon_bin_sound (pair_ok h) hd ha hb hok

theorem maskC_0 (c : Cls) : maskC c 0 = 0 := by cases c <;> decide

theorem maskC_1 (c : Cls) : maskC c 1 = 1 := by cases c <;> decide

theorem sel_one_gen {n : Nat} (a b : BitVec n) : b + (a - b) * 1 = a := by
  rw [show (1 : BitVec n) = 1#n from rfl, BitVec.mul_one, BitVec.add_comm, BitVec.sub_add_cancel]

theorem sel_zero_gen {n : Nat} (a b : BitVec n) : b + (a - b) * 0 = b := by
  rw [show (0 : BitVec n) = 0#n from rfl, BitVec.mul_zero, BitVec.add_zero]

theorem sel_val_one (cls : Cls) {t e : BitVec 64} (ht : maskC cls t = t) :
    liftC .Add cls e (liftC .Mul cls (liftC .Sub cls t e) 1) = t := by
  have h1 : lo32 (1 : BitVec 64) = 1 := by decide
  cases cls
  · simp only [liftC, ringOp, lo32_zx32, h1]
    rw [sel_one_gen]; exact ht
  · simp only [liftC, ringOp]
    exact sel_one_gen t e

theorem sel_val_zero (cls : Cls) {t e : BitVec 64} (he : maskC cls e = e) :
    liftC .Add cls e (liftC .Mul cls (liftC .Sub cls t e) 0) = e := by
  have hz : lo32 (0 : BitVec 64) = 0 := by decide
  cases cls
  · simp only [liftC, ringOp, lo32_zx32, hz]
    rw [sel_zero_gen]; exact he
  · simp only [liftC, ringOp]
    exact sel_zero_gen t e

/-- `vg_canon_sel vg cls c t e` is a node of class `cls` whose value is that of `t` when the
`W` value `c` is not 0, else that of `e`. -/
theorem vg_canon_sel_sound {vg : ValGraph} {cls : Cls} {c t e : Std.I32} {p : Std.I32 × ValGraph}
    (h : vg_canon_sel vg cls c t e = ok p) (hd : ValGraphDAG vg) (hvc : Valid vg c)
    (hcc : clsOf vg c = .W) (hvt : Valid vg t) (htc : clsOf vg t = cls) (hve : Valid vg e)
    (hec : clsOf vg e = cls) :
    CanonOut vg p.2 p.1 cls (fun env => if evI vg env c ≠ 0 then evI vg env t else evI vg env e) := by
  have hmt : ∀ env, maskC cls (evI vg env t) = evI vg env t := fun env => by
    have := evI_masked hd env hvt; rwa [htc] at this
  have hme : ∀ env, maskC cls (evI vg env e) = evI vg env e := fun env => by
    have := evI_masked hd env hve; rwa [hec] at this
  have hmc : ∀ env, maskC .W (evI vg env c) = evI vg env c := fun env => by
    have := evI_masked hd env hvc; rwa [hcc] at this
  unfold vg_canon_sel at h
  have hl : vg.nodes.val.length ≤ 2147483647 := by
    obtain ⟨b1, hb1, -⟩ := bind_eq_ok h
    obtain ⟨hb1a, hb1b⟩ := vg_valid_ok hb1
    exact hb1b (hb1a.2 hvc)
  simp only [vg_valid_eq hl, decide_eq_true hvc, decide_eq_true hvt, decide_eq_true hve, bind_ok,
    Bool.not_true, Bool.false_eq_true, ↓reduceIte] at h
  split at h
  · rename_i hte
    subst hte
    cases ok_inj' h
    exact out_refl hd hvt htc (fun env => (ite_self _).symm)
  rename_i hte
  rw [vg_const_eq hl] at h
  simp only [bind_ok] at h
  cases hk : constOf vg c with
  | some x =>
    simp only [hk, Option.map_some, mask_cls_spec, bind_ok] at h
    cases ok_inj' h
    have hcx : ∀ env, evI vg env c = x := fun env => constOf_evI hd env hk
    have hxm : maskC .W x = x := by
      have e0 := hcx ⟨fun _ _ => 0, fun _ _ _ => 0, fun _ _ _ => 0, fun _ => 0⟩
      rw [← e0]; exact hmc _
    simp only [u64_mk_bv]
    split
    · rename_i hne
      have hx0 : x ≠ 0 := fun e => hne (by
        rw [u64_eq]; show maskC .W x = (0#u64 : Std.U64).bv; rw [hxm, e]; rfl)
      exact out_refl hd hvt htc (fun env => by rw [hcx env, if_pos hx0])
    · rename_i hne
      have hx0 : x = 0 := by
        by_contra hc; exact hne (by rw [u64_ne]; simpa [hxm] using hc)
      exact out_refl hd hve hec (fun env => by rw [hcx env, if_neg (by simpa using hx0)])
  | none =>
    simp only [hk, Option.map_none] at h
    obtain ⟨q1, hq1, h⟩ := bind_eq_ok h
    obtain ⟨z, vg1⟩ := q1
    try simp only [uncurry_apply_pair] at h
    obtain ⟨e1, d1, vz, cz, -, valz⟩ := konst_facts hd hq1
    obtain ⟨q2, hq2, h⟩ := bind_eq_ok h
    obtain ⟨nz, vg2⟩ := q2
    try simp only [uncurry_apply_pair] at h
    obtain ⟨e2, d2, vnz, cnz, valnz⟩ := vg_canon_bin_sound hq2 d1 (extends_valid e1 hvc) vz
      (by simp [BinArgOK, isCmp])
    obtain ⟨q3, hq3, h⟩ := bind_eq_ok h
    obtain ⟨m, vg3⟩ := q3
    try simp only [uncurry_apply_pair] at h
    obtain ⟨e3, d3, vm, cm, valm⟩ := vg_use_sound hq3 d2 vnz
    have e13 : vg_extends vg vg3 := vg_extends_trans e1 (vg_extends_trans e2 e3)
    obtain ⟨q4, hq4, h⟩ := bind_eq_ok h
    obtain ⟨dd, vg4⟩ := q4
    try simp only [uncurry_apply_pair] at h
    obtain ⟨e4, d4, vdd, cdd, valdd⟩ := vg_canon_bin_sound hq4 d3 (extends_valid e13 hvt)
      (extends_valid e13 hve)
      (by simp only [BinArgOK, isCmp, isShift, Bool.false_eq_true, ↓reduceIte]
          exact ⟨by rw [extends_clsOf e13 hvt, htc], by rw [extends_clsOf e13 hve, hec]⟩)
    obtain ⟨q5, hq5, h⟩ := bind_eq_ok h
    obtain ⟨pp, vg5⟩ := q5
    try simp only [uncurry_apply_pair] at h
    obtain ⟨e5, d5, vpp, cpp, valpp⟩ := vg_canon_bin_sound hq5 d4 vdd (extends_valid e4 vm)
      (by simp only [BinArgOK, isCmp, isShift, Bool.false_eq_true, ↓reduceIte]
          exact ⟨cdd, by rw [extends_clsOf e4 vm, cm]⟩)
    have e15 : vg_extends vg vg5 := vg_extends_trans e13 (vg_extends_trans e4 e5)
    obtain ⟨q6, hq6, h⟩ := bind_eq_ok h
    obtain ⟨rr, vg6⟩ := q6
    try simp only [uncurry_apply_pair] at h
    cases ok_inj' h
    obtain ⟨e6, d6, vrr, crr, valrr⟩ := vg_canon_bin_sound hq6 d5 (extends_valid e15 hve) vpp
      (by simp only [BinArgOK, isCmp, isShift, Bool.false_eq_true, ↓reduceIte]
          exact ⟨by rw [extends_clsOf e15 hve, hec], cpp⟩)
    refine ⟨vg_extends_trans e15 e6, d6, vrr, crr, fun env => ?_⟩
    -- the value of each step, in `vg`
    have hnz : evI vg2 env nz = b2v (decide (evI vg env c ≠ 0)) := by
      apply valnz env
      simp only [evalBin, extends_evI e1 env hvc, valz, bv_zero, maskC_0, hmc]
    have hb01 : maskC cls (b2v (decide (evI vg env c ≠ 0))) = b2v (decide (evI vg env c ≠ 0)) := by
      unfold b2v; split
      · exact maskC_1 cls
      · exact maskC_0 cls
    have hm : evI vg3 env m = b2v (decide (evI vg env c ≠ 0)) := by
      rw [valm env]; dsimp only; rw [hnz, hb01]
    have hdd : evI vg4 env dd = liftC .Sub cls (evI vg env t) (evI vg env e) := by
      apply valdd env
      rw [extends_evI e13 env hvt, extends_evI e13 env hve, evalBin_ring rfl]
    have hpp : evI vg5 env pp = liftC .Mul cls (liftC .Sub cls (evI vg env t) (evI vg env e))
        (b2v (decide (evI vg env c ≠ 0))) := by
      apply valpp env
      rw [hdd, extends_evI e4 env vm, hm, evalBin_ring rfl]
    rw [valrr env _ (by rw [extends_evI e15 env hve, hpp, evalBin_ring rfl])]
    by_cases hc0 : evI vg env c = 0
    · simp only [hc0, ne_eq, not_true_eq_false, decide_false, b2v, Bool.false_eq_true, ↓reduceIte]
      exact sel_val_zero cls (hme env)
    · simp only [hc0, ne_eq, not_false_eq_true, decide_true, b2v, ↓reduceIte]
      exact sel_val_one cls (hmt env)

end PionProofs.QbeTvP
