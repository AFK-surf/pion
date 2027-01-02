#!/usr/bin/env sh
# Wave I1 E2E gate:
#   (a) Single-package `pionc test` defaults to testing only the package itself,
#       reporting `deps_skipped > 0` in `--json` and a clear note in human output.
#   (b) Explicit `--deps` recursively tests local path dependencies (`deps_skipped == 0`);
#       `--no-deps` / `--only-pkg` remain compatibility aliases; mutual exclusion guards work.
#   (c) `[workspace]` root defaults to testing all workspace members.
#   (d) `--filter` filters tests across packages.
#   (e) `--jobs 1` vs `--jobs 4` produce byte-for-byte identical `--json` output.
#   (f) Multi-package parallel C stub compilation:
#       - two packages with colliding `csrc/stub.c` names compile & link deterministically;
#       - an intentionally broken C stub propagates a non-zero exit code + error (never swallowed).
#   (g) `pionc --version` and `pionc --version --json` expose `version`, `target`, and `abi_rev`.
set -eu
# This suite counts links, test-binary runs, batches and CAS files: run every
# test (the `testres/` cache would serve unchanged pure passes without them).
export PION_NO_TEST_CACHE=1
. "$(dirname -- "$0")/../lib.sh"

PIONC="${1:?usage: run_e2e.sh <pionc-bin>}"
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
TMP_DIR="$(mktemp -d)"
FIX_DIR="$TMP_DIR"
CR="$(printf '\r')"
trap 'rm -rf "$FIX_DIR"' EXIT

SHARD_IDX=0
SHARD_CNT=1
if [ -n "${PION_SHARD:-}" ]; then
  case "$PION_SHARD" in
    */*)
      SHARD_IDX="${PION_SHARD%%/*}"
      SHARD_CNT="${PION_SHARD#*/}"
      ;;
    *)
      echo "FAIL: p91 invalid PION_SHARD=$PION_SHARD (expected i/N)" >&2
      exit 2
      ;;
  esac
  case "$SHARD_IDX" in ""|*[!0-9]*|0?*) echo "FAIL: p91 invalid PION_SHARD=$PION_SHARD" >&2; exit 2 ;; esac
  case "$SHARD_CNT" in ""|*[!0-9]*|0*) echo "FAIL: p91 invalid PION_SHARD=$PION_SHARD" >&2; exit 2 ;; esac
  if [ "${#SHARD_IDX}" -gt 9 ] || [ "${#SHARD_CNT}" -gt 9 ]; then
    echo "FAIL: p91 out-of-range PION_SHARD=$PION_SHARD (exceeds 9 digits)" >&2
    exit 2
  fi
  if [ "$SHARD_CNT" -lt 1 ] || [ "$SHARD_IDX" -ge "$SHARD_CNT" ]; then
    echo "FAIL: p91 out-of-range PION_SHARD=$PION_SHARD (need 0 <= i < N, N >= 1)" >&2
    exit 2
  fi
fi
shard_has() {
  [ "$SHARD_CNT" -le 1 ] || [ $(( $1 % SHARD_CNT )) -eq "$SHARD_IDX" ]
}

echo "=== P91 E2E: pionc test single-pkg default / deps_skipped / parallel build / --version abi_rev (shard ${SHARD_IDX}/${SHARD_CNT}) ==="

if shard_has 0; then
p91_s0_a() {
  TMP_DIR="$TMP_DIR/s0a"
  mkdir -p "$TMP_DIR"
# ----------------------------------------------------------------------------
# (g) pionc --version and pionc --version --json expose version, target, abi_rev
# ----------------------------------------------------------------------------
VER_TEXT="$("$PIONC" --version)"
VER_JSON="$("$PIONC" --version --json)"
echo "(g) --version -> $VER_TEXT"
echo "(g) --version --json -> $VER_JSON"

python3 -S - "$VER_TEXT" "$VER_JSON" <<'PYEOF'
import json, sys
ver_text, ver_json = sys.argv[1], sys.argv[2]
d = json.loads(ver_json)
assert d.get("version") == "0.4.11", f"bad version: {d}"
assert isinstance(d.get("target"), str) and len(d["target"]) > 0, f"bad target: {d}"
abi = d.get("abi_rev")
assert isinstance(abi, str) and abi.startswith("pionc-v"), f"bad abi_rev: {d}"
assert abi in ver_text, f"abi_rev {abi!r} missing from text: {ver_text!r}"
assert d["target"] in ver_text, f"target missing from text: {ver_text!r}"
PYEOF
echo "(g) --version / --version --json -> OK"

# ----------------------------------------------------------------------------
# (a) & (b) Single-package default + deps_skipped (JSON + human) + --deps + aliases
# ----------------------------------------------------------------------------
mkdir -p "$TMP_DIR/sp/dep_a/src" "$TMP_DIR/sp/dep_b/src" "$TMP_DIR/sp/app/src"

wf > "$TMP_DIR/sp/dep_a/pion.toml" <<'EOF'
[package]
name = "dep_a"
version = "0.1.0"
EOF
wf > "$TMP_DIR/sp/dep_a/src/lib.pion" <<'EOF'
pub fn val_a() -> Int { 10 }
EOF
wf > "$TMP_DIR/sp/dep_a/src/dep_a_test.pion" <<'EOF'
test "dep_a_ok" {
  debug_assert(val_a() == 10, "dep_a_ok")
}
EOF

wf > "$TMP_DIR/sp/dep_b/pion.toml" <<'EOF'
[package]
name = "dep_b"
version = "0.1.0"
EOF
wf > "$TMP_DIR/sp/dep_b/src/lib.pion" <<'EOF'
pub fn val_b() -> Int { 32 }
EOF
wf > "$TMP_DIR/sp/dep_b/src/dep_b_test.pion" <<'EOF'
test "dep_b_fail" {
  debug_assert(1 == 2, "dep_b_fail")
}
EOF

wf > "$TMP_DIR/sp/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
dep_a = { path = "../dep_a" }
dep_b = { path = "../dep_b" }
EOF
wf > "$TMP_DIR/sp/app/src/lib.pion" <<'EOF'
import "dep_a"
import "dep_b"

pub fn total_val() -> Int { dep_a::val_a() + dep_b::val_b() }
EOF
wf > "$TMP_DIR/sp/app/src/app_test.pion" <<'EOF'
test "app_sum" {
  debug_assert(total_val() == 42, "app_sum")
}
EOF

# (a1) Default JSON: only runs app_sum, succeeds, deps_skipped == 2
SP_JSON="$("$PIONC" test --json "$TMP_DIR/sp/app")"
echo "(a) single-pkg default JSON -> $SP_JSON"
python3 -S - "$SP_JSON" <<'PYEOF'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True, d
assert d["total"] == 1 and d["passed"] == 1 and d["failed"] == 0, d
assert d["deps_skipped"] == 2, f"expected deps_skipped=2, got {d}"
assert d["packages"] == ["app"], d
assert d["tests"] == [{"pkg": "app", "name": "app_sum", "ok": True}], d
PYEOF

# (a2) Default human output: prints explicit note about skipped deps
SP_HUMAN="$("$PIONC" test "$TMP_DIR/sp/app")"
echo "(a) single-pkg default human -> $SP_HUMAN"
printf '%s\n' "$SP_HUMAN" | grep -q "note: skipped 2 local path dependency package(s); pass --deps to also test them"

# (b1) Explicit --deps: runs dep_a, dep_b (fails!), and app; deps_skipped == 0
if "$PIONC" test --deps --json "$TMP_DIR/sp/app" > "$TMP_DIR/sp/deps.json" 2>"$TMP_DIR/sp/deps.err"; then
  echo "FAIL: --deps should have run dep_b_fail and exited non-zero" >&2
  exit 1
fi
SP_DEPS_JSON="$(cat "$TMP_DIR/sp/deps.json")"
echo "(b) --deps JSON -> $SP_DEPS_JSON"
python3 -S - "$SP_DEPS_JSON" <<'PYEOF'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is False, d
assert d["total"] == 3 and d["passed"] == 2 and d["failed"] == 1, d
assert d["deps_skipped"] == 0, f"expected deps_skipped=0, got {d}"
names = {(t["pkg"], t["name"]): t["ok"] for t in d["tests"]}
assert names == {("dep_a", "dep_a_ok"): True, ("dep_b", "dep_b_fail"): False, ("app", "app_sum"): True}, names
PYEOF

# (b2) --no-deps and --only-pkg compatibility aliases
SP_ND="$("$PIONC" test --no-deps --json "$TMP_DIR/sp/app")"
[ "$SP_ND" = "$SP_JSON" ]
SP_OP="$("$PIONC" test --only-pkg --json "$TMP_DIR/sp/app")"
[ "$SP_OP" = "$SP_JSON" ]

# (b3) Mutual exclusion guards
if "$PIONC" test --deps --no-deps --json "$TMP_DIR/sp/app" > "$TMP_DIR/sp/m1.out" 2>&1; then
  echo "FAIL: --deps --no-deps should fail" >&2
  exit 1
fi
grep -q "mutually exclusive" "$TMP_DIR/sp/m1.out"
if "$PIONC" test --deps -p app --json "$TMP_DIR/sp/app" > "$TMP_DIR/sp/m2.out" 2>&1; then
  echo "FAIL: --deps -p should fail" >&2
  exit 1
fi
grep -q "mutually exclusive" "$TMP_DIR/sp/m2.out"
for flag in --only-pkg --no-deps; do
  rc=0
  out=$("$PIONC" test -p app "$flag" --json "$TMP_DIR/sp/app" 2>&1) || rc=$?
  [ "$rc" = 1 ] && printf '%s\n' "$out" | grep -Fq -- "--no-deps and --package are mutually exclusive (hint: use '-p <pkg>' alone to test one workspace package, or run 'pionc test --only-pkg <dir>' without '-p')" || {
    echo "FAIL: test -p app $flag: rc=$rc $out" >&2
    exit 1
  }
done
echo "(a)-(b) single-pkg default, deps_skipped, --deps & aliases -> OK"

# ----------------------------------------------------------------------------
# (c), (d), (e) [workspace] root default + --filter + --jobs 1 vs --jobs 4 byte-identical JSON
# ----------------------------------------------------------------------------
WS="$TMP_DIR/ws"
mkdir -p "$WS/pkgs/alpha/src" "$WS/pkgs/beta/src" "$WS/pkgs/gamma/src" "$WS/pkgs/delta/src"

wf > "$WS/pion.toml" <<'EOF'
[workspace]
members = ["pkgs/*"]
EOF

wf > "$WS/pkgs/alpha/pion.toml" <<'EOF'
[package]
name = "alpha"
version = "0.1.0"
EOF
wf > "$WS/pkgs/alpha/src/lib.pion" <<'EOF'
pub fn a_num() -> Int { 11 }
EOF
wf > "$WS/pkgs/alpha/src/alpha_test.pion" <<'EOF'
test "alpha_basic" {
  debug_assert(a_num() == 11, "alpha_basic")
}
test "alpha_shared_tag" {
  debug_assert(a_num() + 1 == 12, "alpha_shared_tag")
}
EOF

wf > "$WS/pkgs/beta/pion.toml" <<'EOF'
[package]
name = "beta"
version = "0.1.0"

[dependencies]
alpha = { path = "../alpha" }
EOF
wf > "$WS/pkgs/beta/src/lib.pion" <<'EOF'
import "alpha"
pub fn b_num() -> Int { alpha::a_num() * 2 }
EOF
wf > "$WS/pkgs/beta/src/beta_test.pion" <<'EOF'
test "beta_basic" {
  debug_assert(b_num() == 22, "beta_basic")
}
test "beta_shared_tag" {
  debug_assert(b_num() + 2 == 24, "beta_shared_tag")
}
EOF

wf > "$WS/pkgs/gamma/pion.toml" <<'EOF'
[package]
name = "gamma"
version = "0.1.0"

[dependencies]
alpha = { path = "../alpha" }
EOF
wf > "$WS/pkgs/gamma/src/lib.pion" <<'EOF'
import "alpha"
pub fn g_num() -> Int { alpha::a_num() * 3 }
EOF
wf > "$WS/pkgs/gamma/src/gamma_test.pion" <<'EOF'
test "gamma_basic" {
  debug_assert(g_num() == 33, "gamma_basic")
}
EOF

wf > "$WS/pkgs/delta/pion.toml" <<'EOF'
[package]
name = "delta"
version = "0.1.0"

[dependencies]
beta = { path = "../beta" }
gamma = { path = "../gamma" }
EOF
wf > "$WS/pkgs/delta/src/lib.pion" <<'EOF'
import "beta"
import "gamma"
pub fn d_num() -> Int { beta::b_num() + gamma::g_num() }
EOF
wf > "$WS/pkgs/delta/src/delta_test.pion" <<'EOF'
test "delta_shared_tag" {
  debug_assert(d_num() == 55, "delta_shared_tag")
}
EOF

# (c) Workspace root default runs all 4 members (6 tests), deps_skipped == 0
CAS_J1="$TMP_DIR/cas_j1"
CAS_J4="$TMP_DIR/cas_j4"
mkdir -p "$CAS_J1" "$CAS_J4"
e2e_seed_ccver "$CAS_J1"
e2e_seed_ccver "$CAS_J4"
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_J1" "$PIONC" test --jobs 1 --json "$WS" > "$TMP_DIR/ws_j1.json" 2>"$TMP_DIR/ws_j1.trace"
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_J4" "$PIONC" test --jobs 4 --json "$WS" > "$TMP_DIR/ws_j4.json" 2>"$TMP_DIR/ws_j4.trace"
echo "(c)/(e) workspace --jobs 1 -> $(cat "$TMP_DIR/ws_j1.json")"

# (e) Byte-for-byte identical JSON AND identical testobj CAS keys between --jobs 1 and --jobs 4
if ! cmp -s "$TMP_DIR/ws_j1.json" "$TMP_DIR/ws_j4.json"; then
  echo "FAIL: --jobs 1 and --jobs 4 JSON outputs differ!" >&2
  diff -u "$TMP_DIR/ws_j1.json" "$TMP_DIR/ws_j4.json" >&2 || true
  exit 1
fi

python3 -S - "$TMP_DIR/ws_j1.json" "$TMP_DIR/ws_j1.trace" "$TMP_DIR/ws_j4.trace" "$CAS_J1/testbin" "$CAS_J4/testbin" <<'PYEOF'
import json, os, re, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True, d
assert d["total"] == 6 and d["passed"] == 6 and d["failed"] == 0, d
assert d["deps_skipped"] == 0, d
assert len(d["packages"]) == 4, d

def parse_okeys(path):
    res = {}
    for line in open(path):
        m = re.search(r"\[cas\] test=(\S+) MISS bin=\S+ okey=(\S+)", line)
        if m:
            res[m.group(1)] = m.group(2)
    return res

ok1 = parse_okeys(sys.argv[2])
ok4 = parse_okeys(sys.argv[3])
assert len(ok1) == 4, f"expected 4 testobj keys in j1 trace, got {ok1}"
assert ok1 == ok4, f"testobj keys differ between --jobs 1 ({ok1}) and --jobs 4 ({ok4})"
o1 = sorted(f for f in os.listdir(sys.argv[4]) if f.endswith(".o"))
o4 = sorted(f for f in os.listdir(sys.argv[5]) if f.endswith(".o"))
assert len(o1) == 4 and o1 == o4, f"testbin/*.o mismatch: j1={o1} j4={o4}"
for f in o1:
    b1 = open(os.path.join(sys.argv[4], f), "rb").read()
    b4 = open(os.path.join(sys.argv[5], f), "rb").read()
    assert len(b1) > 0 and b1 == b4, f"testbin/{f} byte content differs between --jobs 1 and --jobs 4"
PYEOF

# (d) --filter across workspace members
FLT_JSON="$(PION_CACHE_DIR="$CAS_J4" "$PIONC" test --jobs 4 --filter shared_tag --json "$WS")"
echo "(d) --filter shared_tag -> $FLT_JSON"
python3 -S - "$FLT_JSON" <<'PYEOF'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True, d
assert d["total"] == 3 and d["passed"] == 3 and d["failed"] == 0, d
names = [t["name"] for t in d["tests"]]
assert all("shared_tag" in n for n in names), names
PYEOF
# A miss must be visible even when no package produces a test job. Exercise
# cold workers and hot metadata, then switch filters without rebuilding.
python3 -S - "$PIONC" "$TMP_DIR" <<'PYEOF'
import json, os, subprocess, sys
from pathlib import Path

pionc, tmp = sys.argv[1], Path(sys.argv[2])
ws = tmp / "ws"
full = json.loads((tmp / "ws_j4.json").read_text())
bare = tmp / "bare"
bare.mkdir()
src = bare / "names.pion"
src.write_text("".join(f'test "{name}" {{ debug_assert(true, "ok") }}\n'
                       for name in ("bar", "foo bar", "foo", "a|b")))

def run(path, *args, rc=0, cas="cas_j4"):
    env = dict(os.environ, PION_CACHE_DIR=str(tmp / cas), PION_CAS_TRACE="1")
    p = subprocess.run([pionc, "test", "--jobs", "4", *args, str(path)],
                       env=env, capture_output=True, text=True)
    assert p.returncode == rc, (path, args, p.returncode, p.stdout, p.stderr)
    if "--json" in args:
        assert len(p.stdout.splitlines()) == 1, p.stdout
        return json.loads(p.stdout), p.stderr
    return p.stdout, p.stderr

for path, count, pkgs in [(ws, 6, full["packages"]), (src, 4, ["names"]), (bare, 4, ["bare"])]:
    miss = ["--filter", "foo|bar"]
    out, err = run(path, *miss, rc=1, cas="cas_cold_miss")
    report, _ = run(path, "--json", *miss, rc=1)
    assert report["ok"] is False and "error: " + report["error"] in err, (err, report)
    for part in [f"0 of {count} tests in " + ", ".join(pkgs), '--filter "foo|bar"',
                 "literal substring, not a regex; repeat --filter",
                 "pass --allow-empty"]:
        assert part in report["error"], (part, report)
    assert "test result: ok" not in out, out
    allowed = ["--filter", "__no_such__", "--allow-empty"]
    out, _ = run(path, *allowed)
    assert f"0 passed; 0 failed; {count} filtered out" in out, out
    report, _ = run(path, "--json", *allowed)
    assert report["ok"] and report["passed"] == report["failed"] == 0, report
    assert report["filtered_out"] == count and report["tests"] == [], report

terms = ["absent", 'a|"b\nc']
report, _ = run(ws, "--json", "--filter", terms[0], "--filter=" + terms[1], rc=1)
assert all("--filter " + json.dumps(t) in report["error"] for t in terms), report
assert "literal substring" in report["error"], report
report, trace = run(ws, "--json", "--filter", "shared_tag", "--filter=alpha", "--allow-empty")
expected = [t for t in full["tests"] if "shared_tag" in t["name"] or "alpha" in t["name"]]
assert report["ok"] and report["tests"] == expected and report["filtered_out"] == 2, report
assert "[test] bins built=0" in trace and "MISS" not in trace, trace
for pkg in full["packages"]:
    assert f"testmeta={pkg} HIT" in trace, trace
report, _ = run(ws, "--json", "--filter", "")
assert report == full, report
report, _ = run(ws, "--json", "--no-run", "--filter=absent")
assert report["ok"] and report["no_run"] and report["binaries"] == [], report
report, _ = run(ws, "--json", "--affected-from", str(tmp / "missing.json"), "--filter=absent")
assert report["ok"] and report["total"] == 0 and report["filtered_out"] == 6, report
report, _ = run(ws, "--json", "--write-reach", str(tmp / "out.json"), "--filter=", rc=1)
assert "--write-reach" in report["error"] and "--filter" in report["error"], report

report, _ = run(src, "--json", "--filter", "foo", "--filter=bar")
assert report["passed"] == 3 and report["filtered_out"] == 1, report
assert [t["name"] for t in report["tests"]] == ["bar", "foo bar", "foo"], report
out, _ = run(bare, "--filter", "a|b")
assert "a|b" in out and "1 passed; 0 failed; 3 filtered out" in out, out
report, _ = run(src, "--json", "--filter=absent", "--filter", "")
assert report["passed"] == 4 and report["filtered_out"] == 0, report
src.write_text('test "bad" { let _ = missing_filter_symbol() }\n')
_, err = run(src, "--filter=absent", rc=1)
assert "missing_filter_symbol" in err and "matched --filter" not in err, err
PYEOF
echo "(d) literal filter union, zero-match diagnostics, empty shards and hot CAS -> OK"
# A zero-match --filter that names a test file (not a test) says so, lists the
# matching file names (at most 5) and points at `--no-run --json`.
python3 -S - "$PIONC" "$TMP_DIR" <<'PYEOF'
import json, os, subprocess, sys
from pathlib import Path

pionc, tmp = sys.argv[1], Path(sys.argv[2])
root = tmp / "fname_hint"
HINT = "--filter matches test names, not file names"

def write(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)

def pkg(dir, name, files):
    write(dir / "pion.toml", f'[package]\nname = "{name}"\nversion = "0.1.0"\n')
    write(dir / "src" / "lib.pion", "pub fn one() -> Int { 1 }\n")
    for fname, body in files.items():
        write(dir / "src" / fname, body)

def bare(dir, files):
    write(dir / "lib.pion", "pub fn one() -> Int { 1 }\n")
    for fname, body in files.items():
        write(dir / fname, body)

def ws(dir, name, files):
    write(dir / "pion.toml", '[workspace]\nmembers = ["pkgs/*"]\n')
    pkg(dir / "pkgs" / name, name, files)

def t(name):
    return f'test "{name}" {{ debug_assert(one() == 1, "{name}") }}\n'

reader = {"row_reader_test.pion": t("reads_one_row"), "other_test.pion": t("other_ok")}
ws(root / "ws", "rows", reader)
bare(root / "bare", reader)
empty = {"row_reader_test.pion": "fn helper() -> Int { one() }\n"}
ws(root / "ws_empty", "rowless", empty)
bare(root / "bare_empty", empty)
many = {f"rr_{i}_test.pion": t(f"case_{i}") for i in range(1, 8)}
bare(root / "many", many)

def run(path, *args):
    env = dict(os.environ, PION_CACHE_DIR=str(tmp / "cas_fname_hint"))
    text = subprocess.run([pionc, "test", *args, str(path)], env=env, capture_output=True, text=True)
    js = subprocess.run([pionc, "test", "--json", *args, str(path)], env=env, capture_output=True, text=True)
    assert text.returncode == 1 and js.returncode == 1, (path, args, text, js)
    report = json.loads(js.stdout)
    assert report["ok"] is False and "error: " + report["error"] in text.stderr, (text.stderr, report)
    return report["error"]

for path in [root / "ws", root / "bare"]:
    err = run(path, "--filter", "row_reader")
    for part in ["0 of 2 tests in ", HINT, "matching file(s): row_reader_test.pion;",
                 "use --no-run --json to list test names", "pass --allow-empty"]:
        assert part in err, (path, part, err)
    assert "other_test.pion" not in err, err
    # Neither a test name nor a file name: the plain error.
    err = run(path, "--filter", "absent_xyz")
    assert "matched --filter" in err and "not file names" not in err, err
    # `|` is literal: only the regex reminder, no file hint.
    err = run(path, "--filter", "row_reader|other")
    assert "not a regex" in err and "not file names" not in err, err
    # Both reminders together.
    err = run(path, "--filter", "row_reader", "--filter", "a|b")
    assert "not a regex" in err and HINT in err and "row_reader_test.pion" in err, err

# No test discovered: nothing to confuse file names with.
for path in [root / "ws_empty", root / "bare_empty"]:
    err = run(path, "--filter", "row_reader")
    assert "0 of 0 tests" in err and "not file names" not in err, (path, err)

err = run(root / "many", "--filter", "rr_")
assert HINT in err and ", ... (+2 more);" in err, err
listed = err.split("matching file(s): ", 1)[1].split(", ... ", 1)[0].split(", ")
assert len(listed) == 5 and all(n.startswith("rr_") and n.endswith("_test.pion") for n in listed), listed
PYEOF
echo "(d) zero-match --filter naming a test file -> file-name hint -> OK"
echo "(c)-(e) workspace default, --filter, --jobs 1 vs 4 byte-identical -> OK"
}
p91_s0_b() {
  python3 -S "$SCRIPT_DIR/timings.py" "$PIONC"
}
(
  TMP_DIR="$FIX_DIR/s0"
  mkdir -p "$TMP_DIR"
  e2e_pair p91_s0_a p91_s0_b
)
fi

