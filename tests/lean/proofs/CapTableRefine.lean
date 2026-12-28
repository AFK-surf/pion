import PionLean.Refine
import Models.Captable
import Px.Captable
/-! `tests/lean/captable` refines its model. -/
open PionLean.Sem Aeneas.Std
set_option maxHeartbeats 1000000

instance : Plain Pt.captable.Cap := {}

instance : Rep _root_.captable.CapTable Addr where
  rel H F x a := ∃ (c : Pt.captable.CapTable) (t : Loc → Nat), H.at _ a c ∧ F a.loc ∧ t a.loc = 0 ∧ x.count = c.count ∧ Rep.rel H (F.Part t 1) x.slots c.slots
  mono h := fun ⟨c, t, h0, h1, ht, p1, r0⟩ => ⟨c, t, h0, h _ h1, ht, p1, Rep.mono (fun l hl => ⟨h l hl.1, hl.2⟩) r0⟩
  frame h := fun ⟨c, t, h0, h1, ht, p1, r0⟩ => ⟨c, t, (h _ h1).trans h0, h1, ht, p1, Rep.frame (fun l hl => h l hl.1) r0⟩
theorem Pt.captable.CapTable.open {H : Heap} {F : Locs} {x : _root_.captable.CapTable} {a : Addr} (h : H.rep F x a) :
    ∃ (c : Pt.captable.CapTable) (t : Loc → Nat), H.Has F ∧ H.at _ a c ∧ F a.loc ∧ t a.loc = 0 ∧ x.count = c.count ∧ H.rep (F.Part t 1) x.slots c.slots := by
  obtain ⟨c, t, h0, h1, ht, p1, r0⟩ := h.rel
  exact ⟨c, t, h.dom, h0, h1, ht, p1, ⟨r0, fun l hl => h.dom l hl.1⟩⟩
theorem Pt.captable.CapTable.close {H : Heap} {F : Locs} {x : _root_.captable.CapTable} {a : Addr} {t : Loc → Nat} {c : Pt.captable.CapTable} (h0 : H.at _ a c)
    (r0 : H.rep (F.Part t 1) x.slots c.slots) (p1 : x.count = c.count)
    (h1 : F a.loc) (ht : t a.loc = 0) (hF : H.Has F) : H.rep F x a :=
  ⟨⟨c, t, h0, h1, ht, p1, r0.rel⟩, hF⟩
theorem Pt.captable.CapTable.close1 {H : Heap} {F : Locs} {x : _root_.captable.CapTable} {a : Addr} {G : Locs} {t : Loc → Nat} {c : Pt.captable.CapTable} (h0 : H.at _ a c)
     (r0 : H.rep G x.slots c.slots) (p1 : x.count = c.count)
    (h1 : F a.loc) (ht : t a.loc = 0) (hd : G.Disj F) (hF : H.Has F) : H.rep (F.or G) x a :=
  ⟨⟨c, F.retag t 1, h0, .inl h1, (by unfold Locs.retag; rw [if_pos h1]; exact ht), p1, Rep.mono (fun _ => Locs.retag_new hd) r0.rel⟩,
    fun l h => h.elim (hF l) (r0.dom l)⟩
open Classical in
theorem Pt.captable.CapTable.closeNew {H : Heap} {x : _root_.captable.CapTable} {a : Addr} {G0 : Locs} {c : Pt.captable.CapTable} (h0 : H.at _ a c)
    (r0 : H.rep G0 x.slots c.slots) (p1 : x.count = c.count)
    (e0 : (Locs.one a).Disj G0) : H.rep ((Locs.one a).or G0) x a :=
  ⟨⟨c, fun l => if l = a.loc then 0 else if G0 l then 1 else 0, h0, .inl rfl, if_pos rfl, p1, Rep.mono (fun l h => ⟨.inr h, (if_neg (fun e => e0 l e h)).trans <| if_pos h⟩) r0.rel⟩,
    fun l h => by
      rcases h with h | h
      · cases h; unfold Heap.at at h0; rw [h0]; exact Option.some_ne_none _
      · exact r0.dom l h⟩
