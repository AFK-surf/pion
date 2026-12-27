/-
Proof-engineering layer for Pion's Iris program logic (`PionLean.Sem`):
1. Typed `PionM` combinators (`allocM`, `readM`, `writeM`, `chooseM`) built over
   the `allocE`/`readE`/`writeE`/`chooseE` primitives, together with `twpM`/`wpM`
   rules.
2. Generic typed array representation predicate `arrPtsToFrac` / `arrPtsTo` with
   Iris ProofMode instances (`Timeless`, `Persistent`, `Fractional`, `AsFractional`,
   `CombineSepGives`, `CombineSepAs`).
3. First-order `pion_bind` and `pion_step` tactics eliminating manual evaluation
   contexts `K`, `ofVal_bind` rewrites, and primitive heap framing boilerplate.
-/

import PionLean.Sem.Logic

namespace PionLean.Sem

open Aeneas.Data.Coinductive
open Iris Iris.BI Iris.ProofMode Iris.ProgramLogic Iris.ProgramLogic.Language Iris.ProgramLogic.Language.Notation
open Iris.Std

/-! ## 1. Codec injectivity & monad-law helpers -/

theorem Codec.encode_inj {α : Type 0} [Codec α] {a b : α}
    (h : Codec.encode a = Codec.encode b) : a = b := by
  have hdec := congrArg (Codec.decode (α := α)) h
  rw [Codec.decode_encode, Codec.decode_encode] at hdec
  exact Option.some.inj hdec

theorem pionM_bind_assoc {α β γ : Type 0} (m : PionM α) (f : α → PionM β) (g : β → PionM γ) :
    ((m >>= f) >>= g) = (m >>= fun a => f a >>= g) :=
  itree_bind_assoc m f g

theorem pionM_pure_bind {α β : Type 0} (a : α) (f : α → PionM β) :
    (pure a >>= f) = f a :=
  itree_ret_bind a f

/-! ## 2. Typed `PionM` heap combinators (pure wrappers, zero new effects) -/

/-- Typed heap allocation in `PionM` (wraps `allocE`). -/
def allocM {α : Type 0} [Codec α] (a : α) : PionM (Ref α) :=
  ITree.vis (E := PionE) (.alloc (Codec.encode a)) fun l => ITree.ret ⟨l⟩

/-- Typed two-step non-atomic read in `PionM` (wraps `readE`). -/
def readM {α : Type 0} [Codec α] (r : Ref α) : PionM α :=
  (readE r.loc).bind fun v =>
    match Codec.decode (α := α) v with
    | some a => ITree.ret a
    | none => ubM .typeError

/-- Typed two-step non-atomic write in `PionM` (wraps `writeE`). -/
def writeM {α : Type 0} [Codec α] (r : Ref α) (a : α) : PionM Unit :=
  (writeE r.loc (Codec.encode a)).bind fun _ => ITree.ret ()

/-- Typed internal nondeterministic choice in `PionM` (wraps `chooseE`; does not
    touch heap or trace and opens no callback window). -/
def chooseM (α : Type 0) [Codec α] (P : α → Prop) : PionM α :=
  (chooseE (fun v => ∃ a : α, v = Codec.encode a ∧ P a)).bind fun v =>
    match Codec.decode (α := α) v with
    | some a => ITree.ret a
    | none => ubM .typeError

section StepRules

variable {hlc : HasLC} {GF : BundledGFunctors} [PionGS hlc GF]
variable {s : Stuckness} {E : CoPset} {Φ : Val → IProp GF}
local bi (IProp GF)

/-! ## 3. Step-friendly primitive rules & bind combinators -/

theorem twp_value_eq (v : Val) (Φ : Val → IProp GF) :
    Φ v ⊢ WP (ITree.ret (E := PionE) v) @ s ; E [{ Φ }] :=
  twp.value (v := v) rfl

theorem twpM_bind_wand {α β : Type 0} [Codec α] [Codec β]
    (m : PionM α) (f : α → PionM β) (Ψ₁ : α → IProp GF) (Ψ₂ : β → IProp GF) :
    twpM m Ψ₁ ∗ (∀ a, Ψ₁ a -∗ twpM (f a) Ψ₂) ⊢ twpM (m >>= f) Ψ₂ := by
  iintro ⟨Hm, Hf⟩
  iapply twpM_bind
  iapply twpM_wand $$ Hm
  iexact Hf

