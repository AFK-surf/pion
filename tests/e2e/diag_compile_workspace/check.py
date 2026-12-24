"""`--diag-compile` on a manifest workspace (SPEC.md, "Compile diagnosis").

A workspace of four Pion packages (two with `c_sources`) is built cold with
`--jobs 1` and with `--jobs 4` (each in its own CAS), then warm with `--jobs 4`;
a type error in one package fails a cold build inside the package DAG; a pure
Pion workspace builds for wasm32. Every report keeps the v1 schema, and the
counted stages, the driver gaps and the package wave add up to `wall_ms`
exactly (`workspace_objects` is an overview total, not counted). A cold build
reports every compiled package as a unit inside the wave, `--jobs 1` with the
QBE after the DAG in each unit's `qbe_ms`; a failed build still closes the wave
with the packages that compiled. The binary is the same with and without
`--diag-compile`.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

pionc = Path(sys.argv[1]).resolve()
PKGS = ["base", "cnat", "mid", "app"]
WS_STAGES = ["ws_load", "ws_cstub_plan", "ws_embed", "ws_cstub_finish"]
NOT_COUNTED = {"workspace_objects"}


def fail(msg):
    print("FAIL (diag_compile_workspace): " + msg, file=sys.stderr)
    sys.exit(1)


def write(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)


def fixture(ws):
    write(ws / "pion.toml", '[workspace]\nmembers = ["base", "cnat", "mid", "app"]\n')
    # Enough Pion code per package that each one is a real compile.
    body = "".join(
        f"pub fn f{i}(x : Int) -> Int {{\n  let mut s = x\n  let mut k = 0\n"
        f"  while k < {i % 7 + 3} {{\n    s = s * 31 + k + {i}\n    k = k + 1\n  }}\n  s\n}}\n"
        for i in range(120)
    )
    write(ws / "base/pion.toml", '[package]\nname = "base"\nversion = "0.1.0"\n')
    write(ws / "base/src/lib.pion", body + "pub fn base_val(x : Int) -> Int { f3(x) + f7(x) }\n")
    write(
        ws / "cnat/pion.toml",
        '[package]\nname = "cnat"\nversion = "0.1.0"\n\n[dependencies]\nbase = { path = "../base" }\n\n'
        '[link]\nc_sources = ["csrc/a.c", "csrc/b.c"]\n',
    )
    write(ws / "cnat/csrc/a.c", "#include <stdint.h>\nint64_t dcw_a(int64_t x) { return x * 3 + 1; }\n")
    write(ws / "cnat/csrc/b.c", "#include <stdint.h>\nint64_t dcw_b(int64_t x) { return x ^ 0x5a; }\n")
    write(
        ws / "cnat/src/lib.pion",
        'import "base"\n\nextern "C" fn dcw_a(x : Int64) -> Int64\nextern "C" fn dcw_b(x : Int64) -> Int64\n\n'
        + body.replace("pub fn f", "pub fn c")
        + "pub fn cnat_val(x : Int64) -> Int64 { unsafe { dcw_a(x) + dcw_b(x) } + base::base_val(1).to_int64() }\n",
    )
    write(
        ws / "mid/pion.toml",
        '[package]\nname = "mid"\nversion = "0.1.0"\n\n[dependencies]\nbase = { path = "../base" }\n\n'
        '[link]\nc_sources = ["csrc/mid.c"]\n',
    )
    write(ws / "mid/csrc/mid.c", "#include <stdint.h>\nint64_t dcw_mid(int64_t x) { return x + 1000; }\n")
    write(
        ws / "mid/src/lib.pion",
        'import "base"\n\nextern "C" fn dcw_mid(x : Int64) -> Int64\n\n'
        + body.replace("pub fn f", "pub fn m")
        + "pub fn mid_val(x : Int64) -> Int64 { unsafe { dcw_mid(x) } + base::base_val(2).to_int64() }\n",
    )
    write(
        ws / "app/pion.toml",
        '[package]\nname = "app"\nversion = "0.1.0"\n\n[dependencies]\ncnat = { path = "../cnat" }\n'
        'mid = { path = "../mid" }\n',
    )
    write(
        ws / "app/src/main.pion",
        'import "cnat"\nimport "mid"\n\nfn main(world : World) -> Unit {\n'
        '  io_println(world, "sum=" + (mid::mid_val(5L) + cnat::cnat_val(9L)).to_string())\n}\n',
    )


def run_build(ws, cas, out, jobs, diag=None, target="app", extra=(), expect_ok=True):
    env = dict(os.environ, PION_CACHE_DIR=str(cas))
    for k in ("PION_DIAG_COMPILE", "PION_JOBS", "PION_NO_FORK_EMIT"):
        env.pop(k, None)
    argv = [str(pionc), "build", "--release", "--jobs", str(jobs), *extra, "-o", str(out)]
    if diag is not None:
        argv.append(f"--diag-compile={diag}")
    argv.append(str(ws / target))
    r = subprocess.run(argv, env=env, capture_output=True, text=True, timeout=120)
    if expect_ok and r.returncode != 0:
        fail(f"build --jobs {jobs} failed ({r.returncode}):\n{r.stdout}\n{r.stderr}")
    if not expect_ok and r.returncode == 0:
        fail(f"build --jobs {jobs} of a broken workspace succeeded")
    return json.loads(Path(diag).read_text()) if diag is not None else None


def build(ws, cas, out, jobs, diag=None):
    report = run_build(ws, cas, out, jobs, diag)
    run = subprocess.run([str(out)], capture_output=True, text=True, timeout=60)
    if run.returncode != 0 or "sum=" not in run.stdout:
        fail(f"built program misbehaved: {run.returncode} {run.stdout!r} {run.stderr!r}")
    return report


def counted_ms(report):
    """The time `unattributed_ms` subtracts: counted stages plus the wave."""
    crit = report["critical_path"]
    total = 0
    for name, v in crit.items():
        if name in ("parallel_wave", "tail_unit", "unattributed_ms", "model") or v is None:
            continue
        if name in NOT_COUNTED:
            continue
        # With a wave, emit/inline_rc/qbe come from the last unit and lie inside it.
        if name in ("emit", "inline_rc", "qbe") and crit.get("parallel_wave") is not None:
            continue
        total += v["ms"]
    if crit.get("parallel_wave") is not None:
        total += crit["parallel_wave"]["ms"]
    return total


def check_common(label, report, ok=True, native=True):
    if report.get("schema") != "pionc.diag.compile.v1":
        fail(f"{label}: schema {report.get('schema')!r}")
    if sorted(report) != sorted(["schema", "ok", "target", "wall_ms", "critical_path", "top_units", "cas"]):
        fail(f"{label}: top-level keys {sorted(report)}")
    if report["ok"] is not ok:
        fail(f"{label}: ok is {report['ok']!r}, want {ok}")
    wall = report["wall_ms"]
    if not isinstance(wall, int) or wall <= 0:
        fail(f"{label}: wall_ms {wall!r}")
    crit = report["critical_path"]
    for st in WS_STAGES + ["workspace_objects"]:
        if st not in crit:
            fail(f"{label}: critical_path lacks {st}: {sorted(crit)}")
    if crit["ws_load"] is None:
        fail(f"{label}: ws_load not observed")
    if native and ok and (crit["workspace_objects"] is None or crit["ws_cstub_finish"] is None):
        fail(f"{label}: workspace_objects / ws_cstub_finish not observed")
    if not native and any(crit[k] is not None for k in ("workspace_objects", "ws_cstub_plan", "ws_embed", "ws_cstub_finish")):
        fail(f"{label}: native-only stages observed on wasm32: {json.dumps(crit)}")
    un = crit["unattributed_ms"]
    if not isinstance(un, int) or un < 0:
        fail(f"{label}: unattributed_ms {un!r}")
    counted = counted_ms(report)
    if counted > wall or un != wall - counted:
        fail(f"{label}: counted {counted} + unattributed {un} != wall {wall}: {json.dumps(crit)}")
    for v in crit.values():
        if isinstance(v, dict) and v.get("ms", 0) < 0:
            fail(f"{label}: negative phase {v}")
    if crit["workspace_objects"] is not None and native and ok:
        inner = sum(crit[k]["ms"] for k in WS_STAGES[1:] if crit[k] is not None) + crit["parallel_wave"]["ms"]
        if inner > crit["workspace_objects"]["ms"]:
            fail(f"{label}: workspace_objects {crit['workspace_objects']} below its stages and wave ({inner} ms)")
    wave = crit["parallel_wave"]
    if wave is None:
        fail(f"{label}: parallel_wave is null")
    if not (0 <= wave["start_ms"] <= wave["end_ms"] <= wall and wave["ms"] == wave["end_ms"] - wave["start_ms"]):
        fail(f"{label}: wave times inconsistent: {wave} wall {wall}")
    if wave["mode"] not in ("ws_fork_pool", "ws_workers", "ws_serial") or wave["workers"] < 1:
        fail(f"{label}: wave mode / workers {wave}")
    if (wave["emitters"] > 0) != (wave["mode"] == "ws_fork_pool"):
        fail(f"{label}: emitters {wave['emitters']} with mode {wave['mode']}")
    if wave["units"] != len(report["top_units"]) or wave["measured_units"] != wave["units"]:
        fail(f"{label}: wave units {wave['units']} / {wave['measured_units']} vs top_units {len(report['top_units'])}")
    for u in report["top_units"]:
        if u["ms"] != u["emit_ms"] + u["inline_rc_ms"] + u["qbe_ms"] or u["inline_rc_ms"] != 0:
            fail(f"{label}: unit ms inconsistent: {u}")
        if not (wave["start_ms"] <= u["start_ms"] <= u["end_ms"] <= wave["end_ms"]):
            fail(f"{label}: unit {u['unit']} outside the wave {wave}")
        if u["end_ms"] - u["start_ms"] != u["ms"]:
            fail(f"{label}: unit {u['unit']} span != ms: {u}")
    return crit, wave


def check_cold(label, report, jobs, pkgs):
    crit, wave = check_common(label, report)
    names = [u["unit"] for u in report["top_units"]]
    if sorted(names) != sorted(pkgs):
        fail(f"{label}: top_units {names}, want every package {pkgs} once")
    if report["cas"]["miss"] != len(pkgs) or report["cas"]["hit"] != 0:
        fail(f"{label}: cas {report['cas']}")
    if jobs > 1 and crit["ws_cstub_plan"] is None:
        fail(f"{label}: ws_cstub_plan not observed with --jobs {jobs}")
    if jobs == 1:
        if crit["ws_cstub_plan"] is not None:
            fail(f"{label}: ws_cstub_plan observed with --jobs 1")
        if wave["mode"] != "ws_serial" or wave["workers"] != 1 or wave["emitters"] != 0:
            fail(f"{label}: --jobs 1 wave {wave}")
        # Every object comes from QBE run after (or beside) the DAG: each package
        # carries its own QBE time and ends with its object.
        if sum(u["qbe_ms"] for u in report["top_units"]) <= 0:
            fail(f"{label}: --jobs 1 units carry no QBE time: {report['top_units']}")


def check_warm(label, report, pkgs):
    _, wave = check_common(label, report)
    if report["top_units"] != [] or wave["units"] != 0:
        fail(f"{label}: warm build compiled packages: {report['top_units']} {wave}")
    if wave["mode"] != "ws_serial" or wave["workers"] != 1 or wave["emitters"] != 0:
        fail(f"{label}: warm wave {wave}")
    if report["cas"]["hit"] != len(pkgs) or report["cas"]["miss"] != 0:
        fail(f"{label}: warm cas {report['cas']}")


def wasm_fixture(ws):
    write(ws / "pion.toml", '[workspace]\nmembers = ["wbase", "wapp"]\n')
    write(ws / "wbase/pion.toml", '[package]\nname = "wbase"\nversion = "0.1.0"\n')
    write(ws / "wbase/src/lib.pion", "pub fn wbase_val(x : Int) -> Int { x * 7 + 1 }\n")
    write(
        ws / "wapp/pion.toml",
        '[package]\nname = "wapp"\nversion = "0.1.0"\n\n[dependencies]\nwbase = { path = "../wbase" }\n',
    )
    write(
        ws / "wapp/src/main.pion",
        'import "wbase"\n\nfn main(world : World) -> Unit {\n  io_println(world, wbase::wbase_val(3).to_string())\n}\n',
    )


with tempfile.TemporaryDirectory() as temp:
    root = Path(temp)
    ws = root / "ws"
    fixture(ws)
    print("=== E2E: --diag-compile on a manifest workspace ===")
    # Same binary without --diag-compile (its own CAS).
    build(ws, root / "cas0", root / "plain", 4)
    for jobs in (1, 4):
        label = f"cold --jobs {jobs}"
        report = build(ws, root / f"cas{jobs}", root / f"bin{jobs}", jobs, root / f"cold{jobs}.json")
        check_cold(label, report, jobs, PKGS)
        if (root / f"bin{jobs}").read_bytes() != (root / "plain").read_bytes():
            fail(f"{label}: binary differs from the build without --diag-compile")
        crit = report["critical_path"]
        print(
            f"  {label}: wall {report['wall_ms']} ms, wave {crit['parallel_wave']['ms']} ms "
            f"({crit['parallel_wave']['mode']}, workers {crit['parallel_wave']['workers']}), "
            f"unattributed {crit['unattributed_ms']} ms, "
            f"units {[(u['unit'], u['emit_ms'], u['qbe_ms']) for u in report['top_units']]}"
        )
    report = build(ws, root / "cas4", root / "bin4w", 4, root / "warm4.json")
    check_warm("warm --jobs 4", report, PKGS)
    print(f"  warm --jobs 4: wall {report['wall_ms']} ms, unattributed {report['critical_path']['unattributed_ms']} ms")

    # A type error in `mid` fails the build inside the package DAG: the report
    # still closes the wave with the packages that compiled before it.
    bad = root / "bad"
    shutil.copytree(ws, bad)
    with open(bad / "mid/src/lib.pion", "a") as f:
        f.write('pub fn broken() -> Int { "not an int" }\n')
    for jobs in (1, 4):
        label = f"DAG failure --jobs {jobs}"
        report = run_build(bad, root / f"casbad{jobs}", root / "badbin", jobs, root / f"bad{jobs}.json", expect_ok=False)
        _, wave = check_common(label, report, ok=False)
        names = [u["unit"] for u in report["top_units"]]
        if "mid" in names or "app" in names or "base" not in names or len(set(names)) != len(names):
            fail(f"{label}: units {names}")
        print(f"  {label}: wall {report['wall_ms']} ms, wave {wave['ms']} ms ({wave['mode']}), units {names}")

    # wasm32: ws_load, the package wave (no QBE) and the Wasm stages.
    wws = root / "wws"
    wasm_fixture(wws)
    for jobs in (1, 4):
        label = f"wasm32 --jobs {jobs}"
        report = run_build(wws, root / f"casw{jobs}", root / "w.wasm", jobs, root / f"w{jobs}.json", target="wapp", extra=("--target", "wasm32"))
        crit, wave = check_common(label, report, native=False)
        names = [u["unit"] for u in report["top_units"]]
        if sorted(names) != ["wapp", "wbase"] or any(u["qbe_ms"] != 0 for u in report["top_units"]):
            fail(f"{label}: units {report['top_units']}")
        if crit["wasm_compile"] is None:
            fail(f"{label}: wasm_compile not observed")
        print(f"  {label}: wall {report['wall_ms']} ms, wave {wave['ms']} ms ({wave['mode']}), unattributed {crit['unattributed_ms']} ms")
    print("[PASS] diag_compile_workspace")
