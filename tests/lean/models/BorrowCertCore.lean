import PionLean
import Pt.BorrowCertCore
/-!
The pure model of `compiler/src/core/borrow_cert_core.pion` that the proofs in `tests/lean/proofs` are about: every function is a `Result`
over plain values. It is kept by hand next to the program, and `PionProofs.BorrowCertRefine` proves that the program
which `pionc extract-lean` gives (`Px.borrow_cert_core`) refines it.
-/
open Aeneas Aeneas.Std Result ControlFlow Error Pion
set_option linter.dupNamespace false
set_option linter.unusedVariables false
set_option maxHeartbeats 1000000
set_option maxRecDepth 2048

namespace borrow_cert_core

/-- Pion `borrow_cert_core::BorrowCertKind`. -/
abbrev BorrowCertKind := Pt.borrow_cert_core.BorrowCertKind
@[match_pattern] abbrev BorrowCertKind.ArrElemObj := @Pt.borrow_cert_core.BorrowCertKind.ArrElemObj
@[match_pattern] abbrev BorrowCertKind.ArrSlotPtr := @Pt.borrow_cert_core.BorrowCertKind.ArrSlotPtr
@[match_pattern] abbrev BorrowCertKind.FieldOrLocal := @Pt.borrow_cert_core.BorrowCertKind.FieldOrLocal
deriving instance BEq for Pt.borrow_cert_core.BorrowCertKind
instance : Pion.Eq BorrowCertKind := { toBEq := inferInstance }

/-- Pion `borrow_cert_core::BorrowCertRoot`. -/
abbrev BorrowCertRoot := Pt.borrow_cert_core.BorrowCertRoot
@[match_pattern] abbrev BorrowCertRoot.Immortal := @Pt.borrow_cert_core.BorrowCertRoot.Immortal
@[match_pattern] abbrev BorrowCertRoot.OuterOwned := @Pt.borrow_cert_core.BorrowCertRoot.OuterOwned
@[match_pattern] abbrev BorrowCertRoot.LocalOwned := @Pt.borrow_cert_core.BorrowCertRoot.LocalOwned
@[match_pattern] abbrev BorrowCertRoot.Missing := @Pt.borrow_cert_core.BorrowCertRoot.Missing
deriving instance BEq for Pt.borrow_cert_core.BorrowCertRoot
instance : Pion.Eq BorrowCertRoot := { toBEq := inferInstance }

/-- Pion `borrow_cert_core::BorrowCertCoverage`. -/
abbrev BorrowCertCoverage := Pt.borrow_cert_core.BorrowCertCoverage
@[match_pattern] abbrev BorrowCertCoverage.Complete := @Pt.borrow_cert_core.BorrowCertCoverage.Complete
@[match_pattern] abbrev BorrowCertCoverage.Incomplete := @Pt.borrow_cert_core.BorrowCertCoverage.Incomplete
deriving instance BEq for Pt.borrow_cert_core.BorrowCertCoverage
instance : Pion.Eq BorrowCertCoverage := { toBEq := inferInstance }

/-- Pion `borrow_cert_core::BorrowCertEscape`. -/
abbrev BorrowCertEscape := Pt.borrow_cert_core.BorrowCertEscape
@[match_pattern] abbrev BorrowCertEscape.NoEscape := @Pt.borrow_cert_core.BorrowCertEscape.NoEscape
@[match_pattern] abbrev BorrowCertEscape.RetainedEscape := @Pt.borrow_cert_core.BorrowCertEscape.RetainedEscape
@[match_pattern] abbrev BorrowCertEscape.DerivedAlias := @Pt.borrow_cert_core.BorrowCertEscape.DerivedAlias
@[match_pattern] abbrev BorrowCertEscape.Unretained := @Pt.borrow_cert_core.BorrowCertEscape.Unretained
deriving instance BEq for Pt.borrow_cert_core.BorrowCertEscape
instance : Pion.Eq BorrowCertEscape := { toBEq := inferInstance }