if shard_has 1; then
# ----------------------------------------------------------------------------
# (f) Multi-package parallel C stub compilation:
#     1) colliding `csrc/stub.c` filenames across packages, deterministic link order
#     2) failing C stub propagates non-zero exit + error
# ----------------------------------------------------------------------------
FIX_S1="$FIX_DIR/s1_fix"
CS="$FIX_S1/cstub_ws"
mkdir -p "$CS/lib_a/src" "$CS/lib_a/csrc" "$CS/lib_b/src" "$CS/lib_b/csrc" "$CS/app/src"

wf > "$CS/pion.toml" <<'EOF'
[workspace]
members = ["lib_a", "lib_b", "app"]
EOF

wf > "$CS/lib_a/pion.toml" <<'EOF'
[package]
name = "lib_a"
version = "0.1.0"

[link]
c_sources = ["csrc/stub.c"]
EOF
wf > "$CS/lib_a/csrc/stub.c" <<'EOF'
#include <stdint.h>
int64_t p91_stub_a_val(void) { return 100; }
EOF
wf > "$CS/lib_a/src/lib.pion" <<'EOF'
extern "C" fn p91_stub_a_val() -> Int64
pub fn get_a() -> Int64 { unsafe { p91_stub_a_val() } }
EOF
wf > "$CS/lib_a/src/lib_a_test.pion" <<'EOF'
test "cstub_a" {
  debug_assert(get_a() == 100L, "cstub_a")
}
EOF

wf > "$CS/lib_b/pion.toml" <<'EOF'
[package]
name = "lib_b"
version = "0.1.0"

[link]
c_sources = ["csrc/stub.c"]
EOF
wf > "$CS/lib_b/csrc/stub.c" <<'EOF'
#include <stdint.h>
int64_t p91_stub_b_val(void) { return 23; }
EOF
wf > "$CS/lib_b/src/lib.pion" <<'EOF'
extern "C" fn p91_stub_b_val() -> Int64
pub fn get_b() -> Int64 { unsafe { p91_stub_b_val() } }
EOF
wf > "$CS/lib_b/src/lib_b_test.pion" <<'EOF'
test "cstub_b" {
  debug_assert(get_b() == 23L, "cstub_b")
}
EOF

wf > "$CS/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
lib_a = { path = "../lib_a" }
lib_b = { path = "../lib_b" }

[link]
search_paths = ["."]
EOF
wf > "$CS/app/src/lib.pion" <<'EOF'
import "lib_a"
import "lib_b"
pub fn get_both() -> Int64 { lib_a::get_a() + lib_b::get_b() }
EOF
wf > "$CS/app/src/app_test.pion" <<'EOF'
test "cstub_both" {
  debug_assert(get_both() == 123L, "cstub_both")
}
EOF

# Custom CC wrapper supporting:
#   - deterministic per-worker FIFO arrival/release barrier (zero sleep),
#   - adversarial output modes (`empty` 0-byte file, `symlink` relative symlink),
#   - cross-process same-key race roles (`good` pauses after staging lib_a; `bad` fails lib_b).
CC_WRAP="$FIX_S1/cc_wrap.sh"
wf > "$CC_WRAP" <<'EOF'
#!/usr/bin/env sh
set -eu
REAL="${REAL_CC:-cc}"
IS_COMPILE=0
TAG=""
OUT_FILE=""
PREV_O=0
for arg in "$@"; do
  if [ "$PREV_O" = "1" ]; then
    OUT_FILE="$arg"
    PREV_O=0
    continue
  fi
  if [ "$arg" = "-o" ]; then
    PREV_O=1
    continue
  fi
  if [ "$arg" = "-c" ]; then
    IS_COMPILE=1
  fi
  case "$arg" in
    *lib_a/csrc/stub.c) TAG="lib_a" ;;
    *lib_b/csrc/stub.c) TAG="lib_b" ;;
  esac
done
if [ "$IS_COMPILE" = "1" ] && [ -n "$TAG" ]; then
  if [ -n "${P91_CC_LOG:-}" ]; then
    printf 'START %s\n' "$TAG" >> "$P91_CC_LOG"
  fi
  if [ "${P91_MODE:-}" = "empty" ] && [ "$TAG" = "lib_b" ] && [ -n "$OUT_FILE" ]; then
    : > "$OUT_FILE"
    exit 0
  fi
  if [ "${P91_MODE:-}" = "symlink" ] && [ "$TAG" = "lib_b" ] && [ -n "$OUT_FILE" ]; then
    OUT_DIR="$(dirname "$OUT_FILE")"
    printf 'dummy_object_bytes\n' > "$OUT_DIR/rel_target.bin"
    ln -sf "rel_target.bin" "$OUT_FILE"
    exit 0
  fi
  if [ "${P91_PROC_ROLE:-}" = "bad" ] && [ "$TAG" = "lib_b" ]; then
    if [ -n "${P91_B_INJECTED_MARKER:-}" ]; then
      printf 'injected\n' > "$P91_B_INJECTED_MARKER"
    fi
    echo "injected bad stub compile failure" >&2
    exit 1
  fi
  if [ -n "${P91_ARRIVE_FIFO:-}" ]; then
    REL_FIFO=""
    if [ "$TAG" = "lib_a" ]; then
      REL_FIFO="${P91_RELEASE_A_FIFO:-}"
    elif [ "$TAG" = "lib_b" ]; then
      REL_FIFO="${P91_RELEASE_B_FIFO:-}"
    fi
    if [ -n "$REL_FIFO" ]; then
      printf '%s\n' "$TAG" > "$P91_ARRIVE_FIFO"
      IFS= read -r _ < "$REL_FIFO"
    fi
  fi
  "$REAL" "$@"
  RC=$?
  if [ "$RC" = "0" ] && [ "${P91_PROC_ROLE:-}" = "good" ] && [ "$TAG" = "lib_a" ] && [ -n "${P91_A_READY_FIFO:-}" ] && [ -n "${P91_A_GO_FIFO:-}" ]; then
    printf '%s\n' "$OUT_FILE" > "${P91_A_TMP_RECORD}"
    printf 'ready\n' > "$P91_A_READY_FIFO"
    IFS= read -r _ < "$P91_A_GO_FIFO"
  fi
  if [ -n "${P91_CC_LOG:-}" ]; then
    printf 'END %s\n' "$TAG" >> "$P91_CC_LOG"
  fi
  exit "$RC"
else
  if [ -n "${P91_CC_LOG:-}" ]; then
    # One file per link: `--jobs 4` links lib_a, lib_b and app concurrently and
    # a LINK line is > 1 KiB, which a shell's `printf >>` need not write in one
    # write(2), so lines appended to one shared log may interleave.
    LINK_F=$(mktemp "$P91_CC_LOG.link.XXXXXX")
    printf 'LINK %s\n' "$*" > "$LINK_F"
  fi
  exec "$REAL" "$@"
fi
EOF
chmod +x "$CC_WRAP"

# Coordinator-owned process-group FIFO barrier helper (zero sleep, separate
# per-worker release FIFOs, bounded timeout with SIGKILL on the process group).
# Distinguishes early child exit (rc=125) from genuine post-first-arrival
# timeout (rc=124) and writes the observed arrival count to `arrived_path`.
FIFO_COORD="$FIX_S1/fifo_barrier_run.py"
wf > "$FIFO_COORD" <<'PYEOF'
import os, select, signal, subprocess, sys, time

arr_path, rel_a_path, rel_b_path, ok_path, arrived_path, timeout_s, out_path, err_path = sys.argv[1:9]
sep_idx = sys.argv.index("--")
cmd = sys.argv[sep_idx + 1:]
timeout_s = float(timeout_s)
startup_s = max(15.0, timeout_s)

arr_fd = os.open(arr_path, os.O_RDWR)
rel_a_fd = os.open(rel_a_path, os.O_RDWR)
rel_b_fd = os.open(rel_b_path, os.O_RDWR)
out_f = open(out_path, "wb")
err_f = open(err_path, "wb")
proc = subprocess.Popen(cmd, stdout=out_f, stderr=err_f, start_new_session=True)
try:
    buf = b""
    seen = set()
    deadline = time.monotonic() + startup_s
    while len(seen) < 2:
        if proc.poll() is not None:
            open(arrived_path, "w").write(f"{len(seen)}\n")
            sys.exit(125)
        rem = deadline - time.monotonic()
        if rem <= 0:
            open(arrived_path, "w").write(f"{len(seen)}\n")
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            proc.wait()
            sys.exit(124)
        wait_slice = min(rem, 0.25)
        r, _, _ = select.select([arr_fd], [], [], wait_slice)
        if r:
            chunk = os.read(arr_fd, 4096)
            if not chunk:
                break
            buf += chunk
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                tag = line.decode("utf-8", "replace").strip()
                if tag in ("lib_a", "lib_b"):
                    prev_n = len(seen)
                    seen.add(tag)
                    if prev_n == 0 and len(seen) == 1:
                        # Start the bounded second-arrival countdown only once
                        # the first worker has genuinely arrived.
                        deadline = time.monotonic() + timeout_s
    open(arrived_path, "w").write(f"{len(seen)}\n")
    open(ok_path, "w").write("ok\n")
    os.write(rel_a_fd, b"go\n")
    os.write(rel_b_fd, b"go\n")
    try:
        rc = proc.wait(timeout=max(10.0, timeout_s))
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        proc.wait()
        sys.exit(124)
    sys.exit(rc)
finally:
    for fd in (arr_fd, rel_a_fd, rel_b_fd):
        try:
            os.close(fd)
        except OSError:
            pass
    out_f.close()
    err_f.close()
PYEOF

REAL_CC_BIN="${CC:-cc}"
REAL_CC_ABS="$(command -v "$REAL_CC_BIN")"

p91_s1_a() {
  TMP_DIR="$TMP_DIR/s1a"
  mkdir -p "$TMP_DIR"
  CS="$TMP_DIR/cstub_ws"
  cp -R "$FIX_S1/cstub_ws" "$CS"
CAS_CS1="$TMP_DIR/cas_cs1"
CAS_CS4="$TMP_DIR/cas_cs4"
BARRIER_DIR="$TMP_DIR/barrier"
CCLOG_DIR="$TMP_DIR/cclogs"
mkdir -p "$CAS_CS1" "$CAS_CS4" "$BARRIER_DIR" "$CCLOG_DIR"
e2e_seed_ccver "$CAS_CS1"
e2e_seed_ccver "$CAS_CS4"

# --jobs 1 cold run (no barrier): strict non-overlapping cstub compiles
REAL_CC="$REAL_CC_ABS" CC="$CC_WRAP" P91_CC_LOG="$CCLOG_DIR/cc_j1.log" P91_ARRIVE_FIFO="" \
  PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_CS1" "$PIONC" test --jobs 1 --json "$CS" \
  > "$TMP_DIR/cs_j1.json" 2>"$TMP_DIR/cs_j1.trace"

# --jobs 4 cold run (coordinator-owned process-group FIFO barrier): proves concurrent overlap
ARRIVE_FIFO="$BARRIER_DIR/arrive.fifo"
REL_A_FIFO="$BARRIER_DIR/release_lib_a.fifo"
REL_B_FIFO="$BARRIER_DIR/release_lib_b.fifo"
mkfifo "$ARRIVE_FIFO" "$REL_A_FIFO" "$REL_B_FIFO"

REAL_CC="$REAL_CC_ABS" CC="$CC_WRAP" P91_CC_LOG="$CCLOG_DIR/cc_j4.log" \
  P91_ARRIVE_FIFO="$ARRIVE_FIFO" P91_RELEASE_A_FIFO="$REL_A_FIFO" P91_RELEASE_B_FIFO="$REL_B_FIFO" \
  PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_CS4" \
  python3 -S "$FIFO_COORD" "$ARRIVE_FIFO" "$REL_A_FIFO" "$REL_B_FIFO" "$BARRIER_DIR/overlap_ok" "$BARRIER_DIR/arrived.txt" 10 \
  "$TMP_DIR/cs_j4.json" "$TMP_DIR/cs_j4.trace" -- "$PIONC" test --jobs 4 --json "$CS"

echo "(f1) cstub colliding stub.c --jobs 4 -> $(cat "$TMP_DIR/cs_j4.json")"
if ! cmp -s "$TMP_DIR/cs_j1.json" "$TMP_DIR/cs_j4.json"; then
  echo "FAIL: cstub --jobs 1 vs --jobs 4 JSON mismatch!" >&2
  exit 1
fi
if [ ! -f "$BARRIER_DIR/overlap_ok" ] || [ "$(cat "$BARRIER_DIR/arrived.txt")" != "2" ]; then
  echo "FAIL: expected FIFO overlap barrier to succeed with 2 arrivals under --jobs 4!" >&2
  exit 1
fi

# Bounded timeout self-check: running --jobs 1 against the same 2-worker barrier
# must observe 1 worker arrival, then terminate the process group cleanly with
# exit 124 (never hang and never false-pass on early exit).
BARRIER_TO="$TMP_DIR/barrier_to"
CAS_TO="$TMP_DIR/cas_to"
mkdir -p "$BARRIER_TO" "$CAS_TO"
e2e_seed_ccver "$CAS_TO"
mkfifo "$BARRIER_TO/arrive.fifo" "$BARRIER_TO/rel_a.fifo" "$BARRIER_TO/rel_b.fifo"
set +e
REAL_CC="$REAL_CC_ABS" CC="$CC_WRAP" \
  P91_ARRIVE_FIFO="$BARRIER_TO/arrive.fifo" P91_RELEASE_A_FIFO="$BARRIER_TO/rel_a.fifo" P91_RELEASE_B_FIFO="$BARRIER_TO/rel_b.fifo" \
  PION_CACHE_DIR="$CAS_TO" \
  python3 -S "$FIFO_COORD" "$BARRIER_TO/arrive.fifo" "$BARRIER_TO/rel_a.fifo" "$BARRIER_TO/rel_b.fifo" "$BARRIER_TO/overlap_ok" "$BARRIER_TO/arrived.txt" 1 \
  "$TMP_DIR/to.out" "$TMP_DIR/to.err" -- "$PIONC" test --jobs 1 --json "$CS"
TO_RC=$?
set -e
if [ "$TO_RC" -ne 124 ] || [ -f "$BARRIER_TO/overlap_ok" ] || [ "$(cat "$BARRIER_TO/arrived.txt")" != "1" ]; then
  echo "FAIL: expected bounded FIFO barrier timeout rc=124 with arrived=1 and no overlap_ok, got rc=$TO_RC arrived=$(cat "$BARRIER_TO/arrived.txt" 2>/dev/null || true)" >&2
  exit 1
fi

python3 -S - "$TMP_DIR/cs_j4.json" "$CCLOG_DIR/cc_j1.log" "$CCLOG_DIR/cc_j4.log" "$TMP_DIR/cs_j1.trace" "$TMP_DIR/cs_j4.trace" <<'PYEOF'
import glob, json, re, sys

d = json.load(open(sys.argv[1]))
assert d["ok"] is True and d["total"] == 3 and d["passed"] == 3 and d["failed"] == 0, d

# Verify strict non-overlap in --jobs 1 log: START X, END X, START Y, END Y
j1_events = [l.strip() for l in open(sys.argv[2]) if l.startswith(("START ", "END "))]
assert len(j1_events) == 4, f"expected 4 compile events in j1, got {j1_events}"
assert j1_events[0].startswith("START ") and j1_events[1] == "END " + j1_events[0].split()[1], j1_events
assert j1_events[2].startswith("START ") and j1_events[3] == "END " + j1_events[2].split()[1], j1_events

def map_cstub_keys(trace_path):
    txt = open(trace_path).read()
    assert "(local:" not in txt, f"unexpected local fallback in {trace_path}:\n{txt}"
    m = {}
    for line in txt.splitlines():
        hit = re.search(r"\[cas\] cstub=(\S+) MISS key=([0-9a-f]+)", line)
        if hit:
            src, prefix = hit.group(1), hit.group(2)
            if "lib_a/csrc/stub.c" in src:
                m[prefix] = "lib_a"
            elif "lib_b/csrc/stub.c" in src:
                m[prefix] = "lib_b"
    assert set(m.values()) == {"lib_a", "lib_b"}, f"missing cstub trace map: {m}"
    return m

def link_lines(cc_log):
    for path in sorted(glob.glob(cc_log + ".link.*")):
        yield from open(path)

def extract_app_cstub_order(cc_log, key_map):
    for line in link_lines(cc_log):
        if not line.startswith("LINK "):
            continue
        objs = re.findall(r"cstub_([0-9a-f]+)\.o", line)
        if len(objs) == 2:
            seq = []
            for h in objs:
                matched = [tag for pref, tag in key_map.items() if h.startswith(pref)]
                assert len(matched) == 1, f"unmapped cstub hash {h} in {key_map}"
                seq.append(matched[0])
            return seq
    raise AssertionError(f"no app LINK line with 2 cstub_*.o found in {cc_log}")

seq1 = extract_app_cstub_order(sys.argv[3 - 1], map_cstub_keys(sys.argv[4]))
seq4 = extract_app_cstub_order(sys.argv[3], map_cstub_keys(sys.argv[5]))
assert seq1 == ["lib_a", "lib_b"], f"unexpected j1 link order: {seq1}"
assert seq4 == seq1, f"link order mismatch: j1={seq1} vs j4={seq4}"
print(f"(f1) verified overlap (--jobs 4), non-overlap (--jobs 1), and deterministic link order {seq4}")
PYEOF

# (f2) Break lib_b/csrc/stub.c: parallel compile fails loudly AND leaves 0 orphan
#      cstub_*.o / *.tmp.* in CAS_CS_FAIL/obj/; after fixing, same CAS succeeds
#      and records both cstub_*.o in CAS index.tsv.
wf > "$CS/lib_b/csrc/stub.c" <<'EOF'
#include <stdint.h>
int64_t p91_stub_b_val(void) { THIS IS A SYNTAX ERROR; }
EOF
CAS_CS_FAIL="$TMP_DIR/cas_cs_fail"
mkdir -p "$CAS_CS_FAIL"
e2e_seed_ccver "$CAS_CS_FAIL"
if PION_CACHE_DIR="$CAS_CS_FAIL" "$PIONC" test --jobs 4 --json "$CS" > "$TMP_DIR/cs_fail.out" 2>&1; then
  echo "FAIL: broken C stub must fail pionc test!" >&2
  exit 1
fi
grep -q "failed to compile c_source" "$TMP_DIR/cs_fail.out"

python3 -S - "$CAS_CS_FAIL/obj" <<'PYEOF'
import os, sys
obj_dir = sys.argv[1]
if os.path.isdir(obj_dir):
    bad = [f for f in os.listdir(obj_dir) if f.startswith("cstub_") or ".tmp." in f]
    assert len(bad) == 0, f"orphan cstub/tmp/stage files left after failed batch: {bad}"
PYEOF

# Repair lib_b/csrc/stub.c and re-run against the SAME CAS_CS_FAIL
wf > "$CS/lib_b/csrc/stub.c" <<'EOF'
#include <stdint.h>
int64_t p91_stub_b_val(void) { return 23; }
EOF
PION_CACHE_DIR="$CAS_CS_FAIL" "$PIONC" test --jobs 4 --json "$CS" > "$TMP_DIR/cs_recover.json"
python3 -S - "$TMP_DIR/cs_recover.json" "$CAS_CS_FAIL/obj" "$CAS_CS_FAIL/index.tsv" <<'PYEOF'
import json, os, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True and d["total"] == 3 and d["passed"] == 3 and d["failed"] == 0, d
cstubs = sorted(f for f in os.listdir(sys.argv[2]) if f.startswith("cstub_") and f.endswith(".o"))
assert len(cstubs) == 2, f"expected 2 published cstub_*.o after recovery, got {cstubs}"
tmps = [f for f in os.listdir(sys.argv[2]) if ".tmp." in f or f.startswith("cstub_stage")]
assert len(tmps) == 0, f"unexpected leftover tmp/stage entries: {tmps}"
idx_txt = open(sys.argv[3]).read()
for f in cstubs:
    key = f[:-2]  # strip .o -> cstub_<hex>
    assert key in idx_txt, f"published {key} missing from CAS index.tsv"
PYEOF

# (f4) Adversarial 0-byte file and relative symlink produced in staging dir must
#      be rejected by `lstat`, never indexed in index.tsv, leave 0 staging dirs,
#      and recover cleanly when re-run with the real compiler on the same CAS.
CAS_BAD_OUT="$TMP_DIR/cas_bad_out"
mkdir -p "$CAS_BAD_OUT"
e2e_seed_ccver "$CAS_BAD_OUT"
for BAD_MODE in empty symlink; do
  if REAL_CC="$REAL_CC_ABS" CC="$CC_WRAP" P91_MODE="$BAD_MODE" PION_CACHE_DIR="$CAS_BAD_OUT" \
      "$PIONC" test --jobs 4 --json "$CS" > "$TMP_DIR/bad_${BAD_MODE}.out" 2>&1; then
    echo "FAIL: P91_MODE=$BAD_MODE must be rejected!" >&2
    exit 1
  fi
  grep -q "empty or invalid c_source object" "$TMP_DIR/bad_${BAD_MODE}.out"
  python3 -S - "$CAS_BAD_OUT/obj" "$CAS_BAD_OUT/index.tsv" "$TMP_DIR/cs_j4.trace" <<'PYEOF'
import os, re, sys
obj_dir, idx_path, trace_path = sys.argv[1:4]
leftovers = [f for f in os.listdir(obj_dir) if f.startswith("cstub_stage") or ".tmp." in f]
assert len(leftovers) == 0, f"leftover staging entries: {leftovers}"
pref_b = None
for line in open(trace_path):
    m = re.search(r"\[cas\] cstub=(\S+) MISS key=([0-9a-f]+)", line)
    if m and "lib_b/csrc/stub.c" in m.group(1):
        pref_b = m.group(2)
assert pref_b is not None
if os.path.exists(idx_path):
    idx_txt = open(idx_path).read()
    assert ("cstub_" + pref_b) not in idx_txt, f"rejected lib_b key {pref_b} leaked into index.tsv"
PYEOF
done
REAL_CC="$REAL_CC_ABS" CC="$CC_WRAP" P91_MODE="" PION_CACHE_DIR="$CAS_BAD_OUT" \
  "$PIONC" test --jobs 4 --json "$CS" > "$TMP_DIR/bad_recover.json"
python3 -S - "$TMP_DIR/bad_recover.json" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True and d["total"] == 3 and d["passed"] == 3 and d["failed"] == 0, d
PYEOF
  python3 -S "$SCRIPT_DIR/events.py" "$PIONC"
}

