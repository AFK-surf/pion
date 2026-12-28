/-
What the kernels of the Lean mutation gate (tests/soundness/lean/src/lib.pion) do, proved about
the code that `pionc extract-lean` writes for them. tests/soundness/mutations.py appends this file
to that code and runs `lake env lean` in the Lake project of scripts/test-lean.sh: the base must
check with no error, and every mutant (one edit of lib.pion) must fail inside the theorem it names.

A kernel has a model in `Result`, a contract of the model, and `<kernel>.ref`: the program refines
the model. That holds for what the program returns; `second_or.total` also says that it returns.
-/
set_option linter.unusedVariables false
open PionLean.Sem Aeneas Aeneas.Std Result ControlFlow Aeneas.Std.WP

namespace Model

def clamp (x lo hi : Std.I32) : Result Std.I32 :=
  if x < lo then ok lo else if x > hi then ok hi else ok x

def first_or (xs : Pion.Array Std.I32) (d : Std.I32) : Result Std.I32 := do
  let n ← xs.length
  if n > 0#i32 then xs.get 0#i32 else ok d

def sign (x : Std.I32) : Result Std.I32 :=
  if x > 0#i32 then ok 1#i32 else if x < 0#i32 then ok (-1)#i32 else ok 0#i32

def half (x : Std.I32) : Result Std.I32 :=
  if x >= 0#i32 then Pion.I32.div x 2#i32 else ok 0#i32

def push_twice (xs : Pion.Array Std.I32) (v : Std.I32) : Result (Pion.Array Std.I32) :=
  ok ((xs.push v).push v)

