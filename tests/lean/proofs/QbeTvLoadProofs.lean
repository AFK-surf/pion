/-
End-to-end soundness of QBE's load-elimination checker (`tools/qbe_tv/src/load.pion`,
`validate_load_fn`) over any `MemCoherentOracle`:

  `validate_load_fn_sound`:
    if `MemCoherentOracle oracle`, `validate_load_fn src tgt = ok true`, and
    `evalFunc src oracle args w0 fuel = some res`, then
    `∃ fuel', evalFunc tgt oracle args w0 fuel' = some res`
    (in fact with the exact same `fuel`).

Existing theorems in `QbeTvProofs.lean` (over any opaque `WorldOracle`) are untouched.
-/
import PionProofs.QbeTvSem
open Aeneas Aeneas.Std Result Pion

set_option maxRecDepth 200000
set_option maxHeartbeats 8000000

namespace PionProofs.QbeTvLoad

open qbe_tv PionProofs.QbeTvP

/-! ## Basic helpers -/

private theorem i32_eq_of_val' {a b : Std.I32} (h : a.val = b.val) : a = b := by
  cases a; cases b; congr 1; apply BitVec.eq_of_toInt_eq; exact h

private theorem i32_beq_eq {a b : Std.I32} : (a == b) = true ↔ a = b := by
  simp [beq_iff_eq]

private theorem i32_bne_eq {a b : Std.I32} : (a != b) = true ↔ a ≠ b := by
  simp [bne_iff_ne]

private theorem u64_beq_eq {a b : Std.U64} : (a == b) = true ↔ a = b := by
  simp [beq_iff_eq]

private theorem i32_toNat_ne {a b : Std.I32} (ha : 0 ≤ a.val) (hb : 0 ≤ b.val) (hne : a ≠ b) :
    a.val.toNat ≠ b.val.toNat := by
  intro h
  apply hne
  apply i32_eq_of_val'
  omega

private theorem i32_to_u64_bv (j : Std.I32) (h0 : 0 ≤ j.val) :
    (Pion.I64.to_uint64 (Pion.I32.to_int64 j)).bv = BitVec.ofNat 64 j.val.toNat := by
  have hj := j.hmax
  simp only [IScalarTy.numBits] at hj
  have hcast : (Pion.I32.to_int64 j).val = j.val := by
    simp only [Pion.I32.to_int64, IScalar.cast, IScalar.val]
    rw [BitVec.toInt_signExtend_of_le (by decide)]
  have hbv : (Pion.I64.to_uint64 (Pion.I32.to_int64 j)).bv = (Pion.I32.to_int64 j).bv := by
    simp only [Pion.I64.to_uint64, IScalar.hcast, UScalar.bv]
    exact BitVec.signExtend_eq _
  rw [hbv]
  apply BitVec.eq_of_toInt_eq
  have h1 : (Pion.I32.to_int64 j).bv.toInt = j.val := hcast
  rw [h1, BitVec.toInt_eq_toNat_of_lt (by rw [BitVec.toNat_ofNat]; omega)]
  rw [BitVec.toNat_ofNat, Nat.mod_eq_of_lt (by omega)]
  omega

