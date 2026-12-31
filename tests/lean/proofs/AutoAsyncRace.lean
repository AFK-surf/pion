import PionLean.Refine.Nest
/-!
Regression test for `PionLean.Refine.Auto` under `Elab.async = true`.

Exercises concurrent elaboration of multiple theorems with identical
`lctx.decls.size` and distinct `Heap.rep` / `Locs.Disj` hypotheses across
`prefine`, `parg`, `prep`, `pfin`, `pclose_*`, and `rep_weak` (`Heap.Had`
forwarded through `Heap.To.has`).
-/
open PionLean.Sem Aeneas.Std

set_option Elab.async true
set_option linter.unusedVariables false

namespace AutoAsyncRace

inductive Evt where
  | Tick
  | Other (n : I32)

end AutoAsyncRace

namespace Pt.AutoAsyncRace

inductive Evt where
  | Tick
  | Other (n : I32)

end Pt.AutoAsyncRace

namespace AutoAsyncRace

instance : Rep Evt Pt.AutoAsyncRace.Evt where
  rel _ _ x y := match x, y with
    | .Tick, .Tick => True
    | .Other a, .Other b => a = b
    | _, _ => False
  mono _ h := h
  frame _ h := h

theorem Pt.Evt.Tick.inv {H : Heap} {F : Locs}
    (_h : H.rep F Evt.Tick Pt.AutoAsyncRace.Evt.Tick) : True := trivial

theorem Pt.Evt.Tick.make {H : Heap} :
    H.rep .none Evt.Tick Pt.AutoAsyncRace.Evt.Tick :=
  ⟨trivial, fun _ h => h.elim⟩

theorem Pt.Evt.Other.inv {H : Heap} {F : Locs} {a b : I32}
    (h : H.rep F (Evt.Other a) (Pt.AutoAsyncRace.Evt.Other b)) : a = b := h.rel

theorem Pt.Evt.Other.make {H : Heap} {a b : I32} (h : a = b) :
    H.rep .none (Evt.Other a) (Pt.AutoAsyncRace.Evt.Other b) :=
  ⟨h, fun _ hf => hf.elim⟩

macro_rules | `(tactic| pobj_open $h) => `(tactic| first
  | replace $h := Pt.Evt.Tick.inv $h
  | replace $h := Pt.Evt.Other.inv $h)

macro "pclose_AutoAsyncRace_Evt_Tick" : tactic => `(tactic| exact Pt.Evt.Tick.make)
macro "pclose_AutoAsyncRace_Evt_Other" : tactic => `(tactic| exact Pt.Evt.Other.make (by peq))

section
variable {Γ : Ctx}

theorem parg_disj_a {H : Heap} {Fa Fb Fc : Locs}
    (h1 : Fa.Disj Fb) (h2 : Fb.Disj Fc) : Fa.Disj Fb := by parg

theorem parg_disj_b {H : Heap} {Fa Fb Fc : Locs}
    (h1 : Fa.Disj Fc) (h2 : Fa.Disj Fb) : Fa.Disj Fc := by parg

theorem parg_disj_c {H : Heap} {Fd Fe Ff : Locs}
    (h1 : Fd.Disj Ff) (h2 : Fe.Disj Ff) : Fd.Disj Ff := by parg

theorem parg_disj_d {H : Heap} {Fd Fe Ff : Locs}
    (h1 : Fe.Disj Ff) (h2 : Fd.Disj Fe) : Ff.Disj Fe := by parg

theorem pfin_rep_a {H : Heap} {F0 F1 : Locs} {x0 x1 : Pion.Array I32} {y0 y1 : Addr}
    (h0 : H.rep F0 x0 y0) (h1 : H.rep F1 x1 y1) (d : F0.Disj F1) :
    H.rep F0 x0 y0 ∧ F1.Disj F0 := by pfin

theorem pfin_rep_b {H : Heap} {F2 F3 : Locs} {x2 x3 : Pion.Array I32} {y2 y3 : Addr}
    (h2 : H.rep F2 x2 y2) (h3 : H.rep F3 x3 y3) (d : F2.Disj F3) :
    H.rep F3 x3 y3 ∧ F2.Disj F3 := by pfin

theorem pfin_rep_c {H : Heap} {F4 F5 : Locs} {x4 x5 : Pion.Array I32} {y4 y5 : Addr}
    (h4 : H.rep F4 x4 y4) (h5 : H.rep F5 x5 y5) (d : F4.Disj F5) :
    H.rep F4 x4 y4 ∧ H.rep F5 x5 y5 ∧ F4.Disj F5 := by pfin

theorem pfin_rep_d {H : Heap} {F6 F7 : Locs} {x6 x7 : Pion.Array I32} {y6 y7 : Addr}
    (h6 : H.rep F6 x6 y6) (h7 : H.rep F7 x7 y7) (d : F6.Disj F7) :
    H.rep F7 x7 y7 ∧ H.rep F6 x6 y6 ∧ F7.Disj F6 := by pfin

theorem prep_pclose_a {H : Heap} :
    H.rep .none Evt.Tick Pt.AutoAsyncRace.Evt.Tick := by prep

theorem prep_pclose_b {H : Heap} {F : Locs} (had : H.Had F) :
    H.rep F Evt.Tick Pt.AutoAsyncRace.Evt.Tick := by prep

theorem prep_pclose_c {H H' : Heap} {S F : Locs} (ht : Heap.To S H H') (had : H.Had F) :
    H'.rep F Evt.Tick Pt.AutoAsyncRace.Evt.Tick := by prep

