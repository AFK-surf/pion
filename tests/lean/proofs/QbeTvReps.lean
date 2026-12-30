import PionLean.Refine
import Models.QbeTv
import Pt.QbeTv
import PionProofs.QbeTvSem
/-! How the values of `tools/qbe_tv` stand for those of its model. -/
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 1000000

theorem PionProofs.QbeTvP.hasCode_of_subset {Γ : Ctx}
    {cs ds : List (ClosId × (List Val → List Val → Expr))}
    [h : Γ.HasCode ds] (hsub : ∀ c ∈ cs, c ∈ ds) : Γ.HasCode cs where
  out := by
    intro hlc GF _
    refine Iris.BI.Entails.trans h.out ?_
    iintro %hds
    ipureintro
    exact fun c hc => hds c (hsub c hc)

instance : Plain Pt.qbe_tv.Cls := {}
instance : Plain Pt.qbe_tv.UnOp := {}
instance : Plain Pt.qbe_tv.BinOp := {}
instance : Plain Pt.qbe_tv.SymNode := {}
instance : Plain Pt.qbe_tv.LKey := {}
instance : Plain Pt.qbe_tv.Atom := {}
instance : Plain Pt.qbe_tv.CallArg := {}
instance : Plain Pt.qbe_tv.PhiArm := {}
instance : Plain Pt.qbe_tv.MemWidth := {}
instance : Plain Pt.qbe_tv.Term := {}
instance : Plain Pt.qbe_tv.Fact := {}
instance : Plain Pt.qbe_tv.Step := {}
instance : Plain Pt.qbe_tv.EndCert := {}
instance : Plain Pt.qbe_tv.SByte := {}
instance : Plain Pt.qbe_tv.LFact := {}
instance : Plain Pt.qbe_tv.TView := {}
instance : Plain Pt.qbe_tv.TvFail := {}
instance : Plain Pt.qbe_tv.TvResult := {}
deriving instance ReflBEq, LawfulBEq for Pt.qbe_tv.Cls
deriving instance ReflBEq, LawfulBEq for Pt.qbe_tv.UnOp
deriving instance ReflBEq, LawfulBEq for Pt.qbe_tv.BinOp
deriving instance ReflBEq, LawfulBEq for Pt.qbe_tv.SymNode
deriving instance ReflBEq, LawfulBEq for Pt.qbe_tv.Atom
deriving instance ReflBEq, LawfulBEq for Pt.qbe_tv.MemWidth
deriving instance ReflBEq, LawfulBEq for Pt.qbe_tv.Step

instance : Rep _root_.qbe_tv.ValGraph Addr where
  rel H F x a := ∃ (c : Pt.qbe_tv.ValGraph) (t : Loc → Nat), H.at _ a c ∧ F a.loc ∧ t a.loc = 0 ∧ Rep.rel H (F.Part t 1) x.nodes c.nodes ∧ Rep.rel H (F.Part t 2) x.buckets c.buckets
  mono h := fun ⟨c, t, h0, h1, ht, r0, r1⟩ => ⟨c, t, h0, h _ h1, ht, Rep.mono (fun l hl => ⟨h l hl.1, hl.2⟩) r0, Rep.mono (fun l hl => ⟨h l hl.1, hl.2⟩) r1⟩
  frame h := fun ⟨c, t, h0, h1, ht, r0, r1⟩ => ⟨c, t, (h _ h1).trans h0, h1, ht, Rep.frame (fun l hl => h l hl.1) r0, Rep.frame (fun l hl => h l hl.1) r1⟩
theorem Pt.qbe_tv.ValGraph.open {H : Heap} {F : Locs} {x : _root_.qbe_tv.ValGraph} {a : Addr} (h : H.rep F x a) :
    ∃ (c : Pt.qbe_tv.ValGraph) (t : Loc → Nat), H.Has F ∧ H.at _ a c ∧ F a.loc ∧ t a.loc = 0 ∧ H.rep (F.Part t 1) x.nodes c.nodes ∧ H.rep (F.Part t 2) x.buckets c.buckets := by
  obtain ⟨c, t, h0, h1, ht, r0, r1⟩ := h.rel
  exact ⟨c, t, h.dom, h0, h1, ht, ⟨r0, fun l hl => h.dom l hl.1⟩, ⟨r1, fun l hl => h.dom l hl.1⟩⟩
theorem Pt.qbe_tv.ValGraph.close {H : Heap} {F : Locs} {x : _root_.qbe_tv.ValGraph} {a : Addr} {t : Loc → Nat} {c : Pt.qbe_tv.ValGraph} (h0 : H.at _ a c)
    (r0 : H.rep (F.Part t 1) x.nodes c.nodes) (r1 : H.rep (F.Part t 2) x.buckets c.buckets)
    (h1 : F a.loc) (ht : t a.loc = 0) (hF : H.Has F) : H.rep F x a :=
  ⟨⟨c, t, h0, h1, ht, r0.rel, r1.rel⟩, hF⟩
theorem Pt.qbe_tv.ValGraph.close1 {H : Heap} {F : Locs} {x : _root_.qbe_tv.ValGraph} {a : Addr} {G : Locs} {t : Loc → Nat} {c : Pt.qbe_tv.ValGraph} (h0 : H.at _ a c)
    (r1 : H.rep (F.Part t 2) x.buckets c.buckets) (r0 : H.rep G x.nodes c.nodes)
    (h1 : F a.loc) (ht : t a.loc = 0) (hd : G.Disj F) (hF : H.Has F) : H.rep (F.or G) x a :=
  ⟨⟨c, F.retag t 1, h0, .inl h1, (by unfold Locs.retag; rw [if_pos h1]; exact ht), Rep.mono (fun _ => Locs.retag_new hd) r0.rel, Rep.mono (fun _ => Locs.retag_old) r1.rel⟩,
    fun l h => h.elim (hF l) (r0.dom l)⟩
theorem Pt.qbe_tv.ValGraph.close2 {H : Heap} {F : Locs} {x : _root_.qbe_tv.ValGraph} {a : Addr} {G : Locs} {t : Loc → Nat} {c : Pt.qbe_tv.ValGraph} (h0 : H.at _ a c)
    (r0 : H.rep (F.Part t 1) x.nodes c.nodes) (r1 : H.rep G x.buckets c.buckets)
    (h1 : F a.loc) (ht : t a.loc = 0) (hd : G.Disj F) (hF : H.Has F) : H.rep (F.or G) x a :=
  ⟨⟨c, F.retag t 2, h0, .inl h1, (by unfold Locs.retag; rw [if_pos h1]; exact ht), Rep.mono (fun _ => Locs.retag_old) r0.rel, Rep.mono (fun _ => Locs.retag_new hd) r1.rel⟩,
    fun l h => h.elim (hF l) (r1.dom l)⟩
open Classical in
theorem Pt.qbe_tv.ValGraph.closeNew {H : Heap} {x : _root_.qbe_tv.ValGraph} {a : Addr} {G0 G1 : Locs} {c : Pt.qbe_tv.ValGraph} (h0 : H.at _ a c)
    (r0 : H.rep G0 x.nodes c.nodes) (r1 : H.rep G1 x.buckets c.buckets)
    (e0 : (Locs.one a).Disj G0) (e1 : (Locs.one a).Disj G1) (d0_1 : G0.Disj G1) : H.rep ((Locs.one a).or (G0.or G1)) x a :=
  ⟨⟨c, fun l => if l = a.loc then 0 else if G0 l then 1 else if G1 l then 2 else 0, h0, .inl rfl, if_pos rfl, Rep.mono (fun l h => ⟨.inr (.inl h), (if_neg (fun e => e0 l e h)).trans <| if_pos h⟩) r0.rel, Rep.mono (fun l h => ⟨.inr (.inr h), (if_neg (fun e => e1 l e h)).trans <| (if_neg (fun g => d0_1 l g h)).trans <| if_pos h⟩) r1.rel⟩,
    fun l h => by
      rcases h with h | h | h
      · cases h; unfold Heap.at at h0; rw [h0]; exact Option.some_ne_none _
      · exact r0.dom l h
      · exact r1.dom l h⟩
macro_rules | `(tactic| pobj_open $h) => `(tactic| replace $h := Pt.qbe_tv.ValGraph.open $h)
section FastPclose
open Lean Elab Tactic Meta PionLean.Sem

