#!/bin/sh
# A package above the group threshold is made unit by unit: after each edit of
# a seeded series a warm cache gives the program, the objects and the record
# of an empty one, at every --jobs, and makes only the units the edit reaches.
# A body edit checks few of the files again (units.py), and says what a check of
# all of them says about the files that did not change (errors.py). After random
# edits of large packages it takes nothing from an earlier build that an empty
# cache would make otherwise (shadow.py, which also takes a number of edits).
# Units of later waves are made beside kept ones of the first (waves.py).
# PION_UNITS_SEED (default 20261225, baseline shadow 17) replays another series.
# PION_SHADOW_SEED overrides the extra dynamic shadow seed (default: derived from HEAD or shadow.py).
# Usage: sh tests/e2e/pkg_units_incremental/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(pwd)/$PIONC" ;;
esac
HERE="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
BASE_SHADOW_SEED="${PION_UNITS_SEED:-17}"
if [ -n "${PION_SHADOW_SEED:-}" ]; then
  SHADOW_SEED="$PION_SHADOW_SEED"
elif head_sha="$(git -C "$HERE/../../.." rev-parse HEAD 2>/dev/null)" && [ -n "$head_sha" ]; then
  SHADOW_SEED="$(python3 -SI -c 'import sys; n = int(sys.argv[1][:8], 16) % 2147483647 or 1; print(18 if n == int(sys.argv[2]) else n)' "$head_sha" "$BASE_SHADOW_SEED")"
else
  SHADOW_SEED="$(python3 -SI -c 'import hashlib, sys; n = int(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest()[:8], 16) % 2147483647 or 1; print(18 if n == int(sys.argv[2]) else n)' "$HERE/shadow.py" "$BASE_SHADOW_SEED")"
fi
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pkg_units.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

