/-
Examples for:
1. Panic vs UB separation and unified Aeneas scalar division/remainder (`divI32`,
   `remI32`, `panic_ne_ub`, `ubE_stuck`, `panicE_not_stuck`, `safe_div_42_6`).
2. a program that may panic (`maybePanicProg`) is proved
   `NotStuck` in `WP` (`maybePanicProg_wp`, `maybePanicProg_not_stuck`), while
   the same program cannot be proved terminating with `TWP`
   (`maybePanicProg_cannot_twp`).
3. Termination adequacy (`pion_total_adequate`, `pion_terminates_with_result`) on
   a `loopM` countdown verified with `TWP`.
4. Polymorphic `GF` instantiation: adequacy works for any `[PionGpreS .hasLC GF]`,
   including an extended user `GF` carrying extra ghost state beyond `PionS`.
5. Internal nondeterministic choice (`chooseM`): both outcomes reachable when `P`
   has two solutions (`chooseM_two_outcomes_reachable`), stuck when `P` has no
   solution (`chooseM_unsat_stuck`), and `pion_step` integration (`chooseM_pion_step_twp`).
-/

import PionLean.Sem

namespace PionLean.Sem.Examples

open Aeneas.Data.Coinductive
open Iris Iris.BI Iris.ProgramLogic Iris.ProgramLogic.Language Iris.ProgramLogic.Language.Notation
open Iris.Algebra

/-! ## 1. Panic vs UB separation and unified Aeneas `I32` division/remainder -/

/-- Intentional panic and undefined behavior are distinct failure kinds. -/
theorem panic_ne_ub (msg : String) (k : UBKind) : FailKind.panic msg ≠ FailKind.ub k := by
  intro h; cases h

/-- Division by zero produces undefined behavior (`UBKind.divByZero`). -/
theorem divI32_zero_is_ub (a : Aeneas.Std.I32) : divI32 a ⟨0#32⟩ = ubM .divByZero := by
  unfold divI32 iDiv
  simp

/-- `INT32_MIN / -1` produces undefined behavior (`UBKind.divOverflow`). -/
theorem divI32_min_neg_one_is_ub :
    divI32 ⟨BitVec.intMin 32⟩ ⟨BitVec.allOnes 32⟩ = ubM .divOverflow := by
  unfold divI32 iDiv
  have h0 : (BitVec.allOnes 32 == 0) = false := by decide
  have h1 : (BitVec.intMin 32 == BitVec.intMin 32 && BitVec.allOnes 32 == BitVec.allOnes 32) = true := by decide
  change (if (BitVec.allOnes 32 == 0) then _ else if (BitVec.intMin 32 == BitVec.intMin 32 && BitVec.allOnes 32 == BitVec.allOnes 32) then _ else _) = _
  rw [h0, h1]; simp

/-- `INT32_MIN % -1` produces undefined behavior (`UBKind.divOverflow`). -/
theorem remI32_min_neg_one_is_ub :
    remI32 ⟨BitVec.intMin 32⟩ ⟨BitVec.allOnes 32⟩ = ubM .divOverflow := by
  unfold remI32 iRem
  have h0 : (BitVec.allOnes 32 == 0) = false := by decide
  have h1 : (BitVec.intMin 32 == BitVec.intMin 32 && BitVec.allOnes 32 == BitVec.allOnes 32) = true := by decide
  change (if (BitVec.allOnes 32 == 0) then _ else if (BitVec.intMin 32 == BitVec.intMin 32 && BitVec.allOnes 32 == BitVec.allOnes 32) then _ else _) = _
  rw [h0, h1]; simp

