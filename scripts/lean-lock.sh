#!/bin/sh
set -eu

# Fingerprint of everything the Lean gate (scripts/test-lean.sh) builds on, held
# against tests/lean/inputs.lock (SPEC.md "Lean inputs lock").
#
#   usage: sh scripts/lean-lock.sh <pionc> [--check | --update | --stamp | --print]
#
# The fingerprint is one SHA-256 over, by stable relative path and content:
#   - every file `pionc extract-lean` really writes for the packages of
#     tests/lean/extract-pkgs.txt (extracted here into a temporary directory,
#     as test-lean.sh extracts them), so a change of the extractor or of a
#     #verify package such as tools/qbe_tv that changes the extracted Lean
#     changes it, and what tests/lean/heap/extract.sh writes with `--heap`;
#   - lean/PionLean.lean, lean/PionLean/**, lean/lakefile.lean,
#     lean/lean-toolchain, lean/lake-manifest.json;
#   - tests/lean/**/*.lean and tests/lean/extract-pkgs.txt;
#   - native differential runners and negative extraction packages
#     (pion.toml and src/** under tests/lean/diff/native_runner,
#     tests/lean/pr3_soundness/native_runner,
#     tests/lean/pr3_soundness/neg_sb_write_char,
#     tests/lean/pr3_soundness/neg_raw_byte) and the borrow certificate
#     case generator tests/lean/borrow_cert/gen_cases.py with its templates
#     native_cases.pion.in and Eval.lean.in;
#   - the scripts of tests/lean/heap;
#   - tests/soundness/verify/** (the base kernels and Spec.lean of the Lean
#     tier), tests/soundness/run_mutations.sh and tests/soundness/mutations.py;
#   - scripts/test-lean.sh (its AENEAS_REV pins the Aeneas library).
#
#   --check   (default, CI) require a matching fingerprint and status verified;
#   --update  write the fingerprint with `status pending`: a new lock only
#             records the inputs, it is not a proof that they build;
#   --stamp   (end of a passing test-lean.sh) mark the lock `verified` when the
#             fingerprint equals it, fail otherwise;
#   --print   print the fingerprint.

PIONC="${1:?usage: lean-lock.sh <pionc> [--check|--update|--stamp|--print]}"
MODE="${2:---check}"
case "$MODE" in
  --check|--update|--stamp|--print) ;;
  *) echo "usage: lean-lock.sh <pionc> [--check|--update|--stamp|--print]" >&2; exit 2 ;;
esac
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
LOCK="$ROOT_DIR/tests/lean/inputs.lock"
GEN=$(mktemp -d)
trap 'rm -rf "$GEN" "$GEN.log"' EXIT INT TERM

while IFS= read -r pkg; do
  case "$pkg" in ''|'#'*) continue ;; esac
  if ! OUT=$("$PIONC" extract-lean --json --out "$GEN" "$ROOT_DIR/$pkg" 2>&1); then
    printf '%s\n' "$OUT" >&2
    echo "FAIL: pionc extract-lean $pkg" >&2
    exit 1
  fi
done < "$ROOT_DIR/tests/lean/extract-pkgs.txt"
sh "$ROOT_DIR/tests/lean/heap/extract.sh" "$PIONC" "$GEN/heap" > "$GEN.log" 2>&1 || { cat "$GEN.log" >&2; exit 1; }

python3 -SI - "$ROOT_DIR" "$GEN" "$LOCK" "$MODE" <<'PYEOF'
import hashlib, os, sys

root, gen, lock, mode = sys.argv[1:5]
SKIP = {".lake", ".deps", "build"}


def walk(base, sub, keep):
    top = os.path.join(base, sub)
    if os.path.isfile(top):
        return [sub] if keep(sub) else []
    out = []
    for dp, dn, fn in os.walk(top):
        dn[:] = sorted(d for d in dn if d not in SKIP)
        for f in fn:
            rel = os.path.relpath(os.path.join(dp, f), base).replace(os.sep, "/")
            if keep(rel):
                out.append(rel)
    return out


every = lambda rel: True
lean = lambda rel: rel.endswith(".lean")
inputs = []
for rel in walk(gen, "", every):
    inputs.append(("gen/" + rel, os.path.join(gen, rel)))
if not inputs:
    sys.exit("FAIL: pionc extract-lean wrote nothing")