# Reuse pre-warmed ccver/ probes from the harness (or warm once standalone).
_pu_ccver_nonempty() {
  [ -n "${1:-}" ] && [ -d "$1" ] || return 1
  for _pu_cf in "$1"/*; do
    [ -f "$_pu_cf" ] && return 0
  done
  return 1
}
if [ -z "${TOOLCHAINS:-}" ] && ! _pu_ccver_nonempty "${PION_E2E_CCVER_SEED:-}"; then
  _pu_cs="$TMP_DIR/ccver_seed"
  mkdir -p "$_pu_cs/pkg/src" "$_pu_cs/cas"
  printf '[package]\nname = "ccseed"\nversion = "0.1.0"\n[link]\nc_sources = ["s.c"]\n' > "$_pu_cs/pkg/pion.toml"
  printf 'int ccseed_val(void) { return 1; }\n' > "$_pu_cs/pkg/s.c"
  printf 'extern "C" fn ccseed_val() -> Int = "ccseed_val"\npub fn main() -> Int { unsafe { ccseed_val() } }\n' > "$_pu_cs/pkg/src/main.pion"
  if PION_CACHE_DIR="$_pu_cs/cas" "$PIONC" build -o "$_pu_cs/bin" "$_pu_cs/pkg" >/dev/null 2>&1 && _pu_ccver_nonempty "$_pu_cs/cas/ccver"; then
    export PION_E2E_CCVER_SEED="$_pu_cs/cas/ccver"
  fi
  rm -rf "$_pu_cs/pkg" "$_pu_cs/bin"
fi

export PION_NO_PROVENANCE=1 PION_CAS_TRACE=1
mkdir "$TMP_DIR/units" "$TMP_DIR/errors" "$TMP_DIR/shadow" "$TMP_DIR/shadow_dyn" "$TMP_DIR/waves" "$TMP_DIR/decls" "$TMP_DIR/xpkg_asks"
# Coordinate outer script concurrency with usable cores (and PION_E2E_JOBS) so
# inner ThreadPoolExecutors and tested --jobs 1/2/4/8 builds do not thrash 4 cores.
python3 -SI - "$HERE" "$PIONC" "$TMP_DIR" "$BASE_SHADOW_SEED" "$SHADOW_SEED" <<'PY'
from concurrent.futures import ThreadPoolExecutor
import os, subprocess, sys

here, pionc, tmp, base_seed, dyn_seed = sys.argv[1:6]

def usable_cpus():
    try:
        n = len(os.sched_getaffinity(0))
    except AttributeError:
        n = os.cpu_count() or 1
    try:
        q, p = open("/sys/fs/cgroup/cpu.max").read().split()[:2]
        if q != "max":
            n = min(n, max(1, int(q) // int(p)))
    except (OSError, ValueError):
        pass
    return max(1, n)

raw_jobs = os.environ.get("PION_E2E_JOBS", "").strip()
cap = int(raw_jobs) if raw_jobs.isdigit() and int(raw_jobs) >= 1 else 4
budget = max(1, min(usable_cpus(), cap))
outer_override = os.environ.get("PION_PKG_UNITS_OUTER_JOBS", "").strip()
if outer_override.isdigit() and int(outer_override) >= 1:
    outer_jobs = int(outer_override)
else:
    outer_jobs = max(1, min(4, budget))
inner_workers = max(1, budget // outer_jobs)
env = dict(os.environ)
env.setdefault("PION_PKG_UNITS_WORKERS", str(inner_workers))

# LPT order so the heaviest suites start first.
tasks = [
    ("units", [sys.executable, "-SI", os.path.join(here, "units.py"), pionc, os.path.join(tmp, "units")], ""),
    ("shadow", [sys.executable, "-SI", os.path.join(here, "shadow.py"), pionc, os.path.join(tmp, "shadow"), "16", base_seed],
     f"FAIL (pkg_units_incremental): reproduce with PION_SHADOW_SEED={base_seed}\n"),
    ("shadow_dyn", [sys.executable, "-SI", os.path.join(here, "shadow.py"), pionc, os.path.join(tmp, "shadow_dyn"), "8", dyn_seed],
     f"FAIL (pkg_units_incremental): dynamic shadow failed; reproduce with PION_SHADOW_SEED={dyn_seed}\n"),
    ("errors", [sys.executable, "-SI", os.path.join(here, "errors.py"), pionc, os.path.join(tmp, "errors")], ""),
    ("xpkg_asks", [sys.executable, "-SI", os.path.join(here, "xpkg_asks.py"), pionc, os.path.join(tmp, "xpkg_asks")], ""),
    ("decls", [sys.executable, "-SI", os.path.join(here, "decls.py"), pionc, os.path.join(tmp, "decls")], ""),
    ("waves", [sys.executable, "-SI", os.path.join(here, "waves.py"), pionc, os.path.join(tmp, "waves")], ""),
]

def run_one(item):
    name, cmd, hint = item
    log_path = os.path.join(tmp, f"{name}.log")
    with open(log_path, "wb") as lf:
        rc = subprocess.run(cmd, env=env, stdout=lf, stderr=subprocess.STDOUT).returncode
    return name, rc, log_path, hint

with ThreadPoolExecutor(max_workers=outer_jobs) as pool:
    results = list(pool.map(run_one, tasks))

by_name = {r[0]: r for r in results}
for name in ("errors", "shadow", "shadow_dyn", "waves", "decls", "xpkg_asks"):
    _, rc, log_path, hint = by_name[name]
    if rc != 0:
        sys.stderr.write(open(log_path, "r", encoding="utf-8", errors="replace").read())
        if hint:
            sys.stderr.write(hint)
        sys.exit(1)
_, urc, ulog, _ = by_name["units"]
if urc != 0:
    sys.stderr.write(open(ulog, "r", encoding="utf-8", errors="replace").read())
    sys.exit(1)
sys.stdout.write(open(ulog, "r", encoding="utf-8", errors="replace").read())
for name in ("errors", "shadow", "shadow_dyn", "waves", "decls", "xpkg_asks"):
    sys.stdout.write(open(by_name[name][2], "r", encoding="utf-8", errors="replace").read())
PY