theorem wpM_bind_wand {α β : Type 0} [Codec α] [Codec β]
    (m : PionM α) (f : α → PionM β) (Ψ₁ : α → IProp GF) (Ψ₂ : β → IProp GF) :
    wpM m Ψ₁ ∗ (∀ a, Ψ₁ a -∗ wpM (f a) Ψ₂) ⊢ wpM (m >>= f) Ψ₂ := by
  iintro ⟨Hm, Hf⟩
  iapply wpM_bind
  iapply wpM_wand $$ Hm
  iexact Hf

/-- Frame-friendly `wp_read` accepting a non-later `l ↦{dq} v`. -/
theorem wp_read_step (l : Loc) (dq : DFrac) (v : Val) :
    (l ↦{dq} v) ∗ (▷ (l ↦{dq} v -∗ Φ v)) ⊢ WP (readE l) @ s ; E {{ Φ }} := by
  iintro ⟨Hl, HΦ⟩
  iapply wp_read l dq v
  isplitl [Hl]; · inext; iexact Hl
  iexact HΦ

/-- Frame-friendly `wp_write` accepting a non-later `l ↦ v0`. -/
theorem wp_write_step (l : Loc) (v0 v : Val) :
    (l ↦ v0) ∗ (▷ (l ↦ v -∗ Φ .unit)) ⊢ WP (writeE l v) @ s ; E {{ Φ }} := by
  iintro ⟨Hl, HΦ⟩
  iapply wp_write l v0 v
  isplitl [Hl]; · inext; iexact Hl
  iexact HΦ

/-- Frame-friendly `wp_atomicRead` accepting a non-later `l ↦ v`. -/
theorem wp_atomicRead_step (l : Loc) (v : Val) :
    (l ↦ v) ∗ (▷ (l ↦ v -∗ Φ v)) ⊢ WP (atomicReadE l) @ s ; E {{ Φ }} := by
  iintro ⟨Hl, HΦ⟩
  iapply wp_atomicRead l v
  isplitl [Hl]; · inext; iexact Hl
  iexact HΦ

/-- Frame-friendly `wp_atomicWrite` accepting a non-later `l ↦ v0`. -/
theorem wp_atomicWrite_step (l : Loc) (v0 v : Val) :
    (l ↦ v0) ∗ (▷ (l ↦ v -∗ Φ .unit)) ⊢ WP (atomicWriteE l v) @ s ; E {{ Φ }} := by
  iintro ⟨Hl, HΦ⟩
  iapply wp_atomicWrite l v0 v
  isplitl [Hl]; · inext; iexact Hl
  iexact HΦ

/-- Frame-friendly `wp_cas_suc` accepting a non-later `l ↦ v0`. -/
theorem wp_cas_suc_step (l : Loc) (v0 expected desired : Val) (heq : v0 = expected) :
    (l ↦ v0) ∗ (▷ (l ↦ desired -∗ Φ (.bool true))) ⊢
      WP (casE l expected desired) @ s ; E {{ Φ }} := by
  iintro ⟨Hl, HΦ⟩
  iapply wp_cas_suc l v0 expected desired heq
  isplitl [Hl]; · inext; iexact Hl
  iexact HΦ

/-- Frame-friendly `wp_cas_fail` accepting a non-later `l ↦ v0`. -/
theorem wp_cas_fail_step (l : Loc) (v0 expected desired : Val) (hne : v0 ≠ expected) :
    (l ↦ v0) ∗ (▷ (l ↦ v0 -∗ Φ (.bool false))) ⊢
      WP (casE l expected desired) @ s ; E {{ Φ }} := by
  iintro ⟨Hl, HΦ⟩
  iapply wp_cas_fail l v0 expected desired hne
  isplitl [Hl]; · inext; iexact Hl
  iexact HΦ

/-! ## 4. Typed `PionM` heap rules (`allocM`, `readM`, `writeM`) -/

