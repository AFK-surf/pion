# `relman-min` in five languages: results

The same program (`SPEC.md`) in ten implementations: Pion (four variants), Rust (two), Go (two), Zig and C.
Every one passes every case of `check.py` byte for byte before anything is measured; a row that fails is not measured.
Reproduce with `python3 benchmarks/cli_rosetta/run.py --pionc <pionc>` (the rows), `report.py` (the tables) and `cross.py` (the five-target build).
How lines and dependencies are counted is in `SPEC.md` (Measured, item 6).

## Machines and toolchains (2026-12-10)

| | Linux x86_64 | macOS ARM64 |
|---|---|---|
| Machine | cloud VM, 2 vCPU Intel Xeon @ 2.00 GHz, otherwise idle (load 1–4), transparent huge pages `madvise` | builds: Apple M5 Max (shared, load 70–95); start-up, RSS and download: Apple M4 Mac mini (load 4–5), the same binaries |
| OS | Ubuntu 24.04, kernel 6.6, glibc 2.39 | macOS 27.0.1 (builds), 27.2 (timing) |
| Pion | this branch (`pionc_linux` from `test-linux.sh --bootstrap-only`) | the same (`out/pionc2`) |
| Rust | rustc / cargo 1.100.1 | rustc / cargo 1.100.0 |
| Go | 1.27.3 | 1.27.3 |
| Zig | 0.17.1 | 0.17.1 (the timed Zig binaries rebuilt with `-mcpu=apple_m4`: the M5 build stops with an illegal instruction on the M4) |
| C | GCC 13.3, system libcurl 8 (OpenSSL) | Apple clang 21.0.0, system libcurl |

Build flags: Pion `pionc build --release --strip`; Rust `opt-level = "z"`, LTO, one codegen unit, `panic = "abort"`, `strip`; Go `-trimpath -ldflags=-s -w`; Zig `-OReleaseSmall -fstrip`; C `cc -Os` + `strip`.

Timings are the **median** of 1000 runs (and the minimum) of a fork + exec + wait loop (`launch.c`, stdio on `/dev/null`; a run that exits non-zero fails the measurement).
RSS is the median of the 1000 peak RSS values.
The download is 100 MiB from a server on the same machine, written as it arrives into a new file created exclusively beside the target and renamed into place, with no `fsync`, in every implementation; every write (and buffer flush) is checked for errors, and the close too except in the two Rust versions (`std::fs::File` reports no error on close) and Zig (`File.close` returns nothing). The tables give the median time and the median peak RSS of 5 runs.
Build: cold from an empty build cache (dependencies already downloaded); edit = the rebuild after the same one-line source edit in every implementation, the program name in the line `--version` prints (the rebuilt binary must exit 0 printing `relman-mini 0.1.0`); comment = the rebuild after appending a comment line. Both start from the original sources built into the warm cache, and run on a scratch copy of the sources.
Build times on macOS come from a shared machine under heavy load and are only indicative (Rust + lexopt took longer to rebuild than to build cold there); the Linux ones are from the idle 2-core VM.
Each table's compiler, source commit and binary digests are in the run's JSON (`identity`, `sha256`) and printed by `report.py`; the macOS Zig binaries were timed after a rebuild with `-mcpu=apple_m4` (see the toolchain table), so their digest differs from the one sized.

## Linux x86_64

