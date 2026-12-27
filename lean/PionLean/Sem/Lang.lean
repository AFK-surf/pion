/-
Operational semantics and Iris `Language` instance for Pion over Aeneas ITrees.

Trust assumptions for C interop:
- Foreign C code synchronizes its own accesses to exposed cells with Pion threads;
  Pion-to-Pion non-atomic races on exposed cells remain detected via the two-step
  `readStart`/`readFinish`/`writeStart`/`writeFinish` lock protocol.
- Foreign C background threads may mutate exposed cells at any time, so reading an
  exposed cell yields an arbitrary shape-valid exposed value and CAS on an exposed
  cell may nondeterministically succeed or fail. Background `atomicRead`/`cas`
  nondeterminism covers only already-exposed cells (`exposed = true`); objects newly
  allocated and published by C outside the FFI boundary are introduced only at
  external call/callback boundaries (`ExtHeapRel`/`ExtRetHeapRel`), not during
  background Pion-side reads or CASes. For the same reason, exposed cell contents
  are NOT recorded in `PionState.trace` (a snapshot would carry no lasting guarantee
  once C can mutate the cell concurrently).
- Foreign C code is trusted to respect the declared `shape` predicates, `retOk`
  return predicates, and `readOnly` lends (not mutating read-only lent cells);
  moreover, total-correctness (`TWP`) rules for external calls apply only to C calls
  guaranteed to return (non-returning C calls must use `extNoRetE` under `WP`).
- Raw `extRetE` must only be used paired with a preceding `extStart` (as in `extE`
  and `extT`), never invoked standalone.
- One-shot `lend` buffers assume C does not retain pointers past the call's return:
  C may return a lent pointer directly from `extRet` (e.g. `memcpy` returning `dst`),
  but lent locations must NOT be written into exposed cells or other writable lent
  cells (`v2.allLocs (isExposed h2)` in `ExtRetHeapRel`), and an external function
  annotated with `lend` must NOT pass any lent pointer as an argument to any Pion
  callback before returning (`extWait_cb_step` requires all callback arguments to be
  exposed); external functions that need to pass pointers into callbacks must use
  `expose`. The default FFI mechanism remains permanent `expose` unless the
  extractor emits `lend` for an explicitly annotated external function.
- External call trace events `.call cid fnName args lent` and `.ret cid ret lentOut`
  record the heap values of lent cells (in `lend` order) at call entry and return.
- Intentional panics (`FailKind.panic`) step once to record `.abort msg` in
  `PionState.trace` and then enter `ITree.div` (not stuck), so `NotStuck` means
  absence of undefined behavior (`FailKind.ub` remains stuck).
-/

import Aeneas.Data.Coinductive.Effect
import Aeneas.Data.Coinductive.ITree
import Iris.ProgramLogic.Language
import Iris.ProgramLogic.Atomic
import Std.Data.ExtTreeMap
import PionLean.Sem.Value

namespace PionLean.Sem

open Aeneas.Data.Coinductive
open Iris.ProgramLogic Iris.ProgramLogic.Language
open Iris.Std

/-! ## 1. Effect signature `PionE : Effect.{0}` and core expression constructors -/

/-- First-order effect inputs for Pion computations. -/
inductive PionE.I : Type 0 where
  | fail (fk : FailKind)
  | alloc (v : Val)
  | readStart (l : Loc)
  | readFinish (l : Loc)
  | writeStart (l : Loc)
  | writeFinish (l : Loc) (v : Val)
  | atomicRead (l : Loc)
  | atomicWrite (l : Loc) (v : Val)
  | cas (l : Loc) (expected desired : Val)
  | expose (entries : List (Loc × (Val → Prop)))
  | extStart (fnName : String) (args : List Val) (lend : List LendSpec)
  | extWait
  | extRet (cid : CallId) (lend : List LendSpec) (retOk : ExpRel → Val → Prop)
  | checkRet (retShape : ExpRel → Val → Prop) (v : Val)
  | registerCb (cb : CallbackEntry)
  | extCbLoop (cb : CallbackEntry)
  | call (id : ClosId) (env args : List Val)
  | spawn (id : ClosId) (env : List Val)
  | choose (P : Val → Prop)

/-- Output type for each Pion effect input. -/
@[reducible]
def PionE.O : PionE.I → Type 0
  | .fail _ => PEmpty
  | .alloc _ => Loc
  | .readStart _ => Unit
  | .readFinish _ => Val
  | .writeStart _ => Unit
  | .writeFinish _ _ => Unit
  | .atomicRead _ => Val
  | .atomicWrite _ _ => Unit
  | .cas _ _ _ => Bool
  | .expose _ => Unit
  | .extStart _ _ _ => CallId
  | .extWait => Unit
  | .extRet _ _ _ => Val
  | .checkRet _ _ => Unit
  | .registerCb _ => Unit
  | .extCbLoop _ => PEmpty
  | .call _ _ _ => Val
  | .spawn _ _ => Unit
  | .choose _ => Val

@[implicit_reducible]
def PionE : Effect.{0} where
  I := PionE.I
  O := PionE.O

/-- Typed Pion computation over the `PionE` effect signature. -/
abbrev PionM (α : Type 0) : Type 0 := ITree PionE α

/-- Monomorphic expression type instantiated into Iris `Language`. -/
abbrev Expr : Type 0 := PionM Val

/-- Linked closure code table carried immutably in the machine state. -/
def CodeTable : Type 0 := ClosId → Option (List Val → List Val → Expr)

instance : Inhabited CodeTable := ⟨fun _ => none⟩

/-- Module-composition relation on code tables. -/
def CodeTable.Extends (ct_sub ct_full : CodeTable) : Prop :=
  ∀ id body, ct_sub id = some body → ct_full id = some body

/-! ### Primitive expressions (`Expr = PionM Val`) -/

def failE (fk : FailKind) : Expr := ITree.vis (.fail fk) PEmpty.elim
def panicE (msg : String) : Expr := failE (.panic msg)
def ubE (k : UBKind) : Expr := failE (.ub k)

def allocE (v : Val) : Expr := ITree.vis (.alloc v) (fun l => ITree.ret (.loc l))

def readStartE (l : Loc) : Expr := ITree.vis (.readStart l) (fun _ => ITree.ret .unit)
def readFinishE (l : Loc) : Expr := ITree.vis (.readFinish l) ITree.ret

/-- Non-atomic heap read: two-step start/finish on ALL cells (unexposed and exposed)
    so concurrent Pion-to-Pion writes race and get stuck. -/
def readE (l : Loc) : Expr :=
  ITree.vis (.readStart l) fun _ => ITree.vis (.readFinish l) ITree.ret

def writeStartE (l : Loc) : Expr := ITree.vis (.writeStart l) (fun _ => ITree.ret .unit)
def writeFinishE (l : Loc) (v : Val) : Expr :=
  ITree.vis (.writeFinish l v) (fun _ => ITree.ret .unit)

/-- Non-atomic heap write: two-step start/finish on ALL cells (unexposed and exposed)
    so concurrent Pion-to-Pion accesses race and get stuck. -/
def writeE (l : Loc) (v : Val) : Expr :=
  ITree.vis (.writeStart l) fun _ => ITree.vis (.writeFinish l v) fun _ => ITree.ret .unit

/-- Single-step atomic heap operations. -/
def atomicReadE (l : Loc) : Expr := ITree.vis (.atomicRead l) ITree.ret
def atomicWriteE (l : Loc) (v : Val) : Expr :=
  ITree.vis (.atomicWrite l v) (fun _ => ITree.ret .unit)
def casE (l : Loc) (expected desired : Val) : Expr :=
  ITree.vis (.cas l expected desired) (fun b => ITree.ret (.bool b))

/-- Atomically expose a batch of heap cells with their shape predicates;
    all locations reachable from their current values must already be exposed
    or included in the batch. -/
def exposeManyE (entries : List (Loc × (Val → Prop))) : Expr :=
  ITree.vis (.expose entries) (fun _ => ITree.ret .unit)

/-- Expose a single heap cell `l` with shape predicate `shape`. -/
def exposeE (l : Loc) (shape : Val → Prop) : Expr :=
  exposeManyE [(l, shape)]

/-- Wait phase of an external call during which synchronous callbacks may run. -/
def extWaitE : Expr := ITree.vis .extWait (fun _ => ITree.ret .unit)

/-- Atomic return phase of an external call: releases lent cells, applies C heap
    changes (including newly allocated exposed objects), checks `retOk`, and
    appends `.ret cid v lentOut` to `PionState.trace`. -/
def extRetE (cid : CallId) (lend : List LendSpec := [])
    (retOk : ExpRel → Val → Prop := fun _ _ => True) : Expr :=
  ITree.vis (.extRet cid lend retOk) ITree.ret

/-- Check that a callback's return value satisfies `retShape` under `isExposedSub`
    and has all locations exposed. -/
def checkRetE (retShape : ExpRel → Val → Prop) (v : Val) : Expr :=
  ITree.vis (.checkRet retShape v) (fun _ => ITree.ret .unit)

/-- Full returning external call: atomic `extStart` (records `.call`), callback
    window `extWait`, and atomic `extRet` (records `.ret`). -/
def extE (fnName : String) (args : List Val)
    (retOk : ExpRel → Val → Prop := fun _ _ => True)
    (lend : List LendSpec := []) : Expr :=
  ITree.vis (.extStart fnName args lend) fun cid =>
    (extWaitE).bind fun _ => extRetE cid lend retOk

/-- Non-returning external call (e.g., `exit` or infinite wait): records
    `.call cid fnName args` atomically, allows synchronous callbacks during
    `extWaitE`, and then enters `ITree.div` without returning. -/
def extNoRetE (fnName : String) (args : List Val)
    (lend : List LendSpec := []) : Expr :=
  ITree.vis (.extStart fnName args lend) fun _ =>
    (extWaitE).bind fun _ => ITree.div