private def solveObjClose
    (ctorName : Name)
    (allSpec : Array (Bool × Nat × Name × Name)) -- (isPlain, idxOrPlainSlot, px, pc)
    (closeName : Name)
    (closeKNames : Array (Nat × Name))
    (closeNewName : Name) : TacticM Unit := do
  let g ← getMainGoal
  g.withContext do
    let t ← whnfR (← instantiateMVars (← g.getType))
    unless t.isAppOfArity ``Heap.rep 7 do throwError "pclose: not Heap.rep"
    let H := t.getArg! 0
    let x := t.getArg! 5
    let a := t.getArg! 6
    let xIsMVar := x.getAppFn.isMVar
    let lctx ← getLCtx
    let mut ats : Array (FVarId × Lean.Expr) := #[]
    let mut mems : Std.HashMap Lean.Expr FVarId := {}
    let mut zeros : Std.HashMap Lean.Expr FVarId := {}
    let mut hass : Std.HashMap Lean.Expr FVarId := {}
    let mut eqByRhs : Std.HashMap Lean.Expr (FVarId × Lean.Expr) := {}
    let mut repsByHY : Std.HashMap Lean.Expr (Array LocalDecl) := {}
    for d in lctx do
      if d.isImplementationDetail then continue
      let dt := (← instantiateMVars d.type).consumeMData
      if dt.isAppOfArity ``Heap.at 5 && dt.getArg! 0 == H && dt.getArg! 3 == a then
        ats := ats.push (d.fvarId, dt.getArg! 4)
      else if dt.isAppOfArity ``Heap.rep 7 && dt.getArg! 0 == H then
        let yk := dt.getArg! 6
        repsByHY := repsByHY.insert yk ((repsByHY.getD yk #[]).push (d.setType dt))
      else if dt.isAppOfArity ``Heap.Has 2 && dt.getArg! 0 == H then
        hass := hass.insert (dt.getArg! 1) d.fvarId
      else if dt.isAppOfArity ``Eq 3 then
        let lhs := dt.getArg! 1
        let rhs := dt.getArg! 2
        if rhs.nat? == some 0 && lhs.isApp && lhs.appArg!.isAppOfArity ``Addr.loc 1 && lhs.appArg!.appArg! == a then
          zeros := zeros.insert lhs.appFn! d.fvarId
        if !eqByRhs.contains rhs then eqByRhs := eqByRhs.insert rhs (d.fvarId, lhs)
      else if dt.isApp && dt.appArg!.isAppOfArity ``Addr.loc 1 && dt.appArg!.appArg! == a && !dt.isAppOf ``Not && !dt.isAppOf ``Locs.one then
        mems := mems.insert dt.appFn! d.fvarId
    if ats.isEmpty then throwError "pclose: no H.at for cell"
    let mut lastErr : Option Exception := none
    for (h0Fid, c) in ats do
      let s ← saveState
      try
        let mut pPfs : Array Lean.Expr := #[]
        let mut fData : Array (Nat × Lean.Expr × Lean.Expr) := #[]
        let mut ctorArgs : Array Lean.Expr := #[]
        for (isPlain, idx, px, pc) in allSpec do
          let rhs ← mkProjection c pc
          if isPlain then
            if xIsMVar then
              match eqByRhs[rhs]? with
              | some (fid, lhs) =>
                pPfs := pPfs.push (.fvar fid)
                ctorArgs := ctorArgs.push lhs
              | none =>
                pPfs := pPfs.push (← mkEqRefl rhs)
                ctorArgs := ctorArgs.push rhs
            else
              let lhs ← mkProjection x px
              let eqTy ← mkEq lhs rhs
              let pm ← mkFreshExprMVar eqTy .syntheticOpaque
              setGoals [pm.mvarId!]
              evalTactic (← `(tactic| first | rfl | assumption | (dsimp only; congr 1 <;> first | rfl | assumption)))
              pPfs := pPfs.push (← instantiateMVars pm)
              ctorArgs := ctorArgs.push lhs
          else
            if xIsMVar then
              let cands := repsByHY.getD rhs #[]
              let mut picked : Option (Lean.Expr × Lean.Expr × Lean.Expr) := none
              for d in cands do
                picked := some (d.type.getArg! 1, d.type.getArg! 5, .fvar d.fvarId)
                break
              if let some (Fi, vi, ri) := picked then
                fData := fData.push (idx, Fi, ri)
                ctorArgs := ctorArgs.push vi
              else
                let lhs ← mkProjection x px
                let mF ← mkFreshExprMVar (mkConst ``Locs)
                let repTy ← mkAppM ``Heap.rep #[H, mF, lhs, rhs]
                let rm ← mkFreshExprMVar repTy .syntheticOpaque
                setGoals [rm.mvarId!]
                evalTactic (← `(tactic| prep))
                fData := fData.push (idx, ← instantiateMVars mF, ← instantiateMVars rm)
                ctorArgs := ctorArgs.push (← instantiateMVars lhs)
            else
              let lhs ← mkProjection x px
              let mF ← mkFreshExprMVar (mkConst ``Locs)
              let repTy ← mkAppM ``Heap.rep #[H, mF, lhs, rhs]
              let rm ← mkFreshExprMVar repTy .syntheticOpaque
              setGoals [rm.mvarId!]
              evalTactic (← `(tactic| prep))
              fData := fData.push (idx, ← instantiateMVars mF, ← instantiateMVars rm)
              ctorArgs := ctorArgs.push lhs
        let xVal := if xIsMVar then mkAppN (mkConst ctorName) ctorArgs else x
        let mut counts : Array ((Lean.Expr × Lean.Expr) × Nat) := #[]
        for (idx, Fi, _) in fData do
          if Fi.isAppOfArity ``Locs.Part 3 && (Fi.getArg! 2).nat? == some idx then
            let key := (Fi.getArg! 0, Fi.getArg! 1)
            match counts.findIdx? (fun (k, _) => k == key) with
            | some j =>
              let (k, n) := counts[j]!
              counts := counts.set! j (k, n + 1)
            | none => counts := counts.push (key, 1)
        let bestBase : Option (Lean.Expr × Lean.Expr) :=
          (counts.foldl (init := none) fun acc (k, n) =>
            match acc with
            | none => some (k, n)
            | some (_, bn) => if n > bn then some (k, n) else acc).map (·.1)
        let sf ← SetFacts.get
        let tryAssign (pf : Lean.Expr) : MetaM Bool := do
          let pf ← instantiateMVars pf
          let pty ← inferType pf
          if ← withReducible (isDefEq pty t) then
            g.assign pf; return true
          return false
        let mut done := false
        if let some (Fbase, tbase) := bestBase then
          if let (some h1Fid, some htFid, some hFFid) := (mems[Fbase]?, zeros[tbase]?, hass[Fbase]?) then
            let changed := fData.filter fun (idx, Fi, _) =>
              !(Fi.isAppOfArity ``Locs.Part 3 && Fi.getArg! 0 == Fbase && Fi.getArg! 1 == tbase && (Fi.getArg! 2).nat? == some idx)
            if changed.isEmpty then
              let impl : Array (Option Lean.Expr) := #[some H, some Fbase, some xVal, some a, some tbase, some c]
              let rs : Array Lean.Expr := fData.map (fun d => d.2.2)
              let args : Array (Option Lean.Expr) := impl ++ (#[Lean.Expr.fvar h0Fid] ++ rs ++ pPfs ++ #[Lean.Expr.fvar h1Fid, Lean.Expr.fvar htFid, Lean.Expr.fvar hFFid]).map some
              let pf ← mkAppOptM closeName args
              done ← tryAssign pf
            else if changed.size == 1 then
              let (k, Fk, rk) := changed[0]!
              if let some (_, ckName) := closeKNames.find? (·.1 == k) then
                if let some hd ← sf.disj? Fk Fbase then
                  let same := (fData.filter (·.1 != k)).map (·.2.2)
                  let impl : Array (Option Lean.Expr) := #[some H, some Fbase, some xVal, some a, some Fk, some tbase, some c]
                  let args : Array (Option Lean.Expr) := impl ++ (#[Lean.Expr.fvar h0Fid] ++ same ++ #[rk] ++ pPfs ++ #[Lean.Expr.fvar h1Fid, Lean.Expr.fvar htFid, hd, Lean.Expr.fvar hFFid]).map some
                  let pf ← mkAppOptM ckName args
                  done ← tryAssign pf
        if !done then
          let oneA := mkApp (mkConst ``Locs.one) a
          let mut disjs : Array Lean.Expr := #[]
          let mut ok := true
          for (_, Fi, _) in fData do
            match ← sf.disj? oneA Fi with
            | some p => disjs := disjs.push p
            | none => ok := false; break
          if ok then
            for i in [0:fData.size] do
              for j in [i+1:fData.size] do
                match ← sf.disj? fData[i]!.2.1 fData[j]!.2.1 with
                | some p => disjs := disjs.push p
                | none => ok := false; break
              if !ok then break
          if ok then
            let impl : Array (Option Lean.Expr) := #[some H, some xVal, some a] ++ (fData.map (fun (_, Fi, _) => some Fi)) ++ #[some c]
            let rs : Array Lean.Expr := fData.map (fun d => d.2.2)
            let args : Array (Option Lean.Expr) := impl ++ (#[Lean.Expr.fvar h0Fid] ++ rs ++ pPfs ++ disjs).map some
            let pf ← mkAppOptM closeNewName args
            done ← tryAssign pf
        if done then
          setGoals []
          return
        s.restore
      catch e =>
        lastErr := some e
        s.restore
    match lastErr with
    | some e => throw e
    | none => throwError "pclose: could not close{indentExpr t}"

elab "pclose_qbe_tv_ValGraph" : tactic =>
  solveObjClose
    ``_root_.qbe_tv.ValGraph.mk
    #[(false, 1, `nodes, `nodes), (false, 2, `buckets, `buckets)]
    ``Pt.qbe_tv.ValGraph.close
    #[(1, ``Pt.qbe_tv.ValGraph.close1), (2, ``Pt.qbe_tv.ValGraph.close2)]
    ``Pt.qbe_tv.ValGraph.closeNew

instance : Rep _root_.qbe_tv.Phi Pt.qbe_tv.Phi where
  rel H F x y := match x, y with
    | .mk x0 x1 x2, .mk y0 y1 y2 => x0 = y0 ∧ x1 = y1 ∧ Rep.rel H F x2 y2
  mono h := by
    rename_i x y; cases x <;> cases y
    all_goals first
      | exact fun ⟨h0, h1, h2⟩ => ⟨h0, h1, Rep.mono h h2⟩
  frame h := by
    rename_i x y; cases x <;> cases y
    all_goals first
      | exact fun ⟨h0, h1, h2⟩ => ⟨h0, h1, Rep.frame h h2⟩
theorem Pt.qbe_tv.Phi.mk.inv {H : Heap} {F : Locs} {x0 : Aeneas.Std.I32} {y0 : _} {x1 : _root_.qbe_tv.Cls} {y1 : _} {x2 : (Pion.Array _root_.qbe_tv.PhiArm)} {y2 : _} (h : H.rep F (_root_.qbe_tv.Phi.mk x0 x1 x2) (Pt.qbe_tv.Phi.mk y0 y1 y2)) : x0 = y0 ∧ x1 = y1 ∧ H.rep F x2 y2 := by
  have ⟨h0, h1, h2⟩ := h.rel
  exact ⟨h0, h1, ⟨h2, h.dom⟩⟩
theorem Pt.qbe_tv.Phi.mk.make {H : Heap} {F2 : Locs} {x0 : Aeneas.Std.I32} {y0 : _} {x1 : _root_.qbe_tv.Cls} {y1 : _} {x2 : (Pion.Array _root_.qbe_tv.PhiArm)} {y2 : _} (h0 : x0 = y0) (h1 : x1 = y1) (h2 : H.rep F2 x2 y2) : H.rep F2 (_root_.qbe_tv.Phi.mk x0 x1 x2) (Pt.qbe_tv.Phi.mk y0 y1 y2) := by
  refine ⟨⟨h0, h1, Rep.mono (fun l h => by (try simp only [Locs.or]); tauto) h2.rel⟩, ?_⟩
  exact by
    intro l h; (try simp only [Locs.or] at h)
    exact h2.dom l h
macro "pclose_qbe_tv_Phi_mk" : tactic => `(tactic| exact Pt.qbe_tv.Phi.mk.make (by peq) (by peq) (by prep))
theorem Pt.qbe_tv.Phi.dst.same {H : Heap} {F : Locs} {x : _root_.qbe_tv.Phi} {y : Pt.qbe_tv.Phi} (h : H.rep F x y) : x.dst = y.dst := (by cases x; cases y; exact (Pt.qbe_tv.Phi.mk.inv h).1)
theorem Pt.qbe_tv.Phi.cls.same {H : Heap} {F : Locs} {x : _root_.qbe_tv.Phi} {y : Pt.qbe_tv.Phi} (h : H.rep F x y) : x.cls = y.cls := (by cases x; cases y; exact (Pt.qbe_tv.Phi.mk.inv h).2.1)
theorem Pt.qbe_tv.Phi.arms.rep {H : Heap} {F : Locs} {x : _root_.qbe_tv.Phi} {y : Pt.qbe_tv.Phi} (h : H.rep F x y) : H.rep F x.arms y.arms := (by cases x; cases y; exact (Pt.qbe_tv.Phi.mk.inv h).2.2)

instance : Rep _root_.qbe_tv.Inst Pt.qbe_tv.Inst where
  rel H F x y := match x, y with
    | .Par x0 x1 x2, .Par y0 y1 y2 => x0 = y0 ∧ x1 = y1 ∧ x2 = y2
    | .Un x0 x1 x2 x3, .Un y0 y1 y2 y3 => x0 = y0 ∧ x1 = y1 ∧ x2 = y2 ∧ x3 = y3
    | .Bin x0 x1 x2 x3 x4, .Bin y0 y1 y2 y3 y4 => x0 = y0 ∧ x1 = y1 ∧ x2 = y2 ∧ x3 = y3 ∧ x4 = y4
    | .Load x0 x1 x2 x3 x4, .Load y0 y1 y2 y3 y4 => x0 = y0 ∧ x1 = y1 ∧ x2 = y2 ∧ x3 = y3 ∧ x4 = y4
    | .Store x0 x1 x2, .Store y0 y1 y2 => x0 = y0 ∧ x1 = y1 ∧ x2 = y2
    | .Call x0 x1 x2 x3 x4, .Call y0 y1 y2 y3 y4 => x0 = y0 ∧ x1 = y1 ∧ x2 = y2 ∧ x3 = y3 ∧ Rep.rel H F x4 y4
    | .Alloc x0 x1 x2, .Alloc y0 y1 y2 => x0 = y0 ∧ x1 = y1 ∧ x2 = y2
    | .Sel x0 x1 x2 x3 x4, .Sel y0 y1 y2 y3 y4 => x0 = y0 ∧ x1 = y1 ∧ x2 = y2 ∧ x3 = y3 ∧ x4 = y4
    | _, _ => False
  mono h := by
    rename_i x y; cases x <;> cases y
    all_goals first
      | exact fun ⟨h0, h1, h2⟩ => ⟨h0, h1, h2⟩
      | exact fun ⟨h0, h1, h2, h3⟩ => ⟨h0, h1, h2, h3⟩
      | exact fun ⟨h0, h1, h2, h3, h4⟩ => ⟨h0, h1, h2, h3, h4⟩
      | exact fun ⟨h0, h1, h2, h3, h4⟩ => ⟨h0, h1, h2, h3, h4⟩
      | exact fun ⟨h0, h1, h2⟩ => ⟨h0, h1, h2⟩
      | exact fun ⟨h0, h1, h2, h3, h4⟩ => ⟨h0, h1, h2, h3, Rep.mono h h4⟩
      | exact fun ⟨h0, h1, h2⟩ => ⟨h0, h1, h2⟩
      | exact fun ⟨h0, h1, h2, h3, h4⟩ => ⟨h0, h1, h2, h3, h4⟩
      | exact fun h => h.elim
  frame h := by
    rename_i x y; cases x <;> cases y
    all_goals first
      | exact fun ⟨h0, h1, h2⟩ => ⟨h0, h1, h2⟩
      | exact fun ⟨h0, h1, h2, h3⟩ => ⟨h0, h1, h2, h3⟩
      | exact fun ⟨h0, h1, h2, h3, h4⟩ => ⟨h0, h1, h2, h3, h4⟩
      | exact fun ⟨h0, h1, h2, h3, h4⟩ => ⟨h0, h1, h2, h3, h4⟩
      | exact fun ⟨h0, h1, h2⟩ => ⟨h0, h1, h2⟩
      | exact fun ⟨h0, h1, h2, h3, h4⟩ => ⟨h0, h1, h2, h3, Rep.frame h h4⟩
      | exact fun ⟨h0, h1, h2⟩ => ⟨h0, h1, h2⟩
      | exact fun ⟨h0, h1, h2, h3, h4⟩ => ⟨h0, h1, h2, h3, h4⟩
      | exact fun h => h.elim
theorem Pt.qbe_tv.Inst.Par.inv {H : Heap} {F : Locs} {x0 : Aeneas.Std.I32} {y0 : _} {x1 : _root_.qbe_tv.Cls} {y1 : _} {x2 : Aeneas.Std.I32} {y2 : _} (h : H.rep F (_root_.qbe_tv.Inst.Par x0 x1 x2) (Pt.qbe_tv.Inst.Par y0 y1 y2)) : x0 = y0 ∧ x1 = y1 ∧ x2 = y2 := by
  have ⟨h0, h1, h2⟩ := h.rel
  exact ⟨h0, h1, h2⟩
theorem Pt.qbe_tv.Inst.Par.make {H : Heap}  {x0 : Aeneas.Std.I32} {y0 : _} {x1 : _root_.qbe_tv.Cls} {y1 : _} {x2 : Aeneas.Std.I32} {y2 : _} (h0 : x0 = y0) (h1 : x1 = y1) (h2 : x2 = y2) : H.rep .none (_root_.qbe_tv.Inst.Par x0 x1 x2) (Pt.qbe_tv.Inst.Par y0 y1 y2) := by
  refine ⟨⟨h0, h1, h2⟩, ?_⟩
  exact fun _ h => h.elim
macro "pclose_qbe_tv_Inst_Par" : tactic => `(tactic| exact Pt.qbe_tv.Inst.Par.make (by peq) (by peq) (by peq))
theorem Pt.qbe_tv.Inst.Un.inv {H : Heap} {F : Locs} {x0 : Aeneas.Std.I32} {y0 : _} {x1 : _root_.qbe_tv.Cls} {y1 : _} {x2 : _root_.qbe_tv.UnOp} {y2 : _} {x3 : _root_.qbe_tv.Atom} {y3 : _} (h : H.rep F (_root_.qbe_tv.Inst.Un x0 x1 x2 x3) (Pt.qbe_tv.Inst.Un y0 y1 y2 y3)) : x0 = y0 ∧ x1 = y1 ∧ x2 = y2 ∧ x3 = y3 := by
  have ⟨h0, h1, h2, h3⟩ := h.rel
  exact ⟨h0, h1, h2, h3⟩
theorem Pt.qbe_tv.Inst.Un.make {H : Heap}  {x0 : Aeneas.Std.I32} {y0 : _} {x1 : _root_.qbe_tv.Cls} {y1 : _} {x2 : _root_.qbe_tv.UnOp} {y2 : _} {x3 : _root_.qbe_tv.Atom} {y3 : _} (h0 : x0 = y0) (h1 : x1 = y1) (h2 : x2 = y2) (h3 : x3 = y3) : H.rep .none (_root_.qbe_tv.Inst.Un x0 x1 x2 x3) (Pt.qbe_tv.Inst.Un y0 y1 y2 y3) := by
  refine ⟨⟨h0, h1, h2, h3⟩, ?_⟩
  exact fun _ h => h.elim
macro "pclose_qbe_tv_Inst_Un" : tactic => `(tactic| exact Pt.qbe_tv.Inst.Un.make (by peq) (by peq) (by peq) (by peq))
theorem Pt.qbe_tv.Inst.Bin.inv {H : Heap} {F : Locs} {x0 : Aeneas.Std.I32} {y0 : _} {x1 : _root_.qbe_tv.Cls} {y1 : _} {x2 : _root_.qbe_tv.BinOp} {y2 : _} {x3 : _root_.qbe_tv.Atom} {y3 : _} {x4 : _root_.qbe_tv.Atom} {y4 : _} (h : H.rep F (_root_.qbe_tv.Inst.Bin x0 x1 x2 x3 x4) (Pt.qbe_tv.Inst.Bin y0 y1 y2 y3 y4)) : x0 = y0 ∧ x1 = y1 ∧ x2 = y2 ∧ x3 = y3 ∧ x4 = y4 := by
  have ⟨h0, h1, h2, h3, h4⟩ := h.rel
  exact ⟨h0, h1, h2, h3, h4⟩
theorem Pt.qbe_tv.Inst.Bin.make {H : Heap}  {x0 : Aeneas.Std.I32} {y0 : _} {x1 : _root_.qbe_tv.Cls} {y1 : _} {x2 : _root_.qbe_tv.BinOp} {y2 : _} {x3 : _root_.qbe_tv.Atom} {y3 : _} {x4 : _root_.qbe_tv.Atom} {y4 : _} (h0 : x0 = y0) (h1 : x1 = y1) (h2 : x2 = y2) (h3 : x3 = y3) (h4 : x4 = y4) : H.rep .none (_root_.qbe_tv.Inst.Bin x0 x1 x2 x3 x4) (Pt.qbe_tv.Inst.Bin y0 y1 y2 y3 y4) := by
  refine ⟨⟨h0, h1, h2, h3, h4⟩, ?_⟩
  exact fun _ h => h.elim
macro "pclose_qbe_tv_Inst_Bin" : tactic => `(tactic| exact Pt.qbe_tv.Inst.Bin.make (by peq) (by peq) (by peq) (by peq) (by peq))
theorem Pt.qbe_tv.Inst.Load.inv {H : Heap} {F : Locs} {x0 : Aeneas.Std.I32} {y0 : _} {x1 : _root_.qbe_tv.Cls} {y1 : _} {x2 : _root_.qbe_tv.MemWidth} {y2 : _} {x3 : Bool} {y3 : _} {x4 : _root_.qbe_tv.Atom} {y4 : _} (h : H.rep F (_root_.qbe_tv.Inst.Load x0 x1 x2 x3 x4) (Pt.qbe_tv.Inst.Load y0 y1 y2 y3 y4)) : x0 = y0 ∧ x1 = y1 ∧ x2 = y2 ∧ x3 = y3 ∧ x4 = y4 := by
  have ⟨h0, h1, h2, h3, h4⟩ := h.rel
  exact ⟨h0, h1, h2, h3, h4⟩
theorem Pt.qbe_tv.Inst.Load.make {H : Heap}  {x0 : Aeneas.Std.I32} {y0 : _} {x1 : _root_.qbe_tv.Cls} {y1 : _} {x2 : _root_.qbe_tv.MemWidth} {y2 : _} {x3 : Bool} {y3 : _} {x4 : _root_.qbe_tv.Atom} {y4 : _} (h0 : x0 = y0) (h1 : x1 = y1) (h2 : x2 = y2) (h3 : x3 = y3) (h4 : x4 = y4) : H.rep .none (_root_.qbe_tv.Inst.Load x0 x1 x2 x3 x4) (Pt.qbe_tv.Inst.Load y0 y1 y2 y3 y4) := by
  refine ⟨⟨h0, h1, h2, h3, h4⟩, ?_⟩
  exact fun _ h => h.elim
macro "pclose_qbe_tv_Inst_Load" : tactic => `(tactic| exact Pt.qbe_tv.Inst.Load.make (by peq) (by peq) (by peq) (by peq) (by peq))
theorem Pt.qbe_tv.Inst.Store.inv {H : Heap} {F : Locs} {x0 : _root_.qbe_tv.MemWidth} {y0 : _} {x1 : _root_.qbe_tv.Atom} {y1 : _} {x2 : _root_.qbe_tv.Atom} {y2 : _} (h : H.rep F (_root_.qbe_tv.Inst.Store x0 x1 x2) (Pt.qbe_tv.Inst.Store y0 y1 y2)) : x0 = y0 ∧ x1 = y1 ∧ x2 = y2 := by
  have ⟨h0, h1, h2⟩ := h.rel
  exact ⟨h0, h1, h2⟩
theorem Pt.qbe_tv.Inst.Store.make {H : Heap}  {x0 : _root_.qbe_tv.MemWidth} {y0 : _} {x1 : _root_.qbe_tv.Atom} {y1 : _} {x2 : _root_.qbe_tv.Atom} {y2 : _} (h0 : x0 = y0) (h1 : x1 = y1) (h2 : x2 = y2) : H.rep .none (_root_.qbe_tv.Inst.Store x0 x1 x2) (Pt.qbe_tv.Inst.Store y0 y1 y2) := by
  refine ⟨⟨h0, h1, h2⟩, ?_⟩
  exact fun _ h => h.elim
macro "pclose_qbe_tv_Inst_Store" : tactic => `(tactic| exact Pt.qbe_tv.Inst.Store.make (by peq) (by peq) (by peq))
theorem Pt.qbe_tv.Inst.Call.inv {H : Heap} {F : Locs} {x0 : Aeneas.Std.I32} {y0 : _} {x1 : _root_.qbe_tv.Cls} {y1 : _} {x2 : Bool} {y2 : _} {x3 : _root_.qbe_tv.Atom} {y3 : _} {x4 : (Pion.Array _root_.qbe_tv.CallArg)} {y4 : _} (h : H.rep F (_root_.qbe_tv.Inst.Call x0 x1 x2 x3 x4) (Pt.qbe_tv.Inst.Call y0 y1 y2 y3 y4)) : x0 = y0 ∧ x1 = y1 ∧ x2 = y2 ∧ x3 = y3 ∧ H.rep F x4 y4 := by
  have ⟨h0, h1, h2, h3, h4⟩ := h.rel
  exact ⟨h0, h1, h2, h3, ⟨h4, h.dom⟩⟩
theorem Pt.qbe_tv.Inst.Call.make {H : Heap} {F4 : Locs} {x0 : Aeneas.Std.I32} {y0 : _} {x1 : _root_.qbe_tv.Cls} {y1 : _} {x2 : Bool} {y2 : _} {x3 : _root_.qbe_tv.Atom} {y3 : _} {x4 : (Pion.Array _root_.qbe_tv.CallArg)} {y4 : _} (h0 : x0 = y0) (h1 : x1 = y1) (h2 : x2 = y2) (h3 : x3 = y3) (h4 : H.rep F4 x4 y4) : H.rep F4 (_root_.qbe_tv.Inst.Call x0 x1 x2 x3 x4) (Pt.qbe_tv.Inst.Call y0 y1 y2 y3 y4) := by
  refine ⟨⟨h0, h1, h2, h3, Rep.mono (fun l h => by (try simp only [Locs.or]); tauto) h4.rel⟩, ?_⟩
  exact by
    intro l h; (try simp only [Locs.or] at h)
    exact h4.dom l h
macro "pclose_qbe_tv_Inst_Call" : tactic => `(tactic| exact Pt.qbe_tv.Inst.Call.make (by peq) (by peq) (by peq) (by peq) (by prep))
theorem Pt.qbe_tv.Inst.Alloc.inv {H : Heap} {F : Locs} {x0 : Aeneas.Std.I32} {y0 : _} {x1 : Aeneas.Std.I32} {y1 : _} {x2 : Aeneas.Std.I32} {y2 : _} (h : H.rep F (_root_.qbe_tv.Inst.Alloc x0 x1 x2) (Pt.qbe_tv.Inst.Alloc y0 y1 y2)) : x0 = y0 ∧ x1 = y1 ∧ x2 = y2 := by
  have ⟨h0, h1, h2⟩ := h.rel
  exact ⟨h0, h1, h2⟩
theorem Pt.qbe_tv.Inst.Alloc.make {H : Heap}  {x0 : Aeneas.Std.I32} {y0 : _} {x1 : Aeneas.Std.I32} {y1 : _} {x2 : Aeneas.Std.I32} {y2 : _} (h0 : x0 = y0) (h1 : x1 = y1) (h2 : x2 = y2) : H.rep .none (_root_.qbe_tv.Inst.Alloc x0 x1 x2) (Pt.qbe_tv.Inst.Alloc y0 y1 y2) := by
  refine ⟨⟨h0, h1, h2⟩, ?_⟩
  exact fun _ h => h.elim
macro "pclose_qbe_tv_Inst_Alloc" : tactic => `(tactic| exact Pt.qbe_tv.Inst.Alloc.make (by peq) (by peq) (by peq))
theorem Pt.qbe_tv.Inst.Sel.inv {H : Heap} {F : Locs} {x0 : Aeneas.Std.I32} {y0 : _} {x1 : _root_.qbe_tv.Cls} {y1 : _} {x2 : _root_.qbe_tv.Atom} {y2 : _} {x3 : _root_.qbe_tv.Atom} {y3 : _} {x4 : _root_.qbe_tv.Atom} {y4 : _} (h : H.rep F (_root_.qbe_tv.Inst.Sel x0 x1 x2 x3 x4) (Pt.qbe_tv.Inst.Sel y0 y1 y2 y3 y4)) : x0 = y0 ∧ x1 = y1 ∧ x2 = y2 ∧ x3 = y3 ∧ x4 = y4 := by
  have ⟨h0, h1, h2, h3, h4⟩ := h.rel
  exact ⟨h0, h1, h2, h3, h4⟩
theorem Pt.qbe_tv.Inst.Sel.make {H : Heap}  {x0 : Aeneas.Std.I32} {y0 : _} {x1 : _root_.qbe_tv.Cls} {y1 : _} {x2 : _root_.qbe_tv.Atom} {y2 : _} {x3 : _root_.qbe_tv.Atom} {y3 : _} {x4 : _root_.qbe_tv.Atom} {y4 : _} (h0 : x0 = y0) (h1 : x1 = y1) (h2 : x2 = y2) (h3 : x3 = y3) (h4 : x4 = y4) : H.rep .none (_root_.qbe_tv.Inst.Sel x0 x1 x2 x3 x4) (Pt.qbe_tv.Inst.Sel y0 y1 y2 y3 y4) := by
  refine ⟨⟨h0, h1, h2, h3, h4⟩, ?_⟩
  exact fun _ h => h.elim
macro "pclose_qbe_tv_Inst_Sel" : tactic => `(tactic| exact Pt.qbe_tv.Inst.Sel.make (by peq) (by peq) (by peq) (by peq) (by peq))

instance : Rep _root_.qbe_tv.Block Pt.qbe_tv.Block where
  rel H F x y := match x, y with
    | .mk x0 x1 x2 x3, .mk y0 y1 y2 y3 => x0 = y0 ∧ Rep.rel H F x1 y1 ∧ Rep.rel H F x2 y2 ∧ x3 = y3
  mono h := by
    rename_i x y; cases x <;> cases y
    all_goals first
      | exact fun ⟨h0, h1, h2, h3⟩ => ⟨h0, Rep.mono h h1, Rep.mono h h2, h3⟩
  frame h := by
    rename_i x y; cases x <;> cases y
    all_goals first
      | exact fun ⟨h0, h1, h2, h3⟩ => ⟨h0, Rep.frame h h1, Rep.frame h h2, h3⟩
theorem Pt.qbe_tv.Block.mk.inv {H : Heap} {F : Locs} {x0 : Aeneas.Std.I32} {y0 : _} {x1 : (Pion.Array _root_.qbe_tv.Phi)} {y1 : _} {x2 : (Pion.Array _root_.qbe_tv.Inst)} {y2 : _} {x3 : _root_.qbe_tv.Term} {y3 : _} (h : H.rep F (_root_.qbe_tv.Block.mk x0 x1 x2 x3) (Pt.qbe_tv.Block.mk y0 y1 y2 y3)) : x0 = y0 ∧ H.rep F x1 y1 ∧ H.rep F x2 y2 ∧ x3 = y3 := by
  have ⟨h0, h1, h2, h3⟩ := h.rel
  exact ⟨h0, ⟨h1, h.dom⟩, ⟨h2, h.dom⟩, h3⟩
theorem Pt.qbe_tv.Block.mk.make {H : Heap} {F1 F2 : Locs} {x0 : Aeneas.Std.I32} {y0 : _} {x1 : (Pion.Array _root_.qbe_tv.Phi)} {y1 : _} {x2 : (Pion.Array _root_.qbe_tv.Inst)} {y2 : _} {x3 : _root_.qbe_tv.Term} {y3 : _} (h0 : x0 = y0) (h1 : H.rep F1 x1 y1) (h2 : H.rep F2 x2 y2) (h3 : x3 = y3) : H.rep (F1.or F2) (_root_.qbe_tv.Block.mk x0 x1 x2 x3) (Pt.qbe_tv.Block.mk y0 y1 y2 y3) := by
  refine ⟨⟨h0, Rep.mono (fun l h => by (try simp only [Locs.or]); tauto) h1.rel, Rep.mono (fun l h => by (try simp only [Locs.or]); tauto) h2.rel, h3⟩, ?_⟩
  exact by
    intro l h; (try simp only [Locs.or] at h)
    repeat' first | exact h1.dom l h | exact h2.dom l h | rcases h with h | h
macro "pclose_qbe_tv_Block_mk" : tactic => `(tactic| exact Pt.qbe_tv.Block.mk.make (by peq) (by prep) (by prep) (by peq))
theorem Pt.qbe_tv.Block.id.same {H : Heap} {F : Locs} {x : _root_.qbe_tv.Block} {y : Pt.qbe_tv.Block} (h : H.rep F x y) : x.id = y.id := (by cases x; cases y; exact (Pt.qbe_tv.Block.mk.inv h).1)
theorem Pt.qbe_tv.Block.phis.rep {H : Heap} {F : Locs} {x : _root_.qbe_tv.Block} {y : Pt.qbe_tv.Block} (h : H.rep F x y) : H.rep F x.phis y.phis := (by cases x; cases y; exact (Pt.qbe_tv.Block.mk.inv h).2.1)
theorem Pt.qbe_tv.Block.insts.rep {H : Heap} {F : Locs} {x : _root_.qbe_tv.Block} {y : Pt.qbe_tv.Block} (h : H.rep F x y) : H.rep F x.insts y.insts := (by cases x; cases y; exact (Pt.qbe_tv.Block.mk.inv h).2.2.1)
theorem Pt.qbe_tv.Block.term.same {H : Heap} {F : Locs} {x : _root_.qbe_tv.Block} {y : Pt.qbe_tv.Block} (h : H.rep F x y) : x.term = y.term := (by cases x; cases y; exact (Pt.qbe_tv.Block.mk.inv h).2.2.2)

instance : Rep _root_.qbe_tv.Func Pt.qbe_tv.Func where
  rel H F x y := match x, y with
    | .mk x0 x1 x2, .mk y0 y1 y2 => x0 = y0 ∧ x1 = y1 ∧ Rep.rel H F x2 y2
  mono h := by
    rename_i x y; cases x <;> cases y
    all_goals first
      | exact fun ⟨h0, h1, h2⟩ => ⟨h0, h1, Rep.mono h h2⟩
  frame h := by
    rename_i x y; cases x <;> cases y
    all_goals first
      | exact fun ⟨h0, h1, h2⟩ => ⟨h0, h1, Rep.frame h h2⟩
theorem Pt.qbe_tv.Func.mk.inv {H : Heap} {F : Locs} {x0 : Aeneas.Std.I32} {y0 : _} {x1 : Aeneas.Std.I32} {y1 : _} {x2 : (Pion.Array _root_.qbe_tv.Block)} {y2 : _} (h : H.rep F (_root_.qbe_tv.Func.mk x0 x1 x2) (Pt.qbe_tv.Func.mk y0 y1 y2)) : x0 = y0 ∧ x1 = y1 ∧ H.rep F x2 y2 := by
  have ⟨h0, h1, h2⟩ := h.rel
  exact ⟨h0, h1, ⟨h2, h.dom⟩⟩
theorem Pt.qbe_tv.Func.mk.make {H : Heap} {F2 : Locs} {x0 : Aeneas.Std.I32} {y0 : _} {x1 : Aeneas.Std.I32} {y1 : _} {x2 : (Pion.Array _root_.qbe_tv.Block)} {y2 : _} (h0 : x0 = y0) (h1 : x1 = y1) (h2 : H.rep F2 x2 y2) : H.rep F2 (_root_.qbe_tv.Func.mk x0 x1 x2) (Pt.qbe_tv.Func.mk y0 y1 y2) := by
  refine ⟨⟨h0, h1, Rep.mono (fun l h => by (try simp only [Locs.or]); tauto) h2.rel⟩, ?_⟩
  exact by
    intro l h; (try simp only [Locs.or] at h)
    exact h2.dom l h
macro "pclose_qbe_tv_Func_mk" : tactic => `(tactic| exact Pt.qbe_tv.Func.mk.make (by peq) (by peq) (by prep))
theorem Pt.qbe_tv.Func.nparams.same {H : Heap} {F : Locs} {x : _root_.qbe_tv.Func} {y : Pt.qbe_tv.Func} (h : H.rep F x y) : x.nparams = y.nparams := (by cases x; cases y; exact (Pt.qbe_tv.Func.mk.inv h).1)
theorem Pt.qbe_tv.Func.ntemps.same {H : Heap} {F : Locs} {x : _root_.qbe_tv.Func} {y : Pt.qbe_tv.Func} (h : H.rep F x y) : x.ntemps = y.ntemps := (by cases x; cases y; exact (Pt.qbe_tv.Func.mk.inv h).2.1)
theorem Pt.qbe_tv.Func.blocks.rep {H : Heap} {F : Locs} {x : _root_.qbe_tv.Func} {y : Pt.qbe_tv.Func} (h : H.rep F x y) : H.rep F x.blocks y.blocks := (by cases x; cases y; exact (Pt.qbe_tv.Func.mk.inv h).2.2)

instance : Rep _root_.qbe_tv.FnInfo Pt.qbe_tv.FnInfo where
  rel H F x y := match x, y with
    | .mk x0 x1 x2 x3 x4 x5 x6 x7, .mk y0 y1 y2 y3 y4 y5 y6 y7 => x0 = y0 ∧ x1 = y1 ∧ x2 = y2 ∧ Rep.rel H F x3 y3 ∧ Rep.rel H F x4 y4 ∧ Rep.rel H F x5 y5 ∧ Rep.rel H F x6 y6 ∧ Rep.rel H F x7 y7
  mono h := by
    rename_i x y; cases x <;> cases y
    all_goals first
      | exact fun ⟨h0, h1, h2, h3, h4, h5, h6, h7⟩ => ⟨h0, h1, h2, Rep.mono h h3, Rep.mono h h4, Rep.mono h h5, Rep.mono h h6, Rep.mono h h7⟩
  frame h := by
    rename_i x y; cases x <;> cases y
    all_goals first
      | exact fun ⟨h0, h1, h2, h3, h4, h5, h6, h7⟩ => ⟨h0, h1, h2, Rep.frame h h3, Rep.frame h h4, Rep.frame h h5, Rep.frame h h6, Rep.frame h h7⟩
theorem Pt.qbe_tv.FnInfo.mk.inv {H : Heap} {F : Locs} {x0 : Aeneas.Std.I32} {y0 : _} {x1 : Aeneas.Std.I32} {y1 : _} {x2 : Aeneas.Std.I32} {y2 : _} {x3 : (Pion.Array Aeneas.Std.I32)} {y3 : _} {x4 : (Pion.Array Aeneas.Std.I32)} {y4 : _} {x5 : (Pion.Array Aeneas.Std.I32)} {y5 : _} {x6 : (Pion.Array Bool)} {y6 : _} {x7 : (Pion.Array Aeneas.Std.I32)} {y7 : _} (h : H.rep F (_root_.qbe_tv.FnInfo.mk x0 x1 x2 x3 x4 x5 x6 x7) (Pt.qbe_tv.FnInfo.mk y0 y1 y2 y3 y4 y5 y6 y7)) : x0 = y0 ∧ x1 = y1 ∧ x2 = y2 ∧ H.rep F x3 y3 ∧ H.rep F x4 y4 ∧ H.rep F x5 y5 ∧ H.rep F x6 y6 ∧ H.rep F x7 y7 := by
  have ⟨h0, h1, h2, h3, h4, h5, h6, h7⟩ := h.rel
  exact ⟨h0, h1, h2, ⟨h3, h.dom⟩, ⟨h4, h.dom⟩, ⟨h5, h.dom⟩, ⟨h6, h.dom⟩, ⟨h7, h.dom⟩⟩
theorem Pt.qbe_tv.FnInfo.mk.make {H : Heap} {F3 F4 F5 F6 F7 : Locs} {x0 : Aeneas.Std.I32} {y0 : _} {x1 : Aeneas.Std.I32} {y1 : _} {x2 : Aeneas.Std.I32} {y2 : _} {x3 : (Pion.Array Aeneas.Std.I32)} {y3 : _} {x4 : (Pion.Array Aeneas.Std.I32)} {y4 : _} {x5 : (Pion.Array Aeneas.Std.I32)} {y5 : _} {x6 : (Pion.Array Bool)} {y6 : _} {x7 : (Pion.Array Aeneas.Std.I32)} {y7 : _} (h0 : x0 = y0) (h1 : x1 = y1) (h2 : x2 = y2) (h3 : H.rep F3 x3 y3) (h4 : H.rep F4 x4 y4) (h5 : H.rep F5 x5 y5) (h6 : H.rep F6 x6 y6) (h7 : H.rep F7 x7 y7) : H.rep ((((F3.or F4).or F5).or F6).or F7) (_root_.qbe_tv.FnInfo.mk x0 x1 x2 x3 x4 x5 x6 x7) (Pt.qbe_tv.FnInfo.mk y0 y1 y2 y3 y4 y5 y6 y7) := by
  refine ⟨⟨h0, h1, h2, Rep.mono (fun l h => by (try simp only [Locs.or]); tauto) h3.rel, Rep.mono (fun l h => by (try simp only [Locs.or]); tauto) h4.rel, Rep.mono (fun l h => by (try simp only [Locs.or]); tauto) h5.rel, Rep.mono (fun l h => by (try simp only [Locs.or]); tauto) h6.rel, Rep.mono (fun l h => by (try simp only [Locs.or]); tauto) h7.rel⟩, ?_⟩
  exact by
    intro l h; (try simp only [Locs.or] at h)
    repeat' first | exact h3.dom l h | exact h4.dom l h | exact h5.dom l h | exact h6.dom l h | exact h7.dom l h | rcases h with h | h
macro "pclose_qbe_tv_FnInfo_mk" : tactic => `(tactic| exact Pt.qbe_tv.FnInfo.mk.make (by peq) (by peq) (by peq) (by prep) (by prep) (by prep) (by prep) (by prep))
theorem Pt.qbe_tv.FnInfo.nb.same {H : Heap} {F : Locs} {x : _root_.qbe_tv.FnInfo} {y : Pt.qbe_tv.FnInfo} (h : H.rep F x y) : x.nb = y.nb := (by cases x; cases y; exact (Pt.qbe_tv.FnInfo.mk.inv h).1)
theorem Pt.qbe_tv.FnInfo.nt.same {H : Heap} {F : Locs} {x : _root_.qbe_tv.FnInfo} {y : Pt.qbe_tv.FnInfo} (h : H.rep F x y) : x.nt = y.nt := (by cases x; cases y; exact (Pt.qbe_tv.FnInfo.mk.inv h).2.1)
theorem Pt.qbe_tv.FnInfo.ninst.same {H : Heap} {F : Locs} {x : _root_.qbe_tv.FnInfo} {y : Pt.qbe_tv.FnInfo} (h : H.rep F x y) : x.ninst = y.ninst := (by cases x; cases y; exact (Pt.qbe_tv.FnInfo.mk.inv h).2.2.1)
theorem Pt.qbe_tv.FnInfo.def_kind.rep {H : Heap} {F : Locs} {x : _root_.qbe_tv.FnInfo} {y : Pt.qbe_tv.FnInfo} (h : H.rep F x y) : H.rep F x.def_kind y.def_kind := (by cases x; cases y; exact (Pt.qbe_tv.FnInfo.mk.inv h).2.2.2.1)
theorem Pt.qbe_tv.FnInfo.def_blk.rep {H : Heap} {F : Locs} {x : _root_.qbe_tv.FnInfo} {y : Pt.qbe_tv.FnInfo} (h : H.rep F x y) : H.rep F x.def_blk y.def_blk := (by cases x; cases y; exact (Pt.qbe_tv.FnInfo.mk.inv h).2.2.2.2.1)
theorem Pt.qbe_tv.FnInfo.def_idx.rep {H : Heap} {F : Locs} {x : _root_.qbe_tv.FnInfo} {y : Pt.qbe_tv.FnInfo} (h : H.rep F x y) : H.rep F x.def_idx y.def_idx := (by cases x; cases y; exact (Pt.qbe_tv.FnInfo.mk.inv h).2.2.2.2.2.1)
theorem Pt.qbe_tv.FnInfo.reach.rep {H : Heap} {F : Locs} {x : _root_.qbe_tv.FnInfo} {y : Pt.qbe_tv.FnInfo} (h : H.rep F x y) : H.rep F x.reach y.reach := (by cases x; cases y; exact (Pt.qbe_tv.FnInfo.mk.inv h).2.2.2.2.2.2.1)
theorem Pt.qbe_tv.FnInfo.npred.rep {H : Heap} {F : Locs} {x : _root_.qbe_tv.FnInfo} {y : Pt.qbe_tv.FnInfo} (h : H.rep F x y) : H.rep F x.npred y.npred := (by cases x; cases y; exact (Pt.qbe_tv.FnInfo.mk.inv h).2.2.2.2.2.2.2)

instance : Rep _root_.qbe_tv.PairCert Pt.qbe_tv.PairCert where
  rel H F x y := match x, y with
    | .mk x0 x1 x2 x3 x4, .mk y0 y1 y2 y3 y4 => x0 = y0 ∧ x1 = y1 ∧ Rep.rel H F x2 y2 ∧ Rep.rel H F x3 y3 ∧ x4 = y4
  mono h := by
    rename_i x y; cases x <;> cases y
    all_goals first
      | exact fun ⟨h0, h1, h2, h3, h4⟩ => ⟨h0, h1, Rep.mono h h2, Rep.mono h h3, h4⟩
  frame h := by
    rename_i x y; cases x <;> cases y
    all_goals first
      | exact fun ⟨h0, h1, h2, h3, h4⟩ => ⟨h0, h1, Rep.frame h h2, Rep.frame h h3, h4⟩
theorem Pt.qbe_tv.PairCert.mk.inv {H : Heap} {F : Locs} {x0 : Aeneas.Std.I32} {y0 : _} {x1 : Aeneas.Std.I32} {y1 : _} {x2 : (Pion.Array _root_.qbe_tv.Fact)} {y2 : _} {x3 : (Pion.Array _root_.qbe_tv.Step)} {y3 : _} {x4 : _root_.qbe_tv.EndCert} {y4 : _} (h : H.rep F (_root_.qbe_tv.PairCert.mk x0 x1 x2 x3 x4) (Pt.qbe_tv.PairCert.mk y0 y1 y2 y3 y4)) : x0 = y0 ∧ x1 = y1 ∧ H.rep F x2 y2 ∧ H.rep F x3 y3 ∧ x4 = y4 := by
  have ⟨h0, h1, h2, h3, h4⟩ := h.rel
  exact ⟨h0, h1, ⟨h2, h.dom⟩, ⟨h3, h.dom⟩, h4⟩
theorem Pt.qbe_tv.PairCert.mk.make {H : Heap} {F2 F3 : Locs} {x0 : Aeneas.Std.I32} {y0 : _} {x1 : Aeneas.Std.I32} {y1 : _} {x2 : (Pion.Array _root_.qbe_tv.Fact)} {y2 : _} {x3 : (Pion.Array _root_.qbe_tv.Step)} {y3 : _} {x4 : _root_.qbe_tv.EndCert} {y4 : _} (h0 : x0 = y0) (h1 : x1 = y1) (h2 : H.rep F2 x2 y2) (h3 : H.rep F3 x3 y3) (h4 : x4 = y4) : H.rep (F2.or F3) (_root_.qbe_tv.PairCert.mk x0 x1 x2 x3 x4) (Pt.qbe_tv.PairCert.mk y0 y1 y2 y3 y4) := by
  refine ⟨⟨h0, h1, Rep.mono (fun l h => by (try simp only [Locs.or]); tauto) h2.rel, Rep.mono (fun l h => by (try simp only [Locs.or]); tauto) h3.rel, h4⟩, ?_⟩
  exact by
    intro l h; (try simp only [Locs.or] at h)
    repeat' first | exact h2.dom l h | exact h3.dom l h | rcases h with h | h
macro "pclose_qbe_tv_PairCert_mk" : tactic => `(tactic| exact Pt.qbe_tv.PairCert.mk.make (by peq) (by peq) (by prep) (by prep) (by peq))
theorem Pt.qbe_tv.PairCert.sb.same {H : Heap} {F : Locs} {x : _root_.qbe_tv.PairCert} {y : Pt.qbe_tv.PairCert} (h : H.rep F x y) : x.sb = y.sb := (by cases x; cases y; exact (Pt.qbe_tv.PairCert.mk.inv h).1)
theorem Pt.qbe_tv.PairCert.tb.same {H : Heap} {F : Locs} {x : _root_.qbe_tv.PairCert} {y : Pt.qbe_tv.PairCert} (h : H.rep F x y) : x.tb = y.tb := (by cases x; cases y; exact (Pt.qbe_tv.PairCert.mk.inv h).2.1)
theorem Pt.qbe_tv.PairCert.entry.rep {H : Heap} {F : Locs} {x : _root_.qbe_tv.PairCert} {y : Pt.qbe_tv.PairCert} (h : H.rep F x y) : H.rep F x.entry y.entry := (by cases x; cases y; exact (Pt.qbe_tv.PairCert.mk.inv h).2.2.1)
theorem Pt.qbe_tv.PairCert.steps.rep {H : Heap} {F : Locs} {x : _root_.qbe_tv.PairCert} {y : Pt.qbe_tv.PairCert} (h : H.rep F x y) : H.rep F x.steps y.steps := (by cases x; cases y; exact (Pt.qbe_tv.PairCert.mk.inv h).2.2.2.1)
theorem Pt.qbe_tv.PairCert.fin.same {H : Heap} {F : Locs} {x : _root_.qbe_tv.PairCert} {y : Pt.qbe_tv.PairCert} (h : H.rep F x y) : x.fin = y.fin := (by cases x; cases y; exact (Pt.qbe_tv.PairCert.mk.inv h).2.2.2.2)

instance : Rep _root_.qbe_tv.TgtState Addr where
  rel H F x a := ∃ (c : Pt.qbe_tv.TgtState) (t : Loc → Nat), H.at _ a c ∧ F a.loc ∧ t a.loc = 0 ∧ x.phi_facts = c.phi_facts ∧ x.cur_fin = c.cur_fin ∧ Rep.rel H (F.Part t 1) x.tvid c.tvid ∧ Rep.rel H (F.Part t 2) x.ps c.ps ∧ Rep.rel H (F.Part t 3) x.pt c.pt ∧ Rep.rel H (F.Part t 4) x.pe c.pe ∧ Rep.rel H (F.Part t 5) x.e_sp c.e_sp ∧ Rep.rel H (F.Part t 6) x.e_tp c.e_tp ∧ Rep.rel H (F.Part t 7) x.e_sh c.e_sh ∧ Rep.rel H (F.Part t 8) x.e_th c.e_th ∧ Rep.rel H (F.Part t 9) x.e_fs c.e_fs ∧ Rep.rel H (F.Part t 10) x.cur_cf c.cur_cf ∧ Rep.rel H (F.Part t 11) x.bm_t c.bm_t ∧ Rep.rel H (F.Part t 12) x.bm_s c.bm_s ∧ Rep.rel H (F.Part t 13) x.bm_head c.bm_head ∧ Rep.rel H (F.Part t 14) x.bm_next c.bm_next ∧ Rep.rel H (F.Part t 15) x.pq_head c.pq_head ∧ Rep.rel H (F.Part t 16) x.pq_next c.pq_next ∧ Rep.rel H (F.Part t 17) x.trace c.trace ∧ Rep.rel H (F.Part t 18) x.cur_steps c.cur_steps ∧ Rep.rel H (F.Part t 19) x.pcs c.pcs
  mono h := fun ⟨c, t, h0, h1, ht, p10, p19, r0, r1, r2, r3, r4, r5, r6, r7, r8, r9, r11, r12, r13, r14, r15, r16, r17, r18, r20⟩ => ⟨c, t, h0, h _ h1, ht, p10, p19, Rep.mono (fun l hl => ⟨h l hl.1, hl.2⟩) r0, Rep.mono (fun l hl => ⟨h l hl.1, hl.2⟩) r1, Rep.mono (fun l hl => ⟨h l hl.1, hl.2⟩) r2, Rep.mono (fun l hl => ⟨h l hl.1, hl.2⟩) r3, Rep.mono (fun l hl => ⟨h l hl.1, hl.2⟩) r4, Rep.mono (fun l hl => ⟨h l hl.1, hl.2⟩) r5, Rep.mono (fun l hl => ⟨h l hl.1, hl.2⟩) r6, Rep.mono (fun l hl => ⟨h l hl.1, hl.2⟩) r7, Rep.mono (fun l hl => ⟨h l hl.1, hl.2⟩) r8, Rep.mono (fun l hl => ⟨h l hl.1, hl.2⟩) r9, Rep.mono (fun l hl => ⟨h l hl.1, hl.2⟩) r11, Rep.mono (fun l hl => ⟨h l hl.1, hl.2⟩) r12, Rep.mono (fun l hl => ⟨h l hl.1, hl.2⟩) r13, Rep.mono (fun l hl => ⟨h l hl.1, hl.2⟩) r14, Rep.mono (fun l hl => ⟨h l hl.1, hl.2⟩) r15, Rep.mono (fun l hl => ⟨h l hl.1, hl.2⟩) r16, Rep.mono (fun l hl => ⟨h l hl.1, hl.2⟩) r17, Rep.mono (fun l hl => ⟨h l hl.1, hl.2⟩) r18, Rep.mono (fun l hl => ⟨h l hl.1, hl.2⟩) r20⟩
  frame h := fun ⟨c, t, h0, h1, ht, p10, p19, r0, r1, r2, r3, r4, r5, r6, r7, r8, r9, r11, r12, r13, r14, r15, r16, r17, r18, r20⟩ => ⟨c, t, (h _ h1).trans h0, h1, ht, p10, p19, Rep.frame (fun l hl => h l hl.1) r0, Rep.frame (fun l hl => h l hl.1) r1, Rep.frame (fun l hl => h l hl.1) r2, Rep.frame (fun l hl => h l hl.1) r3, Rep.frame (fun l hl => h l hl.1) r4, Rep.frame (fun l hl => h l hl.1) r5, Rep.frame (fun l hl => h l hl.1) r6, Rep.frame (fun l hl => h l hl.1) r7, Rep.frame (fun l hl => h l hl.1) r8, Rep.frame (fun l hl => h l hl.1) r9, Rep.frame (fun l hl => h l hl.1) r11, Rep.frame (fun l hl => h l hl.1) r12, Rep.frame (fun l hl => h l hl.1) r13, Rep.frame (fun l hl => h l hl.1) r14, Rep.frame (fun l hl => h l hl.1) r15, Rep.frame (fun l hl => h l hl.1) r16, Rep.frame (fun l hl => h l hl.1) r17, Rep.frame (fun l hl => h l hl.1) r18, Rep.frame (fun l hl => h l hl.1) r20⟩
theorem Pt.qbe_tv.TgtState.open {H : Heap} {F : Locs} {x : _root_.qbe_tv.TgtState} {a : Addr} (h : H.rep F x a) :
    ∃ (c : Pt.qbe_tv.TgtState) (t : Loc → Nat), H.Has F ∧ H.at _ a c ∧ F a.loc ∧ t a.loc = 0 ∧ x.phi_facts = c.phi_facts ∧ x.cur_fin = c.cur_fin ∧ H.rep (F.Part t 1) x.tvid c.tvid ∧ H.rep (F.Part t 2) x.ps c.ps ∧ H.rep (F.Part t 3) x.pt c.pt ∧ H.rep (F.Part t 4) x.pe c.pe ∧ H.rep (F.Part t 5) x.e_sp c.e_sp ∧ H.rep (F.Part t 6) x.e_tp c.e_tp ∧ H.rep (F.Part t 7) x.e_sh c.e_sh ∧ H.rep (F.Part t 8) x.e_th c.e_th ∧ H.rep (F.Part t 9) x.e_fs c.e_fs ∧ H.rep (F.Part t 10) x.cur_cf c.cur_cf ∧ H.rep (F.Part t 11) x.bm_t c.bm_t ∧ H.rep (F.Part t 12) x.bm_s c.bm_s ∧ H.rep (F.Part t 13) x.bm_head c.bm_head ∧ H.rep (F.Part t 14) x.bm_next c.bm_next ∧ H.rep (F.Part t 15) x.pq_head c.pq_head ∧ H.rep (F.Part t 16) x.pq_next c.pq_next ∧ H.rep (F.Part t 17) x.trace c.trace ∧ H.rep (F.Part t 18) x.cur_steps c.cur_steps ∧ H.rep (F.Part t 19) x.pcs c.pcs := by
  obtain ⟨c, t, h0, h1, ht, p10, p19, r0, r1, r2, r3, r4, r5, r6, r7, r8, r9, r11, r12, r13, r14, r15, r16, r17, r18, r20⟩ := h.rel
  exact ⟨c, t, h.dom, h0, h1, ht, p10, p19, ⟨r0, fun l hl => h.dom l hl.1⟩, ⟨r1, fun l hl => h.dom l hl.1⟩, ⟨r2, fun l hl => h.dom l hl.1⟩, ⟨r3, fun l hl => h.dom l hl.1⟩, ⟨r4, fun l hl => h.dom l hl.1⟩, ⟨r5, fun l hl => h.dom l hl.1⟩, ⟨r6, fun l hl => h.dom l hl.1⟩, ⟨r7, fun l hl => h.dom l hl.1⟩, ⟨r8, fun l hl => h.dom l hl.1⟩, ⟨r9, fun l hl => h.dom l hl.1⟩, ⟨r11, fun l hl => h.dom l hl.1⟩, ⟨r12, fun l hl => h.dom l hl.1⟩, ⟨r13, fun l hl => h.dom l hl.1⟩, ⟨r14, fun l hl => h.dom l hl.1⟩, ⟨r15, fun l hl => h.dom l hl.1⟩, ⟨r16, fun l hl => h.dom l hl.1⟩, ⟨r17, fun l hl => h.dom l hl.1⟩, ⟨r18, fun l hl => h.dom l hl.1⟩, ⟨r20, fun l hl => h.dom l hl.1⟩⟩
theorem Pt.qbe_tv.TgtState.close {H : Heap} {F : Locs} {x : _root_.qbe_tv.TgtState} {a : Addr} {t : Loc → Nat} {c : Pt.qbe_tv.TgtState} (h0 : H.at _ a c)
    (r0 : H.rep (F.Part t 1) x.tvid c.tvid) (r1 : H.rep (F.Part t 2) x.ps c.ps) (r2 : H.rep (F.Part t 3) x.pt c.pt) (r3 : H.rep (F.Part t 4) x.pe c.pe) (r4 : H.rep (F.Part t 5) x.e_sp c.e_sp) (r5 : H.rep (F.Part t 6) x.e_tp c.e_tp) (r6 : H.rep (F.Part t 7) x.e_sh c.e_sh) (r7 : H.rep (F.Part t 8) x.e_th c.e_th) (r8 : H.rep (F.Part t 9) x.e_fs c.e_fs) (r9 : H.rep (F.Part t 10) x.cur_cf c.cur_cf) (r11 : H.rep (F.Part t 11) x.bm_t c.bm_t) (r12 : H.rep (F.Part t 12) x.bm_s c.bm_s) (r13 : H.rep (F.Part t 13) x.bm_head c.bm_head) (r14 : H.rep (F.Part t 14) x.bm_next c.bm_next) (r15 : H.rep (F.Part t 15) x.pq_head c.pq_head) (r16 : H.rep (F.Part t 16) x.pq_next c.pq_next) (r17 : H.rep (F.Part t 17) x.trace c.trace) (r18 : H.rep (F.Part t 18) x.cur_steps c.cur_steps) (r20 : H.rep (F.Part t 19) x.pcs c.pcs) (p10 : x.phi_facts = c.phi_facts) (p19 : x.cur_fin = c.cur_fin)
    (h1 : F a.loc) (ht : t a.loc = 0) (hF : H.Has F) : H.rep F x a :=
  ⟨⟨c, t, h0, h1, ht, p10, p19, r0.rel, r1.rel, r2.rel, r3.rel, r4.rel, r5.rel, r6.rel, r7.rel, r8.rel, r9.rel, r11.rel, r12.rel, r13.rel, r14.rel, r15.rel, r16.rel, r17.rel, r18.rel, r20.rel⟩, hF⟩
theorem Pt.qbe_tv.TgtState.close1 {H : Heap} {F : Locs} {x : _root_.qbe_tv.TgtState} {a : Addr} {G : Locs} {t : Loc → Nat} {c : Pt.qbe_tv.TgtState} (h0 : H.at _ a c)
    (r1 : H.rep (F.Part t 2) x.ps c.ps) (r2 : H.rep (F.Part t 3) x.pt c.pt) (r3 : H.rep (F.Part t 4) x.pe c.pe) (r4 : H.rep (F.Part t 5) x.e_sp c.e_sp) (r5 : H.rep (F.Part t 6) x.e_tp c.e_tp) (r6 : H.rep (F.Part t 7) x.e_sh c.e_sh) (r7 : H.rep (F.Part t 8) x.e_th c.e_th) (r8 : H.rep (F.Part t 9) x.e_fs c.e_fs) (r9 : H.rep (F.Part t 10) x.cur_cf c.cur_cf) (r11 : H.rep (F.Part t 11) x.bm_t c.bm_t) (r12 : H.rep (F.Part t 12) x.bm_s c.bm_s) (r13 : H.rep (F.Part t 13) x.bm_head c.bm_head) (r14 : H.rep (F.Part t 14) x.bm_next c.bm_next) (r15 : H.rep (F.Part t 15) x.pq_head c.pq_head) (r16 : H.rep (F.Part t 16) x.pq_next c.pq_next) (r17 : H.rep (F.Part t 17) x.trace c.trace) (r18 : H.rep (F.Part t 18) x.cur_steps c.cur_steps) (r20 : H.rep (F.Part t 19) x.pcs c.pcs) (r0 : H.rep G x.tvid c.tvid) (p10 : x.phi_facts = c.phi_facts) (p19 : x.cur_fin = c.cur_fin)
    (h1 : F a.loc) (ht : t a.loc = 0) (hd : G.Disj F) (hF : H.Has F) : H.rep (F.or G) x a :=
  ⟨⟨c, F.retag t 1, h0, .inl h1, (by unfold Locs.retag; rw [if_pos h1]; exact ht), p10, p19, Rep.mono (fun _ => Locs.retag_new hd) r0.rel, Rep.mono (fun _ => Locs.retag_old) r1.rel, Rep.mono (fun _ => Locs.retag_old) r2.rel, Rep.mono (fun _ => Locs.retag_old) r3.rel, Rep.mono (fun _ => Locs.retag_old) r4.rel, Rep.mono (fun _ => Locs.retag_old) r5.rel, Rep.mono (fun _ => Locs.retag_old) r6.rel, Rep.mono (fun _ => Locs.retag_old) r7.rel, Rep.mono (fun _ => Locs.retag_old) r8.rel, Rep.mono (fun _ => Locs.retag_old) r9.rel, Rep.mono (fun _ => Locs.retag_old) r11.rel, Rep.mono (fun _ => Locs.retag_old) r12.rel, Rep.mono (fun _ => Locs.retag_old) r13.rel, Rep.mono (fun _ => Locs.retag_old) r14.rel, Rep.mono (fun _ => Locs.retag_old) r15.rel, Rep.mono (fun _ => Locs.retag_old) r16.rel, Rep.mono (fun _ => Locs.retag_old) r17.rel, Rep.mono (fun _ => Locs.retag_old) r18.rel, Rep.mono (fun _ => Locs.retag_old) r20.rel⟩,
    fun l h => h.elim (hF l) (r0.dom l)⟩
theorem Pt.qbe_tv.TgtState.close2 {H : Heap} {F : Locs} {x : _root_.qbe_tv.TgtState} {a : Addr} {G : Locs} {t : Loc → Nat} {c : Pt.qbe_tv.TgtState} (h0 : H.at _ a c)
    (r0 : H.rep (F.Part t 1) x.tvid c.tvid) (r2 : H.rep (F.Part t 3) x.pt c.pt) (r3 : H.rep (F.Part t 4) x.pe c.pe) (r4 : H.rep (F.Part t 5) x.e_sp c.e_sp) (r5 : H.rep (F.Part t 6) x.e_tp c.e_tp) (r6 : H.rep (F.Part t 7) x.e_sh c.e_sh) (r7 : H.rep (F.Part t 8) x.e_th c.e_th) (r8 : H.rep (F.Part t 9) x.e_fs c.e_fs) (r9 : H.rep (F.Part t 10) x.cur_cf c.cur_cf) (r11 : H.rep (F.Part t 11) x.bm_t c.bm_t) (r12 : H.rep (F.Part t 12) x.bm_s c.bm_s) (r13 : H.rep (F.Part t 13) x.bm_head c.bm_head) (r14 : H.rep (F.Part t 14) x.bm_next c.bm_next) (r15 : H.rep (F.Part t 15) x.pq_head c.pq_head) (r16 : H.rep (F.Part t 16) x.pq_next c.pq_next) (r17 : H.rep (F.Part t 17) x.trace c.trace) (r18 : H.rep (F.Part t 18) x.cur_steps c.cur_steps) (r20 : H.rep (F.Part t 19) x.pcs c.pcs) (r1 : H.rep G x.ps c.ps) (p10 : x.phi_facts = c.phi_facts) (p19 : x.cur_fin = c.cur_fin)
    (h1 : F a.loc) (ht : t a.loc = 0) (hd : G.Disj F) (hF : H.Has F) : H.rep (F.or G) x a :=
  ⟨⟨c, F.retag t 2, h0, .inl h1, (by unfold Locs.retag; rw [if_pos h1]; exact ht), p10, p19, Rep.mono (fun _ => Locs.retag_old) r0.rel, Rep.mono (fun _ => Locs.retag_new hd) r1.rel, Rep.mono (fun _ => Locs.retag_old) r2.rel, Rep.mono (fun _ => Locs.retag_old) r3.rel, Rep.mono (fun _ => Locs.retag_old) r4.rel, Rep.mono (fun _ => Locs.retag_old) r5.rel, Rep.mono (fun _ => Locs.retag_old) r6.rel, Rep.mono (fun _ => Locs.retag_old) r7.rel, Rep.mono (fun _ => Locs.retag_old) r8.rel, Rep.mono (fun _ => Locs.retag_old) r9.rel, Rep.mono (fun _ => Locs.retag_old) r11.rel, Rep.mono (fun _ => Locs.retag_old) r12.rel, Rep.mono (fun _ => Locs.retag_old) r13.rel, Rep.mono (fun _ => Locs.retag_old) r14.rel, Rep.mono (fun _ => Locs.retag_old) r15.rel, Rep.mono (fun _ => Locs.retag_old) r16.rel, Rep.mono (fun _ => Locs.retag_old) r17.rel, Rep.mono (fun _ => Locs.retag_old) r18.rel, Rep.mono (fun _ => Locs.retag_old) r20.rel⟩,
    fun l h => h.elim (hF l) (r1.dom l)⟩
theorem Pt.qbe_tv.TgtState.close3 {H : Heap} {F : Locs} {x : _root_.qbe_tv.TgtState} {a : Addr} {G : Locs} {t : Loc → Nat} {c : Pt.qbe_tv.TgtState} (h0 : H.at _ a c)
    (r0 : H.rep (F.Part t 1) x.tvid c.tvid) (r1 : H.rep (F.Part t 2) x.ps c.ps) (r3 : H.rep (F.Part t 4) x.pe c.pe) (r4 : H.rep (F.Part t 5) x.e_sp c.e_sp) (r5 : H.rep (F.Part t 6) x.e_tp c.e_tp) (r6 : H.rep (F.Part t 7) x.e_sh c.e_sh) (r7 : H.rep (F.Part t 8) x.e_th c.e_th) (r8 : H.rep (F.Part t 9) x.e_fs c.e_fs) (r9 : H.rep (F.Part t 10) x.cur_cf c.cur_cf) (r11 : H.rep (F.Part t 11) x.bm_t c.bm_t) (r12 : H.rep (F.Part t 12) x.bm_s c.bm_s) (r13 : H.rep (F.Part t 13) x.bm_head c.bm_head) (r14 : H.rep (F.Part t 14) x.bm_next c.bm_next) (r15 : H.rep (F.Part t 15) x.pq_head c.pq_head) (r16 : H.rep (F.Part t 16) x.pq_next c.pq_next) (r17 : H.rep (F.Part t 17) x.trace c.trace) (r18 : H.rep (F.Part t 18) x.cur_steps c.cur_steps) (r20 : H.rep (F.Part t 19) x.pcs c.pcs) (r2 : H.rep G x.pt c.pt) (p10 : x.phi_facts = c.phi_facts) (p19 : x.cur_fin = c.cur_fin)
    (h1 : F a.loc) (ht : t a.loc = 0) (hd : G.Disj F) (hF : H.Has F) : H.rep (F.or G) x a :=
  ⟨⟨c, F.retag t 3, h0, .inl h1, (by unfold Locs.retag; rw [if_pos h1]; exact ht), p10, p19, Rep.mono (fun _ => Locs.retag_old) r0.rel, Rep.mono (fun _ => Locs.retag_old) r1.rel, Rep.mono (fun _ => Locs.retag_new hd) r2.rel, Rep.mono (fun _ => Locs.retag_old) r3.rel, Rep.mono (fun _ => Locs.retag_old) r4.rel, Rep.mono (fun _ => Locs.retag_old) r5.rel, Rep.mono (fun _ => Locs.retag_old) r6.rel, Rep.mono (fun _ => Locs.retag_old) r7.rel, Rep.mono (fun _ => Locs.retag_old) r8.rel, Rep.mono (fun _ => Locs.retag_old) r9.rel, Rep.mono (fun _ => Locs.retag_old) r11.rel, Rep.mono (fun _ => Locs.retag_old) r12.rel, Rep.mono (fun _ => Locs.retag_old) r13.rel, Rep.mono (fun _ => Locs.retag_old) r14.rel, Rep.mono (fun _ => Locs.retag_old) r15.rel, Rep.mono (fun _ => Locs.retag_old) r16.rel, Rep.mono (fun _ => Locs.retag_old) r17.rel, Rep.mono (fun _ => Locs.retag_old) r18.rel, Rep.mono (fun _ => Locs.retag_old) r20.rel⟩,
    fun l h => h.elim (hF l) (r2.dom l)⟩
theorem Pt.qbe_tv.TgtState.close4 {H : Heap} {F : Locs} {x : _root_.qbe_tv.TgtState} {a : Addr} {G : Locs} {t : Loc → Nat} {c : Pt.qbe_tv.TgtState} (h0 : H.at _ a c)
    (r0 : H.rep (F.Part t 1) x.tvid c.tvid) (r1 : H.rep (F.Part t 2) x.ps c.ps) (r2 : H.rep (F.Part t 3) x.pt c.pt) (r4 : H.rep (F.Part t 5) x.e_sp c.e_sp) (r5 : H.rep (F.Part t 6) x.e_tp c.e_tp) (r6 : H.rep (F.Part t 7) x.e_sh c.e_sh) (r7 : H.rep (F.Part t 8) x.e_th c.e_th) (r8 : H.rep (F.Part t 9) x.e_fs c.e_fs) (r9 : H.rep (F.Part t 10) x.cur_cf c.cur_cf) (r11 : H.rep (F.Part t 11) x.bm_t c.bm_t) (r12 : H.rep (F.Part t 12) x.bm_s c.bm_s) (r13 : H.rep (F.Part t 13) x.bm_head c.bm_head) (r14 : H.rep (F.Part t 14) x.bm_next c.bm_next) (r15 : H.rep (F.Part t 15) x.pq_head c.pq_head) (r16 : H.rep (F.Part t 16) x.pq_next c.pq_next) (r17 : H.rep (F.Part t 17) x.trace c.trace) (r18 : H.rep (F.Part t 18) x.cur_steps c.cur_steps) (r20 : H.rep (F.Part t 19) x.pcs c.pcs) (r3 : H.rep G x.pe c.pe) (p10 : x.phi_facts = c.phi_facts) (p19 : x.cur_fin = c.cur_fin)
    (h1 : F a.loc) (ht : t a.loc = 0) (hd : G.Disj F) (hF : H.Has F) : H.rep (F.or G) x a :=
  ⟨⟨c, F.retag t 4, h0, .inl h1, (by unfold Locs.retag; rw [if_pos h1]; exact ht), p10, p19, Rep.mono (fun _ => Locs.retag_old) r0.rel, Rep.mono (fun _ => Locs.retag_old) r1.rel, Rep.mono (fun _ => Locs.retag_old) r2.rel, Rep.mono (fun _ => Locs.retag_new hd) r3.rel, Rep.mono (fun _ => Locs.retag_old) r4.rel, Rep.mono (fun _ => Locs.retag_old) r5.rel, Rep.mono (fun _ => Locs.retag_old) r6.rel, Rep.mono (fun _ => Locs.retag_old) r7.rel, Rep.mono (fun _ => Locs.retag_old) r8.rel, Rep.mono (fun _ => Locs.retag_old) r9.rel, Rep.mono (fun _ => Locs.retag_old) r11.rel, Rep.mono (fun _ => Locs.retag_old) r12.rel, Rep.mono (fun _ => Locs.retag_old) r13.rel, Rep.mono (fun _ => Locs.retag_old) r14.rel, Rep.mono (fun _ => Locs.retag_old) r15.rel, Rep.mono (fun _ => Locs.retag_old) r16.rel, Rep.mono (fun _ => Locs.retag_old) r17.rel, Rep.mono (fun _ => Locs.retag_old) r18.rel, Rep.mono (fun _ => Locs.retag_old) r20.rel⟩,
    fun l h => h.elim (hF l) (r3.dom l)⟩
theorem Pt.qbe_tv.TgtState.close5 {H : Heap} {F : Locs} {x : _root_.qbe_tv.TgtState} {a : Addr} {G : Locs} {t : Loc → Nat} {c : Pt.qbe_tv.TgtState} (h0 : H.at _ a c)
    (r0 : H.rep (F.Part t 1) x.tvid c.tvid) (r1 : H.rep (F.Part t 2) x.ps c.ps) (r2 : H.rep (F.Part t 3) x.pt c.pt) (r3 : H.rep (F.Part t 4) x.pe c.pe) (r5 : H.rep (F.Part t 6) x.e_tp c.e_tp) (r6 : H.rep (F.Part t 7) x.e_sh c.e_sh) (r7 : H.rep (F.Part t 8) x.e_th c.e_th) (r8 : H.rep (F.Part t 9) x.e_fs c.e_fs) (r9 : H.rep (F.Part t 10) x.cur_cf c.cur_cf) (r11 : H.rep (F.Part t 11) x.bm_t c.bm_t) (r12 : H.rep (F.Part t 12) x.bm_s c.bm_s) (r13 : H.rep (F.Part t 13) x.bm_head c.bm_head) (r14 : H.rep (F.Part t 14) x.bm_next c.bm_next) (r15 : H.rep (F.Part t 15) x.pq_head c.pq_head) (r16 : H.rep (F.Part t 16) x.pq_next c.pq_next) (r17 : H.rep (F.Part t 17) x.trace c.trace) (r18 : H.rep (F.Part t 18) x.cur_steps c.cur_steps) (r20 : H.rep (F.Part t 19) x.pcs c.pcs) (r4 : H.rep G x.e_sp c.e_sp) (p10 : x.phi_facts = c.phi_facts) (p19 : x.cur_fin = c.cur_fin)
    (h1 : F a.loc) (ht : t a.loc = 0) (hd : G.Disj F) (hF : H.Has F) : H.rep (F.or G) x a :=
  ⟨⟨c, F.retag t 5, h0, .inl h1, (by unfold Locs.retag; rw [if_pos h1]; exact ht), p10, p19, Rep.mono (fun _ => Locs.retag_old) r0.rel, Rep.mono (fun _ => Locs.retag_old) r1.rel, Rep.mono (fun _ => Locs.retag_old) r2.rel, Rep.mono (fun _ => Locs.retag_old) r3.rel, Rep.mono (fun _ => Locs.retag_new hd) r4.rel, Rep.mono (fun _ => Locs.retag_old) r5.rel, Rep.mono (fun _ => Locs.retag_old) r6.rel, Rep.mono (fun _ => Locs.retag_old) r7.rel, Rep.mono (fun _ => Locs.retag_old) r8.rel, Rep.mono (fun _ => Locs.retag_old) r9.rel, Rep.mono (fun _ => Locs.retag_old) r11.rel, Rep.mono (fun _ => Locs.retag_old) r12.rel, Rep.mono (fun _ => Locs.retag_old) r13.rel, Rep.mono (fun _ => Locs.retag_old) r14.rel, Rep.mono (fun _ => Locs.retag_old) r15.rel, Rep.mono (fun _ => Locs.retag_old) r16.rel, Rep.mono (fun _ => Locs.retag_old) r17.rel, Rep.mono (fun _ => Locs.retag_old) r18.rel, Rep.mono (fun _ => Locs.retag_old) r20.rel⟩,
    fun l h => h.elim (hF l) (r4.dom l)⟩
theorem Pt.qbe_tv.TgtState.close6 {H : Heap} {F : Locs} {x : _root_.qbe_tv.TgtState} {a : Addr} {G : Locs} {t : Loc → Nat} {c : Pt.qbe_tv.TgtState} (h0 : H.at _ a c)
    (r0 : H.rep (F.Part t 1) x.tvid c.tvid) (r1 : H.rep (F.Part t 2) x.ps c.ps) (r2 : H.rep (F.Part t 3) x.pt c.pt) (r3 : H.rep (F.Part t 4) x.pe c.pe) (r4 : H.rep (F.Part t 5) x.e_sp c.e_sp) (r6 : H.rep (F.Part t 7) x.e_sh c.e_sh) (r7 : H.rep (F.Part t 8) x.e_th c.e_th) (r8 : H.rep (F.Part t 9) x.e_fs c.e_fs) (r9 : H.rep (F.Part t 10) x.cur_cf c.cur_cf) (r11 : H.rep (F.Part t 11) x.bm_t c.bm_t) (r12 : H.rep (F.Part t 12) x.bm_s c.bm_s) (r13 : H.rep (F.Part t 13) x.bm_head c.bm_head) (r14 : H.rep (F.Part t 14) x.bm_next c.bm_next) (r15 : H.rep (F.Part t 15) x.pq_head c.pq_head) (r16 : H.rep (F.Part t 16) x.pq_next c.pq_next) (r17 : H.rep (F.Part t 17) x.trace c.trace) (r18 : H.rep (F.Part t 18) x.cur_steps c.cur_steps) (r20 : H.rep (F.Part t 19) x.pcs c.pcs) (r5 : H.rep G x.e_tp c.e_tp) (p10 : x.phi_facts = c.phi_facts) (p19 : x.cur_fin = c.cur_fin)
    (h1 : F a.loc) (ht : t a.loc = 0) (hd : G.Disj F) (hF : H.Has F) : H.rep (F.or G) x a :=
  ⟨⟨c, F.retag t 6, h0, .inl h1, (by unfold Locs.retag; rw [if_pos h1]; exact ht), p10, p19, Rep.mono (fun _ => Locs.retag_old) r0.rel, Rep.mono (fun _ => Locs.retag_old) r1.rel, Rep.mono (fun _ => Locs.retag_old) r2.rel, Rep.mono (fun _ => Locs.retag_old) r3.rel, Rep.mono (fun _ => Locs.retag_old) r4.rel, Rep.mono (fun _ => Locs.retag_new hd) r5.rel, Rep.mono (fun _ => Locs.retag_old) r6.rel, Rep.mono (fun _ => Locs.retag_old) r7.rel, Rep.mono (fun _ => Locs.retag_old) r8.rel, Rep.mono (fun _ => Locs.retag_old) r9.rel, Rep.mono (fun _ => Locs.retag_old) r11.rel, Rep.mono (fun _ => Locs.retag_old) r12.rel, Rep.mono (fun _ => Locs.retag_old) r13.rel, Rep.mono (fun _ => Locs.retag_old) r14.rel, Rep.mono (fun _ => Locs.retag_old) r15.rel, Rep.mono (fun _ => Locs.retag_old) r16.rel, Rep.mono (fun _ => Locs.retag_old) r17.rel, Rep.mono (fun _ => Locs.retag_old) r18.rel, Rep.mono (fun _ => Locs.retag_old) r20.rel⟩,
    fun l h => h.elim (hF l) (r5.dom l)⟩
theorem Pt.qbe_tv.TgtState.close7 {H : Heap} {F : Locs} {x : _root_.qbe_tv.TgtState} {a : Addr} {G : Locs} {t : Loc → Nat} {c : Pt.qbe_tv.TgtState} (h0 : H.at _ a c)
    (r0 : H.rep (F.Part t 1) x.tvid c.tvid) (r1 : H.rep (F.Part t 2) x.ps c.ps) (r2 : H.rep (F.Part t 3) x.pt c.pt) (r3 : H.rep (F.Part t 4) x.pe c.pe) (r4 : H.rep (F.Part t 5) x.e_sp c.e_sp) (r5 : H.rep (F.Part t 6) x.e_tp c.e_tp) (r7 : H.rep (F.Part t 8) x.e_th c.e_th) (r8 : H.rep (F.Part t 9) x.e_fs c.e_fs) (r9 : H.rep (F.Part t 10) x.cur_cf c.cur_cf) (r11 : H.rep (F.Part t 11) x.bm_t c.bm_t) (r12 : H.rep (F.Part t 12) x.bm_s c.bm_s) (r13 : H.rep (F.Part t 13) x.bm_head c.bm_head) (r14 : H.rep (F.Part t 14) x.bm_next c.bm_next) (r15 : H.rep (F.Part t 15) x.pq_head c.pq_head) (r16 : H.rep (F.Part t 16) x.pq_next c.pq_next) (r17 : H.rep (F.Part t 17) x.trace c.trace) (r18 : H.rep (F.Part t 18) x.cur_steps c.cur_steps) (r20 : H.rep (F.Part t 19) x.pcs c.pcs) (r6 : H.rep G x.e_sh c.e_sh) (p10 : x.phi_facts = c.phi_facts) (p19 : x.cur_fin = c.cur_fin)
    (h1 : F a.loc) (ht : t a.loc = 0) (hd : G.Disj F) (hF : H.Has F) : H.rep (F.or G) x a :=
  ⟨⟨c, F.retag t 7, h0, .inl h1, (by unfold Locs.retag; rw [if_pos h1]; exact ht), p10, p19, Rep.mono (fun _ => Locs.retag_old) r0.rel, Rep.mono (fun _ => Locs.retag_old) r1.rel, Rep.mono (fun _ => Locs.retag_old) r2.rel, Rep.mono (fun _ => Locs.retag_old) r3.rel, Rep.mono (fun _ => Locs.retag_old) r4.rel, Rep.mono (fun _ => Locs.retag_old) r5.rel, Rep.mono (fun _ => Locs.retag_new hd) r6.rel, Rep.mono (fun _ => Locs.retag_old) r7.rel, Rep.mono (fun _ => Locs.retag_old) r8.rel, Rep.mono (fun _ => Locs.retag_old) r9.rel, Rep.mono (fun _ => Locs.retag_old) r11.rel, Rep.mono (fun _ => Locs.retag_old) r12.rel, Rep.mono (fun _ => Locs.retag_old) r13.rel, Rep.mono (fun _ => Locs.retag_old) r14.rel, Rep.mono (fun _ => Locs.retag_old) r15.rel, Rep.mono (fun _ => Locs.retag_old) r16.rel, Rep.mono (fun _ => Locs.retag_old) r17.rel, Rep.mono (fun _ => Locs.retag_old) r18.rel, Rep.mono (fun _ => Locs.retag_old) r20.rel⟩,
    fun l h => h.elim (hF l) (r6.dom l)⟩
theorem Pt.qbe_tv.TgtState.close8 {H : Heap} {F : Locs} {x : _root_.qbe_tv.TgtState} {a : Addr} {G : Locs} {t : Loc → Nat} {c : Pt.qbe_tv.TgtState} (h0 : H.at _ a c)
    (r0 : H.rep (F.Part t 1) x.tvid c.tvid) (r1 : H.rep (F.Part t 2) x.ps c.ps) (r2 : H.rep (F.Part t 3) x.pt c.pt) (r3 : H.rep (F.Part t 4) x.pe c.pe) (r4 : H.rep (F.Part t 5) x.e_sp c.e_sp) (r5 : H.rep (F.Part t 6) x.e_tp c.e_tp) (r6 : H.rep (F.Part t 7) x.e_sh c.e_sh) (r8 : H.rep (F.Part t 9) x.e_fs c.e_fs) (r9 : H.rep (F.Part t 10) x.cur_cf c.cur_cf) (r11 : H.rep (F.Part t 11) x.bm_t c.bm_t) (r12 : H.rep (F.Part t 12) x.bm_s c.bm_s) (r13 : H.rep (F.Part t 13) x.bm_head c.bm_head) (r14 : H.rep (F.Part t 14) x.bm_next c.bm_next) (r15 : H.rep (F.Part t 15) x.pq_head c.pq_head) (r16 : H.rep (F.Part t 16) x.pq_next c.pq_next) (r17 : H.rep (F.Part t 17) x.trace c.trace) (r18 : H.rep (F.Part t 18) x.cur_steps c.cur_steps) (r20 : H.rep (F.Part t 19) x.pcs c.pcs) (r7 : H.rep G x.e_th c.e_th) (p10 : x.phi_facts = c.phi_facts) (p19 : x.cur_fin = c.cur_fin)
    (h1 : F a.loc) (ht : t a.loc = 0) (hd : G.Disj F) (hF : H.Has F) : H.rep (F.or G) x a :=
  ⟨⟨c, F.retag t 8, h0, .inl h1, (by unfold Locs.retag; rw [if_pos h1]; exact ht), p10, p19, Rep.mono (fun _ => Locs.retag_old) r0.rel, Rep.mono (fun _ => Locs.retag_old) r1.rel, Rep.mono (fun _ => Locs.retag_old) r2.rel, Rep.mono (fun _ => Locs.retag_old) r3.rel, Rep.mono (fun _ => Locs.retag_old) r4.rel, Rep.mono (fun _ => Locs.retag_old) r5.rel, Rep.mono (fun _ => Locs.retag_old) r6.rel, Rep.mono (fun _ => Locs.retag_new hd) r7.rel, Rep.mono (fun _ => Locs.retag_old) r8.rel, Rep.mono (fun _ => Locs.retag_old) r9.rel, Rep.mono (fun _ => Locs.retag_old) r11.rel, Rep.mono (fun _ => Locs.retag_old) r12.rel, Rep.mono (fun _ => Locs.retag_old) r13.rel, Rep.mono (fun _ => Locs.retag_old) r14.rel, Rep.mono (fun _ => Locs.retag_old) r15.rel, Rep.mono (fun _ => Locs.retag_old) r16.rel, Rep.mono (fun _ => Locs.retag_old) r17.rel, Rep.mono (fun _ => Locs.retag_old) r18.rel, Rep.mono (fun _ => Locs.retag_old) r20.rel⟩,
    fun l h => h.elim (hF l) (r7.dom l)⟩
theorem Pt.qbe_tv.TgtState.close9 {H : Heap} {F : Locs} {x : _root_.qbe_tv.TgtState} {a : Addr} {G : Locs} {t : Loc → Nat} {c : Pt.qbe_tv.TgtState} (h0 : H.at _ a c)
    (r0 : H.rep (F.Part t 1) x.tvid c.tvid) (r1 : H.rep (F.Part t 2) x.ps c.ps) (r2 : H.rep (F.Part t 3) x.pt c.pt) (r3 : H.rep (F.Part t 4) x.pe c.pe) (r4 : H.rep (F.Part t 5) x.e_sp c.e_sp) (r5 : H.rep (F.Part t 6) x.e_tp c.e_tp) (r6 : H.rep (F.Part t 7) x.e_sh c.e_sh) (r7 : H.rep (F.Part t 8) x.e_th c.e_th) (r9 : H.rep (F.Part t 10) x.cur_cf c.cur_cf) (r11 : H.rep (F.Part t 11) x.bm_t c.bm_t) (r12 : H.rep (F.Part t 12) x.bm_s c.bm_s) (r13 : H.rep (F.Part t 13) x.bm_head c.bm_head) (r14 : H.rep (F.Part t 14) x.bm_next c.bm_next) (r15 : H.rep (F.Part t 15) x.pq_head c.pq_head) (r16 : H.rep (F.Part t 16) x.pq_next c.pq_next) (r17 : H.rep (F.Part t 17) x.trace c.trace) (r18 : H.rep (F.Part t 18) x.cur_steps c.cur_steps) (r20 : H.rep (F.Part t 19) x.pcs c.pcs) (r8 : H.rep G x.e_fs c.e_fs) (p10 : x.phi_facts = c.phi_facts) (p19 : x.cur_fin = c.cur_fin)
    (h1 : F a.loc) (ht : t a.loc = 0) (hd : G.Disj F) (hF : H.Has F) : H.rep (F.or G) x a :=
  ⟨⟨c, F.retag t 9, h0, .inl h1, (by unfold Locs.retag; rw [if_pos h1]; exact ht), p10, p19, Rep.mono (fun _ => Locs.retag_old) r0.rel, Rep.mono (fun _ => Locs.retag_old) r1.rel, Rep.mono (fun _ => Locs.retag_old) r2.rel, Rep.mono (fun _ => Locs.retag_old) r3.rel, Rep.mono (fun _ => Locs.retag_old) r4.rel, Rep.mono (fun _ => Locs.retag_old) r5.rel, Rep.mono (fun _ => Locs.retag_old) r6.rel, Rep.mono (fun _ => Locs.retag_old) r7.rel, Rep.mono (fun _ => Locs.retag_new hd) r8.rel, Rep.mono (fun _ => Locs.retag_old) r9.rel, Rep.mono (fun _ => Locs.retag_old) r11.rel, Rep.mono (fun _ => Locs.retag_old) r12.rel, Rep.mono (fun _ => Locs.retag_old) r13.rel, Rep.mono (fun _ => Locs.retag_old) r14.rel, Rep.mono (fun _ => Locs.retag_old) r15.rel, Rep.mono (fun _ => Locs.retag_old) r16.rel, Rep.mono (fun _ => Locs.retag_old) r17.rel, Rep.mono (fun _ => Locs.retag_old) r18.rel, Rep.mono (fun _ => Locs.retag_old) r20.rel⟩,
    fun l h => h.elim (hF l) (r8.dom l)⟩
theorem Pt.qbe_tv.TgtState.close10 {H : Heap} {F : Locs} {x : _root_.qbe_tv.TgtState} {a : Addr} {G : Locs} {t : Loc → Nat} {c : Pt.qbe_tv.TgtState} (h0 : H.at _ a c)
    (r0 : H.rep (F.Part t 1) x.tvid c.tvid) (r1 : H.rep (F.Part t 2) x.ps c.ps) (r2 : H.rep (F.Part t 3) x.pt c.pt) (r3 : H.rep (F.Part t 4) x.pe c.pe) (r4 : H.rep (F.Part t 5) x.e_sp c.e_sp) (r5 : H.rep (F.Part t 6) x.e_tp c.e_tp) (r6 : H.rep (F.Part t 7) x.e_sh c.e_sh) (r7 : H.rep (F.Part t 8) x.e_th c.e_th) (r8 : H.rep (F.Part t 9) x.e_fs c.e_fs) (r11 : H.rep (F.Part t 11) x.bm_t c.bm_t) (r12 : H.rep (F.Part t 12) x.bm_s c.bm_s) (r13 : H.rep (F.Part t 13) x.bm_head c.bm_head) (r14 : H.rep (F.Part t 14) x.bm_next c.bm_next) (r15 : H.rep (F.Part t 15) x.pq_head c.pq_head) (r16 : H.rep (F.Part t 16) x.pq_next c.pq_next) (r17 : H.rep (F.Part t 17) x.trace c.trace) (r18 : H.rep (F.Part t 18) x.cur_steps c.cur_steps) (r20 : H.rep (F.Part t 19) x.pcs c.pcs) (r9 : H.rep G x.cur_cf c.cur_cf) (p10 : x.phi_facts = c.phi_facts) (p19 : x.cur_fin = c.cur_fin)
    (h1 : F a.loc) (ht : t a.loc = 0) (hd : G.Disj F) (hF : H.Has F) : H.rep (F.or G) x a :=
  ⟨⟨c, F.retag t 10, h0, .inl h1, (by unfold Locs.retag; rw [if_pos h1]; exact ht), p10, p19, Rep.mono (fun _ => Locs.retag_old) r0.rel, Rep.mono (fun _ => Locs.retag_old) r1.rel, Rep.mono (fun _ => Locs.retag_old) r2.rel, Rep.mono (fun _ => Locs.retag_old) r3.rel, Rep.mono (fun _ => Locs.retag_old) r4.rel, Rep.mono (fun _ => Locs.retag_old) r5.rel, Rep.mono (fun _ => Locs.retag_old) r6.rel, Rep.mono (fun _ => Locs.retag_old) r7.rel, Rep.mono (fun _ => Locs.retag_old) r8.rel, Rep.mono (fun _ => Locs.retag_new hd) r9.rel, Rep.mono (fun _ => Locs.retag_old) r11.rel, Rep.mono (fun _ => Locs.retag_old) r12.rel, Rep.mono (fun _ => Locs.retag_old) r13.rel, Rep.mono (fun _ => Locs.retag_old) r14.rel, Rep.mono (fun _ => Locs.retag_old) r15.rel, Rep.mono (fun _ => Locs.retag_old) r16.rel, Rep.mono (fun _ => Locs.retag_old) r17.rel, Rep.mono (fun _ => Locs.retag_old) r18.rel, Rep.mono (fun _ => Locs.retag_old) r20.rel⟩,
    fun l h => h.elim (hF l) (r9.dom l)⟩
theorem Pt.qbe_tv.TgtState.close11 {H : Heap} {F : Locs} {x : _root_.qbe_tv.TgtState} {a : Addr} {G : Locs} {t : Loc → Nat} {c : Pt.qbe_tv.TgtState} (h0 : H.at _ a c)
    (r0 : H.rep (F.Part t 1) x.tvid c.tvid) (r1 : H.rep (F.Part t 2) x.ps c.ps) (r2 : H.rep (F.Part t 3) x.pt c.pt) (r3 : H.rep (F.Part t 4) x.pe c.pe) (r4 : H.rep (F.Part t 5) x.e_sp c.e_sp) (r5 : H.rep (F.Part t 6) x.e_tp c.e_tp) (r6 : H.rep (F.Part t 7) x.e_sh c.e_sh) (r7 : H.rep (F.Part t 8) x.e_th c.e_th) (r8 : H.rep (F.Part t 9) x.e_fs c.e_fs) (r9 : H.rep (F.Part t 10) x.cur_cf c.cur_cf) (r12 : H.rep (F.Part t 12) x.bm_s c.bm_s) (r13 : H.rep (F.Part t 13) x.bm_head c.bm_head) (r14 : H.rep (F.Part t 14) x.bm_next c.bm_next) (r15 : H.rep (F.Part t 15) x.pq_head c.pq_head) (r16 : H.rep (F.Part t 16) x.pq_next c.pq_next) (r17 : H.rep (F.Part t 17) x.trace c.trace) (r18 : H.rep (F.Part t 18) x.cur_steps c.cur_steps) (r20 : H.rep (F.Part t 19) x.pcs c.pcs) (r11 : H.rep G x.bm_t c.bm_t) (p10 : x.phi_facts = c.phi_facts) (p19 : x.cur_fin = c.cur_fin)
    (h1 : F a.loc) (ht : t a.loc = 0) (hd : G.Disj F) (hF : H.Has F) : H.rep (F.or G) x a :=
  ⟨⟨c, F.retag t 11, h0, .inl h1, (by unfold Locs.retag; rw [if_pos h1]; exact ht), p10, p19, Rep.mono (fun _ => Locs.retag_old) r0.rel, Rep.mono (fun _ => Locs.retag_old) r1.rel, Rep.mono (fun _ => Locs.retag_old) r2.rel, Rep.mono (fun _ => Locs.retag_old) r3.rel, Rep.mono (fun _ => Locs.retag_old) r4.rel, Rep.mono (fun _ => Locs.retag_old) r5.rel, Rep.mono (fun _ => Locs.retag_old) r6.rel, Rep.mono (fun _ => Locs.retag_old) r7.rel, Rep.mono (fun _ => Locs.retag_old) r8.rel, Rep.mono (fun _ => Locs.retag_old) r9.rel, Rep.mono (fun _ => Locs.retag_new hd) r11.rel, Rep.mono (fun _ => Locs.retag_old) r12.rel, Rep.mono (fun _ => Locs.retag_old) r13.rel, Rep.mono (fun _ => Locs.retag_old) r14.rel, Rep.mono (fun _ => Locs.retag_old) r15.rel, Rep.mono (fun _ => Locs.retag_old) r16.rel, Rep.mono (fun _ => Locs.retag_old) r17.rel, Rep.mono (fun _ => Locs.retag_old) r18.rel, Rep.mono (fun _ => Locs.retag_old) r20.rel⟩,
    fun l h => h.elim (hF l) (r11.dom l)⟩
theorem Pt.qbe_tv.TgtState.close12 {H : Heap} {F : Locs} {x : _root_.qbe_tv.TgtState} {a : Addr} {G : Locs} {t : Loc → Nat} {c : Pt.qbe_tv.TgtState} (h0 : H.at _ a c)
    (r0 : H.rep (F.Part t 1) x.tvid c.tvid) (r1 : H.rep (F.Part t 2) x.ps c.ps) (r2 : H.rep (F.Part t 3) x.pt c.pt) (r3 : H.rep (F.Part t 4) x.pe c.pe) (r4 : H.rep (F.Part t 5) x.e_sp c.e_sp) (r5 : H.rep (F.Part t 6) x.e_tp c.e_tp) (r6 : H.rep (F.Part t 7) x.e_sh c.e_sh) (r7 : H.rep (F.Part t 8) x.e_th c.e_th) (r8 : H.rep (F.Part t 9) x.e_fs c.e_fs) (r9 : H.rep (F.Part t 10) x.cur_cf c.cur_cf) (r11 : H.rep (F.Part t 11) x.bm_t c.bm_t) (r13 : H.rep (F.Part t 13) x.bm_head c.bm_head) (r14 : H.rep (F.Part t 14) x.bm_next c.bm_next) (r15 : H.rep (F.Part t 15) x.pq_head c.pq_head) (r16 : H.rep (F.Part t 16) x.pq_next c.pq_next) (r17 : H.rep (F.Part t 17) x.trace c.trace) (r18 : H.rep (F.Part t 18) x.cur_steps c.cur_steps) (r20 : H.rep (F.Part t 19) x.pcs c.pcs) (r12 : H.rep G x.bm_s c.bm_s) (p10 : x.phi_facts = c.phi_facts) (p19 : x.cur_fin = c.cur_fin)
    (h1 : F a.loc) (ht : t a.loc = 0) (hd : G.Disj F) (hF : H.Has F) : H.rep (F.or G) x a :=
  ⟨⟨c, F.retag t 12, h0, .inl h1, (by unfold Locs.retag; rw [if_pos h1]; exact ht), p10, p19, Rep.mono (fun _ => Locs.retag_old) r0.rel, Rep.mono (fun _ => Locs.retag_old) r1.rel, Rep.mono (fun _ => Locs.retag_old) r2.rel, Rep.mono (fun _ => Locs.retag_old) r3.rel, Rep.mono (fun _ => Locs.retag_old) r4.rel, Rep.mono (fun _ => Locs.retag_old) r5.rel, Rep.mono (fun _ => Locs.retag_old) r6.rel, Rep.mono (fun _ => Locs.retag_old) r7.rel, Rep.mono (fun _ => Locs.retag_old) r8.rel, Rep.mono (fun _ => Locs.retag_old) r9.rel, Rep.mono (fun _ => Locs.retag_old) r11.rel, Rep.mono (fun _ => Locs.retag_new hd) r12.rel, Rep.mono (fun _ => Locs.retag_old) r13.rel, Rep.mono (fun _ => Locs.retag_old) r14.rel, Rep.mono (fun _ => Locs.retag_old) r15.rel, Rep.mono (fun _ => Locs.retag_old) r16.rel, Rep.mono (fun _ => Locs.retag_old) r17.rel, Rep.mono (fun _ => Locs.retag_old) r18.rel, Rep.mono (fun _ => Locs.retag_old) r20.rel⟩,
    fun l h => h.elim (hF l) (r12.dom l)⟩
theorem Pt.qbe_tv.TgtState.close13 {H : Heap} {F : Locs} {x : _root_.qbe_tv.TgtState} {a : Addr} {G : Locs} {t : Loc → Nat} {c : Pt.qbe_tv.TgtState} (h0 : H.at _ a c)
    (r0 : H.rep (F.Part t 1) x.tvid c.tvid) (r1 : H.rep (F.Part t 2) x.ps c.ps) (r2 : H.rep (F.Part t 3) x.pt c.pt) (r3 : H.rep (F.Part t 4) x.pe c.pe) (r4 : H.rep (F.Part t 5) x.e_sp c.e_sp) (r5 : H.rep (F.Part t 6) x.e_tp c.e_tp) (r6 : H.rep (F.Part t 7) x.e_sh c.e_sh) (r7 : H.rep (F.Part t 8) x.e_th c.e_th) (r8 : H.rep (F.Part t 9) x.e_fs c.e_fs) (r9 : H.rep (F.Part t 10) x.cur_cf c.cur_cf) (r11 : H.rep (F.Part t 11) x.bm_t c.bm_t) (r12 : H.rep (F.Part t 12) x.bm_s c.bm_s) (r14 : H.rep (F.Part t 14) x.bm_next c.bm_next) (r15 : H.rep (F.Part t 15) x.pq_head c.pq_head) (r16 : H.rep (F.Part t 16) x.pq_next c.pq_next) (r17 : H.rep (F.Part t 17) x.trace c.trace) (r18 : H.rep (F.Part t 18) x.cur_steps c.cur_steps) (r20 : H.rep (F.Part t 19) x.pcs c.pcs) (r13 : H.rep G x.bm_head c.bm_head) (p10 : x.phi_facts = c.phi_facts) (p19 : x.cur_fin = c.cur_fin)
    (h1 : F a.loc) (ht : t a.loc = 0) (hd : G.Disj F) (hF : H.Has F) : H.rep (F.or G) x a :=
  ⟨⟨c, F.retag t 13, h0, .inl h1, (by unfold Locs.retag; rw [if_pos h1]; exact ht), p10, p19, Rep.mono (fun _ => Locs.retag_old) r0.rel, Rep.mono (fun _ => Locs.retag_old) r1.rel, Rep.mono (fun _ => Locs.retag_old) r2.rel, Rep.mono (fun _ => Locs.retag_old) r3.rel, Rep.mono (fun _ => Locs.retag_old) r4.rel, Rep.mono (fun _ => Locs.retag_old) r5.rel, Rep.mono (fun _ => Locs.retag_old) r6.rel, Rep.mono (fun _ => Locs.retag_old) r7.rel, Rep.mono (fun _ => Locs.retag_old) r8.rel, Rep.mono (fun _ => Locs.retag_old) r9.rel, Rep.mono (fun _ => Locs.retag_old) r11.rel, Rep.mono (fun _ => Locs.retag_old) r12.rel, Rep.mono (fun _ => Locs.retag_new hd) r13.rel, Rep.mono (fun _ => Locs.retag_old) r14.rel, Rep.mono (fun _ => Locs.retag_old) r15.rel, Rep.mono (fun _ => Locs.retag_old) r16.rel, Rep.mono (fun _ => Locs.retag_old) r17.rel, Rep.mono (fun _ => Locs.retag_old) r18.rel, Rep.mono (fun _ => Locs.retag_old) r20.rel⟩,
    fun l h => h.elim (hF l) (r13.dom l)⟩
theorem Pt.qbe_tv.TgtState.close14 {H : Heap} {F : Locs} {x : _root_.qbe_tv.TgtState} {a : Addr} {G : Locs} {t : Loc → Nat} {c : Pt.qbe_tv.TgtState} (h0 : H.at _ a c)
    (r0 : H.rep (F.Part t 1) x.tvid c.tvid) (r1 : H.rep (F.Part t 2) x.ps c.ps) (r2 : H.rep (F.Part t 3) x.pt c.pt) (r3 : H.rep (F.Part t 4) x.pe c.pe) (r4 : H.rep (F.Part t 5) x.e_sp c.e_sp) (r5 : H.rep (F.Part t 6) x.e_tp c.e_tp) (r6 : H.rep (F.Part t 7) x.e_sh c.e_sh) (r7 : H.rep (F.Part t 8) x.e_th c.e_th) (r8 : H.rep (F.Part t 9) x.e_fs c.e_fs) (r9 : H.rep (F.Part t 10) x.cur_cf c.cur_cf) (r11 : H.rep (F.Part t 11) x.bm_t c.bm_t) (r12 : H.rep (F.Part t 12) x.bm_s c.bm_s) (r13 : H.rep (F.Part t 13) x.bm_head c.bm_head) (r15 : H.rep (F.Part t 15) x.pq_head c.pq_head) (r16 : H.rep (F.Part t 16) x.pq_next c.pq_next) (r17 : H.rep (F.Part t 17) x.trace c.trace) (r18 : H.rep (F.Part t 18) x.cur_steps c.cur_steps) (r20 : H.rep (F.Part t 19) x.pcs c.pcs) (r14 : H.rep G x.bm_next c.bm_next) (p10 : x.phi_facts = c.phi_facts) (p19 : x.cur_fin = c.cur_fin)
    (h1 : F a.loc) (ht : t a.loc = 0) (hd : G.Disj F) (hF : H.Has F) : H.rep (F.or G) x a :=
  ⟨⟨c, F.retag t 14, h0, .inl h1, (by unfold Locs.retag; rw [if_pos h1]; exact ht), p10, p19, Rep.mono (fun _ => Locs.retag_old) r0.rel, Rep.mono (fun _ => Locs.retag_old) r1.rel, Rep.mono (fun _ => Locs.retag_old) r2.rel, Rep.mono (fun _ => Locs.retag_old) r3.rel, Rep.mono (fun _ => Locs.retag_old) r4.rel, Rep.mono (fun _ => Locs.retag_old) r5.rel, Rep.mono (fun _ => Locs.retag_old) r6.rel, Rep.mono (fun _ => Locs.retag_old) r7.rel, Rep.mono (fun _ => Locs.retag_old) r8.rel, Rep.mono (fun _ => Locs.retag_old) r9.rel, Rep.mono (fun _ => Locs.retag_old) r11.rel, Rep.mono (fun _ => Locs.retag_old) r12.rel, Rep.mono (fun _ => Locs.retag_old) r13.rel, Rep.mono (fun _ => Locs.retag_new hd) r14.rel, Rep.mono (fun _ => Locs.retag_old) r15.rel, Rep.mono (fun _ => Locs.retag_old) r16.rel, Rep.mono (fun _ => Locs.retag_old) r17.rel, Rep.mono (fun _ => Locs.retag_old) r18.rel, Rep.mono (fun _ => Locs.retag_old) r20.rel⟩,
    fun l h => h.elim (hF l) (r14.dom l)⟩
theorem Pt.qbe_tv.TgtState.close15 {H : Heap} {F : Locs} {x : _root_.qbe_tv.TgtState} {a : Addr} {G : Locs} {t : Loc → Nat} {c : Pt.qbe_tv.TgtState} (h0 : H.at _ a c)
    (r0 : H.rep (F.Part t 1) x.tvid c.tvid) (r1 : H.rep (F.Part t 2) x.ps c.ps) (r2 : H.rep (F.Part t 3) x.pt c.pt) (r3 : H.rep (F.Part t 4) x.pe c.pe) (r4 : H.rep (F.Part t 5) x.e_sp c.e_sp) (r5 : H.rep (F.Part t 6) x.e_tp c.e_tp) (r6 : H.rep (F.Part t 7) x.e_sh c.e_sh) (r7 : H.rep (F.Part t 8) x.e_th c.e_th) (r8 : H.rep (F.Part t 9) x.e_fs c.e_fs) (r9 : H.rep (F.Part t 10) x.cur_cf c.cur_cf) (r11 : H.rep (F.Part t 11) x.bm_t c.bm_t) (r12 : H.rep (F.Part t 12) x.bm_s c.bm_s) (r13 : H.rep (F.Part t 13) x.bm_head c.bm_head) (r14 : H.rep (F.Part t 14) x.bm_next c.bm_next) (r16 : H.rep (F.Part t 16) x.pq_next c.pq_next) (r17 : H.rep (F.Part t 17) x.trace c.trace) (r18 : H.rep (F.Part t 18) x.cur_steps c.cur_steps) (r20 : H.rep (F.Part t 19) x.pcs c.pcs) (r15 : H.rep G x.pq_head c.pq_head) (p10 : x.phi_facts = c.phi_facts) (p19 : x.cur_fin = c.cur_fin)
    (h1 : F a.loc) (ht : t a.loc = 0) (hd : G.Disj F) (hF : H.Has F) : H.rep (F.or G) x a :=
  ⟨⟨c, F.retag t 15, h0, .inl h1, (by unfold Locs.retag; rw [if_pos h1]; exact ht), p10, p19, Rep.mono (fun _ => Locs.retag_old) r0.rel, Rep.mono (fun _ => Locs.retag_old) r1.rel, Rep.mono (fun _ => Locs.retag_old) r2.rel, Rep.mono (fun _ => Locs.retag_old) r3.rel, Rep.mono (fun _ => Locs.retag_old) r4.rel, Rep.mono (fun _ => Locs.retag_old) r5.rel, Rep.mono (fun _ => Locs.retag_old) r6.rel, Rep.mono (fun _ => Locs.retag_old) r7.rel, Rep.mono (fun _ => Locs.retag_old) r8.rel, Rep.mono (fun _ => Locs.retag_old) r9.rel, Rep.mono (fun _ => Locs.retag_old) r11.rel, Rep.mono (fun _ => Locs.retag_old) r12.rel, Rep.mono (fun _ => Locs.retag_old) r13.rel, Rep.mono (fun _ => Locs.retag_old) r14.rel, Rep.mono (fun _ => Locs.retag_new hd) r15.rel, Rep.mono (fun _ => Locs.retag_old) r16.rel, Rep.mono (fun _ => Locs.retag_old) r17.rel, Rep.mono (fun _ => Locs.retag_old) r18.rel, Rep.mono (fun _ => Locs.retag_old) r20.rel⟩,
    fun l h => h.elim (hF l) (r15.dom l)⟩
theorem Pt.qbe_tv.TgtState.close16 {H : Heap} {F : Locs} {x : _root_.qbe_tv.TgtState} {a : Addr} {G : Locs} {t : Loc → Nat} {c : Pt.qbe_tv.TgtState} (h0 : H.at _ a c)
    (r0 : H.rep (F.Part t 1) x.tvid c.tvid) (r1 : H.rep (F.Part t 2) x.ps c.ps) (r2 : H.rep (F.Part t 3) x.pt c.pt) (r3 : H.rep (F.Part t 4) x.pe c.pe) (r4 : H.rep (F.Part t 5) x.e_sp c.e_sp) (r5 : H.rep (F.Part t 6) x.e_tp c.e_tp) (r6 : H.rep (F.Part t 7) x.e_sh c.e_sh) (r7 : H.rep (F.Part t 8) x.e_th c.e_th) (r8 : H.rep (F.Part t 9) x.e_fs c.e_fs) (r9 : H.rep (F.Part t 10) x.cur_cf c.cur_cf) (r11 : H.rep (F.Part t 11) x.bm_t c.bm_t) (r12 : H.rep (F.Part t 12) x.bm_s c.bm_s) (r13 : H.rep (F.Part t 13) x.bm_head c.bm_head) (r14 : H.rep (F.Part t 14) x.bm_next c.bm_next) (r15 : H.rep (F.Part t 15) x.pq_head c.pq_head) (r17 : H.rep (F.Part t 17) x.trace c.trace) (r18 : H.rep (F.Part t 18) x.cur_steps c.cur_steps) (r20 : H.rep (F.Part t 19) x.pcs c.pcs) (r16 : H.rep G x.pq_next c.pq_next) (p10 : x.phi_facts = c.phi_facts) (p19 : x.cur_fin = c.cur_fin)
    (h1 : F a.loc) (ht : t a.loc = 0) (hd : G.Disj F) (hF : H.Has F) : H.rep (F.or G) x a :=
  ⟨⟨c, F.retag t 16, h0, .inl h1, (by unfold Locs.retag; rw [if_pos h1]; exact ht), p10, p19, Rep.mono (fun _ => Locs.retag_old) r0.rel, Rep.mono (fun _ => Locs.retag_old) r1.rel, Rep.mono (fun _ => Locs.retag_old) r2.rel, Rep.mono (fun _ => Locs.retag_old) r3.rel, Rep.mono (fun _ => Locs.retag_old) r4.rel, Rep.mono (fun _ => Locs.retag_old) r5.rel, Rep.mono (fun _ => Locs.retag_old) r6.rel, Rep.mono (fun _ => Locs.retag_old) r7.rel, Rep.mono (fun _ => Locs.retag_old) r8.rel, Rep.mono (fun _ => Locs.retag_old) r9.rel, Rep.mono (fun _ => Locs.retag_old) r11.rel, Rep.mono (fun _ => Locs.retag_old) r12.rel, Rep.mono (fun _ => Locs.retag_old) r13.rel, Rep.mono (fun _ => Locs.retag_old) r14.rel, Rep.mono (fun _ => Locs.retag_old) r15.rel, Rep.mono (fun _ => Locs.retag_new hd) r16.rel, Rep.mono (fun _ => Locs.retag_old) r17.rel, Rep.mono (fun _ => Locs.retag_old) r18.rel, Rep.mono (fun _ => Locs.retag_old) r20.rel⟩,
    fun l h => h.elim (hF l) (r16.dom l)⟩
theorem Pt.qbe_tv.TgtState.close17 {H : Heap} {F : Locs} {x : _root_.qbe_tv.TgtState} {a : Addr} {G : Locs} {t : Loc → Nat} {c : Pt.qbe_tv.TgtState} (h0 : H.at _ a c)
    (r0 : H.rep (F.Part t 1) x.tvid c.tvid) (r1 : H.rep (F.Part t 2) x.ps c.ps) (r2 : H.rep (F.Part t 3) x.pt c.pt) (r3 : H.rep (F.Part t 4) x.pe c.pe) (r4 : H.rep (F.Part t 5) x.e_sp c.e_sp) (r5 : H.rep (F.Part t 6) x.e_tp c.e_tp) (r6 : H.rep (F.Part t 7) x.e_sh c.e_sh) (r7 : H.rep (F.Part t 8) x.e_th c.e_th) (r8 : H.rep (F.Part t 9) x.e_fs c.e_fs) (r9 : H.rep (F.Part t 10) x.cur_cf c.cur_cf) (r11 : H.rep (F.Part t 11) x.bm_t c.bm_t) (r12 : H.rep (F.Part t 12) x.bm_s c.bm_s) (r13 : H.rep (F.Part t 13) x.bm_head c.bm_head) (r14 : H.rep (F.Part t 14) x.bm_next c.bm_next) (r15 : H.rep (F.Part t 15) x.pq_head c.pq_head) (r16 : H.rep (F.Part t 16) x.pq_next c.pq_next) (r18 : H.rep (F.Part t 18) x.cur_steps c.cur_steps) (r20 : H.rep (F.Part t 19) x.pcs c.pcs) (r17 : H.rep G x.trace c.trace) (p10 : x.phi_facts = c.phi_facts) (p19 : x.cur_fin = c.cur_fin)
    (h1 : F a.loc) (ht : t a.loc = 0) (hd : G.Disj F) (hF : H.Has F) : H.rep (F.or G) x a :=
  ⟨⟨c, F.retag t 17, h0, .inl h1, (by unfold Locs.retag; rw [if_pos h1]; exact ht), p10, p19, Rep.mono (fun _ => Locs.retag_old) r0.rel, Rep.mono (fun _ => Locs.retag_old) r1.rel, Rep.mono (fun _ => Locs.retag_old) r2.rel, Rep.mono (fun _ => Locs.retag_old) r3.rel, Rep.mono (fun _ => Locs.retag_old) r4.rel, Rep.mono (fun _ => Locs.retag_old) r5.rel, Rep.mono (fun _ => Locs.retag_old) r6.rel, Rep.mono (fun _ => Locs.retag_old) r7.rel, Rep.mono (fun _ => Locs.retag_old) r8.rel, Rep.mono (fun _ => Locs.retag_old) r9.rel, Rep.mono (fun _ => Locs.retag_old) r11.rel, Rep.mono (fun _ => Locs.retag_old) r12.rel, Rep.mono (fun _ => Locs.retag_old) r13.rel, Rep.mono (fun _ => Locs.retag_old) r14.rel, Rep.mono (fun _ => Locs.retag_old) r15.rel, Rep.mono (fun _ => Locs.retag_old) r16.rel, Rep.mono (fun _ => Locs.retag_new hd) r17.rel, Rep.mono (fun _ => Locs.retag_old) r18.rel, Rep.mono (fun _ => Locs.retag_old) r20.rel⟩,
    fun l h => h.elim (hF l) (r17.dom l)⟩
theorem Pt.qbe_tv.TgtState.close18 {H : Heap} {F : Locs} {x : _root_.qbe_tv.TgtState} {a : Addr} {G : Locs} {t : Loc → Nat} {c : Pt.qbe_tv.TgtState} (h0 : H.at _ a c)
    (r0 : H.rep (F.Part t 1) x.tvid c.tvid) (r1 : H.rep (F.Part t 2) x.ps c.ps) (r2 : H.rep (F.Part t 3) x.pt c.pt) (r3 : H.rep (F.Part t 4) x.pe c.pe) (r4 : H.rep (F.Part t 5) x.e_sp c.e_sp) (r5 : H.rep (F.Part t 6) x.e_tp c.e_tp) (r6 : H.rep (F.Part t 7) x.e_sh c.e_sh) (r7 : H.rep (F.Part t 8) x.e_th c.e_th) (r8 : H.rep (F.Part t 9) x.e_fs c.e_fs) (r9 : H.rep (F.Part t 10) x.cur_cf c.cur_cf) (r11 : H.rep (F.Part t 11) x.bm_t c.bm_t) (r12 : H.rep (F.Part t 12) x.bm_s c.bm_s) (r13 : H.rep (F.Part t 13) x.bm_head c.bm_head) (r14 : H.rep (F.Part t 14) x.bm_next c.bm_next) (r15 : H.rep (F.Part t 15) x.pq_head c.pq_head) (r16 : H.rep (F.Part t 16) x.pq_next c.pq_next) (r17 : H.rep (F.Part t 17) x.trace c.trace) (r20 : H.rep (F.Part t 19) x.pcs c.pcs) (r18 : H.rep G x.cur_steps c.cur_steps) (p10 : x.phi_facts = c.phi_facts) (p19 : x.cur_fin = c.cur_fin)
    (h1 : F a.loc) (ht : t a.loc = 0) (hd : G.Disj F) (hF : H.Has F) : H.rep (F.or G) x a :=
  ⟨⟨c, F.retag t 18, h0, .inl h1, (by unfold Locs.retag; rw [if_pos h1]; exact ht), p10, p19, Rep.mono (fun _ => Locs.retag_old) r0.rel, Rep.mono (fun _ => Locs.retag_old) r1.rel, Rep.mono (fun _ => Locs.retag_old) r2.rel, Rep.mono (fun _ => Locs.retag_old) r3.rel, Rep.mono (fun _ => Locs.retag_old) r4.rel, Rep.mono (fun _ => Locs.retag_old) r5.rel, Rep.mono (fun _ => Locs.retag_old) r6.rel, Rep.mono (fun _ => Locs.retag_old) r7.rel, Rep.mono (fun _ => Locs.retag_old) r8.rel, Rep.mono (fun _ => Locs.retag_old) r9.rel, Rep.mono (fun _ => Locs.retag_old) r11.rel, Rep.mono (fun _ => Locs.retag_old) r12.rel, Rep.mono (fun _ => Locs.retag_old) r13.rel, Rep.mono (fun _ => Locs.retag_old) r14.rel, Rep.mono (fun _ => Locs.retag_old) r15.rel, Rep.mono (fun _ => Locs.retag_old) r16.rel, Rep.mono (fun _ => Locs.retag_old) r17.rel, Rep.mono (fun _ => Locs.retag_new hd) r18.rel, Rep.mono (fun _ => Locs.retag_old) r20.rel⟩,
    fun l h => h.elim (hF l) (r18.dom l)⟩
theorem Pt.qbe_tv.TgtState.close19 {H : Heap} {F : Locs} {x : _root_.qbe_tv.TgtState} {a : Addr} {G : Locs} {t : Loc → Nat} {c : Pt.qbe_tv.TgtState} (h0 : H.at _ a c)
    (r0 : H.rep (F.Part t 1) x.tvid c.tvid) (r1 : H.rep (F.Part t 2) x.ps c.ps) (r2 : H.rep (F.Part t 3) x.pt c.pt) (r3 : H.rep (F.Part t 4) x.pe c.pe) (r4 : H.rep (F.Part t 5) x.e_sp c.e_sp) (r5 : H.rep (F.Part t 6) x.e_tp c.e_tp) (r6 : H.rep (F.Part t 7) x.e_sh c.e_sh) (r7 : H.rep (F.Part t 8) x.e_th c.e_th) (r8 : H.rep (F.Part t 9) x.e_fs c.e_fs) (r9 : H.rep (F.Part t 10) x.cur_cf c.cur_cf) (r11 : H.rep (F.Part t 11) x.bm_t c.bm_t) (r12 : H.rep (F.Part t 12) x.bm_s c.bm_s) (r13 : H.rep (F.Part t 13) x.bm_head c.bm_head) (r14 : H.rep (F.Part t 14) x.bm_next c.bm_next) (r15 : H.rep (F.Part t 15) x.pq_head c.pq_head) (r16 : H.rep (F.Part t 16) x.pq_next c.pq_next) (r17 : H.rep (F.Part t 17) x.trace c.trace) (r18 : H.rep (F.Part t 18) x.cur_steps c.cur_steps) (r20 : H.rep G x.pcs c.pcs) (p10 : x.phi_facts = c.phi_facts) (p19 : x.cur_fin = c.cur_fin)
    (h1 : F a.loc) (ht : t a.loc = 0) (hd : G.Disj F) (hF : H.Has F) : H.rep (F.or G) x a :=
  ⟨⟨c, F.retag t 19, h0, .inl h1, (by unfold Locs.retag; rw [if_pos h1]; exact ht), p10, p19, Rep.mono (fun _ => Locs.retag_old) r0.rel, Rep.mono (fun _ => Locs.retag_old) r1.rel, Rep.mono (fun _ => Locs.retag_old) r2.rel, Rep.mono (fun _ => Locs.retag_old) r3.rel, Rep.mono (fun _ => Locs.retag_old) r4.rel, Rep.mono (fun _ => Locs.retag_old) r5.rel, Rep.mono (fun _ => Locs.retag_old) r6.rel, Rep.mono (fun _ => Locs.retag_old) r7.rel, Rep.mono (fun _ => Locs.retag_old) r8.rel, Rep.mono (fun _ => Locs.retag_old) r9.rel, Rep.mono (fun _ => Locs.retag_old) r11.rel, Rep.mono (fun _ => Locs.retag_old) r12.rel, Rep.mono (fun _ => Locs.retag_old) r13.rel, Rep.mono (fun _ => Locs.retag_old) r14.rel, Rep.mono (fun _ => Locs.retag_old) r15.rel, Rep.mono (fun _ => Locs.retag_old) r16.rel, Rep.mono (fun _ => Locs.retag_old) r17.rel, Rep.mono (fun _ => Locs.retag_old) r18.rel, Rep.mono (fun _ => Locs.retag_new hd) r20.rel⟩,
    fun l h => h.elim (hF l) (r20.dom l)⟩
open Classical in
theorem Pt.qbe_tv.TgtState.closeNew {H : Heap} {x : _root_.qbe_tv.TgtState} {a : Addr} {G0 G1 G2 G3 G4 G5 G6 G7 G8 G9 G11 G12 G13 G14 G15 G16 G17 G18 G20 : Locs} {c : Pt.qbe_tv.TgtState} (h0 : H.at _ a c)
    (r0 : H.rep G0 x.tvid c.tvid) (r1 : H.rep G1 x.ps c.ps) (r2 : H.rep G2 x.pt c.pt) (r3 : H.rep G3 x.pe c.pe) (r4 : H.rep G4 x.e_sp c.e_sp) (r5 : H.rep G5 x.e_tp c.e_tp) (r6 : H.rep G6 x.e_sh c.e_sh) (r7 : H.rep G7 x.e_th c.e_th) (r8 : H.rep G8 x.e_fs c.e_fs) (r9 : H.rep G9 x.cur_cf c.cur_cf) (r11 : H.rep G11 x.bm_t c.bm_t) (r12 : H.rep G12 x.bm_s c.bm_s) (r13 : H.rep G13 x.bm_head c.bm_head) (r14 : H.rep G14 x.bm_next c.bm_next) (r15 : H.rep G15 x.pq_head c.pq_head) (r16 : H.rep G16 x.pq_next c.pq_next) (r17 : H.rep G17 x.trace c.trace) (r18 : H.rep G18 x.cur_steps c.cur_steps) (r20 : H.rep G20 x.pcs c.pcs) (p10 : x.phi_facts = c.phi_facts) (p19 : x.cur_fin = c.cur_fin)
    (e0 : (Locs.one a).Disj G0) (e1 : (Locs.one a).Disj G1) (e2 : (Locs.one a).Disj G2) (e3 : (Locs.one a).Disj G3) (e4 : (Locs.one a).Disj G4) (e5 : (Locs.one a).Disj G5) (e6 : (Locs.one a).Disj G6) (e7 : (Locs.one a).Disj G7) (e8 : (Locs.one a).Disj G8) (e9 : (Locs.one a).Disj G9) (e11 : (Locs.one a).Disj G11) (e12 : (Locs.one a).Disj G12) (e13 : (Locs.one a).Disj G13) (e14 : (Locs.one a).Disj G14) (e15 : (Locs.one a).Disj G15) (e16 : (Locs.one a).Disj G16) (e17 : (Locs.one a).Disj G17) (e18 : (Locs.one a).Disj G18) (e20 : (Locs.one a).Disj G20) (d0_1 : G0.Disj G1) (d0_2 : G0.Disj G2) (d0_3 : G0.Disj G3) (d0_4 : G0.Disj G4) (d0_5 : G0.Disj G5) (d0_6 : G0.Disj G6) (d0_7 : G0.Disj G7) (d0_8 : G0.Disj G8) (d0_9 : G0.Disj G9) (d0_11 : G0.Disj G11) (d0_12 : G0.Disj G12) (d0_13 : G0.Disj G13) (d0_14 : G0.Disj G14) (d0_15 : G0.Disj G15) (d0_16 : G0.Disj G16) (d0_17 : G0.Disj G17) (d0_18 : G0.Disj G18) (d0_20 : G0.Disj G20) (d1_2 : G1.Disj G2) (d1_3 : G1.Disj G3) (d1_4 : G1.Disj G4) (d1_5 : G1.Disj G5) (d1_6 : G1.Disj G6) (d1_7 : G1.Disj G7) (d1_8 : G1.Disj G8) (d1_9 : G1.Disj G9) (d1_11 : G1.Disj G11) (d1_12 : G1.Disj G12) (d1_13 : G1.Disj G13) (d1_14 : G1.Disj G14) (d1_15 : G1.Disj G15) (d1_16 : G1.Disj G16) (d1_17 : G1.Disj G17) (d1_18 : G1.Disj G18) (d1_20 : G1.Disj G20) (d2_3 : G2.Disj G3) (d2_4 : G2.Disj G4) (d2_5 : G2.Disj G5) (d2_6 : G2.Disj G6) (d2_7 : G2.Disj G7) (d2_8 : G2.Disj G8) (d2_9 : G2.Disj G9) (d2_11 : G2.Disj G11) (d2_12 : G2.Disj G12) (d2_13 : G2.Disj G13) (d2_14 : G2.Disj G14) (d2_15 : G2.Disj G15) (d2_16 : G2.Disj G16) (d2_17 : G2.Disj G17) (d2_18 : G2.Disj G18) (d2_20 : G2.Disj G20) (d3_4 : G3.Disj G4) (d3_5 : G3.Disj G5) (d3_6 : G3.Disj G6) (d3_7 : G3.Disj G7) (d3_8 : G3.Disj G8) (d3_9 : G3.Disj G9) (d3_11 : G3.Disj G11) (d3_12 : G3.Disj G12) (d3_13 : G3.Disj G13) (d3_14 : G3.Disj G14) (d3_15 : G3.Disj G15) (d3_16 : G3.Disj G16) (d3_17 : G3.Disj G17) (d3_18 : G3.Disj G18) (d3_20 : G3.Disj G20) (d4_5 : G4.Disj G5) (d4_6 : G4.Disj G6) (d4_7 : G4.Disj G7) (d4_8 : G4.Disj G8) (d4_9 : G4.Disj G9) (d4_11 : G4.Disj G11) (d4_12 : G4.Disj G12) (d4_13 : G4.Disj G13) (d4_14 : G4.Disj G14) (d4_15 : G4.Disj G15) (d4_16 : G4.Disj G16) (d4_17 : G4.Disj G17) (d4_18 : G4.Disj G18) (d4_20 : G4.Disj G20) (d5_6 : G5.Disj G6) (d5_7 : G5.Disj G7) (d5_8 : G5.Disj G8) (d5_9 : G5.Disj G9) (d5_11 : G5.Disj G11) (d5_12 : G5.Disj G12) (d5_13 : G5.Disj G13) (d5_14 : G5.Disj G14) (d5_15 : G5.Disj G15) (d5_16 : G5.Disj G16) (d5_17 : G5.Disj G17) (d5_18 : G5.Disj G18) (d5_20 : G5.Disj G20) (d6_7 : G6.Disj G7) (d6_8 : G6.Disj G8) (d6_9 : G6.Disj G9) (d6_11 : G6.Disj G11) (d6_12 : G6.Disj G12) (d6_13 : G6.Disj G13) (d6_14 : G6.Disj G14) (d6_15 : G6.Disj G15) (d6_16 : G6.Disj G16) (d6_17 : G6.Disj G17) (d6_18 : G6.Disj G18) (d6_20 : G6.Disj G20) (d7_8 : G7.Disj G8) (d7_9 : G7.Disj G9) (d7_11 : G7.Disj G11) (d7_12 : G7.Disj G12) (d7_13 : G7.Disj G13) (d7_14 : G7.Disj G14) (d7_15 : G7.Disj G15) (d7_16 : G7.Disj G16) (d7_17 : G7.Disj G17) (d7_18 : G7.Disj G18) (d7_20 : G7.Disj G20) (d8_9 : G8.Disj G9) (d8_11 : G8.Disj G11) (d8_12 : G8.Disj G12) (d8_13 : G8.Disj G13) (d8_14 : G8.Disj G14) (d8_15 : G8.Disj G15) (d8_16 : G8.Disj G16) (d8_17 : G8.Disj G17) (d8_18 : G8.Disj G18) (d8_20 : G8.Disj G20) (d9_11 : G9.Disj G11) (d9_12 : G9.Disj G12) (d9_13 : G9.Disj G13) (d9_14 : G9.Disj G14) (d9_15 : G9.Disj G15) (d9_16 : G9.Disj G16) (d9_17 : G9.Disj G17) (d9_18 : G9.Disj G18) (d9_20 : G9.Disj G20) (d11_12 : G11.Disj G12) (d11_13 : G11.Disj G13) (d11_14 : G11.Disj G14) (d11_15 : G11.Disj G15) (d11_16 : G11.Disj G16) (d11_17 : G11.Disj G17) (d11_18 : G11.Disj G18) (d11_20 : G11.Disj G20) (d12_13 : G12.Disj G13) (d12_14 : G12.Disj G14) (d12_15 : G12.Disj G15) (d12_16 : G12.Disj G16) (d12_17 : G12.Disj G17) (d12_18 : G12.Disj G18) (d12_20 : G12.Disj G20) (d13_14 : G13.Disj G14) (d13_15 : G13.Disj G15) (d13_16 : G13.Disj G16) (d13_17 : G13.Disj G17) (d13_18 : G13.Disj G18) (d13_20 : G13.Disj G20) (d14_15 : G14.Disj G15) (d14_16 : G14.Disj G16) (d14_17 : G14.Disj G17) (d14_18 : G14.Disj G18) (d14_20 : G14.Disj G20) (d15_16 : G15.Disj G16) (d15_17 : G15.Disj G17) (d15_18 : G15.Disj G18) (d15_20 : G15.Disj G20) (d16_17 : G16.Disj G17) (d16_18 : G16.Disj G18) (d16_20 : G16.Disj G20) (d17_18 : G17.Disj G18) (d17_20 : G17.Disj G20) (d18_20 : G18.Disj G20) : H.rep ((Locs.one a).or (G0.or (G1.or (G2.or (G3.or (G4.or (G5.or (G6.or (G7.or (G8.or (G9.or (G11.or (G12.or (G13.or (G14.or (G15.or (G16.or (G17.or (G18.or G20))))))))))))))))))) x a :=
  ⟨⟨c, fun l => if l = a.loc then 0 else if G0 l then 1 else if G1 l then 2 else if G2 l then 3 else if G3 l then 4 else if G4 l then 5 else if G5 l then 6 else if G6 l then 7 else if G7 l then 8 else if G8 l then 9 else if G9 l then 10 else if G11 l then 11 else if G12 l then 12 else if G13 l then 13 else if G14 l then 14 else if G15 l then 15 else if G16 l then 16 else if G17 l then 17 else if G18 l then 18 else if G20 l then 19 else 0, h0, .inl rfl, if_pos rfl, p10, p19, Rep.mono (fun l h => ⟨.inr (.inl h), (if_neg (fun e => e0 l e h)).trans <| if_pos h⟩) r0.rel, Rep.mono (fun l h => ⟨.inr (.inr (.inl h)), (if_neg (fun e => e1 l e h)).trans <| (if_neg (fun g => d0_1 l g h)).trans <| if_pos h⟩) r1.rel, Rep.mono (fun l h => ⟨.inr (.inr (.inr (.inl h))), (if_neg (fun e => e2 l e h)).trans <| (if_neg (fun g => d0_2 l g h)).trans <| (if_neg (fun g => d1_2 l g h)).trans <| if_pos h⟩) r2.rel, Rep.mono (fun l h => ⟨.inr (.inr (.inr (.inr (.inl h)))), (if_neg (fun e => e3 l e h)).trans <| (if_neg (fun g => d0_3 l g h)).trans <| (if_neg (fun g => d1_3 l g h)).trans <| (if_neg (fun g => d2_3 l g h)).trans <| if_pos h⟩) r3.rel, Rep.mono (fun l h => ⟨.inr (.inr (.inr (.inr (.inr (.inl h))))), (if_neg (fun e => e4 l e h)).trans <| (if_neg (fun g => d0_4 l g h)).trans <| (if_neg (fun g => d1_4 l g h)).trans <| (if_neg (fun g => d2_4 l g h)).trans <| (if_neg (fun g => d3_4 l g h)).trans <| if_pos h⟩) r4.rel, Rep.mono (fun l h => ⟨.inr (.inr (.inr (.inr (.inr (.inr (.inl h)))))), (if_neg (fun e => e5 l e h)).trans <| (if_neg (fun g => d0_5 l g h)).trans <| (if_neg (fun g => d1_5 l g h)).trans <| (if_neg (fun g => d2_5 l g h)).trans <| (if_neg (fun g => d3_5 l g h)).trans <| (if_neg (fun g => d4_5 l g h)).trans <| if_pos h⟩) r5.rel, Rep.mono (fun l h => ⟨.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inl h))))))), (if_neg (fun e => e6 l e h)).trans <| (if_neg (fun g => d0_6 l g h)).trans <| (if_neg (fun g => d1_6 l g h)).trans <| (if_neg (fun g => d2_6 l g h)).trans <| (if_neg (fun g => d3_6 l g h)).trans <| (if_neg (fun g => d4_6 l g h)).trans <| (if_neg (fun g => d5_6 l g h)).trans <| if_pos h⟩) r6.rel, Rep.mono (fun l h => ⟨.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inl h)))))))), (if_neg (fun e => e7 l e h)).trans <| (if_neg (fun g => d0_7 l g h)).trans <| (if_neg (fun g => d1_7 l g h)).trans <| (if_neg (fun g => d2_7 l g h)).trans <| (if_neg (fun g => d3_7 l g h)).trans <| (if_neg (fun g => d4_7 l g h)).trans <| (if_neg (fun g => d5_7 l g h)).trans <| (if_neg (fun g => d6_7 l g h)).trans <| if_pos h⟩) r7.rel, Rep.mono (fun l h => ⟨.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inl h))))))))), (if_neg (fun e => e8 l e h)).trans <| (if_neg (fun g => d0_8 l g h)).trans <| (if_neg (fun g => d1_8 l g h)).trans <| (if_neg (fun g => d2_8 l g h)).trans <| (if_neg (fun g => d3_8 l g h)).trans <| (if_neg (fun g => d4_8 l g h)).trans <| (if_neg (fun g => d5_8 l g h)).trans <| (if_neg (fun g => d6_8 l g h)).trans <| (if_neg (fun g => d7_8 l g h)).trans <| if_pos h⟩) r8.rel, Rep.mono (fun l h => ⟨.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inl h)))))))))), (if_neg (fun e => e9 l e h)).trans <| (if_neg (fun g => d0_9 l g h)).trans <| (if_neg (fun g => d1_9 l g h)).trans <| (if_neg (fun g => d2_9 l g h)).trans <| (if_neg (fun g => d3_9 l g h)).trans <| (if_neg (fun g => d4_9 l g h)).trans <| (if_neg (fun g => d5_9 l g h)).trans <| (if_neg (fun g => d6_9 l g h)).trans <| (if_neg (fun g => d7_9 l g h)).trans <| (if_neg (fun g => d8_9 l g h)).trans <| if_pos h⟩) r9.rel, Rep.mono (fun l h => ⟨.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inl h))))))))))), (if_neg (fun e => e11 l e h)).trans <| (if_neg (fun g => d0_11 l g h)).trans <| (if_neg (fun g => d1_11 l g h)).trans <| (if_neg (fun g => d2_11 l g h)).trans <| (if_neg (fun g => d3_11 l g h)).trans <| (if_neg (fun g => d4_11 l g h)).trans <| (if_neg (fun g => d5_11 l g h)).trans <| (if_neg (fun g => d6_11 l g h)).trans <| (if_neg (fun g => d7_11 l g h)).trans <| (if_neg (fun g => d8_11 l g h)).trans <| (if_neg (fun g => d9_11 l g h)).trans <| if_pos h⟩) r11.rel, Rep.mono (fun l h => ⟨.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inl h)))))))))))), (if_neg (fun e => e12 l e h)).trans <| (if_neg (fun g => d0_12 l g h)).trans <| (if_neg (fun g => d1_12 l g h)).trans <| (if_neg (fun g => d2_12 l g h)).trans <| (if_neg (fun g => d3_12 l g h)).trans <| (if_neg (fun g => d4_12 l g h)).trans <| (if_neg (fun g => d5_12 l g h)).trans <| (if_neg (fun g => d6_12 l g h)).trans <| (if_neg (fun g => d7_12 l g h)).trans <| (if_neg (fun g => d8_12 l g h)).trans <| (if_neg (fun g => d9_12 l g h)).trans <| (if_neg (fun g => d11_12 l g h)).trans <| if_pos h⟩) r12.rel, Rep.mono (fun l h => ⟨.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inl h))))))))))))), (if_neg (fun e => e13 l e h)).trans <| (if_neg (fun g => d0_13 l g h)).trans <| (if_neg (fun g => d1_13 l g h)).trans <| (if_neg (fun g => d2_13 l g h)).trans <| (if_neg (fun g => d3_13 l g h)).trans <| (if_neg (fun g => d4_13 l g h)).trans <| (if_neg (fun g => d5_13 l g h)).trans <| (if_neg (fun g => d6_13 l g h)).trans <| (if_neg (fun g => d7_13 l g h)).trans <| (if_neg (fun g => d8_13 l g h)).trans <| (if_neg (fun g => d9_13 l g h)).trans <| (if_neg (fun g => d11_13 l g h)).trans <| (if_neg (fun g => d12_13 l g h)).trans <| if_pos h⟩) r13.rel, Rep.mono (fun l h => ⟨.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inl h)))))))))))))), (if_neg (fun e => e14 l e h)).trans <| (if_neg (fun g => d0_14 l g h)).trans <| (if_neg (fun g => d1_14 l g h)).trans <| (if_neg (fun g => d2_14 l g h)).trans <| (if_neg (fun g => d3_14 l g h)).trans <| (if_neg (fun g => d4_14 l g h)).trans <| (if_neg (fun g => d5_14 l g h)).trans <| (if_neg (fun g => d6_14 l g h)).trans <| (if_neg (fun g => d7_14 l g h)).trans <| (if_neg (fun g => d8_14 l g h)).trans <| (if_neg (fun g => d9_14 l g h)).trans <| (if_neg (fun g => d11_14 l g h)).trans <| (if_neg (fun g => d12_14 l g h)).trans <| (if_neg (fun g => d13_14 l g h)).trans <| if_pos h⟩) r14.rel, Rep.mono (fun l h => ⟨.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inl h))))))))))))))), (if_neg (fun e => e15 l e h)).trans <| (if_neg (fun g => d0_15 l g h)).trans <| (if_neg (fun g => d1_15 l g h)).trans <| (if_neg (fun g => d2_15 l g h)).trans <| (if_neg (fun g => d3_15 l g h)).trans <| (if_neg (fun g => d4_15 l g h)).trans <| (if_neg (fun g => d5_15 l g h)).trans <| (if_neg (fun g => d6_15 l g h)).trans <| (if_neg (fun g => d7_15 l g h)).trans <| (if_neg (fun g => d8_15 l g h)).trans <| (if_neg (fun g => d9_15 l g h)).trans <| (if_neg (fun g => d11_15 l g h)).trans <| (if_neg (fun g => d12_15 l g h)).trans <| (if_neg (fun g => d13_15 l g h)).trans <| (if_neg (fun g => d14_15 l g h)).trans <| if_pos h⟩) r15.rel, Rep.mono (fun l h => ⟨.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inl h)))))))))))))))), (if_neg (fun e => e16 l e h)).trans <| (if_neg (fun g => d0_16 l g h)).trans <| (if_neg (fun g => d1_16 l g h)).trans <| (if_neg (fun g => d2_16 l g h)).trans <| (if_neg (fun g => d3_16 l g h)).trans <| (if_neg (fun g => d4_16 l g h)).trans <| (if_neg (fun g => d5_16 l g h)).trans <| (if_neg (fun g => d6_16 l g h)).trans <| (if_neg (fun g => d7_16 l g h)).trans <| (if_neg (fun g => d8_16 l g h)).trans <| (if_neg (fun g => d9_16 l g h)).trans <| (if_neg (fun g => d11_16 l g h)).trans <| (if_neg (fun g => d12_16 l g h)).trans <| (if_neg (fun g => d13_16 l g h)).trans <| (if_neg (fun g => d14_16 l g h)).trans <| (if_neg (fun g => d15_16 l g h)).trans <| if_pos h⟩) r16.rel, Rep.mono (fun l h => ⟨.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inl h))))))))))))))))), (if_neg (fun e => e17 l e h)).trans <| (if_neg (fun g => d0_17 l g h)).trans <| (if_neg (fun g => d1_17 l g h)).trans <| (if_neg (fun g => d2_17 l g h)).trans <| (if_neg (fun g => d3_17 l g h)).trans <| (if_neg (fun g => d4_17 l g h)).trans <| (if_neg (fun g => d5_17 l g h)).trans <| (if_neg (fun g => d6_17 l g h)).trans <| (if_neg (fun g => d7_17 l g h)).trans <| (if_neg (fun g => d8_17 l g h)).trans <| (if_neg (fun g => d9_17 l g h)).trans <| (if_neg (fun g => d11_17 l g h)).trans <| (if_neg (fun g => d12_17 l g h)).trans <| (if_neg (fun g => d13_17 l g h)).trans <| (if_neg (fun g => d14_17 l g h)).trans <| (if_neg (fun g => d15_17 l g h)).trans <| (if_neg (fun g => d16_17 l g h)).trans <| if_pos h⟩) r17.rel, Rep.mono (fun l h => ⟨.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inl h)))))))))))))))))), (if_neg (fun e => e18 l e h)).trans <| (if_neg (fun g => d0_18 l g h)).trans <| (if_neg (fun g => d1_18 l g h)).trans <| (if_neg (fun g => d2_18 l g h)).trans <| (if_neg (fun g => d3_18 l g h)).trans <| (if_neg (fun g => d4_18 l g h)).trans <| (if_neg (fun g => d5_18 l g h)).trans <| (if_neg (fun g => d6_18 l g h)).trans <| (if_neg (fun g => d7_18 l g h)).trans <| (if_neg (fun g => d8_18 l g h)).trans <| (if_neg (fun g => d9_18 l g h)).trans <| (if_neg (fun g => d11_18 l g h)).trans <| (if_neg (fun g => d12_18 l g h)).trans <| (if_neg (fun g => d13_18 l g h)).trans <| (if_neg (fun g => d14_18 l g h)).trans <| (if_neg (fun g => d15_18 l g h)).trans <| (if_neg (fun g => d16_18 l g h)).trans <| (if_neg (fun g => d17_18 l g h)).trans <| if_pos h⟩) r18.rel, Rep.mono (fun l h => ⟨.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr (.inr h)))))))))))))))))), (if_neg (fun e => e20 l e h)).trans <| (if_neg (fun g => d0_20 l g h)).trans <| (if_neg (fun g => d1_20 l g h)).trans <| (if_neg (fun g => d2_20 l g h)).trans <| (if_neg (fun g => d3_20 l g h)).trans <| (if_neg (fun g => d4_20 l g h)).trans <| (if_neg (fun g => d5_20 l g h)).trans <| (if_neg (fun g => d6_20 l g h)).trans <| (if_neg (fun g => d7_20 l g h)).trans <| (if_neg (fun g => d8_20 l g h)).trans <| (if_neg (fun g => d9_20 l g h)).trans <| (if_neg (fun g => d11_20 l g h)).trans <| (if_neg (fun g => d12_20 l g h)).trans <| (if_neg (fun g => d13_20 l g h)).trans <| (if_neg (fun g => d14_20 l g h)).trans <| (if_neg (fun g => d15_20 l g h)).trans <| (if_neg (fun g => d16_20 l g h)).trans <| (if_neg (fun g => d17_20 l g h)).trans <| (if_neg (fun g => d18_20 l g h)).trans <| if_pos h⟩) r20.rel⟩,
    fun l h => by
      rcases h with h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h
      · cases h; unfold Heap.at at h0; rw [h0]; exact Option.some_ne_none _
      · exact r0.dom l h
      · exact r1.dom l h
      · exact r2.dom l h
      · exact r3.dom l h
      · exact r4.dom l h
      · exact r5.dom l h
      · exact r6.dom l h
      · exact r7.dom l h
      · exact r8.dom l h
      · exact r9.dom l h
      · exact r11.dom l h
      · exact r12.dom l h
      · exact r13.dom l h
      · exact r14.dom l h
      · exact r15.dom l h
      · exact r16.dom l h
      · exact r17.dom l h
      · exact r18.dom l h
      · exact r20.dom l h⟩
