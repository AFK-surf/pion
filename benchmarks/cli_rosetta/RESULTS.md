# `relman-min` in five languages: results

The same program (`SPEC.md`) in ten implementations: Pion (four variants), Rust (two), Go (two), Zig and C.
Every one passes every check of `check.py` before anything is measured; a row that fails is not measured.
What each check compares (exact bytes, a file as parsed JSON, an exit code, or only that stderr is not empty) is listed case by case in `SPEC.md` ("What `check.py` compares").
A fifth Pion variant, on the `argp` package, was added later and measured on another machine: it is in its own section ("Added later: `argp` 0.1.0"), not in these tables.
Reproduce with `python3 benchmarks/cli_rosetta/run.py --pionc <pionc>` (the rows), `report.py` (the tables) and `cross.py` (the five-target build).
How lines and dependencies are counted is in `SPEC.md` (Measured, item 6).

## Machines and toolchains (2026-12-10)

| | Linux x86_64 | macOS ARM64 |
|---|---|---|
| Machine | cloud VM, 2 vCPU Intel Xeon @ 2.00 GHz, otherwise idle (load 2–5), transparent huge pages `madvise` | builds: Apple M5 Max (shared, load 85–105); start-up, RSS and download: Apple M4 Mac mini (load 11–14), the same binaries |
| OS | Ubuntu 24.04, kernel 6.6, glibc 2.39 | macOS 27.0.1 (builds), 27.2 (timing) |
| Pion | this branch (`pionc_linux` from `test-linux.sh --bootstrap-only`) | the same (`out/pionc2`) |
| Rust | rustc / cargo 1.100.1 | rustc / cargo 1.100.0 |
| Go | 1.27.3 | 1.27.3 |
| Zig | 0.17.1 | 0.17.1 (the timed Zig binaries rebuilt with `-mcpu=apple_m4`: the M5 build stops with an illegal instruction on the M4) |
| C | GCC 13.3, system libcurl 8 (OpenSSL) | Apple clang 21.0.0, system libcurl |
| Linker (Pion, C) | GNU ld 2.42 (bfd), the system's: no `ld.lld` or `ld.mold` installed, so `pionc` does not switch (the other languages' linkers are not recorded) | the system `ld` |

Build flags: Pion `pionc build --release --strip`; Rust `opt-level = "z"`, LTO, one codegen unit, `panic = "abort"`, `strip`; Go `-trimpath -ldflags=-s -w`; Zig `-OReleaseSmall -fstrip`; C `cc -Os` + `strip`.

Timings are the **median** of 1000 runs (and the minimum) of a fork + exec + wait loop (`launch.c`, stdio on `/dev/null`; a run that exits non-zero fails the measurement).
RSS is the median of the 1000 peak RSS values.
The download is 100 MiB from a server on the same machine, written as it arrives into a new file created exclusively beside the target and renamed into place, with no `fsync`, in every implementation; every write (and buffer flush) is checked for errors, and the close too except in the two Rust versions (`std::fs::File` reports no error on close) and Zig (`File.close` returns nothing). The tables give the median time and the median peak RSS of 5 runs.
Build: cold from an empty build cache (dependencies already downloaded); edit = the rebuild after the same one-line source edit in every implementation, the program name in the line `--version` prints (the rebuilt binary must exit 0 printing `relman-mini 0.1.0`); comment = the rebuild after appending a comment line. Both start from the original sources built into the warm cache, and run on a scratch copy of the sources.
Build times on macOS come from a shared machine under load and are only indicative; the Linux ones are from the idle 2-core VM.
Each table's compiler, source commit and binary digests are in the run's JSON (`identity`, `sha256`) and printed by `report.py`; the macOS Zig binaries were timed after a rebuild with `-mcpu=apple_m4` (see the toolchain table), so their digest differs from the one sized.

## Linux x86_64

