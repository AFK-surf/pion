import PionLean.Audit
import PionProofs.AuditFaults
import PionProofs.AlgosProgram
import PionProofs.VlibProgram
/-!
`PionLean.Audit.audit` finds each fault of `Models.AuditFaults` and `PionProofs.AuditFaults`, and each statement below
that is no refinement for all arguments.
-/
open Lean Elab Command PionLean.Sem PionLean.Audit Aeneas.Std

/-- The errors that `act` logs. -/
def errors (act : CommandElabM Unit) : CommandElabM (List String) := do
  let before := (← get).messages
  modify ({ · with messages := {} })
  act
  let found := (← get).messages.toList
  modify ({ · with messages := before })
  found.mapM (·.data.toString)

run_cmd do
  let refs ← IO.mkRef #[]
  let found ← errors do refs.set (← audit [(`Px.vlib.safe_div, 1)] fun m => m.getRoot != `Models).1
  if (← refs.get).contains `Px.audit_faults.ghost.ref then throwError "counted: the ref of no model"
  let wanted := ["audit_faults.truth is an axiom", "audit_faults.also is an axiom", "audit_faults.and_also is an axiom", "Px.audit_faults.taken.ref is an axiom", "audit_faults.rests_on_it depends on audit_faults.truth",
    "audit_faults.as_def depends on audit_faults.also", "hid depends on audit_faults.and_also",
    "says how a value is represented",
    "Px.audit_faults.empty_ref.ref does not say", "Px.audit_faults.by_hand is defined by hand",
    "Px.algos.codes.match_1 is defined by hand", "audit_faults.runs is opaque", "audit_faults.sealed is opaque",
    "no Px.<fn>.ref for "]
  for w in wanted do
    unless found.any (·.contains w) do throwError "not found: {w}\nfound: {found}"
  let bare := found.filter (·.contains "no Px.<fn>.ref for ") |>.head!
  for f in ["no_ref", "no_loop0", "empty_ref_loop0", "swap_loop0", "Cell_loop0", "Cell.ctorElim", "Cell.mk.more", "not_all", "unseen", "taken",
      "Holds.in_class", "holds", "in_inst", "cell_inst", "cell_inst.part",
      "adds", "kind_loop0", "same_loop0", "algos.codes", "algos.LIMIT"] do
    unless bare.contains f do throwError "not found: {f}\nfound: {bare}"
  -- What `deriving` makes, and how values are compared, are no functions.
  for f in ["BEq", "beq", "Ord", "ord", "audit_faults.same,", "audit_faults.same]"] do
    if bare.contains f then throwError "found: {bare}"
  unless found.length == wanted.length do throwError "found: {found}"

/-- `#ref f : t`: `t` says that `Px.f` refines `f`. `#no_ref f "why" : t`: it does not, and `why` is in the answer. -/
def answer (f : TSyntax `ident) (t : TSyntax `term) : CommandElabM (Option String) := liftTermElabM do
  let type ← Term.elabType t
  Term.synthesizeSyntheticMVarsNoPostponing
  (← wrongRef f.getId (`Px ++ f.getId) (← instantiateMVars type) [(`Px.vlib.safe_div, 1)]).mapM (·.toString)
elab "#ref " f:ident " : " t:term : command => do
  if let some why ← answer f t then throwError "refused: {why}"
elab "#no_ref " f:ident why:str " : " t:term : command => do
  let some got ← answer f t | throwError "accepted"
  unless got.contains why.getString do throwError "refused for something else: {got}"

#ref algos.swap : ∀ (Γ : Ctx) (H : Heap) a b, Refines Γ H (algos.swap a b) (Px.algos.swap a b) (Ok .none .none H)
#ref algos.sum : ∀ (Γ : Ctx) (H : Heap) (F : Locs) xs xs', H.rep F xs xs' → Refines Γ H (algos.sum xs) (Px.algos.sum xs') (Ok .none .none H)
#ref algos.sum : ∀ (Γ : Ctx) (H : Heap) (F : Locs) xs xs', [Γ.HasCode Px.algos.codes] → H.rep F xs xs' →
  Refines Γ H (algos.sum xs) (Px.algos.sum xs') (Ok .none .none H)
#ref algos.insertion_sort : ∀ (Γ : Ctx) (H : Heap) (F : Locs) xs xs', H.rep F xs xs' →
  Refines Γ H (algos.insertion_sort xs) (Px.algos.insertion_sort xs') (Ok F F H)

-- Not for all arguments.
#no_ref algos.swap "not arbitrary" : ∀ (Γ : Ctx) (H : Heap) a, Refines Γ H (algos.swap a a) (Px.algos.swap a a) (Ok .none .none H)
#no_ref algos.swap "not arbitrary" : ∀ (Γ : Ctx) (H : Heap) a, Refines Γ H (algos.swap a 0#i32) (Px.algos.swap a 0#i32) (Ok .none .none H)
#no_ref algos.swap "not related" : ∀ (Γ : Ctx) (H : Heap) a b c, Refines Γ H (algos.swap a b) (Px.algos.swap a c) (Ok .none .none H)
#no_ref algos.swap "not arbitrary" : ∀ (Γ : Ctx) (H : Heap) a b, Refines Γ H (algos.swap a b) (Px.algos.swap b a) (Ok .none .none H)
#no_ref algos.swap "not arbitrary" : ∀ (Γ : Ctx) (H : Heap) (F G : Locs) a b, H.rep F a b → H.rep G b a →
  Refines Γ H (algos.swap a b) (Px.algos.swap b a) (Ok .none .none H)
#no_ref algos.swap "premise" : ∀ (Γ : Ctx) (H : Heap) (F : Locs) a b, H.rep F a a →
  Refines Γ H (algos.swap a b) (Px.algos.swap a b) (Ok .none .none H)
#no_ref algos.swap "premise" : ∀ (Γ : Ctx) (H : Heap) a b, a = b → Refines Γ H (algos.swap a b) (Px.algos.swap a b) (Ok .none .none H)
#no_ref algos.swap "premise" : ∀ (Γ : Ctx) (H : Heap) a b, False → Refines Γ H (algos.swap a b) (Px.algos.swap a b) (Ok .none .none H)
#no_ref algos.swap "_e : Empty" : ∀ (Γ : Ctx) (H : Heap) a b (_e : Empty), Refines Γ H (algos.swap a b) (Px.algos.swap a b) (Ok .none .none H)
#no_ref algos.sum "not related" : ∀ (Γ : Ctx) (H : Heap) xs xs', Refines Γ H (algos.sum xs) (Px.algos.sum xs') (Ok .none .none H)
#no_ref algos.sum "premise" : ∀ (Γ : Ctx) (H : Heap) xs xs', H.rep .none xs xs' →
  Refines Γ H (algos.sum xs) (Px.algos.sum xs') (Ok .none .none H)
#no_ref algos.sum "premise" : ∀ (Γ : Ctx) (H H' : Heap) (F : Locs) xs xs', Heap.rep H' F xs xs' →
  Refines Γ H (algos.sum xs) (Px.algos.sum xs') (Ok .none .none H)
#no_ref algos.sum "premise" : ∀ (Γ : Ctx) (H : Heap) (F G : Locs) xs xs', H.rep F xs xs' → H.rep G xs xs' → F.Disj G →
  Refines Γ H (algos.sum xs) (Px.algos.sum xs') (Ok .none .none H)
-- With an instance of its own: nothing is related, or everything.
#no_ref algos.sum "instance" : ∀ (Γ : Ctx) (H : Heap) (F : Locs) (xs : Pion.Array I32) (xs' : Addr),
  @Heap.rep H F _ _ ⟨fun _ _ _ _ => False, fun _ h => h, fun _ h => h⟩ xs xs' →
  Refines Γ H (algos.sum xs) (Px.algos.sum xs') (Ok .none .none H)
#no_ref algos.swap "instance" : ∀ (Γ : Ctx) (H : Heap) a b, Refines Γ H (algos.swap a b) (Px.algos.swap a b)
  (@Ok .none .none H _ _ ⟨fun _ _ _ _ => True, fun _ h => h, fun _ h => h⟩)
-- Of something else, or less than the whole.
#no_ref algos.avg2 "Refines" : ∀ (Γ : Ctx) (H : Heap) a b, Refines Γ H (algos.swap a b) (Px.algos.swap a b) (Ok .none .none H)
#no_ref algos.swap "Refines" : True
-- With the `pure` of programs, and with `audit_faults.panics`, which Lean finds here.
#ref algos.LIMIT : Px.algos.LIMIT = @pure PionM Monad.toApplicative.toPure _ algos.LIMIT
#no_ref algos.LIMIT "it is not `Px.algos.LIMIT = pure" : Px.algos.LIMIT = pure algos.LIMIT
#no_ref algos.swap "it is not `Px.algos.swap = pure algos.swap`" : ∀ a b, algos.swap a b = algos.swap a b
#no_ref algos.swap "Refines" : ∀ (Γ : Ctx) (H : Heap) a b, Refines Γ H (algos.swap a b) (Px.algos.swap a b) (fun _ _ _ => True)
#no_ref algos.insertion_sort "cells" : ∀ (Γ : Ctx) (H : Heap) (F : Locs) xs xs', H.rep F xs xs' →
  Refines Γ H (algos.insertion_sort xs) (Px.algos.insertion_sort xs') (Ok (fun _ => True) F H)
-- The code of the package is what `pionc` gives, not what is named like it.
#no_ref algos.sum "premise" : ∀ (Γ : Ctx) (H : Heap) (F : Locs) xs xs', [Γ.HasCode Px.algos.codes.match_1] → H.rep F xs xs' →
  Refines Γ H (algos.sum xs) (Px.algos.sum xs') (Ok .none .none H)
#no_ref algos.swap "premise" : ∀ (Γ : Ctx) (H : Heap) a b, H.at I32 Px.audit_faults.by_hand 0#i32 →
  Refines Γ H (algos.swap a b) (Px.algos.swap a b) (Ok .none .none H)
#no_ref audit_faults.by_hand "not what `pionc` translates" : Px.audit_faults.by_hand = Px.audit_faults.by_hand
-- What a project has to name: a division that is not always defined, and by which argument.
#ref vlib.safe_div : ∀ (Γ : Ctx) (H : Heap) (a b : I32), DivOk a b →
  Refines Γ H (vlib.safe_div a b) (Px.vlib.safe_div a b) (Ok .none .none H)
#no_ref vlib.safe_div "premise" : ∀ (Γ : Ctx) (H : Heap) (a b : I32), DivOk b a →
  Refines Γ H (vlib.safe_div a b) (Px.vlib.safe_div a b) (Ok .none .none H)
#no_ref vlib.safe_div "premise" : ∀ (Γ : Ctx) (H : Heap) (a b : I32), DivOk a 0#i32 →
  Refines Γ H (vlib.safe_div a b) (Px.vlib.safe_div a b) (Ok .none .none H)
#no_ref algos.avg2 "premise" : ∀ (Γ : Ctx) (H : Heap) (a b : I32), DivOk a b →
  Refines Γ H (algos.avg2 a b) (Px.algos.avg2 a b) (Ok .none .none H)
