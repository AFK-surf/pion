import Lean

namespace PionProofs.InlineRcTv

abbrev Root := Nat
abbrev Slot := Nat
abbrev Counts := Root → Nat
abbrev Slots := Slot → Option Root

def setAt {α : Type} (f : Nat → α) (i : Nat) (v : α) : Nat → α :=
  fun j => if j = i then v else f j

structure CheckState where
  debts : Counts
  slots : Slots

def NoDebt (s : CheckState) : Prop := ∀ r, s.debts r = 0

def SameDebts (a b : CheckState) : Prop := ∀ r, a.debts r = b.debts r

def meetSlots (a b : CheckState) : CheckState :=
  { a with slots := fun slot => if a.slots slot = b.slots slot then a.slots slot else none }

inductive Op where
  | inc (root : Root)
  | dec (root : Root)
  | safeLoad (root : Root)
  | pureOp (root : Root)
  | privLoad (slot : Slot) (root : Root)
  | privStore (slot : Slot) (root : Root)
  | unknownRelease
  | unknownWrite

inductive Reject where
  | delNonRc
  | decBeforeInc
  | unprovenRelease
  | unprovenWrite
  | aliasConflict
  deriving DecidableEq

/-- Instruction classification and root identity are inputs to this model.
In particular, a private store is the unique, width-checked pointer store;
the model state's slot facts record when that store is available. -/
noncomputable def ircTvStep (s : CheckState) (op : Op) (deleted : Bool) :
    Except Reject CheckState := by
  classical
  exact match op, deleted with
  | .inc r, true => .ok { s with debts := setAt s.debts r (s.debts r + 1) }
  | .dec r, true =>
    if s.debts r = 0 then .error .decBeforeInc
    else .ok { s with debts := setAt s.debts r (s.debts r - 1) }
  | _, true => .error .delNonRc
  | .dec _, false | .unknownRelease, false =>
    if NoDebt s then .ok s else .error .unprovenRelease
  | .unknownWrite, false =>
    if NoDebt s then .ok s else .error .unprovenWrite
  | .privStore slot r, false => .ok { s with slots := setAt s.slots slot (some r) }
  | .privLoad slot r, false =>
    if s.slots slot = some r then .ok s else .error .aliasConflict
  | _, false => .ok s

structure Memory (Payload : Type) where
  rc : Counts
  data : Payload
  slots : Slots

def Coupled {Payload : Type} (s : CheckState) (src opt : Memory Payload) : Prop :=
  (∀ r, opt.rc r + s.debts r = src.rc r) ∧
  (∀ r, 0 < s.debts r → 0 < opt.rc r) ∧
  src.data = opt.data ∧ src.slots = opt.slots ∧
  ∀ slot r, s.slots slot = some r → src.slots slot = some r

private theorem equalMemory {Payload : Type} {s : CheckState} {src opt : Memory Payload}
    (inv : Coupled s src opt) (zero : NoDebt s) : src = opt := by
  obtain ⟨balance, _, data, slots, _⟩ := inv
  have counts : src.rc = opt.rc := funext fun r => by simpa [zero r] using (balance r).symm
  cases src
  cases opt
  simp_all

def LiveInputs {Payload : Type} (op : Op) (src : Memory Payload) : Prop :=
  match op with
  | .inc r | .dec r | .safeLoad r | .pureOp r | .privLoad _ r => 0 < src.rc r
  | _ => True

def ReadSafe {Payload : Type} (op : Op) (opt : Memory Payload) : Prop :=
  match op with
  | .safeLoad r | .pureOp r => 0 < opt.rc r
  | .privLoad slot r => opt.slots slot = some r ∧ 0 < opt.rc r
  | _ => True

/-- Checked reads preserve the observable state in this abstraction. Data
computed by pure instructions is shared by the two executions, taking equal
inputs. Opaque effects run in both executions with identical full states. -/
def exec {Payload : Type} (effect : Op → Memory Payload → Memory Payload)
    (op : Op) (m : Memory Payload) : Memory Payload :=
  match op with
  | .inc r => { m with rc := setAt m.rc r (m.rc r + 1) }
  | .dec r => { m with rc := setAt m.rc r (m.rc r - 1) }
  | .privStore slot r => { m with slots := setAt m.slots slot (some r) }
  | .unknownRelease | .unknownWrite => { effect op m with slots := m.slots }
  | _ => m

