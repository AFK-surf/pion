#!/bin/sh
# E2E: `pionc test --deps <root>...` tests a package shared by several
# command-line roots once (canonical dir + resolved test graph identity):
#   1. three sibling roots (no enclosing workspace) sharing a path diamond
#      host/mobile/web -> app -> core: Native + Wasm32, text + `--json`,
#      `--jobs 1` == `--jobs 4`, `--no-run`; each shared package is prepared
#      (testmeta probe) and run once, at the first CLI slot that reaches it;
#   2. a root that is also another root's path dependency (both CLI orders);
#   3. a `[workspace]` root mixed with an outside standalone root;
#   4. without `--deps`, `deps_skipped` counts each untested path dependency
#      once across roots and never one another root tests;
#   5. counter-example: two roots whose own `pion.lock` pin the shared path
#      package's git dependency to different revisions keep both runs;
#   6. cold cache, no `pion.lock`: the first root loads a git package from
#      `sparse/<rev>`, the second also needs the repo root so the same revision
#      moves to `checkouts/<rev>`; the shared path package is still tested once.
set -eu
unset LIBRARY_PATH PION_WASM_RT PION_DEP_CACHE_DIR PION_GIT_CACHE_DIR

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
export PION_CACHE_DIR="$TMP/cas"

echo "=== E2E: test_deps_multiroot_dedup ==="

mkpkg() { # mkpkg <dir> <name> <test-name> [dep...]
  d="$1"; nm="$2"; tn="$3"; shift 3
  mkdir -p "$d/src"
  {
    printf '[package]\nname = "%s"\nversion = "0.1.0"\n' "$nm"
    if [ "$#" -gt 0 ]; then
      printf '\n[dependencies]\n'
      for dep in "$@"; do printf '%s = { path = "../%s" }\n' "$dep" "$dep"; done
    fi
  } > "$d/pion.toml"
  printf 'pub fn %s_v() -> Int {\n  1\n}\n' "$nm" > "$d/src/lib.pion"
  {
    for dep in "$@"; do printf 'import "%s"\n' "$dep"; done
    printf '\n///|\ntest "%s" {\n' "$tn"
    printf '  debug_assert(%s_v() == 1, "%s")\n' "$nm" "$tn"
    for dep in "$@"; do printf '  debug_assert(%s::%s_v() == 1, "%s dep")\n' "$dep" "$dep" "$tn"; done
    printf '}\n'
  } > "$d/lib_test.pion"
}

R="$TMP/r"
mkpkg "$R/core" core core_t
mkpkg "$R/app" app app_t core
mkpkg "$R/host" host host_t app
mkpkg "$R/mobile" mobile mobile_t app
mkpkg "$R/web" web web_t app

# check_json <file> <expected packages, comma separated> [deps_skipped]
check_json() {
  python3 -S - "$@" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
want = sys.argv[2].split(",")
ds = int(sys.argv[3]) if len(sys.argv) > 3 else 0
assert d["ok"] is True, d
assert d["packages"] == want, (d["packages"], want)
pk = [t["pkg"] for t in d["tests"]]
assert pk == want, (pk, want)
assert d["total"] == len(want) and d["passed"] == len(want), d
assert d["deps_skipped"] == ds, (d["deps_skipped"], ds)
PYEOF
}

# --- 1. three sibling roots sharing app -> core -------------------------------
for tgt in native wasm32; do
  if [ "$tgt" = wasm32 ]; then
    command -v node >/dev/null 2>&1 || { echo "skip wasm32 (no node)"; continue; }
    TA="--target wasm32"
  else
    TA=""
  fi
  # shellcheck disable=SC2086
  PION_CAS_TRACE=1 "$PIONC" test $TA --deps --jobs 1 --json "$R/host" "$R/mobile" "$R/web" \
    > "$TMP/s_$tgt.j1.json" 2> "$TMP/s_$tgt.trace"
  check_json "$TMP/s_$tgt.j1.json" core,app,host,mobile,web
  # shellcheck disable=SC2086
  "$PIONC" test $TA --deps --jobs 4 --json "$R/host" "$R/mobile" "$R/web" > "$TMP/s_$tgt.j4.json"
  cmp "$TMP/s_$tgt.j1.json" "$TMP/s_$tgt.j4.json" || fail "$tgt: --jobs 1 != --jobs 4"
  if [ "$tgt" = native ]; then
    for p in core app host mobile web; do
      n="$(grep -c "testmeta=$p " "$TMP/s_$tgt.trace" || true)"
      [ "$n" = 1 ] || fail "$tgt: $p prepared $n time(s), want 1"
    done
  fi
  # shellcheck disable=SC2086
  "$PIONC" test $TA --deps --jobs 4 "$R/host" "$R/mobile" "$R/web" > "$TMP/s_$tgt.txt"
  # native: `test <pkg>::<name> ... ok`; wasm32: `ok   <pkg>::<name>`
  sed -n -e 's/^test \([a-z]*\)::.* ok$/\1/p' -e 's/^ok   \([a-z]*\)::.*/\1/p' "$TMP/s_$tgt.txt" | tr '\n' ' ' > "$TMP/s_$tgt.order"
  [ "$(cat "$TMP/s_$tgt.order")" = "core app host mobile web " ] ||
    { cat "$TMP/s_$tgt.txt"; fail "$tgt text order: $(cat "$TMP/s_$tgt.order")"; }
  grep -q '^test result: ok. 5 passed; 0 failed' "$TMP/s_$tgt.txt" || fail "$tgt text summary"
  # shellcheck disable=SC2086
  "$PIONC" test $TA --deps --no-run --json "$R/host" "$R/mobile" "$R/web" > "$TMP/s_$tgt.norun.json"
  python3 -S - "$TMP/s_$tgt.norun.json" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True and d["no_run"] is True, d
