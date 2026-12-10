/-
Wave AA2 formal verification (`compiler/src/core/inline_rc.pion`):
  1. `SingleSite`: Exact state-machine bisimulation between the inlined QBE SSA
     fast path (`@_rci_*` / `@_rcd_*`, including 32-bit modular wrap, the
     zero-reaching decrement delegated to `pion_rc_dec`, the `isImmortal` flag
     check that every `owner_tid` miss takes first (immortal objects are a
     no-op in ST and MT alike, with no call and no `pion_mt_flag` load), the
     MT non-immortal miss delegation and post-split `phi` predecessor
     remapping)
     and the C runtime `pion_rc_inc` / `pion_rc_dec` in `runtime/pion_rt.c`
     (thread-owned check `owner_tid == cur_tid && cur_tid != 0` first, then
     `PION_FLAG_IMMORTAL`, then ST plain / MT atomic `shared_rc`).
     Each site compares `owner_tid` with the function's cached `%_rc_tid`
     (entry-block prologue: `pion_mt_flag ? pion_cur_tid() : 1`). The cache
     invariant `CacheOk` (`%_rc_tid` is non-zero and equals the runtime's
     current tid) holds after the prologue and is preserved by
     `pion_enter_mt()`, which gives the entering thread tid `1`, so a function
     whose prologue ran single-threaded stays exact after its own thread
     enters MT. A stale cache (another thread entered MT) is exact on every
     object it does not claim (`stale_cache_{inc,dec}_exact`: the site misses
     and either skips an immortal object, which `HeapWf` keeps unowned, or
     calls the runtime). `HeapWf` (immortal => `owner_tid == 0`) is
     preserved by the runtime and the inlined sites.
     Scope boundary: models the flag/owner_tid/counter state machine of one
     thread; the MT `shared_rc` atomics are opaque (`mtInc` / `mtDec`); does not
     model memory ordering or the freeze/adoption protocols.
  2. `MaskEquiv`: Compositional semantic equivalence for any selection mask
     `mask : Nat -> Bool` under `CacheOk`-preserving program steps, proving that
     arbitrary selective RC expansion preserves observable state and destruction
     traces regardless of how AA2-2's heuristic selects candidate sites.
     Scope boundary: proves soundness of arbitrary subset masking, not
     optimality or dominance properties of AA2-2's block-order heuristic.
  3. `ForwardDag`: Strictly-forward CFG acyclic certificate
     (`forall (u, v) in E, u < v -> not (exists cycle)`), proving soundness of
     AA2-3's O(V + E) linear check that skips Tarjan SCC on forward-only CFGs,
     plus entry-reachability exclusion for AA2-1.

Plain kernel checks, no proof holes, standard axioms only
(`propext`, `Classical.choice`, `Quot.sound`).
-/

namespace PionWaveAA2InlineRc

/-! ## 1. Single-site RC inline expansion bisimulation -/
namespace SingleSite

abbrev Ptr := Nat

structure RcHeader where
  ownerTid : UInt32
  localRc  : UInt32
  sharedRc : UInt32
  flags    : UInt16
  deriving DecidableEq

/-- One thread's view: the global MT flag, this thread's TLS tid (`0` until
    assigned), the heap and the destruction trace. -/
structure HeapState where
  mtFlag    : UInt32
  tlsTid    : UInt32
  objs      : Ptr → Option RcHeader
  destroyed : List Ptr

def updateObj (objs : Ptr → Option RcHeader) (p : Ptr) (h : RcHeader) :
    Ptr → Option RcHeader :=
  fun q => if q == p then some h else objs q

def isImmortal (h : RcHeader) : Bool :=
  (h.flags &&& (2 : UInt16)) != (0 : UInt16)

/-- `cur_tid` as `pion_rc_inc` / `pion_rc_dec` compute it: `1` while
    single-threaded, else the TLS tid. -/
def rtTid (st : HeapState) : UInt32 :=
  if st.mtFlag == 0 then 1 else st.tlsTid

/-- Cached `%_rc_tid` is exact: non-zero and equal to the runtime tid. -/
def CacheOk (t : UInt32) (st : HeapState) : Prop :=
  t ≠ 0 ∧ t = rtTid st

/-- Reference runtime semantics of `pion_rc_inc(p)`; `mtInc` is the opaque
    atomic `shared_rc` increment. -/
def rtRcInc (mtInc : HeapState → Ptr → HeapState) (st : HeapState) (p : Ptr) :
    HeapState :=
  if p == 0 then st
  else
    match st.objs p with
    | none => st
    | some h =>
      if h.ownerTid == rtTid st && rtTid st != 0 then
        { st with objs := updateObj st.objs p { h with localRc := h.localRc + 1 } }
      else if isImmortal h then
        st
      else if st.mtFlag == 0 then
        { st with objs := updateObj st.objs p { h with sharedRc := h.sharedRc + 1 } }
      else
        mtInc st p

/-- Reference runtime semantics of `pion_rc_dec(p)`: the owner destroys at
    `local_rc == 0` unless MT `shared_rc != 0`; `mtDec` is the opaque atomic
    `shared_rc` decrement. -/
