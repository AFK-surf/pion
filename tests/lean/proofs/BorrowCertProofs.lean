/-
Soundness of the extracted borrow-interval checker kernel
(`compiler/src/core/borrow_cert_core.pion`, Lean module `BorrowCertCore`).

Main results:
- `borrow_cert_approves_sound`: `borrow_cert_approves q = ok true → BorrowSafe q`.
- `borrow_cert_approves_use_valid`: under the same hypothesis, every runtime use point of the
  borrow and of every unretained alias derived from it lies inside `[start_idx, end_excl)`,
  the ownership root is alive there, and no step up to that point touches anything the borrow
  depends on.

`BorrowSafe` is stated over a resource model defined below and never mentions
`borrow_cert_check*`: each effect has a footprint (`Footprint`, the runtime entities it may
move, release or overwrite), each borrow has dependencies (`Deps`, the entities it reads
through), and a summary id `≤ 0` stands for an unknown entity (`Denotes`). The match on
wildcard ids the checker performs (`borrow_cert_id_matches`) is proved to be exactly "the two
summaries may denote a common entity" (`denotes_overlap_iff`), not assumed. Slot movement and
object release are different footprints: `SlotMove` reaches only buffer slots, `ObjRelease`
reaches element objects and their slots, so an `ArrElemObj` borrow survives any `SlotMove`
while an `ArrSlotPtr` borrow does not (`arr_elem_obj_survives_slot_move`,
`arr_slot_ptr_clobbered_by_slot_move`, `arr_elem_obj_clobbered_by_obj_release`).