assert d["packages"] == ["core", "app", "host", "mobile", "web"], d["packages"]
assert [b["package"] for b in d["binaries"]] == d["packages"], d["binaries"]
PYEOF
  # shellcheck disable=SC2086
  "$PIONC" test $TA --deps --no-run "$R/host" "$R/mobile" "$R/web" > "$TMP/s_$tgt.norun.txt"
  grep -q 'test build: ok. 5 binary(ies), 5 test(s) (not run)' "$TMP/s_$tgt.norun.txt" ||
    { cat "$TMP/s_$tgt.norun.txt"; fail "$tgt --no-run text"; }
  echo "1. [$tgt] sibling roots: shared app/core tested once -> OK"
done
# --filter / --exclude still apply on top of the dedup.
"$PIONC" test --deps --json --filter _t --exclude mobile "$R/host" "$R/mobile" "$R/web" > "$TMP/s_fx.json"
check_json "$TMP/s_fx.json" core,app,host,web
"$PIONC" test --deps --json --release --isolate "$R/web" "$R/host" > "$TMP/s_rel.json"
check_json "$TMP/s_rel.json" core,app,web,host
echo "1b. --filter/--exclude/--release/--isolate -> OK"

# --- 2. a root that is also another root's dependency -------------------------
"$PIONC" test --deps --json "$R/app" "$R/host" > "$TMP/d1.json"
check_json "$TMP/d1.json" core,app,host
"$PIONC" test --deps --json "$R/host" "$R/app" > "$TMP/d2.json"
check_json "$TMP/d2.json" core,app,host
"$PIONC" test --deps --json "$R/host" "$R/core" "$R/host" > "$TMP/d3.json"
check_json "$TMP/d3.json" core,app,host
echo "2. root that is another root's dependency tested once (both orders) -> OK"

# --- 2b. --package across roots, --no-run -o single binary --------------------
# Before the dedup `-p app` selected `app` in every root and `-o` refused the
# resulting 3 binaries.
"$PIONC" test --no-run -p app -o "$TMP/app_test.bin" --json "$R/host" "$R/mobile" "$R/web" > "$TMP/p_o.json"
python3 -S - "$TMP/p_o.json" "$TMP/app_test.bin" <<'PYEOF'
import json, os, subprocess, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True and d["packages"] == ["app"], d
assert len(d["binaries"]) == 1 and d["binaries"][0]["binary"] == sys.argv[2], d
assert subprocess.run([sys.argv[2], "0"]).returncode == 0
PYEOF
echo "2b. -p across roots + --no-run -o -> OK"

# --- 2c. [dev-dependencies] of a shared package --------------------------------
D="$TMP/dv"
mkpkg "$D/kit" kit kit_t
mkpkg "$D/core" core core_t
printf '\n[dev-dependencies]\nkit = { path = "../kit" }\n' >> "$D/core/pion.toml"
printf 'import "kit"\n\n///|\ntest "core_kit" {\n  debug_assert(kit::kit_v() == core_v(), "kit")\n}\n' > "$D/core/kit_test.pion"
mkpkg "$D/host" host host_t core
mkpkg "$D/web" web web_t core
"$PIONC" test --deps --json "$D/host" "$D/core" "$D/web" > "$TMP/dv.json"
python3 -S - "$TMP/dv.json" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True, d
assert d["packages"].count("core") == 1, d["packages"]
assert [t["name"] for t in d["tests"]].count("core_kit") == 1, d["tests"]
PYEOF
echo "2c. shared package with [dev-dependencies] tested once -> OK"

