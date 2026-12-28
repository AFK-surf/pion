import PionLean
import Pt.QbeTv
/-!
The pure model of `tools/qbe_tv` that the proofs in `tests/lean/proofs` are about: every function is a `Result`
over plain values. It is kept by hand next to the program, and `PionProofs.QbeTvRefine` proves that the program
which `pionc extract-lean` gives (`Px.qbe_tv`) refines it.
-/
open Aeneas Aeneas.Std Result ControlFlow Error Pion
set_option linter.dupNamespace false
set_option linter.unusedVariables false
set_option maxHeartbeats 1000000
set_option maxRecDepth 2048

namespace qbe_tv

/-- Pion `qbe_tv::Cls`. -/
abbrev Cls := Pt.qbe_tv.Cls
@[match_pattern] abbrev Cls.W := @Pt.qbe_tv.Cls.W
@[match_pattern] abbrev Cls.L := @Pt.qbe_tv.Cls.L
deriving instance BEq for Pt.qbe_tv.Cls
instance : Pion.Eq Cls := { toBEq := inferInstance }

/-- Pion `qbe_tv::UnOp`. -/
abbrev UnOp := Pt.qbe_tv.UnOp
@[match_pattern] abbrev UnOp.Copy := @Pt.qbe_tv.UnOp.Copy
@[match_pattern] abbrev UnOp.Neg := @Pt.qbe_tv.UnOp.Neg
@[match_pattern] abbrev UnOp.ExtSB := @Pt.qbe_tv.UnOp.ExtSB
@[match_pattern] abbrev UnOp.ExtUB := @Pt.qbe_tv.UnOp.ExtUB
@[match_pattern] abbrev UnOp.ExtSH := @Pt.qbe_tv.UnOp.ExtSH
@[match_pattern] abbrev UnOp.ExtUH := @Pt.qbe_tv.UnOp.ExtUH
@[match_pattern] abbrev UnOp.ExtSW := @Pt.qbe_tv.UnOp.ExtSW
@[match_pattern] abbrev UnOp.ExtUW := @Pt.qbe_tv.UnOp.ExtUW
@[match_pattern] abbrev UnOp.Ctz := @Pt.qbe_tv.UnOp.Ctz
@[match_pattern] abbrev UnOp.Clz := @Pt.qbe_tv.UnOp.Clz
@[match_pattern] abbrev UnOp.Bswap := @Pt.qbe_tv.UnOp.Bswap
deriving instance BEq for Pt.qbe_tv.UnOp
instance : Pion.Eq UnOp := { toBEq := inferInstance }

/-- Pion `qbe_tv::BinOp`. -/
abbrev BinOp := Pt.qbe_tv.BinOp
@[match_pattern] abbrev BinOp.Add := @Pt.qbe_tv.BinOp.Add
@[match_pattern] abbrev BinOp.Sub := @Pt.qbe_tv.BinOp.Sub
@[match_pattern] abbrev BinOp.Mul := @Pt.qbe_tv.BinOp.Mul
@[match_pattern] abbrev BinOp.UMulH := @Pt.qbe_tv.BinOp.UMulH
@[match_pattern] abbrev BinOp.And := @Pt.qbe_tv.BinOp.And
@[match_pattern] abbrev BinOp.Or := @Pt.qbe_tv.BinOp.Or
@[match_pattern] abbrev BinOp.Xor := @Pt.qbe_tv.BinOp.Xor
@[match_pattern] abbrev BinOp.Shl := @Pt.qbe_tv.BinOp.Shl
@[match_pattern] abbrev BinOp.Shr := @Pt.qbe_tv.BinOp.Shr
@[match_pattern] abbrev BinOp.Sar := @Pt.qbe_tv.BinOp.Sar
@[match_pattern] abbrev BinOp.Ror := @Pt.qbe_tv.BinOp.Ror
@[match_pattern] abbrev BinOp.Div := @Pt.qbe_tv.BinOp.Div
@[match_pattern] abbrev BinOp.UDiv := @Pt.qbe_tv.BinOp.UDiv
@[match_pattern] abbrev BinOp.Rem := @Pt.qbe_tv.BinOp.Rem
@[match_pattern] abbrev BinOp.URem := @Pt.qbe_tv.BinOp.URem
@[match_pattern] abbrev BinOp.CEq := @Pt.qbe_tv.BinOp.CEq
@[match_pattern] abbrev BinOp.CNe := @Pt.qbe_tv.BinOp.CNe
@[match_pattern] abbrev BinOp.CSlt := @Pt.qbe_tv.BinOp.CSlt
@[match_pattern] abbrev BinOp.CSle := @Pt.qbe_tv.BinOp.CSle
@[match_pattern] abbrev BinOp.CSgt := @Pt.qbe_tv.BinOp.CSgt
@[match_pattern] abbrev BinOp.CSge := @Pt.qbe_tv.BinOp.CSge
@[match_pattern] abbrev BinOp.CUlt := @Pt.qbe_tv.BinOp.CUlt
@[match_pattern] abbrev BinOp.CUle := @Pt.qbe_tv.BinOp.CUle
@[match_pattern] abbrev BinOp.CUgt := @Pt.qbe_tv.BinOp.CUgt
@[match_pattern] abbrev BinOp.CUge := @Pt.qbe_tv.BinOp.CUge
deriving instance BEq for Pt.qbe_tv.BinOp
instance : Pion.Eq BinOp := { toBEq := inferInstance }

/-- Pion `qbe_tv::SymNode`. -/
abbrev SymNode := Pt.qbe_tv.SymNode
@[match_pattern] abbrev SymNode.SConst := @Pt.qbe_tv.SymNode.SConst
@[match_pattern] abbrev SymNode.SSym := @Pt.qbe_tv.SymNode.SSym
@[match_pattern] abbrev SymNode.SParam := @Pt.qbe_tv.SymNode.SParam
@[match_pattern] abbrev SymNode.SPhi := @Pt.qbe_tv.SymNode.SPhi
@[match_pattern] abbrev SymNode.SEffect := @Pt.qbe_tv.SymNode.SEffect
@[match_pattern] abbrev SymNode.SUn := @Pt.qbe_tv.SymNode.SUn
@[match_pattern] abbrev SymNode.SBin := @Pt.qbe_tv.SymNode.SBin
deriving instance BEq for Pt.qbe_tv.SymNode
instance : Pion.Eq SymNode := { toBEq := inferInstance }

/-- Pion struct `qbe_tv::ValGraph`. -/
structure ValGraph where
  nodes : (Pion.Array qbe_tv.SymNode)
  buckets : (Pion.Array Aeneas.Std.I32)

/-- Pion `qbe_tv::LKey`. -/
abbrev LKey := Pt.qbe_tv.LKey
@[match_pattern] abbrev LKey.mk := @Pt.qbe_tv.LKey.mk

/-- Pion `qbe_tv::Atom`. -/
abbrev Atom := Pt.qbe_tv.Atom
@[match_pattern] abbrev Atom.Temp := @Pt.qbe_tv.Atom.Temp
@[match_pattern] abbrev Atom.Const := @Pt.qbe_tv.Atom.Const
@[match_pattern] abbrev Atom.Sym := @Pt.qbe_tv.Atom.Sym
deriving instance BEq for Pt.qbe_tv.Atom
instance : Pion.Eq Atom := { toBEq := inferInstance }

/-- Pion `qbe_tv::CallArg`. -/
abbrev CallArg := Pt.qbe_tv.CallArg
@[match_pattern] abbrev CallArg.mk := @Pt.qbe_tv.CallArg.mk

/-- Pion `qbe_tv::PhiArm`. -/
abbrev PhiArm := Pt.qbe_tv.PhiArm
@[match_pattern] abbrev PhiArm.mk := @Pt.qbe_tv.PhiArm.mk

/-- Pion struct `qbe_tv::Phi`. -/
structure Phi where
  dst : Aeneas.Std.I32
  cls : qbe_tv.Cls
  arms : (Pion.Array qbe_tv.PhiArm)

/-- Pion `qbe_tv::MemWidth`. -/
abbrev MemWidth := Pt.qbe_tv.MemWidth
@[match_pattern] abbrev MemWidth.B1 := @Pt.qbe_tv.MemWidth.B1
@[match_pattern] abbrev MemWidth.B2 := @Pt.qbe_tv.MemWidth.B2
@[match_pattern] abbrev MemWidth.B4 := @Pt.qbe_tv.MemWidth.B4
@[match_pattern] abbrev MemWidth.B8 := @Pt.qbe_tv.MemWidth.B8
deriving instance BEq for Pt.qbe_tv.MemWidth
instance : Pion.Eq MemWidth := { toBEq := inferInstance }

/-- Pion enum `qbe_tv::Inst`. -/
inductive Inst where
  | Par (a0 : Aeneas.Std.I32) (a1 : qbe_tv.Cls) (a2 : Aeneas.Std.I32)
  | Un (a0 : Aeneas.Std.I32) (a1 : qbe_tv.Cls) (a2 : qbe_tv.UnOp) (a3 : qbe_tv.Atom)
  | Bin (a0 : Aeneas.Std.I32) (a1 : qbe_tv.Cls) (a2 : qbe_tv.BinOp) (a3 : qbe_tv.Atom) (a4 : qbe_tv.Atom)
  | Load (a0 : Aeneas.Std.I32) (a1 : qbe_tv.Cls) (a2 : qbe_tv.MemWidth) (a3 : Bool) (a4 : qbe_tv.Atom)
  | Store (a0 : qbe_tv.MemWidth) (a1 : qbe_tv.Atom) (a2 : qbe_tv.Atom)
  | Call (a0 : Aeneas.Std.I32) (a1 : qbe_tv.Cls) (a2 : Bool) (a3 : qbe_tv.Atom) (a4 : (Pion.Array qbe_tv.CallArg))
  | Alloc (a0 : Aeneas.Std.I32) (a1 : Aeneas.Std.I32) (a2 : Aeneas.Std.I32)
  | Sel (a0 : Aeneas.Std.I32) (a1 : qbe_tv.Cls) (a2 : qbe_tv.Atom) (a3 : qbe_tv.Atom) (a4 : qbe_tv.Atom)

/-- Pion `qbe_tv::Term`. -/
abbrev Term := Pt.qbe_tv.Term
@[match_pattern] abbrev Term.Jmp := @Pt.qbe_tv.Term.Jmp
@[match_pattern] abbrev Term.Jnz := @Pt.qbe_tv.Term.Jnz
@[match_pattern] abbrev Term.Ret := @Pt.qbe_tv.Term.Ret
@[match_pattern] abbrev Term.Hlt := @Pt.qbe_tv.Term.Hlt

/-- Pion struct `qbe_tv::Block`. -/
structure Block where
  id : Aeneas.Std.I32
  phis : (Pion.Array qbe_tv.Phi)
  insts : (Pion.Array qbe_tv.Inst)
  term : qbe_tv.Term

/-- Pion struct `qbe_tv::Func`. -/
structure Func where
  nparams : Aeneas.Std.I32
  ntemps : Aeneas.Std.I32
  blocks : (Pion.Array qbe_tv.Block)

/-- Pion struct `qbe_tv::FnInfo`. -/
structure FnInfo where
  nb : Aeneas.Std.I32
  nt : Aeneas.Std.I32
  ninst : Aeneas.Std.I32
  def_kind : (Pion.Array Aeneas.Std.I32)
  def_blk : (Pion.Array Aeneas.Std.I32)
  def_idx : (Pion.Array Aeneas.Std.I32)
  reach : (Pion.Array Bool)
  npred : (Pion.Array Aeneas.Std.I32)

/-- Pion `qbe_tv::Fact`. -/
abbrev Fact := Pt.qbe_tv.Fact
@[match_pattern] abbrev Fact.mk := @Pt.qbe_tv.Fact.mk

/-- Pion `qbe_tv::Step`. -/
abbrev Step := Pt.qbe_tv.Step
@[match_pattern] abbrev Step.MatchEff := @Pt.qbe_tv.Step.MatchEff
@[match_pattern] abbrev Step.SkipSrcReadOnly := @Pt.qbe_tv.Step.SkipSrcReadOnly
@[match_pattern] abbrev Step.SrcJmp := @Pt.qbe_tv.Step.SrcJmp
@[match_pattern] abbrev Step.SrcJoin := @Pt.qbe_tv.Step.SrcJoin
@[match_pattern] abbrev Step.TgtJmp := @Pt.qbe_tv.Step.TgtJmp
@[match_pattern] abbrev Step.BothJmp := @Pt.qbe_tv.Step.BothJmp
deriving instance BEq for Pt.qbe_tv.Step
instance : Pion.Eq Step := { toBEq := inferInstance }

/-- Pion `qbe_tv::EndCert`. -/
abbrev EndCert := Pt.qbe_tv.EndCert
@[match_pattern] abbrev EndCert.EndRet := @Pt.qbe_tv.EndCert.EndRet
@[match_pattern] abbrev EndCert.EndHlt := @Pt.qbe_tv.EndCert.EndHlt
@[match_pattern] abbrev EndCert.EndJmp := @Pt.qbe_tv.EndCert.EndJmp
@[match_pattern] abbrev EndCert.EndJnz := @Pt.qbe_tv.EndCert.EndJnz
@[match_pattern] abbrev EndCert.EndSrcBranch := @Pt.qbe_tv.EndCert.EndSrcBranch
@[match_pattern] abbrev EndCert.EndTgtBranch := @Pt.qbe_tv.EndCert.EndTgtBranch

/-- Pion struct `qbe_tv::PairCert`. -/
structure PairCert where
  sb : Aeneas.Std.I32
  tb : Aeneas.Std.I32
  entry : (Pion.Array qbe_tv.Fact)
  steps : (Pion.Array qbe_tv.Step)
  fin : qbe_tv.EndCert

/-- Pion struct `qbe_tv::TgtState`. -/
structure TgtState where
  tvid : (Pion.Array Aeneas.Std.I32)
  ps : (Pion.Array Aeneas.Std.I32)
  pt : (Pion.Array Aeneas.Std.I32)
  pe : (Pion.Array (Pion.Array qbe_tv.Fact))
  e_sp : (Pion.Array Aeneas.Std.I32)
  e_tp : (Pion.Array Aeneas.Std.I32)
  e_sh : (Pion.Array Aeneas.Std.I32)
  e_th : (Pion.Array Aeneas.Std.I32)
  e_fs : (Pion.Array (Pion.Array qbe_tv.Fact))
  cur_cf : (Pion.Array qbe_tv.Fact)
  phi_facts : Bool
  bm_t : (Pion.Array Aeneas.Std.I32)
  bm_s : (Pion.Array Aeneas.Std.I32)
  bm_head : (Pion.Array Aeneas.Std.I32)
  bm_next : (Pion.Array Aeneas.Std.I32)
  pq_head : (Pion.Array Aeneas.Std.I32)
  pq_next : (Pion.Array Aeneas.Std.I32)
  trace : (Pion.Array Aeneas.Std.I32)
  cur_steps : (Pion.Array qbe_tv.Step)
  cur_fin : qbe_tv.EndCert
  pcs : (Pion.Array qbe_tv.PairCert)

/-- Pion struct `qbe_tv::Cert`. -/
structure Cert where
  vg : qbe_tv.ValGraph
  svid : (Pion.Array Aeneas.Std.I32)
  tvid : (Pion.Array Aeneas.Std.I32)
  savail : (Pion.Array Bool)
  tavail : (Pion.Array Bool)
  facts : (Pion.Array qbe_tv.Fact)
  pairs : (Pion.Array qbe_tv.PairCert)
  bm_t : (Pion.Array Aeneas.Std.I32)
  bm_s : (Pion.Array Aeneas.Std.I32)

/-- Pion `qbe_tv::SByte`. -/
abbrev SByte := Pt.qbe_tv.SByte
@[match_pattern] abbrev SByte.K := @Pt.qbe_tv.SByte.K
@[match_pattern] abbrev SByte.B := @Pt.qbe_tv.SByte.B
@[match_pattern] abbrev SByte.S := @Pt.qbe_tv.SByte.S
@[match_pattern] abbrev SByte.U := @Pt.qbe_tv.SByte.U

/-- Pion `qbe_tv::LFact`. -/
abbrev LFact := Pt.qbe_tv.LFact
@[match_pattern] abbrev LFact.Mem := @Pt.qbe_tv.LFact.Mem
@[match_pattern] abbrev LFact.Adr := @Pt.qbe_tv.LFact.Adr
@[match_pattern] abbrev LFact.Fr := @Pt.qbe_tv.LFact.Fr

/-- Pion `qbe_tv::TView`. -/
abbrev TView := Pt.qbe_tv.TView
@[match_pattern] abbrev TView.VJmp := @Pt.qbe_tv.TView.VJmp
@[match_pattern] abbrev TView.VJnz := @Pt.qbe_tv.TView.VJnz
@[match_pattern] abbrev TView.VRet := @Pt.qbe_tv.TView.VRet
@[match_pattern] abbrev TView.VHlt := @Pt.qbe_tv.TView.VHlt

/-- Pion `qbe_tv::TvFail`. -/
abbrev TvFail := Pt.qbe_tv.TvFail
@[match_pattern] abbrev TvFail.BadSrc := @Pt.qbe_tv.TvFail.BadSrc
@[match_pattern] abbrev TvFail.BadTgt := @Pt.qbe_tv.TvFail.BadTgt
@[match_pattern] abbrev TvFail.SrcAvail := @Pt.qbe_tv.TvFail.SrcAvail
@[match_pattern] abbrev TvFail.TgtAvail := @Pt.qbe_tv.TvFail.TgtAvail
@[match_pattern] abbrev TvFail.SrcFacts := @Pt.qbe_tv.TvFail.SrcFacts
@[match_pattern] abbrev TvFail.EffectMismatch := @Pt.qbe_tv.TvFail.EffectMismatch
@[match_pattern] abbrev TvFail.EffectConflict := @Pt.qbe_tv.TvFail.EffectConflict
@[match_pattern] abbrev TvFail.TermMismatch := @Pt.qbe_tv.TvFail.TermMismatch
@[match_pattern] abbrev TvFail.CondMismatch := @Pt.qbe_tv.TvFail.CondMismatch
@[match_pattern] abbrev TvFail.RetMismatch := @Pt.qbe_tv.TvFail.RetMismatch
@[match_pattern] abbrev TvFail.PhiUnmapped := @Pt.qbe_tv.TvFail.PhiUnmapped
@[match_pattern] abbrev TvFail.PhiConflict := @Pt.qbe_tv.TvFail.PhiConflict
@[match_pattern] abbrev TvFail.PhiArmMismatch := @Pt.qbe_tv.TvFail.PhiArmMismatch
@[match_pattern] abbrev TvFail.PhiScope := @Pt.qbe_tv.TvFail.PhiScope
@[match_pattern] abbrev TvFail.UnknownValue := @Pt.qbe_tv.TvFail.UnknownValue
@[match_pattern] abbrev TvFail.WorkLimit := @Pt.qbe_tv.TvFail.WorkLimit
@[match_pattern] abbrev TvFail.CertRejected := @Pt.qbe_tv.TvFail.CertRejected

/-- Pion enum `qbe_tv::CertResult`. -/
inductive CertResult where
  | CertOk (a0 : qbe_tv.Cert)
  | CertFail (a0 : qbe_tv.TvFail)

/-- Pion `qbe_tv::TvResult`. -/
abbrev TvResult := Pt.qbe_tv.TvResult
@[match_pattern] abbrev TvResult.Valid := @Pt.qbe_tv.TvResult.Valid
@[match_pattern] abbrev TvResult.Rejected := @Pt.qbe_tv.TvResult.Rejected

/-- `fn:qbe_tv::vg_new` -/
def vg_new :
    Aeneas.Std.Result qbe_tv.ValGraph := do
  let nodes := (Pion.Array.ofList [] : (Pion.Array qbe_tv.SymNode))
  let buckets := (Pion.Array.ofList [] : (Pion.Array Aeneas.Std.I32))
  Aeneas.Std.Result.ok (qbe_tv.ValGraph.mk nodes buckets)

/-- `fn:qbe_tv::sym_node_eq` -/
def sym_node_eq (a : qbe_tv.SymNode) (b : qbe_tv.SymNode) :
    Aeneas.Std.Result Bool := do
  Aeneas.Std.Result.ok (a == b)

/-- `fn:qbe_tv::cls_tag` -/
def cls_tag (c : qbe_tv.Cls) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  match c with
  | .W =>
    Aeneas.Std.Result.ok 1#i32
  | .L =>
    Aeneas.Std.Result.ok 2#i32

/-- `fn:qbe_tv::unop_tag` -/
def unop_tag (op : qbe_tv.UnOp) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  match op with
  | .Copy =>
    Aeneas.Std.Result.ok 1#i32
  | .Neg =>
    Aeneas.Std.Result.ok 2#i32
  | .ExtSB =>
    Aeneas.Std.Result.ok 3#i32
  | .ExtUB =>
    Aeneas.Std.Result.ok 4#i32
  | .ExtSH =>
    Aeneas.Std.Result.ok 5#i32
  | .ExtUH =>
    Aeneas.Std.Result.ok 6#i32
  | .ExtSW =>
    Aeneas.Std.Result.ok 7#i32
  | .ExtUW =>
    Aeneas.Std.Result.ok 8#i32
  | .Ctz =>
    Aeneas.Std.Result.ok 9#i32
  | .Clz =>
    Aeneas.Std.Result.ok 10#i32
  | .Bswap =>
    Aeneas.Std.Result.ok 11#i32

/-- `fn:qbe_tv::binop_tag` -/
def binop_tag (op : qbe_tv.BinOp) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  match op with
  | .Add =>
    Aeneas.Std.Result.ok 1#i32
  | .Sub =>
    Aeneas.Std.Result.ok 2#i32
  | .Mul =>
    Aeneas.Std.Result.ok 3#i32
  | .UMulH =>
    Aeneas.Std.Result.ok 15#i32
  | .And =>
    Aeneas.Std.Result.ok 4#i32
  | .Or =>
    Aeneas.Std.Result.ok 5#i32
  | .Xor =>
    Aeneas.Std.Result.ok 6#i32
  | .Shl =>
    Aeneas.Std.Result.ok 7#i32
  | .Shr =>
    Aeneas.Std.Result.ok 8#i32
  | .Sar =>
    Aeneas.Std.Result.ok 9#i32
  | .Ror =>
    Aeneas.Std.Result.ok 14#i32
  | .Div =>
    Aeneas.Std.Result.ok 10#i32
  | .UDiv =>
    Aeneas.Std.Result.ok 11#i32
  | .Rem =>
    Aeneas.Std.Result.ok 12#i32
  | .URem =>
    Aeneas.Std.Result.ok 13#i32
  | .CEq c =>
    let __t_1 ← qbe_tv.cls_tag c
    Aeneas.Std.Result.ok (Pion.I32.add 16#i32 __t_1)
  | .CNe c_1 =>
    let __t_2 ← qbe_tv.cls_tag c_1
    Aeneas.Std.Result.ok (Pion.I32.add 20#i32 __t_2)
  | .CSlt c_2 =>
    let __t_3 ← qbe_tv.cls_tag c_2
    Aeneas.Std.Result.ok (Pion.I32.add 24#i32 __t_3)
  | .CSle c_3 =>
    let __t_4 ← qbe_tv.cls_tag c_3
    Aeneas.Std.Result.ok (Pion.I32.add 28#i32 __t_4)
  | .CSgt c_4 =>
    let __t_5 ← qbe_tv.cls_tag c_4
    Aeneas.Std.Result.ok (Pion.I32.add 32#i32 __t_5)
  | .CSge c_5 =>
    let __t_6 ← qbe_tv.cls_tag c_5
    Aeneas.Std.Result.ok (Pion.I32.add 36#i32 __t_6)
  | .CUlt c_6 =>
    let __t_7 ← qbe_tv.cls_tag c_6
    Aeneas.Std.Result.ok (Pion.I32.add 40#i32 __t_7)
  | .CUle c_7 =>
    let __t_8 ← qbe_tv.cls_tag c_7
    Aeneas.Std.Result.ok (Pion.I32.add 44#i32 __t_8)
  | .CUgt c_8 =>
    let __t_9 ← qbe_tv.cls_tag c_8
    Aeneas.Std.Result.ok (Pion.I32.add 48#i32 __t_9)
  | .CUge c_9 =>
    let __t_10 ← qbe_tv.cls_tag c_9
    Aeneas.Std.Result.ok (Pion.I32.add 52#i32 __t_10)

/-- `fn:qbe_tv::hash_mix` -/
def hash_mix (h : Aeneas.Std.I32) (x : Aeneas.Std.I32) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  Aeneas.Std.Result.ok (Pion.I32.add (Pion.I32.mul (Pion.I32.bxor h x) 16777619#i32) 40503#i32)

/-- `fn:qbe_tv::sym_node_hash` -/
def sym_node_hash (n : qbe_tv.SymNode) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  match n with
  | .SConst c x =>
    let lo := (Pion.U64.to_int (Pion.U64.band x 4294967295#u64))
    let __t_1 ← Pion.U64.shr x 32#u64
    let hi := (Pion.U64.to_int __t_1)
    let __t_2 ← qbe_tv.cls_tag c
    let __t_3 ← qbe_tv.hash_mix 1#i32 __t_2
    let __t_4 ← qbe_tv.hash_mix __t_3 lo
    let __t_5 ← qbe_tv.hash_mix __t_4 hi
    Aeneas.Std.Result.ok __t_5
  | .SSym s =>
    let __t_6 ← qbe_tv.hash_mix 2#i32 s
    Aeneas.Std.Result.ok __t_6
  | .SParam c_1 k =>
    let __t_7 ← qbe_tv.cls_tag c_1
    let __t_8 ← qbe_tv.hash_mix 3#i32 __t_7
    let __t_9 ← qbe_tv.hash_mix __t_8 k
    Aeneas.Std.Result.ok __t_9
  | .SPhi c_2 b k_1 =>
    let __t_10 ← qbe_tv.cls_tag c_2
    let __t_11 ← qbe_tv.hash_mix 4#i32 __t_10
    let __t_12 ← qbe_tv.hash_mix __t_11 b
    let __t_13 ← qbe_tv.hash_mix __t_12 k_1
    Aeneas.Std.Result.ok __t_13
  | .SEffect c_3 b_1 i =>
    let __t_14 ← qbe_tv.cls_tag c_3
    let __t_15 ← qbe_tv.hash_mix 5#i32 __t_14
    let __t_16 ← qbe_tv.hash_mix __t_15 b_1
    let __t_17 ← qbe_tv.hash_mix __t_16 i
    Aeneas.Std.Result.ok __t_17
  | .SUn c_4 op a =>
    let __t_18 ← qbe_tv.cls_tag c_4
    let __t_19 ← qbe_tv.hash_mix 6#i32 __t_18
    let __t_20 ← qbe_tv.unop_tag op
    let __t_21 ← qbe_tv.hash_mix __t_19 __t_20
    let __t_22 ← qbe_tv.hash_mix __t_21 a
    Aeneas.Std.Result.ok __t_22
  | .SBin c_5 op_1 a_1 b_2 =>
    let __t_23 ← qbe_tv.cls_tag c_5
    let __t_24 ← qbe_tv.hash_mix 7#i32 __t_23
    let __t_25 ← qbe_tv.binop_tag op_1
    let __t_26 ← qbe_tv.hash_mix __t_24 __t_25
    let __t_27 ← qbe_tv.hash_mix __t_26 a_1
    let __t_28 ← qbe_tv.hash_mix __t_27 b_2
    Aeneas.Std.Result.ok __t_28

def vg_build_buckets_loop1.body (cap : Aeneas.Std.I32) (h : Aeneas.Std.I32) (mask : Aeneas.Std.I32) (i : Aeneas.Std.I32) (step : Aeneas.Std.I32) (bk : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32))) := do
  if step < cap then
    let slot := (Pion.I32.band (Pion.I32.add h step) mask)
    let __t_3 ← Pion.Array.get bk slot
    if __t_3 < 0#i32 then
      let __t_4 := slot
      let bk1 ← Pion.Array.set bk __t_4 i
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (step, bk1))
    else
      let step1 := (Pion.I32.add step 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (step1, bk))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (step, bk))

def vg_build_buckets_loop1 (cap : Aeneas.Std.I32) (h : Aeneas.Std.I32) (mask : Aeneas.Std.I32) (i : Aeneas.Std.I32) (step : Aeneas.Std.I32) (bk : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) :=
  Aeneas.Std.loop (fun (step, bk) => qbe_tv.vg_build_buckets_loop1.body cap h mask i step bk) (step, bk)

def vg_build_buckets_loop0.body (n : Aeneas.Std.I32) (nodes : (Pion.Array qbe_tv.SymNode)) (cap : Aeneas.Std.I32) (mask : Aeneas.Std.I32) (i : Aeneas.Std.I32) (bk : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32))) := do
  if i < n then
    let __t_1 ← Pion.Array.get nodes i
    let h ← qbe_tv.sym_node_hash __t_1
    let step := 0#i32
    let (step1, bk1) ← qbe_tv.vg_build_buckets_loop1 cap h mask i step bk
    let i1 := (Pion.I32.add i 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (i1, bk1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (i, bk))

def vg_build_buckets_loop0 (n : Aeneas.Std.I32) (nodes : (Pion.Array qbe_tv.SymNode)) (cap : Aeneas.Std.I32) (mask : Aeneas.Std.I32) (i : Aeneas.Std.I32) (bk : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) :=
  Aeneas.Std.loop (fun (i, bk) => qbe_tv.vg_build_buckets_loop0.body n nodes cap mask i bk) (i, bk)

/-- `fn:qbe_tv::vg_build_buckets` -/
def vg_build_buckets (nodes : (Pion.Array qbe_tv.SymNode)) (cap : Aeneas.Std.I32) :
    Aeneas.Std.Result (Pion.Array Aeneas.Std.I32) := do
  let bk := (Pion.Array.make cap (-1)#i32 : (Pion.Array Aeneas.Std.I32))
  let mask := (Pion.I32.sub cap 1#i32)
  let n ← Pion.Array.length nodes
  let i := 0#i32
  let (i1, bk1) ← qbe_tv.vg_build_buckets_loop0 n nodes cap mask i bk
  Aeneas.Std.Result.ok bk1

def vg_intern_loop0.body (len : Aeneas.Std.I32) (cap : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 Aeneas.Std.I32) := do
  if ((Decidable.decide (cap <= (Pion.I32.mul (Pion.I32.add len 1#i32) 2#i32))) && (Decidable.decide (cap < 1073741824#i32))) then
    let cap1 := (Pion.I32.mul cap 2#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont cap1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done cap)

def vg_intern_loop0 (len : Aeneas.Std.I32) (cap : Aeneas.Std.I32) :
    Aeneas.Std.Result Aeneas.Std.I32 :=
  Aeneas.Std.loop (fun cap => qbe_tv.vg_intern_loop0.body len cap) cap

def vg_intern_loop1.body (cap_1 : Aeneas.Std.I32) (h : Aeneas.Std.I32) (mask : Aeneas.Std.I32) (n : qbe_tv.SymNode) (len : Aeneas.Std.I32) (step : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.ValGraph) (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph))) := do
  if step < cap_1 then
    let slot := (Pion.I32.band (Pion.I32.add h step) mask)
    let idx ← Pion.Array.get vg.buckets slot
    if idx < 0#i32 then
      let vg1 := { vg with nodes := (Pion.Array.push vg.nodes n) }
      let __t_6 := slot
      let __t_7 ← Pion.Array.set vg1.buckets __t_6 len
      let vg2 := { vg1 with buckets := __t_7 }
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (len, vg2)))
    else
      let __t_10 ← do
        if idx < len then
          let __t_8 ← Pion.Array.get vg.nodes idx
          let __t_9 ← qbe_tv.sym_node_eq __t_8 n
          Aeneas.Std.Result.ok __t_9
        else
          Aeneas.Std.Result.ok Bool.false
      if __t_10 then
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (idx, vg)))
      else
        let step1 := (Pion.I32.add step 1#i32)
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (step1, vg))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (step, vg)))

def vg_intern_loop1 (cap_1 : Aeneas.Std.I32) (h : Aeneas.Std.I32) (mask : Aeneas.Std.I32) (n : qbe_tv.SymNode) (len : Aeneas.Std.I32) (step : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph)) :=
  Aeneas.Std.loop (fun (step, vg) => qbe_tv.vg_intern_loop1.body cap_1 h mask n len step vg) (step, vg)

/-- `fn:qbe_tv::vg_intern` -/
def vg_intern (vg : qbe_tv.ValGraph) (n : qbe_tv.SymNode) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph) := do
  let len ← Pion.Array.length vg.nodes
  let cap0 ← Pion.Array.length vg.buckets
  let vg1 ← do
    if ((cap0 == 0#i32) || (Decidable.decide ((Pion.I32.mul (Pion.I32.add len 1#i32) 2#i32) >= cap0))) then
      let cap := 64#i32
      let cap1 ← qbe_tv.vg_intern_loop0 len cap
      let __t_2 ← qbe_tv.vg_build_buckets vg.nodes cap1
      let vg2 := { vg with buckets := __t_2 }
      Aeneas.Std.Result.ok vg2
    else
      Aeneas.Std.Result.ok vg
  let cap_1 ← Pion.Array.length vg1.buckets
  let mask := (Pion.I32.sub cap_1 1#i32)
  let h ← qbe_tv.sym_node_hash n
  let step := 0#i32
  let __s ← qbe_tv.vg_intern_loop1 cap_1 h mask n len step vg1
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr (step1, vg3) =>
    let vg4 := { vg3 with nodes := (Pion.Array.push vg3.nodes n) }
    Aeneas.Std.Result.ok (len, vg4)

/-- `fn:qbe_tv::vg_valid` -/
def vg_valid (vg : qbe_tv.ValGraph) (v : Aeneas.Std.I32) :
    Aeneas.Std.Result Bool := do
  if v >= 0#i32 then
    let __t ← Pion.Array.length vg.nodes
    Aeneas.Std.Result.ok (Decidable.decide (v < __t))
  else
    Aeneas.Std.Result.ok Bool.false

/-- `fn:qbe_tv::vg_cls` -/
def vg_cls (vg : qbe_tv.ValGraph) (v : Aeneas.Std.I32) :
    Aeneas.Std.Result qbe_tv.Cls := do
  let __t ← qbe_tv.vg_valid vg v
  if (!__t) then
    Aeneas.Std.Result.ok qbe_tv.Cls.L
  else
    let __t_1 ← Pion.Array.get vg.nodes v
    match __t_1 with
    | .SConst c _ =>
      Aeneas.Std.Result.ok c
    | .SSym _ =>
      Aeneas.Std.Result.ok qbe_tv.Cls.L
    | .SParam c_1 _ =>
      Aeneas.Std.Result.ok c_1
    | .SPhi c_2 _ _ =>
      Aeneas.Std.Result.ok c_2
    | .SEffect c_3 _ _ =>
      Aeneas.Std.Result.ok c_3
    | .SUn c_4 _ _ =>
      Aeneas.Std.Result.ok c_4
    | .SBin c_5 _ _ _ =>
      Aeneas.Std.Result.ok c_5

/-- `fn:qbe_tv::mask_cls` -/
def mask_cls (cls : qbe_tv.Cls) (v : Aeneas.Std.U64) :
    Aeneas.Std.Result Aeneas.Std.U64 := do
  match cls with
  | .W =>
    Aeneas.Std.Result.ok (Pion.U64.band v 4294967295#u64)
  | .L =>
    Aeneas.Std.Result.ok v

/-- `fn:qbe_tv::vg_const` -/
def vg_const (vg : qbe_tv.ValGraph) (v : Aeneas.Std.I32) :
    Aeneas.Std.Result (Option Aeneas.Std.U64) := do
  let __t ← qbe_tv.vg_valid vg v
  if (!__t) then
    Aeneas.Std.Result.ok (Option.none : (Option Aeneas.Std.U64))
  else
    let __t_1 ← Pion.Array.get vg.nodes v
    match __t_1 with
    | .SConst c x =>
      let __t_3 ← qbe_tv.mask_cls c x
      Aeneas.Std.Result.ok (Option.some __t_3 : (Option Aeneas.Std.U64))
    | _ =>
      Aeneas.Std.Result.ok (Option.none : (Option Aeneas.Std.U64))

/-- `fn:qbe_tv::vg_is_const` -/
def vg_is_const (vg : qbe_tv.ValGraph) (v : Aeneas.Std.I32) (x : Aeneas.Std.U64) :
    Aeneas.Std.Result Bool := do
  let __t ← qbe_tv.vg_const vg v
  match __t with
  | .some y =>
    Aeneas.Std.Result.ok (y == x)
  | .none =>
    Aeneas.Std.Result.ok Bool.false

/-- `fn:qbe_tv::vg_konst` -/
def vg_konst (vg : qbe_tv.ValGraph) (cls : qbe_tv.Cls) (v : Aeneas.Std.U64) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph) := do
  let __t ← qbe_tv.mask_cls cls v
  let (__t_2, vg1) ← qbe_tv.vg_intern vg (qbe_tv.SymNode.SConst cls __t)
  Aeneas.Std.Result.ok (__t_2, vg1)

/-- `fn:qbe_tv::vg_is_effect_leaf` -/
def vg_is_effect_leaf (vg : qbe_tv.ValGraph) (v : Aeneas.Std.I32) :
    Aeneas.Std.Result Bool := do
  let __t ← qbe_tv.vg_valid vg v
  if (!__t) then
    Aeneas.Std.Result.ok Bool.false
  else
    let __t_1 ← Pion.Array.get vg.nodes v
    match __t_1 with
    | .SEffect _ _ _ =>
      Aeneas.Std.Result.ok Bool.true
    | _ =>
      Aeneas.Std.Result.ok Bool.false

/-- `fn:qbe_tv::vg_is_phi_of` -/
def vg_is_phi_of (vg : qbe_tv.ValGraph) (v : Aeneas.Std.I32) (blk : Aeneas.Std.I32) :
    Aeneas.Std.Result Bool := do
  let __t ← qbe_tv.vg_valid vg v
  if (!__t) then
    Aeneas.Std.Result.ok Bool.false
  else
    let __t_1 ← Pion.Array.get vg.nodes v
    match __t_1 with
    | .SPhi _ b _ =>
      Aeneas.Std.Result.ok (b == blk)
    | _ =>
      Aeneas.Std.Result.ok Bool.false

/-- `fn:qbe_tv::sext32` -/
def sext32 (v : Aeneas.Std.U64) :
    Aeneas.Std.Result Aeneas.Std.U64 := do
  let x := (Pion.U64.band v 4294967295#u64)
  Aeneas.Std.Result.ok (if (Pion.U64.band x 2147483648#u64) ≠ 0#u64 then (Pion.U64.bor x 18446744069414584320#u64) else x)

/-- `fn:qbe_tv::as_signed` -/
def as_signed (cls : qbe_tv.Cls) (v : Aeneas.Std.U64) :
    Aeneas.Std.Result Aeneas.Std.I64 := do
  match cls with
  | .W =>
    let __t_1 ← qbe_tv.sext32 v
    Aeneas.Std.Result.ok (Pion.U64.reinterpret_as_int64 __t_1)
  | .L =>
    Aeneas.Std.Result.ok (Pion.U64.reinterpret_as_int64 v)

/-- `fn:qbe_tv::shift_amount` -/
def shift_amount (cls : qbe_tv.Cls) (b : Aeneas.Std.U64) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  match cls with
  | .W =>
    Aeneas.Std.Result.ok (Pion.U64.to_int (Pion.U64.band b 31#u64))
  | .L =>
    Aeneas.Std.Result.ok (Pion.U64.to_int (Pion.U64.band b 63#u64))

/-- `fn:qbe_tv::popcnt64` -/
def popcnt64 (v : Aeneas.Std.U64) :
    Aeneas.Std.Result Aeneas.Std.U64 := do
  let __t ← Pion.U64.shr v 1#u64
  let a := (Pion.U64.sub v (Pion.U64.band __t 6148914691236517205#u64))
  let __t_1 ← Pion.U64.shr a 2#u64
  let b := (Pion.U64.add (Pion.U64.band a 3689348814741910323#u64) (Pion.U64.band __t_1 3689348814741910323#u64))
  let __t_2 ← Pion.U64.shr b 4#u64
  let c := (Pion.U64.band (Pion.U64.add b __t_2) 1085102592571150095#u64)
  let __t_3 ← Pion.U64.shr (Pion.U64.mul c 72340172838076673#u64) 56#u64
  Aeneas.Std.Result.ok __t_3

/-- `fn:qbe_tv::ctz_cls` -/
def ctz_cls (cls : qbe_tv.Cls) (v : Aeneas.Std.U64) :
    Aeneas.Std.Result Aeneas.Std.U64 := do
  let __t ← qbe_tv.mask_cls cls v
  let __t_1 := __t
  let __t_2 ← do
    match cls with
    | .W =>
      Aeneas.Std.Result.ok 4294967296#u64
    | .L =>
      Aeneas.Std.Result.ok 0#u64
  let x := (Pion.U64.bor __t_1 __t_2)
  let __t_3 ← qbe_tv.popcnt64 (Pion.U64.sub (Pion.U64.band x (Pion.U64.sub 0#u64 x)) 1#u64)
  Aeneas.Std.Result.ok __t_3

/-- `fn:qbe_tv::clz_cls` -/
def clz_cls (cls : qbe_tv.Cls) (v : Aeneas.Std.U64) :
    Aeneas.Std.Result Aeneas.Std.U64 := do
  let x0 ← qbe_tv.mask_cls cls v
  let __t_1 ← Pion.U64.shr x0 1#u64
  let x1 := (Pion.U64.bor x0 __t_1)
  let __t_2 ← Pion.U64.shr x1 2#u64
  let x2 := (Pion.U64.bor x1 __t_2)
  let __t_3 ← Pion.U64.shr x2 4#u64
  let x3 := (Pion.U64.bor x2 __t_3)
  let __t_4 ← Pion.U64.shr x3 8#u64
  let x4 := (Pion.U64.bor x3 __t_4)
  let __t_5 ← Pion.U64.shr x4 16#u64
  let x5 := (Pion.U64.bor x4 __t_5)
  let __t_6 ← Pion.U64.shr x5 32#u64
  let x6 := (Pion.U64.bor x5 __t_6)
  let __t_7 ← qbe_tv.popcnt64 (Pion.U64.bxor x6 18446744073709551615#u64)
  let __t_8 := __t_7
  match cls with
  | .W =>
    let __t_9 := 32#u64
    Aeneas.Std.Result.ok (Pion.U64.sub __t_8 __t_9)
  | .L =>
    let __t_91 := 0#u64
    Aeneas.Std.Result.ok (Pion.U64.sub __t_8 __t_91)

/-- `fn:qbe_tv::bswap32` -/
def bswap32 (v : Aeneas.Std.U64) :
    Aeneas.Std.Result Aeneas.Std.U64 := do
  let __t ← Pion.U64.shr v 24#u64
  let __t_1 ← Pion.U64.shr v 8#u64
  let __t_2 ← Pion.U64.shl (Pion.U64.band v 65280#u64) 8#u64
  let __t_3 ← Pion.U64.shl (Pion.U64.band v 255#u64) 24#u64
  Aeneas.Std.Result.ok (Pion.U64.bor (Pion.U64.bor (Pion.U64.bor (Pion.U64.band __t 255#u64) (Pion.U64.band __t_1 65280#u64)) __t_2) __t_3)

/-- `fn:qbe_tv::bswap_cls` -/
def bswap_cls (cls : qbe_tv.Cls) (v : Aeneas.Std.U64) :
    Aeneas.Std.Result Aeneas.Std.U64 := do
  let x ← qbe_tv.mask_cls cls v
  match cls with
  | .W =>
    let __t_2 ← qbe_tv.bswap32 x
    Aeneas.Std.Result.ok __t_2
  | .L =>
    let __t_3 ← qbe_tv.bswap32 (Pion.U64.band x 4294967295#u64)
    let __t_4 ← Pion.U64.shl __t_3 32#u64
    let __t_5 ← Pion.U64.shr x 32#u64
    let __t_6 ← qbe_tv.bswap32 __t_5
    Aeneas.Std.Result.ok (Pion.U64.bor __t_4 __t_6)

/-- `fn:qbe_tv::bool_u64` -/
def bool_u64 (b : Bool) :
    Aeneas.Std.Result Aeneas.Std.U64 := do
  Aeneas.Std.Result.ok (if b then 1#u64 else 0#u64)

/-- `fn:qbe_tv::eval_un_const` -/
def eval_un_const (cls : qbe_tv.Cls) (op : qbe_tv.UnOp) (v : Aeneas.Std.U64) :
    Aeneas.Std.Result Aeneas.Std.U64 := do
  match op with
  | .Copy =>
    let __t_1 ← qbe_tv.mask_cls cls v
    Aeneas.Std.Result.ok __t_1
  | .Neg =>
    let __t_2 ← qbe_tv.mask_cls cls (Pion.U64.sub 0#u64 v)
    Aeneas.Std.Result.ok __t_2
  | .ExtSB =>
    let x := (Pion.U64.band v 255#u64)
    let __t_3 := cls
    let __t_4 ← qbe_tv.mask_cls __t_3 (if (Pion.U64.band x 128#u64) ≠ 0#u64 then (Pion.U64.bor x 18446744073709551360#u64) else x)
    Aeneas.Std.Result.ok __t_4
  | .ExtUB =>
    let __t_5 ← qbe_tv.mask_cls cls (Pion.U64.band v 255#u64)
    Aeneas.Std.Result.ok __t_5
  | .ExtSH =>
    let x_1 := (Pion.U64.band v 65535#u64)
    let __t_6 := cls
    let __t_7 ← qbe_tv.mask_cls __t_6 (if (Pion.U64.band x_1 32768#u64) ≠ 0#u64 then (Pion.U64.bor x_1 18446744073709486080#u64) else x_1)
    Aeneas.Std.Result.ok __t_7
  | .ExtUH =>
    let __t_8 ← qbe_tv.mask_cls cls (Pion.U64.band v 65535#u64)
    Aeneas.Std.Result.ok __t_8
  | .ExtSW =>
    let __t_9 ← qbe_tv.sext32 v
    let __t_10 ← qbe_tv.mask_cls cls __t_9
    Aeneas.Std.Result.ok __t_10
  | .ExtUW =>
    let __t_11 ← qbe_tv.mask_cls cls (Pion.U64.band v 4294967295#u64)
    Aeneas.Std.Result.ok __t_11
  | .Ctz =>
    let __t_12 ← qbe_tv.ctz_cls cls v
    let __t_13 ← qbe_tv.mask_cls cls __t_12
    Aeneas.Std.Result.ok __t_13
  | .Clz =>
    let __t_14 ← qbe_tv.clz_cls cls v
    let __t_15 ← qbe_tv.mask_cls cls __t_14
    Aeneas.Std.Result.ok __t_15
  | .Bswap =>
    let __t_16 ← qbe_tv.bswap_cls cls v
    let __t_17 ← qbe_tv.mask_cls cls __t_16
    Aeneas.Std.Result.ok __t_17

/-- `fn:qbe_tv::cls_bits` -/
def cls_bits (cls : qbe_tv.Cls) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  match cls with
  | .W =>
    Aeneas.Std.Result.ok 32#i32
  | .L =>
    Aeneas.Std.Result.ok 64#i32

/-- `fn:qbe_tv::is_signed_div` -/
def is_signed_div (op : qbe_tv.BinOp) :
    Aeneas.Std.Result Bool := do
  match op with
  | .Div =>
    Aeneas.Std.Result.ok Bool.true
  | .Rem =>
    Aeneas.Std.Result.ok Bool.true
  | _ =>
    Aeneas.Std.Result.ok Bool.false

/-- `fn:qbe_tv::all_ones` -/
def all_ones (cls : qbe_tv.Cls) :
    Aeneas.Std.Result Aeneas.Std.U64 := do
  let __t ← qbe_tv.mask_cls cls 18446744073709551615#u64
  Aeneas.Std.Result.ok __t

/-- `fn:qbe_tv::int_min_of` -/
def int_min_of (cls : qbe_tv.Cls) :
    Aeneas.Std.Result Aeneas.Std.U64 := do
  match cls with
  | .W =>
    Aeneas.Std.Result.ok 2147483648#u64
  | .L =>
    Aeneas.Std.Result.ok 9223372036854775808#u64

/-- `fn:qbe_tv::is_safe_div_const` -/
def is_safe_div_const (cls : qbe_tv.Cls) (op : qbe_tv.BinOp) (lhs_const : (Option Aeneas.Std.U64)) (rhs_val : Aeneas.Std.U64) :
    Aeneas.Std.Result Bool := do
  let r ← qbe_tv.mask_cls cls rhs_val
  if r = 0#u64 then
    Aeneas.Std.Result.ok Bool.false
  else
    let __t_1 ← qbe_tv.is_signed_div op
    let __t_3 ← do
      if __t_1 then
        let __t_2 ← qbe_tv.all_ones cls
        Aeneas.Std.Result.ok (r == __t_2)
      else
        Aeneas.Std.Result.ok Bool.false
    if __t_3 then
      match lhs_const with
      | .some l =>
        let __t_5 ← qbe_tv.mask_cls cls l
        let __t_6 ← qbe_tv.int_min_of cls
        Aeneas.Std.Result.ok (__t_5 != __t_6)
      | .none =>
        Aeneas.Std.Result.ok Bool.false
    else
      Aeneas.Std.Result.ok Bool.true

/-- `fn:qbe_tv::eval_bin_const` -/
def eval_bin_const (cls : qbe_tv.Cls) (op : qbe_tv.BinOp) (a0 : Aeneas.Std.U64) (b0 : Aeneas.Std.U64) :
    Aeneas.Std.Result (Option Aeneas.Std.U64) := do
  let a ← qbe_tv.mask_cls cls a0
  let b ← qbe_tv.mask_cls cls b0
  match op with
  | .Add =>
    let __t_3 ← qbe_tv.mask_cls cls (Pion.U64.add a b)
    Aeneas.Std.Result.ok (Option.some __t_3 : (Option Aeneas.Std.U64))
  | .Sub =>
    let __t_4 ← qbe_tv.mask_cls cls (Pion.U64.sub a b)
    Aeneas.Std.Result.ok (Option.some __t_4 : (Option Aeneas.Std.U64))
  | .Mul =>
    let __t_5 ← qbe_tv.mask_cls cls (Pion.U64.mul a b)
    Aeneas.Std.Result.ok (Option.some __t_5 : (Option Aeneas.Std.U64))
  | .UMulH =>
    let __t_6 ← qbe_tv.mask_cls cls (Pion.U64.mul_hi a b)
    Aeneas.Std.Result.ok (Option.some __t_6 : (Option Aeneas.Std.U64))
  | .And =>
    Aeneas.Std.Result.ok (Option.some (Pion.U64.band a b) : (Option Aeneas.Std.U64))
  | .Or =>
    Aeneas.Std.Result.ok (Option.some (Pion.U64.bor a b) : (Option Aeneas.Std.U64))
  | .Xor =>
    Aeneas.Std.Result.ok (Option.some (Pion.U64.bxor a b) : (Option Aeneas.Std.U64))
  | .Shl =>
    let __t_7 ← qbe_tv.shift_amount cls b0
    let __t_8 ← Pion.U64.shl_i32 a __t_7
    let __t_9 ← qbe_tv.mask_cls cls __t_8
    Aeneas.Std.Result.ok (Option.some __t_9 : (Option Aeneas.Std.U64))
  | .Shr =>
    let __t_10 ← qbe_tv.shift_amount cls b0
    let __t_11 ← Pion.U64.shr_i32 a __t_10
    Aeneas.Std.Result.ok (Option.some __t_11 : (Option Aeneas.Std.U64))
  | .Sar =>
    let __t_12 ← qbe_tv.as_signed cls a
    let __t_13 ← qbe_tv.shift_amount cls b0
    let __t_14 ← Pion.I64.shr_i32 __t_12 __t_13
    let __t_15 ← qbe_tv.mask_cls cls (Pion.I64.reinterpret_as_uint64 __t_14)
    Aeneas.Std.Result.ok (Option.some __t_15 : (Option Aeneas.Std.U64))
  | .Ror =>
    let s ← qbe_tv.shift_amount cls b0
    if s = 0#i32 then
      Aeneas.Std.Result.ok (Option.some a : (Option Aeneas.Std.U64))
    else
      let __t_17 ← Pion.U64.shr_i32 a s
      let __t_18 ← qbe_tv.cls_bits cls
      let __t_19 ← Pion.U64.shl_i32 a (Pion.I32.sub __t_18 s)
      let __t_20 ← qbe_tv.mask_cls cls (Pion.U64.bor __t_17 __t_19)
      Aeneas.Std.Result.ok (Option.some __t_20 : (Option Aeneas.Std.U64))
  | .Div =>
    let __t_22 ← qbe_tv.is_safe_div_const cls op (Option.some a : (Option Aeneas.Std.U64)) b
    if __t_22 then
      let __t_23 ← qbe_tv.as_signed cls a
      let __t_24 ← qbe_tv.as_signed cls b
      let __t_25 ← Pion.I64.div __t_23 __t_24
      let __t_26 ← qbe_tv.mask_cls cls (Pion.I64.reinterpret_as_uint64 __t_25)
      Aeneas.Std.Result.ok (Option.some __t_26 : (Option Aeneas.Std.U64))
    else
      Aeneas.Std.Result.ok (Option.none : (Option Aeneas.Std.U64))
  | .Rem =>
    let __t_28 ← qbe_tv.is_safe_div_const cls op (Option.some a : (Option Aeneas.Std.U64)) b
    if __t_28 then
      let __t_29 ← qbe_tv.as_signed cls a
      let __t_30 ← qbe_tv.as_signed cls b
      let __t_31 ← Pion.I64.rem __t_29 __t_30
      let __t_32 ← qbe_tv.mask_cls cls (Pion.I64.reinterpret_as_uint64 __t_31)
      Aeneas.Std.Result.ok (Option.some __t_32 : (Option Aeneas.Std.U64))
    else
      Aeneas.Std.Result.ok (Option.none : (Option Aeneas.Std.U64))
  | .UDiv =>
    let __t_34 ← qbe_tv.is_safe_div_const cls op (Option.some a : (Option Aeneas.Std.U64)) b
    if __t_34 then
      let __t_35 ← Pion.U64.div a b
      Aeneas.Std.Result.ok (Option.some __t_35 : (Option Aeneas.Std.U64))
    else
      Aeneas.Std.Result.ok (Option.none : (Option Aeneas.Std.U64))
  | .URem =>
    let __t_37 ← qbe_tv.is_safe_div_const cls op (Option.some a : (Option Aeneas.Std.U64)) b
    if __t_37 then
      let __t_38 ← Pion.U64.rem a b
      Aeneas.Std.Result.ok (Option.some __t_38 : (Option Aeneas.Std.U64))
    else
      Aeneas.Std.Result.ok (Option.none : (Option Aeneas.Std.U64))
  | .CEq c =>
    let __t_40 ← qbe_tv.mask_cls c a0
    let __t_41 ← qbe_tv.mask_cls c b0
    let __t_42 ← qbe_tv.bool_u64 (__t_40 == __t_41)
    Aeneas.Std.Result.ok (Option.some __t_42 : (Option Aeneas.Std.U64))
  | .CNe c_1 =>
    let __t_43 ← qbe_tv.mask_cls c_1 a0
    let __t_44 ← qbe_tv.mask_cls c_1 b0
    let __t_45 ← qbe_tv.bool_u64 (__t_43 != __t_44)
    Aeneas.Std.Result.ok (Option.some __t_45 : (Option Aeneas.Std.U64))
  | .CSlt c_2 =>
    let __t_46 ← qbe_tv.as_signed c_2 a0
    let __t_47 ← qbe_tv.as_signed c_2 b0
    let __t_48 ← qbe_tv.bool_u64 (Decidable.decide (__t_46 < __t_47))
    Aeneas.Std.Result.ok (Option.some __t_48 : (Option Aeneas.Std.U64))
  | .CSle c_3 =>
    let __t_49 ← qbe_tv.as_signed c_3 a0
    let __t_50 ← qbe_tv.as_signed c_3 b0
    let __t_51 ← qbe_tv.bool_u64 (Decidable.decide (__t_49 <= __t_50))
    Aeneas.Std.Result.ok (Option.some __t_51 : (Option Aeneas.Std.U64))
  | .CSgt c_4 =>
    let __t_52 ← qbe_tv.as_signed c_4 a0
    let __t_53 ← qbe_tv.as_signed c_4 b0
    let __t_54 ← qbe_tv.bool_u64 (Decidable.decide (__t_52 > __t_53))
    Aeneas.Std.Result.ok (Option.some __t_54 : (Option Aeneas.Std.U64))
  | .CSge c_5 =>
    let __t_55 ← qbe_tv.as_signed c_5 a0
    let __t_56 ← qbe_tv.as_signed c_5 b0
    let __t_57 ← qbe_tv.bool_u64 (Decidable.decide (__t_55 >= __t_56))
    Aeneas.Std.Result.ok (Option.some __t_57 : (Option Aeneas.Std.U64))
  | .CUlt c_6 =>
    let __t_58 ← qbe_tv.mask_cls c_6 a0
    let __t_59 ← qbe_tv.mask_cls c_6 b0
    let __t_60 ← qbe_tv.bool_u64 (Decidable.decide (__t_58 < __t_59))
    Aeneas.Std.Result.ok (Option.some __t_60 : (Option Aeneas.Std.U64))
  | .CUle c_7 =>
    let __t_61 ← qbe_tv.mask_cls c_7 a0
    let __t_62 ← qbe_tv.mask_cls c_7 b0
    let __t_63 ← qbe_tv.bool_u64 (Decidable.decide (__t_61 <= __t_62))
    Aeneas.Std.Result.ok (Option.some __t_63 : (Option Aeneas.Std.U64))
  | .CUgt c_8 =>
    let __t_64 ← qbe_tv.mask_cls c_8 a0
    let __t_65 ← qbe_tv.mask_cls c_8 b0
    let __t_66 ← qbe_tv.bool_u64 (Decidable.decide (__t_64 > __t_65))
    Aeneas.Std.Result.ok (Option.some __t_66 : (Option Aeneas.Std.U64))
  | .CUge c_9 =>
    let __t_67 ← qbe_tv.mask_cls c_9 a0
    let __t_68 ← qbe_tv.mask_cls c_9 b0
    let __t_69 ← qbe_tv.bool_u64 (Decidable.decide (__t_67 >= __t_68))
    Aeneas.Std.Result.ok (Option.some __t_69 : (Option Aeneas.Std.U64))

def log2_exact_loop0.body (bits : Aeneas.Std.I32) (y : Aeneas.Std.U64) (k : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Aeneas.Std.I32 Aeneas.Std.I32)) := do
  if k < bits then
    let __t_1 ← Pion.U64.shl_i32 1#u64 k
    if __t_1 = y then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl k))
    else
      let k1 := (Pion.I32.add k 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont k1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr k))

def log2_exact_loop0 (bits : Aeneas.Std.I32) (y : Aeneas.Std.U64) (k : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Aeneas.Std.I32 Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun k => qbe_tv.log2_exact_loop0.body bits y k) k

/-- `fn:qbe_tv::log2_exact` -/
def log2_exact (cls : qbe_tv.Cls) (y : Aeneas.Std.U64) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  let bits ← qbe_tv.cls_bits cls
  let k := 1#i32
  let __s ← qbe_tv.log2_exact_loop0 bits y k
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr k1 =>
    Aeneas.Std.Result.ok (-1)#i32

def low_mask_bits_loop0.body (y : Aeneas.Std.U64) (n : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Aeneas.Std.I32 Aeneas.Std.I32)) := do
  if n < 64#i32 then
    let __t ← Pion.U64.shl_i32 1#u64 n
    if (Pion.U64.sub __t 1#u64) = y then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl n))
    else
      let n1 := (Pion.I32.add n 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont n1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr n))

def low_mask_bits_loop0 (y : Aeneas.Std.U64) (n : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Aeneas.Std.I32 Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun n => qbe_tv.low_mask_bits_loop0.body y n) n

/-- `fn:qbe_tv::low_mask_bits` -/
def low_mask_bits (y : Aeneas.Std.U64) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  let n := 1#i32
  let __s ← qbe_tv.low_mask_bits_loop0 y n
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr n1 =>
    Aeneas.Std.Result.ok (-1)#i32

/-- `fn:qbe_tv::binop_is_cmp` -/
def binop_is_cmp (op : qbe_tv.BinOp) :
    Aeneas.Std.Result Bool := do
  match op with
  | .CEq _ =>
    Aeneas.Std.Result.ok Bool.true
  | .CNe _ =>
    Aeneas.Std.Result.ok Bool.true
  | .CSlt _ =>
    Aeneas.Std.Result.ok Bool.true
  | .CSle _ =>
    Aeneas.Std.Result.ok Bool.true
  | .CSgt _ =>
    Aeneas.Std.Result.ok Bool.true
  | .CSge _ =>
    Aeneas.Std.Result.ok Bool.true
  | .CUlt _ =>
    Aeneas.Std.Result.ok Bool.true
  | .CUle _ =>
    Aeneas.Std.Result.ok Bool.true
  | .CUgt _ =>
    Aeneas.Std.Result.ok Bool.true
  | .CUge _ =>
    Aeneas.Std.Result.ok Bool.true
  | _ =>
    Aeneas.Std.Result.ok Bool.false

/-- `fn:qbe_tv::fits_bits` -/
def fits_bits (vg : qbe_tv.ValGraph) (v : Aeneas.Std.I32) (w : Aeneas.Std.I32) :
    Aeneas.Std.Result Bool := do
  let __t ← qbe_tv.vg_valid vg v
  if (!__t) then
    Aeneas.Std.Result.ok Bool.false
  else
    let __t_1 ← qbe_tv.vg_cls vg v
    if (__t_1 != qbe_tv.Cls.W) then
      Aeneas.Std.Result.ok Bool.false
    else
      if w >= 32#i32 then
        Aeneas.Std.Result.ok Bool.true
      else
        if w <= 0#i32 then
          let __t_2 ← qbe_tv.vg_is_const vg v 0#u64
          Aeneas.Std.Result.ok __t_2
        else
          let __t_3 ← Pion.Array.get vg.nodes v
          match __t_3 with
          | .SConst _ x =>
            let __t_5 ← Pion.U64.shr_i32 x w
            Aeneas.Std.Result.ok (__t_5 == 0#u64)
          | .SBin _ op a b =>
            let __t_6 ← qbe_tv.binop_is_cmp op
            if __t_6 then
              Aeneas.Std.Result.ok Bool.true
            else
              match op with
              | .And =>
                let __t_8 ← qbe_tv.fits_bits vg a w
                if __t_8 then
                  Aeneas.Std.Result.ok Bool.true
                else
                  let __t_9 ← qbe_tv.fits_bits vg b w
                  Aeneas.Std.Result.ok __t_9
              | .Or =>
                let __t_11 ← qbe_tv.fits_bits vg a w
                if __t_11 then
                  let __t_12 ← qbe_tv.fits_bits vg b w
                  Aeneas.Std.Result.ok __t_12
                else
                  Aeneas.Std.Result.ok Bool.false
              | .Xor =>
                let __t_14 ← qbe_tv.fits_bits vg a w
                if __t_14 then
                  let __t_15 ← qbe_tv.fits_bits vg b w
                  Aeneas.Std.Result.ok __t_15
                else
                  Aeneas.Std.Result.ok Bool.false
              | .Shl =>
                let __t_17 ← qbe_tv.vg_const vg b
                match __t_17 with
                | .some k0 =>
                  let k := (Pion.U64.to_int (Pion.U64.band k0 31#u64))
                  if k < w then
                    let __t_19 ← qbe_tv.fits_bits vg a (Pion.I32.sub w k)
                    Aeneas.Std.Result.ok __t_19
                  else
                    Aeneas.Std.Result.ok Bool.false
                | .none =>
                  Aeneas.Std.Result.ok Bool.false
              | .Shr =>
                let __t_21 ← qbe_tv.vg_const vg b
                match __t_21 with
                | .some k0_1 =>
                  let k_1 := (Pion.U64.to_int (Pion.U64.band k0_1 31#u64))
                  if ((Decidable.decide (k_1 > 0#i32)) && (Decidable.decide ((Pion.I32.add w k_1) >= 32#i32))) then
                    Aeneas.Std.Result.ok Bool.true
                  else
                    let __t_23 := vg
                    let __t_24 := a
                    let __t_25 ← qbe_tv.fits_bits __t_23 __t_24 (if (Pion.I32.add w k_1) < 32#i32 then (Pion.I32.add w k_1) else 32#i32)
                    Aeneas.Std.Result.ok __t_25
                | .none =>
                  let __t_27 ← qbe_tv.fits_bits vg a w
                  Aeneas.Std.Result.ok __t_27
              | .Sar =>
                let __t_28 ← qbe_tv.vg_const vg b
                match __t_28 with
                | .some k0_2 =>
                  let k_2 := (Pion.U64.to_int (Pion.U64.band k0_2 31#u64))
                  let __t_30 := vg
                  let __t_31 := a
                  let __t_32 ← qbe_tv.fits_bits __t_30 __t_31 (if (Pion.I32.add w k_2) < 31#i32 then (Pion.I32.add w k_2) else 31#i32)
                  Aeneas.Std.Result.ok __t_32
                | .none =>
                  let __t_33 ← qbe_tv.fits_bits vg a w
                  Aeneas.Std.Result.ok __t_33
              | _ =>
                Aeneas.Std.Result.ok Bool.false
          | .SUn _ op_1 x_1 =>
            match op_1 with
            | .ExtUB =>
              if w >= 8#i32 then
                Aeneas.Std.Result.ok Bool.true
              else
                let __t_36 ← qbe_tv.fits_bits vg x_1 w
                Aeneas.Std.Result.ok __t_36
            | .ExtUH =>
              if w >= 16#i32 then
                Aeneas.Std.Result.ok Bool.true
              else
                let __t_38 ← qbe_tv.fits_bits vg x_1 w
                Aeneas.Std.Result.ok __t_38
            | .ExtSB =>
              let __t_40 := vg
              let __t_41 := x_1
              let __t_42 ← qbe_tv.fits_bits __t_40 __t_41 (if w < 7#i32 then w else 7#i32)
              Aeneas.Std.Result.ok __t_42
            | .ExtSH =>
              let __t_43 := vg
              let __t_44 := x_1
              let __t_45 ← qbe_tv.fits_bits __t_43 __t_44 (if w < 15#i32 then w else 15#i32)
              Aeneas.Std.Result.ok __t_45
            | _ =>
              Aeneas.Std.Result.ok Bool.false
          | _ =>
            Aeneas.Std.Result.ok Bool.false
partial_fixpoint

/-- `fn:qbe_tv::is_bool_node` -/
def is_bool_node (vg : qbe_tv.ValGraph) (v : Aeneas.Std.I32) :
    Aeneas.Std.Result Bool := do
  let __t ← qbe_tv.fits_bits vg v 1#i32
  Aeneas.Std.Result.ok __t

/-- `fn:qbe_tv::unop_ext_bits` -/
def unop_ext_bits (op : qbe_tv.UnOp) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  match op with
  | .ExtSB =>
    Aeneas.Std.Result.ok 8#i32
  | .ExtUB =>
    Aeneas.Std.Result.ok 8#i32
  | .ExtSH =>
    Aeneas.Std.Result.ok 16#i32
  | .ExtUH =>
    Aeneas.Std.Result.ok 16#i32
  | .ExtSW =>
    Aeneas.Std.Result.ok 32#i32
  | .ExtUW =>
    Aeneas.Std.Result.ok 32#i32
  | _ =>
    Aeneas.Std.Result.ok 0#i32

/-- `fn:qbe_tv::unop_ext_signed` -/
def unop_ext_signed (op : qbe_tv.UnOp) :
    Aeneas.Std.Result Bool := do
  match op with
  | .ExtSB =>
    Aeneas.Std.Result.ok Bool.true
  | .ExtSH =>
    Aeneas.Std.Result.ok Bool.true
  | .ExtSW =>
    Aeneas.Std.Result.ok Bool.true
  | _ =>
    Aeneas.Std.Result.ok Bool.false

/-- `fn:qbe_tv::vg_canon_un` -/
def vg_canon_un (vg : qbe_tv.ValGraph) (cls : qbe_tv.Cls) (op : qbe_tv.UnOp) (a : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph) := do
  let __t ← qbe_tv.vg_valid vg a
  if (!__t) then
    Aeneas.Std.Result.ok ((-1)#i32, vg)
  else
    let __t_1 ← qbe_tv.vg_const vg a
    match __t_1 with
    | .some x =>
      let __t_2 ← qbe_tv.eval_un_const cls op x
      let (__t_4, vg1) ← qbe_tv.vg_konst vg cls __t_2
      Aeneas.Std.Result.ok (__t_4, vg1)
    | .none =>
      if (op == qbe_tv.UnOp.Copy) then
        Aeneas.Std.Result.ok (a, vg)
      else
        let na ← Pion.Array.get vg.nodes a
        if (op == qbe_tv.UnOp.Neg) then
          let __s : (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph) Unit) ← do
            match na with
            | .SUn c2 op2 x_1 =>
              let __t_7 ← do
                if ((c2 == cls) && (op2 == qbe_tv.UnOp.Neg)) then
                  let __t_6 ← qbe_tv.vg_cls vg x_1
                  Aeneas.Std.Result.ok (__t_6 == cls)
                else
                  Aeneas.Std.Result.ok Bool.false
              if __t_7 then
                Aeneas.Std.Result.ok (.inl (x_1, vg))
              else
                Aeneas.Std.Result.ok (.inr ())
            | _ =>
              Aeneas.Std.Result.ok (.inr ())
          match __s with
          | .inl __r => Aeneas.Std.Result.ok __r
          | .inr () =>
            let (__t_9, vg2) ← qbe_tv.vg_intern vg (qbe_tv.SymNode.SUn cls op a)
            Aeneas.Std.Result.ok (__t_9, vg2)
        else
          if (((op == qbe_tv.UnOp.Ctz) || (op == qbe_tv.UnOp.Clz)) || (op == qbe_tv.UnOp.Bswap)) then
            let (__t_11, vg3) ← qbe_tv.vg_intern vg (qbe_tv.SymNode.SUn cls op a)
            Aeneas.Std.Result.ok (__t_11, vg3)
          else
            let k ← qbe_tv.unop_ext_bits op
            if ((k == 32#i32) && (cls == qbe_tv.Cls.W)) then
              Aeneas.Std.Result.ok (a, vg)
            else
              let __s1 : (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph) qbe_tv.ValGraph) ← do
                match na with
                | .SUn c2_1 op2_1 x_2 =>
                  let k2 ← qbe_tv.unop_ext_bits op2_1
                  let __t_15 ← do
                    if k2 >= k then
                      let __t_14 ← qbe_tv.vg_cls vg x_2
                      Aeneas.Std.Result.ok (__t_14 == qbe_tv.Cls.W)
                    else
                      Aeneas.Std.Result.ok Bool.false
                  if __t_15 then
                    if ((op2_1 == op) && (c2_1 == cls)) then
                      Aeneas.Std.Result.ok (.inl (a, vg))
                    else
                      let (__t_17, vg4) ← qbe_tv.vg_canon_un vg cls op x_2
                      Aeneas.Std.Result.ok (.inl (__t_17, vg4))
                  else
                    Aeneas.Std.Result.ok (.inr vg)
                | _ =>
                  Aeneas.Std.Result.ok (.inr vg)
              match __s1 with
              | .inl __r1 => Aeneas.Std.Result.ok __r1
              | .inr vg5 =>
                let __s2 : (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph) Unit) ← do
                  if (cls == qbe_tv.Cls.W) then
                    let __t_18 ← qbe_tv.unop_ext_signed op
                    if __t_18 then
                      let __t_19 ← qbe_tv.fits_bits vg5 a (Pion.I32.sub k 1#i32)
                      if __t_19 then
                        Aeneas.Std.Result.ok (.inl (a, vg5))
                      else
                        Aeneas.Std.Result.ok (.inr ())
                    else
                      let __t_20 ← qbe_tv.fits_bits vg5 a k
                      if __t_20 then
                        Aeneas.Std.Result.ok (.inl (a, vg5))
                      else
                        Aeneas.Std.Result.ok (.inr ())
                  else
                    Aeneas.Std.Result.ok (.inr ())
                match __s2 with
                | .inl __r2 => Aeneas.Std.Result.ok __r2
                | .inr () =>
                  let (__t_22, vg6) ← qbe_tv.vg_intern vg5 (qbe_tv.SymNode.SUn cls op a)
                  Aeneas.Std.Result.ok (__t_22, vg6)
partial_fixpoint

/-- `fn:qbe_tv::swap_cmp` -/
def swap_cmp (op : qbe_tv.BinOp) :
    Aeneas.Std.Result (Option qbe_tv.BinOp) := do
  match op with
  | .CSgt c =>
    Aeneas.Std.Result.ok (Option.some (qbe_tv.BinOp.CSlt c) : (Option qbe_tv.BinOp))
  | .CSge c_1 =>
    Aeneas.Std.Result.ok (Option.some (qbe_tv.BinOp.CSle c_1) : (Option qbe_tv.BinOp))
  | .CUgt c_2 =>
    Aeneas.Std.Result.ok (Option.some (qbe_tv.BinOp.CUlt c_2) : (Option qbe_tv.BinOp))
  | .CUge c_3 =>
    Aeneas.Std.Result.ok (Option.some (qbe_tv.BinOp.CUle c_3) : (Option qbe_tv.BinOp))
  | _ =>
    Aeneas.Std.Result.ok (Option.none : (Option qbe_tv.BinOp))

/-- `fn:qbe_tv::binop_commutes` -/
def binop_commutes (op : qbe_tv.BinOp) :
    Aeneas.Std.Result Bool := do
  match op with
  | .Add =>
    Aeneas.Std.Result.ok Bool.true
  | .Mul =>
    Aeneas.Std.Result.ok Bool.true
  | .UMulH =>
    Aeneas.Std.Result.ok Bool.true
  | .And =>
    Aeneas.Std.Result.ok Bool.true
  | .Or =>
    Aeneas.Std.Result.ok Bool.true
  | .Xor =>
    Aeneas.Std.Result.ok Bool.true
  | .CEq _ =>
    Aeneas.Std.Result.ok Bool.true
  | .CNe _ =>
    Aeneas.Std.Result.ok Bool.true
  | _ =>
    Aeneas.Std.Result.ok Bool.false

/-- `fn:qbe_tv::binop_cmp_cls` -/
def binop_cmp_cls (op : qbe_tv.BinOp) (dflt : qbe_tv.Cls) :
    Aeneas.Std.Result qbe_tv.Cls := do
  match op with
  | .CEq c =>
    Aeneas.Std.Result.ok c
  | .CNe c_1 =>
    Aeneas.Std.Result.ok c_1
  | .CSlt c_2 =>
    Aeneas.Std.Result.ok c_2
  | .CSle c_3 =>
    Aeneas.Std.Result.ok c_3
  | .CSgt c_4 =>
    Aeneas.Std.Result.ok c_4
  | .CSge c_5 =>
    Aeneas.Std.Result.ok c_5
  | .CUlt c_6 =>
    Aeneas.Std.Result.ok c_6
  | .CUle c_7 =>
    Aeneas.Std.Result.ok c_7
  | .CUgt c_8 =>
    Aeneas.Std.Result.ok c_8
  | .CUge c_9 =>
    Aeneas.Std.Result.ok c_9
  | _ =>
    Aeneas.Std.Result.ok dflt

/-- `fn:qbe_tv::binop_is_shift` -/
def binop_is_shift (op : qbe_tv.BinOp) :
    Aeneas.Std.Result Bool := do
  match op with
  | .Shl =>
    Aeneas.Std.Result.ok Bool.true
  | .Shr =>
    Aeneas.Std.Result.ok Bool.true
  | .Sar =>
    Aeneas.Std.Result.ok Bool.true
  | .Ror =>
    Aeneas.Std.Result.ok Bool.true
  | _ =>
    Aeneas.Std.Result.ok Bool.false

/-- `fn:qbe_tv::binop_arg_cls` -/
def binop_arg_cls (op : qbe_tv.BinOp) (cls : qbe_tv.Cls) (n : Aeneas.Std.I32) :
    Aeneas.Std.Result qbe_tv.Cls := do
  let __t ← qbe_tv.binop_is_cmp op
  if __t then
    let __t_1 ← qbe_tv.binop_cmp_cls op cls
    Aeneas.Std.Result.ok __t_1
  else
    let __t_2 ← qbe_tv.binop_is_shift op
    Aeneas.Std.Result.ok (if (__t_2 && (n == 1#i32)) then qbe_tv.Cls.W else cls)

/-- `fn:qbe_tv::is_assoc_op` -/
def is_assoc_op (op : qbe_tv.BinOp) :
    Aeneas.Std.Result Bool := do
  match op with
  | .Add =>
    Aeneas.Std.Result.ok Bool.true
  | .Mul =>
    Aeneas.Std.Result.ok Bool.true
  | .And =>
    Aeneas.Std.Result.ok Bool.true
  | .Or =>
    Aeneas.Std.Result.ok Bool.true
  | .Xor =>
    Aeneas.Std.Result.ok Bool.true
  | _ =>
    Aeneas.Std.Result.ok Bool.false

mutual

/-- `fn:qbe_tv::vg_canon_bin` -/
def vg_canon_bin (vg : qbe_tv.ValGraph) (cls : qbe_tv.Cls) (op0 : qbe_tv.BinOp) (a0 : Aeneas.Std.I32) (b0 : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph) := do
  let __t ← qbe_tv.vg_valid vg a0
  let __t_2 ← do
    if (!__t) then
      Aeneas.Std.Result.ok Bool.true
    else
      let __t_1 ← qbe_tv.vg_valid vg b0
      Aeneas.Std.Result.ok (!__t_1)
  if __t_2 then
    Aeneas.Std.Result.ok ((-1)#i32, vg)
  else
    let op := op0
    let a := a0
    let b := b0
    let __t_3 ← qbe_tv.swap_cmp op0
    let (op1, a1, b1) ← do
      match __t_3 with
      | .some o =>
        let op2 := o
        let a2 := b0
        let b2 := a0
        Aeneas.Std.Result.ok (op2, a2, b2)
      | .none =>
        Aeneas.Std.Result.ok (op, a, b)
    let __t_4 ← qbe_tv.vg_const vg a1
    let __s : (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph) qbe_tv.ValGraph) ← do
      match __t_4 with
      | .some x =>
        let __t_5 ← qbe_tv.vg_const vg b1
        match __t_5 with
        | .some y =>
          let __t_6 ← qbe_tv.eval_bin_const cls op1 x y
          match __t_6 with
          | .some r =>
            let (__t_8, vg1) ← qbe_tv.vg_konst vg cls r
            Aeneas.Std.Result.ok (.inl (__t_8, vg1))
          | .none =>
            Aeneas.Std.Result.ok (.inr vg)
        | .none =>
          Aeneas.Std.Result.ok (.inr vg)
      | .none =>
        Aeneas.Std.Result.ok (.inr vg)
    match __s with
    | .inl __r => Aeneas.Std.Result.ok __r
    | .inr vg2 =>
      let __s1 : (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph) qbe_tv.ValGraph) ← do
        if (op1 == qbe_tv.BinOp.Sub) then
          let __t_9 ← qbe_tv.vg_const vg2 b1
          match __t_9 with
          | .some y_1 =>
            let (nb, vg3) ← qbe_tv.vg_konst vg2 cls (Pion.U64.sub 0#u64 y_1)
            let (__t_13, vg4) ← qbe_tv.vg_canon_bin vg3 cls qbe_tv.BinOp.Add a1 nb
            Aeneas.Std.Result.ok (.inl (__t_13, vg4))
          | .none =>
            Aeneas.Std.Result.ok (.inr vg2)
        else
          Aeneas.Std.Result.ok (.inr vg2)
      match __s1 with
      | .inl __r1 => Aeneas.Std.Result.ok __r1
      | .inr vg5 =>
        let __t_14 ← qbe_tv.binop_commutes op1
        let (a3, b3) ← do
          if __t_14 then
            let __t_15 ← qbe_tv.vg_const vg5 a1
            let ca := (Pion.Option.is_some __t_15)
            let __t_16 ← qbe_tv.vg_const vg5 b1
            let cb := (Pion.Option.is_some __t_16)
            if ((ca && (!cb)) || (((!ca) && (!cb)) && (Decidable.decide (a1 > b1)))) then
              let t := a1
              let a4 := b1
              let b4 := t
              Aeneas.Std.Result.ok (a4, b4)
            else
              Aeneas.Std.Result.ok (a1, b1)
          else
            Aeneas.Std.Result.ok (a1, b1)
        let __t_17 ← qbe_tv.vg_const vg5 b3
        let __s2 : (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph) qbe_tv.ValGraph) ← do
          match __t_17 with
          | .some y0 =>
            let (r_1, vg6) ← qbe_tv.canon_bin_rconst vg5 cls op1 a3 b3 y0
            if r_1 >= 0#i32 then
              Aeneas.Std.Result.ok (.inl (r_1, vg6))
            else
              Aeneas.Std.Result.ok (.inr vg6)
          | .none =>
            Aeneas.Std.Result.ok (.inr vg5)
        match __s2 with
        | .inl __r2 => Aeneas.Std.Result.ok __r2
        | .inr vg7 =>
          let __s3 : (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph) qbe_tv.ValGraph) ← do
            if a3 = b3 then
              match op1 with
              | .Sub =>
                let (__t_21, vg8) ← qbe_tv.vg_konst vg7 cls 0#u64
                Aeneas.Std.Result.ok (.inl (__t_21, vg8))
              | .Xor =>
                let (__t_23, vg9) ← qbe_tv.vg_konst vg7 cls 0#u64
                Aeneas.Std.Result.ok (.inl (__t_23, vg9))
              | .And =>
                Aeneas.Std.Result.ok (.inl (a3, vg7))
              | .Or =>
                Aeneas.Std.Result.ok (.inl (a3, vg7))
              | .CEq _ =>
                let (__t_25, vg10) ← qbe_tv.vg_konst vg7 cls 1#u64
                Aeneas.Std.Result.ok (.inl (__t_25, vg10))
              | .CSle _ =>
                let (__t_27, vg11) ← qbe_tv.vg_konst vg7 cls 1#u64
                Aeneas.Std.Result.ok (.inl (__t_27, vg11))
              | .CUle _ =>
                let (__t_29, vg12) ← qbe_tv.vg_konst vg7 cls 1#u64
                Aeneas.Std.Result.ok (.inl (__t_29, vg12))
              | .CNe _ =>
                let (__t_31, vg13) ← qbe_tv.vg_konst vg7 cls 0#u64
                Aeneas.Std.Result.ok (.inl (__t_31, vg13))
              | .CSlt _ =>
                let (__t_33, vg14) ← qbe_tv.vg_konst vg7 cls 0#u64
                Aeneas.Std.Result.ok (.inl (__t_33, vg14))
              | .CUlt _ =>
                let (__t_35, vg15) ← qbe_tv.vg_konst vg7 cls 0#u64
                Aeneas.Std.Result.ok (.inl (__t_35, vg15))
              | _ =>
                Aeneas.Std.Result.ok (.inr vg7)
            else
              Aeneas.Std.Result.ok (.inr vg7)
          match __s3 with
          | .inl __r3 => Aeneas.Std.Result.ok __r3
          | .inr vg16 =>
            let (__t_37, vg17) ← qbe_tv.vg_intern vg16 (qbe_tv.SymNode.SBin cls op1 a3 b3)
            Aeneas.Std.Result.ok (__t_37, vg17)
partial_fixpoint

/-- `fn:qbe_tv::canon_bin_rconst` -/
def canon_bin_rconst (vg : qbe_tv.ValGraph) (cls : qbe_tv.Cls) (op : qbe_tv.BinOp) (a : Aeneas.Std.I32) (b : Aeneas.Std.I32) (y0 : Aeneas.Std.U64) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph) := do
  let __t ← qbe_tv.binop_arg_cls op cls 1#i32
  let y ← qbe_tv.mask_cls __t y0
  let __s : (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph) qbe_tv.ValGraph) ← do
    match op with
    | .Add =>
      if y = 0#u64 then
        Aeneas.Std.Result.ok (.inl (a, vg))
      else
        Aeneas.Std.Result.ok (.inr vg)
    | .Mul =>
      if y = 0#u64 then
        let (__t_3, vg1) ← qbe_tv.vg_konst vg cls 0#u64
        Aeneas.Std.Result.ok (.inl (__t_3, vg1))
      else
        if y = 1#u64 then
          Aeneas.Std.Result.ok (.inl (a, vg))
        else
          let k ← qbe_tv.log2_exact cls y
          if k > 0#i32 then
            let (kv, vg2) ← qbe_tv.vg_konst vg qbe_tv.Cls.W (Pion.I64.reinterpret_as_uint64 (Pion.I32.to_int64 k))
            let (__t_8, vg3) ← qbe_tv.vg_canon_bin vg2 cls qbe_tv.BinOp.Shl a kv
            Aeneas.Std.Result.ok (.inl (__t_8, vg3))
          else
            Aeneas.Std.Result.ok (.inr vg)
    | .And =>
      if y = 0#u64 then
        let (__t_10, vg4) ← qbe_tv.vg_konst vg cls 0#u64
        Aeneas.Std.Result.ok (.inl (__t_10, vg4))
      else
        let __t_11 ← qbe_tv.all_ones cls
        if y = __t_11 then
          Aeneas.Std.Result.ok (.inl (a, vg))
        else
          if (cls == qbe_tv.Cls.W) then
            let n ← qbe_tv.low_mask_bits y
            let __t_14 ← do
              if n > 0#i32 then
                let __t_13 ← qbe_tv.fits_bits vg a n
                Aeneas.Std.Result.ok __t_13
              else
                Aeneas.Std.Result.ok Bool.false
            if __t_14 then
              Aeneas.Std.Result.ok (.inl (a, vg))
            else
              Aeneas.Std.Result.ok (.inr vg)
          else
            Aeneas.Std.Result.ok (.inr vg)
    | .Or =>
      if y = 0#u64 then
        Aeneas.Std.Result.ok (.inl (a, vg))
      else
        let __t_15 ← qbe_tv.all_ones cls
        if y = __t_15 then
          Aeneas.Std.Result.ok (.inl (b, vg))
        else
          Aeneas.Std.Result.ok (.inr vg)
    | .Xor =>
      if y = 0#u64 then
        Aeneas.Std.Result.ok (.inl (a, vg))
      else
        Aeneas.Std.Result.ok (.inr vg)
    | .Shl =>
      let __t_16 ← qbe_tv.shift_amount cls y
      if __t_16 = 0#i32 then
        Aeneas.Std.Result.ok (.inl (a, vg))
      else
        Aeneas.Std.Result.ok (.inr vg)
    | .Shr =>
      let __t_17 ← qbe_tv.shift_amount cls y
      if __t_17 = 0#i32 then
        Aeneas.Std.Result.ok (.inl (a, vg))
      else
        Aeneas.Std.Result.ok (.inr vg)
    | .Sar =>
      let __t_18 ← qbe_tv.shift_amount cls y
      if __t_18 = 0#i32 then
        Aeneas.Std.Result.ok (.inl (a, vg))
      else
        Aeneas.Std.Result.ok (.inr vg)
    | .Ror =>
      let __t_19 ← qbe_tv.shift_amount cls y
      if __t_19 = 0#i32 then
        Aeneas.Std.Result.ok (.inl (a, vg))
      else
        Aeneas.Std.Result.ok (.inr vg)
    | .Div =>
      if y = 1#u64 then
        Aeneas.Std.Result.ok (.inl (a, vg))
      else
        Aeneas.Std.Result.ok (.inr vg)
    | .UDiv =>
      if y = 1#u64 then
        Aeneas.Std.Result.ok (.inl (a, vg))
      else
        let k_1 ← qbe_tv.log2_exact cls y
        if k_1 > 0#i32 then
          let (kv_1, vg5) ← qbe_tv.vg_konst vg qbe_tv.Cls.W (Pion.I64.reinterpret_as_uint64 (Pion.I32.to_int64 k_1))
          let (__t_24, vg6) ← qbe_tv.vg_canon_bin vg5 cls qbe_tv.BinOp.Shr a kv_1
          Aeneas.Std.Result.ok (.inl (__t_24, vg6))
        else
          Aeneas.Std.Result.ok (.inr vg)
    | .Rem =>
      if y = 1#u64 then
        let (__t_26, vg7) ← qbe_tv.vg_konst vg cls 0#u64
        Aeneas.Std.Result.ok (.inl (__t_26, vg7))
      else
        let __t_27 ← qbe_tv.is_safe_div_const cls qbe_tv.BinOp.Rem (Option.none : (Option Aeneas.Std.U64)) y
        if __t_27 then
          let (qv, vg8) ← qbe_tv.vg_canon_bin vg cls qbe_tv.BinOp.Div a b
          let (pv, vg9) ← qbe_tv.vg_canon_bin vg8 cls qbe_tv.BinOp.Mul qv b
          let (__t_33, vg10) ← qbe_tv.vg_canon_bin vg9 cls qbe_tv.BinOp.Sub a pv
          Aeneas.Std.Result.ok (.inl (__t_33, vg10))
        else
          Aeneas.Std.Result.ok (.inr vg)
    | .URem =>
      if y = 1#u64 then
        let (__t_35, vg11) ← qbe_tv.vg_konst vg cls 0#u64
        Aeneas.Std.Result.ok (.inl (__t_35, vg11))
      else
        let k_2 ← qbe_tv.log2_exact cls y
        if k_2 > 0#i32 then
          let (mv, vg12) ← qbe_tv.vg_konst vg cls (Pion.U64.sub y 1#u64)
          let (__t_40, vg13) ← qbe_tv.vg_canon_bin vg12 cls qbe_tv.BinOp.And a mv
          Aeneas.Std.Result.ok (.inl (__t_40, vg13))
        else
          Aeneas.Std.Result.ok (.inr vg)
    | .CEq c =>
      let __t_42 ← do
        if (((c == qbe_tv.Cls.W) && (cls == qbe_tv.Cls.W)) && (y == 1#u64)) then
          let __t_41 ← qbe_tv.is_bool_node vg a
          Aeneas.Std.Result.ok __t_41
        else
          Aeneas.Std.Result.ok Bool.false
      if __t_42 then
        Aeneas.Std.Result.ok (.inl (a, vg))
      else
        let __t_44 ← do
          if (c == qbe_tv.Cls.L) then
            let __t_43 ← qbe_tv.vg_valid vg a
            Aeneas.Std.Result.ok __t_43
          else
            Aeneas.Std.Result.ok Bool.false
        if __t_44 then
          let __t_45 ← Pion.Array.get vg.nodes a
          match __t_45 with
          | .SUn .L .ExtUW x =>
            let __t_46 ← qbe_tv.vg_cls vg x
            if (__t_46 == qbe_tv.Cls.W) then
              if y > 4294967295#u64 then
                let (__t_48, vg14) ← qbe_tv.vg_konst vg cls 0#u64
                Aeneas.Std.Result.ok (.inl (__t_48, vg14))
              else
                let (yw, vg15) ← qbe_tv.vg_konst vg qbe_tv.Cls.W y
                let (__t_52, vg16) ← qbe_tv.vg_canon_bin vg15 cls (qbe_tv.BinOp.CEq qbe_tv.Cls.W) x yw
                Aeneas.Std.Result.ok (.inl (__t_52, vg16))
            else
              Aeneas.Std.Result.ok (.inr vg)
          | .SUn .L .ExtSW x_1 =>
            let __t_53 ← qbe_tv.vg_cls vg x_1
            if (__t_53 == qbe_tv.Cls.W) then
              let __t_54 ← qbe_tv.sext32 y
              if __t_54 ≠ y then
                let (__t_56, vg17) ← qbe_tv.vg_konst vg cls 0#u64
                Aeneas.Std.Result.ok (.inl (__t_56, vg17))
              else
                let (yw_1, vg18) ← qbe_tv.vg_konst vg qbe_tv.Cls.W y
                let (__t_60, vg19) ← qbe_tv.vg_canon_bin vg18 cls (qbe_tv.BinOp.CEq qbe_tv.Cls.W) x_1 yw_1
                Aeneas.Std.Result.ok (.inl (__t_60, vg19))
            else
              Aeneas.Std.Result.ok (.inr vg)
          | _ =>
            Aeneas.Std.Result.ok (.inr vg)
        else
          Aeneas.Std.Result.ok (.inr vg)
    | .CNe c_1 =>
      let __t_62 ← do
        if (((c_1 == qbe_tv.Cls.W) && (cls == qbe_tv.Cls.W)) && (y == 0#u64)) then
          let __t_61 ← qbe_tv.is_bool_node vg a
          Aeneas.Std.Result.ok __t_61
        else
          Aeneas.Std.Result.ok Bool.false
      if __t_62 then
        Aeneas.Std.Result.ok (.inl (a, vg))
      else
        let __t_64 ← do
          if (c_1 == qbe_tv.Cls.L) then
            let __t_63 ← qbe_tv.vg_valid vg a
            Aeneas.Std.Result.ok __t_63
          else
            Aeneas.Std.Result.ok Bool.false
        if __t_64 then
          let __t_65 ← Pion.Array.get vg.nodes a
          match __t_65 with
          | .SUn .L .ExtUW x_2 =>
            let __t_66 ← qbe_tv.vg_cls vg x_2
            if (__t_66 == qbe_tv.Cls.W) then
              if y > 4294967295#u64 then
                let (__t_68, vg20) ← qbe_tv.vg_konst vg cls 1#u64
                Aeneas.Std.Result.ok (.inl (__t_68, vg20))
              else
                let (yw_2, vg21) ← qbe_tv.vg_konst vg qbe_tv.Cls.W y
                let (__t_72, vg22) ← qbe_tv.vg_canon_bin vg21 cls (qbe_tv.BinOp.CNe qbe_tv.Cls.W) x_2 yw_2
                Aeneas.Std.Result.ok (.inl (__t_72, vg22))
            else
              Aeneas.Std.Result.ok (.inr vg)
          | .SUn .L .ExtSW x_3 =>
            let __t_73 ← qbe_tv.vg_cls vg x_3
            if (__t_73 == qbe_tv.Cls.W) then
              let __t_74 ← qbe_tv.sext32 y
              if __t_74 ≠ y then
                let (__t_76, vg23) ← qbe_tv.vg_konst vg cls 1#u64
                Aeneas.Std.Result.ok (.inl (__t_76, vg23))
              else
                let (yw_3, vg24) ← qbe_tv.vg_konst vg qbe_tv.Cls.W y
                let (__t_80, vg25) ← qbe_tv.vg_canon_bin vg24 cls (qbe_tv.BinOp.CNe qbe_tv.Cls.W) x_3 yw_3
                Aeneas.Std.Result.ok (.inl (__t_80, vg25))
            else
              Aeneas.Std.Result.ok (.inr vg)
          | _ =>
            Aeneas.Std.Result.ok (.inr vg)
        else
          Aeneas.Std.Result.ok (.inr vg)
    | _ =>
      Aeneas.Std.Result.ok (.inr vg)
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr vg26 =>
    let __t_81 ← qbe_tv.is_assoc_op op
    let __t_83 ← do
      if __t_81 then
        let __t_82 ← qbe_tv.vg_valid vg26 a
        Aeneas.Std.Result.ok __t_82
      else
        Aeneas.Std.Result.ok Bool.false
    if __t_83 then
      let __t_84 ← Pion.Array.get vg26.nodes a
      match __t_84 with
      | .SBin c2 op2 x_4 z =>
        let __t_86 ← do
          if ((c2 == cls) && (op2 == op)) then
            let __t_85 ← qbe_tv.vg_cls vg26 x_4
            Aeneas.Std.Result.ok (__t_85 == cls)
          else
            Aeneas.Std.Result.ok Bool.false
        if __t_86 then
          let __t_87 ← qbe_tv.vg_const vg26 z
          match __t_87 with
          | .some zc =>
            let __t_88 ← qbe_tv.eval_bin_const cls op zc y
            match __t_88 with
            | .some r =>
              let (rv, vg27) ← qbe_tv.vg_konst vg26 cls r
              let (__t_92, vg28) ← qbe_tv.vg_canon_bin vg27 cls op x_4 rv
              Aeneas.Std.Result.ok (__t_92, vg28)
            | .none =>
              Aeneas.Std.Result.ok ((-1)#i32, vg26)
          | .none =>
            Aeneas.Std.Result.ok ((-1)#i32, vg26)
        else
          Aeneas.Std.Result.ok ((-1)#i32, vg26)
      | _ =>
        Aeneas.Std.Result.ok ((-1)#i32, vg26)
    else
      Aeneas.Std.Result.ok ((-1)#i32, vg26)
partial_fixpoint

end

/-- `fn:qbe_tv::is_ring_op` -/
def is_ring_op (op : qbe_tv.BinOp) :
    Aeneas.Std.Result Bool := do
  match op with
  | .Add =>
    Aeneas.Std.Result.ok Bool.true
  | .Sub =>
    Aeneas.Std.Result.ok Bool.true
  | .Mul =>
    Aeneas.Std.Result.ok Bool.true
  | .And =>
    Aeneas.Std.Result.ok Bool.true
  | .Or =>
    Aeneas.Std.Result.ok Bool.true
  | .Xor =>
    Aeneas.Std.Result.ok Bool.true
  | _ =>
    Aeneas.Std.Result.ok Bool.false

/-- `fn:qbe_tv::vg_trunc_w` -/
def vg_trunc_w (vg : qbe_tv.ValGraph) (v : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph) := do
  let __t ← qbe_tv.vg_valid vg v
  if (!__t) then
    Aeneas.Std.Result.ok ((-1)#i32, vg)
  else
    let n ← Pion.Array.get vg.nodes v
    match n with
    | .SConst _ x =>
      let (__t_4, vg1) ← qbe_tv.vg_konst vg qbe_tv.Cls.W x
      Aeneas.Std.Result.ok (__t_4, vg1)
    | .SUn _ op a =>
      let k ← qbe_tv.unop_ext_bits op
      if ((k == 32#i32) || (op == qbe_tv.UnOp.Copy)) then
        let __t_6 ← qbe_tv.vg_cls vg a
        if (__t_6 == qbe_tv.Cls.W) then
          Aeneas.Std.Result.ok (a, vg)
        else
          let (__t_8, vg2) ← qbe_tv.vg_intern vg (qbe_tv.SymNode.SUn qbe_tv.Cls.W qbe_tv.UnOp.Copy v)
          Aeneas.Std.Result.ok (__t_8, vg2)
      else
        if k > 0#i32 then
          let (__t_11, vg3) ← qbe_tv.vg_canon_un vg qbe_tv.Cls.W op a
          Aeneas.Std.Result.ok (__t_11, vg3)
        else
          if (op == qbe_tv.UnOp.Neg) then
            let (ta, vg4) ← qbe_tv.vg_trunc_w vg a
            let (__t_15, vg5) ← qbe_tv.vg_canon_un vg4 qbe_tv.Cls.W op ta
            Aeneas.Std.Result.ok (__t_15, vg5)
          else
            let (__t_17, vg6) ← qbe_tv.vg_intern vg (qbe_tv.SymNode.SUn qbe_tv.Cls.W qbe_tv.UnOp.Copy v)
            Aeneas.Std.Result.ok (__t_17, vg6)
    | .SBin _ op_1 a_1 b =>
      let __t_21 ← qbe_tv.binop_is_cmp op_1
      if __t_21 then
        let (__t_23, vg7) ← qbe_tv.vg_canon_bin vg qbe_tv.Cls.W op_1 a_1 b
        Aeneas.Std.Result.ok (__t_23, vg7)
      else
        let __t_24 ← qbe_tv.is_ring_op op_1
        if __t_24 then
          let (ta_1, vg8) ← qbe_tv.vg_trunc_w vg a_1
          let (tb, vg9) ← qbe_tv.vg_trunc_w vg8 b
          let (__t_30, vg10) ← qbe_tv.vg_canon_bin vg9 qbe_tv.Cls.W op_1 ta_1 tb
          Aeneas.Std.Result.ok (__t_30, vg10)
        else
          let (__t_32, vg11) ← qbe_tv.vg_intern vg (qbe_tv.SymNode.SUn qbe_tv.Cls.W qbe_tv.UnOp.Copy v)
          Aeneas.Std.Result.ok (__t_32, vg11)
    | _ =>
      let (__t_36, vg12) ← qbe_tv.vg_intern vg (qbe_tv.SymNode.SUn qbe_tv.Cls.W qbe_tv.UnOp.Copy v)
      Aeneas.Std.Result.ok (__t_36, vg12)
partial_fixpoint

/-- `fn:qbe_tv::vg_use` -/
def vg_use (vg : qbe_tv.ValGraph) (cls : qbe_tv.Cls) (v : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph) := do
  let __t ← qbe_tv.vg_valid vg v
  if (!__t) then
    Aeneas.Std.Result.ok ((-1)#i32, vg)
  else
    let __t_1 ← qbe_tv.vg_cls vg v
    if (__t_1 == cls) then
      Aeneas.Std.Result.ok (v, vg)
    else
      match cls with
      | .W =>
        let (__t_4, vg1) ← qbe_tv.vg_trunc_w vg v
        Aeneas.Std.Result.ok (__t_4, vg1)
      | .L =>
        let __t_5 ← qbe_tv.fits_bits vg v 31#i32
        if __t_5 then
          let (__t_7, vg2) ← qbe_tv.vg_canon_un vg qbe_tv.Cls.L qbe_tv.UnOp.ExtUW v
          Aeneas.Std.Result.ok (__t_7, vg2)
        else
          let (__t_9, vg3) ← qbe_tv.vg_intern vg (qbe_tv.SymNode.SUn qbe_tv.Cls.L qbe_tv.UnOp.Copy v)
          Aeneas.Std.Result.ok (__t_9, vg3)

def vid_mentions_blk_loop0.body (vg : qbe_tv.ValGraph) (blk : Aeneas.Std.I32) (i : Aeneas.Std.I32) (mark : (Pion.Array Bool)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Bool)) (Sum Bool (Aeneas.Std.I32 × (Pion.Array Bool)))) := do
  if i >= 0#i32 then
    let __t_3 ← Pion.Array.get mark i
    let __s : (Sum Bool (Pion.Array Bool)) ← do
      if __t_3 then
        let __t_4 ← Pion.Array.get vg.nodes i
        match __t_4 with
        | .SPhi _ b _ =>
          if b = blk then
            Aeneas.Std.Result.ok (.inl Bool.true)
          else
            Aeneas.Std.Result.ok (.inr mark)
        | .SEffect _ b_1 _ =>
          if b_1 = blk then
            Aeneas.Std.Result.ok (.inl Bool.true)
          else
            Aeneas.Std.Result.ok (.inr mark)
        | .SUn _ _ a =>
          if ((Decidable.decide (a >= 0#i32)) && (Decidable.decide (a < i))) then
            let __t_5 := a
            let mark1 ← Pion.Array.set mark __t_5 Bool.true
            Aeneas.Std.Result.ok (.inr mark1)
          else
            Aeneas.Std.Result.ok (.inr mark)
        | .SBin _ _ a_1 c =>
          let mark2 ← do
            if ((Decidable.decide (a_1 >= 0#i32)) && (Decidable.decide (a_1 < i))) then
              let __t_7 := a_1
              let mark3 ← Pion.Array.set mark __t_7 Bool.true
              Aeneas.Std.Result.ok mark3
            else
              Aeneas.Std.Result.ok mark
          if ((Decidable.decide (c >= 0#i32)) && (Decidable.decide (c < i))) then
            let __t_9 := c
            let mark4 ← Pion.Array.set mark2 __t_9 Bool.true
            Aeneas.Std.Result.ok (.inr mark4)
          else
            Aeneas.Std.Result.ok (.inr mark2)
        | _ =>
          Aeneas.Std.Result.ok (.inr mark)
      else
        Aeneas.Std.Result.ok (.inr mark)
    match __s with
    | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
    | .inr mark5 =>
      let i1 := (Pion.I32.sub i 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (i1, mark5))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (i, mark)))

def vid_mentions_blk_loop0 (vg : qbe_tv.ValGraph) (blk : Aeneas.Std.I32) (i : Aeneas.Std.I32) (mark : (Pion.Array Bool)) :
    Aeneas.Std.Result (Sum Bool (Aeneas.Std.I32 × (Pion.Array Bool))) :=
  Aeneas.Std.loop (fun (i, mark) => qbe_tv.vid_mentions_blk_loop0.body vg blk i mark) (i, mark)

/-- `fn:qbe_tv::vid_mentions_blk` -/
def vid_mentions_blk (vg : qbe_tv.ValGraph) (vid : Aeneas.Std.I32) (blk : Aeneas.Std.I32) :
    Aeneas.Std.Result Bool := do
  let __t ← qbe_tv.vg_valid vg vid
  if (!__t) then
    Aeneas.Std.Result.ok Bool.false
  else
    let mark := (Pion.Array.make (Pion.I32.add vid 1#i32) Bool.false : (Pion.Array Bool))
    let __t_1 := vid
    let mark1 ← Pion.Array.set mark __t_1 Bool.true
    let i := vid
    let __s ← qbe_tv.vid_mentions_blk_loop0 vg blk i mark1
    match __s with
    | .inl __r => Aeneas.Std.Result.ok __r
    | .inr (i1, mark2) =>
      Aeneas.Std.Result.ok Bool.false

def blk_mentions_table_loop0.body (n : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) (blk : Aeneas.Std.I32) (i : Aeneas.Std.I32) (m : (Pion.Array Bool)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Bool)) (Aeneas.Std.I32 × (Pion.Array Bool))) := do
  if i < n then
    let __t_1 ← Pion.Array.get vg.nodes i
    let hit ← do
      match __t_1 with
      | .SPhi _ b _ =>
        Aeneas.Std.Result.ok (b == blk)
      | .SEffect _ b_1 _ =>
        Aeneas.Std.Result.ok (b_1 == blk)
      | .SUn _ _ a =>
        if ((Decidable.decide (a >= 0#i32)) && (Decidable.decide (a < i))) then
          let __t_3 ← Pion.Array.get m a
          Aeneas.Std.Result.ok __t_3
        else
          Aeneas.Std.Result.ok Bool.false
      | .SBin _ _ a_1 c =>
        let __t_6 ← do
          if ((Decidable.decide (a_1 >= 0#i32)) && (Decidable.decide (a_1 < i))) then
            let __t_5 ← Pion.Array.get m a_1
            Aeneas.Std.Result.ok __t_5
          else
            Aeneas.Std.Result.ok Bool.false
        if __t_6 then
          Aeneas.Std.Result.ok Bool.true
        else
          if ((Decidable.decide (c >= 0#i32)) && (Decidable.decide (c < i))) then
            let __t_7 ← Pion.Array.get m c
            Aeneas.Std.Result.ok __t_7
          else
            Aeneas.Std.Result.ok Bool.false
      | _ =>
        Aeneas.Std.Result.ok Bool.false
    let m1 ← do
      if hit then
        let __t_10 := i
        let m2 ← Pion.Array.set m __t_10 Bool.true
        Aeneas.Std.Result.ok m2
      else
        Aeneas.Std.Result.ok m
    let i1 := (Pion.I32.add i 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (i1, m1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (i, m))

def blk_mentions_table_loop0 (n : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) (blk : Aeneas.Std.I32) (i : Aeneas.Std.I32) (m : (Pion.Array Bool)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Bool)) :=
  Aeneas.Std.loop (fun (i, m) => qbe_tv.blk_mentions_table_loop0.body n vg blk i m) (i, m)

/-- `fn:qbe_tv::blk_mentions_table` -/
def blk_mentions_table (vg : qbe_tv.ValGraph) (blk : Aeneas.Std.I32) :
    Aeneas.Std.Result (Pion.Array Bool) := do
  let n ← Pion.Array.length vg.nodes
  let m := (Pion.Array.make n Bool.false : (Pion.Array Bool))
  let i := 0#i32
  let (i1, m1) ← qbe_tv.blk_mentions_table_loop0 n vg blk i m
  Aeneas.Std.Result.ok m1

/-- `fn:qbe_tv::mask_ext_op` -/
def mask_ext_op (cls : qbe_tv.Cls) (y : Aeneas.Std.U64) :
    Aeneas.Std.Result (Option qbe_tv.UnOp) := do
  Aeneas.Std.Result.ok (if y = 255#u64 then (Option.some qbe_tv.UnOp.ExtUB : (Option qbe_tv.UnOp)) else (if y = 65535#u64 then (Option.some qbe_tv.UnOp.ExtUH : (Option qbe_tv.UnOp)) else (if ((y == 4294967295#u64) && (cls == qbe_tv.Cls.L)) then (Option.some qbe_tv.UnOp.ExtUW : (Option qbe_tv.UnOp)) else (Option.none : (Option qbe_tv.UnOp)))))

/-- `fn:qbe_tv::shift_of` -/
def shift_of (vg : qbe_tv.ValGraph) (cls : qbe_tv.Cls) (op : qbe_tv.BinOp) (v : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × Aeneas.Std.I32) := do
  let __t ← qbe_tv.vg_valid vg v
  if (!__t) then
    Aeneas.Std.Result.ok ((-1)#i32, 0#i32)
  else
    let __t_1 ← Pion.Array.get vg.nodes v
    match __t_1 with
    | .SBin c o x k =>
      let __t_4 ← do
        if ((c == cls) && (o == op)) then
          let __t_3 ← qbe_tv.vg_valid vg x
          Aeneas.Std.Result.ok __t_3
        else
          Aeneas.Std.Result.ok Bool.false
      let __t_6 ← do
        if __t_4 then
          let __t_5 ← qbe_tv.vg_cls vg x
          Aeneas.Std.Result.ok (__t_5 == cls)
        else
          Aeneas.Std.Result.ok Bool.false
      if __t_6 then
        let __t_7 ← qbe_tv.vg_const vg k
        match __t_7 with
        | .some kc =>
          let __t_9 ← qbe_tv.shift_amount cls kc
          Aeneas.Std.Result.ok (x, __t_9)
        | .none =>
          Aeneas.Std.Result.ok ((-1)#i32, 0#i32)
      else
        Aeneas.Std.Result.ok ((-1)#i32, 0#i32)
    | _ =>
      Aeneas.Std.Result.ok ((-1)#i32, 0#i32)

/-- `fn:qbe_tv::rot_count` -/
def rot_count (vg : qbe_tv.ValGraph) (cls : qbe_tv.Cls) (r : Aeneas.Std.I32) (l : Aeneas.Std.I32) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  let __t ← qbe_tv.shift_of vg cls qbe_tv.BinOp.Shr r
  let (xr, sr) := __t
  let __t_1 ← qbe_tv.shift_of vg cls qbe_tv.BinOp.Shl l
  let (xl, sl) := __t_1
  if (((Decidable.decide (xr < 0#i32)) || (Decidable.decide (xl < 0#i32))) || (xr != xl)) then
    Aeneas.Std.Result.ok (-1)#i32
  else
    let __t_3 ← do
      if ((Decidable.decide (sr <= 0#i32)) || (Decidable.decide (sl <= 0#i32))) then
        Aeneas.Std.Result.ok Bool.true
      else
        let __t_2 ← qbe_tv.cls_bits cls
        Aeneas.Std.Result.ok ((Pion.I32.add sr sl) != __t_2)
    if __t_3 then
      Aeneas.Std.Result.ok (-1)#i32
    else
      let __t_4 ← Pion.Array.get vg.nodes r
      match __t_4 with
      | .SBin _ _ _ k =>
        Aeneas.Std.Result.ok k
      | _ =>
        Aeneas.Std.Result.ok (-1)#i32

/-- `fn:qbe_tv::vg_canon_bin_inst` -/
def vg_canon_bin_inst (vg : qbe_tv.ValGraph) (cls : qbe_tv.Cls) (op : qbe_tv.BinOp) (a : Aeneas.Std.I32) (b : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph) := do
  let __t ← qbe_tv.vg_valid vg a
  let __t_2 ← do
    if (!__t) then
      Aeneas.Std.Result.ok Bool.true
    else
      let __t_1 ← qbe_tv.vg_valid vg b
      Aeneas.Std.Result.ok (!__t_1)
  if __t_2 then
    Aeneas.Std.Result.ok ((-1)#i32, vg)
  else
    let __t_4 ← do
      if (op == qbe_tv.BinOp.And) then
        let __t_3 ← qbe_tv.vg_cls vg a
        Aeneas.Std.Result.ok (__t_3 == cls)
      else
        Aeneas.Std.Result.ok Bool.false
    let __s : (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph) qbe_tv.ValGraph) ← do
      if __t_4 then
        let __t_5 ← qbe_tv.vg_const vg b
        match __t_5 with
        | .some y =>
          let __t_6 ← qbe_tv.mask_ext_op cls y
          match __t_6 with
          | .some e =>
            let (lo, vg1) ← qbe_tv.vg_use vg qbe_tv.Cls.W a
            let (__t_10, vg2) ← qbe_tv.vg_canon_un vg1 cls e lo
            Aeneas.Std.Result.ok (.inl (__t_10, vg2))
          | .none =>
            Aeneas.Std.Result.ok (.inr vg)
        | .none =>
          Aeneas.Std.Result.ok (.inr vg)
      else
        Aeneas.Std.Result.ok (.inr vg)
    match __s with
    | .inl __r => Aeneas.Std.Result.ok __r
    | .inr vg3 =>
      let __s1 : (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph) qbe_tv.ValGraph) ← do
        if (((op == qbe_tv.BinOp.Or) || (op == qbe_tv.BinOp.Xor)) || (op == qbe_tv.BinOp.Add)) then
          let k1 ← qbe_tv.rot_count vg3 cls a b
          let k ← do
            if k1 >= 0#i32 then
              Aeneas.Std.Result.ok k1
            else
              let __t_12 ← qbe_tv.rot_count vg3 cls b a
              Aeneas.Std.Result.ok __t_12
          if k >= 0#i32 then
            let __t_14 := vg3.nodes
            let __t_15 ← Pion.Array.get __t_14 (if k1 >= 0#i32 then a else b)
            let x_1 ← do
              match __t_15 with
              | .SBin _ _ x _ =>
                Aeneas.Std.Result.ok x
              | _ =>
                Aeneas.Std.Result.ok (-1)#i32
            let (__t_18, vg4) ← qbe_tv.vg_canon_bin vg3 cls qbe_tv.BinOp.Ror x_1 k
            Aeneas.Std.Result.ok (.inl (__t_18, vg4))
          else
            Aeneas.Std.Result.ok (.inr vg3)
        else
          Aeneas.Std.Result.ok (.inr vg3)
      match __s1 with
      | .inl __r1 => Aeneas.Std.Result.ok __r1
      | .inr vg5 =>
        let (__t_20, vg6) ← qbe_tv.vg_canon_bin vg5 cls op a b
        Aeneas.Std.Result.ok (__t_20, vg6)

/-- `fn:qbe_tv::vg_canon_sel` -/
def vg_canon_sel (vg : qbe_tv.ValGraph) (cls : qbe_tv.Cls) (c : Aeneas.Std.I32) (t : Aeneas.Std.I32) (e : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph) := do
  let __t ← qbe_tv.vg_valid vg c
  let __t_2 ← do
    if (!__t) then
      Aeneas.Std.Result.ok Bool.true
    else
      let __t_1 ← qbe_tv.vg_valid vg t
      Aeneas.Std.Result.ok (!__t_1)
  let __t_4 ← do
    if __t_2 then
      Aeneas.Std.Result.ok Bool.true
    else
      let __t_3 ← qbe_tv.vg_valid vg e
      Aeneas.Std.Result.ok (!__t_3)
  if __t_4 then
    Aeneas.Std.Result.ok ((-1)#i32, vg)
  else
    if t = e then
      Aeneas.Std.Result.ok (t, vg)
    else
      let __t_5 ← qbe_tv.vg_const vg c
      match __t_5 with
      | .some x =>
        let __t_6 ← qbe_tv.mask_cls qbe_tv.Cls.W x
        Aeneas.Std.Result.ok ((if __t_6 ≠ 0#u64 then t else e), vg)
      | .none =>
        let (z, vg1) ← qbe_tv.vg_konst vg qbe_tv.Cls.W 0#u64
        let (nz, vg2) ← qbe_tv.vg_canon_bin vg1 qbe_tv.Cls.W (qbe_tv.BinOp.CNe qbe_tv.Cls.W) c z
        let (m, vg3) ← qbe_tv.vg_use vg2 cls nz
        let (d, vg4) ← qbe_tv.vg_canon_bin vg3 cls qbe_tv.BinOp.Sub t e
        let (p, vg5) ← qbe_tv.vg_canon_bin vg4 cls qbe_tv.BinOp.Mul d m
        let (__t_18, vg6) ← qbe_tv.vg_canon_bin vg5 cls qbe_tv.BinOp.Add e p
        Aeneas.Std.Result.ok (__t_18, vg6)

/-- `fn:qbe_tv::is_trapping_binop` -/
def is_trapping_binop (op : qbe_tv.BinOp) :
    Aeneas.Std.Result Bool := do
  match op with
  | .Div =>
    Aeneas.Std.Result.ok Bool.true
  | .UDiv =>
    Aeneas.Std.Result.ok Bool.true
  | .Rem =>
    Aeneas.Std.Result.ok Bool.true
  | .URem =>
    Aeneas.Std.Result.ok Bool.true
  | _ =>
    Aeneas.Std.Result.ok Bool.false

/-- `fn:qbe_tv::unop_arg_cls` -/
def unop_arg_cls (op : qbe_tv.UnOp) (cls : qbe_tv.Cls) :
    Aeneas.Std.Result qbe_tv.Cls := do
  match op with
  | .Copy =>
    Aeneas.Std.Result.ok cls
  | .Neg =>
    Aeneas.Std.Result.ok cls
  | .Ctz =>
    Aeneas.Std.Result.ok cls
  | .Clz =>
    Aeneas.Std.Result.ok cls
  | .Bswap =>
    Aeneas.Std.Result.ok cls
  | _ =>
    Aeneas.Std.Result.ok qbe_tv.Cls.W

/-- `fn:qbe_tv::load_facts_cap` -/
def load_facts_cap :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  Aeneas.Std.Result.ok 4096#i32

/-- `fn:qbe_tv::cls_bytes` -/
def cls_bytes (c : qbe_tv.Cls) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  match c with
  | .W =>
    Aeneas.Std.Result.ok 4#i32
  | .L =>
    Aeneas.Std.Result.ok 8#i32

/-- `fn:qbe_tv::width_bytes` -/
def width_bytes (w : qbe_tv.MemWidth) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  match w with
  | .B1 =>
    Aeneas.Std.Result.ok 1#i32
  | .B2 =>
    Aeneas.Std.Result.ok 2#i32
  | .B4 =>
    Aeneas.Std.Result.ok 4#i32
  | .B8 =>
    Aeneas.Std.Result.ok 8#i32

/-- `fn:qbe_tv::store_read_cls` -/
def store_read_cls (w : qbe_tv.MemWidth) :
    Aeneas.Std.Result qbe_tv.Cls := do
  match w with
  | .B8 =>
    Aeneas.Std.Result.ok qbe_tv.Cls.L
  | _ =>
    Aeneas.Std.Result.ok qbe_tv.Cls.W

/-- `fn:qbe_tv::sb_mentions` -/
def sb_mentions (b : qbe_tv.SByte) (d : Aeneas.Std.I32) :
    Aeneas.Std.Result Bool := do
  match b with
  | .B t _ =>
    Aeneas.Std.Result.ok (t == d)
  | .S t_1 _ =>
    Aeneas.Std.Result.ok (t_1 == d)
  | _ =>
    Aeneas.Std.Result.ok Bool.false

/-- `fn:qbe_tv::sb_same` -/
def sb_same (a : qbe_tv.SByte) (b : qbe_tv.SByte) :
    Aeneas.Std.Result Bool := do
  match a with
  | .K x =>
    match b with
    | .K y =>
      Aeneas.Std.Result.ok ((Pion.U64.band x 255#u64) == (Pion.U64.band y 255#u64))
    | _ =>
      Aeneas.Std.Result.ok Bool.false
  | .B t j =>
    match b with
    | .B t2 j2 =>
      Aeneas.Std.Result.ok ((t == t2) && (j == j2))
    | _ =>
      Aeneas.Std.Result.ok Bool.false
  | .S t_1 j_1 =>
    match b with
    | .S t2_1 j2_1 =>
      Aeneas.Std.Result.ok ((t_1 == t2_1) && (j_1 == j2_1))
    | _ =>
      Aeneas.Std.Result.ok Bool.false
  | .U =>
    Aeneas.Std.Result.ok Bool.false

/-- `fn:qbe_tv::sb_fill` -/
def sb_fill (b : qbe_tv.SByte) :
    Aeneas.Std.Result qbe_tv.SByte := do
  match b with
  | .K x =>
    Aeneas.Std.Result.ok (if (Pion.U64.band x 128#u64) ≠ 0#u64 then (qbe_tv.SByte.K 255#u64) else (qbe_tv.SByte.K 0#u64))
  | .B t j =>
    Aeneas.Std.Result.ok (qbe_tv.SByte.S t j)
  | .S t_1 j_1 =>
    Aeneas.Std.Result.ok (qbe_tv.SByte.S t_1 j_1)
  | .U =>
    Aeneas.Std.Result.ok qbe_tv.SByte.U

/-- `fn:qbe_tv::sb_and` -/
def sb_and (a : qbe_tv.SByte) (b : qbe_tv.SByte) :
    Aeneas.Std.Result qbe_tv.SByte := do
  match a with
  | .K x =>
    let xa := (Pion.U64.band x 255#u64)
    if xa = 0#u64 then
      Aeneas.Std.Result.ok (qbe_tv.SByte.K 0#u64)
    else
      match b with
      | .K y =>
        Aeneas.Std.Result.ok (qbe_tv.SByte.K (Pion.U64.band (Pion.U64.band xa y) 255#u64))
      | _ =>
        Aeneas.Std.Result.ok (if xa = 255#u64 then b else qbe_tv.SByte.U)
  | _ =>
    match b with
    | .K y_1 =>
      let yb := (Pion.U64.band y_1 255#u64)
      Aeneas.Std.Result.ok (if yb = 0#u64 then (qbe_tv.SByte.K 0#u64) else (if yb = 255#u64 then a else qbe_tv.SByte.U))
    | _ =>
      Aeneas.Std.Result.ok qbe_tv.SByte.U

/-- `fn:qbe_tv::sb_or` -/
def sb_or (a : qbe_tv.SByte) (b : qbe_tv.SByte) :
    Aeneas.Std.Result qbe_tv.SByte := do
  match a with
  | .K x =>
    let xa := (Pion.U64.band x 255#u64)
    match b with
    | .K y =>
      Aeneas.Std.Result.ok (qbe_tv.SByte.K (Pion.U64.bor xa (Pion.U64.band y 255#u64)))
    | _ =>
      Aeneas.Std.Result.ok (if xa = 0#u64 then b else qbe_tv.SByte.U)
  | _ =>
    match b with
    | .K y_1 =>
      Aeneas.Std.Result.ok (if (Pion.U64.band y_1 255#u64) = 0#u64 then a else qbe_tv.SByte.U)
    | _ =>
      Aeneas.Std.Result.ok qbe_tv.SByte.U

/-- `fn:qbe_tv::is_src` -/
def is_src (k : Aeneas.Std.I32) (t : Aeneas.Std.I32) :
    Aeneas.Std.Result Bool := do
  Aeneas.Std.Result.ok ((Decidable.decide (t >= 0#i32)) && (Decidable.decide (t < k)))

def find_fr_loop0.body (__t : Aeneas.Std.I32) (fs : (Pion.Array qbe_tv.LFact)) (t : Aeneas.Std.I32) (j : Aeneas.Std.I32) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum qbe_tv.SByte Aeneas.Std.I32)) := do
  if __i < __t then
    let f ← Pion.Array.get fs __i
    let __s : (Sum qbe_tv.SByte Unit) ← do
      match f with
      | .Fr t2 j2 b =>
        if ((t2 == t) && (j2 == j)) then
          Aeneas.Std.Result.ok (.inl b)
        else
          Aeneas.Std.Result.ok (.inr ())
      | _ =>
        Aeneas.Std.Result.ok (.inr ())
    match __s with
    | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
    | .inr () =>
      let __i1 := (Pion.I32.add __i 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont __i1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr __i))

def find_fr_loop0 (__t : Aeneas.Std.I32) (fs : (Pion.Array qbe_tv.LFact)) (t : Aeneas.Std.I32) (j : Aeneas.Std.I32) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum qbe_tv.SByte Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun __i => qbe_tv.find_fr_loop0.body __t fs t j __i) __i

/-- `fn:qbe_tv::find_fr` -/
def find_fr (fs : (Pion.Array qbe_tv.LFact)) (t : Aeneas.Std.I32) (j : Aeneas.Std.I32) :
    Aeneas.Std.Result qbe_tv.SByte := do
  let __i := 0#i32
  let __t ← Pion.Array.length fs
  let __s ← qbe_tv.find_fr_loop0 __t fs t j __i
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr __i1 =>
    Aeneas.Std.Result.ok qbe_tv.SByte.U

def find_mem_loop0.body (__t : Aeneas.Std.I32) (fs : (Pion.Array qbe_tv.LFact)) (kind : Aeneas.Std.I32) (id : Aeneas.Std.I32) (off : Aeneas.Std.U64) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum qbe_tv.SByte Aeneas.Std.I32)) := do
  if __i < __t then
    let f ← Pion.Array.get fs __i
    let __s : (Sum qbe_tv.SByte Unit) ← do
      match f with
      | .Mem k2 i2 o2 b =>
        if (((k2 == kind) && (i2 == id)) && (o2 == off)) then
          Aeneas.Std.Result.ok (.inl b)
        else
          Aeneas.Std.Result.ok (.inr ())
      | _ =>
        Aeneas.Std.Result.ok (.inr ())
    match __s with
    | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
    | .inr () =>
      let __i1 := (Pion.I32.add __i 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont __i1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr __i))

def find_mem_loop0 (__t : Aeneas.Std.I32) (fs : (Pion.Array qbe_tv.LFact)) (kind : Aeneas.Std.I32) (id : Aeneas.Std.I32) (off : Aeneas.Std.U64) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum qbe_tv.SByte Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun __i => qbe_tv.find_mem_loop0.body __t fs kind id off __i) __i

/-- `fn:qbe_tv::find_mem` -/
def find_mem (fs : (Pion.Array qbe_tv.LFact)) (kind : Aeneas.Std.I32) (id : Aeneas.Std.I32) (off : Aeneas.Std.U64) :
    Aeneas.Std.Result qbe_tv.SByte := do
  let __i := 0#i32
  let __t ← Pion.Array.length fs
  let __s ← qbe_tv.find_mem_loop0 __t fs kind id off __i
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr __i1 =>
    Aeneas.Std.Result.ok qbe_tv.SByte.U

def resolve_loop0.body (__t_1 : Aeneas.Std.I32) (fs : (Pion.Array qbe_tv.LFact)) (t : Aeneas.Std.I32) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum qbe_tv.LKey Aeneas.Std.I32)) := do
  if __i < __t_1 then
    let f ← Pion.Array.get fs __i
    let __s : (Sum qbe_tv.LKey Unit) ← do
      match f with
      | .Adr t2 kind id off =>
        if t2 = t then
          Aeneas.Std.Result.ok (.inl (qbe_tv.LKey.mk kind id off))
        else
          Aeneas.Std.Result.ok (.inr ())
      | _ =>
        Aeneas.Std.Result.ok (.inr ())
    match __s with
    | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
    | .inr () =>
      let __i1 := (Pion.I32.add __i 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont __i1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr __i))

def resolve_loop0 (__t_1 : Aeneas.Std.I32) (fs : (Pion.Array qbe_tv.LFact)) (t : Aeneas.Std.I32) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum qbe_tv.LKey Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun __i => qbe_tv.resolve_loop0.body __t_1 fs t __i) __i

/-- `fn:qbe_tv::resolve` -/
def resolve (fs : (Pion.Array qbe_tv.LFact)) (a : qbe_tv.Atom) :
    Aeneas.Std.Result qbe_tv.LKey := do
  match a with
  | .Temp t =>
    let __i := 0#i32
    let __t_1 ← Pion.Array.length fs
    let __s ← qbe_tv.resolve_loop0 __t_1 fs t __i
    match __s with
    | .inl __r => Aeneas.Std.Result.ok __r
    | .inr __i1 =>
      Aeneas.Std.Result.ok (qbe_tv.LKey.mk 0#i32 t 0#u64)
  | .Sym s off_1 =>
    Aeneas.Std.Result.ok (qbe_tv.LKey.mk 1#i32 s off_1)
  | .Const c =>
    Aeneas.Std.Result.ok (qbe_tv.LKey.mk 2#i32 0#i32 c)

/-- `fn:qbe_tv::atom_byte` -/
def atom_byte (k : Aeneas.Std.I32) (fs : (Pion.Array qbe_tv.LFact)) (c : qbe_tv.Cls) (a : qbe_tv.Atom) (j : Aeneas.Std.I32) :
    Aeneas.Std.Result qbe_tv.SByte := do
  let __t_1 ← do
    if j < 0#i32 then
      Aeneas.Std.Result.ok Bool.true
    else
      let __t ← qbe_tv.cls_bytes c
      Aeneas.Std.Result.ok (Decidable.decide (j >= __t))
  if __t_1 then
    Aeneas.Std.Result.ok (qbe_tv.SByte.K 0#u64)
  else
    match a with
    | .Temp t =>
      let __t_3 ← qbe_tv.is_src k t
      if __t_3 then
        Aeneas.Std.Result.ok (qbe_tv.SByte.B t j)
      else
        let __t_4 ← qbe_tv.find_fr fs t j
        Aeneas.Std.Result.ok __t_4
    | .Const x =>
      let __t_6 ← Pion.U64.shr_i32 x (Pion.I32.mul 8#i32 j)
      Aeneas.Std.Result.ok (qbe_tv.SByte.K (Pion.U64.band __t_6 255#u64))
    | .Sym _ _ =>
      Aeneas.Std.Result.ok qbe_tv.SByte.U

/-- `fn:qbe_tv::un_byte` -/
def un_byte (k : Aeneas.Std.I32) (fs : (Pion.Array qbe_tv.LFact)) (c : qbe_tv.Cls) (op : qbe_tv.UnOp) (a : qbe_tv.Atom) (j : Aeneas.Std.I32) :
    Aeneas.Std.Result qbe_tv.SByte := do
  match op with
  | .Copy =>
    let __t_1 ← qbe_tv.atom_byte k fs c a j
    Aeneas.Std.Result.ok __t_1
  | .ExtUB =>
    if j < 1#i32 then
      let __t_2 ← qbe_tv.atom_byte k fs qbe_tv.Cls.W a j
      Aeneas.Std.Result.ok __t_2
    else
      Aeneas.Std.Result.ok (qbe_tv.SByte.K 0#u64)
  | .ExtUH =>
    if j < 2#i32 then
      let __t_4 ← qbe_tv.atom_byte k fs qbe_tv.Cls.W a j
      Aeneas.Std.Result.ok __t_4
    else
      Aeneas.Std.Result.ok (qbe_tv.SByte.K 0#u64)
  | .ExtUW =>
    if j < 4#i32 then
      let __t_6 ← qbe_tv.atom_byte k fs qbe_tv.Cls.W a j
      Aeneas.Std.Result.ok __t_6
    else
      Aeneas.Std.Result.ok (qbe_tv.SByte.K 0#u64)
  | .ExtSB =>
    if j < 1#i32 then
      let __t_8 ← qbe_tv.atom_byte k fs qbe_tv.Cls.W a j
      Aeneas.Std.Result.ok __t_8
    else
      let __t_9 ← qbe_tv.atom_byte k fs qbe_tv.Cls.W a 0#i32
      let __t_10 ← qbe_tv.sb_fill __t_9
      Aeneas.Std.Result.ok __t_10
  | .ExtSH =>
    if j < 2#i32 then
      let __t_12 ← qbe_tv.atom_byte k fs qbe_tv.Cls.W a j
      Aeneas.Std.Result.ok __t_12
    else
      let __t_13 ← qbe_tv.atom_byte k fs qbe_tv.Cls.W a 1#i32
      let __t_14 ← qbe_tv.sb_fill __t_13
      Aeneas.Std.Result.ok __t_14
  | .ExtSW =>
    if j < 4#i32 then
      let __t_16 ← qbe_tv.atom_byte k fs qbe_tv.Cls.W a j
      Aeneas.Std.Result.ok __t_16
    else
      let __t_17 ← qbe_tv.atom_byte k fs qbe_tv.Cls.W a 3#i32
      let __t_18 ← qbe_tv.sb_fill __t_17
      Aeneas.Std.Result.ok __t_18
  | _ =>
    Aeneas.Std.Result.ok qbe_tv.SByte.U

/-- `fn:qbe_tv::bin_byte` -/
def bin_byte (k : Aeneas.Std.I32) (fs : (Pion.Array qbe_tv.LFact)) (c : qbe_tv.Cls) (op : qbe_tv.BinOp) (a : qbe_tv.Atom) (b : qbe_tv.Atom) (j : Aeneas.Std.I32) :
    Aeneas.Std.Result qbe_tv.SByte := do
  match op with
  | .And =>
    let __t_1 ← qbe_tv.atom_byte k fs c a j
    let __t_2 ← qbe_tv.atom_byte k fs c b j
    let __t_3 ← qbe_tv.sb_and __t_1 __t_2
    Aeneas.Std.Result.ok __t_3
  | .Or =>
    let __t_4 ← qbe_tv.atom_byte k fs c a j
    let __t_5 ← qbe_tv.atom_byte k fs c b j
    let __t_6 ← qbe_tv.sb_or __t_4 __t_5
    Aeneas.Std.Result.ok __t_6
  | .Shr =>
    match b with
    | .Const n =>
      let s ← qbe_tv.shift_amount c n
      let __t_9 ← Pion.I32.rem s 8#i32
      if __t_9 ≠ 0#i32 then
        Aeneas.Std.Result.ok qbe_tv.SByte.U
      else
        let __t_10 ← Pion.I32.div s 8#i32
        let __t_11 ← qbe_tv.atom_byte k fs c a (Pion.I32.add j __t_10)
        Aeneas.Std.Result.ok __t_11
    | _ =>
      Aeneas.Std.Result.ok qbe_tv.SByte.U
  | .Shl =>
    match b with
    | .Const n_1 =>
      let s_1 ← qbe_tv.shift_amount c n_1
      let __t_15 ← Pion.I32.rem s_1 8#i32
      if __t_15 ≠ 0#i32 then
        Aeneas.Std.Result.ok qbe_tv.SByte.U
      else
        let __t_16 ← Pion.I32.div s_1 8#i32
        let __t_17 ← qbe_tv.atom_byte k fs c a (Pion.I32.sub j __t_16)
        Aeneas.Std.Result.ok __t_17
    | _ =>
      Aeneas.Std.Result.ok qbe_tv.SByte.U
  | _ =>
    Aeneas.Std.Result.ok qbe_tv.SByte.U

/-- `fn:qbe_tv::inst_byte` -/
def inst_byte (k : Aeneas.Std.I32) (fs : (Pion.Array qbe_tv.LFact)) (inst : qbe_tv.Inst) (j : Aeneas.Std.I32) :
    Aeneas.Std.Result qbe_tv.SByte := do
  match inst with
  | .Un _ c op a =>
    let __t_1 ← qbe_tv.cls_bytes c
    if j >= __t_1 then
      Aeneas.Std.Result.ok (qbe_tv.SByte.K 0#u64)
    else
      let __t_2 ← qbe_tv.un_byte k fs c op a j
      Aeneas.Std.Result.ok __t_2
  | .Bin _ c_1 op_1 a_1 b =>
    let __t_4 ← qbe_tv.cls_bytes c_1
    if j >= __t_4 then
      Aeneas.Std.Result.ok (qbe_tv.SByte.K 0#u64)
    else
      let __t_5 ← qbe_tv.bin_byte k fs c_1 op_1 a_1 b j
      Aeneas.Std.Result.ok __t_5
  | _ =>
    Aeneas.Std.Result.ok qbe_tv.SByte.U

/-- `fn:qbe_tv::load_byte` -/
def load_byte (fs : (Pion.Array qbe_tv.LFact)) (c : qbe_tv.Cls) (w : qbe_tv.MemWidth) (sg : Bool) (key : qbe_tv.LKey) (j : Aeneas.Std.I32) :
    Aeneas.Std.Result qbe_tv.SByte := do
  let n ← qbe_tv.width_bytes w
  let __t_1 ← qbe_tv.cls_bytes c
  if j >= __t_1 then
    Aeneas.Std.Result.ok (qbe_tv.SByte.K 0#u64)
  else
    if j < n then
      let __t_2 ← qbe_tv.find_mem fs key.kind key.id (Pion.U64.add key.off (Pion.I64.to_uint64 (Pion.I32.to_int64 j)))
      Aeneas.Std.Result.ok __t_2
    else
      if (!sg) then
        Aeneas.Std.Result.ok (qbe_tv.SByte.K 0#u64)
      else
        let __t_3 ← qbe_tv.find_mem fs key.kind key.id (Pion.U64.add key.off (Pion.I64.to_uint64 (Pion.I32.to_int64 (Pion.I32.sub n 1#i32))))
        let __t_4 ← qbe_tv.sb_fill __t_3
        Aeneas.Std.Result.ok __t_4

/-- `fn:qbe_tv::pure_def` -/
def pure_def (inst : qbe_tv.Inst) (d : Aeneas.Std.I32) :
    Aeneas.Std.Result Bool := do
  match inst with
  | .Un t _ _ _ =>
    Aeneas.Std.Result.ok (t == d)
  | .Bin t_1 _ op _ _ =>
    if t_1 = d then
      let __t_1 ← qbe_tv.is_trapping_binop op
      Aeneas.Std.Result.ok (!__t_1)
    else
      Aeneas.Std.Result.ok Bool.false
  | _ =>
    Aeneas.Std.Result.ok Bool.false

/-- `fn:qbe_tv::pure_dst` -/
def pure_dst (inst : qbe_tv.Inst) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  match inst with
  | .Un t _ _ _ =>
    Aeneas.Std.Result.ok t
  | .Bin t_1 _ op _ _ =>
    let __t_1 ← qbe_tv.is_trapping_binop op
    Aeneas.Std.Result.ok (if __t_1 then (-1)#i32 else t_1)
  | _ =>
    Aeneas.Std.Result.ok (-1)#i32

/-- `fn:qbe_tv::keep_fact` -/
def keep_fact (f : qbe_tv.LFact) (mode : Aeneas.Std.I32) (d : Aeneas.Std.I32) (key : qbe_tv.LKey) (n : Aeneas.Std.U64) :
    Aeneas.Std.Result Bool := do
  match f with
  | .Mem kind id off b =>
    if mode = 0#i32 then
      if (!((kind == 0#i32) && (id == d))) then
        let __t_1 ← qbe_tv.sb_mentions b d
        Aeneas.Std.Result.ok (!__t_1)
      else
        Aeneas.Std.Result.ok Bool.false
    else
      Aeneas.Std.Result.ok (if mode = 1#i32 then (((kind == key.kind) && (id == key.id)) && (Decidable.decide ((Pion.U64.sub off key.off) >= n))) else (if mode = 2#i32 then Bool.false else (if mode = 5#i32 then (!(((kind == key.kind) && (id == key.id)) && (Decidable.decide ((Pion.U64.sub off key.off) < n)))) else Bool.true)))
  | .Adr t kind_1 id_1 _ =>
    Aeneas.Std.Result.ok (if mode = 0#i32 then ((t != d) && (!((kind_1 == 0#i32) && (id_1 == d)))) else Bool.true)
  | .Fr t_1 _ b_1 =>
    if mode = 0#i32 then
      if t_1 ≠ d then
        let __t_4 ← qbe_tv.sb_mentions b_1 d
        Aeneas.Std.Result.ok (!__t_4)
      else
        Aeneas.Std.Result.ok Bool.false
    else
      Aeneas.Std.Result.ok (if mode = 3#i32 then (t_1 != d) else (if mode = 4#i32 then Bool.false else Bool.true))

def filter_facts_loop0.body (__t : Aeneas.Std.I32) (fs : (Pion.Array qbe_tv.LFact)) (mode : Aeneas.Std.I32) (d : Aeneas.Std.I32) (key : qbe_tv.LKey) (n : Aeneas.Std.U64) (__i : Aeneas.Std.I32) (out : (Pion.Array qbe_tv.LFact)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array qbe_tv.LFact)) (Aeneas.Std.I32 × (Pion.Array qbe_tv.LFact))) := do
  if __i < __t then
    let f ← Pion.Array.get fs __i
    let __t_1 ← qbe_tv.keep_fact f mode d key n
    let out1 ← do
      if __t_1 then
        let out2 := (Pion.Array.push out f)
        Aeneas.Std.Result.ok out2
      else
        Aeneas.Std.Result.ok out
    let __i1 := (Pion.I32.add __i 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i1, out1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (__i, out))

def filter_facts_loop0 (__t : Aeneas.Std.I32) (fs : (Pion.Array qbe_tv.LFact)) (mode : Aeneas.Std.I32) (d : Aeneas.Std.I32) (key : qbe_tv.LKey) (n : Aeneas.Std.U64) (__i : Aeneas.Std.I32) (out : (Pion.Array qbe_tv.LFact)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array qbe_tv.LFact)) :=
  Aeneas.Std.loop (fun (__i, out) => qbe_tv.filter_facts_loop0.body __t fs mode d key n __i out) (__i, out)

/-- `fn:qbe_tv::filter_facts` -/
def filter_facts (fs : (Pion.Array qbe_tv.LFact)) (mode : Aeneas.Std.I32) (d : Aeneas.Std.I32) (key : qbe_tv.LKey) (n : Aeneas.Std.U64) :
    Aeneas.Std.Result (Pion.Array qbe_tv.LFact) := do
  let out := (Pion.Array.ofList [] : (Pion.Array qbe_tv.LFact))
  let __i := 0#i32
  let __t ← Pion.Array.length fs
  let (__i1, out1) ← qbe_tv.filter_facts_loop0 __t fs mode d key n __i out
  Aeneas.Std.Result.ok out1

/-- `fn:qbe_tv::no_key` -/
def no_key :
    Aeneas.Std.Result qbe_tv.LKey := do
  Aeneas.Std.Result.ok (qbe_tv.LKey.mk 2#i32 0#i32 0#u64)

/-- `fn:qbe_tv::add_fact` -/
def add_fact (fs : (Pion.Array qbe_tv.LFact)) (f : qbe_tv.LFact) :
    Aeneas.Std.Result (Pion.Array qbe_tv.LFact) := do
  let __t ← Pion.Array.length fs
  let __t_1 ← qbe_tv.load_facts_cap
  if __t < __t_1 then
    let fs1 := (Pion.Array.push fs f)
    Aeneas.Std.Result.ok fs1
  else
    Aeneas.Std.Result.ok fs

/-- `fn:qbe_tv::src_atom_byte` -/
def src_atom_byte (c : qbe_tv.Cls) (a : qbe_tv.Atom) (j : Aeneas.Std.I32) :
    Aeneas.Std.Result qbe_tv.SByte := do
  let __t_1 ← do
    if j < 0#i32 then
      Aeneas.Std.Result.ok Bool.true
    else
      let __t ← qbe_tv.cls_bytes c
      Aeneas.Std.Result.ok (Decidable.decide (j >= __t))
  if __t_1 then
    Aeneas.Std.Result.ok (qbe_tv.SByte.K 0#u64)
  else
    match a with
    | .Temp t =>
      Aeneas.Std.Result.ok (qbe_tv.SByte.B t j)
    | .Const x =>
      let __t_3 ← Pion.U64.shr_i32 x (Pion.I32.mul 8#i32 j)
      Aeneas.Std.Result.ok (qbe_tv.SByte.K (Pion.U64.band __t_3 255#u64))
    | .Sym _ _ =>
      Aeneas.Std.Result.ok qbe_tv.SByte.U

def add_mem_atom_loop0.body (n : Aeneas.Std.I32) (c : qbe_tv.Cls) (v : qbe_tv.Atom) (key : qbe_tv.LKey) (j : Aeneas.Std.I32) (fs : (Pion.Array qbe_tv.LFact)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array qbe_tv.LFact)) (Aeneas.Std.I32 × (Pion.Array qbe_tv.LFact))) := do
  if j < n then
    let __t ← qbe_tv.src_atom_byte c v j
    let fs1 ← qbe_tv.add_fact fs (qbe_tv.LFact.Mem key.kind key.id (Pion.U64.add key.off (Pion.I64.to_uint64 (Pion.I32.to_int64 j))) __t)
    let j1 := (Pion.I32.add j 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (j1, fs1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (j, fs))

def add_mem_atom_loop0 (n : Aeneas.Std.I32) (c : qbe_tv.Cls) (v : qbe_tv.Atom) (key : qbe_tv.LKey) (j : Aeneas.Std.I32) (fs : (Pion.Array qbe_tv.LFact)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array qbe_tv.LFact)) :=
  Aeneas.Std.loop (fun (j, fs) => qbe_tv.add_mem_atom_loop0.body n c v key j fs) (j, fs)

/-- `fn:qbe_tv::add_mem_atom` -/
def add_mem_atom (fs : (Pion.Array qbe_tv.LFact)) (key : qbe_tv.LKey) (n : Aeneas.Std.I32) (c : qbe_tv.Cls) (v : qbe_tv.Atom) :
    Aeneas.Std.Result (Pion.Array qbe_tv.LFact) := do
  let j := 0#i32
  let (j1, fs1) ← qbe_tv.add_mem_atom_loop0 n c v key j fs
  Aeneas.Std.Result.ok fs1

/-- `fn:qbe_tv::step_src` -/
def step_src (k : Aeneas.Std.I32) (fs : (Pion.Array qbe_tv.LFact)) (inst : qbe_tv.Inst) :
    Aeneas.Std.Result (Pion.Array qbe_tv.LFact) := do
  match inst with
  | .Store w v a =>
    let key ← qbe_tv.resolve fs a
    let n ← qbe_tv.width_bytes w
    let out ← qbe_tv.filter_facts fs 1#i32 (-1)#i32 key (Pion.I64.to_uint64 (Pion.I32.to_int64 n))
    let __t_4 ← qbe_tv.store_read_cls w
    let out1 ← qbe_tv.add_mem_atom out key n __t_4 v
    Aeneas.Std.Result.ok out1
  | .Load d c w_1 _ a_1 =>
    let key_1 ← qbe_tv.resolve fs a_1
    let n_1 ← qbe_tv.width_bytes w_1
    let __t_8 ← qbe_tv.no_key
    let killed ← qbe_tv.filter_facts fs 0#i32 d __t_8 0#u64
    let __t_10 ← qbe_tv.cls_bytes c
    if ((Decidable.decide (n_1 > __t_10)) || ((key_1.kind == 0#i32) && (key_1.id == d))) then
      Aeneas.Std.Result.ok killed
    else
      let out_1 ← qbe_tv.filter_facts killed 5#i32 (-1)#i32 key_1 (Pion.I64.to_uint64 (Pion.I32.to_int64 n_1))
      let out_11 ← qbe_tv.add_mem_atom out_1 key_1 n_1 c (qbe_tv.Atom.Temp d)
      Aeneas.Std.Result.ok out_11
  | .Call d_1 _ h _ _ =>
    let __t_13 ← qbe_tv.no_key
    let none_ ← qbe_tv.filter_facts fs 2#i32 (-1)#i32 __t_13 0#u64
    if h then
      let __t_15 ← qbe_tv.no_key
      let __t_16 ← qbe_tv.filter_facts none_ 0#i32 d_1 __t_15 0#u64
      Aeneas.Std.Result.ok __t_16
    else
      Aeneas.Std.Result.ok none_
  | .Alloc d_2 _ _ =>
    let __t_18 ← qbe_tv.no_key
    let __t_19 ← qbe_tv.filter_facts fs 2#i32 (-1)#i32 __t_18 0#u64
    let __t_20 ← qbe_tv.no_key
    let __t_21 ← qbe_tv.filter_facts __t_19 0#i32 d_2 __t_20 0#u64
    Aeneas.Std.Result.ok __t_21
  | .Bin d_3 c_1 op a_2 b =>
    let __t_22 ← qbe_tv.no_key
    let out_2 ← qbe_tv.filter_facts fs 0#i32 d_3 __t_22 0#u64
    if ((c_1 == qbe_tv.Cls.L) && (op == qbe_tv.BinOp.Add)) then
      match b with
      | .Const x =>
        let key_2 ← qbe_tv.resolve fs a_2
        if (!((key_2.kind == 0#i32) && (key_2.id == d_3))) then
          let out_21 ← qbe_tv.add_fact out_2 (qbe_tv.LFact.Adr d_3 key_2.kind key_2.id (Pion.U64.add key_2.off x))
          Aeneas.Std.Result.ok out_21
        else
          Aeneas.Std.Result.ok out_2
      | _ =>
        Aeneas.Std.Result.ok out_2
    else
      Aeneas.Std.Result.ok out_2
  | .Un d_4 c_2 op_1 a_3 =>
    let __t_26 ← qbe_tv.no_key
    let out_3 ← qbe_tv.filter_facts fs 0#i32 d_4 __t_26 0#u64
    if ((c_2 == qbe_tv.Cls.L) && (op_1 == qbe_tv.UnOp.Copy)) then
      let key_3 ← qbe_tv.resolve fs a_3
      if (!((key_3.kind == 0#i32) && (key_3.id == d_4))) then
        let out_31 ← qbe_tv.add_fact out_3 (qbe_tv.LFact.Adr d_4 key_3.kind key_3.id key_3.off)
        Aeneas.Std.Result.ok out_31
      else
        Aeneas.Std.Result.ok out_3
    else
      Aeneas.Std.Result.ok out_3
  | .Par d_5 _ _ =>
    let __t_30 ← qbe_tv.no_key
    let __t_31 ← qbe_tv.filter_facts fs 0#i32 d_5 __t_30 0#u64
    Aeneas.Std.Result.ok __t_31
  | .Sel d_6 _ _ _ _ =>
    let __t_32 ← qbe_tv.no_key
    let __t_33 ← qbe_tv.filter_facts fs 0#i32 d_6 __t_32 0#u64
    Aeneas.Std.Result.ok __t_33

def step_fresh_loop0.body (k : Aeneas.Std.I32) (fs : (Pion.Array qbe_tv.LFact)) (inst : qbe_tv.Inst) (d : Aeneas.Std.I32) (j : Aeneas.Std.I32) (out : (Pion.Array qbe_tv.LFact)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array qbe_tv.LFact)) (Aeneas.Std.I32 × (Pion.Array qbe_tv.LFact))) := do
  if j < 8#i32 then
    let __t_2 ← qbe_tv.inst_byte k fs inst j
    let out1 ← qbe_tv.add_fact out (qbe_tv.LFact.Fr d j __t_2)
    let j1 := (Pion.I32.add j 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (j1, out1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (j, out))

def step_fresh_loop0 (k : Aeneas.Std.I32) (fs : (Pion.Array qbe_tv.LFact)) (inst : qbe_tv.Inst) (d : Aeneas.Std.I32) (j : Aeneas.Std.I32) (out : (Pion.Array qbe_tv.LFact)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array qbe_tv.LFact)) :=
  Aeneas.Std.loop (fun (j, out) => qbe_tv.step_fresh_loop0.body k fs inst d j out) (j, out)

/-- `fn:qbe_tv::step_fresh` -/
def step_fresh (k : Aeneas.Std.I32) (fs : (Pion.Array qbe_tv.LFact)) (inst : qbe_tv.Inst) (d : Aeneas.Std.I32) :
    Aeneas.Std.Result (Pion.Array qbe_tv.LFact) := do
  let __t ← qbe_tv.no_key
  let out ← qbe_tv.filter_facts fs 3#i32 d __t 0#u64
  let j := 0#i32
  let (j1, out1) ← qbe_tv.step_fresh_loop0 k fs inst d j out
  Aeneas.Std.Result.ok out1

def load_replaced_loop0.body (fs : (Pion.Array qbe_tv.LFact)) (c : qbe_tv.Cls) (w : qbe_tv.MemWidth) (sg : Bool) (key : qbe_tv.LKey) (k : Aeneas.Std.I32) (tinst : qbe_tv.Inst) (j : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Bool Aeneas.Std.I32)) := do
  if j < 8#i32 then
    let __t_3 ← qbe_tv.load_byte fs c w sg key j
    let __t_4 ← qbe_tv.inst_byte k fs tinst j
    let __t_5 ← qbe_tv.sb_same __t_3 __t_4
    if (!__t_5) then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl Bool.false))
    else
      let j1 := (Pion.I32.add j 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont j1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr j))

def load_replaced_loop0 (fs : (Pion.Array qbe_tv.LFact)) (c : qbe_tv.Cls) (w : qbe_tv.MemWidth) (sg : Bool) (key : qbe_tv.LKey) (k : Aeneas.Std.I32) (tinst : qbe_tv.Inst) (j : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Bool Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun j => qbe_tv.load_replaced_loop0.body fs c w sg key k tinst j) j

/-- `fn:qbe_tv::load_replaced` -/
def load_replaced (k : Aeneas.Std.I32) (fs : (Pion.Array qbe_tv.LFact)) (sinst : qbe_tv.Inst) (tinst : qbe_tv.Inst) :
    Aeneas.Std.Result Bool := do
  match sinst with
  | .Load d c w sg a =>
    let __t_1 ← qbe_tv.pure_def tinst d
    if (!__t_1) then
      Aeneas.Std.Result.ok Bool.false
    else
      let key ← qbe_tv.resolve fs a
      let j := 0#i32
      let __s ← qbe_tv.load_replaced_loop0 fs c w sg key k tinst j
      match __s with
      | .inl __r => Aeneas.Std.Result.ok __r
      | .inr j1 =>
        Aeneas.Std.Result.ok Bool.true
  | _ =>
    Aeneas.Std.Result.ok Bool.false

def call_args_same_loop0.body (a : (Pion.Array qbe_tv.CallArg)) (b : (Pion.Array qbe_tv.CallArg)) (i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Bool Aeneas.Std.I32)) := do
  let __t_2 ← Pion.Array.length a
  if i < __t_2 then
    let __t_3 ← Pion.Array.get a i
    let __t_4 ← Pion.Array.get b i
    let __t_7 ← do
      if (__t_3.cls != __t_4.cls) then
        Aeneas.Std.Result.ok Bool.true
      else
        let __t_5 ← Pion.Array.get a i
        let __t_6 ← Pion.Array.get b i
        Aeneas.Std.Result.ok (__t_5.arg != __t_6.arg)
    if __t_7 then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl Bool.false))
    else
      let i1 := (Pion.I32.add i 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont i1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr i))

def call_args_same_loop0 (a : (Pion.Array qbe_tv.CallArg)) (b : (Pion.Array qbe_tv.CallArg)) (i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Bool Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun i => qbe_tv.call_args_same_loop0.body a b i) i

/-- `fn:qbe_tv::call_args_same` -/
def call_args_same (a : (Pion.Array qbe_tv.CallArg)) (b : (Pion.Array qbe_tv.CallArg)) :
    Aeneas.Std.Result Bool := do
  let __t ← Pion.Array.length a
  let __t_1 ← Pion.Array.length b
  if __t ≠ __t_1 then
    Aeneas.Std.Result.ok Bool.false
  else
    let i := 0#i32
    let __s ← qbe_tv.call_args_same_loop0 a b i
    match __s with
    | .inl __r => Aeneas.Std.Result.ok __r
    | .inr i1 =>
      Aeneas.Std.Result.ok Bool.true

/-- `fn:qbe_tv::inst_same` -/
def inst_same (a : qbe_tv.Inst) (b : qbe_tv.Inst) :
    Aeneas.Std.Result Bool := do
  match a with
  | .Par d c n =>
    match b with
    | .Par d2 c2 n2 =>
      Aeneas.Std.Result.ok (((d == d2) && (c == c2)) && (n == n2))
    | _ =>
      Aeneas.Std.Result.ok Bool.false
  | .Un d_1 c_1 op x =>
    match b with
    | .Un d2_1 c2_1 op2 x2 =>
      Aeneas.Std.Result.ok ((((d_1 == d2_1) && (c_1 == c2_1)) && (op == op2)) && (x == x2))
    | _ =>
      Aeneas.Std.Result.ok Bool.false
  | .Bin d_2 c_2 op_1 x_1 y =>
    match b with
    | .Bin d2_2 c2_2 op2_1 x2_1 y2 =>
      Aeneas.Std.Result.ok (((((d_2 == d2_2) && (c_2 == c2_2)) && (op_1 == op2_1)) && (x_1 == x2_1)) && (y == y2))
    | _ =>
      Aeneas.Std.Result.ok Bool.false
  | .Load d_3 c_3 w sg x_2 =>
    match b with
    | .Load d2_3 c2_3 w2 sg2 x2_2 =>
      Aeneas.Std.Result.ok (((((d_3 == d2_3) && (c_3 == c2_3)) && (w == w2)) && (sg == sg2)) && (x_2 == x2_2))
    | _ =>
      Aeneas.Std.Result.ok Bool.false
  | .Store w_1 v x_3 =>
    match b with
    | .Store w2_1 v2 x2_3 =>
      Aeneas.Std.Result.ok (((w_1 == w2_1) && (v == v2)) && (x_3 == x2_3))
    | _ =>
      Aeneas.Std.Result.ok Bool.false
  | .Call d_4 c_4 h f args =>
    match b with
    | .Call d2_4 c2_4 h2 f2 args2 =>
      if ((((d_4 == d2_4) && (c_4 == c2_4)) && (h == h2)) && (f == f2)) then
        let __t_7 ← qbe_tv.call_args_same args args2
        Aeneas.Std.Result.ok __t_7
      else
        Aeneas.Std.Result.ok Bool.false
    | _ =>
      Aeneas.Std.Result.ok Bool.false
  | .Alloc d_5 al sz =>
    match b with
    | .Alloc d2_5 al2 sz2 =>
      Aeneas.Std.Result.ok (((d_5 == d2_5) && (al == al2)) && (sz == sz2))
    | _ =>
      Aeneas.Std.Result.ok Bool.false
  | .Sel d_6 c_5 x_4 y_1 z =>
    match b with
    | .Sel d2_6 c2_5 x2_4 y2_1 z2 =>
      Aeneas.Std.Result.ok (((((d_6 == d2_6) && (c_5 == c2_5)) && (x_4 == x2_4)) && (y_1 == y2_1)) && (z == z2))
    | _ =>
      Aeneas.Std.Result.ok Bool.false

/-- `fn:qbe_tv::term_same` -/
def term_same (a : qbe_tv.Term) (b : qbe_tv.Term) :
    Aeneas.Std.Result Bool := do
  match a with
  | .Jmp s =>
    match b with
    | .Jmp s2 =>
      Aeneas.Std.Result.ok (s == s2)
    | _ =>
      Aeneas.Std.Result.ok Bool.false
  | .Jnz x s1 s2_1 =>
    match b with
    | .Jnz x2 t1 t2 =>
      Aeneas.Std.Result.ok (((x == x2) && (s1 == t1)) && (s2_1 == t2))
    | _ =>
      Aeneas.Std.Result.ok Bool.false
  | .Ret h c x_1 =>
    match b with
    | .Ret h2 c2 x2_1 =>
      Aeneas.Std.Result.ok (((h == h2) && (c == c2)) && (x_1 == x2_1))
    | _ =>
      Aeneas.Std.Result.ok Bool.false
  | .Hlt =>
    match b with
    | .Hlt =>
      Aeneas.Std.Result.ok Bool.true
    | _ =>
      Aeneas.Std.Result.ok Bool.false

def phis_same_loop1.body (a : (Pion.Array qbe_tv.Phi)) (i : Aeneas.Std.I32) (b : (Pion.Array qbe_tv.Phi)) (j : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Bool Aeneas.Std.I32)) := do
  let __t_13 ← Pion.Array.get a i
  let __t_14 ← Pion.Array.length __t_13.arms
  if j < __t_14 then
    let __t_15 ← Pion.Array.get a i
    let __t_16 ← Pion.Array.get __t_15.arms j
    let __t_17 ← Pion.Array.get b i
    let __t_18 ← Pion.Array.get __t_17.arms j
    let __t_23 ← do
      if __t_16.pred ≠ __t_18.pred then
        Aeneas.Std.Result.ok Bool.true
      else
        let __t_19 ← Pion.Array.get a i
        let __t_20 ← Pion.Array.get __t_19.arms j
        let __t_21 ← Pion.Array.get b i
        let __t_22 ← Pion.Array.get __t_21.arms j
        Aeneas.Std.Result.ok (__t_20.value != __t_22.value)
    if __t_23 then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl Bool.false))
    else
      let j1 := (Pion.I32.add j 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont j1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr j))

def phis_same_loop1 (a : (Pion.Array qbe_tv.Phi)) (i : Aeneas.Std.I32) (b : (Pion.Array qbe_tv.Phi)) (j : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Bool Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun j => qbe_tv.phis_same_loop1.body a i b j) j

def phis_same_loop0.body (a : (Pion.Array qbe_tv.Phi)) (b : (Pion.Array qbe_tv.Phi)) (i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Bool Aeneas.Std.I32)) := do
  let __t_2 ← Pion.Array.length a
  if i < __t_2 then
    let __t_3 ← Pion.Array.get a i
    let __t_4 ← Pion.Array.get b i
    let __t_7 ← do
      if __t_3.dst ≠ __t_4.dst then
        Aeneas.Std.Result.ok Bool.true
      else
        let __t_5 ← Pion.Array.get a i
        let __t_6 ← Pion.Array.get b i
        Aeneas.Std.Result.ok (__t_5.cls != __t_6.cls)
    let __t_12 ← do
      if __t_7 then
        Aeneas.Std.Result.ok Bool.true
      else
        let __t_8 ← Pion.Array.get a i
        let __t_9 ← Pion.Array.length __t_8.arms
        let __t_10 ← Pion.Array.get b i
        let __t_11 ← Pion.Array.length __t_10.arms
        Aeneas.Std.Result.ok (__t_9 != __t_11)
    if __t_12 then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl Bool.false))
    else
      let j := 0#i32
      let __s ← qbe_tv.phis_same_loop1 a i b j
      match __s with
      | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
      | .inr j1 =>
        let i1 := (Pion.I32.add i 1#i32)
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont i1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr i))

def phis_same_loop0 (a : (Pion.Array qbe_tv.Phi)) (b : (Pion.Array qbe_tv.Phi)) (i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Bool Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun i => qbe_tv.phis_same_loop0.body a b i) i

/-- `fn:qbe_tv::phis_same` -/
def phis_same (a : (Pion.Array qbe_tv.Phi)) (b : (Pion.Array qbe_tv.Phi)) :
    Aeneas.Std.Result Bool := do
  let __t ← Pion.Array.length a
  let __t_1 ← Pion.Array.length b
  if __t ≠ __t_1 then
    Aeneas.Std.Result.ok Bool.false
  else
    let i := 0#i32
    let __s ← qbe_tv.phis_same_loop0 a b i
    match __s with
    | .inl __r => Aeneas.Std.Result.ok __r
    | .inr i1 =>
      Aeneas.Std.Result.ok Bool.true

def walk_block_loop0.body (tn : Aeneas.Std.I32) (sn : Aeneas.Std.I32) (si : (Pion.Array qbe_tv.Inst)) (ti : (Pion.Array qbe_tv.Inst)) (k : Aeneas.Std.I32) (j : Aeneas.Std.I32) (i : Aeneas.Std.I32) (fs : (Pion.Array qbe_tv.LFact)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × Aeneas.Std.I32 × (Pion.Array qbe_tv.LFact)) (Sum (Pion.Res (Pion.Array qbe_tv.LFact) Aeneas.Std.I32) (Aeneas.Std.I32 × Aeneas.Std.I32 × (Pion.Array qbe_tv.LFact)))) := do
  if j < tn then
    let __t_5 ← do
      if i < sn then
        let __t_2 ← Pion.Array.get si i
        let __t_3 ← Pion.Array.get ti j
        let __t_4 ← qbe_tv.inst_same __t_2 __t_3
        Aeneas.Std.Result.ok __t_4
      else
        Aeneas.Std.Result.ok Bool.false
    let __s : (Sum (Pion.Res (Pion.Array qbe_tv.LFact) Aeneas.Std.I32) ((Pion.Array qbe_tv.LFact) × Aeneas.Std.I32)) ← do
      if __t_5 then
        let __t_6 ← Pion.Array.get si i
        let fs1 ← qbe_tv.step_src k fs __t_6
        let i1 := (Pion.I32.add i 1#i32)
        Aeneas.Std.Result.ok (.inr (fs1, i1))
      else
        let __t_11 ← do
          if i < sn then
            let __t_8 ← Pion.Array.get si i
            let __t_9 ← Pion.Array.get ti j
            let __t_10 ← qbe_tv.load_replaced k fs __t_8 __t_9
            Aeneas.Std.Result.ok __t_10
          else
            Aeneas.Std.Result.ok Bool.false
        if __t_11 then
          let __t_12 ← Pion.Array.get si i
          let fs2 ← qbe_tv.step_src k fs __t_12
          let i2 := (Pion.I32.add i 1#i32)
          Aeneas.Std.Result.ok (.inr (fs2, i2))
        else
          let __t_14 ← Pion.Array.get ti j
          let d ← qbe_tv.pure_dst __t_14
          let __t_16 ← qbe_tv.is_src k d
          if (__t_16 || (Decidable.decide (d < 0#i32))) then
            Aeneas.Std.Result.ok (.inl (Pion.Res.Err j : (Pion.Res (Pion.Array qbe_tv.LFact) Aeneas.Std.I32)))
          else
            let __t_17 ← Pion.Array.get ti j
            let fs3 ← qbe_tv.step_fresh k fs __t_17 d
            Aeneas.Std.Result.ok (.inr (fs3, i))
    match __s with
    | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
    | .inr (fs4, i3) =>
      let j1 := (Pion.I32.add j 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (j1, i3, fs4))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (j, i, fs)))

def walk_block_loop0 (tn : Aeneas.Std.I32) (sn : Aeneas.Std.I32) (si : (Pion.Array qbe_tv.Inst)) (ti : (Pion.Array qbe_tv.Inst)) (k : Aeneas.Std.I32) (j : Aeneas.Std.I32) (i : Aeneas.Std.I32) (fs : (Pion.Array qbe_tv.LFact)) :
    Aeneas.Std.Result (Sum (Pion.Res (Pion.Array qbe_tv.LFact) Aeneas.Std.I32) (Aeneas.Std.I32 × Aeneas.Std.I32 × (Pion.Array qbe_tv.LFact))) :=
  Aeneas.Std.loop (fun (j, i, fs) => qbe_tv.walk_block_loop0.body tn sn si ti k j i fs) (j, i, fs)

/-- `fn:qbe_tv::walk_block` -/
def walk_block (k : Aeneas.Std.I32) (fs0 : (Pion.Array qbe_tv.LFact)) (si : (Pion.Array qbe_tv.Inst)) (ti : (Pion.Array qbe_tv.Inst)) :
    Aeneas.Std.Result (Pion.Res (Pion.Array qbe_tv.LFact) Aeneas.Std.I32) := do
  let fs := (Pion.Array.copy fs0)
  let sn ← Pion.Array.length si
  let tn ← Pion.Array.length ti
  let i := 0#i32
  let j := 0#i32
  let __s ← qbe_tv.walk_block_loop0 tn sn si ti k j i fs
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr (j1, i1, fs1) =>
    if i1 ≠ sn then
      Aeneas.Std.Result.ok (Pion.Res.Err tn : (Pion.Res (Pion.Array qbe_tv.LFact) Aeneas.Std.I32))
    else
      Aeneas.Std.Result.ok (Pion.Res.Ok fs1 : (Pion.Res (Pion.Array qbe_tv.LFact) Aeneas.Std.I32))

/-- `fn:qbe_tv::add_pred` -/
def add_pred (up : (Pion.Array Aeneas.Std.I32)) (s : Aeneas.Std.I32) (b : Aeneas.Std.I32) :
    Aeneas.Std.Result (Pion.Array Aeneas.Std.I32) := do
  let __t_1 ← do
    if s >= 0#i32 then
      let __t ← Pion.Array.length up
      Aeneas.Std.Result.ok (Decidable.decide (s < __t))
    else
      Aeneas.Std.Result.ok Bool.false
  if __t_1 then
    let c ← Pion.Array.get up s
    if c = (-1)#i32 then
      let __t_3 := s
      let up1 ← Pion.Array.set up __t_3 b
      Aeneas.Std.Result.ok up1
    else
      if c ≠ b then
        let __t_5 := s
        let up2 ← Pion.Array.set up __t_5 (-2)#i32
        Aeneas.Std.Result.ok up2
      else
        Aeneas.Std.Result.ok up
  else
    Aeneas.Std.Result.ok up

def unique_preds_loop0.body (nb : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (up : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32))) := do
  if b < nb then
    let __t_1 ← Pion.Array.get f.blocks b
    let __t_2 := __t_1.term
    let up1 ← do
      match __t_2 with
      | .Jmp s =>
        let up2 ← qbe_tv.add_pred up s b
        Aeneas.Std.Result.ok up2
      | .Jnz _ s1 s2 =>
        let up3 ← qbe_tv.add_pred up s1 b
        let up4 ← qbe_tv.add_pred up3 s2 b
        Aeneas.Std.Result.ok up4
      | _ =>
        Aeneas.Std.Result.ok up
    let b1 := (Pion.I32.add b 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (b1, up1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (b, up))

def unique_preds_loop0 (nb : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (up : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) :=
  Aeneas.Std.loop (fun (b, up) => qbe_tv.unique_preds_loop0.body nb f b up) (b, up)

/-- `fn:qbe_tv::unique_preds` -/
def unique_preds (f : qbe_tv.Func) :
    Aeneas.Std.Result (Pion.Array Aeneas.Std.I32) := do
  let nb ← Pion.Array.length f.blocks
  let up := (Pion.Array.make nb (-1)#i32 : (Pion.Array Aeneas.Std.I32))
  let b := 0#i32
  let (b1, up1) ← qbe_tv.unique_preds_loop0 nb f b up
  Aeneas.Std.Result.ok up1

def enter_facts_loop0.body (__t_2 : Aeneas.Std.I32) (phis : (Pion.Array qbe_tv.Phi)) (__i : Aeneas.Std.I32) (out : (Pion.Array qbe_tv.LFact)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array qbe_tv.LFact)) (Aeneas.Std.I32 × (Pion.Array qbe_tv.LFact))) := do
  if __i < __t_2 then
    let p ← Pion.Array.get phis __i
    let __t_3 ← qbe_tv.no_key
    let out1 ← qbe_tv.filter_facts out 0#i32 p.dst __t_3 0#u64
    let __i1 := (Pion.I32.add __i 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i1, out1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (__i, out))

def enter_facts_loop0 (__t_2 : Aeneas.Std.I32) (phis : (Pion.Array qbe_tv.Phi)) (__i : Aeneas.Std.I32) (out : (Pion.Array qbe_tv.LFact)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array qbe_tv.LFact)) :=
  Aeneas.Std.loop (fun (__i, out) => qbe_tv.enter_facts_loop0.body __t_2 phis __i out) (__i, out)

/-- `fn:qbe_tv::enter_facts` -/
def enter_facts (fs : (Pion.Array qbe_tv.LFact)) (phis : (Pion.Array qbe_tv.Phi)) :
    Aeneas.Std.Result (Pion.Array qbe_tv.LFact) := do
  let __t ← qbe_tv.no_key
  let out ← qbe_tv.filter_facts fs 4#i32 (-1)#i32 __t 0#u64
  let __i := 0#i32
  let __t_2 ← Pion.Array.length phis
  let (__i1, out1) ← qbe_tv.enter_facts_loop0 __t_2 phis __i out
  Aeneas.Std.Result.ok out1

/-- `fn:qbe_tv::temp_ok` -/
def temp_ok (nt : Aeneas.Std.I32) (t : Aeneas.Std.I32) :
    Aeneas.Std.Result Bool := do
  Aeneas.Std.Result.ok ((Decidable.decide (t >= 0#i32)) && (Decidable.decide (t < nt)))

/-- `fn:qbe_tv::dst_ok` -/
def dst_ok (nt : Aeneas.Std.I32) (inst : qbe_tv.Inst) :
    Aeneas.Std.Result Bool := do
  match inst with
  | .Par d _ _ =>
    let __t_1 ← qbe_tv.temp_ok nt d
    Aeneas.Std.Result.ok __t_1
  | .Un d_1 _ _ _ =>
    let __t_2 ← qbe_tv.temp_ok nt d_1
    Aeneas.Std.Result.ok __t_2
  | .Bin d_2 _ _ _ _ =>
    let __t_3 ← qbe_tv.temp_ok nt d_2
    Aeneas.Std.Result.ok __t_3
  | .Load d_3 _ _ _ _ =>
    let __t_4 ← qbe_tv.temp_ok nt d_3
    Aeneas.Std.Result.ok __t_4
  | .Store _ _ _ =>
    Aeneas.Std.Result.ok Bool.true
  | .Call d_4 _ h _ _ =>
    if (!h) then
      Aeneas.Std.Result.ok Bool.true
    else
      let __t_5 ← qbe_tv.temp_ok nt d_4
      Aeneas.Std.Result.ok __t_5
  | .Alloc d_5 _ _ =>
    let __t_7 ← qbe_tv.temp_ok nt d_5
    Aeneas.Std.Result.ok __t_7
  | .Sel d_6 _ _ _ _ =>
    let __t_8 ← qbe_tv.temp_ok nt d_6
    Aeneas.Std.Result.ok __t_8

def dsts_ok_loop1.body (__t_3 : Aeneas.Std.I32) (__t_2 : (Pion.Array qbe_tv.Inst)) (f : qbe_tv.Func) (__i_1 : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Bool Aeneas.Std.I32)) := do
  if __i_1 < __t_3 then
    let inst ← Pion.Array.get __t_2 __i_1
    let __t_4 ← qbe_tv.dst_ok f.ntemps inst
    if (!__t_4) then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl Bool.false))
    else
      let __i_11 := (Pion.I32.add __i_1 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont __i_11)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr __i_1))

def dsts_ok_loop1 (__t_3 : Aeneas.Std.I32) (__t_2 : (Pion.Array qbe_tv.Inst)) (f : qbe_tv.Func) (__i_1 : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Bool Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun __i_1 => qbe_tv.dsts_ok_loop1.body __t_3 __t_2 f __i_1) __i_1

def dsts_ok_loop0.body (__t_1 : Aeneas.Std.I32) (__t : (Pion.Array qbe_tv.Block)) (f : qbe_tv.Func) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Bool Aeneas.Std.I32)) := do
  if __i < __t_1 then
    let blk ← Pion.Array.get __t __i
    let __t_2 := blk.insts
    let __i_1 := 0#i32
    let __t_3 ← Pion.Array.length __t_2
    let __s ← qbe_tv.dsts_ok_loop1 __t_3 __t_2 f __i_1
    match __s with
    | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
    | .inr __i_11 =>
      let __i1 := (Pion.I32.add __i 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont __i1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr __i))

def dsts_ok_loop0 (__t_1 : Aeneas.Std.I32) (__t : (Pion.Array qbe_tv.Block)) (f : qbe_tv.Func) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Bool Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun __i => qbe_tv.dsts_ok_loop0.body __t_1 __t f __i) __i

/-- `fn:qbe_tv::dsts_ok` -/
def dsts_ok (f : qbe_tv.Func) :
    Aeneas.Std.Result Bool := do
  let __t := f.blocks
  let __i := 0#i32
  let __t_1 ← Pion.Array.length __t
  let __s ← qbe_tv.dsts_ok_loop0 __t_1 __t f __i
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr __i1 =>
    Aeneas.Std.Result.ok Bool.true

/-- `fn:qbe_tv::atom_ok` -/
def atom_ok (nt : Aeneas.Std.I32) (a : qbe_tv.Atom) :
    Aeneas.Std.Result Bool := do
  match a with
  | .Temp t =>
    let __t_1 ← qbe_tv.temp_ok nt t
    Aeneas.Std.Result.ok __t_1
  | _ =>
    Aeneas.Std.Result.ok Bool.true

def inst_atoms_ok_loop0.body (__t_10 : Aeneas.Std.I32) (args : (Pion.Array qbe_tv.CallArg)) (nt : Aeneas.Std.I32) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Bool Aeneas.Std.I32)) := do
  if __i < __t_10 then
    let x ← Pion.Array.get args __i
    let __t_11 ← qbe_tv.atom_ok nt x.arg
    if (!__t_11) then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl Bool.false))
    else
      let __i1 := (Pion.I32.add __i 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont __i1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr __i))

def inst_atoms_ok_loop0 (__t_10 : Aeneas.Std.I32) (args : (Pion.Array qbe_tv.CallArg)) (nt : Aeneas.Std.I32) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Bool Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun __i => qbe_tv.inst_atoms_ok_loop0.body __t_10 args nt __i) __i

/-- `fn:qbe_tv::inst_atoms_ok` -/
def inst_atoms_ok (nt : Aeneas.Std.I32) (inst : qbe_tv.Inst) :
    Aeneas.Std.Result Bool := do
  match inst with
  | .Par _ _ _ =>
    Aeneas.Std.Result.ok Bool.true
  | .Un _ _ _ a =>
    let __t_1 ← qbe_tv.atom_ok nt a
    Aeneas.Std.Result.ok __t_1
  | .Bin _ _ _ a_1 b =>
    let __t_2 ← qbe_tv.atom_ok nt a_1
    if __t_2 then
      let __t_3 ← qbe_tv.atom_ok nt b
      Aeneas.Std.Result.ok __t_3
    else
      Aeneas.Std.Result.ok Bool.false
  | .Load _ _ _ _ a_2 =>
    let __t_5 ← qbe_tv.atom_ok nt a_2
    Aeneas.Std.Result.ok __t_5
  | .Store _ v a_3 =>
    let __t_6 ← qbe_tv.atom_ok nt v
    if __t_6 then
      let __t_7 ← qbe_tv.atom_ok nt a_3
      Aeneas.Std.Result.ok __t_7
    else
      Aeneas.Std.Result.ok Bool.false
  | .Call _ _ _ c args =>
    let __t_9 ← qbe_tv.atom_ok nt c
    if (!__t_9) then
      Aeneas.Std.Result.ok Bool.false
    else
      let __i := 0#i32
      let __t_10 ← Pion.Array.length args
      let __s ← qbe_tv.inst_atoms_ok_loop0 __t_10 args nt __i
      match __s with
      | .inl __r => Aeneas.Std.Result.ok __r
      | .inr __i1 =>
        Aeneas.Std.Result.ok Bool.true
  | .Alloc _ _ _ =>
    Aeneas.Std.Result.ok Bool.true
  | .Sel _ _ c_1 t e =>
    let __t_12 ← qbe_tv.atom_ok nt c_1
    let __t_14 ← do
      if __t_12 then
        let __t_13 ← qbe_tv.atom_ok nt t
        Aeneas.Std.Result.ok __t_13
      else
        Aeneas.Std.Result.ok Bool.false
    if __t_14 then
      let __t_15 ← qbe_tv.atom_ok nt e
      Aeneas.Std.Result.ok __t_15
    else
      Aeneas.Std.Result.ok Bool.false

/-- `fn:qbe_tv::inst_dst` -/
def inst_dst (inst : qbe_tv.Inst) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  match inst with
  | .Par d _ _ =>
    Aeneas.Std.Result.ok d
  | .Un d_1 _ _ _ =>
    Aeneas.Std.Result.ok d_1
  | .Bin d_2 _ _ _ _ =>
    Aeneas.Std.Result.ok d_2
  | .Load d_3 _ _ _ _ =>
    Aeneas.Std.Result.ok d_3
  | .Store _ _ _ =>
    Aeneas.Std.Result.ok (-1)#i32
  | .Call d_4 _ h _ _ =>
    Aeneas.Std.Result.ok (if h then d_4 else (-1)#i32)
  | .Alloc d_5 _ _ =>
    Aeneas.Std.Result.ok d_5
  | .Sel d_6 _ _ _ _ =>
    Aeneas.Std.Result.ok d_6

/-- `fn:qbe_tv::target_ok` -/
def target_ok (nb : Aeneas.Std.I32) (s : Aeneas.Std.I32) :
    Aeneas.Std.Result Bool := do
  Aeneas.Std.Result.ok ((Decidable.decide (s > 0#i32)) && (Decidable.decide (s < nb)))

def wf_code_loop2.body (__t_14 : Aeneas.Std.I32) (__t_13 : (Pion.Array qbe_tv.PhiArm)) (nb : Aeneas.Std.I32) (nt : Aeneas.Std.I32) (__i_1 : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Aeneas.Std.I32 Aeneas.Std.I32)) := do
  if __i_1 < __t_14 then
    let arm ← Pion.Array.get __t_13 __i_1
    if ((Decidable.decide (arm.pred < 0#i32)) || (Decidable.decide (arm.pred >= nb))) then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl 6#i32))
    else
      let __t_15 ← qbe_tv.atom_ok nt arm.value
      if (!__t_15) then
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl 7#i32))
      else
        let __i_11 := (Pion.I32.add __i_1 1#i32)
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont __i_11)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr __i_1))

def wf_code_loop2 (__t_14 : Aeneas.Std.I32) (__t_13 : (Pion.Array qbe_tv.PhiArm)) (nb : Aeneas.Std.I32) (nt : Aeneas.Std.I32) (__i_1 : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Aeneas.Std.I32 Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun __i_1 => qbe_tv.wf_code_loop2.body __t_14 __t_13 nb nt __i_1) __i_1

def wf_code_loop1.body (__t_8 : Aeneas.Std.I32) (__t_7 : (Pion.Array qbe_tv.Phi)) (nt : Aeneas.Std.I32) (nb : Aeneas.Std.I32) (__i : Aeneas.Std.I32) (defs : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) (Sum Aeneas.Std.I32 (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)))) := do
  if __i < __t_8 then
    let phi ← Pion.Array.get __t_7 __i
    let __t_9 ← qbe_tv.temp_ok nt phi.dst
    if (!__t_9) then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl 5#i32))
    else
      let __t_10 := phi.dst
      let __t_11 ← Pion.Array.get defs phi.dst
      let defs1 ← Pion.Array.set defs __t_10 (Pion.I32.add __t_11 1#i32)
      let __t_13 := phi.arms
      let __i_1 := 0#i32
      let __t_14 ← Pion.Array.length __t_13
      let __s ← qbe_tv.wf_code_loop2 __t_14 __t_13 nb nt __i_1
      match __s with
      | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
      | .inr __i_11 =>
        let __i1 := (Pion.I32.add __i 1#i32)
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i1, defs1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (__i, defs)))

def wf_code_loop1 (__t_8 : Aeneas.Std.I32) (__t_7 : (Pion.Array qbe_tv.Phi)) (nt : Aeneas.Std.I32) (nb : Aeneas.Std.I32) (__i : Aeneas.Std.I32) (defs : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Sum Aeneas.Std.I32 (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32))) :=
  Aeneas.Std.loop (fun (__i, defs) => qbe_tv.wf_code_loop1.body __t_8 __t_7 nt nb __i defs) (__i, defs)

def wf_code_loop3.body (__t_18 : Aeneas.Std.I32) (__t_17 : (Pion.Array qbe_tv.Inst)) (b : Aeneas.Std.I32) (f : qbe_tv.Func) (nt : Aeneas.Std.I32) (__i_2 : Aeneas.Std.I32) (seen_other : Bool) (defs : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × Bool × (Pion.Array Aeneas.Std.I32)) (Sum Aeneas.Std.I32 (Aeneas.Std.I32 × Bool × (Pion.Array Aeneas.Std.I32)))) := do
  if __i_2 < __t_18 then
    let inst ← Pion.Array.get __t_17 __i_2
    let __s : (Sum Aeneas.Std.I32 Bool) ← do
      match inst with
      | .Par _ _ k =>
        if ((b != 0#i32) || seen_other) then
          Aeneas.Std.Result.ok (.inl 8#i32)
        else
          if ((Decidable.decide (k < 0#i32)) || (Decidable.decide (k >= f.nparams))) then
            Aeneas.Std.Result.ok (.inl 9#i32)
          else
            Aeneas.Std.Result.ok (.inr seen_other)
      | _ =>
        let seen_other1 := Bool.true
        Aeneas.Std.Result.ok (.inr seen_other1)
    match __s with
    | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
    | .inr seen_other2 =>
      let __t_19 ← qbe_tv.inst_atoms_ok nt inst
      if (!__t_19) then
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl 10#i32))
      else
        let d ← qbe_tv.inst_dst inst
        let __s1 : (Sum Aeneas.Std.I32 (Pion.Array Aeneas.Std.I32)) ← do
          if d >= 0#i32 then
            let __t_21 ← qbe_tv.temp_ok nt d
            if (!__t_21) then
              Aeneas.Std.Result.ok (.inl 11#i32)
            else
              let __t_22 := d
              let __t_23 ← Pion.Array.get defs d
              let defs1 ← Pion.Array.set defs __t_22 (Pion.I32.add __t_23 1#i32)
              Aeneas.Std.Result.ok (.inr defs1)
          else
            Aeneas.Std.Result.ok (.inr defs)
        match __s1 with
        | .inl __r1 => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r1))
        | .inr defs2 =>
          let __i_21 := (Pion.I32.add __i_2 1#i32)
          Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i_21, seen_other2, defs2))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (__i_2, seen_other, defs)))

def wf_code_loop3 (__t_18 : Aeneas.Std.I32) (__t_17 : (Pion.Array qbe_tv.Inst)) (b : Aeneas.Std.I32) (f : qbe_tv.Func) (nt : Aeneas.Std.I32) (__i_2 : Aeneas.Std.I32) (seen_other : Bool) (defs : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Sum Aeneas.Std.I32 (Aeneas.Std.I32 × Bool × (Pion.Array Aeneas.Std.I32))) :=
  Aeneas.Std.loop (fun (__i_2, seen_other, defs) => qbe_tv.wf_code_loop3.body __t_18 __t_17 b f nt __i_2 seen_other defs) (__i_2, seen_other, defs)

def wf_code_loop0.body (nb : Aeneas.Std.I32) (f : qbe_tv.Func) (nt : Aeneas.Std.I32) (b : Aeneas.Std.I32) (defs : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) (Sum Aeneas.Std.I32 (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)))) := do
  if b < nb then
    let __t_2 ← Pion.Array.get f.blocks b
    if __t_2.id ≠ b then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl 3#i32))
    else
      let __t_5 ← do
        if b = 0#i32 then
          let __t_3 ← Pion.Array.get f.blocks b
          let __t_4 ← Pion.Array.length __t_3.phis
          Aeneas.Std.Result.ok (Decidable.decide (__t_4 > 0#i32))
        else
          Aeneas.Std.Result.ok Bool.false
      if __t_5 then
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl 4#i32))
      else
        let __t_6 ← Pion.Array.get f.blocks b
        let __t_7 := __t_6.phis
        let __i := 0#i32
        let __t_8 ← Pion.Array.length __t_7
        let __s ← qbe_tv.wf_code_loop1 __t_8 __t_7 nt nb __i defs
        match __s with
        | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
        | .inr (__i1, defs1) =>
          let seen_other := Bool.false
          let __t_16 ← Pion.Array.get f.blocks b
          let __t_17 := __t_16.insts
          let __i_2 := 0#i32
          let __t_18 ← Pion.Array.length __t_17
          let __s1 ← qbe_tv.wf_code_loop3 __t_18 __t_17 b f nt __i_2 seen_other defs1
          match __s1 with
          | .inl __r1 => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r1))
          | .inr (__i_21, seen_other1, defs2) =>
            let __t_25 ← Pion.Array.get f.blocks b
            let __t_26 := __t_25.term
            let __s2 : (Sum Aeneas.Std.I32 Unit) ← do
              match __t_26 with
              | .Jmp s =>
                let __t_27 ← qbe_tv.target_ok nb s
                if (!__t_27) then
                  Aeneas.Std.Result.ok (.inl 12#i32)
                else
                  Aeneas.Std.Result.ok (.inr ())
              | .Jnz a s1 s2 =>
                let __t_28 ← qbe_tv.atom_ok nt a
                let __t_30 ← do
                  if (!__t_28) then
                    Aeneas.Std.Result.ok Bool.true
                  else
                    let __t_29 ← qbe_tv.target_ok nb s1
                    Aeneas.Std.Result.ok (!__t_29)
                let __t_32 ← do
                  if __t_30 then
                    Aeneas.Std.Result.ok Bool.true
                  else
                    let __t_31 ← qbe_tv.target_ok nb s2
                    Aeneas.Std.Result.ok (!__t_31)
                if __t_32 then
                  Aeneas.Std.Result.ok (.inl 13#i32)
                else
                  Aeneas.Std.Result.ok (.inr ())
              | .Ret _ _ a_1 =>
                let __t_33 ← qbe_tv.atom_ok nt a_1
                if (!__t_33) then
                  Aeneas.Std.Result.ok (.inl 14#i32)
                else
                  Aeneas.Std.Result.ok (.inr ())
              | .Hlt =>
                Aeneas.Std.Result.ok (.inr ())
            match __s2 with
            | .inl __r2 => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r2))
            | .inr () =>
              let b1 := (Pion.I32.add b 1#i32)
              Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (b1, defs2))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (b, defs)))

def wf_code_loop0 (nb : Aeneas.Std.I32) (f : qbe_tv.Func) (nt : Aeneas.Std.I32) (b : Aeneas.Std.I32) (defs : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Sum Aeneas.Std.I32 (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32))) :=
  Aeneas.Std.loop (fun (b, defs) => qbe_tv.wf_code_loop0.body nb f nt b defs) (b, defs)

def wf_code_loop4.body (nt : Aeneas.Std.I32) (defs : (Pion.Array Aeneas.Std.I32)) (t : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Aeneas.Std.I32 Aeneas.Std.I32)) := do
  if t < nt then
    let __t_34 ← Pion.Array.get defs t
    if __t_34 > 1#i32 then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl 15#i32))
    else
      let t1 := (Pion.I32.add t 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont t1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr t))

def wf_code_loop4 (nt : Aeneas.Std.I32) (defs : (Pion.Array Aeneas.Std.I32)) (t : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Aeneas.Std.I32 Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun t => qbe_tv.wf_code_loop4.body nt defs t) t

/-- `fn:qbe_tv::wf_code` -/
def wf_code (f : qbe_tv.Func) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  let nb ← Pion.Array.length f.blocks
  if nb = 0#i32 then
    Aeneas.Std.Result.ok 1#i32
  else
    if ((Decidable.decide (f.ntemps < 0#i32)) || (Decidable.decide (f.nparams < 0#i32))) then
      Aeneas.Std.Result.ok 2#i32
    else
      let __t_1 ← qbe_tv.dsts_ok f
      if (!__t_1) then
        Aeneas.Std.Result.ok 16#i32
      else
        let nt := f.ntemps
        let defs := (Pion.Array.make nt 0#i32 : (Pion.Array Aeneas.Std.I32))
        let b := 0#i32
        let __s ← qbe_tv.wf_code_loop0 nb f nt b defs
        match __s with
        | .inl __r => Aeneas.Std.Result.ok __r
        | .inr (b1, defs1) =>
          let t := 0#i32
          let __s1 ← qbe_tv.wf_code_loop4 nt defs1 t
          match __s1 with
          | .inl __r1 => Aeneas.Std.Result.ok __r1
          | .inr t1 =>
            Aeneas.Std.Result.ok 0#i32

def validate_load_fn_loop0.body (nb : Aeneas.Std.I32) (src : qbe_tv.Func) (tgt : qbe_tv.Func) (up : (Pion.Array Aeneas.Std.I32)) (k : Aeneas.Std.I32) (b : Aeneas.Std.I32) (outs : (Pion.Array (Pion.Array qbe_tv.LFact))) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array (Pion.Array qbe_tv.LFact))) (Sum Bool (Aeneas.Std.I32 × (Pion.Array (Pion.Array qbe_tv.LFact))))) := do
  if b < nb then
    let __t_4 ← Pion.Array.get src.blocks b
    let __t_5 ← Pion.Array.get tgt.blocks b
    let __t_6 ← qbe_tv.term_same __t_4.term __t_5.term
    if (!__t_6) then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl Bool.false))
    else
      let __t_7 ← Pion.Array.get src.blocks b
      let __t_8 ← Pion.Array.get tgt.blocks b
      let __t_9 ← qbe_tv.phis_same __t_7.phis __t_8.phis
      if (!__t_9) then
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl Bool.false))
      else
        let p ← Pion.Array.get up b
        let fs0 ← do
          if ((Decidable.decide (p >= 0#i32)) && (Decidable.decide (p < b))) then
            let __t_11 ← Pion.Array.get outs p
            let __t_12 ← Pion.Array.get src.blocks b
            let __t_13 ← qbe_tv.enter_facts __t_11 __t_12.phis
            Aeneas.Std.Result.ok __t_13
          else
            Aeneas.Std.Result.ok (Pion.Array.ofList [] : (Pion.Array qbe_tv.LFact))
        let __t_15 ← Pion.Array.get src.blocks b
        let __t_16 ← Pion.Array.get tgt.blocks b
        let __t_17 ← qbe_tv.walk_block k fs0 __t_15.insts __t_16.insts
        match __t_17 with
        | .Ok out =>
          let outs1 := (Pion.Array.push outs out)
          let b1 := (Pion.I32.add b 1#i32)
          Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (b1, outs1))
        | .Err _ =>
          Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl Bool.false))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (b, outs)))

def validate_load_fn_loop0 (nb : Aeneas.Std.I32) (src : qbe_tv.Func) (tgt : qbe_tv.Func) (up : (Pion.Array Aeneas.Std.I32)) (k : Aeneas.Std.I32) (b : Aeneas.Std.I32) (outs : (Pion.Array (Pion.Array qbe_tv.LFact))) :
    Aeneas.Std.Result (Sum Bool (Aeneas.Std.I32 × (Pion.Array (Pion.Array qbe_tv.LFact)))) :=
  Aeneas.Std.loop (fun (b, outs) => qbe_tv.validate_load_fn_loop0.body nb src tgt up k b outs) (b, outs)

/-- `fn:qbe_tv::validate_load_fn` -/
def validate_load_fn (src : qbe_tv.Func) (tgt : qbe_tv.Func) :
    Aeneas.Std.Result Bool := do
  let __t ← qbe_tv.wf_code src
  if __t ≠ 0#i32 then
    Aeneas.Std.Result.ok Bool.false
  else
    let nb ← Pion.Array.length src.blocks
    let __t_2 ← Pion.Array.length tgt.blocks
    if __t_2 ≠ nb then
      Aeneas.Std.Result.ok Bool.false
    else
      let k := src.ntemps
      let up ← qbe_tv.unique_preds src
      let outs := (Pion.Array.ofList [] : (Pion.Array (Pion.Array qbe_tv.LFact)))
      let b := 0#i32
      let __s ← qbe_tv.validate_load_fn_loop0 nb src tgt up k b outs
      match __s with
      | .inl __r => Aeneas.Std.Result.ok __r
      | .inr (b1, outs1) =>
        Aeneas.Std.Result.ok Bool.true

def load_fail_code_loop0.body (nb : Aeneas.Std.I32) (src : qbe_tv.Func) (tgt : qbe_tv.Func) (up : (Pion.Array Aeneas.Std.I32)) (k : Aeneas.Std.I32) (b : Aeneas.Std.I32) (outs : (Pion.Array (Pion.Array qbe_tv.LFact))) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array (Pion.Array qbe_tv.LFact))) (Sum Aeneas.Std.I32 (Aeneas.Std.I32 × (Pion.Array (Pion.Array qbe_tv.LFact))))) := do
  if b < nb then
    let __t_4 ← Pion.Array.get src.blocks b
    let __t_5 ← Pion.Array.get tgt.blocks b
    let __t_6 ← qbe_tv.term_same __t_4.term __t_5.term
    if (!__t_6) then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (Pion.I32.add (Pion.I32.mul b 8#i32) 3#i32)))
    else
      let __t_7 ← Pion.Array.get src.blocks b
      let __t_8 ← Pion.Array.get tgt.blocks b
      let __t_9 ← qbe_tv.phis_same __t_7.phis __t_8.phis
      if (!__t_9) then
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (Pion.I32.add (Pion.I32.mul b 8#i32) 4#i32)))
      else
        let p ← Pion.Array.get up b
        let fs0 ← do
          if ((Decidable.decide (p >= 0#i32)) && (Decidable.decide (p < b))) then
            let __t_11 ← Pion.Array.get outs p
            let __t_12 ← Pion.Array.get src.blocks b
            let __t_13 ← qbe_tv.enter_facts __t_11 __t_12.phis
            Aeneas.Std.Result.ok __t_13
          else
            Aeneas.Std.Result.ok (Pion.Array.ofList [] : (Pion.Array qbe_tv.LFact))
        let __t_15 ← Pion.Array.get src.blocks b
        let __t_16 ← Pion.Array.get tgt.blocks b
        let __t_17 ← qbe_tv.walk_block k fs0 __t_15.insts __t_16.insts
        match __t_17 with
        | .Ok out =>
          let outs1 := (Pion.Array.push outs out)
          let b1 := (Pion.I32.add b 1#i32)
          Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (b1, outs1))
        | .Err j =>
          Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (Pion.I32.add (Pion.I32.mul (Pion.I32.add (Pion.I32.mul b 8#i32) 5#i32) 65536#i32) j)))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (b, outs)))

def load_fail_code_loop0 (nb : Aeneas.Std.I32) (src : qbe_tv.Func) (tgt : qbe_tv.Func) (up : (Pion.Array Aeneas.Std.I32)) (k : Aeneas.Std.I32) (b : Aeneas.Std.I32) (outs : (Pion.Array (Pion.Array qbe_tv.LFact))) :
    Aeneas.Std.Result (Sum Aeneas.Std.I32 (Aeneas.Std.I32 × (Pion.Array (Pion.Array qbe_tv.LFact)))) :=
  Aeneas.Std.loop (fun (b, outs) => qbe_tv.load_fail_code_loop0.body nb src tgt up k b outs) (b, outs)

/-- `fn:qbe_tv::load_fail_code` -/
def load_fail_code (src : qbe_tv.Func) (tgt : qbe_tv.Func) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  let __t ← qbe_tv.wf_code src
  if __t ≠ 0#i32 then
    Aeneas.Std.Result.ok 1#i32
  else
    let nb ← Pion.Array.length src.blocks
    let __t_2 ← Pion.Array.length tgt.blocks
    if __t_2 ≠ nb then
      Aeneas.Std.Result.ok 2#i32
    else
      let k := src.ntemps
      let up ← qbe_tv.unique_preds src
      let outs := (Pion.Array.ofList [] : (Pion.Array (Pion.Array qbe_tv.LFact)))
      let b := 0#i32
      let __s ← qbe_tv.load_fail_code_loop0 nb src tgt up k b outs
      match __s with
      | .inl __r => Aeneas.Std.Result.ok __r
      | .inr (b1, outs1) =>
        Aeneas.Std.Result.ok 0#i32

/-- `fn:qbe_tv::term_nsucc` -/
def term_nsucc (t : qbe_tv.Term) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  match t with
  | .Jmp _ =>
    Aeneas.Std.Result.ok 1#i32
  | .Jnz _ _ _ =>
    Aeneas.Std.Result.ok 2#i32
  | _ =>
    Aeneas.Std.Result.ok 0#i32

/-- `fn:qbe_tv::term_succ` -/
def term_succ (t : qbe_tv.Term) (k : Aeneas.Std.I32) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  match t with
  | .Jmp s =>
    Aeneas.Std.Result.ok (if k = 0#i32 then s else (-1)#i32)
  | .Jnz _ s1 s2 =>
    Aeneas.Std.Result.ok (if k = 0#i32 then s1 else (if k = 1#i32 then s2 else (-1)#i32))
  | _ =>
    Aeneas.Std.Result.ok (-1)#i32

def is_edge_loop0.body (n : Aeneas.Std.I32) (t : qbe_tv.Term) (s : Aeneas.Std.I32) (k : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Bool Aeneas.Std.I32)) := do
  if k < n then
    let __t_2 ← qbe_tv.term_succ t k
    if __t_2 = s then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl Bool.true))
    else
      let k1 := (Pion.I32.add k 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont k1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr k))

def is_edge_loop0 (n : Aeneas.Std.I32) (t : qbe_tv.Term) (s : Aeneas.Std.I32) (k : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Bool Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun k => qbe_tv.is_edge_loop0.body n t s k) k

/-- `fn:qbe_tv::is_edge` -/
def is_edge (f : qbe_tv.Func) (p : Aeneas.Std.I32) (s : Aeneas.Std.I32) :
    Aeneas.Std.Result Bool := do
  let __t ← Pion.Array.get f.blocks p
  let t := __t.term
  let n ← qbe_tv.term_nsucc t
  let k := 0#i32
  let __s ← qbe_tv.is_edge_loop0 n t s k
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr k1 =>
    Aeneas.Std.Result.ok Bool.false

def contains_int_loop0.body (__t : Aeneas.Std.I32) (xs : (Pion.Array Aeneas.Std.I32)) (x : Aeneas.Std.I32) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Bool Aeneas.Std.I32)) := do
  if __i < __t then
    let y ← Pion.Array.get xs __i
    if y = x then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl Bool.true))
    else
      let __i1 := (Pion.I32.add __i 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont __i1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr __i))

def contains_int_loop0 (__t : Aeneas.Std.I32) (xs : (Pion.Array Aeneas.Std.I32)) (x : Aeneas.Std.I32) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Bool Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun __i => qbe_tv.contains_int_loop0.body __t xs x __i) __i

/-- `fn:qbe_tv::contains_int` -/
def contains_int (xs : (Pion.Array Aeneas.Std.I32)) (x : Aeneas.Std.I32) :
    Aeneas.Std.Result Bool := do
  let __i := 0#i32
  let __t ← Pion.Array.length xs
  let __s ← qbe_tv.contains_int_loop0 __t xs x __i
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr __i1 =>
    Aeneas.Std.Result.ok Bool.false

def iota_loop0.body (n : Aeneas.Std.I32) (i : Aeneas.Std.I32) (xs : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32))) := do
  if i < n then
    let __t := i
    let xs1 ← Pion.Array.set xs __t i
    let i1 := (Pion.I32.add i 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (i1, xs1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (i, xs))

def iota_loop0 (n : Aeneas.Std.I32) (i : Aeneas.Std.I32) (xs : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) :=
  Aeneas.Std.loop (fun (i, xs) => qbe_tv.iota_loop0.body n i xs) (i, xs)

/-- `fn:qbe_tv::iota` -/
def iota (n : Aeneas.Std.I32) :
    Aeneas.Std.Result (Pion.Array Aeneas.Std.I32) := do
  let xs := (Pion.Array.make n 0#i32 : (Pion.Array Aeneas.Std.I32))
  let i := 0#i32
  let (i1, xs1) ← qbe_tv.iota_loop0 n i xs
  Aeneas.Std.Result.ok xs1

def build_info_loop1.body (np : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (k : Aeneas.Std.I32) (dk : (Pion.Array Aeneas.Std.I32)) (db : (Pion.Array Aeneas.Std.I32)) (di : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32)) (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32))) := do
  if k < np then
    let __t_3 ← Pion.Array.get f.blocks b
    let __t_4 ← Pion.Array.get __t_3.phis k
    let d := __t_4.dst
    let __t_5 := d
    let dk1 ← Pion.Array.set dk __t_5 1#i32
    let __t_7 := d
    let db1 ← Pion.Array.set db __t_7 b
    let __t_9 := d
    let di1 ← Pion.Array.set di __t_9 k
    let k1 := (Pion.I32.add k 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (k1, dk1, db1, di1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (k, dk, db, di))

def build_info_loop1 (np : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (k : Aeneas.Std.I32) (dk : (Pion.Array Aeneas.Std.I32)) (db : (Pion.Array Aeneas.Std.I32)) (di : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32)) :=
  Aeneas.Std.loop (fun (k, dk, db, di) => qbe_tv.build_info_loop1.body np f b k dk db di) (k, dk, db, di)

def build_info_loop2.body (ni : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (i : Aeneas.Std.I32) (dk : (Pion.Array Aeneas.Std.I32)) (db : (Pion.Array Aeneas.Std.I32)) (di : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32)) (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32))) := do
  if i < ni then
    let __t_13 ← Pion.Array.get f.blocks b
    let __t_14 ← Pion.Array.get __t_13.insts i
    let d_1 ← qbe_tv.inst_dst __t_14
    let (dk1, db1, di1) ← do
      if d_1 >= 0#i32 then
        let __t_16 := d_1
        let dk2 ← Pion.Array.set dk __t_16 2#i32
        let __t_18 := d_1
        let db2 ← Pion.Array.set db __t_18 b
        let __t_20 := d_1
        let di2 ← Pion.Array.set di __t_20 i
        Aeneas.Std.Result.ok (dk2, db2, di2)
      else
        Aeneas.Std.Result.ok (dk, db, di)
    let i1 := (Pion.I32.add i 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (i1, dk1, db1, di1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (i, dk, db, di))

def build_info_loop2 (ni : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (i : Aeneas.Std.I32) (dk : (Pion.Array Aeneas.Std.I32)) (db : (Pion.Array Aeneas.Std.I32)) (di : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32)) :=
  Aeneas.Std.loop (fun (i, dk, db, di) => qbe_tv.build_info_loop2.body ni f b i dk db di) (i, dk, db, di)

def build_info_loop0.body (nb : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (dk : (Pion.Array Aeneas.Std.I32)) (db : (Pion.Array Aeneas.Std.I32)) (di : (Pion.Array Aeneas.Std.I32)) (ninst : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32) × Aeneas.Std.I32) (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32) × Aeneas.Std.I32)) := do
  if b < nb then
    let __t_1 ← Pion.Array.get f.blocks b
    let np ← Pion.Array.length __t_1.phis
    let k := 0#i32
    let (k1, dk1, db1, di1) ← qbe_tv.build_info_loop1 np f b k dk db di
    let __t_11 ← Pion.Array.get f.blocks b
    let ni ← Pion.Array.length __t_11.insts
    let i := 0#i32
    let (i1, dk2, db2, di2) ← qbe_tv.build_info_loop2 ni f b i dk1 db1 di1
    let ninst1 := (Pion.I32.add ninst ni)
    let b1 := (Pion.I32.add b 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (b1, dk2, db2, di2, ninst1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (b, dk, db, di, ninst))

def build_info_loop0 (nb : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (dk : (Pion.Array Aeneas.Std.I32)) (db : (Pion.Array Aeneas.Std.I32)) (di : (Pion.Array Aeneas.Std.I32)) (ninst : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32) × Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun (b, dk, db, di, ninst) => qbe_tv.build_info_loop0.body nb f b dk db di ninst) (b, dk, db, di, ninst)

def build_info_loop4.body (n : Aeneas.Std.I32) (t : qbe_tv.Term) (nb : Aeneas.Std.I32) (k_1 : Aeneas.Std.I32) (npred : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32))) := do
  if k_1 < n then
    let s ← qbe_tv.term_succ t k_1
    let npred1 ← do
      if ((Decidable.decide (s >= 0#i32)) && (Decidable.decide (s < nb))) then
        let __t_25 := s
        let __t_26 ← Pion.Array.get npred s
        let npred2 ← Pion.Array.set npred __t_25 (Pion.I32.add __t_26 1#i32)
        Aeneas.Std.Result.ok npred2
      else
        Aeneas.Std.Result.ok npred
    let k_11 := (Pion.I32.add k_1 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (k_11, npred1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (k_1, npred))

def build_info_loop4 (n : Aeneas.Std.I32) (t : qbe_tv.Term) (nb : Aeneas.Std.I32) (k_1 : Aeneas.Std.I32) (npred : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) :=
  Aeneas.Std.loop (fun (k_1, npred) => qbe_tv.build_info_loop4.body n t nb k_1 npred) (k_1, npred)

def build_info_loop3.body (nb : Aeneas.Std.I32) (f : qbe_tv.Func) (y : Aeneas.Std.I32) (npred : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32))) := do
  if y < nb then
    let __t_22 ← Pion.Array.get f.blocks y
    let t := __t_22.term
    let n ← qbe_tv.term_nsucc t
    let k_1 := 0#i32
    let (k_11, npred1) ← qbe_tv.build_info_loop4 n t nb k_1 npred
    let y1 := (Pion.I32.add y 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (y1, npred1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (y, npred))

def build_info_loop3 (nb : Aeneas.Std.I32) (f : qbe_tv.Func) (y : Aeneas.Std.I32) (npred : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) :=
  Aeneas.Std.loop (fun (y, npred) => qbe_tv.build_info_loop3.body nb f y npred) (y, npred)

def build_info_loop7.body (n_1 : Aeneas.Std.I32) (t_1 : qbe_tv.Term) (nb : Aeneas.Std.I32) (k_2 : Aeneas.Std.I32) (reach : (Pion.Array Bool)) (changed : Bool) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Bool) × Bool) (Aeneas.Std.I32 × (Pion.Array Bool) × Bool)) := do
  if k_2 < n_1 then
    let s_1 ← qbe_tv.term_succ t_1 k_2
    let __t_34 ← do
      if ((Decidable.decide (s_1 >= 0#i32)) && (Decidable.decide (s_1 < nb))) then
        let __t_33 ← Pion.Array.get reach s_1
        Aeneas.Std.Result.ok (!__t_33)
      else
        Aeneas.Std.Result.ok Bool.false
    let (reach1, changed1) ← do
      if __t_34 then
        let __t_35 := s_1
        let reach2 ← Pion.Array.set reach __t_35 Bool.true
        let changed2 := Bool.true
        Aeneas.Std.Result.ok (reach2, changed2)
      else
        Aeneas.Std.Result.ok (reach, changed)
    let k_21 := (Pion.I32.add k_2 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (k_21, reach1, changed1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (k_2, reach, changed))

def build_info_loop7 (n_1 : Aeneas.Std.I32) (t_1 : qbe_tv.Term) (nb : Aeneas.Std.I32) (k_2 : Aeneas.Std.I32) (reach : (Pion.Array Bool)) (changed : Bool) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Bool) × Bool) :=
  Aeneas.Std.loop (fun (k_2, reach, changed) => qbe_tv.build_info_loop7.body n_1 t_1 nb k_2 reach changed) (k_2, reach, changed)

def build_info_loop6.body (nb : Aeneas.Std.I32) (f : qbe_tv.Func) (x : Aeneas.Std.I32) (reach : (Pion.Array Bool)) (changed : Bool) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Bool) × Bool) (Aeneas.Std.I32 × (Pion.Array Bool) × Bool)) := do
  if x < nb then
    let __t_29 ← Pion.Array.get reach x
    let (reach1, changed1) ← do
      if __t_29 then
        let __t_30 ← Pion.Array.get f.blocks x
        let t_1 := __t_30.term
        let n_1 ← qbe_tv.term_nsucc t_1
        let k_2 := 0#i32
        let (k_21, reach2, changed2) ← qbe_tv.build_info_loop7 n_1 t_1 nb k_2 reach changed
        Aeneas.Std.Result.ok (reach2, changed2)
      else
        Aeneas.Std.Result.ok (reach, changed)
    let x1 := (Pion.I32.add x 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (x1, reach1, changed1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (x, reach, changed))

def build_info_loop6 (nb : Aeneas.Std.I32) (f : qbe_tv.Func) (x : Aeneas.Std.I32) (reach : (Pion.Array Bool)) (changed : Bool) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Bool) × Bool) :=
  Aeneas.Std.loop (fun (x, reach, changed) => qbe_tv.build_info_loop6.body nb f x reach changed) (x, reach, changed)

def build_info_loop5.body (nb : Aeneas.Std.I32) (f : qbe_tv.Func) (changed : Bool) (rounds : Aeneas.Std.I32) (reach : (Pion.Array Bool)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Bool × Aeneas.Std.I32 × (Pion.Array Bool)) (Bool × Aeneas.Std.I32 × (Pion.Array Bool))) := do
  if (changed && (Decidable.decide (rounds <= nb))) then
    let changed1 := Bool.false
    let x := 0#i32
    let (x1, reach1, changed2) ← qbe_tv.build_info_loop6 nb f x reach changed1
    let rounds1 := (Pion.I32.add rounds 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (changed2, rounds1, reach1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (changed, rounds, reach))

def build_info_loop5 (nb : Aeneas.Std.I32) (f : qbe_tv.Func) (changed : Bool) (rounds : Aeneas.Std.I32) (reach : (Pion.Array Bool)) :
    Aeneas.Std.Result (Bool × Aeneas.Std.I32 × (Pion.Array Bool)) :=
  Aeneas.Std.loop (fun (changed, rounds, reach) => qbe_tv.build_info_loop5.body nb f changed rounds reach) (changed, rounds, reach)

/-- `fn:qbe_tv::build_info` -/
def build_info (f : qbe_tv.Func) :
    Aeneas.Std.Result qbe_tv.FnInfo := do
  let nb ← Pion.Array.length f.blocks
  let nt := f.ntemps
  let dk := (Pion.Array.make nt 0#i32 : (Pion.Array Aeneas.Std.I32))
  let db := (Pion.Array.make nt (-1)#i32 : (Pion.Array Aeneas.Std.I32))
  let di := (Pion.Array.make nt (-1)#i32 : (Pion.Array Aeneas.Std.I32))
  let ninst := 0#i32
  let b := 0#i32
  let (b1, dk1, db1, di1, ninst1) ← qbe_tv.build_info_loop0 nb f b dk db di ninst
  let npred := (Pion.Array.make nb 0#i32 : (Pion.Array Aeneas.Std.I32))
  let y := 0#i32
  let (y1, npred1) ← qbe_tv.build_info_loop3 nb f y npred
  let reach := (Pion.Array.make nb Bool.false : (Pion.Array Bool))
  let reach1 ← Pion.Array.set reach 0#i32 Bool.true
  let changed := Bool.true
  let rounds := 0#i32
  let (changed1, rounds1, reach2) ← qbe_tv.build_info_loop5 nb f changed rounds reach1
  Aeneas.Std.Result.ok (qbe_tv.FnInfo.mk nb nt ninst1 dk1 db1 di1 reach2 npred1)

/-- `fn:qbe_tv::wf_fn` -/
def wf_fn (f : qbe_tv.Func) :
    Aeneas.Std.Result Bool := do
  let __t ← qbe_tv.wf_code f
  Aeneas.Std.Result.ok (__t == 0#i32)

/-- `fn:qbe_tv::atom_use` -/
def atom_use (vg : qbe_tv.ValGraph) (vids : (Pion.Array Aeneas.Std.I32)) (cls : qbe_tv.Cls) (a : qbe_tv.Atom) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph) := do
  match a with
  | .Temp t =>
    let __t_2 ← do
      if t >= 0#i32 then
        let __t_1 ← Pion.Array.length vids
        Aeneas.Std.Result.ok (Decidable.decide (t < __t_1))
      else
        Aeneas.Std.Result.ok Bool.false
    if __t_2 then
      let __t_3 ← Pion.Array.get vids t
      let (__t_5, vg1) ← qbe_tv.vg_use vg cls __t_3
      Aeneas.Std.Result.ok (__t_5, vg1)
    else
      Aeneas.Std.Result.ok ((-1)#i32, vg)
  | .Const v =>
    let (__t_8, vg2) ← qbe_tv.vg_konst vg cls v
    Aeneas.Std.Result.ok (__t_8, vg2)
  | .Sym id off =>
    let (s, vg3) ← qbe_tv.vg_intern vg (qbe_tv.SymNode.SSym id)
    let (r, vg4) ← do
      if off = 0#u64 then
        Aeneas.Std.Result.ok (s, vg3)
      else
        let (o, vg5) ← qbe_tv.vg_konst vg3 qbe_tv.Cls.L off
        let (__t_14, vg6) ← qbe_tv.vg_canon_bin vg5 qbe_tv.Cls.L qbe_tv.BinOp.Add s o
        Aeneas.Std.Result.ok (__t_14, vg6)
    let (__t_17, vg7) ← qbe_tv.vg_use vg4 cls r
    Aeneas.Std.Result.ok (__t_17, vg7)

/-- `fn:qbe_tv::bin_safe` -/
def bin_safe (vg : qbe_tv.ValGraph) (cls : qbe_tv.Cls) (op : qbe_tv.BinOp) (av : Aeneas.Std.I32) (bv : Aeneas.Std.I32) :
    Aeneas.Std.Result Bool := do
  let __t ← qbe_tv.vg_const vg bv
  match __t with
  | .some y =>
    let __t_2 ← qbe_tv.vg_const vg av
    let __t_3 ← qbe_tv.is_safe_div_const cls op __t_2 y
    Aeneas.Std.Result.ok __t_3
  | .none =>
    Aeneas.Std.Result.ok Bool.false

/-- `fn:qbe_tv::eval_inst` -/
def eval_inst (vg : qbe_tv.ValGraph) (vids : (Pion.Array Aeneas.Std.I32)) (inst : qbe_tv.Inst) (b : Aeneas.Std.I32) (i : Aeneas.Std.I32) (leaf_effects : Bool) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph) := do
  match inst with
  | .Par _ c k =>
    let (__t_2, vg1) ← qbe_tv.vg_intern vg (qbe_tv.SymNode.SParam c k)
    Aeneas.Std.Result.ok (__t_2, vg1)
  | .Un _ c_1 op a =>
    let __t_3 ← qbe_tv.unop_arg_cls op c_1
    let (av, vg2) ← qbe_tv.atom_use vg vids __t_3 a
    let (__t_7, vg3) ← qbe_tv.vg_canon_un vg2 c_1 op av
    Aeneas.Std.Result.ok (__t_7, vg3)
  | .Bin _ c_2 op_1 a_1 x =>
    let __t_8 ← qbe_tv.binop_arg_cls op_1 c_2 0#i32
    let (av_1, vg4) ← qbe_tv.atom_use vg vids __t_8 a_1
    let __t_11 ← qbe_tv.binop_arg_cls op_1 c_2 1#i32
    let (bv, vg5) ← qbe_tv.atom_use vg4 vids __t_11 x
    let __t_14 ← qbe_tv.is_trapping_binop op_1
    let __t_16 ← do
      if __t_14 then
        let __t_15 ← qbe_tv.bin_safe vg5 c_2 op_1 av_1 bv
        Aeneas.Std.Result.ok (!__t_15)
      else
        Aeneas.Std.Result.ok Bool.false
    if __t_16 then
      if leaf_effects then
        let (__t_18, vg6) ← qbe_tv.vg_intern vg5 (qbe_tv.SymNode.SEffect c_2 b i)
        Aeneas.Std.Result.ok (__t_18, vg6)
      else
        Aeneas.Std.Result.ok ((-1)#i32, vg5)
    else
      let (__t_21, vg7) ← qbe_tv.vg_canon_bin_inst vg5 c_2 op_1 av_1 bv
      Aeneas.Std.Result.ok (__t_21, vg7)
  | .Sel _ c_3 cond t e =>
    let (cv, vg8) ← qbe_tv.atom_use vg vids qbe_tv.Cls.W cond
    let (tv, vg9) ← qbe_tv.atom_use vg8 vids c_3 t
    let (ev, vg10) ← qbe_tv.atom_use vg9 vids c_3 e
    let (__t_30, vg11) ← qbe_tv.vg_canon_sel vg10 c_3 cv tv ev
    Aeneas.Std.Result.ok (__t_30, vg11)
  | .Load _ c_4 _ _ _ =>
    if leaf_effects then
      let (__t_32, vg12) ← qbe_tv.vg_intern vg (qbe_tv.SymNode.SEffect c_4 b i)
      Aeneas.Std.Result.ok (__t_32, vg12)
    else
      Aeneas.Std.Result.ok ((-1)#i32, vg)
  | .Call _ c_5 _ _ _ =>
    if leaf_effects then
      let (__t_35, vg13) ← qbe_tv.vg_intern vg (qbe_tv.SymNode.SEffect c_5 b i)
      Aeneas.Std.Result.ok (__t_35, vg13)
    else
      Aeneas.Std.Result.ok ((-1)#i32, vg)
  | .Alloc _ _ _ =>
    if leaf_effects then
      let (__t_38, vg14) ← qbe_tv.vg_intern vg (qbe_tv.SymNode.SEffect qbe_tv.Cls.L b i)
      Aeneas.Std.Result.ok (__t_38, vg14)
    else
      Aeneas.Std.Result.ok ((-1)#i32, vg)
  | .Store _ _ _ =>
    Aeneas.Std.Result.ok ((-1)#i32, vg)

/-- `fn:qbe_tv::atom_known` -/
def atom_known (vids : (Pion.Array Aeneas.Std.I32)) (a : qbe_tv.Atom) :
    Aeneas.Std.Result Bool := do
  match a with
  | .Temp t =>
    let __t_2 ← do
      if t >= 0#i32 then
        let __t_1 ← Pion.Array.length vids
        Aeneas.Std.Result.ok (Decidable.decide (t < __t_1))
      else
        Aeneas.Std.Result.ok Bool.false
    if __t_2 then
      let __t_3 ← Pion.Array.get vids t
      Aeneas.Std.Result.ok (Decidable.decide (__t_3 >= 0#i32))
    else
      Aeneas.Std.Result.ok Bool.false
  | _ =>
    Aeneas.Std.Result.ok Bool.true

/-- `fn:qbe_tv::operands_known` -/
def operands_known (vids : (Pion.Array Aeneas.Std.I32)) (inst : qbe_tv.Inst) :
    Aeneas.Std.Result Bool := do
  match inst with
  | .Un _ _ _ a =>
    let __t_1 ← qbe_tv.atom_known vids a
    Aeneas.Std.Result.ok __t_1
  | .Bin _ _ _ a_1 b =>
    let __t_2 ← qbe_tv.atom_known vids a_1
    if __t_2 then
      let __t_3 ← qbe_tv.atom_known vids b
      Aeneas.Std.Result.ok __t_3
    else
      Aeneas.Std.Result.ok Bool.false
  | .Sel _ _ c t e =>
    let __t_5 ← qbe_tv.atom_known vids c
    let __t_7 ← do
      if __t_5 then
        let __t_6 ← qbe_tv.atom_known vids t
        Aeneas.Std.Result.ok __t_6
      else
        Aeneas.Std.Result.ok Bool.false
    if __t_7 then
      let __t_8 ← qbe_tv.atom_known vids e
      Aeneas.Std.Result.ok __t_8
    else
      Aeneas.Std.Result.ok Bool.false
  | _ =>
    Aeneas.Std.Result.ok Bool.true

def phi_arm_index_loop0.body (n : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (k : Aeneas.Std.I32) (pred : Aeneas.Std.I32) (j : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Aeneas.Std.I32 Aeneas.Std.I32)) := do
  if j < n then
    let __t_3 ← Pion.Array.get f.blocks b
    let __t_4 ← Pion.Array.get __t_3.phis k
    let __t_5 ← Pion.Array.get __t_4.arms j
    if __t_5.pred = pred then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl j))
    else
      let j1 := (Pion.I32.add j 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont j1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr j))

def phi_arm_index_loop0 (n : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (k : Aeneas.Std.I32) (pred : Aeneas.Std.I32) (j : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Aeneas.Std.I32 Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun j => qbe_tv.phi_arm_index_loop0.body n f b k pred j) j

/-- `fn:qbe_tv::phi_arm_index` -/
def phi_arm_index (f : qbe_tv.Func) (b : Aeneas.Std.I32) (k : Aeneas.Std.I32) (pred : Aeneas.Std.I32) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  let __t ← Pion.Array.get f.blocks b
  let __t_1 ← Pion.Array.get __t.phis k
  let n ← Pion.Array.length __t_1.arms
  let j := 0#i32
  let __s ← qbe_tv.phi_arm_index_loop0 n f b k pred j
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr j1 =>
    Aeneas.Std.Result.ok (-1)#i32

/-- `fn:qbe_tv::is_self_arm` -/
def is_self_arm (a : qbe_tv.Atom) (d : Aeneas.Std.I32) :
    Aeneas.Std.Result Bool := do
  match a with
  | .Temp t =>
    Aeneas.Std.Result.ok (t == d)
  | _ =>
    Aeneas.Std.Result.ok Bool.false

def phis_same_args_loop0.body (n2 : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (k2 : Aeneas.Std.I32) (k1 : Aeneas.Std.I32) (d1 : Aeneas.Std.I32) (d2 : Aeneas.Std.I32) (vids : (Pion.Array Aeneas.Std.I32)) (c : qbe_tv.Cls) (j : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.ValGraph) (Sum (Bool × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph))) := do
  if j < n2 then
    let __t_12 ← Pion.Array.get f.blocks b
    let __t_13 ← Pion.Array.get __t_12.phis k2
    let __t_14 ← Pion.Array.get __t_13.arms j
    let p := __t_14.pred
    let __t_15 ← Pion.Array.get f.blocks b
    let __t_16 ← Pion.Array.get __t_15.phis k2
    let __t_17 ← Pion.Array.get __t_16.arms j
    let a2 := __t_17.value
    let j1 ← qbe_tv.phi_arm_index f b k1 p
    if j1 < 0#i32 then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (Bool.false, vg)))
    else
      let __t_19 ← Pion.Array.get f.blocks b
      let __t_20 ← Pion.Array.get __t_19.phis k1
      let __t_21 ← Pion.Array.get __t_20.arms j1
      let a1 := __t_21.value
      let __t_22 ← qbe_tv.is_self_arm a1 d1
      let __t_24 ← do
        if __t_22 then
          let __t_23 ← qbe_tv.is_self_arm a2 d2
          Aeneas.Std.Result.ok __t_23
        else
          Aeneas.Std.Result.ok Bool.false
      let __s : (Sum (Bool × qbe_tv.ValGraph) qbe_tv.ValGraph) ← do
        if (!__t_24) then
          let (v1, vg1) ← qbe_tv.atom_use vg vids c a1
          let (v2, vg2) ← qbe_tv.atom_use vg1 vids c a2
          if (((Decidable.decide (v1 < 0#i32)) || (Decidable.decide (v2 < 0#i32))) || (v1 != v2)) then
            Aeneas.Std.Result.ok (.inl (Bool.false, vg2))
          else
            Aeneas.Std.Result.ok (.inr vg2)
        else
          Aeneas.Std.Result.ok (.inr vg)
      match __s with
      | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
      | .inr vg3 =>
        let j2 := (Pion.I32.add j 1#i32)
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (j2, vg3))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (j, vg)))

def phis_same_args_loop0 (n2 : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (k2 : Aeneas.Std.I32) (k1 : Aeneas.Std.I32) (d1 : Aeneas.Std.I32) (d2 : Aeneas.Std.I32) (vids : (Pion.Array Aeneas.Std.I32)) (c : qbe_tv.Cls) (j : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Sum (Bool × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph)) :=
  Aeneas.Std.loop (fun (j, vg) => qbe_tv.phis_same_args_loop0.body n2 f b k2 k1 d1 d2 vids c j vg) (j, vg)

/-- `fn:qbe_tv::phis_same_args` -/
def phis_same_args (vg : qbe_tv.ValGraph) (f : qbe_tv.Func) (vids : (Pion.Array Aeneas.Std.I32)) (b : Aeneas.Std.I32) (k1 : Aeneas.Std.I32) (k2 : Aeneas.Std.I32) :
    Aeneas.Std.Result (Bool × qbe_tv.ValGraph) := do
  let __t ← Pion.Array.get f.blocks b
  let __t_1 ← Pion.Array.get __t.phis k2
  let n2 ← Pion.Array.length __t_1.arms
  let __t_3 ← Pion.Array.get f.blocks b
  let __t_4 ← Pion.Array.get __t_3.phis k1
  let __t_5 ← Pion.Array.length __t_4.arms
  if n2 ≠ __t_5 then
    Aeneas.Std.Result.ok (Bool.false, vg)
  else
    let __t_6 ← Pion.Array.get f.blocks b
    let __t_7 ← Pion.Array.get __t_6.phis k2
    let c := __t_7.cls
    let __t_8 ← Pion.Array.get f.blocks b
    let __t_9 ← Pion.Array.get __t_8.phis k1
    let d1 := __t_9.dst
    let __t_10 ← Pion.Array.get f.blocks b
    let __t_11 ← Pion.Array.get __t_10.phis k2
    let d2 := __t_11.dst
    let j := 0#i32
    let __s ← qbe_tv.phis_same_args_loop0 n2 f b k2 k1 d1 d2 vids c j vg
    match __s with
    | .inl __r => Aeneas.Std.Result.ok __r
    | .inr (j1, vg1) =>
      Aeneas.Std.Result.ok (Bool.true, vg1)

def sole_pred_loop1.body (n : Aeneas.Std.I32) (t : qbe_tv.Term) (p : Aeneas.Std.I32) (x : Aeneas.Std.I32) (k : Aeneas.Std.I32) (found : Aeneas.Std.I32) (count : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × Aeneas.Std.I32 × Aeneas.Std.I32) (Aeneas.Std.I32 × Aeneas.Std.I32 × Aeneas.Std.I32)) := do
  if k < n then
    let __t_3 ← qbe_tv.term_succ t k
    let (found1, count1) ← do
      if __t_3 = p then
        let found2 := x
        let count2 := (Pion.I32.add count 1#i32)
        Aeneas.Std.Result.ok (found2, count2)
      else
        Aeneas.Std.Result.ok (found, count)
    let k1 := (Pion.I32.add k 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (k1, found1, count1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (k, found, count))

def sole_pred_loop1 (n : Aeneas.Std.I32) (t : qbe_tv.Term) (p : Aeneas.Std.I32) (x : Aeneas.Std.I32) (k : Aeneas.Std.I32) (found : Aeneas.Std.I32) (count : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × Aeneas.Std.I32 × Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun (k, found, count) => qbe_tv.sole_pred_loop1.body n t p x k found count) (k, found, count)

def sole_pred_loop0.body (nb : Aeneas.Std.I32) (f : qbe_tv.Func) (p : Aeneas.Std.I32) (x : Aeneas.Std.I32) (found : Aeneas.Std.I32) (count : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × Aeneas.Std.I32 × Aeneas.Std.I32) (Aeneas.Std.I32 × Aeneas.Std.I32 × Aeneas.Std.I32)) := do
  if x < nb then
    let __t_1 ← Pion.Array.get f.blocks x
    let t := __t_1.term
    let n ← qbe_tv.term_nsucc t
    let k := 0#i32
    let (k1, found1, count1) ← qbe_tv.sole_pred_loop1 n t p x k found count
    let x1 := (Pion.I32.add x 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (x1, found1, count1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (x, found, count))

def sole_pred_loop0 (nb : Aeneas.Std.I32) (f : qbe_tv.Func) (p : Aeneas.Std.I32) (x : Aeneas.Std.I32) (found : Aeneas.Std.I32) (count : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × Aeneas.Std.I32 × Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun (x, found, count) => qbe_tv.sole_pred_loop0.body nb f p x found count) (x, found, count)

/-- `fn:qbe_tv::sole_pred` -/
def sole_pred (f : qbe_tv.Func) (p : Aeneas.Std.I32) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  let nb ← Pion.Array.length f.blocks
  let found := (-1)#i32
  let count := 0#i32
  let x := 0#i32
  let (x1, found1, count1) ← qbe_tv.sole_pred_loop0 nb f p x found count
  Aeneas.Std.Result.ok (if count1 = 1#i32 then found1 else (-1)#i32)

/-- `fn:qbe_tv::arm_branch` -/
def arm_branch (f : qbe_tv.Func) (q : Aeneas.Std.I32) (b : Aeneas.Std.I32) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  let __t ← Pion.Array.get f.blocks q
  let __t_1 := __t.term
  match __t_1 with
  | .Jmp s =>
    if s = b then
      let __t_3 ← qbe_tv.sole_pred f q
      Aeneas.Std.Result.ok __t_3
    else
      Aeneas.Std.Result.ok (-1)#i32
  | .Jnz _ s1 s2 =>
    Aeneas.Std.Result.ok (if ((s1 == b) || (s2 == b)) then q else (-1)#i32)
  | _ =>
    Aeneas.Std.Result.ok (-1)#i32

/-- `fn:qbe_tv::phi_select` -/
def phi_select (vg : qbe_tv.ValGraph) (f : qbe_tv.Func) (vids : (Pion.Array Aeneas.Std.I32)) (b : Aeneas.Std.I32) (k : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph) := do
  let __t ← Pion.Array.get f.blocks b
  let __t_1 ← Pion.Array.get __t.phis k
  let __t_2 ← Pion.Array.length __t_1.arms
  if __t_2 ≠ 2#i32 then
    Aeneas.Std.Result.ok ((-1)#i32, vg)
  else
    let __t_3 ← Pion.Array.get f.blocks b
    let __t_4 ← Pion.Array.get __t_3.phis k
    let c := __t_4.cls
    let __t_5 ← Pion.Array.get f.blocks b
    let __t_6 ← Pion.Array.get __t_5.phis k
    let __t_7 ← Pion.Array.get __t_6.arms 0#i32
    let qa := __t_7.pred
    let __t_8 ← Pion.Array.get f.blocks b
    let __t_9 ← Pion.Array.get __t_8.phis k
    let __t_10 ← Pion.Array.get __t_9.arms 1#i32
    let qb := __t_10.pred
    let __t_11 ← Pion.Array.get f.blocks b
    let __t_12 ← Pion.Array.get __t_11.phis k
    let __t_13 ← Pion.Array.get __t_12.arms 0#i32
    let aa := __t_13.value
    let __t_14 ← Pion.Array.get f.blocks b
    let __t_15 ← Pion.Array.get __t_14.phis k
    let __t_16 ← Pion.Array.get __t_15.arms 1#i32
    let ab := __t_16.value
    if qa = qb then
      Aeneas.Std.Result.ok ((-1)#i32, vg)
    else
      let __t_17 ← qbe_tv.atom_known vids aa
      let __t_19 ← do
        if (!__t_17) then
          Aeneas.Std.Result.ok Bool.true
        else
          let __t_18 ← qbe_tv.atom_known vids ab
          Aeneas.Std.Result.ok (!__t_18)
      if __t_19 then
        Aeneas.Std.Result.ok ((-2)#i32, vg)
      else
        let d ← qbe_tv.arm_branch f qa b
        let __t_22 ← do
          if d < 0#i32 then
            Aeneas.Std.Result.ok Bool.true
          else
            let __t_21 ← qbe_tv.arm_branch f qb b
            Aeneas.Std.Result.ok (d != __t_21)
        if __t_22 then
          Aeneas.Std.Result.ok ((-1)#i32, vg)
        else
          let __t_23 ← Pion.Array.get f.blocks d
          let __t_24 := __t_23.term
          match __t_24 with
          | .Jnz cond s1 s2 =>
            if s1 = s2 then
              Aeneas.Std.Result.ok ((-1)#i32, vg)
            else
              let sa := (if qa = d then b else qa)
              let sb := (if qb = d then b else qb)
              let q1 := qa
              let a1 := aa
              let q0 := qb
              let a0 := ab
              let __s : (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.Atom × Aeneas.Std.I32 × qbe_tv.Atom)) ← do
                if (!((sa == s1) && (sb == s2))) then
                  if (!((sb == s1) && (sa == s2))) then
                    Aeneas.Std.Result.ok (.inl ((-1)#i32, vg))
                  else
                    let q11 := qb
                    let a11 := ab
                    let q01 := qa
                    let a01 := aa
                    Aeneas.Std.Result.ok (.inr (q11, a11, q01, a01))
                else
                  Aeneas.Std.Result.ok (.inr (q1, a1, q0, a0))
              match __s with
              | .inl __r => Aeneas.Std.Result.ok __r
              | .inr (q12, a12, q02, a02) =>
                let __t_26 ← qbe_tv.atom_known vids cond
                if (!__t_26) then
                  Aeneas.Std.Result.ok ((-2)#i32, vg)
                else
                  let (cv, vg1) ← qbe_tv.atom_use vg vids qbe_tv.Cls.W cond
                  let (v1, vg2) ← qbe_tv.atom_use vg1 vids c a12
                  let (v0, vg3) ← qbe_tv.atom_use vg2 vids c a02
                  if (((Decidable.decide (cv < 0#i32)) || (Decidable.decide (v1 < 0#i32))) || (Decidable.decide (v0 < 0#i32))) then
                    Aeneas.Std.Result.ok ((-1)#i32, vg3)
                  else
                    let (v, vg4) ← qbe_tv.vg_canon_sel vg3 c cv v1 v0
                    let __t_36 ← do
                      if v < 0#i32 then
                        Aeneas.Std.Result.ok Bool.true
                      else
                        let __t_35 ← qbe_tv.vid_mentions_blk vg4 v b
                        Aeneas.Std.Result.ok __t_35
                    if __t_36 then
                      Aeneas.Std.Result.ok ((-1)#i32, vg4)
                    else
                      let __t_38 ← do
                        if q12 ≠ d then
                          let __t_37 ← qbe_tv.vid_mentions_blk vg4 cv q12
                          Aeneas.Std.Result.ok __t_37
                        else
                          Aeneas.Std.Result.ok Bool.false
                      if __t_38 then
                        Aeneas.Std.Result.ok ((-1)#i32, vg4)
                      else
                        let __t_40 ← do
                          if q02 ≠ d then
                            let __t_39 ← qbe_tv.vid_mentions_blk vg4 cv q02
                            Aeneas.Std.Result.ok __t_39
                          else
                            Aeneas.Std.Result.ok Bool.false
                        if __t_40 then
                          Aeneas.Std.Result.ok ((-1)#i32, vg4)
                        else
                          Aeneas.Std.Result.ok (v, vg4)
          | _ =>
            Aeneas.Std.Result.ok ((-1)#i32, vg)

def fact_in_loop0.body (__t : Aeneas.Std.I32) (fs : (Pion.Array qbe_tv.Fact)) (vid : Aeneas.Std.I32) (zero : Bool) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Bool Aeneas.Std.I32)) := do
  if __i < __t then
    let fa ← Pion.Array.get fs __i
    if ((fa.vid == vid) && (fa.zero == zero)) then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl Bool.true))
    else
      let __i1 := (Pion.I32.add __i 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont __i1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr __i))

def fact_in_loop0 (__t : Aeneas.Std.I32) (fs : (Pion.Array qbe_tv.Fact)) (vid : Aeneas.Std.I32) (zero : Bool) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Bool Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun __i => qbe_tv.fact_in_loop0.body __t fs vid zero __i) __i

/-- `fn:qbe_tv::fact_in` -/
def fact_in (fs : (Pion.Array qbe_tv.Fact)) (vid : Aeneas.Std.I32) (zero : Bool) :
    Aeneas.Std.Result Bool := do
  let __i := 0#i32
  let __t ← Pion.Array.length fs
  let __s ← qbe_tv.fact_in_loop0 __t fs vid zero __i
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr __i1 =>
    Aeneas.Std.Result.ok Bool.false

def facts_contradict_loop0.body (__t : Aeneas.Std.I32) (fs : (Pion.Array qbe_tv.Fact)) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Bool Aeneas.Std.I32)) := do
  if __i < __t then
    let fa ← Pion.Array.get fs __i
    let __t_2 ← do
      if fa.zero then
        let __t_1 ← qbe_tv.fact_in fs fa.vid Bool.false
        Aeneas.Std.Result.ok __t_1
      else
        Aeneas.Std.Result.ok Bool.false
    if __t_2 then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl Bool.true))
    else
      let __i1 := (Pion.I32.add __i 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont __i1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr __i))

def facts_contradict_loop0 (__t : Aeneas.Std.I32) (fs : (Pion.Array qbe_tv.Fact)) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Bool Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun __i => qbe_tv.facts_contradict_loop0.body __t fs __i) __i

/-- `fn:qbe_tv::facts_contradict` -/
def facts_contradict (fs : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result Bool := do
  let __i := 0#i32
  let __t ← Pion.Array.length fs
  let __s ← qbe_tv.facts_contradict_loop0 __t fs __i
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr __i1 =>
    Aeneas.Std.Result.ok Bool.false

def facts_of_loop0.body (facts : (Pion.Array qbe_tv.Fact)) (b : Aeneas.Std.I32) (lo : Aeneas.Std.I32) (hi : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × Aeneas.Std.I32) (Aeneas.Std.I32 × Aeneas.Std.I32)) := do
  if lo < hi then
    let __t_1 ← Pion.I32.div (Pion.I32.sub hi lo) 2#i32
    let mid := (Pion.I32.add lo __t_1)
    let __t_2 ← Pion.Array.get facts mid
    if __t_2.blk < b then
      let lo1 := (Pion.I32.add mid 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (lo1, hi))
    else
      let hi1 := mid
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (lo, hi1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (lo, hi))

def facts_of_loop0 (facts : (Pion.Array qbe_tv.Fact)) (b : Aeneas.Std.I32) (lo : Aeneas.Std.I32) (hi : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun (lo, hi) => qbe_tv.facts_of_loop0.body facts b lo hi) (lo, hi)

def facts_of_loop1.body (n : Aeneas.Std.I32) (facts : (Pion.Array qbe_tv.Fact)) (b : Aeneas.Std.I32) (j : Aeneas.Std.I32) (out : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact)) (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact))) := do
  let __t_4 ← do
    if ((Decidable.decide (j >= 0#i32)) && (Decidable.decide (j < n))) then
      let __t_3 ← Pion.Array.get facts j
      Aeneas.Std.Result.ok (__t_3.blk == b)
    else
      Aeneas.Std.Result.ok Bool.false
  if __t_4 then
    let __t_5 ← Pion.Array.get facts j
    let out1 := (Pion.Array.push out __t_5)
    let j1 := (Pion.I32.add j 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (j1, out1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (j, out))

def facts_of_loop1 (n : Aeneas.Std.I32) (facts : (Pion.Array qbe_tv.Fact)) (b : Aeneas.Std.I32) (j : Aeneas.Std.I32) (out : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact)) :=
  Aeneas.Std.loop (fun (j, out) => qbe_tv.facts_of_loop1.body n facts b j out) (j, out)

/-- `fn:qbe_tv::facts_of` -/
def facts_of (facts : (Pion.Array qbe_tv.Fact)) (b : Aeneas.Std.I32) :
    Aeneas.Std.Result (Pion.Array qbe_tv.Fact) := do
  let n ← Pion.Array.length facts
  let lo := 0#i32
  let hi := n
  let (lo1, hi1) ← qbe_tv.facts_of_loop0 facts b lo hi
  let out := (Pion.Array.ofList [] : (Pion.Array qbe_tv.Fact))
  let j := lo1
  let (j1, out1) ← qbe_tv.facts_of_loop1 n facts b j out
  Aeneas.Std.Result.ok out1

/-- `fn:qbe_tv::is_cmp_node` -/
def is_cmp_node (vg : qbe_tv.ValGraph) (v : Aeneas.Std.I32) :
    Aeneas.Std.Result Bool := do
  let __t ← qbe_tv.vg_valid vg v
  if (!__t) then
    Aeneas.Std.Result.ok Bool.false
  else
    let __t_1 ← Pion.Array.get vg.nodes v
    match __t_1 with
    | .SBin _ op _ _ =>
      let __t_3 ← qbe_tv.binop_is_cmp op
      Aeneas.Std.Result.ok __t_3
    | _ =>
      Aeneas.Std.Result.ok Bool.false

/-- `fn:qbe_tv::fact_orig` -/
def fact_orig (vg : qbe_tv.ValGraph) (fs : (Pion.Array qbe_tv.Fact)) (j : Aeneas.Std.I32) (r : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph) := do
  let __t ← qbe_tv.vg_valid vg j
  if (!__t) then
    Aeneas.Std.Result.ok (r, vg)
  else
    let c ← qbe_tv.vg_cls vg j
    let __t_2 ← qbe_tv.fact_in fs j Bool.true
    if __t_2 then
      let (__t_4, vg1) ← qbe_tv.vg_konst vg c 0#u64
      Aeneas.Std.Result.ok (__t_4, vg1)
    else
      let __t_5 ← qbe_tv.fact_in fs j Bool.false
      let __t_11 ← do
        if __t_5 then
          let __t_6 ← qbe_tv.is_cmp_node vg j
          let __t_8 ← do
            if __t_6 then
              Aeneas.Std.Result.ok Bool.true
            else
              let __t_7 ← qbe_tv.is_cmp_node vg r
              Aeneas.Std.Result.ok __t_7
          if __t_8 then
            Aeneas.Std.Result.ok Bool.true
          else
            let __t_9 ← qbe_tv.is_bool_node vg r
            Aeneas.Std.Result.ok __t_9
        else
          Aeneas.Std.Result.ok Bool.false
      if __t_11 then
        let (__t_13, vg2) ← qbe_tv.vg_konst vg c 1#u64
        Aeneas.Std.Result.ok (__t_13, vg2)
      else
        Aeneas.Std.Result.ok (r, vg)

/-- `fn:qbe_tv::fact_post` -/
def fact_post (vg : qbe_tv.ValGraph) (fs : (Pion.Array qbe_tv.Fact)) (r : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph) := do
  let __t ← qbe_tv.vg_valid vg r
  if (!__t) then
    Aeneas.Std.Result.ok (r, vg)
  else
    let c ← qbe_tv.vg_cls vg r
    let __t_2 ← qbe_tv.fact_in fs r Bool.true
    if __t_2 then
      let (__t_4, vg1) ← qbe_tv.vg_konst vg c 0#u64
      Aeneas.Std.Result.ok (__t_4, vg1)
    else
      let __t_5 ← Pion.Array.get vg.nodes r
      match __t_5 with
      | .SBin _ op x y =>
        let __t_6 ← qbe_tv.binop_is_cmp op
        if __t_6 then
          let __t_7 ← qbe_tv.fact_in fs r Bool.false
          if __t_7 then
            let (__t_9, vg2) ← qbe_tv.vg_konst vg c 1#u64
            Aeneas.Std.Result.ok (__t_9, vg2)
          else
            let __t_10 ← qbe_tv.vg_is_const vg y 0#u64
            let __t_12 ← do
              if __t_10 then
                let __t_11 ← qbe_tv.fact_in fs x Bool.false
                Aeneas.Std.Result.ok __t_11
              else
                Aeneas.Std.Result.ok Bool.false
            if __t_12 then
              match op with
              | .CEq cc =>
                let __t_13 ← qbe_tv.vg_cls vg x
                if (__t_13 == cc) then
                  let (__t_15, vg3) ← qbe_tv.vg_konst vg c 0#u64
                  Aeneas.Std.Result.ok (__t_15, vg3)
                else
                  Aeneas.Std.Result.ok (r, vg)
              | .CNe cc_1 =>
                let __t_16 ← qbe_tv.vg_cls vg x
                if (__t_16 == cc_1) then
                  let (__t_18, vg4) ← qbe_tv.vg_konst vg c 1#u64
                  Aeneas.Std.Result.ok (__t_18, vg4)
                else
                  Aeneas.Std.Result.ok (r, vg)
              | _ =>
                Aeneas.Std.Result.ok (r, vg)
            else
              Aeneas.Std.Result.ok (r, vg)
        else
          Aeneas.Std.Result.ok (r, vg)
      | _ =>
        Aeneas.Std.Result.ok (r, vg)

def apply_facts_loop0.body (vg : qbe_tv.ValGraph) (i : Aeneas.Std.I32) (mark : (Pion.Array Bool)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Bool)) (Aeneas.Std.I32 × (Pion.Array Bool))) := do
  if i >= 0#i32 then
    let __t_5 ← Pion.Array.get mark i
    let mark1 ← do
      if __t_5 then
        let __t_6 ← Pion.Array.get vg.nodes i
        match __t_6 with
        | .SUn _ _ a =>
          if ((Decidable.decide (a >= 0#i32)) && (Decidable.decide (a < i))) then
            let __t_7 := a
            let mark2 ← Pion.Array.set mark __t_7 Bool.true
            Aeneas.Std.Result.ok mark2
          else
            Aeneas.Std.Result.ok mark
        | .SBin _ _ a_1 b =>
          let mark3 ← do
            if ((Decidable.decide (a_1 >= 0#i32)) && (Decidable.decide (a_1 < i))) then
              let __t_9 := a_1
              let mark4 ← Pion.Array.set mark __t_9 Bool.true
              Aeneas.Std.Result.ok mark4
            else
              Aeneas.Std.Result.ok mark
          if ((Decidable.decide (b >= 0#i32)) && (Decidable.decide (b < i))) then
            let __t_11 := b
            let mark5 ← Pion.Array.set mark3 __t_11 Bool.true
            Aeneas.Std.Result.ok mark5
          else
            Aeneas.Std.Result.ok mark3
        | _ =>
          Aeneas.Std.Result.ok mark
      else
        Aeneas.Std.Result.ok mark
    let i1 := (Pion.I32.sub i 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (i1, mark1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (i, mark))

def apply_facts_loop0 (vg : qbe_tv.ValGraph) (i : Aeneas.Std.I32) (mark : (Pion.Array Bool)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Bool)) :=
  Aeneas.Std.loop (fun (i, mark) => qbe_tv.apply_facts_loop0.body vg i mark) (i, mark)

def apply_facts_loop1.body (n0 : Aeneas.Std.I32) (mark : (Pion.Array Bool)) (fs : (Pion.Array qbe_tv.Fact)) (j : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) (memo : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.ValGraph × (Pion.Array Aeneas.Std.I32)) (Aeneas.Std.I32 × qbe_tv.ValGraph × (Pion.Array Aeneas.Std.I32))) := do
  if j < n0 then
    let __t_13 ← Pion.Array.get mark j
    let (vg1, memo1) ← do
      if __t_13 then
        let n ← Pion.Array.get vg.nodes j
        let (r, vg2) ← do
          match n with
          | .SUn c op a_2 =>
            if ((Decidable.decide (a_2 >= 0#i32)) && (Decidable.decide (a_2 < j))) then
              let __t_16 ← qbe_tv.unop_arg_cls op c
              let __t_17 ← Pion.Array.get memo a_2
              let (ua, vg3) ← qbe_tv.vg_use vg __t_16 __t_17
              let (__t_21, vg4) ← qbe_tv.vg_canon_un vg3 c op ua
              Aeneas.Std.Result.ok (__t_21, vg4)
            else
              Aeneas.Std.Result.ok (j, vg)
          | .SBin c_1 op_1 a_3 b_1 =>
            if ((((Decidable.decide (a_3 >= 0#i32)) && (Decidable.decide (a_3 < j))) && (Decidable.decide (b_1 >= 0#i32))) && (Decidable.decide (b_1 < j))) then
              let __t_23 ← qbe_tv.binop_arg_cls op_1 c_1 0#i32
              let __t_24 ← Pion.Array.get memo a_3
              let (ua_1, vg5) ← qbe_tv.vg_use vg __t_23 __t_24
              let __t_27 ← qbe_tv.binop_arg_cls op_1 c_1 1#i32
              let __t_28 ← Pion.Array.get memo b_1
              let (ub, vg6) ← qbe_tv.vg_use vg5 __t_27 __t_28
              let __t_31 ← qbe_tv.is_trapping_binop op_1
              let __t_33 ← do
                if __t_31 then
                  let __t_32 ← qbe_tv.bin_safe vg6 c_1 op_1 ua_1 ub
                  Aeneas.Std.Result.ok (!__t_32)
                else
                  Aeneas.Std.Result.ok Bool.false
              if __t_33 then
                let __t_34 ← Pion.Array.get memo a_3
                let __t_35 ← Pion.Array.get memo b_1
                let (__t_37, vg7) ← qbe_tv.vg_intern vg6 (qbe_tv.SymNode.SBin c_1 op_1 __t_34 __t_35)
                Aeneas.Std.Result.ok (__t_37, vg7)
              else
                let (__t_39, vg8) ← qbe_tv.vg_canon_bin vg6 c_1 op_1 ua_1 ub
                Aeneas.Std.Result.ok (__t_39, vg8)
            else
              Aeneas.Std.Result.ok (j, vg)
          | _ =>
            Aeneas.Std.Result.ok (j, vg)
        let (r1, vg9) ← qbe_tv.fact_orig vg2 fs j r
        let __t_44 := j
        let (__t_46, vg10) ← qbe_tv.fact_post vg9 fs r1
        let memo2 ← Pion.Array.set memo __t_44 __t_46
        Aeneas.Std.Result.ok (vg10, memo2)
      else
        Aeneas.Std.Result.ok (vg, memo)
    let j1 := (Pion.I32.add j 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (j1, vg1, memo1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (j, vg, memo))

def apply_facts_loop1 (n0 : Aeneas.Std.I32) (mark : (Pion.Array Bool)) (fs : (Pion.Array qbe_tv.Fact)) (j : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) (memo : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph × (Pion.Array Aeneas.Std.I32)) :=
  Aeneas.Std.loop (fun (j, vg, memo) => qbe_tv.apply_facts_loop1.body n0 mark fs j vg memo) (j, vg, memo)

/-- `fn:qbe_tv::apply_facts` -/
def apply_facts (vg : qbe_tv.ValGraph) (fs : (Pion.Array qbe_tv.Fact)) (v : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph) := do
  let __t ← qbe_tv.vg_valid vg v
  let __t_2 ← do
    if (!__t) then
      Aeneas.Std.Result.ok Bool.true
    else
      let __t_1 ← Pion.Array.length fs
      Aeneas.Std.Result.ok (__t_1 == 0#i32)
  if __t_2 then
    Aeneas.Std.Result.ok (v, vg)
  else
    let n0 := (Pion.I32.add v 1#i32)
    let mark := (Pion.Array.make n0 Bool.false : (Pion.Array Bool))
    let __t_3 := v
    let mark1 ← Pion.Array.set mark __t_3 Bool.true
    let i := v
    let (i1, mark2) ← qbe_tv.apply_facts_loop0 vg i mark1
    let memo := (Pion.Array.make n0 (-1)#i32 : (Pion.Array Aeneas.Std.I32))
    let j := 0#i32
    let (j1, vg1, memo1) ← qbe_tv.apply_facts_loop1 n0 mark2 fs j vg memo
    let __t_48 ← Pion.Array.get memo1 v
    Aeneas.Std.Result.ok (__t_48, vg1)

/-- `fn:qbe_tv::edge_dead` -/
def edge_dead (vg : qbe_tv.ValGraph) (f : qbe_tv.Func) (info : qbe_tv.FnInfo) (vids : (Pion.Array Aeneas.Std.I32)) (facts : (Pion.Array qbe_tv.Fact)) (p : Aeneas.Std.I32) (b : Aeneas.Std.I32) :
    Aeneas.Std.Result (Bool × qbe_tv.ValGraph) := do
  let __t_1 ← do
    if ((Decidable.decide (p < 0#i32)) || (Decidable.decide (p >= info.nb))) then
      Aeneas.Std.Result.ok Bool.true
    else
      let __t ← Pion.Array.get info.reach p
      Aeneas.Std.Result.ok (!__t)
  if __t_1 then
    Aeneas.Std.Result.ok (Bool.true, vg)
  else
    let fs ← qbe_tv.facts_of facts p
    let __t_3 ← qbe_tv.facts_contradict fs
    if __t_3 then
      Aeneas.Std.Result.ok (Bool.true, vg)
    else
      let __t_4 ← Pion.Array.get f.blocks p
      let __t_5 := __t_4.term
      match __t_5 with
      | .Jnz c s1 s2 =>
        let __t_7 ← do
          if s1 ≠ s2 then
            let __t_6 ← qbe_tv.atom_known vids c
            Aeneas.Std.Result.ok __t_6
          else
            Aeneas.Std.Result.ok Bool.false
        if __t_7 then
          let (cv0, vg1) ← qbe_tv.atom_use vg vids qbe_tv.Cls.W c
          let (cv, vg2) ← qbe_tv.apply_facts vg1 fs cv0
          let __t_12 ← qbe_tv.vg_const vg2 cv
          match __t_12 with
          | .some x =>
            Aeneas.Std.Result.ok (((if x ≠ 0#u64 then s1 else s2) != b), vg2)
          | .none =>
            Aeneas.Std.Result.ok (Bool.false, vg2)
        else
          Aeneas.Std.Result.ok (Bool.false, vg)
      | _ =>
        Aeneas.Std.Result.ok (Bool.false, vg)

def phi_fold_loop0.body (n : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (k : Aeneas.Std.I32) (d : Aeneas.Std.I32) (info : qbe_tv.FnInfo) (vids : (Pion.Array Aeneas.Std.I32)) (facts : (Pion.Array qbe_tv.Fact)) (c : qbe_tv.Cls) (j : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) (cand : Aeneas.Std.I32) (same : Bool) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.ValGraph × Aeneas.Std.I32 × Bool) (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph × Aeneas.Std.I32 × Bool))) := do
  if j < n then
    let __t_7 ← Pion.Array.get f.blocks b
    let __t_8 ← Pion.Array.get __t_7.phis k
    let __t_9 ← Pion.Array.get __t_8.arms j
    let a := __t_9.value
    let __t_10 ← Pion.Array.get f.blocks b
    let __t_11 ← Pion.Array.get __t_10.phis k
    let __t_12 ← Pion.Array.get __t_11.arms j
    let p := __t_12.pred
    let __t_13 ← qbe_tv.is_self_arm a d
    let (__t_16, vg1) ← do
      if (!__t_13) then
        let (__t_15, vg2) ← qbe_tv.edge_dead vg f info vids facts p b
        Aeneas.Std.Result.ok ((!__t_15), vg2)
      else
        Aeneas.Std.Result.ok (Bool.false, vg)
    let __s : (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph) (qbe_tv.ValGraph × Aeneas.Std.I32 × Bool)) ← do
      if __t_16 then
        let (v, vg3) ← qbe_tv.atom_use vg1 vids c a
        if v < 0#i32 then
          Aeneas.Std.Result.ok (.inl ((-2)#i32, vg3))
        else
          if cand < 0#i32 then
            let cand1 := v
            Aeneas.Std.Result.ok (.inr (vg3, cand1, same))
          else
            if v ≠ cand then
              let same1 := Bool.false
              Aeneas.Std.Result.ok (.inr (vg3, cand, same1))
            else
              Aeneas.Std.Result.ok (.inr (vg3, cand, same))
      else
        Aeneas.Std.Result.ok (.inr (vg1, cand, same))
    match __s with
    | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
    | .inr (vg4, cand2, same2) =>
      let j1 := (Pion.I32.add j 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (j1, vg4, cand2, same2))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (j, vg, cand, same)))

def phi_fold_loop0 (n : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (k : Aeneas.Std.I32) (d : Aeneas.Std.I32) (info : qbe_tv.FnInfo) (vids : (Pion.Array Aeneas.Std.I32)) (facts : (Pion.Array qbe_tv.Fact)) (c : qbe_tv.Cls) (j : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) (cand : Aeneas.Std.I32) (same : Bool) :
    Aeneas.Std.Result (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph × Aeneas.Std.I32 × Bool)) :=
  Aeneas.Std.loop (fun (j, vg, cand, same) => qbe_tv.phi_fold_loop0.body n f b k d info vids facts c j vg cand same) (j, vg, cand, same)

/-- `fn:qbe_tv::phi_fold` -/
def phi_fold (vg : qbe_tv.ValGraph) (f : qbe_tv.Func) (info : qbe_tv.FnInfo) (vids : (Pion.Array Aeneas.Std.I32)) (facts : (Pion.Array qbe_tv.Fact)) (b : Aeneas.Std.I32) (k : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph) := do
  let __t ← Pion.Array.get f.blocks b
  let __t_1 ← Pion.Array.get __t.phis k
  let d := __t_1.dst
  let __t_2 ← Pion.Array.get f.blocks b
  let __t_3 ← Pion.Array.get __t_2.phis k
  let c := __t_3.cls
  let __t_4 ← Pion.Array.get f.blocks b
  let __t_5 ← Pion.Array.get __t_4.phis k
  let n ← Pion.Array.length __t_5.arms
  let cand := (-1)#i32
  let same := Bool.true
  let j := 0#i32
  let __s ← qbe_tv.phi_fold_loop0 n f b k d info vids facts c j vg cand same
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr (j1, vg1, cand1, same1) =>
    if (same1 && (Decidable.decide (cand1 >= 0#i32))) then
      let __t_19 ← qbe_tv.vid_mentions_blk vg1 cand1 b
      let __t_20 := (!__t_19)
      Aeneas.Std.Result.ok ((if __t_20 then cand1 else (-1)#i32), vg1)
    else
      let __t_201 := Bool.false
      Aeneas.Std.Result.ok ((if __t_201 then cand1 else (-1)#i32), vg1)

/-- `fn:qbe_tv::phi_is_01` -/
def phi_is_01 (vg : qbe_tv.ValGraph) (f : qbe_tv.Func) (vids : (Pion.Array Aeneas.Std.I32)) (b : Aeneas.Std.I32) (k : Aeneas.Std.I32) :
    Aeneas.Std.Result (Bool × qbe_tv.ValGraph) := do
  let __t ← Pion.Array.get f.blocks b
  let __t_1 ← Pion.Array.get __t.phis k
  let __t_2 ← Pion.Array.length __t_1.arms
  if __t_2 ≠ 2#i32 then
    Aeneas.Std.Result.ok (Bool.false, vg)
  else
    let __t_3 ← Pion.Array.get f.blocks b
    let __t_4 ← Pion.Array.get __t_3.phis k
    let c := __t_4.cls
    let __t_5 ← Pion.Array.get f.blocks b
    let __t_6 ← Pion.Array.get __t_5.phis k
    let __t_7 ← Pion.Array.get __t_6.arms 0#i32
    let a0 := __t_7.value
    let __t_8 ← Pion.Array.get f.blocks b
    let __t_9 ← Pion.Array.get __t_8.phis k
    let __t_10 ← Pion.Array.get __t_9.arms 1#i32
    let a1 := __t_10.value
    let __t_11 ← qbe_tv.atom_known vids a0
    let __t_13 ← do
      if (!__t_11) then
        Aeneas.Std.Result.ok Bool.true
      else
        let __t_12 ← qbe_tv.atom_known vids a1
        Aeneas.Std.Result.ok (!__t_12)
    if __t_13 then
      Aeneas.Std.Result.ok (Bool.false, vg)
    else
      let (v0, vg1) ← qbe_tv.atom_use vg vids c a0
      let (v1, vg2) ← qbe_tv.atom_use vg1 vids c a1
      let __t_18 ← qbe_tv.vg_is_const vg2 v0 1#u64
      let __t_20 ← do
        if __t_18 then
          let __t_19 ← qbe_tv.vg_is_const vg2 v1 0#u64
          Aeneas.Std.Result.ok __t_19
        else
          Aeneas.Std.Result.ok Bool.false
      if __t_20 then
        Aeneas.Std.Result.ok (Bool.true, vg2)
      else
        let __t_21 ← qbe_tv.vg_is_const vg2 v0 0#u64
        if __t_21 then
          let __t_22 ← qbe_tv.vg_is_const vg2 v1 1#u64
          Aeneas.Std.Result.ok (__t_22, vg2)
        else
          Aeneas.Std.Result.ok (Bool.false, vg2)

def phi_try_loop0.body (k : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (c : qbe_tv.Cls) (vids : (Pion.Array Aeneas.Std.I32)) (k1 : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.ValGraph) (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph))) := do
  if k1 < k then
    let __t_16 ← Pion.Array.get f.blocks b
    let __t_17 ← Pion.Array.get __t_16.phis k1
    let d1 := __t_17.dst
    let __t_18 ← Pion.Array.get f.blocks b
    let __t_19 ← Pion.Array.get __t_18.phis k1
    let __t_21 ← do
      if (__t_19.cls == c) then
        let __t_20 ← Pion.Array.get vids d1
        Aeneas.Std.Result.ok (Decidable.decide (__t_20 >= 0#i32))
      else
        Aeneas.Std.Result.ok Bool.false
    let (__t_24, vg1) ← do
      if __t_21 then
        let (__t_23, vg2) ← qbe_tv.phis_same_args vg f vids b k1 k
        Aeneas.Std.Result.ok (__t_23, vg2)
      else
        Aeneas.Std.Result.ok (Bool.false, vg)
    if __t_24 then
      let __t_25 ← Pion.Array.get vids d1
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (__t_25, vg1)))
    else
      let k11 := (Pion.I32.add k1 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (k11, vg1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (k1, vg)))

def phi_try_loop0 (k : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (c : qbe_tv.Cls) (vids : (Pion.Array Aeneas.Std.I32)) (k1 : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph)) :=
  Aeneas.Std.loop (fun (k1, vg) => qbe_tv.phi_try_loop0.body k f b c vids k1 vg) (k1, vg)

/-- `fn:qbe_tv::phi_try` -/
def phi_try (vg : qbe_tv.ValGraph) (f : qbe_tv.Func) (info : qbe_tv.FnInfo) (vids : (Pion.Array Aeneas.Std.I32)) (facts : (Pion.Array qbe_tv.Fact)) (gen : (Pion.Array Bool)) (b : Aeneas.Std.I32) (k : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph) := do
  let __t ← Pion.Array.get f.blocks b
  let __t_1 ← Pion.Array.get __t.phis k
  let c := __t_1.cls
  let (fold, vg1) ← qbe_tv.phi_fold vg f info vids facts b k
  if fold = (-2)#i32 then
    Aeneas.Std.Result.ok ((-1)#i32, vg1)
  else
    if fold >= 0#i32 then
      Aeneas.Std.Result.ok (fold, vg1)
    else
      let __t_4 ← Pion.Array.get f.blocks b
      let __t_5 ← Pion.Array.get __t_4.phis k
      let d := __t_5.dst
      let __t_7 ← do
        if d >= 0#i32 then
          let __t_6 ← Pion.Array.length gen
          Aeneas.Std.Result.ok (Decidable.decide (d < __t_6))
        else
          Aeneas.Std.Result.ok Bool.false
      let __t_9 ← do
        if __t_7 then
          let __t_8 ← Pion.Array.get gen d
          Aeneas.Std.Result.ok __t_8
        else
          Aeneas.Std.Result.ok Bool.false
      let (__t_12, vg2) ← do
        if __t_9 then
          Aeneas.Std.Result.ok (Bool.true, vg1)
        else
          let (__t_11, vg3) ← qbe_tv.phi_is_01 vg1 f vids b k
          Aeneas.Std.Result.ok (__t_11, vg3)
      let (sel, vg4) ← do
        if __t_12 then
          let (__t_14, vg5) ← qbe_tv.phi_select vg2 f vids b k
          Aeneas.Std.Result.ok (__t_14, vg5)
        else
          Aeneas.Std.Result.ok ((-1)#i32, vg2)
      if sel = (-2)#i32 then
        Aeneas.Std.Result.ok ((-1)#i32, vg4)
      else
        if sel >= 0#i32 then
          Aeneas.Std.Result.ok (sel, vg4)
        else
          let k1 := 0#i32
          let __s ← qbe_tv.phi_try_loop0 k f b c vids k1 vg4
          match __s with
          | .inl __r => Aeneas.Std.Result.ok __r
          | .inr (k11, vg6) =>
            let (__t_27, vg7) ← qbe_tv.vg_intern vg6 (qbe_tv.SymNode.SPhi c b k)
            Aeneas.Std.Result.ok (__t_27, vg7)

def src_vids_loop2.body (np : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (info : qbe_tv.FnInfo) (facts : (Pion.Array qbe_tv.Fact)) (gen : (Pion.Array Bool)) (k : Aeneas.Std.I32) (vids : (Pion.Array Aeneas.Std.I32)) (vg : qbe_tv.ValGraph) (progress : Bool) (pend_b : Aeneas.Std.I32) (pend_k : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × qbe_tv.ValGraph × Bool × Aeneas.Std.I32 × Aeneas.Std.I32) (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × qbe_tv.ValGraph × Bool × Aeneas.Std.I32 × Aeneas.Std.I32)) := do
  if k < np then
    let __t_2 ← Pion.Array.get f.blocks b
    let __t_3 ← Pion.Array.get __t_2.phis k
    let d := __t_3.dst
    let __t_4 ← Pion.Array.get vids d
    let (vg1, vids1, progress1, pend_b1, pend_k1) ← do
      if __t_4 < 0#i32 then
        let (r, vg2) ← qbe_tv.phi_try vg f info vids facts gen b k
        if r >= 0#i32 then
          let __t_7 := d
          let vids2 ← Pion.Array.set vids __t_7 r
          let progress2 := Bool.true
          Aeneas.Std.Result.ok (vg2, vids2, progress2, pend_b, pend_k)
        else
          if pend_b < 0#i32 then
            let pend_b2 := b
            let pend_k2 := k
            Aeneas.Std.Result.ok (vg2, vids, progress, pend_b2, pend_k2)
          else
            Aeneas.Std.Result.ok (vg2, vids, progress, pend_b, pend_k)
      else
        Aeneas.Std.Result.ok (vg, vids, progress, pend_b, pend_k)
    let k1 := (Pion.I32.add k 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (k1, vids1, vg1, progress1, pend_b1, pend_k1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (k, vids, vg, progress, pend_b, pend_k))

def src_vids_loop2 (np : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (info : qbe_tv.FnInfo) (facts : (Pion.Array qbe_tv.Fact)) (gen : (Pion.Array Bool)) (k : Aeneas.Std.I32) (vids : (Pion.Array Aeneas.Std.I32)) (vg : qbe_tv.ValGraph) (progress : Bool) (pend_b : Aeneas.Std.I32) (pend_k : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × qbe_tv.ValGraph × Bool × Aeneas.Std.I32 × Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun (k, vids, vg, progress, pend_b, pend_k) => qbe_tv.src_vids_loop2.body np f b info facts gen k vids vg progress pend_b pend_k) (k, vids, vg, progress, pend_b, pend_k)

def src_vids_loop3.body (ni : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (i : Aeneas.Std.I32) (vids : (Pion.Array Aeneas.Std.I32)) (vg : qbe_tv.ValGraph) (progress : Bool) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × qbe_tv.ValGraph × Bool) (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × qbe_tv.ValGraph × Bool)) := do
  if i < ni then
    let __t_11 ← Pion.Array.get f.blocks b
    let __t_12 ← Pion.Array.get __t_11.insts i
    let d_1 ← qbe_tv.inst_dst __t_12
    let __t_15 ← do
      if d_1 >= 0#i32 then
        let __t_14 ← Pion.Array.get vids d_1
        Aeneas.Std.Result.ok (Decidable.decide (__t_14 < 0#i32))
      else
        Aeneas.Std.Result.ok Bool.false
    let __t_19 ← do
      if __t_15 then
        let __t_16 ← Pion.Array.get f.blocks b
        let __t_17 ← Pion.Array.get __t_16.insts i
        let __t_18 ← qbe_tv.operands_known vids __t_17
        Aeneas.Std.Result.ok __t_18
      else
        Aeneas.Std.Result.ok Bool.false
    let (vg1, vids1, progress1) ← do
      if __t_19 then
        let __t_20 ← Pion.Array.get f.blocks b
        let __t_21 ← Pion.Array.get __t_20.insts i
        let (v, vg2) ← qbe_tv.eval_inst vg vids __t_21 b i Bool.true
        if v >= 0#i32 then
          let __t_24 := d_1
          let vids2 ← Pion.Array.set vids __t_24 v
          let progress2 := Bool.true
          Aeneas.Std.Result.ok (vg2, vids2, progress2)
        else
          Aeneas.Std.Result.ok (vg2, vids, progress)
      else
        Aeneas.Std.Result.ok (vg, vids, progress)
    let i1 := (Pion.I32.add i 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (i1, vids1, vg1, progress1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (i, vids, vg, progress))

def src_vids_loop3 (ni : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (i : Aeneas.Std.I32) (vids : (Pion.Array Aeneas.Std.I32)) (vg : qbe_tv.ValGraph) (progress : Bool) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × qbe_tv.ValGraph × Bool) :=
  Aeneas.Std.loop (fun (i, vids, vg, progress) => qbe_tv.src_vids_loop3.body ni f b i vids vg progress) (i, vids, vg, progress)

def src_vids_loop1.body (nb : Aeneas.Std.I32) (f : qbe_tv.Func) (info : qbe_tv.FnInfo) (facts : (Pion.Array qbe_tv.Fact)) (gen : (Pion.Array Bool)) (b : Aeneas.Std.I32) (vids : (Pion.Array Aeneas.Std.I32)) (vg : qbe_tv.ValGraph) (progress : Bool) (pend_b : Aeneas.Std.I32) (pend_k : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × qbe_tv.ValGraph × Bool × Aeneas.Std.I32 × Aeneas.Std.I32) (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × qbe_tv.ValGraph × Bool × Aeneas.Std.I32 × Aeneas.Std.I32)) := do
  if b < nb then
    let __t ← Pion.Array.get f.blocks b
    let np ← Pion.Array.length __t.phis
    let k := 0#i32
    let (k1, vids1, vg1, progress1, pend_b1, pend_k1) ← qbe_tv.src_vids_loop2 np f b info facts gen k vids vg progress pend_b pend_k
    let __t_9 ← Pion.Array.get f.blocks b
    let ni ← Pion.Array.length __t_9.insts
    let i := 0#i32
    let (i1, vids2, vg2, progress2) ← qbe_tv.src_vids_loop3 ni f b i vids1 vg1 progress1
    let b1 := (Pion.I32.add b 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (b1, vids2, vg2, progress2, pend_b1, pend_k1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (b, vids, vg, progress, pend_b, pend_k))

def src_vids_loop1 (nb : Aeneas.Std.I32) (f : qbe_tv.Func) (info : qbe_tv.FnInfo) (facts : (Pion.Array qbe_tv.Fact)) (gen : (Pion.Array Bool)) (b : Aeneas.Std.I32) (vids : (Pion.Array Aeneas.Std.I32)) (vg : qbe_tv.ValGraph) (progress : Bool) (pend_b : Aeneas.Std.I32) (pend_k : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × qbe_tv.ValGraph × Bool × Aeneas.Std.I32 × Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun (b, vids, vg, progress, pend_b, pend_k) => qbe_tv.src_vids_loop1.body nb f info facts gen b vids vg progress pend_b pend_k) (b, vids, vg, progress, pend_b, pend_k)

def src_vids_loop0.body (limit : Aeneas.Std.I32) (nb : Aeneas.Std.I32) (f : qbe_tv.Func) (info : qbe_tv.FnInfo) (facts : (Pion.Array qbe_tv.Fact)) (gen : (Pion.Array Bool)) (rounds : Aeneas.Std.I32) (vids : (Pion.Array Aeneas.Std.I32)) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × qbe_tv.ValGraph) (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × qbe_tv.ValGraph)) := do
  if rounds < limit then
    let rounds1 := (Pion.I32.add rounds 1#i32)
    let progress := Bool.false
    let pend_b := (-1)#i32
    let pend_k := (-1)#i32
    let b := 0#i32
    let (b1, vids1, vg1, progress1, pend_b1, pend_k1) ← qbe_tv.src_vids_loop1 nb f info facts gen b vids vg progress pend_b pend_k
    if (!progress1) then
      if pend_b1 < 0#i32 then
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (rounds1, vids1, vg1))
      else
        let __t_26 ← Pion.Array.get f.blocks pend_b1
        let __t_27 ← Pion.Array.get __t_26.phis pend_k1
        let d_2 := __t_27.dst
        let __t_28 ← Pion.Array.get f.blocks pend_b1
        let __t_29 ← Pion.Array.get __t_28.phis pend_k1
        let c := __t_29.cls
        let __t_30 := d_2
        let (__t_32, vg2) ← qbe_tv.vg_intern vg1 (qbe_tv.SymNode.SPhi c pend_b1 pend_k1)
        let vids2 ← Pion.Array.set vids1 __t_30 __t_32
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (rounds1, vids2, vg2))
    else
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (rounds1, vids1, vg1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (rounds, vids, vg))

def src_vids_loop0 (limit : Aeneas.Std.I32) (nb : Aeneas.Std.I32) (f : qbe_tv.Func) (info : qbe_tv.FnInfo) (facts : (Pion.Array qbe_tv.Fact)) (gen : (Pion.Array Bool)) (rounds : Aeneas.Std.I32) (vids : (Pion.Array Aeneas.Std.I32)) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × qbe_tv.ValGraph) :=
  Aeneas.Std.loop (fun (rounds, vids, vg) => qbe_tv.src_vids_loop0.body limit nb f info facts gen rounds vids vg) (rounds, vids, vg)

/-- `fn:qbe_tv::src_vids` -/
def src_vids (vg : qbe_tv.ValGraph) (f : qbe_tv.Func) (info : qbe_tv.FnInfo) (facts : (Pion.Array qbe_tv.Fact)) (gen : (Pion.Array Bool)) :
    Aeneas.Std.Result ((Pion.Array Aeneas.Std.I32) × qbe_tv.ValGraph) := do
  let nt := info.nt
  let nb := info.nb
  let vids := (Pion.Array.make nt (-1)#i32 : (Pion.Array Aeneas.Std.I32))
  let limit := (Pion.I32.add (Pion.I32.add (Pion.I32.mul 2#i32 nt) nb) 4#i32)
  let rounds := 0#i32
  let (rounds1, vids1, vg1) ← qbe_tv.src_vids_loop0 limit nb f info facts gen rounds vids vg
  Aeneas.Std.Result.ok (vids1, vg1)

def rev_postorder_loop0.body (f : qbe_tv.Func) (nb : Aeneas.Std.I32) (stk_b : (Pion.Array Aeneas.Std.I32)) (stk_k : (Pion.Array Aeneas.Std.I32)) (seen : (Pion.Array Bool)) (post : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow ((Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32) × (Pion.Array Bool) × (Pion.Array Aeneas.Std.I32)) ((Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32) × (Pion.Array Bool) × (Pion.Array Aeneas.Std.I32))) := do
  let __t_1 ← Pion.Array.length stk_b
  if __t_1 > 0#i32 then
    let __t_2 ← Pion.Array.length stk_b
    let top := (Pion.I32.sub __t_2 1#i32)
    let b ← Pion.Array.get stk_b top
    let k ← Pion.Array.get stk_k top
    let __t_5 ← Pion.Array.get f.blocks b
    let tm := __t_5.term
    let __t_6 ← qbe_tv.term_nsucc tm
    if k < __t_6 then
      let __t_7 := top
      let stk_k1 ← Pion.Array.set stk_k __t_7 (Pion.I32.add k 1#i32)
      let s ← qbe_tv.term_succ tm k
      let __t_11 ← do
        if ((Decidable.decide (s >= 0#i32)) && (Decidable.decide (s < nb))) then
          let __t_10 ← Pion.Array.get seen s
          Aeneas.Std.Result.ok (!__t_10)
        else
          Aeneas.Std.Result.ok Bool.false
      if __t_11 then
        let __t_12 := s
        let seen1 ← Pion.Array.set seen __t_12 Bool.true
        let stk_b1 := (Pion.Array.push stk_b s)
        let stk_k2 := (Pion.Array.push stk_k1 0#i32)
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (stk_b1, stk_k2, seen1, post))
      else
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (stk_b, stk_k1, seen, post))
    else
      let post1 := (Pion.Array.push post b)
      let __t_14 := (Pion.Array.pop stk_b)
      let stk_b2 := __t_14.2
      let __u := __t_14.1
      let __t_15 := (Pion.Array.pop stk_k)
      let stk_k3 := __t_15.2
      let __u_1 := __t_15.1
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (stk_b2, stk_k3, seen, post1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (stk_b, stk_k, seen, post))

def rev_postorder_loop0 (f : qbe_tv.Func) (nb : Aeneas.Std.I32) (stk_b : (Pion.Array Aeneas.Std.I32)) (stk_k : (Pion.Array Aeneas.Std.I32)) (seen : (Pion.Array Bool)) (post : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result ((Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32) × (Pion.Array Bool) × (Pion.Array Aeneas.Std.I32)) :=
  Aeneas.Std.loop (fun (stk_b, stk_k, seen, post) => qbe_tv.rev_postorder_loop0.body f nb stk_b stk_k seen post) (stk_b, stk_k, seen, post)

def rev_postorder_loop1.body (n : Aeneas.Std.I32) (post : (Pion.Array Aeneas.Std.I32)) (i : Aeneas.Std.I32) (rpo : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32))) := do
  if i < n then
    let __t_17 := i
    let __t_18 ← Pion.Array.get post (Pion.I32.sub (Pion.I32.sub n 1#i32) i)
    let rpo1 ← Pion.Array.set rpo __t_17 __t_18
    let i1 := (Pion.I32.add i 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (i1, rpo1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (i, rpo))

def rev_postorder_loop1 (n : Aeneas.Std.I32) (post : (Pion.Array Aeneas.Std.I32)) (i : Aeneas.Std.I32) (rpo : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) :=
  Aeneas.Std.loop (fun (i, rpo) => qbe_tv.rev_postorder_loop1.body n post i rpo) (i, rpo)

/-- `fn:qbe_tv::rev_postorder` -/
def rev_postorder (f : qbe_tv.Func) (nb : Aeneas.Std.I32) :
    Aeneas.Std.Result (Pion.Array Aeneas.Std.I32) := do
  let post := (Pion.Array.ofList [] : (Pion.Array Aeneas.Std.I32))
  if nb <= 0#i32 then
    Aeneas.Std.Result.ok post
  else
    let seen := (Pion.Array.make nb Bool.false : (Pion.Array Bool))
    let stk_b := (Pion.Array.ofList [0#i32] : (Pion.Array Aeneas.Std.I32))
    let stk_k := (Pion.Array.ofList [0#i32] : (Pion.Array Aeneas.Std.I32))
    let seen1 ← Pion.Array.set seen 0#i32 Bool.true
    let (stk_b1, stk_k1, seen2, post1) ← qbe_tv.rev_postorder_loop0 f nb stk_b stk_k seen1 post
    let n ← Pion.Array.length post1
    let rpo := (Pion.Array.make n 0#i32 : (Pion.Array Aeneas.Std.I32))
    let i := 0#i32
    let (i1, rpo1) ← qbe_tv.rev_postorder_loop1 n post1 i rpo
    Aeneas.Std.Result.ok rpo1

def idom_meet_loop1.body (num : (Pion.Array Aeneas.Std.I32)) (y : Aeneas.Std.I32) (idom : (Pion.Array Aeneas.Std.I32)) (x : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 Aeneas.Std.I32) := do
  let __t_1 ← Pion.Array.get num x
  let __t_2 ← Pion.Array.get num y
  if __t_1 > __t_2 then
    let x1 ← Pion.Array.get idom x
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont x1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done x)

def idom_meet_loop1 (num : (Pion.Array Aeneas.Std.I32)) (y : Aeneas.Std.I32) (idom : (Pion.Array Aeneas.Std.I32)) (x : Aeneas.Std.I32) :
    Aeneas.Std.Result Aeneas.Std.I32 :=
  Aeneas.Std.loop (fun x => qbe_tv.idom_meet_loop1.body num y idom x) x

def idom_meet_loop2.body (num : (Pion.Array Aeneas.Std.I32)) (x : Aeneas.Std.I32) (idom : (Pion.Array Aeneas.Std.I32)) (y : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 Aeneas.Std.I32) := do
  let __t_4 ← Pion.Array.get num y
  let __t_5 ← Pion.Array.get num x
  if __t_4 > __t_5 then
    let y1 ← Pion.Array.get idom y
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont y1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done y)

def idom_meet_loop2 (num : (Pion.Array Aeneas.Std.I32)) (x : Aeneas.Std.I32) (idom : (Pion.Array Aeneas.Std.I32)) (y : Aeneas.Std.I32) :
    Aeneas.Std.Result Aeneas.Std.I32 :=
  Aeneas.Std.loop (fun y => qbe_tv.idom_meet_loop2.body num x idom y) y

def idom_meet_loop0.body (num : (Pion.Array Aeneas.Std.I32)) (idom : (Pion.Array Aeneas.Std.I32)) (x : Aeneas.Std.I32) (y : Aeneas.Std.I32) (fuel : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × Aeneas.Std.I32 × Aeneas.Std.I32) (Aeneas.Std.I32 × Aeneas.Std.I32 × Aeneas.Std.I32)) := do
  if ((x != y) && (Decidable.decide (fuel > 0#i32))) then
    let fuel1 := (Pion.I32.sub fuel 1#i32)
    let x1 ← qbe_tv.idom_meet_loop1 num y idom x
    let y1 ← qbe_tv.idom_meet_loop2 num x1 idom y
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (x1, y1, fuel1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (x, y, fuel))

def idom_meet_loop0 (num : (Pion.Array Aeneas.Std.I32)) (idom : (Pion.Array Aeneas.Std.I32)) (x : Aeneas.Std.I32) (y : Aeneas.Std.I32) (fuel : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × Aeneas.Std.I32 × Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun (x, y, fuel) => qbe_tv.idom_meet_loop0.body num idom x y fuel) (x, y, fuel)

/-- `fn:qbe_tv::idom_meet` -/
def idom_meet (idom : (Pion.Array Aeneas.Std.I32)) (num : (Pion.Array Aeneas.Std.I32)) (a : Aeneas.Std.I32) (b : Aeneas.Std.I32) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  let x := a
  let y := b
  let __t ← Pion.Array.length idom
  let fuel := (Pion.I32.add (Pion.I32.mul 4#i32 __t) 4#i32)
  let (x1, y1, fuel1) ← qbe_tv.idom_meet_loop0 num idom x y fuel
  Aeneas.Std.Result.ok x1

def compute_idom_loop0.body (n : Aeneas.Std.I32) (rpo : (Pion.Array Aeneas.Std.I32)) (i : Aeneas.Std.I32) (num : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32))) := do
  if i < n then
    let __t_2 ← Pion.Array.get rpo i
    let __t_3 := __t_2
    let num1 ← Pion.Array.set num __t_3 i
    let i1 := (Pion.I32.add i 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (i1, num1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (i, num))

def compute_idom_loop0 (n : Aeneas.Std.I32) (rpo : (Pion.Array Aeneas.Std.I32)) (i : Aeneas.Std.I32) (num : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) :=
  Aeneas.Std.loop (fun (i, num) => qbe_tv.compute_idom_loop0.body n rpo i num) (i, num)

def compute_idom_loop2.body (ns : Aeneas.Std.I32) (tm : qbe_tv.Term) (nb : Aeneas.Std.I32) (y : Aeneas.Std.I32) (k : Aeneas.Std.I32) (pfrom : (Pion.Array Aeneas.Std.I32)) (phead : (Pion.Array Aeneas.Std.I32)) (pnext : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32)) (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32))) := do
  if k < ns then
    let s ← qbe_tv.term_succ tm k
    let (pfrom1, pnext1, phead1) ← do
      if ((Decidable.decide (s >= 0#i32)) && (Decidable.decide (s < nb))) then
        let pfrom2 := (Pion.Array.push pfrom y)
        let __t_9 ← Pion.Array.get phead s
        let pnext2 := (Pion.Array.push pnext __t_9)
        let __t_10 := s
        let __t_11 ← Pion.Array.length pfrom2
        let phead2 ← Pion.Array.set phead __t_10 (Pion.I32.sub __t_11 1#i32)
        Aeneas.Std.Result.ok (pfrom2, pnext2, phead2)
      else
        Aeneas.Std.Result.ok (pfrom, pnext, phead)
    let k1 := (Pion.I32.add k 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (k1, pfrom1, phead1, pnext1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (k, pfrom, phead, pnext))

def compute_idom_loop2 (ns : Aeneas.Std.I32) (tm : qbe_tv.Term) (nb : Aeneas.Std.I32) (y : Aeneas.Std.I32) (k : Aeneas.Std.I32) (pfrom : (Pion.Array Aeneas.Std.I32)) (phead : (Pion.Array Aeneas.Std.I32)) (pnext : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32)) :=
  Aeneas.Std.loop (fun (k, pfrom, phead, pnext) => qbe_tv.compute_idom_loop2.body ns tm nb y k pfrom phead pnext) (k, pfrom, phead, pnext)

def compute_idom_loop1.body (nb : Aeneas.Std.I32) (num : (Pion.Array Aeneas.Std.I32)) (f : qbe_tv.Func) (y : Aeneas.Std.I32) (pfrom : (Pion.Array Aeneas.Std.I32)) (phead : (Pion.Array Aeneas.Std.I32)) (pnext : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32)) (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32))) := do
  if y < nb then
    let __t_5 ← Pion.Array.get num y
    let (pfrom1, pnext1, phead1) ← do
      if __t_5 >= 0#i32 then
        let __t_6 ← Pion.Array.get f.blocks y
        let tm := __t_6.term
        let ns ← qbe_tv.term_nsucc tm
        let k := 0#i32
        let (k1, pfrom2, phead2, pnext2) ← qbe_tv.compute_idom_loop2 ns tm nb y k pfrom phead pnext
        Aeneas.Std.Result.ok (pfrom2, pnext2, phead2)
      else
        Aeneas.Std.Result.ok (pfrom, pnext, phead)
    let y1 := (Pion.I32.add y 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (y1, pfrom1, phead1, pnext1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (y, pfrom, phead, pnext))

def compute_idom_loop1 (nb : Aeneas.Std.I32) (num : (Pion.Array Aeneas.Std.I32)) (f : qbe_tv.Func) (y : Aeneas.Std.I32) (pfrom : (Pion.Array Aeneas.Std.I32)) (phead : (Pion.Array Aeneas.Std.I32)) (pnext : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32)) :=
  Aeneas.Std.loop (fun (y, pfrom, phead, pnext) => qbe_tv.compute_idom_loop1.body nb num f y pfrom phead pnext) (y, pfrom, phead, pnext)

def compute_idom_loop5.body (pfrom : (Pion.Array Aeneas.Std.I32)) (idom : (Pion.Array Aeneas.Std.I32)) (num : (Pion.Array Aeneas.Std.I32)) (pnext : (Pion.Array Aeneas.Std.I32)) (e : Aeneas.Std.I32) (nd : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × Aeneas.Std.I32) (Aeneas.Std.I32 × Aeneas.Std.I32)) := do
  if e >= 0#i32 then
    let p ← Pion.Array.get pfrom e
    let __t_17 ← Pion.Array.get idom p
    let nd1 ← do
      if __t_17 >= 0#i32 then
        if nd < 0#i32 then
          let nd2 := p
          Aeneas.Std.Result.ok nd2
        else
          let nd3 ← qbe_tv.idom_meet idom num p nd
          Aeneas.Std.Result.ok nd3
      else
        Aeneas.Std.Result.ok nd
    let e1 ← Pion.Array.get pnext e
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (e1, nd1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (e, nd))

def compute_idom_loop5 (pfrom : (Pion.Array Aeneas.Std.I32)) (idom : (Pion.Array Aeneas.Std.I32)) (num : (Pion.Array Aeneas.Std.I32)) (pnext : (Pion.Array Aeneas.Std.I32)) (e : Aeneas.Std.I32) (nd : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun (e, nd) => qbe_tv.compute_idom_loop5.body pfrom idom num pnext e nd) (e, nd)

def compute_idom_loop4.body (n : Aeneas.Std.I32) (rpo : (Pion.Array Aeneas.Std.I32)) (phead : (Pion.Array Aeneas.Std.I32)) (pfrom : (Pion.Array Aeneas.Std.I32)) (num : (Pion.Array Aeneas.Std.I32)) (pnext : (Pion.Array Aeneas.Std.I32)) (r : Aeneas.Std.I32) (idom : (Pion.Array Aeneas.Std.I32)) (changed : Bool) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × Bool) (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × Bool)) := do
  if r < n then
    let b ← Pion.Array.get rpo r
    let nd := (-1)#i32
    let e ← Pion.Array.get phead b
    let (e1, nd1) ← qbe_tv.compute_idom_loop5 pfrom idom num pnext e nd
    let __t_21 ← do
      if nd1 >= 0#i32 then
        let __t_20 ← Pion.Array.get idom b
        Aeneas.Std.Result.ok (__t_20 != nd1)
      else
        Aeneas.Std.Result.ok Bool.false
    let (idom1, changed1) ← do
      if __t_21 then
        let __t_22 := b
        let idom2 ← Pion.Array.set idom __t_22 nd1
        let changed2 := Bool.true
        Aeneas.Std.Result.ok (idom2, changed2)
      else
        Aeneas.Std.Result.ok (idom, changed)
    let r1 := (Pion.I32.add r 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (r1, idom1, changed1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (r, idom, changed))

def compute_idom_loop4 (n : Aeneas.Std.I32) (rpo : (Pion.Array Aeneas.Std.I32)) (phead : (Pion.Array Aeneas.Std.I32)) (pfrom : (Pion.Array Aeneas.Std.I32)) (num : (Pion.Array Aeneas.Std.I32)) (pnext : (Pion.Array Aeneas.Std.I32)) (r : Aeneas.Std.I32) (idom : (Pion.Array Aeneas.Std.I32)) (changed : Bool) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × Bool) :=
  Aeneas.Std.loop (fun (r, idom, changed) => qbe_tv.compute_idom_loop4.body n rpo phead pfrom num pnext r idom changed) (r, idom, changed)

def compute_idom_loop3.body (n : Aeneas.Std.I32) (rpo : (Pion.Array Aeneas.Std.I32)) (phead : (Pion.Array Aeneas.Std.I32)) (pfrom : (Pion.Array Aeneas.Std.I32)) (num : (Pion.Array Aeneas.Std.I32)) (pnext : (Pion.Array Aeneas.Std.I32)) (changed : Bool) (rounds : Aeneas.Std.I32) (idom : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Bool × Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) (Bool × Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32))) := do
  if (changed && (Decidable.decide (rounds <= (Pion.I32.add n 2#i32)))) then
    let changed1 := Bool.false
    let rounds1 := (Pion.I32.add rounds 1#i32)
    let r := 1#i32
    let (r1, idom1, changed2) ← qbe_tv.compute_idom_loop4 n rpo phead pfrom num pnext r idom changed1
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (changed2, rounds1, idom1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (changed, rounds, idom))

def compute_idom_loop3 (n : Aeneas.Std.I32) (rpo : (Pion.Array Aeneas.Std.I32)) (phead : (Pion.Array Aeneas.Std.I32)) (pfrom : (Pion.Array Aeneas.Std.I32)) (num : (Pion.Array Aeneas.Std.I32)) (pnext : (Pion.Array Aeneas.Std.I32)) (changed : Bool) (rounds : Aeneas.Std.I32) (idom : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Bool × Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) :=
  Aeneas.Std.loop (fun (changed, rounds, idom) => qbe_tv.compute_idom_loop3.body n rpo phead pfrom num pnext changed rounds idom) (changed, rounds, idom)

/-- `fn:qbe_tv::compute_idom` -/
def compute_idom (f : qbe_tv.Func) (nb : Aeneas.Std.I32) :
    Aeneas.Std.Result (Pion.Array Aeneas.Std.I32) := do
  let idom := (Pion.Array.make nb (-1)#i32 : (Pion.Array Aeneas.Std.I32))
  if nb <= 0#i32 then
    Aeneas.Std.Result.ok idom
  else
    let rpo ← qbe_tv.rev_postorder f nb
    let n ← Pion.Array.length rpo
    let num := (Pion.Array.make nb (-1)#i32 : (Pion.Array Aeneas.Std.I32))
    let i := 0#i32
    let (i1, num1) ← qbe_tv.compute_idom_loop0 n rpo i num
    let phead := (Pion.Array.make nb (-1)#i32 : (Pion.Array Aeneas.Std.I32))
    let pnext := (Pion.Array.ofList [] : (Pion.Array Aeneas.Std.I32))
    let pfrom := (Pion.Array.ofList [] : (Pion.Array Aeneas.Std.I32))
    let y := 0#i32
    let (y1, pfrom1, phead1, pnext1) ← qbe_tv.compute_idom_loop1 nb num1 f y pfrom phead pnext
    let idom1 ← Pion.Array.set idom 0#i32 0#i32
    let changed := Bool.true
    let rounds := 0#i32
    let (changed1, rounds1, idom2) ← qbe_tv.compute_idom_loop3 n rpo phead1 pfrom1 num1 pnext1 changed rounds idom1
    Aeneas.Std.Result.ok idom2

def compute_avail_loop1.body (nt : Aeneas.Std.I32) (b : Aeneas.Std.I32) (d : Aeneas.Std.I32) (x : Aeneas.Std.I32) (av : (Pion.Array Bool)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Bool)) (Aeneas.Std.I32 × (Pion.Array Bool))) := do
  if x < nt then
    let __t_5 := (Pion.I32.add (Pion.I32.mul b nt) x)
    let __t_6 ← Pion.Array.get av (Pion.I32.add (Pion.I32.mul d nt) x)
    let av1 ← Pion.Array.set av __t_5 __t_6
    let x1 := (Pion.I32.add x 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (x1, av1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (x, av))

def compute_avail_loop1 (nt : Aeneas.Std.I32) (b : Aeneas.Std.I32) (d : Aeneas.Std.I32) (x : Aeneas.Std.I32) (av : (Pion.Array Bool)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Bool)) :=
  Aeneas.Std.loop (fun (x, av) => qbe_tv.compute_avail_loop1.body nt b d x av) (x, av)

def compute_avail_loop2.body (__t_10 : Aeneas.Std.I32) (__t_9 : (Pion.Array qbe_tv.Phi)) (nt : Aeneas.Std.I32) (b : Aeneas.Std.I32) (__i : Aeneas.Std.I32) (av : (Pion.Array Bool)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Bool)) (Aeneas.Std.I32 × (Pion.Array Bool))) := do
  if __i < __t_10 then
    let phi ← Pion.Array.get __t_9 __i
    let av1 ← do
      if ((Decidable.decide (phi.dst >= 0#i32)) && (Decidable.decide (phi.dst < nt))) then
        let __t_11 := (Pion.I32.add (Pion.I32.mul b nt) phi.dst)
        let av2 ← Pion.Array.set av __t_11 Bool.true
        Aeneas.Std.Result.ok av2
      else
        Aeneas.Std.Result.ok av
    let __i1 := (Pion.I32.add __i 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i1, av1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (__i, av))

def compute_avail_loop2 (__t_10 : Aeneas.Std.I32) (__t_9 : (Pion.Array qbe_tv.Phi)) (nt : Aeneas.Std.I32) (b : Aeneas.Std.I32) (__i : Aeneas.Std.I32) (av : (Pion.Array Bool)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Bool)) :=
  Aeneas.Std.loop (fun (__i, av) => qbe_tv.compute_avail_loop2.body __t_10 __t_9 nt b __i av) (__i, av)

def compute_avail_loop3.body (__t_15 : Aeneas.Std.I32) (__t_14 : (Pion.Array qbe_tv.Inst)) (nt : Aeneas.Std.I32) (b : Aeneas.Std.I32) (__i_1 : Aeneas.Std.I32) (av : (Pion.Array Bool)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Bool)) (Aeneas.Std.I32 × (Pion.Array Bool))) := do
  if __i_1 < __t_15 then
    let inst ← Pion.Array.get __t_14 __i_1
    let dd ← qbe_tv.inst_dst inst
    let av1 ← do
      if ((Decidable.decide (dd >= 0#i32)) && (Decidable.decide (dd < nt))) then
        let __t_17 := (Pion.I32.add (Pion.I32.mul b nt) dd)
        let av2 ← Pion.Array.set av __t_17 Bool.true
        Aeneas.Std.Result.ok av2
      else
        Aeneas.Std.Result.ok av
    let __i_11 := (Pion.I32.add __i_1 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i_11, av1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (__i_1, av))

def compute_avail_loop3 (__t_15 : Aeneas.Std.I32) (__t_14 : (Pion.Array qbe_tv.Inst)) (nt : Aeneas.Std.I32) (b : Aeneas.Std.I32) (__i_1 : Aeneas.Std.I32) (av : (Pion.Array Bool)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Bool)) :=
  Aeneas.Std.loop (fun (__i_1, av) => qbe_tv.compute_avail_loop3.body __t_15 __t_14 nt b __i_1 av) (__i_1, av)

def compute_avail_loop0.body (n : Aeneas.Std.I32) (rpo : (Pion.Array Aeneas.Std.I32)) (idom : (Pion.Array Aeneas.Std.I32)) (nt : Aeneas.Std.I32) (f : qbe_tv.Func) (r : Aeneas.Std.I32) (av : (Pion.Array Bool)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Bool)) (Aeneas.Std.I32 × (Pion.Array Bool))) := do
  if r < n then
    let b ← Pion.Array.get rpo r
    let d ← Pion.Array.get idom b
    let av1 ← do
      if ((Decidable.decide (d >= 0#i32)) && (d != b)) then
        let x := 0#i32
        let (x1, av2) ← qbe_tv.compute_avail_loop1 nt b d x av
        let __t_8 ← Pion.Array.get f.blocks d
        let __t_9 := __t_8.phis
        let __i := 0#i32
        let __t_10 ← Pion.Array.length __t_9
        let (__i1, av3) ← qbe_tv.compute_avail_loop2 __t_10 __t_9 nt b __i av2
        let __t_13 ← Pion.Array.get f.blocks d
        let __t_14 := __t_13.insts
        let __i_1 := 0#i32
        let __t_15 ← Pion.Array.length __t_14
        let (__i_11, av4) ← qbe_tv.compute_avail_loop3 __t_15 __t_14 nt b __i_1 av3
        Aeneas.Std.Result.ok av4
      else
        Aeneas.Std.Result.ok av
    let r1 := (Pion.I32.add r 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (r1, av1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (r, av))

def compute_avail_loop0 (n : Aeneas.Std.I32) (rpo : (Pion.Array Aeneas.Std.I32)) (idom : (Pion.Array Aeneas.Std.I32)) (nt : Aeneas.Std.I32) (f : qbe_tv.Func) (r : Aeneas.Std.I32) (av : (Pion.Array Bool)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Bool)) :=
  Aeneas.Std.loop (fun (r, av) => qbe_tv.compute_avail_loop0.body n rpo idom nt f r av) (r, av)

/-- `fn:qbe_tv::compute_avail` -/
def compute_avail (f : qbe_tv.Func) (info : qbe_tv.FnInfo) :
    Aeneas.Std.Result (Pion.Array Bool) := do
  let nb := info.nb
  let nt := info.nt
  let av := (Pion.Array.make (Pion.I32.mul nb nt) Bool.false : (Pion.Array Bool))
  if nb <= 0#i32 then
    Aeneas.Std.Result.ok av
  else
    let idom ← qbe_tv.compute_idom f nb
    let rpo ← qbe_tv.rev_postorder f nb
    let n ← Pion.Array.length rpo
    let r := 1#i32
    let (r1, av1) ← qbe_tv.compute_avail_loop0 n rpo idom nt f r av
    Aeneas.Std.Result.ok av1

/-- `fn:qbe_tv::avail_atom` -/
def avail_atom (cur : (Pion.Array Bool)) (a : qbe_tv.Atom) :
    Aeneas.Std.Result Bool := do
  match a with
  | .Temp t =>
    let __t_2 ← do
      if t >= 0#i32 then
        let __t_1 ← Pion.Array.length cur
        Aeneas.Std.Result.ok (Decidable.decide (t < __t_1))
      else
        Aeneas.Std.Result.ok Bool.false
    if __t_2 then
      let __t_3 ← Pion.Array.get cur t
      Aeneas.Std.Result.ok __t_3
    else
      Aeneas.Std.Result.ok Bool.false
  | _ =>
    Aeneas.Std.Result.ok Bool.true

def avail_inst_ops_loop0.body (__t_10 : Aeneas.Std.I32) (args : (Pion.Array qbe_tv.CallArg)) (cur : (Pion.Array Bool)) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Bool Aeneas.Std.I32)) := do
  if __i < __t_10 then
    let x ← Pion.Array.get args __i
    let __t_11 ← qbe_tv.avail_atom cur x.arg
    if (!__t_11) then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl Bool.false))
    else
      let __i1 := (Pion.I32.add __i 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont __i1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr __i))

def avail_inst_ops_loop0 (__t_10 : Aeneas.Std.I32) (args : (Pion.Array qbe_tv.CallArg)) (cur : (Pion.Array Bool)) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Bool Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun __i => qbe_tv.avail_inst_ops_loop0.body __t_10 args cur __i) __i

/-- `fn:qbe_tv::avail_inst_ops` -/
def avail_inst_ops (cur : (Pion.Array Bool)) (inst : qbe_tv.Inst) :
    Aeneas.Std.Result Bool := do
  match inst with
  | .Par _ _ _ =>
    Aeneas.Std.Result.ok Bool.true
  | .Un _ _ _ a =>
    let __t_1 ← qbe_tv.avail_atom cur a
    Aeneas.Std.Result.ok __t_1
  | .Bin _ _ _ a_1 b =>
    let __t_2 ← qbe_tv.avail_atom cur a_1
    if __t_2 then
      let __t_3 ← qbe_tv.avail_atom cur b
      Aeneas.Std.Result.ok __t_3
    else
      Aeneas.Std.Result.ok Bool.false
  | .Load _ _ _ _ a_2 =>
    let __t_5 ← qbe_tv.avail_atom cur a_2
    Aeneas.Std.Result.ok __t_5
  | .Store _ v a_3 =>
    let __t_6 ← qbe_tv.avail_atom cur v
    if __t_6 then
      let __t_7 ← qbe_tv.avail_atom cur a_3
      Aeneas.Std.Result.ok __t_7
    else
      Aeneas.Std.Result.ok Bool.false
  | .Call _ _ _ c args =>
    let __t_9 ← qbe_tv.avail_atom cur c
    if (!__t_9) then
      Aeneas.Std.Result.ok Bool.false
    else
      let __i := 0#i32
      let __t_10 ← Pion.Array.length args
      let __s ← qbe_tv.avail_inst_ops_loop0 __t_10 args cur __i
      match __s with
      | .inl __r => Aeneas.Std.Result.ok __r
      | .inr __i1 =>
        Aeneas.Std.Result.ok Bool.true
  | .Alloc _ _ _ =>
    Aeneas.Std.Result.ok Bool.true
  | .Sel _ _ c_1 t e =>
    let __t_12 ← qbe_tv.avail_atom cur c_1
    let __t_14 ← do
      if __t_12 then
        let __t_13 ← qbe_tv.avail_atom cur t
        Aeneas.Std.Result.ok __t_13
      else
        Aeneas.Std.Result.ok Bool.false
    if __t_14 then
      let __t_15 ← qbe_tv.avail_atom cur e
      Aeneas.Std.Result.ok __t_15
    else
      Aeneas.Std.Result.ok Bool.false

/-- `fn:qbe_tv::avail_term_ops` -/
def avail_term_ops (cur : (Pion.Array Bool)) (t : qbe_tv.Term) :
    Aeneas.Std.Result Bool := do
  match t with
  | .Jnz a _ _ =>
    let __t_1 ← qbe_tv.avail_atom cur a
    Aeneas.Std.Result.ok __t_1
  | .Ret h _ a_1 =>
    if (!h) then
      Aeneas.Std.Result.ok Bool.true
    else
      let __t_2 ← qbe_tv.avail_atom cur a_1
      Aeneas.Std.Result.ok __t_2
  | _ =>
    Aeneas.Std.Result.ok Bool.true

def check_avail_loop0.body (nt : Aeneas.Std.I32) (av : (Pion.Array Bool)) (t : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Aeneas.Std.I32 Aeneas.Std.I32)) := do
  if t < nt then
    let __t_3 ← Pion.Array.get av t
    if __t_3 then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl 1#i32))
    else
      let t1 := (Pion.I32.add t 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont t1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr t))

def check_avail_loop0 (nt : Aeneas.Std.I32) (av : (Pion.Array Bool)) (t : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Aeneas.Std.I32 Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun t => qbe_tv.check_avail_loop0.body nt av t) t

def check_avail_loop2.body (bm_t : (Pion.Array Aeneas.Std.I32)) (bm_s : (Pion.Array Aeneas.Std.I32)) (b : Aeneas.Std.I32) (j : Aeneas.Std.I32) (xs : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32))) := do
  let __t_5 ← Pion.Array.length bm_t
  let __t_7 ← do
    if j < __t_5 then
      let __t_6 ← Pion.Array.length bm_s
      Aeneas.Std.Result.ok (Decidable.decide (j < __t_6))
    else
      Aeneas.Std.Result.ok Bool.false
  if __t_7 then
    let __t_8 ← Pion.Array.get bm_t j
    let __t_11 ← do
      if __t_8 = b then
        let __t_9 ← Pion.Array.get bm_s j
        let __t_10 ← qbe_tv.contains_int xs __t_9
        Aeneas.Std.Result.ok (!__t_10)
      else
        Aeneas.Std.Result.ok Bool.false
    let xs1 ← do
      if __t_11 then
        let __t_12 ← Pion.Array.get bm_s j
        let xs2 := (Pion.Array.push xs __t_12)
        Aeneas.Std.Result.ok xs2
      else
        Aeneas.Std.Result.ok xs
    let j1 := (Pion.I32.add j 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (j1, xs1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (j, xs))

def check_avail_loop2 (bm_t : (Pion.Array Aeneas.Std.I32)) (bm_s : (Pion.Array Aeneas.Std.I32)) (b : Aeneas.Std.I32) (j : Aeneas.Std.I32) (xs : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) :=
  Aeneas.Std.loop (fun (j, xs) => qbe_tv.check_avail_loop2.body bm_t bm_s b j xs) (j, xs)

def check_avail_loop4.body (nt : Aeneas.Std.I32) (av : (Pion.Array Bool)) (b : Aeneas.Std.I32) (vids : (Pion.Array Aeneas.Std.I32)) (m : (Pion.Array Bool)) (x : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Aeneas.Std.I32 Aeneas.Std.I32)) := do
  if x < nt then
    let __t_15 ← Pion.Array.get av (Pion.I32.add (Pion.I32.mul b nt) x)
    let __t_17 ← do
      if __t_15 then
        let __t_16 ← Pion.Array.get vids x
        Aeneas.Std.Result.ok (Decidable.decide (__t_16 >= 0#i32))
      else
        Aeneas.Std.Result.ok Bool.false
    let __t_23 ← do
      if __t_17 then
        let __t_18 ← Pion.Array.get vids x
        let __t_19 ← Pion.Array.length m
        if __t_18 >= __t_19 then
          Aeneas.Std.Result.ok Bool.true
        else
          let __t_20 ← Pion.Array.get vids x
          let __t_21 ← Pion.Array.get m __t_20
          Aeneas.Std.Result.ok __t_21
      else
        Aeneas.Std.Result.ok Bool.false
    if __t_23 then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (Pion.I32.add b 1#i32)))
    else
      let x1 := (Pion.I32.add x 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont x1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr x))

def check_avail_loop4 (nt : Aeneas.Std.I32) (av : (Pion.Array Bool)) (b : Aeneas.Std.I32) (vids : (Pion.Array Aeneas.Std.I32)) (m : (Pion.Array Bool)) (x : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Aeneas.Std.I32 Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun x => qbe_tv.check_avail_loop4.body nt av b vids m x) x

def check_avail_loop3.body (__t_13 : Aeneas.Std.I32) (xs : (Pion.Array Aeneas.Std.I32)) (vg : qbe_tv.ValGraph) (nt : Aeneas.Std.I32) (av : (Pion.Array Bool)) (b : Aeneas.Std.I32) (vids : (Pion.Array Aeneas.Std.I32)) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Aeneas.Std.I32 Aeneas.Std.I32)) := do
  if __i < __t_13 then
    let sb ← Pion.Array.get xs __i
    let m ← qbe_tv.blk_mentions_table vg sb
    let x := 0#i32
    let __s ← qbe_tv.check_avail_loop4 nt av b vids m x
    match __s with
    | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
    | .inr x1 =>
      let __i1 := (Pion.I32.add __i 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont __i1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr __i))

def check_avail_loop3 (__t_13 : Aeneas.Std.I32) (xs : (Pion.Array Aeneas.Std.I32)) (vg : qbe_tv.ValGraph) (nt : Aeneas.Std.I32) (av : (Pion.Array Bool)) (b : Aeneas.Std.I32) (vids : (Pion.Array Aeneas.Std.I32)) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Aeneas.Std.I32 Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun __i => qbe_tv.check_avail_loop3.body __t_13 xs vg nt av b vids __i) __i

def check_avail_loop5.body (nt : Aeneas.Std.I32) (av : (Pion.Array Bool)) (b : Aeneas.Std.I32) (y : Aeneas.Std.I32) (cur : (Pion.Array Bool)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Bool)) (Aeneas.Std.I32 × (Pion.Array Bool))) := do
  if y < nt then
    let __t_24 := y
    let __t_25 ← Pion.Array.get av (Pion.I32.add (Pion.I32.mul b nt) y)
    let cur1 ← Pion.Array.set cur __t_24 __t_25
    let y1 := (Pion.I32.add y 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (y1, cur1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (y, cur))

def check_avail_loop5 (nt : Aeneas.Std.I32) (av : (Pion.Array Bool)) (b : Aeneas.Std.I32) (y : Aeneas.Std.I32) (cur : (Pion.Array Bool)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Bool)) :=
  Aeneas.Std.loop (fun (y, cur) => qbe_tv.check_avail_loop5.body nt av b y cur) (y, cur)

def check_avail_loop6.body (__t_29 : Aeneas.Std.I32) (__t_28 : (Pion.Array qbe_tv.Phi)) (__i_1 : Aeneas.Std.I32) (cur : (Pion.Array Bool)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Bool)) (Aeneas.Std.I32 × (Pion.Array Bool))) := do
  if __i_1 < __t_29 then
    let phi ← Pion.Array.get __t_28 __i_1
    let __t_30 := phi.dst
    let cur1 ← Pion.Array.set cur __t_30 Bool.true
    let __i_11 := (Pion.I32.add __i_1 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i_11, cur1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (__i_1, cur))

def check_avail_loop6 (__t_29 : Aeneas.Std.I32) (__t_28 : (Pion.Array qbe_tv.Phi)) (__i_1 : Aeneas.Std.I32) (cur : (Pion.Array Bool)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Bool)) :=
  Aeneas.Std.loop (fun (__i_1, cur) => qbe_tv.check_avail_loop6.body __t_29 __t_28 __i_1 cur) (__i_1, cur)

def check_avail_loop7.body (__t_34 : Aeneas.Std.I32) (__t_33 : (Pion.Array qbe_tv.Inst)) (b : Aeneas.Std.I32) (__i_2 : Aeneas.Std.I32) (cur : (Pion.Array Bool)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Bool)) (Sum Aeneas.Std.I32 (Aeneas.Std.I32 × (Pion.Array Bool)))) := do
  if __i_2 < __t_34 then
    let inst ← Pion.Array.get __t_33 __i_2
    let __t_35 ← qbe_tv.avail_inst_ops cur inst
    if (!__t_35) then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (Pion.I32.add b 1#i32)))
    else
      let d ← qbe_tv.inst_dst inst
      let cur1 ← do
        if d >= 0#i32 then
          let __t_37 := d
          let cur2 ← Pion.Array.set cur __t_37 Bool.true
          Aeneas.Std.Result.ok cur2
        else
          Aeneas.Std.Result.ok cur
      let __i_21 := (Pion.I32.add __i_2 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i_21, cur1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (__i_2, cur)))

def check_avail_loop7 (__t_34 : Aeneas.Std.I32) (__t_33 : (Pion.Array qbe_tv.Inst)) (b : Aeneas.Std.I32) (__i_2 : Aeneas.Std.I32) (cur : (Pion.Array Bool)) :
    Aeneas.Std.Result (Sum Aeneas.Std.I32 (Aeneas.Std.I32 × (Pion.Array Bool))) :=
  Aeneas.Std.loop (fun (__i_2, cur) => qbe_tv.check_avail_loop7.body __t_34 __t_33 b __i_2 cur) (__i_2, cur)

def check_avail_loop9.body (nt : Aeneas.Std.I32) (av : (Pion.Array Bool)) (s : Aeneas.Std.I32) (cur : (Pion.Array Bool)) (b : Aeneas.Std.I32) (z : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Aeneas.Std.I32 Aeneas.Std.I32)) := do
  if z < nt then
    let __t_43 ← Pion.Array.get av (Pion.I32.add (Pion.I32.mul s nt) z)
    let __t_45 ← do
      if __t_43 then
        let __t_44 ← Pion.Array.get cur z
        Aeneas.Std.Result.ok (!__t_44)
      else
        Aeneas.Std.Result.ok Bool.false
    if __t_45 then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (Pion.I32.add b 1#i32)))
    else
      let z1 := (Pion.I32.add z 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont z1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr z))

def check_avail_loop9 (nt : Aeneas.Std.I32) (av : (Pion.Array Bool)) (s : Aeneas.Std.I32) (cur : (Pion.Array Bool)) (b : Aeneas.Std.I32) (z : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Aeneas.Std.I32 Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun z => qbe_tv.check_avail_loop9.body nt av s cur b z) z

def check_avail_loop10.body (np : Aeneas.Std.I32) (f : qbe_tv.Func) (s : Aeneas.Std.I32) (b : Aeneas.Std.I32) (cur : (Pion.Array Bool)) (q : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Aeneas.Std.I32 Aeneas.Std.I32)) := do
  if q < np then
    let ai ← qbe_tv.phi_arm_index f s q b
    if ai < 0#i32 then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (Pion.I32.add b 1#i32)))
    else
      let __t_49 ← Pion.Array.get f.blocks s
      let __t_50 ← Pion.Array.get __t_49.phis q
      let __t_51 ← Pion.Array.get __t_50.arms ai
      let __t_52 ← qbe_tv.avail_atom cur __t_51.value
      if (!__t_52) then
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (Pion.I32.add b 1#i32)))
      else
        let q1 := (Pion.I32.add q 1#i32)
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont q1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr q))

def check_avail_loop10 (np : Aeneas.Std.I32) (f : qbe_tv.Func) (s : Aeneas.Std.I32) (b : Aeneas.Std.I32) (cur : (Pion.Array Bool)) (q : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Aeneas.Std.I32 Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun q => qbe_tv.check_avail_loop10.body np f s b cur q) q

def check_avail_loop8.body (n : Aeneas.Std.I32) (tm : qbe_tv.Term) (nb : Aeneas.Std.I32) (b : Aeneas.Std.I32) (nt : Aeneas.Std.I32) (av : (Pion.Array Bool)) (cur : (Pion.Array Bool)) (f : qbe_tv.Func) (k : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Aeneas.Std.I32 Aeneas.Std.I32)) := do
  if k < n then
    let s ← qbe_tv.term_succ tm k
    if ((Decidable.decide (s <= 0#i32)) || (Decidable.decide (s >= nb))) then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (Pion.I32.add b 1#i32)))
    else
      let z := 0#i32
      let __s ← qbe_tv.check_avail_loop9 nt av s cur b z
      match __s with
      | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
      | .inr z1 =>
        let __t_46 ← Pion.Array.get f.blocks s
        let np ← Pion.Array.length __t_46.phis
        let q := 0#i32
        let __s1 ← qbe_tv.check_avail_loop10 np f s b cur q
        match __s1 with
        | .inl __r1 => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r1))
        | .inr q1 =>
          let k1 := (Pion.I32.add k 1#i32)
          Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont k1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr k))

def check_avail_loop8 (n : Aeneas.Std.I32) (tm : qbe_tv.Term) (nb : Aeneas.Std.I32) (b : Aeneas.Std.I32) (nt : Aeneas.Std.I32) (av : (Pion.Array Bool)) (cur : (Pion.Array Bool)) (f : qbe_tv.Func) (k : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Aeneas.Std.I32 Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun k => qbe_tv.check_avail_loop8.body n tm nb b nt av cur f k) k

def check_avail_loop1.body (nb : Aeneas.Std.I32) (info : qbe_tv.FnInfo) (bm_t : (Pion.Array Aeneas.Std.I32)) (bm_s : (Pion.Array Aeneas.Std.I32)) (vg : qbe_tv.ValGraph) (nt : Aeneas.Std.I32) (av : (Pion.Array Bool)) (vids : (Pion.Array Aeneas.Std.I32)) (f : qbe_tv.Func) (b : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Aeneas.Std.I32 Aeneas.Std.I32)) := do
  if b < nb then
    let __t_4 ← Pion.Array.get info.reach b
    let __s : (Sum Aeneas.Std.I32 Unit) ← do
      if __t_4 then
        let xs := (Pion.Array.make 0#i32 0#i32 : (Pion.Array Aeneas.Std.I32))
        let j := 0#i32
        let (j1, xs1) ← qbe_tv.check_avail_loop2 bm_t bm_s b j xs
        let __i := 0#i32
        let __t_13 ← Pion.Array.length xs1
        let __s1 ← qbe_tv.check_avail_loop3 __t_13 xs1 vg nt av b vids __i
        match __s1 with
        | .inl __r => Aeneas.Std.Result.ok (.inl __r)
        | .inr __i1 =>
          let cur := (Pion.Array.make nt Bool.false : (Pion.Array Bool))
          let y := 0#i32
          let (y1, cur1) ← qbe_tv.check_avail_loop5 nt av b y cur
          let __t_27 ← Pion.Array.get f.blocks b
          let __t_28 := __t_27.phis
          let __i_1 := 0#i32
          let __t_29 ← Pion.Array.length __t_28
          let (__i_11, cur2) ← qbe_tv.check_avail_loop6 __t_29 __t_28 __i_1 cur1
          let __t_32 ← Pion.Array.get f.blocks b
          let __t_33 := __t_32.insts
          let __i_2 := 0#i32
          let __t_34 ← Pion.Array.length __t_33
          let __s2 ← qbe_tv.check_avail_loop7 __t_34 __t_33 b __i_2 cur2
          match __s2 with
          | .inl __r1 => Aeneas.Std.Result.ok (.inl __r1)
          | .inr (__i_21, cur3) =>
            let __t_39 ← Pion.Array.get f.blocks b
            let tm := __t_39.term
            let __t_40 ← qbe_tv.avail_term_ops cur3 tm
            if (!__t_40) then
              Aeneas.Std.Result.ok (.inl (Pion.I32.add b 1#i32))
            else
              let n ← qbe_tv.term_nsucc tm
              let k := 0#i32
              let __s3 ← qbe_tv.check_avail_loop8 n tm nb b nt av cur3 f k
              match __s3 with
              | .inl __r2 => Aeneas.Std.Result.ok (.inl __r2)
              | .inr k1 =>
                Aeneas.Std.Result.ok (.inr ())
      else
        Aeneas.Std.Result.ok (.inr ())
    match __s with
    | .inl __r3 => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r3))
    | .inr () =>
      let b1 := (Pion.I32.add b 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont b1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr b))

def check_avail_loop1 (nb : Aeneas.Std.I32) (info : qbe_tv.FnInfo) (bm_t : (Pion.Array Aeneas.Std.I32)) (bm_s : (Pion.Array Aeneas.Std.I32)) (vg : qbe_tv.ValGraph) (nt : Aeneas.Std.I32) (av : (Pion.Array Bool)) (vids : (Pion.Array Aeneas.Std.I32)) (f : qbe_tv.Func) (b : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Aeneas.Std.I32 Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun b => qbe_tv.check_avail_loop1.body nb info bm_t bm_s vg nt av vids f b) b

/-- `fn:qbe_tv::check_avail` -/
def check_avail (vg : qbe_tv.ValGraph) (f : qbe_tv.Func) (info : qbe_tv.FnInfo) (av : (Pion.Array Bool)) (vids : (Pion.Array Aeneas.Std.I32)) (bm_t : (Pion.Array Aeneas.Std.I32)) (bm_s : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  let nb := info.nb
  let nt := info.nt
  let __t ← Pion.Array.length av
  let __t_2 ← do
    if __t ≠ (Pion.I32.mul nb nt) then
      Aeneas.Std.Result.ok Bool.true
    else
      let __t_1 ← Pion.Array.length vids
      Aeneas.Std.Result.ok (__t_1 != nt)
  if __t_2 then
    Aeneas.Std.Result.ok 1#i32
  else
    let t := 0#i32
    let __s ← qbe_tv.check_avail_loop0 nt av t
    match __s with
    | .inl __r => Aeneas.Std.Result.ok __r
    | .inr t1 =>
      let b := 0#i32
      let __s1 ← qbe_tv.check_avail_loop1 nb info bm_t bm_s vg nt av vids f b
      match __s1 with
      | .inl __r1 => Aeneas.Std.Result.ok __r1
      | .inr b1 =>
        Aeneas.Std.Result.ok 0#i32

/-- `fn:qbe_tv::mark_atom` -/
def mark_atom (live : (Pion.Array Bool)) (a : qbe_tv.Atom) :
    Aeneas.Std.Result (Bool × (Pion.Array Bool)) := do
  match a with
  | .Temp t =>
    let __t_2 ← do
      if t >= 0#i32 then
        let __t_1 ← Pion.Array.length live
        Aeneas.Std.Result.ok (Decidable.decide (t < __t_1))
      else
        Aeneas.Std.Result.ok Bool.false
    let __t_4 ← do
      if __t_2 then
        let __t_3 ← Pion.Array.get live t
        Aeneas.Std.Result.ok (!__t_3)
      else
        Aeneas.Std.Result.ok Bool.false
    if __t_4 then
      let __t_5 := t
      let live1 ← Pion.Array.set live __t_5 Bool.true
      Aeneas.Std.Result.ok (Bool.true, live1)
    else
      Aeneas.Std.Result.ok (Bool.false, live)
  | _ =>
    Aeneas.Std.Result.ok (Bool.false, live)

def mark_inst_ops_loop0.body (__t_15 : Aeneas.Std.I32) (args : (Pion.Array qbe_tv.CallArg)) (__i : Aeneas.Std.I32) (live : (Pion.Array Bool)) (ch : Bool) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Bool) × Bool) (Aeneas.Std.I32 × (Pion.Array Bool) × Bool)) := do
  if __i < __t_15 then
    let x_2 ← Pion.Array.get args __i
    let (__t_17, live1) ← qbe_tv.mark_atom live x_2.arg
    let ch1 ← do
      if __t_17 then
        let ch2 := Bool.true
        Aeneas.Std.Result.ok ch2
      else
        Aeneas.Std.Result.ok ch
    let __i1 := (Pion.I32.add __i 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i1, live1, ch1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (__i, live, ch))

def mark_inst_ops_loop0 (__t_15 : Aeneas.Std.I32) (args : (Pion.Array qbe_tv.CallArg)) (__i : Aeneas.Std.I32) (live : (Pion.Array Bool)) (ch : Bool) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Bool) × Bool) :=
  Aeneas.Std.loop (fun (__i, live, ch) => qbe_tv.mark_inst_ops_loop0.body __t_15 args __i live ch) (__i, live, ch)

/-- `fn:qbe_tv::mark_inst_ops` -/
def mark_inst_ops (live : (Pion.Array Bool)) (inst : qbe_tv.Inst) :
    Aeneas.Std.Result (Bool × (Pion.Array Bool)) := do
  match inst with
  | .Un _ _ _ a =>
    let (__t_2, live1) ← qbe_tv.mark_atom live a
    Aeneas.Std.Result.ok (__t_2, live1)
  | .Bin _ _ _ a_1 b =>
    let (x, live2) ← qbe_tv.mark_atom live a_1
    let (y, live3) ← qbe_tv.mark_atom live2 b
    Aeneas.Std.Result.ok ((x || y), live3)
  | .Load _ _ _ _ a_2 =>
    let (__t_8, live4) ← qbe_tv.mark_atom live a_2
    Aeneas.Std.Result.ok (__t_8, live4)
  | .Store _ v a_3 =>
    let (x_1, live5) ← qbe_tv.mark_atom live v
    let (y_1, live6) ← qbe_tv.mark_atom live5 a_3
    Aeneas.Std.Result.ok ((x_1 || y_1), live6)
  | .Call _ _ _ c args =>
    let (ch, live7) ← qbe_tv.mark_atom live c
    let __i := 0#i32
    let __t_15 ← Pion.Array.length args
    let (__i1, live8, ch1) ← qbe_tv.mark_inst_ops_loop0 __t_15 args __i live7 ch
    Aeneas.Std.Result.ok (ch1, live8)
  | .Sel _ _ c_1 t e =>
    let (x_3, live9) ← qbe_tv.mark_atom live c_1
    let (y_2, live10) ← qbe_tv.mark_atom live9 t
    let (z, live11) ← qbe_tv.mark_atom live10 e
    Aeneas.Std.Result.ok (((x_3 || y_2) || z), live11)
  | _ =>
    Aeneas.Std.Result.ok (Bool.false, live)

def src_live_loop1.body (__t_2 : Aeneas.Std.I32) (__t_1 : (Pion.Array qbe_tv.Inst)) (__i : Aeneas.Std.I32) (live : (Pion.Array Bool)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Bool)) (Aeneas.Std.I32 × (Pion.Array Bool))) := do
  if __i < __t_2 then
    let inst ← Pion.Array.get __t_1 __i
    let live1 ← do
      match inst with
      | .Store _ _ _ =>
        let (__u, live2) ← qbe_tv.mark_inst_ops live inst
        Aeneas.Std.Result.ok live2
      | .Call _ _ _ _ _ =>
        let (__u_1, live3) ← qbe_tv.mark_inst_ops live inst
        Aeneas.Std.Result.ok live3
      | _ =>
        Aeneas.Std.Result.ok live
    let __i1 := (Pion.I32.add __i 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i1, live1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (__i, live))

def src_live_loop1 (__t_2 : Aeneas.Std.I32) (__t_1 : (Pion.Array qbe_tv.Inst)) (__i : Aeneas.Std.I32) (live : (Pion.Array Bool)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Bool)) :=
  Aeneas.Std.loop (fun (__i, live) => qbe_tv.src_live_loop1.body __t_2 __t_1 __i live) (__i, live)

def src_live_loop0.body (nb : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (live : (Pion.Array Bool)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Bool)) (Aeneas.Std.I32 × (Pion.Array Bool))) := do
  if b < nb then
    let __t ← Pion.Array.get f.blocks b
    let __t_1 := __t.insts
    let __i := 0#i32
    let __t_2 ← Pion.Array.length __t_1
    let (__i1, live1) ← qbe_tv.src_live_loop1 __t_2 __t_1 __i live
    let __t_7 ← Pion.Array.get f.blocks b
    let __t_8 := __t_7.term
    let live2 ← do
      match __t_8 with
      | .Jnz a _ _ =>
        let (__u_2, live3) ← qbe_tv.mark_atom live1 a
        Aeneas.Std.Result.ok live3
      | .Ret h _ a_1 =>
        if h then
          let (__u_3, live4) ← qbe_tv.mark_atom live1 a_1
          Aeneas.Std.Result.ok live4
        else
          Aeneas.Std.Result.ok live1
      | _ =>
        Aeneas.Std.Result.ok live1
    let b1 := (Pion.I32.add b 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (b1, live2))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (b, live))

def src_live_loop0 (nb : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (live : (Pion.Array Bool)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Bool)) :=
  Aeneas.Std.loop (fun (b, live) => qbe_tv.src_live_loop0.body nb f b live) (b, live)

def src_live_loop5.body (__t_18 : Aeneas.Std.I32) (__t_17 : (Pion.Array qbe_tv.PhiArm)) (__i_2 : Aeneas.Std.I32) (live : (Pion.Array Bool)) (changed : Bool) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Bool) × Bool) (Aeneas.Std.I32 × (Pion.Array Bool) × Bool)) := do
  if __i_2 < __t_18 then
    let arm ← Pion.Array.get __t_17 __i_2
    let (__t_20, live1) ← qbe_tv.mark_atom live arm.value
    let changed1 ← do
      if __t_20 then
        let changed2 := Bool.true
        Aeneas.Std.Result.ok changed2
      else
        Aeneas.Std.Result.ok changed
    let __i_21 := (Pion.I32.add __i_2 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i_21, live1, changed1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (__i_2, live, changed))

def src_live_loop5 (__t_18 : Aeneas.Std.I32) (__t_17 : (Pion.Array qbe_tv.PhiArm)) (__i_2 : Aeneas.Std.I32) (live : (Pion.Array Bool)) (changed : Bool) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Bool) × Bool) :=
  Aeneas.Std.loop (fun (__i_2, live, changed) => qbe_tv.src_live_loop5.body __t_18 __t_17 __i_2 live changed) (__i_2, live, changed)

def src_live_loop4.body (__t_15 : Aeneas.Std.I32) (__t_14 : (Pion.Array qbe_tv.Phi)) (__i_1 : Aeneas.Std.I32) (live : (Pion.Array Bool)) (changed : Bool) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Bool) × Bool) (Aeneas.Std.I32 × (Pion.Array Bool) × Bool)) := do
  if __i_1 < __t_15 then
    let phi ← Pion.Array.get __t_14 __i_1
    let __t_16 ← Pion.Array.get live phi.dst
    let (live1, changed1) ← do
      if __t_16 then
        let __t_17 := phi.arms
        let __i_2 := 0#i32
        let __t_18 ← Pion.Array.length __t_17
        let (__i_21, live2, changed2) ← qbe_tv.src_live_loop5 __t_18 __t_17 __i_2 live changed
        Aeneas.Std.Result.ok (live2, changed2)
      else
        Aeneas.Std.Result.ok (live, changed)
    let __i_11 := (Pion.I32.add __i_1 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i_11, live1, changed1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (__i_1, live, changed))

def src_live_loop4 (__t_15 : Aeneas.Std.I32) (__t_14 : (Pion.Array qbe_tv.Phi)) (__i_1 : Aeneas.Std.I32) (live : (Pion.Array Bool)) (changed : Bool) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Bool) × Bool) :=
  Aeneas.Std.loop (fun (__i_1, live, changed) => qbe_tv.src_live_loop4.body __t_15 __t_14 __i_1 live changed) (__i_1, live, changed)

def src_live_loop6.body (__t_23 : Aeneas.Std.I32) (__t_22 : (Pion.Array qbe_tv.Inst)) (__i_3 : Aeneas.Std.I32) (live : (Pion.Array Bool)) (changed : Bool) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Bool) × Bool) (Aeneas.Std.I32 × (Pion.Array Bool) × Bool)) := do
  if __i_3 < __t_23 then
    let inst_1 ← Pion.Array.get __t_22 __i_3
    let d ← qbe_tv.inst_dst inst_1
    let __t_26 ← do
      if d >= 0#i32 then
        let __t_25 ← Pion.Array.get live d
        Aeneas.Std.Result.ok __t_25
      else
        Aeneas.Std.Result.ok Bool.false
    let (live1, changed1) ← do
      if __t_26 then
        let (__t_28, live2) ← qbe_tv.mark_inst_ops live inst_1
        if __t_28 then
          let changed2 := Bool.true
          Aeneas.Std.Result.ok (live2, changed2)
        else
          Aeneas.Std.Result.ok (live2, changed)
      else
        Aeneas.Std.Result.ok (live, changed)
    let __i_31 := (Pion.I32.add __i_3 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i_31, live1, changed1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (__i_3, live, changed))

def src_live_loop6 (__t_23 : Aeneas.Std.I32) (__t_22 : (Pion.Array qbe_tv.Inst)) (__i_3 : Aeneas.Std.I32) (live : (Pion.Array Bool)) (changed : Bool) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Bool) × Bool) :=
  Aeneas.Std.loop (fun (__i_3, live, changed) => qbe_tv.src_live_loop6.body __t_23 __t_22 __i_3 live changed) (__i_3, live, changed)

def src_live_loop3.body (nb : Aeneas.Std.I32) (f : qbe_tv.Func) (x : Aeneas.Std.I32) (live : (Pion.Array Bool)) (changed : Bool) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Bool) × Bool) (Aeneas.Std.I32 × (Pion.Array Bool) × Bool)) := do
  if x < nb then
    let __t_13 ← Pion.Array.get f.blocks x
    let __t_14 := __t_13.phis
    let __i_1 := 0#i32
    let __t_15 ← Pion.Array.length __t_14
    let (__i_11, live1, changed1) ← qbe_tv.src_live_loop4 __t_15 __t_14 __i_1 live changed
    let __t_21 ← Pion.Array.get f.blocks x
    let __t_22 := __t_21.insts
    let __i_3 := 0#i32
    let __t_23 ← Pion.Array.length __t_22
    let (__i_31, live2, changed2) ← qbe_tv.src_live_loop6 __t_23 __t_22 __i_3 live1 changed1
    let x1 := (Pion.I32.add x 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (x1, live2, changed2))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (x, live, changed))

def src_live_loop3 (nb : Aeneas.Std.I32) (f : qbe_tv.Func) (x : Aeneas.Std.I32) (live : (Pion.Array Bool)) (changed : Bool) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Bool) × Bool) :=
  Aeneas.Std.loop (fun (x, live, changed) => qbe_tv.src_live_loop3.body nb f x live changed) (x, live, changed)

def src_live_loop2.body (nt : Aeneas.Std.I32) (nb : Aeneas.Std.I32) (f : qbe_tv.Func) (changed : Bool) (rounds : Aeneas.Std.I32) (live : (Pion.Array Bool)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Bool × Aeneas.Std.I32 × (Pion.Array Bool)) (Bool × Aeneas.Std.I32 × (Pion.Array Bool))) := do
  if (changed && (Decidable.decide (rounds <= (Pion.I32.add nt 1#i32)))) then
    let changed1 := Bool.false
    let rounds1 := (Pion.I32.add rounds 1#i32)
    let x := 0#i32
    let (x1, live1, changed2) ← qbe_tv.src_live_loop3 nb f x live changed1
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (changed2, rounds1, live1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (changed, rounds, live))

def src_live_loop2 (nt : Aeneas.Std.I32) (nb : Aeneas.Std.I32) (f : qbe_tv.Func) (changed : Bool) (rounds : Aeneas.Std.I32) (live : (Pion.Array Bool)) :
    Aeneas.Std.Result (Bool × Aeneas.Std.I32 × (Pion.Array Bool)) :=
  Aeneas.Std.loop (fun (changed, rounds, live) => qbe_tv.src_live_loop2.body nt nb f changed rounds live) (changed, rounds, live)

/-- `fn:qbe_tv::src_live` -/
def src_live (f : qbe_tv.Func) (info : qbe_tv.FnInfo) :
    Aeneas.Std.Result (Pion.Array Bool) := do
  let nb := info.nb
  let nt := info.nt
  let live := (Pion.Array.make nt Bool.false : (Pion.Array Bool))
  let b := 0#i32
  let (b1, live1) ← qbe_tv.src_live_loop0 nb f b live
  let changed := Bool.true
  let rounds := 0#i32
  let (changed1, rounds1, live2) ← qbe_tv.src_live_loop2 nt nb f changed rounds live1
  Aeneas.Std.Result.ok live2

/-- `fn:qbe_tv::src_effect_elidable` -/
def src_effect_elidable (live : (Pion.Array Bool)) (inst : qbe_tv.Inst) :
    Aeneas.Std.Result Bool := do
  match inst with
  | .Load d _ _ _ _ =>
    let __t_2 ← do
      if d >= 0#i32 then
        let __t_1 ← Pion.Array.length live
        Aeneas.Std.Result.ok (Decidable.decide (d < __t_1))
      else
        Aeneas.Std.Result.ok Bool.false
    if __t_2 then
      let __t_3 ← Pion.Array.get live d
      Aeneas.Std.Result.ok (!__t_3)
    else
      Aeneas.Std.Result.ok Bool.false
  | .Bin d_1 _ op _ _ =>
    let __t_5 ← qbe_tv.is_trapping_binop op
    let __t_7 ← do
      if (__t_5 && (Decidable.decide (d_1 >= 0#i32))) then
        let __t_6 ← Pion.Array.length live
        Aeneas.Std.Result.ok (Decidable.decide (d_1 < __t_6))
      else
        Aeneas.Std.Result.ok Bool.false
    if __t_7 then
      let __t_8 ← Pion.Array.get live d_1
      Aeneas.Std.Result.ok (!__t_8)
    else
      Aeneas.Std.Result.ok Bool.false
  | _ =>
    Aeneas.Std.Result.ok Bool.false

/-- `fn:qbe_tv::fact_in_blk` -/
def fact_in_blk (fs : (Pion.Array qbe_tv.Fact)) (b : Aeneas.Std.I32) (vid : Aeneas.Std.I32) (zero : Bool) :
    Aeneas.Std.Result Bool := do
  let __t ← qbe_tv.facts_of fs b
  let __t_1 ← qbe_tv.fact_in __t vid zero
  Aeneas.Std.Result.ok __t_1

/-- `fn:qbe_tv::edge_facts` -/
def edge_facts (vg : qbe_tv.ValGraph) (f : qbe_tv.Func) (vids : (Pion.Array Aeneas.Std.I32)) (p : Aeneas.Std.I32) (s : Aeneas.Std.I32) :
    Aeneas.Std.Result ((Pion.Array qbe_tv.Fact) × qbe_tv.ValGraph) := do
  let out := (Pion.Array.ofList [] : (Pion.Array qbe_tv.Fact))
  let __t ← Pion.Array.get f.blocks p
  let __t_1 := __t.term
  match __t_1 with
  | .Jnz c s1 s2 =>
    if ((s1 != s2) && ((s == s1) || (s == s2))) then
      let (cv, vg1) ← qbe_tv.atom_use vg vids qbe_tv.Cls.W c
      if cv >= 0#i32 then
        let taken := (s == s1)
        let out1 := (Pion.Array.push out (qbe_tv.Fact.mk s cv (!taken)))
        let __t_4 ← Pion.Array.get vg1.nodes cv
        match __t_4 with
        | .SBin _ (.CEq cc) x y =>
          let __t_5 ← qbe_tv.vg_is_const vg1 y 0#u64
          let __t_7 ← do
            if __t_5 then
              let __t_6 ← qbe_tv.vg_cls vg1 x
              Aeneas.Std.Result.ok (__t_6 == cc)
            else
              Aeneas.Std.Result.ok Bool.false
          if __t_7 then
            let out2 := (Pion.Array.push out1 (qbe_tv.Fact.mk s x taken))
            Aeneas.Std.Result.ok (out2, vg1)
          else
            Aeneas.Std.Result.ok (out1, vg1)
        | .SBin _ (.CNe cc_1) x_1 y_1 =>
          let __t_8 ← qbe_tv.vg_is_const vg1 y_1 0#u64
          let __t_10 ← do
            if __t_8 then
              let __t_9 ← qbe_tv.vg_cls vg1 x_1
              Aeneas.Std.Result.ok (__t_9 == cc_1)
            else
              Aeneas.Std.Result.ok Bool.false
          if __t_10 then
            let out3 := (Pion.Array.push out1 (qbe_tv.Fact.mk s x_1 (!taken)))
            Aeneas.Std.Result.ok (out3, vg1)
          else
            Aeneas.Std.Result.ok (out1, vg1)
        | _ =>
          Aeneas.Std.Result.ok (out1, vg1)
      else
        Aeneas.Std.Result.ok (out, vg1)
    else
      Aeneas.Std.Result.ok (out, vg)
  | _ =>
    Aeneas.Std.Result.ok (out, vg)

def fact_intersect_loop0.body (__t : Aeneas.Std.I32) (a : (Pion.Array qbe_tv.Fact)) (b : (Pion.Array qbe_tv.Fact)) (__i : Aeneas.Std.I32) (out : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact)) (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact))) := do
  if __i < __t then
    let fa ← Pion.Array.get a __i
    let __t_1 ← qbe_tv.fact_in b fa.vid fa.zero
    let __t_3 ← do
      if __t_1 then
        let __t_2 ← qbe_tv.fact_in out fa.vid fa.zero
        Aeneas.Std.Result.ok (!__t_2)
      else
        Aeneas.Std.Result.ok Bool.false
    let out1 ← do
      if __t_3 then
        let out2 := (Pion.Array.push out fa)
        Aeneas.Std.Result.ok out2
      else
        Aeneas.Std.Result.ok out
    let __i1 := (Pion.I32.add __i 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i1, out1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (__i, out))

def fact_intersect_loop0 (__t : Aeneas.Std.I32) (a : (Pion.Array qbe_tv.Fact)) (b : (Pion.Array qbe_tv.Fact)) (__i : Aeneas.Std.I32) (out : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact)) :=
  Aeneas.Std.loop (fun (__i, out) => qbe_tv.fact_intersect_loop0.body __t a b __i out) (__i, out)

/-- `fn:qbe_tv::fact_intersect` -/
def fact_intersect (a : (Pion.Array qbe_tv.Fact)) (b : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Pion.Array qbe_tv.Fact) := do
  let out := (Pion.Array.ofList [] : (Pion.Array qbe_tv.Fact))
  let __i := 0#i32
  let __t ← Pion.Array.length a
  let (__i1, out1) ← qbe_tv.fact_intersect_loop0 __t a b __i out
  Aeneas.Std.Result.ok out1

def fact_same_set_loop0.body (__t : Aeneas.Std.I32) (a : (Pion.Array qbe_tv.Fact)) (b : (Pion.Array qbe_tv.Fact)) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Bool Aeneas.Std.I32)) := do
  if __i < __t then
    let fa ← Pion.Array.get a __i
    let __t_1 ← qbe_tv.fact_in b fa.vid fa.zero
    if (!__t_1) then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl Bool.false))
    else
      let __i1 := (Pion.I32.add __i 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont __i1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr __i))

def fact_same_set_loop0 (__t : Aeneas.Std.I32) (a : (Pion.Array qbe_tv.Fact)) (b : (Pion.Array qbe_tv.Fact)) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Bool Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun __i => qbe_tv.fact_same_set_loop0.body __t a b __i) __i

def fact_same_set_loop1.body (__t_2 : Aeneas.Std.I32) (b : (Pion.Array qbe_tv.Fact)) (a : (Pion.Array qbe_tv.Fact)) (__i_1 : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Bool Aeneas.Std.I32)) := do
  if __i_1 < __t_2 then
    let fb ← Pion.Array.get b __i_1
    let __t_3 ← qbe_tv.fact_in a fb.vid fb.zero
    if (!__t_3) then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl Bool.false))
    else
      let __i_11 := (Pion.I32.add __i_1 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont __i_11)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr __i_1))

def fact_same_set_loop1 (__t_2 : Aeneas.Std.I32) (b : (Pion.Array qbe_tv.Fact)) (a : (Pion.Array qbe_tv.Fact)) (__i_1 : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Bool Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun __i_1 => qbe_tv.fact_same_set_loop1.body __t_2 b a __i_1) __i_1

/-- `fn:qbe_tv::fact_same_set` -/
def fact_same_set (a : (Pion.Array qbe_tv.Fact)) (b : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result Bool := do
  let __i := 0#i32
  let __t ← Pion.Array.length a
  let __s ← qbe_tv.fact_same_set_loop0 __t a b __i
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr __i1 =>
    let __i_1 := 0#i32
    let __t_2 ← Pion.Array.length b
    let __s1 ← qbe_tv.fact_same_set_loop1 __t_2 b a __i_1
    match __s1 with
    | .inl __r1 => Aeneas.Std.Result.ok __r1
    | .inr __i_11 =>
      Aeneas.Std.Result.ok Bool.true

def push_all_loop0.body (__t : Aeneas.Std.I32) (src : (Pion.Array qbe_tv.Fact)) (__i : Aeneas.Std.I32) (o : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact)) (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact))) := do
  if __i < __t then
    let fa ← Pion.Array.get src __i
    let o1 := (Pion.Array.push o fa)
    let __i1 := (Pion.I32.add __i 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i1, o1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (__i, o))

def push_all_loop0 (__t : Aeneas.Std.I32) (src : (Pion.Array qbe_tv.Fact)) (__i : Aeneas.Std.I32) (o : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact)) :=
  Aeneas.Std.loop (fun (__i, o) => qbe_tv.push_all_loop0.body __t src __i o) (__i, o)

/-- `fn:qbe_tv::push_all` -/
def push_all (src : (Pion.Array qbe_tv.Fact)) (out : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Pion.Array qbe_tv.Fact) := do
  let o := (Pion.Array.copy out)
  let __i := 0#i32
  let __t ← Pion.Array.length src
  let (__i1, o1) ← qbe_tv.push_all_loop0 __t src __i o
  Aeneas.Std.Result.ok o1

def push_indep_loop0.body (__t : Aeneas.Std.I32) (src : (Pion.Array qbe_tv.Fact)) (m : (Pion.Array Bool)) (__i : Aeneas.Std.I32) (o : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact)) (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact))) := do
  if __i < __t then
    let fa ← Pion.Array.get src __i
    let __t_2 ← do
      if fa.vid >= 0#i32 then
        let __t_1 ← Pion.Array.length m
        Aeneas.Std.Result.ok (Decidable.decide (fa.vid < __t_1))
      else
        Aeneas.Std.Result.ok Bool.false
    let __t_4 ← do
      if __t_2 then
        let __t_3 ← Pion.Array.get m fa.vid
        Aeneas.Std.Result.ok (!__t_3)
      else
        Aeneas.Std.Result.ok Bool.false
    let o1 ← do
      if __t_4 then
        let o2 := (Pion.Array.push o fa)
        Aeneas.Std.Result.ok o2
      else
        Aeneas.Std.Result.ok o
    let __i1 := (Pion.I32.add __i 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i1, o1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (__i, o))

def push_indep_loop0 (__t : Aeneas.Std.I32) (src : (Pion.Array qbe_tv.Fact)) (m : (Pion.Array Bool)) (__i : Aeneas.Std.I32) (o : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact)) :=
  Aeneas.Std.loop (fun (__i, o) => qbe_tv.push_indep_loop0.body __t src m __i o) (__i, o)

/-- `fn:qbe_tv::push_indep` -/
def push_indep (m : (Pion.Array Bool)) (src : (Pion.Array qbe_tv.Fact)) (out : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Pion.Array qbe_tv.Fact) := do
  let o := (Pion.Array.copy out)
  let __i := 0#i32
  let __t ← Pion.Array.length src
  let (__i1, o1) ← qbe_tv.push_indep_loop0 __t src m __i o
  Aeneas.Std.Result.ok o1

/-- `fn:qbe_tv::chain_enter` -/
def chain_enter (vg : qbe_tv.ValGraph) (f : qbe_tv.Func) (vids : (Pion.Array Aeneas.Std.I32)) (facts : (Pion.Array qbe_tv.Fact)) (cf : (Pion.Array qbe_tv.Fact)) (sc : Aeneas.Std.I32) (sj : Aeneas.Std.I32) (edge : Bool) :
    Aeneas.Std.Result ((Pion.Array qbe_tv.Fact) × qbe_tv.ValGraph) := do
  let (ef, vg1) ← do
    if edge then
      let (__t_1, vg2) ← qbe_tv.edge_facts vg f vids sc sj
      Aeneas.Std.Result.ok (__t_1, vg2)
    else
      Aeneas.Std.Result.ok ((Pion.Array.ofList [] : (Pion.Array qbe_tv.Fact)), vg)
  let m ← qbe_tv.blk_mentions_table vg1 sj
  let o1 ← qbe_tv.push_indep m cf (Pion.Array.ofList [] : (Pion.Array qbe_tv.Fact))
  let o2 ← qbe_tv.push_indep m ef o1
  let __t_6 ← qbe_tv.facts_of facts sj
  let __t_7 ← qbe_tv.push_all __t_6 o2
  Aeneas.Std.Result.ok (__t_7, vg1)

/-- `fn:qbe_tv::edge_cf_set` -/
def edge_cf_set (vg : qbe_tv.ValGraph) (f : qbe_tv.Func) (vids : (Pion.Array Aeneas.Std.I32)) (cf : (Pion.Array qbe_tv.Fact)) (sp : Aeneas.Std.I32) (sh : Aeneas.Std.I32) (tcv : Aeneas.Std.I32) (tz : Bool) :
    Aeneas.Std.Result ((Pion.Array qbe_tv.Fact) × qbe_tv.ValGraph) := do
  let (ef, vg1) ← qbe_tv.edge_facts vg f vids sp sh
  let out ← qbe_tv.push_all ef cf
  let __t_3 ← qbe_tv.vg_valid vg1 tcv
  if __t_3 then
    let out1 := (Pion.Array.push out (qbe_tv.Fact.mk sh tcv tz))
    Aeneas.Std.Result.ok (out1, vg1)
  else
    Aeneas.Std.Result.ok (out, vg1)

/-- `fn:qbe_tv::phi_leaf_of` -/
def phi_leaf_of (vg : qbe_tv.ValGraph) (f : qbe_tv.Func) (sh : Aeneas.Std.I32) (v : Aeneas.Std.I32) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  let __t ← qbe_tv.vg_valid vg v
  if (!__t) then
    Aeneas.Std.Result.ok (-1)#i32
  else
    let __t_1 ← Pion.Array.get vg.nodes v
    match __t_1 with
    | .SPhi c b k =>
      let __t_5 ← do
        if ((b == sh) && (Decidable.decide (k >= 0#i32))) then
          let __t_3 ← Pion.Array.get f.blocks sh
          let __t_4 ← Pion.Array.length __t_3.phis
          Aeneas.Std.Result.ok (Decidable.decide (k < __t_4))
        else
          Aeneas.Std.Result.ok Bool.false
      if __t_5 then
        let __t_6 ← Pion.Array.get f.blocks sh
        let __t_7 ← Pion.Array.get __t_6.phis k
        let __t_8 := (__t_7.cls == c)
        Aeneas.Std.Result.ok (if __t_8 then k else (-1)#i32)
      else
        let __t_81 := Bool.false
        Aeneas.Std.Result.ok (if __t_81 then k else (-1)#i32)
    | .SUn .W .Copy p =>
      let __t_9 ← qbe_tv.vg_valid vg p
      if __t_9 then
        let __t_10 ← Pion.Array.get vg.nodes p
        match __t_10 with
        | .SPhi .L b_1 k_1 =>
          let __t_14 ← do
            if ((b_1 == sh) && (Decidable.decide (k_1 >= 0#i32))) then
              let __t_12 ← Pion.Array.get f.blocks sh
              let __t_13 ← Pion.Array.length __t_12.phis
              Aeneas.Std.Result.ok (Decidable.decide (k_1 < __t_13))
            else
              Aeneas.Std.Result.ok Bool.false
          if __t_14 then
            let __t_15 ← Pion.Array.get f.blocks sh
            let __t_16 ← Pion.Array.get __t_15.phis k_1
            let __t_17 := (__t_16.cls == qbe_tv.Cls.L)
            Aeneas.Std.Result.ok (if __t_17 then k_1 else (-1)#i32)
          else
            let __t_171 := Bool.false
            Aeneas.Std.Result.ok (if __t_171 then k_1 else (-1)#i32)
        | _ =>
          Aeneas.Std.Result.ok (-1)#i32
      else
        Aeneas.Std.Result.ok (-1)#i32
    | _ =>
      Aeneas.Std.Result.ok (-1)#i32

/-- `fn:qbe_tv::phi_leaf_cls` -/
def phi_leaf_cls (vg : qbe_tv.ValGraph) (v : Aeneas.Std.I32) :
    Aeneas.Std.Result qbe_tv.Cls := do
  let __t ← qbe_tv.vg_valid vg v
  if (!__t) then
    Aeneas.Std.Result.ok qbe_tv.Cls.L
  else
    let __t_1 ← Pion.Array.get vg.nodes v
    match __t_1 with
    | .SPhi c _ _ =>
      Aeneas.Std.Result.ok c
    | .SUn .W .Copy _ =>
      Aeneas.Std.Result.ok qbe_tv.Cls.W
    | _ =>
      Aeneas.Std.Result.ok qbe_tv.Cls.L

/-- `fn:qbe_tv::phi_entry_fact` -/
def phi_entry_fact (vg : qbe_tv.ValGraph) (f : qbe_tv.Func) (vids : (Pion.Array Aeneas.Std.I32)) (es : (Pion.Array qbe_tv.Fact)) (sp : Aeneas.Std.I32) (sh : Aeneas.Std.I32) (v : Aeneas.Std.I32) (zero : Bool) :
    Aeneas.Std.Result (Bool × qbe_tv.ValGraph) := do
  let k ← qbe_tv.phi_leaf_of vg f sh v
  if k < 0#i32 then
    Aeneas.Std.Result.ok (Bool.false, vg)
  else
    let c ← qbe_tv.phi_leaf_cls vg v
    let ai ← qbe_tv.phi_arm_index f sh k sp
    let __t_7 ← do
      if ai < 0#i32 then
        Aeneas.Std.Result.ok Bool.true
      else
        let __t_3 ← Pion.Array.get f.blocks sh
        let __t_4 ← Pion.Array.get __t_3.phis k
        let __t_5 ← Pion.Array.get __t_4.arms ai
        let __t_6 ← qbe_tv.atom_known vids __t_5.value
        Aeneas.Std.Result.ok (!__t_6)
    if __t_7 then
      Aeneas.Std.Result.ok (Bool.false, vg)
    else
      let __t_8 ← Pion.Array.get f.blocks sh
      let __t_9 ← Pion.Array.get __t_8.phis k
      let __t_10 ← Pion.Array.get __t_9.arms ai
      let (av, vg1) ← qbe_tv.atom_use vg vids c __t_10.value
      let (cv, vg2) ← qbe_tv.apply_facts vg1 es av
      let __t_15 ← qbe_tv.vg_const vg2 cv
      match __t_15 with
      | .some x =>
        Aeneas.Std.Result.ok (((x == 0#u64) == zero), vg2)
      | .none =>
        Aeneas.Std.Result.ok (Bool.false, vg2)

def entry_ok_loop0.body (__t_2 : Aeneas.Std.I32) (entry : (Pion.Array qbe_tv.Fact)) (m : (Pion.Array Bool)) (es : (Pion.Array qbe_tv.Fact)) (f : qbe_tv.Func) (vids : (Pion.Array Aeneas.Std.I32)) (sp : Aeneas.Std.I32) (sh : Aeneas.Std.I32) (__i : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.ValGraph) (Sum (Bool × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph))) := do
  if __i < __t_2 then
    let fa ← Pion.Array.get entry __i
    let __t_4 ← do
      if fa.vid >= 0#i32 then
        let __t_3 ← Pion.Array.length m
        Aeneas.Std.Result.ok (Decidable.decide (fa.vid < __t_3))
      else
        Aeneas.Std.Result.ok Bool.false
    let __t_6 ← do
      if __t_4 then
        let __t_5 ← Pion.Array.get m fa.vid
        Aeneas.Std.Result.ok (!__t_5)
      else
        Aeneas.Std.Result.ok Bool.false
    let carried ← do
      if __t_6 then
        let __t_7 ← qbe_tv.fact_in es fa.vid fa.zero
        Aeneas.Std.Result.ok __t_7
      else
        Aeneas.Std.Result.ok Bool.false
    let (__t_11, vg1) ← do
      if (!carried) then
        let (__t_10, vg2) ← qbe_tv.phi_entry_fact vg f vids es sp sh fa.vid fa.zero
        Aeneas.Std.Result.ok ((!__t_10), vg2)
      else
        Aeneas.Std.Result.ok (Bool.false, vg)
    if __t_11 then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (Bool.false, vg1)))
    else
      let __i1 := (Pion.I32.add __i 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i1, vg1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (__i, vg)))

def entry_ok_loop0 (__t_2 : Aeneas.Std.I32) (entry : (Pion.Array qbe_tv.Fact)) (m : (Pion.Array Bool)) (es : (Pion.Array qbe_tv.Fact)) (f : qbe_tv.Func) (vids : (Pion.Array Aeneas.Std.I32)) (sp : Aeneas.Std.I32) (sh : Aeneas.Std.I32) (__i : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Sum (Bool × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph)) :=
  Aeneas.Std.loop (fun (__i, vg) => qbe_tv.entry_ok_loop0.body __t_2 entry m es f vids sp sh __i vg) (__i, vg)

/-- `fn:qbe_tv::entry_ok` -/
def entry_ok (vg : qbe_tv.ValGraph) (f : qbe_tv.Func) (vids : (Pion.Array Aeneas.Std.I32)) (es : (Pion.Array qbe_tv.Fact)) (entry : (Pion.Array qbe_tv.Fact)) (sp : Aeneas.Std.I32) (sh : Aeneas.Std.I32) :
    Aeneas.Std.Result (Bool × qbe_tv.ValGraph) := do
  let __t ← Pion.Array.length entry
  if __t = 0#i32 then
    Aeneas.Std.Result.ok (Bool.true, vg)
  else
    let m ← qbe_tv.blk_mentions_table vg sh
    let __i := 0#i32
    let __t_2 ← Pion.Array.length entry
    let __s ← qbe_tv.entry_ok_loop0 __t_2 entry m es f vids sp sh __i vg
    match __s with
    | .inl __r => Aeneas.Std.Result.ok __r
    | .inr (__i1, vg1) =>
      Aeneas.Std.Result.ok (Bool.true, vg1)

/-- `fn:qbe_tv::facts_cap` -/
def facts_cap :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  Aeneas.Std.Result.ok 16#i32

def edge_set_of_loop0.body (__t_2 : Aeneas.Std.I32) (ef : (Pion.Array qbe_tv.Fact)) (s : Aeneas.Std.I32) (__i : Aeneas.Std.I32) (out : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact)) (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact))) := do
  if __i < __t_2 then
    let fa ← Pion.Array.get ef __i
    let __t_3 ← qbe_tv.fact_in out fa.vid fa.zero
    let out1 ← do
      if (!__t_3) then
        let out2 := (Pion.Array.push out (qbe_tv.Fact.mk s fa.vid fa.zero))
        Aeneas.Std.Result.ok out2
      else
        Aeneas.Std.Result.ok out
    let __i1 := (Pion.I32.add __i 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i1, out1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (__i, out))

def edge_set_of_loop0 (__t_2 : Aeneas.Std.I32) (ef : (Pion.Array qbe_tv.Fact)) (s : Aeneas.Std.I32) (__i : Aeneas.Std.I32) (out : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact)) :=
  Aeneas.Std.loop (fun (__i, out) => qbe_tv.edge_set_of_loop0.body __t_2 ef s __i out) (__i, out)

def edge_set_of_loop1.body (__t_4 : Aeneas.Std.I32) (pf : (Pion.Array qbe_tv.Fact)) (s : Aeneas.Std.I32) (__i_1 : Aeneas.Std.I32) (out : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact)) (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact))) := do
  if __i_1 < __t_4 then
    let fa_1 ← Pion.Array.get pf __i_1
    let __t_5 ← qbe_tv.fact_in out fa_1.vid fa_1.zero
    let out1 ← do
      if (!__t_5) then
        let out2 := (Pion.Array.push out (qbe_tv.Fact.mk s fa_1.vid fa_1.zero))
        Aeneas.Std.Result.ok out2
      else
        Aeneas.Std.Result.ok out
    let __i_11 := (Pion.I32.add __i_1 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i_11, out1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (__i_1, out))

def edge_set_of_loop1 (__t_4 : Aeneas.Std.I32) (pf : (Pion.Array qbe_tv.Fact)) (s : Aeneas.Std.I32) (__i_1 : Aeneas.Std.I32) (out : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact)) :=
  Aeneas.Std.loop (fun (__i_1, out) => qbe_tv.edge_set_of_loop1.body __t_4 pf s __i_1 out) (__i_1, out)

/-- `fn:qbe_tv::edge_set_of` -/
def edge_set_of (vg : qbe_tv.ValGraph) (f : qbe_tv.Func) (vids : (Pion.Array Aeneas.Std.I32)) (pf : (Pion.Array qbe_tv.Fact)) (p : Aeneas.Std.I32) (s : Aeneas.Std.I32) :
    Aeneas.Std.Result ((Pion.Array qbe_tv.Fact) × qbe_tv.ValGraph) := do
  let out := (Pion.Array.ofList [] : (Pion.Array qbe_tv.Fact))
  let (ef, vg1) ← qbe_tv.edge_facts vg f vids p s
  let __i := 0#i32
  let __t_2 ← Pion.Array.length ef
  let (__i1, out1) ← qbe_tv.edge_set_of_loop0 __t_2 ef s __i out
  let __i_1 := 0#i32
  let __t_4 ← Pion.Array.length pf
  let (__i_11, out2) ← qbe_tv.edge_set_of_loop1 __t_4 pf s __i_1 out1
  Aeneas.Std.Result.ok (out2, vg1)

def compute_facts_loop0.body (__t_2 : Aeneas.Std.I32) (rpo : (Pion.Array Aeneas.Std.I32)) (__i : Aeneas.Std.I32) (inr_ : (Pion.Array Bool)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Bool)) (Aeneas.Std.I32 × (Pion.Array Bool))) := do
  if __i < __t_2 then
    let b ← Pion.Array.get rpo __i
    let __t_3 := b
    let inr_1 ← Pion.Array.set inr_ __t_3 Bool.true
    let __i1 := (Pion.I32.add __i 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i1, inr_1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (__i, inr_))

def compute_facts_loop0 (__t_2 : Aeneas.Std.I32) (rpo : (Pion.Array Aeneas.Std.I32)) (__i : Aeneas.Std.I32) (inr_ : (Pion.Array Bool)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Bool)) :=
  Aeneas.Std.loop (fun (__i, inr_) => qbe_tv.compute_facts_loop0.body __t_2 rpo __i inr_) (__i, inr_)

def compute_facts_loop2.body (ns : Aeneas.Std.I32) (tm : qbe_tv.Term) (nb : Aeneas.Std.I32) (y : Aeneas.Std.I32) (k : Aeneas.Std.I32) (pfrom : (Pion.Array Aeneas.Std.I32)) (phead : (Pion.Array Aeneas.Std.I32)) (pnext : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32)) (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32))) := do
  if k < ns then
    let s ← qbe_tv.term_succ tm k
    let __t_11 ← do
      if ((Decidable.decide (s >= 0#i32)) && (Decidable.decide (s < nb))) then
        if k = 1#i32 then
          let __t_9 ← qbe_tv.term_succ tm 0#i32
          let __t_10 := (__t_9 == s)
          Aeneas.Std.Result.ok (!__t_10)
        else
          let __t_101 := Bool.false
          Aeneas.Std.Result.ok (!__t_101)
      else
        Aeneas.Std.Result.ok Bool.false
    let (pfrom1, pnext1, phead1) ← do
      if __t_11 then
        let pfrom2 := (Pion.Array.push pfrom y)
        let __t_12 ← Pion.Array.get phead s
        let pnext2 := (Pion.Array.push pnext __t_12)
        let __t_13 := s
        let __t_14 ← Pion.Array.length pfrom2
        let phead2 ← Pion.Array.set phead __t_13 (Pion.I32.sub __t_14 1#i32)
        Aeneas.Std.Result.ok (pfrom2, pnext2, phead2)
      else
        Aeneas.Std.Result.ok (pfrom, pnext, phead)
    let k1 := (Pion.I32.add k 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (k1, pfrom1, phead1, pnext1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (k, pfrom, phead, pnext))

def compute_facts_loop2 (ns : Aeneas.Std.I32) (tm : qbe_tv.Term) (nb : Aeneas.Std.I32) (y : Aeneas.Std.I32) (k : Aeneas.Std.I32) (pfrom : (Pion.Array Aeneas.Std.I32)) (phead : (Pion.Array Aeneas.Std.I32)) (pnext : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32)) :=
  Aeneas.Std.loop (fun (k, pfrom, phead, pnext) => qbe_tv.compute_facts_loop2.body ns tm nb y k pfrom phead pnext) (k, pfrom, phead, pnext)

def compute_facts_loop1.body (__t_5 : Aeneas.Std.I32) (rpo : (Pion.Array Aeneas.Std.I32)) (f : qbe_tv.Func) (nb : Aeneas.Std.I32) (__i_1 : Aeneas.Std.I32) (pfrom : (Pion.Array Aeneas.Std.I32)) (phead : (Pion.Array Aeneas.Std.I32)) (pnext : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32)) (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32))) := do
  if __i_1 < __t_5 then
    let y ← Pion.Array.get rpo __i_1
    let __t_6 ← Pion.Array.get f.blocks y
    let tm := __t_6.term
    let ns ← qbe_tv.term_nsucc tm
    let k := 0#i32
    let (k1, pfrom1, phead1, pnext1) ← qbe_tv.compute_facts_loop2 ns tm nb y k pfrom phead pnext
    let __i_11 := (Pion.I32.add __i_1 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i_11, pfrom1, phead1, pnext1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (__i_1, pfrom, phead, pnext))

def compute_facts_loop1 (__t_5 : Aeneas.Std.I32) (rpo : (Pion.Array Aeneas.Std.I32)) (f : qbe_tv.Func) (nb : Aeneas.Std.I32) (__i_1 : Aeneas.Std.I32) (pfrom : (Pion.Array Aeneas.Std.I32)) (phead : (Pion.Array Aeneas.Std.I32)) (pnext : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32)) :=
  Aeneas.Std.loop (fun (__i_1, pfrom, phead, pnext) => qbe_tv.compute_facts_loop1.body __t_5 rpo f nb __i_1 pfrom phead pnext) (__i_1, pfrom, phead, pnext)

def compute_facts_loop3.body (nb : Aeneas.Std.I32) (i0 : Aeneas.Std.I32) (by_blk : (Pion.Array (Pion.Array qbe_tv.Fact))) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array (Pion.Array qbe_tv.Fact))) (Aeneas.Std.I32 × (Pion.Array (Pion.Array qbe_tv.Fact)))) := do
  if i0 < nb then
    let empty := (Pion.Array.ofList [] : (Pion.Array qbe_tv.Fact))
    let by_blk1 := (Pion.Array.push by_blk empty)
    let i01 := (Pion.I32.add i0 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (i01, by_blk1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (i0, by_blk))

def compute_facts_loop3 (nb : Aeneas.Std.I32) (i0 : Aeneas.Std.I32) (by_blk : (Pion.Array (Pion.Array qbe_tv.Fact))) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array (Pion.Array qbe_tv.Fact))) :=
  Aeneas.Std.loop (fun (i0, by_blk) => qbe_tv.compute_facts_loop3.body nb i0 by_blk) (i0, by_blk)

def compute_facts_loop6.body (pfrom : (Pion.Array Aeneas.Std.I32)) (known : (Pion.Array Bool)) (by_blk : (Pion.Array (Pion.Array qbe_tv.Fact))) (f : qbe_tv.Func) (vids : (Pion.Array Aeneas.Std.I32)) (b_1 : Aeneas.Std.I32) (pnext : (Pion.Array Aeneas.Std.I32)) (e : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) («have» : Bool) (cand : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.ValGraph × Bool × (Pion.Array qbe_tv.Fact)) (Aeneas.Std.I32 × qbe_tv.ValGraph × Bool × (Pion.Array qbe_tv.Fact))) := do
  if e >= 0#i32 then
    let p ← Pion.Array.get pfrom e
    let __t_21 ← Pion.Array.get known p
    let (vg1, cand1, have1) ← do
      if __t_21 then
        let __t_22 ← Pion.Array.get by_blk p
        let (set, vg2) ← qbe_tv.edge_set_of vg f vids __t_22 p b_1
        if «have» then
          let cand2 ← qbe_tv.fact_intersect cand set
          Aeneas.Std.Result.ok (vg2, cand2, «have»)
        else
          let cand3 := set
          let have2 := Bool.true
          Aeneas.Std.Result.ok (vg2, cand3, have2)
      else
        Aeneas.Std.Result.ok (vg, cand, «have»)
    let e1 ← Pion.Array.get pnext e
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (e1, vg1, have1, cand1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (e, vg, «have», cand))

def compute_facts_loop6 (pfrom : (Pion.Array Aeneas.Std.I32)) (known : (Pion.Array Bool)) (by_blk : (Pion.Array (Pion.Array qbe_tv.Fact))) (f : qbe_tv.Func) (vids : (Pion.Array Aeneas.Std.I32)) (b_1 : Aeneas.Std.I32) (pnext : (Pion.Array Aeneas.Std.I32)) (e : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) («have» : Bool) (cand : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph × Bool × (Pion.Array qbe_tv.Fact)) :=
  Aeneas.Std.loop (fun (e, vg, «have», cand) => qbe_tv.compute_facts_loop6.body pfrom known by_blk f vids b_1 pnext e vg «have» cand) (e, vg, «have», cand)

def compute_facts_loop7.body (__t_29 : Aeneas.Std.I32) (cand : (Pion.Array qbe_tv.Fact)) (cap : Aeneas.Std.I32) (m : (Pion.Array Bool)) (__i_2 : Aeneas.Std.I32) (keep : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact)) (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact))) := do
  if __i_2 < __t_29 then
    let fa ← Pion.Array.get cand __i_2
    let __t_30 ← Pion.Array.length keep
    let __t_32 ← do
      if ((Decidable.decide (__t_30 < cap)) && (Decidable.decide (fa.vid >= 0#i32))) then
        let __t_31 ← Pion.Array.length m
        Aeneas.Std.Result.ok (Decidable.decide (fa.vid < __t_31))
      else
        Aeneas.Std.Result.ok Bool.false
    let __t_34 ← do
      if __t_32 then
        let __t_33 ← Pion.Array.get m fa.vid
        Aeneas.Std.Result.ok (!__t_33)
      else
        Aeneas.Std.Result.ok Bool.false
    let __t_36 ← do
      if __t_34 then
        let __t_35 ← qbe_tv.fact_in keep fa.vid fa.zero
        Aeneas.Std.Result.ok (!__t_35)
      else
        Aeneas.Std.Result.ok Bool.false
    let keep1 ← do
      if __t_36 then
        let keep2 := (Pion.Array.push keep fa)
        Aeneas.Std.Result.ok keep2
      else
        Aeneas.Std.Result.ok keep
    let __i_21 := (Pion.I32.add __i_2 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i_21, keep1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (__i_2, keep))

def compute_facts_loop7 (__t_29 : Aeneas.Std.I32) (cand : (Pion.Array qbe_tv.Fact)) (cap : Aeneas.Std.I32) (m : (Pion.Array Bool)) (__i_2 : Aeneas.Std.I32) (keep : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact)) :=
  Aeneas.Std.loop (fun (__i_2, keep) => qbe_tv.compute_facts_loop7.body __t_29 cand cap m __i_2 keep) (__i_2, keep)

def compute_facts_loop5.body (n : Aeneas.Std.I32) (rpo : (Pion.Array Aeneas.Std.I32)) (phead : (Pion.Array Aeneas.Std.I32)) (pfrom : (Pion.Array Aeneas.Std.I32)) (f : qbe_tv.Func) (vids : (Pion.Array Aeneas.Std.I32)) (pnext : (Pion.Array Aeneas.Std.I32)) (cap : Aeneas.Std.I32) (r : Aeneas.Std.I32) (known : (Pion.Array Bool)) (by_blk : (Pion.Array (Pion.Array qbe_tv.Fact))) (vg : qbe_tv.ValGraph) (changed : Bool) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Bool) × (Pion.Array (Pion.Array qbe_tv.Fact)) × qbe_tv.ValGraph × Bool) (Aeneas.Std.I32 × (Pion.Array Bool) × (Pion.Array (Pion.Array qbe_tv.Fact)) × qbe_tv.ValGraph × Bool)) := do
  if r < n then
    let b_1 ← Pion.Array.get rpo r
    let cand := (Pion.Array.ofList [] : (Pion.Array qbe_tv.Fact))
    let «have» := Bool.false
    let e ← Pion.Array.get phead b_1
    let (e1, vg1, have1, cand1) ← qbe_tv.compute_facts_loop6 pfrom known by_blk f vids b_1 pnext e vg «have» cand
    let (by_blk1, known1, changed1) ← do
      if have1 then
        let keep := (Pion.Array.ofList [] : (Pion.Array qbe_tv.Fact))
        let __t_27 ← Pion.Array.length cand1
        let keep1 ← do
          if __t_27 > 0#i32 then
            let m ← qbe_tv.blk_mentions_table vg1 b_1
            let __i_2 := 0#i32
            let __t_29 ← Pion.Array.length cand1
            let (__i_21, keep2) ← qbe_tv.compute_facts_loop7 __t_29 cand1 cap m __i_2 keep
            Aeneas.Std.Result.ok keep2
          else
            Aeneas.Std.Result.ok keep
        let __t_37 ← Pion.Array.get known b_1
        let __t_40 ← do
          if (!__t_37) then
            Aeneas.Std.Result.ok Bool.true
          else
            let __t_38 ← Pion.Array.get by_blk b_1
            let __t_39 ← qbe_tv.fact_same_set __t_38 keep1
            Aeneas.Std.Result.ok (!__t_39)
        if __t_40 then
          let __t_41 := b_1
          let by_blk2 ← Pion.Array.set by_blk __t_41 keep1
          let __t_43 := b_1
          let known2 ← Pion.Array.set known __t_43 Bool.true
          let changed2 := Bool.true
          Aeneas.Std.Result.ok (by_blk2, known2, changed2)
        else
          Aeneas.Std.Result.ok (by_blk, known, changed)
      else
        Aeneas.Std.Result.ok (by_blk, known, changed)
    let r1 := (Pion.I32.add r 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (r1, known1, by_blk1, vg1, changed1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (r, known, by_blk, vg, changed))

def compute_facts_loop5 (n : Aeneas.Std.I32) (rpo : (Pion.Array Aeneas.Std.I32)) (phead : (Pion.Array Aeneas.Std.I32)) (pfrom : (Pion.Array Aeneas.Std.I32)) (f : qbe_tv.Func) (vids : (Pion.Array Aeneas.Std.I32)) (pnext : (Pion.Array Aeneas.Std.I32)) (cap : Aeneas.Std.I32) (r : Aeneas.Std.I32) (known : (Pion.Array Bool)) (by_blk : (Pion.Array (Pion.Array qbe_tv.Fact))) (vg : qbe_tv.ValGraph) (changed : Bool) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Bool) × (Pion.Array (Pion.Array qbe_tv.Fact)) × qbe_tv.ValGraph × Bool) :=
  Aeneas.Std.loop (fun (r, known, by_blk, vg, changed) => qbe_tv.compute_facts_loop5.body n rpo phead pfrom f vids pnext cap r known by_blk vg changed) (r, known, by_blk, vg, changed)

def compute_facts_loop4.body (n : Aeneas.Std.I32) (rpo : (Pion.Array Aeneas.Std.I32)) (phead : (Pion.Array Aeneas.Std.I32)) (pfrom : (Pion.Array Aeneas.Std.I32)) (f : qbe_tv.Func) (vids : (Pion.Array Aeneas.Std.I32)) (pnext : (Pion.Array Aeneas.Std.I32)) (cap : Aeneas.Std.I32) (changed : Bool) (rounds : Aeneas.Std.I32) (known : (Pion.Array Bool)) (by_blk : (Pion.Array (Pion.Array qbe_tv.Fact))) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Bool × Aeneas.Std.I32 × (Pion.Array Bool) × (Pion.Array (Pion.Array qbe_tv.Fact)) × qbe_tv.ValGraph) (Bool × Aeneas.Std.I32 × (Pion.Array Bool) × (Pion.Array (Pion.Array qbe_tv.Fact)) × qbe_tv.ValGraph)) := do
  if (changed && (Decidable.decide (rounds < (Pion.I32.add n 3#i32)))) then
    let changed1 := Bool.false
    let rounds1 := (Pion.I32.add rounds 1#i32)
    let r := 1#i32
    let (r1, known1, by_blk1, vg1, changed2) ← qbe_tv.compute_facts_loop5 n rpo phead pfrom f vids pnext cap r known by_blk vg changed1
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (changed2, rounds1, known1, by_blk1, vg1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (changed, rounds, known, by_blk, vg))

def compute_facts_loop4 (n : Aeneas.Std.I32) (rpo : (Pion.Array Aeneas.Std.I32)) (phead : (Pion.Array Aeneas.Std.I32)) (pfrom : (Pion.Array Aeneas.Std.I32)) (f : qbe_tv.Func) (vids : (Pion.Array Aeneas.Std.I32)) (pnext : (Pion.Array Aeneas.Std.I32)) (cap : Aeneas.Std.I32) (changed : Bool) (rounds : Aeneas.Std.I32) (known : (Pion.Array Bool)) (by_blk : (Pion.Array (Pion.Array qbe_tv.Fact))) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Bool × Aeneas.Std.I32 × (Pion.Array Bool) × (Pion.Array (Pion.Array qbe_tv.Fact)) × qbe_tv.ValGraph) :=
  Aeneas.Std.loop (fun (changed, rounds, known, by_blk, vg) => qbe_tv.compute_facts_loop4.body n rpo phead pfrom f vids pnext cap changed rounds known by_blk vg) (changed, rounds, known, by_blk, vg)

def compute_facts_loop11.body (pfrom : (Pion.Array Aeneas.Std.I32)) (by_blk : (Pion.Array (Pion.Array qbe_tv.Fact))) (fa_1 : qbe_tv.Fact) (f : qbe_tv.Func) (vids : (Pion.Array Aeneas.Std.I32)) (b_2 : Aeneas.Std.I32) (pnext : (Pion.Array Aeneas.Std.I32)) (e_1 : Aeneas.Std.I32) (ok_ : Bool) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × Bool × qbe_tv.ValGraph) (Aeneas.Std.I32 × Bool × qbe_tv.ValGraph)) := do
  if ((Decidable.decide (e_1 >= 0#i32)) && ok_) then
    let p_1 ← Pion.Array.get pfrom e_1
    let __t_52 ← Pion.Array.get by_blk p_1
    let __t_53 ← qbe_tv.fact_in __t_52 fa_1.vid fa_1.zero
    let (vg1, ok_1) ← do
      if (!__t_53) then
        let (ef, vg2) ← qbe_tv.edge_facts vg f vids p_1 b_2
        let __t_56 ← qbe_tv.fact_in ef fa_1.vid fa_1.zero
        if (!__t_56) then
          let ok_2 := Bool.false
          Aeneas.Std.Result.ok (vg2, ok_2)
        else
          Aeneas.Std.Result.ok (vg2, ok_)
      else
        Aeneas.Std.Result.ok (vg, ok_)
    let e_11 ← Pion.Array.get pnext e_1
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (e_11, ok_1, vg1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (e_1, ok_, vg))

def compute_facts_loop11 (pfrom : (Pion.Array Aeneas.Std.I32)) (by_blk : (Pion.Array (Pion.Array qbe_tv.Fact))) (fa_1 : qbe_tv.Fact) (f : qbe_tv.Func) (vids : (Pion.Array Aeneas.Std.I32)) (b_2 : Aeneas.Std.I32) (pnext : (Pion.Array Aeneas.Std.I32)) (e_1 : Aeneas.Std.I32) (ok_ : Bool) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Aeneas.Std.I32 × Bool × qbe_tv.ValGraph) :=
  Aeneas.Std.loop (fun (e_1, ok_, vg) => qbe_tv.compute_facts_loop11.body pfrom by_blk fa_1 f vids b_2 pnext e_1 ok_ vg) (e_1, ok_, vg)

def compute_facts_loop10.body (__t_49 : Aeneas.Std.I32) (__t_48 : (Pion.Array qbe_tv.Fact)) (phead : (Pion.Array Aeneas.Std.I32)) (b_2 : Aeneas.Std.I32) (pfrom : (Pion.Array Aeneas.Std.I32)) (by_blk : (Pion.Array (Pion.Array qbe_tv.Fact))) (f : qbe_tv.Func) (vids : (Pion.Array Aeneas.Std.I32)) (pnext : (Pion.Array Aeneas.Std.I32)) (__i_3 : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) (keep_1 : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.ValGraph × (Pion.Array qbe_tv.Fact)) (Aeneas.Std.I32 × qbe_tv.ValGraph × (Pion.Array qbe_tv.Fact))) := do
  if __i_3 < __t_49 then
    let fa_1 ← Pion.Array.get __t_48 __i_3
    let ok_ := Bool.true
    let e_1 ← Pion.Array.get phead b_2
    let (e_11, ok_1, vg1) ← qbe_tv.compute_facts_loop11 pfrom by_blk fa_1 f vids b_2 pnext e_1 ok_ vg
    let keep_11 ← do
      if ok_1 then
        let keep_12 := (Pion.Array.push keep_1 fa_1)
        Aeneas.Std.Result.ok keep_12
      else
        Aeneas.Std.Result.ok keep_1
    let __i_31 := (Pion.I32.add __i_3 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i_31, vg1, keep_11))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (__i_3, vg, keep_1))

def compute_facts_loop10 (__t_49 : Aeneas.Std.I32) (__t_48 : (Pion.Array qbe_tv.Fact)) (phead : (Pion.Array Aeneas.Std.I32)) (b_2 : Aeneas.Std.I32) (pfrom : (Pion.Array Aeneas.Std.I32)) (by_blk : (Pion.Array (Pion.Array qbe_tv.Fact))) (f : qbe_tv.Func) (vids : (Pion.Array Aeneas.Std.I32)) (pnext : (Pion.Array Aeneas.Std.I32)) (__i_3 : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) (keep_1 : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph × (Pion.Array qbe_tv.Fact)) :=
  Aeneas.Std.loop (fun (__i_3, vg, keep_1) => qbe_tv.compute_facts_loop10.body __t_49 __t_48 phead b_2 pfrom by_blk f vids pnext __i_3 vg keep_1) (__i_3, vg, keep_1)

def compute_facts_loop9.body (n : Aeneas.Std.I32) (rpo : (Pion.Array Aeneas.Std.I32)) (phead : (Pion.Array Aeneas.Std.I32)) (pfrom : (Pion.Array Aeneas.Std.I32)) (f : qbe_tv.Func) (vids : (Pion.Array Aeneas.Std.I32)) (pnext : (Pion.Array Aeneas.Std.I32)) (r_1 : Aeneas.Std.I32) (by_blk : (Pion.Array (Pion.Array qbe_tv.Fact))) (vg : qbe_tv.ValGraph) (pruning : Bool) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array (Pion.Array qbe_tv.Fact)) × qbe_tv.ValGraph × Bool) (Aeneas.Std.I32 × (Pion.Array (Pion.Array qbe_tv.Fact)) × qbe_tv.ValGraph × Bool)) := do
  if r_1 < n then
    let b_2 ← Pion.Array.get rpo r_1
    let __t_46 ← Pion.Array.get by_blk b_2
    let __t_47 ← Pion.Array.length __t_46
    let (vg1, by_blk1, pruning1) ← do
      if __t_47 > 0#i32 then
        let keep_1 := (Pion.Array.ofList [] : (Pion.Array qbe_tv.Fact))
        let __t_48 ← Pion.Array.get by_blk b_2
        let __i_3 := 0#i32
        let __t_49 ← Pion.Array.length __t_48
        let (__i_31, vg2, keep_11) ← qbe_tv.compute_facts_loop10 __t_49 __t_48 phead b_2 pfrom by_blk f vids pnext __i_3 vg keep_1
        let __t_58 ← Pion.Array.length keep_11
        let __t_59 ← Pion.Array.get by_blk b_2
        let __t_60 ← Pion.Array.length __t_59
        if __t_58 ≠ __t_60 then
          let __t_61 := b_2
          let by_blk2 ← Pion.Array.set by_blk __t_61 keep_11
          let pruning2 := Bool.true
          Aeneas.Std.Result.ok (vg2, by_blk2, pruning2)
        else
          Aeneas.Std.Result.ok (vg2, by_blk, pruning)
      else
        Aeneas.Std.Result.ok (vg, by_blk, pruning)
    let r_11 := (Pion.I32.add r_1 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (r_11, by_blk1, vg1, pruning1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (r_1, by_blk, vg, pruning))

def compute_facts_loop9 (n : Aeneas.Std.I32) (rpo : (Pion.Array Aeneas.Std.I32)) (phead : (Pion.Array Aeneas.Std.I32)) (pfrom : (Pion.Array Aeneas.Std.I32)) (f : qbe_tv.Func) (vids : (Pion.Array Aeneas.Std.I32)) (pnext : (Pion.Array Aeneas.Std.I32)) (r_1 : Aeneas.Std.I32) (by_blk : (Pion.Array (Pion.Array qbe_tv.Fact))) (vg : qbe_tv.ValGraph) (pruning : Bool) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array (Pion.Array qbe_tv.Fact)) × qbe_tv.ValGraph × Bool) :=
  Aeneas.Std.loop (fun (r_1, by_blk, vg, pruning) => qbe_tv.compute_facts_loop9.body n rpo phead pfrom f vids pnext r_1 by_blk vg pruning) (r_1, by_blk, vg, pruning)

def compute_facts_loop8.body (n : Aeneas.Std.I32) (rpo : (Pion.Array Aeneas.Std.I32)) (phead : (Pion.Array Aeneas.Std.I32)) (pfrom : (Pion.Array Aeneas.Std.I32)) (f : qbe_tv.Func) (vids : (Pion.Array Aeneas.Std.I32)) (pnext : (Pion.Array Aeneas.Std.I32)) (pruning : Bool) (prounds : Aeneas.Std.I32) (by_blk : (Pion.Array (Pion.Array qbe_tv.Fact))) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Bool × Aeneas.Std.I32 × (Pion.Array (Pion.Array qbe_tv.Fact)) × qbe_tv.ValGraph) (Bool × Aeneas.Std.I32 × (Pion.Array (Pion.Array qbe_tv.Fact)) × qbe_tv.ValGraph)) := do
  if (pruning && (Decidable.decide (prounds < (Pion.I32.add (Pion.I32.mul 4#i32 n) 4#i32)))) then
    let pruning1 := Bool.false
    let prounds1 := (Pion.I32.add prounds 1#i32)
    let r_1 := 1#i32
    let (r_11, by_blk1, vg1, pruning2) ← qbe_tv.compute_facts_loop9 n rpo phead pfrom f vids pnext r_1 by_blk vg pruning1
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (pruning2, prounds1, by_blk1, vg1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (pruning, prounds, by_blk, vg))

def compute_facts_loop8 (n : Aeneas.Std.I32) (rpo : (Pion.Array Aeneas.Std.I32)) (phead : (Pion.Array Aeneas.Std.I32)) (pfrom : (Pion.Array Aeneas.Std.I32)) (f : qbe_tv.Func) (vids : (Pion.Array Aeneas.Std.I32)) (pnext : (Pion.Array Aeneas.Std.I32)) (pruning : Bool) (prounds : Aeneas.Std.I32) (by_blk : (Pion.Array (Pion.Array qbe_tv.Fact))) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Bool × Aeneas.Std.I32 × (Pion.Array (Pion.Array qbe_tv.Fact)) × qbe_tv.ValGraph) :=
  Aeneas.Std.loop (fun (pruning, prounds, by_blk, vg) => qbe_tv.compute_facts_loop8.body n rpo phead pfrom f vids pnext pruning prounds by_blk vg) (pruning, prounds, by_blk, vg)

def compute_facts_loop13.body (__t_65 : Aeneas.Std.I32) (__t_64 : (Pion.Array qbe_tv.Fact)) (__i_4 : Aeneas.Std.I32) (flat : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact)) (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact))) := do
  if __i_4 < __t_65 then
    let fa_2 ← Pion.Array.get __t_64 __i_4
    let flat1 := (Pion.Array.push flat fa_2)
    let __i_41 := (Pion.I32.add __i_4 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i_41, flat1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (__i_4, flat))

def compute_facts_loop13 (__t_65 : Aeneas.Std.I32) (__t_64 : (Pion.Array qbe_tv.Fact)) (__i_4 : Aeneas.Std.I32) (flat : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact)) :=
  Aeneas.Std.loop (fun (__i_4, flat) => qbe_tv.compute_facts_loop13.body __t_65 __t_64 __i_4 flat) (__i_4, flat)

def compute_facts_loop12.body (nb : Aeneas.Std.I32) (inr_ : (Pion.Array Bool)) (by_blk : (Pion.Array (Pion.Array qbe_tv.Fact))) (b2 : Aeneas.Std.I32) (flat : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact)) (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact))) := do
  if b2 < nb then
    let __t_63 ← Pion.Array.get inr_ b2
    let flat1 ← do
      if __t_63 then
        let __t_64 ← Pion.Array.get by_blk b2
        let __i_4 := 0#i32
        let __t_65 ← Pion.Array.length __t_64
        let (__i_41, flat2) ← qbe_tv.compute_facts_loop13 __t_65 __t_64 __i_4 flat
        Aeneas.Std.Result.ok flat2
      else
        Aeneas.Std.Result.ok flat
    let b21 := (Pion.I32.add b2 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (b21, flat1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (b2, flat))

def compute_facts_loop12 (nb : Aeneas.Std.I32) (inr_ : (Pion.Array Bool)) (by_blk : (Pion.Array (Pion.Array qbe_tv.Fact))) (b2 : Aeneas.Std.I32) (flat : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact)) :=
  Aeneas.Std.loop (fun (b2, flat) => qbe_tv.compute_facts_loop12.body nb inr_ by_blk b2 flat) (b2, flat)

/-- `fn:qbe_tv::compute_facts` -/
def compute_facts (vg : qbe_tv.ValGraph) (f : qbe_tv.Func) (info : qbe_tv.FnInfo) (vids : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result ((Pion.Array qbe_tv.Fact) × qbe_tv.ValGraph) := do
  let nb := info.nb
  let flat := (Pion.Array.ofList [] : (Pion.Array qbe_tv.Fact))
  if nb <= 0#i32 then
    Aeneas.Std.Result.ok (flat, vg)
  else
    let rpo ← qbe_tv.rev_postorder f nb
    let n ← Pion.Array.length rpo
    let inr_ := (Pion.Array.make nb Bool.false : (Pion.Array Bool))
    let __i := 0#i32
    let __t_2 ← Pion.Array.length rpo
    let (__i1, inr_1) ← qbe_tv.compute_facts_loop0 __t_2 rpo __i inr_
    let phead := (Pion.Array.make nb (-1)#i32 : (Pion.Array Aeneas.Std.I32))
    let pnext := (Pion.Array.ofList [] : (Pion.Array Aeneas.Std.I32))
    let pfrom := (Pion.Array.ofList [] : (Pion.Array Aeneas.Std.I32))
    let __i_1 := 0#i32
    let __t_5 ← Pion.Array.length rpo
    let (__i_11, pfrom1, phead1, pnext1) ← qbe_tv.compute_facts_loop1 __t_5 rpo f nb __i_1 pfrom phead pnext
    let by_blk := (Pion.Array.ofList [] : (Pion.Array (Pion.Array qbe_tv.Fact)))
    let i0 := 0#i32
    let (i01, by_blk1) ← qbe_tv.compute_facts_loop3 nb i0 by_blk
    let known := (Pion.Array.make nb Bool.false : (Pion.Array Bool))
    let known1 ← Pion.Array.set known 0#i32 Bool.true
    let cap ← qbe_tv.facts_cap
    let changed := Bool.true
    let rounds := 0#i32
    let (changed1, rounds1, known2, by_blk2, vg1) ← qbe_tv.compute_facts_loop4 n rpo phead1 pfrom1 f vids pnext1 cap changed rounds known1 by_blk1 vg
    let pruning := Bool.true
    let prounds := 0#i32
    let (pruning1, prounds1, by_blk3, vg2) ← qbe_tv.compute_facts_loop8 n rpo phead1 pfrom1 f vids pnext1 pruning prounds by_blk2 vg1
    let b2 := 1#i32
    let (b21, flat1) ← qbe_tv.compute_facts_loop12 nb inr_1 by_blk3 b2 flat
    Aeneas.Std.Result.ok (flat1, vg2)

def check_facts_loop1.body (nb : Aeneas.Std.I32) (info : qbe_tv.FnInfo) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (facts : (Pion.Array qbe_tv.Fact)) (fa : qbe_tv.Fact) (vids : (Pion.Array Aeneas.Std.I32)) (p : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.ValGraph) (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph))) := do
  if p < nb then
    let __t_8 ← Pion.Array.get info.reach p
    let __t_10 ← do
      if __t_8 then
        let __t_9 ← qbe_tv.is_edge f p b
        Aeneas.Std.Result.ok __t_9
      else
        Aeneas.Std.Result.ok Bool.false
    let __s : (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph) qbe_tv.ValGraph) ← do
      if __t_10 then
        let __t_11 ← qbe_tv.fact_in_blk facts p fa.vid fa.zero
        if (!__t_11) then
          let (ef, vg1) ← qbe_tv.edge_facts vg f vids p b
          let __t_14 ← qbe_tv.fact_in ef fa.vid fa.zero
          if (!__t_14) then
            Aeneas.Std.Result.ok (.inl ((Pion.I32.add b 1#i32), vg1))
          else
            Aeneas.Std.Result.ok (.inr vg1)
        else
          Aeneas.Std.Result.ok (.inr vg)
      else
        Aeneas.Std.Result.ok (.inr vg)
    match __s with
    | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
    | .inr vg2 =>
      let p1 := (Pion.I32.add p 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (p1, vg2))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (p, vg)))

def check_facts_loop1 (nb : Aeneas.Std.I32) (info : qbe_tv.FnInfo) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (facts : (Pion.Array qbe_tv.Fact)) (fa : qbe_tv.Fact) (vids : (Pion.Array Aeneas.Std.I32)) (p : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph)) :=
  Aeneas.Std.loop (fun (p, vg) => qbe_tv.check_facts_loop1.body nb info f b facts fa vids p vg) (p, vg)

def check_facts_loop0.body (__t : Aeneas.Std.I32) (facts : (Pion.Array qbe_tv.Fact)) (nb : Aeneas.Std.I32) (info : qbe_tv.FnInfo) (f : qbe_tv.Func) (vids : (Pion.Array Aeneas.Std.I32)) (__i : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) (mb : Aeneas.Std.I32) (m : (Pion.Array Bool)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.ValGraph × Aeneas.Std.I32 × (Pion.Array Bool)) (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph × Aeneas.Std.I32 × (Pion.Array Bool)))) := do
  if __i < __t then
    let fa ← Pion.Array.get facts __i
    let b := fa.blk
    let __t_2 ← do
      if ((Decidable.decide (b <= 0#i32)) || (Decidable.decide (b >= nb))) then
        Aeneas.Std.Result.ok Bool.true
      else
        let __t_1 ← Pion.Array.get info.reach b
        Aeneas.Std.Result.ok (!__t_1)
    if __t_2 then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (1#i32, vg)))
    else
      let __t_3 ← qbe_tv.vg_valid vg fa.vid
      if (!__t_3) then
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl ((Pion.I32.add b 1#i32), vg)))
      else
        let (m1, mb1) ← do
          if mb ≠ b then
            let m2 ← qbe_tv.blk_mentions_table vg b
            let mb2 := b
            Aeneas.Std.Result.ok (m2, mb2)
          else
            Aeneas.Std.Result.ok (m, mb)
        let __t_5 ← Pion.Array.length m1
        let __t_7 ← do
          if fa.vid >= __t_5 then
            Aeneas.Std.Result.ok Bool.true
          else
            let __t_6 ← Pion.Array.get m1 fa.vid
            Aeneas.Std.Result.ok __t_6
        if __t_7 then
          Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl ((Pion.I32.add b 1#i32), vg)))
        else
          let p := 0#i32
          let __s ← qbe_tv.check_facts_loop1 nb info f b facts fa vids p vg
          match __s with
          | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
          | .inr (p1, vg1) =>
            let __i1 := (Pion.I32.add __i 1#i32)
            Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i1, vg1, mb1, m1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (__i, vg, mb, m)))

def check_facts_loop0 (__t : Aeneas.Std.I32) (facts : (Pion.Array qbe_tv.Fact)) (nb : Aeneas.Std.I32) (info : qbe_tv.FnInfo) (f : qbe_tv.Func) (vids : (Pion.Array Aeneas.Std.I32)) (__i : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) (mb : Aeneas.Std.I32) (m : (Pion.Array Bool)) :
    Aeneas.Std.Result (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph × Aeneas.Std.I32 × (Pion.Array Bool))) :=
  Aeneas.Std.loop (fun (__i, vg, mb, m) => qbe_tv.check_facts_loop0.body __t facts nb info f vids __i vg mb m) (__i, vg, mb, m)

/-- `fn:qbe_tv::check_facts` -/
def check_facts (vg : qbe_tv.ValGraph) (f : qbe_tv.Func) (info : qbe_tv.FnInfo) (vids : (Pion.Array Aeneas.Std.I32)) (facts : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph) := do
  let nb := info.nb
  let mb := (-1)#i32
  let m := (Pion.Array.ofList [] : (Pion.Array Bool))
  let __i := 0#i32
  let __t ← Pion.Array.length facts
  let __s ← qbe_tv.check_facts_loop0 __t facts nb info f vids __i vg mb m
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr (__i1, vg1, mb1, m1) =>
    Aeneas.Std.Result.ok (0#i32, vg1)

/-- `fn:qbe_tv::eq_under` -/
def eq_under (vg : qbe_tv.ValGraph) (fs : (Pion.Array qbe_tv.Fact)) (x : Aeneas.Std.I32) (y : Aeneas.Std.I32) :
    Aeneas.Std.Result (Bool × qbe_tv.ValGraph) := do
  let __t ← qbe_tv.vg_valid vg x
  let __t_2 ← do
    if (!__t) then
      Aeneas.Std.Result.ok Bool.true
    else
      let __t_1 ← qbe_tv.vg_valid vg y
      Aeneas.Std.Result.ok (!__t_1)
  if __t_2 then
    Aeneas.Std.Result.ok (Bool.false, vg)
  else
    if x = y then
      Aeneas.Std.Result.ok (Bool.true, vg)
    else
      let __t_3 ← Pion.Array.length fs
      if __t_3 = 0#i32 then
        Aeneas.Std.Result.ok (Bool.false, vg)
      else
        let (x1, vg1) ← qbe_tv.apply_facts vg fs x
        let (y1, vg2) ← qbe_tv.apply_facts vg1 fs y
        Aeneas.Std.Result.ok (((Decidable.decide (x1 >= 0#i32)) && (x1 == y1)), vg2)

/-- `fn:qbe_tv::tgt_state_new` -/
def tgt_state_new (nt : Aeneas.Std.I32) (nbs : Aeneas.Std.I32) (nbt : Aeneas.Std.I32) :
    Aeneas.Std.Result qbe_tv.TgtState := do
  Aeneas.Std.Result.ok (qbe_tv.TgtState.mk (Pion.Array.make nt (-1)#i32 : (Pion.Array Aeneas.Std.I32)) (Pion.Array.make 0#i32 0#i32 : (Pion.Array Aeneas.Std.I32)) (Pion.Array.make 0#i32 0#i32 : (Pion.Array Aeneas.Std.I32)) (Pion.Array.ofList [] : (Pion.Array (Pion.Array qbe_tv.Fact))) (Pion.Array.make 0#i32 0#i32 : (Pion.Array Aeneas.Std.I32)) (Pion.Array.make 0#i32 0#i32 : (Pion.Array Aeneas.Std.I32)) (Pion.Array.make 0#i32 0#i32 : (Pion.Array Aeneas.Std.I32)) (Pion.Array.make 0#i32 0#i32 : (Pion.Array Aeneas.Std.I32)) (Pion.Array.ofList [] : (Pion.Array (Pion.Array qbe_tv.Fact))) (Pion.Array.ofList [] : (Pion.Array qbe_tv.Fact)) Bool.false (Pion.Array.make 0#i32 0#i32 : (Pion.Array Aeneas.Std.I32)) (Pion.Array.make 0#i32 0#i32 : (Pion.Array Aeneas.Std.I32)) (Pion.Array.make nbt (-1)#i32 : (Pion.Array Aeneas.Std.I32)) (Pion.Array.make 0#i32 0#i32 : (Pion.Array Aeneas.Std.I32)) (Pion.Array.make nbs (-1)#i32 : (Pion.Array Aeneas.Std.I32)) (Pion.Array.make 0#i32 0#i32 : (Pion.Array Aeneas.Std.I32)) (Pion.Array.make 0#i32 0#i32 : (Pion.Array Aeneas.Std.I32)) (Pion.Array.ofList [] : (Pion.Array qbe_tv.Step)) qbe_tv.EndCert.EndHlt (Pion.Array.ofList [] : (Pion.Array qbe_tv.PairCert)))

/-- `fn:qbe_tv::pending_atom` -/
def pending_atom (tv : (Pion.Array Aeneas.Std.I32)) (a : qbe_tv.Atom) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  match a with
  | .Temp t =>
    let __t_2 ← do
      if t >= 0#i32 then
        let __t_1 ← Pion.Array.length tv
        Aeneas.Std.Result.ok (Decidable.decide (t < __t_1))
      else
        Aeneas.Std.Result.ok Bool.false
    if __t_2 then
      let __t_3 ← Pion.Array.get tv t
      let __t_4 := (Decidable.decide (__t_3 < 0#i32))
      Aeneas.Std.Result.ok (if __t_4 then t else (-1)#i32)
    else
      let __t_41 := Bool.false
      Aeneas.Std.Result.ok (if __t_41 then t else (-1)#i32)
  | _ =>
    Aeneas.Std.Result.ok (-1)#i32

/-- `fn:qbe_tv::pending_operand` -/
def pending_operand (tv : (Pion.Array Aeneas.Std.I32)) (inst : qbe_tv.Inst) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  match inst with
  | .Un _ _ _ a =>
    match a with
    | .Temp t =>
      let __t_3 ← do
        if t >= 0#i32 then
          let __t_2 ← Pion.Array.length tv
          Aeneas.Std.Result.ok (Decidable.decide (t < __t_2))
        else
          Aeneas.Std.Result.ok Bool.false
      if __t_3 then
        let __t_4 ← Pion.Array.get tv t
        let __t_5 := (Decidable.decide (__t_4 < 0#i32))
        Aeneas.Std.Result.ok (if __t_5 then t else (-1)#i32)
      else
        let __t_51 := Bool.false
        Aeneas.Std.Result.ok (if __t_51 then t else (-1)#i32)
    | _ =>
      Aeneas.Std.Result.ok (-1)#i32
  | .Bin _ _ _ a_1 b =>
    let __s : (Sum Aeneas.Std.I32 Unit) ← do
      match a_1 with
      | .Temp t_1 =>
        let __t_7 ← do
          if t_1 >= 0#i32 then
            let __t_6 ← Pion.Array.length tv
            Aeneas.Std.Result.ok (Decidable.decide (t_1 < __t_6))
          else
            Aeneas.Std.Result.ok Bool.false
        let __t_9 ← do
          if __t_7 then
            let __t_8 ← Pion.Array.get tv t_1
            Aeneas.Std.Result.ok (Decidable.decide (__t_8 < 0#i32))
          else
            Aeneas.Std.Result.ok Bool.false
        if __t_9 then
          Aeneas.Std.Result.ok (.inl t_1)
        else
          Aeneas.Std.Result.ok (.inr ())
      | _ =>
        Aeneas.Std.Result.ok (.inr ())
    match __s with
    | .inl __r => Aeneas.Std.Result.ok __r
    | .inr () =>
      match b with
      | .Temp t_2 =>
        let __t_12 ← do
          if t_2 >= 0#i32 then
            let __t_11 ← Pion.Array.length tv
            Aeneas.Std.Result.ok (Decidable.decide (t_2 < __t_11))
          else
            Aeneas.Std.Result.ok Bool.false
        if __t_12 then
          let __t_13 ← Pion.Array.get tv t_2
          let __t_14 := (Decidable.decide (__t_13 < 0#i32))
          Aeneas.Std.Result.ok (if __t_14 then t_2 else (-1)#i32)
        else
          let __t_141 := Bool.false
          Aeneas.Std.Result.ok (if __t_141 then t_2 else (-1)#i32)
      | _ =>
        Aeneas.Std.Result.ok (-1)#i32
  | .Sel _ _ c x y =>
    let pc ← qbe_tv.pending_atom tv c
    if pc >= 0#i32 then
      Aeneas.Std.Result.ok pc
    else
      let px ← qbe_tv.pending_atom tv x
      if px >= 0#i32 then
        Aeneas.Std.Result.ok px
      else
        let __t_17 ← qbe_tv.pending_atom tv y
        Aeneas.Std.Result.ok __t_17
  | _ =>
    Aeneas.Std.Result.ok (-1)#i32

def t_eval_loop0.body (ti : qbe_tv.FnInfo) (tgt : qbe_tv.Func) (stack : (Pion.Array Aeneas.Std.I32)) (fuel : Aeneas.Std.I32) (ts : qbe_tv.TgtState) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow ((Pion.Array Aeneas.Std.I32) × Aeneas.Std.I32 × qbe_tv.TgtState × qbe_tv.ValGraph) (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph × qbe_tv.TgtState) ((Pion.Array Aeneas.Std.I32) × Aeneas.Std.I32 × qbe_tv.TgtState × qbe_tv.ValGraph))) := do
  let __t_4 ← Pion.Array.length stack
  if __t_4 > 0#i32 then
    if fuel <= 0#i32 then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl ((-1)#i32, vg, ts)))
    else
      let fuel1 := (Pion.I32.sub fuel 1#i32)
      let __t_5 ← Pion.Array.length stack
      let t ← Pion.Array.get stack (Pion.I32.sub __t_5 1#i32)
      let __t_7 ← Pion.Array.get ts.tvid t
      if __t_7 >= 0#i32 then
        let __t_8 := (Pion.Array.pop stack)
        let stack1 := __t_8.2
        let __u := __t_8.1
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (stack1, fuel1, ts, vg))
      else
        let __t_9 ← Pion.Array.get ti.def_kind t
        if __t_9 ≠ 2#i32 then
          Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl ((-1)#i32, vg, ts)))
        else
          let b ← Pion.Array.get ti.def_blk t
          let i ← Pion.Array.get ti.def_idx t
          let __t_12 ← Pion.Array.get tgt.blocks b
          let __t_13 ← Pion.Array.get __t_12.insts i
          let need ← qbe_tv.pending_operand ts.tvid __t_13
          if need >= 0#i32 then
            let __t_15 ← qbe_tv.contains_int stack need
            if __t_15 then
              Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl ((-1)#i32, vg, ts)))
            else
              let stack2 := (Pion.Array.push stack need)
              Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (stack2, fuel1, ts, vg))
          else
            let __t_16 ← Pion.Array.get tgt.blocks b
            let __t_17 ← Pion.Array.get __t_16.insts i
            let (v, vg1) ← qbe_tv.eval_inst vg ts.tvid __t_17 b i Bool.false
            if v < 0#i32 then
              Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl ((-1)#i32, vg1, ts)))
            else
              let __t_20 := t
              let __t_21 ← Pion.Array.set ts.tvid __t_20 v
              let ts1 := { ts with tvid := __t_21 }
              let __t_22 := (Pion.Array.pop stack)
              let stack3 := __t_22.2
              let __u_1 := __t_22.1
              Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (stack3, fuel1, ts1, vg1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (stack, fuel, ts, vg)))

def t_eval_loop0 (ti : qbe_tv.FnInfo) (tgt : qbe_tv.Func) (stack : (Pion.Array Aeneas.Std.I32)) (fuel : Aeneas.Std.I32) (ts : qbe_tv.TgtState) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph × qbe_tv.TgtState) ((Pion.Array Aeneas.Std.I32) × Aeneas.Std.I32 × qbe_tv.TgtState × qbe_tv.ValGraph)) :=
  Aeneas.Std.loop (fun (stack, fuel, ts, vg) => qbe_tv.t_eval_loop0.body ti tgt stack fuel ts vg) (stack, fuel, ts, vg)

/-- `fn:qbe_tv::t_eval` -/
def t_eval (vg : qbe_tv.ValGraph) (ts : qbe_tv.TgtState) (tgt : qbe_tv.Func) (ti : qbe_tv.FnInfo) (t0 : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph × qbe_tv.TgtState) := do
  let __t_1 ← do
    if t0 < 0#i32 then
      Aeneas.Std.Result.ok Bool.true
    else
      let __t ← Pion.Array.length ts.tvid
      Aeneas.Std.Result.ok (Decidable.decide (t0 >= __t))
  if __t_1 then
    Aeneas.Std.Result.ok ((-1)#i32, vg, ts)
  else
    let __t_2 ← Pion.Array.get ts.tvid t0
    if __t_2 >= 0#i32 then
      let __t_3 ← Pion.Array.get ts.tvid t0
      Aeneas.Std.Result.ok (__t_3, vg, ts)
    else
      let stack := (Pion.Array.ofList [t0] : (Pion.Array Aeneas.Std.I32))
      let fuel := (Pion.I32.add (Pion.I32.mul 4#i32 ti.nt) 16#i32)
      let __s ← qbe_tv.t_eval_loop0 ti tgt stack fuel ts vg
      match __s with
      | .inl __r => Aeneas.Std.Result.ok __r
      | .inr (stack1, fuel1, ts1, vg1) =>
        let __t_23 ← Pion.Array.get ts1.tvid t0
        Aeneas.Std.Result.ok (__t_23, vg1, ts1)

/-- `fn:qbe_tv::t_atom` -/
def t_atom (vg : qbe_tv.ValGraph) (ts : qbe_tv.TgtState) (tgt : qbe_tv.Func) (ti : qbe_tv.FnInfo) (cls : qbe_tv.Cls) (a : qbe_tv.Atom) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph × qbe_tv.TgtState) := do
  match a with
  | .Temp t =>
    let (v, vg1, ts1) ← qbe_tv.t_eval vg ts tgt ti t
    let (__t_5, vg2) ← qbe_tv.vg_use vg1 cls v
    Aeneas.Std.Result.ok (__t_5, vg2, ts1)
  | _ =>
    let (__t_7, vg3) ← qbe_tv.atom_use vg ts.tvid cls a
    Aeneas.Std.Result.ok (__t_7, vg3, ts)

/-- `fn:qbe_tv::src_inst_is_effect` -/
def src_inst_is_effect (vg : qbe_tv.ValGraph) (svid : (Pion.Array Aeneas.Std.I32)) (inst : qbe_tv.Inst) (b : Aeneas.Std.I32) (i : Aeneas.Std.I32) :
    Aeneas.Std.Result Bool := do
  match inst with
  | .Par _ _ _ =>
    Aeneas.Std.Result.ok Bool.false
  | .Un _ _ _ _ =>
    Aeneas.Std.Result.ok Bool.false
  | .Sel _ _ _ _ _ =>
    Aeneas.Std.Result.ok Bool.false
  | .Bin d c op _ _ =>
    let __t_1 ← qbe_tv.is_trapping_binop op
    if __t_1 then
      let __t_3 ← do
        if d < 0#i32 then
          Aeneas.Std.Result.ok Bool.true
        else
          let __t_2 ← Pion.Array.length svid
          Aeneas.Std.Result.ok (Decidable.decide (d >= __t_2))
      let __t_6 ← do
        if __t_3 then
          Aeneas.Std.Result.ok Bool.true
        else
          let __t_4 ← Pion.Array.get svid d
          let __t_5 ← qbe_tv.vg_valid vg __t_4
          Aeneas.Std.Result.ok (!__t_5)
      if __t_6 then
        Aeneas.Std.Result.ok Bool.true
      else
        let __t_7 ← Pion.Array.get svid d
        let __t_8 ← Pion.Array.get vg.nodes __t_7
        let __t_9 ← qbe_tv.sym_node_eq __t_8 (qbe_tv.SymNode.SEffect c b i)
        Aeneas.Std.Result.ok __t_9
    else
      Aeneas.Std.Result.ok Bool.false
  | _ =>
    Aeneas.Std.Result.ok Bool.true

/-- `fn:qbe_tv::tgt_inst_is_effect` -/
def tgt_inst_is_effect (vg : qbe_tv.ValGraph) (ts : qbe_tv.TgtState) (tgt : qbe_tv.Func) (ti : qbe_tv.FnInfo) (inst : qbe_tv.Inst) :
    Aeneas.Std.Result (Bool × qbe_tv.ValGraph × qbe_tv.TgtState) := do
  match inst with
  | .Par _ _ _ =>
    Aeneas.Std.Result.ok (Bool.false, vg, ts)
  | .Un _ _ _ _ =>
    Aeneas.Std.Result.ok (Bool.false, vg, ts)
  | .Sel _ _ _ _ _ =>
    Aeneas.Std.Result.ok (Bool.false, vg, ts)
  | .Bin _ c op a b =>
    let __t_1 ← qbe_tv.is_trapping_binop op
    if (!__t_1) then
      Aeneas.Std.Result.ok (Bool.false, vg, ts)
    else
      let __t_2 ← qbe_tv.binop_arg_cls op c 0#i32
      let (av, vg1, ts1) ← qbe_tv.t_atom vg ts tgt ti __t_2 a
      let __t_6 ← qbe_tv.binop_arg_cls op c 1#i32
      let (bv, vg2, ts2) ← qbe_tv.t_atom vg1 ts1 tgt ti __t_6 b
      let __t_10 ← qbe_tv.bin_safe vg2 c op av bv
      Aeneas.Std.Result.ok ((!__t_10), vg2, ts2)
  | _ =>
    Aeneas.Std.Result.ok (Bool.true, vg, ts)

def blk_has_phi_leaf_loop0.body (__t_2 : Aeneas.Std.I32) (__t_1 : (Pion.Array qbe_tv.Phi)) (svid : (Pion.Array Aeneas.Std.I32)) (vg : qbe_tv.ValGraph) (b : Aeneas.Std.I32) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Bool Aeneas.Std.I32)) := do
  if __i < __t_2 then
    let phi ← Pion.Array.get __t_1 __i
    let d := phi.dst
    let __t_4 ← do
      if d >= 0#i32 then
        let __t_3 ← Pion.Array.length svid
        Aeneas.Std.Result.ok (Decidable.decide (d < __t_3))
      else
        Aeneas.Std.Result.ok Bool.false
    let __t_7 ← do
      if __t_4 then
        let __t_5 ← Pion.Array.get svid d
        let __t_6 ← qbe_tv.vg_is_phi_of vg __t_5 b
        Aeneas.Std.Result.ok __t_6
      else
        Aeneas.Std.Result.ok Bool.false
    if __t_7 then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl Bool.true))
    else
      let __i1 := (Pion.I32.add __i 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont __i1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr __i))

def blk_has_phi_leaf_loop0 (__t_2 : Aeneas.Std.I32) (__t_1 : (Pion.Array qbe_tv.Phi)) (svid : (Pion.Array Aeneas.Std.I32)) (vg : qbe_tv.ValGraph) (b : Aeneas.Std.I32) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Bool Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun __i => qbe_tv.blk_has_phi_leaf_loop0.body __t_2 __t_1 svid vg b __i) __i

/-- `fn:qbe_tv::blk_has_phi_leaf` -/
def blk_has_phi_leaf (vg : qbe_tv.ValGraph) (f : qbe_tv.Func) (svid : (Pion.Array Aeneas.Std.I32)) (b : Aeneas.Std.I32) :
    Aeneas.Std.Result Bool := do
  let __t ← Pion.Array.get f.blocks b
  let __t_1 := __t.phis
  let __i := 0#i32
  let __t_2 ← Pion.Array.length __t_1
  let __s ← qbe_tv.blk_has_phi_leaf_loop0 __t_2 __t_1 svid vg b __i
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr __i1 =>
    Aeneas.Std.Result.ok Bool.false

def is_trivial_loop0.body (__t_4 : Aeneas.Std.I32) (__t_3 : (Pion.Array qbe_tv.Inst)) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Bool Aeneas.Std.I32)) := do
  if __i < __t_4 then
    let inst ← Pion.Array.get __t_3 __i
    let __s : (Sum Bool Unit) ← do
      match inst with
      | .Par _ _ _ =>
        Aeneas.Std.Result.ok (.inr ())
      | .Un _ _ _ _ =>
        Aeneas.Std.Result.ok (.inr ())
      | .Sel _ _ _ _ _ =>
        Aeneas.Std.Result.ok (.inr ())
      | .Bin _ _ op _ _ =>
        let __t_5 ← qbe_tv.is_trapping_binop op
        if __t_5 then
          Aeneas.Std.Result.ok (.inl Bool.false)
        else
          Aeneas.Std.Result.ok (.inr ())
      | _ =>
        Aeneas.Std.Result.ok (.inl Bool.false)
    match __s with
    | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
    | .inr () =>
      let __i1 := (Pion.I32.add __i 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont __i1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr __i))

def is_trivial_loop0 (__t_4 : Aeneas.Std.I32) (__t_3 : (Pion.Array qbe_tv.Inst)) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Bool Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun __i => qbe_tv.is_trivial_loop0.body __t_4 __t_3 __i) __i

/-- `fn:qbe_tv::is_trivial` -/
def is_trivial (f : qbe_tv.Func) (b : Aeneas.Std.I32) :
    Aeneas.Std.Result Bool := do
  let __t ← Pion.Array.get f.blocks b
  let __t_1 ← Pion.Array.length __t.phis
  if __t_1 > 0#i32 then
    Aeneas.Std.Result.ok Bool.false
  else
    let __t_2 ← Pion.Array.get f.blocks b
    let __t_3 := __t_2.insts
    let __i := 0#i32
    let __t_4 ← Pion.Array.length __t_3
    let __s ← qbe_tv.is_trivial_loop0 __t_4 __t_3 __i
    match __s with
    | .inl __r => Aeneas.Std.Result.ok __r
    | .inr __i1 =>
      let __t_6 ← Pion.Array.get f.blocks b
      let __t_7 := __t_6.term
      match __t_7 with
      | .Jmp _ =>
        Aeneas.Std.Result.ok Bool.true
      | _ =>
        Aeneas.Std.Result.ok Bool.false

def is_pure_jmp_loop0.body (__t_2 : Aeneas.Std.I32) (__t_1 : (Pion.Array qbe_tv.Inst)) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Bool Aeneas.Std.I32)) := do
  if __i < __t_2 then
    let inst ← Pion.Array.get __t_1 __i
    let __s : (Sum Bool Unit) ← do
      match inst with
      | .Par _ _ _ =>
        Aeneas.Std.Result.ok (.inr ())
      | .Un _ _ _ _ =>
        Aeneas.Std.Result.ok (.inr ())
      | .Sel _ _ _ _ _ =>
        Aeneas.Std.Result.ok (.inr ())
      | .Bin _ _ op _ _ =>
        let __t_3 ← qbe_tv.is_trapping_binop op
        if __t_3 then
          Aeneas.Std.Result.ok (.inl Bool.false)
        else
          Aeneas.Std.Result.ok (.inr ())
      | _ =>
        Aeneas.Std.Result.ok (.inl Bool.false)
    match __s with
    | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
    | .inr () =>
      let __i1 := (Pion.I32.add __i 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont __i1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr __i))

def is_pure_jmp_loop0 (__t_2 : Aeneas.Std.I32) (__t_1 : (Pion.Array qbe_tv.Inst)) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Bool Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun __i => qbe_tv.is_pure_jmp_loop0.body __t_2 __t_1 __i) __i

/-- `fn:qbe_tv::is_pure_jmp` -/
def is_pure_jmp (f : qbe_tv.Func) (b : Aeneas.Std.I32) :
    Aeneas.Std.Result Bool := do
  let __t ← Pion.Array.get f.blocks b
  let __t_1 := __t.insts
  let __i := 0#i32
  let __t_2 ← Pion.Array.length __t_1
  let __s ← qbe_tv.is_pure_jmp_loop0 __t_2 __t_1 __i
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr __i1 =>
    let __t_4 ← Pion.Array.get f.blocks b
    let __t_5 := __t_4.term
    match __t_5 with
    | .Jmp _ =>
      Aeneas.Std.Result.ok Bool.true
    | _ =>
      Aeneas.Std.Result.ok Bool.false

def resolve_trivial_loop0.body (nb : Aeneas.Std.I32) (f : qbe_tv.Func) (steps : Aeneas.Std.I32) (b : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × Aeneas.Std.I32) (Aeneas.Std.I32 × Aeneas.Std.I32)) := do
  let __t_2 ← do
    if steps < nb then
      let __t_1 ← qbe_tv.is_trivial f b
      Aeneas.Std.Result.ok __t_1
    else
      Aeneas.Std.Result.ok Bool.false
  if __t_2 then
    let __t_3 ← Pion.Array.get f.blocks b
    let __t_4 := __t_3.term
    let b1 ← do
      match __t_4 with
      | .Jmp n =>
        let b2 := n
        Aeneas.Std.Result.ok b2
      | _ =>
        Aeneas.Std.Result.ok b
    let steps1 := (Pion.I32.add steps 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (steps1, b1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (steps, b))

def resolve_trivial_loop0 (nb : Aeneas.Std.I32) (f : qbe_tv.Func) (steps : Aeneas.Std.I32) (b : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun (steps, b) => qbe_tv.resolve_trivial_loop0.body nb f steps b) (steps, b)

/-- `fn:qbe_tv::resolve_trivial` -/
def resolve_trivial (f : qbe_tv.Func) (b0 : Aeneas.Std.I32) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  let nb ← Pion.Array.length f.blocks
  let b := b0
  let steps := 0#i32
  let (steps1, b1) ← qbe_tv.resolve_trivial_loop0 nb f steps b
  Aeneas.Std.Result.ok b1

/-- `fn:qbe_tv::src_join` -/
def src_join (f : qbe_tv.Func) (b : Aeneas.Std.I32) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  let __t ← Pion.Array.get f.blocks b
  let __t_1 := __t.term
  match __t_1 with
  | .Jnz _ s1 s2 =>
    let r1 ← qbe_tv.resolve_trivial f s1
    let r2 ← qbe_tv.resolve_trivial f s2
    Aeneas.Std.Result.ok (if r1 = r2 then r1 else (-1)#i32)
  | _ =>
    Aeneas.Std.Result.ok (-1)#i32

/-- `fn:qbe_tv::src_join_ok` -/
def src_join_ok (vg : qbe_tv.ValGraph) (src : qbe_tv.Func) (svid : (Pion.Array Aeneas.Std.I32)) (sc : Aeneas.Std.I32) (schain : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  let r ← qbe_tv.src_join src sc
  let __t_2 ← do
    if r > 0#i32 then
      let __t_1 ← qbe_tv.contains_int schain r
      Aeneas.Std.Result.ok (!__t_1)
    else
      Aeneas.Std.Result.ok Bool.false
  if __t_2 then
    let __t_3 ← qbe_tv.blk_has_phi_leaf vg src svid r
    let __t_4 := (!__t_3)
    Aeneas.Std.Result.ok (if __t_4 then r else (-1)#i32)
  else
    let __t_41 := Bool.false
    Aeneas.Std.Result.ok (if __t_41 then r else (-1)#i32)

def is_pure_branch_loop0.body (__t_2 : Aeneas.Std.I32) (__t_1 : (Pion.Array qbe_tv.Inst)) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Bool Aeneas.Std.I32)) := do
  if __i < __t_2 then
    let inst ← Pion.Array.get __t_1 __i
    let __s : (Sum Bool Unit) ← do
      match inst with
      | .Par _ _ _ =>
        Aeneas.Std.Result.ok (.inr ())
      | .Un _ _ _ _ =>
        Aeneas.Std.Result.ok (.inr ())
      | .Sel _ _ _ _ _ =>
        Aeneas.Std.Result.ok (.inr ())
      | .Bin _ _ op _ _ =>
        let __t_3 ← qbe_tv.is_trapping_binop op
        if __t_3 then
          Aeneas.Std.Result.ok (.inl Bool.false)
        else
          Aeneas.Std.Result.ok (.inr ())
      | _ =>
        Aeneas.Std.Result.ok (.inl Bool.false)
    match __s with
    | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
    | .inr () =>
      let __i1 := (Pion.I32.add __i 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont __i1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr __i))

def is_pure_branch_loop0 (__t_2 : Aeneas.Std.I32) (__t_1 : (Pion.Array qbe_tv.Inst)) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Bool Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun __i => qbe_tv.is_pure_branch_loop0.body __t_2 __t_1 __i) __i

/-- `fn:qbe_tv::is_pure_branch` -/
def is_pure_branch (f : qbe_tv.Func) (b : Aeneas.Std.I32) :
    Aeneas.Std.Result Bool := do
  let __t ← Pion.Array.get f.blocks b
  let __t_1 := __t.insts
  let __i := 0#i32
  let __t_2 ← Pion.Array.length __t_1
  let __s ← qbe_tv.is_pure_branch_loop0 __t_2 __t_1 __i
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr __i1 =>
    let __t_4 ← Pion.Array.get f.blocks b
    let __t_5 := __t_4.term
    match __t_5 with
    | .Jnz _ _ _ =>
      Aeneas.Std.Result.ok Bool.true
    | _ =>
      Aeneas.Std.Result.ok Bool.false

def phis_kept_loop0.body (__t_2 : Aeneas.Std.I32) (__t_1 : (Pion.Array qbe_tv.Phi)) (ti : qbe_tv.FnInfo) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Bool Aeneas.Std.I32)) := do
  if __i < __t_2 then
    let phi ← Pion.Array.get __t_1 __i
    let d := phi.dst
    let __t_4 ← do
      if ((Decidable.decide (d >= 0#i32)) && (Decidable.decide (d < ti.nt))) then
        let __t_3 ← Pion.Array.get ti.def_kind d
        Aeneas.Std.Result.ok (__t_3 == 1#i32)
      else
        Aeneas.Std.Result.ok Bool.false
    if __t_4 then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl Bool.true))
    else
      let __i1 := (Pion.I32.add __i 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont __i1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr __i))

def phis_kept_loop0 (__t_2 : Aeneas.Std.I32) (__t_1 : (Pion.Array qbe_tv.Phi)) (ti : qbe_tv.FnInfo) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Bool Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun __i => qbe_tv.phis_kept_loop0.body __t_2 __t_1 ti __i) __i

/-- `fn:qbe_tv::phis_kept` -/
def phis_kept (src : qbe_tv.Func) (ti : qbe_tv.FnInfo) (b : Aeneas.Std.I32) :
    Aeneas.Std.Result Bool := do
  let __t ← Pion.Array.get src.blocks b
  let __t_1 := __t.phis
  let __i := 0#i32
  let __t_2 ← Pion.Array.length __t_1
  let __s ← qbe_tv.phis_kept_loop0 __t_2 __t_1 ti __i
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr __i1 =>
    Aeneas.Std.Result.ok Bool.false

/-- `fn:qbe_tv::view_jmp` -/
def view_jmp (v : qbe_tv.TView) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  match v with
  | .VJmp s =>
    Aeneas.Std.Result.ok s
  | _ =>
    Aeneas.Std.Result.ok (-1)#i32

/-- `fn:qbe_tv::src_view` -/
def src_view (vg : qbe_tv.ValGraph) (f : qbe_tv.Func) (svid : (Pion.Array Aeneas.Std.I32)) (fs : (Pion.Array qbe_tv.Fact)) (b : Aeneas.Std.I32) :
    Aeneas.Std.Result (qbe_tv.TView × qbe_tv.ValGraph) := do
  let __t ← Pion.Array.get f.blocks b
  let __t_1 := __t.term
  match __t_1 with
  | .Jmp s =>
    Aeneas.Std.Result.ok ((qbe_tv.TView.VJmp s), vg)
  | .Jnz c s1 s2 =>
    if s1 = s2 then
      Aeneas.Std.Result.ok ((qbe_tv.TView.VJmp s1), vg)
    else
      let (cv0, vg1) ← qbe_tv.atom_use vg svid qbe_tv.Cls.W c
      let (cv, vg2) ← qbe_tv.apply_facts vg1 fs cv0
      let __t_7 ← qbe_tv.vg_const vg2 cv
      match __t_7 with
      | .some x =>
        Aeneas.Std.Result.ok ((qbe_tv.TView.VJmp (if x ≠ 0#u64 then s1 else s2)), vg2)
      | .none =>
        let __t_8 ← qbe_tv.fact_in fs cv Bool.false
        if __t_8 then
          Aeneas.Std.Result.ok ((qbe_tv.TView.VJmp s1), vg2)
        else
          Aeneas.Std.Result.ok ((qbe_tv.TView.VJnz cv s1 s2), vg2)
  | .Ret h c_1 a =>
    if h then
      let (v0, vg3) ← qbe_tv.atom_use vg svid c_1 a
      let __t_11 := h
      let __t_12 := c_1
      let (__t_14, vg4) ← qbe_tv.apply_facts vg3 fs v0
      Aeneas.Std.Result.ok ((qbe_tv.TView.VRet __t_11 __t_12 __t_14), vg4)
    else
      Aeneas.Std.Result.ok ((qbe_tv.TView.VRet h c_1 (-1)#i32), vg)
  | .Hlt =>
    Aeneas.Std.Result.ok (qbe_tv.TView.VHlt, vg)

/-- `fn:qbe_tv::tgt_view` -/
def tgt_view (vg : qbe_tv.ValGraph) (ts : qbe_tv.TgtState) (f : qbe_tv.Func) (ti : qbe_tv.FnInfo) (fs : (Pion.Array qbe_tv.Fact)) (b : Aeneas.Std.I32) :
    Aeneas.Std.Result (qbe_tv.TView × qbe_tv.ValGraph × qbe_tv.TgtState) := do
  let __t ← Pion.Array.get f.blocks b
  let __t_1 := __t.term
  match __t_1 with
  | .Jmp s =>
    Aeneas.Std.Result.ok ((qbe_tv.TView.VJmp s), vg, ts)
  | .Jnz c s1 s2 =>
    if s1 = s2 then
      Aeneas.Std.Result.ok ((qbe_tv.TView.VJmp s1), vg, ts)
    else
      let (cv0, vg1, ts1) ← qbe_tv.t_atom vg ts f ti qbe_tv.Cls.W c
      let (cv, vg2) ← qbe_tv.apply_facts vg1 fs cv0
      let __t_8 ← qbe_tv.vg_const vg2 cv
      match __t_8 with
      | .some x =>
        Aeneas.Std.Result.ok ((qbe_tv.TView.VJmp (if x ≠ 0#u64 then s1 else s2)), vg2, ts1)
      | .none =>
        let __t_9 ← qbe_tv.fact_in fs cv Bool.false
        if __t_9 then
          Aeneas.Std.Result.ok ((qbe_tv.TView.VJmp s1), vg2, ts1)
        else
          Aeneas.Std.Result.ok ((qbe_tv.TView.VJnz cv s1 s2), vg2, ts1)
  | .Ret h c_1 a =>
    if h then
      let (v0, vg3, ts2) ← qbe_tv.t_atom vg ts f ti c_1 a
      let __t_13 := h
      let __t_14 := c_1
      let (__t_16, vg4) ← qbe_tv.apply_facts vg3 fs v0
      Aeneas.Std.Result.ok ((qbe_tv.TView.VRet __t_13 __t_14 __t_16), vg4, ts2)
    else
      Aeneas.Std.Result.ok ((qbe_tv.TView.VRet h c_1 (-1)#i32), vg, ts)
  | .Hlt =>
    Aeneas.Std.Result.ok (qbe_tv.TView.VHlt, vg, ts)

/-- `fn:qbe_tv::obs_eq` -/
def obs_eq (vg : qbe_tv.ValGraph) (ts : qbe_tv.TgtState) (tgt : qbe_tv.Func) (ti : qbe_tv.FnInfo) (svid : (Pion.Array Aeneas.Std.I32)) (fs : (Pion.Array qbe_tv.Fact)) (cls : qbe_tv.Cls) (sa : qbe_tv.Atom) (ta : qbe_tv.Atom) :
    Aeneas.Std.Result (Bool × qbe_tv.ValGraph × qbe_tv.TgtState) := do
  let (sv, vg1) ← qbe_tv.atom_use vg svid cls sa
  let (tv, vg2, ts1) ← qbe_tv.t_atom vg1 ts tgt ti cls ta
  let (__t_6, vg3) ← qbe_tv.eq_under vg2 fs sv tv
  Aeneas.Std.Result.ok (__t_6, vg3, ts1)

/-- `fn:qbe_tv::store_view` -/
def store_view (vg : qbe_tv.ValGraph) (w : qbe_tv.MemWidth) (v : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph) := do
  match w with
  | .B1 =>
    let (x, vg1) ← qbe_tv.vg_use vg qbe_tv.Cls.W v
    let (__t_4, vg2) ← qbe_tv.vg_canon_un vg1 qbe_tv.Cls.W qbe_tv.UnOp.ExtUB x
    Aeneas.Std.Result.ok (__t_4, vg2)
  | .B2 =>
    let (x_1, vg3) ← qbe_tv.vg_use vg qbe_tv.Cls.W v
    let (__t_8, vg4) ← qbe_tv.vg_canon_un vg3 qbe_tv.Cls.W qbe_tv.UnOp.ExtUH x_1
    Aeneas.Std.Result.ok (__t_8, vg4)
  | .B4 =>
    let (__t_10, vg5) ← qbe_tv.vg_use vg qbe_tv.Cls.W v
    Aeneas.Std.Result.ok (__t_10, vg5)
  | .B8 =>
    let (__t_12, vg6) ← qbe_tv.vg_use vg qbe_tv.Cls.L v
    Aeneas.Std.Result.ok (__t_12, vg6)

/-- `fn:qbe_tv::store_cls` -/
def store_cls (w : qbe_tv.MemWidth) :
    Aeneas.Std.Result qbe_tv.Cls := do
  match w with
  | .B8 =>
    Aeneas.Std.Result.ok qbe_tv.Cls.L
  | _ =>
    Aeneas.Std.Result.ok qbe_tv.Cls.W

/-- `fn:qbe_tv::assign_tgt` -/
def assign_tgt (ts : qbe_tv.TgtState) (td : Aeneas.Std.I32) (v : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.TgtState) := do
  let __t_1 ← do
    if ((Decidable.decide (v < 0#i32)) || (Decidable.decide (td < 0#i32))) then
      Aeneas.Std.Result.ok Bool.true
    else
      let __t ← Pion.Array.length ts.tvid
      Aeneas.Std.Result.ok (Decidable.decide (td >= __t))
  if __t_1 then
    Aeneas.Std.Result.ok (2#i32, ts)
  else
    let __t_2 ← Pion.Array.get ts.tvid td
    let __t_4 ← do
      if __t_2 >= 0#i32 then
        let __t_3 ← Pion.Array.get ts.tvid td
        Aeneas.Std.Result.ok (__t_3 != v)
      else
        Aeneas.Std.Result.ok Bool.false
    if __t_4 then
      Aeneas.Std.Result.ok (2#i32, ts)
    else
      let __t_5 := td
      let __t_6 ← Pion.Array.set ts.tvid __t_5 v
      let ts1 := { ts with tvid := __t_6 }
      Aeneas.Std.Result.ok (0#i32, ts1)

def match_effect_loop0.body (n : Aeneas.Std.I32) (sargs : (Pion.Array qbe_tv.CallArg)) (targs : (Pion.Array qbe_tv.CallArg)) (tgt : qbe_tv.Func) (ti : qbe_tv.FnInfo) (svid : (Pion.Array Aeneas.Std.I32)) (fs : (Pion.Array qbe_tv.Fact)) (j : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) (ts : qbe_tv.TgtState) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.ValGraph × qbe_tv.TgtState) (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph × qbe_tv.TgtState) (Aeneas.Std.I32 × qbe_tv.ValGraph × qbe_tv.TgtState))) := do
  if j < n then
    let __t_30 ← Pion.Array.get sargs j
    let __t_31 ← Pion.Array.get targs j
    if (__t_30.cls != __t_31.cls) then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (1#i32, vg, ts)))
    else
      let __t_32 ← Pion.Array.get sargs j
      let __t_33 ← Pion.Array.get sargs j
      let __t_34 ← Pion.Array.get targs j
      let (__t_37, vg1, ts1) ← qbe_tv.obs_eq vg ts tgt ti svid fs __t_32.cls __t_33.arg __t_34.arg
      if (!__t_37) then
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (1#i32, vg1, ts1)))
      else
        let j1 := (Pion.I32.add j 1#i32)
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (j1, vg1, ts1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (j, vg, ts)))

def match_effect_loop0 (n : Aeneas.Std.I32) (sargs : (Pion.Array qbe_tv.CallArg)) (targs : (Pion.Array qbe_tv.CallArg)) (tgt : qbe_tv.Func) (ti : qbe_tv.FnInfo) (svid : (Pion.Array Aeneas.Std.I32)) (fs : (Pion.Array qbe_tv.Fact)) (j : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) (ts : qbe_tv.TgtState) :
    Aeneas.Std.Result (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph × qbe_tv.TgtState) (Aeneas.Std.I32 × qbe_tv.ValGraph × qbe_tv.TgtState)) :=
  Aeneas.Std.loop (fun (j, vg, ts) => qbe_tv.match_effect_loop0.body n sargs targs tgt ti svid fs j vg ts) (j, vg, ts)

/-- `fn:qbe_tv::match_effect` -/
def match_effect (vg : qbe_tv.ValGraph) (ts : qbe_tv.TgtState) (tgt : qbe_tv.Func) (ti : qbe_tv.FnInfo) (svid : (Pion.Array Aeneas.Std.I32)) (fs : (Pion.Array qbe_tv.Fact)) (sinst : qbe_tv.Inst) (tinst : qbe_tv.Inst) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph × qbe_tv.TgtState) := do
  match sinst with
  | .Load sd sc sw ssg sa =>
    match tinst with
    | .Load td tc tw tsg ta =>
      if (((sc != tc) || (sw != tw)) || (ssg != tsg)) then
        Aeneas.Std.Result.ok (1#i32, vg, ts)
      else
        let (__t_4, vg1, ts1) ← qbe_tv.obs_eq vg ts tgt ti svid fs qbe_tv.Cls.L sa ta
        if (!__t_4) then
          Aeneas.Std.Result.ok (1#i32, vg1, ts1)
        else
          let __t_5 ← Pion.Array.get svid sd
          let (__t_7, ts2) ← qbe_tv.assign_tgt ts1 td __t_5
          Aeneas.Std.Result.ok (__t_7, vg1, ts2)
    | _ =>
      Aeneas.Std.Result.ok (1#i32, vg, ts)
  | .Store sw_1 sv sa_1 =>
    match tinst with
    | .Store tw_1 tv ta_1 =>
      if (sw_1 != tw_1) then
        Aeneas.Std.Result.ok (1#i32, vg, ts)
      else
        let (__t_11, vg2, ts3) ← qbe_tv.obs_eq vg ts tgt ti svid fs qbe_tv.Cls.L sa_1 ta_1
        if (!__t_11) then
          Aeneas.Std.Result.ok (1#i32, vg2, ts3)
        else
          let c ← qbe_tv.store_cls sw_1
          let (s0, vg3) ← qbe_tv.atom_use vg2 svid c sv
          let (t0, vg4, ts4) ← qbe_tv.t_atom vg3 ts3 tgt ti c tv
          let (s1, vg5) ← qbe_tv.store_view vg4 sw_1 s0
          let (t1, vg6) ← qbe_tv.store_view vg5 sw_1 t0
          let (__t_23, vg7) ← qbe_tv.eq_under vg6 fs s1 t1
          Aeneas.Std.Result.ok ((if __t_23 then 0#i32 else 1#i32), vg7, ts4)
    | _ =>
      Aeneas.Std.Result.ok (1#i32, vg, ts)
  | .Call sd_1 sc_1 sh scal sargs =>
    match tinst with
    | .Call td_1 tc_1 th tcal targs =>
      if ((sh != th) || (sh && (sc_1 != tc_1))) then
        Aeneas.Std.Result.ok (1#i32, vg, ts)
      else
        let (__t_27, vg8, ts5) ← qbe_tv.obs_eq vg ts tgt ti svid fs qbe_tv.Cls.L scal tcal
        if (!__t_27) then
          Aeneas.Std.Result.ok (1#i32, vg8, ts5)
        else
          let n ← Pion.Array.length sargs
          let __t_29 ← Pion.Array.length targs
          if n ≠ __t_29 then
            Aeneas.Std.Result.ok (1#i32, vg8, ts5)
          else
            let j := 0#i32
            let __s ← qbe_tv.match_effect_loop0 n sargs targs tgt ti svid fs j vg8 ts5
            match __s with
            | .inl __r => Aeneas.Std.Result.ok __r
            | .inr (j1, vg9, ts6) =>
              if sh then
                let __t_38 ← Pion.Array.get svid sd_1
                let (__t_40, ts7) ← qbe_tv.assign_tgt ts6 td_1 __t_38
                Aeneas.Std.Result.ok (__t_40, vg9, ts7)
              else
                Aeneas.Std.Result.ok (0#i32, vg9, ts6)
    | _ =>
      Aeneas.Std.Result.ok (1#i32, vg, ts)
  | .Alloc sd_2 sal ssz =>
    match tinst with
    | .Alloc td_2 tal tsz =>
      if ((sal == tal) && (ssz == tsz)) then
        let __t_43 ← Pion.Array.get svid sd_2
        let (__t_45, ts8) ← qbe_tv.assign_tgt ts td_2 __t_43
        Aeneas.Std.Result.ok (__t_45, vg, ts8)
      else
        Aeneas.Std.Result.ok (1#i32, vg, ts)
    | _ =>
      Aeneas.Std.Result.ok (1#i32, vg, ts)
  | .Bin sd_3 sc_2 sop sa_2 sb =>
    match tinst with
    | .Bin td_3 tc_2 top ta_2 tb =>
      if ((sc_2 != tc_2) || (sop != top)) then
        Aeneas.Std.Result.ok (1#i32, vg, ts)
      else
        let __t_48 ← qbe_tv.binop_arg_cls sop sc_2 0#i32
        let (__t_51, vg10, ts9) ← qbe_tv.obs_eq vg ts tgt ti svid fs __t_48 sa_2 ta_2
        if (!__t_51) then
          Aeneas.Std.Result.ok (1#i32, vg10, ts9)
        else
          let __t_52 ← qbe_tv.binop_arg_cls sop sc_2 1#i32
          let (__t_55, vg11, ts10) ← qbe_tv.obs_eq vg10 ts9 tgt ti svid fs __t_52 sb tb
          if (!__t_55) then
            Aeneas.Std.Result.ok (1#i32, vg11, ts10)
          else
            let __t_56 ← Pion.Array.get svid sd_3
            let (__t_58, ts11) ← qbe_tv.assign_tgt ts10 td_3 __t_56
            Aeneas.Std.Result.ok (__t_58, vg11, ts11)
    | _ =>
      Aeneas.Std.Result.ok (1#i32, vg, ts)
  | _ =>
    Aeneas.Std.Result.ok (1#i32, vg, ts)

def find_phi_loop0.body (n : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (d : Aeneas.Std.I32) (k : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Aeneas.Std.I32 Aeneas.Std.I32)) := do
  if k < n then
    let __t_2 ← Pion.Array.get f.blocks b
    let __t_3 ← Pion.Array.get __t_2.phis k
    if __t_3.dst = d then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl k))
    else
      let k1 := (Pion.I32.add k 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont k1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr k))

def find_phi_loop0 (n : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (d : Aeneas.Std.I32) (k : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Aeneas.Std.I32 Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun k => qbe_tv.find_phi_loop0.body n f b d k) k

/-- `fn:qbe_tv::find_phi` -/
def find_phi (f : qbe_tv.Func) (b : Aeneas.Std.I32) (d : Aeneas.Std.I32) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  let __t ← Pion.Array.get f.blocks b
  let n ← Pion.Array.length __t.phis
  let k := 0#i32
  let __s ← qbe_tv.find_phi_loop0 n f b d k
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr k1 =>
    Aeneas.Std.Result.ok (-1)#i32

def bm_add_loop0.body (ts : qbe_tv.TgtState) (sb : Aeneas.Std.I32) (j : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum qbe_tv.TgtState Aeneas.Std.I32)) := do
  if j >= 0#i32 then
    let __t_3 ← Pion.Array.get ts.bm_s j
    if __t_3 = sb then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl ts))
    else
      let j1 ← Pion.Array.get ts.bm_next j
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont j1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr j))

def bm_add_loop0 (ts : qbe_tv.TgtState) (sb : Aeneas.Std.I32) (j : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum qbe_tv.TgtState Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun j => qbe_tv.bm_add_loop0.body ts sb j) j

/-- `fn:qbe_tv::bm_add` -/
def bm_add (ts : qbe_tv.TgtState) (tb : Aeneas.Std.I32) (sb : Aeneas.Std.I32) :
    Aeneas.Std.Result qbe_tv.TgtState := do
  let __t_1 ← do
    if tb < 0#i32 then
      Aeneas.Std.Result.ok Bool.true
    else
      let __t ← Pion.Array.length ts.bm_head
      Aeneas.Std.Result.ok (Decidable.decide (tb >= __t))
  if __t_1 then
    Aeneas.Std.Result.ok ts
  else
    let j ← Pion.Array.get ts.bm_head tb
    let __s ← qbe_tv.bm_add_loop0 ts sb j
    match __s with
    | .inl __r => Aeneas.Std.Result.ok __r
    | .inr j1 =>
      let ts1 := { ts with bm_t := (Pion.Array.push ts.bm_t tb) }
      let ts2 := { ts1 with bm_s := (Pion.Array.push ts1.bm_s sb) }
      let __t_5 ← Pion.Array.get ts2.bm_head tb
      let ts3 := { ts2 with bm_next := (Pion.Array.push ts2.bm_next __t_5) }
      let __t_6 := tb
      let __t_7 ← Pion.Array.length ts3.bm_t
      let __t_8 ← Pion.Array.set ts3.bm_head __t_6 (Pion.I32.sub __t_7 1#i32)
      let ts4 := { ts3 with bm_head := __t_8 }
      Aeneas.Std.Result.ok ts4

def bm_sorted_loop1.body (which : Aeneas.Std.I32) (ts : qbe_tv.TgtState) (j : Aeneas.Std.I32) (out : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32))) := do
  if j >= 0#i32 then
    let __t_2 := out
    let __t_5 ← do
      if which = 0#i32 then
        let __t_3 ← Pion.Array.get ts.bm_t j
        Aeneas.Std.Result.ok __t_3
      else
        let __t_4 ← Pion.Array.get ts.bm_s j
        Aeneas.Std.Result.ok __t_4
    let out1 := (Pion.Array.push __t_2 __t_5)
    let j1 ← Pion.Array.get ts.bm_next j
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (j1, out1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (j, out))

def bm_sorted_loop1 (which : Aeneas.Std.I32) (ts : qbe_tv.TgtState) (j : Aeneas.Std.I32) (out : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) :=
  Aeneas.Std.loop (fun (j, out) => qbe_tv.bm_sorted_loop1.body which ts j out) (j, out)

def bm_sorted_loop0.body (ts : qbe_tv.TgtState) (which : Aeneas.Std.I32) (tb : Aeneas.Std.I32) (out : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32))) := do
  let __t ← Pion.Array.length ts.bm_head
  if tb < __t then
    let j ← Pion.Array.get ts.bm_head tb
    let (j1, out1) ← qbe_tv.bm_sorted_loop1 which ts j out
    let tb1 := (Pion.I32.add tb 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (tb1, out1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (tb, out))

def bm_sorted_loop0 (ts : qbe_tv.TgtState) (which : Aeneas.Std.I32) (tb : Aeneas.Std.I32) (out : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) :=
  Aeneas.Std.loop (fun (tb, out) => qbe_tv.bm_sorted_loop0.body ts which tb out) (tb, out)

/-- `fn:qbe_tv::bm_sorted` -/
def bm_sorted (ts : qbe_tv.TgtState) (which : Aeneas.Std.I32) :
    Aeneas.Std.Result (Pion.Array Aeneas.Std.I32) := do
  let out := (Pion.Array.ofList [] : (Pion.Array Aeneas.Std.I32))
  let tb := 0#i32
  let (tb1, out1) ← qbe_tv.bm_sorted_loop0 ts which tb out
  Aeneas.Std.Result.ok out1

/-- `fn:qbe_tv::add_phi_fact` -/
def add_phi_fact (vg : qbe_tv.ValGraph) (cand : (Pion.Array qbe_tv.Fact)) (src : qbe_tv.Func) (svid : (Pion.Array Aeneas.Std.I32)) (es : (Pion.Array qbe_tv.Fact)) (sp : Aeneas.Std.I32) (sh : Aeneas.Std.I32) (v : Aeneas.Std.I32) :
    Aeneas.Std.Result (qbe_tv.ValGraph × (Pion.Array qbe_tv.Fact)) := do
  let (__t_1, vg1) ← qbe_tv.phi_entry_fact vg src svid es sp sh v Bool.true
  if __t_1 then
    let cand1 := (Pion.Array.push cand (qbe_tv.Fact.mk sh v Bool.true))
    Aeneas.Std.Result.ok (vg1, cand1)
  else
    let (__t_3, vg2) ← qbe_tv.phi_entry_fact vg1 src svid es sp sh v Bool.false
    if __t_3 then
      let cand2 := (Pion.Array.push cand (qbe_tv.Fact.mk sh v Bool.false))
      Aeneas.Std.Result.ok (vg2, cand2)
    else
      Aeneas.Std.Result.ok (vg2, cand)

def fact_subset_loop0.body (__t : Aeneas.Std.I32) (a : (Pion.Array qbe_tv.Fact)) (b : (Pion.Array qbe_tv.Fact)) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Bool Aeneas.Std.I32)) := do
  if __i < __t then
    let fa ← Pion.Array.get a __i
    let __t_1 ← qbe_tv.fact_in b fa.vid fa.zero
    if (!__t_1) then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl Bool.false))
    else
      let __i1 := (Pion.I32.add __i 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont __i1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr __i))

def fact_subset_loop0 (__t : Aeneas.Std.I32) (a : (Pion.Array qbe_tv.Fact)) (b : (Pion.Array qbe_tv.Fact)) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Bool Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun __i => qbe_tv.fact_subset_loop0.body __t a b __i) __i

/-- `fn:qbe_tv::fact_subset` -/
def fact_subset (a : (Pion.Array qbe_tv.Fact)) (b : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result Bool := do
  let __i := 0#i32
  let __t ← Pion.Array.length a
  let __s ← qbe_tv.fact_subset_loop0 __t a b __i
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr __i1 =>
    Aeneas.Std.Result.ok Bool.true

def enqueue_pair_loop0.body (ts : qbe_tv.TgtState) (th : Aeneas.Std.I32) (cand : (Pion.Array qbe_tv.Fact)) (j : Aeneas.Std.I32) (variants : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × Aeneas.Std.I32) (Sum (Aeneas.Std.I32 × qbe_tv.TgtState) (Aeneas.Std.I32 × Aeneas.Std.I32))) := do
  if j >= 0#i32 then
    let __t_4 ← Pion.Array.get ts.pt j
    let __s : (Sum (Aeneas.Std.I32 × qbe_tv.TgtState) Aeneas.Std.I32) ← do
      if __t_4 = th then
        let __t_5 ← Pion.Array.get ts.pe j
        let __t_6 ← qbe_tv.fact_subset __t_5 cand
        if __t_6 then
          Aeneas.Std.Result.ok (.inl (j, ts))
        else
          let variants1 := (Pion.I32.add variants 1#i32)
          Aeneas.Std.Result.ok (.inr variants1)
      else
        Aeneas.Std.Result.ok (.inr variants)
    match __s with
    | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
    | .inr variants2 =>
      let j1 ← Pion.Array.get ts.pq_next j
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (j1, variants2))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (j, variants)))

def enqueue_pair_loop0 (ts : qbe_tv.TgtState) (th : Aeneas.Std.I32) (cand : (Pion.Array qbe_tv.Fact)) (j : Aeneas.Std.I32) (variants : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum (Aeneas.Std.I32 × qbe_tv.TgtState) (Aeneas.Std.I32 × Aeneas.Std.I32)) :=
  Aeneas.Std.loop (fun (j, variants) => qbe_tv.enqueue_pair_loop0.body ts th cand j variants) (j, variants)

/-- `fn:qbe_tv::enqueue_pair` -/
def enqueue_pair (ts : qbe_tv.TgtState) (sh : Aeneas.Std.I32) (th : Aeneas.Std.I32) (cand : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.TgtState) := do
  let n ← Pion.Array.length ts.ps
  let variants := 0#i32
  let __t_2 ← do
    if sh >= 0#i32 then
      let __t_1 ← Pion.Array.length ts.pq_head
      Aeneas.Std.Result.ok (Decidable.decide (sh < __t_1))
    else
      Aeneas.Std.Result.ok Bool.false
  let __s : (Sum (Aeneas.Std.I32 × qbe_tv.TgtState) (Aeneas.Std.I32 × qbe_tv.TgtState)) ← do
    if __t_2 then
      let j ← Pion.Array.get ts.pq_head sh
      let __s1 ← qbe_tv.enqueue_pair_loop0 ts th cand j variants
      match __s1 with
      | .inl __r => Aeneas.Std.Result.ok (.inl __r)
      | .inr (j1, variants1) =>
        let __t_8 ← Pion.Array.get ts.pq_head sh
        let ts1 := { ts with pq_next := (Pion.Array.push ts.pq_next __t_8) }
        let __t_9 := sh
        let __t_10 ← Pion.Array.set ts1.pq_head __t_9 n
        let ts2 := { ts1 with pq_head := __t_10 }
        Aeneas.Std.Result.ok (.inr (variants1, ts2))
    else
      let ts3 := { ts with pq_next := (Pion.Array.push ts.pq_next (-1)#i32) }
      Aeneas.Std.Result.ok (.inr (variants, ts3))
  match __s with
  | .inl __r1 => Aeneas.Std.Result.ok __r1
  | .inr (variants2, ts4) =>
    let ts5 := { ts4 with ps := (Pion.Array.push ts4.ps sh) }
    let ts6 := { ts5 with pt := (Pion.Array.push ts5.pt th) }
    if variants2 >= 4#i32 then
      let ts7 := { ts6 with pe := (Pion.Array.push ts6.pe (Pion.Array.ofList [] : (Pion.Array qbe_tv.Fact))) }
      Aeneas.Std.Result.ok (n, ts7)
    else
      let ts8 := { ts6 with pe := (Pion.Array.push ts6.pe (Pion.Array.copy cand)) }
      Aeneas.Std.Result.ok (n, ts8)

def enqueue_loop0.body (np : Aeneas.Std.I32) (src : qbe_tv.Func) (sh : Aeneas.Std.I32) (svid : (Pion.Array Aeneas.Std.I32)) (es : (Pion.Array qbe_tv.Fact)) (sp : Aeneas.Std.I32) (k : Aeneas.Std.I32) (cand : (Pion.Array qbe_tv.Fact)) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact) × qbe_tv.ValGraph) (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact) × qbe_tv.ValGraph)) := do
  let __t_7 ← do
    if k < np then
      let __t_5 ← Pion.Array.length cand
      let __t_6 ← qbe_tv.facts_cap
      Aeneas.Std.Result.ok (Decidable.decide (__t_5 < __t_6))
    else
      Aeneas.Std.Result.ok Bool.false
  if __t_7 then
    let __t_8 ← Pion.Array.get src.blocks sh
    let __t_9 ← Pion.Array.get __t_8.phis k
    let d := __t_9.dst
    let __t_11 ← do
      if d >= 0#i32 then
        let __t_10 ← Pion.Array.length svid
        Aeneas.Std.Result.ok (Decidable.decide (d < __t_10))
      else
        Aeneas.Std.Result.ok Bool.false
    let __t_14 ← do
      if __t_11 then
        let __t_12 ← Pion.Array.get svid d
        let __t_13 ← qbe_tv.vg_is_phi_of vg __t_12 sh
        Aeneas.Std.Result.ok __t_13
      else
        Aeneas.Std.Result.ok Bool.false
    let (vg1, cand1) ← do
      if __t_14 then
        let v0 ← Pion.Array.get svid d
        let (v1, vg2) ← qbe_tv.vg_use vg qbe_tv.Cls.W v0
        let (vg3, cand2) ← qbe_tv.add_phi_fact vg2 cand src svid es sp sh v0
        let (vg4, cand3) ← qbe_tv.add_phi_fact vg3 cand2 src svid es sp sh v1
        Aeneas.Std.Result.ok (vg4, cand3)
      else
        Aeneas.Std.Result.ok (vg, cand)
    let k1 := (Pion.I32.add k 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (k1, cand1, vg1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (k, cand, vg))

def enqueue_loop0 (np : Aeneas.Std.I32) (src : qbe_tv.Func) (sh : Aeneas.Std.I32) (svid : (Pion.Array Aeneas.Std.I32)) (es : (Pion.Array qbe_tv.Fact)) (sp : Aeneas.Std.I32) (k : Aeneas.Std.I32) (cand : (Pion.Array qbe_tv.Fact)) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact) × qbe_tv.ValGraph) :=
  Aeneas.Std.loop (fun (k, cand, vg) => qbe_tv.enqueue_loop0.body np src sh svid es sp k cand vg) (k, cand, vg)

def enqueue_loop1.body (es : (Pion.Array qbe_tv.Fact)) (m : (Pion.Array Bool)) (own : (Pion.Array qbe_tv.Fact)) (sh : Aeneas.Std.I32) (x : Aeneas.Std.I32) (cand : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact)) (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact))) := do
  let __t_27 ← do
    if x >= 0#i32 then
      let __t_25 ← Pion.Array.length cand
      let __t_26 ← qbe_tv.facts_cap
      Aeneas.Std.Result.ok (Decidable.decide (__t_25 < __t_26))
    else
      Aeneas.Std.Result.ok Bool.false
  if __t_27 then
    let fa ← Pion.Array.get es x
    let __t_30 ← do
      if fa.vid >= 0#i32 then
        let __t_29 ← Pion.Array.length m
        Aeneas.Std.Result.ok (Decidable.decide (fa.vid < __t_29))
      else
        Aeneas.Std.Result.ok Bool.false
    let __t_32 ← do
      if __t_30 then
        let __t_31 ← Pion.Array.get m fa.vid
        Aeneas.Std.Result.ok (!__t_31)
      else
        Aeneas.Std.Result.ok Bool.false
    let __t_34 ← do
      if __t_32 then
        let __t_33 ← qbe_tv.fact_in cand fa.vid fa.zero
        Aeneas.Std.Result.ok (!__t_33)
      else
        Aeneas.Std.Result.ok Bool.false
    let __t_36 ← do
      if __t_34 then
        let __t_35 ← qbe_tv.fact_in own fa.vid fa.zero
        Aeneas.Std.Result.ok (!__t_35)
      else
        Aeneas.Std.Result.ok Bool.false
    let cand1 ← do
      if __t_36 then
        let cand2 := (Pion.Array.push cand (qbe_tv.Fact.mk sh fa.vid fa.zero))
        Aeneas.Std.Result.ok cand2
      else
        Aeneas.Std.Result.ok cand
    let x1 := (Pion.I32.sub x 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (x1, cand1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (x, cand))

def enqueue_loop1 (es : (Pion.Array qbe_tv.Fact)) (m : (Pion.Array Bool)) (own : (Pion.Array qbe_tv.Fact)) (sh : Aeneas.Std.I32) (x : Aeneas.Std.I32) (cand : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact)) :=
  Aeneas.Std.loop (fun (x, cand) => qbe_tv.enqueue_loop1.body es m own sh x cand) (x, cand)

/-- `fn:qbe_tv::enqueue` -/
def enqueue (vg : qbe_tv.ValGraph) (ts : qbe_tv.TgtState) (src : qbe_tv.Func) (svid : (Pion.Array Aeneas.Std.I32)) (facts : (Pion.Array qbe_tv.Fact)) (sp : Aeneas.Std.I32) (tp : Aeneas.Std.I32) (sh : Aeneas.Std.I32) (th : Aeneas.Std.I32) (tcv : Aeneas.Std.I32) (tz : Bool) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph × qbe_tv.TgtState) := do
  let (es, vg1) ← qbe_tv.edge_cf_set vg src svid ts.cur_cf sp sh tcv tz
  let ts1 := { ts with e_sp := (Pion.Array.push ts.e_sp sp) }
  let ts2 := { ts1 with e_tp := (Pion.Array.push ts1.e_tp tp) }
  let ts3 := { ts2 with e_sh := (Pion.Array.push ts2.e_sh sh) }
  let ts4 := { ts3 with e_th := (Pion.Array.push ts3.e_th th) }
  let ts5 := { ts4 with e_fs := (Pion.Array.push ts4.e_fs (Pion.Array.copy es)) }
  let cand := (Pion.Array.ofList [] : (Pion.Array qbe_tv.Fact))
  let np ← do
    if ts5.phi_facts then
      let __t_2 ← Pion.Array.get src.blocks sh
      let __t_3 ← Pion.Array.length __t_2.phis
      Aeneas.Std.Result.ok __t_3
    else
      Aeneas.Std.Result.ok 0#i32
  let k := 0#i32
  let (k1, cand1, vg2) ← qbe_tv.enqueue_loop0 np src sh svid es sp k cand vg1
  let m ← qbe_tv.blk_mentions_table vg2 sh
  let own ← qbe_tv.facts_of facts sh
  let __t_24 ← Pion.Array.length es
  let x := (Pion.I32.sub __t_24 1#i32)
  let (x1, cand2) ← qbe_tv.enqueue_loop1 es m own sh x cand1
  let (__t_38, ts6) ← qbe_tv.enqueue_pair ts5 sh th cand2
  Aeneas.Std.Result.ok (__t_38, vg2, ts6)

def map_head_phis_loop0.body (np : Aeneas.Std.I32) (tgt : qbe_tv.Func) (tb : Aeneas.Std.I32) (si : qbe_tv.FnInfo) (svid : (Pion.Array Aeneas.Std.I32)) (src : qbe_tv.Func) (sb : Aeneas.Std.I32) (j : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) (ts : qbe_tv.TgtState) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.ValGraph × qbe_tv.TgtState) (Sum ((Option qbe_tv.TvFail) × qbe_tv.ValGraph × qbe_tv.TgtState) (Aeneas.Std.I32 × qbe_tv.ValGraph × qbe_tv.TgtState))) := do
  if j < np then
    let __t_2 ← Pion.Array.get tgt.blocks tb
    let __t_3 ← Pion.Array.get __t_2.phis j
    let d := __t_3.dst
    let __t_4 ← Pion.Array.get tgt.blocks tb
    let __t_5 ← Pion.Array.get __t_4.phis j
    let c := __t_5.cls
    let h := (-1)#i32
    let __t_7 ← do
      if ((Decidable.decide (d >= 0#i32)) && (Decidable.decide (d < si.nt))) then
        let __t_6 ← Pion.Array.length svid
        Aeneas.Std.Result.ok (Decidable.decide (d < __t_6))
      else
        Aeneas.Std.Result.ok Bool.false
    let (h1, vg1) ← do
      if __t_7 then
        let k ← qbe_tv.find_phi src sb d
        if k >= 0#i32 then
          let __t_9 ← Pion.Array.get src.blocks sb
          let __t_10 ← Pion.Array.get __t_9.phis k
          if (__t_10.cls == c) then
            let h2 ← Pion.Array.get svid d
            Aeneas.Std.Result.ok (h2, vg)
          else
            Aeneas.Std.Result.ok (h, vg)
        else
          let __t_12 ← Pion.Array.get si.def_kind d
          let __t_14 ← do
            if __t_12 ≠ 0#i32 then
              let __t_13 ← Pion.Array.get svid d
              Aeneas.Std.Result.ok (Decidable.decide (__t_13 >= 0#i32))
            else
              Aeneas.Std.Result.ok Bool.false
          if __t_14 then
            let __t_15 ← Pion.Array.get svid d
            let (v, vg2) ← qbe_tv.vg_use vg c __t_15
            let __t_19 ← do
              if v >= 0#i32 then
                let __t_18 ← qbe_tv.vid_mentions_blk vg2 v sb
                Aeneas.Std.Result.ok (!__t_18)
              else
                Aeneas.Std.Result.ok Bool.false
            if __t_19 then
              let h3 := v
              Aeneas.Std.Result.ok (h3, vg2)
            else
              Aeneas.Std.Result.ok (h, vg2)
          else
            Aeneas.Std.Result.ok (h, vg)
      else
        Aeneas.Std.Result.ok (h, vg)
    if h1 < 0#i32 then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl ((Option.some (qbe_tv.TvFail.PhiUnmapped tb d) : (Option qbe_tv.TvFail)), vg1, ts)))
    else
      let __t_20 ← Pion.Array.get vg1.nodes h1
      let __s : (Sum ((Option qbe_tv.TvFail) × qbe_tv.ValGraph × qbe_tv.TgtState) Unit) ← do
        match __t_20 with
        | .SPhi _ b0 _ =>
          if b0 ≠ sb then
            Aeneas.Std.Result.ok (.inl ((Option.some (qbe_tv.TvFail.PhiUnmapped tb d) : (Option qbe_tv.TvFail)), vg1, ts))
          else
            Aeneas.Std.Result.ok (.inr ())
        | _ =>
          Aeneas.Std.Result.ok (.inr ())
      match __s with
      | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
      | .inr () =>
        let __t_21 ← Pion.Array.get ts.tvid d
        let __s1 : (Sum ((Option qbe_tv.TvFail) × qbe_tv.ValGraph × qbe_tv.TgtState) qbe_tv.TgtState) ← do
          if __t_21 >= 0#i32 then
            let __t_22 ← Pion.Array.get ts.tvid d
            if __t_22 ≠ h1 then
              Aeneas.Std.Result.ok (.inl ((Option.some (qbe_tv.TvFail.PhiConflict d) : (Option qbe_tv.TvFail)), vg1, ts))
            else
              Aeneas.Std.Result.ok (.inr ts)
          else
            let __t_23 := d
            let __t_24 ← Pion.Array.set ts.tvid __t_23 h1
            let ts1 := { ts with tvid := __t_24 }
            Aeneas.Std.Result.ok (.inr ts1)
        match __s1 with
        | .inl __r1 => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r1))
        | .inr ts2 =>
          let j1 := (Pion.I32.add j 1#i32)
          Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (j1, vg1, ts2))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (j, vg, ts)))

def map_head_phis_loop0 (np : Aeneas.Std.I32) (tgt : qbe_tv.Func) (tb : Aeneas.Std.I32) (si : qbe_tv.FnInfo) (svid : (Pion.Array Aeneas.Std.I32)) (src : qbe_tv.Func) (sb : Aeneas.Std.I32) (j : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) (ts : qbe_tv.TgtState) :
    Aeneas.Std.Result (Sum ((Option qbe_tv.TvFail) × qbe_tv.ValGraph × qbe_tv.TgtState) (Aeneas.Std.I32 × qbe_tv.ValGraph × qbe_tv.TgtState)) :=
  Aeneas.Std.loop (fun (j, vg, ts) => qbe_tv.map_head_phis_loop0.body np tgt tb si svid src sb j vg ts) (j, vg, ts)

/-- `fn:qbe_tv::map_head_phis` -/
def map_head_phis (vg : qbe_tv.ValGraph) (ts : qbe_tv.TgtState) (src : qbe_tv.Func) (si : qbe_tv.FnInfo) (svid : (Pion.Array Aeneas.Std.I32)) (tgt : qbe_tv.Func) (sb : Aeneas.Std.I32) (tb : Aeneas.Std.I32) :
    Aeneas.Std.Result ((Option qbe_tv.TvFail) × qbe_tv.ValGraph × qbe_tv.TgtState) := do
  let __t ← Pion.Array.get tgt.blocks tb
  let np ← Pion.Array.length __t.phis
  let j := 0#i32
  let __s ← qbe_tv.map_head_phis_loop0 np tgt tb si svid src sb j vg ts
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr (j1, vg1, ts1) =>
    Aeneas.Std.Result.ok ((Option.none : (Option qbe_tv.TvFail)), vg1, ts1)

/-- `fn:qbe_tv::is_phi_of_blk` -/
def is_phi_of_blk (f : qbe_tv.Func) (b : Aeneas.Std.I32) (a : qbe_tv.Atom) :
    Aeneas.Std.Result Bool := do
  match a with
  | .Temp t =>
    let __t_1 ← qbe_tv.find_phi f b t
    Aeneas.Std.Result.ok (Decidable.decide (__t_1 >= 0#i32))
  | _ =>
    Aeneas.Std.Result.ok Bool.false

def absorb_tgt_phis_loop0.body (np : Aeneas.Std.I32) (tgt : qbe_tv.Func) (m : Aeneas.Std.I32) (pred : Aeneas.Std.I32) (ti : qbe_tv.FnInfo) (j : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) (ts : qbe_tv.TgtState) (vals : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.ValGraph × qbe_tv.TgtState × (Pion.Array Aeneas.Std.I32)) (Sum ((Option qbe_tv.TvFail) × qbe_tv.ValGraph × qbe_tv.TgtState) (Aeneas.Std.I32 × qbe_tv.ValGraph × qbe_tv.TgtState × (Pion.Array Aeneas.Std.I32)))) := do
  if j < np then
    let __t_2 ← Pion.Array.get tgt.blocks m
    let __t_3 ← Pion.Array.get __t_2.phis j
    let d := __t_3.dst
    let __t_4 ← Pion.Array.get tgt.blocks m
    let __t_5 ← Pion.Array.get __t_4.phis j
    let c := __t_5.cls
    let ai ← qbe_tv.phi_arm_index tgt m j pred
    if ai < 0#i32 then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl ((Option.some (qbe_tv.TvFail.PhiUnmapped m d) : (Option qbe_tv.TvFail)), vg, ts)))
    else
      let __t_7 ← Pion.Array.get tgt.blocks m
      let __t_8 ← Pion.Array.get __t_7.phis j
      let __t_9 ← Pion.Array.get __t_8.arms ai
      let a := __t_9.value
      let __t_10 ← qbe_tv.is_phi_of_blk tgt m a
      if __t_10 then
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl ((Option.some (qbe_tv.TvFail.UnknownValue d) : (Option qbe_tv.TvFail)), vg, ts)))
      else
        let (v, vg1, ts1) ← qbe_tv.t_atom vg ts tgt ti c a
        if v < 0#i32 then
          Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl ((Option.some (qbe_tv.TvFail.UnknownValue d) : (Option qbe_tv.TvFail)), vg1, ts1)))
        else
          let __t_14 := j
          let vals1 ← Pion.Array.set vals __t_14 v
          let j1 := (Pion.I32.add j 1#i32)
          Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (j1, vg1, ts1, vals1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (j, vg, ts, vals)))

def absorb_tgt_phis_loop0 (np : Aeneas.Std.I32) (tgt : qbe_tv.Func) (m : Aeneas.Std.I32) (pred : Aeneas.Std.I32) (ti : qbe_tv.FnInfo) (j : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) (ts : qbe_tv.TgtState) (vals : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Sum ((Option qbe_tv.TvFail) × qbe_tv.ValGraph × qbe_tv.TgtState) (Aeneas.Std.I32 × qbe_tv.ValGraph × qbe_tv.TgtState × (Pion.Array Aeneas.Std.I32))) :=
  Aeneas.Std.loop (fun (j, vg, ts, vals) => qbe_tv.absorb_tgt_phis_loop0.body np tgt m pred ti j vg ts vals) (j, vg, ts, vals)

def absorb_tgt_phis_loop1.body (np : Aeneas.Std.I32) (tgt : qbe_tv.Func) (m : Aeneas.Std.I32) (vals : (Pion.Array Aeneas.Std.I32)) (vg : qbe_tv.ValGraph) (k : Aeneas.Std.I32) (ts : qbe_tv.TgtState) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.TgtState) (Sum ((Option qbe_tv.TvFail) × qbe_tv.ValGraph × qbe_tv.TgtState) (Aeneas.Std.I32 × qbe_tv.TgtState))) := do
  if k < np then
    let __t_16 ← Pion.Array.get tgt.blocks m
    let __t_17 ← Pion.Array.get __t_16.phis k
    let d_1 := __t_17.dst
    let __t_18 ← Pion.Array.get ts.tvid d_1
    let __t_21 ← do
      if __t_18 >= 0#i32 then
        let __t_19 ← Pion.Array.get ts.tvid d_1
        let __t_20 ← Pion.Array.get vals k
        Aeneas.Std.Result.ok (__t_19 != __t_20)
      else
        Aeneas.Std.Result.ok Bool.false
    if __t_21 then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl ((Option.some (qbe_tv.TvFail.PhiConflict d_1) : (Option qbe_tv.TvFail)), vg, ts)))
    else
      let __t_22 ← Pion.Array.get ts.tvid d_1
      let ts1 ← do
        if __t_22 < 0#i32 then
          let __t_23 := d_1
          let __t_24 ← Pion.Array.get vals k
          let __t_25 ← Pion.Array.set ts.tvid __t_23 __t_24
          let ts2 := { ts with tvid := __t_25 }
          Aeneas.Std.Result.ok ts2
        else
          Aeneas.Std.Result.ok ts
      let k1 := (Pion.I32.add k 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (k1, ts1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (k, ts)))

def absorb_tgt_phis_loop1 (np : Aeneas.Std.I32) (tgt : qbe_tv.Func) (m : Aeneas.Std.I32) (vals : (Pion.Array Aeneas.Std.I32)) (vg : qbe_tv.ValGraph) (k : Aeneas.Std.I32) (ts : qbe_tv.TgtState) :
    Aeneas.Std.Result (Sum ((Option qbe_tv.TvFail) × qbe_tv.ValGraph × qbe_tv.TgtState) (Aeneas.Std.I32 × qbe_tv.TgtState)) :=
  Aeneas.Std.loop (fun (k, ts) => qbe_tv.absorb_tgt_phis_loop1.body np tgt m vals vg k ts) (k, ts)

/-- `fn:qbe_tv::absorb_tgt_phis` -/
def absorb_tgt_phis (vg : qbe_tv.ValGraph) (ts : qbe_tv.TgtState) (tgt : qbe_tv.Func) (ti : qbe_tv.FnInfo) (m : Aeneas.Std.I32) (pred : Aeneas.Std.I32) :
    Aeneas.Std.Result ((Option qbe_tv.TvFail) × qbe_tv.ValGraph × qbe_tv.TgtState) := do
  let __t ← Pion.Array.get tgt.blocks m
  let np ← Pion.Array.length __t.phis
  let vals := (Pion.Array.make np (-1)#i32 : (Pion.Array Aeneas.Std.I32))
  let j := 0#i32
  let __s ← qbe_tv.absorb_tgt_phis_loop0 np tgt m pred ti j vg ts vals
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr (j1, vg1, ts1, vals1) =>
    let k := 0#i32
    let __s1 ← qbe_tv.absorb_tgt_phis_loop1 np tgt m vals1 vg1 k ts1
    match __s1 with
    | .inl __r1 => Aeneas.Std.Result.ok __r1
    | .inr (k1, ts2) =>
      Aeneas.Std.Result.ok ((Option.none : (Option qbe_tv.TvFail)), vg1, ts2)

/-- `fn:qbe_tv::term_compare` -/
def term_compare (vg : qbe_tv.ValGraph) (ts : qbe_tv.TgtState) (src : qbe_tv.Func) (svid : (Pion.Array Aeneas.Std.I32)) (facts : (Pion.Array qbe_tv.Fact)) (fs : (Pion.Array qbe_tv.Fact)) (sv : qbe_tv.TView) (tv : qbe_tv.TView) (sc : Aeneas.Std.I32) (tc : Aeneas.Std.I32) :
    Aeneas.Std.Result ((Option qbe_tv.TvFail) × qbe_tv.ValGraph × qbe_tv.TgtState) := do
  match sv with
  | .VRet sh scls svv =>
    match tv with
    | .VRet th tcls tvv =>
      if sh ≠ th then
        Aeneas.Std.Result.ok ((Option.some (qbe_tv.TvFail.RetMismatch sc tc) : (Option qbe_tv.TvFail)), vg, ts)
      else
        let (__t_5, vg1) ← do
          if sh then
            if (scls != tcls) then
              Aeneas.Std.Result.ok (Bool.true, vg)
            else
              let (__t_3, vg2) ← qbe_tv.eq_under vg fs svv tvv
              Aeneas.Std.Result.ok ((!__t_3), vg2)
          else
            Aeneas.Std.Result.ok (Bool.false, vg)
        if __t_5 then
          Aeneas.Std.Result.ok ((Option.some (qbe_tv.TvFail.RetMismatch sc tc) : (Option qbe_tv.TvFail)), vg1, ts)
        else
          let ts1 := { ts with cur_fin := qbe_tv.EndCert.EndRet }
          Aeneas.Std.Result.ok ((Option.none : (Option qbe_tv.TvFail)), vg1, ts1)
    | _ =>
      Aeneas.Std.Result.ok ((Option.some (qbe_tv.TvFail.TermMismatch sc tc) : (Option qbe_tv.TvFail)), vg, ts)
  | .VHlt =>
    match tv with
    | .VHlt =>
      let ts2 := { ts with cur_fin := qbe_tv.EndCert.EndHlt }
      Aeneas.Std.Result.ok ((Option.none : (Option qbe_tv.TvFail)), vg, ts2)
    | _ =>
      Aeneas.Std.Result.ok ((Option.some (qbe_tv.TvFail.TermMismatch sc tc) : (Option qbe_tv.TvFail)), vg, ts)
  | .VJnz cs s1 s2 =>
    match tv with
    | .VJnz ct t1 t2 =>
      let (__t_11, vg3) ← qbe_tv.eq_under vg fs cs ct
      if __t_11 then
        let (i1, vg4, ts3) ← qbe_tv.enqueue vg3 ts src svid facts sc tc s1 t1 ct Bool.false
        let (i2, vg5, ts4) ← qbe_tv.enqueue vg4 ts3 src svid facts sc tc s2 t2 ct Bool.true
        let ts5 := { ts4 with cur_fin := (qbe_tv.EndCert.EndJnz Bool.false i1 i2) }
        Aeneas.Std.Result.ok ((Option.none : (Option qbe_tv.TvFail)), vg5, ts5)
      else
        let (z, vg6) ← qbe_tv.vg_konst vg3 qbe_tv.Cls.W 0#u64
        let (ns, vg7) ← qbe_tv.vg_canon_bin vg6 qbe_tv.Cls.W (qbe_tv.BinOp.CEq qbe_tv.Cls.W) cs z
        let (nt, vg8) ← qbe_tv.vg_canon_bin vg7 qbe_tv.Cls.W (qbe_tv.BinOp.CEq qbe_tv.Cls.W) ct z
        let (__t_25, vg9) ← qbe_tv.eq_under vg8 fs ns ct
        let (__t_28, vg10) ← do
          if __t_25 then
            Aeneas.Std.Result.ok (Bool.true, vg9)
          else
            let (__t_27, vg11) ← qbe_tv.eq_under vg9 fs cs nt
            Aeneas.Std.Result.ok (__t_27, vg11)
        if __t_28 then
          let (i1_1, vg12, ts6) ← qbe_tv.enqueue vg10 ts src svid facts sc tc s1 t2 ct Bool.true
          let (i2_1, vg13, ts7) ← qbe_tv.enqueue vg12 ts6 src svid facts sc tc s2 t1 ct Bool.false
          let ts8 := { ts7 with cur_fin := (qbe_tv.EndCert.EndJnz Bool.true i1_1 i2_1) }
          Aeneas.Std.Result.ok ((Option.none : (Option qbe_tv.TvFail)), vg13, ts8)
        else
          Aeneas.Std.Result.ok ((Option.some (qbe_tv.TvFail.CondMismatch sc tc) : (Option qbe_tv.TvFail)), vg10, ts)
    | _ =>
      Aeneas.Std.Result.ok ((Option.some (qbe_tv.TvFail.TermMismatch sc tc) : (Option qbe_tv.TvFail)), vg, ts)
  | .VJmp _ =>
    Aeneas.Std.Result.ok ((Option.some (qbe_tv.TvFail.TermMismatch sc tc) : (Option qbe_tv.TvFail)), vg, ts)

/-- `fn:qbe_tv::is_load` -/
def is_load (inst : qbe_tv.Inst) :
    Aeneas.Std.Result Bool := do
  match inst with
  | .Load _ _ _ _ _ =>
    Aeneas.Std.Result.ok Bool.true
  | _ =>
    Aeneas.Std.Result.ok Bool.false

def dead_load_shadowed_loop0.body (n : Aeneas.Std.I32) (src : qbe_tv.Func) (b : Aeneas.Std.I32) (c : qbe_tv.Cls) (w : qbe_tv.MemWidth) (sg : Bool) (slive : (Pion.Array Bool)) (svid : (Pion.Array Aeneas.Std.I32)) (a : qbe_tv.Atom) (fs : (Pion.Array qbe_tv.Fact)) (y : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.ValGraph) (Sum (Bool × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph))) := do
  if y < n then
    let __t_5 ← Pion.Array.get src.blocks b
    let __t_6 ← Pion.Array.get __t_5.insts y
    let __s : (Sum (Bool × qbe_tv.ValGraph) qbe_tv.ValGraph) ← do
      match __t_6 with
      | .Store _ _ _ =>
        Aeneas.Std.Result.ok (.inl (Bool.false, vg))
      | .Call _ _ _ _ _ =>
        Aeneas.Std.Result.ok (.inl (Bool.false, vg))
      | .Alloc _ _ _ =>
        Aeneas.Std.Result.ok (.inl (Bool.false, vg))
      | .Load _ c2 w2 sg2 a2 =>
        let __t_10 ← do
          if (((c2 == c) && (w2 == w)) && (sg2 == sg)) then
            let __t_7 ← Pion.Array.get src.blocks b
            let __t_8 ← Pion.Array.get __t_7.insts y
            let __t_9 ← qbe_tv.src_effect_elidable slive __t_8
            Aeneas.Std.Result.ok (!__t_9)
          else
            Aeneas.Std.Result.ok Bool.false
        if __t_10 then
          let (av, vg1) ← qbe_tv.atom_use vg svid qbe_tv.Cls.L a
          let (av2, vg2) ← qbe_tv.atom_use vg1 svid qbe_tv.Cls.L a2
          let (__t_16, vg3) ← qbe_tv.eq_under vg2 fs av av2
          if __t_16 then
            Aeneas.Std.Result.ok (.inl (Bool.true, vg3))
          else
            Aeneas.Std.Result.ok (.inr vg3)
        else
          Aeneas.Std.Result.ok (.inr vg)
      | _ =>
        Aeneas.Std.Result.ok (.inr vg)
    match __s with
    | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
    | .inr vg4 =>
      let y1 := (Pion.I32.add y 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (y1, vg4))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (y, vg)))

def dead_load_shadowed_loop0 (n : Aeneas.Std.I32) (src : qbe_tv.Func) (b : Aeneas.Std.I32) (c : qbe_tv.Cls) (w : qbe_tv.MemWidth) (sg : Bool) (slive : (Pion.Array Bool)) (svid : (Pion.Array Aeneas.Std.I32)) (a : qbe_tv.Atom) (fs : (Pion.Array qbe_tv.Fact)) (y : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Sum (Bool × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph)) :=
  Aeneas.Std.loop (fun (y, vg) => qbe_tv.dead_load_shadowed_loop0.body n src b c w sg slive svid a fs y vg) (y, vg)

/-- `fn:qbe_tv::dead_load_shadowed` -/
def dead_load_shadowed (vg : qbe_tv.ValGraph) (src : qbe_tv.Func) (svid : (Pion.Array Aeneas.Std.I32)) (slive : (Pion.Array Bool)) (fs : (Pion.Array qbe_tv.Fact)) (b : Aeneas.Std.I32) (x : Aeneas.Std.I32) :
    Aeneas.Std.Result (Bool × qbe_tv.ValGraph) := do
  let __t ← Pion.Array.get src.blocks b
  let __t_1 ← Pion.Array.get __t.insts x
  match __t_1 with
  | .Load _ c w sg a =>
    let __t_3 ← Pion.Array.get src.blocks b
    let n ← Pion.Array.length __t_3.insts
    let y := (Pion.I32.add x 1#i32)
    let __s ← qbe_tv.dead_load_shadowed_loop0 n src b c w sg slive svid a fs y vg
    match __s with
    | .inl __r => Aeneas.Std.Result.ok __r
    | .inr (y1, vg1) =>
      Aeneas.Std.Result.ok (Bool.false, vg1)
  | _ =>
    Aeneas.Std.Result.ok (Bool.false, vg)

/-- `fn:qbe_tv::empty_hop` -/
def empty_hop (f : qbe_tv.Func) (s : Aeneas.Std.I32) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  let __t_1 ← do
    if s < 0#i32 then
      Aeneas.Std.Result.ok Bool.true
    else
      let __t ← Pion.Array.length f.blocks
      Aeneas.Std.Result.ok (Decidable.decide (s >= __t))
  if __t_1 then
    Aeneas.Std.Result.ok (-1)#i32
  else
    let __t_2 ← Pion.Array.get f.blocks s
    let __t_3 ← Pion.Array.length __t_2.phis
    let __t_6 ← do
      if __t_3 > 0#i32 then
        Aeneas.Std.Result.ok Bool.true
      else
        let __t_4 ← Pion.Array.get f.blocks s
        let __t_5 ← Pion.Array.length __t_4.insts
        Aeneas.Std.Result.ok (Decidable.decide (__t_5 > 0#i32))
    if __t_6 then
      Aeneas.Std.Result.ok s
    else
      let __t_7 ← Pion.Array.get f.blocks s
      let __t_8 := __t_7.term
      match __t_8 with
      | .Jmp n =>
        Aeneas.Std.Result.ok n
      | _ =>
        Aeneas.Std.Result.ok s

/-- `fn:qbe_tv::empty_diamond` -/
def empty_diamond (f : qbe_tv.Func) (b : Aeneas.Std.I32) :
    Aeneas.Std.Result Bool := do
  let __t ← Pion.Array.get f.blocks b
  let __t_1 := __t.term
  match __t_1 with
  | .Jnz _ s1 s2 =>
    let j1 ← qbe_tv.empty_hop f s1
    let j2 ← qbe_tv.empty_hop f s2
    Aeneas.Std.Result.ok ((Decidable.decide (j1 >= 0#i32)) && (j1 == j2))
  | _ =>
    Aeneas.Std.Result.ok Bool.false

/-- `fn:qbe_tv::prefer_src_join` -/
def prefer_src_join (vg : qbe_tv.ValGraph) (src : qbe_tv.Func) (svid : (Pion.Array Aeneas.Std.I32)) (facts : (Pion.Array qbe_tv.Fact)) (tgt : qbe_tv.Func) (fs : (Pion.Array qbe_tv.Fact)) (sv : qbe_tv.TView) (tv : qbe_tv.TView) (r : Aeneas.Std.I32) (tc : Aeneas.Std.I32) :
    Aeneas.Std.Result (Bool × qbe_tv.ValGraph) := do
  match tv with
  | .VJnz ct _ _ =>
    let (z, vg1) ← qbe_tv.vg_konst vg qbe_tv.Cls.W 0#u64
    let (nt, vg2) ← qbe_tv.vg_canon_bin vg1 qbe_tv.Cls.W (qbe_tv.BinOp.CEq qbe_tv.Cls.W) ct z
    let (here, vg3) ← do
      match sv with
      | .VJnz cs _ _ =>
        let (ns, vg4) ← qbe_tv.vg_canon_bin vg2 qbe_tv.Cls.W (qbe_tv.BinOp.CEq qbe_tv.Cls.W) cs z
        let (__t_9, vg5) ← qbe_tv.eq_under vg4 fs cs ct
        let (__t_12, vg6) ← do
          if __t_9 then
            Aeneas.Std.Result.ok (Bool.true, vg5)
          else
            let (__t_11, vg7) ← qbe_tv.eq_under vg5 fs ns ct
            Aeneas.Std.Result.ok (__t_11, vg7)
        if __t_12 then
          Aeneas.Std.Result.ok (Bool.true, vg6)
        else
          let (__t_14, vg8) ← qbe_tv.eq_under vg6 fs cs nt
          Aeneas.Std.Result.ok (__t_14, vg8)
      | _ =>
        Aeneas.Std.Result.ok (Bool.false, vg2)
    if (!here) then
      Aeneas.Std.Result.ok (Bool.true, vg3)
    else
      let __t_16 ← qbe_tv.empty_diamond tgt tc
      if __t_16 then
        Aeneas.Std.Result.ok (Bool.false, vg3)
      else
        let rfs ← qbe_tv.facts_of facts r
        let (__t_19, vg9) ← qbe_tv.src_view vg3 src svid rfs r
        match __t_19 with
        | .VJnz cr _ _ =>
          let (__t_22, vg10) ← qbe_tv.eq_under vg9 rfs cr ct
          if __t_22 then
            Aeneas.Std.Result.ok (Bool.true, vg10)
          else
            let (__t_24, vg11) ← qbe_tv.eq_under vg10 rfs cr nt
            Aeneas.Std.Result.ok (__t_24, vg11)
        | _ =>
          Aeneas.Std.Result.ok (Bool.false, vg9)
  | _ =>
    Aeneas.Std.Result.ok (Bool.false, vg)

/-- `fn:qbe_tv::next_jump` -/
def next_jump (vg : qbe_tv.ValGraph) (ts : qbe_tv.TgtState) (src : qbe_tv.Func) (si : qbe_tv.FnInfo) (svid : (Pion.Array Aeneas.Std.I32)) (facts : (Pion.Array qbe_tv.Fact)) (tgt : qbe_tv.Func) (ti : qbe_tv.FnInfo) (fs : (Pion.Array qbe_tv.Fact)) (schain : (Pion.Array Aeneas.Std.I32)) (tchain : (Pion.Array Aeneas.Std.I32)) (sc : Aeneas.Std.I32) (tc : Aeneas.Std.I32) :
    Aeneas.Std.Result ((Pion.Res (Aeneas.Std.I32 × Aeneas.Std.I32) qbe_tv.TvFail) × qbe_tv.ValGraph × qbe_tv.TgtState) := do
  let act := 0#i32
  let nxt := (-1)#i32
  let (sv, vg1) ← qbe_tv.src_view vg src svid fs sc
  let (tv, vg2, ts1) ← qbe_tv.tgt_view vg1 ts tgt ti fs tc
  let sj ← qbe_tv.view_jmp sv
  let tj ← qbe_tv.view_jmp tv
  if ((Decidable.decide (sj >= 0#i32)) && (Decidable.decide (tj >= 0#i32))) then
    let __t_8 ← do
      if sj > 0#i32 then
        let __t_7 ← qbe_tv.contains_int schain sj
        Aeneas.Std.Result.ok (!__t_7)
      else
        Aeneas.Std.Result.ok Bool.false
    let s_ok ← do
      if __t_8 then
        let __t_9 ← qbe_tv.blk_has_phi_leaf vg2 src svid sj
        Aeneas.Std.Result.ok (!__t_9)
      else
        Aeneas.Std.Result.ok Bool.false
    let t_ok ← do
      if tj > 0#i32 then
        let __t_11 ← qbe_tv.contains_int tchain tj
        Aeneas.Std.Result.ok (!__t_11)
      else
        Aeneas.Std.Result.ok Bool.false
    let s_triv ← do
      if s_ok then
        let __t_13 ← qbe_tv.is_pure_jmp src sj
        Aeneas.Std.Result.ok __t_13
      else
        Aeneas.Std.Result.ok Bool.false
    let t_triv ← do
      if t_ok then
        let __t_15 ← qbe_tv.is_trivial tgt tj
        Aeneas.Std.Result.ok __t_15
      else
        Aeneas.Std.Result.ok Bool.false
    let s_one ← do
      if s_ok then
        let __t_17 ← Pion.Array.get si.npred sj
        Aeneas.Std.Result.ok (__t_17 == 1#i32)
      else
        Aeneas.Std.Result.ok Bool.false
    let t_one ← do
      if t_ok then
        let __t_19 ← Pion.Array.get ti.npred tj
        Aeneas.Std.Result.ok (__t_19 == 1#i32)
      else
        Aeneas.Std.Result.ok Bool.false
    let __t_22 ← do
      if (s_ok && (!s_triv)) then
        let __t_21 ← qbe_tv.is_pure_branch src sj
        Aeneas.Std.Result.ok __t_21
      else
        Aeneas.Std.Result.ok Bool.false
    let __t_24 ← do
      if __t_22 then
        let __t_23 ← qbe_tv.phis_kept src ti sj
        Aeneas.Std.Result.ok (!__t_23)
      else
        Aeneas.Std.Result.ok Bool.false
    let (s_fold, vg3) ← do
      if __t_24 then
        let (cf, vg4) ← qbe_tv.chain_enter vg2 src svid facts fs sc sj Bool.true
        let (__t_28, vg5) ← qbe_tv.src_view vg4 src svid cf sj
        let __t_29 ← qbe_tv.view_jmp __t_28
        Aeneas.Std.Result.ok ((Decidable.decide (__t_29 > 0#i32)), vg5)
      else
        Aeneas.Std.Result.ok (Bool.false, vg2)
    if ((s_triv && t_triv) || (s_one && t_one)) then
      let act1 := 6#i32
      Aeneas.Std.Result.ok ((Pion.Res.Ok (act1, nxt) : (Pion.Res (Aeneas.Std.I32 × Aeneas.Std.I32) qbe_tv.TvFail)), vg3, ts1)
    else
      if (s_triv || s_fold) then
        let act2 := 3#i32
        let nxt1 := sj
        Aeneas.Std.Result.ok ((Pion.Res.Ok (act2, nxt1) : (Pion.Res (Aeneas.Std.I32 × Aeneas.Std.I32) qbe_tv.TvFail)), vg3, ts1)
      else
        if t_triv then
          let act3 := 4#i32
          let nxt2 := tj
          Aeneas.Std.Result.ok ((Pion.Res.Ok (act3, nxt2) : (Pion.Res (Aeneas.Std.I32 × Aeneas.Std.I32) qbe_tv.TvFail)), vg3, ts1)
        else
          if s_one then
            let act4 := 3#i32
            let nxt3 := sj
            Aeneas.Std.Result.ok ((Pion.Res.Ok (act4, nxt3) : (Pion.Res (Aeneas.Std.I32 × Aeneas.Std.I32) qbe_tv.TvFail)), vg3, ts1)
          else
            let (i, vg6, ts2) ← qbe_tv.enqueue vg3 ts1 src svid facts sc tc sj tj (-1)#i32 Bool.false
            let ts3 := { ts2 with cur_fin := (qbe_tv.EndCert.EndJmp i) }
            let act5 := 5#i32
            Aeneas.Std.Result.ok ((Pion.Res.Ok (act5, nxt) : (Pion.Res (Aeneas.Std.I32 × Aeneas.Std.I32) qbe_tv.TvFail)), vg6, ts3)
  else
    if sj >= 0#i32 then
      let __t_35 ← do
        if sj > 0#i32 then
          let __t_34 ← qbe_tv.contains_int schain sj
          Aeneas.Std.Result.ok (!__t_34)
        else
          Aeneas.Std.Result.ok Bool.false
      let __t_37 ← do
        if __t_35 then
          let __t_36 ← qbe_tv.blk_has_phi_leaf vg2 src svid sj
          Aeneas.Std.Result.ok (!__t_36)
        else
          Aeneas.Std.Result.ok Bool.false
      if __t_37 then
        let act6 := 3#i32
        let nxt4 := sj
        Aeneas.Std.Result.ok ((Pion.Res.Ok (act6, nxt4) : (Pion.Res (Aeneas.Std.I32 × Aeneas.Std.I32) qbe_tv.TvFail)), vg2, ts1)
      else
        match tv with
        | .VJnz ct t1 t2 =>
          let (i1, vg7, ts4) ← qbe_tv.enqueue vg2 ts1 src svid facts sc tc sj t1 ct Bool.false
          let (i2, vg8, ts5) ← qbe_tv.enqueue vg7 ts4 src svid facts sc tc sj t2 ct Bool.true
          let ts6 := { ts5 with cur_fin := (qbe_tv.EndCert.EndTgtBranch i1 i2) }
          let act7 := 5#i32
          Aeneas.Std.Result.ok ((Pion.Res.Ok (act7, nxt) : (Pion.Res (Aeneas.Std.I32 × Aeneas.Std.I32) qbe_tv.TvFail)), vg8, ts6)
        | _ =>
          Aeneas.Std.Result.ok ((Pion.Res.Err (qbe_tv.TvFail.TermMismatch sc tc) : (Pion.Res (Aeneas.Std.I32 × Aeneas.Std.I32) qbe_tv.TvFail)), vg2, ts1)
    else
      if tj >= 0#i32 then
        let __t_45 ← do
          if tj > 0#i32 then
            let __t_44 ← qbe_tv.contains_int tchain tj
            Aeneas.Std.Result.ok (!__t_44)
          else
            Aeneas.Std.Result.ok Bool.false
        let __t_47 ← do
          if __t_45 then
            let __t_46 ← Pion.Array.get ti.npred tj
            Aeneas.Std.Result.ok (__t_46 == 1#i32)
          else
            Aeneas.Std.Result.ok Bool.false
        if __t_47 then
          let act8 := 4#i32
          let nxt5 := tj
          Aeneas.Std.Result.ok ((Pion.Res.Ok (act8, nxt5) : (Pion.Res (Aeneas.Std.I32 × Aeneas.Std.I32) qbe_tv.TvFail)), vg2, ts1)
        else
          match sv with
          | .VJnz _ s1 s2 =>
            let r ← qbe_tv.src_join_ok vg2 src svid sc schain
            let __t_50 ← do
              if tj > 0#i32 then
                let __t_49 ← qbe_tv.contains_int tchain tj
                Aeneas.Std.Result.ok (!__t_49)
              else
                Aeneas.Std.Result.ok Bool.false
            let __t_52 ← do
              if __t_50 then
                let __t_51 ← qbe_tv.is_pure_branch tgt tj
                Aeneas.Std.Result.ok __t_51
              else
                Aeneas.Std.Result.ok Bool.false
            if __t_52 then
              let act9 := 4#i32
              let nxt6 := tj
              Aeneas.Std.Result.ok ((Pion.Res.Ok (act9, nxt6) : (Pion.Res (Aeneas.Std.I32 × Aeneas.Std.I32) qbe_tv.TvFail)), vg2, ts1)
            else
              if r > 0#i32 then
                let act10 := 7#i32
                let nxt7 := r
                Aeneas.Std.Result.ok ((Pion.Res.Ok (act10, nxt7) : (Pion.Res (Aeneas.Std.I32 × Aeneas.Std.I32) qbe_tv.TvFail)), vg2, ts1)
              else
                let (i1_1, vg9, ts7) ← qbe_tv.enqueue vg2 ts1 src svid facts sc tc s1 tj (-1)#i32 Bool.false
                let (i2_1, vg10, ts8) ← qbe_tv.enqueue vg9 ts7 src svid facts sc tc s2 tj (-1)#i32 Bool.false
                let ts9 := { ts8 with cur_fin := (qbe_tv.EndCert.EndSrcBranch i1_1 i2_1) }
                let act11 := 5#i32
                Aeneas.Std.Result.ok ((Pion.Res.Ok (act11, nxt) : (Pion.Res (Aeneas.Std.I32 × Aeneas.Std.I32) qbe_tv.TvFail)), vg10, ts9)
          | _ =>
            let __t_60 ← do
              if tj > 0#i32 then
                let __t_59 ← qbe_tv.contains_int tchain tj
                Aeneas.Std.Result.ok (!__t_59)
              else
                Aeneas.Std.Result.ok Bool.false
            if __t_60 then
              let act12 := 4#i32
              let nxt8 := tj
              Aeneas.Std.Result.ok ((Pion.Res.Ok (act12, nxt8) : (Pion.Res (Aeneas.Std.I32 × Aeneas.Std.I32) qbe_tv.TvFail)), vg2, ts1)
            else
              Aeneas.Std.Result.ok ((Pion.Res.Err (qbe_tv.TvFail.TermMismatch sc tc) : (Pion.Res (Aeneas.Std.I32 × Aeneas.Std.I32) qbe_tv.TvFail)), vg2, ts1)
      else
        let r_1 ← qbe_tv.src_join_ok vg2 src svid sc schain
        let t_branch ← do
          match tv with
          | .VJnz _ _ _ =>
            Aeneas.Std.Result.ok Bool.true
          | _ =>
            Aeneas.Std.Result.ok Bool.false
        let (__t_66, vg11) ← do
          if r_1 > 0#i32 then
            if (!t_branch) then
              Aeneas.Std.Result.ok (Bool.true, vg2)
            else
              let (__t_64, vg12) ← qbe_tv.prefer_src_join vg2 src svid facts tgt fs sv tv r_1 tc
              Aeneas.Std.Result.ok (__t_64, vg12)
          else
            Aeneas.Std.Result.ok (Bool.false, vg2)
        if __t_66 then
          let act13 := 7#i32
          let nxt9 := r_1
          Aeneas.Std.Result.ok ((Pion.Res.Ok (act13, nxt9) : (Pion.Res (Aeneas.Std.I32 × Aeneas.Std.I32) qbe_tv.TvFail)), vg11, ts1)
        else
          let (__t_69, vg13, ts10) ← qbe_tv.term_compare vg11 ts1 src svid facts fs sv tv sc tc
          match __t_69 with
          | .some e =>
            Aeneas.Std.Result.ok ((Pion.Res.Err e : (Pion.Res (Aeneas.Std.I32 × Aeneas.Std.I32) qbe_tv.TvFail)), vg13, ts10)
          | .none =>
            let act14 := 5#i32
            Aeneas.Std.Result.ok ((Pion.Res.Ok (act14, nxt) : (Pion.Res (Aeneas.Std.I32 × Aeneas.Std.I32) qbe_tv.TvFail)), vg13, ts10)

/-- `fn:qbe_tv::next_step` -/
def next_step (vg : qbe_tv.ValGraph) (ts : qbe_tv.TgtState) (src : qbe_tv.Func) (si : qbe_tv.FnInfo) (svid : (Pion.Array Aeneas.Std.I32)) (slive : (Pion.Array Bool)) (facts : (Pion.Array qbe_tv.Fact)) (tgt : qbe_tv.Func) (ti : qbe_tv.FnInfo) (fs : (Pion.Array qbe_tv.Fact)) (schain : (Pion.Array Aeneas.Std.I32)) (tchain : (Pion.Array Aeneas.Std.I32)) (sc : Aeneas.Std.I32) (sx : Aeneas.Std.I32) (tc : Aeneas.Std.I32) (tx : Aeneas.Std.I32) :
    Aeneas.Std.Result ((Pion.Res (Aeneas.Std.I32 × Aeneas.Std.I32) qbe_tv.TvFail) × qbe_tv.ValGraph × qbe_tv.TgtState) := do
  let __t ← Pion.Array.get src.blocks sc
  let __t_1 ← Pion.Array.length __t.insts
  let s_has := (Decidable.decide (sx < __t_1))
  let __t_2 ← Pion.Array.get tgt.blocks tc
  let __t_3 ← Pion.Array.length __t_2.insts
  let t_has := (Decidable.decide (tx < __t_3))
  let act := 0#i32
  let nxt := (-1)#i32
  if s_has then
    let __t_4 ← Pion.Array.get src.blocks sc
    let __t_5 ← Pion.Array.get __t_4.insts sx
    let s_elide ← qbe_tv.src_effect_elidable slive __t_5
    if t_has then
      let __t_10 ← do
        if s_elide then
          let __t_7 ← Pion.Array.get tgt.blocks tc
          let __t_8 ← Pion.Array.get __t_7.insts tx
          let __t_9 ← qbe_tv.is_load __t_8
          Aeneas.Std.Result.ok __t_9
        else
          Aeneas.Std.Result.ok Bool.false
      let (shadow, vg1) ← do
        if __t_10 then
          let (__t_12, vg2) ← qbe_tv.dead_load_shadowed vg src svid slive fs sc sx
          Aeneas.Std.Result.ok (__t_12, vg2)
        else
          Aeneas.Std.Result.ok (Bool.false, vg)
      let (r, vg3, ts1) ← do
        if shadow then
          Aeneas.Std.Result.ok (1#i32, vg1, ts)
        else
          let __t_14 ← Pion.Array.get src.blocks sc
          let __t_15 ← Pion.Array.get __t_14.insts sx
          let __t_16 ← Pion.Array.get tgt.blocks tc
          let __t_17 ← Pion.Array.get __t_16.insts tx
          let (__t_20, vg4, ts2) ← qbe_tv.match_effect vg1 ts tgt ti svid fs __t_15 __t_17
          Aeneas.Std.Result.ok (__t_20, vg4, ts2)
      if r = 0#i32 then
        let act1 := 1#i32
        Aeneas.Std.Result.ok ((Pion.Res.Ok (act1, nxt) : (Pion.Res (Aeneas.Std.I32 × Aeneas.Std.I32) qbe_tv.TvFail)), vg3, ts1)
      else
        if ((r == 1#i32) && s_elide) then
          let act2 := 2#i32
          Aeneas.Std.Result.ok ((Pion.Res.Ok (act2, nxt) : (Pion.Res (Aeneas.Std.I32 × Aeneas.Std.I32) qbe_tv.TvFail)), vg3, ts1)
        else
          if r = 2#i32 then
            Aeneas.Std.Result.ok ((Pion.Res.Err (qbe_tv.TvFail.EffectConflict tc) : (Pion.Res (Aeneas.Std.I32 × Aeneas.Std.I32) qbe_tv.TvFail)), vg3, ts1)
          else
            Aeneas.Std.Result.ok ((Pion.Res.Err (qbe_tv.TvFail.EffectMismatch sc tc) : (Pion.Res (Aeneas.Std.I32 × Aeneas.Std.I32) qbe_tv.TvFail)), vg3, ts1)
    else
      if s_elide then
        let act3 := 2#i32
        Aeneas.Std.Result.ok ((Pion.Res.Ok (act3, nxt) : (Pion.Res (Aeneas.Std.I32 × Aeneas.Std.I32) qbe_tv.TvFail)), vg, ts)
      else
        let (__t_24, vg5, ts3) ← qbe_tv.tgt_view vg ts tgt ti fs tc
        let tj ← qbe_tv.view_jmp __t_24
        let __t_27 ← do
          if tj > 0#i32 then
            let __t_26 ← qbe_tv.contains_int tchain tj
            Aeneas.Std.Result.ok (!__t_26)
          else
            Aeneas.Std.Result.ok Bool.false
        if __t_27 then
          let act4 := 4#i32
          let nxt1 := tj
          Aeneas.Std.Result.ok ((Pion.Res.Ok (act4, nxt1) : (Pion.Res (Aeneas.Std.I32 × Aeneas.Std.I32) qbe_tv.TvFail)), vg5, ts3)
        else
          Aeneas.Std.Result.ok ((Pion.Res.Err (qbe_tv.TvFail.EffectMismatch sc tc) : (Pion.Res (Aeneas.Std.I32 × Aeneas.Std.I32) qbe_tv.TvFail)), vg5, ts3)
  else
    if t_has then
      let (__t_29, vg6) ← qbe_tv.src_view vg src svid fs sc
      let sj ← qbe_tv.view_jmp __t_29
      let __t_32 ← do
        if sj > 0#i32 then
          let __t_31 ← qbe_tv.contains_int schain sj
          Aeneas.Std.Result.ok (!__t_31)
        else
          Aeneas.Std.Result.ok Bool.false
      let __t_34 ← do
        if __t_32 then
          let __t_33 ← qbe_tv.blk_has_phi_leaf vg6 src svid sj
          Aeneas.Std.Result.ok (!__t_33)
        else
          Aeneas.Std.Result.ok Bool.false
      if __t_34 then
        let act5 := 3#i32
        let nxt2 := sj
        Aeneas.Std.Result.ok ((Pion.Res.Ok (act5, nxt2) : (Pion.Res (Aeneas.Std.I32 × Aeneas.Std.I32) qbe_tv.TvFail)), vg6, ts)
      else
        let r_1 ← qbe_tv.src_join_ok vg6 src svid sc schain
        if ((Decidable.decide (sj < 0#i32)) && (Decidable.decide (r_1 > 0#i32))) then
          let act6 := 7#i32
          let nxt3 := r_1
          Aeneas.Std.Result.ok ((Pion.Res.Ok (act6, nxt3) : (Pion.Res (Aeneas.Std.I32 × Aeneas.Std.I32) qbe_tv.TvFail)), vg6, ts)
        else
          Aeneas.Std.Result.ok ((Pion.Res.Err (qbe_tv.TvFail.EffectMismatch sc tc) : (Pion.Res (Aeneas.Std.I32 × Aeneas.Std.I32) qbe_tv.TvFail)), vg6, ts)
    else
      let (__t_38, vg7, ts4) ← qbe_tv.next_jump vg ts src si svid facts tgt ti fs schain tchain sc tc
      Aeneas.Std.Result.ok (__t_38, vg7, ts4)

def walk_one_loop0.body (__t_5 : Aeneas.Std.I32) (entry : (Pion.Array qbe_tv.Fact)) (__i : Aeneas.Std.I32) (ts : qbe_tv.TgtState) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.TgtState) (Aeneas.Std.I32 × qbe_tv.TgtState)) := do
  if __i < __t_5 then
    let fa ← Pion.Array.get entry __i
    let ts1 := { ts with cur_cf := (Pion.Array.push ts.cur_cf fa) }
    let __i1 := (Pion.I32.add __i 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i1, ts1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (__i, ts))

def walk_one_loop0 (__t_5 : Aeneas.Std.I32) (entry : (Pion.Array qbe_tv.Fact)) (__i : Aeneas.Std.I32) (ts : qbe_tv.TgtState) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.TgtState) :=
  Aeneas.Std.loop (fun (__i, ts) => qbe_tv.walk_one_loop0.body __t_5 entry __i ts) (__i, ts)

def walk_one_loop2.body (slen : Aeneas.Std.I32) (src : qbe_tv.Func) (sc : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) (svid : (Pion.Array Aeneas.Std.I32)) (sx : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 Aeneas.Std.I32) := do
  let __t_11 ← do
    if sx < slen then
      let __t_8 ← Pion.Array.get src.blocks sc
      let __t_9 ← Pion.Array.get __t_8.insts sx
      let __t_10 ← qbe_tv.src_inst_is_effect vg svid __t_9 sc sx
      Aeneas.Std.Result.ok (!__t_10)
    else
      Aeneas.Std.Result.ok Bool.false
  if __t_11 then
    let sx1 := (Pion.I32.add sx 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont sx1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done sx)

def walk_one_loop2 (slen : Aeneas.Std.I32) (src : qbe_tv.Func) (sc : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) (svid : (Pion.Array Aeneas.Std.I32)) (sx : Aeneas.Std.I32) :
    Aeneas.Std.Result Aeneas.Std.I32 :=
  Aeneas.Std.loop (fun sx => qbe_tv.walk_one_loop2.body slen src sc vg svid sx) sx

def walk_one_loop3.body (tlen : Aeneas.Std.I32) (tgt : qbe_tv.Func) (tc : Aeneas.Std.I32) (ti : qbe_tv.FnInfo) (tx : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) (ts : qbe_tv.TgtState) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.ValGraph × qbe_tv.TgtState) (Aeneas.Std.I32 × qbe_tv.ValGraph × qbe_tv.TgtState)) := do
  let (__t_19, vg1, ts1) ← do
    if tx < tlen then
      let __t_14 ← Pion.Array.get tgt.blocks tc
      let __t_15 ← Pion.Array.get __t_14.insts tx
      let (__t_18, vg2, ts2) ← qbe_tv.tgt_inst_is_effect vg ts tgt ti __t_15
      Aeneas.Std.Result.ok ((!__t_18), vg2, ts2)
    else
      Aeneas.Std.Result.ok (Bool.false, vg, ts)
  if __t_19 then
    let tx1 := (Pion.I32.add tx 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (tx1, vg1, ts1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (tx, vg1, ts1))

def walk_one_loop3 (tlen : Aeneas.Std.I32) (tgt : qbe_tv.Func) (tc : Aeneas.Std.I32) (ti : qbe_tv.FnInfo) (tx : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) (ts : qbe_tv.TgtState) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph × qbe_tv.TgtState) :=
  Aeneas.Std.loop (fun (tx, vg, ts) => qbe_tv.walk_one_loop3.body tlen tgt tc ti tx vg ts) (tx, vg, ts)

def walk_one_loop1.body (src : qbe_tv.Func) (svid : (Pion.Array Aeneas.Std.I32)) (tgt : qbe_tv.Func) (ti : qbe_tv.FnInfo) (si : qbe_tv.FnInfo) (slive : (Pion.Array Bool)) (facts : (Pion.Array qbe_tv.Fact)) (sb : Aeneas.Std.I32) (tb : Aeneas.Std.I32) (entry : (Pion.Array qbe_tv.Fact)) (fuel : Aeneas.Std.I32) (sc : Aeneas.Std.I32) (sx : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) (tc : Aeneas.Std.I32) (tx : Aeneas.Std.I32) (ts : qbe_tv.TgtState) (schain : (Pion.Array Aeneas.Std.I32)) (tchain : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × Aeneas.Std.I32 × Aeneas.Std.I32 × qbe_tv.ValGraph × Aeneas.Std.I32 × Aeneas.Std.I32 × qbe_tv.TgtState × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32)) (Sum ((Option qbe_tv.TvFail) × qbe_tv.ValGraph × qbe_tv.TgtState) (Aeneas.Std.I32 × Aeneas.Std.I32 × Aeneas.Std.I32 × qbe_tv.ValGraph × Aeneas.Std.I32 × Aeneas.Std.I32 × qbe_tv.TgtState × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32)))) := do
  if fuel > 0#i32 then
    let fuel1 := (Pion.I32.sub fuel 1#i32)
    let __t_6 ← Pion.Array.get src.blocks sc
    let slen ← Pion.Array.length __t_6.insts
    let sx1 ← qbe_tv.walk_one_loop2 slen src sc vg svid sx
    let __t_12 ← Pion.Array.get tgt.blocks tc
    let tlen ← Pion.Array.length __t_12.insts
    let (tx1, vg1, ts1) ← qbe_tv.walk_one_loop3 tlen tgt tc ti tx vg ts
    let fs := (Pion.Array.copy ts1.cur_cf)
    let (__t_22, vg2, ts2) ← qbe_tv.next_step vg1 ts1 src si svid slive facts tgt ti fs schain tchain sc sx1 tc tx1
    match __t_22 with
    | .Ok r =>
      let __t_23 := r
      let (act, nxt) := __t_23
      let ts3 := { ts2 with trace := (Pion.Array.push ts2.trace (Pion.I32.add (Pion.I32.add (Pion.I32.mul act 1000000#i32) (Pion.I32.mul sc 1000#i32)) tc)) }
      if act = 1#i32 then
        let ts4 := { ts3 with cur_steps := (Pion.Array.push ts3.cur_steps qbe_tv.Step.MatchEff) }
        let sx2 := (Pion.I32.add sx1 1#i32)
        let tx2 := (Pion.I32.add tx1 1#i32)
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (fuel1, sc, sx2, vg2, tc, tx2, ts4, schain, tchain))
      else
        if act = 2#i32 then
          let ts5 := { ts3 with cur_steps := (Pion.Array.push ts3.cur_steps qbe_tv.Step.SkipSrcReadOnly) }
          let sx3 := (Pion.I32.add sx1 1#i32)
          Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (fuel1, sc, sx3, vg2, tc, tx1, ts5, schain, tchain))
        else
          if ((act == 3#i32) || (act == 7#i32)) then
            let __t_24 := ts3.cur_steps
            let ts6 := { ts3 with cur_steps := (Pion.Array.push __t_24 (if act = 3#i32 then qbe_tv.Step.SrcJmp else qbe_tv.Step.SrcJoin)) }
            let (__t_26, vg3) ← qbe_tv.chain_enter vg2 src svid facts fs sc nxt (act == 3#i32)
            let ts7 := { ts6 with cur_cf := __t_26 }
            let schain1 := (Pion.Array.push schain nxt)
            let sc1 := nxt
            let sx4 := 0#i32
            let ts8 ← qbe_tv.bm_add ts7 tc nxt
            Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (fuel1, sc1, sx4, vg3, tc, tx1, ts8, schain1, tchain))
          else
            if act = 4#i32 then
              let ts9 := { ts3 with cur_steps := (Pion.Array.push ts3.cur_steps qbe_tv.Step.TgtJmp) }
              let (__t_30, vg4, ts10) ← qbe_tv.absorb_tgt_phis vg2 ts9 tgt ti nxt tc
              match __t_30 with
              | .some e_2 =>
                Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl ((Option.some e_2 : (Option qbe_tv.TvFail)), vg4, ts10)))
              | .none =>
                let tchain1 := (Pion.Array.push tchain nxt)
                let tc1 := nxt
                let tx3 := 0#i32
                Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (fuel1, sc, sx1, vg4, tc1, tx3, ts10, schain, tchain1))
            else
              if act = 6#i32 then
                let ts11 := { ts3 with cur_steps := (Pion.Array.push ts3.cur_steps qbe_tv.Step.BothJmp) }
                let (__t_32, vg5) ← qbe_tv.src_view vg2 src svid fs sc
                let sj ← qbe_tv.view_jmp __t_32
                let (__t_36, vg6, ts12) ← qbe_tv.tgt_view vg5 ts11 tgt ti fs tc
                let tj ← qbe_tv.view_jmp __t_36
                let (__t_40, vg7, ts13) ← qbe_tv.absorb_tgt_phis vg6 ts12 tgt ti tj tc
                match __t_40 with
                | .some e_3 =>
                  Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl ((Option.some e_3 : (Option qbe_tv.TvFail)), vg7, ts13)))
                | .none =>
                  let tchain2 := (Pion.Array.push tchain tj)
                  let tc2 := tj
                  let tx4 := 0#i32
                  let (__t_42, vg8) ← qbe_tv.chain_enter vg7 src svid facts fs sc sj Bool.true
                  let ts14 := { ts13 with cur_cf := __t_42 }
                  let schain2 := (Pion.Array.push schain sj)
                  let sc2 := sj
                  let sx5 := 0#i32
                  let ts15 ← qbe_tv.bm_add ts14 tc2 sc2
                  Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (fuel1, sc2, sx5, vg8, tc2, tx4, ts15, schain2, tchain2))
              else
                let ts16 := { ts3 with pcs := (Pion.Array.push ts3.pcs (qbe_tv.PairCert.mk sb tb (Pion.Array.copy entry) (Pion.Array.copy ts3.cur_steps) ts3.cur_fin)) }
                Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl ((Option.none : (Option qbe_tv.TvFail)), vg2, ts16)))
    | .Err e_1 =>
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl ((Option.some e_1 : (Option qbe_tv.TvFail)), vg2, ts2)))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (fuel, sc, sx, vg, tc, tx, ts, schain, tchain)))

def walk_one_loop1 (src : qbe_tv.Func) (svid : (Pion.Array Aeneas.Std.I32)) (tgt : qbe_tv.Func) (ti : qbe_tv.FnInfo) (si : qbe_tv.FnInfo) (slive : (Pion.Array Bool)) (facts : (Pion.Array qbe_tv.Fact)) (sb : Aeneas.Std.I32) (tb : Aeneas.Std.I32) (entry : (Pion.Array qbe_tv.Fact)) (fuel : Aeneas.Std.I32) (sc : Aeneas.Std.I32) (sx : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) (tc : Aeneas.Std.I32) (tx : Aeneas.Std.I32) (ts : qbe_tv.TgtState) (schain : (Pion.Array Aeneas.Std.I32)) (tchain : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Sum ((Option qbe_tv.TvFail) × qbe_tv.ValGraph × qbe_tv.TgtState) (Aeneas.Std.I32 × Aeneas.Std.I32 × Aeneas.Std.I32 × qbe_tv.ValGraph × Aeneas.Std.I32 × Aeneas.Std.I32 × qbe_tv.TgtState × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32))) :=
  Aeneas.Std.loop (fun (fuel, sc, sx, vg, tc, tx, ts, schain, tchain) => qbe_tv.walk_one_loop1.body src svid tgt ti si slive facts sb tb entry fuel sc sx vg tc tx ts schain tchain) (fuel, sc, sx, vg, tc, tx, ts, schain, tchain)

/-- `fn:qbe_tv::walk_one` -/
def walk_one (vg : qbe_tv.ValGraph) (ts : qbe_tv.TgtState) (src : qbe_tv.Func) (si : qbe_tv.FnInfo) (svid : (Pion.Array Aeneas.Std.I32)) (slive : (Pion.Array Bool)) (facts : (Pion.Array qbe_tv.Fact)) (tgt : qbe_tv.Func) (ti : qbe_tv.FnInfo) (sb : Aeneas.Std.I32) (tb : Aeneas.Std.I32) (entry : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result ((Option qbe_tv.TvFail) × qbe_tv.ValGraph × qbe_tv.TgtState) := do
  let ts1 := { ts with trace := (Pion.Array.push ts.trace (Pion.I32.add (Pion.I32.add 9000000#i32 (Pion.I32.mul sb 1000#i32)) tb)) }
  let (__t_2, vg1, ts2) ← qbe_tv.map_head_phis vg ts1 src si svid tgt sb tb
  match __t_2 with
  | .some e =>
    Aeneas.Std.Result.ok ((Option.some e : (Option qbe_tv.TvFail)), vg1, ts2)
  | .none =>
    let ts3 ← qbe_tv.bm_add ts2 tb sb
    let ts4 := { ts3 with cur_steps := (Pion.Array.ofList [] : (Pion.Array qbe_tv.Step)) }
    let __t_4 ← qbe_tv.facts_of facts sb
    let ts5 := { ts4 with cur_cf := __t_4 }
    let __i := 0#i32
    let __t_5 ← Pion.Array.length entry
    let (__i1, ts6) ← qbe_tv.walk_one_loop0 __t_5 entry __i ts5
    let sc := sb
    let sx := 0#i32
    let tc := tb
    let tx := 0#i32
    let schain := (Pion.Array.ofList [sb] : (Pion.Array Aeneas.Std.I32))
    let tchain := (Pion.Array.ofList [tb] : (Pion.Array Aeneas.Std.I32))
    let fuel := (Pion.I32.add (Pion.I32.mul 2#i32 (Pion.I32.add (Pion.I32.add (Pion.I32.add si.ninst ti.ninst) si.nb) ti.nb)) 16#i32)
    let __s ← qbe_tv.walk_one_loop1 src svid tgt ti si slive facts sb tb entry fuel sc sx vg1 tc tx ts6 schain tchain
    match __s with
    | .inl __r => Aeneas.Std.Result.ok __r
    | .inr (fuel1, sc1, sx1, vg2, tc1, tx1, ts7, schain1, tchain1) =>
      Aeneas.Std.Result.ok ((Option.some (qbe_tv.TvFail.WorkLimit sb) : (Option qbe_tv.TvFail)), vg2, ts7)

def walk_loop0.body (limit : Aeneas.Std.I32) (src : qbe_tv.Func) (si : qbe_tv.FnInfo) (svid : (Pion.Array Aeneas.Std.I32)) (slive : (Pion.Array Bool)) (facts : (Pion.Array qbe_tv.Fact)) (tgt : qbe_tv.Func) (ti : qbe_tv.FnInfo) (ts : qbe_tv.TgtState) (q : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (qbe_tv.TgtState × Aeneas.Std.I32 × qbe_tv.ValGraph) (Sum ((Option qbe_tv.TvFail) × qbe_tv.ValGraph × qbe_tv.TgtState) (qbe_tv.TgtState × Aeneas.Std.I32 × qbe_tv.ValGraph))) := do
  let __t_2 ← Pion.Array.length ts.ps
  if q < __t_2 then
    if q >= limit then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl ((Option.some (qbe_tv.TvFail.WorkLimit q) : (Option qbe_tv.TvFail)), vg, ts)))
    else
      let sb ← Pion.Array.get ts.ps q
      let tb ← Pion.Array.get ts.pt q
      let __t_5 ← Pion.Array.get ts.pe q
      let entry := (Pion.Array.copy __t_5)
      let (__t_8, vg1, ts1) ← qbe_tv.walk_one vg ts src si svid slive facts tgt ti sb tb entry
      match __t_8 with
      | .some e =>
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl ((Option.some e : (Option qbe_tv.TvFail)), vg1, ts1)))
      | .none =>
        let q1 := (Pion.I32.add q 1#i32)
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (ts1, q1, vg1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (ts, q, vg)))

def walk_loop0 (limit : Aeneas.Std.I32) (src : qbe_tv.Func) (si : qbe_tv.FnInfo) (svid : (Pion.Array Aeneas.Std.I32)) (slive : (Pion.Array Bool)) (facts : (Pion.Array qbe_tv.Fact)) (tgt : qbe_tv.Func) (ti : qbe_tv.FnInfo) (ts : qbe_tv.TgtState) (q : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Sum ((Option qbe_tv.TvFail) × qbe_tv.ValGraph × qbe_tv.TgtState) (qbe_tv.TgtState × Aeneas.Std.I32 × qbe_tv.ValGraph)) :=
  Aeneas.Std.loop (fun (ts, q, vg) => qbe_tv.walk_loop0.body limit src si svid slive facts tgt ti ts q vg) (ts, q, vg)

/-- `fn:qbe_tv::walk` -/
def walk (vg : qbe_tv.ValGraph) (ts : qbe_tv.TgtState) (src : qbe_tv.Func) (si : qbe_tv.FnInfo) (svid : (Pion.Array Aeneas.Std.I32)) (slive : (Pion.Array Bool)) (facts : (Pion.Array qbe_tv.Fact)) (tgt : qbe_tv.Func) (ti : qbe_tv.FnInfo) :
    Aeneas.Std.Result ((Option qbe_tv.TvFail) × qbe_tv.ValGraph × qbe_tv.TgtState) := do
  let (__u, ts1) ← qbe_tv.enqueue_pair ts 0#i32 0#i32 (Pion.Array.ofList [] : (Pion.Array qbe_tv.Fact))
  let limit := (Pion.I32.add (Pion.I32.mul (Pion.I32.mul 3#i32 (Pion.I32.add si.nb 1#i32)) (Pion.I32.add ti.nb 1#i32)) 1#i32)
  let q := 0#i32
  let __s ← qbe_tv.walk_loop0 limit src si svid slive facts tgt ti ts1 q vg
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr (ts2, q1, vg1) =>
    Aeneas.Std.Result.ok ((Option.none : (Option qbe_tv.TvFail)), vg1, ts2)

def phi_arm_checks_loop1.body (np : Aeneas.Std.I32) (tgt : qbe_tv.Func) (th : Aeneas.Std.I32) (tp : Aeneas.Std.I32) (ti : qbe_tv.FnInfo) (svid : (Pion.Array Aeneas.Std.I32)) (src : qbe_tv.Func) (sh : Aeneas.Std.I32) (sp : Aeneas.Std.I32) (fs : (Pion.Array qbe_tv.Fact)) (j : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) (ts : qbe_tv.TgtState) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.ValGraph × qbe_tv.TgtState) (Sum ((Option qbe_tv.TvFail) × qbe_tv.ValGraph × qbe_tv.TgtState) (Aeneas.Std.I32 × qbe_tv.ValGraph × qbe_tv.TgtState))) := do
  if j < np then
    let __t_8 ← Pion.Array.get tgt.blocks th
    let __t_9 ← Pion.Array.get __t_8.phis j
    let d := __t_9.dst
    let __t_10 ← Pion.Array.get tgt.blocks th
    let __t_11 ← Pion.Array.get __t_10.phis j
    let c := __t_11.cls
    let ai ← qbe_tv.phi_arm_index tgt th j tp
    if ai < 0#i32 then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl ((Option.some (qbe_tv.TvFail.PhiArmMismatch th d) : (Option qbe_tv.TvFail)), vg, ts)))
    else
      let __t_13 ← Pion.Array.get tgt.blocks th
      let __t_14 ← Pion.Array.get __t_13.phis j
      let __t_15 ← Pion.Array.get __t_14.arms ai
      let (tv, vg1, ts1) ← qbe_tv.t_atom vg ts tgt ti c __t_15.value
      let __t_20 ← do
        if d >= 0#i32 then
          let __t_19 ← Pion.Array.length svid
          Aeneas.Std.Result.ok (Decidable.decide (d < __t_19))
        else
          Aeneas.Std.Result.ok Bool.false
      let k ← do
        if __t_20 then
          let __t_21 ← qbe_tv.find_phi src sh d
          Aeneas.Std.Result.ok __t_21
        else
          Aeneas.Std.Result.ok (-1)#i32
      let sv := (-1)#i32
      let __t_25 ← do
        if k >= 0#i32 then
          let __t_23 ← Pion.Array.get svid d
          let __t_24 ← qbe_tv.vg_is_phi_of vg1 __t_23 sh
          Aeneas.Std.Result.ok __t_24
        else
          Aeneas.Std.Result.ok Bool.false
      let __s : (Sum ((Option qbe_tv.TvFail) × qbe_tv.ValGraph × qbe_tv.TgtState) (Aeneas.Std.I32 × qbe_tv.ValGraph)) ← do
        if __t_25 then
          let si_ ← qbe_tv.phi_arm_index src sh k sp
          if si_ < 0#i32 then
            Aeneas.Std.Result.ok (.inl ((Option.some (qbe_tv.TvFail.PhiArmMismatch th d) : (Option qbe_tv.TvFail)), vg1, ts1))
          else
            let __t_27 ← Pion.Array.get src.blocks sh
            let __t_28 ← Pion.Array.get __t_27.phis k
            let __t_29 ← Pion.Array.get __t_28.arms si_
            let (sv1, vg2) ← qbe_tv.atom_use vg1 svid c __t_29.value
            Aeneas.Std.Result.ok (.inr (sv1, vg2))
        else
          let sv2 ← Pion.Array.get ts1.tvid d
          Aeneas.Std.Result.ok (.inr (sv2, vg1))
      match __s with
      | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
      | .inr (sv3, vg3) =>
        let (__t_34, vg4) ← qbe_tv.eq_under vg3 fs sv3 tv
        if (!__t_34) then
          Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl ((Option.some (qbe_tv.TvFail.PhiArmMismatch th d) : (Option qbe_tv.TvFail)), vg4, ts1)))
        else
          let j1 := (Pion.I32.add j 1#i32)
          Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (j1, vg4, ts1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (j, vg, ts)))

def phi_arm_checks_loop1 (np : Aeneas.Std.I32) (tgt : qbe_tv.Func) (th : Aeneas.Std.I32) (tp : Aeneas.Std.I32) (ti : qbe_tv.FnInfo) (svid : (Pion.Array Aeneas.Std.I32)) (src : qbe_tv.Func) (sh : Aeneas.Std.I32) (sp : Aeneas.Std.I32) (fs : (Pion.Array qbe_tv.Fact)) (j : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) (ts : qbe_tv.TgtState) :
    Aeneas.Std.Result (Sum ((Option qbe_tv.TvFail) × qbe_tv.ValGraph × qbe_tv.TgtState) (Aeneas.Std.I32 × qbe_tv.ValGraph × qbe_tv.TgtState)) :=
  Aeneas.Std.loop (fun (j, vg, ts) => qbe_tv.phi_arm_checks_loop1.body np tgt th tp ti svid src sh sp fs j vg ts) (j, vg, ts)

def phi_arm_checks_loop0.body (ne : Aeneas.Std.I32) (tgt : qbe_tv.Func) (ti : qbe_tv.FnInfo) (svid : (Pion.Array Aeneas.Std.I32)) (src : qbe_tv.Func) (e : Aeneas.Std.I32) (ts : qbe_tv.TgtState) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.TgtState × qbe_tv.ValGraph) (Sum ((Option qbe_tv.TvFail) × qbe_tv.ValGraph × qbe_tv.TgtState) (Aeneas.Std.I32 × qbe_tv.TgtState × qbe_tv.ValGraph))) := do
  if e < ne then
    let sp ← Pion.Array.get ts.e_sp e
    let tp ← Pion.Array.get ts.e_tp e
    let sh ← Pion.Array.get ts.e_sh e
    let th ← Pion.Array.get ts.e_th e
    let __t_5 ← Pion.Array.get ts.e_fs e
    let fs := (Pion.Array.copy __t_5)
    let __t_6 ← Pion.Array.get tgt.blocks th
    let np ← Pion.Array.length __t_6.phis
    let j := 0#i32
    let __s ← qbe_tv.phi_arm_checks_loop1 np tgt th tp ti svid src sh sp fs j vg ts
    match __s with
    | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
    | .inr (j1, vg1, ts1) =>
      let e1 := (Pion.I32.add e 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (e1, ts1, vg1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (e, ts, vg)))

def phi_arm_checks_loop0 (ne : Aeneas.Std.I32) (tgt : qbe_tv.Func) (ti : qbe_tv.FnInfo) (svid : (Pion.Array Aeneas.Std.I32)) (src : qbe_tv.Func) (e : Aeneas.Std.I32) (ts : qbe_tv.TgtState) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Sum ((Option qbe_tv.TvFail) × qbe_tv.ValGraph × qbe_tv.TgtState) (Aeneas.Std.I32 × qbe_tv.TgtState × qbe_tv.ValGraph)) :=
  Aeneas.Std.loop (fun (e, ts, vg) => qbe_tv.phi_arm_checks_loop0.body ne tgt ti svid src e ts vg) (e, ts, vg)

/-- `fn:qbe_tv::phi_arm_checks` -/
def phi_arm_checks (vg : qbe_tv.ValGraph) (ts : qbe_tv.TgtState) (src : qbe_tv.Func) (svid : (Pion.Array Aeneas.Std.I32)) (facts : (Pion.Array qbe_tv.Fact)) (tgt : qbe_tv.Func) (ti : qbe_tv.FnInfo) :
    Aeneas.Std.Result ((Option qbe_tv.TvFail) × qbe_tv.ValGraph × qbe_tv.TgtState) := do
  let ne ← Pion.Array.length ts.e_sp
  let e := 0#i32
  let __s ← qbe_tv.phi_arm_checks_loop0 ne tgt ti svid src e ts vg
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr (e1, ts1, vg1) =>
    Aeneas.Std.Result.ok ((Option.none : (Option qbe_tv.TvFail)), vg1, ts1)

def sel_hints_loop0.body (si : qbe_tv.FnInfo) (ti : qbe_tv.FnInfo) (src : qbe_tv.Func) (tgt : qbe_tv.Func) (t : Aeneas.Std.I32) (gen : (Pion.Array Bool)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Bool)) (Aeneas.Std.I32 × (Pion.Array Bool))) := do
  if t < si.nt then
    let __t ← Pion.Array.get si.def_kind t
    let gen1 ← do
      if __t = 1#i32 then
        let __t_2 ← do
          if t >= ti.nt then
            Aeneas.Std.Result.ok Bool.true
          else
            let __t_1 ← Pion.Array.get ti.def_kind t
            Aeneas.Std.Result.ok (__t_1 != 1#i32)
        if __t_2 then
          let __t_3 := t
          let gen2 ← Pion.Array.set gen __t_3 Bool.true
          Aeneas.Std.Result.ok gen2
        else
          let __t_5 ← Pion.Array.get si.def_blk t
          let __t_6 ← Pion.Array.get src.blocks __t_5
          let __t_7 ← Pion.Array.get si.def_idx t
          let __t_8 ← Pion.Array.get __t_6.phis __t_7
          let sn ← Pion.Array.length __t_8.arms
          let __t_10 ← Pion.Array.get ti.def_blk t
          let __t_11 ← Pion.Array.get tgt.blocks __t_10
          let __t_12 ← Pion.Array.get ti.def_idx t
          let __t_13 ← Pion.Array.get __t_11.phis __t_12
          let tn ← Pion.Array.length __t_13.arms
          if sn ≠ tn then
            let __t_15 := t
            let gen3 ← Pion.Array.set gen __t_15 Bool.true
            Aeneas.Std.Result.ok gen3
          else
            Aeneas.Std.Result.ok gen
      else
        Aeneas.Std.Result.ok gen
    let t1 := (Pion.I32.add t 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (t1, gen1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (t, gen))

def sel_hints_loop0 (si : qbe_tv.FnInfo) (ti : qbe_tv.FnInfo) (src : qbe_tv.Func) (tgt : qbe_tv.Func) (t : Aeneas.Std.I32) (gen : (Pion.Array Bool)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Bool)) :=
  Aeneas.Std.loop (fun (t, gen) => qbe_tv.sel_hints_loop0.body si ti src tgt t gen) (t, gen)

/-- `fn:qbe_tv::sel_hints` -/
def sel_hints (src : qbe_tv.Func) (si : qbe_tv.FnInfo) (tgt : qbe_tv.Func) (ti : qbe_tv.FnInfo) :
    Aeneas.Std.Result (Pion.Array Bool) := do
  let gen := (Pion.Array.make si.nt Bool.false : (Pion.Array Bool))
  let t := 0#i32
  let (t1, gen1) ← qbe_tv.sel_hints_loop0 si ti src tgt t gen
  Aeneas.Std.Result.ok gen1

/-- `fn:qbe_tv::walk_attempt` -/
def walk_attempt (vg : qbe_tv.ValGraph) (ts : qbe_tv.TgtState) (src : qbe_tv.Func) (si : qbe_tv.FnInfo) (svid : (Pion.Array Aeneas.Std.I32)) (slive : (Pion.Array Bool)) (facts : (Pion.Array qbe_tv.Fact)) (tgt : qbe_tv.Func) (ti : qbe_tv.FnInfo) (tavail : (Pion.Array Bool)) :
    Aeneas.Std.Result ((Option qbe_tv.TvFail) × qbe_tv.ValGraph × qbe_tv.TgtState) := do
  let (__t_2, vg1, ts1) ← qbe_tv.walk vg ts src si svid slive facts tgt ti
  match __t_2 with
  | .some e =>
    Aeneas.Std.Result.ok ((Option.some e : (Option qbe_tv.TvFail)), vg1, ts1)
  | .none =>
    let (__t_5, vg2, ts2) ← qbe_tv.phi_arm_checks vg1 ts1 src svid facts tgt ti
    match __t_5 with
    | .some e_1 =>
      Aeneas.Std.Result.ok ((Option.some e_1 : (Option qbe_tv.TvFail)), vg2, ts2)
    | .none =>
      let ct ← qbe_tv.check_avail vg2 tgt ti tavail ts2.tvid ts2.bm_t ts2.bm_s
      if ct ≠ 0#i32 then
        Aeneas.Std.Result.ok ((Option.some (qbe_tv.TvFail.TgtAvail (Pion.I32.sub ct 1#i32)) : (Option qbe_tv.TvFail)), vg2, ts2)
      else
        Aeneas.Std.Result.ok ((Option.none : (Option qbe_tv.TvFail)), vg2, ts2)

/-- `fn:qbe_tv::build_cert_diag` -/
def build_cert_diag (src : qbe_tv.Func) (tgt : qbe_tv.Func) :
    Aeneas.Std.Result qbe_tv.CertResult := do
  let ws ← qbe_tv.wf_code src
  if ws ≠ 0#i32 then
    Aeneas.Std.Result.ok (qbe_tv.CertResult.CertFail (qbe_tv.TvFail.BadSrc ws))
  else
    let wt ← qbe_tv.wf_code tgt
    if wt ≠ 0#i32 then
      Aeneas.Std.Result.ok (qbe_tv.CertResult.CertFail (qbe_tv.TvFail.BadTgt wt))
    else
      let si ← qbe_tv.build_info src
      let ti ← qbe_tv.build_info tgt
      let vg ← qbe_tv.vg_new
      let gen ← qbe_tv.sel_hints src si tgt ti
      let (svid0, vg1) ← qbe_tv.src_vids vg src si (Pion.Array.ofList [] : (Pion.Array qbe_tv.Fact)) gen
      let (facts0, vg2) ← qbe_tv.compute_facts vg1 src si svid0
      let (svid, vg3) ← qbe_tv.src_vids vg2 src si facts0 gen
      let savail ← qbe_tv.compute_avail src si
      let ids ← qbe_tv.iota si.nb
      let ca ← qbe_tv.check_avail vg3 src si savail svid ids ids
      if ca ≠ 0#i32 then
        Aeneas.Std.Result.ok (qbe_tv.CertResult.CertFail (qbe_tv.TvFail.SrcAvail (Pion.I32.sub ca 1#i32)))
      else
        let slive ← qbe_tv.src_live src si
        let (facts, vg4) ← qbe_tv.compute_facts vg3 src si svid
        let (cf, vg5) ← qbe_tv.check_facts vg4 src si svid facts
        if cf ≠ 0#i32 then
          Aeneas.Std.Result.ok (qbe_tv.CertResult.CertFail (qbe_tv.TvFail.SrcFacts (Pion.I32.sub cf 1#i32)))
        else
          let tavail ← qbe_tv.compute_avail tgt ti
          let ts ← qbe_tv.tgt_state_new ti.nt si.nb ti.nb
          let (__t_24, vg6, ts1) ← qbe_tv.walk_attempt vg5 ts src si svid slive facts tgt ti tavail
          let __s : (Sum qbe_tv.CertResult (qbe_tv.TgtState × qbe_tv.ValGraph)) ← do
            match __t_24 with
            | .some e =>
              let ts2 ← qbe_tv.tgt_state_new ti.nt si.nb ti.nb
              let ts3 := { ts2 with phi_facts := Bool.true }
              let (__t_28, vg7, ts4) ← qbe_tv.walk_attempt vg6 ts3 src si svid slive facts tgt ti tavail
              match __t_28 with
              | .some e2 =>
                let __u := e
                Aeneas.Std.Result.ok (.inl (qbe_tv.CertResult.CertFail e2))
              | .none =>
                Aeneas.Std.Result.ok (.inr (ts4, vg7))
            | .none =>
              Aeneas.Std.Result.ok (.inr (ts1, vg6))
          match __s with
          | .inl __r => Aeneas.Std.Result.ok __r
          | .inr (ts5, vg8) =>
            let bm_t ← qbe_tv.bm_sorted ts5 0#i32
            let bm_s ← qbe_tv.bm_sorted ts5 1#i32
            let tvid := (Pion.Array.copy ts5.tvid)
            Aeneas.Std.Result.ok (qbe_tv.CertResult.CertOk (qbe_tv.Cert.mk vg8 svid tvid savail tavail facts ts5.pcs bm_t bm_s))

/-- `fn:qbe_tv::build_cert` -/
def build_cert (src : qbe_tv.Func) (tgt : qbe_tv.Func) :
    Aeneas.Std.Result (Option qbe_tv.Cert) := do
  let __t ← qbe_tv.build_cert_diag src tgt
  match __t with
  | .CertOk c =>
    Aeneas.Std.Result.ok (Option.some c : (Option qbe_tv.Cert))
  | .CertFail _ =>
    Aeneas.Std.Result.ok (Option.none : (Option qbe_tv.Cert))

def check_vg_dag_loop0.body (n : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) (i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Bool Aeneas.Std.I32)) := do
  if i < n then
    let __t_1 ← Pion.Array.get vg.nodes i
    let __s : (Sum Bool Unit) ← do
      match __t_1 with
      | .SUn _ _ a =>
        if ((Decidable.decide (a < 0#i32)) || (Decidable.decide (a >= i))) then
          Aeneas.Std.Result.ok (.inl Bool.false)
        else
          Aeneas.Std.Result.ok (.inr ())
      | .SBin _ _ a_1 b =>
        if ((((Decidable.decide (a_1 < 0#i32)) || (Decidable.decide (a_1 >= i))) || (Decidable.decide (b < 0#i32))) || (Decidable.decide (b >= i))) then
          Aeneas.Std.Result.ok (.inl Bool.false)
        else
          Aeneas.Std.Result.ok (.inr ())
      | _ =>
        Aeneas.Std.Result.ok (.inr ())
    match __s with
    | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
    | .inr () =>
      let i1 := (Pion.I32.add i 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont i1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr i))

def check_vg_dag_loop0 (n : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) (i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Bool Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun i => qbe_tv.check_vg_dag_loop0.body n vg i) i

/-- `fn:qbe_tv::check_vg_dag` -/
def check_vg_dag (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result Bool := do
  let n ← Pion.Array.length vg.nodes
  let i := 0#i32
  let __s ← qbe_tv.check_vg_dag_loop0 n vg i
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr i1 =>
    Aeneas.Std.Result.ok Bool.true

def vids_ok_loop0.body (__t_1 : Aeneas.Std.I32) (vids : (Pion.Array Aeneas.Std.I32)) (vg : qbe_tv.ValGraph) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Bool Aeneas.Std.I32)) := do
  if __i < __t_1 then
    let v ← Pion.Array.get vids __i
    let __t_3 ← do
      if v ≠ (-1)#i32 then
        let __t_2 ← qbe_tv.vg_valid vg v
        Aeneas.Std.Result.ok (!__t_2)
      else
        Aeneas.Std.Result.ok Bool.false
    if __t_3 then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl Bool.false))
    else
      let __i1 := (Pion.I32.add __i 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont __i1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr __i))

def vids_ok_loop0 (__t_1 : Aeneas.Std.I32) (vids : (Pion.Array Aeneas.Std.I32)) (vg : qbe_tv.ValGraph) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Bool Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun __i => qbe_tv.vids_ok_loop0.body __t_1 vids vg __i) __i

/-- `fn:qbe_tv::vids_ok` -/
def vids_ok (vg : qbe_tv.ValGraph) (vids : (Pion.Array Aeneas.Std.I32)) (n : Aeneas.Std.I32) :
    Aeneas.Std.Result Bool := do
  let __t ← Pion.Array.length vids
  if __t ≠ n then
    Aeneas.Std.Result.ok Bool.false
  else
    let __i := 0#i32
    let __t_1 ← Pion.Array.length vids
    let __s ← qbe_tv.vids_ok_loop0 __t_1 vids vg __i
    match __s with
    | .inl __r => Aeneas.Std.Result.ok __r
    | .inr __i1 =>
      Aeneas.Std.Result.ok Bool.true

def src_phi_def_ok_loop0.body (k : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (c : qbe_tv.Cls) (svid : (Pion.Array Aeneas.Std.I32)) (v : Aeneas.Std.I32) (k1 : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.ValGraph) (Sum (Bool × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph))) := do
  if k1 < k then
    let __t_12 ← Pion.Array.get f.blocks b
    let __t_13 ← Pion.Array.get __t_12.phis k1
    let d1 := __t_13.dst
    let __t_14 ← Pion.Array.get f.blocks b
    let __t_15 ← Pion.Array.get __t_14.phis k1
    let __t_17 ← do
      if (__t_15.cls == c) then
        let __t_16 ← Pion.Array.get svid d1
        Aeneas.Std.Result.ok (__t_16 == v)
      else
        Aeneas.Std.Result.ok Bool.false
    let (__t_20, vg1) ← do
      if __t_17 then
        let (__t_19, vg2) ← qbe_tv.phis_same_args vg f svid b k1 k
        Aeneas.Std.Result.ok (__t_19, vg2)
      else
        Aeneas.Std.Result.ok (Bool.false, vg)
    if __t_20 then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (Bool.true, vg1)))
    else
      let k11 := (Pion.I32.add k1 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (k11, vg1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (k1, vg)))

def src_phi_def_ok_loop0 (k : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (c : qbe_tv.Cls) (svid : (Pion.Array Aeneas.Std.I32)) (v : Aeneas.Std.I32) (k1 : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Sum (Bool × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph)) :=
  Aeneas.Std.loop (fun (k1, vg) => qbe_tv.src_phi_def_ok_loop0.body k f b c svid v k1 vg) (k1, vg)

/-- `fn:qbe_tv::src_phi_def_ok` -/
def src_phi_def_ok (vg : qbe_tv.ValGraph) (f : qbe_tv.Func) (info : qbe_tv.FnInfo) (svid : (Pion.Array Aeneas.Std.I32)) (facts : (Pion.Array qbe_tv.Fact)) (b : Aeneas.Std.I32) (k : Aeneas.Std.I32) :
    Aeneas.Std.Result (Bool × qbe_tv.ValGraph) := do
  let __t ← Pion.Array.get f.blocks b
  let __t_1 ← Pion.Array.get __t.phis k
  let d := __t_1.dst
  let __t_2 ← Pion.Array.get f.blocks b
  let __t_3 ← Pion.Array.get __t_2.phis k
  let c := __t_3.cls
  let v ← Pion.Array.get svid d
  let __t_5 ← qbe_tv.vg_valid vg v
  if (!__t_5) then
    Aeneas.Std.Result.ok (Bool.false, vg)
  else
    let __t_6 ← Pion.Array.get vg.nodes v
    let __t_7 ← qbe_tv.sym_node_eq __t_6 (qbe_tv.SymNode.SPhi c b k)
    if __t_7 then
      Aeneas.Std.Result.ok (Bool.true, vg)
    else
      let (__t_9, vg1) ← qbe_tv.phi_fold vg f info svid facts b k
      if __t_9 = v then
        Aeneas.Std.Result.ok (Bool.true, vg1)
      else
        let (__t_11, vg2) ← qbe_tv.phi_select vg1 f svid b k
        if __t_11 = v then
          Aeneas.Std.Result.ok (Bool.true, vg2)
        else
          let k1 := 0#i32
          let __s ← qbe_tv.src_phi_def_ok_loop0 k f b c svid v k1 vg2
          match __s with
          | .inl __r => Aeneas.Std.Result.ok __r
          | .inr (k11, vg3) =>
            Aeneas.Std.Result.ok (Bool.false, vg3)

def check_src_defs_loop1.body (np : Aeneas.Std.I32) (f : qbe_tv.Func) (info : qbe_tv.FnInfo) (svid : (Pion.Array Aeneas.Std.I32)) (facts : (Pion.Array qbe_tv.Fact)) (b : Aeneas.Std.I32) (k : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.ValGraph) (Sum (Bool × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph))) := do
  if k < np then
    let (__t_3, vg1) ← qbe_tv.src_phi_def_ok vg f info svid facts b k
    if (!__t_3) then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (Bool.false, vg1)))
    else
      let k1 := (Pion.I32.add k 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (k1, vg1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (k, vg)))

def check_src_defs_loop1 (np : Aeneas.Std.I32) (f : qbe_tv.Func) (info : qbe_tv.FnInfo) (svid : (Pion.Array Aeneas.Std.I32)) (facts : (Pion.Array qbe_tv.Fact)) (b : Aeneas.Std.I32) (k : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Sum (Bool × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph)) :=
  Aeneas.Std.loop (fun (k, vg) => qbe_tv.check_src_defs_loop1.body np f info svid facts b k vg) (k, vg)

def check_src_defs_loop2.body (ni : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (svid : (Pion.Array Aeneas.Std.I32)) (i : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.ValGraph) (Sum (Bool × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph))) := do
  if i < ni then
    let __t_6 ← Pion.Array.get f.blocks b
    let __t_7 ← Pion.Array.get __t_6.insts i
    let d ← qbe_tv.inst_dst __t_7
    let __s : (Sum (Bool × qbe_tv.ValGraph) qbe_tv.ValGraph) ← do
      if d >= 0#i32 then
        let v ← Pion.Array.get svid d
        let (__t_15, vg1) ← do
          if v < 0#i32 then
            Aeneas.Std.Result.ok (Bool.true, vg)
          else
            let __t_10 := v
            let __t_11 ← Pion.Array.get f.blocks b
            let __t_12 ← Pion.Array.get __t_11.insts i
            let (__t_14, vg2) ← qbe_tv.eval_inst vg svid __t_12 b i Bool.true
            Aeneas.Std.Result.ok ((__t_10 != __t_14), vg2)
        if __t_15 then
          Aeneas.Std.Result.ok (.inl (Bool.false, vg1))
        else
          Aeneas.Std.Result.ok (.inr vg1)
      else
        Aeneas.Std.Result.ok (.inr vg)
    match __s with
    | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
    | .inr vg3 =>
      let i1 := (Pion.I32.add i 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (i1, vg3))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (i, vg)))

def check_src_defs_loop2 (ni : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (svid : (Pion.Array Aeneas.Std.I32)) (i : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Sum (Bool × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph)) :=
  Aeneas.Std.loop (fun (i, vg) => qbe_tv.check_src_defs_loop2.body ni f b svid i vg) (i, vg)

def check_src_defs_loop0.body (info : qbe_tv.FnInfo) (f : qbe_tv.Func) (svid : (Pion.Array Aeneas.Std.I32)) (facts : (Pion.Array qbe_tv.Fact)) (b : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.ValGraph) (Sum (Bool × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph))) := do
  if b < info.nb then
    let __t ← Pion.Array.get f.blocks b
    let np ← Pion.Array.length __t.phis
    let k := 0#i32
    let __s ← qbe_tv.check_src_defs_loop1 np f info svid facts b k vg
    match __s with
    | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
    | .inr (k1, vg1) =>
      let __t_4 ← Pion.Array.get f.blocks b
      let ni ← Pion.Array.length __t_4.insts
      let i := 0#i32
      let __s1 ← qbe_tv.check_src_defs_loop2 ni f b svid i vg1
      match __s1 with
      | .inl __r1 => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r1))
      | .inr (i1, vg2) =>
        let b1 := (Pion.I32.add b 1#i32)
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (b1, vg2))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (b, vg)))

def check_src_defs_loop0 (info : qbe_tv.FnInfo) (f : qbe_tv.Func) (svid : (Pion.Array Aeneas.Std.I32)) (facts : (Pion.Array qbe_tv.Fact)) (b : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Sum (Bool × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph)) :=
  Aeneas.Std.loop (fun (b, vg) => qbe_tv.check_src_defs_loop0.body info f svid facts b vg) (b, vg)

/-- `fn:qbe_tv::check_src_defs` -/
def check_src_defs (vg : qbe_tv.ValGraph) (f : qbe_tv.Func) (info : qbe_tv.FnInfo) (svid : (Pion.Array Aeneas.Std.I32)) (facts : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Bool × qbe_tv.ValGraph) := do
  let b := 0#i32
  let __s ← qbe_tv.check_src_defs_loop0 info f svid facts b vg
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr (b1, vg1) =>
    Aeneas.Std.Result.ok (Bool.true, vg1)

/-- `fn:qbe_tv::tgt_effect_c` -/
def tgt_effect_c (vg : qbe_tv.ValGraph) (tvid : (Pion.Array Aeneas.Std.I32)) (inst : qbe_tv.Inst) :
    Aeneas.Std.Result (Bool × qbe_tv.ValGraph) := do
  match inst with
  | .Par _ _ _ =>
    Aeneas.Std.Result.ok (Bool.false, vg)
  | .Un _ _ _ _ =>
    Aeneas.Std.Result.ok (Bool.false, vg)
  | .Sel _ _ _ _ _ =>
    Aeneas.Std.Result.ok (Bool.false, vg)
  | .Bin _ c op a b =>
    let __t_1 ← qbe_tv.is_trapping_binop op
    if (!__t_1) then
      Aeneas.Std.Result.ok (Bool.false, vg)
    else
      let __t_2 ← qbe_tv.binop_arg_cls op c 0#i32
      let (av, vg1) ← qbe_tv.atom_use vg tvid __t_2 a
      let __t_5 ← qbe_tv.binop_arg_cls op c 1#i32
      let (bv, vg2) ← qbe_tv.atom_use vg1 tvid __t_5 b
      let __t_8 ← qbe_tv.bin_safe vg2 c op av bv
      Aeneas.Std.Result.ok ((!__t_8), vg2)
  | _ =>
    Aeneas.Std.Result.ok (Bool.true, vg)

def check_tgt_defs_loop1.body (ni : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (tvid : (Pion.Array Aeneas.Std.I32)) (i : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.ValGraph) (Sum (Bool × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph))) := do
  if i < ni then
    let __t_2 ← Pion.Array.get f.blocks b
    let __t_3 ← Pion.Array.get __t_2.insts i
    let d ← qbe_tv.inst_dst __t_3
    let __t_6 ← do
      if d >= 0#i32 then
        let __t_5 ← Pion.Array.get tvid d
        Aeneas.Std.Result.ok (Decidable.decide (__t_5 >= 0#i32))
      else
        Aeneas.Std.Result.ok Bool.false
    let (__t_11, vg1) ← do
      if __t_6 then
        let __t_7 ← Pion.Array.get f.blocks b
        let __t_8 ← Pion.Array.get __t_7.insts i
        let (__t_10, vg2) ← qbe_tv.tgt_effect_c vg tvid __t_8
        Aeneas.Std.Result.ok ((!__t_10), vg2)
      else
        Aeneas.Std.Result.ok (Bool.false, vg)
    let __s : (Sum (Bool × qbe_tv.ValGraph) qbe_tv.ValGraph) ← do
      if __t_11 then
        let __t_12 ← Pion.Array.get tvid d
        let __t_13 := __t_12
        let __t_14 ← Pion.Array.get f.blocks b
        let __t_15 ← Pion.Array.get __t_14.insts i
        let (__t_17, vg3) ← qbe_tv.eval_inst vg1 tvid __t_15 b i Bool.false
        if __t_13 ≠ __t_17 then
          Aeneas.Std.Result.ok (.inl (Bool.false, vg3))
        else
          Aeneas.Std.Result.ok (.inr vg3)
      else
        Aeneas.Std.Result.ok (.inr vg1)
    match __s with
    | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
    | .inr vg4 =>
      let i1 := (Pion.I32.add i 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (i1, vg4))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (i, vg)))

def check_tgt_defs_loop1 (ni : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (tvid : (Pion.Array Aeneas.Std.I32)) (i : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Sum (Bool × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph)) :=
  Aeneas.Std.loop (fun (i, vg) => qbe_tv.check_tgt_defs_loop1.body ni f b tvid i vg) (i, vg)

def check_tgt_defs_loop0.body (info : qbe_tv.FnInfo) (f : qbe_tv.Func) (tvid : (Pion.Array Aeneas.Std.I32)) (b : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.ValGraph) (Sum (Bool × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph))) := do
  if b < info.nb then
    let __t ← Pion.Array.get f.blocks b
    let ni ← Pion.Array.length __t.insts
    let i := 0#i32
    let __s ← qbe_tv.check_tgt_defs_loop1 ni f b tvid i vg
    match __s with
    | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
    | .inr (i1, vg1) =>
      let b1 := (Pion.I32.add b 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (b1, vg1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (b, vg)))

def check_tgt_defs_loop0 (info : qbe_tv.FnInfo) (f : qbe_tv.Func) (tvid : (Pion.Array Aeneas.Std.I32)) (b : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Sum (Bool × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph)) :=
  Aeneas.Std.loop (fun (b, vg) => qbe_tv.check_tgt_defs_loop0.body info f tvid b vg) (b, vg)

/-- `fn:qbe_tv::check_tgt_defs` -/
def check_tgt_defs (vg : qbe_tv.ValGraph) (f : qbe_tv.Func) (info : qbe_tv.FnInfo) (tvid : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Bool × qbe_tv.ValGraph) := do
  let b := 0#i32
  let __s ← qbe_tv.check_tgt_defs_loop0 info f tvid b vg
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr (b1, vg1) =>
    Aeneas.Std.Result.ok (Bool.true, vg1)

def bm_has_loop0.body (cert : qbe_tv.Cert) (tb : Aeneas.Std.I32) (lo : Aeneas.Std.I32) (hi : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × Aeneas.Std.I32) (Aeneas.Std.I32 × Aeneas.Std.I32)) := do
  if lo < hi then
    let __t_1 ← Pion.I32.div (Pion.I32.sub hi lo) 2#i32
    let mid := (Pion.I32.add lo __t_1)
    let __t_2 ← Pion.Array.get cert.bm_t mid
    if __t_2 < tb then
      let lo1 := (Pion.I32.add mid 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (lo1, hi))
    else
      let hi1 := mid
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (lo, hi1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (lo, hi))

def bm_has_loop0 (cert : qbe_tv.Cert) (tb : Aeneas.Std.I32) (lo : Aeneas.Std.I32) (hi : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun (lo, hi) => qbe_tv.bm_has_loop0.body cert tb lo hi) (lo, hi)

def bm_has_loop1.body (n : Aeneas.Std.I32) (cert : qbe_tv.Cert) (tb : Aeneas.Std.I32) (sb : Aeneas.Std.I32) (j : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Bool Aeneas.Std.I32)) := do
  let __t_4 ← do
    if ((Decidable.decide (j >= 0#i32)) && (Decidable.decide (j < n))) then
      let __t_3 ← Pion.Array.length cert.bm_s
      Aeneas.Std.Result.ok (Decidable.decide (j < __t_3))
    else
      Aeneas.Std.Result.ok Bool.false
  let __t_6 ← do
    if __t_4 then
      let __t_5 ← Pion.Array.get cert.bm_t j
      Aeneas.Std.Result.ok (__t_5 == tb)
    else
      Aeneas.Std.Result.ok Bool.false
  if __t_6 then
    let __t_7 ← Pion.Array.get cert.bm_s j
    if __t_7 = sb then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl Bool.true))
    else
      let j1 := (Pion.I32.add j 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont j1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr j))

def bm_has_loop1 (n : Aeneas.Std.I32) (cert : qbe_tv.Cert) (tb : Aeneas.Std.I32) (sb : Aeneas.Std.I32) (j : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Bool Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun j => qbe_tv.bm_has_loop1.body n cert tb sb j) j

/-- `fn:qbe_tv::bm_has` -/
def bm_has (cert : qbe_tv.Cert) (tb : Aeneas.Std.I32) (sb : Aeneas.Std.I32) :
    Aeneas.Std.Result Bool := do
  let n ← Pion.Array.length cert.bm_t
  let lo := 0#i32
  let hi := n
  let (lo1, hi1) ← qbe_tv.bm_has_loop0 cert tb lo hi
  let j := lo1
  let __s ← qbe_tv.bm_has_loop1 n cert tb sb j
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr j1 =>
    Aeneas.Std.Result.ok Bool.false

def skip_src_pure_loop0.body (n : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) (svid : (Pion.Array Aeneas.Std.I32)) (x : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 Aeneas.Std.I32) := do
  let __t_5 ← do
    if x < n then
      let __t_2 ← Pion.Array.get f.blocks b
      let __t_3 ← Pion.Array.get __t_2.insts x
      let __t_4 ← qbe_tv.src_inst_is_effect vg svid __t_3 b x
      Aeneas.Std.Result.ok (!__t_4)
    else
      Aeneas.Std.Result.ok Bool.false
  if __t_5 then
    let x1 := (Pion.I32.add x 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont x1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done x)

def skip_src_pure_loop0 (n : Aeneas.Std.I32) (f : qbe_tv.Func) (b : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) (svid : (Pion.Array Aeneas.Std.I32)) (x : Aeneas.Std.I32) :
    Aeneas.Std.Result Aeneas.Std.I32 :=
  Aeneas.Std.loop (fun x => qbe_tv.skip_src_pure_loop0.body n f b vg svid x) x

/-- `fn:qbe_tv::skip_src_pure` -/
def skip_src_pure (vg : qbe_tv.ValGraph) (f : qbe_tv.Func) (svid : (Pion.Array Aeneas.Std.I32)) (b : Aeneas.Std.I32) (x0 : Aeneas.Std.I32) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  let __t ← Pion.Array.get f.blocks b
  let n ← Pion.Array.length __t.insts
  let x := x0
  let x1 ← qbe_tv.skip_src_pure_loop0 n f b vg svid x
  Aeneas.Std.Result.ok x1

/-- `fn:qbe_tv::tgt_pure_c` -/
def tgt_pure_c (vg : qbe_tv.ValGraph) (f : qbe_tv.Func) (tvid : (Pion.Array Aeneas.Std.I32)) (b : Aeneas.Std.I32) (i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Bool × qbe_tv.ValGraph) := do
  let __t ← Pion.Array.get f.blocks b
  let __t_1 ← Pion.Array.get __t.insts i
  let (__t_3, vg1) ← qbe_tv.tgt_effect_c vg tvid __t_1
  if __t_3 then
    Aeneas.Std.Result.ok (Bool.false, vg1)
  else
    let __t_4 ← Pion.Array.get f.blocks b
    let __t_5 ← Pion.Array.get __t_4.insts i
    match __t_5 with
    | .Bin d _ op _ _ =>
      let __t_7 ← qbe_tv.is_trapping_binop op
      let __t_9 ← do
        if (__t_7 && (Decidable.decide (d >= 0#i32))) then
          let __t_8 ← Pion.Array.length tvid
          Aeneas.Std.Result.ok (Decidable.decide (d < __t_8))
        else
          Aeneas.Std.Result.ok Bool.false
      let __t_11 ← do
        if __t_9 then
          let __t_10 ← Pion.Array.get tvid d
          Aeneas.Std.Result.ok (Decidable.decide (__t_10 >= 0#i32))
        else
          Aeneas.Std.Result.ok Bool.false
      if __t_11 then
        let __t_12 ← Pion.Array.get tvid d
        let __t_13 := __t_12
        let __t_14 ← Pion.Array.get f.blocks b
        let __t_15 ← Pion.Array.get __t_14.insts i
        let (__t_17, vg2) ← qbe_tv.eval_inst vg1 tvid __t_15 b i Bool.false
        Aeneas.Std.Result.ok ((__t_13 == __t_17), vg2)
      else
        Aeneas.Std.Result.ok (Bool.true, vg1)
    | _ =>
      Aeneas.Std.Result.ok (Bool.true, vg1)

def skip_tgt_pure_loop0.body (n : Aeneas.Std.I32) (f : qbe_tv.Func) (tvid : (Pion.Array Aeneas.Std.I32)) (b : Aeneas.Std.I32) (x : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph)) := do
  let (__t_4, vg1) ← do
    if x < n then
      let (__t_3, vg2) ← qbe_tv.tgt_pure_c vg f tvid b x
      Aeneas.Std.Result.ok (__t_3, vg2)
    else
      Aeneas.Std.Result.ok (Bool.false, vg)
  if __t_4 then
    let x1 := (Pion.I32.add x 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (x1, vg1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (x, vg1))

def skip_tgt_pure_loop0 (n : Aeneas.Std.I32) (f : qbe_tv.Func) (tvid : (Pion.Array Aeneas.Std.I32)) (b : Aeneas.Std.I32) (x : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph) :=
  Aeneas.Std.loop (fun (x, vg) => qbe_tv.skip_tgt_pure_loop0.body n f tvid b x vg) (x, vg)

/-- `fn:qbe_tv::skip_tgt_pure` -/
def skip_tgt_pure (vg : qbe_tv.ValGraph) (f : qbe_tv.Func) (tvid : (Pion.Array Aeneas.Std.I32)) (b : Aeneas.Std.I32) (x0 : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph) := do
  let __t ← Pion.Array.get f.blocks b
  let n ← Pion.Array.length __t.insts
  let x := x0
  let (x1, vg1) ← qbe_tv.skip_tgt_pure_loop0 n f tvid b x vg
  Aeneas.Std.Result.ok (x1, vg1)

/-- `fn:qbe_tv::tgt_view_c` -/
def tgt_view_c (vg : qbe_tv.ValGraph) (f : qbe_tv.Func) (tvid : (Pion.Array Aeneas.Std.I32)) (fs : (Pion.Array qbe_tv.Fact)) (b : Aeneas.Std.I32) :
    Aeneas.Std.Result (qbe_tv.TView × qbe_tv.ValGraph) := do
  let __t ← Pion.Array.get f.blocks b
  let __t_1 := __t.term
  match __t_1 with
  | .Jmp s =>
    Aeneas.Std.Result.ok ((qbe_tv.TView.VJmp s), vg)
  | .Jnz c s1 s2 =>
    if s1 = s2 then
      Aeneas.Std.Result.ok ((qbe_tv.TView.VJmp s1), vg)
    else
      let (cv0, vg1) ← qbe_tv.atom_use vg tvid qbe_tv.Cls.W c
      let (cv, vg2) ← qbe_tv.apply_facts vg1 fs cv0
      let __t_7 ← qbe_tv.vg_const vg2 cv
      match __t_7 with
      | .some x =>
        Aeneas.Std.Result.ok ((qbe_tv.TView.VJmp (if x ≠ 0#u64 then s1 else s2)), vg2)
      | .none =>
        let __t_8 ← qbe_tv.fact_in fs cv Bool.false
        if __t_8 then
          Aeneas.Std.Result.ok ((qbe_tv.TView.VJmp s1), vg2)
        else
          Aeneas.Std.Result.ok ((qbe_tv.TView.VJnz cv s1 s2), vg2)
  | .Ret h c_1 a =>
    if h then
      let (v0, vg3) ← qbe_tv.atom_use vg tvid c_1 a
      let __t_11 := h
      let __t_12 := c_1
      let (__t_14, vg4) ← qbe_tv.apply_facts vg3 fs v0
      Aeneas.Std.Result.ok ((qbe_tv.TView.VRet __t_11 __t_12 __t_14), vg4)
    else
      Aeneas.Std.Result.ok ((qbe_tv.TView.VRet h c_1 (-1)#i32), vg)
  | .Hlt =>
    Aeneas.Std.Result.ok (qbe_tv.TView.VHlt, vg)

/-- `fn:qbe_tv::obs_eq_c` -/
def obs_eq_c (vg : qbe_tv.ValGraph) (svid : (Pion.Array Aeneas.Std.I32)) (tvid : (Pion.Array Aeneas.Std.I32)) (fs : (Pion.Array qbe_tv.Fact)) (cls : qbe_tv.Cls) (sa : qbe_tv.Atom) (ta : qbe_tv.Atom) :
    Aeneas.Std.Result (Bool × qbe_tv.ValGraph) := do
  let (sv, vg1) ← qbe_tv.atom_use vg svid cls sa
  let (tv, vg2) ← qbe_tv.atom_use vg1 tvid cls ta
  let (__t_5, vg3) ← qbe_tv.eq_under vg2 fs sv tv
  Aeneas.Std.Result.ok (__t_5, vg3)

/-- `fn:qbe_tv::same_result` -/
def same_result (svid : (Pion.Array Aeneas.Std.I32)) (tvid : (Pion.Array Aeneas.Std.I32)) (sd : Aeneas.Std.I32) (td : Aeneas.Std.I32) :
    Aeneas.Std.Result Bool := do
  let __t_1 ← do
    if sd >= 0#i32 then
      let __t ← Pion.Array.length svid
      Aeneas.Std.Result.ok (Decidable.decide (sd < __t))
    else
      Aeneas.Std.Result.ok Bool.false
  let __t_3 ← do
    if (__t_1 && (Decidable.decide (td >= 0#i32))) then
      let __t_2 ← Pion.Array.length tvid
      Aeneas.Std.Result.ok (Decidable.decide (td < __t_2))
    else
      Aeneas.Std.Result.ok Bool.false
  let __t_5 ← do
    if __t_3 then
      let __t_4 ← Pion.Array.get svid sd
      Aeneas.Std.Result.ok (Decidable.decide (__t_4 >= 0#i32))
    else
      Aeneas.Std.Result.ok Bool.false
  if __t_5 then
    let __t_6 ← Pion.Array.get tvid td
    let __t_7 ← Pion.Array.get svid sd
    Aeneas.Std.Result.ok (__t_6 == __t_7)
  else
    Aeneas.Std.Result.ok Bool.false

def match_effect_c_loop0.body (n : Aeneas.Std.I32) (sargs : (Pion.Array qbe_tv.CallArg)) (targs : (Pion.Array qbe_tv.CallArg)) (svid : (Pion.Array Aeneas.Std.I32)) (tvid : (Pion.Array Aeneas.Std.I32)) (fs : (Pion.Array qbe_tv.Fact)) (j : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.ValGraph) (Sum (Bool × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph))) := do
  if j < n then
    let __t_28 ← Pion.Array.get sargs j
    let __t_29 ← Pion.Array.get targs j
    let (__t_35, vg1) ← do
      if (__t_28.cls != __t_29.cls) then
        Aeneas.Std.Result.ok (Bool.true, vg)
      else
        let __t_30 ← Pion.Array.get sargs j
        let __t_31 ← Pion.Array.get sargs j
        let __t_32 ← Pion.Array.get targs j
        let (__t_34, vg2) ← qbe_tv.obs_eq_c vg svid tvid fs __t_30.cls __t_31.arg __t_32.arg
        Aeneas.Std.Result.ok ((!__t_34), vg2)
    if __t_35 then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (Bool.false, vg1)))
    else
      let j1 := (Pion.I32.add j 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (j1, vg1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (j, vg)))

def match_effect_c_loop0 (n : Aeneas.Std.I32) (sargs : (Pion.Array qbe_tv.CallArg)) (targs : (Pion.Array qbe_tv.CallArg)) (svid : (Pion.Array Aeneas.Std.I32)) (tvid : (Pion.Array Aeneas.Std.I32)) (fs : (Pion.Array qbe_tv.Fact)) (j : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Sum (Bool × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph)) :=
  Aeneas.Std.loop (fun (j, vg) => qbe_tv.match_effect_c_loop0.body n sargs targs svid tvid fs j vg) (j, vg)

/-- `fn:qbe_tv::match_effect_c` -/
def match_effect_c (vg : qbe_tv.ValGraph) (svid : (Pion.Array Aeneas.Std.I32)) (tvid : (Pion.Array Aeneas.Std.I32)) (fs : (Pion.Array qbe_tv.Fact)) (sinst : qbe_tv.Inst) (tinst : qbe_tv.Inst) :
    Aeneas.Std.Result (Bool × qbe_tv.ValGraph) := do
  match sinst with
  | .Load sd sc sw ssg sa =>
    match tinst with
    | .Load td tc tw tsg ta =>
      let (__t_4, vg1) ← do
        if (((sc == tc) && (sw == tw)) && (ssg == tsg)) then
          let (__t_3, vg2) ← qbe_tv.obs_eq_c vg svid tvid fs qbe_tv.Cls.L sa ta
          Aeneas.Std.Result.ok (__t_3, vg2)
        else
          Aeneas.Std.Result.ok (Bool.false, vg)
      if __t_4 then
        let __t_5 ← qbe_tv.same_result svid tvid sd td
        Aeneas.Std.Result.ok (__t_5, vg1)
      else
        Aeneas.Std.Result.ok (Bool.false, vg1)
    | _ =>
      Aeneas.Std.Result.ok (Bool.false, vg)
  | .Store sw_1 sv sa_1 =>
    match tinst with
    | .Store tw_1 tv ta_1 =>
      let (__t_10, vg3) ← do
        if (sw_1 != tw_1) then
          Aeneas.Std.Result.ok (Bool.true, vg)
        else
          let (__t_9, vg4) ← qbe_tv.obs_eq_c vg svid tvid fs qbe_tv.Cls.L sa_1 ta_1
          Aeneas.Std.Result.ok ((!__t_9), vg4)
      if __t_10 then
        Aeneas.Std.Result.ok (Bool.false, vg3)
      else
        let c ← qbe_tv.store_cls sw_1
        let (sv0, vg5) ← qbe_tv.atom_use vg3 svid c sv
        let (s1, vg6) ← qbe_tv.store_view vg5 sw_1 sv0
        let (tv0, vg7) ← qbe_tv.atom_use vg6 tvid c tv
        let (t1, vg8) ← qbe_tv.store_view vg7 sw_1 tv0
        let (__t_21, vg9) ← qbe_tv.eq_under vg8 fs s1 t1
        Aeneas.Std.Result.ok (__t_21, vg9)
    | _ =>
      Aeneas.Std.Result.ok (Bool.false, vg)
  | .Call sd_1 sc_1 sh scal sargs =>
    match tinst with
    | .Call td_1 tc_1 th tcal targs =>
      let (__t_25, vg10) ← do
        if ((sh != th) || (sh && (sc_1 != tc_1))) then
          Aeneas.Std.Result.ok (Bool.true, vg)
        else
          let (__t_24, vg11) ← qbe_tv.obs_eq_c vg svid tvid fs qbe_tv.Cls.L scal tcal
          Aeneas.Std.Result.ok ((!__t_24), vg11)
      if __t_25 then
        Aeneas.Std.Result.ok (Bool.false, vg10)
      else
        let n ← Pion.Array.length sargs
        let __t_27 ← Pion.Array.length targs
        if n ≠ __t_27 then
          Aeneas.Std.Result.ok (Bool.false, vg10)
        else
          let j := 0#i32
          let __s ← qbe_tv.match_effect_c_loop0 n sargs targs svid tvid fs j vg10
          match __s with
          | .inl __r => Aeneas.Std.Result.ok __r
          | .inr (j1, vg12) =>
            if (!sh) then
              Aeneas.Std.Result.ok (Bool.true, vg12)
            else
              let __t_36 ← qbe_tv.same_result svid tvid sd_1 td_1
              Aeneas.Std.Result.ok (__t_36, vg12)
    | _ =>
      Aeneas.Std.Result.ok (Bool.false, vg)
  | .Alloc sd_2 sal ssz =>
    match tinst with
    | .Alloc td_2 tal tsz =>
      if ((sal == tal) && (ssz == tsz)) then
        let __t_39 ← qbe_tv.same_result svid tvid sd_2 td_2
        Aeneas.Std.Result.ok (__t_39, vg)
      else
        Aeneas.Std.Result.ok (Bool.false, vg)
    | _ =>
      Aeneas.Std.Result.ok (Bool.false, vg)
  | .Bin sd_3 sc_2 sop sa_2 sb =>
    match tinst with
    | .Bin td_3 tc_2 top ta_2 tb =>
      let (__t_45, vg13) ← do
        if ((sc_2 == tc_2) && (sop == top)) then
          let __t_42 ← qbe_tv.binop_arg_cls sop sc_2 0#i32
          let (__t_44, vg14) ← qbe_tv.obs_eq_c vg svid tvid fs __t_42 sa_2 ta_2
          Aeneas.Std.Result.ok (__t_44, vg14)
        else
          Aeneas.Std.Result.ok (Bool.false, vg)
      let (__t_49, vg15) ← do
        if __t_45 then
          let __t_46 ← qbe_tv.binop_arg_cls sop sc_2 1#i32
          let (__t_48, vg16) ← qbe_tv.obs_eq_c vg13 svid tvid fs __t_46 sb tb
          Aeneas.Std.Result.ok (__t_48, vg16)
        else
          Aeneas.Std.Result.ok (Bool.false, vg13)
      if __t_49 then
        let __t_50 ← qbe_tv.same_result svid tvid sd_3 td_3
        Aeneas.Std.Result.ok (__t_50, vg15)
      else
        Aeneas.Std.Result.ok (Bool.false, vg15)
    | _ =>
      Aeneas.Std.Result.ok (Bool.false, vg)
  | _ =>
    Aeneas.Std.Result.ok (Bool.false, vg)

/-- `fn:qbe_tv::src_skippable` -/
def src_skippable (inst : qbe_tv.Inst) :
    Aeneas.Std.Result Bool := do
  match inst with
  | .Load _ _ _ _ _ =>
    Aeneas.Std.Result.ok Bool.true
  | .Bin _ _ op _ _ =>
    let __t_1 ← qbe_tv.is_trapping_binop op
    Aeneas.Std.Result.ok __t_1
  | _ =>
    Aeneas.Std.Result.ok Bool.false

def head_ok_loop0.body (np : Aeneas.Std.I32) (tgt : qbe_tv.Func) (tb : Aeneas.Std.I32) (tvid : (Pion.Array Aeneas.Std.I32)) (vg : qbe_tv.ValGraph) (svid : (Pion.Array Aeneas.Std.I32)) (src : qbe_tv.Func) (sb : Aeneas.Std.I32) (j : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum (Bool × qbe_tv.ValGraph) Aeneas.Std.I32)) := do
  if j < np then
    let __t_2 ← Pion.Array.get tgt.blocks tb
    let __t_3 ← Pion.Array.get __t_2.phis j
    let d := __t_3.dst
    let __t_4 ← Pion.Array.get tgt.blocks tb
    let __t_5 ← Pion.Array.get __t_4.phis j
    let c := __t_5.cls
    let v ← Pion.Array.get tvid d
    let __t_7 ← qbe_tv.vg_valid vg v
    if (!__t_7) then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (Bool.false, vg)))
    else
      let __t_8 ← Pion.Array.length svid
      let k ← do
        if d < __t_8 then
          let __t_9 ← qbe_tv.find_phi src sb d
          Aeneas.Std.Result.ok __t_9
        else
          Aeneas.Std.Result.ok (-1)#i32
      let __t_13 ← do
        if k >= 0#i32 then
          let __t_11 ← Pion.Array.get svid d
          let __t_12 ← qbe_tv.vg_is_phi_of vg __t_11 sb
          Aeneas.Std.Result.ok __t_12
        else
          Aeneas.Std.Result.ok Bool.false
      let __s : (Sum (Bool × qbe_tv.ValGraph) Unit) ← do
        if __t_13 then
          let __t_14 ← Pion.Array.get src.blocks sb
          let __t_15 ← Pion.Array.get __t_14.phis k
          let __t_17 ← do
            if (__t_15.cls != c) then
              Aeneas.Std.Result.ok Bool.true
            else
              let __t_16 ← Pion.Array.get svid d
              Aeneas.Std.Result.ok (v != __t_16)
          if __t_17 then
            Aeneas.Std.Result.ok (.inl (Bool.false, vg))
          else
            Aeneas.Std.Result.ok (.inr ())
        else
          let __t_18 ← qbe_tv.vid_mentions_blk vg v sb
          if __t_18 then
            Aeneas.Std.Result.ok (.inl (Bool.false, vg))
          else
            let __t_19 ← Pion.Array.get vg.nodes v
            match __t_19 with
            | .SPhi _ _ _ =>
              Aeneas.Std.Result.ok (.inl (Bool.false, vg))
            | _ =>
              Aeneas.Std.Result.ok (.inr ())
      match __s with
      | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
      | .inr () =>
        let j1 := (Pion.I32.add j 1#i32)
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont j1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr j))

def head_ok_loop0 (np : Aeneas.Std.I32) (tgt : qbe_tv.Func) (tb : Aeneas.Std.I32) (tvid : (Pion.Array Aeneas.Std.I32)) (vg : qbe_tv.ValGraph) (svid : (Pion.Array Aeneas.Std.I32)) (src : qbe_tv.Func) (sb : Aeneas.Std.I32) (j : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum (Bool × qbe_tv.ValGraph) Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun j => qbe_tv.head_ok_loop0.body np tgt tb tvid vg svid src sb j) j

/-- `fn:qbe_tv::head_ok` -/
def head_ok (vg : qbe_tv.ValGraph) (src : qbe_tv.Func) (svid : (Pion.Array Aeneas.Std.I32)) (tgt : qbe_tv.Func) (tvid : (Pion.Array Aeneas.Std.I32)) (sb : Aeneas.Std.I32) (tb : Aeneas.Std.I32) :
    Aeneas.Std.Result (Bool × qbe_tv.ValGraph) := do
  let __t ← Pion.Array.get tgt.blocks tb
  let np ← Pion.Array.length __t.phis
  let j := 0#i32
  let __s ← qbe_tv.head_ok_loop0 np tgt tb tvid vg svid src sb j
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr j1 =>
    Aeneas.Std.Result.ok (Bool.true, vg)

def absorb_ok_loop0.body (np : Aeneas.Std.I32) (tgt : qbe_tv.Func) (m : Aeneas.Std.I32) (pred : Aeneas.Std.I32) (tvid : (Pion.Array Aeneas.Std.I32)) (j : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.ValGraph) (Sum (Bool × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph))) := do
  if j < np then
    let __t_2 ← Pion.Array.get tgt.blocks m
    let __t_3 ← Pion.Array.get __t_2.phis j
    let d := __t_3.dst
    let __t_4 ← Pion.Array.get tgt.blocks m
    let __t_5 ← Pion.Array.get __t_4.phis j
    let c := __t_5.cls
    let ai ← qbe_tv.phi_arm_index tgt m j pred
    if ai < 0#i32 then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (Bool.false, vg)))
    else
      let __t_7 ← Pion.Array.get tgt.blocks m
      let __t_8 ← Pion.Array.get __t_7.phis j
      let __t_9 ← Pion.Array.get __t_8.arms ai
      let a := __t_9.value
      let __t_10 ← qbe_tv.is_phi_of_blk tgt m a
      if __t_10 then
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (Bool.false, vg)))
      else
        let (v, vg1) ← qbe_tv.atom_use vg tvid c a
        let __t_14 ← do
          if v < 0#i32 then
            Aeneas.Std.Result.ok Bool.true
          else
            let __t_13 ← Pion.Array.get tvid d
            Aeneas.Std.Result.ok (__t_13 != v)
        if __t_14 then
          Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (Bool.false, vg1)))
        else
          let j1 := (Pion.I32.add j 1#i32)
          Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (j1, vg1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (j, vg)))

def absorb_ok_loop0 (np : Aeneas.Std.I32) (tgt : qbe_tv.Func) (m : Aeneas.Std.I32) (pred : Aeneas.Std.I32) (tvid : (Pion.Array Aeneas.Std.I32)) (j : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Sum (Bool × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph)) :=
  Aeneas.Std.loop (fun (j, vg) => qbe_tv.absorb_ok_loop0.body np tgt m pred tvid j vg) (j, vg)

/-- `fn:qbe_tv::absorb_ok` -/
def absorb_ok (vg : qbe_tv.ValGraph) (tgt : qbe_tv.Func) (tvid : (Pion.Array Aeneas.Std.I32)) (m : Aeneas.Std.I32) (pred : Aeneas.Std.I32) :
    Aeneas.Std.Result (Bool × qbe_tv.ValGraph) := do
  let __t ← Pion.Array.get tgt.blocks m
  let np ← Pion.Array.length __t.phis
  let j := 0#i32
  let __s ← qbe_tv.absorb_ok_loop0 np tgt m pred tvid j vg
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr (j1, vg1) =>
    Aeneas.Std.Result.ok (Bool.true, vg1)

def src_enter_scope_ok_loop0.body (__t_2 : Aeneas.Std.I32) (__t_1 : (Pion.Array qbe_tv.Phi)) (tvid : (Pion.Array Aeneas.Std.I32)) (vg : qbe_tv.ValGraph) (sj : Aeneas.Std.I32) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow Aeneas.Std.I32 (Sum Bool Aeneas.Std.I32)) := do
  if __i < __t_2 then
    let phi ← Pion.Array.get __t_1 __i
    let __t_3 ← Pion.Array.get tvid phi.dst
    let __t_4 ← qbe_tv.vid_mentions_blk vg __t_3 sj
    if __t_4 then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl Bool.false))
    else
      let __i1 := (Pion.I32.add __i 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont __i1)
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr __i))

def src_enter_scope_ok_loop0 (__t_2 : Aeneas.Std.I32) (__t_1 : (Pion.Array qbe_tv.Phi)) (tvid : (Pion.Array Aeneas.Std.I32)) (vg : qbe_tv.ValGraph) (sj : Aeneas.Std.I32) (__i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum Bool Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun __i => qbe_tv.src_enter_scope_ok_loop0.body __t_2 __t_1 tvid vg sj __i) __i

/-- `fn:qbe_tv::src_enter_scope_ok` -/
def src_enter_scope_ok (vg : qbe_tv.ValGraph) (tgt : qbe_tv.Func) (tvid : (Pion.Array Aeneas.Std.I32)) (tc : Aeneas.Std.I32) (sj : Aeneas.Std.I32) :
    Aeneas.Std.Result Bool := do
  let __t ← Pion.Array.get tgt.blocks tc
  let __t_1 := __t.phis
  let __i := 0#i32
  let __t_2 ← Pion.Array.length __t_1
  let __s ← qbe_tv.src_enter_scope_ok_loop0 __t_2 __t_1 tvid vg sj __i
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr __i1 =>
    Aeneas.Std.Result.ok Bool.true

def edge_ok_loop0.body (np : Aeneas.Std.I32) (tgt : qbe_tv.Func) (th : Aeneas.Std.I32) (tp : Aeneas.Std.I32) (tvid : (Pion.Array Aeneas.Std.I32)) (svid : (Pion.Array Aeneas.Std.I32)) (src : qbe_tv.Func) (sh : Aeneas.Std.I32) (sp : Aeneas.Std.I32) (fs : (Pion.Array qbe_tv.Fact)) (j : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.ValGraph) (Sum (Bool × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph))) := do
  if j < np then
    let __t_2 ← Pion.Array.get tgt.blocks th
    let __t_3 ← Pion.Array.get __t_2.phis j
    let d := __t_3.dst
    let __t_4 ← Pion.Array.get tgt.blocks th
    let __t_5 ← Pion.Array.get __t_4.phis j
    let c := __t_5.cls
    let ai ← qbe_tv.phi_arm_index tgt th j tp
    if ai < 0#i32 then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (Bool.false, vg)))
    else
      let __t_7 ← Pion.Array.get tgt.blocks th
      let __t_8 ← Pion.Array.get __t_7.phis j
      let __t_9 ← Pion.Array.get __t_8.arms ai
      let (tv, vg1) ← qbe_tv.atom_use vg tvid c __t_9.value
      let __t_12 ← Pion.Array.length svid
      let k ← do
        if d < __t_12 then
          let __t_13 ← qbe_tv.find_phi src sh d
          Aeneas.Std.Result.ok __t_13
        else
          Aeneas.Std.Result.ok (-1)#i32
      let sv ← Pion.Array.get tvid d
      let __t_18 ← do
        if k >= 0#i32 then
          let __t_16 ← Pion.Array.get svid d
          let __t_17 ← qbe_tv.vg_is_phi_of vg1 __t_16 sh
          Aeneas.Std.Result.ok __t_17
        else
          Aeneas.Std.Result.ok Bool.false
      let __s : (Sum (Bool × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph)) ← do
        if __t_18 then
          let sa ← qbe_tv.phi_arm_index src sh k sp
          if sa < 0#i32 then
            Aeneas.Std.Result.ok (.inl (Bool.false, vg1))
          else
            let __t_20 ← Pion.Array.get src.blocks sh
            let __t_21 ← Pion.Array.get __t_20.phis k
            let __t_22 ← Pion.Array.get __t_21.arms sa
            let (sv1, vg2) ← qbe_tv.atom_use vg1 svid c __t_22.value
            Aeneas.Std.Result.ok (.inr (sv1, vg2))
        else
          Aeneas.Std.Result.ok (.inr (sv, vg1))
      match __s with
      | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
      | .inr (sv2, vg3) =>
        let (__t_26, vg4) ← qbe_tv.eq_under vg3 fs sv2 tv
        if (!__t_26) then
          Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (Bool.false, vg4)))
        else
          let j1 := (Pion.I32.add j 1#i32)
          Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (j1, vg4))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (j, vg)))

def edge_ok_loop0 (np : Aeneas.Std.I32) (tgt : qbe_tv.Func) (th : Aeneas.Std.I32) (tp : Aeneas.Std.I32) (tvid : (Pion.Array Aeneas.Std.I32)) (svid : (Pion.Array Aeneas.Std.I32)) (src : qbe_tv.Func) (sh : Aeneas.Std.I32) (sp : Aeneas.Std.I32) (fs : (Pion.Array qbe_tv.Fact)) (j : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Sum (Bool × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph)) :=
  Aeneas.Std.loop (fun (j, vg) => qbe_tv.edge_ok_loop0.body np tgt th tp tvid svid src sh sp fs j vg) (j, vg)

/-- `fn:qbe_tv::edge_ok` -/
def edge_ok (vg : qbe_tv.ValGraph) (src : qbe_tv.Func) (svid : (Pion.Array Aeneas.Std.I32)) (fs : (Pion.Array qbe_tv.Fact)) (tgt : qbe_tv.Func) (tvid : (Pion.Array Aeneas.Std.I32)) (sp : Aeneas.Std.I32) (tp : Aeneas.Std.I32) (sh : Aeneas.Std.I32) (th : Aeneas.Std.I32) :
    Aeneas.Std.Result (Bool × qbe_tv.ValGraph) := do
  let __t ← Pion.Array.get tgt.blocks th
  let np ← Pion.Array.length __t.phis
  let j := 0#i32
  let __s ← qbe_tv.edge_ok_loop0 np tgt th tp tvid svid src sh sp fs j vg
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr (j1, vg1) =>
    Aeneas.Std.Result.ok (Bool.true, vg1)

/-- `fn:qbe_tv::next_ok` -/
def next_ok (vg : qbe_tv.ValGraph) (src : qbe_tv.Func) (svid : (Pion.Array Aeneas.Std.I32)) (tgt : qbe_tv.Func) (cert : qbe_tv.Cert) (cf : (Pion.Array qbe_tv.Fact)) (tcv : Aeneas.Std.I32) (tz : Bool) (i : Aeneas.Std.I32) (sp : Aeneas.Std.I32) (tp : Aeneas.Std.I32) (sh : Aeneas.Std.I32) (th : Aeneas.Std.I32) :
    Aeneas.Std.Result (Bool × qbe_tv.ValGraph) := do
  let __t_1 ← do
    if i < 0#i32 then
      Aeneas.Std.Result.ok Bool.true
    else
      let __t ← Pion.Array.length cert.pairs
      Aeneas.Std.Result.ok (Decidable.decide (i >= __t))
  let __t_3 ← do
    if __t_1 then
      Aeneas.Std.Result.ok Bool.true
    else
      let __t_2 ← Pion.Array.get cert.pairs i
      Aeneas.Std.Result.ok (__t_2.sb != sh)
  let __t_5 ← do
    if __t_3 then
      Aeneas.Std.Result.ok Bool.true
    else
      let __t_4 ← Pion.Array.get cert.pairs i
      Aeneas.Std.Result.ok (__t_4.tb != th)
  if __t_5 then
    Aeneas.Std.Result.ok (Bool.false, vg)
  else
    let (es, vg1) ← qbe_tv.edge_cf_set vg src svid cf sp sh tcv tz
    let __t_8 ← Pion.Array.get cert.pairs i
    let (__t_10, vg2) ← qbe_tv.entry_ok vg1 src svid es __t_8.entry sp sh
    if __t_10 then
      let (__t_12, vg3) ← qbe_tv.edge_ok vg2 src svid es tgt cert.tvid sp tp sh th
      Aeneas.Std.Result.ok (__t_12, vg3)
    else
      Aeneas.Std.Result.ok (Bool.false, vg2)

/-- `fn:qbe_tv::cmp_zero` -/
def cmp_zero (vg : qbe_tv.ValGraph) (c : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph) := do
  let (z, vg1) ← qbe_tv.vg_konst vg qbe_tv.Cls.W 0#u64
  let (__t_3, vg2) ← qbe_tv.vg_canon_bin vg1 qbe_tv.Cls.W (qbe_tv.BinOp.CEq qbe_tv.Cls.W) c z
  Aeneas.Std.Result.ok (__t_3, vg2)

/-- `fn:qbe_tv::check_end` -/
def check_end (vg : qbe_tv.ValGraph) (src : qbe_tv.Func) (tgt : qbe_tv.Func) (cert : qbe_tv.Cert) (fs : (Pion.Array qbe_tv.Fact)) (sc : Aeneas.Std.I32) (tc : Aeneas.Std.I32) (fin : qbe_tv.EndCert) :
    Aeneas.Std.Result (Bool × qbe_tv.ValGraph) := do
  let (sv, vg1) ← qbe_tv.src_view vg src cert.svid fs sc
  let (tv, vg2) ← qbe_tv.tgt_view_c vg1 tgt cert.tvid fs tc
  match fin with
  | .EndRet =>
    match sv with
    | .VRet sh scls svv =>
      match tv with
      | .VRet th tcls tvv =>
        if sh = th then
          if (!sh) then
            Aeneas.Std.Result.ok (Bool.true, vg2)
          else
            if (scls == tcls) then
              let (__t_8, vg3) ← qbe_tv.eq_under vg2 fs svv tvv
              Aeneas.Std.Result.ok (__t_8, vg3)
            else
              Aeneas.Std.Result.ok (Bool.false, vg2)
        else
          Aeneas.Std.Result.ok (Bool.false, vg2)
      | _ =>
        Aeneas.Std.Result.ok (Bool.false, vg2)
    | _ =>
      Aeneas.Std.Result.ok (Bool.false, vg2)
  | .EndHlt =>
    match sv with
    | .VHlt =>
      match tv with
      | .VHlt =>
        Aeneas.Std.Result.ok (Bool.true, vg2)
      | _ =>
        Aeneas.Std.Result.ok (Bool.false, vg2)
    | _ =>
      Aeneas.Std.Result.ok (Bool.false, vg2)
  | .EndJmp i =>
    match sv with
    | .VJmp sj =>
      match tv with
      | .VJmp tj =>
        let (__t_17, vg4) ← qbe_tv.next_ok vg2 src cert.svid tgt cert fs (-1)#i32 Bool.false i sc tc sj tj
        Aeneas.Std.Result.ok (__t_17, vg4)
      | _ =>
        Aeneas.Std.Result.ok (Bool.false, vg2)
    | _ =>
      Aeneas.Std.Result.ok (Bool.false, vg2)
  | .EndJnz sw i1 i2 =>
    match sv with
    | .VJnz cs s1 s2 =>
      match tv with
      | .VJnz ct t1 t2 =>
        if (!sw) then
          let (__t_21, vg5) ← qbe_tv.eq_under vg2 fs cs ct
          let (__t_24, vg6) ← do
            if __t_21 then
              let (__t_23, vg7) ← qbe_tv.next_ok vg5 src cert.svid tgt cert fs ct Bool.false i1 sc tc s1 t1
              Aeneas.Std.Result.ok (__t_23, vg7)
            else
              Aeneas.Std.Result.ok (Bool.false, vg5)
          if __t_24 then
            let (__t_26, vg8) ← qbe_tv.next_ok vg6 src cert.svid tgt cert fs ct Bool.true i2 sc tc s2 t2
            Aeneas.Std.Result.ok (__t_26, vg8)
          else
            Aeneas.Std.Result.ok (Bool.false, vg6)
        else
          let (ns, vg9) ← qbe_tv.cmp_zero vg2 cs
          let (nt, vg10) ← qbe_tv.cmp_zero vg9 ct
          let (__t_33, vg11) ← qbe_tv.eq_under vg10 fs ns ct
          let (__t_36, vg12) ← do
            if __t_33 then
              Aeneas.Std.Result.ok (Bool.true, vg11)
            else
              let (__t_35, vg13) ← qbe_tv.eq_under vg11 fs cs nt
              Aeneas.Std.Result.ok (__t_35, vg13)
          let (__t_39, vg14) ← do
            if __t_36 then
              let (__t_38, vg15) ← qbe_tv.next_ok vg12 src cert.svid tgt cert fs ct Bool.true i1 sc tc s1 t2
              Aeneas.Std.Result.ok (__t_38, vg15)
            else
              Aeneas.Std.Result.ok (Bool.false, vg12)
          if __t_39 then
            let (__t_41, vg16) ← qbe_tv.next_ok vg14 src cert.svid tgt cert fs ct Bool.false i2 sc tc s2 t1
            Aeneas.Std.Result.ok (__t_41, vg16)
          else
            Aeneas.Std.Result.ok (Bool.false, vg14)
      | _ =>
        Aeneas.Std.Result.ok (Bool.false, vg2)
    | _ =>
      Aeneas.Std.Result.ok (Bool.false, vg2)
  | .EndSrcBranch i1_1 i2_1 =>
    match sv with
    | .VJnz _ s1_1 s2_1 =>
      match tv with
      | .VJmp tj_1 =>
        let (__t_47, vg17) ← qbe_tv.next_ok vg2 src cert.svid tgt cert fs (-1)#i32 Bool.false i1_1 sc tc s1_1 tj_1
        if __t_47 then
          let (__t_49, vg18) ← qbe_tv.next_ok vg17 src cert.svid tgt cert fs (-1)#i32 Bool.false i2_1 sc tc s2_1 tj_1
          Aeneas.Std.Result.ok (__t_49, vg18)
        else
          Aeneas.Std.Result.ok (Bool.false, vg17)
      | _ =>
        Aeneas.Std.Result.ok (Bool.false, vg2)
    | _ =>
      Aeneas.Std.Result.ok (Bool.false, vg2)
  | .EndTgtBranch i1_2 i2_2 =>
    match sv with
    | .VJmp sj_1 =>
      match tv with
      | .VJnz ct_1 t1_1 t2_1 =>
        let (__t_54, vg19) ← qbe_tv.next_ok vg2 src cert.svid tgt cert fs ct_1 Bool.false i1_2 sc tc sj_1 t1_1
        if __t_54 then
          let (__t_56, vg20) ← qbe_tv.next_ok vg19 src cert.svid tgt cert fs ct_1 Bool.true i2_2 sc tc sj_1 t2_1
          Aeneas.Std.Result.ok (__t_56, vg20)
        else
          Aeneas.Std.Result.ok (Bool.false, vg19)
      | _ =>
        Aeneas.Std.Result.ok (Bool.false, vg2)
    | _ =>
      Aeneas.Std.Result.ok (Bool.false, vg2)

def replay_pair_loop0.body (__t_6 : Aeneas.Std.I32) (__t_5 : (Pion.Array qbe_tv.Fact)) (__i : Aeneas.Std.I32) (cf : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact)) (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact))) := do
  if __i < __t_6 then
    let fa ← Pion.Array.get __t_5 __i
    let cf1 := (Pion.Array.push cf fa)
    let __i1 := (Pion.I32.add __i 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i1, cf1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (__i, cf))

def replay_pair_loop0 (__t_6 : Aeneas.Std.I32) (__t_5 : (Pion.Array qbe_tv.Fact)) (__i : Aeneas.Std.I32) (cf : (Pion.Array qbe_tv.Fact)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact)) :=
  Aeneas.Std.loop (fun (__i, cf) => qbe_tv.replay_pair_loop0.body __t_6 __t_5 __i cf) (__i, cf)

def replay_pair_loop1.body (__t_8 : Aeneas.Std.I32) (__t_7 : (Pion.Array qbe_tv.Step)) (src : qbe_tv.Func) (cert : qbe_tv.Cert) (tgt : qbe_tv.Func) (ti : qbe_tv.FnInfo) (si : qbe_tv.FnInfo) (__i_1 : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) (sc : Aeneas.Std.I32) (sx : Aeneas.Std.I32) (tc : Aeneas.Std.I32) (tx : Aeneas.Std.I32) (cf : (Pion.Array qbe_tv.Fact)) (tchain : (Pion.Array Aeneas.Std.I32)) (schain : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.ValGraph × Aeneas.Std.I32 × Aeneas.Std.I32 × Aeneas.Std.I32 × Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact) × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32)) (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph × Aeneas.Std.I32 × Aeneas.Std.I32 × Aeneas.Std.I32 × Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact) × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32)))) := do
  if __i_1 < __t_8 then
    let st ← Pion.Array.get __t_7 __i_1
    let sx1 ← qbe_tv.skip_src_pure vg src cert.svid sc sx
    let (tx1, vg1) ← qbe_tv.skip_tgt_pure vg tgt cert.tvid tc tx
    let __t_12 ← Pion.Array.get src.blocks sc
    let __t_13 ← Pion.Array.length __t_12.insts
    let s_has := (Decidable.decide (sx1 < __t_13))
    let __t_14 ← Pion.Array.get tgt.blocks tc
    let __t_15 ← Pion.Array.length __t_14.insts
    let t_has := (Decidable.decide (tx1 < __t_15))
    let fs := (Pion.Array.copy cf)
    let edge := Bool.true
    let sj := (-1)#i32
    let tj := (-1)#i32
    let __s : (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph) (qbe_tv.ValGraph × Aeneas.Std.I32 × Aeneas.Std.I32 × Aeneas.Std.I32 × Bool × Aeneas.Std.I32)) ← do
      match st with
      | .MatchEff =>
        let (__t_22, vg2) ← do
          if ((!s_has) || (!t_has)) then
            Aeneas.Std.Result.ok (Bool.true, vg1)
          else
            let __t_16 ← Pion.Array.get src.blocks sc
            let __t_17 ← Pion.Array.get __t_16.insts sx1
            let __t_18 ← Pion.Array.get tgt.blocks tc
            let __t_19 ← Pion.Array.get __t_18.insts tx1
            let (__t_21, vg3) ← qbe_tv.match_effect_c vg1 cert.svid cert.tvid fs __t_17 __t_19
            Aeneas.Std.Result.ok ((!__t_21), vg3)
        if __t_22 then
          Aeneas.Std.Result.ok (.inl (3#i32, vg2))
        else
          let sx2 := (Pion.I32.add sx1 1#i32)
          let tx2 := (Pion.I32.add tx1 1#i32)
          Aeneas.Std.Result.ok (.inr (vg2, sx2, tx2, sj, edge, tj))
      | .SkipSrcReadOnly =>
        let __t_26 ← do
          if (!s_has) then
            Aeneas.Std.Result.ok Bool.true
          else
            let __t_23 ← Pion.Array.get src.blocks sc
            let __t_24 ← Pion.Array.get __t_23.insts sx1
            let __t_25 ← qbe_tv.src_skippable __t_24
            Aeneas.Std.Result.ok (!__t_25)
        if __t_26 then
          Aeneas.Std.Result.ok (.inl (4#i32, vg1))
        else
          let sx3 := (Pion.I32.add sx1 1#i32)
          Aeneas.Std.Result.ok (.inr (vg1, sx3, tx1, sj, edge, tj))
      | .SrcJmp =>
        if s_has then
          Aeneas.Std.Result.ok (.inl (5#i32, vg1))
        else
          let (__t_28, vg4) ← qbe_tv.src_view vg1 src cert.svid fs sc
          let sj1 ← qbe_tv.view_jmp __t_28
          Aeneas.Std.Result.ok (.inr (vg4, sx1, tx1, sj1, edge, tj))
      | .SrcJoin =>
        if s_has then
          Aeneas.Std.Result.ok (.inl (6#i32, vg1))
        else
          let (__t_31, vg5) ← qbe_tv.src_view vg1 src cert.svid fs sc
          match __t_31 with
          | .VJnz _ _ _ =>
            let sj2 ← qbe_tv.src_join src sc
            let edge1 := Bool.false
            Aeneas.Std.Result.ok (.inr (vg5, sx1, tx1, sj2, edge1, tj))
          | _ =>
            Aeneas.Std.Result.ok (.inl (7#i32, vg5))
      | .TgtJmp =>
        if t_has then
          Aeneas.Std.Result.ok (.inl (8#i32, vg1))
        else
          let (__t_34, vg6) ← qbe_tv.tgt_view_c vg1 tgt cert.tvid fs tc
          let tj1 ← qbe_tv.view_jmp __t_34
          Aeneas.Std.Result.ok (.inr (vg6, sx1, tx1, sj, edge, tj1))
      | .BothJmp =>
        if (s_has || t_has) then
          Aeneas.Std.Result.ok (.inl (9#i32, vg1))
        else
          let (__t_37, vg7) ← qbe_tv.src_view vg1 src cert.svid fs sc
          let sj3 ← qbe_tv.view_jmp __t_37
          let (__t_40, vg8) ← qbe_tv.tgt_view_c vg7 tgt cert.tvid fs tc
          let tj2 ← qbe_tv.view_jmp __t_40
          if ((Decidable.decide (sj3 < 0#i32)) || (Decidable.decide (tj2 < 0#i32))) then
            Aeneas.Std.Result.ok (.inl (10#i32, vg8))
          else
            Aeneas.Std.Result.ok (.inr (vg8, sx1, tx1, sj3, edge, tj2))
    match __s with
    | .inl __r => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r))
    | .inr (vg9, sx4, tx3, sj4, edge2, tj3) =>
      let __s1 : (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph) (qbe_tv.ValGraph × (Pion.Array Aeneas.Std.I32) × Aeneas.Std.I32 × Aeneas.Std.I32)) ← do
        if tj3 >= 0#i32 then
          let __t_43 ← do
            if ((Decidable.decide (tj3 <= 0#i32)) || (Decidable.decide (tj3 >= ti.nb))) then
              Aeneas.Std.Result.ok Bool.true
            else
              let __t_42 ← qbe_tv.contains_int tchain tj3
              Aeneas.Std.Result.ok __t_42
          let (__t_46, vg10) ← do
            if __t_43 then
              Aeneas.Std.Result.ok (Bool.true, vg9)
            else
              let (__t_45, vg11) ← qbe_tv.absorb_ok vg9 tgt cert.tvid tj3 tc
              Aeneas.Std.Result.ok ((!__t_45), vg11)
          if __t_46 then
            Aeneas.Std.Result.ok (.inl (11#i32, vg10))
          else
            let tchain1 := (Pion.Array.push tchain tj3)
            let tc1 := tj3
            let tx4 := 0#i32
            Aeneas.Std.Result.ok (.inr (vg10, tchain1, tc1, tx4))
        else
          Aeneas.Std.Result.ok (.inr (vg9, tchain, tc, tx3))
      match __s1 with
      | .inl __r1 => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r1))
      | .inr (vg12, tchain2, tc2, tx5) =>
        let __s2 : (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph) ((Pion.Array qbe_tv.Fact) × qbe_tv.ValGraph × (Pion.Array Aeneas.Std.I32) × Aeneas.Std.I32 × Aeneas.Std.I32)) ← do
          if sj4 >= 0#i32 then
            let __t_48 ← do
              if ((Decidable.decide (sj4 <= 0#i32)) || (Decidable.decide (sj4 >= si.nb))) then
                Aeneas.Std.Result.ok Bool.true
              else
                let __t_47 ← qbe_tv.contains_int schain sj4
                Aeneas.Std.Result.ok __t_47
            let __t_50 ← do
              if __t_48 then
                Aeneas.Std.Result.ok Bool.true
              else
                let __t_49 ← qbe_tv.blk_has_phi_leaf vg12 src cert.svid sj4
                Aeneas.Std.Result.ok __t_49
            if __t_50 then
              Aeneas.Std.Result.ok (.inl (13#i32, vg12))
            else
              let __t_51 ← qbe_tv.src_enter_scope_ok vg12 tgt cert.tvid tc2 sj4
              let __t_53 ← do
                if (!__t_51) then
                  Aeneas.Std.Result.ok Bool.true
                else
                  let __t_52 ← qbe_tv.bm_has cert tc2 sj4
                  Aeneas.Std.Result.ok (!__t_52)
              if __t_53 then
                Aeneas.Std.Result.ok (.inl (14#i32, vg12))
              else
                let (cf1, vg13) ← qbe_tv.chain_enter vg12 src cert.svid cert.facts fs sc sj4 edge2
                let schain1 := (Pion.Array.push schain sj4)
                let sc1 := sj4
                let sx5 := 0#i32
                Aeneas.Std.Result.ok (.inr (cf1, vg13, schain1, sc1, sx5))
          else
            Aeneas.Std.Result.ok (.inr (cf, vg12, schain, sc, sx4))
        match __s2 with
        | .inl __r2 => Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl __r2))
        | .inr (cf2, vg14, schain2, sc2, sx6) =>
          let __i_11 := (Pion.I32.add __i_1 1#i32)
          Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i_11, vg14, sc2, sx6, tc2, tx5, cf2, tchain2, schain2))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (__i_1, vg, sc, sx, tc, tx, cf, tchain, schain)))

def replay_pair_loop1 (__t_8 : Aeneas.Std.I32) (__t_7 : (Pion.Array qbe_tv.Step)) (src : qbe_tv.Func) (cert : qbe_tv.Cert) (tgt : qbe_tv.Func) (ti : qbe_tv.FnInfo) (si : qbe_tv.FnInfo) (__i_1 : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) (sc : Aeneas.Std.I32) (sx : Aeneas.Std.I32) (tc : Aeneas.Std.I32) (tx : Aeneas.Std.I32) (cf : (Pion.Array qbe_tv.Fact)) (tchain : (Pion.Array Aeneas.Std.I32)) (schain : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Sum (Aeneas.Std.I32 × qbe_tv.ValGraph) (Aeneas.Std.I32 × qbe_tv.ValGraph × Aeneas.Std.I32 × Aeneas.Std.I32 × Aeneas.Std.I32 × Aeneas.Std.I32 × (Pion.Array qbe_tv.Fact) × (Pion.Array Aeneas.Std.I32) × (Pion.Array Aeneas.Std.I32))) :=
  Aeneas.Std.loop (fun (__i_1, vg, sc, sx, tc, tx, cf, tchain, schain) => qbe_tv.replay_pair_loop1.body __t_8 __t_7 src cert tgt ti si __i_1 vg sc sx tc tx cf tchain schain) (__i_1, vg, sc, sx, tc, tx, cf, tchain, schain)

/-- `fn:qbe_tv::replay_pair` -/
def replay_pair (vg : qbe_tv.ValGraph) (src : qbe_tv.Func) (si : qbe_tv.FnInfo) (tgt : qbe_tv.Func) (ti : qbe_tv.FnInfo) (cert : qbe_tv.Cert) (p : qbe_tv.PairCert) :
    Aeneas.Std.Result (Aeneas.Std.I32 × qbe_tv.ValGraph) := do
  let sb := p.sb
  let tb := p.tb
  if ((((Decidable.decide (sb < 0#i32)) || (Decidable.decide (sb >= si.nb))) || (Decidable.decide (tb < 0#i32))) || (Decidable.decide (tb >= ti.nb))) then
    Aeneas.Std.Result.ok (1#i32, vg)
  else
    let (__t_1, vg1) ← qbe_tv.head_ok vg src cert.svid tgt cert.tvid sb tb
    let __t_3 ← do
      if (!__t_1) then
        Aeneas.Std.Result.ok Bool.true
      else
        let __t_2 ← qbe_tv.bm_has cert tb sb
        Aeneas.Std.Result.ok (!__t_2)
    if __t_3 then
      Aeneas.Std.Result.ok (2#i32, vg1)
    else
      let sc := sb
      let sx := 0#i32
      let tc := tb
      let tx := 0#i32
      let schain := (Pion.Array.ofList [sb] : (Pion.Array Aeneas.Std.I32))
      let tchain := (Pion.Array.ofList [tb] : (Pion.Array Aeneas.Std.I32))
      let cf ← qbe_tv.facts_of cert.facts sb
      let __t_5 := p.entry
      let __i := 0#i32
      let __t_6 ← Pion.Array.length __t_5
      let (__i1, cf1) ← qbe_tv.replay_pair_loop0 __t_6 __t_5 __i cf
      let __t_7 := p.steps
      let __i_1 := 0#i32
      let __t_8 ← Pion.Array.length __t_7
      let __s ← qbe_tv.replay_pair_loop1 __t_8 __t_7 src cert tgt ti si __i_1 vg1 sc sx tc tx cf1 tchain schain
      match __s with
      | .inl __r => Aeneas.Std.Result.ok __r
      | .inr (__i_11, vg2, sc1, sx1, tc1, tx1, cf2, tchain1, schain1) =>
        let sx2 ← qbe_tv.skip_src_pure vg2 src cert.svid sc1 sx1
        let (tx2, vg3) ← qbe_tv.skip_tgt_pure vg2 tgt cert.tvid tc1 tx1
        let __t_59 ← Pion.Array.get src.blocks sc1
        let __t_60 ← Pion.Array.length __t_59.insts
        let __t_63 ← do
          if sx2 < __t_60 then
            Aeneas.Std.Result.ok Bool.true
          else
            let __t_61 ← Pion.Array.get tgt.blocks tc1
            let __t_62 ← Pion.Array.length __t_61.insts
            Aeneas.Std.Result.ok (Decidable.decide (tx2 < __t_62))
        if __t_63 then
          Aeneas.Std.Result.ok (15#i32, vg3)
        else
          let (__t_65, vg4) ← qbe_tv.check_end vg3 src tgt cert cf2 sc1 tc1 p.fin
          Aeneas.Std.Result.ok ((if __t_65 then 0#i32 else 16#i32), vg4)

def cert_fail_code_loop0.body (__t_27 : Aeneas.Std.I32) (__t_26 : (Pion.Array qbe_tv.PairCert)) (src : qbe_tv.Func) (si : qbe_tv.FnInfo) (tgt : qbe_tv.Func) (ti : qbe_tv.FnInfo) (cert : qbe_tv.Cert) (__i : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × qbe_tv.ValGraph) (Sum Aeneas.Std.I32 (Aeneas.Std.I32 × qbe_tv.ValGraph))) := do
  if __i < __t_27 then
    let p ← Pion.Array.get __t_26 __i
    let (r, vg1) ← qbe_tv.replay_pair vg src si tgt ti cert p
    if r ≠ 0#i32 then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (Pion.I32.add 100#i32 r)))
    else
      let __i1 := (Pion.I32.add __i 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i1, vg1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (__i, vg)))

def cert_fail_code_loop0 (__t_27 : Aeneas.Std.I32) (__t_26 : (Pion.Array qbe_tv.PairCert)) (src : qbe_tv.Func) (si : qbe_tv.FnInfo) (tgt : qbe_tv.Func) (ti : qbe_tv.FnInfo) (cert : qbe_tv.Cert) (__i : Aeneas.Std.I32) (vg : qbe_tv.ValGraph) :
    Aeneas.Std.Result (Sum Aeneas.Std.I32 (Aeneas.Std.I32 × qbe_tv.ValGraph)) :=
  Aeneas.Std.loop (fun (__i, vg) => qbe_tv.cert_fail_code_loop0.body __t_27 __t_26 src si tgt ti cert __i vg) (__i, vg)

/-- `fn:qbe_tv::cert_fail_code` -/
def cert_fail_code (src : qbe_tv.Func) (tgt : qbe_tv.Func) (cert : qbe_tv.Cert) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  let __t ← qbe_tv.wf_code src
  let __t_2 ← do
    if __t ≠ 0#i32 then
      Aeneas.Std.Result.ok Bool.true
    else
      let __t_1 ← qbe_tv.wf_code tgt
      Aeneas.Std.Result.ok (__t_1 != 0#i32)
  if __t_2 then
    Aeneas.Std.Result.ok 1#i32
  else
    let __t_3 ← qbe_tv.check_vg_dag cert.vg
    if (!__t_3) then
      Aeneas.Std.Result.ok 2#i32
    else
      let si ← qbe_tv.build_info src
      let ti ← qbe_tv.build_info tgt
      let __t_6 ← qbe_tv.vids_ok cert.vg cert.svid si.nt
      let __t_8 ← do
        if (!__t_6) then
          Aeneas.Std.Result.ok Bool.true
        else
          let __t_7 ← qbe_tv.vids_ok cert.vg cert.tvid ti.nt
          Aeneas.Std.Result.ok (!__t_7)
      if __t_8 then
        Aeneas.Std.Result.ok 3#i32
      else
        let vg := (qbe_tv.ValGraph.mk (Pion.Array.copy cert.vg.nodes) (Pion.Array.ofList [] : (Pion.Array Aeneas.Std.I32)))
        let (__t_10, vg1) ← qbe_tv.check_src_defs vg src si cert.svid cert.facts
        if (!__t_10) then
          Aeneas.Std.Result.ok 4#i32
        else
          let (__t_12, vg2) ← qbe_tv.check_tgt_defs vg1 tgt ti cert.tvid
          if (!__t_12) then
            Aeneas.Std.Result.ok 5#i32
          else
            let ids ← qbe_tv.iota si.nb
            let __t_14 ← qbe_tv.check_avail vg2 src si cert.savail cert.svid ids ids
            if __t_14 ≠ 0#i32 then
              Aeneas.Std.Result.ok 6#i32
            else
              let __t_15 ← qbe_tv.check_avail vg2 tgt ti cert.tavail cert.tvid cert.bm_t cert.bm_s
              if __t_15 ≠ 0#i32 then
                Aeneas.Std.Result.ok 7#i32
              else
                let (__t_17, vg3) ← qbe_tv.check_facts vg2 src si cert.svid cert.facts
                if __t_17 ≠ 0#i32 then
                  Aeneas.Std.Result.ok 8#i32
                else
                  let __t_18 ← Pion.Array.length cert.pairs
                  let __t_20 ← do
                    if __t_18 = 0#i32 then
                      Aeneas.Std.Result.ok Bool.true
                    else
                      let __t_19 ← Pion.Array.get cert.pairs 0#i32
                      Aeneas.Std.Result.ok (__t_19.sb != 0#i32)
                  let __t_22 ← do
                    if __t_20 then
                      Aeneas.Std.Result.ok Bool.true
                    else
                      let __t_21 ← Pion.Array.get cert.pairs 0#i32
                      Aeneas.Std.Result.ok (__t_21.tb != 0#i32)
                  let __t_25 ← do
                    if __t_22 then
                      Aeneas.Std.Result.ok Bool.true
                    else
                      let __t_23 ← Pion.Array.get cert.pairs 0#i32
                      let __t_24 ← Pion.Array.length __t_23.entry
                      Aeneas.Std.Result.ok (__t_24 != 0#i32)
                  if __t_25 then
                    Aeneas.Std.Result.ok 9#i32
                  else
                    let __t_26 := cert.pairs
                    let __i := 0#i32
                    let __t_27 ← Pion.Array.length __t_26
                    let __s ← qbe_tv.cert_fail_code_loop0 __t_27 __t_26 src si tgt ti cert __i vg3
                    match __s with
                    | .inl __r => Aeneas.Std.Result.ok __r
                    | .inr (__i1, vg4) =>
                      Aeneas.Std.Result.ok 0#i32

/-- `fn:qbe_tv::verify_cert` -/
def verify_cert (src : qbe_tv.Func) (tgt : qbe_tv.Func) (cert : qbe_tv.Cert) :
    Aeneas.Std.Result Bool := do
  let __t ← qbe_tv.cert_fail_code src tgt cert
  Aeneas.Std.Result.ok (__t == 0#i32)

/-- `fn:qbe_tv::validate_fn_diag` -/
def validate_fn_diag (src : qbe_tv.Func) (tgt : qbe_tv.Func) :
    Aeneas.Std.Result qbe_tv.TvResult := do
  let __t ← qbe_tv.build_cert_diag src tgt
  match __t with
  | .CertFail e =>
    Aeneas.Std.Result.ok (qbe_tv.TvResult.Rejected e)
  | .CertOk cert =>
    let code ← qbe_tv.cert_fail_code src tgt cert
    Aeneas.Std.Result.ok (if code = 0#i32 then qbe_tv.TvResult.Valid else (qbe_tv.TvResult.Rejected (qbe_tv.TvFail.CertRejected code)))

/-- `fn:qbe_tv::validate_fn` -/
def validate_fn (src : qbe_tv.Func) (tgt : qbe_tv.Func) :
    Aeneas.Std.Result Bool := do
  let __t ← qbe_tv.build_cert src tgt
  match __t with
  | .none =>
    Aeneas.Std.Result.ok Bool.false
  | .some cert =>
    let __t_2 ← qbe_tv.verify_cert src tgt cert
    Aeneas.Std.Result.ok __t_2

def debug_walk_trace_loop0.body (__t_26 : Aeneas.Std.I32) (__t_25 : (Pion.Array Aeneas.Std.I32)) (__i : Aeneas.Std.I32) (tr : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32))) := do
  if __i < __t_26 then
    let x ← Pion.Array.get __t_25 __i
    let tr1 := (Pion.Array.push tr x)
    let __i1 := (Pion.I32.add __i 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i1, tr1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (__i, tr))

def debug_walk_trace_loop0 (__t_26 : Aeneas.Std.I32) (__t_25 : (Pion.Array Aeneas.Std.I32)) (__i : Aeneas.Std.I32) (tr : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) :=
  Aeneas.Std.loop (fun (__i, tr) => qbe_tv.debug_walk_trace_loop0.body __t_26 __t_25 __i tr) (__i, tr)

/-- `fn:qbe_tv::debug_walk_trace` -/
def debug_walk_trace (src : qbe_tv.Func) (tgt : qbe_tv.Func) :
    Aeneas.Std.Result (Pion.Array Aeneas.Std.I32) := do
  let __t ← qbe_tv.wf_code src
  let __t_2 ← do
    if __t ≠ 0#i32 then
      Aeneas.Std.Result.ok Bool.true
    else
      let __t_1 ← qbe_tv.wf_code tgt
      Aeneas.Std.Result.ok (__t_1 != 0#i32)
  if __t_2 then
    Aeneas.Std.Result.ok (Pion.Array.make 0#i32 0#i32 : (Pion.Array Aeneas.Std.I32))
  else
    let si ← qbe_tv.build_info src
    let ti ← qbe_tv.build_info tgt
    let vg ← qbe_tv.vg_new
    let gen ← qbe_tv.sel_hints src si tgt ti
    let (svid0, vg1) ← qbe_tv.src_vids vg src si (Pion.Array.ofList [] : (Pion.Array qbe_tv.Fact)) gen
    let (facts0, vg2) ← qbe_tv.compute_facts vg1 src si svid0
    let (svid, vg3) ← qbe_tv.src_vids vg2 src si facts0 gen
    let slive ← qbe_tv.src_live src si
    let (facts, vg4) ← qbe_tv.compute_facts vg3 src si svid
    let ts ← qbe_tv.tgt_state_new ti.nt si.nb ti.nb
    let (__t_19, vg5, ts1) ← qbe_tv.walk vg4 ts src si svid slive facts tgt ti
    match __t_19 with
    | .some _ =>
      let tr := (Pion.Array.copy ts1.trace)
      let tr1 := (Pion.Array.push tr 0#i32)
      let ts2 ← qbe_tv.tgt_state_new ti.nt si.nb ti.nb
      let ts21 := { ts2 with phi_facts := Bool.true }
      let (__u, vg6, ts22) ← qbe_tv.walk vg5 ts21 src si svid slive facts tgt ti
      let __t_25 := ts22.trace
      let __i := 0#i32
      let __t_26 ← Pion.Array.length __t_25
      let (__i1, tr2) ← qbe_tv.debug_walk_trace_loop0 __t_26 __t_25 __i tr1
      Aeneas.Std.Result.ok tr2
    | .none =>
      Aeneas.Std.Result.ok (Pion.Array.copy ts1.trace)

end qbe_tv
