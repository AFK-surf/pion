import PionLean.Refine
import Models.Algos
import Px.Algos
/-! The functions of `tests/lean/algos` that have a model refine it. -/
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 1000000


instance : Rep _root_.algos.Point Addr where
  rel H F x a := ∃ (c : Pt.algos.Point) (t : Loc → Nat), H.at _ a c ∧ F a.loc ∧ t a.loc = 0 ∧ x.x = c.x ∧ x.y = c.y
  mono h := fun ⟨c, t, h0, h1, ht, p0, p1⟩ => ⟨c, t, h0, h _ h1, ht, p0, p1⟩
  frame h := fun ⟨c, t, h0, h1, ht, p0, p1⟩ => ⟨c, t, (h _ h1).trans h0, h1, ht, p0, p1⟩
theorem Pt.algos.Point.open {H : Heap} {F : Locs} {x : _root_.algos.Point} {a : Addr} (h : H.rep F x a) :
    ∃ (c : Pt.algos.Point) (t : Loc → Nat), H.Has F ∧ H.at _ a c ∧ F a.loc ∧ t a.loc = 0 ∧ x.x = c.x ∧ x.y = c.y := by
  obtain ⟨c, t, h0, h1, ht, p0, p1⟩ := h.rel
  exact ⟨c, t, h.dom, h0, h1, ht, p0, p1⟩
theorem Pt.algos.Point.close {H : Heap} {F : Locs} {x : _root_.algos.Point} {a : Addr} {t : Loc → Nat} {c : Pt.algos.Point} (h0 : H.at _ a c)
     (p0 : x.x = c.x) (p1 : x.y = c.y)
    (h1 : F a.loc) (ht : t a.loc = 0) (hF : H.Has F) : H.rep F x a :=
  ⟨⟨c, t, h0, h1, ht, p0, p1⟩, hF⟩
open Classical in
theorem Pt.algos.Point.closeNew {H : Heap} {x : _root_.algos.Point} {a : Addr}  {c : Pt.algos.Point} (h0 : H.at _ a c)
     (p0 : x.x = c.x) (p1 : x.y = c.y)
     : H.rep (Locs.one a) x a :=
  ⟨⟨c, fun l => if l = a.loc then 0 else 0, h0, rfl, if_pos rfl, p0, p1⟩,
    fun l h => by
      skip
      · cases h; unfold Heap.at at h0; rw [h0]; exact Option.some_ne_none _
