#!/bin/sh
# The two CI steps of AFK-surf/pion-packages (`pionc check --json .`, then
# `pionc test --only-pkg --jobs N --json .`) with an empty and with a warm cache.
#
#   PIONC=<pionc> PKGS=<pion-packages checkout> OUT=<dir> sh benchmarks/ci_loop/gate.sh
#
# Writes $OUT/rows.jsonl (one row per run) and $OUT/env.txt. Nothing is written into the checkout.
set -eu
: "${PIONC:?set PIONC}" "${PKGS:?set PKGS to a pion-packages checkout}" "${OUT:?set OUT}"
TOP=$(mktemp -d)
R="$OUT"; rm -rf "$R"; mkdir -p "$R"
{ "$PIONC" --version; echo "pkgs=$(git -C "$PKGS" rev-parse HEAD)"; nproc; grep -m1 'model name' /proc/cpuinfo; uname -srm; cat /proc/loadavg; } | tee "$R/env.txt"
cd "$PKGS"
now() { date +%s.%N; }
run() { # <label> <cas dir> <jobs>
  label=$1; cas=$2; jobs=$3
  export PION_CACHE_DIR="$cas"
  l0=$(cut -d' ' -f1 /proc/loadavg)
  t0=$(now); "$PIONC" check --json . > "$R/check_$label.json" 2> "$R/check_$label.err"; rc1=$?; t1=$(now)
  b1=$(du -sb "$cas" 2>/dev/null | cut -f1)
  "$PIONC" test --only-pkg --jobs "$jobs" --json . > "$R/test_$label.json" 2> "$R/test_$label.err"; rc2=$?; t2=$(now)
  b2=$(du -sb "$cas" | cut -f1)
  python3 - "$R" "$label" "$jobs" "$t0" "$t1" "$t2" "$b1" "$b2" "$rc1" "$rc2" "$l0" <<'PY'
import json, sys
R, label, jobs, t0, t1, t2, b1, b2, rc1, rc2, l0 = sys.argv[1:]
c = json.load(open(f"{R}/check_{label}.json")); t = json.load(open(f"{R}/test_{label}.json"))
row = {"label": label, "jobs": int(jobs), "check_s": round(float(t1) - float(t0), 3), "test_s": round(float(t2) - float(t1), 3),
       "cas_bytes_after_check": int(b1 or 0), "cas_bytes_after_test": int(b2), "check_ok": c["ok"], "check_diagnostics": len(c["diagnostics"]),
       "test_ok": t.get("ok"), "packages": len(t.get("packages", [])), "total": t.get("total"), "passed": t.get("passed"), "failed": t.get("failed"),
       "deps_skipped": t.get("deps_skipped"), "rc": [int(rc1), int(rc2)], "load_1min_before": float(l0)}
print(json.dumps(row))
open(f"{R}/rows.jsonl", "a").write(json.dumps(row) + "\n")
PY
}
set +e
for i in 1 2; do rm -rf "$TOP/cas_c$i"; mkdir -p "$TOP/cas_c$i"; run "cold$i" "$TOP/cas_c$i" 4; done
for i in 1 2 3; do run "warm$i" "$TOP/cas_c2" 4; done
rm -rf "$TOP/cas_c12"; mkdir -p "$TOP/cas_c12"; run "cold_jobs12" "$TOP/cas_c12" 12
run "warm_jobs12" "$TOP/cas_c12" 12
git -C "$PKGS" status --porcelain | wc -l | sed 's/^/worktree changes: /' | tee -a "$R/env.txt"
du -sb "$PKGS" | sed 's/^/checkout bytes: /' | tee -a "$R/env.txt"
cat /proc/loadavg | tee -a "$R/env.txt"
rm -rf "$TOP"