macro_rules | `(tactic| pobj_open $h) => `(tactic| replace $h := Pt.qbe_tv.TgtState.open $h)
elab "pclose_qbe_tv_TgtState" : tactic =>
  solveObjClose
    ``_root_.qbe_tv.TgtState.mk
    #[(false, 1, `tvid, `tvid), (false, 2, `ps, `ps), (false, 3, `pt, `pt), (false, 4, `pe, `pe),
      (false, 5, `e_sp, `e_sp), (false, 6, `e_tp, `e_tp), (false, 7, `e_sh, `e_sh), (false, 8, `e_th, `e_th),
      (false, 9, `e_fs, `e_fs), (false, 10, `cur_cf, `cur_cf), (true, 0, `phi_facts, `phi_facts),
      (false, 11, `bm_t, `bm_t), (false, 12, `bm_s, `bm_s), (false, 13, `bm_head, `bm_head), (false, 14, `bm_next, `bm_next),
      (false, 15, `pq_head, `pq_head), (false, 16, `pq_next, `pq_next), (false, 17, `trace, `trace),
      (false, 18, `cur_steps, `cur_steps), (true, 1, `cur_fin, `cur_fin), (false, 19, `pcs, `pcs)]
    ``Pt.qbe_tv.TgtState.close
    #[(1, ``Pt.qbe_tv.TgtState.close1), (2, ``Pt.qbe_tv.TgtState.close2),
      (3, ``Pt.qbe_tv.TgtState.close3), (4, ``Pt.qbe_tv.TgtState.close4),
      (5, ``Pt.qbe_tv.TgtState.close5), (6, ``Pt.qbe_tv.TgtState.close6),
      (7, ``Pt.qbe_tv.TgtState.close7), (8, ``Pt.qbe_tv.TgtState.close8),
      (9, ``Pt.qbe_tv.TgtState.close9), (10, ``Pt.qbe_tv.TgtState.close10),
      (11, ``Pt.qbe_tv.TgtState.close11), (12, ``Pt.qbe_tv.TgtState.close12),
      (13, ``Pt.qbe_tv.TgtState.close13), (14, ``Pt.qbe_tv.TgtState.close14),
      (15, ``Pt.qbe_tv.TgtState.close15), (16, ``Pt.qbe_tv.TgtState.close16),
      (17, ``Pt.qbe_tv.TgtState.close17), (18, ``Pt.qbe_tv.TgtState.close18),
      (19, ``Pt.qbe_tv.TgtState.close19)]
    ``Pt.qbe_tv.TgtState.closeNew

