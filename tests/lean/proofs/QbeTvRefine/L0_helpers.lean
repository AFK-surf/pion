import PionProofs.QbeTvReps
set_option Elab.async false
set_option linter.unusedVariables false
open PionLean.Sem Aeneas.Std
namespace QbeTvRef

theorem keep_fact_mode_ne4 (mode : Aeneas.Std.I32) :
    (if mode = 4#i32 then Bool.false else Bool.true) = (mode != 4#i32) := by
  by_cases h : mode = 4#i32
  · simp [h]
  · simp [h]

theorem len_ok_of_rep {α β : Type} [Codec β] [Rep α β] {H : Heap} {F : Locs}
    {xs : Pion.Array α} {a : Addr} (hx : H.rep F xs a) :
    ∃ n : Aeneas.Std.I32, Pion.Array.length xs = Aeneas.Std.Result.ok n := by
  obtain ⟨_, ys, _, h2, h3⟩ := hx.rel
  have hl : xs.val.length = ys.length := h2.length_eq
  have hle : xs.val.length ≤ 2147483647 := by
    rw [hl]
    exact Nat.le_trans h3 (by decide)
  refine ⟨Aeneas.Std.I32.ofIntCore xs.val.length ⟨by simp [Aeneas.Std.I32.min], by simp [Aeneas.Std.I32.max]; omega⟩, ?_⟩
  simp only [Pion.Array.length, Pion.lengthOf, dite_eq_left hle]

theorem push_loop_state_eq_extend_aux {α σ : Type}
    (get : σ → Pion.Array α) (set : σ → Pion.Array α → σ)
    (hget : ∀ s a, get (set s a) = a)
    (hset : ∀ s a b, set (set s a) b = set s b)
    (hself : ∀ s, set s (get s) = s)
    {n : Aeneas.Std.I32} {src : Pion.Array α}
    (hlen : src.val.length = n.val.toNat) (hn : n.val ≤ 2147483647) :
    ∀ (k : Nat) (i : Aeneas.Std.I32) (s : σ),
      0 ≤ i.val → i.val ≤ n.val → n.val.toNat - i.val.toNat = k →
      Aeneas.Std.loop (fun (p : Aeneas.Std.I32 × σ) => do
        if p.1 < n then
          let x ← Pion.Array.get src p.1
          let s1 := set p.2 (Pion.Array.push (get p.2) x)
          let i1 := Pion.I32.add p.1 1#i32
          Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (i1, s1))
        else
          Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (p.1, p.2))) (i, s) =
      Aeneas.Std.Result.ok (n, set s ⟨(get s).val ++ src.val.drop i.val.toNat⟩)
  | 0, i, s, hi0, hi, hk => by
    rw [Aeneas.Std.loop]
    have heq : i = n := by
      apply Aeneas.Std.IScalar.eq_of_val_eq
      omega
    have hnotlt : ¬ (i < n) := by
      intro h
      have hv : i.val < n.val := h
      omega
    subst heq
    simp only [hnotlt, ↓reduceIte, Aeneas.Std.bind_ok]
    have hd : src.val.drop i.val.toNat = [] := by
      rw [← hlen]
      simp
    simp only [hd, List.append_nil]
    have : (⟨(get s).val⟩ : Pion.Array α) = get s := rfl
    rw [this, hself]
  | k + 1, i, s, hi0, hi, hk => by
    rw [Aeneas.Std.loop]
    have hlt : i < n := by
      change i.val < n.val
      omega
    have hin : i.val.toNat < src.val.length := by omega
    have hin' : 0 ≤ i.val ∧ i.val < (src.val.length : Int) := ⟨hi0, by omega⟩
    have hget_ok : Pion.Array.get src i = Aeneas.Std.Result.ok (src.val[i.val.toNat]'hin) := by
      simp only [Pion.Array.get, Pion.listGet, Pion.inBounds, dite_eq_left hin']
      rfl
    have hadd_val : (Pion.I32.add i 1#i32).val = i.val + 1 := by
      simp only [Pion.I32.add, Aeneas.Std.I32.wrapping_add_val_eq]
      have h1 : (1#i32 : Aeneas.Std.I32).val = 1 := by decide
      rw [h1]
      rw [show (2 ^ 32 : Nat) = 4294967296 from by decide]
      have hbmod : Int.bmod (i.val + 1) 4294967296 = i.val + 1 := by
        rw [Int.bmod, show (i.val + 1) % (↑(4294967296 : Nat) : Int) = i.val + 1 from
          Int.emod_eq_of_lt (by omega) (by omega)]
        omega
      exact hbmod
    simp only [hlt, ↓reduceIte, hget_ok, Aeneas.Std.bind_ok]
    have ih := push_loop_state_eq_extend_aux get set hget hset hself hlen hn k
      (Pion.I32.add i 1#i32) (set s (Pion.Array.push (get s) (src.val[i.val.toNat]'hin)))
      (by omega) (by omega) (by omega)
    rw [ih]
    congr 2
    rw [hset, hget, hadd_val]
    congr 1
    simp only [Pion.Array.push, List.append_assoc, List.singleton_append]
    congr 1
    have hnext : (i.val + 1).toNat = i.val.toNat + 1 := by omega
    rw [hnext, ← List.drop_eq_getElem_cons hin]

theorem push_loop_state_eq_extend {α σ : Type}
    (get : σ → Pion.Array α) (set : σ → Pion.Array α → σ)
    (hget : ∀ s a, get (set s a) = a)
    (hset : ∀ s a b, set (set s a) b = set s b)
    (hself : ∀ s, set s (get s) = s)
    {n : Aeneas.Std.I32} {src : Pion.Array α} {s : σ}
    (hlen : Pion.Array.length src = Aeneas.Std.Result.ok n) :
    Aeneas.Std.loop (fun (p : Aeneas.Std.I32 × σ) => do
      if p.1 < n then
        let x ← Pion.Array.get src p.1
        let s1 := set p.2 (Pion.Array.push (get p.2) x)
        let i1 := Pion.I32.add p.1 1#i32
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (i1, s1))
      else
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (p.1, p.2))) (0#i32, s) =
    Aeneas.Std.Result.ok (n, set s (Pion.Array.extend (get s) src)) := by
  simp only [Pion.Array.length, Pion.lengthOf] at hlen
  split at hlen
  · rename_i hle
    have hneq : n = Aeneas.Std.I32.ofIntCore src.val.length ⟨by simp, by simp [Aeneas.Std.I32.max]; omega⟩ := by
      simpa using hlen.symm
    have hval : n.val = (src.val.length : Int) := by
      rw [hneq]
      exact Aeneas.Std.I32.ofInt_val_eq _
    have h0 : (0#i32 : Aeneas.Std.I32).val = 0 := by decide
    have h := push_loop_state_eq_extend_aux (n := n) (src := src) get set hget hset hself
      (by omega) (by omega) src.val.length 0#i32 s (by omega) (by omega) (by omega)
    simpa [Pion.Array.extend] using h
  · simp at hlen

theorem push_loop_eq_extend {α : Type} {n : Aeneas.Std.I32} {src out : Pion.Array α}
    (hlen : Pion.Array.length src = Aeneas.Std.Result.ok n) :
    Aeneas.Std.loop (fun (p : Aeneas.Std.I32 × Pion.Array α) => do
      if p.1 < n then
        let x ← Pion.Array.get src p.1
        let o1 := Pion.Array.push p.2 x
        let i1 := Pion.I32.add p.1 1#i32
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.cont (i1, o1))
      else
        Aeneas.Std.Result.ok (Aeneas.Std.ControlFlow.done (p.1, p.2))) (0#i32, out) =
    Aeneas.Std.Result.ok (n, Pion.Array.extend out src) :=
  push_loop_state_eq_extend (fun a : Pion.Array α => a) (fun _ a => a)
    (fun _ _ => rfl) (fun _ _ _ => rfl) (fun _ => rfl) hlen

theorem contains_int_loop0_eq_any_aux
    {n : Aeneas.Std.I32} {xs : Pion.Array Aeneas.Std.I32} {x : Aeneas.Std.I32}
    (hlen : xs.val.length = n.val.toNat) (hn : n.val ≤ 2147483647) :
    ∀ (k : Nat) (i : Aeneas.Std.I32),
      0 ≤ i.val → i.val ≤ n.val → n.val.toNat - i.val.toNat = k →
      _root_.qbe_tv.contains_int_loop0 n xs x i =
        Aeneas.Std.Result.ok
          (if (xs.val.drop i.val.toNat).any (fun y => Rt.eq y x) then .inl true else .inr n)
  | 0, i, hi0, hi, hk => by
    unfold _root_.qbe_tv.contains_int_loop0
    rw [Aeneas.Std.loop]
    unfold _root_.qbe_tv.contains_int_loop0.body
    have heq : i = n := by
      apply Aeneas.Std.IScalar.eq_of_val_eq
      omega
    have hnotlt : ¬ (i < n) := by
      intro h
      have hv : i.val < n.val := h
      omega
    subst heq
    simp only [hnotlt, ↓reduceIte, Aeneas.Std.bind_ok]
    have hd : xs.val.drop i.val.toNat = [] := by
      rw [← hlen]
      simp
    simp only [hd, List.any_nil, Bool.false_eq_true, ↓reduceIte]
  | k + 1, i, hi0, hi, hk => by
    unfold _root_.qbe_tv.contains_int_loop0
    rw [Aeneas.Std.loop]
    unfold _root_.qbe_tv.contains_int_loop0.body
    have hlt : i < n := by
      change i.val < n.val
      omega
    have hin : i.val.toNat < xs.val.length := by omega
    have hin' : 0 ≤ i.val ∧ i.val < (xs.val.length : Int) := ⟨hi0, by omega⟩
    have hget_ok : Pion.Array.get xs i = Aeneas.Std.Result.ok (xs.val[i.val.toNat]'hin) := by
      simp only [Pion.Array.get, Pion.listGet, Pion.inBounds, dite_eq_left hin']
      rfl
    have hadd_val : (Pion.I32.add i 1#i32).val = i.val + 1 := by
      simp only [Pion.I32.add, Aeneas.Std.I32.wrapping_add_val_eq]
      have h1 : (1#i32 : Aeneas.Std.I32).val = 1 := by decide
      rw [h1]
      rw [show (2 ^ 32 : Nat) = 4294967296 from by decide]
      have hbmod : Int.bmod (i.val + 1) 4294967296 = i.val + 1 := by
        rw [Int.bmod, show (i.val + 1) % (↑(4294967296 : Nat) : Int) = i.val + 1 from
          Int.emod_eq_of_lt (by omega) (by omega)]
        omega
      exact hbmod
    simp only [hlt, ↓reduceIte, hget_ok, Aeneas.Std.bind_ok]
    rw [List.drop_eq_getElem_cons hin, List.any_cons]
    by_cases hy : xs.val[i.val.toNat]'hin = x
    · have heq : Rt.eq x x = true := (Rt.eq_iff _ _).mpr rfl
      simp only [hy, heq, Bool.true_or, ↓reduceIte, Aeneas.Std.bind_ok]
    · have hne : Rt.eq (xs.val[i.val.toNat]'hin) x = false :=
        Bool.eq_false_iff.mpr (mt (Rt.eq_iff _ _).mp hy)
      simp only [hy, hne, Bool.false_or, ↓reduceIte, Aeneas.Std.bind_ok]
      have ih := contains_int_loop0_eq_any_aux (n := n) (xs := xs) (x := x)
        hlen hn k (Pion.I32.add i 1#i32) (by omega) (by omega) (by omega)
      unfold _root_.qbe_tv.contains_int_loop0 _root_.qbe_tv.contains_int_loop0.body at ih
      rw [ih, hadd_val]
      have hnext : (i.val + 1).toNat = i.val.toNat + 1 := by omega
      rw [hnext]

theorem contains_int_eq_any {xs : Pion.Array Aeneas.Std.I32} {x : Aeneas.Std.I32}
    (hl : xs.val.length ≤ Rt.maxLen) :
    _root_.qbe_tv.contains_int xs x =
      Aeneas.Std.Result.ok (xs.val.any (fun y => Rt.eq y x)) := by
  unfold _root_.qbe_tv.contains_int
  have hle : xs.val.length ≤ 2147483647 := by
    unfold Rt.maxLen at hl
    omega
  have hlen : Pion.Array.length xs = Aeneas.Std.Result.ok
      (Aeneas.Std.I32.ofIntCore xs.val.length ⟨by simp, by simp; omega⟩) := by
    simp only [Pion.Array.length, Pion.lengthOf, dite_eq_left hle]
  have hval : (Aeneas.Std.I32.ofIntCore xs.val.length
      ⟨by simp, by simp; omega⟩).val = (xs.val.length : Int) :=
    Aeneas.Std.I32.ofInt_val_eq _
  have h0 : (0#i32 : Aeneas.Std.I32).val = 0 := by decide
  simp only [hlen, Aeneas.Std.bind_ok]
  rw [contains_int_loop0_eq_any_aux (xs := xs) (x := x)
    (by omega) (by omega) xs.val.length 0#i32 (by omega) (by omega) (by omega)]
  simp only [h0, Int.toNat_zero, List.drop_zero, Aeneas.Std.bind_ok]
  cases xs.val.any (fun y => Rt.eq y x) <;> rfl

end QbeTvRef
