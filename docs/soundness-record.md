# Soundness record

What Pion trusts, which checker stands behind each part, what each checker does not see, and the bugs that have already slipped through.
`SPEC.md` (§3.4–§3.7, §6) defines every checker named here; this file is the index and the ledger.

## 1. Trusted base and verification chains

| Chain | Checks | Trusted (not checked) | Not covered |
|---|---|---|---|
| `tools/qbe_tv` (`qbe-tv`, SPEC §3.6) | QBE's SSA optimisations: the function `After load elimination` refines `After SSA construction` (`load.c` byte-level forwarding, checked by `validate_load_fn`), `After GCM` refines `After load elimination` (GVN, `simplcfg`, GCM), and `After rotate fusion` refines `After GCM` (`threadjmp`, `ifconvert`, `bitopt`, `fuse_rotate`), so `After SSA construction` → `After rotate fusion` is validated. Both checkers are extracted to Lean and proved sound end to end (`validate_fn_sound` over any opaque `WorldOracle`, and `validate_load_fn_sound` over any `MemCoherentOracle`, `tests/lean/proofs/QbeTv*.lean`). | The text front end `tools/qbe_tv_cli` (parses the dump, pairs `sel0` with its `sel1`s), the `qbe -d NMGK` dump itself, Lean's kernel and the three standard axioms. | Passes before `After SSA construction` (`mem.c` promotion), join-block phi insertion in `load.c` (counted as skipped), slot coalescing (counted as skipped), counted-loop expansion between two `After GCM` snapshots (counted as skipped), and everything after rotate fusion (`amd64_lower_fp_round`, ABI lowering, `simpl`, isel, spilling, register allocation, `simpljmp`, emitters, object writers); anything outside the subset (floats, `s`/`d` classes, varargs, `jtbl`): those functions are skipped. Completeness gaps are rejections, not unsoundness. Runs on the traces of the test corpus, not on every user build. |
| `qbe -K` / `PION_QBE_CHECK=1` (K1(a), SPEC §3.7) | After register allocation and layout: every instruction is an operation and class the target's emitter takes, operands of the right kind and bank, no write to a globally live register; the ABI tables against independent copies of SysV / Win64 / AAPCS64 at start-up. The IL parser and type checks run first on any input. | That emitters encode a contract-respecting instruction correctly; the platform assembler / linker. | Instruction selection semantics (a well-formed but wrong instruction passes); off by default in user builds (CI turns it on). |
| `tests/qbe_contract/check_abi.py` (K1(b)) | The prologues / epilogues / stack probes QBE really emits for `abi_frame.ssa` on `amd64_sysv`, `arm64`, `amd64_win`, `arm64_win`, text and `--obj`. | The fixture being representative of frame shapes. | Frames of other functions; `amd64_apple`, `arm64_apple`, `rv64` frames. |
| `borrow_cert_core` + Lean (`compiler/src/core/borrow_cert_core.pion`, `tests/lean/proofs/BorrowCertProofs.lean`) | Each RC-elision certificate the compiler builds for Fusion 3/4 borrows: interval bounds, root liveness, step coverage, effects that invalidate the borrow, escapes. The kernel is `#verify`, extracted and proved (`borrow_cert_approves_sound`); 37 differential cases run natively and in Lean. | The certificate builder (`borrow_cert_bridge.pion`, `borrow_oi*.pion`) collecting complete and truthful facts (effects of callees, `#feff` summaries); a missing fact fails closed only where the builder marks it `Incomplete` / `Unknown`. | Borrows the builder never certifies (they keep conservative RC, so they are safe by construction). |
| `#verify` + `pionc extract-lean` (SPEC §3.4–§3.5) + `scripts/test-lean.sh` | `pionc check` rejects code outside the verifiable subset (`E_VERIFY_*`), extraction rejects what it cannot model (`E_EXTRACT_UNSUPPORTED`), Lean checks the proofs over the extracted code; 166 native-vs-Lean differential cases. | The extractor's semantics matching native code generation (checked by differential cases, not proved); `PionLean` models of builtins; `FunsExternal` axioms for `#verify_opaque`. | Code that is not `#verify`; the Lean gate is not on the merge path (it needs Aeneas + mathlib): `tests/lean/inputs.lock` records the last verified input fingerprint. |
| CAS / incremental (`tests/e2e/cas_incremental_oracle`, plus the targeted CAS suites) | A warm `pionc check --server` session answers exactly what a cold `pionc check --json` answers; a warm CAS builds the same native image, wasm32 module and cache entries as an empty CAS, under seeded single edits of eight classes. | That the eight edit classes and one small workspace exercise the key derivations that matter; the host linker being deterministic for a fixed output name. | Edits the generator does not draw (macros of other packages, `[link]` C sources, git dependencies, `--target` cross builds other than wasm32); concurrent writers to one CAS (`cas_singleflight` covers those). |

