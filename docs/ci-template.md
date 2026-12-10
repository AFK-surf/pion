# Pion Ecosystem CI Standard Template

> **Cold-building `libpionrt.a` in downstream CI:** If a downstream repository cold-builds `libpionrt.a` directly from a pinned Pion checkout (without running `sh scripts/build-release.sh`), invoke `sh <pion>/scripts/build-runtime.sh --rt-lib <out>/libpionrt.a` (or `--out-dir <dir> --cli` when `libpionrt_cli.a` is also needed). Never hand-copy `pion_rt.c` compiler, `strip`, or `ar` flags across repositories.

Every repository that builds or tests with Pion follows a single-job, fast-feedback CI standard:

- **Hard cap**: `timeout-minutes: 3` on every job.
- **Target**: `<= 60 s` wall clock per job, measured from `JOB_START_EPOCH` in step 1 and checked on `if: always()` in the final step (`::warning title=CI duration > 60s::...`).
- **Cache warming**: every workflow with `pull_request` MUST also trigger on default-branch `push` (e.g. `push: branches: [main]`) so PRs read warm caches instead of cold-bootstrapping on every run.
- **No job splitting or matrix sharding**: **NEVER** split a slow job into multiple jobs or add `strategy.matrix.shard` / `chunk` / `split` / `part` / `batch` to duck under the 3-minute cap. Splitting jobs saturates runner concurrency and causes long queues. Optimize inside the existing single job instead.
- **Concurrency**: every workflow triggered by an active `pull_request`/`pull_request_target` or a branch `push` defines a top-level `concurrency:` with a non-empty `group:` and an explicit `cancel-in-progress:`. When `push` covers the default branch, `cancel-in-progress` must never cancel default-branch runs: use `${{ github.ref != 'refs/heads/main' }}` (or `false`).
- **macOS cache keys**: never put `ImageVersion` in a macOS cache key (hosted macOS pools rotate two images, so the key keeps missing); hash `clang --version` + `xcrun --show-sdk-version` instead. On any OS, `${{ env.ImageVersion }}` in a cache key is an empty string unless the workflow/job/step `env:` declares it.
- **`setup-pion` cache parity** (`[cache-parity]`, always on, repository-wide across workflow files): every `setup-pion` `mode: restore` needs some job that saves the same `prefix`/`slot` (a `mode: save` after a `mode: restore`; `slot` defaults to the job id, `prefix` to `pion`), otherwise the restore is dead. A restore-only job must also run on a runner whose key can match a saver: today that is the same static `runs-on` label set (a sequence compares as a set), because the current CAS key carries os/arch and the host C toolchain fingerprint (`cc_abi`), so `ubuntu-24.04` never hits what `ubuntu-latest` saved. This follows the upstream key derivation (`setup_pion_cache_compatible` in `scripts/check-ci-policy.sh`, relaxed in the same change that narrows the key), not a fixed org rule. Jobs whose `runs-on`, `slot`, `prefix` or `mode` are expressions are skipped.

Validate any repository's workflows locally or in CI with:

```sh
sh scripts/check-ci-policy.sh
sh scripts/check-ci-policy.sh --self-test
```

