import PionLean.Refine
import Models.BorrowCertCore
import Px.BorrowCertCore
/-! `compiler/src/core/borrow_cert_core.pion` refines its model. -/
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 1000000

instance : Plain Pt.borrow_cert_core.BorrowCertKind := {}
instance : Plain Pt.borrow_cert_core.BorrowCertRoot := {}
instance : Plain Pt.borrow_cert_core.BorrowCertCoverage := {}
instance : Plain Pt.borrow_cert_core.BorrowCertEscape := {}
instance : Plain Pt.borrow_cert_core.BorrowCertEffect := {}
instance : Plain Pt.borrow_cert_core.BorrowCertReject := {}
instance : Plain Pt.borrow_cert_core.BorrowCertVerdict := {}
deriving instance ReflBEq, LawfulBEq for Pt.borrow_cert_core.BorrowCertKind
deriving instance ReflBEq, LawfulBEq for Pt.borrow_cert_core.BorrowCertRoot
deriving instance ReflBEq, LawfulBEq for Pt.borrow_cert_core.BorrowCertCoverage
deriving instance ReflBEq, LawfulBEq for Pt.borrow_cert_core.BorrowCertEscape
deriving instance ReflBEq, LawfulBEq for Pt.borrow_cert_core.BorrowCertEffect
deriving instance ReflBEq, LawfulBEq for Pt.borrow_cert_core.BorrowCertReject
deriving instance ReflBEq, LawfulBEq for Pt.borrow_cert_core.BorrowCertVerdict

instance : Rep _root_.borrow_cert_core.BorrowCertStep Pt.borrow_cert_core.BorrowCertStep where
  rel H F x y := match x, y with
    | .mk x0 x1 x2 x3 x4 x5 x6, .mk y0 y1 y2 y3 y4 y5 y6 => x0 = y0 ∧ x1 = y1 ∧ x2 = y2 ∧ x3 = y3 ∧ x4 = y4 ∧ x5 = y5 ∧ Rep.rel H F x6 y6
  mono h := by
    rename_i x y; cases x <;> cases y
    all_goals first
      | exact fun ⟨h0, h1, h2, h3, h4, h5, h6⟩ => ⟨h0, h1, h2, h3, h4, h5, Rep.mono h h6⟩
  frame h := by
    rename_i x y; cases x <;> cases y
    all_goals first
      | exact fun ⟨h0, h1, h2, h3, h4, h5, h6⟩ => ⟨h0, h1, h2, h3, h4, h5, Rep.frame h h6⟩
theorem Pt.borrow_cert_core.BorrowCertStep.mk.inv {H : Heap} {F : Locs} {x0 : Aeneas.Std.I32} {y0 : _} {x1 : _root_.borrow_cert_core.BorrowCertCoverage} {y1 : _} {x2 : Bool} {y2 : _} {x3 : Bool} {y3 : _} {x4 : Bool} {y4 : _} {x5 : _root_.borrow_cert_core.BorrowCertEscape} {y5 : _} {x6 : (Pion.Array _root_.borrow_cert_core.BorrowCertEffect)} {y6 : _} (h : H.rep F (_root_.borrow_cert_core.BorrowCertStep.mk x0 x1 x2 x3 x4 x5 x6) (Pt.borrow_cert_core.BorrowCertStep.mk y0 y1 y2 y3 y4 y5 y6)) : x0 = y0 ∧ x1 = y1 ∧ x2 = y2 ∧ x3 = y3 ∧ x4 = y4 ∧ x5 = y5 ∧ H.rep F x6 y6 := by
  have ⟨h0, h1, h2, h3, h4, h5, h6⟩ := h.rel
  exact ⟨h0, h1, h2, h3, h4, h5, ⟨h6, h.dom⟩⟩