def total_loop0.body (n : Std.I32) (xs : Pion.Array Std.I32) (i s : Std.I32) :
    Result (ControlFlow (Std.I32 × Std.I32) (Std.I32 × Std.I32)) := do
  if i < n then
    let x ← xs.get i
    ok (cont (Pion.I32.add i 1#i32, Pion.I32.add s x))
  else ok (done (i, s))

def total_loop0 (n : Std.I32) (xs : Pion.Array Std.I32) (i s : Std.I32) : Result (Std.I32 × Std.I32) :=
  loop (fun (i, s) => total_loop0.body n xs i s) (i, s)

def total (xs : Pion.Array Std.I32) : Result Std.I32 := do
  let n ← xs.length
  let (i, s) ← total_loop0 n xs 0#i32 0#i32
  ok s

def forward_b10 (v : Std.U64) : Result Std.U64 := do
  let t ← Pion.U64.shr (Pion.U64.band v 4294967295#u64) 8#u64
  ok (Pion.U64.band t 255#u64)

end Model

theorem Model.clamp_range (x lo hi : Std.I32) (h : lo.val ≤ hi.val) :
    clamp x lo hi ⦃ r => lo.val ≤ r.val ∧ r.val ≤ hi.val ⦄ := by
  unfold clamp
  split
  · simpa using h
  · rename_i h1
    have : ¬ x.val < lo.val := h1
    split
    · simpa using h
    · rename_i h2
      have : ¬ x.val > hi.val := h2
      simp only [spec_ok]; omega

theorem Model.half_bounds (x : Std.I32) (h : 0 ≤ x.val) : half x ⦃ r => 0 ≤ r.val ∧ r.val ≤ x.val ⦄ := by
  unfold half
  rw [if_pos (by simpa using h)]
  refine spec_mono (Pion.I32.div_spec (x := x) (y := 2#i32) (by simp) (by simp)) ?_
  intro z hz
  have h2 : (2#i32 : Std.I32).val = 2 := by simp
  rw [h2, Int.tdiv_eq_ediv_of_nonneg h] at hz
  omega

section
variable {Γ : Ctx} {H : Heap} {F : Locs}

theorem Px.soundk.clamp.ref {x lo hi : Std.I32} :
    Refines Γ H (Model.clamp x lo hi) (Px.soundk.clamp x lo hi) (Ok .none .none H) := by
  unfold Model.clamp Px.soundk.clamp; prefine

theorem Px.soundk.first_or.ref {xs : Pion.Array Std.I32} {a : Addr} {d : Std.I32} (h : H.rep F xs a) :
    Refines Γ H (Model.first_or xs d) (Px.soundk.first_or a d) (Ok .none .none H) := by
  unfold Model.first_or Px.soundk.first_or; prefine

theorem Px.soundk.sign.ref {x : Std.I32} :
    Refines Γ H (Model.sign x) (Px.soundk.sign x) (Ok .none .none H) := by
  unfold Model.sign Px.soundk.sign; prefine

theorem Px.soundk.half.ref {x : Std.I32} :
    Refines Γ H (Model.half x) (Px.soundk.half x) (Ok .none .none H) := by
  unfold Model.half Px.soundk.half; prefine

theorem Px.soundk.push_twice.ref {xs : Pion.Array Std.I32} {a : Addr} {v : Std.I32} (h : H.rep F xs a) :
    Refines Γ H (Model.push_twice xs v) (Px.soundk.push_twice a v) (Ok F F H) := by
  unfold Model.push_twice Px.soundk.push_twice; prefine

theorem Px.soundk.total.ref {xs : Pion.Array Std.I32} {a : Addr} (h : H.rep F xs a) :
    Refines Γ H (Model.total xs) (Px.soundk.total a) (Ok .none .none H) := by
  unfold Model.total Px.soundk.total; prefine

theorem Px.soundk.forward_b10.ref {v : Std.U64} :
    Refines Γ H (Model.forward_b10 v) (Px.soundk.forward_b10 v) (Ok .none .none H) := by
  unfold Model.forward_b10 Px.soundk.forward_b10; prefine

/-- `lo ≤ clamp x lo hi ≤ hi`, of the program. -/
theorem clamp_program {x lo hi : Std.I32} (h : lo.val ≤ hi.val) :
    Triple Γ (Px.soundk.clamp x lo hi) H fun r _ => lo.val ≤ r.val ∧ r.val ≤ hi.val := by
  refine Triple.mono (Px.soundk.clamp.ref.same) ?_
  rintro r H' ⟨_, e⟩
  simpa [e] using Model.clamp_range x lo hi h

/-- `0 ≤ half x ≤ x` for `x ≥ 0`, of the program. -/
theorem half_program {x : Std.I32} (h : 0 ≤ x.val) :
    Triple Γ (Px.soundk.half x) H fun r _ => 0 ≤ r.val ∧ r.val ≤ x.val := by
  refine Triple.mono (Px.soundk.half.ref.same) ?_
  rintro r H' ⟨_, e⟩
  simpa [e] using Model.half_bounds x h
end

section
open Iris Iris.BI Iris.ProgramLogic
variable {hlc : HasLC} {GF : BundledGFunctors} [PionGS hlc GF]
local bi (IProp GF)

/-- `at` is called only inside the array, so `second_or` returns: it neither panics nor is stuck. -/
theorem Px.soundk.second_or.total (a : Addr) (xs : List Std.I32) (d : Std.I32) (hl : xs.length ≤ Rt.maxLen) :
    arrPtsTo (a.ref (List Std.I32)) xs ⊢
      twpM (Px.soundk.second_or a d) (fun _ => iprop(arrPtsTo (a.ref (List Std.I32)) xs)) := by
  have hv : (Rt.len xs.length).val = xs.length := by
    unfold Rt.len Rt.maxLen at *
    have h : (BitVec.ofNat 32 xs.length).toNat = xs.length := by
      rw [BitVec.toNat_ofNat, Nat.mod_eq_of_lt (by omega)]
    simp only [Aeneas.Std.IScalar.val]
    rw [BitVec.toInt_eq_toNat_of_lt (by show 2 * (BitVec.ofNat 32 xs.length).toNat < 2 ^ 32; omega), h]
  unfold Px.soundk.second_or Px.soundk.«at» Rt.Array.length Rt.Array.get Rt.load
  iintro Hr
  pion_step; iintro Hr
  by_cases hc : 2 ≤ xs.length
  · have hp : (decide (Rt.len xs.length >= 2#i32)) = true := by
      simp only [decide_eq_true_eq, ge_iff_le, Aeneas.Std.IScalar.le_equiv, hv]
      simpa using hc
    have hn : (Rt.nth xs 1#i32 : PionM Std.I32) = pure (xs[1]'(by omega)) := by
      have h1 : (0 : Int) ≤ (1#i32 : Std.I32).val ∧ (1#i32 : Std.I32).val < xs.length := by
        constructor <;> simp <;> omega
      have hi : Rt.index 1#i32 xs.length = pure 1 := by unfold Rt.index; rw [if_pos h1]; rfl
      simp only [Rt.nth, hi, pionM_pure_bind, List.getElem?_eq_getElem (show 1 < xs.length by omega)]
    simp only [hp, ↓reduceIte]
    pion_step; iintro Hr
    rw [hn]
    pion_step; iexact Hr
  · have hp : (decide (Rt.len xs.length >= 2#i32)) = false := by
      simp only [decide_eq_false_iff_not, ge_iff_le, Aeneas.Std.IScalar.le_equiv, hv]
      simpa using hc
    simp only [hp, Bool.false_eq_true, ↓reduceIte]
    pion_step; iexact Hr
end