Non-Pion org repositories keep every org-wide hard rule but may relax the Pion profile with `--max-timeout 5 --no-require-timing`; `--forbid-pr-cache-save` additionally rejects `actions/cache` / `actions/cache/save` of heavy build caches (`pion-cas`, `.cache/pion`, `PION_CACHE_DIR`, `target`, `ms-playwright`, `mbc-store`), `setup-pion` steps with any `save-on-pr` other than `false`, and `msys2/setup-msys2` steps without `cache: false` (its default `cache: true` saves a `msys2-pkgs-*` package cache per PR ref) that are not guarded to the default branch in `pull_request` workflows.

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
```

### Org-wide `setup-pion` cache action

`AFK-surf/pion/.github/actions/setup-pion` (Python 3 stdlib only) restores and saves the Pion CAS and git dependency caches. Keys come from `pionc cache key --json` (toolchain identity, `cc --version` + macOS `xcrun --show-sdk-version`, never `ImageVersion`, and the `pion.lock` files); an older `pionc`, `pion-id:` or `cc: none` uses an equivalent built-in implementation. The CAS is saved at most once per lock state per UTC day (`<key>-<YYYY-MM-DD>`) and restored by the same-locks prefix first, then by the toolchain prefix; the git cache is keyed by the lock files alone. Packing delegates to `pionc cache pack-ci --json` the same way. `mode: restore` always exports both `PION_CACHE_DIR` and an explicit `PION_GIT_CACHE_DIR` (never derived from `PION_CACHE_DIR`), so a later `PION_CACHE_DIR` override cannot orphan the restored git cache. `mode: save` only saves on the default branch (unless `save-on-pr: true`), only when `JOB_START_EPOCH + job-timeout-s - now >= save-reserve-s` (without `JOB_START_EPOCH`, measured from the restore step), only on a non-exact hit, and never saves the git cache when it holds 0 bytes after packing (repositories without git dependencies); before saving it drops transient state (`pins/`, `ssa_tmp/`, `ws_stage/`, `priv_obj/`, `inflight/`, `.pion_ld.*`, `.pion_ws.*`, `*.tmp.*`, git `repos-v2/`/`repos/`/`trash/`; optional `drop-ssa`, `drop-testbin`, `drop-bin` and `max-mb` LRU) while keeping `ssa/` by default (wasm32 units hit on `ssa/<key>.ssa`). `drop-ssa` removes only the `.ssa` texts: the small `ssa/<key>.syms` sidecars stay, because `--profile` builds reuse a cached unit only with its sidecar (dropping them made every profiled unit recompile). `working-set: true` (off by default) keeps only the CAS rows the job used since the restore step (`pionc cache pack-ci --used-since <restore time>`), which stops a cache inherited through `restore-keys` from only ever growing; it is off by default because a run that skipped some steps (a failed or partial job) would drop the units of those steps, and the next run recompiles them. The built-in fallback cannot tell which rows were used and keeps the whole CAS (with a warning).

```yaml
      - name: Record job start
        run: echo "JOB_START_EPOCH=$(date +%s)" >> "$GITHUB_ENV"
      - uses: actions/checkout@v4
      # ... restore or build the pinned toolchain so `pionc` is on PATH ...
      - uses: AFK-surf/pion/.github/actions/setup-pion@main
        with:
          mode: restore
          pion-id: ${{ env.PION_REV }}   # optional: skip hashing pionc + libpionrt.a
          win-unzip-shim: ${{ runner.os == 'Windows' }}
      - run: pionc test --json
      - uses: AFK-surf/pion/.github/actions/setup-pion@main
        with:
          mode: save
          job-timeout-s: 180
          save-reserve-s: 35
          drop-testbin: true
