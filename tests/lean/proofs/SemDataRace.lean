/-
Examples for data-race detection and synchronized concurrency.
1. Fractional read (`l ↦{q} v`) and exclusive write (`l ↦ v`) hide the two-step
   read/write protocol from users.
2. An unsynchronized two-thread concurrent-write program (`racyWrites`) has a
   concrete execution that reaches a stuck failure state (`racyWrites_can_race`),
   and therefore cannot be verified under `NotStuck` (`racyWrites_cannot_verify`).
3. A spinlock-protected two-thread counter (`twoThreadCounter`) verifies under
   the two-step non-atomic semantics using Aeneas `I32` scalars: lock and join
   cells use single-step atomics (`casE`, `atomicReadE`, `atomicWriteE`), while
   the protected counter cell uses ordinary two-step non-atomic `readE`/`writeE`.
-/

import PionLean.Sem

namespace PionLean.Sem.Examples

open Aeneas.Data.Coinductive
open Iris Iris.BI Iris.ProofMode Iris.ProgramLogic Iris.ProgramLogic.Language Iris.ProgramLogic.Language.Notation
open Iris.Std

private abbrev i32Val (n : Int) : Val :=
  Val.bits 32 (BitVec.ofInt 32 n)

/-! ## 1. Fractional read & exclusive write hide two-step details -/

/-- Users can read with any fractional permission `q` and write with full permission
    without seeing `readStart`/`readFinish` or `writeStart`/`writeFinish`. -/
theorem frac_read_and_write_example {hlc : HasLC} {GF : BundledGFunctors} [PionGS hlc GF]
    (l : Loc) (q : Qp) (v : Val) :
    ((l ↦{.own q} v) : IProp GF) ⊢ WP (readE l) @ Stuckness.NotStuck ; ⊤ [{ r, ⌜r = v⌝ ∗ (l ↦{.own q} v) }] := by
  iintro Hl
  iapply twp_read l (.own q) v $$ [$Hl]
  iintro Hl
  isplitr; · ipureintro; rfl
  iexact Hl

/-! ## 2. Unsynchronized concurrent writes reach a stuck data-race state -/

def raceCodeTable : CodeTable
  | "race::writer" => some fun env _ =>
      match env with
      | [.loc l, v] => writeE l v
      | _ => ubE .typeError
  | _ => none

/-- Allocates `l := 0`, spawns a thread writing `1` non-atomically, and concurrently
    writes `2` non-atomically in the main thread without synchronization. -/
def racyWrites : Expr :=
  (allocE (i32Val 0)).bind fun vl =>
    match vl with
    | .loc l =>
      (spawnE "race::writer" [.loc l, i32Val 1]).bind fun _ =>
        writeE l (i32Val 2)
    | _ => ubE .typeError

/-- Concrete interleaving where thread 1 starts writing `l` (`lock := .writing`)
    and thread 2's concurrent `writeE l (i32Val 1)` is stuck (data race!). -/
