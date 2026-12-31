import PionProofs.QbeTvReps
import PionProofs.QbeTvRefine.L0
import PionProofs.QbeTvRefine.L0_canon0b
import PionProofs.QbeTvRefine.L0_edge
import PionProofs.QbeTvRefine.L0_helpers
import PionProofs.QbeTvRefine.L0a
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
private theorem extendP_loop13 {Γ : Ctx} {H : Heap} {F F' : Locs}
    {xs ys : Pion.Array _root_.qbe_tv.Fact} {a b : Addr} {b2 : I32}
    {g : Unit → PionM (ForInStep I32)}
    {Q : ControlFlow (I32 × Pion.Array _root_.qbe_tv.Fact) (I32 × Pion.Array _root_.qbe_tv.Fact) → ForInStep I32 → Heap → Prop}
    (hx : H.rep F xs a) (hy : H.rep F' ys b)
    (h : ∀ H', Heap.To (.one a) H H' → H'.rep F (Pion.Array.extend xs ys) a →
      Refines Γ H' (Result.ok (ControlFlow.cont (Pion.I32.add b2 1#i32, Pion.Array.extend xs ys))) (g ()) Q) :
    Refines Γ H
      (do
        let flat1 ← (do
          let __i_4 := 0#i32
          let __t_65 ← Pion.Array.length ys
          let (__i_41, flat2) ← _root_.qbe_tv.compute_facts_loop13 __t_65 ys __i_4 xs
          Result.ok flat2)
        let b21 : I32 := Pion.I32.add b2 1#i32
        Result.ok (ControlFlow.cont (b21, flat1)))
      (Rt.Array.extend Pt.qbe_tv.Fact a b >>= g) Q := by
  obtain ⟨n, hn⟩ := len_ok_of_rep hy
  dsimp only
  rw [hn, Aeneas.Std.bind_ok]
  unfold _root_.qbe_tv.compute_facts_loop13 _root_.qbe_tv.compute_facts_loop13.body
  rw [push_loop_eq_extend hn, Aeneas.Std.bind_ok]
  have h_r : Refines Γ H (Result.ok (ControlFlow.cont (Pion.I32.add b2 1#i32, xs.extend ys))) (Rt.Array.extend Pt.qbe_tv.Fact a b >>= g) Q :=
    Refines.extendP hx hy h
  exact (Aeneas.Std.bind_ok (xs.extend ys) (fun flat1 => Result.ok (ControlFlow.cont (Pion.I32.add b2 1#i32, flat1)))).symm ▸ h_r
variable {Γ : Ctx} [Γ.HasCode Px.qbe_tv.«codes 1»]
theorem _root_.Px.qbe_tv.compute_facts.ref {H : Heap} {F_vg : Locs} {vg : _root_.qbe_tv.ValGraph} {vg' : _} {F_f : Locs} {f : _root_.qbe_tv.Func} {f' : _} {F_info : Locs} {info : _root_.qbe_tv.FnInfo} {info' : _} {F_vids : Locs} {vids : (Pion.Array Aeneas.Std.I32)} {vids' : _} (h_vg : H.rep F_vg vg vg') (h_f : H.rep F_f f f') (h_info : H.rep F_info info info') (h_vids : H.rep F_vids vids vids') (d0 : F_vg.Disj F_f) (d1 : F_vg.Disj F_info) (d2 : F_vg.Disj F_vids) :
    Refines Γ H (_root_.qbe_tv.compute_facts vg f info vids) (Px.qbe_tv.compute_facts vg' f' info' vids') (Ok F_vg F_vg H) := by
  unfold _root_.qbe_tv.compute_facts Px.qbe_tv.compute_facts
  have ht : Heap.To F_vg H H := Heap.To.refl
  have hQ : FinalQ (Ok (α := (Pion.Array _root_.qbe_tv.Fact) × _root_.qbe_tv.ValGraph) (β := Addr × Addr) F_vg F_vg H) := trivial
  have had0 : Heap.Had H F_vg := h_vg.dom
  have had1 : Heap.Had H F_f := h_f.dom
  have had2 : Heap.Had H F_info := h_info.dom
  have had3 : Heap.Had H F_vids := h_vids.dom
  cases f; cases f'; cases info; cases info'
  obtain ⟨hfp, hft, h_blocks⟩ := Pt.qbe_tv.Func.mk.inv h_f
  obtain ⟨hinb, hint, hininst, _, _, _, _, _⟩ := Pt.qbe_tv.FnInfo.mk.inv h_info
  clear h_f h_info
  subst hfp hft hinb hint hininst
  repeat' first | pstep_no_ext | pabsurd
  apply extendP_loop13
  · assumption
  · assumption
  pintros; heap_step
  repeat' first | pstep | pabsurd
end QbeTvRef
