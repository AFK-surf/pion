import PionLean.Audit
import PionProofs.AlgosProgram
import PionProofs.BorrowCertProgram
import PionProofs.CapTableProgram
import PionProofs.CodecProgram
import PionProofs.NestRefine
import PionProofs.QbeTvProgram
import PionProofs.RegionCertProgram
import PionProofs.VlibProgram
/-! The proofs here keep what `PionLean.Audit.audit` asks for. That it finds what it should: `PionProofs.AuditFinds`. -/
open Lean Elab Command

run_cmd do
  let (refs, thms) ← PionLean.Audit.audit (divides := [(`Px.vlib.safe_div, 1)]) (reps := fun _ => true)
  if refs.isEmpty || thms.isEmpty then throwError "audited {refs.size} refinements and {thms.size} theorems"
