/-
Examples for split `.call`/`.ret` external trace events (recording lent
buffer values at `extStart` and `extRet`), synchronous callbacks with caller
resource `P` (`cbRegistry N P`), nested IO inside callbacks, `ExpRel`-aware
callback arguments/returns, linked-callback enforcement, and trace invariants:
1. Reading an external clock twice cannot be proved equal
   (`readClockTwice_can_differ`, `readClockTwice_cannot_prove_equal`).
2. An `ext "A"` whose synchronous callback calls `ext "B"`
   produces the nested trace `[.call 0 "A" [] [], .call 1 "B" [] [], .ret 1 .unit [], .ret 0 .unit []]`
   (`nestedExtCallback_can_trace_ABBA`), and is verified end-to-end with a shared
   trace invariant opened around atomic `extStart` and `extRet`
   (`nestedExtCallback_trace_wp`, `nestedExtCallback_trace_adequate`).
3. Callback counterexample: registering a Pion callback that mutates an unexposed
   counter `1 -> 2` and then calling `ext` has a concrete execution returning `2`
   (`callbackMutatesUnexposed_can_return_2`, `callbackMutatesUnexposed_cannot_prove_1`).
4. A synchronous callback reads and mutates an unexposed cell
   owned by the caller via `P` in `cbRegistry N P`
   (`syncCallbackUsesCallerResource_wp`, `syncCallbackUsesCallerResource_adequate`).
5. Registering an unlinked callback (`ct id = none`) gets
   stuck and cannot be verified
   (`registerUnlinkedCb_can_stick`, `registerUnlinkedCb_cannot_verify`).
6. A synchronous callback receives `userdata : Ref I32` via
   `cbArgs` (`argShape` with `ExpRel`, `exAcc` supplied via `P`), decodes via
   `exposedSubOracle`, writes back `val + 1` checking the real shape, `NotStuck`
   (`userdataCallback_wp`, `userdataCallback_adequate`).
7. Mini append-only log (`write` with lent request buffer,
   then `fsync`, then `send` on success) verified at every reachable state via
   `pion_trace_invariant_adequacy` (`appendLog_trace_wp`, `appendLog_trace_adequate`).
8. `#any_thread` concurrent callback re-entry witness
   (`anyThreadCallback_can_interleave`) and synchronous callback during a
   non-returning external call (`extNoRet_can_invoke_syncCallback`).
9. Thread identity (`tid : Nat`) positive + negative witnesses (v7 Item 4):
   main=0 / sync-callback inherits caller tid / spawned workers receive fresh
   non-zero even tids (`tidMainSpawnSyncCb_wp`, `tidMainSpawnSyncCb_adequate`),
   `#any_thread` entries receive odd tids (`tidAnyThread_wp`, `tidAnyThread_adequate`),
   concrete reuse of the same odd `cTid` across two `#any_thread` entries locking
   and unlocking an owner-checked bare `rmwE` mutex (`anyThread_can_reuse_same_tid`),
   plus negative witnesses that `#any_thread` never receives an even tid
   (`anyThread_never_even_tid`) and consecutive spawns allocate distinct non-zero
   even tids (`spawn_distinct_even_nonzero_tids`).
-/

import PionLean.Sem

namespace PionLean.Sem.Examples

open Aeneas.Data.Coinductive
open Iris Iris.BI Iris.ProgramLogic Iris.ProgramLogic.Language Iris.ProgramLogic.Language.Notation
open Iris.Std

/-! ## 1. Reading an external clock twice can return different values -/

def readClockTwice : Expr :=
  (extE "clock" []).bind fun v1 =>
    (extE "clock" []).bind fun v2 =>
      match v1, v2 with
      | .bits 32 t1, .bits 32 t2 => ITree.ret (.bool (t1 == t2))
      | _, _ => ubE .typeError

