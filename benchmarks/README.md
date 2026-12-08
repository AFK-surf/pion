# `Pion` Multi-Language Benchmark Suite

Objective, checksum-verified, one-command reproducible benchmarks comparing **`Pion`** against **C (`clang -O2`)**, **MoonBit (`moon build --target native --release`)**, **Zig (`zig build-exe -OReleaseFast`)**, **Rust (`rustc -O` / `cargo build --release`)**, and **Go (`go build`)**.

- **Core headline benchmarks (V2 compile, V2 execution, Agent-in-the-Loop)**: summarized in the root [`README.md`](../README.md#core-benchmarks).
- **Full Agent-in-the-Loop report**: [`agent_eval/SUMMARY.md`](agent_eval/SUMMARY.md).
- **`related_post_gen` suite (6 Pion variants vs Rust / Go / C++ / MoonBit / Node.js)**: [`related_post_gen/README.md`](related_post_gen/README.md).

---

## Latest V1 Classic Kernels & Dogfood Results (2026-12-08, `03a48c4`)

Measured on **Apple M5 Max (18 cores), Darwin 27.0.0 arm64** (`sh scripts/bench.sh`, 1 warmup + 5 runs, median, host 1-min load 4.9–5.6; bit-for-bit identical checksums across all 5 languages).
Toolchains: C Apple clang 21.0.0 (`-O2 -ffp-contract=off`), MoonBit `0.1.20261117`, Zig `0.17.1`, Rust `1.100.0`, Pion `pionc2 0.1.0` (`build --release`, `abi pionc-v0.41`).

### 1. V1 Execution Speed (Median ms / Instructions Retired, M)

Best wall time per row in **bold**.

| Benchmark | C (`-O2`) | MoonBit | Zig (`-OReleaseFast`) | Rust (`-O`) | **Pion (`pionc2`)** |
|---|---:|---:|---:|---:|---:|
| `nbody` | 144.11 / 2,312 | 271.14 / 3,516 | **141.43** / 2,007 | 144.76 / 2,012 | 173.57 / 4,173 |
| `binarytrees` | 136.01 / 4,212 | **65.11** / 1,286 | 136.54 / 4,360 | 140.64 / 4,406 | 66.41 / 1,452 |
| `spectralnorm` | 100.64 / 1,893 | 101.69 / 2,016 | 98.75 / 1,779 | 98.26 / 1,776 | **89.85** / 1,894 |
| `fannkuchredux` | 160.09 / 1,427 | 132.91 / 1,814 | **124.27** / 757 | 129.35 / 1,305 | 136.34 / 1,703 |
| `mandelbrot_1t` | 534.14 / 6,204 | 533.33 / 6,188 | **499.69** / 6,082 | 535.30 / 5,751 | 603.28 / 6,722 |
| `mandelbrot_4t` | 205.51 / 6,204 | N/A (1T) | **193.30** / 6,083 | 206.01 / 5,750 | 233.61 / 6,722 |
| `hashmap_str` | 40.18 / 642 | 43.33 / 580 | **18.64** / 267 | 36.52 / 839 | 27.34 / 486 |

### 2. V1 Compile Speed (10,000 LOC / 20 Packages) & Binary Sizes

Checksums identical across all 5 languages (`cold = 796114417`, `incr = 688976608`). Best per column in **bold**.

| Language | Cold (ms) | 1-Line Body Edit (ms) | Worktree Cache | Global CAS | `hello` (def / strip) | 6-Bench Total (def / strip) |
|---|---:|---:|---:|---:|---:|---:|
| C (`make -j8`) | 201.50 | 82.09 | 0.28 MB | 0 | **32.6 / 32.6 KB** | **213.5 / 213.4 KB** |
| MoonBit | 732.40 | 565.52 | 3.79 MB | 0 | 276.6 / 235.5 KB | 1.63 / 1.38 MB |
| Zig | 1,456.09 | 189.22 | 1.20 MB | 0 | 50.9 / 49.0 KB | 1.87 / 1.67 MB |
| Rust (`cargo`) | 878.80 | 680.44 | 2.47 MB | 0 | 460.7 / 334.9 KB | 2.88 / 2.11 MB |
| **Pion (`pionc2`)** | **88.53** | **58.49** | **0.00 MB** | 604.1 KB | 50.4 / 50.1 KB | 309.3 / 304.3 KB |

### 3. Dogfood Applications (Linux x86_64 & macOS ARM64)

Linux x86_64 measured on AMD Ryzen 7 PRO 8845HS (16 threads, Debian 13, OpenSSL 3.5.10, shared host 1-min load 18.6–19.4); macOS ARM64 measured on Apple M5 Max (shared host 1-min load 61).

| Application | Workload & Gate | Throughput / Latency | Peak RSS | Binary (stripped) |
|---|---|---|---|---|
| `examples/http_event_server` | Linux C1000: 1,000 open keep-alive conns × 40 reqs = 40,000 reqs on 4 `epoll` workers, 0 errors, exact `/stats` | 66,928 QPS · P50 11.77 ms · P99 58.89 ms | 10.85 MB | 119.0 KB |
| `examples/http_kv_service` | Linux: 8 clients × 500 = 4,000 reqs, 0 errors, exact `/stats` | Keep-Alive 59,074 QPS (P50 0.023 ms) · 1-req/conn 17,216 QPS (P50 0.296 ms) | 10.86 MB | 103.0 KB |
| `examples/https_server` | Linux: TLS 1.3/1.2 self-test (4 concurrent Pion clients) + Python `ssl` + `curl` + wrong-host/bad-cert rejection | functional gate | — | 111.3 KB |
| `examples/sqlite_indexer` | Pure-Pion `libsqlite3` FFI indexer (`3/3` tests pass) | functional gate | — | 63.0 KB (Linux) / 85.8 KB (macOS) |
| `examples/pion_station` | 3-pkg HTTPS + SSE + SQLite WAL + `dyn Handler` + 4-thread job pool (`38/38` workspace tests, restart recovery + `sqlite3` cross-check, 0 errors) | Linux: 596.6 QPS (P50 5.39 ms, P99 14.85 ms; incr router test 100 ms) · macOS (loaded): 170.7 QPS | 10.85 MB (Linux) / 15.39 MB (macOS) | 187.7 KB (Linux) / 208.9 KB (macOS) |

---

## V1 Suite Reference & Usage

### Verified Checksums (`scripts/bench.sh`)

| Benchmark | Workload | Verified Checksum |
|---|---|---|
| `nbody` | Benchmarks Game 5-body orbital simulation (`N = 5,000,000`, `dt = 0.01`) | `-0.169075164 -0.169083134` |
| `binarytrees` | Benchmarks Game recursive heap tree alloc/check/free (`max_depth = 16`) | `stretch=262143 long=131071 total=14592688` |
| `spectralnorm` | Benchmarks Game eigenvalue power iteration (`N = 2000`, 10 iters) | `1.274224152` |
| `fannkuchredux` | Benchmarks Game pancake-flip permutations (`N = 10`, `10! = 3,628,800`) | `73196 38` |
| `mandelbrot_1t` | Benchmarks Game Mandelbrot (`4000×4000`, 50 iters, 1 thread) | `6351041 721219984` |
| `mandelbrot_4t` | Same Mandelbrot (`4000×4000`, 4 threads: `Pion` `scope`/`spawn`/`Channel`, C `pthread`, Zig `std.Thread`, Rust `std::thread`; MoonBit 1T baseline) | `6351041 721219984` |
| `hashmap_str` | 100,000 string-keyed inserts + 400,000 lookups (200k hit / 200k miss) + `StringBuilder` concat & hash | `200000 208681440 205599 815496841` |

*Floating-point determinism*: `scripts/bench.sh` passes `-ffp-contract=off` to Apple `clang -O2` so C uses strict IEEE-754 rounding matching Rust, Zig, MoonBit, and `Pion`.

### Reproduction Commands

```sh
sh scripts/bootstrap.sh
sh scripts/bench-v2-compile.sh                                      # V2 50k LOC / 50 packages compile (6 languages)
sh scripts/bench-v2-exec.sh                                         # V2 real workloads (6 languages)
sh benchmarks/agent_eval/run.sh                                     # Agent-in-the-loop eval (4 languages)
PIONC="$PWD/out/pionc2" sh scripts/bench.sh                         # V1 classic kernels + 10k compile + sizes (5 languages)
PIONC="$PWD/out/pionc2" bash benchmarks/related_post_gen/run.sh --quick  # related_post_gen (6 variants, Python >= 3.10)
sh examples/http_event_server/run_bench.sh "$PWD/out/pionc2" 1000 40 4
KEEP_ALIVE=1 sh examples/http_kv_service/run_bench.sh "$PWD/out/pionc2" 8 500 8
sh examples/pion_station/run_e2e.sh "$PWD/out/pionc2"
```
