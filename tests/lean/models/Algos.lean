import PionLean
/-!
The pure model of the functions of `tests/lean/algos` that the proofs in `tests/lean/proofs` are about: each is a
`Result` over plain values. It is kept by hand next to the program, and `PionProofs.AlgosRefine` proves that those
functions of the program which `pionc extract-lean` gives (`Px.algos`) refine it.
-/
open Aeneas Aeneas.Std Result ControlFlow Error Pion
set_option linter.dupNamespace false
set_option linter.unusedVariables false
set_option maxHeartbeats 1000000
set_option maxRecDepth 2048

namespace algos

/-- Pion struct `algos::Point`. -/
structure Point where
  x : Aeneas.Std.I32
  y : Aeneas.Std.I32

/-- Pion struct `algos::Rect`. -/
structure Rect where
  lo : algos.Point
  hi : algos.Point
  tags : (Pion.Array Aeneas.Std.I32)

/-- `fn:algos::swap` -/
def swap (a : Aeneas.Std.I32) (b : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × Aeneas.Std.I32) := do
  let t := a
  let a1 := b
  let b1 := t
  Aeneas.Std.Result.ok (a1, b1)

/-- `fn:algos::avg2` -/
def avg2 (a : Aeneas.Std.I32) (b : Aeneas.Std.I32) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  let __t ← Pion.I32.div (Pion.I32.add a b) 2#i32
  Aeneas.Std.Result.ok __t

def sum_loop0.body (__t : Aeneas.Std.I32) (xs : (Pion.Array Aeneas.Std.I32)) (__i : Aeneas.Std.I32) (s : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × Aeneas.Std.I32) (Aeneas.Std.I32 × Aeneas.Std.I32)) := do
  if __i < __t then
    let x ← Pion.Array.get xs __i
    let s1 := (Pion.I32.add s x)
    let __i1 := (Pion.I32.add __i 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i1, s1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (__i, s))

def sum_loop0 (__t : Aeneas.Std.I32) (xs : (Pion.Array Aeneas.Std.I32)) (__i : Aeneas.Std.I32) (s : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun (__i, s) => algos.sum_loop0.body __t xs __i s) (__i, s)

/-- `fn:algos::sum` -/
def sum (xs : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  let s := 0#i32
  let __i := 0#i32
  let __t ← Pion.Array.length xs
  let (__i1, s1) ← algos.sum_loop0 __t xs __i s
  Aeneas.Std.Result.ok s1

def binary_search_loop0.body (xs : (Pion.Array Aeneas.Std.I32)) (target : Aeneas.Std.I32) (lo : Aeneas.Std.I32) (hi : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × Aeneas.Std.I32) (Sum (Option Aeneas.Std.I32) (Aeneas.Std.I32 × Aeneas.Std.I32))) := do
  if lo < hi then
    let __t_1 ← Pion.I32.div (Pion.I32.sub hi lo) 2#i32
    let mid := (Pion.I32.add lo __t_1)
    let v ← Pion.Array.get xs mid
    if v = target then
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inl (Option.some mid : (Option Aeneas.Std.I32))))
    else
      if v < target then
        let lo1 := (Pion.I32.add mid 1#i32)
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (lo1, hi))
      else
        let hi1 := mid
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (lo, hi1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (.inr (lo, hi)))

def binary_search_loop0 (xs : (Pion.Array Aeneas.Std.I32)) (target : Aeneas.Std.I32) (lo : Aeneas.Std.I32) (hi : Aeneas.Std.I32) :
    Aeneas.Std.Result (Sum (Option Aeneas.Std.I32) (Aeneas.Std.I32 × Aeneas.Std.I32)) :=
  Aeneas.Std.loop (fun (lo, hi) => algos.binary_search_loop0.body xs target lo hi) (lo, hi)

/-- `fn:algos::binary_search` -/
def binary_search (xs : (Pion.Array Aeneas.Std.I32)) (target : Aeneas.Std.I32) :
    Aeneas.Std.Result (Option Aeneas.Std.I32) := do
  let lo := 0#i32
  let hi ← Pion.Array.length xs
  let __s ← algos.binary_search_loop0 xs target lo hi
  match __s with
  | .inl __r => Aeneas.Std.Result.ok __r
  | .inr (lo1, hi1) =>
    Aeneas.Std.Result.ok (Option.none : (Option Aeneas.Std.I32))

def insertion_sort_loop1.body (j : Aeneas.Std.I32) (a : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32))) := do
  let __t_4 ← do
    if j > 0#i32 then
      let __t_2 ← Pion.Array.get a (Pion.I32.sub j 1#i32)
      let __t_3 ← Pion.Array.get a j
      Aeneas.Std.Result.ok (Decidable.decide (__t_2 > __t_3))
    else
      Aeneas.Std.Result.ok Bool.false
  if __t_4 then
    let a1 ← Pion.Array.swap a (Pion.I32.sub j 1#i32) j
    let j1 := (Pion.I32.sub j 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (j1, a1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (j, a))

def insertion_sort_loop1 (j : Aeneas.Std.I32) (a : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) :=
  Aeneas.Std.loop (fun (j, a) => algos.insertion_sort_loop1.body j a) (j, a)

def insertion_sort_loop0.body (__t_1 : Aeneas.Std.I32) (i : Aeneas.Std.I32) (a : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32))) := do
  if i < __t_1 then
    let j := i
    let (j1, a1) ← algos.insertion_sort_loop1 j a
    let i1 := (Pion.I32.add i 1#i32)
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (i1, a1))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (i, a))

