import PionLean
import Pt.Captable
/-!
The pure model of `tests/lean/captable` that the proofs in `tests/lean/proofs` are about: every function is a `Result`
over plain values. It is kept by hand next to the program, and `PionProofs.CapTableRefine` proves that the program
which `pionc extract-lean` gives (`Px.captable`) refines it.
-/
open Aeneas Aeneas.Std Result ControlFlow Error Pion
set_option linter.dupNamespace false
set_option linter.unusedVariables false
set_option maxHeartbeats 1000000
set_option maxRecDepth 2048

namespace captable

/-- Pion `captable::Cap`. -/
abbrev Cap := Pt.captable.Cap
@[match_pattern] abbrev Cap.Null := @Pt.captable.Cap.Null
@[match_pattern] abbrev Cap.Endpoint := @Pt.captable.Cap.Endpoint
@[match_pattern] abbrev Cap.Mint := @Pt.captable.Cap.Mint

/-- Pion struct `captable::CapTable`. -/
structure CapTable where
  slots : (Pion.Array captable.Cap)
  count : Aeneas.Std.I32

/-- `fn:captable::cap_is_null` -/
def cap_is_null (c : captable.Cap) :
    Aeneas.Std.Result Bool := do
  match c with
  | .Null =>
    Aeneas.Std.Result.ok Bool.true
  | _ =>
    Aeneas.Std.Result.ok Bool.false

/-- `fn:captable::cap_has_badge` -/
def cap_has_badge (c : captable.Cap) (badge : Aeneas.Std.U64) :
    Aeneas.Std.Result Bool := do
  match c with
  | .Endpoint b _ _ =>
    Aeneas.Std.Result.ok (b == badge)
  | _ =>
    Aeneas.Std.Result.ok Bool.false