end FastPclose

instance : Rep _root_.qbe_tv.Cert Pt.qbe_tv.Cert where
  rel H F x y := match x, y with
    | .mk x0 x1 x2 x3 x4 x5 x6 x7 x8, .mk y0 y1 y2 y3 y4 y5 y6 y7 y8 => Rep.rel H F x0 y0 ∧ Rep.rel H F x1 y1 ∧ Rep.rel H F x2 y2 ∧ Rep.rel H F x3 y3 ∧ Rep.rel H F x4 y4 ∧ Rep.rel H F x5 y5 ∧ Rep.rel H F x6 y6 ∧ Rep.rel H F x7 y7 ∧ Rep.rel H F x8 y8
  mono h := by
    rename_i x y; cases x <;> cases y
    all_goals first
      | exact fun ⟨h0, h1, h2, h3, h4, h5, h6, h7, h8⟩ => ⟨Rep.mono h h0, Rep.mono h h1, Rep.mono h h2, Rep.mono h h3, Rep.mono h h4, Rep.mono h h5, Rep.mono h h6, Rep.mono h h7, Rep.mono h h8⟩
  frame h := by
    rename_i x y; cases x <;> cases y
    all_goals first
      | exact fun ⟨h0, h1, h2, h3, h4, h5, h6, h7, h8⟩ => ⟨Rep.frame h h0, Rep.frame h h1, Rep.frame h h2, Rep.frame h h3, Rep.frame h h4, Rep.frame h h5, Rep.frame h h6, Rep.frame h h7, Rep.frame h h8⟩
