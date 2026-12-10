# `Pion`

**An agent-first, zero-LLVM, C-speed, memory-safe, natively multithreaded systems programming language with bit-for-bit self-hosting.**

[`SPEC.md`](SPEC.md) (language, ABI & JSON spec) · [`BEST_PRACTICES.md`](BEST_PRACTICES.md) (engineering & profiling guide) · [`benchmarks/README.md`](benchmarks/README.md) (full benchmarks) · [`AFK-surf/pion-packages`](https://github.com/AFK-surf/pion-packages) (package registry)

## Why Pion

- **Extreme compile speed, zero worktree pollution**: zero LLVM. A typed PIR mid-end lowers to embedded QBE 1.3 and emits native object files directly (`qbe --obj`, no `as`) on 9/11 native targets. Artifacts live in a shared global LRU CAS (`$PION_CACHE_DIR`), leaving `0 B` of `target/` or `_build/` in source trees.
- **Tiny binaries & native multithreading**: `<64 KB` C11 core runtime (`hello` ~50 KB stripped), Biased Reference Counting, compile-time `Send` race freedom (`scope`/`spawn`, `Channel`, `Mutex`, `AtomicInt`), and explicit `World` capabilities for IO.
- **Agent-first CLI**: explicit top-level signatures, compact JSON diagnostics with machine-applicable `edits` (`pionc check --fix --json`), 13 mandatory lint rules (`pionc lint`), offline language docs (`pionc docs`), structured queries (`pionc query`), and built-in benchmarking/profiling (`pionc bench`, `--profile`).
- **Built-in Lean 4 verification & WebAssembly**: `#verify` + `pionc extract-lean` extracts pure Pion kernels directly to Lean 4 (`Aeneas.Std` + `lean/PionLean`); `--target wasm32` emits `.wasm` directly with zero external Wasm toolchain (including zero-JS-glue `--wasm-plugin`).
- **100% self-hosted**: pure Pion compiler (`compiler/src/`) bootstrapped from `bootstrap/pionc-seed.ssa.gz` using only a C11 compiler (`cc`) and `python3` to a bit-for-bit fixed point.

## Quick Start

Only a C11 compiler (`cc`) and `python3` are required:

```sh
sh scripts/install.sh
export PATH="$HOME/.pion/bin:$PATH"
pionc doctor
pionc init demo && cd demo && pionc check && pionc test --json && pionc run
```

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
  debug_assert(p.0 == 1 && p.1 == "a", "swap mismatch")
}
```

See [`SPEC.md`](SPEC.md) for the full language (`val struct`, `ImmArray`/`ImmBytes`, `StrView`/`BytesView`, `Strong`/`Weak`, `trait`/`dyn Trait`, `pub use`, `#into`, `#no_io`/`#render_thread`, `#verify`, `simd_*`) and [`examples/text_stats/`](examples/text_stats/) for a multi-package workspace.

---

## Core Benchmarks

Measured on **Apple M5 Max (18 cores), Darwin 27.0.0 arm64** (`main@6948ac1`, 2026-12-09) with bit-for-bit identical checksums across every language.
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

### 2. Execution Speed & Binary Size — V2 real workloads (`sh scripts/bench-v2-exec.sh`)

Full mode (1 warmup + 5 runs, median; same quiet window on 18 cores); checksums identical across all 6 languages and `1T == 4T`. Best per row in **bold**.

| Median ms (Peak RSS MB) | C (`-O2`) | MoonBit | Zig | Rust | Go | **Pion (`pionc2`)** |
|---|---:|---:|---:|---:|---:|---:|
| `json_query` (11.6 MB JSON) | 47.05 (77.0) | 68.59 (93.0) | 46.94 (81.8) | **41.56** (67.6) | 50.01 (106.9) | 50.52 (108.5) |
| `bytecode_vm` | 51.79 (2.6) | 56.42 (2.9) | 45.67 (2.7) | 49.52 (2.8) | 42.02 (10.3) | **41.51** (**2.6**) |
| `mt_log_pipeline_1t` (17.5 MB log) | 47.38 (18.7) | 72.10 (19.1) | 46.69 (18.7) | 47.34 (19.0) | **35.54** (39.6) | 46.21 (18.9) |
| `mt_log_pipeline_4t` | 39.68 (18.8) | N/A (1T) | 40.63 (18.9) | 40.66 (19.1) | **25.85** (41.8) | 32.73 (19.6) |
| 3 binaries total (stripped) | **101.1 KB** | 739.5 KB | 493.2 KB | 1.11 MB | 6.83 MB | 218.7 KB |

