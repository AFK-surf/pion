# Oracle outputs for `std/json/e2e`

`serde.enc.txt` / `serde.dec.txt` / `serde.floats.txt` come from `rust/` (serde 1 + serde_json 1),
`go.enc.txt` / `go.dec.txt` from `go/` (Go `encoding/json`, `SetEscapeHTML(false)`).
Both programs mirror the types and values of `../app/src/main.pion`.
`run_e2e.sh` compares Pion's `enc` output with them byte for byte; CI needs
neither cargo nor go. Regenerate after changing a case:

    (cd rust && CARGO_TARGET_DIR=<a target dir outside the tree> cargo run --release -q > ../serde.enc.txt)
    (cd rust && CARGO_TARGET_DIR=<a target dir outside the tree> cargo run --release -q -- dec > ../serde.dec.txt)
    (cd rust && CARGO_TARGET_DIR=<a target dir outside the tree> cargo run --release -q -- floats > ../serde.floats.txt)
    (cd go && go run . > ../go.enc.txt && go run . dec > ../go.dec.txt)

Where the outputs are declared identical:

- serde_json: every encode case (structs with `rename` / `default` / `skip`,
  externally tagged enums with and without payloads, recursive and generic
  types, `Option`, nested arrays, `Map[String, V]` (keys in byte order, as
  `BTreeMap`), tuples, `Char`, `UInt64` max, `Int8`) except the doubles
  (`f_*`). Pion writes a double as `Double::to_string` (+ `.0`), which differs
  from ryu in a few layouts (see below), so `run_e2e.sh` compares the `f_*`
  ids with Pion's own output in `../expected.enc.floats.txt`.
- Go: structs, strings (escapes, non-ASCII, control characters), integers,
  `Option` as pointers, arrays and non-integral doubles in `[1e-4, 1e15)`.
  Go writes integral doubles without `.0`, uses `e+21` / `e-07` style
  exponents, has no enums, tuples or `char`, and escapes `<>&` and U+2028/2029
  unless `SetEscapeHTML(false)`: those cases are not in `go.enc.txt`.

The decode files record how the two libraries treat the error cases of
`../expected.dec.txt`; SPEC §7 has the comparison table (missing field, `null`,
duplicate keys, ranges, invalid UTF-8, depth).

`serde.floats.txt` is the float corpus: every normal power of two, the five
doubles around each power of ten and 9.999999999999999e±k, range and integer
boundaries, and 2,000 seeded random bit patterns (7,883 values, 7,785 of them
normal). The fixture's `floats` mode fails unless every value round-trips
through Pion's text and every serde text parses back to the same bits; it
reports how many normal values Pion writes byte-for-byte as serde_json
(`run_e2e.sh` requires at least 7,663 / 7,785, 98.43%) and prints a `differs`
line for each of the others. They fall into three kinds, one value of each is
pinned by `run_e2e.sh`:

- 46 powers of two, where the asymmetric rounding interval makes `%.17g`
  print 17 digits while ryu finds 16 (`7.1202363472230444e-307`);
- 52 exponents that `%g` pads to two digits (`1.862645149230957e-09`, serde
  `e-9`);
- 24 values on the other side of a decimal / exponent switch point: `%g`
  uses an exponent below 1e-4 and when the decimal exponent reaches the
  precision it settled on (15-17 digits), ryu below 1e-5 and from 1e16
  (`1.52587890625e-05`, serde `0.0000152587890625`; `1e+15`, serde
  `1000000000000000.0`; `18014398509481984.0`, serde `1.8014398509481984e+16`).

Subnormals are not compared: Pion keeps the 15-17 `%g` digits
(`4.94065645841247e-324`, ryu `5e-324`), which round-trip.