theorem twpM_alloc {α : Type 0} [Codec α] (a : α) (Ψ : Ref α → IProp GF) :
    (∀ r : Ref α, (r.loc ↦ Codec.encode a) -∗ Ψ r) ⊢ twpM (allocM a) Ψ := by
  unfold twpM allocM liftVal
  have hrew : (ITree.vis (E := PionE) (.alloc (Codec.encode a)) fun l => ITree.ret (Ref.mk (α := α) l)).bind
      (fun r => ITree.ret (Codec.encode r)) =
      (allocE (Codec.encode a)).bind fun v => ITree.ret v := by
    unfold allocE
    rw [itree_vis_bind, itree_vis_bind]
    congr 1; funext l
    rw [itree_ret_bind, itree_ret_bind]; rfl
  change _ ⊢ WP ((ITree.vis (E := PionE) (.alloc (Codec.encode a)) fun l =>
      ITree.ret (Ref.mk (α := α) l)).bind (fun r => ITree.ret (Codec.encode r))) @ _ ; _ [{ _ }]
  rw [hrew]
  iintro HΨ
  iapply twp_bind_expr
  iapply twp_alloc (Codec.encode a)
  iintro %l Hl
  iapply twp_value_eq
  iexists (Ref.mk (α := α) l)
  isplitr; · ipureintro; rfl
  iapply HΨ $$ Hl

theorem wpM_alloc {α : Type 0} [Codec α] (a : α) (Ψ : Ref α → IProp GF) :
    (▷ ∀ r : Ref α, (r.loc ↦ Codec.encode a) -∗ Ψ r) ⊢ wpM (allocM a) Ψ := by
  iintro HΨ
  unfold wpM
  have hne : toVal (liftVal (allocM a)) = none := by
    unfold liftVal allocM; rw [itree_vis_bind]; exact toVal_vis _ _
  iapply twp.wp_step _ hne $$ HΨ
  iapply twp.wand $$ []
  · have halloc := twpM_alloc (hlc := hlc) (GF := GF) a (fun r => r.loc ↦ Codec.encode a)
    unfold twpM at halloc
    iapply halloc
    iintro %r Hr; iexact Hr
  iintro %v ⟨%r, %hv, Hr⟩ HΨ
  imodintro
  iexists r; isplitr; · ipureintro; exact hv
  iapply HΨ $$ Hr

theorem twpM_read {α : Type 0} [Codec α] (r : Ref α) (dq : DFrac) (a : α) (Ψ : α → IProp GF) :
    (r.loc ↦{dq} Codec.encode a) ∗ ((r.loc ↦{dq} Codec.encode a) -∗ Ψ a) ⊢
      twpM (readM r) Ψ := by
  unfold twpM readM liftVal
  rw [itree_bind_assoc]
  iintro ⟨Hr, HΨ⟩
  iapply twp_bind_expr
  iapply twp_read r.loc dq (Codec.encode a)
  iframe Hr
  iintro Hr
  rw [Codec.decode_encode, itree_ret_bind]
  iapply twp_value_eq
  iexists a
  isplitr; · ipureintro; rfl
  iapply HΨ $$ Hr

theorem wpM_read {α : Type 0} [Codec α] (r : Ref α) (dq : DFrac) (a : α) (Ψ : α → IProp GF) :
    (r.loc ↦{dq} Codec.encode a) ∗ (▷ ((r.loc ↦{dq} Codec.encode a) -∗ Ψ a)) ⊢
      wpM (readM r) Ψ := by
  unfold wpM readM liftVal
  rw [itree_bind_assoc]
  iintro ⟨Hr, HΨ⟩
  iapply wp_bind_expr
  iapply wp_read_step r.loc dq (Codec.encode a)
  iframe Hr
  iintro !> Hr
  rw [Codec.decode_encode, itree_ret_bind]
  iapply wp_value'
  iexists a
  isplitr; · ipureintro; rfl
  iapply HΨ $$ Hr

theorem twpM_write {α : Type 0} [Codec α] (r : Ref α) (a0 a : α) (Ψ : Unit → IProp GF) :
    (r.loc ↦ Codec.encode a0) ∗ ((r.loc ↦ Codec.encode a) -∗ Ψ ()) ⊢
      twpM (writeM r a) Ψ := by
  unfold twpM writeM liftVal
  rw [itree_bind_assoc]
  iintro ⟨Hr, HΨ⟩
  iapply twp_bind_expr
  iapply twp_write r.loc (Codec.encode a0) (Codec.encode a)
  iframe Hr
  iintro Hr
  rw [itree_ret_bind]
  iapply twp_value_eq
  iexists ()
  isplitr; · ipureintro; rfl
  iapply HΨ $$ Hr

