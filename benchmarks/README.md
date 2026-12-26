# `Pion` Multi-Language Benchmark Suite

Objective, checksum-verified, one-command reproducible benchmarks comparing **`Pion`** against **C (`clang -O2`)**, **MoonBit (`moon build --target native --release`)**, **Zig (`zig build-exe -OReleaseFast`)**, **Rust (`rustc -O` / `cargo build --release`)**, and **Go (`go build`)**.

- **Core headline benchmarks (V2 compile, execution speed, Agent-in-the-Loop)**: summarized in the root [`README.md`](../README.md#core-benchmarks).
- **Machine-readable results**: [`results/`](results) (what the website reads; see [Result files](#result-files)).
- **Full Agent-in-the-Loop report**: [`agent_eval/SUMMARY.md`](agent_eval/SUMMARY.md).
- **`related_post_gen` suite (6 Pion variants vs Rust / Go / C++ / MoonBit / Node.js)**: [`related_post_gen/README.md`](related_post_gen/README.md).
- **CLI startup and parsing (Pion vs C / Zig / Rust `clap` + `lexopt` / Go `flag` + `cobra`)**: [`cli_rosetta/RESULTS.md`](cli_rosetta/RESULTS.md).

---

## In short

How fast is the code Pion compiles, measured on 2026-12-10 with compiler `main@558855c`. Everything below this section is the detail behind these lines, including where Pion is slower.

- **Against C, Pion is in the same class, not at the same speed.** On seven classic kernels with identical output, Pion takes 0.97× to 1.42× of C's time on an older server processor and 0.80× to 1.22× on a current desktop one (below 1.00× Pion is faster):

<!-- bench-table:classic-vs-c -->
| Benchmark | C ms (Xeon 2.2 GHz, clang 18) | Pion ms | Pion / C | C ms (Ryzen 7 7700, clang 19) | Pion ms | Pion / C |
|---|---:|---:|---:|---:|---:|---:|
| `nbody` | 429.66 | 610.22 | 1.42× | 198.92 | 242.13 | 1.22× |
| `binarytrees` | 415.50 | 402.52 | **0.97×** | 152.69 | 122.18 | **0.80×** |
| `spectralnorm` | 227.10 | 261.32 | 1.15× | 139.92 | 140.33 | 1.00× |
| `fannkuchredux` | 260.14 | 344.21 | 1.32× | 149.88 | 136.69 | **0.91×** |
| `mandelbrot_1t` | 1,710.13 | 1,911.84 | 1.12× | 672.68 | 655.11 | **0.97×** |
| `mandelbrot_4t` | 649.27 | 707.39 | 1.09× | 298.57 | 288.99 | **0.97×** |
| `hashmap_str` | 632.20 | 699.06 | 1.11× | 333.82 | 359.59 | 1.08× |
| `hello_startup` | 0.72 | 0.75 | 1.04× | 0.37 | 0.41 | 1.11× |
> **Historical**: `classic.linux-x86_64.json` — recorded before workload_hashes tracking; rerun benchmark suite to bind source hashes.
> **Historical**: `classic.linux-x86_64.zen4.json` — recorded before workload_hashes tracking; rerun benchmark suite to bind source hashes.
<!-- /bench-table -->

- **Building seven libraries ported from Rust, with their tests, is 28× faster than `cargo` and leaves 275× less on disk** (`cargo` with each upstream repository's own test dependencies; on `semver`, with the same tests and no dependency on either side, 5.3× and 132×). On run time, the one pair whose two libraries do the same work is `semver` ([Build and test loop](#build-and-test-loop)).
- **A Pion program starts and exits in 0.75 ms**, like C (0.72 ms); Go takes 1.24 ms. There is no garbage collector: memory is reference-counted and freed as it goes.
- **Libraries written in Pion are in the same class as the native ones people already use.** Of the 11 packages measured against Rust, C and Go implementations, 9 have like-for-like comparisons (both sides do the same work and print the same output); in the 22 of those comparisons whose runs last at least 100 ms Pion is faster in 14, within 5% in 3 and slower in 5: from 0.14× of the other's time (full-text search against SQLite FTS5, an in-memory index against a database engine's) to 1.80× (TeX math against Rust `math-core`) ([table](#4-libraries-against-native-implementations-sh-scriptsbench-packagessh)).
- **Where Pion is slower.** `nbody` (1.42× of C's time) and `fannkuchredux` (1.32×) on the older processor; formatting and parsing floating-point JSON (21.6× slower than `serde_json`); image decoding against C with hand-written SIMD (libwebp is 2.1–4.1× faster); `texmath` (1.8× of `math-core`'s time), GIF stills (1.37× of Go's), Markdown to HTML (1.08× of `pulldown-cmark`'s). The compiler does no automatic SIMD vectorization.
- **Where Pion is faster.** The allocation-heavy `binarytrees` on both processors, SQL parsing (0.28× of `sqlparser`'s time, 0.40× when `sqlparser` is given mimalloc), Unicode segmentation (0.25–0.53×, where the Rust library does more work: [why](#build-and-test-loop)), JSON5 (0.69–0.87×), HTML sanitizing (0.70×), and building itself: [compile times](../README.md#core-benchmarks) are in the root README.
- **Small and light.** The HTTP server example is a 142 KB binary that serves 329,171 requests/s in 3.0 MB of memory. The same service in Rust is faster (347,738 requests/s) with a 1.12 MB binary and 16.6 MB of memory; in Go, 155,547 requests/s, 6.43 MB and 41.3 MB.

How the numbers are produced, and the rules a new one has to follow, are under [Rules for a published number](#rules-for-a-published-number); the raw results are in [`results/`](results).

---

## Build and test loop

What an agent waits for in a CI run: build a library and run its test suite, from a clean checkout (scripts in [`ci_loop/`](ci_loop)).
Measured on 2026-12-11 with the compiler pion-packages' CI pins (`5b57c979`), pion-packages `9150604` (the two `semver`-only tables: `39b73516`, `semver` 0.2.0), Rust 1.100.1, Go 1.27.3, on an otherwise idle cloud VM (Intel Xeon 2.20 GHz, 12 vCPUs).
Dependencies are downloaded before the clock starts; "empty cache" means no build products at all (`target/`, `GOCACHE` or Pion's cache).

**Building: 28× faster, 275× less on disk.** Over the seven libraries ported from Rust, building each library and its tests from an empty cache, without running them, takes 2.67 s in total with `pionc test --no-run` and 75.95 s with each upstream repository's own `cargo test --no-run`; the build products left behind are 9.61 MB against 2638.64 MB.
Each side builds what its repository needs to run its tests: `cargo` builds the library, its dependencies, the upstream test- and benchmark-only dev-dependencies (`criterion`, `quickcheck` and others) and the test binaries, with the default debug info; Pion's packages have no dependencies.
Without debug info `cargo` leaves 1268.64 MB (132×). `semver`, below, is the one library measured with the same tests and no extra dependency on either side: 5.3× faster to build, 132× smaller (38× without debug info).
The "Build + run tests" and "After a one-line change" columns also run the two test suites, which differ in size (third column), so they are not a like-for-like comparison.

**Seven libraries ported from Rust**, each with the upstream repository's own `cargo test` (all its dev-dependencies) against `pionc test`; the Go row is a separate comparison:

<!-- bench-table:ci-loop -->
| Package | Against | Tests (Pion / its) | Build tests only | Build + run tests | After a one-line change | Build products |
|---|---|---:|---:|---:|---:|---:|
| `semver` | `semver` 1.0.28 | 36 / 38 | 140 ms / 13.01 s | 143 ms / 13.19 s | 126 ms / 548 ms | 406.5 KB / 295.56 MB |
| `url` | `url` 2.5.9 | 52 / 138 | 392 ms / 10.55 s | 397 ms / 12.18 s | 382 ms / 2.02 s | 1.79 MB / 245.26 MB |
| `toml` | `toml` 1.2.2 | 733 / 1445 | 270 ms / 15.75 s | 281 ms / 17.06 s | 264 ms / 3.14 s | 1.35 MB / 765.54 MB |
| `markdown` | `pulldown-cmark` 0.13.1 | 751 / 1255 | 654 ms / 7.16 s | 1.99 s / 7.51 s | 1.96 s / 1.70 s | 3.17 MB / 382.55 MB |
| `unicode_segment` | `unicode-segmentation` 1.12.0 | 19 / 37 | 766 ms / 15.31 s | 11.57 s / 15.54 s | 11.54 s / 936 ms | 1.72 MB / 382.58 MB |
| `csv` | `csv` 1.4.0 (cargo 1.98.1) | 28 / 321 | 251 ms / 8.18 s | 259 ms / 11.34 s | 240 ms / 3.96 s | 646.2 KB / 430.44 MB |
| `glob` | `globset` 0.4.18 | 188 / 284 | 197 ms / 5.97 s | 202 ms / 6.24 s | 186 ms / 893 ms | 570.6 KB / 136.71 MB |
| `toml` | Go `BurntSushi/toml` v1.4.0 (`go test`) | 733 / 2471 | 270 ms / 8.09 s | 281 ms / 8.36 s | 264 ms / 1.43 s | 1.35 MB / 76.01 MB |
| **Total, the 7 Rust libraries** |  |  | 2.67 s / 75.95 s | 14.84 s / 83.07 s | 14.70 s / 13.20 s | 9.61 MB / 2638.64 MB |
| Total without `unicode_segment` |  |  | 1.90 s / 60.63 s | 3.27 s / 67.53 s | 3.16 s / 12.26 s | 7.89 MB / 2256.05 MB |
> **Historical**: `ci-loop.linux-x86_64.json` — recorded before workload_hashes tracking; rerun benchmark suite to bind source hashes.
<!-- /bench-table -->

- Most of `cargo`'s time is compiling dependencies: the test-only ones (`criterion`, `quickcheck`, `snapbox`, `serde_json`) dominate `semver`, `unicode_segment` and `toml`; `url` and `glob` need large runtime ones (`idna`/`icu_*`, the `regex` crates). Pion's packages have none.
- The test suites differ in size (third column), and `markdown`'s is smaller because the package lacks several of `pulldown-cmark`'s extensions (footnotes, math, definition lists, heading attributes, wikilinks): it passes 954 of `pulldown-cmark`'s own 1,148 tests.
- `unicode_segment`'s Pion suite has a test over all 1,114,112 code points that upstream does not have: it runs for about 11 s each time, which is why "After a one-line change" for the seven together is slower with Pion. The total without that package is the last row. `markdown` is slower after a one-line change too: with nothing changed, running its Pion tests takes 1.36 s, `pulldown-cmark`'s 0.56 s.
- Pion's cache grows with every edit (about 0.6 MB per change of `glob`, 29 MB after 50) until its LRU limit (`PION_CACHE_MAX_MB`, 2048 by default) or `pionc cache prune` evicts it; `target/` stays the same size.

**Running: `semver` is the one like-for-like comparison.** Each side's benchmark program is built in release mode (`pionc build --release`, the default `cargo build --release` profile), both read the same input and print byte-identical output, and the time is the wall time of the whole run, median of 7 rounds.
Only in `semver` do the two libraries do the same work (Pion's package is a port of `dtolnay/semver`; the measurement is of `semver` 0.2.0, after its `val struct` fix):

<!-- bench-table:ci-loop-run -->
| Pion / Rust library | Workload | Pion (`--release`) | Rust (`--release`) | Rust time / Pion time |
|---|---|---:|---:|---:|
| `semver` 0.2.0 / `semver` 1.0.28 | parse 20,000 versions, sort them, print them; 40 times | 514 ms | 283 ms | 0.55× |
| `semver` 0.2.0 / `semver` 1.0.28 | match 2,000 requirements against 500 versions; 25 times | 656 ms | 283 ms | 0.43× |
| `semver` 0.2.0 / `semver` 1.0.28 | parse, match and print 20,000 requirements of 32 comparators; 4 times | 520 ms | 535 ms | 1.03× |
| `semver` 0.2.0 / `semver` 1.0.28 | reject 100,000 invalid inputs with both parsers; 10 times | 378 ms | 385 ms | 1.02× |
> **Historical**: `ci-loop.linux-x86_64.json` — recorded before workload_hashes tracking; rerun benchmark suite to bind source hashes.
<!-- /bench-table -->

`toml`, `glob` and `unicode_segment` run faster in Pion, but not because Pion's code is faster: the Rust libraries do more work, by design.

<!-- bench-table:ci-loop-run-design -->
| Pion / Rust library | Workload | Pion (`--release`) | Rust (`--release`) | Rust time / Pion time |
|---|---|---:|---:|---:|
| `toml` / `toml` 1.2.2 | parse a 150 KB configuration file; 150 times | 377 ms | 719 ms | 1.91× |
| `glob` / `globset` 0.4.22 | match 50,000 paths against a set of 80 rules; 20 times | 312 ms | 840 ms | 2.69× |
| `unicode_segment` / `unicode-segmentation` 1.12.0 | graphemes, words and sentences of a multilingual text; 400 times | 563 ms | 1.00 s | 1.78× |
| `unicode_segment` / `unicode-segmentation` 1.12.0 | graphemes, words and sentences of a technical text; 400 times | 372 ms | 1.49 s | 3.99× |
> **Historical**: `ci-loop.linux-x86_64.json` — recorded before workload_hashes tracking; rerun benchmark suite to bind source hashes.
<!-- /bench-table -->

Each Rust program was re-run with that work split apart (`why` in the results file; on a build station rather than the VM, so compare within a line only; it says where the time goes, it is not a speed ranking):
- `glob`: `globset` compiles every wildcard rule into one regex set and reports all the rules a path matches, so it cannot stop at the first match. Run one kind of rule at a time, Rust is faster on the simple kinds (extensions 0.085 s against Pion's 0.106 s, `**/name` 0.087 s against 0.101 s, literal paths 0.032 s against 0.065 s) and slower on the wildcard ones (0.130 s against 0.079 s for `dir/**`, 0.212 s against 0.130 s for the rest).
- `toml`: `toml::from_str` first builds a tree that keeps every value's source position, for error messages, then converts it through `serde`. Its `serde`-free parser `DeTable::parse` alone takes 0.21 s where `from_str` takes 0.31 s; Pion's parser, which builds a plain tree, takes 0.13 s.
- `unicode_segment`: `unicode-segmentation` walks text through a general cursor that also goes backwards and takes chunked input, and finds word and sentence categories by a cached range and a binary search; Pion's segmenter only goes forwards, indexes its tables directly and has an ASCII loop. On the technical text each of Rust's four passes takes 0.127–0.174 s, all four together in Pion 0.13 s; the more ASCII, the larger the gap.

`url`, `csv` and `markdown` are not compared on run time: their two libraries do not do the same work either (in the correctness audits Pion's `url` gets 74 of 110,754 inputs wrong, `csv` differs from `rust-csv` on trimming, comment lines, record positions and which error it reports first, and `markdown` lacks several of `pulldown-cmark`'s extensions); their numbers are in `same_program` in the results file.

**One library, the same tests on both sides.** `semver` is the fairest pair: Pion's package is a port of `dtolnay/semver` 1.0.28 with its test files, neither side has a dependency, and the two give identical results on 166,458 differential inputs.
Upstream's benchmark-only dev-dependency (`criterion` and the 42 crates under it) is removed so that `cargo test` builds the library and its tests and nothing else:

<!-- bench-table:ci-loop-semver -->
| `semver`, same tests | Pion | `cargo test` | cargo / Pion |
|---|---:|---:|---:|
| Build and run the tests, empty cache | 132 ms | 922 ms | 7.0× |
| The same after a one-line change | 129 ms | 474 ms | 3.7× |
| Build the tests only, empty cache | 129 ms | 688 ms | 5.3× |
| Build products left on disk | 408.8 KB | 52.67 MB | 132× |
> **Historical**: `ci-loop.linux-x86_64.json` — recorded before workload_hashes tracking; rerun benchmark suite to bind source hashes.
<!-- /bench-table -->

The results file also holds 1, 5 and 10 working directories of these libraries built side by side, the full pion-packages CI gate with an empty and a warm cache, each package's correctness audit against its upstream, the crate counts and the source sizes.

---

## Execution Speed (2026-12-10, compiler `main@558855c`)

Measured on an idle 12-vCPU cloud VM: **Intel Xeon 2.20 GHz, Linux 6.6 x86_64**, nothing else running (1-min load 1.3–1.5 outside the benchmark's own threads).
Toolchains: C Ubuntu clang 18.1.3 (`-O2 -ffp-contract=off`), MoonBit `0.1.20261207`, Zig `0.17.1`, Rust `1.100.0`, Go `1.27.3`, Pion `pionc 0.1.0` (`build --release`, `abi pionc-v0.41`).
Every benchmark runs its languages in turn within each round.
The kernel tables show each program's fastest round: other work on a host can only add time, so the fastest round is the figure that repeats; the median and the slowest round are listed beside it.

### 1. Classic kernels (`sh scripts/bench.sh`)

Fastest round, wall ms (median / slowest), of 1 warmup + 15 timed rounds; bit-for-bit identical output across all 6 languages. Fastest per row in **bold**.

<!-- bench-table:classic-full -->
| Benchmark | C (`-O2`) | MoonBit | Zig (`-OReleaseFast`) | Rust (`-O`) | Go | **Pion** |
|---|---:|---:|---:|---:|---:|---:|
| `nbody` | 429.66 (439.23 / 457.06) | 578.35 (585.64 / 604.79) | **223.95** (231.04 / 233.61) | 355.51 (376.64 / 391.08) | 559.55 (581.34 / 607.26) | 610.22 (630.79 / 674.33) |
| `binarytrees` | 415.50 (417.74 / 426.35) | **332.38** (334.77 / 338.34) | 439.14 (442.09 / 447.48) | 449.15 (450.85 / 455.08) | 439.66 (447.46 / 475.27) | 402.52 (403.92 / 414.80) |
| `spectralnorm` | 227.10 (227.62 / 230.55) | 237.93 (238.89 / 241.25) | **226.15** (226.44 / 229.95) | 248.94 (249.63 / 256.29) | 319.33 (320.76 / 326.41) | 261.32 (261.68 / 263.95) |
| `fannkuchredux` | 260.14 (260.47 / 264.46) | 398.14 (399.88 / 406.46) | **247.21** (248.00 / 249.75) | 308.36 (309.50 / 322.80) | 282.87 (283.41 / 284.98) | 344.21 (345.21 / 348.66) |
| `mandelbrot_1t` | 1,710.13 (1,711.83 / 1,715.81) | **1,660.35** (1,662.76 / 1,669.11) | 1,720.06 (1,722.59 / 1,731.78) | 1,689.66 (1,692.10 / 1,698.99) | 1,767.66 (1,770.09 / 1,780.58) | 1,911.84 (1,914.09 / 1,919.08) |
| `mandelbrot_4t` | 649.27 (650.37 / 658.86) | N/A (1T) | 645.32 (646.70 / 649.04) | **640.45** (641.10 / 647.50) | 670.01 (670.99 / 673.23) | 707.39 (708.09 / 708.66) |
| `hashmap_str` | 632.20 (642.68 / 662.12) | 764.56 (775.72 / 793.80) | **371.88** (380.44 / 393.41) | 712.20 (724.11 / 747.33) | 620.70 (625.79 / 682.98) | 699.06 (714.85 / 744.28) |
| `hello_startup` | **0.72** (0.75 / 0.77) | **0.72** (0.76 / 0.79) | 0.73 (0.77 / 0.85) | 0.82 (0.86 / 0.89) | 1.24 (1.35 / 1.39) | 0.75 (0.77 / 0.80) |
> **Historical**: `classic.linux-x86_64.json` — recorded before workload_hashes tracking; rerun benchmark suite to bind source hashes.
<!-- /bench-table -->

Where Pion stands on this host: 9–15% slower than C on `spectralnorm`, both `mandelbrot` rows and `hashmap_str`, 32% slower on `fannkuchredux`, 42% slower on `nbody`, and 3% faster than C on the allocation-heavy `binarytrees` (its built-in small-object allocator against `malloc`/`free`).
It leads no row: Zig is 2.7× faster on `nbody` and 1.9× faster on `hashmap_str`, MoonBit 1.2× faster on `binarytrees`.
A Pion process starts and exits in 0.75 ms, like C and Zig; Go takes 1.24 ms.

**A second host.** How far Pion is from C depends on the processor and the C compiler, so the same sources were timed with the same Pion compiler on an **AMD Ryzen 7 7700** (Linux 6.12, Debian clang 19.1.7; [`results/classic.linux-x86_64.zen4.json`](results/classic.linux-x86_64.zen4.json)).
That host is shared (1-min load 5–6 during the run), so only the fastest of its 15 rounds is used. Below 1.00× Pion is the faster one:

<!-- bench-table:classic-vs-c -->
| Benchmark | C ms (Xeon 2.2 GHz, clang 18) | Pion ms | Pion / C | C ms (Ryzen 7 7700, clang 19) | Pion ms | Pion / C |
|---|---:|---:|---:|---:|---:|---:|
| `nbody` | 429.66 | 610.22 | 1.42× | 198.92 | 242.13 | 1.22× |
| `binarytrees` | 415.50 | 402.52 | **0.97×** | 152.69 | 122.18 | **0.80×** |
| `spectralnorm` | 227.10 | 261.32 | 1.15× | 139.92 | 140.33 | 1.00× |
| `fannkuchredux` | 260.14 | 344.21 | 1.32× | 149.88 | 136.69 | **0.91×** |
| `mandelbrot_1t` | 1,710.13 | 1,911.84 | 1.12× | 672.68 | 655.11 | **0.97×** |
| `mandelbrot_4t` | 649.27 | 707.39 | 1.09× | 298.57 | 288.99 | **0.97×** |
| `hashmap_str` | 632.20 | 699.06 | 1.11× | 333.82 | 359.59 | 1.08× |
| `hello_startup` | 0.72 | 0.75 | 1.04× | 0.37 | 0.41 | 1.11× |
> **Historical**: `classic.linux-x86_64.json` — recorded before workload_hashes tracking; rerun benchmark suite to bind source hashes.
> **Historical**: `classic.linux-x86_64.zen4.json` — recorded before workload_hashes tracking; rerun benchmark suite to bind source hashes.
<!-- /bench-table -->

On the Ryzen Pion is within 9% of C on five of the seven kernels, 20% faster on `binarytrees` and 22% slower on `nbody`.
`nbody` (an array of references to heap objects where C has inline structs, and no vectorization) and `hashmap_str` are behind C on both hosts; `binarytrees` is ahead on both.

### 2. A service under load (`sh scripts/bench-http-service.sh`)

One JSON key-value HTTP service written three times ([`http_service/README.md`](http_service/README.md)): Pion's [`examples/http_event_server`](../examples/http_event_server), a Rust server on `tokio` + `hyper`, and a Go server on `net/http`.
Load: 1,000 keep-alive connections held open for the whole run, 2,000 requests on each (2 million requests, about 6 s), 4 server workers, 4 client threads; every response is checked and the final `/stats` must match exactly.
1 warmup + 7 timed rounds, median per column. Best per column in **bold**.

<!-- bench-table:http-service -->
| Server | Requests/s (min–max) | P50 (ms) | P99 (ms) | Peak RSS (MB) | Server CPU per request (µs) | Stripped binary | Clean build (ms) |
|---|---:|---:|---:|---:|---:|---:|---:|
| **Pion** (std `http` + `net`, event loop per worker) | 329,171 (292,868–350,930) | 2.261 | **6.339** | **3.00** | **10.77** | **142.2 KB** | **206** |
| Rust (`tokio` + `hyper` 1.x + `serde_json`) | **347,738** (314,759–357,417) | **1.975** | 10.062 | 16.63 | 11.46 | 1.12 MB | 10,047 |
| Go (`net/http` + `encoding/json`) | 155,547 (153,897–158,139) | 6.135 | 11.940 | 41.25 | 25.60 | 6.43 MB | 585 |
> **Historical**: `http-service.linux-x86_64.json` — recorded before workload_hashes tracking; rerun benchmark suite to bind source hashes.
<!-- /bench-table -->

Pion serves 95% of the Rust server's throughput and 2.1× the Go server's, with the lowest P99 and the least CPU per request, 5.5× less memory than Rust and 13.8× less than Go, and a binary 8.1× smaller than Rust's and 46× smaller than Go's.
Rust leads on throughput and median latency.
On the Ryzen 7 7700 the same day (shared host; [`results/http-service.linux-x86_64.zen4.json`](results/http-service.linux-x86_64.zen4.json)) Pion served 92% of Rust's throughput and 1.9× Go's, with the same order in every column except CPU per request, where Pion and Rust tied.
The clean build of the Rust server includes compiling its third-party crates (downloaded beforehand); Go's standard-library build cache is warm; Pion builds from an empty cache.

Peak RSS (MB), median of the rounds:

<!-- bench-table:classic-rss -->
| Benchmark | C (`-O2`) | MoonBit | Zig (`-OReleaseFast`) | Rust (`-O`) | Go | **Pion** |
|---|---:|---:|---:|---:|---:|---:|
| `nbody` | 2.00 | 1.75 | 1.75 | 2.00 | 2.12 | 1.88 |
| `binarytrees` | 9.88 | 9.75 | 9.88 | 10.00 | 12.45 | 21.88 |
| `spectralnorm` | 2.00 | 2.12 | 2.12 | 2.12 | 2.12 | 1.88 |
| `fannkuchredux` | 1.88 | 1.75 | 1.88 | 2.00 | 2.00 | 1.88 |
| `mandelbrot_1t` | 1.88 | 1.75 | 2.00 | 2.00 | 2.00 | 1.88 |
| `mandelbrot_4t` | 2.12 | N/A | 3.00 | 2.25 | 2.00 | 2.12 |
| `hashmap_str` | 60.95 | 61.77 | 45.49 | 65.50 | 62.38 | 66.93 |
| `hello_startup` | 1.62 | 1.62 | 1.50 | 2.00 | 2.00 | 1.75 |
> **Historical**: `classic.linux-x86_64.json` — recorded before workload_hashes tracking; rerun benchmark suite to bind source hashes.
<!-- /bench-table -->

Pion's `binarytrees` nodes cost twice C's memory (a 16-byte object header on every node).

Instructions retired on **Apple M5 Max, macOS arm64** (millions, Apple clang 21.0.0, one round on 2026-12-10), where the outputs were verified identical too.
Wall times are not published for that host this time: its 1-min load was about 100 during the run. Instruction counts do not depend on load:

| Benchmark | C (`-O2`) | MoonBit | Zig (`-OReleaseFast`) | Rust (`-O`) | Go | **Pion** |
|---|---:|---:|---:|---:|---:|---:|
| `nbody` | 2,322 | 3,526 | 2,010 | 2,013 | 3,861 | 4,178 |
| `binarytrees` | 4,217 | 2,532 | 4,366 | 4,413 | 6,156 | 2,608 |
| `spectralnorm` | 1,895 | 2,021 | 1,782 | 1,780 | 2,746 | 1,897 |
| `fannkuchredux` | 1,429 | 1,818 | 759 | 1,308 | 1,303 | 1,708 |
| `mandelbrot_1t` | 6,217 | 6,210 | 6,095 | 5,769 | 7,401 | 6,739 |
| `mandelbrot_4t` | 6,218 | N/A (1T) | 6,096 | 5,765 | 7,395 | 6,746 |
| `hashmap_str` | 3,216 | 2,865 | 1,237 | 4,939 | 2,857 | 2,548 |
| `hello_startup` | 12 | 16 | 13 | 16 | 20 | 14 |

### Work parity

Identical output does not prove identical work, so each kernel's six sources were read side by side.
Until 2026-12-10 the Pion and MoonBit `binarytrees` returned a payload-free `Leaf` at depth 0 and so allocated half the nodes of the other versions; the "2× faster than C" that row used to show was that, not speed.

| Benchmark | Work every version does | Differences that remain |
|---|---|---|
| `nbody` | 5 bodies, 5,000,000 steps, the same operations in the same order, strict IEEE-754 (C `-ffp-contract=off`; Go rounds each product with `float64()` so arm64 cannot fuse a multiply-add) | The bodies are an array of inline structs in C, Zig, Rust and Go, an array of references to heap objects in MoonBit and Pion |
| `binarytrees` | A tree of depth `d` allocates `2^(d+1) - 1` heap nodes, the bottom ones included, and every node is freed (C / Zig `malloc`/`free`, Rust `Box`, Go's collector, MoonBit / Pion reference counting) | Each language's default allocator; nobody uses an arena |
| `spectralnorm` | `N = 2000`, 10 iterations, the same two loops | None found |
| `fannkuchredux` | `N = 10`, the same permutation and flip loops | Array elements are 32-bit in C, Go, MoonBit and Pion, `usize` in Rust and Zig |
| `mandelbrot_1t` / `_4t` | `4000 × 4000`, 50 iterations, one scalar loop, no SIMD in any version | 4 threads: OS threads in C, Zig, Rust and Pion, goroutines in Go; MoonBit has no threads |
| `hashmap_str` | 500,000 inserts, 2,000,000 lookups (half of them misses), 50,000 `key=value;` appends, a hash of the result (run with 500,000 keys: at the sources' default of 100,000 the process lasts 20–40 ms) | Lookup keys never reach the heap in C and Zig (formatted into a stack buffer) or in Go (escape analysis keeps the concatenation on the stack); Rust, MoonBit and Pion allocate a string per lookup. C uses a hand-written open-addressing table, the others their standard map. C, Zig, Rust, MoonBit and Pion free every key and the table before exit; Go exits without collecting |
| `hello_startup` | `exec`, runtime start, one line to stdout, exit | Go prints through `fmt` |

### 3. JSON encode / decode (`sh scripts/bench-derive-json.sh`)

`#derive(Json)` against Rust `serde_json` and Go `encoding/json` ([`derive_json/README.md`](derive_json/README.md)): same data, identical checksum line. Median ms of 1 warmup + 5 runs (each language's runs back to back), same host and day; the script prints these numbers and writes no results file, so this table is transcribed by hand.

| Mode | **Pion** | Rust (`serde_json`) | Go (`encoding/json`) |
|---|---:|---:|---:|
| `encode` (20,000 records × 50) | 996.07 | **223.43** | 802.18 |
| `decode` (the same 2 MB document × 50) | 1,927.83 | **817.61** | 2,192.14 |
| `numbers` (200,000 `Double`s × 10, encode + decode) | 3,680.80 | **170.32** | 640.77 |

Pion decodes records 12% faster than Go and encodes them 24% slower; `serde_json` is 2.4× faster than Pion at decoding and 4.5× at encoding.
Formatting and parsing `Double`s is a real weakness: 21.6× slower than `serde_json` and 5.7× slower than Go.

### 4. Libraries against native implementations (`sh scripts/bench-packages.sh`)

Libraries written in Pion ([`AFK-surf/pion-packages`](https://github.com/AFK-surf/pion-packages)) against the Rust, C and Go implementations people already use, on the same kind of idle VM as above (Intel Xeon 2.20 GHz, 12 vCPUs; `main@558855c`, `pion-packages@e8df8d0`, 2026-12-10).
Each row is two programs given the same input, run in turn for 1 warmup + 9 timed rounds; the times are whole-process wall ms, median round.
The two must print the same output, except where their outputs cannot be compared directly: the five `css` rule-tree rows (the programs print different totals; the package's audit compares the trees) and the three `webp` encode rows (the files differ in size). The `output_check` field of each comparison says which check applied.
The programs are each package's own `bench/` sources; this script only makes the runs long enough (several of the packages' own scripts run for 20–40 ms).
The last column is Pion's time over the other's: below 1.00× Pion is the faster one (in **bold**), and 0.16× is the same as 6.1× faster.

<!-- bench-table:packages -->
| Package | Workload | Against | Pion ms | Its ms | Pion time / its | Also timed (ms) |
|---|---|---|---:|---:|---|---|
| `json5` | parse a 95.6 KB commented JSON5 config into a value tree, 300 times, and walk it | Rust json5 1.3.8 into serde_json::Value (preserve_order), LTO | 343.26 | 500.42 | **0.69×** | — |
| `json5` | parse the same config and serialize it to standard JSON, 200 times | Rust json5 1.3.8 + serde_json 1.0.140 | 320.92 | 398.59 | **0.81×** | — |
| `json5` | 50,000 JSON Pointer lookups + 50,000 seven-operation JSON Patch applications | Rust serde_json pointer + json-patch 4.2.0 | 273.22 | 315.28 | **0.87×** | — |
| `sql` | parse 10 production-style PostgreSQL statements into an AST, 2,000 times | Rust sqlparser 0.53.0 (PostgreSqlDialect), LTO, system allocator | 296.85 | 1,044.89 | **0.28×** | with mimalloc 749.69 |
| `sql` | tokenize a 970 KB SQL script, 10 times | Rust sqlparser 0.53.0 tokenizer | 275.46 | 819.91 | **0.34×** | with mimalloc 660.79 |
| `sql` | parse, print back to SQL, parse again and compare the two ASTs, 10 statements x 1,000 | Rust sqlparser 0.53.0 | 331.65 | 1,111.95 | **0.30×** | with mimalloc 801.52 |
| `fts` | index 10,000 short multilingual documents (620 KB) in memory, then 600 ranked queries (top 20 by BM25) | SQLite 3.45.1 FTS5 (C, the system library), :memory:, ORDER BY bm25() | 99.42 | 606.75 | **0.16×** | `ORDER BY rank` 855.19 |
| `fts` | the same index build, then 30 queries (index-dominated; runs 30-70 ms, too short to rank on its own) | SQLite 3.45.1 FTS5 | 30.91 | 71.40 | **0.43×** | `ORDER BY rank` 83.84 |
| `fts` | the same index build, then 3,000 queries | SQLite 3.45.1 FTS5 | 388.29 | 2,848.95 | **0.14×** | `ORDER BY rank` 4,088.29 |
| `fts` | index 100,000 documents (6.2 MB), then 30 queries | SQLite 3.45.1 FTS5 | 283.92 | 741.01 | **0.38×** | `ORDER BY rank` 887.04 |
| `fts` | index 100,000 documents, then 600 queries | SQLite 3.45.1 FTS5 | 918.03 | 6,072.41 | **0.15×** | `ORDER BY rank` 8,996.62 |
| `markdown` | render a 25 MB GitHub-flavored Markdown document to HTML | Rust pulldown-cmark 0.13, thin LTO | 505.61 | 468.16 | 1.08× | — |
| `wgsl` | compile 3 WGSL shaders (5 KB: PBR vertex + fragment, compute reduction, particles) to MSL and GLSL, 2,800 compiles | Rust naga 24.0.0: parse to IR, Validator with all flags, MSL and GLSL writers | 878.70 | 1,007.90 | **0.87×** (not the same work) | — |
| `texmath` | render 61 formulas both libraries support to MathML, 1,000 times | Rust math-core 0.9.0 | 545.50 | 303.46 | 1.80× | — |
| `texmath` | render 500 formulas to MathML, 100 times | KaTeX 0.19.1 on Node.js 24 (JavaScript, not a native implementation) | 583.33 | 3,173.15 | **0.18×** (not a native counterpart) | — |
| `unicode_segment` | grapheme, word, Unicode-word and sentence boundaries of a 34 KB multilingual text, 400 passes of each | Rust unicode-segmentation 1.12.0, LTO | 516.60 | 977.26 | **0.53×** | — |
| `unicode_segment` | the same four passes over a 31 KB technical text (dense punctuation and numbers), 400 times | Rust unicode-segmentation 1.12.0 | 378.09 | 1,486.86 | **0.25×** | — |
| `html` | parse an HTML5 document into a tree and walk it (elements, links, text), 20 times | Rust scraper 0.22 (html5ever); Go golang.org/x/net/html also timed | 394.39 | 395.72 | 1.00× | Go `x/net/html` 236.24 |
| `html` | parse one document, then run 5 CSS selectors 50 times each | Rust scraper 0.22 (selectors, as in Servo) | 110.03 | 135.41 | **0.81×** | — |
| `html` | sanitize user-generated HTML with scripts and event handlers, 20 times | Rust ammonia 4.0.0 | 736.64 | 1,045.57 | **0.70×** | — |
| `gif` | decode a 512x512 GIF to RGBA, 180 times | Go image/gif (standard library) | 754.09 | 549.66 | 1.37× | — |
| `gif` | decode and composite a 24-frame 256x256 animation (4 disposal modes, transparency), 90 times | Go image/gif | 582.01 | 600.05 | **0.97×** | — |
| `webp` | decode a lossless 512x512 WebP to RGBA, 30 times | Go golang.org/x/image/webp; libwebp (C) also timed where its pixels are identical | 378.61 | 340.04 | 1.11× | libwebp (C) 179.24 |
| `webp` | decode a lossy 512x512 WebP to RGBA, 30 times | Go golang.org/x/image/webp | 391.54 | 359.25 | 1.09× | libwebp (C), different pixels 94.97 |
| `webp` | decode a lossy 512x512 WebP with an alpha plane to RGBA, 30 times | Go golang.org/x/image/webp | 452.90 | 475.36 | **0.95×** | libwebp (C), different pixels 159.71 |
| `webp` | encode a 512x512 RGBA image to lossless WebP, 10 times | libwebp (C), lossless method 4 (its default effort) | 438.51 | 2,438.80 | **0.18×** (not the same work) | — |
| `webp` | encode a 512x512 RGBA image to lossless WebP, 10 times | libwebp (C), lossless method 0 | 439.64 | 209.91 | 2.09× (not the same work) | — |
| `webp` | encode a 512x512 RGBA image to lossless WebP, 10 times | libwebp (C), lossless method 6 | 440.12 | 2,921.97 | **0.15×** (not the same work) | — |
| `css` | parse a 2.1 MB design-system stylesheet into a rule tree, 10 times | an owned rule tree of the same shape built on Rust cssparser 0.35.0 (the tokenizer and rule parser of Servo / Firefox), LTO | 266.93 | 395.18 | **0.68×** | — |
| `css` | count the tokens of a 2.1 MB design-system stylesheet, 10 times | a token walk over Rust cssparser 0.35.0 | 132.89 | 149.73 | **0.89×** (not the same work) | — |
| `css` | parse a 1.8 MB stylesheet of color declarations into a rule tree, 10 times | an owned rule tree of the same shape built on Rust cssparser 0.35.0 (the tokenizer and rule parser of Servo / Firefox), LTO | 258.65 | 473.28 | **0.55×** | — |
| `css` | count the tokens of a 1.8 MB stylesheet of color declarations, 10 times | a token walk over Rust cssparser 0.35.0 | 122.84 | 191.65 | **0.64×** (not the same work) | — |
| `css` | parse a 1.3 MB stylesheet of long selector lists into a rule tree, 10 times | an owned rule tree of the same shape built on Rust cssparser 0.35.0 (the tokenizer and rule parser of Servo / Firefox), LTO | 99.04 | 202.76 | **0.49×** | — |
| `css` | parse a 1.7 MB stylesheet nested 4 levels deep into a rule tree, 10 times | an owned rule tree of the same shape built on Rust cssparser 0.35.0 (the tokenizer and rule parser of Servo / Firefox), LTO | 535.49 | 716.38 | **0.75×** | — |
| `css` | count the tokens of a 1.7 MB stylesheet nested 4 levels deep, 10 times | a token walk over Rust cssparser 0.35.0 | 116.58 | 228.67 | **0.51×** (not the same work) | — |
| `css` | parse a 2.0 MB stylesheet of custom properties into a rule tree, 10 times | an owned rule tree of the same shape built on Rust cssparser 0.35.0 (the tokenizer and rule parser of Servo / Firefox), LTO | 262.01 | 450.92 | **0.58×** | — |
| `css` | count the tokens of a 2.0 MB stylesheet of custom properties, 10 times | a token walk over Rust cssparser 0.35.0 | 138.39 | 129.55 | 1.07× (not the same work) | — |
> **Historical**: `packages.linux-x86_64.json` — recorded before workload_hashes tracking; rerun benchmark suite to bind source hashes.
<!-- /bench-table -->

What this shows: on the comparisons where both sides do the same work, Pion's libraries are in the same class as the native ones, ahead on some and behind on others.

- Ahead: `fts` against SQLite FTS5 (6.1–7.3× faster on query-heavy runs, 2.3–2.6× on index-heavy ones; an in-memory index against a database engine's), `sql` against `sqlparser` (3.0–3.5× faster, 2.4–2.5× when `sqlparser` is given mimalloc), `unicode_segment` (1.9–3.9×), `json5` (1.15–1.46×), `html` selector queries and sanitizing (1.2× and 1.4×), `css` rule trees (1.3–2.1×, against a tree written for the comparison).
- Level: `html` parsing against `html5ever` (1.00×), `gif` animation and lossy-with-alpha `webp` against Go's decoders (1.03×, 1.05×).
- Behind: `markdown` to HTML against `pulldown-cmark` (8% more time), `webp` against Go's decoder (9–11% more time on two of three images), `gif` stills against Go's (37% more time), `texmath` against `math-core` (1.8× the time), and image decoding against C with hand-written SIMD: libwebp decodes the lossless image 2.1× faster than Pion and the lossy ones 2.8–4.1× faster (its pixels differ on those).
- Not the same work, so not a ranking: `wgsl` against `naga` (naga lowers to an IR and validates more), the `css` token counts (Pion counts without building tokens), `texmath` against KaTeX (JavaScript on Node; kept for the byte-identical MathML), and lossless `webp` encoding, which trades time for size: Pion encodes the test image 10 times in 0.44 s and writes 191,658 B, libwebp's fastest method takes 0.21 s and writes 318,536 B, its default method 2.44 s and 169,396 B.

What each pair does differently is written per comparison in the `parity` field of [`results/packages.linux-x86_64.json`](results/packages.linux-x86_64.json) (source: [`packages/assemble.py`](packages/assemble.py)).

---

## V2 Short-Process Workloads (`sh scripts/bench-v2-exec.sh`)

`json_query`, `bytecode_vm` and `mt_log_pipeline` are whole programs that read an input, compute and exit in **30–50 ms**.
Their peak RSS and binary sizes are sound; their wall times are **not a ranking of execution speed** and are no longer in the root README:

- A process that lives for 40 ms never runs Go's collector, so Go allocates and never frees while C, Zig, Rust and Pion pay for every free. That is how Go comes out ahead of C here.
- Process start, reading an 11–17 MB input and page faults are a large part of 40 ms.
- The C `mt_log_pipeline` hand-rolls its channel from a mutex and two condition variables.

Last measured on Apple M5 Max (18 cores), Darwin 27.0.0 arm64, `main@6948ac1`, 2026-12-09 (1 warmup + 5 runs, median; checksums identical across all 6 languages and `1T == 4T`):

| Median ms (Peak RSS MB) | C (`-O2`) | MoonBit | Zig | Rust | Go | **Pion (`pionc2`)** |
|---|---:|---:|---:|---:|---:|---:|
| `json_query` (11.6 MB JSON) | 47.05 (77.0) | 68.59 (93.0) | 46.94 (81.8) | 41.56 (67.6) | 50.01 (106.9) | 50.52 (108.5) |
| `bytecode_vm` | 51.79 (2.6) | 56.42 (2.9) | 45.67 (2.7) | 49.52 (2.8) | 42.02 (10.3) | 41.51 (2.6) |
| `mt_log_pipeline_1t` (17.5 MB log) | 47.38 (18.7) | 72.10 (19.1) | 46.69 (18.7) | 47.34 (19.0) | 35.54 (39.6) | 46.21 (18.9) |
| `mt_log_pipeline_4t` | 39.68 (18.8) | N/A (1T) | 40.63 (18.9) | 40.66 (19.1) | 25.85 (41.8) | 32.73 (19.6) |
| 3 binaries total (stripped) | **101.1 KB** | 739.5 KB | 493.2 KB | 1.11 MB | 6.83 MB | 218.7 KB |

---

## Compile Speed (10,000 LOC / 20 Packages) & Binary Sizes (`sh scripts/bench.sh`)

Same Linux x86_64 host and run as the classic kernels above (single cold build and single 1-line edit per language; the 50k-LOC suite in the root README is the headline compile benchmark and includes Go).
Checksums identical across the 5 languages (`cold = 796114417`, `incr = 688976608`). Best per column in **bold**.

<!-- bench-table:compile-10k -->
| Language | Cold (ms) | 1-Line Body Edit (ms) | Worktree Cache | Global CAS | `hello` (def / strip) | 6-Bench Total (def / strip) |
|---|---:|---:|---:|---:|---:|---:|
| C (`make -j8`) | 816.44 | 253.33 | 0.33 MB | 0 | 15.6 / 14.2 KB | 95.6 / 85.5 KB |
| MoonBit | 2,045.81 | 1,614.20 | 4.96 MB | 0 | 475.6 / 292.1 KB | 2.81 / 1.73 MB |
| Zig | 5,219.81 | 523.43 | 1.10 MB | 0 | 130.6 / 8.8 KB | 14.06 / 1.80 MB |
| Rust (`cargo`) | 1,057.29 | 848.71 | 2.78 MB | 0 | 4.28 MB / 329.3 KB | 25.86 / 2.05 MB |
| Go | — | — | — | — | 2.26 / 1.46 MB | 13.72 / 8.91 MB |
| **Pion** | **139.60** | **71.98** | **0.00 MB** | 658.0 KB | 41.9 / 34.2 KB | 263.1 / 213.0 KB |
> **Historical**: `classic.linux-x86_64.json` — recorded before workload_hashes tracking; rerun benchmark suite to bind source hashes.
<!-- /bench-table -->

---

## Dogfood Applications (Linux x86_64)

Sizes and the two HTTP servers' rows are from the VM run above (`main@558855c`, 2026-12-10); `pion_station`'s load figures and peak RSS are from an AMD Ryzen 7 7700 run the same day. Peak RSS is the server process's own (`wait4` in a small C launcher).
The figures published before 2026-12-10 (10.85 / 10.86 MB for all three servers) were the RSS of the Python wrapper that launched them.

| Application | Workload & Gate | Throughput / Latency | Peak RSS | Binary (stripped) |
|---|---|---|---|---|
| `examples/http_event_server` | 1,000 open keep-alive conns × 2,000 reqs = 2,000,000 reqs on 4 `epoll` workers, 0 errors, exact `/stats` | 329,171 QPS · P50 2.261 ms · P99 6.339 ms ([vs Rust and Go](#2-a-service-under-load-sh-scriptsbench-http-servicesh)) | 3.00 MB | 142.2 KB |
| `examples/http_kv_service` | 8 clients × 500 = 4,000 reqs (keep-alive and 1 request per connection), 0 errors, exact `/stats` | functional gate (the run lasts 28–65 ms: too short to quote a rate) | 2.38 MB | 122.2 KB |
| `examples/https_server` | TLS 1.3/1.2 self-test (4 concurrent Pion clients) + Python `ssl` + `curl` + wrong-host/bad-cert rejection | functional gate | — | 150.3 KB |
| `examples/sqlite_indexer` | Pure-Pion `libsqlite3` FFI indexer (`3/3` tests pass) | functional gate | — | 66.2 KB |
| `examples/pion_station` | 3-pkg HTTPS + SSE + SQLite WAL + `dyn Handler` + 4-thread job pool (workspace tests, restart recovery + `sqlite3` cross-check, 0 errors); load: 4 TLS clients, 304 requests | 1,368 QPS · P50 2.84 ms · P99 3.30 ms | 10.65 MB | 218.6 KB |

---

## Suite Reference & Usage

### Verified Checksums (`scripts/bench.sh`)

| Benchmark | Workload | Verified Checksum |
|---|---|---|
| `nbody` | Benchmarks Game 5-body orbital simulation (`N = 5,000,000`, `dt = 0.01`) | `-0.169075164 -0.169083134` |
| `binarytrees` | Benchmarks Game heap tree alloc/check/free (`max_depth = 16`, `2^(d+1) - 1` nodes per tree) | `stretch=262143 long=131071 total=14592688` |
| `spectralnorm` | Benchmarks Game eigenvalue power iteration (`N = 2000`, 10 iters) | `1.274224152` |
| `fannkuchredux` | Benchmarks Game pancake-flip permutations (`N = 10`, `10! = 3,628,800`) | `73196 38` |
| `mandelbrot_1t` | Benchmarks Game Mandelbrot (`4000×4000`, 50 iters, 1 thread) | `6351041 721219984` |
| `mandelbrot_4t` | Same Mandelbrot (`4000×4000`, 4 threads: `Pion` `scope`/`spawn`/`Channel`, C `pthread`, Zig `std.Thread`, Rust `std::thread`, Go goroutines; MoonBit 1T baseline) | `6351041 721219984` |
| `hashmap_str` | 500,000 string-keyed inserts + 2,000,000 lookups (1M hit / 1M miss) + `StringBuilder` concat & hash (`hashmap_str 500000`; the default of 100,000 keys, used by the test gates, prints `200000 208681440 205599 815496841`) | `1000000 884068704 1114534 980907031` |
| `hello_startup` | Print one line and exit | `hello pion` |

*Floating-point determinism*: `scripts/bench.sh` passes `-ffp-contract=off` to `clang -O2` so C uses strict IEEE-754 rounding matching Rust, Zig, MoonBit, and `Pion`; the Go sources round each product with an explicit `float64()` conversion for the same reason.

### Rules for a published number

These are how the numbers in this file were produced after the 2026-12-10 audit; a new row follows them too.

- **A checksum proves the output, not the work.** Before a row is published, read every language's source side by side and write down what differs ([Work parity](#work-parity), the `parity` field of the library comparisons).
- **No ranking from a program that runs for less than about 100 ms**: process start, input reading and a collector that never runs decide it.
- **The languages take turns within each round** on a shared host, and the host's 1-min load is recorded with the result.
- **A process's peak RSS is read through [`tools/bench_measure.c`](tools/bench_measure.c)** (`usage` mode: `wait4` in a small C launcher), never through a Python wrapper, whose own size it would report.
- **Published numbers live in [`results/`](results)**; a number shown anywhere else must equal the one there.
- **Weaknesses are recorded as plainly as strengths.**

### Result files

`scripts/bench.sh` writes `out/bench-results.json` and `scripts/bench-http-service.sh` writes `out/http-service-results.json`; the runs published above are committed unchanged as:

- [`results/classic.linux-x86_64.json`](results/classic.linux-x86_64.json): `execution[]` (`bench`, `lang`, `median_ms`, `min_ms`, `max_ms`, `peak_rss_mb`, `instructions_retired` (macOS only, else `null`), `checksum`), `binary_sizes[]`, `compile_10k_loc_20_pkg[]`.
- [`results/http-service.linux-x86_64.json`](results/http-service.linux-x86_64.json): `servers[]` (`lang`, `impl`, `qps`, `qps_min`, `qps_max`, `p50_ms`, `p99_ms`, `peak_rss_mb`, `server_cpu_ms`, `server_cpu_us_per_request`, `binary_bytes`, `stripped_bytes`, `clean_build_ms`).
- [`results/packages.linux-x86_64.json`](results/packages.linux-x86_64.json) (`sh scripts/bench-packages.sh`): `comparisons[]` (`id`, `package`, `workload`, `against`, `native_counterpart`, `equal_work`, `counterpart_written_for_benchmark`, `output_check`, `parity`, `baseline`, `pion_speedup` (the baseline's median over Pion's), `results[]` with `name`, `median_ms`, `min_ms`, `max_ms`, `peak_rss_bytes`).
- [`results/classic.linux-x86_64.zen4.json`](results/classic.linux-x86_64.zen4.json) and [`results/http-service.linux-x86_64.zen4.json`](results/http-service.linux-x86_64.zen4.json): the same two suites on the second host (AMD Ryzen 7 7700, shared), same fields.
- [`results/cli-rosetta-pion.linux-x86_64.json`](results/cli-rosetta-pion.linux-x86_64.json) (`python3 benchmarks/cli_rosetta/run.py --only pion`): `impls` (one per Pion variant of `relman-min`: `size`, `sha256`, `check`, `loc`, `deps`, `dynamic`, `start_version` / `start_help` (`median_us`, `min_us`, RSS), `download_100mib`, build times), `refs` (reference program sizes), `identity` (compiler and sources), plus `machine`; the numbers of `cli_rosetta/RESULTS.md`'s "Added later: `argp` 0.1.0".
- [`results/ci-loop.linux-x86_64.json`](results/ci-loop.linux-x86_64.json) (`benchmarks/ci_loop/`, assembled by its `assemble.py`): `totals` (the build figures quoted above), `run_like_for_like` (the run-time tables, release builds, `median_s` and `samples_s` per side; `like_for_like` marks `semver`, `why` holds the split-apart measurements of the other three), `headline` (the `semver` same-tests table), `per_library` (`loop.py a`: per pair `pion`, `other`, `other_release`, each with `cold`, `warm`, `edit`, `build_only_cold` as `median_s`, `min_s`, `max_s`, `samples_s`, plus build bytes, `crates_compiled`, `build_bytes_parts` and `cold_without_debuginfo`), `semver_same_tests`, `same_program` (`same_program.py`: build time in each mode and run time of the package's bench program, all seven pairs at pion-packages `9150604`), `same_program_semver_after_fix` (the same for `semver` 0.2.0, re-measured after its `val struct` fix), `worktrees_build_and_test` and `worktrees_build_only` (`loop.py b`), `package_gate` (`gate.sh`), `correctness`, `dependencies` (`deps.py`) and `scale` (`scale.py`).
- [`results/v2-sizes.darwin-arm64.json`](results/v2-sizes.darwin-arm64.json) (`sh scripts/bench-v2-exec.sh --sizes`): `binary_sizes[]` (`lang`, `bench`, `default_bytes`, `stripped_bytes`) and `peak_rss[]` (`lang`, `bench`, `peak_rss_mb`) of the three V2 programs.

All carry `pion_commit`, `date` (UTC), `host` (`cpu`, `cores`, `os`, 1-min load at start and end), `toolchains` and `method` (rounds, load shape, the statistic reported).
A number shown anywhere else (this file, the root README, the website) must equal the one in these files.
The tables between `<!-- bench-table:... -->` markers here and in the root README (the service table, the classic-kernel times, their Pion-to-C ratios on both hosts and peak RSS, the 10k compile and sizes, the V2 sizes, the library comparisons, the build and test loop) are generated from them: after replacing a results file run `python3 scripts/bench-tables.py --write` and reread the prose around the tables. `--check` fails when a table has drifted; CI runs it for every pull request (the `CI required` job, also when only these files changed) and so does `scripts/test-linux.sh`.
The macOS instruction counts and the `#derive(Json)` table are not generated: they are copied from one run's script output and say so.

### Reproduction Commands

```sh
sh scripts/bootstrap.sh
sh scripts/bench-v2-compile.sh                                      # V2 50k LOC / 50 packages compile (6 languages)
PIONC="$PWD/out/pionc2" sh scripts/bench-http-service.sh            # one HTTP service in Pion / Rust / Go under the same load
PIONC="$PWD/out/pionc2" BENCH_RUNS=15 sh scripts/bench.sh           # classic kernels + startup + 10k compile + sizes (6 languages)
PIONC="$PWD/out/pionc2" sh scripts/bench-derive-json.sh             # #derive(Json) vs serde_json / encoding/json
PIONC="$PWD/out/pionc2" PKGS=<pion-packages checkout> sh scripts/bench-packages.sh  # Pion libraries vs native Rust / C / Go ones
sh scripts/bench-v2-exec.sh                                         # V2 short-process workloads (peak RSS, sizes)
sh benchmarks/agent_eval/run.sh                                     # Agent-in-the-loop eval (4 languages)
PIONC="$PWD/out/pionc2" python3 benchmarks/ci_loop/loop.py a --pkgs <pion-packages checkout> --work <dir> --out a.json  # build and test loop (b: 1/5/10 working directories)
PIONC="$PWD/out/pionc2" python3 benchmarks/ci_loop/same_program.py --pkgs <pion-packages checkout> --work <dir> --out x.json  # each library's bench program, both sides
PIONC="$PWD/out/pionc2" bash benchmarks/related_post_gen/run.sh --quick  # related_post_gen (6 variants, Python >= 3.10)
sh examples/http_event_server/run_bench.sh "$PWD/out/pionc2" 1000 2000 4
KEEP_ALIVE=1 sh examples/http_kv_service/run_bench.sh "$PWD/out/pionc2" 8 500 8
sh examples/pion_station/run_e2e.sh "$PWD/out/pionc2"
```