def rtRcDec (mtDec : HeapState → Ptr → HeapState) (st : HeapState) (p : Ptr) :
    HeapState :=
  if p == 0 then st
  else
    match st.objs p with
    | none => st
    | some h =>
      if h.ownerTid == rtTid st && rtTid st != 0 then
        let r1 := h.localRc - 1
        let st1 := { st with objs := updateObj st.objs p { h with localRc := r1 } }
        if r1 == 0 && (st.mtFlag == 0 || h.sharedRc == 0) then
          { st1 with destroyed := st1.destroyed ++ [p] }
        else st1
      else if isImmortal h then
        st
      else if st.mtFlag == 0 then
        let r1 := h.sharedRc - 1
        let st1 := { st with objs := updateObj st.objs p { h with sharedRc := r1 } }
        if r1 == 0 then { st1 with destroyed := st1.destroyed ++ [p] } else st1
      else
        mtDec st p

/-- Counter field selected by the `phi` in `@_rci_fast_*` / `@_rcd_fast_*`:
    `localSlot` corresponds to `arg - 20` (`local_rc`, from `@_rc*_nn_*`),
    `sharedSlot` corresponds to `arg - 16` (`shared_rc`, from `@_rc*_shr_*`). -/
inductive RcSlot where
  | localSlot
  | sharedSlot
  deriving DecidableEq

/-- Predecessor label entering `@_rc*_fast_*`. -/
inductive FastPred where
  | fromNn
  | fromShr
  deriving DecidableEq

/-- Exact `phi @_rc*_nn_* %la, @_rc*_shr_* %sa` address selection. -/
def fastPhiSlot : FastPred → RcSlot
  | .fromNn  => .localSlot
  | .fromShr => .sharedSlot

def readSlot (h : RcHeader) : RcSlot → UInt32
  | .localSlot  => h.localRc
  | .sharedSlot => h.sharedRc

def writeSlot (h : RcHeader) (slot : RcSlot) (v : UInt32) : RcHeader :=
  match slot with
  | .localSlot  => { h with localRc := v }
  | .sharedSlot => { h with sharedRc := v }

/-- `@_rc*_nn_*` -> `@_rc*_miss_*` -> `@_rc*_shr_*` routing to the fast block:
    `owner_tid == %_rc_tid` hits `local_rc`; a miss first skips immortals
    (`none`, to `@_rc*_end_*`), then reads `pion_mt_flag`: MT goes to the slow
    call (`none` too; the caller tells the two apart by `isImmortal`), ST takes
    `shared_rc`. -/
def fastPred? (t : UInt32) (st : HeapState) (h : RcHeader) : Option FastPred :=
  if h.ownerTid == t then some .fromNn
  else if isImmortal h then none
  else if st.mtFlag != 0 then none
  else some .fromShr

/-- Block-by-block execution of the inlined `pion_rc_inc` template with cached
    tid `t` (`@_rci_nn`, `@_rci_miss`, `@_rci_shr`, `@_rci_fast`, `@_rci_slow`,
    `@_rci_end`); `@_rci_slow` calls the runtime `pion_rc_inc`. -/
def inlineRcInc (mtInc : HeapState → Ptr → HeapState) (t : UInt32)
    (st : HeapState) (p : Ptr) : HeapState :=
  if p == 0 then st
  else
    match st.objs p with
    | none => st
    | some h =>
      match fastPred? t st h with
      | some pred =>
        let slot := fastPhiSlot pred
        { st with objs := updateObj st.objs p (writeSlot h slot (readSlot h slot + 1)) }
      | none =>
        if isImmortal h then st else rtRcInc mtInc st p

/-- Block-by-block execution of the inlined `pion_rc_dec` template with cached
    tid `t` (`@_rcd_nn`, `@_rcd_miss`, `@_rcd_shr`, `@_rcd_fast`, `@_rcd_st`,
    `@_rcd_slow`, `@_rcd_end`): a decrement that would reach zero stores
    nothing and calls the runtime `pion_rc_dec` on the untouched header. -/
def inlineRcDec (mtDec : HeapState → Ptr → HeapState) (t : UInt32)
    (st : HeapState) (p : Ptr) : HeapState :=
  if p == 0 then st
  else
    match st.objs p with
    | none => st
    | some h =>
      match fastPred? t st h with
      | some pred =>
        let slot := fastPhiSlot pred
        let r1 := readSlot h slot - 1
        if r1 != 0 then { st with objs := updateObj st.objs p (writeSlot h slot r1) }
        else rtRcDec mtDec st p
      | none =>
        if isImmortal h then st else rtRcDec mtDec st p