theorem racyWrites_can_race :
    ∃ (t2 : List Expr) (σ₂ : PionState) (e_stuck : Expr),
      ([racyWrites], ⟨∅, [], [], raceCodeTable⟩) -·->ₜₚ* (t2, σ₂) ∧
      e_stuck ∈ t2 ∧
      ¬ PrimStep.NotStuck (e_stuck, σ₂) := by
  let σ0 : PionState := ⟨∅, [], [], raceCodeTable⟩
  let c0 : Cell := Cell.mk (i32Val 0) .idle false (fun _ => True)
  let cWr : Cell := { c0 with lock := .writing }
  let h1 : PionMapF Cell := Iris.Std.insert ∅ 0 c0
  let h2 : PionMapF Cell := Iris.Std.insert h1 0 cWr
  let σ1 : PionState := { σ0 with heap := h1 }
  let σ2 : PionState := { σ1 with heap := h2 }
  let e1 : Expr := (spawnE "race::writer" [.loc 0, i32Val 1]).bind fun _ => writeE 0 (i32Val 2)
  let eMain : Expr := writeE 0 (i32Val 2)
  let eMainMid : Expr := ITree.vis (.writeFinish 0 (i32Val 2)) (fun _ => ITree.ret .unit)
  let eWorker : Expr := writeE 0 (i32Val 1)
  have hstep1 : ([racyWrites], σ0) -·->ₜₚ ([e1], σ1) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (racyWrites, σ0) [] (e1, σ1, []) := by
      unfold racyWrites allocE
      rw [itree_vis_bind]
      have h := PionPrimStep.alloc_step (v := i32Val 0)
        (k := fun l => (ITree.ret (Val.loc l)).bind fun vl =>
          match vl with
          | Val.loc l' => (spawnE "race::writer" [.loc l', i32Val 1]).bind fun _ => writeE l' (i32Val 2)
          | _ => ubE .typeError)
        (σ := σ0) (l := 0) (LawfulPartialMap.get?_empty 0)
      rw [itree_ret_bind] at h
      exact h
    simpa using Language.Step.atomic hprim [] []
  have hstep2 : ([e1], σ1) -·->ₜₚ ([eMain, eWorker], σ1) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e1, σ1) [] (eMain, σ1, [eWorker]) := by
      dsimp only [e1]; unfold spawnE
      rw [itree_vis_bind]
      have h := PionPrimStep.spawn_step (id := "race::writer") (env := [.loc 0, i32Val 1])
        (k := fun _ => (ITree.ret Val.unit).bind fun _ => writeE 0 (i32Val 2))
        (σ := σ1) (body := fun env _ => match env with | [.loc l, v] => writeE l v | _ => ubE .typeError)
        rfl
      have heq : (ITree.ret (E := PionE) Val.unit).bind (fun _ => writeE 0 (i32Val 2)) = eMain :=
        itree_ret_bind _ _
      rw [← heq]
      exact h
    simpa using Language.Step.atomic hprim [] []
  have hstep3 : ([eMain, eWorker], σ1) -·->ₜₚ ([eMainMid, eWorker], σ2) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (eMain, σ1) [] (eMainMid, σ2, []) := by
      dsimp only [eMain]; unfold writeE
      exact PionPrimStep.writeStart_step (l := 0) (c := c0)
        (k := fun _ => ITree.vis (.writeFinish 0 (i32Val 2)) (fun _ => ITree.ret Val.unit))
        (σ := σ1) (LawfulPartialMap.get?_insert_eq rfl) rfl
    simpa using Language.Step.atomic hprim [] [eWorker]
  have hstuck : ¬ PrimStep.NotStuck (eWorker, σ2) := by
    rintro (hval | ⟨obs, e', σ', efs, hstep⟩)
    · simp [eWorker, writeE] at hval
    · generalize heq : eWorker = lhs at hstep
      cases hstep with
      | writeStart_step hget hlk =>
        obtain ⟨heq1, _⟩ := ITree.vis_inj heq
        cases heq1
        have hg : Iris.Std.get? σ2.heap 0 = some cWr := LawfulPartialMap.get?_insert_eq rfl
        rw [hg] at hget; cases hget
        cases hlk
      | div_step => exact ITree.vis_ne_div heq
      | _ => cases (ITree.vis_inj heq).1
  have hreach : ([racyWrites], σ0) -·->ₜₚ* ([eMainMid, eWorker], σ2) :=
    (((FromMathlib.Relation.ReflTransGen.refl).tail hstep1).tail hstep2).tail hstep3
  exact ⟨[eMainMid, eWorker], σ2, eWorker, hreach, by simp, hstuck⟩

/-- Soundness consequence: `racyWrites` cannot be proved safe under `NotStuck`. -/
theorem racyWrites_cannot_verify :
    ¬ (∀ [hGS : PionGS .hasLC PionS], hGS.ct = raceCodeTable →
        @traceIs .hasLC PionS hGS [] ∗ @noCallbacks .hasLC PionS hGS ⊢
          iprop(WP racyWrites @ Stuckness.NotStuck ; ⊤ {{ _v, True }})) := by
  intro hwp
  obtain ⟨t2, σ₂, e_stuck, hsteps, hmem, hstuck⟩ := racyWrites_can_race
  exact hstuck (pion_not_stuck_of_wp (GF := PionS) racyWrites [] raceCodeTable hwp hsteps hmem)

