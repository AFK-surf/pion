#!/bin/sh
set -eu
. "$(dirname -- "$0")/lib.sh"

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)"
PIONC="${1:-$ROOT_DIR/out/pionc2}"
if [ ! -x "$PIONC" ]; then
  echo "FAIL: pionc not executable at $PIONC" >&2
  exit 1
fi

T0_MS="$(python3 -S -c 'import time; print(int(time.time()*1000))')"
FIX_DIR="$(mktemp -d)"
TMP_DIR="$FIX_DIR"
trap 'rm -rf "$FIX_DIR"' EXIT

export PION_CACHE_DIR="$FIX_DIR/cas"
mkdir -p "$FIX_DIR/fixtures" "$PION_CACHE_DIR"
unset PION_RT_LIB PION_RT_CLI_PROF_LIB 2>/dev/null || true
if [ -z "${PION_RT_PROF_LIB:-}" ] && [ -f "$ROOT_DIR/out/libpionrt_prof.a" ]; then
  export PION_RT_PROF_LIB="$ROOT_DIR/out/libpionrt_prof.a"
fi
if [ -z "${PION_QBE:-}" ] && [ -x "$ROOT_DIR/out/qbe" ]; then
  export PION_QBE="$ROOT_DIR/out/qbe"
fi

wf > "$FIX_DIR/fixtures/alloc_rc.pion" <<'EOF'
struct Item {
  label : String
  val_n : Int
}

fn make_and_drop(n : Int) -> Int {
  let items : Array[Item] = Array::with_capacity(1)
  let aliases : Array[String] = Array::with_capacity(1)
  let mut i = 0
  while i < n {
    let s = "item_" + i.to_string()
    aliases.push(s)
    items.push(Item::{ label: s, val_n: i })
    i = i + 1
  }
  let mut sum = 0
  i = 0
  while i < items.length() {
    sum = sum + items[i].val_n + aliases[i].length() - aliases[i].length()
    i = i + 1
  }
  sum
}

pub fn main(_world : World) -> Int {
  let r = make_and_drop(200)
  if r == 19900 { 0 } else { 1 }
}
EOF

wf > "$FIX_DIR/fixtures/cpu_hot.pion" <<'EOF'
fn burn_cpu(iters : Int) -> Int64 {
  let mut acc = 1L
  let mut i = 0
  while i < iters {
    acc = (acc * 1103515245L + 12345L) & 0x7fffffffL
    i = i + 1
  }
  acc
}

pub fn main(_world : World) -> Int {
  let mut total = 0L
  let mut round = 0
  while round < 40 {
    total = total + burn_cpu(1000000)
    round = round + 1
  }
  if total >= 0L { 0 } else { 1 }
}
EOF

wf > "$FIX_DIR/fixtures/bench_sample.pion" <<'EOF'
fn helper_alloc(k : Int) -> Int {
  let s = "bench_item_" + k.to_string()
  s.length()
}

bench "work" {
  let setup_items : Array[String] = []
  let mut si = 0
  while si < 500 {
    setup_items.push("setup_noise_string_" + si.to_string())
    si = si + 1
  }
  let base_len = setup_items.length()
  bench_loop {
    black_box(helper_alloc(base_len))
  }
}

pub fn main(_world : World) -> Int {
  0
}
EOF

