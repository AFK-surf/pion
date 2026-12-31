#!/bin/sh
# Compiler unit tests: every `test` of compiler/src/core and compiler/src/cli must run and pass.
#   sh scripts/core-test.sh <pionc>
# One run covers both: cli does not compile without core, so a run of its own would repeat core.
set -eu

PIONC="${1:?usage: core-test.sh <pionc>}"
ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")"

cd "$ROOT_DIR"
exec python3 -S - "$PIONC" <<'PY'
import glob, json, os, re, subprocess, sys

pionc = sys.argv[1]
name = os.path.basename(pionc)
# cli links the compiler's own runtime; its tests that build packages run this very compiler.
env = dict(os.environ, PION_TEST_REAL_PIONC=pionc,
           PION_RT_LIB=os.path.join(os.path.dirname(pionc), "libpionrt_cli.a"))
# Reuse an existing warm ccver/ directory at zero cost; never cold-build a seed package here.
def _nonempty_dir(path):
    try:
        return bool(path) and os.path.isdir(path) and any(
            os.path.isfile(os.path.join(path, fn)) for fn in os.listdir(path)
        )
    except OSError:
        return False

for cand in (
    os.environ.get("PION_TEST_CCVER_SEED", ""),
    os.environ.get("PION_E2E_CCVER_SEED", ""),
    os.path.join(os.environ.get("PION_CACHE_DIR", ""), "ccver") if os.environ.get("PION_CACHE_DIR") else "",
):
    if _nonempty_dir(cand):
        env["PION_TEST_CCVER_SEED"] = cand
        break
r = subprocess.run([pionc, "test", "--json", "compiler/src/core", "compiler/src/cli"],
                   env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE)
raw = r.stdout.decode("utf-8", "replace")
try:
    d = json.loads(raw)
    tests, ok, passed, failed = d["tests"], d["ok"], d["passed"], d["failed"]
except (ValueError, KeyError, TypeError):
    sys.exit("FAIL: %s test --json gave no test results (exit %d):\n%s" % (name, r.returncode, raw))

# The results do not say which package a test is in: match them with the sources.
ran = {t["name"] for t in tests}
counts, bad = {}, ["%s\n%s" % (t["name"], t.get("output", "")) for t in tests if not t["ok"]]
for side in ("core", "cli"):
    declared = []
    for path in glob.glob("compiler/src/%s/**/*.pion" % side, recursive=True):
        with open(path, encoding="utf-8") as f:
            declared += map(json.loads, re.findall(r'^test ("(?:[^"\\]|\\.)*")', f.read(), re.M))
    counts[side] = sum(n in ran for n in declared)
    bad += ["%s test did not run: %s" % (side, n) for n in declared if n not in ran]
    if counts[side] == 0:
        bad.append("no %s test ran" % side)
if sum(counts.values()) != len(tests):
    bad.append("%d tests ran, but core + cli is %d" % (len(tests), sum(counts.values())))
print("[SUMMARY] %s test --json compiler/src/core compiler/src/cli -> ok=%s core=%d cli=%d passed=%d failed=%d total=%d"
      % (name, ok, counts["core"], counts["cli"], passed, failed, len(tests)), flush=True)
if bad or r.returncode != 0 or ok is not True or failed != 0:
    sys.exit("FAIL: compiler unit tests (exit %d)\n%s" % (r.returncode, "\n".join(bad)))
PY
