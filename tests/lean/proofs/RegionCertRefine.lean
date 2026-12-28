import PionLean.Refine
import Models.RegionCertCore
import Px.RegionCertCore
/-! `compiler/src/core/region_cert_core.pion` refines its model. -/
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 1000000

set_option Elab.async false
set_option linter.unusedVariables false
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace RegionCertCoreRef
variable {Γ : Ctx}
theorem _root_.Px.region_cert_core.reg_link_store.ref {H : Heap} {dst_send : Bool} {src_send : Bool} {dst_outside_lock : Bool} {src_borrows_lock : Bool} {dst_guarded : Bool} {src_same_guard : Bool} {src_unique : Bool}   :
    Refines Γ H (_root_.region_cert_core.reg_link_store dst_send src_send dst_outside_lock src_borrows_lock dst_guarded src_same_guard src_unique) (Px.region_cert_core.reg_link_store dst_send src_send dst_outside_lock src_borrows_lock dst_guarded src_same_guard src_unique) (Ok .none .none H) := by
  unfold _root_.region_cert_core.reg_link_store Px.region_cert_core.reg_link_store; prefine
theorem _root_.Px.region_cert_core.reg_check_replace_with_leaf.ref {H : Heap} {keeps_param : Bool} {new_v_shares_lock : Bool} {new_v_is_fresh_ok : Bool} {ret_v_shares_lock : Bool}   :
    Refines Γ H (_root_.region_cert_core.reg_check_replace_with_leaf keeps_param new_v_shares_lock new_v_is_fresh_ok ret_v_shares_lock) (Px.region_cert_core.reg_check_replace_with_leaf keeps_param new_v_shares_lock new_v_is_fresh_ok ret_v_shares_lock) (Ok .none .none H) := by
  unfold _root_.region_cert_core.reg_check_replace_with_leaf Px.region_cert_core.reg_check_replace_with_leaf; prefine
end RegionCertCoreRef