Below every chain sit the host C toolchain (runtime, links), the OS, and the bootstrap seed (`bootstrap/pionc-seed.ssa.gz`, checked by the fixed point, not proved).

## 2. Gates for the checkers themselves

### 2.1 `tests/soundness/run_mutations.sh <pionc> [<qbe>]`

Every chain accepts a known-good control and rejects independent single-edit mutants of it for the stated reason; an accepted mutant, or one rejected for another reason, fails the gate.
The cases live in `tests/soundness/mutations.py`; it prints one `PASS (rejected)` / `FAIL (accepted!)` / `FAIL (wrong reason)` row per case, a summary with the time, and exits 1 on any failure or on fewer than 5 rejected mutants for a chain.

| Chain | Control | Mutants (expected rejection) |
|---|---|---|
| `qbe_tv` | `tests/soundness/tv/base.{before,after}.ssa` (constant fold + CSE, validated `--strict`) and `tests/tv/load_good/01_b10_load_shr_mask.{before,after}.ssa` (`--load --strict`) | arithmetic operator, dropped store, compare predicate, phi predecessor value, constant-fold result, sign vs zero extension, swapped `jnz` targets, wrong return value; B10 missing `& 255` mask, wrong shift offset, wrong mask width |
| `qbe -K` / `check_abi.py` | valid IL; the real `abi_frame.ssa` frames on `arm64` and `amd64_sysv` | undefined SSA operand, class mismatch, phi with a wrong predecessor, jump to an undefined block, store to a `w` address, malformed call argument; dropped callee-saved store / push, restore from another cell, unbalanced epilogue, pops out of order |
| `borrow_cert` | one approved certificate (array slot pointer, outer owned root) | root write under the borrow (use after move), a second mutable use, rebinding, buffer move, element release, unretained escape, root that dies early or is dropped mid-borrow, missing root, a missing or incomplete step, last use outside the interval, bad interval start, unknown effect |
| `#verify` | `tests/soundness/verify` (accepted by `check` and `extract-lean`) | `Double` arithmetic, unverified callee, closure capturing a mutable binding, `mut` parameter escaping, write through a read-only borrow, aliased `mut` arguments (`E_VERIFY_*` from `pionc check`); string interpolation, an unmodelled builtin (`E_EXTRACT_UNSUPPORTED` from `extract-lean`) |
| `#verify` + Lean | `tests/soundness/verify/Spec.lean` proves the base | wrong branch result, false `ensures` bound, out-of-bounds index, violated `requires` of a callee, wrong comparison boundary, missing B10 mask, wrong B10 shift offset: each must fail in the theorem it names |

The Lean tier runs only with `PION_SOUNDNESS_LEAN_PROJ=<the Lake project scripts/test-lean.sh builds>`: `scripts/test-lean.sh` runs the whole gate that way as its step [7d/7] (and `tests/soundness/verify/**` is part of the `tests/lean/inputs.lock` fingerprint); elsewhere its seven rows print `SKIP (no Lean)`.
The rest needs no network and runs in under a second; `test-linux.sh` runs it in its E2E pool.

### 2.2 `tests/e2e/cas_incremental_oracle/run_e2e.sh <pionc>`

A seeded RNG (`PION_ORACLE_SEED`, default `20261218`) draws single edits over a two-package workspace (cross-package calls, a generic function, top-level `let` chains, `#derive(Eq)`, `#verify`, `#no_io`, `include_str` data, a test block, `spawn`).
Edit classes: function body, signature, top-level declaration (or a whole file) added or removed, inferred effect summary (a mutable global write reached from `spawn` or not), generic body or instantiation, `#verify` / `#no_io` / `#derive` attributes, embedded data or constant chain, comments and blank lines.

- **check layer** (56 rounds, about half of them with errors): one `pionc check --server --include-tests` session over a warm CAS (root-package edits as overlays, dependency edits on disk + `reload`) against a fresh `pionc check --json --include-tests` with an empty CAS per round; `ok` and the diagnostics (workspace prefix replaced by `<WS>`) must be byte-identical.
- **build layer** (16 rounds, every class twice, only states that compile): a workspace edited in place with one warm CAS against a copy with an empty CAS per round. The native images must match (byte-identical; on Darwin the same `LC_UUID` and segment bytes outside `__LINKEDIT`, since a cache HIT is re-signed), the wasm32 modules must be byte-identical, both executables and the wasm32 module under `node` must print the same output and exit code, and every `.pionsig` / `.pionstub` / `.o` / `.ssa` / `.wasm` entry the cold build wrote must exist in the warm CAS with the same bytes.
- **self-test**: the same oracle must fail on a server that answers from a stale dependency snapshot (no `reload`) and on a warm CAS whose objects were altered under their keys.