| Implementation | Size | × smallest | `--version` median / min (ms) | `--help` median / min (ms) | syscalls (`--version`) | RSS `--version` (MiB) | 100 MiB download, median of 5: RSS (MiB) / s | Build cold / edit / comment (s) | Lines | Deps direct / total | Dynamic deps | glibc floor |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---|---|
| **pion (cli 0.3.1)** | 277.2 KB | ×12.2 | 0.86 / 0.72 | 0.86 / 0.73 | 57 | 2.1 | 2.4 / 0.10 | 3.16 / 0.13 / 0.13 | 166 | 1 / 3 (+10 std) | libm, libc | 2.34 |
| **pion (hand-written args)** | 215.6 KB | ×9.5 | 0.81 / 0.69 | 0.81 / 0.69 | 57 | 2.0 | 2.4 / 0.10 | 2.39 / 0.11 / 0.10 | 187 | 0 / 0 (+10 std) | libm, libc | 2.34 |
| **pion (cli_lex)** | 223.8 KB | ×9.8 | 0.84 / 0.69 | 0.82 / 0.69 | 57 | 2.0 | 2.5 / 0.10 | 3.92 / 0.11 / 0.11 | 174 | 1 / 1 (+10 std) | libm, libc | 2.34 |
| **pion (size first: cli_lex + fetch::minimal)** | 207.4 KB | ×9.1 | 0.83 / 0.69 | 0.82 / 0.70 | 57 | 2.0 | 2.5 / 0.10 | 2.40 / 0.11 / 0.12 | 180 | 1 / 1 (+10 std) | libm, libc | 2.34 |
| rust clap + ureq (rustls) | 2.67 MB | ×117.4 | 1.04 / 0.89 | 1.11 / 0.93 | 71 | 3.2 | 3.5 / 0.10 | 102.79 / 15.83 / 15.24 | 190 | 5 / 55 | libgcc_s, libc | 2.39 |
| rust lexopt + minreq (OpenSSL) | 504.7 KB | ×22.2 | 1.72 / 1.27 | 1.45 / 1.27 | 92 | 3.6 | 3.8 / 1.06 | 21.84 / 5.82 / 5.90 | 323 | 4 / 20 | libssl, libcrypto, libgcc_s, libc | 2.39 |
| go cobra + net/http | 9.26 MB | ×407.2 | 2.90 / 2.51 | 2.77 / 2.40 | 325 | 8.4 | 9.8 / 0.21 | 36.97 / 0.66 / 0.69 | 261 | 1 / 7 | libc | 2.34 |
| go flag + net/http | 6.88 MB | ×302.6 | 2.51 / 2.18 | 2.74 / 2.17 | 323 | 6.6 | 8.1 / 0.16 | 33.42 / 0.55 / 0.57 | 313 | 0 / 0 | libc | 2.34 |
| zig std (+ std.http) | 613.5 KB | ×27.0 | 0.56 / 0.46 | 0.55 / 0.46 | 34 | 0.5 | 1.0 / 0.08 | 29.78 / 25.30 / 26.35 | 214 | 0 / 0 | none (static) | – |
| c getopt + libcurl | 22.7 KB | ×1.0 | 4.70 / 3.84 | 4.40 / 3.86 | 366 | 7.5 | 10.0 / 0.10 | 0.32 / 0.34 / 0.32 | 363 | 1 / 1 (system libcurl) | libcurl, libc | 2.34 |

The four Pion rows differ by up to 0.05 ms in `--version` start-up (0.81–0.86 ms) in this run; between runs the same binary moves by about as much (the previous run had 0.85–0.92 ms), so the rows do not rank the argument parsers.
The C, Go, Rust and Zig line counts grew in this run: their configs are now read whole (C and Rust + lexopt parse a full JSON object of strings instead of a fixed-size subset; C refuses a `\u0000` escape, which its NUL-terminated strings could not write back, and leaves such a file as it is) and written through a temporary file created exclusively, as `check.py` now requires.

The Go rows link libc because `net` uses the cgo resolver; with `CGO_ENABLED=0` they are static.
The glibc floor of a native Pion build is the host's default; `--target amd64_sysv-gnu.2.28` gives 2.28.
`+10 std`: the standard-library packages a Pion row uses, which ship with `pionc` and are not counted as dependencies (as Go's and Rust's standard libraries are not).

## macOS ARM64