/-- Pion `borrow_cert_core::BorrowCertEffect`. -/
abbrev BorrowCertEffect := Pt.borrow_cert_core.BorrowCertEffect
@[match_pattern] abbrev BorrowCertEffect.Pure := @Pt.borrow_cert_core.BorrowCertEffect.Pure
@[match_pattern] abbrev BorrowCertEffect.SlotMove := @Pt.borrow_cert_core.BorrowCertEffect.SlotMove
@[match_pattern] abbrev BorrowCertEffect.ObjRelease := @Pt.borrow_cert_core.BorrowCertEffect.ObjRelease
@[match_pattern] abbrev BorrowCertEffect.FieldWrite := @Pt.borrow_cert_core.BorrowCertEffect.FieldWrite
@[match_pattern] abbrev BorrowCertEffect.RootWrite := @Pt.borrow_cert_core.BorrowCertEffect.RootWrite
@[match_pattern] abbrev BorrowCertEffect.MapMut := @Pt.borrow_cert_core.BorrowCertEffect.MapMut
@[match_pattern] abbrev BorrowCertEffect.Unknown := @Pt.borrow_cert_core.BorrowCertEffect.Unknown
deriving instance BEq for Pt.borrow_cert_core.BorrowCertEffect
instance : Pion.Eq BorrowCertEffect := { toBEq := inferInstance }

/-- Pion struct `borrow_cert_core::BorrowCertStep`. -/
structure BorrowCertStep where
  point : Aeneas.Std.I32
  coverage : borrow_cert_core.BorrowCertCoverage
  borrow_rebind : Bool
  borrow_mut_use : Bool
  root_early_drop : Bool
  escape : borrow_cert_core.BorrowCertEscape
  effects : (Pion.Array borrow_cert_core.BorrowCertEffect)

/-- Pion struct `borrow_cert_core::BorrowCertQuery`. -/
structure BorrowCertQuery where
  stmts_len : Aeneas.Std.I32
  has_tail : Bool
  limit_excl : Aeneas.Std.I32
  borrow_idx : Aeneas.Std.I32
  start_idx : Aeneas.Std.I32
  end_excl : Aeneas.Std.I32
  actual_last_use : Aeneas.Std.I32
  kind : borrow_cert_core.BorrowCertKind
  root : borrow_cert_core.BorrowCertRoot
  watched_fields : (Pion.Array Aeneas.Std.I32)
  watched_fields_overflow : Bool
  watched_roots : (Pion.Array Aeneas.Std.I32)
  watched_roots_overflow : Bool
  max_sub_borrows : Aeneas.Std.I32
  max_steps : Aeneas.Std.I32
  max_effs_per_step : Aeneas.Std.I32
  max_watched : Aeneas.Std.I32
  steps : (Pion.Array borrow_cert_core.BorrowCertStep)

