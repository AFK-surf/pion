def Px.clamp.clamp (x : I32) (lo : I32) (hi : I32) : PionM (I32) := do
  pure (if (decide (x < lo)) then lo else (if (decide (x > hi)) then hi else x))