theorem wpM_write {α : Type 0} [Codec α] (r : Ref α) (a0 a : α) (Ψ : Unit → IProp GF) :
    (r.loc ↦ Codec.encode a0) ∗ (▷ ((r.loc ↦ Codec.encode a) -∗ Ψ ())) ⊢
      wpM (writeM r a) Ψ := by
  unfold wpM writeM liftVal
  rw [itree_bind_assoc]
  iintro ⟨Hr, HΨ⟩
  iapply wp_bind_expr
  iapply wp_write_step r.loc (Codec.encode a0) (Codec.encode a)
  iframe Hr
  iintro !> Hr
  rw [itree_ret_bind]
  iapply wp_value'
  iexists ()
  isplitr; · ipureintro; rfl
  iapply HΨ $$ Hr

theorem twpM_choose {α : Type 0} [Codec α] (P : α → Prop) (Ψ : α → IProp GF) :
    ⌜∃ a : α, P a⌝ ∗ (∀ a : α, ⌜P a⌝ -∗ Ψ a) ⊢
      twpM (chooseM α P) Ψ := by
  unfold twpM chooseM liftVal
  rw [itree_bind_assoc]
  iintro ⟨%⟨a0, ha0⟩, HΨ⟩
  iapply twp_bind_expr
  iapply twp_choose (fun v => ∃ a : α, v = Codec.encode a ∧ P a)
  isplitr
  · ipureintro; exact ⟨Codec.encode a0, a0, rfl, ha0⟩
  iintro %v %⟨a, hv, ha⟩
  subst hv
  rw [Codec.decode_encode, itree_ret_bind]
  iapply twp_value_eq
  iexists a
  isplitr; · ipureintro; rfl
  iapply HΨ $$ %a %ha

theorem wpM_choose {α : Type 0} [Codec α] (P : α → Prop) (Ψ : α → IProp GF) :
    ⌜∃ a : α, P a⌝ ∗ (▷ ∀ a : α, ⌜P a⌝ -∗ Ψ a) ⊢
      wpM (chooseM α P) Ψ := by
  unfold wpM chooseM liftVal
  rw [itree_bind_assoc]
  iintro ⟨%⟨a0, ha0⟩, HΨ⟩
  iapply wp_bind_expr
  iapply wp_choose (fun v => ∃ a : α, v = Codec.encode a ∧ P a)
  isplitr
  · ipureintro; exact ⟨Codec.encode a0, a0, rfl, ha0⟩
  iintro !> %v %⟨a, hv, ha⟩
  subst hv
  rw [Codec.decode_encode, itree_ret_bind]
  iapply wp_value'
  iexists a
  isplitr; · ipureintro; rfl
  iapply HΨ $$ %a %ha

/-! ## 5. Generic array representation predicate `arrPtsToFrac` / `arrPtsTo` + ProofMode instances -/

/-- Fractional representation predicate for a heap-allocated `List α` array. -/
def arrPtsToFrac {α : Type 0} [Codec α] (r : Ref (List α)) (dq : DFrac) (xs : List α) : IProp GF :=
  r.loc ↦{dq} Codec.encode xs

/-- Exclusive representation predicate for a heap-allocated `List α` array. -/
abbrev arrPtsTo {α : Type 0} [Codec α] (r : Ref (List α)) (xs : List α) : IProp GF :=
  arrPtsToFrac r (.own 1) xs

instance instArrPtsToFracTimeless {α : Type 0} [Codec α] (r : Ref (List α)) (dq : DFrac) (xs : List α) :
    Timeless (arrPtsToFrac (hlc := hlc) (GF := GF) r dq xs) := by
  unfold arrPtsToFrac; infer_instance

instance instArrPtsToFracPersistent {α : Type 0} [Codec α] (r : Ref (List α)) (xs : List α) :
    Persistent (arrPtsToFrac (hlc := hlc) (GF := GF) r .discard xs) := by
  unfold arrPtsToFrac; infer_instance