| Implementation | Size | × smallest | `--version` median / min (ms) | `--help` median / min (ms) | RSS `--version` (MiB) | 100 MiB download, median of 5: RSS (MiB) / s | Build cold / edit / comment (s) | Lines | Deps direct / total | Dynamic deps |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---|---|
| **pion (cli 0.3.1)** | 331.0 KB | ×9.1 | 2.00 / 1.64 | 1.91 / 1.64 | 2.0 | 2.3 / 0.10 | 0.73 / 0.09 / 0.11 | 166 | 1 / 3 (+10 std) | libSystem |
| **pion (hand-written args)** | 254.8 KB | ×7.0 | 2.02 / 1.63 | 1.97 / 1.67 | 1.9 | 2.2 / 0.07 | 0.57 / 0.08 / 0.09 | 187 | 0 / 0 (+10 std) | libSystem |
| **pion (cli_lex)** | 255.7 KB | ×7.0 | 2.08 / 1.75 | 2.06 / 1.62 | 1.9 | 2.3 / 0.14 | 0.63 / 0.08 / 0.08 | 174 | 1 / 1 (+10 std) | libSystem |
| **pion (size first: cli_lex + fetch::minimal)** | 255.5 KB | ×7.0 | 2.04 / 1.66 | 1.97 / 1.66 | 1.9 | 2.2 / 0.09 | 0.57 / 0.08 / 0.13 | 180 | 1 / 1 (+10 std) | libSystem |
| rust clap + ureq (rustls) | 1.88 MB | ×51.7 | 2.19 / 1.84 | 2.30 / 1.87 | 2.5 | 3.0 / 0.13 | 33.62 / 23.45 / 27.46 | 190 | 5 / 55 | libiconv, libSystem |
| rust lexopt + minreq (Security.framework) | 442.0 KB | ×12.2 | 3.19 / 2.56 | 3.23 / 2.60 | 5.6 | 5.7 / 0.50 | 25.96 / 64.76 / 101.37 | 323 | 4 / 18 | Security, libiconv, CoreFoundation, libSystem |
| go cobra + net/http | 8.75 MB | ×240.9 | 4.27 / 3.49 | 4.03 / 3.43 | 11.4 | 12.1 / 0.15 | 71.34 / 3.02 / 2.06 | 261 | 1 / 7 | libSystem, libresolv, CoreFoundation, Security |
| go flag + net/http | 6.44 MB | ×177.4 | 4.03 / 3.11 | 3.80 / 3.18 | 10.0 | 11.0 / 0.14 | 22.02 / 0.68 / 0.55 | 313 | 0 / 0 | libSystem, libresolv, CoreFoundation, Security |
| zig std (+ std.http) | 602.6 KB | ×16.6 | 2.02 / 1.69 | 1.97 / 1.63 | 2.0 | 2.2 / 0.12 | 45.26 / 22.70 / 17.32 | 214 | 0 / 0 | libSystem |
| c getopt + libcurl | 36.3 KB | ×1.0 | 2.66 / 2.15 | 2.66 / 2.19 | 5.4 | 7.3 / 0.22 | 0.14 / 0.14 / 0.13 | 363 | 1 / 1 (system libcurl) | libcurl, libSystem |

The macOS timings are the second of two runs on the Mac mini; the first, at load 6–7, had single outliers (Zig `--version` 3.48 ms, Rust + clap `--help` 3.58 ms, the C `hello` 3.21 ms) and otherwise agreed within about 0.2 ms, so differences of that size rank nothing. The download times (0.07–0.50 s) rank nothing either; the RSS column is stable.

Since the network rework, a Pion executable on macOS links only libSystem: the Apple TLS frameworks are loaded on the first HTTPS request, so `--version` starts as fast as a `hello`.
macOS sizes move in 16 KB steps (ARM64 Mach-O segments are page aligned): compare small differences with `pionc diag native-size`, not file sizes.

## Reference programs

Stripped size, and start-up and RSS with no arguments (the HTTPS ones would GET `example.com` and are not timed).
They show what the argument parser and the HTTPS client cost on their own, against `hello`.