A failure prints the seed, the round and the edits that led to it: rerun with the same `PION_ORACLE_SEED` to reproduce.
Admission for a CAS or `check --server` change: this suite passes with the default seed, and a reported mismatch is fixed at its cause (never by excluding the edit or the entry from the comparison).
The images of two builds differ when only their `-o` basename differs (the Darwin linker signs with it); the oracle uses one basename and is not a finding.

## 3. Ledger of soundness bugs and their regression anchors

| Area | Bug | Regression anchor |
|---|---|---|
| QBE | B1–B6 (found by `qbe-tv` + differential fuzzing): `gvn.c` `dedupjmp` low-32-bit `jnz`; `copy.c` `phicopyref` phi class; `copy.c` `dwl` shift by 32; amd64 `jnz`/`sel` reusing a 64-bit ZF; a shift's ZF; text-asm shift immediates | `tests/tv/qbe_bugs` (`scripts/test-tv.sh` [5/5]) |
| QBE | B7–B13 (Lean-model review): `dwl` narrowness marks surviving a refuted assumption (B7, B7b, B8); `gvn.c` jump uses as 32-bit (B9); `load.c` narrow store forwarding without masking (B10); `mem.c` `loadsw`/`loaduw` promotion (B11a–d); `copyref` of `=l cnew` (B12); `l` 0/1 phi (B13) | `tests/tv/qbe_bugs`, `tests/e2e/p100_qbe_soundness` (B7 in Pion) |
| QBE | register-allocator parallel moves emitting `swap` with a stack slot (#536) | `tests/e2e/p100_qbe_soundness`, `tests/qbe_contract` negative controls |
| QBE | Win64 `xmm6` listed caller-saved (#48) | K1(a) ABI table check at start-up |
| QBE | generic instances releasing `Strong` temporaries shared with ones that do not | `compiler/src/core/weak_test.pion`, `tests/e2e/p_weak_ref` |
| CAS | downstream code generation keyed on upstream sources instead of their stubs: cold and warm builds differed (#276); stub inline parity across packages (#474) | `tests/e2e/ws_parallel_build`, `tests/e2e/p96_pod_stack_rc_soundness` |
| CAS | stub positions: moving lines above code invalidated importers / kept stale positions | `tests/e2e/stub_loc_parity` |
| CAS | a selective warm rebuild skipped generic bodies of clean files | `tests/e2e/selective_generic_warm` |
| CAS | fingerprint missing the QBE / runtime content (#248) | `tests/e2e/cas_semantic_fp` |
| CAS | binary caches reused across embedded linker directives (#604) | `tests/e2e/test_norun_and_dep_cache` |
| Effects | data races on mutable top-level bindings across threads (#521); `#feff` gaps for const-pattern custom `Eq` and `#thread_local` reads | `tests/e2e/mut_global_workspace`, `tests/e2e/fsum_stat_cache`, `compiler/src/core/mut_global_test.pion` |
| Effects | a function handed over by `move`, a method of a type parameter, an `#into` converter or an `Eq::equal` could share an object that a `Mutex` guards with `#thread_local` state | `compiler/src/core/region_later_test.pion` |
| Effects | a check took a name for something else than the program did: a call for one of the local variable that has the function's name but is no function (`let keep = b.n; keep(b)`), or for one of the function where a top-level `let` of that name is called, or a value for the function where it is the `let`, or `Q::m` for something of a type or a package `Q` where `Q` is a type parameter, or for the built-in function `m` where it is a variant; what the called code shares with state outside a lock or with another thread, a pointer that it keeps, and an argument that a variant holds in a `#verify` function went unseen | `compiler/src/core/call_names_matrix_test.pion` |
| Codegen | a call ran something else than the type checker had found for its name, and the program gave a wrong result, crashed or did not link: `Map(…)` or `StringBuilder()` a declared function of that name, `f(x)` the C function `f` where a top-level `let` of that name is one too, `Strong::new(x)` the built-in where a package is imported as `Strong` | `compiler/src/core/call_names_code_test.pion` |
| Borrows | `mut` RC fields not pinned across closure calls (#479); `Bytes::take_imm` borrow elision across `Mutex::update` (#510) | `tests/e2e/p31a_ergonomics`, `tests/e2e/p94_imm_array` |
| Lean | extracted names / types shadowed or lost (#332, #354, #361, #520) | `tests/lean/pr3_soundness`, `tests/lean/diff` (in `scripts/test-lean.sh`) |

New entries: one row per bug that let a wrong program be accepted or a wrong result be produced, with the test that now fails without the fix.
