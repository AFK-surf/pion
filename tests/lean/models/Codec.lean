import PionLean
import Pt.Codec
/-!
The pure model of `tests/lean/codec` that the proofs in `tests/lean/proofs` are about: every function is a `Result`
over plain values. It is kept by hand next to the program, and `PionProofs.CodecRefine` proves that the program
which `pionc extract-lean` gives (`Px.codec`) refines it.
-/
open Aeneas Aeneas.Std Result ControlFlow Error Pion
set_option linter.dupNamespace false
set_option linter.unusedVariables false
set_option maxHeartbeats 1000000
set_option maxRecDepth 2048

namespace codec

/-- Pion `codec::Desc`. -/
abbrev Desc := Pt.codec.Desc
@[match_pattern] abbrev Desc.mk := @Pt.codec.Desc.mk

/-- `fn:codec::desc_valid` -/
def desc_valid (d : codec.Desc) :
    Aeneas.Std.Result Bool := do
  Aeneas.Std.Result.ok ((((Decidable.decide (d.tag <= 15#u64)) && (Decidable.decide (d.rights <= 15#u64))) && (Decidable.decide (d.badge <= 16777215#u64))) && (Decidable.decide (d.pfn <= 4294967295#u64)))

/-- `fn:codec::pack` -/
def pack (d : codec.Desc) :
    Aeneas.Std.Result (Option Aeneas.Std.U64) := do
  let __t ← codec.desc_valid d
  if (!__t) then
    Aeneas.Std.Result.ok (Option.none : (Option Aeneas.Std.U64))
  else
    let a ← Pion.U64.shl d.rights 4#u64
    let b ← Pion.U64.shl d.badge 8#u64
    let c ← Pion.U64.shl d.pfn 32#u64
    Aeneas.Std.Result.ok (Option.some (Pion.U64.bor (Pion.U64.bor (Pion.U64.bor d.tag a) b) c) : (Option Aeneas.Std.U64))

/-- `fn:codec::unpack` -/
def unpack (raw : Aeneas.Std.U64) :
    Aeneas.Std.Result codec.Desc := do
  let r ← Pion.U64.shr raw 4#u64
  let b ← Pion.U64.shr raw 8#u64
  let p ← Pion.U64.shr raw 32#u64
  Aeneas.Std.Result.ok (codec.Desc.mk (Pion.U64.band raw 15#u64) (Pion.U64.band r 15#u64) (Pion.U64.band b 16777215#u64) p)

/-- `fn:codec::restrict_rights` -/
def restrict_rights (raw : Aeneas.Std.U64) (mask : Aeneas.Std.U64) :
    Aeneas.Std.Result Aeneas.Std.U64 := do
  let r ← Pion.U64.shr raw 4#u64
  let kept := (Pion.U64.band (Pion.U64.band r mask) 15#u64)
  let shifted ← Pion.U64.shl kept 4#u64
  Aeneas.Std.Result.ok (Pion.U64.bor (Pion.U64.band raw 18446744073709551375#u64) shifted)

end codec