/-- Pion `borrow_cert_core::BorrowCertReject`. -/
abbrev BorrowCertReject := Pt.borrow_cert_core.BorrowCertReject
@[match_pattern] abbrev BorrowCertReject.InvalidBounds := @Pt.borrow_cert_core.BorrowCertReject.InvalidBounds
@[match_pattern] abbrev BorrowCertReject.BudgetExceeded := @Pt.borrow_cert_core.BorrowCertReject.BudgetExceeded
@[match_pattern] abbrev BorrowCertReject.CoverageGap := @Pt.borrow_cert_core.BorrowCertReject.CoverageGap
@[match_pattern] abbrev BorrowCertReject.LastUseUncovered := @Pt.borrow_cert_core.BorrowCertReject.LastUseUncovered
@[match_pattern] abbrev BorrowCertReject.MissingRoot := @Pt.borrow_cert_core.BorrowCertReject.MissingRoot
@[match_pattern] abbrev BorrowCertReject.RootNotLive := @Pt.borrow_cert_core.BorrowCertReject.RootNotLive
@[match_pattern] abbrev BorrowCertReject.BorrowRebound := @Pt.borrow_cert_core.BorrowCertReject.BorrowRebound
@[match_pattern] abbrev BorrowCertReject.UnretainedEscape := @Pt.borrow_cert_core.BorrowCertReject.UnretainedEscape
@[match_pattern] abbrev BorrowCertReject.UnknownEffect := @Pt.borrow_cert_core.BorrowCertReject.UnknownEffect
@[match_pattern] abbrev BorrowCertReject.InvalidatedByObjRelease := @Pt.borrow_cert_core.BorrowCertReject.InvalidatedByObjRelease
@[match_pattern] abbrev BorrowCertReject.InvalidatedBySlotMove := @Pt.borrow_cert_core.BorrowCertReject.InvalidatedBySlotMove
@[match_pattern] abbrev BorrowCertReject.InvalidatedByFieldWrite := @Pt.borrow_cert_core.BorrowCertReject.InvalidatedByFieldWrite
@[match_pattern] abbrev BorrowCertReject.InvalidatedByRootWrite := @Pt.borrow_cert_core.BorrowCertReject.InvalidatedByRootWrite
deriving instance BEq for Pt.borrow_cert_core.BorrowCertReject
instance : Pion.Eq BorrowCertReject := { toBEq := inferInstance }

/-- Pion `borrow_cert_core::BorrowCertVerdict`. -/
abbrev BorrowCertVerdict := Pt.borrow_cert_core.BorrowCertVerdict
@[match_pattern] abbrev BorrowCertVerdict.Approve := @Pt.borrow_cert_core.BorrowCertVerdict.Approve
@[match_pattern] abbrev BorrowCertVerdict.Reject := @Pt.borrow_cert_core.BorrowCertVerdict.Reject
deriving instance BEq for Pt.borrow_cert_core.BorrowCertVerdict
instance : Pion.Eq BorrowCertVerdict := { toBEq := inferInstance }

/-- `fn:borrow_cert_core::borrow_cert_id_matches` -/
def borrow_cert_id_matches (a : Aeneas.Std.I32) (b : Aeneas.Std.I32) :
    Aeneas.Std.Result Bool := do
  Aeneas.Std.Result.ok (((Decidable.decide (a <= 0#i32)) || (Decidable.decide (b <= 0#i32))) || (a == b))

def borrow_cert_list_matches_loop0.body (n : Aeneas.Std.I32) (watched : (Pion.Array Aeneas.Std.I32)) (id : Aeneas.Std.I32) (i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Bool Aeneas.Std.I32)) := do
  if i < n then
    let __t_1 ← Pion.Array.get watched i
    let __t_2 ← borrow_cert_core.borrow_cert_id_matches __t_1 id
    if __t_2 then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl Bool.true))
    else
      let i1 := (Pion.I32.add i 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont i1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr i))

def borrow_cert_list_matches_loop0 (n : Aeneas.Std.I32) (watched : (Pion.Array Aeneas.Std.I32)) (id : Aeneas.Std.I32) (i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Bool Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun i => borrow_cert_core.borrow_cert_list_matches_loop0.body n watched id i) i

/-- `fn:borrow_cert_core::borrow_cert_list_matches` -/
def borrow_cert_list_matches (watched : (Pion.Array Aeneas.Std.I32)) (id : Aeneas.Std.I32) :
    Aeneas.Std.Result Bool := do
  let i := 0#i32
  let n ← Pion.Array.length watched
  let __s ← borrow_cert_core.borrow_cert_list_matches_loop0 n watched id i
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr i1 =>
    Aeneas.Std.Result.ok Bool.false

