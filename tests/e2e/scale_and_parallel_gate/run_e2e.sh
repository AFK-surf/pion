#!/bin/sh
# Deterministic O(N^2) complexity scaling gate & anti-silent-serial parallel contract gate.
# Uses compiler-emitted deterministic counters (PION_SCALE_METRICS_OUT) rather than
# noisy wall-clock ratios so shared CI runners get zero false positives while catching
# any quadratic blowup (4N/N ~ 16x vs linear 4x) or silent serial fallback.
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

python3 -S - "$PIONC" "$TMP_DIR" <<'PYEOF'
from __future__ import annotations
import json
import os
import re
import platform
import subprocess
import sys

PIONC = sys.argv[1]
TMP = sys.argv[2]


def write_file(path: str, content: str) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        f.write(content)


def run_pionc(args, cwd: str, cas_dir: str, metrics_file: str = "", extra_env=None, expect_fail: bool = False):
    env = dict(os.environ)
    env["PION_CACHE_DIR"] = cas_dir
    if metrics_file:
        env["PION_SCALE_METRICS_OUT"] = metrics_file
    else:
        env.pop("PION_SCALE_METRICS_OUT", None)
    if extra_env:
        env.update(extra_env)
    p = subprocess.run([PIONC] + args, cwd=cwd, env=env, capture_output=True, text=True)
    if expect_fail:
        if p.returncode == 0:
            raise AssertionError(f"expected failure for {args}, but exited 0\nstdout={p.stdout}\nstderr={p.stderr}")
        return p
    if p.returncode != 0:
        raise AssertionError(f"command failed (rc={p.returncode}): {args}\nstdout={p.stdout}\nstderr={p.stderr}")
    return p


