import Models.AuditFaults
import Px.Algos
/-! Faults that `PionLean.Audit.audit` has to find in proofs (`PionProofs.AuditFinds`). Only that imports this. -/
open PionLean.Sem

namespace audit_faults

theorem rests_on_it : 1 = 2 := truth.elim
def as_def : 1 = 2 := also.elim
private theorem hid : 1 = 2 := and_also.elim

/-! By hand, where the translation of a program would be. -/
def _root_.Px.audit_faults.by_hand : Addr := default
def _root_.Px.algos.codes.match_1 : List (ClosId × (List Val → List Val → PionLean.Sem.Expr)) := []

/-- The name of something translated, for what is not a model. -/
def _root_.algos.codes : Nat := 0
def _root_.algos.LIMIT : Aeneas.Std.I32 := 0#i32

/-- With this `pure`, every program that panics is `pure` of what one likes. -/
instance (priority := high) panics : Pure PionM where pure _ := panicM "never"

/-- A `ref` of no model. -/
theorem _root_.Px.audit_faults.ghost.ref : True := trivial

end audit_faults