/-- `fn:captable::CapTable::create` -/
def CapTable.create (cap : Aeneas.Std.I32) :
    Aeneas.Std.Result captable.CapTable := do
  Aeneas.Std.Result.ok (captable.CapTable.mk (Pion.Array.make cap captable.Cap.Null : (Pion.Array captable.Cap)) 0#i32)

/-- `fn:captable::CapTable::insert` -/
def CapTable.insert (self : captable.CapTable) (slot : Aeneas.Std.I32) (c : captable.Cap) :
    Aeneas.Std.Result ((Pion.Res Unit Aeneas.Std.I32) × captable.CapTable) := do
  let __t_1 ← do
    if slot >= 0#i32 then
      let __t ← Pion.Array.length self.slots
      Aeneas.Std.Result.ok (Decidable.decide (slot < __t))
    else
      Aeneas.Std.Result.ok Bool.false
  if (!__t_1) then
    Aeneas.Std.Result.ok ((Pion.Res.Err 1#i32 : (Pion.Res Unit Aeneas.Std.I32)), self)
  else
    let __t_2 ← Pion.Array.get self.slots slot
    let __t_3 ← captable.cap_is_null __t_2
    if (!__t_3) then
      Aeneas.Std.Result.ok ((Pion.Res.Err 2#i32 : (Pion.Res Unit Aeneas.Std.I32)), self)
    else
      let __t_4 ← captable.cap_is_null c
      if (!(!__t_4)) then
        Aeneas.Std.Result.ok ((Pion.Res.Err 4#i32 : (Pion.Res Unit Aeneas.Std.I32)), self)
      else
        let __t_5 := slot
        let __t_6 ← Pion.Array.set self.slots __t_5 c
        let self1 := { self with slots := __t_6 }
        let self2 := { self1 with count := (Pion.I32.add self1.count 1#i32) }
        Aeneas.Std.Result.ok ((Pion.Res.Ok () : (Pion.Res Unit Aeneas.Std.I32)), self2)

/-- `fn:captable::CapTable::copy_cap` -/
def CapTable.copy_cap (self : captable.CapTable) (src : Aeneas.Std.I32) (dst : Aeneas.Std.I32) :
    Aeneas.Std.Result ((Pion.Res Unit Aeneas.Std.I32) × captable.CapTable) := do
  let __t_1 ← do
    if src >= 0#i32 then
      let __t ← Pion.Array.length self.slots
      Aeneas.Std.Result.ok (Decidable.decide (src < __t))
    else
      Aeneas.Std.Result.ok Bool.false
  let __t_3 ← do
    if (__t_1 && (Decidable.decide (dst >= 0#i32))) then
      let __t_2 ← Pion.Array.length self.slots
      Aeneas.Std.Result.ok (Decidable.decide (dst < __t_2))
    else
      Aeneas.Std.Result.ok Bool.false
  if (!__t_3) then
    Aeneas.Std.Result.ok ((Pion.Res.Err 1#i32 : (Pion.Res Unit Aeneas.Std.I32)), self)
  else
    let c ← Pion.Array.get self.slots src
    let __t_5 ← captable.cap_is_null c
    if (!(!__t_5)) then
      Aeneas.Std.Result.ok ((Pion.Res.Err 3#i32 : (Pion.Res Unit Aeneas.Std.I32)), self)
    else
      let __t_6 ← Pion.Array.get self.slots dst
      let __t_7 ← captable.cap_is_null __t_6
      if (!__t_7) then
        Aeneas.Std.Result.ok ((Pion.Res.Err 2#i32 : (Pion.Res Unit Aeneas.Std.I32)), self)
      else
        let __t_8 := dst
        let __t_9 ← Pion.Array.set self.slots __t_8 c
        let self1 := { self with slots := __t_9 }
        let self2 := { self1 with count := (Pion.I32.add self1.count 1#i32) }
        Aeneas.Std.Result.ok ((Pion.Res.Ok () : (Pion.Res Unit Aeneas.Std.I32)), self2)

/-- `fn:captable::CapTable::mint` -/
def CapTable.mint (self : captable.CapTable) (src : Aeneas.Std.I32) (dst : Aeneas.Std.I32) (new_badge : Aeneas.Std.U64) (allow_send : Bool) (allow_recv : Bool) :
    Aeneas.Std.Result ((Pion.Res Unit Aeneas.Std.I32) × captable.CapTable) := do
  let __t_1 ← do
    if src >= 0#i32 then
      let __t ← Pion.Array.length self.slots
      Aeneas.Std.Result.ok (Decidable.decide (src < __t))
    else
      Aeneas.Std.Result.ok Bool.false
  let __t_3 ← do
    if (__t_1 && (Decidable.decide (dst >= 0#i32))) then
      let __t_2 ← Pion.Array.length self.slots
      Aeneas.Std.Result.ok (Decidable.decide (dst < __t_2))
    else
      Aeneas.Std.Result.ok Bool.false
  if (!__t_3) then
    Aeneas.Std.Result.ok ((Pion.Res.Err 1#i32 : (Pion.Res Unit Aeneas.Std.I32)), self)
  else
    let __t_4 ← Pion.Array.get self.slots dst
    let __t_5 ← captable.cap_is_null __t_4
    if (!__t_5) then
      Aeneas.Std.Result.ok ((Pion.Res.Err 2#i32 : (Pion.Res Unit Aeneas.Std.I32)), self)
    else
      let __t_6 ← Pion.Array.get self.slots src
      match __t_6 with
      | .Endpoint _ can_send can_recv =>
        let __t_8 := dst
        let __t_9 ← Pion.Array.set self.slots __t_8 (captable.Cap.Endpoint new_badge (can_send && allow_send) (can_recv && allow_recv))
        let self1 := { self with slots := __t_9 }
        let self2 := { self1 with count := (Pion.I32.add self1.count 1#i32) }
        Aeneas.Std.Result.ok ((Pion.Res.Ok () : (Pion.Res Unit Aeneas.Std.I32)), self2)
      | _ =>
        Aeneas.Std.Result.ok ((Pion.Res.Err 3#i32 : (Pion.Res Unit Aeneas.Std.I32)), self)

/-- `fn:captable::CapTable::delete` -/
def CapTable.delete (self : captable.CapTable) (slot : Aeneas.Std.I32) :
    Aeneas.Std.Result ((Pion.Res Unit Aeneas.Std.I32) × captable.CapTable) := do
  let __t_1 ← do
    if slot >= 0#i32 then
      let __t ← Pion.Array.length self.slots
      Aeneas.Std.Result.ok (Decidable.decide (slot < __t))
    else
      Aeneas.Std.Result.ok Bool.false
  if (!__t_1) then
    Aeneas.Std.Result.ok ((Pion.Res.Err 1#i32 : (Pion.Res Unit Aeneas.Std.I32)), self)
  else
    let __t_2 ← Pion.Array.get self.slots slot
    let __t_3 ← captable.cap_is_null __t_2
    if (!(!__t_3)) then
      Aeneas.Std.Result.ok ((Pion.Res.Err 3#i32 : (Pion.Res Unit Aeneas.Std.I32)), self)
    else
      let __t_4 := slot
      let __t_5 ← Pion.Array.set self.slots __t_4 captable.Cap.Null
      let self1 := { self with slots := __t_5 }
      let self2 := { self1 with count := (Pion.I32.sub self1.count 1#i32) }
      Aeneas.Std.Result.ok ((Pion.Res.Ok () : (Pion.Res Unit Aeneas.Std.I32)), self2)

def CapTable.revoke_badge_loop0.body (n : Aeneas.Std.I32) (badge : Aeneas.Std.U64) (i : Aeneas.Std.I32) (self : captable.CapTable) (revoked : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × captable.CapTable × Aeneas.Std.I32) (Aeneas.Std.I32 × captable.CapTable × Aeneas.Std.I32)) := do
  if i < n then
    let __t_1 ← Pion.Array.get self.slots i
    let __t_2 ← captable.cap_has_badge __t_1 badge
    let (self1, revoked1) ← do
      if __t_2 then
        let __t_3 := i
        let __t_4 ← Pion.Array.set self.slots __t_3 captable.Cap.Null
        let self2 := { self with slots := __t_4 }
        let self3 := { self2 with count := (Pion.I32.sub self2.count 1#i32) }
        let revoked2 := (Pion.I32.add revoked 1#i32)
        Aeneas.Std.Result.ok (self3, revoked2)
      else
        Aeneas.Std.Result.ok (self, revoked)
    let i1 := (Pion.I32.add i 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (i1, self1, revoked1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (i, self, revoked))

def CapTable.revoke_badge_loop0 (n : Aeneas.Std.I32) (badge : Aeneas.Std.U64) (i : Aeneas.Std.I32) (self : captable.CapTable) (revoked : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × captable.CapTable × Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun (i, self, revoked) => captable.CapTable.revoke_badge_loop0.body n badge i self revoked) (i, self, revoked)

/-- `fn:captable::CapTable::revoke_badge` -/
def CapTable.revoke_badge (self : captable.CapTable) (badge : Aeneas.Std.U64) :
    Aeneas.Std.Result (Aeneas.Std.I32 × captable.CapTable) := do
  let n ← Pion.Array.length self.slots
  let i := 0#i32
  let revoked := 0#i32
  let (i1, self1, revoked1) ← captable.CapTable.revoke_badge_loop0 n badge i self revoked
  Aeneas.Std.Result.ok (revoked1, self1)

end captable