/-- Verified safe division using `twpM_iDiv` on `Aeneas.Std.I32`. -/
theorem safe_div_42_6 {hlc : HasLC} {GF : BundledGFunctors} [PionGS hlc GF] :
    (True : IProp GF) ⊢ twpM (divI32 ⟨42#32⟩ ⟨6#32⟩) (fun r => iprop(⌜r = ⟨7#32⟩⌝)) := by
  iintro -
  iapply twpM_iDiv (ty := .I32) ⟨42#32⟩ ⟨6#32⟩ (by decide) (by intro ⟨h, _⟩; exact absurd h (by decide))
  ipureintro; decide

/-! ## 2. Panic is `NotStuck` in `WP`, but cannot terminate in `TWP` -/

/-- Program that panics when `b = true` and returns `0#32` when `b = false`. -/
def maybePanicProg (b : Bool) : Expr :=
  if b then panicE "boom" else ITree.ret (.bits 32 0#32)

/-- Iris `WP` proof: `maybePanicProg b` is `NotStuck` for ALL `b` (panics are not UB),
    and whenever it returns a value, that value is `0#32`. -/
theorem maybePanicProg_wp {hlc : HasLC} {GF : BundledGFunctors} [PionGS hlc GF]
    (b : Bool) (t0 : Trace) :
    (traceIs t0 ∗ noCallbacks : IProp GF) ⊢
      WP (maybePanicProg b) @ Stuckness.NotStuck ; ⊤ {{ v, ⌜v = Val.bits 32 0#32⌝ }} := by
  iintro ⟨Htr, _⟩
  cases b with
  | true =>
    unfold maybePanicProg; simp only [↓reduceIte]
    iapply wp_panic "boom" t0
    inext; iexact Htr
  | false =>
    unfold maybePanicProg; simp only [Bool.false_eq_true, ↓reduceIte]
    iapply wp_value'
    ipureintro; rfl

/-- Iris-free safety adequacy: `maybePanicProg b` NEVER reaches a stuck configuration
    for any `b : Bool`. -/
theorem maybePanicProg_not_stuck (b : Bool) (ct : CodeTable)
    {t2 : List Expr} {σ₂ : PionState} {e2 : Expr}
    (hsteps : ([maybePanicProg b], ⟨∅, [], [], ct, 0⟩) -·->ₜₚ* (t2, σ₂)) (hmem : e2 ∈ t2) :
    PrimStep.NotStuck (e2, σ₂) :=
  pion_not_stuck_of_wp (GF := PionS) (maybePanicProg b) [] ct
    (fun _ => by
      iintro H
      iapply wp_wand $$ [H]
      · iapply maybePanicProg_wp b [] $$ H
      iintro %_ _; itrivial)
    hsteps hmem

/-- Negative termination check: the panicking branch (`maybePanicProg true`) CANNOT be
    proved terminating using `TWP`, because `panic` enters `ITree.div` and diverges. -/
theorem maybePanicProg_cannot_twp (ct : CodeTable) :
    ¬ (∀ [hGS : PionGS .hasLC PionS], hGS.ct = ct →
        @traceIs .hasLC PionS hGS [] ∗ @noCallbacks .hasLC PionS hGS ⊢
          iprop(WP (maybePanicProg true) @ Stuckness.NotStuck ; ⊤ [{ _v, True }])) := by
  intro htwp
  have hsn : Relation.StronglyNormalizing Language.ErasedStep ([maybePanicProg true], ⟨∅, [], [], ct, 0⟩) :=
    (pion_total_adequate (GF := PionS) (maybePanicProg true) [] ct (fun _ => True)
      (fun hct => by
        iintro H
        iapply twp.wand $$ [H]
        · iapply htwp hct $$ H
        iintro %_ _; ipureintro; trivial)).1
  let σ0 : PionState := ⟨∅, [], [], ct, 0⟩
  let σ1 : PionState := { σ0 with trace := [.abort "boom"] }
  have hstep1 : ([maybePanicProg true], σ0) -·->ₜₚ ([ITree.div], σ1) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (maybePanicProg true, σ0) [] (ITree.div, σ1, []) := by
      unfold maybePanicProg panicE failE; simp only [↓reduceIte]
      exact PionPrimStep.panic_step
    simpa using Language.Step.atomic hprim [] []
  have hself : ([(ITree.div : Expr)], σ1) -·->ₜₚ ([(ITree.div : Expr)], σ1) := by
    refine ⟨[], ?_⟩
    simpa using Language.Step.atomic (PionPrimStep.div_step (σ := σ1)) [] []
  have hsn1 : Relation.StronglyNormalizing Language.ErasedStep ([(ITree.div : Expr)], σ1) :=
    hsn.inv hstep1
  have hno_loop : ∀ x : List Expr × PionState, Relation.StronglyNormalizing Language.ErasedStep x →
      ¬ (x -·->ₜₚ x) := by
    intro x hacc
    induction hacc with
    | intro a _ ih => intro haa; exact ih a haa haa
  exact hno_loop ([(ITree.div : Expr)], σ1) hsn1 hself

/-! ## 3. Terminating loop verified with `TWP` and exported via `pion_total_adequate` -/

/-- Simple `U32` countdown loop expressed with `loopM`. -/
def countdownBody (k : Aeneas.Std.U32) : PionM (Aeneas.Std.U32 ⊕ Aeneas.Std.U32) :=
  if k.bv == 0#32 then
    pure (.inr k)
  else
    pure (.inl ⟨k.bv - 1#32⟩)

def countdownLoop (n : Aeneas.Std.U32) : PionM Aeneas.Std.U32 :=
  loopM countdownBody n

/-- `TWP` proof that `countdownLoop n` terminates and returns `0#32`. -/
theorem countdownLoop_twp {hlc : HasLC} {GF : BundledGFunctors} [PionGS hlc GF]
    (n : Aeneas.Std.U32) :
    (True : IProp GF) ⊢ twpM (countdownLoop n) (fun r => iprop(⌜r = ⟨0#32⟩⌝)) := by
  unfold countdownLoop
  iintro -
  iapply loopM_twp_decr (measure := fun k : Aeneas.Std.U32 => k.bv.toNat)
    (Inv := fun _ => iprop(True))
    (Post := fun r => iprop(⌜r = ⟨0#32⟩⌝))
    countdownBody (fun k => by
      iintro -
      unfold countdownBody
      cases h0 : (k.bv == 0#32) with
      | true =>
        simp only [↓reduceIte]
        iapply twpM_ret
        ipureintro
        have hbv : k.bv = 0#32 := eq_of_beq h0
        cases k; dsimp at hbv; subst hbv; rfl
      | false =>
        simp only [Bool.false_eq_true, ↓reduceIte]
        iapply twpM_ret
        isplitr; · itrivial
        ipureintro
        have hne : k.bv ≠ 0#32 := by intro heq; rw [heq] at h0; simp at h0
        have hpos : 0 < k.bv.toNat := by
          cases hnat : k.bv.toNat with
          | zero => exact (hne (BitVec.eq_of_toNat_eq (by simpa using hnat))).elim
          | succ _ => exact Nat.succ_pos _
        have hle : (1#32 : BitVec 32) ≤ k.bv := BitVec.le_def.mpr (by simpa using Nat.succ_le_of_lt hpos)
        have hsub : (k.bv - 1#32).toNat = k.bv.toNat - 1 := by
          rw [BitVec.toNat_sub_of_le hle]; simp
        change (k.bv - 1#32).toNat < k.bv.toNat
        rw [hsub]; omega) n
  itrivial

/-- Iris-free termination + safety + result adequacy via `pion_total_adequate`
    (polymorphic in any `[PionGpreS .hasLC GF]`). -/
theorem countdownLoop_total_adequate {GF : BundledGFunctors} [PionGpreS .hasLC GF]
    (n : Aeneas.Std.U32) (ct : CodeTable) :
    Relation.StronglyNormalizing Language.ErasedStep ([liftVal (countdownLoop n)], ⟨∅, [], [], ct, 0⟩) ∧
    (∀ t2 σ₂ e2, ([liftVal (countdownLoop n)], ⟨∅, [], [], ct, 0⟩) -·->ₜₚ* (t2, σ₂) →
      e2 ∈ t2 → PrimStep.NotStuck (e2, σ₂)) ∧
    (∀ v t2' σ₂, ([liftVal (countdownLoop n)], ⟨∅, [], [], ct, 0⟩) -·->ₜₚ* (ITree.ret v :: t2', σ₂) →
      v = Codec.encode (⟨0#32⟩ : Aeneas.Std.U32)) :=
  pion_total_adequate (GF := GF) (liftVal (countdownLoop n)) [] ct
    (fun v => v = Codec.encode (⟨0#32⟩ : Aeneas.Std.U32)) fun _ => by
      have htwp := countdownLoop_twp (hlc := .hasLC) (GF := GF) n
      unfold twpM at htwp
      iintro -
      iapply twp.wand $$ []
      · iapply htwp; itrivial
      iintro %v ⟨%r, %hv, %hr⟩
      ipureintro; subst hr; exact hv

/-- Direct termination witness: `countdownLoop n` always terminates in finitely many
    steps with result `Codec.encode (0#u32)`. -/
theorem countdownLoop_terminates_with_0 (n : Aeneas.Std.U32) (ct : CodeTable) :
    ∃ (t2' : List Expr) (σ₂ : PionState),
      ([liftVal (countdownLoop n)], ⟨∅, [], [], ct, 0⟩) -·->ₜₚ*
        (ITree.ret (Codec.encode (⟨0#32⟩ : Aeneas.Std.U32)) :: t2', σ₂) := by
  obtain ⟨v, t2', σ₂, hreach, _, hv⟩ :=
    pion_terminates_with_result (GF := PionS) (liftVal (countdownLoop n)) [] ct
      (fun v => v = Codec.encode (⟨0#32⟩ : Aeneas.Std.U32)) fun _ => by
        have htwp := countdownLoop_twp (hlc := .hasLC) (GF := PionS) n
        unfold twpM at htwp
        iintro -
        iapply twp.wand $$ []
        · iapply htwp; itrivial
        iintro %v ⟨%r, %hv, %hr⟩
        ipureintro; subst hr; exact hv
  subst hv
  exact ⟨t2', σ₂, hreach⟩

/-! ## 4. Polymorphic `GF` check: extended ghost-functor bundle beyond `PionS` -/

/-- Example extended ghost-functor bundle adding a user `TokenF` alongside `PionS`. -/
abbrev ExtendedPionS : BundledGFunctors :=
  PionSWith (fun _ => ⟨TokenF⟩)

/-- `pion_total_adequate` instantiates cleanly on an extended `GF` (`ExtendedPionS`). -/
theorem countdownLoop_extendedGF_adequate (n : Aeneas.Std.U32) (ct : CodeTable) :
    Relation.StronglyNormalizing Language.ErasedStep ([liftVal (countdownLoop n)], ⟨∅, [], [], ct, 0⟩) :=
  (countdownLoop_total_adequate (GF := ExtendedPionS) n ct).1

/-! ## 5. Internal nondeterministic choice (`chooseM`) witnesses & `pion_step` check -/

/-- When `P : Bool → Prop` has two solutions (`true` and `false`), BOTH outcomes
    are reachable from `chooseM Bool P` in a single step without changing heap or trace. -/
theorem chooseM_two_outcomes_reachable (σ : PionState) :
    ([liftVal (chooseM Bool (fun _ => True))], σ) -·->ₜₚ* ([ITree.ret (.bool true)], σ) ∧
    ([liftVal (chooseM Bool (fun _ => True))], σ) -·->ₜₚ* ([ITree.ret (.bool false)], σ) := by
  have hreach : ∀ b : Bool,
      ([liftVal (chooseM Bool (fun _ => True))], σ) -·->ₜₚ* ([ITree.ret (.bool b)], σ) := by
    intro b
    have hstep : ([liftVal (chooseM Bool (fun _ => True))], σ) -·->ₜₚ ([ITree.ret (.bool b)], σ) := by
      refine ⟨[], ?_⟩
      have hprim : (liftVal (chooseM Bool (fun _ => True)), σ) -<[]>->
          (ITree.ret (.bool b), σ, []) := by
        have hprim0 : PionPrimStep (chooseE (fun v => ∃ a : Bool, v = Codec.encode a ∧ True), σ) []
            (ITree.ret (.bool b), σ, []) :=
          PionPrimStep.choose_step (v := .bool b) (k := ITree.ret) (σ := σ) ⟨b, rfl, trivial⟩
        let f : Val → Expr := fun v =>
          (match Codec.decode (α := Bool) v with
           | some a => ITree.ret a
           | none => (ubM .typeError : PionM Bool)).bind (fun a => ITree.ret (Codec.encode a))
        have hprim1 := Language.Context.primStep_fill (K := fun e : Expr => e.bind f) hprim0
        have hf : f (.bool b) = ITree.ret (.bool b) := by
          dsimp only [f]
          rw [show Codec.decode (α := Bool) (.bool b) = some b from rfl, itree_ret_bind]
          rfl
        rw [itree_ret_bind, hf] at hprim1
        have hfeq : liftVal (chooseM Bool (fun _ => True)) =
            (chooseE (fun v => ∃ a : Bool, v = Codec.encode a ∧ True)).bind f := by
          unfold liftVal chooseM
          rw [itree_bind_assoc]
          congr 1; funext v
          dsimp only [f]
          cases Codec.decode (α := Bool) v <;> rfl
        rw [hfeq]
        exact hprim1
      simpa using Language.Step.atomic hprim [] []
    exact FromMathlib.Relation.ReflTransGen.refl.tail hstep
  exact ⟨hreach true, hreach false⟩

/-- When `P : Bool → Prop` has no solution, `chooseM Bool P` is stuck (`¬ PrimStep.NotStuck`). -/
theorem chooseM_unsat_stuck (σ : PionState) :
    ¬ PrimStep.NotStuck (liftVal (chooseM Bool (fun _ => False)), σ) := by
  rintro (hval | ⟨obs, e', σ', efs, hstep⟩)
  · unfold liftVal chooseM chooseE at hval
    rw [itree_bind_assoc, itree_vis_bind] at hval
    simp at hval
  · unfold liftVal chooseM chooseE at hstep
    rw [itree_bind_assoc, itree_vis_bind] at hstep
    generalize heq : ITree.vis (E := PionE)
        (.choose (fun v => ∃ a : Bool, v = Codec.encode a ∧ False)) _ = lhs at hstep
    cases hstep with
    | choose_step hp =>
      obtain ⟨heq1, _⟩ := ITree.vis_inj heq
      cases heq1
      obtain ⟨_, _, hfalse⟩ := hp
      exact hfalse
    | div_step => exact (ITree.vis_ne_div heq).elim
    | _ => cases (ITree.vis_inj heq).1

/-- `pion_step` handles `chooseM` directly and under `>>=` in both `twpM` and `wpM`. -/
theorem chooseM_pion_step_twp {hlc : HasLC} {GF : BundledGFunctors} [PionGS hlc GF] :
    (True : IProp GF) ⊢
      twpM (do
        let b ← chooseM Bool (fun _ => True)
        pure (if b then (⟨1#32⟩ : Aeneas.Std.U32) else (⟨1#32⟩ : Aeneas.Std.U32)))
        (fun r => iprop(⌜r = ⟨1#32⟩⌝)) := by
  iintro -
  pion_step
  isplitr; · ipureintro; exact ⟨true, trivial⟩
  iintro %b _
  pion_step
  cases b <;> (ipureintro; rfl)

theorem chooseM_pion_step_wp {hlc : HasLC} {GF : BundledGFunctors} [PionGS hlc GF] :
    (True : IProp GF) ⊢
      wpM (do
        let b ← chooseM Bool (fun _ => True)
        pure (if b then (⟨1#32⟩ : Aeneas.Std.U32) else (⟨1#32⟩ : Aeneas.Std.U32)))
        (fun r => iprop(⌜r = ⟨1#32⟩⌝)) := by
  iintro -
  pion_step
  isplitr; · ipureintro; exact ⟨false, trivial⟩
  iintro !> %b _
  pion_step
  cases b <;> (ipureintro; rfl)

end PionLean.Sem.Examples