theorem Pt.borrow_cert_core.BorrowCertStep.mk.make {H : Heap} {F6 : Locs} {x0 : Aeneas.Std.I32} {y0 : _} {x1 : _root_.borrow_cert_core.BorrowCertCoverage} {y1 : _} {x2 : Bool} {y2 : _} {x3 : Bool} {y3 : _} {x4 : Bool} {y4 : _} {x5 : _root_.borrow_cert_core.BorrowCertEscape} {y5 : _} {x6 : (Pion.Array _root_.borrow_cert_core.BorrowCertEffect)} {y6 : _} (h0 : x0 = y0) (h1 : x1 = y1) (h2 : x2 = y2) (h3 : x3 = y3) (h4 : x4 = y4) (h5 : x5 = y5) (h6 : H.rep F6 x6 y6) : H.rep F6 (_root_.borrow_cert_core.BorrowCertStep.mk x0 x1 x2 x3 x4 x5 x6) (Pt.borrow_cert_core.BorrowCertStep.mk y0 y1 y2 y3 y4 y5 y6) := by
  refine ⟨⟨h0, h1, h2, h3, h4, h5, Rep.mono (fun l h => by (try simp only [Locs.or]); tauto) h6.rel⟩, ?_⟩
  exact by
    intro l h; (try simp only [Locs.or] at h)
    exact h6.dom l h