prof_half_a() {
TMP="$TMP_DIR"
ALLOC_RC="$FIX_DIR/fixtures/alloc_rc.pion"
CPU_HOT="$FIX_DIR/fixtures/cpu_hot.pion"
BENCH_SAMPLE="$FIX_DIR/fixtures/bench_sample.pion"

echo "=== [1/6] Native --profile=alloc,rc --retained --sample-rate 1 --json ==="

ALLOC_JSON="$("$PIONC" run --profile=alloc,rc --retained --sample-rate 1 --json "$ALLOC_RC")"
printf '%s' "$ALLOC_JSON" | python3 -S -c '
import json, sys
d = json.load(sys.stdin)
m = d["managed"]
rc = d["rc"]
assert d["schema_version"] == 1, d
assert d["retained"] is True, d
assert m["alloc_count"] > 0, m
assert m["alloc_bytes"] > 0, m
assert m["inuse_bytes"] == 0, "expected inuse_bytes==0, got %s" % (m,)
assert m["inuse_count"] == 0, "expected inuse_count==0, got %s" % (m,)
assert rc["inc"] > 0 and rc["dec"] > 0 and rc["destroy"] > 0, rc
names = [f["name"] for f in d["top_functions"]]
assert any("make_and_drop" in n for n in names), "make_and_drop missing from %s" % (names,)
ar = {r["reason"]: r for r in d.get("alloc_reasons", [])}
rr = {r["reason"]: r for r in d.get("rc_reasons", [])}
assert d.get("dropped_sites", 0) == 0, d
assert "alloc:struct" in ar and ar["alloc:struct"]["count"] == 200, ar
assert "alloc:runtime_internal" in ar and ar["alloc:runtime_internal"]["count"] == m["alloc_count"] - 200, ar
assert "rc:scope_drop" in rr and rr["rc:scope_drop"]["count"] >= 2, rr
rc_total = rc["inc"] + rc["dec"] + rc["atomic_inc"] + rc["atomic_dec"]
assert sum(r["count"] for r in rr.values()) == rc_total, (rr, rc_total)
assert "rc:runtime_internal" in rr and rr["rc:runtime_internal"]["count"] > 0, rr
assert abs(sum(r["share_pct"] for r in rr.values()) - 100.0) < 0.01, rr
assert len(d.get("top_alloc_sites", [])) == 1 and d["top_alloc_sites"][0]["line"] == 13, d["top_alloc_sites"]
sd_sites = {s["line"]: s["count"] for s in d.get("top_rc_sites", []) if s.get("reason") == "rc:scope_drop"}
assert sd_sites.get(7) == 1 and sd_sites.get(8) == 1, "expected distinct scope_drop sites at decl lines 7 and 8 (count=1 each), got %s" % (d.get("top_rc_sites"),)
rc_lines = sorted(s["line"] for s in d.get("top_rc_sites", []))
# runtime_internal split by user caller and runtime helper: "item_" + i.to_string()
# allocates its String inside runtime helpers called from make_and_drop.
ra = d.get("runtime_alloc_top_sites", [])
rr_sites = d.get("runtime_rc_top_sites", [])
assert len(ra) > 0 and len(rr_sites) > 0, (ra, rr_sites)
hot = [s for s in ra if "make_and_drop" in s["fn"] and s["tag_name"] == "String"]
assert hot, "no make_and_drop String row in runtime_alloc_top_sites: %s" % (ra,)
assert hot[0]["line"] == 6 and hot[0]["file"].endswith("alloc_rc.pion"), hot[0]
assert hot[0]["helper"].startswith("pion_") and not hot[0]["helper"].startswith("pion_alloc"), hot[0]
ri = ar["alloc:runtime_internal"]
assert sum(s["count"] for s in ra) <= ri["count"] and sum(s["bytes"] for s in ra) <= ri["bytes"], (ra, ri)
assert sum(s["share_pct"] for s in ra) <= ri["share_pct"] + 0.01, (ra, ri)
drops = d["dropped_samples"]
# With no dropped stacks and fewer than 16 rows, every runtime-internal
# event is in exactly one row (sample rate 1): totals and shares match.
if len(ra) < 16 and drops["alloc"] == 0:
    assert sum(s["count"] for s in ra) == ri["count"] and sum(s["bytes"] for s in ra) == ri["bytes"], (ra, ri)
    assert abs(sum(s["share_pct"] for s in ra) - ri["share_pct"]) < 0.01, (ra, ri)
rri = rr["rc:runtime_internal"]
assert sum(s["count"] for s in rr_sites) <= rri["count"], (rr_sites, rri)
if len(rr_sites) < 16 and drops["rc"] == 0:
    assert sum(s["count"] for s in rr_sites) == rri["count"], (rr_sites, rri)
    assert abs(sum(s["share_pct"] for s in rr_sites) - rri["share_pct"]) < 0.01, (rr_sites, rri)
assert all("bytes" not in s for s in rr_sites), rr_sites
print("OK runtime_internal sites: " + "; ".join("%s -> %s [%s] %dB x%d" % (s["fn"], s["helper"], s["tag_name"], s["bytes"], s["count"]) for s in ra[:4]))
print("OK alloc,rc: alloc_count=%d alloc_bytes=%d inuse=0 rc_inc=%d alloc_attr=%.1f%% rc_attr=%.2f%% rc_lines=%s" % (m["alloc_count"], m["alloc_bytes"], rc["inc"], d.get("alloc_attributed_pct", 0.0), d.get("rc_attributed_pct", 0.0), rc_lines))
'

echo "=== [2/6] Native --profile=cpu --json ==="

CPU_JSON="$("$PIONC" run --profile=cpu --json "$CPU_HOT")"
printf '%s' "$CPU_JSON" | python3 -S -c '
import json, sys
d = json.load(sys.stdin)
assert d["schema_version"] == 1, d
# `full` says that no stack of a sample ended early (one in the C library may).
assert d["cpu_stack_mode"] == ("partial" if d["incomplete_stacks"]["cpu"] else "full"), (d["cpu_stack_mode"], d["incomplete_stacks"])
assert d.get("alloc_reasons", []) == [] and d.get("rc_reasons", []) == [], "cpu-only profile must not emit site attribution: %s" % (d,)
total_samples = sum(f["self_cpu_samples"] for f in d["top_functions"])
assert total_samples >= 1, "expected cpu_samples >= 1, got %d" % (total_samples,)
# Frame-pointer stacks: every sampled function is on its own stacks, so its
# cumulative share covers its self share (never exact stacks: CI-stable).
for f in d["top_functions"]:
    if f["self_cpu_samples"] > 0:
        assert f["cum_cpu_pct"] is not None, "expected cum_cpu_pct in %s mode, got %s" % (d["cpu_stack_mode"], f)
        assert f["cum_cpu_pct"] + 1e-9 >= f["self_cpu_pct"], "cum < self: %s" % (f,)
top_name = d["top_functions"][0]["name"] if d["top_functions"] else "none"
print("OK cpu: stack_mode=%s samples=%d top=%s" % (d["cpu_stack_mode"], total_samples, top_name))
'

echo "=== [3/6] Planted String Alloc Storm -> H_STRING_ALLOC_STORM + Optimized Negative Control + diff ==="
wf > "$TMP/storm.pion" <<'EOF'
fn build_report(n : Int) -> Int {
  let mut total = 0
  let mut i = 0
  while i < n {
    let s = "record_payload_prefix_" + i.to_string() + "_suffix_data_block"
    total = total + s.length()
    i = i + 1
  }
  total
}

pub fn main(_world : World) -> Int {
  let r = build_report(15000)
  if r > 0 { 0 } else { 1 }
}
EOF

wf > "$TMP/storm_opt.pion" <<'EOF'
fn build_report(n : Int) -> Int {
  let prefix = "record_payload_prefix_"
  let suffix = "_suffix_data_block"
  let base_len = prefix.length() + suffix.length()
  let mut total = 0
  let mut i = 0
  while i < n {
    let digits = if i < 10 { 1 } else if i < 100 { 2 } else if i < 1000 { 3 } else if i < 10000 { 4 } else { 5 }
    total = total + base_len + digits
    i = i + 1
  }
  let summary = "done_" + total.to_string()
  if summary.length() > 0 { total } else { 0 }
}

pub fn main(_world : World) -> Int {
  let r = build_report(15000)
  if r > 0 { 0 } else { 1 }
}
EOF

"$PIONC" run --profile=alloc --sample-rate 1 --profile-out "$TMP/storm_base.json" --json "$TMP/storm.pion" > /dev/null
"$PIONC" run --profile=alloc --sample-rate 1 --profile-out "$TMP/storm_opt.json" --json "$TMP/storm_opt.pion" > /dev/null

SUMMARY_JSON="$("$PIONC" profile summary "$TMP/storm_base.json" --top 5 --sort alloc_bytes --json)"
DIFF_JSON="$("$PIONC" profile diff "$TMP/storm_base.json" "$TMP/storm_opt.json" --json)"

python3 -S - "$TMP/storm_base.json" "$TMP/storm_opt.json" "$SUMMARY_JSON" "$DIFF_JSON" <<'PY'
import json, sys
base = json.load(open(sys.argv[1]))
opt = json.load(open(sys.argv[2]))
summ = json.loads(sys.argv[3])
diff = json.loads(sys.argv[4])

base_codes = [h["code"] for h in base["hints"]]
assert "H_STRING_ALLOC_STORM" in base_codes, f"expected H_STRING_ALLOC_STORM, got {base['hints']}"

opt_high = [h for h in opt["hints"] if h["severity"] == "high"]
assert len(opt_high) == 0, f"expected 0 high hints in optimized version, got {opt_high}"

assert summ["schema_version"] == 1
assert diff["schema_version"] == 1
# Bare --profile=alloc has no site attribution: no runtime_internal split.
assert base["runtime_alloc_top_sites"] == [] and base["runtime_rc_top_sites"] == [], base
assert diff["summary"]["managed_alloc_bytes"]["delta"] < 0, f"expected alloc reduction, got {diff['summary']['managed_alloc_bytes']}"
assert len(diff["improved"]) > 0, f"expected improved functions in diff, got {diff}"
assert any("build_report" in f["name"] for f in diff["improved"]), f"expected user fn build_report in diff.improved, got {diff['improved']}"
print(f"OK storm->opt: base_alloc={base['managed']['alloc_bytes']}B -> opt_alloc={opt['managed']['alloc_bytes']}B, base_hints={base_codes}, opt_high=0, diff_improved={len(diff['improved'])}")
PY

echo "=== [4/6] Native pionc bench (--iters 1 --samples 1 --save/--compare + --profile=alloc window) ==="

BENCH_JSON="$("$PIONC" bench --iters 1 --samples 1 --json --save "$TMP/bench_base.json" "$BENCH_SAMPLE")"
CMP_JSON="$("$PIONC" bench --iters 1 --samples 1 --json --compare "$TMP/bench_base.json" "$BENCH_SAMPLE")"
BENCH_PROF_JSON="$("$PIONC" bench --profile=alloc --sample-rate 1 --iters 5 --json "$BENCH_SAMPLE")"

python3 -S - "$BENCH_JSON" "$CMP_JSON" "$BENCH_PROF_JSON" <<'PY'
import json, sys
b = json.loads(sys.argv[1])
c = json.loads(sys.argv[2])
p = json.loads(sys.argv[3])

assert b["schema_version"] == 1
assert b["machine_fp"]["cpu_count"] >= 1
assert len(b["benchmarks"]) == 1 and b["benchmarks"][0]["name"] == "work", b
assert b["benchmarks"][0]["iters"] == 1 and b["benchmarks"][0]["samples"] == 1

assert c["schema_version"] == 1
assert c["incomparable"] is False, c
assert len(c["comparisons"]) == 1 and c["comparisons"][0]["name"] == "work", c

assert p["schema_version"] == 1
# Setup allocated 500+ strings outside bench_loop and runner allocated World+argv;
# bench_loop profiler window must see EXACTLY the 5 iterations
# (1 string/iter = 5, inuse=0; native concat elides the intermediate k.to_string() heap alloc)!
ac = p["managed"]["alloc_count"]
inuse_c = p["managed"]["inuse_count"]
assert ac == 5, f"expected exact bench_loop alloc_count==5 (5 iters x 1 string), got {ac}"
assert inuse_c == 0, f"expected exact bench_loop inuse_count==0, got {inuse_c}"
# Hardware counters: an integer when measured, null (never a fake 0) when unavailable.
assert "hw_instructions" in p and "hw_cycles" in p, p.keys()
assert (p["hw_instructions"] is None) == (p["hw_cycles"] is None), p
print(f"OK bench: median_ns={b['benchmarks'][0]['median_ns']}, compare_status={c['comparisons'][0]['status']}, prof_win_alloc_count={ac}")
PY

# Build profile: `pionc bench` builds only `--release` (accepted, the default),
# refuses `--dev`, and says which profile it measured (JSON and text); a
# baseline saved before `build_profile` existed still compares.
REL_JSON="$("$PIONC" bench --release --iters 1 --samples 1 --json "$BENCH_SAMPLE")"
REL_TXT="$("$PIONC" bench --iters 1 --samples 1 "$BENCH_SAMPLE")"
DEV_RC=0
DEV_JSON="$("$PIONC" bench --dev --iters 1 --samples 1 --json "$BENCH_SAMPLE")" || DEV_RC=$?
[ "$DEV_RC" -ne 0 ] || { echo "FAIL: pionc bench --dev exited 0" >&2; exit 1; }
# Errors found while parsing are JSON whatever the argument order.
for args in "--json --dev" "--dev --json" "--json --profile=zz" "--profile=zz --json"; do
  # shellcheck disable=SC2086
  ORD_OUT="$("$PIONC" bench $args "$BENCH_SAMPLE" 2>&1)" && { echo "FAIL: pionc bench $args exited 0" >&2; exit 1; }
  printf '%s' "$ORD_OUT" | python3 -S -c 'import json, sys; d = json.loads(sys.stdin.read()); assert d["ok"] is False and d["error"], d' ||
    { echo "FAIL: pionc bench $args did not print a JSON error: $ORD_OUT" >&2; exit 1; }
done
sed 's/"build_profile":"release",//' "$TMP/bench_base.json" > "$TMP/bench_base_old.json"
OLD_CMP="$("$PIONC" bench --iters 1 --samples 1 --json --compare "$TMP/bench_base_old.json" "$BENCH_SAMPLE")"
python3 -S - "$BENCH_JSON" "$CMP_JSON" "$REL_JSON" "$REL_TXT" "$DEV_JSON" "$OLD_CMP" "$TMP/bench_base_old.json" <<'PY'
import json, sys
b, c, r = (json.loads(sys.argv[i]) for i in (1, 2, 3))
txt, dev, old = sys.argv[4], json.loads(sys.argv[5]), json.loads(sys.argv[6])
assert b["build_profile"] == "release" and r["build_profile"] == "release", (b, r)
assert r["benchmarks"][0]["name"] == "work", r
assert c["build_profile"] == "release" and c["base_build_profile"] == "release", c
assert txt.splitlines()[0] == "build profile: release", txt
assert dev["ok"] is False and "only builds the release profile" in dev["error"], dev
assert "build_profile" not in open(sys.argv[7]).read()
assert old["base_build_profile"] is None and old["comparisons"][0]["name"] == "work", old
print("OK bench build profile: --release accepted, --dev refused, build_profile in JSON/text, old baseline compares")
PY

# --profile=counters: the default --profile bench binary (no new cache entry),
# run with PION_PROF_MODES=0 (no SIGPROF, no alloc/RC hooks), hardware
# instruction/cycle counters only, over the bench_loop window.
"$PIONC" bench --profile --sample-rate 1 --iters 5 --json "$BENCH_SAMPLE" > /dev/null
BB_BEFORE="$(ls "$PION_CACHE_DIR/benchbin" | wc -l | tr -d ' ')"
CNT_A="$("$PIONC" bench --profile=counters --iters 5 --profile-out "$TMP/cnt_a.json" --json "$BENCH_SAMPLE")"
CNT_B="$("$PIONC" bench --profile=counters --iters 50 --profile-out "$TMP/cnt_b.json" --json "$BENCH_SAMPLE")"
BB_AFTER="$(ls "$PION_CACHE_DIR/benchbin" | wc -l | tr -d ' ')"
[ "$BB_BEFORE" = "$BB_AFTER" ] || {
  echo "FAIL: --profile=counters added bench binary cache entries ($BB_BEFORE -> $BB_AFTER)" >&2
  exit 1
}
CNT_DIFF="$("$PIONC" profile diff "$TMP/cnt_a.json" "$TMP/cnt_b.json" --json)"
CNT_DIFF_TXT="$("$PIONC" profile diff "$TMP/cnt_a.json" "$TMP/cnt_b.json")"
CNT_SUM_TXT="$("$PIONC" profile summary "$TMP/cnt_a.json")"
python3 -S - "$CNT_A" "$CNT_B" "$CNT_DIFF" "$CNT_DIFF_TXT" "$CNT_SUM_TXT" <<'PY'
import json, sys
a = json.loads(sys.argv[1])
b = json.loads(sys.argv[2])
d = json.loads(sys.argv[3])
dt, st = sys.argv[4], sys.argv[5]
for r in (a, b):
    assert r["modes"] == 0, r["modes"]
    assert r["total_cpu_samples"] == 0, r["total_cpu_samples"]
    assert r["managed"]["alloc_count"] == 0 and r["rc"]["inc"] == 0, (r["managed"], r["rc"])
ok = a["hw_instructions"] is not None
assert (b["hw_instructions"] is not None) == ok
for r in (a, b):
    assert (r["hw_cycles"] is not None) == ok, r
sd = d["summary"]
if ok:
    assert a["hw_instructions"] > 0 and a["hw_cycles"] > 0, a
    # 50 bench_loop iterations retire more instructions than 5.
    assert b["hw_instructions"] > a["hw_instructions"], (a["hw_instructions"], b["hw_instructions"])
    assert sd["hw_instructions"]["base"] == a["hw_instructions"], sd
    assert sd["hw_instructions"]["delta"] > 0 and sd["hw_cycles"]["patched"] == b["hw_cycles"], sd
    assert "hw_instructions: " in dt and "n/a" not in dt.split("hw_cycles")[0], dt
    assert "hw_instructions=" in st, st
else:
    assert sd["hw_instructions"] is None and sd["hw_cycles"] is None, sd
    assert "hw_instructions: n/a" in dt and "hw_cycles: n/a" in dt, dt
    assert "hw_counters=n/a" in st, st
print(f"OK bench --profile=counters: hw_counters_ok={ok} inst={a['hw_instructions']} -> {b['hw_instructions']} cycles={a['hw_cycles']} -> {b['hw_cycles']}")
PY

echo "=== [6/6] Error Gates & Help (E_PROFILE_STRIPPED, E_PROFILE_UNSUPPORTED_TARGET, PION_RT_LIB conflict) ==="
STRIP_ERR="$("$PIONC" build --profile -Wl,-x -o "$TMP/stripped_bin" "$ALLOC_RC" 2>&1 || true)"
printf '%s' "$STRIP_ERR" | grep -q 'E_PROFILE_STRIPPED' || {
  echo "FAIL: expected E_PROFILE_STRIPPED, got: $STRIP_ERR" >&2
  exit 1
}

WIN_ERR="$("$PIONC" build --profile --target amd64_win -o "$TMP/win_bin" "$ALLOC_RC" 2>&1 || true)"
printf '%s' "$WIN_ERR" | grep -q 'E_PROFILE_UNSUPPORTED_TARGET' || {
  echo "FAIL: expected E_PROFILE_UNSUPPORTED_TARGET, got: $WIN_ERR" >&2
  exit 1
}

CNT_WASM_ERR="$("$PIONC" run --target wasm32 --profile=counters --json "$ALLOC_RC" 2>&1 || true)"
printf '%s' "$CNT_WASM_ERR" | grep -q 'E_PROFILE_UNSUPPORTED_TARGET' || {
  echo "FAIL: expected E_PROFILE_UNSUPPORTED_TARGET for wasm32 --profile=counters, got: $CNT_WASM_ERR" >&2
  exit 1
}

CNT_WASM_BUILD_ERR="$("$PIONC" build --target wasm32 --profile=counters -o "$TMP/cnt_wasm.wasm" "$ALLOC_RC" 2>&1 || true)"
printf '%s' "$CNT_WASM_BUILD_ERR" | grep -q 'E_PROFILE_UNSUPPORTED_TARGET' || {
  echo "FAIL: expected E_PROFILE_UNSUPPORTED_TARGET for build --target wasm32 --profile=counters, got: $CNT_WASM_BUILD_ERR" >&2
  exit 1
}
if [ -e "$TMP/cnt_wasm.wasm" ]; then
  echo "FAIL: build --target wasm32 --profile=counters wrote an output" >&2
  exit 1
fi

RT_ERR="$(env -u PION_RT_PROF_LIB -u PION_RT_CLI_PROF_LIB PION_RT_LIB="$TMP/fake.a" "$PIONC" build --profile -o "$TMP/rt_bin" "$ALLOC_RC" 2>&1 || true)"
printf '%s' "$RT_ERR" | grep -q 'E_PROFILE_RT_CONFLICT' || {
  echo "FAIL: expected E_PROFILE_RT_CONFLICT, got: $RT_ERR" >&2
  exit 1
}

"$PIONC" profile --help | grep -q 'pionc profile summary'
"$PIONC" bench --help | grep -q 'pionc bench'

# CAS-hit .syms sidecar: warm CAS with --release first, then run --profile=alloc
wf > "$TMP/cas_syms.pion" <<'EOF'
fn cas_alloc_fn(n : Int) -> Int {
  let mut acc = 0
  let mut i = 0
  while i < n {
    let s = "cas_sym_item_" + i.to_string()
    acc = acc + s.length()
    i = i + 1
  }
  acc
}
pub fn main(_world : World) -> Int {
  if cas_alloc_fn(50) > 0 { 0 } else { 1 }
}
EOF
"$PIONC" run --release "$TMP/cas_syms.pion" > /dev/null
CAS_PROF_JSON="$("$PIONC" run --profile=alloc --sample-rate 1 --json "$TMP/cas_syms.pion")"
python3 -S - "$CAS_PROF_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
matches = [f for f in d["top_functions"] if "cas_alloc_fn" in f["name"]]
assert matches and matches[0]["file"].endswith("cas_syms.pion") and matches[0]["line"] == 1, f"CAS hit lost file/line: {d['top_functions']}"
print("OK CAS-hit .syms:", matches[0]["name"], matches[0]["file"], matches[0]["line"])
PY

# A user `extern "C"` export whose C name has a runtime prefix (`pion_str_`)
# is user code: its `.syms` `extern` row outranks the bare-name guess, so it
# keeps its own self allocation instead of being filed under runtime_std.
wf > "$TMP/ext_rtname.pion" <<'EOF'
pub extern "C" fn ext_mk(n : Int) -> Int = "pion_str_user_mk" {
  let mut acc = 0
  let mut i = 0
  while i < n {
    let s = "ext_item_" + i.to_string()
    acc = acc + s.length()
    i = i + 1
  }
  acc
}
pub fn main(_world : World) -> Int {
  if (unsafe { ext_mk(50) }) > 0 { 0 } else { 1 }
}
EOF
EXT_JSON="$("$PIONC" run --profile=alloc,rc --sample-rate 1 --json "$TMP/ext_rtname.pion")"
python3 -S - "$EXT_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
m = [f for f in d["top_functions"] if f["name"] == "ext_mk"]
assert m, "user extern missing: %s" % d["top_functions"]
f = m[0]
assert f["category"] == "user" and f["self_alloc_bytes"] > 0, "user extern misfiled: %s" % f
assert f["file"].endswith("ext_rtname.pion") and f["line"] == 1, f
print("OK user extern with runtime-prefixed C name: category=%s self_alloc_bytes=%d" % (f["category"], f["self_alloc_bytes"]))
PY

# Default build must not silently swallow -s when --profile is absent
if "$PIONC" build -s "$TMP/cas_syms.pion" >/dev/null 2>&1; then
  echo "FAIL: pionc build -s without --profile should fail (baseline behavior)" >&2
  exit 1
fi

# Native build_modes accuracy: --profile=alloc binary run with PION_PROF_MODES=4 must report rc_partial=true
"$PIONC" build --profile=alloc -o "$TMP/alloc_only_bin" "$ALLOC_RC"
PION_PROF_OUT="$TMP/rc_partial.raw" PION_PROF_MODES=4 PION_PROF_SAMPLE_RATE=1 "$TMP/alloc_only_bin"
RCP_JSON="$("$PIONC" profile summary "$TMP/rc_partial.raw" --json)"

# Immortal RC elimination must NOT be disabled by #ps: site tags under --profile=rc
wf > "$TMP/immortal_rc.pion" <<'EOF'
fn pick(i : Int) -> String {
  if i % 2 == 0 { "alpha_immortal" } else { "beta_immortal" }
}

pub fn main(_world : World) -> Int {
  let mut sum = 0
  let mut i = 0
  while i < 1000 {
    let s = pick(i)
    let t = s
    sum = sum + t.length()
    i = i + 1
  }
  if sum > 0 { 0 } else { 1 }
}
EOF
IMM_JSON="$("$PIONC" run --release --profile=rc --sample-rate 1 --json "$TMP/immortal_rc.pion")"
python3 -S - "$IMM_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["rc"]["immortal"] == 0, f"#ps: site tags broke static immortal RC elision: rc={d['rc']}"
print("OK immortal_rc: rc.immortal=0 (static immortal RC elimination preserved under --profile=rc)")
PY
python3 -S - "$RCP_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["build_modes"] == 3, f"expected build_modes==3 for --profile=alloc binary, got {d['build_modes']}"
assert d["rc_partial"] is True, f"expected rc_partial==True when running RC mode on alloc-only binary, got {d}"
print("OK native build_modes=3 rc_partial=True")
PY

# Multi-RC setup locals must stay alive across bench_loop and teardown (Native + Wasm32).
# Uses --iters 5 (multiple iterations, still <1ms) to reliably exercise loop-backedge RC lifetime.
wf > "$TMP/multi_rc_bench.pion" <<'EOF'
fn pair_len(a : String, b : String) -> Int {
  a.length() + b.length()
}

bench "multi_rc_setup" {
  let n = 42
  let a = "hello_world_" + n.to_string()
  let b = "foobar_baz_" + n.to_string()
  let mut acc = 0
  bench_loop {
    acc = acc + pair_len(a, b)
    black_box(acc)
  }
  if a.length() + b.length() == 0 { abort("bad_setup") }
}
EOF
MULTI_RC_JSON="$("$PIONC" bench --iters 5 --samples 1 --json "$TMP/multi_rc_bench.pion")"
python3 -S - "$MULTI_RC_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert len(d["benchmarks"]) == 1 and d["benchmarks"][0]["name"] == "multi_rc_setup", d
print("OK native multi-RC bench setup:", d["benchmarks"][0]["name"])
PY
if command -v node >/dev/null 2>&1; then
  WASM_MULTI_RC_JSON="$("$PIONC" bench --target wasm32 --iters 5 --samples 1 --json "$TMP/multi_rc_bench.pion")"
  python3 -S - "$WASM_MULTI_RC_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert len(d["benchmarks"]) == 1 and d["benchmarks"][0]["name"] == "multi_rc_setup", d
print("OK wasm32 multi-RC bench setup:", d["benchmarks"][0]["name"])
PY
fi
}

