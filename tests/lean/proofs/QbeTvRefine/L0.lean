import PionProofs.QbeTvReps
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.codes]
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
theorem _root_.Px.qbe_tv.binop_tag.ref {H : Heap} {op : _root_.qbe_tv.BinOp}   :
    Refines Γ H (_root_.qbe_tv.binop_tag op) (Px.qbe_tv.binop_tag op) (Ok .none .none H) := by
  unfold _root_.qbe_tv.binop_tag Px.qbe_tv.binop_tag; prefine
theorem _root_.Px.qbe_tv.hash_mix.ref {H : Heap} {h : Aeneas.Std.I32} {x : Aeneas.Std.I32}   :
    Refines Γ H (_root_.qbe_tv.hash_mix h x) (Px.qbe_tv.hash_mix h x) (Ok .none .none H) := by
  unfold _root_.qbe_tv.hash_mix Px.qbe_tv.hash_mix; prefine
theorem _root_.Px.qbe_tv.sym_node_hash.ref {H : Heap} {n : _root_.qbe_tv.SymNode}   :
    Refines Γ H (_root_.qbe_tv.sym_node_hash n) (Px.qbe_tv.sym_node_hash n) (Ok .none .none H) := by
  unfold _root_.qbe_tv.sym_node_hash Px.qbe_tv.sym_node_hash; prefine
