/-
amd64/isel.c, shiftreduction. The loop carries a private accumulator.
Its only observations are the back edge and the result phi. The input
sequence therefore stays the same, including the empty sequence on the
edge that skips the loop. The old accumulator is the seed combined with
the logical shift of the new accumulator, which starts at zero.
-/
namespace PionQbeAmd64ShiftReduction

variable {w : Nat}

private theorem foldShift (op : BitVec w → BitVec w → BitVec w) (k : Nat)
    (assoc : ∀ a b c, op (op a b) c = op a (op b c))
    (dist : ∀ a b, (op a b) >>> k = op (a >>> k) (b >>> k))
    (seed raw : BitVec w) (xs : List (BitVec w)) :
    xs.foldl (fun (a x : BitVec w) => op a (x >>> k)) (op seed (raw >>> k)) =
      op seed ((xs.foldl op raw) >>> k) := by
  induction xs generalizing raw with
  | nil => rfl
  | cons x xs ih =>
    simp only [List.foldl_cons]
    rw [assoc, ← dist, ih]

theorem xorReduction (k : Nat) (seed : BitVec w) (xs : List (BitVec w)) :
    xs.foldl (fun (a x : BitVec w) => a ^^^ (x >>> k)) seed =
      seed ^^^ ((xs.foldl (fun (a x : BitVec w) => a ^^^ x) 0#w) >>> k) := by
  simpa only [BitVec.zero_ushiftRight, BitVec.xor_zero] using
    foldShift (· ^^^ ·) k BitVec.xor_assoc (fun a b => BitVec.ushiftRight_xor_distrib a b k)
      seed 0#w xs

theorem orReduction (k : Nat) (seed : BitVec w) (xs : List (BitVec w)) :
    xs.foldl (fun (a x : BitVec w) => a ||| (x >>> k)) seed =
      seed ||| ((xs.foldl (fun (a x : BitVec w) => a ||| x) 0#w) >>> k) := by
  simpa only [BitVec.zero_ushiftRight, BitVec.or_zero] using
    foldShift (· ||| ·) k BitVec.or_assoc (fun a b => BitVec.ushiftRight_or_distrib a b k)
      seed 0#w xs

end PionQbeAmd64ShiftReduction