p91_s1_b() {
  TMP_DIR="$TMP_DIR/s1b"
  mkdir -p "$TMP_DIR"
  CS="$TMP_DIR/cstub_ws"
  cp -R "$FIX_S1/cstub_ws" "$CS"

# (f3) Directory occupying lib_b's final cstub_<key>.o path must NEVER be treated
#      as a cache hit or concurrent-publish winner: Phase 2 fails loudly on lib_b,
#      lib_a is already published & indexed in index.tsv, staging dir is cleaned up,
#      and removing the placeholder dir lets the same CAS succeed on retry.
# Obtain exact lib_a & lib_b cstub object names under default CC via PION_CAS_TRACE=1
CAS_PROBE="$TMP_DIR/cas_probe"
mkdir -p "$CAS_PROBE"
e2e_seed_ccver "$CAS_PROBE"
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_PROBE" "$PIONC" test --jobs 4 --json "$CS" > /dev/null 2>"$TMP_DIR/probe.trace"
_probe_objs="$(python3 -S - "$CAS_PROBE/obj" "$TMP_DIR/probe.trace" <<'PYEOF'
import os, re, sys
if hasattr(sys.stdout, "reconfigure"): sys.stdout.reconfigure(newline="\n")
objs = [f for f in os.listdir(sys.argv[1]) if f.startswith("cstub_") and f.endswith(".o")]
pref_a = pref_b = None
for line in open(sys.argv[2]):
    m = re.search(r"\[cas\] cstub=(\S+) MISS key=([0-9a-f]+)", line)
    if m:
        if "lib_a/csrc/stub.c" in m.group(1):
            pref_a = m.group(2)
        elif "lib_b/csrc/stub.c" in m.group(1):
            pref_b = m.group(2)
obj_a = [f for f in objs if f.startswith("cstub_" + pref_a)][0]
obj_b = [f for f in objs if f.startswith("cstub_" + pref_b)][0]
print(f'OBJ_A="{obj_a}"')
print(f'OBJ_B="{obj_b}"')
PYEOF
)"
_probe_objs="${_probe_objs%"$CR"}"
eval "$_probe_objs"

CAS_DIR_COLL="$TMP_DIR/cas_dir_coll"
mkdir -p "$CAS_DIR_COLL/obj/$OBJ_B"
e2e_seed_ccver "$CAS_DIR_COLL"
if PION_CACHE_DIR="$CAS_DIR_COLL" "$PIONC" test --jobs 4 --json "$CS" > "$TMP_DIR/dir_coll.out" 2>&1; then
  echo "FAIL: directory at cstub target path must fail publish!" >&2
  exit 1
fi
grep -q "failed to publish c_source object" "$TMP_DIR/dir_coll.out"

python3 -S - "$CAS_DIR_COLL/obj" "$CAS_DIR_COLL/index.tsv" "$OBJ_A" "$OBJ_B" <<'PYEOF'
import os, sys
obj_dir, idx_path, obj_a, obj_b = sys.argv[1:5]
pa = os.path.join(obj_dir, obj_a)
assert os.path.isfile(pa) and os.path.getsize(pa) > 0, f"expected {obj_a} published as regular file"
assert os.path.isdir(os.path.join(obj_dir, obj_b)), f"expected placeholder dir {obj_b} untouched"
idx_txt = open(idx_path).read()
assert obj_a[:-2] in idx_txt, f"{obj_a[:-2]} missing from index.tsv after partial Phase-2 failure"
leftovers = [f for f in os.listdir(obj_dir) if f.startswith("cstub_stage") or ".tmp." in f]
assert len(leftovers) == 0, f"leftover staging entries after publish failure: {leftovers}"
PYEOF

rmdir "$CAS_DIR_COLL/obj/$OBJ_B"
PION_CACHE_DIR="$CAS_DIR_COLL" "$PIONC" test --jobs 4 --json "$CS" > "$TMP_DIR/dir_coll_ok.json"
python3 -S - "$TMP_DIR/dir_coll_ok.json" "$CAS_DIR_COLL/obj" "$CAS_DIR_COLL/index.tsv" "$OBJ_A" "$OBJ_B" <<'PYEOF'
import json, os, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True and d["total"] == 3 and d["passed"] == 3 and d["failed"] == 0, d
obj_dir, idx_path, obj_a, obj_b = sys.argv[2:6]
idx_txt = open(idx_path).read()
for f in (obj_a, obj_b):
    p = os.path.join(obj_dir, f)
    assert os.path.isfile(p) and os.path.getsize(p) > 0, f"missing regular file {f}"
    assert f[:-2] in idx_txt, f"{f[:-2]} missing from index.tsv"
PYEOF

# (f5) Cross-platform staging cleanup with ZERO `rm`/`chmod` on PATH (both
#      success path and compile-failure path must leave 0 `cstub_stage*` dirs).
MIN_PATH="$TMP_DIR/min_path"
mkdir -p "$MIN_PATH"
for tool in cc gcc clang ld ld.lld lld as ar nm objcopy strip sh uname; do
  tp="$(command -v "$tool" 2>/dev/null || true)"
  if [ -n "$tp" ]; then
    ln -sf "$tp" "$MIN_PATH/$tool"
  fi
done
if env PATH="$MIN_PATH" sh -c 'command -v rm >/dev/null 2>&1 || command -v chmod >/dev/null 2>&1'; then
  echo "FAIL: MIN_PATH unexpectedly contains rm or chmod" >&2
  exit 1
fi
CAS_MIN_OK="$TMP_DIR/cas_min_ok"
CAS_MIN_FAIL="$TMP_DIR/cas_min_fail"
mkdir -p "$CAS_MIN_OK" "$CAS_MIN_FAIL"
e2e_seed_ccver "$CAS_MIN_OK"
e2e_seed_ccver "$CAS_MIN_FAIL"
PATH="$MIN_PATH" CC="$REAL_CC_ABS" PION_CACHE_DIR="$CAS_MIN_OK" \
  "$PIONC" test --jobs 4 --json "$CS" > "$TMP_DIR/min_ok.json"
CS_BAD="$TMP_DIR/cstub_ws_bad"
cp -R "$CS" "$CS_BAD"
wf > "$CS_BAD/lib_b/csrc/stub.c" <<'EOF'
#include <stdint.h>
int64_t p91_stub_b_val(void) { BROKEN SYNTAX HERE; }
EOF
if PATH="$MIN_PATH" CC="$REAL_CC_ABS" PION_CACHE_DIR="$CAS_MIN_FAIL" \
    "$PIONC" test --jobs 4 --json "$CS_BAD" > "$TMP_DIR/min_fail.out" 2>&1; then
  echo "FAIL: expected broken stub failure under MIN_PATH" >&2
  exit 1
fi
grep -q "failed to compile c_source" "$TMP_DIR/min_fail.out"
python3 -S - "$TMP_DIR/min_ok.json" "$CAS_MIN_OK/obj" "$CAS_MIN_FAIL/obj" <<'PYEOF'
import json, os, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is True and d["total"] == 3 and d["passed"] == 3 and d["failed"] == 0, d
for obj_dir in sys.argv[2:4]:
    if os.path.isdir(obj_dir):
        left = [f for f in os.listdir(obj_dir) if f.startswith("cstub_stage") or ".tmp." in f]
        assert len(left) == 0, f"staging dirs left under MIN_PATH in {obj_dir}: {left}"
PYEOF

# (f6) True cross-process same-source-tree, same-CC-path, same-object-key race:
#      Process A (good) stages lib_a's `.o` and pauses before publish; Process B
#      (bad) runs on the EXACT same `$CS`, `$CC_WRAP`, and `$CAS_CONC`, fails on
#      lib_b and cleans up its own staging dir; coordinator verifies Process A's
#      staged `.o` is untouched, then releases Process A to succeed with 0 leftovers.
CAS_CONC="$TMP_DIR/cas_conc"
RACE_DIR="$TMP_DIR/race"
mkdir -p "$CAS_CONC" "$RACE_DIR"
e2e_seed_ccver "$CAS_CONC"
mkfifo "$RACE_DIR/a_ready.fifo" "$RACE_DIR/a_go.fifo"

python3 -S - "$PIONC" "$CS" "$CC_WRAP" "$REAL_CC_ABS" "$CAS_CONC" "$RACE_DIR" <<'PYEOF'
import json, os, select, signal, subprocess, sys, time

pionc, cs_dir, cc_wrap, real_cc, cas_dir, race_dir = sys.argv[1:7]
ready_fifo = os.path.join(race_dir, "a_ready.fifo")
go_fifo = os.path.join(race_dir, "a_go.fifo")
tmp_rec = os.path.join(race_dir, "a_staged_path.txt")
a_out = os.path.join(race_dir, "a.json")
a_err = os.path.join(race_dir, "a.err")
b_out = os.path.join(race_dir, "b.out")
b_marker = os.path.join(race_dir, "b_injected.marker")

ready_fd = os.open(ready_fifo, os.O_RDWR)
go_fd = os.open(go_fifo, os.O_RDWR)

env_a = os.environ.copy()
env_a.update({
    "REAL_CC": real_cc,
    "CC": cc_wrap,
    "PION_CACHE_DIR": cas_dir,
    "P91_PROC_ROLE": "good",
    "P91_A_READY_FIFO": ready_fifo,
    "P91_A_GO_FIFO": go_fifo,
    "P91_A_TMP_RECORD": tmp_rec,
})
env_b = os.environ.copy()
env_b.update({
    "REAL_CC": real_cc,
    "CC": cc_wrap,
    "PION_CACHE_DIR": cas_dir,
    "P91_PROC_ROLE": "bad",
    "P91_B_INJECTED_MARKER": b_marker,
})

fa_out = open(a_out, "wb")
fa_err = open(a_err, "wb")
proc_a = subprocess.Popen(
    [pionc, "test", "--jobs", "4", "--json", cs_dir],
    env=env_a, stdout=fa_out, stderr=fa_err, start_new_session=True,
)
proc_b = None
try:
    r, _, _ = select.select([ready_fd], [], [], 10.0)
    assert r, "timed out waiting for Process A to stage lib_a"
    _ = os.read(ready_fd, 64)
    staged_a = open(tmp_rec).read().strip()
    assert os.path.isfile(staged_a) and os.path.getsize(staged_a) > 0, f"missing Process A staged obj: {staged_a}"

    with open(b_out, "wb") as fb:
        proc_b = subprocess.Popen(
            [pionc, "test", "--jobs", "4", "--json", cs_dir],
            env=env_b, stdout=fb, stderr=subprocess.STDOUT, start_new_session=True,
        )
        rc_b = proc_b.wait(timeout=10.0)
    assert rc_b != 0, "Process B (bad) unexpectedly succeeded"
    assert os.path.isfile(b_marker), f"Process B failed before hitting lib_b fault injection: {open(b_out).read()}"

    # Process B's failure cleanup MUST NOT delete Process A's staged object!
    assert os.path.isfile(staged_a) and os.path.getsize(staged_a) > 0, (
        f"Process B cleanup clobbered Process A staged obj {staged_a}!"
    )

    os.write(go_fd, b"go\n")
    rc_a = proc_a.wait(timeout=15.0)
    assert rc_a == 0, f"Process A failed rc={rc_a}: {open(a_err).read()}"
    d = json.load(open(a_out))
    assert d["ok"] is True and d["total"] == 3 and d["passed"] == 3 and d["failed"] == 0, d
    left = [f for f in os.listdir(os.path.join(cas_dir, "obj")) if f.startswith("cstub_stage") or ".tmp." in f]
    assert len(left) == 0, f"leftover staging dirs after concurrent race: {left}"
finally:
    for p in (proc_a, proc_b):
        if p is not None and p.poll() is None:
            try:
                os.killpg(p.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            p.wait()
    for fd in (ready_fd, go_fd):
        try:
            os.close(fd)
        except OSError:
            pass
    fa_out.close()
    fa_err.close()
PYEOF
echo "(f) parallel C stub FIFO overlap + timeout + link order + lstat + no-rm PATH + same-key race -> OK"
  python3 -S "$SCRIPT_DIR/report.py" "$PIONC"
}
(
  TMP_DIR="$FIX_DIR/s1"
  mkdir -p "$TMP_DIR"
  e2e_pair p91_s1_a p91_s1_b
)
fi