instance instArrPtsToFracFractional {α : Type 0} [Codec α] (r : Ref (List α)) (xs : List α) :
    Fractional (fun q => arrPtsToFrac (hlc := hlc) (GF := GF) r (.own q) xs) := by
  unfold arrPtsToFrac; infer_instance

instance instArrPtsToFracAsFractional {α : Type 0} [Codec α] (r : Ref (List α)) (q : Qp) (xs : List α) :
    AsFractional (PROP := IProp GF) (arrPtsToFrac r (.own q) xs)
      ioΦ (fun q => arrPtsToFrac r (.own q) xs) ioq q := by
  unfold arrPtsToFrac; infer_instance

instance instArrPtsToFracCombineSepGives {α : Type 0} [Codec α]
    (r : Ref (List α)) (dq1 dq2 : DFrac) (xs1 xs2 : List α) :
    CombineSepGives (PROP := IProp GF)
      (arrPtsToFrac r dq1 xs1) (arrPtsToFrac r dq2 xs2)
      iprop(⌜✓ (dq1 • dq2) ∧ xs1 = xs2⌝) where
  combine_sep_gives := by
    unfold arrPtsToFrac
    iintro ⟨H1, H2⟩
    icombine H1 H2 gives %⟨hvalid, heq⟩
    ipureintro
    exact ⟨hvalid, Codec.encode_inj heq⟩

instance instArrPtsToFracCombineSepAs {α : Type 0} [Codec α]
    (r : Ref (List α)) (dq1 dq2 : DFrac) (xs : List α) :
    CombineSepAs (PROP := IProp GF)
      (arrPtsToFrac r dq1 xs) (arrPtsToFrac r dq2 xs)
      (arrPtsToFrac r (dq1 • dq2) xs) where
  combine_sep_as := by
    unfold arrPtsToFrac
    iintro ⟨H1, H2⟩
    icombine H1 H2 as H
    iexact H

theorem twpM_arrRead {α : Type 0} [Codec α] (r : Ref (List α)) (dq : DFrac) (xs : List α)
    (Ψ : List α → IProp GF) :
    arrPtsToFrac r dq xs ∗ (arrPtsToFrac r dq xs -∗ Ψ xs) ⊢ twpM (readM r) Ψ :=
  twpM_read r dq xs Ψ

theorem wpM_arrRead {α : Type 0} [Codec α] (r : Ref (List α)) (dq : DFrac) (xs : List α)
    (Ψ : List α → IProp GF) :
    arrPtsToFrac r dq xs ∗ (▷ (arrPtsToFrac r dq xs -∗ Ψ xs)) ⊢ wpM (readM r) Ψ :=
  wpM_read r dq xs Ψ

theorem twpM_arrWrite {α : Type 0} [Codec α] (r : Ref (List α)) (xs0 xs : List α)
    (Ψ : Unit → IProp GF) :
    arrPtsTo r xs0 ∗ (arrPtsTo r xs -∗ Ψ ()) ⊢ twpM (writeM r xs) Ψ :=
  twpM_write r xs0 xs Ψ

theorem wpM_arrWrite {α : Type 0} [Codec α] (r : Ref (List α)) (xs0 xs : List α)
    (Ψ : Unit → IProp GF) :
    arrPtsTo r xs0 ∗ (▷ (arrPtsTo r xs -∗ Ψ ())) ⊢ wpM (writeM r xs) Ψ :=
  wpM_write r xs0 xs Ψ

end StepRules

/-! ## 6. `pion_bind` and `pion_step` tactics -/

/-- Opaque marker preventing `iframe` inside `pion_step` from greedily framing
    unrelated hypotheses into the continuation / `WP` postcondition. -/
def holdCont {GF : BundledGFunctors} (P : IProp GF) : IProp GF := P

theorem sep_holdCont {GF : BundledGFunctors} {P Q : IProp GF} :
    (P ∗ holdCont Q : IProp GF) ⊢ P ∗ Q := by
  unfold holdCont; iintro H; iexact H

/-- Focus the head expression of a `twpM`, `wpM`, `TWP`, or `WP` bind without
    manually specifying an evaluation context `K`. Re-associates left-nested
    binds automatically. -/