# --- 2d. text mode: a failing root never drops a shared package ---------------
B="$TMP/b"
mkpkg "$B/core" core core_t
mkpkg "$B/bad" bad bad_t core
printf '\n///|\ntest "broken" {\n  let x : Int = "no"\n}\n' >> "$B/bad/lib_test.pion"
mkpkg "$B/host" host host_t core
set +e
"$PIONC" test --deps "$B/bad" "$B/host" > "$TMP/b.txt" 2>&1
RC=$?
set -e
[ "$RC" -ne 0 ] || fail "broken root exited 0"
grep -q 'core::core_t' "$TMP/b.txt" && grep -q 'host::host_t' "$TMP/b.txt" ||
  { cat "$TMP/b.txt"; fail "shared core / host not tested after a failing root"; }
[ "$(grep -c 'core::core_t' "$TMP/b.txt")" = 1 ] || { cat "$TMP/b.txt"; fail "core run more than once"; }
echo "2d. failing root keeps shared package tested once by the next root -> OK"

# --- 3. workspace root + outside standalone root ------------------------------
WS="$TMP/ws"
mkdir -p "$WS"
mkpkg "$WS/core" core core_t
mkpkg "$WS/app" app app_t core
mkpkg "$WS/host" host host_t app
mkpkg "$WS/mobile" mobile mobile_t app
printf '[workspace]\nmembers = ["host", "mobile"]\n' > "$WS/pion.toml"
mkpkg "$WS/web" web web_t app
"$PIONC" test --deps --json "$WS" "$WS/web" > "$TMP/w1.json"
check_json "$TMP/w1.json" core,app,host,mobile,web
"$PIONC" test --deps --json "$WS/web" "$WS" > "$TMP/w2.json"
check_json "$TMP/w2.json" core,app,web,host,mobile
echo "3. workspace + outside root share app/core once -> OK"

# --- 4. deps_skipped without --deps --------------------------------------------
"$PIONC" test --json "$R/host" "$R/mobile" "$R/web" > "$TMP/k1.json"
check_json "$TMP/k1.json" host,mobile,web 2
"$PIONC" test "$R/host" "$R/mobile" "$R/web" > "$TMP/k1.txt"
grep -q 'note: skipped 2 local path dependency package(s); pass --deps to also test them' "$TMP/k1.txt" ||
  { cat "$TMP/k1.txt"; fail "deps_skipped text"; }
"$PIONC" test --json "$R/app" "$R/host" > "$TMP/k2.json"
check_json "$TMP/k2.json" app,host 1
echo "4. deps_skipped counted once per canonical dir, tested roots excluded -> OK"

# --- 5. counter-example: per-root lockfiles pin different git revisions ------
G="git -c user.name=t -c user.email=t@example.com -c init.defaultBranch=main -c commit.gpgsign=false"
L="$TMP/l"
mkdir -p "$L/util_src/src"
printf '[package]\nname = "util"\nversion = "1.0.0"\n' > "$L/util_src/pion.toml"
printf 'pub fn util_v() -> Int {\n  1\n}\n' > "$L/util_src/src/lib.pion"
(cd "$L/util_src" && $G init -q && $G add -A && $G commit -q -m v1)
git clone -q --bare "$L/util_src" "$L/util.git"
mkdir -p "$L/mid/src"
printf '[package]\nname = "mid"\nversion = "0.1.0"\n\n[dependencies]\nutil = { git = "file://%s/util.git", branch = "main" }\n' "$L" > "$L/mid/pion.toml"
printf 'import "util"\n\npub fn mid_v() -> Int {\n  util::util_v()\n}\n' > "$L/mid/src/lib.pion"
printf '\n///|\ntest "mid_t" {\n  debug_assert(mid_v() >= 1, "mid")\n}\n' > "$L/mid/lib_test.pion"
mkpkg "$L/ra" ra ra_t mid
mkpkg "$L/rb" rb rb_t mid
for r in ra rb; do
  printf 'import "mid"\n\n///|\ntest "%s_t" {\n  debug_assert(mid::mid_v() >= 1, "%s")\n}\n' "$r" "$r" > "$L/$r/lib_test.pion"
done
"$PIONC" test --json "$L/ra" > "$TMP/l_a.json"
printf 'pub fn util_v() -> Int {\n  2\n}\n' > "$L/util_src/src/lib.pion"
(cd "$L/util_src" && $G commit -q -am v2 && $G push -q "$L/util.git" main)
"$PIONC" test --json "$L/rb" > "$TMP/l_b.json"
RA="$(sed -n 's/^rev = "\(.*\)"/\1/p' "$L/ra/pion.lock")"
RB="$(sed -n 's/^rev = "\(.*\)"/\1/p' "$L/rb/pion.lock")"
[ -n "$RA" ] && [ -n "$RB" ] && [ "$RA" != "$RB" ] || fail "lockfiles do not pin different revs: '$RA' vs '$RB'"
"$PIONC" test --deps --json "$L/ra" "$L/rb" > "$TMP/l_ab.json"
check_json "$TMP/l_ab.json" mid,ra,mid,rb
[ "$(sed -n 's/^rev = "\(.*\)"/\1/p' "$L/ra/pion.lock")" = "$RA" ] || fail "ra lock rewritten"
if command -v node >/dev/null 2>&1; then
  "$PIONC" test --deps --json --target wasm32 "$L/ra" "$L/rb" > "$TMP/l_abw.json"
  check_json "$TMP/l_abw.json" mid,ra,mid,rb
