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
theorem _root_.Px.qbe_tv.vg_new.ref {H : Heap}    :
    Refines Γ H (_root_.qbe_tv.vg_new ) (Px.qbe_tv.vg_new ) (Ok .none .none H) := by
  unfold _root_.qbe_tv.vg_new Px.qbe_tv.vg_new; prefine
theorem _root_.Px.qbe_tv.sym_node_eq.ref {H : Heap} {a : _root_.qbe_tv.SymNode} {b : _root_.qbe_tv.SymNode}   :
    Refines Γ H (_root_.qbe_tv.sym_node_eq a b) (Px.qbe_tv.sym_node_eq a b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.sym_node_eq Px.qbe_tv.sym_node_eq; prefine
theorem _root_.Px.qbe_tv.cls_tag.ref {H : Heap} {c : _root_.qbe_tv.Cls}   :
    Refines Γ H (_root_.qbe_tv.cls_tag c) (Px.qbe_tv.cls_tag c) (Ok .none .none H) := by
  unfold _root_.qbe_tv.cls_tag Px.qbe_tv.cls_tag; prefine
theorem _root_.Px.qbe_tv.unop_tag.ref {H : Heap} {op : _root_.qbe_tv.UnOp}   :
    Refines Γ H (_root_.qbe_tv.unop_tag op) (Px.qbe_tv.unop_tag op) (Ok .none .none H) := by
  unfold _root_.qbe_tv.unop_tag Px.qbe_tv.unop_tag; prefine
theorem _root_.Px.qbe_tv.hash_mix.ref {H : Heap} {h : Aeneas.Std.I32} {x : Aeneas.Std.I32}   :
    Refines Γ H (_root_.qbe_tv.hash_mix h x) (Px.qbe_tv.hash_mix h x) (Ok .none .none H) := by
  unfold _root_.qbe_tv.hash_mix Px.qbe_tv.hash_mix; prefine
theorem _root_.Px.qbe_tv.vg_valid.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {v : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_valid vg v) (Px.qbe_tv.vg_valid vg' v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.vg_valid Px.qbe_tv.vg_valid; prefine
theorem _root_.Px.qbe_tv.mask_cls.ref {H : Heap} {cls : _root_.qbe_tv.Cls} {v : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.mask_cls cls v) (Px.qbe_tv.mask_cls cls v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.mask_cls Px.qbe_tv.mask_cls; prefine
theorem _root_.Px.qbe_tv.sext32.ref {H : Heap} {v : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.sext32 v) (Px.qbe_tv.sext32 v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.sext32 Px.qbe_tv.sext32; prefine
theorem _root_.Px.qbe_tv.shift_amount.ref {H : Heap} {cls : _root_.qbe_tv.Cls} {b : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.shift_amount cls b) (Px.qbe_tv.shift_amount cls b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.shift_amount Px.qbe_tv.shift_amount; prefine
theorem _root_.Px.qbe_tv.popcnt64.ref {H : Heap} {v : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.popcnt64 v) (Px.qbe_tv.popcnt64 v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.popcnt64 Px.qbe_tv.popcnt64; prefine
theorem _root_.Px.qbe_tv.bswap32.ref {H : Heap} {v : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.bswap32 v) (Px.qbe_tv.bswap32 v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.bswap32 Px.qbe_tv.bswap32; prefine
theorem _root_.Px.qbe_tv.bool_u64.ref {H : Heap} {b : Bool}   :
    Refines Γ H (_root_.qbe_tv.bool_u64 b) (Px.qbe_tv.bool_u64 b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.bool_u64 Px.qbe_tv.bool_u64; prefine
theorem _root_.Px.qbe_tv.cls_bits.ref {H : Heap} {cls : _root_.qbe_tv.Cls}   :
    Refines Γ H (_root_.qbe_tv.cls_bits cls) (Px.qbe_tv.cls_bits cls) (Ok .none .none H) := by
  unfold _root_.qbe_tv.cls_bits Px.qbe_tv.cls_bits; prefine
theorem _root_.Px.qbe_tv.is_signed_div.ref {H : Heap} {op : _root_.qbe_tv.BinOp}   :
    Refines Γ H (_root_.qbe_tv.is_signed_div op) (Px.qbe_tv.is_signed_div op) (Ok .none .none H) := by
  unfold _root_.qbe_tv.is_signed_div Px.qbe_tv.is_signed_div; prefine
theorem _root_.Px.qbe_tv.int_min_of.ref {H : Heap} {cls : _root_.qbe_tv.Cls}   :
    Refines Γ H (_root_.qbe_tv.int_min_of cls) (Px.qbe_tv.int_min_of cls) (Ok .none .none H) := by
  unfold _root_.qbe_tv.int_min_of Px.qbe_tv.int_min_of; prefine
theorem _root_.Px.qbe_tv.low_mask_bits.ref {H : Heap} {y : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.low_mask_bits y) (Px.qbe_tv.low_mask_bits y) (Ok .none .none H) := by
  unfold _root_.qbe_tv.low_mask_bits Px.qbe_tv.low_mask_bits; prefine
theorem _root_.Px.qbe_tv.binop_is_cmp.ref {H : Heap} {op : _root_.qbe_tv.BinOp}   :
    Refines Γ H (_root_.qbe_tv.binop_is_cmp op) (Px.qbe_tv.binop_is_cmp op) (Ok .none .none H) := by
  unfold _root_.qbe_tv.binop_is_cmp Px.qbe_tv.binop_is_cmp; prefine
end QbeTvRef