private theorem i32_mul8_val (j : Std.I32) (h0 : 0 ≤ j.val) (h8 : j.val < 8) :
    (Pion.I32.mul 8#i32 j).val = 8 * j.val := by
  have h1 : (8#i32 : Std.I32).bv.toInt = 8 := by decide
  have h2 : j.bv.toInt = j.val := rfl
  simp only [Pion.I32.mul, IScalar.val, Std.I32.wrapping_mul_bv_eq]
  rw [BitVec.toInt_mul, h1, h2]
  rw [Int.bmod_eq_of_le (by simp [IScalarTy.numBits]; omega) (by simp [IScalarTy.numBits]; omega)]

private theorem bv255_getLsbD (r : Nat) (hr : r < 8) : (255#64 : BitVec 64).getLsbD r = true := by
  change (BitVec.ofNat 64 (2 ^ 8 - 1)).getLsbD r = true
  rw [BitVec.getLsbD_ofNat, testBit_low]
  simp [hr, show r < 64 by omega]

private theorem bvFFFF_getLsbD (r : Nat) (hr : r < 16) : (0xFFFF#64 : BitVec 64).getLsbD r = true := by
  change (BitVec.ofNat 64 (2 ^ 16 - 1)).getLsbD r = true
  rw [BitVec.getLsbD_ofNat, testBit_low]
  simp [hr, show r < 64 by omega]

private theorem bvFF8_getLsbD (r : Nat) (hr : r < 8) : (0xFF#8 : BitVec 8).getLsbD r = true := by
  change (BitVec.ofNat 8 (2 ^ 8 - 1)).getLsbD r = true
  rw [BitVec.getLsbD_ofNat, testBit_low]
  simp [hr]

/-! ## Byte-level bit-vector lemmas -/

def clsBytesN : Cls → Nat
  | .W => 4
  | .L => 8

theorem cls_bytes_spec (c : Cls) :
    cls_bytes c = ok (match c with | .W => 4#i32 | .L => 8#i32) := by
  cases c <;> rfl

theorem cls_bytes_val (c : Cls) {n : Std.I32} (h : cls_bytes c = ok n) :
    n.val = (clsBytesN c : Int) := by
  cases c <;> simp only [cls_bytes, clsBytesN] at h ⊢ <;> cases ok_inj' h <;> decide

theorem width_bytes_val (w : MemWidth) {n : Std.I32} (h : width_bytes w = ok n) :
    n.val = (widthBytes w : Int) := by
  cases w <;> simp only [width_bytes, widthBytes] at h ⊢ <;> cases ok_inj' h <;> decide

theorem store_read_cls_spec (w : MemWidth) : store_read_cls w = ok (storeCls w) := by
  cases w <;> rfl

theorem eq_of_byteAt_eq {x y : BitVec 64} (h : ∀ j, j < 8 → byteAt x j = byteAt y j) : x = y := by
  apply BitVec.eq_of_getLsbD_eq
  intro i hi
  have hj : i / 8 < 8 := by omega
  have hr : i % 8 < 8 := by omega
  have hb := congrArg (fun b : BitVec 8 => b.getLsbD (i % 8)) (h (i / 8) hj)
  simp only [byteAt, BitVec.getLsbD_setWidth, BitVec.getLsbD_ushiftRight, hr, decide_true,
    Bool.true_and] at hb
  have hmul : 8 * (i / 8) + i % 8 = i := by omega
  rw [hmul] at hb
  exact hb

theorem byteAt_getLsbD (v : BitVec 64) (j r : Nat) (hr : r < 8) :
    (byteAt v j).getLsbD r = v.getLsbD (8 * j + r) := by
  simp [byteAt, BitVec.getLsbD_setWidth, BitVec.getLsbD_ushiftRight, hr]

theorem byteAt_maskC (c : Cls) (v : BitVec 64) (j : Nat) :
    byteAt (maskC c v) j = if j < clsBytesN c then byteAt v j else 0#8 := by
  cases c
  · apply BitVec.eq_of_getLsbD_eq
    intro r hr
    by_cases hj : j < 4
    · simp only [clsBytesN, hj, ↓reduceIte, byteAt_getLsbD _ _ _ hr, maskC, zx32, lo32,
        BitVec.getLsbD_setWidth]
      have : 8 * j + r < 32 := by omega
      have : 8 * j + r < 64 := by omega
      simp [this, ‹8 * j + r < 32›]
    · simp only [clsBytesN, hj, ↓reduceIte, byteAt_getLsbD _ _ _ hr, maskC, zx32, lo32,
        BitVec.getLsbD_setWidth, BitVec.getLsbD_zero]
      have : ¬ (8 * j + r < 32) := by omega
      simp [this]
  · by_cases hj : j < 8
    · simp [clsBytesN, hj, maskC]
    · apply BitVec.eq_of_getLsbD_eq
      intro r hr
      simp only [clsBytesN, hj, ↓reduceIte, byteAt_getLsbD _ _ _ hr, maskC, BitVec.getLsbD_zero]
      exact BitVec.getLsbD_of_ge v (8 * j + r) (by omega)

theorem byteAt_extU (n : Nat) (hn : n ≤ 8) (v : BitVec 64) (j : Nat) :
    byteAt (extU (8 * n) v) j = if j < n then byteAt v j else 0#8 := by
  apply BitVec.eq_of_getLsbD_eq
  intro r hr
  by_cases hj : j < n
  · simp only [hj, ↓reduceIte, byteAt_getLsbD _ _ _ hr, extU, BitVec.getLsbD_setWidth]
    have h1 : 8 * j + r < 8 * n := by omega
    have h2 : 8 * j + r < 64 := by omega
    simp [h1, h2]
  · simp only [hj, ↓reduceIte, byteAt_getLsbD _ _ _ hr, extU, BitVec.getLsbD_setWidth,
      BitVec.getLsbD_zero]
    have h1 : ¬ (8 * j + r < 8 * n) := by omega
    simp [h1]

theorem signFill_getLsbD (b : BitVec 8) (r : Nat) (hr : r < 8) :
    (signFill b).getLsbD r = b.getLsbD 7 := by
  unfold signFill
  have hmsb : b.msb = b.getLsbD 7 := by simp [BitVec.msb_eq_getLsbD_last]
  rw [hmsb]
  cases b.getLsbD 7
  · simp
  · simp [bvFF8_getLsbD r hr]

theorem signFill_idem (b : BitVec 8) : signFill (signFill b) = signFill b := by
  apply BitVec.eq_of_getLsbD_eq
  intro r hr
  rw [signFill_getLsbD _ _ hr, signFill_getLsbD _ _ (by omega), signFill_getLsbD _ _ hr]

theorem byteAt_extS (n : Nat) (hn1 : 1 ≤ n) (hn : n ≤ 8) (v : BitVec 64) (j : Nat) (hj8 : j < 8) :
    byteAt (extS (8 * n) v) j = if j < n then byteAt v j else signFill (byteAt v (n - 1)) := by
  apply BitVec.eq_of_getLsbD_eq
  intro r hr
  have hlt64 : 8 * j + r < 64 := by omega
  by_cases hj : j < n
  · simp only [hj, ↓reduceIte, byteAt_getLsbD _ _ _ hr, extS, BitVec.getLsbD_signExtend,
      BitVec.getLsbD_setWidth]
    have h1 : 8 * j + r < 8 * n := by omega
    simp [h1, hlt64]
  · simp only [hj, ↓reduceIte, byteAt_getLsbD _ _ _ hr, signFill_getLsbD _ _ hr, extS,
      BitVec.getLsbD_signExtend]
    have h1 : ¬ (8 * j + r < 8 * n) := by omega
    have hpos : 8 * n - 1 < 8 * n := by omega
    have hidx : 8 * n - 1 = 8 * (n - 1) + 7 := by omega
    simp only [hlt64, decide_true, Bool.true_and, h1, ↓reduceIte]
    rw [BitVec.msb_eq_getLsbD_last, BitVec.getLsbD_setWidth, byteAt_getLsbD v (n - 1) 7 (by omega), hidx]
    simp [show 8 * (n - 1) + 7 < 8 * n by omega]

private theorem byteAt_extU8 (v : BitVec 64) (j : Nat) :
    byteAt (extU 8 v) j = if j < 1 then byteAt v j else 0#8 := byteAt_extU 1 (by omega) v j
private theorem byteAt_extU16 (v : BitVec 64) (j : Nat) :
    byteAt (extU 16 v) j = if j < 2 then byteAt v j else 0#8 := byteAt_extU 2 (by omega) v j
private theorem byteAt_extU32 (v : BitVec 64) (j : Nat) :
    byteAt (extU 32 v) j = if j < 4 then byteAt v j else 0#8 := byteAt_extU 4 (by omega) v j
private theorem byteAt_extS8 (v : BitVec 64) (j : Nat) (hj8 : j < 8) :
    byteAt (extS 8 v) j = if j < 1 then byteAt v j else signFill (byteAt v 0) := byteAt_extS 1 (by omega) (by omega) v j hj8
private theorem byteAt_extS16 (v : BitVec 64) (j : Nat) (hj8 : j < 8) :
    byteAt (extS 16 v) j = if j < 2 then byteAt v j else signFill (byteAt v 1) := byteAt_extS 2 (by omega) (by omega) v j hj8
private theorem byteAt_extS32 (v : BitVec 64) (j : Nat) (hj8 : j < 8) :
    byteAt (extS 32 v) j = if j < 4 then byteAt v j else signFill (byteAt v 3) := byteAt_extS 4 (by omega) (by omega) v j hj8

theorem byteAt_and (x y : BitVec 64) (j : Nat) :
    byteAt (x &&& y) j = byteAt x j &&& byteAt y j := by
  apply BitVec.eq_of_getLsbD_eq
  intro r hr
  simp [byteAt_getLsbD _ _ _ hr]

theorem byteAt_or (x y : BitVec 64) (j : Nat) :
    byteAt (x ||| y) j = byteAt x j ||| byteAt y j := by
  apply BitVec.eq_of_getLsbD_eq
  intro r hr
  simp [byteAt_getLsbD _ _ _ hr]

theorem byteAt_shr (x : BitVec 64) (m j : Nat) :
    byteAt (x >>> (8 * m)) j = if j + m < 8 then byteAt x (j + m) else 0#8 := by
  apply BitVec.eq_of_getLsbD_eq
  intro r hr
  by_cases h : j + m < 8
  · simp only [h, ↓reduceIte, byteAt_getLsbD _ _ _ hr, BitVec.getLsbD_ushiftRight]
    have hmul : 8 * m + (8 * j + r) = 8 * (j + m) + r := by omega
    rw [hmul]
  · simp only [h, ↓reduceIte, byteAt_getLsbD _ _ _ hr, BitVec.getLsbD_ushiftRight, BitVec.getLsbD_zero]
    exact BitVec.getLsbD_of_ge x _ (by omega)

theorem byteAt_shl (x : BitVec 64) (m j : Nat) (hj8 : j < 8) :
    byteAt (x <<< (8 * m)) j = if j < m then 0#8 else byteAt x (j - m) := by
  apply BitVec.eq_of_getLsbD_eq
  intro r hr
  by_cases h : j < m
  · simp only [h, ↓reduceIte, byteAt_getLsbD _ _ _ hr, BitVec.getLsbD_shiftLeft, BitVec.getLsbD_zero]
    have : ¬ (8 * m ≤ 8 * j + r) := by omega
    simp [this]
  · simp only [h, ↓reduceIte, byteAt_getLsbD _ _ _ hr, BitVec.getLsbD_shiftLeft]
    have h1 : 8 * j + r < 64 := by omega
    have h2 : 8 * m ≤ 8 * j + r := by omega
    have h3 : 8 * j + r - 8 * m = 8 * (j - m) + r := by omega
    simp [h1, h2, h3]

theorem byteAt_maskWidth (w : MemWidth) (v : BitVec 64) (j : Nat) (hj : j < widthBytes w) :
    byteAt (maskWidth w v) j = byteAt v j := by
  cases w
  · have : j = 0 := by simp [widthBytes] at hj; omega
    subst this
    apply BitVec.eq_of_getLsbD_eq; intro r hr
    simp only [maskWidth, byteAt_getLsbD _ _ _ hr, BitVec.getLsbD_and, Nat.mul_zero, Nat.zero_add]
    rw [bv255_getLsbD r hr, Bool.and_true]
  · simp only [widthBytes] at hj
    apply BitVec.eq_of_getLsbD_eq; intro r hr
    simp only [maskWidth, byteAt_getLsbD _ _ _ hr, BitVec.getLsbD_and]
    rw [bvFFFF_getLsbD (8 * j + r) (by omega), Bool.and_true]
  · simp only [widthBytes] at hj
    apply BitVec.eq_of_getLsbD_eq; intro r hr
    simp only [maskWidth, byteAt_getLsbD _ _ _ hr, BitVec.getLsbD_and]
    have h32 : (0xFFFFFFFF#64 : BitVec 64).getLsbD (8 * j + r) = true := by
      change (BitVec.ofNat 64 (2 ^ 32 - 1)).getLsbD (8 * j + r) = true
      rw [BitVec.getLsbD_ofNat, testBit_low]
      simp [show 8 * j + r < 32 by omega, show 8 * j + r < 64 by omega]
    rw [h32, Bool.and_true]
  · rfl

/-! ## Symbolic bytes, keys and fact invariants -/

def evalKey {W : Type} (o : WorldOracle W) (sr : Nat → BitVec 64) (k : LKey) : BitVec 64 :=
  if k.kind = 0#i32 then sr k.id.val.toNat + k.off.bv
  else if k.kind = 1#i32 then o.symAddr k.id + k.off.bv
  else k.off.bv

def evalSByte (sr : Nat → BitVec 64) : SByte → Option (BitVec 8)
  | .K x => some (x.bv.setWidth 8)
  | .B t j => some (byteAt (sr t.val.toNat) j.val.toNat)
  | .S t j => some (signFill (byteAt (sr t.val.toNat) j.val.toNat))
  | .U => none

def SByteWf : SByte → Prop
  | .B t _ => 0 ≤ t.val
  | .S t _ => 0 ≤ t.val
  | _ => True

def FactHolds {W : Type} (o : WorldOracle W) (rb : W → BitVec 64 → Option (BitVec 8))
    (sr tr : Nat → BitVec 64) (w : W) : LFact → Prop
  | .Mem kind id off b =>
      (kind = 0#i32 → 0 ≤ id.val) ∧ SByteWf b ∧
      ∀ bv, evalSByte sr b = some bv → rb w (evalKey o sr ⟨kind, id, off⟩) = some bv
  | .Adr t kind id off =>
      0 ≤ t.val ∧ (kind = 0#i32 → 0 ≤ id.val) ∧
      sr t.val.toNat = evalKey o sr ⟨kind, id, off⟩
  | .Fr t j b =>
      0 ≤ t.val ∧ SByteWf b ∧
      ∀ bv, evalSByte sr b = some bv → byteAt (tr t.val.toNat) j.val.toNat = bv

def FactsHold {W : Type} (o : WorldOracle W) (rb : W → BitVec 64 → Option (BitVec 8))
    (sr tr : Nat → BitVec 64) (w : W) (fs : List LFact) : Prop :=
  ∀ f ∈ fs, FactHolds o rb sr tr w f

def RegsMatch (k : Std.I32) (sr tr : Nat → BitVec 64) : Prop :=
  ∀ t : Nat, t < k.val.toNat → tr t = sr t

def AtomOK (k : Std.I32) : Atom → Prop
  | .Temp t => 0 ≤ t.val ∧ t.val < k.val
  | _ => True

def InstAtomsOK (k : Std.I32) : Inst → Prop
  | .Par _ _ _ => True
  | .Un _ _ _ a => AtomOK k a
  | .Bin _ _ _ a b => AtomOK k a ∧ AtomOK k b
  | .Load _ _ _ _ a => AtomOK k a
  | .Store _ v a => AtomOK k v ∧ AtomOK k a
  | .Call _ _ _ c args => AtomOK k c ∧ ∀ ca ∈ args.val, AtomOK k ca.arg
  | .Alloc _ _ _ => True
  | .Sel _ _ c t e => AtomOK k c ∧ AtomOK k t ∧ AtomOK k e

def TermAtomsOK (k : Std.I32) : Term → Prop
  | .Jmp _ => True
  | .Jnz a _ _ => AtomOK k a
  | .Ret _ _ a => AtomOK k a
  | .Hlt => True

def DstOK' (k : Std.I32) : Inst → Prop
  | .Par d _ _ | .Un d _ _ _ | .Bin d _ _ _ _ | .Load d _ _ _ _ | .Alloc d _ _ | .Sel d _ _ _ _ =>
      0 ≤ d.val ∧ d.val < k.val
  | .Store _ _ _ => True
  | .Call d _ h _ _ => h = true → 0 ≤ d.val ∧ d.val < k.val

structure LoadWF (f : Func) : Prop where
  nt_nonneg : 0 ≤ f.ntemps.val
  len_pos : 0 < f.blocks.val.length
  len_le : f.blocks.val.length ≤ 2147483647
  entry_nophi : ∀ (B : Block), f.blocks.val[0]? = some B → B.phis.val = []
  phi_dsts : ∀ (b : Nat) (B : Block), f.blocks.val[b]? = some B → ∀ (p : Phi), p ∈ B.phis.val → 0 ≤ p.dst.val ∧ p.dst.val < f.ntemps.val
  phi_atoms : ∀ (b : Nat) (B : Block), f.blocks.val[b]? = some B → ∀ (p : Phi), p ∈ B.phis.val → ∀ (arm : PhiArm), arm ∈ p.arms.val → AtomOK f.ntemps arm.value
  inst_dsts : ∀ (b : Nat) (B : Block), f.blocks.val[b]? = some B → ∀ (inst : Inst), inst ∈ B.insts.val → DstOK' f.ntemps inst
  inst_atoms : ∀ (b : Nat) (B : Block), f.blocks.val[b]? = some B → ∀ (inst : Inst), inst ∈ B.insts.val → InstAtomsOK f.ntemps inst
  term_atoms : ∀ (b : Nat) (B : Block), f.blocks.val[b]? = some B → TermAtomsOK f.ntemps B.term

/-! ## `SByte` operator specs -/

theorem sb_same_spec (sr : Nat → BitVec 64) {a b : SByte} (h : sb_same a b = ok true) :
    ∃ bv, evalSByte sr a = some bv ∧ evalSByte sr b = some bv := by
  cases a <;> cases b <;> simp only [sb_same] at h
  · rename_i x y
    have he := ok_inj' h
    rw [u64_beq_eq] at he
    have hbv : x.bv &&& 255#64 = y.bv &&& 255#64 := congrArg (·.bv) he
    have h8 : ∀ z : BitVec 64, (z &&& 255#64).setWidth 8 = z.setWidth 8 := by
      intro z; apply BitVec.eq_of_getLsbD_eq; intro r hr
      simp only [BitVec.getLsbD_setWidth, BitVec.getLsbD_and, hr, decide_true, Bool.true_and]
      rw [bv255_getLsbD r hr, Bool.and_true]
    refine ⟨x.bv.setWidth 8, rfl, ?_⟩
    simp only [evalSByte, Option.some.injEq]
    rw [← h8 y.bv, ← hbv, h8 x.bv]
  · cases ok_inj' h
  · cases ok_inj' h
  · cases ok_inj' h
  · cases ok_inj' h
  · have he := ok_inj' h
    simp only [Bool.and_eq_true, i32_beq_eq] at he
    obtain ⟨rfl, rfl⟩ := he
    exact ⟨_, rfl, rfl⟩
  · cases ok_inj' h
  · cases ok_inj' h
  · cases ok_inj' h
  · cases ok_inj' h
  · have he := ok_inj' h
    simp only [Bool.and_eq_true, i32_beq_eq] at he
    obtain ⟨rfl, rfl⟩ := he
    exact ⟨_, rfl, rfl⟩
  · cases ok_inj' h
  · cases ok_inj' h
  · cases ok_inj' h
  · cases ok_inj' h
  · cases ok_inj' h

theorem sb_fill_spec (sr : Nat → BitVec 64) (b : SByte) {r : SByte} (h : sb_fill b = ok r) :
    ∀ bv, evalSByte sr r = some bv → ∃ bv0, evalSByte sr b = some bv0 ∧ bv = signFill bv0 := by
  cases b with
  | K x =>
    simp only [sb_fill] at h
    cases ok_inj' h
    intro bv hbv
    refine ⟨x.bv.setWidth 8, rfl, ?_⟩
    have hmsb : (x.bv.setWidth 8).msb = decide ((x.bv &&& 128#64) ≠ 0) := by
      rw [BitVec.msb_eq_getLsbD_last]
      simp only [BitVec.getLsbD_setWidth, show (7 : Nat) < 8 by omega, decide_true, Bool.true_and]
      by_cases hb : x.bv.getLsbD 7 = true
      · have hne : x.bv &&& 128#64 ≠ 0 := by
          intro h0
          have h128 : (128#64 : BitVec 64).getLsbD 7 = true := by decide
          have := congrArg (fun z : BitVec 64 => z.getLsbD 7) h0
          simp only [BitVec.getLsbD_and, BitVec.getLsbD_zero, hb, h128] at this
          cases this
        simp only [hb, hne, ne_eq, not_false_eq_true, decide_true]
      · have hbf : x.bv.getLsbD 7 = false := by cases hq : x.bv.getLsbD 7 <;> simp_all
        have heq : x.bv &&& 128#64 = 0 := by
          apply BitVec.eq_of_getLsbD_eq; intro i hi
          simp only [BitVec.getLsbD_and, BitVec.getLsbD_zero]
          by_cases h7 : i = 7
          · subst h7; simpa [BitVec.getLsbD_eq_getElem] using hbf
          · have h128 : (128#64 : BitVec 64).getLsbD i = false := by
              change (BitVec.ofNat 64 (2 ^ 7)).getLsbD i = false
              rw [BitVec.getLsbD_ofNat, Nat.testBit_two_pow]
              have hne : decide (7 = i) = false := by simp [Ne.symm h7]
              rw [hne, Bool.and_false]
            simp [h128]
        simp only [hbf, heq, ne_eq, not_true_eq_false, decide_false]
    unfold signFill
    rw [hmsb]
    split at hbv
    · rename_i hne
      have hne' : x.bv &&& 128#64 ≠ 0 := by
        simp only [bne_iff_ne, ne_eq] at hne
        exact u64_ne.1 hne
      simp only [evalSByte, Option.some.injEq] at hbv
      simp only [hne', ne_eq, not_false_eq_true, decide_true, ↓reduceIte]
      rw [← hbv]; rfl
    · rename_i heq
      have heq' : ¬ (x.bv &&& 128#64 ≠ 0) := by
        simp only [bne_iff_ne, ne_eq, not_not] at heq
        intro hc; exact hc (congrArg (·.bv) heq)
      simp only [evalSByte, Option.some.injEq] at hbv
      simp only [heq', ne_eq, not_true_eq_false, decide_false, Bool.false_eq_true, ↓reduceIte]
      rw [← hbv]; rfl
  | B t j =>
    simp only [sb_fill] at h; cases ok_inj' h
    intro bv hbv; simp only [evalSByte, Option.some.injEq] at hbv
    exact ⟨_, rfl, hbv.symm⟩
  | S t j =>
    simp only [sb_fill] at h; cases ok_inj' h
    intro bv hbv; simp only [evalSByte, Option.some.injEq] at hbv
    exact ⟨_, rfl, by rw [← hbv, signFill_idem]⟩
  | U =>
    simp only [sb_fill] at h; cases ok_inj' h
    intro bv hbv; cases hbv

theorem sb_fill_wf {b r : SByte} (h : sb_fill b = ok r) (hw : SByteWf b) : SByteWf r := by
  cases b <;> simp only [sb_fill] at h <;> cases ok_inj' h <;> try exact hw
  · split <;> trivial

theorem sb_and_spec (sr : Nat → BitVec 64) {a b r : SByte} (h : sb_and a b = ok r)
    {va vb : BitVec 8}
    (ha : ∀ bv, evalSByte sr a = some bv → va = bv)
    (hb : ∀ bv, evalSByte sr b = some bv → vb = bv) :
    ∀ bv, evalSByte sr r = some bv → va &&& vb = bv := by
  have hlow : ∀ x : BitVec 64, (x &&& 255#64).setWidth 8 = x.setWidth 8 := by
    intro x; apply BitVec.eq_of_getLsbD_eq; intro i hi
    simp only [BitVec.getLsbD_setWidth, BitVec.getLsbD_and, hi, decide_true, Bool.true_and]
    have : (255#64 : BitVec 64).getLsbD i = true := bv255_getLsbD i hi
    simp [this]
  have hzero : ∀ x : Std.U64, Pion.U64.band x 255#u64 = 0#u64 → x.bv.setWidth 8 = 0#8 := by
    intro x hx
    have h1 : (x.bv &&& 255#64).setWidth 8 = 0#8 := congrArg (fun u : Std.U64 => u.bv.setWidth 8) hx
    rwa [hlow] at h1
  have hff : ∀ x : Std.U64, Pion.U64.band x 255#u64 = 255#u64 → x.bv.setWidth 8 = 0xFF#8 := by
    intro x hx
    have h1 : (x.bv &&& 255#64).setWidth 8 = 0xFF#8 := congrArg (fun u : Std.U64 => u.bv.setWidth 8) hx
    rwa [hlow] at h1
  cases a with
  | K x =>
    have hva : va = x.bv.setWidth 8 := ha _ rfl
    simp only [sb_and] at h
    split at h
    · rename_i hx0
      cases ok_inj' h
      intro bv hbv; simp only [evalSByte, Option.some.injEq] at hbv
      rw [hva, hzero x hx0]; simpa using hbv
    · cases b with
      | K y =>
        have hvb : vb = y.bv.setWidth 8 := hb _ rfl
        cases ok_inj' h
        intro bv hbv; simp only [evalSByte, Option.some.injEq] at hbv
        rw [← hbv, hva, hvb]
        change x.bv.setWidth 8 &&& y.bv.setWidth 8 = (((x.bv &&& 255#64) &&& y.bv) &&& 255#64).setWidth 8
        rw [hlow, BitVec.setWidth_and, hlow]
      | B _ _ | S _ _ | U =>
        cases ok_inj' h
        split
        · rename_i hxff
          intro bv hbv
          rw [hva, hff x hxff, hb bv hbv]
          apply BitVec.eq_of_getLsbD_eq; intro i hi
          have : (0xFF#8 : BitVec 8).getLsbD i = true := bvFF8_getLsbD i hi
          simp [this]
        · intro bv hbv; cases hbv
  | B _ _ | S _ _ | U =>
    simp only [sb_and] at h
    cases b with
    | K y =>
      have hvb : vb = y.bv.setWidth 8 := hb _ rfl
      cases ok_inj' h
      split
      · rename_i hy0
        intro bv hbv; simp only [evalSByte, Option.some.injEq] at hbv
        rw [hvb, hzero y hy0]; simpa using hbv
      · split
        · rename_i hyff
          intro bv hbv
          rw [hvb, hff y hyff, ha bv hbv]
          apply BitVec.eq_of_getLsbD_eq; intro i hi
          have : (0xFF#8 : BitVec 8).getLsbD i = true := bvFF8_getLsbD i hi
          simp [this]
        · intro bv hbv; cases hbv
    | B _ _ | S _ _ | U =>
      cases ok_inj' h
      intro bv hbv; cases hbv

theorem sb_and_wf {a b r : SByte} (h : sb_and a b = ok r) (ha : SByteWf a) (hb : SByteWf b) :
    SByteWf r := by
  cases a <;> cases b <;> simp only [sb_and] at h <;> (try split at h) <;> cases ok_inj' h <;>
    (repeat split) <;> first | trivial | exact ha | exact hb

theorem sb_or_spec (sr : Nat → BitVec 64) {a b r : SByte} (h : sb_or a b = ok r)
    {va vb : BitVec 8}
    (ha : ∀ bv, evalSByte sr a = some bv → va = bv)
    (hb : ∀ bv, evalSByte sr b = some bv → vb = bv) :
    ∀ bv, evalSByte sr r = some bv → va ||| vb = bv := by
  have hlow : ∀ x : BitVec 64, (x &&& 255#64).setWidth 8 = x.setWidth 8 := by
    intro x; apply BitVec.eq_of_getLsbD_eq; intro i hi
    simp only [BitVec.getLsbD_setWidth, BitVec.getLsbD_and, hi, decide_true, Bool.true_and]
    have : (255#64 : BitVec 64).getLsbD i = true := bv255_getLsbD i hi
    simp [this]
  have hzero : ∀ x : Std.U64, Pion.U64.band x 255#u64 = 0#u64 → x.bv.setWidth 8 = 0#8 := by
    intro x hx
    have h1 : (x.bv &&& 255#64).setWidth 8 = 0#8 := congrArg (fun u : Std.U64 => u.bv.setWidth 8) hx
    rwa [hlow] at h1
  cases a with
  | K x =>
    have hva : va = x.bv.setWidth 8 := ha _ rfl
    simp only [sb_or] at h
    cases b with
    | K y =>
      have hvb : vb = y.bv.setWidth 8 := hb _ rfl
      cases ok_inj' h
      intro bv hbv; simp only [evalSByte, Option.some.injEq] at hbv
      rw [← hbv, hva, hvb]
      change x.bv.setWidth 8 ||| y.bv.setWidth 8 = ((x.bv &&& 255#64) ||| (y.bv &&& 255#64)).setWidth 8
      rw [BitVec.setWidth_or, hlow, hlow]
    | B _ _ | S _ _ | U =>
      cases ok_inj' h
      split
      · rename_i hx0
        intro bv hbv
        rw [hva, hzero x hx0, hb bv hbv]
        simp
      · intro bv hbv; cases hbv
  | B _ _ | S _ _ | U =>
    simp only [sb_or] at h
    cases b with
    | K y =>
      have hvb : vb = y.bv.setWidth 8 := hb _ rfl
      cases ok_inj' h
      split
      · rename_i hy0
        intro bv hbv
        rw [hvb, hzero y hy0, ha bv hbv]
        simp
      · intro bv hbv; cases hbv
    | B _ _ | S _ _ | U =>
      cases ok_inj' h
      intro bv hbv; cases hbv

theorem sb_or_wf {a b r : SByte} (h : sb_or a b = ok r) (ha : SByteWf a) (hb : SByteWf b) :
    SByteWf r := by
  cases a <;> cases b <;> simp only [sb_or] at h <;> cases ok_inj' h <;>
    (repeat split) <;> first | trivial | exact ha | exact hb

theorem sb_mentions_false {b : SByte} {d : Std.I32} (h : sb_mentions b d = ok false)
    (hw : SByteWf b) (hd : 0 ≤ d.val) (sr : Nat → BitVec 64) (v : BitVec 64) :
    evalSByte (setReg sr d v) b = evalSByte sr b := by
  cases b with
  | K _ => rfl
  | U => rfl
  | B t j =>
    simp only [sb_mentions] at h
    have hne : t ≠ d := by
      have := ok_inj' h; intro e; subst e; simp at this
    simp only [evalSByte, setReg, i32_toNat_ne hw hd hne, ↓reduceIte]
  | S t j =>
    simp only [sb_mentions] at h
    have hne : t ≠ d := by
      have := ok_inj' h; intro e; subst e; simp at this
    simp only [evalSByte, setReg, i32_toNat_ne hw hd hne, ↓reduceIte]

/-! ## Lookup loops: `find_fr`, `find_mem`, `resolve` -/

theorem find_fr_spec {W : Type} {o : WorldOracle W} {rb : W → BitVec 64 → Option (BitVec 8)}
    {sr tr : Nat → BitVec 64} {w : W} {fs : Pion.Array LFact} {t j : Std.I32} {r : SByte}
    (hfs : FactsHold o rb sr tr w fs.val) (h : find_fr fs t j = ok r) :
    SByteWf r ∧ ∀ bv, evalSByte sr r = some bv → byteAt (tr t.val.toNat) j.val.toNat = bv := by
  unfold find_fr at h
  obtain ⟨len, hlen, h⟩ := bind_eq_ok h
  obtain ⟨s, hs, h⟩ := bind_eq_ok h
  have key := loop_ok_inv (fun i => find_fr_loop0.body len fs t j i)
    (fun _ => True)
    (fun s => match s with
      | .inl r => SByteWf r ∧ ∀ bv, evalSByte sr r = some bv → byteAt (tr t.val.toNat) j.val.toNat = bv
      | .inr _ => True)
    (by
      intro i c _ hc
      unfold find_fr_loop0.body at hc
      split at hc
      · obtain ⟨f, hf, hc⟩ := bind_eq_ok hc
        obtain ⟨_, hil, hfv⟩ := arr_get_ok hf
        have hmem : f ∈ fs.val := by rw [← hfv]; exact List.getElem_mem hil
        have hfh := hfs f hmem
        obtain ⟨s1, hs1, hc⟩ := bind_eq_ok hc
        cases s1 with
        | inl r1 =>
          cases ok_inj' hc
          cases f with
          | Fr t2 j2 b =>
            simp only at hs1
            split at hs1
            · rename_i heq
              cases ok_inj' hs1
              simp only [Bool.and_eq_true, i32_beq_eq] at heq
              obtain ⟨rfl, rfl⟩ := heq
              exact ⟨hfh.2.1, hfh.2.2⟩
            · cases ok_inj' hs1
          | _ => simp only at hs1; cases ok_inj' hs1
        | inr _ => cases ok_inj' hc; trivial
      · cases ok_inj' hc; trivial) 0#i32 s hs trivial
  cases s with
  | inl r1 => cases ok_inj' h; exact key
  | inr _ => cases ok_inj' h; exact ⟨trivial, fun _ hbv => by cases hbv⟩

theorem find_mem_spec {W : Type} {o : WorldOracle W} {rb : W → BitVec 64 → Option (BitVec 8)}
    {sr tr : Nat → BitVec 64} {w : W} {fs : Pion.Array LFact} {kind id : Std.I32} {off : Std.U64}
    {r : SByte} (hfs : FactsHold o rb sr tr w fs.val) (h : find_mem fs kind id off = ok r) :
    SByteWf r ∧ ∀ bv, evalSByte sr r = some bv → rb w (evalKey o sr ⟨kind, id, off⟩) = some bv := by
  unfold find_mem at h
  obtain ⟨len, hlen, h⟩ := bind_eq_ok h
  obtain ⟨s, hs, h⟩ := bind_eq_ok h
  have key := loop_ok_inv (fun i => find_mem_loop0.body len fs kind id off i)
    (fun _ => True)
    (fun s => match s with
      | .inl r => SByteWf r ∧ ∀ bv, evalSByte sr r = some bv → rb w (evalKey o sr ⟨kind, id, off⟩) = some bv
      | .inr _ => True)
    (by
      intro i c _ hc
      unfold find_mem_loop0.body at hc
      split at hc
      · obtain ⟨f, hf, hc⟩ := bind_eq_ok hc
        obtain ⟨_, hil, hfv⟩ := arr_get_ok hf
        have hmem : f ∈ fs.val := by rw [← hfv]; exact List.getElem_mem hil
        have hfh := hfs f hmem
        obtain ⟨s1, hs1, hc⟩ := bind_eq_ok hc
        cases s1 with
        | inl r1 =>
          cases ok_inj' hc
          cases f with
          | Mem k2 i2 o2 b =>
            simp only at hs1
            split at hs1
            · rename_i heq
              cases ok_inj' hs1
              simp only [Bool.and_eq_true, i32_beq_eq, u64_beq_eq] at heq
              obtain ⟨⟨rfl, rfl⟩, rfl⟩ := heq
              exact ⟨hfh.2.1, hfh.2.2⟩
            · cases ok_inj' hs1
          | _ => simp only at hs1; cases ok_inj' hs1
        | inr _ => cases ok_inj' hc; trivial
      · cases ok_inj' hc; trivial) 0#i32 s hs trivial
  cases s with
  | inl r1 => cases ok_inj' h; exact key
  | inr _ => cases ok_inj' h; exact ⟨trivial, fun _ hbv => by cases hbv⟩

theorem resolve_spec {W : Type} {o : WorldOracle W} {rb : W → BitVec 64 → Option (BitVec 8)}
    {sr tr : Nat → BitVec 64} {w : W} {fs : Pion.Array LFact} {k : Std.I32} {a : Atom} {key : LKey}
    (hfs : FactsHold o rb sr tr w fs.val) (ha : AtomOK k a) (h : resolve fs a = ok key) :
    (key.kind = 0#i32 → 0 ≤ key.id.val) ∧ evalKey o sr key = atomVal o sr .L a := by
  cases a with
  | Temp t =>
    simp only [resolve] at h
    obtain ⟨len, hlen, h⟩ := bind_eq_ok h
    obtain ⟨s, hs, h⟩ := bind_eq_ok h
    have key_l := loop_ok_inv (fun i => resolve_loop0.body len fs t i)
      (fun _ => True)
      (fun s => match s with
        | .inl key => (key.kind = 0#i32 → 0 ≤ key.id.val) ∧ evalKey o sr key = sr t.val.toNat
        | .inr _ => True)
      (by
        intro i c _ hc
        unfold resolve_loop0.body at hc
        split at hc
        · obtain ⟨f, hf, hc⟩ := bind_eq_ok hc
          obtain ⟨_, hil, hfv⟩ := arr_get_ok hf
          have hmem : f ∈ fs.val := by rw [← hfv]; exact List.getElem_mem hil
          have hfh := hfs f hmem
          obtain ⟨s1, hs1, hc⟩ := bind_eq_ok hc
          cases s1 with
          | inl r1 =>
            cases ok_inj' hc
            cases f with
            | Adr t2 kind id off =>
              simp only at hs1
              split at hs1
              · rename_i heq
                cases ok_inj' hs1
                subst heq
                exact ⟨hfh.2.1, hfh.2.2.symm⟩
              · cases ok_inj' hs1
            | _ => simp only at hs1; cases ok_inj' hs1
          | inr _ => cases ok_inj' hc; trivial
        · cases ok_inj' hc; trivial) 0#i32 s hs trivial
    cases s with
    | inl key1 =>
      cases ok_inj' h
      exact ⟨key_l.1, by simpa [atomVal, maskC, atomRaw] using key_l.2⟩
    | inr _ =>
      cases ok_inj' h
      exact ⟨fun _ => ha.1, by simp [evalKey, atomVal, maskC, atomRaw]⟩
  | Sym s off =>
    simp only [resolve] at h; cases ok_inj' h
    exact ⟨(fun hc => by cases hc), by simp [evalKey, atomVal, maskC, atomRaw]⟩
  | Const c =>
    simp only [resolve] at h; cases ok_inj' h
    exact ⟨(fun hc => by cases hc), by simp [evalKey, atomVal, maskC, atomRaw]⟩

/-! ## `atom_byte`, `src_atom_byte`, `un_byte`, `bin_byte`, `inst_byte`, `load_byte` -/

theorem src_atom_byte_spec {W : Type} {o : WorldOracle W} {sr : Nat → BitVec 64}
    {k : Std.I32} {c : Cls} {a : Atom} {j : Std.I32} {r : SByte}
    (ha : AtomOK k a) (hj0 : 0 ≤ j.val) (hj8 : j.val < 8)
    (h : src_atom_byte c a j = ok r) :
    SByteWf r ∧ ∀ bv, evalSByte sr r = some bv → byteAt (atomVal o sr c a) j.val.toNat = bv := by
  unfold src_atom_byte at h
  obtain ⟨oob, hoob, h⟩ := bind_eq_ok h
  have hoob_iff : oob = true ↔ j.val.toNat ≥ clsBytesN c := by
    split at hoob
    · rename_i hlt; have : j.val < 0 := hlt; omega
    · obtain ⟨cb, hcb, hoob⟩ := bind_eq_ok hoob
      have hcbv := cls_bytes_val c hcb
      rw [← ok_inj' hoob]
      simp only [decide_eq_true_eq, ge_iff_le, i32_le_iff, hcbv]
      omega
  split at h
  · rename_i ht
    cases ok_inj' h
    have hge : j.val.toNat ≥ clsBytesN c := hoob_iff.1 ht
    refine ⟨trivial, fun bv hbv => ?_⟩
    simp only [evalSByte, Option.some.injEq] at hbv
    rw [← hbv, atomVal, byteAt_maskC]
    have hnot : ¬ (j.val.toNat < clsBytesN c) := by omega
    simp [hnot]
  · rename_i hf
    have hlt : j.val.toNat < clsBytesN c := by
      by_contra hc; exact hf (hoob_iff.2 (by omega))
    cases a with
    | Temp t =>
      cases ok_inj' h
      refine ⟨ha.1, fun bv hbv => ?_⟩
      simp only [evalSByte, Option.some.injEq] at hbv
      rw [← hbv, atomVal, byteAt_maskC, if_pos hlt, atomRaw]
    | Const x =>
      obtain ⟨sh, hsh, h⟩ := bind_eq_ok h
      cases ok_inj' h
      have h8j : (Pion.I32.mul 8#i32 j).val = 8 * j.val := i32_mul8_val j hj0 hj8
      simp only [Pion.U64.shr_i32, h8j] at hsh
      have hrange : (0 : Int) ≤ 8 * j.val ∧ 8 * j.val < 64 := by omega
      simp only [hrange.1, hrange.2, and_self, ↓reduceIte] at hsh
      cases ok_inj' hsh
      refine ⟨trivial, fun bv hbv => ?_⟩
      simp only [evalSByte, Option.some.injEq] at hbv
      rw [← hbv, atomVal, byteAt_maskC, if_pos hlt, atomRaw, byteAt]
      have htn : (8 * j.val).toNat = 8 * j.val.toNat := by omega
      rw [htn]
      apply BitVec.eq_of_getLsbD_eq; intro i hi
      simp only [band_bv, u64_mk_bv, BitVec.getLsbD_setWidth, BitVec.getLsbD_and, hi, decide_true,
        Bool.true_and]
      have : (255#64 : BitVec 64).getLsbD i = true := bv255_getLsbD i hi
      simp [this]
    | Sym _ _ =>
      cases ok_inj' h
      exact ⟨trivial, fun _ hbv => by cases hbv⟩

theorem atom_byte_spec {W : Type} {o : WorldOracle W} {rb : W → BitVec 64 → Option (BitVec 8)}
    {k : Std.I32} {sr tr : Nat → BitVec 64} {w : W} {fs : Pion.Array LFact}
    {c : Cls} {a : Atom} {j : Std.I32} {r : SByte}
    (hrm : RegsMatch k sr tr) (hfs : FactsHold o rb sr tr w fs.val)
    (h : atom_byte k fs c a j = ok r) :
    SByteWf r ∧
      (0 ≤ j.val → j.val < 8 → ∀ bv, evalSByte sr r = some bv → byteAt (atomVal o tr c a) j.val.toNat = bv) ∧
      (j.val < 0 ∨ j.val ≥ clsBytesN c → r = .K 0#u64) := by
  unfold atom_byte at h
  obtain ⟨oob, hoob, h⟩ := bind_eq_ok h
  have hoob_iff : oob = true ↔ j.val < 0 ∨ j.val ≥ clsBytesN c := by
    split at hoob
    · rename_i hlt; cases ok_inj' hoob; exact ⟨fun _ => Or.inl hlt, fun _ => rfl⟩
    · rename_i hge
      obtain ⟨cb, hcb, hoob⟩ := bind_eq_ok hoob
      have hcbv := cls_bytes_val c hcb
      rw [← ok_inj' hoob]
      simp only [decide_eq_true_eq, ge_iff_le, i32_le_iff, hcbv]
      have : ¬ (j.val < 0) := hge
      constructor
      · intro h1; exact Or.inr h1
      · intro h1; rcases h1 with h2 | h2
        · exfalso; exact ‹¬ (j.val < 0)› h2
        · exact h2
  split at h
  · rename_i ht
    cases ok_inj' h
    have hout := hoob_iff.1 ht
    refine ⟨trivial, fun hj0 hj8 bv hbv => ?_, fun _ => rfl⟩
    simp only [evalSByte, Option.some.injEq] at hbv
    have hnot : ¬ (j.val.toNat < clsBytesN c) := by omega
    rw [← hbv, atomVal, byteAt_maskC, if_neg hnot]; rfl
  · rename_i hf
    have hin : ¬ (j.val < 0 ∨ j.val ≥ clsBytesN c) := fun hc => hf (hoob_iff.2 hc)
    have hj0 : 0 ≤ j.val := by omega
    have hlt : j.val.toNat < clsBytesN c := by omega
    have hj8 : j.val < 8 := by cases c <;> simp only [clsBytesN] at hin <;> omega
    refine ⟨?_, ?_, fun hc => absurd hc hin⟩
    · cases a with
      | Temp t =>
        obtain ⟨isrc, hisrc, h⟩ := bind_eq_ok h
        unfold is_src at hisrc; cases ok_inj' hisrc
        split at h
        · rename_i hst
          cases ok_inj' h
          simp only [Bool.and_eq_true, decide_eq_true_eq, ge_iff_le, i32_le_iff, i32_zero_val] at hst
          exact hst.1
        · obtain ⟨fr, hfr, h⟩ := bind_eq_ok h
          cases ok_inj' h
          exact (find_fr_spec hfs hfr).1
      | Const x =>
        obtain ⟨sh, -, h⟩ := bind_eq_ok h; cases ok_inj' h; trivial
      | Sym _ _ => cases ok_inj' h; trivial
    · intro _ _ bv hbv
      cases a with
      | Temp t =>
        obtain ⟨isrc, hisrc, h⟩ := bind_eq_ok h
        unfold is_src at hisrc; cases ok_inj' hisrc
        split at h
        · rename_i hst
          cases ok_inj' h
          simp only [Bool.and_eq_true, decide_eq_true_eq, ge_iff_le, i32_le_iff, i32_lt_iff,
            i32_zero_val] at hst
          simp only [evalSByte, Option.some.injEq] at hbv
          rw [← hbv, atomVal, byteAt_maskC, if_pos hlt, atomRaw, hrm t.val.toNat (by omega)]
        · obtain ⟨fr, hfr, h⟩ := bind_eq_ok h
          cases ok_inj' h
          rw [atomVal, byteAt_maskC, if_pos hlt, atomRaw]
          exact (find_fr_spec hfs hfr).2 bv hbv
      | Const x =>
        obtain ⟨sh, hsh, h⟩ := bind_eq_ok h
        cases ok_inj' h
        have h8j : (Pion.I32.mul 8#i32 j).val = 8 * j.val := i32_mul8_val j hj0 hj8
        simp only [Pion.U64.shr_i32, h8j] at hsh
        have hrange : (0 : Int) ≤ 8 * j.val ∧ 8 * j.val < 64 := by omega
        simp only [hrange.1, hrange.2, and_self, ↓reduceIte] at hsh
        cases ok_inj' hsh
        simp only [evalSByte, Option.some.injEq] at hbv
        rw [← hbv, atomVal, byteAt_maskC, if_pos hlt, atomRaw, byteAt]
        have htn : (8 * j.val).toNat = 8 * j.val.toNat := by omega
        rw [htn]
        apply BitVec.eq_of_getLsbD_eq; intro i hi
        simp only [band_bv, u64_mk_bv, BitVec.getLsbD_setWidth, BitVec.getLsbD_and, hi, decide_true,
          Bool.true_and]
        have : (255#64 : BitVec 64).getLsbD i = true := bv255_getLsbD i hi
        simp [this]
      | Sym _ _ =>
        cases ok_inj' h; cases hbv

theorem un_byte_spec {W : Type} {o : WorldOracle W} {rb : W → BitVec 64 → Option (BitVec 8)}
    {k : Std.I32} {sr tr : Nat → BitVec 64} {w : W} {fs : Pion.Array LFact}
    {c : Cls} {op : UnOp} {a : Atom} {j : Std.I32} {r : SByte}
    (hrm : RegsMatch k sr tr) (hfs : FactsHold o rb sr tr w fs.val)
    (hj0 : 0 ≤ j.val) (hjc : j.val.toNat < clsBytesN c)
    (h : un_byte k fs c op a j = ok r) :
    SByteWf r ∧ ∀ bv, evalSByte sr r = some bv →
      byteAt (evalUn c op (atomVal o tr (unArgCls op c) a)) j.val.toNat = bv := by
  have hj8 : j.val < 8 := by cases c <;> simp only [clsBytesN] at hjc <;> omega
  have hv1 : (1#i32 : Std.I32).val = 1 := by decide
  have hv2 : (2#i32 : Std.I32).val = 2 := by decide
  have hv4 : (4#i32 : Std.I32).val = 4 := by decide
  cases op with
  | Copy =>
    simp only [un_byte] at h
    obtain ⟨ab, hab, h⟩ := bind_eq_ok h; cases ok_inj' h
    obtain ⟨hw, hs, _⟩ := atom_byte_spec hrm hfs hab
    exact ⟨hw, fun bv hbv => by simpa [evalUn, unArgCls, byteAt_maskC, hjc] using hs hj0 hj8 bv hbv⟩
  | ExtUB =>
    simp only [un_byte] at h
    split at h
    · rename_i hlt
      obtain ⟨ab, hab, h⟩ := bind_eq_ok h; cases ok_inj' h
      obtain ⟨hw, hs, _⟩ := atom_byte_spec hrm hfs hab
      exact ⟨hw, fun bv hbv => by
        have hlt' : j.val < 1 := by simpa [i32_lt_iff, hv1] using hlt
        dsimp only [evalUn, unArgCls]
        rw [byteAt_maskC, if_pos hjc, byteAt_extU8, if_pos (by omega)]
        exact hs hj0 hj8 bv hbv⟩
    · rename_i hge; cases ok_inj' h
      exact ⟨trivial, fun bv hbv => by
        have hge' : ¬ (j.val < 1) := by simpa [i32_lt_iff, hv1] using hge
        simp only [evalSByte, Option.some.injEq] at hbv
        dsimp only [evalUn, unArgCls]
        rw [byteAt_maskC, if_pos hjc, byteAt_extU8, if_neg (by omega), ← hbv]; rfl⟩
  | ExtUH =>
    simp only [un_byte] at h
    split at h
    · rename_i hlt
      obtain ⟨ab, hab, h⟩ := bind_eq_ok h; cases ok_inj' h
      obtain ⟨hw, hs, _⟩ := atom_byte_spec hrm hfs hab
      exact ⟨hw, fun bv hbv => by
        have hlt' : j.val < 2 := by simpa [i32_lt_iff, hv2] using hlt
        dsimp only [evalUn, unArgCls]
        rw [byteAt_maskC, if_pos hjc, byteAt_extU16, if_pos (by omega)]
        exact hs hj0 hj8 bv hbv⟩
    · rename_i hge; cases ok_inj' h
      exact ⟨trivial, fun bv hbv => by
        have hge' : ¬ (j.val < 2) := by simpa [i32_lt_iff, hv2] using hge
        simp only [evalSByte, Option.some.injEq] at hbv
        dsimp only [evalUn, unArgCls]
        rw [byteAt_maskC, if_pos hjc, byteAt_extU16, if_neg (by omega), ← hbv]; rfl⟩
  | ExtUW =>
    simp only [un_byte] at h
    split at h
    · rename_i hlt
      obtain ⟨ab, hab, h⟩ := bind_eq_ok h; cases ok_inj' h
      obtain ⟨hw, hs, _⟩ := atom_byte_spec hrm hfs hab
      exact ⟨hw, fun bv hbv => by
        have hlt' : j.val < 4 := by simpa [i32_lt_iff, hv4] using hlt
        dsimp only [evalUn, unArgCls]
        rw [byteAt_maskC, if_pos hjc, byteAt_extU32, if_pos (by omega)]
        exact hs hj0 hj8 bv hbv⟩
    · rename_i hge; cases ok_inj' h
      exact ⟨trivial, fun bv hbv => by
        have hge' : ¬ (j.val < 4) := by simpa [i32_lt_iff, hv4] using hge
        simp only [evalSByte, Option.some.injEq] at hbv
        dsimp only [evalUn, unArgCls]
        rw [byteAt_maskC, if_pos hjc, byteAt_extU32, if_neg (by omega), ← hbv]; rfl⟩
  | ExtSB =>
    simp only [un_byte] at h
    split at h
    · rename_i hlt
      obtain ⟨ab, hab, h⟩ := bind_eq_ok h; cases ok_inj' h
      obtain ⟨hw, hs, _⟩ := atom_byte_spec hrm hfs hab
      exact ⟨hw, fun bv hbv => by
        have hlt' : j.val < 1 := by simpa [i32_lt_iff, hv1] using hlt
        dsimp only [evalUn, unArgCls]
        rw [byteAt_maskC, if_pos hjc, byteAt_extS8 _ _ (by omega), if_pos (by omega)]
        exact hs hj0 hj8 bv hbv⟩
    · rename_i hge
      obtain ⟨ab, hab, h⟩ := bind_eq_ok h
      obtain ⟨fl, hfl, h⟩ := bind_eq_ok h; cases ok_inj' h
      obtain ⟨hw, hs, _⟩ := atom_byte_spec hrm hfs hab
      refine ⟨sb_fill_wf hfl hw, fun bv hbv => ?_⟩
      obtain ⟨bv0, hbv0, rfl⟩ := sb_fill_spec sr ab hfl bv hbv
      have hge' : ¬ (j.val < 1) := by simpa [i32_lt_iff, hv1] using hge
      dsimp only [evalUn, unArgCls]
      rw [byteAt_maskC, if_pos hjc, byteAt_extS8 _ _ (by omega), if_neg (by omega)]
      congr 1
      exact hs (by decide) (by decide) bv0 hbv0
  | ExtSH =>
    simp only [un_byte] at h
    split at h
    · rename_i hlt
      obtain ⟨ab, hab, h⟩ := bind_eq_ok h; cases ok_inj' h
      obtain ⟨hw, hs, _⟩ := atom_byte_spec hrm hfs hab
      exact ⟨hw, fun bv hbv => by
        have hlt' : j.val < 2 := by simpa [i32_lt_iff, hv2] using hlt
        dsimp only [evalUn, unArgCls]
        rw [byteAt_maskC, if_pos hjc, byteAt_extS16 _ _ (by omega), if_pos (by omega)]
        exact hs hj0 hj8 bv hbv⟩
    · rename_i hge
      obtain ⟨ab, hab, h⟩ := bind_eq_ok h
      obtain ⟨fl, hfl, h⟩ := bind_eq_ok h; cases ok_inj' h
      obtain ⟨hw, hs, _⟩ := atom_byte_spec hrm hfs hab
      refine ⟨sb_fill_wf hfl hw, fun bv hbv => ?_⟩
      obtain ⟨bv0, hbv0, rfl⟩ := sb_fill_spec sr ab hfl bv hbv
      have hge' : ¬ (j.val < 2) := by simpa [i32_lt_iff, hv2] using hge
      dsimp only [evalUn, unArgCls]
      rw [byteAt_maskC, if_pos hjc, byteAt_extS16 _ _ (by omega), if_neg (by omega)]
      congr 1
      exact hs (by decide) (by decide) bv0 hbv0
  | ExtSW =>
    simp only [un_byte] at h
    split at h
    · rename_i hlt
      obtain ⟨ab, hab, h⟩ := bind_eq_ok h; cases ok_inj' h
      obtain ⟨hw, hs, _⟩ := atom_byte_spec hrm hfs hab
      exact ⟨hw, fun bv hbv => by
        have hlt' : j.val < 4 := by simpa [i32_lt_iff, hv4] using hlt
        dsimp only [evalUn, unArgCls]
        rw [byteAt_maskC, if_pos hjc, byteAt_extS32 _ _ (by omega), if_pos (by omega)]
        exact hs hj0 hj8 bv hbv⟩
    · rename_i hge
      obtain ⟨ab, hab, h⟩ := bind_eq_ok h
      obtain ⟨fl, hfl, h⟩ := bind_eq_ok h; cases ok_inj' h
      obtain ⟨hw, hs, _⟩ := atom_byte_spec hrm hfs hab
      refine ⟨sb_fill_wf hfl hw, fun bv hbv => ?_⟩
      obtain ⟨bv0, hbv0, rfl⟩ := sb_fill_spec sr ab hfl bv hbv
      have hge' : ¬ (j.val < 4) := by simpa [i32_lt_iff, hv4] using hge
      dsimp only [evalUn, unArgCls]
      rw [byteAt_maskC, if_pos hjc, byteAt_extS32 _ _ (by omega), if_neg (by omega)]
      congr 1
      exact hs (by decide) (by decide) bv0 hbv0
  | Neg | Ctz | Clz | Bswap =>
    simp only [un_byte] at h; cases ok_inj' h
    exact ⟨trivial, fun _ hbv => by cases hbv⟩

private theorem shAmt_maskW (c : Cls) (n : BitVec 64) : shAmt c (maskC .W n) = shAmt c n := by
  cases c <;> simp only [shAmt, maskW_toNat]
  · exact Nat.mod_mod_of_dvd _ (by decide)
  · exact Nat.mod_mod_of_dvd _ (by decide)

theorem bin_byte_spec {W : Type} {o : WorldOracle W} {rb : W → BitVec 64 → Option (BitVec 8)}
    {k : Std.I32} {sr tr : Nat → BitVec 64} {w : W} {fs : Pion.Array LFact}
    {c : Cls} {op : BinOp} {a b : Atom} {j : Std.I32} {r : SByte} {v : BitVec 64}
    (hrm : RegsMatch k sr tr) (hfs : FactsHold o rb sr tr w fs.val)
    (hj0 : 0 ≤ j.val) (hjc : j.val.toNat < clsBytesN c)
    (h : bin_byte k fs c op a b j = ok r)
    (hev : evalBin c op (atomVal o tr (binArgCls op c 0) a) (atomVal o tr (binArgCls op c 1) b) = some v) :
    SByteWf r ∧ ∀ bv, evalSByte sr r = some bv → byteAt v j.val.toNat = bv := by
  have hj8 : j.val < 8 := by cases c <;> simp only [clsBytesN] at hjc <;> omega
  cases op with
  | And =>
    simp only [bin_byte] at h
    obtain ⟨aa, haa, h⟩ := bind_eq_ok h
    obtain ⟨bb, hbb, h⟩ := bind_eq_ok h
    obtain ⟨rr, hrr, h⟩ := bind_eq_ok h; cases ok_inj' h
    obtain ⟨hwa, hsa, _⟩ := atom_byte_spec hrm hfs haa
    obtain ⟨hwb, hsb, _⟩ := atom_byte_spec hrm hfs hbb
    simp only [evalBin, binArgCls, atomVal, maskC_idem, Option.some.injEq] at hev
    subst hev
    refine ⟨sb_and_wf hrr hwa hwb, fun bv hbv => ?_⟩
    rw [byteAt_and]
    exact sb_and_spec sr hrr (hsa hj0 hj8) (hsb hj0 hj8) bv hbv
  | Or =>
    simp only [bin_byte] at h
    obtain ⟨aa, haa, h⟩ := bind_eq_ok h
    obtain ⟨bb, hbb, h⟩ := bind_eq_ok h
    obtain ⟨rr, hrr, h⟩ := bind_eq_ok h; cases ok_inj' h
    obtain ⟨hwa, hsa, _⟩ := atom_byte_spec hrm hfs haa
    obtain ⟨hwb, hsb, _⟩ := atom_byte_spec hrm hfs hbb
    simp only [evalBin, binArgCls, atomVal, maskC_idem, Option.some.injEq] at hev
    subst hev
    refine ⟨sb_or_wf hrr hwa hwb, fun bv hbv => ?_⟩
    rw [byteAt_or]
    exact sb_or_spec sr hrr (hsa hj0 hj8) (hsb hj0 hj8) bv hbv
  | Shr =>
    simp only [bin_byte] at h
    cases b with
    | Const n =>
      obtain ⟨s, hs, h⟩ := bind_eq_ok h
      rw [shift_amount_spec] at hs; cases ok_inj' hs
      obtain ⟨rem8, hrem8, h⟩ := bind_eq_ok h
      have hs_val : (saI c n).val = (shAmt c n.bv : Int) := saI_val c n
      have hs_lt : shAmt c n.bv < 64 := shAmt_lt c n.bv
      have h8val : (8#i32 : Std.I32).val = 8 := by decide
      have hrem_spec := Pion.I32.rem_spec (x := saI c n) (y := 8#i32) (by decide) (by rw [hs_val]; omega)
      rw [hrem8] at hrem_spec; simp only [WP.spec_ok, hs_val, h8val] at hrem_spec
      split at h
      · cases ok_inj' h; exact ⟨trivial, fun _ hbv => by cases hbv⟩
      · rename_i hrem0
        have hrem0' : rem8 = 0#i32 := Classical.byContradiction hrem0
        subst hrem0'
        have hmod0 : shAmt c n.bv % 8 = 0 := by
          have : ((shAmt c n.bv : Int).tmod 8) = 0 := by simpa using hrem_spec.symm
          rw [Int.tmod_eq_emod_of_nonneg (by omega)] at this
          omega
        obtain ⟨q, hq, h⟩ := bind_eq_ok h
        have hdiv_spec := Pion.I32.div_spec (x := saI c n) (y := 8#i32) (by decide) (by rw [hs_val]; omega)
        rw [hq] at hdiv_spec; simp only [WP.spec_ok, hs_val, h8val] at hdiv_spec
        have hqval : q.val = (shAmt c n.bv / 8 : Nat) := by
          rw [Int.tdiv_eq_ediv_of_nonneg (by omega)] at hdiv_spec; omega
        obtain ⟨ab, hab, h⟩ := bind_eq_ok h; cases ok_inj' h
        obtain ⟨hw, hsa, hout⟩ := atom_byte_spec hrm hfs hab
        have hadd : (Pion.I32.add j q).val = j.val + q.val :=
          i32_add_val j q (by omega) (by omega)
        simp only [evalBin, binArgCls, ↓reduceIte, Option.some.injEq] at hev
        have h01 : (if (0 : Nat) = 1 then Cls.W else c) = c := by simp
        have hcn : shAmt c (atomVal o tr .W (.Const n)) = shAmt c n.bv := by
          simp only [atomVal, atomRaw, shAmt_maskW]
        have hmc : maskC c (atomVal o tr c a) = atomVal o tr c a := by
          simp only [atomVal, maskC_idem]
        rw [h01, hcn, hmc] at hev
        subst hev
        refine ⟨hw, fun bv hbv => ?_⟩
        have hsh : shAmt c n.bv = 8 * (shAmt c n.bv / 8) := by omega
        rw [hsh, byteAt_shr]
        by_cases hjm : j.val.toNat + shAmt c n.bv / 8 < 8
        · rw [if_pos hjm]
          have heq : (Pion.I32.add j q).val.toNat = j.val.toNat + shAmt c n.bv / 8 := by omega
          rw [← heq]
          exact hsa (by omega) (by omega) bv hbv
        · rw [if_neg hjm]
          have hc8 : clsBytesN c ≤ 8 := by cases c <;> decide
          have hk0 : r = .K 0#u64 := hout (Or.inr (by omega))
          subst hk0; simp only [evalSByte, Option.some.injEq] at hbv; rw [← hbv]; rfl
    | Temp _ | Sym _ _ =>
      cases ok_inj' h; exact ⟨trivial, fun _ hbv => by cases hbv⟩
  | Shl =>
    simp only [bin_byte] at h
    cases b with
    | Const n =>
      obtain ⟨s, hs, h⟩ := bind_eq_ok h
      rw [shift_amount_spec] at hs; cases ok_inj' hs
      obtain ⟨rem8, hrem8, h⟩ := bind_eq_ok h
      have hs_val : (saI c n).val = (shAmt c n.bv : Int) := saI_val c n
      have hs_lt : shAmt c n.bv < 64 := shAmt_lt c n.bv
      have h8val : (8#i32 : Std.I32).val = 8 := by decide
      have hrem_spec := Pion.I32.rem_spec (x := saI c n) (y := 8#i32) (by decide) (by rw [hs_val]; omega)
      rw [hrem8] at hrem_spec; simp only [WP.spec_ok, hs_val, h8val] at hrem_spec
      split at h
      · cases ok_inj' h; exact ⟨trivial, fun _ hbv => by cases hbv⟩
      · rename_i hrem0
        have hrem0' : rem8 = 0#i32 := Classical.byContradiction hrem0
        subst hrem0'
        have hmod0 : shAmt c n.bv % 8 = 0 := by
          have : ((shAmt c n.bv : Int).tmod 8) = 0 := by simpa using hrem_spec.symm
          rw [Int.tmod_eq_emod_of_nonneg (by omega)] at this
          omega
        obtain ⟨q, hq, h⟩ := bind_eq_ok h
        have hdiv_spec := Pion.I32.div_spec (x := saI c n) (y := 8#i32) (by decide) (by rw [hs_val]; omega)
        rw [hq] at hdiv_spec; simp only [WP.spec_ok, hs_val, h8val] at hdiv_spec
        have hqval : q.val = (shAmt c n.bv / 8 : Nat) := by
          rw [Int.tdiv_eq_ediv_of_nonneg (by omega)] at hdiv_spec; omega
        obtain ⟨ab, hab, h⟩ := bind_eq_ok h; cases ok_inj' h
        obtain ⟨hw, hsa, hout⟩ := atom_byte_spec hrm hfs hab
        have hsub : (Pion.I32.sub j q).val = j.val - q.val :=
          i32_sub_val j q (by omega) (by omega)
        simp only [evalBin, binArgCls, ↓reduceIte, Option.some.injEq] at hev
        have h01 : (if (0 : Nat) = 1 then Cls.W else c) = c := by simp
        have hcn : shAmt c (atomVal o tr .W (.Const n)) = shAmt c n.bv := by
          simp only [atomVal, atomRaw, shAmt_maskW]
        have hmc : maskC c (atomVal o tr c a) = atomVal o tr c a := by
          simp only [atomVal, maskC_idem]
        rw [h01, hcn, hmc] at hev
        subst hev
        refine ⟨hw, fun bv hbv => ?_⟩
        have hsh : shAmt c n.bv = 8 * (shAmt c n.bv / 8) := by omega
        rw [byteAt_maskC, if_pos hjc, hsh, byteAt_shl _ _ _ (by omega)]
        by_cases hjm : j.val.toNat < shAmt c n.bv / 8
        · rw [if_pos hjm]
          have hk0 : r = .K 0#u64 := hout (Or.inl (by omega))
          subst hk0; simp only [evalSByte, Option.some.injEq] at hbv; rw [← hbv]; rfl
        · rw [if_neg hjm]
          have heq : (Pion.I32.sub j q).val.toNat = j.val.toNat - shAmt c n.bv / 8 := by omega
          rw [← heq]
          exact hsa (by omega) (by omega) bv hbv
    | Temp _ | Sym _ _ =>
      cases ok_inj' h; exact ⟨trivial, fun _ hbv => by cases hbv⟩
  | Add | Sub | Mul | UMulH | Xor | Sar | Ror | Div | UDiv | Rem | URem
  | CEq _ | CNe _ | CSlt _ | CSle _ | CSgt _ | CSge _ | CUlt _ | CUle _ | CUgt _ | CUge _ =>
    simp only [bin_byte] at h; cases ok_inj' h
    exact ⟨trivial, fun _ hbv => by cases hbv⟩

theorem is_trapping_binop_false {op : BinOp} (h : is_trapping_binop op = ok false)
    (c : Cls) (x y : BitVec 64) : ∃ v, evalBin c op x y = some v := by
  cases op <;> simp only [is_trapping_binop] at h <;> try (cases ok_inj' h)
  all_goals first | exact ⟨_, rfl⟩ | (by_cases hs : shAmt c y = 0 <;> simp [evalBin, hs])

theorem pure_def_exec {W : Type} (o : WorldOracle W) (args : List (BitVec 64)) (s : MState W)
    {inst : Inst} {d : Std.I32} (h : pure_def inst d = ok true) :
    ∃ v, execInst o args s inst = some { s with regs := setReg s.regs d v } ∧
      (∀ (k : Std.I32) (rb : W → BitVec 64 → Option (BitVec 8)) (sr : Nat → BitVec 64)
          (fs : Pion.Array LFact) (j : Std.I32) (r : SByte),
        RegsMatch k sr s.regs → FactsHold o rb sr s.regs s.world fs.val →
        0 ≤ j.val → j.val < 8 → inst_byte k fs inst j = ok r →
        SByteWf r ∧ ∀ bv, evalSByte sr r = some bv → byteAt v j.val.toNat = bv) := by
  cases inst with
  | Un t c op a =>
    simp only [pure_def] at h
    have ht : t = d := i32_beq_eq.1 (ok_inj' h)
    subst ht
    refine ⟨evalUn c op (atomVal o s.regs (unArgCls op c) a), rfl, ?_⟩
    intro k rb sr fs j r hrm hfs hj0 hj8 hib
    simp only [inst_byte] at hib
    obtain ⟨cb, hcb, hib⟩ := bind_eq_ok hib
    have hcbv := cls_bytes_val c hcb
    split at hib
    · rename_i hge
      cases ok_inj' hib
      refine ⟨trivial, fun bv hbv => ?_⟩
      simp only [evalSByte, Option.some.injEq] at hbv
      have hnot : ¬ (j.val.toNat < clsBytesN c) := by have : j.val ≥ cb.val := hge; omega
      have hmask : maskC c (evalUn c op (atomVal o s.regs (unArgCls op c) a)) =
          evalUn c op (atomVal o s.regs (unArgCls op c) a) := by
        cases op <;> simp [evalUn, maskC_idem]
      rw [← hmask, byteAt_maskC, if_neg hnot, ← hbv]; rfl
    · rename_i hlt
      obtain ⟨ub, hub, hib⟩ := bind_eq_ok hib; cases ok_inj' hib
      have hjc : j.val.toNat < clsBytesN c := by have : ¬ (j.val ≥ cb.val) := hlt; omega
      exact un_byte_spec hrm hfs hj0 hjc hub
  | Bin t c op a b =>
    simp only [pure_def] at h
    split at h
    · rename_i ht; subst ht
      obtain ⟨trp, htrp, h⟩ := bind_eq_ok h
      have htrpf : trp = false := by have := ok_inj' h; cases trp <;> simp_all
      subst htrpf
      obtain ⟨v, hv⟩ := is_trapping_binop_false htrp c (atomVal o s.regs (binArgCls op c 0) a)
        (atomVal o s.regs (binArgCls op c 1) b)
      refine ⟨v, by simp [execInst, hv], ?_⟩
      intro k rb sr fs j r hrm hfs hj0 hj8 hib
      simp only [inst_byte] at hib
      obtain ⟨cb, hcb, hib⟩ := bind_eq_ok hib
      have hcbv := cls_bytes_val c hcb
      split at hib
      · rename_i hge
        cases ok_inj' hib
        refine ⟨trivial, fun bv hbv => ?_⟩
        simp only [evalSByte, Option.some.injEq] at hbv
        have hnot : ¬ (j.val.toNat < clsBytesN c) := by have : j.val ≥ cb.val := hge; omega
        rw [← evalBin_masked hv, byteAt_maskC, if_neg hnot, ← hbv]; rfl
      · rename_i hlt
        obtain ⟨bb, hbb, hib⟩ := bind_eq_ok hib; cases ok_inj' hib
        have hjc : j.val.toNat < clsBytesN c := by have : ¬ (j.val ≥ cb.val) := hlt; omega
        exact bin_byte_spec hrm hfs hj0 hjc hbb hv
    · cases ok_inj' h
  | Par _ _ _ | Load _ _ _ _ _ | Store _ _ _ | Call _ _ _ _ _ | Alloc _ _ _ | Sel _ _ _ _ _ =>
    simp only [pure_def] at h; cases ok_inj' h

theorem pure_dst_def {inst : Inst} {d : Std.I32} (h : pure_dst inst = ok d) (hd : 0 ≤ d.val) :
    pure_def inst d = ok true := by
  cases inst with
  | Un t _ _ _ =>
    simp only [pure_dst] at h; cases ok_inj' h; simp [pure_def]
  | Bin t _ op _ _ =>
    simp only [pure_dst] at h
    obtain ⟨trp, htrp, h⟩ := bind_eq_ok h
    cases trp
    · simp only [Bool.false_eq_true, ↓reduceIte] at h
      cases ok_inj' h
      simp [pure_def, htrp]
    · simp only [↓reduceIte] at h
      cases ok_inj' h
      exact absurd hd (by decide)
  | Par _ _ _ | Load _ _ _ _ _ | Store _ _ _ | Call _ _ _ _ _ | Alloc _ _ _ | Sel _ _ _ _ _ =>
    simp only [pure_dst] at h; cases ok_inj' h; exact absurd hd (by decide)

theorem load_byte_spec {W : Type} {o : WorldOracle W} {rb : W → BitVec 64 → Option (BitVec 8)}
    {sr tr : Nat → BitVec 64} {w : W} {fs : Pion.Array LFact}
    {c : Cls} {wd : MemWidth} {sg : Bool} {key : LKey} {j : Std.I32} {r : SByte} {v : BitVec 64}
    (hfs : FactsHold o rb sr tr w fs.val)
    (hld1 : ∀ m, m < widthBytes wd → rb w (evalKey o sr key + BitVec.ofNat 64 m) = some (byteAt v m))
    (hld2 : ∀ m, widthBytes wd ≤ m → m < 8 →
      byteAt v m = if sg then signFill (byteAt v (widthBytes wd - 1)) else 0#8)
    (hj0 : 0 ≤ j.val) (hj8 : j.val < 8)
    (h : load_byte fs c wd sg key j = ok r) :
    ∀ bv, evalSByte sr r = some bv → byteAt (maskC c v) j.val.toNat = bv := by
  unfold load_byte at h
  obtain ⟨n, hn, h1⟩ := bind_eq_ok h
  have hnv := width_bytes_val wd hn
  obtain ⟨cb, hcb, h2⟩ := bind_eq_ok h1
  have hcbv := cls_bytes_val c hcb
  split at h2
  · rename_i hge
    cases ok_inj' h2
    intro bv hbv; simp only [evalSByte, Option.some.injEq] at hbv
    have hnot : ¬ (j.val.toNat < clsBytesN c) := by have : j.val ≥ cb.val := hge; omega
    rw [byteAt_maskC, if_neg hnot, ← hbv]; rfl
  · rename_i hltc
    have hjc : j.val.toNat < clsBytesN c := by have : ¬ (j.val ≥ cb.val) := hltc; omega
    rw [byteAt_maskC, if_pos hjc]
    split at h2
    · rename_i hjn
      obtain ⟨fm, hfm, h3⟩ := bind_eq_ok h2; cases ok_inj' h3
      have hjn' : j.val.toNat < widthBytes wd := by have : j.val < n.val := hjn; omega
      intro bv hbv
      have hrb := (find_mem_spec hfs hfm).2 bv hbv
      have hk : evalKey o sr ⟨key.kind, key.id, Pion.U64.add key.off (Pion.I64.to_uint64 (Pion.I32.to_int64 j))⟩ =
          evalKey o sr key + BitVec.ofNat 64 j.val.toNat := by
        simp only [evalKey, add_bv, i32_to_u64_bv j hj0]
        split <;> [rw [BitVec.add_assoc]; (split <;> [rw [BitVec.add_assoc]; rfl])]
      rw [hk, hld1 j.val.toNat hjn'] at hrb
      exact Option.some.inj hrb
    · rename_i hjge
      have hjge' : widthBytes wd ≤ j.val.toNat := by have : ¬ (j.val < n.val) := hjge; omega
      rw [hld2 j.val.toNat hjge' (by omega)]
      split at h2
      · rename_i hnsg
        cases ok_inj' h2
        have hsgf : sg = false := by cases sg <;> simp_all
        subst hsgf
        intro bv hbv; simp only [evalSByte, Option.some.injEq] at hbv
        rw [← hbv]; rfl
      · rename_i hsg
        have hsgt : sg = true := by cases sg <;> simp_all
        subst hsgt
        obtain ⟨fm, hfm, h3⟩ := bind_eq_ok h2
        obtain ⟨fl, hfl, h4⟩ := bind_eq_ok h3; cases ok_inj' h4
        intro bv hbv
        obtain ⟨bv0, hbv0, rfl⟩ := sb_fill_spec sr fm hfl bv hbv
        have hrb := (find_mem_spec hfs hfm).2 bv0 hbv0
        have hwpos : 1 ≤ widthBytes wd := by cases wd <;> decide
        have hsub : (Pion.I32.sub n 1#i32).val = (widthBytes wd - 1 : Nat) := by
          have := i32_sub_val n 1#i32 (by simp; omega) (by simp; omega)
          simp only [i32_one_val, hnv] at this; omega
        have hk : evalKey o sr ⟨key.kind, key.id,
            Pion.U64.add key.off (Pion.I64.to_uint64 (Pion.I32.to_int64 (Pion.I32.sub n 1#i32)))⟩ =
            evalKey o sr key + BitVec.ofNat 64 (widthBytes wd - 1) := by
          simp only [evalKey, add_bv]
          rw [i32_to_u64_bv _ (by omega), hsub, Int.toNat_natCast]
          split <;> [rw [BitVec.add_assoc]; (split <;> [rw [BitVec.add_assoc]; rfl])]
        rw [hk, hld1 (widthBytes wd - 1) (by omega)] at hrb
        simp [Option.some.inj hrb]

theorem load_replaced_spec {W : Type} {o : WorldOracle W} {rb : W → BitVec 64 → Option (BitVec 8)}
    {k : Std.I32} {sr tr : Nat → BitVec 64} {w : W} {fs : Pion.Array LFact}
    {args : List (BitVec 64)} {sinst tinst : Inst} {s' : MState W}
    (hrm : RegsMatch k sr tr) (hfs : FactsHold o rb sr tr w fs.val)
    (hat : InstAtomsOK k sinst)
    (hcoh : ∀ wd sg addr v, o.load w wd sg addr = some v →
      (∀ j, j < widthBytes wd → rb w (addr + BitVec.ofNat 64 j) = some (byteAt v j)) ∧
      (∀ j, widthBytes wd ≤ j → j < 8 →
        byteAt v j = if sg then signFill (byteAt v (widthBytes wd - 1)) else 0#8))
    (hlr : load_replaced k fs sinst tinst = ok true)
    (hex : execInst o args { regs := sr, world := w } sinst = some s') :
    ∃ ts', execInst o args { regs := tr, world := w } tinst = some ts' ∧
      ts'.world = s'.world ∧ RegsMatch k s'.regs ts'.regs := by
  cases sinst with
  | Load d c wd sg a =>
    simp only [load_replaced] at hlr
    obtain ⟨pd, hpd, hlr⟩ := bind_eq_ok hlr
    split at hlr
    · cases ok_inj' hlr
    · rename_i hpdt
      have hpdt' : pd = true := by cases pd <;> simp_all
      subst hpdt'
      obtain ⟨key, hkey, hlr⟩ := bind_eq_ok hlr
      obtain ⟨s, hs, hlr⟩ := bind_eq_ok hlr
      let mkI32 : (m : Nat) → m < 8 → Std.I32 := fun m hm =>
        Std.I32.ofIntCore m ⟨by simp [IScalarTy.numBits], by simp [IScalarTy.numBits]; omega⟩
      have hloop := loop_ok_inv (fun j => load_replaced_loop0.body fs c wd sg key k tinst j)
        (fun j : Std.I32 => 0 ≤ j.val ∧ j.val ≤ 8 ∧
          ∀ m (hm : m < 8), m < j.val.toNat → ∃ lb ib,
            load_byte fs c wd sg key (mkI32 m hm) = ok lb ∧
            inst_byte k fs tinst (mkI32 m hm) = ok ib ∧
            sb_same lb ib = ok true)
        (fun s => match s with
          | .inl b => b = false
          | .inr _ => ∀ m (hm : m < 8), ∃ lb ib,
            load_byte fs c wd sg key (mkI32 m hm) = ok lb ∧
            inst_byte k fs tinst (mkI32 m hm) = ok ib ∧
            sb_same lb ib = ok true)
        (by
          intro j cc ⟨hj0, hj8, hall⟩ hc
          unfold load_replaced_loop0.body at hc
          split at hc
          · rename_i hlt
            have hlt' : j.val < 8 := hlt
            obtain ⟨lb, hlb, hc⟩ := bind_eq_ok hc
            obtain ⟨ib, hib, hc⟩ := bind_eq_ok hc
            obtain ⟨sm, hsm, hc⟩ := bind_eq_ok hc
            split at hc
            · cases ok_inj' hc; rfl
            · rename_i hsmt
              have hsmt' : sm = true := by cases sm <;> simp_all
              subst hsmt'
              cases ok_inj' hc
              have hadd := i32_add_val j 1#i32 (by simp; omega) (by simp; omega)
              simp only [i32_one_val] at hadd
              refine ⟨by omega, by omega, fun m hm hmj => ?_⟩
              by_cases h1 : m < j.val.toNat
              · exact hall m hm h1
              · have hme : m = j.val.toNat := by omega
                subst hme
                have hjeq : mkI32 j.val.toNat hm = j := by
                  apply i32_eq_of_val'; simp [mkI32]; omega
                rw [hjeq]
                exact ⟨lb, ib, hlb, hib, hsm⟩
          · rename_i hge
            cases ok_inj' hc
            have hge' : ¬ (j.val < 8) := hge
            intro m hm
            exact hall m hm (by omega))
        0#i32 s hs ⟨by decide, by decide, fun m _ hm => by simp at hm⟩
      cases s with
      | inl b =>
        have : b = false := hloop
        subst this; cases ok_inj' hlr
      | inr _ =>
        simp only [execInst] at hex
        cases hld : o.load w wd sg (atomVal o sr .L a) with
        | none => rw [hld] at hex; simp at hex
        | some lv =>
          rw [hld] at hex; simp only [Option.map_some, Option.some.injEq] at hex
          subst hex
          obtain ⟨hres1, hres2⟩ := resolve_spec hfs hat hkey
          rw [← hres2] at hld
          obtain ⟨hld1, hld2⟩ := hcoh wd sg (evalKey o sr key) lv hld
          obtain ⟨tv, htex, hbytes⟩ := pure_def_exec o args { regs := tr, world := w } hpd
          have hveq : maskC c lv = tv := by
            apply eq_of_byteAt_eq
            intro m hm
            obtain ⟨lb, ib, hlb, hib, hsm⟩ := hloop m hm
            obtain ⟨bv, hbv1, hbv2⟩ := sb_same_spec sr hsm
            have hjm : (mkI32 m hm).val = m := by simp [mkI32]
            have h1 := load_byte_spec hfs hld1 hld2 (by omega) (by omega) hlb bv hbv1
            have h2 := (hbytes k rb sr fs _ ib hrm hfs (by omega) (by omega) hib).2 bv hbv2
            simp only [hjm, Int.toNat_natCast] at h1 h2
            rw [h1, h2]
          refine ⟨{ regs := setReg tr d tv, world := w }, htex, rfl, ?_⟩
          intro t ht
          simp only [setReg]
          split
          · exact hveq.symm
          · exact hrm t ht
  | _ => simp only [load_replaced] at hlr; cases ok_inj' hlr

/-! ## Fact-table maintenance: `filter_facts`, `add_fact`, `add_mem_atom`, `step_src`, `step_fresh`, `enter_facts` -/

theorem filter_facts_mem {fs out : Pion.Array LFact} {mode d : Std.I32} {key : LKey} {n : Std.U64}
    (h : filter_facts fs mode d key n = ok out) :
    ∀ f ∈ out.val, f ∈ fs.val ∧ keep_fact f mode d key n = ok true := by
  unfold filter_facts at h
  obtain ⟨len, hlen, h⟩ := bind_eq_ok h
  obtain ⟨p, hp, h⟩ := bind_eq_ok h
  cases ok_inj' h
  have hloop := loop_ok_inv
    (fun (q : Std.I32 × Pion.Array LFact) => filter_facts_loop0.body len fs mode d key n q.1 q.2)
    (fun q => ∀ f ∈ q.2.val, f ∈ fs.val ∧ keep_fact f mode d key n = ok true)
    (fun q => ∀ f ∈ q.2.val, f ∈ fs.val ∧ keep_fact f mode d key n = ok true)
    (by
      rintro ⟨i, acc⟩ c hinv hc
      simp only at hinv hc
      unfold filter_facts_loop0.body at hc
      split at hc
      · obtain ⟨f, hf, hc⟩ := bind_eq_ok hc
        obtain ⟨_, hil, hfv⟩ := arr_get_ok hf
        have hmem : f ∈ fs.val := by rw [← hfv]; exact List.getElem_mem hil
        obtain ⟨kf, hkf, hc⟩ := bind_eq_ok hc
        obtain ⟨acc1, hacc1, hc⟩ := bind_eq_ok hc
        cases ok_inj' hc
        split at hacc1
        · rename_i hkft
          cases ok_inj' hacc1
          intro g hg
          simp only [Pion.Array.push, List.mem_append, List.mem_singleton] at hg
          rcases hg with hg | rfl
          · exact hinv g hg
          · exact ⟨hmem, by simpa [hkft] using hkf⟩
        · cases ok_inj' hacc1
          exact hinv
      · cases ok_inj' hc; exact hinv)
    (0#i32, Pion.Array.ofList []) p hp (fun _ hm => by cases hm)
  exact hloop

theorem add_fact_holds {W : Type} {o : WorldOracle W} {rb : W → BitVec 64 → Option (BitVec 8)}
    {sr tr : Nat → BitVec 64} {w : W} {fs fs' : Pion.Array LFact} {f : LFact}
    (hfs : FactsHold o rb sr tr w fs.val) (hf : FactHolds o rb sr tr w f)
    (h : add_fact fs f = ok fs') : FactsHold o rb sr tr w fs'.val := by
  unfold add_fact at h
  obtain ⟨len, -, h⟩ := bind_eq_ok h
  obtain ⟨cap, -, h⟩ := bind_eq_ok h
  split at h
  · cases ok_inj' h
    intro g hg
    simp only [Pion.Array.push, List.mem_append, List.mem_singleton] at hg
    rcases hg with hg | rfl
    · exact hfs g hg
    · exact hf
  · cases ok_inj' h
    exact hfs

theorem filter_mode0_holds {W : Type} {o : WorldOracle W} {rb : W → BitVec 64 → Option (BitVec 8)}
    {sr tr : Nat → BitVec 64} {w : W} {fs out : Pion.Array LFact}
    {d : Std.I32} {key : LKey} {n : Std.U64} (v : BitVec 64)
    (hd : 0 ≤ d.val)
    (hfs : FactsHold o rb sr tr w fs.val)
    (h : filter_facts fs 0#i32 d key n = ok out) :
    FactsHold o rb sr tr w fs.val →
    FactsHold o rb (setReg sr d v) (setReg tr d v) w out.val := by
  intro _
  intro f hf
  obtain ⟨hmem, hkf⟩ := filter_facts_mem h f hf
  have hfh := hfs f hmem
  cases f with
  | Mem kind id off b =>
    simp only [keep_fact, ↓reduceIte] at hkf
    split at hkf
    · rename_i hbase
      obtain ⟨sm, hsm, hkf⟩ := bind_eq_ok hkf
      have hsmf : sm = false := by have := ok_inj' hkf; cases sm <;> simp_all
      subst hsmf
      have hsb := sb_mentions_false hsm hfh.2.1 hd sr v
      have hkey_eq : evalKey o (setReg sr d v) ⟨kind, id, off⟩ = evalKey o sr ⟨kind, id, off⟩ := by
        simp only [evalKey]
        split
        · rename_i hk0
          subst hk0
          have hne : id ≠ d := by
            intro e; subst e; simp at hbase
          simp [setReg, i32_toNat_ne (hfh.1 rfl) hd hne]
        · rfl
      refine ⟨hfh.1, hfh.2.1, fun bv hbv => ?_⟩
      rw [hsb] at hbv
      rw [hkey_eq]
      exact hfh.2.2 bv hbv
    · cases ok_inj' hkf
  | Adr t kind id off =>
    simp only [keep_fact, ↓reduceIte] at hkf
    have hcond := ok_inj' hkf
    simp only [Bool.and_eq_true, i32_bne_eq, Bool.not_eq_true', Bool.and_eq_false_iff,
      beq_eq_false_iff_ne] at hcond
    have hkey_eq : evalKey o (setReg sr d v) ⟨kind, id, off⟩ = evalKey o sr ⟨kind, id, off⟩ := by
      simp only [evalKey]
      split
      · rename_i hk0
        subst hk0
        have hne : id ≠ d := by
          rcases hcond.2 with h1 | h1
          · exact absurd rfl h1
          · exact h1
        simp [setReg, i32_toNat_ne (hfh.2.1 rfl) hd hne]
      · rfl
    refine ⟨hfh.1, hfh.2.1, ?_⟩
    rw [hkey_eq]
    simp [setReg, i32_toNat_ne hfh.1 hd hcond.1, hfh.2.2]
  | Fr t j b =>
    simp only [keep_fact, ↓reduceIte] at hkf
    split at hkf
    · rename_i hne
      obtain ⟨sm, hsm, hkf⟩ := bind_eq_ok hkf
      have hsmf : sm = false := by have := ok_inj' hkf; cases sm <;> simp_all
      subst hsmf
      have hsb := sb_mentions_false hsm hfh.2.1 hd sr v
      refine ⟨hfh.1, hfh.2.1, fun bv hbv => ?_⟩
      rw [hsb] at hbv
      simp [setReg, i32_toNat_ne hfh.1 hd hne]
      exact hfh.2.2 bv hbv
    · cases ok_inj' hkf

theorem filter_mode0_sr_only {W : Type} {o : WorldOracle W} {rb : W → BitVec 64 → Option (BitVec 8)}
    {sr tr : Nat → BitVec 64} {w : W} {fs out : Pion.Array LFact}
    {d : Std.I32} {key : LKey} {n : Std.U64} (v : BitVec 64)
    (hd : 0 ≤ d.val)
    (hfs : FactsHold o rb sr tr w fs.val)
    (h : filter_facts fs 0#i32 d key n = ok out) :
    ∀ f ∈ out.val, (match f with | .Fr _ _ _ => False | _ => True) →
      FactHolds o rb (setReg sr d v) tr w f := by
  intro f hf hnofr
  have h1 := filter_mode0_holds v hd hfs h hfs f hf
  cases f with
  | Mem _ _ _ _ => exact h1
  | Adr _ _ _ _ => exact h1
  | Fr _ _ _ => exact absurd hnofr (by simp)

theorem filter_mode2_holds {W : Type} {o : WorldOracle W} {rb : W → BitVec 64 → Option (BitVec 8)}
    {sr tr : Nat → BitVec 64} {w w' : W} {fs out : Pion.Array LFact}
    {d : Std.I32} {key : LKey} {n : Std.U64}
    (hfs : FactsHold o rb sr tr w fs.val)
    (h : filter_facts fs 2#i32 d key n = ok out) :
    FactsHold o rb sr tr w' out.val := by
  intro f hf
  obtain ⟨hmem, hkf⟩ := filter_facts_mem h f hf
  have hfh := hfs f hmem
  cases f with
  | Mem _ _ _ _ => simp [keep_fact] at hkf
  | Adr _ _ _ _ => exact hfh
  | Fr _ _ _ => exact hfh

theorem filter_mode3_holds {W : Type} {o : WorldOracle W} {rb : W → BitVec 64 → Option (BitVec 8)}
    {sr tr : Nat → BitVec 64} {w : W} {fs out : Pion.Array LFact}
    {d : Std.I32} {key : LKey} {n : Std.U64} (v : BitVec 64)
    (hd : 0 ≤ d.val)
    (hfs : FactsHold o rb sr tr w fs.val)
    (h : filter_facts fs 3#i32 d key n = ok out) :
    FactsHold o rb sr (setReg tr d v) w out.val := by
  intro f hf
  obtain ⟨hmem, hkf⟩ := filter_facts_mem h f hf
  have hfh := hfs f hmem
  cases f with
  | Mem _ _ _ _ => exact hfh
  | Adr _ _ _ _ => exact hfh
  | Fr t j b =>
    simp only [keep_fact] at hkf
    have hne : t ≠ d := by
      have := ok_inj' hkf
      simpa [i32_bne_eq] using this
    refine ⟨hfh.1, hfh.2.1, fun bv hbv => ?_⟩
    simp [setReg, i32_toNat_ne hfh.1 hd hne]
    exact hfh.2.2 bv hbv

theorem filter_mode4_nofr {W : Type} {o : WorldOracle W} {rb : W → BitVec 64 → Option (BitVec 8)}
    {sr tr tr' : Nat → BitVec 64} {w : W} {fs out : Pion.Array LFact}
    {d : Std.I32} {key : LKey} {n : Std.U64}
    (hfs : FactsHold o rb sr tr w fs.val)
    (h : filter_facts fs 4#i32 d key n = ok out) :
    FactsHold o rb sr tr' w out.val ∧ ∀ f ∈ out.val, match f with | .Fr _ _ _ => False | _ => True := by
  constructor
  · intro f hf
    obtain ⟨hmem, hkf⟩ := filter_facts_mem h f hf
    have hfh := hfs f hmem
    cases f with
    | Mem _ _ _ _ => exact hfh
    | Adr _ _ _ _ => exact hfh
    | Fr _ _ _ => simp [keep_fact] at hkf
  · intro f hf
    obtain ⟨_, hkf⟩ := filter_facts_mem h f hf
    cases f with
    | Mem _ _ _ _ => trivial
    | Adr _ _ _ _ => trivial
    | Fr _ _ _ => simp [keep_fact] at hkf

theorem filter_mode5_holds {W : Type} {o : WorldOracle W} {rb : W → BitVec 64 → Option (BitVec 8)}
    {sr tr : Nat → BitVec 64} {w : W} {fs out : Pion.Array LFact}
    {d : Std.I32} {key : LKey} {n : Std.U64}
    (hfs : FactsHold o rb sr tr w fs.val)
    (h : filter_facts fs 5#i32 d key n = ok out) :
    FactsHold o rb sr tr w out.val := by
  intro f hf
  obtain ⟨hmem, _⟩ := filter_facts_mem h f hf
  exact hfs f hmem

theorem filter_mode1_holds {W : Type} {o : WorldOracle W} {rb : W → BitVec 64 → Option (BitVec 8)}
    {sr tr : Nat → BitVec 64} {w w' : W} {fs out : Pion.Array LFact}
    {d : Std.I32} {key : LKey} {wd : MemWidth} {n : Std.I32}
    (hn : width_bytes wd = ok n)
    (hframe : ∀ p, widthBytes wd ≤ (p - evalKey o sr key).toNat → rb w' p = rb w p)
    (hfs : FactsHold o rb sr tr w fs.val)
    (h : filter_facts fs 1#i32 d key (Pion.I64.to_uint64 (Pion.I32.to_int64 n)) = ok out) :
    FactsHold o rb sr tr w' out.val := by
  have hnv := width_bytes_val wd hn
  have hnbv : (Pion.I64.to_uint64 (Pion.I32.to_int64 n)).bv = BitVec.ofNat 64 (widthBytes wd) := by
    rw [i32_to_u64_bv n (by cases wd <;> simp [widthBytes] at hnv <;> omega)]
    congr 1; omega
  intro f hf
  obtain ⟨hmem, hkf⟩ := filter_facts_mem h f hf
  have hfh := hfs f hmem
  cases f with
  | Mem kind id off b =>
    simp only [keep_fact] at hkf
    have hc := ok_inj' hkf
    simp only [show ¬ ((1#i32 : Std.I32) = 0#i32) by decide, ↓reduceIte,
      Bool.and_eq_true, i32_beq_eq, decide_eq_true_eq] at hc
    obtain ⟨⟨rfl, rfl⟩, hge⟩ := hc
    have hdiff : evalKey o sr ⟨key.kind, key.id, off⟩ - evalKey o sr key = off.bv - key.off.bv := by
      have hsub_add : ∀ a b c : BitVec 64, (a + b) - (a + c) = b - c := by
        intro a b c
        apply BitVec.eq_of_toNat_eq
        simp only [BitVec.toNat_sub, BitVec.toNat_add]
        omega
      simp only [evalKey]
      split
      · exact hsub_add _ _ _
      · split
        · exact hsub_add _ _ _
        · rfl
    have hge' : widthBytes wd ≤ (off.bv - key.off.bv).toNat := by
      have hle : (Pion.I64.to_uint64 (Pion.I32.to_int64 n)).val ≤ (Pion.U64.sub off key.off).val := hge
      have h1 : (Pion.I64.to_uint64 (Pion.I32.to_int64 n)).val = widthBytes wd := by
        show (Pion.I64.to_uint64 (Pion.I32.to_int64 n)).bv.toNat = widthBytes wd
        rw [hnbv, BitVec.toNat_ofNat]
        cases wd <;> decide
      have h2 : (Pion.U64.sub off key.off).val = (off.bv - key.off.bv).toNat := by
        show (Pion.U64.sub off key.off).bv.toNat = _; rw [sub_bv]
      omega
    refine ⟨hfh.1, hfh.2.1, fun bv hbv => ?_⟩
    rw [hframe _ (by rw [hdiff]; exact hge')]
    exact hfh.2.2 bv hbv
  | Adr _ _ _ _ => exact hfh
  | Fr _ _ _ => exact hfh

theorem add_mem_atom_holds {W : Type} {o : WorldOracle W} {rb : W → BitVec 64 → Option (BitVec 8)}
    {k : Std.I32} {sr tr : Nat → BitVec 64} {w : W} {fs fs' : Pion.Array LFact}
    {key : LKey} {n : Std.I32} {c : Cls} {v : Atom}
    (hkey0 : key.kind = 0#i32 → 0 ≤ key.id.val)
    (hv : AtomOK k v) (hn0 : 0 ≤ n.val) (hn8 : n.val ≤ 8)
    (hmem : ∀ j, j < n.val.toNat →
      rb w (evalKey o sr key + BitVec.ofNat 64 j) = some (byteAt (atomVal o sr c v) j))
    (hfs : FactsHold o rb sr tr w fs.val)
    (h : add_mem_atom fs key n c v = ok fs') :
    FactsHold o rb sr tr w fs'.val := by
  unfold add_mem_atom at h
  obtain ⟨p, hp, h⟩ := bind_eq_ok h
  cases ok_inj' h
  exact loop_ok_inv
    (fun (q : Std.I32 × Pion.Array LFact) => add_mem_atom_loop0.body n c v key q.1 q.2)
    (fun q => 0 ≤ q.1.val ∧ q.1.val ≤ n.val ∧ FactsHold o rb sr tr w q.2.val)
    (fun q => FactsHold o rb sr tr w q.2.val)
    (by
      rintro ⟨j, acc⟩ cc ⟨hj0, hjn, hacc⟩ hc
      simp only at hj0 hjn hacc hc
      unfold add_mem_atom_loop0.body at hc
      split at hc
      · rename_i hlt
        have hlt' : j.val < n.val := hlt
        obtain ⟨sb, hsb, hc⟩ := bind_eq_ok hc
        obtain ⟨acc1, hacc1, hc⟩ := bind_eq_ok hc
        cases ok_inj' hc
        obtain ⟨hw, hs⟩ := src_atom_byte_spec (o := o) (sr := sr) hv hj0 (by omega) hsb
        have hnew : FactHolds o rb sr tr w
            (.Mem key.kind key.id (Pion.U64.add key.off (Pion.I64.to_uint64 (Pion.I32.to_int64 j))) sb) := by
          refine ⟨hkey0, hw, fun bv hbv => ?_⟩
          have hk : evalKey o sr ⟨key.kind, key.id,
              Pion.U64.add key.off (Pion.I64.to_uint64 (Pion.I32.to_int64 j))⟩ =
              evalKey o sr key + BitVec.ofNat 64 j.val.toNat := by
            simp only [evalKey, add_bv, i32_to_u64_bv j hj0]
            split <;> [rw [BitVec.add_assoc]; (split <;> [rw [BitVec.add_assoc]; rfl])]
          rw [hk, hmem j.val.toNat (by omega), hs bv hbv]
        have hadd := i32_add_val j 1#i32 (by simp; omega) (by simp; omega)
        simp only [i32_one_val] at hadd
        dsimp only
        exact ⟨by omega, by omega, add_fact_holds hacc hnew hacc1⟩
      · cases ok_inj' hc; exact hacc)
    (0#i32, fs) p hp ⟨by simp, hn0, hfs⟩

private def InstRegsEq {W : Type} (inst : Inst) (tr : Nat → BitVec 64) (s' ts' : MState W) : Prop :=
  match inst with
  | .Par d _ _ | .Un d _ _ _ | .Bin d _ _ _ _ | .Load d _ _ _ _ | .Alloc d _ _ | .Sel d _ _ _ _ =>
      ts'.regs = setReg tr d (s'.regs d.val.toNat)
  | .Store _ _ _ => ts'.regs = tr
  | .Call d _ h _ _ => ts'.regs = if h then setReg tr d (s'.regs d.val.toNat) else tr

theorem step_src_spec {W : Type} {o : WorldOracle W} {rb : W → BitVec 64 → Option (BitVec 8)}
    {k : Std.I32} {sr tr : Nat → BitVec 64} {w : W} {fs fs' : Pion.Array LFact}
    {args : List (BitVec 64)} {inst : Inst} {s' ts' : MState W}
    (hcoh_ld : ∀ w wd sg addr v, o.load w wd sg addr = some v →
      (∀ j, j < widthBytes wd → rb w (addr + BitVec.ofNat 64 j) = some (byteAt v j)) ∧
      (∀ j, widthBytes wd ≤ j → j < 8 →
        byteAt v j = if sg then signFill (byteAt v (widthBytes wd - 1)) else 0#8))
    (hcoh_st : ∀ w wd val addr w', o.store w wd val addr = some w' →
      (∀ j, j < widthBytes wd → rb w' (addr + BitVec.ofNat 64 j) = some (byteAt val j)) ∧
      (∀ p, widthBytes wd ≤ (p - addr).toNat → rb w' p = rb w p))
    (hfs : FactsHold o rb sr tr w fs.val)
    (hdst : DstOK' k inst) (hat : InstAtomsOK k inst)
    (hs : execInst o args { regs := sr, world := w } inst = some s')
    (htw : ts'.world = s'.world)
    (htr : InstRegsEq inst tr s' ts')
    (hstep : step_src k fs inst = ok fs') :
    FactsHold o rb s'.regs ts'.regs s'.world fs'.val := by
  unfold InstRegsEq at htr
  cases inst with
  | Store wd v a =>
    simp only [execInst] at hs
    cases hst : o.store w wd (maskWidth wd (atomVal o sr (storeCls wd) v)) (atomVal o sr .L a) with
    | none => rw [hst] at hs; simp at hs
    | some w' =>
      rw [hst] at hs; simp only [Option.map_some, Option.some.injEq] at hs
      subst hs; dsimp only at htr htw; subst htr
      simp only [step_src] at hstep
      obtain ⟨key, hkey, hstep⟩ := bind_eq_ok hstep
      obtain ⟨n, hn, hstep⟩ := bind_eq_ok hstep
      obtain ⟨out, hout, hstep⟩ := bind_eq_ok hstep
      obtain ⟨sc, hsc, hstep⟩ := bind_eq_ok hstep
      obtain ⟨out1, hout1, hstep⟩ := bind_eq_ok hstep
      cases ok_inj' hstep
      rw [store_read_cls_spec] at hsc; cases ok_inj' hsc
      obtain ⟨hkey0, hkeyeq⟩ := resolve_spec hfs hat.2 hkey
      rw [← hkeyeq] at hst
      obtain ⟨hst1, hst2⟩ := hcoh_st w wd _ (evalKey o sr key) w' hst
      have h1 := filter_mode1_holds hn hst2 hfs hout
      have hnv := width_bytes_val wd hn
      have hn0 : 0 ≤ n.val := by cases wd <;> simp [widthBytes] at hnv <;> omega
      have hn8 : n.val ≤ 8 := by cases wd <;> simp [widthBytes] at hnv <;> omega
      exact add_mem_atom_holds hkey0 hat.1 hn0 hn8
        (fun j hj => by
          have hjw : j < widthBytes wd := by omega
          rw [hst1 j hjw, byteAt_maskWidth wd _ j hjw]) h1 hout1
  | Load d c wd sg a =>
    simp only [execInst] at hs
    cases hld : o.load w wd sg (atomVal o sr .L a) with
    | none => rw [hld] at hs; simp at hs
    | some lv =>
      rw [hld] at hs; simp only [Option.map_some, Option.some.injEq] at hs
      subst hs; dsimp only at htr htw
      simp only [setReg, ↓reduceIte] at htr
      simp only [step_src] at hstep
      obtain ⟨key, hkey, hstep⟩ := bind_eq_ok hstep
      obtain ⟨n, hn, hstep⟩ := bind_eq_ok hstep
      obtain ⟨nk, hnk, hstep⟩ := bind_eq_ok hstep
      obtain ⟨killed, hkilled, hstep⟩ := bind_eq_ok hstep
      obtain ⟨cb, hcb, hstep⟩ := bind_eq_ok hstep
      have hkill := filter_mode0_holds (maskC c lv) hdst.1 hfs hkilled hfs
      rw [← htr] at hkill
      split at hstep
      · cases ok_inj' hstep; exact hkill
      · rename_i hcond
        obtain ⟨out1, hout1, hstep⟩ := bind_eq_ok hstep
        obtain ⟨out2, hout2, hstep⟩ := bind_eq_ok hstep
        cases ok_inj' hstep
        have h1 := filter_mode5_holds hkill hout1
        simp only [Bool.or_eq_true, decide_eq_true_eq, Bool.and_eq_true, i32_beq_eq, not_or,
          not_and] at hcond
        obtain ⟨hkey0, hkeyeq⟩ := resolve_spec hfs hat hkey
        have hnv := width_bytes_val wd hn
        have hcbv := cls_bytes_val c hcb
        have hn_le_cb : widthBytes wd ≤ clsBytesN c := by have : ¬ (n.val > cb.val) := hcond.1; omega
        have hn0 : 0 ≤ n.val := by cases wd <;> simp [widthBytes] at hnv <;> omega
        have hn8 : n.val ≤ 8 := by cases wd <;> simp [widthBytes] at hnv <;> omega
        have hkey_eq' : evalKey o (setReg sr d (maskC c lv)) key = evalKey o sr key := by
          simp only [evalKey]
          split
          · rename_i hk0
            have hne : key.id ≠ d := hcond.2 hk0
            simp [setReg, i32_toNat_ne (hkey0 hk0) hdst.1 hne]
          · rfl
        rw [← hkeyeq] at hld
        obtain ⟨hld1, _⟩ := hcoh_ld w wd sg (evalKey o sr key) lv hld
        exact add_mem_atom_holds (v := .Temp d) hkey0 hdst hn0 hn8
          (fun j hj => by
            have hjw : j < widthBytes wd := by omega
            rw [hkey_eq', hld1 j hjw]
            simp only [atomVal, atomRaw, setReg, ↓reduceIte, maskC_idem, byteAt_maskC]
            rw [if_pos (by omega)]) h1 hout2
  | Call d c h callee cargs =>
    simp only [execInst] at hs
    cases hca : o.call w (atomVal o sr .L callee) (cargs.val.map fun ca => (ca.cls, atomVal o sr ca.cls ca.arg)) with
    | none => rw [hca] at hs; simp at hs
    | some p =>
      rw [hca] at hs; simp only [Option.map_some, Option.some.injEq] at hs
      subst hs; dsimp only at htr htw
      simp only [step_src] at hstep
      obtain ⟨_, -, hstep⟩ := bind_eq_ok hstep
      obtain ⟨none_, hnone, hstep⟩ := bind_eq_ok hstep
      have h1 := filter_mode2_holds (w' := p.1) hfs hnone
      cases h
      · simp only [Bool.false_eq_true, ↓reduceIte] at hstep htr
        cases ok_inj' hstep; rw [htr]; exact h1
      · simp only [↓reduceIte] at hstep htr
        obtain ⟨_, -, hstep⟩ := bind_eq_ok hstep
        obtain ⟨out, hout, hstep⟩ := bind_eq_ok hstep
        cases ok_inj' hstep
        simp only [setReg, ↓reduceIte] at htr
        rw [htr]
        exact filter_mode0_holds (maskC c p.2) (hdst rfl).1 h1 hout h1
  | Alloc d al sz =>
    simp only [execInst] at hs
    cases hal : o.alloc w al sz with
    | none => rw [hal] at hs; simp at hs
    | some p =>
      rw [hal] at hs; simp only [Option.map_some, Option.some.injEq] at hs
      subst hs; dsimp only at htr htw
      simp only [setReg, ↓reduceIte] at htr
      simp only [step_src] at hstep
      obtain ⟨_, -, hstep⟩ := bind_eq_ok hstep
      obtain ⟨m2, hm2, hstep⟩ := bind_eq_ok hstep
      obtain ⟨_, -, hstep⟩ := bind_eq_ok hstep
      obtain ⟨out, hout, hstep⟩ := bind_eq_ok hstep
      cases ok_inj' hstep
      have h1 := filter_mode2_holds (w' := p.1) hfs hm2
      rw [htr]
      exact filter_mode0_holds p.2 hdst.1 h1 hout h1
  | Bin d c op a b =>
    simp only [execInst] at hs
    cases hbv : evalBin c op (atomVal o sr (binArgCls op c 0) a) (atomVal o sr (binArgCls op c 1) b) with
    | none => rw [hbv] at hs; simp at hs
    | some bv =>
      rw [hbv] at hs; simp only [Option.map_some, Option.some.injEq] at hs
      subst hs; dsimp only at htr htw
      simp only [InstRegsEq, setReg, ↓reduceIte] at htr
      simp only [step_src] at hstep
      obtain ⟨_, -, hstep1⟩ := bind_eq_ok hstep
      obtain ⟨out, hout, hstep2⟩ := bind_eq_ok hstep1
      have h1 := filter_mode0_holds bv hdst.1 hfs hout hfs
      rw [← htr] at h1
      split at hstep2
      · rename_i hcadd
        simp only [Bool.and_eq_true, beq_iff_eq] at hcadd
        obtain ⟨rfl, rfl⟩ := hcadd
        cases b with
        | Const x =>
          obtain ⟨key, hkey, hstep3⟩ := bind_eq_ok hstep2
          split at hstep3
          · rename_i hnd
            obtain ⟨out1, hout1, hstep4⟩ := bind_eq_ok hstep3
            cases ok_inj' hstep4
            obtain ⟨hkey0, hkeyeq⟩ := resolve_spec hfs hat.1 hkey
            simp only [Bool.not_eq_true', Bool.and_eq_false_iff, beq_eq_false_iff_ne] at hnd
            have hkey_eq' : evalKey o (setReg sr d bv) key = evalKey o sr key := by
              simp only [evalKey]
              split
              · rename_i hk0
                have hne : key.id ≠ d := by
                  rcases hnd with h2 | h2
                  · exact absurd hk0 h2
                  · exact h2
                simp [setReg, i32_toNat_ne (hkey0 hk0) hdst.1 hne]
              · rfl
            simp only [evalBin, binArgCls, Option.some.injEq] at hbv
            have hnew : FactHolds o rb (setReg sr d bv) ts'.regs w
                (.Adr d key.kind key.id (Pion.U64.add key.off x)) := by
              refine ⟨hdst.1, hkey0, ?_⟩
              simp only [setReg, ↓reduceIte]
              have : evalKey o (setReg sr d bv) ⟨key.kind, key.id, Pion.U64.add key.off x⟩ =
                  evalKey o (setReg sr d bv) key + x.bv := by
                simp only [evalKey, add_bv]
                split <;> [rw [BitVec.add_assoc]; (split <;> [rw [BitVec.add_assoc]; rfl])]
              rw [this, hkey_eq', hkeyeq, ← hbv]
              simp only [atomVal, atomRaw, maskC]
            exact add_fact_holds h1 hnew hout1
          · cases ok_inj' hstep3; exact h1
        | Temp _ | Sym _ _ => cases ok_inj' hstep2; exact h1
      · cases ok_inj' hstep2; exact h1
  | Un d c op a =>
    simp only [execInst, Option.some.injEq] at hs
    subst hs; dsimp only at htr htw
    simp only [InstRegsEq, setReg, ↓reduceIte] at htr
    simp only [step_src] at hstep
    obtain ⟨_, -, hstep1⟩ := bind_eq_ok hstep
    obtain ⟨out, hout, hstep2⟩ := bind_eq_ok hstep1
    have h1 := filter_mode0_holds (evalUn c op (atomVal o sr (unArgCls op c) a)) hdst.1 hfs hout hfs
    rw [← htr] at h1
    split at hstep2
    · rename_i hcc
      simp only [Bool.and_eq_true, beq_iff_eq] at hcc
      obtain ⟨rfl, rfl⟩ := hcc
      obtain ⟨key, hkey, hstep3⟩ := bind_eq_ok hstep2
      split at hstep3
      · rename_i hnd
        obtain ⟨out1, hout1, hstep4⟩ := bind_eq_ok hstep3
        cases ok_inj' hstep4
        obtain ⟨hkey0, hkeyeq⟩ := resolve_spec hfs hat hkey
        simp only [Bool.not_eq_true', Bool.and_eq_false_iff, beq_eq_false_iff_ne] at hnd
        have hkey_eq' : evalKey o (setReg sr d (evalUn .L .Copy (atomVal o sr (unArgCls .Copy .L) a))) key =
            evalKey o sr key := by
          simp only [evalKey]
          split
          · rename_i hk0
            have hne : key.id ≠ d := by
              rcases hnd with h2 | h2
              · exact absurd hk0 h2
              · exact h2
            simp [setReg, i32_toNat_ne (hkey0 hk0) hdst.1 hne]
          · rfl
        have hnew : FactHolds o rb (setReg sr d (evalUn .L .Copy (atomVal o sr (unArgCls .Copy .L) a)))
            ts'.regs w (.Adr d key.kind key.id key.off) := by
          refine ⟨hdst.1, hkey0, ?_⟩
          simp only [setReg, ↓reduceIte]
          rw [hkey_eq', hkeyeq]; rfl
        exact add_fact_holds h1 hnew hout1
      · cases ok_inj' hstep3; exact h1
    · cases ok_inj' hstep2; exact h1
  | Par d c idx =>
    simp only [execInst, Option.some.injEq] at hs
    subst hs; dsimp only at htr htw
    simp only [setReg, ↓reduceIte] at htr
    simp only [step_src] at hstep
    obtain ⟨_, -, hstep⟩ := bind_eq_ok hstep
    obtain ⟨out, hout, hstep⟩ := bind_eq_ok hstep
    cases ok_inj' hstep
    rw [htr]
    exact filter_mode0_holds (maskC c (argVal args idx)) hdst.1 hfs hout hfs
  | Sel d c cond t e =>
    simp only [execInst, Option.some.injEq] at hs
    subst hs; dsimp only at htr htw
    simp only [setReg, ↓reduceIte] at htr
    simp only [step_src] at hstep
    obtain ⟨_, -, hstep⟩ := bind_eq_ok hstep
    obtain ⟨out, hout, hstep⟩ := bind_eq_ok hstep
    cases ok_inj' hstep
    rw [htr]
    exact filter_mode0_holds (selVal o sr c cond t e) hdst.1 hfs hout hfs

theorem step_fresh_spec {W : Type} {o : WorldOracle W} {rb : W → BitVec 64 → Option (BitVec 8)}
    {k : Std.I32} {sr tr : Nat → BitVec 64} {w : W} {fs fs' : Pion.Array LFact}
    {args : List (BitVec 64)} {inst : Inst} {d : Std.I32}
    (hrm : RegsMatch k sr tr) (hfs : FactsHold o rb sr tr w fs.val)
    (hd0 : 0 ≤ d.val) (hdnot : is_src k d = ok false) (hpd : pure_dst inst = ok d)
    (hstep : step_fresh k fs inst d = ok fs') :
    ∃ ts', execInst o args { regs := tr, world := w } inst = some ts' ∧
      ts'.world = w ∧ RegsMatch k sr ts'.regs ∧ FactsHold o rb sr ts'.regs w fs'.val := by
  have hdef := pure_dst_def hpd hd0
  obtain ⟨v, htex, hbytes⟩ := pure_def_exec o args { regs := tr, world := w } hdef
  unfold is_src at hdnot
  have hdge : k.val ≤ d.val := by
    have := ok_inj' hdnot
    simp only [Bool.and_eq_false_iff, decide_eq_false_iff_not, ge_iff_le, i32_le_iff, i32_lt_iff,
      i32_zero_val, not_le, not_lt] at this
    omega
  have hrm' : RegsMatch k sr (setReg tr d v) := by
    intro t ht
    simp only [setReg]
    have hne : t ≠ d.val.toNat := by omega
    rw [if_neg hne]
    exact hrm t ht
  unfold step_fresh at hstep
  obtain ⟨_, -, hstep⟩ := bind_eq_ok hstep
  obtain ⟨out, hout, hstep⟩ := bind_eq_ok hstep
  obtain ⟨p, hp, hstep⟩ := bind_eq_ok hstep
  cases ok_inj' hstep
  have h1 := filter_mode3_holds v hd0 hfs hout
  have h2 := loop_ok_inv
    (fun (q : Std.I32 × Pion.Array LFact) => step_fresh_loop0.body k fs inst d q.1 q.2)
    (fun q => 0 ≤ q.1.val ∧ q.1.val ≤ 8 ∧ FactsHold o rb sr (setReg tr d v) w q.2.val)
    (fun q => FactsHold o rb sr (setReg tr d v) w q.2.val)
    (by
      rintro ⟨j, acc⟩ cc ⟨hj0, hj8, hacc⟩ hc
      simp only at hj0 hj8 hacc hc
      unfold step_fresh_loop0.body at hc
      split at hc
      · rename_i hlt
        have hlt' : j.val < 8 := hlt
        obtain ⟨ib, hib, hc⟩ := bind_eq_ok hc
        obtain ⟨acc1, hacc1, hc⟩ := bind_eq_ok hc
        cases ok_inj' hc
        obtain ⟨hw, hb⟩ := hbytes k rb sr fs j ib hrm hfs hj0 hlt' hib
        have hnew : FactHolds o rb sr (setReg tr d v) w (.Fr d j ib) :=
          ⟨hd0, hw, fun bv hbv => by simp only [setReg, ↓reduceIte]; exact hb bv hbv⟩
        have hadd := i32_add_val j 1#i32 (by simp; omega) (by simp; omega)
        simp only [i32_one_val] at hadd
        dsimp only
        exact ⟨by omega, by omega, add_fact_holds hacc hnew hacc1⟩
      · cases ok_inj' hc; exact hacc)
    (0#i32, out) p hp ⟨by simp, by simp, h1⟩
  exact ⟨{ regs := setReg tr d v, world := w }, htex, rfl, hrm', h2⟩

/-! ## Syntactic equality checks: `inst_same`, `term_same`, `phis_same` -/

private instance : LawfulBEq MemWidth where
  eq_of_beq {a b} h := by cases a <;> cases b <;> first | rfl | cases h
  rfl {a} := by cases a <;> rfl

private instance : LawfulBEq Atom where
  eq_of_beq {a b} h := by
    cases a <;> cases b <;> first
      | cases h
      | (rename_i x y; exact congrArg Atom.Temp (i32_beq_eq.1 h))
      | (rename_i x y; exact congrArg Atom.Const (u64_beq_eq.1 h))
      | (rename_i x y x' y'
         have h' : (x == x' && y == y') = true := h
         simp only [Bool.and_eq_true, i32_beq_eq, u64_beq_eq] at h'
         rw [h'.1, h'.2])
  rfl {a} := by
    cases a with
    | Temp x => change (x == x) = true; simp
    | Const x => change (x == x) = true; simp
    | Sym x y => change (x == x && y == y) = true; simp

theorem call_args_same_eq {a b : Pion.Array CallArg} (h : call_args_same a b = ok true) :
    a.val = b.val := by
  unfold call_args_same at h
  obtain ⟨la, hla, h⟩ := bind_eq_ok h
  obtain ⟨lb, hlb, h⟩ := bind_eq_ok h
  obtain ⟨hla1, _⟩ := arr_length_ok hla
  obtain ⟨hlb1, _⟩ := arr_length_ok hlb
  split at h
  · cases ok_inj' h
  · rename_i hlen_eq
    have hle : a.val.length = b.val.length := by
      have : la = lb := Classical.byContradiction hlen_eq
      subst this; omega
    obtain ⟨s, hs, h⟩ := bind_eq_ok h
    have hloop := loop_ok_inv (fun i => call_args_same_loop0.body a b i)
      (fun i : Std.I32 => 0 ≤ i.val ∧ i.val ≤ a.val.length ∧
        ∀ m, m < i.val.toNat → a.val[m]? = b.val[m]?)
      (fun s => match s with
        | .inl r => r = false
        | .inr _ => ∀ m, m < a.val.length → a.val[m]? = b.val[m]?)
      (by
        intro i c ⟨hi0, hilen, hall⟩ hc
        unfold call_args_same_loop0.body at hc
        obtain ⟨l, hl, hc⟩ := bind_eq_ok hc
        obtain ⟨hl1, _⟩ := arr_length_ok hl
        split at hc
        · rename_i hlt
          have hlt' : i.val < a.val.length := by have : i.val < l.val := hlt; omega
          obtain ⟨ai, hai, hc⟩ := bind_eq_ok hc
          obtain ⟨bi, hbi, hc⟩ := bind_eq_ok hc
          obtain ⟨_, hail, haiv⟩ := arr_get_ok hai
          obtain ⟨_, hbil, hbiv⟩ := arr_get_ok hbi
          obtain ⟨diff, hdiff, hc⟩ := bind_eq_ok hc
          split at hc
          · cases ok_inj' hc; rfl
          · rename_i hndiff
            have hdifff : diff = false := by cases diff <;> simp_all
            subst hdifff
            cases ok_inj' hc
            have hcls : ai.cls = bi.cls := by
              split at hdiff
              · cases ok_inj' hdiff
              · rename_i hnc; simp only [bne_iff_ne, ne_eq, not_not] at hnc; exact hnc
            have harg : ai.arg = bi.arg := by
              split at hdiff
              · cases ok_inj' hdiff
              · obtain ⟨ai2, hai2, hdiff⟩ := bind_eq_ok hdiff
                obtain ⟨bi2, hbi2, hdiff⟩ := bind_eq_ok hdiff
                rw [hai] at hai2; cases ok_inj' hai2
                rw [hbi] at hbi2; cases ok_inj' hbi2
                have := ok_inj' hdiff
                have : ai.arg == bi.arg := by
                  cases hq : (ai.arg == bi.arg) <;> simp_all [bne]
                exact eq_of_beq this
            have heq : ai = bi := by cases ai; cases bi; simp only at hcls harg; subst hcls harg; rfl
            have hadd := i32_add_val i 1#i32 (by simp; omega) (by simp; omega)
            simp only [i32_one_val] at hadd
            refine ⟨by omega, by omega, fun m hm => ?_⟩
            by_cases hmi : m < i.val.toNat
            · exact hall m hmi
            · have hme : m = i.val.toNat := by omega
              subst hme
              rw [List.getElem?_eq_getElem hail, List.getElem?_eq_getElem hbil, haiv, hbiv, heq]
        · rename_i hge
          cases ok_inj' hc
          have hge' : ¬ (i.val < a.val.length) := by have : ¬ (i.val < l.val) := hge; omega
          intro m hm; exact hall m (by omega))
      0#i32 s hs ⟨by decide, by simp, fun m hm => by simp at hm⟩
    cases s with
    | inl r => have : r = false := hloop; subst this; cases ok_inj' h
    | inr _ =>
      apply List.ext_getElem hle
      intro m hma hmb
      have := hloop m hma
      rw [List.getElem?_eq_getElem hma, List.getElem?_eq_getElem hmb] at this
      exact Option.some.inj this

theorem inst_same_eq {a b : Inst} (h : inst_same a b = ok true) : a = b := by
  cases a <;> cases b <;> simp only [inst_same] at h <;> try (cases ok_inj' h)
  · have h' := ok_inj' h; simp only [Bool.and_eq_true, beq_iff_eq] at h'; rcases h' with ⟨⟨rfl, rfl⟩, rfl⟩; rfl
  · have h' := ok_inj' h; simp only [Bool.and_eq_true, beq_iff_eq] at h'; rcases h' with ⟨⟨⟨rfl, rfl⟩, rfl⟩, rfl⟩; rfl
  · have h' := ok_inj' h; simp only [Bool.and_eq_true, beq_iff_eq] at h'; rcases h' with ⟨⟨⟨⟨rfl, rfl⟩, rfl⟩, rfl⟩, rfl⟩; rfl
  · have h' := ok_inj' h; simp only [Bool.and_eq_true, beq_iff_eq] at h'; rcases h' with ⟨⟨⟨⟨rfl, rfl⟩, rfl⟩, rfl⟩, rfl⟩; rfl
  · have h' := ok_inj' h; simp only [Bool.and_eq_true, beq_iff_eq] at h'; rcases h' with ⟨⟨rfl, rfl⟩, rfl⟩; rfl
  · split at h
    · rename_i hc
      obtain ⟨ca, hca, h⟩ := bind_eq_ok h; cases ok_inj' h
      simp only [Bool.and_eq_true, beq_iff_eq] at hc
      rcases hc with ⟨⟨⟨rfl, rfl⟩, rfl⟩, rfl⟩
      have heq := call_args_same_eq hca
      cases ‹Pion.Array CallArg›; cases ‹Pion.Array CallArg›; simp only at heq; subst heq; rfl
    · cases ok_inj' h
  · have h' := ok_inj' h; simp only [Bool.and_eq_true, beq_iff_eq] at h'; rcases h' with ⟨⟨rfl, rfl⟩, rfl⟩; rfl
  · have h' := ok_inj' h; simp only [Bool.and_eq_true, beq_iff_eq] at h'; rcases h' with ⟨⟨⟨⟨rfl, rfl⟩, rfl⟩, rfl⟩, rfl⟩; rfl

theorem term_same_eq {a b : Term} (h : term_same a b = ok true) : a = b := by
  cases a <;> cases b <;> simp only [term_same] at h <;> try (cases ok_inj' h)
  · have h' := ok_inj' h; simp only [beq_iff_eq] at h'; subst h'; rfl
  · have h' := ok_inj' h; simp only [Bool.and_eq_true, beq_iff_eq] at h'; rcases h' with ⟨⟨rfl, rfl⟩, rfl⟩; rfl
  · have h' := ok_inj' h; simp only [Bool.and_eq_true, beq_iff_eq] at h'; rcases h' with ⟨⟨rfl, rfl⟩, rfl⟩; rfl
  · rfl

theorem phis_same_eq {a b : Pion.Array Phi} (h : phis_same a b = ok true) : a.val = b.val := by
  unfold phis_same at h
  obtain ⟨la, hla, h⟩ := bind_eq_ok h
  obtain ⟨lb, hlb, h⟩ := bind_eq_ok h
  obtain ⟨hla1, _⟩ := arr_length_ok hla
  obtain ⟨hlb1, _⟩ := arr_length_ok hlb
  split at h
  · cases ok_inj' h
  · rename_i hlen_eq
    have hle : a.val.length = b.val.length := by
      have : la = lb := Classical.byContradiction hlen_eq
      subst this; omega
    obtain ⟨s, hs, h⟩ := bind_eq_ok h
    have hloop := loop_ok_inv (fun i => phis_same_loop0.body a b i)
      (fun i : Std.I32 => 0 ≤ i.val ∧ i.val ≤ a.val.length ∧
        ∀ m, m < i.val.toNat → a.val[m]? = b.val[m]?)
      (fun s => match s with
        | .inl r => r = false
        | .inr _ => ∀ m, m < a.val.length → a.val[m]? = b.val[m]?)
      (by
        intro i c ⟨hi0, hilen, hall⟩ hc
        unfold phis_same_loop0.body at hc
        obtain ⟨l, hl, hc⟩ := bind_eq_ok hc
        obtain ⟨hl1, _⟩ := arr_length_ok hl
        split at hc
        · rename_i hlt
          have hlt' : i.val < a.val.length := by have : i.val < l.val := hlt; omega
          obtain ⟨ai, hai, hc1⟩ := bind_eq_ok hc
          obtain ⟨bi, hbi, hc2⟩ := bind_eq_ok hc1
          obtain ⟨_, hail, haiv⟩ := arr_get_ok hai
          obtain ⟨_, hbil, hbiv⟩ := arr_get_ok hbi
          obtain ⟨d1, hd1, hc3⟩ := bind_eq_ok hc2
          obtain ⟨d2, hd2, hc4⟩ := bind_eq_ok hc3
          split at hc4
          · cases ok_inj' hc4; rfl
          · rename_i hnd2
            have hd2f : d2 = false := by cases d2 <;> simp_all
            subst hd2f
            have hd1f : d1 = false := by
              split at hd2
              · cases ok_inj' hd2
              · rename_i h; cases d1 <;> simp_all
            subst hd1f
            have hdst : ai.dst = bi.dst := by
              split at hd1
              · cases ok_inj' hd1
              · rename_i h; exact Classical.byContradiction h
            have hcls : ai.cls = bi.cls := by
              split at hd1
              · cases ok_inj' hd1
              · obtain ⟨ai2, hai2, hd1a⟩ := bind_eq_ok hd1
                obtain ⟨bi2, hbi2, hd1b⟩ := bind_eq_ok hd1a
                rw [hai] at hai2; cases ok_inj' hai2
                rw [hbi] at hbi2; cases ok_inj' hbi2
                have := ok_inj' hd1b
                cases hq : (ai.cls == bi.cls) <;> simp_all [bne]
            have hal : ai.arms.val.length = bi.arms.val.length := by
              simp only [Bool.false_eq_true, ↓reduceIte] at hd2
              obtain ⟨ai2, hai2, hd2a⟩ := bind_eq_ok hd2
              obtain ⟨la2, hla2, hd2b⟩ := bind_eq_ok hd2a
              obtain ⟨bi2, hbi2, hd2c⟩ := bind_eq_ok hd2b
              obtain ⟨lb2, hlb2, hd2d⟩ := bind_eq_ok hd2c
              rw [hai] at hai2; cases ok_inj' hai2
              rw [hbi] at hbi2; cases ok_inj' hbi2
              obtain ⟨hla21, _⟩ := arr_length_ok hla2
              obtain ⟨hlb21, _⟩ := arr_length_ok hlb2
              have := ok_inj' hd2d
              have he : la2 = lb2 := by
                have : ¬ ((la2 != lb2) = true) := by simp [this]
                rw [i32_bne_eq, not_not] at this; exact this
              subst he; omega
            obtain ⟨s1, hs1, hc5⟩ := bind_eq_ok hc4
            have hinner := loop_ok_inv (fun j => phis_same_loop1.body a i b j)
              (fun j : Std.I32 => 0 ≤ j.val ∧ j.val ≤ ai.arms.val.length ∧
                ∀ n, n < j.val.toNat → ai.arms.val[n]? = bi.arms.val[n]?)
              (fun s1 => match s1 with
                | .inl r => r = false
                | .inr _ => ∀ n, n < ai.arms.val.length → ai.arms.val[n]? = bi.arms.val[n]?)
              (by
                intro j c1 ⟨hj0, hjlen, hallj⟩ hc1
                unfold phis_same_loop1.body at hc1
                obtain ⟨ai2, hai2, hc1⟩ := bind_eq_ok hc1
                rw [hai] at hai2; cases ok_inj' hai2
                obtain ⟨la2, hla2, hc1⟩ := bind_eq_ok hc1
                obtain ⟨hla21, _⟩ := arr_length_ok hla2
                split at hc1
                · rename_i hltj
                  have hltj' : j.val < ai.arms.val.length := by have : j.val < la2.val := hltj; omega
                  obtain ⟨ai3, hai3, hc1⟩ := bind_eq_ok hc1
                  rw [hai] at hai3; cases ok_inj' hai3
                  obtain ⟨aa, haa, hc1⟩ := bind_eq_ok hc1
                  obtain ⟨bi3, hbi3, hc1⟩ := bind_eq_ok hc1
                  rw [hbi] at hbi3; cases ok_inj' hbi3
                  obtain ⟨ba, hba, hc1⟩ := bind_eq_ok hc1
                  obtain ⟨_, haal, haav⟩ := arr_get_ok haa
                  obtain ⟨_, hbal, hbav⟩ := arr_get_ok hba
                  obtain ⟨dj, hdj, hc1⟩ := bind_eq_ok hc1
                  split at hc1
                  · cases ok_inj' hc1; rfl
                  · rename_i hndj
                    have hdjf : dj = false := by cases dj <;> simp_all
                    subst hdjf
                    cases ok_inj' hc1
                    have hpred : aa.pred = ba.pred := by
                      split at hdj
                      · cases ok_inj' hdj
                      · rename_i h; exact Classical.byContradiction h
                    have hval : aa.value = ba.value := by
                      split at hdj
                      · cases ok_inj' hdj
                      · obtain ⟨ai4, hai4, hdj⟩ := bind_eq_ok hdj
                        rw [hai] at hai4; cases ok_inj' hai4
                        obtain ⟨aa2, haa2, hdj⟩ := bind_eq_ok hdj
                        rw [haa] at haa2; cases ok_inj' haa2
                        obtain ⟨bi4, hbi4, hdj⟩ := bind_eq_ok hdj
                        rw [hbi] at hbi4; cases ok_inj' hbi4
                        obtain ⟨ba2, hba2, hdj⟩ := bind_eq_ok hdj
                        rw [hba] at hba2; cases ok_inj' hba2
                        have := ok_inj' hdj
                        have : (aa.value == ba.value) = true := by
                          cases hq : (aa.value == ba.value) <;> simp_all [bne]
                        exact eq_of_beq this
                    have heqa : aa = ba := by cases aa; cases ba; simp only at hpred hval; subst hpred hval; rfl
                    have haddj := i32_add_val j 1#i32 (by simp; omega) (by simp; omega)
                    simp only [i32_one_val] at haddj
                    refine ⟨by omega, by omega, fun n hn => ?_⟩
                    by_cases hnj : n < j.val.toNat
                    · exact hallj n hnj
                    · have hne : n = j.val.toNat := by omega
                      subst hne
                      rw [List.getElem?_eq_getElem haal, List.getElem?_eq_getElem hbal, haav, hbav, heqa]
                · rename_i hgej
                  cases ok_inj' hc1
                  have hgej' : ¬ (j.val < ai.arms.val.length) := by have : ¬ (j.val < la2.val) := hgej; omega
                  intro n hn; exact hallj n (by omega))
              0#i32 s1 hs1 ⟨by decide, by simp, fun n hn => by simp at hn⟩
            cases s1 with
            | inl r1 => cases ok_inj' hc5; exact hinner
            | inr _ =>
              cases ok_inj' hc5
              have harms : ai.arms.val = bi.arms.val := by
                apply List.ext_getElem hal
                intro n hna hnb
                have := hinner n hna
                rw [List.getElem?_eq_getElem hna, List.getElem?_eq_getElem hnb] at this
                exact Option.some.inj this
              have heqphi : ai = bi := by
                cases ai; cases bi; simp only at hdst hcls harms
                subst hdst hcls
                rename_i a1 a2; cases a1; cases a2; simp only at harms; subst harms; rfl
              have hadd := i32_add_val i 1#i32 (by simp; omega) (by simp; omega)
              simp only [i32_one_val] at hadd
              refine ⟨by omega, by omega, fun m hm => ?_⟩
              by_cases hmi : m < i.val.toNat
              · exact hall m hmi
              · have hme : m = i.val.toNat := by omega
                subst hme
                rw [List.getElem?_eq_getElem hail, List.getElem?_eq_getElem hbil, haiv, hbiv, heqphi]
        · rename_i hge
          cases ok_inj' hc
          have hge' : ¬ (i.val < a.val.length) := by have : ¬ (i.val < l.val) := hge; omega
          intro m hm; exact hall m (by omega))
      0#i32 s hs ⟨by decide, by simp, fun m hm => by simp at hm⟩
    cases s with
    | inl r => have : r = false := hloop; subst this; cases ok_inj' h
    | inr _ =>
      apply List.ext_getElem hle
      intro m hma hmb
      have := hloop m hma
      rw [List.getElem?_eq_getElem hma, List.getElem?_eq_getElem hmb] at this
      exact Option.some.inj this

/-! ## `wf_code` soundness for `LoadWF` -/

private theorem atom_ok_true {nt : Std.I32} {a : Atom} (h : atom_ok nt a = ok true) : AtomOK nt a := by
  cases a with
  | Temp t =>
    simp only [atom_ok, temp_ok] at h
    obtain ⟨b, hb, h⟩ := bind_eq_ok h; cases ok_inj' h
    have := ok_inj' hb
    simp only [Bool.and_eq_true, decide_eq_true_eq, ge_iff_le, i32_le_iff, i32_lt_iff, i32_zero_val] at this
    exact this
  | _ => trivial

private theorem inst_atoms_ok_true {nt : Std.I32} {inst : Inst} (h : inst_atoms_ok nt inst = ok true) :
    InstAtomsOK nt inst := by
  cases inst with
  | Par _ _ _ => trivial
  | Alloc _ _ _ => trivial
  | Un _ _ _ a =>
    simp only [inst_atoms_ok] at h
    obtain ⟨b, hb, h⟩ := bind_eq_ok h; cases ok_inj' h
    exact atom_ok_true hb
  | Load _ _ _ _ a =>
    simp only [inst_atoms_ok] at h
    obtain ⟨b, hb, h⟩ := bind_eq_ok h; cases ok_inj' h
    exact atom_ok_true hb
  | Bin _ _ _ a b =>
    simp only [inst_atoms_ok] at h
    obtain ⟨b1, hb1, h⟩ := bind_eq_ok h
    split at h
    · rename_i h1; obtain ⟨b2, hb2, h⟩ := bind_eq_ok h; cases ok_inj' h
      exact ⟨atom_ok_true (by simpa [h1] using hb1), atom_ok_true hb2⟩
    · cases ok_inj' h
  | Store _ v a =>
    simp only [inst_atoms_ok] at h
    obtain ⟨b1, hb1, h⟩ := bind_eq_ok h
    split at h
    · rename_i h1; obtain ⟨b2, hb2, h⟩ := bind_eq_ok h; cases ok_inj' h
      exact ⟨atom_ok_true (by simpa [h1] using hb1), atom_ok_true hb2⟩
    · cases ok_inj' h
  | Call _ _ _ c args =>
    simp only [inst_atoms_ok] at h
    obtain ⟨b1, hb1, h⟩ := bind_eq_ok h
    split at h
    · cases ok_inj' h
    · rename_i h1
      have h1t : b1 = true := by cases b1 <;> simp_all
      subst h1t
      obtain ⟨l, hl, h⟩ := bind_eq_ok h
      obtain ⟨hl1, _⟩ := arr_length_ok hl
      obtain ⟨s, hs, h⟩ := bind_eq_ok h
      have hloop := loop_ok_inv (fun i => inst_atoms_ok_loop0.body l args nt i)
        (fun i : Std.I32 => 0 ≤ i.val ∧ i.val ≤ args.val.length ∧
          ∀ m (hm : m < args.val.length), m < i.val.toNat → AtomOK nt args.val[m].arg)
        (fun s => match s with
          | .inl r => r = false
          | .inr _ => ∀ ca ∈ args.val, AtomOK nt ca.arg)
        (by
          intro i cc ⟨hi0, hilen, hall⟩ hc
          unfold inst_atoms_ok_loop0.body at hc
          split at hc
          · rename_i hlt
            have hlt' : i.val < args.val.length := by have : i.val < l.val := hlt; omega
            obtain ⟨x, hx, hc⟩ := bind_eq_ok hc
            obtain ⟨_, hxl, hxv⟩ := arr_get_ok hx
            obtain ⟨b2, hb2, hc⟩ := bind_eq_ok hc
            split at hc
            · cases ok_inj' hc; rfl
            · rename_i hb2t
              have hb2t' : b2 = true := by cases b2 <;> simp_all
              subst hb2t'
              cases ok_inj' hc
              have hadd := i32_add_val i 1#i32 (by simp; omega) (by simp; omega)
              simp only [i32_one_val] at hadd
              refine ⟨by omega, by omega, fun m hm hmi => ?_⟩
              by_cases h1 : m < i.val.toNat
              · exact hall m hm h1
              · have hme : m = i.val.toNat := by omega
                subst hme; rw [hxv]; exact atom_ok_true hb2
          · rename_i hge
            cases ok_inj' hc
            have hge' : ¬ (i.val < args.val.length) := by have : ¬ (i.val < l.val) := hge; omega
            intro ca hca
            obtain ⟨m, hm, rfl⟩ := List.getElem_of_mem hca
            exact hall m hm (by omega))
        0#i32 s hs ⟨by decide, by simp, fun _ _ hm => by simp at hm⟩
      cases s with
      | inl r => have : r = false := hloop; subst this; cases ok_inj' h
      | inr _ => exact ⟨atom_ok_true hb1, hloop⟩
  | Sel _ _ c t e =>
    simp only [inst_atoms_ok] at h
    obtain ⟨b1, hb1, h⟩ := bind_eq_ok h
    obtain ⟨b12, hb12, h⟩ := bind_eq_ok h
    split at h
    · rename_i hb12t
      obtain ⟨b3, hb3, h⟩ := bind_eq_ok h; cases ok_inj' h
      split at hb12
      · rename_i hb1t
        obtain ⟨b2, hb2, hb12⟩ := bind_eq_ok hb12
        have hb2t : b2 = true := by rw [← ok_inj' hb12] at hb12t; exact hb12t
        exact ⟨atom_ok_true (by simpa [hb1t] using hb1), atom_ok_true (by simpa [hb2t] using hb2), atom_ok_true hb3⟩
      · cases ok_inj' hb12; cases hb12t
    · cases ok_inj' h

private theorem dst_ok_true' {nt : Std.I32} {inst : Inst} (h : dst_ok nt inst = ok true) :
    DstOK' nt inst := by
  have htok : ∀ d, temp_ok nt d = ok true → 0 ≤ d.val ∧ d.val < nt.val := by
    intro d hd; simp only [temp_ok] at hd
    have := ok_inj' hd
    simp only [Bool.and_eq_true, decide_eq_true_eq, ge_iff_le, i32_le_iff, i32_lt_iff, i32_zero_val] at this
    exact this
  cases inst <;> simp only [dst_ok] at h
  · obtain ⟨b, hb, h⟩ := bind_eq_ok h; cases ok_inj' h; exact htok _ hb
  · obtain ⟨b, hb, h⟩ := bind_eq_ok h; cases ok_inj' h; exact htok _ hb
  · obtain ⟨b, hb, h⟩ := bind_eq_ok h; cases ok_inj' h; exact htok _ hb
  · obtain ⟨b, hb, h⟩ := bind_eq_ok h; cases ok_inj' h; exact htok _ hb
  · trivial
  · intro hh
    simp only [hh, Bool.not_true, Bool.false_eq_true, ↓reduceIte] at h
    obtain ⟨b, hb, h⟩ := bind_eq_ok h; cases ok_inj' h; exact htok _ hb
  · obtain ⟨b, hb, h⟩ := bind_eq_ok h; cases ok_inj' h; exact htok _ hb
  · obtain ⟨b, hb, h⟩ := bind_eq_ok h; cases ok_inj' h; exact htok _ hb

private theorem dsts_ok_sound' {f : Func} (h : dsts_ok f = ok true) :
    ∀ (b : Nat) (B : Block), f.blocks.val[b]? = some B → ∀ inst ∈ B.insts.val, DstOK' f.ntemps inst := by
  unfold dsts_ok at h
  obtain ⟨nb, hnb, h⟩ := bind_eq_ok h
  obtain ⟨hnb1, _⟩ := arr_length_ok hnb
  obtain ⟨s, hs, h⟩ := bind_eq_ok h
  have hloop := loop_ok_inv (fun i => dsts_ok_loop0.body nb f.blocks f i)
    (fun i : Std.I32 => 0 ≤ i.val ∧ i.val ≤ f.blocks.val.length ∧
      ∀ (b : Nat) (B : Block), b < i.val.toNat → f.blocks.val[b]? = some B → ∀ inst ∈ B.insts.val, DstOK' f.ntemps inst)
    (fun s => match s with
      | .inl r => r = false
      | .inr _ => ∀ (b : Nat) (B : Block), f.blocks.val[b]? = some B → ∀ inst ∈ B.insts.val, DstOK' f.ntemps inst)
    (by
      intro i c ⟨hi0, hilen, hall⟩ hc
      unfold dsts_ok_loop0.body at hc
      split at hc
      · rename_i hlt
        have hlt' : i.val < f.blocks.val.length := by have : i.val < nb.val := hlt; omega
        obtain ⟨blk, hblk, hc⟩ := bind_eq_ok hc
        obtain ⟨_, hbl, hbv⟩ := arr_get_ok hblk
        obtain ⟨ni, hni, hc⟩ := bind_eq_ok hc
        obtain ⟨hni1, _⟩ := arr_length_ok hni
        obtain ⟨s1, hs1, hc⟩ := bind_eq_ok hc
        have hinner := loop_ok_inv (fun j => dsts_ok_loop1.body ni blk.insts f j)
          (fun j : Std.I32 => 0 ≤ j.val ∧ j.val ≤ blk.insts.val.length ∧
            ∀ m (hm : m < blk.insts.val.length), m < j.val.toNat → DstOK' f.ntemps blk.insts.val[m])
          (fun s1 => match s1 with
            | .inl r => r = false
            | .inr _ => ∀ inst ∈ blk.insts.val, DstOK' f.ntemps inst)
          (by
            intro j c1 ⟨hj0, hjlen, hallj⟩ hc1
            unfold dsts_ok_loop1.body at hc1
            split at hc1
            · rename_i hltj
              have hltj' : j.val < blk.insts.val.length := by have : j.val < ni.val := hltj; omega
              obtain ⟨inst, hinst, hc1⟩ := bind_eq_ok hc1
              obtain ⟨_, hil, hiv⟩ := arr_get_ok hinst
              obtain ⟨ok1, hok1, hc1⟩ := bind_eq_ok hc1
              split at hc1
              · cases ok_inj' hc1; rfl
              · rename_i hokt
                have hokt' : ok1 = true := by cases ok1 <;> simp_all
                subst hokt'
                cases ok_inj' hc1
                have haddj := i32_add_val j 1#i32 (by simp; omega) (by simp; omega)
                simp only [i32_one_val] at haddj
                refine ⟨by omega, by omega, fun m hm hmj => ?_⟩
                by_cases h1 : m < j.val.toNat
                · exact hallj m hm h1
                · have hme : m = j.val.toNat := by omega
                  subst hme; rw [hiv]; exact dst_ok_true' hok1
            · rename_i hgej
              cases ok_inj' hc1
              have hgej' : ¬ (j.val < blk.insts.val.length) := by have : ¬ (j.val < ni.val) := hgej; omega
              intro inst hinst
              obtain ⟨m, hm, rfl⟩ := List.getElem_of_mem hinst
              exact hallj m hm (by omega))
          0#i32 s1 hs1 ⟨by decide, by simp, fun _ _ hm => by simp at hm⟩
        cases s1 with
        | inl r1 => cases ok_inj' hc; exact hinner
        | inr _ =>
          cases ok_inj' hc
          have hadd := i32_add_val i 1#i32 (by simp; omega) (by simp; omega)
          simp only [i32_one_val] at hadd
          refine ⟨by omega, by omega, fun b B hbi hB => ?_⟩
          by_cases h1 : b < i.val.toNat
          · exact hall b B h1 hB
          · have hbe : b = i.val.toNat := by omega
            subst hbe
            rw [List.getElem?_eq_getElem hbl, hbv] at hB
            cases hB; exact hinner
      · rename_i hge
        cases ok_inj' hc
        have hge' : ¬ (i.val < f.blocks.val.length) := by have : ¬ (i.val < nb.val) := hge; omega
        intro b B hB
        have hbl : b < f.blocks.val.length := by
          by_contra hc'; rw [List.getElem?_eq_none (by omega)] at hB; cases hB
        exact hall b B (by omega) hB)
    0#i32 s hs ⟨by decide, by simp, fun _ _ h0 => by simp at h0⟩
  cases s with
  | inl r => have : r = false := hloop; subst this; cases ok_inj' h
  | inr _ => exact hloop

theorem wf_code_load_wf {f : Func} (h : wf_code f = ok 0#i32) : LoadWF f := by
  unfold wf_code at h
  obtain ⟨nb, hnb, h⟩ := bind_eq_ok h
  obtain ⟨hnb1, hnb2⟩ := arr_length_ok hnb
  split at h
  · exact absurd (ok_inj' h) (by decide)
  rename_i hnb0
  have hpos : 0 < f.blocks.val.length := by
    rcases Nat.eq_zero_or_pos f.blocks.val.length with h0 | h0
    · exact absurd (i32_eq_of_val' (by rw [hnb1, h0]; rfl)) hnb0
    · exact h0
  split at h
  · exact absurd (ok_inj' h) (by decide)
  rename_i hntn
  have hnt0 : 0 ≤ f.ntemps.val := by
    simp only [Bool.or_eq_true, decide_eq_true_eq, i32_lt_iff, i32_zero_val, not_or, not_lt] at hntn
    exact hntn.1
  obtain ⟨td, htd, h⟩ := bind_eq_ok h
  split at h
  · exact absurd (ok_inj' h) (by decide)
  rename_i htdt
  have htd1 : td = true := by cases td <;> simp_all
  subst htd1
  have hdsts := dsts_ok_sound' htd
  obtain ⟨s, hs, h⟩ := bind_eq_ok h
  have hloop := loop_ok_inv
    (fun (q : Std.I32 × Pion.Array Std.I32) => wf_code_loop0.body nb f f.ntemps q.1 q.2)
    (fun q => 0 ≤ q.1.val ∧ q.1.val ≤ f.blocks.val.length ∧
      ∀ b B, b < q.1.val.toNat → f.blocks.val[b]? = some B →
        (b = 0 → B.phis.val = []) ∧
        (∀ p ∈ B.phis.val, 0 ≤ p.dst.val ∧ p.dst.val < f.ntemps.val ∧
          ∀ arm ∈ p.arms.val, AtomOK f.ntemps arm.value) ∧
        (∀ inst ∈ B.insts.val, InstAtomsOK f.ntemps inst) ∧
        TermAtomsOK f.ntemps B.term)
    (fun s => match s with
      | .inl r => r ≠ 0#i32
      | .inr _ => ∀ b B, f.blocks.val[b]? = some B →
        (b = 0 → B.phis.val = []) ∧
        (∀ p ∈ B.phis.val, 0 ≤ p.dst.val ∧ p.dst.val < f.ntemps.val ∧
          ∀ arm ∈ p.arms.val, AtomOK f.ntemps arm.value) ∧
        (∀ inst ∈ B.insts.val, InstAtomsOK f.ntemps inst) ∧
        TermAtomsOK f.ntemps B.term)
    (by
      rintro ⟨b, defs⟩ c ⟨hb0, hblen, hall⟩ hc
      simp only at hb0 hblen hall hc
      unfold wf_code_loop0.body at hc
      split at hc
      · rename_i hlt
        have hlt' : b.val < f.blocks.val.length := by have : b.val < nb.val := hlt; omega
        obtain ⟨B, hB, hc⟩ := bind_eq_ok hc
        obtain ⟨_, hBl, hBv⟩ := arr_get_ok hB
        split at hc
        · cases ok_inj' hc; dsimp only; decide
        obtain ⟨e0, he0, hc⟩ := bind_eq_ok hc
        split at hc
        · cases ok_inj' hc; dsimp only; decide
        rename_i he0f
        have hent : b.val.toNat = 0 → B.phis.val = [] := by
          intro hbzero
          have hb0' : b = 0#i32 := i32_eq_of_val' (by simp; omega)
          subst hb0'
          simp only [↓reduceIte] at he0
          obtain ⟨B', hB', he0⟩ := bind_eq_ok he0
          rw [hB] at hB'; cases ok_inj' hB'
          obtain ⟨lp, hlp, he0⟩ := bind_eq_ok he0
          obtain ⟨hlp1, _⟩ := arr_length_ok hlp
          have : ¬ (lp.val > 0) := by
            have := ok_inj' he0
            cases e0 <;> simp_all
          exact List.eq_nil_of_length_eq_zero (by omega)
        obtain ⟨B1, hB1, hc⟩ := bind_eq_ok hc; rw [hB] at hB1; cases ok_inj' hB1
        obtain ⟨n1, hn1, hc⟩ := bind_eq_ok hc
        obtain ⟨hn11, _⟩ := arr_length_ok hn1
        obtain ⟨s1, hs1, hc⟩ := bind_eq_ok hc
        have hphis := loop_ok_inv
          (fun (q : Std.I32 × Pion.Array Std.I32) => wf_code_loop1.body n1 B.phis f.ntemps nb q.1 q.2)
          (fun q => 0 ≤ q.1.val ∧ q.1.val ≤ B.phis.val.length ∧
            ∀ m (hm : m < B.phis.val.length), m < q.1.val.toNat →
              0 ≤ B.phis.val[m].dst.val ∧ B.phis.val[m].dst.val < f.ntemps.val ∧
              ∀ arm ∈ B.phis.val[m].arms.val, AtomOK f.ntemps arm.value)
          (fun s1 => match s1 with
            | .inl r => r ≠ 0#i32
            | .inr _ => ∀ p ∈ B.phis.val, 0 ≤ p.dst.val ∧ p.dst.val < f.ntemps.val ∧
              ∀ arm ∈ p.arms.val, AtomOK f.ntemps arm.value)
          (by
            rintro ⟨i, df⟩ c1 ⟨hi0, hilen, hallp⟩ hc1
            simp only at hi0 hilen hallp hc1
            unfold wf_code_loop1.body at hc1
            split at hc1
            · rename_i hlti
              have hlti' : i.val < B.phis.val.length := by have : i.val < n1.val := hlti; omega
              obtain ⟨phi, hphi, hc1⟩ := bind_eq_ok hc1
              obtain ⟨_, hphil, hphiv⟩ := arr_get_ok hphi
              obtain ⟨okd, hokd, hc1⟩ := bind_eq_ok hc1
              split at hc1
              · cases ok_inj' hc1; dsimp only; decide
              rename_i hokdt
              have hokdt' : okd = true := by cases okd <;> simp_all
              subst hokdt'
              have hpdst : 0 ≤ phi.dst.val ∧ phi.dst.val < f.ntemps.val := by
                simp only [temp_ok] at hokd
                have := ok_inj' hokd
                simp only [Bool.and_eq_true, decide_eq_true_eq, ge_iff_le, i32_le_iff, i32_lt_iff, i32_zero_val] at this
                exact this
              obtain ⟨_, -, hc1⟩ := bind_eq_ok hc1
              obtain ⟨_, -, hc1⟩ := bind_eq_ok hc1
              obtain ⟨n2, hn2, hc1⟩ := bind_eq_ok hc1
              obtain ⟨hn21, _⟩ := arr_length_ok hn2
              obtain ⟨s2, hs2, hc1⟩ := bind_eq_ok hc1
              have harms := loop_ok_inv (fun j => wf_code_loop2.body n2 phi.arms nb f.ntemps j)
                (fun j : Std.I32 => 0 ≤ j.val ∧ j.val ≤ phi.arms.val.length ∧
                  ∀ m (hm : m < phi.arms.val.length), m < j.val.toNat → AtomOK f.ntemps phi.arms.val[m].value)
                (fun s2 => match s2 with
                  | .inl r => r ≠ 0#i32
                  | .inr _ => ∀ arm ∈ phi.arms.val, AtomOK f.ntemps arm.value)
                (by
                  intro j c2 ⟨hj0, hjlen, halla⟩ hc2
                  unfold wf_code_loop2.body at hc2
                  split at hc2
                  · rename_i hltj
                    have hltj' : j.val < phi.arms.val.length := by have : j.val < n2.val := hltj; omega
                    obtain ⟨arm, harm, hc2⟩ := bind_eq_ok hc2
                    obtain ⟨_, harml, harmv⟩ := arr_get_ok harm
                    split at hc2
                    · cases ok_inj' hc2; dsimp only; decide
                    obtain ⟨oka, hoka, hc2⟩ := bind_eq_ok hc2
                    split at hc2
                    · cases ok_inj' hc2; dsimp only; decide
                    rename_i hokat
                    have hokat' : oka = true := by cases oka <;> simp_all
                    subst hokat'
                    cases ok_inj' hc2
                    have haddj := i32_add_val j 1#i32 (by simp; omega) (by simp; omega)
                    simp only [i32_one_val] at haddj
                    refine ⟨by omega, by omega, fun m hm hmj => ?_⟩
                    by_cases h1 : m < j.val.toNat
                    · exact halla m hm h1
                    · have hme : m = j.val.toNat := by omega
                      subst hme; rw [harmv]; exact atom_ok_true hoka
                  · rename_i hgej
                    cases ok_inj' hc2
                    have hgej' : ¬ (j.val < phi.arms.val.length) := by have : ¬ (j.val < n2.val) := hgej; omega
                    intro arm harm
                    obtain ⟨m, hm, rfl⟩ := List.getElem_of_mem harm
                    exact halla m hm (by omega))
                0#i32 s2 hs2 ⟨by decide, by simp, fun _ _ hm => by simp at hm⟩
              cases s2 with
              | inl r2 => cases ok_inj' hc1; exact harms
              | inr _ =>
                cases ok_inj' hc1
                have haddi := i32_add_val i 1#i32 (by simp; omega) (by simp; omega)
                simp only [i32_one_val] at haddi
                dsimp only
                refine ⟨by omega, by omega, fun m hm hmi => ?_⟩
                by_cases h1 : m < i.val.toNat
                · exact hallp m hm h1
                · have hme : m = i.val.toNat := by omega
                  subst hme; rw [hphiv]; exact ⟨hpdst.1, hpdst.2, harms⟩
            · rename_i hgei
              cases ok_inj' hc1
              have hgei' : ¬ (i.val < B.phis.val.length) := by have : ¬ (i.val < n1.val) := hgei; omega
              intro p hp
              obtain ⟨m, hm, rfl⟩ := List.getElem_of_mem hp
              exact hallp m hm (by omega))
          (0#i32, defs) s1 hs1 ⟨by simp, by simp, fun _ _ hm => by simp at hm⟩
        cases s1 with
        | inl r1 => cases ok_inj' hc; exact hphis
        | inr p1 =>
          obtain ⟨_, defs1⟩ := p1
          obtain ⟨B2, hB2, hc⟩ := bind_eq_ok hc; rw [hB] at hB2; cases ok_inj' hB2
          obtain ⟨n3, hn3, hc⟩ := bind_eq_ok hc
          obtain ⟨hn31, _⟩ := arr_length_ok hn3
          obtain ⟨s3, hs3, hc⟩ := bind_eq_ok hc
          have hinsts := loop_ok_inv
            (fun (q : Std.I32 × Bool × Pion.Array Std.I32) => wf_code_loop3.body n3 B.insts b f f.ntemps q.1 q.2.1 q.2.2)
            (fun q => 0 ≤ q.1.val ∧ q.1.val ≤ B.insts.val.length ∧
              ∀ m (hm : m < B.insts.val.length), m < q.1.val.toNat → InstAtomsOK f.ntemps B.insts.val[m])
            (fun s3 => match s3 with
              | .inl r => r ≠ 0#i32
              | .inr _ => ∀ inst ∈ B.insts.val, InstAtomsOK f.ntemps inst)
            (by
              rintro ⟨i, seen, df⟩ c3 ⟨hi0, hilen, halli⟩ hc3
              simp only at hi0 hilen halli hc3
              unfold wf_code_loop3.body at hc3
              split at hc3
              · rename_i hlti
                have hlti' : i.val < B.insts.val.length := by have : i.val < n3.val := hlti; omega
                obtain ⟨inst, hinst, hc3⟩ := bind_eq_ok hc3
                obtain ⟨_, hil, hiv⟩ := arr_get_ok hinst
                obtain ⟨sp, hsp, hc3⟩ := bind_eq_ok hc3
                cases sp with
                | inl rp =>
                  cases ok_inj' hc3
                  cases inst with
                  | Par _ _ _ =>
                    simp only at hsp
                    split at hsp
                    · cases ok_inj' hsp; dsimp only; decide
                    · split at hsp
                      · cases ok_inj' hsp; dsimp only; decide
                      · cases ok_inj' hsp
                  | _ => simp only at hsp; cases ok_inj' hsp
                | inr _ =>
                  obtain ⟨oki, hoki, hc3⟩ := bind_eq_ok hc3
                  split at hc3
                  · cases ok_inj' hc3; dsimp only; decide
                  rename_i hokit
                  have hokit' : oki = true := by cases oki <;> simp_all
                  subst hokit'
                  obtain ⟨d, -, hc3⟩ := bind_eq_ok hc3
                  obtain ⟨sd, hsd, hc3⟩ := bind_eq_ok hc3
                  cases sd with
                  | inl rd =>
                    cases ok_inj' hc3
                    split at hsd
                    · obtain ⟨_, -, hsd⟩ := bind_eq_ok hsd
                      split at hsd
                      · cases ok_inj' hsd; dsimp only; decide
                      · obtain ⟨_, -, hsd⟩ := bind_eq_ok hsd
                        obtain ⟨_, -, hsd⟩ := bind_eq_ok hsd
                        cases ok_inj' hsd
                    · cases ok_inj' hsd
                  | inr _ =>
                    cases ok_inj' hc3
                    have haddi := i32_add_val i 1#i32 (by simp; omega) (by simp; omega)
                    simp only [i32_one_val] at haddi
                    dsimp only
                    refine ⟨by omega, by omega, fun m hm hmi => ?_⟩
                    by_cases h1 : m < i.val.toNat
                    · exact halli m hm h1
                    · have hme : m = i.val.toNat := by omega
                      subst hme; rw [hiv]; exact inst_atoms_ok_true hoki
              · rename_i hgei
                cases ok_inj' hc3
                have hgei' : ¬ (i.val < B.insts.val.length) := by have : ¬ (i.val < n3.val) := hgei; omega
                intro inst hinst
                obtain ⟨m, hm, rfl⟩ := List.getElem_of_mem hinst
                exact halli m hm (by omega))
            (0#i32, false, defs1) s3 hs3 ⟨by simp, by simp, fun _ _ hm => by simp at hm⟩
          cases s3 with
          | inl r3 => cases ok_inj' hc; exact hinsts
          | inr p3 =>
            obtain ⟨B3, hB3, hc⟩ := bind_eq_ok hc; rw [hB] at hB3; cases ok_inj' hB3
            obtain ⟨st, hst, hc⟩ := bind_eq_ok hc
            cases st with
            | inl rt =>
              cases ok_inj' hc
              cases hbt : B.term with
              | Jmp _ =>
                rw [hbt] at hst; dsimp only at hst
                obtain ⟨_, -, hst⟩ := bind_eq_ok hst
                split at hst <;> cases ok_inj' hst; dsimp only; decide
              | Jnz _ _ _ =>
                rw [hbt] at hst; dsimp only at hst
                obtain ⟨_, -, hst⟩ := bind_eq_ok hst
                obtain ⟨_, -, hst⟩ := bind_eq_ok hst
                obtain ⟨_, -, hst⟩ := bind_eq_ok hst
                split at hst <;> cases ok_inj' hst; dsimp only; decide
              | Ret _ _ _ =>
                rw [hbt] at hst; dsimp only at hst
                obtain ⟨_, -, hst⟩ := bind_eq_ok hst
                split at hst <;> cases ok_inj' hst; dsimp only; decide
              | Hlt => rw [hbt] at hst; dsimp only at hst; cases ok_inj' hst
            | inr _ =>
              cases ok_inj' hc
              have hterm : TermAtomsOK f.ntemps B.term := by
                cases hbt : B.term with
                | Jmp _ => trivial
                | Hlt => trivial
                | Jnz a s1 s2 =>
                  rw [hbt] at hst; simp only at hst
                  obtain ⟨oka, hoka, hst⟩ := bind_eq_ok hst
                  obtain ⟨b30, hb30, hst⟩ := bind_eq_ok hst
                  obtain ⟨b32, hb32, hst⟩ := bind_eq_ok hst
                  split at hst
                  · cases ok_inj' hst
                  rename_i hb32f
                  have hb32f' : b32 = false := by cases b32 <;> simp_all
                  subst hb32f'
                  have hb30f : b30 = false := by
                    split at hb32
                    · cases ok_inj' hb32
                    · rename_i h; cases b30 <;> simp_all
                  subst hb30f
                  have hokat : oka = true := by
                    split at hb30
                    · cases ok_inj' hb30
                    · rename_i h; cases oka <;> simp_all
                  exact atom_ok_true (by simpa [hokat] using hoka)
                | Ret _ _ a =>
                  rw [hbt] at hst; simp only at hst
                  obtain ⟨oka, hoka, hst⟩ := bind_eq_ok hst
                  split at hst
                  · cases ok_inj' hst
                  rename_i hokat
                  have hokat' : oka = true := by cases oka <;> simp_all
                  exact atom_ok_true (by simpa [hokat'] using hoka)
              have haddb := i32_add_val b 1#i32 (by simp; omega) (by simp; omega)
              simp only [i32_one_val] at haddb
              dsimp only
              refine ⟨by omega, by omega, fun b' B' hb' hB' => ?_⟩
              by_cases h1 : b' < b.val.toNat
              · exact hall b' B' h1 hB'
              · have hbe : b' = b.val.toNat := by omega
                subst hbe
                rw [List.getElem?_eq_getElem hBl, hBv] at hB'
                cases hB'
                exact ⟨hent, hphis, hinsts, hterm⟩
      · rename_i hge
        cases ok_inj' hc
        have hge' : ¬ (b.val < f.blocks.val.length) := by have : ¬ (b.val < nb.val) := hge; omega
        intro b' B' hB'
        have hbl : b' < f.blocks.val.length := by
          by_contra hc'; rw [List.getElem?_eq_none (by omega)] at hB'; cases hB'
        exact hall b' B' (by omega) hB')
    (0#i32, Pion.Array.make f.ntemps 0#i32) s hs ⟨by simp, by simp, fun _ _ h0 => by simp at h0⟩
  cases s with
  | inl r =>
    have := ok_inj' h; subst this; exact absurd rfl hloop
  | inr _ =>
    exact ⟨hnt0, hpos, hnb2,
      fun B hB => (hloop 0 B hB).1 rfl,
      fun b B hB p hp => ⟨((hloop b B hB).2.1 p hp).1, ((hloop b B hB).2.1 p hp).2.1⟩,
      fun b B hB p hp arm harm => ((hloop b B hB).2.1 p hp).2.2 arm harm,
      hdsts,
      fun b B hB inst hinst => (hloop b B hB).2.2.1 inst hinst,
      fun b B hB => (hloop b B hB).2.2.2⟩

/-! ## `unique_preds` and `enter_facts` -/

private def HasEdgeTo (t : Term) (s : Nat) : Prop :=
  match t with
  | .Jmp d => 0 ≤ d.val ∧ d.val.toNat = s
  | .Jnz _ d1 d2 => (0 ≤ d1.val ∧ d1.val.toNat = s) ∨ (0 ≤ d2.val ∧ d2.val.toNat = s)
  | .Ret _ _ _ | .Hlt => False

private def UpInv (f : Func) (bound : Nat) (up : List Std.I32) : Prop :=
  up.length = f.blocks.val.length ∧
  ∀ (prev s : Nat) (Bp : Block),
    prev < bound → f.blocks.val[prev]? = some Bp → HasEdgeTo Bp.term s →
    s < up.length →
    up[s]? ≠ some (-1)#i32 ∧
    ∀ p : Std.I32, up[s]? = some p → 0 ≤ p.val → p.val.toNat = prev

private theorem add_pred_preserves {f : Func} {bound : Nat} {up up' : Pion.Array Std.I32}
    {s b : Std.I32} (hb : 0 ≤ b.val)
    (hinv : UpInv f bound up.val) (h : add_pred up s b = ok up') :
    UpInv f bound up'.val ∧
    (0 ≤ s.val → s.val.toNat < up'.val.length →
      up'.val[s.val.toNat]? ≠ some (-1)#i32 ∧
      ∀ p : Std.I32, up'.val[s.val.toNat]? = some p → 0 ≤ p.val → p.val.toNat = b.val.toNat) := by
  unfold add_pred at h
  obtain ⟨inb, hinb, h⟩ := bind_eq_ok h
  have hinb_iff : inb = true ↔ 0 ≤ s.val ∧ s.val.toNat < up.val.length := by
    split at hinb
    · rename_i hs0
      obtain ⟨l, hl, hinb⟩ := bind_eq_ok hinb
      obtain ⟨hl1, _⟩ := arr_length_ok hl
      rw [← ok_inj' hinb]
      simp only [decide_eq_true_eq, i32_lt_iff, hl1]
      have hs0' : 0 ≤ s.val := hs0
      constructor <;> intro hc <;> omega
    · rename_i hs0
      cases ok_inj' hinb
      have hs0' : ¬ (0 ≤ s.val) := hs0
      simp [hs0']
  split at h
  · rename_i hinbt
    obtain ⟨hs0, hsl⟩ := hinb_iff.1 hinbt
    obtain ⟨c, hc, h⟩ := bind_eq_ok h
    obtain ⟨_, _, hcv⟩ := arr_get_ok hc
    split at h
    · rename_i hcm1
      obtain ⟨up1, hup1, h⟩ := bind_eq_ok h; cases ok_inj' h
      have hset := arr_set_ok hup1
      have hlen : up'.val.length = f.blocks.val.length := by rw [hset]; simp [hinv.1]
      refine ⟨⟨hlen, fun prev k Bp hprev hBp hedge hk => ?_⟩, fun _ _ => ?_⟩
      · have hk0 : k < up.val.length := by have := hinv.1; omega
        obtain ⟨hnm1, hprevp⟩ := hinv.2 prev k Bp hprev hBp hedge hk0
        by_cases hks : k = s.val.toNat
        · subst hks
          rw [List.getElem?_eq_getElem hsl, hcv, hcm1] at hnm1
          exact absurd rfl hnm1
        · rw [hset, List.getElem?_set_ne (Ne.symm hks)]
          exact ⟨hnm1, hprevp⟩
      · rw [hset, List.getElem?_set_self (by have := hinv.1; omega)]
        refine ⟨fun he => ?_, fun p hp _ => by cases hp; rfl⟩
        cases he; exact absurd hb (by decide)
    · rename_i hncm1
      split at h
      · rename_i hneb
        obtain ⟨up2, hup2, h⟩ := bind_eq_ok h; cases ok_inj' h
        have hset := arr_set_ok hup2
        have hlen : up'.val.length = f.blocks.val.length := by rw [hset]; simp [hinv.1]
        refine ⟨⟨hlen, fun prev k Bp hprev hBp hedge hk => ?_⟩, fun _ _ => ?_⟩
        · have hk0 : k < up.val.length := by have := hinv.1; omega
          obtain ⟨hnm1, hprevp⟩ := hinv.2 prev k Bp hprev hBp hedge hk0
          by_cases hks : k = s.val.toNat
          · subst hks
            rw [hset, List.getElem?_set_self (by have := hinv.1; omega)]
            exact ⟨by decide, fun p hp hp0 => by cases hp; exact absurd hp0 (by decide)⟩
          · rw [hset, List.getElem?_set_ne (Ne.symm hks)]
            exact ⟨hnm1, hprevp⟩
        · rw [hset, List.getElem?_set_self (by have := hinv.1; omega)]
          exact ⟨by decide, fun p hp hp0 => by cases hp; exact absurd hp0 (by decide)⟩
      · rename_i heqb
        cases ok_inj' h
        have hcb : c = b := Classical.byContradiction heqb
        refine ⟨hinv, fun _ _ => ?_⟩
        rw [List.getElem?_eq_getElem hsl, hcv, hcb]
        refine ⟨fun he => ?_, fun p hp _ => by cases hp; rfl⟩
        cases he; exact absurd hb (by decide)
  · rename_i hinbf
    cases ok_inj' h
    exact ⟨hinv, fun hs0 hsl => absurd (hinb_iff.2 ⟨hs0, hsl⟩) hinbf⟩

theorem unique_preds_spec {f : Func} {up : Pion.Array Std.I32} (h : unique_preds f = ok up) :
    up.val.length = f.blocks.val.length ∧
    ∀ (prev s : Nat) (Bp : Block) (p : Std.I32),
      f.blocks.val[prev]? = some Bp → HasEdgeTo Bp.term s →
      up.val[s]? = some p → 0 ≤ p.val → p.val.toNat = prev := by
  unfold unique_preds at h
  obtain ⟨nb, hnb, h⟩ := bind_eq_ok h
  obtain ⟨hnb1, hnb2⟩ := arr_length_ok hnb
  obtain ⟨q, hq, h⟩ := bind_eq_ok h
  cases ok_inj' h
  have hinit : UpInv f 0 (Pion.Array.make nb (-1)#i32).val :=
    ⟨by simp [Pion.Array.make, listMake]; omega, fun _ _ _ h0 => by simp at h0⟩
  have hloop := loop_ok_inv
    (fun (r : Std.I32 × Pion.Array Std.I32) => unique_preds_loop0.body nb f r.1 r.2)
    (fun r => 0 ≤ r.1.val ∧ r.1.val ≤ f.blocks.val.length ∧ UpInv f r.1.val.toNat r.2.val)
    (fun r => UpInv f f.blocks.val.length r.2.val)
    (by
      rintro ⟨b, acc⟩ cc ⟨hb0, hblen, hinv⟩ hc
      simp only at hb0 hblen hinv hc
      unfold unique_preds_loop0.body at hc
      split at hc
      · rename_i hlt
        have hlt' : b.val < f.blocks.val.length := by have : b.val < nb.val := hlt; omega
        obtain ⟨Bb, hBb, hc⟩ := bind_eq_ok hc
        obtain ⟨_, hBbl, hBbv⟩ := arr_get_ok hBb
        obtain ⟨acc1, hacc1, hc⟩ := bind_eq_ok hc
        cases ok_inj' hc
        have hadd := i32_add_val b 1#i32 (by simp; omega) (by simp; omega)
        simp only [i32_one_val] at hadd
        have hstep : UpInv f (b.val.toNat + 1) acc1.val := by
          cases hbt : Bb.term with
          | Jmp d =>
            rw [hbt] at hacc1; simp only at hacc1
            obtain ⟨u, hu, hacc1⟩ := bind_eq_ok hacc1; cases ok_inj' hacc1
            obtain ⟨huinv, huhit⟩ := add_pred_preserves hb0 hinv hu
            refine ⟨huinv.1, fun prev s Bp hprev hBp hedge hs => ?_⟩
            by_cases hpb : prev < b.val.toNat
            · exact huinv.2 prev s Bp hpb hBp hedge hs
            · have hpe : prev = b.val.toNat := by omega
              subst hpe
              rw [List.getElem?_eq_getElem hBbl, hBbv] at hBp; cases hBp
              rw [hbt] at hedge; obtain ⟨hd0, rfl⟩ := hedge
              exact huhit hd0 hs
          | Jnz _ d1 d2 =>
            rw [hbt] at hacc1; simp only at hacc1
            obtain ⟨u1, hu1, hacc1⟩ := bind_eq_ok hacc1
            obtain ⟨u2, hu2, hacc1⟩ := bind_eq_ok hacc1; cases ok_inj' hacc1
            obtain ⟨hu1inv, hu1hit⟩ := add_pred_preserves hb0 hinv hu1
            obtain ⟨hu2inv, hu2hit⟩ := add_pred_preserves hb0 hu1inv hu2
            -- Also preserve d1's recorded edge across the second add_pred (d2)
            refine ⟨hu2inv.1, fun prev s Bp hprev hBp hedge hs => ?_⟩
            by_cases hpb : prev < b.val.toNat
            · exact hu2inv.2 prev s Bp hpb hBp hedge hs
            · have hpe : prev = b.val.toNat := by omega
              subst hpe
              rw [List.getElem?_eq_getElem hBbl, hBbv] at hBp; cases hBp
              rw [hbt] at hedge
              rcases hedge with ⟨hd10, rfl⟩ | ⟨hd20, rfl⟩
              · obtain ⟨hnm1, hpr1⟩ := hu1hit hd10 (by have := hu1inv.1; have := hu2inv.1; omega)
                by_cases h12 : 0 ≤ d2.val ∧ d2.val.toNat = d1.val.toNat
                · rw [← h12.2]; exact hu2hit h12.1 (by have := hu1inv.1; have := hu2inv.1; omega)
                · -- u2 at d1.val.toNat is unchanged from u1
                  unfold add_pred at hu2
                  obtain ⟨ib, hib, hu2⟩ := bind_eq_ok hu2
                  split at hu2
                  · rename_i hibt
                    have hne : d2.val.toNat ≠ d1.val.toNat := by
                      intro heq
                      apply h12
                      split at hib
                      · exact ⟨‹_›, heq⟩
                      · cases ok_inj' hib; cases hibt
                    obtain ⟨c2, hc2, hu2⟩ := bind_eq_ok hu2
                    split at hu2
                    · obtain ⟨a1, ha1, hu2⟩ := bind_eq_ok hu2; cases ok_inj' hu2
                      rw [arr_set_ok ha1, List.getElem?_set_ne hne]; exact ⟨hnm1, hpr1⟩
                    · split at hu2
                      · obtain ⟨a2, ha2, hu2⟩ := bind_eq_ok hu2; cases ok_inj' hu2
                        rw [arr_set_ok ha2, List.getElem?_set_ne hne]; exact ⟨hnm1, hpr1⟩
                      · cases ok_inj' hu2; exact ⟨hnm1, hpr1⟩
                  · cases ok_inj' hu2; exact ⟨hnm1, hpr1⟩
              · exact hu2hit hd20 hs
          | Ret _ _ _ | Hlt =>
            rw [hbt] at hacc1; cases ok_inj' hacc1
            refine ⟨hinv.1, fun prev s Bp hprev hBp hedge hs => ?_⟩
            by_cases hpb : prev < b.val.toNat
            · exact hinv.2 prev s Bp hpb hBp hedge hs
            · have hpe : prev = b.val.toNat := by omega
              subst hpe
              rw [List.getElem?_eq_getElem hBbl, hBbv] at hBp; cases hBp
              rw [hbt] at hedge; cases hedge
        dsimp only
        refine ⟨by omega, by omega, ?_⟩
        have htn : (Pion.I32.add b 1#i32).val.toNat = b.val.toNat + 1 := by omega
        rw [htn]; exact hstep
      · rename_i hge
        cases ok_inj' hc
        have hge' : ¬ (b.val < f.blocks.val.length) := by have : ¬ (b.val < nb.val) := hge; omega
        have hbeq : b.val.toNat = f.blocks.val.length := by omega
        rw [hbeq] at hinv; exact hinv)
    (0#i32, Pion.Array.make nb (-1)#i32) q hq ⟨by simp, by simp, hinit⟩
  refine ⟨hloop.1, fun prev s Bp p hBp hedge hsp hp => ?_⟩
  have hpl : prev < f.blocks.val.length := by
    by_contra hc; rw [List.getElem?_eq_none (by omega)] at hBp; cases hBp
  have hsl : s < q.2.val.length := by
    by_contra hc; rw [List.getElem?_eq_none (by omega)] at hsp; cases hsp
  exact (hloop.2 prev s Bp hpl hBp hedge hsl).2 p hsp hp

theorem enter_facts_spec {W : Type} {o : WorldOracle W} {rb : W → BitVec 64 → Option (BitVec 8)}
    {k : Std.I32} {sr tr sr' tr' : Nat → BitVec 64} {w : W}
    {fs out : Pion.Array LFact} {phis : Pion.Array Phi} {prev : Int}
    (hpd : ∀ p ∈ phis.val, 0 ≤ p.dst.val)
    (hfs : FactsHold o rb sr tr w fs.val)
    (hph : execPhis o sr prev phis.val sr = some sr')
    (hef : enter_facts fs phis = ok out) :
    FactsHold o rb sr' tr' w out.val := by
  unfold enter_facts at hef
  obtain ⟨_, -, hef⟩ := bind_eq_ok hef
  obtain ⟨m4, hm4, hef⟩ := bind_eq_ok hef
  obtain ⟨np, hnp, hef⟩ := bind_eq_ok hef
  obtain ⟨hnp1, _⟩ := arr_length_ok hnp
  obtain ⟨q, hq, hef⟩ := bind_eq_ok hef
  cases ok_inj' hef
  obtain ⟨hm4h, hm4nf⟩ := filter_mode4_nofr (tr' := tr') hfs hm4
  -- Every fact surviving enter_facts has no Fr and survives mode-0 filter for every phi.dst
  have hloop := loop_ok_inv
    (fun (r : Std.I32 × Pion.Array LFact) => enter_facts_loop0.body np phis r.1 r.2)
    (fun r => 0 ≤ r.1.val ∧ r.1.val ≤ phis.val.length ∧
      (∀ f ∈ r.2.val, f ∈ m4.val ∧ (match f with | .Fr _ _ _ => False | _ => True) ∧
        ∀ m (hm : m < phis.val.length), m < r.1.val.toNat →
          keep_fact f 0#i32 phis.val[m].dst ⟨2#i32, 0#i32, 0#u64⟩ 0#u64 = ok true))
    (fun r => ∀ f ∈ r.2.val, f ∈ m4.val ∧ (match f with | .Fr _ _ _ => False | _ => True) ∧
      ∀ p ∈ phis.val, keep_fact f 0#i32 p.dst ⟨2#i32, 0#i32, 0#u64⟩ 0#u64 = ok true)
    (by
      rintro ⟨i, acc⟩ cc ⟨hi0, hilen, hall⟩ hc
      simp only at hi0 hilen hall hc
      unfold enter_facts_loop0.body at hc
      split at hc
      · rename_i hlt
        have hlt' : i.val < phis.val.length := by have : i.val < np.val := hlt; omega
        obtain ⟨p, hp, hc⟩ := bind_eq_ok hc
        obtain ⟨_, hpl, hpv⟩ := arr_get_ok hp
        obtain ⟨nk, hnk, hc⟩ := bind_eq_ok hc
        unfold no_key at hnk; cases ok_inj' hnk
        obtain ⟨acc1, hacc1, hc⟩ := bind_eq_ok hc
        cases ok_inj' hc
        have hadd := i32_add_val i 1#i32 (by simp; omega) (by simp; omega)
        simp only [i32_one_val] at hadd
        dsimp only
        refine ⟨by omega, by omega, fun f hf => ?_⟩
        obtain ⟨hfmem, hkf⟩ := filter_facts_mem hacc1 f hf
        obtain ⟨h1, h2, h3⟩ := hall f hfmem
        refine ⟨h1, h2, fun m hm hmi => ?_⟩
        by_cases h1' : m < i.val.toNat
        · exact h3 m hm h1'
        · have hme : m = i.val.toNat := by omega
          subst hme; rw [hpv]; exact hkf
      · rename_i hge
        cases ok_inj' hc
        have hge' : ¬ (i.val < phis.val.length) := by have : ¬ (i.val < np.val) := hge; omega
        intro f hf
        obtain ⟨h1, h2, h3⟩ := hall f hf
        refine ⟨h1, h2, fun p hp => ?_⟩
        obtain ⟨m, hm, rfl⟩ := List.getElem_of_mem hp
        exact h3 m hm (by omega))
    (0#i32, m4) q hq ⟨by simp, by simp, fun f hf => ⟨hf, hm4nf f hf, fun _ _ h0 => by simp at h0⟩⟩
  -- Prove by induction on ps that execPhis preserves FactHolds for any fact passing keep_fact 0 p.dst
  have hphis_pres : ∀ (ps : List Phi) (acc sr_out : Nat → BitVec 64) (f : LFact),
      (∀ p ∈ ps, 0 ≤ p.dst.val) →
      (match f with | .Fr _ _ _ => False | _ => True) →
      FactHolds o rb acc tr' w f →
      (∀ p ∈ ps, keep_fact f 0#i32 p.dst ⟨2#i32, 0#i32, 0#u64⟩ 0#u64 = ok true) →
      execPhis o sr prev ps acc = some sr_out →
      FactHolds o rb sr_out tr' w f := by
    intro ps
    induction ps with
    | nil =>
      intro acc sr_out f _ _ hfh _ hrun
      simp only [execPhis, Option.some.injEq] at hrun; subst hrun; exact hfh
    | cons p ps ih =>
      intro acc sr_out f hpd' hnf hfh hkf hrun
      simp only [execPhis] at hrun
      cases ha : phiArg p prev with
      | none => rw [ha] at hrun; simp at hrun
      | some a =>
        rw [ha] at hrun; simp only [Option.bind_some] at hrun
        have hfh1 : FactHolds o rb (setReg acc p.dst (atomVal o sr p.cls a)) tr' w f := by
          have hk0 := hkf p (List.mem_cons_self ..)
          have hpd0 := hpd' p (List.mem_cons_self ..)
          cases f with
          | Mem kind id off b =>
            simp only [keep_fact, ↓reduceIte] at hk0
            split at hk0
            · rename_i hbase
              obtain ⟨sm, hsm, hk0⟩ := bind_eq_ok hk0
              have hsmf : sm = false := by have := ok_inj' hk0; cases sm <;> simp_all
              subst hsmf
              have hsb := sb_mentions_false hsm hfh.2.1 hpd0 acc (atomVal o sr p.cls a)
              have hkey_eq : evalKey o (setReg acc p.dst (atomVal o sr p.cls a)) ⟨kind, id, off⟩ =
                  evalKey o acc ⟨kind, id, off⟩ := by
                simp only [evalKey]
                split
                · rename_i hk'; subst hk'
                  have hne : id ≠ p.dst := by intro e; subst e; simp at hbase
                  simp [setReg, i32_toNat_ne (hfh.1 rfl) hpd0 hne]
                · rfl
              refine ⟨hfh.1, hfh.2.1, fun bv hbv => ?_⟩
              rw [hsb] at hbv; rw [hkey_eq]; exact hfh.2.2 bv hbv
            · cases ok_inj' hk0
          | Adr t kind id off =>
            simp only [keep_fact, ↓reduceIte] at hk0
            have hcond := ok_inj' hk0
            simp only [Bool.and_eq_true, i32_bne_eq, Bool.not_eq_true', Bool.and_eq_false_iff,
              beq_eq_false_iff_ne] at hcond
            have hkey_eq : evalKey o (setReg acc p.dst (atomVal o sr p.cls a)) ⟨kind, id, off⟩ =
                evalKey o acc ⟨kind, id, off⟩ := by
              simp only [evalKey]
              split
              · rename_i hk'; subst hk'
                have hne : id ≠ p.dst := by
                  rcases hcond.2 with h1 | h1
                  · exact absurd rfl h1
                  · exact h1
                simp [setReg, i32_toNat_ne (hfh.2.1 rfl) hpd0 hne]
              · rfl
            refine ⟨hfh.1, hfh.2.1, ?_⟩
            rw [hkey_eq]; simp [setReg, i32_toNat_ne hfh.1 hpd0 hcond.1, hfh.2.2]
          | Fr _ _ _ => exact absurd hnf (by simp)
        exact ih _ sr_out f (fun q hq => hpd' q (List.mem_cons_of_mem _ hq)) hnf hfh1
          (fun q hq => hkf q (List.mem_cons_of_mem _ hq)) hrun
  intro f hf
  obtain ⟨hm4m, hnf, hkf⟩ := hloop f hf
  exact hphis_pres phis.val sr sr' f hpd hnf (hm4h f hm4m) hkf hph

/-! ## `walk_block` simulation -/

private theorem atomVal_match {W : Type} {o : WorldOracle W} {k : Std.I32}
    {sr tr : Nat → BitVec 64} (hrm : RegsMatch k sr tr) (c : Cls) {a : Atom} (ha : AtomOK k a) :
    atomVal o tr c a = atomVal o sr c a := by
  cases a with
  | Temp t => simp only [AtomOK] at ha; simp only [atomVal, atomRaw]; rw [hrm t.val.toNat (by omega)]
  | Const _ => rfl
  | Sym _ _ => rfl

private theorem execInst_match {W : Type} {o : WorldOracle W} {k : Std.I32}
    {sr tr : Nat → BitVec 64} {w : W} {args : List (BitVec 64)} {inst : Inst} {s' : MState W}
    (hrm : RegsMatch k sr tr) (hat : InstAtomsOK k inst)
    (hs : execInst o args { regs := sr, world := w } inst = some s') :
    ∃ ts', execInst o args { regs := tr, world := w } inst = some ts' ∧
      ts'.world = s'.world ∧ RegsMatch k s'.regs ts'.regs ∧
      InstRegsEq inst tr s' ts' := by
  have hrm_set : ∀ (d : Std.I32) (v : BitVec 64), RegsMatch k (setReg sr d v) (setReg tr d v) := by
    intro d v t ht; simp only [setReg]
    split
    · rfl
    · exact hrm t ht
  cases inst with
  | Par d c idx =>
    simp only [execInst, Option.some.injEq] at hs; subst hs
    exact ⟨_, rfl, rfl, hrm_set d _, by simp [InstRegsEq, setReg]⟩
  | Un d c op a =>
    simp only [execInst, Option.some.injEq] at hs; subst hs
    exact ⟨{ regs := setReg tr d (evalUn c op (atomVal o sr (unArgCls op c) a)), world := w },
      by simp [execInst, atomVal_match hrm (unArgCls op c) hat], rfl, hrm_set d _, by simp [InstRegsEq, setReg]⟩
  | Bin d c op a b =>
    simp only [execInst] at hs
    rw [← atomVal_match hrm (binArgCls op c 0) hat.1, ← atomVal_match hrm (binArgCls op c 1) hat.2] at hs
    cases hev : evalBin c op (atomVal o tr (binArgCls op c 0) a) (atomVal o tr (binArgCls op c 1) b) with
    | none => rw [hev] at hs; simp at hs
    | some v =>
      rw [hev] at hs; simp only [Option.map_some, Option.some.injEq] at hs; subst hs
      exact ⟨{ regs := setReg tr d v, world := w }, by simp [execInst, hev], rfl, hrm_set d v, by simp [InstRegsEq, setReg]⟩
  | Load d c wd sg a =>
    simp only [execInst] at hs
    rw [← atomVal_match hrm .L hat] at hs
    cases hld : o.load w wd sg (atomVal o tr .L a) with
    | none => rw [hld] at hs; simp at hs
    | some v =>
      rw [hld] at hs; simp only [Option.map_some, Option.some.injEq] at hs; subst hs
      exact ⟨{ regs := setReg tr d (maskC c v), world := w }, by simp [execInst, hld], rfl, hrm_set d _, by simp [InstRegsEq, setReg]⟩
  | Store wd v a =>
    simp only [execInst] at hs
    rw [← atomVal_match hrm (storeCls wd) hat.1, ← atomVal_match hrm .L hat.2] at hs
    cases hst : o.store w wd (maskWidth wd (atomVal o tr (storeCls wd) v)) (atomVal o tr .L a) with
    | none => rw [hst] at hs; simp at hs
    | some w' =>
      rw [hst] at hs; simp only [Option.map_some, Option.some.injEq] at hs; subst hs
      exact ⟨{ regs := tr, world := w' }, by simp [execInst, hst], rfl, hrm, rfl⟩
  | Call d c h callee cargs =>
    simp only [execInst] at hs
    have hargs : (cargs.val.map fun ca => (ca.cls, atomVal o tr ca.cls ca.arg)) =
        (cargs.val.map fun ca => (ca.cls, atomVal o sr ca.cls ca.arg)) := by
      apply List.map_congr_left
      intro ca hca; congr 1; exact atomVal_match hrm ca.cls (hat.2 ca hca)
    rw [← atomVal_match hrm .L hat.1, ← hargs] at hs
    cases hca : o.call w (atomVal o tr .L callee) (cargs.val.map fun ca => (ca.cls, atomVal o tr ca.cls ca.arg)) with
    | none => rw [hca] at hs; simp at hs
    | some p =>
      rw [hca] at hs; simp only [Option.map_some, Option.some.injEq] at hs; subst hs
      refine ⟨{ regs := if h then setReg tr d (maskC c p.2) else tr, world := p.1 },
        by simp [execInst, hca], rfl, ?_, ?_⟩
      · cases h
        · exact hrm
        · exact hrm_set d _
      · cases h <;> simp [InstRegsEq, setReg]
  | Alloc d al sz =>
    simp only [execInst] at hs
    cases hal : o.alloc w al sz with
    | none => rw [hal] at hs; simp at hs
    | some p =>
      rw [hal] at hs; simp only [Option.map_some, Option.some.injEq] at hs; subst hs
      exact ⟨{ regs := setReg tr d p.2, world := p.1 }, by simp [execInst, hal], rfl, hrm_set d _, by simp [InstRegsEq, setReg]⟩
  | Sel d c cond t e =>
    simp only [execInst, Option.some.injEq] at hs; subst hs
    have hsel : selVal o tr c cond t e = selVal o sr c cond t e := by
      unfold selVal
      rw [atomVal_match hrm .W hat.1, atomVal_match hrm c hat.2.1, atomVal_match hrm c hat.2.2]
    exact ⟨{ regs := setReg tr d (selVal o sr c cond t e), world := w },
      by simp [execInst, hsel], rfl, hrm_set d _, by simp [InstRegsEq, setReg]⟩

private theorem execInsts_append' {W : Type} (o : WorldOracle W) (args : List (BitVec 64))
    (l1 l2 : List Inst) (s : MState W) :
    execInsts o args (l1 ++ l2) s = (execInsts o args l1 s).bind (execInsts o args l2) := by
  induction l1 generalizing s with
  | nil => rfl
  | cons x xs ih =>
    simp only [List.cons_append, execInsts]
    cases execInst o args s x with
    | none => rfl
    | some s1 => exact ih s1

private theorem execInsts_drop_step {W : Type} (o : WorldOracle W) (args : List (BitVec 64))
    (l : List Inst) (i : Nat) (hi : i < l.length) (s : MState W) :
    execInsts o args (l.drop i) s = (execInst o args s l[i]).bind (execInsts o args (l.drop (i + 1))) := by
  rw [List.drop_eq_getElem_cons hi, execInsts]

theorem walk_block_sim {W : Type} {o : WorldOracle W} {rb : W → BitVec 64 → Option (BitVec 8)}
    {k : Std.I32} {fs0 fs_out : Pion.Array LFact} {si ti : Pion.Array Inst}
    {args : List (BitVec 64)} {s0 s_end ts0 : MState W}
    (hcoh_ld : ∀ w wd sg addr v, o.load w wd sg addr = some v →
      (∀ j, j < widthBytes wd → rb w (addr + BitVec.ofNat 64 j) = some (byteAt v j)) ∧
      (∀ j, widthBytes wd ≤ j → j < 8 →
        byteAt v j = if sg then signFill (byteAt v (widthBytes wd - 1)) else 0#8))
    (hcoh_st : ∀ w wd val addr w', o.store w wd val addr = some w' →
      (∀ j, j < widthBytes wd → rb w' (addr + BitVec.ofNat 64 j) = some (byteAt val j)) ∧
      (∀ p, widthBytes wd ≤ (p - addr).toNat → rb w' p = rb w p))
    (hdsts : ∀ inst ∈ si.val, DstOK' k inst)
    (hatoms : ∀ inst ∈ si.val, InstAtomsOK k inst)
    (hwb : walk_block k fs0 si ti = ok (.Ok fs_out))
    (hrm0 : RegsMatch k s0.regs ts0.regs) (hw0 : ts0.world = s0.world)
    (hfs0 : FactsHold o rb s0.regs ts0.regs s0.world fs0.val)
    (hsrc : execInsts o args si.val s0 = some s_end) :
    ∃ ts_end, execInsts o args ti.val ts0 = some ts_end ∧
      ts_end.world = s_end.world ∧ RegsMatch k s_end.regs ts_end.regs ∧
      FactsHold o rb s_end.regs ts_end.regs s_end.world fs_out.val := by
  unfold walk_block at hwb
  obtain ⟨sn, hsn, hwb⟩ := bind_eq_ok hwb
  obtain ⟨hsn1, _⟩ := arr_length_ok hsn
  obtain ⟨tn, htn, hwb⟩ := bind_eq_ok hwb
  obtain ⟨htn1, _⟩ := arr_length_ok htn
  obtain ⟨res, hres, hwb⟩ := bind_eq_ok hwb
  have hloop := loop_ok_inv
    (fun (q : Std.I32 × Std.I32 × Pion.Array LFact) => walk_block_loop0.body tn sn si ti k q.1 q.2.1 q.2.2)
    (fun q => 0 ≤ q.1.val ∧ q.1.val ≤ ti.val.length ∧ 0 ≤ q.2.1.val ∧ q.2.1.val ≤ si.val.length ∧
      ∃ s ts,
        execInsts o args (si.val.take q.2.1.val.toNat) s0 = some s ∧
        execInsts o args (si.val.drop q.2.1.val.toNat) s = some s_end ∧
        execInsts o args (ti.val.take q.1.val.toNat) ts0 = some ts ∧
        ts.world = s.world ∧ RegsMatch k s.regs ts.regs ∧
        FactsHold o rb s.regs ts.regs s.world q.2.2.val)
    (fun r => match r with
      | .inl e => ∀ x, e ≠ .Ok x
      | .inr (j1, i1, fs1) => j1.val.toNat = ti.val.length ∧
        (i1 = sn → ∃ ts_end, execInsts o args ti.val ts0 = some ts_end ∧
          ts_end.world = s_end.world ∧ RegsMatch k s_end.regs ts_end.regs ∧
          FactsHold o rb s_end.regs ts_end.regs s_end.world fs1.val))
    (by
      rintro ⟨j, i, fs⟩ cc ⟨hj0, hjlen, hi0, hilen, s, ts, hst, hsd, htt, htw, hrm, hfs⟩ hc
      simp only at hj0 hjlen hi0 hilen hc
      unfold walk_block_loop0.body at hc
      split at hc
      · rename_i hltj
        have hltj' : j.val < ti.val.length := by have : j.val < tn.val := hltj; omega
        have hjlt : j.val.toNat < ti.val.length := by omega
        obtain ⟨b_same, hb_same, hc⟩ := bind_eq_ok hc
        obtain ⟨step_res, hstep_res, hc⟩ := bind_eq_ok hc
        have haddj := i32_add_val j 1#i32 (by simp; omega) (by simp; omega)
        simp only [i32_one_val] at haddj
        have htake_t : ∀ ts', execInst o args ts ti.val[j.val.toNat] = some ts' →
            execInsts o args (ti.val.take (Pion.I32.add j 1#i32).val.toNat) ts0 = some ts' := by
          intro ts' htex
          have h1 : (Pion.I32.add j 1#i32).val.toNat = j.val.toNat + 1 := by omega
          rw [h1, List.take_succ_eq_append_getElem hjlt, execInsts_append', htt, Option.bind_some,
            execInsts, htex, Option.bind_some, execInsts]
        cases step_res with
        | inl err =>
          cases ok_inj' hc
          split at hstep_res
          · obtain ⟨_, -, hstep_res⟩ := bind_eq_ok hstep_res
            obtain ⟨_, -, hstep_res⟩ := bind_eq_ok hstep_res
            cases ok_inj' hstep_res
          · obtain ⟨_, -, hstep_res⟩ := bind_eq_ok hstep_res
            split at hstep_res
            · obtain ⟨_, -, hstep_res⟩ := bind_eq_ok hstep_res
              obtain ⟨_, -, hstep_res⟩ := bind_eq_ok hstep_res
              cases ok_inj' hstep_res
            · obtain ⟨_, -, hstep_res⟩ := bind_eq_ok hstep_res
              obtain ⟨_, -, hstep_res⟩ := bind_eq_ok hstep_res
              obtain ⟨_, -, hstep_res⟩ := bind_eq_ok hstep_res
              split at hstep_res
              · cases ok_inj' hstep_res; intro x h; cases h
              · obtain ⟨_, -, hstep_res⟩ := bind_eq_ok hstep_res
                obtain ⟨_, -, hstep_res⟩ := bind_eq_ok hstep_res
                cases ok_inj' hstep_res
        | inr p =>
          obtain ⟨fs_next, i_next⟩ := p
          cases ok_inj' hc
          split at hstep_res
          · -- Branch 1: inst_same
            rename_i hsamet
            have hilt : i.val.toNat < si.val.length := by
              split at hb_same
              · rename_i hlti; have : i.val < sn.val := hlti; omega
              · cases ok_inj' hb_same; cases hsamet
            have heq_inst : si.val[i.val.toNat] = ti.val[j.val.toNat] := by
              split at hb_same
              · obtain ⟨si_i, hsi_i, hb_same⟩ := bind_eq_ok hb_same
                obtain ⟨ti_j, hti_j, hb_same⟩ := bind_eq_ok hb_same
                obtain ⟨_, _, hsiv⟩ := arr_get_ok hsi_i
                obtain ⟨_, _, htiv⟩ := arr_get_ok hti_j
                rw [hsiv, htiv]
                exact inst_same_eq (by simpa [hsamet] using hb_same)
              · cases ok_inj' hb_same; cases hsamet
            obtain ⟨si_i, hsi_i, hstep_res⟩ := bind_eq_ok hstep_res
            obtain ⟨_, _, hsiv⟩ := arr_get_ok hsi_i
            obtain ⟨fs1, hfs1, hstep_res⟩ := bind_eq_ok hstep_res
            cases ok_inj' hstep_res
            rw [execInsts_drop_step o args si.val i.val.toNat hilt s] at hsd
            cases hex : execInst o args s si.val[i.val.toNat] with
            | none => rw [hex] at hsd; simp at hsd
            | some s1 =>
              rw [hex] at hsd; simp only [Option.bind_some] at hsd
              have hmem_i : si.val[i.val.toNat] ∈ si.val := List.getElem_mem hilt
              have hex' : execInst o args { regs := s.regs, world := s.world } si.val[i.val.toNat] = some s1 := hex
              obtain ⟨ts1, htex1, htw1, hrm1, htr1⟩ := execInst_match hrm (hatoms _ hmem_i) hex'
              have htex1' : execInst o args ts ti.val[j.val.toNat] = some ts1 := by
                rw [← heq_inst]; cases ts; simp only at htw; subst htw; exact htex1
              have hfs_next := step_src_spec hcoh_ld hcoh_st hfs (hdsts _ hmem_i) (hatoms _ hmem_i)
                hex' htw1 htr1 (by rw [hsiv]; exact hfs1)
              have haddi := i32_add_val i 1#i32 (by simp; omega) (by simp; omega)
              simp only [i32_one_val] at haddi
              have hi1tn : (Pion.I32.add i 1#i32).val.toNat = i.val.toNat + 1 := by omega
              dsimp only
              refine ⟨by omega, by omega, by omega, by omega, s1, ts1, ?_, by rw [hi1tn]; exact hsd,
                htake_t ts1 htex1', htw1, hrm1, hfs_next⟩
              rw [hi1tn, List.take_succ_eq_append_getElem hilt, execInsts_append', hst,
                Option.bind_some, execInsts, hex, Option.bind_some, execInsts]
          · -- Branch 2 or 3
            obtain ⟨b_lr, hb_lr, hstep_res⟩ := bind_eq_ok hstep_res
            split at hstep_res
            · -- Branch 2: load_replaced
              rename_i hlrt
              have hilt : i.val.toNat < si.val.length := by
                split at hb_lr
                · rename_i hlti; have : i.val < sn.val := hlti; omega
                · cases ok_inj' hb_lr; cases hlrt
              have hlr_ok : load_replaced k fs si.val[i.val.toNat] ti.val[j.val.toNat] = ok true := by
                split at hb_lr
                · obtain ⟨si_i, hsi_i, hb_lr⟩ := bind_eq_ok hb_lr
                  obtain ⟨ti_j, hti_j, hb_lr⟩ := bind_eq_ok hb_lr
                  obtain ⟨_, _, hsiv⟩ := arr_get_ok hsi_i
                  obtain ⟨_, _, htiv⟩ := arr_get_ok hti_j
                  rw [hsiv, htiv]; simpa [hlrt] using hb_lr
                · cases ok_inj' hb_lr; cases hlrt
              obtain ⟨si_i, hsi_i, hstep_res⟩ := bind_eq_ok hstep_res
              obtain ⟨_, _, hsiv⟩ := arr_get_ok hsi_i
              obtain ⟨fs2, hfs2, hstep_res⟩ := bind_eq_ok hstep_res
              cases ok_inj' hstep_res
              rw [execInsts_drop_step o args si.val i.val.toNat hilt s] at hsd
              cases hex : execInst o args s si.val[i.val.toNat] with
              | none => rw [hex] at hsd; simp at hsd
              | some s1 =>
                rw [hex] at hsd; simp only [Option.bind_some] at hsd
                have hmem_i : si.val[i.val.toNat] ∈ si.val := List.getElem_mem hilt
                have hex' : execInst o args { regs := s.regs, world := s.world } si.val[i.val.toNat] = some s1 := hex
                obtain ⟨ts1, htex1, htw1, hrm1⟩ := load_replaced_spec hrm hfs (hatoms _ hmem_i)
                  (hcoh_ld s.world) hlr_ok hex'
                have htex1' : execInst o args ts ti.val[j.val.toNat] = some ts1 := by
                  cases ts; simp only at htw; subst htw; exact htex1
                -- Show InstRegsEq for step_src_spec
                have htr1 : InstRegsEq si.val[i.val.toNat] ts.regs s1 ts1 := by
                  unfold InstRegsEq
                  cases hsii : si.val[i.val.toNat] with
                  | Load d c wd sg a =>
                    rw [hsii] at hlr_ok
                    simp only [load_replaced] at hlr_ok
                    obtain ⟨pd, hpd, hlr_ok1⟩ := bind_eq_ok hlr_ok
                    split at hlr_ok1
                    · cases ok_inj' hlr_ok1
                    · have hpdt : pd = true := by cases pd <;> simp_all
                      subst hpdt
                      obtain ⟨tv, htv, _⟩ := pure_def_exec o args { regs := ts.regs, world := s.world } hpd
                      rw [htv] at htex1; cases htex1
                      have hdst_ld := hdsts _ hmem_i; rw [hsii] at hdst_ld; simp only [DstOK'] at hdst_ld
                      have hd_eq : tv = s1.regs d.val.toNat := by
                        have := hrm1 d.val.toNat (by omega)
                        simpa [setReg] using this
                      simp [hd_eq]
                  | _ => rw [hsii] at hlr_ok; simp only [load_replaced] at hlr_ok; cases ok_inj' hlr_ok
                have hfs_next := step_src_spec hcoh_ld hcoh_st hfs (hdsts _ hmem_i) (hatoms _ hmem_i)
                  hex' htw1 htr1 (by rw [hsiv]; exact hfs2)
                have haddi := i32_add_val i 1#i32 (by simp; omega) (by simp; omega)
                simp only [i32_one_val] at haddi
                have hi1tn : (Pion.I32.add i 1#i32).val.toNat = i.val.toNat + 1 := by omega
                dsimp only
                refine ⟨by omega, by omega, by omega, by omega, s1, ts1, ?_, by rw [hi1tn]; exact hsd,
                  htake_t ts1 htex1', htw1, hrm1, hfs_next⟩
                rw [hi1tn, List.take_succ_eq_append_getElem hilt, execInsts_append', hst,
                  Option.bind_some, execInsts, hex, Option.bind_some, execInsts]
            · -- Branch 3: fresh target-only instruction
              obtain ⟨ti_j, hti_j, hstep_res⟩ := bind_eq_ok hstep_res
              obtain ⟨_, _, htiv⟩ := arr_get_ok hti_j
              obtain ⟨d, hd, hstep_res⟩ := bind_eq_ok hstep_res
              obtain ⟨isrc, hisrc, hstep_res⟩ := bind_eq_ok hstep_res
              split at hstep_res
              · cases ok_inj' hstep_res
              · rename_i hnotbad
                simp only [Bool.or_eq_true, decide_eq_true_eq, i32_lt_iff, i32_zero_val, not_or, not_lt] at hnotbad
                have hisrcf : isrc = false := by cases isrc <;> simp_all
                subst hisrcf
                obtain ⟨ti_j2, hti_j2, hstep_res⟩ := bind_eq_ok hstep_res
                rw [hti_j] at hti_j2; cases ok_inj' hti_j2
                obtain ⟨fs3, hfs3, hstep_res⟩ := bind_eq_ok hstep_res
                cases ok_inj' hstep_res
                obtain ⟨ts1, htex1, htw1, hrm1, hfs1⟩ :=
                  step_fresh_spec (args := args) hrm hfs hnotbad.2 hisrc hd hfs3
                have htex1' : execInst o args ts ti.val[j.val.toNat] = some ts1 := by
                  rw [htiv]; cases ts; simp only at htw; subst htw; exact htex1
                dsimp only
                exact ⟨by omega, by omega, hi0, hilen, s, ts1, hst, hsd, htake_t ts1 htex1',
                  htw1, hrm1, hfs1⟩
      · rename_i hgej
        cases ok_inj' hc
        have hgej' : ¬ (j.val < ti.val.length) := by have : ¬ (j.val < tn.val) := hgej; omega
        have hjeq : j.val.toNat = ti.val.length := by omega
        refine ⟨hjeq, fun hi_eq => ?_⟩
        have hieq : i.val.toNat = si.val.length := by
          have : i.val = sn.val := by rw [hi_eq]
          omega
        rw [hieq, List.drop_length, execInsts, Option.some.injEq] at hsd
        subst hsd
        rw [hjeq, List.take_length] at htt
        exact ⟨ts, htt, htw, hrm, hfs⟩)
    (0#i32, 0#i32, Pion.Array.copy fs0) res hres
    ⟨by simp, by simp, by simp, by simp, s0, ts0, rfl, hsrc, rfl, hw0, hrm0, hfs0⟩
  cases res with
  | inl e =>
    have := ok_inj' hwb; subst this
    exact absurd rfl (hloop fs_out)
  | inr p =>
    obtain ⟨j1, i1, fs1⟩ := p
    dsimp only at hwb
    split at hwb
    · cases ok_inj' hwb
    · rename_i hni
      have hie : i1 = sn := Classical.byContradiction hni
      have hfe : fs1 = fs_out := by have := ok_inj' hwb; cases this; rfl
      subst hfe
      exact hloop.2 hie

/-! ## End-to-end soundness of `validate_load_fn` -/

private theorem execPhis_match {W : Type} {o : WorldOracle W} {k : Std.I32}
    {sr tr : Nat → BitVec 64} {prev : Int} (ps : List Phi)
    (hrm : RegsMatch k sr tr) (hat : ∀ p ∈ ps, ∀ arm ∈ p.arms.val, AtomOK k arm.value) :
    ∀ acc_s acc_t sr',
      RegsMatch k acc_s acc_t →
      execPhis o sr prev ps acc_s = some sr' →
      ∃ tr', execPhis o tr prev ps acc_t = some tr' ∧ RegsMatch k sr' tr' := by
  induction ps with
  | nil =>
    intro acc_s acc_t sr' hacc hrun
    simp only [execPhis, Option.some.injEq] at hrun; subst hrun
    exact ⟨acc_t, rfl, hacc⟩
  | cons p ps ih =>
    intro acc_s acc_t sr' hacc hrun
    simp only [execPhis] at hrun
    cases ha : phiArg p prev with
    | none => rw [ha] at hrun; simp at hrun
    | some a =>
      rw [ha] at hrun; simp only [Option.bind_some] at hrun
      have hamem : ∃ arm ∈ p.arms.val, arm.value = a := by
        unfold phiArg at ha
        cases hf : p.arms.val.find? (fun arm => decide (arm.pred.val = prev)) with
        | none => rw [hf] at ha; cases ha
        | some arm =>
          rw [hf] at ha; cases ha
          exact ⟨arm, List.mem_of_find?_eq_some hf, rfl⟩
      obtain ⟨arm, harm, rfl⟩ := hamem
      have hv_eq : atomVal o tr p.cls arm.value = atomVal o sr p.cls arm.value :=
        atomVal_match hrm p.cls (hat p (List.mem_cons_self ..) arm harm)
      have hacc' : RegsMatch k (setReg acc_s p.dst (atomVal o sr p.cls arm.value))
          (setReg acc_t p.dst (atomVal o tr p.cls arm.value)) := by
        intro t ht; rw [hv_eq]; simp only [setReg]
        split
        · rfl
        · exact hacc t ht
      obtain ⟨tr', htr', hrm'⟩ := ih (fun q hq => hat q (List.mem_cons_of_mem p hq)) _ _ sr' hacc' hrun
      exact ⟨tr', by simp only [execPhis, ha, Option.bind_some]; exact htr', hrm'⟩

private structure ValidLoadCtx (src tgt : Func) where
  wf : LoadWF src
  hlen : tgt.blocks.val.length = src.blocks.val.length
  up : Pion.Array Std.I32
  hup_len : up.val.length = src.blocks.val.length
  hup_uniq : ∀ (prev s : Nat) (Bp : Block) (p : Std.I32),
    src.blocks.val[prev]? = some Bp → HasEdgeTo Bp.term s →
    up.val[s]? = some p → 0 ≤ p.val → p.val.toNat = prev
  outs : List (Pion.Array LFact)
  houts_len : outs.length = src.blocks.val.length
  hblk : ∀ (b : Nat) (Bs Bt : Block),
    src.blocks.val[b]? = some Bs → tgt.blocks.val[b]? = some Bt →
    Bs.term = Bt.term ∧ Bs.phis.val = Bt.phis.val ∧
    ∃ (fs0 out : Pion.Array LFact),
      outs[b]? = some out ∧
      walk_block src.ntemps fs0 Bs.insts Bt.insts = ok (.Ok out) ∧
      (∀ (p : Std.I32), up.val[b]? = some p → 0 ≤ p.val → p.val < b →
        ∃ outp, outs[p.val.toNat]? = some outp ∧ enter_facts outp Bs.phis = ok fs0) ∧
      ((∀ (p : Std.I32), up.val[b]? = some p → ¬ (0 ≤ p.val ∧ p.val < b)) → fs0.val = [])

private theorem validate_load_ctx {src tgt : Func} (hv : validate_load_fn src tgt = ok true) :
    Nonempty (ValidLoadCtx src tgt) := by
  unfold validate_load_fn at hv
  obtain ⟨wfc, hwfc, hv⟩ := bind_eq_ok hv
  split at hv
  · cases ok_inj' hv
  rename_i hwfc0
  have hwfc0' : wfc = 0#i32 := Classical.byContradiction hwfc0
  subst hwfc0'
  have hwf := wf_code_load_wf hwfc
  obtain ⟨nb, hnb, hv⟩ := bind_eq_ok hv
  obtain ⟨hnb1, _⟩ := arr_length_ok hnb
  obtain ⟨nbt, hnbt, hv⟩ := bind_eq_ok hv
  obtain ⟨hnbt1, _⟩ := arr_length_ok hnbt
  split at hv
  · cases ok_inj' hv
  rename_i hlen_eq
  have hlen : tgt.blocks.val.length = src.blocks.val.length := by
    have : nbt = nb := Classical.byContradiction hlen_eq
    subst this; omega
  obtain ⟨up, hup, hv⟩ := bind_eq_ok hv
  obtain ⟨hup_len, hup_uniq⟩ := unique_preds_spec hup
  obtain ⟨s, hs, hv⟩ := bind_eq_ok hv
  have hloop := loop_ok_inv
    (fun (q : Std.I32 × Pion.Array (Pion.Array LFact)) =>
      validate_load_fn_loop0.body nb src tgt up src.ntemps q.1 q.2)
    (fun q => 0 ≤ q.1.val ∧ q.1.val ≤ src.blocks.val.length ∧ q.2.val.length = q.1.val.toNat ∧
      ∀ (b : Nat) (Bs Bt : Block), b < q.1.val.toNat →
        src.blocks.val[b]? = some Bs → tgt.blocks.val[b]? = some Bt →
        Bs.term = Bt.term ∧ Bs.phis.val = Bt.phis.val ∧
        ∃ (fs0 out : Pion.Array LFact),
          q.2.val[b]? = some out ∧
          walk_block src.ntemps fs0 Bs.insts Bt.insts = ok (.Ok out) ∧
          (∀ (p : Std.I32), up.val[b]? = some p → 0 ≤ p.val → p.val < b →
            ∃ outp, q.2.val[p.val.toNat]? = some outp ∧ enter_facts outp Bs.phis = ok fs0) ∧
          ((∀ (p : Std.I32), up.val[b]? = some p → ¬ (0 ≤ p.val ∧ p.val < b)) → fs0.val = []))
    (fun s => match s with
      | .inl r => r = false
      | .inr (_, outs) => outs.val.length = src.blocks.val.length ∧
        ∀ (b : Nat) (Bs Bt : Block),
          src.blocks.val[b]? = some Bs → tgt.blocks.val[b]? = some Bt →
          Bs.term = Bt.term ∧ Bs.phis.val = Bt.phis.val ∧
          ∃ (fs0 out : Pion.Array LFact),
            outs.val[b]? = some out ∧
            walk_block src.ntemps fs0 Bs.insts Bt.insts = ok (.Ok out) ∧
            (∀ (p : Std.I32), up.val[b]? = some p → 0 ≤ p.val → p.val < b →
              ∃ outp, outs.val[p.val.toNat]? = some outp ∧ enter_facts outp Bs.phis = ok fs0) ∧
            ((∀ (p : Std.I32), up.val[b]? = some p → ¬ (0 ≤ p.val ∧ p.val < b)) → fs0.val = []))
    (by
      rintro ⟨b, outs⟩ cc ⟨hb0, hblen, hol, hall⟩ hc
      simp only at hb0 hblen hol hall hc
      unfold validate_load_fn_loop0.body at hc
      split at hc
      · rename_i hlt
        have hlt' : b.val < src.blocks.val.length := by have : b.val < nb.val := hlt; omega
        obtain ⟨Bs, hBs, hc⟩ := bind_eq_ok hc
        obtain ⟨Bt, hBt, hc⟩ := bind_eq_ok hc
        obtain ⟨_, hBsl, hBsv⟩ := arr_get_ok hBs
        obtain ⟨_, hBtl, hBtv⟩ := arr_get_ok hBt
        obtain ⟨tsame, htsame, hc⟩ := bind_eq_ok hc
        split at hc
        · cases ok_inj' hc; rfl
        rename_i htsamet
        have htsamet' : tsame = true := by cases tsame <;> simp_all
        subst htsamet'
        have hteq := term_same_eq htsame
        obtain ⟨Bs2, hBs2, hc⟩ := bind_eq_ok hc; rw [hBs] at hBs2; cases ok_inj' hBs2
        obtain ⟨Bt2, hBt2, hc⟩ := bind_eq_ok hc; rw [hBt] at hBt2; cases ok_inj' hBt2
        obtain ⟨psame, hpsame, hc⟩ := bind_eq_ok hc
        split at hc
        · cases ok_inj' hc; rfl
        rename_i hpsamet
        have hpsamet' : psame = true := by cases psame <;> simp_all
        subst hpsamet'
        have hpeq := phis_same_eq hpsame
        obtain ⟨p, hp, hc⟩ := bind_eq_ok hc
        obtain ⟨_, hpl, hpv⟩ := arr_get_ok hp
        obtain ⟨fs0, hfs0, hc⟩ := bind_eq_ok hc
        obtain ⟨Bs3, hBs3, hc⟩ := bind_eq_ok hc; rw [hBs] at hBs3; cases ok_inj' hBs3
        obtain ⟨Bt3, hBt3, hc⟩ := bind_eq_ok hc; rw [hBt] at hBt3; cases ok_inj' hBt3
        obtain ⟨wb, hwb, hc⟩ := bind_eq_ok hc
        cases wb with
        | Err _ => cases ok_inj' hc; rfl
        | Ok out =>
          cases ok_inj' hc
          have hadd := i32_add_val b 1#i32 (by simp; omega) (by simp; omega)
          simp only [i32_one_val] at hadd
          have hbtn : (Pion.I32.add b 1#i32).val.toNat = b.val.toNat + 1 := by omega
          dsimp only
          refine ⟨by omega, by omega, by simp only [Pion.Array.push, List.length_append, List.length_singleton, hol, hbtn], fun b' Bs' Bt' hb' hBs' hBt' => ?_⟩
          rw [hbtn] at hb'
          by_cases h1 : b' < b.val.toNat
          · obtain ⟨ht1, hp1, fs0', out', ho', hwb', hent', hemp'⟩ := hall b' Bs' Bt' h1 hBs' hBt'
            refine ⟨ht1, hp1, fs0', out', ?_, hwb', fun q hq hq0 hqb => ?_, hemp'⟩
            · simp only [Pion.Array.push]; rw [List.getElem?_append_left (by omega)]; exact ho'
            · obtain ⟨outq, hoq, hefq⟩ := hent' q hq hq0 hqb
              exact ⟨outq, by simp only [Pion.Array.push]; rw [List.getElem?_append_left (by omega)]; exact hoq, hefq⟩
          · have hbe : b' = b.val.toNat := by omega
            subst hbe
            rw [List.getElem?_eq_getElem hBsl, hBsv] at hBs'; cases hBs'
            rw [List.getElem?_eq_getElem hBtl, hBtv] at hBt'; cases hBt'
            refine ⟨hteq, hpeq, fs0, out, ?_, hwb, ?_, ?_⟩
            · simp only [Pion.Array.push]; rw [List.getElem?_append_right (by omega)]; simp [hol]
            · intro q hq hq0 hqb
              rw [List.getElem?_eq_getElem hpl, hpv] at hq; cases hq
              have hcond : ((decide (p >= 0#i32)) && (decide (p < b))) = true := by
                simp only [Bool.and_eq_true, decide_eq_true_eq, ge_iff_le, i32_le_iff, i32_lt_iff, i32_zero_val]
                exact ⟨hq0, by omega⟩
              simp only [hcond, ↓reduceIte] at hfs0
              obtain ⟨outp, houtp, hfs0⟩ := bind_eq_ok hfs0
              obtain ⟨_, houtpl, houtpv⟩ := arr_get_ok houtp
              obtain ⟨Bs4, hBs4, hfs0⟩ := bind_eq_ok hfs0; rw [hBs] at hBs4; cases ok_inj' hBs4
              obtain ⟨ef, hef, hfs0⟩ := bind_eq_ok hfs0; cases ok_inj' hfs0
              refine ⟨outp, ?_, hef⟩
              simp only [Pion.Array.push]
              rw [List.getElem?_append_left houtpl, List.getElem?_eq_getElem houtpl, houtpv]
            · intro hno
              have hnp := hno p (by rw [List.getElem?_eq_getElem hpl, hpv])
              have hcond : ((decide (p >= 0#i32)) && (decide (p < b))) = false := by
                simp only [Bool.and_eq_false_iff, decide_eq_false_iff_not, ge_iff_le, i32_le_iff, i32_lt_iff, i32_zero_val]
                by_cases h0 : 0 ≤ p.val
                · exact Or.inr (fun hlt' => hnp ⟨h0, by omega⟩)
                · exact Or.inl h0
              simp only [hcond, Bool.false_eq_true, ↓reduceIte] at hfs0
              cases ok_inj' hfs0; rfl
      · rename_i hge
        cases ok_inj' hc
        have hge' : ¬ (b.val < src.blocks.val.length) := by have : ¬ (b.val < nb.val) := hge; omega
        have hbeq : b.val.toNat = src.blocks.val.length := by omega
        refine ⟨by omega, fun b' Bs' Bt' hBs' hBt' => ?_⟩
        have hb' : b' < b.val.toNat := by
          have : b' < src.blocks.val.length := by
            by_contra hc'; rw [List.getElem?_eq_none (by omega)] at hBs'; cases hBs'
          omega
        exact hall b' Bs' Bt' hb' hBs' hBt')
    (0#i32, Pion.Array.ofList []) s hs ⟨by simp, by simp, rfl, fun _ _ _ h0 => by simp at h0⟩
  cases s with
  | inl r => have : r = false := hloop; subst this; cases ok_inj' hv
  | inr p =>
    obtain ⟨_, outs⟩ := p
    exact ⟨⟨hwf, hlen, up, hup_len, hup_uniq, outs.val, hloop.1, hloop.2⟩⟩

/-- **End-to-end soundness of `validate_load_fn`**: for any `WorldOracle W` satisfying
`MemCoherentOracle`, if `validate_load_fn src tgt = ok true`, then every terminating run of `src`
is matched by a run of `tgt` with the exact same outcome and world. -/
theorem validate_load_fn_sound {W : Type} (src tgt : Func) (oracle : WorldOracle W)
    (hmem : MemCoherentOracle oracle)
    (args : List (BitVec 64)) (w0 : W) (fuel : Nat) (res : TermOutcome W)
    (hv : validate_load_fn src tgt = ok true)
    (hsrc : evalFunc src oracle args w0 fuel = some res) :
    ∃ fuel', evalFunc tgt oracle args w0 fuel' = some res := by
  obtain ⟨rb, hcoh_ld, hcoh_st⟩ := hmem
  obtain ⟨C⟩ := validate_load_ctx hv
  -- Inductive simulation over `evalFrom` fuel:
  -- Whenever `src` enters block `b` from `prev` (either entry `prev = -1, b = 0`, or from a
  -- predecessor block `prev` whose final facts `outs[prev]` hold), `tgt` ends with the same outcome.
  have sim : ∀ (n : Nat) (prev : Int) (b : Nat) (s ts : MState W),
      ts.world = s.world → RegsMatch src.ntemps s.regs ts.regs →
      ((prev = -1 ∧ b = 0) ∨
        ∃ (p : Nat) (Bp : Block) (outp : Pion.Array LFact),
          prev = p ∧ src.blocks.val[p]? = some Bp ∧ HasEdgeTo Bp.term b ∧
          C.outs[p]? = some outp ∧ FactsHold oracle rb s.regs ts.regs s.world outp.val) →
      evalFrom oracle args src n prev b s = some res →
      evalFrom oracle args tgt n prev b ts = some res := by
    intro n
    induction n with
    | zero => intro _ _ _ _ _ _ _ h; simp [evalFrom] at h
    | succ n ih =>
      intro prev b s ts htw hrm hpre hrun
      simp only [evalFrom, runBlock] at hrun ⊢
      cases hBs : src.blocks.val[b]? with
      | none => rw [hBs] at hrun; simp at hrun
      | some Bs =>
        rw [hBs] at hrun
        have hbl : b < src.blocks.val.length := by
          by_contra hc; rw [List.getElem?_eq_none (by omega)] at hBs; cases hBs
        have hblt : b < tgt.blocks.val.length := by rw [C.hlen]; exact hbl
        obtain ⟨Bt, hBt⟩ : ∃ Bt, tgt.blocks.val[b]? = some Bt := ⟨_, List.getElem?_eq_getElem hblt⟩
        rw [hBt]
        dsimp only at hrun ⊢
        obtain ⟨hteq, hpeq, fs0, out, hout, hwb, hent, hemp⟩ := C.hblk b Bs Bt hBs hBt
        cases hph : execPhis oracle s.regs prev Bs.phis.val s.regs with
        | none => rw [hph] at hrun; simp at hrun
        | some sr1 =>
          rw [hph] at hrun; simp only [Option.bind_some] at hrun
          obtain ⟨tr1, htr1, hrm1⟩ := execPhis_match Bs.phis.val hrm
            (C.wf.phi_atoms b Bs hBs) s.regs ts.regs sr1 hrm hph
          rw [← hpeq, htr1]; simp only [Option.bind_some]
          -- Show fs0 holds at (sr1, tr1, s.world)
          have hfs0 : FactsHold oracle rb sr1 tr1 s.world fs0.val := by
            obtain ⟨upb, hupb⟩ : ∃ upb, C.up.val[b]? = some upb :=
              ⟨_, List.getElem?_eq_getElem (by rw [C.hup_len]; exact hbl)⟩
            by_cases hgood : 0 ≤ upb.val ∧ upb.val < b
            · obtain ⟨outp, houtp, hef⟩ := hent upb hupb hgood.1 hgood.2
              rcases hpre with ⟨_, hb0⟩ | ⟨p, Bp, outp', _, hBp, hedge, houtp', hhold⟩
              · omega
              · have hp_eq : upb.val.toNat = p := C.hup_uniq p b Bp upb hBp hedge hupb hgood.1
                rw [hp_eq, houtp'] at houtp; cases houtp
                exact enter_facts_spec (k := src.ntemps) (fun q hq => (C.wf.phi_dsts b Bs hBs q hq).1)
                  hhold hph hef
            · have hemp' := hemp (fun q hq => by rw [hupb] at hq; cases hq; exact hgood)
              intro f hf; rw [hemp'] at hf; cases hf
          cases hex : execInsts oracle args Bs.insts.val { regs := sr1, world := s.world } with
          | none => rw [hex] at hrun; simp at hrun
          | some s_end =>
            rw [hex] at hrun; simp only [Option.bind_some, Option.map_some] at hrun
            obtain ⟨ts_end, htex, htw_end, hrm_end, hfs_end⟩ :=
              walk_block_sim (s0 := { regs := sr1, world := s.world }) (ts0 := { regs := tr1, world := ts.world })
                hcoh_ld hcoh_st (C.wf.inst_dsts b Bs hBs) (C.wf.inst_atoms b Bs hBs)
                hwb hrm1 htw hfs0 hex
            rw [htex]; simp only [Option.map_some, Option.bind_some, ← hteq]
            have hterm_ok := C.wf.term_atoms b Bs hBs
            cases hterm : Bs.term with
            | Jmp d =>
              rw [hterm] at hrun; simp only at hrun ⊢
              cases hbid : blockId d with
              | none => rw [hbid] at hrun; simp at hrun
              | some d' =>
                rw [hbid] at hrun
                change evalFrom oracle args src n (↑b) d' s_end = some res at hrun
                change evalFrom oracle args tgt n (↑b) d' ts_end = some res
                have hd0 : 0 ≤ d.val ∧ d.val.toNat = d' := by
                  unfold blockId at hbid
                  split at hbid
                  · cases hbid; exact ⟨‹_›, rfl⟩
                  · cases hbid
                exact ih b d' s_end ts_end htw_end hrm_end
                  (Or.inr ⟨b, Bs, out, rfl, hBs, by rw [hterm]; exact hd0, hout, hfs_end⟩) hrun
            | Jnz a d1 d2 =>
              rw [hterm] at hrun; simp only at hrun ⊢
              rw [hterm] at hterm_ok
              rw [atomVal_match hrm_end .W hterm_ok]
              cases hbid : blockId (if atomVal oracle s_end.regs .W a ≠ 0 then d1 else d2) with
              | none => rw [hbid] at hrun; simp at hrun
              | some d' =>
                rw [hbid] at hrun
                change evalFrom oracle args src n (↑b) d' s_end = some res at hrun
                change evalFrom oracle args tgt n (↑b) d' ts_end = some res
                have hedge : HasEdgeTo Bs.term d' := by
                  rw [hterm]; unfold HasEdgeTo
                  by_cases hc : atomVal oracle s_end.regs .W a ≠ 0
                  · rw [if_pos hc] at hbid; unfold blockId at hbid
                    split at hbid
                    · cases hbid; exact Or.inl ⟨‹_›, rfl⟩
                    · cases hbid
                  · rw [if_neg hc] at hbid; unfold blockId at hbid
                    split at hbid
                    · cases hbid; exact Or.inr ⟨‹_›, rfl⟩
                    · cases hbid
                exact ih b d' s_end ts_end htw_end hrm_end
                  (Or.inr ⟨b, Bs, out, rfl, hBs, hedge, hout, hfs_end⟩) hrun
            | Ret has c a =>
              rw [hterm] at hrun; simp only at hrun ⊢
              rw [hterm] at hterm_ok
              rw [atomVal_match hrm_end c hterm_ok, htw_end]
              exact hrun
            | Hlt =>
              rw [hterm] at hrun; simp only at hrun ⊢
              rw [htw_end]; exact hrun
  exact ⟨fuel, sim fuel (-1) 0 { regs := fun _ => 0, world := w0 } { regs := fun _ => 0, world := w0 }
    rfl (fun _ _ => rfl) (Or.inl ⟨rfl, rfl⟩) hsrc⟩

end PionProofs.QbeTvLoad