if shard_has 2; then
p91_s2_a() {
  TMP_DIR="$TMP_DIR/s2a"
  mkdir -p "$TMP_DIR"
# ----------------------------------------------------------------------------
# (h) Wave 3 PR G: single-process batch runner + crash/panic isolated fallback
#     1) Multi-test all-pass package (>10 tests, stdout output, filtered subset):
#        default batch vs --jobs 1 vs --isolate vs PION_TEST_ISOLATE=1 produce
#        identical JSON and human output; warm batch spawns units=1 vs units=16;
#        direct binary CLI guards reject missing/non-int/OOB/misplaced -1 args.
#     2) Mixed package (pass + stdout + fake-ok stdout + debug_assert panic +
#        SIGABRT abort() + _exit(42)): both cold (Phase 1) and warm (Phase 2)
#        trigger Phase 3 isolated fallback with zero stdout duplication and
#        byte-identical JSON vs --isolate.
#     3) Subset chunking (>256 selected tests in a partial filter) splits into
#        256-arg chunks cleanly (units=2, fallbacks=0).
# ----------------------------------------------------------------------------
BAT="$TMP_DIR/batch_pkg"
mkdir -p "$BAT/src" "$BAT/csrc"
wf > "$BAT/pion.toml" <<'EOF'
[package]
name = "batch_ok"
version = "0.1.0"

[link]
c_sources = ["csrc/helper.c"]
EOF
wf > "$BAT/csrc/helper.c" <<'EOF'
#include <stdio.h>
#include <stdint.h>
void p91_emit_tag(int64_t id) {
    printf("BAT_TAG_%lld\n", (long long)id);
    fflush(stdout);
}
EOF
wf > "$BAT/src/lib.pion" <<'EOF'
extern "C" fn p91_emit_tag(id : Int64) -> Unit
pub fn emit_tag(id : Int64) -> Unit { unsafe { p91_emit_tag(id) } }
EOF
python3 -S - "$BAT/src/batch_ok_test.pion" <<'PYEOF'
import sys
with open(sys.argv[1], "w") as f:
    for i in range(16):
        grp = "sub" if i < 12 else "tail"
        f.write(f'test "{grp}_{i:02d}" {{\n')
        if i % 4 == 0:
            f.write(f'  emit_tag({i}L)\n')
        f.write(f'  debug_assert({i} + 1 == {i + 1}, "ok_{i}")\n')
        f.write('}\n')
PYEOF

CAS_BAT="$TMP_DIR/cas_bat"
mkdir -p "$CAS_BAT"
e2e_seed_ccver "$CAS_BAT"
# Cold run (Phase 1 overlap batch)
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_BAT" "$PIONC" test --json "$BAT" > "$TMP_DIR/bat_cold.json" 2>"$TMP_DIR/bat_cold.trace"
# Warm runs: default batch, --jobs 1, --isolate, PION_TEST_ISOLATE=1
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_BAT" "$PIONC" test --json "$BAT" > "$TMP_DIR/bat_warm.json" 2>"$TMP_DIR/bat_warm.trace"
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_BAT" "$PIONC" test --jobs 1 --json "$BAT" > "$TMP_DIR/bat_j1.json" 2>"$TMP_DIR/bat_j1.trace"
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_BAT" "$PIONC" test --isolate --json "$BAT" > "$TMP_DIR/bat_iso.json" 2>"$TMP_DIR/bat_iso.trace"
PION_CAS_TRACE=1 PION_TEST_ISOLATE=1 PION_CACHE_DIR="$CAS_BAT" "$PIONC" test --json "$BAT" > "$TMP_DIR/bat_env_iso.json" 2>"$TMP_DIR/bat_env_iso.trace"

# Human output comparison (batch vs --jobs 1 vs --isolate vs PION_TEST_ISOLATE=1)
PION_CACHE_DIR="$CAS_BAT" "$PIONC" test "$BAT" > "$TMP_DIR/bat_human_def.out"
PION_CACHE_DIR="$CAS_BAT" "$PIONC" test --jobs 1 "$BAT" > "$TMP_DIR/bat_human_j1.out"
PION_CACHE_DIR="$CAS_BAT" "$PIONC" test --jobs 1 --isolate "$BAT" > "$TMP_DIR/bat_human_iso.out"
PION_TEST_ISOLATE=1 PION_CACHE_DIR="$CAS_BAT" "$PIONC" test --jobs 1 "$BAT" > "$TMP_DIR/bat_human_env_iso.out"

# Filtered subset (12 of 16)
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_BAT" "$PIONC" test --filter sub_ --json "$BAT" > "$TMP_DIR/bat_sub_def.json" 2>"$TMP_DIR/bat_sub_def.trace"
PION_CACHE_DIR="$CAS_BAT" "$PIONC" test --filter sub_ --isolate --json "$BAT" > "$TMP_DIR/bat_sub_iso.json"

python3 -S - "$TMP_DIR" "$CAS_BAT/testbin" <<'PYEOF'
import json, os, re, subprocess, sys
td, tb = sys.argv[1], sys.argv[2]

def rd(name):
    return open(os.path.join(td, name)).read()

j_cold = rd("bat_cold.json")
j_warm = rd("bat_warm.json")
j_j1 = rd("bat_j1.json")
j_iso = rd("bat_iso.json")
j_env = rd("bat_env_iso.json")
assert j_cold == j_warm == j_j1 == j_iso == j_env, "batch/isolate JSON mismatch"
d = json.loads(j_warm)
assert d["ok"] is True and d["total"] == 16 and d["passed"] == 16 and d["failed"] == 0, d

# Verify unit counts in trace: warm batch = 1 unit, isolate = 16 units
assert "units=1 fallbacks=0" in rd("bat_warm.trace"), rd("bat_warm.trace")
assert "units=16 fallbacks=0" in rd("bat_iso.trace"), rd("bat_iso.trace")
assert "units=16 fallbacks=0" in rd("bat_env_iso.trace"), rd("bat_env_iso.trace")
assert "units=1 fallbacks=0" in rd("bat_sub_def.trace"), rd("bat_sub_def.trace")

# Filtered subset JSON matches isolate
assert rd("bat_sub_def.json") == rd("bat_sub_iso.json")
ds = json.loads(rd("bat_sub_def.json"))
assert ds["ok"] is True and ds["total"] == 12 and ds["passed"] == 12, ds

# Human output matches between batch, --jobs 1, --isolate, PION_TEST_ISOLATE=1
h_def = rd("bat_human_def.out")
assert h_def == rd("bat_human_j1.out") == rd("bat_human_iso.out") == rd("bat_human_env_iso.out"), (
    f"human output mismatch:\ndef={h_def!r}\niso={rd('bat_human_iso.out')!r}"
)
for tag in ("BAT_TAG_0", "BAT_TAG_4", "BAT_TAG_8", "BAT_TAG_12"):
    assert h_def.count(tag) == 1, f"expected {tag} once, got {h_def!r}"

# Direct binary CLI contract checks
bins = [
    os.path.join(tb, f) for f in os.listdir(tb)
    if not f.endswith(".o") and not f.endswith(".ssa") and os.access(os.path.join(tb, f), os.X_OK)
]
assert len(bins) == 1, f"expected 1 test binary in {tb}, got {bins}"
b = bins[0]
assert subprocess.run([b, "-1"], capture_output=True).returncode == 0
assert subprocess.run([b, "0", "4", "15"], capture_output=True).returncode == 0
assert subprocess.run([b, "0"], capture_output=True).returncode == 0
for bad_args in ([], ["abc"], ["999"], ["-2"], ["-1", "0"], ["0", "-1"]):
    r = subprocess.run([b] + bad_args, capture_output=True)
    assert r.returncode != 0, f"expected non-zero for args {bad_args}, got 0"
PYEOF

# (h2) Mixed package: pass + stdout + fake-ok stdout + panic + SIGABRT + _exit(42)
MIX="$TMP_DIR/batch_mix"
mkdir -p "$MIX/src" "$MIX/csrc"
wf > "$MIX/pion.toml" <<'EOF'
[package]
name = "batch_mix"
version = "0.1.0"

[link]
c_sources = ["csrc/crash.c"]
EOF
wf > "$MIX/csrc/crash.c" <<'EOF'
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
void p91_mix_print(int64_t id) {
    printf("MIX_PASS_OUT_%lld\n", (long long)id);
    fflush(stdout);
}
void p91_mix_fake_and_fail(void) {
    printf("test batch_mix::t_fake ... ok\n{\"ok\":true}\n");
    fflush(stdout);
    _Exit(7);
}
void p91_mix_abort(void) {
    abort();
}
void p91_mix_exit42(void) {
    _Exit(42);
}
EOF
wf > "$MIX/src/lib.pion" <<'EOF'
extern "C" fn p91_mix_print(id : Int64) -> Unit
extern "C" fn p91_mix_fake_and_fail() -> Unit
extern "C" fn p91_mix_abort() -> Unit
extern "C" fn p91_mix_exit42() -> Unit
pub fn mix_print(id : Int64) -> Unit { unsafe { p91_mix_print(id) } }
pub fn mix_fake_and_fail() -> Unit { unsafe { p91_mix_fake_and_fail() } }
pub fn mix_abort() -> Unit { unsafe { p91_mix_abort() } }
pub fn mix_exit42() -> Unit { unsafe { p91_mix_exit42() } }
EOF
wf > "$MIX/src/mix_test.pion" <<'EOF'
test "t0_pass_stdout" {
  mix_print(0L)
  debug_assert(1 + 1 == 2, "t0")
}
test "t1_panic" {
  debug_assert(1 == 2, "intentional panic")
}
test "t2_pass_after_panic" {
  mix_print(2L)
  debug_assert(2 + 2 == 4, "t2")
}
test "t3_abort_sigabrt" {
  mix_abort()
}
test "t4_exit42" {
  mix_exit42()
}
test "t5_fake_delimiter_fail" {
  mix_fake_and_fail()
}
test "t6_pass_end" {
  mix_print(6L)
  debug_assert(3 + 3 == 6, "t6")
}
EOF

CAS_MIX="$TMP_DIR/cas_mix"
mkdir -p "$CAS_MIX"
e2e_seed_ccver "$CAS_MIX"
# Cold batch -> Phase 1 batch fails -> Phase 3 fallback
if PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_MIX" "$PIONC" test --json "$MIX" > "$TMP_DIR/mix_cold.json" 2>"$TMP_DIR/mix_cold.trace"; then
  echo "FAIL: mix cold test unexpectedly exited 0" >&2
  exit 1
fi
# Warm batch -> Phase 2 batch fails -> Phase 3 fallback
if PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_MIX" "$PIONC" test --json "$MIX" > "$TMP_DIR/mix_warm.json" 2>"$TMP_DIR/mix_warm.trace"; then
  echo "FAIL: mix warm test unexpectedly exited 0" >&2
  exit 1
fi
# Isolated reference
if PION_CACHE_DIR="$CAS_MIX" "$PIONC" test --isolate --json "$MIX" > "$TMP_DIR/mix_iso.json" 2>"$TMP_DIR/mix_iso.err"; then
  echo "FAIL: mix isolate test unexpectedly exited 0" >&2
  exit 1
fi
# Human mode (jobs 1 for deterministic stdout ordering)
if PION_CACHE_DIR="$CAS_MIX" "$PIONC" test --jobs 1 "$MIX" > "$TMP_DIR/mix_human.out" 2>"$TMP_DIR/mix_human.err"; then
  echo "FAIL: mix human test unexpectedly exited 0" >&2
  exit 1
fi

python3 -S - "$TMP_DIR" <<'PYEOF'
import json, os, sys
td = sys.argv[1]
def rd(name):
    return open(os.path.join(td, name)).read()

jc, jw, ji = rd("mix_cold.json"), rd("mix_warm.json"), rd("mix_iso.json")
assert jc == jw == ji, f"mix JSON mismatch:\ncold={jc}\nwarm={jw}\niso={ji}"
d = json.loads(jw)
assert d["ok"] is False and d["total"] == 7 and d["passed"] == 3 and d["failed"] == 4, d
got = {t["name"]: t["ok"] for t in d["tests"]}
expected = {
    "t0_pass_stdout": True,
    "t1_panic": False,
    "t2_pass_after_panic": True,
    "t3_abort_sigabrt": False,
    "t4_exit42": False,
    "t5_fake_delimiter_fail": False,
    "t6_pass_end": True,
}
assert got == expected, f"unexpected per-test results: {got}"
assert "fallbacks=5 bisects=2" in rd("mix_cold.trace"), rd("mix_cold.trace")
assert "fallbacks=5 bisects=2" in rd("mix_warm.trace"), rd("mix_warm.trace")

# Human output: passing stdout appears ONCE (zero duplication from failed batch!)
# and partial stdout from a crashing test is discarded from the batch (appears
# once from its isolated Phase 3 replay, never duplicated).
ho = rd("mix_human.out")
for tag in ("MIX_PASS_OUT_0", "MIX_PASS_OUT_2", "MIX_PASS_OUT_6"):
    assert ho.count(tag) == 1, f"expected {tag} once in human output, got {ho!r}"
assert ho.count("t_fake") == 1, f"expected crashing test stdout once (Phase 3 only), got {ho!r}"
assert "test batch_mix::t0_pass_stdout ... ok" in ho, ho
assert "test batch_mix::t1_panic ... FAILED" in ho, ho
assert "test batch_mix::t3_abort_sigabrt ... FAILED" in ho, ho
assert "test batch_mix::t4_exit42 ... FAILED" in ho, ho
assert "test batch_mix::t5_fake_delimiter_fail ... FAILED" in ho, ho
assert "test batch_mix::t6_pass_end ... ok" in ho, ho
assert "test result: FAILED. 3 passed; 4 failed" in ho, ho
PYEOF

# (h3) Deterministic interleaved 16-test batching (260 tests, filter selects 258 -> ceil(258/16)=17 units for ANY --jobs)
CHK="$TMP_DIR/batch_chunk"
mkdir -p "$CHK/src"
wf > "$CHK/pion.toml" <<'EOF'
[package]
name = "batch_chunk"
version = "0.1.0"
EOF
wf > "$CHK/src/lib.pion" <<'EOF'
pub fn id(x : Int) -> Int { x }
EOF
python3 -S - "$CHK/src/chunk_test.pion" <<'PYEOF'
import sys
with open(sys.argv[1], "w") as f:
    for i in range(260):
        pfx = "sel" if i < 258 else "skip"
        f.write(f'test "{pfx}_{i:03d}" {{ debug_assert(id({i}) == {i}, "ok") }}\n')
PYEOF
CAS_CHK="$TMP_DIR/cas_chk"
mkdir -p "$CAS_CHK"
e2e_seed_ccver "$CAS_CHK"
PION_CACHE_DIR="$CAS_CHK" "$PIONC" test --jobs 1 --filter sel_ --json "$CHK" > "$TMP_DIR/chk_cold.json"
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_CHK" "$PIONC" test --jobs 1 --filter sel_ --json "$CHK" > "$TMP_DIR/chk_j1.json" 2>"$TMP_DIR/chk_j1.trace"
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_CHK" "$PIONC" test --jobs 4 --filter sel_ --json "$CHK" > "$TMP_DIR/chk_j4.json" 2>"$TMP_DIR/chk_j4.trace"
python3 -S - "$TMP_DIR/chk_j1.json" "$TMP_DIR/chk_j1.trace" "$TMP_DIR/chk_j4.json" "$TMP_DIR/chk_j4.trace" <<'PYEOF'
import json, sys
j1 = open(sys.argv[1]).read()
j4 = open(sys.argv[3]).read()
assert j1 == j4
d = json.loads(j1)
assert d["ok"] is True and d["total"] == 258 and d["passed"] == 258 and d["failed"] == 0, d
t1 = open(sys.argv[2]).read()
t4 = open(sys.argv[4]).read()
assert "units=17 fallbacks=0" in t1, t1
assert "units=17 fallbacks=0" in t4, t4
PYEOF

# (h3b) Large-package batch cap: N > 1024 -> 64 interleaved batches (16..128 tests each) instead of
#       ceil(N/16), for ANY --jobs. 1100 tests -> units=64 (not ceil(1100/16)=69); a filter keeping 1024
#       of them stays on the per-16 rule (ceil(1024/16)=64). One package, compiled once by the cold run.
H3B_T0=$(date +%s)
BCAP="$TMP_DIR/batch_cap"
mkdir -p "$BCAP/src"
wf > "$BCAP/pion.toml" <<'EOF'
[package]
name = "batch_cap"
version = "0.1.0"
EOF
wf > "$BCAP/src/lib.pion" <<'EOF'
pub fn id(x : Int) -> Int { x }
EOF
python3 -S - "$BCAP/src/cap_test.pion" <<'PYEOF'
import sys
with open(sys.argv[1], "w") as f:
    for i in range(1100):
        pfx = "sel" if i < 1024 else "tail"
        f.write(f'test "{pfx}_{i:04d}" {{ debug_assert(id({i}) == {i}, "ok") }}\n')
PYEOF
CAS_BCAP="$TMP_DIR/cas_bcap"
mkdir -p "$CAS_BCAP"
e2e_seed_ccver "$CAS_BCAP"
PION_CACHE_DIR="$CAS_BCAP" "$PIONC" test --jobs 4 --json "$BCAP" > "$TMP_DIR/bcap_cold.json"
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_BCAP" "$PIONC" test --jobs 1 --json "$BCAP" > "$TMP_DIR/bcap_j1.json" 2>"$TMP_DIR/bcap_j1.trace"
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_BCAP" "$PIONC" test --jobs 4 --json "$BCAP" > "$TMP_DIR/bcap_j4.json" 2>"$TMP_DIR/bcap_j4.trace"
PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_BCAP" "$PIONC" test --jobs 4 --filter sel_ --json "$BCAP" > "$TMP_DIR/bcap_sel.json" 2>"$TMP_DIR/bcap_sel.trace"
python3 -S - "$TMP_DIR/bcap_j1.json" "$TMP_DIR/bcap_j1.trace" "$TMP_DIR/bcap_j4.json" "$TMP_DIR/bcap_j4.trace" "$TMP_DIR/bcap_sel.json" "$TMP_DIR/bcap_sel.trace" <<'PYEOF'
import json, sys
def summary(d):
    return {k: d.get(k) for k in ("ok", "total", "passed", "failed")}
j1 = open(sys.argv[1]).read()
j4 = open(sys.argv[3]).read()
assert j1 == j4
d = json.loads(j1)
assert d["ok"] is True and d["total"] == 1100 and d["passed"] == 1100 and d["failed"] == 0, summary(d)
t1 = open(sys.argv[2]).read()
t4 = open(sys.argv[4]).read()
assert "units=64 fallbacks=0" in t1, t1[-2000:]
assert "units=64 fallbacks=0" in t4, t4[-2000:]
s = json.loads(open(sys.argv[5]).read())
assert s["ok"] is True and s["total"] == 1024 and s["passed"] == 1024 and s["failed"] == 0, summary(s)
ts = open(sys.argv[6]).read()
assert "units=64 fallbacks=0" in ts, ts[-2000:]
PYEOF
PION_CACHE_DIR="$CAS_BCAP" python3 -S "$SCRIPT_DIR/schedule.py" "$PIONC" "$BCAP" "$TMP_DIR"
echo "(h3b) large-package batch cap (1100 -> 64 units, 1024 -> 64 units, --jobs 1 == --jobs 4) -> OK ($(( $(date +%s) - H3B_T0 ))s)"

# (h4) Interleaved batch-scoped bisection + --jobs determinism with shared state (70 tests -> 5 batches of 14)
SHD="$TMP_DIR/batch_shard_fb"
mkdir -p "$SHD/src"
wf > "$SHD/pion.toml" <<'EOF'
[package]
name = "batch_shard_fb"
version = "0.1.0"
EOF
wf > "$SHD/src/lib.pion" <<'EOF'
pub let shared_counter : Array[Int] = [0]
pub fn bump() -> Int {
  shared_counter[0] = shared_counter[0] + 1
  shared_counter[0]
}
EOF
python3 -S - "$SHD/src/shard_test.pion" <<'PYEOF'
import sys
with open(sys.argv[1], "w") as f:
    for i in range(70):
        # num_batches = ceil(70/16) = 5, 14 tests per batch (i % 5 == b).
        # Batch 0 (i % 5 == 0): 14 tests all pass, bumping shared_counter 1..14.
        # Batch 3 (i % 5 == 3): i == 68 (last item, pos 13) fails -> O(1) localization:
        # 0..12 pass without re-running, only s_68 runs in isolation -> fallbacks=1, bisects=0.
        if i == 68:
            f.write(f'test "s_{i:02d}" {{ let _ = bump(); debug_assert(1 == 2, "fail_68") }}\n')
        elif i % 5 == 0:
            f.write(f'test "s_{i:02d}" {{ debug_assert(bump() == {i // 5 + 1}, "batch0_{i}") }}\n')
        else:
            f.write(f'test "s_{i:02d}" {{ debug_assert(bump() <= 14, "batch_{i}") }}\n')
PYEOF
CAS_SHD="$TMP_DIR/cas_shd"
mkdir -p "$CAS_SHD"
e2e_seed_ccver "$CAS_SHD"
for J in 1 2 4 8; do
  if PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_SHD" "$PIONC" test --jobs "$J" --json "$SHD" > "$TMP_DIR/shd_j${J}.json" 2>"$TMP_DIR/shd_j${J}.trace"; then
    echo "FAIL: shard fallback test (--jobs $J) unexpectedly exited 0" >&2
    exit 1
  fi
done
python3 -S - "$TMP_DIR" <<'PYEOF'
import json, os, sys
td = sys.argv[1]
j1 = open(os.path.join(td, "shd_j1.json")).read()
for j in (2, 4, 8):
    jj = open(os.path.join(td, f"shd_j{j}.json")).read()
    assert jj == j1, f"--jobs {j} JSON differs from --jobs 1:\n{jj}\nvs\n{j1}"
d = json.loads(j1)
assert d["ok"] is False and d["total"] == 70 and d["passed"] == 69 and d["failed"] == 1, d
failed = [t["name"] for t in d["tests"] if not t["ok"]]
assert failed == ["s_68"], failed
tr8 = open(os.path.join(td, "shd_j8.trace")).read()
assert "units=5 fallbacks=1 bisects=0" in tr8, tr8
PYEOF

# (h5) Early _Exit(0) adversarial test: t0 calls _Exit(0) before t1 fails ->
#      missing completion token triggers isolated fallback, reporting t0=ok, t1=FAIL, exit 1;
#      also verify direct binary `-2` missing-arg guards exit non-zero.
EX0="$TMP_DIR/batch_exit0"
mkdir -p "$EX0/src" "$EX0/csrc"
wf > "$EX0/pion.toml" <<'EOF'
[package]
name = "batch_exit0"
version = "0.1.0"

[link]
c_sources = ["csrc/exit0.c"]
EOF
wf > "$EX0/csrc/exit0.c" <<'EOF'
#include <stdlib.h>
void p91_early_exit0(void) { _Exit(0); }
EOF
wf > "$EX0/src/lib.pion" <<'EOF'
extern "C" fn p91_early_exit0() -> Unit
pub fn early_exit0() -> Unit { unsafe { p91_early_exit0() } }
EOF
wf > "$EX0/src/exit0_test.pion" <<'EOF'
test "t0_early_exit0" {
  early_exit0()
}
test "t1_must_fail" {
  debug_assert(1 == 2, "must fail")
}
test "t2_pass" {
  debug_assert(2 + 2 == 4, "ok")
}
EOF
CAS_EX0="$TMP_DIR/cas_ex0"
mkdir -p "$CAS_EX0"
e2e_seed_ccver "$CAS_EX0"
if PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_EX0" "$PIONC" test --json "$EX0" > "$TMP_DIR/ex0_def.json" 2>"$TMP_DIR/ex0_def.trace"; then
  echo "FAIL: _Exit(0) batch test unexpectedly exited 0 (false green!)" >&2
  exit 1
fi
if PION_CACHE_DIR="$CAS_EX0" "$PIONC" test --isolate --json "$EX0" > "$TMP_DIR/ex0_iso.json" 2>"$TMP_DIR/ex0_iso.err"; then
  echo "FAIL: _Exit(0) isolate test unexpectedly exited 0" >&2
  exit 1
fi
python3 -S - "$TMP_DIR/ex0_def.json" "$TMP_DIR/ex0_iso.json" "$TMP_DIR/ex0_def.trace" "$CAS_EX0/testbin" <<'PYEOF'
import json, os, subprocess, sys
jd = open(sys.argv[1]).read()
ji = open(sys.argv[2]).read()
d = json.loads(jd)
iso = json.loads(ji)
fields = {"isolated_reruns", "isolated_rerun", "batch_fail", "batch_prior_tests", "batch_prior", "batch_error", "isolated_rerun_ms"}
assert all(fields.isdisjoint(row) for row in [iso, *iso["tests"]]), iso
assert d["isolated_reruns"] == 1, d
first = d["tests"][0]
assert first["name"] == "t0_early_exit0" and first["isolated_rerun"] is True, first
assert first["batch_fail"] == "early_exit" and first["batch_prior_tests"] == 0, first
assert first["batch_prior"] == [] and first["batch_error"] == "exited 0 without returning", first
assert "isolated_rerun_ms" not in first, first
assert all(fields.isdisjoint(t) for t in d["tests"][1:]), d
del d["isolated_reruns"]
for key in ("isolated_rerun", "batch_fail", "batch_prior_tests", "batch_prior", "batch_error"):
    del first[key]
assert d == iso, f"_Exit(0) JSON mismatch:\ndef={jd}\niso={ji}"
assert d["ok"] is False and d["total"] == 3 and d["passed"] == 2 and d["failed"] == 1, d
got = {t["name"]: t["ok"] for t in d["tests"]}
assert got == {"t0_early_exit0": True, "t1_must_fail": False, "t2_pass": True}, got
tr = open(sys.argv[3]).read()
assert "fallbacks=3" in tr, tr
tb = sys.argv[4]
bins = [
    os.path.join(tb, f) for f in os.listdir(tb)
    if not f.endswith(".o") and not f.endswith(".ssa") and os.access(os.path.join(tb, f), os.X_OK)
]
assert len(bins) == 1, bins
b = bins[0]
for bad in (["-2"], ["-2", "tok"], ["-2", "tok", "-1", "0"], ["-2", "tok", "2", "-2"]):
    r = subprocess.run([b] + bad, capture_output=True)
    assert r.returncode != 0, f"expected non-zero for {bad}, got 0"
PYEOF
echo "(h) batch runner (interleaved-16/determinism/token-guard/direct CLI) + panic/SIGABRT/exit42/_Exit(0) isolated fallback -> OK"
}
p91_s2_b() {
  python3 -S "$SCRIPT_DIR/pipeline.py" "$PIONC"
}
(
  TMP_DIR="$FIX_DIR/s2"
  mkdir -p "$TMP_DIR"
  e2e_pair p91_s2_a p91_s2_b
)
fi

