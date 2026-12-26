#!/bin/sh
set -eu

PIONC=${1:?usage: run_e2e.sh pionc}
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
export PION_CACHE_DIR="$TMP_DIR/cas"
mkdir -p "$TMP_DIR/lib/src" "$TMP_DIR/app/src"

cat > "$TMP_DIR/lib/pion.toml" <<'TOML'
[package]
name = "unsafe_lib"

[unsafe]
check = "deny"
TOML

cat > "$TMP_DIR/lib/src/lib.pion" <<'PION'
pub unsafe fn offset_zero(p : Ptr) -> Ptr {
  ptr_offset(p, 0L)
}
PION

write_app_policy() {
  cat > "$TMP_DIR/app/pion.toml" <<TOML
[package]
name = "unsafe_app"

[dependencies]
unsafe_lib = { path = "../lib" }

[unsafe]
check = "$1"
forbid = $2
TOML
}

cat > "$TMP_DIR/app/src/app.pion" <<'PION'
import "unsafe_lib"

pub fn offset_zero() -> Ptr {
  unsafe_lib::offset_zero(ptr_null())
}
PION

# Reuse the CAS throughout so each policy change must invalidate prior checks.
write_app_policy allow false
"$PIONC" check --json "$TMP_DIR/app" | grep -q '"ok":true'
write_app_policy warn false
for attempt in 1 2; do
  out=$("$PIONC" check --json "$TMP_DIR/app")
  printf '%s\n' "$out" | grep -q '"ok":true'
  printf '%s\n' "$out" | grep -q '"code":"W_UNSAFE_REQUIRED"'
done
"$PIONC" lint --json "$TMP_DIR/app" | grep -q '"ok":true'
"$PIONC" lint --fix --json "$TMP_DIR/app" | grep -q '"ok":true'

# Start from a clean two-file server base, then introduce an unsafe call in
# one body. The selective check must fall through, and the warm answer must
# retain the warning in its separate field.
printf 'fn other() -> Int { 0 }\n' > "$TMP_DIR/app/src/other.pion"
python3 -S - "$PIONC" "$TMP_DIR/app" <<'PY_TEST'
import json
import pathlib
import subprocess
import sys

pionc, app = sys.argv[1:]
src = (pathlib.Path(app) / "src/app.pion").read_text()
clean = src.replace("unsafe_lib::offset_zero(ptr_null())", "unsafe { unsafe_lib::offset_zero(ptr_null()) }")
requests = [{"id": 1, "files": {"src/app.pion": clean}}, {"id": 2}, {"id": 3}, {"quit": True}]
out = subprocess.run([pionc, "check", "--server", app], input="".join(json.dumps(r) + "\n" for r in requests),
                     capture_output=True, check=True, text=True)
clean, first, warm = map(json.loads, out.stdout.splitlines()[:3])
assert clean["ok"] and not clean.get("warnings"), clean
for answer in [first, warm]:
    assert answer["ok"] and answer["diagnostics"] == [], answer
    assert [w["code"] for w in answer["warnings"]] == ["W_UNSAFE_REQUIRED"], answer
PY_TEST

mkdir -p "$TMP_DIR/peer/src"
printf '[workspace]\nmembers = ["app", "lib", "peer"]\n' > "$TMP_DIR/pion.toml"
printf '[package]\nname = "unsafe_peer"\n[unsafe]\ncheck = "warn"\n' > "$TMP_DIR/peer/pion.toml"
cat > "$TMP_DIR/peer/src/peer.pion" <<'PION'
fn sample() -> Int {
  let n = ptr_read_i32(ptr_null(), 0L)
  n + "bad"
}
PION
if out=$("$PIONC" check --json -j 2 --workspace "$TMP_DIR"); then exit 1; fi
printf '%s\n' "$out" | grep -q '"code":"E_TYPE_MISMATCH"'
printf '%s\n' "$out" | grep -q '"code":"W_UNSAFE_REQUIRED"[^}]*peer.pion\|"file":"[^"]*peer.pion"[^}]*"code":"W_UNSAFE_REQUIRED"'

write_app_policy deny false
if out=$("$PIONC" check --json "$TMP_DIR/app"); then exit 1; fi
printf '%s\n' "$out" | grep -q '"code":"E_UNSAFE_REQUIRED"'

cat > "$TMP_DIR/app/src/app.pion" <<'PION'
import "unsafe_lib"

pub fn offset_zero() -> Ptr {
  unsafe { unsafe_lib::offset_zero(ptr_null()) }
}
PION
# Change only the upstream body. Each source edit must create a fresh
# upstream check entry with identical signature bytes and reuse the app entry.
python3 -S - "$PIONC" "$TMP_DIR" <<'PY_TEST'
import hashlib
import json
import os
import pathlib
import re
import subprocess
import sys

pionc, work = sys.argv[1:]
root = pathlib.Path(work)
lib = root / "lib" / "src" / "lib.pion"
cas = pathlib.Path(os.environ["PION_CACHE_DIR"]) / "sig"
env = {**os.environ, "PION_CAS_TRACE": "1"}

def check():
    result = subprocess.run([pionc, "check", "-j", "1", "--json", root / "app"],
                            check=True, text=True, capture_output=True, env=env)
    assert json.loads(result.stdout)["ok"], result.stdout
    return result.stderr

check()
warm = check()
app = re.findall(r"\[cas-check\] pkg=unsafe_app HIT key=(p[a-f0-9]+)", warm)
upstream = re.findall(r"\[cas-check\] pkg=unsafe_lib (?:HIT|MISS) key=(p[a-f0-9]+)", warm)
assert len(app) == len(upstream) == 1, warm

def signature(key):
    paths = list(cas.glob(key + "*.pionsig"))
    assert len(paths) == 1, paths
    return hashlib.sha256(paths[0].read_bytes()).hexdigest()

baseline = signature(upstream[0])
keys = set(upstream)
for body in [
    "unsafe { ptr_offset(ptr_offset(p, 0L), 0L) }",
    "unsafe { ptr_offset(unsafe { ptr_offset(p, 0L) }, 0L) }",
    "ptr_offset(ptr_offset(p, 0L), 0L)",
]:
    lib.write_text(f"pub unsafe fn offset_zero(p : Ptr) -> Ptr {{ {body} }}\n")
    trace = check()
    new = re.findall(r"\[cas-check\] pkg=unsafe_lib MISS key=(p[a-f0-9]+)", trace)
    assert len(new) == 1 and new[0] not in keys, trace
    assert signature(new[0]) == baseline, trace
    keys.add(new[0])
    assert re.findall(r"\[cas-check\] pkg=unsafe_app (\w+) key=(p[a-f0-9]+)", trace) == [("HIT", app[0])], trace
print(f"[PASS] unsafe-only upstream edits preserve .pionsig SHA-256 {baseline} and downstream CAS hits (3/3)")
PY_TEST

write_app_policy deny true
if out=$("$PIONC" check --json "$TMP_DIR/app"); then exit 1; fi
printf '%s\n' "$out" | grep -q '"code":"E_UNSAFE_FORBIDDEN"'

python3 "$(dirname "$0")/audit_migration.py" "$PIONC"
echo "[PASS] unsafe audit and migration"