theorem _root_.Px.qbe_tv.vg_build_buckets.ref {H : Heap} {F_nodes : Locs} {nodes : (Pion.Array _root_.qbe_tv.SymNode)} {nodes' : _} {cap : Aeneas.Std.I32} (h_nodes : H.rep F_nodes nodes nodes')  :
    Refines Γ H (_root_.qbe_tv.vg_build_buckets nodes cap) (Px.qbe_tv.vg_build_buckets nodes' cap) (Ok .none .none H) := by
  unfold _root_.qbe_tv.vg_build_buckets Px.qbe_tv.vg_build_buckets; prefine
theorem _root_.Px.qbe_tv.vg_intern.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {n : _root_.qbe_tv.SymNode} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_intern vg n) (Px.qbe_tv.vg_intern vg' n) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.vg_intern Px.qbe_tv.vg_intern; prefine
theorem _root_.Px.qbe_tv.vg_valid.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {v : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_valid vg v) (Px.qbe_tv.vg_valid vg' v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.vg_valid Px.qbe_tv.vg_valid; prefine
theorem _root_.Px.qbe_tv.vg_cls.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {v : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_cls vg v) (Px.qbe_tv.vg_cls vg' v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.vg_cls Px.qbe_tv.vg_cls; prefine
theorem _root_.Px.qbe_tv.mask_cls.ref {H : Heap} {cls : _root_.qbe_tv.Cls} {v : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.mask_cls cls v) (Px.qbe_tv.mask_cls cls v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.mask_cls Px.qbe_tv.mask_cls; prefine
theorem _root_.Px.qbe_tv.vg_const.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {v : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_const vg v) (Px.qbe_tv.vg_const vg' v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.vg_const Px.qbe_tv.vg_const; prefine
theorem _root_.Px.qbe_tv.vg_is_const.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {v : Aeneas.Std.I32} {x : Aeneas.Std.U64} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_is_const vg v x) (Px.qbe_tv.vg_is_const vg' v x) (Ok .none .none H) := by
  unfold _root_.qbe_tv.vg_is_const Px.qbe_tv.vg_is_const; prefine
theorem _root_.Px.qbe_tv.vg_konst.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {cls : _root_.qbe_tv.Cls} {v : Aeneas.Std.U64} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_konst vg cls v) (Px.qbe_tv.vg_konst vg' cls v) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.vg_konst Px.qbe_tv.vg_konst; prefine
theorem _root_.Px.qbe_tv.vg_is_effect_leaf.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {v : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_is_effect_leaf vg v) (Px.qbe_tv.vg_is_effect_leaf vg' v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.vg_is_effect_leaf Px.qbe_tv.vg_is_effect_leaf; prefine
theorem _root_.Px.qbe_tv.vg_is_phi_of.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {v : Aeneas.Std.I32} {blk : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_is_phi_of vg v blk) (Px.qbe_tv.vg_is_phi_of vg' v blk) (Ok .none .none H) := by
  unfold _root_.qbe_tv.vg_is_phi_of Px.qbe_tv.vg_is_phi_of; prefine
theorem _root_.Px.qbe_tv.sext32.ref {H : Heap} {v : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.sext32 v) (Px.qbe_tv.sext32 v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.sext32 Px.qbe_tv.sext32; prefine
theorem _root_.Px.qbe_tv.as_signed.ref {H : Heap} {cls : _root_.qbe_tv.Cls} {v : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.as_signed cls v) (Px.qbe_tv.as_signed cls v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.as_signed Px.qbe_tv.as_signed; prefine
theorem _root_.Px.qbe_tv.shift_amount.ref {H : Heap} {cls : _root_.qbe_tv.Cls} {b : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.shift_amount cls b) (Px.qbe_tv.shift_amount cls b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.shift_amount Px.qbe_tv.shift_amount; prefine
theorem _root_.Px.qbe_tv.popcnt64.ref {H : Heap} {v : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.popcnt64 v) (Px.qbe_tv.popcnt64 v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.popcnt64 Px.qbe_tv.popcnt64; prefine
theorem _root_.Px.qbe_tv.ctz_cls.ref {H : Heap} {cls : _root_.qbe_tv.Cls} {v : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.ctz_cls cls v) (Px.qbe_tv.ctz_cls cls v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.ctz_cls Px.qbe_tv.ctz_cls; prefine
theorem _root_.Px.qbe_tv.clz_cls.ref {H : Heap} {cls : _root_.qbe_tv.Cls} {v : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.clz_cls cls v) (Px.qbe_tv.clz_cls cls v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.clz_cls Px.qbe_tv.clz_cls; prefine
theorem _root_.Px.qbe_tv.bswap32.ref {H : Heap} {v : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.bswap32 v) (Px.qbe_tv.bswap32 v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.bswap32 Px.qbe_tv.bswap32; prefine
theorem _root_.Px.qbe_tv.bswap_cls.ref {H : Heap} {cls : _root_.qbe_tv.Cls} {v : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.bswap_cls cls v) (Px.qbe_tv.bswap_cls cls v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.bswap_cls Px.qbe_tv.bswap_cls; prefine
theorem _root_.Px.qbe_tv.bool_u64.ref {H : Heap} {b : Bool}   :
    Refines Γ H (_root_.qbe_tv.bool_u64 b) (Px.qbe_tv.bool_u64 b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.bool_u64 Px.qbe_tv.bool_u64; prefine
theorem _root_.Px.qbe_tv.eval_un_const.ref {H : Heap} {cls : _root_.qbe_tv.Cls} {op : _root_.qbe_tv.UnOp} {v : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.eval_un_const cls op v) (Px.qbe_tv.eval_un_const cls op v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.eval_un_const Px.qbe_tv.eval_un_const; prefine
theorem _root_.Px.qbe_tv.cls_bits.ref {H : Heap} {cls : _root_.qbe_tv.Cls}   :
    Refines Γ H (_root_.qbe_tv.cls_bits cls) (Px.qbe_tv.cls_bits cls) (Ok .none .none H) := by
  unfold _root_.qbe_tv.cls_bits Px.qbe_tv.cls_bits; prefine
theorem _root_.Px.qbe_tv.is_signed_div.ref {H : Heap} {op : _root_.qbe_tv.BinOp}   :
    Refines Γ H (_root_.qbe_tv.is_signed_div op) (Px.qbe_tv.is_signed_div op) (Ok .none .none H) := by
  unfold _root_.qbe_tv.is_signed_div Px.qbe_tv.is_signed_div; prefine
theorem _root_.Px.qbe_tv.all_ones.ref {H : Heap} {cls : _root_.qbe_tv.Cls}   :
    Refines Γ H (_root_.qbe_tv.all_ones cls) (Px.qbe_tv.all_ones cls) (Ok .none .none H) := by
  unfold _root_.qbe_tv.all_ones Px.qbe_tv.all_ones; prefine
theorem _root_.Px.qbe_tv.int_min_of.ref {H : Heap} {cls : _root_.qbe_tv.Cls}   :
    Refines Γ H (_root_.qbe_tv.int_min_of cls) (Px.qbe_tv.int_min_of cls) (Ok .none .none H) := by
  unfold _root_.qbe_tv.int_min_of Px.qbe_tv.int_min_of; prefine
theorem _root_.Px.qbe_tv.is_safe_div_const.ref {H : Heap} {cls : _root_.qbe_tv.Cls} {op : _root_.qbe_tv.BinOp} {lhs_const : (Option Aeneas.Std.U64)} {rhs_val : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.is_safe_div_const cls op lhs_const rhs_val) (Px.qbe_tv.is_safe_div_const cls op lhs_const rhs_val) (Ok .none .none H) := by
  unfold _root_.qbe_tv.is_safe_div_const Px.qbe_tv.is_safe_div_const; prefine
theorem _root_.Px.qbe_tv.eval_bin_const.ref {H : Heap} {cls : _root_.qbe_tv.Cls} {op : _root_.qbe_tv.BinOp} {a0 : Aeneas.Std.U64} {b0 : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.eval_bin_const cls op a0 b0) (Px.qbe_tv.eval_bin_const cls op a0 b0) (Ok .none .none H) := by
  unfold _root_.qbe_tv.eval_bin_const Px.qbe_tv.eval_bin_const; prefine
theorem _root_.Px.qbe_tv.log2_exact.ref {H : Heap} {cls : _root_.qbe_tv.Cls} {y : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.log2_exact cls y) (Px.qbe_tv.log2_exact cls y) (Ok .none .none H) := by
  unfold _root_.qbe_tv.log2_exact Px.qbe_tv.log2_exact; prefine
theorem _root_.Px.qbe_tv.low_mask_bits.ref {H : Heap} {y : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.low_mask_bits y) (Px.qbe_tv.low_mask_bits y) (Ok .none .none H) := by
  unfold _root_.qbe_tv.low_mask_bits Px.qbe_tv.low_mask_bits; prefine
theorem _root_.Px.qbe_tv.binop_is_cmp.ref {H : Heap} {op : _root_.qbe_tv.BinOp}   :
    Refines Γ H (_root_.qbe_tv.binop_is_cmp op) (Px.qbe_tv.binop_is_cmp op) (Ok .none .none H) := by
  unfold _root_.qbe_tv.binop_is_cmp Px.qbe_tv.binop_is_cmp; prefine
inductive Calls_fits_bits : CallSpec → Prop
  | fits_bits {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {v : Aeneas.Std.I32} {w : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  : Calls_fits_bits { β := (Bool), id := "fn:qbe_tv::fits_bits", env := [], args := [Codec.encode vg', Codec.encode v, Codec.encode w], H := H, Q := fun ret' H' => ∃ ret, (_root_.qbe_tv.fits_bits vg v w) = .ok ret ∧ (Ok .none .none H) ret ret' H' }
theorem _root_.Px.qbe_tv.fits_bits.rref [k : Γ.Knows Calls_fits_bits] {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {v : Aeneas.Std.I32} {w : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.fits_bits vg v w) (Px.qbe_tv.fits_bits vg' v w) (Ok .none .none H) := k.ref (.fits_bits h_vg)
theorem _root_.Px.qbe_tv.fits_bits.body.ref [Γ.Knows Calls_fits_bits] {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {v : Aeneas.Std.I32} {w : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.fits_bits vg v w) (Px.qbe_tv.fits_bits.body vg' v w) (Ok .none .none H) := by
  unfold _root_.qbe_tv.fits_bits Px.qbe_tv.fits_bits.body; prefine
theorem Calls_fits_bits.known : Γ.Knows Calls_fits_bits := by
  refine Ctx.recur (cs := Px.qbe_tv.codes) fun s hs => ?_
  cases hs with
  | fits_bits h_vg => exact ⟨Px.qbe_tv.fits_bits.code, _, by simp [Px.qbe_tv.codes, Px.qbe_tv.«codes 0», Px.qbe_tv.«codes 1», Px.qbe_tv.«codes 2», Px.qbe_tv.«codes 3», Px.qbe_tv.«codes 4», Px.qbe_tv.«codes 5», Px.qbe_tv.«codes 6», Px.qbe_tv.«codes 7»], by
      simp only [Px.qbe_tv.fits_bits.code, decodeM, Codec.decode_encode, pionM_pure_bind], Px.qbe_tv.fits_bits.body.ref (Γ := Γ.know Calls_fits_bits) h_vg⟩
theorem _root_.Px.qbe_tv.fits_bits.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {v : Aeneas.Std.I32} {w : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.fits_bits vg v w) (Px.qbe_tv.fits_bits vg' v w) (Ok .none .none H) := (Calls_fits_bits.known (Γ := Γ)).ref (.fits_bits h_vg)
theorem _root_.Px.qbe_tv.is_bool_node.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {v : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.is_bool_node vg v) (Px.qbe_tv.is_bool_node vg' v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.is_bool_node Px.qbe_tv.is_bool_node; prefine
theorem _root_.Px.qbe_tv.unop_ext_bits.ref {H : Heap} {op : _root_.qbe_tv.UnOp}   :
    Refines Γ H (_root_.qbe_tv.unop_ext_bits op) (Px.qbe_tv.unop_ext_bits op) (Ok .none .none H) := by
  unfold _root_.qbe_tv.unop_ext_bits Px.qbe_tv.unop_ext_bits; prefine
theorem _root_.Px.qbe_tv.unop_ext_signed.ref {H : Heap} {op : _root_.qbe_tv.UnOp}   :
    Refines Γ H (_root_.qbe_tv.unop_ext_signed op) (Px.qbe_tv.unop_ext_signed op) (Ok .none .none H) := by
  unfold _root_.qbe_tv.unop_ext_signed Px.qbe_tv.unop_ext_signed; prefine
inductive Calls_vg_canon_un : CallSpec → Prop
  | vg_canon_un {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {cls : _root_.qbe_tv.Cls} {op : _root_.qbe_tv.UnOp} {a : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  : Calls_vg_canon_un { β := (I32 × (Obj Pt.qbe_tv.ValGraph)), id := "fn:qbe_tv::vg_canon_un", env := [], args := [Codec.encode vg', Codec.encode cls, Codec.encode op, Codec.encode a], H := H, Q := fun ret' H' => ∃ ret, (_root_.qbe_tv.vg_canon_un vg cls op a) = .ok ret ∧ (Ok F_vg F_vg H) ret ret' H' }
theorem _root_.Px.qbe_tv.vg_canon_un.rref [k : Γ.Knows Calls_vg_canon_un] {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {cls : _root_.qbe_tv.Cls} {op : _root_.qbe_tv.UnOp} {a : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_canon_un vg cls op a) (Px.qbe_tv.vg_canon_un vg' cls op a) (Ok F_vg F_vg H) := k.ref (.vg_canon_un h_vg)
theorem _root_.Px.qbe_tv.vg_canon_un.body.ref [Γ.Knows Calls_vg_canon_un] {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {cls : _root_.qbe_tv.Cls} {op : _root_.qbe_tv.UnOp} {a : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_canon_un vg cls op a) (Px.qbe_tv.vg_canon_un.body vg' cls op a) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.vg_canon_un Px.qbe_tv.vg_canon_un.body; prefine
theorem Calls_vg_canon_un.known : Γ.Knows Calls_vg_canon_un := by
  refine Ctx.recur (cs := Px.qbe_tv.codes) fun s hs => ?_
  cases hs with
  | vg_canon_un h_vg => exact ⟨Px.qbe_tv.vg_canon_un.code, _, by simp [Px.qbe_tv.codes, Px.qbe_tv.«codes 0», Px.qbe_tv.«codes 1», Px.qbe_tv.«codes 2», Px.qbe_tv.«codes 3», Px.qbe_tv.«codes 4», Px.qbe_tv.«codes 5», Px.qbe_tv.«codes 6», Px.qbe_tv.«codes 7»], by
      simp only [Px.qbe_tv.vg_canon_un.code, decodeM, Codec.decode_encode, pionM_pure_bind], Px.qbe_tv.vg_canon_un.body.ref (Γ := Γ.know Calls_vg_canon_un) h_vg⟩
theorem _root_.Px.qbe_tv.vg_canon_un.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {cls : _root_.qbe_tv.Cls} {op : _root_.qbe_tv.UnOp} {a : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_canon_un vg cls op a) (Px.qbe_tv.vg_canon_un vg' cls op a) (Ok F_vg F_vg H) := (Calls_vg_canon_un.known (Γ := Γ)).ref (.vg_canon_un h_vg)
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
theorem _root_.Px.qbe_tv.binop_arg_cls.ref {H : Heap} {op : _root_.qbe_tv.BinOp} {cls : _root_.qbe_tv.Cls} {n : Aeneas.Std.I32}   :
    Refines Γ H (_root_.qbe_tv.binop_arg_cls op cls n) (Px.qbe_tv.binop_arg_cls op cls n) (Ok .none .none H) := by
  unfold _root_.qbe_tv.binop_arg_cls Px.qbe_tv.binop_arg_cls; prefine
theorem _root_.Px.qbe_tv.is_assoc_op.ref {H : Heap} {op : _root_.qbe_tv.BinOp}   :
    Refines Γ H (_root_.qbe_tv.is_assoc_op op) (Px.qbe_tv.is_assoc_op op) (Ok .none .none H) := by
  unfold _root_.qbe_tv.is_assoc_op Px.qbe_tv.is_assoc_op; prefine
inductive Calls_vg_canon_bin : CallSpec → Prop
  | vg_canon_bin {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {cls : _root_.qbe_tv.Cls} {op0 : _root_.qbe_tv.BinOp} {a0 : Aeneas.Std.I32} {b0 : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  : Calls_vg_canon_bin { β := (I32 × (Obj Pt.qbe_tv.ValGraph)), id := "fn:qbe_tv::vg_canon_bin", env := [], args := [Codec.encode vg', Codec.encode cls, Codec.encode op0, Codec.encode a0, Codec.encode b0], H := H, Q := fun ret' H' => ∃ ret, (_root_.qbe_tv.vg_canon_bin vg cls op0 a0 b0) = .ok ret ∧ (Ok F_vg F_vg H) ret ret' H' }
  | canon_bin_rconst {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {cls : _root_.qbe_tv.Cls} {op : _root_.qbe_tv.BinOp} {a : Aeneas.Std.I32} {b : Aeneas.Std.I32} {y0 : Aeneas.Std.U64} (h_vg : H.rep F_vg vg vg')  : Calls_vg_canon_bin { β := (I32 × (Obj Pt.qbe_tv.ValGraph)), id := "fn:qbe_tv::canon_bin_rconst", env := [], args := [Codec.encode vg', Codec.encode cls, Codec.encode op, Codec.encode a, Codec.encode b, Codec.encode y0], H := H, Q := fun ret' H' => ∃ ret, (_root_.qbe_tv.canon_bin_rconst vg cls op a b y0) = .ok ret ∧ (Ok F_vg F_vg H) ret ret' H' }
theorem _root_.Px.qbe_tv.vg_canon_bin.rref [k : Γ.Knows Calls_vg_canon_bin] {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {cls : _root_.qbe_tv.Cls} {op0 : _root_.qbe_tv.BinOp} {a0 : Aeneas.Std.I32} {b0 : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_canon_bin vg cls op0 a0 b0) (Px.qbe_tv.vg_canon_bin vg' cls op0 a0 b0) (Ok F_vg F_vg H) := k.ref (.vg_canon_bin h_vg)
theorem _root_.Px.qbe_tv.canon_bin_rconst.rref [k : Γ.Knows Calls_vg_canon_bin] {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {cls : _root_.qbe_tv.Cls} {op : _root_.qbe_tv.BinOp} {a : Aeneas.Std.I32} {b : Aeneas.Std.I32} {y0 : Aeneas.Std.U64} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.canon_bin_rconst vg cls op a b y0) (Px.qbe_tv.canon_bin_rconst vg' cls op a b y0) (Ok F_vg F_vg H) := k.ref (.canon_bin_rconst h_vg)
theorem _root_.Px.qbe_tv.vg_canon_bin.body.ref [Γ.Knows Calls_vg_canon_bin] {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {cls : _root_.qbe_tv.Cls} {op0 : _root_.qbe_tv.BinOp} {a0 : Aeneas.Std.I32} {b0 : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_canon_bin vg cls op0 a0 b0) (Px.qbe_tv.vg_canon_bin.body vg' cls op0 a0 b0) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.vg_canon_bin Px.qbe_tv.vg_canon_bin.body; prefine
theorem _root_.Px.qbe_tv.canon_bin_rconst.body.ref [Γ.Knows Calls_vg_canon_bin] {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {cls : _root_.qbe_tv.Cls} {op : _root_.qbe_tv.BinOp} {a : Aeneas.Std.I32} {b : Aeneas.Std.I32} {y0 : Aeneas.Std.U64} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.canon_bin_rconst vg cls op a b y0) (Px.qbe_tv.canon_bin_rconst.body vg' cls op a b y0) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.canon_bin_rconst Px.qbe_tv.canon_bin_rconst.body; prefine
theorem Calls_vg_canon_bin.known : Γ.Knows Calls_vg_canon_bin := by
  refine Ctx.recur (cs := Px.qbe_tv.codes) fun s hs => ?_
  cases hs with
  | vg_canon_bin h_vg => exact ⟨Px.qbe_tv.vg_canon_bin.code, _, by simp [Px.qbe_tv.codes, Px.qbe_tv.«codes 0», Px.qbe_tv.«codes 1», Px.qbe_tv.«codes 2», Px.qbe_tv.«codes 3», Px.qbe_tv.«codes 4», Px.qbe_tv.«codes 5», Px.qbe_tv.«codes 6», Px.qbe_tv.«codes 7»], by
      simp only [Px.qbe_tv.vg_canon_bin.code, decodeM, Codec.decode_encode, pionM_pure_bind], Px.qbe_tv.vg_canon_bin.body.ref (Γ := Γ.know Calls_vg_canon_bin) h_vg⟩
  | canon_bin_rconst h_vg => exact ⟨Px.qbe_tv.canon_bin_rconst.code, _, by simp [Px.qbe_tv.codes, Px.qbe_tv.«codes 0», Px.qbe_tv.«codes 1», Px.qbe_tv.«codes 2», Px.qbe_tv.«codes 3», Px.qbe_tv.«codes 4», Px.qbe_tv.«codes 5», Px.qbe_tv.«codes 6», Px.qbe_tv.«codes 7»], by
      simp only [Px.qbe_tv.canon_bin_rconst.code, decodeM, Codec.decode_encode, pionM_pure_bind], Px.qbe_tv.canon_bin_rconst.body.ref (Γ := Γ.know Calls_vg_canon_bin) h_vg⟩
theorem _root_.Px.qbe_tv.vg_canon_bin.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {cls : _root_.qbe_tv.Cls} {op0 : _root_.qbe_tv.BinOp} {a0 : Aeneas.Std.I32} {b0 : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_canon_bin vg cls op0 a0 b0) (Px.qbe_tv.vg_canon_bin vg' cls op0 a0 b0) (Ok F_vg F_vg H) := (Calls_vg_canon_bin.known (Γ := Γ)).ref (.vg_canon_bin h_vg)
theorem _root_.Px.qbe_tv.canon_bin_rconst.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {cls : _root_.qbe_tv.Cls} {op : _root_.qbe_tv.BinOp} {a : Aeneas.Std.I32} {b : Aeneas.Std.I32} {y0 : Aeneas.Std.U64} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.canon_bin_rconst vg cls op a b y0) (Px.qbe_tv.canon_bin_rconst vg' cls op a b y0) (Ok F_vg F_vg H) := (Calls_vg_canon_bin.known (Γ := Γ)).ref (.canon_bin_rconst h_vg)
theorem _root_.Px.qbe_tv.is_ring_op.ref {H : Heap} {op : _root_.qbe_tv.BinOp}   :
    Refines Γ H (_root_.qbe_tv.is_ring_op op) (Px.qbe_tv.is_ring_op op) (Ok .none .none H) := by
  unfold _root_.qbe_tv.is_ring_op Px.qbe_tv.is_ring_op; prefine
inductive Calls_vg_trunc_w : CallSpec → Prop
  | vg_trunc_w {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {v : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  : Calls_vg_trunc_w { β := (I32 × (Obj Pt.qbe_tv.ValGraph)), id := "fn:qbe_tv::vg_trunc_w", env := [], args := [Codec.encode vg', Codec.encode v], H := H, Q := fun ret' H' => ∃ ret, (_root_.qbe_tv.vg_trunc_w vg v) = .ok ret ∧ (Ok F_vg F_vg H) ret ret' H' }
theorem _root_.Px.qbe_tv.vg_trunc_w.rref [k : Γ.Knows Calls_vg_trunc_w] {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {v : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_trunc_w vg v) (Px.qbe_tv.vg_trunc_w vg' v) (Ok F_vg F_vg H) := k.ref (.vg_trunc_w h_vg)
theorem _root_.Px.qbe_tv.vg_trunc_w.body.ref [Γ.Knows Calls_vg_trunc_w] {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {v : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_trunc_w vg v) (Px.qbe_tv.vg_trunc_w.body vg' v) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.vg_trunc_w Px.qbe_tv.vg_trunc_w.body; prefine
theorem Calls_vg_trunc_w.known : Γ.Knows Calls_vg_trunc_w := by
  refine Ctx.recur (cs := Px.qbe_tv.codes) fun s hs => ?_
  cases hs with
  | vg_trunc_w h_vg => exact ⟨Px.qbe_tv.vg_trunc_w.code, _, by simp [Px.qbe_tv.codes, Px.qbe_tv.«codes 0», Px.qbe_tv.«codes 1», Px.qbe_tv.«codes 2», Px.qbe_tv.«codes 3», Px.qbe_tv.«codes 4», Px.qbe_tv.«codes 5», Px.qbe_tv.«codes 6», Px.qbe_tv.«codes 7»], by
      simp only [Px.qbe_tv.vg_trunc_w.code, decodeM, Codec.decode_encode, pionM_pure_bind], Px.qbe_tv.vg_trunc_w.body.ref (Γ := Γ.know Calls_vg_trunc_w) h_vg⟩
theorem _root_.Px.qbe_tv.vg_trunc_w.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {v : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_trunc_w vg v) (Px.qbe_tv.vg_trunc_w vg' v) (Ok F_vg F_vg H) := (Calls_vg_trunc_w.known (Γ := Γ)).ref (.vg_trunc_w h_vg)
theorem _root_.Px.qbe_tv.vg_use.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {cls : _root_.qbe_tv.Cls} {v : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_use vg cls v) (Px.qbe_tv.vg_use vg' cls v) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.vg_use Px.qbe_tv.vg_use; prefine
theorem _root_.Px.qbe_tv.vid_mentions_blk.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {vid : Aeneas.Std.I32} {blk : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vid_mentions_blk vg vid blk) (Px.qbe_tv.vid_mentions_blk vg' vid blk) (Ok .none .none H) := by
  unfold _root_.qbe_tv.vid_mentions_blk Px.qbe_tv.vid_mentions_blk; prefine
theorem _root_.Px.qbe_tv.blk_mentions_table.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {blk : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.blk_mentions_table vg blk) (Px.qbe_tv.blk_mentions_table vg' blk) (Ok .none .none H) := by
  unfold _root_.qbe_tv.blk_mentions_table Px.qbe_tv.blk_mentions_table; prefine
theorem _root_.Px.qbe_tv.mask_ext_op.ref {H : Heap} {cls : _root_.qbe_tv.Cls} {y : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.mask_ext_op cls y) (Px.qbe_tv.mask_ext_op cls y) (Ok .none .none H) := by
  unfold _root_.qbe_tv.mask_ext_op Px.qbe_tv.mask_ext_op; prefine
theorem _root_.Px.qbe_tv.shift_of.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {cls : _root_.qbe_tv.Cls} {op : _root_.qbe_tv.BinOp} {v : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.shift_of vg cls op v) (Px.qbe_tv.shift_of vg' cls op v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.shift_of Px.qbe_tv.shift_of; prefine
theorem _root_.Px.qbe_tv.rot_count.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {cls : _root_.qbe_tv.Cls} {r : Aeneas.Std.I32} {l : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.rot_count vg cls r l) (Px.qbe_tv.rot_count vg' cls r l) (Ok .none .none H) := by
  unfold _root_.qbe_tv.rot_count Px.qbe_tv.rot_count; prefine
theorem _root_.Px.qbe_tv.vg_canon_bin_inst.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {cls : _root_.qbe_tv.Cls} {op : _root_.qbe_tv.BinOp} {a : Aeneas.Std.I32} {b : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_canon_bin_inst vg cls op a b) (Px.qbe_tv.vg_canon_bin_inst vg' cls op a b) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.vg_canon_bin_inst Px.qbe_tv.vg_canon_bin_inst; prefine
theorem _root_.Px.qbe_tv.vg_canon_sel.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {cls : _root_.qbe_tv.Cls} {c : Aeneas.Std.I32} {t : Aeneas.Std.I32} {e : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_canon_sel vg cls c t e) (Px.qbe_tv.vg_canon_sel vg' cls c t e) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.vg_canon_sel Px.qbe_tv.vg_canon_sel; prefine
theorem _root_.Px.qbe_tv.is_trapping_binop.ref {H : Heap} {op : _root_.qbe_tv.BinOp}   :
    Refines Γ H (_root_.qbe_tv.is_trapping_binop op) (Px.qbe_tv.is_trapping_binop op) (Ok .none .none H) := by
  unfold _root_.qbe_tv.is_trapping_binop Px.qbe_tv.is_trapping_binop; prefine
theorem _root_.Px.qbe_tv.unop_arg_cls.ref {H : Heap} {op : _root_.qbe_tv.UnOp} {cls : _root_.qbe_tv.Cls}   :
    Refines Γ H (_root_.qbe_tv.unop_arg_cls op cls) (Px.qbe_tv.unop_arg_cls op cls) (Ok .none .none H) := by
  unfold _root_.qbe_tv.unop_arg_cls Px.qbe_tv.unop_arg_cls; prefine
theorem _root_.Px.qbe_tv.load_facts_cap.ref {H : Heap}    :
    Refines Γ H (_root_.qbe_tv.load_facts_cap ) (Px.qbe_tv.load_facts_cap ) (Ok .none .none H) := by
  unfold _root_.qbe_tv.load_facts_cap Px.qbe_tv.load_facts_cap; prefine
theorem _root_.Px.qbe_tv.cls_bytes.ref {H : Heap} {c : _root_.qbe_tv.Cls}   :
    Refines Γ H (_root_.qbe_tv.cls_bytes c) (Px.qbe_tv.cls_bytes c) (Ok .none .none H) := by
  unfold _root_.qbe_tv.cls_bytes Px.qbe_tv.cls_bytes; prefine
theorem _root_.Px.qbe_tv.width_bytes.ref {H : Heap} {w : _root_.qbe_tv.MemWidth}   :
    Refines Γ H (_root_.qbe_tv.width_bytes w) (Px.qbe_tv.width_bytes w) (Ok .none .none H) := by
  unfold _root_.qbe_tv.width_bytes Px.qbe_tv.width_bytes; prefine
theorem _root_.Px.qbe_tv.store_read_cls.ref {H : Heap} {w : _root_.qbe_tv.MemWidth}   :
    Refines Γ H (_root_.qbe_tv.store_read_cls w) (Px.qbe_tv.store_read_cls w) (Ok .none .none H) := by
  unfold _root_.qbe_tv.store_read_cls Px.qbe_tv.store_read_cls; prefine
theorem _root_.Px.qbe_tv.sb_mentions.ref {H : Heap} {b : _root_.qbe_tv.SByte} {d : Aeneas.Std.I32}   :
    Refines Γ H (_root_.qbe_tv.sb_mentions b d) (Px.qbe_tv.sb_mentions b d) (Ok .none .none H) := by
  unfold _root_.qbe_tv.sb_mentions Px.qbe_tv.sb_mentions; prefine
theorem _root_.Px.qbe_tv.sb_same.ref {H : Heap} {a : _root_.qbe_tv.SByte} {b : _root_.qbe_tv.SByte}   :
    Refines Γ H (_root_.qbe_tv.sb_same a b) (Px.qbe_tv.sb_same a b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.sb_same Px.qbe_tv.sb_same; prefine
theorem _root_.Px.qbe_tv.sb_fill.ref {H : Heap} {b : _root_.qbe_tv.SByte}   :
    Refines Γ H (_root_.qbe_tv.sb_fill b) (Px.qbe_tv.sb_fill b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.sb_fill Px.qbe_tv.sb_fill; prefine
theorem _root_.Px.qbe_tv.sb_and.ref {H : Heap} {a : _root_.qbe_tv.SByte} {b : _root_.qbe_tv.SByte}   :
    Refines Γ H (_root_.qbe_tv.sb_and a b) (Px.qbe_tv.sb_and a b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.sb_and Px.qbe_tv.sb_and; prefine
theorem _root_.Px.qbe_tv.sb_or.ref {H : Heap} {a : _root_.qbe_tv.SByte} {b : _root_.qbe_tv.SByte}   :
    Refines Γ H (_root_.qbe_tv.sb_or a b) (Px.qbe_tv.sb_or a b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.sb_or Px.qbe_tv.sb_or; prefine
theorem _root_.Px.qbe_tv.is_src.ref {H : Heap} {k : Aeneas.Std.I32} {t : Aeneas.Std.I32}   :
    Refines Γ H (_root_.qbe_tv.is_src k t) (Px.qbe_tv.is_src k t) (Ok .none .none H) := by
  unfold _root_.qbe_tv.is_src Px.qbe_tv.is_src; prefine
theorem _root_.Px.qbe_tv.find_fr.ref {H : Heap} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.LFact)} {fs' : _} {t : Aeneas.Std.I32} {j : Aeneas.Std.I32} (h_fs : H.rep F_fs fs fs')  :
    Refines Γ H (_root_.qbe_tv.find_fr fs t j) (Px.qbe_tv.find_fr fs' t j) (Ok .none .none H) := by
  unfold _root_.qbe_tv.find_fr Px.qbe_tv.find_fr; prefine
theorem _root_.Px.qbe_tv.find_mem.ref {H : Heap} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.LFact)} {fs' : _} {kind : Aeneas.Std.I32} {id : Aeneas.Std.I32} {off : Aeneas.Std.U64} (h_fs : H.rep F_fs fs fs')  :
    Refines Γ H (_root_.qbe_tv.find_mem fs kind id off) (Px.qbe_tv.find_mem fs' kind id off) (Ok .none .none H) := by
  unfold _root_.qbe_tv.find_mem Px.qbe_tv.find_mem; prefine
theorem _root_.Px.qbe_tv.resolve.ref {H : Heap} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.LFact)} {fs' : _} {a : _root_.qbe_tv.Atom} (h_fs : H.rep F_fs fs fs')  :
    Refines Γ H (_root_.qbe_tv.resolve fs a) (Px.qbe_tv.resolve fs' a) (Ok .none .none H) := by
  unfold _root_.qbe_tv.resolve Px.qbe_tv.resolve; prefine
theorem _root_.Px.qbe_tv.atom_byte.ref {H : Heap} {k : Aeneas.Std.I32} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.LFact)} {fs' : _} {c : _root_.qbe_tv.Cls} {a : _root_.qbe_tv.Atom} {j : Aeneas.Std.I32} (h_fs : H.rep F_fs fs fs')  :
    Refines Γ H (_root_.qbe_tv.atom_byte k fs c a j) (Px.qbe_tv.atom_byte k fs' c a j) (Ok .none .none H) := by
  unfold _root_.qbe_tv.atom_byte Px.qbe_tv.atom_byte; prefine
theorem _root_.Px.qbe_tv.un_byte.ref {H : Heap} {k : Aeneas.Std.I32} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.LFact)} {fs' : _} {c : _root_.qbe_tv.Cls} {op : _root_.qbe_tv.UnOp} {a : _root_.qbe_tv.Atom} {j : Aeneas.Std.I32} (h_fs : H.rep F_fs fs fs')  :
    Refines Γ H (_root_.qbe_tv.un_byte k fs c op a j) (Px.qbe_tv.un_byte k fs' c op a j) (Ok .none .none H) := by
  unfold _root_.qbe_tv.un_byte Px.qbe_tv.un_byte; prefine
theorem _root_.Px.qbe_tv.bin_byte.ref {H : Heap} {k : Aeneas.Std.I32} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.LFact)} {fs' : _} {c : _root_.qbe_tv.Cls} {op : _root_.qbe_tv.BinOp} {a : _root_.qbe_tv.Atom} {b : _root_.qbe_tv.Atom} {j : Aeneas.Std.I32} (h_fs : H.rep F_fs fs fs')  :
    Refines Γ H (_root_.qbe_tv.bin_byte k fs c op a b j) (Px.qbe_tv.bin_byte k fs' c op a b j) (Ok .none .none H) := by
  unfold _root_.qbe_tv.bin_byte Px.qbe_tv.bin_byte; prefine
theorem _root_.Px.qbe_tv.inst_byte.ref {H : Heap} {k : Aeneas.Std.I32} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.LFact)} {fs' : _} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} {j : Aeneas.Std.I32} (h_fs : H.rep F_fs fs fs') (h_inst : H.rep F_inst inst inst')  :
    Refines Γ H (_root_.qbe_tv.inst_byte k fs inst j) (Px.qbe_tv.inst_byte k fs' inst' j) (Ok .none .none H) := by
  unfold _root_.qbe_tv.inst_byte Px.qbe_tv.inst_byte; prefine
theorem _root_.Px.qbe_tv.load_byte.ref {H : Heap} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.LFact)} {fs' : _} {c : _root_.qbe_tv.Cls} {w : _root_.qbe_tv.MemWidth} {sg : Bool} {key : _root_.qbe_tv.LKey} {j : Aeneas.Std.I32} (h_fs : H.rep F_fs fs fs')  :
    Refines Γ H (_root_.qbe_tv.load_byte fs c w sg key j) (Px.qbe_tv.load_byte fs' c w sg key j) (Ok .none .none H) := by
  unfold _root_.qbe_tv.load_byte Px.qbe_tv.load_byte; prefine
theorem _root_.Px.qbe_tv.pure_def.ref {H : Heap} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} {d : Aeneas.Std.I32} (h_inst : H.rep F_inst inst inst')  :
    Refines Γ H (_root_.qbe_tv.pure_def inst d) (Px.qbe_tv.pure_def inst' d) (Ok .none .none H) := by
  unfold _root_.qbe_tv.pure_def Px.qbe_tv.pure_def; prefine
theorem _root_.Px.qbe_tv.pure_dst.ref {H : Heap} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} (h_inst : H.rep F_inst inst inst')  :
    Refines Γ H (_root_.qbe_tv.pure_dst inst) (Px.qbe_tv.pure_dst inst') (Ok .none .none H) := by
  unfold _root_.qbe_tv.pure_dst Px.qbe_tv.pure_dst; prefine
theorem _root_.Px.qbe_tv.keep_fact.ref {H : Heap} {f : _root_.qbe_tv.LFact} {mode : Aeneas.Std.I32} {d : Aeneas.Std.I32} {key : _root_.qbe_tv.LKey} {n : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.keep_fact f mode d key n) (Px.qbe_tv.keep_fact f mode d key n) (Ok .none .none H) := by
  unfold _root_.qbe_tv.keep_fact Px.qbe_tv.keep_fact; prefine
theorem _root_.Px.qbe_tv.filter_facts.ref {H : Heap} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.LFact)} {fs' : _} {mode : Aeneas.Std.I32} {d : Aeneas.Std.I32} {key : _root_.qbe_tv.LKey} {n : Aeneas.Std.U64} (h_fs : H.rep F_fs fs fs')  :
    Refines Γ H (_root_.qbe_tv.filter_facts fs mode d key n) (Px.qbe_tv.filter_facts fs' mode d key n) (Ok .none .none H) := by
  unfold _root_.qbe_tv.filter_facts Px.qbe_tv.filter_facts; prefine
theorem _root_.Px.qbe_tv.no_key.ref {H : Heap}    :
    Refines Γ H (_root_.qbe_tv.no_key ) (Px.qbe_tv.no_key ) (Ok .none .none H) := by
  unfold _root_.qbe_tv.no_key Px.qbe_tv.no_key; prefine
theorem _root_.Px.qbe_tv.add_fact.ref {H : Heap} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.LFact)} {fs' : _} {f : _root_.qbe_tv.LFact} (h_fs : H.rep F_fs fs fs')  :
    Refines Γ H (_root_.qbe_tv.add_fact fs f) (Px.qbe_tv.add_fact fs' f) (Ok F_fs F_fs H) := by
  unfold _root_.qbe_tv.add_fact Px.qbe_tv.add_fact; prefine
theorem _root_.Px.qbe_tv.src_atom_byte.ref {H : Heap} {c : _root_.qbe_tv.Cls} {a : _root_.qbe_tv.Atom} {j : Aeneas.Std.I32}   :
    Refines Γ H (_root_.qbe_tv.src_atom_byte c a j) (Px.qbe_tv.src_atom_byte c a j) (Ok .none .none H) := by
  unfold _root_.qbe_tv.src_atom_byte Px.qbe_tv.src_atom_byte; prefine
theorem _root_.Px.qbe_tv.add_mem_atom.ref {H : Heap} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.LFact)} {fs' : _} {key : _root_.qbe_tv.LKey} {n : Aeneas.Std.I32} {c : _root_.qbe_tv.Cls} {v : _root_.qbe_tv.Atom} (h_fs : H.rep F_fs fs fs')  :
    Refines Γ H (_root_.qbe_tv.add_mem_atom fs key n c v) (Px.qbe_tv.add_mem_atom fs' key n c v) (Ok F_fs F_fs H) := by
  unfold _root_.qbe_tv.add_mem_atom Px.qbe_tv.add_mem_atom; prefine
theorem _root_.Px.qbe_tv.step_src.ref {H : Heap} {k : Aeneas.Std.I32} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.LFact)} {fs' : _} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} (h_fs : H.rep F_fs fs fs') (h_inst : H.rep F_inst inst inst')  :
    Refines Γ H (_root_.qbe_tv.step_src k fs inst) (Px.qbe_tv.step_src k fs' inst') (Ok .none .none H) := by
  unfold _root_.qbe_tv.step_src Px.qbe_tv.step_src; prefine
theorem _root_.Px.qbe_tv.step_fresh.ref {H : Heap} {k : Aeneas.Std.I32} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.LFact)} {fs' : _} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} {d : Aeneas.Std.I32} (h_fs : H.rep F_fs fs fs') (h_inst : H.rep F_inst inst inst')  :
    Refines Γ H (_root_.qbe_tv.step_fresh k fs inst d) (Px.qbe_tv.step_fresh k fs' inst' d) (Ok .none .none H) := by
  unfold _root_.qbe_tv.step_fresh Px.qbe_tv.step_fresh; prefine
theorem _root_.Px.qbe_tv.load_replaced.ref {H : Heap} {k : Aeneas.Std.I32} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.LFact)} {fs' : _} {F_sinst : Locs} {sinst : _root_.qbe_tv.Inst} {sinst' : _} {F_tinst : Locs} {tinst : _root_.qbe_tv.Inst} {tinst' : _} (h_fs : H.rep F_fs fs fs') (h_sinst : H.rep F_sinst sinst sinst') (h_tinst : H.rep F_tinst tinst tinst')  :
    Refines Γ H (_root_.qbe_tv.load_replaced k fs sinst tinst) (Px.qbe_tv.load_replaced k fs' sinst' tinst') (Ok .none .none H) := by
  unfold _root_.qbe_tv.load_replaced Px.qbe_tv.load_replaced; prefine
theorem _root_.Px.qbe_tv.call_args_same.ref {H : Heap} {F_a : Locs} {a : (Pion.Array _root_.qbe_tv.CallArg)} {a' : _} {F_b : Locs} {b : (Pion.Array _root_.qbe_tv.CallArg)} {b' : _} (h_a : H.rep F_a a a') (h_b : H.rep F_b b b')  :
    Refines Γ H (_root_.qbe_tv.call_args_same a b) (Px.qbe_tv.call_args_same a' b') (Ok .none .none H) := by
  unfold _root_.qbe_tv.call_args_same Px.qbe_tv.call_args_same; prefine
theorem _root_.Px.qbe_tv.inst_same.ref {H : Heap} {F_a : Locs} {a : _root_.qbe_tv.Inst} {a' : _} {F_b : Locs} {b : _root_.qbe_tv.Inst} {b' : _} (h_a : H.rep F_a a a') (h_b : H.rep F_b b b')  :
    Refines Γ H (_root_.qbe_tv.inst_same a b) (Px.qbe_tv.inst_same a' b') (Ok .none .none H) := by
  unfold _root_.qbe_tv.inst_same Px.qbe_tv.inst_same; prefine
theorem _root_.Px.qbe_tv.term_same.ref {H : Heap} {a : _root_.qbe_tv.Term} {b : _root_.qbe_tv.Term}   :
    Refines Γ H (_root_.qbe_tv.term_same a b) (Px.qbe_tv.term_same a b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.term_same Px.qbe_tv.term_same; prefine
theorem _root_.Px.qbe_tv.phis_same.ref {H : Heap} {F_a : Locs} {a : (Pion.Array _root_.qbe_tv.Phi)} {a' : _} {F_b : Locs} {b : (Pion.Array _root_.qbe_tv.Phi)} {b' : _} (h_a : H.rep F_a a a') (h_b : H.rep F_b b b')  :
    Refines Γ H (_root_.qbe_tv.phis_same a b) (Px.qbe_tv.phis_same a' b') (Ok .none .none H) := by
  unfold _root_.qbe_tv.phis_same Px.qbe_tv.phis_same; prefine
theorem _root_.Px.qbe_tv.walk_block.ref {H : Heap} {k : Aeneas.Std.I32} {F_fs0 : Locs} {fs0 : (Pion.Array _root_.qbe_tv.LFact)} {fs0' : _} {F_si : Locs} {si : (Pion.Array _root_.qbe_tv.Inst)} {si' : _} {F_ti : Locs} {ti : (Pion.Array _root_.qbe_tv.Inst)} {ti' : _} (h_fs0 : H.rep F_fs0 fs0 fs0') (h_si : H.rep F_si si si') (h_ti : H.rep F_ti ti ti')  :
    Refines Γ H (_root_.qbe_tv.walk_block k fs0 si ti) (Px.qbe_tv.walk_block k fs0' si' ti') (Ok .none .none H) := by
  unfold _root_.qbe_tv.walk_block Px.qbe_tv.walk_block; prefine
theorem _root_.Px.qbe_tv.add_pred.ref {H : Heap} {F_up : Locs} {up : (Pion.Array Aeneas.Std.I32)} {up' : _} {s : Aeneas.Std.I32} {b : Aeneas.Std.I32} (h_up : H.rep F_up up up')  :
    Refines Γ H (_root_.qbe_tv.add_pred up s b) (Px.qbe_tv.add_pred up' s b) (Ok F_up F_up H) := by
  unfold _root_.qbe_tv.add_pred Px.qbe_tv.add_pred; prefine
theorem _root_.Px.qbe_tv.unique_preds.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.unique_preds f) (Px.qbe_tv.unique_preds f') (Ok .none .none H) := by
  unfold _root_.qbe_tv.unique_preds Px.qbe_tv.unique_preds; prefine
theorem _root_.Px.qbe_tv.enter_facts.ref {H : Heap} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.LFact)} {fs' : _} {F_phis : Locs} {phis : (Pion.Array _root_.qbe_tv.Phi)} {phis' : _} (h_fs : H.rep F_fs fs fs') (h_phis : H.rep F_phis phis phis')  :
    Refines Γ H (_root_.qbe_tv.enter_facts fs phis) (Px.qbe_tv.enter_facts fs' phis') (Ok .none .none H) := by
  unfold _root_.qbe_tv.enter_facts Px.qbe_tv.enter_facts; prefine
theorem _root_.Px.qbe_tv.temp_ok.ref {H : Heap} {nt : Aeneas.Std.I32} {t : Aeneas.Std.I32}   :
    Refines Γ H (_root_.qbe_tv.temp_ok nt t) (Px.qbe_tv.temp_ok nt t) (Ok .none .none H) := by
  unfold _root_.qbe_tv.temp_ok Px.qbe_tv.temp_ok; prefine
theorem _root_.Px.qbe_tv.dst_ok.ref {H : Heap} {nt : Aeneas.Std.I32} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} (h_inst : H.rep F_inst inst inst')  :
    Refines Γ H (_root_.qbe_tv.dst_ok nt inst) (Px.qbe_tv.dst_ok nt inst') (Ok .none .none H) := by
  unfold _root_.qbe_tv.dst_ok Px.qbe_tv.dst_ok; prefine
theorem _root_.Px.qbe_tv.dsts_ok.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.dsts_ok f) (Px.qbe_tv.dsts_ok f') (Ok .none .none H) := by
  unfold _root_.qbe_tv.dsts_ok Px.qbe_tv.dsts_ok; prefine
theorem _root_.Px.qbe_tv.atom_ok.ref {H : Heap} {nt : Aeneas.Std.I32} {a : _root_.qbe_tv.Atom}   :
    Refines Γ H (_root_.qbe_tv.atom_ok nt a) (Px.qbe_tv.atom_ok nt a) (Ok .none .none H) := by
  unfold _root_.qbe_tv.atom_ok Px.qbe_tv.atom_ok; prefine
theorem _root_.Px.qbe_tv.inst_atoms_ok.ref {H : Heap} {nt : Aeneas.Std.I32} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} (h_inst : H.rep F_inst inst inst')  :
    Refines Γ H (_root_.qbe_tv.inst_atoms_ok nt inst) (Px.qbe_tv.inst_atoms_ok nt inst') (Ok .none .none H) := by
  unfold _root_.qbe_tv.inst_atoms_ok Px.qbe_tv.inst_atoms_ok; prefine
theorem _root_.Px.qbe_tv.inst_dst.ref {H : Heap} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} (h_inst : H.rep F_inst inst inst')  :
    Refines Γ H (_root_.qbe_tv.inst_dst inst) (Px.qbe_tv.inst_dst inst') (Ok .none .none H) := by
  unfold _root_.qbe_tv.inst_dst Px.qbe_tv.inst_dst; prefine
theorem _root_.Px.qbe_tv.target_ok.ref {H : Heap} {nb : Aeneas.Std.I32} {s : Aeneas.Std.I32}   :
    Refines Γ H (_root_.qbe_tv.target_ok nb s) (Px.qbe_tv.target_ok nb s) (Ok .none .none H) := by
  unfold _root_.qbe_tv.target_ok Px.qbe_tv.target_ok; prefine
theorem _root_.Px.qbe_tv.wf_code.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.wf_code f) (Px.qbe_tv.wf_code f') (Ok .none .none H) := by
  unfold _root_.qbe_tv.wf_code Px.qbe_tv.wf_code; prefine
theorem _root_.Px.qbe_tv.validate_load_fn.ref {H : Heap} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} (h_src : H.rep F_src src src') (h_tgt : H.rep F_tgt tgt tgt')  :
    Refines Γ H (_root_.qbe_tv.validate_load_fn src tgt) (Px.qbe_tv.validate_load_fn src' tgt') (Ok .none .none H) := by
  unfold _root_.qbe_tv.validate_load_fn Px.qbe_tv.validate_load_fn; prefine
theorem _root_.Px.qbe_tv.load_fail_code.ref {H : Heap} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} (h_src : H.rep F_src src src') (h_tgt : H.rep F_tgt tgt tgt')  :
    Refines Γ H (_root_.qbe_tv.load_fail_code src tgt) (Px.qbe_tv.load_fail_code src' tgt') (Ok .none .none H) := by
  unfold _root_.qbe_tv.load_fail_code Px.qbe_tv.load_fail_code; prefine
theorem _root_.Px.qbe_tv.term_nsucc.ref {H : Heap} {t : _root_.qbe_tv.Term}   :
    Refines Γ H (_root_.qbe_tv.term_nsucc t) (Px.qbe_tv.term_nsucc t) (Ok .none .none H) := by
  unfold _root_.qbe_tv.term_nsucc Px.qbe_tv.term_nsucc; prefine
theorem _root_.Px.qbe_tv.term_succ.ref {H : Heap} {t : _root_.qbe_tv.Term} {k : Aeneas.Std.I32}   :
    Refines Γ H (_root_.qbe_tv.term_succ t k) (Px.qbe_tv.term_succ t k) (Ok .none .none H) := by
  unfold _root_.qbe_tv.term_succ Px.qbe_tv.term_succ; prefine
theorem _root_.Px.qbe_tv.is_edge.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {p : Aeneas.Std.I32} {s : Aeneas.Std.I32} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.is_edge f p s) (Px.qbe_tv.is_edge f' p s) (Ok .none .none H) := by
  unfold _root_.qbe_tv.is_edge Px.qbe_tv.is_edge; prefine
theorem _root_.Px.qbe_tv.contains_int.ref {H : Heap} {F_xs : Locs} {xs : (Pion.Array Aeneas.Std.I32)} {xs' : _} {x : Aeneas.Std.I32} (h_xs : H.rep F_xs xs xs')  :
    Refines Γ H (_root_.qbe_tv.contains_int xs x) (Px.qbe_tv.contains_int xs' x) (Ok .none .none H) := by
  unfold _root_.qbe_tv.contains_int Px.qbe_tv.contains_int; prefine
theorem _root_.Px.qbe_tv.iota.ref {H : Heap} {n : Aeneas.Std.I32}   :
    Refines Γ H (_root_.qbe_tv.iota n) (Px.qbe_tv.iota n) (Ok .none .none H) := by
  unfold _root_.qbe_tv.iota Px.qbe_tv.iota; prefine
theorem _root_.Px.qbe_tv.build_info.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.build_info f) (Px.qbe_tv.build_info f') (Ok .none .none H) := by
  unfold _root_.qbe_tv.build_info Px.qbe_tv.build_info; prefine
theorem _root_.Px.qbe_tv.wf_fn.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.wf_fn f) (Px.qbe_tv.wf_fn f') (Ok .none .none H) := by
  unfold _root_.qbe_tv.wf_fn Px.qbe_tv.wf_fn; prefine
theorem _root_.Px.qbe_tv.atom_use.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {cls : _root_.qbe_tv.Cls} {a : _root_.qbe_tv.Atom} (h_vg : H.rep F_vg vg vg') (h_vids : H.rep F_vids vids vids') (d0 : F_vg.Disj F_vids) :
    Refines Γ H (_root_.qbe_tv.atom_use vg vids cls a) (Px.qbe_tv.atom_use vg' vids' cls a) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.atom_use Px.qbe_tv.atom_use; prefine
theorem _root_.Px.qbe_tv.bin_safe.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {cls : _root_.qbe_tv.Cls} {op : _root_.qbe_tv.BinOp} {av : Aeneas.Std.I32} {bv : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.bin_safe vg cls op av bv) (Px.qbe_tv.bin_safe vg' cls op av bv) (Ok .none .none H) := by
  unfold _root_.qbe_tv.bin_safe Px.qbe_tv.bin_safe; prefine
theorem _root_.Px.qbe_tv.eval_inst.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} {b : Aeneas.Std.I32} {i : Aeneas.Std.I32} {leaf_effects : Bool} (h_vg : H.rep F_vg vg vg') (h_vids : H.rep F_vids vids vids') (h_inst : H.rep F_inst inst inst') (d0 : F_vg.Disj F_vids) (d1 : F_vg.Disj F_inst) :
    Refines Γ H (_root_.qbe_tv.eval_inst vg vids inst b i leaf_effects) (Px.qbe_tv.eval_inst vg' vids' inst' b i leaf_effects) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.eval_inst Px.qbe_tv.eval_inst; prefine
theorem _root_.Px.qbe_tv.atom_known.ref {H : Heap} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {a : _root_.qbe_tv.Atom} (h_vids : H.rep F_vids vids vids')  :
    Refines Γ H (_root_.qbe_tv.atom_known vids a) (Px.qbe_tv.atom_known vids' a) (Ok .none .none H) := by
  unfold _root_.qbe_tv.atom_known Px.qbe_tv.atom_known; prefine
theorem _root_.Px.qbe_tv.operands_known.ref {H : Heap} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} (h_vids : H.rep F_vids vids vids') (h_inst : H.rep F_inst inst inst')  :
    Refines Γ H (_root_.qbe_tv.operands_known vids inst) (Px.qbe_tv.operands_known vids' inst') (Ok .none .none H) := by
  unfold _root_.qbe_tv.operands_known Px.qbe_tv.operands_known; prefine
theorem _root_.Px.qbe_tv.phi_arm_index.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {b : Aeneas.Std.I32} {k : Aeneas.Std.I32} {pred : Aeneas.Std.I32} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.phi_arm_index f b k pred) (Px.qbe_tv.phi_arm_index f' b k pred) (Ok .none .none H) := by
  unfold _root_.qbe_tv.phi_arm_index Px.qbe_tv.phi_arm_index; prefine
theorem _root_.Px.qbe_tv.is_self_arm.ref {H : Heap} {a : _root_.qbe_tv.Atom} {d : Aeneas.Std.I32}   :
    Refines Γ H (_root_.qbe_tv.is_self_arm a d) (Px.qbe_tv.is_self_arm a d) (Ok .none .none H) := by
  unfold _root_.qbe_tv.is_self_arm Px.qbe_tv.is_self_arm; prefine
theorem _root_.Px.qbe_tv.phis_same_args.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {b : Aeneas.Std.I32} {k1 : Aeneas.Std.I32} {k2 : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_vids : H.rep F_vids vids vids') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_vids) :
    Refines Γ H (_root_.qbe_tv.phis_same_args vg f vids b k1 k2) (Px.qbe_tv.phis_same_args vg' f' vids' b k1 k2) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.phis_same_args Px.qbe_tv.phis_same_args; prefine
theorem _root_.Px.qbe_tv.sole_pred.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {p : Aeneas.Std.I32} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.sole_pred f p) (Px.qbe_tv.sole_pred f' p) (Ok .none .none H) := by
  unfold _root_.qbe_tv.sole_pred Px.qbe_tv.sole_pred; prefine
theorem _root_.Px.qbe_tv.arm_branch.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {q : Aeneas.Std.I32} {b : Aeneas.Std.I32} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.arm_branch f q b) (Px.qbe_tv.arm_branch f' q b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.arm_branch Px.qbe_tv.arm_branch; prefine
theorem _root_.Px.qbe_tv.fact_in.ref {H : Heap} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.Fact)} {fs' : _} {vid : Aeneas.Std.I32} {zero : Bool} (h_fs : H.rep F_fs fs fs')  :
    Refines Γ H (_root_.qbe_tv.fact_in fs vid zero) (Px.qbe_tv.fact_in fs' vid zero) (Ok .none .none H) := by
  unfold _root_.qbe_tv.fact_in Px.qbe_tv.fact_in; prefine
theorem _root_.Px.qbe_tv.facts_contradict.ref {H : Heap} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.Fact)} {fs' : _} (h_fs : H.rep F_fs fs fs')  :
    Refines Γ H (_root_.qbe_tv.facts_contradict fs) (Px.qbe_tv.facts_contradict fs') (Ok .none .none H) := by
  unfold _root_.qbe_tv.facts_contradict Px.qbe_tv.facts_contradict; prefine
theorem _root_.Px.qbe_tv.facts_of.ref {H : Heap} {F_facts : Locs} {facts : (Pion.Array _root_.qbe_tv.Fact)} {facts' : _} {b : Aeneas.Std.I32} (h_facts : H.rep F_facts facts facts')  :
    Refines Γ H (_root_.qbe_tv.facts_of facts b) (Px.qbe_tv.facts_of facts' b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.facts_of Px.qbe_tv.facts_of; prefine
theorem _root_.Px.qbe_tv.is_cmp_node.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {v : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.is_cmp_node vg v) (Px.qbe_tv.is_cmp_node vg' v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.is_cmp_node Px.qbe_tv.is_cmp_node; prefine
theorem _root_.Px.qbe_tv.fact_orig.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.Fact)} {fs' : _} {j : Aeneas.Std.I32} {r : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_fs : H.rep F_fs fs fs') (d0 : F_vg.Disj F_fs) :
    Refines Γ H (_root_.qbe_tv.fact_orig vg fs j r) (Px.qbe_tv.fact_orig vg' fs' j r) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.fact_orig Px.qbe_tv.fact_orig; prefine
theorem _root_.Px.qbe_tv.fact_post.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.Fact)} {fs' : _} {r : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_fs : H.rep F_fs fs fs') (d0 : F_vg.Disj F_fs) :
    Refines Γ H (_root_.qbe_tv.fact_post vg fs r) (Px.qbe_tv.fact_post vg' fs' r) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.fact_post Px.qbe_tv.fact_post; prefine
theorem _root_.Px.qbe_tv.phi_is_01.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {b : Aeneas.Std.I32} {k : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_vids : H.rep F_vids vids vids') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_vids) :
    Refines Γ H (_root_.qbe_tv.phi_is_01 vg f vids b k) (Px.qbe_tv.phi_is_01 vg' f' vids' b k) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.phi_is_01 Px.qbe_tv.phi_is_01; prefine
theorem _root_.Px.qbe_tv.rev_postorder.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {nb : Aeneas.Std.I32} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.rev_postorder f nb) (Px.qbe_tv.rev_postorder f' nb) (Ok .none .none H) := by
  unfold _root_.qbe_tv.rev_postorder Px.qbe_tv.rev_postorder; prefine
theorem _root_.Px.qbe_tv.idom_meet.ref {H : Heap} {F_idom : Locs} {idom : (Pion.Array Aeneas.Std.I32)} {idom' : _} {F_num : Locs} {num : (Pion.Array Aeneas.Std.I32)} {num' : _} {a : Aeneas.Std.I32} {b : Aeneas.Std.I32} (h_idom : H.rep F_idom idom idom') (h_num : H.rep F_num num num')  :
    Refines Γ H (_root_.qbe_tv.idom_meet idom num a b) (Px.qbe_tv.idom_meet idom' num' a b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.idom_meet Px.qbe_tv.idom_meet; prefine
theorem _root_.Px.qbe_tv.compute_idom.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {nb : Aeneas.Std.I32} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.compute_idom f nb) (Px.qbe_tv.compute_idom f' nb) (Ok .none .none H) := by
  unfold _root_.qbe_tv.compute_idom Px.qbe_tv.compute_idom; prefine
theorem _root_.Px.qbe_tv.compute_avail.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_info : Locs} {info : _root_.qbe_tv.FnInfo} {info' : _} (h_f : H.rep F_f f f') (h_info : H.rep F_info info info')  :
    Refines Γ H (_root_.qbe_tv.compute_avail f info) (Px.qbe_tv.compute_avail f' info') (Ok .none .none H) := by
  unfold _root_.qbe_tv.compute_avail Px.qbe_tv.compute_avail; prefine
theorem _root_.Px.qbe_tv.avail_atom.ref {H : Heap} {F_cur : Locs} {cur : (Pion.Array Bool)} {cur' : _} {a : _root_.qbe_tv.Atom} (h_cur : H.rep F_cur cur cur')  :
    Refines Γ H (_root_.qbe_tv.avail_atom cur a) (Px.qbe_tv.avail_atom cur' a) (Ok .none .none H) := by
  unfold _root_.qbe_tv.avail_atom Px.qbe_tv.avail_atom; prefine
theorem _root_.Px.qbe_tv.avail_inst_ops.ref {H : Heap} {F_cur : Locs} {cur : (Pion.Array Bool)} {cur' : _} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} (h_cur : H.rep F_cur cur cur') (h_inst : H.rep F_inst inst inst')  :
    Refines Γ H (_root_.qbe_tv.avail_inst_ops cur inst) (Px.qbe_tv.avail_inst_ops cur' inst') (Ok .none .none H) := by
  unfold _root_.qbe_tv.avail_inst_ops Px.qbe_tv.avail_inst_ops; prefine
theorem _root_.Px.qbe_tv.avail_term_ops.ref {H : Heap} {F_cur : Locs} {cur : (Pion.Array Bool)} {cur' : _} {t : _root_.qbe_tv.Term} (h_cur : H.rep F_cur cur cur')  :
    Refines Γ H (_root_.qbe_tv.avail_term_ops cur t) (Px.qbe_tv.avail_term_ops cur' t) (Ok .none .none H) := by
  unfold _root_.qbe_tv.avail_term_ops Px.qbe_tv.avail_term_ops; prefine
theorem _root_.Px.qbe_tv.mark_atom.ref {H : Heap} {F_live : Locs} {live : (Pion.Array Bool)} {live' : _} {a : _root_.qbe_tv.Atom} (h_live : H.rep F_live live live')  :
    Refines Γ H (_root_.qbe_tv.mark_atom live a) (Px.qbe_tv.mark_atom live' a) (Ok F_live F_live H) := by
  unfold _root_.qbe_tv.mark_atom Px.qbe_tv.mark_atom; prefine
theorem _root_.Px.qbe_tv.mark_inst_ops.ref {H : Heap} {F_live : Locs} {live : (Pion.Array Bool)} {live' : _} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} (h_live : H.rep F_live live live') (h_inst : H.rep F_inst inst inst') (d0 : F_live.Disj F_inst) :
    Refines Γ H (_root_.qbe_tv.mark_inst_ops live inst) (Px.qbe_tv.mark_inst_ops live' inst') (Ok F_live F_live H) := by
  unfold _root_.qbe_tv.mark_inst_ops Px.qbe_tv.mark_inst_ops; prefine
theorem _root_.Px.qbe_tv.src_live.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_info : Locs} {info : _root_.qbe_tv.FnInfo} {info' : _} (h_f : H.rep F_f f f') (h_info : H.rep F_info info info')  :
    Refines Γ H (_root_.qbe_tv.src_live f info) (Px.qbe_tv.src_live f' info') (Ok .none .none H) := by
  unfold _root_.qbe_tv.src_live Px.qbe_tv.src_live; prefine
theorem _root_.Px.qbe_tv.src_effect_elidable.ref {H : Heap} {F_live : Locs} {live : (Pion.Array Bool)} {live' : _} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} (h_live : H.rep F_live live live') (h_inst : H.rep F_inst inst inst')  :
    Refines Γ H (_root_.qbe_tv.src_effect_elidable live inst) (Px.qbe_tv.src_effect_elidable live' inst') (Ok .none .none H) := by
  unfold _root_.qbe_tv.src_effect_elidable Px.qbe_tv.src_effect_elidable; prefine
theorem _root_.Px.qbe_tv.fact_in_blk.ref {H : Heap} {F_fs : Locs} {fs : (Pion.Array _root_.qbe_tv.Fact)} {fs' : _} {b : Aeneas.Std.I32} {vid : Aeneas.Std.I32} {zero : Bool} (h_fs : H.rep F_fs fs fs')  :
    Refines Γ H (_root_.qbe_tv.fact_in_blk fs b vid zero) (Px.qbe_tv.fact_in_blk fs' b vid zero) (Ok .none .none H) := by
  unfold _root_.qbe_tv.fact_in_blk Px.qbe_tv.fact_in_blk; prefine
theorem _root_.Px.qbe_tv.edge_facts.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {p : Aeneas.Std.I32} {s : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_vids : H.rep F_vids vids vids') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_vids) :
    Refines Γ H (_root_.qbe_tv.edge_facts vg f vids p s) (Px.qbe_tv.edge_facts vg' f' vids' p s) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.edge_facts Px.qbe_tv.edge_facts; prefine
theorem _root_.Px.qbe_tv.fact_intersect.ref {H : Heap} {F_a : Locs} {a : (Pion.Array _root_.qbe_tv.Fact)} {a' : _} {F_b : Locs} {b : (Pion.Array _root_.qbe_tv.Fact)} {b' : _} (h_a : H.rep F_a a a') (h_b : H.rep F_b b b')  :
    Refines Γ H (_root_.qbe_tv.fact_intersect a b) (Px.qbe_tv.fact_intersect a' b') (Ok .none .none H) := by
  unfold _root_.qbe_tv.fact_intersect Px.qbe_tv.fact_intersect; prefine
theorem _root_.Px.qbe_tv.fact_same_set.ref {H : Heap} {F_a : Locs} {a : (Pion.Array _root_.qbe_tv.Fact)} {a' : _} {F_b : Locs} {b : (Pion.Array _root_.qbe_tv.Fact)} {b' : _} (h_a : H.rep F_a a a') (h_b : H.rep F_b b b')  :
    Refines Γ H (_root_.qbe_tv.fact_same_set a b) (Px.qbe_tv.fact_same_set a' b') (Ok .none .none H) := by
  unfold _root_.qbe_tv.fact_same_set Px.qbe_tv.fact_same_set; prefine
theorem _root_.Px.qbe_tv.push_all.ref {H : Heap} {F_src : Locs} {src : (Pion.Array _root_.qbe_tv.Fact)} {src' : _} {F_out : Locs} {out : (Pion.Array _root_.qbe_tv.Fact)} {out' : _} (h_src : H.rep F_src src src') (h_out : H.rep F_out out out')  :
    Refines Γ H (_root_.qbe_tv.push_all src out) (Px.qbe_tv.push_all src' out') (Ok .none .none H) := by
  unfold _root_.qbe_tv.push_all Px.qbe_tv.push_all; prefine
theorem _root_.Px.qbe_tv.push_indep.ref {H : Heap} {F_m : Locs} {m : (Pion.Array Bool)} {m' : _} {F_src : Locs} {src : (Pion.Array _root_.qbe_tv.Fact)} {src' : _} {F_out : Locs} {out : (Pion.Array _root_.qbe_tv.Fact)} {out' : _} (h_m : H.rep F_m m m') (h_src : H.rep F_src src src') (h_out : H.rep F_out out out')  :
    Refines Γ H (_root_.qbe_tv.push_indep m src out) (Px.qbe_tv.push_indep m' src' out') (Ok .none .none H) := by
  unfold _root_.qbe_tv.push_indep Px.qbe_tv.push_indep; prefine
theorem _root_.Px.qbe_tv.chain_enter.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {F_facts : Locs} {facts : (Pion.Array _root_.qbe_tv.Fact)} {facts' : _} {F_cf : Locs} {cf : (Pion.Array _root_.qbe_tv.Fact)} {cf' : _} {sc : Aeneas.Std.I32} {sj : Aeneas.Std.I32} {edge : Bool} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_vids : H.rep F_vids vids vids') (h_facts : H.rep F_facts facts facts') (h_cf : H.rep F_cf cf cf') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_vids) (d2 : F_vg.Disj F_facts) (d3 : F_vg.Disj F_cf) :
    Refines Γ H (_root_.qbe_tv.chain_enter vg f vids facts cf sc sj edge) (Px.qbe_tv.chain_enter vg' f' vids' facts' cf' sc sj edge) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.chain_enter Px.qbe_tv.chain_enter; set_option prefine.weak true in prefine
theorem _root_.Px.qbe_tv.edge_cf_set.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {F_cf : Locs} {cf : (Pion.Array _root_.qbe_tv.Fact)} {cf' : _} {sp : Aeneas.Std.I32} {sh : Aeneas.Std.I32} {tcv : Aeneas.Std.I32} {tz : Bool} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_vids : H.rep F_vids vids vids') (h_cf : H.rep F_cf cf cf') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_vids) (d2 : F_vg.Disj F_cf) :
    Refines Γ H (_root_.qbe_tv.edge_cf_set vg f vids cf sp sh tcv tz) (Px.qbe_tv.edge_cf_set vg' f' vids' cf' sp sh tcv tz) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.edge_cf_set Px.qbe_tv.edge_cf_set; prefine
theorem _root_.Px.qbe_tv.phi_leaf_of.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {sh : Aeneas.Std.I32} {v : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.phi_leaf_of vg f sh v) (Px.qbe_tv.phi_leaf_of vg' f' sh v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.phi_leaf_of Px.qbe_tv.phi_leaf_of; prefine
theorem _root_.Px.qbe_tv.phi_leaf_cls.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {v : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.phi_leaf_cls vg v) (Px.qbe_tv.phi_leaf_cls vg' v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.phi_leaf_cls Px.qbe_tv.phi_leaf_cls; prefine
theorem _root_.Px.qbe_tv.facts_cap.ref {H : Heap}    :
    Refines Γ H (_root_.qbe_tv.facts_cap ) (Px.qbe_tv.facts_cap ) (Ok .none .none H) := by
  unfold _root_.qbe_tv.facts_cap Px.qbe_tv.facts_cap; prefine
theorem _root_.Px.qbe_tv.edge_set_of.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {F_pf : Locs} {pf : (Pion.Array _root_.qbe_tv.Fact)} {pf' : _} {p : Aeneas.Std.I32} {s : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_vids : H.rep F_vids vids vids') (h_pf : H.rep F_pf pf pf') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_vids) (d2 : F_vg.Disj F_pf) :
    Refines Γ H (_root_.qbe_tv.edge_set_of vg f vids pf p s) (Px.qbe_tv.edge_set_of vg' f' vids' pf' p s) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.edge_set_of Px.qbe_tv.edge_set_of; prefine
theorem _root_.Px.qbe_tv.check_facts.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_info : Locs} {info : _root_.qbe_tv.FnInfo} {info' : _} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {F_facts : Locs} {facts : (Pion.Array _root_.qbe_tv.Fact)} {facts' : _} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_info : H.rep F_info info info') (h_vids : H.rep F_vids vids vids') (h_facts : H.rep F_facts facts facts') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_info) (d2 : F_vg.Disj F_vids) (d3 : F_vg.Disj F_facts) :
    Refines Γ H (_root_.qbe_tv.check_facts vg f info vids facts) (Px.qbe_tv.check_facts vg' f' info' vids' facts') (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.check_facts Px.qbe_tv.check_facts; prefine
theorem _root_.Px.qbe_tv.pending_atom.ref {H : Heap} {F_tv : Locs} {tv : (Pion.Array Aeneas.Std.I32)} {tv' : _} {a : _root_.qbe_tv.Atom} (h_tv : H.rep F_tv tv tv')  :
    Refines Γ H (_root_.qbe_tv.pending_atom tv a) (Px.qbe_tv.pending_atom tv' a) (Ok .none .none H) := by
  unfold _root_.qbe_tv.pending_atom Px.qbe_tv.pending_atom; prefine
theorem _root_.Px.qbe_tv.pending_operand.ref {H : Heap} {F_tv : Locs} {tv : (Pion.Array Aeneas.Std.I32)} {tv' : _} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} (h_tv : H.rep F_tv tv tv') (h_inst : H.rep F_inst inst inst')  :
    Refines Γ H (_root_.qbe_tv.pending_operand tv inst) (Px.qbe_tv.pending_operand tv' inst') (Ok .none .none H) := by
  unfold _root_.qbe_tv.pending_operand Px.qbe_tv.pending_operand; prefine
theorem _root_.Px.qbe_tv.src_inst_is_effect.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} {b : Aeneas.Std.I32} {i : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_svid : H.rep F_svid svid svid') (h_inst : H.rep F_inst inst inst')  :
    Refines Γ H (_root_.qbe_tv.src_inst_is_effect vg svid inst b i) (Px.qbe_tv.src_inst_is_effect vg' svid' inst' b i) (Ok .none .none H) := by
  unfold _root_.qbe_tv.src_inst_is_effect Px.qbe_tv.src_inst_is_effect; prefine
theorem _root_.Px.qbe_tv.blk_has_phi_leaf.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {b : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_svid : H.rep F_svid svid svid')  :
    Refines Γ H (_root_.qbe_tv.blk_has_phi_leaf vg f svid b) (Px.qbe_tv.blk_has_phi_leaf vg' f' svid' b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.blk_has_phi_leaf Px.qbe_tv.blk_has_phi_leaf; prefine
theorem _root_.Px.qbe_tv.is_trivial.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {b : Aeneas.Std.I32} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.is_trivial f b) (Px.qbe_tv.is_trivial f' b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.is_trivial Px.qbe_tv.is_trivial; prefine
theorem _root_.Px.qbe_tv.is_pure_jmp.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {b : Aeneas.Std.I32} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.is_pure_jmp f b) (Px.qbe_tv.is_pure_jmp f' b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.is_pure_jmp Px.qbe_tv.is_pure_jmp; prefine
theorem _root_.Px.qbe_tv.resolve_trivial.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {b0 : Aeneas.Std.I32} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.resolve_trivial f b0) (Px.qbe_tv.resolve_trivial f' b0) (Ok .none .none H) := by
  unfold _root_.qbe_tv.resolve_trivial Px.qbe_tv.resolve_trivial; prefine
theorem _root_.Px.qbe_tv.src_join.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {b : Aeneas.Std.I32} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.src_join f b) (Px.qbe_tv.src_join f' b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.src_join Px.qbe_tv.src_join; prefine
theorem _root_.Px.qbe_tv.src_join_ok.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {sc : Aeneas.Std.I32} {F_schain : Locs} {schain : (Pion.Array Aeneas.Std.I32)} {schain' : _} (h_vg : H.rep F_vg vg vg') (h_src : H.rep F_src src src') (h_svid : H.rep F_svid svid svid') (h_schain : H.rep F_schain schain schain')  :
    Refines Γ H (_root_.qbe_tv.src_join_ok vg src svid sc schain) (Px.qbe_tv.src_join_ok vg' src' svid' sc schain') (Ok .none .none H) := by
  unfold _root_.qbe_tv.src_join_ok Px.qbe_tv.src_join_ok; prefine
theorem _root_.Px.qbe_tv.is_pure_branch.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {b : Aeneas.Std.I32} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.is_pure_branch f b) (Px.qbe_tv.is_pure_branch f' b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.is_pure_branch Px.qbe_tv.is_pure_branch; prefine
theorem _root_.Px.qbe_tv.phis_kept.ref {H : Heap} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_ti : Locs} {ti : _root_.qbe_tv.FnInfo} {ti' : _} {b : Aeneas.Std.I32} (h_src : H.rep F_src src src') (h_ti : H.rep F_ti ti ti')  :
    Refines Γ H (_root_.qbe_tv.phis_kept src ti b) (Px.qbe_tv.phis_kept src' ti' b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.phis_kept Px.qbe_tv.phis_kept; prefine
theorem _root_.Px.qbe_tv.view_jmp.ref {H : Heap} {v : _root_.qbe_tv.TView}   :
    Refines Γ H (_root_.qbe_tv.view_jmp v) (Px.qbe_tv.view_jmp v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.view_jmp Px.qbe_tv.view_jmp; prefine
theorem _root_.Px.qbe_tv.store_view.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {w : _root_.qbe_tv.MemWidth} {v : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.store_view vg w v) (Px.qbe_tv.store_view vg' w v) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.store_view Px.qbe_tv.store_view; prefine
theorem _root_.Px.qbe_tv.store_cls.ref {H : Heap} {w : _root_.qbe_tv.MemWidth}   :
    Refines Γ H (_root_.qbe_tv.store_cls w) (Px.qbe_tv.store_cls w) (Ok .none .none H) := by
  unfold _root_.qbe_tv.store_cls Px.qbe_tv.store_cls; prefine
theorem _root_.Px.qbe_tv.assign_tgt.ref {H : Heap} {F_ts : Locs} {ts : _root_.qbe_tv.TgtState} {ts' : _} {td : Aeneas.Std.I32} {v : Aeneas.Std.I32} (h_ts : H.rep F_ts ts ts')  :
    Refines Γ H (_root_.qbe_tv.assign_tgt ts td v) (Px.qbe_tv.assign_tgt ts' td v) (Ok F_ts F_ts H) := by
  unfold _root_.qbe_tv.assign_tgt Px.qbe_tv.assign_tgt; prefine
theorem _root_.Px.qbe_tv.find_phi.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {b : Aeneas.Std.I32} {d : Aeneas.Std.I32} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.find_phi f b d) (Px.qbe_tv.find_phi f' b d) (Ok .none .none H) := by
  unfold _root_.qbe_tv.find_phi Px.qbe_tv.find_phi; prefine
theorem _root_.Px.qbe_tv.bm_add.ref {H : Heap} {F_ts : Locs} {ts : _root_.qbe_tv.TgtState} {ts' : _} {tb : Aeneas.Std.I32} {sb : Aeneas.Std.I32} (h_ts : H.rep F_ts ts ts')  :
    Refines Γ H (_root_.qbe_tv.bm_add ts tb sb) (Px.qbe_tv.bm_add ts' tb sb) (Ok F_ts F_ts H) := by
  unfold _root_.qbe_tv.bm_add Px.qbe_tv.bm_add; prefine
theorem _root_.Px.qbe_tv.bm_sorted.ref {H : Heap} {F_ts : Locs} {ts : _root_.qbe_tv.TgtState} {ts' : _} {which : Aeneas.Std.I32} (h_ts : H.rep F_ts ts ts')  :
    Refines Γ H (_root_.qbe_tv.bm_sorted ts which) (Px.qbe_tv.bm_sorted ts' which) (Ok .none .none H) := by
  unfold _root_.qbe_tv.bm_sorted Px.qbe_tv.bm_sorted; prefine
theorem _root_.Px.qbe_tv.fact_subset.ref {H : Heap} {F_a : Locs} {a : (Pion.Array _root_.qbe_tv.Fact)} {a' : _} {F_b : Locs} {b : (Pion.Array _root_.qbe_tv.Fact)} {b' : _} (h_a : H.rep F_a a a') (h_b : H.rep F_b b b')  :
    Refines Γ H (_root_.qbe_tv.fact_subset a b) (Px.qbe_tv.fact_subset a' b') (Ok .none .none H) := by
  unfold _root_.qbe_tv.fact_subset Px.qbe_tv.fact_subset; prefine
theorem _root_.Px.qbe_tv.map_head_phis.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_ts : Locs} {ts : _root_.qbe_tv.TgtState} {ts' : _} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_si : Locs} {si : _root_.qbe_tv.FnInfo} {si' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} {sb : Aeneas.Std.I32} {tb : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_ts : H.rep F_ts ts ts') (h_src : H.rep F_src src src') (h_si : H.rep F_si si si') (h_svid : H.rep F_svid svid svid') (h_tgt : H.rep F_tgt tgt tgt') (d0 : F_vg.Disj F_ts) (d1 : F_vg.Disj F_src) (d2 : F_vg.Disj F_si) (d3 : F_vg.Disj F_svid) (d4 : F_vg.Disj F_tgt) (d5 : F_ts.Disj F_src) (d6 : F_ts.Disj F_si) (d7 : F_ts.Disj F_svid) (d8 : F_ts.Disj F_tgt) :
    Refines Γ H (_root_.qbe_tv.map_head_phis vg ts src si svid tgt sb tb) (Px.qbe_tv.map_head_phis vg' ts' src' si' svid' tgt' sb tb) (Ok (F_vg.or F_ts) (F_vg.or F_ts) H) := by
  unfold _root_.qbe_tv.map_head_phis Px.qbe_tv.map_head_phis; prefine
theorem _root_.Px.qbe_tv.is_phi_of_blk.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {b : Aeneas.Std.I32} {a : _root_.qbe_tv.Atom} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.is_phi_of_blk f b a) (Px.qbe_tv.is_phi_of_blk f' b a) (Ok .none .none H) := by
  unfold _root_.qbe_tv.is_phi_of_blk Px.qbe_tv.is_phi_of_blk; prefine
theorem _root_.Px.qbe_tv.is_load.ref {H : Heap} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} (h_inst : H.rep F_inst inst inst')  :
    Refines Γ H (_root_.qbe_tv.is_load inst) (Px.qbe_tv.is_load inst') (Ok .none .none H) := by
  unfold _root_.qbe_tv.is_load Px.qbe_tv.is_load; prefine
theorem _root_.Px.qbe_tv.empty_hop.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {s : Aeneas.Std.I32} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.empty_hop f s) (Px.qbe_tv.empty_hop f' s) (Ok .none .none H) := by
  unfold _root_.qbe_tv.empty_hop Px.qbe_tv.empty_hop; prefine
theorem _root_.Px.qbe_tv.empty_diamond.ref {H : Heap} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {b : Aeneas.Std.I32} (h_f : H.rep F_f f f')  :
    Refines Γ H (_root_.qbe_tv.empty_diamond f b) (Px.qbe_tv.empty_diamond f' b) (Ok .none .none H) := by
  unfold _root_.qbe_tv.empty_diamond Px.qbe_tv.empty_diamond; prefine
theorem _root_.Px.qbe_tv.sel_hints.ref {H : Heap} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_si : Locs} {si : _root_.qbe_tv.FnInfo} {si' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} {F_ti : Locs} {ti : _root_.qbe_tv.FnInfo} {ti' : _} (h_src : H.rep F_src src src') (h_si : H.rep F_si si si') (h_tgt : H.rep F_tgt tgt tgt') (h_ti : H.rep F_ti ti ti')  :
    Refines Γ H (_root_.qbe_tv.sel_hints src si tgt ti) (Px.qbe_tv.sel_hints src' si' tgt' ti') (Ok .none .none H) := by
  unfold _root_.qbe_tv.sel_hints Px.qbe_tv.sel_hints; prefine
theorem _root_.Px.qbe_tv.check_vg_dag.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.check_vg_dag vg) (Px.qbe_tv.check_vg_dag vg') (Ok .none .none H) := by
  unfold _root_.qbe_tv.check_vg_dag Px.qbe_tv.check_vg_dag; prefine
theorem _root_.Px.qbe_tv.vids_ok.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} {n : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_vids : H.rep F_vids vids vids')  :
    Refines Γ H (_root_.qbe_tv.vids_ok vg vids n) (Px.qbe_tv.vids_ok vg' vids' n) (Ok .none .none H) := by
  unfold _root_.qbe_tv.vids_ok Px.qbe_tv.vids_ok; prefine
theorem _root_.Px.qbe_tv.tgt_effect_c.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_tvid : Locs} {tvid : (Pion.Array Aeneas.Std.I32)} {tvid' : _} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} (h_vg : H.rep F_vg vg vg') (h_tvid : H.rep F_tvid tvid tvid') (h_inst : H.rep F_inst inst inst') (d0 : F_vg.Disj F_tvid) (d1 : F_vg.Disj F_inst) :
    Refines Γ H (_root_.qbe_tv.tgt_effect_c vg tvid inst) (Px.qbe_tv.tgt_effect_c vg' tvid' inst') (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.tgt_effect_c Px.qbe_tv.tgt_effect_c; prefine
theorem _root_.Px.qbe_tv.check_tgt_defs.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_info : Locs} {info : _root_.qbe_tv.FnInfo} {info' : _} {F_tvid : Locs} {tvid : (Pion.Array Aeneas.Std.I32)} {tvid' : _} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_info : H.rep F_info info info') (h_tvid : H.rep F_tvid tvid tvid') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_info) (d2 : F_vg.Disj F_tvid) :
    Refines Γ H (_root_.qbe_tv.check_tgt_defs vg f info tvid) (Px.qbe_tv.check_tgt_defs vg' f' info' tvid') (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.check_tgt_defs Px.qbe_tv.check_tgt_defs; prefine
theorem _root_.Px.qbe_tv.bm_has.ref {H : Heap} {F_cert : Locs} {cert : _root_.qbe_tv.Cert} {cert' : _} {tb : Aeneas.Std.I32} {sb : Aeneas.Std.I32} (h_cert : H.rep F_cert cert cert')  :
    Refines Γ H (_root_.qbe_tv.bm_has cert tb sb) (Px.qbe_tv.bm_has cert' tb sb) (Ok .none .none H) := by
  unfold _root_.qbe_tv.bm_has Px.qbe_tv.bm_has; prefine
theorem _root_.Px.qbe_tv.skip_src_pure.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {b : Aeneas.Std.I32} {x0 : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_svid : H.rep F_svid svid svid')  :
    Refines Γ H (_root_.qbe_tv.skip_src_pure vg f svid b x0) (Px.qbe_tv.skip_src_pure vg' f' svid' b x0) (Ok .none .none H) := by
  unfold _root_.qbe_tv.skip_src_pure Px.qbe_tv.skip_src_pure; prefine
theorem _root_.Px.qbe_tv.tgt_pure_c.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_tvid : Locs} {tvid : (Pion.Array Aeneas.Std.I32)} {tvid' : _} {b : Aeneas.Std.I32} {i : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_tvid : H.rep F_tvid tvid tvid') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_tvid) :
    Refines Γ H (_root_.qbe_tv.tgt_pure_c vg f tvid b i) (Px.qbe_tv.tgt_pure_c vg' f' tvid' b i) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.tgt_pure_c Px.qbe_tv.tgt_pure_c; prefine
theorem _root_.Px.qbe_tv.skip_tgt_pure.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_tvid : Locs} {tvid : (Pion.Array Aeneas.Std.I32)} {tvid' : _} {b : Aeneas.Std.I32} {x0 : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_tvid : H.rep F_tvid tvid tvid') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_tvid) :
    Refines Γ H (_root_.qbe_tv.skip_tgt_pure vg f tvid b x0) (Px.qbe_tv.skip_tgt_pure vg' f' tvid' b x0) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.skip_tgt_pure Px.qbe_tv.skip_tgt_pure; prefine
theorem _root_.Px.qbe_tv.same_result.ref {H : Heap} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {F_tvid : Locs} {tvid : (Pion.Array Aeneas.Std.I32)} {tvid' : _} {sd : Aeneas.Std.I32} {td : Aeneas.Std.I32} (h_svid : H.rep F_svid svid svid') (h_tvid : H.rep F_tvid tvid tvid')  :
    Refines Γ H (_root_.qbe_tv.same_result svid tvid sd td) (Px.qbe_tv.same_result svid' tvid' sd td) (Ok .none .none H) := by
  unfold _root_.qbe_tv.same_result Px.qbe_tv.same_result; prefine
theorem _root_.Px.qbe_tv.src_skippable.ref {H : Heap} {F_inst : Locs} {inst : _root_.qbe_tv.Inst} {inst' : _} (h_inst : H.rep F_inst inst inst')  :
    Refines Γ H (_root_.qbe_tv.src_skippable inst) (Px.qbe_tv.src_skippable inst') (Ok .none .none H) := by
  unfold _root_.qbe_tv.src_skippable Px.qbe_tv.src_skippable; prefine
theorem _root_.Px.qbe_tv.head_ok.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_svid : Locs} {svid : (Pion.Array Aeneas.Std.I32)} {svid' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} {F_tvid : Locs} {tvid : (Pion.Array Aeneas.Std.I32)} {tvid' : _} {sb : Aeneas.Std.I32} {tb : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_src : H.rep F_src src src') (h_svid : H.rep F_svid svid svid') (h_tgt : H.rep F_tgt tgt tgt') (h_tvid : H.rep F_tvid tvid tvid')  :
    Refines Γ H (_root_.qbe_tv.head_ok vg src svid tgt tvid sb tb) (Px.qbe_tv.head_ok vg' src' svid' tgt' tvid' sb tb) (Ok .none F_vg H) := by
  unfold _root_.qbe_tv.head_ok Px.qbe_tv.head_ok; prefine
theorem _root_.Px.qbe_tv.absorb_ok.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} {F_tvid : Locs} {tvid : (Pion.Array Aeneas.Std.I32)} {tvid' : _} {m : Aeneas.Std.I32} {pred : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_tgt : H.rep F_tgt tgt tgt') (h_tvid : H.rep F_tvid tvid tvid') (d0 : F_vg.Disj F_tgt) (d1 : F_vg.Disj F_tvid) :
    Refines Γ H (_root_.qbe_tv.absorb_ok vg tgt tvid m pred) (Px.qbe_tv.absorb_ok vg' tgt' tvid' m pred) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.absorb_ok Px.qbe_tv.absorb_ok; prefine
theorem _root_.Px.qbe_tv.src_enter_scope_ok.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} {F_tvid : Locs} {tvid : (Pion.Array Aeneas.Std.I32)} {tvid' : _} {tc : Aeneas.Std.I32} {sj : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg') (h_tgt : H.rep F_tgt tgt tgt') (h_tvid : H.rep F_tvid tvid tvid')  :
    Refines Γ H (_root_.qbe_tv.src_enter_scope_ok vg tgt tvid tc sj) (Px.qbe_tv.src_enter_scope_ok vg' tgt' tvid' tc sj) (Ok .none .none H) := by
  unfold _root_.qbe_tv.src_enter_scope_ok Px.qbe_tv.src_enter_scope_ok; prefine
theorem _root_.Px.qbe_tv.cmp_zero.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {c : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.cmp_zero vg c) (Px.qbe_tv.cmp_zero vg' c) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.cmp_zero Px.qbe_tv.cmp_zero; prefine
end QbeTvRef
