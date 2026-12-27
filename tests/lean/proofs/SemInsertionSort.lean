/-
Total-correctness Iris `TWP` verification of `algos.insertion_sort` over real
32-bit `Aeneas.Std.I32` arrays using `pion_bind`, `pion_step`, and `arrPtsTo`
ProofMode instances, plus an Iris-free termination & sortedness adequacy theorem.
-/

import PionLean.Sem

namespace PionLean.Sem.Examples

open Aeneas.Data.Coinductive
open Iris Iris.BI Iris.ProgramLogic Iris.ProgramLogic.Language Iris.ProgramLogic.Language.Notation
open Iris.Std

abbrev I32 := Aeneas.Std.I32
abbrev I32_MAX_NAT : Nat := 2147483647

private abbrev i32OfNat (n : Nat) : I32 := ⟨BitVec.ofInt 32 n⟩
private abbrev i32Sub1 (x : I32) : I32 := ⟨x.bv - 1#32⟩
private abbrev i32Add1 (x : I32) : I32 := ⟨x.bv + 1#32⟩
private abbrev i32Lt (x y : I32) : Bool := x.bv.slt y.bv
private abbrev i32Le (x y : I32) : Prop := x.bv.toInt ≤ y.bv.toInt

/-! ## 1. Array operations built directly on `readM` / `writeM` -/

def arrLen (r : Ref (List I32)) : PionM I32 := do
  let xs ← readM r
  if xs.length ≤ I32_MAX_NAT then
    pure (i32OfNat xs.length)
  else
    panicM "arrLen overflow"

