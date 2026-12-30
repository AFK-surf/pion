import PionProofs.QbeTvReps
import Px.QbeTv.M0
import Px.QbeTv.M1
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
theorem _root_.Px.qbe_tv.unop_ext_bits.ref {H : Heap} {op : _root_.qbe_tv.UnOp}   :
    Refines Γ H (_root_.qbe_tv.unop_ext_bits op) (Px.qbe_tv.unop_ext_bits op) (Ok .none .none H) := by
  unfold _root_.qbe_tv.unop_ext_bits Px.qbe_tv.unop_ext_bits; prefine
theorem _root_.Px.qbe_tv.unop_ext_signed.ref {H : Heap} {op : _root_.qbe_tv.UnOp}   :
    Refines Γ H (_root_.qbe_tv.unop_ext_signed op) (Px.qbe_tv.unop_ext_signed op) (Ok .none .none H) := by
  unfold _root_.qbe_tv.unop_ext_signed Px.qbe_tv.unop_ext_signed; prefine
theorem _root_.Px.qbe_tv.swap_cmp.ref {H : Heap} {op : _root_.qbe_tv.BinOp}   :
    Refines Γ H (_root_.qbe_tv.swap_cmp op) (Px.qbe_tv.swap_cmp op) (Ok .none .none H) := by
  unfold _root_.qbe_tv.swap_cmp Px.qbe_tv.swap_cmp; prefine
theorem _root_.Px.qbe_tv.binop_commutes.ref {H : Heap} {op : _root_.qbe_tv.BinOp}   :
    Refines Γ H (_root_.qbe_tv.binop_commutes op) (Px.qbe_tv.binop_commutes op) (Ok .none .none H) := by
  unfold _root_.qbe_tv.binop_commutes Px.qbe_tv.binop_commutes; prefine
theorem _root_.Px.qbe_tv.binop_cmp_cls.ref {H : Heap} {op : _root_.qbe_tv.BinOp} {dflt : _root_.qbe_tv.Cls}   :
    Refines Γ H (_root_.qbe_tv.binop_cmp_cls op dflt) (Px.qbe_tv.binop_cmp_cls op dflt) (Ok .none .none H) := by
  unfold _root_.qbe_tv.binop_cmp_cls Px.qbe_tv.binop_cmp_cls; prefine
theorem _root_.Px.qbe_tv.binop_is_shift.ref {H : Heap} {op : _root_.qbe_tv.BinOp}   :
    Refines Γ H (_root_.qbe_tv.binop_is_shift op) (Px.qbe_tv.binop_is_shift op) (Ok .none .none H) := by
  unfold _root_.qbe_tv.binop_is_shift Px.qbe_tv.binop_is_shift; prefine
theorem _root_.Px.qbe_tv.is_assoc_op.ref {H : Heap} {op : _root_.qbe_tv.BinOp}   :
    Refines Γ H (_root_.qbe_tv.is_assoc_op op) (Px.qbe_tv.is_assoc_op op) (Ok .none .none H) := by
  unfold _root_.qbe_tv.is_assoc_op Px.qbe_tv.is_assoc_op; prefine
theorem _root_.Px.qbe_tv.is_ring_op.ref {H : Heap} {op : _root_.qbe_tv.BinOp}   :
    Refines Γ H (_root_.qbe_tv.is_ring_op op) (Px.qbe_tv.is_ring_op op) (Ok .none .none H) := by
  unfold _root_.qbe_tv.is_ring_op Px.qbe_tv.is_ring_op; prefine
theorem _root_.Px.qbe_tv.blk_mentions_table.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {blk : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.blk_mentions_table vg blk) (Px.qbe_tv.blk_mentions_table vg' blk) (Ok .none .none H) := by
  unfold _root_.qbe_tv.blk_mentions_table Px.qbe_tv.blk_mentions_table; prefine
theorem _root_.Px.qbe_tv.mask_ext_op.ref {H : Heap} {cls : _root_.qbe_tv.Cls} {y : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.mask_ext_op cls y) (Px.qbe_tv.mask_ext_op cls y) (Ok .none .none H) := by
  unfold _root_.qbe_tv.mask_ext_op Px.qbe_tv.mask_ext_op; prefine
theorem _root_.Px.qbe_tv.is_trapping_binop.ref {H : Heap} {op : _root_.qbe_tv.BinOp}   :
    Refines Γ H (_root_.qbe_tv.is_trapping_binop op) (Px.qbe_tv.is_trapping_binop op) (Ok .none .none H) := by
  unfold _root_.qbe_tv.is_trapping_binop Px.qbe_tv.is_trapping_binop; prefine
theorem _root_.Px.qbe_tv.unop_arg_cls.ref {H : Heap} {op : _root_.qbe_tv.UnOp} {cls : _root_.qbe_tv.Cls}   :
    Refines Γ H (_root_.qbe_tv.unop_arg_cls op cls) (Px.qbe_tv.unop_arg_cls op cls) (Ok .none .none H) := by
  unfold _root_.qbe_tv.unop_arg_cls Px.qbe_tv.unop_arg_cls; prefine
end QbeTvRef
