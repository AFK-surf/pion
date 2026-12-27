/-
Examples for exposed cells, concurrent C mutations, new objects from C,
pointer-shape implication (`isExposedSub`), one-shot lent buffers (`lend`), and
returning lent pointers (`memcpy`):
1. Two Pion threads non-atomically writing the same exposed
   cell reach a stuck state (`racyExposedWrites_can_race`,
   `racyExposedWrites_cannot_verify`).
2. After `expose`, reading an exposed cell twice with NO `ext`
   in between can return two different values (`exposedReadTwice_can_differ`,
   `exposedReadTwice_cannot_prove_equal`).
3. Sibling preservation + exposed byte buffer read (`exposeSiblingProg_wp`,
   `bufReadFirstByte_wp`, `bufReadFirstByte_adequate`).
4. When only one object `l1` is exposed, `extT (Ref I32)` can
   return a brand-new location `l2 ≠ l1` (`extRef_can_return_new_loc`,
   `extRef_cannot_prove_same_loc`), and positive `extT (Ref I32)` yields
   `∃ sh', ⌜∀ v, sh' v → Codec.Matches I32 v⌝ ∗ exposed r.loc sh'` (`extRef_twp`).
5. Lending an 8-byte buffer (`.readWrite`, `byteArrayShape 8`)
   to `read` returns `buf ↦ v'` tied to `lentOut`, so writing byte 0 (`99#u8`) and
   reading back returns `99#u8` (`lendBufWriteRead_wp`, `lendBufWriteRead_adequate`),
   whereas another thread reading the lent buffer during `ext` gets stuck
   (`lendBufConcurrentRead_can_stick`, `lendBufConcurrentRead_cannot_verify`).
6. Missing-expose check: passing an unexposed, un-lent location to `ext` gets stuck
   (`unexposedExtArg_can_stick`, `unexposedExtArg_cannot_verify`).
7. Exposing a `byteArrayShape 16` buffer allows C to return
   the same pointer as `Ref (List U8)` via `isExposedSub`
   (`exposeBuf16_can_return_same_loc`, `exposeBuf16_cannot_prove_ne_buf`).
8. `memcpy`-style call returns lent `dst` (`Ref (List U8)`),
   and after return Pion reads and writes through the returned pointer normally
   (`lendMemcpyProg_wp`, `lendMemcpyProg_adequate`).
9. No-op return witness for `readWrite` lends (`lendReadWrite_noopReturn_reachable`),
   stuckness of a `readWrite` lend whose initial value lacks the declared shape
   (`lendReadWrite_badInitialShape_stuck`, `lendFalseAsTrue_stuck`),
   and stuckness witness for exposed `casE` with matching `expected` and illegal
   `desired` (`casExposed_matchExpected_illegalDesired_stuck`).
-/

import PionLean.Sem

namespace PionLean.Sem.Examples

open Aeneas.Data.Coinductive
open Iris Iris.BI Iris.ProgramLogic Iris.ProgramLogic.Language Iris.ProgramLogic.Language.Notation
open Iris.Std

/-! ## 1. Two threads non-atomically write the same exposed cell -/

def exposedRaceCodeTable : CodeTable
  | "expRace::writer" => some fun env _ =>
      match env with
      | [.loc l, v] => writeE l v
      | _ => ubE .typeError
  | _ => none

/-- Allocates `x := 0`, exposes `x`, then spawns a concurrent thread writing `x`
    while the main thread also non-atomically writes `x`. -/
