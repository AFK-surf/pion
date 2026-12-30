import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0_canon0a
import PionProofs.QbeTvRefine.L0_canon0b
import Px.QbeTv.M0
import Px.QbeTv.M1
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
theorem _root_.Px.qbe_tv.binop_tag.ref {H : Heap} {op : _root_.qbe_tv.BinOp}   :
    Refines Γ H (_root_.qbe_tv.binop_tag op) (Px.qbe_tv.binop_tag op) (Ok .none .none H) := by
  unfold _root_.qbe_tv.binop_tag Px.qbe_tv.binop_tag; prefine
theorem _root_.Px.qbe_tv.sym_node_hash.ref {H : Heap} {n : _root_.qbe_tv.SymNode}   :
    Refines Γ H (_root_.qbe_tv.sym_node_hash n) (Px.qbe_tv.sym_node_hash n) (Ok .none .none H) := by
  unfold _root_.qbe_tv.sym_node_hash Px.qbe_tv.sym_node_hash; prefine
theorem _root_.Px.qbe_tv.vg_build_buckets.ref {H : Heap} {F_nodes : Locs} {nodes : (Pion.Array _root_.qbe_tv.SymNode)} {nodes' : _} {cap : Aeneas.Std.I32} (h_nodes : H.rep F_nodes nodes nodes')  :
    Refines Γ H (_root_.qbe_tv.vg_build_buckets nodes cap) (Px.qbe_tv.vg_build_buckets nodes' cap) (Ok .none .none H) := by
  unfold _root_.qbe_tv.vg_build_buckets Px.qbe_tv.vg_build_buckets; prefine
theorem _root_.Px.qbe_tv.vg_intern.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {n : _root_.qbe_tv.SymNode} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_intern vg n) (Px.qbe_tv.vg_intern vg' n) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.vg_intern Px.qbe_tv.vg_intern; prefine
theorem _root_.Px.qbe_tv.vg_cls.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {v : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_cls vg v) (Px.qbe_tv.vg_cls vg' v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.vg_cls Px.qbe_tv.vg_cls; prefine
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
theorem _root_.Px.qbe_tv.as_signed.ref {H : Heap} {cls : _root_.qbe_tv.Cls} {v : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.as_signed cls v) (Px.qbe_tv.as_signed cls v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.as_signed Px.qbe_tv.as_signed; prefine
theorem _root_.Px.qbe_tv.ctz_cls.ref {H : Heap} {cls : _root_.qbe_tv.Cls} {v : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.ctz_cls cls v) (Px.qbe_tv.ctz_cls cls v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.ctz_cls Px.qbe_tv.ctz_cls; prefine
theorem _root_.Px.qbe_tv.clz_cls.ref {H : Heap} {cls : _root_.qbe_tv.Cls} {v : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.clz_cls cls v) (Px.qbe_tv.clz_cls cls v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.clz_cls Px.qbe_tv.clz_cls; prefine
theorem _root_.Px.qbe_tv.bswap_cls.ref {H : Heap} {cls : _root_.qbe_tv.Cls} {v : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.bswap_cls cls v) (Px.qbe_tv.bswap_cls cls v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.bswap_cls Px.qbe_tv.bswap_cls; prefine
theorem _root_.Px.qbe_tv.eval_un_const.ref {H : Heap} {cls : _root_.qbe_tv.Cls} {op : _root_.qbe_tv.UnOp} {v : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.eval_un_const cls op v) (Px.qbe_tv.eval_un_const cls op v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.eval_un_const Px.qbe_tv.eval_un_const; prefine
theorem _root_.Px.qbe_tv.all_ones.ref {H : Heap} {cls : _root_.qbe_tv.Cls}   :
    Refines Γ H (_root_.qbe_tv.all_ones cls) (Px.qbe_tv.all_ones cls) (Ok .none .none H) := by
  unfold _root_.qbe_tv.all_ones Px.qbe_tv.all_ones; prefine
theorem _root_.Px.qbe_tv.is_safe_div_const.ref {H : Heap} {cls : _root_.qbe_tv.Cls} {op : _root_.qbe_tv.BinOp} {lhs_const : (Option Aeneas.Std.U64)} {rhs_val : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.is_safe_div_const cls op lhs_const rhs_val) (Px.qbe_tv.is_safe_div_const cls op lhs_const rhs_val) (Ok .none .none H) := by
  unfold _root_.qbe_tv.is_safe_div_const Px.qbe_tv.is_safe_div_const; prefine
theorem _root_.Px.qbe_tv.eval_bin_const.ref {H : Heap} {cls : _root_.qbe_tv.Cls} {op : _root_.qbe_tv.BinOp} {a0 : Aeneas.Std.U64} {b0 : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.eval_bin_const cls op a0 b0) (Px.qbe_tv.eval_bin_const cls op a0 b0) (Ok .none .none H) := by
  unfold _root_.qbe_tv.eval_bin_const Px.qbe_tv.eval_bin_const; prefine
theorem _root_.Px.qbe_tv.log2_exact.ref {H : Heap} {cls : _root_.qbe_tv.Cls} {y : Aeneas.Std.U64}   :
    Refines Γ H (_root_.qbe_tv.log2_exact cls y) (Px.qbe_tv.log2_exact cls y) (Ok .none .none H) := by
  unfold _root_.qbe_tv.log2_exact Px.qbe_tv.log2_exact; prefine
inductive Calls_fits_bits : CallSpec → Prop
  | fits_bits {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {v : Aeneas.Std.I32} {w : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  : Calls_fits_bits { β := (Bool), id := "fn:qbe_tv::fits_bits", env := [], args := [Codec.encode vg', Codec.encode v, Codec.encode w], H := H, Q := fun ret' H' => ∃ ret, (_root_.qbe_tv.fits_bits vg v w) = .ok ret ∧ (Ok .none .none H) ret ret' H' }
theorem _root_.Px.qbe_tv.fits_bits.rref [k : Γ.Knows Calls_fits_bits] {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {v : Aeneas.Std.I32} {w : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.fits_bits vg v w) (Px.qbe_tv.fits_bits vg' v w) (Ok .none .none H) := k.ref (.fits_bits h_vg)
theorem _root_.Px.qbe_tv.fits_bits.body.ref [Γ.Knows Calls_fits_bits] {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {v : Aeneas.Std.I32} {w : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.fits_bits vg v w) (Px.qbe_tv.fits_bits.body vg' v w) (Ok .none .none H) := by
  unfold _root_.qbe_tv.fits_bits Px.qbe_tv.fits_bits.body; prefine
theorem Calls_fits_bits.known : Γ.Knows Calls_fits_bits := by
  refine Ctx.recur (cs := Px.qbe_tv.«codes 1») fun s hs => ?_
  cases hs with
  | fits_bits h_vg => exact ⟨Px.qbe_tv.fits_bits.code, _, by simp [Px.qbe_tv.«codes 1»], by
      simp only [Px.qbe_tv.fits_bits.code, decodeM, Codec.decode_encode, pionM_pure_bind], Px.qbe_tv.fits_bits.body.ref (Γ := Γ.know Calls_fits_bits) h_vg⟩
theorem _root_.Px.qbe_tv.fits_bits.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {v : Aeneas.Std.I32} {w : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.fits_bits vg v w) (Px.qbe_tv.fits_bits vg' v w) (Ok .none .none H) := (Calls_fits_bits.known (Γ := Γ)).ref (.fits_bits h_vg)
theorem _root_.Px.qbe_tv.is_bool_node.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {v : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.is_bool_node vg v) (Px.qbe_tv.is_bool_node vg' v) (Ok .none .none H) := by
  unfold _root_.qbe_tv.is_bool_node Px.qbe_tv.is_bool_node; prefine
inductive Calls_vg_canon_un : CallSpec → Prop
  | vg_canon_un {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {cls : _root_.qbe_tv.Cls} {op : _root_.qbe_tv.UnOp} {a : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  : Calls_vg_canon_un { β := (I32 × (Obj Pt.qbe_tv.ValGraph)), id := "fn:qbe_tv::vg_canon_un", env := [], args := [Codec.encode vg', Codec.encode cls, Codec.encode op, Codec.encode a], H := H, Q := fun ret' H' => ∃ ret, (_root_.qbe_tv.vg_canon_un vg cls op a) = .ok ret ∧ (Ok F_vg F_vg H) ret ret' H' }
theorem _root_.Px.qbe_tv.vg_canon_un.rref [k : Γ.Knows Calls_vg_canon_un] {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {cls : _root_.qbe_tv.Cls} {op : _root_.qbe_tv.UnOp} {a : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_canon_un vg cls op a) (Px.qbe_tv.vg_canon_un vg' cls op a) (Ok F_vg F_vg H) := k.ref (.vg_canon_un h_vg)
theorem _root_.Px.qbe_tv.vg_canon_un.body.ref [Γ.Knows Calls_vg_canon_un] {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {cls : _root_.qbe_tv.Cls} {op : _root_.qbe_tv.UnOp} {a : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_canon_un vg cls op a) (Px.qbe_tv.vg_canon_un.body vg' cls op a) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.vg_canon_un Px.qbe_tv.vg_canon_un.body; prefine
theorem Calls_vg_canon_un.known : Γ.Knows Calls_vg_canon_un := by
  refine Ctx.recur (cs := Px.qbe_tv.«codes 1») fun s hs => ?_
  cases hs with
  | vg_canon_un h_vg => exact ⟨Px.qbe_tv.vg_canon_un.code, _, by simp [Px.qbe_tv.«codes 1»], by
      simp only [Px.qbe_tv.vg_canon_un.code, decodeM, Codec.decode_encode, pionM_pure_bind], Px.qbe_tv.vg_canon_un.body.ref (Γ := Γ.know Calls_vg_canon_un) h_vg⟩
theorem _root_.Px.qbe_tv.vg_canon_un.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {cls : _root_.qbe_tv.Cls} {op : _root_.qbe_tv.UnOp} {a : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_canon_un vg cls op a) (Px.qbe_tv.vg_canon_un vg' cls op a) (Ok F_vg F_vg H) := (Calls_vg_canon_un.known (Γ := Γ)).ref (.vg_canon_un h_vg)
theorem _root_.Px.qbe_tv.binop_arg_cls.ref {H : Heap} {op : _root_.qbe_tv.BinOp} {cls : _root_.qbe_tv.Cls} {n : Aeneas.Std.I32}   :
    Refines Γ H (_root_.qbe_tv.binop_arg_cls op cls n) (Px.qbe_tv.binop_arg_cls op cls n) (Ok .none .none H) := by
  unfold _root_.qbe_tv.binop_arg_cls Px.qbe_tv.binop_arg_cls; prefine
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
  refine Ctx.recur (cs := Px.qbe_tv.«codes 1») fun s hs => ?_
  cases hs with
  | vg_canon_bin h_vg => exact ⟨Px.qbe_tv.vg_canon_bin.code, _, by simp [Px.qbe_tv.«codes 1»], by
      simp only [Px.qbe_tv.vg_canon_bin.code, decodeM, Codec.decode_encode, pionM_pure_bind], Px.qbe_tv.vg_canon_bin.body.ref (Γ := Γ.know Calls_vg_canon_bin) h_vg⟩
  | canon_bin_rconst h_vg => exact ⟨Px.qbe_tv.canon_bin_rconst.code, _, by simp [Px.qbe_tv.«codes 1»], by
      simp only [Px.qbe_tv.canon_bin_rconst.code, decodeM, Codec.decode_encode, pionM_pure_bind], Px.qbe_tv.canon_bin_rconst.body.ref (Γ := Γ.know Calls_vg_canon_bin) h_vg⟩
theorem _root_.Px.qbe_tv.vg_canon_bin.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {cls : _root_.qbe_tv.Cls} {op0 : _root_.qbe_tv.BinOp} {a0 : Aeneas.Std.I32} {b0 : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_canon_bin vg cls op0 a0 b0) (Px.qbe_tv.vg_canon_bin vg' cls op0 a0 b0) (Ok F_vg F_vg H) := (Calls_vg_canon_bin.known (Γ := Γ)).ref (.vg_canon_bin h_vg)
theorem _root_.Px.qbe_tv.canon_bin_rconst.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {cls : _root_.qbe_tv.Cls} {op : _root_.qbe_tv.BinOp} {a : Aeneas.Std.I32} {b : Aeneas.Std.I32} {y0 : Aeneas.Std.U64} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.canon_bin_rconst vg cls op a b y0) (Px.qbe_tv.canon_bin_rconst vg' cls op a b y0) (Ok F_vg F_vg H) := (Calls_vg_canon_bin.known (Γ := Γ)).ref (.canon_bin_rconst h_vg)
inductive Calls_vg_trunc_w : CallSpec → Prop
  | vg_trunc_w {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {v : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  : Calls_vg_trunc_w { β := (I32 × (Obj Pt.qbe_tv.ValGraph)), id := "fn:qbe_tv::vg_trunc_w", env := [], args := [Codec.encode vg', Codec.encode v], H := H, Q := fun ret' H' => ∃ ret, (_root_.qbe_tv.vg_trunc_w vg v) = .ok ret ∧ (Ok F_vg F_vg H) ret ret' H' }
theorem _root_.Px.qbe_tv.vg_trunc_w.rref [k : Γ.Knows Calls_vg_trunc_w] {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {v : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_trunc_w vg v) (Px.qbe_tv.vg_trunc_w vg' v) (Ok F_vg F_vg H) := k.ref (.vg_trunc_w h_vg)
theorem _root_.Px.qbe_tv.vg_trunc_w.body.ref [Γ.Knows Calls_vg_trunc_w] {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {v : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_trunc_w vg v) (Px.qbe_tv.vg_trunc_w.body vg' v) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.vg_trunc_w Px.qbe_tv.vg_trunc_w.body; prefine
theorem Calls_vg_trunc_w.known : Γ.Knows Calls_vg_trunc_w := by
  refine Ctx.recur (cs := Px.qbe_tv.«codes 1») fun s hs => ?_
  cases hs with
  | vg_trunc_w h_vg => exact ⟨Px.qbe_tv.vg_trunc_w.code, _, by simp [Px.qbe_tv.«codes 1»], by
      simp only [Px.qbe_tv.vg_trunc_w.code, decodeM, Codec.decode_encode, pionM_pure_bind], Px.qbe_tv.vg_trunc_w.body.ref (Γ := Γ.know Calls_vg_trunc_w) h_vg⟩
theorem _root_.Px.qbe_tv.vg_trunc_w.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {v : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_trunc_w vg v) (Px.qbe_tv.vg_trunc_w vg' v) (Ok F_vg F_vg H) := (Calls_vg_trunc_w.known (Γ := Γ)).ref (.vg_trunc_w h_vg)
theorem _root_.Px.qbe_tv.vg_use.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {cls : _root_.qbe_tv.Cls} {v : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vg_use vg cls v) (Px.qbe_tv.vg_use vg' cls v) (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.vg_use Px.qbe_tv.vg_use; prefine
theorem _root_.Px.qbe_tv.vid_mentions_blk.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {vid : Aeneas.Std.I32} {blk : Aeneas.Std.I32} (h_vg : H.rep F_vg vg vg')  :
    Refines Γ H (_root_.qbe_tv.vid_mentions_blk vg vid blk) (Px.qbe_tv.vid_mentions_blk vg' vid blk) (Ok .none .none H) := by
  unfold _root_.qbe_tv.vid_mentions_blk Px.qbe_tv.vid_mentions_blk; prefine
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
end QbeTvRef
