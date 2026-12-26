#!/usr/bin/env python3
"""E2E: `pionc test --jobs N` overlaps the chunked QBE of a dirty test package
with the links and runs of the other packages (SPEC.md §5.3).

Workspace: `big` (test SSA over the chunk threshold, so a changed test file
recompiles a chunk) and two packages whose cached tests write a signal file
(`slow_a`, `slow_b`). Every run goes through one `PION_QBE` wrapper (the same
compiler fingerprint, so the warm binaries stay cached). With `PIPE_SYNC` set,
the wrapper holds each `qbe --obj-batch` (the dirty chunk) until `slow_a`'s
test has written its signal: the run completes only if a cached test ran
while the chunk compiled, and fails on the wrapper's bounded wait when the
chunks compile before any test runs. With `PIPE_POISON` set, it fails a
batch whose SSA carries the poison marker.
"""
import json
import os
import shlex
import shutil
import subprocess
import sys
import tempfile

PIONC = os.path.abspath(sys.argv[1])
TIMEOUT = 300
SYNC_WAIT_S = 10


def run(args, env, cwd=None):
    return subprocess.run(
        [PIONC] + args, capture_output=True, text=True, env=env, cwd=cwd, timeout=TIMEOUT
    )


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)


def pion_str(s):
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


def gen_big_lib(path):
    lines = []
    n_fns = 2400
    for i in range(n_fns):
        lines.append(f"pub fn helper_{i}(x : Int) -> Int {{")
        lines.append(f'  let s = "bigpipe_fn_{i}_" + x.to_string()')
        lines.append(f"  let mut acc = x + {i * 7 + 3}")
        lines.append("  let mut k = 0")
        lines.append("  while k < 4 {")
        lines.append("    acc = (acc * 31 + s.length() + k) % 1000003")
        lines.append(f'    if acc % 7 == 3 {{ acc = acc + "pad_{i}".length() }}')
        lines.append("    k = k + 1")
        lines.append("  }")
        lines.append("  acc")
        lines.append("}")
    lines.append("pub fn sum_helpers(x : Int) -> Int {")
    lines.append("  let mut s = helper_0(x) & 255")
    lines.append("  if x < 0 {")
    for i in range(1, n_fns):
        lines.append(f"    s = s + (helper_{i}(x) & 255)")
    lines.append("  }")
    lines.append("  s + 1")
    lines.append("}")
    write(path, "\n".join(lines) + "\n")


def gen_big_test(path, tval, poison=False):
    t = [
        'test "big_alpha" {',
        "  let v = sum_helpers(7)",
        '  debug_assert(v > 0, "alpha")',
        "}",
        'test "big_beta" {',
        f"  let expected = {tval}",
        "  let v = sum_helpers(7)",
        '  debug_assert(v > 0 && expected > 0, "beta")',
        "}",
    ]
    if poison:
        t += [
            "pub fn pipe_poison_marker(x : Int) -> String {",
            '  "PIPE_POISON_" + x.to_string()',
            "}",
            'test "big_poison" {',
            '  debug_assert(pipe_poison_marker(sum_helpers(7)).length() > 12, "poison")',
            "}",
        ]
    write(path, "\n".join(t) + "\n")


def gen_signal_pkg(ws, name, signal):
    write(os.path.join(ws, name, "pion.toml"), f'[package]\nname = "{name}"\nversion = "0.1.0"\n')
    write(
        os.path.join(ws, name, "src", "lib.pion"),
        f'test "{name}_signal" (w : World) {{\n'
        f"  match fs_write(w, {pion_str(signal)}, clock_now_ms(w).to_string()) {{\n"
        "    Ok(_) => ()\n"
        '    Err(e) => debug_assert(false, "signal write failed: " + e)\n'
        "  }\n"
        "}\n"
        f'test "{name}_fast" {{\n'
        '  debug_assert(2 * 3 == 6, "ok")\n'
        "}\n",
    )


def read_ms(path):
    with open(path, encoding="utf-8") as f:
        return int(f.read().strip())


def clear(paths):
    for p in paths:
        if os.path.exists(p):
            os.remove(p)


