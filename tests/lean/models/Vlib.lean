import PionLean
/-!
The pure model of what the proofs use of `tests/lean/algos/vlib`: `PionProofs.VlibRefine` proves that the program
which `pionc extract-lean` gives (`Px.vlib`) refines it.
-/
open Aeneas Aeneas.Std Result ControlFlow Error Pion
set_option linter.dupNamespace false

namespace vlib

/-- `fn:vlib::safe_div` -/
def safe_div (a : Aeneas.Std.I32) (b : Aeneas.Std.I32) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  let __t ← Pion.I32.div a b
  Aeneas.Std.Result.ok __t

end vlib
