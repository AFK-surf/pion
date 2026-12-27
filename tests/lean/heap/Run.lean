/-
Runs an extracted program: one step of a thread at a time, and the next thread's turn after each
round of a loop, since that is how one waits for another.
-/
import HeapExec.Rt
import Std.Data.HashMap

namespace HeapExec
open PionLean.Sem

/-- Whether it is a dev build, in which `debug_assert` runs. -/
def devBuild : PionM Bool := ITree.vis (.extStart "dev" [] []) fun (n : Nat) => pure (n == 1)

structure State where
  heap : Std.HashMap Nat Val := {}
  next : Nat := 0
  /-- How many threads were started. -/
  threads : Nat := 0
  /-- Where the constants are: `Rt.initCell` says it. -/
  names : Std.HashMap Nat Nat := {}
  /-- Whether it is a dev build. -/
  dev : Bool := false

def State.at (s : State) (l : Loc) : Loc := s.names.getD l l

inductive Stop where
  | done (v : Val)
  | wait (e : Unit → Expr)
  | trap (msg : String)
  | stuck (why : String)

instance : Inhabited Stop := ⟨.stuck ""⟩
instance : Inhabited State := ⟨{}⟩

/-- Runs `e` up to its next round of a loop. `t` is the thread's number, `new` are the threads it
starts. C is not there: it gets addresses and functions, but does nothing with them. -/
partial def turn (ct : CodeTable) (t : Nat) (s : State) (new : Array Expr) (e : Expr) :
    State × Array Expr × Stop :=
  let get (l : Loc) (f : Val → State × Array Expr × Stop) := match s.heap[s.at l]? with
    | some v => f v
    | none => (s, new, .stuck "no cell")
  let set (l : Loc) (v : Val) : State := { s with heap := s.heap.insert (s.at l) v }
  match e with
  | .ret v => (s, new, .done v)
  | .div => (s, new, .stuck "diverges")
  | .wait k => (s, new, .wait k)
  | .vis (.fail (.panic m)) _ => (s, new, .trap m)
  | .vis (.fail (.ub k)) _ => (s, new, .stuck (toString (repr k)))
  | .vis (.alloc v) k =>
    turn ct t { s with heap := s.heap.insert s.next v, next := s.next + 1 } new (k s.next)
  | .vis (.readStart _) k => turn ct t s new (k ())
  | .vis (.readFinish l) k => get l fun v => turn ct t s new (k v)
  | .vis (.writeStart _) k => turn ct t s new (k ())
  | .vis (.writeFinish l v) k => get l fun _ => turn ct t (set l v) new (k ())
  | .vis (.atomicRead l) k => get l fun v => turn ct t s new (k v)
  | .vis (.atomicWrite l v) k => get l fun _ => turn ct t (set l v) new (k ())
  | .vis (.cas l a b) k => get l fun v =>
    if Val.beq v a then turn ct t (set l b) new (k true) else turn ct t s new (k false)
  | .vis (.rmw l f) k => get l fun v => match f v with
    | some (v', r) => turn ct t (set l v') new (k r)
    | none => (s, new, .wait fun _ => e)
  | .vis (.tid _) k => turn ct t s new (k t)
  | .vis (.call id env args _) k => match ct id with
    | some f => turn ct t s new ((f env args).bind k)
    | none => (s, new, .stuck ("no code " ++ id))
  | .vis (.spawn id env) k => match ct id with
    | some f => turn ct t s (new.push (f env [])) (k ())
    | none => (s, new, .stuck ("no code " ++ id))
  | .vis (.extStart "name" [.loc x, .loc a] _) k =>
    turn ct t { s with names := s.names.insert x (s.at a) } new (k (0 : Nat))
  | .vis (.extStart "dev" _ _) k => turn ct t s new (k (if s.dev then 1 else 0 : Nat))
  | .vis (.expose _) k => turn ct t s new (k ())
  | .vis (.registerCb _) k => turn ct t s new (k ())
  | .vis (.extStart f _ _) _ => (s, new, .stuck ("call of " ++ f))
  | .vis (.extWait _) k => turn ct t s new (k ())
  | .vis (.extRet _ _ _) k => turn ct t s new (k .unit)
  | .vis _ _ => (s, new, .stuck "a step that is not run")

/-- Numbers the threads that a turn started. -/
def started : State × Array Expr × Stop → State × Array (Nat × Expr) × Stop
  | (s, new, r) => ({ s with threads := s.threads + new.size },
      new.mapIdx fun i e => (2 * (s.threads + i + 1), e), r)

/-- The threads with their numbers, the main one first. -/
partial def run (ct : CodeTable) (s : State) (ts : Array (Nat × Expr)) (i : Nat)
    (fuel : Nat) : Stop :=
  if fuel = 0 then .stuck "does not end" else
  if h : i < ts.size then
    match started (turn ct ts[i].1 s #[] ts[i].2) with
    | (s, new, Stop.wait k) => run ct s (ts.set i (ts[i].1, k ()) ++ new) (i + 1) (fuel - 1)
    | (s, new, .done v) =>
      if i = 0 then .done v else run ct s (ts.eraseIdx i ++ new) i (fuel - 1)
    | (_, _, r) => r
  else run ct s ts 0 (fuel - 1)

/-- A number, or text. -/
def show_ : Val → String
  | .bits _ b => toString b.toInt
  | .arr xs => (Codec.decode (.arr xs) : Option Str).elim "?" fun s =>
    String.fromUTF8! ⟨(s.bytes.map fun b => b.bv.toNat.toUInt8).toArray⟩
  | _ => "?"

def report (case : String) (dev : Bool) (ct : CodeTable) (e : Expr) : IO Unit :=
  match run ct { dev } #[(0, e)] 0 10000000 with
  | .done v => IO.println s!"{case}: OK {show_ v}"
  | .trap m => IO.println s!"{case}: TRAP {m}"
  | .stuck w => IO.println s!"{case}: STUCK {w}"
  | .wait _ => IO.println s!"{case}: ?"

end HeapExec