Trusted boundary (external assumptions; not proved here):
1. Projection: `q` faithfully describes the block (`stmts_len`, `has_tail`, `limit_excl`), the
   creation point `borrow_idx`, the ownership root (`root`, including the exclusive end of a
   local root's liveness) and the borrow kind with its element type.
2. Effect upper bound: the `effects`, `borrow_rebind`, `borrow_mut_use` and `root_early_drop`
   of the step at point `p` cover everything statement `p` may do at runtime (`Unknown` when it
   cannot be bounded), and a map mutation (`MapMut`) never reaches array slots, element objects,
   struct fields or roots.
3. Uses and aliases: every runtime use of the borrowed binding is at a point `≤ actual_last_use`
   (`-1`: none), every unretained alias derived at a step is used only up to that step's
   `alias_last_use`, retained escapes (`RetainedEscape`) hold their own reference count, and
   `watched_fields` / `watched_roots` list every field and root the borrow reads through.
Nothing here is a statement about the whole compiler or the whole heap.
-/
import Models.BorrowCertCore
import PionProofs.Common
open Aeneas Aeneas.Std Result Pion

set_option maxRecDepth 100000
set_option maxHeartbeats 4000000

namespace PionProofs.BorrowCertP

open borrow_cert_core

/-! ## Result, loop, array and scalar helpers -/

private theorem bind_eq_ok {α β : Type} {x : Result α} {f : α → Result β} {r : β}
    (h : Aeneas.Std.bind x f = ok r) : ∃ a, x = ok a ∧ f a = ok r := by
  cases x using Result.cases with
  | ret a => exact ⟨a, rfl, by simpa using h⟩
  | vis e k => simp at h
  | div => simp at h

private theorem ok_inj' {α : Type} {a b : α} (h : (ok a : Result α) = ok b) : a = b :=
  Result.ok_injective h

open Lean.Order in
unseal Result in
private theorem okP_adm {α : Type} (P : α → Prop) :
    admissible (fun m : Result α => ∀ r, m = ok r → P r) := by
  intro c hc hAll r hEq
  exact hAll _ (Aeneas.Data.Coinductive.ITree.csup_ret_mem hc hEq) r rfl

open Lean.Order in
private theorem adm1 {A α : Type} (P : A → α → Prop) :
    admissible (fun f : A → Result α => ∀ x r, f x = ok r → P x r) :=
  admissible_pi _ (fun x => admissible_apply (fun x (m : Result α) => ∀ r, m = ok r → P x r) x
    (okP_adm (P x)))

/-- Partial correctness of `Aeneas.Std.loop` from one step of its body. -/
private theorem loop_ok_rel {α β : Type} (body : α → Result (ControlFlow α β)) (P : α → β → Prop)
    (hb : ∀ x c r, body x = ok c → (match c with | .cont x' => P x' r | .done y => r = y) → P x r) :
    ∀ x r, loop body x = ok r → P x r := by
  apply loop.fixpoint_induct body (motive := fun f => ∀ x r, f x = ok r → P x r)
  · exact adm1 P
  · intro f ih x r h
    obtain ⟨c, hc, h⟩ := bind_eq_ok h
    apply hb x c r hc
    cases c with
    | cont x' => exact ih x' r h
    | done y => exact (ok_inj' h).symm

private theorem arr_len_ok {α : Type} {a : Pion.Array α} {n : Std.I32} (h : a.length = ok n) :
    n.val = a.val.length ∧ a.val.length ≤ 2147483647 := by
  unfold Pion.Array.length lengthOf at h
  split at h
  · rename_i hle
    have heq := ok_inj' h
    subst heq
    exact ⟨by simp, hle⟩
  · simp at h

private theorem arr_get_ok {α : Type} {a : Pion.Array α} {i : Std.I32} {x : α}
    (h : a.get i = ok x) :
    0 ≤ i.val ∧ ∃ hi : i.val.toNat < a.val.length, a.val[i.val.toNat] = x := by
  unfold Pion.Array.get listGet at h
  split at h
  · rename_i hb
    simp only [inBounds] at hb
    rw [← ok_inj' h]
    exact ⟨hb.1, by omega, rfl⟩
  · simp at h

private theorem arr_get_some {α : Type} {a : Pion.Array α} {i : Std.I32} {x : α}
    (h : a.get i = ok x) : 0 ≤ i.val ∧ a.val[i.val.toNat]? = some x := by
  obtain ⟨h0, hi, hx⟩ := arr_get_ok h
  exact ⟨h0, by rw [List.getElem?_eq_getElem hi, hx]⟩

private theorem lt_len_of_some {α : Type} {l : List α} {j : Nat} {x : α} (h : l[j]? = some x) :
    j < l.length :=
  (List.getElem?_eq_some_iff.mp h).1

private theorem drop_cons_of_some {α : Type} {l : List α} {k : Nat} {x : α}
    (h : l[k]? = some x) : l.drop k = x :: l.drop (k + 1) := by
  obtain ⟨hk, hx⟩ := List.getElem?_eq_some_iff.mp h
  rw [List.drop_eq_getElem_cons hk, hx]

private theorem bc_lt_iff (a b : Std.I32) : a < b ↔ a.val < b.val := Iff.rfl
private theorem bc_le_iff (a b : Std.I32) : a ≤ b ↔ a.val ≤ b.val := Iff.rfl
@[simp] private theorem bc_zero_val : (0#i32 : Std.I32).val = 0 := by decide
@[simp] private theorem bc_one_val : (1#i32 : Std.I32).val = 1 := by decide
@[simp] private theorem bc_m1_val : ((-1)#i32 : Std.I32).val = -1 := by decide
@[simp] private theorem bc_big_val : (1073741823#i32 : Std.I32).val = 1073741823 := by decide

private theorem i32_le_max (x : Std.I32) : x.val ≤ 2147483647 := by
  have h := BitVec.toInt_lt (x := x.bv)
  have e : x.bv.toInt = x.val := rfl
  rw [e] at h
  try norm_num at h
  omega

private theorem add1_val (x : Std.I32) (h0 : 0 ≤ x.val) (h : x.val < 2147483647) :
    (Pion.I32.add x 1#i32).val = x.val + 1 := by
  rw [i32_add_val x 1#i32 (by rw [bc_one_val]; omega) (by rw [bc_one_val]; omega), bc_one_val]

/-! ## Derived `==` on the extracted enums -/

private theorem verdict_of_bne_false {v : BorrowCertVerdict} (h : (v != .Approve) = false) :
    v = .Approve := by
  cases v with
  | Approve => rfl
  | Reject a =>
    have e : (BorrowCertVerdict.Reject a != .Approve) = true := rfl
    rw [e] at h
    cases h

private theorem ne_of_bne_true {v : BorrowCertVerdict} (h : (v != .Approve) = true) :
    v ≠ .Approve := by
  rintro rfl
  have e : (BorrowCertVerdict.Approve != .Approve) = false := rfl
  rw [e] at h
  cases h

private theorem bool_false_of_not {b : Bool} (h : ¬ b = true) : b = false := by
  cases b
  · rfl
  · exact absurd rfl h

private theorem verdict_of_beq_true {v : BorrowCertVerdict} (h : (v == .Approve) = true) :
    v = .Approve := by
  cases v with
  | Approve => rfl
  | Reject a =>
    have e : (BorrowCertVerdict.Reject a == .Approve) = false := rfl
    rw [e] at h
    cases h

private theorem coverage_of_bne_false {c : BorrowCertCoverage} (h : (c != .Complete) = false) :
    c = .Complete := by
  cases c with
  | Complete => rfl
  | Incomplete =>
    have e : (BorrowCertCoverage.Incomplete != .Complete) = true := rfl
    rw [e] at h
    cases h

private theorem reject_ne (r : BorrowCertReject) : BorrowCertVerdict.Reject r ≠ .Approve := nofun

/-! ## Resource model (independent of the checker) -/

/-- Total program points of the block: `0 .. stmts_len - 1`, plus `stmts_len` with a tail. -/
def totalPoints (stmts_len : Int) (has_tail : Bool) : Int :=
  if has_tail then stmts_len + 1 else stmts_len

/-- A summary id `id` may denote the concrete runtime entity `t` (entities are numbered from
`1`; an id `≤ 0` is unknown and may denote any of them). -/
def Denotes (id t : Int) : Prop := 0 < t ∧ (id ≤ 0 ∨ id = t)

/-- Runtime entities a borrow can depend on and a statement can disturb. -/
inductive Res where
  /-- The borrowed binding itself (its value and its non-mutable use). -/
  | binding
  /-- The object the ownership root keeps alive. -/
  | owner
  /-- RC element objects stored in arrays whose element type is `ty`. -/
  | elemObj (ty : Int)
  /-- Buffer slots (storage locations) of arrays whose element type is `ty`. -/
  | slot (ty : Int)
  /-- Mutable struct field `f`. -/
  | field (f : Int)
  /-- Local or root binding `r`. -/
  | root (r : Int)
  /-- Map of type `m`. -/
  | map (m : Int)

/-- What a runtime effect may move, release or overwrite. -/
def Footprint : BorrowCertEffect → Res → Prop
  | .Pure, _ => False
  | .Unknown, _ => True
  | .SlotMove e, .slot t => Denotes e.val t
  | .ObjRelease e, .elemObj t => Denotes e.val t
  | .ObjRelease e, .slot t => Denotes e.val t
  | .FieldWrite f, .field t => Denotes f.val t
  | .RootWrite x, .root t => Denotes x.val t
  | .MapMut m, .map t => Denotes m.val t
  | _, _ => False

/-- The roots an ownership root may name. -/
def RootDenotes : BorrowCertRoot → Int → Prop
  | .Immortal, _ => False
  | .OuterOwned r, t => Denotes r.val t
  | .LocalOwned r _, t => Denotes r.val t
  | .Missing, t => 0 < t

/-- What a borrow of kind `kind` with ownership root `root` reads through. An `ArrElemObj`
borrow is a pointer to the element object (not to the slot it was loaded from); an
`ArrSlotPtr` borrow points into the slot and through it to the element. -/
def Deps (kind : BorrowCertKind) (root : BorrowCertRoot) (wf wr : List Std.I32) : Res → Prop
  | .binding => True
  | .owner => True
  | .elemObj t =>
    match kind with
    | .ArrElemObj w => Denotes w.val t
    | .ArrSlotPtr w => Denotes w.val t
    | .FieldOrLocal => False
  | .slot t =>
    match kind with
    | .ArrSlotPtr w => Denotes w.val t
    | _ => False
  | .field t => ∃ f ∈ wf, Denotes f.val t
  | .root t => RootDenotes root t ∨ ∃ w ∈ wr, Denotes w.val t
  | .map _ => False

/-- The dependencies of the borrow described by `q`. -/
abbrev QDeps (q : BorrowCertQuery) : Res → Prop :=
  Deps q.kind q.root q.watched_fields.val q.watched_roots.val

/-- What one statement (its projected step) may disturb. -/
def Clobbers (st : BorrowCertStep) (r : Res) : Prop :=
  (∃ eff ∈ st.effects.val, Footprint eff r) ∨
  (r = .binding ∧ (st.borrow_rebind = true ∨ st.borrow_mut_use = true)) ∨
  (r = .owner ∧ st.root_early_drop = true)

/-- `u` is a runtime use point of the borrow (from just after its creation up to its last
use) or of an unretained alias derived from it (from its creation up to its last use). -/
def UseAt (q : BorrowCertQuery) (u : Int) : Prop :=
  (q.start_idx.val ≤ u ∧ u ≤ q.actual_last_use.val) ∨
  ∃ st ∈ q.steps.val, ∃ c a : Std.I32,
    st.escape = .DerivedAlias c a ∧ st.point.val ≤ u ∧ u ≤ a.val

/-- The ownership root keeps the borrowed object alive at point `u`. -/
def RootAliveAt : BorrowCertRoot → Int → Prop
  | .Immortal, _ => True
  | .OuterOwned r, _ => 0 < r.val
  | .LocalOwned r aliveEnd, u => 0 < r.val ∧ u < aliveEnd.val
  | .Missing, _ => False

/-- Number of unretained aliases a step derives. -/
def aliasCount (st : BorrowCertStep) : Int :=
  match st.escape with
  | .DerivedAlias c _ => c.val
  | _ => 0

def aliasTotal : List BorrowCertStep → Int
  | [] => 0
  | st :: rest => aliasCount st + aliasTotal rest

/-- Safety of the borrow interval `[start_idx, end_excl)` described by `q`. -/
structure BorrowSafe (q : BorrowCertQuery) : Prop where
  /-- The interval starts right after the creation point and stays inside the block. -/
  interval :
    0 ≤ q.borrow_idx.val ∧ q.borrow_idx.val < q.stmts_len.val ∧
    q.start_idx.val = q.borrow_idx.val + 1 ∧ q.start_idx.val ≤ q.end_excl.val ∧
    q.end_excl.val ≤ q.limit_excl.val ∧
    q.limit_excl.val ≤ totalPoints q.stmts_len.val q.has_tail
  /-- Every point of the interval has a complete step. -/
  covered : ∀ p, q.start_idx.val ≤ p → p < q.end_excl.val →
    ∃ st ∈ q.steps.val, st.point.val = p ∧ st.coverage = .Complete
  /-- Every step describes a point of the interval, completely. -/
  steps_in_interval : ∀ st ∈ q.steps.val,
    q.start_idx.val ≤ st.point.val ∧ st.point.val < q.end_excl.val ∧ st.coverage = .Complete
  /-- Every use of the borrow and of its unretained aliases is inside the interval. -/
  uses_covered : ∀ u, UseAt q u → q.start_idx.val ≤ u ∧ u < q.end_excl.val
  /-- The ownership root is alive at every use. -/
  root_alive : ∀ u, UseAt q u → RootAliveAt q.root u
  /-- No step disturbs anything the borrow depends on: no release, slot move, field or root
  write that reaches it, no rebinding or mutable use, no early drop of the root, no unknown
  effect. -/
  no_clobber : ∀ st ∈ q.steps.val, ∀ r, QDeps q r → ¬ Clobbers st r
  /-- No escape into a holder that is not independently retained. -/
  no_unretained_escape : ∀ st ∈ q.steps.val, st.escape ≠ .Unretained
  /-- Every derived alias is counted, and their number stays within the budget. -/
  alias_budget : (∀ st ∈ q.steps.val, 0 ≤ aliasCount st) ∧
    aliasTotal q.steps.val ≤ q.max_sub_borrows.val

/-- Nothing the borrow depends on has been disturbed by a step at or before point `u`. -/
def IntactUpTo (q : BorrowCertQuery) (u : Int) : Prop :=
  ∀ st ∈ q.steps.val, st.point.val ≤ u → ∀ r, QDeps q r → ¬ Clobbers st r

/-! ## Wildcard ids: the checker's match is exactly "may denote a common entity" -/

/-- Wildcard-aware id match, as the checker decides it. -/
def IdMatches (a b : Int) : Prop := a ≤ 0 ∨ b ≤ 0 ∨ a = b

instance (a b : Int) : Decidable (IdMatches a b) := by
  unfold IdMatches; infer_instance

theorem denotes_overlap_iff (a b : Int) : (∃ t, Denotes a t ∧ Denotes b t) ↔ IdMatches a b := by
  unfold Denotes IdMatches
  constructor
  · rintro ⟨t, ⟨_, ha⟩, ⟨_, hb⟩⟩
    omega
  · intro h
    by_cases ha : a ≤ 0
    · by_cases hb : b ≤ 0
      · exact ⟨1, ⟨by omega, Or.inl ha⟩, ⟨by omega, Or.inl hb⟩⟩
      · exact ⟨b, ⟨by omega, Or.inl ha⟩, ⟨by omega, Or.inr rfl⟩⟩
    · by_cases hb : b ≤ 0
      · exact ⟨a, ⟨by omega, Or.inr rfl⟩, ⟨by omega, Or.inl hb⟩⟩
      · have hab : a = b := by omega
        exact ⟨a, ⟨by omega, Or.inr rfl⟩, ⟨by omega, Or.inr hab.symm⟩⟩

/-- Whether a root write to `rid` may reach ownership root `root`, as the checker decides it. -/
def RootMatches (root : BorrowCertRoot) (rid : Int) : Prop :=
  match root with
  | .Immortal => False
  | .Missing => True
  | .OuterOwned oid => IdMatches oid.val rid
  | .LocalOwned oid _ => IdMatches oid.val rid

/-- An effect the checker lets through (per-effect verdict `Approve`), restated over ids. -/
def EffectPass (kind : BorrowCertKind) (root : BorrowCertRoot)
    (wf wr : List Std.I32) (eff : BorrowCertEffect) : Prop :=
  match eff with
  | .Pure => True
  | .MapMut _ => True
  | .Unknown => False
  | .SlotMove eid =>
    match kind with
    | .ArrSlotPtr w => ¬ IdMatches w.val eid.val
    | .ArrElemObj _ => True
    | .FieldOrLocal => True
  | .ObjRelease eid =>
    match kind with
    | .ArrElemObj w => ¬ IdMatches w.val eid.val
    | .ArrSlotPtr w => ¬ IdMatches w.val eid.val
    | .FieldOrLocal => True
  | .FieldWrite fid => ∀ f ∈ wf, ¬ IdMatches f.val fid.val
  | .RootWrite rid => ¬ RootMatches root rid.val ∧ ∀ w ∈ wr, ¬ IdMatches w.val rid.val

/-- An effect the checker lets through touches nothing the borrow depends on. -/
theorem effectPass_disjoint {kind : BorrowCertKind} {root : BorrowCertRoot}
    {wf wr : List Std.I32} {eff : BorrowCertEffect} (hp : EffectPass kind root wf wr eff)
    (r : Res) (hd : Deps kind root wf wr r) : ¬ Footprint eff r := by
  intro hf
  cases eff with
  | Pure => cases r <;> exact hf
  | Unknown => exact hp
  | MapMut m =>
    cases r <;> try exact hf
    exact hd
  | SlotMove e =>
    cases r <;> try exact hf
    rename_i t
    cases kind <;> try exact hd
    rename_i w
    exact hp ((denotes_overlap_iff _ _).mp ⟨t, hd, hf⟩)
  | ObjRelease e =>
    cases r <;> try exact hf
    all_goals
      rename_i t
      cases kind <;> try exact hd
      all_goals
        rename_i w
        exact hp ((denotes_overlap_iff _ _).mp ⟨t, hd, hf⟩)
  | FieldWrite f =>
    cases r <;> try exact hf
    rename_i t
    obtain ⟨x, hx, hxt⟩ := hd
    exact hp x hx ((denotes_overlap_iff _ _).mp ⟨t, hxt, hf⟩)
  | RootWrite x =>
    cases r <;> try exact hf
    rename_i t
    rcases hd with hd | ⟨w, hw, hwt⟩
    · apply hp.1
      cases root with
      | Immortal => exact False.elim hd
      | OuterOwned o => exact (denotes_overlap_iff _ _).mp ⟨t, hd, hf⟩
      | LocalOwned o _ => exact (denotes_overlap_iff _ _).mp ⟨t, hd, hf⟩
      | Missing => trivial
    · exact hp.2 w hw ((denotes_overlap_iff _ _).mp ⟨t, hwt, hf⟩)

/-! ## Slot movement versus object release -/

/-- An element-object borrow depends on no slot, so no `SlotMove` reaches it. -/
theorem arr_elem_obj_survives_slot_move (w e : Std.I32) (root : BorrowCertRoot)
    (wf wr : List Std.I32) (r : Res) (hd : Deps (.ArrElemObj w) root wf wr r) :
    ¬ Footprint (.SlotMove e) r := by
  intro hf
  cases r <;> first | exact hf | exact hd

/-- A slot-pointer borrow is reached by a `SlotMove` of a matching element type. -/
theorem arr_slot_ptr_clobbered_by_slot_move (w e : Std.I32) (root : BorrowCertRoot)
    (wf wr : List Std.I32) (hm : IdMatches w.val e.val) :
    ∃ r, Deps (.ArrSlotPtr w) root wf wr r ∧ Footprint (.SlotMove e) r := by
  obtain ⟨t, ht1, ht2⟩ := (denotes_overlap_iff _ _).mpr hm
  exact ⟨.slot t, ht1, ht2⟩

/-- An element-object borrow is reached by an `ObjRelease` of a matching element type. -/
theorem arr_elem_obj_clobbered_by_obj_release (w e : Std.I32) (root : BorrowCertRoot)
    (wf wr : List Std.I32) (hm : IdMatches w.val e.val) :
    ∃ r, Deps (.ArrElemObj w) root wf wr r ∧ Footprint (.ObjRelease e) r := by
  obtain ⟨t, ht1, ht2⟩ := (denotes_overlap_iff _ _).mpr hm
  exact ⟨.elemObj t, ht1, ht2⟩

/-! ## The id helpers -/

theorem borrow_cert_id_matches_spec (a b : Std.I32) :
    borrow_cert_id_matches a b = ok (decide (IdMatches a.val b.val)) := by
  unfold borrow_cert_id_matches
  apply congrArg ok
  rw [Bool.eq_iff_iff]
  simp only [Bool.or_eq_true, decide_eq_true_eq, IdMatches, bc_le_iff, bc_zero_val, beq_iff_eq]
  constructor
  · rintro ((h | h) | h)
    · exact Or.inl h
    · exact Or.inr (Or.inl h)
    · exact Or.inr (Or.inr (congrArg _ h))
  · rintro (h | h | h)
    · exact Or.inl (Or.inl h)
    · exact Or.inl (Or.inr h)
    · exact Or.inr (i32_ext h)

theorem borrow_cert_list_matches_false_spec {watched : Pion.Array Std.I32} {id : Std.I32}
    (h : borrow_cert_list_matches watched id = ok false) :
    ∀ w ∈ watched.val, ¬ IdMatches w.val id.val := by
  unfold borrow_cert_list_matches at h
  obtain ⟨n, hn, h⟩ := bind_eq_ok h
  obtain ⟨hn_val, hn_le⟩ := arr_len_ok hn
  obtain ⟨s, hs, h⟩ := bind_eq_ok h
  have hloop : ∀ (i : Std.I32) (res : Sum Bool Std.I32),
      borrow_cert_list_matches_loop0 n watched id i = ok res →
      0 ≤ i.val → i.val ≤ n.val →
      match res with
      | .inl b => b = true
      | .inr _ => ∀ j w, watched.val[j]? = some w → i.val.toNat ≤ j →
          ¬ IdMatches w.val id.val := by
    intro i res hres
    refine loop_ok_rel (fun i => borrow_cert_list_matches_loop0.body n watched id i)
      (fun i res => 0 ≤ i.val → i.val ≤ n.val →
        match res with
        | .inl b => b = true
        | .inr _ => ∀ j w, watched.val[j]? = some w → i.val.toNat ≤ j →
            ¬ IdMatches w.val id.val) ?_ i res hres
    intro x c r hbody ih hx0 hxn
    unfold borrow_cert_list_matches_loop0.body at hbody
    by_cases hlt : x < n
    · rw [ite_eq_left hlt] at hbody
      have hlt' : x.val < n.val := hlt
      obtain ⟨e, he, hbody⟩ := bind_eq_ok hbody
      obtain ⟨_, he⟩ := arr_get_some he
      obtain ⟨m, hm, hbody⟩ := bind_eq_ok hbody
      rw [borrow_cert_id_matches_spec] at hm
      have hm' := ok_inj' hm
      cases m
      · rw [ite_eq_right Bool.false_ne_true] at hbody
        cases ok_inj' hbody
        have hx1 := add1_val x hx0 (by omega)
        have ih' := ih (by omega) (by omega)
        cases r with
        | inl b => exact ih'
        | inr _ =>
          intro j w hj hjx
          by_cases hjeq : j = x.val.toNat
          · subst hjeq
            rw [he] at hj
            cases hj
            exact of_decide_eq_false hm'
          · exact ih' j w hj (by omega)
      · rw [ite_eq_left rfl] at hbody
        cases ok_inj' hbody
        simp only at ih
        subst ih
        rfl
    · rw [ite_eq_right hlt] at hbody
      cases ok_inj' hbody
      simp only at ih
      subst ih
      intro j w hj hjx
      have hj' := lt_len_of_some hj
      have : ¬ x.val < n.val := hlt
      omega
  have hall := hloop 0#i32 s hs (by simp) (by simp; omega)
  cases s with
  | inl b =>
    simp only at h
    have hb := ok_inj' h
    subst hb
    cases hall
  | inr _ =>
    intro w hw
    obtain ⟨j, hj⟩ := List.mem_iff_getElem?.mp hw
    exact hall j w hj (by simp)

theorem borrow_cert_root_matches_false_spec {root : BorrowCertRoot} {rid : Std.I32}
    (h : borrow_cert_root_matches root rid = ok false) :
    ¬ RootMatches root rid.val := by
  unfold borrow_cert_root_matches at h
  cases root with
  | Immortal => simp [RootMatches]
  | Missing =>
    have := ok_inj' h
    cases this
  | OuterOwned oid =>
    obtain ⟨m, hm, h⟩ := bind_eq_ok h
    rw [borrow_cert_id_matches_spec] at hm
    have hm_eq := ok_inj' hm
    have hres := ok_inj' h
    rw [← hm_eq] at hres
    simpa [RootMatches] using hres
  | LocalOwned oid alive =>
    obtain ⟨m, hm, h⟩ := bind_eq_ok h
    rw [borrow_cert_id_matches_spec] at hm
    have hm_eq := ok_inj' hm
    have hres := ok_inj' h
    rw [← hm_eq] at hres
    simpa [RootMatches] using hres

theorem borrow_cert_check_effect_approve_spec {kind : BorrowCertKind} {root : BorrowCertRoot}
    {wf wr : Pion.Array Std.I32} {eff : BorrowCertEffect}
    (h : borrow_cert_check_effect kind root wf wr eff = ok .Approve) :
    EffectPass kind root wf.val wr.val eff := by
  unfold borrow_cert_check_effect at h
  cases eff with
  | Pure => trivial
  | MapMut _ => trivial
  | Unknown =>
    have := ok_inj' h
    cases this
  | SlotMove eid =>
    cases kind with
    | ArrElemObj _ => trivial
    | FieldOrLocal => trivial
    | ArrSlotPtr w =>
      obtain ⟨m, hm, h⟩ := bind_eq_ok h
      rw [borrow_cert_id_matches_spec] at hm
      have hm_eq := ok_inj' hm
      have hres := ok_inj' h
      by_cases hmatch : IdMatches w.val eid.val
      · have hmtrue : m = true := by rw [← hm_eq]; simp [hmatch]
        rw [hmtrue] at hres
        cases hres
      · exact hmatch
  | ObjRelease eid =>
    cases kind with
    | FieldOrLocal => trivial
    | ArrElemObj w =>
      obtain ⟨m, hm, h⟩ := bind_eq_ok h
      rw [borrow_cert_id_matches_spec] at hm
      have hm_eq := ok_inj' hm
      have hres := ok_inj' h
      by_cases hmatch : IdMatches w.val eid.val
      · have hmtrue : m = true := by rw [← hm_eq]; simp [hmatch]
        rw [hmtrue] at hres
        cases hres
      · exact hmatch
    | ArrSlotPtr w =>
      obtain ⟨m, hm, h⟩ := bind_eq_ok h
      rw [borrow_cert_id_matches_spec] at hm
      have hm_eq := ok_inj' hm
      have hres := ok_inj' h
      by_cases hmatch : IdMatches w.val eid.val
      · have hmtrue : m = true := by rw [← hm_eq]; simp [hmatch]
        rw [hmtrue] at hres
        cases hres
      · exact hmatch
  | FieldWrite fid =>
    obtain ⟨m, hm, h⟩ := bind_eq_ok h
    have hres := ok_inj' h
    cases m with
    | true => cases hres
    | false => exact borrow_cert_list_matches_false_spec hm
  | RootWrite rid =>
    obtain ⟨m1, hm1, h⟩ := bind_eq_ok h
    cases m1 with
    | true =>
      have hres := ok_inj' h
      cases hres
    | false =>
      obtain ⟨m2, hm2, h⟩ := bind_eq_ok h
      have hres := ok_inj' h
      cases m2 with
      | true => cases hres
      | false =>
        exact ⟨borrow_cert_root_matches_false_spec hm1,
               borrow_cert_list_matches_false_spec hm2⟩


/-! ## `borrow_cert_check_bounds` and `borrow_cert_check_root` -/

/-- What `borrow_cert_check_bounds` establishes when it approves. -/
private structure BoundsFacts (q : BorrowCertQuery) : Prop where
  stmts_pos : 0 < q.stmts_len.val
  stmts_bound : q.stmts_len.val < 1073741823
  limit_pos : 0 < q.limit_excl.val
  limit_le_total : q.limit_excl.val ≤ totalPoints q.stmts_len.val q.has_tail
  borrow_nonneg : 0 ≤ q.borrow_idx.val
  borrow_lt_stmts : q.borrow_idx.val < q.stmts_len.val
  borrow_lt_limit : q.borrow_idx.val < q.limit_excl.val
  start_eq : q.start_idx.val = q.borrow_idx.val + 1
  start_le_end : q.start_idx.val ≤ q.end_excl.val
  end_le_limit : q.end_excl.val ≤ q.limit_excl.val
  max_sub_nonneg : 0 ≤ q.max_sub_borrows.val
  last_use_ge : -1 ≤ q.actual_last_use.val
  last_use_covered : 0 ≤ q.actual_last_use.val →
    q.start_idx.val ≤ q.actual_last_use.val ∧ q.actual_last_use.val < q.end_excl.val
  steps_len : (q.steps.val.length : Int) = q.end_excl.val - q.start_idx.val

private theorem total_val {q : BorrowCertQuery} (h0 : 0 < q.stmts_len.val)
    (h1 : q.stmts_len.val < 1073741823) :
    (if q.has_tail = true then Pion.I32.add q.stmts_len 1#i32 else q.stmts_len).val =
      totalPoints q.stmts_len.val q.has_tail := by
  cases ht : q.has_tail
  · simp [totalPoints]
  · simp only [totalPoints, ite_true]
    exact add1_val _ (by omega) (by omega)

private theorem bounds_spec {q : BorrowCertQuery}
    (h : borrow_cert_check_bounds q = ok .Approve) : BoundsFacts q := by
  unfold borrow_cert_check_bounds at h
  simp only [Bool.or_eq_true, decide_eq_true_eq, bc_le_iff, bc_lt_iff, ge_iff_le, gt_iff_lt,
    bc_zero_val, bc_big_val, bc_m1_val] at h
  by_cases c1 : q.stmts_len.val ≤ 0 ∨ 1073741823 ≤ q.stmts_len.val
  · rw [ite_eq_left c1] at h; cases ok_inj' h
  rw [ite_eq_right c1] at h
  have hs0 : 0 < q.stmts_len.val := by omega
  have hs1 : q.stmts_len.val < 1073741823 := by omega
  rw [total_val hs0 hs1] at h
  have htot : totalPoints q.stmts_len.val q.has_tail ≤ 1073741823 := by
    unfold totalPoints; split <;> omega
  have htot0 : q.stmts_len.val ≤ totalPoints q.stmts_len.val q.has_tail := by
    unfold totalPoints; split <;> omega
  by_cases c2 : q.limit_excl.val ≤ 0 ∨ totalPoints q.stmts_len.val q.has_tail < q.limit_excl.val
  · rw [ite_eq_left c2] at h; cases ok_inj' h
  rw [ite_eq_right c2] at h
  by_cases c3 : (q.borrow_idx.val < 0 ∨ q.stmts_len.val ≤ q.borrow_idx.val) ∨
      q.limit_excl.val ≤ q.borrow_idx.val
  · rw [ite_eq_left c3] at h; cases ok_inj' h
  rw [ite_eq_right c3] at h
  by_cases c4 : q.start_idx ≠ Pion.I32.add q.borrow_idx 1#i32
  · rw [ite_eq_left c4] at h; cases ok_inj' h
  rw [ite_eq_right c4] at h
  have hstart : q.start_idx.val = q.borrow_idx.val + 1 := by
    rw [Classical.not_not.mp c4]
    exact add1_val _ (by omega) (by omega)
  by_cases c5 : q.end_excl.val < q.start_idx.val ∨ q.limit_excl.val < q.end_excl.val
  · rw [ite_eq_left c5] at h; cases ok_inj' h
  rw [ite_eq_right c5] at h
  by_cases c6 : ((q.max_sub_borrows.val < 0 ∨ q.max_steps.val < 0) ∨
      q.max_effs_per_step.val < 0) ∨ q.max_watched.val < 0
  · rw [ite_eq_left c6] at h; cases ok_inj' h
  rw [ite_eq_right c6] at h
  by_cases c7 : q.watched_fields_overflow = true ∨ q.watched_roots_overflow = true
  · rw [ite_eq_left c7] at h; cases ok_inj' h
  rw [ite_eq_right c7] at h
  obtain ⟨t, _, h⟩ := bind_eq_ok h
  obtain ⟨t2, _, h⟩ := bind_eq_ok h
  cases t2
  · rw [ite_eq_right Bool.false_ne_true] at h
    by_cases c9 : q.actual_last_use.val < -1 ∨
        totalPoints q.stmts_len.val q.has_tail ≤ q.actual_last_use.val
    · rw [ite_eq_left c9] at h; cases ok_inj' h
    rw [ite_eq_right c9] at h
    obtain ⟨s, hs, h⟩ := bind_eq_ok h
    have hlu : 0 ≤ q.actual_last_use.val →
        q.start_idx.val ≤ q.actual_last_use.val ∧ q.actual_last_use.val < q.end_excl.val := by
      intro h0
      rw [ite_eq_left h0] at hs
      by_cases c10 : q.actual_last_use.val < q.start_idx.val ∨
          q.end_excl.val ≤ q.actual_last_use.val
      · rw [ite_eq_left c10] at hs
        cases ok_inj' hs
        simp only at h
        cases ok_inj' h
      · omega
    rcases s with v | ⟨⟩
    · simp only at h
      cases ok_inj' h
      by_cases h0 : 0 ≤ q.actual_last_use.val
      · rw [ite_eq_left h0] at hs
        by_cases c10 : q.actual_last_use.val < q.start_idx.val ∨
            q.end_excl.val ≤ q.actual_last_use.val
        · rw [ite_eq_left c10] at hs; cases ok_inj' hs
        · rw [ite_eq_right c10] at hs; cases ok_inj' hs
      · rw [ite_eq_right h0] at hs; cases ok_inj' hs
    simp only at h
    have hspan : (Pion.I32.sub q.end_excl q.start_idx).val = q.end_excl.val - q.start_idx.val :=
      i32_sub_val _ _ (by omega) (by omega)
    obtain ⟨t4, _, h⟩ := bind_eq_ok h
    cases t4
    · rw [ite_eq_right Bool.false_ne_true] at h
      obtain ⟨t5, ht5, h⟩ := bind_eq_ok h
      obtain ⟨ht5v, _⟩ := arr_len_ok ht5
      by_cases c11 : t5 ≠ Pion.I32.sub q.end_excl q.start_idx
      · rw [ite_eq_left c11] at h; cases ok_inj' h
      have hlen : (q.steps.val.length : Int) = q.end_excl.val - q.start_idx.val := by
        rw [← ht5v, Classical.not_not.mp c11, hspan]
      exact ⟨hs0, hs1, by omega, by omega, by omega, by omega, by omega, hstart, by omega,
        by omega, by omega, by omega, hlu, hlen⟩
    · rw [ite_eq_left rfl] at h; cases ok_inj' h
  · rw [ite_eq_left rfl] at h; cases ok_inj' h

private theorem root_spec {q : BorrowCertQuery} (h : borrow_cert_check_root q = ok .Approve) :
    ∀ u, u < q.end_excl.val → RootAliveAt q.root u := by
  intro u hu
  unfold borrow_cert_check_root at h
  cases hr : q.root with
  | Immortal => trivial
  | Missing =>
    rw [hr] at h
    cases ok_inj' h
  | OuterOwned rid =>
    rw [hr] at h
    have h' := ok_inj' h
    by_cases c : rid > 0#i32
    · have : (0#i32 : Std.I32).val < rid.val := c
      simp only [bc_zero_val] at this
      exact this
    · rw [ite_eq_right c] at h'
      cases h'
  | LocalOwned rid alive =>
    rw [hr] at h
    have h' := ok_inj' h
    by_cases c1 : rid ≤ 0#i32
    · rw [ite_eq_left c1] at h'
      cases h'
    · rw [ite_eq_right c1] at h'
      by_cases c2 : alive < q.end_excl
      · rw [ite_eq_left c2] at h'
        cases h'
      · have a1 : ¬ rid.val ≤ 0 := by simpa using c1
        have a2 : ¬ alive.val < q.end_excl.val := c2
        exact ⟨by omega, by omega⟩

/-! ## The loops of `borrow_cert_check` -/

/-- What the checker requires of a derived escape at point `pt`. -/
def EscPass (q : BorrowCertQuery) (pt : Int) : BorrowCertEscape → Prop
  | .NoEscape => True
  | .RetainedEscape => True
  | .Unretained => False
  | .DerivedAlias c a =>
    0 < c.val ∧ -1 ≤ a.val ∧ a.val < totalPoints q.stmts_len.val q.has_tail ∧
    (0 ≤ a.val → pt ≤ a.val ∧ a.val < q.end_excl.val)

/-- What the checker's outer loop establishes about step `j`. -/
private structure StepPass (q : BorrowCertQuery) (j : Nat) (st : BorrowCertStep) : Prop where
  point : st.point.val = q.start_idx.val + j
  complete : st.coverage = .Complete
  no_drop : st.root_early_drop = false
  no_rebind : st.borrow_rebind = false
  no_mut : st.borrow_mut_use = false
  escape : EscPass q (q.start_idx.val + j) st.escape
  effs : ∀ eff ∈ st.effects.val,
    EffectPass q.kind q.root q.watched_fields.val q.watched_roots.val eff

private theorem loop1_spec {q : BorrowCertQuery} {en k : Std.I32} {st : BorrowCertStep}
    (hk : q.steps.val[k.val.toNat]? = some st) (hen : en.val = st.effects.val.length) :
    ∀ ei res, borrow_cert_check_loop1 en q k ei = ok res → 0 ≤ ei.val → ei.val ≤ en.val →
      match res with
      | .inl v => v ≠ .Approve
      | .inr _ => ∀ j eff, st.effects.val[j]? = some eff → ei.val.toNat ≤ j →
          EffectPass q.kind q.root q.watched_fields.val q.watched_roots.val eff := by
  intro ei res hres
  refine loop_ok_rel (fun ei => borrow_cert_check_loop1.body en q k ei)
    (fun ei res => 0 ≤ ei.val → ei.val ≤ en.val →
      match res with
      | .inl v => v ≠ .Approve
      | .inr _ => ∀ j eff, st.effects.val[j]? = some eff → ei.val.toNat ≤ j →
          EffectPass q.kind q.root q.watched_fields.val q.watched_roots.val eff) ?_ ei res hres
  intro x c r hbody ih hx0 hxn
  unfold borrow_cert_check_loop1.body at hbody
  by_cases hlt : x < en
  · rw [ite_eq_left hlt] at hbody
    have hlt' : x.val < en.val := hlt
    obtain ⟨st', hst', hbody⟩ := bind_eq_ok hbody
    obtain ⟨_, hst'⟩ := arr_get_some hst'
    rw [hk] at hst'
    cases hst'
    obtain ⟨eff, heff, hbody⟩ := bind_eq_ok hbody
    obtain ⟨_, heff⟩ := arr_get_some heff
    obtain ⟨ev, hev, hbody⟩ := bind_eq_ok hbody
    by_cases hne : (ev != BorrowCertVerdict.Approve) = true
    · rw [ite_eq_left hne] at hbody
      cases ok_inj' hbody
      simp only at ih
      subst ih
      exact ne_of_bne_true hne
    · rw [ite_eq_right hne] at hbody
      cases ok_inj' hbody
      have hx1 := add1_val x hx0 (by have := i32_le_max en; omega)
      have ih' := ih (by omega) (by omega)
      cases r with
      | inl v => exact ih'
      | inr _ =>
        intro j e hj hjx
        by_cases hjeq : j = x.val.toNat
        · subst hjeq
          rw [heff] at hj
          cases hj
          have hev' := verdict_of_bne_false (bool_false_of_not hne)
          subst hev'
          exact borrow_cert_check_effect_approve_spec hev
        · exact ih' j e hj (by omega)
  · rw [ite_eq_right hlt] at hbody
    cases ok_inj' hbody
    simp only at ih
    subst ih
    intro j e hj hjx
    have hj' := lt_len_of_some hj
    have : ¬ x.val < en.val := hlt
    omega

/-- The outer loop: either it stops with a rejection, or every step from `k` on passes and
the derived aliases stay within the remaining budget. -/
private theorem loop0_spec {q : BorrowCertQuery} {n total_pts : Std.I32} (hb : BoundsFacts q)
    (hn : n.val = q.steps.val.length)
    (htot : total_pts.val = totalPoints q.stmts_len.val q.has_tail) :
    ∀ (x : Std.I32 × Std.I32) res,
      borrow_cert_check_loop0 n q total_pts x.1 x.2 = ok res →
      0 ≤ x.1.val → x.1.val ≤ n.val → 0 ≤ x.2.val → x.2.val ≤ q.max_sub_borrows.val →
      match res with
      | .inl v => v ≠ .Approve
      | .inr _ =>
        (∀ j st, q.steps.val[j]? = some st → x.1.val.toNat ≤ j → StepPass q j st) ∧
        x.2.val + aliasTotal (q.steps.val.drop x.1.val.toNat) ≤ q.max_sub_borrows.val := by
  have htot_le : totalPoints q.stmts_len.val q.has_tail ≤ 1073741823 := by
    have := hb.stmts_bound
    unfold totalPoints; split <;> omega
  have hend : q.end_excl.val ≤ 1073741823 := by
    have := hb.end_le_limit; have := hb.limit_le_total; omega
  have hstart0 : 0 ≤ q.start_idx.val := by have := hb.start_eq; have := hb.borrow_nonneg; omega
  have hmax := i32_le_max q.max_sub_borrows
  intro x res hres
  refine loop_ok_rel (fun x => borrow_cert_check_loop0.body n q total_pts x.1 x.2)
    (fun x res => 0 ≤ x.1.val → x.1.val ≤ n.val → 0 ≤ x.2.val →
      x.2.val ≤ q.max_sub_borrows.val →
      match res with
      | .inl v => v ≠ .Approve
      | .inr _ =>
        (∀ j st, q.steps.val[j]? = some st → x.1.val.toNat ≤ j → StepPass q j st) ∧
        x.2.val + aliasTotal (q.steps.val.drop x.1.val.toNat) ≤ q.max_sub_borrows.val)
    ?_ x res hres
  rintro ⟨k, sb⟩ c r hbody ih hk0 hkn hsb0 hsbm
  try dsimp only at hbody hk0 hkn hsb0 hsbm ⊢
  unfold borrow_cert_check_loop0.body at hbody
  by_cases hlt : k < n
  · rw [ite_eq_left hlt] at hbody
    have hlt' : k.val < n.val := hlt
    have hlen := hb.steps_len
    have hexp : (Pion.I32.add q.start_idx k).val = q.start_idx.val + k.val :=
      i32_add_val _ _ (by omega) (by omega)
    try dsimp only at hbody
    obtain ⟨st, hst, hbody⟩ := bind_eq_ok hbody
    obtain ⟨_, hst⟩ := arr_get_some hst
    by_cases c1 : st.point ≠ Pion.I32.add q.start_idx k
    · rw [ite_eq_left c1] at hbody
      cases ok_inj' hbody
      simp only at ih
      subst ih
      exact reject_ne _
    rw [ite_eq_right c1] at hbody
    have hpt : st.point.val = q.start_idx.val + k.val := by
      rw [Classical.not_not.mp c1, hexp]
    obtain ⟨st4, hst4, hbody⟩ := bind_eq_ok hbody
    obtain ⟨_, hst4⟩ := arr_get_some hst4
    rw [hst] at hst4
    cases hst4
    by_cases c2 : (st.coverage != BorrowCertCoverage.Complete) = true
    · rw [ite_eq_left c2] at hbody
      cases ok_inj' hbody
      simp only at ih
      subst ih
      exact reject_ne _
    rw [ite_eq_right c2] at hbody
    have hcov := coverage_of_bne_false (bool_false_of_not c2)
    obtain ⟨st5, hst5, hbody⟩ := bind_eq_ok hbody
    obtain ⟨_, hst5⟩ := arr_get_some hst5
    rw [hst] at hst5
    cases hst5
    by_cases c3 : st.root_early_drop = true
    · rw [ite_eq_left c3] at hbody
      cases ok_inj' hbody
      simp only at ih
      subst ih
      exact reject_ne _
    rw [ite_eq_right c3] at hbody
    obtain ⟨st6, hst6, hbody⟩ := bind_eq_ok hbody
    obtain ⟨_, hst6⟩ := arr_get_some hst6
    rw [hst] at hst6
    cases hst6
    obtain ⟨t8, ht8, hbody⟩ := bind_eq_ok hbody
    by_cases c4 : t8 = true
    · rw [ite_eq_left c4] at hbody
      cases ok_inj' hbody
      simp only at ih
      subst ih
      exact reject_ne _
    rw [ite_eq_right c4] at hbody
    have hrb : st.borrow_rebind = false ∧ st.borrow_mut_use = false := by
      by_cases c5 : st.borrow_rebind = true
      · rw [ite_eq_left c5] at ht8
        cases ok_inj' ht8
        exact absurd rfl c4
      · rw [ite_eq_right c5] at ht8
        obtain ⟨st7, hst7, ht8⟩ := bind_eq_ok ht8
        obtain ⟨_, hst7⟩ := arr_get_some hst7
        rw [hst] at hst7
        cases hst7
        have hm := ok_inj' ht8
        exact ⟨bool_false_of_not c5, by rw [hm]; exact bool_false_of_not c4⟩
    obtain ⟨st9, hst9, hbody⟩ := bind_eq_ok hbody
    obtain ⟨_, hst9⟩ := arr_get_some hst9
    rw [hst] at hst9
    cases hst9
    obtain ⟨s, hs, hbody⟩ := bind_eq_ok hbody
    have hesc : (∃ v, s = .inl v ∧ v ≠ .Approve) ∨
        (∃ sb2, s = .inr sb2 ∧ EscPass q (q.start_idx.val + k.val) st.escape ∧
          sb2.val = sb.val + aliasCount st ∧ 0 ≤ aliasCount st ∧
          sb2.val ≤ q.max_sub_borrows.val) := by
      cases he : st.escape with
      | NoEscape =>
        rw [he] at hs
        cases ok_inj' hs
        exact Or.inr ⟨sb, rfl, trivial, by simp [aliasCount, he], by simp [aliasCount, he], hsbm⟩
      | RetainedEscape =>
        rw [he] at hs
        cases ok_inj' hs
        exact Or.inr ⟨sb, rfl, trivial, by simp [aliasCount, he], by simp [aliasCount, he], hsbm⟩
      | Unretained =>
        rw [he] at hs
        cases ok_inj' hs
        exact Or.inl ⟨_, rfl, reject_ne _⟩
      | DerivedAlias cnt alu =>
        rw [he] at hs
        try dsimp only at hs
        have hrem : (Pion.I32.sub q.max_sub_borrows sb).val = q.max_sub_borrows.val - sb.val :=
          i32_sub_val _ _ (by omega) (by omega)
        simp only [Bool.or_eq_true, Bool.and_eq_true, decide_eq_true_eq, bc_le_iff, bc_lt_iff,
          ge_iff_le, gt_iff_lt, bc_zero_val, bc_m1_val, hrem, htot, hexp] at hs
        by_cases d1 : cnt.val ≤ 0 ∨ q.max_sub_borrows.val - sb.val < cnt.val
        · rw [ite_eq_left d1] at hs
          cases ok_inj' hs
          exact Or.inl ⟨_, rfl, reject_ne _⟩
        rw [ite_eq_right d1] at hs
        by_cases d2 : alu.val < -1 ∨ totalPoints q.stmts_len.val q.has_tail ≤ alu.val
        · rw [ite_eq_left d2] at hs
          cases ok_inj' hs
          exact Or.inl ⟨_, rfl, reject_ne _⟩
        rw [ite_eq_right d2] at hs
        by_cases d3 : 0 ≤ alu.val ∧
            (alu.val < q.start_idx.val + k.val ∨ q.end_excl.val ≤ alu.val)
        · rw [ite_eq_left d3] at hs
          cases ok_inj' hs
          exact Or.inl ⟨_, rfl, reject_ne _⟩
        rw [ite_eq_right d3] at hs
        cases ok_inj' hs
        have hadd : (Pion.I32.add sb cnt).val = sb.val + cnt.val :=
          i32_add_val _ _ (by omega) (by omega)
        refine Or.inr ⟨_, rfl, ⟨by omega, by omega, by omega, fun h0 => ⟨by omega, by omega⟩⟩,
          ?_, ?_, by omega⟩
        · simp only [aliasCount, he]; exact hadd
        · simp only [aliasCount, he]; omega
    rcases hesc with ⟨v, rfl, hv⟩ | ⟨sb2, rfl, hesc, hsb2, hac, hsb2m⟩
    · simp only at hbody
      cases ok_inj' hbody
      simp only at ih
      subst ih
      exact hv
    simp only at hbody
    obtain ⟨st11, hst11, hbody⟩ := bind_eq_ok hbody
    obtain ⟨_, hst11⟩ := arr_get_some hst11
    rw [hst] at hst11
    cases hst11
    obtain ⟨en, hen, hbody⟩ := bind_eq_ok hbody
    obtain ⟨hen_val, _⟩ := arr_len_ok hen
    by_cases c6 : en > q.max_effs_per_step
    · rw [ite_eq_left c6] at hbody
      cases ok_inj' hbody
      simp only at ih
      subst ih
      exact reject_ne _
    rw [ite_eq_right c6] at hbody
    obtain ⟨s1, hs1, hbody⟩ := bind_eq_ok hbody
    have hl1 := loop1_spec hst hen_val 0#i32 s1 hs1 (by simp) (by simp; omega)
    rcases s1 with v | ei1
    · simp only at hbody
      cases ok_inj' hbody
      simp only at ih
      subst ih
      exact hl1
    simp only at hbody
    cases ok_inj' hbody
    have hk1 := add1_val k hk0 (by have := i32_le_max n; omega)
    try dsimp only at ih
    have ih' := ih (by omega) (by omega) (by omega) hsb2m
    cases r with
    | inl v => exact ih'
    | inr _ =>
      obtain ⟨ihs, ihb⟩ := ih'
      rw [hk1] at ihs ihb
      have hk1n : (k.val + 1).toNat = k.val.toNat + 1 := by omega
      rw [hk1n] at ihs ihb
      have hdrop := drop_cons_of_some hst
      refine ⟨?_, ?_⟩
      · intro j st' hj hjk
        by_cases hjeq : j = k.val.toNat
        · subst hjeq
          rw [hst] at hj
          cases hj
          have hkk : ((k.val.toNat : Nat) : Int) = k.val := by omega
          refine ⟨by rw [hpt, hkk], hcov, bool_false_of_not c3, hrb.1, hrb.2,
            by rw [hkk]; exact hesc, ?_⟩
          intro eff heff
          obtain ⟨j, hj⟩ := List.mem_iff_getElem?.mp heff
          exact hl1 j eff hj (by simp)
        · exact ihs j st' hj (by omega)
      · rw [hdrop]
        simp only [aliasTotal]
        omega
  · rw [ite_eq_right hlt] at hbody
    cases ok_inj' hbody
    simp only at ih
    subst ih
    have hge : ¬ k.val < n.val := hlt
    have hdrop : q.steps.val.drop k.val.toNat = [] := by
      rw [List.drop_eq_nil_iff]
      omega
    refine ⟨fun j st hj hjk => ?_, by rw [hdrop]; simp only [aliasTotal]; omega⟩
    have := lt_len_of_some hj
    omega

/-! ## `borrow_cert_check` and `borrow_cert_approves` -/

/-- What `borrow_cert_check q = ok .Approve` establishes, as checker facts. -/
private structure CheckFacts (q : BorrowCertQuery) : Prop where
  bounds : BoundsFacts q
  root : ∀ u, u < q.end_excl.val → RootAliveAt q.root u
  steps : ∀ j st, q.steps.val[j]? = some st → StepPass q j st
  aliases : aliasTotal q.steps.val ≤ q.max_sub_borrows.val

private theorem check_spec {q : BorrowCertQuery} (h : borrow_cert_check q = ok .Approve) :
    CheckFacts q := by
  unfold borrow_cert_check at h
  obtain ⟨b, hb, h⟩ := bind_eq_ok h
  by_cases cb : (b != BorrowCertVerdict.Approve) = true
  · rw [ite_eq_left cb] at h
    exact absurd (ok_inj' h) (ne_of_bne_true cb)
  rw [ite_eq_right cb] at h
  have hb' := verdict_of_bne_false (bool_false_of_not cb)
  subst hb'
  have hbf := bounds_spec hb
  obtain ⟨r, hr, h⟩ := bind_eq_ok h
  by_cases cr : (r != BorrowCertVerdict.Approve) = true
  · rw [ite_eq_left cr] at h
    exact absurd (ok_inj' h) (ne_of_bne_true cr)
  rw [ite_eq_right cr] at h
  have hr' := verdict_of_bne_false (bool_false_of_not cr)
  subst hr'
  try dsimp only at h
  obtain ⟨n, hn, h⟩ := bind_eq_ok h
  obtain ⟨hn_val, _⟩ := arr_len_ok hn
  obtain ⟨s, hs, h⟩ := bind_eq_ok h
  have hl := loop0_spec hbf hn_val (total_val hbf.stmts_pos hbf.stmts_bound) (0#i32, 0#i32) s hs
    (by simp) (by simp; omega) (by simp) (by simp; exact hbf.max_sub_nonneg)
  rcases s with v | ⟨k1, sb1⟩
  · simp only at h
    exact absurd (ok_inj' h) hl
  · obtain ⟨hsteps, halias⟩ := hl
    simp only [bc_zero_val, Int.toNat_zero, List.drop_zero, zero_add] at hsteps halias
    exact ⟨hbf, root_spec hr, fun j st hj => hsteps j st hj (Nat.zero_le _), halias⟩

/-! ## Soundness -/

private theorem aliasTotal_nonneg {l : List BorrowCertStep} (h : ∀ st ∈ l, 0 ≤ aliasCount st) :
    0 ≤ aliasTotal l := by
  induction l with
  | nil => simp [aliasTotal]
  | cons st rest ih =>
    simp only [aliasTotal]
    have h1 := h st (List.mem_cons_self ..)
    have h2 := ih (fun x hx => h x (List.mem_cons_of_mem _ hx))
    omega

private theorem step_of_mem {q : BorrowCertQuery} (hc : CheckFacts q) {st : BorrowCertStep}
    (hm : st ∈ q.steps.val) : ∃ j, q.steps.val[j]? = some st ∧ StepPass q j st ∧
      j < q.steps.val.length := by
  obtain ⟨j, hj⟩ := List.mem_iff_getElem?.mp hm
  exact ⟨j, hj, hc.steps j st hj, lt_len_of_some hj⟩

private theorem escPass_count {q : BorrowCertQuery} {pt : Int} {st : BorrowCertStep}
    (h : EscPass q pt st.escape) : 0 ≤ aliasCount st := by
  unfold aliasCount
  cases he : st.escape with
  | DerivedAlias c a =>
    rw [he] at h
    exact le_of_lt h.1
  | _ => exact le_refl 0

/-- Soundness: an approved query describes a safe borrow interval. -/
theorem borrow_cert_approves_sound {q : BorrowCertQuery}
    (h : borrow_cert_approves q = ok true) : BorrowSafe q := by
  unfold borrow_cert_approves at h
  obtain ⟨v, hv, h⟩ := bind_eq_ok h
  have hv' := verdict_of_beq_true (ok_inj' h)
  subst hv'
  have hc := check_spec hv
  have hb := hc.bounds
  have hlen := hb.steps_len
  have hstart0 : 1 ≤ q.start_idx.val := by have := hb.start_eq; have := hb.borrow_nonneg; omega
  have huses : ∀ u, UseAt q u → q.start_idx.val ≤ u ∧ u < q.end_excl.val := by
    intro u hu
    rcases hu with ⟨h1, h2⟩ | ⟨st, hm, c, a, he, h1, h2⟩
    · have := hb.last_use_covered (by omega)
      omega
    · obtain ⟨j, _, hp, _⟩ := step_of_mem hc hm
      have hesc := hp.escape
      rw [he] at hesc
      have hpt := hp.point
      have := hesc.2.2.2 (by omega)
      omega
  refine ⟨⟨hb.borrow_nonneg, hb.borrow_lt_stmts, hb.start_eq, hb.start_le_end, hb.end_le_limit,
      hb.limit_le_total⟩, ?_, ?_, huses, ?_, ?_, ?_, ?_⟩
  · intro p hp1 hp2
    have hj : (p - q.start_idx.val).toNat < q.steps.val.length := by omega
    have hsome := List.getElem?_eq_getElem hj
    have hpass := hc.steps _ _ hsome
    refine ⟨_, List.getElem_mem hj, ?_, hpass.complete⟩
    rw [hpass.point]
    omega
  · intro st hm
    obtain ⟨j, _, hp, hj⟩ := step_of_mem hc hm
    have hpt := hp.point
    exact ⟨by omega, by omega, hp.complete⟩
  · intro u hu
    exact hc.root u (huses u hu).2
  · intro st hm r hd hcl
    obtain ⟨j, _, hp, _⟩ := step_of_mem hc hm
    rcases hcl with ⟨eff, heff, hf⟩ | ⟨rfl, hrb | hmu⟩ | ⟨rfl, hdrop⟩
    · exact effectPass_disjoint (hp.effs eff heff) r hd hf
    · rw [hp.no_rebind] at hrb; cases hrb
    · rw [hp.no_mut] at hmu; cases hmu
    · rw [hp.no_drop] at hdrop; cases hdrop
  · intro st hm he
    obtain ⟨j, _, hp, _⟩ := step_of_mem hc hm
    have hesc := hp.escape
    rw [he] at hesc
    exact hesc
  · refine ⟨fun st hm => ?_, hc.aliases⟩
    obtain ⟨j, _, hp, _⟩ := step_of_mem hc hm
    exact escPass_count hp.escape

/-- Every runtime use of an approved borrow, or of an unretained alias derived from it, is
inside the interval, with the ownership root alive and nothing the borrow depends on disturbed
by any step up to that point. -/
theorem borrow_cert_approves_use_valid {q : BorrowCertQuery}
    (h : borrow_cert_approves q = ok true) :
    ∀ u, UseAt q u →
      q.start_idx.val ≤ u ∧ u < q.end_excl.val ∧ RootAliveAt q.root u ∧ IntactUpTo q u := by
  have hs := borrow_cert_approves_sound h
  intro u hu
  obtain ⟨h1, h2⟩ := hs.uses_covered u hu
  exact ⟨h1, h2, hs.root_alive u hu, fun st hm _ r hd => hs.no_clobber st hm r hd⟩

end PionProofs.BorrowCertP
