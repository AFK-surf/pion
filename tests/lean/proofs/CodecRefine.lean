import PionLean.Refine
import Models.Codec
import Px.Codec
/-! `tests/lean/codec` refines its model. -/
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 1000000

instance : Plain Pt.codec.Desc := {}

set_option Elab.async false
set_option linter.unusedVariables false
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace CodecRef
variable {Γ : Ctx}
theorem _root_.Px.codec.desc_valid.ref {H : Heap} {d : _root_.codec.Desc}   :
    Refines Γ H (_root_.codec.desc_valid d) (Px.codec.desc_valid d) (Ok .none .none H) := by
  unfold _root_.codec.desc_valid Px.codec.desc_valid; prefine
theorem _root_.Px.codec.unpack.ref {H : Heap} {raw : Aeneas.Std.U64}   :
    Refines Γ H (_root_.codec.unpack raw) (Px.codec.unpack raw) (Ok .none .none H) := by
  unfold _root_.codec.unpack Px.codec.unpack; prefine
theorem _root_.Px.codec.restrict_rights.ref {H : Heap} {raw : Aeneas.Std.U64} {mask : Aeneas.Std.U64}   :
    Refines Γ H (_root_.codec.restrict_rights raw mask) (Px.codec.restrict_rights raw mask) (Ok .none .none H) := by
  unfold _root_.codec.restrict_rights Px.codec.restrict_rights; prefine
theorem _root_.Px.codec.pack.ref {H : Heap} {d : _root_.codec.Desc}   :
    Refines Γ H (_root_.codec.pack d) (Px.codec.pack d) (Ok .none .none H) := by
  unfold _root_.codec.pack Px.codec.pack; prefine
end CodecRef
