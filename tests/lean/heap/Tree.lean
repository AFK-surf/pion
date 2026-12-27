/-
Programs as data that Lean can run. `exec.py` compiles `PionLean/Sem/Rt.lean` and the output of
`pionc extract-lean` against this `ITree` instead of the coinductive one, whose `iter` has no
executable form; the rest of their text stays the same.
-/
import Aeneas.Data.Coinductive.Effect

namespace HeapExec
open Aeneas.Data.Coinductive (Effect)

inductive ITree (E : Effect.{0}) (R : Type) : Type where
  | ret (r : R)
  | div
  /-- One more round of a loop. -/
  | wait (k : Unit → ITree E R)
  | vis (i : E.I) (k : E.O i → ITree E R)

namespace ITree
variable {E : Effect.{0}} {R S : Type}

instance : Inhabited (ITree E R) := ⟨div⟩

def bind : ITree E R → (R → ITree E S) → ITree E S
  | ret r, f => f r
  | div, _ => div
  | wait k, f => wait fun u => (k u).bind f
  | vis i k, f => vis i fun o => (k o).bind f

instance : Monad (ITree E) where
  pure := ret
  bind := bind

partial def iter (t : R → ITree E (R ⊕ S)) (a : R) : ITree E S :=
  wait fun _ => (t a).bind fun
    | .inl a => iter t a
    | .inr b => ret b

end ITree
end HeapExec
