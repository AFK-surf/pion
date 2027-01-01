# Pion Ecosystem CI Standard Template

> **Cold-building `libpionrt.a` in downstream CI:** If a downstream repository cold-builds `libpionrt.a` directly from a pinned Pion checkout (without running `sh scripts/build-release.sh`), invoke `sh <pion>/scripts/build-runtime.sh --rt-lib <out>/libpionrt.a` (or `--out-dir <dir> --cli` when `libpionrt_cli.a` is also needed). Never hand-copy `pion_rt.c` compiler, `strip`, or `ar` flags across repositories.

Every repository that builds or tests with Pion follows a single-job, fast-feedback CI standard:

- **Hard cap**: `timeout-minutes: 3` on every job.
- **Target**: `<= 60 s` wall clock per job, measured from `JOB_START_EPOCH` in step 1 and checked on `if: always()` in the final step (`::warning title=CI duration > 60s::...`).
- **Cache warming**: every workflow with `pull_request` MUST also trigger on default-branch `push` (e.g. `push: branches: [main]`) so PRs read warm caches instead of cold-bootstrapping on every run.
- **No job splitting or matrix sharding**: **NEVER** split a slow job into multiple jobs or add `strategy.matrix.shard` / `chunk` / `split` / `part` / `batch` to duck under the 3-minute cap. Splitting jobs saturates runner concurrency and causes long queues. Optimize inside the existing single job instead. `scripts/check-ci-policy.sh` does not go by axis names: a `strategy.matrix` may expand to several jobs only when every job's `runs-on`, resolved for its combination (`${{ matrix.os }}`, `${{ matrix.cfg.os }}`, `${{ matrix['image'] }}`), selects a different runner pool from every other job's (labels compared as a set, ignoring order and case; a single label equals a one-label list; a mapping is its `group` plus its `labels`; aliases of one image such as `ubuntu-latest` and `ubuntu-24.04` count as different, a known limit), and it must be statically expandable. A matrix on one fixed runner (for example `target: [Core, Protocol]` on `ubuntu-latest`) is `[no-shard]`: cross-compile those targets in a loop inside the one job. A `runs-on` expression it cannot resolve is reported, not guessed. A job listed with `--allow-legacy-shard <workflow>:<job>=<N>` must expand statically to at most N jobs, whatever its axes are called.
- **Concurrency**: every workflow triggered by an active `pull_request`/`pull_request_target` or a branch `push` defines a top-level `concurrency:` with a non-empty `group:` and an explicit `cancel-in-progress:`. When `push` covers the default branch, `cancel-in-progress` must never cancel default-branch runs: use `${{ github.ref != 'refs/heads/main' }}` (or `false`).
- **macOS cache keys**: never put `ImageVersion` in a macOS cache key (hosted macOS pools rotate two images, so the key keeps missing); hash `clang --version` + `xcrun --show-sdk-version` instead. On any OS, `${{ env.ImageVersion }}` in a cache key is an empty string unless the workflow/job/step `env:` declares it.
- **`setup-pion` cache parity** (`[cache-parity]`, always on, repository-wide across workflow files): every `setup-pion` `mode: restore` needs some job that saves the same `prefix`/`slot` (a `mode: save` after a `mode: restore`; `slot` defaults to the job id, `prefix` to `pion`), otherwise the restore is dead. A restore-only job must also run on a runner whose key can match a saver: today that is the same static `runs-on` label set (a sequence compares as a set), because the current CAS key carries os/arch and the host C toolchain fingerprint (`cc_abi`), so `ubuntu-24.04` never hits what `ubuntu-latest` saved. This follows the upstream key derivation (`setup_pion_cache_compatible` in `scripts/check-ci-policy.sh`, relaxed in the same change that narrows the key), not a fixed org rule. Jobs whose `runs-on`, `slot`, `prefix` or `mode` are expressions are skipped.
- **Path dependencies stay in the repository** (`[path-dep-escape]`, on by default, `--no-check-path-deps` turns it off): every `path` of a `pion.toml` dependency (`[dependencies]`, `[dev-dependencies]`, `[workspace.dependencies]`, `[target.*.dependencies]`, as an inline table, a dotted key or a `[dependencies.<name>]` table) and every `[workspace]` `members` / `default-members` / `exclude` entry must resolve inside the repository root (the git top-level holding the checked root), both lexically and after symlinks (those on disk and those committed in `HEAD`, so a sparse checkout cannot hide one), compared by path components; an absolute path always fails, `members` globs are expanded and checked, and a symlinked `pion.toml` must point inside the repository. Manifests are read with `tomllib` (Python 3.11+) or the script's own TOML reader, which the self-test checks against `tomllib`. Depend on a published version pinned by `pion.lock` instead of a sibling checkout. In the reusable policy workflow it is off unless the caller passes `check-path-deps: true`, which also checks out every `pion.toml`.
- **Application native glue** (`[native-std-bypass]`, opt-in `--check-native-glue`, for application repositories only, not `pion`, `invar` or `pion-native`): C, C++, Objective-C and Swift sources (extensions in any case; outside `vendor`, `third_party`, `build`, `Pods`, `DerivedData` and hidden directories; symlinks are followed only while they stay in the repository, and one that leaves it fails; comments, string literals and `#error`/`#warning` lines do not count, Swift `\(...)` interpolations do) may not call the native APIs that `std/fetch`/`std/http`, `std/tls`, `std/dial`, `std/proc`, `pion-native/sqlite` and `pion-native/keyring` already cover (`--help` lists the symbols). Existing debt goes in `--native-allowlist <file>` as `<rel_posix_path>:<rule>=<max_count>` lines, generated once with `--print-native-allowlist`; it only shrinks: an unlisted hit or a count above its cap fails, and a cap above the current count fails too (`[native-std-bypass-ratchet]`) until the line is lowered or deleted.

Validate any repository's workflows locally or in CI with:

```sh
sh scripts/check-ci-policy.sh
sh scripts/check-ci-policy.sh --self-test
```