/-- `fn:borrow_cert_core::borrow_cert_root_matches` -/
def borrow_cert_root_matches (root : borrow_cert_core.BorrowCertRoot) (rid : Aeneas.Std.I32) :
    Aeneas.Std.Result Bool := do
  match root with
  | .Immortal =>
    Aeneas.Std.Result.ok Bool.false
  | .Missing =>
    Aeneas.Std.Result.ok Bool.true
  | .OuterOwned oid =>
    let __t_1 ← borrow_cert_core.borrow_cert_id_matches oid rid
    Aeneas.Std.Result.ok __t_1
  | .LocalOwned oid_1 _ =>
    let __t_2 ← borrow_cert_core.borrow_cert_id_matches oid_1 rid
    Aeneas.Std.Result.ok __t_2

/-- `fn:borrow_cert_core::borrow_cert_check_effect` -/
def borrow_cert_check_effect (kind : borrow_cert_core.BorrowCertKind) (root : borrow_cert_core.BorrowCertRoot) (watched_fields : (Pion.Array Aeneas.Std.I32)) (watched_roots : (Pion.Array Aeneas.Std.I32)) (eff : borrow_cert_core.BorrowCertEffect) :
    Aeneas.Std.Result borrow_cert_core.BorrowCertVerdict := do
  match eff with
  | .Pure =>
    Aeneas.Std.Result.ok borrow_cert_core.BorrowCertVerdict.Approve
  | .MapMut _ =>
    Aeneas.Std.Result.ok borrow_cert_core.BorrowCertVerdict.Approve
  | .Unknown =>
    Aeneas.Std.Result.ok (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.UnknownEffect)
  | .SlotMove eid =>
    match kind with
    | .ArrSlotPtr watch_eid =>
      let __t_2 ← borrow_cert_core.borrow_cert_id_matches watch_eid eid
      Aeneas.Std.Result.ok (if __t_2 then (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.InvalidatedBySlotMove) else borrow_cert_core.BorrowCertVerdict.Approve)
    | .ArrElemObj _ =>
      Aeneas.Std.Result.ok borrow_cert_core.BorrowCertVerdict.Approve
    | .FieldOrLocal =>
      Aeneas.Std.Result.ok borrow_cert_core.BorrowCertVerdict.Approve
  | .ObjRelease eid_1 =>
    match kind with
    | .ArrElemObj watch_eid_1 =>
      let __t_4 ← borrow_cert_core.borrow_cert_id_matches watch_eid_1 eid_1
      Aeneas.Std.Result.ok (if __t_4 then (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.InvalidatedByObjRelease) else borrow_cert_core.BorrowCertVerdict.Approve)
    | .ArrSlotPtr watch_eid_2 =>
      let __t_5 ← borrow_cert_core.borrow_cert_id_matches watch_eid_2 eid_1
      Aeneas.Std.Result.ok (if __t_5 then (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.InvalidatedByObjRelease) else borrow_cert_core.BorrowCertVerdict.Approve)
    | .FieldOrLocal =>
      Aeneas.Std.Result.ok borrow_cert_core.BorrowCertVerdict.Approve
  | .FieldWrite fid =>
    let __t_6 ← borrow_cert_core.borrow_cert_list_matches watched_fields fid
    Aeneas.Std.Result.ok (if __t_6 then (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.InvalidatedByFieldWrite) else borrow_cert_core.BorrowCertVerdict.Approve)
  | .RootWrite rid =>
    let __t_7 ← borrow_cert_core.borrow_cert_root_matches root rid
    if __t_7 then
      let __t_9 := Bool.true
      Aeneas.Std.Result.ok (if __t_9 then (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.InvalidatedByRootWrite) else borrow_cert_core.BorrowCertVerdict.Approve)
    else
      let __t_8 ← borrow_cert_core.borrow_cert_list_matches watched_roots rid
      let __t_91 := __t_8
      Aeneas.Std.Result.ok (if __t_91 then (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.InvalidatedByRootWrite) else borrow_cert_core.BorrowCertVerdict.Approve)