if shard_has 3; then
p91_s3_a() {
  TMP_DIR="$TMP_DIR/s3a"
  mkdir -p "$TMP_DIR"
# (h6) Deterministic interleaved 16-test batching + O(1) per-test progress token localization:
#      (h6a) 64 tests -> 4 batches of 16; in batch 0 (i % 4 == 0), i == 4 (pos 1)
#            mutates global state and i == 48 (pos 12) asserts clean state:
#            pos 0..11 pass immediately, pos 12 (`ba_48`) runs alone in isolation
#            (passing + emitting stderr contamination warning), and tail [13..15]
#            runs once in a fresh continuation batch -> units=4, passed=64,
#            failed=0, fallbacks=1, bisects=1, byte-identical JSON across --jobs 1/2/4/8.
#      (h6b) 64 tests with real failure at i == 57 (batch 1, pos 14): pos 0..13
#            pass immediately, pos 14 (`bb_57`) and single tail pos 15 (`bb_61`)
#            run in Phase 3 -> units=4, passed=63, failed=1, fallbacks=2, bisects=0,
#            byte-identical JSON across --jobs 1/2/4/8.
#      (h6c) 32 tests -> 2 interleaved batches: index 0 and 1 land in DIFFERENT
#            batches while index 0 and 2 share batch 0 (units=2, fallbacks=0).
#      (h6d) 16 tests in 1 batch with failures at both i == 2 and i == 12:
#            0..1 pass, 2 isolated, continuation [3..15] passes 3..11 and fails at 12,
#            12 isolated, continuation [13..15] passes -> units=1, fallbacks=2, bisects=2.
#      (h6e) N=17 boundary (9/8 two batches) with early _Exit(0) at i == 0 and
#            real failure at i == 4: batch 0 localizes 0, continuation [2..16] localizes 4,
#            continuation [6..16] passes -> units=2, fallbacks=2, bisects=2,
#            non-zero exit, t_00=ok, t_04=FAIL, other 15=ok, --jobs 1 vs 4 identical.
#      Note: in (h6a)/(h6b), trace `units=4` is checked on warm runs j=2,4,8
#      because cold run j=1 executes batch 0 inline during Phase 1 build overlap.
BIS_A="$TMP_DIR/batch_bisect_a"
mkdir -p "$BIS_A/src"
wf > "$BIS_A/pion.toml" <<'EOF'
[package]
name = "batch_bisect_a"
version = "0.1.0"
EOF
wf > "$BIS_A/src/lib.pion" <<'EOF'
pub let shared_flag : Array[Int] = [0]
pub fn set_flag() -> Unit { shared_flag[0] = 1 }
pub fn get_flag() -> Int { shared_flag[0] }
EOF
# Two tests in one batch. The second sees the mutation only when shared.
PAIR="$TMP_DIR/pair"
mkdir -p "$PAIR/src"
cp "$BIS_A/pion.toml" "$PAIR/"
cp "$BIS_A/src/lib.pion" "$PAIR/src/"
wf > "$PAIR/src/pair_test.pion" <<'EOF'
test "mutate" { set_flag() }
test "observe" { debug_assert(get_flag() == 0, "state leaked") }
EOF
"$PIONC" test --json "$PAIR" > "$TMP_DIR/pair.json"
"$PIONC" test --json --timings "$PAIR" > "$TMP_DIR/pair_timed.json"
"$PIONC" test "$PAIR" > "$TMP_DIR/pair.txt"
"$PIONC" test --json --filter mutate "$PAIR" > "$TMP_DIR/clean.json"
python3 -S - "$TMP_DIR" <<'PYEOF'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
for filename in ("pair.json", "pair_timed.json"):
    d = json.loads((root / filename).read_text())
    assert d["ok"] is True and d["isolated_reruns"] == 1, d
    first, second = d["tests"]
    assert first["name"] == "mutate" and "isolated_rerun" not in first, d
    assert second["name"] == "observe" and second["isolated_rerun"] is True, d
    assert second["batch_fail"] == "failed" and second["batch_prior_tests"] == 1, d
    if filename == "pair_timed.json":
        assert type(second["isolated_rerun_ms"]) is int and second["isolated_rerun_ms"] >= 0, d
    else:
        assert all("isolated_rerun_ms" not in t for t in d["tests"]), d
    assert ("duration_us" in second) == (filename == "pair_timed.json"), d
assert "test result: ok. 2 passed; 0 failed; 1 isolated rerun" in (root / "pair.txt").read_text().splitlines()
clean = json.loads((root / "clean.json").read_text())
assert clean["ok"] and "isolated_reruns" not in clean and "isolated_rerun" not in clean["tests"][0], clean
PYEOF

# Three tests share one counter: the third sees the first two's writes only
# in the shared batch. The warning and the JSON name both prior tests in
# order plus the panic line the batch printed; passing tests stay as before.
TRIO="$TMP_DIR/trio"
mkdir -p "$TRIO/src"
wf > "$TRIO/pion.toml" <<'EOF'
[package]
name = "trio"
version = "0.1.0"
EOF
wf > "$TRIO/src/lib.pion" <<'EOF'
pub let hits : Array[Int] = [0]
pub fn hit() -> Unit { hits[0] = hits[0] + 1 }
pub fn count() -> Int { hits[0] }
EOF
wf > "$TRIO/src/trio_test.pion" <<'EOF'
test "first_hit" { hit() }
test "second_hit" { hit() }
test "third_sees_none" (w : World) {
  io_eprintln(w, "diagnostic before the failure")
  if count() != 0 { panic("leaked " + count().to_string() + " hits") }
}
EOF
"$PIONC" test --json "$TRIO" > "$TMP_DIR/trio.json" 2> "$TMP_DIR/trio_json.err"
"$PIONC" test "$TRIO" > "$TMP_DIR/trio.txt" 2> "$TMP_DIR/trio.err"
"$PIONC" test --json --isolate "$TRIO" > "$TMP_DIR/trio_iso.json"
python3 -S - "$TMP_DIR" <<'PYEOF'
import json, pathlib, sys
root = pathlib.Path(sys.argv[1])
d = json.loads((root / "trio.json").read_text())
assert d["ok"] is True and d["isolated_reruns"] == 1, d
a, b, c = d["tests"]
extra = {"isolated_rerun", "batch_fail", "batch_prior_tests", "batch_prior", "batch_error"}
for t, name in ((a, "first_hit"), (b, "second_hit")):
    assert t["name"] == name and t["ok"] is True and extra.isdisjoint(t), d
assert c["isolated_rerun"] is True and c["batch_fail"] == "failed" and c["batch_prior_tests"] == 2, c
assert c["batch_prior"] == ["first_hit", "second_hit"], c
assert c["batch_error"].startswith("pion panic at ") and c["batch_error"].endswith(": leaked 2 hits"), c
assert "\n" not in c["batch_error"] and len(c["batch_error"].encode()) <= 512, c
iso = json.loads((root / "trio_iso.json").read_text())
assert all(extra.isdisjoint(t) for t in iso["tests"]), iso
want = "warning: test trio::third_sees_none failed in shared batch after 2 prior test(s) but passed in isolation (+"
for name in ("trio_json.err", "trio.err"):
    err = (root / name).read_text()
    line = next((l for l in err.splitlines() if l.startswith(want)), None)
    assert line is not None, err
    assert "ms); check for shared mutable global state; batch prior: [first_hit, second_hit]; batch error: pion panic at " in line, line
    assert line.endswith(": leaked 2 hits"), line
assert "test result: ok. 3 passed; 0 failed; 1 isolated rerun" in (root / "trio.txt").read_text().splitlines()
PYEOF

python3 -S - "$BIS_A/src/bisect_a_test.pion" <<'PYEOF'
import sys
with open(sys.argv[1], "w") as f:
    for i in range(64):
        if i == 4:
            f.write(f'test "ba_{i:02d}" {{ set_flag(); debug_assert(get_flag() == 1, "set") }}\n')
        elif i == 48:
            f.write(f'test "ba_{i:02d}" {{ debug_assert(get_flag() == 0, "no_leak") }}\n')
        else:
            f.write(f'test "ba_{i:02d}" {{ debug_assert({i} + 1 == {i + 1}, "ok_{i}") }}\n')
PYEOF
CAS_BISA="$TMP_DIR/cas_bisa"
mkdir -p "$CAS_BISA"
e2e_seed_ccver "$CAS_BISA"
for J in 1 2 4 8; do
  PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_BISA" "$PIONC" test --jobs "$J" --json "$BIS_A" > "$TMP_DIR/bisa_j${J}.json" 2>"$TMP_DIR/bisa_j${J}.trace"
done
python3 -S - "$TMP_DIR" <<'PYEOF'
import json, os, sys
td = sys.argv[1]
j1 = open(os.path.join(td, "bisa_j1.json")).read()
for j in (2, 4, 8):
    jj = open(os.path.join(td, f"bisa_j{j}.json")).read()
    assert jj == j1, f"(h6a) --jobs {j} JSON differs from --jobs 1"
d = json.loads(j1)
t = d["tests"][48]
assert d["isolated_reruns"] == 1 and t["isolated_rerun"] is True, d
assert t["batch_fail"] == "failed" and t["batch_prior_tests"] == 12, t
assert "isolated_rerun_ms" not in t, t
assert d["ok"] is True and d["total"] == 64 and d["passed"] == 64 and d["failed"] == 0, d
# Cold run j=1 executes batch 0 during Phase 1 build overlap; warm runs j=2,4,8 report all 4 units in Phase 2.
for j in (2, 4, 8):
    tr = open(os.path.join(td, f"bisa_j{j}.trace")).read()
    assert "units=4 fallbacks=1 bisects=1" in tr, f"(h6a) --jobs {j} trace mismatch:\n{tr}"
    assert "warning: test batch_bisect_a::ba_48 failed in shared batch after 12 prior test(s) but passed in isolation" in tr, f"(h6a) --jobs {j} missing contamination warning:\n{tr}"
PYEOF

BIS_B="$TMP_DIR/batch_bisect_b"
mkdir -p "$BIS_B/src"
wf > "$BIS_B/pion.toml" <<'EOF'
[package]
name = "batch_bisect_b"
version = "0.1.0"
EOF
wf > "$BIS_B/src/lib.pion" <<'EOF'
pub fn id_b(x : Int) -> Int { x }
EOF
python3 -S - "$BIS_B/src/bisect_b_test.pion" <<'PYEOF'
import sys
with open(sys.argv[1], "w") as f:
    for i in range(64):
        if i == 57:
            f.write(f'test "bb_{i:02d}" {{ debug_assert(id_b(1) == 2, "real_fail_57") }}\n')
        else:
            f.write(f'test "bb_{i:02d}" {{ debug_assert(id_b({i}) == {i}, "ok_{i}") }}\n')
PYEOF
CAS_BISB="$TMP_DIR/cas_bisb"
mkdir -p "$CAS_BISB"
e2e_seed_ccver "$CAS_BISB"
for J in 1 2 4 8; do
  if PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_BISB" "$PIONC" test --jobs "$J" --json "$BIS_B" > "$TMP_DIR/bisb_j${J}.json" 2>"$TMP_DIR/bisb_j${J}.trace"; then
    echo "FAIL: (h6b) --jobs $J unexpectedly exited 0" >&2
    exit 1
  fi
done
python3 -S - "$TMP_DIR" <<'PYEOF'
import json, os, sys
td = sys.argv[1]
j1 = open(os.path.join(td, "bisb_j1.json")).read()
for j in (2, 4, 8):
    jj = open(os.path.join(td, f"bisb_j{j}.json")).read()
    assert jj == j1, f"(h6b) --jobs {j} JSON differs from --jobs 1"
d = json.loads(j1)
assert d["ok"] is False and d["total"] == 64 and d["passed"] == 63 and d["failed"] == 1, d
failed = [t["name"] for t in d["tests"] if not t["ok"]]
assert failed == ["bb_57"], failed
# Cold run j=1 executes batch 0 during Phase 1 build overlap; warm runs j=2,4,8 report all 4 units in Phase 2.
for j in (2, 4, 8):
    tr = open(os.path.join(td, f"bisb_j{j}.trace")).read()
    assert "units=4 fallbacks=2 bisects=0" in tr, f"(h6b) --jobs {j} trace mismatch:\n{tr}"
PYEOF

BIS_C="$TMP_DIR/batch_interleave_c"
mkdir -p "$BIS_C/src"
wf > "$BIS_C/pion.toml" <<'EOF'
[package]
name = "batch_interleave_c"
version = "0.1.0"
EOF
wf > "$BIS_C/src/lib.pion" <<'EOF'
pub let interleave_tag : Array[Int] = [0]
pub fn mark_tag() -> Unit { interleave_tag[0] = 1 }
pub fn read_tag() -> Int { interleave_tag[0] }
EOF
python3 -S - "$BIS_C/src/interleave_test.pion" <<'PYEOF'
import sys
with open(sys.argv[1], "w") as f:
    for i in range(32):
        # 32 tests -> 2 interleaved batches: even (0,2,4,...) and odd (1,3,5,...).
        if i == 0:
            f.write('test "ic_00" { mark_tag(); debug_assert(read_tag() == 1, "set0") }\n')
        elif i == 1:
            f.write('test "ic_01" { debug_assert(read_tag() == 0, "adj_diff_batch") }\n')
        elif i == 2:
            f.write('test "ic_02" { debug_assert(read_tag() == 1, "stride_same_batch") }\n')
        else:
            f.write(f'test "ic_{i:02d}" {{ debug_assert({i} + 1 == {i + 1}, "ok_{i}") }}\n')
PYEOF
CAS_BISC="$TMP_DIR/cas_bisc"
mkdir -p "$CAS_BISC"
e2e_seed_ccver "$CAS_BISC"
PION_CACHE_DIR="$CAS_BISC" "$PIONC" test --jobs 1 --json "$BIS_C" > "$TMP_DIR/bisc_cold.json"
for J in 1 2 4; do
  PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_BISC" "$PIONC" test --jobs "$J" --json "$BIS_C" > "$TMP_DIR/bisc_j${J}.json" 2>"$TMP_DIR/bisc_j${J}.trace"
done
python3 -S - "$TMP_DIR" <<'PYEOF'
import json, os, sys
td = sys.argv[1]
j1 = open(os.path.join(td, "bisc_j1.json")).read()
for j in (2, 4):
    jj = open(os.path.join(td, f"bisc_j{j}.json")).read()
    assert jj == j1, f"(h6c) --jobs {j} JSON differs from --jobs 1"
d = json.loads(j1)
assert d["ok"] is True and d["total"] == 32 and d["passed"] == 32 and d["failed"] == 0, d
for j in (1, 2, 4):
    tr = open(os.path.join(td, f"bisc_j{j}.trace")).read()
    assert "units=2 fallbacks=0 bisects=0" in tr, f"(h6c) --jobs {j} trace mismatch:\n{tr}"
PYEOF

BIS_D="$TMP_DIR/batch_bisect_d"
mkdir -p "$BIS_D/src"
wf > "$BIS_D/pion.toml" <<'EOF'
[package]
name = "batch_bisect_d"
version = "0.1.0"
EOF
wf > "$BIS_D/src/lib.pion" <<'EOF'
pub fn id_d(x : Int) -> Int { x }
EOF
python3 -S - "$BIS_D/src/bisect_d_test.pion" <<'PYEOF'
import sys
with open(sys.argv[1], "w") as f:
    for i in range(16):
        if i == 2 or i == 12:
            f.write(f'test "bd_{i:02d}" {{ debug_assert(id_d(1) == 2, "fail_{i}") }}\n')
        else:
            f.write(f'test "bd_{i:02d}" {{ debug_assert(id_d({i}) == {i}, "ok_{i}") }}\n')
PYEOF
CAS_BISD="$TMP_DIR/cas_bisd"
mkdir -p "$CAS_BISD"
e2e_seed_ccver "$CAS_BISD"
if PION_CACHE_DIR="$CAS_BISD" "$PIONC" test --jobs 1 --json "$BIS_D" > "$TMP_DIR/bisd_cold.json" 2>"$TMP_DIR/bisd_cold.trace"; then
  echo "FAIL: (h6d) cold run unexpectedly exited 0" >&2
  exit 1
fi
for J in 1 2 4; do
  if PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_BISD" "$PIONC" test --jobs "$J" --json "$BIS_D" > "$TMP_DIR/bisd_j${J}.json" 2>"$TMP_DIR/bisd_j${J}.trace"; then
    echo "FAIL: (h6d) --jobs $J unexpectedly exited 0" >&2
    exit 1
  fi
done
python3 -S - "$TMP_DIR" <<'PYEOF'
import json, os, sys
td = sys.argv[1]
j1 = open(os.path.join(td, "bisd_j1.json")).read()
for j in (2, 4):
    jj = open(os.path.join(td, f"bisd_j{j}.json")).read()
    assert jj == j1, f"(h6d) --jobs {j} JSON differs from --jobs 1"
d = json.loads(j1)
assert d["ok"] is False and d["total"] == 16 and d["passed"] == 14 and d["failed"] == 2, d
failed = [t["name"] for t in d["tests"] if not t["ok"]]
assert failed == ["bd_02", "bd_12"], failed
for j in (1, 2, 4):
    tr = open(os.path.join(td, f"bisd_j{j}.trace")).read()
    assert "units=1 fallbacks=2 bisects=2" in tr, f"(h6d) --jobs {j} trace mismatch:\n{tr}"
PYEOF
  python3 -S "$SCRIPT_DIR/split.py" "$PIONC"
}

p91_s3_b() {
  TMP_DIR="$TMP_DIR/s3b"
  mkdir -p "$TMP_DIR"

BIS_E="$TMP_DIR/batch_bisect_e"
mkdir -p "$BIS_E/src" "$BIS_E/csrc"
wf > "$BIS_E/pion.toml" <<'EOF'
[package]
name = "batch_bisect_e"
version = "0.1.0"

[link]
c_sources = ["csrc/exit0_e.c"]
EOF
wf > "$BIS_E/csrc/exit0_e.c" <<'EOF'
#include <stdlib.h>
void p91_bise_exit0(void) { _Exit(0); }
EOF
wf > "$BIS_E/src/lib.pion" <<'EOF'
extern "C" fn p91_bise_exit0() -> Unit
pub fn bise_exit0() -> Unit { unsafe { p91_bise_exit0() } }
pub fn id_e(x : Int) -> Int { x }
EOF
python3 -S - "$BIS_E/src/bisect_e_test.pion" <<'PYEOF'
import sys
with open(sys.argv[1], "w") as f:
    for i in range(17):
        if i == 0:
            f.write('test "t_00" { bise_exit0() }\n')
        elif i == 4:
            f.write('test "t_04" { debug_assert(id_e(1) == 2, "fail_4") }\n')
        else:
            f.write(f'test "t_{i:02d}" {{ debug_assert(id_e({i}) == {i}, "ok_{i}") }}\n')
PYEOF
CAS_BISE="$TMP_DIR/cas_bise"
mkdir -p "$CAS_BISE"
e2e_seed_ccver "$CAS_BISE"
if PION_CACHE_DIR="$CAS_BISE" "$PIONC" test --jobs 1 --json "$BIS_E" > "$TMP_DIR/bise_cold.json" 2>"$TMP_DIR/bise_cold.trace"; then
  echo "FAIL: (h6e) cold run unexpectedly exited 0 (false green!)" >&2
  exit 1
fi
for J in 1 4; do
  if PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_BISE" "$PIONC" test --jobs "$J" --json "$BIS_E" > "$TMP_DIR/bise_j${J}.json" 2>"$TMP_DIR/bise_j${J}.trace"; then
    echo "FAIL: (h6e) --jobs $J unexpectedly exited 0 (false green!)" >&2
    exit 1
  fi
done
python3 -S - "$TMP_DIR" <<'PYEOF'
import json, os, sys
td = sys.argv[1]
j1 = open(os.path.join(td, "bise_j1.json")).read()
j4 = open(os.path.join(td, "bise_j4.json")).read()
assert j4 == j1, f"(h6e) --jobs 4 JSON differs from --jobs 1"
d = json.loads(j1)
t = d["tests"][0]
assert d["isolated_reruns"] == 1 and t["isolated_rerun"] is True, d
assert t["batch_fail"] == "early_exit" and t["batch_prior_tests"] == 0, t
assert "isolated_rerun_ms" not in t, t
assert d["ok"] is False and d["total"] == 17 and d["passed"] == 16 and d["failed"] == 1, d
got = {t["name"]: t["ok"] for t in d["tests"]}
assert got["t_00"] is True and got["t_04"] is False, got
failed = [t["name"] for t in d["tests"] if not t["ok"]]
assert failed == ["t_04"], failed
for j in (1, 4):
    tr = open(os.path.join(td, f"bise_j{j}.trace")).read()
    assert "units=2 fallbacks=2 bisects=2" in tr, f"(h6e) --jobs {j} trace mismatch:\n{tr}"
    assert "warning: test batch_bisect_e::t_00 exited 0 early in shared batch (first test) without returning" in tr, f"(h6e) --jobs {j} missing warning:\n{tr}"
    assert "shared mutable global state" not in tr, f"(h6e) --jobs {j} false global-state warning:\n{tr}"
PYEOF

# (h6f) All-fail 16-test batch: circuit breaker trips after 1 continuation round
#       (m=0 on initial batch -> continuation [1..15] fails at local m=0 ->
#        remaining tail [2..15] routes straight to Phase 3 parallel isolation).
BIS_F="$TMP_DIR/batch_allfail_f"
mkdir -p "$BIS_F/src"
wf > "$BIS_F/pion.toml" <<'EOF'
[package]
name = "batch_allfail_f"
version = "0.1.0"
EOF
wf > "$BIS_F/src/lib.pion" <<'EOF'
pub fn id_f(x : Int) -> Int { x }
EOF
python3 -S - "$BIS_F/src/allfail_test.pion" <<'PYEOF'
import sys
with open(sys.argv[1], "w") as f:
    for i in range(16):
        f.write(f'test "af_{i:02d}" {{ debug_assert(id_f({i}) == -1, "allfail_{i}") }}\n')
PYEOF
CAS_BISF="$TMP_DIR/cas_bisf"
mkdir -p "$CAS_BISF"
e2e_seed_ccver "$CAS_BISF"
if PION_CACHE_DIR="$CAS_BISF" "$PIONC" test --jobs 1 --json "$BIS_F" > "$TMP_DIR/bisf_cold.json" 2>"$TMP_DIR/bisf_cold.trace"; then
  echo "FAIL: (h6f) cold run unexpectedly exited 0" >&2
  exit 1
fi
for J in 1 4; do
  if PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_BISF" "$PIONC" test --jobs "$J" --json "$BIS_F" > "$TMP_DIR/bisf_j${J}.json" 2>"$TMP_DIR/bisf_j${J}.trace"; then
    echo "FAIL: (h6f) --jobs $J unexpectedly exited 0" >&2
    exit 1
  fi
done
python3 -S - "$TMP_DIR" <<'PYEOF'
import json, os, sys
td = sys.argv[1]
j1 = open(os.path.join(td, "bisf_j1.json")).read()
j4 = open(os.path.join(td, "bisf_j4.json")).read()
assert j4 == j1, f"(h6f) --jobs 4 JSON differs from --jobs 1"
d = json.loads(j1)
assert d["ok"] is False and d["total"] == 16 and d["passed"] == 0 and d["failed"] == 16, d
for j in (1, 4):
    tr = open(os.path.join(td, f"bisf_j{j}.trace")).read()
    assert "units=1 fallbacks=16 bisects=1" in tr, f"(h6f) --jobs {j} circuit breaker failed:\n{tr}"
PYEOF

# (h6g) No-trailing-newline stdout at m > 0 before early _Exit(0) & crash:
#       preserves stdout without token leakage, and emits accurate early-exit-0
#       warning at m=2 without falsely blaming shared mutable global state.
BIS_G="$TMP_DIR/batch_nonl_g"
mkdir -p "$BIS_G/src" "$BIS_G/csrc"
wf > "$BIS_G/pion.toml" <<'EOF'
[package]
name = "batch_nonl_g"
version = "0.1.0"

[link]
c_sources = ["csrc/nonl_g.c"]
EOF
wf > "$BIS_G/csrc/nonl_g.c" <<'EOF'
#include <stdio.h>
#include <stdlib.h>
void p91_g_print_nonl_1(void) { printf("NO_NL_M1"); }
void p91_g_print_nonl_3(void) { printf("NO_NL_M3"); }
void p91_g_exit0(void) { _Exit(0); }
EOF
wf > "$BIS_G/src/lib.pion" <<'EOF'
extern "C" fn p91_g_print_nonl_1() -> Unit
extern "C" fn p91_g_print_nonl_3() -> Unit
extern "C" fn p91_g_exit0() -> Unit
pub fn g_print_nonl_1() -> Unit { unsafe { p91_g_print_nonl_1() } }
pub fn g_print_nonl_3() -> Unit { unsafe { p91_g_print_nonl_3() } }
pub fn g_exit0() -> Unit { unsafe { p91_g_exit0() } }
EOF
wf > "$BIS_G/src/nonl_test.pion" <<'EOF'
test "t0_pass" { debug_assert(1 == 1, "ok0") }
test "t1_nonl_pass" { g_print_nonl_1() }
test "t2_exit0_m2" { g_exit0() }
test "t3_nonl_pass" { g_print_nonl_3() }
test "t4_fail" { debug_assert(1 == 2, "fail4") }
EOF
CAS_BISG="$TMP_DIR/cas_bisg"
mkdir -p "$CAS_BISG"
e2e_seed_ccver "$CAS_BISG"
if PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_BISG" "$PIONC" test --jobs 1 "$BIS_G" > "$TMP_DIR/bisg_human.out" 2>"$TMP_DIR/bisg_human.err"; then
  echo "FAIL: (h6g) human run unexpectedly exited 0" >&2
  exit 1
fi
if PION_CACHE_DIR="$CAS_BISG" "$PIONC" test --jobs 1 --json "$BIS_G" > "$TMP_DIR/bisg.json" 2>"$TMP_DIR/bisg.err"; then
  echo "FAIL: (h6g) JSON run unexpectedly exited 0" >&2
  exit 1
fi
python3 -S - "$TMP_DIR" <<'PYEOF'
import json, os, sys
td = sys.argv[1]
d = json.loads(open(os.path.join(td, "bisg.json")).read())
assert d["ok"] is False and d["total"] == 5 and d["passed"] == 4 and d["failed"] == 1, d
failed = [t["name"] for t in d["tests"] if not t["ok"]]
assert failed == ["t4_fail"], failed
ho = open(os.path.join(td, "bisg_human.out")).read()
assert ho.count("NO_NL_M1") == 1, repr(ho)
assert ho.count("NO_NL_M3") == 1, repr(ho)
assert "__PION_BATCH_DONE_" not in ho, repr(ho)
he = open(os.path.join(td, "bisg_human.err")).read()
assert "warning: test batch_nonl_g::t2_exit0_m2 exited 0 early in shared batch after 2 prior test(s) without returning" in he, he
assert "shared mutable global state" not in he, he
PYEOF

# (h6h) Teardown crash (atexit exits 9 after all K tests complete and emit
#       all K+1 tokens): runner conservatively isolates all K tests and catches
#       the failing test (never false green).
BIS_H="$TMP_DIR/batch_teardown_h"
mkdir -p "$BIS_H/src" "$BIS_H/csrc"
wf > "$BIS_H/pion.toml" <<'EOF'
[package]
name = "batch_teardown_h"
version = "0.1.0"

[link]
c_sources = ["csrc/teardown_h.c"]
EOF
wf > "$BIS_H/csrc/teardown_h.c" <<'EOF'
#include <stdlib.h>
static void p91_h_atexit_fail(void) { _Exit(9); }
void p91_h_arm_teardown_crash(void) { atexit(p91_h_atexit_fail); }
EOF
wf > "$BIS_H/src/lib.pion" <<'EOF'
extern "C" fn p91_h_arm_teardown_crash() -> Unit
pub fn h_arm_teardown_crash() -> Unit { unsafe { p91_h_arm_teardown_crash() } }
EOF
wf > "$BIS_H/src/teardown_test.pion" <<'EOF'
test "th_0" { debug_assert(1 == 1, "ok0") }
test "th_1" { debug_assert(2 == 2, "ok1") }
test "th_2_teardown_crash" { h_arm_teardown_crash() }
test "th_3" { debug_assert(3 == 3, "ok3") }
EOF
CAS_BISH="$TMP_DIR/cas_bish"
mkdir -p "$CAS_BISH"
e2e_seed_ccver "$CAS_BISH"
if PION_CACHE_DIR="$CAS_BISH" "$PIONC" test --jobs 1 --json "$BIS_H" > "$TMP_DIR/bish_cold.json" 2>"$TMP_DIR/bish_cold.trace"; then
  echo "FAIL: (h6h) teardown crash unexpectedly exited 0 (false green!)" >&2
  exit 1
fi
if PION_CAS_TRACE=1 PION_CACHE_DIR="$CAS_BISH" "$PIONC" test --jobs 4 --json "$BIS_H" > "$TMP_DIR/bish_warm.json" 2>"$TMP_DIR/bish_warm.trace"; then
  echo "FAIL: (h6h) warm teardown crash unexpectedly exited 0 (false green!)" >&2
  exit 1
fi
python3 -S - "$TMP_DIR" <<'PYEOF'
import json, os, sys
td = sys.argv[1]
jc = open(os.path.join(td, "bish_cold.json")).read()
jw = open(os.path.join(td, "bish_warm.json")).read()
assert jc == jw, f"(h6h) JSON mismatch:\n{jc}\nvs\n{jw}"
d = json.loads(jw)
assert d["ok"] is False and d["total"] == 4 and d["passed"] == 3 and d["failed"] == 1, d
failed = [t["name"] for t in d["tests"] if not t["ok"]]
assert failed == ["th_2_teardown_crash"], failed
tr = open(os.path.join(td, "bish_warm.trace")).read()
assert "units=1 fallbacks=4 bisects=0" in tr, tr
# The three passes are marked, and the batch is named once.
assert d["isolated_reruns"] == 3 and all(t.get("batch_fail") == "exit" for t in d["tests"] if t["ok"]), d
assert tr.count("warning:") == 1 and "failed at exit after all its 4 test(s) completed" in tr, tr
PYEOF
python3 -S "$SCRIPT_DIR/exit_rerun.py" "$PIONC"
echo "(h6) deterministic interleaved 16-test batching + O(1) progress-token localization (h6a-h6h) -> OK"

# (h7) O(1) $__pion_test_fns dispatch table: 64-test package batch, --filter,
#      --isolate, direct -1 / out-of-bounds rejection, and failure localization.
TBL_PKG="$TMP_DIR/fn_table_64"
mkdir -p "$TBL_PKG/src"
wf > "$TBL_PKG/pion.toml" <<'EOF'
[package]
name = "fn_table_64"
version = "0.1.0"
EOF
python3 -S - "$TBL_PKG/src/lib.pion" <<'PYEOF'
import sys
lines = ['pub fn twice(x : Int) -> Int { x * 2 }']
for i in range(64):
    lines.append(f'test "case_{i:02d}" {{ if twice({i}) != {i * 2} {{ panic() }} }}')
with open(sys.argv[1], "w") as f:
    f.write("\n".join(lines) + "\n")
PYEOF
CAS_TBL="$TMP_DIR/cas_tbl64"
mkdir -p "$CAS_TBL"
e2e_seed_ccver "$CAS_TBL"
PION_CACHE_DIR="$CAS_TBL" "$PIONC" test --release --jobs 4 --json "$TBL_PKG" > "$TMP_DIR/tbl64_all.json"
PION_CACHE_DIR="$CAS_TBL" "$PIONC" test --release --jobs 4 --filter case_63 --json "$TBL_PKG" > "$TMP_DIR/tbl64_flt.json"
PION_CACHE_DIR="$CAS_TBL" "$PIONC" test --release --jobs 4 --isolate --filter case_0 --json "$TBL_PKG" > "$TMP_DIR/tbl64_iso.json"
python3 -S - "$TMP_DIR" "$CAS_TBL" <<'PYEOF'
import json, os, subprocess, sys
td, cas = sys.argv[1:3]
d_all = json.load(open(os.path.join(td, "tbl64_all.json")))
assert d_all["ok"] is True and d_all["total"] == 64 and d_all["passed"] == 64 and d_all["failed"] == 0, d_all
d_flt = json.load(open(os.path.join(td, "tbl64_flt.json")))
assert d_flt["ok"] is True and d_flt["total"] == 1 and d_flt["passed"] == 1, d_flt
d_iso = json.load(open(os.path.join(td, "tbl64_iso.json")))
assert d_iso["ok"] is True and d_iso["total"] == 10 and d_iso["passed"] == 10, d_iso

# Find the cached test binary and exercise direct -1, token -1, and OOB rejection
tb_dir = os.path.join(cas, "testbin")
bins = []
for f in os.listdir(tb_dir):
    p = os.path.join(tb_dir, f)
    if not os.path.isfile(p) or ".tmp." in f:
        continue
    if sys.platform == "win32":
        if f.endswith(".exe"):
            bins.append(p)
    else:
        if not f.endswith((".o", ".ssa", ".meta", ".lock")) and os.access(p, os.X_OK):
            bins.append(p)
assert len(bins) == 1, bins
tbin = bins[0]
assert subprocess.run([tbin, "-1"], capture_output=True).returncode == 0
p_tok = subprocess.run([tbin, "-2", "TOK64", "-1"], capture_output=True, text=True)
assert p_tok.returncode == 0 and p_tok.stdout.strip() == "TOK64", (p_tok.returncode, p_tok.stdout)
for bad in ["-3", "64", "999999"]:
    p_bad = subprocess.run([tbin, bad], capture_output=True)
    assert p_bad.returncode == 1, f"expected rc=1 for OOB index {bad}, got {p_bad.returncode}"
PYEOF
echo 'test "case_64_boom" { panic() }' >> "$TBL_PKG/src/lib.pion"
if PION_CACHE_DIR="$CAS_TBL" "$PIONC" test --release --jobs 4 --json "$TBL_PKG" > "$TMP_DIR/tbl64_fail.json" 2>/dev/null; then
  echo "FAIL: (h7) expected case_64_boom failure" >&2
  exit 1
fi
python3 -S - "$TMP_DIR/tbl64_fail.json" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] is False and d["total"] == 65 and d["passed"] == 64 and d["failed"] == 1, d
failed = [t["name"] for t in d["tests"] if not t["ok"]]
assert failed == ["case_64_boom"], failed
PYEOF
echo "(h7) O(1) \$__pion_test_fns dispatch table (64 tests, -1, token, OOB, fail) -> OK"
  python3 -S "$SCRIPT_DIR/leftover.py" "$PIONC"
  python3 -S "$SCRIPT_DIR/run_jobs.py" "$PIONC"
}
(
  TMP_DIR="$FIX_DIR/s3"
  mkdir -p "$TMP_DIR"
  e2e_pair p91_s3_a p91_s3_b
)
fi