Non-Pion org repositories keep every org-wide hard rule but may relax the Pion profile with `--max-timeout 5 --no-require-timing`; `--forbid-pr-cache-save` additionally rejects `actions/cache` / `actions/cache/save` of heavy build caches (`pion-cas`, `.cache/pion`, `PION_CACHE_DIR`, `target`, `ms-playwright`, `mbc-store`), `setup-pion` steps with any `save-on-pr` other than `false`, and `msys2/setup-msys2` steps without `cache: false` (its default `cache: true` saves a `msys2-pkgs-*` package cache per PR ref) that are not guarded to the default branch in `pull_request` workflows. `--isolate-write-jobs <workflow>:<job>=<pin>` (repeatable; Pion's `ci.yml` passes it for `toolchain-publish`) applies, in a workflow that runs unmerged code (`pull_request`, `pull_request_target`, `merge_group`), three rules that hold by construction: the top-level `permissions:` must be an explicit mapping of `read`/`none` values; every job's `permissions:` must be absent or such a mapping, except the pinned jobs; and each pinned job must exist with its pin unchanged. The pin is the sha256 of the canonical JSON (sorted keys, compact, UTF-8) of the job as parsed, anchors expanded, together with the workflow's top-level `env` and `defaults.run` (they change what a job runs without changing the job); `--print-write-job-pin <workflow>:<job>` prints it, and a mismatch prints the new value. Duplicate mapping keys fail (GitHub would read another value than the check). Update a pin only after reviewing the change to that job as a supply-chain change. What it is and is not: a regression check before merging (no write permission slips into another job; the publish job does not change unreviewed), not an enforcement boundary: a candidate tree can change the workflow, this script and the pin together, so changes to them are owned by review; `pull_request` runs from forks are read-only by GitHub's own rule.

### Org-wide reusable policy gate

Any AFK-surf repository, public or private, can run the same linter without vendoring it:

```yaml
jobs:
  ci-policy:
    uses: AFK-surf/pion/.github/workflows/reusable-ci-policy.yml@main
    with:
      # policy-ref: <sha>        # when pinning `@<sha>`, pass the same sha here
      max-timeout: 5            # Pion repos keep the default 3
      require-timing: false     # Pion repos keep the default true
      forbid-pr-cache-save: true
      # allow-legacy-shards: "ci.yml:e2e=2"
      # allow-notarize-timeouts: "release.yml:macos-release"
      # check-path-deps: true     # [path-dep-escape]: also checks out every pion.toml
      # check-native-glue: true   # [native-std-bypass] (application repos): checks out the whole tree at depth 1
      # native-allowlist: ci/native-allowlist.txt   # caller-relative, must stay inside the repository; implies check-native-glue
```

The source rules are off by default in the reusable workflow, so callers turn them on one repository at a time; a caller with neither on keeps the `.github/workflows`-only checkout.

### Org-wide `setup-pion` cache action

`AFK-surf/pion/.github/actions/setup-pion` (Python 3 stdlib only) restores and saves the Pion CAS and git dependency caches. Keys come from `pionc cache key --json` (toolchain identity, `cc --version` + macOS `xcrun --show-sdk-version`, never `ImageVersion`, and the `pion.lock` files); an older `pionc`, `pion-id:` or `cc: none` uses an equivalent built-in implementation. By default, the CAS is saved at most once per lock state per UTC day (`<key>-<YYYY-MM-DD>`) and restored by the same-locks prefix first, then by the toolchain prefix; the git cache is keyed by the lock files alone. For frequent pushes with unchanged or absent lock files, set `refresh-hours` on restore to a positive divisor of 24 (default `24`). With `4`, the CAS key gains a UTC suffix from `-h00` through `-h20` in four-hour steps. The first eligible main build in each bucket can restore the previous snapshot and save a fresh one. Start with `4` for busy repositories because shorter intervals such as `1` can create more snapshots per day and use up the repository’s [default 10 GB cache quota](https://docs.github.com/en/actions/reference/workflows-and-actions/dependency-caching#usage-limits-and-eviction-policy) faster.

**Pin the action to `refs/heads/setup-pion`, not `main`.** When pinning `uses: AFK-surf/pion/.github/actions/setup-pion@<setup-pion branch sha>`, use a commit on the minimal-tree linear branch `refs/heads/setup-pion` (for example, `a4bf0c26783db2fb37084e23e341a0f429042d5c`; fetch the latest with `git ls-remote https://github.com/AFK-surf/pion.git refs/heads/setup-pion`). Pinning a `main` commit makes GitHub Actions `Set up job` download the whole repository tarball (~20 MB), whereas `refs/heads/setup-pion` is a linear, append-only orphan branch (never force-pushed) containing only `.github/actions/setup-pion/{action.yml,setup-pion-ci.py}` (~30 KB), synced by appending a commit after changes to `.github/actions/setup-pion/**` on `main`. This keeps the action path identical (`AFK-surf/pion/.github/actions/setup-pion@<sha>`) and remains compatible with `scripts/check-ci-policy.sh`. Keep `PION_REV` pinned to a full 40-hex commit SHA on `main` (used to fetch prebuilt toolchains or bootstrap from source); only `uses: AFK-surf/pion/.github/actions/setup-pion@...` pins a commit on `refs/heads/setup-pion`.

Packing delegates to `pionc cache pack-ci --json` the same way. `mode: restore` always exports both `PION_CACHE_DIR` and an explicit `PION_GIT_CACHE_DIR` (never derived from `PION_CACHE_DIR`), so a later `PION_CACHE_DIR` override cannot orphan the restored git cache. Setting `git-cache: false` (default `true`) skips restoring, packing and saving the Git dependency cache while still exporting a decoupled `PION_GIT_CACHE_DIR` (so Git dependencies never land inside `PION_CACHE_DIR`), and isolates the CAS cache prefix (`<prefix>-cas.nogit-` instead of `<prefix>-cas-`) so `git-cache: false` and `git-cache: true` never share or prefix-match keys. `mode: save` only saves on the default branch (unless `save-on-pr: true`), only when `JOB_START_EPOCH + job-timeout-s - now >= save-reserve-s` (without `JOB_START_EPOCH`, measured from the restore step), only on a non-exact hit (or when re-keying to a new `pion-rev`), and never saves the git cache when it holds 0 bytes after packing (repositories without git dependencies); before saving it drops transient state (`pins/`, `ssa_tmp/`, `ws_stage/`, `priv_obj/`, `inflight/`, `.pion_ld.*`, `.pion_ws.*`, `*.tmp.*`, git `repos-v2/`/`repos/`/`trash/`; optional `drop-ssa`, `drop-testbin` (reusable `testbin/*.o`, `testbin/*.reach` and `testmeta/` entries stay while linked test executables go), `drop-testmeta`, `drop-testres`, `drop-reachfp`, `drop-cstub`, `drop-bin` and `max-mb` LRU) while keeping `ssa/` by default (wasm32 units hit on `ssa/<key>.ssa`). `drop-ssa` removes only the `.ssa` texts: `ssa/<key>.syms` and `ssa/<key>.reach` sidecars stay, because `--profile` builds reuse a cached unit only with `.syms` and reachability runs avoid `REBUILD_REACH` only with `.reach`. `drop-testmeta`, `drop-testres`, `drop-reachfp` and `drop-cstub` are strict policies delegated exclusively to `pionc cache pack-ci`: when `pionc` is missing or rejects one of those flags, `mode: save` fails closed (skips saving with a warning and populates `skip-reason`) instead of falling back to the built-in pack. `working-set: true` (off by default) keeps only the CAS rows the job used since the restore step (`pionc cache pack-ci --used-since <restore time>`), which stops a cache inherited through `restore-keys` from only ever growing; it is off by default because a run that skipped some steps (a failed or partial job) would drop the units of those steps, and the next run recompiles them. The built-in fallback cannot tell which rows were used and keeps the whole CAS (with a warning).

To pre-warm a cache on the default branch for a target new `pion-rev` (avoiding cold 3-minute timeouts on bump PRs), run `mode: save` with `pion-rev: <40-hex target SHA>` on `refs/heads/<default-branch>` (with or without an earlier `mode: restore`). When `pion-rev` is passed to `restore` or `save` (without a conflicting `pion-id`), both use the built-in key with `pion_id=<pion-rev>`. Keep `slot`, `prefix`, `locks`, `cc`, `refresh-hours`, `git-cache` and `runs-on` aligned between the default-branch pre-warm job and the bump PR's `mode: restore` step (and pass `pion-rev` or matching `pion-id` on the PR side too, so both compute the same built-in key instead of mixing `pionc cache key` with `builtin`).

```yaml
      - name: Record job start
        run: echo "JOB_START_EPOCH=$(date +%s)" >> "$GITHUB_ENV"
      - uses: actions/checkout@v4
      # ... restore or build the pinned toolchain so `pionc` is on PATH ...
      - uses: AFK-surf/pion/.github/actions/setup-pion@<setup-pion branch sha>   # commit on refs/heads/setup-pion, e.g. a4bf0c26783db2fb37084e23e341a0f429042d5c
        with:
          mode: restore
          refresh-hours: 4              # optional, defaults to 24
          pion-id: ${{ env.PION_REV }}   # optional: skip hashing pionc + libpionrt.a
          win-unzip-shim: ${{ runner.os == 'Windows' }}
      - run: pionc test --json
      - uses: AFK-surf/pion/.github/actions/setup-pion@<setup-pion branch sha>   # commit on refs/heads/setup-pion
        with:
          mode: save
          job-timeout-s: 180
          save-reserve-s: 35
          drop-testbin: true
```

### Prebuilt toolchains of `main` commits (`setup-pion` `mode: fetch`)

`AFK-surf/pion`'s `main` CI publishes, at the end of each platform's bootstrap job, the toolchain that job just built and checked, with the layout and zero-environment self-check of the `v*` releases (`bin/pionc`, `bin/qbe`, `lib/libpionrt.a`, `share/pion/{std,runtime,pion_wasm_rt*.mjs}`):

```
https://github.com/AFK-surf/pion/releases/download/ci-toolchains-<sha[0]>/pion-<full PION_REV sha>-<platform>.tar.gz   (.zip on Windows)
https://github.com/AFK-surf/pion/releases/download/ci-toolchains-<sha[0]>/pion-<full PION_REV sha>-<platform>.tar.gz.sha256
```

`<sha[0]>` is the first hex digit of the lower-case SHA (`ci-toolchains-0` … `ci-toolchains-f`, 16 prereleases, never `Latest`), and `<platform>` one of `linux-x86_64`, `linux-arm64`, `darwin-arm64`, `windows-x86_64`, `windows-arm64`. GitHub allows 1000 assets per release and each commit adds 10 (5 platforms × archive + `.sha256`), so each release keeps each platform's newest 48 commits (≤ 480 assets; newest by when each commit's first asset was uploaded, except that the commit a run publishes always counts as the newest in that run, so re-running an old commit's CI keeps it and prunes the oldest other one instead of deleting what it just checked): 16 × 48 = 768 commits in all, about 15–25 days of `main` at 30–50 commits a day. While an asset exists it is never replaced: it keeps the bytes first uploaded. A commit pruned from its release and published again (someone re-ran its `main` CI) gets a package built from the same sources, possibly other bytes with their own `.sha256`.

**Provenance.** Only a push to `main` publishes. Its merge queue can stage packages for that push.
Each platform's bootstrap job, which is read-only (`contents: read`, no token), runs `scripts/ci-toolchain.py stage` right after `actions/checkout`: it builds the `--release` compiler from that commit's clean checkout (it reads the commit from `.git`; `GITHUB_SHA` must be it), packages it with `package-release.sh` and its zero-environment self-check, checks the package with the same function `mode: fetch` uses to accept a download, executing tier (size and unpack limits, directory name, `pion-package.json`, and the version and target that freshly built compiler reports), and hands it on as a one-day artifact `toolchain-<platform>` whose ID the job outputs.

**Reuse on a main push.** With `PION_MERGE_QUEUE=on`, the read-only `changes` job looks for a successful, completed `merge_group` run of this workflow at the exact push SHA and checks every `refs/heads/main` cache listed in `PION_CACHE_PREFIXES` with the current input hashes. The wasmi key and the two MSYS2 toolchain keys (`msys2-ucrt64-v2-gcc`, `msys2-clangarm64-v2-clang`, saved only by the Windows bootstrap jobs on `main`, so a cold one must make the push run them) must match exactly. Each Zig prefix must have a `full-<digest>` entry, meaning the producer finished without a skipped link. Linux ARM64 shares one cache across both Windows targets and its Linux E2E. All three must finish. The QBE entries (plain for macOS, Windows x86_64 and Windows ARM64, sanitized for macOS and both Linux architectures) match by input-hash prefix; their last part names the compiler and system. `changes` runs on Linux, and `hashFiles` gives another result on Windows (CRLF checkout, case-insensitive file order), so a Windows job never hashes a key itself: `windows-x86_64-bootstrap` and `windows-arm64` take their QBE prefixes from the `qbe_windows_x86_64_prefix` and `qbe_windows_arm64_prefix` outputs of `changes`, and `scripts/ci-changes.py check-workflow` fails on any `hashFiles` in a Windows job. `scripts/build-qbe-san.sh` also stamps its output with the hash of all its inputs and of the files it wrote, and rebuilds a restored directory that does not match. Restore looks for that exact input hash and `full-` first, even if a partial fill is newer. Legacy and `part-<digest>` keys still restore on a miss so a later push can finish warming them. When the queue run and all these caches are present, `changes` emits `reuse_run_id` along with every unexpired `toolchain-<platform>` artifact from that run that has a SHA-256 digest and at least five minutes left on any reported expiry (none needed if `PION_TOOLCHAIN_PUBLISH=off`): E2E and cross-host parity skip, every reused platform's bootstrap skips, and only platforms missing a staged artifact re-run their own bootstrap on the main push. A queue-run or cache miss, lookup error or timeout runs the normal push jobs. On a hit `CI required` checks that E2E and parity skipped, every reused bootstrap skipped, every missing bootstrap succeeded (unless publishing is off), and `toolchain-publish` succeeded or skipped.

**Publication.** `toolchain-publish`, the workflow's only job with write access (`contents: write`, plus `actions: read` for the artifacts; `check-ci-policy.sh --isolate-write-jobs` pins it), runs after the five bootstrap jobs whatever their outcome: a sparse checkout of its own script, then `scripts/ci-toolchain.py publish`, which independently verifies a reused run against the push run's workflow ID and checked-out SHA, requiring a completed, successful `merge_group`. REST reports `head_branch` as `gh-readonly-queue/main/pr-<number>-<base>` without `refs/heads/`. A nonempty branch must have the `gh-readonly-queue/main/` prefix. A failed verification stops publication. The publisher takes each package by artifact ID, checks the artifact record (this push run or the independently verified `merge_group` run, this commit, exactly the name `toolchain-<platform>`, not expired), downloads its ZIP from the store without the token, bounded, and requires the bytes to hash to the record's `digest` (a record without one is refused), then reads exactly the two expected entries from the ZIP in memory (regular files, not encrypted, size-capped; no path the archive names is ever written) into files it creates itself, checks the package with the static tier of that function (named and labelled for `GITHUB_SHA`, its own checked-out commit; nothing in a package is executed, and it starts no process at all), uploads it, and before reporting success reads each published pair back anonymously with the fetch's bounded download and checks the archive's sha256 against the `.sha256` and its static identity again. A platform is uploaded only when its archive and `.sha256` both came through every check; otherwise that platform is missing this run (a warning) and the others are published, and the job stays green (a warning and a row in its job summary: below). Re-running only `toolchain-publish` uses the same artifact IDs again while they remain available (same commit; first write wins). The job itself can still fail (its checkout, or its 3-minute limit): it is then red, and the only job that needs it, `CI required`, reports that failure on the `main` push run (it gates no merge: under the merge queue, merges are decided by the queue's own runs); nothing about the merged commit changes. Nothing else publishes: no flag or variable does it from a pull request, `workflow_dispatch`, a merge queue or another branch, and outside main and its queue both commands only have `--dry-run`.

**Best effort, not every commit.** There is no toolchain for a commit when: (1) its `main` push only touched `paths-ignore` files (docs, `site/`, …), so CI did not run; (2) its `main` CI run was superseded in the shared concurrency group before it started (several quick merges); (3) a platform's bootstrap job reached its stage step too late, finished it too late to hand the package off, or the step failed or ran out of time (it is `continue-on-error`, so the job stays green with a warning or notice): that platform is missing, the others are published; (4) `toolchain-publish` failed (also `continue-on-error`).

**A missing package is not silent.** Each bootstrap job outputs what became of its stage step (`toolchain-stage`: `handed off: …`, `not handed off: …`, `not started: Ns into the job, start gate Ns`, `stage failed: …`, else the step's outcome), and `toolchain-publish` writes a table to its job summary, one row per platform (packaged by its bootstrap job, handed off to `toolchain-publish`, published by this run, why not), with a `toolchain not published by this run` warning for every other platform. Both say only what this run knows: an earlier run of the same commit may have published a platform this one did not (`status --rev` says what the release has). They make no network request of their own and turn nothing red. A publish process killed outright (its step's timeout) writes no table: its step log, or the watchdog's lines in it, say what happened.

**Time budget.** The package leaves a bootstrap job through `actions/upload-artifact` after the stage step, and no watchdog can cover that step: a step's `timeout-minutes` is whole minutes (the runner converts it to an integer, so `0.5` becomes `0`, which means no limit at all; `check-ci-policy.sh` rejects a non-integer literal, or an expression that is a single non-integer number constant such as `${{ 1.5 }}`; other expressions are only known at run time), and its `timeout-minutes: 1` is only a backstop. So the stage step outputs `handoff=true`, and the upload runs, only when the rest of the job fits the 180 s cap by measured bounds: `seconds into the job + 10 s (the slowest artifact upload of those jobs; the toolchain hand-offs themselves take 1–2 s) + the platform's tail (the longest time from the stage step to the end of the job, plus 2 s) + 5 s ≤ 180 s`. Otherwise it prints a notice with the seconds and nothing is handed off for that platform. Per platform (`start_by` / `handoff_by` / `POST_ALLOWANCE` in `scripts/ci-toolchain.py`; the stage does not start after its start gate, its watchdog ends it, children included, at the hand-off limit, since past it the package could not be handed off anyway):

| platform | start gate | hand-off limit | tail allowance |
|---|---|---|---|
| macOS ARM64 | 152 s | 157 s | 8 s |
| Linux x86_64 | 154 s | 160 s | 5 s |
| Linux ARM64 | 154 s | 157 s | 8 s |
| Windows x86_64 | 145 s | 156 s | 9 s |
| Windows ARM64 | 126 s | 152 s | 13 s |

The remaining risk is stated, not hidden: an upload that GitHub's side stalls for longer than the allowance still runs into the job's 180 s cap and the job is cancelled (red), the same risk every `Upload …` artifact step these jobs already have. `toolchain-publish` has its own 3 minutes (its watchdog ends `publish` at 160 s into that job, by 163 s with its children). Measured on the first publishing `main` run (`267d18c8`, when the bootstrap jobs still published themselves; seconds into the job, then the step's parts; the build and the package/self-check are what stays in the bootstrap jobs, the upload part moves to `toolchain-publish`):

| platform | step start → end | `--release` build | package + self-check | upload, read-back, prune |
|---|---|---|---|---|
| Linux ARM64 | 52 → 59 s | 2.0 s | 0.8 s | 4.0 s |
| macOS ARM64 | 54 → 66 s | 2.8 s | 2.0 s | 6.4 s (creating the release) |
| Windows x86_64 | 87 → 103 s | 4.1 s | 6.5 s | 3.7 s |
| Linux x86_64 | 105 → 115 s | 4.1 s | 1.4 s | 3.7 s |
| Windows ARM64 | 111 → 143 s | 4.7 s | 21.2 s | 3.7 s |

So the part that stays in a bootstrap job takes 3–26 s; what decides whether a platform is published is *when the step starts*. Over the 32 `main` runs before it that ran their bootstrap jobs (2026-12-10), the step would have started (median / p90 / max): macOS ARM64 69 / 82 / 109 s, Linux x86_64 74 / 105 / 116 s, Linux ARM64 94 / 110 / 118 s, Windows x86_64 94 / 109 / 123 s, Windows ARM64 99 / 114 / 127 s. Windows ARM64 is the one that decides: with the earlier allowance of 20 s its start gate was 116 s, which is where the `main` runs peaked, and the two `main` runs after the merge queue landed (`77860ed5`, `f516a6f9`) reached the step at 119 s and published four platforms each. Over the 20 most recent runs of that job up to `f516a6f9` (pull requests included, which reach it the same way) the step would start at a median of 115 s, p90 124 s, max 126 s: the start gate of 126 s admits 20 of 20 (19 of 20 also hand off within 152 s with its 25–27 s stage). Of the 41 `main` commits in that window, 1 ran no CI (`paths-ignore`) and 8 had their run superseded in the shared concurrency group before it started (no position of the step can help those), so about **29 / 41 ≈ 71 %** of `main` commits would have got all five toolchains. Use `status` (below) to pick one. Nothing partial is ever reported as published: an upload cut off midway stays incomplete (`.sha256` missing or not `uploaded`), the fetch misses it, and a later run of that commit replaces a stale incomplete upload after 10 minutes. Re-running the failed jobs of the commit's `main` run (the bootstrap job and `toolchain-publish`) runs both steps again (first write wins, so a rerun never changes what is published). Before bumping a pin, pick a commit that has all five:

```sh
python3 .github/actions/setup-pion/setup-pion-ci.py status            # newest main commits, which are complete
python3 .github/actions/setup-pion/setup-pion-ci.py status --rev <sha> # one commit, per platform
```

(anonymous, bounded by `--timeout-s`, never fails; `--json` for scripts). When nothing at all is published for the commit given with `--rev`, `status` also says whether its shard release is missing while its tag still exists (state `no-release`, and `shard_problem` in `--json`: someone with admin rights must re-create the release for that tag; until then every package of the shard is unreachable, and `toolchain-publish` fails with the same message rather than as an upload failure) or has simply never been created.

`mode: fetch` downloads, over HTTPS only (every redirect hop included; plain HTTP only to a loopback mirror), the archive for `pion-rev` (a full 40-hex commit SHA only: a tag, branch or short SHA is a miss without a request), checks it against its `.sha256` (one line, at most 4096 bytes; with `toolchain-sha256`, against that pinned digest instead, see below), unpacks it (regular files and directories only; unique, Windows-valid, consistently cased names; bounded size and entry count) into a private staging directory, checks that it is the package it asked for (the checksum only proves the bytes match their `.sha256`: the single top-level directory must be `pion-X.Y.Z-g<first 12 hex of the SHA>-<platform>`, and the package must hold a `pion-package.json` of at most 4096 bytes naming exactly that commit, platform and `X.Y.Z-g<sha12>` version, which `scripts/package-release.sh` writes for the per-commit packages), self-tests it there in an empty environment (`bin/pionc`, `bin/qbe`, `lib/libpionrt.a` present; `pionc --version --json` reports the package's `X.Y.Z` and the platform's target: `arm64_apple`, `arm64`, `amd64_sysv`, `arm64_win` or `amd64_win`, else it is a wrong package too; with `self-test: run`, the default, `pionc init` + `pionc run` of a hello), and moves it with one rename into `toolchain-dir`. It is **fail-open**: a 404, network error, checksum mismatch (also a `::warning title=setup-pion: toolchain checksum mismatch::`), a package of another commit, platform or version (also a `::warning title=setup-pion: wrong toolchain package::`), unsafe archive, failed self-test, unknown platform, or running out of time (`fetch-timeout-s`, default 20 s, for the downloads and the unpack; `self-test-timeout-s`, default 40 s; a watchdog ends the whole step after `fetch-timeout-s + self-test-timeout-s + 5` s whatever it is blocked in, the final rename included: it reports the miss 2 s before that, then spends at most those 2 s killing the self-test's process tree and removing the staging directory, and exits whether or not a slow filesystem let it finish; a directory it could not remove is named in a `::warning title=setup-pion: leftover directory::`) is `toolchain-hit=false` and exit 0; the job's own source bootstrap then runs as before. Outputs: `toolchain-hit`, `pionc`, `toolchain-dir`, `toolchain-source` (`download` / `none`), `miss-reason`; on a hit `bin/` is added to `PATH`.

**Pin the digest too (`toolchain-sha256`).** The release's `.sha256` sits next to the archive and is no stronger than it: it proves the bytes arrived intact, not that they are the ones you reviewed. Keep each platform's archive digest with your pin and pass it as `toolchain-sha256` (lines `<platform> <sha256>`, `#` comments allowed, or one bare digest for a single-platform job); `status --rev <sha>` prints them ready to paste, after checking each archive against its `.sha256`:

```text
toolchain-sha256: |
  darwin-arm64 <sha256>
  linux-arm64 <sha256>
  linux-x86_64 <sha256>
  windows-arm64 <sha256>
  windows-x86_64 <sha256>
```

With it, the fetch does not read the release's `.sha256` at all; it hashes the archive as it downloads and compares before anything is unpacked or run. A mismatch is a miss with `::warning title=setup-pion: toolchain-sha256 mismatch::` (the published asset is not the one reviewed, or the commit was pruned and published again with other bytes: check before changing the digest); a malformed value or no line for the job's platform is a miss with `::warning title=setup-pion: toolchain-sha256 unusable::` and no request. Bump `PION_REV` and the digests in the same commit.

**What the fetch costs in a 3-minute job.** A hit downloads one 4–5 MB archive (plus its `.sha256` without a pinned digest) and self-tests it: 1–4 s on hosted runners for the download, about 6 s in all from a distant network. A commit with nothing published is one request answered 404 (sub-second; about 1 s from a distant network), then the fallback. The worst case is a stalled network: the miss comes at `fetch-timeout-s` (20 s) for the downloads, and the step ends by `fetch-timeout-s + self-test-timeout-s + 5` s (65 s with the defaults) only if a self-test also hangs; lower both in a job whose fallback needs more of the 180 s.

The fetch never reuses or replaces anything on disk: `toolchain-dir` must not exist or be empty (anything else is a miss without a download), and without it every fetch installs into a new directory under `$RUNNER_TEMP`. Call it once per job, read the directory from its `toolchain-dir` output, and do not put that directory in `actions/cache`: each job downloads again (1–4 s). Keep the job's fallback (cache restore + bootstrap) in a directory of its own, with `PION_REV` in that cache's key and no restore prefix that spans revs, so the fallback never picks up another rev's compiler either. The key also carries a layout version (`pion-toolchain-v2-…`; v1 was the three copied files without `share/pion/runtime`, where `--profile` fails): bump it whenever what the bootstrap step installs changes, or an exact hit restores the old layout and skips the install.

Recommended order in a job: **fetch → only on a miss: the job's own toolchain cache + source bootstrap (another directory) → `setup-pion` `restore` → build/test → `setup-pion` `save`**. Pin the action to a commit on `refs/heads/setup-pion` (not a `main` commit or `@main`): it executes the binaries it downloads, `@main` would run whatever `main` holds on each run, and pinning a `main` SHA downloads the full ~20 MB repository tarball instead of the ~30 KB minimal action tree. Keep `PION_REV` pinned to a full 40-hex commit SHA on `main` (for prebuilt toolchains and source bootstrap); only the `uses:` ref comes from `refs/heads/setup-pion` (e.g. `a4bf0c26783db2fb37084e23e341a0f429042d5c`, latest via `git ls-remote https://github.com/AFK-surf/pion.git refs/heads/setup-pion`).

```yaml
      - name: Fetch the prebuilt Pion toolchain
        id: pion
        uses: AFK-surf/pion/.github/actions/setup-pion@<setup-pion branch sha>   # commit on refs/heads/setup-pion, e.g. a4bf0c26783db2fb37084e23e341a0f429042d5c (not PION_REV or @main)
        with:
          mode: fetch
          pion-rev: ${{ env.PION_REV }}
          toolchain-sha256: ${{ env.PION_TOOLCHAIN_SHA256 }}   # reviewed digests kept with the pin (status --rev)
      - name: Restore Pion toolchain (miss only)
        if: steps.pion.outputs.toolchain-hit != 'true'
        # ... actions/cache/restore + source bootstrap + actions/cache/save of ~/.cache/pion-toolchain, as in the template below ...
      - uses: AFK-surf/pion/.github/actions/setup-pion@<setup-pion branch sha>   # commit on refs/heads/setup-pion
        with:
          mode: restore
          pion-id: ${{ env.PION_REV }}
      # later steps: the toolchain is ${{ steps.pion.outputs.toolchain-dir }} on a hit, ~/.cache/pion-toolchain otherwise
```

The Linux and macOS packages carry `lib/libpionrt_prof.a`; the Windows packages do not yet (a known difference), so `--profile` there builds it on demand from `share/pion/runtime` and needs a C compiler in the job. On Windows, pass `self-test: version` when the C toolchain the hello needs to link (MSYS2 gcc, or MSVC with `PION_WIN_ABI=msvc`) is only installed after the fetch, and skip `msys2/setup-msys2` on a hit when nothing else in the job needs it.


**Merge-queue batches.** `AFK-surf/pion` merges through a GitHub merge queue (rebase, up to 5 pull requests per merge). A batch moves `main` by several commits with one push, so only the batch's last commit gets a `main` push run and a published toolchain; the commits inside the batch get none. Pin `PION_REV` to a commit that has one (`python3 .github/actions/setup-pion/setup-pion-ci.py status` lists them), or rely on the fail-open miss, which bootstraps from source as before.

### Merge queue: one required check

A repository that merges through a merge queue triggers its CI on `pull_request` **and** `merge_group`, and requires one aggregate job (`name: CI required`) rather than the individual jobs:

- A matrix job skipped by a job-level `if` reports a single check with the unexpanded name (`E2E (shard ${{ matrix.shard }}/3)`), so a required `E2E (shard 0/3)` waits forever on a run that skipped it, and every renamed job means a ruleset edit.
- A required check of a workflow a path filter never started stays pending, so a pull request touching only ignored paths could never be queued. Put no `paths`/`paths-ignore` on `pull_request`/`merge_group`; a first `changes` job decides instead (`AFK-surf/pion`: `scripts/ci-changes.py` over `scripts/ci-ignored-paths.txt`, which `on.push.paths-ignore` must equal) and the heavy jobs `needs:` it and skip on `code_changed == 'false'`.
- `CI required` runs with `if: always()`, needs every other job, hands `${{ toJSON(needs) }}` to its verdict and, with a `changes` job, checks `needs.changes.result` and `needs.changes.outputs.code_changed` explicitly: a failed, cancelled or skipped `changes`, or a missing output, is red, never "all skipped, so green" (`scripts/check-ci-policy.sh` `[required-gate]`; `AFK-surf/pion`'s verdict is `scripts/ci-required.py`, which also fails a re-run queue run, `run_attempt > 1`).
- Jobs a pull request may skip (`AFK-surf/pion`: the macOS lane while repository variable `PION_MERGE_QUEUE=on`) are listed in the verdict; on `merge_group` nothing may be skipped. Caches a `merge_group` run saves are scoped to its temporary branch and read by no one: keep saving from `main` pushes.

---

## Standard Single-Job Workflow Template (Linux, macOS, Windows)

Copy and adapt this template for Pion repositories. Pin `uses: AFK-surf/pion/.github/actions/setup-pion@<setup-pion branch sha>` to a commit on the minimal-tree linear branch `refs/heads/setup-pion` (e.g. `a4bf0c26783db2fb37084e23e341a0f429042d5c`; latest via `git ls-remote https://github.com/AFK-surf/pion.git refs/heads/setup-pion`) rather than a `main` commit so `Set up job` downloads ~30 KB instead of ~20 MB. Set `PION_REV` separately to the full 40-hex `main` commit SHA your repository builds against (setup-pion's `mode: fetch` takes only full `main` SHAs).

```yaml
name: ci

on:
  push:
    branches: [main]
  pull_request:

permissions:
  contents: read

concurrency:
  group: ci-${{ github.ref }}
  cancel-in-progress: ${{ github.ref != 'refs/heads/main' }}

env:
  PION_REV: "<pinned-pion-commit-sha>"

jobs:
  linux:
    name: Linux x86_64
    runs-on: ubuntu-latest
    timeout-minutes: 3
    steps:
      - name: Record job start
        run: echo "JOB_START_EPOCH=$(date +%s)" >> "$GITHUB_ENV"

      - uses: actions/checkout@v4

      # The toolchain AFK-surf/pion's CI published for PION_REV, in the action's own directory
      # (fail-open: a miss runs the bootstrap below into ~/.cache/pion-toolchain). Same layout.
      - name: Fetch the prebuilt Pion toolchain
        id: pion
        uses: AFK-surf/pion/.github/actions/setup-pion@<setup-pion branch sha>   # commit on refs/heads/setup-pion, e.g. a4bf0c26783db2fb37084e23e341a0f429042d5c
        with:
          mode: fetch
          pion-rev: ${{ env.PION_REV }}

      # Split restore + save avoids `actions/cache` `!` exclusions and lets us
      # skip checking out and bootstrapping Pion completely on a cache hit.
      - name: Restore Pion toolchain (fetch miss only)
        id: pion-toolchain
        if: steps.pion.outputs.toolchain-hit != 'true'
        uses: actions/cache/restore@v4
        with:
          path: ~/.cache/pion-toolchain
          key: pion-toolchain-v2-linux-x86_64-${{ env.PION_REV }}

      - name: Build Pion toolchain (fetch and cache miss only)
        if: steps.pion.outputs.toolchain-hit != 'true' && steps.pion-toolchain.outputs.cache-hit != 'true'
        run: |
          set -eu
          git clone --depth 1 https://github.com/AFK-surf/pion.git /tmp/pion-src
          git -C /tmp/pion-src fetch --depth 1 origin "$PION_REV"
          git -C /tmp/pion-src checkout --detach "$PION_REV"
          (cd /tmp/pion-src && sh scripts/build-release.sh)
          # The release layout (bin/, lib/, share/pion/{runtime,std}), as in the prebuilt packages:
          # pionc finds its runtime sources there (`--profile` builds its runtime from them on demand).
          PIONC=/tmp/pion-src/out/pionc_release sh /tmp/pion-src/scripts/install.sh --prefix "$HOME/.cache/pion-toolchain" --no-bootstrap
          rm -rf /tmp/pion-src

      - name: Save Pion toolchain
        if: steps.pion.outputs.toolchain-hit != 'true' && steps.pion-toolchain.outputs.cache-hit != 'true'
        uses: actions/cache/save@v4
        with:
          path: ~/.cache/pion-toolchain
          key: pion-toolchain-v2-linux-x86_64-${{ env.PION_REV }}

      # Scope restore-keys strictly to the same PION_REV so stale ABI/SSA objects are never mixed.
      - name: Cache Pion CAS
        uses: actions/cache@v4
        with:
          path: ~/.cache/pion/cas
          key: pion-cas-linux-x86_64-${{ env.PION_REV }}-${{ hashFiles('pion.toml', 'src/**/*.pion') }}
          restore-keys: |
            pion-cas-linux-x86_64-${{ env.PION_REV }}-

      - name: Format, check, and test (single-runner multicore)
        env:
          PION_FETCHED_DIR: ${{ steps.pion.outputs.toolchain-dir }}
        run: |
          set -euo pipefail
          TC="${PION_FETCHED_DIR:-$HOME/.cache/pion-toolchain}"   # the fetched toolchain, else the bootstrapped one
          export PATH="$TC/bin:$PATH"
          export PION_QBE="$TC/bin/qbe"
          export PION_RT_LIB="$TC/lib/libpionrt.a"
          export PION_CACHE_DIR="$HOME/.cache/pion/cas"

          # Run independent read-only checks concurrently on the runner's cores.
          # Capture command output before piping to grep so non-zero compiler exit codes are never masked.
          (
            set -euo pipefail
            OUT="$(pionc fmt --check --json)"
            printf '%s' "$OUT" | grep -q '"ok":true'
          ) &
          pid_fmt=$!
          (
            set -euo pipefail
            OUT="$(pionc check --json)"
            printf '%s' "$OUT" | grep -q '"ok":true'
          ) &
          pid_chk=$!

          rc=0
          wait "$pid_fmt" || rc=1
          wait "$pid_chk" || rc=1
          if [ "$rc" -ne 0 ]; then
            exit "$rc"
          fi

          OUT="$(pionc test --json)"
          printf '%s\n' "$OUT"
          printf '%s' "$OUT" | grep -q '"ok":true'
          printf '%s' "$OUT" | grep -q '"failed":0'

      - name: Check 60s duration target
        if: always()
        run: |
          ELAPSED=$(( $(date +%s) - JOB_START_EPOCH ))
          echo "Job linux duration: ${ELAPSED}s"
          if [ "$ELAPSED" -gt 60 ]; then
            echo "::warning title=CI duration > 60s::linux took ${ELAPSED}s (target <= 60s, hard timeout 180s)"
          fi

  macos:
    name: macOS ARM64
    runs-on: macos-15
    timeout-minutes: 3
    steps:
      - name: Record job start
        run: echo "JOB_START_EPOCH=$(date +%s)" >> "$GITHUB_ENV"

      - uses: actions/checkout@v4

      - name: Fetch the prebuilt Pion toolchain
        id: pion
        uses: AFK-surf/pion/.github/actions/setup-pion@<setup-pion branch sha>   # commit on refs/heads/setup-pion, e.g. a4bf0c26783db2fb37084e23e341a0f429042d5c
        with:
          mode: fetch
          pion-rev: ${{ env.PION_REV }}

      - name: Restore Pion toolchain (fetch miss only)
        id: pion-toolchain
        if: steps.pion.outputs.toolchain-hit != 'true'
        uses: actions/cache/restore@v4
        with:
          path: ~/.cache/pion-toolchain
          key: pion-toolchain-v2-darwin-arm64-${{ env.PION_REV }}

      - name: Build Pion toolchain (fetch and cache miss only)
        if: steps.pion.outputs.toolchain-hit != 'true' && steps.pion-toolchain.outputs.cache-hit != 'true'
        run: |
          set -eu
          git clone --depth 1 https://github.com/AFK-surf/pion.git /tmp/pion-src
          git -C /tmp/pion-src fetch --depth 1 origin "$PION_REV"
          git -C /tmp/pion-src checkout --detach "$PION_REV"
          (cd /tmp/pion-src && sh scripts/build-release.sh)
          # The release layout (bin/, lib/, share/pion/{runtime,std}), as in the prebuilt packages:
          # pionc finds its runtime sources there (`--profile` builds its runtime from them on demand).
          PIONC=/tmp/pion-src/out/pionc_release sh /tmp/pion-src/scripts/install.sh --prefix "$HOME/.cache/pion-toolchain" --no-bootstrap
          rm -rf /tmp/pion-src

      - name: Save Pion toolchain
        if: steps.pion.outputs.toolchain-hit != 'true' && steps.pion-toolchain.outputs.cache-hit != 'true'
        uses: actions/cache/save@v4
        with:
          path: ~/.cache/pion-toolchain
          key: pion-toolchain-v2-darwin-arm64-${{ env.PION_REV }}

      - name: Cache Pion CAS
        uses: actions/cache@v4
        with:
          path: ~/.cache/pion/cas
          key: pion-cas-darwin-arm64-${{ env.PION_REV }}-${{ hashFiles('pion.toml', 'src/**/*.pion') }}
          restore-keys: |
            pion-cas-darwin-arm64-${{ env.PION_REV }}-

      - name: Check and test
        env:
          PION_FETCHED_DIR: ${{ steps.pion.outputs.toolchain-dir }}
        run: |
          set -euo pipefail
          TC="${PION_FETCHED_DIR:-$HOME/.cache/pion-toolchain}"   # the fetched toolchain, else the bootstrapped one
          export PATH="$TC/bin:$PATH"
          export PION_QBE="$TC/bin/qbe"
          export PION_RT_LIB="$TC/lib/libpionrt.a"
          export PION_CACHE_DIR="$HOME/.cache/pion/cas"
          CHK="$(pionc check --json)"
          printf '%s' "$CHK" | grep -q '"ok":true'
          OUT="$(pionc test --json)"
          printf '%s\n' "$OUT"
          printf '%s' "$OUT" | grep -q '"ok":true'
          printf '%s' "$OUT" | grep -q '"failed":0'

      - name: Check 60s duration target
        if: always()
        run: |
          ELAPSED=$(( $(date +%s) - JOB_START_EPOCH ))
          echo "Job macos duration: ${ELAPSED}s"
          if [ "$ELAPSED" -gt 60 ]; then
            echo "::warning title=CI duration > 60s::macos took ${ELAPSED}s (target <= 60s, hard timeout 180s)"
          fi

  windows:
    name: Windows x86_64
    runs-on: windows-latest
    timeout-minutes: 3
    defaults:
      run:
        shell: msys2 {0}
    steps:
      - name: Record job start
        shell: pwsh
        run: |
          $epoch = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
          "JOB_START_EPOCH=$epoch" | Out-File -FilePath $env:GITHUB_ENV -Encoding utf8 -Append

      - uses: actions/checkout@v4

      # `self-test: version`: gcc (MSYS2) is installed only below. The fetched toolchain is in the
      # action's own directory; the fallback bootstraps into RUNNER_TEMP/pion-bootstrap.
      - name: Fetch the prebuilt Pion toolchain
        id: pion
        uses: AFK-surf/pion/.github/actions/setup-pion@<setup-pion branch sha>   # commit on refs/heads/setup-pion, e.g. a4bf0c26783db2fb37084e23e341a0f429042d5c
        with:
          mode: fetch
          pion-rev: ${{ env.PION_REV }}
          self-test: version

      - name: Restore Pion toolchain (fetch miss only)
        id: pion-toolchain
        if: steps.pion.outputs.toolchain-hit != 'true'
        uses: actions/cache/restore@v4
        with:
          path: ${{ runner.temp }}/pion-bootstrap
          key: pion-toolchain-v2-windows-x86_64-${{ env.PION_REV }}

      - uses: msys2/setup-msys2@v2
        with:
          msystem: UCRT64
          update: false
          cache: false # pacman downloads faster than a cache restores; true saves one per PR ref
          install: >-
            mingw-w64-ucrt-x86_64-gcc
            gzip
            diffutils

      - name: Build Pion toolchain (fetch and cache miss only)
        if: steps.pion.outputs.toolchain-hit != 'true' && steps.pion-toolchain.outputs.cache-hit != 'true'
        run: |
          set -eu
          TC="$(cygpath -u "$RUNNER_TEMP")/pion-bootstrap"
          git clone --depth 1 https://github.com/AFK-surf/pion.git /tmp/pion-src
          git -C /tmp/pion-src fetch --depth 1 origin "$PION_REV"
          git -C /tmp/pion-src checkout --detach "$PION_REV"
          (cd /tmp/pion-src && sh scripts/build-release.sh)
          # The release layout (bin/, lib/, share/pion/{runtime,std}), as in the prebuilt packages.
          PIONC=/tmp/pion-src/out/pionc_release.exe sh /tmp/pion-src/scripts/install.sh --prefix "$TC" --no-bootstrap
          rm -rf /tmp/pion-src

      - name: Save Pion toolchain
        if: steps.pion.outputs.toolchain-hit != 'true' && steps.pion-toolchain.outputs.cache-hit != 'true'
        uses: actions/cache/save@v4
        with:
          path: ${{ runner.temp }}/pion-bootstrap
          key: pion-toolchain-v2-windows-x86_64-${{ env.PION_REV }}

      - name: Cache Pion CAS
        uses: actions/cache@v4
        with:
          path: ~/.cache/pion/cas
          key: pion-cas-windows-x86_64-${{ env.PION_REV }}-${{ hashFiles('pion.toml', 'src/**/*.pion') }}
          restore-keys: |
            pion-cas-windows-x86_64-${{ env.PION_REV }}-

      - name: Check and test
        env:
          PION_FETCHED_DIR: ${{ steps.pion.outputs.toolchain-dir }}
        run: |
          set -euo pipefail
          if [ -n "${PION_FETCHED_DIR:-}" ]; then TC="$(cygpath -u "$PION_FETCHED_DIR")"; else TC="$(cygpath -u "$RUNNER_TEMP")/pion-bootstrap"; fi
          export PATH="$TC/bin:$PATH"
          export PION_QBE="$TC/bin/qbe.exe"
          export PION_RT_LIB="$TC/lib/libpionrt.a"
          export PION_CACHE_DIR="$HOME/.cache/pion/cas"
          CHK="$(pionc.exe check --json)"
          printf '%s' "$CHK" | grep -q '"ok":true'
          OUT="$(pionc.exe test --json)"
          printf '%s\n' "$OUT"
          printf '%s' "$OUT" | grep -q '"ok":true'
          printf '%s' "$OUT" | grep -q '"failed":0'

      - name: Check 60s duration target
        if: always()
        shell: pwsh
        run: |
          $elapsed = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - [int64]$env:JOB_START_EPOCH
          Write-Host "Job windows duration: ${elapsed}s"
          if ($elapsed -gt 60) {
            Write-Host "::warning title=CI duration > 60s::windows took ${elapsed}s (target <= 60s, hard timeout 180s)"
          }
```

---

## This repository: which E2E suites run on macOS

The macOS ARM64 E2E jobs (`scripts/verify-all.sh --e2e-only`; in the merge queue, and on a pull request labelled `ci:macos`) run every suite that can tell something on macOS that the Linux x86_64 and Linux ARM64 lists cannot. A suite stays on macOS when any of these holds:

1. it was red on macOS while the same run's Linux jobs were green (CI history);
2. its script handles Mach-O or Apple tools (Mach-O, `LC_*` load commands, otool, codesign, lipo, xcrun, deployment target, dylib, libSystem, `/System/`, `__TEXT`);
3. it branches on Darwin (`Darwin`, `$OSTYPE`; a `uname` that only separates Windows from POSIX does not count);
4. it inspects objects or links (`--emit-obj`, `--obj`, `--emit-staticlib`, ld, ar, nm, objdump, readelf, strip, dead-strip);
5. it checks native CAS identity or native outputs byte for byte (nativebin, CAS hit / miss counts, cold against warm, `cmp` of binaries);
6. it runs natively a runtime feature with an `__APPLE__` branch in `runtime/pion_rt.c` (threads and multithreaded allocation, TLS, channels, mutexes, atomics, clocks, processes, sockets, mmap);
7. it is the e2e of a std package whose `csrc` has Darwin code (dial, fs, os, proc, rand, term, tls);
8. it runs a platform packaging or install script (`scripts/package-release.sh`, `install.sh`);
9. what it tests is arm64 / Apple back-end or ABI code generation (by the script's content, not its name: QBE arm64 suites, C ABI calls and function values).

The keyword rules (2–5) only find candidates; a suite moves only after its whole script (and the files it runs) has been read, with a `# offload S: <what it checks, with script line numbers, and why that does not depend on the host>` comment in the `E2E_OFFLOAD` list of `scripts/verify-all.sh`, or `# offload R: <why>` when a runtime word matched but that feature is not what the suite tests. What moves is a suite that compiles and runs native programs only by the way, to check language semantics, the front end or tool behaviour that do not depend on the platform (typically native output == Wasm32 output, or SSA text plus output); it keeps its macOS coverage in the daily backstop, and a macOS-only regression there shows up at most a day later, off the merge path. What an assertion of the suite itself depends on the platform for (rules 1–9) stays.

A suite may split when one switch cleanly separates the host-independent checks. The macOS merge list keeps the host-dependent sections. Both Linux lists run the complete compiler suites by default, but for the parts the Linux ARM64 job leaves to Linux x86_64 (below). Only the daily macOS backstop (`--e2e-offloaded`) exports `PION_OFFLOAD_ONLY=1` so `diag_deps`, P29A, P114, P116, P118, P119, P120, P130 and Wave J1 shard `2/6` run just the omitted checks and their prerequisites. P145 still needs the native reference outputs, and the site Chrome layout check runs in `.github/workflows/site.yml` (and the full local gate) rather than the daily macOS backstop. Suites that do not split cleanly stay whole.

- `PION_DIAG_DEPS_ALL` adds the synthetic ELF/Mach-O/PE format checks, readelf/objdump differentials, and mutation tests. The merge queue keeps the real host executable `--allow-system` gate and `std` C glue `native-size` attribution.
- `PION_P29A_ALL` adds the standalone non-Apple ELF and COFF object checks. The merge queue keeps all Apple targets, Xcode links, the AArch64 ELF workspace archive with its Darwin `AR` override, and the cross-runtime checks.
- `PION_P130_ALL` and `PION_P145_ALL` add the Wasm32 and Node checks. P130 retains native SSA, program output, ASan and archive checks. P145 retains both PIR settings for native debug and release builds.
- In Wave J1 shard `2/6`, the merge queue sets `PION_J1_RC_ONLY=1` to keep case 51e's native and ASan links and runs in both modes. The full shard also checks language semantics by output and diagnostics.
- For the site, the merge queue sets `SITE_SKIP_LAYOUT=1` and keeps the generator's tests, native SSG and page check. Chrome layout and animation run in the separate Linux x86_64 `.github/workflows/site.yml` job on site-related pull requests and main pushes, and in the full local gate (`sh scripts/verify-all.sh`, no flags), not in the daily macOS backstop. The shard checker requires that workflow's full invocation, the merge queue's `SITE_SKIP_LAYOUT=1` entry, the absence of `site/run_e2e.sh` from `--e2e-offloaded`, and the full invocation in local mode.
- `PION_P114_ALL` adds the fixed non-Apple register dumps and the amd64 dump mutations. The host differential and all sanitizer replays stay on the merge path.
- `PION_P116_ALL` adds the non-Apple checking QBE comparisons. Apple text and Mach-O comparisons, native CAS checks and all clang assembly probes stay on the merge path.
- `PION_P119_ALL` adds the standalone x86 text and ELF checker cases. Darwin assembly, objdump and its negative controls, the host IEEE differential and all sanitizer comparisons stay on the merge path.
- `PION_P118_ALL` and `PION_P120_ALL` add fixed-target QBE text and object checks and sanitized replays to the native arm64_apple sections.

The Linux ARM64 E2E job runs every suite of the Linux list. Inside three of them it leaves out what cannot come out differently on ARM64 and what Linux x86_64 runs in the same pull request and queue runs. Whatever reaches the arm64 back end, a link, the runtime or C of `std` stays.

- `P124_SKIP_SEED=1` and `P120_SKIP_SEED=1`: the SSA of the whole compiler (`bootstrap/pionc-seed.ssa.gz`) compiled for `arm64_win` and `amd64_win`. The code QBE writes for a named target is the same on every host. Both suites keep their fixtures, benchmarks and sanitized replays here, those of the arm64 targets included.
- `PION_SETUP_TEST_ONLY=host` for `scripts/test-setup-pion-ci.sh`, on both architectures: the other sections run against stand-in tools, servers and machine names, all of them in the `linux-x86_64-bootstrap` job.

The full local gate (`sh scripts/verify-all.sh`, no flags) runs each split suite once in full and includes every other suite except the online `tests/e2e/cli_examples` (below), and `.github/workflows/macos-backstop.yml` runs the offloaded list on macOS once a day (`--e2e-offloaded`, not a required check; it bootstraps first, as the queue jobs do, because the offloaded sections need the whole `out/`, sanitizer runtimes included, which the published package does not carry). A suite red there moves back to the macOS list. New suites go to the macOS list; moving one off needs the rules above.

`python3 scripts/e2e-shards.py check` (CI policy step) requires the heaviest macOS shard's predicted test step (the shard's commands replayed through the 3-worker pool with the reference times of `scripts/e2e-shard-times.tsv`, plus ~3 s around it) to be at most 88 s, and fails when a macOS-list suite has no reference time. A line that starts with `PION_E2E_IDLE=1` (a suite that only waits, today `std/tls/e2e/run_stall_e2e.sh` and `run_accept_e2e.sh`) runs beside the workers from the start of its shard, so it counts only when it outlasts them. The number comes from a target and a model, not from a proven rate: the target is that a slow runner alone fails fewer than 1 in 200 (5 ‰) of the runs under the 3-minute cap. The model takes each macOS E2E job as `Set up job` + the 8–16 s around the test step + f × the test step, where f is the job's step time over its shard's median, and replays the jobs of 2026-11-26 to 2026-12-10 (about 6,000; f has p90 1.19 and p99 1.45), three shards per run. With the `Set up job` times of 2026-12-10 from 18:00 UTC on (11–46 s stalls in 10 of 52 jobs, when codeload throttled action downloads), the heaviest shard's step may be at most 88 s for 5 ‰ with 3 shards; with the 15 days' own `Set up job` times it would be 100 s, and the smaller number is the budget. It is recomputed with the same model only when the shard count changes or a new count of job times shows a worse distribution, never because a change went over it. A total of about 225 s over the three shards remains the goal, to leave the check room. Reference times come from hosted runs only (`python3 scripts/e2e-shards.py table <run-id>...`), never from a local machine. When the check fails, move suites off macOS by the rules above or make suites cheaper; never raise the budget. The check reads only the committed table; each macOS E2E job then compares its own run with it (`e2e-shards.py warn`, after the test step, never failing): a warning and a job summary name the suites that took over 1.5× their reference and 5 s more, and a test step over 88 s. One run only says that run was slow; CI governance's daily report counts the warnings across runs. It also fails when an offloaded compiler suite is missing from either Linux list, when a split is incomplete or duplicated, or when a branch named after a std package (stress loops on) would change a list.

Tests that need GitHub or other outside services do not run on the merge path: `.github/workflows/ecosystem-online.yml` runs them once a day (today `tests/e2e/cli_examples`, which fetches real pion-packages) at the newest of the last 30 `main` commits that has a published linux-x86_64 toolchain (`scripts/ci-published-rev.py`: a push of ignored paths only, or a commit inside a merge-queue batch, gets none), with that commit's tests and that toolchain, together with a smoke test of the published per-commit toolchain package (`scripts/ci-published-toolchain-smoke.sh`, also in `macos-backstop` for darwin-arm64). Their offline parts stay on the merge path (`tests/e2e/cli_guide_snippets`, in the Linux lists and the macOS full gate); `tests/e2e/cli_examples` is the one suite the full local gate does not run. The published-package smoke fails the run when the package is published but broken (checksum mismatch, wrong package, failed self-test) and only warns when it is not published yet or cannot be reached. A failed scheduled run writes the failing tests and the start of their output to the job summary (`scripts/ci-failure-summary.py`). None of those 30 commits published fails the run; a status query that cannot tell only warns.

## Release Exception: External Apple `notarytool` Wait

Only a release job that waits on Apple's notary service may relax its job-level timeout, and only on tag/`workflow_dispatch` runs; opt that job in with `--allow-notarize-timeout <workflow>:<job>` (`allow-notarize-timeouts` in the reusable workflow). The linter then requires:

- the job's `timeout-minutes` is `${{ (<tag/dispatch predicates>) && <N> || <M> }}` with `M` at most the usual cap;
- at least one tag/`workflow_dispatch`-gated step is a notarization step, and each notarization step is a submit and nothing else (an app, then the DMG built from the stapled app, is two such steps): its whole `run:` is one line, `xcrun notarytool submit <file> ... --wait` (to wrap it, fold it with YAML's `run: >-`; a backslash continuation is not accepted), the file first, every argument a plain word or a quoted `"$VAR"` / `"${VAR}"`. No `;`, `&&`, `||`, pipe, `$(...)`, backquote, redirection, second line, `--help` or `--version`;
- each notarization step's `if:` is the same condition, character for character apart from spaces and `${{ }}`, as the one in the job's `timeout-minutes`; its effective `shell` (the step's, else `defaults.run.shell` of the job, else of the workflow) is unset, `bash` or `sh`; it sets no `continue-on-error`; its `env:` sets only variables its arguments read;
- each notarization step's `env:` is absent or a literal mapping (its values may be `${{ secrets.X }}`) and does not set `PATH`, `BASH_ENV`, `ENV`, `DEVELOPER_DIR`, `TOOLCHAINS`, `SDKROOT`, `SHELLOPTS`, `BASHOPTS`, `IFS`, `PS4`, `CDPATH`, `LD_*` or `DYLD_*`;
- **every other step** of the job (stapling between two submits too), the timing steps and `uses:` steps included, sets its own integer `timeout-minutes` at most the usual cap, and at least one ungated build/test `run:` step exists.

What this guarantees: in the allowed job, every step but the notarization steps has the usual step time limit, and each notarization step runs only under the condition that gives the job its longer limit and executes its one submit command as written. What it does not: what the job's other steps do to the machine (change `PATH`, select an Xcode with `DEVELOPER_DIR`, install tools) is not checked, and putting something else in place of `xcrun` is forgery that no static check of YAML can exhaust: review owns it. Nor does it hold the other steps' limits together within the usual job limit: each is within it on its own. The check reads no script. Sign, package and staple in steps of their own, and submit in a step by itself (one step per submit). Copy this:

```yaml
  macos-release:
    runs-on: macos-15
    timeout-minutes: ${{ (github.event_name == 'workflow_dispatch' || startsWith(github.ref, 'refs/tags/')) && 15 || 3 }}
    steps:
      - name: Record job start
        timeout-minutes: 1
        run: echo "JOB_START_EPOCH=$(date +%s)" >> "$GITHUB_ENV"
      - uses: actions/checkout@v4
        timeout-minutes: 1
      - name: Build and test
        timeout-minutes: 3
        run: sh scripts/build-release.sh
      - name: Sign and package (releases only)
        if: github.event_name == 'workflow_dispatch' || startsWith(github.ref, 'refs/tags/')
        timeout-minutes: 3
        run: bash scripts/sign-mac.sh dist/App.app dist/App.zip
      - name: Notarize (releases only)
        if: github.event_name == 'workflow_dispatch' || startsWith(github.ref, 'refs/tags/')
        env:
          APP_ZIP: dist/App.zip
          NOTARY_PROFILE: AFK-Developer-ID
        run: xcrun notarytool submit "$APP_ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
      - name: Staple (releases only)
        if: github.event_name == 'workflow_dispatch' || startsWith(github.ref, 'refs/tags/')
        timeout-minutes: 1
        run: xcrun stapler staple dist/App.app
      - name: Check 60s duration target
        if: always()
        timeout-minutes: 1
        run: |
          ELAPSED=$(( $(date +%s) - JOB_START_EPOCH ))
          if [ "$ELAPSED" -gt 60 ]; then
            echo "::warning title=CI duration > 60s::macos-release took ${ELAPSED}s"
          fi
```

Validate with:

```sh
sh scripts/check-ci-policy.sh --allow-notarize-timeout release.yml:macos-release
```

---

## Single-Runner Multicore Parallelism Guidelines

- Use bounded parallelism (`min(usable_cpus, 8)`) inside the existing single job instead of splitting jobs.
- Eliminate duplicate work: do not run full-repo `pionc check` / `pionc test` twice, do not rebuild `--release` binaries inside packaging scripts (pass `--prebuilt-dir`), and skip toolchain checkout/bootstrap on cache hit.
- Include `PION_REV`, all transitive dependency/submodule gitlink SHAs, and source content hashes in the `PION_CACHE_DIR` cache key; keep `restore-keys` strictly prefixed by `PION_REV`.
- To cache git/registry downloads independently of build CAS eviction (e.g. keyed only by `pion.lock`), set `PION_DEP_CACHE_DIR` (or `PION_GIT_CACHE_DIR` / `PION_REGISTRY_CACHE_DIR`). For external sharded test runners, use `pionc test --no-run --json [-o <out>]` against the shared `PION_CACHE_DIR` directly instead of symlinking internal CAS subdirectories; under a bounded `PION_CACHE_DIR` quota, `keep_keys` only protects returned CAS paths from the current `pionc` invocation's own post-run eviction, so deferred or multi-process sharded runs should export each package binary with `-p <pkg> -o <caller-owned-path>`.
- Refresh `pion.lock` after bumping a pin in a multi-package workspace with `pionc fetch`, not plain `pionc check`: only `pionc fetch` (and `add` / `update` / `remove`) resolves the `[dev-dependencies]` of every production-reachable local package, so a later `pionc test --locked --offline` finds them locked.
- Key the `PION_CACHE_DIR` cache on every package of the repository, not just the root: `hashFiles('**/pion.toml', '**/pion.lock', '**/src/**/*.pion')` (plus any other source directories). A key that misses a subpackage stays the same when only that subpackage changes, so the restore is an exact hit, the save step skips it, and the new objects are never cached. Warming a cold cache takes two different commands. To warm the `cstub` objects of packages with `c_sources` or `[link]` inputs, run `pionc test --filter <one test>` normally, not `pionc test --no-run`, which compiles their C inputs fresh and bypasses the `cstub` CAS. To seed every package's test objects and chunks and the pure-Pion `testbin`s, keep `pionc test --no-run`, since a `--filter` skips the objects and chunks of the packages it does not select.

- Cross-compiling with Zig (`pionc build --target amd64_sysv-musl`, `…-gnu.2.28`, `amd64_win`): cache the Zig distribution (or install it), never `$ZIG_GLOBAL_CACHE_DIR`. Zig's cache keys the libc / compiler-rt it builds on file inode numbers, so a restored copy always misses — even at the same path with identical modification times — and only costs restore / save time; budget 20–40 s for each job that links Zig-built libcs (musl, MinGW, compiler-rt).

- Ephemeral test databases on `tmpfs`: on Linux runners, point the scratch directory of SQLite- or storage-heavy tests at `/dev/shm/<job-scratch>` instead of the runner disk, which spares them the cloud disk's `fsync` and WAL latency spikes without changing what the production code writes. Before using it, check that `/dev/shm` exists, is writable and has at least 256 MiB free (`df -Pk /dev/shm`); otherwise fall back to `$RUNNER_TEMP` (fail-open: a missing or small `tmpfs` only costs speed). Export the chosen path for the tests (e.g. `TMPDIR`) and remove it in an `if: always()` step, since `/dev/shm` counts against the runner's memory. Keep durability tests (crash recovery, `fsync` ordering) on the real disk.
- Sparse checkout for monorepo jobs: a job that only checks one subdirectory or package sets `sparse-checkout:` on `actions/checkout` (the package, its `pion.toml`/`pion.lock` and the scripts it runs) with `fetch-depth: 1` and no `submodules:`, so it never downloads unrelated large directories or submodules. List every path the job reads, path dependencies included; a missing one fails the job rather than passing it.
- Verified-tree reuse on `merge_group` or `main` (fail-open): a commit whose git tree (`git rev-parse HEAD^{tree}`) equals the tree of a pull request head that already passed in full in the same repository (for example a pull request that was up to date with the base branch) builds and tests exactly the same files, so the job may skip its full build and tests. Look the run up through the GitHub API (same repository and workflow, `conclusion: success`, every required job `success` rather than `skipped`), read that run's `head_sha` tree from the API and compare it with the checked-out tree. Any API error or timeout, a tree mismatch, a missing run or a required job that did not succeed runs the full job (fail-open, never fail-closed). Jobs that publish or save caches still run, and the reused run's ID is printed in the job summary. This complements the exact-SHA queue-run reuse of a `main` push described above.

---

## Common Anti-Patterns (Rejected by `scripts/check-ci-policy.sh` or CI Reviews)

| Anti-pattern | Why it breaks | Correct pattern |
|---|---|---|
| Splitting jobs, or a `strategy.matrix` expanding to several jobs of one platform (any axis name) | Saturates runner concurrency and causes long queues | Optimize inside the single job (CAS cache, split toolchain cache, multicore parallelism) |
| Missing `push: branches: [main]` alongside `pull_request` | `actions/cache` on PRs cannot read caches from other PRs, causing cold bootstraps on every run | Always trigger on default-branch `push` as well as `pull_request` |
| Raising `timeout-minutes` above `3` | Hides regressions instead of fixing them | Keep `timeout-minutes: 3` (only external `notarytool` tag runs may use `${{ ... || 3 }}` with step-level `timeout-minutes: 3`) |
| `actions/cache` `path:` with `!subdir` negation | `!` exclusions fail during `tar` archive creation | List explicit paths, or split into `actions/cache/restore@v4` + `actions/cache/save@v4` |
| `pionc check --json \| grep -q '"ok":true'` without `pipefail` | If `pionc` prints matching JSON and exits non-zero, `grep` still exits `0` and masks the failure | Use `set -euo pipefail` and capture output first: `OUT="$(pionc check --json)"` then `printf '%s' "$OUT" \| grep -q '"ok":true'` |
| `{ cmd1; cmd2; } \|\| rc=1` under `set -e` | Compound commands on the LHS of `\|\|` disable `set -e` for every inner command, silently hiding `cmd1` failures | Run each parallel branch in its own fail-fast subshell `( set -euo pipefail; cmd1; cmd2 ) &` and check `wait "$pid" \|\| rc=1` |
| Ending a `run:` block with `[ -n "$pid" ] && wait "$pid"` | When the `[ ... ]` condition is false, it is the last command and exits with status `1` | Write `if [ -n "$pid" ]; then wait "$pid"; fi` |
| `xargs` worker exiting `1` on failure | `xargs` keeps dispatching remaining tasks after a failure | Exit `255` inside the worker to stop `xargs` immediately |
| Running code generators concurrently with `pionc fmt --check` | Race condition reading/writing the same `.pion` files | Run codegen before `fmt --check`, never in parallel with it |
| PR or branch-push workflow without top-level `concurrency:` (or without explicit `cancel-in-progress:`) | Superseded runs keep queueing and burning runners | `concurrency: { group: ci-${{ github.ref }}, cancel-in-progress: ${{ github.ref != 'refs/heads/main' }} }` |
| `cancel-in-progress: true` on a workflow whose `push` covers the default branch | Back-to-back merges cancel each other, so the default branch never finishes saving warm caches | `${{ github.ref != 'refs/heads/main' }}` (or `false`) |
| `ImageVersion` in a macOS cache key (or exported to `$GITHUB_ENV`/`$GITHUB_OUTPUT` for one) | Hosted macOS pools rotate two images, so the key keeps missing | Hash `clang --version` + `xcrun --show-sdk-version` (what `setup-pion` does) |
| `${{ env.ImageVersion }}` in a cache key without declaring it in `env:` | The `env` expression context never sees runner OS variables, so it is silently empty | Compute the value in a `run:` step and read it from `steps.<id>.outputs` (not on macOS) |
| Saving `PION_CACHE_DIR`/`target`/`ms-playwright`/`mbc-store` from `pull_request` runs | PR snapshots evict default-branch caches from the repository quota | Split restore/save and guard the save with `if: github.ref == 'refs/heads/main'` (`--forbid-pr-cache-save`) |
| `msys2/setup-msys2` with `cache: true` (or `cache` omitted: it defaults to `true`) | Every PR whose package set differs (e.g. `release: false` on rotating `windows-11-arm` images) saves its own ~80-180 MB `msys2-pkgs-*` cache, filling the 10 GB repository quota | `cache: false`: pacman fetches the packages in seconds (`--forbid-pr-cache-save`) |
| A release/deploy job restoring the `setup-pion` slot that `ci` saves, but on another runner label (e.g. `ubuntu-24.04` vs `ubuntu-latest`), or a slot no job saves | The CAS key carries os/arch and the host C toolchain fingerprint, so the restore never hits and every run builds cold, silently | Run the restore-only job on the saver's exact `runs-on` label, and save every restored slot from a default-branch job (`[cache-parity]`) |
| Overriding `PION_CACHE_DIR` after restoring a git cache that lives under `$PION_CACHE_DIR/git` | `pionc` looks for git deps under the new `PION_CACHE_DIR`, orphaning the restored cache | Export an explicit `PION_GIT_CACHE_DIR` (`setup-pion` always does) |
| Deleting `ssa/` from the CAS before saving | `--target wasm32` units hit on `ssa/<key>.ssa`, so every wasm32 build goes cold | Trim only transient dirs (`pins/`, `ssa_tmp/`, `ws_stage/`, `inflight/`, `*.tmp.*`) |
