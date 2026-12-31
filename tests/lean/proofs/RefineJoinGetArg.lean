import PionLean.Refine.Nest
/-!
Regression tests for `PionLean.Refine`:
1. `prefine` join-point handling when a branch continuation wraps its parameter in a constructor
   and/or negation (e.g. `some !x`, `some x`) before forwarding to an outer join point, `pure`,
   or a subsequent `match`.
2. Safe arity guards in `Nest.lean`, `Step.lean`, and `Auto.lean` (including `do`-lifted
   `getArg!` calls inside `&&` guards and zero-arg / non-`Eq` `ite` conditions).
-/
open PionLean.Sem Aeneas.Std

set_option linter.unusedVariables false

namespace RefineJoinGetArg

inductive TlsPhase where
  | Prelude
  | FirstCiphertext
  | Application

inductive ReadState where
  | HttpBody
  | HttpHeader (a b : I32)
  | TlsHeader (phase : TlsPhase) (rem : I32) (a b : I32)
  | TlsBody (a b c : I32)

instance : Plain TlsPhase := {}
instance : Plain ReadState := {}

def readCompleteModel (state : ReadState) : Result Bool := do
  match state with
  | .HttpBody => Result.ok true
  | _ =>
    let o ← do
      match state with
      | .TlsHeader phase rem _ _ =>
        if rem = 0#i32 then
          match phase with
          | .FirstCiphertext =>
            let isFirst := true
            Result.ok (Option.some (!isFirst) : Option Bool)
          | _ =>
            let isFirst := false
            Result.ok (Option.some (!isFirst) : Option Bool)
        else
          Result.ok (Option.none : Option Bool)
      | _ =>
        Result.ok (Option.none : Option Bool)
    match o with
    | some v => Result.ok v
    | none => Result.ok false

def readCompleteProg (state : ReadState) : PionM Bool := do
  let res : Bool ← match state with
    | .HttpBody => pure true
    | _ =>
      let o : Option Bool ← match state with
        | .TlsHeader phase rem _ _ =>
          let inner : Option Bool ← if rem == 0#i32 then
              let isFirst : Bool ← match phase with
                | .FirstCiphertext => pure true
                | _ => pure false
              pure (some (!isFirst) : Option Bool)
            else
              pure (none : Option Bool)
          pure inner
        | _ =>
          pure (none : Option Bool)
      let out : Bool ← match o with
        | some v => pure v
        | none => pure false
      pure out
  pure res

theorem readComplete_ref {Γ : Ctx} {H : Heap} {s : ReadState} :
    Refines Γ H (readCompleteModel s) (readCompleteProg s) (Ok .none .none H) := by
  unfold readCompleteModel readCompleteProg
  prefine

-- Constructor-wrapped parameter forwarded to an outer join point without negation.
def wrapSomeModel (b : Bool) (c : I32) : Result Bool := do
  let o ← if c = 0#i32 then
      if b then Result.ok (Option.some true) else Result.ok (Option.some false)
    else Result.ok (Option.none : Option Bool)
  match o with
  | some v => Result.ok v
  | none => Result.ok false

def wrapSomeProg (b : Bool) (c : I32) : PionM Bool := do
  let o : Option Bool ← if c == 0#i32 then
      let x : Bool ← if b then pure true else pure false
      pure (some x : Option Bool)
    else
      pure (none : Option Bool)
  match o with
  | some v => pure v
  | none => pure false

theorem wrapSome_ref {Γ : Ctx} {H : Heap} {b : Bool} {c : I32} :
    Refines Γ H (wrapSomeModel b c) (wrapSomeProg b c) (Ok .none .none H) := by
  unfold wrapSomeModel wrapSomeProg
  prefine

-- Non-fvar continuation after `pure (some !x) >>= ...`.
def contNotSomeModel (p : TlsPhase) : Result Bool := do
  let o ← match p with
    | .FirstCiphertext => Result.ok (Option.some false)
    | _ => Result.ok (Option.some true)
  match o with
  | some v => Result.ok v
  | none => Result.ok false

def contNotSomeProg (p : TlsPhase) : PionM Bool := do
  let x : Bool ← match p with
    | .FirstCiphertext => pure true
    | _ => pure false
  let o ← pure (some (!x) : Option Bool)
  match o with
  | some v => pure v
  | none => pure false