theorem prep_pclose_d {H H' : Heap} {S F : Locs} (ht : Heap.To S H H') (had : H.Had F) :
    H'.rep F (Evt.Other 1#i32) (Pt.AutoAsyncRace.Evt.Other 1#i32) := by prep

theorem prep_pclose_e {H : Heap} {F0 : Locs} (had0 : H.Had F0) :
    H.rep F0 Evt.Tick Pt.AutoAsyncRace.Evt.Tick := by prep

theorem prep_pclose_f {H : Heap} {F1 : Locs} (had1 : H.Had F1) :
    H.rep F1 (Evt.Other 2#i32) (Pt.AutoAsyncRace.Evt.Other 2#i32) := by prep

theorem parg_rep_a {H : Heap} {Fa Fb : Locs} {x0 x1 : Pion.Array I32} {y0 y1 : Addr}
    (h0 : H.rep Fa x0 y0) (h1 : H.rep Fb x1 y1) (d : Fa.Disj Fb) :
    H.rep Fa x0 y0 := by parg

theorem parg_rep_b {H : Heap} {Fc Fd : Locs} {x0 x1 : Pion.Array I32} {y0 y1 : Addr}
    (h0 : H.rep Fc x0 y0) (h1 : H.rep Fd x1 y1) (d : Fc.Disj Fd) :
    H.rep Fd x1 y1 := by parg

def rHelper (x0 x1 : Pion.Array I32) (a : I32) : Result I32 := .ok a
def mHelper (y0 y1 : Addr) (a : I32) : PionM I32 := pure a

theorem mHelper.ref {H : Heap} {F0 F1 : Locs} {x0 x1 : Pion.Array I32} {y0 y1 : Addr}
    {a : I32} (h0 : H.rep F0 x0 y0) (h1 : H.rep F1 x1 y1) (d : F0.Disj F1) :
    Refines Γ H (rHelper x0 x1 a) (mHelper y0 y1 a) (Ok .none .none H) := by
  unfold rHelper mHelper; prefine

def rCaller (x0 x1 : Pion.Array I32) (a : I32) : Result I32 := do
  let b ← rHelper x0 x1 a
  rHelper x0 x1 b

def mCaller (y0 y1 : Addr) (a : I32) : PionM I32 := do
  let b ← mHelper y0 y1 a
  mHelper y0 y1 b

theorem prefine_call_a {H : Heap} {Fa Fb : Locs} {x0 x1 : Pion.Array I32} {y0 y1 : Addr} {a : I32}
    (h0 : H.rep Fa x0 y0) (h1 : H.rep Fb x1 y1) (d : Fa.Disj Fb) :
    Refines Γ H (rCaller x0 x1 a) (mCaller y0 y1 a) (Ok Fa Fa H) := by
  unfold rCaller mCaller; prefine

theorem prefine_call_b {H : Heap} {Fc Fd : Locs} {x0 x1 : Pion.Array I32} {y0 y1 : Addr} {a : I32}
    (h0 : H.rep Fc x0 y0) (h1 : H.rep Fd x1 y1) (d : Fc.Disj Fd) :
    Refines Γ H (rCaller x0 x1 a) (mCaller y0 y1 a) (Ok Fc Fc H) := by
  unfold rCaller mCaller; prefine

theorem prefine_call_c {H : Heap} {Fe Ff : Locs} {x0 x1 : Pion.Array I32} {y0 y1 : Addr} {a : I32}
    (h0 : H.rep Fe x0 y0) (h1 : H.rep Ff x1 y1) (d : Fe.Disj Ff) :
    Refines Γ H (rCaller x0 x1 a) (mCaller y0 y1 a) (Ok Fe Fe H) := by
  unfold rCaller mCaller; prefine

theorem prefine_call_d {H : Heap} {Fg Fh : Locs} {x0 x1 : Pion.Array I32} {y0 y1 : Addr} {a : I32}
    (h0 : H.rep Fg x0 y0) (h1 : H.rep Fh x1 y1) (d : Fg.Disj Fh) :
    Refines Γ H (rCaller x0 x1 a) (mCaller y0 y1 a) (Ok Fg Fg H) := by
  unfold rCaller mCaller; prefine

def rNestHelper (g : Pion.Array (Pion.Array I32)) : Result I32 := .ok 0#i32
def mNestHelper (a : Addr) : PionM I32 := pure 0#i32

theorem mNestHelper.ref {H : Heap} {F : Locs} {g : Pion.Array (Pion.Array I32)} {a : Addr}
    (h : H.rep F g a) :
    Refines Γ H (rNestHelper g) (mNestHelper a) (Ok .none .none H) := by
  unfold rNestHelper mNestHelper; prefine

def rNestCaller : Result I32 :=
  let g : Pion.Array (Pion.Array I32) := Pion.Array.ofList []
  rNestHelper g

def mNestCaller : PionM I32 := do
  let a ← Rt.Array.lit Addr []
  mNestHelper a

theorem prefine_nest_nil_call {H : Heap} :
    Refines Γ H rNestCaller mNestCaller (Ok .none .none H) := by
  unfold rNestCaller mNestCaller; prefine

theorem pfin_nest_nil {H : Heap} {a : Addr} (ha : H.at (List Addr) a []) :
    H.rep (.one a) (Pion.Array.ofList [] : Pion.Array (Pion.Array I32)) a := by
  pfin

end

end AutoAsyncRace
