/-
What C can do with objects, arrays of them and functions that it has from Pion (`Rt.C`), done to
the extracted `heap_cases`. `exec.py` copies this file; it fails where a result is not the one here.
-/
import HeapExec.Px.HeapCases
open PionLean.Sem HeapExec
open Aeneas.Std hiding Str

/-- What C uses values of type `ty` with, as the output names it. -/
def dictOf (ty : String) : ClosVal := .mk (ty ++ "|heap_cases") []
def ints : ClosVal := dictOf "c!|Array[Int]"
def heldFn : ClosVal := dictOf "c|(heap_cases::Held) -> Array[heap_cases::Held]"

/-- C reads element `i` of an array, or puts `v` there. -/
def slotOf (d : ClosVal) (a : Addr) (whole : Bool ⊕ Addr) (i : U64) (v : Option Rt.C.View) : PionM Rt.C.View := do
  let env := [Rt.dict d, Codec.encode a, Codec.encode whole]
  if !(← mayCall Rt.C.slotId env) then panicM "C does not have it"
  return ⟨← callE Rt.C.slotId env [Codec.encode (i, v)]⟩
def slot (a : Addr) (whole : Bool) := slotOf ints a (.inl whole)

/-- C puts the first element in the place of the second, too. -/
def sameTwice : PionM Val := do
  let x ← Rt.Array.lit I32 [1#i32]
  let y ← Rt.Array.lit I32 [2#i32]
  let a ← Rt.Array.lit (Arr I32) [x, y]
  let _ ← Px.heap_cases.share a
  let v ← slot a false 0#u64 none
  let _ ← slot a false 1#u64 (some v)
  Rt.Array.push I32 (← Rt.Array.get (Arr I32) a 1#i32) 7#i32
  return Codec.encode (← Rt.Array.length I32 x)

/-- C adds an array that it made; with the address of the elements only, it cannot. -/
def made (whole : Bool) : PionM Val := do
  let a ← Rt.Array.lit (Arr I32) []
  if whole then let _ ← Rt.C.giveVia Addr (dictOf "c!|Array[Array[Int]]") a else let _ ← Px.heap_cases.share a
  let _ ← slot a whole 0#u64 (some ⟨Codec.encode [5#i32, 6#i32, 7#i32]⟩)
  if (← Rt.Array.length (Arr I32) a) = 0#i32 then return Codec.encode 0#i32
  return Codec.encode (← Rt.Array.get I32 (← Rt.Array.get (Arr I32) a 0#i32) 2#i32)

/-- C calls `on_held` with a function that it has from Pion. -/
def callsBack : PionM Val := do
  let f ← Rt.C.giveVia ClosVal heldFn (.mk "fn:heap_cases::held3" [])
  callE Rt.C.entryId
    [Codec.encode (ClosVal.mk "ext:heap_cases::on_held" []), Codec.encode [heldFn, dictOf "c|Int"],
      Codec.encode (dictOf "c!|Int")]
    [Codec.encode f, Codec.encode 5#i32]

/-- C gives back what it has as another type, or what it never got. -/
def wrongType : PionM Val := do
  let f ← Rt.C.giveVia ClosVal heldFn (.mk "fn:heap_cases::held3" [])
  return Codec.encode (← Rt.C.takeVia ClosVal (dictOf "c|(String) -> String") f)
def neverHad : PionM Val := do
  return Codec.encode (← Rt.C.takeVia ClosVal heldFn ⟨.ctor "object" 9 []⟩)

/-- C passes an array that it made twice in one call: it is one object, which C still has. -/
def madeTwice : PionM Val :=
  callE Rt.C.entryId
    [Codec.encode (ClosVal.mk "ext:heap_cases::on_pair" []), Codec.encode [dictOf "c|Array[Int]", dictOf "c|Array[Int]"],
      Codec.encode (dictOf "c!|Int")]
    [Codec.encode [5#i32], .ctor "object" 0 []]

/-- C adds to an array of numbers after the address of its elements: when it gets the array for
good; or for one call, while that lasts or once it is over. -/
def adds (a : Addr) (whole : Bool ⊕ Addr) : PionM Val := do
  let _ ← slotOf (dictOf "c!|Int") a whole 1#u64 (some ⟨Codec.encode 2#i32⟩)
  return Codec.encode (← Rt.Array.length I32 a)
def ofBuffer : PionM Addr := do
  let a ← Rt.Array.lit I32 [1#i32]
  let _ ← Rt.Ptr.array_data_ptr I32 a
  pure a
def growsLent (over : Bool) : PionM Val := do
  let a ← ofBuffer
  let l ← Rt.C.lendArr I32 (dictOf "c!|Int") .readWrite a
  if over then Rt.C.done l
  match l.whole with
  | some w => adds a (.inr w)
  | none => panicM "not lent"

/-- `poll_wait` adds to such an array while it lasts. The cell that says so is made after the
array for the masks. -/
def fills : PionM Val := do
  let a ← Rt.Array.lit I32 [1#i32]
  answer [Codec.encode 40#i32]
  callBack 0 (.mk Rt.C.slotId [Rt.dict (dictOf "c!|Int"), Codec.encode a, Codec.encode (.inr ⟨(← nextCell).loc + 1⟩ : Bool ⊕ Addr)])
    [Codec.encode (1#u64, (some ⟨Codec.encode 2#i32⟩ : Option Rt.C.View))]
  return Codec.encode (← Px.heap_cases.fills () a)

/-- C gives the channel of `recv_via` to `on_locks`, before it returns or later. -/
def onLocks : ClosVal := .mk Rt.C.entryId
  [Codec.encode (ClosVal.mk "ext:heap_cases::on_locks" []), Codec.encode [dictOf "c|Channel[Mutex[Int]]"],
    Codec.encode (dictOf "c!|Int")]
def passesOn : PionM Val := do
  answer [Codec.encode Rt.Ptr.null, Codec.encode 0#u64, Codec.encode 17#i64]
  callBack 1 onLocks [.ctor "object" 0 []]
  return Codec.encode (← Px.heap_cases.from_c)
def passesOnLater : PionM Val := do
  answer [Codec.encode Rt.Ptr.null, Codec.encode 0#u64, Codec.encode 17#i64]
  let _ ← Px.heap_cases.from_c
  callE onLocks.id onLocks.env [.ctor "object" 0 []]

/-- `recv_via` where C fails with `rc`, or gives an array of its own. C has no array from Pion. -/
def recv (rc : I64) : PionM Val := do
  let c ← Rt.Channel.new Addr 1#i32
  answer [Codec.encode 0#u64, Codec.encode rc, Codec.encode [5#i32, 6#i32]]
  match ← Rt.Channel.recv_via Addr (pure "Channel[Array[Int]]") (Rt.C.anyObj (Rt.C.takeVia Addr ints)) (Rt.C.drop (Rt.C.giveVia Addr ints)) c Rt.Ptr.null 0#i64 with
  | .inl a => return Codec.encode (← Rt.Array.length I32 a)
  | .inr rc => return Codec.encode rc

def is (what : String) (m : PionM Val) (want : Option Int) : IO Unit := do
  let e : Expr := (do Px.heap_cases.start; m : PionM Val)
  let got := match run Px.heap_cases.table {} #[(0, e)] 0 1000 with
    | .done v => s!"OK {show_ v}"
    | .trap m => s!"TRAP {m}"
    | .stuck w => w
    | .wait _ => "?"
  let want := match want with
    | some (-1) => "TRAP C does not have it"
    | some n => s!"OK {n}"
    | none => "does not end"
  unless got = want do throw (.userError s!"{what}: {got}, not {want}")

#eval is "sameTwice" sameTwice (some 2)
#eval is "made" (made true) (some 7)
#eval is "made in a buffer" (made false) (some 0)
#eval is "madeTwice" madeTwice (some 12)
#eval is "grows" (do let a ← ofBuffer; Rt.C.drop (Rt.C.giveVia Addr ints) a; adds a (.inl true)) (some 2)
#eval is "grows in a buffer" (do adds (← ofBuffer) (.inl true)) (some (-1))
#eval is "grows in a call" (growsLent false) (some 2)
#eval is "grows after the call" (growsLent true) (some 1)
#eval is "fills" fills (some 42)
#eval is "passesOn" passesOn (some 171)
#eval is "passesOnLater" passesOnLater none
#eval is "recv fails" (recv 17#i64) (some 17)
#eval is "recv" (recv 0#i64) (some 2)
#eval is "callsBack" callsBack (some 3)
#eval is "wrongType" wrongType none
#eval is "neverHad" neverHad none