for sub, keep in (("lean/PionLean.lean", every), ("lean/PionLean", every),
                  ("lean/lakefile.lean", every), ("lean/lean-toolchain", every),
                  ("lean/lake-manifest.json", every), ("tests/lean", lean),
                  ("tests/lean/extract-pkgs.txt", every), ("scripts/test-lean.sh", every),
                  ("tests/lean/diff/native_runner",
                   lambda rel: rel == "tests/lean/diff/native_runner/pion.toml"
                   or rel.startswith("tests/lean/diff/native_runner/src/")),
                  ("tests/lean/pr3_soundness/native_runner",
                   lambda rel: rel == "tests/lean/pr3_soundness/native_runner/pion.toml"
                   or rel.startswith("tests/lean/pr3_soundness/native_runner/src/")),
                  ("tests/lean/pr3_soundness/neg_sb_write_char",
                   lambda rel: rel == "tests/lean/pr3_soundness/neg_sb_write_char/pion.toml"
                   or rel.startswith("tests/lean/pr3_soundness/neg_sb_write_char/src/")),
                  ("tests/lean/pr3_soundness/neg_raw_byte",
                   lambda rel: rel == "tests/lean/pr3_soundness/neg_raw_byte/pion.toml"
                   or rel.startswith("tests/lean/pr3_soundness/neg_raw_byte/src/")),
                  ("tests/lean/borrow_cert/gen_cases.py", every),
                  ("tests/lean/borrow_cert/native_cases.pion.in", every),
                  ("tests/lean/borrow_cert/Eval.lean.in", every),
                  ("tests/lean/heap", lambda rel: rel.endswith((".py", ".sh"))),
                  ("tests/soundness/run_mutations.sh", every),
                  ("tests/soundness/mutations.py", every),
                  ("tests/soundness/verify", every)):
    found = walk(root, sub, keep)
    if not found:
        sys.exit("FAIL: Lean input %s missing" % sub)
    inputs += [("src/" + rel, os.path.join(root, rel)) for rel in found]
h = hashlib.sha256(b"pion-lean-inputs-v1\n")
seen = set()
for name, path in sorted(inputs):
    if name in seen:
        continue
    seen.add(name)
    data = open(path, "rb").read()
    h.update(("%s %d\n" % (name, len(data))).encode())
    h.update(data)
fp = h.hexdigest()
ngen = sum(1 for n in seen if n.startswith("gen/"))
summary = "%d files (%d extracted)" % (len(seen), ngen)

locked, status = None, None
if os.path.exists(lock):
    for line in open(lock):
        f = line.split()
        if len(f) == 2 and f[0] == "sha256":
            locked = f[1]
        if len(f) == 2 and f[0] == "status":
            status = f[1]

HEADER = ("# Fingerprint of the Lean gate's inputs (scripts/lean-lock.sh).\n"
          "# `status pending`: recorded, not yet built by scripts/test-lean.sh on\n"
          "# these inputs; `status verified`: test-lean.sh passed on them.\n")


def write(st):
    with open(lock, "w") as f:
        f.write(HEADER + "sha256 %s\nstatus %s\n" % (fp, st))


if mode == "--print":
    print(fp)
elif mode == "--update":
    write("pending")
    print("Lean inputs lock: %s (%s), status pending until scripts/test-lean.sh passes on them" % (fp, summary))
elif mode == "--stamp":
    if fp != locked:
        sys.exit("FAIL: Lean inputs %s differ from tests/lean/inputs.lock (%s): "
                 "run sh scripts/lean-lock.sh <pionc> --update first" % (fp, locked))
    write("verified")
    print("Lean inputs lock: %s verified by test-lean (%s)" % (fp, summary))
else:
    if fp != locked:
        sys.exit("FAIL: Lean inputs changed (%s, lock %s): the extracted Lean, lean/, tests/lean "
                 "or scripts/test-lean.sh moved. Run sh scripts/lean-lock.sh <pionc> --update, commit "
                 "tests/lean/inputs.lock (status pending) and run sh scripts/test-lean.sh <pionc>"
                 % (fp, locked))
    if status != "verified":
        sys.exit("FAIL: tests/lean/inputs.lock has status %r (expected 'verified'): "
                 "run PION_LEAN_STAMP=1 sh scripts/test-lean.sh <pionc>" % (status,))
    print("[PASS] Lean inputs lock: %s (%s), status %s" % (fp, summary, status))
PYEOF