macro_rules | `(tactic| pobj_open $h) => `(tactic| replace $h := Pt.captable.CapTable.open $h)
macro "pclose_captable_CapTable" : tactic => `(tactic| first
  | exact Pt.captable.CapTable.close (by assumption) (by prep) (by first | rfl | assumption | (dsimp only; congr 1 <;> first | rfl | assumption)) (by assumption) (by assumption) (by assumption)
  | exact Pt.captable.CapTable.close1 (by assumption) (by prep) (by first | rfl | assumption | (dsimp only; congr 1 <;> first | rfl | assumption)) (by assumption) (by assumption) (by heap_disj) (by assumption)
  | exact Pt.captable.CapTable.closeNew (by assumption) (by prep) (by first | rfl | assumption | (dsimp only; congr 1 <;> first | rfl | assumption)) (by heap_disj))

set_option Elab.async false
set_option linter.unusedVariables false
set_option maxHeartbeats 8000000
set_option maxRecDepth 4000
namespace CaptableRef
variable {Γ : Ctx}
theorem _root_.Px.captable.cap_is_null.ref {H : Heap} {c : _root_.captable.Cap}   :
    Refines Γ H (_root_.captable.cap_is_null c) (Px.captable.cap_is_null c) (Ok .none .none H) := by
  unfold _root_.captable.cap_is_null Px.captable.cap_is_null; prefine
theorem _root_.Px.captable.cap_has_badge.ref {H : Heap} {c : _root_.captable.Cap} {badge : Aeneas.Std.U64}   :
    Refines Γ H (_root_.captable.cap_has_badge c badge) (Px.captable.cap_has_badge c badge) (Ok .none .none H) := by
  unfold _root_.captable.cap_has_badge Px.captable.cap_has_badge; prefine
theorem _root_.Px.captable.CapTable.create.ref {H : Heap} {cap : Aeneas.Std.I32}   :
    Refines Γ H (_root_.captable.CapTable.create cap) (Px.captable.CapTable.create cap) (Ok .none .none H) := by
  unfold _root_.captable.CapTable.create Px.captable.CapTable.create; prefine
theorem _root_.Px.captable.CapTable.insert.ref {H : Heap} {F_self : Locs} {self : _root_.captable.CapTable} {self' : _} {slot : Aeneas.Std.I32} {c : _root_.captable.Cap} (h_self : H.rep F_self self self')  :
    Refines Γ H (_root_.captable.CapTable.insert self slot c) (Px.captable.CapTable.insert self' slot c) (Ok F_self F_self H) := by
  unfold _root_.captable.CapTable.insert Px.captable.CapTable.insert; prefine
theorem _root_.Px.captable.CapTable.copy_cap.ref {H : Heap} {F_self : Locs} {self : _root_.captable.CapTable} {self' : _} {src : Aeneas.Std.I32} {dst : Aeneas.Std.I32} (h_self : H.rep F_self self self')  :
    Refines Γ H (_root_.captable.CapTable.copy_cap self src dst) (Px.captable.CapTable.copy_cap self' src dst) (Ok F_self F_self H) := by
  unfold _root_.captable.CapTable.copy_cap Px.captable.CapTable.copy_cap; prefine
theorem _root_.Px.captable.CapTable.mint.ref {H : Heap} {F_self : Locs} {self : _root_.captable.CapTable} {self' : _} {src : Aeneas.Std.I32} {dst : Aeneas.Std.I32} {new_badge : Aeneas.Std.U64} {allow_send : Bool} {allow_recv : Bool} (h_self : H.rep F_self self self')  :
    Refines Γ H (_root_.captable.CapTable.mint self src dst new_badge allow_send allow_recv) (Px.captable.CapTable.mint self' src dst new_badge allow_send allow_recv) (Ok F_self F_self H) := by
  unfold _root_.captable.CapTable.mint Px.captable.CapTable.mint; prefine
theorem _root_.Px.captable.CapTable.delete.ref {H : Heap} {F_self : Locs} {self : _root_.captable.CapTable} {self' : _} {slot : Aeneas.Std.I32} (h_self : H.rep F_self self self')  :
    Refines Γ H (_root_.captable.CapTable.delete self slot) (Px.captable.CapTable.delete self' slot) (Ok F_self F_self H) := by
  unfold _root_.captable.CapTable.delete Px.captable.CapTable.delete; prefine
theorem _root_.Px.captable.CapTable.revoke_badge.ref {H : Heap} {F_self : Locs} {self : _root_.captable.CapTable} {self' : _} {badge : Aeneas.Std.U64} (h_self : H.rep F_self self self')  :
    Refines Γ H (_root_.captable.CapTable.revoke_badge self badge) (Px.captable.CapTable.revoke_badge self' badge) (Ok F_self F_self H) := by
  unfold _root_.captable.CapTable.revoke_badge Px.captable.CapTable.revoke_badge; prefine
end CaptableRef