if shard_has 4; then
p91_s4_a() {
  TMP_DIR="$TMP_DIR/s4a"
  mkdir -p "$TMP_DIR"
# ---------------------------------------------------------------------------
# (i) Multi-package -p / --exclude, same-workspace dir coalescing, parallel fmt
# ---------------------------------------------------------------------------
PAR_WS="$TMP_DIR/par_ws"
mkdir -p "$PAR_WS/core/src" "$PAR_WS/alpha/src" "$PAR_WS/beta/src" "$PAR_WS/gamma/src"
wf > "$PAR_WS/pion.toml" <<'EOF'
[workspace]
members = ["core", "alpha", "beta", "gamma"]
EOF
wf > "$PAR_WS/core/pion.toml" <<'EOF'
[package]
name = "core"
version = "0.1.0"
EOF
wf > "$PAR_WS/core/src/lib.pion" <<'EOF'
pub fn base_val() -> Int { 10 }
test "core_ok" { if base_val() != 10 { panic() } }
EOF
wf > "$PAR_WS/alpha/pion.toml" <<'EOF'
[package]
name = "alpha"
version = "0.1.0"
[dependencies]
core = { path = "../core" }
EOF
wf > "$PAR_WS/alpha/src/lib.pion" <<'EOF'
import "core"
pub fn a_val() -> Int { core::base_val() + 1 }
test "alpha_ok" { if a_val() != 11 { panic() } }
EOF
wf > "$PAR_WS/beta/pion.toml" <<'EOF'
[package]
name = "beta"
version = "0.1.0"
[dependencies]
core = { path = "../core" }
EOF
wf > "$PAR_WS/beta/src/lib.pion" <<'EOF'
import "core"
pub fn b_val() -> Int { core::base_val() + 2 }
test "beta_boom" { panic("beta must not run when excluded") }
EOF
wf > "$PAR_WS/gamma/pion.toml" <<'EOF'
[package]
name = "gamma"
version = "0.1.0"
[dependencies]
core = { path = "../core" }
EOF
wf > "$PAR_WS/gamma/src/lib.pion" <<'EOF'
import "core"
pub fn g_val() -> Int { core::base_val() + 3 }
test "gamma_ok" { if g_val() != 13 { panic() } }
EOF

# Second workspace for cross-workspace CLI order & broken-sibling isolation tests
OTHER_WS="$TMP_DIR/other_ws"
mkdir -p "$OTHER_WS/ext/src"
wf > "$OTHER_WS/pion.toml" <<'EOF'
[workspace]
members = ["ext"]
EOF
wf > "$OTHER_WS/ext/pion.toml" <<'EOF'
[package]
name = "ext"
version = "0.1.0"
EOF
wf > "$OTHER_WS/ext/src/lib.pion" <<'EOF'
test "ext_ok" { if 7 != 7 { panic() } }
EOF

# Third workspace with a broken sibling (missing path dep) to prove coalesced
# member loading never expands unrelated siblings
BROKEN_WS="$TMP_DIR/broken_sib_ws"
mkdir -p "$BROKEN_WS/a/src" "$BROKEN_WS/b/src" "$BROKEN_WS/broken_c/src"
wf > "$BROKEN_WS/pion.toml" <<'EOF'
[workspace]
members = ["a", "b", "broken_c"]
EOF
wf > "$BROKEN_WS/a/pion.toml" <<'EOF'
[package]
name = "a"
version = "0.1.0"
EOF
wf > "$BROKEN_WS/a/src/lib.pion" <<'EOF'
pub fn av() -> Int { 1 }
test "a_ok" { if av() != 1 { panic() } }
EOF
wf > "$BROKEN_WS/b/pion.toml" <<'EOF'
[package]
name = "b"
version = "0.1.0"
[dependencies]
a = { path = "../a" }
EOF
wf > "$BROKEN_WS/b/src/lib.pion" <<'EOF'
import "a"
test "b_ok" { if a::av() != 1 { panic() } }
EOF
wf > "$BROKEN_WS/broken_c/pion.toml" <<'EOF'
[package]
name = "broken_c"
version = "0.1.0"
[dependencies]
missing_dep = { path = "../does_not_exist" }
EOF
wf > "$BROKEN_WS/broken_c/src/lib.pion" <<'EOF'
test "c_never" { panic() }
EOF

CAS_PAR="$TMP_DIR/cas_par_ws"
mkdir -p "$CAS_PAR"
e2e_seed_ccver "$CAS_PAR"
# 1. Repeatable -p / --package + --exclude subtraction
PION_CACHE_DIR="$CAS_PAR" "$PIONC" test --jobs 4 --json -p alpha -p gamma "$PAR_WS" > "$TMP_DIR/par_multi_p.json"
PION_CACHE_DIR="$CAS_PAR" "$PIONC" test --jobs 4 --json --exclude beta "$PAR_WS" > "$TMP_DIR/par_excl.json"
PION_CACHE_DIR="$CAS_PAR" "$PIONC" test --jobs 4 --json -p alpha -p beta --exclude beta "$PAR_WS" > "$TMP_DIR/par_p_excl.json"
# 2. Same-workspace member dir coalescing (reverse CLI order + --jobs 1 vs --jobs 4 parity + single [cas-ws] load)
PION_CACHE_DIR="$CAS_PAR" PION_CAS_TRACE=1 "$PIONC" test --jobs 4 --json "$PAR_WS/gamma" "$PAR_WS/alpha" > "$TMP_DIR/par_coal_j4.json" 2> "$TMP_DIR/par_coal_j4.trace"
PION_CACHE_DIR="$CAS_PAR" "$PIONC" test --jobs 1 --json "$PAR_WS/gamma" "$PAR_WS/alpha" > "$TMP_DIR/par_coal_j1.json"
cmp "$TMP_DIR/par_coal_j1.json" "$TMP_DIR/par_coal_j4.json"
# 2b. Coalesced member dirs with --deps includes transitive local deps without unrelated siblings
PION_CACHE_DIR="$CAS_PAR" "$PIONC" test --jobs 4 --deps --json "$PAR_WS/gamma" "$PAR_WS/alpha" > "$TMP_DIR/par_coal_deps.json"
# 2c. Broken sibling isolation (same-workspace pair AND cross-workspace pair) + multi-dir with -p dedup
PION_CACHE_DIR="$CAS_PAR" PION_CAS_TRACE=1 "$PIONC" test --jobs 4 --json "$BROKEN_WS/a" "$BROKEN_WS/b" > "$TMP_DIR/par_bsib_ab.json" 2> "$TMP_DIR/par_bsib_ab.trace"
PION_CACHE_DIR="$CAS_PAR" "$PIONC" test --jobs 4 --json "$BROKEN_WS/a" "$OTHER_WS/ext" > "$TMP_DIR/par_bsib_cross.json"
PION_CACHE_DIR="$CAS_PAR" PION_CAS_TRACE=1 "$PIONC" test --jobs 4 --json -p a "$BROKEN_WS/a" "$BROKEN_WS/b" > "$TMP_DIR/par_p_dedup.json" 2> "$TMP_DIR/par_p_dedup.trace"
# 2d. CLI slot order preservation: cross-ws member+member, cross-ws member+root, single-group member+root (JSON & text), and -p dep
PION_CACHE_DIR="$CAS_PAR" PION_CAS_TRACE=1 "$PIONC" test --jobs 4 --json "$PAR_WS/gamma" "$OTHER_WS/ext" "$PAR_WS/alpha" > "$TMP_DIR/par_xws_order.json" 2> "$TMP_DIR/par_xws_order.trace"
PION_CACHE_DIR="$CAS_PAR" "$PIONC" test --jobs 4 --json --exclude beta "$PAR_WS/gamma" "$OTHER_WS/ext" "$PAR_WS" > "$TMP_DIR/par_xws_mix.json"
PION_CACHE_DIR="$CAS_PAR" "$PIONC" test --jobs 4 --json --exclude beta "$PAR_WS/gamma" "$PAR_WS" > "$TMP_DIR/par_single_mix.json"
PION_CACHE_DIR="$CAS_PAR" "$PIONC" test --jobs 4 --exclude beta "$PAR_WS/gamma" "$PAR_WS" > "$TMP_DIR/par_single_mix.txt"
PION_CACHE_DIR="$CAS_PAR" "$PIONC" test --jobs 4 --json -p a -p ext "$BROKEN_WS/b" "$OTHER_WS/ext" > "$TMP_DIR/par_xws_pdep.json"

# 2d2. Text vs --json must have identical execution count & exit code on interleaved -p w/a v/x w/b
ONCE_WS="$TMP_DIR/once_ws"
mkdir -p "$ONCE_WS/a/src" "$ONCE_WS/b/src"
wf > "$ONCE_WS/pion.toml" <<'EOF'
[workspace]
members = ["a", "b"]
EOF
wf > "$ONCE_WS/a/pion.toml" <<'EOF'
[package]
name = "a"
version = "0.1.0"
EOF
wf > "$ONCE_WS/a/src/lib.pion" <<EOF
extern "C" fn c_fopen(p : Ptr, m : Ptr) -> Ptr = "fopen"
extern "C" fn c_fputc(c : Int, f : Ptr) -> Int = "fputc"
extern "C" fn c_fclose(f : Ptr) -> Int = "fclose"
pub fn a_id() -> Int { 1 }
test "a_once" {
  let f = unsafe { c_fopen("$TMP_DIR/a_once.cnt".as_cstr(), "a".as_cstr()) }
  if !ptr_is_null(f) {
    let _ = unsafe { c_fputc(88, f) }
    let _ = unsafe { c_fclose(f) }
  }
}
EOF
wf > "$ONCE_WS/b/pion.toml" <<'EOF'
[package]
name = "b"
version = "0.1.0"
[dependencies]
a = { path = "../a" }
EOF
wf > "$ONCE_WS/b/src/lib.pion" <<'EOF'
import "a"
test "b_ok" { if a::a_id() != 1 { panic() } }
EOF
rm -f "$TMP_DIR/a_once.cnt"
PION_CACHE_DIR="$CAS_PAR" PION_CAS_TRACE=1 "$PIONC" test --isolate --jobs 1 -p a "$ONCE_WS/a" "$OTHER_WS/ext" "$ONCE_WS/b" > "$TMP_DIR/par_once_txt.out" 2> "$TMP_DIR/par_once_txt.trace"
ONCE_CNT_TXT="$(wc -c < "$TMP_DIR/a_once.cnt" | tr -d ' ')"
rm -f "$TMP_DIR/a_once.cnt"
PION_CACHE_DIR="$CAS_PAR" PION_CAS_TRACE=1 "$PIONC" test --isolate --jobs 1 --json -p a "$ONCE_WS/a" "$OTHER_WS/ext" "$ONCE_WS/b" > "$TMP_DIR/par_once_json.out" 2> "$TMP_DIR/par_once_json.trace"
ONCE_CNT_JSON="$(wc -c < "$TMP_DIR/a_once.cnt" | tr -d ' ')"
if [ "$ONCE_CNT_TXT" != "1" ] || [ "$ONCE_CNT_JSON" != "1" ]; then
  echo "FAIL: (i) text vs --json execution count diverged! txt=$ONCE_CNT_TXT json=$ONCE_CNT_JSON" >&2
  exit 1
fi

# 2e. Cross-root human-readable mode preserves live test stdout
OUT_PKG="$TMP_DIR/out_stdout_pkg"
mkdir -p "$OUT_PKG/src"
wf > "$OUT_PKG/pion.toml" <<'EOF'
[package]
name = "out_pkg"
version = "0.1.0"
EOF
wf > "$OUT_PKG/src/lib.pion" <<'EOF'
extern "C" fn c_puts(s : Ptr) -> Int = "puts"
test "prints_marker" {
  let _ = unsafe { c_puts("review-marker-stdout".as_cstr()) }
}
EOF
PION_CACHE_DIR="$CAS_PAR" "$PIONC" test --jobs 4 "$OUT_PKG" "$OTHER_WS/ext" > "$TMP_DIR/par_human_out.txt"

# 2f. Cross-lockfile shared dep must NOT be deduplicated across distinct roots (both first+second and second+first fail)
if command -v git >/dev/null 2>&1; then
  XLOCK_DIR="$TMP_DIR/xlock_test"
  mkdir -p "$XLOCK_DIR/leaf_repo/src" "$XLOCK_DIR/shared/src" "$XLOCK_DIR/first/src" "$XLOCK_DIR/second/src"
  wf > "$XLOCK_DIR/leaf_repo/pion.toml" <<'EOF'
[package]
name = "leaf"
version = "0.1.0"
EOF
  printf 'pub fn ver() -> Int { 1 }\n' > "$XLOCK_DIR/leaf_repo/src/lib.pion"
  git -C "$XLOCK_DIR/leaf_repo" init -q -b main
  git -C "$XLOCK_DIR/leaf_repo" config user.email "test@example.com"
  git -C "$XLOCK_DIR/leaf_repo" config user.name "Test"
  git -C "$XLOCK_DIR/leaf_repo" add .
  git -C "$XLOCK_DIR/leaf_repo" commit -q -m "v1"
  LEAF_URL="file://$XLOCK_DIR/leaf_repo"

  wf > "$XLOCK_DIR/shared/pion.toml" <<EOF
[package]
name = "shared"
version = "0.1.0"
[dependencies]
leaf = { git = "$LEAF_URL", branch = "main" }
EOF
  wf > "$XLOCK_DIR/shared/src/lib.pion" <<'EOF'
import "leaf"
pub fn check_v() -> Int { leaf::ver() }
test "shared_contract" {
  if check_v() != 1 { panic("leaf v2 mismatch") }
}
EOF
  wf > "$XLOCK_DIR/first/pion.toml" <<'EOF'
[package]
name = "first"
version = "0.1.0"
[dependencies]
shared = { path = "../shared" }
EOF
  wf > "$XLOCK_DIR/first/src/lib.pion" <<'EOF'
import "shared"
test "first_ok" { if shared::check_v() != 1 { panic() } }
EOF
  wf > "$XLOCK_DIR/second/pion.toml" <<'EOF'
[package]
name = "second"
version = "0.1.0"
[dependencies]
shared = { path = "../shared" }
EOF
  wf > "$XLOCK_DIR/second/src/lib.pion" <<'EOF'
import "shared"
test "second_ok" { if shared::check_v() != 2 { panic() } }
EOF
  PION_CACHE_DIR="$CAS_PAR" "$PIONC" fetch "$XLOCK_DIR/first" >/dev/null
  printf 'pub fn ver() -> Int { 2 }\n' > "$XLOCK_DIR/leaf_repo/src/lib.pion"
  git -C "$XLOCK_DIR/leaf_repo" add .
  git -C "$XLOCK_DIR/leaf_repo" commit -q -m "v2"
  PION_CACHE_DIR="$CAS_PAR" "$PIONC" fetch "$XLOCK_DIR/second" >/dev/null
  set +e
  PION_CACHE_DIR="$CAS_PAR" "$PIONC" test --locked --deps --json "$XLOCK_DIR/first" "$XLOCK_DIR/second" > "$TMP_DIR/xlock_fs.json"
  RC_FS=$?
  PION_CACHE_DIR="$CAS_PAR" "$PIONC" test --locked --deps --json "$XLOCK_DIR/second" "$XLOCK_DIR/first" > "$TMP_DIR/xlock_sf.json"
  RC_SF=$?
  set -e
  if [ "$RC_FS" -eq 0 ] || [ "$RC_SF" -eq 0 ]; then
    echo "FAIL: (i) cross-lockfile shared failure was swallowed! rc_fs=$RC_FS rc_sf=$RC_SF" >&2
    exit 1
  fi
fi

# 3. Unknown --exclude / -p fails immediately before building/running
if PION_CACHE_DIR="$CAS_PAR" "$PIONC" test --json --exclude typo_pkg "$PAR_WS" > "$TMP_DIR/par_bad_excl.json" 2>/dev/null; then
  echo "FAIL: (i) unknown --exclude should fail" >&2
  exit 1
fi
wf > "$TMP_DIR/bare_excl.pion" <<'EOF'
test "bare_ok" { if 1 != 1 { panic() } }
EOF
if "$PIONC" test --json --exclude core "$TMP_DIR/bare_excl.pion" > "$TMP_DIR/par_bare_excl.json" 2>/dev/null; then
  echo "FAIL: (i) --exclude on bare .pion should fail" >&2
  exit 1
fi
python3 -S - "$TMP_DIR" <<'PYEOF'
import json, os, sys
td = sys.argv[1]
d_mp = json.load(open(os.path.join(td, "par_multi_p.json")))
assert d_mp["ok"] is True and d_mp["packages"] == ["alpha", "gamma"] and d_mp["total"] == 2 and d_mp["deps_skipped"] == 0, d_mp
d_ex = json.load(open(os.path.join(td, "par_excl.json")))
assert d_ex["ok"] is True and d_ex["packages"] == ["core", "alpha", "gamma"] and d_ex["total"] == 3, d_ex
d_pe = json.load(open(os.path.join(td, "par_p_excl.json")))
assert d_pe["ok"] is True and d_pe["packages"] == ["alpha"] and d_pe["total"] == 1, d_pe
d_coal = json.load(open(os.path.join(td, "par_coal_j4.json")))
assert d_coal["ok"] is True and d_coal["packages"] == ["gamma", "alpha"] and d_coal["total"] == 2 and d_coal["deps_skipped"] == 1, d_coal
d_cdeps = json.load(open(os.path.join(td, "par_coal_deps.json")))
assert d_cdeps["ok"] is True and d_cdeps["packages"] == ["core", "gamma", "alpha"] and d_cdeps["total"] == 3 and d_cdeps["deps_skipped"] == 0, d_cdeps
ws_loads = [l for l in open(os.path.join(td, "par_coal_j4.trace")) if l.startswith("[cas-ws] load=")]
test_loads = [l for l in open(os.path.join(td, "par_coal_j4.trace")) if l.startswith("[test] load=")]
assert len(ws_loads) == 1 and len(test_loads) == 1, (ws_loads, test_loads)

d_bsib_ab = json.load(open(os.path.join(td, "par_bsib_ab.json")))
assert d_bsib_ab["ok"] is True and d_bsib_ab["packages"] == ["a", "b"] and d_bsib_ab["total"] == 2, d_bsib_ab
bsib_loads = [l for l in open(os.path.join(td, "par_bsib_ab.trace")) if l.startswith("[cas-ws] load=")]
assert len(bsib_loads) == 1, bsib_loads
d_bsib_cross = json.load(open(os.path.join(td, "par_bsib_cross.json")))
assert d_bsib_cross["ok"] is True and d_bsib_cross["packages"] == ["a", "ext"] and d_bsib_cross["total"] == 2, d_bsib_cross
d_p_dedup = json.load(open(os.path.join(td, "par_p_dedup.json")))
assert d_p_dedup["ok"] is True and d_p_dedup["packages"] == ["a"] and d_p_dedup["total"] == 1, d_p_dedup
p_dedup_loads = [l for l in open(os.path.join(td, "par_p_dedup.trace")) if l.startswith("[cas-ws] load=")]
assert len(p_dedup_loads) == 1, p_dedup_loads

d_xws = json.load(open(os.path.join(td, "par_xws_order.json")))
assert d_xws["ok"] is True and d_xws["packages"] == ["gamma", "ext", "alpha"], d_xws
assert [t["pkg"] for t in d_xws["tests"]] == ["gamma", "ext", "alpha"], d_xws
xws_loads = [l for l in open(os.path.join(td, "par_xws_order.trace")) if l.startswith("[cas-ws] load=")]
assert len(xws_loads) == 2, f"expected 2 workspace loads (1 per workspace), got {xws_loads}"

d_mix = json.load(open(os.path.join(td, "par_xws_mix.json")))
assert d_mix["ok"] is True and d_mix["packages"] == ["gamma", "ext", "core", "alpha"], d_mix
d_smix = json.load(open(os.path.join(td, "par_single_mix.json")))
assert d_smix["ok"] is True and d_smix["packages"] == ["gamma", "core", "alpha"], d_smix
smix_txt = open(os.path.join(td, "par_single_mix.txt")).read()
assert smix_txt.index("gamma::gamma_ok") < smix_txt.index("core::core_ok") < smix_txt.index("alpha::alpha_ok"), smix_txt
d_pdep = json.load(open(os.path.join(td, "par_xws_pdep.json")))
assert d_pdep["ok"] is True and d_pdep["packages"] == ["a", "ext"], d_pdep
d_once = json.load(open(os.path.join(td, "par_once_json.out")))
assert d_once["ok"] is True and d_once["packages"] == ["a"] and d_once["total"] == 1, d_once
once_txt_loads = [l for l in open(os.path.join(td, "par_once_txt.trace")) if l.startswith("[cas-ws] load=")]
once_json_loads = [l for l in open(os.path.join(td, "par_once_json.trace")) if l.startswith("[cas-ws] load=")]
assert len(once_txt_loads) == 2 and len(once_json_loads) == 2, (once_txt_loads, once_json_loads)

human_txt = open(os.path.join(td, "par_human_out.txt")).read()
assert "review-marker-stdout" in human_txt, human_txt
assert "out_pkg::prints_marker" in human_txt and "ext::ext_ok" in human_txt, human_txt

if os.path.exists(os.path.join(td, "xlock_fs.json")):
    d_fs = json.load(open(os.path.join(td, "xlock_fs.json")))
    d_sf = json.load(open(os.path.join(td, "xlock_sf.json")))
    assert d_fs.get("ok") is False and d_fs.get("failed") == 1, d_fs
    assert d_sf.get("ok") is False and d_sf.get("failed") == 1, d_sf

d_bad = json.load(open(os.path.join(td, "par_bad_excl.json")))
assert d_bad["ok"] is False and "typo_pkg" in d_bad["error"], d_bad
d_bare = json.load(open(os.path.join(td, "par_bare_excl.json")))
assert d_bare["ok"] is False and "--exclude needs a pion.toml workspace" in d_bare["error"], d_bare
PYEOF
}