def assert_no_residue(tag, cas):
    for root, _dirs, files in os.walk(os.path.join(cas, "ssa_tmp")):
        left = [f for f in files if ".ssa" in f]
        assert not left, (tag, "staged chunk SSA left behind", root, left)
    for sub in ("testbin", "testmeta", "obj"):
        d = os.path.join(cas, sub)
        if not os.path.isdir(d):
            continue
        for name in os.listdir(d):
            assert ".tmp." not in name and ".pion_uc" not in name, (tag, "temporary left in", sub, name)


def main():
    real_qbe = os.path.join(os.path.dirname(PIONC), "qbe")
    if not os.path.exists(real_qbe):
        real_qbe = shutil.which("qbe") or ""
    assert real_qbe, "FAIL: no qbe next to pionc or on PATH for the PION_QBE wrapper"
    td = tempfile.mkdtemp(prefix="pion_test_pipeline_")
    try:
        cas = os.path.join(td, "cas")
        os.makedirs(cas)
        wrap = os.path.join(td, "qbe_wrap.sh")
        write(
            wrap,
            "#!/bin/sh\n"
            'case " $* " in *" --obj-batch "*)\n'
            '  if [ -n "${PIPE_POISON:-}" ]; then\n'
            '    for a in "$@"; do\n'
            '      case "$a" in *.ssa*) if grep -qi pipe_poison "$a" 2>/dev/null; then echo "poisoned chunk" >&2; exit 3; fi ;; esac\n'
            "    done\n"
            "  fi\n"
            '  if [ -n "${PIPE_SYNC:-}" ]; then\n'
            "    n=0\n"
            '    while [ ! -s "$PIPE_SYNC" ]; do\n'
            "      n=$((n + 1))\n"
            f'      if [ "$n" -gt {SYNC_WAIT_S * 50} ]; then echo "pipeline sync: no cached test ran during the chunk QBE" >&2; exit 4; fi\n'
            "      sleep 0.02\n"
            "    done\n"
            "  fi ;;\n"
            "esac\n"
            f"exec {shlex.quote(real_qbe)} \"$@\"\n",
        )
        os.chmod(wrap, 0o755)
        env = dict(os.environ, PION_CACHE_DIR=cas, PION_QBE=wrap)
        for k in ("PION_CAS_TRACE", "PION_TEST_ISOLATE", "PION_NO_DIRECT_OBJ", "PIPE_SYNC", "PIPE_POISON"):
            env.pop(k, None)
        ws = os.path.join(td, "ws")
        signals = [os.path.join(td, "a.signal"), os.path.join(td, "b.signal")]
        env_sync = dict(env, PIPE_SYNC=signals[0], PION_CAS_TRACE="1")
        write(os.path.join(ws, "pion.toml"), '[workspace]\nmembers = ["big", "slow_a", "slow_b"]\n')
        write(os.path.join(ws, "big", "pion.toml"), '[package]\nname = "big"\nversion = "0.1.0"\n')
        gen_big_lib(os.path.join(ws, "big", "src", "lib.pion"))
        big_test = os.path.join(ws, "big", "src", "big_test.pion")
        gen_big_test(big_test, 101)
        gen_signal_pkg(ws, "slow_a", signals[0])
        gen_signal_pkg(ws, "slow_b", signals[1])

        # Warm every package's test binary.
        p = run(["test", "--json", "--jobs", "4", ws], env)
        assert p.returncode == 0, ("warm", p.returncode, p.stdout, p.stderr)

        # (a) Dirty `big` (its test file only): the chunk compiles only once a
        # cached test has run, which needs the overlap.
        gen_big_test(big_test, 202)
        clear(signals)
        p_j4 = run(["test", "--json", "--jobs", "4", ws], env_sync)
        assert p_j4.returncode == 0, ("dirty --jobs 4", p_j4.returncode, p_j4.stdout, p_j4.stderr)
        assert "[cas] test=big chunks=" in p_j4.stderr, ("expected a chunked QBE of big", p_j4.stderr)
        d = json.loads(p_j4.stdout)
        assert d["ok"] is True and d["total"] == 6 and d["passed"] == 6, d
        assert "duration_us" not in p_j4.stdout and "timings" not in p_j4.stdout, p_j4.stdout
        # Untimed `--json` stays byte-identical across `--jobs`.
        p_j1 = run(["test", "--json", "--jobs", "1", ws], env)
        assert p_j1.returncode == 0, ("--jobs 1", p_j1.returncode, p_j1.stdout, p_j1.stderr)
        assert p_j1.stdout == p_j4.stdout, ("--json differed across --jobs", p_j1.stdout, p_j4.stdout)

        # (b) `--timings` keeps the overlap and its phase totals.
        gen_big_test(big_test, 303)
        clear(signals)
        p_t = run(["test", "--json", "--timings", "--jobs", "4", ws], env_sync)
        assert p_t.returncode == 0, ("--timings", p_t.returncode, p_t.stdout, p_t.stderr)
        assert "[cas] test=big chunks=" in p_t.stderr, ("expected a chunked QBE of big", p_t.stderr)
        dt = json.loads(p_t.stdout)
        assert dt["ok"] is True and dt["total"] == 6, dt
        tm = dt["timings"]
        assert isinstance(tm["build_ms"], int) and tm["build_ms"] >= 0, tm
        assert isinstance(tm["run_ms"], int) and tm["run_ms"] >= 0, tm
        for t in dt["tests"]:
            assert isinstance(t["duration_us"], int) and t["duration_us"] >= 0, t
        assert tm["tests_us"] == sum(t["duration_us"] for t in dt["tests"]), tm
        assert [x["package"] for x in tm["packages"]] == ["big", "slow_a", "slow_b"], tm
        assert all(x["tests"] == 2 for x in tm["packages"]), tm
        gen_big_test(big_test, 304)
        clear(signals)
        p_tt = run(["test", "--timings", "--jobs", "4", ws], dict(env_sync, PION_CAS_TRACE=""))
        assert p_tt.returncode == 0, ("text --timings", p_tt.returncode, p_tt.stdout, p_tt.stderr)
        assert "timings: build=" in p_tt.stdout and "package timings:" in p_tt.stdout, p_tt.stdout

        # (c) `--events` keeps every run after the last build.
        gen_big_test(big_test, 404)
        clear(signals)
        ev = os.path.join(td, "events.ndjson")
        p_e = run(["test", "--jobs", "4", "--events", ev, ws], env)
        assert p_e.returncode == 0, ("--events", p_e.returncode, p_e.stdout, p_e.stderr)
        with open(ev, encoding="utf-8") as f:
            events = [json.loads(line) for line in f if line.strip()]
        assert events[0]["event"] == "run_start", events[0]
        rs = events[0]["ts_ms"]
        assert all(e["ts_ms"] >= rs for e in events), events
        assert min(read_ms(s) for s in signals) >= rs, ("a test ran before run_start", rs)

        # (d) A failing chunked QBE next to packages that link and run: a clean
        # error, no hang, no temporaries; under `--json` one error document.
        env_p = dict(env, PIPE_POISON="1")
        gen_big_test(big_test, 505, poison=True)
        p_pj = run(["test", "--json", "--jobs", "4", ws], env_p)
        assert p_pj.returncode == 1, ("poison --json", p_pj.returncode, p_pj.stdout, p_pj.stderr)
        dj = json.loads(p_pj.stdout)
        assert dj["ok"] is False and "qbe --obj-batch failed" in dj["error"], dj
        assert_no_residue("poison --json", cas)
        gen_big_test(big_test, 506, poison=True)
        p_pt = run(["test", "--jobs", "4", ws], env_p)
        assert p_pt.returncode == 1, ("poison text", p_pt.returncode, p_pt.stdout, p_pt.stderr)
        assert "qbe --obj-batch failed" in p_pt.stderr, p_pt.stderr
        assert_no_residue("poison text", cas)
        print("pipeline: chunked QBE overlaps cached runs (--jobs 4, --timings), --events barrier, clean chunk failure -> OK")
    finally:
        shutil.rmtree(td, ignore_errors=True)


if __name__ == "__main__":
    main()