theorem inline_rc_inc_bisim (mtInc : HeapState → Ptr → HeapState)
    (t : UInt32) (st : HeapState) (p : Ptr) (hc : CacheOk t st) :
    inlineRcInc mtInc t st p = rtRcInc mtInc st p := by
  obtain ⟨ht0, htid⟩ := hc
  subst htid
  unfold inlineRcInc
  by_cases hp : (p == 0) = true
  · simp [hp, rtRcInc]
  · simp only [hp]
    cases hobj : st.objs p with
    | none => simp [rtRcInc, hp, hobj]
    | some h =>
      simp only []
      by_cases hhit : h.ownerTid = rtTid st
      · have hrt : (h.ownerTid == rtTid st && rtTid st != 0) = true := by
          simp [hhit, ht0]
        simp [fastPred?, hhit, fastPhiSlot, readSlot, writeSlot, rtRcInc, hp, hobj, ht0]
      · have hrt : (h.ownerTid == rtTid st && rtTid st != 0) = false := by
          simp [hhit]
        by_cases himm : isImmortal h = true
        · simp [fastPred?, hhit, himm, rtRcInc, hp, hobj, hrt]
        · by_cases hmt : (st.mtFlag != 0) = true
          · simp [fastPred?, hhit, himm, hmt]
          · have hmt0 : st.mtFlag = 0 := by simpa using hmt
            simp [fastPred?, hhit, himm, fastPhiSlot, readSlot, writeSlot,
              rtRcInc, hp, hobj, hrt, hmt0]