Strengths: Pion matches Go on `bytecode_vm` (`41.51 ms` vs `42.02 ms`, overlapping min–max ranges, lowest RSS at `2.55 MB`, beating C, Rust, Zig, and MoonBit), ranks 2nd of 5 on `mt_log_pipeline_4t` (`32.73 ms`, 17–20% faster than C, Zig, and Rust with the fewest retired instructions `653.4M` and `19.6 MB` RSS — 2.1× less than Go's `41.8 MB`), matches Zig/Rust/C on `mt_log_pipeline_1t` (`46.21 ms`, overlapping range with Zig `46.69 ms`, beating MoonBit at `18.9 MB` RSS), beats MoonBit and tracks Go within ~1% (`+1.02%`) on `json_query` (`50.52 ms` vs Go `50.01 ms`, fewer retired instructions `915.5M` than C and Go), and emits `218.7 KB` total stripped across all 3 binaries (second only to C; `hello` stripped: `50.1 KB`, see [`benchmarks/README.md`](benchmarks/README.md)). Weaknesses: Pion trails Go on `mt_log_pipeline` (1T and 4T), trails Rust, Zig, C, and Go on `json_query` (`50.52 ms`, 22% slower than Rust), uses higher peak RSS on `json_query` (`108.5 MB`), and does not perform automatic SIMD vectorization in QBE (explicit `simd_*` primitives are provided instead).

### 3. Agent-in-the-Loop Evaluation (`sh benchmarks/agent_eval/run.sh`)

12 engineering tasks and 12 error-class probes per language (`48/48` tasks pass, `48/48` probes verified; `t06` tests all 3 packages across all 4 languages via `pionc2 test --deps`, with unique per-run source edits so Pion/Rust/MoonBit cold binaries are never-launched — Go folds `n+1 - n` to an identical binary; full report in [`benchmarks/agent_eval/SUMMARY.md`](benchmarks/agent_eval/SUMMARY.md)). Shared-host 1-min load was elevated (run in order Pion → MoonBit → Rust → Go; edit loop: ~40 for Pion/MoonBit/Rust, ~95 for Go; 5-worktree phase: 63–95; per-language loads in `results.json`) — compare ratios rather than absolute ms. Best per row in **bold**.

| Metric | **Pion (`pionc2`)** | MoonBit | Rust | Go |
|---|---:|---:|---:|---:|
| Error classes caught before running (of 12) | **12** | 10 | 10 | 8 |
| Machine-applicable edits / 1-step clean fixes | **12 / 9** | 0 / 0 | 4 / 2 | 0 / 0 |
| Median `check --json` latency (ms) | **10.6** | 75.8 | 126.0 | 228.6 |
| First (cold) test run, `t06` (3 pkgs, ms) | **459.1** | 2,062.8 | 1,808.5 | 8,235.9 |
| Private body edit → tests green (ms) | 339.5 | 1,067.0 | 3,497.9 | **247.3** |
| Exported-signature edit → tests green (ms) | **341.2** | 937.2 | 1,662.0 | 474.5 |
| 5 worktrees check+test concurrently, cold (ms) | **577.8** | 8,052.7 | 4,188.6 | 29,158.3 |
| Build artifacts inside 5 worktrees (MB) | **0.0** | 42.0 | 63.8 | **0.0** |

3 of Pion's 12 machine edits require a second step (`e07` trait impl body, `e08` locked access inside `Mutex`, `e10` caller passing `world`), and Pion vs Go ordering on single-worktree edit→test loops varies with host load (Go's cached private-body edit loop is faster here than macOS Mach-O relink + ad-hoc launch).

> **More benchmarks & dogfood apps**: see [`benchmarks/README.md`](benchmarks/README.md) (V1 classic kernels, 10k LOC compile, and Linux/macOS dogfood servers `http_event_server`, `http_kv_service`, `pion_station`), [`benchmarks/related_post_gen/README.md`](benchmarks/related_post_gen/README.md), and [`examples/`](examples/).

---

## Core CLI

Run `pionc --help` or `pionc docs cli` for every flag.

| Command | Purpose |
|---|---|
| `pionc check [--fix] [--json]` | Type, exhaustiveness, `Result`, `Send`, `World`, `#no_io`, and `#verify` checks with machine-applicable `edits` |
| `pionc lint [--fix] [--json]` | 14 mandatory anti-footgun lint rules (`L_*`, no suppression; [`docs/diagnostics.md`](docs/diagnostics.md)) |
| `pionc build [--release] [--target <t>]` | Build native binaries, `.o`, `.a`, `.dylib`/`.so`/`.dll`, `.wasm`, or zero-JS-glue `--wasm-plugin` / `--emit-web-rt` |
| `pionc run [--release] [-e <code> \| - \| path]` | Build and run a package, workspace member, file, or AOT script (`-e`, stdin `-`, shebang) |
| `pionc test [--release] [--json] [--filter <s>]` | Parallel CAS-cached workspace/package test runner (`--no-deps`, `--only-pkg`, `--isolate`) |
| `pionc bench [--save \| --compare] [--profile]` / `pionc profile` | Clean `--release` benchmarks (`±3%` noise band) and CPU/alloc/RC profiling with `hints[]` |
| `pionc query defs\|sig\|callers\|deps\|analyze` / `doc` / `docs` | Workspace symbol/call-graph/type queries, public API JSON, and built-in offline reference |
| `pionc extract-lean --out <dir>` | Extract `#verify` functions to Lean 4 (`Aeneas.Std` + `lean/PionLean`) |
| `pionc diag wasm-size <file.wasm>` / `native-size <bin>` | Inspect and diff `.wasm` or native ELF64/Mach-O64 section, package, and symbol sizes |
| `pionc fmt` / `init` / `search` / `add` / `remove` / `update` / `fetch` / `doctor` / `cache` | Formatter, templates (`cli`, `service`, `invar-app`), registry package management, and CAS maintenance |

## Targets, Standard Library & Ecosystem

- **Targets**: macOS (`arm64_apple`, `amd64_apple`), Linux (`amd64_sysv`, `arm64`, `rv64`), Windows (`amd64_win`, `arm64_win`), iOS (`ios_arm64`, `ios_sim_arm64`), Android (`android_arm64`, `android_x64`), and Web (`wasm32` + `runtime/pion_wasm_rt_web.mjs` + `--wasm-plugin`).
- **Standard library (`std/`)**: ships with `pionc` (`fs = { std = true }` in `pion.toml`, never pinned in `pion.lock`); `pionc docs std` lists the packages with these same summaries and `pionc docs fs::read_file` shows one signature.
  - `std/cmdtest`: End-to-end tests of command-line programs from `test "name" (w : World)` blocks.
  - `std/dial`: TCP connect with a deadline.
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
  - `std/tls`: System-native TLS 1.2/1.3 client and server with zero OpenSSL dependency on macOS, iOS, Android, …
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
