# `related_post_gen` Benchmark Suite for Pion

Pure-Pion implementations of the [`zupat/related_post_gen`](https://github.com/zupat/related_post_gen) cross-language benchmark: given a JSON list of posts (`_id`, `title`, `tags`), compute the top-5 related posts for every post by number of shared tags, and verify the exact sum of shared tags via `verify.py`.

All six variants follow both the `related_post_gen` rules and Pion's product constitution:
- **Zero FFI**, **zero `unsafe`**, **zero SIMD**, **zero computation caching**
- **All runtime bounds checks kept enabled** (eliminated only when statically proven by Pion's PIR BCE)
- **Runtime UTF-8 JSON parsing & RFC 8259 string serialization** via in-repo `std/json` (zero external git dependencies)
- Supports arbitrary post counts (`100,000+` posts) and arbitrary unique tag counts (`100+` tags, automatic sparse fallback when tag count is large or a post has arbitrary tag count)

## Variants (Three Algorithmic Tiers)

| Directory | Tier | Threads | Algorithm | Binary Size (`--release`, unstripped) |
| --- | --- | --- | --- | ---: |
| `standard/` | Standard sparse inverted index | 1T | `Map[String, Int]` -> CSR `FixedArray[Int]`, 1-byte `FixedArray[Byte]` counts + `memset` + 8-byte scalar OR-skip scan | **82 KB** |
| `standard_con/` | Standard sparse inverted index | MT (`scope`/`spawn`) | Same CSR flattened to `ImmArray[Int]` (0 atomic RC ops in hot loop), `AtomicInt` 64-post dynamic work stealing | **92 KB** |
| `sparse_u64/` | Sparse word-coalesced | 1T | Sparse posting lists coalesced per 8-post `UInt64` word `(wi, mask)` (~41% fewer updates), 32-post/branch scalar `UInt64` scan + in-L1 clear | **82 KB** |
| `sparse_u64_con/` | Sparse word-coalesced | MT (`scope`/`spawn`) | Multicore `ImmArray` CSR version of `sparse_u64` (still 100% sparse, no unique-tag cap) | **92 KB** |
| `bitset/` | Adaptive 64-post Bitset CSA (HO-tier) | 1T | 1-bit-per-post `FixedArray[UInt64]` bitsets (7.5 KB/tag at 60k) + pure scalar 64-bit Carry-Save Adder (CSA) + monotonic phase split + `trailing_zeros`; auto-falls back to sparse byte array when `num_tags > 512` or `tags.len() != 4, 5` | **86 KB** |
| `bitset_con/` | Adaptive 64-post Bitset CSA (HO-tier) | MT (`scope`/`spawn`) | Thread-local L2-resident bitset copies (`FixedArray[FixedArray[UInt64]]`) for 0 atomic RC ops + 100% PIR BCE + `AtomicInt` 256-post dynamic work stealing | **100 KB** |

## Same-Machine Benchmark Results

Measured on **AMD Ryzen 7 PRO 8845HS (8C / 16T), Debian 13 Linux x86_64** (`pionc` `f0af12c --release`, 5k × 10 runs, 20k × 3 runs, 60k × 3 runs, all outputs verified with `verify.py`).

### 1. Standard Sparse Inverted-Index (Single-Core & Multicore)

*Single-core (`Processing time w/o IO`, avg / min):*

| Language | 5k | 20k | 60k | Total avg | vs Pion `standard` |
| --- | ---: | ---: | ---: | ---: | ---: |
| Rust (LLVM + SSE2/AVX2 auto-vec) | 18.03 ms (14.76) | 201.76 ms (161.63) | 1.47 s (1.44 s) | **1.69 s** | -45.7% |
| **Pion `sparse_u64`** (zero LLVM, zero SIMD) | 33.40 ms (23.00) | 399.00 ms (320.00) | 2.01 s\* (1.85 s) | **2.44 s** | -21.4% |
| **Pion `standard`** (zero LLVM, zero SIMD) | 21.70 ms (18.00) | 273.67 ms (262.00) | 2.81 s (2.68 s) | **3.10 s** | 1.00x |
| Go | 23.79 ms (14.06) | 260.70 ms (253.23) | 3.42 s (3.12 s) | **3.71 s** | +19.4% |
| C++ (`g++ -O3`†) | 28.70 ms (23.00) | 350.33 ms (341.00) | 3.48 s (3.45 s) | **3.86 s** | +24.2% |
| MoonBit (native) | 29.02 ms (22.98) | 524.23 ms (395.12) | 7.22 s (6.86 s) | **7.78 s** | +150.5% |
| JS (Node v24) | 78.33 ms (75.00) | 1.32 s (1.03 s) | 12.86 s (9.99 s) | **14.26 s** | +359.3% |

*Multicore (`Processing time w/o IO`, avg / min):*

| Language | 5k | 20k | 60k | Total avg |
| --- | ---: | ---: | ---: | ---: |
| Rust Concurrent (`rayon` + `mimalloc`, 8T) | 6.62 ms (3.47) | 55.40 ms (51.52) | 342.7 ms (313.8) | **404.7 ms** |
| **Pion `sparse_u64_con`** (16T, sparse) | 20.80 ms (14.00) | 88.33 ms (87.00) | **350.7 ms (317.0)** | **459.8 ms** |
| **Pion `standard_con`** (16T, sparse) | 6.40 ms (5.00) | 74.33 ms (73.00) | 408.3 ms (401.0) | **489.1 ms** |
| Go Concurrent (16T) | 10.77 ms (5.40) | 110.18 ms (93.66) | 545.2 ms (535.7) | **666.1 ms** |
| C++ Concurrent (`g++ -O3`†, 16T) | 10.70 ms (9.00) | 126.33 ms (115.00) | 1.05 s (0.97 s) | **1.19 s** |

> \*`sparse_u64` 60k was measured at `1.85–2.21 s` (avg `2.01 s`) in an isolated 60k run; 5k/20k runs above occurred under higher host load (`load avg ~29`).  
> †Upstream `related_post_gen` builds C++ with `clang++ -O3`; this host used `g++ -O3`.

### 2. Adaptive Bitset CSA (HO-Tier Comparison, Pure Safe Scalar Pion)

Unlike upstream HO entries (which abort or fail above 256 unique tags or >8 tags/post), `bitset` and `bitset_con` automatically fall back to the sparse path whenever `num_tags > 512` or a post has `tags.len() != 4, 5`.

| Implementation | 5k (avg / min) | 20k (avg / min) | 60k (avg / min) | Notes |
| --- | ---: | ---: | ---: | --- |
| **Pion `bitset`** (1T, pure scalar) | 8.40 ms (5.00) | 46.33 ms (40.00) | 154.0 ms (127.0) | 18x faster than `standard` 1T; **9.5x faster than standard Rust 1T** |
| **Pion `bitset_con`** (8T–16T) | 12.50 ms (8.00) | **37.67 ms (31.00)** | **82.3 ms (68.0)** | Faster than Go HO on all sizes; faster than Rust HO on 20k |
| Rust HO (multicore) | 7.50 ms (6.58) | 73.58 ms (66.95) | 65.8 ms (62.6) | Upstream `rust_ho` (8-bit tag IDs, <=8 tags/post fast path) |
| Go HO (multicore) | 18.66 ms (10.19) | 84.53 ms (39.07) | 108.6 ms (104.4) | Upstream `go_ho` (<=256 tags, <=8 tags/post) |

*Note*: With in-repo `std/json`, quick local runs on 5k/20k/60k measured `bitset` at **3 ms / 24 ms / 121 ms** and `bitset_con` at **3 ms / 11 ms / 92 ms** (all verified by `verify.py`).

### 3. Binary Size & Compile Speed

| Language | Binary Size (1T / MT) | Clean `--release` Build Time |
| --- | ---: | ---: |
| **Pion** (in-repo `std/json`) | **82–86 KB / 92–100 KB** | **0.08 s** cold (empty CAS) / **0.05 s** warm |
| **Pion** (`pion-packages/json` git dep) | **151–159 KB / 165–177 KB** | 5.02 s cold (empty CAS) / 0.14 s incremental |
| C++ (`g++ -O3`) | 194 KB / 194 KB | 12.63 s |
| Rust (`lto=fat, strip=true`) | 378 KB / 399–593 KB | > 30 s |
| MoonBit (native) | 577 KB / — | ~10 s |
| Go | 2.70 MB / 2.80 MB | 12.08 s (`go build -a`) |

## Usage

```sh
# Quick run (5k x 3 + 20k x 1, verifies all 6 variants)
PIONC=/path/to/pionc bash benchmarks/related_post_gen/run.sh --quick

# Full run (5k x 10 + 20k x 3 + 60k x 3, verifies all 6 variants)
PIONC=/path/to/pionc bash benchmarks/related_post_gen/run.sh --full
```

## Compiler Observations Surfacing From This Benchmark

1. **High loop register pressure in QBE**: keeping top-5 in 10 mutable scalar locals inside the scan loop caused QBE to emit 22 register moves + stack spills per iteration; keeping `top5` in a `FixedArray[Int]` with an out-of-line `insert_top5` reduced the BCE-proven scan loop to 7 instructions.
2. **Nested frozen `ImmArray[ImmArray[T]]` cross-thread RC contention**: indexing nested frozen arrays inside worker loops triggers atomic `shared_rc` cache-line bouncing across cores; flattening to CSR `ImmArray[T]` (or copying small read-only bitsets once per worker) eliminates all hot-loop atomic RC ops.
3. **Byte-increment codegen**: `counts[i] = (counts[i].to_int() + 1).to_byte()` emits `movzbl + redundant movl %r, %r + addl + movb` (plus `lea + movslq` per lane in 4x-unrolled loops), leaving linear, zero-bloat optimization headroom in `pir_qbe.pion` / `qbe.pion` without touching QBE's single-pass or no-auto-SIMD invariants.