def racyExposedWrites : Expr :=
  (allocE (.bits 32 0#32)).bind fun vx =>
    match vx with
    | .loc x =>
      (exposeE x (fun _ => True)).bind fun _ =>
        (spawnE "expRace::writer" [.loc x, .bits 32 1#32]).bind fun _ =>
          writeE x (.bits 32 2#32)
    | _ => ubE .typeError

/-- Concrete interleaving: thread 1 starts non-atomic write on exposed cell `0`
    (`lock := .writing`), and thread 2's concurrent `writeE 0` is stuck. -/
theorem racyExposedWrites_can_race :
    ∃ (t2 : List Expr) (σ₂ : PionState) (e_stuck : Expr),
      ([racyExposedWrites], ⟨∅, [], [], exposedRaceCodeTable⟩) -·->ₜₚ* (t2, σ₂) ∧
      e_stuck ∈ t2 ∧
      ¬ PrimStep.NotStuck (e_stuck, σ₂) := by
  let σ0 : PionState := ⟨∅, [], [], exposedRaceCodeTable⟩
  let c0 : Cell := Cell.mk (.bits 32 0#32) .idle false (fun _ => True)
  let cExp : Cell := { c0 with exposed := true, shape := fun _ => True }
  let cExpWr : Cell := { cExp with lock := .writing }
  let h1 : PionMapF Cell := Iris.Std.insert ∅ 0 c0
  let h2 : PionMapF Cell := Iris.Std.insert h1 0 cExp
  let h3 : PionMapF Cell := Iris.Std.insert h2 0 cExpWr
  let σ1 : PionState := { σ0 with heap := h1 }
  let σ2 : PionState := { σ1 with heap := h2 }
  let σ3 : PionState := { σ2 with heap := h3 }
  let e1 : Expr := (exposeE 0 (fun _ => True)).bind fun _ =>
    (spawnE "expRace::writer" [.loc 0, .bits 32 1#32]).bind fun _ => writeE 0 (.bits 32 2#32)
  let e2 : Expr := (spawnE "expRace::writer" [.loc 0, .bits 32 1#32]).bind fun _ =>
    writeE 0 (.bits 32 2#32)
  let eMain : Expr := writeE 0 (.bits 32 2#32)
  let eMainMid : Expr := ITree.vis (.writeFinish 0 (.bits 32 2#32)) (fun _ => ITree.ret .unit)
  let eWorker : Expr := writeE 0 (.bits 32 1#32)
  have hstep1 : ([racyExposedWrites], σ0) -·->ₜₚ ([e1], σ1) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (racyExposedWrites, σ0) [] (e1, σ1, []) := by
      unfold racyExposedWrites allocE
      rw [itree_vis_bind]
      have h := PionPrimStep.alloc_step (v := .bits 32 0#32)
        (k := fun l => (ITree.ret (Val.loc l)).bind fun vx =>
          match vx with
          | .loc x => (exposeE x (fun _ => True)).bind fun _ =>
              (spawnE "expRace::writer" [.loc x, .bits 32 1#32]).bind fun _ => writeE x (.bits 32 2#32)
          | _ => ubE .typeError)
        (σ := σ0) (l := 0) (LawfulPartialMap.get?_empty 0)
      rw [itree_ret_bind] at h; exact h
    simpa using Language.Step.atomic hprim [] []
  have hstep2 : ([e1], σ1) -·->ₜₚ ([e2], σ2) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e1, σ1) [] (e2, σ2, []) := by
      dsimp only [e1]; unfold exposeE exposeManyE
      rw [itree_vis_bind]
      have hall : ∀ l sh, (l, sh) ∈ [(0, fun _ : Val => True)] →
          ∃ c : Cell, Iris.Std.get? σ1.heap l = some c ∧ c.lock = .idle ∧ c.exposed = false ∧
            sh c.val ∧ c.val.allLocs (fun l' => isExposed σ1.heap l' ∨ l' ∈ [(0, fun _ : Val => True)].map Prod.fst) := by
        intro l sh hm
        rcases List.mem_cons.mp hm with heq | hnil
        · cases heq; exact ⟨c0, LawfulPartialMap.get?_insert_eq rfl, rfl, rfl, trivial, Val.allLocs_of_locs_nil rfl⟩
        · cases hnil
      have h := PionPrimStep.expose_step (entries := [(0, fun _ => True)])
        (k := fun _ => (ITree.ret Val.unit).bind fun _ => e2) (σ := σ1) (by simp) hall
      have hheap : applyExpose σ1.heap [(0, fun _ => True)] = h2 := by
        unfold applyExpose; simp only [List.foldl_cons, List.foldl_nil]
        change (match Iris.Std.get? h1 0 with | some c => Iris.Std.insert h1 0 _ | none => h1) = h2
        rw [LawfulPartialMap.get?_insert_eq rfl]
      rw [hheap] at h
      have heq : (ITree.ret (E := PionE) Val.unit).bind (fun _ => e2) = e2 := itree_ret_bind _ _
      rw [← heq]; exact h
    simpa using Language.Step.atomic hprim [] []
  have hstep3 : ([e2], σ2) -·->ₜₚ ([eMain, eWorker], σ2) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e2, σ2) [] (eMain, σ2, [eWorker]) := by
      dsimp only [e2]; unfold spawnE
      rw [itree_vis_bind]
      have h := PionPrimStep.spawn_step (id := "expRace::writer") (env := [.loc 0, .bits 32 1#32])
        (k := fun _ => (ITree.ret Val.unit).bind fun _ => eMain)
        (σ := σ2) (body := fun env _ => match env with | [.loc l, v] => writeE l v | _ => ubE .typeError) rfl
      have heq : (ITree.ret (E := PionE) Val.unit).bind (fun _ => eMain) = eMain := itree_ret_bind _ _
      rw [← heq]; exact h
    simpa using Language.Step.atomic hprim [] []
  have hstep4 : ([eMain, eWorker], σ2) -·->ₜₚ ([eMainMid, eWorker], σ3) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (eMain, σ2) [] (eMainMid, σ3, []) := by
      dsimp only [eMain]; unfold writeE
      exact PionPrimStep.writeStart_step (l := 0) (c := cExp)
        (k := fun _ => ITree.vis (.writeFinish 0 (.bits 32 2#32)) (fun _ => ITree.ret Val.unit))
        (σ := σ2) (LawfulPartialMap.get?_insert_eq rfl) rfl
    simpa using Language.Step.atomic hprim [] [eWorker]
  have hstuck : ¬ PrimStep.NotStuck (eWorker, σ3) := by
    rintro (hval | ⟨obs, e', σ', efs, hstep⟩)
    · simp [eWorker, writeE] at hval
    · generalize heq : eWorker = lhs at hstep
      cases hstep with
      | writeStart_step hget hlk =>
        obtain ⟨heq1, _⟩ := ITree.vis_inj heq; cases heq1
        have hg : Iris.Std.get? σ3.heap 0 = some cExpWr := LawfulPartialMap.get?_insert_eq rfl
        rw [hg] at hget; cases hget; cases hlk
      | div_step => exact ITree.vis_ne_div heq
      | _ => cases (ITree.vis_inj heq).1
  have hreach : ([racyExposedWrites], σ0) -·->ₜₚ* ([eMainMid, eWorker], σ3) :=
    ((((FromMathlib.Relation.ReflTransGen.refl).tail hstep1).tail hstep2).tail hstep3).tail hstep4
  exact ⟨[eMainMid, eWorker], σ3, eWorker, hreach, by simp, hstuck⟩

/-- Soundness consequence: `racyExposedWrites` cannot be verified under `NotStuck`. -/
theorem racyExposedWrites_cannot_verify :
    ¬ (∀ [hGS : PionGS .hasLC PionS], hGS.ct = exposedRaceCodeTable →
        @traceIs .hasLC PionS hGS [] ∗ @noCallbacks .hasLC PionS hGS ⊢
          iprop(WP racyExposedWrites @ Stuckness.NotStuck ; ⊤ {{ _v, True }})) := by
  intro hwp
  obtain ⟨t2, σ₂, e_stuck, hsteps, hmem, hstuck⟩ := racyExposedWrites_can_race
  exact hstuck (pion_not_stuck_of_wp (GF := PionS) racyExposedWrites [] exposedRaceCodeTable hwp hsteps hmem)

/-! ## 2. Reading an exposed cell twice without `ext` can differ -/

/-- Allocates `x := 1`, exposes `x`, then reads `x` twice with NO `ext` in between
    and returns whether both reads produced the same `I32`. -/
def exposedReadTwice : Expr :=
  (allocE (.bits 32 1#32)).bind fun vx =>
    match vx with
    | .loc x =>
      (exposeE x (fun _ => True)).bind fun _ =>
        (readE x).bind fun v1 =>
          (readE x).bind fun v2 =>
            match v1, v2 with
            | .bits 32 a, .bits 32 b => ITree.ret (.bool (a == b))
            | _, _ => ubE .typeError
    | _ => ubE .typeError

/-- Concrete execution: the first exposed read returns `1`, the second returns `2`,
    with zero `ext` calls in between, yielding `false`. -/
theorem exposedReadTwice_can_differ (ct : CodeTable) :
    ∃ σ₂ : PionState,
      ([exposedReadTwice], ⟨∅, [], [], ct⟩) -·->ₜₚ* ([ITree.ret (.bool false)], σ₂) := by
  let σ0 : PionState := ⟨∅, [], [], ct⟩
  let c1 : Cell := Cell.mk (.bits 32 1#32) .idle false (fun _ => True)
  let cExp : Cell := { c1 with exposed := true, shape := fun _ => True }
  let cExpRd : Cell := { cExp with lock := .reading 0 }
  let h1 : PionMapF Cell := Iris.Std.insert ∅ 0 c1
  let h2 : PionMapF Cell := Iris.Std.insert h1 0 cExp
  let h3 : PionMapF Cell := Iris.Std.insert h2 0 cExpRd
  let h4 : PionMapF Cell := Iris.Std.insert h3 0 cExp
  let h5 : PionMapF Cell := Iris.Std.insert h4 0 cExpRd
  let h6 : PionMapF Cell := Iris.Std.insert h5 0 cExp
  let σ1 : PionState := { σ0 with heap := h1 }
  let σ2 : PionState := { σ1 with heap := h2 }
  let σ3 : PionState := { σ2 with heap := h3 }
  let σ4 : PionState := { σ3 with heap := h4 }
  let σ5 : PionState := { σ4 with heap := h5 }
  let σ6 : PionState := { σ5 with heap := h6 }
  let k1 : Val → Expr := fun v1 => (readE 0).bind fun v2 =>
    match v1, v2 with
    | .bits 32 a, .bits 32 b => ITree.ret (.bool (a == b))
    | _, _ => ubE .typeError
  let k2 : Val → Expr := fun v2 =>
    match Val.bits 32 1#32, v2 with
    | .bits 32 a, .bits 32 b => ITree.ret (.bool (a == b))
    | _, _ => ubE .typeError
  let e1 : Expr := (exposeE 0 (fun _ => True)).bind fun _ => (readE 0).bind k1
  let e2 : Expr := (readE 0).bind k1
  let e3 : Expr := (ITree.vis (E := PionE) (.readFinish 0) ITree.ret).bind k1
  let e4 : Expr := (readE 0).bind k2
  let e5 : Expr := (ITree.vis (E := PionE) (.readFinish 0) ITree.ret).bind k2
  have hstep1 : ([exposedReadTwice], σ0) -·->ₜₚ ([e1], σ1) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (exposedReadTwice, σ0) [] (e1, σ1, []) := by
      unfold exposedReadTwice allocE; rw [itree_vis_bind]
      have h := PionPrimStep.alloc_step (v := .bits 32 1#32)
        (k := fun l => (ITree.ret (Val.loc l)).bind fun vx =>
          match vx with
          | .loc x => (exposeE x (fun _ => True)).bind fun _ =>
              (readE x).bind fun v1 => (readE x).bind fun v2 =>
                match v1, v2 with
                | .bits 32 a, .bits 32 b => ITree.ret (.bool (a == b))
                | _, _ => ubE .typeError
          | _ => ubE .typeError)
        (σ := σ0) (l := 0) (LawfulPartialMap.get?_empty 0)
      rw [itree_ret_bind] at h; exact h
    simpa using Language.Step.atomic hprim [] []
  have hstep2 : ([e1], σ1) -·->ₜₚ ([e2], σ2) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e1, σ1) [] (e2, σ2, []) := by
      dsimp only [e1]; unfold exposeE exposeManyE; rw [itree_vis_bind]
      have hall : ∀ l sh, (l, sh) ∈ [(0, fun _ : Val => True)] →
          ∃ c : Cell, Iris.Std.get? σ1.heap l = some c ∧ c.lock = .idle ∧ c.exposed = false ∧
            sh c.val ∧ c.val.allLocs (fun l' => isExposed σ1.heap l' ∨ l' ∈ [(0, fun _ : Val => True)].map Prod.fst) := by
        intro l sh hm
        rcases List.mem_cons.mp hm with heq | hnil
        · cases heq; exact ⟨c1, LawfulPartialMap.get?_insert_eq rfl, rfl, rfl, trivial, Val.allLocs_of_locs_nil rfl⟩
        · cases hnil
      have h := PionPrimStep.expose_step (entries := [(0, fun _ => True)])
        (k := fun _ => (ITree.ret Val.unit).bind fun _ => e2) (σ := σ1) (by simp) hall
      have hheap : applyExpose σ1.heap [(0, fun _ => True)] = h2 := by
        unfold applyExpose; simp only [List.foldl_cons, List.foldl_nil]
        change (match Iris.Std.get? h1 0 with | some c => Iris.Std.insert h1 0 _ | none => h1) = h2
        rw [LawfulPartialMap.get?_insert_eq rfl]
      rw [hheap] at h
      have heq : (ITree.ret (E := PionE) Val.unit).bind (fun _ => e2) = e2 := itree_ret_bind _ _
      rw [← heq]; exact h
    simpa using Language.Step.atomic hprim [] []
  have hstep3 : ([e2], σ2) -·->ₜₚ ([e3], σ3) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e2, σ2) [] (e3, σ3, []) := by
      dsimp only [e2, e3]; unfold readE; rw [itree_vis_bind]
      exact PionPrimStep.readStart_idle_step (l := 0) (c := cExp)
        (k := fun _ => (ITree.vis (E := PionE) (.readFinish 0) ITree.ret).bind k1)
        (σ := σ2) (LawfulPartialMap.get?_insert_eq rfl) rfl
    simpa using Language.Step.atomic hprim [] []
  have hstep4 : ([e3], σ3) -·->ₜₚ ([e4], σ4) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e3, σ3) [] (e4, σ4, []) := by
      dsimp only [e3]; rw [itree_vis_bind]
      have h := PionPrimStep.readFinish_exposed_last_step (l := 0) (c := cExpRd)
        (v := .bits 32 1#32) (k := fun v => (ITree.ret v).bind k1)
        (σ := σ3) (LawfulPartialMap.get?_insert_eq rfl) rfl rfl trivial (Val.allLocs_of_locs_nil rfl)
      rw [itree_ret_bind] at h; exact h
    simpa using Language.Step.atomic hprim [] []
  have hstep5 : ([e4], σ4) -·->ₜₚ ([e5], σ5) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e4, σ4) [] (e5, σ5, []) := by
      dsimp only [e4, e5]; unfold readE; rw [itree_vis_bind]
      exact PionPrimStep.readStart_idle_step (l := 0) (c := cExp)
        (k := fun _ => (ITree.vis (E := PionE) (.readFinish 0) ITree.ret).bind k2)
        (σ := σ4) (LawfulPartialMap.get?_insert_eq rfl) rfl
    simpa using Language.Step.atomic hprim [] []
  have hstep6 : ([e5], σ5) -·->ₜₚ ([ITree.ret (.bool false)], σ6) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e5, σ5) [] (ITree.ret (.bool false), σ6, []) := by
      dsimp only [e5]; rw [itree_vis_bind]
      have h := PionPrimStep.readFinish_exposed_last_step (l := 0) (c := cExpRd)
        (v := .bits 32 2#32) (k := fun v => (ITree.ret v).bind k2)
        (σ := σ5) (LawfulPartialMap.get?_insert_eq rfl) rfl rfl trivial (Val.allLocs_of_locs_nil rfl)
      rw [itree_ret_bind] at h; exact h
    simpa using Language.Step.atomic hprim [] []
  have hreach : ([exposedReadTwice], σ0) -·->ₜₚ* ([ITree.ret (.bool false)], σ6) :=
    ((((((FromMathlib.Relation.ReflTransGen.refl).tail hstep1).tail hstep2).tail hstep3).tail hstep4).tail hstep5).tail hstep6
  exact ⟨σ6, hreach⟩

/-- Soundness consequence: no Iris `WP` can prove two consecutive reads of an
    exposed cell return equal values even with no `ext` call in between. -/
theorem exposedReadTwice_cannot_prove_equal (ct : CodeTable) :
    ¬ (∀ [hGS : PionGS .hasLC PionS], hGS.ct = ct →
        @traceIs .hasLC PionS hGS [] ∗ @noCallbacks .hasLC PionS hGS ⊢
          iprop(WP exposedReadTwice @ Stuckness.NotStuck ; ⊤ {{ v, ⌜v = Val.bool true⌝ }})) := by
  intro hwp
  obtain ⟨σ₂, hsteps⟩ := exposedReadTwice_can_differ ct
  have hf : Val.bool false = Val.bool true :=
    pion_result_of_wp (GF := PionS) exposedReadTwice [] ct _ hwp hsteps
  cases hf

/-! ## 3. Sibling preservation and exposed 8-byte buffer read -/

/-- Exposing `x` leaves unexposed sibling `y ↦ 42` untouched across `ext`. -/
def exposeSiblingProg : Expr :=
  (allocE (.bits 32 1#32)).bind fun vx =>
    match vx with
    | .loc x =>
      (allocE (.bits 32 42#32)).bind fun vy =>
        match vy with
        | .loc y =>
          (exposeE x (fun _ => True)).bind fun _ =>
            (extE "c_mutate" [.loc x]).bind fun _ =>
              readE y
        | _ => ubE .typeError
    | _ => ubE .typeError

theorem exposeSiblingProg_wp {hlc : HasLC} {GF : BundledGFunctors} [PionGS hlc GF] (t0 : Trace) :
    (traceIs t0 ∗ noCallbacks : IProp GF) ⊢
      WP exposeSiblingProg @ Stuckness.NotStuck ; ⊤ {{ v, ⌜v = Val.bits 32 42#32⌝ }} := by
  iintro ⟨Htr, Hnocb⟩
  unfold exposeSiblingProg
  iapply wp_bind (K := fun e : Expr => e.bind fun vx =>
    match vx with
    | .loc x => (allocE (.bits 32 42#32)).bind fun vy =>
        match vy with
        | .loc y => (exposeE x (fun _ => True)).bind fun _ => (extE "c_mutate" [.loc x]).bind fun _ => readE y
        | _ => ubE .typeError
    | _ => ubE .typeError)
  iapply wp_alloc (.bits 32 1#32)
  iintro !> %x Hx
  isimp only [ofVal_bind]
  iapply wp_bind (K := fun e : Expr => e.bind fun vy =>
    match vy with
    | .loc y => (exposeE x (fun _ => True)).bind fun _ => (extE "c_mutate" [.loc x]).bind fun _ => readE y
    | _ => ubE .typeError)
  iapply wp_alloc (.bits 32 42#32)
  iintro !> %y Hy
  isimp only [ofVal_bind]
  iapply wp_bind (K := fun e : Expr => e.bind fun _ => (extE "c_mutate" [.loc x]).bind fun _ => readE y)
  iapply wp_expose x (.bits 32 1#32) (fun _ => True)
  isplitl [Hx]; · inext; iexact Hx
  isplitr; · ipureintro; trivial
  isplitr; · simp only [Val.locs_bits, List.filter_nil]; iapply allExposed_nil; itrivial
  iintro !> #HxExp _Hacc
  isimp only [ofVal_bind]
  iapply wp_bind (K := fun e : Expr => e.bind fun _ => readE y)
  have hsat : ExtRetSatisfiable [] (fun _ _ => True) :=
    extRetSatisfiable_const (by simp) (fun _ hm => by cases hm) ⟨.unit, fun _ => trivial, rfl⟩
  have hext := fun Φ => wp_ext (hlc := hlc) (GF := GF) (s := .NotStuck) (E := ⊤) (Φ := Φ)
    "c_mutate" [.loc x] (fun _ _ => True) [] t0 (by simp) hsat
  simp only [List.map_nil] at hext
  iapply hext
  isplitl [Hnocb]; · inext; iexact Hnocb
  isplitr
  · isimp only [Val.locsList, Val.locs, List.append_nil, List.map_nil, List.not_mem_nil, decide_false,
      Bool.not_false, List.filter_cons_of_pos, List.filter_nil]
    iapply allExposed_singleton x (fun _ => True); iexact HxExp
  isplitr; · iapply BigSepL.bigSepL_nil.mpr; itrivial
  isplitl [Htr]; · inext; iexact Htr
  iintro !> %_ %_ %_ %_ %_ _ _ _ _ _ _ _ _ _
  isimp only [ofVal_bind]
  iapply wp_read y (.own 1) (.bits 32 42#32)
  isplitl [Hy]; · inext; iexact Hy
  iintro !> _
  ipureintro; rfl

/-- Zero-initialized length-8 byte array (`List Aeneas.Std.U8`). -/
def zeroBuf8 : List Aeneas.Std.U8 :=
  List.replicate 8 ⟨0#8⟩

/-- Allocates a length-8 byte buffer, exposes it with `byteArrayShape 8`, calls
    `ext "read" [buf]`, reads the exposed buffer back (using `exAcc`), and returns byte 0. -/
def bufReadFirstByte : Expr :=
  (allocE (Codec.encode zeroBuf8)).bind fun vbuf =>
    match vbuf with
    | .loc buf =>
      (exposeE buf (byteArrayShape 8)).bind fun _ =>
        (extE "read" [.loc buf]).bind fun _ =>
          (readE buf).bind fun v =>
            match Codec.decode (α := List Aeneas.Std.U8) v with
            | some (b :: _) => ITree.ret (Codec.encode b)
            | _ => ubE .oob
    | _ => ubE .typeError

theorem bufReadFirstByte_wp {hlc : HasLC} {GF : BundledGFunctors} [PionGS hlc GF] (t0 : Trace) :
    (traceIs t0 ∗ noCallbacks : IProp GF) ⊢
      WP bufReadFirstByte @ Stuckness.NotStuck ; ⊤ {{ v, ⌜Codec.Matches Aeneas.Std.U8 v⌝ }} := by
  iintro ⟨Htr, Hnocb⟩
  unfold bufReadFirstByte
  iapply wp_bind (K := fun e : Expr => e.bind fun vbuf =>
    match vbuf with
    | .loc buf =>
      (exposeE buf (byteArrayShape 8)).bind fun _ =>
        (extE "read" [.loc buf]).bind fun _ =>
          (readE buf).bind fun v =>
            match Codec.decode (α := List Aeneas.Std.U8) v with
            | some (b :: _) => ITree.ret (Codec.encode b)
            | _ => ubE .oob
    | _ => ubE .typeError)
  iapply wp_alloc (Codec.encode zeroBuf8)
  iintro !> %buf Hbuf
  isimp only [ofVal_bind]
  iapply wp_bind (K := fun e : Expr => e.bind fun _ =>
    (extE "read" [.loc buf]).bind fun _ =>
      (readE buf).bind fun v =>
        match Codec.decode (α := List Aeneas.Std.U8) v with
        | some (b :: _) => ITree.ret (Codec.encode b)
        | _ => ubE .oob)
  iapply wp_expose buf (Codec.encode zeroBuf8) (byteArrayShape 8)
  isplitl [Hbuf]; · inext; iexact Hbuf
  isplitr; · ipureintro; exact ⟨zeroBuf8, by simp [zeroBuf8], rfl⟩
  isplitr; · rw [byteArray_locs_nil]; simp only [List.filter_nil]; iapply allExposed_nil; itrivial
  iintro !> #HbufExp Hacc
  isimp only [ofVal_bind]
  iapply wp_bind (K := fun e : Expr => e.bind fun _ =>
    (readE buf).bind fun v =>
      match Codec.decode (α := List Aeneas.Std.U8) v with
      | some (b :: _) => ITree.ret (Codec.encode b)
      | _ => ubE .oob)
  have hsat : ExtRetSatisfiable [] (fun _ _ => True) :=
    extRetSatisfiable_const (by simp) (fun _ hm => by cases hm) ⟨.unit, fun _ => trivial, rfl⟩
  have hext := fun Φ => wp_ext (hlc := hlc) (GF := GF) (s := .NotStuck) (E := ⊤) (Φ := Φ)
    "read" [.loc buf] (fun _ _ => True) [] t0 (by simp) hsat
  simp only [List.map_nil] at hext
  iapply hext
  isplitl [Hnocb]; · inext; iexact Hnocb
  isplitr
  · isimp only [Val.locsList, Val.locs, List.append_nil, List.map_nil, List.not_mem_nil, decide_false,
      Bool.not_false, List.filter_cons_of_pos, List.filter_nil]
    iapply allExposed_singleton buf (byteArrayShape 8); iexact HbufExp
  isplitr; · iapply BigSepL.bigSepL_nil.mpr; itrivial
  isplitl [Htr]; · inext; iexact Htr
  iintro !> %_ %_ %_ %_ %_ _ _ _ _ _ _ _ _ _
  isimp only [ofVal_bind]
  iapply wp_bind (K := fun e : Expr => e.bind fun v =>
    match Codec.decode (α := List Aeneas.Std.U8) v with
    | some (b :: _) => ITree.ret (Codec.encode b)
    | _ => ubE .oob)
  iapply wp_read_exposed buf (.own 1) (byteArrayShape 8)
  iframe HbufExp
  isplitl [Hacc]; · inext; iexact Hacc
  iintro !> %v %hsh _ _
  isimp only [ofVal_bind]
  obtain ⟨bs, hlen, rfl⟩ := hsh
  rw [Codec.decode_encode]
  cases bs with
  | nil => simp at hlen
  | cons b tl =>
    iapply wp_value'
    ipureintro
    exact Codec.matches_encode b

theorem bufReadFirstByte_adequate (ct : CodeTable) :
    adequate .NotStuck bufReadFirstByte ⟨∅, [], [], ct⟩
      (fun v _ => Codec.Matches Aeneas.Std.U8 v) :=
  pion_adequate (GF := PionS) bufReadFirstByte [] ct (Codec.Matches Aeneas.Std.U8) fun _ =>
    bufReadFirstByte_wp []

/-! ## 4. With only one exposed object, `extT (Ref I32)` can return a new one -/

/-- Allocates and exposes ONE `I32` cell `l1`, calls `extT (Ref Aeneas.Std.I32) "make_ref" []`,
    and returns whether the returned reference equals `l1`. -/
def extRefSameCheck : Expr :=
  (allocE (.bits 32 1#32)).bind fun vx =>
    match vx with
    | .loc l1 =>
      (exposeE l1 (Codec.Matches Aeneas.Std.I32)).bind fun _ =>
        (liftVal (extT (Ref Aeneas.Std.I32) "make_ref" [])).bind fun vr =>
          match vr with
          | .loc l2 => ITree.ret (.bool (l1 == l2))
          | _ => ubE .typeError
    | _ => ubE .typeError

/-- Concrete execution where C allocates a brand-new exposed cell `1 ≠ 0` and
    returns `.loc 1`, so `extRefSameCheck` returns `false`. -/
theorem extRef_can_return_new_loc (ct : CodeTable) :
    ∃ σ₂ : PionState,
      ([extRefSameCheck], ⟨∅, [], [], ct⟩) -·->ₜₚ* ([ITree.ret (.bool false)], σ₂) := by
  let σ0 : PionState := ⟨∅, [], [], ct⟩
  let shI32 : Val → Prop := Codec.Matches Aeneas.Std.I32
  let c1 : Cell := Cell.mk (.bits 32 1#32) .idle false (fun _ => True)
  let c1Exp : Cell := { c1 with exposed := true, shape := shI32 }
  let c2Exp : Cell := Cell.mk (.bits 32 7#32) .idle true shI32
  let h1 : PionMapF Cell := Iris.Std.insert ∅ 0 c1
  let h2 : PionMapF Cell := Iris.Std.insert h1 0 c1Exp
  let h3 : PionMapF Cell := Iris.Std.insert h2 1 c2Exp
  let σ1 : PionState := { σ0 with heap := h1 }
  let σ2 : PionState := { σ1 with heap := h2 }
  let σ3 : PionState := { σ2 with trace := [.call 0 "make_ref" [] []] }
  let σ4 : PionState := { σ3 with heap := h3, trace := [.call 0 "make_ref" [] [], .ret 0 (.loc 1) []] }
  let kFinal : Val → Expr := fun vr =>
    match vr with | .loc l2 => ITree.ret (.bool (0 == l2)) | _ => ubE .typeError
  let kDec : Val → Expr := fun v =>
    ((match Codec.decode (α := Ref Aeneas.Std.I32) v with
      | some a => pure a | none => ubM .typeError).bind fun a =>
        ITree.ret (Codec.encode a)).bind kFinal
  let e1 : Expr := (exposeE 0 shI32).bind fun _ =>
    (liftVal (extT (Ref Aeneas.Std.I32) "make_ref" [])).bind kFinal
  let e2 : Expr := (liftVal (extT (Ref Aeneas.Std.I32) "make_ref" [])).bind kFinal
  let e3 : Expr := ((extWaitE).bind fun _ =>
    ITree.vis (E := PionE) (.extRet 0 [] (Codec.retOk (Ref Aeneas.Std.I32))) kDec)
  let e4 : Expr := ITree.vis (E := PionE) (.extRet 0 [] (Codec.retOk (Ref Aeneas.Std.I32))) kDec
  have hstep1 : ([extRefSameCheck], σ0) -·->ₜₚ ([e1], σ1) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (extRefSameCheck, σ0) [] (e1, σ1, []) := by
      unfold extRefSameCheck allocE; rw [itree_vis_bind]
      have h := PionPrimStep.alloc_step (v := .bits 32 1#32)
        (k := fun l => (ITree.ret (Val.loc l)).bind fun vx =>
          match vx with
          | .loc l1 => (exposeE l1 shI32).bind fun _ =>
              (liftVal (extT (Ref Aeneas.Std.I32) "make_ref" [])).bind fun vr =>
                match vr with | .loc l2 => ITree.ret (.bool (l1 == l2)) | _ => ubE .typeError
          | _ => ubE .typeError)
        (σ := σ0) (l := 0) (LawfulPartialMap.get?_empty 0)
      rw [itree_ret_bind] at h; exact h
    simpa using Language.Step.atomic hprim [] []
  have hstep2 : ([e1], σ1) -·->ₜₚ ([e2], σ2) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e1, σ1) [] (e2, σ2, []) := by
      dsimp only [e1]; unfold exposeE exposeManyE; rw [itree_vis_bind]
      have hall : ∀ l sh, (l, sh) ∈ [(0, shI32)] →
          ∃ c : Cell, Iris.Std.get? σ1.heap l = some c ∧ c.lock = .idle ∧ c.exposed = false ∧
            sh c.val ∧ c.val.allLocs (fun l' => isExposed σ1.heap l' ∨ l' ∈ [(0, shI32)].map Prod.fst) := by
        intro l sh hm
        rcases List.mem_cons.mp hm with heq | hnil
        · cases heq
          exact ⟨c1, LawfulPartialMap.get?_insert_eq rfl, rfl, rfl,
            Codec.matches_encode (⟨1#32⟩ : Aeneas.Std.I32), Val.allLocs_of_locs_nil rfl⟩
        · cases hnil
      have h := PionPrimStep.expose_step (entries := [(0, shI32)])
        (k := fun _ => (ITree.ret Val.unit).bind fun _ => e2) (σ := σ1) (by simp) hall
      have hheap : applyExpose σ1.heap [(0, shI32)] = h2 := by
        unfold applyExpose; simp only [List.foldl_cons, List.foldl_nil]
        change (match Iris.Std.get? h1 0 with | some c => Iris.Std.insert h1 0 _ | none => h1) = h2
        rw [LawfulPartialMap.get?_insert_eq rfl]
      rw [hheap] at h
      have heq : (ITree.ret (E := PionE) Val.unit).bind (fun _ => e2) = e2 := itree_ret_bind _ _
      rw [← heq]; exact h
    simpa using Language.Step.atomic hprim [] []
  have he2_eq : e2 = ITree.vis (E := PionE) (.extStart "make_ref" [] []) (fun cid =>
      (extWaitE).bind fun _ =>
        ITree.vis (E := PionE) (.extRet cid [] (Codec.retOk (Ref Aeneas.Std.I32))) kDec) := by
    dsimp only [e2, kDec]; unfold liftVal extT
    rw [itree_vis_bind, itree_vis_bind]
    congr 1; funext cid
    rw [itree_bind_assoc, itree_bind_assoc]
    congr 1; funext _
    rw [itree_vis_bind]
    congr 1; funext v
    cases Codec.decode (α := Ref Aeneas.Std.I32) v with
    | none =>
      dsimp only
      unfold ubM failM; rw [itree_vis_bind, itree_vis_bind, itree_vis_bind]
      congr 1; funext e; exact PEmpty.elim e
    | some a =>
      dsimp only
      change (ITree.ret a).bind _ = ((ITree.ret a).bind _).bind _
      simp only [itree_ret_bind]
  have hstep3 : ([e2], σ2) -·->ₜₚ ([e3], σ3) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e2, σ2) [] (e3, σ3, []) := by
      rw [he2_eq]
      exact PionPrimStep.extStart_step (fnName := "make_ref") (args := []) (lend := [])
        (σ := σ2) (by simp) (Val.allLocsList_nil _) (fun _ hm => by cases hm)
    simpa using Language.Step.atomic hprim [] []
  have hstep4 : ([e3], σ3) -·->ₜₚ ([e4], σ3) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e3, σ3) [] (e4, σ3, []) := by
      dsimp only [e3]; unfold extWaitE; rw [itree_vis_bind]
      have h := PionPrimStep.extWait_done_step
        (k := fun _ => (ITree.ret Val.unit).bind fun _ => e4) (σ := σ3)
      have heq : (ITree.ret (E := PionE) Val.unit).bind (fun _ => e4) = e4 := itree_ret_bind _ _
      rw [← heq]; exact h
    simpa using Language.Step.atomic hprim [] []
  have hrel23 : ExtRetHeapRel [] h2 h3 := by
    rw [ExtRetHeapRel.nil_iff]
    intro l
    by_cases h0 : l = 0
    · subst h0
      rw [LawfulPartialMap.get?_insert_eq rfl]
      simp only [c1Exp, ↓reduceIte]
      refine ⟨.bits 32 1#32, Codec.matches_encode (⟨1#32⟩ : Aeneas.Std.I32),
        Val.allLocs_of_locs_nil rfl, ?_⟩
      dsimp only [h3]
      rw [LawfulPartialMap.get?_insert_ne (by decide), LawfulPartialMap.get?_insert_eq rfl]
    · by_cases h1l : l = 1
      · subst h1l
        have hg2 : Iris.Std.get? h2 1 = none := by
          dsimp only [h2, h1]
          rw [LawfulPartialMap.get?_insert_ne (by decide),
              LawfulPartialMap.get?_insert_ne (by decide),
              LawfulPartialMap.get?_empty]
        rw [hg2]; right
        exact ⟨c2Exp, LawfulPartialMap.get?_insert_eq rfl, rfl, rfl,
          Codec.matches_encode (⟨7#32⟩ : Aeneas.Std.I32), Val.allLocs_of_locs_nil rfl⟩
      · have hg2 : Iris.Std.get? h2 l = none := by
          dsimp only [h2, h1]
          rw [LawfulPartialMap.get?_insert_ne (Ne.symm h0),
              LawfulPartialMap.get?_insert_ne (Ne.symm h0),
              LawfulPartialMap.get?_empty]
        have hg3 : Iris.Std.get? h3 l = none := by
          dsimp only [h3]
          rw [LawfulPartialMap.get?_insert_ne (Ne.symm h1l), hg2]
        rw [hg2, hg3]; left; rfl
  have hstep5 : ([e4], σ3) -·->ₜₚ ([ITree.ret (.bool false)], σ4) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e4, σ3) [] (ITree.ret (.bool false), σ4, []) := by
      dsimp only [e4]
      have hretOk : Codec.retOk (Ref Aeneas.Std.I32) (extRetExpRel [] h3) (.loc 1) :=
        ⟨1, rfl, Or.inl ⟨c2Exp, LawfulPartialMap.get?_insert_eq rfl, rfl, fun _ hv => hv⟩⟩
      have hretExp : (Val.loc 1).allLocs (fun l => isExposed h3 l ∨ l ∈ ([] : List LendSpec).map LendSpec.loc) := by
        intro x hx; simp only [Val.locs_loc, List.mem_singleton] at hx; subst hx
        exact Or.inl ⟨c2Exp, LawfulPartialMap.get?_insert_eq rfl, rfl⟩
      have h := PionPrimStep.extRet_step (cid := 0) (lend := [])
        (retOk := Codec.retOk (Ref Aeneas.Std.I32)) (ret := .loc 1) (k := kDec)
        (σ := σ3) (h' := h3) (by simp) hrel23 hretOk hretExp
      have hk : kDec (.loc 1) = ITree.ret (.bool false) := by
        dsimp only [kDec, kFinal]
        change ((ITree.ret (E := PionE) (⟨1⟩ : Ref Aeneas.Std.I32)).bind
          (fun a => ITree.ret (Codec.encode a))).bind _ = _
        rw [itree_ret_bind, itree_ret_bind]; rfl
      rw [hk] at h; exact h
    simpa using Language.Step.atomic hprim [] []
  have hreach : ([extRefSameCheck], σ0) -·->ₜₚ* ([ITree.ret (.bool false)], σ4) :=
    (((((FromMathlib.Relation.ReflTransGen.refl).tail hstep1).tail hstep2).tail hstep3).tail hstep4).tail hstep5
  exact ⟨σ4, hreach⟩

/-- Soundness consequence: when only one object is exposed, no Iris `WP` can prove
    `extT (Ref I32)` returns that same object. -/
theorem extRef_cannot_prove_same_loc (ct : CodeTable) :
    ¬ (∀ [hGS : PionGS .hasLC PionS], hGS.ct = ct →
        @traceIs .hasLC PionS hGS [] ∗ @noCallbacks .hasLC PionS hGS ⊢
          iprop(WP extRefSameCheck @ Stuckness.NotStuck ; ⊤ {{ v, ⌜v = Val.bool true⌝ }})) := by
  intro hwp
  obtain ⟨σ₂, hsteps⟩ := extRef_can_return_new_loc ct
  have hf : Val.bool false = Val.bool true :=
    pion_result_of_wp (GF := PionS) extRefSameCheck [] ct _ hwp hsteps
  cases hf

/-- Positive typed `extT (Ref I32)` verification: returns `r : Ref Aeneas.Std.I32`
    together with some real exposed shape `sh'` implying `Codec.Matches Aeneas.Std.I32`
    even when zero objects were previously exposed. -/
theorem extRef_twp {hlc : HasLC} {GF : BundledGFunctors} [PionGS hlc GF] (t0 : Trace) :
    (traceIs t0 ∗ noCallbacks : IProp GF) ⊢
      twpM (extT (Ref Aeneas.Std.I32) "make_ref" [])
        (fun r => iprop(∃ sh' : Val → Prop, ⌜∀ v, sh' v → Codec.Matches Aeneas.Std.I32 v⌝ ∗ exposed r.loc sh')) := by
  iintro ⟨Htr, Hnocb⟩
  have hsat : ExtRetSatisfiable [] (Codec.retOk (Ref Aeneas.Std.I32)) :=
    extRetSatisfiable_ref (by simp) (fun _ hm => by cases hm) (⟨0#32⟩ : Aeneas.Std.I32) rfl
  have hext := twpM_extT (hlc := hlc) (GF := GF) (α := Ref Aeneas.Std.I32)
    "make_ref" [] [] t0 (by simp) hsat
    (fun r => iprop(∃ sh' : Val → Prop, ⌜∀ v, sh' v → Codec.Matches Aeneas.Std.I32 v⌝ ∗ exposed r.loc sh'))
  simp only [List.map_nil] at hext
  iapply hext
  iframe Hnocb Htr
  isplitr; · isimp only [Val.locsList, List.filter_nil]; iapply allExposed_nil; itrivial
  isplitr; · iapply BigSepL.bigSepL_nil.mpr; itrivial
  iintro %r %ret %lentOut %expRel %newLocs %lrcpts _ _ %hdec %hretOk #Horacle _ _ _ _ _
  obtain ⟨l, rfl, hexpRel⟩ := hretOk
  have hrl : r.loc = l := by
    change some (⟨l⟩ : Ref Aeneas.Std.I32) = some r at hdec
    cases hdec; rfl
  rw [hrl]
  isimp only [extRetOracle] at Horacle
  icases Horacle $$ %l %(Codec.Matches Aeneas.Std.I32) %hexpRel with (Hexp | %hlent)
  · iexact Hexp
  · cases hlent.1

/-! ## 5. One-shot `lend` 8-byte buffer (positive write/read + negative race) -/

/-- Replace byte 0 of an 8-byte array with `b0`. -/
def setByte0 (b0 : Aeneas.Std.U8) : List Aeneas.Std.U8 → List Aeneas.Std.U8
  | _ :: tl => b0 :: tl
  | [] => [b0]

/-- Positive `lend` program: allocates an 8-byte buffer, lends it `.readWrite` to
    `ext "read"` (NOT `expose`!), writes `99#u8` to byte 0 after return, reads the
    buffer back, and returns byte 0 (guaranteed to be `99#u8`). -/
def lendBufWriteRead : Expr :=
  (allocE (Codec.encode zeroBuf8)).bind fun vbuf =>
    match vbuf with
    | .loc buf =>
      (extE "read" [.loc buf] (fun _ _ => True) [⟨buf, .readWrite, byteArrayShape 8⟩]).bind fun _ =>
        (readE buf).bind fun v1 =>
          match Codec.decode (α := List Aeneas.Std.U8) v1 with
          | some bs =>
            (writeE buf (Codec.encode (setByte0 ⟨99#8⟩ bs))).bind fun _ =>
              (readE buf).bind fun v2 =>
                match Codec.decode (α := List Aeneas.Std.U8) v2 with
                | some (b :: _) => ITree.ret (Codec.encode b)
                | _ => ubE .oob
          | none => ubE .typeError
    | _ => ubE .typeError

/-- Iris proof: because `buf` was lent (not permanently exposed), after `read` returns
    Pion regains exclusive `buf ↦ v'`, so writing `99#u8` to byte 0 and reading back
    deterministically returns `99#u8`. -/
theorem lendBufWriteRead_wp {hlc : HasLC} {GF : BundledGFunctors} [PionGS hlc GF] (t0 : Trace) :
    (traceIs t0 ∗ noCallbacks : IProp GF) ⊢
      WP lendBufWriteRead @ Stuckness.NotStuck ; ⊤ {{ v, ⌜v = Codec.encode (⟨99#8⟩ : Aeneas.Std.U8)⌝ }} := by
  iintro ⟨Htr, Hnocb⟩
  unfold lendBufWriteRead
  iapply wp_bind (K := fun e : Expr => e.bind fun vbuf =>
    match vbuf with
    | .loc buf =>
      (extE "read" [.loc buf] (fun _ _ => True) [⟨buf, .readWrite, byteArrayShape 8⟩]).bind fun _ =>
        (readE buf).bind fun v1 =>
          match Codec.decode (α := List Aeneas.Std.U8) v1 with
          | some bs =>
            (writeE buf (Codec.encode (setByte0 ⟨99#8⟩ bs))).bind fun _ =>
              (readE buf).bind fun v2 =>
                match Codec.decode (α := List Aeneas.Std.U8) v2 with
                | some (b :: _) => ITree.ret (Codec.encode b)
                | _ => ubE .oob
          | none => ubE .typeError
    | _ => ubE .typeError)
  iapply wp_alloc (Codec.encode zeroBuf8)
  iintro !> %buf Hbuf
  isimp only [ofVal_bind]
  let lp : LendPre := ⟨buf, .readWrite, byteArrayShape 8, .own 1, Codec.encode zeroBuf8⟩
  have hsat : ExtRetSatisfiable ([lp].map LendPre.toSpec) (fun _ _ => True) :=
    extRetSatisfiable_const (by simp [lp, LendPre.toSpec])
      (fun s hs _ => by
        simp only [List.map_cons, List.map_nil, List.mem_singleton] at hs
        subst hs
        exact ⟨Codec.encode zeroBuf8, ⟨zeroBuf8, by simp [zeroBuf8], rfl⟩, byteArray_locs_nil zeroBuf8⟩)
      ⟨.unit, fun _ => trivial, rfl⟩
  iapply wp_bind (K := fun e : Expr => e.bind fun _ =>
    (readE buf).bind fun v1 =>
      match Codec.decode (α := List Aeneas.Std.U8) v1 with
      | some bs =>
        (writeE buf (Codec.encode (setByte0 ⟨99#8⟩ bs))).bind fun _ =>
          (readE buf).bind fun v2 =>
            match Codec.decode (α := List Aeneas.Std.U8) v2 with
            | some (b :: _) => ITree.ret (Codec.encode b)
            | _ => ubE .oob
      | none => ubE .typeError)
  have hext := fun Φ => wp_ext (hlc := hlc) (GF := GF) (s := .NotStuck) (E := ⊤) (Φ := Φ)
    "read" [.loc buf] (fun _ _ => True) [lp] t0 (by simp [lp]) hsat
  simp only [List.map_cons, List.map_nil, lp, LendPre.toSpec] at hext
  iapply hext
  isplitl [Hnocb]; · inext; iexact Hnocb
  isplitr
  · have hfilt : (Val.locsList [.loc buf]).filter (fun l => !(l ∈ [buf])) = [] := by
      simp [Val.locsList, Val.locs]
    isimp only [hfilt]
    iapply allExposed_nil; itrivial
  isplitl [Hbuf]
  · iapply BigSepL.bigSepL_cons.mpr
    isplitl [Hbuf]
    · isimp only [lp, lendPreRes, lendPreLocsExposed]
      iframe Hbuf
      isplitr
      · ipureintro; exact ⟨zeroBuf8, by simp [zeroBuf8], rfl⟩
      rw [byteArray_locs_nil]
      iapply allExposed_nil; itrivial
    · iapply BigSepL.bigSepL_nil.mpr; itrivial
  isplitl [Htr]; · inext; iexact Htr
  iintro !> %_ %lentOut %_ %_ %lrcpts %hmatch %hlen _ _ _ _ Hpost _ _
  isimp only [ofVal_bind]
  cases hmatch with
  | @cons _ r0 _ rcpts' hsr hnil =>
    cases hnil
    cases lentOut with
    | nil => simp at hlen
    | cons v1 tlOut =>
      cases tlOut with
      | cons _ _ => simp at hlen
      | nil =>
        cases r0 with
        | read _ _ _ _ => cases hsr.2.1
        | write l' _ sh' =>
          obtain ⟨hl_eq, _, hsh_eq, _⟩ := hsr
          dsimp only [lp] at hl_eq hsh_eq
          subst hl_eq hsh_eq
          isimp only [List.zip_cons_cons] at Hpost
          icases BigSepL.bigSepL_cons.mp $$ Hpost with ⟨Hpost0, _⟩
          isimp only [lendPostResAt] at Hpost0
          icases Hpost0 with ⟨%hsh1, _, Hbuf1⟩
          obtain ⟨bs, hlenBs, rfl⟩ := hsh1
          iapply wp_bind (K := fun e : Expr => e.bind fun v1 =>
            match Codec.decode (α := List Aeneas.Std.U8) v1 with
            | some bs =>
              (writeE buf (Codec.encode (setByte0 ⟨99#8⟩ bs))).bind fun _ =>
                (readE buf).bind fun v2 =>
                  match Codec.decode (α := List Aeneas.Std.U8) v2 with
                  | some (b :: _) => ITree.ret (Codec.encode b)
                  | _ => ubE .oob
            | none => ubE .typeError)
          iapply wp_read buf (.own 1) (Codec.encode bs)
          isplitl [Hbuf1]; · inext; iexact Hbuf1
          iintro !> Hbuf1
          isimp only [ofVal_bind]
          rw [Codec.decode_encode]
          iapply wp_bind (K := fun e : Expr => e.bind fun _ =>
            (readE buf).bind fun v2 =>
              match Codec.decode (α := List Aeneas.Std.U8) v2 with
              | some (b :: _) => ITree.ret (Codec.encode b)
              | _ => ubE .oob)
          iapply wp_write buf (Codec.encode bs) (Codec.encode (setByte0 ⟨99#8⟩ bs))
          isplitl [Hbuf1]; · inext; iexact Hbuf1
          iintro !> Hbuf2
          isimp only [ofVal_bind]
          iapply wp_bind (K := fun e : Expr => e.bind fun v2 =>
            match Codec.decode (α := List Aeneas.Std.U8) v2 with
            | some (b :: _) => ITree.ret (Codec.encode b)
            | _ => ubE .oob)
          iapply wp_read buf (.own 1) (Codec.encode (setByte0 ⟨99#8⟩ bs))
          isplitl [Hbuf2]; · inext; iexact Hbuf2
          iintro !> _
          isimp only [ofVal_bind]
          rw [Codec.decode_encode]
          cases bs with
          | nil => simp at hlenBs
          | cons _ tl =>
            simp only [setByte0]
            iapply wp_value'
            ipureintro; rfl

/-- Iris-free adequacy for `lendBufWriteRead`. -/
theorem lendBufWriteRead_adequate (ct : CodeTable) :
    adequate .NotStuck lendBufWriteRead ⟨∅, [], [], ct⟩
      (fun v _ => v = Codec.encode (⟨99#8⟩ : Aeneas.Std.U8)) :=
  pion_adequate (GF := PionS) lendBufWriteRead [] ct
    (fun v => v = Codec.encode (⟨99#8⟩ : Aeneas.Std.U8)) fun _ =>
      lendBufWriteRead_wp []

/-- Negative `lend` program: spawns a concurrent thread reading `buf` while main
    thread lends `buf` `.readWrite` to `ext "read"`. -/
def lendRaceCodeTable : CodeTable
  | "lendRace::reader" => some fun env _ =>
      match env with
      | [.loc l] => readE l
      | _ => ubE .typeError
  | _ => none

def lendBufConcurrentRead : Expr :=
  (allocE (Codec.encode zeroBuf8)).bind fun vbuf =>
    match vbuf with
    | .loc buf =>
      (spawnE "lendRace::reader" [.loc buf]).bind fun _ =>
        extE "read" [.loc buf] (fun _ _ => True) [⟨buf, .readWrite, byteArrayShape 8⟩]
    | _ => ubE .typeError

/-- Concrete interleaving: main thread executes `extStart` (write-locking `buf`),
    and the spawned reader thread is stuck at `readStart buf`. -/
theorem lendBufConcurrentRead_can_stick :
    ∃ (t2 : List Expr) (σ₂ : PionState) (e_stuck : Expr),
      ([lendBufConcurrentRead], ⟨∅, [], [], lendRaceCodeTable⟩) -·->ₜₚ* (t2, σ₂) ∧
      e_stuck ∈ t2 ∧
      ¬ PrimStep.NotStuck (e_stuck, σ₂) := by
  let σ0 : PionState := ⟨∅, [], [], lendRaceCodeTable⟩
  let c0 : Cell := Cell.mk (Codec.encode zeroBuf8) .idle false (fun _ => True)
  let cWr : Cell := { c0 with lock := .writing }
  let h1 : PionMapF Cell := Iris.Std.insert ∅ 0 c0
  let h2 : PionMapF Cell := Iris.Std.insert h1 0 cWr
  let lend0 : List LendSpec := [⟨0, .readWrite, byteArrayShape 8⟩]
  let σ1 : PionState := { σ0 with heap := h1 }
  let σ2 : PionState := { σ1 with heap := h2, trace := [.call 0 "read" [.loc 0] [Codec.encode zeroBuf8]] }
  let e1 : Expr := (spawnE "lendRace::reader" [.loc 0]).bind fun _ =>
    extE "read" [.loc 0] (fun _ _ => True) lend0
  let eMain : Expr := extE "read" [.loc 0] (fun _ _ => True) lend0
  let eMainMid : Expr := (extWaitE).bind fun _ => extRetE 0 lend0 (fun _ _ => True)
  let eReader : Expr := readE 0
  have hstep1 : ([lendBufConcurrentRead], σ0) -·->ₜₚ ([e1], σ1) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (lendBufConcurrentRead, σ0) [] (e1, σ1, []) := by
      unfold lendBufConcurrentRead allocE; rw [itree_vis_bind]
      have h := PionPrimStep.alloc_step (v := Codec.encode zeroBuf8)
        (k := fun l => (ITree.ret (Val.loc l)).bind fun vbuf =>
          match vbuf with
          | .loc buf => (spawnE "lendRace::reader" [.loc buf]).bind fun _ =>
              extE "read" [.loc buf] (fun _ _ => True) [⟨buf, .readWrite, byteArrayShape 8⟩]
          | _ => ubE .typeError)
        (σ := σ0) (l := 0) (LawfulPartialMap.get?_empty 0)
      rw [itree_ret_bind] at h; exact h
    simpa using Language.Step.atomic hprim [] []
  have hstep2 : ([e1], σ1) -·->ₜₚ ([eMain, eReader], σ1) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e1, σ1) [] (eMain, σ1, [eReader]) := by
      dsimp only [e1]; unfold spawnE; rw [itree_vis_bind]
      have h := PionPrimStep.spawn_step (id := "lendRace::reader") (env := [.loc 0])
        (k := fun _ => (ITree.ret Val.unit).bind fun _ => eMain)
        (σ := σ1) (body := fun env _ => match env with | [.loc l] => readE l | _ => ubE .typeError) rfl
      have heq : (ITree.ret (E := PionE) Val.unit).bind (fun _ => eMain) = eMain := itree_ret_bind _ _
      rw [← heq]; exact h
    simpa using Language.Step.atomic hprim [] []
  have hstep3 : ([eMain, eReader], σ1) -·->ₜₚ ([eMainMid, eReader], σ2) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (eMain, σ1) [] (eMainMid, σ2, []) := by
      dsimp only [eMain, eMainMid]; unfold extE
      have hargs : Val.allLocsList (fun l => isExposed σ1.heap l ∨ l ∈ lend0.map LendSpec.loc) [.loc 0] := by
        intro l hl; simp only [Val.locsList, Val.locs, List.append_nil, List.mem_singleton] at hl
        subst hl; right; simp [lend0]
      have hlend : ∀ s ∈ lend0, ∃ c : Cell, Iris.Std.get? σ1.heap s.loc = some c ∧ c.exposed = false ∧
          match s.mode with
          | .readOnly => c.lock ≠ .writing ∧ c.val.allLocs (fun l' => isExposed σ1.heap l' ∨ l' ∈ lend0.map LendSpec.loc)
          | .readWrite => c.lock = .idle ∧ c.val.allLocs (isExposed σ1.heap) ∧ s.shape c.val := by
        intro s hs; simp only [lend0, List.mem_singleton] at hs; subst hs
        exact ⟨c0, LawfulPartialMap.get?_insert_eq rfl, rfl,
          rfl, Val.allLocs_of_locs_nil (byteArray_locs_nil zeroBuf8),
          ⟨zeroBuf8, by simp [zeroBuf8], rfl⟩⟩
      have h := PionPrimStep.extStart_step (fnName := "read") (args := [.loc 0]) (lend := lend0)
        (k := fun cid => (extWaitE).bind fun _ => extRetE cid lend0 (fun _ _ => True))
        (σ := σ1) (by simp [lend0]) hargs hlend
      have hheap : acquireLend σ1.heap lend0 = h2 := by
        unfold acquireLend; simp only [lend0, List.foldl_cons, List.foldl_nil]
        change (match Iris.Std.get? h1 0 with | some c => Iris.Std.insert h1 0 _ | none => h1) = h2
        rw [LawfulPartialMap.get?_insert_eq rfl]
      have hlvals : lendVals σ1.heap lend0 = [Codec.encode zeroBuf8] := by
        unfold lendVals; simp only [lend0, List.map_cons, List.map_nil]
        change [match Iris.Std.get? h1 0 with | some c => c.val | none => .unit] = _
        rw [LawfulPartialMap.get?_insert_eq rfl]
      rw [hheap, hlvals] at h; exact h
    simpa using Language.Step.atomic hprim [] [eReader]
  have hstuck : ¬ PrimStep.NotStuck (eReader, σ2) := by
    rintro (hval | ⟨obs, e', σ', efs, hstep⟩)
    · simp [eReader, readE] at hval
    · generalize heq : eReader = lhs at hstep
      cases hstep with
      | readStart_idle_step hget hlk =>
        obtain ⟨heq1, _⟩ := ITree.vis_inj heq; cases heq1
        have hg : Iris.Std.get? σ2.heap 0 = some cWr := LawfulPartialMap.get?_insert_eq rfl
        rw [hg] at hget; cases hget; cases hlk
      | readStart_reading_step hget hlk =>
        obtain ⟨heq1, _⟩ := ITree.vis_inj heq; cases heq1
        have hg : Iris.Std.get? σ2.heap 0 = some cWr := LawfulPartialMap.get?_insert_eq rfl
        rw [hg] at hget; cases hget; cases hlk
      | div_step => exact ITree.vis_ne_div heq
      | _ => cases (ITree.vis_inj heq).1
  have hreach : ([lendBufConcurrentRead], σ0) -·->ₜₚ* ([eMainMid, eReader], σ2) :=
    (((FromMathlib.Relation.ReflTransGen.refl).tail hstep1).tail hstep2).tail hstep3
  exact ⟨[eMainMid, eReader], σ2, eReader, hreach, by simp, hstuck⟩

theorem lendBufConcurrentRead_cannot_verify :
    ¬ (∀ [hGS : PionGS .hasLC PionS], hGS.ct = lendRaceCodeTable →
        @traceIs .hasLC PionS hGS [] ∗ @noCallbacks .hasLC PionS hGS ⊢
          iprop(WP lendBufConcurrentRead @ Stuckness.NotStuck ; ⊤ {{ _v, True }})) := by
  intro hwp
  obtain ⟨t2, σ₂, e_stuck, hsteps, hmem, hstuck⟩ := lendBufConcurrentRead_can_stick
  exact hstuck (pion_not_stuck_of_wp (GF := PionS) lendBufConcurrentRead [] lendRaceCodeTable hwp hsteps hmem)

/-! ## 6. Missing-expose check: passing an unexposed, un-lent location to `ext` gets stuck -/

def unexposedExtArg : Expr :=
  (allocE (.bits 32 1#32)).bind fun vx =>
    match vx with
    | .loc x => extE "c_use" [.loc x]
    | _ => ubE .typeError

theorem unexposedExtArg_can_stick (ct : CodeTable) :
    ∃ (t2 : List Expr) (σ₂ : PionState) (e_stuck : Expr),
      ([unexposedExtArg], ⟨∅, [], [], ct⟩) -·->ₜₚ* (t2, σ₂) ∧
      e_stuck ∈ t2 ∧
      ¬ PrimStep.NotStuck (e_stuck, σ₂) := by
  let σ0 : PionState := ⟨∅, [], [], ct⟩
  let c1 : Cell := Cell.mk (.bits 32 1#32) .idle false (fun _ => True)
  let h1 : PionMapF Cell := Iris.Std.insert ∅ 0 c1
  let σ1 : PionState := { σ0 with heap := h1 }
  let e1 : Expr := extE "c_use" [.loc 0]
  have hstep1 : ([unexposedExtArg], σ0) -·->ₜₚ ([e1], σ1) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (unexposedExtArg, σ0) [] (e1, σ1, []) := by
      unfold unexposedExtArg allocE; rw [itree_vis_bind]
      have h := PionPrimStep.alloc_step (v := .bits 32 1#32)
        (k := fun l => (ITree.ret (Val.loc l)).bind fun vx =>
          match vx with | .loc x => extE "c_use" [.loc x] | _ => ubE .typeError)
        (σ := σ0) (l := 0) (LawfulPartialMap.get?_empty 0)
      rw [itree_ret_bind] at h; exact h
    simpa using Language.Step.atomic hprim [] []
  have hnotExp : ¬ isExposed σ1.heap 0 := by
    rintro ⟨c, hc, hexp⟩
    have hg : Iris.Std.get? σ1.heap 0 = some c1 := LawfulPartialMap.get?_insert_eq rfl
    rw [hg] at hc; cases hc; cases hexp
  have hstuck : ¬ PrimStep.NotStuck (e1, σ1) := by
    rintro (hval | ⟨obs, e', σ', efs, hstep⟩)
    · simp [e1, extE] at hval
    · generalize heq : e1 = lhs at hstep
      cases hstep with
      | extStart_step _ hargs _ =>
        obtain ⟨heq1, _⟩ := ITree.vis_inj heq; cases heq1
        rcases hargs 0 (by simp [Val.locsList, Val.locs]) with hexp | hmem
        · exact hnotExp hexp
        · simp at hmem
      | div_step => exact ITree.vis_ne_div heq
      | _ => cases (ITree.vis_inj heq).1
  have hreach : ([unexposedExtArg], σ0) -·->ₜₚ* ([e1], σ1) :=
    (FromMathlib.Relation.ReflTransGen.refl).tail hstep1
  exact ⟨[e1], σ1, e1, hreach, by simp, hstuck⟩

theorem unexposedExtArg_cannot_verify (ct : CodeTable) :
    ¬ (∀ [hGS : PionGS .hasLC PionS], hGS.ct = ct →
        @traceIs .hasLC PionS hGS [] ∗ @noCallbacks .hasLC PionS hGS ⊢
          iprop(WP unexposedExtArg @ Stuckness.NotStuck ; ⊤ {{ _v, True }})) := by
  intro hwp
  obtain ⟨t2, σ₂, e_stuck, hsteps, hmem, hstuck⟩ := unexposedExtArg_can_stick ct
  exact hstuck (pion_not_stuck_of_wp (GF := PionS) unexposedExtArg [] ct hwp hsteps hmem)

/-! ## 7. `byteArrayShape 16` buffer can return as `Ref (List U8)` -/

/-- Zero-initialized length-16 byte array (`List Aeneas.Std.U8`). -/
def zeroBuf16 : List Aeneas.Std.U8 :=
  List.replicate 16 ⟨0#8⟩

/-- Allocates and exposes a 16-byte buffer with `byteArrayShape 16`, calls
    `extT (Ref (List U8)) "strchr" [.loc buf]`, and checks whether the returned
    pointer equals `buf`. -/
def exposeBuf16SameCheck : Expr :=
  (allocE (Codec.encode zeroBuf16)).bind fun vbuf =>
    match vbuf with
    | .loc buf =>
      (exposeE buf (byteArrayShape 16)).bind fun _ =>
        (liftVal (extT (Ref (List Aeneas.Std.U8)) "strchr" [.loc buf])).bind fun vr =>
          match vr with
          | .loc r => ITree.ret (.bool (buf == r))
          | _ => ubE .typeError
    | _ => ubE .typeError

/-- Concrete execution: C legally returns the SAME pointer `.loc 0` as
    `Ref (List U8)` because `byteArrayShape 16 v → Codec.Matches (List U8) v`
    satisfies `isExposedSub`, so `exposeBuf16SameCheck` returns `true`. -/
theorem exposeBuf16_can_return_same_loc (ct : CodeTable) :
    ∃ σ₂ : PionState,
      ([exposeBuf16SameCheck], ⟨∅, [], [], ct⟩) -·->ₜₚ* ([ITree.ret (.bool true)], σ₂) := by
  let σ0 : PionState := ⟨∅, [], [], ct⟩
  let sh16 : Val → Prop := byteArrayShape 16
  let c1 : Cell := Cell.mk (Codec.encode zeroBuf16) .idle false (fun _ => True)
  let c1Exp : Cell := { c1 with exposed := true, shape := sh16 }
  let h1 : PionMapF Cell := Iris.Std.insert ∅ 0 c1
  let h2 : PionMapF Cell := Iris.Std.insert h1 0 c1Exp
  let σ1 : PionState := { σ0 with heap := h1 }
  let σ2 : PionState := { σ1 with heap := h2 }
  let σ3 : PionState := { σ2 with trace := [.call 0 "strchr" [.loc 0] []] }
  let σ4 : PionState := { σ3 with trace := [.call 0 "strchr" [.loc 0] [], .ret 0 (.loc 0) []] }
  let kFinal : Val → Expr := fun vr =>
    match vr with | .loc r => ITree.ret (.bool (0 == r)) | _ => ubE .typeError
  let kDec : Val → Expr := fun v =>
    ((match Codec.decode (α := Ref (List Aeneas.Std.U8)) v with
      | some a => pure a | none => ubM .typeError).bind fun a =>
        ITree.ret (Codec.encode a)).bind kFinal
  let e1 : Expr := (exposeE 0 sh16).bind fun _ =>
    (liftVal (extT (Ref (List Aeneas.Std.U8)) "strchr" [.loc 0])).bind kFinal
  let e2 : Expr := (liftVal (extT (Ref (List Aeneas.Std.U8)) "strchr" [.loc 0])).bind kFinal
  let e3 : Expr := (extWaitE).bind fun _ =>
    ITree.vis (E := PionE) (.extRet 0 [] (Codec.retOk (Ref (List Aeneas.Std.U8)))) kDec
  let e4 : Expr := ITree.vis (E := PionE) (.extRet 0 [] (Codec.retOk (Ref (List Aeneas.Std.U8)))) kDec
  have hstep1 : ([exposeBuf16SameCheck], σ0) -·->ₜₚ ([e1], σ1) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (exposeBuf16SameCheck, σ0) [] (e1, σ1, []) := by
      unfold exposeBuf16SameCheck allocE; rw [itree_vis_bind]
      have h := PionPrimStep.alloc_step (v := Codec.encode zeroBuf16)
        (k := fun l => (ITree.ret (Val.loc l)).bind fun vbuf =>
          match vbuf with
          | .loc buf => (exposeE buf sh16).bind fun _ =>
              (liftVal (extT (Ref (List Aeneas.Std.U8)) "strchr" [.loc buf])).bind fun vr =>
                match vr with | .loc r => ITree.ret (.bool (buf == r)) | _ => ubE .typeError
          | _ => ubE .typeError)
        (σ := σ0) (l := 0) (LawfulPartialMap.get?_empty 0)
      rw [itree_ret_bind] at h; exact h
    simpa using Language.Step.atomic hprim [] []
  have hstep2 : ([e1], σ1) -·->ₜₚ ([e2], σ2) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e1, σ1) [] (e2, σ2, []) := by
      dsimp only [e1]; unfold exposeE exposeManyE; rw [itree_vis_bind]
      have hall : ∀ l sh, (l, sh) ∈ [(0, sh16)] →
          ∃ c : Cell, Iris.Std.get? σ1.heap l = some c ∧ c.lock = .idle ∧ c.exposed = false ∧
            sh c.val ∧ c.val.allLocs (fun l' => isExposed σ1.heap l' ∨ l' ∈ [(0, sh16)].map Prod.fst) := by
        intro l sh hm
        rcases List.mem_cons.mp hm with heq | hnil
        · cases heq
          exact ⟨c1, LawfulPartialMap.get?_insert_eq rfl, rfl, rfl,
            ⟨zeroBuf16, by simp [zeroBuf16], rfl⟩,
            Val.allLocs_of_locs_nil (byteArray_locs_nil zeroBuf16)⟩
        · cases hnil
      have h := PionPrimStep.expose_step (entries := [(0, sh16)])
        (k := fun _ => (ITree.ret Val.unit).bind fun _ => e2) (σ := σ1) (by simp) hall
      have hheap : applyExpose σ1.heap [(0, sh16)] = h2 := by
        unfold applyExpose; simp only [List.foldl_cons, List.foldl_nil]
        change (match Iris.Std.get? h1 0 with | some c => Iris.Std.insert h1 0 _ | none => h1) = h2
        rw [LawfulPartialMap.get?_insert_eq rfl]
      rw [hheap] at h
      have heq : (ITree.ret (E := PionE) Val.unit).bind (fun _ => e2) = e2 := itree_ret_bind _ _
      rw [← heq]; exact h
    simpa using Language.Step.atomic hprim [] []
  have he2_eq : e2 = ITree.vis (E := PionE) (.extStart "strchr" [.loc 0] []) (fun cid =>
      (extWaitE).bind fun _ =>
        ITree.vis (E := PionE) (.extRet cid [] (Codec.retOk (Ref (List Aeneas.Std.U8)))) kDec) := by
    dsimp only [e2, kDec]; unfold liftVal extT
    rw [itree_vis_bind, itree_vis_bind]
    congr 1; funext cid
    rw [itree_bind_assoc, itree_bind_assoc]
    congr 1; funext _
    rw [itree_vis_bind]
    congr 1; funext v
    cases Codec.decode (α := Ref (List Aeneas.Std.U8)) v with
    | none =>
      dsimp only
      unfold ubM failM; rw [itree_vis_bind, itree_vis_bind, itree_vis_bind]
      congr 1; funext e; exact PEmpty.elim e
    | some a =>
      dsimp only
      change (ITree.ret a).bind _ = ((ITree.ret a).bind _).bind _
      simp only [itree_ret_bind]
  have hstep3 : ([e2], σ2) -·->ₜₚ ([e3], σ3) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e2, σ2) [] (e3, σ3, []) := by
      rw [he2_eq]
      have hargs : Val.allLocsList (fun l => isExposed σ2.heap l ∨ l ∈ ([] : List LendSpec).map LendSpec.loc) [.loc 0] := by
        intro l hl; simp only [Val.locsList, Val.locs, List.append_nil, List.mem_singleton] at hl
        subst hl; exact Or.inl ⟨c1Exp, LawfulPartialMap.get?_insert_eq rfl, rfl⟩
      exact PionPrimStep.extStart_step (fnName := "strchr") (args := [.loc 0]) (lend := [])
        (σ := σ2) (by simp) hargs (fun _ hm => by cases hm)
    simpa using Language.Step.atomic hprim [] []
  have hstep4 : ([e3], σ3) -·->ₜₚ ([e4], σ3) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e3, σ3) [] (e4, σ3, []) := by
      dsimp only [e3]; unfold extWaitE; rw [itree_vis_bind]
      have h := PionPrimStep.extWait_done_step
        (k := fun _ => (ITree.ret Val.unit).bind fun _ => e4) (σ := σ3)
      have heq : (ITree.ret (E := PionE) Val.unit).bind (fun _ => e4) = e4 := itree_ret_bind _ _
      rw [← heq]; exact h
    simpa using Language.Step.atomic hprim [] []
  have hrel22 : ExtRetHeapRel [] h2 h2 := by
    rw [ExtRetHeapRel.nil_iff]
    intro l
    by_cases h0 : l = 0
    · subst h0
      rw [LawfulPartialMap.get?_insert_eq rfl]
      simp only [c1Exp, ↓reduceIte]
      exact ⟨Codec.encode zeroBuf16, ⟨zeroBuf16, by simp [zeroBuf16], rfl⟩,
        Val.allLocs_of_locs_nil (byteArray_locs_nil zeroBuf16), rfl⟩
    · have hg2 : Iris.Std.get? h2 l = none := by
        dsimp only [h2, h1]
        rw [LawfulPartialMap.get?_insert_ne (Ne.symm h0),
            LawfulPartialMap.get?_insert_ne (Ne.symm h0),
            LawfulPartialMap.get?_empty]
      rw [hg2]; left; rfl
  have hstep5 : ([e4], σ3) -·->ₜₚ ([ITree.ret (.bool true)], σ4) := by
    refine ⟨[], ?_⟩
    have hprim : PionPrimStep (e4, σ3) [] (ITree.ret (.bool true), σ4, []) := by
      dsimp only [e4]
      have himp : ∀ v, sh16 v → Codec.Matches (List Aeneas.Std.U8) v := by
        rintro v ⟨bs, _, rfl⟩; exact Codec.matches_encode bs
      have hretOk : Codec.retOk (Ref (List Aeneas.Std.U8)) (extRetExpRel [] h2) (.loc 0) :=
        ⟨0, rfl, Or.inl ⟨c1Exp, LawfulPartialMap.get?_insert_eq rfl, rfl, himp⟩⟩
      have hretExp : (Val.loc 0).allLocs (fun l => isExposed h2 l ∨ l ∈ ([] : List LendSpec).map LendSpec.loc) := by
        intro x hx; simp only [Val.locs_loc, List.mem_singleton] at hx; subst hx
        exact Or.inl ⟨c1Exp, LawfulPartialMap.get?_insert_eq rfl, rfl⟩
      have h := PionPrimStep.extRet_step (cid := 0) (lend := [])
        (retOk := Codec.retOk (Ref (List Aeneas.Std.U8))) (ret := .loc 0) (k := kDec)
        (σ := σ3) (h' := h2) (by simp) hrel22 hretOk hretExp
      have hk : kDec (.loc 0) = ITree.ret (.bool true) := by
        dsimp only [kDec, kFinal]
        change ((ITree.ret (E := PionE) (⟨0⟩ : Ref (List Aeneas.Std.U8))).bind
          (fun a => ITree.ret (Codec.encode a))).bind _ = _
        rw [itree_ret_bind, itree_ret_bind]; rfl
      rw [hk] at h; exact h
    simpa using Language.Step.atomic hprim [] []
  have hreach : ([exposeBuf16SameCheck], σ0) -·->ₜₚ* ([ITree.ret (.bool true)], σ4) :=
    (((((FromMathlib.Relation.ReflTransGen.refl).tail hstep1).tail hstep2).tail hstep3).tail hstep4).tail hstep5
  exact ⟨σ4, hreach⟩

/-- Soundness consequence: for a buffer exposed as `byteArrayShape 16`, no Iris `WP`
    can prove that C's returned `Ref (List U8)` pointer differs from `buf`. -/
theorem exposeBuf16_cannot_prove_ne_buf (ct : CodeTable) :
    ¬ (∀ [hGS : PionGS .hasLC PionS], hGS.ct = ct →
        @traceIs .hasLC PionS hGS [] ∗ @noCallbacks .hasLC PionS hGS ⊢
          iprop(WP exposeBuf16SameCheck @ Stuckness.NotStuck ; ⊤ {{ v, ⌜v = Val.bool false⌝ }})) := by
  intro hwp
  obtain ⟨σ₂, hsteps⟩ := exposeBuf16_can_return_same_loc ct
  have hf : Val.bool true = Val.bool false :=
    pion_result_of_wp (GF := PionS) exposeBuf16SameCheck [] ct _ hwp hsteps
  cases hf

/-! ## 8. `memcpy` returns lent `dst`, used normally after return -/

/-- Source 8-byte buffer filled with `42#u8`. -/
def srcBuf8 : List Aeneas.Std.U8 :=
  List.replicate 8 ⟨42#8⟩

/-- `memcpy`-style call: allocates `dst` and `src`, lends `dst` (`.readWrite`) and
    `src` (`.readOnly`) to `"memcpy"`, which returns `.loc dst` satisfying
    `Codec.retOk (Ref (List U8))` via the lent-pointer return rule; Pion then reads
    and writes through the returned pointer `p` normally and returns byte 0 (`77#u8`). -/
def lendMemcpyProg : Expr :=
  (allocE (Codec.encode zeroBuf8)).bind fun vdst =>
    match vdst with
    | .loc dst =>
      (allocE (Codec.encode srcBuf8)).bind fun vsrc =>
        match vsrc with
        | .loc src =>
          (extE "memcpy" [.loc dst, .loc src]
            (fun expRel v => v = .loc dst ∧ Codec.retOk (Ref (List Aeneas.Std.U8)) expRel v)
            [⟨dst, .readWrite, byteArrayShape 8⟩, ⟨src, .readOnly, byteArrayShape 8⟩]).bind fun vret =>
            match vret with
            | .loc p =>
              (readE p).bind fun v1 =>
                match Codec.decode (α := List Aeneas.Std.U8) v1 with
                | some bs =>
                  (writeE p (Codec.encode (setByte0 ⟨77#8⟩ bs))).bind fun _ =>
                    (readE p).bind fun v2 =>
                      match Codec.decode (α := List Aeneas.Std.U8) v2 with
                      | some (b :: _) => ITree.ret (Codec.encode b)
                      | _ => ubE .oob
                | none => ubE .typeError
            | _ => ubE .typeError
        | _ => ubE .typeError
    | _ => ubE .typeError

/-- Iris proof of `lendMemcpyProg`: `memcpy` returns the lent pointer `dst` directly
    without exposing it, and Pion reads and writes through the returned pointer `p`
    using the restored `dst ↦ v'`. -/
theorem lendMemcpyProg_wp {hlc : HasLC} {GF : BundledGFunctors} [PionGS hlc GF] (t0 : Trace) :
    (traceIs t0 ∗ noCallbacks : IProp GF) ⊢
      WP lendMemcpyProg @ Stuckness.NotStuck ; ⊤ {{ v, ⌜v = Codec.encode (⟨77#8⟩ : Aeneas.Std.U8)⌝ }} := by
  iintro ⟨Htr, Hnocb⟩
  unfold lendMemcpyProg
  iapply wp_bind (K := fun e : Expr => e.bind fun vdst =>
    match vdst with
    | .loc dst =>
      (allocE (Codec.encode srcBuf8)).bind fun vsrc =>
        match vsrc with
        | .loc src =>
          (extE "memcpy" [.loc dst, .loc src]
            (fun expRel v => v = .loc dst ∧ Codec.retOk (Ref (List Aeneas.Std.U8)) expRel v)
            [⟨dst, .readWrite, byteArrayShape 8⟩, ⟨src, .readOnly, byteArrayShape 8⟩]).bind fun vret =>
            match vret with
            | .loc p =>
              (readE p).bind fun v1 =>
                match Codec.decode (α := List Aeneas.Std.U8) v1 with
                | some bs =>
                  (writeE p (Codec.encode (setByte0 ⟨77#8⟩ bs))).bind fun _ =>
                    (readE p).bind fun v2 =>
                      match Codec.decode (α := List Aeneas.Std.U8) v2 with
                      | some (b :: _) => ITree.ret (Codec.encode b)
                      | _ => ubE .oob
                | none => ubE .typeError
            | _ => ubE .typeError
        | _ => ubE .typeError
    | _ => ubE .typeError)
  iapply wp_alloc (Codec.encode zeroBuf8)
  iintro !> %dst Hdst
  isimp only [ofVal_bind]
  iapply wp_bind (K := fun e : Expr => e.bind fun vsrc =>
    match vsrc with
    | .loc src =>
      (extE "memcpy" [.loc dst, .loc src]
        (fun expRel v => v = .loc dst ∧ Codec.retOk (Ref (List Aeneas.Std.U8)) expRel v)
        [⟨dst, .readWrite, byteArrayShape 8⟩, ⟨src, .readOnly, byteArrayShape 8⟩]).bind fun vret =>
        match vret with
        | .loc p =>
          (readE p).bind fun v1 =>
            match Codec.decode (α := List Aeneas.Std.U8) v1 with
            | some bs =>
              (writeE p (Codec.encode (setByte0 ⟨77#8⟩ bs))).bind fun _ =>
                (readE p).bind fun v2 =>
                  match Codec.decode (α := List Aeneas.Std.U8) v2 with
                  | some (b :: _) => ITree.ret (Codec.encode b)
                  | _ => ubE .oob
            | none => ubE .typeError
        | _ => ubE .typeError
    | _ => ubE .typeError)
  iapply wp_alloc (Codec.encode srcBuf8)
  iintro !> %src Hsrc
  isimp only [ofVal_bind]
  by_cases hne : dst = src
  · subst hne
    iexfalso
    iapply pointsTo_one_excl dst (.own 1) (Codec.encode zeroBuf8) (Codec.encode srcBuf8)
    iframe Hdst Hsrc
  let lpDst : LendPre := ⟨dst, .readWrite, byteArrayShape 8, .own 1, Codec.encode zeroBuf8⟩
  let lpSrc : LendPre := ⟨src, .readOnly, byteArrayShape 8, .own 1, Codec.encode srcBuf8⟩
  have hnd : ([lpDst, lpSrc].map LendPre.loc).Nodup := by
    simp [lpDst, lpSrc, hne]
  have hsat : ExtRetSatisfiable ([lpDst, lpSrc].map LendPre.toSpec)
      (fun expRel v => v = .loc dst ∧ Codec.retOk (Ref (List Aeneas.Std.U8)) expRel v) := by
    refine extRetSatisfiable_lent_loc (s := lpDst.toSpec)
      (by simp [lpDst, lpSrc, LendPre.toSpec, hne])
      (List.mem_cons_self ..) rfl ?_ ?_
    · intro s hs hm
      simp only [List.map_cons, List.map_nil, List.mem_cons, List.not_mem_nil, or_false] at hs
      rcases hs with rfl | rfl
      · exact ⟨Codec.encode zeroBuf8, ⟨zeroBuf8, by simp [zeroBuf8], rfl⟩, byteArray_locs_nil zeroBuf8⟩
      · simp [lpSrc, LendPre.toSpec] at hm
    · intro expRel hrel
      refine ⟨rfl, dst, rfl, hrel (Codec.Matches (List Aeneas.Std.U8)) ?_⟩
      rintro v ⟨bs, _, rfl⟩; exact Codec.matches_encode bs
  iapply wp_bind (K := fun e : Expr => e.bind fun vret =>
    match vret with
    | .loc p =>
      (readE p).bind fun v1 =>
        match Codec.decode (α := List Aeneas.Std.U8) v1 with
        | some bs =>
          (writeE p (Codec.encode (setByte0 ⟨77#8⟩ bs))).bind fun _ =>
            (readE p).bind fun v2 =>
              match Codec.decode (α := List Aeneas.Std.U8) v2 with
              | some (b :: _) => ITree.ret (Codec.encode b)
              | _ => ubE .oob
        | none => ubE .typeError
    | _ => ubE .typeError)
  have hext := fun Φ => wp_ext (hlc := hlc) (GF := GF) (s := .NotStuck) (E := ⊤) (Φ := Φ)
    "memcpy" [.loc dst, .loc src]
    (fun expRel v => v = .loc dst ∧ Codec.retOk (Ref (List Aeneas.Std.U8)) expRel v)
    [lpDst, lpSrc] t0 hnd hsat
  simp only [List.map_cons, List.map_nil, lpDst, lpSrc, LendPre.toSpec] at hext
  iapply hext
  isplitl [Hnocb]; · inext; iexact Hnocb
  isplitr
  · have hfilt : (Val.locsList [.loc dst, .loc src]).filter (fun l => !(l ∈ [dst, src])) = [] := by
      simp [Val.locsList, Val.locs]
    isimp only [hfilt]
    iapply allExposed_nil; itrivial
  isplitl [Hdst Hsrc]
  · iapply BigSepL.bigSepL_cons.mpr
    isplitl [Hdst]
    · isimp only [lpDst, lendPreRes, lendPreLocsExposed]
      iframe Hdst
      isplitr
      · ipureintro; exact ⟨zeroBuf8, by simp [zeroBuf8], rfl⟩
      rw [byteArray_locs_nil]
      iapply allExposed_nil; itrivial
    · iapply BigSepL.bigSepL_cons.mpr
      isplitl [Hsrc]
      · isimp only [lpSrc, lendPreRes, lendPreLocsExposed]
        iframe Hsrc
        rw [byteArray_locs_nil]; simp only [List.filter_nil]
        iapply allExposed_nil; itrivial
      · iapply BigSepL.bigSepL_nil.mpr; itrivial
  isplitl [Htr]; · inext; iexact Htr
  iintro !> %vret %lentOut %_ %_ %lrcpts %hmatch %hlen %hretOk _ _ _ Hpost _ _
  isimp only [ofVal_bind]
  obtain ⟨rfl, _⟩ := hretOk
  cases hmatch with
  | @cons _ r0 _ rcpts1 hsr0 hmatch1 =>
    cases hmatch1 with
    | @cons _ r1 _ rcpts2 _ hnil =>
      cases hnil
      cases lentOut with
      | nil => simp at hlen
      | cons vDst tl1 =>
        cases tl1 with
        | nil => simp at hlen
        | cons vSrc tl2 =>
          cases tl2 with
          | cons _ _ => simp at hlen
          | nil =>
            cases r0 with
            | read _ _ _ _ => cases hsr0.2.1
            | write l' _ sh' =>
              obtain ⟨hl_eq, _, hsh_eq, _⟩ := hsr0
              dsimp only [lpDst] at hl_eq hsh_eq
              subst hl_eq hsh_eq
              isimp only [List.zip_cons_cons] at Hpost
              icases BigSepL.bigSepL_cons.mp $$ Hpost with ⟨Hpost0, _⟩
              isimp only [lendPostResAt] at Hpost0
              icases Hpost0 with ⟨%hsh1, _, Hdst1⟩
              obtain ⟨bs, hlenBs, rfl⟩ := hsh1
              iapply wp_bind (K := fun e : Expr => e.bind fun v1 =>
                match Codec.decode (α := List Aeneas.Std.U8) v1 with
                | some bs =>
                  (writeE dst (Codec.encode (setByte0 ⟨77#8⟩ bs))).bind fun _ =>
                    (readE dst).bind fun v2 =>
                      match Codec.decode (α := List Aeneas.Std.U8) v2 with
                      | some (b :: _) => ITree.ret (Codec.encode b)
                      | _ => ubE .oob
                | none => ubE .typeError)
              iapply wp_read dst (.own 1) (Codec.encode bs)
              isplitl [Hdst1]; · inext; iexact Hdst1
              iintro !> Hdst1
              isimp only [ofVal_bind]
              rw [Codec.decode_encode]
              iapply wp_bind (K := fun e : Expr => e.bind fun _ =>
                (readE dst).bind fun v2 =>
                  match Codec.decode (α := List Aeneas.Std.U8) v2 with
                  | some (b :: _) => ITree.ret (Codec.encode b)
                  | _ => ubE .oob)
              iapply wp_write dst (Codec.encode bs) (Codec.encode (setByte0 ⟨77#8⟩ bs))
              isplitl [Hdst1]; · inext; iexact Hdst1
              iintro !> Hdst2
              isimp only [ofVal_bind]
              iapply wp_bind (K := fun e : Expr => e.bind fun v2 =>
                match Codec.decode (α := List Aeneas.Std.U8) v2 with
                | some (b :: _) => ITree.ret (Codec.encode b)
                | _ => ubE .oob)
              iapply wp_read dst (.own 1) (Codec.encode (setByte0 ⟨77#8⟩ bs))
              isplitl [Hdst2]; · inext; iexact Hdst2
              iintro !> _
              isimp only [ofVal_bind]
              rw [Codec.decode_encode]
              cases bs with
              | nil => simp at hlenBs
              | cons _ tl =>
                simp only [setByte0]
                iapply wp_value'
                ipureintro; rfl

/-- Iris-free adequacy for `lendMemcpyProg`. -/
theorem lendMemcpyProg_adequate (ct : CodeTable) :
    adequate .NotStuck lendMemcpyProg ⟨∅, [], [], ct⟩
      (fun v _ => v = Codec.encode (⟨77#8⟩ : Aeneas.Std.U8)) :=
  pion_adequate (GF := PionS) lendMemcpyProg [] ct
    (fun v => v = Codec.encode (⟨77#8⟩ : Aeneas.Std.U8)) fun _ =>
      lendMemcpyProg_wp []

/-! ## 9. `readWrite` lend no-op return witness, illegal initial value and exposed CAS
    illegal-`desired` witnesses -/

/-- For any well-exposed heap and any lend batch that `extStart_step` accepts, the "C writes nothing" return
    transition `ExtRetHeapRel lend (acquireLend σ.heap lend) σ.heap` holds and is
    operationally reachable via `extE`. -/
theorem lendReadWrite_noopReturn_reachable
    (fnName : String) (args : List Val)
    (retOk : ExpRel → Val → Prop) (lend : List LendSpec)
    (ret : Val) (σ : PionState)
    (hnd : (lend.map LendSpec.loc).Nodup)
    (hw : ∀ l c, Iris.Std.get? σ.heap l = some c → c.exposed = true →
      c.shape c.val ∧ c.val.allLocs (isExposed σ.heap))
    (hargsOk : Val.allLocsList (fun l => isExposed σ.heap l ∨ l ∈ lend.map LendSpec.loc) args)
    (hlendOk : ∀ s ∈ lend,
      ∃ c : Cell, Iris.Std.get? σ.heap s.loc = some c ∧ c.exposed = false ∧
        match s.mode with
        | .readOnly =>
            c.lock ≠ .writing ∧
            c.val.allLocs (fun l' => isExposed σ.heap l' ∨ l' ∈ lend.map LendSpec.loc)
        | .readWrite =>
            c.lock = .idle ∧
            c.val.allLocs (isExposed σ.heap) ∧
            s.shape c.val)
    (hretOk : retOk (extRetExpRel lend σ.heap) ret)
    (hretExp : ret.allLocs (fun l => isExposed σ.heap l ∨ l ∈ lend.map LendSpec.loc)) :
    ExtRetHeapRel lend (acquireLend σ.heap lend) σ.heap ∧
    ([extE fnName args retOk lend], σ) -·->ₜₚ*
      ([ITree.ret ret],
       { σ with trace := σ.trace ++
           [.call (nextCallId σ.trace) fnName args (lendVals σ.heap lend),
            .ret (nextCallId σ.trace) ret (lendVals σ.heap lend)] }) := by
  have hrel : ExtRetHeapRel lend (acquireLend σ.heap lend) σ.heap := by
    intro l
    constructor
    · intro s hs hloc
      subst hloc
      obtain ⟨c, hget, hexp, hmode⟩ := hlendOk s hs
      have hget_acq := get?_acquireLend_mem σ.heap lend hnd hs hget
      cases hm : s.mode with
      | readOnly =>
        simp only [hm] at hmode hget_acq
        obtain ⟨hnw, _⟩ := hmode
        refine ⟨_, hget_acq, hexp, ?_⟩
        cases hlk : c.lock with
        | idle =>
          left; refine ⟨by simp, ?_⟩
          cases c; dsimp at hlk; subst hlk; exact hget
        | reading n =>
          right; refine ⟨n, by simp, ?_⟩
          cases c; dsimp at hlk; subst hlk; exact hget
        | writing => exact (hnw hlk).elim
      | readWrite =>
        simp only [hm] at hmode hget_acq
        obtain ⟨hlk, hlocs, hsh⟩ := hmode
        refine ⟨_, hget_acq, hexp, rfl, c.val, hsh, hlocs, ?_⟩
        cases c; dsimp at hlk; subst hlk; exact hget
    · intro hnot
      rw [get?_acquireLend_not_mem σ.heap lend l hnot]
      cases hg : Iris.Std.get? σ.heap l with
      | none => left; rfl
      | some c =>
        cases hexp : c.exposed with
        | true =>
          simp only [hexp, ↓reduceIte]
          obtain ⟨hsh, hlocs⟩ := hw l c hg hexp
          exact ⟨c.val, hsh, hlocs, by cases c; dsimp at hexp; subst hexp; rfl⟩
        | false =>
          simp only [hexp, Bool.false_eq_true, ↓reduceIte]
  refine ⟨hrel, ?_⟩
  let cid := nextCallId σ.trace
  let σ1 : PionState :=
    { σ with
      heap := acquireLend σ.heap lend
      trace := σ.trace ++ [.call cid fnName args (lendVals σ.heap lend)] }
  let σ2 : PionState :=
    { σ with
      trace := σ.trace ++
        [.call cid fnName args (lendVals σ.heap lend),
         .ret cid ret (lendVals σ.heap lend)] }
  have hstep1 : ([extE fnName args retOk lend], σ) -·->ₜₚ
      ([(extWaitE).bind fun _ => extRetE cid lend retOk], σ1) := by
    refine ⟨[], ?_⟩
    have hprim := PionPrimStep.extStart_step (fnName := fnName) (args := args) (lend := lend)
      (k := fun cid => (extWaitE).bind fun _ => extRetE cid lend retOk)
      (σ := σ) hnd hargsOk hlendOk
    simpa [extE, σ1, cid] using Language.Step.atomic hprim [] []
  have hstep2 : ([(extWaitE).bind fun _ => extRetE cid lend retOk], σ1) -·->ₜₚ
      ([extRetE cid lend retOk], σ1) := by
    refine ⟨[], ?_⟩
    have hprim0 := PionPrimStep.extWait_done_step (k := fun _ => ITree.ret Val.unit) (σ := σ1)
    have hprim := Language.Context.primStep_fill
      (K := fun e : Expr => e.bind fun _ => extRetE cid lend retOk) hprim0
    rw [itree_ret_bind] at hprim
    simpa [extWaitE] using Language.Step.atomic hprim [] []
  have hstep3 : ([extRetE cid lend retOk], σ1) -·->ₜₚ ([ITree.ret ret], σ2) := by
    refine ⟨[], ?_⟩
    have hprim := PionPrimStep.extRet_step (cid := cid) (lend := lend) (retOk := retOk)
      (ret := ret) (k := ITree.ret) (σ := σ1) (h' := σ.heap) hnd hrel hretOk hretExp
    have hσ2 : ({ σ1 with heap := σ.heap, trace := σ1.trace ++ [.ret cid ret (lendVals σ.heap lend)] } : PionState) = σ2 := by
      cases σ; simp [σ1, σ2, List.append_assoc]
    rw [hσ2] at hprim
    simpa [extRetE] using Language.Step.atomic hprim [] []
  exact (((FromMathlib.Relation.ReflTransGen.refl).tail hstep1).tail hstep2).tail hstep3

/-- A `readWrite` lend of a cell whose value does not have the declared shape cannot
    start: C returning without a write would leave a value that `extRet` excludes, so
    the call is rejected at `extStart` and never assumed away at `extRet`. -/
theorem lendReadWrite_badInitialShape_stuck
    {fnName : String} {args : List Val} {retOk : ExpRel → Val → Prop}
    {l : Loc} {sh : Val → Prop} {c : Cell} {σ : PionState}
    (hget : Iris.Std.get? σ.heap l = some c)
    (hbad : ¬ sh c.val) :
    ¬ PrimStep.NotStuck (extE fnName args retOk [⟨l, .readWrite, sh⟩], σ) := by
  rintro (hval | ⟨obs, e', σ', efs, hstep⟩)
  · simp [extE] at hval
  · unfold extE at hstep
    generalize heq : ITree.vis (E := PionE) _ _ = lhs at hstep
    cases hstep with
    | extStart_step _ _ hlendOk =>
      obtain ⟨heq1, _⟩ := ITree.vis_inj heq; cases heq1
      obtain ⟨c', hget', _, _, _, hsh⟩ := hlendOk _ (List.mem_singleton_self _)
      rw [hget] at hget'; cases hget'
      exact hbad hsh
    | div_step => exact (ITree.vis_ne_div heq).elim
    | _ => cases (ITree.vis_inj heq).1

/-- Concrete instance: a cell holding `false`, lent as "always `true`". -/
theorem lendFalseAsTrue_stuck (ct : CodeTable) :
    ¬ PrimStep.NotStuck
      (extE "touch" [.loc 0] (fun _ _ => True) [⟨0, .readWrite, fun v => v = .bool true⟩],
       (⟨Iris.Std.insert ∅ 0 (Cell.mk (.bool false) .idle false (fun _ => True)), [], [], ct⟩ :
         PionState)) :=
  lendReadWrite_badInitialShape_stuck (LawfulPartialMap.get?_insert_eq rfl) (by simp)

/-- On an exposed idle cell `l`, even when `c.val = expected`, a `casE` with an
    illegal `desired` (violating `c.shape desired ∧ desired.allLocs (isExposed σ.heap)`)
    is stuck (`¬ PrimStep.NotStuck`), because both `cas_suc_step` and `cas_fail_step`
    enforce `hexpOk`. -/
theorem casExposed_matchExpected_illegalDesired_stuck
    {l : Loc} {c : Cell} {expected desired : Val} {σ : PionState}
    (hget : Iris.Std.get? σ.heap l = some c)
    (hexp : c.exposed = true)
    (hlock : c.lock = .idle)
    (hmatch : c.val = expected)
    (hillegal : ¬ (c.shape desired ∧ desired.allLocs (isExposed σ.heap))) :
    ¬ PrimStep.NotStuck (casE l expected desired, σ) := by
  have _ : c.lock = .idle ∧ c.val = expected := ⟨hlock, hmatch⟩
  rintro (hval | ⟨obs, e', σ', efs, hstep⟩)
  · simp [casE] at hval
  · generalize heq : casE l expected desired = lhs at hstep
    cases hstep with
    | cas_suc_step hget' _ _ hexpOk =>
      obtain ⟨heq1, _⟩ := ITree.vis_inj heq; cases heq1
      rw [hget] at hget'; cases hget'
      exact hillegal (hexpOk hexp)
    | cas_fail_step hget' _ _ hexpOk =>
      obtain ⟨heq1, _⟩ := ITree.vis_inj heq; cases heq1
      rw [hget] at hget'; cases hget'
      exact hillegal (hexpOk hexp)
    | div_step => exact (ITree.vis_ne_div heq).elim
    | _ => cases (ITree.vis_inj heq).1

end PionLean.Sem.Examples
