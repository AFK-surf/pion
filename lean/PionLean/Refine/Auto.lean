import PionLean.Refine.Ops
import PionLean
/-!
`prefine` proves that an extracted function refines its model by walking through both of them.

It steps over reads, writes, calls (by the theorem `f.ref` of the function `f`) and both sides of a
branch, and finds the invariant of a loop: the variables of the two loops are equal or related as
before the loop. What it cannot do is left as goals.
-/
namespace PionLean.Sem
open Lean Elab Tactic Meta
open Aeneas.Std (Result ControlFlow)

-- A model asks an `Option` by its own functions, the program by those of Lean.
@[grind =] theorem is_some_eq {T : Type u} (x : Option T) : Pion.Option.is_some x = x.isSome := by cases x <;> rfl
@[grind =] theorem is_none_eq {T : Type u} (x : Option T) : Pion.Option.is_none x = x.isNone := by cases x <;> rfl

namespace Refines
variable {Γ : Ctx} {α α' α'' β β' : Type} [Codec β] [Codec β'] {H : Heap}

theorem assoc {γ : Type} {r : Result α} {m : PionM γ} {f : γ → PionM β} {g : β → PionM β'} {Q : α → β' → Heap → Prop}
    (h : Refines Γ H r (m >>= fun x => f x >>= g) Q) : Refines Γ H r ((m >>= f) >>= g) Q := by
  rw [pionM_bind_assoc]; exact h
theorem pureB {γ : Type} {r : Result α} {a : γ} {g : γ → PionM β'} {Q : α → β' → Heap → Prop}
    (h : Refines Γ H r (g a) Q) : Refines Γ H r (pure a >>= g) Q := by
  rw [pionM_pure_bind]; exact h
theorem panicB {γ : Type} {r : Result α} {s : String} {g : γ → PionM β'} {Q : α → β' → Heap → Prop} :
    Refines Γ H r (panicM s >>= g) Q := by
  rw [panic_bind]; exact panic
theorem massoc {r : Result α} {f : α → Result α'} {g : α' → Result α''} {m : PionM β'} {Q : α'' → β' → Heap → Prop}
    (h : Refines Γ H (Aeneas.Std.bind r fun x => Aeneas.Std.bind (f x) g) m Q) :
    Refines Γ H (Aeneas.Std.bind (Aeneas.Std.bind r f) g) m Q := by
  have e : Aeneas.Std.bind (Aeneas.Std.bind r f) g = Aeneas.Std.bind r fun x => Aeneas.Std.bind (f x) g :=
    Aeneas.Std.bind_assoc_eq r f g
  rw [e]; exact h
theorem mpure {a : α} {f : α → Result α'} {m : PionM β'} {Q : α' → β' → Heap → Prop}
    (h : Refines Γ H (f a) m Q) : Refines Γ H (Aeneas.Std.bind (.ok a) f) m Q := by
  rw [rbind_ok]; exact h
theorem retB {r : Result α} {b : β} {Q : α → β → Heap → Prop} {a : α} (e : r = .ok a) (h : Q a b H) :
    Refines Γ H r (pure b) Q := e ▸ ret h

/-- Both sides branch, and the model goes on after its branch. -/
theorem iteB {c d : Prop} [Decidable c] [Decidable d] {r r' : Result α} {f : α → Result α'} {m m' : PionM β'}
    {Q : α' → β' → Heap → Prop} (hc : c ↔ d) (h : c → Refines Γ H (Aeneas.Std.bind r f) m Q)
    (h' : ¬ c → Refines Γ H (Aeneas.Std.bind r' f) m' Q) :
    Refines Γ H (Aeneas.Std.bind (if c then r else r') f) (if d then m else m') Q := by
  by_cases hx : c
  · rw [if_pos hx, if_pos (hc.1 hx)]; exact h hx
  · rw [if_neg hx, if_neg (fun h => hx (hc.2 h))]; exact h' hx

theorem iteR {d : Prop} [Decidable d] {r : Result α} {m m' : PionM β'}
    {Q : α → β' → Heap → Prop} (h : d → Refines Γ H r m Q)
    (h' : ¬ d → Refines Γ H r m' Q) : Refines Γ H r (if d then m else m') Q := by
  by_cases hx : d
  · rw [if_pos hx]; exact h hx
  · rw [if_neg hx]; exact h' hx

/-- The point `J` where the branches of `body` meet again. -/
theorem join {K : Type} {r : Result α'} {J : K} {body : K → PionM β'}
    {Q : α' → β' → Heap → Prop} (P : K → Prop) (h : ∀ k, P k → Refines Γ H r (body k) Q) (hJ : P J) :
    Refines Γ H r (body J) Q := h J hJ

theorem iteL {c : Prop} [Decidable c] {r r' : Result α} {m : PionM β'} {Q : α → β' → Heap → Prop}
    (h : c → Refines Γ H r m Q) (h' : ¬ c → Refines Γ H r' m Q) : Refines Γ H (if c then r else r') m Q := by
  by_cases hx : c
  · rw [if_pos hx]; exact h hx
  · rw [if_neg hx]; exact h' hx
theorem iteLB {c : Prop} [Decidable c] {r r' : Result α} {f : α → Result α'} {m : PionM β'} {Q : α' → β' → Heap → Prop}
    (h : c → Refines Γ H (Aeneas.Std.bind r f) m Q) (h' : ¬ c → Refines Γ H (Aeneas.Std.bind r' f) m Q) :
    Refines Γ H (Aeneas.Std.bind (if c then r else r') f) m Q := by
  by_cases hx : c
  · rw [if_pos hx]; exact h hx
  · rw [if_neg hx]; exact h' hx
theorem etaP {r : Result α} {m : PionM β'} {Q : α → β' → Heap → Prop} (h : Refines Γ H r (m >>= pure) Q) : Refines Γ H r m Q :=
  (show (m >>= pure) = m from _root_.bind_pure m) ▸ h
theorem eta2 {r : Result α} {m : PionM β'} {Q : α → β' → Heap → Prop}
    (h : Refines Γ H (Aeneas.Std.bind r fun a => .ok a) (m >>= pure) Q) : Refines Γ H r m Q := by
  have e : (Aeneas.Std.bind r fun a => .ok a) = r := by
    first | exact _root_.bind_pure r | (simp; done) | exact Aeneas.Std.bind_ok r | (unfold Aeneas.Std.bind; simp; done) | grind
  rw [e] at h; exact etaP h
/-- The model ends in the operation that the program goes on after. -/
theorem etaR {r : Result α} {m : PionM β'} {Q : α → β' → Heap → Prop}
    (h : Refines Γ H (Aeneas.Std.bind r fun a => .ok a) m Q) : Refines Γ H r m Q := by
  have e : (Aeneas.Std.bind r fun a => .ok a) = r := _root_.bind_pure r
  rwa [e] at h
/-- The program computes an argument in another way. -/
theorem eqM {r : Result α} {m m' : PionM β'} {Q : α → β' → Heap → Prop} (h : Refines Γ H r m Q) (e : m' = m) :
    Refines Γ H r m' Q := e ▸ h
end Refines

/-- After a loop that may return from the function: it did (`Qr`), or its state is `t`. -/
def LoopQ {ρ ρ' σ τ : Type} (Qr : ρ → ρ' → Heap → Prop) (I : σ → τ → Heap → Prop) :
    ρ ⊕ σ → Option ρ' × τ → Heap → Prop
  | .inl r, (some r', _), H => Qr r r' H
  | .inr s, (none, t), H => I s t H
  | _, _, _ => False
/-- The state of such a loop while it runs. -/
def LoopI {ρ' σ τ : Type} (I : σ → τ → Heap → Prop) : σ → Option ρ' × τ → Heap → Prop :=
  fun s t H => t.1 = none ∧ I s t.2 H

theorem rep_plain {H : Heap} {F : Locs} {α : Type} [Plain α] {x y : α} (h : H.rep F x y) : x = y := h.rel
theorem rep_fst {H : Heap} {F : Locs} {α α' β' : Type} [Plain α] [Rep α' β'] {x y : α} {x' : α'} {y' : β'} (e : x = y)
    (h : H.rep F x' y') : H.rep F (x, x') (y, y') := ⟨⟨fun _ => 1, e, Rep.mono (fun _ hl => ⟨hl, rfl⟩) h.rel⟩, h.dom⟩
theorem rep_snd {H : Heap} {F : Locs} {α α' β' : Type} [Plain α] [Rep α' β'] {x y : α} {x' : α'} {y' : β'} (e : x = y)
    (h : H.rep F x' y') : H.rep F (x', x) (y', y) := ⟨⟨fun _ => 0, Rep.mono (fun _ hl => ⟨hl, rfl⟩) h.rel, e⟩, h.dom⟩
/-- A value without cells may be said to have some. -/
theorem rep_weak {H : Heap} {F : Locs} {α β : Type} [Rep α β] {x : α} {y : β} (h : H.rep .none x y) (hF : H.Has F) :
    H.rep F x y := ⟨Rep.mono (fun _ h => h.elim) h.rel, hF⟩
theorem rep_none {H : Heap} {α : Type} [Plain α] {x y : α} (e : x = y) : H.rep .none x y := ⟨e, fun _ h => h.elim⟩

theorem rep_some {H : Heap} {F : Locs} {α β : Type} [Rep α β] {x : α} {y : β} (h : H.rep F (some x) (some y)) :
    H.rep F x y := ⟨h.rel, h.dom⟩
theorem rep_some' {H : Heap} {F : Locs} {α β : Type} [Rep α β] {x : α} {y : β} (h : H.rep F x y) :
    H.rep F (some x) (some y) := ⟨h.rel, h.dom⟩
theorem rep_none' {H : Heap} {α β : Type} [Rep α β] : H.rep .none (none : Option α) (none : Option β) :=
  ⟨trivial, fun _ h => h.elim⟩

theorem rep_ok {H : Heap} {F : Locs} {α β α' β' : Type} [Rep α β] [Rep α' β'] {x : α} {y : β}
    (h : H.rep F (.Ok x : Pion.Res α α') (.inl y : β ⊕ β')) : H.rep F x y := ⟨h.rel, h.dom⟩
theorem rep_err {H : Heap} {F : Locs} {α β α' β' : Type} [Rep α β] [Rep α' β'] {x : α'} {y : β'}
    (h : H.rep F (.Err x : Pion.Res α α') (.inr y : β ⊕ β')) : H.rep F x y := ⟨h.rel, h.dom⟩
theorem rep_ok' {H : Heap} {F : Locs} {α β α' β' : Type} [Rep α β] [Rep α' β'] {x : α} {y : β} (h : H.rep F x y) :
    H.rep F (.Ok x : Pion.Res α α') (.inl y : β ⊕ β') := ⟨h.rel, h.dom⟩
theorem rep_err' {H : Heap} {F : Locs} {α β α' β' : Type} [Rep α β] [Rep α' β'] {x : α'} {y : β'} (h : H.rep F x y) :
    H.rep F (.Err x : Pion.Res α α') (.inr y : β ⊕ β') := ⟨h.rel, h.dom⟩

theorem rep_optP {H : Heap} {F : Locs} {α : Type} [Plain α] {x y : Option α} (h : H.rep F x y) : x = y := by
  have h := h.rel
  cases x <;> cases y <;> first | rfl | exact h.elim | exact congrArg some h
theorem rep_optP' {H : Heap} {α : Type} [Plain α] {x y : Option α} (e : x = y) : H.rep .none x y := by
  subst e; exact ⟨by cases x <;> [trivial; exact rfl], fun _ h => h.elim⟩

/-- Takes the object that `h` tells of apart. -/
syntax "pobj_open " ident : tactic
macro_rules | `(tactic| pobj_open $_) => `(tactic| fail "no object")

theorem rep_pair_fwd {H : Heap} {F : Locs} {α β α' β' : Type} [Rep α β] [Rep α' β'] {x : α × α'} {y : β × β'}
    (h : H.rep F x y) : ∃ t : Loc → Nat, H.rep (F.Part t 0) x.1 y.1 ∧ H.rep (F.Part t 1) x.2 y.2 :=
  h.rel.elim fun t p => ⟨t, ⟨p.1, fun l hl => h.dom l hl.1⟩, ⟨p.2, fun l hl => h.dom l hl.1⟩⟩
theorem rep_mem {H : Heap} {F : Locs} {α β : Type} [Codec β] [Rep α β] {x : Pion.Array α} {a : Addr} (h : H.rep F x a) :
    F a.loc := h.rel.1
/-- An empty array. -/
theorem rep_or_pair {H : Heap} {F G : Locs} {α β α' β' : Type} [Rep α β] [Rep α' β'] {x : α} {y : β} {x' : α'} {y' : β'}
    (h : H.rep F x y) (h' : H.rep G x' y') (hd : G.Disj F) : H.rep (F.or G) (x, x') (y, y') :=
  ⟨⟨F.retag (fun _ => 0) 1, Rep.mono (fun _ hl => Locs.retag_old ⟨hl, rfl⟩) h.rel, Rep.mono (fun _ hl => Locs.retag_new hd hl) h'.rel⟩,
    fun l hl => hl.elim (h.dom l) (h'.dom l)⟩

/-- Closes `H.rep ?F x y`. -/
syntax "prep" : tactic
/-- Closes an equation of values. -/
syntax "peq" : tactic
/-- Closes what is asked of the results and the heap at the end of a path. -/
syntax "pfin" : tactic

private def isPlain (t : Lean.Expr) : MetaM Bool := do
  return (← synthInstance? (← mkAppM ``Plain #[t])).isSome
/-- `Option` of such a type is the same on both sides too. -/
private def isOptP (t : Lean.Expr) : MetaM Bool := do
  let t ← whnfR t
  if t.isAppOfArity ``Option 1 then isPlain (t.getArg! 0) else return false

theorem rep_eqL {H : Heap} {F : Locs} {α β : Type} [Rep α β] {x x' : α} {y : β} (h : H.rep F x y) (e : x = x') :
    H.rep F x' y := e ▸ h
/-- `whnfCore` that also takes a field of a structure that is written out. -/
private partial def whnfField (e : Lean.Expr) : MetaM Lean.Expr := do
  let e ← whnfCore e
  let .const c _ := e.getAppFn | return e
  let some i ← getProjectionFnInfo? c | return e
  let np := (← getConstInfoCtor i.ctorName).numParams
  let xs := e.getAppArgs
  if xs.size ≤ np then return e
  let s ← whnfField xs[np]!
  let some k ← isConstructorApp? s | return e
  let some x := s.getAppArgs[k.numParams + i.i]? | return e
  whnfField (mkAppN x (xs.extract (np + 1) xs.size))
/-- An operation on numbers: `Pion.I32.mul` and the like. -/
private def isArith : Name → Bool
  | .str (.str (.str .anonymous "Pion") t) _ => ["I8", "I16", "I32", "I64", "U8", "U16", "U32", "U64"].contains t
  | _ => false
/-- Runs `x`, in which arithmetic is compared as it is written. Unfolding it to compare `a * 1000000` with
`b * 1000000` counts to a million. -/
private def keepArith {α : Type} (x : MetaM α) : MetaM α :=
  withCanUnfoldPred (fun cfg info => if isArith info.name then return false else canUnfoldDefault cfg info) x
/-- Closes `g` by a hypothesis. One that cannot be compared within the limits is not the one. -/
private def byHyp (g : MVarId) : MetaM Bool := do
  let s ← saveState
  tryCatchRuntimeEx (keepArith g.assumptionCore) fun _ => do s.restore; return false

/-- Closes an equation of two values that are the same but for parts that hypotheses say are equal. -/
elab "pcongr" : tactic => do
  let rec go : Nat → MVarId → TacticM Unit
  | 0, _ => throwError "pcongr"
  | fuel + 1, g => g.withContext do
    let some (_, a, b) := (← instantiateMVars (← g.getType)).consumeMData.eq? | throwError "pcongr"
    let (a, b) := (← whnfField a, ← whnfField b)
    let g ← g.change (← mkEq a b)
    if a == b then g.assign (← mkEqRefl a); return
    let n := a.getAppNumArgs
    let same := n > 0 && a.getAppFn == b.getAppFn && n == b.getAppNumArgs
    -- part by part first: that is cheap, and what differs is small then
    if same then
      let s ← saveState
      try
        for g' in ← g.congrN 1 (closePre := false) (closePost := false) do go fuel g'
        return
      catch _ => s.restore
    if ← withReducible (isDefEq a b) then g.assign (← mkEqRefl a); return
    if ← byHyp g then return
    for d in ← getLCtx do
      let some (_, c, e) := (← instantiateMVars d.type).consumeMData.eq? | continue
      if c == b && e == a then g.assign (← mkEqSymm (.fvar d.fvarId)); return
    -- the program tests a `Bool` where the model asks a proposition
    if a.isAppOfArity ``ite 5 && b.isAppOfArity ``ite 5 then
      let rest ← Tactic.run g (evalTactic (← `(tactic| peq)))
      if rest.isEmpty then return
    throwError "pcongr: not known{indentExpr (← g.getType)}"
  go 12 (← getMainGoal)
  replaceMainGoal []

/-- Runs the tactic called `n`. -/
private def named (n : String) : TacticM Unit := do
  match Parser.runParserCategory (← getEnv) `tactic n with
  | .ok s => evalTactic s
  | .error e => throwError "no tactic {n}: {e}"

elab "prep_fail" : tactic => do throwError "prep: not known{indentExpr (← (← getMainGoal).getType)}"

@[tactic tacticPrep] def evalPrep : Tactic := fun _ => do
  let g ← getMainGoal
  if ← byHyp g then replaceMainGoal []; return
  g.withContext do
    let t ← whnfR (← instantiateMVars (← g.getType))
    unless t.isAppOfArity ``Heap.rep 7 do throwError "prep: not a fact of an object{indentExpr t}"
    let α ← whnfR (t.getArg! 2)
    if ← isPlain α then return ← evalTactic (← `(tactic| exact rep_none (by peq)))
    if α.isAppOfArity ``Prod 2 then
      if ← isPlain (α.getArg! 0) then return ← evalTactic (← `(tactic| exact rep_fst (by peq) (by prep)))
      if ← isPlain (α.getArg! 1) then return ← evalTactic (← `(tactic| exact rep_snd (by peq) (by prep)))
      return ← evalTactic (← `(tactic| exact rep_or_pair (by prep) (by prep) (by heap_disj)))
    if ← isOptP α then
      return ← evalTactic (← `(tactic| exact rep_optP' (by peq)))
    if α.isAppOf ``Option then
      return ← evalTactic (← `(tactic| first | exact rep_none' | exact rep_some' (by prep)))
    if α.isAppOf ``Pion.Res then
      return ← evalTactic (← `(tactic| first | exact rep_ok' (by prep) | exact rep_err' (by prep)))
    if α.isAppOf ``Pion.Array then
      -- of a cell just written it is known by the field, in the goal it may still be one of the whole value
      let y ← whnfR (t.getArg! 6)
      if y != t.getArg! 6 then replaceMainGoal [← g.change (mkApp t.appFn! y)]
      -- what is known of the same cells may name a part differently
      let x ← whnfField (t.getArg! 5)
      for d in ← getLCtx do
        let u := (← instantiateMVars d.type).consumeMData
        unless u.isAppOfArity ``Heap.rep 7 && u.getArg! 0 == t.getArg! 0 do continue
        -- a field may be written by its name or by its number
        unless ← withReducible (isDefEq (u.getArg! 6) y) do continue
        unless (← whnfField (u.getArg! 5)).getAppFn == x.getAppFn do continue
        let s ← saveState
        try
          let h ← Term.exprToSyntax (.fvar d.fvarId)
          return ← evalTactic (← `(tactic| exact rep_eqL $h (by pcongr)))
        catch _ => s.restore
      return ← evalTactic (← `(tactic| first | exact rep_nil (by assumption) | prep_fail))
    let β ← whnfR (t.getArg! 3)
    if β.isAppOf ``Addr then
      let .const (.str _ T) _ := α.getAppFn | throwError "prep: no object"
      return ← named s!"pclose_{T}"
    let y ← whnfR (t.getArg! 6)
    match y.getAppFn with
    | .const (.str (.str _ T) c) _ => if (← getEnv).isConstructor y.getAppFn.constName! then
        let s ← saveState
        try return ← named s!"pclose_{T}_{c}"
        catch e =>
          s.restore
          let F := t.getArg! 1
          if F.hasExprMVar || F.isConstOf ``Locs.none then throw e
          for d in ← getLCtx do
            let u ← instantiateMVars d.type
            if u.isAppOf ``Heap.rep && u.getArg! 0 == t.getArg! 0 && u.getArg! 1 == F then
              let h ← Term.exprToSyntax (.fvar d.fvarId)
              return ← evalTactic (← `(tactic| exact rep_weak (by prep) (Heap.rep.dom $h)))
          throw e
    | _ => pure ()
    throwError "prep: not known{indentExpr t}"

/-- An argument of a refinement theorem. -/
elab "parg" : tactic => do
  let t ← instantiateMVars (← (← getMainGoal).getType)
  if t.consumeMData.isAppOf ``Locs.Disj then evalTactic (← `(tactic| heap_disj)) else evalTactic (← `(tactic| prep))

macro "pcond" : tactic => `(tactic| first
  | with_reducible exact Iff.rfl
  | with_reducible exact decide_eq_true_iff.symm
  | guarded (simp only [decide_eq_true_eq, beq_iff_eq, Rt.eq_iff, Bool.and_eq_true, Bool.or_eq_true, Bool.not_eq_true',
      decide_eq_false_iff_not, bne_iff_ne, ne_eq, ge_iff_le, gt_iff_lt]; done)
  | guarded (simp [Rt.eq_beq, bne]; done)
  | guarded grind)

/-- `if c ..` where the context has `c` or `¬ c`: the side of it. -/
elab "pif" : tactic => do
  let g ← getMainGoal
  g.withContext do
    let some (_, a, b) := (← instantiateMVars (← g.getType)).consumeMData.eq? | throwError "no equation"
    for e in [a, b] do
      unless e.isAppOfArity ``ite 5 do continue
      let c := e.getArg! 1
      for d in ← getLCtx do
        if d.isImplementationDetail then continue
        let t ← instantiateMVars d.type
        let pos := t == c; let neg := t.not? == some c
        if pos || neg then
          let h ← Term.exprToSyntax (.fvar d.fvarId)
          let r ← if pos then `(tactic| rw [if_pos $h]) else `(tactic| rw [if_neg $h])
          return ← evalTactic r
    throwError "nothing known of the conditions"

elab "pite" : tactic => do
  let some (_, a, b) := (← instantiateMVars (← (← getMainGoal).getType)).consumeMData.eq? | throwError "no equation"
  unless a.isAppOfArity ``ite 5 && b.isAppOfArity ``ite 5 do throwError "no branches"
  evalTactic (← `(tactic| exact ite_congr (propext (by pcond)) (fun _ => by peq) (fun _ => by peq)))

elab "peq_fail" : tactic => do throwError "peq: not known{indentExpr (← (← getMainGoal).getType)}"

macro_rules | `(tactic| peq) => `(tactic| first
  | with_reducible rfl
  | assumption
  | (pif; first | done | peq)
  | pite
  | guarded (exact Rt.eq_beq.symm)
  | guarded (with_reducible_and_instances rfl)
  | guarded (simp only [Rt.eq_beq, decide_eq_true_eq, beq_iff_eq, Bool.and_eq_true, Bool.or_eq_true, bne_iff_ne, ne_eq]; done)
  | guarded (simp [Rt.eq_beq, bne]; done)
  | guarded (split <;> simp_all; done)
  | guarded grind
  | peq_fail)

private def evalPfinCore (g : MVarId) (t : Lean.Expr) : TacticM Unit := do
    match t.getAppFn.constName? with
    | some ``True => evalTactic (← `(tactic| exact True.intro))
    | some ``And =>
      -- the first half says what the sets are
      let [a, b] ← g.applyConst ``And.intro | throwError "pfin"
      let rest ← getGoals
      setGoals [a]; evalTactic (← `(tactic| pfin))
      let more ← getGoals
      setGoals [b]; evalTactic (← `(tactic| pfin))
      setGoals (more ++ (← getGoals) ++ rest.tail!)
    | some ``Exists => evalTactic (← `(tactic| (apply Exists.intro; pfin)))
    | some ``Ok => evalTactic (← `(tactic| first
        | exact Ok.plain (by assumption) (by peq)
        | exact Ok.mk (by assumption) ⟨_, by prep, by heap_from⟩))
    | some ``Heap.rep => evalTactic (← `(tactic| prep))
    | some ``Heap.From => evalTactic (← `(tactic| heap_from))
    | some ``Locs.Disj => evalTactic (← `(tactic| heap_disj))
    | some ``Eq => evalTactic (← `(tactic| peq))
    | _ => throwError "pfin: nothing says{indentExpr t}"

@[tactic tacticPfin] def evalPfin : Tactic := fun _ => do
  let g ← getMainGoal
  g.withContext do
    let t ← whnfR (← instantiateMVars (← g.getType))
    let slow := prefine.slow.get (← getOptions) && !t.isAppOf ``And && !t.isAppOf ``Exists
    let t0 ← IO.monoMsNow
    let say (w : String) : TacticM Unit := do
      if slow then
        let d := (← IO.monoMsNow) - t0
        if d > 60 then IO.eprintln s!"      pfin {w} {d}ms {((← ppExpr t).pretty.take 150).toString.replace "\n" " "}"
    if ← byHyp g then replaceMainGoal []; say "assumption"; return
    let r ← (do try evalPfinCore g t; pure none catch e => pure (some e) : TacticM (Option Exception))
    say (if r.isSome then "fails" else "ok")
    if let some e := r then throw e

private structure RGoal where
  Γ : Lean.Expr
  α : Lean.Expr
  β : Lean.Expr
  H : Lean.Expr
  r : Lean.Expr
  m : Lean.Expr
  Q : Lean.Expr
  all : Lean.Expr

private def getR (g : MVarId) : MetaM RGoal := do
  let t ← instantiateMVars (← g.getType)
  let t := t.consumeMData
  unless t.isAppOfArity ``Refines 8 do throwError "prefine: not a refinement"
  let a := t.getAppArgs
  return { Γ := a[0]!, α := a[1]!, β := a[2]!, H := a[4]!, r := a[5]!, m := a[6]!, Q := a[7]!, all := t }

private def setR (g : MVarId) (t : Lean.Expr) (r m : Lean.Expr) : MetaM MVarId := do
  let a := t.getAppArgs
  g.replaceTargetDefEq (mkAppN t.getAppFn ((a.set! 5 r).set! 6 m))

/-- `x >>= f` as `(x, f)`. -/
private def bind? (e : Lean.Expr) : Option (Lean.Expr × Lean.Expr) :=
  if e.isAppOfArity ``Bind.bind 6 then some (e.getArg! 4, e.getArg! 5) else none
private def mbind? (e : Lean.Expr) : Option (Lean.Expr × Lean.Expr) :=
  if e.isAppOfArity ``Aeneas.Std.bind 4 then some (e.getArg! 2, e.getArg! 3) else none
private def isPure (e : Lean.Expr) : Bool := e.isAppOfArity ``Pure.pure 4

private def isFn (t : Lean.Expr) : Bool := t.consumeMData.isForall

/-- `match` on a constructor, without touching the alternatives. -/
private def redMatch (e : Lean.Expr) : MetaM (Option Lean.Expr) := do
  if let .const (.str _ "uncurry") _ := e.getAppFn then
    let xs0 := e.getAppArgs
    if xs0.size ≥ 5 then
      let p ← whnfR xs0[4]!
      if p.isAppOfArity ``Prod.mk 4 then
        return some (mkAppN xs0[3]! (#[p.getArg! 2, p.getArg! 3] ++ xs0.extract 5 xs0.size)).headBeta
    return none
  let some a ← matchMatcherApp? e | return none
  let ds ← a.alts.mapM fun x => return (`alt, fun _ => inferType x)
  withLocalDeclsD ds fun xs => do
    let r ← whnfD { a with alts := xs, remaining := #[] }.toExpr
    let some i := xs.findIdx? (· == r.getAppFn) | return none
    return some ((mkAppN a.alts[i]! (r.getAppArgs ++ a.remaining)).headBeta)

/-- Head form of a program without the lets of values; the points where branches meet stay. -/
private partial def headP (e : Lean.Expr) : MetaM Lean.Expr := do
  let e := e.consumeMData.headBeta
  match e with
  | .letE _ t v b _ => if isFn t then return e else headP (b.instantiate1 v)
  | _ =>
    if let some (x, _) := bind? e then
      let x' ← headP x
      if x' == x then return e
      match x' with
      | .letE n t v b nd =>
        let a := e.getAppArgs
        return .letE n t v (mkAppN e.getAppFn (a.set! 4 b |>.set! 5 (a[5]!.liftLooseBVars 0 1))) nd
      | _ => return mkAppN e.getAppFn (e.getAppArgs.set! 4 x')
    match ← redMatch e with
    | some e' => headP e'
    | _ =>
      match e.getAppFn with
      | .proj .. => let e' ← whnfCore e; if e' == e then return e else headP e'
      | _ => return e

private partial def headM (e : Lean.Expr) : MetaM Lean.Expr := do
  let e := e.consumeMData.headBeta
  match e with
  | .letE _ _ v b _ => headM (b.instantiate1 v)
  | _ =>
    if let some (x, _) := mbind? e then
      let x' ← headM x
      return if x' == x then e else mkAppN e.getAppFn (e.getAppArgs.set! 2 x')
    match ← redMatch e with
    | some e' => headM e'
    | _ =>
      if let .const n _ := e.getAppFn then
        if n.isStr && (n.getString! == "body" || (n.getString!.splitOn "_loop").length > 1) then
          if let some e' ← delta? e then return ← headM e'.headBeta
      return e

/-- `(a, b).1` and the like, anywhere in `e`. -/
private def hasProj (env : Environment) (e : Lean.Expr) : Bool := (e.find? fun e => isRed env e).isSome
where isRed (env : Environment) (e : Lean.Expr) : Bool := match e with
  | .proj _ _ x => (x.consumeMData.getAppFn.constName?.map env.isConstructor).getD false
  | .app f x => match f.getAppFn.constName?, x.consumeMData.getAppFn.constName? with
    | some n, some c => env.isConstructor c && (match env.getProjectionFnInfo? n with
      | some i => !i.fromClass && f.getAppNumArgs == i.numParams | none => false)
    | _, _ => false
  | _ => false
private def redProj (e : Lean.Expr) : MetaM Lean.Expr := do
  let env ← getEnv
  unless hasProj env e do return e
  Core.transform e (post := fun e => do
    let mut e := e
    if let .proj _ i x := e then
      if let some c := x.consumeMData.getAppFn.constName? then if let some (.ctorInfo ci) := env.find? c then
        return .done (x.consumeMData.getArg! (ci.numParams + i))
    if e.isApp then if let some n := e.getAppFn.constName? then if let some i := env.getProjectionFnInfo? n then
      if !i.fromClass && e.getAppNumArgs > i.numParams then
        let x := (e.getArg! i.numParams).consumeMData
        if let some c := x.getAppFn.constName? then if env.isConstructor c then
          e := (mkAppN (x.getArg! (i.numParams + i.i)) (e.getAppArgs.extract (i.numParams + 1) e.getAppNumArgs)).headBeta
          return .done e
    return .done e)
/-- The goal and all that is known, without them. -/
private def redProjAll (g : MVarId) : MetaM MVarId := g.withContext do
  let env ← getEnv
  let mut g := g
  let t ← instantiateMVars (← g.getType)
  if hasProj env t then g ← g.replaceTargetDefEq (← redProj t)
  for d in ← getLCtx do
    if d.isImplementationDetail then continue
    let t ← instantiateMVars d.type
    if hasProj env t then g ← g.replaceLocalDeclDefEq d.fvarId (← redProj t)
  return g

/-- Components of a tuple and how to get them from `s`. -/
private partial def comps (e s : Lean.Expr) : MetaM (List (Lean.Expr × Lean.Expr)) := do
  let e := e.consumeMData
  if e.isAppOfArity ``Prod.mk 4 then
    return (e.getArg! 2, ← mkAppM ``Prod.fst #[s]) :: (← comps (e.getArg! 3) (← mkAppM ``Prod.snd #[s]))
  else return [(e, s)]

/-- A field of a variable. -/
private def isPart (y : Lean.Expr) : MetaM Bool := do
  if y.isProj then return true
  let .const n _ := y.getAppFn | return false
  return (← isProjectionFn n) && !y.appArg!.isApp

private structure Facts where
  S : Lean.Expr
  H0 : Lean.Expr
  reps : Array LocalDecl
  cells : Array LocalDecl
  sets : Array LocalDecl
  hass : Array LocalDecl
  had : Array Lean.Expr := #[]
  /-- `G a.loc` for the `a` of the second place. -/
  mems : Array (Lean.Expr × Lean.Expr) := #[]

private def facts (H : Lean.Expr) : MetaM Facts := do
  let mut r : Facts := { S := default, H0 := default, reps := #[], cells := #[], sets := #[], hass := #[] }
  let mut ok := false
  for d in ← getLCtx do
    if d.isImplementationDetail then continue
    let t ← instantiateMVars d.type
    let d := d.setType t
    if t.isAppOfArity ``Heap.To 3 && t.getArg! 2 == H then r := { r with S := t.getArg! 0, H0 := t.getArg! 1 }; ok := true
    else if t.isAppOf ``Heap.rep && t.getArg! 0 == H then r := { r with reps := r.reps.push d }
    else if t.isAppOf ``Heap.at && t.getArg! 0 == H then r := { r with cells := r.cells.push d }
    else if t.isAppOfArity ``Heap.Has 2 && t.getArg! 0 == H then r := { r with hass := r.hass.push d }
    else if t.isAppOfArity ``Heap.Had 2 then r := { r with had := r.had.push (t.getArg! 1) }
    else if t.isAppOf ``Locs.Disj || t.isAppOf ``Heap.From then r := { r with sets := r.sets.push d }
    else if t.isApp && t.appArg!.isAppOfArity ``Addr.loc 1 && !t.isAppOf ``Locs.one && !t.isAppOf ``Not then
      r := { r with mems := r.mems.push (t.appFn!, t.appArg!.appArg!) }
  unless ok do throwError "prefine: no `Heap.To S H₀ H`"
  return r

/-- Two sets that `heap_disj` tells apart. -/
private partial def apart (fs : Facts) (a b : Lean.Expr) (fuel : Nat := 12) : Bool := Id.run do
  if fuel == 0 then return false
  if a.isAppOfArity ``Locs.or 2 then return apart fs (a.getArg! 0) b fuel && apart fs (a.getArg! 1) b fuel
  if b.isAppOfArity ``Locs.or 2 then return apart fs a (b.getArg! 0) fuel && apart fs a (b.getArg! 1) fuel
  let up (a : Lean.Expr) : List Lean.Expr := go a 8
  let us := up a; let bs := up b
  for x in us do
    for y in bs do
      if x.isAppOfArity ``Locs.Part 3 && y.isAppOfArity ``Locs.Part 3 && x.getArg! 0 == y.getArg! 0 && x.getArg! 1 == y.getArg! 1
          && x.getArg! 2 != y.getArg! 2 then return true
      for f in fs.sets do
        if f.type.isAppOfArity ``Locs.Disj 2 then
          let p := f.type.getArg! 0; let q := f.type.getArg! 1
          if (inOr p x).isSome && (inOr q y).isSome || (inOr p y).isSome && (inOr q x).isSome then return true
  for (xs, ys) in [(us, bs), (bs, us)] do
    for y in ys do
      if fs.had.contains y then
        for x in xs do
          for f in fs.sets do
            if f.type.isAppOfArity ``Heap.From 3 && f.type.getArg! 2 == x then
              let T := f.type.getArg! 1
              if T.isConstOf ``Locs.none || (T != x && apart fs T y (fuel - 1)) then return true
  for (x, y) in [(a, b), (b, a)] do
    if x.isAppOfArity ``Locs.one 1 then
      for (G, c) in fs.mems do
        if c == x.appArg! && G != y && apart fs G y (min (fuel - 1) 2) then return true
  return false
where go (a : Lean.Expr) : Nat → List Lean.Expr
  | 0 => [a]
  | k + 1 => a :: (if a.isAppOfArity ``Locs.Part 3 then go (a.getArg! 0) k else [])

/-- What the program has where the model has a value: its type, how to get it, and what it was before if that is known. -/
private structure Slot where
  nm : String := ""
  was : Option Lean.Expr
  ty : Lean.Expr
  now : Lean.Expr

/-- `found1` and `found` are names of one variable. -/
private def baseName (s : String) : String := (s.dropEndWhile (·.isDigit)).toString
private def score (a b : String) : Nat :=
  if a.isEmpty || b.isEmpty || a.startsWith "__" then 0 else if a == b then 2 else if baseName a == baseName b then 1 else 0
private def nameStr (n : Name) : String := match n.eraseMacroScopes with | .str _ s => s | _ => ""

/-- The names in the pattern of `fun (a, b, c) => ..`. -/
private partial def patNames (f : Lean.Expr) : MetaM (List String) := do
  match f.consumeMData with
  | .lam n _ b _ =>
    let b := b.consumeMData
    if let .const (.str _ "uncurry") _ := b.getAppFn then return ← patNames (b.getArg! 3)
    let some i ← isMatcherApp' b | return [nameStr n]
    let x := b.getArg! (i.numParams + 1 + i.numDiscrs)
    let rec go (e : Lean.Expr) (k : Nat) : List String := match k, e.consumeMData with
      | k + 1, .lam n _ b _ => nameStr n :: go b k
      | _, _ => []
    let ns := go x (i.altNumParams[0]!)
    return if i.numAlts == 1 && b.getArg! (i.numParams + 1) == .bvar 0 then ns else [nameStr n]
  | f =>
    if let .const (.str _ "uncurry") _ := f.getAppFn then
      if let .lam n _ b _ := (f.getArg! 3).consumeMData then
        return nameStr n :: (← patNames b)
    return []
where isMatcherApp' (b : Lean.Expr) : MetaM (Option MatcherInfo) := do
  let .const c _ := b.getAppFn | return none
  let some i ← getMatcherInfo? c | return none
  return if b.getAppNumArgs == i.arity then some i else none

/-- How `e` is taken from the tuple `t`: `1` and `2` for its halves. -/
private partial def pathOf (t e : Lean.Expr) : Option String :=
  let e := e.consumeMData
  if e == t then some ""
  else if e.isAppOfArity ``Prod.fst 3 then (pathOf t e.appArg!).map (· ++ "1")
  else if e.isAppOfArity ``Prod.snd 3 then (pathOf t e.appArg!).map (· ++ "2")
  else match e with
    | .proj ``Prod 0 e => (pathOf t e).map (· ++ "1")
    | .proj ``Prod 1 e => (pathOf t e).map (· ++ "2")
    | _ => none

/-- The names that the body of a loop gives to the parts of its state `t`. -/
private partial def letNames (t e : Lean.Expr) : List (String × String) :=
  match e.consumeMData.headBeta with
  | .letE n _ v b _ =>
    match pathOf t v with
    | some p => (p, nameStr n) :: letNames t (b.instantiate1 v)
    | none => []
  | _ => []

private partial def slotsOf (ty e : Lean.Expr) : MetaM (List Slot) := do
  let ty' ← whnfR ty
  if ty'.isAppOfArity ``Prod 2 then
    return (← slotsOf (ty'.getArg! 0) (← mkAppM ``Prod.fst #[e])) ++ (← slotsOf (ty'.getArg! 1) (← mkAppM ``Prod.snd #[e]))
  return [{ was := none, ty, now := e }]

private def repOf? (α : Lean.Expr) : MetaM (Option (Lean.Expr × Lean.Expr)) := do
  let β ← mkFreshExprMVar (mkSort 1)
  let some i ← synthInstance? (mkApp2 (mkConst ``Rep) α β) | return none
  let i ← instantiateMVars i
  let t ← whnfR (← inferType i)
  return some (i, t.getArg! 1)

/-- `o`, the type of a place of the program, may be that of an object `α` of the model. -/
private def sameObj (α o : Lean.Expr) : Bool :=
  let o := o.consumeMData
  if o.isAppOfArity ``Obj 1 then
    match α.getAppFn.constName?, o.appArg!.getAppFn.constName? with
    | some a, some b => nameStr a == nameStr b
    | _, _ => true
  else true

/-- The cells that the result of the function may share. -/
private def resultSet : MetaM Lean.Expr := do
  for d in ← getLCtx do
    let t ← instantiateMVars d.type
    if t.isAppOfArity `PionLean.Sem.FinalQ 3 then
      let q := t.getArg! 2
      let ls ← q.getAppArgs.filterM fun a => return (← inferType a).isConstOf ``Locs
      if let some T := ls[1]? then return T
  return mkConst ``Locs.none

/-- What a loop or a meeting of branches keeps, from the value `s0` of the model and what the program has there:
`fun s t H => ..`. -/
private def mkInv (H s0 τ : Lean.Expr) (t0 : Option Lean.Expr) (sn : List String) (tn : List (String × String)) : TacticM Lean.Expr := do
  let tgt ← instantiateMVars (← getMainTarget)
  let σ ← inferType s0
  let fs ← facts H
  let weak := prefine.weak.get (← getOptions)
  let base (F : Lean.Expr) : Lean.Expr := Id.run do
    let mut b := F
    while b.isAppOfArity ``Locs.Part 3 do b := b.getArg! 0
    return b
  let src (F : Lean.Expr) : Option Lean.Expr :=
    (fs.sets.find? fun f => f.type.isAppOfArity ``Heap.From 3 && f.type.getArg! 0 == fs.H0 && f.type.getArg! 2 == base F).map (·.type.getArg! 1)
  let rec orParts (T : Lean.Expr) : Nat → List Lean.Expr
    | 0 => [T]
    | k + 1 => if T.isAppOfArity ``Locs.or 2 then orParts (T.getArg! 0) k ++ orParts (T.getArg! 1) k else [T]
  let Ss := orParts fs.S 40
  let inS (F : Lean.Expr) : Bool :=
    Ss.contains (base F) || match src F with | some T => T.isConstOf ``Locs.none || (orParts T 40).all fun x => Ss.contains (base x) | none => false
  -- as `inS`, also through several calls and for an object put together from parts
  let rec within (F : Lean.Expr) : Nat → Bool
    | 0 => false
    | k + 1 =>
      if F.isAppOfArity ``Locs.or 2 then within (F.getArg! 0) k && within (F.getArg! 1) k
      else inS F || (match src F with | some T => within T k | none => false)
        || (F.isAppOfArity ``Locs.one 1 && fs.mems.any fun (G, c) => c == F.appArg! && G != F && within G k)
  withLocalDeclD `s σ fun s => withLocalDeclD `t τ fun t => withLocalDeclD `H (mkConst ``Heap) fun H' => do
    let ss ← comps s0 s
    let ts ← match t0 with
      | some t0 => (← comps t0 t).mapM fun (e, p) => return ({ was := some e, ty := ← inferType e, now := p } : Slot)
      | none => slotsOf τ t
    let sn := if sn.length == ss.length then sn else ss.map fun _ => ""
    let mut left := ts.map fun o => { o with nm := ((pathOf t o.now).bind fun p => tn.lookup p).getD "" }
    let addrName (y : Lean.Expr) : MetaM String := do
      if y.isFVar then return nameStr (← y.fvarId!.getUserName) else return ""
    -- the best of `xs` by name; one that another variable of the model is named like is no candidate
    let pick {γ : Type} (n : String) (xs : List (String × γ)) : Option γ := Id.run do
      for k in [2, 1] do
        if let some x := xs.find? fun x => score n x.1 == k then return some x.2
      match xs.find? fun x => sn.all fun m => score m x.1 == 0 with
      | some x => return some x.2
      | none => return (xs.head?).map (·.2)
    let mut eqs : Array Lean.Expr := #[← mkAppM ``Heap.To #[fs.S, fs.H0, H']]
    -- objects: the set before, if any, and what is said of the new one
    let mut ents : Array (Option Lean.Expr × (Lean.Expr → Lean.Expr)) := #[]
    let mut kept : Array Lean.Expr := #[]
    let mut sets : Array Lean.Expr := #[]
    let mut used : Array FVarId := #[]
    let rd (a b : Lean.Expr) : MetaM Bool := withReducible <| isDefEq a b
    let mut placed : Array Lean.Expr := #[]
    for ((e, p), n) in ss.zip sn do
      let ty ← inferType e
      if (← isPlain ty) || (← isOptP ty) then
        let mut cs := []
        for o in left do
          if ← rd o.ty ty then
            match o.was with
            | some e' => if score n o.nm > 0 || (← isDefEq e e') then cs := cs ++ [(o.nm, o.now)]
            | none => cs := cs ++ [(o.nm, o.now)]
        if let some p' := pick n cs then
          left := left.filter (·.now != p')
          eqs := eqs.push (← mkEq p' p)
      else
        let mut rs := []
        for d in fs.reps do
          if !used.contains d.fvarId then
            if ← rd (d.type.getArg! 2) ty then
              if ← rd (d.type.getArg! 5) e then rs := rs ++ [(← addrName (d.type.getArg! 6), d)]
        let r? := pick n rs
        if let some d := r? then
          used := used.push d.fvarId
          let a := d.type.getAppArgs
          let mut o? := left.find? fun o => o.was == some a[6]!
          if o?.isNone then
            let mut os := []
            for o in left do
              if o.was.isNone && sameObj ty o.ty then
                if ← rd o.ty a[3]! then os := os ++ [(o.nm, o)]
            o? := pick n os
          let y := (o?.map (·.now)).getD a[6]!
          if let some o := o? then left := left.filter (·.now != o.now)
          let α ← whnfR a[2]!
          let flat ← if α.isAppOfArity ``Pion.Array 1 then isPlain (α.getArg! 0) else pure false
          let a := (a.set! 0 H').set! 5 p |>.set! 6 y
          if flat && o?.isNone then
            kept := kept.push (mkAppN d.type.getAppFn a); sets := sets.push a[1]!
          else ents := ents.push (some a[1]!, fun F => mkAppN d.type.getAppFn (a.set! 1 F))
        else if let some (i, β) ← repOf? ty then
          let mut os := []
          for o in left do
            if sameObj ty o.ty then if ← rd o.ty β then os := os ++ [(o.nm, o)]
          let o? := pick n os
          if let some o := o? then
            left := left.filter (·.now != o.now)
            ents := ents.push (none, fun F => mkAppN (mkConst ``Heap.rep) #[H', F, ty, β, i, p, o.now])
          else
            -- a branch changes it where it is
            let mut hs := []
            for d in fs.reps do
              if !used.contains d.fvarId then
                if ← rd (d.type.getArg! 2) ty then
                  unless ← ss.anyM fun (e, _) => rd (d.type.getArg! 5) e do hs := hs ++ [(← addrName (d.type.getArg! 6), d)]
            if let some d := pick n hs then
              used := used.push d.fvarId
              let a := d.type.getAppArgs
              placed := placed.push a[6]!
              ents := ents.push (some a[1]!, fun F => mkAppN d.type.getAppFn ((a.set! 0 H').set! 5 p |>.set! 1 F))
    let placed' := placed
    let moves (c : Lean.Expr) : Bool :=
      placed'.contains c || ss.any fun (e, _) => fs.reps.any fun r => r.type.getArg! 5 == e && r.type.getArg! 6 == c
    -- cells of an object that changes
    let gone := ents.toList.filterMap (·.1)
    let inside (F : Lean.Expr) : Bool := Id.run do
      let mut b := F
      while b.isAppOfArity ``Locs.Part 3 do
        b := b.getArg! 0
        if gone.contains b then return true
      return false
    for d in fs.reps do
      if used.contains d.fvarId then continue
      let a := d.type.getAppArgs  -- H F α β inst x y
      let y := a[6]!
      -- the parts of an object: it has them, and this may change them
      if ← isPart y then
        let c := if y.isProj then y.projExpr! else y.appArg!
        if ← fs.cells.anyM fun d => do
          let b := d.type.getAppArgs
          return b.back! == c && moves b[3]! then continue
        -- a field that the object had before another value was written to it, and that nothing uses any more
        let holds := fs.cells.any fun d =>
          let b := d.type.getAppArgs.back!
          b == c || (b.find? (· == y)).isSome
        unless holds do
          if (tgt.find? (· == y)).isNone then continue
      if ← fs.cells.anyM fun d => do
        let b := d.type.getAppArgs
        return moves b[3]! && (← getEnv).isConstructor (b.back!.getAppFn.constName?.getD .anonymous) && b.back!.getAppArgs.contains y then continue
      let maybe := inS a[1]! || (weak && (match src a[1]! with | some T => (orParts T 16).any inS | none => false))
      if ents.any fun e => match e.1 with | some A => maybe && !apart fs A a[1]! | none => false then continue
      if moves y || inside a[1]! then continue
      match left.find? fun o => o.was == some y with
      | some o => ents := ents.push (some a[1]!, fun F => mkAppN d.type.getAppFn (((a.set! 0 H').set! 6 o.now).set! 1 F))
      | none => kept := kept.push (mkAppN d.type.getAppFn (a.set! 0 H')); sets := sets.push a[1]!
    for d in fs.cells do
      let a := d.type.getAppArgs
      unless moves a[3]! do
        kept := kept.push (mkAppN d.type.getAppFn (a.set! 0 H')); sets := sets.push (mkApp (mkConst ``Locs.one) a[3]!)
    for d in fs.hass do kept := kept.push (mkAppN d.type.getAppFn (d.type.getAppArgs.set! 0 H'))
    -- where an object is from: a call that takes several may share cells of one with another, so then all of them count
    let old (F : Lean.Expr) : Bool := match src F with | some T => !T.isConstOf ``Locs.none | none => true
    let many := (ents.filter fun e => match e.1 with | some F => within F 40 | none => false).size > 1
      && ents.any fun e => match e.1 with | some F => within F 40 && old F | none => false
    let origin (F : Lean.Expr) : MetaM Lean.Expr := do
      if many && within F 40 then return fs.S
      return if base F == F then F else (src F).getD F
    let decls := ents.map fun _ => (`F, fun (_ : Array Lean.Expr) => pure (mkConst ``Locs))
    let body ← withLocalDeclsD decls fun Fs => do
      let new (e : Lean.Expr) : Lean.Expr := e.replace fun x => Id.run do
        for i in [0:ents.size] do
          if ents[i]!.1 == some x then return some Fs[i]!
        return none
      let mut ps := (ents.zip Fs).map fun (e, F) => e.2 F
      ps := ps ++ eqs ++ kept
      for f in fs.sets do
        if !f.type.isAppOf ``Heap.From then continue
        if ents.any fun e => match e.1 with | some F => f.type.getAppArgs.contains F && !(many && within F 40) | none => false then
          ps := ps.push (mkAppN f.type.getAppFn (f.type.getAppArgs.map new))
      for i in [0:ents.size] do
        let some A := ents[i]!.1 | continue
        for j in [i + 1:ents.size] do
          if let some B := ents[j]!.1 then
            if apart fs A B then ps := ps.push (← mkAppM ``Locs.Disj #[Fs[i]!, Fs[j]!])
        for G in sets.toList.eraseDups do
          if apart fs A G then ps := ps.push (← mkAppM ``Locs.Disj #[Fs[i]!, G])
      for i in [0:ents.size] do
        match ents[i]!.1 with
        | some F =>
          if (many && within F 40) || !fs.sets.any (fun f => f.type.isAppOf ``Heap.From && f.type.getArg! 2 == F) then
            ps := ps.push (← mkAppM ``Heap.From #[fs.H0, ← origin F, Fs[i]!])
        | none =>
          let from_ ← if weak then resultSet else pure (mkConst ``Locs.none)
          ps := ps.push (← mkAppM ``Heap.From #[fs.H0, from_, Fs[i]!])
          for j in [0:ents.size] do
            if j < i || (j > i && ents[j]!.1.isSome) then ps := ps.push (← mkAppM ``Locs.Disj #[Fs[i]!, Fs[j]!])
          for G in sets.toList.eraseDups do
            if from_.isConstOf ``Locs.none || apart fs from_ G then ps := ps.push (← mkAppM ``Locs.Disj #[Fs[i]!, G])
      let mut b := mkAndN ps.toList
      for F in Fs.reverse do b ← mkAppM ``Exists #[← mkLambdaFVars #[F] b]
      return b
    mkLambdaFVars #[s, t, H'] body

private def withGoalTac (g : MVarId) (t : TacticM Unit) : TacticM (List MVarId) := do
  let gs ← getGoals
  setGoals [g]; t
  let r ← getGoals
  setGoals gs; return r

private def viaT (t : TSyntax `tactic) : TacticM Unit := do
  let s ← saveState
  let slow := prefine.slow.get (← getOptions); let t0 ← IO.monoMsNow
  if slow then
    let x ← PrettyPrinter.ppTactic ⟨t.raw⟩
    IO.eprintln s!"    > {(x.pretty.take 100).toString.replace "\n" " "}"
  tryCatchRuntimeEx (do evalTactic t; if slow then IO.eprintln s!"    < {(← IO.monoMsNow) - t0}ms, {(← getGoals).length} goals") fun e => do
    if slow then IO.eprintln s!"    < error {(← IO.monoMsNow) - t0}ms {((← e.toMessageData.toString).take 700).toString.replace "\n" " "}"
    if e.isRuntime then
      s.restore
      throwError "{e.toMessageData}\nin {t}\nat {← getMainGoal}"
    if ((← e.toMessageData.toString).splitOn "\nin (").length > 1 then throw e
    throwError "{e.toMessageData}\nin ({t})"

/-- Takes conjunctions, tuples and equations of the hypotheses `work` apart. -/
private partial def tidy (g : MVarId) (work : List Name) : MetaM (List MVarId) := do
  match work with
  | [] => return [g]
  | n :: rest => g.withContext do
    let some d := (← getLCtx).findFromUserName? n | tidy g rest
    let t ← whnfR (← instantiateMVars d.type)
    let split (g : MVarId) (f : FVarId) : MetaM (List MVarId) := do
      let mut out := []
      for s in ← g.cases f do
        let (names, g') ← s.mvarId.withContext do
          let mut lctx ← getLCtx
          let mut names := []
          for x in s.fields do
            if let .fvar y := x then
              let n ← mkFreshUserName `x
              lctx := lctx.setUserName y n; names := names ++ [n]
          let g' ← mkFreshExprMVarAt lctx (← getLocalInstances) (← s.mvarId.getType) .syntheticOpaque
          s.mvarId.assign g'
          return (names, g'.mvarId!)
        out := out ++ (← tidy g' (names ++ rest))
      return out
    if t.isAppOf ``And || t.isAppOf ``Exists || t.isAppOf ``Prod || t.isConstOf ``False || t.isConstOf ``Unit
        || t.isConstOf ``PUnit then split g d.fvarId
    else if t.isAppOfArity ``Eq 3 then
      let l ← whnfR (t.getArg! 1); let r ← whnfR (t.getArg! 2)
      if (l.isFVar || r.isFVar) && !((t.getArg! 1).isFVar || (t.getArg! 2).isFVar) then
        let g' ← g.replaceLocalDeclDefEq d.fvarId (← mkEq l r)
        return ← tidy g' (n :: rest)
      if (t.getArg! 1).isFVar || (t.getArg! 2).isFVar then
        try
          let g' ← subst g d.fvarId
          tidy g' rest
        catch _ => tidy g rest
      else if (t.getArg! 1).isAppOf ``Prod.mk && (t.getArg! 2).isAppOf ``Prod.mk || (← whnfR (t.getArg! 1)).isAppOf ``Option.some then
        try split g d.fvarId catch _ => tidy g rest
      else tidy g rest
    else if t.isAppOf ``LoopI then
      let t' ← whnfCore ((← delta? t).getD t).headBeta
      let g' ← g.replaceLocalDeclDefEq d.fvarId (← reduceAll' t')
      tidy g' (n :: rest)
    else if t.isAppOfArity ``LoopQ 9 then
      let a ← whnfR (t.getArg! 6); let b ← whnfR (t.getArg! 7)
      if a.isFVar then
        tidyVar g a.fvarId! n rest
      else if b.isFVar then tidyVar g b.fvarId! n rest
      else if b.isAppOf ``Prod.mk && (b.getArg! 2).isFVar then tidyVar g (b.getArg! 2).fvarId! n rest
      else
        let t' ← whnfR ((← unfoldDefinition? t).getD t)
        let t' ← match ← reduceMatcher? t'.headBeta with | .reduced e => pure e | _ => whnfCore t'
        let g' ← g.replaceLocalDeclDefEq d.fvarId t'.headBeta
        tidy g' (n :: rest)
    else if t.isAppOf ``Heap.rep then
      let α ← whnfR (t.getArg! 2)
      if α.isAppOf ``Prod then
        let (_, g') ← g.note n (← mkAppM ``rep_pair_fwd #[.fvar d.fvarId])
        tidy (← g'.tryClear d.fvarId) (n :: rest)
      else if (← isPlain α) || (← isOptP α) then
        let (_, g') ← g.note n (← mkAppM (if ← isPlain α then ``rep_plain else ``rep_optP) #[.fvar d.fvarId])
        tidy (← g'.tryClear d.fvarId) (n :: rest)
      else
        let env ← getEnv
        let x ← whnfR (t.getArg! 5); let y ← whnfR (t.getArg! 6)
        if (t.getArg! 5).isAppOf ``Prod.fst || (t.getArg! 5).isAppOf ``Prod.snd || (t.getArg! 6).isAppOf ``Prod.fst || (t.getArg! 6).isAppOf ``Prod.snd then
          if x != t.getArg! 5 || y != t.getArg! 6 then
            let g' ← g.replaceLocalDeclDefEq d.fvarId (mkAppN t.getAppFn ((t.getAppArgs.set! 5 x).set! 6 y))
            return ← tidy g' (n :: rest)
        let β ← whnfR (t.getArg! 3)
        let .const bn _ := β.getAppFn | tidy g rest
        if bn == ``Addr then
          unless (← whnfR (t.getArg! 2)).isAppOf ``Pion.Array do return ← tidy g rest
          let m ← mkAppM ``rep_mem #[.fvar d.fvarId]
          let mt ← inferType m
          for d in ← getLCtx do if d.type == mt then return ← tidy g rest
          let (_, g') ← g.note (← mkFreshUserName `hm) m mt
          return ← tidy g' rest
        let ctor (e : Lean.Expr) : Option Name := match e.getAppFn with
          | .const c _ => if env.isConstructor c then some c else none
          | _ => none
        match ctor x, ctor y with
        | some cx, some cy =>
          if (if cy == ``Sum.inl then "Ok" else if cy == ``Sum.inr then "Err" else cy.getString!) != cx.getString! then
            let g ← g.exfalso
            g.assign (← mkAppM ``Heap.rep.rel #[.fvar d.fvarId])
            return ← tidy' rest []
          let inv := if cy == ``Sum.inl then ``rep_ok else if cy == ``Sum.inr then ``rep_err else if cy == ``Option.some then ``rep_some else if cy == ``Option.none then ``True.intro else cy ++ `inv
          if inv == ``True.intro then return ← tidy (← g.tryClear d.fvarId) rest
          unless env.contains inv do return ← tidy g rest
          let (_, g') ← g.note n (← mkAppM inv #[.fvar d.fvarId])
          tidy (← g'.tryClear d.fvarId) (n :: rest)
        | some _, none => if y.isFVar then tidyVar g y.fvarId! n rest else tidy g rest
        | none, some _ => if x.isFVar then tidyVar g x.fvarId! n rest else tidy g rest
        | none, none =>
          if isStructure env bn && y.isFVar then tidyVar g y.fvarId! n rest else tidy g rest
    else tidy g rest
where
  tidy' (_ : List Name) (r : List MVarId) : MetaM (List MVarId) := return r
  reduceAll' (t : Lean.Expr) : MetaM Lean.Expr := return t.headBeta
  tidyVar (g : MVarId) (f : FVarId) (n : Name) (rest : List Name) : MetaM (List MVarId) := do
    let mut out := []
    for s in ← g.cases f do
      out := out ++ (← tidy s.mvarId (n :: rest))
    return out

private partial def introAll (g : MVarId) (acc : List Name := []) : MetaM (MVarId × List Name) := do
  let t ← instantiateMVars (← g.getType)
  let t := t.consumeMData.headBeta
  if t.isForall then
    let n ← mkFreshUserName `x
    let (_, g') ← g.intro n
    introAll g' (acc ++ [n])
  else
    return (← if t == (← g.getType) then pure g else g.replaceTargetDefEq t, acc)

elab "pintros" : tactic => do
  let (g, ns) ← introAll (← getMainGoal)
  replaceMainGoal (← tidy g ns)

/-- `tidy` for everything known of objects, and for what is known of a part of a value that has just been taken
apart: `(a, b).1 = c` says what the variable `a` is. -/
private def tidyReps (g : MVarId) : MetaM (List MVarId) := g.withContext do
  let mut ns := []
  for d in ← getLCtx do
    let t := (← instantiateMVars d.type).consumeMData
    if t.isAppOf ``Heap.rep then ns := ns ++ [d.userName]
    else if let some (_, a, b) := t.eq? then
      if ← [a, b].anyM fun x => return !x.isFVar && (← whnfR x).isFVar then ns := ns ++ [d.userName]
  tidy g ns

private def refNames (m : Lean.Expr) : Option Name :=
  match m.getAppFn with
  | .const n _ => some (n ++ `ref)
  | _ => none

/-- Finds the refinement theorem for the call `m`, or a hypothesis that says the same. -/
private def callLemma (m : Lean.Expr) : TacticM (Option (TSyntax `term)) := do
  let some n := refNames m | return none
  if (← getEnv).contains n then return some (mkIdent n)
  -- a function of the group of mutually recursive ones at hand
  let n := n.getPrefix ++ `rref
  if (← getEnv).contains n then return some (mkIdent n) else return none

/-- The parts of `Ok S T H` that the theorem ends in, kept in the context by `prefine`. -/
def FinalQ {α β : Type} (_ : α → β → Heap → Prop) : Prop := True

/-- `Q'` for what is after `x` in `x >>= f`, from the state in one of the branches. -/
private partial def branchState (r : Lean.Expr) : MetaM (Option Lean.Expr) := do
  -- last value returned by a branch of the model whose parts are known in the context
  let r ← headM r
  if r.isAppOfArity ``Aeneas.Std.Result.ok 2 then return some (r.getArg! 1)
  if r.isAppOf ``ite then
    let a ← branchState (r.getArg! 4)
    let b ← branchState (r.getArg! 3)
    let ok (x : Option Lean.Expr) := x.any fun x => !x.hasLooseBVars && !x.isAppOf ``Sum.inl
    if ok a then return a
    if ok b then return b
    if a.any (!·.hasLooseBVars) then return a
    return b
  if let some m ← matchMatcherApp? r then
    let mut best := none
    for x in m.alts do
      let b := x.getForallBody.consumeMData
      let mut b := b
      while b.isLambda do b := b.bindingBody!.consumeMData
      if let some v ← branchState'' b then if !v.isAppOf ``Sum.inl then return some v else best := some v
    return best
  if let some (_, .lam _ _ b _) := mbind? r then
    if let some x ← branchState' b then return some x
  return none
where
  branchState'' (b : Lean.Expr) : MetaM (Option Lean.Expr) := do
    if let some (_, .lam _ _ c _) := mbind? b then return ← branchState'' c
    branchState' b
  branchState' (b : Lean.Expr) : MetaM (Option Lean.Expr) := do
    if b.isAppOfArity ``Aeneas.Std.Result.ok 2 && !(b.getArg! 1).hasLooseBVars then return some (b.getArg! 1)
    return none

private def finalQ : MetaM Lean.Expr := do
  for d in ← getLCtx do
    let t ← instantiateMVars d.type
    if t.isAppOfArity ``FinalQ 3 then return t.getArg! 2
  throwError "prefine: no `FinalQ`"

/-- Opens the object whose cell is read. -/
elab "pobj_load" : tactic => do
  (← getMainGoal).withContext do
  let G ← getR (← getMainGoal)
  let some (x, _) := bind? G.m | throwError "no read"
  let a := x.getArg! 2
  for d in ← getLCtx do
    let t ← instantiateMVars d.type
    if t.isAppOf ``Heap.rep && t.getArg! 0 == G.H && t.getArg! 6 == a then
      let h := mkIdent `hobj
      let e ← Term.exprToSyntax (.fvar d.fvarId)
      evalTactic (← `(tactic| (have $h := $e; pobj_open $h)))
      replaceMainGoal (← tidy (← getMainGoal) [`hobj])
      return
  throwError "no object"

/-- Looks at the variable behind `d`: replaces it by the constructor it is known to be, or tells the cases apart. -/
private partial def splitOnVar (d : Lean.Expr) : TacticM Bool := do
  let mut v ← whnfR d
  -- a pattern may look at the parts of a constructor
  if let .const c _ := v.getAppFn then
    if (← getEnv).isConstructor c then
      let some x ← part? v | return false
      v := x
  unless v.isFVar do return false
  let g ← getMainGoal
  for h in ← getLCtx do
    if h.isImplementationDetail then continue
    if let some (_, a, b) := (← instantiateMVars h.type).eq? then
      if a.isFVar || !(← getEnv).isConstructor (b.getAppFn.constName?.getD .anonymous) then continue
      if (← whnfR a) == v && !b.containsFVar v.fvarId! then
        let g ← g.changeLocalDecl h.fvarId (← mkEq v b)
        let g ← subst g v.fvarId!
        replaceMainGoal (← tidyReps g)
        return true
  let mut out := []
  for s in ← g.cases v.fvarId! do out := out ++ (← tidyReps s.mvarId)
  replaceMainGoal out
  return true
where
  part? (v : Lean.Expr) : MetaM (Option Lean.Expr) := do
    for x in v.getAppArgs do
      let x ← whnfR x
      if x.isFVar then
        let .const n _ := (← whnfR (← inferType x)).getAppFn | continue
        if n.getPrefix == `Pt.qbe_tv || n == ``Bool || n == ``Option || n == ``Sum || n == ``Prod then
          if (← getEnv).find? n |>.any (·.isInductive) then return some x
      else if (← getEnv).isConstructor (x.getAppFn.constName?.getD .anonymous) then
        if let some y ← part? x then return some y
    return none


private def lamNames : Lean.Expr → Nat → List String
  | .lam n _ b _, k + 1 => nameStr n :: lamNames b k
  | .mdata _ e, k => lamNames e k
  | _, _ => []

/-- What follows the value of the model in `r` is what follows a point where branches meet. -/
private def joinsAt (r : Lean.Expr) : TacticM Bool := do
  let some (x, f) := mbind? r | return false
  unless x.getAppNumArgs > 1 do return false
  let v := x.getArg! 1
  let next := (mkApp f v).headBeta
  for d in ← getLCtx do
    if d.isImplementationDetail then continue
    let t ← instantiateMVars d.type
    unless t.isForall && t.getForallBody.isAppOf ``Refines do continue
    let is ← forallTelescope t fun xs t => do
      let f' := (t.getArg! 5)
      let e := f'.replaceFVar xs[0]! (if v.isAppOfArity ``Sum.inr 3 then v.getArg! 2 else v)
      return e == next || e.headBeta == next
    if is then return true
  return false

/-- `_`, or a tuple of them, so that taking a value of type `t` apart goes on. -/
private partial def holes (t : Lean.Expr) : TacticM (TSyntax `term) := do
  let t ← whnfR t
  if t.isAppOfArity ``Prod 2 then
    let a ← holes (t.getArg! 0); let b ← holes (t.getArg! 1)
    `(term| ($a, $b))
  else `(term| _)

/-- Calls the new cell of the step what the program calls it. -/
private def nameAddr (n : String) (old : LocalContext) : TacticM Unit := do
  if n.isEmpty then return
  let g ← getMainGoal
  let some d := (← g.getDecl).lctx.findDeclRev? fun d =>
    if !d.isImplementationDetail && d.type.isConstOf ``Addr && !old.contains d.fvarId then some d else none | return
  replaceMainGoal [← g.rename d.fvarId (.str .anonymous n)]

/-- Empty arrays of what is not plain among the values `s0` of the model: which cell of the program they are. -/
private def emptyReps (H s0 : Lean.Expr) (sn : List String) : TacticM Bool := do
  let g ← getMainGoal
  g.withContext do
    let ss ← comps s0 s0
    let sn := if sn.length == ss.length then sn else ss.map fun _ => ""
    let fs ← facts H
    for ((e, _), n) in ss.zip sn do
      unless e.isAppOf ``Pion.Array.ofList && (e.getArg! (e.getAppNumArgs - 1)).isAppOf ``List.nil do continue
      let ty ← whnfR (← inferType e)
      unless ty.isAppOfArity ``Pion.Array 1 do continue
      let α := ty.getArg! 0
      if ← isPlain α then continue
      if ← fs.reps.anyM fun d => withReducible <| isDefEq (d.type.getArg! 5) e then continue
      let mut cs := []
      for d in fs.cells do
        let a := d.type.getAppArgs
        if a.back!.isAppOf ``List.nil && a[3]!.isFVar then cs := cs ++ [(nameStr (← a[3]!.fvarId!.getUserName), d)]
      let best := (cs.filter fun c => score n c.1 > 0) ++ (cs.filter fun c => sn.all fun m => score m c.1 == 0)
      for (_, d) in best do
        try
          let h ← mkAppOptM ``rep_nil #[none, some α, none, none, none, none, some (.fvar d.fvarId)]
          let (f, g') ← g.note (← mkFreshUserName `x) h
          let gs ← tidy (← g'.tryClear d.fvarId) [← g'.withContext f.getUserName]
          replaceMainGoal gs
          return true
        catch _ => continue
    return false

/-- Objects of the state `s0` that are open and changed: says of each what it is as a whole. -/
private def closeReps (H s0 : Lean.Expr) : TacticM Bool := do
  let g ← getMainGoal
  g.withContext do
    let fs ← facts H
    for (e, _) in ← comps s0 s0 do
      unless (← getEnv).isConstructor (e.getAppFn.constName?.getD .anonymous) do continue
      if e.hasLooseBVars then continue
      let ty ← inferType e
      if (← isPlain ty) then continue
      let some (i, β) ← repOf? ty | continue
      unless (← whnfR β).isConstOf ``Addr do continue
      if ← fs.reps.anyM fun d => withReducible <| isDefEq (d.type.getArg! 5) e then continue
      let some T := ty.getAppFn.constName? | continue
      for d in fs.cells do
        let a := d.type.getAppArgs
        unless (a[1]!.getAppFn.constName?.map nameStr) == some (nameStr T) do continue
        let s ← saveState
        try
          let F ← mkFreshExprMVar (mkConst ``Locs)
          let t := mkAppN (mkConst ``Heap.rep) #[H, F, ty, β, i, e, a[3]!]
          let p ← mkFreshExprMVar t .syntheticOpaque
          setGoals [p.mvarId!]
          evalTactic (← `(tactic| prep))
          let p ← instantiateMVars p
          if p.hasExprMVar then throwError "open"
          let (_, g') ← g.note (← mkFreshUserName `x) p (← instantiateMVars t)
          setGoals [g']
          return true
        catch _ => s.restore
    return false

/-- The value of a shift of the model. -/
def shiftVal? (e : Lean.Expr) : Option Name := match e.getAppFn.constName? with
  | some ``Pion.U64.shr => ``shr64 | some ``Pion.U64.shl => ``shl64
  | some ``Pion.U64.shr_i32 => ``shr64i | some ``Pion.U64.shl_i32 => ``shl64i
  | some ``Pion.I64.shr_i32 => ``sar64i | some ``Pion.I64.shl_i32 => ``sal64i
  | some ``Pion.U32.shr => ``shr32 | some ``Pion.U32.shl => ``shl32
  | some ``Pion.U32.shr_i32 => ``shr32i | some ``Pion.U32.shl_i32 => ``shl32i
  | some ``Pion.I32.shr => ``sar32 | some ``Pion.I32.shl => ``sal32
  | _ => none

elab "pstep" : tactic => do
  let g ← redProjAll (← getMainGoal)
  replaceMainGoal [g]
  g.withContext do
  let G ← getR g
  let r ← redProj (← headM G.r); let m ← redProj (← headP G.m)
  let g ← setR g G.all r m
  replaceMainGoal [g]
  g.withContext do
  if let some (x, _) := bind? m then
    if isPure x then return ← viaT (← `(tactic| refine Refines.pureB ?_))
  -- the model first
  if let some h := shiftVal? r then return ← viaT (← `(tactic| refine Refines.val $(mkIdent h) ?_))
  if let some (x, _) := mbind? r then
    if let some h := shiftVal? x then return ← viaT (← `(tactic| refine Refines.valB $(mkIdent h) ?_))
    if let some (x1, _) := mbind? x then
      -- the program is where branches meet; the model may be, too, and be a sequence there
      if m.isApp && m.getAppFn.isFVar && !x1.isAppOfArity ``Aeneas.Std.Result.ok 2 then
        for d in ← getLCtx do
          let t ← instantiateMVars d.type
          let is ← forallTelescope t fun _ t => return t.isAppOfArity ``Refines 8 && (t.getArg! 6).getAppFn == m.getAppFn
          unless is do continue
          let s ← saveState
          try
            let h ← Term.exprToSyntax (.fvar d.fvarId)
            let v ← holes t.bindingDomain!
            let bs ← m.getAppArgs.mapM fun b => Term.exprToSyntax b
            viaT (← `(tactic| (refine $h $v $bs* _ ?_; beta_reduce)))
          catch _ => s.restore; continue
          return ← viaT (← `(tactic| pfin))
      return ← viaT (← `(tactic| refine Refines.massoc ?_))
    if x.isAppOfArity ``Aeneas.Std.Result.ok 2 then
      -- on the way to where branches meet, the value of the model is still needed
      unless !isPure m && (← joinsAt r) do return ← viaT (← `(tactic| refine Refines.mpure ?_))
  -- a point where branches meet
  if let .letE _ Jt J b _ := m then
    -- it only negates what the branches give, where the model does so in each: no point of its own
    let neg ← lambdaTelescope J fun _ e => do
      if let some (x, _) := bind? e then
        if isPure x && x.appArg!.isAppOfArity ``not 1 then return true
      return e.getAppFn.isFVar && e.getAppArgs.any (·.isAppOfArity ``not 1)
    if neg then
      let g ← setR g G.all r (b.instantiate1 J)
      replaceMainGoal [g]; return
    if let some (x, _) := mbind? r then
      if x.isAppOf ``ite || (← matchMatcherApp? x).isSome then
        if let some v0 ← branchState x then
          -- the program does not come here when it returned: the model's value is the other half
          let early := v0.isAppOfArity ``Sum.inr 3
          let v := if early then v0.getArg! 2 else v0
          let (γs, _) ← forallTelescope Jt fun xs _ => return (← xs.mapM fun x => inferType x, ())
          let τ ← if γs.isEmpty then pure (mkConst ``Unit) else
            γs.toList.dropLast.foldrM (fun a b => mkAppM ``Prod #[a, b]) γs.back!
          if ← emptyReps G.H v (← patNames ((mbind? r).get!).2) then return
          let k := γs.size
          let jn := (List.range k).zip (lamNames J k) |>.map fun (i, n) => ("".pushn '2' i ++ (if i + 1 == k then "" else "1"), n)
          let q ← mkInv G.H v τ none (← patNames ((mbind? r).get!).2) jn
          let some (_, f) := mbind? r | unreachable!
          let P ← withLocalDeclD `k Jt fun k => do
            let gas := G.all.getAppArgs
            let decls := #[(`a, ← inferType v)] ++ γs.map (`b, ·)
            let vf (y : Lean.Expr) : Lean.Expr := if early then mkApp v0.appFn! y else y
            let T ← withLocalDeclsDND decls fun ys => withLocalDeclD `H (mkConst ``Heap) fun H' => do
              let bs := ys.extract 1 ys.size
              let tup ← if bs.isEmpty then pure (mkConst ``Unit.unit) else
                bs.toList.dropLast.foldrM (fun a b => mkAppM ``Prod.mk #[a, b]) bs.back!
              let goal := mkAppN G.all.getAppFn (((gas.set! 4 H').set! 5 (mkApp f (vf ys[0]!)).headBeta).set! 6 (mkAppN k bs))
              mkForallFVars (ys.push H') (← mkArrow (mkAppN q #[ys[0]!, tup, H']).headBeta goal)
            mkLambdaFVars #[k] T
          let P ← Term.exprToSyntax P
          let body ← Term.exprToSyntax (.lam `k Jt b .default)
          let Js ← Term.exprToSyntax J
          viaT (← `(tactic| refine Refines.join (J := $Js) (body := $body) $P (fun k hk => ?_) ?_))
          viaT (← `(tactic| on_goal 2 => pintros))
          return
    let g ← setR g G.all r (b.instantiate1 J)
    replaceMainGoal [g]; return
  -- the model takes apart a pair that it knows by name only
  let e := (mbind? r).elim r (·.1)
  if let .const (.str _ "uncurry") _ := e.getAppFn then
    if e.getAppNumArgs ≥ 5 then
      if ← splitOnVar (e.getArg! 4) then return
  if isPure m then
    if r.isAppOfArity ``Aeneas.Std.Result.ok 2 then
      return ← viaT (← `(tactic| (refine Refines.ret ?_; (try simp only [LoopI, LoopQ]); pfin)))
    if (mbind? r).any (·.1.isAppOf ``ite) then return ← viaT (← `(tactic| (refine Refines.iteLB (fun hc => ?_) (fun hc => ?_))))
    if r.isAppOf ``ite then return ← viaT (← `(tactic| (refine Refines.iteL (fun hc => ?_) (fun hc => ?_))))
    let e := (mbind? r).elim r (·.1)
    if let some a ← matchMatcherApp? e then
      for d in a.discrs do if ← splitOnVar d then return
    throwError "prefine: the program returns, the model goes on; {r.getAppFn} {(← redMatch r).isSome} {(← matchMatcherApp? r).isSome}{indentExpr r}\n{g}"
  let onIte (x : Lean.Expr) (inBind : Bool) : TacticM Unit := do
    let mr := (mbind? r).map (·.1)
    if inBind then
      -- `let x ← if ..; f x`: both have it
      if let some rx := mr then
        if rx.isAppOf ``ite then
          let some v ← branchState rx | throwError "prefine: no state for the branch"
          let _ := x
          let q ← Term.exprToSyntax (← mkInv G.H v (x.getArg! 0) none (← patNames ((mbind? r).get!).2) [])
          viaT (← `(tactic| refine Refines.bind (Q' := $q) ?_ ?_))
          viaT (← `(tactic| on_goal 2 => pintros))
          return
      viaT (← `(tactic| fail "prefine: a branch the model does not have"))
    else if r.isAppOf ``ite then
      viaT (← `(tactic| refine Refines.ite (by pcond) (fun hc => ?_) (fun hc => ?_)))
    else if (mr.map (·.isAppOf ``ite)).getD false then
      viaT (← `(tactic| refine Refines.iteB (by pcond) (fun hc => ?_) (fun hc => ?_)))
    else
      viaT (← `(tactic| (refine Refines.iteR (fun hc => ?_) (fun hc => ?_) <;> first | contradiction | skip)))
  if m.isAppOf ``ite then return ← onIte m false
  if m.isAppOf ``panicM then return ← viaT (← `(tactic| exact Refines.panic))
  let onMatch (e : Lean.Expr) : TacticM Unit := do
    let some a ← matchMatcherApp? e | throwError "prefine: cannot step{indentExpr e}"
    let some d := a.discrs.find? (fun d => !(d.isAppOf ``Prod.mk)) | throwError "prefine: match"
    let g ← getMainGoal
    unless ← splitOnVar d do
      let (_, fs, g) ← g.generalizeHyp #[{ expr := d, hName? := some `hm }]
      let mut out := []
      for s in ← g.cases fs[0]! do out := out ++ [s.mvarId]
      replaceMainGoal out
  if (← matchMatcherApp? m).isSome then return ← onMatch m
  if let some (x, _) := bind? m then
    if (bind? x).isSome then return ← viaT (← `(tactic| refine Refines.assoc ?_))
    if isPure x then return ← viaT (← `(tactic| refine Refines.pureB ?_))
    if x.isAppOf ``panicM then return ← viaT (← `(tactic| exact Refines.panicB))
    if x.isAppOf ``ite then return ← onIte x true
    if (← matchMatcherApp? x).isSome then
      -- the same value looked at on both sides
      if let some rx := (mbind? r).map (·.1) then
        if (← matchMatcherApp? rx).isSome then return ← onMatch x
      return ← onMatch x
    -- the model decides something the program does not ask for here
    let own := match x.getAppFn.constName? with
      | some c => [``Rt.load, ``Rt.store, ``Rt.alloc, ``Rt.Array.lit, ``Rt.Array.make, ``Rt.Array.copy, ``Rt.Array.push, ``Rt.Array.pop].contains c
      | none => false
    unless own do
      let e := (mbind? r).elim r (·.1)
      if let some a ← matchMatcherApp? e then
        for d in a.discrs do if ← splitOnVar d then return
      if e.isAppOf ``ite then
        if e == r then return ← viaT (← `(tactic| (refine Refines.iteL (fun hc => ?_) (fun hc => ?_))))
        else return ← viaT (← `(tactic| (refine Refines.iteLB (fun hc => ?_) (fun hc => ?_))))
    let elemPlain ← if (`PionLean.Sem.Rt.Array).isPrefixOf (x.getAppFn.constName?.getD .anonymous) then isPlain (x.getArg! 0) else pure true
    let tacs ← match x.getAppFn.constName? with
      | some ``Rt.load => pure (some (← `(tactic| first
          | (refine Refines.load (by assumption) ?_)
          | (pobj_load; refine Refines.load (by assumption) ?_))))
      | some ``Rt.store => pure (some (← `(tactic| (refine Refines.storeT (by assumption) ?_; pintros; heap_step))))
      | some ``Rt.Array.length => pure (some (← `(tactic| (refine Refines.len (by assumption) ?_; pintros))))
      | some ``Rt.Array.get => pure (some (← if elemPlain then `(tactic| ((first | refine Refines.atP (by assumption) ?_ | refine Refines.atPe (by assumption) (by peq) ?_); pintros)) else `(tactic| (refine Refines.at_ (by assumption) ?_; pintros))))
      | some ``Rt.Array.set => pure (some (← if elemPlain then `(tactic| (refine Refines.setP (by assumption) ?_; pintros; heap_step))
          else `(tactic| (refine Refines.set_ (by assumption) (by prep) (by heap_notin) ?_; pintros; heap_step))))
      | some ``Rt.Array.push => pure (some (← if elemPlain then `(tactic| (refine Refines.pushP (by assumption) ?_; pintros; heap_step))
          else `(tactic| (refine Refines.push_ (by assumption) (by prep) (by heap_notin) ?_; pintros; heap_step))))
      | some ``Rt.Array.pop => pure (some (← `(tactic| (refine Refines.popP (by assumption) ?_; pintros; heap_step))))
      | some ``Rt.Array.swap => pure (some (← `(tactic| (refine Refines.swap_ (by assumption) ?_; pintros; heap_step))))
      | some ``Rt.Array.lit => pure (some (← if elemPlain then `(tactic| (refine Refines.litP (by first | decide | (simp only [List.length_cons, List.length_nil]; decide)) ?_; pintros; heap_step)) else `(tactic| (refine Refines.litNil ?_; pintros; heap_step))))
      | some ``Rt.Array.make => pure (some (← `(tactic| (refine Refines.makeP ?_; pintros; heap_step))))
      | some ``Rt.Array.copy => pure (some (← `(tactic| (refine Refines.copyP (by assumption) ?_; pintros; heap_step))))
      | some ``Rt.alloc => pure (some (← `(tactic| (refine Refines.allocT ?_; pintros; heap_step))))
      | some ``iDiv => pure (some (← `(tactic| ((first | refine Refines.div32 (by pdiv) ?_ | refine Refines.div64 (by pdiv) ?_); pintros))))
      | some ``iRem => pure (some (← `(tactic| ((first | refine Refines.rem32 (by pdiv) ?_ | refine Refines.rem64 (by pdiv) ?_); pintros))))
      | some ``uDiv => pure (some (← `(tactic| ((first | refine Refines.udiv64 (by pdiv) ?_ | refine Refines.udiv32 (by pdiv) ?_); pintros))))
      | some ``uRem => pure (some (← `(tactic| ((first | refine Refines.urem64 (by pdiv) ?_ | refine Refines.urem32 (by pdiv) ?_); pintros))))
      | _ => pure none
    if let some t := tacs then
      let inModel := match x.getAppFn.constName? with
        | some c => [``Rt.Array.length, ``Rt.Array.get, ``Rt.Array.set, ``Rt.Array.swap, ``iDiv, ``iRem, ``uDiv, ``uRem].contains c
        | none => false
      if inModel && (mbind? r).isNone && !r.isAppOfArity ``Aeneas.Std.Result.ok 2 then
        viaT (← `(tactic| refine Refines.etaR ?_))
      viaT t
      if [``Rt.alloc, ``Rt.Array.lit, ``Rt.Array.make, ``Rt.Array.copy].contains (x.getAppFn.constName?.getD .anonymous) then
        if let .lam n _ b _ := m.appArg!.consumeMData then
          let n := match b.consumeMData with | .letE n' _ (.bvar 0) _ _ => n' | _ => n
          nameAddr (nameStr n) (← getLCtx)
      return
    if x.isAppOf ``ForIn.forIn then
      let t0 := x.getAppArgs[x.getAppNumArgs - 2]!
      let some (rx, _) := mbind? r | throwError "prefine: a loop the model does not have"
      unless rx.isAppOfArity ``Aeneas.Std.loop 4 do throwError "prefine: a loop the model does not have"
      let s0 := rx.getArg! 3
      let β ← whnfR (rx.getArg! 1)
      let sn ← patNames (rx.getArg! 2)
      if ← emptyReps G.H s0 sn then return
      if ← closeReps G.H s0 then return
      let tn ← withLocalDeclD `t (← inferType t0) fun t =>
        return letNames t (mkApp2 x.appArg! (mkConst ``Unit.unit) t).headBeta
      if β.isAppOf ``Sum then
        unless t0.isAppOf ``Prod.mk do throwError "prefine: a loop without state"
        let I ← mkInv G.H s0 (← inferType (t0.getArg! 3)) (some (t0.getArg! 3)) sn
          (tn.filterMap fun (p, n) => if p.startsWith "2" then some ((p.drop 1).toString, n) else none)
        let fs ← facts G.H
        let _ := fs
        let I ← Term.exprToSyntax I
        let q ← Term.exprToSyntax (← finalQ)
        viaT (← `(tactic| refine Refines.bind (Q' := LoopQ $q $I) (Refines.forever (LoopI $I) ⟨rfl, ?_⟩ ?_) ?_))
      else
        let I ← Term.exprToSyntax (← mkInv G.H s0 (← inferType t0) (some t0) sn tn)
        viaT (← `(tactic| refine Refines.bind (Q' := $I) (Refines.forever $I ?_ ?_) ?_))
      viaT (← `(tactic| on_goal 3 => pintros))
      viaT (← `(tactic| on_goal 2 => pintros))
      viaT (← `(tactic| on_goal 1 => (beta_reduce; pfin)))
      return
    if let some l ← callLemma x then
      let n ← forallTelescope (← getConstInfo l.raw.getId).type fun xs _ => xs.filterM fun x => return (← x.fvarId!.getDecl).binderInfo.isExplicit
      let arg ← `(term| (by parg))
      let app ← `(term| $l:term $(Array.replicate n.size arg)*)
      let app ← if n.isEmpty then `(term| $l:term) else pure app
      let s ← saveState
      let mut why : Array String := #[]
      for t in [← `(tactic| refine Refines.callP $app ?_), ← `(tactic| refine Refines.call $app ?_),
          ← `(tactic| refine Refines.callP (Refines.eqM $app (by congr 1 <;> peq)) ?_),
          ← `(tactic| refine Refines.call (Refines.eqM $app (by congr 1 <;> peq)) ?_)] do
        try
          viaT t
          viaT (← `(tactic| all_goals pintros))
          viaT (← `(tactic| all_goals heap_step))
          return
        catch e =>
          s.restore
          let m ← e.toMessageData.toString
          why := why.push (if m.length > 900 then (m.take 900).toString ++ " ..." else m)
      throwError "prefine: no way to use {l.raw.getId}\n{"\n".intercalate (why.toList.map ("  @@ " ++ ·))}"
    throwError "prefine: cannot step{indentExpr x}"
  -- the end of a path inside a branch that others meet
  if m.isApp && m.getAppFn.isFVar then
    for d in ← getLCtx do
      let t ← instantiateMVars d.type
      let is ← forallTelescope t fun _ t => return t.isAppOfArity ``Refines 8 && (t.getArg! 6).getAppFn == m.getAppFn
      if is then
        let h ← Term.exprToSyntax (.fvar d.fvarId)
        do
          let isOk := (mbind? r).any (·.1.isAppOfArity ``Aeneas.Std.Result.ok 2)
          let v ← match mbind? r with
            | some (x, _) => if x.isAppOfArity ``Aeneas.Std.Result.ok 2 then
                let v := x.getArg! 1
                Term.exprToSyntax (if v.isAppOfArity ``Sum.inr 3 then v.getArg! 2 else v) else holes t.bindingDomain!
            | none => holes t.bindingDomain!
          let bs ← m.getAppArgs.mapM fun b => Term.exprToSyntax b
          if isOk then viaT (← `(tactic| refine Refines.mpure ?_))
          return ← viaT (← `(tactic| (refine $h $v $bs* _ ?_; beta_reduce; pfin)))
  if (bind? m).isNone && m.getAppFn.isConst then
    if (mbind? r).isSome || r.isAppOfArity ``Aeneas.Std.Result.ok 2 then return ← viaT (← `(tactic| refine Refines.etaP ?_))
    else return ← viaT (← `(tactic| refine Refines.eta2 ?_))
  throwError "prefine: cannot step{indentExpr m}"

elab "prefine" : tactic => do
  let g ← getMainGoal
  g.withContext do
  let G ← getR g
  let q ← whnfR G.Q
  unless q.isAppOf ``Ok do throwError "prefine: the goal does not end in `Ok`"
  let hto ← mkAppM ``Heap.To #[q.getArg! 0, G.H, G.H]
  let (_, g) ← (← g.assert (← mkFreshUserName `ht) hto (← mkAppOptM ``Heap.To.refl #[some (q.getArg! 0), some G.H])).intro1P
  let (_, g) ← (← g.assert (← mkFreshUserName `hQ) (← mkAppM ``FinalQ #[q]) (mkConst ``True.intro)).intro1P
  -- the sets of cells that are there from the start
  let mut g1 := g
  let mut had : Array Lean.Expr := #[]
  for d in ← g.withContext getLCtx do
    let t ← instantiateMVars d.type
    if t.isAppOf ``Heap.rep && !had.contains (t.getArg! 1) then
      had := had.push (t.getArg! 1)
      g1 := (← (← g1.assert (← mkFreshUserName `had) (← mkAppM ``Heap.Had #[t.getArg! 0, t.getArg! 1])
        (← mkAppM ``Heap.rep.dom #[.fvar d.fvarId])).intro1P).2
  replaceMainGoal (← tidyReps g1)
  let mut todo ← getGoals
  let mut n := 0
  while !todo.isEmpty do
    let g := todo.head!
    if ← g.isAssigned then todo := todo.tail!; continue
    n := n + 1
    if n > 3000 then throwError "prefine: no end at {g}"
    setGoals [g]
    let t ← IO.monoMsNow; let hb ← IO.getNumHeartbeats
    -- the bound on heartbeats is on a step, not on how many steps a function has
    tryCatchRuntimeEx (withTheReader Core.Context (fun c => { c with maxHeartbeats := 1000000 * 1000 }) <| withCurrHeartbeats (Tactic.withoutRecover (evalTactic (← `(tactic| pstep)))))
      fun e => do throwError "{e.toMessageData}\nat {g}"
    if prefine.slow.get (← getOptions) then
      IO.eprintln s!"{n} {(← IO.monoMsNow) - t}ms {((← IO.getNumHeartbeats) - hb) / 1000} left {todo.length} {((← ppGoal g).pretty.splitOn "⊢").getLast!.take 160 |>.toString.replace "\n" " "}"
    todo := (← getGoals) ++ todo.tail!
  setGoals []

end PionLean.Sem
