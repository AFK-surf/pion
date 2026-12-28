import PionLean.Refine
import Models.Algos
import Pt.Algos
/-! Faults that `PionLean.Audit.audit` has to find in models (`PionProofs.AuditFinds`). Only that imports this. -/
open PionLean.Sem

namespace audit_faults

axiom truth : False
axiom also : False
axiom and_also : False

/-- A model that no theorem ties to a program. -/
def no_ref (n : Nat) : Aeneas.Std.Result Nat := pure n
private def unseen (n : Nat) : Aeneas.Std.Result Nat := pure n

/-- A model whose `ref` says nothing of it. -/
def empty_ref (n : Nat) : Aeneas.Std.Result Nat := pure n
theorem _root_.Px.audit_faults.empty_ref.ref : True := trivial

/-- A model whose `ref` is not proved. -/
def taken (n : Nat) : Aeneas.Std.Result Nat := pure n
axiom _root_.Px.audit_faults.taken.ref : True

/-- Not only a constructor of the translation. -/
abbrev not_all (x y : Aeneas.Std.I32) : Pt.algos.Point := Pt.algos.Point.mk y x

structure Cell where
  n : Nat
deriving BEq, Ord

/-! Named like a loop, but of no function, of one that does not use it, of one elsewhere, and of a type. -/
def no_loop0 (n : Nat) : Aeneas.Std.Result Nat := pure n
def empty_ref_loop0 (n : Nat) : Aeneas.Std.Result Nat := pure n
def _root_.algos.swap_loop0 (n : Nat) : Aeneas.Std.Result Nat := pure n
def Cell_loop0 (n : Nat) : Aeneas.Std.Result Nat := pure n

/-! Named like what Lean makes of a type. -/
def Cell.ctorElim (n : Nat) : Aeneas.Std.Result Nat := pure n
def Cell.mk.more (n : Nat) : Aeneas.Std.Result Nat := pure n

/-! In an instance, or of its name. -/
class Holds where
  in_class : Nat → Aeneas.Std.Result Nat
instance holds : Holds := ⟨pure⟩
instance in_inst : Inhabited (Nat → Aeneas.Std.Result Nat) := ⟨pure⟩
def cell_inst.part (n : Nat) : Nat := n
instance cell_inst : Inhabited Cell := ⟨⟨cell_inst.part 0⟩⟩

instance adds : HAdd Cell Cell Cell := ⟨fun x _ => x⟩

/-! Loops of what is no function. -/
def kind_loop0 (n : Nat) : Aeneas.Std.Result Nat := pure n
def kind : Type := let _ := kind_loop0; Nat
def same_loop0 (n : Nat) : Bool := n = 0
instance same : BEq Cell := ⟨fun x _ => same_loop0 x.n⟩

/-! Models of which nothing can be proved. -/
partial def runs (n : Nat) : Aeneas.Std.Result Nat := runs (n + 1)
opaque sealed (n : Nat) : Aeneas.Std.Result Nat

private instance hidden : Rep Cell Nat where
  rel _ _ x n := x.n = n
  mono _ h := h
  frame _ h := h

end audit_faults