/-- Background external driver thread forked when registering an `#any_thread` callback. -/
def extDriverE (cb : CallbackEntry) : Expr :=
  ITree.vis (.extCbLoop cb) PEmpty.elim

/-- Register a Pion closure as a C-callable callback (`anyThread = false` for
    synchronous `extWait` callbacks; `anyThread = true` forks an external driver).
    Requires `id` to be linked in `PionState.ct`, otherwise stuck. -/
def registerCbE (id : ClosId) (env : List Val)
    (argShape : ExpRel → List Val → Prop) (retShape : ExpRel → Val → Prop)
    (anyThread : Bool := false) : Expr :=
  ITree.vis (.registerCb ⟨id, env, argShape, retShape, anyThread⟩) (fun _ => ITree.ret .unit)

def callE (id : ClosId) (env args : List Val) : Expr :=
  ITree.vis (.call id env args) ITree.ret
def spawnE (id : ClosId) (env : List Val) : Expr :=
  ITree.vis (.spawn id env) (fun _ => ITree.ret .unit)

/-- Internal nondeterministic choice of a value satisfying `P`: leaves heap and
    trace unchanged, opens no callback window, and gets stuck if `P` is empty. -/
def chooseE (P : Val → Prop) : Expr :=
  ITree.vis (.choose P) ITree.ret

/-! ### Typed `PionM` combinators, typed `extT`, and unified integer division/remainder -/

def failM {α : Type 0} (fk : FailKind) : PionM α := ITree.vis (.fail fk) PEmpty.elim
def panicM {α : Type 0} (msg : String) : PionM α := failM (.panic msg)
def ubM {α : Type 0} (k : UBKind) : PionM α := failM (.ub k)

/-- Typed external call returning a value decodable as `α` and satisfying
    `Codec.retOk α` against the post-call exposure relation. -/
def extT (α : Type 0) [Codec α] (fnName : String) (args : List Val)
    (lend : List LendSpec := []) : PionM α :=
  ITree.vis (.extStart fnName args lend) fun cid =>
    (extWaitE).bind fun _ =>
      ITree.vis (.extRet cid lend (Codec.retOk α)) fun v =>
        match Codec.decode (α := α) v with
        | some a => pure a
        | none => ubM .typeError

/-- General coinductive loop over `PionM` (fuel-free, via `ITree.iter`). -/
def loopM {σ ρ : Type 0} (body : σ → PionM (σ ⊕ ρ)) (init : σ) : PionM ρ :=
  ITree.iter body init

/-- Unsigned fixed-width division: divisor `0` is `UBKind.divByZero`. -/
def uDiv {ty : Aeneas.Std.UScalarTy} (x y : Aeneas.Std.UScalar ty) :
    PionM (Aeneas.Std.UScalar ty) :=
  if y.bv == 0 then ubM .divByZero
  else pure ⟨BitVec.udiv x.bv y.bv⟩

/-- Unsigned fixed-width remainder: divisor `0` is `UBKind.divByZero`. -/
def uRem {ty : Aeneas.Std.UScalarTy} (x y : Aeneas.Std.UScalar ty) :
    PionM (Aeneas.Std.UScalar ty) :=
  if y.bv == 0 then ubM .divByZero
  else pure ⟨BitVec.umod x.bv y.bv⟩

/-- Signed fixed-width division: divisor `0` is `UBKind.divByZero`;
    `MIN / -1` is `UBKind.divOverflow`. -/
def iDiv {ty : Aeneas.Std.IScalarTy} (x y : Aeneas.Std.IScalar ty) :
    PionM (Aeneas.Std.IScalar ty) :=
  if y.bv == 0 then ubM .divByZero
  else if x.bv == BitVec.intMin ty.numBits && y.bv == BitVec.allOnes ty.numBits then
    ubM .divOverflow
  else pure ⟨BitVec.sdiv x.bv y.bv⟩

/-- Signed fixed-width remainder: divisor `0` is `UBKind.divByZero`;
    `MIN % -1` is `UBKind.divOverflow`. -/
def iRem {ty : Aeneas.Std.IScalarTy} (x y : Aeneas.Std.IScalar ty) :
    PionM (Aeneas.Std.IScalar ty) :=
  if y.bv == 0 then ubM .divByZero
  else if x.bv == BitVec.intMin ty.numBits && y.bv == BitVec.allOnes ty.numBits then
    ubM .divOverflow
  else pure ⟨BitVec.srem x.bv y.bv⟩

abbrev divI8  := @iDiv .I8
abbrev remI8  := @iRem .I8
abbrev divU8  := @uDiv .U8
abbrev remU8  := @uRem .U8
abbrev divI32 := @iDiv .I32
abbrev remI32 := @iRem .I32
abbrev divU32 := @uDiv .U32
abbrev remU32 := @uRem .U32
abbrev divI64 := @iDiv .I64
abbrev remI64 := @iRem .I64
abbrev divU64 := @uDiv .U64
abbrev remU64 := @uRem .U64

/-- Lift a typed `PionM α` into `Expr = PionM Val` via `Codec α`. -/
def liftVal {α : Type 0} [Codec α] (m : PionM α) : Expr :=
  m.bind (fun a => ITree.ret (Codec.encode a))

/-! ### `ITree` unfolding and bind helper lemmas -/

@[simp] theorem unfold_ret {E : Effect.{0}} {R : Type 0} (r : R) :
    (ITree.ret (E := E) r).unfold = ITreeF.ret r :=
  Aeneas.Data.Coinductive.unfold_ret r

@[simp] theorem unfold_vis {E : Effect.{0}} {R : Type 0} (i : E.I) (k : E.O i → ITree E R) :
    (ITree.vis (E := E) i k).unfold = ITreeF.vis i k :=
  Aeneas.Data.Coinductive.unfold_vis i k

@[simp] theorem unfold_div {E : Effect.{0}} {R : Type 0} :
    (ITree.div (E := E) (R := R)).unfold = ITreeF.div :=
  Aeneas.Data.Coinductive.unfold_tau

theorem ITree.vis_inj {E : Effect.{0}} {R : Type 0} {i₁ i₂ : E.I}
    {k₁ : E.O i₁ → ITree E R} {k₂ : E.O i₂ → ITree E R}
    (h : ITree.vis i₁ k₁ = ITree.vis i₂ k₂) :
    ∃ (_hi : i₁ = i₂), HEq k₁ k₂ := by
  have hu := congrArg ITree.unfold h
  simp only [unfold_vis] at hu
  cases hu
  exact ⟨rfl, HEq.rfl⟩

theorem ITree.vis_ne_div {E : Effect.{0}} {R : Type 0} {i : E.I} {k : E.O i → ITree E R}
    (h : ITree.vis i k = ITree.div) : False := by
  have hu := congrArg ITree.unfold h
  simp only [unfold_vis, unfold_div] at hu
  cases hu

theorem ITree.ret_ne_vis {E : Effect.{0}} {R : Type 0} {r : R} {i : E.I} {k : E.O i → ITree E R}
    (h : ITree.ret r = ITree.vis i k) : False := by
  have hu := congrArg ITree.unfold h
  simp only [unfold_ret, unfold_vis] at hu
  cases hu

theorem ITree.ret_ne_div {E : Effect.{0}} {R : Type 0} {r : R}
    (h : ITree.ret (E := E) r = ITree.div) : False := by
  have hu := congrArg ITree.unfold h
  simp only [unfold_ret, unfold_div] at hu
  cases hu

theorem itree_ret_bind {E : Effect.{0}} {α β : Type 0} (a : α) (f : α → ITree E β) :
    (ITree.ret a).bind f = f a := Aeneas.Data.Coinductive.itree_ret_bind a f

theorem itree_vis_bind {E : Effect.{0}} {α β : Type 0}
    (i : E.I) (k : E.O i → ITree E α) (f : α → ITree E β) :
    (ITree.vis i k).bind f = ITree.vis i (fun o => (k o).bind f) :=
  Aeneas.Data.Coinductive.itree_vis_bind i k f

theorem itree_div_bind {E : Effect.{0}} {α β : Type 0} (f : α → ITree E β) :
    (ITree.div (E := E) (R := α)).bind f = ITree.div :=
  Aeneas.Data.Coinductive.itree_div_bind f

theorem itree_bind_assoc {E : Effect.{0}} {α β γ : Type 0}
    (m : ITree E α) (f : α → ITree E β) (g : β → ITree E γ) :
    (m.bind f).bind g = m.bind (fun a => (f a).bind g) :=
  bind_assoc m f g

theorem liftVal_pure {α : Type 0} [Codec α] (a : α) :
    liftVal (pure a) = ITree.ret (Codec.encode a) :=
  itree_ret_bind a _

theorem liftVal_fail {α : Type 0} [Codec α] (fk : FailKind) :
    liftVal (failM (α := α) fk) = failE fk := by
  unfold liftVal failM failE
  change (ITree.vis (E := PionE) (.fail fk) (fun x : PionE.O (.fail fk) => PEmpty.elim x)).bind _ = _
  rw [itree_vis_bind]
  congr 1; funext x; exact PEmpty.elim x

theorem liftVal_bind {α β : Type 0} [Codec α] [Codec β]
    (m : PionM α) (f : α → PionM β) :
    liftVal (m >>= f) =
      (liftVal m).bind fun v =>
        match Codec.decode (α := α) v with
        | some a => liftVal (f a)
        | none => ubE .typeError := by
  unfold liftVal
  change (m.bind f).bind (fun b => ITree.ret (Codec.encode b)) =
    (m.bind (fun a => ITree.ret (Codec.encode a))).bind _
  rw [itree_bind_assoc, itree_bind_assoc]
  congr 1; funext a
  rw [itree_ret_bind, Codec.decode_encode]

/-! ## 2. Machine state: heap cells, exposure/lend relations, trace, callbacks, code table -/

/-- Active non-atomic access state on a heap cell (applies to BOTH unexposed and
    exposed cells for Pion-to-Pion race detection, and to lent cells during `ext`).
    `reading n` represents `n + 1` concurrent non-atomic readers. -/
