import PionLean
import Pt.RegionCertCore
/-!
The pure model of `compiler/src/core/region_cert_core.pion` that the proofs in `tests/lean/proofs` are about: every function is a `Result`
over plain values. It is kept by hand next to the program, and `PionProofs.RegionCertRefine` proves that the program
which `pionc extract-lean` gives (`Px.region_cert_core`) refines it.
-/
open Aeneas Aeneas.Std Result ControlFlow Error Pion
set_option linter.dupNamespace false
set_option linter.unusedVariables false
set_option maxHeartbeats 1000000
set_option maxRecDepth 2048

namespace region_cert_core



/-- `fn:region_cert_core::reg_link_store` -/
def reg_link_store (dst_send : Bool) (src_send : Bool) (dst_outside_lock : Bool) (src_borrows_lock : Bool) (dst_guarded : Bool) (src_same_guard : Bool) (src_unique : Bool) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  if (dst_send || src_send) then
    Aeneas.Std.Result.ok 0#i32
  else
    if ((dst_guarded && (!src_same_guard)) && (!src_unique)) then
      Aeneas.Std.Result.ok 2#i32
    else
      if (dst_outside_lock && src_borrows_lock) then
        Aeneas.Std.Result.ok 1#i32
      else
        Aeneas.Std.Result.ok 0#i32

/-- `fn:region_cert_core::reg_check_replace_with_leaf` -/
def reg_check_replace_with_leaf (keeps_param : Bool) (new_v_shares_lock : Bool) (new_v_is_fresh_ok : Bool) (ret_v_shares_lock : Bool) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  Aeneas.Std.Result.ok (if keeps_param then (if ret_v_shares_lock then 2#i32 else 0#i32) else (if (new_v_shares_lock || (!new_v_is_fresh_ok)) then 1#i32 else 0#i32))

end region_cert_core