theorem Pt.qbe_tv.Cert.mk.inv {H : Heap} {F : Locs} {x0 : _root_.qbe_tv.ValGraph} {y0 : _} {x1 : (Pion.Array Aeneas.Std.I32)} {y1 : _} {x2 : (Pion.Array Aeneas.Std.I32)} {y2 : _} {x3 : (Pion.Array Bool)} {y3 : _} {x4 : (Pion.Array Bool)} {y4 : _} {x5 : (Pion.Array _root_.qbe_tv.Fact)} {y5 : _} {x6 : (Pion.Array _root_.qbe_tv.PairCert)} {y6 : _} {x7 : (Pion.Array Aeneas.Std.I32)} {y7 : _} {x8 : (Pion.Array Aeneas.Std.I32)} {y8 : _} (h : H.rep F (_root_.qbe_tv.Cert.mk x0 x1 x2 x3 x4 x5 x6 x7 x8) (Pt.qbe_tv.Cert.mk y0 y1 y2 y3 y4 y5 y6 y7 y8)) : H.rep F x0 y0 ∧ H.rep F x1 y1 ∧ H.rep F x2 y2 ∧ H.rep F x3 y3 ∧ H.rep F x4 y4 ∧ H.rep F x5 y5 ∧ H.rep F x6 y6 ∧ H.rep F x7 y7 ∧ H.rep F x8 y8 := by
  have ⟨h0, h1, h2, h3, h4, h5, h6, h7, h8⟩ := h.rel
  exact ⟨⟨h0, h.dom⟩, ⟨h1, h.dom⟩, ⟨h2, h.dom⟩, ⟨h3, h.dom⟩, ⟨h4, h.dom⟩, ⟨h5, h.dom⟩, ⟨h6, h.dom⟩, ⟨h7, h.dom⟩, ⟨h8, h.dom⟩⟩
