import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0
import PionProofs.QbeTvRefine.L0_canon0a
import PionProofs.QbeTvRefine.L0_helpers
import PionProofs.QbeTvRefine.L0_wf
import PionProofs.QbeTvRefine.L0b
import PionProofs.QbeTvRefine.compute_facts
import PionProofs.QbeTvRefine.src_vids
import PionProofs.QbeTvRefine.tgt_state_new
import PionProofs.QbeTvRefine.walk
import Px.QbeTv.M3
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace QbeTvRef
open Lean Elab Tactic in
private partial def headBindFn (e : Lean.Expr) : Option Lean.Name :=
  let e := e.consumeMData
  match e with
  | .letE _ _ _ b _ => headBindFn b
  | _ =>
    if e.isAppOf ``Bind.bind && e.getAppNumArgs ≥ 5 then
      (e.getArg! 4).consumeMData.getAppFn.constName?
    else
      e.getAppFn.constName?
open Lean Elab Tactic in
local elab "pstep_no_ext" : tactic => do
  let g ← getMainGoal
  g.withContext do
    let t ← instantiateMVars (← g.getType)
    if t.isAppOfArity ``Refines 8 then
      if headBindFn (t.getArg! 6) == some ``Rt.Array.extend then
        throwError "stop_at_extend"
    evalTactic (← `(tactic| pstep))
private theorem extendP_loop0 {Γ : Ctx} {H : Heap} {F F' : Locs}
    {xs ys : Pion.Array Aeneas.Std.I32} {a b : Addr}
    {g : Unit → PionM Addr}
    {Q : Pion.Array Aeneas.Std.I32 → Addr → Heap → Prop}
    (hx : H.rep F xs a) (hy : H.rep F' ys b)
    (h : ∀ H', Heap.To (.one a) H H' → H'.rep F (Pion.Array.extend xs ys) a →
      Refines Γ H' (Result.ok (Pion.Array.extend xs ys)) (g ()) Q) :
    Refines Γ H
      (do
        let __t_26 ← Pion.Array.length ys
        let (__i1, tr2) ← _root_.qbe_tv.debug_walk_trace_loop0 __t_26 ys 0#i32 xs
        Result.ok tr2)
      (Rt.Array.extend I32 a b >>= g) Q := by
  obtain ⟨n, hn⟩ := len_ok_of_rep hy
  rw [hn, Aeneas.Std.bind_ok]
  unfold _root_.qbe_tv.debug_walk_trace_loop0 _root_.qbe_tv.debug_walk_trace_loop0.body
  rw [push_loop_eq_extend hn, Aeneas.Std.bind_ok]
  exact Refines.extendP hx hy h
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
theorem _root_.Px.qbe_tv.debug_walk_trace.ref {H : Heap} {F_src : Locs} {src : _root_.qbe_tv.Func} {src' : _} {F_tgt : Locs} {tgt : _root_.qbe_tv.Func} {tgt' : _} (h_src : H.rep F_src src src') (h_tgt : H.rep F_tgt tgt tgt')  :
    Refines Γ H (_root_.qbe_tv.debug_walk_trace src tgt) (Px.qbe_tv.debug_walk_trace src' tgt') (Ok .none .none H) := by
  unfold _root_.qbe_tv.debug_walk_trace Px.qbe_tv.debug_walk_trace
  have ht : Heap.To .none H H := Heap.To.refl
  have hQ : FinalQ (Ok (α := Pion.Array Aeneas.Std.I32) (β := Addr) .none .none H) := trivial
  have had0 : Heap.Had H F_src := h_src.dom
  have had1 : Heap.Had H F_tgt := h_tgt.dom
  cases src; cases src'; cases tgt; cases tgt'
  obtain ⟨hsp, hst, h_src_b⟩ := Pt.qbe_tv.Func.mk.inv h_src
  obtain ⟨htp, htt, h_tgt_b⟩ := Pt.qbe_tv.Func.mk.inv h_tgt
  clear h_src h_tgt
  subst hsp hst htp htt
  repeat' first | pstep_no_ext | pabsurd
  apply extendP_loop0
  · assumption
  · assumption
  pintros; heap_step
  repeat' first | pstep | pabsurd
end QbeTvRef