| Implementation | Size | × smallest | `--version` median / min (ms) | `--help` median / min (ms) | syscalls (`--version`) | RSS `--version` (MiB) | 100 MiB download, median of 5: RSS (MiB) / s | Build cold / edit / comment (s) | Lines | Deps direct / total | Dynamic deps | glibc floor |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---|---|
| **pion (cli 0.3.1)** | 281.3 KB | ×12.4 | 0.79 / 0.71 | 0.81 / 0.72 | 56 | 2.1 | 2.4 / 0.09 | 2.64 / 0.13 / 0.12 | 230 | 1 / 3 (+10 std) | libm, libc | 2.34 |
| **pion (hand-written args)** | 219.7 KB | ×9.7 | 0.74 / 0.66 | 0.87 / 0.67 | 57 | 2.0 | 2.4 / 0.11 | 2.21 / 0.10 / 0.10 | 256 | 0 / 0 (+10 std) | libm, libc | 2.34 |
| **pion (cli_lex)** | 227.9 KB | ×10.0 | 0.75 / 0.67 | 0.76 / 0.67 | 57 | 2.0 | 2.5 / 0.09 | 2.85 / 0.10 / 0.10 | 243 | 1 / 1 (+10 std) | libm, libc | 2.34 |
| **pion (size first: cli_lex + fetch::minimal)** | 211.5 KB | ×9.3 | 0.76 / 0.67 | 0.76 / 0.67 | 57 | 2.0 | 2.5 / 0.09 | 2.16 / 0.11 / 0.10 | 249 | 1 / 1 (+10 std) | libm, libc | 2.34 |
| rust clap + ureq (rustls) | 2.67 MB | ×117.4 | 0.99 / 0.89 | 1.06 / 0.92 | 71 | 3.2 | 3.5 / 0.17 | 94.67 / 13.72 / 14.13 | 193 | 5 / 55 | libgcc_s, libc | 2.39 |
| rust lexopt + minreq (OpenSSL) | 504.7 KB | ×22.2 | 1.33 / 1.26 | 1.32 / 1.25 | 92 | 3.6 | 3.8 / 0.98 | 18.57 / 5.03 / 5.07 | 323 | 4 / 20 | libssl, libcrypto, libgcc_s, libc | 2.39 |
| go cobra + net/http | 9.26 MB | ×407.2 | 2.70 / 2.48 | 2.69 / 2.44 | 302 | 8.4 | 9.8 / 0.18 | 34.41 / 0.60 / 0.59 | 265 | 1 / 7 | libc | 2.34 |
| go flag + net/http | 6.88 MB | ×302.6 | 2.33 / 2.12 | 2.33 / 2.14 | 317 | 6.6 | 8.0 / 0.09 | 31.58 / 0.52 / 0.52 | 317 | 0 / 0 | libc | 2.34 |
| zig std (+ std.http) | 613.6 KB | ×27.0 | 0.50 / 0.45 | 0.51 / 0.45 | 35 | 0.5 | 1.0 / 0.08 | 27.23 / 23.95 / 24.10 | 222 | 0 / 0 | none (static) | – |
| c getopt + libcurl | 22.7 KB | ×1.0 | 4.27 / 3.69 | 3.94 / 3.67 | 366 | 7.5 | 9.8 / 0.09 | 0.31 / 0.30 / 0.41 | 381 | 1 / 1 (system libcurl) | libcurl, libc | 2.34 |

The four Pion rows differ by up to 0.05 ms in `--version` start-up (0.74–0.79 ms) in this run; between runs the same binary moves by about as much (the previous run had 0.79–0.85 ms), so the rows do not rank the argument parsers.
Line counts grew in every implementation since the previous run, the Pion ones most (by 63–69 lines): every implementation now refuses a config value that is not a string and a key or value that is not valid UTF-8 before writing, and the four Pion variants also parse the new text back before writing it and refuse unless it holds exactly the old entries and the change (`reads_back`, the same text in all four). Earlier, C and Rust + lexopt came to read their configs whole (a full JSON object of strings instead of a fixed-size subset; C refuses a `\u0000` escape, which its NUL-terminated strings could not write back, and leaves such a file as it is), and every implementation writes through a temporary file created exclusively, as `check.py` requires.