| Program | Linux size | Linux start-up median / min (ms) | Linux RSS (MiB) | macOS size | macOS start-up median / min (ms) | macOS RSS (MiB) |
|---|---:|---:|---:|---:|---:|---:|
| pion: hello | 35.0 KB | 0.76 / 0.64 | 1.8 | 51.8 KB | 1.76 / 1.40 | 1.7 |
| pion: + args (cli 0.3.1) | 96.5 KB (+61.5) | 0.80 / 0.68 | 1.9 | 111.1 KB (+59.3) | 1.81 / 1.45 | 1.9 |
| pion: + https (std/fetch) | 150.0 KB (+115.0) | – | – | 181.2 KB (+129.4) | – | – |
| rust: hello | 281.9 KB | 0.96 / 0.70 | 1.8 | 285.9 KB | 1.80 / 1.46 | 1.7 |
| rust: + args (clap) | 476.8 KB (+194.9) | 0.95 / 0.73 | 2.1 | 419.6 KB (+133.7) | 1.88 / 1.56 | 1.9 |
| rust: + args (lexopt) | 297.3 KB (+15.4) | 0.93 / 0.77 | 1.9 | 302.7 KB (+16.8) | 1.84 / 1.52 | 1.8 |
| rust: + https (ureq, rustls) | 2.37 MB (+2.08 MB) | – | – | 1.66 MB (+1.37 MB) | – | – |
| rust: + https (minreq, native-tls) | 425.2 KB (+143.2) | – | – | 390.0 KB (+104.1) | – | – |
| go: hello | 1.51 MB | 1.19 / 1.02 | 1.8 | 1.57 MB | 2.25 / 1.86 | 4.1 |
| go: + args (cobra) | 2.52 MB (+1.02 MB) | 2.18 / 1.89 | 4.5 | 2.52 MB (+0.95 MB) | 2.38 / 2.01 | 4.9 |
| go: + args (flag) | 1.59 MB (+78 KB) | 1.21 / 1.02 | 2.0 | 1.66 MB (+84 KB) | 2.41 / 2.02 | 4.2 |
| go: + https (net/http) | 5.94 MB (+4.43 MB) | – | – | 5.60 MB (+4.03 MB) | – | – |
| zig: hello | 150.0 KB | 0.54 / 0.45 | 0.4 | 166.2 KB | 2.02 / 1.70 | 1.8 |
| zig: + args (std) | 150.5 KB (+0.5) | 0.52 / 0.44 | 0.4 | 166.2 KB (+0) | 1.99 / 1.64 | 1.8 |
| zig: + https (std.http) | 482.9 KB (+332.9) | – | – | 476.5 KB (+310.3) | – | – |
| c: hello | 14.5 KB | 0.72 / 0.59 | 1.2 | 33.4 KB | 1.84 / 1.37 | 1.7 |
| c: + args (getopt_long) | 14.6 KB (+0.1) | 0.75 / 0.66 | 1.5 | 33.6 KB (+0.2) | 1.71 / 1.34 | 1.7 |
| c: + https (libcurl) | 14.5 KB (±0) | – | – | 33.7 KB (+0.3) | – | – |

## Distribution

Five targets (macOS ARM64, Linux x86_64 / ARM64 gnu 2.28, Windows x86_64 / ARM64) from the macOS machine, with only the toolchains above installed (`cross.py`; no cross linkers, sysroots or target libraries added):

| | Commands | macOS arm64 | Linux x86_64 | Linux arm64 | Windows x86_64 | Windows arm64 |
|---|---:|---|---|---|---|---|
| **Pion** (`pionc build --target a,b,c,d,e`, 5.8 s cold) | 1 | 331.0 KB | 273.8 KB | 263.4 KB | 340.5 KB | 293.9 KB |
| Go (`GOOS` / `GOARCH`, `CGO_ENABLED=0`) | 5 | 6.44 MB | 6.84 MB | 6.29 MB | this implementation is POSIX-only¹ | this implementation is POSIX-only¹ |
| Zig (`-target`) | 5 | 602.7 KB | 638.0 KB | 583.2 KB | this implementation is POSIX-only¹ | this implementation is POSIX-only¹ |
| Rust (`cargo build --target`), with no target toolchain or libraries installed beyond the host's | 5 | ok | needs a target OpenSSL (or rustls) | needs a target OpenSSL (or rustls) | needs MinGW `dlltool` | needs the target's `std` (`rustup target add`) |
| C (`zig cc -target`), with no target libcurl installed | 5 | needs a target libcurl | ← | ← | ← | ← |