theorem Pt.qbe_tv.Cert.mk.make {H : Heap} {F0 F1 F2 F3 F4 F5 F6 F7 F8 : Locs} {x0 : _root_.qbe_tv.ValGraph} {y0 : _} {x1 : (Pion.Array Aeneas.Std.I32)} {y1 : _} {x2 : (Pion.Array Aeneas.Std.I32)} {y2 : _} {x3 : (Pion.Array Bool)} {y3 : _} {x4 : (Pion.Array Bool)} {y4 : _} {x5 : (Pion.Array _root_.qbe_tv.Fact)} {y5 : _} {x6 : (Pion.Array _root_.qbe_tv.PairCert)} {y6 : _} {x7 : (Pion.Array Aeneas.Std.I32)} {y7 : _} {x8 : (Pion.Array Aeneas.Std.I32)} {y8 : _} (h0 : H.rep F0 x0 y0) (h1 : H.rep F1 x1 y1) (h2 : H.rep F2 x2 y2) (h3 : H.rep F3 x3 y3) (h4 : H.rep F4 x4 y4) (h5 : H.rep F5 x5 y5) (h6 : H.rep F6 x6 y6) (h7 : H.rep F7 x7 y7) (h8 : H.rep F8 x8 y8) : H.rep ((((((((F0.or F1).or F2).or F3).or F4).or F5).or F6).or F7).or F8) (_root_.qbe_tv.Cert.mk x0 x1 x2 x3 x4 x5 x6 x7 x8) (Pt.qbe_tv.Cert.mk y0 y1 y2 y3 y4 y5 y6 y7 y8) := by
  refine ⟨⟨Rep.mono (fun l h => by (try simp only [Locs.or]); tauto) h0.rel, Rep.mono (fun l h => by (try simp only [Locs.or]); tauto) h1.rel, Rep.mono (fun l h => by (try simp only [Locs.or]); tauto) h2.rel, Rep.mono (fun l h => by (try simp only [Locs.or]); tauto) h3.rel, Rep.mono (fun l h => by (try simp only [Locs.or]); tauto) h4.rel, Rep.mono (fun l h => by (try simp only [Locs.or]); tauto) h5.rel, Rep.mono (fun l h => by (try simp only [Locs.or]); tauto) h6.rel, Rep.mono (fun l h => by (try simp only [Locs.or]); tauto) h7.rel, Rep.mono (fun l h => by (try simp only [Locs.or]); tauto) h8.rel⟩, ?_⟩
  exact by
    intro l h; (try simp only [Locs.or] at h)
    repeat' first | exact h0.dom l h | exact h1.dom l h | exact h2.dom l h | exact h3.dom l h | exact h4.dom l h | exact h5.dom l h | exact h6.dom l h | exact h7.dom l h | exact h8.dom l h | rcases h with h | h