private theorem opt_live {s : CheckState} {src opt : Counts} (r : Root)
    (balance : opt r + s.debts r = src r) (pin : 0 < s.debts r → 0 < opt r)
    (srcLive : 0 < src r) : 0 < opt r := by
  by_cases pos : 0 < s.debts r
  · exact pin pos
  · omega

theorem irc_tv_step_sound {Payload : Type} {s next : CheckState} {op : Op} {deleted : Bool}
    {src opt : Memory Payload} (effect : Op → Memory Payload → Memory Payload)
    (inv : Coupled s src opt) (live : LiveInputs op src)
    (pass : ircTvStep s op deleted = .ok next) :
    ReadSafe op opt ∧
    Coupled next (exec effect op src) (if deleted then opt else exec effect op opt) := by
  classical
  obtain ⟨balance, pin, data, slots, facts⟩ := inv
  have liveOpt (r : Root) (h : 0 < src.rc r) := opt_live r (balance r) (pin r) h
  have sameAtZero (h : NoDebt s) := equalMemory (src := src) (opt := opt)
    ⟨balance, pin, data, slots, facts⟩ h
  cases op with
  | inc root =>
    cases deleted <;> simp only [ircTvStep] at pass
    case false =>
      cases pass
      refine ⟨trivial, ?_, ?_, data, slots, facts⟩
      · intro j
        by_cases eq : j = root
        · subst j
          have bal := balance root
          simp [exec, setAt]
          omega
        · simpa [exec, setAt, eq] using balance j
      · intro j pos
        by_cases eq : j = root <;> simp_all [exec, setAt] <;> omega
    case true =>
      cases pass
      refine ⟨trivial, ?_, ?_, data, slots, facts⟩
      · intro j
        by_cases eq : j = root
        · subst j
          have bal := balance root
          simp [exec, setAt]
          omega
        · simpa [exec, setAt, eq] using balance j
      · intro j pos
        by_cases eq : j = root
        · subst j
          exact liveOpt root live
        · exact pin j (by simpa [setAt, eq] using pos)
  | dec root =>
    cases deleted <;> simp only [ircTvStep] at pass
    case false =>
      split at pass
      · rename_i zero
        cases pass
        have eq := sameAtZero zero
        subst opt
        exact ⟨trivial, fun r => by simp [zero r], fun r h => by simp [zero r] at h,
          rfl, rfl, facts⟩
      · contradiction
    case true =>
      split at pass
      · contradiction
      · rename_i owed
        cases pass
        refine ⟨trivial, ?_, ?_, data, slots, facts⟩
        · intro j
          by_cases eq : j = root
          · subst j
            have bal := balance root
            have srcLive : 0 < src.rc root := live
            simp [exec, setAt]
            omega
          · simpa [exec, setAt, eq] using balance j
        · intro j h
          apply pin
          by_cases eq : j = root <;> simp_all [setAt] <;> omega
  | safeLoad root | pureOp root =>
    cases deleted <;> simp only [ircTvStep] at pass
    case true => contradiction
    case false =>
      cases pass
      exact ⟨liveOpt root live, ⟨balance, pin, data, slots, facts⟩⟩
  | privLoad slot root =>
    cases deleted <;> simp only [ircTvStep] at pass
    case true => contradiction
    case false =>
      split at pass
      · rename_i fact
        cases pass
        exact ⟨⟨slots ▸ facts _ _ fact, liveOpt root live⟩, ⟨balance, pin, data, slots, facts⟩⟩
      · contradiction
  | privStore slot root =>
    cases deleted <;> simp only [ircTvStep] at pass
    case true => contradiction
    case false =>
      cases pass
      refine ⟨trivial, balance, pin, data, congrArg (fun f => setAt f slot (some root)) slots, ?_⟩
      intro j r fact
      by_cases eq : j = slot
      · simpa [exec, setAt, eq] using fact
      · simpa [exec, setAt, eq] using facts j r (by simpa [setAt, eq] using fact)
  | unknownRelease | unknownWrite =>
    cases deleted <;> simp only [ircTvStep] at pass
    case true => contradiction
    case false =>
      split at pass
      · rename_i zero
        cases pass
        have eq := sameAtZero zero
        subst opt
        exact ⟨trivial, fun r => by simp [zero r], fun r h => by simp [zero r] at h,
          rfl, rfl, facts⟩
      · contradiction


