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
4. Single-step atomic read-modify-write (`rmwE`/`rmwM`):
   - Positive terminating `fetch_add` under an Iris invariant (`fetchAddInv_twp`,
     `fetchAddInv_total_adequate`);
   - Positive bare thread-ID-aware mutex (`tidM` + `rmwM`, `rmwMutexCounter_wp`,
     `rmwMutexCounter_adequate`);
   - Negative / edge witnesses: `rmw` wait self-loop (`rmw_wait_selfLoop_reachable`,
     `rmw_wait_cannot_twp`), locked cell stuck (`rmw_locked_stuck`), exposed `rmw`
     writing unexposed pointer stuck (`rmwExposed_unexposedWrite_stuck`).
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
      ([racyWrites], ⟨∅, [], [], raceCodeTable, 0⟩) -·->ₜₚ* (t2, σ₂) ∧
      e_stuck ∈ t2 ∧
      ¬ PrimStep.NotStuck (e_stuck, σ₂) := by
  let σ0 : PionState := ⟨∅, [], [], raceCodeTable, 0⟩
  let c0 : Cell := Cell.mk (i32Val 0) .idle false (fun _ _ => True)
  let cWr : Cell := { c0 with lock := .writing }
  let h1 : PionMapF Cell := Iris.Std.insert ∅ 0 c0
  let h2 : PionMapF Cell := Iris.Std.insert h1 0 cWr
  let σ1 : PionState := { σ0 with heap := h1 }
  let σ1s : PionState := { σ1 with nextTid := 1 }
  let σ2 : PionState := { σ1s with heap := h2 }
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
  have hstep2 : ([e1], σ1) -·->ₜₚ ([eMain, eWorker], σ1s) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e1, σ1) [] (eMain, σ1s, [eWorker]) := by
      dsimp only [e1]; unfold spawnE
      rw [itree_vis_bind]
      have h := PionPrimStep.spawn_step (id := "race::writer") (env := [.loc 0, i32Val 1])
        (k := fun _ => (ITree.ret Val.unit).bind fun _ => writeE 0 (i32Val 2))
        (σ := σ1) (body := fun env _ => match env with | [.loc l, v] => writeE l v | _ => ubE .typeError)
        rfl
      have heq : (ITree.ret (E := PionE) Val.unit).bind (fun _ => writeE 0 (i32Val 2)) = eMain :=
        itree_ret_bind _ _
      have hwk : bindTid (2 * (σ1.nextTid + 1)) (writeE 0 (i32Val 1)) = eWorker := bindTid_writeE _ _ _
      rw [← heq, ← hwk]
      exact h
    simpa using Language.Step.atomic hprim [] []
  have hstep3 : ([eMain, eWorker], σ1s) -·->ₜₚ ([eMainMid, eWorker], σ2) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (eMain, σ1s) [] (eMainMid, σ2, []) := by
      dsimp only [eMain]; unfold writeE
      exact PionPrimStep.writeStart_step (l := 0) (c := c0)
        (k := fun _ => ITree.vis (.writeFinish 0 (i32Val 2)) (fun _ => ITree.ret Val.unit))
        (σ := σ1s) (LawfulPartialMap.get?_insert_eq rfl) rfl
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

theorem acquireAt_spec
    (hAcq : PionGS.ct (hlc := hlc) (GF := GF) "spinlock::acquire" = counterCodeTable "spinlock::acquire")
    (t : Nat) (γ : GName) (lk : Loc) (R : IProp GF) :
    isLock γ lk R ⊢ WP (callAtE t "spinlock::acquire" [.loc lk] []) @ Stuckness.NotStuck ; ⊤ {{ v, ⌜v = .unit⌝ ∗ token γ ∗ R }} := by
  iintro #Hlk
  iloeb as IH
  iapply wp_callAt hAcq
  iintro !>; dsimp only
  simp only [bindTid_bind, bindTid_casE]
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
    dsimp only; simp only [bindTid_ret]; pion_step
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
    dsimp only; simp only [bindTid_callE]; iexact IH

