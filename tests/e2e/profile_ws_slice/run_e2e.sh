#!/bin/sh
# End-to-end tests for sliced multi-package workspace builds under `--profile`:
#   1. `--profile=alloc`, `--profile=cpu`, and `--profile=alloc,rc` on a >=48-file
#      package all emit >=4 object chunks (`.objs`).
#   2. `--profile=alloc,rc` merges per-slice `.syms` with `#unit` boundaries and
#      deduplicated exact `#site:` rows; identical closure bodies in different
#      slices resolve to each slice's exact file:line with zero `(collision)`
#      names.
#   3. Cold `--jobs 1`, cold `--jobs 4` (spawn), cold `--jobs 4` (fork), and warm
#      `--jobs 4` produce byte-identical `.syms` for both `alloc` and `alloc,rc`.
#   4. Multi-package upstream specialization ownership (`.monos`) stays active
#      for `--profile=alloc` and `--profile=cpu`, and is disabled for
#      `--profile=alloc,rc` (zero `.monos` files).
# Usage: sh tests/e2e/profile_ws_slice/run_e2e.sh <pionc>
set -eu

PIONC="${1:?usage: run_e2e.sh <pionc>}"
case "$PIONC" in
  /*) ;;
  *) PIONC="$(CDPATH= cd -- "$(dirname -- "$PIONC")" && pwd)/$(basename -- "$PIONC")" ;;
esac

python3 -SI - "$PIONC" <<'PY'
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

compiler = Path(sys.argv[1]).resolve()

with tempfile.TemporaryDirectory() as tmp:
    d = Path(tmp)
    base_env = dict(os.environ, PION_CAS_TRACE="1", PION_TRACE_CAS="1")
    for name in (
        "PION_NO_TEST_CACHE",
        "PION_VERIFY_MONO_CANON",
        "PION_KEEP_NATIVE_SSA",
        "PION_NO_FORK_EMIT",
        "PION_WS_PAR_MIN_PKG_BYTES",
        "PION_WS_PAR_MAX_ANC_BYTES",
    ):
        base_env.pop(name, None)

    def write(path: Path, text: str) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    # Upstream generic package with >=4 non-generic fns so .pionstub stays non-empty.
    write(
        d / "pa/pion.toml",
        '[package]\nname = "pa"\nversion = "0.1.0"\n',
    )
    write(
        d / "pa/main.pion",
        '''pub fn pick[T](x : T, n : Int) -> T {
  let mut i = 0
  let xs = [x]
  while i < n {
    xs.push(x)
    i = i + 1
  }
  xs[n]
}
pub fn zero() -> Int { 0 }
pub fn one() -> Int { 1 }
pub fn value() -> Int {
  let mut n = zero()
  while n < one() { n = n + private_value() }
  n
}
fn private_value() -> Int { pick(1, 2) }
''',
    )

    write(
        d / "pb/pion.toml",
        '[package]\nname = "pb"\nversion = "0.1.0"\n\n[dependencies]\npa = { path = "../pa" }\n',
    )
    write(
        d / "pb/main.pion",
        'import "pa"\npub use pa::pick\npub use pa::value\n//' + "x" * 512 + "\n",
    )

    # Independent leaf package so --jobs 4 activates the parallel fork worker pool.
    write(
        d / "side/pion.toml",
        '[package]\nname = "side"\nversion = "0.1.0"\n',
    )
    write(
        d / "side/main.pion",
        'pub fn zero() -> Int { 0 }\n//' + "z" * 2048 + "\n",
    )

    # 130-file app package (emitted as groups of files). Put the exact same
    # non-tail closure body in f000.pion and f129.pion so under --profile=alloc,rc
    # both emit closures in different slices.
    write(
        d / "app/pion.toml",
        '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\npb = { path = "../pb" }\nside = { path = "../side" }\n',
    )
    closure_fn = '''pub fn make_{idx}(n : Int) -> Array[String] {{
  let out : Array[String] = []
  let g = fn(i : Int) -> String {{ let s = "s" + i.to_string(); if s.length() > 0 {{ s }} else {{ "" }} }}
  let fns : Array[(Int) -> String] = [g]
  let mut i = 0
  while i < n {{
    out.push(fns[0](i))
    i = i + 1
  }}
  out
}}
'''
    for i in range(130):
        if i in (0, 129):
            write(d / "app" / f"f{i:03d}.pion", closure_fn.format(idx=f"{i:03d}"))
        else:
            write(d / "app" / f"f{i:03d}.pion", f"pub fn f{i:03d}(x : Int) -> Int {{ x + {i} }}\n")

    calls = " + ".join(f"f{i:03d}(1)" for i in range(1, 129))
    write(
        d / "app/main.pion",
        f'''import "pb"
import "side"

fn burn_cpu(iters : Int) -> Int64 {{
  let mut acc = 1L
  let mut i = 0
  while i < iters {{
    acc = (acc * 1103515245L + 12345L) & 0x7fffffffL
    i = i + 1
  }}
  acc
}}

pub fn main(_world : World) -> Int {{
  let a = make_000(300)
  let b = make_129(500)
  let s = {calls} + pb::pick(41, 3) + pb::value() + side::zero()
  let mut c = 0L
  let mut r = 0
  while r < 40 {{
    c = c + burn_cpu(1000000)
    r = r + 1
  }}
  if a.length() == 300 && b.length() == 500 && s > 0 && c >= 0L {{ 0 }} else {{ 1 }}
}}
''',
    )

    def run_cmd(cache_dir: Path, *args: str, json_out: bool = False, **opts: str) -> str:
        env = dict(base_env, PION_CACHE_DIR=str(cache_dir), **opts)
        res = subprocess.run(
            [str(compiler), *args],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE if json_out else subprocess.STDOUT,
            text=True,
        )
        if res.returncode != 0:
            sys.stderr.write(f"CMD FAILED: {args}\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr or ''}\n")
            raise AssertionError(f"command exited {res.returncode}: {args}")
        return res.stdout

    def pkg_rows(log: str) -> dict[str, tuple[str, str]]:
        return {p: (s, k) for p, s, k in re.findall(r"pkg=(\w+) (HIT|MISS) key=(\w+)", log)}

    def obj_chunks(cache_dir: Path, key: str) -> list[str]:
        p, = (cache_dir / "obj").glob(f"{key}*.objs")
        return [ln for ln in p.read_text(encoding="utf-8").splitlines() if ln.strip()]

    def read_syms(cache_dir: Path, key: str) -> bytes:
        p, = (cache_dir / "ssa").glob(f"{key}*.syms")
        return p.read_bytes()

    def monos_syms(cache_dir: Path, key: str) -> set[str]:
        p, = (cache_dir / "sig").glob(f"{key}*.monos")
        lines = p.read_text(encoding="utf-8").splitlines()
        assert lines and lines[0] == "monos v1", lines[:3]
        return set(lines[1:])

    bin_path = d / "bin"

    # 1. Mode checks: alloc, cpu, alloc,rc (4-way slicing + .monos ownership rules)
    syms_by_mode: dict[str, dict[str, bytes]] = {}
    for mode in ("alloc", "cpu", "alloc,rc"):
        syms_by_mode[mode] = {}
        c_serial = d / f"cas_{mode.replace(',', '_')}_j1"
        c_spawn = d / f"cas_{mode.replace(',', '_')}_spawn"
        c_fork = d / f"cas_{mode.replace(',', '_')}_fork"

        log1 = run_cmd(c_serial, "build", "--release", "--jobs", "1", f"--profile={mode}", "-o", str(bin_path), str(d / "app"))
        rows1 = pkg_rows(log1)
        assert [rows1[p][0] for p in ("pa", "pb", "side", "app")] == ["MISS"] * 4, (mode, rows1)
        chunks1 = obj_chunks(c_serial, rows1["app"][1])
        assert len(chunks1) >= 4, (mode, len(chunks1), chunks1)
        syms1 = read_syms(c_serial, rows1["app"][1])
        pb_syms1_p, = (c_serial / "ssa").glob(f"{rows1['pb'][1]}*.syms")
        assert pb_syms1_p.is_file() and not pb_syms1_p.is_symlink() and pb_syms1_p.stat().st_size == 0, (mode, pb_syms1_p)
        subprocess.run([str(bin_path)], check=True)

        log_sp = run_cmd(
            c_spawn, "build", "--release", "--jobs", "4", f"--profile={mode}", "-o", str(bin_path), str(d / "app"),
            PION_NO_FORK_EMIT="1", PION_WS_PAR_MIN_PKG_BYTES="1",
        )
        rows_sp = pkg_rows(log_sp)
        chunks_sp = obj_chunks(c_spawn, rows_sp["app"][1])
        assert len(chunks_sp) >= 4, (mode, "spawn", len(chunks_sp))
        syms_sp = read_syms(c_spawn, rows_sp["app"][1])
        assert syms_sp == syms1, f"{mode}: spawn .syms != serial .syms"
        pb_syms_sp_p, = (c_spawn / "ssa").glob(f"{rows_sp['pb'][1]}*.syms")
        assert pb_syms_sp_p.is_file() and not pb_syms_sp_p.is_symlink() and pb_syms_sp_p.stat().st_size == 0, (mode, pb_syms_sp_p)

        log_fk = run_cmd(c_fork, "build", "--release", "--jobs", "4", f"--profile={mode}", "-o", str(bin_path), str(d / "app"))
        rows_fk = pkg_rows(log_fk)
        chunks_fk = obj_chunks(c_fork, rows_fk["app"][1])
        assert len(chunks_fk) >= 4, (mode, "fork", len(chunks_fk))
        syms_fk = read_syms(c_fork, rows_fk["app"][1])
        assert syms_fk == syms1, f"{mode}: fork .syms != serial .syms"
        pb_syms_fk_p, = (c_fork / "ssa").glob(f"{rows_fk['pb'][1]}*.syms")
        assert pb_syms_fk_p.is_file() and not pb_syms_fk_p.is_symlink() and pb_syms_fk_p.stat().st_size == 0, (mode, pb_syms_fk_p)

        log_warm = run_cmd(c_fork, "build", "--release", "--jobs", "4", f"--profile={mode}", "-o", str(bin_path), str(d / "app"))
        rows_warm = pkg_rows(log_warm)
        assert all(rows_warm[p] == ("HIT", rows_fk[p][1]) for p in ("pa", "pb", "side", "app")), (mode, rows_warm, rows_fk)
        syms_warm = read_syms(c_fork, rows_warm["app"][1])
        assert syms_warm == syms_fk, f"{mode}: warm .syms != cold .syms"

        monos_files = sorted(p.name for p in (c_fork / "sig").glob("*.monos"))
        if mode in ("alloc", "cpu"):
            owned = {s for s in monos_syms(c_fork, rows_fk["pa"][1]) if "pick__mono" in s}
            assert owned, f"{mode}: pa.monos missing pick__mono"
            app_monos = monos_syms(c_fork, rows_fk["app"][1])
            assert not owned.intersection(app_monos), f"{mode}: app.monos duplicated pick__mono: {owned & app_monos}"
        else:
            assert not monos_files, f"{mode}: unexpected .monos files: {monos_files}"

        syms_by_mode[mode]["fork"] = syms_fk
        print(f"OK mode={mode}: chunks={len(chunks_fk)} monos={len(monos_files)} syms={len(syms_fk)}B")

    # 2. Verify alloc,rc sidecar structure (#unit boundaries, closures in distinct slices, deduped #site:)
    rc_syms_text = syms_by_mode["alloc,rc"]["fork"].decode("utf-8")
    rc_lines = rc_syms_text.splitlines()
    assert rc_lines.count("#unit") >= 3, f"expected >=3 #unit slice separators in alloc,rc .syms, got {rc_lines.count('#unit')}"
    site_lines = [ln for ln in rc_lines if ln.startswith("#site:")]
    assert len(site_lines) > 0, "expected #site: rows in alloc,rc .syms"
    assert len(site_lines) == len(set(site_lines)), "duplicate #site: rows found in alloc,rc .syms"
    clo_sym_rows = [ln for ln in rc_lines if "\tclosure\t" in ln]
    clo_files = sorted(ln.split("\t")[4].replace("\\", "/").split("/")[-1] for ln in clo_sym_rows)
    assert clo_files == ["f000.pion", "f129.pion"], (clo_files, clo_sym_rows)
    clo_idxs = sorted(rc_lines.index(ln) for ln in clo_sym_rows)
    assert "#unit" in rc_lines[clo_idxs[0]:clo_idxs[1]], "expected #unit boundary between f000 and f129 closures"

    # 3. Verify runtime attribution under `pionc run --release --profile=alloc,rc` (reusing grouped CAS)
    import json

    rc_json_out = run_cmd(
        d / "cas_alloc_rc_fork",
        "run", "--release", "--profile=alloc,rc", "--sample-rate", "1", "--json", str(d / "app"),
        json_out=True,
    )
    rc_data = json.loads(rc_json_out)
    assert not any("(collision)" in f["name"] for f in rc_data["top_functions"]), rc_data["top_functions"]
    clo_rows = [f for f in rc_data["top_functions"] if f["name"].startswith("closure#")]
    got_clo = sorted((f["file"].replace("\\", "/").split("/")[-1], f["line"], f["alloc_count"]) for f in clo_rows)
    assert got_clo == [("f000.pion", 3, 300), ("f129.pion", 3, 500)], f"bad sliced alloc,rc closure attribution: {got_clo}"
    assert rc_data.get("alloc_reasons"), rc_data
    assert rc_data.get("rc_reasons"), rc_data
    print(f"OK alloc,rc runtime attribution: closures={got_clo} sites={len(site_lines)}")

    # 4. Verify runtime cpu attribution under `pionc run --release --profile=cpu` (reusing grouped CAS)
    cpu_json_out = run_cmd(
        d / "cas_cpu_fork",
        "run", "--release", "--profile=cpu", "--json", str(d / "app"),
        json_out=True,
    )
    cpu_data = json.loads(cpu_json_out)
    # `full` says that no stack of a sample ended early (one in the C library may).
    assert cpu_data["cpu_stack_mode"] == ("partial" if cpu_data["incomplete_stacks"]["cpu"] else "full"), cpu_data
    assert cpu_data["total_cpu_samples"] >= 1, cpu_data
    print(f"OK cpu runtime attribution: samples={cpu_data['total_cpu_samples']}")

    # 5. Missing or symlinked `.syms` for re-export-only `pb` stays fail-closed.
    c_fc = d / "cas_alloc_fork"
    pb_syms_fc = next((c_fc / "ssa").glob(f"{pkg_rows(run_cmd(c_fc, 'build', '--release', '--jobs', '4', '--profile=alloc', '-o', str(bin_path), str(d / 'app')))['pb'][1]}*.syms"))
    pb_syms_fc.unlink()
    log_missing = run_cmd(c_fc, "build", "--release", "--jobs", "4", "--profile=alloc", "-o", str(bin_path), str(d / "app"))
    assert "pkg=pb MISS " in log_missing and "reason=profile_syms_missing" in log_missing, log_missing
    assert pb_syms_fc.is_file() and not pb_syms_fc.is_symlink() and pb_syms_fc.stat().st_size == 0
    pb_syms_fc.unlink()
    dummy_target = d / "dummy_empty.syms"
    dummy_target.write_bytes(b"")
    pb_syms_fc.symlink_to(dummy_target)
    log_sym = run_cmd(c_fc, "build", "--release", "--jobs", "4", "--profile=alloc", "-o", str(bin_path), str(d / "app"))
    assert "pkg=pb MISS " in log_sym and "reason=profile_syms_missing" in log_sym, log_sym
    print("OK pb empty .syms fail-closed on missing & symlink")

print("PASS profile_ws_slice")
PY