The Go rows link libc because `net` uses the cgo resolver; with `CGO_ENABLED=0` they are static.
The glibc floor of a native Pion build is the host's default; `--target amd64_sysv-gnu.2.28` gives 2.28.
`+10 std`: the standard-library packages a Pion row uses, which ship with `pionc` and are not counted as dependencies (as Go's and Rust's standard libraries are not).

## macOS ARM64

| Implementation | Size | × smallest | `--version` median / min (ms) | `--help` median / min (ms) | RSS `--version` (MiB) | 100 MiB download, median of 5: RSS (MiB) / s | Build cold / edit / comment (s) | Lines | Deps direct / total | Dynamic deps |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---|---|
| **pion (cli 0.3.1)** | 331.2 KB | ×9.1 | 2.16 / 1.79 | 2.21 / 1.85 | 2.0 | 2.3 / 0.12 | 0.67 / 0.10 / 0.16 | 230 | 1 / 3 (+10 std) | libSystem |
| **pion (hand-written args)** | 255.0 KB | ×7.0 | 2.22 / 1.75 | 2.16 / 1.79 | 1.9 | 2.2 / 0.05 | 0.76 / 0.08 / 0.11 | 256 | 0 / 0 (+10 std) | libSystem |
| **pion (cli_lex)** | 272.5 KB | ×7.5 | 2.15 / 1.78 | 2.12 / 1.83 | 1.9 | 2.3 / 0.04 | 0.59 / 0.10 / 0.09 | 243 | 1 / 1 (+10 std) | libSystem |
| **pion (size first: cli_lex + fetch::minimal)** | 255.7 KB | ×7.0 | 2.22 / 1.74 | 2.05 / 1.69 | 1.9 | 2.2 / 0.04 | 0.65 / 0.10 / 0.08 | 249 | 1 / 1 (+10 std) | libSystem |
| rust clap + ureq (rustls) | 1.88 MB | ×51.7 | 2.42 / 1.91 | 2.40 / 1.94 | 2.5 | 3.0 / 0.08 | 25.15 / 9.02 / 6.74 | 193 | 5 / 55 | libiconv, libSystem |
| rust lexopt + minreq (Security.framework) | 442.0 KB | ×12.2 | 3.32 / 2.69 | 3.26 / 2.70 | 5.6 | 5.8 / 0.47 | 4.14 / 2.56 / 2.86 | 323 | 4 / 18 | Security, libiconv, CoreFoundation, libSystem |
| go cobra + net/http | 8.75 MB | ×240.9 | 4.59 / 3.94 | 5.69 / 3.95 | 11.5 | 12.3 / 0.12 | 4.93 / 0.33 / 0.27 | 265 | 1 / 7 | libSystem, libresolv, CoreFoundation, Security |
| go flag + net/http | 6.44 MB | ×177.4 | 4.28 / 3.27 | 4.22 / 3.46 | 10.0 | 11.1 / 0.12 | 4.31 / 0.28 / 0.31 | 317 | 0 / 0 | libSystem, libresolv, CoreFoundation, Security |
| zig std (+ std.http) | 602.4 KB | ×16.6 | 2.08 / 1.77 | 2.24 / 1.78 | 2.0 | 2.2 / 0.04 | 14.12 / 14.21 / 79.60 | 222 | 0 / 0 | libSystem |
| c getopt + libcurl | 36.3 KB | ×1.0 | 2.96 / 2.48 | 3.23 / 2.52 | 5.5 | 7.3 / 0.14 | 0.34 / 0.43 / 0.40 | 381 | 1 / 1 (system libcurl) | libcurl, libSystem |

