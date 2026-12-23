"""pionc test --run-jobs. Run directly with a pionc path or from p91."""
import json
import os
from pathlib import Path
import re
import select
import shutil
import subprocess
import sys
import tempfile

if hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(newline="\n")


def run_cmd(*args, rc=0, json_mode=True, overrides=None, cache_dir=None):
    cmd = [compiler, "test"]
    if json_mode:
        cmd.append("--json")
    cmd.extend(args)
    run_env = dict(env)
    if cache_dir is not None:
        run_env["PION_CACHE_DIR"] = str(cache_dir)
    if overrides:
        run_env.update(overrides)
    p = subprocess.run(cmd, env=run_env, capture_output=True, timeout=30)
    assert p.returncode == rc, (args, p.returncode, p.stdout, p.stderr)
    out = p.stdout.decode("utf-8", errors="strict").replace("\r\n", "\n")
    err = p.stderr.decode("utf-8", errors="strict").replace("\r\n", "\n")
    if json_mode:
        data = json.loads(out)
        assert data["ok"] == (rc == 0), (args, data)
    return out, err


def package(name, code):
    path = root / name
    path.mkdir(exist_ok=True)
    (path / "pion.toml").write_text(
        f'[package]\nname = "{name}"\nversion = "0.1.0"\n', encoding="utf-8"
    )
    (path / "main.pion").write_text(code, encoding="utf-8")
    return path


def read_events(path):
    raw = path.read_bytes().replace(b"\r\n", b"\n")
    assert raw.endswith(b"\n"), raw
    rows = [json.loads(line) for line in raw[:-1].split(b"\n")]
    assert rows[0]["event"] == "run_start", rows
    assert rows[-1]["event"] == "summary", rows
    return rows


def parse_cas_trace(err):
    m_built = re.search(r"\[test\] bins built=(\d+) pool=\d+ms", err)
    assert m_built, f"missing [test] bins built= trace in stderr:\n{err}"
    m_run = re.search(
        r"\[test\] run=\d+ms units=(\d+) fallbacks=(\d+) bisects=(\d+) overlapped=(\d+)",
        err,
    )
    assert m_run, f"missing [test] run= trace in stderr:\n{err}"
    return (
        int(m_built.group(1)),
        int(m_run.group(1)),
        int(m_run.group(2)),
        int(m_run.group(3)),
        int(m_run.group(4)),
    )


def check_serial_events(rows, expected_pkgs):
    assert rows[0]["jobs"] == 1, rows[0]
    body = rows[1:-1]
    assert len(body) == 2 * len(expected_pkgs), body
    seen_pkgs = []
    for i in range(0, len(body), 2):
        st, dn = body[i], body[i + 1]
        assert st["event"] == "unit_start" and dn["event"] == "unit_done", (st, dn)
        assert st["unit"] == dn["unit"], (st, dn)
        seen_pkgs.append(st["pkg"])
    assert seen_pkgs == expected_pkgs, (seen_pkgs, expected_pkgs)


