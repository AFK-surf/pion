# `#derive(Json)` benchmark

`sh scripts/bench-derive-json.sh` builds the three programs and runs each mode
(1 warmup + 5 runs, median wall time), failing unless all three print the same
checksum line.

- `encode`: 20,000 `Item` records (`Int64`, `String`, `Array[String]`, `Int`,
  `Option[String]`, `Double`) encoded as one JSON array, 50 times.
- `decode`: the same 2 MB document decoded back into `Array[Item]`, 50 times.
- `numbers`: 200,000 `Double`s encoded and decoded, 10 times.

Notes on fairness:

- Rust uses serde_json's `float_roundtrip` feature: its default float parser is
  faster but can be 1 ulp off, which changes the `numbers` checksum. Pion's
  decoder always rounds correctly.
- Go: `float64(float64(i)*1.37) + 0.001` keeps the arm64 compiler from fusing
  the multiply-add (FMA), which would produce different numbers.