theorem contNotSome_ref {Γ : Ctx} {H : Heap} {p : TlsPhase} :
    Refines Γ H (contNotSomeModel p) (contNotSomeProg p) (Ok .none .none H) := by
  unfold contNotSomeModel contNotSomeProg
  prefine

-- Direct `pure (some !x)` return from a join point.
def retNotSomeModel (p : TlsPhase) : Result (Option Bool) :=
  match p with
  | .FirstCiphertext => Result.ok (Option.some false)
  | _ => Result.ok (Option.some true)

def retNotSomeProg (p : TlsPhase) : PionM (Option Bool) := do
  let x : Bool ← match p with
    | .FirstCiphertext => pure true
    | _ => pure false
  pure (some (!x) : Option Bool)

theorem retNotSome_ref {Γ : Ctx} {H : Heap} {p : TlsPhase} :
    Refines Γ H (retNotSomeModel p) (retNotSomeProg p) (Ok .none .none H) := by
  unfold retNotSomeModel retNotSomeProg
  prefine

-- Join-point `ite` whose condition is a non-`Eq` `Prop` (guards `do`-lifted `inferType (c.getArg! 1)`).
def iteNonEqModel (t : TlsPhase) (p : Prop) [Decidable p] : Result Bool := do
  let _x ← match t with
    | .FirstCiphertext => Result.ok true
    | _ => Result.ok false
  if p then Result.ok false else Result.ok true

def iteNonEqProg (t : TlsPhase) (p : Prop) [Decidable p] : PionM Bool := do
  let _x : Bool ← match t with
    | .FirstCiphertext => pure true
    | _ => pure false
  if p then pure false else pure true

theorem iteNonEq_ref {Γ : Ctx} {H : Heap} {t : TlsPhase} {p : Prop} [Decidable p] :
    Refines Γ H (iteNonEqModel t p) (iteNonEqProg t p) (Ok .none .none H) := by
  unfold iteNonEqModel iteNonEqProg
  prefine

-- Zero-arg call followed by `Bytes.new` (exact shape that triggered `Nest.lean:243` `getRevArg!`).
def zeroArgConst : PionM I32 := pure 16#i32

theorem zeroArgConst.eq_pure : zeroArgConst = pure 16#i32 := rfl

def zeroArgBytesModel : Result Pion.Bytes := Result.ok (Pion.Bytes.new 16#i32)

def zeroArgBytesProg : PionM Addr := do
  let n : I32 ← zeroArgConst
  Rt.Bytes.new n

theorem zeroArgBytes_ref {Γ : Ctx} {H : Heap} :
    Refines Γ H zeroArgBytesModel zeroArgBytesProg (Ok .none .none H) := by
  unfold zeroArgBytesModel zeroArgBytesProg
  prefine

-- Direct `nest_at` guard check on a 0-arg `m` (paired with `test-lean.sh` `PANIC at` gate).
theorem nest_at_zero_arg_no_panic {Γ : Ctx} {H : Heap} :
    Refines Γ H (Result.ok (Pion.Bytes.new 16#i32)) zeroArgBytesProg (Ok .none .none H) := by
  unfold zeroArgBytesProg
  fail_if_success nest_at
  refine Refines.constB zeroArgConst.eq_pure ?_
  prefine

-- `heap_step` ignores non-full `Heap.rep` / `Heap.at` mentions and keeps going without panicking.
theorem heap_step_partial_hyps_no_panic {H H0 H1 : Heap} {S : Locs}
    (ht0 : Heap.To .none H0 H) (ht1 : Heap.To S H H1) (hfrom : H0.From .none S)
    (hrepPartial : ∀ (α β : Type) [Rep α β] (x : α) (y : β), H.rep .none x y)
    (hrepHead : (H.rep .none : I32 → I32 → Prop) = H.rep .none)
    (hatHead : (H.at I32 : Addr → I32 → Prop) = H.at I32) :
    Heap.To .none H0 H1 := by
  have _ : Heap.rep H .none 0#i32 0#i32 := hrepPartial I32 I32 0#i32 0#i32
  heap_step
  assumption

end RefineJoinGetArg