/-- `fn:borrow_cert_core::borrow_cert_check_bounds` -/
def borrow_cert_check_bounds (q : borrow_cert_core.BorrowCertQuery) :
    Aeneas.Std.Result borrow_cert_core.BorrowCertVerdict := do
  if ((Decidable.decide (q.stmts_len <= 0#i32)) || (Decidable.decide (q.stmts_len >= 1073741823#i32))) then
    Aeneas.Std.Result.ok (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.InvalidBounds)
  else
    let total_pts := (if q.has_tail then (Pion.I32.add q.stmts_len 1#i32) else q.stmts_len)
    if ((Decidable.decide (q.limit_excl <= 0#i32)) || (Decidable.decide (q.limit_excl > total_pts))) then
      Aeneas.Std.Result.ok (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.InvalidBounds)
    else
      if (((Decidable.decide (q.borrow_idx < 0#i32)) || (Decidable.decide (q.borrow_idx >= q.stmts_len))) || (Decidable.decide (q.borrow_idx >= q.limit_excl))) then
        Aeneas.Std.Result.ok (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.InvalidBounds)
      else
        if q.start_idx ≠ (Pion.I32.add q.borrow_idx 1#i32) then
          Aeneas.Std.Result.ok (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.InvalidBounds)
        else
          if ((Decidable.decide (q.end_excl < q.start_idx)) || (Decidable.decide (q.end_excl > q.limit_excl))) then
            Aeneas.Std.Result.ok (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.InvalidBounds)
          else
            if ((((Decidable.decide (q.max_sub_borrows < 0#i32)) || (Decidable.decide (q.max_steps < 0#i32))) || (Decidable.decide (q.max_effs_per_step < 0#i32))) || (Decidable.decide (q.max_watched < 0#i32))) then
              Aeneas.Std.Result.ok (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.BudgetExceeded)
            else
              if (q.watched_fields_overflow || q.watched_roots_overflow) then
                Aeneas.Std.Result.ok (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.BudgetExceeded)
              else
                let __t ← Pion.Array.length q.watched_fields
                let __t_2 ← do
                  if __t > q.max_watched then
                    Aeneas.Std.Result.ok Bool.true
                  else
                    let __t_1 ← Pion.Array.length q.watched_roots
                    Aeneas.Std.Result.ok (Decidable.decide (__t_1 > q.max_watched))
                if __t_2 then
                  Aeneas.Std.Result.ok (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.BudgetExceeded)
                else
                  if ((Decidable.decide (q.actual_last_use < (-1)#i32)) || (Decidable.decide (q.actual_last_use >= total_pts))) then
                    Aeneas.Std.Result.ok (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.LastUseUncovered)
                  else
                    let __s : (Sum borrow_cert_core.BorrowCertVerdict Unit) ← do
                      if q.actual_last_use >= 0#i32 then
                        if ((Decidable.decide (q.actual_last_use < q.start_idx)) || (Decidable.decide (q.actual_last_use >= q.end_excl))) then
                          Aeneas.Std.Result.ok (.inl (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.LastUseUncovered))
                        else
                          Aeneas.Std.Result.ok (.inr ())
                      else
                        Aeneas.Std.Result.ok (.inr ())
                    match __s with
                    | .inl __r => Aeneas.Std.Result.ok __r
                    | .inr () =>
                      let span := (Pion.I32.sub q.end_excl q.start_idx)
                      let __t_4 ← do
                        if span > q.max_steps then
                          Aeneas.Std.Result.ok Bool.true
                        else
                          let __t_3 ← Pion.Array.length q.steps
                          Aeneas.Std.Result.ok (Decidable.decide (__t_3 > q.max_steps))
                      if __t_4 then
                        Aeneas.Std.Result.ok (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.BudgetExceeded)
                      else
                        let __t_5 ← Pion.Array.length q.steps
                        if __t_5 ≠ span then
                          Aeneas.Std.Result.ok (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.CoverageGap)
                        else
                          Aeneas.Std.Result.ok borrow_cert_core.BorrowCertVerdict.Approve

/-- `fn:borrow_cert_core::borrow_cert_check_root` -/
def borrow_cert_check_root (q : borrow_cert_core.BorrowCertQuery) :
    Aeneas.Std.Result borrow_cert_core.BorrowCertVerdict := do
  let __t := q.root
  match __t with
  | .Immortal =>
    Aeneas.Std.Result.ok borrow_cert_core.BorrowCertVerdict.Approve
  | .OuterOwned rid =>
    Aeneas.Std.Result.ok (if rid > 0#i32 then borrow_cert_core.BorrowCertVerdict.Approve else (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.MissingRoot))
  | .LocalOwned rid_1 alive_end_excl =>
    Aeneas.Std.Result.ok (if rid_1 <= 0#i32 then (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.MissingRoot) else (if alive_end_excl < q.end_excl then (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.RootNotLive) else borrow_cert_core.BorrowCertVerdict.Approve))
  | .Missing =>
    Aeneas.Std.Result.ok (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.MissingRoot)

def borrow_cert_check_loop1.body (en : Aeneas.Std.I32) (q : borrow_cert_core.BorrowCertQuery) (k : Aeneas.Std.I32) (ei : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum borrow_cert_core.BorrowCertVerdict Aeneas.Std.I32)) := do
  if ei < en then
    let __t_13 ← Pion.Array.get q.steps k
    let __t_14 ← Pion.Array.get __t_13.effects ei
    let ev ← borrow_cert_core.borrow_cert_check_effect q.kind q.root q.watched_fields q.watched_roots __t_14
    if (ev != borrow_cert_core.BorrowCertVerdict.Approve) then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl ev))
    else
      let ei1 := (Pion.I32.add ei 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont ei1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr ei))

def borrow_cert_check_loop1 (en : Aeneas.Std.I32) (q : borrow_cert_core.BorrowCertQuery) (k : Aeneas.Std.I32) (ei : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum borrow_cert_core.BorrowCertVerdict Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun ei => borrow_cert_core.borrow_cert_check_loop1.body en q k ei) ei

def borrow_cert_check_loop0.body (n : Aeneas.Std.I32) (q : borrow_cert_core.BorrowCertQuery) (total_pts : Aeneas.Std.I32) (k : Aeneas.Std.I32) (sub_borrows : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × Aeneas.Std.I32) (Sum borrow_cert_core.BorrowCertVerdict (Aeneas.Std.I32 × Aeneas.Std.I32))) := do
  if k < n then
    let expected_pt := (Pion.I32.add q.start_idx k)
    let __t_3 ← Pion.Array.get q.steps k
    if __t_3.point ≠ expected_pt then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.CoverageGap)))
    else
      let __t_4 ← Pion.Array.get q.steps k
      if (__t_4.coverage != borrow_cert_core.BorrowCertCoverage.Complete) then
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.CoverageGap)))
      else
        let __t_5 ← Pion.Array.get q.steps k
        if __t_5.root_early_drop then
          Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.RootNotLive)))
        else
          let __t_6 ← Pion.Array.get q.steps k
          let __t_8 ← do
            if __t_6.borrow_rebind then
              Aeneas.Std.Result.ok Bool.true
            else
              let __t_7 ← Pion.Array.get q.steps k
              Aeneas.Std.Result.ok __t_7.borrow_mut_use
          if __t_8 then
            Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.BorrowRebound)))
          else
            let __t_9 ← Pion.Array.get q.steps k
            let __t_10 := __t_9.escape
            let __s : (Sum borrow_cert_core.BorrowCertVerdict Aeneas.Std.I32) ← do
              match __t_10 with
              | .NoEscape =>
                Aeneas.Std.Result.ok (.inr sub_borrows)
              | .RetainedEscape =>
                Aeneas.Std.Result.ok (.inr sub_borrows)
              | .Unretained =>
                Aeneas.Std.Result.ok (.inl (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.UnretainedEscape))
              | .DerivedAlias cnt alias_last_use =>
                if ((Decidable.decide (cnt <= 0#i32)) || (Decidable.decide (cnt > (Pion.I32.sub q.max_sub_borrows sub_borrows)))) then
                  Aeneas.Std.Result.ok (.inl (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.UnretainedEscape))
                else
                  if ((Decidable.decide (alias_last_use < (-1)#i32)) || (Decidable.decide (alias_last_use >= total_pts))) then
                    Aeneas.Std.Result.ok (.inl (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.LastUseUncovered))
                  else
                    if ((Decidable.decide (alias_last_use >= 0#i32)) && ((Decidable.decide (alias_last_use < expected_pt)) || (Decidable.decide (alias_last_use >= q.end_excl)))) then
                      Aeneas.Std.Result.ok (.inl (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.LastUseUncovered))
                    else
                      let sub_borrows1 := (Pion.I32.add sub_borrows cnt)
                      Aeneas.Std.Result.ok (.inr sub_borrows1)
            match __s with
            | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
            | .inr sub_borrows2 =>
              let __t_11 ← Pion.Array.get q.steps k
              let en ← Pion.Array.length __t_11.effects
              if en > q.max_effs_per_step then
                Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (borrow_cert_core.BorrowCertVerdict.Reject borrow_cert_core.BorrowCertReject.BudgetExceeded)))
              else
                let ei := 0#i32
                let __s1 ← borrow_cert_core.borrow_cert_check_loop1 en q k ei
                match __s1 with
                | .inl __r1 => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r1))
                | .inr ei1 =>
                  let k1 := (Pion.I32.add k 1#i32)
                  Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (k1, sub_borrows2))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (k, sub_borrows)))

def borrow_cert_check_loop0 (n : Aeneas.Std.I32) (q : borrow_cert_core.BorrowCertQuery) (total_pts : Aeneas.Std.I32) (k : Aeneas.Std.I32) (sub_borrows : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum borrow_cert_core.BorrowCertVerdict (Aeneas.Std.I32 × Aeneas.Std.I32)) :=
  Aeneas.Std.loop (fun (k, sub_borrows) => borrow_cert_core.borrow_cert_check_loop0.body n q total_pts k sub_borrows) (k, sub_borrows)

/-- `fn:borrow_cert_core::borrow_cert_check` -/
def borrow_cert_check (q : borrow_cert_core.BorrowCertQuery) :
    Aeneas.Std.Result borrow_cert_core.BorrowCertVerdict := do
  let b ← borrow_cert_core.borrow_cert_check_bounds q
  if (b != borrow_cert_core.BorrowCertVerdict.Approve) then
    Aeneas.Std.Result.ok b
  else
    let r ← borrow_cert_core.borrow_cert_check_root q
    if (r != borrow_cert_core.BorrowCertVerdict.Approve) then
      Aeneas.Std.Result.ok r
    else
      let total_pts := (if q.has_tail then (Pion.I32.add q.stmts_len 1#i32) else q.stmts_len)
      let sub_borrows := 0#i32
      let k := 0#i32
      let n ← Pion.Array.length q.steps
      let __s ← borrow_cert_core.borrow_cert_check_loop0 n q total_pts k sub_borrows
      match __s with
      | .inl __r => Aeneas.Std.Result.ok __r
      | .inr (k1, sub_borrows1) =>
        Aeneas.Std.Result.ok borrow_cert_core.BorrowCertVerdict.Approve

/-- `fn:borrow_cert_core::borrow_cert_approves` -/
def borrow_cert_approves (q : borrow_cert_core.BorrowCertQuery) :
    Aeneas.Std.Result Bool := do
  let __t ← borrow_cert_core.borrow_cert_check q
  Aeneas.Std.Result.ok (__t == borrow_cert_core.BorrowCertVerdict.Approve)

end borrow_cert_core