⟩
macro_rules | `(tactic| pobj_open $h) => `(tactic| replace $h := Pt.algos.Point.open $h)
macro "pclose_algos_Point" : tactic => `(tactic| first
  | exact Pt.algos.Point.close (by assumption) (by first | rfl | assumption | (dsimp only; congr 1 <;> first | rfl | assumption)) (by first | rfl | assumption | (dsimp only; congr 1 <;> first | rfl | assumption)) (by assumption) (by assumption) (by assumption)
  | exact Pt.algos.Point.closeNew (by assumption) (by first | rfl | assumption | (dsimp only; congr 1 <;> first | rfl | assumption)) (by first | rfl | assumption | (dsimp only; congr 1 <;> first | rfl | assumption)))

instance : Rep _root_.algos.Rect Addr where
  rel H F x a := ∃ (c : Pt.algos.Rect) (t : Loc → Nat), H.at _ a c ∧ F a.loc ∧ t a.loc = 0 ∧ Rep.rel H (F.Part t 1) x.lo c.lo ∧ Rep.rel H (F.Part t 2) x.hi c.hi ∧ Rep.rel H (F.Part t 3) x.tags c.tags
  mono h := fun ⟨c, t, h0, h1, ht, r0, r1, r2⟩ => ⟨c, t, h0, h _ h1, ht, Rep.mono (fun l hl => ⟨h l hl.1, hl.2⟩) r0, Rep.mono (fun l hl => ⟨h l hl.1, hl.2⟩) r1, Rep.mono (fun l hl => ⟨h l hl.1, hl.2⟩) r2⟩
  frame h := fun ⟨c, t, h0, h1, ht, r0, r1, r2⟩ => ⟨c, t, (h _ h1).trans h0, h1, ht, Rep.frame (fun l hl => h l hl.1) r0, Rep.frame (fun l hl => h l hl.1) r1, Rep.frame (fun l hl => h l hl.1) r2⟩
theorem Pt.algos.Rect.open {H : Heap} {F : Locs} {x : _root_.algos.Rect} {a : Addr} (h : H.rep F x a) :
    ∃ (c : Pt.algos.Rect) (t : Loc → Nat), H.Has F ∧ H.at _ a c ∧ F a.loc ∧ t a.loc = 0 ∧ H.rep (F.Part t 1) x.lo c.lo ∧ H.rep (F.Part t 2) x.hi c.hi ∧ H.rep (F.Part t 3) x.tags c.tags := by
  obtain ⟨c, t, h0, h1, ht, r0, r1, r2⟩ := h.rel
  exact ⟨c, t, h.dom, h0, h1, ht, ⟨r0, fun l hl => h.dom l hl.1⟩, ⟨r1, fun l hl => h.dom l hl.1⟩, ⟨r2, fun l hl => h.dom l hl.1⟩⟩
theorem Pt.algos.Rect.close {H : Heap} {F : Locs} {x : _root_.algos.Rect} {a : Addr} {t : Loc → Nat} {c : Pt.algos.Rect} (h0 : H.at _ a c)
    (r0 : H.rep (F.Part t 1) x.lo c.lo) (r1 : H.rep (F.Part t 2) x.hi c.hi) (r2 : H.rep (F.Part t 3) x.tags c.tags)
    (h1 : F a.loc) (ht : t a.loc = 0) (hF : H.Has F) : H.rep F x a :=
  ⟨⟨c, t, h0, h1, ht, r0.rel, r1.rel, r2.rel⟩, hF⟩
theorem Pt.algos.Rect.close1 {H : Heap} {F : Locs} {x : _root_.algos.Rect} {a : Addr} {G : Locs} {t : Loc → Nat} {c : Pt.algos.Rect} (h0 : H.at _ a c)
    (r1 : H.rep (F.Part t 2) x.hi c.hi) (r2 : H.rep (F.Part t 3) x.tags c.tags) (r0 : H.rep G x.lo c.lo)
    (h1 : F a.loc) (ht : t a.loc = 0) (hd : G.Disj F) (hF : H.Has F) : H.rep (F.or G) x a :=
  ⟨⟨c, F.retag t 1, h0, .inl h1, (by unfold Locs.retag; rw [if_pos h1]; exact ht), Rep.mono (fun _ => Locs.retag_new hd) r0.rel, Rep.mono (fun _ => Locs.retag_old) r1.rel, Rep.mono (fun _ => Locs.retag_old) r2.rel⟩,
    fun l h => h.elim (hF l) (r0.dom l)⟩
theorem Pt.algos.Rect.close2 {H : Heap} {F : Locs} {x : _root_.algos.Rect} {a : Addr} {G : Locs} {t : Loc → Nat} {c : Pt.algos.Rect} (h0 : H.at _ a c)
    (r0 : H.rep (F.Part t 1) x.lo c.lo) (r2 : H.rep (F.Part t 3) x.tags c.tags) (r1 : H.rep G x.hi c.hi)
    (h1 : F a.loc) (ht : t a.loc = 0) (hd : G.Disj F) (hF : H.Has F) : H.rep (F.or G) x a :=
  ⟨⟨c, F.retag t 2, h0, .inl h1, (by unfold Locs.retag; rw [if_pos h1]; exact ht), Rep.mono (fun _ => Locs.retag_old) r0.rel, Rep.mono (fun _ => Locs.retag_new hd) r1.rel, Rep.mono (fun _ => Locs.retag_old) r2.rel⟩,
    fun l h => h.elim (hF l) (r1.dom l)⟩
theorem Pt.algos.Rect.close3 {H : Heap} {F : Locs} {x : _root_.algos.Rect} {a : Addr} {G : Locs} {t : Loc → Nat} {c : Pt.algos.Rect} (h0 : H.at _ a c)
    (r0 : H.rep (F.Part t 1) x.lo c.lo) (r1 : H.rep (F.Part t 2) x.hi c.hi) (r2 : H.rep G x.tags c.tags)
    (h1 : F a.loc) (ht : t a.loc = 0) (hd : G.Disj F) (hF : H.Has F) : H.rep (F.or G) x a :=
  ⟨⟨c, F.retag t 3, h0, .inl h1, (by unfold Locs.retag; rw [if_pos h1]; exact ht), Rep.mono (fun _ => Locs.retag_old) r0.rel, Rep.mono (fun _ => Locs.retag_old) r1.rel, Rep.mono (fun _ => Locs.retag_new hd) r2.rel⟩,
    fun l h => h.elim (hF l) (r2.dom l)⟩
open Classical in
theorem Pt.algos.Rect.closeNew {H : Heap} {x : _root_.algos.Rect} {a : Addr} {G0 G1 G2 : Locs} {c : Pt.algos.Rect} (h0 : H.at _ a c)
    (r0 : H.rep G0 x.lo c.lo) (r1 : H.rep G1 x.hi c.hi) (r2 : H.rep G2 x.tags c.tags)
    (e0 : (Locs.one a).Disj G0) (e1 : (Locs.one a).Disj G1) (e2 : (Locs.one a).Disj G2) (d0_1 : G0.Disj G1) (d0_2 : G0.Disj G2) (d1_2 : G1.Disj G2) : H.rep ((Locs.one a).or (G0.or (G1.or G2))) x a :=
  ⟨⟨c, fun l => if l = a.loc then 0 else if G0 l then 1 else if G1 l then 2 else if G2 l then 3 else 0, h0, .inl rfl, if_pos rfl, Rep.mono (fun l h => ⟨.inr (.inl h), (if_neg (fun e => e0 l e h)).trans <| if_pos h⟩) r0.rel, Rep.mono (fun l h => ⟨.inr (.inr (.inl h)), (if_neg (fun e => e1 l e h)).trans <| (if_neg (fun g => d0_1 l g h)).trans <| if_pos h⟩) r1.rel, Rep.mono (fun l h => ⟨.inr (.inr (.inr h)), (if_neg (fun e => e2 l e h)).trans <| (if_neg (fun g => d0_2 l g h)).trans <| (if_neg (fun g => d1_2 l g h)).trans <| if_pos h⟩) r2.rel⟩,
    fun l h => by
      rcases h with h | h | h | h
      · cases h; unfold Heap.at at h0; rw [h0]; exact Option.some_ne_none _
      · exact r0.dom l h
      · exact r1.dom l h
      · exact r2.dom l h⟩
macro_rules | `(tactic| pobj_open $h) => `(tactic| replace $h := Pt.algos.Rect.open $h)
macro "pclose_algos_Rect" : tactic => `(tactic| first
  | exact Pt.algos.Rect.close (by assumption) (by prep) (by prep) (by prep) (by assumption) (by assumption) (by assumption)
  | exact Pt.algos.Rect.close1 (by assumption) (by prep) (by prep) (by prep) (by assumption) (by assumption) (by heap_disj) (by assumption)
  | exact Pt.algos.Rect.close2 (by assumption) (by prep) (by prep) (by prep) (by assumption) (by assumption) (by heap_disj) (by assumption)
  | exact Pt.algos.Rect.close3 (by assumption) (by prep) (by prep) (by prep) (by assumption) (by assumption) (by heap_disj) (by assumption)
  | exact Pt.algos.Rect.closeNew (by assumption) (by prep) (by prep) (by prep) (by heap_disj) (by heap_disj) (by heap_disj) (by heap_disj) (by heap_disj) (by heap_disj))