macro "pclose_borrow_cert_core_BorrowCertStep_mk" : tactic => `(tactic| exact Pt.borrow_cert_core.BorrowCertStep.mk.make (by peq) (by peq) (by peq) (by peq) (by peq) (by peq) (by prep))
theorem Pt.borrow_cert_core.BorrowCertStep.point.same {H : Heap} {F : Locs} {x : _root_.borrow_cert_core.BorrowCertStep} {y : Pt.borrow_cert_core.BorrowCertStep} (h : H.rep F x y) : x.point = y.point := (by cases x; cases y; exact (Pt.borrow_cert_core.BorrowCertStep.mk.inv h).1)
theorem Pt.borrow_cert_core.BorrowCertStep.coverage.same {H : Heap} {F : Locs} {x : _root_.borrow_cert_core.BorrowCertStep} {y : Pt.borrow_cert_core.BorrowCertStep} (h : H.rep F x y) : x.coverage = y.coverage := (by cases x; cases y; exact (Pt.borrow_cert_core.BorrowCertStep.mk.inv h).2.1)
theorem Pt.borrow_cert_core.BorrowCertStep.borrow_rebind.same {H : Heap} {F : Locs} {x : _root_.borrow_cert_core.BorrowCertStep} {y : Pt.borrow_cert_core.BorrowCertStep} (h : H.rep F x y) : x.borrow_rebind = y.borrow_rebind := (by cases x; cases y; exact (Pt.borrow_cert_core.BorrowCertStep.mk.inv h).2.2.1)
theorem Pt.borrow_cert_core.BorrowCertStep.borrow_mut_use.same {H : Heap} {F : Locs} {x : _root_.borrow_cert_core.BorrowCertStep} {y : Pt.borrow_cert_core.BorrowCertStep} (h : H.rep F x y) : x.borrow_mut_use = y.borrow_mut_use := (by cases x; cases y; exact (Pt.borrow_cert_core.BorrowCertStep.mk.inv h).2.2.2.1)
theorem Pt.borrow_cert_core.BorrowCertStep.root_early_drop.same {H : Heap} {F : Locs} {x : _root_.borrow_cert_core.BorrowCertStep} {y : Pt.borrow_cert_core.BorrowCertStep} (h : H.rep F x y) : x.root_early_drop = y.root_early_drop := (by cases x; cases y; exact (Pt.borrow_cert_core.BorrowCertStep.mk.inv h).2.2.2.2.1)
theorem Pt.borrow_cert_core.BorrowCertStep.escape.same {H : Heap} {F : Locs} {x : _root_.borrow_cert_core.BorrowCertStep} {y : Pt.borrow_cert_core.BorrowCertStep} (h : H.rep F x y) : x.escape = y.escape := (by cases x; cases y; exact (Pt.borrow_cert_core.BorrowCertStep.mk.inv h).2.2.2.2.2.1)
theorem Pt.borrow_cert_core.BorrowCertStep.effects.rep {H : Heap} {F : Locs} {x : _root_.borrow_cert_core.BorrowCertStep} {y : Pt.borrow_cert_core.BorrowCertStep} (h : H.rep F x y) : H.rep F x.effects y.effects := (by cases x; cases y; exact (Pt.borrow_cert_core.BorrowCertStep.mk.inv h).2.2.2.2.2.2)

instance : Rep _root_.borrow_cert_core.BorrowCertQuery Pt.borrow_cert_core.BorrowCertQuery where
  rel H F x y := match x, y with
    | .mk x0 x1 x2 x3 x4 x5 x6 x7 x8 x9 x10 x11 x12 x13 x14 x15 x16 x17, .mk y0 y1 y2 y3 y4 y5 y6 y7 y8 y9 y10 y11 y12 y13 y14 y15 y16 y17 => x0 = y0 ∧ x1 = y1 ∧ x2 = y2 ∧ x3 = y3 ∧ x4 = y4 ∧ x5 = y5 ∧ x6 = y6 ∧ x7 = y7 ∧ x8 = y8 ∧ Rep.rel H F x9 y9 ∧ x10 = y10 ∧ Rep.rel H F x11 y11 ∧ x12 = y12 ∧ x13 = y13 ∧ x14 = y14 ∧ x15 = y15 ∧ x16 = y16 ∧ Rep.rel H F x17 y17
  mono h := by
    rename_i x y; cases x <;> cases y
    all_goals first
      | exact fun ⟨h0, h1, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14, h15, h16, h17⟩ => ⟨h0, h1, h2, h3, h4, h5, h6, h7, h8, Rep.mono h h9, h10, Rep.mono h h11, h12, h13, h14, h15, h16, Rep.mono h h17⟩
  frame h := by
    rename_i x y; cases x <;> cases y
    all_goals first
      | exact fun ⟨h0, h1, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14, h15, h16, h17⟩ => ⟨h0, h1, h2, h3, h4, h5, h6, h7, h8, Rep.frame h h9, h10, Rep.frame h h11, h12, h13, h14, h15, h16, Rep.frame h h17⟩
theorem Pt.borrow_cert_core.BorrowCertQuery.mk.inv {H : Heap} {F : Locs} {x0 : Aeneas.Std.I32} {y0 : _} {x1 : Bool} {y1 : _} {x2 : Aeneas.Std.I32} {y2 : _} {x3 : Aeneas.Std.I32} {y3 : _} {x4 : Aeneas.Std.I32} {y4 : _} {x5 : Aeneas.Std.I32} {y5 : _} {x6 : Aeneas.Std.I32} {y6 : _} {x7 : _root_.borrow_cert_core.BorrowCertKind} {y7 : _} {x8 : _root_.borrow_cert_core.BorrowCertRoot} {y8 : _} {x9 : (Pion.Array Aeneas.Std.I32)} {y9 : _} {x10 : Bool} {y10 : _} {x11 : (Pion.Array Aeneas.Std.I32)} {y11 : _} {x12 : Bool} {y12 : _} {x13 : Aeneas.Std.I32} {y13 : _} {x14 : Aeneas.Std.I32} {y14 : _} {x15 : Aeneas.Std.I32} {y15 : _} {x16 : Aeneas.Std.I32} {y16 : _} {x17 : (Pion.Array _root_.borrow_cert_core.BorrowCertStep)} {y17 : _} (h : H.rep F (_root_.borrow_cert_core.BorrowCertQuery.mk x0 x1 x2 x3 x4 x5 x6 x7 x8 x9 x10 x11 x12 x13 x14 x15 x16 x17) (Pt.borrow_cert_core.BorrowCertQuery.mk y0 y1 y2 y3 y4 y5 y6 y7 y8 y9 y10 y11 y12 y13 y14 y15 y16 y17)) : x0 = y0 ∧ x1 = y1 ∧ x2 = y2 ∧ x3 = y3 ∧ x4 = y4 ∧ x5 = y5 ∧ x6 = y6 ∧ x7 = y7 ∧ x8 = y8 ∧ H.rep F x9 y9 ∧ x10 = y10 ∧ H.rep F x11 y11 ∧ x12 = y12 ∧ x13 = y13 ∧ x14 = y14 ∧ x15 = y15 ∧ x16 = y16 ∧ H.rep F x17 y17 := by
  have ⟨h0, h1, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14, h15, h16, h17⟩ := h.rel
  exact ⟨h0, h1, h2, h3, h4, h5, h6, h7, h8, ⟨h9, h.dom⟩, h10, ⟨h11, h.dom⟩, h12, h13, h14, h15, h16, ⟨h17, h.dom⟩⟩
theorem Pt.borrow_cert_core.BorrowCertQuery.mk.make {H : Heap} {F9 F11 F17 : Locs} {x0 : Aeneas.Std.I32} {y0 : _} {x1 : Bool} {y1 : _} {x2 : Aeneas.Std.I32} {y2 : _} {x3 : Aeneas.Std.I32} {y3 : _} {x4 : Aeneas.Std.I32} {y4 : _} {x5 : Aeneas.Std.I32} {y5 : _} {x6 : Aeneas.Std.I32} {y6 : _} {x7 : _root_.borrow_cert_core.BorrowCertKind} {y7 : _} {x8 : _root_.borrow_cert_core.BorrowCertRoot} {y8 : _} {x9 : (Pion.Array Aeneas.Std.I32)} {y9 : _} {x10 : Bool} {y10 : _} {x11 : (Pion.Array Aeneas.Std.I32)} {y11 : _} {x12 : Bool} {y12 : _} {x13 : Aeneas.Std.I32} {y13 : _} {x14 : Aeneas.Std.I32} {y14 : _} {x15 : Aeneas.Std.I32} {y15 : _} {x16 : Aeneas.Std.I32} {y16 : _} {x17 : (Pion.Array _root_.borrow_cert_core.BorrowCertStep)} {y17 : _} (h0 : x0 = y0) (h1 : x1 = y1) (h2 : x2 = y2) (h3 : x3 = y3) (h4 : x4 = y4) (h5 : x5 = y5) (h6 : x6 = y6) (h7 : x7 = y7) (h8 : x8 = y8) (h9 : H.rep F9 x9 y9) (h10 : x10 = y10) (h11 : H.rep F11 x11 y11) (h12 : x12 = y12) (h13 : x13 = y13) (h14 : x14 = y14) (h15 : x15 = y15) (h16 : x16 = y16) (h17 : H.rep F17 x17 y17) : H.rep ((F9.or F11).or F17) (_root_.borrow_cert_core.BorrowCertQuery.mk x0 x1 x2 x3 x4 x5 x6 x7 x8 x9 x10 x11 x12 x13 x14 x15 x16 x17) (Pt.borrow_cert_core.BorrowCertQuery.mk y0 y1 y2 y3 y4 y5 y6 y7 y8 y9 y10 y11 y12 y13 y14 y15 y16 y17) := by
  refine ⟨⟨h0, h1, h2, h3, h4, h5, h6, h7, h8, Rep.mono (fun l h => by (try simp only [Locs.or]); tauto) h9.rel, h10, Rep.mono (fun l h => by (try simp only [Locs.or]); tauto) h11.rel, h12, h13, h14, h15, h16, Rep.mono (fun l h => by (try simp only [Locs.or]); tauto) h17.rel⟩, ?_⟩
  exact by
    intro l h; (try simp only [Locs.or] at h)
    repeat' first | exact h9.dom l h | exact h11.dom l h | exact h17.dom l h | rcases h with h | h
macro "pclose_borrow_cert_core_BorrowCertQuery_mk" : tactic => `(tactic| exact Pt.borrow_cert_core.BorrowCertQuery.mk.make (by peq) (by peq) (by peq) (by peq) (by peq) (by peq) (by peq) (by peq) (by peq) (by prep) (by peq) (by prep) (by peq) (by peq) (by peq) (by peq) (by peq) (by prep))
theorem Pt.borrow_cert_core.BorrowCertQuery.stmts_len.same {H : Heap} {F : Locs} {x : _root_.borrow_cert_core.BorrowCertQuery} {y : Pt.borrow_cert_core.BorrowCertQuery} (h : H.rep F x y) : x.stmts_len = y.stmts_len := (by cases x; cases y; exact (Pt.borrow_cert_core.BorrowCertQuery.mk.inv h).1)
theorem Pt.borrow_cert_core.BorrowCertQuery.has_tail.same {H : Heap} {F : Locs} {x : _root_.borrow_cert_core.BorrowCertQuery} {y : Pt.borrow_cert_core.BorrowCertQuery} (h : H.rep F x y) : x.has_tail = y.has_tail := (by cases x; cases y; exact (Pt.borrow_cert_core.BorrowCertQuery.mk.inv h).2.1)
theorem Pt.borrow_cert_core.BorrowCertQuery.limit_excl.same {H : Heap} {F : Locs} {x : _root_.borrow_cert_core.BorrowCertQuery} {y : Pt.borrow_cert_core.BorrowCertQuery} (h : H.rep F x y) : x.limit_excl = y.limit_excl := (by cases x; cases y; exact (Pt.borrow_cert_core.BorrowCertQuery.mk.inv h).2.2.1)
theorem Pt.borrow_cert_core.BorrowCertQuery.borrow_idx.same {H : Heap} {F : Locs} {x : _root_.borrow_cert_core.BorrowCertQuery} {y : Pt.borrow_cert_core.BorrowCertQuery} (h : H.rep F x y) : x.borrow_idx = y.borrow_idx := (by cases x; cases y; exact (Pt.borrow_cert_core.BorrowCertQuery.mk.inv h).2.2.2.1)
theorem Pt.borrow_cert_core.BorrowCertQuery.start_idx.same {H : Heap} {F : Locs} {x : _root_.borrow_cert_core.BorrowCertQuery} {y : Pt.borrow_cert_core.BorrowCertQuery} (h : H.rep F x y) : x.start_idx = y.start_idx := (by cases x; cases y; exact (Pt.borrow_cert_core.BorrowCertQuery.mk.inv h).2.2.2.2.1)
theorem Pt.borrow_cert_core.BorrowCertQuery.end_excl.same {H : Heap} {F : Locs} {x : _root_.borrow_cert_core.BorrowCertQuery} {y : Pt.borrow_cert_core.BorrowCertQuery} (h : H.rep F x y) : x.end_excl = y.end_excl := (by cases x; cases y; exact (Pt.borrow_cert_core.BorrowCertQuery.mk.inv h).2.2.2.2.2.1)
theorem Pt.borrow_cert_core.BorrowCertQuery.actual_last_use.same {H : Heap} {F : Locs} {x : _root_.borrow_cert_core.BorrowCertQuery} {y : Pt.borrow_cert_core.BorrowCertQuery} (h : H.rep F x y) : x.actual_last_use = y.actual_last_use := (by cases x; cases y; exact (Pt.borrow_cert_core.BorrowCertQuery.mk.inv h).2.2.2.2.2.2.1)
theorem Pt.borrow_cert_core.BorrowCertQuery.kind.same {H : Heap} {F : Locs} {x : _root_.borrow_cert_core.BorrowCertQuery} {y : Pt.borrow_cert_core.BorrowCertQuery} (h : H.rep F x y) : x.kind = y.kind := (by cases x; cases y; exact (Pt.borrow_cert_core.BorrowCertQuery.mk.inv h).2.2.2.2.2.2.2.1)
theorem Pt.borrow_cert_core.BorrowCertQuery.root.same {H : Heap} {F : Locs} {x : _root_.borrow_cert_core.BorrowCertQuery} {y : Pt.borrow_cert_core.BorrowCertQuery} (h : H.rep F x y) : x.root = y.root := (by cases x; cases y; exact (Pt.borrow_cert_core.BorrowCertQuery.mk.inv h).2.2.2.2.2.2.2.2.1)
theorem Pt.borrow_cert_core.BorrowCertQuery.watched_fields.rep {H : Heap} {F : Locs} {x : _root_.borrow_cert_core.BorrowCertQuery} {y : Pt.borrow_cert_core.BorrowCertQuery} (h : H.rep F x y) : H.rep F x.watched_fields y.watched_fields := (by cases x; cases y; exact (Pt.borrow_cert_core.BorrowCertQuery.mk.inv h).2.2.2.2.2.2.2.2.2.1)
theorem Pt.borrow_cert_core.BorrowCertQuery.watched_fields_overflow.same {H : Heap} {F : Locs} {x : _root_.borrow_cert_core.BorrowCertQuery} {y : Pt.borrow_cert_core.BorrowCertQuery} (h : H.rep F x y) : x.watched_fields_overflow = y.watched_fields_overflow := (by cases x; cases y; exact (Pt.borrow_cert_core.BorrowCertQuery.mk.inv h).2.2.2.2.2.2.2.2.2.2.1)
theorem Pt.borrow_cert_core.BorrowCertQuery.watched_roots.rep {H : Heap} {F : Locs} {x : _root_.borrow_cert_core.BorrowCertQuery} {y : Pt.borrow_cert_core.BorrowCertQuery} (h : H.rep F x y) : H.rep F x.watched_roots y.watched_roots := (by cases x; cases y; exact (Pt.borrow_cert_core.BorrowCertQuery.mk.inv h).2.2.2.2.2.2.2.2.2.2.2.1)
theorem Pt.borrow_cert_core.BorrowCertQuery.watched_roots_overflow.same {H : Heap} {F : Locs} {x : _root_.borrow_cert_core.BorrowCertQuery} {y : Pt.borrow_cert_core.BorrowCertQuery} (h : H.rep F x y) : x.watched_roots_overflow = y.watched_roots_overflow := (by cases x; cases y; exact (Pt.borrow_cert_core.BorrowCertQuery.mk.inv h).2.2.2.2.2.2.2.2.2.2.2.2.1)
theorem Pt.borrow_cert_core.BorrowCertQuery.max_sub_borrows.same {H : Heap} {F : Locs} {x : _root_.borrow_cert_core.BorrowCertQuery} {y : Pt.borrow_cert_core.BorrowCertQuery} (h : H.rep F x y) : x.max_sub_borrows = y.max_sub_borrows := (by cases x; cases y; exact (Pt.borrow_cert_core.BorrowCertQuery.mk.inv h).2.2.2.2.2.2.2.2.2.2.2.2.2.1)
theorem Pt.borrow_cert_core.BorrowCertQuery.max_steps.same {H : Heap} {F : Locs} {x : _root_.borrow_cert_core.BorrowCertQuery} {y : Pt.borrow_cert_core.BorrowCertQuery} (h : H.rep F x y) : x.max_steps = y.max_steps := (by cases x; cases y; exact (Pt.borrow_cert_core.BorrowCertQuery.mk.inv h).2.2.2.2.2.2.2.2.2.2.2.2.2.2.1)
theorem Pt.borrow_cert_core.BorrowCertQuery.max_effs_per_step.same {H : Heap} {F : Locs} {x : _root_.borrow_cert_core.BorrowCertQuery} {y : Pt.borrow_cert_core.BorrowCertQuery} (h : H.rep F x y) : x.max_effs_per_step = y.max_effs_per_step := (by cases x; cases y; exact (Pt.borrow_cert_core.BorrowCertQuery.mk.inv h).2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.1)
theorem Pt.borrow_cert_core.BorrowCertQuery.max_watched.same {H : Heap} {F : Locs} {x : _root_.borrow_cert_core.BorrowCertQuery} {y : Pt.borrow_cert_core.BorrowCertQuery} (h : H.rep F x y) : x.max_watched = y.max_watched := (by cases x; cases y; exact (Pt.borrow_cert_core.BorrowCertQuery.mk.inv h).2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.1)
theorem Pt.borrow_cert_core.BorrowCertQuery.steps.rep {H : Heap} {F : Locs} {x : _root_.borrow_cert_core.BorrowCertQuery} {y : Pt.borrow_cert_core.BorrowCertQuery} (h : H.rep F x y) : H.rep F x.steps y.steps := (by cases x; cases y; exact (Pt.borrow_cert_core.BorrowCertQuery.mk.inv h).2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2.2)