def check_parallel_barrier(pkg_dir):
    # Prove --jobs 1 --run-jobs 4 --isolate executes all 4 tests concurrently
    # via FIFO handshake (zero sleep, bounded timeout, leak-free cleanup).
    ready = root / "rj_ready.fifo"
    release = root / "rj_release.fifo"
    os.mkfifo(ready)
    os.mkfifo(release)
    names = [("par_a", "a"), ("par_b", "b"), ("par_c", "c"), ("par_d", "d")]
    code = "".join(
        f'test "{name}" (w : World) {{\n'
        f'  let _ = fs_append(w, {json.dumps(str(ready), ensure_ascii=False)}, "{tag}")\n'
        f'  let _ = fs_append(w, {json.dumps(str(release), ensure_ascii=False)}, "x")\n'
        "}\n"
        for name, tag in names
    )
    (pkg_dir / "main.pion").write_text(code, encoding="utf-8")
    ev = root / "par_barrier.ndjson"
    ready_fd = os.open(ready, os.O_RDWR | os.O_NONBLOCK)
    rel_fd = None
    proc = subprocess.Popen(
        [
            compiler,
            "test",
            "--jobs",
            "1",
            "--run-jobs",
            "4",
            "--isolate",
            "--events",
            str(ev),
            "--json",
            str(pkg_dir),
        ],
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    arrived = b""
    try:
        try:
            while len(arrived) < 4:
                assert proc.poll() is None, (
                    "exited before all 4 tests ran concurrently",
                    proc.poll(),
                    arrived,
                )
                wait_s = 15.0 if len(arrived) == 0 else 5.0
                r, _, _ = select.select([ready_fd], [], [], wait_s)
                assert r, f"timed out waiting for 4-way arrival (got {arrived!r})"
                arrived += os.read(ready_fd, 16)
            assert sorted(arrived[:4].decode("ascii")) == ["a", "b", "c", "d"], arrived
            # Opening release only after all 4 arrivals unblocks all 4 writers.
            rel_fd = os.open(release, os.O_RDWR | os.O_NONBLOCK)
            for _ in range(4):
                r, _, _ = select.select([rel_fd], [], [], 5.0)
                assert r, "timed out draining release FIFO"
                assert os.read(rel_fd, 1) == b"x"
            out, err = proc.communicate(timeout=10)
            assert proc.returncode == 0, (proc.returncode, out, err)
            data = json.loads(out.decode("utf-8", errors="strict"))
            assert data["ok"] is True and data["passed"] == 4, data
            rows = read_events(ev)
            assert rows[0]["jobs"] == 4, rows[0]
            assert rows[0]["isolate"] is True, rows[0]
            assert rows[-1]["ok"] is True and rows[-1]["passed"] == 4, rows[-1]
        finally:
            if rel_fd is None:
                try:
                    rel_fd = os.open(release, os.O_RDWR | os.O_NONBLOCK)
                except OSError:
                    pass
            if proc.poll() is None:
                try:
                    proc.communicate(timeout=5)
                except subprocess.TimeoutExpired:
                    if proc.pid > 0:
                        proc.kill()
                    proc.communicate(timeout=5)
    finally:
        os.close(ready_fd)
        if rel_fd is not None:
            os.close(rel_fd)


compiler = str(Path(sys.argv[1]).resolve())
with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    cache = root / "cache"
    env = dict(os.environ, PION_CACHE_DIR=str(cache), PION_TEST_ISOLATE="0")

    # 1. Help text includes [--run-jobs <n>].
    p_help = subprocess.run(
        [compiler, "test", "--help"], env=env, capture_output=True, text=True, timeout=15
    )
    assert p_help.returncode == 0, (p_help.returncode, p_help.stdout, p_help.stderr)
    assert "[--jobs <n>] [--run-jobs <n>]" in p_help.stdout, p_help.stdout

    # 2. Exact argument validation (text & JSON), overflow rejection, and --no-run mutex.
    pkg_ok = package("rj_ok", 'test "one" { debug_assert(true) }\n')
    for bad_args, expected in [
        ([str(pkg_ok), "--run-jobs"], "--run-jobs requires a positive integer"),
        (["--run-jobs", "0", str(pkg_ok)], "--run-jobs requires a positive integer, got `0`"),
        (["--run-jobs", "-1", str(pkg_ok)], "--run-jobs requires a positive integer, got `-1`"),
        (["--run-jobs", "abc", str(pkg_ok)], "--run-jobs requires a positive integer, got `abc`"),
        (["--run-jobs", "4294967297", str(pkg_ok)], "--run-jobs requires a positive integer, got `4294967297`"),
        (["--run-jobs", "2147483648", str(pkg_ok)], "--run-jobs requires a positive integer, got `2147483648`"),
        (["--run-jobs=0", str(pkg_ok)], "--run-jobs requires a positive integer, got `0`"),
        (["--run-jobs=", str(pkg_ok)], "--run-jobs requires a positive integer, got ``"),
        (["--run-jobs=-2", str(pkg_ok)], "--run-jobs requires a positive integer, got `-2`"),
        (["--run-jobs=xyz", str(pkg_ok)], "--run-jobs requires a positive integer, got `xyz`"),
        (
            ["--run-jobs=18446744073709551617", str(pkg_ok)],
            "--run-jobs requires a positive integer, got `18446744073709551617`",
        ),
        (["--run-jobs", "2", "--no-run", str(pkg_ok)], "--run-jobs and --no-run are mutually exclusive"),
        (["--run-jobs=2", "--no-run", str(pkg_ok)], "--run-jobs and --no-run are mutually exclusive"),
        (
            ["--run-jobs", "2", "--no-run", "--help", str(pkg_ok)],
            "--run-jobs and --no-run are mutually exclusive",
        ),
    ]:
        for jm in (True, False):
            out, err = run_cmd(*bad_args, rc=1, json_mode=jm)
            if jm:
                actual = json.loads(out)["error"]
                assert actual == expected, (bad_args, jm, expected, actual)
            else:
                actual = err.rstrip("\n")
                assert actual == f"error: {expected}", (bad_args, jm, expected, actual)

    # Both `--run-jobs 2` and `--run-jobs=2` are accepted; repeated flags use last value.
    out_sp, _ = run_cmd("--run-jobs", "2", str(pkg_ok))
    out_eq, _ = run_cmd("--run-jobs=2", str(pkg_ok))
    assert out_sp == out_eq, (out_sp, out_eq)
    ev_rep1 = root / "ev_rep1.ndjson"
    ev_rep2 = root / "ev_rep2.ndjson"
    run_cmd("--run-jobs", "1", "--run-jobs", "2", "--events", str(ev_rep1), str(pkg_ok))
    assert read_events(ev_rep1)[0]["jobs"] == 2
    run_cmd("--run-jobs=2", "--run-jobs=1", "--events", str(ev_rep2), str(pkg_ok))
    assert read_events(ev_rep2)[0]["jobs"] == 1

    # 3. Cold build WITHOUT --events: directly guards `run_nw == nw_max` overlap gate.
    #    Serial run appends to one shared order log; parallel runs write separate
    #    per-package marker files so no two processes race on a shared append handle.
    order_log = root / "cold_order.log"
    cold_pkgs = [
        package(
            f"p{i}",
            f'test "t{i}" (w : World) {{\n'
            '  match env_get(w, "RJ_ORDER_LOG") {\n'
            f'    Some(p) => {{ let _ = fs_append(w, p, "p{i}\\n") }}\n'
            '    None => match env_get(w, "RJ_DONE_DIR") {\n'
            f'      Some(d) => {{ let _ = fs_append(w, d + "/done_p{i}.txt", "ok") }}\n'
            "      None => ()\n"
            "    }\n"
            "  }\n"
            "}\n",
        )
        for i in range(4)
    ]
    pkg_args = [str(p) for p in cold_pkgs]

    if order_log.exists():
        order_log.unlink()
    c_j4_r1, e_j4_r1 = run_cmd(
        "--jobs",
        "4",
        "--run-jobs",
        "1",
        "--no-test-cache",
        *pkg_args,
        cache_dir=root / "cas_cold_j4_r1",
        overrides={"PION_CAS_TRACE": "1", "RJ_ORDER_LOG": str(order_log)},
    )
    b, u, fb, bi, ov = parse_cas_trace(e_j4_r1)
    assert b == 4 and u == 4 and fb == 0 and bi == 0 and ov == 0, (b, u, fb, bi, ov, e_j4_r1)
    assert order_log.read_text(encoding="utf-8").replace("\r\n", "\n") == "p0\np1\np2\np3\n"

    done_j2_r4 = root / "done_j2_r4"
    done_j2_r4.mkdir()
    c_j2_r4, e_j2_r4 = run_cmd(
        "--jobs",
        "2",
        "--run-jobs",
        "4",
        "--no-test-cache",
        *pkg_args,
        cache_dir=root / "cas_cold_j2_r4",
        overrides={"PION_CAS_TRACE": "1", "RJ_DONE_DIR": str(done_j2_r4)},
    )
    b, u, fb, bi, ov = parse_cas_trace(e_j2_r4)
    assert b == 4 and u == 4 and fb == 0 and bi == 0 and ov == 0, (b, u, fb, bi, ov, e_j2_r4)
    assert sorted(p.name for p in done_j2_r4.iterdir()) == [f"done_p{i}.txt" for i in range(4)]

    # Positive controls: matching concurrency keeps build/run overlap active.
    done_j4 = root / "done_j4"
    done_j4.mkdir()
    c_j4, e_j4 = run_cmd(
        "--jobs",
        "4",
        "--no-test-cache",
        *pkg_args,
        cache_dir=root / "cas_cold_j4",
        overrides={"PION_CAS_TRACE": "1", "RJ_DONE_DIR": str(done_j4)},
    )
    b, u, fb, bi, ov = parse_cas_trace(e_j4)
    assert b == 4 and u + ov == 4 and ov > 0 and fb == 0 and bi == 0, (b, u, fb, bi, ov, e_j4)
    assert sorted(p.name for p in done_j4.iterdir()) == [f"done_p{i}.txt" for i in range(4)]

    done_j4_r4 = root / "done_j4_r4"
    done_j4_r4.mkdir()
    c_j4_r4, e_j4_r4 = run_cmd(
        "--jobs",
        "4",
        "--run-jobs",
        "4",
        "--no-test-cache",
        *pkg_args,
        cache_dir=root / "cas_cold_j4_r4",
        overrides={"PION_CAS_TRACE": "1", "RJ_DONE_DIR": str(done_j4_r4)},
    )
    b, u, fb, bi, ov = parse_cas_trace(e_j4_r4)
    assert b == 4 and u + ov == 4 and ov > 0 and fb == 0 and bi == 0, (b, u, fb, bi, ov, e_j4_r4)
    assert sorted(p.name for p in done_j4_r4.iterdir()) == [f"done_p{i}.txt" for i in range(4)]
    assert c_j4 == c_j4_r4 == c_j4_r1 == c_j2_r4, (c_j4, c_j4_r4, c_j4_r1, c_j2_r4)

    # 4. --events ordering, JSON parity, crash inline completion, empty selection, and --timings.
    ev_s = root / "ev_serial.ndjson"
    ev_p = root / "ev_parallel.ndjson"
    ev_empty_hi = root / "ev_empty_hi.ndjson"
    ev_empty_lo = root / "ev_empty_lo.ndjson"

    j1_out, _ = run_cmd("--jobs", "1", *pkg_args)
    j4_r1_out, _ = run_cmd("--jobs", "4", "--run-jobs", "1", "--events", str(ev_s), *pkg_args)
    j4_r4_out, _ = run_cmd("--jobs", "4", "--run-jobs", "4", *pkg_args)
    j1_r4_out, _ = run_cmd("--jobs", "1", "--run-jobs", "4", "--events", str(ev_p), *pkg_args)
    assert j1_out == j4_r1_out == j4_r4_out == j1_r4_out, (
        j1_out,
        j4_r1_out,
        j4_r4_out,
        j1_r4_out,
    )
    check_serial_events(read_events(ev_s), ["p0", "p1", "p2", "p3"])
    rows_p = read_events(ev_p)
    assert rows_p[0]["jobs"] == 4, rows_p[0]
    assert rows_p[-1]["ok"] is True and rows_p[-1]["passed"] == 4, rows_p[-1]

    crash = package(
        "rj_crash",
        'test "before" { debug_assert(true) }\n'
        'test "boom" { panic("boom") }\n'
        'test "after" { debug_assert(true) }\n'
        'test "end" { debug_assert(true) }\n',
    )
    ev_cr = root / "ev_crash.ndjson"
    run_cmd("--jobs", "4", "--run-jobs", "1", "--events", str(ev_cr), str(crash), str(cold_pkgs[0]), rc=1)
    cr_rows = read_events(ev_cr)
    assert cr_rows[0]["jobs"] == 1, cr_rows[0]
    cr_phases = [(r["pkg"], r["phase"], r["indices"]) for r in cr_rows if r["event"] == "unit_done"]
    assert cr_phases == [
        ("rj_crash", "run", [0, 1, 2, 3]),
        ("rj_crash", "continue", [2, 3]),
        ("rj_crash", "isolate", [1]),
        ("p0", "run", [0]),
    ], cr_phases

    run_cmd("--jobs", "1", "--run-jobs", "4", "--filter", "nonexistent", "--allow-empty", "--events", str(ev_empty_hi), str(pkg_ok))
    rows_eh = read_events(ev_empty_hi)
    assert rows_eh[0]["jobs"] == 4 and rows_eh[0]["total"] == 0, rows_eh

    run_cmd("--jobs", "4", "--run-jobs", "1", "--filter", "nonexistent", "--allow-empty", "--events", str(ev_empty_lo), str(pkg_ok))
    rows_el = read_events(ev_empty_lo)
    assert rows_el[0]["jobs"] == 1 and rows_el[0]["total"] == 0, rows_el

    tj_out, _ = run_cmd("--jobs", "2", "--run-jobs", "4", "--timings", *pkg_args)
    tm = json.loads(tj_out)["timings"]
    assert type(tm["build_ms"]) is int and tm["build_ms"] >= 0, tm
    assert type(tm["run_ms"]) is int and tm["run_ms"] >= 0, tm
    assert type(tm["tests_us"]) is int and tm["tests_us"] >= 0, tm
    tt_out, _ = run_cmd("--jobs", "2", "--run-jobs", "4", "--timings", *pkg_args, json_mode=False)
    assert "timings: build=" in tt_out and " run=" in tt_out, tt_out

    # 5. Real 4-way concurrency proof when --jobs 1 --run-jobs 4 --isolate.
    if sys.platform != "win32" and hasattr(os, "mkfifo"):
        par_pkg = package("rj_par", 'test "placeholder" { debug_assert(true) }\n')
        check_parallel_barrier(par_pkg)
    else:
        run_cmd("--jobs", "1", "--run-jobs", "4", "--isolate", *pkg_args)

    # 6. Wasm32 run_start.jobs propagation + single-module 65-test batch split.
    if shutil.which("node"):
        ev_w = root / "ev_wasm.ndjson"
        ev_we = root / "ev_wasm_empty.ndjson"
        run_cmd("--target", "wasm32", "--jobs", "1", "--run-jobs", "2", "--events", str(ev_w), str(cold_pkgs[0]), str(cold_pkgs[1]))
        rows_w = read_events(ev_w)
        assert rows_w[0]["target"] == "wasm32" and rows_w[0]["jobs"] == 2, rows_w[0]
        assert rows_w[-1]["ok"] is True and rows_w[-1]["passed"] == 2, rows_w[-1]
        run_cmd("--target", "wasm32", "--jobs", "1", "--run-jobs", "2", "--filter", "nonexistent", "--allow-empty", "--events", str(ev_we), str(cold_pkgs[0]))
        rows_we = read_events(ev_we)
        assert rows_we[0]["target"] == "wasm32" and rows_we[0]["jobs"] == 2 and rows_we[0]["total"] == 0, rows_we[0]

        w65_code = "".join(f'test "w{i}" {{ debug_assert(true) }}\n' for i in range(65))
        w65 = package("rj_w65", w65_code)
        ev_w65_2 = root / "ev_w65_2.ndjson"
        ev_w65_1 = root / "ev_w65_1.ndjson"
        run_cmd("--target", "wasm32", "--jobs", "1", "--run-jobs", "2", "--events", str(ev_w65_2), str(w65))
        rows_w65_2 = read_events(ev_w65_2)
        done_w65_2 = [r for r in rows_w65_2 if r["event"] == "unit_done"]
        assert rows_w65_2[0]["target"] == "wasm32" and rows_w65_2[0]["jobs"] == 2 and rows_w65_2[0]["total"] == 65, rows_w65_2[0]
        assert len(done_w65_2) == 2 and rows_w65_2[-1]["passed"] == 65, (done_w65_2, rows_w65_2[-1])

        run_cmd("--target", "wasm32", "--jobs", "2", "--run-jobs", "1", "--events", str(ev_w65_1), str(w65))
        rows_w65_1 = read_events(ev_w65_1)
        done_w65_1 = [r for r in rows_w65_1 if r["event"] == "unit_done"]
        assert rows_w65_1[0]["target"] == "wasm32" and rows_w65_1[0]["jobs"] == 1 and rows_w65_1[0]["total"] == 65, rows_w65_1[0]
        assert len(done_w65_1) == 1 and rows_w65_1[-1]["passed"] == 65, (done_w65_1, rows_w65_1[-1])

print("PASS: --run-jobs")