macro "pclose_qbe_tv_Cert_mk" : tactic => `(tactic| exact Pt.qbe_tv.Cert.mk.make (by prep) (by prep) (by prep) (by prep) (by prep) (by prep) (by prep) (by prep) (by prep))
theorem Pt.qbe_tv.Cert.vg.rep {H : Heap} {F : Locs} {x : _root_.qbe_tv.Cert} {y : Pt.qbe_tv.Cert} (h : H.rep F x y) : H.rep F x.vg y.vg := (by cases x; cases y; exact (Pt.qbe_tv.Cert.mk.inv h).1)
theorem Pt.qbe_tv.Cert.svid.rep {H : Heap} {F : Locs} {x : _root_.qbe_tv.Cert} {y : Pt.qbe_tv.Cert} (h : H.rep F x y) : H.rep F x.svid y.svid := (by cases x; cases y; exact (Pt.qbe_tv.Cert.mk.inv h).2.1)
theorem Pt.qbe_tv.Cert.tvid.rep {H : Heap} {F : Locs} {x : _root_.qbe_tv.Cert} {y : Pt.qbe_tv.Cert} (h : H.rep F x y) : H.rep F x.tvid y.tvid := (by cases x; cases y; exact (Pt.qbe_tv.Cert.mk.inv h).2.2.1)
theorem Pt.qbe_tv.Cert.savail.rep {H : Heap} {F : Locs} {x : _root_.qbe_tv.Cert} {y : Pt.qbe_tv.Cert} (h : H.rep F x y) : H.rep F x.savail y.savail := (by cases x; cases y; exact (Pt.qbe_tv.Cert.mk.inv h).2.2.2.1)
theorem Pt.qbe_tv.Cert.tavail.rep {H : Heap} {F : Locs} {x : _root_.qbe_tv.Cert} {y : Pt.qbe_tv.Cert} (h : H.rep F x y) : H.rep F x.tavail y.tavail := (by cases x; cases y; exact (Pt.qbe_tv.Cert.mk.inv h).2.2.2.2.1)
theorem Pt.qbe_tv.Cert.facts.rep {H : Heap} {F : Locs} {x : _root_.qbe_tv.Cert} {y : Pt.qbe_tv.Cert} (h : H.rep F x y) : H.rep F x.facts y.facts := (by cases x; cases y; exact (Pt.qbe_tv.Cert.mk.inv h).2.2.2.2.2.1)
theorem Pt.qbe_tv.Cert.pairs.rep {H : Heap} {F : Locs} {x : _root_.qbe_tv.Cert} {y : Pt.qbe_tv.Cert} (h : H.rep F x y) : H.rep F x.pairs y.pairs := (by cases x; cases y; exact (Pt.qbe_tv.Cert.mk.inv h).2.2.2.2.2.2.1)
theorem Pt.qbe_tv.Cert.bm_t.rep {H : Heap} {F : Locs} {x : _root_.qbe_tv.Cert} {y : Pt.qbe_tv.Cert} (h : H.rep F x y) : H.rep F x.bm_t y.bm_t := (by cases x; cases y; exact (Pt.qbe_tv.Cert.mk.inv h).2.2.2.2.2.2.2.1)
theorem Pt.qbe_tv.Cert.bm_s.rep {H : Heap} {F : Locs} {x : _root_.qbe_tv.Cert} {y : Pt.qbe_tv.Cert} (h : H.rep F x y) : H.rep F x.bm_s y.bm_s := (by cases x; cases y; exact (Pt.qbe_tv.Cert.mk.inv h).2.2.2.2.2.2.2.2)

instance : Rep _root_.qbe_tv.CertResult Pt.qbe_tv.CertResult where
  rel H F x y := match x, y with
    | .CertOk x0, .CertOk y0 => Rep.rel H F x0 y0
    | .CertFail x0, .CertFail y0 => x0 = y0
    | _, _ => False
  mono h := by
    rename_i x y; cases x <;> cases y
    all_goals first
      | exact fun h0 => Rep.mono h h0
      | exact fun h0 => h0
      | exact fun h => h.elim
  frame h := by
    rename_i x y; cases x <;> cases y
    all_goals first
      | exact fun h0 => Rep.frame h h0
      | exact fun h0 => h0
      | exact fun h => h.elim
theorem Pt.qbe_tv.CertResult.CertOk.inv {H : Heap} {F : Locs} {x0 : _root_.qbe_tv.Cert} {y0 : _} (h : H.rep F (_root_.qbe_tv.CertResult.CertOk x0) (Pt.qbe_tv.CertResult.CertOk y0)) : H.rep F x0 y0 := by
  have h0 := h.rel
  exact ⟨h0, h.dom⟩
theorem Pt.qbe_tv.CertResult.CertOk.make {H : Heap} {F0 : Locs} {x0 : _root_.qbe_tv.Cert} {y0 : _} (h0 : H.rep F0 x0 y0) : H.rep F0 (_root_.qbe_tv.CertResult.CertOk x0) (Pt.qbe_tv.CertResult.CertOk y0) := by
  refine ⟨Rep.mono (fun l h => by (try simp only [Locs.or]); tauto) h0.rel, ?_⟩
  exact by
    intro l h; (try simp only [Locs.or] at h)
    exact h0.dom l h
macro "pclose_qbe_tv_CertResult_CertOk" : tactic => `(tactic| exact Pt.qbe_tv.CertResult.CertOk.make (by prep))
theorem Pt.qbe_tv.CertResult.CertFail.inv {H : Heap} {F : Locs} {x0 : _root_.qbe_tv.TvFail} {y0 : _} (h : H.rep F (_root_.qbe_tv.CertResult.CertFail x0) (Pt.qbe_tv.CertResult.CertFail y0)) : x0 = y0 := by
  have h0 := h.rel
  exact h0