```

---

## Standard Single-Job Workflow Template (Linux, macOS, Windows)

Copy and adapt this template for Pion repositories. Pin action SHAs and set `PION_REV` to the Pion commit/tag your repository builds against.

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
  PION_REV: "<pinned-pion-sha-or-tag>"

jobs:
  linux:
    name: Linux x86_64
    runs-on: ubuntu-latest
    timeout-minutes: 3
    steps:
      - name: Record job start
        run: echo "JOB_START_EPOCH=$(date +%s)" >> "$GITHUB_ENV"

      - uses: actions/checkout@v4

      # Split restore + save avoids `actions/cache` `!` exclusions and lets us
      # skip checking out and bootstrapping Pion completely on a cache hit.
      - name: Restore Pion toolchain
        id: pion-toolchain
        uses: actions/cache/restore@v4
        with:
          path: ~/.cache/pion-toolchain
          key: pion-toolchain-linux-x86_64-${{ env.PION_REV }}

      - name: Build Pion toolchain (cache miss only)
        if: steps.pion-toolchain.outputs.cache-hit != 'true'
        run: |
          set -eu
          git clone --depth 1 https://github.com/AFK-surf/pion.git /tmp/pion-src
          git -C /tmp/pion-src fetch --depth 1 origin "$PION_REV"
          git -C /tmp/pion-src checkout --detach "$PION_REV"
          (cd /tmp/pion-src && sh scripts/build-release.sh)
          mkdir -p "$HOME/.cache/pion-toolchain/bin" "$HOME/.cache/pion-toolchain/lib"
          cp /tmp/pion-src/out/pionc_release "$HOME/.cache/pion-toolchain/bin/pionc"
          cp /tmp/pion-src/out/qbe "$HOME/.cache/pion-toolchain/bin/qbe"
          cp /tmp/pion-src/out/libpionrt.a "$HOME/.cache/pion-toolchain/lib/libpionrt.a"
          rm -rf /tmp/pion-src

      - name: Save Pion toolchain
        if: steps.pion-toolchain.outputs.cache-hit != 'true'
        uses: actions/cache/save@v4
        with:
          path: ~/.cache/pion-toolchain
          key: pion-toolchain-linux-x86_64-${{ env.PION_REV }}

      # Scope restore-keys strictly to the same PION_REV so stale ABI/SSA objects are never mixed.
      - name: Cache Pion CAS
        uses: actions/cache@v4
        with:
          path: ~/.cache/pion/cas
          key: pion-cas-linux-x86_64-${{ env.PION_REV }}-${{ hashFiles('pion.toml', 'src/**/*.pion') }}
          restore-keys: |
            pion-cas-linux-x86_64-${{ env.PION_REV }}-

      - name: Format, check, and test (single-runner multicore)
        run: |
          set -euo pipefail
          export PATH="$HOME/.cache/pion-toolchain/bin:$PATH"
          export PION_QBE="$HOME/.cache/pion-toolchain/bin/qbe"
          export PION_RT_LIB="$HOME/.cache/pion-toolchain/lib/libpionrt.a"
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

      - name: Restore Pion toolchain
        id: pion-toolchain
        uses: actions/cache/restore@v4
        with:
          path: ~/.cache/pion-toolchain
          key: pion-toolchain-darwin-arm64-${{ env.PION_REV }}

      - name: Build Pion toolchain (cache miss only)
        if: steps.pion-toolchain.outputs.cache-hit != 'true'
        run: |
          set -eu
          git clone --depth 1 https://github.com/AFK-surf/pion.git /tmp/pion-src
          git -C /tmp/pion-src fetch --depth 1 origin "$PION_REV"
          git -C /tmp/pion-src checkout --detach "$PION_REV"
          (cd /tmp/pion-src && sh scripts/build-release.sh)
          mkdir -p "$HOME/.cache/pion-toolchain/bin" "$HOME/.cache/pion-toolchain/lib"
          cp /tmp/pion-src/out/pionc_release "$HOME/.cache/pion-toolchain/bin/pionc"
          cp /tmp/pion-src/out/qbe "$HOME/.cache/pion-toolchain/bin/qbe"
          cp /tmp/pion-src/out/libpionrt.a "$HOME/.cache/pion-toolchain/lib/libpionrt.a"
          rm -rf /tmp/pion-src

      - name: Save Pion toolchain
        if: steps.pion-toolchain.outputs.cache-hit != 'true'
        uses: actions/cache/save@v4
        with:
          path: ~/.cache/pion-toolchain
          key: pion-toolchain-darwin-arm64-${{ env.PION_REV }}

      - name: Cache Pion CAS
        uses: actions/cache@v4
        with:
          path: ~/.cache/pion/cas
          key: pion-cas-darwin-arm64-${{ env.PION_REV }}-${{ hashFiles('pion.toml', 'src/**/*.pion') }}
          restore-keys: |
            pion-cas-darwin-arm64-${{ env.PION_REV }}-

      - name: Check and test
        run: |
          set -euo pipefail
          export PATH="$HOME/.cache/pion-toolchain/bin:$PATH"
          export PION_QBE="$HOME/.cache/pion-toolchain/bin/qbe"
          export PION_RT_LIB="$HOME/.cache/pion-toolchain/lib/libpionrt.a"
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

      - name: Restore Pion toolchain
        id: pion-toolchain
        uses: actions/cache/restore@v4
        with:
          path: ~/.cache/pion-toolchain
          key: pion-toolchain-windows-x86_64-${{ env.PION_REV }}

      - uses: msys2/setup-msys2@v2
        with:
          msystem: UCRT64
          update: false
          cache: false # pacman downloads faster than a cache restores; true saves one per PR ref
          install: >-
            mingw-w64-ucrt-x86_64-gcc
            gzip
            diffutils

      - name: Build Pion toolchain (cache miss only)
        if: steps.pion-toolchain.outputs.cache-hit != 'true'
        run: |
          set -eu
          git clone --depth 1 https://github.com/AFK-surf/pion.git /tmp/pion-src
          git -C /tmp/pion-src fetch --depth 1 origin "$PION_REV"
          git -C /tmp/pion-src checkout --detach "$PION_REV"
          (cd /tmp/pion-src && sh scripts/build-release.sh)
          mkdir -p "$HOME/.cache/pion-toolchain/bin" "$HOME/.cache/pion-toolchain/lib"
          cp /tmp/pion-src/out/pionc_release.exe "$HOME/.cache/pion-toolchain/bin/pionc.exe"
          cp /tmp/pion-src/out/qbe.exe "$HOME/.cache/pion-toolchain/bin/qbe.exe"
          cp /tmp/pion-src/out/libpionrt.a "$HOME/.cache/pion-toolchain/lib/libpionrt.a"
          rm -rf /tmp/pion-src

      - name: Save Pion toolchain
        if: steps.pion-toolchain.outputs.cache-hit != 'true'
        uses: actions/cache/save@v4
        with:
          path: ~/.cache/pion-toolchain
          key: pion-toolchain-windows-x86_64-${{ env.PION_REV }}

      - name: Cache Pion CAS
        uses: actions/cache@v4
        with:
          path: ~/.cache/pion/cas
          key: pion-cas-windows-x86_64-${{ env.PION_REV }}-${{ hashFiles('pion.toml', 'src/**/*.pion') }}
          restore-keys: |
            pion-cas-windows-x86_64-${{ env.PION_REV }}-

      - name: Check and test
        run: |
          set -euo pipefail
          export PATH="$HOME/.cache/pion-toolchain/bin:$PATH"
          export PION_QBE="$HOME/.cache/pion-toolchain/bin/qbe.exe"
          export PION_RT_LIB="$HOME/.cache/pion-toolchain/lib/libpionrt.a"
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

## Release Exception: External Apple `notarytool` Wait

Only release jobs that wait on external Apple notarization (`xcrun notarytool submit --wait`) may relax the job-level timeout on tag/dispatch runs. Because `scripts/check-ci-policy.sh` enforces integer `timeout-minutes <= 3` on every job by default, explicitly opt in that audited job with `--allow-notarize-timeout <workflow>:<job>`. Even with the allowlist flag, every non-tag/dispatch-gated `run:` step (excluding the first/last timing steps) MUST explicitly set `timeout-minutes: 3`, and at least one `run:` step MUST be gated on tag/`workflow_dispatch`:

```yaml
  macos-release:
    runs-on: macos-15
    timeout-minutes: ${{ (github.event_name == 'workflow_dispatch' || startsWith(github.ref, 'refs/tags/')) && 15 || 3 }}
    steps:
      - name: Record job start
        run: echo "JOB_START_EPOCH=$(date +%s)" >> "$GITHUB_ENV"
      - name: Build and test
        timeout-minutes: 3
        run: sh scripts/build-release.sh
      - name: Notarize (tags only)
        if: startsWith(github.ref, 'refs/tags/')
        run: xcrun notarytool submit ... --wait
      - name: Check 60s duration target
        if: always()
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

- Cross-compiling with Zig (`pionc build --target amd64_sysv-musl`, `…-gnu.2.28`, `amd64_win`): cache the Zig distribution (or install it), never `$ZIG_GLOBAL_CACHE_DIR`. Zig's cache keys the libc / compiler-rt it builds on file inode numbers, so a restored copy always misses — even at the same path with identical modification times — and only costs restore / save time; budget 20–40 s for each job that links Zig-built libcs (musl, MinGW, compiler-rt).

---

## Common Anti-Patterns (Rejected by `scripts/check-ci-policy.sh` or CI Reviews)

| Anti-pattern | Why it breaks | Correct pattern |
|---|---|---|
| Splitting jobs or adding `strategy.matrix.shard` / `chunk` / `split` / `part` / `batch` | Saturates runner concurrency and causes long queues | Optimize inside the single job (CAS cache, split toolchain cache, multicore parallelism) |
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