prof_half_b() {
TMP="$TMP_DIR"
ALLOC_RC="$FIX_DIR/fixtures/alloc_rc.pion"
CPU_HOT="$FIX_DIR/fixtures/cpu_hot.pion"
BENCH_SAMPLE="$FIX_DIR/fixtures/bench_sample.pion"

echo "=== [5/6] Wasm32 --profile=alloc,rc + --profile=cpu + pionc bench --target wasm32 ==="
if command -v node >/dev/null 2>&1; then
  WASM_ALLOC_JSON="$("$PIONC" run --target wasm32 --profile=alloc,rc --retained --sample-rate 1 --json "$ALLOC_RC")"
  WASM_CPU_JSON="$("$PIONC" run --target wasm32 --profile=cpu --json "$CPU_HOT")"
  WASM_BENCH_JSON="$("$PIONC" bench --target wasm32 --iters 1 --samples 1 --json "$BENCH_SAMPLE")"
  python3 -S - "$WASM_ALLOC_JSON" "$WASM_CPU_JSON" "$WASM_BENCH_JSON" <<'PY'
import json, sys
wa = json.loads(sys.argv[1])
wc = json.loads(sys.argv[2])
wb = json.loads(sys.argv[3])

assert wa["schema_version"] == 1 and wa["target"] == "wasm32", wa
assert wa["managed"]["alloc_count"] > 0, wa["managed"]
assert wa["managed"]["inuse_bytes"] == 0, f"wasm32 expected inuse_bytes==0, got {wa['managed']}"
assert wa["rc"]["inc"] > 0 and wa["rc"]["dec"] > 0, wa["rc"]

assert wc["schema_version"] == 1 and wc["target"] == "wasm32", wc
assert wc["cpu_stack_mode"] == "full", wc["cpu_stack_mode"]

assert wb["schema_version"] == 1 and wb["machine_fp"]["target"] == "wasm32", wb
assert len(wb["benchmarks"]) == 1 and wb["benchmarks"][0]["name"] == "work", wb
print(f"OK wasm32: alloc_count={wa['managed']['alloc_count']} inuse=0 cpu_mode={wc['cpu_stack_mode']} bench={wb['benchmarks'][0]['name']}")
PY
else
  echo "SKIP wasm32 (node not on PATH)"
fi

echo "=== [7/7] Regression Gates (bench+test index, CAS-hit .syms, strip pass-through, rc_partial, multi-bench --profile) ==="
wf > "$TMP/mixed_bt.pion" <<'EOF'
bench "b_first" {
  let x = 1 + 1
  let _ = black_box(x)
}

bench "b_second" {
  let y = 2 + 2
  let _ = black_box(y)
}

test "t_pass" {
  if 1 + 1 != 2 { abort("no") }
}

test "t_fail" {
  abort("expected_fail")
}
EOF
MIXED_JSON="$("$PIONC" test --json "$TMP/mixed_bt.pion" || true)"
python3 -S - "$MIXED_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["passed"] == 1 and d["failed"] == 1, d
tests = [(t["name"], t["ok"]) for t in d["tests"]]
assert tests == [("t_pass", True), ("t_fail", False)], f"bench shifted test indices: {tests}"
print("OK mixed bench+test: exact indices", tests)
PY

if "$PIONC" bench --profile=alloc --iters 1 "$TMP/mixed_bt.pion" >/dev/null 2>&1; then
  echo "FAIL: multi-bench --profile without --filter must fail" >&2
  exit 1
fi

# `--filter` parity with `pionc test`: repeated literal OR, zero matches fail
# unless --allow-empty, a bare --filter is an error, `|` gets a not-a-regex hint.
wf > "$TMP/filter_bench.pion" <<'EOF'
fn filter_alloc(k : Int) -> Int {
  let s = "filter_item_" + k.to_string()
  s.length()
}

bench "alpha" {
  bench_loop {
    black_box(filter_alloc(7))
  }
}

bench "alpha_x" {
  bench_loop {
    black_box(1 + 2)
  }
}

bench "beta" {
  bench_loop {
    black_box(3 + 4)
  }
}

pub fn main(_world : World) -> Int {
  0
}
EOF
FB="$TMP/filter_bench.pion"
OR_JSON="$("$PIONC" bench --iters 1 --samples 1 --json --filter alpha_x --filter=beta "$FB")"
OR_TXT="$("$PIONC" bench --iters 1 --samples 1 --filter alpha_x --filter beta "$FB")"
NONE_RC=0
NONE_JSON="$("$PIONC" bench --iters 1 --samples 1 --json --filter no_such_bench "$FB" 2>/dev/null)" || NONE_RC=$?
NONE_TXT_RC=0
NONE_TXT="$("$PIONC" bench --iters 1 --samples 1 --filter no_such_bench "$FB" 2>&1)" || NONE_TXT_RC=$?
PIPE_RC=0
PIPE_JSON="$("$PIONC" bench --iters 1 --samples 1 --json --filter 'alpha_x|beta' "$FB" 2>/dev/null)" || PIPE_RC=$?
EMPTY_JSON="$("$PIONC" bench --iters 1 --samples 1 --json --filter no_such_bench --allow-empty "$FB")"
EMPTY_TXT="$("$PIONC" bench --iters 1 --samples 1 --filter no_such_bench --allow-empty "$FB")"
BARE_RC=0
BARE_JSON="$("$PIONC" bench --iters 1 --samples 1 --json "$FB" --filter 2>/dev/null)" || BARE_RC=$?
AMB_RC=0
AMB_JSON="$("$PIONC" bench --profile=alloc --iters 1 --json --filter alpha --filter beta "$FB" 2>/dev/null)" || AMB_RC=$?
EXACT_JSON="$("$PIONC" bench --profile=alloc --sample-rate 1 --iters 3 --json --filter alpha --filter alpha_ "$FB")"
python3 -S - "$OR_JSON" "$OR_TXT" "$NONE_RC" "$NONE_JSON" "$NONE_TXT_RC" "$NONE_TXT" "$PIPE_RC" "$PIPE_JSON" \
  "$EMPTY_JSON" "$EMPTY_TXT" "$BARE_RC" "$BARE_JSON" "$AMB_RC" "$AMB_JSON" "$EXACT_JSON" <<'PY'
import json, sys
a = sys.argv
orj = json.loads(a[1])
assert sorted(b["name"] for b in orj["benchmarks"]) == ["alpha_x", "beta"], orj
assert "alpha_x" in a[2] and "beta" in a[2] and "\nalpha " not in a[2], a[2]
assert int(a[3]) != 0, "zero-match --filter must fail (--json)"
none = json.loads(a[4])
assert none["ok"] is False, none
assert "0 of 3 benchmarks in" in none["error"] and "pass --allow-empty" in none["error"], none
assert "not a regex" not in none["error"], none
assert int(a[5]) != 0 and "0 of 3 benchmarks in" in a[6], (a[5], a[6])
assert int(a[7]) != 0, "--filter 'a|b' must fail"
pipe = json.loads(a[8])
assert pipe["ok"] is False and "not a regex" in pipe["error"], pipe
empty = json.loads(a[9])
assert empty["benchmarks"] == [], empty
assert "no benchmarks matched" in a[10], a[10]
assert int(a[11]) != 0, "bare --filter must fail"
bare = json.loads(a[12])
assert bare["ok"] is False and "--filter requires a value" in bare["error"], bare
assert int(a[13]) != 0, "--profile with two exact names must fail"
amb = json.loads(a[14])
assert amb["ok"] is False and "single matched benchmark" in amb["error"], amb
ex = json.loads(a[15])
# Only `alpha` equals a --filter exactly: its bench_loop allocates 1 string per iteration.
assert ex["managed"]["alloc_count"] == 3, ex["managed"]
print("OK bench --filter: repeated OR, zero-match failure + regex hint, --allow-empty, bare --filter, --profile exact pick")
PY

# `pionc bench` skips `*_test.pion` (SPEC.md §3.2, §5.8): when it discovers no
# bench at all, it says how many test files it skipped and where benches go.
mkdir -p "$TMP/tbh/pkg/src" "$TMP/tbh/dir" "$TMP/tbh/prod/src"
wf > "$TMP/tbh/pkg/pion.toml" <<'EOF'
[package]
name = "tbh_pkg"
version = "0.1.0"
EOF
wf > "$TMP/tbh/pkg/src/main.pion" <<'EOF'
pub fn tbh_value(n : Int) -> Int {
  n + 1
}

pub fn main(_world : World) -> Int {
  if tbh_value(1) == 2 { 0 } else { 1 }
}
EOF
wf > "$TMP/tbh/pkg/src/foo_test.pion" <<'EOF'
bench "hidden_b" {
  bench_loop {
    black_box(tbh_value(3))
  }
}
EOF
cp "$TMP/tbh/pkg/src/main.pion" "$TMP/tbh/dir/lib.pion"
cp "$TMP/tbh/pkg/src/foo_test.pion" "$TMP/tbh/dir/foo_test.pion"
cp "$TMP/tbh/pkg/pion.toml" "$TMP/tbh/prod/pion.toml"
cat "$TMP/tbh/pkg/src/main.pion" > "$TMP/tbh/prod/src/main.pion"
wf >> "$TMP/tbh/prod/src/main.pion" <<'EOF'

bench "visible_b" {
  bench_loop {
    black_box(tbh_value(4))
  }
}
EOF
cp "$TMP/tbh/pkg/src/foo_test.pion" "$TMP/tbh/prod/src/foo_test.pion"
cp "$TMP/tbh/pkg/src/main.pion" "$TMP/tbh/single.pion"
TBH="$TMP/tbh/pkg"
"$PIONC" bench --iters 1 --samples 1 "$TBH" >"$TMP/tbh/txt.out" 2>"$TMP/tbh/txt.err"
"$PIONC" bench --iters 1 --samples 1 --json "$TBH" >"$TMP/tbh/json.out" 2>"$TMP/tbh/json.err"
TBH_F_RC=0
"$PIONC" bench --iters 1 --samples 1 --filter hidden_b "$TBH" >/dev/null 2>"$TMP/tbh/f.err" || TBH_F_RC=$?
TBH_FJ_RC=0
"$PIONC" bench --iters 1 --samples 1 --json --filter hidden_b "$TBH" >"$TMP/tbh/fj.out" 2>/dev/null || TBH_FJ_RC=$?
"$PIONC" bench --iters 1 --samples 1 "$TMP/tbh/dir" >"$TMP/tbh/dir.out" 2>"$TMP/tbh/dir.err"
TBH_P_RC=0
"$PIONC" bench --iters 1 --samples 1 --json --filter no_such_bench "$TMP/tbh/prod" >"$TMP/tbh/p.out" 2>/dev/null || TBH_P_RC=$?
"$PIONC" bench --iters 1 --samples 1 "$TMP/tbh/single.pion" >"$TMP/tbh/single.out" 2>"$TMP/tbh/single.err"
: >"$TMP/tbh/wasm.err"
if command -v node >/dev/null 2>&1; then
  "$PIONC" bench --target wasm32 --iters 1 --samples 1 "$TBH" >/dev/null 2>"$TMP/tbh/wasm.err"
  echo wasm >"$TMP/tbh/wasm.ran"
fi
python3 -S - "$TMP/tbh" "$TBH_F_RC" "$TBH_FJ_RC" "$TBH_P_RC" <<'PY'
import json, os, sys
d = sys.argv[1]
rd = lambda n: open(os.path.join(d, n)).read()
hint = "1 *_test.pion file(s) skipped by pionc bench"
assert "no benchmarks matched" in rd("txt.out"), rd("txt.out")
assert hint in rd("txt.err") and "*_bench.pion" in rd("txt.err"), rd("txt.err")
j = json.loads(rd("json.out"))
assert j["benchmarks"] == [] and rd("json.err") == "", (j, rd("json.err"))
assert int(sys.argv[2]) != 0 and "0 of 0 benchmarks" in rd("f.err") and hint in rd("f.err"), (sys.argv[2], rd("f.err"))
fj = json.loads(rd("fj.out"))
assert int(sys.argv[3]) != 0 and fj["ok"] is False, fj
assert "0 of 0 benchmarks" in fj["error"] and hint in fj["error"], fj
assert "no benchmarks matched" in rd("dir.out") and hint in rd("dir.err"), rd("dir.err")
p = json.loads(rd("p.out"))
assert int(sys.argv[4]) != 0 and "0 of 1 benchmarks" in p["error"], p
assert "skipped by pionc bench" not in p["error"], p
assert "no benchmarks matched" in rd("single.out") and "skipped by pionc bench" not in rd("single.err"), rd("single.err")
if os.path.exists(os.path.join(d, "wasm.ran")):
    assert hint in rd("wasm.err"), rd("wasm.err")
print("OK bench skips *_test.pion: text note, clean --json, --filter error hint, manifestless dir, no hint when benches exist or for a file target")
PY

# Two packages with two closures each: every closure on the stack keeps its own row and its
# own package's file:line (unit-local closure symbols may repeat across units).
mkdir -p "$TMP/xclo/app/src" "$TMP/xclo/dep/src"
wf > "$TMP/xclo/dep/pion.toml" <<'EOF'
[package]
name = "dep"
version = "0.1.0"
EOF
wf > "$TMP/xclo/app/pion.toml" <<'EOF'
[package]
name = "app"
version = "0.1.0"

[dependencies]
dep = { path = "../dep" }
EOF
wf > "$TMP/xclo/dep/src/lib.pion" <<'EOF'
pub fn dep_make(n : Int) -> Array[String] {
  let out : Array[String] = []
  let f = fn(i : Int) -> String { let s = "dep_a_" + i.to_string(); if s.length() > 0 { s } else { "" } }
  let g = fn(i : Int) -> String { (i * 2).to_string() }
  let fns : Array[(Int) -> String] = [f, g]
  let mut i = 0
  while i < n {
    out.push(fns[0](i))
    out.push(fns[1](i))
    i = i + 1
  }
  out
}
EOF
wf > "$TMP/xclo/app/src/main.pion" <<'EOF'
import "dep" as d

fn app_make(n : Int) -> Array[String] {
  let out : Array[String] = []
  let f = fn(i : Int) -> String { let s = "app_a_" + i.to_string(); if s.length() > 0 { s } else { "" } }
  let g = fn(i : Int) -> String { i.to_string() }
  let fns : Array[(Int) -> String] = [f, g]
  let mut i = 0
  while i < n {
    out.push(fns[0](i))
    out.push(fns[1](i))
    i = i + 1
  }
  out
}

pub fn main(_world : World) -> Int {
  let a = app_make(300)
  let b = d::dep_make(500)
  if a.length() + b.length() > 0 { 0 } else { 1 }
}
EOF
# A plain --release build first caches the packages' objects without `.syms`:
# the profiled build must still name every package's functions and closures.
(cd "$TMP/xclo/app" && "$PIONC" build --release -o "$TMP/xclo_rel" .) > /dev/null
XCLO_JSON="$(cd "$TMP/xclo/app" && "$PIONC" run --profile=alloc --sample-rate 1 --json .)"
python3 -S - "$XCLO_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
clo = [f for f in d["top_functions"] if f["name"].startswith("closure#")]
got = sorted((f["file"].replace("\\", "/").split("/")[-1], f["line"], f["alloc_count"]) for f in clo)
# app calls each closure 300 times, dep 500 times; native concat elides the
# intermediate to_string() heap alloc, so both closures allocate once per call.
# (Every closure body differs: closures with the same body share one function,
# in a package and across packages, so they would share one entry.)
# `g` (`to_string()` as its last call) leaves through a tail jump (Linux and
# macOS, where this runs), so it is not on the stack when the runtime
# allocates: its allocations count to its caller, beside the caller's own 2.
# Single-byte ASCII `"0".."9"` strings reuse the immortal table (0 allocs):
# app_make skips 10 (`i = 0..9`: 302 -> 292) and dep_make skips 5
# (`i = 0..4` -> `0,2,4,6,8`: 502 -> 497).
want = sorted([("main.pion", 5, 300), ("lib.pion", 3, 500)])
mk = {f["name"]: f["alloc_count"] for f in d["top_functions"] if f["name"] in ("app_make", "dep_make")}
assert mk == {"app_make": 292, "dep_make": 497}, "tail-called closure attribution: %s" % mk
assert got == want, "cross-package closure attribution: got %s want %s" % (got, want)
fns = {f["name"]: f["file"].replace("\\", "/").split("/")[-1] for f in d["top_functions"] if f["name"] in ("dep_make", "app_make")}
assert fns == {"dep_make": "lib.pion", "app_make": "main.pion"}, "dependency functions lost file:line: %s" % (fns,)
print("OK cross-package closures:", got)
PY

# The same closure body in two packages: one content-named `weak` function
# under the plain --release objects (--profile=alloc reuses them), whose one
# row names no single file:line; --profile=rc folds nothing, so each package's
# site keeps its own row. (Reading `s.length()` after concat prevents tail-call
# optimization on ARM64 as well as x86_64, keeping the closure on the stack.)
mkdir -p "$TMP/xsame/app/src" "$TMP/xsame/dep/src"
cp "$TMP/xclo/dep/pion.toml" "$TMP/xsame/dep/pion.toml"
cp "$TMP/xclo/app/pion.toml" "$TMP/xsame/app/pion.toml"
wf > "$TMP/xsame/dep/src/lib.pion" <<'EOF'
pub fn dep_make(n : Int) -> Array[String] {
  let out : Array[String] = []
  let g = fn(i : Int) -> String { let s = "n" + i.to_string(); if s.length() > 0 { s } else { "" } }
  let fns : Array[(Int) -> String] = [g]
  let mut i = 0
  while i < n {
    out.push(fns[0](i))
    i = i + 1
  }
  out
}
EOF
wf > "$TMP/xsame/app/src/main.pion" <<'EOF'
import "dep" as d

fn app_make(n : Int) -> Array[String] {
  let out : Array[String] = []
  let g = fn(i : Int) -> String { let s = "n" + i.to_string(); if s.length() > 0 { s } else { "" } }
  let fns : Array[(Int) -> String] = [g]
  let mut i = 0
  while i < n {
    out.push(fns[0](i))
    i = i + 1
  }
  out
}

pub fn main(_world : World) -> Int {
  let a = app_make(300)
  let b = d::dep_make(500)
  if a.length() + b.length() > 0 { 0 } else { 1 }
}
EOF
XSAME_JSON="$(cd "$TMP/xsame/app" && "$PIONC" run --profile=alloc --sample-rate 1 --json .)"
XSAME_RC_JSON="$(cd "$TMP/xsame/app" && "$PIONC" run --profile=alloc,rc --sample-rate 1 --json .)"
python3 -S - "$XSAME_JSON" "$XSAME_RC_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
clo = [f for f in d["top_functions"] if f["name"].startswith("closure#")]
got = [(f["name"][:9], f["file"], f["line"], f["alloc_count"]) for f in clo]
assert got == [("closure#h", "", 0, 800)], "shared closure body: got %s" % (got,)
r = json.loads(sys.argv[2])
clo = [f for f in r["top_functions"] if f["name"].startswith("closure#")]
got_rc = sorted((f["file"].replace("\\", "/").split("/")[-1], f["line"], f["alloc_count"]) for f in clo)
assert got_rc == [("lib.pion", 3, 500), ("main.pion", 5, 300)], "--profile=rc keeps each site: got %s" % (got_rc,)
print("OK same closure body across packages:", got, got_rc)
PY

# Deep call stacks (100 non-tail frames) keep the entry frames: `main`'s
# cumulative CPU covers every sample, nothing truncated (limit: 128 frames).
wf > "$TMP/deep_cpu.pion" <<'EOF'
fn burn(iters : Int) -> Int64 {
  let mut acc = 1L
  let mut i = 0
  while i < iters {
    acc = (acc * 1103515245L + 12345L) & 0x7fffffffL
    i = i + 1
  }
  acc
}

fn descend(depth : Int, iters : Int) -> Int64 {
  if depth == 0 {
    burn(iters)
  } else {
    let r = descend(depth - 1, iters)
    if r > 5L { r - 1L } else { r + 2L }
  }
}

pub fn main(_world : World) -> Int {
  let mut total = 0L
  let mut round = 0
  while round < 300 {
    total = total + descend(100, 1000000)
    round = round + 1
  }
  if total >= 0L { 0 } else { 1 }
}
EOF
# An exported PION_PROF_HZ is the --profile-hz default (it used to be replaced
# by 997).
DEEP_JSON="$(PION_PROF_HZ=500 "$PIONC" run --profile=cpu --json "$TMP/deep_cpu.pion")"
python3 -S - "$DEEP_JSON" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["effective_cpu_interval_us"] == 2000, "PION_PROF_HZ=500 ignored: %s" % d["effective_cpu_interval_us"]
# `full` says that no stack of a sample ended early (one in the C library may).
assert d["cpu_stack_mode"] == ("partial" if d["incomplete_stacks"]["cpu"] else "full"), (d["cpu_stack_mode"], d["incomplete_stacks"])
assert d.get("alloc_reasons", []) == [] and d.get("rc_reasons", []) == [], "cpu-only profile must not emit site attribution: %s" % (d,)
assert d["truncated_stacks"]["cpu"] == 0, d["truncated_stacks"]
assert d["total_cpu_samples"] >= 1 and d["observed_cpu_interval_us"] >= 1, d
mains = [f for f in d["top_functions"] if f["name"] == "main" and f["category"] == "user"]
assert mains and mains[0]["cum_cpu_pct"] > 99.0, "deep stack lost main: %s" % (mains,)
print("OK deep stacks: main cum=%.1f%% samples=%d observed_interval_us=%d" % (mains[0]["cum_cpu_pct"], d["total_cpu_samples"], d["observed_cpu_interval_us"]))
PY

}

e2e_pair prof_half_a prof_half_b

T1_MS="$(python3 -S -c 'import time; print(int(time.time()*1000))')"
ELAPSED_MS=$((T1_MS - T0_MS))
echo "ALL PROF & BENCH E2E TESTS PASSED in ${ELAPSED_MS}ms!"