¹ A limit of the implementations written here, not of Go or Zig: they use POSIX signals and process groups for `run` (`syscall.Kill`, `sigaction`), and a Windows build needs its own code path for that (build tags / `builtin.os`).
The Pion program is one source for all five: `std/proc` and `std/os` carry the per-OS difference.

Pion's Windows executables need the system DLLs only (KERNEL32, WS2_32, Secur32, CRYPT32 and the UCRT `api-ms-win-crt-*` set), checked with `pionc diag deps`.

## Where Pion leads and where it lags

Leads:

- **Build time** (Linux): 0.11–0.13 s after the one-line edit of `--version`, against 0.55–0.66 s (Go), 5.8–15.8 s (Rust) and 25 s (Zig); only C (0.34 s) is in the same class (a comment edit gives the same picture).
  Cold: 2.4–3.9 s, against 22–103 s (Rust), 33–37 s (Go) and 30 s (Zig); C takes 0.32 s.
- **Size among self-contained HTTPS clients**: 207–277 KB (Linux), against 505 KB (Rust + minreq), 614 KB (Zig), 2.67 MB (Rust + ureq) and 6.9–9.3 MB (Go).
  Only C is smaller, and only because the whole HTTP stack is the system's libcurl.
- **Start-up** (Linux): 0.81–0.86 ms, ahead of Rust (1.04 / 1.72 ms), Go (2.5–2.9 ms) and C + libcurl (4.7 ms: libcurl's constructor and the libraries it loads); behind Zig only (0.56 ms).
  On macOS all four Pion rows start in 2.00–2.08 ms with 1.9–2.0 MiB, level with Zig (2.02 ms) and Rust + clap (2.19 ms), ahead of C (2.66 ms), Rust + minreq (3.19 ms) and Go (4.0–4.3 ms).
- **Streamed download** (median of 5): 2.4–2.5 MiB RSS on Linux, second only to Zig (1.0 MiB), against 3.5–3.8 (Rust), 8.1–9.8 (Go) and 10.0 (C).
  On Linux every implementation takes 0.08–0.21 s except Rust + minreq (1.06 s).
- **Source**: 166 lines with `cli`, the shortest (Rust + clap 190); the same source builds for all five targets.

Lags:

- **Start-up against Zig** (Linux): 0.86 vs 0.56 ms, 57 vs 34 system calls, 2.1 vs 0.5 MiB (Zig is static, with no libc).
  A Pion `hello` takes 0.76 ms / 1.8 MiB, against C's 0.72 ms / 1.2 MiB.
- **The argument parser's size**: `cli` 0.3.1 adds 61.5 KB to `hello`, against 15 KB for lexopt, 78 KB for Go `flag` and about 0 for getopt and Zig's iterator (clap 195 KB, cobra 1 MB).
  `cli_lex` adds 8.2 KB to `relman-min` against hand-written parsing.
- **Size against C + system libcurl**: 9–12× on Linux, 7–9× on macOS, because Pion carries its HTTP client and the C program does not.

## Notes on the measurements

- RSS is the median of 1000 runs: with transparent huge pages set to `always`, 1–4 % of Pion runs map a 2 MiB huge page in the runtime's 8 MiB slab region and the maximum jumps by exactly that.
  The Linux VM runs `madvise` and shows no outliers.
- `ru_maxrss` after `fork` + `exec` is the larger of the child before exec and after, so the launcher is a small C program, never a large one (Python).
- The download RSS moves in 128 KiB steps between runs: the 5 runs of `pion (cli 0.3.1)` on Linux gave 2.38–2.50 MiB here (2.50 MiB in each run of the previous one).
- What each HTTP client does by default, from its source or manual (versions as built here).
  The three Pion rows with `fetch::request()` use the same configuration, so their argument-parser increments compare like with like; `pion (size first)` uses `fetch::minimal()` with only what SPEC.md needs.

  | Client (row) | Proxy settings from the environment | Redirects |
  |---|---|---|
  | Go `net/http` default client (go_flag, go_cobra) | yes (`DefaultTransport.Proxy = ProxyFromEnvironment`) | followed, at most 10 (`defaultCheckRedirect`) |
  | libcurl (c) | yes (`http_proxy`, `https_proxy`, `all_proxy`, `no_proxy`; CURLOPT_PROXY(3)) | not followed (`CURLOPT_FOLLOWLOCATION` defaults to 0; `relman_min.c` does not set it) |
  | minreq 2.14.1 (rust_lexopt, features `https-native`) | only with its `proxy` feature, which is not enabled | followed, at most 100 |
  | ureq 3.6.0 (rust_clap) | yes (`Proxy::try_from_env()` in the default config) | followed, at most 10 |
  | Zig 0.17.1 `std.http.Client` (zig) | only after `initDefaultProxies`, which `main.zig` does not call | followed, at most 3, for requests without a payload |
  | Pion `fetch::request()` (pion rows) | yes | followed, at most 10 (`DEFAULT_MAX_REDIRECTS`) |
  | Pion `fetch::minimal()` (pion size first) | no | a `3xx` is returned; `follow_redirects(req, 10)` turns following on, `allow_http` plain `http` |

## Targets for Pion

"Measured" is this run (Linux unless marked).
The two absolute size targets (≤ 240 KB with `cli`, ≤ 180 KB with a lexer-only package) are withdrawn and kept here only as history: they assumed that linking `std/fetch` paths on demand would save about 29 KB for this program; it uses every one of those paths (plain `http`, redirects, proxy), so nothing was saved.

| Measure | Target | Measured | Met |
|---|---:|---|---|
| macOS `--version` start-up / RSS | ≤ 2.3 ms / ≤ 2.5 MiB | 2.00 ms / 2.0 MiB | yes |
| Linux `--version` start-up | ≤ 0.75 ms | 0.86 ms with `cli` (hand-written arguments 0.81 ms, a Pion `hello` 0.76 ms; 0.92 / 0.85 / 0.83 ms in the previous run on the same VM type) | no |
| Linux 100 MiB download RSS | ≤ 2.5 MiB | 2.38 MiB median, 2.38–2.50 MiB over the 5 runs (the previous run: 2.50 MiB in all 5) | yes, at the limit |
| Full `cli` over hand-written arguments | ≤ +40 KB | +61.6 KB (277,176 − 215,576 B) | no |
| `cli_lex` over hand-written arguments | ≤ +10 KB | +8.2 KB (223,768 − 215,576 B) | yes |
| Five targets from one machine | 1 command, 5 / 5 | 1 command, 5 / 5 | yes |
| *Withdrawn:* size with `cli` | ≤ 240 KB | 277.2 KB | – |
| *Withdrawn:* size with a lexer-only package | ≤ 180 KB | 223.8 KB (`cli_lex`); 207.4 KB size first | – |

Measured, with no target set:

| Measure | Measured |
|---|---|
| HTTPS client (`std/fetch`) over `hello` | +115.0 KB (149,960 − 34,984 B) |
| Build after the one-line `--version` edit / cold, `relman-min` with `cli` | 0.13 s / 3.16 s (2-core VM) |

A program that calls `json::parse` (as `relman-min` does for its config file) is about 3.6 KB larger than before the JSON reader rework (`std/json` +2,866 B code, +880 B data): the old interface now runs on the streaming reader, whose numbers are correctly rounded.
