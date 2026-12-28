# `Pion`

**An agent-first, zero-LLVM, memory-safe, natively multithreaded systems programming language that builds in milliseconds, compiles to native code in C's class, and self-hosts bit for bit.**

[`SPEC.md`](SPEC.md) (language, ABI & JSON spec) · [`BEST_PRACTICES.md`](BEST_PRACTICES.md) (engineering & profiling guide) · [`benchmarks/README.md`](benchmarks/README.md) (full benchmarks) · [`AFK-surf/pion-packages`](https://github.com/AFK-surf/pion-packages) (package registry)

## For agents

1. Install: `git clone --depth 1 https://github.com/AFK-surf/pion && cd pion && sh scripts/install.sh`, then `export PATH="$HOME/.pion/bin:$PATH"`.
2. Before writing code, read [`BEST_PRACTICES.md`](BEST_PRACTICES.md).
3. Look up syntax and the standard library offline with `pionc docs`, check every edit with `pionc check --json`, and find and add packages with `pionc search` and `pionc add`.

## Why Pion

- **Extreme compile speed, zero worktree pollution**: zero LLVM. A typed PIR mid-end lowers to embedded QBE 1.3 and emits native object files directly (`qbe --obj`, no `as`) on 9/11 native targets. Artifacts live in a shared global LRU CAS (`$PION_CACHE_DIR`), leaving `0 B` of `target/` or `_build/` in source trees.
- **Tiny binaries & native multithreading**: small C11 core runtime linked per function (`hello`, the runtime and services under per-platform ceilings in `benchmarks/example-size.tsv`), Biased Reference Counting, compile-time `Send` race freedom (`scope`/`spawn`, `Channel`, `Mutex`, `AtomicInt`), and explicit `World` capabilities for IO.
- **Agent-first CLI**: explicit top-level signatures, compact JSON diagnostics with machine-applicable `edits` (`pionc check --fix --json`), 13 mandatory lint rules (`pionc lint`), offline language docs (`pionc docs`), structured queries (`pionc query`), and built-in benchmarking/profiling (`pionc bench`, `--profile`).
- **Built-in Lean 4 verification & WebAssembly**: `pionc extract-lean` translates any Pion program to Lean 4, closures, threads and IO included, over a heap semantics to prove theorems in (`lean/PionLean`); `--target wasm32` emits `.wasm` directly with zero external Wasm toolchain (including zero-JS-glue `--wasm-plugin`).
- **100% self-hosted**: pure Pion compiler (`compiler/src/`) bootstrapped from `bootstrap/pionc-seed.ssa.gz` to a bit-for-bit fixed point with a C11 toolchain and Python 3.

## Quick Start

Prebuilt archives are available from [GitHub Releases](https://github.com/AFK-surf/pion/releases) (no source bootstrap required).

Use a C11 toolchain and Python 3. On Windows, run the same commands in Git Bash or MSYS2 with a MinGW toolchain (GCC or llvm-mingw) on `PATH`.
The build tries `python3`, `python`, then `py` and uses the first working Python 3 interpreter. Set `PION_PY3` to its executable path to select one explicitly.

```sh
sh scripts/install.sh
export PATH="$HOME/.pion/bin:$PATH"
pionc doctor
pionc init demo && cd demo && pionc check && pionc test --json && pionc run
```

Source installs skip the compiler unit test suite by default (the bootstrap, fixed-point proof, smoke gates, and `pionc doctor` still run); pass `--test` to `scripts/install.sh` to run it.

Look up syntax, built-ins, or error codes offline with `pionc docs <topic|symbol>` (or `pionc docs search <words>`), and search/install ecosystem packages with `pionc search` / `pionc add`.

## Language Tour

```pion
// Generic function + tuple destructuring
fn pair_swap[A, B](p : (A, B)) -> (B, A) {
  let (a, b) = p
  (b, a)
}

// Exhaustive match with guards
fn classify(opt : Option[String]) -> String {
  match opt {
    Some(s) if s.length() > 6 => "long:\{s}"
    Some(s) if s.starts_with("hi") => "greet:\{s}"
    Some(s) => "other:\{s}"
    None => "none"
  }
}

// Postfix `?` error propagation on Result / Option
fn double_if(ok : Bool, v : Int) -> Result[Int, String] {
  let r : Result[Int, String] = if ok { Ok(v) } else { Err("disabled") }
  let x = r?
  Ok(x * 2)
}

// Explicit World capability + structured concurrency
pub fn main(world : World) -> Int {
  let ch : Channel[Int] = Channel::new(4)
  scope(world, fn(s : Scope) -> Unit {
    for i in 0..4 {
      spawn(s, fn() -> Unit {
        let _ = ch.send(i * 10)
      })
    }
  })
  ch.close()

  let swapped = pair_swap(("pion", 42))
  io_println(world, "label=\{swapped.1} score=\{swapped.0} kind=\{classify(Some("hi!"))}")
  0
}

// Built-in tests (0 bytes in `pionc build`)
test "pair_swap works" {
  let p = pair_swap(("a", 1))
  if p.0 != 1 || p.1 != "a" { panic("swap mismatch") } // `debug_assert` is stripped by `--release`
}
```

See [`SPEC.md`](SPEC.md) for the full language (`val struct`, `ImmArray`/`ImmBytes`, `StrView`/`BytesView`, `Strong`/`Weak`, `trait`/`dyn Trait`, `pub use`, `#into`, `#no_io`/`#render_thread`, `simd_*`) and [`examples/text_stats/`](examples/text_stats/) for a multi-package workspace.

---

## Core Benchmarks

Measured on **Apple M5 Max (18 cores), Darwin 27.0.0 arm64** (`main@6948ac1`, 2026-12-09) with bit-for-bit identical checksums across every language; section 2 names its own host and date.
Toolchains: C Apple clang 21.0.0 (`-O2`, `make -j18`), MoonBit `0.1.20261117` (`--target native --release`), Zig `0.17.1` (`-OReleaseFast`, pre-warmed global `compiler_rt`/`libc` cache), Rust `1.100.0` (`-O` / `--release`), Go `1.27.3` (`go build`, pre-warmed stdlib `GOCACHE`), Pion `pionc2 0.1.0` (`build --release`, `abi pionc-v0.41`).

### 1. Compile Speed & Worktree Cache — 50k LOC / 50 packages (`sh scripts/bench-v2-compile.sh`)

4-layer diamond DAG, median of 3 consecutive `sh scripts/bench-v2-compile.sh` runs per phase with fair pre-warmed stdlib/runtime caches (run 1 saw higher host load; runs 2–3 ran in a quiet window); "5-WT" builds 5 independent worktrees with a shared global cache.

| Language | Cold (ms) | Leaf Edit (ms) | Core Body (ms) | Core Sig (ms) | 5-WT Total (ms) | 5-WT In-Tree Cache | 5-WT Global Cache |
|---|---:|---:|---:|---:|---:|---:|---:|
| C (`make -j18`) | 884.6 | 217.6 | 219.7 | 264.1 | 4,957.4 | 1.55 MB | 0 MB |
| MoonBit | 12,372.1 | 12,019.6 | 12,217.7 | 12,675.5 | 61,403.2 | 101.40 MB | 0 MB |
| Zig | 15,069.3 | 15,245.6 | 15,591.6 | 15,660.2 | 75,571.8 | 44.97 MB | 43.37 MB |
| Rust (`cargo`) | 899.9 | 287.3 | 556.9 | 534.8 | 4,733.7 | 18.34 MB | 0 MB |
| Go | **264.0** | 126.8 | 169.3 | **189.4** | 1,537.1 | **0.00 MB** | 80.59 MB |
| **Pion (`pionc2`)** | 355.5 | **109.1** | **74.6** | 212.3 | **827.1** | **0.00 MB** | 5.99 MB |

With fair pre-warmed caches, Pion cold-builds 2.5–42× faster than C, Rust, MoonBit, and Zig (`355.5 ms`, trailing Go's `264.0 ms`), leads all six languages on body-only incremental edits (`74.6 ms` core body / `109.1 ms` leaf edit, 2.3× faster than Go and 7.5× faster than Rust on core body edits), ranks 2nd on core signature edits (`212.3 ms`), and builds 5 independent worktrees fastest (`827.1 ms`, 1.9–91× faster) with `0.00 MB` in-tree artifacts and `5.99 MB` shared global CAS (`13.5×` smaller than Go's `80.59 MB` cache).

### 2. Execution Speed (`sh scripts/bench.sh`, `sh scripts/bench-http-service.sh`)

This section was measured on an idle 12-vCPU cloud VM (**Intel Xeon 2.20 GHz, Linux 6.6 x86_64**; compiler `main@558855c`, 2026-12-10; Ubuntu clang 18.1.3, MoonBit `0.1.20261207`, Zig `0.17.1`, Rust `1.100.0`, Go `1.27.3`), because the M5 Max was too loaded for clean timing.
The languages take turns within every round. Every version in a row does the same work ([audit](benchmarks/README.md#work-parity)); the numbers are also in [`benchmarks/results/`](benchmarks/results).

**Classic kernels**: fastest of 15 rounds, wall ms, bit-for-bit identical output across all 6 languages (best per row in **bold**).

<!-- bench-table:classic-best -->
| Benchmark | C (`-O2`) | MoonBit | Zig (`-OReleaseFast`) | Rust (`-O`) | Go | **Pion** |
|---|---:|---:|---:|---:|---:|---:|
| `nbody` | 429.66 | 578.35 | **223.95** | 355.51 | 559.55 | 610.22 |
| `binarytrees` | 415.50 | **332.38** | 439.14 | 449.15 | 439.66 | 402.52 |
| `spectralnorm` | 227.10 | 237.93 | **226.15** | 248.94 | 319.33 | 261.32 |
| `fannkuchredux` | 260.14 | 398.14 | **247.21** | 308.36 | 282.87 | 344.21 |
| `mandelbrot_1t` | 1,710.13 | **1,660.35** | 1,720.06 | 1,689.66 | 1,767.66 | 1,911.84 |
| `mandelbrot_4t` | 649.27 | N/A (1T) | 645.32 | **640.45** | 670.01 | 707.39 |
| `hashmap_str` | 632.20 | 764.56 | **371.88** | 712.20 | 620.70 | 699.06 |
| `hello_startup` (process start to exit) | **0.72** | **0.72** | 0.73 | 0.82 | 1.24 | 0.75 |
> **Historical**: `classic.linux-x86_64.json` — recorded before workload_hashes tracking; rerun benchmark suite to bind source hashes.
<!-- /bench-table -->

How far Pion is from C depends on the machine, so the same kernels were also timed on an AMD Ryzen 7 7700 (Debian clang 19.1.7; a shared host, fastest of 15 rounds). Below 1.00× Pion is the faster one:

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

On the Xeon Pion is 9–15% slower than C on `spectralnorm`, both `mandelbrot` rows and `hashmap_str`, 32% slower on `fannkuchredux`, 42% slower on `nbody`, and 3% faster on the allocation-heavy `binarytrees`.
On the Ryzen it is within 9% of C on five of the seven kernels, 20% faster on `binarytrees` and 22% slower on `nbody`.
It leads no row on the Xeon, where Zig is 2.7× faster on `nbody` and 1.9× faster on `hashmap_str`; QBE does no automatic SIMD vectorization (explicit `simd_*` primitives are provided instead).
A Pion process starts and exits in 0.75 ms, like C (0.72 ms).

**Libraries**: packages written in Pion ([`pion-packages`](https://github.com/AFK-surf/pion-packages)) against the native implementations people already use, on the same kind of VM (`sh scripts/bench-packages.sh`; median of 9 rounds; the last column is Pion's time over the other's, so below 1.00× Pion is faster). Both sides get the same input and must print the same output; the `css` row is the exception (the two programs print different totals, and the trees are compared by the package's audit instead). One row per package; all 37 head-to-head comparisons and what each pair does differently are in [`benchmarks/README.md`](benchmarks/README.md#4-libraries-against-native-implementations-sh-scriptsbench-packagessh).

<!-- bench-table:packages-short -->
| Package | What | Against | Pion ms | Its ms | Pion time / its |
|---|---|---|---:|---:|---|
| `json5` | parse JSON5 into a tree | Rust `json5` + `serde_json` | 343.26 | 500.42 | **0.69×** |
| `sql` | parse PostgreSQL statements | Rust `sqlparser` | 296.85 | 1,044.89 | **0.28×** |
| `fts` | index 10,000 documents, 600 ranked queries | SQLite FTS5 (C) | 99.42 | 606.75 | **0.16×** |
| `unicode_segment` | grapheme / word / sentence boundaries | Rust `unicode-segmentation` | 516.60 | 977.26 | **0.53×** |
| `html` | parse HTML into a tree | Rust `html5ever` (`scraper`) | 394.39 | 395.72 | 1.00× |
| `html` | sanitize user HTML | Rust `ammonia` | 736.64 | 1,045.57 | **0.70×** |
| `css` | parse CSS into a rule tree | a tree built on Rust `cssparser` | 266.93 | 395.18 | **0.68×** |
| `markdown` | Markdown to HTML | Rust `pulldown-cmark` | 505.61 | 468.16 | 1.08× |
| `gif` | decode and composite a GIF animation | Go `image/gif` | 582.01 | 600.05 | **0.97×** |
| `webp` | decode a lossless WebP | libwebp (C) | 378.61 | 179.24 | 2.11× |
| `texmath` | TeX math to MathML | Rust `math-core` | 545.50 | 303.46 | 1.80× |
| `wgsl` | compile WGSL to MSL and GLSL | Rust `naga` | 878.70 | 1,007.90 | **0.87×** (not the same work) |
> **Historical**: `packages.linux-x86_64.json` — recorded before workload_hashes tracking; rerun benchmark suite to bind source hashes.
<!-- /bench-table -->

Same class as the native implementations, ahead on some rows and behind on others; against C with hand-written SIMD (libwebp) Pion's decoder takes 2.1× as long.
The two largest leads each carry a condition: `fts` is an in-memory index against a database engine's, and `sqlparser` runs 1.4× faster than shown when it is linked with mimalloc.

**A service under load**: one JSON key-value HTTP service in Pion ([`examples/http_event_server`](examples/http_event_server)), Rust (`tokio` + `hyper`) and Go (`net/http`), 1,000 keep-alive connections × 2,000 requests on 4 server workers (median of 7 rounds; best per column in **bold**).

<!-- bench-table:http-service-short -->
| Server | Requests/s | P50 (ms) | P99 (ms) | Peak RSS (MB) | Stripped binary | Clean build (ms) |
|---|---:|---:|---:|---:|---:|---:|
| **Pion** | 329,171 | 2.261 | **6.339** | **3.00** | **142.2 KB** | **206** |
| Rust (`tokio` + `hyper`) | **347,738** | **1.975** | 10.062 | 16.63 | 1.12 MB | 10,047 |
| Go (`net/http`) | 155,547 | 6.135 | 11.940 | 41.25 | 6.43 MB | 585 |
> **Historical**: `http-service.linux-x86_64.json` — recorded before workload_hashes tracking; rerun benchmark suite to bind source hashes.
<!-- /bench-table -->

Pion serves 95% of the Rust server's throughput and 2.1× the Go server's, with the lowest P99, 5.5× less memory than Rust and 13.8× less than Go. Rust leads on throughput and median latency.

**Binary size and peak memory** of the three V2 programs (`sh scripts/bench-v2-exec.sh --sizes`; Apple M5 Max, macOS arm64, compiler `main@558855c`, 2026-12-10; neither number depends on host load):

<!-- bench-table:v2-sizes -->
|  | C (`-O2`) | MoonBit | Zig | Rust | Go | **Pion** |
|---|---:|---:|---:|---:|---:|---:|
| 3 binaries total (stripped) | **101.1 KB (103,576 B)** | 739.5 KB (757,240 B) | 493.2 KB (505,064 B) | 1.11 MB (1,167,848 B) | 6.83 MB (7,159,144 B) | 218.7 KB (223,992 B) |
| `json_query` peak RSS | 77.12 MB | 93.00 MB | 81.77 MB | **67.73 MB** | 106.91 MB | 108.48 MB |
| `bytecode_vm` peak RSS | 2.64 MB | 2.88 MB | 2.77 MB | 2.89 MB | 10.12 MB | **2.61 MB** |
| `mt_log_pipeline_1t` peak RSS | **18.70 MB** | 19.14 MB | 18.73 MB | 19.03 MB | 39.67 MB | 18.94 MB |
| `mt_log_pipeline_4t` peak RSS | **18.91 MB** | N/A (1T) | 18.95 MB | 19.22 MB | 40.97 MB | 19.55 MB |
> **Historical**: `v2-sizes.darwin-arm64.json` — recorded before workload_hashes tracking; rerun benchmark suite to bind source hashes.
<!-- /bench-table -->

Pion's three binaries total 5.2× less than Rust's and 32.0× less than Go's; C's are 2.2× smaller than Pion's.
Those three programs run for only 30–50 ms each, so their wall times are not a ranking of execution speed and are listed with that caveat in [`benchmarks/README.md`](benchmarks/README.md#v2-short-process-workloads-sh-scriptsbench-v2-execsh). `hello` stripped is `50.1 KB` (51,320 B) on macOS arm64.

### 3. Agent-in-the-Loop Evaluation (`sh benchmarks/agent_eval/run.sh`)

12 engineering tasks and 12 error-class probes per language (`48/48` tasks pass, `48/48` probes verified; `t06` tests all 3 packages across all 4 languages via `pionc test --deps`, with unique per-run source edits so Pion/Rust/MoonBit cold binaries are never-launched — Go folds `n+1 - n` to an identical binary; full report in [`benchmarks/agent_eval/SUMMARY.md`](benchmarks/agent_eval/SUMMARY.md)). Shared-host 1-min load was elevated (run in order Pion → MoonBit → Rust → Go; edit loop: ~40 for Pion/MoonBit/Rust, ~95 for Go; 5-worktree phase: 63–95; per-language loads in `results.json`) — compare ratios rather than absolute ms. Best per row in **bold**.

| Metric | **Pion (`pionc`)** | MoonBit | Rust | Go |
|---|---:|---:|---:|---:|
| Error classes caught before running (of 12) | **12** | 10 | 10 | 8 |
| Machine-applicable edits / 1-step clean fixes (strict: `machine` / `MachineApplicable`) | 3 / 2 | 0 / 0 | **4 / 2** | 0 / 0 |
| Structured edits (all, incl. `maybe` / `MaybeIncorrect` / `HasPlaceholders`) / 1-step clean fixes | **12 / 9** | 0 / 0 | 7 / 5 | 0 / 0 |
| Median `check --json` latency (ms) | **10.6** | 75.8 | 126.0 | 228.6 |
| First (cold) test run, `t06` (3 pkgs, ms) | **459.1** | 2,062.8 | 1,808.5 | 8,235.9 |
| Private body edit → tests green (ms) | 339.5 | 1,067.0 | 3,497.9 | **247.3** |
| Exported-signature edit → tests green (ms) | **341.2** | 937.2 | 1,662.0 | 474.5 |
| 5 worktrees check+test concurrently, cold (ms) | **577.8** | 8,052.7 | 4,188.6 | 29,158.3 |
| Build artifacts inside 5 worktrees (MB) | **0.0** | 42.0 | 63.8 | **0.0** |

Edit-applicability rows were re-audited with `pionc v0.2.4` (`5bb3d4d6`), `rustc 1.98.1`, and `go 1.27.5` (all timings and `output_bytes` remain unmodified from the 2026-12-08 `5b744a8` run; `moon` unavailable, retained at 0). Under the strict `applicability == "machine"` / `MachineApplicable` standard, Pion has 3 edits (`e07` needs a second step for the trait impl body; `e11` and `e12` pass in 1 step) and Rust has 4 (`e07` and `e08` need a second step; `e11` and `e12` pass in 1 step). Including non-machine structured edits (`"maybe"`, `MaybeIncorrect`, `HasPlaceholders`), 3 of Pion's 12 edits require a second step (`e07`, `e08` locked access inside `Mutex`, `e10` caller passing `world`) and 2 of Rust's 7 require a second step (`e07`, `e08`). Pion vs Go ordering on single-worktree edit→test loops varies with host load (Go's cached private-body edit loop is faster here than macOS Mach-O relink + ad-hoc launch).

> **More benchmarks & dogfood apps**: see [`benchmarks/README.md`](benchmarks/README.md) (min–max spreads, peak RSS, the work-parity audit, JSON encode/decode against `serde_json` and `encoding/json`, 10k LOC compile, and the dogfood servers `http_event_server`, `http_kv_service`, `pion_station`), [`benchmarks/related_post_gen/README.md`](benchmarks/related_post_gen/README.md), and [`examples/`](examples/).

---

## Core CLI

Run `pionc --help` or `pionc docs cli` for every flag.

| Command | Purpose |
|---|---|
| `pionc check [--fix] [--json]` | Type, exhaustiveness, `Result`, `Send`, `World`, and `#no_io` checks with machine-applicable `edits` |
| `pionc lint [--fix] [--json]` | 17 mandatory anti-footgun lint rules (`L_*`, no suppression; [`docs/diagnostics.md`](docs/diagnostics.md)) |
| `pionc build [--release] [--target <t>]` | Build native binaries, `.o`, `.a`, `.dylib`/`.so`/`.dll`, `.wasm`, or zero-JS-glue `--wasm-plugin` / `--emit-web-rt` |
| `pionc run [--release] [-e <code> \| - \| path]` | Build and run a package, workspace member, file, or AOT script (`-e`, stdin `-`, shebang) |
| `pionc test [--release] [--json] [--filter <s>]` | Parallel CAS-cached workspace/package test runner (`--no-deps`, `--only-pkg`, `--isolate`) |
| `pionc bench [--save \| --compare] [--profile]` / `pionc profile` | Clean `--release` benchmarks (`±3%` noise band) and CPU/alloc/RC profiling with `hints[]` |
| `pionc query defs\|sig\|callers\|deps\|analyze` / `doc` / `docs` | Workspace symbol/call-graph/type queries, public API JSON, and built-in offline reference |
| `pionc extract-lean --out <dir>` | Translate a program to Lean 4 (`lean/PionLean`) |
| `pionc diag wasm-size <file.wasm>` / `native-size <bin>` | Inspect and diff `.wasm` or native ELF64/Mach-O64 section, package, and symbol sizes |
| `pionc fmt` / `init` / `search` / `add` / `remove` / `update` / `fetch` / `doctor` / `cache` | Formatter, templates (`cli`, `service`, `invar-app`), registry package management, and CAS maintenance |

## Targets, Standard Library & Ecosystem

- **Targets**: macOS (`arm64_apple`, `amd64_apple`), Linux (`amd64_sysv`, `arm64`, `rv64`), Windows (`amd64_win`, `arm64_win`), iOS (`ios_arm64`, `ios_sim_arm64`), Android (`android_arm64`, `android_x64`), HarmonyOS / OpenHarmony (`ohos_arm64`, `ohos_x64`), and Web (`wasm32` + `runtime/pion_wasm_rt_web.mjs` + `--wasm-plugin`).
- **Standard library (`std/`)**: ships with `pionc` (`fs = { std = true }` in `pion.toml`, never pinned in `pion.lock`); `pionc docs std` lists the packages with these same summaries and `pionc docs fs::read_file` shows one signature.
  - `std/cmdtest`: End-to-end tests of command-line programs from `test "name" (w : World)` blocks.
  - `std/dial`: TCP and Unix-domain socket connections with a deadline.
  - `std/fetch`: Blocking HTTP/1.1 and HTTPS client for CLIs in pure Pion over `std/http`.
  - `std/fmt`: `trait Show { show(self : Self, sb : StringBuilder) -> Unit }`.
  - `std/fs`: Filesystem APIs for CLIs beyond the `World` built-ins.
  - `std/http`: HTTP/1.1 over `World` TCP.
  - `std/ioerr`: The standard library's error type with a kind.
  - `std/json`: JSON values, parser and serializer, and the streaming API `#derive(Json)` targets.
  - `std/net`: Non-blocking event-loop poller.
  - `std/os`: Process environment for CLIs.
  - `std/proc`: Subprocesses.
  - `std/rand`: The operating system's CSPRNG.
  - `std/regex`: Pure-Pion Thompson NFA executed by a Pike VM.
  - `std/term`: The `World` layer under terminal UIs and prompts.
  - `std/thread`: OS threads that outlive the call that starts them, for Pion code built as a library.
  - `std/tls`: System-native TLS 1.2/1.3 client and server with zero OpenSSL dependency on macOS, iOS, Android, …
  - `std/udp`: IPv4 and IPv6 datagrams, multicast, broadcast and local interface addresses.
- **Writing a command-line tool**: [`docs/cli-guide.md`](docs/cli-guide.md) walks through argument parsing, output, files, subprocesses, network, errors, testing and distribution, sections 1–7 and 9 backed by tests in [`examples/cli-guide`](examples/cli-guide); [`examples/relman`](examples/relman) is a complete CLI built the same way.
- **Ecosystem**: [`AFK-surf/pion-packages`](https://github.com/AFK-surf/pion-packages) is the built-in default registry for `pionc search` and `pionc add`.
- **For AI Agents**: read `pionc docs` and [`BEST_PRACTICES.md`](BEST_PRACTICES.md); close every edit with `pionc check --json`, `pionc lint --json`, and `pionc test --json`; optimize only with `pionc bench` + `--profile` (never guess hot spots).

## Building & Testing From Source

```sh
sh scripts/bootstrap.sh           # in-tree fixed-point bootstrap from bootstrap/pionc-seed.ssa.gz
sh scripts/verify-all.sh          # full macOS ARM64 6/6 gate
sh scripts/test-linux.sh          # full Linux x86_64/ARM64 6/6 gate
sh scripts/test-lean.sh out/pionc2  # Lean 4 extraction + zero-sorry + native/Lean diff gate
```

CI (`.github/workflows/ci.yml`) runs parallel independent seed bootstraps and E2E gates across `macos-15`, `ubuntu-latest` (x86_64 + Wasm32 + `wasmi` plugin parity), `ubuntu-24.04-arm`, `windows-latest`, and `windows-11-arm`, plus cross-host fixed-point SSA parity (`macos-arm64-e2e` shard 0) enforcing byte-for-byte identical fixed-point SSA between macOS ARM64 and Linux x86_64.

## License

`Pion` is licensed under the [MIT License](LICENSE). Third-party notices — including vendored QBE 1.3 (`vendor/qbe/LICENSE`, MIT) — are listed in [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md).