The macOS timings are the second of two runs on the Mac mini (load 11–14); the first, while the machine was busier, was slower on 30 of 32 rows (by 1.5 ms at the median, up to 4.7 ms) and is not used. Within one run, differences of a few tenths of a millisecond rank nothing (Go + cobra's `--help`, 5.69 ms against 4.59 ms for `--version`, is one such outlier); the download times (0.04–0.47 s) rank nothing either; the RSS column is stable.

Since the network rework, a Pion executable on macOS links only libSystem: the Apple TLS frameworks are loaded on the first HTTPS request, so `--version` starts as fast as a `hello`.
macOS sizes move in 16 KB steps (ARM64 Mach-O segments are page aligned): compare small differences with `pionc diag native-size`, not file sizes.

## Reference programs

Stripped size, and start-up and RSS with no arguments (the HTTPS ones would GET `example.com` and are not timed).
They show what the argument parser and the HTTPS client cost on their own, against `hello`.

| Program | Linux size | Linux start-up median / min (ms) | Linux RSS (MiB) | macOS size | macOS start-up median / min (ms) | macOS RSS (MiB) |
|---|---:|---:|---:|---:|---:|---:|
| pion: hello | 35.0 KB | 0.71 / 0.63 | 1.8 | 51.8 KB | 1.71 / 1.41 | 1.7 |
| pion: + args (cli 0.3.1) | 96.5 KB (+61.5) | 0.80 / 0.67 | 1.9 | 111.1 KB (+59.3) | 1.99 / 1.51 | 1.9 |
| pion: + https (std/fetch) | 150.0 KB (+115.0) | – | – | 181.2 KB (+129.4) | – | – |
| rust: hello | 281.9 KB | 0.78 / 0.68 | 1.8 | 285.9 KB | 1.91 / 1.52 | 1.7 |
| rust: + args (clap) | 476.8 KB (+194.9) | 0.81 / 0.72 | 2.1 | 419.6 KB (+133.6) | 2.04 / 1.61 | 1.9 |
| rust: + args (lexopt) | 297.3 KB (+15.4) | 0.83 / 0.69 | 1.9 | 302.7 KB (+16.7) | 1.93 / 1.56 | 1.8 |
| rust: + https (ureq, rustls) | 2.37 MB (+2.08 MB) | – | – | 1.66 MB (+1.37 MB) | – | – |
| rust: + https (minreq, native-tls) | 425.2 KB (+143.2) | – | – | 390.0 KB (+104.1) | – | – |
| go: hello | 1.51 MB | 1.25 / 1.00 | 1.8 | 1.57 MB | 2.38 / 1.95 | 4.1 |
| go: + args (cobra) | 2.52 MB (+1.02 MB) | 2.00 / 1.83 | 4.5 | 2.52 MB (+950.9) | 2.49 / 2.06 | 4.9 |
| go: + args (flag) | 1.59 MB (+77.8) | 1.13 / 1.01 | 2.0 | 1.66 MB (+84.3) | 2.31 / 1.98 | 4.2 |
| go: + https (net/http) | 5.94 MB (+4.43 MB) | – | – | 5.60 MB (+4.02 MB) | – | – |
| zig: hello | 150.0 KB | 0.49 / 0.44 | 0.4 | 166.2 KB | 2.11 / 1.68 | 1.8 |
| zig: + args (std) | 150.5 KB (+0.5) | 0.50 / 0.45 | 0.4 | 166.2 KB (+0.1) | 2.12 / 1.75 | 1.8 |
| zig: + https (std.http) | 482.9 KB (+332.9) | – | – | 476.5 KB (+310.3) | – | – |
| c: hello | 14.5 KB | 0.69 / 0.58 | 1.2 | 33.4 KB | 1.71 / 1.38 | 1.7 |
| c: + args (getopt_long) | 14.6 KB (+0.1) | 0.70 / 0.56 | 1.5 | 33.6 KB (+0.1) | 1.63 / 1.34 | 1.7 |
| c: + https (libcurl) | 14.5 KB (±0) | – | – | 33.7 KB (+0.3) | – | – |

### Pion on Linux with lld

The Linux Pion sizes above are linked by GNU ld 2.42, whose default `-z separate-code` pads the code and the read-only data each to pages of their own; where `ld.lld` (or `ld.mold`) is installed, `pionc` links with it instead.
The same programs with both linkers, measured at `main@4cf14f29` (fixed-point `pionc_linux`; Ubuntu 24.04, GCC 13.3, GNU ld 2.42, LLD 18.1.3; `--release --strip`); the tables above are left as they were measured:

| Program | GNU ld 2.42 | LLD 18.1.3 | Difference |
|---|---:|---:|---:|
| pion: hello | 34,984 B | 26,336 B | −8,648 B (−24.7 %) |
| pion: + args (cli 0.3.1) | 96,456 B | 92,832 B | −3,624 B (−3.8 %) |
| pion: + https (std/fetch) | 149,960 B | 142,088 B | −7,872 B (−5.2 %) |
| pion (cli 0.3.1) | 281,272 B | 275,352 B | −5,920 B (−2.1 %) |
| pion (hand-written args) | 223,784 B | 214,952 B | −8,832 B (−3.9 %) |
| pion (cli_lex) | 227,880 B | 220,856 B | −7,024 B (−3.1 %) |
| pion (size first: cli_lex + fetch::minimal) | 211,464 B | 208,456 B | −3,008 B (−1.4 %) |

The difference is the page padding of GNU ld's layout, not code: the same objects are linked, and lld keeps the read-only data out of the executable segment too.
With mold 2.30 on the same machine and commit, `hello` is 29,552 B.
`pion (hand-written args)` is 223,784 B with GNU ld at this commit, against 219,688 B in the table above: `5ce34498` (std/proc) moved its `.rodata` across a page boundary (`.text` −128 B, `.rodata` +320 B).

## Distribution

Five targets (macOS ARM64, Linux x86_64 / ARM64 gnu 2.28, Windows x86_64 / ARM64) from the macOS machine, with only the toolchains above installed (`cross.py`; no cross linkers, sysroots or target libraries added):

| | Commands | macOS arm64 | Linux x86_64 | Linux arm64 | Windows x86_64 | Windows arm64 |
|---|---:|---|---|---|---|---|
| **Pion** (`pionc build --target a,b,c,d,e`, 15.6 s cold on the loaded M5 Max) | 1 | 331.2 KB | 276.5 KB | 265.8 KB | 343.0 KB | 296.4 KB |
| Go (`GOOS` / `GOARCH`, `CGO_ENABLED=0`) | 5 | 6.44 MB | 6.84 MB | 6.29 MB | this implementation is POSIX-only¹ | this implementation is POSIX-only¹ |
| Zig (`-target`) | 5 | 602.5 KB | 638.1 KB | 583.1 KB | this implementation is POSIX-only¹ | this implementation is POSIX-only¹ |
| Rust (`cargo build --target`), with no target toolchain or libraries installed beyond the host's | 5 | ok | needs a target OpenSSL (or rustls) | needs a target OpenSSL (or rustls) | needs MinGW `dlltool` | needs the target's `std` (`rustup target add`) |
| C (`zig cc -target`), with no target libcurl installed | 5 | needs a target libcurl | ← | ← | ← | ← |

¹ A limit of the implementations written here, not of Go or Zig: they use POSIX signals and process groups for `run` (`syscall.Kill`, `sigaction`), and a Windows build needs its own code path for that (build tags / `builtin.os`).
The Pion program is one source for all five: `std/proc` and `std/os` carry the per-OS difference.

Pion's Windows executables need the system DLLs only (KERNEL32, WS2_32, Secur32, CRYPT32 and the UCRT `api-ms-win-crt-*` set), checked with `pionc diag deps`.

## Where Pion leads and where it lags

Leads:

- **Build time** (Linux): 0.10–0.13 s after the one-line edit of `--version`, against 0.52–0.60 s (Go), 5.0–13.7 s (Rust) and 24 s (Zig); only C (0.30 s) is in the same class (a comment edit gives the same picture).
  Cold: 2.2–2.9 s, against 19–95 s (Rust), 32–34 s (Go) and 27 s (Zig); C takes 0.31 s.
- **Size among self-contained HTTPS clients**: 211–281 KB (Linux), against 505 KB (Rust + minreq), 614 KB (Zig), 2.67 MB (Rust + ureq) and 6.9–9.3 MB (Go).
  Only C is smaller, and only because the whole HTTP stack is the system's libcurl.
  With lld instead of GNU ld the Pion rows are 3.0–8.8 KB smaller (Pion on Linux with lld).
- **Start-up** (Linux): 0.74–0.79 ms, ahead of Rust (0.99 / 1.33 ms), Go (2.3–2.7 ms) and C + libcurl (4.3 ms: libcurl's constructor and the libraries it loads); behind Zig only (0.50 ms).
  On macOS the four Pion rows start in 2.15–2.22 ms with 1.9–2.0 MiB, level with Zig (2.08 ms), ahead of Rust + clap (2.42 ms), C (2.96 ms), Rust + minreq (3.32 ms) and Go (4.3–4.6 ms).
- **Streamed download** (median of 5): 2.4–2.5 MiB RSS on Linux, second only to Zig (1.0 MiB), against 3.5–3.8 (Rust), 8.0–9.8 (Go) and 9.8 (C).
  On Linux every implementation takes 0.08–0.18 s except Rust + minreq (0.98 s).
- **One source for five targets**: the same Pion program builds for all five from one machine with one command (Distribution above).

Lags:

- **Start-up against Zig** (Linux): 0.79 vs 0.50 ms, 56 vs 35 system calls, 2.1 vs 0.5 MiB (Zig is static, with no libc).
  A Pion `hello` takes 0.71 ms / 1.8 MiB, against C's 0.69 ms / 1.2 MiB.
- **The argument parser's size**: `cli` 0.3.1 adds 61.5 KB to `hello`, against 15 KB for lexopt, 78 KB for Go `flag` and about 0 for getopt and Zig's iterator (clap 195 KB, cobra 1 MB).
  `cli_lex` adds 8.2 KB to `relman-min` against hand-written parsing.
- **Size against C + system libcurl**: 9–12× on Linux, 7–9× on macOS, because Pion carries its HTTP client and the C program does not.
- **Source length**: 230 lines with `cli` (243–256 for the other three Pion rows), against 193 (Rust + clap) and 222 (Zig); Go takes 265–317, C 381.
  The Pion rows carry the most config checking (`reads_back`), which the others do without.

## Notes on the measurements

- RSS is the median of 1000 runs: with transparent huge pages set to `always`, 1–4 % of Pion runs map a 2 MiB huge page in the runtime's 8 MiB slab region and the maximum jumps by exactly that.
  The Linux VM runs `madvise` and shows no outliers.
- `ru_maxrss` after `fork` + `exec` is the larger of the child before exec and after, so the launcher is a small C program, never a large one (Python).
- The download RSS moves in 128 KiB steps between runs: the 5 runs of `pion (cli 0.3.1)` on Linux gave 2.25–2.50 MiB here (2.50 MiB in each run of the previous one).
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

## Added later: `argp` 0.1.0 (2026-12-11)

`pion (argp)` (`pion_argp/`) parses the same command line with the registry package `argp` 0.1.0 (fixed options and one level of subcommands, declared as data); every other function is the same text as in the other Pion variants (`pion_same.py`), and it passes every check of `check.py`.
It was measured after the tables above, on another machine, so the five Pion variants were measured again together there; the tables above are left as they were measured, and the numbers of the two runs are not to be mixed.

Machine: cloud VM, 8 vCPU Intel Xeon Platinum 8581C @ 2.30 GHz, shared (load 19–23 during the run); Debian 13, GCC 14.2, GNU ld 2.44 (bfd), no `ld.lld` or `ld.mold`.
Pion: the fixed-point `pionc_linux` (`test-linux.sh --bootstrap-only`) of `10057ba1` with this section's sources; `run.py --only pion --runs 300`.
The run's output is committed as [`../results/cli-rosetta-pion.linux-x86_64.json`](../results/cli-rosetta-pion.linux-x86_64.json); every number of this section is from it.

| Implementation | Size | over hand-written | Lines | `--version` median (ms) | Deps direct / total |
|---|---:|---:|---:|---:|---|
| pion (cli 0.3.1) | 278,448 B | +61,600 B | 230 | 1.77 | 1 / 3 (+10 std) |
| pion (argp 0.1.0) | 237,360 B | +20,512 B | 228 | 1.31 | 1 / 1 (+10 std) |
| pion (cli_lex) | 220,944 B | +4,096 B | 243 | 1.35 | 1 / 1 (+10 std) |
| pion (hand-written args) | 216,848 B | – | 256 | 1.42 | 0 / 0 (+10 std) |
| pion (size first: cli_lex + fetch::minimal) | 208,592 B | – | 249 | 1.41 | 1 / 1 (+10 std) |

Start-up times are not used for ranking: these programs run for well under 100 ms (benchmarks/README.md, "Rules for a published number"), here on a loaded shared machine; the sizes do not depend on load.
`cli_lex` is +4,096 B here against +8,192 B in the table above: GNU ld pads code and read-only data to pages, so a difference moves by a page between machines and toolchains (Pion on Linux with lld).
`pion_argp` calls `argp::parse`: on the 72 usage probes of `argp`'s `relman_probe_test.pion` it gives the same exit codes and stdout as `cli`, and the same stderr on 65 of them; the other 7 lack `cli`'s `did you mean` tip, which `argp::parse_suggest` adds at some size.
`argp` has no nested subcommands, constraints between arguments, completion or generated docs.

## Targets for Pion

"Measured" is this run (Linux unless marked).
The two absolute size targets (≤ 240 KB with `cli`, ≤ 180 KB with a lexer-only package) are withdrawn and kept here only as history: they assumed that linking `std/fetch` paths on demand would save about 29 KB for this program; it uses every one of those paths (plain `http`, redirects, proxy), so nothing was saved.

| Measure | Target | Measured | Met |
|---|---:|---|---|
| macOS `--version` start-up / RSS | ≤ 2.3 ms / ≤ 2.5 MiB | 2.16 ms / 2.0 MiB | yes |
| Linux `--version` start-up | ≤ 0.75 ms | 0.79 ms with `cli` (hand-written arguments 0.74 ms, a Pion `hello` 0.71 ms; 0.85 / 0.80 / 0.75 ms in the previous run on the same VM type) | no (with `cli`) |
| Linux 100 MiB download RSS | ≤ 2.5 MiB | 2.38 MiB median, 2.25–2.50 MiB over the 5 runs (the previous run: 2.50 MiB in all 5) | yes, at the limit |
| Full `cli` over hand-written arguments | ≤ +40 KB | +61.6 KB (281,272 − 219,688 B; the later run: +61.6 KB again) | no |
| `cli_lex` over hand-written arguments | ≤ +10 KB | +8.2 KB (227,880 − 219,688 B) | yes |
| Five targets from one machine | 1 command, 5 / 5 | 1 command, 5 / 5 | yes |
| *Withdrawn:* size with `cli` | ≤ 240 KB | 281.3 KB | – |
| *Withdrawn:* size with a lexer-only package | ≤ 180 KB | 227.9 KB (`cli_lex`); 211.5 KB size first | – |

`argp` 0.1.0 is another package with a smaller feature set (no nested subcommands, constraints between arguments, completion or generated docs); with `argp::parse` it gives the same exit codes and stdout as `cli` on this program's 72 usage probes (stderr: 65, the other 7 without the `did you mean` tip). It adds +20.5 KB (237,360 − 216,848 B, "Added later") and is not a measure of the `cli` target above.

Measured, with no target set:

| Measure | Measured |
|---|---|
| HTTPS client (`std/fetch`) over `hello` | +115.0 KB (149,960 − 34,984 B) |
| Build after the one-line `--version` edit / cold, `relman-min` with `cli` | 0.13 s / 2.64 s (2-core VM) |

A program that calls `json::parse` (as `relman-min` does for its config file) is about 3.6 KB larger than before the JSON reader rework (`std/json` +2,866 B code, +880 B data): the old interface now runs on the streaming reader, whose numbers are correctly rounded.
