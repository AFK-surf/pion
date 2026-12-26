def clamp (x : _root_.Aeneas.Std.I32) (lo : _root_.Aeneas.Std.I32) (hi : _root_.Aeneas.Std.I32) :
    _root_.Aeneas.Std.Result _root_.Aeneas.Std.I32 := do
  _root_.Aeneas.Std.Result.ok (if x < lo then lo else (if x > hi then hi else x))