def arrGet (r : Ref (List I32)) (i : I32) : PionM I32 := do
  let xs ← readM r
  if h : 0 ≤ i.bv.toInt ∧ i.bv.toInt < xs.length then
    pure (xs[i.bv.toInt.toNat]'(by omega))
  else
    panicM "arrGet out of bounds"

def arrSwap (r : Ref (List I32)) (i j : I32) : PionM Unit := do
  let xs ← readM r
  if h : 0 ≤ i.bv.toInt ∧ i.bv.toInt < xs.length ∧ 0 ≤ j.bv.toInt ∧ j.bv.toInt < xs.length then
    let vi := xs[i.bv.toInt.toNat]'(by omega)
    let vj := xs[j.bv.toInt.toNat]'(by omega)
    writeM r ((xs.set i.bv.toInt.toNat vj).set j.bv.toInt.toNat vi)
  else
    panicM "arrSwap out of bounds"

/-! ## 2. `algos.insertion_sort` (real 32-bit `I32` arithmetic) -/

def insertion_sort_inner_body (a : Ref (List I32)) (j : I32) : PionM (I32 ⊕ Unit) := do
  if i32Lt ⟨0#32⟩ j then
    let x ← arrGet a (i32Sub1 j)
    let y ← arrGet a j
    if i32Lt y x then
      arrSwap a (i32Sub1 j) j
      pure (.inl (i32Sub1 j))
    else
      pure (.inr ())
  else
    pure (.inr ())

def insertion_sort_outer_body (a : Ref (List I32)) (n : I32) (i : I32) :
    PionM (I32 ⊕ Unit) := do
  if i32Lt i n then
    let _ ← loopM (insertion_sort_inner_body a) i
    pure (.inl (i32Add1 i))
  else
    pure (.inr ())

def insertion_sort (a : Ref (List I32)) : PionM Unit := do
  let n ← arrLen a
  loopM (insertion_sort_outer_body a n) (i32OfNat 1)

/-- Top-level program allocating `l0`, sorting it in place, and returning the sorted list. -/
def sortAndRead (l0 : List I32) : PionM (List I32) := do
  let a ← allocM l0
  insertion_sort a
  readM a

/-! ## 3. Pure `I32` sortedness, permutation, and swap-step lemmas -/

def Sorted (l : List I32) : Prop :=
  ∀ p q, p < q → (hp : p < l.length) → (hq : q < l.length) → i32Le l[p] l[q]

def SortedPrefix (l : List I32) (k : Nat) : Prop :=
  ∀ p q, p < q → q < k → (hp : p < l.length) → (hq : q < l.length) → i32Le l[p] l[q]

def AlmostSorted (l : List I32) (i j : Nat) : Prop :=
  ∀ p q, p < q → q ≤ i → p ≠ j → q ≠ j →
    (hp : p < l.length) → (hq : q < l.length) → i32Le l[p] l[q]

def SuffixGe (l : List I32) (i j : Nat) : Prop :=
  ∀ q, j < q → q ≤ i → (hj : j < l.length) → (hq : q < l.length) → i32Le l[j] l[q]

def InnerPureInv (l0 : List I32) (i : Nat) (j : I32) (xs : List I32) : Prop :=
  xs.length = l0.length ∧ xs.Perm l0 ∧
  0 ≤ j.bv.toInt ∧ j.bv.toInt ≤ i ∧
  AlmostSorted xs i j.bv.toInt.toNat ∧ SuffixGe xs i j.bv.toInt.toNat

def InnerPurePost (l0 : List I32) (i : Nat) (xs : List I32) : Prop :=
  xs.length = l0.length ∧ xs.Perm l0 ∧ SortedPrefix xs (i + 1)

private theorem i32Sub1_toInt {j : I32} (hj : 0 < j.bv.toInt) :
    (i32Sub1 j).bv.toInt = j.bv.toInt - 1 := by
  have hlt : j.bv.toInt < 2147483648 := by simpa using (BitVec.toInt_lt (x := j.bv))
  change (j.bv - 1#32).toInt = j.bv.toInt - 1
  rw [BitVec.toInt_sub]
  have h1 : (1#32 : BitVec 32).toInt = 1 := by decide
  rw [h1]
  exact Int.bmod_eq_of_le (by omega) (by omega)

private theorem i32Add1_toInt {i : I32} (hi0 : 0 ≤ i.bv.toInt) (hi1 : i.bv.toInt < I32_MAX_NAT) :
    (i32Add1 i).bv.toInt = i.bv.toInt + 1 := by
  unfold I32_MAX_NAT at hi1
  change (i.bv + 1#32).toInt = i.bv.toInt + 1
  rw [BitVec.toInt_add]
  have h1 : (1#32 : BitVec 32).toInt = 1 := by decide
  rw [h1]
  exact Int.bmod_eq_of_le (by omega) (by omega)

private theorem i32OfNat_toInt {n : Nat} (hn : n ≤ I32_MAX_NAT) :
    (i32OfNat n).bv.toInt = n := by
  unfold I32_MAX_NAT at hn
  change (BitVec.ofInt 32 n).toInt = n
  rw [BitVec.toInt_ofInt]
  exact Int.bmod_eq_of_le (by omega) (by omega)

private theorem getElem_cons_of_zero {α : Type _} {x : α} {xs : List α} {k : Nat}
    (hk : k < (x :: xs).length) (h0 : k = 0) : (x :: xs)[k] = x := by
  subst h0; rfl

private theorem getElem_cons_of_pos {α : Type _} {x : α} {xs : List α} {k : Nat}
    (hk : k < (x :: xs).length) (hp : 0 < k) :
    (x :: xs)[k] = xs[k - 1]'(by simp at hk; omega) := by
  cases k with
  | zero => omega
  | succ n => rfl

private theorem list_swap_perm (l : List I32) (i j : Nat) (hi : i < l.length) (hj : j < l.length) :
    ((l.set i l[j]).set j l[i]).Perm l := by
  by_cases heq : i = j
  · subst heq; simp [List.set_getElem_self]
  · suffices h : ∀ (m : List I32) (a b : Nat) (ha : a < m.length) (hb : b < m.length),
        a < b → ((m.set a m[b]).set b m[a]).Perm m by
      rcases Nat.lt_or_gt_of_ne heq with hlt | hgt
      · exact h l i j hi hj hlt
      · have hcomm : (l.set i l[j]).set j l[i] = (l.set j l[i]).set i l[j] := by
          apply List.ext_getElem; · simp
          · intro k hk1 hk2
            simp only [List.getElem_set]
            by_cases hkj : k = j
            · subst k
              simp [heq]
            · by_cases hki : k = i
              · subst k
                have hij : j ≠ i := Ne.symm heq
                simp [hij]
              · have hjk : j ≠ k := Ne.symm hkj
                have hik : i ≠ k := Ne.symm hki
                simp [hjk, hik]
        rw [hcomm]; exact h l j i hj hi hgt
    intro m a b ha hb hab
    have htake_len : (m.take a).length = a := by simp; omega
    have hmid_len : ((m.drop (a + 1)).take (b - a - 1)).length = b - a - 1 := by simp; omega
    have hsplit : m = m.take a ++ m[a] :: ((m.drop (a + 1)).take (b - a - 1) ++ m[b] :: m.drop (b + 1)) := by
      apply List.ext_getElem
      · simp; omega
      · intro k hk1 hk2
        by_cases hka : k < a
        · rw [List.getElem_append_left (by omega), List.getElem_take]
        · rw [List.getElem_append_right (by omega)]
          by_cases hkeq : k = a
          · subst k; rw [getElem_cons_of_zero _ (by omega)]
          · rw [getElem_cons_of_pos _ (by omega)]
            by_cases hkb : k < b
            · rw [List.getElem_append_left (by omega), List.getElem_take, List.getElem_drop]
              congr 1; omega
            · rw [List.getElem_append_right (by omega)]
              by_cases hkbeq : k = b
              · subst k; rw [getElem_cons_of_zero _ (by omega)]
              · rw [getElem_cons_of_pos _ (by omega), List.getElem_drop]
                congr 1; omega
    have hswap : (m.set a m[b]).set b m[a] =
        m.take a ++ m[b] :: ((m.drop (a + 1)).take (b - a - 1) ++ m[a] :: m.drop (b + 1)) := by
      apply List.ext_getElem
      · simp; omega
      · intro k hk1 hk2
        by_cases hka : k < a
        · rw [List.getElem_append_left (by omega), List.getElem_take]
          have h1 : b ≠ k := by omega
          have h2 : a ≠ k := by omega
          simp only [List.getElem_set, h1, h2, ↓reduceIte]
        · rw [List.getElem_append_right (by omega)]
          by_cases hkeq : k = a
          · subst k
            have h1 : b ≠ a := by omega
            rw [getElem_cons_of_zero _ (by omega)]
            simp only [List.getElem_set, h1, ↓reduceIte]
          · rw [getElem_cons_of_pos _ (by omega)]
            by_cases hkb : k < b
            · rw [List.getElem_append_left (by omega), List.getElem_take, List.getElem_drop]
              have h1 : b ≠ k := by omega
              have h2 : a ≠ k := by omega
              simp only [List.getElem_set, h1, h2, ↓reduceIte]
              congr 1; omega
            · rw [List.getElem_append_right (by omega)]
              by_cases hkbeq : k = b
              · subst k
                rw [getElem_cons_of_zero _ (by omega), List.getElem_set_self]
              · rw [getElem_cons_of_pos _ (by omega), List.getElem_drop]
                have h1 : b ≠ k := by omega
                have h2 : a ≠ k := by omega
                simp only [List.getElem_set, h1, h2, ↓reduceIte]
                congr 1; omega
    rw [hswap]
    have hperm_mid :
        (m.take a ++ m[b] :: ((m.drop (a + 1)).take (b - a - 1) ++ m[a] :: m.drop (b + 1))).Perm
        (m.take a ++ m[a] :: ((m.drop (a + 1)).take (b - a - 1) ++ m[b] :: m.drop (b + 1))) := by
      apply List.Perm.append_left
      exact (List.Perm.cons _ List.perm_middle).trans
        ((List.Perm.swap _ _ _).trans (List.Perm.cons _ List.perm_middle.symm))
    exact hperm_mid.trans (List.Perm.of_eq hsplit.symm)

private theorem inner_pure_swap {l0 xs : List I32} {i : Nat} {j : I32}
    (hi : i < l0.length) (hinv : InnerPureInv l0 i j xs) (hj : 0 < j.bv.toInt)
    (hgt : (xs[j.bv.toInt.toNat]'(by rcases hinv with ⟨hlen, _, _, hji, _, _⟩; omega)).bv.toInt <
           (xs[(i32Sub1 j).bv.toInt.toNat]'(by
             rcases hinv with ⟨hlen, _, _, hji, _, _⟩; have := i32Sub1_toInt hj; omega)).bv.toInt) :
    let j1 := (i32Sub1 j).bv.toInt.toNat
    let jn := j.bv.toInt.toNat
    have h1 : j1 < xs.length := by rcases hinv with ⟨hlen, _, _, hji, _, _⟩; have := i32Sub1_toInt hj; omega
    have h2 : jn < xs.length := by rcases hinv with ⟨hlen, _, _, hji, _, _⟩; omega
    InnerPureInv l0 i (i32Sub1 j) ((xs.set j1 xs[jn]).set jn xs[j1]) := by
  rcases hinv with ⟨hlen, hperm, hj0, hji, halm, hsuf⟩
  have hsub := i32Sub1_toInt hj
  have hj1_eq : (i32Sub1 j).bv.toInt.toNat = j.bv.toInt.toNat - 1 := by omega
  dsimp only
  set j1 := (i32Sub1 j).bv.toInt.toNat
  set jn := j.bv.toInt.toNat
  have h1 : j1 < xs.length := by omega
  have h2 : jn < xs.length := by omega
  set xs' := (xs.set j1 xs[jn]).set jn xs[j1]
  have hlen' : xs'.length = xs.length := by simp [xs']
  have hget : ∀ k (hk : k < xs'.length),
      xs'[k] = if k = jn then xs[j1] else if k = j1 then xs[jn] else xs[k]'(by omega) := by
    intro k hk
    by_cases hkn : k = jn
    · subst k; simp [xs']
    · by_cases hk1 : k = j1
      · subst k
        have hne : jn ≠ j1 := by omega
        simp [xs', hkn, hne]
      · have hne1 : jn ≠ k := Ne.symm hkn
        have hne2 : j1 ≠ k := Ne.symm hk1
        simp [xs', hkn, hk1, hne1, hne2]
  refine ⟨by omega, (list_swap_perm xs j1 jn h1 h2).trans hperm,
    by omega, by omega, ?_, ?_⟩
  · intro p q hpq hqi hpne hqne hp hq
    rw [hget p hp, hget q hq]
    by_cases hpj : p = jn
    · subst p
      have hqne1 : q ≠ jn := by omega
      have hqne2 : q ≠ j1 := by omega
      simp only [↓reduceIte, hqne1, hqne2]
      exact halm j1 q (by omega) hqi (by omega) hqne1 h1 (by omega)
    · by_cases hqj : q = jn
      · subst q
        have hpne2 : p ≠ j1 := by omega
        simp only [hpj, hpne2, ↓reduceIte]
        exact halm p j1 (by omega) (by omega) hpj (by omega) (by omega) h1
      · have hpne2 : p ≠ j1 := by omega
        have hqne2 : q ≠ j1 := by omega
        simp only [hpj, hpne2, hqj, hqne2, ↓reduceIte]
        exact halm p q hpq hqi hpj hqj (by omega) (by omega)
  · intro q hqgt hqi hj' hq
    rw [hget j1 hj', hget q hq]
    have hne1 : j1 ≠ jn := by omega
    simp only [hne1, ↓reduceIte]
    by_cases hqj : q = jn
    · subst q; simp only [↓reduceIte]; exact Int.le_of_lt hgt
    · have hqne2 : q ≠ j1 := by omega
      simp only [hqj, hqne2, ↓reduceIte]
      exact hsuf q (by omega) hqi h2 (by omega)

private theorem inner_pure_done {l0 xs : List I32} {i : Nat} {j : I32}
    (_hi : i < l0.length) (hinv : InnerPureInv l0 i j xs)
    (hd : j.bv.toInt ≤ 0 ∨
      ∀ (h1 : j.bv.toInt.toNat - 1 < xs.length) (h2 : j.bv.toInt.toNat < xs.length),
        i32Le xs[j.bv.toInt.toNat - 1] xs[j.bv.toInt.toNat]) :
    InnerPurePost l0 i xs := by
  rcases hinv with ⟨hlen, hperm, hj0, hji, halm, hsuf⟩
  refine ⟨hlen, hperm, fun p q hpq hqi hp hq => ?_⟩
  have hqi' : q ≤ i := by omega
  by_cases hpj : p = j.bv.toInt.toNat
  · subst hpj; exact hsuf q hpq hqi' hp hq
  · by_cases hqj : q = j.bv.toInt.toNat
    · subst hqj
      rcases hd with hle0 | hcmp
      · omega
      · have h1 : j.bv.toInt.toNat - 1 < xs.length := by omega
        by_cases hpeq : p = j.bv.toInt.toNat - 1
        · subst hpeq; exact hcmp h1 hq
        · exact Int.le_trans
            (halm p (j.bv.toInt.toNat - 1) (by omega) (by omega) hpj (by omega) hp h1)
            (hcmp h1 hq)
    · exact halm p q hpq hqi' hpj hqj hp hq

/-! ## 4. Iris `TotalWeakestPre` proofs (array helpers + `insertion_sort`) -/

section SortProof

variable {hlc : HasLC} {GF : BundledGFunctors} [PionGS hlc GF]
local bi (IProp GF)

theorem arrLen_twp (r : Ref (List I32)) (xs : List I32) (hlen : xs.length ≤ I32_MAX_NAT) :
    arrPtsTo r xs ⊢
      twpM (arrLen r) (fun n => iprop(⌜n = i32OfNat xs.length⌝ ∗ arrPtsTo r xs)) := by
  unfold arrLen
  iintro Hr
  pion_step; iintro Hr
  simp only [hlen, ↓reduceIte]
  pion_step; isplitr; · ipureintro; rfl
  iexact Hr

theorem arrGet_twp (r : Ref (List I32)) (xs : List I32) (i : I32)
    (hi0 : 0 ≤ i.bv.toInt) (hi1 : i.bv.toInt < xs.length) :
    arrPtsTo r xs ⊢
      twpM (arrGet r i) (fun v => iprop(⌜v = xs[i.bv.toInt.toNat]'(by omega)⌝ ∗ arrPtsTo r xs)) := by
  unfold arrGet
  iintro Hr
  pion_step; iintro Hr
  simp only [hi0, hi1, and_self, ↓reduceDIte]
  pion_step; isplitr; · ipureintro; rfl
  iexact Hr

theorem arrSwap_twp (r : Ref (List I32)) (xs : List I32) (i j : I32)
    (hi0 : 0 ≤ i.bv.toInt) (hi1 : i.bv.toInt < xs.length)
    (hj0 : 0 ≤ j.bv.toInt) (hj1 : j.bv.toInt < xs.length) :
    arrPtsTo r xs ⊢
      twpM (arrSwap r i j) (fun _ =>
        arrPtsTo r ((xs.set i.bv.toInt.toNat (xs[j.bv.toInt.toNat]'(by omega))).set
          j.bv.toInt.toNat (xs[i.bv.toInt.toNat]'(by omega)))) := by
  unfold arrSwap
  iintro Hr
  pion_step; iintro Hr
  simp only [hi0, hi1, hj0, hj1, and_self, ↓reduceDIte]
  pion_step; iintro Hr
  iexact Hr

-- === BEGIN INSERTION_SORT IRIS PROOF ===
theorem insertion_sort_inner_twp (a : Ref (List I32)) (l0 : List I32) (i : Nat)
    (hi : i < l0.length) :
    ∀ j : I32,
      (∃ xs, ⌜InnerPureInv l0 i j xs⌝ ∗ arrPtsTo a xs) ⊢
        twpM (loopM (insertion_sort_inner_body a) j)
          (fun _ => iprop(∃ xs', ⌜InnerPurePost l0 i xs'⌝ ∗ arrPtsTo a xs')) := by
  apply loopM_twp_decr (measure := fun j : I32 => j.bv.toInt.toNat)
  intro j; iintro ⟨%xs, %hI, Ha⟩; unfold insertion_sort_inner_body
  by_cases hj : i32Lt ⟨0#32⟩ j = true
  · simp only [hj, ↓reduceIte]
    have hj_pos : 0 < j.bv.toInt := by simpa [i32Lt, BitVec.slt_iff_toInt_lt] using hj
    have hsub := i32Sub1_toInt hj_pos
    have ⟨hlen, _, _, hji, _, _⟩ := hI
    pion_bind; iapply twpM_wand $$ [Ha]
    · iapply arrGet_twp a xs (i32Sub1 j) (by omega) (by omega) $$ Ha
    iintro %x ⟨%hx, Ha⟩
    pion_bind; iapply twpM_wand $$ [Ha]
    · iapply arrGet_twp a xs j (by omega) (by omega) $$ Ha
    iintro %y ⟨%hy, Ha⟩
    by_cases hxy : i32Lt y x = true
    · simp only [hxy, ↓reduceIte]
      have hlt : y.bv.toInt < x.bv.toInt := by simpa [i32Lt, BitVec.slt_iff_toInt_lt] using hxy
      pion_bind; iapply twpM_wand $$ [Ha]
      · iapply arrSwap_twp a xs (i32Sub1 j) j (by omega) (by omega) (by omega) (by omega) $$ Ha
      iintro %_ Ha; pion_step
      isplitl [Ha]
      · iexists _; isplitr
        · ipureintro; exact inner_pure_swap hi hI hj_pos (by rwa [hx, hy] at hlt)
        · iexact Ha
      · ipureintro; omega
    · simp only [hxy, Bool.false_eq_true, ↓reduceIte]; pion_step; iexists xs
      isplitr
      · ipureintro; apply inner_pure_done hi hI; right; intro h1 h2
        have hle : x.bv.toInt ≤ y.bv.toInt := by
          have := mt (BitVec.slt_iff_toInt_lt (x := y.bv) (y := x.bv)).mpr hxy; omega
        have hidx : xs[(i32Sub1 j).bv.toInt.toNat]'(by omega) = xs[j.bv.toInt.toNat - 1]'h1 := by
          congr 1; omega
        change xs[j.bv.toInt.toNat - 1].bv.toInt ≤ xs[j.bv.toInt.toNat].bv.toInt
        rw [← hidx, ← hx, ← hy]; exact hle
      · iexact Ha
  · simp only [hj, Bool.false_eq_true, ↓reduceIte]; pion_step; iexists xs
    isplitr
    · ipureintro; apply inner_pure_done hi hI; left
      have := mt (BitVec.slt_iff_toInt_lt (x := (0#32 : BitVec 32)) (y := j.bv)).mpr hj
      have h0 : (0#32 : BitVec 32).toInt = 0 := by decide
      omega
    · iexact Ha

theorem insertion_sort_twp (a : Ref (List I32)) (l0 : List I32) (hlenMax : l0.length ≤ I32_MAX_NAT) :
    arrPtsTo a l0 ⊢
      twpM (insertion_sort a) (fun _ =>
        iprop(∃ l', arrPtsTo a l' ∗ ⌜l'.length = l0.length ∧ Sorted l' ∧ l'.Perm l0⌝)) := by
  unfold insertion_sort; iintro Ha
  pion_bind; iapply twpM_wand $$ [Ha]
  · iapply arrLen_twp a l0 hlenMax $$ Ha
  iintro %n ⟨%hn, Ha⟩; subst hn
  have hn_int := i32OfNat_toInt hlenMax
  let OuterInv : I32 → IProp GF := fun i => iprop%
    ∃ xs, ⌜xs.length = l0.length ∧ xs.Perm l0 ∧ 1 ≤ i.bv.toInt ∧
      (l0.length = 0 → i.bv.toInt = 1) ∧ (l0.length > 0 → i.bv.toInt ≤ l0.length) ∧
      SortedPrefix xs i.bv.toInt.toNat⌝ ∗ arrPtsTo a xs
  iapply loopM_twp_decr (measure := fun i : I32 => l0.length - i.bv.toInt.toNat)
    (Inv := OuterInv) (body := insertion_sort_outer_body a (i32OfNat l0.length))
  · intro i; iintro ⟨%xs, %⟨hlen, hperm, hi1, hzero, hpos, hsp⟩, Ha⟩
    unfold insertion_sort_outer_body
    by_cases hlt : i32Lt i (i32OfNat l0.length) = true
    · simp only [hlt, ↓reduceIte]
      have hlt_int : i.bv.toInt < l0.length := by
        dsimp only [i32Lt] at hlt
        rw [BitVec.slt_iff_toInt_lt, hn_int] at hlt
        exact hlt
      have hadd := i32Add1_toInt (i := i) (by omega) (by omega)
      pion_bind; iapply twpM_wand $$ [Ha]
      · iapply insertion_sort_inner_twp a l0 i.bv.toInt.toNat (by omega) i
        iexists xs; iframe Ha; ipureintro
        exact ⟨hlen, hperm, by omega, by omega,
          fun p q hpq hqi _ hqne hp hq => hsp p q hpq (by omega) hp hq,
          fun q hqgt hqi _ _ => by omega⟩
      iintro %_ ⟨%xs', %⟨hlen', hperm', hsp'⟩, Ha⟩; pion_step
      isplitl [Ha]
      · iexists xs'; iframe Ha; ipureintro
        refine ⟨hlen', hperm', by omega, by omega, by omega, ?_⟩
        have hnat : (i32Add1 i).bv.toInt.toNat = i.bv.toInt.toNat + 1 := by omega
        rw [hnat]; exact hsp'
      · ipureintro; omega
    · simp only [hlt, Bool.false_eq_true, ↓reduceIte]; pion_step; iexists xs; iframe Ha; ipureintro
      have hge : l0.length ≤ i.bv.toInt := by
        have := mt (BitVec.slt_iff_toInt_lt (x := i.bv) (y := (i32OfNat l0.length).bv)).mpr hlt
        omega
      exact ⟨hlen, fun p q hpq hp hq => hsp p q hpq (by omega) hp hq, hperm⟩
  · iexists l0; iframe Ha; ipureintro
    have h1 : (i32OfNat 1).bv.toInt = 1 := by decide
    exact ⟨rfl, List.Perm.refl _, by omega, by omega, by omega, fun p q hpq hq1 _ _ => by omega⟩

/-- Explicit framed corollary: any disjoint heap/ghost resource `F` is preserved untouched. -/
theorem insertion_sort_twp_framed (a : Ref (List I32)) (l0 : List I32) (F : IProp GF)
    (hlenMax : l0.length ≤ I32_MAX_NAT) :
    arrPtsTo a l0 ∗ F ⊢
      twpM (insertion_sort a) (fun _ =>
        iprop((∃ l', arrPtsTo a l' ∗ ⌜l'.length = l0.length ∧ Sorted l' ∧ l'.Perm l0⌝) ∗ F)) := by
  iintro ⟨Ha, HF⟩
  iapply twpM_wand $$ [Ha]
  · iapply insertion_sort_twp a l0 hlenMax $$ Ha
  iintro %_ Hpost; iframe Hpost HF
-- === END INSERTION_SORT IRIS PROOF ===

end SortProof

/-! ## 5. Iris-free total-correctness adequacy for `insertion_sort` -/

/-- End-to-end Iris-free adequacy: `sortAndRead l0` terminates from an empty heap
    and returns a sorted permutation of `l0`. -/
theorem insertion_sort_adequate (l0 : List I32) (hlenMax : l0.length ≤ I32_MAX_NAT) :
    ∃ (l' : List I32) (t2 : List Expr) (σ₂ : PionState),
      ([liftVal (sortAndRead l0)], ⟨∅, [], [], fun _ => none, 0⟩) -·->ₜₚ* (ITree.ret (Codec.encode l') :: t2, σ₂) ∧
      l'.length = l0.length ∧ Sorted l' ∧ l'.Perm l0 := by
  obtain ⟨v, t2, σ₂, hsteps, _, hv⟩ :=
    pion_terminates_with_result (GF := PionS) (liftVal (sortAndRead l0)) [] (fun _ => none)
      (fun v => ∃ l' : List I32, v = Codec.encode l' ∧ l'.length = l0.length ∧ Sorted l' ∧ l'.Perm l0)
      (fun _ => by
        iintro -
        have hsort : (True : IProp PionS) ⊢
            twpM (sortAndRead l0) (fun l' => iprop(⌜l'.length = l0.length ∧ Sorted l' ∧ l'.Perm l0⌝)) := by
          iintro -
          unfold sortAndRead
          pion_step; iintro %a Ha
          pion_bind; iapply twpM_wand $$ [Ha]
          · iapply insertion_sort_twp a l0 hlenMax
            unfold arrPtsTo arrPtsToFrac; iexact Ha
          iintro %_ ⟨%l', Ha', %hl'⟩
          pion_step; iintro Ha'
          ipureintro; exact hl'
        iapply twp.wand $$ []
        · unfold twpM at hsort; iapply hsort; itrivial
        iintro %v ⟨%l', %hv', %hl'⟩
        ipureintro; exact ⟨l', hv', hl'⟩)
  obtain ⟨l', rfl, hl'⟩ := hv
  exact ⟨l', t2, σ₂, hsteps, hl'⟩

end PionLean.Sem.Examples