theorem acquire_spec
    (hAcq : PionGS.ct (hlc := hlc) (GF := GF) "spinlock::acquire" = counterCodeTable "spinlock::acquire")
    (γ : GName) (lk : Loc) (R : IProp GF) :
    isLock γ lk R ⊢ WP (acquire lk) @ Stuckness.NotStuck ; ⊤ {{ v, ⌜v = .unit⌝ ∗ token γ ∗ R }} :=
  acquireAt_spec hAcq 0 γ lk R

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
    (∀ t_child : Nat, ⌜t_child % 2 = 0 ∧ t_child ≠ 0⌝ -∗ tidToken t_child -∗
      WP (callAtE t_child id env []) @ Stuckness.NotStuck ; ⊤ {{ Ψ }}) ⊢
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
  · iintro !> %t_child %ht Htok; dsimp only
    simp only [bindTid_bind, bindTid_callE, bindTid_atomicWriteE]
    pion_bind
    iapply wp_wand $$ [Hbody Htok]
    · iapply Hbody $$ %t_child %ht Htok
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
    (t : Nat) (γlk : GName) (lk c : Loc) (γ₁ γ₂ γd₁ γd₂ : GName) :
    isLock γlk lk (counterInv c γ₁ γ₂ γd₁ γd₂) ∗ token γ₁ ⊢
      WP (callAtE t "counter::worker" [.loc lk, .loc c] []) @ Stuckness.NotStuck ; ⊤ {{ _v, token γd₁ }} := by
  have hAcq := hExt "spinlock::acquire" _ rfl
  have hWork := hExt "counter::worker" _ rfl
  iintro ⟨#Hlk, Hγ₁⟩
  iapply wp_callAt hWork
  iintro !>; dsimp only
  unfold acquire
  simp only [bindTid_bind, bindTid_callE, bindTid_readE]
  pion_bind
  iapply wp_wand $$ []
  · iapply acquireAt_spec hAcq t γlk lk (counterInv c γ₁ γ₂ γd₁ γd₂) $$ Hlk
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
    simp only [bindTid_bind, bindTid_writeE]
    pion_step; iintro !> Hc
    have hadd : (0#32 + (if b₂ then 1#32 else 0#32)) + 1#32 =
        1#32 + (if b₂ then 1#32 else 0#32) := by cases b₂ <;> decide
    rw [hadd, show bindTid t (release lk) = release lk from bindTid_atomicWriteE t lk (.bool false)]
    iapply wp_wand $$ [HtokLk Hc Hγ₁ Hb₂]
    · iapply release_spec γlk lk (counterInv c γ₁ γ₂ γd₁ γd₂) $$ [HtokLk Hc Hγ₁ Hb₂]
      unfold counterInv
      iframe Hlk HtokLk
      iexists true, b₂; simp only [↓reduceIte]; iframe Hc Hγ₁ Hb₂
    iintro %_ _; iexact Hb₁

theorem worker2_wp (hExt : counterCodeTable.Extends (PionGS.ct (hlc := hlc) (GF := GF)))
    (t : Nat) (γlk : GName) (lk c : Loc) (γ₁ γ₂ γd₁ γd₂ : GName) :
    isLock γlk lk (counterInv c γ₁ γ₂ γd₁ γd₂) ∗ token γ₂ ⊢
      WP (callAtE t "counter::worker" [.loc lk, .loc c] []) @ Stuckness.NotStuck ; ⊤ {{ _v, token γd₂ }} := by
  have hAcq := hExt "spinlock::acquire" _ rfl
  have hWork := hExt "counter::worker" _ rfl
  iintro ⟨#Hlk, Hγ₂⟩
  iapply wp_callAt hWork
  iintro !>; dsimp only
  unfold acquire
  simp only [bindTid_bind, bindTid_callE, bindTid_readE]
  pion_bind
  iapply wp_wand $$ []
  · iapply acquireAt_spec hAcq t γlk lk (counterInv c γ₁ γ₂ γd₁ γd₂) $$ Hlk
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
    simp only [bindTid_bind, bindTid_writeE]
    pion_step; iintro !> Hc
    have hadd : ((if b₁ then 1#32 else 0#32) + 0#32) + 1#32 =
        (if b₁ then 1#32 else 0#32) + 1#32 := by cases b₁ <;> decide
    rw [hadd, show bindTid t (release lk) = release lk from bindTid_atomicWriteE t lk (.bool false)]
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
    iintro %t_c _ _
    iapply worker1_wp hExt t_c γlk lk c γ₁ γ₂ γd₁ γd₂ $$ [$HlkLock $Hγ₁]
  iintro %vh1 ⟨%h1, %heq1, Hjoin1⟩; subst heq1
  pion_bind
  iapply wp_wand $$ [Hγ₂]
  · iapply spawn_spec hWrap "counter::worker" [.loc lk, .loc c] (fun _ => token γd₂)
    iintro %t_c _ _
    iapply worker2_wp hExt t_c γlk lk c γ₁ γ₂ γd₁ γd₂ $$ [$HlkLock $Hγ₂]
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
    adequate .NotStuck twoThreadCounter ⟨∅, [], [], ct, 0⟩ (fun v _ => v = Val.bits 32 2#32) :=
  pion_adequate (GF := PionS) twoThreadCounter [] ct (fun v => v = Val.bits 32 2#32) fun hct => by
    iintro -
    iapply twoThreadCounter_wp (hExt := hct ▸ hExt)
    itrivial

/-! ## 4. Single-step atomic `rmw` (`rmwE` / `rmwM`): positive & negative witnesses -/

/-- Single-step atomic `fetch_add` on a `U32` ref via `rmwM`. -/
def fetchAddU32 (r : Ref Aeneas.Std.U32) (delta : Aeneas.Std.U32) : PionM Aeneas.Std.U32 :=
  rmwM r (fun cur => some (⟨cur.bv + delta.bv⟩, cur))

/-- Allocates a `U32` counter `10`, puts it in an invariant, performs a 1-step
    terminating `fetchAddU32 r 5`, and checks the old value `10` is returned. -/
def fetchAddInvProg : PionM Aeneas.Std.U32 := do
  let r ← allocM (⟨10#32⟩ : Aeneas.Std.U32)
  let old ← fetchAddU32 r ⟨5#32⟩
  pure old

def fetchAddN : Namespace := ndot nroot "fetch_add_inv"

/-- Positive terminating `rmwM` under an Iris invariant (`twpM_rmw_fupd`):
    proves `fetchAddInvProg` terminates and returns `10#u32`. -/
theorem fetchAddInv_twp {hlc : HasLC} {GF : BundledGFunctors} [PionGS hlc GF] :
    (True : IProp GF) ⊢ twpM fetchAddInvProg (fun r => iprop(⌜r = ⟨10#32⟩⌝)) := by
  have htwpM_fupd : ∀ {α : Type 0} [Codec α] (m : PionM α) (Ψ : α → IProp GF),
      (|={⊤}=> twpM m Ψ : IProp GF) ⊢ twpM m Ψ := by
    intro α _ m Ψ; unfold twpM; iintro >H; iexact H
  iintro -
  iapply htwpM_fupd
  imod token_alloc with ⟨%γPre, HγPre⟩
  imod token_alloc with ⟨%γPost, HγPost⟩
  imodintro
  unfold fetchAddInvProg fetchAddU32
  pion_step; iintro %r Hr
  let FInv : IProp GF := iprop(
    (r.loc ↦ Codec.encode (⟨10#32⟩ : Aeneas.Std.U32) ∗ token γPre) ∨
    (r.loc ↦ Codec.encode (⟨15#32⟩ : Aeneas.Std.U32) ∗ token γPost))
  iapply htwpM_fupd
  imod inv_alloc fetchAddN ⊤ FInv $$ [Hr HγPre] with #Hinv
  · inext; ileft; iframe Hr HγPre
  imodintro
  iapply twpM_rmw_fupd r (fun cur => some (⟨cur.bv + (⟨5#32⟩ : Aeneas.Std.U32).bv⟩, cur)) (⊤ \ ↑fetchAddN)
  imod inv_acc (E := ⊤) CoPset.subseteq_top $$ Hinv with ⟨G, Hclose⟩
  icases G with (⟨>Hn, >Hpre⟩ | ⟨>Hn, >Hpost⟩)
  · imodintro
    iexists ⟨10#32⟩, ⟨15#32⟩, ⟨10#32⟩
    isplitr; · ipureintro; rfl
    iframe Hn
    iintro Hn'
    imod Hclose $$ [Hn' HγPost] with _
    · inext; iright; iframe Hn' HγPost
    imodintro
    ipureintro; rfl
  · icombine HγPost Hpost gives %⟨⟩

/-- Iris-free total adequacy for `fetchAddInvProg`: strongly normalizing, never stuck,
    and returns `Codec.encode ⟨10#32⟩`. -/
theorem fetchAddInv_total_adequate (ct : CodeTable) :
    Relation.StronglyNormalizing Language.ErasedStep ([liftVal fetchAddInvProg], ⟨∅, [], [], ct, 0⟩) ∧
    (∀ t2 σ₂ e2, ([liftVal fetchAddInvProg], ⟨∅, [], [], ct, 0⟩) -·->ₜₚ* (t2, σ₂) →
      e2 ∈ t2 → PrimStep.NotStuck (e2, σ₂)) ∧
    (∀ v t2' σ₂, ([liftVal fetchAddInvProg], ⟨∅, [], [], ct, 0⟩) -·->ₜₚ* (ITree.ret v :: t2', σ₂) →
      v = Codec.encode (⟨10#32⟩ : Aeneas.Std.U32)) :=
  pion_total_adequate (GF := PionS) (liftVal fetchAddInvProg) [] ct
    (fun v => v = Codec.encode (⟨10#32⟩ : Aeneas.Std.U32)) fun _ => by
      have h := fetchAddInv_twp (hlc := .hasLC) (GF := PionS)
      unfold twpM at h
      iintro _
      iapply twp.wand $$ []
      · iapply h; itrivial
      iintro %v ⟨%a, %hv, %ha⟩
      subst hv ha; ipureintro; rfl

/-- Bare thread-ID-aware mutex (`Option U64` owner = `none` when unlocked, `some tid`
    when locked by thread `tid`): `rmwLockM` spins in place via `rmwM` until `none`,
    and `rmwUnlockM` checks owner matches `tid` via `rmwM`. -/
def rmwLockM (lk : Ref (Option Aeneas.Std.U64)) : PionM Unit := do
  let t ← tidM
  rmwM lk fun cur =>
    match cur with
    | none => some (some ⟨BitVec.ofNat 64 t⟩, ())
    | some _ => none

def rmwUnlockM (lk : Ref (Option Aeneas.Std.U64)) : PionM Unit := do
  let t ← tidM
  rmwM lk fun cur =>
    match cur with
    | some owner => if owner.bv == BitVec.ofNat 64 t then some (none, ()) else none
    | none => none

/-- Main-thread critical section using bare thread-ID-aware `rmwLockM` / `rmwUnlockM`
    to protect a counter cell `c`. -/
def rmwMutexCounterProg : PionM Aeneas.Std.I32 := do
  let lk ← allocM (none : Option Aeneas.Std.U64)
  let c ← allocM (⟨0#32⟩ : Aeneas.Std.I32)
  rmwLockM lk
  let v ← readM c
  let bv : BitVec 32 := v.bv
  writeM c ⟨bv + 1#32⟩
  rmwUnlockM lk
  rmwLockM lk
  let v2 ← readM c
  rmwUnlockM lk
  pure v2

def rmwMutexN : Namespace := ndot nroot "rmw_mutex"

/-- Positive spin-waiting `rmwM` + `tidM` verification (`wpM_rmw_fupd` + `wpM_tid_bind`):
    proves `rmwMutexCounterProg` acquires/releases its thread-ID-aware bare mutex twice
    and returns `1#i32`. -/
theorem rmwMutexCounter_wp {hlc : HasLC} {GF : BundledGFunctors} [PionGS hlc GF] :
    (tidToken 0 : IProp GF) ⊢ wpM rmwMutexCounterProg (fun v => iprop(⌜v = ⟨1#32⟩⌝)) := by
  have hwpM_fupd : ∀ {α : Type 0} [Codec α] (m : PionM α) (Ψ : α → IProp GF),
      (|={⊤}=> wpM m Ψ : IProp GF) ⊢ wpM m Ψ := by
    intro α _ m Ψ; unfold wpM; iintro >H; iexact H
  iintro Htok0
  iapply hwpM_fupd
  imod token_alloc with ⟨%γHeld, HγHeld⟩
  imod token_alloc with ⟨%γ0, Hγ0⟩
  imod token_alloc with ⟨%γ1, Hγ1⟩
  imodintro
  unfold rmwMutexCounterProg
  pion_step; iintro !> %lk Hlk
  pion_step; iintro !> %c Hc
  let MInv : IProp GF := iprop(∃ (ov : Option Aeneas.Std.U64),
    (lk.loc ↦ Codec.encode ov) ∗
    match ov with
    | none => token γHeld ∗
        ((c.loc ↦ Codec.encode (⟨0#32⟩ : Aeneas.Std.I32) ∗ token γ0) ∨
         (c.loc ↦ Codec.encode (⟨1#32⟩ : Aeneas.Std.I32) ∗ token γ1))
    | some owner => ⌜owner = ⟨BitVec.ofNat 64 0⟩⌝)
  iapply hwpM_fupd
  imod inv_alloc rmwMutexN ⊤ MInv $$ [Hlk HγHeld Hc Hγ0] with #Hinv
  · inext; iexists none; dsimp only; iframe Hlk HγHeld; ileft; iframe Hc Hγ0
  imodintro
  -- Lock 1
  pion_bind
  iapply wpM_wand $$ [Htok0 Hγ1]
  · unfold rmwLockM
    iapply wpM_tid_bind
    iintro !>
    iapply wpM_rmw_fupd lk _ (⊤ \ ↑rmwMutexN)
      (iprop(tidToken 0 ∗ token γ1))
      (fun _ => iprop(tidToken 0 ∗ token γ1 ∗ token γHeld ∗ token γ0 ∗
        c.loc ↦ Codec.encode (⟨0#32⟩ : Aeneas.Std.I32)))
    isplitl [Htok0 Hγ1]; · iframe Htok0 Hγ1
    iintro !> ⟨Htok0, Hγ1⟩
    imod inv_acc (E := ⊤) CoPset.subseteq_top $$ Hinv with ⟨⟨%ov, >Hlk, Hpay⟩, Hclose⟩
    cases ov with
    | none =>
      dsimp only
      icases Hpay with ⟨>Hheld, (⟨>Hc0, >H0⟩ | ⟨>Hc1, >H1⟩)⟩
      · imodintro
        iexists none
        isplitl [Hlk]; · inext; iexact Hlk
        iintro Hlk'
        imod Hclose $$ [Hlk'] with _
        · inext; iexists (some ⟨BitVec.ofNat 64 0⟩); iframe Hlk'; ipureintro; rfl
        imodintro; iframe Htok0 Hγ1 Hheld H0 Hc0
      · icombine Hγ1 H1 gives %⟨⟩
    | some owner =>
      dsimp only
      icases Hpay with >%hown
      imodintro
      iexists (some owner)
      isplitl [Hlk]; · inext; iexact Hlk
      iintro Hlk'
      imod Hclose $$ [Hlk'] with _
      · inext; iexists (some owner); iframe Hlk'; ipureintro; exact hown
      imodintro; iframe Htok0 Hγ1
  iintro %_ ⟨Htok0, Hγ1, Hheld, H0, Hc0⟩
  -- Critical section 1: read `0`, write `1`
  pion_step; iintro !> Hc0
  have h01 : (0#32 : BitVec 32) + 1#32 = 1#32 := by decide
  rw [h01]
  pion_step; iintro !> Hc1
  -- Unlock 1
  pion_bind
  iapply wpM_wand $$ [Htok0 Hheld Hc1 Hγ1]
  · unfold rmwUnlockM
    iapply wpM_tid_bind
    iintro !>
    iapply wpM_rmw_fupd lk _ (⊤ \ ↑rmwMutexN)
      (iprop(tidToken 0 ∗ token γHeld ∗ c.loc ↦ Codec.encode (⟨1#32⟩ : Aeneas.Std.I32) ∗ token γ1))
      (fun _ => iprop(tidToken 0))
    isplitl [Htok0 Hheld Hc1 Hγ1]; · iframe Htok0 Hheld Hc1 Hγ1
    iintro !> ⟨Htok0, Hheld, Hc1, Hγ1⟩
    imod inv_acc (E := ⊤) CoPset.subseteq_top $$ Hinv with ⟨⟨%ov, >Hlk, Hpay⟩, Hclose⟩
    cases ov with
    | none =>
      dsimp only
      icases Hpay with ⟨>Hheld', _⟩
      icombine Hheld Hheld' gives %⟨⟩
    | some owner =>
      dsimp only
      icases Hpay with >%hown
      subst hown
      imodintro
      iexists (some ⟨BitVec.ofNat 64 0⟩)
      isplitl [Hlk]; · inext; iexact Hlk
      simp only [beq_self_eq_true, ↓reduceIte]
      iintro Hlk'
      imod Hclose $$ [Hlk' Hheld Hc1 Hγ1] with _
      · inext; iexists none; dsimp only; iframe Hlk' Hheld; iright; iframe Hc1 Hγ1
      imodintro; iexact Htok0
  iintro %_ Htok0
  -- Lock 2
  pion_bind
  iapply wpM_wand $$ [Htok0 H0]
  · unfold rmwLockM
    iapply wpM_tid_bind
    iintro !>
    iapply wpM_rmw_fupd lk _ (⊤ \ ↑rmwMutexN)
      (iprop(tidToken 0 ∗ token γ0))
      (fun _ => iprop(tidToken 0 ∗ token γ0 ∗ token γHeld ∗ token γ1 ∗
        c.loc ↦ Codec.encode (⟨1#32⟩ : Aeneas.Std.I32)))
    isplitl [Htok0 H0]; · iframe Htok0 H0
    iintro !> ⟨Htok0, H0⟩
    imod inv_acc (E := ⊤) CoPset.subseteq_top $$ Hinv with ⟨⟨%ov, >Hlk, Hpay⟩, Hclose⟩
    cases ov with
    | none =>
      dsimp only
      icases Hpay with ⟨>Hheld, (⟨>Hc0, >H0'⟩ | ⟨>Hc1, >H1⟩)⟩
      · icombine H0 H0' gives %⟨⟩
      · imodintro
        iexists none
        isplitl [Hlk]; · inext; iexact Hlk
        iintro Hlk'
        imod Hclose $$ [Hlk'] with _
        · inext; iexists (some ⟨BitVec.ofNat 64 0⟩); iframe Hlk'; ipureintro; rfl
        imodintro; iframe Htok0 H0 Hheld H1 Hc1
    | some owner =>
      dsimp only
      icases Hpay with >%hown
      imodintro
      iexists (some owner)
      isplitl [Hlk]; · inext; iexact Hlk
      iintro Hlk'
      imod Hclose $$ [Hlk'] with _
      · inext; iexists (some owner); iframe Hlk'; ipureintro; exact hown
      imodintro; iframe Htok0 H0
  iintro %_ ⟨Htok0, _H0, Hheld, Hγ1, Hc1⟩
  -- Critical section 2: read `1`
  pion_step; iintro !> Hc1
  -- Unlock 2
  pion_bind
  iapply wpM_wand $$ [Htok0 Hheld Hc1 Hγ1]
  · unfold rmwUnlockM
    iapply wpM_tid_bind
    iintro !>
    iapply wpM_rmw_fupd lk _ (⊤ \ ↑rmwMutexN)
      (iprop(tidToken 0 ∗ token γHeld ∗ c.loc ↦ Codec.encode (⟨1#32⟩ : Aeneas.Std.I32) ∗ token γ1))
      (fun _ => iprop(tidToken 0))
    isplitl [Htok0 Hheld Hc1 Hγ1]; · iframe Htok0 Hheld Hc1 Hγ1
    iintro !> ⟨Htok0, Hheld, Hc1, Hγ1⟩
    imod inv_acc (E := ⊤) CoPset.subseteq_top $$ Hinv with ⟨⟨%ov, >Hlk, Hpay⟩, Hclose⟩
    cases ov with
    | none =>
      dsimp only
      icases Hpay with ⟨>Hheld', _⟩
      icombine Hheld Hheld' gives %⟨⟩
    | some owner =>
      dsimp only
      icases Hpay with >%hown
      subst hown
      imodintro
      iexists (some ⟨BitVec.ofNat 64 0⟩)
      isplitl [Hlk]; · inext; iexact Hlk
      simp only [beq_self_eq_true, ↓reduceIte]
      iintro Hlk'
      imod Hclose $$ [Hlk' Hheld Hc1 Hγ1] with _
      · inext; iexists none; dsimp only; iframe Hlk' Hheld; iright; iframe Hc1 Hγ1
      imodintro; iexact Htok0
  iintro %_ _
  pion_step; ipureintro; rfl

/-- Iris-free adequacy for `rmwMutexCounterProg`. -/
theorem rmwMutexCounter_adequate (ct : CodeTable) :
    adequate .NotStuck (liftVal rmwMutexCounterProg) ⟨∅, [], [], ct, 0⟩
      (fun v _ => v = Codec.encode (⟨1#32⟩ : Aeneas.Std.I32)) :=
  pion_adequate_tid (GF := PionS) (liftVal rmwMutexCounterProg) [] ct
    (fun v => v = Codec.encode (⟨1#32⟩ : Aeneas.Std.I32)) fun _ => by
      have h := rmwMutexCounter_wp (hlc := .hasLC) (GF := PionS)
      unfold wpM at h
      iintro ⟨_, _, Htok0⟩
      iapply wp_wand $$ [Htok0]
      · iapply h $$ Htok0
      iintro %v ⟨%a, %hv, %ha⟩
      subst hv ha; ipureintro; rfl

/-- Negative witness 1: when `f c.val = none`, `rmwE` takes a self-loop step in place
    leaving expression and state unchanged (`rmw_wait_step`, not stuck). -/
theorem rmw_wait_selfLoop_reachable (ct : CodeTable) :
    let σ : PionState := ⟨Iris.Std.insert ∅ 0 (Cell.mk (.bool true) .idle false (fun _ _ => True)), [], [], ct, 0⟩
    let e : Expr := rmwE 0 (fun _ => none)
    ([e], σ) -·->ₜₚ ([e], σ) := by
  intro σ e
  refine ⟨[], ?_⟩
  have hprim : PionPrimStep (e, σ) [] (e, σ, []) :=
    PionPrimStep.rmw_wait_step (l := 0) (f := fun _ => none) (c := Cell.mk (.bool true) .idle false (fun _ _ => True))
      (v := .bool true) (k := ITree.ret) (σ := σ)
      (LawfulPartialMap.get?_insert_eq rfl) rfl (fun _ => rfl) (by intro h; cases h) rfl
  simpa using Language.Step.atomic hprim [] []

/-- Negative witness 2: a waiting `rmwE` (`f v = none`) CANNOT be proved terminating
    in `TWP` (because it self-loops indefinitely). -/
theorem rmw_wait_cannot_twp (ct : CodeTable) :
    ¬ (∀ [hGS : PionGS .hasLC PionS], hGS.ct = ct →
        @traceIs .hasLC PionS hGS [] ∗ @noCallbacks .hasLC PionS hGS ⊢
          iprop(WP ((allocE (.bool true)).bind fun vl =>
            match vl with | .loc l => rmwE l (fun _ => none) | _ => ubE .typeError)
            @ Stuckness.NotStuck ; ⊤ [{ _v, True }])) := by
  intro htwp
  let prog : Expr := (allocE (.bool true)).bind fun vl =>
    match vl with | .loc l => rmwE l (fun _ => none) | _ => ubE .typeError
  have hsn : Relation.StronglyNormalizing Language.ErasedStep ([prog], ⟨∅, [], [], ct, 0⟩) :=
    (pion_total_adequate (GF := PionS) prog [] ct (fun _ => True)
      (fun hct => by
        iintro H
        iapply twp.wand $$ [H]
        · iapply htwp hct $$ H
        iintro %_ _; ipureintro; trivial)).1
  let σ0 : PionState := ⟨∅, [], [], ct, 0⟩
  let σ1 : PionState := { σ0 with heap := Iris.Std.insert ∅ 0 (Cell.mk (.bool true) .idle false (fun _ _ => True)) }
  have hstep1 : ([prog], σ0) -·->ₜₚ ([rmwE 0 (fun _ => none)], σ1) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (prog, σ0) [] (rmwE 0 (fun _ => none), σ1, []) := by
      unfold prog allocE; rw [itree_vis_bind]
      have h := PionPrimStep.alloc_step (v := .bool true)
        (k := fun l => (ITree.ret (Val.loc l)).bind fun vl =>
          match vl with | .loc l' => rmwE l' (fun _ => none) | _ => ubE .typeError)
        (σ := σ0) (l := 0) (LawfulPartialMap.get?_empty 0)
      rw [itree_ret_bind] at h; exact h
    simpa using Language.Step.atomic hprim [] []
  have hsn1 := hsn.inv hstep1
  have hno_loop : ∀ x : List Expr × PionState, Relation.StronglyNormalizing Language.ErasedStep x →
      ¬ (x -·->ₜₚ x) := by
    intro x hacc
    induction hacc with
    | intro a _ ih => intro haa; exact ih a haa haa
  exact hno_loop _ hsn1 (rmw_wait_selfLoop_reachable ct)

/-- Negative witness 3: `rmwE` on a cell with `lock ≠ .idle` (e.g. `.writing`) that C does not have is stuck. -/
theorem rmw_locked_stuck (ct : CodeTable) :
    let σ : PionState := ⟨Iris.Std.insert ∅ 0 (Cell.mk (.bits 32 0#32) .writing false (fun _ _ => True)), [], [], ct, 0⟩
    ¬ PrimStep.NotStuck (rmwE 0 (fun v => some (v, v)), σ) := by
  intro σ
  rintro (hval | ⟨_, _, _, _, hstep⟩)
  · simp [rmwE] at hval
  · generalize heq : rmwE 0 (fun v => some (v, v)) = lhs at hstep
    cases hstep with
    | rmw_suc_step hget hlk _ _ _ _ =>
      obtain ⟨heq1, _⟩ := ITree.vis_inj heq; cases heq1
      have hg : Iris.Std.get? σ.heap 0 = some (Cell.mk (.bits 32 0#32) .writing false (fun _ _ => True)) :=
        LawfulPartialMap.get?_insert_eq rfl
      rw [hg] at hget; cases hget; cases hlk
    | rmw_wait_step hget hlk _ _ _ =>
      obtain ⟨heq1, _⟩ := ITree.vis_inj heq; cases heq1
      have hg : Iris.Std.get? σ.heap 0 = some (Cell.mk (.bits 32 0#32) .writing false (fun _ _ => True)) :=
        LawfulPartialMap.get?_insert_eq rfl
      rw [hg] at hget; cases hget; cases hlk
    | rmw_busy_step hget _ hexp =>
      obtain ⟨heq1, _⟩ := ITree.vis_inj heq; cases heq1
      have hg : Iris.Std.get? σ.heap 0 = some (Cell.mk (.bits 32 0#32) .writing false (fun _ _ => True)) :=
        LawfulPartialMap.get?_insert_eq rfl
      rw [hg] at hget; cases hget
      rcases hexp with h | ⟨_, h, _⟩ <;> cases h
    | div_step => exact (ITree.vis_ne_div heq).elim
    | _ => cases (ITree.vis_inj heq).1

/-- But C may use a cell that it has through a callback (`Rt.C.share`) while Pion reads it. -/
theorem rmw_locked_shared_waits (ct : CodeTable) (id : ClosId) (f : Val → Option (Val × Val)) :
    let cb : CallbackEntry := ⟨id, [.loc 0], fun _ _ => True, fun _ _ => True, false⟩
    let σ : PionState := ⟨Iris.Std.insert ∅ 0 (Cell.mk (.bits 32 0#32) (.reading 0) false (fun _ _ => True)), [], [cb], ct, 0⟩
    PrimStep.NotStuck (rmwE 0 f, σ) := by
  intro cb σ
  exact .inr ⟨_, _, _, _, PionPrimStep.rmw_busy_step (LawfulPartialMap.get?_insert_eq rfl)
    (by simp) (.inr ⟨cb, List.mem_singleton.mpr rfl, List.mem_singleton.mpr rfl⟩)⟩

/-- Negative witness 4: on an exposed idle cell `0`, `rmwE` whose `f` returns a new
    value containing an unexposed location `1` is stuck (`hexpOk` rejects it). -/
theorem rmwExposed_unexposedWrite_stuck (ct : CodeTable) :
    let h1 := Iris.Std.insert (∅ : PionMapF Cell) 0 (Cell.mk .unit .idle true (fun _ _ => True))
    let h2 := Iris.Std.insert h1 1 (Cell.mk (.bits 32 0#32) .idle false (fun _ _ => True))
    let σ : PionState := ⟨h2, [], [], ct, 0⟩
    ¬ PrimStep.NotStuck (rmwE 0 (fun _ => some (.loc 1, .unit)), σ) := by
  intro h1 h2 σ
  rintro (hval | ⟨_, _, _, _, hstep⟩)
  · simp [rmwE] at hval
  · generalize heq : rmwE 0 (fun _ => some (.loc 1, .unit)) = lhs at hstep
    cases hstep with
    | rmw_suc_step hget _ _ _ hf hexpOk =>
      obtain ⟨heq1, _⟩ := ITree.vis_inj heq; cases heq1
      have hg0 : Iris.Std.get? σ.heap 0 = some (Cell.mk .unit .idle true (fun _ _ => True)) := by
        dsimp only [σ, h2, h1]
        rw [LawfulPartialMap.get?_insert_ne (by decide), LawfulPartialMap.get?_insert_eq rfl]
      rw [hg0] at hget; cases hget
      cases hf
      obtain ⟨c1, hc1, hexp1⟩ := hexpOk rfl 1 (by simp [Val.locs])
      have hg1 : Iris.Std.get? σ.heap 1 = some (Cell.mk (.bits 32 0#32) .idle false (fun _ _ => True)) := by
        dsimp only [σ, h2]; exact LawfulPartialMap.get?_insert_eq rfl
      rw [hg1] at hc1; cases hc1; cases hexp1
    | rmw_wait_step hget _ _ _ hf =>
      obtain ⟨heq1, _⟩ := ITree.vis_inj heq; cases heq1
      cases hf
    | rmw_busy_step hget hlk _ =>
      obtain ⟨heq1, _⟩ := ITree.vis_inj heq; cases heq1
      have hg0 : Iris.Std.get? σ.heap 0 = some (Cell.mk .unit .idle true (fun _ _ => True)) := by
        dsimp only [σ, h2, h1]
        rw [LawfulPartialMap.get?_insert_ne (by decide), LawfulPartialMap.get?_insert_eq rfl]
      rw [hg0] at hget; cases hget; exact hlk rfl
    | div_step => exact (ITree.vis_ne_div heq).elim
    | _ => cases (ITree.vis_inj heq).1

end PionLean.Sem.Examples