/-- Concrete execution where the two clock calls return `1` and `2`, yielding `false`. -/
theorem readClockTwice_can_differ (ct : CodeTable) :
    ∃ σ₂ : PionState,
      ([readClockTwice], ⟨∅, [], [], ct, 0⟩) -·->ₜₚ* ([ITree.ret (.bool false)], σ₂) := by
  let σ0 : PionState := ⟨∅, [], [], ct, 0⟩
  let σ1 : PionState := { σ0 with trace := [.call 0 "clock" [] []] }
  let σ2 : PionState := { σ1 with trace := [.call 0 "clock" [] [], .ret 0 (.bits 32 1#32) []] }
  let σ3 : PionState := { σ2 with trace := [.call 0 "clock" [] [], .ret 0 (.bits 32 1#32) [], .call 1 "clock" [] []] }
  let σ4 : PionState := { σ3 with trace := [.call 0 "clock" [] [], .ret 0 (.bits 32 1#32) [], .call 1 "clock" [] [], .ret 1 (.bits 32 2#32) []] }
  let k1 : Val → Expr := fun v1 => (extE "clock" []).bind fun v2 =>
    match v1, v2 with
    | .bits 32 t1, .bits 32 t2 => ITree.ret (.bool (t1 == t2))
    | _, _ => ubE .typeError
  let k2 : Val → Expr := fun v2 =>
    match Val.bits 32 1#32, v2 with
    | .bits 32 t1, .bits 32 t2 => ITree.ret (.bool (t1 == t2))
    | _, _ => ubE .typeError
  let e1 : Expr := ((extWaitE).bind fun _ => extRetE 0 [] (fun _ _ => True)).bind k1
  let e2 : Expr := (extRetE 0 [] (fun _ _ => True)).bind k1
  let e3 : Expr := (extE "clock" []).bind k2
  let e4 : Expr := ((extWaitE).bind fun _ => extRetE 1 [] (fun _ _ => True)).bind k2
  let e5 : Expr := (extRetE 1 [] (fun _ _ => True)).bind k2
  have hrel0 : ExtRetHeapRel [] (∅ : PionMapF Cell) ∅ := by
    rw [ExtRetHeapRel.nil_iff]
    intro l; rw [LawfulPartialMap.get?_empty]; left; rfl
  have hstep1 : ([readClockTwice], σ0) -·->ₜₚ ([e1], σ1) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (readClockTwice, σ0) [] (e1, σ1, []) := by
      unfold readClockTwice extE extAtE; rw [itree_vis_bind]
      exact PionPrimStep.extStart_step (fnName := "clock") (args := []) (lend := [])
        (k := fun cid => ((extWaitE).bind fun _ => extRetE cid [] (fun _ _ => True)).bind k1)
        (σ := σ0) (by simp) (Val.allLocsList_nil _) (fun _ hm => by cases hm)
    simpa using Language.Step.atomic hprim [] []
  have hstep2 : ([e1], σ1) -·->ₜₚ ([e2], σ1) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e1, σ1) [] (e2, σ1, []) := by
      dsimp only [e1]; rw [itree_bind_assoc]; unfold extWaitE extWaitAtE; rw [itree_vis_bind]
      have h := PionPrimStep.extWait_done_step (t := 0)
        (k := fun _ => (ITree.ret Val.unit).bind fun _ => e2) (σ := σ1)
      have heq : (ITree.ret (E := PionE) Val.unit).bind (fun _ => e2) = e2 := itree_ret_bind _ _
      rw [← heq]; exact h
    simpa using Language.Step.atomic hprim [] []
  have hstep3 : ([e2], σ1) -·->ₜₚ ([e3], σ2) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e2, σ1) [] (e3, σ2, []) := by
      dsimp only [e2]; unfold extRetE; rw [itree_vis_bind]
      have h := PionPrimStep.extRet_step (cid := 0) (lend := []) (retOk := fun _ _ => True)
        (ret := .bits 32 1#32) (k := fun v => (ITree.ret v).bind k1)
        (σ := σ1) (h' := ∅) (by simp) hrel0 trivial (Val.allLocs_of_locs_nil rfl)
      rw [itree_ret_bind] at h; exact h
    simpa using Language.Step.atomic hprim [] []
  have hstep4 : ([e3], σ2) -·->ₜₚ ([e4], σ3) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e3, σ2) [] (e4, σ3, []) := by
      dsimp only [e3]; unfold extE extAtE; rw [itree_vis_bind]
      have h := PionPrimStep.extStart_step (fnName := "clock") (args := []) (lend := [])
        (k := fun cid => ((extWaitE).bind fun _ => extRetE cid [] (fun _ _ => True)).bind k2)
        (σ := σ2) (by simp) (Val.allLocsList_nil _) (fun _ hm => by cases hm)
      have hcid : nextCallId σ2.trace = 1 := rfl
      rw [hcid] at h; exact h
    simpa using Language.Step.atomic hprim [] []
  have hstep5 : ([e4], σ3) -·->ₜₚ ([e5], σ3) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e4, σ3) [] (e5, σ3, []) := by
      dsimp only [e4]; rw [itree_bind_assoc]; unfold extWaitE extWaitAtE; rw [itree_vis_bind]
      have h := PionPrimStep.extWait_done_step (t := 0)
        (k := fun _ => (ITree.ret Val.unit).bind fun _ => e5) (σ := σ3)
      have heq : (ITree.ret (E := PionE) Val.unit).bind (fun _ => e5) = e5 := itree_ret_bind _ _
      rw [← heq]; exact h
    simpa using Language.Step.atomic hprim [] []
  have hstep6 : ([e5], σ3) -·->ₜₚ ([ITree.ret (.bool false)], σ4) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e5, σ3) [] (ITree.ret (.bool false), σ4, []) := by
      dsimp only [e5]; unfold extRetE; rw [itree_vis_bind]
      have h := PionPrimStep.extRet_step (cid := 1) (lend := []) (retOk := fun _ _ => True)
        (ret := .bits 32 2#32) (k := fun v => (ITree.ret v).bind k2)
        (σ := σ3) (h' := ∅) (by simp) hrel0 trivial (Val.allLocs_of_locs_nil rfl)
      rw [itree_ret_bind] at h; exact h
    simpa using Language.Step.atomic hprim [] []
  have hreach : ([readClockTwice], σ0) -·->ₜₚ* ([ITree.ret (.bool false)], σ4) :=
    ((((((FromMathlib.Relation.ReflTransGen.refl).tail hstep1).tail hstep2).tail hstep3).tail hstep4).tail hstep5).tail hstep6
  exact ⟨σ4, hreach⟩

theorem readClockTwice_cannot_prove_equal (ct : CodeTable) :
    ¬ (∀ [hGS : PionGS .hasLC PionS], hGS.ct = ct →
        @traceIs .hasLC PionS hGS [] ∗ @noCallbacks .hasLC PionS hGS ⊢
          iprop(WP readClockTwice @ Stuckness.NotStuck ; ⊤ {{ v, ⌜v = Val.bool true⌝ }})) := by
  intro hwp
  obtain ⟨σ₂, hsteps⟩ := readClockTwice_can_differ ct
  have hf : Val.bool false = Val.bool true :=
    pion_result_of_wp (GF := PionS) readClockTwice [] ct _ hwp hsteps
  cases hf

/-! ## 2. `ext "A"` whose synchronous callback calls `ext "B"` -/

/-- Code table for nested callback IO: callback `"cb::callB"` invokes `extE "B" []`. -/
def nestedCbCodeTable : CodeTable
  | "cb::callB" => some fun _ _ =>
      (extE "B" []).bind fun _ => ITree.ret .unit
  | _ => none

def nestedExtCallbackProg : Expr :=
  (registerCbE "cb::callB" [] (fun _ _ => True) (fun _ _ => True) false).bind fun _ =>
    extE "A" []

/-- Concrete execution producing the exact nested trace
    `[.call 0 "A" [] [], .call 1 "B" [] [], .ret 1 .unit [], .ret 0 .unit []]`. -/
theorem nestedExtCallback_can_trace_ABBA :
    ∃ σ₂ : PionState,
      ([nestedExtCallbackProg], ⟨∅, [], [], nestedCbCodeTable, 0⟩) -·->ₜₚ*
        ([ITree.ret .unit], σ₂) ∧
      σ₂.trace = [.call 0 "A" [] [], .call 1 "B" [] [], .ret 1 .unit [], .ret 0 .unit []] := by
  let σ0 : PionState := ⟨∅, [], [], nestedCbCodeTable, 0⟩
  let cbB : CallbackEntry := ⟨"cb::callB", [], fun _ _ => True, fun _ _ => True, false⟩
  let σ1 : PionState := { σ0 with callbacks := [cbB] }
  let σ2 : PionState := { σ1 with trace := [.call 0 "A" [] []] }
  let σ3 : PionState := { σ2 with trace := [.call 0 "A" [] [], .call 1 "B" [] []] }
  let σ4 : PionState := { σ3 with trace := [.call 0 "A" [] [], .call 1 "B" [] [], .ret 1 .unit []] }
  let σ5 : PionState := { σ4 with trace := [.call 0 "A" [] [], .call 1 "B" [] [], .ret 1 .unit [], .ret 0 .unit []] }
  let kRetA : Val → Expr := fun _ => extRetE 0 [] (fun _ _ => True)
  let e1 : Expr := extE "A" []
  let e2 : Expr := (extWaitE).bind kRetA
  let eWaitA_in : Expr := ITree.vis (E := PionE) (.extWait 0) (fun _ => (ITree.ret Val.unit).bind kRetA)
  let kCbDone : Val → Expr := fun ret => ITree.vis (E := PionE) (.checkRet (fun _ _ => True) ret) (fun _ => eWaitA_in)
  let e3 : Expr := ((extE "B" []).bind fun _ => ITree.ret Val.unit).bind kCbDone
  let e4 : Expr := ((extWaitE).bind fun _ => extRetE 1 [] (fun _ _ => True)).bind (fun _ => (ITree.ret Val.unit).bind kCbDone)
  let e5 : Expr := (extRetE 1 [] (fun _ _ => True)).bind (fun _ => (ITree.ret Val.unit).bind kCbDone)
  let e6 : Expr := kCbDone Val.unit
  let e7 : Expr := extRetE 0 [] (fun _ _ => True)
  have hrel0 : ExtHeapRel (∅ : PionMapF Cell) ∅ := fun l => by
    rw [LawfulPartialMap.get?_empty]; left; rfl
  have hrelRet0 : ExtRetHeapRel [] (∅ : PionMapF Cell) ∅ :=
    (ExtRetHeapRel.nil_iff ∅ ∅).mpr hrel0
  have hstep1 : ([nestedExtCallbackProg], σ0) -·->ₜₚ ([e1], σ1) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (nestedExtCallbackProg, σ0) [] (e1, σ1, []) := by
      unfold nestedExtCallbackProg registerCbE; rw [itree_vis_bind]
      have h := PionPrimStep.registerCb_sync_step (cb := cbB)
        (body := fun _ _ => (extE "B" []).bind fun _ => ITree.ret .unit)
        (k := fun _ => (ITree.ret Val.unit).bind fun _ => e1) (σ := σ0) rfl rfl
      have heq : (ITree.ret (E := PionE) Val.unit).bind (fun _ => e1) = e1 := itree_ret_bind _ _
      rw [← heq]; exact h
    simpa using Language.Step.atomic hprim [] []
  have hstep2 : ([e1], σ1) -·->ₜₚ ([e2], σ2) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e1, σ1) [] (e2, σ2, []) := by
      dsimp only [e1, e2, kRetA]; unfold extE extAtE
      exact PionPrimStep.extStart_step (fnName := "A") (args := []) (lend := [])
        (σ := σ1) (by simp) (Val.allLocsList_nil _) (fun _ hm => by cases hm)
    simpa using Language.Step.atomic hprim [] []
  have hstep3 : ([e2], σ2) -·->ₜₚ ([e3], σ2) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e2, σ2) [] (e3, σ2, []) := by
      dsimp only [e2, e3, kCbDone, eWaitA_in]; unfold extWaitE extWaitAtE; rw [itree_vis_bind]
      have h := PionPrimStep.extWait_cb_step (t := 0) (cb := cbB)
        (body := fun _ _ => (extE "B" []).bind fun _ => ITree.ret Val.unit) (cbArgs := [])
        (k := fun _ => (ITree.ret Val.unit).bind kRetA) (σ := σ2) (h' := ∅)
        (List.mem_cons_self ..) rfl trivial (Val.allLocsList_nil _) hrel0
      have hst : ({ σ2 with heap := (∅ : PionMapF Cell) } : PionState) = σ2 := rfl
      rw [hst, bindTid_zero] at h
      exact h
    simpa using Language.Step.atomic hprim [] []
  have hstep4 : ([e3], σ2) -·->ₜₚ ([e4], σ3) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e3, σ2) [] (e4, σ3, []) := by
      dsimp only [e3, e4]; rw [itree_bind_assoc]; unfold extE extAtE; rw [itree_vis_bind]
      have h := PionPrimStep.extStart_step (fnName := "B") (args := []) (lend := [])
        (k := fun cid => ((extWaitE).bind fun _ => extRetE cid [] (fun _ _ => True)).bind
          (fun _ => (ITree.ret Val.unit).bind kCbDone))
        (σ := σ2) (by simp) (Val.allLocsList_nil _) (fun _ hm => by cases hm)
      have hcid : nextCallId σ2.trace = 1 := rfl
      rw [hcid] at h; exact h
    simpa using Language.Step.atomic hprim [] []
  have hstep5 : ([e4], σ3) -·->ₜₚ ([e5], σ3) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e4, σ3) [] (e5, σ3, []) := by
      dsimp only [e4]; rw [itree_bind_assoc]; unfold extWaitE extWaitAtE; rw [itree_vis_bind]
      have h := PionPrimStep.extWait_done_step (t := 0)
        (k := fun _ => (ITree.ret Val.unit).bind fun _ => e5) (σ := σ3)
      have heq : (ITree.ret (E := PionE) Val.unit).bind (fun _ => e5) = e5 := itree_ret_bind _ _
      rw [← heq]; exact h
    simpa using Language.Step.atomic hprim [] []
  have hstep6 : ([e5], σ3) -·->ₜₚ ([e6], σ4) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e5, σ3) [] (e6, σ4, []) := by
      dsimp only [e5]; unfold extRetE; rw [itree_vis_bind]
      have h := PionPrimStep.extRet_step (cid := 1) (lend := []) (retOk := fun _ _ => True)
        (ret := Val.unit) (k := fun v => (ITree.ret v).bind fun _ => (ITree.ret Val.unit).bind kCbDone)
        (σ := σ3) (h' := ∅) (by simp) hrelRet0 trivial (Val.allLocs_of_locs_nil rfl)
      have hk : ((ITree.ret (E := PionE) Val.unit).bind fun _ => (ITree.ret Val.unit).bind kCbDone) = e6 := by
        rw [itree_ret_bind, itree_ret_bind]
      rw [← hk]; exact h
    simpa using Language.Step.atomic hprim [] []
  have hstep7 : ([e6], σ4) -·->ₜₚ ([eWaitA_in], σ4) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e6, σ4) [] (eWaitA_in, σ4, []) := by
      dsimp only [e6, kCbDone]
      exact PionPrimStep.checkRet_step (retShape := fun _ _ => True) (v := Val.unit)
        (k := fun _ => eWaitA_in) (σ := σ4) trivial (Val.allLocs_of_locs_nil rfl)
    simpa using Language.Step.atomic hprim [] []
  have hstep8 : ([eWaitA_in], σ4) -·->ₜₚ ([e7], σ4) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (eWaitA_in, σ4) [] (e7, σ4, []) := by
      dsimp only [eWaitA_in]
      have h := PionPrimStep.extWait_done_step (t := 0)
        (k := fun _ => (ITree.ret Val.unit).bind kRetA) (σ := σ4)
      have heq : (ITree.ret (E := PionE) Val.unit).bind kRetA = e7 := itree_ret_bind _ _
      rw [← heq]; exact h
    simpa using Language.Step.atomic hprim [] []
  have hstep9 : ([e7], σ4) -·->ₜₚ ([ITree.ret .unit], σ5) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e7, σ4) [] (ITree.ret .unit, σ5, []) := by
      dsimp only [e7]; unfold extRetE
      exact PionPrimStep.extRet_step (cid := 0) (lend := []) (retOk := fun _ _ => True)
        (ret := Val.unit) (k := ITree.ret) (σ := σ4) (h' := ∅)
        (by simp) hrelRet0 trivial (Val.allLocs_of_locs_nil rfl)
    simpa using Language.Step.atomic hprim [] []
  have hreach : ([nestedExtCallbackProg], σ0) -·->ₜₚ* ([ITree.ret .unit], σ5) :=
    (((((((((FromMathlib.Relation.ReflTransGen.refl).tail hstep1).tail hstep2).tail hstep3).tail hstep4).tail hstep5).tail hstep6).tail hstep7).tail hstep8).tail hstep9
  exact ⟨σ5, hreach, rfl⟩

/-- Every-step trace invariant for `nestedExtCallbackProg`:
    no `.abort` ever occurs, and every `"B"` call occurs strictly after `.call 0 "A" [] []`. -/
def NestedABTraceOk (t : Trace) : Prop :=
  (∀ msg, TraceEvent.abort msg ∉ t) ∧
  (∀ cid args lent, TraceEvent.call cid "B" args lent ∈ t → TraceEvent.call 0 "A" [] [] ∈ t)

def nestedTraceN : Namespace := ndot nroot "nested_ab_trace"
def nestedCbN : Namespace := ndot nroot "nested_ab_cb"

/-- Phase payload for `nestedTraceN`: before `extStart "A"` the invariant holds
    `token γPre` and `t = []`; after `extStart "A"` it holds `token γPost` and
    `.call 0 "A" [] [] ∈ t`, while `token γPre` is lent to callbacks as `P`. -/
def nestedABPayload {hlc : HasLC} {GF : BundledGFunctors} [PionGS hlc GF]
    (γPre γPost : GName) (t : Trace) : IProp GF := iprop%
  (token γPre ∗ ⌜t = []⌝) ∨ (token γPost ∗ ⌜TraceEvent.call 0 "A" [] [] ∈ t⌝)

private theorem wp_extStart_fupd_nil {hlc : HasLC} {GF : BundledGFunctors} [PionGS hlc GF]
    {s : Stuckness} {Φ : Val → IProp GF}
    (fnName : String) (k : CallId → Expr) (E1 E2 : CoPset) :
    allExposed ((Val.locsList []).filter (fun l => !(l ∈ ([] : List LendPre).map LendPre.loc))) ∗
    ([∗list] lp ∈ ([] : List LendPre),
      lendPreRes lp ∗ lendPreLocsExposed (([] : List LendPre).map LendPre.loc) lp) ∗
    (|={E1, E2}=> ∃ t : Trace, ▷ traceIs t ∗
      (▷ ∀ lrcpts : List LendReceiptItem,
        ⌜LendReceiptsMatchPre [] lrcpts⌝ -∗
        traceIs (t ++ [.call (nextCallId t) fnName [] []]) -∗
        ([∗list] r ∈ lrcpts, lendReceiptRes r) ={E2, E1}=∗
        WP (k (nextCallId t)) @ s ; E1 {{ Φ }})) ⊢
      WP (ITree.vis (E := PionE) (.extStart fnName [] []) k) @ s ; E1 {{ Φ }} :=
  wp_extStart_fupd fnName [] [] k E1 E2 (by simp)

private theorem extE_def (fn : String) (args : List Val) (retOk : ExpRel → Val → Prop) (lend : List LendSpec) :
    extE fn args retOk lend =
      ITree.vis (E := PionE) (.extStart fn args lend) (fun cid => extWaitE.bind fun _ => extRetE cid lend retOk) := rfl

private theorem wp_extStart_fupd_one {hlc : HasLC} {GF : BundledGFunctors} [PionGS hlc GF]
    {s : Stuckness} {Φ : Val → IProp GF}
    (fnName : String) (args : List Val) (l : Loc) (m : LendMode) (sh : Val → Prop)
    (dq : DFrac) (v : Val) (k : CallId → Expr) (E1 E2 : CoPset) :
    allExposed ((Val.locsList args).filter (fun l' => !(l' ∈ [l]))) ∗
    (lendPreRes (.unexposed l m sh dq v) ∗ lendPreLocsExposed [l] (.unexposed l m sh dq v)) ∗
    (|={E1, E2}=> ∃ t : Trace, ▷ traceIs t ∗
      (▷ ∀ lrcpts : List LendReceiptItem,
        ⌜LendReceiptsMatchPre [.unexposed l m sh dq v] lrcpts⌝ -∗
        traceIs (t ++ [.call (nextCallId t) fnName args [v]]) -∗
        ([∗list] r ∈ lrcpts, lendReceiptRes r) ={E2, E1}=∗
        WP (k (nextCallId t)) @ s ; E1 {{ Φ }})) ⊢
      WP (ITree.vis (E := PionE) (.extStart fnName args [⟨l, m, sh⟩]) k) @ s ; E1 {{ Φ }} := by
  let lp : LendPre := .unexposed l m sh dq v
  change _ ⊢ WP (ITree.vis (E := PionE) (.extStart fnName args ([lp].map LendPre.toSpec)) k) @ s ; E1 {{ Φ }}
  iintro ⟨#Hargs, ⟨Hlp, #HlpExp⟩, Hupd⟩
  iapply wp_extStart_fupd fnName args [lp] k E1 E2 (by simp [lp, LendPre.loc])
  isplitr; · isimp only [List.map_cons, List.map_nil, lp, LendPre.loc]; iexact Hargs
  isplitl [Hlp]
  · iapply BigSepL.bigSepL_cons.mpr
    isplitl [Hlp]
    · isimp only [List.map_cons, List.map_nil, lp, LendPre.loc]; iframe Hlp HlpExp
    · iapply BigSepL.bigSepL_nil.mpr; itrivial
  · isimp only [List.map_cons, List.map_nil, lp, LendPre.unexposedVals, List.filterMap_cons, List.filterMap_nil]; iexact Hupd

/-- Iris verification of `nestedExtCallbackProg`: opens the shared trace invariant
    around atomic `extStart` and `extRet` in BOTH the outer `"A"` call and the
    synchronous `"B"` callback (proving callbacks can perform nested IO). -/
theorem nestedExtCallback_trace_wp {hlc : HasLC} {GF : BundledGFunctors} [PionGS hlc GF]
    (hExt : nestedCbCodeTable.Extends (PionGS.ct (hlc := hlc) (GF := GF))) :
    (traceIs [] ∗ noCallbacks : IProp GF) ⊢
      |={⊤}=>
        ∃ (N : Namespace) (R : Trace → IProp GF),
          inv N (iprop(∃ t : Trace, traceIs t ∗ ⌜NestedABTraceOk t⌝ ∗ R t)) ∗
          WP nestedExtCallbackProg @ Stuckness.NotStuck ; ⊤ {{ _v, True }} := by
  have hCallB : PionGS.ct (hlc := hlc) (GF := GF) "cb::callB" =
      some (fun _ _ => (extE "B" []).bind fun _ => ITree.ret .unit) :=
    hExt "cb::callB" _ rfl
  have hsat : ∀ unexp, ExtRetSatisfiable [] (fun _ _ => True) unexp := fun _ =>
    extRetSatisfiable_const (by simp) (fun _ hm => by cases hm) ⟨.unit, fun _ => trivial, rfl⟩
  iintro ⟨Htr, Hnocb⟩
  imod token_alloc with ⟨%γPre, HγPre⟩
  imod token_alloc with ⟨%γPost, HγPost⟩
  let R : Trace → IProp GF := nestedABPayload γPre γPost
  imod inv_alloc nestedTraceN ⊤
      (iprop(∃ t : Trace, traceIs t ∗ ⌜NestedABTraceOk t⌝ ∗ R t))
      $$ [Htr HγPre] with #HtrInv
  · inext
    iexists []
    iframe Htr
    isplitr; · ipureintro; exact ⟨(fun _ h => nomatch h), (fun _ _ _ h => nomatch h)⟩
    unfold R nestedABPayload; ileft; iframe HγPre; ipureintro; rfl
  imod cbRegistry_alloc nestedCbN (token γPre) $$ Hnocb with #HcbReg
  imodintro
  iexists nestedTraceN, R
  isplitr; · iexact HtrInv
  unfold nestedExtCallbackProg
  iapply wp_bind (K := fun e : Expr => e.bind fun _ => extE "A" [])
  iapply wp_registerCb nestedCbN (token γPre) "cb::callB" [] (fun _ _ => True) (fun _ _ => True)
    (fun _ _ => (extE "B" []).bind fun _ => ITree.ret .unit) hCallB
  iframe HcbReg
  isplitr
  · iintro !> %cbArgs %expRel _ _ _ Hpre
    iapply wp_bind (K := fun e : Expr => e.bind fun _ => ITree.ret .unit)
    isimp only [extE_def "B"]
    iapply wp_extStart_fupd_nil "B" _ ⊤ (⊤ \ ↑nestedTraceN)
    isplitr; · isimp only [Val.locsList, List.filter_nil]; iapply allExposed_nil; itrivial
    isplitr; · iapply BigSepL.bigSepL_nil.mpr; itrivial
    · imod inv_acc (E := ⊤) CoPset.subseteq_top $$ HtrInv with ⟨G1, Hclose1⟩
      icases G1 with ⟨%t1, >Htr1, >%hOk1, Hph1⟩
      isimp only [R, nestedABPayload] at Hph1
      icases Hph1 with (⟨>Hpre', _⟩ | ⟨>Hpost1, >%hAin1⟩)
      · icombine Hpre Hpre' gives %⟨⟩
      · imodintro
        iexists t1
        isplitl [Htr1]; · inext; iexact Htr1
        iintro !> %lrcpts %hmatch Htr1' Hlrcpts
        imod Hclose1 $$ [Htr1' Hpost1] with _
        · inext
          iexists (t1 ++ [.call (nextCallId t1) "B" [] []])
          iframe Htr1'
          isplitr
          · ipureintro
            refine ⟨fun msg hm => ?_, fun cid args lent _ => List.mem_append_left _ hAin1⟩
            rcases List.mem_append.mp hm with h1 | h2
            · exact hOk1.1 msg h1
            · simp at h2
          · unfold R nestedABPayload; iright; iframe Hpost1
            ipureintro; exact List.mem_append_left _ hAin1
        imodintro
        iapply wp_bind (K := fun e : Expr => e.bind fun _ => extRetE (nextCallId t1) [] (fun _ _ => True))
        iapply wp_extWait_cb nestedCbN (token γPre)
        iframe HcbReg Hpre
        iintro Hpre' %_ _
        isimp only [ofVal_bind]
        iapply wp_atomic (E1 := ⊤) (E2 := ⊤ \ ↑nestedTraceN)
        imod inv_acc (E := ⊤) CoPset.subseteq_top $$ HtrInv with ⟨G2, Hclose2⟩
        icases G2 with ⟨%t2, >Htr2, >%hOk2, Hph2⟩
        isimp only [R, nestedABPayload] at Hph2
        icases Hph2 with (⟨>Hpre2, _⟩ | ⟨>Hpost2, >%hAin2⟩)
        · icombine Hpre' Hpre2 gives %⟨⟩
        · imodintro
          iapply wp_extRet (nextCallId t1) [] lrcpts (fun _ _ => True) t2 (by simp) hmatch.toSpecs (hsat _)
          isplitl [Htr2]; · inext; iexact Htr2
          isplitl [Hlrcpts]; · iexact Hlrcpts
          iintro !> %ret %lentOut %_ %_ _ _ _ _ _ _ Htr2'
          imod Hclose2 $$ [Htr2' Hpost2] with _
          · inext
            iexists (t2 ++ [.ret (nextCallId t1) ret lentOut])
            iframe Htr2'
            isplitr
            · ipureintro
              refine ⟨fun msg hm => ?_, fun cid args lent _ => List.mem_append_left _ hAin2⟩
              rcases List.mem_append.mp hm with h1 | h2
              · exact hOk2.1 msg h1
              · simp at h2
            · unfold R nestedABPayload; iright; iframe Hpost2
              ipureintro; exact List.mem_append_left _ hAin2
          imodintro
          iapply wp_value'
          iframe Hpre'
          iapply cbRetPost_const (fun _ => trivial)
          isimp only [Val.locs_unit]; iapply allExposed_nil; itrivial
  · iintro !>
    isimp only [ofVal_bind]
    isimp only [extE_def "A"]
    iapply wp_extStart_fupd_nil "A" _ ⊤ (⊤ \ ↑nestedTraceN)
    isplitr; · isimp only [Val.locsList, List.filter_nil]; iapply allExposed_nil; itrivial
    isplitr; · iapply BigSepL.bigSepL_nil.mpr; itrivial
    · imod inv_acc (E := ⊤) CoPset.subseteq_top $$ HtrInv with ⟨G1, Hclose1⟩
      icases G1 with ⟨%t1, >Htr1, >%hOk1, Hph1⟩
      isimp only [R, nestedABPayload] at Hph1
      icases Hph1 with (⟨>Hpre, >%ht1⟩ | ⟨>Hpost', _⟩)
      · subst ht1
        imodintro
        iexists []
        isplitl [Htr1]; · inext; iexact Htr1
        iintro !> %lrcpts %hmatch Htr1' Hlrcpts
        have hcid0 : nextCallId [] = 0 := rfl
        isimp only [hcid0] at Htr1'
        rw [hcid0]
        imod Hclose1 $$ [Htr1' HγPost] with _
        · inext
          iexists [.call 0 "A" [] []]
          isplitl [Htr1']; · isimp only [List.nil_append] at Htr1'; iexact Htr1'
          isplitr
          · ipureintro; exact ⟨fun msg hm => by simp at hm, fun _ _ _ _ => List.mem_cons_self ..⟩
          · unfold R nestedABPayload; iright; iframe HγPost
            ipureintro; exact List.mem_cons_self ..
        imodintro
        iapply wp_bind (K := fun e : Expr => e.bind fun _ => extRetE 0 [] (fun _ _ => True))
        iapply wp_extWait_cb nestedCbN (token γPre)
        iframe HcbReg Hpre
        iintro Hpre' %_ _
        isimp only [ofVal_bind]
        iapply wp_atomic (E1 := ⊤) (E2 := ⊤ \ ↑nestedTraceN)
        imod inv_acc (E := ⊤) CoPset.subseteq_top $$ HtrInv with ⟨G2, Hclose2⟩
        icases G2 with ⟨%t2, >Htr2, >%hOk2, Hph2⟩
        isimp only [R, nestedABPayload] at Hph2
        icases Hph2 with (⟨>Hpre2, _⟩ | ⟨>Hpost2, >%hAin2⟩)
        · icombine Hpre' Hpre2 gives %⟨⟩
        · imodintro
          iapply wp_extRet 0 [] lrcpts (fun _ _ => True) t2 (by simp) hmatch.toSpecs (hsat _)
          isplitl [Htr2]; · inext; iexact Htr2
          isplitl [Hlrcpts]; · iexact Hlrcpts
          iintro !> %ret %lentOut %_ %_ _ _ _ _ _ _ Htr2'
          imod Hclose2 $$ [Htr2' Hpost2] with _
          · inext
            iexists (t2 ++ [.ret 0 ret lentOut])
            iframe Htr2'
            isplitr
            · ipureintro
              refine ⟨fun msg hm => ?_, fun cid args lent _ => List.mem_append_left _ hAin2⟩
              rcases List.mem_append.mp hm with h1 | h2
              · exact hOk2.1 msg h1
              · simp at h2
            · unfold R nestedABPayload; iright; iframe Hpost2
              ipureintro; exact List.mem_append_left _ hAin2
          imodintro
          itrivial
      · icombine HγPost Hpost' gives %⟨⟩

/-- Iris-free every-step adequacy for `nestedExtCallbackProg`: never stuck, no
    `.abort`, and every nested `"B"` call happens strictly after `.call 0 "A" [] []`. -/
theorem nestedExtCallback_trace_adequate (ct : CodeTable) (hExt : nestedCbCodeTable.Extends ct)
    {t2 : List Expr} {σ₂ : PionState}
    (hsteps : ([nestedExtCallbackProg], ⟨∅, [], [], ct, 0⟩) -·->ₜₚ* (t2, σ₂)) :
    (∀ e2 ∈ t2, PrimStep.NotStuck (e2, σ₂)) ∧ NestedABTraceOk σ₂.trace :=
  pion_trace_invariant_adequacy (GF := PionS) nestedExtCallbackProg [] ct NestedABTraceOk
    (fun hct => nestedExtCallback_trace_wp (hct.symm ▸ hExt)) hsteps

/-! ## 3. Callback counterexample: C calls back into Pion and mutates an unexposed counter -/

def cbCodeTable : CodeTable
  | "cb::bump" => some fun env _ =>
      match env with
      | [.loc c] => writeE c (.bits 32 2#32)
      | _ => ubE .typeError
  | "cb::inc" => some fun env _ =>
      match env with
      | [.loc c] =>
        (readE c).bind fun v =>
          match v with
          | .bits 32 n => writeE c (.bits 32 (n + 1#32))
          | _ => ubE .typeError
      | _ => ubE .typeError
  | _ => none

/-- Allocates an unexposed counter `c := 1`, registers synchronous callback `"cb::bump"`
    capturing `c`, calls `ext "c_invoke_cb" []`, and reads `c`. -/
def callbackMutatesUnexposed : Expr :=
  (allocE (.bits 32 1#32)).bind fun vc =>
    match vc with
    | .loc c =>
      (registerCbE "cb::bump" [.loc c] (fun _ _ => True) (fun _ _ => True) false).bind fun _ =>
        (extE "c_invoke_cb" []).bind fun _ =>
          readE c
    | _ => ubE .typeError

/-- Concrete execution: C invokes `"cb::bump"` synchronously during `extWait`,
    mutating the unexposed counter `c` from `1` to `2`, so the program returns `2`. -/
theorem callbackMutatesUnexposed_can_return_2 :
    ∃ σ₂ : PionState,
      ([callbackMutatesUnexposed], ⟨∅, [], [], cbCodeTable, 0⟩) -·->ₜₚ*
        ([ITree.ret (.bits 32 2#32)], σ₂) := by
  let σ0 : PionState := ⟨∅, [], [], cbCodeTable, 0⟩
  let c1 : Cell := Cell.mk (.bits 32 1#32) .idle false (fun _ _ => True)
  let cWr : Cell := { c1 with lock := .writing }
  let c2 : Cell := { c1 with val := .bits 32 2#32, lock := .idle }
  let c2Rd : Cell := { c2 with lock := .reading 0 }
  let cb : CallbackEntry := ⟨"cb::bump", [.loc 0], fun _ _ => True, fun _ _ => True, false⟩
  let h1 : PionMapF Cell := Iris.Std.insert ∅ 0 c1
  let h2 : PionMapF Cell := Iris.Std.insert h1 0 cWr
  let h3 : PionMapF Cell := Iris.Std.insert h2 0 c2
  let h4 : PionMapF Cell := Iris.Std.insert h3 0 c2Rd
  let h5 : PionMapF Cell := Iris.Std.insert h4 0 c2
  let σ1 : PionState := { σ0 with heap := h1 }
  let σ2 : PionState := { σ1 with callbacks := [cb] }
  let σ3 : PionState := { σ2 with trace := [.call 0 "c_invoke_cb" [] []] }
  let σ4 : PionState := { σ3 with heap := h2 }
  let σ5 : PionState := { σ4 with heap := h3 }
  let σ6 : PionState := { σ5 with trace := [.call 0 "c_invoke_cb" [] [], .ret 0 .unit []] }
  let σ7 : PionState := { σ6 with heap := h4 }
  let σ8 : PionState := { σ7 with heap := h5 }
  let kExt : Val → Expr := fun _ => readE 0
  let kRet0 : Val → Expr := fun _ => (extRetE 0 [] (fun _ _ => True)).bind kExt
  let e1 : Expr := (registerCbE "cb::bump" [.loc 0] (fun _ _ => True) (fun _ _ => True) false).bind fun _ =>
    (extE "c_invoke_cb" []).bind kExt
  let e2 : Expr := (extE "c_invoke_cb" []).bind kExt
  let e3 : Expr := ((extWaitE).bind fun _ => extRetE 0 [] (fun _ _ => True)).bind kExt
  let eWaitIn : Expr := ITree.vis (E := PionE) (.extWait 0) (fun _ => (ITree.ret Val.unit).bind kRet0)
  let kCbCheck : Val → Expr := fun ret => ITree.vis (E := PionE) (.checkRet (fun _ _ => True) ret) (fun _ => eWaitIn)
  let e4 : Expr := (writeE 0 (.bits 32 2#32)).bind kCbCheck
  let e5 : Expr := (ITree.vis (E := PionE) (.writeFinish 0 (.bits 32 2#32)) (fun _ => ITree.ret Val.unit)).bind kCbCheck
  let e6 : Expr := kCbCheck Val.unit
  let e7 : Expr := (extRetE 0 [] (fun _ _ => True)).bind kExt
  let e8 : Expr := readE 0
  let e9 : Expr := ITree.vis (.readFinish 0) ITree.ret
  have hrel1 : ExtHeapRel h1 h1 := fun l => by
    by_cases hl : l = 0
    · subst hl; rw [LawfulPartialMap.get?_insert_eq rfl]; simp [c1]
    · rw [LawfulPartialMap.get?_insert_ne (Ne.symm hl), LawfulPartialMap.get?_empty]; left; rfl
  have hrel3 : ExtRetHeapRel [] h3 h3 := by
    rw [ExtRetHeapRel.nil_iff]
    intro l
    by_cases hl : l = 0
    · subst hl; rw [LawfulPartialMap.get?_insert_eq rfl]; simp [c2, c1]
    · have hget : Iris.Std.get? h3 l = none := by
        dsimp only [h3, h2, h1]
        rw [LawfulPartialMap.get?_insert_ne (Ne.symm hl),
            LawfulPartialMap.get?_insert_ne (Ne.symm hl),
            LawfulPartialMap.get?_insert_ne (Ne.symm hl),
            LawfulPartialMap.get?_empty]
      rw [hget]; left; rfl
  have hstep1 : ([callbackMutatesUnexposed], σ0) -·->ₜₚ ([e1], σ1) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (callbackMutatesUnexposed, σ0) [] (e1, σ1, []) := by
      unfold callbackMutatesUnexposed allocE; rw [itree_vis_bind]
      have h := PionPrimStep.alloc_step (v := .bits 32 1#32)
        (k := fun l => (ITree.ret (Val.loc l)).bind fun vc =>
          match vc with
          | .loc c => (registerCbE "cb::bump" [.loc c] (fun _ _ => True) (fun _ _ => True) false).bind fun _ =>
              (extE "c_invoke_cb" []).bind fun _ => readE c
          | _ => ubE .typeError)
        (σ := σ0) (l := 0) (LawfulPartialMap.get?_empty 0)
      rw [itree_ret_bind] at h; exact h
    simpa using Language.Step.atomic hprim [] []
  have hstep2 : ([e1], σ1) -·->ₜₚ ([e2], σ2) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e1, σ1) [] (e2, σ2, []) := by
      dsimp only [e1]; unfold registerCbE; rw [itree_vis_bind]
      have h := PionPrimStep.registerCb_sync_step (cb := cb)
        (body := fun env _ => match env with | [.loc c] => writeE c (.bits 32 2#32) | _ => ubE .typeError)
        (k := fun _ => (ITree.ret Val.unit).bind fun _ => e2) (σ := σ1) rfl rfl
      have heq : (ITree.ret (E := PionE) Val.unit).bind (fun _ => e2) = e2 := itree_ret_bind _ _
      rw [← heq]; exact h
    simpa using Language.Step.atomic hprim [] []
  have hstep3 : ([e2], σ2) -·->ₜₚ ([e3], σ3) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e2, σ2) [] (e3, σ3, []) := by
      dsimp only [e2, e3]; unfold extE extAtE; rw [itree_vis_bind]
      exact PionPrimStep.extStart_step (fnName := "c_invoke_cb") (args := []) (lend := [])
        (k := fun cid => ((extWaitE).bind fun _ => extRetE cid [] (fun _ _ => True)).bind kExt)
        (σ := σ2) (by simp) (Val.allLocsList_nil _) (fun _ hm => by cases hm)
    simpa using Language.Step.atomic hprim [] []
  have hstep4 : ([e3], σ3) -·->ₜₚ ([e4], σ3) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e3, σ3) [] (e4, σ3, []) := by
      dsimp only [e3, e4, kCbCheck, eWaitIn, kRet0]
      rw [itree_bind_assoc]; unfold extWaitE extWaitAtE; rw [itree_vis_bind]
      have h := PionPrimStep.extWait_cb_step (t := 0) (cb := cb)
        (body := fun env _ => match env with | [.loc c] => writeE c (.bits 32 2#32) | _ => ubE .typeError)
        (cbArgs := []) (k := fun _ => (ITree.ret Val.unit).bind fun _ => (extRetE 0 [] (fun _ _ => True)).bind kExt)
        (σ := σ3) (h' := h1) (List.mem_cons_self ..) rfl trivial (Val.allLocsList_nil _) hrel1
      have hst : ({ σ3 with heap := h1 } : PionState) = σ3 := rfl
      rw [hst, bindTid_zero] at h
      exact h
    simpa using Language.Step.atomic hprim [] []
  have hstep5 : ([e4], σ3) -·->ₜₚ ([e5], σ4) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e4, σ3) [] (e5, σ4, []) := by
      dsimp only [e4, e5]; unfold writeE; rw [itree_vis_bind]
      exact PionPrimStep.writeStart_step (l := 0) (c := c1)
        (k := fun _ => (ITree.vis (E := PionE) (.writeFinish 0 (.bits 32 2#32)) (fun _ => ITree.ret Val.unit)).bind kCbCheck)
        (σ := σ3) (LawfulPartialMap.get?_insert_eq rfl) rfl
    simpa using Language.Step.atomic hprim [] []
  have hstep6 : ([e5], σ4) -·->ₜₚ ([e6], σ5) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e5, σ4) [] (e6, σ5, []) := by
      dsimp only [e5, e6]; rw [itree_vis_bind]
      have h := PionPrimStep.writeFinish_step (l := 0) (c := cWr) (v := .bits 32 2#32)
        (k := fun _ => (ITree.ret Val.unit).bind kCbCheck)
        (σ := σ4) (LawfulPartialMap.get?_insert_eq rfl) rfl (by intro he; cases he)
      have hk : (ITree.ret (E := PionE) Val.unit).bind kCbCheck = kCbCheck Val.unit := itree_ret_bind _ _
      rw [← hk]; exact h
    simpa using Language.Step.atomic hprim [] []
  have hstep7 : ([e6], σ5) -·->ₜₚ ([eWaitIn], σ5) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e6, σ5) [] (eWaitIn, σ5, []) := by
      dsimp only [e6, kCbCheck]
      exact PionPrimStep.checkRet_step (retShape := fun _ _ => True) (v := Val.unit)
        (k := fun _ => eWaitIn) (σ := σ5) trivial (Val.allLocs_of_locs_nil rfl)
    simpa using Language.Step.atomic hprim [] []
  have hstep8 : ([eWaitIn], σ5) -·->ₜₚ ([e7], σ5) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (eWaitIn, σ5) [] (e7, σ5, []) := by
      dsimp only [eWaitIn]
      have h := PionPrimStep.extWait_done_step (t := 0)
        (k := fun _ => (ITree.ret Val.unit).bind kRet0) (σ := σ5)
      have heq : (ITree.ret (E := PionE) Val.unit).bind kRet0 = e7 := itree_ret_bind _ _
      rw [← heq]; exact h
    simpa using Language.Step.atomic hprim [] []
  have hstep9 : ([e7], σ5) -·->ₜₚ ([e8], σ6) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e7, σ5) [] (e8, σ6, []) := by
      dsimp only [e7]; unfold extRetE; rw [itree_vis_bind]
      have h := PionPrimStep.extRet_step (cid := 0) (lend := []) (retOk := fun _ _ => True)
        (ret := Val.unit) (k := fun v => (ITree.ret v).bind kExt)
        (σ := σ5) (h' := h3) (by simp) hrel3 trivial (Val.allLocs_of_locs_nil rfl)
      have hk : (ITree.ret (E := PionE) Val.unit).bind kExt = e8 := itree_ret_bind _ _
      rw [← hk]; exact h
    simpa using Language.Step.atomic hprim [] []
  have hstep10 : ([e8], σ6) -·->ₜₚ ([e9], σ7) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e8, σ6) [] (e9, σ7, []) := by
      dsimp only [e8]; unfold readE
      exact PionPrimStep.readStart_idle_step (l := 0) (c := c2)
        (k := fun _ => ITree.vis (.readFinish 0) ITree.ret)
        (σ := σ6) (LawfulPartialMap.get?_insert_eq rfl) rfl
    simpa using Language.Step.atomic hprim [] []
  have hstep11 : ([e9], σ7) -·->ₜₚ ([ITree.ret (.bits 32 2#32)], σ8) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e9, σ7) [] (ITree.ret (.bits 32 2#32), σ8, []) := by
      dsimp only [e9]
      exact PionPrimStep.readFinish_last_step (l := 0) (c := c2Rd)
        (k := ITree.ret) (σ := σ7) (LawfulPartialMap.get?_insert_eq rfl) rfl rfl
    simpa using Language.Step.atomic hprim [] []
  have hreach : ([callbackMutatesUnexposed], σ0) -·->ₜₚ* ([ITree.ret (.bits 32 2#32)], σ8) :=
    (((((((((((FromMathlib.Relation.ReflTransGen.refl).tail hstep1).tail hstep2).tail hstep3).tail hstep4).tail hstep5).tail hstep6).tail hstep7).tail hstep8).tail hstep9).tail hstep10).tail hstep11
  exact ⟨σ8, hreach⟩

theorem callbackMutatesUnexposed_cannot_prove_1 :
    ¬ (∀ [hGS : PionGS .hasLC PionS], hGS.ct = cbCodeTable →
        @traceIs .hasLC PionS hGS [] ∗ @noCallbacks .hasLC PionS hGS ⊢
          iprop(WP callbackMutatesUnexposed @ Stuckness.NotStuck ; ⊤ {{ v, ⌜v = Val.bits 32 1#32⌝ }})) := by
  intro hwp
  obtain ⟨σ₂, hsteps⟩ := callbackMutatesUnexposed_can_return_2
  have h2eq1 : Val.bits 32 2#32 = Val.bits 32 1#32 :=
    pion_result_of_wp (GF := PionS) callbackMutatesUnexposed [] cbCodeTable _ hwp hsteps
  cases h2eq1

/-! ## 4. Synchronous callback reads & writes caller resource `P` -/

def cbResN : Namespace := ndot nroot "cb_caller_res"

/-- Allocates an unexposed cell `c := 0`, registers synchronous callback `"cb::inc"`
    which reads and increments `c`, calls `ext "c_foreach" []`, then reads `c` back. -/
def syncCallbackUsesCallerResource : Expr :=
  (allocE (.bits 32 0#32)).bind fun vc =>
    match vc with
    | .loc c =>
      (registerCbE "cb::inc" [.loc c] (fun _ _ => True) (fun _ _ => True) false).bind fun _ =>
        (extE "c_foreach" []).bind fun _ =>
          readE c
    | _ => ubE .typeError

/-- Iris proof using `cbRegistry cbResN (∃ n : BitVec 32, c ↦ .bits 32 n)`:
    the caller hands ownership of the unexposed cell `c` into `ext` as `P`,
    the synchronous callback reads and writes `c` using `P`, and the caller
    recovers `P` after `ext` returns and reads `c` safely. -/
theorem syncCallbackUsesCallerResource_wp {hlc : HasLC} {GF : BundledGFunctors} [PionGS hlc GF]
    (hExt : cbCodeTable.Extends (PionGS.ct (hlc := hlc) (GF := GF))) (t0 : Trace) :
    (traceIs t0 ∗ noCallbacks : IProp GF) ⊢
      WP syncCallbackUsesCallerResource @ Stuckness.NotStuck ; ⊤ {{ v, ⌜Codec.Matches Aeneas.Std.I32 v⌝ }} := by
  have hInc : PionGS.ct (hlc := hlc) (GF := GF) "cb::inc" =
      some (fun env _ => match env with
        | [.loc c] => (readE c).bind fun v => match v with
            | .bits 32 n => writeE c (.bits 32 (n + 1#32))
            | _ => ubE .typeError
        | _ => ubE .typeError) :=
    hExt "cb::inc" _ rfl
  have hsat : ExtRetSatisfiable [] (fun _ _ => True) (fun l => l ∈ LendPre.unexposedLocs []) :=
    extRetSatisfiable_const (by simp) (fun _ hm => by cases hm) ⟨.unit, fun _ => trivial, rfl⟩
  iintro ⟨Htr, Hnocb⟩
  unfold syncCallbackUsesCallerResource
  iapply wp_bind (K := fun e : Expr => e.bind fun vc =>
    match vc with
    | .loc c =>
      (registerCbE "cb::inc" [.loc c] (fun _ _ => True) (fun _ _ => True) false).bind fun _ =>
        (extE "c_foreach" []).bind fun _ =>
          readE c
    | _ => ubE .typeError)
  iapply wp_alloc (.bits 32 0#32)
  iintro !> %c Hc
  isimp only [ofVal_bind]
  let P : IProp GF := iprop(∃ n : BitVec 32, c ↦ .bits 32 n)
  imod cbRegistry_alloc cbResN P $$ Hnocb with #Hreg
  iapply wp_bind (K := fun e : Expr => e.bind fun _ => (extE "c_foreach" []).bind fun _ => readE c)
  iapply wp_registerCb cbResN P "cb::inc" [.loc c] (fun _ _ => True) (fun _ _ => True) _ hInc
  iframe Hreg
  isplitr
  · iintro !> %cbArgs %expRel _ _ _ HP
    icases HP with ⟨%n, Hcn⟩
    iapply wp_bind (K := fun e : Expr => e.bind fun v =>
      match v with
      | .bits 32 m => writeE c (.bits 32 (m + 1#32))
      | _ => ubE .typeError)
    iapply wp_read c (.own 1) (.bits 32 n)
    isplitl [Hcn]; · inext; iexact Hcn
    iintro !> Hcn
    isimp only [ofVal_bind]
    iapply wp_write c (.bits 32 n) (.bits 32 (n + 1#32))
    isplitl [Hcn]; · inext; iexact Hcn
    iintro !> Hcn'
    isplitl [Hcn']
    · iexists (n + 1#32); iexact Hcn'
    iapply cbRetPost_const (fun _ => trivial)
    isimp only [Val.locs_unit]; iapply allExposed_nil; itrivial
  · iintro !>
    isimp only [ofVal_bind]
    iapply wp_bind (K := fun e : Expr => e.bind fun _ => readE c)
    have hext := fun Φ => wp_ext_cb_fupd (hlc := hlc) (GF := GF) (s := .NotStuck) (Φ := Φ)
      cbResN P "c_foreach" [] (fun _ _ => True) [] ⊤ ⊤ (by simp) hsat
    simp only [List.map_nil, LendPre.unexposedVals, List.filterMap_nil] at hext
    iapply hext
    iframe Hreg
    isplitl [Hc]; · iexists 0#32; iexact Hc
    isplitr; · isimp only [Val.locsList, List.filter_nil]; iapply allExposed_nil; itrivial
    isplitr; · iapply BigSepL.bigSepL_nil.mpr; itrivial
    · imodintro
      iexists t0
      isplitl [Htr]; · inext; iexact Htr
      iintro Htr1
      imodintro; imodintro
      iexists (t0 ++ [.call (nextCallId t0) "c_foreach" [] []])
      isplitl [Htr1]; · inext; iexact Htr1
      iintro %_ %_ %_ %_ %_ _ _ _ _ _ _ _ HP' _
      imodintro
      isimp only [ofVal_bind]
      icases HP' with ⟨%nFinal, HcnFinal⟩
      iapply wp_read c (.own 1) (.bits 32 nFinal)
      isplitl [HcnFinal]; · inext; iexact HcnFinal
      iintro !> _
      ipureintro
      exact Codec.matches_encode (⟨nFinal⟩ : Aeneas.Std.I32)

/-- Iris-free adequacy for `syncCallbackUsesCallerResource`. -/
theorem syncCallbackUsesCallerResource_adequate (ct : CodeTable) (hExt : cbCodeTable.Extends ct) :
    adequate .NotStuck syncCallbackUsesCallerResource ⟨∅, [], [], ct, 0⟩
      (fun v _ => Codec.Matches Aeneas.Std.I32 v) :=
  pion_adequate (GF := PionS) syncCallbackUsesCallerResource [] ct (Codec.Matches Aeneas.Std.I32)
    fun hct => syncCallbackUsesCallerResource_wp (hct.symm ▸ hExt) []

/-! ## 5. Registering an unlinked callback is stuck and unprovable -/

/-- Attempting to register a callback whose `ClosId` is absent from `σ.ct`. -/
def registerUnlinkedCbProg : Expr :=
  registerCbE "cb::missing" [] (fun _ _ => True) (fun _ _ => True) false

/-- In the empty code table (`fun _ => none`), `registerUnlinkedCbProg` has no step and is not a value. -/
theorem registerUnlinkedCb_can_stick :
    ¬ PrimStep.NotStuck (registerUnlinkedCbProg, ⟨∅, [], [], fun _ => none, 0⟩) := by
  rintro (hval | ⟨κ, e', σ', efs, hstep⟩)
  · simp [registerUnlinkedCbProg, registerCbE, toVal_vis] at hval
  · generalize heq : registerUnlinkedCbProg = e at hstep
    cases hstep with
    | registerCb_sync_step _ hct =>
      obtain ⟨hcb, _⟩ := ITree.vis_inj heq; cases hcb; cases hct
    | registerCb_anyThread_step hany _ =>
      obtain ⟨hcb, _⟩ := ITree.vis_inj heq; cases hcb; cases hany
    | div_step => exact ITree.vis_ne_div heq
    | _ => cases (ITree.vis_inj heq).1

/-- Therefore `registerUnlinkedCbProg` cannot be verified as `NotStuck`. -/
theorem registerUnlinkedCb_cannot_verify :
    ¬ (∀ [hGS : PionGS .hasLC PionS], hGS.ct = (fun _ => none) →
        @traceIs .hasLC PionS hGS [] ∗ @noCallbacks .hasLC PionS hGS ⊢
          iprop(WP registerUnlinkedCbProg @ Stuckness.NotStuck ; ⊤ {{ _v, True }})) := by
  intro hwp
  have hns : PrimStep.NotStuck (registerUnlinkedCbProg, ⟨∅, [], [], fun _ => none, 0⟩) :=
    pion_not_stuck_of_wp (GF := PionS) registerUnlinkedCbProg [] (fun _ => none)
      hwp FromMathlib.Relation.ReflTransGen.refl (List.mem_cons_self ..)
  exact registerUnlinkedCb_can_stick hns

/-! ## 6. Callback receives `userdata : Ref I32`, reads & writes `val + 1` -/

def userdataCbN : Namespace := ndot nroot "userdata_cb"

/-- Callback receiving `userdata : Ref I32` purely through `cbArgs` (empty `env`),
    reading it, decoding as `I32`, and writing back `n + 1`. -/
def userdataCbCodeTable : CodeTable
  | "cb::inc_userdata" => some fun _env cbArgs =>
      match cbArgs with
      | [.loc ud] =>
        (readE ud).bind fun v =>
          match Codec.decode (α := Aeneas.Std.I32) v with
          | some n => writeE ud (Codec.encode (⟨n.bv + 1#32⟩ : Aeneas.Std.I32))
          | none => ubE .typeError
      | _ => ubE .typeError
  | _ => none

/-- Allocates and exposes `ud : Ref I32`, registers synchronous `"cb::inc_userdata"`
    with `ExpRel`-aware `argShape`, calls `ext "c_foreach_ud" [.loc ud]`, then reads `ud`. -/
def userdataCallbackProg : Expr :=
  (allocE (Codec.encode (⟨0#32⟩ : Aeneas.Std.I32))).bind fun vud =>
    match vud with
    | .loc ud =>
      (exposeE ud (predShape (Codec.Matches Aeneas.Std.I32))).bind fun _ =>
        (registerCbE "cb::inc_userdata" []
          (fun expRel args => args = [.loc ud] ∧ Codec.retOk (Ref Aeneas.Std.I32) expRel (.loc ud))
          (fun _ _ => True) false).bind fun _ =>
          (extE "c_foreach_ud" [.loc ud]).bind fun _ =>
            readE ud
    | _ => ubE .typeError

/-- Iris proof: `∃ v0, ⌜Codec.Matches I32 v0⌝ ∗ exAcc ud (.own 1) v0` is handed through `P`;
    inside the callback, `exposedSubOracle expRel` decodes `userdata` while `wp_write_exposed`
    updates the snapshot to `n + 1` (checking exposure closure). -/
theorem userdataCallback_wp {hlc : HasLC} {GF : BundledGFunctors} [PionGS hlc GF]
    (hExt : userdataCbCodeTable.Extends (PionGS.ct (hlc := hlc) (GF := GF))) (t0 : Trace) :
    (traceIs t0 ∗ noCallbacks : IProp GF) ⊢
      WP userdataCallbackProg @ Stuckness.NotStuck ; ⊤ {{ v, ⌜Codec.Matches Aeneas.Std.I32 v⌝ }} := by
  have hInc : PionGS.ct (hlc := hlc) (GF := GF) "cb::inc_userdata" =
      some (fun _env cbArgs => match cbArgs with
        | [.loc ud] => (readE ud).bind fun v =>
            match Codec.decode (α := Aeneas.Std.I32) v with
            | some n => writeE ud (Codec.encode (⟨n.bv + 1#32⟩ : Aeneas.Std.I32))
            | none => ubE .typeError
        | _ => ubE .typeError) :=
    hExt "cb::inc_userdata" _ rfl
  have hsat : ExtRetSatisfiable [] (fun _ _ => True) (fun l => l ∈ LendPre.unexposedLocs []) :=
    extRetSatisfiable_const (by simp) (fun _ hm => by cases hm) ⟨.unit, fun _ => trivial, rfl⟩
  iintro ⟨Htr, Hnocb⟩
  unfold userdataCallbackProg
  iapply wp_bind (K := fun e : Expr => e.bind fun vud =>
    match vud with
    | .loc ud =>
      (exposeE ud (predShape (Codec.Matches Aeneas.Std.I32))).bind fun _ =>
        (registerCbE "cb::inc_userdata" []
          (fun expRel args => args = [.loc ud] ∧ Codec.retOk (Ref Aeneas.Std.I32) expRel (.loc ud))
          (fun _ _ => True) false).bind fun _ =>
          (extE "c_foreach_ud" [.loc ud]).bind fun _ =>
            readE ud
    | _ => ubE .typeError)
  iapply wp_alloc (Codec.encode (⟨0#32⟩ : Aeneas.Std.I32))
  iintro !> %ud Hud
  isimp only [ofVal_bind]
  iapply wp_bind (K := fun e : Expr => e.bind fun _ =>
    (registerCbE "cb::inc_userdata" []
      (fun expRel args => args = [.loc ud] ∧ Codec.retOk (Ref Aeneas.Std.I32) expRel (.loc ud))
      (fun _ _ => True) false).bind fun _ =>
      (extE "c_foreach_ud" [.loc ud]).bind fun _ =>
        readE ud)
  iapply wp_expose ud (Codec.encode (⟨0#32⟩ : Aeneas.Std.I32)) (predShape (Codec.Matches Aeneas.Std.I32))
  isplitl [Hud]; · inext; iexact Hud
  isplitr; · ipureintro; exact predShape_isPreorder _
  isplitr
  · have hlocs : ((Codec.encode (⟨0#32⟩ : Aeneas.Std.I32)).locs).filter (fun l' => !(l' == ud)) = [] := rfl
    isimp only [hlocs]
    iapply allExposed_nil; itrivial
  iintro !> #HudExp HudAcc
  isimp only [ofVal_bind]
  let P : IProp GF := iprop(∃ v0, ⌜Codec.Matches Aeneas.Std.I32 v0⌝ ∗ exAcc ud (.own 1) v0)
  imod cbRegistry_alloc userdataCbN P $$ Hnocb with #Hreg
  iapply wp_bind (K := fun e : Expr => e.bind fun _ =>
    (extE "c_foreach_ud" [.loc ud]).bind fun _ => readE ud)
  iapply wp_registerCb userdataCbN P "cb::inc_userdata" []
    (fun expRel args => args = [.loc ud] ∧ Codec.retOk (Ref Aeneas.Std.I32) expRel (.loc ud))
    (fun _ _ => True) _ hInc
  iframe Hreg
  isplitr
  · iintro !> %cbArgs %expRel %harg #Horacle _ HaccP
    obtain ⟨rfl, l', hl', hexpRel⟩ := harg
    cases hl'
    icases HaccP with ⟨%v0, %hv0, Hacc⟩
    isimp only [exposedSubOracle] at Horacle
    icases Horacle $$ %ud %(Codec.Matches Aeneas.Std.I32) %hexpRel with ⟨%sh', %v_snap, %⟨_, _⟩, #HudSub⟩
    ihave %hshEq : ⌜predShape (Codec.Matches Aeneas.Std.I32) = sh'⌝ $$ [HudExp HudSub]
    · iapply exposed_agree ud (predShape (Codec.Matches Aeneas.Std.I32)) sh'
      iframe HudExp HudSub
    subst hshEq
    iapply wp_bind (K := fun e : Expr => e.bind fun v =>
      match Codec.decode (α := Aeneas.Std.I32) v with
      | some n => writeE ud (Codec.encode (⟨n.bv + 1#32⟩ : Aeneas.Std.I32))
      | none => ubE .typeError)
    iapply wp_read_exposed ud (.own 1) v0 (predShape (Codec.Matches Aeneas.Std.I32))
    iframe HudExp
    isplitl [Hacc]; · inext; iexact Hacc
    iintro !> %v %hshv _ Hacc
    isimp only [ofVal_bind]
    obtain ⟨n, hdec⟩ := Codec.decode_of_matches (predShape_apply hv0 hshv)
    rw [hdec]
    iapply wp_write_exposed ud v0 (Codec.encode (⟨n.bv + 1#32⟩ : Aeneas.Std.I32))
    isplitl [Hacc]; · inext; iexact Hacc
    isplitr
    · have hlocs : (Codec.encode (⟨n.bv + 1#32⟩ : Aeneas.Std.I32)).locs = [] := rfl
      isimp only [hlocs]
      iapply allExposed_nil; itrivial
    iintro !> Hacc'
    isplitl [Hacc']
    · iexists (Codec.encode (⟨n.bv + 1#32⟩ : Aeneas.Std.I32))
      isplitr; · ipureintro; exact Codec.matches_encode (⟨n.bv + 1#32⟩ : Aeneas.Std.I32)
      iexact Hacc'
    iapply cbRetPost_const (fun _ => trivial)
    isimp only [Val.locs_unit]; iapply allExposed_nil; itrivial
  · iintro !>
    isimp only [ofVal_bind]
    iapply wp_bind (K := fun e : Expr => e.bind fun _ => readE ud)
    have hext := fun Φ => wp_ext_cb_fupd (hlc := hlc) (GF := GF) (s := .NotStuck) (Φ := Φ)
      userdataCbN P "c_foreach_ud" [.loc ud] (fun _ _ => True) [] ⊤ ⊤ (by simp) hsat
    simp only [List.map_nil, LendPre.unexposedVals, List.filterMap_nil] at hext
    iapply hext
    iframe Hreg
    isplitl [HudAcc]
    · iexists (Codec.encode (⟨0#32⟩ : Aeneas.Std.I32))
      isplitr; · ipureintro; exact Codec.matches_encode (⟨0#32⟩ : Aeneas.Std.I32)
      iexact HudAcc
    isplitr
    · have hfilt : (Val.locsList [.loc ud]).filter (fun l => !(l ∈ ([] : List Loc))) = [ud] := rfl
      isimp only [hfilt]
      unfold allExposed
      iapply BigSepL.bigSepL_cons.mpr
      isplitr
      · iexists (predShape (Codec.Matches Aeneas.Std.I32)); iexact HudExp
      · iapply BigSepL.bigSepL_nil.mpr; itrivial
    isplitr; · iapply BigSepL.bigSepL_nil.mpr; itrivial
    · imodintro
      iexists t0
      isplitl [Htr]; · inext; iexact Htr
      iintro Htr1
      imodintro; imodintro
      iexists (t0 ++ [.call (nextCallId t0) "c_foreach_ud" [.loc ud] []])
      isplitl [Htr1]; · inext; iexact Htr1
      iintro %_ %_ %_ %_ %_ _ _ _ _ _ _ _ HaccFinalP _
      imodintro
      isimp only [ofVal_bind]
      icases HaccFinalP with ⟨%vFinal0, %hvFinal0, HaccFinal⟩
      iapply wp_read_exposed ud (.own 1) vFinal0 (predShape (Codec.Matches Aeneas.Std.I32))
      iframe HudExp
      isplitl [HaccFinal]; · inext; iexact HaccFinal
      iintro !> %vFinal %hshFinal _ _
      ipureintro; exact predShape_apply hvFinal0 hshFinal

/-- Iris-free adequacy for `userdataCallbackProg` (`NotStuck`). -/
theorem userdataCallback_adequate (ct : CodeTable) (hExt : userdataCbCodeTable.Extends ct) :
    adequate .NotStuck userdataCallbackProg ⟨∅, [], [], ct, 0⟩
      (fun v _ => Codec.Matches Aeneas.Std.I32 v) :=
  pion_adequate (GF := PionS) userdataCallbackProg [] ct (Codec.Matches Aeneas.Std.I32)
    fun hct => userdataCallback_wp (hct.symm ▸ hExt) []

/-! ## 7. Mini append-only log (`write` → `fsync` → `send`) -/

private theorem byteList_locs_nil (bs : List Aeneas.Std.U8) : (Codec.encode bs).locs = [] := by
  change Val.locsList (bs.map Codec.encode) = []
  induction bs with
  | nil => rfl
  | cons b tl ih =>
    simp only [List.map_cons, Val.locsList_cons]
    exact ih

/-- Mini append-only log handler: allocates a request buffer holding `req`, lends it
    `.readOnly` to `"write"` (which returns the number of bytes written as `U64`),
    checks that the full `req.length` bytes were written (otherwise stops immediately),
    calls `"fsync"`, and only if `"fsync"` returns `true` lends the same buffer
    `.readOnly` to `"send"`. -/
def appendLogProg (req : List Aeneas.Std.U8) : Expr :=
  (allocE (Codec.encode req)).bind fun vbuf =>
    match vbuf with
    | .loc buf =>
      let spec : LendSpec := ⟨buf, .readOnly, Codec.Matches (List Aeneas.Std.U8)⟩
      (extE "write" [.loc buf] (Codec.retOk Aeneas.Std.U64) [spec]).bind fun vwritten =>
        match Codec.decode (α := Aeneas.Std.U64) vwritten with
        | some n =>
          if n.bv.toNat == req.length then
            (extE "fsync" [] (Codec.retOk Bool) []).bind fun vok =>
              match Codec.decode (α := Bool) vok with
              | some true => extE "send" [.loc buf] (fun _ _ => True) [spec]
              | some false => ITree.ret .unit
              | none => ubE .typeError
          else
            ITree.ret .unit
        | none => ubE .typeError
    | _ => ubE .typeError

/-- Every-step durability invariant: whenever `"send"` appears at index `k` in the
    trace with lent content `lentS`, an earlier `"write"` at index `i` wrote the exact
    same lent content `lentS = [Codec.encode bs]`, the same `cidW` returned a byte
    count `n` equal to `bs.length` at index `iRet`, followed by `"fsync"` at `j1`
    returning `true` at `j2` (`i < iRet < j1 < j2 < k`). -/
def AppendLogTraceOk (t : Trace) : Prop :=
  ∀ (k : Nat) (cidS : CallId) (argsS lentS : List Val),
    t[k]? = some (.call cidS "send" argsS lentS) →
    ∃ (i iRet j1 j2 : Nat) (cidW cidF : CallId) (argsW argsF lentWOut lentF : List Val)
      (n : Aeneas.Std.U64) (bs : List Aeneas.Std.U8),
      i < iRet ∧ iRet < j1 ∧ j1 < j2 ∧ j2 < k ∧
      lentS = [Codec.encode bs] ∧
      n.bv.toNat = bs.length ∧
      t[i]? = some (.call cidW "write" argsW lentS) ∧
      t[iRet]? = some (.ret cidW (Codec.encode n) lentWOut) ∧
      t[j1]? = some (.call cidF "fsync" argsF []) ∧
      t[j2]? = some (.ret cidF (.bool true) lentF)

private theorem appendLogTraceOk_append_non_send {t : Trace} {ev : TraceEvent}
    (hok : AppendLogTraceOk t)
    (hne : ∀ cid args lent, ev ≠ .call cid "send" args lent) :
    AppendLogTraceOk (t ++ [ev]) := by
  intro k cidS argsS lentS hk
  by_cases hlt : k < t.length
  · rw [List.getElem?_append_left hlt] at hk
    obtain ⟨i, iRet, j1, j2, cidW, cidF, argsW, argsF, lentWOut, lentF, n, bs,
      h0, h1, h2, h3, hlent, hlenEq, hi, hiRet, hj1, hj2⟩ :=
      hok k cidS argsS lentS hk
    refine ⟨i, iRet, j1, j2, cidW, cidF, argsW, argsF, lentWOut, lentF, n, bs,
      h0, h1, h2, h3, hlent, hlenEq, ?_, ?_, ?_, ?_⟩
    · rw [List.getElem?_append_left (by omega)]; exact hi
    · rw [List.getElem?_append_left (by omega)]; exact hiRet
    · rw [List.getElem?_append_left (by omega)]; exact hj1
    · rw [List.getElem?_append_left (by omega)]; exact hj2
  · rw [List.getElem?_append_right (by omega)] at hk
    have hk0 : k - t.length = 0 := by
      cases hsub : k - t.length with
      | zero => rfl
      | succ m => rw [hsub] at hk; simp at hk
    rw [hk0] at hk
    simp at hk
    exact (hne cidS argsS lentS hk).elim

private theorem appendLogTraceOk_append_send {t : Trace} {cidS : CallId} {argsS : List Val}
    {req : List Aeneas.Std.U8}
    (hok : AppendLogTraceOk t)
    {iRet j1 j2 : Nat} {argsW lentWOut : List Val} {n : Aeneas.Std.U64}
    (h0r : 0 < iRet) (hr1 : iRet < j1) (h12 : j1 < j2) (h2len : j2 < t.length)
    (hnLen : n.bv.toNat = req.length)
    (hW : t[0]? = some (.call 0 "write" argsW [Codec.encode req]))
    (hWRet : t[iRet]? = some (.ret 0 (Codec.encode n) lentWOut))
    (hF1 : t[j1]? = some (.call 1 "fsync" [] []))
    (hF2 : t[j2]? = some (.ret 1 (.bool true) [])) :
    AppendLogTraceOk (t ++ [.call cidS "send" argsS [Codec.encode req]]) := by
  intro k cidS' argsS' lentS' hk
  by_cases hlt : k < t.length
  · rw [List.getElem?_append_left hlt] at hk
    obtain ⟨i, aR, a1, a2, cidW, cidF, aW, aF, lWO, lF, n', bs',
      h0, h1, h2, h3, hlent, hlenEq, hi, hiR, hj1, hj2⟩ :=
      hok k cidS' argsS' lentS' hk
    refine ⟨i, aR, a1, a2, cidW, cidF, aW, aF, lWO, lF, n', bs',
      h0, h1, h2, h3, hlent, hlenEq, ?_, ?_, ?_, ?_⟩
    · rw [List.getElem?_append_left (by omega)]; exact hi
    · rw [List.getElem?_append_left (by omega)]; exact hiR
    · rw [List.getElem?_append_left (by omega)]; exact hj1
    · rw [List.getElem?_append_left (by omega)]; exact hj2
  · rw [List.getElem?_append_right (by omega)] at hk
    have hkeq : k = t.length := by
      cases hsub : k - t.length with
      | zero => omega
      | succ m => rw [hsub] at hk; simp at hk
    subst hkeq
    simp at hk
    obtain ⟨_, _, rfl⟩ := hk
    refine ⟨0, iRet, j1, j2, 0, 1, argsW, [], lentWOut, [], n, req,
      h0r, hr1, h12, h2len, rfl, hnLen, ?_, ?_, ?_, ?_⟩
    · rw [List.getElem?_append_left (by omega)]; exact hW
    · rw [List.getElem?_append_left (by omega)]; exact hWRet
    · rw [List.getElem?_append_left (by omega)]; exact hF1
    · rw [List.getElem?_append_left (by omega)]; exact hF2

private theorem nextCallId_append_ret0 {t : Trace} {ret : Val} {lentOut : List Val}
    (h : nextCallId t = 1) :
    nextCallId (t ++ [.ret 0 ret lentOut]) = 1 := by
  unfold nextCallId at h ⊢
  rw [List.foldl_append, h]
  simp [TraceEvent.callId?]

def appendLogN : Namespace := ndot nroot "append_log_trace"

/-- 5-phase ghost payload for `appendLogN` (reuses `token_alloc`, zero new ghost state):
    - `γ0`: initial empty trace `t = []`
    - `γ1`: `"write"` started at index `0` with `[Codec.encode req]` and `nextCallId t = 1`
    - `γ1r`: `"write"` (`cid = 0`) returned full length `n.bv.toNat = req.length` at `iRet > 0`
    - `γ2`: `"fsync"` started with `cid = 1` at `j1 > iRet > 0`
    - `γ3`: `"fsync"` returned `true` at `j2 > j1 > iRet > 0` (authorizing `"send"`) -/
def appendLogPayload {hlc : HasLC} {GF : BundledGFunctors} [PionGS hlc GF]
    (req : List Aeneas.Std.U8) (γ0 γ1 γ1r γ2 γ3 : GName) (t : Trace) : IProp GF := iprop%
  (token γ0 ∗ ⌜t = []⌝) ∨
  (token γ1 ∗ ⌜0 < t.length ∧ nextCallId t = 1 ∧
      ∃ argsW, t[0]? = some (.call 0 "write" argsW [Codec.encode req])⌝) ∨
  (token γ1r ∗ ⌜∃ iRet argsW lentWOut, ∃ n : Aeneas.Std.U64,
      0 < iRet ∧ iRet < t.length ∧ nextCallId t = 1 ∧ n.bv.toNat = req.length ∧
      t[0]? = some (.call 0 "write" argsW [Codec.encode req]) ∧
      t[iRet]? = some (.ret 0 (Codec.encode n) lentWOut)⌝) ∨
  (token γ2 ∗ ⌜∃ iRet j1 argsW lentWOut, ∃ n : Aeneas.Std.U64,
      0 < iRet ∧ iRet < j1 ∧ j1 < t.length ∧ n.bv.toNat = req.length ∧
      t[0]? = some (.call 0 "write" argsW [Codec.encode req]) ∧
      t[iRet]? = some (.ret 0 (Codec.encode n) lentWOut) ∧
      t[j1]? = some (.call 1 "fsync" [] [])⌝) ∨
  (token γ3 ∗ ⌜∃ iRet j1 j2 argsW lentWOut, ∃ n : Aeneas.Std.U64,
      0 < iRet ∧ iRet < j1 ∧ j1 < j2 ∧ j2 < t.length ∧ n.bv.toNat = req.length ∧
      t[0]? = some (.call 0 "write" argsW [Codec.encode req]) ∧
      t[iRet]? = some (.ret 0 (Codec.encode n) lentWOut) ∧
      t[j1]? = some (.call 1 "fsync" [] []) ∧
      t[j2]? = some (.ret 1 (.bool true) [])⌝)

/-- Iris verification of `appendLogProg`: opens `inv appendLogN` around every atomic
    `extStart` and `extRet`, establishing `AppendLogTraceOk` at every intermediate state
    (including checking that `"write"` returned full `req.length` before `"fsync"`). -/
theorem appendLog_trace_wp {hlc : HasLC} {GF : BundledGFunctors} [PionGS hlc GF]
    (req : List Aeneas.Std.U8) :
    (traceIs [] ∗ noCallbacks : IProp GF) ⊢
      |={⊤}=>
        ∃ (N : Namespace) (R : Trace → IProp GF),
          inv N (iprop(∃ t : Trace, traceIs t ∗ ⌜AppendLogTraceOk t⌝ ∗ R t)) ∗
          WP (appendLogProg req) @ Stuckness.NotStuck ; ⊤ {{ _v, True }} := by
  have hsatFsync : ∀ unexp, ExtRetSatisfiable [] (Codec.retOk Bool) unexp := fun _ =>
    extRetSatisfiable_const (by simp) (fun _ hm => by cases hm) ⟨.bool true, fun _ => rfl, rfl⟩
  iintro ⟨Htr, Hnocb⟩
  imod token_alloc with ⟨%γ0, Hγ0⟩
  imod token_alloc with ⟨%γ1, Hγ1⟩
  imod token_alloc with ⟨%γ1r, Hγ1r⟩
  imod token_alloc with ⟨%γ2, Hγ2⟩
  imod token_alloc with ⟨%γ3, Hγ3⟩
  let R : Trace → IProp GF := appendLogPayload req γ0 γ1 γ1r γ2 γ3
  imod inv_alloc appendLogN ⊤
      (iprop(∃ t : Trace, traceIs t ∗ ⌜AppendLogTraceOk t⌝ ∗ R t))
      $$ [Htr Hγ0] with #HtrInv
  · inext
    iexists []
    iframe Htr
    isplitr; · ipureintro; intro k _ _ _ hk; simp at hk
    unfold R appendLogPayload; ileft; iframe Hγ0; ipureintro; rfl
  imodintro
  iexists appendLogN, R
  isplitr; · iexact HtrInv
  unfold appendLogProg
  iapply wp_bind (K := fun e : Expr => e.bind fun vbuf =>
    match vbuf with
    | .loc buf =>
      let spec : LendSpec := ⟨buf, .readOnly, Codec.Matches (List Aeneas.Std.U8)⟩
      (extE "write" [.loc buf] (Codec.retOk Aeneas.Std.U64) [spec]).bind fun vwritten =>
        match Codec.decode (α := Aeneas.Std.U64) vwritten with
        | some n =>
          if n.bv.toNat == req.length then
            (extE "fsync" [] (Codec.retOk Bool) []).bind fun vok =>
              match Codec.decode (α := Bool) vok with
              | some true => extE "send" [.loc buf] (fun _ _ => True) [spec]
              | some false => ITree.ret .unit
              | none => ubE .typeError
          else
            ITree.ret .unit
        | none => ubE .typeError
    | _ => ubE .typeError)
  iapply wp_alloc (Codec.encode req)
  iintro !> %buf Hbuf
  isimp only [ofVal_bind]
  let spec : LendSpec := ⟨buf, .readOnly, Codec.Matches (List Aeneas.Std.U8)⟩
  have hsatWrite : ∀ unexp, ExtRetSatisfiable [spec] (Codec.retOk Aeneas.Std.U64) unexp := fun _ =>
    extRetSatisfiable_const (by simp [spec])
      (fun s hs hm => by simp only [List.mem_singleton] at hs; subst hs; cases hm)
      ⟨Codec.encode (⟨0#64⟩ : Aeneas.Std.U64), fun _ => rfl, rfl⟩
  have hsatSend : ∀ unexp, ExtRetSatisfiable [spec] (fun _ _ => True) unexp := fun _ =>
    extRetSatisfiable_const (by simp [spec])
      (fun s hs hm => by simp only [List.mem_singleton] at hs; subst hs; cases hm)
      ⟨.unit, fun _ => trivial, rfl⟩
  -- Step 1: `write` (lending `buf` `.readOnly`, returning written byte count `U64`)
  iapply wp_bind (K := fun e : Expr => e.bind fun vwritten =>
    match Codec.decode (α := Aeneas.Std.U64) vwritten with
    | some n =>
      if n.bv.toNat == req.length then
        (extE "fsync" [] (Codec.retOk Bool) []).bind fun vok =>
          match Codec.decode (α := Bool) vok with
          | some true => extE "send" [.loc buf] (fun _ _ => True) [spec]
          | some false => ITree.ret .unit
          | none => ubE .typeError
      else
        ITree.ret .unit
    | none => ubE .typeError)
  isimp only [extE_def "write"]
  iapply wp_extStart_fupd_one "write" [.loc buf] buf .readOnly (Codec.Matches (List Aeneas.Std.U8)) (.own 1) (Codec.encode req) _ ⊤ (⊤ \ ↑appendLogN)
  isplitr
  · have hfilt : (Val.locsList [.loc buf]).filter (fun l => !(l ∈ [buf])) = [] := by
      simp [Val.locsList, Val.locs]
    isimp only [hfilt]; iapply allExposed_nil; itrivial
  isplitl [Hbuf]
  · isimp only [lendPreRes, lendPreLocsExposed]
    iframe Hbuf
    rw [byteList_locs_nil]; simp only [List.filter_nil]
    iapply allExposed_nil; itrivial
  · imod inv_acc (E := ⊤) CoPset.subseteq_top $$ HtrInv with ⟨G0, Hclose0⟩
    icases G0 with ⟨%t0, >Htr0, >%hOk0, Hph0⟩
    isimp only [R, appendLogPayload] at Hph0
    icases Hph0 with (⟨>H0, >%ht0⟩ | ⟨>H1, _⟩ | ⟨>H1r, _⟩ | ⟨>H2, _⟩ | ⟨>H3, _⟩)
    · subst ht0
      imodintro
      iexists []
      isplitl [Htr0]; · inext; iexact Htr0
      iintro !> %lrcptsW %hmatchW Htr0' HlrcptsW
      have hcid0 : nextCallId [] = 0 := rfl
      isimp only [hcid0] at Htr0'
      rw [hcid0]
      imod Hclose0 $$ [Htr0' Hγ1] with _
      · inext
        iexists [.call 0 "write" [.loc buf] [Codec.encode req]]
        isplitl [Htr0']; · isimp only [List.nil_append] at Htr0'; iexact Htr0'
        isplitr
        · ipureintro
          exact appendLogTraceOk_append_non_send hOk0 (fun _ _ _ h => by simp at h)
        · unfold R appendLogPayload; iright; ileft; iframe Hγ1
          ipureintro
          refine ⟨by simp, rfl, [.loc buf], rfl⟩
      imodintro
      iapply wp_bind (K := fun e : Expr => e.bind fun _ => extRetE 0 [spec] (Codec.retOk Aeneas.Std.U64))
      iapply twp.to_wp
      iapply twp_extWait_no_cb
      isplitl [Hnocb]; · iexact Hnocb
      iintro Hnocb
      isimp only [ofVal_bind]
      iapply wp_atomic (E1 := ⊤) (E2 := ⊤ \ ↑appendLogN)
      imod inv_acc (E := ⊤) CoPset.subseteq_top $$ HtrInv with ⟨G1, Hclose1⟩
      icases G1 with ⟨%t1, >Htr1, >%hOk1, Hph1⟩
      isimp only [R, appendLogPayload] at Hph1
      icases Hph1 with (⟨>H0', _⟩ | ⟨>H1, >%⟨hlen1, hcid1, argsW1, hW1⟩⟩ | ⟨>H1r', _⟩ | ⟨>H2', _⟩ | ⟨>H3', _⟩)
      · icombine H0 H0' gives %⟨⟩
      · imodintro
        iapply wp_extRet 0 [spec] lrcptsW (Codec.retOk Aeneas.Std.U64) t1 (by simp [spec]) hmatchW.toSpecs (hsatWrite _)
        isplitl [Htr1]; · inext; iexact Htr1
        isplitl [HlrcptsW]; · iexact HlrcptsW
        iintro !> %retW %lentOutW %_ %_ %hlenW %hretW _ _ _ HpostW Htr1'
        obtain ⟨nW, hdecW⟩ := Codec.decode_of_retOk hretW
        have hretW_eq : retW = Codec.encode nW := by
          cases retW with
          | bits w bv =>
            by_cases hw : w = 64
            · subst hw; simp [Codec.decode] at hdecW; subst hdecW; rfl
            · simp [Codec.decode, hw] at hdecW
          | _ => simp [Codec.decode] at hdecW
        subst hretW_eq
        by_cases hfull : nW.bv.toNat = req.length
        · -- Full write: advance to `γ1r`, check `fsync` next
          imod Hclose1 $$ [Htr1' Hγ1r] with _
          · inext
            iexists (t1 ++ [.ret 0 (Codec.encode nW) lentOutW])
            iframe Htr1'
            isplitr
            · ipureintro
              exact appendLogTraceOk_append_non_send hOk1 (fun _ _ _ h => by cases h)
            · unfold R appendLogPayload; iright; iright; ileft; iframe Hγ1r
              ipureintro
              refine ⟨t1.length, argsW1, lentOutW, nW, hlen1, by simp,
                nextCallId_append_ret0 hcid1, hfull, ?_, ?_⟩
              · rw [List.getElem?_append_left hlen1]; exact hW1
              · rw [List.getElem?_append_right (Nat.le_refl _)]; simp
          imodintro
          rw [hdecW]; dsimp only
          rw [beq_iff_eq.mpr hfull]
          simp only [↓reduceIte]
          -- Recover exact `buf ↦ Codec.encode req` from `HpostW` via `LendReceiptsMatchPre`
          cases hmatchW with
          | @cons _ rW _ rcptsW' hsrW hnilW =>
            cases hnilW
            cases rW with
            | write _ _ _ => cases hsrW.2.1
            | exposed _ _ => cases hsrW
            | read ridW lW dqW vR =>
              cases lentOutW with
              | nil => simp [List.filter, LendReceiptItem.isUnexposed] at hlenW
              | cons vW tlW =>
                cases tlW with
                | cons _ _ => simp [List.filter, LendReceiptItem.isUnexposed] at hlenW
                | nil =>
                  obtain ⟨hlW, _, hdqW, hvW⟩ := hsrW
                  subst hlW hdqW hvW
                  isimp only [List.filter_cons, LendReceiptItem.isUnexposed, ↓reduceIte, List.filter_nil, List.zip_cons_cons] at HpostW
                  icases BigSepL.bigSepL_cons.mp $$ HpostW with ⟨HpostW0, _⟩
                  isimp only [lendPostResAt] at HpostW0
                  icases HpostW0 with ⟨_, Hbuf⟩
                  -- Step 2: `fsync`
                  iapply wp_bind (K := fun e : Expr => e.bind fun vok =>
                    match Codec.decode (α := Bool) vok with
                    | some true => extE "send" [.loc buf] (fun _ _ => True) [spec]
                    | some false => ITree.ret .unit
                    | none => ubE .typeError)
                  isimp only [extE_def "fsync"]
                  iapply wp_extStart_fupd_nil "fsync" _ ⊤ (⊤ \ ↑appendLogN)
                  isplitr; · isimp only [Val.locsList, List.filter_nil]; iapply allExposed_nil; itrivial
                  isplitr; · iapply BigSepL.bigSepL_nil.mpr; itrivial
                  · imod inv_acc (E := ⊤) CoPset.subseteq_top $$ HtrInv with ⟨G2, Hclose2⟩
                    icases G2 with ⟨%t2, >Htr2, >%hOk2, Hph2⟩
                    isimp only [R, appendLogPayload] at Hph2
                    icases Hph2 with (⟨>H0', _⟩ | ⟨>H1', _⟩ | ⟨>H1r, >%⟨iRet2, argsW2, lentWO2, n2, h0r2, hrlen2, hcid2, hn2, hW2, hWR2⟩⟩ | ⟨>H2', _⟩ | ⟨>H3', _⟩)
                    · icombine H0 H0' gives %⟨⟩
                    · icombine H1 H1' gives %⟨⟩
                    · imodintro
                      iexists t2
                      isplitl [Htr2]; · inext; iexact Htr2
                      iintro !> %lrcptsF %hmatchF Htr2' HlrcptsF
                      isimp only [hcid2] at Htr2'
                      rw [hcid2]
                      imod Hclose2 $$ [Htr2' Hγ2] with _
                      · inext
                        iexists (t2 ++ [.call 1 "fsync" [] []])
                        iframe Htr2'
                        isplitr
                        · ipureintro
                          exact appendLogTraceOk_append_non_send hOk2 (fun _ _ _ h => by simp at h)
                        · unfold R appendLogPayload; iright; iright; iright; ileft; iframe Hγ2
                          ipureintro
                          refine ⟨iRet2, t2.length, argsW2, lentWO2, n2, h0r2, hrlen2, by simp, hn2, ?_, ?_, ?_⟩
                          · rw [List.getElem?_append_left (by omega)]; exact hW2
                          · rw [List.getElem?_append_left hrlen2]; exact hWR2
                          · rw [List.getElem?_append_right (Nat.le_refl _)]; simp
                      imodintro
                      iapply wp_bind (K := fun e : Expr => e.bind fun _ => extRetE 1 [] (Codec.retOk Bool))
                      iapply twp.to_wp
                      iapply twp_extWait_no_cb
                      isplitl [Hnocb]; · iexact Hnocb
                      iintro Hnocb
                      isimp only [ofVal_bind]
                      iapply wp_atomic (E1 := ⊤) (E2 := ⊤ \ ↑appendLogN)
                      imod inv_acc (E := ⊤) CoPset.subseteq_top $$ HtrInv with ⟨G3, Hclose3⟩
                      icases G3 with ⟨%t3, >Htr3, >%hOk3, Hph3⟩
                      isimp only [R, appendLogPayload] at Hph3
                      icases Hph3 with (⟨>H0', _⟩ | ⟨>H1', _⟩ | ⟨>H1r', _⟩ | ⟨>H2, >%⟨iRet3, j1, argsW3, lentWO3, n3, h0r3, hrj1, hj1len, hn3, hW3, hWR3, hF3⟩⟩ | ⟨>H3', _⟩)
                      · icombine H0 H0' gives %⟨⟩
                      · icombine H1 H1' gives %⟨⟩
                      · icombine H1r H1r' gives %⟨⟩
                      · imodintro
                        iapply wp_extRet 1 [] lrcptsF (Codec.retOk Bool) t3 (by simp) hmatchF.toSpecs (hsatFsync _)
                        isplitl [Htr3]; · inext; iexact Htr3
                        isplitl [HlrcptsF]; · iexact HlrcptsF
                        iintro !> %vok %lentOutF %_ %_ %hlenF %hretF _ _ _ _ Htr3'
                        obtain ⟨okBool, hdecOk⟩ := Codec.decode_of_retOk hretF
                        have hvok_eq : vok = .bool okBool := by
                          cases vok with
                          | bool b => simp [Codec.decode] at hdecOk; subst hdecOk; rfl
                          | _ => simp [Codec.decode] at hdecOk
                        have hlentF_nil : lentOutF = [] := by
                          cases hmatchF
                          exact List.eq_nil_of_length_eq_zero (by simpa [List.filter] using hlenF)
                        subst hvok_eq hlentF_nil
                        cases okBool with
                        | false =>
                          imod Hclose3 $$ [Htr3' H2] with _
                          · inext
                            iexists (t3 ++ [.ret 1 (.bool false) []])
                            iframe Htr3'
                            isplitr
                            · ipureintro
                              exact appendLogTraceOk_append_non_send hOk3 (fun _ _ _ h => by cases h)
                            · unfold R appendLogPayload; iright; iright; iright; ileft; iframe H2
                              ipureintro
                              refine ⟨iRet3, j1, argsW3, lentWO3, n3, h0r3, hrj1, by simp; omega, hn3, ?_, ?_, ?_⟩
                              · rw [List.getElem?_append_left (by omega)]; exact hW3
                              · rw [List.getElem?_append_left (by omega)]; exact hWR3
                              · rw [List.getElem?_append_left hj1len]; exact hF3
                          imodintro
                          rw [hdecOk]
                          iapply wp_value'; itrivial
                        | true =>
                          imod Hclose3 $$ [Htr3' Hγ3] with _
                          · inext
                            iexists (t3 ++ [.ret 1 (.bool true) []])
                            iframe Htr3'
                            isplitr
                            · ipureintro
                              exact appendLogTraceOk_append_non_send hOk3 (fun _ _ _ h => by cases h)
                            · unfold R appendLogPayload; iright; iright; iright; iright; iframe Hγ3
                              ipureintro
                              refine ⟨iRet3, j1, t3.length, argsW3, lentWO3, n3, h0r3, hrj1, hj1len, by simp, hn3, ?_, ?_, ?_, ?_⟩
                              · rw [List.getElem?_append_left (by omega)]; exact hW3
                              · rw [List.getElem?_append_left (by omega)]; exact hWR3
                              · rw [List.getElem?_append_left hj1len]; exact hF3
                              · rw [List.getElem?_append_right (Nat.le_refl _)]; simp
                          imodintro
                          rw [hdecOk]
                          -- Step 3: `send` (authorized by `γ3`: prior full `write` + successful `fsync`)
                          isimp only [extE_def "send"]
                          iapply wp_extStart_fupd_one "send" [.loc buf] buf .readOnly (Codec.Matches (List Aeneas.Std.U8)) (.own 1) (Codec.encode req) _ ⊤ (⊤ \ ↑appendLogN)
                          isplitr
                          · have hfilt : (Val.locsList [.loc buf]).filter (fun l => !(l ∈ [buf])) = [] := by
                              simp [Val.locsList, Val.locs]
                            isimp only [hfilt]; iapply allExposed_nil; itrivial
                          isplitl [Hbuf]
                          · isimp only [lendPreRes, lendPreLocsExposed]
                            iframe Hbuf
                            rw [byteList_locs_nil]; simp only [List.filter_nil]
                            iapply allExposed_nil; itrivial
                          · imod inv_acc (E := ⊤) CoPset.subseteq_top $$ HtrInv with ⟨G4, Hclose4⟩
                            icases G4 with ⟨%t4, >Htr4, >%hOk4, Hph4⟩
                            isimp only [R, appendLogPayload] at Hph4
                            icases Hph4 with (⟨>H0', _⟩ | ⟨>H1', _⟩ | ⟨>H1r', _⟩ | ⟨>H2', _⟩ | ⟨>H3, >%⟨iRet4, j1', j2', argsW4, lentWO4, n4, h0r4, hr1', h12', h2len', hn4, hW4, hWR4, hF1', hF2'⟩⟩)
                            · icombine H0 H0' gives %⟨⟩
                            · icombine H1 H1' gives %⟨⟩
                            · icombine H1r H1r' gives %⟨⟩
                            · icombine H2 H2' gives %⟨⟩
                            · imodintro
                              iexists t4
                              isplitl [Htr4]; · inext; iexact Htr4
                              iintro !> %lrcptsS %hmatchS Htr4' HlrcptsS
                              imod Hclose4 $$ [Htr4' H3] with _
                              · inext
                                iexists (t4 ++ [.call (nextCallId t4) "send" [.loc buf] [Codec.encode req]])
                                iframe Htr4'
                                isplitr
                                · ipureintro
                                  exact appendLogTraceOk_append_send hOk4 h0r4 hr1' h12' h2len' hn4 hW4 hWR4 hF1' hF2'
                                · unfold R appendLogPayload; iright; iright; iright; iright; iframe H3
                                  ipureintro
                                  refine ⟨iRet4, j1', j2', argsW4, lentWO4, n4, h0r4, hr1', h12', by simp; omega, hn4, ?_, ?_, ?_, ?_⟩
                                  · rw [List.getElem?_append_left (by omega)]; exact hW4
                                  · rw [List.getElem?_append_left (by omega)]; exact hWR4
                                  · rw [List.getElem?_append_left (by omega)]; exact hF1'
                                  · rw [List.getElem?_append_left h2len']; exact hF2'
                              imodintro
                              iapply wp_bind (K := fun e : Expr => e.bind fun _ => extRetE (nextCallId t4) [spec] (fun _ _ => True))
                              iapply twp.to_wp
                              iapply twp_extWait_no_cb
                              isplitl [Hnocb]; · iexact Hnocb
                              iintro _
                              isimp only [ofVal_bind]
                              iapply wp_atomic (E1 := ⊤) (E2 := ⊤ \ ↑appendLogN)
                              imod inv_acc (E := ⊤) CoPset.subseteq_top $$ HtrInv with ⟨G5, Hclose5⟩
                              icases G5 with ⟨%t5, >Htr5, >%hOk5, Hph5⟩
                              isimp only [R, appendLogPayload] at Hph5
                              icases Hph5 with (⟨>H0', _⟩ | ⟨>H1', _⟩ | ⟨>H1r', _⟩ | ⟨>H2', _⟩ | ⟨>H3', >%⟨iRet5, j1'', j2'', argsW5, lentWO5, n5, h0r5, hr1'', h12'', h2len'', hn5, hW5, hWR5, hF1'', hF2''⟩⟩)
                              · icombine H0 H0' gives %⟨⟩
                              · icombine H1 H1' gives %⟨⟩
                              · icombine H1r H1r' gives %⟨⟩
                              · icombine H2 H2' gives %⟨⟩
                              · imodintro
                                iapply wp_extRet (nextCallId t4) [spec] lrcptsS (fun _ _ => True) t5 (by simp [spec]) hmatchS.toSpecs (hsatSend _)
                                isplitl [Htr5]; · inext; iexact Htr5
                                isplitl [HlrcptsS]; · iexact HlrcptsS
                                iintro !> %retS %lentOutS %_ %_ _ _ _ _ _ _ Htr5'
                                imod Hclose5 $$ [Htr5' H3'] with _
                                · inext
                                  iexists (t5 ++ [.ret (nextCallId t4) retS lentOutS])
                                  iframe Htr5'
                                  isplitr
                                  · ipureintro
                                    exact appendLogTraceOk_append_non_send hOk5 (fun _ _ _ h => by cases h)
                                  · unfold R appendLogPayload; iright; iright; iright; iright; iframe H3'
                                    ipureintro
                                    refine ⟨iRet5, j1'', j2'', argsW5, lentWO5, n5, h0r5, hr1'', h12'', by simp; omega, hn5, ?_, ?_, ?_, ?_⟩
                                    · rw [List.getElem?_append_left (by omega)]; exact hW5
                                    · rw [List.getElem?_append_left (by omega)]; exact hWR5
                                    · rw [List.getElem?_append_left (by omega)]; exact hF1''
                                    · rw [List.getElem?_append_left h2len'']; exact hF2''
                                imodintro; itrivial
                      · icombine Hγ3 H3' gives %⟨⟩
                    · icombine Hγ2 H2' gives %⟨⟩
                    · icombine Hγ3 H3' gives %⟨⟩
        · -- Short write / failure: do NOT call `fsync` or `send`, finish immediately
          imod Hclose1 $$ [Htr1' H1] with _
          · inext
            iexists (t1 ++ [.ret 0 (Codec.encode nW) lentOutW])
            iframe Htr1'
            isplitr
            · ipureintro
              exact appendLogTraceOk_append_non_send hOk1 (fun _ _ _ h => by cases h)
            · unfold R appendLogPayload; iright; ileft; iframe H1
              ipureintro
              refine ⟨by simp, nextCallId_append_ret0 hcid1, argsW1, ?_⟩
              rw [List.getElem?_append_left hlen1]; exact hW1
          imodintro
          rw [hdecW]; dsimp only
          rw [beq_false_of_ne hfull]
          simp only [Bool.false_eq_true, ↓reduceIte]
          iapply wp_value'; itrivial
      · icombine Hγ1r H1r' gives %⟨⟩
      · icombine Hγ2 H2' gives %⟨⟩
      · icombine Hγ3 H3' gives %⟨⟩
    · icombine Hγ1 H1 gives %⟨⟩
    · icombine Hγ1r H1r gives %⟨⟩
    · icombine Hγ2 H2 gives %⟨⟩
    · icombine Hγ3 H3 gives %⟨⟩

/-- Iris-free every-step adequacy for `appendLogProg`: at EVERY reachable state,
    no thread is stuck AND every `"send"` in the trace is preceded by a `"write"`
    with the exact same lent buffer content whose return value equals its byte length,
    followed by a successful `"fsync"`. -/
theorem appendLog_trace_adequate (req : List Aeneas.Std.U8) (ct : CodeTable)
    {t2 : List Expr} {σ₂ : PionState}
    (hsteps : ([appendLogProg req], ⟨∅, [], [], ct, 0⟩) -·->ₜₚ* (t2, σ₂)) :
    (∀ e2 ∈ t2, PrimStep.NotStuck (e2, σ₂)) ∧ AppendLogTraceOk σ₂.trace :=
  pion_trace_invariant_adequacy (GF := PionS) (appendLogProg req) [] ct AppendLogTraceOk
    (fun _ => appendLog_trace_wp req) hsteps

/-! ## 8. `#any_thread` concurrent callback re-entry and `extNoRetE` synchronous callback -/

def anyThreadInterleaveCodeTable : CodeTable
  | "anyCb::work" => some fun _ _ => extE "cb_work" []
  | _ => none

def anyThreadInterleaveCb : CallbackEntry :=
  ⟨"anyCb::work", [], (fun _ args => args = []), (fun _ v => v = .unit), true⟩

def anyThreadInterleaveProg : Expr :=
  registerCbE "anyCb::work" [] (fun _ args => args = []) (fun _ v => v = .unit) true

/-- A single `#any_thread` callback registration can be invoked twice concurrently
    while neither invocation has returned, producing two adjacent `.call` events. -/
theorem anyThreadCallback_can_interleave :
    ∃ (t2 : List Expr) (σ₂ : PionState),
      ([anyThreadInterleaveProg], ⟨∅, [], [], anyThreadInterleaveCodeTable, 0⟩) -·->ₜₚ* (t2, σ₂) ∧
      σ₂.trace = [.call 0 "cb_work" [] [], .call 1 "cb_work" [] []] := by
  let σ0 : PionState := ⟨∅, [], [], anyThreadInterleaveCodeTable, 0⟩
  let σ1 : PionState := { σ0 with trace := [.call 0 "cb_work" [] []] }
  let σ2 : PionState := { σ0 with trace := [.call 0 "cb_work" [] [], .call 1 "cb_work" [] []] }
  let eDrv : Expr := extDriverE anyThreadInterleaveCb
  let eCb : Expr := (extAtE 1 "cb_work" []).bind fun ret => checkRetE (fun _ v => v = .unit) ret
  let eCbMid (cid : CallId) : Expr :=
    ((extWaitAtE 1).bind fun _ => extRetE cid [] (fun _ _ => True)).bind
      fun ret => checkRetE (fun _ v => v = .unit) ret
  have hrel0 : ExtHeapRel (∅ : PionMapF Cell) ∅ :=
    ExtHeapRel.refl_of_wellExposed (fun l _ hg _ => by rw [LawfulPartialMap.get?_empty] at hg; cases hg)
  have hstep1 : ([anyThreadInterleaveProg], σ0) -·->ₜₚ ([ITree.ret Val.unit, eDrv], σ0) := by
    refine ⟨[], ?_⟩
    have hprim := PionPrimStep.registerCb_anyThread_step (cb := anyThreadInterleaveCb)
      (body := fun _ _ => extE "cb_work" []) (k := fun _ => ITree.ret Val.unit) (σ := σ0) rfl rfl
    simpa [anyThreadInterleaveProg, registerCbE, anyThreadInterleaveCb, eDrv] using
      Language.Step.atomic hprim [] []
  have hstep2 : ([ITree.ret Val.unit, eDrv], σ0) -·->ₜₚ ([ITree.ret Val.unit, eDrv, eCb], σ0) := by
    refine ⟨[], ?_⟩
    have hprim := PionPrimStep.extCbLoop_call_step (cb := anyThreadInterleaveCb)
      (body := fun _ _ => extE "cb_work" []) (cbArgs := []) (cTid := 1) (hcOdd := rfl)
      (k := PEmpty.elim) (σ := σ0) (h' := ∅) rfl rfl (by intro l hl; cases hl) hrel0
    have hst : ({ σ0 with heap := (∅ : PionMapF Cell) } : PionState) = σ0 := rfl
    rw [hst, bindTid_extE] at hprim
    simpa [eDrv, extDriverE, anyThreadInterleaveCb, eCb] using
      Language.Step.atomic hprim [ITree.ret Val.unit] []
  have hstep3 : ([ITree.ret Val.unit, eDrv, eCb], σ0) -·->ₜₚ
      ([ITree.ret Val.unit, eDrv, eCb, eCb], σ0) := by
    refine ⟨[], ?_⟩
    have hprim := PionPrimStep.extCbLoop_call_step (cb := anyThreadInterleaveCb)
      (body := fun _ _ => extE "cb_work" []) (cbArgs := []) (cTid := 1) (hcOdd := rfl)
      (k := PEmpty.elim) (σ := σ0) (h' := ∅) rfl rfl (by intro l hl; cases hl) hrel0
    have hst : ({ σ0 with heap := (∅ : PionMapF Cell) } : PionState) = σ0 := rfl
    rw [hst, bindTid_extE] at hprim
    simpa [eDrv, extDriverE, anyThreadInterleaveCb, eCb] using
      Language.Step.atomic hprim [ITree.ret Val.unit] [eCb]
  have hstep4 : ([ITree.ret Val.unit, eDrv, eCb, eCb], σ0) -·->ₜₚ
      ([ITree.ret Val.unit, eDrv, eCbMid 0, eCb], σ1) := by
    refine ⟨[], ?_⟩
    have hprim0 : PionPrimStep (extAtE 1 "cb_work" [], σ0) []
        ((extWaitAtE 1).bind fun _ => extRetE 0 [] (fun _ _ => True), σ1, []) := by
      have h := PionPrimStep.extStart_step (fnName := "cb_work") (args := []) (lend := [])
        (k := fun cid => (extWaitAtE 1).bind fun _ => extRetE cid [] (fun _ _ => True))
        (σ := σ0) List.nodup_nil (by intro l hl; cases hl) (by intro s hs; cases hs)
      have hst : ({ σ0 with
          heap := acquireLend σ0.heap []
          trace := σ0.trace ++ [.call (nextCallId σ0.trace) "cb_work" [] (lendVals σ0.heap [])] } : PionState) = σ1 := by
        simp [σ0, σ1, acquireLend, lendVals, nextCallId]
      have hcid : nextCallId σ0.trace = 0 := by simp [σ0, nextCallId]
      rw [hst, hcid] at h
      exact h
    have hprim := Language.Context.primStep_fill
      (K := fun e : Expr => e.bind fun ret => checkRetE (fun _ v => v = .unit) ret) hprim0
    simpa [eCb, eCbMid] using Language.Step.atomic hprim [ITree.ret Val.unit, eDrv] [eCb]
  have hstep5 : ([ITree.ret Val.unit, eDrv, eCbMid 0, eCb], σ1) -·->ₜₚ
      ([ITree.ret Val.unit, eDrv, eCbMid 0, eCbMid 1], σ2) := by
    refine ⟨[], ?_⟩
    have hprim0 : PionPrimStep (extAtE 1 "cb_work" [], σ1) []
        ((extWaitAtE 1).bind fun _ => extRetE 1 [] (fun _ _ => True), σ2, []) := by
      have h := PionPrimStep.extStart_step (fnName := "cb_work") (args := []) (lend := [])
        (k := fun cid => (extWaitAtE 1).bind fun _ => extRetE cid [] (fun _ _ => True))
        (σ := σ1) List.nodup_nil (by intro l hl; cases hl) (by intro s hs; cases hs)
      have hst : ({ σ1 with
          heap := acquireLend σ1.heap []
          trace := σ1.trace ++ [.call (nextCallId σ1.trace) "cb_work" [] (lendVals σ1.heap [])] } : PionState) = σ2 := by
        simp [σ0, σ1, σ2, acquireLend, lendVals, nextCallId, TraceEvent.callId?]
      have hcid : nextCallId σ1.trace = 1 := by simp [σ1, nextCallId, TraceEvent.callId?]
      rw [hst, hcid] at h
      exact h
    have hprim := Language.Context.primStep_fill
      (K := fun e : Expr => e.bind fun ret => checkRetE (fun _ v => v = .unit) ret) hprim0
    simpa [eCb, eCbMid] using Language.Step.atomic hprim [ITree.ret Val.unit, eDrv, eCbMid 0] []
  exact ⟨[ITree.ret Val.unit, eDrv, eCbMid 0, eCbMid 1], σ2,
    (((((FromMathlib.Relation.ReflTransGen.refl).tail hstep1).tail hstep2).tail hstep3).tail hstep4).tail hstep5,
    rfl⟩

def extNoRetCbCodeTable : CodeTable
  | "noRetCb::onExit" => some fun _ _ => extE "on_exit" []
  | _ => none

def extNoRetCbEntry : CallbackEntry :=
  ⟨"noRetCb::onExit", [], (fun _ args => args = []), (fun _ v => v = .unit), false⟩

def extNoRetCbProg : Expr :=
  (registerCbE "noRetCb::onExit" [] (fun _ args => args = []) (fun _ v => v = .unit) false).bind
    fun _ => extNoRetE "exit" []

/-- A non-returning external call (`extNoRetE`) can trigger a synchronous callback
    during its `extWaitE` window before entering `ITree.div`. -/
theorem extNoRet_can_invoke_syncCallback :
    ∃ (σ₂ : PionState),
      ([extNoRetCbProg], ⟨∅, [], [], extNoRetCbCodeTable, 0⟩) -·->ₜₚ* ([ITree.div], σ₂) ∧
      σ₂.trace = [.call 0 "exit" [] [], .call 1 "on_exit" [] [], .ret 1 .unit []] := by
  let σ0 : PionState := ⟨∅, [], [], extNoRetCbCodeTable, 0⟩
  let σ1 : PionState := { σ0 with callbacks := [extNoRetCbEntry] }
  let σ2 : PionState := { σ1 with trace := [.call 0 "exit" [] []] }
  let σ3 : PionState := { σ1 with trace := [.call 0 "exit" [] [], .call 1 "on_exit" [] []] }
  let σ4 : PionState := { σ1 with trace := [.call 0 "exit" [] [], .call 1 "on_exit" [] [], .ret 1 .unit []] }
  let kDiv : Val → Expr := fun _ => ITree.div
  let eWaitDiv : Expr := (extWaitE).bind kDiv
  let kAfterCb : Val → Expr := fun ret =>
    ITree.vis (.checkRet (fun _ v => v = .unit) ret) (fun _ => eWaitDiv)
  have hrel0 : ExtHeapRel (∅ : PionMapF Cell) ∅ :=
    ExtHeapRel.refl_of_wellExposed (fun l _ hg _ => by rw [LawfulPartialMap.get?_empty] at hg; cases hg)
  have hstep1 : ([extNoRetCbProg], σ0) -·->ₜₚ ([extNoRetE "exit" []], σ1) := by
    refine ⟨[], ?_⟩
    have hprim0 : PionPrimStep (registerCbE "noRetCb::onExit" [] (fun _ args => args = []) (fun _ v => v = .unit) false, σ0) []
        (ITree.ret Val.unit, σ1, []) := by
      have h := PionPrimStep.registerCb_sync_step (cb := extNoRetCbEntry)
        (body := fun _ _ => extE "on_exit" []) (k := fun _ => ITree.ret Val.unit) (σ := σ0) rfl rfl
      exact h
    have hprim := Language.Context.primStep_fill (K := fun e : Expr => e.bind fun _ => extNoRetE "exit" []) hprim0
    rw [itree_ret_bind] at hprim
    simpa [extNoRetCbProg] using Language.Step.atomic hprim [] []
  have hstep2 : ([extNoRetE "exit" []], σ1) -·->ₜₚ ([eWaitDiv], σ2) := by
    refine ⟨[], ?_⟩
    have hprim := PionPrimStep.extStart_step (fnName := "exit") (args := []) (lend := [])
      (k := fun _ => eWaitDiv) (σ := σ1)
      List.nodup_nil (by intro l hl; cases hl) (by intro s hs; cases hs)
    simpa [extNoRetE, extNoRetAtE, eWaitDiv, kDiv, σ0, σ1, σ2, acquireLend, lendVals, nextCallId, TraceEvent.callId?] using
      Language.Step.atomic hprim [] []
  have hstep3 : ([eWaitDiv], σ2) -·->ₜₚ ([(extE "on_exit" []).bind kAfterCb], σ2) := by
    refine ⟨[], ?_⟩
    have hprim0 : PionPrimStep (extWaitE, σ2) []
        ((extE "on_exit" []).bind (fun ret =>
          ITree.vis (E := PionE) (.checkRet (fun _ v => v = .unit) ret) (fun _ => extWaitE)), σ2, []) := by
      have h := PionPrimStep.extWait_cb_step (t := 0) (cb := extNoRetCbEntry)
        (body := fun _ _ => extE "on_exit" []) (cbArgs := []) (k := fun _ => ITree.ret Val.unit)
        (σ := σ2) (h' := ∅) (List.mem_cons_self ..) rfl rfl (by intro l hl; cases hl) hrel0
      have hst : ({ σ2 with heap := (∅ : PionMapF Cell) } : PionState) = σ2 := rfl
      rw [hst, bindTid_zero] at h
      exact h
    have hprim := Language.Context.primStep_fill (K := fun e : Expr => e.bind kDiv) hprim0
    have hrew : ((extE "on_exit" []).bind fun ret =>
        ITree.vis (E := PionE) (.checkRet (fun _ v => v = .unit) ret) (fun _ => extWaitE)).bind kDiv =
        (extE "on_exit" []).bind kAfterCb := by
      rw [itree_bind_assoc]
      congr 1; funext ret
      rw [itree_vis_bind]
    rw [hrew] at hprim
    simpa [eWaitDiv] using Language.Step.atomic hprim [] []
  have hstep4 : ([(extE "on_exit" []).bind kAfterCb], σ2) -·->ₜₚ
      ([((extWaitE).bind fun _ => extRetE 1 [] (fun _ _ => True)).bind kAfterCb], σ3) := by
    refine ⟨[], ?_⟩
    have hprim0 : PionPrimStep (extE "on_exit" [], σ2) []
        ((extWaitE).bind fun _ => extRetE 1 [] (fun _ _ => True), σ3, []) := by
      have h := PionPrimStep.extStart_step (fnName := "on_exit") (args := []) (lend := [])
        (k := fun cid => (extWaitE).bind fun _ => extRetE cid [] (fun _ _ => True))
        (σ := σ2) List.nodup_nil (by intro l hl; cases hl) (by intro s hs; cases hs)
      have hst : ({ σ2 with
          heap := acquireLend σ2.heap []
          trace := σ2.trace ++ [.call (nextCallId σ2.trace) "on_exit" [] (lendVals σ2.heap [])] } : PionState) = σ3 := by
        simp [σ0, σ1, σ2, σ3, acquireLend, lendVals, nextCallId, TraceEvent.callId?]
      have hcid : nextCallId σ2.trace = 1 := by simp [σ2, nextCallId, TraceEvent.callId?]
      rw [hst, hcid] at h
      exact h
    have hprim := Language.Context.primStep_fill (K := fun e : Expr => e.bind kAfterCb) hprim0
    simpa [extE, extAtE] using Language.Step.atomic hprim [] []
  have hstep5 : ([((extWaitE).bind fun _ => extRetE 1 [] (fun _ _ => True)).bind kAfterCb], σ3) -·->ₜₚ
      ([(extRetE 1 [] (fun _ _ => True)).bind kAfterCb], σ3) := by
    refine ⟨[], ?_⟩
    have hprim0 := PionPrimStep.extWait_done_step (t := 0) (k := fun _ => ITree.ret Val.unit) (σ := σ3)
    have hprim1 := Language.Context.primStep_fill
      (K := fun e : Expr => e.bind fun _ => extRetE 1 [] (fun _ _ => True)) hprim0
    rw [itree_ret_bind] at hprim1
    have hprim := Language.Context.primStep_fill (K := fun e : Expr => e.bind kAfterCb) hprim1
    simpa [extWaitE, extWaitAtE] using Language.Step.atomic hprim [] []
  have hstep6 : ([(extRetE 1 [] (fun _ _ => True)).bind kAfterCb], σ3) -·->ₜₚ
      ([kAfterCb .unit], σ4) := by
    refine ⟨[], ?_⟩
    have hprim0 := PionPrimStep.extRet_step (cid := 1) (lend := []) (retOk := fun _ _ => True)
      (ret := .unit) (k := ITree.ret) (σ := σ3) (h' := ∅)
      List.nodup_nil ((ExtRetHeapRel.nil_iff ∅ ∅).mpr hrel0) trivial (by intro l hl; cases hl)
    have hprim := Language.Context.primStep_fill (K := fun e : Expr => e.bind kAfterCb) hprim0
    rw [itree_ret_bind] at hprim
    simpa [extRetE, σ0, σ1, σ3, σ4, lendVals] using Language.Step.atomic hprim [] []
  have hstep7 : ([kAfterCb .unit], σ4) -·->ₜₚ ([eWaitDiv], σ4) := by
    refine ⟨[], ?_⟩
    have hprim := PionPrimStep.checkRet_step (retShape := fun _ v => v = .unit) (v := .unit)
      (k := fun _ => eWaitDiv) (σ := σ4) rfl (by intro l hl; cases hl)
    simpa [kAfterCb] using Language.Step.atomic hprim [] []
  have hstep8 : ([eWaitDiv], σ4) -·->ₜₚ ([ITree.div], σ4) := by
    refine ⟨[], ?_⟩
    have hprim0 := PionPrimStep.extWait_done_step (t := 0) (k := fun _ => ITree.ret Val.unit) (σ := σ4)
    have hprim := Language.Context.primStep_fill (K := fun e : Expr => e.bind kDiv) hprim0
    rw [itree_ret_bind] at hprim
    simpa [eWaitDiv, extWaitE, extWaitAtE, kDiv] using Language.Step.atomic hprim [] []
  exact ⟨σ4,
    ((((((((FromMathlib.Relation.ReflTransGen.refl).tail hstep1).tail hstep2).tail hstep3).tail hstep4).tail hstep5).tail hstep6).tail hstep7).tail hstep8,
    rfl⟩

/-! ## 9. Thread identity (`tid : Nat`) positive + negative witnesses (v7 Item 4) -/

/-- Code table for thread-identity verification:
    - `"tid::sync_cb"`: synchronous callback inheriting caller's thread ID (checks `tid = 0`),
      sets the unexposed flag cell `c` to `1#32`.
    - `"tid::worker"`: spawned worker verifying its own thread ID is non-zero even (`t % 2 = 0 ∧ t ≠ 0`).
    - `"tid::any_cb"`: `#any_thread` callback verifying its own thread ID is odd (`t % 2 = 1`). -/
def tidCodeTable : CodeTable
  | "tid::sync_cb" => some fun env _ =>
      match env with
      | [.loc c] =>
        tidM.bind fun t =>
          if t == 0 then writeE c (.bits 32 1#32) else ubE .typeError
      | _ => ubE .typeError
  | "tid::worker" => some fun _ _ =>
      tidM.bind fun t =>
        if t % 2 == 0 && t != 0 then ITree.ret Val.unit else ubE .typeError
  | "tid::any_cb" => some fun _ _ =>
      tidM.bind fun t =>
        if t % 2 == 1 then ITree.ret Val.unit else ubE .typeError
  | _ => none

def tidSyncCbN : Namespace := ndot nroot "tid_sync_cb"

/-- Main allocates `c := 0`, registers sync callback `"tid::sync_cb"`, spawns two
    workers `"tid::worker"`, calls `extE "tid_hook" []`, checks main `tidM == 0`,
    and returns `true`. -/
def tidMainSpawnSyncCbProg : Expr :=
  (allocE (.bits 32 0#32)).bind fun vc =>
    match vc with
    | .loc c =>
      (registerCbE "tid::sync_cb" [.loc c] (fun _ _ => True) (fun _ _ => True) false).bind fun _ =>
        (spawnE "tid::worker" []).bind fun _ =>
          (spawnE "tid::worker" []).bind fun _ =>
            (extE "tid_hook" []).bind fun _ =>
              tidM.bind fun t =>
                if t == 0 then ITree.ret (.bool true) else ubE .typeError
    | _ => ubE .typeError

/-- Positive Iris proof covering main `tid = 0`, sync callback inheriting caller `tid = 0`,
    and two spawned workers receiving fresh non-zero even `tid`s with `tidToken`. -/
theorem tidMainSpawnSyncCb_wp {hlc : HasLC} {GF : BundledGFunctors} [PionGS hlc GF]
    (hExt : tidCodeTable.Extends (PionGS.ct (hlc := hlc) (GF := GF))) (t0 : Trace) :
    (traceIs t0 ∗ noCallbacks ∗ tidToken 0 : IProp GF) ⊢
      WP tidMainSpawnSyncCbProg @ Stuckness.NotStuck ; ⊤ {{ v, ⌜v = Val.bool true⌝ }} := by
  have hSyncCb := hExt "tid::sync_cb" _ rfl
  have hWorker := hExt "tid::worker" _ rfl
  have hsat : ExtRetSatisfiable [] (fun _ _ => True) (fun l => l ∈ LendPre.unexposedLocs []) :=
    extRetSatisfiable_const (by simp) (fun _ hm => by cases hm) ⟨.unit, fun _ => trivial, rfl⟩
  iintro ⟨Htr, Hnocb, _Htid0⟩
  unfold tidMainSpawnSyncCbProg
  iapply wp_bind (K := fun e : Expr => e.bind fun vc =>
    match vc with
    | .loc c =>
      (registerCbE "tid::sync_cb" [.loc c] (fun _ _ => True) (fun _ _ => True) false).bind fun _ =>
        (spawnE "tid::worker" []).bind fun _ =>
          (spawnE "tid::worker" []).bind fun _ =>
            (extE "tid_hook" []).bind fun _ =>
              tidM.bind fun t =>
                if t == 0 then ITree.ret (.bool true) else ubE .typeError
    | _ => ubE .typeError)
  iapply wp_alloc (.bits 32 0#32)
  iintro !> %c Hc
  isimp only [ofVal_bind]
  let P : IProp GF := iprop(∃ n : BitVec 32, c ↦ .bits 32 n)
  imod cbRegistry_alloc tidSyncCbN P $$ Hnocb with #Hreg
  iapply wp_bind (K := fun e : Expr => e.bind fun _ =>
    (spawnE "tid::worker" []).bind fun _ =>
      (spawnE "tid::worker" []).bind fun _ =>
        (extE "tid_hook" []).bind fun _ =>
          tidM.bind fun t =>
            if t == 0 then ITree.ret (.bool true) else ubE .typeError)
  iapply wp_registerCb tidSyncCbN P "tid::sync_cb" [.loc c] (fun _ _ => True) (fun _ _ => True) _ hSyncCb
  iframe Hreg
  isplitr
  · iintro !> %cbArgs %expRel _ _ _ HP
    icases HP with ⟨%n, Hcn⟩
    dsimp only
    unfold tidM tidAtM
    rw [itree_vis_bind]
    iapply wp_tid 0
    iintro !>
    rw [itree_ret_bind]; simp only [beq_self_eq_true, ↓reduceIte]
    iapply wp_write c (.bits 32 n) (.bits 32 1#32)
    isplitl [Hcn]; · inext; iexact Hcn
    iintro !> Hcn'
    isplitl [Hcn']; · iexists 1#32; iexact Hcn'
    iapply cbRetPost_const (fun _ => trivial)
    isimp only [Val.locs_unit]; iapply allExposed_nil; itrivial
  · iintro !>
    isimp only [ofVal_bind]
    -- Spawn worker 1
    iapply wp_bind (K := fun e : Expr => e.bind fun _ =>
      (spawnE "tid::worker" []).bind fun _ =>
        (extE "tid_hook" []).bind fun _ =>
          tidM.bind fun t =>
            if t == 0 then ITree.ret (.bool true) else ubE .typeError)
    iapply wp_spawn hWorker
    isplitr
    · inext; iintro %tc %⟨heven, hne⟩ _Htok
      rw [bindTid_bind, bindTid_tidM]
      unfold tidAtM
      rw [itree_vis_bind]
      iapply wp_tid tc
      iintro !>
      rw [itree_ret_bind]
      have hcond : (tc % 2 == 0 && tc != 0) = true := by simp [heven, hne]
      rw [hcond]; simp only [↓reduceIte, bindTid_ret]
      iapply wp_value'; itrivial
    iintro !>
    isimp only [ofVal_bind]
    -- Spawn worker 2
    iapply wp_bind (K := fun e : Expr => e.bind fun _ =>
      (extE "tid_hook" []).bind fun _ =>
        tidM.bind fun t =>
          if t == 0 then ITree.ret (.bool true) else ubE .typeError)
    iapply wp_spawn hWorker
    isplitr
    · inext; iintro %tc %⟨heven, hne⟩ _Htok
      rw [bindTid_bind, bindTid_tidM]
      unfold tidAtM
      rw [itree_vis_bind]
      iapply wp_tid tc
      iintro !>
      rw [itree_ret_bind]
      have hcond : (tc % 2 == 0 && tc != 0) = true := by simp [heven, hne]
      rw [hcond]; simp only [↓reduceIte, bindTid_ret]
      iapply wp_value'; itrivial
    iintro !>
    isimp only [ofVal_bind]
    -- Call `extE "tid_hook" []`
    iapply wp_bind (K := fun e : Expr => e.bind fun _ =>
      tidM.bind fun t =>
        if t == 0 then ITree.ret (.bool true) else ubE .typeError)
    have hext := fun Φ => wp_ext_cb_fupd (hlc := hlc) (GF := GF) (s := .NotStuck) (Φ := Φ)
      tidSyncCbN P "tid_hook" [] (fun _ _ => True) [] ⊤ ⊤ (by simp) hsat
    simp only [List.map_nil, LendPre.unexposedVals, List.filterMap_nil] at hext
    iapply hext
    iframe Hreg
    isplitl [Hc]; · iexists 0#32; iexact Hc
    isplitr; · isimp only [Val.locsList, List.filter_nil]; iapply allExposed_nil; itrivial
    isplitr; · iapply BigSepL.bigSepL_nil.mpr; itrivial
    · imodintro
      iexists t0
      isplitl [Htr]; · inext; iexact Htr
      iintro Htr1
      imodintro; imodintro
      iexists (t0 ++ [.call (nextCallId t0) "tid_hook" [] []])
      isplitl [Htr1]; · inext; iexact Htr1
      iintro %_ %_ %_ %_ %_ _ _ _ _ _ _ _ _ _
      imodintro
      isimp only [ofVal_bind]
      unfold tidM tidAtM
      rw [itree_vis_bind]
      iapply wp_tid 0
      iintro !>
      rw [itree_ret_bind]; simp only [beq_self_eq_true, ↓reduceIte]
      iapply wp_value'; ipureintro; rfl

/-- Iris-free adequacy for `tidMainSpawnSyncCbProg` via `pion_adequate_tid`. -/
theorem tidMainSpawnSyncCb_adequate (ct : CodeTable) (hExt : tidCodeTable.Extends ct) :
    adequate .NotStuck tidMainSpawnSyncCbProg ⟨∅, [], [], ct, 0⟩ (fun v _ => v = Val.bool true) :=
  pion_adequate_tid (GF := PionS) tidMainSpawnSyncCbProg [] ct (fun v => v = Val.bool true)
    fun hct => tidMainSpawnSyncCb_wp (hct.symm ▸ hExt) []

/-- `#any_thread` callback verifying its `tidM` is odd. -/
def tidAnyThreadProg : Expr :=
  registerCbE "tid::any_cb" [] (fun _ args => args = []) (fun _ v => v = .unit) true

theorem tidAnyThread_wp {hlc : HasLC} {GF : BundledGFunctors} [PionGS hlc GF]
    (hExt : tidCodeTable.Extends (PionGS.ct (hlc := hlc) (GF := GF))) (t0 : Trace) :
    (traceIs t0 ∗ noCallbacks : IProp GF) ⊢
      WP tidAnyThreadProg @ Stuckness.NotStuck ; ⊤ {{ v, ⌜v = Val.unit⌝ }} := by
  have hAny := hExt "tid::any_cb" _ rfl
  iintro _
  unfold tidAnyThreadProg
  iapply wp_registerCb_anyThread "tid::any_cb" [] (fun _ args => args = []) (fun _ v => v = .unit) _ hAny
  isplitr
  · iintro !> %cTid %cbArgs %expRel %hodd _ _ _
    rw [bindTid_bind, bindTid_tidM]
    unfold tidAtM
    rw [itree_vis_bind]
    iapply wp_tid cTid
    iintro !>
    rw [itree_ret_bind]
    have hcond : (cTid % 2 == 1) = true := by simp [hodd]
    rw [hcond]; simp only [↓reduceIte, bindTid_ret]
    iapply wp_value'
    iapply cbRetPost_const (retShape := fun _ v => v = Val.unit) (fun _ => rfl)
    isimp only [Val.locs_unit]; iapply allExposed_nil; itrivial
  · iintro !>; ipureintro; rfl

theorem tidAnyThread_adequate (ct : CodeTable) (hExt : tidCodeTable.Extends ct) :
    adequate .NotStuck tidAnyThreadProg ⟨∅, [], [], ct, 0⟩ (fun v _ => v = Val.unit) :=
  pion_adequate (GF := PionS) tidAnyThreadProg [] ct (fun v => v = Val.unit)
    fun hct => tidAnyThread_wp (hct.symm ▸ hExt) []

/-- Bare owner-checked mutex lock/unlock callbacks sharing a cell `0` holding the
    owning thread's `U64` tid (`0#64` = unlocked). -/
def bareMutexLockOp (t : Nat) : Val → Option (Val × Val)
  | .bits 64 0#64 => some (.bits 64 (BitVec.ofNat 64 t), Val.unit)
  | _ => none

def bareMutexUnlockOp (t : Nat) : Val → Option (Val × Val)
  | .bits 64 owner => if owner == BitVec.ofNat 64 t then some (.bits 64 0#64, Val.unit) else none
  | _ => none

def bareMutexCodeTable : CodeTable
  | "tid::bare_entry" => some fun env cbArgs =>
      match env, cbArgs with
      | [.loc lk], [.bool true] =>
        tidM.bind fun t => rmwE lk (bareMutexLockOp t)
      | [.loc lk], [.bool false] =>
        tidM.bind fun t => rmwE lk (bareMutexUnlockOp t)
      | _, _ => ubE .typeError
  | _ => none

/-- Concrete reachability witness for `#any_thread` thread-ID reuse:
    a single C OS thread (`cTid = 1`, odd) enters `"tid::bare_entry"` once with
    `true` to lock the bare owner-checked mutex (`0#64 -> 1#64`), then re-enters with
    the SAME `cTid = 1` and `false` to legally unlock it (`1#64 -> 0#64`). -/
theorem anyThread_can_reuse_same_tid :
    let cb : CallbackEntry :=
      ⟨"tid::bare_entry", [.loc 0], (fun _ args => args = [.bool true] ∨ args = [.bool false]),
        (fun _ v => v = .unit), true⟩
    let c0 : Cell := Cell.mk (.bits 64 0#64) .idle false (fun _ _ => True)
    let σ0 : PionState := ⟨Iris.Std.insert ∅ 0 c0, [], [], bareMutexCodeTable, 0⟩
    ∃ t2 σ2,
      ([extDriverE cb], σ0) -·->ₜₚ* (t2, σ2) ∧
      Iris.Std.get? σ2.heap 0 = some c0 ∧
      t2 = [extDriverE cb, ITree.ret Val.unit, ITree.ret Val.unit] := by
  intro cb c0 σ0
  let c1 : Cell := { c0 with val := .bits 64 1#64 }
  let σ1 : PionState := { σ0 with heap := Iris.Std.insert σ0.heap 0 c1 }
  let σ2 : PionState := { σ1 with heap := Iris.Std.insert σ1.heap 0 c0 }
  let kCheck : Val → Expr := fun ret => checkRetE (fun _ v => v = Val.unit) ret
  let eLock0 : Expr := ((tidAtM 1).bind fun t => rmwE 0 (bareMutexLockOp t)).bind kCheck
  let eLock1 : Expr := (rmwE 0 (bareMutexLockOp 1)).bind kCheck
  let eUnlock0 : Expr := ((tidAtM 1).bind fun t => rmwE 0 (bareMutexUnlockOp t)).bind kCheck
  let eUnlock1 : Expr := (rmwE 0 (bareMutexUnlockOp 1)).bind kCheck
  have hrel0 : ExtHeapRel σ0.heap σ0.heap :=
    ExtHeapRel.refl_of_wellExposed (fun l c hg hexp => by
      by_cases hl : l = 0
      · subst hl; rw [LawfulPartialMap.get?_insert_eq rfl] at hg; cases hg; cases hexp
      · rw [LawfulPartialMap.get?_insert_ne (Ne.symm hl), LawfulPartialMap.get?_empty] at hg; cases hg)
  have hrel1 : ExtHeapRel σ1.heap σ1.heap :=
    ExtHeapRel.refl_of_wellExposed (fun l c hg hexp => by
      by_cases hl : l = 0
      · subst hl; rw [LawfulPartialMap.get?_insert_eq rfl] at hg; cases hg; cases hexp
      · dsimp only [σ1, σ0] at hg
        rw [LawfulPartialMap.get?_insert_ne (Ne.symm hl), LawfulPartialMap.get?_insert_ne (Ne.symm hl),
            LawfulPartialMap.get?_empty] at hg; cases hg)
  -- Step 1: entry 1 with cTid = 1 (lock)
  have hstep1 : ([extDriverE cb], σ0) -·->ₜₚ ([extDriverE cb, eLock0], σ0) := by
    refine ⟨[], ?_⟩
    have hprim := PionPrimStep.extCbLoop_call_step (cb := cb)
      (body := fun env cbArgs => match env, cbArgs with
        | [.loc lk], [.bool true] => tidM.bind fun t => rmwE lk (bareMutexLockOp t)
        | [.loc lk], [.bool false] => tidM.bind fun t => rmwE lk (bareMutexUnlockOp t)
        | _, _ => ubE .typeError)
      (cbArgs := [.bool true]) (cTid := 1) (hcOdd := rfl) (k := PEmpty.elim) (σ := σ0) (h' := σ0.heap)
      rfl (Or.inl rfl) (by intro l hl; simp [Val.locsList, Val.locs] at hl) hrel0
    have hst : ({ σ0 with heap := σ0.heap } : PionState) = σ0 := rfl
    have hfork : (bindTid 1 (tidM.bind fun t => rmwE 0 (bareMutexLockOp t))).bind kCheck = eLock0 := by
      rw [bindTid_bind, bindTid_tidM]
      congr 1; congr 1; funext t; exact bindTid_rmwE 1 0 (bareMutexLockOp t)
    dsimp only [cb] at hprim
    rw [hst, hfork] at hprim
    exact Language.Step.atomic hprim [] []
  -- Step 2: entry 1 reads tid = 1
  have hstep2 : ([extDriverE cb, eLock0], σ0) -·->ₜₚ ([extDriverE cb, eLock1], σ0) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (eLock0, σ0) [] (eLock1, σ0, []) := by
      dsimp only [eLock0, eLock1]; unfold tidAtM
      rw [itree_bind_assoc, itree_vis_bind]
      have h := PionPrimStep.tid_step (t := 1)
        (k := fun n => (ITree.ret n).bind fun t => (rmwE 0 (bareMutexLockOp t)).bind kCheck) (σ := σ0)
      have heq : (ITree.ret (E := PionE) 1).bind (fun t => (rmwE 0 (bareMutexLockOp t)).bind kCheck) = eLock1 :=
        itree_ret_bind _ _
      rw [heq] at h; exact h
    simpa using Language.Step.atomic hprim [extDriverE cb] []
  -- Step 3: entry 1 locks cell 0: 0#64 -> 1#64
  have hstep3 : ([extDriverE cb, eLock1], σ0) -·->ₜₚ ([extDriverE cb, kCheck Val.unit], σ1) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (eLock1, σ0) [] (kCheck Val.unit, σ1, []) := by
      dsimp only [eLock1]; unfold rmwE; rw [itree_vis_bind]
      have h := PionPrimStep.rmw_suc_step (l := 0) (f := bareMutexLockOp 1) (c := c0)
        (v := .bits 64 0#64) (v' := .bits 64 1#64) (r := Val.unit) (k := fun v => (ITree.ret v).bind kCheck) (σ := σ0)
        (LawfulPartialMap.get?_insert_eq rfl) rfl (fun _ => rfl) (fun he => by cases he) rfl (fun he => by cases he)
      rw [itree_ret_bind] at h; exact h
    simpa using Language.Step.atomic hprim [extDriverE cb] []
  -- Step 4: entry 1 checkRet -> ITree.ret Val.unit
  have hstep4 : ([extDriverE cb, kCheck Val.unit], σ1) -·->ₜₚ ([extDriverE cb, ITree.ret Val.unit], σ1) := by
    refine ⟨[], ?_⟩
    have hprim := PionPrimStep.checkRet_step (retShape := fun _ v => v = Val.unit) (v := Val.unit)
      (k := fun _ => ITree.ret Val.unit) (σ := σ1) rfl (by intro l hl; cases hl)
    exact Language.Step.atomic hprim [extDriverE cb] []
  -- Step 5: entry 2 re-enters with the SAME cTid = 1 (unlock)
  have hstep5 : ([extDriverE cb, ITree.ret Val.unit], σ1) -·->ₜₚ
      ([extDriverE cb, ITree.ret Val.unit, eUnlock0], σ1) := by
    refine ⟨[], ?_⟩
    have hprim := PionPrimStep.extCbLoop_call_step (cb := cb)
      (body := fun env cbArgs => match env, cbArgs with
        | [.loc lk], [.bool true] => tidM.bind fun t => rmwE lk (bareMutexLockOp t)
        | [.loc lk], [.bool false] => tidM.bind fun t => rmwE lk (bareMutexUnlockOp t)
        | _, _ => ubE .typeError)
      (cbArgs := [.bool false]) (cTid := 1) (hcOdd := rfl) (k := PEmpty.elim) (σ := σ1) (h' := σ1.heap)
      rfl (Or.inr rfl) (by intro l hl; simp [Val.locsList, Val.locs] at hl) hrel1
    have hst : ({ σ1 with heap := σ1.heap } : PionState) = σ1 := rfl
    have hfork : (bindTid 1 (tidM.bind fun t => rmwE 0 (bareMutexUnlockOp t))).bind kCheck = eUnlock0 := by
      rw [bindTid_bind, bindTid_tidM]
      congr 1; congr 1; funext t; exact bindTid_rmwE 1 0 (bareMutexUnlockOp t)
    dsimp only [cb] at hprim
    rw [hst, hfork] at hprim
    exact Language.Step.atomic hprim [] [ITree.ret Val.unit]
  -- Step 6: entry 2 reads tid = 1
  have hstep6 : ([extDriverE cb, ITree.ret Val.unit, eUnlock0], σ1) -·->ₜₚ
      ([extDriverE cb, ITree.ret Val.unit, eUnlock1], σ1) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (eUnlock0, σ1) [] (eUnlock1, σ1, []) := by
      dsimp only [eUnlock0, eUnlock1]; unfold tidAtM
      rw [itree_bind_assoc, itree_vis_bind]
      have h := PionPrimStep.tid_step (t := 1)
        (k := fun n => (ITree.ret n).bind fun t => (rmwE 0 (bareMutexUnlockOp t)).bind kCheck) (σ := σ1)
      have heq : (ITree.ret (E := PionE) 1).bind (fun t => (rmwE 0 (bareMutexUnlockOp t)).bind kCheck) = eUnlock1 :=
        itree_ret_bind _ _
      rw [heq] at h; exact h
    simpa using Language.Step.atomic hprim [extDriverE cb, ITree.ret Val.unit] []
  -- Step 7: entry 2 unlocks cell 0: 1#64 -> 0#64
  have hstep7 : ([extDriverE cb, ITree.ret Val.unit, eUnlock1], σ1) -·->ₜₚ
      ([extDriverE cb, ITree.ret Val.unit, kCheck Val.unit], σ2) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (eUnlock1, σ1) [] (kCheck Val.unit, σ2, []) := by
      dsimp only [eUnlock1]; unfold rmwE; rw [itree_vis_bind]
      have h := PionPrimStep.rmw_suc_step (l := 0) (f := bareMutexUnlockOp 1) (c := c1)
        (v := .bits 64 1#64) (v' := .bits 64 0#64) (r := Val.unit) (k := fun v => (ITree.ret v).bind kCheck) (σ := σ1)
        (LawfulPartialMap.get?_insert_eq rfl) rfl (fun _ => rfl) (fun he => by cases he) rfl (fun he => by cases he)
      rw [itree_ret_bind] at h; exact h
    simpa using Language.Step.atomic hprim [extDriverE cb, ITree.ret Val.unit] []
  -- Step 8: entry 2 checkRet -> ITree.ret Val.unit
  have hstep8 : ([extDriverE cb, ITree.ret Val.unit, kCheck Val.unit], σ2) -·->ₜₚ
      ([extDriverE cb, ITree.ret Val.unit, ITree.ret Val.unit], σ2) := by
    refine ⟨[], ?_⟩
    have hprim := PionPrimStep.checkRet_step (retShape := fun _ v => v = Val.unit) (v := Val.unit)
      (k := fun _ => ITree.ret Val.unit) (σ := σ2) rfl (by intro l hl; cases hl)
    exact Language.Step.atomic hprim [extDriverE cb, ITree.ret Val.unit] []
  exact ⟨[extDriverE cb, ITree.ret Val.unit, ITree.ret Val.unit], σ2,
    ((((((((FromMathlib.Relation.ReflTransGen.refl).tail hstep1).tail hstep2).tail hstep3).tail hstep4).tail hstep5).tail hstep6).tail hstep7).tail hstep8,
    LawfulPartialMap.get?_insert_eq rfl, rfl⟩

/-- Negative witness: `#any_thread` callback entries can NEVER receive an even
    thread ID (`0` or any spawned thread's `2 * k`). -/
theorem anyThread_never_even_tid (cb : CallbackEntry) (σ : PionState)
    (hct : σ.ct cb.id = some (fun _ _ => tidM.bind fun t => ITree.ret (.bits 64 (BitVec.ofNat 64 t))))
    (e' : Expr) (σ' : PionState) (efs : List Expr)
    (hstep : PionPrimStep (extDriverE cb, σ) [] (e', σ', efs)) :
    efs = [] ∨ ∃ cTid : Nat, cTid % 2 = 1 ∧
      efs = [((tidAtM cTid).bind fun t => ITree.ret (.bits 64 (BitVec.ofNat 64 t))).bind
        fun ret => checkRetE cb.retShape ret] := by
  generalize heq : extDriverE cb = lhs at hstep
  cases hstep with
  | extCbLoop_idle_step => exact Or.inl rfl
  | extCbLoop_call_step hcOdd hct' _ _ _ =>
    obtain ⟨heq1, _⟩ := ITree.vis_inj heq; cases heq1
    rw [hct] at hct'; cases hct'
    right
    refine ⟨_, hcOdd, ?_⟩
    rw [bindTid_bind, bindTid_tidM]
    congr 1; congr 1; congr 1; funext t; exact bindTid_ret _ _
  | div_step => exact (ITree.vis_ne_div heq).elim
  | _ => cases (ITree.vis_inj heq).1

/-- Negative/distinctness witness: two consecutive `spawnE` steps allocate distinct
    non-zero even thread IDs (`2` and `4`), never colliding with main (`0`) or each other. -/
theorem spawn_distinct_even_nonzero_tids :
    let ct : CodeTable := fun id => if id == "w" then some (fun _ _ => tidM.bind fun t => ITree.ret (.bits 64 (BitVec.ofNat 64 t))) else none
    let σ0 : PionState := ⟨∅, [], [], ct, 0⟩
    ∀ e1 σ1 ef1 e2 σ2 ef2,
      PionPrimStep ((spawnE "w" []).bind fun _ => spawnE "w" [], σ0) [] (e1, σ1, [ef1]) →
      PionPrimStep (e1, σ1) [] (e2, σ2, [ef2]) →
      ef1 = ((tidAtM 2).bind fun t => ITree.ret (.bits 64 (BitVec.ofNat 64 t))) ∧
      ef2 = ((tidAtM 4).bind fun t => ITree.ret (.bits 64 (BitVec.ofNat 64 t))) := by
  intro ct σ0 e1 σ1 ef1 e2 σ2 ef2 h1 h2
  have h1' : PionPrimStep (ITree.vis (E := PionE) (.spawn "w" []) (fun _ => (ITree.ret Val.unit).bind fun _ => spawnE "w" []), σ0) [] (e1, σ1, [ef1]) := by
    unfold spawnE at h1; rw [itree_vis_bind] at h1; exact h1
  generalize heq1 : ITree.vis (E := PionE) (.spawn "w" []) (fun _ => (ITree.ret Val.unit).bind fun _ => spawnE "w" []) = lhs1 at h1'
  cases h1' with
  | spawn_step hct1 =>
    obtain ⟨hsp1, hk1⟩ := ITree.vis_inj heq1; cases hsp1; cases hk1
    simp [σ0, ct] at hct1; subst hct1
    have he1 : ((ITree.ret (E := PionE) Val.unit).bind fun _ => spawnE "w" []) = spawnE "w" [] := itree_ret_bind _ _
    rw [he1] at h2
    generalize heq2 : spawnE "w" [] = lhs2 at h2
    cases h2 with
    | spawn_step hct2 =>
      obtain ⟨hsp2, _⟩ := ITree.vis_inj heq2; cases hsp2
      simp [σ0, ct] at hct2; subst hct2
      simp [σ0, bindTid_bind, bindTid_tidM, bindTid_ret]
    | _ => cases (ITree.vis_inj heq2).1
  | _ => cases (ITree.vis_inj heq1).1

end PionLean.Sem.Examples