p91_s4_fmt() {
# 4. Parallel pionc fmt --check & in-place fmt (--jobs 1 vs --jobs 4 deterministic parity + symlink preservation + --jobs 1 fail-fast)
FMT_DIR="$TMP_DIR/par_fmt"
mkdir -p "$FMT_DIR"
for k in 1 2 3 4 5 6 7 8; do
  if [ $((k % 2)) -eq 0 ]; then
    printf '///|\npub fn f0%s(x : Int) -> Int {\n      x + 1\n}\n' "$k" > "$FMT_DIR/f0$k.pion"
  else
    printf '///|\npub fn f0%s(x : Int) -> Int {\n  x + 1\n}\n' "$k" > "$FMT_DIR/f0$k.pion"
  fi
done
set +e
"$PIONC" fmt --check --json --jobs 1 "$FMT_DIR" > "$TMP_DIR/fmt_j1.json"
RC_FMT1=$?
"$PIONC" fmt --check --json --jobs 4 "$FMT_DIR" > "$TMP_DIR/fmt_j4.json"
RC_FMT4=$?
set -e
if [ "$RC_FMT1" -ne 1 ] || [ "$RC_FMT4" -ne 1 ]; then
  echo "FAIL: (i) expected fmt --check rc=1, got j1=$RC_FMT1 j4=$RC_FMT4" >&2
  exit 1
fi
cmp "$TMP_DIR/fmt_j1.json" "$TMP_DIR/fmt_j4.json"
"$PIONC" fmt --jobs 4 "$FMT_DIR"
"$PIONC" fmt --check --json --jobs 4 "$FMT_DIR" > "$TMP_DIR/fmt_clean.json"

# Keep a clean CRLF checkout byte-identical, including under parallel checks.
EOL_DIR="$TMP_DIR/fmt_eol"
mkdir -p "$EOL_DIR"
printf 'fn f() -> Int {\r\n  1\r\n}\r\n' > "$TMP_DIR/expected_crlf"
printf 'fn f() -> Int {\n  1\n}\n' > "$TMP_DIR/expected_lf"
for k in 1 2 3 4; do
  cp "$TMP_DIR/expected_crlf" "$EOL_DIR/$k.pion"
done
for jobs in 1 4; do
  "$PIONC" fmt --check --json --jobs "$jobs" "$EOL_DIR" > "$TMP_DIR/eol.json"
  python3 -S -c 'import json, sys; assert json.load(sys.stdin)["ok"] is True' < "$TMP_DIR/eol.json"
done
"$PIONC" fmt "$EOL_DIR"
for k in 1 2 3 4; do
  cmp "$TMP_DIR/expected_crlf" "$EOL_DIR/$k.pion"
done

printf 'fn f() -> Int {\r\n1  \r\n}\r\n' > "$EOL_DIR/crlf.pion"
printf 'fn f() -> Int {\r\n  1\n}\r\n' > "$EOL_DIR/lf.pion"
for ending in crlf lf; do
  file="$EOL_DIR/$ending.pion"
  rc=0
  "$PIONC" fmt --check "$file" || rc=$?
  if [ "$rc" -ne 1 ]; then
    echo "FAIL: fmt --check $file expected exit 1, got $rc" >&2
    exit 1
  fi
  "$PIONC" fmt "$file"
  cmp "$TMP_DIR/expected_$ending" "$file"
  "$PIONC" fmt --check "$file"
done

python3 -S - "$TMP_DIR" "$FMT_DIR" "$PIONC" <<'PYEOF'
import json, os, subprocess, sys
td, fd, pionc = sys.argv[1:4]
d_dirty = json.load(open(os.path.join(td, "fmt_j4.json")))
assert d_dirty["ok"] is False and len(d_dirty["unformatted"]) == 4, d_dirty
d_clean = json.load(open(os.path.join(td, "fmt_clean.json")))
assert d_clean["ok"] is True and d_clean["unformatted"] == [], d_clean
leftovers = [f for f in os.listdir(fd) if ".tmp." in f]
assert leftovers == [], f"unexpected temp files: {leftovers}"

# Symlink preservation under parallel fmt --jobs 4 (target + symlink + extra file to ensure true concurrency)
if hasattr(os, "symlink") and sys.platform != "win32":
    for r in range(5):
        sdir = os.path.join(td, f"fmt_sym_{r}")
        os.makedirs(sdir, exist_ok=True)
        tgt = os.path.join(sdir, "target.pion")
        lnk = os.path.join(sdir, "link.pion")
        ext = os.path.join(sdir, "other.pion")
        with open(tgt, "w") as f:
            f.write("///|\npub fn s(x : Int) -> Int {\n      x + 1\n}\n")
        with open(ext, "w") as f:
            f.write("///|\npub fn o(x : Int) -> Int {\n      x + 2\n}\n")
        os.symlink(tgt, lnk)
        p = subprocess.run([pionc, "fmt", "--jobs", "4", tgt, lnk, ext], capture_output=True, text=True)
        assert p.returncode == 0, (p.returncode, p.stderr)
        assert os.path.islink(lnk), f"round {r}: parallel fmt replaced symlink with regular file!"
        assert os.path.realpath(lnk) == os.path.realpath(tgt)
        p2 = subprocess.run([pionc, "fmt", "--check", "--jobs", "4", tgt, lnk, ext], capture_output=True, text=True)
        assert p2.returncode == 0, (p2.returncode, p2.stdout, p2.stderr)

# Serial fmt --jobs 1 must stop on first write error without modifying subsequent files
# (including when arg 1 is a symlink to arg 3 across failing arg 2)
if sys.platform != "win32":
    ff_dir = os.path.join(td, "fmt_failfast")
    os.makedirs(ff_dir, exist_ok=True)
    long_f = os.path.join(ff_dir, ("a" * 240) + ".pion")
    next_f = os.path.join(ff_dir, "second.pion")
    dirty_src = "///|\npub fn ff(x : Int) -> Int {\n      x + 1\n}\n"
    with open(long_f, "w") as f:
        f.write(dirty_src)
    with open(next_f, "w") as f:
        f.write(dirty_src)
    p = subprocess.run([pionc, "fmt", "--jobs", "1", long_f, next_f], capture_output=True, text=True)
    assert p.returncode != 0, (p.returncode, p.stdout, p.stderr)
    assert open(next_f).read() == dirty_src, "fmt --jobs 1 modified second file after first write error!"

    if hasattr(os, "symlink"):
        ff_sym = os.path.join(td, "fmt_failfast_sym")
        os.makedirs(ff_sym, exist_ok=True)
        sym_tgt = os.path.join(ff_sym, "target.pion")
        sym_lnk = os.path.join(ff_sym, "link.pion")
        sym_long = os.path.join(ff_sym, ("b" * 240) + ".pion")
        with open(sym_tgt, "w") as f:
            f.write(dirty_src)
        with open(sym_long, "w") as f:
            f.write(dirty_src)
        os.symlink(sym_tgt, sym_lnk)
        p2 = subprocess.run([pionc, "fmt", "--jobs", "1", sym_lnk, sym_long, sym_tgt], capture_output=True, text=True)
        assert p2.returncode != 0, (p2.returncode, p2.stdout, p2.stderr)
        assert open(sym_tgt).read() == dirty_src, "fmt --jobs 1 reordered target.pion ahead of failing arg 2!"

# 5. --jobs 1 actual execution order across interleaved workspaces (cold, warm, mixed CAS hit/miss)
#    and text-mode continuation vs JSON single-doc error on mid-list compile failure
ord_root = os.path.join(td, "par_exec_order")
ord_w = os.path.join(ord_root, "w")
ord_v = os.path.join(ord_root, "v")
ord_log = os.path.join(ord_root, "exec.log").replace("\\", "/")
os.makedirs(os.path.join(ord_w, "a", "src"), exist_ok=True)
os.makedirs(os.path.join(ord_w, "c", "src"), exist_ok=True)
os.makedirs(os.path.join(ord_v, "x", "src"), exist_ok=True)
open(os.path.join(ord_w, "pion.toml"), "w").write('[workspace]\nmembers = ["a", "c"]\n')
open(os.path.join(ord_v, "pion.toml"), "w").write('[workspace]\nmembers = ["x"]\n')
def write_order_pkg(pdir, name, tag, extra=""):
    open(os.path.join(pdir, "pion.toml"), "w").write(f'[package]\nname = "{name}"\nversion = "0.1.0"\n')
    open(os.path.join(pdir, "src", "main.pion"), "w").write(
        'extern "C" fn c_fopen(p : Ptr, m : Ptr) -> Ptr = "fopen"\n'
        'extern "C" fn c_fputs(s : Ptr, f : Ptr) -> Int = "fputs"\n'
        'extern "C" fn c_fclose(f : Ptr) -> Int = "fclose"\n'
        f'test "{name}_order" {{\n'
        f'  let f = unsafe {{ c_fopen(str_data_ptr("{ord_log}"), str_data_ptr("a")) }}\n'
        f'  let _ = unsafe {{ c_fputs(str_data_ptr("{tag}\\n"), f) }}\n'
        '  let _ = unsafe { c_fclose(f) }\n'
        f'  {extra}debug_assert(true, "ok")\n'
        '}\n'
    )
write_order_pkg(os.path.join(ord_w, "c"), "c", "c")
write_order_pkg(os.path.join(ord_v, "x"), "x", "x")
write_order_pkg(os.path.join(ord_w, "a"), "a", "a")

ord_cas = os.path.join(td, "cas_par_order")
os.makedirs(ord_cas, exist_ok=True)
ord_env = dict(os.environ, PION_CACHE_DIR=ord_cas)

# (a) Cold text mode: actual execution order must be c, x, a
if os.path.exists(ord_log):
    os.remove(ord_log)
p_cold = subprocess.run(
    [pionc, "test", "--jobs", "1", "--isolate", os.path.join(ord_w, "c"), os.path.join(ord_v, "x"), os.path.join(ord_w, "a")],
    capture_output=True, text=True, env=ord_env,
)
assert p_cold.returncode == 0, (p_cold.returncode, p_cold.stdout, p_cold.stderr)
assert open(ord_log).read() == "c\nx\na\n", f"cold text exec order wrong: {open(ord_log).read()!r}"
assert p_cold.stdout.index("c::c_order") < p_cold.stdout.index("x::x_order") < p_cold.stdout.index("a::a_order"), p_cold.stdout

# (b) Warm JSON mode: actual execution order must still be c, x, a
os.remove(ord_log)
p_warm = subprocess.run(
    [pionc, "test", "--json", "--jobs", "1", "--isolate", os.path.join(ord_w, "c"), os.path.join(ord_v, "x"), os.path.join(ord_w, "a")],
    capture_output=True, text=True, env=ord_env,
)
assert p_warm.returncode == 0, (p_warm.returncode, p_warm.stdout, p_warm.stderr)
assert open(ord_log).read() == "c\nx\na\n", f"warm json exec order wrong: {open(ord_log).read()!r}"
d_warm = json.loads(p_warm.stdout)
assert d_warm["ok"] is True and d_warm["packages"] == ["c", "x", "a"], d_warm

# (c) Mixed CAS hit/miss (c & a HIT, x MISS): --jobs 1 must NOT run x ahead of c
write_order_pkg(os.path.join(ord_v, "x"), "x", "x", "let _n = 1 + 1\n  ")
os.remove(ord_log)
p_mix = subprocess.run(
    [pionc, "test", "--jobs", "1", "--isolate", os.path.join(ord_w, "c"), os.path.join(ord_v, "x"), os.path.join(ord_w, "a")],
    capture_output=True, text=True, env=ord_env,
)
assert p_mix.returncode == 0, (p_mix.returncode, p_mix.stdout, p_mix.stderr)
assert open(ord_log).read() == "c\nx\na\n", f"mixed hit/miss exec order wrong: {open(ord_log).read()!r}"

# (d) Mid-list independent root compile failure: text mode runs & reports c and x, rc=1; JSON emits single error doc, rc=1
mid_bad = os.path.join(ord_root, "broken")
os.makedirs(os.path.join(mid_bad, "src"), exist_ok=True)
open(os.path.join(mid_bad, "pion.toml"), "w").write('[package]\nname = "broken"\nversion = "0.1.0"\n')
open(os.path.join(mid_bad, "src", "main.pion"), "w").write('test "bad" { let _ = no_such_symbol_p91() }\n')

os.remove(ord_log)
p_mid_txt = subprocess.run(
    [pionc, "test", "--jobs", "1", "--isolate", os.path.join(ord_w, "c"), mid_bad, os.path.join(ord_v, "x")],
    capture_output=True, text=True, env=ord_env,
)
assert p_mid_txt.returncode == 1, (p_mid_txt.returncode, p_mid_txt.stdout, p_mid_txt.stderr)
assert open(ord_log).read() == "c\nx\n", f"mid-broken text exec order wrong: {open(ord_log).read()!r}"
assert "c::c_order ... ok" in p_mid_txt.stdout and "x::x_order ... ok" in p_mid_txt.stdout, p_mid_txt.stdout
assert "2 passed; 0 failed" in p_mid_txt.stdout, p_mid_txt.stdout
assert "no_such_symbol_p91" in p_mid_txt.stderr, p_mid_txt.stderr

p_mid_json = subprocess.run(
    [pionc, "test", "--json", "--jobs", "1", "--isolate", os.path.join(ord_w, "c"), mid_bad, os.path.join(ord_v, "x")],
    capture_output=True, text=True, env=ord_env,
)
assert p_mid_json.returncode == 1, (p_mid_json.returncode, p_mid_json.stdout, p_mid_json.stderr)
d_mid = json.loads(p_mid_json.stdout)
assert d_mid.get("ok") is False or "diagnostics" in d_mid, d_mid

# (e) Mid-list independent root link failure: text mode still runs & reports c and x (--jobs 1 and --jobs 4), rc=1
mid_link_bad = os.path.join(ord_root, "broken_link")
os.makedirs(os.path.join(mid_link_bad, "src"), exist_ok=True)
open(os.path.join(mid_link_bad, "pion.toml"), "w").write('[package]\nname = "broken_link"\nversion = "0.1.0"\n')
open(os.path.join(mid_link_bad, "src", "main.pion"), "w").write(
    'extern "C" fn p91_missing_link_sym_xyz() -> Int = "p91_missing_link_sym_xyz"\n'
    'test "link_bad" { debug_assert(unsafe { p91_missing_link_sym_xyz() } == 0, "x") }\n'
)
for jarg in ("1", "4"):
    if os.path.exists(ord_log):
        os.remove(ord_log)
    p_lk = subprocess.run(
        [pionc, "test", "--jobs", jarg, "--isolate", os.path.join(ord_w, "c"), mid_link_bad, os.path.join(ord_v, "x")],
        capture_output=True, text=True, env=ord_env,
    )
    assert p_lk.returncode == 1, (jarg, p_lk.returncode, p_lk.stdout, p_lk.stderr)
    assert "c::c_order ... ok" in p_lk.stdout and "x::x_order ... ok" in p_lk.stdout, (jarg, p_lk.stdout)
    assert "2 passed; 0 failed" in p_lk.stdout, (jarg, p_lk.stdout)
    if jarg == "1":
        assert open(ord_log).read() == "c\nx\n", open(ord_log).read()

# (f) Default batch failure with --jobs 1 must finish cfirst's isolated tail BEFORE running x
cfirst = os.path.join(ord_root, "cfirst")
os.makedirs(os.path.join(cfirst, "src"), exist_ok=True)
open(os.path.join(cfirst, "pion.toml"), "w").write('[package]\nname = "cfirst"\nversion = "0.1.0"\n')
open(os.path.join(cfirst, "src", "main.pion"), "w").write(
    'extern "C" fn c_fopen(p : Ptr, m : Ptr) -> Ptr = "fopen"\n'
    'extern "C" fn c_fputs(s : Ptr, f : Ptr) -> Int = "fputs"\n'
    'extern "C" fn c_fclose(f : Ptr) -> Int = "fclose"\n'
    'test "t1_fail" { panic("boom_first") }\n'
    'test "t2_append" {\n'
    f'  let f = unsafe {{ c_fopen(str_data_ptr("{ord_log}"), str_data_ptr("a")) }}\n'
    '  let _ = unsafe { c_fputs(str_data_ptr("c\\n"), f) }\n'
    '  let _ = unsafe { c_fclose(f) }\n'
    '}\n'
)
os.remove(ord_log)
p_cf = subprocess.run(
    [pionc, "test", "--jobs", "1", cfirst, os.path.join(ord_v, "x")],
    capture_output=True, text=True, env=ord_env,
)
assert p_cf.returncode == 1, (p_cf.returncode, p_cf.stdout, p_cf.stderr)
assert open(ord_log).read() == "c\nx\n", f"default batch fallback ran x before cfirst tail: {open(ord_log).read()!r}"

# (g) Unknown -p/--exclude must still fail BEFORE running tests even when another root fails to load
bad_load = os.path.join(ord_root, "bad_load")
os.makedirs(os.path.join(bad_load, "src"), exist_ok=True)
open(os.path.join(bad_load, "pion.toml"), "w").write(
    '[package]\nname = "bad_load"\nversion = "0.1.0"\n[dependencies]\nmissing_dep = { path = "../does_not_exist_p91" }\n'
)
open(os.path.join(bad_load, "src", "main.pion"), "w").write('pub fn f() -> Int { 1 }\n')
if os.path.exists(ord_log):
    os.remove(ord_log)
p_bl = subprocess.run(
    [pionc, "test", "--jobs", "1", "--exclude", "typo_pkg_p91", os.path.join(ord_w, "c"), bad_load, os.path.join(ord_v, "x")],
    capture_output=True, text=True, env=ord_env,
)
assert p_bl.returncode == 1, (p_bl.returncode, p_bl.stdout, p_bl.stderr)
assert "typo_pkg_p91" in p_bl.stderr, p_bl.stderr
assert not os.path.exists(ord_log), f"unknown --exclude with bad_load still executed tests: {open(ord_log).read()!r}"
PYEOF
echo "(i) Multi-package -p/--exclude, coalescing (broken sibling/order/dedup/xlock/stdout/mid-broken) & parallel fmt (symlink-safe/fail-fast) -> OK"
}

