import Lean

namespace PionProofs.RtConcurrency

abbrev Tid := { t : Nat // 0 < t }
abbrev ObjId := Nat

/-- Allocation identities are fresh even when the allocator reuses an address. -/
inductive Lifetime where
  | unallocated
  | live
  | destroyed
  deriving DecidableEq

structure Rc where
  lifetime : Lifetime
  owner : Option Tid
  localRc : Nat
  sharedRc : Nat
  counted : Nat
  immortal : Bool
  seenImm : Tid → Bool
  uncounted : Tid → Nat

def Rc.counter (s : Rc) : Nat :=
  if s.owner.isSome then s.localRc else s.sharedRc

def Rc.writeCounter (s : Rc) (n : Nat) : Rc :=
  if s.owner.isSome then { s with localRc := n } else { s with sharedRc := n }

def Rc.access (s : Rc) (t : Tid) : Prop :=
  s.lifetime = .live ∧ (s.owner = none ∨ s.owner = some t)

def Rc.wellFormed (s : Rc) : Prop :=
  (s.immortal = false → s.counted = s.counter) ∧
  s.counted + s.immortal.toNat ≤ s.counter ∧
  (∀ t, s.seenImm t = true → s.immortal = true) ∧
  (∀ t, s.uncounted t > 0 → s.seenImm t = true) ∧
  (s.lifetime ≠ .live → s.counted = 0 ∧ ∀ t, s.uncounted t = 0)

def PION_HEAP_SOFT_CAP_BYTES : Nat := 2 ^ 34
def PION_PTR_SLOT_BYTES : Nat := 8
def PION_MIN_OBJ_BYTES : Nat := 32
def PION_RC_MAX : Nat := 2 ^ 31
def UINT32_MOD : Nat := 2 ^ 32

theorem finite_heap_rc_below_max {objBytes heapRefs : Nat}
    (objMin : PION_MIN_OBJ_BYTES ≤ objBytes)
    (fits : objBytes + PION_PTR_SLOT_BYTES * heapRefs ≤ PION_HEAP_SOFT_CAP_BYTES) :
    heapRefs < PION_RC_MAX := by
  unfold PION_MIN_OBJ_BYTES at objMin
  unfold PION_PTR_SLOT_BYTES PION_HEAP_SOFT_CAP_BYTES at fits
  unfold PION_RC_MAX
  omega

/-- An unchecked increment of a balanced local count
    agrees with the machine word increment, under the heap and temporary bounds. -/
theorem finite_heap_local_rc_no_u32_wrap {s : Rc} {t : Tid} {objBytes heapRefs stackAndTempRefs : Nat}
    (wf : s.wellFormed) (mortal : s.immortal = false) (owned : s.owner = some t)
    (balanced : s.counted = heapRefs + stackAndTempRefs)
    (objMin : PION_MIN_OBJ_BYTES ≤ objBytes)
    (fits : objBytes + PION_PTR_SLOT_BYTES * heapRefs ≤ PION_HEAP_SOFT_CAP_BYTES)
    (tempBound : stackAndTempRefs < PION_RC_MAX) :
    s.localRc + 1 < UINT32_MOD ∧ (UInt32.ofNat (s.localRc + 1)).toNat = s.localRc + 1 := by
  have heapBound := finite_heap_rc_below_max objMin fits
  have localCount : s.counted = s.localRc := by
    simpa [Rc.counter, owned] using wf.1 mortal
  have noWrap : s.localRc + 1 < UINT32_MOD := by
    unfold PION_RC_MAX at heapBound tempBound
    unfold UINT32_MOD
    omega
  exact ⟨noWrap, UInt32.toNat_ofNat_of_lt' noWrap⟩

/-- The pre-increment count fits below the abort threshold. The increment
    itself therefore cannot wrap, including the step that aborts. -/
theorem checked_local_rc_inc_no_u32_wrap (rc : Nat) (valid : rc < PION_RC_MAX) :
    (UInt32.ofNat (rc + 1)).toNat = rc + 1 := by
  apply UInt32.toNat_ofNat_of_lt'
  change rc + 1 < 2 ^ 32
  unfold PION_RC_MAX at valid
  omega

/-- A matching owner can only use the unchecked path with a confirmed cap.
    With an unconfirmed cap the cached tid is outside the owner range. -/
theorem inline_local_rc_no_u32_wrap {s : Rc} {t : Tid}
    {cap objBytes heapRefs stackAndTempRefs owner cached : Nat}
    (hit : owner = cached)
    (validOwner : owner < PION_RC_MAX)
    (unconfirmed : PION_HEAP_SOFT_CAP_BYTES < cap → PION_RC_MAX ≤ cached)
    (wf : s.wellFormed) (mortal : s.immortal = false) (owned : s.owner = some t)
    (balanced : s.counted = heapRefs + stackAndTempRefs)
    (objMin : PION_MIN_OBJ_BYTES ≤ objBytes)
    (fits : objBytes + PION_PTR_SLOT_BYTES * heapRefs ≤ cap)
    (tempBound : stackAndTempRefs < PION_RC_MAX) :
    cap ≤ PION_HEAP_SOFT_CAP_BYTES ∧
    s.localRc + 1 < UINT32_MOD ∧ (UInt32.ofNat (s.localRc + 1)).toNat = s.localRc + 1 := by
  have hcap : cap ≤ PION_HEAP_SOFT_CAP_BYTES := by
    by_cases h : cap ≤ PION_HEAP_SOFT_CAP_BYTES
    · exact h
    · have := unconfirmed (Nat.lt_of_not_ge h)
      omega
  exact ⟨hcap, finite_heap_local_rc_no_u32_wrap wf mortal owned balanced objMin
    (Nat.le_trans fits hcap) tempBound⟩

def Rc.empty : Rc := ⟨.unallocated, none, 0, 0, 0, false, fun _ => false, fun _ => 0⟩

def setAt {α β : Type} [DecidableEq α] (f : α → β) (i : α) (v : β) : α → β :=
  fun j => if j = i then v else f j

/--
One atomic accounting step for an allocation. A counted argument is owned by
the acting thread (the caller supplies the ownership witness). The last counted
decrement linearizes destruction. Once the flags read observes IMMORTAL,
same-thread CoRR prevents a later read from falling back to the counted path.
-/
inductive RcStep : Rc → Rc → Prop where
  | alloc (s : Rc) (t : Tid) (fresh : s.lifetime = .unallocated) :
      RcStep s { Rc.empty with lifetime := .live, owner := some t, localRc := 1, counted := 1 }
  | inc (s : Rc) (t : Tid) (access : s.access t) (held : 0 < s.counted)
      (read : s.seenImm t = false) :
      RcStep s { s.writeCounter (s.counter + 1) with counted := s.counted + 1 }
  | dec (s : Rc) (t : Tid) (access : s.access t) (held : 0 < s.counted)
      (read : s.seenImm t = false) :
      RcStep s { s.writeCounter (s.counter - 1) with
        counted := s.counted - 1
        lifetime := if s.counter = 1 then .destroyed else .live }
  | freeze (s : Rc) (t : Tid) (access : s.access t) (localOwner : s.owner = some t)
      (fits : s.localRc + s.sharedRc < PION_RC_MAX) :
      RcStep s { s with owner := none, localRc := 0, sharedRc := s.localRc }
  | freezeReject (s : Rc) (t : Tid) (access : s.access t) (localOwner : s.owner = some t)
      (overflow : PION_RC_MAX ≤ s.localRc + s.sharedRc) :
      RcStep s s
  | immortalize (s : Rc) (t : Tid) (live : s.lifetime = .live) (frozen : s.owner = none)
      (fresh : s.immortal = false) (held : 0 < s.counted) :
      RcStep s { s with
        immortal := true
        counted := s.counted - 1
        seenImm := setAt s.seenImm t true
        uncounted := setAt s.uncounted t (s.uncounted t + 1) }
  | observe (s : Rc) (t : Tid) (flag : s.immortal = true) :
      RcStep s { s with seenImm := setAt s.seenImm t true }
  | incImm (s : Rc) (t : Tid) (access : s.access t) (read : s.seenImm t = true)
      (held : 0 < s.counted ∨ 0 < s.uncounted t) :
      RcStep s { s with uncounted := setAt s.uncounted t (s.uncounted t + 1) }
  | decImm (s : Rc) (t : Tid) (access : s.access t) (read : s.seenImm t = true)
      (held : 0 < s.uncounted t) :
      RcStep s { s with uncounted := setAt s.uncounted t (s.uncounted t - 1) }
  | decCountedImm (s : Rc) (t : Tid) (access : s.access t) (read : s.seenImm t = true)
      (held : 0 < s.counted) :
      RcStep s { s with counted := s.counted - 1 }
  | handoffHb (s : Rc) (sender to : Tid) (live : s.lifetime = .live)
      (frozen : s.owner = none) (distinct : sender ≠ to) (held : 0 < s.uncounted sender) :
      RcStep s { s with
        seenImm := setAt s.seenImm to (s.seenImm to || s.seenImm sender)
        uncounted := setAt (setAt s.uncounted sender (s.uncounted sender - 1)) to (s.uncounted to + 1) }
  | handoffCounted (s : Rc) (sender to : Tid) (live : s.lifetime = .live) (frozen : s.owner = none)
      (held : 0 < s.counted) :
      RcStep s { s with seenImm := setAt s.seenImm to (s.seenImm to || s.seenImm sender) }

/-- The rejecting freeze step leaves the modeled header intact and excludes the
    guard on the publishing step. -/
theorem freeze_overflow_rejects {s : Rc} {t : Tid} (access : s.access t)
    (owned : s.owner = some t) (overflow : PION_RC_MAX ≤ s.localRc + s.sharedRc) :
    RcStep s s ∧ ¬ s.localRc + s.sharedRc < PION_RC_MAX :=
  ⟨RcStep.freezeReject s t access owned overflow, Nat.not_lt.mpr overflow⟩

private theorem rcStep_wellFormed {s s' : Rc} (step : RcStep s s') (wf : s.wellFormed) :
    s'.wellFormed := by
  rcases wf with ⟨exactCount, bound, observed, uncounted, dead⟩
  cases step with
  | alloc => simp [Rc.wellFormed, Rc.empty, Rc.counter]
  | inc t access held read =>
    rcases access with ⟨live, owner | owner⟩ <;>
      simp_all [Rc.wellFormed, Rc.counter, Rc.writeCounter] <;>
      exact ⟨by omega, observed⟩
  | dec t access held read =>
    have mortal : s.counter = 1 → s.immortal = false := by
      intro one
      cases flag : s.immortal <;> simp_all <;> omega
    have noUncounted : s.counter = 1 → ∀ j, s.uncounted j = 0 := by
      intro one j
      by_cases h : s.uncounted j = 0
      · exact h
      · have seen := uncounted j (by omega)
        have flag := observed j seen
        simp [mortal one] at flag
    rcases access with ⟨live, owner | owner⟩ <;>
      simp_all [Rc.wellFormed, Rc.counter, Rc.writeCounter] <;>
      exact ⟨by omega, observed⟩
  | freeze _ access localOwner _ =>
    exact ⟨by simpa [Rc.counter, localOwner] using exactCount,
      by simpa [Rc.counter, localOwner] using bound, observed, uncounted,
      fun h => False.elim (h access.1)⟩
  | freezeReject => exact ⟨exactCount, bound, observed, uncounted, dead⟩
  | immortalize t live frozen fresh held =>
    refine ⟨by simp, ?_, by simp, ?_, fun h => False.elim (h live)⟩
    · change s.counted - 1 + 1 ≤ s.counter
      simp [fresh] at bound
      omega
    · intro j h
      by_cases eq : j = t
      · simp [setAt, eq]
      · simp [setAt, eq] at h ⊢
        exact uncounted j h
  | observe t flag =>
    refine ⟨exactCount, bound, ?_, ?_, dead⟩
    · intro j h
      exact flag
    · intro j h
      by_cases eq : j = t
      · simp [setAt, eq]
      · simpa [setAt, eq] using uncounted j h
  | incImm t access read held =>
    refine ⟨exactCount, bound, observed, ?_, ?_⟩
    · intro j h
      by_cases eq : j = t
      · simpa [eq] using read
      · apply uncounted
        simpa [setAt, eq] using h
    · intro h
      exact False.elim (h access.1)
  | decImm t access read held =>
    refine ⟨exactCount, bound, observed, ?_, ?_⟩
    · intro j h
      by_cases eq : j = t
      · simpa [eq] using read
      · apply uncounted
        simpa [setAt, eq] using h
    · intro h
      exact False.elim (h access.1)
  | decCountedImm t access read held =>
    have immortal := observed t read
    refine ⟨by simp [immortal], ?_, observed, uncounted, fun h => False.elim (h access.1)⟩
    change s.counted - 1 + s.immortal.toNat ≤ s.counter
    omega
  | handoffHb sender to live frozen distinct held =>
    have seenFrom := uncounted sender held
    refine ⟨exactCount, bound, ?_, ?_, ?_⟩
    · intro j h
      exact observed sender seenFrom
    · intro j h
      by_cases eq : j = to
      · simp [setAt, eq, seenFrom]
      · simp [setAt, eq]
        by_cases before : j = sender
        · simpa [before] using seenFrom
        · apply uncounted
          simpa [setAt, eq, before] using h
    · intro h
      exact False.elim (h live)
  | handoffCounted sender to live frozen held =>
    refine ⟨exactCount, bound, ?_, ?_, dead⟩
    · intro j h
      by_cases eq : j = to
      · subst j
        simp [setAt] at h
        exact h.elim (observed to) (observed sender)
      · exact observed j (by simpa [setAt, eq] using h)
    · intro j h
      have after := uncounted j h
      by_cases eq : j = to
      · subst j
        simp [setAt, after]
      · simpa [setAt, eq] using after

inductive Trace {α : Type} (step : α → α → Prop) (start : α) : α → Prop where
  | refl : Trace step start start
  | next : Trace step start s → step s s' → Trace step start s'

abbrev Heap := ObjId → Rc

inductive HeapStep : Heap → Heap → Prop where
  | object (h : Heap) (o : ObjId) (after : Rc) :
      RcStep (h o) after → HeapStep h (setAt h o after)

private theorem heap_wellFormed {h : Heap}
    (run : Trace HeapStep (fun _ => Rc.empty) h) : ∀ o, (h o).wellFormed := by
  induction run with
  | refl => simp [Rc.empty, Rc.counter, Rc.wellFormed]
  | next _ step ih =>
    cases step with
    | object atId after step =>
      intro o
      by_cases eq : o = atId
      · simpa [setAt, eq] using rcStep_wellFormed step (ih atId)
      · simpa [setAt, eq] using ih o

private theorem destroyed_absorbing {h h' : Heap}
    (run : Trace HeapStep h h') (o : ObjId) (dead : (h o).lifetime = .destroyed) :
    (h' o).lifetime = .destroyed := by
  induction run with
  | refl => exact dead
  | next _ step ih =>
    cases step with
    | object atId after step =>
      by_cases eq : o = atId
      · subst atId
        simp [setAt]
        cases step <;> simp_all [Rc.access]
      · simpa [setAt, eq] using ih

/-- A live reference implies a live allocation. Destruction of an allocation
identity is permanent, so the same allocation cannot be destroyed twice. -/
theorem rc_safety_no_uaf {h : Heap}
    (run : Trace HeapStep (fun _ => Rc.empty) h) (o : ObjId) :
    ((h o).counted > 0 ∨ (∃ t, (h o).uncounted t > 0) → (h o).lifetime = .live) ∧
    ∀ h', Trace HeapStep h h' → (h o).lifetime = .destroyed → (h' o).lifetime = .destroyed := by
  refine ⟨?_, fun _ later => destroyed_absorbing later o⟩
  intro refs
  by_cases live : (h o).lifetime = .live
  · exact live
  · obtain ⟨zero, uncountedZero⟩ := (heap_wellFormed run o).2.2.2.2 live
    rcases refs with hPos | ⟨t, hPos⟩
    · omega
    · have := uncountedZero t
      omega

/-- The caller's counted reference remains pinned after publishing IMMORTAL.
A stale decrement may reduce the other counted references, but a receiver of
an uncounted reference has observed the monotone flag via the handoff. -/
theorem immortalize_corr_sound {h : Heap}
    (run : Trace HeapStep (fun _ => Rc.empty) h) (o : ObjId) :
    (∀ t, (h o).uncounted t > 0 → (h o).seenImm t = true) ∧
    (h o).counted ≤ (h o).counter ∧
    ((h o).immortal = true → 0 < (h o).counter) := by
  obtain ⟨_, bound, _, uncounted, _⟩ := heap_wellFormed run o
  refine ⟨uncounted, by omega, ?_⟩
  intro immortal
  simp [immortal] at bound
  omega

inductive MtPhase where
  | st | switching | mt
  deriving DecidableEq

structure Header where
  owner : Nat
  frozen : Bool
  immortal : Bool

structure MtState where
  mt : MtPhase
  mtFlag : Bool
  stOwner : Option Tid
  temporaryTidOne : Option Tid
  immRoots : List ObjId
  pending : List ObjId
  heap : ObjId → Header

abbrev RootGraph := ObjId → ObjId → Prop

def rootDone (reach : RootGraph) (s : MtState) (r : ObjId) : Prop :=
  (s.heap r).owner = 0 ∧ (s.heap r).immortal = true ∧
  ∀ o, reach r o → (s.heap o).owner = 0 ∧ (s.heap o).frozen = true

def freezeRoot (reach : RootGraph) [DecidableRel reach] (heap : ObjId → Header)
    (r o : ObjId) : Header :=
  if o = r then ⟨0, true, true⟩
  else if reach r o then { heap o with owner := 0, frozen := true }
  else heap o

/-- The winner takes the global root list, then deep-freezes it before the
release store whose value waiting threads read with acquire. -/
inductive MtStep (reach : RootGraph) [DecidableRel reach] : MtState → MtState → Prop where
  | claim (s : MtState) (caller : Tid) (st : s.mt = .st) :
      MtStep reach s { s with
        mt := .switching
        mtFlag := true
        stOwner := s.stOwner.or (some caller)
        temporaryTidOne := if s.stOwner.isSome ∧ s.stOwner ≠ some caller then some caller else none
        pending := s.immRoots
        immRoots := [] }
  | freeze (s : MtState) (r : ObjId) (rest : List ObjId)
      (switching : s.mt = .switching) (work : s.pending = r :: rest) :
      MtStep reach s { s with pending := rest, heap := freezeRoot reach s.heap r }
  | publish (s : MtState) (switching : s.mt = .switching) (empty : s.pending = []) :
      MtStep reach s { s with mt := .mt, temporaryTidOne := none }

theorem enter_mt_complete (reach : RootGraph) [DecidableRel reach]
    {start finish : MtState} (st : start.mt = .st) (run : Trace (MtStep reach) start finish)
    (published : finish.mt = .mt) :
    finish.mtFlag = true ∧ finish.immRoots = [] ∧ finish.temporaryTidOne = none ∧
    (∀ t, start.stOwner = some t → finish.stOwner = some t) ∧
    ∀ r, r ∈ start.immRoots → rootDone reach finish r := by
  have invariant (s : MtState) (path : Trace (MtStep reach) start s) :
      (∀ t, start.stOwner = some t → s.stOwner = some t) ∧
      (s.mt = .st → s.immRoots = start.immRoots) ∧
      (s.mt ≠ .st → s.mtFlag = true ∧ s.immRoots = [] ∧
        ∀ r, r ∈ start.immRoots → r ∈ s.pending ∨ rootDone reach s r) ∧
      (s.mt = .mt → s.pending = [] ∧ s.temporaryTidOne = none) := by
    induction path with
    | refl => simp [st]
    | @next s _ _ step ih =>
      obtain ⟨owner, roots, switched, complete⟩ := ih
      cases step with
      | claim caller h =>
        refine ⟨?_, by simp, fun _ => ⟨rfl, rfl, ?_⟩, by simp⟩
        · intro t bound
          simp [owner t bound]
        · intro r registered
          exact Or.inl (roots h ▸ registered)
      | freeze r rest h work =>
        obtain ⟨flag, empty, done⟩ := switched (by simp [h])
        refine ⟨owner, by simp [h], fun _ => ⟨flag, empty, ?_⟩, by simp [h]⟩
        intro q registered
        rcases done q registered with pending | completed
        · rw [work, List.mem_cons] at pending
          rcases pending with eq | stillPending
          · subst q
            right
            refine ⟨by simp [freezeRoot], by simp [freezeRoot], ?_⟩
            intro o child
            by_cases eq : o = r <;> simp [freezeRoot, eq, child]
          · exact Or.inl stillPending
        · right
          obtain ⟨rootOwner, immortal, children⟩ := completed
          refine ⟨?_, ?_, ?_⟩
          · change (freezeRoot reach s.heap r q).owner = 0
            unfold freezeRoot
            split <;> rename_i eq
            · rfl
            · split <;> simp [rootOwner]
          · change (freezeRoot reach s.heap r q).immortal = true
            unfold freezeRoot
            split
            · rfl
            · split <;> simp [immortal]
          · intro o child
            obtain ⟨frozenOwner, frozen⟩ := children o child
            change (freezeRoot reach s.heap r o).owner = 0 ∧
              (freezeRoot reach s.heap r o).frozen = true
            unfold freezeRoot
            split
            · simp
            · split <;> simp [frozenOwner, frozen]
      | publish h empty =>
        obtain ⟨flag, rootsEmpty, done⟩ := switched (by simp [h])
        exact ⟨owner, by simp, fun _ => ⟨flag, rootsEmpty, done⟩, fun _ => ⟨empty, rfl⟩⟩
  obtain ⟨owner, _, switched, complete⟩ := invariant finish run
  obtain ⟨flag, rootsEmpty, done⟩ := switched (by simp [published])
  obtain ⟨pendingEmpty, restored⟩ := complete published
  exact ⟨flag, rootsEmpty, restored, owner, fun r registered => by simpa [pendingEmpty] using done r registered⟩

structure OwnerWrite where
  writer : Tid
  value : Nat

structure MutexState where
  heldBy : Option Tid
  payload : ObjId
  writes : List OwnerWrite

/-- The owner cell is written after acquiring the platform mutex and cleared
before releasing it. A replacement publishes its payload in the same release. -/
inductive MutexStep : MutexState → MutexState → Prop where
  | acquire (s : MutexState) (t : Tid) (free : s.heldBy = none) :
      MutexStep s { s with heldBy := some t, writes := ⟨t, t.val⟩ :: s.writes }
  | release (s : MutexState) (t : Tid) (payload : ObjId) (held : s.heldBy = some t) :
      MutexStep s { heldBy := none, payload, writes := ⟨t, 0⟩ :: s.writes }

/-- The newest write is first. CoWR and sequenced-before prevent a read from
skipping past a write by its own thread, even for a relaxed owner-cell read. -/
inductive OwnerRead (t : Tid) : List OwnerWrite → Nat → Prop where
  | initial : OwnerRead t [] 0
  | newest (w : OwnerWrite) (tail : List OwnerWrite) : OwnerRead t (w :: tail) w.value
  | older (w : OwnerWrite) (tail : List OwnerWrite) (v : Nat) :
      w.writer ≠ t → OwnerRead t tail v → OwnerRead t (w :: tail) v

theorem mutex_owner_tid_exact {p : ObjId} {s : MutexState}
    (run : Trace MutexStep ⟨none, p, []⟩ s) {t : Tid} {v : Nat}
    (read : OwnerRead t s.writes v) :
    v = t.val ↔ s.heldBy = some t := by
  induction run generalizing t v with
  | refl =>
    cases read
    have := t.property
    simp
    omega
  | next _ step ih =>
    cases step with
    | acquire owner free =>
      cases read with
      | newest =>
        simp only [Option.some.injEq]
        exact ⟨fun eq => Subtype.ext eq, fun eq => congrArg Subtype.val eq⟩
      | older _ _ _ other read =>
        rw [ih read, free]
        simp [other]
    | release owner payload held =>
      cases read with
      | newest =>
        have := t.property
        simp
        omega
      | older _ _ _ other read =>
        rw [ih read, held]
        simp [other]

end PionProofs.RtConcurrency