macro "pion_bind" : tactic => `(tactic| (
  try isimp only [pionM_bind_assoc, itree_bind_assoc]
  first
    | iapply twpM_bind
    | iapply wpM_bind
    | iapply twp_bind_expr
    | iapply wp_bind_expr
))

/-- Frame only the left (resource) premise of a `P ∗ Q` rule without framing
    into the continuation `Q`. -/
macro "pion_frame_res" : tactic => `(tactic| (
  iapply sep_holdCont; try iframe; unfold holdCont
))

/-- Execute one symbolic step of a `PionM` or `Expr` program inside Iris ProofMode.
    Handles pure reductions, return values, and primitive heap operations (`allocM`,
    `readM`, `writeM`, `allocE`, `readE`, `writeE`, `atomicReadE`, `atomicWriteE`,
    `checkRetE`) both directly and at the head of a bind, framing points-to resources
    automatically when present in the spatial context. -/
macro "pion_step" : tactic => `(tactic| (
  try isimp only [itree_ret_bind, pionM_pure_bind, ofVal_bind, pionM_bind_assoc, itree_bind_assoc]
  first
    | iapply twpM_ret
    | iapply wpM_ret
    | iapply twp_value_eq
    | iapply wp_value'
    | (iapply twpM_arrRead; pion_frame_res)
    | (iapply twpM_read; pion_frame_res)
    | (iapply twpM_arrWrite; pion_frame_res)
    | (iapply twpM_write; pion_frame_res)
    | iapply twpM_alloc
    | (iapply twpM_choose; pion_frame_res)
    | (iapply wpM_arrRead; pion_frame_res)
    | (iapply wpM_read; pion_frame_res)
    | (iapply wpM_arrWrite; pion_frame_res)
    | (iapply wpM_write; pion_frame_res)
    | iapply wpM_alloc
    | (iapply wpM_choose; pion_frame_res)
    | (iapply twp_alloc)
    | (iapply wp_alloc)
    | (iapply twp_choose; pion_frame_res)
    | (iapply wp_choose; pion_frame_res)
    | (iapply twp_read; pion_frame_res)
    | (iapply wp_read_step; pion_frame_res)
    | (iapply twp_write; pion_frame_res)
    | (iapply wp_write_step; pion_frame_res)
    | (iapply twp_atomicRead; pion_frame_res)
    | (iapply wp_atomicRead_step; pion_frame_res)
    | (iapply twp_atomicWrite; pion_frame_res)
    | (iapply wp_atomicWrite_step; pion_frame_res)
    | (iapply twp_checkRet; pion_frame_res)
    | (iapply wp_checkRet; pion_frame_res)
    | (iapply twpM_bind; first
        | (iapply twpM_arrRead; pion_frame_res)
        | (iapply twpM_read; pion_frame_res)
        | (iapply twpM_arrWrite; pion_frame_res)
        | (iapply twpM_write; pion_frame_res)
        | iapply twpM_alloc
        | (iapply twpM_choose; pion_frame_res))
    | (iapply wpM_bind; first
        | (iapply wpM_arrRead; pion_frame_res)
        | (iapply wpM_read; pion_frame_res)
        | (iapply wpM_arrWrite; pion_frame_res)
        | (iapply wpM_write; pion_frame_res)
        | iapply wpM_alloc
        | (iapply wpM_choose; pion_frame_res))
    | (iapply twp_bind_expr; first
        | iapply twp_alloc
        | (iapply twp_choose; pion_frame_res)
        | (iapply twp_read; pion_frame_res)
        | (iapply twp_write; pion_frame_res)
        | (iapply twp_atomicRead; pion_frame_res)
        | (iapply twp_atomicWrite; pion_frame_res)
        | (iapply twp_checkRet; pion_frame_res))
    | (iapply wp_bind_expr; first
        | iapply wp_alloc
        | (iapply wp_choose; pion_frame_res)
        | (iapply wp_read_step; pion_frame_res)
        | (iapply wp_write_step; pion_frame_res)
        | (iapply wp_atomicRead_step; pion_frame_res)
        | (iapply wp_atomicWrite_step; pion_frame_res)
        | (iapply wp_checkRet; pion_frame_res))
))

end PionLean.Sem