def read_metrics(metrics_file: str) -> list[dict]:
    if not os.path.isfile(metrics_file):
        raise AssertionError(f"metrics file was not written: {metrics_file}")
    rows = []
    with open(metrics_file, "r", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if line:
                rows.append(json.loads(line))
    if not rows:
        raise AssertionError(f"metrics file was empty: {metrics_file}")
    return rows


def sum_metric(rows: list[dict], key: str) -> int:
    return sum(int(r.get(key, 0)) for r in rows)


def max_metric(rows: list[dict], key: str) -> int:
    return max(int(r.get(key, 0)) for r in rows)


def check_linear_ratio(label: str, n1: int, n4: int, max_ratio: float = 6.5) -> None:
    if n1 <= 0:
        raise AssertionError(f"{label}: baseline N count must be > 0, got {n1}")
    ratio = n4 / n1
    print(f"  [{label}] N={n1} -> 4N={n4} (ratio={ratio:.2f}x, limit<={max_ratio:.1f}x)")
    if ratio > max_ratio:
        raise AssertionError(
            f"QUADRATIC REGRESSION in {label}: N={n1}, 4N={n4}, ratio={ratio:.2f}x > {max_ratio:.1f}x"
        )


# ---------------------------------------------------------------------------
# Gate 1: Impl method resolution scaling (N=60 vs 4N=240 structs + trait impls)
# With O(1) impls_by_target, 4N/N ~= 4.0x; linear scan over impl_keys is ~16.0x.
# ---------------------------------------------------------------------------
def build_impl_ws(root: str, n: int) -> None:
    write_file(
        os.path.join(root, "pion.toml"),
        '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\nlib = { path = "lib" }\n',
    )
    write_file(
        os.path.join(root, "lib", "pion.toml"),
        '[package]\nname = "lib"\nversion = "0.1.0"\n',
    )
    lib_lines = ["pub trait Score {\n  fn score(self : Self) -> Int\n}\n"]
    app_lines = ['import "lib"\n\nfn main() -> Unit {\n  let mut acc = 0\n']
    for i in range(n):
        lib_lines.append(
            f"pub struct S{i} {{ v : Int }}\n"
            f"impl Score for S{i} {{\n"
            f"  fn score(self : S{i}) -> Int {{ self.v + {i} }}\n"
            f"}}\n"
        )
        app_lines.append(
            f"  let x{i} = lib::S{i}::{{ v: {i} }}\n"
            f"  acc = acc + x{i}.score()\n"
        )
    app_lines.append('  if acc < 0 { panic("unreachable") }\n}\n')
    write_file(os.path.join(root, "lib", "lib.pion"), "".join(lib_lines))
    write_file(os.path.join(root, "main.pion"), "".join(app_lines))


print("=== Gate 1: Impl resolution O(N^2) scaling (N=60 vs 4N=240) ===")
ws1_n = os.path.join(TMP, "g1_n")
ws1_4n = os.path.join(TMP, "g1_4n")
build_impl_ws(ws1_n, 60)
build_impl_ws(ws1_4n, 240)
m1_n = os.path.join(TMP, "m1_n.jsonl")
m1_4n = os.path.join(TMP, "m1_4n.jsonl")
run_pionc(["build", "--release", "--jobs", "1", "-o", os.path.join(TMP, "g1_n.bin"), "."], ws1_n, os.path.join(TMP, "cas1_n"), m1_n)
run_pionc(["build", "--release", "--jobs", "1", "-o", os.path.join(TMP, "g1_4n.bin"), "."], ws1_4n, os.path.join(TMP, "cas1_4n"), m1_4n)
r1_n = read_metrics(m1_n)
r1_4n = read_metrics(m1_4n)
check_linear_ratio("impl_steps", sum_metric(r1_n, "impl_steps"), sum_metric(r1_4n, "impl_steps"), 6.0)
check_linear_ratio("ssa_lines", sum_metric(r1_n, "ssa_lines"), sum_metric(r1_4n, "ssa_lines"), 6.0)


# ---------------------------------------------------------------------------
# Gate 2: Test harness mega-function & SSA pass scaling (N=80 vs 4N=320 tests)
# Guards O(1) $__pion_test_fns dispatch table (max_fn_blocks must stay <= 32)
# and linear dedup/inline_rc pass work.
# ---------------------------------------------------------------------------
def build_test_pkg(root: str, n: int) -> None:
    write_file(os.path.join(root, "pion.toml"), '[package]\nname = "tsuite"\nversion = "0.1.0"\n')
    lines = ['fn helper(x : Int) -> String {\n  "val_" + x.to_string()\n}\n']
    for i in range(n):
        lines.append(
            f'test "case_{i}" {{\n'
            f'  let s = helper({i})\n'
            f'  if s.length() == 0 {{ panic("bad") }}\n'
            f'}}\n'
        )
    write_file(os.path.join(root, "lib_test.pion"), "".join(lines))


print("=== Gate 2: Test harness max_fn_blocks & SSA pass scaling (N=80 vs 4N=320) ===")
ws2_n = os.path.join(TMP, "g2_n")
ws2_4n = os.path.join(TMP, "g2_4n")
build_test_pkg(ws2_n, 80)
build_test_pkg(ws2_4n, 320)
m2_n = os.path.join(TMP, "m2_n.jsonl")
m2_4n = os.path.join(TMP, "m2_4n.jsonl")
run_pionc(["test", "--release", "--jobs", "1", "--filter", "case_0", "."], ws2_n, os.path.join(TMP, "cas2_n"), m2_n)
run_pionc(["test", "--release", "--jobs", "1", "--filter", "case_0", "."], ws2_4n, os.path.join(TMP, "cas2_4n"), m2_4n)
r2_n = read_metrics(m2_n)
r2_4n = read_metrics(m2_4n)
max_blk_4n = max_metric(r2_4n, "max_fn_blocks")
print(f"  [test_max_fn_blocks] 4N(320 tests) max_fn_blocks={max_blk_4n} (limit<=64)")
if max_blk_4n > 64:
    raise AssertionError(f"MEGA-FUNCTION REGRESSION: 320 tests produced a function with {max_blk_4n} blocks (>64)")
check_linear_ratio("dedup_fn_scans", sum_metric(r2_n, "dedup_fn_scans"), sum_metric(r2_4n, "dedup_fn_scans"), 6.5)
check_linear_ratio("irc_fn_lines", sum_metric(r2_n, "irc_fn_lines"), sum_metric(r2_4n, "irc_fn_lines"), 6.5)


# ---------------------------------------------------------------------------
# Gate 3: Cross-package inlining & `xpkg_priv_methods` cache scaling
#   3A: Scales BOTH dependency methods/impls and pub inlineable helpers (each
#       calling a method `b.get()`, which hits `xpkg_sym_has_priv_method`) from
#       N=40 to 4N=160. Disabling `xpkg_priv_methods_ready` causes O(N^2) ~16x.
#   3B: Calls the same 8-stmt pub helper 300 times to verify `xpkg_pub_inl_cache`
#       and `xpkg_inl_cost_cache` amortize to O(1) per repeated call site
#       (disabling those caches spikes steps > 5,000 vs <= 1,200 cached).
# ---------------------------------------------------------------------------
def build_xpkg_scale_ws(root: str, n: int) -> None:
    write_file(
        os.path.join(root, "pion.toml"),
        '[package]\nname = "caller"\nversion = "0.1.0"\n\n[dependencies]\nutil = { path = "util" }\n',
    )
    write_file(
        os.path.join(root, "util", "pion.toml"),
        '[package]\nname = "util"\nversion = "0.1.0"\n',
    )
    util_lines = [
        "pub struct Boxed { x : Int }\n"
        "pub fn Boxed::get(self : Boxed) -> Int { self.x }\n"
        "pub trait Tag {\n  fn tag(self : Self) -> Int\n}\n"
    ]
    for i in range(n):
        util_lines.append(
            f"pub struct T{i} {{ v : Int }}\n"
            f"impl Tag for T{i} {{ fn tag(self : T{i}) -> Int {{ self.v + {i} }} }}\n"
            f"fn priv_m{i}(self : Boxed) -> Int {{ self.x + {i} }}\n"
            f"pub fn f{i}(b : Boxed) -> Int {{ b.get() + {i} }}\n"
        )
    write_file(os.path.join(root, "util", "lib.pion"), "".join(util_lines))
    app_lines = [
        'import "util"\n\nfn main() -> Unit {\n'
        "  let b = util::Boxed::{ x: 7 }\n"
        "  let mut acc = 0\n"
    ]
    for i in range(n):
        app_lines.append(f"  acc = acc + util::f{i}(b)\n")
    app_lines.append('  if acc < 0 { panic("unreachable") }\n}\n')
    write_file(os.path.join(root, "main.pion"), "".join(app_lines))


def build_xpkg_repeat_ws(root: str, n_calls: int) -> None:
    write_file(
        os.path.join(root, "pion.toml"),
        '[package]\nname = "caller_rep"\nversion = "0.1.0"\n\n[dependencies]\nutil = { path = "util" }\n',
    )
    write_file(
        os.path.join(root, "util", "pion.toml"),
        '[package]\nname = "util"\nversion = "0.1.0"\n',
    )
    write_file(
        os.path.join(root, "util", "lib.pion"),
        "pub struct Boxed { x : Int }\n"
        "pub fn Boxed::get(self : Boxed) -> Int { self.x }\n"
        "pub fn hot(b : Boxed, a : Int) -> Int {\n"
        "  let v1 = b.get() + a\n"
        "  let v2 = v1 + 1\n"
        "  let v3 = v2 + 2\n"
        "  let v4 = v3 + 3\n"
        "  let v5 = v4 + 4\n"
        "  let v6 = v5 + 5\n"
        "  let v7 = v6 + 6\n"
        "  v7 + 7\n"
        "}\n",
    )
    app_lines = [
        'import "util"\n\nfn main() -> Unit {\n'
        "  let b = util::Boxed::{ x: 3 }\n"
        "  let mut acc = 0\n"
    ]
    for _ in range(n_calls):
        app_lines.append("  acc = util::hot(b, acc)\n")
    app_lines.append('  if acc < 0 { panic("unreachable") }\n}\n')
    write_file(os.path.join(root, "main.pion"), "".join(app_lines))


def build_xpkg_priv_repeat_ws(root: str, n_calls: int) -> None:
    write_file(
        os.path.join(root, "pion.toml"),
        '[package]\nname = "caller_priv_rep"\nversion = "0.1.0"\n\n[dependencies]\nutil = { path = "util" }\n',
    )
    write_file(
        os.path.join(root, "util", "pion.toml"),
        '[package]\nname = "util"\nversion = "0.1.0"\n',
    )
    util_lines = [
        "fn priv_leaf(a : Int) -> Option[Int] {\n"
        "  let p1 = a + 1\n"
        "  let p2 = p1 + 2\n"
        "  let p3 = p2 + 3\n"
        "  let p4 = p3 + 4\n"
        "  let p5 = p4 + 5\n"
        "  let p6 = p5 + 6\n"
        "  let p7 = p6 + 7\n"
        "  Some(p7 + 8)\n"
        "}\n"
        "pub fn gen_hot[T](a : Int, _tag : T) -> Int {\n"
        "  let mut acc = a\n"
    ]
    for _ in range(n_calls):
        util_lines.append("  match priv_leaf(acc) { Some(v) => acc = v, None => () }\n")
    util_lines.append("  acc\n}\n")
    write_file(os.path.join(root, "util", "lib.pion"), "".join(util_lines))
    write_file(
        os.path.join(root, "main.pion"),
        'import "util"\n\nfn main() -> Unit {\n'
        '  if util::gen_hot(1, 0) < 0 { panic("unreachable") }\n'
        "}\n",
    )


print("=== Gate 3: Cross-package inlining & priv_methods cache scaling ===")
ws3_n = os.path.join(TMP, "g3_n")
ws3_4n = os.path.join(TMP, "g3_4n")
build_xpkg_scale_ws(ws3_n, 40)
build_xpkg_scale_ws(ws3_4n, 160)
m3_n = os.path.join(TMP, "m3_n.jsonl")
m3_4n = os.path.join(TMP, "m3_4n.jsonl")
run_pionc(["build", "--release", "--jobs", "1", "-o", os.path.join(TMP, "g3_n.bin"), "."], ws3_n, os.path.join(TMP, "cas3_n"), m3_n)
run_pionc(["build", "--release", "--jobs", "1", "-o", os.path.join(TMP, "g3_4n.bin"), "."], ws3_4n, os.path.join(TMP, "cas3_4n"), m3_4n)
r3_n = read_metrics(m3_n)
r3_4n = read_metrics(m3_4n)
check_linear_ratio("xpkg_priv_methods_and_inl", sum_metric(r3_n, "xpkg_scan_steps"), sum_metric(r3_4n, "xpkg_scan_steps"), 6.0)

ws3_rep = os.path.join(TMP, "g3_rep")
build_xpkg_repeat_ws(ws3_rep, 300)
m3_rep = os.path.join(TMP, "m3_rep.jsonl")
run_pionc(["build", "--release", "--jobs", "1", "-o", os.path.join(TMP, "g3_rep.bin"), "."], ws3_rep, os.path.join(TMP, "cas3_rep"), m3_rep)
rep_steps = sum_metric(read_metrics(m3_rep), "xpkg_scan_steps")
print(f"  [xpkg_repeat_cache] 300 calls to 8-stmt helper -> xpkg_scan_steps={rep_steps} (limit<=1200)")
if rep_steps <= 0 or rep_steps > 1200:
    raise AssertionError(
        f"XPKG INLINE CACHE REGRESSION: 300 repeated calls took {rep_steps} scan steps (expected 1..1200)"
    )

ws3_priv_rep = os.path.join(TMP, "g3_priv_rep")
build_xpkg_priv_repeat_ws(ws3_priv_rep, 200)
m3_priv_rep = os.path.join(TMP, "m3_priv_rep.jsonl")
run_pionc(["build", "--release", "--jobs", "1", "-o", os.path.join(TMP, "g3_priv_rep.bin"), "."], ws3_priv_rep, os.path.join(TMP, "cas3_priv_rep"), m3_priv_rep)
priv_rep_steps = sum_metric(read_metrics(m3_priv_rep), "xpkg_scan_steps")
print(f"  [xpkg_priv_repeat_cache] 200 calls to 8-stmt priv leaf -> xpkg_scan_steps={priv_rep_steps} (limit<=1600)")
if priv_rep_steps <= 0 or priv_rep_steps > 1600:
    raise AssertionError(
        f"XPKG PRIV INLINE CACHE REGRESSION: 200 repeated calls took {priv_rep_steps} scan steps (expected 1..1600)"
    )


# ---------------------------------------------------------------------------
# Gate 4: Anti-silent-serial parallel contract (wide 4-sibling cold DAG)
# Verifies real multi-process worker dispatch, concurrent workers >= 2,
# overlapped QBE, serial_fallback_reason == "none", and PION_STRICT_PARALLEL=1
# loud rejection of monolithic --emit-ssa on multi-file builds.
# ---------------------------------------------------------------------------
def build_wide_ws(root: str) -> None:
    write_file(
        os.path.join(root, "pion.toml"),
        '[package]\nname = "wide_app"\nversion = "0.1.0"\n\n[dependencies]\n'
        'sib0 = { path = "sib0" }\nsib1 = { path = "sib1" }\n'
        'sib2 = { path = "sib2" }\nsib3 = { path = "sib3" }\n',
    )
    write_file(os.path.join(root, "base", "pion.toml"), '[package]\nname = "base"\nversion = "0.1.0"\n')
    write_file(os.path.join(root, "base", "lib.pion"), "pub fn base_add(a : Int, b : Int) -> Int { a + b }\n")
    for s in range(4):
        write_file(
            os.path.join(root, f"sib{s}", "pion.toml"),
            f'[package]\nname = "sib{s}"\nversion = "0.1.0"\n\n[dependencies]\nbase = {{ path = "../base" }}\n',
        )
        # > 20 KB source per sibling so default thresholds dispatch real workers.
        body = ['import "base"\n\n']
        for k in range(180):
            body.append(
                f"pub fn work_{s}_{k}(x : Int) -> Int {{\n"
                f"  let a = base::base_add(x, {k + s * 1000})\n"
                f"  let b = base::base_add(a, {k * 3 + 1})\n"
                f"  if b > 0 {{ b + {k} }} else {{ a }}\n"
                f"}}\n"
            )
        write_file(os.path.join(root, f"sib{s}", "lib.pion"), "".join(body))
    write_file(
        os.path.join(root, "main.pion"),
        'import "sib0"\nimport "sib1"\nimport "sib2"\nimport "sib3"\n\n'
        "fn main() -> Unit {\n"
        "  let s = sib0::work_0_0(1) + sib1::work_1_0(2) + sib2::work_2_0(3) + sib3::work_3_0(4)\n"
        '  if s == 0 { panic("bad") }\n'
        "}\n"
        'test "wide_smoke" {\n'
        "  let s = sib0::work_0_1(1) + sib1::work_1_1(2) + sib2::work_2_1(3) + sib3::work_3_1(4)\n"
        '  if s == 0 { panic("bad") }\n'
        "}\n",
    )


print("=== Gate 4: Anti-silent-serial parallel DAG contract ===")
ws4 = os.path.join(TMP, "g4_wide")
build_wide_ws(ws4)

for cmd_name, cmd_args in (
    ("build", ["build", "--release", "--jobs", "4", "-o", os.path.join(TMP, "wide.bin"), "."]),
    ("test", ["test", "--release", "--jobs", "4", "."]),
):
    m4 = os.path.join(TMP, f"m4_{cmd_name}.jsonl")
    run_pionc(
        cmd_args,
        ws4,
        os.path.join(TMP, f"cas4_{cmd_name}"),
        m4,
        extra_env={"PION_STRICT_PARALLEL": "1", "PION_WS_PAR_MIN_PKG_BYTES": "1024", "PION_WS_QBE_OVERLAP_MIN_BYTES": "1024"},
    )
    rows = [r for r in read_metrics(m4) if r.get("phase") == "ws_dag"]
    if not rows:
        raise AssertionError(f"{cmd_name}: expected ws_dag metrics row")
    r = rows[0]
    print(
        f"  [ws_dag:{cmd_name}] dispatched={r['dag_worker_dispatched']} "
        f"parent={r['dag_parent_compiled']} max_conc={r['dag_max_concurrent_workers']} "
        f"qbe_overlap={r['dag_qbe_overlapped']} fallback={r['serial_fallback_reason']}"
    )
    if r["serial_fallback_reason"] != "none":
        raise AssertionError(f"{cmd_name}: unexpected serial fallback: {r['serial_fallback_reason']}")
    if r["dag_parent_anc_fallback"] != 0:
        raise AssertionError(f"{cmd_name}: unexpected ancestor parent fallback: {r['dag_parent_anc_fallback']}")
    # With 4 identical siblings and max_workers = min(4, host_cpus), on <= 3-vCPU
    # runners (or when overlapped QBE occupies a worker slot), up to 1 solo tail
    # sibling (`ready_miss.length() == 1 && pkg_in_flight == 0`) legitimately runs
    # in-process to avoid fork overhead, while the other 3 MUST dispatch as workers
    # (any threshold/fallback regression drops dispatched to 0).
    if r["dag_worker_dispatched"] < 3:
        raise AssertionError(f"{cmd_name}: expected >= 3 worker-dispatched sibling pkgs, got {r['dag_worker_dispatched']}")
    if r["dag_max_concurrent_workers"] < 2:
        raise AssertionError(f"{cmd_name}: expected >= 2 concurrent workers, got {r['dag_max_concurrent_workers']}")
    sys_name = platform.system()
    mach = platform.machine().lower()
    expect_qbe_overlap = (
        (sys_name == "Darwin" and mach in ("arm64", "aarch64"))
        or (sys_name == "Linux" and mach in ("x86_64", "amd64"))
    )
    if expect_qbe_overlap and r["dag_qbe_overlapped"] < 1:
        raise AssertionError(f"{cmd_name}: expected overlapped QBE workers >= 1, got {r['dag_qbe_overlapped']}")

# Negative gate: PION_STRICT_PARALLEL=1 must reject silent monolithic --emit-ssa fallback on multi-file build.
mf_dir = os.path.join(TMP, "g4_multifile")
write_file(os.path.join(mf_dir, "a.pion"), "fn helper() -> Int { 42 }\n")
write_file(os.path.join(mf_dir, "b.pion"), 'fn main() -> Unit { if helper() != 42 { panic("bad") } }\n')
res_neg = run_pionc(
    ["build", "--jobs", "4", "--emit-ssa", os.path.join(TMP, "neg.ssa"), "-o", os.path.join(TMP, "neg.bin"), "a.pion", "b.pion"],
    mf_dir,
    os.path.join(TMP, "cas4_neg"),
    extra_env={"PION_STRICT_PARALLEL": "1"},
    expect_fail=True,
)
if "PION_STRICT_PARALLEL=1" not in (res_neg.stderr + res_neg.stdout):
    raise AssertionError(f"strict parallel negative test missing clear error: {res_neg.stderr}")
print("  [strict_parallel_neg] --emit-ssa multi-file rejected loudly as expected")

# ---------------------------------------------------------------------------
# Gate 5: Multi-file hot & 1-file incremental build correctness with top-level
# external-call consts (AtomicInt::new) + package summary cache.
# ---------------------------------------------------------------------------
print("=== Gate 5: Multi-file hot & incremental CAS fast-path ===")
g5_dir = os.path.join(TMP, "g5_multifile_hot")
g5_cas = os.path.join(TMP, "cas5")
g5_bin = os.path.join(TMP, "g5.bin")
write_file(
    os.path.join(g5_dir, "state.pion"),
    "let G5_COUNTER : AtomicInt = AtomicInt::new(7)\n"
    "let G5_BASE : Int = 35\n"
    "pub fn g5_state_val() -> Int { G5_COUNTER.load() + G5_BASE }\n",
)
for fi in range(3):
    lines = []
    for k in range(40):
        lines.append(f"pub fn g5_f{fi}_{k}(x : Int) -> Int {{ x + {fi * 100 + k} }}\n")
    write_file(os.path.join(g5_dir, f"mod{fi}.pion"), "".join(lines))
write_file(
    os.path.join(g5_dir, "main.pion"),
    'fn main(w : World) -> Unit {\n'
    '  let v = g5_state_val() + g5_f0_0(0) + g5_f1_0(0) + g5_f2_0(0)\n'
    '  io_println(w, v.to_string())\n'
    '}\n',
)
g5_files = ["state.pion", "mod0.pion", "mod1.pion", "mod2.pion", "main.pion"]
run_pionc(["build", "--release", "--jobs", "2", "-o", g5_bin] + g5_files, g5_dir, g5_cas)
out1 = subprocess.run([g5_bin], check=True, capture_output=True, text=True).stdout.strip()
if out1 != "342":
    raise AssertionError(f"Gate 5 cold output mismatch: expected 342, got {out1!r}")
res_hot = run_pionc(
    ["build", "--release", "--jobs", "2", "-o", g5_bin] + g5_files,
    g5_dir,
    g5_cas,
    extra_env={"PION_CAS_TRACE": "1", "PION_SIG_TRACE_DEMAND": "1"},
)
if "[cas] bin=state HIT " not in res_hot.stderr:
    raise AssertionError(f"Gate 5 hot rebuild missed CAS bin cache:\n{res_hot.stderr}")
if "[sig-demand-sigs] stage=1" not in res_hot.stderr and "[cas] fsum=state HIT" not in res_hot.stderr:
    raise AssertionError(f"Gate 5 hot rebuild regressed off Stage 1 / cached fsum fast path:\n{res_hot.stderr}")
# 1-file incremental edit must rebuild updated result while staying on Stage 1 fast path,
# or skip the planner entirely: a body-only edit keeps every unit signature, so
# the cached package summary (`[cas] fsum=<pkg> HIT`) replaces the replay.
write_file(
    os.path.join(g5_dir, "main.pion"),
    'fn main(w : World) -> Unit {\n'
    '  let v = g5_state_val() + g5_f0_0(1) + g5_f1_0(0) + g5_f2_0(0)\n'
    '  io_println(w, v.to_string())\n'
    '}\n',
)
res_inc = run_pionc(
    ["build", "--release", "--jobs", "2", "-o", g5_bin] + g5_files,
    g5_dir,
    g5_cas,
    extra_env={"PION_SIG_TRACE_DEMAND": "1", "PION_CAS_TRACE": "1"},
)
if "[sig-demand-sigs] stage=1" not in res_inc.stderr and not re.search(r"\[cas\] fsum=\S+ HIT ", res_inc.stderr):
    raise AssertionError(f"Gate 5 incremental rebuild regressed off Stage 1 fast path:\n{res_inc.stderr}")
out2 = subprocess.run([g5_bin], check=True, capture_output=True, text=True).stdout.strip()
if out2 != "343":
    raise AssertionError(f"Gate 5 incremental output mismatch: expected 343, got {out2!r}")
# Negative check: PION_SIG_FORCE_FULL=1 must report stage=full (proves trace is live, not hardcoded;
# it also bypasses the package summary cache)
res_full = run_pionc(
    ["build", "--release", "--jobs", "2", "-o", g5_bin] + g5_files,
    g5_dir,
    g5_cas,
    extra_env={"PION_SIG_TRACE_DEMAND": "1", "PION_SIG_FORCE_FULL": "1"},
)
if "[sig-demand-sigs] stage=full" not in res_full.stderr or "[sig-demand-sigs] stage=1" in res_full.stderr:
    raise AssertionError(f"Gate 5 force-full probe did not report stage=full:\n{res_full.stderr}")
print("  [multifile_hot_inc] cold=342, hot=CAS_HIT(stage=1), inc=343(stage=1 or fsum HIT), force_full=stage=full PASS")


# ---------------------------------------------------------------------------
# Gate 6: Long string-literal `+` chains lower in time linear in their length.
#   A chain is a left spine `((a + b) + c) + ...`. `lower_steps` counts the
#   left-operand scans of `lb_snap_for_expr` and the bytes the literal fold
#   appends: scanning the whole spine at every level is ~16x for 4N/N, linear
#   ~4x, and each size must count at least its literal bytes, so a fold that
#   lost its count point fails too.
#   What this does not catch: the count sits in the code it measures. A fold
#   rewritten to copy the run so far again (`acc = acc + s`) that still counts
#   only the appended bytes stays linear here; only the copy itself (runtime
#   allocation accounting, which costs every program) could see that.
#   A 16,000-part chain must build and run under the default stack (it was a
#   recursion per operator), and a mutable-field read to the left of a call that
#   writes it must still be read before the call, alone and inside a long chain.
# ---------------------------------------------------------------------------
def str_chain(n: int) -> str:
    return " + ".join(f'"w{i:05d}\\u{{1e}}"' for i in range(n))


def build_chain_pkg(root: str, n: int) -> None:
    write_file(os.path.join(root, "pion.toml"), '[package]\nname = "chain"\nversion = "0.1.0"\n')
    write_file(
        os.path.join(root, "main.pion"),
        f"let WORDS : String = {str_chain(n)}\n\n"
        f"fn words() -> String {{\n  {str_chain(n)}\n}}\n\n"
        "fn main(w : World) -> Unit {\n"
        "  io_println(w, (WORDS.length() + words().length()).to_string())\n"
        "}\n",
    )


print("=== Gate 6: String-literal `+` chain lowering scaling (N=1000 vs 4N=4000) ===")
for n in (1000, 4000):
    build_chain_pkg(os.path.join(TMP, f"g6_{n}"), n)
m6_n = os.path.join(TMP, "m6_n.jsonl")
m6_4n = os.path.join(TMP, "m6_4n.jsonl")
run_pionc(["build", "--release", "--jobs", "1", "-o", os.path.join(TMP, "g6_n.bin"), "."], os.path.join(TMP, "g6_1000"), os.path.join(TMP, "cas6_n"), m6_n)
run_pionc(["build", "--release", "--jobs", "1", "-o", os.path.join(TMP, "g6_4n.bin"), "."], os.path.join(TMP, "g6_4000"), os.path.join(TMP, "cas6_4n"), m6_4n)
ls6_n = sum_metric(read_metrics(m6_n), "lower_steps")
ls6_4n = sum_metric(read_metrics(m6_4n), "lower_steps")
check_linear_ratio("lower_steps", ls6_n, ls6_4n, 6.5)
# Each chain appears twice (top-level `let` and function body), 7 bytes a literal.
for n, got in ((1000, ls6_n), (4000, ls6_4n)):
    floor = 2 * n * 7
    print(f"  [lower_steps] N={n}: {got} >= {floor} folded literal bytes")
    if got < floor:
        raise AssertionError(f"Gate 6: lower_steps {got} < {floor} literal bytes for N={n}: the literal fold is not counted")
g6_big = os.path.join(TMP, "g6_big")
build_chain_pkg(g6_big, 16000)
g6_big_bin = os.path.join(TMP, "g6_big.bin")
run_pionc(["build", "--release", "--jobs", "1", "-o", g6_big_bin, "."], g6_big, os.path.join(TMP, "cas6_big"))
out6 = subprocess.run([g6_big_bin], check=True, capture_output=True, text=True).stdout.strip()
if out6 != str(2 * 16000 * 7):
    raise AssertionError(f"Gate 6 16,000-part chain output mismatch: {out6!r}")
g6_ord = os.path.join(TMP, "g6_order")
write_file(os.path.join(g6_ord, "pion.toml"), '[package]\nname = "order"\nversion = "0.1.0"\n')
write_file(
    os.path.join(g6_ord, "main.pion"),
    "struct G6Box {\n  mut s : String\n}\n\n"
    "fn g6_mutate(b : G6Box) -> String {\n  b.s = \"mutated\"\n  \"call\"\n}\n\n"
    "fn main(w : World) -> Unit {\n"
    "  let a = G6Box::{ s: \"old\" }\n"
    "  io_println(w, a.s + g6_mutate(a))\n"
    "  let b = G6Box::{ s: \"old\" }\n"
    f"  io_println(w, b.s + \"-\" + {str_chain(200)} + g6_mutate(b) + \"-\" + b.s)\n"
    "}\n",
)
g6_ord_bin = os.path.join(TMP, "g6_order.bin")
run_pionc(["build", "--release", "--jobs", "1", "-o", g6_ord_bin, "."], g6_ord, os.path.join(TMP, "cas6_ord"))
ord_lines = subprocess.run([g6_ord_bin], check=True, capture_output=True, text=True).stdout.rstrip("\n").split("\n")
want_mid = "".join(f"w{i:05d}\u001e" for i in range(200))
if ord_lines != ["oldcall", "old-" + want_mid + "call-mutated"]:
    raise AssertionError(f"Gate 6 mutable read left of a writing call was not taken before the call: {ord_lines!r}")
print("  [str_chain] 16,000 parts built and ran; mutable reads left of a writing call kept their old value PASS")

# ---------------------------------------------------------------------------
# Gate 7: facts about function bodies, one function calling N others
#   `E_VERIFY_ALIASING` asks whether `hub` keeps its parameter, which rests on
#   the same question about N functions. Counted in instructions, 4N/N of the
#   whole check, where `time -l` gives them: on macOS, but not in a virtual
#   machine such as the CI runners. `core/fn_facts_test` counts evaluations and
#   readings everywhere.
# ---------------------------------------------------------------------------
if platform.system() == "Darwin":
    print("=== Gate 7: one function calling N others (N=5000 vs 4N=20000), instructions ===")
    ins7 = []
    for n in (5000, 20000):
        g7 = os.path.join(TMP, f"g7_{n}")
        write_file(
            os.path.join(g7, "a.pion"),
            "fn hub(b : Bytes) -> Int {\n  let mut t = 0\n" + "".join(f"  t = t + s{i}(b)\n" for i in range(n)) + "  t\n}\n"
            "#verify\nfn touch(mut a : Bytes, b : Bytes) -> Unit { a[0] = b[0] }\n"
            "fn app(x : Bytes) -> Int { let mut b = Bytes::new(1); ignore(hub(b)); touch(mut b, x); x.length() }\n"
            "pub fn main(w : World) -> Unit { io_println(w, app(Bytes::new(2)).to_string()) }\n",
        )
        write_file(os.path.join(g7, "b.pion"), "".join(f"fn s{i}(b : Bytes) -> Int {{ b.length() }}\n" for i in range(n)))
        env7 = dict(os.environ, PION_CACHE_DIR=os.path.join(TMP, f"cas7_{n}"))
        p7 = subprocess.run(["/usr/bin/time", "-l", PIONC, "check", "a.pion", "b.pion"], cwd=g7, env=env7, capture_output=True, text=True)
        m7 = re.search(r"(\d+)\s+instructions retired", p7.stderr)
        if p7.returncode != 0:
            raise AssertionError(f"Gate 7 N={n}: rc={p7.returncode}\n{p7.stdout[-2000:]}\n{p7.stderr[-2000:]}")
        if m7 is None:
            print("  [fact_instructions] SKIP: this machine has no instruction counter")
            break
        ins7.append(int(m7.group(1)))
    if len(ins7) == 2:
        check_linear_ratio("fact_instructions", ins7[0], ins7[1], 5.5)
print("[SUMMARY] scale_and_parallel_gate: all gates PASS (impl O(1), test max_blocks O(1), xpkg cache O(1), parallel DAG + strict guard, multi-file hot/inc, string chain lowering O(N))")
PYEOF