set_option Elab.async false
set_option linter.unusedVariables false
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace AlgosRef
variable {Γ : Ctx} [Γ.HasCode Px.algos.codes]
theorem _root_.Px.algos.swap.ref {H : Heap} {a : Aeneas.Std.I32} {b : Aeneas.Std.I32}   :
    Refines Γ H (_root_.algos.swap a b) (Px.algos.swap a b) (Ok .none .none H) := by
  unfold _root_.algos.swap Px.algos.swap; prefine
theorem _root_.Px.algos.avg2.ref {H : Heap} {a : Aeneas.Std.I32} {b : Aeneas.Std.I32}   :
    Refines Γ H (_root_.algos.avg2 a b) (Px.algos.avg2 a b) (Ok .none .none H) := by
  unfold _root_.algos.avg2 Px.algos.avg2; prefine
theorem _root_.Px.algos.sum.ref {H : Heap} {F_xs : Locs} {xs : (Pion.Array Aeneas.Std.I32)} {xs' : _} (h_xs : H.rep F_xs xs xs')  :
    Refines Γ H (_root_.algos.sum xs) (Px.algos.sum xs') (Ok .none .none H) := by
  unfold _root_.algos.sum Px.algos.sum; prefine
theorem _root_.Px.algos.binary_search.ref {H : Heap} {F_xs : Locs} {xs : (Pion.Array Aeneas.Std.I32)} {xs' : _} {target : Aeneas.Std.I32} (h_xs : H.rep F_xs xs xs')  :
    Refines Γ H (_root_.algos.binary_search xs target) (Px.algos.binary_search xs' target) (Ok .none .none H) := by
  unfold _root_.algos.binary_search Px.algos.binary_search; prefine
theorem _root_.Px.algos.insertion_sort.ref {H : Heap} {F_a : Locs} {a : (Pion.Array Aeneas.Std.I32)} {a' : _} (h_a : H.rep F_a a a')  :
    Refines Γ H (_root_.algos.insertion_sort a) (Px.algos.insertion_sort a') (Ok F_a F_a H) := by
  unfold _root_.algos.insertion_sort Px.algos.insertion_sort; prefine
theorem _root_.Px.algos.find_first_neg.ref {H : Heap} {F_xs : Locs} {xs : (Pion.Array Aeneas.Std.I32)} {xs' : _} (h_xs : H.rep F_xs xs xs')  :
    Refines Γ H (_root_.algos.find_first_neg xs) (Px.algos.find_first_neg xs') (Ok .none .none H) := by
  unfold _root_.algos.find_first_neg Px.algos.find_first_neg; prefine
theorem _root_.Px.algos.move_rect.ref {H : Heap} {F_r : Locs} {r : _root_.algos.Rect} {r' : _} {dx : Aeneas.Std.I32} (h_r : H.rep F_r r r')  :
    Refines Γ H (_root_.algos.move_rect r dx) (Px.algos.move_rect r' dx) (Ok F_r F_r H) := by
  unfold _root_.algos.move_rect Px.algos.move_rect; prefine
end AlgosRef