def insertion_sort_loop0 (__t_1 : Aeneas.Std.I32) (i : Aeneas.Std.I32) (a : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Aeneas.Std.I32 × (Pion.Array Aeneas.Std.I32)) :=
  Aeneas.Std.loop (fun (i, a) => algos.insertion_sort_loop0.body __t_1 i a) (i, a)

/-- `fn:algos::insertion_sort` -/
def insertion_sort (a : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result (Pion.Array Aeneas.Std.I32) := do
  let n ← Pion.Array.length a
  let __t_1 := n
  let i := 1#i32
  let (i1, a1) ← algos.insertion_sort_loop0 __t_1 i a
  Aeneas.Std.Result.ok a1

def find_first_neg_loop0.body (__t : Aeneas.Std.I32) (xs : (Pion.Array Aeneas.Std.I32)) (__i : Aeneas.Std.I32) (i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.ControlFlow (Aeneas.Std.I32 × Aeneas.Std.I32) (Aeneas.Std.I32 × Aeneas.Std.I32)) := do
  if __i < __t then
    let x ← Pion.Array.get xs __i
    if x >= 0#i32 then
      let i1 := (Pion.I32.add i 1#i32)
      let __i1 := (Pion.I32.add __i 1#i32)
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (__i1, i1))
    else
      Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (__i, i))
  else
    Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (__i, i))

def find_first_neg_loop0 (__t : Aeneas.Std.I32) (xs : (Pion.Array Aeneas.Std.I32)) (__i : Aeneas.Std.I32) (i : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × Aeneas.Std.I32) :=
  Aeneas.Std.loop (fun (__i, i) => algos.find_first_neg_loop0.body __t xs __i i) (__i, i)

/-- `fn:algos::find_first_neg` -/
def find_first_neg (xs : (Pion.Array Aeneas.Std.I32)) :
    Aeneas.Std.Result Aeneas.Std.I32 := do
  let i := 0#i32
  let __i := 0#i32
  let __t ← Pion.Array.length xs
  let (__i1, i1) ← algos.find_first_neg_loop0 __t xs __i i
  Aeneas.Std.Result.ok i1

/-- `fn:algos::move_rect` -/
def move_rect (r : algos.Rect) (dx : Aeneas.Std.I32) :
    Aeneas.Std.Result algos.Rect := do
  let r1 := { r with lo := { r.lo with x := (Pion.I32.add r.lo.x dx) } }
  let r2 := { r1 with hi := { r1.hi with x := (Pion.I32.add r1.hi.x dx) } }
  let (__t, __t_1) ← algos.swap r2.lo.y r2.hi.y
  let r3 := { r2 with lo := { r2.lo with y := __t } }
  let r4 := { r3 with hi := { r3.hi with y := __t_1 } }
  let r5 := { r4 with tags := (Pion.Array.push r4.tags dx) }
  Aeneas.Std.Result.ok r5

/-- `fn:algos::grid_set` -/
def grid_set (g : Pion.Array (Pion.Array Aeneas.Std.I32)) (i j v : Aeneas.Std.I32) :
    Aeneas.Std.Result (Aeneas.Std.I32 × Pion.Array (Pion.Array Aeneas.Std.I32)) := do
  let row ← Pion.Array.get g i
  let row1 ← Pion.Array.set row j v
  let g1 ← Pion.Array.set g i row1
  let row2 ← Pion.Array.get g1 i
  let old ← Pion.Array.get row2 0#i32
  let w ← Pion.Array.get row2 j
  let row3 ← Pion.Array.get g1 i
  let row4 ← Pion.Array.set row3 0#i32 (Pion.I32.add old w)
  let g2 ← Pion.Array.set g1 i row4
  let row5 ← Pion.Array.get g2 i
  let r ← Pion.Array.get row5 0#i32
  Aeneas.Std.Result.ok (r, g2)

/-- `fn:algos::grid_add_row` -/
def grid_add_row (g : Pion.Array (Pion.Array Aeneas.Std.I32)) (v : Aeneas.Std.I32) :
    Aeneas.Std.Result (Pion.Array (Pion.Array Aeneas.Std.I32)) := do
  let g1 := Pion.Array.push g (Pion.Array.push (Pion.Array.ofList []) v)
  let n ← Pion.Array.length g1
  let row ← Pion.Array.get g1 (Pion.I32.sub n 1#i32)
  let row1 ← Pion.Array.set row 0#i32 (Pion.I32.add v 1#i32)
  let g2 ← Pion.Array.set g1 (Pion.I32.sub n 1#i32) row1
  let g3 ← Pion.Array.set g2 0#i32 (Pion.Array.push (Pion.Array.ofList []) v)
  Aeneas.Std.Result.ok g3

end algos
