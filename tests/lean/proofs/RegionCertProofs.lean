import Models.RegionCertCore

open Aeneas.Std Result
open region_cert_core

namespace PionProofs.RegionCert

/--
The frontend projects concrete values to non-Send Region nodes. The worklist
propagates borrowed masks towards parents, and escape depth and guarded
membership towards children. The path theorems take a settled snapshot: these
edge invariants form the interface between the worklist and the extracted
store verdict. A Send cutoff means no edge is inserted into this graph.
-/
structure Region (Node : Type) where
  edge : Node → Node → Prop
  outside : Node → Bool
  borrows : Node → Bool
  guarded : Node → Bool
  sameGuard : Node → Bool
  unique : Node → Bool

inductive Path {Node : Type} (edge : Node → Node → Prop) : Node → Node → Prop where
  | same (n : Node) : Path edge n n
  | cons : edge a b → Path edge b c → Path edge a c

/-- One lock bit is selected per outward query. This is the projection used
both before insertion and by the settle pass after the graph changes. -/
def OutwardChecked {Node : Type} (g : Region Node) : Prop :=
  ∀ n, reg_link_store false false (g.outside n) (g.borrows n) false false false = ok 0#i32

private theorem outwardVerdict {dst src : Bool} :
    reg_link_store false false dst src false false false = ok 0#i32 →
    dst = true → src = false := by
  cases dst <;> cases src <;> simp [reg_link_store]

private theorem borrowedAlong {Node : Type} {g : Region Node}
    (flows : ∀ a b, g.edge a b → g.borrows b = true → g.borrows a = true)
    {a b : Node} (path : Path g.edge a b) (borrowed : g.borrows b = true) :
    g.borrows a = true := by
  induction path with
  | same => exact borrowed
  | cons edge _ ih => exact flows _ _ edge (ih borrowed)

theorem reg_link_store_no_outward_escape {Node : Type} {g : Region Node}
    (checked : OutwardChecked g)
    (flows : ∀ a b, g.edge a b → g.borrows b = true → g.borrows a = true)
    {a b : Node} (path : Path g.edge a b) (outside : g.outside a = true) :
    g.borrows b = false := by
  have root := outwardVerdict (checked a) outside
  cases h : g.borrows b with
  | false => rfl
  | true =>
    have borrowed := borrowedAlong flows path h
    simp [root] at borrowed

/-- Incoming non-Send edges were checked at the write. Alias summaries for
the lock and the source refer to the same guard. A continued path through the
new child is checked by the same predicate on its outgoing edges. -/
def InwardChecked {Node : Type} (g : Region Node) : Prop :=
  ∀ a b, g.edge a b →
    reg_link_store false false false false (g.guarded a) (g.sameGuard b) (g.unique b) = ok 0#i32

private theorem inwardVerdict {sameGuard unique : Bool} :
    reg_link_store false false false false true sameGuard unique = ok 0#i32 →
    sameGuard = true ∨ unique = true := by
  cases sameGuard <;> cases unique <;> simp [reg_link_store]

theorem reg_link_store_no_inward_alias {Node : Type} {g : Region Node} {a b : Node}
    (checked : InwardChecked g)
    (flows : ∀ u v, g.edge u v → g.guarded u = true → g.guarded v = true)
    (root : g.guarded a = true)
    (rootLocal : g.sameGuard a = true ∨ g.unique a = true)
    (path : Path g.edge a b) :
    g.sameGuard b = true ∨ g.unique b = true := by
  induction path with
  | same => exact rootLocal
  | cons edge _ ih =>
    have pass := checked _ _ edge
    rw [root] at pass
    exact ih (flows _ _ edge root) (inwardVerdict pass)

theorem reg_replace_with_linear_conservation {keeps sharesNew fresh sharesRet : Bool}
    (accepted : reg_check_replace_with_leaf keeps sharesNew fresh sharesRet = ok 0#i32) :
    (keeps = true → sharesRet = false) ∧ (keeps = false → sharesNew = false ∧ fresh = true) := by
  cases keeps <;> cases sharesNew <;> cases fresh <;> cases sharesRet <;>
    simp [reg_check_replace_with_leaf] at accepted ⊢

end PionProofs.RegionCert