inductive LockState : Type 0 where
  | idle
  | reading (extraReaders : Nat)
  | writing
  deriving DecidableEq, Repr

/-- Physical heap cell recording current value, non-atomic lock state, whether
    it has been exposed to foreign C code, and its shape invariant when exposed. -/
structure Cell : Type 0 where
  val : Val
  lock : LockState := .idle
  exposed : Bool := false
  shape : Val → Prop := fun _ => True

/-- Finite `Nat`-keyed map backed by `Std.ExtTreeMap`. -/
abbrev PionMapF (V : Type 0) := Std.ExtTreeMap Nat V Ord.compare

/-- Physical machine state. Observations in `Language` remain `Empty`; external
    events and panic aborts live in `trace`, and synchronous C callbacks live in
    `callbacks`. -/
structure PionState : Type 0 where
  heap : PionMapF Cell := ∅
  trace : Trace := []
  callbacks : List CallbackEntry := []
  ct : CodeTable := fun _ => none

/-- `l` is allocated in `h` and marked exposed to C. -/
def isExposed (h : PionMapF Cell) (l : Loc) : Prop :=
  ∃ c : Cell, Iris.Std.get? h l = some c ∧ c.exposed = true

/-- `l` is allocated in `h`, marked exposed to C, and has exact shape predicate `sh`. -/
def isExposedWith (h : PionMapF Cell) (l : Loc) (sh : Val → Prop) : Prop :=
  ∃ c : Cell, Iris.Std.get? h l = some c ∧ c.exposed = true ∧ c.shape = sh

/-- `l` is allocated in `h`, marked exposed to C, and its shape implies `sh`.
    Used for C-boundary return/callback predicates so a cell exposed with a stronger
    shape (e.g. `byteArrayShape 16`) can legally satisfy a weaker shape (e.g. `List U8`). -/
def isExposedSub (h : PionMapF Cell) (l : Loc) (sh : Val → Prop) : Prop :=
  ∃ c : Cell, Iris.Std.get? h l = some c ∧ c.exposed = true ∧ ∀ v, c.shape v → sh v

/-- Combined exposure-or-lent relation at `extRet`:
    - Exposed cells satisfy `isExposedSub h l sh` (`c.exposed = true ∧ ∀ v, c.shape v → sh v`).
    - Lent cells satisfy `sh c.val` for their post-return value `c.val`. -/
def extRetExpRel (lend : List LendSpec) (h : PionMapF Cell) : ExpRel :=
  fun l sh =>
    isExposedSub h l sh ∨
    (l ∈ lend.map LendSpec.loc ∧ ∃ c : Cell, Iris.Std.get? h l = some c ∧ sh c.val)

/-- Snapshot the current heap values of all cells in `lend` (in `lend` order)
    for `.call` / `.ret` trace events. -/
def lendVals (h : PionMapF Cell) (lend : List LendSpec) : List Val :=
  lend.map fun s =>
    match Iris.Std.get? h s.loc with
    | some c => c.val
    | none => .unit

theorem lendVals_length (h : PionMapF Cell) (lend : List LendSpec) :
    (lendVals h lend).length = lend.length :=
  List.length_map _

theorem isExposed_of_isExposedWith {h : PionMapF Cell} {l : Loc} {sh : Val → Prop}
    (hwe : isExposedWith h l sh) : isExposed h l := by
  obtain ⟨c, hc, hexp, _⟩ := hwe
  exact ⟨c, hc, hexp⟩

theorem isExposed_of_isExposedSub {h : PionMapF Cell} {l : Loc} {sh : Val → Prop}
    (hsub : isExposedSub h l sh) : isExposed h l := by
  obtain ⟨c, hc, hexp, _⟩ := hsub
  exact ⟨c, hc, hexp⟩

theorem isExposedSub_of_isExposedWith {h : PionMapF Cell} {l : Loc} {sh : Val → Prop}
    (hwe : isExposedWith h l sh) : isExposedSub h l sh := by
  obtain ⟨c, hc, hexp, rfl⟩ := hwe
  exact ⟨c, hc, hexp, fun _ hv => hv⟩

theorem isExposedSub_mono {h : PionMapF Cell} {l : Loc} {sh1 sh2 : Val → Prop}
    (hsub : isExposedSub h l sh1) (himp : ∀ v, sh1 v → sh2 v) : isExposedSub h l sh2 := by
  obtain ⟨c, hc, hexp, h1⟩ := hsub
  exact ⟨c, hc, hexp, fun v hv => himp v (h1 v hv)⟩

/-- Batch-apply exposure and shape predicates to every `(l, sh)` in `entries`. -/
def applyExpose (h : PionMapF Cell) (entries : List (Loc × (Val → Prop))) : PionMapF Cell :=
  entries.foldl (fun acc kv =>
    match Iris.Std.get? acc kv.1 with
    | some c => Iris.Std.insert acc kv.1 { c with exposed := true, shape := kv.2 }
    | none => acc) h

theorem get?_applyExpose_not_mem (h : PionMapF Cell) (entries : List (Loc × (Val → Prop)))
    (l : Loc) (hnot : l ∉ entries.map Prod.fst) :
    Iris.Std.get? (applyExpose h entries) l = Iris.Std.get? h l := by
  unfold applyExpose
  induction entries generalizing h with
  | nil => rfl
  | cons hd tl ih =>
    simp only [List.map_cons, List.mem_cons, not_or] at hnot
    simp only [List.foldl_cons]
    rw [ih _ hnot.2]
    cases Iris.Std.get? h hd.1 with
    | none => rfl
    | some c =>
      dsimp only
      rw [LawfulPartialMap.get?_insert_ne (Ne.symm hnot.1)]

theorem get?_applyExpose_mem (h : PionMapF Cell) (entries : List (Loc × (Val → Prop)))
    (hnd : (entries.map Prod.fst).Nodup) {l : Loc} {sh : Val → Prop}
    (hmem : (l, sh) ∈ entries) {c : Cell} (hget : Iris.Std.get? h l = some c) :
    Iris.Std.get? (applyExpose h entries) l = some { c with exposed := true, shape := sh } := by
  unfold applyExpose
  induction entries generalizing h with
  | nil => cases hmem
  | cons hd tl ih =>
    simp only [List.map_cons, List.nodup_cons] at hnd
    simp only [List.foldl_cons]
    rcases List.mem_cons.mp hmem with rfl | htl
    · rw [hget]
      dsimp only
      exact (get?_applyExpose_not_mem
        (Iris.Std.insert h l { c with exposed := true, shape := sh }) tl l hnd.1).trans
        (LawfulPartialMap.get?_insert_eq rfl)
    · have hne : hd.1 ≠ l := fun heq =>
        hnd.1 (List.mem_map.mpr ⟨(l, sh), htl, heq.symm⟩)
      cases Iris.Std.get? h hd.1 with
      | none => exact ih h hnd.2 htl hget
      | some c0 =>
        exact ih _ hnd.2 htl (by rw [LawfulPartialMap.get?_insert_ne hne, hget])

theorem isExposed_applyExpose_of_old {h : PionMapF Cell} {entries : List (Loc × (Val → Prop))}
    (hnd : (entries.map Prod.fst).Nodup)
    (hall : ∀ l sh, (l, sh) ∈ entries → ∃ c, Iris.Std.get? h l = some c)
    {l : Loc} (hold : isExposed h l) :
    isExposed (applyExpose h entries) l := by
  by_cases hmem : l ∈ entries.map Prod.fst
  · obtain ⟨⟨l', sh⟩, hmem', rfl⟩ := List.mem_map.mp hmem
    obtain ⟨c, hc⟩ := hall l' sh hmem'
    exact ⟨{ c with exposed := true, shape := sh },
      get?_applyExpose_mem h entries hnd hmem' hc, rfl⟩
  · obtain ⟨c, hc, hexp⟩ := hold
    exact ⟨c, by rw [get?_applyExpose_not_mem h entries l hmem, hc], hexp⟩

theorem isExposed_applyExpose_iff {h : PionMapF Cell} {entries : List (Loc × (Val → Prop))}
    (hnd : (entries.map Prod.fst).Nodup)
    (hall : ∀ l sh, (l, sh) ∈ entries → ∃ c, Iris.Std.get? h l = some c)
    (l : Loc) :
    isExposed (applyExpose h entries) l ↔ isExposed h l ∨ l ∈ entries.map Prod.fst := by
  constructor
  · intro hexp
    by_cases hmem : l ∈ entries.map Prod.fst
    · exact Or.inr hmem
    · left
      obtain ⟨c, hc, he⟩ := hexp
      rw [get?_applyExpose_not_mem h entries l hmem] at hc
      exact ⟨c, hc, he⟩
  · rintro (hold | hmem)
    · exact isExposed_applyExpose_of_old hnd hall hold
    · obtain ⟨⟨l', sh⟩, hmem', rfl⟩ := List.mem_map.mp hmem
      obtain ⟨c, hc⟩ := hall l' sh hmem'
      exact ⟨{ c with exposed := true, shape := sh },
        get?_applyExpose_mem h entries hnd hmem' hc, rfl⟩