theorem Pt.qbe_tv.CertResult.CertFail.make {H : Heap}  {x0 : _root_.qbe_tv.TvFail} {y0 : _} (h0 : x0 = y0) : H.rep .none (_root_.qbe_tv.CertResult.CertFail x0) (Pt.qbe_tv.CertResult.CertFail y0) := by
  refine ⟨h0, ?_⟩
  exact fun _ h => h.elim
macro "pclose_qbe_tv_CertResult_CertFail" : tactic => `(tactic| exact Pt.qbe_tv.CertResult.CertFail.make (by peq))

/-! `eval_bin_const` divides only where `is_safe_div_const` allows it. -/
namespace PionProofs.QbeTvP
theorem divOk_of_safe {c : qbe_tv.Cls} {op : qbe_tv.BinOp} {a b : U64} {x y : I64} {t : Bool}
    (hs : qbe_tv.is_safe_div_const c op (some a) b = .ok t) (ht : t = true) (hop : signedDivOp op = true)
    (hx : qbe_tv.as_signed c a = .ok x) (hy : qbe_tv.as_signed c b = .ok y) : DivOk x y := by
  subst ht
  rw [is_safe_div_const_spec] at hs
  have hs : safeDiv c op a.bv b.bv := of_decide_eq_true (ok_inj' hs)
  rw [as_signed_spec] at hx hy
  rw [← ok_inj' hx, ← ok_inj' hy]
  refine ⟨asS_ne_zero c _ hs.1, fun h => asS_no_ovf c _ _ (hs.2 hop) ⟨?_, ?_⟩⟩
  · rw [show asS c a.bv = _ from h.1]; decide
  · rw [show asS c b.bv = _ from h.2]; decide
theorem udivOk_of_safe {c : qbe_tv.Cls} {op : qbe_tv.BinOp} {a b : U64} {t : Bool}
    (hs : qbe_tv.is_safe_div_const c op (some a) b = .ok t) (ht : t = true) : b.bv ≠ 0 := by
  subst ht
  rw [is_safe_div_const_spec] at hs
  have hs : safeDiv c op a.bv b.bv := of_decide_eq_true (ok_inj' hs)
  intro h
  exact hs.1 (by rw [h]; cases c <;> rfl)
end PionProofs.QbeTvP
macro_rules | `(tactic| pdiv) => `(tactic| exact PionProofs.QbeTvP.divOk_of_safe (by assumption) (by assumption) rfl (by assumption) (by assumption))
macro_rules | `(tactic| pdiv) => `(tactic| exact PionProofs.QbeTvP.udivOk_of_safe (by assumption) (by assumption))