/-- Finite prefixes of CFG runs. The block indices are the validator's order,
so an edge with target index <= source index is a back edge. On a forward
join, claims from any other predecessor are intersected with this edge's facts. -/
structure Point where
  block : Nat
  state : CheckState

inductive AcceptedPath {Payload : Type} (effect : Op → Memory Payload → Memory Payload)
    (entry : Point) (src₀ opt₀ : Memory Payload) : Point → Memory Payload → Memory Payload → Prop where
  | start : AcceptedPath effect entry src₀ opt₀ entry src₀ opt₀
  | instr :
      AcceptedPath effect entry src₀ opt₀ point src opt →
      LiveInputs op src →
      ircTvStep point.state op deleted = .ok next →
      AcceptedPath effect entry src₀ opt₀ ⟨point.block, next⟩ (exec effect op src)
        (if deleted then opt else exec effect op opt)
  | edge (other : CheckState) (target : Nat) :
      AcceptedPath effect entry src₀ opt₀ point src opt →
      SameDebts point.state other →
      (target ≤ point.block → NoDebt point.state ∧ NoDebt other) →
      AcceptedPath effect entry src₀ opt₀ ⟨target, meetSlots point.state other⟩ src opt

private theorem acceptedPath_coupled {Payload : Type} {effect : Op → Memory Payload → Memory Payload}
    {entry point : Point} {src₀ opt₀ src opt : Memory Payload}
    (initial : Coupled entry.state src₀ opt₀)
    (run : AcceptedPath effect entry src₀ opt₀ point src opt) : Coupled point.state src opt := by
  induction run with
  | start => exact initial
  | instr _ live pass ih => exact (irc_tv_step_sound effect ih live pass).2
  | edge _ _ _ _ _ ih =>
    obtain ⟨balance, pin, data, slots, facts⟩ := ih
    refine ⟨balance, pin, data, slots, ?_⟩
    intro s r h
    simp only [meetSlots] at h
    split at h
    · exact facts s r h
    · contradiction

/-- A normal exit and a Wasm32 trap must close all debts. Native terminal
traps may abort with open debts and have no returned state. Every finite
prefix, including a prefix of a looping execution, retains the RC invariant. -/
theorem irc_tv_cfg_sound {Payload Ret : Type}
    {effect : Op → Memory Payload → Memory Payload}
    {entry point : Point} {src₀ opt₀ src opt : Memory Payload}
    (initial : Coupled entry.state src₀ opt₀)
    (run : AcceptedPath effect entry src₀ opt₀ point src opt)
    (allowTrap isTrap : Bool) (exit : (allowTrap && isTrap) = false → NoDebt point.state)
    (readReturn : Memory Payload → Ret) :
    Coupled point.state src opt ∧
    ((allowTrap && isTrap) = false → src = opt ∧ readReturn src = readReturn opt) := by
  have coupled := acceptedPath_coupled initial run
  exact ⟨coupled, fun h =>
    let eq := equalMemory coupled (exit h)
    ⟨eq, congrArg readReturn eq⟩⟩

noncomputable def ircTvCheck (s : CheckState) : List (Op × Bool) → Except Reject CheckState
  | [] => .ok s
  | (op, deleted) :: rest =>
    match ircTvStep s op deleted with
    | .ok next => ircTvCheck next rest
    | .error err => .error err

def emptyState : CheckState := ⟨fun _ => 0, fun _ => none⟩

theorem irc_tv_rejects_unsound_templates (r : Root) (suffix : List (Op × Bool)) :
    ircTvCheck emptyState ((.dec r, true) :: (.inc r, true) :: suffix) = .error .decBeforeInc ∧
    ircTvCheck emptyState ((.inc r, true) :: (.unknownRelease, false) :: suffix) = .error .unprovenRelease ∧
    ircTvCheck emptyState ((.inc r, true) :: (.unknownWrite, false) :: suffix) = .error .unprovenWrite := by
  have owing : ¬NoDebt ⟨setAt (fun _ => 0) r 1, fun _ => none⟩ := by
    intro zero
    simpa [setAt] using zero r
  simp [ircTvCheck, ircTvStep, emptyState, owing]

end PionProofs.InlineRcTv