/-- Acquire read or write locks on every cell in `lend` at `extStart`. -/
def acquireLend (h : PionMapF Cell) (lend : List LendSpec) : PionMapF Cell :=
  lend.foldl (fun acc s =>
    match Iris.Std.get? acc s.loc with
    | some c =>
      let lk' := match s.mode with
        | .readOnly =>
          match c.lock with
          | .idle => .reading 0
          | .reading n => .reading (n + 1)
          | .writing => .writing
        | .readWrite => .writing
      Iris.Std.insert acc s.loc { c with lock := lk' }
    | none => acc) h

theorem get?_acquireLend_not_mem (h : PionMapF Cell) (lend : List LendSpec)
    (l : Loc) (hnot : l ∉ lend.map LendSpec.loc) :
    Iris.Std.get? (acquireLend h lend) l = Iris.Std.get? h l := by
  unfold acquireLend
  induction lend generalizing h with
  | nil => rfl
  | cons hd tl ih =>
    simp only [List.map_cons, List.mem_cons, not_or] at hnot
    simp only [List.foldl_cons]
    rw [ih _ hnot.2]
    cases Iris.Std.get? h hd.loc with
    | none => rfl
    | some c =>
      dsimp only
      rw [LawfulPartialMap.get?_insert_ne (Ne.symm hnot.1)]

theorem get?_acquireLend_mem (h : PionMapF Cell) (lend : List LendSpec)
    (hnd : (lend.map LendSpec.loc).Nodup) {s : LendSpec}
    (hmem : s ∈ lend) {c : Cell} (hget : Iris.Std.get? h s.loc = some c) :
    Iris.Std.get? (acquireLend h lend) s.loc = some { c with
      lock := match s.mode with
        | .readOnly => match c.lock with
          | .idle => .reading 0
          | .reading n => .reading (n + 1)
          | .writing => .writing
        | .readWrite => .writing } := by
  unfold acquireLend
  induction lend generalizing h with
  | nil => cases hmem
  | cons hd tl ih =>
    simp only [List.map_cons, List.nodup_cons] at hnd
    simp only [List.foldl_cons]
    rcases List.mem_cons.mp hmem with rfl | htl
    · rw [hget]
      dsimp only
      exact (get?_acquireLend_not_mem _ tl s.loc hnd.1).trans
        (LawfulPartialMap.get?_insert_eq rfl)
    · have hne : hd.loc ≠ s.loc := fun heq =>
        hnd.1 (List.mem_map.mpr ⟨s, htl, heq.symm⟩)
      cases Iris.Std.get? h hd.loc with
      | none => exact ih h hnd.2 htl hget
      | some c0 =>
        exact ih _ hnd.2 htl (by rw [LawfulPartialMap.get?_insert_ne hne, hget])

theorem isExposed_acquireLend_iff {h : PionMapF Cell} {lend : List LendSpec}
    (hnd : (lend.map LendSpec.loc).Nodup)
    (hall : ∀ s ∈ lend, ∃ c, Iris.Std.get? h s.loc = some c ∧ c.exposed = false)
    (l : Loc) :
    isExposed (acquireLend h lend) l ↔ isExposed h l := by
  by_cases hmem : l ∈ lend.map LendSpec.loc
  · obtain ⟨s, hs, rfl⟩ := List.mem_map.mp hmem
    obtain ⟨c, hc, hexp⟩ := hall s hs
    have hg := get?_acquireLend_mem h lend hnd hs hc
    constructor
    · rintro ⟨c', hc', he'⟩; rw [hg] at hc'; cases hc'; dsimp at he'; rw [hexp] at he'; cases he'
    · rintro ⟨c', hc', he'⟩; rw [hc] at hc'; cases hc'; rw [hexp] at he'; cases he'
  · have hg := get?_acquireLend_not_mem h lend l hmem
    constructor
    · rintro ⟨c, hc, he⟩; rw [hg] at hc; exact ⟨c, hc, he⟩
    · rintro ⟨c, hc, he⟩; exact ⟨c, by rw [hg, hc], he⟩

/-- Foreign-code heap transition relation:
    - Fresh unallocated locations (`h1[l] = none`) may stay `none` OR be allocated
      by C as newly exposed idle cells satisfying their own shape & exposure closure.
    - Existing exposed cells preserve their `lock`, `exposed = true`, and `shape`,
      while `val` may change to any shape-valid value exposed in `h2`.
    - Existing unexposed cells are untouched. -/
def ExtHeapRel (h1 h2 : PionMapF Cell) : Prop :=
  ∀ l : Loc,
    match Iris.Std.get? h1 l with
    | none =>
      Iris.Std.get? h2 l = none ∨
      ∃ c2 : Cell, Iris.Std.get? h2 l = some c2 ∧
        c2.exposed = true ∧ c2.lock = .idle ∧
        c2.shape c2.val ∧ c2.val.allLocs (isExposed h2)
    | some c1 =>
      if c1.exposed then
        ∃ v2 : Val, c1.shape v2 ∧ v2.allLocs (isExposed h2) ∧
          Iris.Std.get? h2 l = some { c1 with val := v2 }
      else
        Iris.Std.get? h2 l = some c1

/-- Combined return heap transition for `extRet`: applies `ExtHeapRel` on all
    non-lent locations, and unlocks every lent location (keeping `readOnly`
    values unchanged; replacing `readWrite` values with arbitrary shape-valid
    values whose locations are all exposed in `h2`). -/
def ExtRetHeapRel (lend : List LendSpec) (h1 h2 : PionMapF Cell) : Prop :=
  ∀ l : Loc,
    (∀ s ∈ lend, s.loc = l →
      ∃ c1 : Cell, Iris.Std.get? h1 l = some c1 ∧ c1.exposed = false ∧
        match s.mode with
        | .readOnly =>
          (c1.lock = .reading 0 ∧ Iris.Std.get? h2 l = some { c1 with lock := .idle }) ∨
          (∃ n, c1.lock = .reading (n + 1) ∧ Iris.Std.get? h2 l = some { c1 with lock := .reading n })
        | .readWrite =>
          c1.lock = .writing ∧
          ∃ v2 : Val, s.shape v2 ∧ v2.allLocs (isExposed h2) ∧
            Iris.Std.get? h2 l = some { c1 with val := v2, lock := .idle }) ∧
    (l ∉ lend.map LendSpec.loc →
      match Iris.Std.get? h1 l with
      | none =>
        Iris.Std.get? h2 l = none ∨
        ∃ c2 : Cell, Iris.Std.get? h2 l = some c2 ∧
          c2.exposed = true ∧ c2.lock = .idle ∧
          c2.shape c2.val ∧ c2.val.allLocs (isExposed h2)
      | some c1 =>
        if c1.exposed then
          ∃ v2 : Val, c1.shape v2 ∧ v2.allLocs (isExposed h2) ∧
            Iris.Std.get? h2 l = some { c1 with val := v2 }
        else
          Iris.Std.get? h2 l = some c1)

theorem ExtHeapRel.isExposed_mono {h1 h2 : PionMapF Cell} (hrel : ExtHeapRel h1 h2)
    {l : Loc} (hl : isExposed h1 l) : isExposed h2 l := by
  obtain ⟨c1, hg1, hexp1⟩ := hl
  have hr := hrel l
  rw [hg1] at hr
  simp only [hexp1, ↓reduceIte] at hr
  obtain ⟨v2, _, _, hg2⟩ := hr
  exact ⟨{ c1 with val := v2, exposed := true }, hg2, rfl⟩

theorem ExtHeapRel.isExposedWith_mono {h1 h2 : PionMapF Cell} (hrel : ExtHeapRel h1 h2)
    {l : Loc} {sh : Val → Prop} (hl : isExposedWith h1 l sh) : isExposedWith h2 l sh := by
  obtain ⟨c1, hg1, hexp1, hsh1⟩ := hl
  have hr := hrel l
  rw [hg1] at hr
  simp only [hexp1, ↓reduceIte] at hr
  obtain ⟨v2, _, _, hg2⟩ := hr
  exact ⟨{ c1 with val := v2, exposed := true }, hg2, rfl, hsh1⟩

theorem ExtHeapRel.isExposedSub_mono {h1 h2 : PionMapF Cell} (hrel : ExtHeapRel h1 h2)
    {l : Loc} {sh : Val → Prop} (hl : isExposedSub h1 l sh) : isExposedSub h2 l sh := by
  obtain ⟨c1, hg1, hexp1, himp1⟩ := hl
  have hr := hrel l
  rw [hg1] at hr
  simp only [hexp1, ↓reduceIte] at hr
  obtain ⟨v2, _, _, hg2⟩ := hr
  exact ⟨{ c1 with val := v2, exposed := true }, hg2, rfl, himp1⟩

theorem ExtHeapRel.refl_of_wellExposed {h : PionMapF Cell}
    (hw : ∀ l c, Iris.Std.get? h l = some c → c.exposed = true →
      c.shape c.val ∧ c.val.allLocs (isExposed h)) :
    ExtHeapRel h h := by
  intro l
  cases hg : Iris.Std.get? h l with
  | none => left; rfl
  | some c =>
    cases hexp : c.exposed with
    | true =>
      simp only [hexp, ↓reduceIte]
      obtain ⟨hsh, hlocs⟩ := hw l c hg hexp
      exact ⟨c.val, hsh, hlocs, by cases c; dsimp at hexp; subst hexp; rfl⟩
    | false =>
      simp only [hexp, Bool.false_eq_true, ↓reduceIte]

theorem ExtRetHeapRel.isExposed_mono {lend : List LendSpec} {h1 h2 : PionMapF Cell}
    (hrel : ExtRetHeapRel lend h1 h2) {l : Loc} (hl : isExposed h1 l) : isExposed h2 l := by
  obtain ⟨c1, hg1, hexp1⟩ := hl
  obtain ⟨hlend, hother⟩ := hrel l
  by_cases hmem : l ∈ lend.map LendSpec.loc
  · obtain ⟨s, hs, rfl⟩ := List.mem_map.mp hmem
    obtain ⟨c1', hg1', hexp1', _⟩ := hlend s hs rfl
    rw [hg1] at hg1'; cases hg1'; rw [hexp1] at hexp1'; cases hexp1'
  · have hr := hother hmem
    rw [hg1] at hr
    simp only [hexp1, ↓reduceIte] at hr
    obtain ⟨v2, _, _, hg2⟩ := hr
    exact ⟨{ c1 with val := v2, exposed := true }, hg2, rfl⟩

theorem ExtRetHeapRel.nil_iff (h1 h2 : PionMapF Cell) :
    ExtRetHeapRel [] h1 h2 ↔ ExtHeapRel h1 h2 := by
  constructor
  · intro h l; exact (h l).2 (by simp)
  · intro h l; exact ⟨fun _ hs _ => (by cases hs), fun _ => h l⟩

/-- Constructive fresh-key witness for any finite `Nat`-keyed map. -/
theorem exists_fresh_key {V : Type 0} (m : PionMapF V) : ∃ k : Nat, Iris.Std.get? m k = none := by
  let mx := m.toList.foldl (fun acc kv => max acc kv.1) 0
  have hle : ∀ k v, (k, v) ∈ m.toList → k ≤ mx := by
    have hgen : ∀ (xs : List (Nat × V)) (init : Nat),
        ∀ k v, (k, v) ∈ xs → k ≤ xs.foldl (fun acc kv => max acc kv.1) init := by
      intro xs
      induction xs with
      | nil => intro _ _ _ h; cases h
      | cons hd tl ih =>
        intro init k v hmem
        simp only [List.foldl_cons]
        rcases List.mem_cons.mp hmem with heq | htl
        · cases heq
          have hge : ∀ (ys : List (Nat × V)) (a : Nat),
              a ≤ ys.foldl (fun acc kv => max acc kv.1) a := by
            intro ys
            induction ys with
            | nil => intro a; exact Nat.le_refl a
            | cons y ys' ihy =>
              intro a
              exact Nat.le_trans (Nat.le_max_left a y.1) (ihy (max a y.1))
          exact Nat.le_trans (Nat.le_max_right init k) (hge tl (max init k))
        · exact ih (max init hd.1) k v htl
    exact hgen m.toList 0
  refine ⟨mx + 1, ?_⟩
  cases hget : Iris.Std.get? m (mx + 1) with
  | none => rfl
  | some v =>
    have hmem : (mx + 1, v) ∈ m.toList := (LawfulFiniteMap.toList_get (m := m)).mpr hget
    exact absurd (hle (mx + 1) v hmem) (Nat.not_succ_le_self mx)

/-! ## 3. Small-step operational semantics and global Iris `Language` instance -/

/-- Small-step primitive reduction for `ITree PionE Val`.
    Observations are always `[]` (external events and aborts live in `PionState.trace`). -/
inductive PionPrimStep :
    Expr × PionState → List Empty → Expr × PionState × List Expr → Prop where
  -- Intentional panic records `.abort msg` and diverges cleanly (NOT stuck).
  -- Undefined behavior `FailKind.ub _` has NO step rule and remains stuck.
  | panic_step {msg : String} {k : PEmpty → Expr} {σ : PionState} :
      PionPrimStep (ITree.vis (.fail (.panic msg)) k, σ) []
        (ITree.div, { σ with trace := σ.trace ++ [.abort msg] }, [])
  -- Allocation:
  | alloc_step {v : Val} {k : Loc → Expr} {σ : PionState} {l : Loc}
      (hfresh : Iris.Std.get? σ.heap l = none) :
      PionPrimStep (ITree.vis (.alloc v) k, σ) []
        (k l, { σ with heap := Iris.Std.insert σ.heap l (Cell.mk v .idle false (fun _ => True)) }, [])
  -- Two-phase non-atomic reads on ALL cells (data race = stuck on exposed cells too):
  | readStart_idle_step {l : Loc} {c : Cell} {k : Unit → Expr} {σ : PionState}
      (hget : Iris.Std.get? σ.heap l = some c)
      (hlock : c.lock = .idle) :
      PionPrimStep (ITree.vis (.readStart l) k, σ) []
        (k (), { σ with heap := Iris.Std.insert σ.heap l { c with lock := .reading 0 } }, [])
  | readStart_reading_step {l : Loc} {c : Cell} {n : Nat} {k : Unit → Expr} {σ : PionState}
      (hget : Iris.Std.get? σ.heap l = some c)
      (hlock : c.lock = .reading n) :
      PionPrimStep (ITree.vis (.readStart l) k, σ) []
        (k (), { σ with heap := Iris.Std.insert σ.heap l { c with lock := .reading (n + 1) } }, [])
  -- Read finish on unexposed cells returns `c.val`:
  | readFinish_last_step {l : Loc} {c : Cell} {k : Val → Expr} {σ : PionState}
      (hget : Iris.Std.get? σ.heap l = some c) (hexp : c.exposed = false)
      (hlock : c.lock = .reading 0) :
      PionPrimStep (ITree.vis (.readFinish l) k, σ) []
        (k c.val, { σ with heap := Iris.Std.insert σ.heap l { c with lock := .idle } }, [])
  | readFinish_more_step {l : Loc} {c : Cell} {n : Nat} {k : Val → Expr} {σ : PionState}
      (hget : Iris.Std.get? σ.heap l = some c) (hexp : c.exposed = false)
      (hlock : c.lock = .reading (n + 1)) :
      PionPrimStep (ITree.vis (.readFinish l) k, σ) []
        (k c.val, { σ with heap := Iris.Std.insert σ.heap l { c with lock := .reading n } }, [])
  -- Read finish on exposed cells unlocks AND returns ANY shape-valid exposed value
  -- (modeling concurrent foreign C background mutations between `ext` calls):
  | readFinish_exposed_last_step {l : Loc} {c : Cell} {v : Val} {k : Val → Expr} {σ : PionState}
      (hget : Iris.Std.get? σ.heap l = some c) (hexp : c.exposed = true)
      (hlock : c.lock = .reading 0)
      (hshape : c.shape v) (hlocs : v.allLocs (isExposed σ.heap)) :
      PionPrimStep (ITree.vis (.readFinish l) k, σ) []
        (k v, { σ with heap := Iris.Std.insert σ.heap l { c with lock := .idle } }, [])
  | readFinish_exposed_more_step {l : Loc} {c : Cell} {n : Nat} {v : Val} {k : Val → Expr} {σ : PionState}
      (hget : Iris.Std.get? σ.heap l = some c) (hexp : c.exposed = true)
      (hlock : c.lock = .reading (n + 1))
      (hshape : c.shape v) (hlocs : v.allLocs (isExposed σ.heap)) :
      PionPrimStep (ITree.vis (.readFinish l) k, σ) []
        (k v, { σ with heap := Iris.Std.insert σ.heap l { c with lock := .reading n } }, [])
  -- Two-phase non-atomic writes on ALL cells (exposed writes also check shape & exposure):
  | writeStart_step {l : Loc} {c : Cell} {k : Unit → Expr} {σ : PionState}
      (hget : Iris.Std.get? σ.heap l = some c)
      (hlock : c.lock = .idle) :
      PionPrimStep (ITree.vis (.writeStart l) k, σ) []
        (k (), { σ with heap := Iris.Std.insert σ.heap l { c with lock := .writing } }, [])
  | writeFinish_step {l : Loc} {c : Cell} {v : Val} {k : Unit → Expr} {σ : PionState}
      (hget : Iris.Std.get? σ.heap l = some c)
      (hlock : c.lock = .writing)
      (hexpOk : c.exposed = true → c.shape v ∧ v.allLocs (isExposed σ.heap)) :
      PionPrimStep (ITree.vis (.writeFinish l v) k, σ) []
        (k (), { σ with heap := Iris.Std.insert σ.heap l { c with val := v, lock := .idle } }, [])
  -- Single-step atomic operations (on exposed cells, reads return arbitrary shape-valid
  -- values and CAS may nondeterministically succeed or fail):
  | atomicRead_step {l : Loc} {c : Cell} {k : Val → Expr} {σ : PionState}
      (hget : Iris.Std.get? σ.heap l = some c) (hexp : c.exposed = false)
      (hlock : c.lock = .idle) :
      PionPrimStep (ITree.vis (.atomicRead l) k, σ) [] (k c.val, σ, [])
  | atomicRead_exposed_step {l : Loc} {c : Cell} {v : Val} {k : Val → Expr} {σ : PionState}
      (hget : Iris.Std.get? σ.heap l = some c) (hexp : c.exposed = true)
      (hlock : c.lock = .idle)
      (hshape : c.shape v) (hlocs : v.allLocs (isExposed σ.heap)) :
      PionPrimStep (ITree.vis (.atomicRead l) k, σ) [] (k v, σ, [])
  | atomicWrite_step {l : Loc} {c : Cell} {v : Val} {k : Unit → Expr} {σ : PionState}
      (hget : Iris.Std.get? σ.heap l = some c) (hlock : c.lock = .idle)
      (hexpOk : c.exposed = true → c.shape v ∧ v.allLocs (isExposed σ.heap)) :
      PionPrimStep (ITree.vis (.atomicWrite l v) k, σ) []
        (k (), { σ with heap := Iris.Std.insert σ.heap l { c with val := v } }, [])
  | cas_suc_step {l : Loc} {c : Cell} {expected desired : Val} {k : Bool → Expr} {σ : PionState}
      (hget : Iris.Std.get? σ.heap l = some c) (hlock : c.lock = .idle)
      (hval : c.exposed = false → c.val = expected)
      (hexpOk : c.exposed = true → c.shape desired ∧ desired.allLocs (isExposed σ.heap)) :
      PionPrimStep (ITree.vis (.cas l expected desired) k, σ) []
        (k true, { σ with heap := Iris.Std.insert σ.heap l { c with val := desired } }, [])
  | cas_fail_step {l : Loc} {c : Cell} {expected desired : Val} {k : Bool → Expr} {σ : PionState}
      (hget : Iris.Std.get? σ.heap l = some c) (hlock : c.lock = .idle)
      (hne : c.exposed = false → c.val ≠ expected)
      (hexpOk : c.exposed = true → c.shape desired ∧ desired.allLocs (isExposed σ.heap)) :
      PionPrimStep (ITree.vis (.cas l expected desired) k, σ) [] (k false, σ, [])
  -- Reachability-closed batch exposure:
  | expose_step {entries : List (Loc × (Val → Prop))} {k : Unit → Expr} {σ : PionState}
      (hnd : (entries.map Prod.fst).Nodup)
      (hall : ∀ l sh, (l, sh) ∈ entries →
        ∃ c : Cell, Iris.Std.get? σ.heap l = some c ∧ c.lock = .idle ∧ c.exposed = false ∧
          sh c.val ∧ c.val.allLocs (fun l' => isExposed σ.heap l' ∨ l' ∈ entries.map Prod.fst)) :
      PionPrimStep (ITree.vis (.expose entries) k, σ) []
        (k (), { σ with heap := applyExpose σ.heap entries }, [])
  -- External call start (atomic `.call` trace event recording lent values + lock lent cells):
  | extStart_step {fnName : String} {args : List Val} {lend : List LendSpec}
      {k : CallId → Expr} {σ : PionState}
      (hnd : (lend.map LendSpec.loc).Nodup)
      (hargsOk : Val.allLocsList (fun l => isExposed σ.heap l ∨ l ∈ lend.map LendSpec.loc) args)
      (hlendOk : ∀ s ∈ lend,
        ∃ c : Cell, Iris.Std.get? σ.heap s.loc = some c ∧ c.exposed = false ∧
          match s.mode with
          | .readOnly =>
              c.lock ≠ .writing ∧
              c.val.allLocs (fun l' => isExposed σ.heap l' ∨ l' ∈ lend.map LendSpec.loc)
          | .readWrite =>
              c.lock = .idle ∧
              c.val.allLocs (isExposed σ.heap) ∧
              s.shape c.val) :
      PionPrimStep (ITree.vis (.extStart fnName args lend) k, σ) []
        (k (nextCallId σ.trace),
         { σ with
           heap := acquireLend σ.heap lend
           trace := σ.trace ++ [.call (nextCallId σ.trace) fnName args (lendVals σ.heap lend)] },
         [])
  -- External call wait (0 or more synchronous callbacks, checking each callback's return value):
  | extWait_done_step {k : Unit → Expr} {σ : PionState} :
      PionPrimStep (ITree.vis .extWait k, σ) [] (k (), σ, [])
  | extWait_cb_step {cb : CallbackEntry} {body : List Val → List Val → Expr}
      {cbArgs : List Val} {k : Unit → Expr} {σ : PionState} {h' : PionMapF Cell}
      (hcbMem : cb ∈ σ.callbacks)
      (hct : σ.ct cb.id = some body)
      (hcbShape : cb.argShape (isExposedSub h') cbArgs)
      (hcbExp : Val.allLocsList (isExposed h') cbArgs)
      (hrel : ExtHeapRel σ.heap h') :
      PionPrimStep (ITree.vis .extWait k, σ) []
        ((body cb.env cbArgs).bind (fun ret =>
          ITree.vis (.checkRet cb.retShape ret) (fun _ => ITree.vis .extWait k)),
         { σ with heap := h' }, [])
  -- External call return (atomic `.ret` trace event recording post-return lent values +
  -- unlock lent cells + C heap transition; C may return exposed OR lent pointers):
  | extRet_step {cid : CallId} {lend : List LendSpec}
      {retOk : ExpRel → Val → Prop}
      {ret : Val} {k : Val → Expr} {σ : PionState} {h' : PionMapF Cell}
      (hnd : (lend.map LendSpec.loc).Nodup)
      (hrel : ExtRetHeapRel lend σ.heap h')
      (hretOk : retOk (extRetExpRel lend h') ret)
      (hretExp : ret.allLocs (fun l => isExposed h' l ∨ l ∈ lend.map LendSpec.loc)) :
      PionPrimStep (ITree.vis (.extRet cid lend retOk) k, σ) []
        (k ret, { σ with heap := h', trace := σ.trace ++ [.ret cid ret (lendVals h' lend)] }, [])
  -- Callback return-value check (stuck if `retShape` fails under `isExposedSub` or any loc is unexposed):
  | checkRet_step {retShape : ExpRel → Val → Prop} {v : Val} {k : Unit → Expr} {σ : PionState}
      (hsh : retShape (isExposedSub σ.heap) v)
      (hexp : v.allLocs (isExposed σ.heap)) :
      PionPrimStep (ITree.vis (.checkRet retShape v) k, σ) [] (k (), σ, [])
  -- Callback registration (requires `cb.id` to be linked in `σ.ct`, otherwise stuck):
  -- synchronous adds to `callbacks`; `#any_thread` forks a driver thread:
  | registerCb_sync_step {cb : CallbackEntry} {body : List Val → List Val → Expr}
      {k : Unit → Expr} {σ : PionState}
      (hnotAny : cb.anyThread = false)
      (hct : σ.ct cb.id = some body) :
      PionPrimStep (ITree.vis (.registerCb cb) k, σ) []
        (k (), { σ with callbacks := σ.callbacks ++ [cb] }, [])
  | registerCb_anyThread_step {cb : CallbackEntry} {body : List Val → List Val → Expr}
      {k : Unit → Expr} {σ : PionState}
      (hany : cb.anyThread = true)
      (hct : σ.ct cb.id = some body) :
      PionPrimStep (ITree.vis (.registerCb cb) k, σ) []
        (k (), σ, [extDriverE cb])
  -- External `#any_thread` driver thread loop:
  | extCbLoop_idle_step {cb : CallbackEntry} {k : PEmpty → Expr} {σ : PionState} :
      PionPrimStep (ITree.vis (.extCbLoop cb) k, σ) []
        (ITree.vis (.extCbLoop cb) k, σ, [])
  | extCbLoop_call_step {cb : CallbackEntry} {body : List Val → List Val → Expr}
      {cbArgs : List Val} {k : PEmpty → Expr} {σ : PionState} {h' : PionMapF Cell}
      (hct : σ.ct cb.id = some body)
      (hcbShape : cb.argShape (isExposedSub h') cbArgs)
      (hcbExp : Val.allLocsList (isExposed h') cbArgs)
      (hrel : ExtHeapRel σ.heap h') :
      PionPrimStep (ITree.vis (.extCbLoop cb) k, σ) []
        (ITree.vis (.extCbLoop cb) k,
         { σ with heap := h' },
         [(body cb.env cbArgs).bind (fun ret => checkRetE cb.retShape ret)])
  -- Closures, threads, internal nondeterministic choice, divergence:
  | call_step {id : ClosId} {env args : List Val} {body : List Val → List Val → Expr}
      {k : Val → Expr} {σ : PionState}
      (hct : σ.ct id = some body) :
      PionPrimStep (ITree.vis (.call id env args) k, σ) [] ((body env args).bind k, σ, [])
  | spawn_step {id : ClosId} {env : List Val} {body : List Val → List Val → Expr}
      {k : Unit → Expr} {σ : PionState}
      (hct : σ.ct id = some body) :
      PionPrimStep (ITree.vis (.spawn id env) k, σ) [] (k (), σ, [body env []])
  | choose_step {P : Val → Prop} {v : Val} {k : Val → Expr} {σ : PionState}
      (hp : P v) :
      PionPrimStep (ITree.vis (.choose P) k, σ) [] (k v, σ, [])
  | div_step {σ : PionState} :
      PionPrimStep (ITree.div, σ) [] (ITree.div, σ, [])

/-- Single global parameterless Iris `Language` instance for Pion expressions. -/
instance instPionLanguage : Language Expr PionState Empty Val where
  primStep := PionPrimStep
  toVal e :=
    match e.unfold with
    | .ret v => some v
    | _ => none
  ofVal v := ITree.ret v
  toVal_coe v := by simp
  coe_of_toVal_eq_some {e v} h := by
    have hu : e.unfold = ITreeF.ret v := by
      cases he : e.unfold with
      | ret r => rw [he] at h; cases h; rfl
      | div => rw [he] at h; cases h
      | vis i k => rw [he] at h; cases h
    rw [← ITree.unfold_fold e, hu]
    rfl
  val_stuck h := by cases h <;> simp

@[simp] theorem toVal_ret (v : Val) : toVal (ITree.ret (E := PionE) v) = some v := by
  simp [ToVal.toVal]
@[simp] theorem toVal_vis (i : PionE.I) (k : PionE.O i → Expr) :
    toVal (ITree.vis (E := PionE) i k) = none := by
  simp [ToVal.toVal]
@[simp] theorem toVal_div : toVal (ITree.div (E := PionE) (R := Val)) = none := by
  simp [ToVal.toVal]
@[simp] theorem ofVal_bind (v : Val) (k : Val → Expr) :
    (ToVal.ofVal (Expr := Expr) v).bind k = k v :=
  itree_ret_bind v k

/-- `ITree.bind · k` is an Iris evaluation context via monadic associativity. -/
instance instBindContext (k : Val → Expr) :
    Language.Context (fun e : Expr => e.bind k) where
  toVal_eq_none_fill {e} hnone := by
    cases e using ITree.cases with
    | ret r => simp [Pure.pure] at hnone
    | div => simp
    | vis i k0 => simp
  primStep_fill {e σ obs e' σ' eₜ} hstep := by
    cases hstep with
    | panic_step =>
      rw [itree_vis_bind, itree_div_bind]; exact PionPrimStep.panic_step
    | alloc_step hfresh => rw [itree_vis_bind]; exact PionPrimStep.alloc_step hfresh
    | readStart_idle_step hget hl =>
      rw [itree_vis_bind]; exact PionPrimStep.readStart_idle_step hget hl
    | readStart_reading_step hget hl =>
      rw [itree_vis_bind]; exact PionPrimStep.readStart_reading_step hget hl
    | readFinish_last_step hget hexp hl =>
      rw [itree_vis_bind]; exact PionPrimStep.readFinish_last_step hget hexp hl
    | readFinish_more_step hget hexp hl =>
      rw [itree_vis_bind]; exact PionPrimStep.readFinish_more_step hget hexp hl
    | readFinish_exposed_last_step hget hexp hl hsh hlocs =>
      rw [itree_vis_bind]; exact PionPrimStep.readFinish_exposed_last_step hget hexp hl hsh hlocs
    | readFinish_exposed_more_step hget hexp hl hsh hlocs =>
      rw [itree_vis_bind]; exact PionPrimStep.readFinish_exposed_more_step hget hexp hl hsh hlocs
    | writeStart_step hget hl =>
      rw [itree_vis_bind]; exact PionPrimStep.writeStart_step hget hl
    | writeFinish_step hget hl hexpOk =>
      rw [itree_vis_bind]; exact PionPrimStep.writeFinish_step hget hl hexpOk
    | atomicRead_step hget hexp hl =>
      rw [itree_vis_bind]; exact PionPrimStep.atomicRead_step hget hexp hl
    | atomicRead_exposed_step hget hexp hl hsh hlocs =>
      rw [itree_vis_bind]; exact PionPrimStep.atomicRead_exposed_step hget hexp hl hsh hlocs
    | atomicWrite_step hget hl hexpOk =>
      rw [itree_vis_bind]; exact PionPrimStep.atomicWrite_step hget hl hexpOk
    | cas_suc_step hget hl hv hexpOk =>
      rw [itree_vis_bind]; exact PionPrimStep.cas_suc_step hget hl hv hexpOk
    | cas_fail_step hget hl hne hexpOk =>
      rw [itree_vis_bind]; exact PionPrimStep.cas_fail_step hget hl hne hexpOk
    | expose_step hnd hall =>
      rw [itree_vis_bind]; exact PionPrimStep.expose_step hnd hall
    | extStart_step hnd hargs hlend =>
      rw [itree_vis_bind]; exact PionPrimStep.extStart_step hnd hargs hlend
    | extWait_done_step =>
      rw [itree_vis_bind]; exact PionPrimStep.extWait_done_step
    | @extWait_cb_step cb body cbArgs k0 _ _ hcb hct hcbSh hcbExp hrel =>
      rw [itree_vis_bind, itree_bind_assoc]
      have hsub : (fun ret : Val =>
          (ITree.vis (E := PionE) (.checkRet cb.retShape ret)
            (fun _ => ITree.vis (E := PionE) .extWait k0)).bind k) =
          (fun ret : Val =>
            ITree.vis (E := PionE) (.checkRet cb.retShape ret)
              (fun _ => ITree.vis (E := PionE) .extWait (fun o => (k0 o).bind k))) := by
        funext ret
        rw [itree_vis_bind]
        congr 1; funext _; exact itree_vis_bind _ _ _
      rw [hsub]
      exact PionPrimStep.extWait_cb_step hcb hct hcbSh hcbExp hrel
    | extRet_step hnd hrel hretOk hretExp =>
      rw [itree_vis_bind]; exact PionPrimStep.extRet_step hnd hrel hretOk hretExp
    | checkRet_step hsh hexp =>
      rw [itree_vis_bind]; exact PionPrimStep.checkRet_step hsh hexp
    | registerCb_sync_step hnotAny hct =>
      rw [itree_vis_bind]; exact PionPrimStep.registerCb_sync_step hnotAny hct
    | registerCb_anyThread_step hany hct =>
      rw [itree_vis_bind]; exact PionPrimStep.registerCb_anyThread_step hany hct
    | extCbLoop_idle_step =>
      rw [itree_vis_bind]; exact PionPrimStep.extCbLoop_idle_step
    | extCbLoop_call_step hct hcbSh hcbExp hrel =>
      rw [itree_vis_bind]; exact PionPrimStep.extCbLoop_call_step hct hcbSh hcbExp hrel
    | call_step hct => rw [itree_vis_bind, itree_bind_assoc]; exact PionPrimStep.call_step hct
    | spawn_step hct => rw [itree_vis_bind]; exact PionPrimStep.spawn_step hct
    | choose_step hp => rw [itree_vis_bind]; exact PionPrimStep.choose_step hp
    | div_step => rw [itree_div_bind]; exact PionPrimStep.div_step
  primStep_fill_inv {e σ obs K_e' σ' eₜ} hnone hstep := by
    cases e using ITree.cases with
    | ret r => simp [Pure.pure] at hnone
    | div =>
      rw [itree_div_bind] at hstep
      generalize heq : (ITree.div : Expr) = lhs at hstep
      cases hstep with
      | div_step => exact ⟨ITree.div, by simp, PionPrimStep.div_step⟩
      | _ => exact (ITree.vis_ne_div heq.symm).elim
    | vis i k0 =>
      rw [itree_vis_bind] at hstep
      generalize heq : ITree.vis (E := PionE) i (fun o => (k0 o).bind k) = lhs at hstep
      cases hstep with
      | div_step => exact (ITree.vis_ne_div heq).elim
      | panic_step =>
        obtain ⟨rfl, hk⟩ := ITree.vis_inj heq; cases hk
        exact ⟨ITree.div, (itree_div_bind k).symm, PionPrimStep.panic_step⟩
      | alloc_step hfresh =>
        obtain ⟨rfl, hk⟩ := ITree.vis_inj heq; cases hk
        exact ⟨k0 _, rfl, PionPrimStep.alloc_step hfresh⟩
      | readStart_idle_step hget hl =>
        obtain ⟨rfl, hk⟩ := ITree.vis_inj heq; cases hk
        exact ⟨k0 (), rfl, PionPrimStep.readStart_idle_step hget hl⟩
      | readStart_reading_step hget hl =>
        obtain ⟨rfl, hk⟩ := ITree.vis_inj heq; cases hk
        exact ⟨k0 (), rfl, PionPrimStep.readStart_reading_step hget hl⟩
      | readFinish_last_step hget hexp hl =>
        obtain ⟨rfl, hk⟩ := ITree.vis_inj heq; cases hk
        exact ⟨k0 _, rfl, PionPrimStep.readFinish_last_step hget hexp hl⟩
      | readFinish_more_step hget hexp hl =>
        obtain ⟨rfl, hk⟩ := ITree.vis_inj heq; cases hk
        exact ⟨k0 _, rfl, PionPrimStep.readFinish_more_step hget hexp hl⟩
      | readFinish_exposed_last_step hget hexp hl hsh hlocs =>
        obtain ⟨rfl, hk⟩ := ITree.vis_inj heq; cases hk
        exact ⟨k0 _, rfl, PionPrimStep.readFinish_exposed_last_step hget hexp hl hsh hlocs⟩
      | readFinish_exposed_more_step hget hexp hl hsh hlocs =>
        obtain ⟨rfl, hk⟩ := ITree.vis_inj heq; cases hk
        exact ⟨k0 _, rfl, PionPrimStep.readFinish_exposed_more_step hget hexp hl hsh hlocs⟩
      | writeStart_step hget hl =>
        obtain ⟨rfl, hk⟩ := ITree.vis_inj heq; cases hk
        exact ⟨k0 (), rfl, PionPrimStep.writeStart_step hget hl⟩
      | writeFinish_step hget hl hexpOk =>
        obtain ⟨rfl, hk⟩ := ITree.vis_inj heq; cases hk
        exact ⟨k0 (), rfl, PionPrimStep.writeFinish_step hget hl hexpOk⟩
      | atomicRead_step hget hexp hl =>
        obtain ⟨rfl, hk⟩ := ITree.vis_inj heq; cases hk
        exact ⟨k0 _, rfl, PionPrimStep.atomicRead_step hget hexp hl⟩
      | atomicRead_exposed_step hget hexp hl hsh hlocs =>
        obtain ⟨rfl, hk⟩ := ITree.vis_inj heq; cases hk
        exact ⟨k0 _, rfl, PionPrimStep.atomicRead_exposed_step hget hexp hl hsh hlocs⟩
      | atomicWrite_step hget hl hexpOk =>
        obtain ⟨rfl, hk⟩ := ITree.vis_inj heq; cases hk
        exact ⟨k0 (), rfl, PionPrimStep.atomicWrite_step hget hl hexpOk⟩
      | cas_suc_step hget hl hv hexpOk =>
        obtain ⟨rfl, hk⟩ := ITree.vis_inj heq; cases hk
        exact ⟨k0 true, rfl, PionPrimStep.cas_suc_step hget hl hv hexpOk⟩
      | cas_fail_step hget hl hne hexpOk =>
        obtain ⟨rfl, hk⟩ := ITree.vis_inj heq; cases hk
        exact ⟨k0 false, rfl, PionPrimStep.cas_fail_step hget hl hne hexpOk⟩
      | expose_step hnd hall =>
        obtain ⟨rfl, hk⟩ := ITree.vis_inj heq; cases hk
        exact ⟨k0 (), rfl, PionPrimStep.expose_step hnd hall⟩
      | extStart_step hnd hargs hlend =>
        obtain ⟨rfl, hk⟩ := ITree.vis_inj heq; cases hk
        exact ⟨k0 _, rfl, PionPrimStep.extStart_step hnd hargs hlend⟩
      | extWait_done_step =>
        obtain ⟨rfl, hk⟩ := ITree.vis_inj heq; cases hk
        exact ⟨k0 (), rfl, PionPrimStep.extWait_done_step⟩
      | @extWait_cb_step cb body cbArgs _ _ _ hcb hct hcbSh hcbExp hrel =>
        obtain ⟨rfl, hk⟩ := ITree.vis_inj heq; cases hk
        refine ⟨(body cb.env cbArgs).bind (fun ret =>
            ITree.vis (.checkRet cb.retShape ret) (fun _ => ITree.vis .extWait k0)), ?_,
          PionPrimStep.extWait_cb_step hcb hct hcbSh hcbExp hrel⟩
        rw [itree_bind_assoc]
        congr 1; funext ret
        rw [itree_vis_bind]
        congr 1; funext _; exact (itree_vis_bind _ _ _).symm
      | extRet_step hnd hrel hretOk hretExp =>
        obtain ⟨rfl, hk⟩ := ITree.vis_inj heq; cases hk
        exact ⟨k0 _, rfl, PionPrimStep.extRet_step hnd hrel hretOk hretExp⟩
      | checkRet_step hsh hexp =>
        obtain ⟨rfl, hk⟩ := ITree.vis_inj heq; cases hk
        exact ⟨k0 (), rfl, PionPrimStep.checkRet_step hsh hexp⟩
      | registerCb_sync_step hnotAny hct =>
        obtain ⟨rfl, hk⟩ := ITree.vis_inj heq; cases hk
        exact ⟨k0 (), rfl, PionPrimStep.registerCb_sync_step hnotAny hct⟩
      | registerCb_anyThread_step hany hct =>
        obtain ⟨rfl, hk⟩ := ITree.vis_inj heq; cases hk
        exact ⟨k0 (), rfl, PionPrimStep.registerCb_anyThread_step hany hct⟩
      | extCbLoop_idle_step =>
        obtain ⟨rfl, hk⟩ := ITree.vis_inj heq; cases hk
        exact ⟨ITree.vis (.extCbLoop _) k0, (itree_vis_bind _ _ _).symm,
          PionPrimStep.extCbLoop_idle_step⟩
      | extCbLoop_call_step hct hcbSh hcbExp hrel =>
        obtain ⟨rfl, hk⟩ := ITree.vis_inj heq; cases hk
        exact ⟨ITree.vis (.extCbLoop _) k0, (itree_vis_bind _ _ _).symm,
          PionPrimStep.extCbLoop_call_step hct hcbSh hcbExp hrel⟩
      | @call_step id env args body _ _ hct =>
        obtain ⟨rfl, hk⟩ := ITree.vis_inj heq; cases hk
        exact ⟨(body env args).bind k0, (itree_bind_assoc _ _ _).symm, PionPrimStep.call_step hct⟩
      | spawn_step hct =>
        obtain ⟨rfl, hk⟩ := ITree.vis_inj heq; cases hk
        exact ⟨k0 (), rfl, PionPrimStep.spawn_step hct⟩
      | choose_step hp =>
        obtain ⟨rfl, hk⟩ := ITree.vis_inj heq; cases hk
        exact ⟨k0 _, rfl, PionPrimStep.choose_step hp⟩

/-! ### Strong atomicity of single-step primitive operations (enables `iinv`) -/

private theorem atomic_vis_ret (i : PionE.I) (f : PionE.O i → Val)
    (hnotFail : ∀ fk, i ≠ .fail fk)
    (hnotCall : ∀ id env args, i ≠ .call id env args)
    (hnotWait : i ≠ .extWait)
    (hnotLoop : ∀ cb, i ≠ .extCbLoop cb) :
    Language.Atomic Atomicity.StronglyAtomic (ITree.vis (E := PionE) i (fun o => ITree.ret (f o))) := by
  constructor
  intro σ e' κ σ' efs hstep
  generalize heq : ITree.vis (E := PionE) i (fun o => ITree.ret (f o)) = lhs at hstep
  cases hstep with
  | div_step => exact (ITree.vis_ne_div heq).elim
  | panic_step => exact (hnotFail _ (ITree.vis_inj heq).1).elim
  | call_step _ => exact (hnotCall _ _ _ (ITree.vis_inj heq).1).elim
  | extWait_done_step => exact (hnotWait (ITree.vis_inj heq).1).elim
  | extWait_cb_step _ _ _ _ _ => exact (hnotWait (ITree.vis_inj heq).1).elim
  | extCbLoop_idle_step => exact (hnotLoop _ (ITree.vis_inj heq).1).elim
  | extCbLoop_call_step _ _ _ _ => exact (hnotLoop _ (ITree.vis_inj heq).1).elim
  | _ =>
    obtain ⟨rfl, hk⟩ := ITree.vis_inj heq; cases hk
    exact Option.isSome_iff_exists.mpr ⟨f _, toVal_ret _⟩

private theorem stronglyAtomic_atomic {e : Expr} (h : Language.Atomic Atomicity.StronglyAtomic e) :
    ∀ (a : Atomicity), Language.Atomic a e
  | .StronglyAtomic => h
  | .WeaklyAtomic =>
    ⟨fun hs => by
      have hv := h.atomic hs
      obtain ⟨v, hv⟩ := Option.isSome_iff_exists.mp hv
      intro κ e'' σ'' efs hstep
      have hn := Language.val_stuck hstep
      rw [hv] at hn; cases hn⟩

instance instAtomicAlloc (v : Val) (a : Atomicity) :
    Language.Atomic a (allocE v) :=
  stronglyAtomic_atomic (atomic_vis_ret (.alloc v) Val.loc
    (by intro _ h; cases h) (by intro _ _ _ h; cases h)
    (by intro h; cases h) (by intro _ h; cases h)) a

instance instAtomicReadStart (l : Loc) (a : Atomicity) :
    Language.Atomic a (readStartE l) :=
  stronglyAtomic_atomic (atomic_vis_ret (.readStart l) (fun _ => .unit)
    (by intro _ h; cases h) (by intro _ _ _ h; cases h)
    (by intro h; cases h) (by intro _ h; cases h)) a

instance instAtomicReadFinish (l : Loc) (a : Atomicity) :
    Language.Atomic a (readFinishE l) :=
  stronglyAtomic_atomic (atomic_vis_ret (.readFinish l) id
    (by intro _ h; cases h) (by intro _ _ _ h; cases h)
    (by intro h; cases h) (by intro _ h; cases h)) a

instance instAtomicWriteStart (l : Loc) (a : Atomicity) :
    Language.Atomic a (writeStartE l) :=
  stronglyAtomic_atomic (atomic_vis_ret (.writeStart l) (fun _ => .unit)
    (by intro _ h; cases h) (by intro _ _ _ h; cases h)
    (by intro h; cases h) (by intro _ h; cases h)) a

instance instAtomicWriteFinish (l : Loc) (v : Val) (a : Atomicity) :
    Language.Atomic a (writeFinishE l v) :=
  stronglyAtomic_atomic (atomic_vis_ret (.writeFinish l v) (fun _ => .unit)
    (by intro _ h; cases h) (by intro _ _ _ h; cases h)
    (by intro h; cases h) (by intro _ h; cases h)) a

instance instAtomicRead (l : Loc) (a : Atomicity) :
    Language.Atomic a (atomicReadE l) :=
  stronglyAtomic_atomic (atomic_vis_ret (.atomicRead l) id
    (by intro _ h; cases h) (by intro _ _ _ h; cases h)
    (by intro h; cases h) (by intro _ h; cases h)) a

instance instAtomicWrite (l : Loc) (v : Val) (a : Atomicity) :
    Language.Atomic a (atomicWriteE l v) :=
  stronglyAtomic_atomic (atomic_vis_ret (.atomicWrite l v) (fun _ => .unit)
    (by intro _ h; cases h) (by intro _ _ _ h; cases h)
    (by intro h; cases h) (by intro _ h; cases h)) a

instance instAtomicCas (l : Loc) (e d : Val) (a : Atomicity) :
    Language.Atomic a (casE l e d) :=
  stronglyAtomic_atomic (atomic_vis_ret (.cas l e d) Val.bool
    (by intro _ h; cases h) (by intro _ _ _ h; cases h)
    (by intro h; cases h) (by intro _ h; cases h)) a

instance instAtomicExposeMany (entries : List (Loc × (Val → Prop))) (a : Atomicity) :
    Language.Atomic a (exposeManyE entries) :=
  stronglyAtomic_atomic (atomic_vis_ret (.expose entries) (fun _ => .unit)
    (by intro _ h; cases h) (by intro _ _ _ h; cases h)
    (by intro h; cases h) (by intro _ h; cases h)) a

instance instAtomicExpose (l : Loc) (shape : Val → Prop) (a : Atomicity) :
    Language.Atomic a (exposeE l shape) :=
  instAtomicExposeMany [(l, shape)] a

instance instAtomicExtRet (cid : CallId) (lend : List LendSpec)
    (retOk : ExpRel → Val → Prop) (a : Atomicity) :
    Language.Atomic a (extRetE cid lend retOk) :=
  stronglyAtomic_atomic (atomic_vis_ret (.extRet cid lend retOk) id
    (by intro _ h; cases h) (by intro _ _ _ h; cases h)
    (by intro h; cases h) (by intro _ h; cases h)) a

instance instAtomicCheckRet (retShape : ExpRel → Val → Prop) (v : Val) (a : Atomicity) :
    Language.Atomic a (checkRetE retShape v) :=
  stronglyAtomic_atomic (atomic_vis_ret (.checkRet retShape v) (fun _ => .unit)
    (by intro _ h; cases h) (by intro _ _ _ h; cases h)
    (by intro h; cases h) (by intro _ h; cases h)) a

instance instAtomicRegisterCb (id : ClosId) (env : List Val)
    (argShape : ExpRel → List Val → Prop) (retShape : ExpRel → Val → Prop)
    (anyThread : Bool) (a : Atomicity) :
    Language.Atomic a (registerCbE id env argShape retShape anyThread) :=
  stronglyAtomic_atomic (atomic_vis_ret (.registerCb ⟨id, env, argShape, retShape, anyThread⟩)
    (fun _ => .unit)
    (by intro _ h; cases h) (by intro _ _ _ h; cases h)
    (by intro h; cases h) (by intro _ h; cases h)) a

instance instAtomicSpawn (id : ClosId) (env : List Val) (a : Atomicity) :
    Language.Atomic a (spawnE id env) :=
  stronglyAtomic_atomic (atomic_vis_ret (.spawn id env) (fun _ => .unit)
    (by intro _ h; cases h) (by intro _ _ _ h; cases h)
    (by intro h; cases h) (by intro _ h; cases h)) a

instance instAtomicChoose (P : Val → Prop) (a : Atomicity) :
    Language.Atomic a (chooseE P) :=
  stronglyAtomic_atomic (atomic_vis_ret (.choose P) id
    (by intro _ h; cases h) (by intro _ _ _ h; cases h)
    (by intro h; cases h) (by intro _ h; cases h)) a

end PionLean.Sem