set_option Elab.async false
set_option linter.unusedVariables false
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace BorrowCertCoreRef
variable {Γ : Ctx}
theorem _root_.Px.borrow_cert_core.borrow_cert_id_matches.ref {H : Heap} {a : Aeneas.Std.I32} {b : Aeneas.Std.I32}   :
    Refines Γ H (_root_.borrow_cert_core.borrow_cert_id_matches a b) (Px.borrow_cert_core.borrow_cert_id_matches a b) (Ok .none .none H) := by
  unfold _root_.borrow_cert_core.borrow_cert_id_matches Px.borrow_cert_core.borrow_cert_id_matches; prefine
theorem _root_.Px.borrow_cert_core.borrow_cert_check_bounds.ref {H : Heap} {F_q : Locs} {q : _root_.borrow_cert_core.BorrowCertQuery} {q' : _} (h_q : H.rep F_q q q')  :
    Refines Γ H (_root_.borrow_cert_core.borrow_cert_check_bounds q) (Px.borrow_cert_core.borrow_cert_check_bounds q') (Ok .none .none H) := by
  unfold _root_.borrow_cert_core.borrow_cert_check_bounds Px.borrow_cert_core.borrow_cert_check_bounds; prefine
theorem _root_.Px.borrow_cert_core.borrow_cert_check_root.ref {H : Heap} {F_q : Locs} {q : _root_.borrow_cert_core.BorrowCertQuery} {q' : _} (h_q : H.rep F_q q q')  :
    Refines Γ H (_root_.borrow_cert_core.borrow_cert_check_root q) (Px.borrow_cert_core.borrow_cert_check_root q') (Ok .none .none H) := by
  unfold _root_.borrow_cert_core.borrow_cert_check_root Px.borrow_cert_core.borrow_cert_check_root; prefine
theorem _root_.Px.borrow_cert_core.borrow_cert_list_matches.ref {H : Heap} {F_watched : Locs} {watched : (Pion.Array Aeneas.Std.I32)} {watched' : _} {id : Aeneas.Std.I32} (h_watched : H.rep F_watched watched watched')  :
    Refines Γ H (_root_.borrow_cert_core.borrow_cert_list_matches watched id) (Px.borrow_cert_core.borrow_cert_list_matches watched' id) (Ok .none .none H) := by
  unfold _root_.borrow_cert_core.borrow_cert_list_matches Px.borrow_cert_core.borrow_cert_list_matches; prefine
theorem _root_.Px.borrow_cert_core.borrow_cert_root_matches.ref {H : Heap} {root : _root_.borrow_cert_core.BorrowCertRoot} {rid : Aeneas.Std.I32}   :
    Refines Γ H (_root_.borrow_cert_core.borrow_cert_root_matches root rid) (Px.borrow_cert_core.borrow_cert_root_matches root rid) (Ok .none .none H) := by
  unfold _root_.borrow_cert_core.borrow_cert_root_matches Px.borrow_cert_core.borrow_cert_root_matches; prefine
theorem _root_.Px.borrow_cert_core.borrow_cert_check_effect.ref {H : Heap} {kind : _root_.borrow_cert_core.BorrowCertKind} {root : _root_.borrow_cert_core.BorrowCertRoot} {F_watched_fields : Locs} {watched_fields : (Pion.Array Aeneas.Std.I32)} {watched_fields' : _} {F_watched_roots : Locs} {watched_roots : (Pion.Array Aeneas.Std.I32)} {watched_roots' : _} {eff : _root_.borrow_cert_core.BorrowCertEffect} (h_watched_fields : H.rep F_watched_fields watched_fields watched_fields') (h_watched_roots : H.rep F_watched_roots watched_roots watched_roots')  :
    Refines Γ H (_root_.borrow_cert_core.borrow_cert_check_effect kind root watched_fields watched_roots eff) (Px.borrow_cert_core.borrow_cert_check_effect kind root watched_fields' watched_roots' eff) (Ok .none .none H) := by
  unfold _root_.borrow_cert_core.borrow_cert_check_effect Px.borrow_cert_core.borrow_cert_check_effect; prefine
theorem _root_.Px.borrow_cert_core.borrow_cert_check.ref {H : Heap} {F_q : Locs} {q : _root_.borrow_cert_core.BorrowCertQuery} {q' : _} (h_q : H.rep F_q q q')  :
    Refines Γ H (_root_.borrow_cert_core.borrow_cert_check q) (Px.borrow_cert_core.borrow_cert_check q') (Ok .none .none H) := by
  unfold _root_.borrow_cert_core.borrow_cert_check Px.borrow_cert_core.borrow_cert_check; prefine
theorem _root_.Px.borrow_cert_core.borrow_cert_approves.ref {H : Heap} {F_q : Locs} {q : _root_.borrow_cert_core.BorrowCertQuery} {q' : _} (h_q : H.rep F_q q q')  :
    Refines Γ H (_root_.borrow_cert_core.borrow_cert_approves q) (Px.borrow_cert_core.borrow_cert_approves q') (Ok .none .none H) := by
  unfold _root_.borrow_cert_core.borrow_cert_approves Px.borrow_cert_core.borrow_cert_approves; prefine
end BorrowCertCoreRef