p91_s4_j() {
# (j) Unified build+run work-stealing pool (zero Phase 1/2 barrier):
#     Verify with a deterministic POSIX FIFO (zero sleep) that `fast_multi`'s
#     SECOND batch `u1` (not just `u0`) executes and unlocks `slow_link`'s link
#     BEFORE `slow_link` finishes building under `--jobs 4`; also verify
#     partial-cache + link-failure parity between `--jobs 1` and `--jobs 4`.
python3 -S - "$PIONC" "$TMP_DIR" <<'PYEOF'
import json, os, select, shutil, stat, subprocess, sys, time

pionc, tmp_dir = sys.argv[1], sys.argv[2]
ws = os.path.join(tmp_dir, "ws_unified_pool")
fast_dir = os.path.join(ws, "fast_multi")
slow_dir = os.path.join(ws, "slow_link")
bad_dir = os.path.join(ws, "bad_link")
for d in (
    os.path.join(fast_dir, "src"),
    os.path.join(slow_dir, "src"),
    os.path.join(slow_dir, "slow_link_gate"),
    os.path.join(bad_dir, "src"),
):
    os.makedirs(d, exist_ok=True)

open(os.path.join(ws, "pion.toml"), "w").write(
    '[workspace]\nmembers = ["fast_multi", "slow_link"]\n'
)
open(os.path.join(fast_dir, "pion.toml"), "w").write(
    '[package]\nname = "fast_multi"\nversion = "0.1.0"\n'
)
open(os.path.join(slow_dir, "pion.toml"), "w").write(
    '[package]\nname = "slow_link"\nversion = "0.1.0"\n\n[link]\nsearch_paths = ["slow_link_gate"]\n'
)

fifo_path = os.path.join(tmp_dir, "u1_ready.fifo")
os.mkfifo(fifo_path)

# 18 tests -> ceil(18/16) = 2 interleaved batches:
#   u0 = even indices 0,2,4,...,16
#   u1 = odd indices  1,3,5,...,17
# Test index 1 (in u1!) opens `fifo_path` for write when P91_U1_FIFO is set,
# unblocking `slow_link`'s linker wrapper.
lines = [
    'extern "C" fn c_fopen(path : Ptr, mode : Ptr) -> Ptr = "fopen"',
    'extern "C" fn c_fputs(s : Ptr, f : Ptr) -> Int = "fputs"',
    'extern "C" fn c_fclose(f : Ptr) -> Int = "fclose"',
    'extern "C" fn c_getenv(name : Ptr) -> Ptr = "getenv"',
    'pub fn id(x : Int) -> Int { x }',
]
for i in range(18):
    if i == 1:
        lines.append(
            f'test "fm_{i:02d}" {{\n'
            '  let p = unsafe { c_getenv(str_data_ptr("P91_U1_FIFO")) }\n'
            '  if !ptr_is_null(p) {\n'
            '    let f = unsafe { c_fopen(p, str_data_ptr("w")) }\n'
            '    if !ptr_is_null(f) {\n'
            '      let _ = unsafe { c_fputs(str_data_ptr("u1_ok\\n"), f) }\n'
            '      let _ = unsafe { c_fclose(f) }\n'
            '    }\n'
            '  }\n'
            '  debug_assert(id(1) == 1, "fm_01")\n'
            '}\n'
        )
    else:
        lines.append(f'test "fm_{i:02d}" {{ debug_assert(id({i}) == {i}, "fm_{i:02d}") }}')
open(os.path.join(fast_dir, "src", "lib.pion"), "w").write("\n".join(lines) + "\n")
open(os.path.join(slow_dir, "src", "lib.pion"), "w").write(
    'pub fn s() -> Int { 7 }\ntest "slow_ok" { debug_assert(s() == 7, "slow_ok") }\n'
)

real_cc = os.environ.get("CC") or shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")
assert real_cc, "no C compiler found"
gate_cc = os.path.join(tmp_dir, "gate_cc.sh")
open(gate_cc, "w").write(
    "#!/bin/sh\n"
    "set -eu\n"
    'if [ "${1:-}" = "--version" ]; then exec "$REAL_CC" --version; fi\n'
    'case "$*" in\n'
    '  *slow_link_gate*)\n'
    '    python3 -S - "$P91_U1_FIFO" <<\'PY\'\n'
    'import errno, os, select, sys, time\n'
    'fifo = sys.argv[1]\n'
    'fd = os.open(fifo, os.O_RDWR | os.O_NONBLOCK)\n'
    'buf = b""\n'
    'deadline = time.monotonic() + 10.0\n'
    'try:\n'
    '    while b"u1_ok" not in buf:\n'
    '        rem = deadline - time.monotonic()\n'
    '        if rem <= 0:\n'
    '            sys.stderr.write("TIMEOUT waiting for fast_multi u1 to run before slow_link link\\n")\n'
    '            sys.exit(42)\n'
    '        r, _, _ = select.select([fd], [], [], min(0.1, rem))\n'
    '        if r:\n'
    '            try:\n'
    '                ch = os.read(fd, 64)\n'
    '                if ch: buf += ch\n'
    '            except OSError as e:\n'
    '                if e.errno not in (errno.EAGAIN, errno.EWOULDBLOCK): raise\n'
    'finally:\n'
    '    os.close(fd)\n'
    'PY\n'
    '    ;;\n'
    'esac\n'
    'exec "$REAL_CC" "$@"\n'
)
os.chmod(gate_cc, 0o755)

cas_u = os.path.join(tmp_dir, "cas_unified")
os.makedirs(cas_u, exist_ok=True)
env_u = dict(os.environ)
env_u["PION_CACHE_DIR"] = cas_u
env_u["REAL_CC"] = real_cc
env_u["CC"] = gate_cc
env_u["P91_U1_FIFO"] = fifo_path
env_u["PION_CAS_TRACE"] = "1"
# Note: on macOS ARM64 default direct ld64 bypasses CC when no frameworks/flags
# are present; pass `-Wl,-L,...` via search_paths? Direct apple ld handles
# search_paths via CC fallback only when non-empty! Check `drv_use_direct_apple_ld`:
# `opts.search_paths.length() == 0` is required for direct apple ld, so
# `search_paths = ["slow_link_gate"]` reliably routes through `$CC` on macOS & Linux!
p = subprocess.run(
    [pionc, "test", "--jobs", "4", "--json", ws],
    capture_output=True, text=True, env=env_u, timeout=30,
)
assert p.returncode == 0, f"unified pool FIFO overlap failed rc={p.returncode}\nstdout={p.stdout}\nstderr={p.stderr}"
d = json.loads(p.stdout)
assert d["ok"] is True and d["total"] == 19 and d["passed"] == 19 and d["failed"] == 0, d
assert "bins built=2" in p.stderr and "units=1 fallbacks=0" in p.stderr, p.stderr
# Each freshly built binary ran its u0 inline while the other build was still
# going (fast_multi u0 + slow_link u0); fast_multi u1 is the one pooled unit.
assert "units=1 fallbacks=0 bisects=0 overlapped=2" in p.stderr, p.stderr
# Several packages: one `[test] pkg=` line per package with its planned units.
assert "[test] pkg=fast_multi tests=18 units=2\n" in p.stderr, p.stderr
assert "[test] pkg=slow_link tests=1 units=1\n" in p.stderr, p.stderr

# Verify partial-cache + link-failure determinism (--jobs 1 vs --jobs 4)
open(os.path.join(bad_dir, "pion.toml"), "w").write(
    '[package]\nname = "bad_link"\nversion = "0.1.0"\n'
)
open(os.path.join(bad_dir, "src", "lib.pion"), "w").write(
    'extern "C" fn p91_intentionally_missing_link_sym_xyz() -> Int\n'
    'test "bad_t" { debug_assert(unsafe { p91_intentionally_missing_link_sym_xyz() } == 0, "bad") }\n'
)
open(os.path.join(ws, "pion.toml"), "w").write(
    '[workspace]\nmembers = ["fast_multi", "bad_link", "slow_link"]\n'
)
env_clean = dict(os.environ)
env_clean["PION_CACHE_DIR"] = cas_u
env_clean.pop("P91_U1_FIFO", None)
# fast_multi & slow_link are cached in cas_u; bad_link fails link
p_j1_json = subprocess.run([pionc, "test", "--jobs", "1", "--json", ws], capture_output=True, text=True, env=env_clean)
p_j4_json = subprocess.run([pionc, "test", "--jobs", "4", "--json", ws], capture_output=True, text=True, env=env_clean)
assert p_j1_json.returncode == 1 and p_j4_json.returncode == 1, (p_j1_json.returncode, p_j4_json.returncode)
assert json.loads(p_j1_json.stdout)["ok"] is False and json.loads(p_j4_json.stdout)["ok"] is False
assert p_j1_json.stdout == p_j4_json.stdout, (p_j1_json.stdout, p_j4_json.stdout)
p_j4_txt = subprocess.run([pionc, "test", "--jobs", "4", ws], capture_output=True, text=True, env=env_clean)
assert p_j4_txt.returncode == 1, p_j4_txt.stdout + p_j4_txt.stderr
assert "19 passed; 0 failed" in p_j4_txt.stdout, p_j4_txt.stdout
PYEOF
echo "(j) unified build+run pool FIFO u1-before-sibling-link overlap + partial-cache link-fail parity -> OK"
}

p91_s4_k() {
# (k) Parallel failure output attribution in text and --json modes (#100)
python3 -S - "$PIONC" "$TMP_DIR" <<'PYEOF'
import json, os, subprocess, sys

pionc, tmp_dir = sys.argv[1], sys.argv[2]
ws = os.path.join(tmp_dir, "fail_attr_ws")
os.makedirs(os.path.join(ws, "src"), exist_ok=True)
open(os.path.join(ws, "pion.toml"), "w").write(
    '[package]\nname = "fail_attr"\nversion = "0.1.0"\n'
)
open(os.path.join(ws, "src", "lib.pion"), "w").write(
    'pub fn ok_val() -> Int { 1 }\n'
    'test "pass_first" { debug_assert(ok_val() == 1, "ok") }\n'
    'test "fail_alpha" { panic("ATTR_PANIC_ALPHA_111") }\n'
    'test "pass_mid" { debug_assert(ok_val() == 1, "ok") }\n'
    'test "fail_beta" { panic("ATTR_PANIC_BETA_222") }\n'
    'test "fail_gamma" { panic("ATTR_PANIC_GAMMA_333") }\n'
    'test "pass_last" { debug_assert(ok_val() == 1, "ok") }\n'
)
cas = os.path.join(tmp_dir, "cas_fail_attr")
os.makedirs(cas, exist_ok=True)
env = dict(os.environ)
env["PION_CACHE_DIR"] = cas

modes = [
    ("j1", ["--jobs", "1"]),
    ("j4", ["--jobs", "4"]),
    ("iso", ["--isolate", "--jobs", "4"]),
]
json_outs = {}
for label, flags in modes:
    p = subprocess.run([pionc, "test", "--json"] + flags + [ws], capture_output=True, text=True, env=env)
    assert p.returncode == 1, (label, p.returncode, p.stdout, p.stderr)
    assert p.stderr == "", f"{label} --json leaked stderr: {p.stderr!r}"
    json_outs[label] = p.stdout

assert json_outs["j1"] == json_outs["j4"] == json_outs["iso"], (
    f"JSON mismatch across modes:\nj1={json_outs['j1']}\nj4={json_outs['j4']}\niso={json_outs['iso']}"
)
rep = json.loads(json_outs["j4"])
assert rep["ok"] is False and rep["passed"] == 3 and rep["failed"] == 3, rep
by_name = {t["name"]: t for t in rep["tests"]}
for ok_name in ("pass_first", "pass_mid", "pass_last"):
    assert by_name[ok_name]["ok"] is True
    assert "output" not in by_name[ok_name], by_name[ok_name]

expected_markers = {
    "fail_alpha": "ATTR_PANIC_ALPHA_111",
    "fail_beta": "ATTR_PANIC_BETA_222",
    "fail_gamma": "ATTR_PANIC_GAMMA_333",
}
for fname, marker in expected_markers.items():
    t = by_name[fname]
    assert t["ok"] is False and "output" in t, t
    assert marker in t["output"], (fname, t["output"])
    for other_name, other_marker in expected_markers.items():
        if other_name != fname:
            assert other_marker not in t["output"], (fname, other_marker, t["output"])

txt_outs = {}
for label, flags in modes:
    p = subprocess.run([pionc, "test"] + flags + [ws], capture_output=True, text=True, env=env)
    assert p.returncode == 1, (label, p.returncode, p.stdout, p.stderr)
    assert p.stderr == "", f"{label} text mode leaked raw stderr: {p.stderr!r}"
    txt_outs[label] = p.stdout
    for fname, marker in expected_markers.items():
        hdr = f"test fail_attr::{fname} ... FAILED\n--- fail_attr::{fname} output ---\n"
        pos = p.stdout.find(hdr)
        assert pos >= 0, f"{label} missing attributed header {hdr!r} in:\n{p.stdout}"
        block = p.stdout[pos + len(hdr):]
        next_test = block.find("\ntest ")
        if next_test >= 0:
            block = block[:next_test]
        assert marker in block, f"{label} missing {marker} in {fname} block:\n{block}"
        for other_name, other_marker in expected_markers.items():
            if other_name != fname:
                assert other_marker not in block, f"{label} cross-talk {other_marker} in {fname} block:\n{block}"

assert txt_outs["j1"] == txt_outs["j4"] == txt_outs["iso"], (
    f"text output mismatch across modes:\nj1={txt_outs['j1']}\nj4={txt_outs['j4']}\niso={txt_outs['iso']}"
)

# Batch mode 3 regression guard: >9 KiB passing stdout + non-newline stderr must
# stay in 1 batch with fallbacks=0, full stdout intact, and zero warnings.
big_pkg = os.path.join(tmp_dir, "batch_big_out")
os.makedirs(os.path.join(big_pkg, "src"), exist_ok=True)
os.makedirs(os.path.join(big_pkg, "csrc"), exist_ok=True)
open(os.path.join(big_pkg, "pion.toml"), "w").write(
    '[package]\nname = "batch_big_out"\nversion = "0.1.0"\n\n'
    '[link]\nc_sources = ["csrc/err.c"]\n'
)
open(os.path.join(big_pkg, "csrc", "err.c"), "w").write(
    '#include <stdio.h>\n'
    'void p91_nonl_stderr(void) {\n'
    '    fputs("STDERR_NO_NL_TAG", stderr);\n'
    '    fflush(stderr);\n'
    '}\n'
)
open(os.path.join(big_pkg, "src", "lib.pion"), "w").write(
    'extern "C" fn p91_nonl_stderr() -> Unit\n'
    'pub fn pad() -> String {\n'
    '  let sb = StringBuilder()\n'
    '  let mut i = 0\n'
    '  while i < 160 {\n'
    '    sb.write_string("BIG_BATCH_LINE_0123456789_ABCDEFGHIJKLMNOPQRSTUVWXYZ_012345\\n")\n'
    '    i = i + 1\n'
    '  }\n'
    '  sb.to_string()\n'
    '}\n'
    'test "big_stdout" (w : World) {\n'
    '  io_print(w, pad())\n'
    '  io_println(w, "BIG_BATCH_TAIL_MARKER")\n'
    '}\n'
    'test "nonl_stderr" (w : World) {\n'
    '  io_println(w, "BEFORE_NONL_STDERR")\n'
    '  unsafe { p91_nonl_stderr() }\n'
    '}\n'
)
env_big = dict(env)
env_big["PION_CAS_TRACE"] = "1"
p_big = subprocess.run([pionc, "test", "--jobs", "2", big_pkg], capture_output=True, text=True, env=env_big)
assert p_big.returncode == 0, (p_big.returncode, p_big.stdout, p_big.stderr)
assert "fallbacks=0" in p_big.stderr, p_big.stderr
assert "warning:" not in p_big.stderr, p_big.stderr
assert "STDERR_NO_NL_TAG" not in p_big.stderr and "STDERR_NO_NL_TAG" not in p_big.stdout, (p_big.stdout, p_big.stderr)
assert p_big.stdout.count("BIG_BATCH_LINE_0123456789_ABCDEFGHIJKLMNOPQRSTUVWXYZ_012345") == 160, len(p_big.stdout)
assert "BIG_BATCH_TAIL_MARKER" in p_big.stdout and "BEFORE_NONL_STDERR" in p_big.stdout, p_big.stdout

# Edge regressions: UTF-8 boundary truncation at 8192 B, embedded tab + no trailing
# newline across parallel workers, and bare-file silent failure omitting "output".
edge_pkg = os.path.join(tmp_dir, "edge_attr")
os.makedirs(os.path.join(edge_pkg, "src"), exist_ok=True)
open(os.path.join(edge_pkg, "pion.toml"), "w").write(
    '[package]\nname = "edge_attr"\nversion = "0.1.0"\n'
)
open(os.path.join(edge_pkg, "src", "lib.pion"), "w").write(
    'extern "C" fn exit(code : Int) -> Unit\n'
    'pub fn make_8191() -> String {\n'
    '  let sb = StringBuilder()\n'
    '  let mut i = 0\n'
    '  while i < 8191 {\n'
    '    sb.write_string("a")\n'
    '    i = i + 1\n'
    '  }\n'
    '  sb.to_string()\n'
    '}\n'
    'test "utf8_trunc" (w : World) {\n'
    '  io_print(w, make_8191() + "中TAIL")\n'
    '  unsafe { exit(5) }\n'
    '}\n'
    'test "tab_nonl" (w : World) {\n'
    '  io_print(w, "TAB_COL1\\tTAB_COL2_NO_NL")\n'
    '  unsafe { exit(7) }\n'
    '}\n'
)
p_ej = subprocess.run([pionc, "test", "--jobs", "4", "--json", edge_pkg], capture_output=True, env=env)
assert p_ej.returncode == 1, (p_ej.returncode, p_ej.stdout, p_ej.stderr)
assert p_ej.stderr == b"", p_ej.stderr
ej_str = p_ej.stdout.decode("utf-8", errors="strict")
ej = json.loads(ej_str)
eby = {t["name"]: t for t in ej["tests"]}
uout = eby["utf8_trunc"]["output"]
assert uout.startswith("a" * 8191) and uout.endswith("... [output truncated]\n"), (len(uout), uout[-40:])
assert "中" not in uout and "\ufffd" not in uout, uout[-40:]
assert eby["tab_nonl"]["output"] == "TAB_COL1\tTAB_COL2_NO_NL", repr(eby["tab_nonl"]["output"])

p_et = subprocess.run([pionc, "test", "--jobs", "4", edge_pkg], capture_output=True, env=env)
assert p_et.returncode == 1 and p_et.stderr == b"", (p_et.returncode, p_et.stderr)
et_str = p_et.stdout.decode("utf-8", errors="strict").replace("\r\n", "\n")
assert "test edge_attr::tab_nonl ... FAILED\n--- edge_attr::tab_nonl output ---\nTAB_COL1\tTAB_COL2_NO_NL\ntest result: FAILED." in et_str, et_str

bare_silent = os.path.join(tmp_dir, "silent_fail.pion")
open(bare_silent, "w").write(
    'extern "C" fn exit(code : Int) -> Unit\n'
    'test "silent_exit" { unsafe { exit(9) } }\n'
)
p_bs = subprocess.run([pionc, "test", "--json", bare_silent], capture_output=True, text=True, env=env)
assert p_bs.returncode == 1 and p_bs.stderr == "", (p_bs.returncode, p_bs.stdout, p_bs.stderr)
bs = json.loads(p_bs.stdout)
assert bs["ok"] is False and bs["passed"] == 0 and bs["failed"] == 1, bs
assert bs["tests"] == [{"name": "silent_exit", "ok": False}], bs
PYEOF
echo "(k) parallel failure output attribution + >9 KiB batch mode 3 + UTF-8/tab/bare-silent edges -> OK"
}

p91_s4_pair_a() {
  TMP_DIR="$TMP_DIR/s4a"
  mkdir -p "$TMP_DIR"
  p91_s4_a
  p91_s4_k
}

p91_s4_pair_b() {
  TMP_DIR="$TMP_DIR/s4b"
  mkdir -p "$TMP_DIR"
  p91_s4_fmt
  p91_s4_j
}

(
  TMP_DIR="$FIX_DIR/s4"
  mkdir -p "$TMP_DIR"
  e2e_pair p91_s4_pair_a p91_s4_pair_b
)
fi

echo "PASS: p91_test_runner_cli"