/-! ## 3. Spinlock-protected two-thread counter under the new two-step semantics -/

def newlock : Expr := allocE (.bool false)
def acquire (lk : Loc) : Expr := callE "spinlock::acquire" [.loc lk] []
def release (lk : Loc) : Expr := atomicWriteE lk (.bool false)

def spawnThread (id : ClosId) (env : List Val) : Expr :=
  (allocE (Codec.encode (none : Option Val))).bind fun vl =>
    match vl with
    | .loc l =>
      (spawnE "spawn::wrapper" [.loc l, .clos id env]).bind fun _ =>
        ITree.ret (.loc l)
    | _ => ubE .typeError

def joinThread (l : Loc) : Expr :=
  callE "spawn::join" [.loc l] []

/-- Code table for spinlock, joinable spawn, and worker threads.
    Notice: lock (`lk`) and join handle (`l`) use single-step atomic operations;
    the mutex-protected counter (`c`) uses ordinary two-step non-atomic `readE`/`writeE`. -/
def counterCodeTable : CodeTable
  | "spinlock::acquire" => some fun env _ =>
      match env with
      | [.loc lk] =>
        (casE lk (.bool false) (.bool true)).bind fun b =>
          match b with
          | .bool true => ITree.ret .unit
          | _ => callE "spinlock::acquire" [.loc lk] []
      | _ => ubE .typeError
  | "spawn::wrapper" => some fun env _ =>
      match env with
      | [.loc l, .clos id fenv] =>
        (callE id fenv []).bind fun r =>
          atomicWriteE l (Codec.encode (some r))
      | _ => ubE .typeError
  | "spawn::join" => some fun env _ =>
      match env with
      | [.loc l] =>
        (atomicReadE l).bind fun v =>
          match Codec.decode (α := Option Val) v with
          | some (some r) => ITree.ret r
          | some none => callE "spawn::join" [.loc l] []
          | none => ubE .typeError
      | _ => ubE .typeError
  | "counter::worker" => some fun env _ =>
      match env with
      | [.loc lk, .loc c] =>
        (acquire lk).bind fun _ =>
          (readE c).bind fun v =>
            match v with
            | .bits 32 bv =>
              (writeE c (.bits 32 (bv + 1#32))).bind fun _ =>
                release lk
            | _ => ubE .typeError
      | _ => ubE .typeError
  | _ => none

def twoThreadCounter : Expr :=
  newlock.bind fun vlk =>
    match vlk with
    | .loc lk =>
      (allocE (.bits 32 0#32)).bind fun vc =>
        match vc with
        | .loc c =>
          (spawnThread "counter::worker" [.loc lk, .loc c]).bind fun vh1 =>
            match vh1 with
            | .loc h1 =>
              (spawnThread "counter::worker" [.loc lk, .loc c]).bind fun vh2 =>
                match vh2 with
                | .loc h2 =>
                  (joinThread h1).bind fun _ =>
                    (joinThread h2).bind fun _ =>
                      (acquire lk).bind fun _ =>
                        (readE c).bind fun res =>
                          (release lk).bind fun _ =>
                            ITree.ret res
                | _ => ubE .typeError
            | _ => ubE .typeError
        | _ => ubE .typeError
    | _ => ubE .typeError

def spinlockN : Namespace := ndot nroot "spinlock"
def spawnN : Namespace := ndot nroot "spawn"

section CounterSpecs

variable {hlc : HasLC} {GF : BundledGFunctors} [PionGS hlc GF]
local bi (IProp GF)

def lockInv (γ : GName) (lk : Loc) (R : IProp GF) : IProp GF := iprop%
  ∃ b : Bool, (lk ↦ .bool b) ∗ (if b then True else token γ ∗ R)

def isLock (γ : GName) (lk : Loc) (R : IProp GF) : IProp GF :=
  inv spinlockN (lockInv γ lk R)

instance instIsLockPersistent (γ : GName) (lk : Loc) (R : IProp GF) :
    Persistent (isLock γ lk R) := by
  unfold isLock; infer_instance

instance instIsLockIsExcept0 (γ : GName) (lk : Loc) (R : IProp GF) :
    IsExcept0 (isLock γ lk R) := by
  unfold isLock; infer_instance

instance instIsLockIntoInv (γ : GName) (lk : Loc) (R : IProp GF) :
    IntoInv (isLock γ lk R) spinlockN where

set_option synthInstance.checkSynthOrder false in
instance instIsLockIntoAcc (γ : GName) (lk : Loc) (R : IProp GF) (E : CoPset) :
    IntoAcc (X := Unit) (isLock γ lk R) (↑spinlockN ⊆ E) iprop(True)
      (fupd E (E \ ↑spinlockN)) (fupd (E \ ↑spinlockN) E)
      (fun _ => iprop(▷ lockInv γ lk R)) (fun _ => iprop(▷ lockInv γ lk R)) (fun _ => none) := by
  unfold isLock; exact intoAcc_inv spinlockN (lockInv γ lk R) E

theorem isLock_of_inv (γ : GName) (lk : Loc) (R : IProp GF) :
    inv spinlockN (lockInv γ lk R) ⊢ isLock γ lk R := by
  unfold isLock; iintro H; iexact H

theorem newlock_spec (R : IProp GF) :
    R ⊢ WP newlock @ Stuckness.NotStuck ; ⊤ {{ v, ∃ (γ : GName) (lk : Loc), ⌜v = .loc lk⌝ ∗ isLock γ lk R }} := by
  iintro HR
  unfold newlock
  iapply wp_fupd
  pion_step
  iintro !> %lk HlkRaw
  imod token_alloc with ⟨%γ, Hγ⟩
  imod inv_alloc spinlockN ⊤ (lockInv γ lk R) $$ [HlkRaw Hγ HR] with #Hinv
  · inext; unfold lockInv; iexists false; simp only [Bool.false_eq_true, ↓reduceIte]; iframe HlkRaw Hγ HR
  imodintro
  iexists γ, lk
  isplitr; · ipureintro; rfl
  iapply isLock_of_inv $$ Hinv

theorem acquire_spec
    (hAcq : PionGS.ct (hlc := hlc) (GF := GF) "spinlock::acquire" = counterCodeTable "spinlock::acquire")
    (γ : GName) (lk : Loc) (R : IProp GF) :
    isLock γ lk R ⊢ WP (acquire lk) @ Stuckness.NotStuck ; ⊤ {{ v, ⌜v = .unit⌝ ∗ token γ ∗ R }} := by
  iintro #Hlk
  iloeb as IH
  unfold acquire
  iapply wp_call hAcq
  iintro !>; dsimp only
  pion_bind
  iinv Hlk with G1
  unfold lockInv
  icases G1 with ⟨%b, >Hpt, Hcond⟩
  cases b with
  | false =>
    simp only [Bool.false_eq_true, ↓reduceIte]
    iapply wp_cas_suc_step lk (.bool false) (.bool false) (.bool true) rfl
    iframe Hpt
    iintro !> Hpt
    imodintro
    isplitl [Hpt]
    · inext; iexists true; simp only [↓reduceIte]; iframe Hpt
    dsimp only; pion_step
    isplitr; · ipureintro; rfl
    icases Hcond with ⟨Htok, HR⟩
    iframe Htok HR
  | true =>
    simp only [↓reduceIte]
    iapply wp_cas_fail_step lk (.bool true) (.bool false) (.bool true) (by intro h; cases h)
    iframe Hpt
    iintro !> Hpt
    imodintro
    isplitl [Hpt]
    · inext; iexists true; simp only [↓reduceIte]; iframe Hpt
    dsimp only; iexact IH

theorem release_spec (γ : GName) (lk : Loc) (R : IProp GF) :
    isLock γ lk R ∗ token γ ∗ R ⊢ WP (release lk) @ Stuckness.NotStuck ; ⊤ {{ v, ⌜v = .unit⌝ }} := by
  iintro ⟨#Hlk, Htok, HR⟩
  unfold release
  iinv Hlk with G1
  unfold lockInv
  icases G1 with ⟨%b, >Hpt, _⟩
  pion_step
  iintro !> Hpt
  imodintro
  isplitl [Hpt Htok HR]
  · inext; iexists false; simp only [Bool.false_eq_true, ↓reduceIte]; iframe Hpt Htok HR
  ipureintro; rfl

/-- `isLock` works directly with `iintro #Hlk`, `iinv`, `iframe`,
    and `iapply` without ever calling `unfold isLock`. -/
theorem isLock_proofmode_no_unfold
    (hAcq : PionGS.ct (hlc := hlc) (GF := GF) "spinlock::acquire" = counterCodeTable "spinlock::acquire")
    (γ : GName) (lk : Loc) (R : IProp GF) :
    isLock γ lk R ⊢
      WP ((atomicReadE lk).bind fun _ => (acquire lk).bind fun _ => release lk)
        @ Stuckness.NotStuck ; ⊤ {{ v, ⌜v = .unit⌝ ∗ isLock γ lk R }} := by
  iintro #Hlk
  pion_bind
  iinv Hlk with G1
  unfold lockInv
  icases G1 with ⟨%b, >Hpt, Hcond⟩
  pion_step
  iintro !> Hpt
  imodintro
  isplitl [Hpt Hcond]
  · inext; iexists b; iframe Hpt Hcond
  pion_bind
  iapply wp_wand $$ []
  · iapply acquire_spec hAcq γ lk R $$ Hlk
  iintro %_ ⟨_, Htok, HR⟩
  iapply wp_wand $$ [Htok HR]
  · iapply release_spec γ lk R $$ [$Hlk $Htok $HR]
  iintro %v %hv
  isplitr; · ipureintro; exact hv
  iframe Hlk

def spawnInv (γ : GName) (l : Loc) (Ψ : Val → IProp GF) : IProp GF := iprop%
  ∃ ov : Option Val, (l ↦ Codec.encode ov) ∗
    match ov with
    | none => True
    | some w => Ψ w ∨ token γ

def joinHandle (l : Loc) (Ψ : Val → IProp GF) : IProp GF := iprop%
  ∃ γ : GName, token γ ∗ inv spawnN (spawnInv γ l Ψ)

theorem spawn_spec
    (hWrap : PionGS.ct (hlc := hlc) (GF := GF) "spawn::wrapper" = counterCodeTable "spawn::wrapper")
    (id : ClosId) (env : List Val) (Ψ : Val → IProp GF) :
    WP (callE id env []) @ Stuckness.NotStuck ; ⊤ {{ Ψ }} ⊢
      WP (spawnThread id env) @ Stuckness.NotStuck ; ⊤ {{ v, ∃ l : Loc, ⌜v = .loc l⌝ ∗ joinHandle l Ψ }} := by
  iintro Hbody
  unfold spawnThread
  pion_step
  iintro !> %l Hl
  imod token_alloc with ⟨%γ, Hγ⟩
  imod inv_alloc spawnN ⊤ (spawnInv γ l Ψ) $$ [Hl] with #Hinv
  · inext; unfold spawnInv; iexists none; iframe Hl
  pion_bind
  iapply wp_spawn hWrap
  isplitl [Hbody]
  · iintro !>; dsimp only
    pion_bind
    iapply wp_wand $$ Hbody
    iintro %r HΨ
    iinv Hinv with Hpt
    unfold spawnInv
    icases Hpt with ⟨%ov, >Hl, _⟩
    pion_step
    iintro !> Hl
    imodintro
    isplitl [Hl HΨ]
    · inext; iexists (some r); iframe Hl; ileft; iexact HΨ
    itrivial
  · iintro !>
    pion_step
    iexists l
    isplitr; · ipureintro; rfl
    unfold joinHandle; iexists γ; iframe Hγ Hinv

theorem join_spec
    (hJoin : PionGS.ct (hlc := hlc) (GF := GF) "spawn::join" = counterCodeTable "spawn::join")
    (l : Loc) (Ψ : Val → IProp GF) :
    joinHandle l Ψ ⊢ WP (joinThread l) @ Stuckness.NotStuck ; ⊤ {{ Ψ }} := by
  unfold joinHandle
  iintro ⟨%γ, Hγ, #Hinv⟩
  iloeb as IH
  unfold joinThread
  iapply wp_call hJoin
  iintro !>; dsimp only
  pion_bind
  iinv Hinv with Hpt
  unfold spawnInv
  icases Hpt with ⟨%ov, >Hl, Hcond⟩
  pion_step
  iintro !> Hl
  cases ov with
  | none =>
    imodintro
    isplitl [Hl]
    · inext; iexists none; iframe Hl
    simp only [Codec.decode_encode]
    iapply IH $$ Hγ
  | some w =>
    icases Hcond with (HΨw | Hγ')
    · imodintro
      isplitl [Hl Hγ]
      · inext; iexists (some w); iframe Hl; iright; iexact Hγ
      simp only [Codec.decode_encode]
      pion_step; iexact HΨw
    · icombine Hγ Hγ' gives %⟨⟩

def counterInv (c : Loc) (γ₁ γ₂ γd₁ γd₂ : GName) : IProp GF := iprop%
  ∃ (b₁ b₂ : Bool),
    (c ↦ Val.bits 32 ((if b₁ then 1#32 else 0#32) + (if b₂ then 1#32 else 0#32))) ∗
    (if b₁ then token γ₁ else token γd₁) ∗
    (if b₂ then token γ₂ else token γd₂)

theorem worker1_wp (hExt : counterCodeTable.Extends (PionGS.ct (hlc := hlc) (GF := GF)))
    (γlk : GName) (lk c : Loc) (γ₁ γ₂ γd₁ γd₂ : GName) :
    isLock γlk lk (counterInv c γ₁ γ₂ γd₁ γd₂) ∗ token γ₁ ⊢
      WP (callE "counter::worker" [.loc lk, .loc c] []) @ Stuckness.NotStuck ; ⊤ {{ _v, token γd₁ }} := by
  have hAcq := hExt "spinlock::acquire" _ rfl
  have hWork := hExt "counter::worker" _ rfl
  iintro ⟨#Hlk, Hγ₁⟩
  iapply wp_call hWork
  iintro !>; dsimp only
  pion_bind
  iapply wp_wand $$ []
  · iapply acquire_spec hAcq γlk lk (counterInv c γ₁ γ₂ γd₁ γd₂) $$ Hlk
  iintro %_ ⟨_, HtokLk, HinvC⟩
  unfold counterInv
  icases HinvC with ⟨%b₁, %b₂, Hc, Hb₁, Hb₂⟩
  cases b₁ with
  | true =>
    irevert Hb₁; simp only [↓reduceIte]; iintro Hb₁
    icombine Hγ₁ Hb₁ gives %⟨⟩
  | false =>
    irevert Hb₁ Hc; simp only [Bool.false_eq_true, ↓reduceIte]; iintro Hb₁ Hc
    pion_step; iintro !> Hc
    pion_step; iintro !> Hc
    have hadd : (0#32 + (if b₂ then 1#32 else 0#32)) + 1#32 =
        1#32 + (if b₂ then 1#32 else 0#32) := by cases b₂ <;> decide
    rw [hadd]
    iapply wp_wand $$ [HtokLk Hc Hγ₁ Hb₂]
    · iapply release_spec γlk lk (counterInv c γ₁ γ₂ γd₁ γd₂) $$ [HtokLk Hc Hγ₁ Hb₂]
      unfold counterInv
      iframe Hlk HtokLk
      iexists true, b₂; simp only [↓reduceIte]; iframe Hc Hγ₁ Hb₂
    iintro %_ _; iexact Hb₁

theorem worker2_wp (hExt : counterCodeTable.Extends (PionGS.ct (hlc := hlc) (GF := GF)))
    (γlk : GName) (lk c : Loc) (γ₁ γ₂ γd₁ γd₂ : GName) :
    isLock γlk lk (counterInv c γ₁ γ₂ γd₁ γd₂) ∗ token γ₂ ⊢
      WP (callE "counter::worker" [.loc lk, .loc c] []) @ Stuckness.NotStuck ; ⊤ {{ _v, token γd₂ }} := by
  have hAcq := hExt "spinlock::acquire" _ rfl
  have hWork := hExt "counter::worker" _ rfl
  iintro ⟨#Hlk, Hγ₂⟩
  iapply wp_call hWork
  iintro !>; dsimp only
  pion_bind
  iapply wp_wand $$ []
  · iapply acquire_spec hAcq γlk lk (counterInv c γ₁ γ₂ γd₁ γd₂) $$ Hlk
  iintro %_ ⟨_, HtokLk, HinvC⟩
  unfold counterInv
  icases HinvC with ⟨%b₁, %b₂, Hc, Hb₁, Hb₂⟩
  cases b₂ with
  | true =>
    irevert Hb₂; simp only [↓reduceIte]; iintro Hb₂
    icombine Hγ₂ Hb₂ gives %⟨⟩
  | false =>
    irevert Hb₂ Hc; simp only [Bool.false_eq_true, ↓reduceIte]; iintro Hb₂ Hc
    pion_step; iintro !> Hc
    pion_step; iintro !> Hc
    have hadd : ((if b₁ then 1#32 else 0#32) + 0#32) + 1#32 =
        (if b₁ then 1#32 else 0#32) + 1#32 := by cases b₁ <;> decide
    rw [hadd]
    iapply wp_wand $$ [HtokLk Hc Hb₁ Hγ₂]
    · iapply release_spec γlk lk (counterInv c γ₁ γ₂ γd₁ γd₂) $$ [HtokLk Hc Hb₁ Hγ₂]
      unfold counterInv
      iframe Hlk HtokLk
      iexists b₁, true; simp only [↓reduceIte]; iframe Hc Hb₁ Hγ₂
    iintro %_ _; iexact Hb₂

/-- Re-proved spinlock-protected two-thread counter under the new two-step non-atomic
    data-race semantics: both workers increment via ordinary `readE`/`writeE`, and main reads `2`. -/
theorem twoThreadCounter_wp (hExt : counterCodeTable.Extends (PionGS.ct (hlc := hlc) (GF := GF))) :
    True ⊢ WP twoThreadCounter @ Stuckness.NotStuck ; ⊤ {{ v, ⌜v = Val.bits 32 2#32⌝ }} := by
  have hAcq := hExt "spinlock::acquire" _ rfl
  have hWrap := hExt "spawn::wrapper" _ rfl
  have hJoin := hExt "spawn::join" _ rfl
  iintro -
  imod token_alloc with ⟨%γ₁, Hγ₁⟩
  imod token_alloc with ⟨%γ₂, Hγ₂⟩
  imod token_alloc with ⟨%γd₁, Hγd₁⟩
  imod token_alloc with ⟨%γd₂, Hγd₂⟩
  unfold twoThreadCounter newlock
  pion_step; iintro !> %lk HlkRaw
  pion_step; iintro !> %c Hc
  imod token_alloc with ⟨%γlk, Hγlk⟩
  imod inv_alloc spinlockN ⊤ (lockInv γlk lk (counterInv c γ₁ γ₂ γd₁ γd₂))
      $$ [HlkRaw Hγlk Hc Hγd₁ Hγd₂] with #Hlk
  · inext
    unfold lockInv counterInv
    iexists false; simp only [Bool.false_eq_true, ↓reduceIte]
    iframe HlkRaw Hγlk
    iexists false, false; simp only [Bool.false_eq_true, ↓reduceIte]
    have h0 : 0#32 + 0#32 = 0#32 := by decide
    rw [h0]; iframe Hc Hγd₁ Hγd₂
  ihave #HlkLock : isLock γlk lk (counterInv c γ₁ γ₂ γd₁ γd₂) $$ []
  · iapply isLock_of_inv $$ Hlk
  pion_bind
  iapply wp_wand $$ [Hγ₁]
  · iapply spawn_spec hWrap "counter::worker" [.loc lk, .loc c] (fun _ => token γd₁)
    iapply worker1_wp hExt γlk lk c γ₁ γ₂ γd₁ γd₂ $$ [$HlkLock $Hγ₁]
  iintro %vh1 ⟨%h1, %heq1, Hjoin1⟩; subst heq1
  pion_bind
  iapply wp_wand $$ [Hγ₂]
  · iapply spawn_spec hWrap "counter::worker" [.loc lk, .loc c] (fun _ => token γd₂)
    iapply worker2_wp hExt γlk lk c γ₁ γ₂ γd₁ γd₂ $$ [$HlkLock $Hγ₂]
  iintro %vh2 ⟨%h2, %heq2, Hjoin2⟩; subst heq2
  pion_bind
  iapply wp_wand $$ [Hjoin1]
  · iapply join_spec hJoin h1 (fun _ => token γd₁) $$ Hjoin1
  iintro %_ Hγd₁
  pion_bind
  iapply wp_wand $$ [Hjoin2]
  · iapply join_spec hJoin h2 (fun _ => token γd₂) $$ Hjoin2
  iintro %_ Hγd₂
  pion_bind
  iapply wp_wand $$ []
  · iapply acquire_spec hAcq γlk lk (counterInv c γ₁ γ₂ γd₁ γd₂) $$ HlkLock
  iintro %_ ⟨_, HtokLk, HinvC⟩
  unfold counterInv
  icases HinvC with ⟨%b₁, %b₂, Hc, Hb₁, Hb₂⟩
  cases b₁ with
  | false =>
    irevert Hb₁; simp only [Bool.false_eq_true, ↓reduceIte]; iintro Hb₁
    icombine Hγd₁ Hb₁ gives %⟨⟩
  | true =>
    cases b₂ with
    | false =>
      irevert Hb₂; simp only [Bool.false_eq_true, ↓reduceIte]; iintro Hb₂
      icombine Hγd₂ Hb₂ gives %⟨⟩
    | true =>
      have h2eq : (1#32 : BitVec 32) + 1#32 = 2#32 := by decide
      irevert Hc Hb₁ Hb₂; simp only [↓reduceIte, h2eq]; iintro Hc Hb₁ Hb₂
      pion_step; iintro !> Hc
      pion_bind
      iapply wp_wand $$ [HtokLk Hc Hb₁ Hb₂]
      · iapply release_spec γlk lk (counterInv c γ₁ γ₂ γd₁ γd₂) $$ [HtokLk Hc Hb₁ Hb₂]
        unfold counterInv
        iframe HlkLock HtokLk
        iexists true, true; simp only [↓reduceIte, h2eq]; iframe Hc Hb₁ Hb₂
      iintro %_ _
      pion_step; ipureintro; rfl

end CounterSpecs

/-- Iris-free adequacy for the synchronized two-thread counter under the new semantics. -/
theorem twoThreadCounter_adequate (ct : CodeTable) (hExt : counterCodeTable.Extends ct) :
    adequate .NotStuck twoThreadCounter ⟨∅, [], [], ct⟩ (fun v _ => v = Val.bits 32 2#32) :=
  pion_adequate (GF := PionS) twoThreadCounter [] ct (fun v => v = Val.bits 32 2#32) fun hct => by
    iintro -
    iapply twoThreadCounter_wp (hExt := hct ▸ hExt)
    itrivial

end PionLean.Sem.Examples