fi
# Same lock pin on both roots folds again.
cp "$L/ra/pion.lock" "$L/rb/pion.lock"
"$PIONC" test --deps --json "$L/ra" "$L/rb" > "$TMP/l_same.json"
check_json "$TMP/l_same.json" mid,ra,rb
echo "5. different lock pins keep both runs; equal pins fold -> OK"

# --- 6. cold cache: one git revision seen from sparse/<rev> and checkouts/<rev>
# `host` reaches `mono/sub` only (sparse checkout); `web` also depends on the
# repo root package, which needs the full checkout, so from then on the same
# revision of `msub` loads from `checkouts/<rev>/sub`. The test identity must
# follow the git source, not the cache dir it happened to load from.
C="$TMP/c"
mkdir -p "$C/mono_src/src" "$C/mono_src/sub/src"
printf '[package]\nname = "mroot"\nversion = "1.0.0"\n' > "$C/mono_src/pion.toml"
printf 'pub fn mroot_v() -> Int {\n  1\n}\n' > "$C/mono_src/src/lib.pion"
printf '[package]\nname = "msub"\nversion = "1.0.0"\n' > "$C/mono_src/sub/pion.toml"
printf 'pub fn msub_v() -> Int {\n  1\n}\n' > "$C/mono_src/sub/src/lib.pion"
(cd "$C/mono_src" && $G init -q && $G add -A && $G commit -q -m v1)
git clone -q --bare "$C/mono_src" "$C/mono.git"
mkdir -p "$C/app/src"
printf '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\nmsub = { git = "file://%s/mono.git", branch = "main", subdir = "sub" }\n' "$C" > "$C/app/pion.toml"
printf 'import "msub"\n\npub fn app_v() -> Int {\n  msub::msub_v()\n}\n' > "$C/app/src/lib.pion"
printf '\n///|\ntest "app_t" {\n  debug_assert(app_v() == 1, "app")\n}\n' > "$C/app/lib_test.pion"
mkpkg "$C/host" host host_t app
mkpkg "$C/web" web web_t app
# `mroot` listed first: `web` materializes `checkouts/<rev>` before it reaches `msub`.
printf '[package]\nname = "web"\nversion = "0.1.0"\n\n[dependencies]\nmroot = { git = "file://%s/mono.git", branch = "main" }\napp = { path = "../app" }\n' "$C" > "$C/web/pion.toml"
printf 'import "mroot"\n\n///|\ntest "web_mroot" {\n  debug_assert(mroot::mroot_v() == 1, "mroot")\n}\n' > "$C/web/mroot_test.pion"
CAS6="$TMP/cas6"
for tgt in native wasm32; do
  if [ "$tgt" = wasm32 ]; then
    command -v node >/dev/null 2>&1 || { echo "skip wasm32 (no node)"; continue; }
    TA="--target wasm32"
  else
    TA=""
  fi
  rm -rf "$CAS6" "$C"/*/pion.lock
  # shellcheck disable=SC2086
  PION_CACHE_DIR="$CAS6" "$PIONC" test $TA --deps --json "$C/host" "$C/web" > "$TMP/c_$tgt.json"
  for kind in sparse checkouts; do
    ls -d "$CAS6"/git/$kind/*/ >/dev/null 2>&1 || fail "$tgt: no git $kind checkout (scenario not reached)"
  done
  python3 -S - "$TMP/c_$tgt.json" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True, d
assert d["packages"] == ["app", "host", "web"], d["packages"]
names = [t["name"] for t in d["tests"]]
assert names.count("app_t") == 1 and names.count("web_mroot") == 1, names
PYEOF
  # Warm cache (checkouts/<rev> already there) gives the same result.
  rm -f "$C"/*/pion.lock
  # shellcheck disable=SC2086
  PION_CACHE_DIR="$CAS6" "$PIONC" test $TA --deps --json "$C/host" "$C/web" > "$TMP/c_${tgt}_warm.json"
  cmp "$TMP/c_$tgt.json" "$TMP/c_${tgt}_warm.json" || fail "$tgt: cold != warm"
  echo "6. [$tgt] cold cache sparse/<rev> -> checkouts/<rev>: shared app tested once -> OK"
done

echo "[PASS] test_deps_multiroot_dedup e2e"