theorem inline_rc_dec_bisim (mtDec : HeapState → Ptr → HeapState)
    (t : UInt32) (st : HeapState) (p : Ptr) (hc : CacheOk t st) :
    inlineRcDec mtDec t st p = rtRcDec mtDec st p := by
  obtain ⟨ht0, htid⟩ := hc
  subst htid
  unfold inlineRcDec
  by_cases hp : (p == 0) = true
  · simp [hp, rtRcDec]
  · simp only [hp]
    cases hobj : st.objs p with
    | none => simp [rtRcDec, hp, hobj]
    | some h =>
      simp only []
      by_cases hhit : h.ownerTid = rtTid st
      · have hrt : (h.ownerTid == rtTid st && rtTid st != 0) = true := by
          simp [hhit, ht0]
        by_cases hz : (h.localRc - 1 != 0) = true
        · have hz' : (h.localRc - 1 == 0) = false := by simpa [bne] using hz
          simp [fastPred?, hhit, fastPhiSlot, readSlot, writeSlot, hz, rtRcDec, hp, hobj,
            ht0, hz']
        · simp [fastPred?, hhit, fastPhiSlot, readSlot, hz]
      · have hrt : (h.ownerTid == rtTid st && rtTid st != 0) = false := by
          simp [hhit]
        by_cases himm : isImmortal h = true
        · simp [fastPred?, hhit, himm, rtRcDec, hp, hobj, hrt]
        · by_cases hmt : (st.mtFlag != 0) = true
          · simp [fastPred?, hhit, himm, hmt]
          · have hmt0 : st.mtFlag = 0 := by simpa using hmt
            by_cases hz : (h.sharedRc - 1 != 0) = true
            · have hz' : (h.sharedRc - 1 == 0) = false := by simpa [bne] using hz
              simp [fastPred?, hhit, himm, fastPhiSlot, readSlot, writeSlot, hz,
                rtRcDec, hp, hobj, hrt, hmt0, hz']
            · simp [fastPred?, hhit, hmt, himm, fastPhiSlot, readSlot, hz]

/-- A stale cache is safe on every object it does not claim: in MT, when no
    object at `p` has `ownerTid = t` (e.g. a frame whose prologue cached
    `%_rc_tid = 1` single-threaded before another thread called
    `pion_enter_mt()` and took tid `1`, touching objects owned by its own new
    tid `>= 2` or frozen with `ownerTid = 0`), every expanded inc site misses;
    an immortal object (unowned, `hwf`) is skipped exactly as the runtime skips
    it, and any other re-reads `pion_mt_flag` and calls the runtime
    `pion_rc_inc`: no non-atomic write happens on the inline path and the result
    is the runtime's. -/
theorem stale_cache_inc_exact (mtInc : HeapState → Ptr → HeapState)
    (t : UInt32) (st : HeapState) (p : Ptr) (hmt : st.mtFlag ≠ 0)
    (hne : ∀ h, st.objs p = some h → h.ownerTid ≠ t)
    (hwf : ∀ h, st.objs p = some h → isImmortal h = true → h.ownerTid = 0) :
    inlineRcInc mtInc t st p = rtRcInc mtInc st p := by
  unfold inlineRcInc
  by_cases hp : (p == 0) = true
  · simp [hp, rtRcInc]
  · simp only [hp]
    cases hobj : st.objs p with
    | none => simp [rtRcInc, hp, hobj]
    | some h =>
      have hot : h.ownerTid ≠ t := hne h hobj
      by_cases himm : isImmortal h = true
      · have hrt : (h.ownerTid == rtTid st && rtTid st != 0) = false := by
          rw [hwf h hobj himm]
          by_cases hr : rtTid st = 0
          · simp [hr]
          · have hr' : (0 : UInt32) ≠ rtTid st := fun e => hr e.symm
            simp [hr']
        simp [fastPred?, hot, himm, rtRcInc, hp, hobj, hrt]
      · simp [fastPred?, hot, himm, hmt]

/-- Decrement counterpart of `stale_cache_inc_exact`. -/
theorem stale_cache_dec_exact (mtDec : HeapState → Ptr → HeapState)
    (t : UInt32) (st : HeapState) (p : Ptr) (hmt : st.mtFlag ≠ 0)
    (hne : ∀ h, st.objs p = some h → h.ownerTid ≠ t)
    (hwf : ∀ h, st.objs p = some h → isImmortal h = true → h.ownerTid = 0) :
    inlineRcDec mtDec t st p = rtRcDec mtDec st p := by
  unfold inlineRcDec
  by_cases hp : (p == 0) = true
  · simp [hp, rtRcDec]
  · simp only [hp]
    cases hobj : st.objs p with
    | none => simp [rtRcDec, hp, hobj]
    | some h =>
      have hot : h.ownerTid ≠ t := hne h hobj
      by_cases himm : isImmortal h = true
      · have hrt : (h.ownerTid == rtTid st && rtTid st != 0) = false := by
          rw [hwf h hobj himm]
          by_cases hr : rtTid st = 0
          · simp [hr]
          · have hr' : (0 : UInt32) ≠ rtTid st := fun e => hr e.symm
            simp [hr']
        simp [fastPred?, hot, himm, rtRcDec, hp, hobj, hrt]
      · simp [fastPred?, hot, himm, hmt]

/-- An `owner_tid` miss on an immortal object leaves the heap state unchanged
    on the inline path in ST and MT alike: the result is `st` for every
    `mtInc` / `mtDec` and every `mtFlag`. This theorem proves only that the
    state is unchanged; that the site calls no runtime function and loads no
    `pion_mt_flag` follows from the inline template's control flow (the
    immortal check branches straight to `@_rc*_end_*`), which the SSA
    assertions in `backend_test.pion` and `tests/e2e/mt_inline_rc` check. -/
theorem inline_immortal_miss_noop (mtInc mtDec : HeapState → Ptr → HeapState)
    (t : UInt32) (st : HeapState) (p : Ptr) (h : RcHeader) (hp : p ≠ 0)
    (hobj : st.objs p = some h) (hot : h.ownerTid ≠ t) (himm : isImmortal h = true) :
    inlineRcInc mtInc t st p = st ∧ inlineRcDec mtDec t st p = st := by
  have hp' : (p == 0) = false := beq_false_of_ne hp
  constructor
  · simp [inlineRcInc, fastPred?, hp', hobj, hot, himm]
  · simp [inlineRcDec, fastPred?, hp', hobj, hot, himm]

/-- Heap well-formedness matching `runtime/pion_rt.c`: every immortal object has
    `ownerTid = 0` (`pion_rc_immortalize` clears `owner_tid` or defers until
    `pion_enter_mt()` freezes the root, and static immortal headers are emitted
    with `owner_tid = 0`). -/
def HeapWf (st : HeapState) : Prop :=
  ∀ p h, st.objs p = some h → isImmortal h = true → h.ownerTid = 0

/-- Preservation of `HeapWf` across an opaque transition. -/
def PreservesWf (op : HeapState → HeapState) : Prop :=
  ∀ st, HeapWf st → HeapWf (op st)

private theorem updateObj_preserves_wf (st : HeapState) (p : Ptr) (h h' : RcHeader)
    (hwf : HeapWf st) (hobj : st.objs p = some h)
    (hflags : h'.flags = h.flags) (hot : h'.ownerTid = h.ownerTid) :
    HeapWf { st with objs := updateObj st.objs p h' } := by
  intro q hq hqobj hqimm
  unfold updateObj at hqobj
  by_cases hqp : (q == p) = true
  · simp only [hqp, ite_true, Option.some.injEq] at hqobj
    subst hqobj
    have himm_h : isImmortal h = true := by
      unfold isImmortal at hqimm ⊢
      rw [← hflags]
      exact hqimm
    rw [hot]
    exact hwf p h hobj himm_h
  · simp only [hqp] at hqobj
    exact hwf q hq hqobj hqimm

theorem rt_rc_inc_preserves_wf (mtInc : HeapState → Ptr → HeapState)
    (hmt_wf : ∀ p, PreservesWf (fun st => mtInc st p))
    (st : HeapState) (p : Ptr) (hwf : HeapWf st) :
    HeapWf (rtRcInc mtInc st p) := by
  unfold rtRcInc
  split
  · exact hwf
  · split
    · exact hwf
    · rename_i h hobj
      split
      · exact updateObj_preserves_wf st p h _ hwf hobj rfl rfl
      · split
        · exact hwf
        · split
          · exact updateObj_preserves_wf st p h _ hwf hobj rfl rfl
          · exact hmt_wf p st hwf

theorem rt_rc_dec_preserves_wf (mtDec : HeapState → Ptr → HeapState)
    (hmt_wf : ∀ p, PreservesWf (fun st => mtDec st p))
    (st : HeapState) (p : Ptr) (hwf : HeapWf st) :
    HeapWf (rtRcDec mtDec st p) := by
  unfold rtRcDec
  split
  · exact hwf
  · split
    · exact hwf
    · rename_i h hobj
      have hl := updateObj_preserves_wf st p h { h with localRc := h.localRc - 1 } hwf hobj rfl rfl
      have hs := updateObj_preserves_wf st p h { h with sharedRc := h.sharedRc - 1 } hwf hobj rfl rfl
      split
      · dsimp only
        split
        · exact hl
        · exact hl
      · split
        · exact hwf
        · split
          · dsimp only
            split
            · exact hs
            · exact hs
          · exact hmt_wf p st hwf

theorem inline_rc_inc_preserves_wf (mtInc : HeapState → Ptr → HeapState)
    (hmt_wf : ∀ p, PreservesWf (fun st => mtInc st p))
    (t : UInt32) (st : HeapState) (p : Ptr) (hc : CacheOk t st) (hwf : HeapWf st) :
    HeapWf (inlineRcInc mtInc t st p) := by
  rw [inline_rc_inc_bisim mtInc t st p hc]
  exact rt_rc_inc_preserves_wf mtInc hmt_wf st p hwf

theorem inline_rc_dec_preserves_wf (mtDec : HeapState → Ptr → HeapState)
    (hmt_wf : ∀ p, PreservesWf (fun st => mtDec st p))
    (t : UInt32) (st : HeapState) (p : Ptr) (hc : CacheOk t st) (hwf : HeapWf st) :
    HeapWf (inlineRcDec mtDec t st p) := by
  rw [inline_rc_dec_bisim mtDec t st p hc]
  exact rt_rc_dec_preserves_wf mtDec hmt_wf st p hwf

/-- `pion_cur_tid()`: `1` in ST; in MT the TLS tid, lazily set to a fresh
    non-zero tid for a foreign thread. -/
def curTidCall (fresh : UInt32) (st : HeapState) : HeapState × UInt32 :=
  if st.mtFlag == 0 then (st, 1)
  else if st.tlsTid != 0 then (st, st.tlsTid)
  else ({ st with tlsTid := fresh }, fresh)

/-- Entry-block prologue: `%_rc_tid = pion_mt_flag ? pion_cur_tid() : 1`. -/
def prologue (fresh : UInt32) (st : HeapState) : HeapState × UInt32 :=
  if st.mtFlag != 0 then curTidCall fresh st else (st, 1)

theorem prologue_cache_ok (fresh : UInt32) (hfresh : fresh ≠ 0) (st : HeapState) :
    CacheOk (prologue fresh st).2 (prologue fresh st).1 := by
  unfold prologue curTidCall CacheOk rtTid
  by_cases hmt : st.mtFlag = 0
  · simp [hmt]
  · by_cases htls : st.tlsTid = 0
    · simp [hmt, htls, hfresh]
    · simp [hmt, htls]

/-- `pion_enter_mt()` on the calling thread: publishes MT, gives the thread tid
    `1` when it has none, and freezes/immortalizes roots (`freeze`). -/
def enterMt (freeze : (Ptr → Option RcHeader) → (Ptr → Option RcHeader))
    (st : HeapState) : HeapState :=
  if st.mtFlag == 0 then
    { st with mtFlag := 1, tlsTid := (if st.tlsTid == 0 then 1 else st.tlsTid),
              objs := freeze st.objs }
  else st

/-- A function whose prologue ran single-threaded keeps an exact cache when
    **its own thread** calls `pion_enter_mt()` (`HeapState` is that thread's
    view, so `enterMt` here is a call from the current thread), given that
    single-threaded threads have no tid other than `1` (tids are only handed out
    by `pion_tls_mt` in MT). When another thread enters MT instead, it takes tid
    `1` and this frame's cache goes stale: `stale_cache_inc_exact` /
    `stale_cache_dec_exact` cover objects not owned by tid `1`, and `SPEC.md`
    (`pion_enter_mt`) forbids the remaining case, a live frame on another thread
    holding unfrozen single-threaded objects. -/
theorem enter_mt_preserves_cache (freeze : (Ptr → Option RcHeader) → (Ptr → Option RcHeader))
    (t : UInt32) (st : HeapState) (hc : CacheOk t st)
    (hst : st.mtFlag = 0 → st.tlsTid = 0 ∨ st.tlsTid = 1) :
    CacheOk t (enterMt freeze st) := by
  obtain ⟨ht0, htid⟩ := hc
  unfold enterMt
  by_cases hmt : st.mtFlag = 0
  · have ht1 : t = 1 := by simpa [rtTid, hmt] using htid
    refine ⟨ht0, ?_⟩
    rcases hst hmt with h0 | h1
    · simp [rtTid, hmt, h0, ht1]
    · simp [rtTid, hmt, h1, ht1]
  · have hb : (st.mtFlag == 0) = false := by simp [hmt]
    simp only [hb, Bool.false_eq_true, ite_false]
    exact ⟨ht0, htid⟩

theorem rc_inc_wrap32 :
    ((0xFFFFFFFF : UInt32) + (1 : UInt32)) = (0 : UInt32) := by
  decide

/-- In ST non-null non-immortal `pion_rc_dec`, the object is destroyed exactly
    once iff the selected 32-bit counter decrements to zero. -/
theorem inline_rc_dec_destroy_exact_once
    (mtDec : HeapState → Ptr → HeapState) (st : HeapState) (p : Ptr) (h : RcHeader)
    (hc : CacheOk 1 st)
    (hp : p ≠ 0) (hmt : st.mtFlag = 0) (hobj : st.objs p = some h)
    (hmut : isImmortal h = false) :
    let cur := if h.ownerTid == 1 then h.localRc else h.sharedRc
    (inlineRcDec mtDec 1 st p).destroyed =
      if cur - 1 == 0 then st.destroyed ++ [p] else st.destroyed := by
  rw [inline_rc_dec_bisim mtDec 1 st p hc]
  unfold rtRcDec
  have hp' : (p == 0) = false := beq_false_of_ne hp
  have hrt : rtTid st = 1 := by simp [rtTid, hmt]
  simp only [hp', hobj, hrt, hmut, hmt, Bool.false_eq_true, ite_false]
  by_cases hot : h.ownerTid = 1
  · by_cases hz : (h.localRc - 1 == 0) = true <;> simp [hot, hz]
  · by_cases hz : (h.sharedRc - 1 == 0) = true <;> simp [hot, hz]

/-- Post-split `phi` predecessor remapping:
    when basic block `orig` is split by inline RC expansion so its exiting tail
    block becomes `tail = remap orig`, rewriting every `phi` arm predecessor `l`
    to `remap l` preserves exact `phi` evaluation when entering from `tail`,
    provided `remap` is injective on arm labels. -/
def rewritePhiArms {Lbl Val : Type} (remap : Lbl → Lbl)
    (arms : List (Lbl × Val)) : List (Lbl × Val) :=
  arms.map (fun (l, v) => (remap l, v))

def evalPhi {Lbl Val : Type} [DecidableEq Lbl]
    (arms : List (Lbl × Val)) (pred : Lbl) : Option Val :=
  match arms with
  | [] => none
  | (l, v) :: rest => if l == pred then some v else evalPhi rest pred

theorem phi_remap_bisim {Lbl Val : Type} [DecidableEq Lbl]
    (remap : Lbl → Lbl)
    (hinj : ∀ a b, remap a = remap b → a = b)
    (arms : List (Lbl × Val)) (orig : Lbl) :
    evalPhi (rewritePhiArms remap arms) (remap orig) = evalPhi arms orig := by
  induction arms with
  | nil => rfl
  | cons arm rest ih =>
    rcases arm with ⟨l, v⟩
    change evalPhi ((remap l, v) :: rewritePhiArms remap rest) (remap orig) =
      evalPhi ((l, v) :: rest) orig
    simp only [evalPhi]
    by_cases heq : l = orig
    · subst heq
      simp
    · have hne : remap l ≠ remap orig := fun h => heq (hinj l orig h)
      have hb1 : (l == orig) = false := beq_false_of_ne heq
      have hb2 : (remap l == remap orig) = false := beq_false_of_ne hne
      simp [hb1, hb2, ih]

end SingleSite

/-! ## 2. Compositional equivalence for arbitrary selection masks -/
namespace MaskEquiv

open SingleSite

inductive Inst where
  | rcInc (p : Ptr)
  | rcDec (p : Ptr)
  | other (f : HeapState → HeapState)

/-- A step keeps the cached tid exact (it may call `pion_enter_mt()`, see
    `enter_mt_preserves_cache`). -/
def PreservesCache (t : UInt32) (f : HeapState → HeapState) : Prop :=
  ∀ st, CacheOk t st → CacheOk t (f st)

/-- Every non-RC instruction in `prog` keeps the cached tid exact. -/
def ProgOtherCache (t : UInt32) : List Inst → Prop
  | [] => True
  | .other f :: rest => PreservesCache t f ∧ ProgOtherCache t rest
  | _ :: rest => ProgOtherCache t rest

def stepRef (mtInc mtDec : HeapState → Ptr → HeapState)
    (ins : Inst) (st : HeapState) : HeapState :=
  match ins with
  | .rcInc p => rtRcInc mtInc st p
  | .rcDec p => rtRcDec mtDec st p
  | .other f => f st

def stepMask (mtInc mtDec : HeapState → Ptr → HeapState) (t : UInt32)
    (expand : Bool) (ins : Inst) (st : HeapState) : HeapState :=
  match ins with
  | .rcInc p => if expand then inlineRcInc mtInc t st p else rtRcInc mtInc st p
  | .rcDec p => if expand then inlineRcDec mtDec t st p else rtRcDec mtDec st p
  | .other f => f st

def execRef (mtInc mtDec : HeapState → Ptr → HeapState)
    (prog : List Inst) (st : HeapState) : HeapState :=
  match prog with
  | [] => st
  | ins :: rest => execRef mtInc mtDec rest (stepRef mtInc mtDec ins st)

def execWithMask (mtInc mtDec : HeapState → Ptr → HeapState) (t : UInt32)
    (mask : Nat → Bool) (idx : Nat) (prog : List Inst) (st : HeapState) :
    HeapState :=
  match prog with
  | [] => st
  | ins :: rest =>
    execWithMask mtInc mtDec t mask (idx + 1) rest
      (stepMask mtInc mtDec t (mask idx) ins st)

theorem step_mask_equiv (mtInc mtDec : HeapState → Ptr → HeapState) (t : UInt32)
    (expand : Bool) (ins : Inst) (st : HeapState) (hc : CacheOk t st) :
    stepMask mtInc mtDec t expand ins st = stepRef mtInc mtDec ins st := by
  cases ins with
  | rcInc p =>
    cases expand with
    | false => rfl
    | true => exact inline_rc_inc_bisim mtInc t st p hc
  | rcDec p =>
    cases expand with
    | false => rfl
    | true => exact inline_rc_dec_bisim mtDec t st p hc
  | other f => rfl

/-- Any subset selection mask `mask : Nat → Bool` produces the exact same final
    heap state and destruction trace as unexpanded runtime RC calls, given an
    exact cached tid at entry (`prologue_cache_ok`) and steps that keep it exact
    (RC steps and the runtime's atomic paths never change `mtFlag` / `tlsTid`). -/
theorem exec_with_mask_equiv (mtInc mtDec : HeapState → Ptr → HeapState) (t : UInt32)
    (mask : Nat → Bool) (idx : Nat) (prog : List Inst) (st : HeapState)
    (hc : CacheOk t st)
    (hinc : ∀ p, PreservesCache t (fun s => mtInc s p))
    (hdec : ∀ p, PreservesCache t (fun s => mtDec s p))
    (hprog : ProgOtherCache t prog) :
    execWithMask mtInc mtDec t mask idx prog st = execRef mtInc mtDec prog st := by
  have hupd : ∀ (s : HeapState) (o : Ptr → Option RcHeader) (d : List Ptr),
      CacheOk t s → CacheOk t { s with objs := o, destroyed := d } := by
    intro s o d h
    exact ⟨h.1, by simpa [rtTid] using h.2⟩
  have hinc_rt : ∀ s p, CacheOk t s → CacheOk t (rtRcInc mtInc s p) := by
    intro s p h
    unfold rtRcInc
    split
    · exact h
    · split
      · exact h
      · split
        · exact hupd s _ s.destroyed h
        · split
          · exact h
          · split
            · exact hupd s _ s.destroyed h
            · exact hinc p s h
  have hdec_rt : ∀ s p, CacheOk t s → CacheOk t (rtRcDec mtDec s p) := by
    intro s p h
    unfold rtRcDec
    split
    · exact h
    · split
      · exact h
      · split
        · dsimp only
          split
          · exact hupd s _ _ h
          · exact hupd s _ s.destroyed h
        · split
          · exact h
          · split
            · dsimp only
              split
              · exact hupd s _ _ h
              · exact hupd s _ s.destroyed h
            · exact hdec p s h
  induction prog generalizing idx st with
  | nil => rfl
  | cons ins rest ih =>
    simp only [execWithMask, execRef]
    rw [step_mask_equiv mtInc mtDec t (mask idx) ins st hc]
    cases ins with
    | rcInc p => exact ih (idx + 1) (rtRcInc mtInc st p) (hinc_rt st p hc) hprog
    | rcDec p => exact ih (idx + 1) (rtRcDec mtDec st p) (hdec_rt st p hc) hprog
    | other f => exact ih (idx + 1) (f st) (hprog.1 st hc) hprog.2

/-- Any two selection policies `mask1` and `mask2` (e.g. baseline all-SCC vs
    Wave AA2 compact-inner-loop + per-function cap) are observationally identical. -/
theorem any_two_masks_equiv (mtInc mtDec : HeapState → Ptr → HeapState) (t : UInt32)
    (mask1 mask2 : Nat → Bool) (idx : Nat) (prog : List Inst) (st : HeapState)
    (hc : CacheOk t st)
    (hinc : ∀ p, PreservesCache t (fun s => mtInc s p))
    (hdec : ∀ p, PreservesCache t (fun s => mtDec s p))
    (hprog : ProgOtherCache t prog) :
    execWithMask mtInc mtDec t mask1 idx prog st =
    execWithMask mtInc mtDec t mask2 idx prog st := by
  rw [exec_with_mask_equiv mtInc mtDec t mask1 idx prog st hc hinc hdec hprog]
  rw [exec_with_mask_equiv mtInc mtDec t mask2 idx prog st hc hinc hdec hprog]

end MaskEquiv

/-! ## 3. Strictly-forward CFG acyclic certificate (AA2-3) & reachability (AA2-1) -/
namespace ForwardDag

/-- A non-empty directed path in a graph with edge relation `Edge`. -/
inductive NonEmptyPath (Edge : Nat → Nat → Prop) : Nat → Nat → Prop where
  | single {u v : Nat} : Edge u v → NonEmptyPath Edge u v
  | step {u v w : Nat} : Edge u v → NonEmptyPath Edge v w → NonEmptyPath Edge u w

/-- A CFG is strictly forward when every edge `(u, v)` satisfies `u < v`.
    Note: self-loops `u -> u` fail `u < u` and are therefore rejected. -/
def StrictlyForward (Edge : Nat → Nat → Prop) : Prop :=
  ∀ u v, Edge u v → u < v

theorem forward_path_lt {Edge : Nat → Nat → Prop}
    (hfwd : StrictlyForward Edge) {u v : Nat}
    (hp : NonEmptyPath Edge u v) : u < v := by
  induction hp with
  | single h => exact hfwd _ _ h
  | step h _ ih => exact Nat.lt_trans (hfwd _ _ h) ih

/-- Core AA2-3 certificate: a strictly-forward CFG has no directed cycle of any
    length (including self-loops), so Tarjan SCC necessarily marks every block
    `in_loop = false`. -/
theorem forward_no_cycle {Edge : Nat → Nat → Prop}
    (hfwd : StrictlyForward Edge) (v : Nat) :
    ¬ NonEmptyPath Edge v v := by
  intro hcyc
  have hlt : v < v := forward_path_lt hfwd hcyc
  exact Nat.lt_irrefl v hlt

/-- Concrete adjacency-list edge relation matching `IrcCfg.succs`. -/
def HasEdge (succs : List (List Nat)) (u v : Nat) : Prop :=
  ∃ adj, succs[u]? = some adj ∧ v ∈ adj

/-- Concrete linear pass checking all successors of block `u` satisfy `u < v`. -/
def blockAllForward (u : Nat) (adj : List Nat) : Bool :=
  adj.all (fun v => decide (u < v))

def cfgAllForwardFrom : Nat → List (List Nat) → Bool
  | _, [] => true
  | u, adj :: rest => blockAllForward u adj && cfgAllForwardFrom (u + 1) rest

def cfgAllForward (succs : List (List Nat)) : Bool :=
  cfgAllForwardFrom 0 succs

private theorem blockAllForward_sound {u v : Nat} {adj : List Nat}
    (h : blockAllForward u adj = true) (hv : v ∈ adj) : u < v := by
  unfold blockAllForward at h
  rw [List.all_eq_true] at h
  exact of_decide_eq_true (h v hv)

private theorem cfgAllForwardFrom_sound (base : Nat) (succs : List (List Nat))
    (h : cfgAllForwardFrom base succs = true) :
    ∀ k adj, succs[k]? = some adj → ∀ v ∈ adj, base + k < v := by
  induction succs generalizing base with
  | nil =>
    intro k adj hk
    simp at hk
  | cons adj0 rest ih =>
    simp only [cfgAllForwardFrom, Bool.and_eq_true] at h
    intro k adj hk v hv
    cases k with
    | zero =>
      simp at hk
      subst hk
      simpa using blockAllForward_sound h.1 hv
    | succ k' =>
      simp at hk
      have hlt := ih (base + 1) h.2 k' adj hk v hv
      omega

theorem cfgAllForward_strictly_forward (succs : List (List Nat))
    (h : cfgAllForward succs = true) :
    StrictlyForward (HasEdge succs) := by
  intro u v ⟨adj, hu, hv⟩
  have hlt := cfgAllForwardFrom_sound 0 succs h u adj hu v hv
  simpa using hlt

/-- Soundness of AA2-3's linear check: when `cfgAllForward succs = true`,
    the CFG has zero cycles and skipping Tarjan SCC is exact. -/
theorem cfgAllForward_acyclic (succs : List (List Nat))
    (h : cfgAllForward succs = true) (v : Nat) :
    ¬ NonEmptyPath (HasEdge succs) v v :=
  forward_no_cycle (cfgAllForward_strictly_forward succs h) v

/-- Reachability from entry `0` (AA2-1): an unreachable block is never visited
    by any path starting at entry `0`. -/
inductive Reachable (Edge : Nat → Nat → Prop) (entry : Nat) : Nat → Prop where
  | refl : Reachable Edge entry entry
  | step {u v : Nat} : Reachable Edge entry u → Edge u v → Reachable Edge entry v

theorem unreachable_not_on_entry_path {Edge : Nat → Nat → Prop} {entry v : Nat}
    (hunreach : ¬ Reachable Edge entry v) :
    v ≠ entry ∧ ¬ NonEmptyPath Edge entry v := by
  constructor
  · intro heq
    subst heq
    exact hunreach Reachable.refl
  · intro hpath
    have hreach : Reachable Edge entry v := by
      have aux : ∀ {a b}, NonEmptyPath Edge a b → Reachable Edge entry a →
          Reachable Edge entry b := by
        intro a b hp
        induction hp with
        | single e => intro ha; exact Reachable.step ha e
        | step e _ ih => intro ha; exact ih (Reachable.step ha e)
      exact aux hpath Reachable.refl
    exact hunreach hreach

end ForwardDag

end PionWaveAA2InlineRc
