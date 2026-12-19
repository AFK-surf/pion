/-
Contracts of the base kernels of the `#verify` mutation gate
(tests/soundness/verify/src/lib.pion), checked against the code `pionc
extract-lean` produced. tests/soundness/mutations.py appends this file to the
extracted `Soundk` modules and runs `lake env lean` in the Lake project of
scripts/test-lean.sh: the base must check with no error, and every Lean mutant
(one edit of lib.pion) must fail inside the theorem it names.
-/
namespace SoundSpec
open soundk WP

theorem arr_len_eq {α : Type} (a : Pion.Array α) (h : a.val.length ≤ 2147483647) :
    ∃ n : Std.I32, n.val = a.val.length ∧ a.length = ok n := by
  refine ⟨Std.I32.ofIntCore a.val.length
    ⟨by simp [IScalarTy.numBits], by simp [IScalarTy.numBits]; omega⟩, ?_, ?_⟩
  · simp
  · simp [Pion.Array.length, lengthOf, h]

theorem arr_get_eq {α : Type} (a : Pion.Array α) (i : Std.I32) (h0 : 0 ≤ i.val)
    (h1 : i.val < a.val.length) : a.get i = ok (a.val[i.val.toNat]'(by omega)) := by
  simp [Pion.Array.get, listGet, h0, h1]

/-- ensures: `lo ≤ hi → lo ≤ clamp x lo hi ≤ hi` -/
theorem clamp_range (x lo hi : Std.I32) (h : lo.val ≤ hi.val) :
    ∃ r, clamp x lo hi = ok r ∧ lo.val ≤ r.val ∧ r.val ≤ hi.val := by
  unfold clamp
  by_cases h1 : x < lo
  · exact ⟨lo, by simp [h1], le_refl _, h⟩
  · by_cases h2 : x > hi
    · exact ⟨hi, by simp [h1, h2], h, le_refl _⟩
    · refine ⟨x, by simp [h1, h2], ?_, ?_⟩
      · have : ¬ x.val < lo.val := h1
        omega
      · have : ¬ x.val > hi.val := h2
        omega

/-- in bounds: `first_or` never traps. -/
theorem first_or_total (xs : Pion.Array Std.I32) (d : Std.I32) (hl : xs.val.length ≤ 2147483647) :
    ∃ r, first_or xs d = ok r := by
  obtain ⟨n, hn, hlen⟩ := arr_len_eq xs hl
  unfold first_or
  rw [hlen]
  by_cases hp : n > 0#i32
  · have hp' : n.val > 0 := hp
    have hg := arr_get_eq xs 0#i32 (by simp) (by simp; omega)
    exact ⟨_, by simp [hp', hg]; rfl⟩
  · have hp' : ¬ 0 < n.val := hp
    exact ⟨d, by simp [hp']⟩

/-- requires: `at xs i` is called only with `0 ≤ i < len`, so `second_or` never traps. -/
theorem second_or_total (xs : Pion.Array Std.I32) (d : Std.I32) (hl : xs.val.length ≤ 2147483647) :
    ∃ r, second_or xs d = ok r := by
  obtain ⟨n, hn, hlen⟩ := arr_len_eq xs hl
  unfold second_or «at»
  rw [hlen]
  by_cases hp : n >= 2#i32
  · have hp' : n.val ≥ 2 := hp
    have hg := arr_get_eq xs 1#i32 (by simp) (by simp; omega)
    exact ⟨_, by simp [hp', hg]; rfl⟩
  · have hp' : ¬ 2 ≤ n.val := hp
    exact ⟨d, by simp [hp']⟩

/-- arithmetic invariant: `0 ≤ half x ≤ x` for `x ≥ 0`. -/
theorem half_bounds (x : Std.I32) (h : 0 ≤ x.val) :
    half x ⦃ r => 0 ≤ r.val ∧ r.val ≤ x.val ⦄ := by
  unfold half
  have hge : x >= 0#i32 := by simpa using h
  rw [ite_eq_left hge]
  refine PionProofs.spec_bind' (Pion.I32.div_spec (x := x) (y := 2#i32) (by simp) (by simp)) ?_
  intro z hz
  rw [spec_ok]
  have h2 : (2#i32 : Std.I32).val = 2 := by simp
  rw [h2, Int.tdiv_eq_ediv_of_nonneg h] at hz
  omega

/-- branch results: `sign` is `1`, `-1` or `0` exactly as `x` compares with 0. -/
theorem sign_cases (x : Std.I32) :
    sign x = ok (if 0 < x.val then 1#i32 else if x.val < 0 then (-1)#i32 else 0#i32) := by
  unfold sign
  by_cases h1 : x > 0#i32
  · have : 0 < x.val := by simpa using h1
    simp [h1, this]
  · have h1' : ¬ 0 < x.val := by simpa using h1
    by_cases h2 : x < 0#i32
    · have : x.val < 0 := by simpa using h2
      simp [h1, h2, h1', this]
    · have h2' : ¬ x.val < 0 := by simpa using h2
      simp [h1, h2, h1', h2']

/-- byte-forwarding contract (B10): extracting byte 1 of a 32-bit word masks the upper bytes. -/
theorem forward_b10_spec (v : Std.U64) :
    forward_b10 v = ok (Pion.U64.band ⟨(Pion.U64.band v 4294967295#u64).bv >>> 8⟩ 255#u64) := by
  unfold forward_b10 Pion.U64.shr
  have h2 : (8#u64 : Std.U64).val = 8 := by decide
  rw [h2]
  simp [-Pion.U64.band]

end SoundSpec
